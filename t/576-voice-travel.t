# tests-for: lib/JawnOS/Domain/TravelVoice.pm lib/JawnOS/Domain/Plates.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/help.js perl/gb/03_engines_and_tools.pl perl/help/topics_people.pl
# covers:    The model-free travel resolver answers the place questions the
#           place resolver leaves for a later pass: where the person was at a
#           named moment (last Tuesday at 3pm, yesterday afternoon), how far
#           they drove in a period, when they last left the house (the home
#           plate's inside-to-outside crossing), the nearest measured place to
#           the current fix, and the distance between a named plate and home.
#           Each intent accepts several phrasings; an ambiguous moment, an
#           unknown or ambiguous place, a missing home plate or no fixes returns
#           undef so the Guide keeps the turn. The Guide tool, the
#           /manager/help/travel route and the Associate's browser branch pass
#           the same structured arguments.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use Time::Local qw(timelocal);

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require 'JawnOS/Domain/TravelVoice.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) } }

# The real geodesic the Manager helper wraps, without booting Part27. The
# production call is Manager::help_distance_km -> subs::geodesic_offset.
sub Manager::help_distance_km {
	my ($lat1, $lon1, $lat2, $lon2) = @_;
	return 0 unless defined $lat1 && defined $lon1 && defined $lat2 && defined $lon2;
	return &subs::geodesic_offset($lat1, $lon1, $lat2, $lon2)->{'metres'} / 1000;
}

# A fixed clock: Tuesday, December 2 2025 at 15:00 UTC. The suite pins TZ=UTC.
my $now      = timelocal(0, 0, 15, 2, 11, 125) * 1000;
my $last_tue = timelocal(0, 0, 15, 25, 10, 125) * 1000;
my $yday_3pm = timelocal(0, 0, 15, 1, 11, 125) * 1000;

sub answer {
	my ($text) = @_;
	return &subs::voice_travel_answer($text, { chip_id => 'device123' });
}

# ------------------------------------------------------------ where, then
{
	local *subs::rightNow = sub { $now };
	local *Manager::help_app_visible = sub { 1 };
	my @asked;
	local *Manager::help_where = sub {
		push @asked, $_[0];
		return { found => 1, place => 'Demo City', place_km => '0.045',
			at => 'Tuesday, November 25 2025 at 3:00pm',
			latitude => '42.9700', longitude => '-82.4000' };
	};

	my $r = answer('where was i last tuesday at 3pm');
	ok($r && $r->{'handled'}, 'last tuesday at 3pm is answered without a model');
	is($r->{'kind'}, 'travel', 'the where answer is kind travel');
	is($r->{'mode'}, 'where', 'and names the where mode');
	is($asked[-1], $last_tue, 'last Tuesday at 3pm resolves to the right moment');
	like($r->{'speech'}, qr/Demo City/, 'the nearest measured place is spoken');
	like($r->{'speech'}, qr/50 metres/, 'and its distance');

	my $y = answer('where was i yesterday afternoon');
	ok($y && $y->{'handled'}, 'yesterday afternoon is answered');
	is($asked[-1], $yday_3pm, 'afternoon is three o\'clock on the named day');

	my $clock_first = answer('where was i at 3pm yesterday');
	ok($clock_first && $clock_first->{'handled'}, 'the clock may come before the day');
	is($asked[-1], $yday_3pm, 'either order names the same moment');

	my $iso = answer('where was i on 2025-11-25 at 3pm');
	ok($iso && $iso->{'handled'}, 'an absolute date is read too');
	is($asked[-1], $last_tue, 'an ISO date resolves to that day');
}

# A moment with no day, a day with no clock, and no fix are left to the Guide.
{
	local *subs::rightNow = sub { $now };
	my $called = 0;
	local *Manager::help_where = sub { $called++; return { found => 0 }; };
	ok(!defined answer('where was i at 3pm'), 'a clock with no day is ambiguous');
	ok(!defined answer('where was i yesterday'), 'a day with no clock is ambiguous');
	ok(!defined answer('where am i'), 'the place resolver keeps its where-am-i turn');
	is($called, 0, 'an ambiguous moment never reads the fixes');

	local *Manager::help_where = sub { return { found => 0 }; };
	ok(!defined answer('where was i last tuesday at 3pm'), 'no fix at that moment falls through');
}

# ------------------------------------------------------------ drive distance
{
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		my $rows = [];
		if ($sql =~ /from continent/ && ($args[0] // '') eq 'drive') {
			$rows = [
				{ latitude => '43.0000', longitude => '-75.9400', timestamp => $now - 3600000 },
				{ latitude => '43.0100', longitude => '-75.9400', timestamp => $now - 3540000 },
				{ latitude => '43.0200', longitude => '-75.9400', timestamp => $now - 3480000 },
			];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};

	my $r = answer('how far did i drive today');
	ok($r && $r->{'handled'}, 'how far did i drive today is answered');
	is($r->{'mode'}, 'drive', 'the answer names the drive mode');
	like($r->{'speech'}, qr/^You drove 2\.2 km today\.$/, 'two 1.11 km steps are summed');
	cmp_ok($r->{'km'}, '>', 2.0, 'the distance is in kilometres');
	cmp_ok($r->{'km'}, '<', 2.5, 'and is the geodesic total');

	my $w = answer('how many km did i drive this week');
	ok($w && $w->{'handled'}, 'the km phrasing is answered');
	like($w->{'speech'}, qr/this week\.$/, 'the period is spoken');

	my $m = answer('how far did i drive this month');
	ok($m && $m->{'handled'}, 'this month is a period too');
	like($m->{'speech'}, qr/this month\.$/, 'and is named');
}

# A period with no fixes and a question with no period are left to the Guide.
{
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub { return bless { rows => [] }, 'FakeQuery' };
	ok(!defined answer('how far did i drive today'), 'no drive fixes falls through');
	ok(!defined answer('how far did i drive'), 'a drive with no period is ambiguous');
	ok(!defined answer('how far did i walk today'), 'the measure resolver keeps walks');
}

# ------------------------------------------------------------ leaving home
{
	local *subs::rightNow = sub { $now };
	my $plate = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 150 });
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = [];
		if ($sql =~ /from settings/) {
			$rows = [ { app => 'home', value => $plate } ];
		}
		elsif ($sql =~ /from continent/) {
			$rows = [
				{ latitude => '43.0000', longitude => '-75.9400', timestamp => $now - 10800000 },
				{ latitude => '43.0100', longitude => '-75.9400', timestamp => $now - 7200000 },
				{ latitude => '43.0000', longitude => '-75.9400', timestamp => $now - 3600000 },
				{ latitude => '43.0200', longitude => '-75.9400', timestamp => $now - 1800000 },
			];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};

	my $r = answer('when did i last leave the house');
	ok($r && $r->{'handled'}, 'when did I last leave the house is answered');
	is($r->{'mode'}, 'leave', 'the answer names the leave mode');
	is($r->{'timestamp'}, $now - 1800000, 'the newest inside-to-outside crossing is spoken');
	like($r->{'speech'}, qr/^You last left home on /, 'the speech reads as a departure');

	my $h = answer('when did i last leave home');
	ok($h && $h->{'handled'}, 'home is the same ground as the house');
	is($h->{'timestamp'}, $now - 1800000, 'and gives the same moment');
}

# No home plate, or fixes that never show the person inside, is no answer.
{
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = [];
		if ($sql =~ /from settings/) { $rows = []; }
		elsif ($sql =~ /from continent/) {
			$rows = [ map { { latitude => '43.0500', longitude => '-75.9400', timestamp => $now - $_ * 60000 } } 1 .. 3 ];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};
	ok(!defined answer('when did i last leave home'), 'no home plate falls through');

	my $plate = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 150 });
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = [];
		if ($sql =~ /from settings/) { $rows = [ { app => 'home', value => $plate } ]; }
		elsif ($sql =~ /from continent/) {
			$rows = [ map { { latitude => '43.0500', longitude => '-75.9400', timestamp => $now - $_ * 60000 } } 1 .. 3 ];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};
	ok(!defined answer('when did i last leave home'), 'fixes always outside never show a departure');
}

# ------------------------------------------------------------ nearest place
{
	local *subs::rightNow = sub { $now };
	local *Manager::help_where = sub {
		return { found => 1, latitude => '43.0000', longitude => '-75.9400' };
	};
	my $demo = encode_json({ kind => 'circle', latitude => 43.0005, longitude => -75.94, radius_m => 50 });
	my $park = encode_json({ kind => 'circle', latitude => 43.0200, longitude => -75.94, radius_m => 50 });
	my $hidden = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 50 });
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = $sql =~ /from settings/
			? [ { app => 'demo_city', value => $demo }, { app => 'test_park', value => $park }, { app => 'hidden_place', value => $hidden } ]
			: [];
		return bless { rows => $rows }, 'FakeQuery';
	};
	local *Manager::help_app_visible = sub { return ($_[0] // '') ne 'hidden_place'; };

	my $r = answer("what's the nearest place i've measured");
	ok($r && $r->{'handled'}, 'the nearest measured place is answered');
	is($r->{'mode'}, 'nearest', 'the answer names the nearest mode');
	is($r->{'app'}, 'demo_city', 'the closest visible plate is named');
	like($r->{'speech'}, qr/Demo City/, 'the place name is spoken');
	like($r->{'speech'}, qr/metres away/, 'and its distance');
	unlike($r->{'speech'}, qr/Hidden Place/, 'a hidden place is not named');

	my $c = answer('what is the closest place you know');
	ok($c && $c->{'handled'}, 'closest is the same question');
	is($c->{'app'}, 'demo_city', 'and reads the same plate');
}

{
	local *subs::rightNow = sub { $now };
	local *Manager::help_where = sub { return { found => 0 } };
	local *subs::db_query = sub { return bless { rows => [] }, 'FakeQuery' };
	ok(!defined answer("what's the nearest place i've measured"), 'no current fix falls through');

	local *Manager::help_where = sub { return { found => 1, latitude => '43.0', longitude => '-75.94' }; };
	ok(!defined answer("what's the nearest place i've measured"), 'no measured place falls through');
}

# ------------------------------------------------------------ place to place
{
	local *subs::rightNow = sub { $now };
	local *Manager::help_app_visible = sub { 1 };
	local *Manager::help_where = sub {
		return { found => 1, latitude => '43.0000', longitude => '-75.9400' };
	};
	my $home  = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 150 });
	my $trail = encode_json({ kind => 'circle', latitude => 43.05, longitude => -75.94, radius_m => 100 });
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		my $rows = [];
		if ($sql =~ /from settings/) {
			$rows = [ { app => 'home', value => $home }, { app => 'river_trail', value => $trail } ];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};

	my $r = answer('how far is the river trail from home');
	ok($r && $r->{'handled'}, 'the distance from home is answered');
	is($r->{'mode'}, 'distance', 'the answer names the distance mode');
	like($r->{'speech'}, qr/^River Trail is about 5\.6 km from home\.$/, 'the two plate anchors are measured');

	my $it = answer('how far is it to the river trail');
	ok($it && $it->{'handled'}, 'how far is it to a place is answered');
	like($it->{'speech'}, qr/from where you are/, 'with no source it is measured from where you are');

	my $from = answer('how far is home from the river trail');
	ok($from && $from->{'handled'}, 'the order of the two places does not matter');
	my $typo = answer('how far is the river tail from home');
	ok($typo && $typo->{'handled'}, 'a misspelled place name is still answered');
	like($typo->{'speech'}, qr/^River Trail is about 5\.6 km from home\.$/,
		'the one near place resolves for a spoken typo');
	my $typo2 = answer('how far is the river trail from hoem');
	ok($typo2 && $typo2->{'handled'}, 'a misspelled source place is still answered');
	like($typo2->{'speech'}, qr/from Home\.$/, 'and the near source place is used');
	like($from->{'speech'}, qr/^Home is about 5\.6 km from River Trail\.$/, 'and the names follow the order');
}

# An unknown or ambiguous place, or a missing home plate, is a question for
# the Guide rather than a guessed distance.
{
	local *subs::rightNow = sub { $now };
	local *Manager::help_app_visible = sub { 1 };
	local *Manager::help_where = sub { return { found => 1, latitude => '43.0', longitude => '-75.94' }; };
	my $home  = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 150 });
	my $trail = encode_json({ kind => 'circle', latitude => 43.05, longitude => -75.94, radius_m => 100 });
	my $north = encode_json({ kind => 'circle', latitude => 43.06, longitude => -75.94, radius_m => 100 });
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = [];
		if ($sql =~ /from settings/) {
			$rows = [
				{ app => 'home', value => $home },
				{ app => 'river_trail', value => $trail },
				{ app => 'river_trail_north', value => $north },
			];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};
	ok(!defined answer('how far is the submarine from home'), 'an unknown place falls through');
	ok(!defined answer('how far is the white pine from home'), 'a name matching two places is ambiguous');
	ok(!defined answer('how far is it to the white pine'), 'the same ambiguity is declined in the other phrasing');

	local *subs::db_query = sub {
		my ($sql) = @_;
		# the home-plate read filters on the app; this house has none on home/me/house
		my $rows = $sql =~ /from settings/
			? ($sql =~ /app in \('home'/ ? [] : [ { app => 'river_trail', value => $trail } ])
			: [];
		return bless { rows => $rows }, 'FakeQuery';
	};
	ok(!defined answer('how far is the river trail from home'), 'no home plate falls through');
}

# Shapes another resolver owns are not travel questions.
{
	local *subs::rightNow = sub { $now };
	my $called = 0;
	local *subs::db_query = sub { $called++; return bless { rows => [] }, 'FakeQuery' };
	local *Manager::help_where = sub { $called++; return { found => 0 }; };
	ok(!defined answer('what is the weather tomorrow'), 'weather is not a travel question');
	ok(!defined answer('add milk to the shopping list'), 'a non-travel request is not claimed');
	ok(!defined answer('when did i last see alex morgan'), 'history keeps its when-did-i-see turn');
	ok(!defined answer('what are my open tasks'), 'a task question is not claimed');
	is($called, 0, 'a declined shape reads nothing');
}

# ------------------------------------------------------------ the fast path
{
	require 'JawnOS/Domain/VoiceFunnel.pm';
	local *subs::voice_recall_answer = sub { undef };
	local *subs::voice_travel_answer = sub { return { handled => 1, kind => 'travel', speech => 'Travel.' } };
	local *subs::voice_media_answer = sub { die 'media ran after travel' };
	local *subs::voice_daily_answer = sub { die 'daily ran after travel' };
	local *subs::voice_funnel_place_answer = sub { die 'place ran after travel' };
	local *subs::voice_funnel_history_answer = sub { die 'history ran after travel' };
	my $fast = &subs::voice_funnel_fast('how far did i drive today', { chip_id => 'device123' });
	ok($fast && $fast->{'kind'} eq 'travel', 'the fast path tries travel before media/daily/place/history');
}

# ------------------------------------------------------------ the Guide tool
{
	require './perl/help.pl';
	require './perl/gb/03_engines_and_tools.pl';
	my ($tool) = grep { ($_->{'name'} // '') eq 'travel' } @gb::guide_tools;
	ok($tool, 'the travel tool is declared for the Guide');
	ok($tool && $tool->{'args'}->{'mode'}, 'the travel tool takes a mode');
	ok($tool && $tool->{'args'}->{'when'}, 'and a when');
	ok($tool && $tool->{'args'}->{'place'}, 'and a place');
	like(($tool->{'desc'} // ''), qr/never guess/i, 'and tells the model never to guess');
	ok(help::live_verb_names()->{'travel'}, 'the Guide vocabulary carries travel');
}

# ------------------------------------------------------------ the route and screen
{
	require 'JawnOS/Routes.pm';
	require 'JawnOS/Controller/manager_help.pm';

	my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	is($route{'get /manager/help/travel'}, 'action_37711', 'the travel route names its action');
	ok(defined &main::Manager::action_37711, 'the travel action exists');

	my $app = Mojolicious->new(quiet => 1);
	my @keep_tx;
	my $controller = sub {
		my ($path) = @_;
		my $tx = Mojo::Transaction::HTTP->new;
		$tx->req->method('GET');
		$tx->req->url->path($path);
		push @keep_tx, $tx;
		return $app->build_controller($tx);
	};

	local *Manager::media_unlock_device = sub { 'device123' };
	local *subs::voice_travel_answer = sub {
		my ($text, $meta) = @_;
		return { handled => 1, speech => 'Asked: ' . $text . ' device=' . ($meta->{'chip_id'} // '') };
	};

	my $c = $controller->('/manager/help/travel');
	$c->req->url->query({ mode => 'where', when => 'last tuesday at 3pm' });
	&main::Manager::action_37711($c);
	my $w = $c->res->json;
	ok($w && $w->{'ok'}, 'the where route answers');
	like($w->{'speech'}, qr/where was i last tuesday at 3pm/, 'the when reaches the resolver');
	like($w->{'speech'}, qr/device=device123/, 'and the screen device is passed through');

	$c = $controller->('/manager/help/travel');
	$c->req->url->query({ mode => 'drive', when => 'this week' });
	&main::Manager::action_37711($c);
	my $d = $c->res->json;
	ok($d && $d->{'ok'}, 'the drive route answers');
	like($d->{'speech'}, qr/how far did i drive this week/, 'the period reaches the resolver');

	$c = $controller->('/manager/help/travel');
	$c->req->url->query({ mode => 'distance', place => 'the river trail' });
	&main::Manager::action_37711($c);
	my $p = $c->res->json;
	ok($p && $p->{'ok'}, 'the distance route answers');
	like($p->{'speech'}, qr/how far is the river trail from home/, 'the place reaches the resolver');

	$c = $controller->('/manager/help/travel');
	$c->req->url->query({ mode => 'nearest' });
	&main::Manager::action_37711($c);
	ok($c->res->json->{'ok'}, 'the nearest route answers');
	like($c->res->json->{'speech'}, qr/nearest place/, 'the nearest question is built');

	$c = $controller->('/manager/help/travel');
	$c->req->url->query({ mode => 'leave' });
	&main::Manager::action_37711($c);
	ok($c->res->json->{'ok'}, 'the leave route answers');
	like($c->res->json->{'speech'}, qr/leave home/, 'the leave question is built');

	$c = $controller->('/manager/help/travel');
	&main::Manager::action_37711($c);
	my $bare = $c->res->json;
	ok($bare && !$bare->{'ok'}, 'a no-mode travel call is an error');
	like($bare->{'error'}, qr/travel/i, 'and says what to ask');

	$c = $controller->('/manager/help/travel');
	$c->req->url->query({ mode => 'where' });
	&main::Manager::action_37711($c);
	ok(!$c->res->json->{'ok'}, 'where with no moment is an error');

	$c = $controller->('/manager/help/travel');
	$c->req->url->query({ mode => 'distance' });
	&main::Manager::action_37711($c);
	ok(!$c->res->json->{'ok'}, 'distance with no place is an error');
}

{
	my $js = read_file('public/js/manager/help.js');
	my ($travel_call) = $js =~ m{(^\s*\$\.get\('/manager/help/travel'.*$)}m;
	ok($travel_call, 'the Associate asks for a travel answer');
	like($travel_call // '', qr/mode: a\.mode/, 'the travel branch passes the mode');
	like($travel_call // '', qr/when: a\.when/, 'and the when');
	like($travel_call // '', qr/place: a\.place/, 'and the place');
	like($js, qr/a\.action === 'travel'/, 'and has a travel branch');
	like($js, qr/could not work that journey out/i, 'with a failure line');
}

done_testing();
