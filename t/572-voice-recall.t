# tests-for: lib/JawnOS/Domain/Recall.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/help.js perl/gb/03_engines_and_tools.pl perl/help/topics_people.pl
# covers:    The model-free recall resolver answers the appointment and people
#           analytics from the rows already in `appointments` and `settings`:
#           what was being done at a clock time on a day (interval overlap on
#           timestamp + abs(duration)), the longest time on one app, the total
#           time on an app in a period, who the relationship settings call a
#           friend, who was seen in a period, who has not been seen in a span,
#           when a person was last called or texted, and who got the most time.
#           An ambiguous app/person/period, or a shape with no rows, returns
#           undef so the Guide keeps the turn. The fast path runs it after the
#           measure resolver and before the weather/person/place/agenda/history
#           resolvers; the Guide tool and the /manager/help/recall route and the
#           Associate's browser branch pass the same structured arguments.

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
use Time::Local qw(timelocal timegm);

require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Domain/Recall.pm';

# The live db_query's ->hashes is a Mojo::Collection. The double returns the
# same shape, so a ref-ARRAY test in the row helper cannot pass here while the
# app throws every row away.
{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} }) } }


# A fixed clock: Tuesday, December 2 2025 at 15:00 local. The period helpers are
# stubbed below so every test reads the same calendar the resolver does.
my $now = timelocal(0, 0, 15, 2, 11, 125) * 1000;

my @appts;
my @person_apps = qw(casey_blake dana_lee jim_eastman al_eastman);
my @sql;

local *subs::db_query = sub {
	my ($sql, @args) = @_;
	push @sql, { sql => $sql, args => \@args };
	my $rows = $sql =~ /from\s+people/ ? [ map { { app => $_ } } @person_apps ]
		: $sql =~ /from\s+appointments/ ? [ @appts ]
		: [];
	return bless { rows => $rows }, 'FakeQuery';
};
local *Manager::help_app_visible = sub { my $app = $_[0] // ''; return $app eq 'hidden_app' ? 0 : 1; };
local *Manager::help_search = sub { return { apps => [] } };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 0 };
local *subs::private_revealed = sub { 0 };
local *subs::rightNow = sub { $now };
# These fixtures are pinned to UTC; the house-zone day boundary is covered by
# t/601-day-boundary-zone.t. Load Clock first so its own definition cannot
# replace this stub when the loader reaches it.
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };
local *subs::person_relationships = sub {
	return {
		casey_blake     => { value => 'friend',   rating => 1 },
		dana_lee        => { value => 'friend',   rating => 1 },
		stranger_person => { value => 'stranger', rating => 2 },
	};
};
local *subs::guide_resolve_target = sub {
	my ($text, %opts) = @_;
	my $key = lc($text // '');
	$key =~ s/^\s+|\s+$//g;
	my %app = (programming => 'programming', water => 'water', vape => 'vape', home => 'home', riverside => 'riverside');
	my %person = (
		casey => 'casey_blake', 'casey blake' => 'casey_blake',
		'jim eastman' => 'jim_eastman', 'al eastman' => 'al_eastman',
	);
	if (($opts{'kind'} // '') eq 'person' && $key eq 'jam eastman') {
		return { ok => 0, reason => 'ambiguous', candidates => [ { app => 'jim_eastman', name => 'Jim Eastman', score => 30 } ] };
	}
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
		my $end = $begin + 7 * 86400000;
		return ($begin, $end, 0);
	}
	if ($unit eq 'month') {
		my $index = ($lt[5] + 1900) * 12 + $lt[4];
		my $begin = timelocal(0, 0, 0, 1, $index % 12, int($index / 12)) * 1000;
		my $next = $index + 1;
		my $end = timelocal(0, 0, 0, 1, $next % 12, int($next / 12)) * 1000;
		return ($begin, $end, 0);
	}
	if ($unit eq 'year') {
		my $y = $lt[5] + 1900;
		return (timelocal(0, 0, 0, 1, 0, $y) * 1000, timelocal(0, 0, 0, 1, 0, $y + 1) * 1000, 0);
	}
	return ();
};

sub answer {
	my ($text) = @_;
	return &subs::voice_recall_answer($text, { chip_id => 'device123' });
}

# ------------------------------------------------------------ what was I doing
{
	my @lt = localtime($now / 1000);
	my @yd = localtime(($now - 86400000) / 1000);
	my $yesterday_3pm = timelocal(0, 0, 15, $yd[3], $yd[4], $yd[5]) * 1000;
	@appts = (
		{ app => 'programming', type => 'start', timestamp => $yesterday_3pm - 600000, duration => '-1200000', notes => '' },
	);
	my $r = answer('what was i doing at 3pm yesterday');
	ok($r && $r->{'handled'}, 'the doing question answers from the row that covers the moment');
	is($r->{'mode'}, 'doing', 'the answer names the doing mode');
	is($r->{'speech'}, 'At 3pm yesterday you were doing Programming.',
		'the speech names the clock, the day and the app');
	like($sql[-1]->{'sql'}, qr/from appointments/, 'the doing read is over appointments');

	@appts = ();
	ok(!defined answer('what was i doing at 3pm yesterday'), 'no covering row falls through to the Guide');
	@appts = ( { app => 'programming', type => 'start', timestamp => $yesterday_3pm - 600000, duration => '-1200000' } );
	ok(!defined answer('what was i doing at 3pm'), 'a clock with no day is too ambiguous to answer');

	@appts = ( { app => 'hidden_app', type => 'start', timestamp => $yesterday_3pm - 600000, duration => '-1200000' } );
	ok(!defined answer('what was i doing at 3pm yesterday'), 'a hidden app is not named by the recall answer');
}

# ------------------------------------------------------------ longest
{
	@appts = (
		{ app => 'programming', type => 'stop', timestamp => $now - 2 * 86400000, duration => '-3600000' },
		{ app => 'programming', type => 'stop', timestamp => $now - 86400000,     duration => '-7200000' },
	);
	my $r = answer(q{what's the longest i've spent programming});
	ok($r && $r->{'handled'}, 'the longest question answers');
	is($r->{'mode'}, 'longest', 'the answer names the longest mode');
	like($r->{'speech'}, qr/longest you have spent on Programming was 2 hours/, 'the speech reads the longest span');
	like($r->{'speech'}, qr/, on /, 'and names the moment it happened');

	@appts = ();
	ok(!defined answer(q{what's the longest i've spent programming}), 'an app with no rows falls through');
}

# ------------------------------------------------------------ time spent
{
	@appts = ( { app => 'programming', type => 'stop', timestamp => $now - 60000, duration => '-5400000' } );
	my $r = answer('how much time did i spend on programming this week');
	ok($r && $r->{'handled'}, 'the time-spent question answers');
	is($r->{'mode'}, 'time', 'the answer names the time mode');
	is($r->{'speech'}, 'You spent 1 hour 30 minutes on Programming this week.',
		'the speech sums the durations in the period');
	like($sql[-1]->{'sql'}, qr/cast\(timestamp as integer\) < \?/, 'the query bounds the period end');
	like($sql[-1]->{'sql'}, qr/cast\(stop_timestamp as integer\) > \?/, 'and lets a session that began earlier reach into it');
	ok(!defined answer('how much time did i spend on programming'), 'a question with no period is ambiguous');

	@appts = ( { app => 'programming', type => 'stop', timestamp => $now - 60000, duration => '-5400000' } );
	$r = answer('how much programming have i done this week');
	ok($r && $r->{'handled'}, 'the "how much have I done" phrasing answers');
	is($r->{'speech'}, 'You spent 1 hour 30 minutes on Programming this week.', 'and sums the same app');

	@appts = ( { app => 'water', type => 'stop', timestamp => $now - 60000, duration => '-1800000' } );
	$r = answer('how much time have i spent drinking water this week');
	ok($r && $r->{'handled'}, 'a multi-word phrase reaches its last word');
	is($r->{'speech'}, 'You spent 30 minutes on Water this week.', 'and sums the water app');

	@appts = ( { app => 'vape', type => 'stop', timestamp => $now - 60000, duration => '-600000' } );
	$r = answer('how much time have i spent vaping this week');
	ok($r && $r->{'handled'}, 'the -ing stem reaches the app');
	is($r->{'speech'}, 'You spent 10 minutes on Vape this week.', 'and sums the vape app');

	@appts = ( { app => 'programming', type => 'stop', timestamp => $now - 60000, duration => '-5400000' } );
	$r = answer('how many hours have i spent programming this week');
	ok($r && $r->{'handled'}, 'the "how many hours" phrasing answers');
	is($r->{'speech'}, 'You spent 1 hour 30 minutes on Programming this week.', 'and reads the same total');

	$r = answer('how long have i spent programming this week');
	ok($r && $r->{'handled'}, 'the "how long" phrasing answers');
	is($r->{'speech'}, 'You spent 1 hour 30 minutes on Programming this week.', 'and reads the same total');
}

# ------------------------------------------------------------ period overlap and all time
{
	# $now is Tuesday Dec 2 2025 15:00 UTC; the month began Dec 1 00:00 UTC.
	my ($month_begin) = &subs::period_bounds('month', $now);
	@appts = (
		# opened in November, closed 2h into December
		{ app => 'riverside', type => 'stop', timestamp => $month_begin - 10 * 3600000,
		  stop_timestamp => $month_begin + 2 * 3600000, duration => -12 * 3600000 },
		# a session wholly inside December
		{ app => 'riverside', type => 'stop', timestamp => $month_begin + 5 * 3600000,
		  stop_timestamp => $month_begin + 6 * 3600000, duration => -3600000 },
		# still running: Dec 1 07:00 (after the stop) to now (32h)
		{ app => 'riverside', type => 'start', timestamp => $month_begin + 7 * 3600000, duration => -1 },
		# a note with a duration is not time spent
		{ app => 'riverside', type => 'note', timestamp => $month_begin + 4 * 3600000, duration => 600000 },
	);
	my $r = answer('how much time did i spend on riverside this month');
	ok($r && $r->{'handled'}, 'the month time answers across a session that began in November');
	is($r->{'speech'}, 'You spent 35 hours on Riverside this month.',
		'December gets the 2h tail of November plus the 1h session and the running 32h; the note is not counted');
}
{
	@appts = (
		{ app => 'home', type => 'stop', timestamp => $now - 12 * 3600000,
		  stop_timestamp => $now - 11 * 3600000, duration => -3600000 },
		{ app => 'home', type => 'start', timestamp => $now - 10 * 3600000, duration => -1 },
		{ app => 'riverside', type => 'stop', timestamp => $now - 20 * 3600000,
		  stop_timestamp => $now - 19 * 3600000, duration => -3600000 },
		{ app => 'riverside', type => 'note', timestamp => $now - 18 * 3600000, duration => 600000 },
	);
	my $r = subs::voice_recall_action(
		{ mode => 'time', app => 'home and riverside', period => 'all time' },
		{ chip_id => 'device123' },
	);
	ok($r && $r->{'handled'}, 'a two-app total for all time answers');
	is($r->{'speech'}, 'You spent 12 hours on Home and Riverside in total.',
		'home 1h + 10h running and riverside 1h; the note is not counted');
}

# ------------------------------------------------------------ time spent with a person
{
	@appts = (
		{ app => 'jim_eastman', type => 'stop', timestamp => $now - 2 * 3600000, duration => '-1800000' },
		{ app => 'jim_eastman', type => 'stop', timestamp => $now - 3600000,     duration => '-1800000' },
		{ app => 'al_eastman',  type => 'stop', timestamp => $now - 1800000,     duration => '-7200000' },
	);
	my $r = answer('how much time have i spent with jim eastman this year');
	ok($r && $r->{'handled'}, 'the time-with-person question answers');
	is($r->{'mode'}, 'time', 'in time mode');
	is($r->{'person'} // '', 'jim_eastman', 'naming Jim Eastman');
	is($r->{'seconds'}, 3600, 'summing only Jim\'s rows, not Al\'s');
	is($r->{'speech'}, 'You spent 1 hour with Jim Eastman this year.',
		'speaking with the person, not on the app');
	my $act = &subs::voice_recall_action(
		{ mode => 'time', person => 'jim eastman', period => 'this year' },
		{ chip_id => 'device123' },
	);
	ok($act && $act->{'handled'}, 'the structured person field reaches the resolver');
	is($act->{'speech'}, 'You spent 1 hour with Jim Eastman this year.',
		'and builds the spent-with sentence from the person field');
	ok(!defined answer('how much time have i spent with jam eastman this year'),
		'a near-miss person name declines rather than guessing');
	@appts = ();
}

# ------------------------------------------------------------ friends
{
	my $r = answer('who are my friends');
	ok($r && $r->{'handled'}, 'the friends question answers');
	is($r->{'speech'}, 'Your friends are Casey Blake and Dana Lee.', 'only relationship=friend is named');
}

# ------------------------------------------------------------ seen last week
{
	my ($begin) = &subs::period_bounds('week', $now - 7 * 86400000);
	@appts = (
		{ app => 'casey_blake', type => 'stop', timestamp => $begin + 3600000, duration => '-600000' },
		{ app => 'dana_lee',    type => 'stop', timestamp => $now - 60000,      duration => '-600000' },
	);
	my $r = answer('who did i see last week');
	ok($r && $r->{'handled'}, 'the seen question answers');
	is($r->{'speech'}, 'Last week you saw Casey Blake.', 'it names only the person seen in the period');

	@appts = ();
	ok(!defined answer('who did i see last week'), 'a period with nobody in it falls through');
}

# ------------------------------------------------------------ unseen
{
	@appts = (
		{ app => 'casey_blake', type => 'stop', timestamp => $now - 60 * 86400000, duration => '-600000' },
		{ app => 'dana_lee',    type => 'stop', timestamp => $now - 2 * 86400000,  duration => '-600000' },
	);
	my $r = answer(q{who haven't i seen in a month});
	ok($r && $r->{'handled'}, 'the unseen question answers');
	is($r->{'speech'}, 'You have not seen Casey Blake in a month.', 'it names only the person older than the span');

	@appts = ();
	ok(!defined answer(q{who haven't i seen in a month}), 'nobody seen at all is not the unseen answer');
}

# ------------------------------------------------------------ last talk
{
	@appts = (
		{ app => 'casey_blake', type => 'sms',  timestamp => $now - 3 * 86400000 },
		{ app => 'casey_blake', type => 'stop', subtype => 'phone', timestamp => $now - 86400000 },
	);
	my $r = answer('when did i last talk to casey');
	ok($r && $r->{'handled'}, 'the last-talk question answers');
	like($r->{'speech'}, qr/^You last talked to Casey Blake on /, 'the speech names the newest call or text');
	like($sql[-1]->{'sql'}, qr/type = 'sms' or subtype = 'phone'/, 'the read is calls and texts under the person app');

	@appts = ();
	ok(!defined answer('when did i last talk to casey'), 'no call or text falls through');
}

# ------------------------------------------------------------ most time
{
	@appts = (
		{ app => 'casey_blake', type => 'stop', timestamp => $now - 60000, duration => '-7200000' },
		{ app => 'dana_lee',    type => 'stop', timestamp => $now - 60000, duration => '-3600000' },
	);
	my $r = answer('who did i spend the most time with this month');
	ok($r && $r->{'handled'}, 'the most-time question answers');
	like($r->{'speech'}, qr/^You spent the most time with Casey Blake this month, 2 hours\.$/,
		'the speech names the person with the largest sum');

	@appts = (
		{ app => 'casey_blake', type => 'stop', timestamp => $now - 60000, duration => '-3600000' },
		{ app => 'dana_lee',    type => 'stop', timestamp => $now - 60000, duration => '-3600000' },
	);
	ok(!defined answer('who did i spend the most time with this month'), 'a tie is left to the Guide');
}

# ------------------------------------------------------------ ambiguity
{
	local *subs::guide_resolve_target = sub {
		return { ok => 0, reason => 'ambiguous', candidates => [ {}, {} ] };
	};
	ok(!defined answer('when did i last talk to casey'), 'an ambiguous person falls through');
	ok(!defined answer(q{what's the longest i've spent programming}), 'an ambiguous app falls through');
}

# ------------------------------------------------------------ the Guide tool
{
	require './perl/gb/03_engines_and_tools.pl';
	my ($tool) = grep { ($_->{'name'} // '') eq 'recall' } @gb::guide_tools;
	ok($tool, 'the recall tool is declared for the Guide');
	ok($tool && $tool->{'args'}->{'mode'}, 'the recall tool takes a mode');
	ok($tool && $tool->{'args'}->{'when'}, 'and a when');
	ok($tool && $tool->{'args'}->{'period'}, 'and a period');
	ok($tool && $tool->{'args'}->{'app'}, 'and an app');
	ok($tool && $tool->{'args'}->{'person'}, 'and a person');
	ok(help::live_verb_names()->{'recall'}, 'the Guide vocabulary carries recall');
	my $people_verbs = &subs::voice_funnel_verbs({ app => 'people' }, 'people');
	ok($people_verbs->{'recall'}, 'a scoped People turn offers recall');
	my $weather_verbs = &subs::voice_funnel_verbs({ app => 'weather' }, 'weather');
	ok(!$weather_verbs->{'recall'}, 'a scoped Weather turn does not offer recall');

	@appts = ( { app => 'programming', type => 'stop', timestamp => $now - 60000, duration => '-5400000' } );
	my $r = &subs::voice_recall_action({ mode => 'time', app => 'programming', period => 'this week' }, { chip_id => 'device123' });
	ok($r && $r->{'handled'}, 'the structured tool arguments reach the resolver');
	is($r->{'kind'}, 'recall', 'and the answer is a recall answer');
}

# ------------------------------------------------------------ fast-path ordering
{
	@appts = ( { app => 'casey_blake', type => 'sms', timestamp => $now - 86400000 } );
	local *subs::voice_funnel_person_answer = sub { die 'person ran before recall' };
	local *subs::voice_funnel_place_answer  = sub { die 'place ran before recall' };
	local *subs::voice_funnel_agenda_answer = sub { die 'agenda ran before recall' };
	local *subs::voice_funnel_history_answer = sub { die 'history ran before recall' };
	my $fast = &subs::voice_funnel_fast('when did i last talk to casey', { chip_id => 'device123' });
	ok($fast && $fast->{'kind'} eq 'recall', 'the fast path claims a recall question before person/place/agenda/history');
}

{
	local *subs::voice_funnel_person_answer = sub { undef };
	local *subs::voice_funnel_place_answer  = sub { undef };
	local *subs::voice_funnel_agenda_answer = sub { undef };
	local *subs::voice_funnel_history_answer = sub { { handled => 1, kind => 'history', speech => 'History.' } };
	my $fast = &subs::voice_funnel_fast('when did i last see casey', { chip_id => 'device123' });
	ok($fast && $fast->{'kind'} eq 'history', 'recall leaving a question undef lets history keep its turn');
}

# ------------------------------------------------------------ the route and screen
{
	require 'JawnOS/Routes.pm';
	require 'JawnOS/Controller/manager_help.pm';

	my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	is($route{'get /manager/help/recall'}, 'action_37710', 'the recall route names its action');
	ok(defined &main::Manager::action_37710, 'the recall action exists');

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
	local *subs::voice_recall_action = sub {
		my ($args, $meta) = @_;
		return {
			handled => 1,
			speech => 'mode=' . ($args->{'mode'} // '') . ' when=' . ($args->{'when'} // '')
				. ' period=' . ($args->{'period'} // '') . ' app=' . ($args->{'app'} // '')
				. ' person=' . ($args->{'person'} // '') . ' device=' . ($meta->{'chip_id'} // ''),
		};
	};
	my $c = $controller->('/manager/help/recall');
	$c->req->url->query({ mode => 'doing', when => '3pm yesterday', period => 'this week', app => 'programming', person => 'Casey' });
	&main::Manager::action_37710($c);
	my $r = $c->res->json;
	ok($r && $r->{'ok'}, 'the recall route answers');
	like($r->{'speech'}, qr/mode=doing/, 'the mode reaches the resolver');
	like($r->{'speech'}, qr/when=3pm yesterday/, 'the when reaches the resolver');
	like($r->{'speech'}, qr/period=this week/, 'the period reaches the resolver');
	like($r->{'speech'}, qr/app=programming/, 'the app reaches the resolver');
	like($r->{'speech'}, qr/person=Casey/, 'the person reaches the resolver');
	like($r->{'speech'}, qr/device=device123/, 'and the screen device is passed through');

	$c = $controller->('/manager/help/recall');
	&main::Manager::action_37710($c);
	my $bare = $c->res->json;
	ok($bare && !$bare->{'ok'}, 'a no-mode recall call is an error');
	like($bare->{'error'}, qr/recall/i, 'and says what to ask');
}

{
	my $js = read_file('public/js/manager/help.js');
	my ($recall_call) = $js =~ m{(^\s*\$\.get\('/manager/help/recall'.*$)}m;
	ok($recall_call, 'the Associate asks for a recall answer');
	like($recall_call // '', qr/mode: a\.mode/, 'the recall branch passes the mode');
	like($recall_call // '', qr/when: a\.when/, 'and the when');
	like($recall_call // '', qr/period: a\.period/, 'and the period');
	like($recall_call // '', qr/app: a\.app/, 'and the app');
	like($recall_call // '', qr/person: a\.person/, 'and the person');
	like($js, qr/a\.action === 'recall'/, 'and has a recall branch');
	like($js, qr/could not find that in your records/i, 'with a failure line');
}

done_testing();
