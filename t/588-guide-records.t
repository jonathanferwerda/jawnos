# tests-for: lib/JawnOS/Domain/Query.pm lib/JawnOS/Domain/Recall.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_records.pm lib/JawnOS/Routes/manager_records.pm lib/JawnOS/Routes.pm public/js/manager/help.js perl/gb/03_engines_and_tools.pl
# covers:    The Guide's general query layer. Recall answers the time-spent
#           intent in the phrasings a person uses ("how much programming have I
#           done this week", "how much time have I spent drinking water this
#           week", "how much time have I spent vaping this week", "how many
#           hours ...", "how long ..."), resolving the thing by exact name, a
#           multi-word phrase's last word or a small -ing/-ed/-s stem, and only
#           when exactly one visible app resolves. Query.records_query reads
#           appointments (indexed by app and timestamp; sum/count/list, capped),
#           notes, people, places, measures and the Evaluation (always labelled
#           prediction); Query.records_brief composes the place/today/next/tasks/
#           notes/measures/evaluation digest. The controller routes and the
#           browser branches pass the answer through.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use Mojolicious;
use Mojo::Collection;
use Mojo::Transaction::HTTP;
use Mojo::JSON qw(decode_json encode_json);
use Time::Local qw(timelocal timegm);

require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Domain/Recall.pm';
require 'JawnOS/Domain/Query.pm';

# The live db_query's ->hashes is a Mojo::Collection. The double returns the
# same shape, so a ref-ARRAY test in the row helper cannot pass here while the
# app throws every row away.
{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} }) } }


# A fixed clock: Tuesday, December 2 2025 at 15:00 local. TZ is pinned to UTC
# by JawnOSTest, so the period helpers read one calendar.
my $now = timelocal(0, 0, 15, 2, 11, 125) * 1000;

my @appts;
my @app_groups;
my @notes;
my @continent;
my @measure_rows;
my @sql;

sub like_value {
	my (@args) = @_;
	foreach my $arg ( @args ) {
		next unless defined $arg && $arg =~ /^%(.*)%$/s;
		return $1;
	}
	return undef;
}

local *subs::db_query = sub {
	my ($sql, @args) = @_;
	push @sql, { sql => $sql, args => \@args };
	my $l = lc $sql;
	my $like = like_value(@args);
	my $rows = [];
	if ($l =~ /from\s+notes/) {
		$rows = [ @notes ];
		$rows = [ grep { index(lc($_->{'text'} // ''), lc($like)) >= 0 } @{$rows} ] if defined $like;
	}
	elsif ($l =~ /from\s+continent/) {
		$rows = [ @continent ];
		if ($l =~ /app\s*=\s*\?/) {
			my $want = $args[0] // '';
			$rows = [ grep { ($_->{'app'} // '') eq $want } @{$rows} ];
		}
	}
	elsif ($l =~ /from\s+appointments/ && $l =~ /group\s+by\s+app/) {
		$rows = [ @app_groups ];
		if ($l =~ /app\s*=\s*\?/) {
			my $want = $args[0] // '';
			$rows = [ grep { ($_->{'app'} // '') eq $want } @{$rows} ];
		}
	}
	elsif ($l =~ /from\s+appointments/ && $l =~ /measures\s+like/) {
		$rows = [ @measure_rows ];
	}
	elsif ($l =~ /from\s+appointments/) {
		$rows = [ @appts ];
		if ($l =~ /app\s*=\s*\?/) {
			my $want = $args[0] // '';
			$rows = [ grep { ($_->{'app'} // '') eq $want } @{$rows} ];
		}
		if (defined $like) {
			$rows = [ grep { index(lc($_->{'notes'} // ''), lc($like)) >= 0 } @{$rows} ];
		}
	}
	return bless { rows => $rows }, 'FakeQuery';
};

local *Manager::help_app_visible = sub { my $app = $_[0] // ''; return $app eq 'hidden_app' ? 0 : 1; };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 0 };
local *subs::private_revealed = sub { 0 };
local *subs::rightNow = sub { $now };
local *subs::notes_delete_marker = sub { 'deleting' };
local *subs::person_relationships = sub { {} };
local *subs::guide_resolve_target = sub {
	my ($text, %opts) = @_;
	my $key = lc($text // '');
	$key =~ s/^\s+|\s+$//g;
	my %app = (
		programming => 'programming', water => 'water', vape => 'vape',
		home => 'home', me => 'me',
	);
	my %person = (brian => 'brian_blake', 'brian blake' => 'brian_blake');
	my %map = (($opts{'kind'} // '') eq 'person') ? %person : %app;
	return { ok => 1, target => { app => $map{$key}, name => ucfirst($key) } } if $map{$key};
	return { ok => 0, reason => 'none', candidates => [] };
};

# The same calendar period_bounds reads: a day, a Sunday-start week and a month.
local *subs::period_bounds = sub {
	my ($unit, $ts) = @_;
	my @lt = localtime($ts / 1000);
	if ($unit eq 'day') {
		my $begin = timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) * 1000;
		return ($begin, $begin + 86400000, 0);
	}
	if ($unit eq 'week') {
		my $back = $lt[6] % 7;
		my $opens = timegm(0, 0, 0, $lt[3], $lt[4], $lt[5]) - $back * 86400;
		my @d = gmtime($opens);
		my $begin = timelocal(0, 0, 0, $d[3], $d[4], $d[5]) * 1000;
		return ($begin, $begin + 7 * 86400000, 0);
	}
	if ($unit eq 'month') {
		my $index = ($lt[5] + 1900) * 12 + $lt[4];
		my $begin = timelocal(0, 0, 0, 1, $index % 12, int($index / 12)) * 1000;
		my $next = $index + 1;
		my $end = timelocal(0, 0, 0, 1, $next % 12, int($next / 12)) * 1000;
		return ($begin, $end, 0);
	}
	return ();
};

# ------------------------------------------------------------ time-spent phrasing
{
	@appts = (
		{ app => 'programming', type => 'stop', timestamp => $now - 60000, duration => '-3600000' },
		{ app => 'water',       type => 'stop', timestamp => $now - 120000, duration => '-1800000' },
		{ app => 'vape',        type => 'stop', timestamp => $now - 180000, duration => '-600000' },
	);
	my $r = &subs::voice_recall_answer('how much programming have i done this week', { chip_id => 'device123' });
	ok($r && $r->{'handled'}, 'how much X have I done answers');
	is($r->{'mode'}, 'time', 'as a time answer');
	is($r->{'speech'}, 'You spent 1 hour on Programming this week.', 'and sums the named app');

	$r = &subs::voice_recall_answer('how much time have i spent drinking water this week', { chip_id => 'device123' });
	ok($r && $r->{'handled'}, 'a multi-word phrase answers');
	is($r->{'speech'}, 'You spent 30 minutes on Water this week.', 'by resolving its last word to the app');

	$r = &subs::voice_recall_answer('how much time have i spent vaping this week', { chip_id => 'device123' });
	ok($r && $r->{'handled'}, 'an -ing word answers');
	is($r->{'speech'}, 'You spent 10 minutes on Vape this week.', 'by resolving its stem to the app');

	$r = &subs::voice_recall_answer('how many hours have i spent programming this week', { chip_id => 'device123' });
	ok($r && $r->{'handled'}, 'how many hours answers');
	is($r->{'speech'}, 'You spent 1 hour on Programming this week.', 'with the same total');

	$r = &subs::voice_recall_answer('how long have i spent programming this week', { chip_id => 'device123' });
	ok($r && $r->{'handled'}, 'how long answers');
	is($r->{'speech'}, 'You spent 1 hour on Programming this week.', 'with the same total');

	$r = &subs::voice_recall_answer('how much time have i spent on the thing this week', { chip_id => 'device123' });
	ok(!defined $r, 'an app that resolves to nothing is left to the Guide');
}

# ------------------------------------------------------------ records filters and caps
{
	my ($from, $to) = &subs::period_bounds('week', $now);
	@appts = (
		{ app => 'programming', type => 'stop', timestamp => $now - 1000, duration => '-3600000', notes => 'the roof' },
		{ app => 'programming', type => 'stop', timestamp => $now - 2000, duration => '-1800000', notes => 'other' },
		{ app => 'hidden_app',  type => 'stop', timestamp => $now - 3000, duration => '-600000',  notes => 'secret' },
	);
	my $r = &subs::records_query({ kind => 'appointment', app => 'programming', from => $from, to => $to }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'an appointment list answers');
	is(scalar @{ $r->{'rows'} }, 2, 'and reads only the named app');
	like($sql[-1]->{'sql'}, qr/from appointments/, 'the read is over appointments');
	like($sql[-1]->{'sql'}, qr/app = \?/, 'bounded by the app column');
	like($sql[-1]->{'sql'}, qr/cast\(timestamp as integer\) >= \?/, 'and by the timestamp column');
	is($sql[-1]->{'args'}->[0], 'programming', 'the app is a bound parameter');
	ok((grep { defined $_ && $_ eq $from } @{ $sql[-1]->{'args'} }), 'the from bound is a parameter');

	# A model can hand the period over in Unix seconds or microseconds; the log
	# stores milliseconds, so a strict compare would exclude every row and read
	# as "no time recorded". Both units land on the same window.
	$r = &subs::records_query({ kind => 'appointment', app => 'programming', from => int($from / 1000), to => int($to / 1000) }, { chip_id => 'device123' });
	is($sql[-1]->{'args'}->[1], $from, 'a from bound in Unix seconds is read as milliseconds');
	is($sql[-1]->{'args'}->[2], $to, 'and so is the to bound');
	$r = &subs::records_query({ kind => 'appointment', app => 'programming', from => $from * 1000, to => $to * 1000 }, { chip_id => 'device123' });
	is($sql[-1]->{'args'}->[1], $from, 'a from bound in microseconds is read as milliseconds');
	$r = &subs::records_query({ kind => 'appointment', app => 'programming', from => $to, to => $from }, { chip_id => 'device123' });
	is($sql[-1]->{'args'}->[1], $from, 'a reversed pair is put back in order');
	$r = &subs::records_query({ kind => 'appointment', app => 'programming', from => 'yesterday', to => 'today' }, { chip_id => 'device123' });
	unlike($sql[-1]->{'sql'}, qr/cast\(timestamp as integer\) >= \?/, 'a bound that is not a number is no bound at all');

	$r = &subs::records_query({ kind => 'appointment', app => 'programming', text => 'roof' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'a text filter answers');
	is(scalar @{ $r->{'rows'} }, 1, 'and matches only the note text');
	like($sql[-1]->{'sql'}, qr/notes like \?/, 'the text is a LIKE parameter');

	@appts = map { { app => 'programming', type => 'stop', timestamp => $now - $_ * 1000, duration => '-1000', notes => 'row ' . $_ } } 1 .. 150;
	$r = &subs::records_query({ kind => 'appointment', app => 'programming', limit => 500 }, { chip_id => 'device123' });
	is(scalar @{ $r->{'rows'} }, 100, 'the list is capped at 100');
	is($sql[-1]->{'args'}->[-1], 100, 'and the cap is the bound parameter');

	# A named sum is read row by row through the visibility gate Recall uses;
	# a whole-house sum keeps the grouped rollup shape.
	@appts = (
		{ app => 'programming', type => 'stop', timestamp => $now - 1000, duration => '-3600000', notes => 'a' },
		{ app => 'programming', type => 'stop', timestamp => $now - 2000, duration => '-1800000', notes => 'b' },
		{ app => 'hidden_app',  type => 'stop', timestamp => $now - 3000, duration => '-600000',  notes => 'secret' },
	);
	@app_groups = (
		{ app => 'programming', count => 2, duration => 5400000 },
		{ app => 'hidden_app',  count => 1, duration => 600000 },
	);
	$r = &subs::records_query({ kind => 'appointment', app => 'programming', aggregate => 'sum_duration' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'a named sum answers');
	is($r->{'rows'}->[0]->{'seconds'}, 5400, 'the sum is read in seconds');
	is($r->{'speech'}, 'You spent 1 hour 30 minutes on Programming.', 'and spoken as a duration');
	like($sql[-1]->{'sql'}, qr/from appointments/, 'the named sum reads the rows');
	like($sql[-1]->{'sql'}, qr/app = \?/, 'bounded by the app column');
	like($sql[-1]->{'sql'}, qr/order by cast\(timestamp as integer\) asc/, 'and walks the rows in time order');
	unlike($sql[-1]->{'sql'}, qr/group by app/, 'not the grouped shape, so the row gate applies');

	$r = &subs::records_query({ kind => 'appointment', aggregate => 'sum_duration' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'the whole-house sum answers');
	is(scalar @{ $r->{'rows'} }, 1, 'and a hidden app is not named');
	is($r->{'rows'}->[0]->{'app'}, 'programming', 'only the visible app is kept');
	like($sql[-1]->{'sql'}, qr/sum\(abs\(cast\(duration as integer\)\)\)/, 'time is abs(duration) in SQL');
	like($sql[-1]->{'sql'}, qr/group by app/, 'from the same grouped shape the rollup builds');

	$r = &subs::records_query({ kind => 'appointment', app => 'programming', aggregate => 'count' }, { chip_id => 'device123' });
	is($r->{'rows'}->[0]->{'count'}, 2, 'a named count reads the visible rows');
	like($r->{'speech'}, qr/2 records for Programming/, 'and says how many');

	@notes = (
		{ uuid => 'n1', app => 'notes', timestamp => $now - 1000, text => 'The roof needs fixing' },
		{ uuid => 'n2', app => 'notes', timestamp => $now - 2000, text => 'Buy milk' },
	);
	$r = &subs::records_query({ kind => 'note', text => 'roof' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'a note query answers');
	is(scalar @{ $r->{'rows'} }, 1, 'and filters its text');
	like($r->{'speech'}, qr/roof needs fixing/, 'the newest matching note is spoken');
	like($sql[-1]->{'sql'}, qr/from notes/, 'the read is over notes');

	@notes = map { { uuid => "n$_", app => 'notes', timestamp => $now - $_ * 1000, text => "note $_" } } 1 .. 150;
	$r = &subs::records_query({ kind => 'note', limit => 500 }, { chip_id => 'device123' });
	is(scalar @{ $r->{'rows'} }, 100, 'notes are capped at 100 too');

	@appts = ( { app => 'brian_blake', type => 'stop', timestamp => $now - 1000, duration => '-600000' } );
	$r = &subs::records_query({ kind => 'person', person => 'brian' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'a person query answers');
	is(scalar @{ $r->{'rows'} }, 1, 'through the people resolver');
	like($r->{'speech'}, qr/Brian Blake/, 'and names the person');

	@continent = ( { app => 'home', latitude => '40.1', longitude => '-75.2', timestamp => $now - 1000 } );
	$r = &subs::records_query({ kind => 'place', place => 'home' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'a place query answers');
	is(scalar @{ $r->{'rows'} }, 1, 'from the recorded fixes');
	like($sql[-1]->{'sql'}, qr/from continent/, 'the read is over the place track');

	@measure_rows = (
		{ uuid => 'm1', app => 'me', timestamp => $now - 1000, measures => encode_json([ { weight => 172.4, ts => $now - 1000 } ]) },
		{ uuid => 'm2', app => 'me', timestamp => $now - 2000, measures => encode_json([ { sleep => 7.5, ts => $now - 2000 } ]) },
	);
	$r = &subs::records_query({ kind => 'measure', text => 'weight' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'a measure query answers');
	is(scalar @{ $r->{'rows'} }, 1, 'and filters to the named measure');
	is($r->{'rows'}->[0]->{'measure'}, 'weight', 'the reading is keyed by its measure');
	is($r->{'rows'}->[0]->{'value'}, '172.4', 'and keeps its value');
	like($r->{'speech'}, qr/weight was 172\.4/, 'and is spoken');

	local *subs::evaluation_headline_list = sub { [ { timestamp => $now, headline => 'Your week is calmer.' } ] };
	local *subs::evaluation_report_for = sub { {} };
	$r = &subs::records_query({ kind => 'evaluation', app => 'programming' }, { chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'an evaluation query answers');
	is($r->{'rows'}->[0]->{'label'}, 'prediction', 'and labels the row a prediction');
	like($r->{'speech'}, qr/prediction/, 'the speech says it is a prediction');
	like($r->{'rows'}->[0]->{'headline'}, qr/calmer/, 'and carries the headline');

	# A recorded fact is never labelled a prediction.
	@appts = ( { app => 'programming', type => 'stop', timestamp => $now - 1000, duration => '-1000', notes => 'plain' } );
	$r = &subs::records_query({ kind => 'appointment', app => 'programming' }, { chip_id => 'device123' });
	ok(!exists $r->{'rows'}->[0]->{'label'}, 'an appointment row carries no prediction label');
}

# ------------------------------------------------------------ the briefing
{
	@notes = ( { uuid => 'n1', app => 'notes', timestamp => $now - 1000, text => 'The roof needs fixing' } );
	@measure_rows = (
		{ uuid => 'm1', app => 'me', timestamp => $now - 1000, measures => encode_json([ { weight => 172.4, ts => $now - 1000 } ]) },
		{ uuid => 'm2', app => 'me', timestamp => $now - 2000, measures => encode_json([ { sleep => 7.5, ts => $now - 2000 } ]) },
	);
	local *subs::_voice_funnel_place_here = sub { { handled => 1, kind => 'place', speech => 'You are at Home.' } };
	local *subs::voice_funnel_agenda_answer = sub {
		my ($text) = @_;
		return { handled => 1, speech => 'Nothing is on today.' } if $text =~ /today/;
		return { handled => 1, speech => 'Your next appointment is Dentist at 3pm on Wednesday, December 3.' };
	};
	local *subs::_voice_funnel_task_apps = sub { ('email') };
	local *subs::_voice_funnel_task_list = sub { [ { task => 'Pay the roof', completed => '' } ] };
	local *subs::_voice_funnel_task_open = sub { 1 };
	local *subs::evaluation_headline_list = sub { [ { timestamp => $now, headline => 'Your sleep is trending up.' } ] };
	local *subs::evaluation_report_for = sub { {} };

	my $r = &subs::records_brief({ chip_id => 'device123' });
	ok($r && $r->{'ok'}, 'the brief answers');
	ok(ref $r->{'sections'} eq 'HASH', 'with named sections');
	for my $key (qw(place today next tasks notes measures evaluation)) {
		ok(exists $r->{'sections'}->{$key}, "the brief has a $key section");
	}
	is($r->{'sections'}->{'evaluation'}->{'label'}, 'prediction', 'the evaluation section is labelled a prediction');
	like($r->{'speech'}, qr/prediction/, 'and the spoken digest says so');
	like($r->{'speech'}, qr/You are at Home/, 'the digest carries the current place');
	like($r->{'speech'}, qr/open task/, 'and the open tasks');
}

# ------------------------------------------------------------ the Guide tool
{
	require './perl/gb/03_engines_and_tools.pl';
	my ($records) = grep { ($_->{'name'} // '') eq 'records' } @gb::guide_tools;
	ok($records, 'the records tool is declared');
	ok($records && $records->{'args'}->{'kind'}, 'records takes a kind');
	ok($records && $records->{'args'}->{'aggregate'}, 'and an aggregate');
	ok($records && $records->{'args'}->{'limit'}, 'and a limit');
	like($records->{'example'} // '', qr/"kind":"appointment"/, 'with an example question');
	my ($brief) = grep { ($_->{'name'} // '') eq 'brief' } @gb::guide_tools;
	ok($brief, 'the brief tool is declared');
	my ($recall) = grep { ($_->{'name'} // '') eq 'recall' } @gb::guide_tools;
	like($recall->{'desc'} // '', qr/how much programming have I done this week/, 'recall names the general phrasing');
}

# ------------------------------------------------------------ the route and the browser
{
	require 'JawnOS/Routes.pm';
	require 'JawnOS/Controller/manager_help.pm';
	require 'JawnOS/Controller/manager_records.pm';

	my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	is($route{'get /manager/help/records'}, 'action_37713', 'the records route names its action');
	is($route{'get /manager/help/brief'}, 'action_37714', 'the brief route names its action');
	ok(defined &main::Manager::action_37713, 'the records action exists');
	ok(defined &main::Manager::action_37714, 'the brief action exists');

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
	local *subs::records_query = sub {
		my ($filters, $meta) = @_;
		return { ok => 1, speech => 'kind=' . ($filters->{'kind'} // '') . ' device=' . ($meta->{'chip_id'} // ''), rows => [ { kind => 'x' } ] };
	};
	my $c = $controller->('/manager/help/records');
	$c->req->url->query({ kind => 'appointment', app => 'programming', aggregate => 'sum_duration' });
	&main::Manager::action_37713($c);
	my $r = $c->res->json;
	ok($r && $r->{'ok'}, 'the records route answers');
	like($r->{'speech'}, qr/kind=appointment/, 'the kind reaches the query');
	like($r->{'speech'}, qr/device=device123/, 'and the screen device is passed');
	ok(ref $r->{'rows'} eq 'ARRAY' && @{ $r->{'rows'} }, 'the rows come back');

	local *subs::records_brief = sub {
		my ($meta) = @_;
		return { ok => 1, speech => 'brief device=' . ($meta->{'chip_id'} // ''), sections => { place => { speech => 'Here.' } } };
	};
	$c = $controller->('/manager/help/brief');
	&main::Manager::action_37714($c);
	$r = $c->res->json;
	ok($r && $r->{'ok'}, 'the brief route answers');
	like($r->{'speech'}, qr/device=device123/, 'and passes the screen device');
	ok(ref $r->{'sections'} eq 'HASH' && $r->{'sections'}->{'place'}, 'the sections come back');
}

{
	my $js = read_file('public/js/manager/help.js');
	like($js, qr/a\.action === 'records'/, 'the Associate has a records branch');
	like($js, qr{\$\.get\('/manager/help/records'}s, 'it asks the records route');
	like($js, qr/kind: a\.kind/, 'and passes the kind');
	like($js, qr/aggregate: a\.aggregate/, 'and the aggregate');
	like($js, qr/a\.action === 'brief'/, 'the Associate has a brief branch');
	like($js, qr{\$\.get\('/manager/help/brief'}s, 'it asks the brief route');
	like($js, qr/I could not read those records\./, 'with a records failure line');
	like($js, qr/I could not put a briefing together\./, 'and a brief failure line');
}

done_testing();
