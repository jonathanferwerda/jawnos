# tests-for: lib/JawnOS/Domain/GuideInventory.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    the Guide's inventory_query tool: one hundred questions about the
#           data /manager/inventory/details shows - the panel cards, every
#           display (occurences, duration, quantity, total, amount, steps,
#           weight) under sum/average/high/low/count over minute-to-year
#           windows (this/last/next/Nlast, average/total scopes, period words,
#           all time), compare/series/trend/share/profile/running/first/last/
#           next/span/gap/extreme/movements/measures/budget/streak/active/
#           empty, event filtering, and a session split across midnight the
#           way the panel splits it. Plus the tool's declaration (jawncode +
#           fallback), route, controller, browser branch and read-verb maps.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-invquery-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);   # a Saturday; the week began Sunday November 1
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value, $subsetting) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, subsetting, uuid, server_time) values (?,?,?,?,?,?,?)',
		$setting, $value, $app, $device, $subsetting, 'set-' . $set_n, $now);
}
setting('testing', 'app_measures', '{"steps":{"type":"number"},"weight":{"type":"number","unit":"lb"}}');
setting('testing', 'measure_calc', 'average', 'weight');
setting('testing', 'unit', 'g');
setting('testing', 'budget', '4/day');

my $row_n = 0;
sub appt {
	my ($app, $at, $duration_ms, $type, $quantity, $total, $steps, $weight) = @_;
	$row_n++;
	my $measures = '';
	if (defined $steps) {
		$measures = '[{"steps":"' . $steps . '","weight":"' . $weight . '","ts":"' . $at . '","timestamp":"' . $at . '","uuid":"m' . $row_n . '"}]';
	}
	$db->query(
		'insert into appointments (uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source) values (?,?,?,?,?,?,?,?,?,?,?,?,?)',
		'inv-' . $row_n, $app, '', $type, $at, $duration_ms, $total, $quantity, $total, 'g', $measures, $at, '',
	);
}

# testing: one last-year row, one in February, four this week inside the
# anchor day, one still running since 11:00, one tomorrow.
appt('testing', ts(2025, 12, 31, 10), -3600000,   'stop',   2, 5,  9000, 300);
appt('testing', ts(2026, 2, 1, 10),   -1800000,   'stop',   1, 7,  4000, 200);
appt('testing', ts(2026, 11, 1, 10),  -3600000,   'stop',   3, 5,  3000, 190);
appt('testing', ts(2026, 11, 3, 10),  -7200000,   'stop',   4, 20, 2000, 180);
appt('testing', ts(2026, 11, 7, 9),   -3600000,   'stop',   5, 10, 1000, 170);
appt('testing', ts(2026, 11, 7, 10),  -10800000,  'stop',   6, 30, 500,  160);
appt('testing', ts(2026, 11, 7, 11),  0,          'start',  '', '', undef, undef);
appt('testing', ts(2026, 11, 8, 10),  -3600000,   'stop',   1, 3,  100,  150);
# testingser: one session crossing midnight into the anchor day.
appt('testingser', ts(2026, 11, 6, 23), -7200000, 'stop',  '', '', undef, undef);

# ------------------------------------------------------------ the hundred questions
my $A = { app => 'testing', timestamp => $now };
sub qa { return { %{$A}, %{ $_[0] } } }

my @vectors = (
	# the panel cards, first/last/next, span and gaps (1-8)
	[ 'How much testing have I logged in all?', qa({ mode => 'summary' }), qr/8 records.*10h 30m/s ],
	[ 'When did I first record testing?', qa({ mode => 'first' }), qr/Wednesday, December 31, 2025/ ],
	[ 'When did I last record testing?', qa({ mode => 'last' }), qr/Saturday, November 07, 2026 at 11:00 AM/ ],
	[ 'When is my next testing record?', qa({ mode => 'next' }), qr/Sunday, November 08, 2026/ ],
	[ 'How long is testing from first to last?', qa({ mode => 'span' }), qr/first to last spans .*from Wednesday, December 31, 2025.*Sunday, November 08, 2026/s ],
	[ 'How far apart are my testing records on average?', qa({ mode => 'gap', calc => 'average' }), qr/records come about .* apart on average/ ],
	[ 'What was the longest gap between testing records?', qa({ mode => 'gap', calc => 'high' }), qr/longest gap .* is 273d, ending Sunday, November 01, 2026/s ],
	[ 'What was the shortest gap between testing records?', qa({ mode => 'gap', calc => 'low' }), qr/shortest gap .* is 1h/ ],
	# occurences over the windows (9-18)
	[ 'How many testing records today?', qa({ mode => 'statistic', display => 'occurences', period => 'today' }), qr/this day records is 3/ ],
	[ 'Any testing records yesterday?', qa({ mode => 'statistic', display => 'occurences', period => 'yesterday' }), qr/nothing recorded last day/ ],
	[ 'How many testing records this week?', qa({ mode => 'statistic', display => 'occurences', period => 'this week' }), qr/this week records is 5/ ],
	[ 'How many testing records last week?', qa({ mode => 'statistic', display => 'occurences', period => 'last week' }), qr/nothing recorded last week/ ],
	[ 'How many testing records this month?', qa({ mode => 'statistic', display => 'occurences', period => 'this month' }), qr/this month records is 6/ ],
	[ 'How many testing records last month?', qa({ mode => 'statistic', display => 'occurences', period => 'last month' }), qr/nothing recorded last month/ ],
	[ 'How many testing records this year?', qa({ mode => 'statistic', display => 'occurences', period => 'this year' }), qr/this year records is 7/ ],
	[ 'How many testing records last year?', qa({ mode => 'statistic', display => 'occurences', period => 'last year' }), qr/last year records is 1/ ],
	[ 'How many testing records tomorrow?', qa({ mode => 'statistic', display => 'occurences', length => 'day', scope => 'next' }), qr/next day records is 1/ ],
	[ 'How many testing records two months ago?', qa({ mode => 'statistic', display => 'occurences', length => 'month', scope => '2last' }), qr/nothing recorded 2 months ago/ ],
	# duration (19-28)
	[ 'How long did I spend testing today?', qa({ mode => 'statistic', display => 'duration', period => 'today' }), qr/this day time totals 5h/ ],
	[ 'How long did I spend testing yesterday?', qa({ mode => 'statistic', display => 'duration', period => 'yesterday' }), qr/nothing recorded last day/ ],
	[ 'How long did I spend testing this week?', qa({ mode => 'statistic', display => 'duration', period => 'this week' }), qr/this week time totals 8h/ ],
	[ 'How long did I spend testing this month?', qa({ mode => 'statistic', display => 'duration', period => 'this month' }), qr/this month time totals 9h/ ],
	[ 'How long did I spend testing this year?', qa({ mode => 'statistic', display => 'duration', period => 'this year' }), qr/this year time totals 9h 30m/ ],
	[ 'How long did I spend testing last year?', qa({ mode => 'statistic', display => 'duration', period => 'last year' }), qr/last year time totals 1h/ ],
	[ 'How long will I spend testing tomorrow?', qa({ mode => 'statistic', display => 'duration', length => 'day', scope => 'next' }), qr/next day time totals 1h/ ],
	[ 'What is my average testing session today?', qa({ mode => 'statistic', display => 'duration', calc => 'average', period => 'today' }), qr/this day time averages 1h 40m/ ],
	[ 'What was my longest testing session this year?', qa({ mode => 'statistic', display => 'duration', calc => 'high', period => 'this year' }), qr/this year time tops at 3h/ ],
	[ 'What was my shortest testing session this year?', qa({ mode => 'statistic', display => 'duration', calc => 'low', period => 'this year' }), qr/bottoms at 30m/ ],
	# quantity (29-34)
	[ 'How much testing quantity today?', qa({ mode => 'statistic', display => 'quantity', period => 'today' }), qr/this day quantity totals 11 g/ ],
	[ 'How much testing quantity this week?', qa({ mode => 'statistic', display => 'quantity', period => 'this week' }), qr/18 g/ ],
	[ 'How much testing quantity this month?', qa({ mode => 'statistic', display => 'quantity', period => 'this month' }), qr/19 g/ ],
	[ 'How much testing quantity this year?', qa({ mode => 'statistic', display => 'quantity', period => 'this year' }), qr/this year quantity totals 20 g/ ],
	[ 'What is my average testing quantity today?', qa({ mode => 'statistic', display => 'quantity', calc => 'average', period => 'today' }), qr/averages 5\.5 g/ ],
	[ 'What was my biggest testing quantity this year?', qa({ mode => 'statistic', display => 'quantity', calc => 'high', period => 'this year' }), qr/tops at 6 g/ ],
	# total (35-40)
	[ 'How much did testing total today?', qa({ mode => 'statistic', display => 'total', period => 'today' }), qr/\$40\.00/ ],
	[ 'How much did testing total this week?', qa({ mode => 'statistic', display => 'total', period => 'this week' }), qr/\$65\.00/ ],
	[ 'How much did testing total this month?', qa({ mode => 'statistic', display => 'total', period => 'this month' }), qr/\$68\.00/ ],
	[ 'How much did testing total this year?', qa({ mode => 'statistic', display => 'total', period => 'this year' }), qr/\$75\.00/ ],
	[ 'What did testing average per record today?', qa({ mode => 'statistic', display => 'total', calc => 'average', period => 'today' }), qr/\$20\.00/ ],
	[ 'What was the smallest testing total this week?', qa({ mode => 'statistic', display => 'total', calc => 'low', period => 'this week' }), qr/bottoms at \$5\.00/ ],
	# custom measures: steps and weight (41-50)
	[ 'How many steps did testing record today?', qa({ mode => 'statistic', display => 'steps', period => 'today' }), qr/this day steps totals 1500/ ],
	[ 'How many steps did testing record this week?', qa({ mode => 'statistic', display => 'steps', period => 'this week' }), qr/totals 6500/ ],
	[ 'How many steps did testing record this month?', qa({ mode => 'statistic', display => 'steps', period => 'this month' }), qr/totals 6600/ ],
	[ 'What were my average steps per testing record today?', qa({ mode => 'statistic', display => 'steps', calc => 'average', period => 'today' }), qr/averages 750/ ],
	[ 'What was my biggest steps reading today?', qa({ mode => 'statistic', display => 'steps', calc => 'high', period => 'today' }), qr/tops at 1000/ ],
	[ 'What was my smallest steps reading this week?', qa({ mode => 'statistic', display => 'steps', calc => 'low', period => 'this week' }), qr/bottoms at 500/ ],
	[ 'What is my average weight reading this week?', qa({ mode => 'statistic', display => 'weight', period => 'this week' }), qr/averages 175 lb/ ],
	[ 'What is my average weight reading today?', qa({ mode => 'statistic', display => 'weight', period => 'today' }), qr/averages 165 lb/ ],
	[ 'What was my heaviest weight reading this month?', qa({ mode => 'statistic', display => 'weight', calc => 'high', period => 'this month' }), qr/tops at 190 lb/ ],
	[ 'How many steps did testing record last year?', qa({ mode => 'statistic', display => 'steps', period => 'last year' }), qr/last year steps totals 9000/ ],
	# this period against last (51-56)
	[ 'How does my testing time this year compare with last year?', qa({ mode => 'compare', display => 'duration', length => 'year' }), qr/up 850%/ ],
	[ 'How does my testing time this week compare with last week?', qa({ mode => 'compare', display => 'duration', length => 'week' }), qr/last week had nothing recorded/ ],
	[ 'How do my testing records this month compare with last month?', qa({ mode => 'compare', display => 'occurences', length => 'month' }), qr/last month had nothing recorded/ ],
	[ 'How do my testing steps today compare with yesterday?', qa({ mode => 'compare', display => 'steps', length => 'day' }), qr/1500; last day had nothing/ ],
	[ 'How does my testing total this week compare with last week?', qa({ mode => 'compare', display => 'total', length => 'week' }), qr/\$65\.00; last week had nothing/ ],
	[ 'How do my testing records this year compare with last year?', qa({ mode => 'compare', display => 'occurences', length => 'year' }), qr/up 600%/ ],
	# series and trend (57-62)
	[ 'Show my testing time day by day over the last week.', qa({ mode => 'series', display => 'duration', length => 'day', count => 7 }), qr/Sun Nov 01 1h; Mon Nov 02 nothing; Tue Nov 03 2h; Wed Nov 04 nothing; Thu Nov 05 nothing; Fri Nov 06 nothing; Sat Nov 07 5h/ ],
	[ 'Show my testing records week by week over the last month.', qa({ mode => 'series', display => 'occurences', length => 'week', count => 4 }), qr/Oct 11 nothing; Oct 18 nothing; Oct 25 nothing; Nov 01 5/ ],
	[ 'Is my testing time rising or falling this week?', qa({ mode => 'trend', display => 'duration', length => 'day', count => 7 }), qr/is rising over the last 7 days/ ],
	[ 'Is my testing steps trend up or down over the last year?', qa({ mode => 'trend', display => 'steps', length => 'month', count => 12 }), qr/is falling over the last 12 months/ ],
	[ 'Show my testing total month by month over the last quarter.', qa({ mode => 'series', display => 'total', length => 'month', count => 3 }), qr/Nov 2026 \$68\.00/ ],
	[ 'Show my testing time year by year.', qa({ mode => 'series', display => 'duration', length => 'year', count => 2 }), qr/2025 1h; 2026 9h 30m/ ],
	# share and profiles (63-67)
	[ 'How does my testing time split up this week?', qa({ mode => 'share', display => 'duration', length => 'week' }), qr/Saturday 5h \(6[23]%\)/ ],
	[ 'How does my testing time split up today?', qa({ mode => 'share', display => 'duration', length => 'day' }), qr/11 AM 2h \(40%\)/ ],
	[ 'When do I usually do testing?', qa({ mode => 'profile_hour' }), qr/most often at 10 AM \(6 records\)/ ],
	[ 'On which weekday do I usually do testing?', qa({ mode => 'profile_weekday' }), qr/most often at Sunday \(3 records\)/ ],
	[ 'When do I usually stop testing?', qa({ mode => 'profile_hour', movement => 'stop' }), qr/most often at 10 AM \(6 records\)/ ],
	# extremes with their dates (68-71)
	[ 'What was my longest testing session ever?', qa({ mode => 'extreme', display => 'duration', calc => 'high' }), qr/highest time .* is 3h, on Saturday, November 07, 2026 at 10:00 AM/ ],
	[ 'What was my shortest testing session ever?', qa({ mode => 'extreme', display => 'duration', calc => 'low' }), qr/lowest time .* is 30m, on Sunday, February 01, 2026/ ],
	[ 'What was my biggest steps reading ever?', qa({ mode => 'extreme', display => 'steps', calc => 'high' }), qr/highest steps .* is 9000, on Wednesday, December 31, 2025/ ],
	[ 'What was my smallest steps reading ever?', qa({ mode => 'extreme', display => 'steps', calc => 'low' }), qr/lowest steps .* is 100, on Sunday, November 08, 2026/ ],
	# running, movements, measures, event filter (72-76)
	[ 'Is testing running right now?', qa({ mode => 'running' }), qr/is running since Saturday, November 07, 2026 at 11:00 AM, about 1h so far/ ],
	[ 'Is testingser running right now?', { app => 'testingser', timestamp => $now, mode => 'running' }, qr/is not running/ ],
	[ 'What kinds of testing events are there?', qa({ mode => 'movements' }), qr/events: stop 7, start 1/ ],
	[ 'What readings does testing hold?', qa({ mode => 'measures' }), qr/readings: time, records, quantity \(g\), total, steps, weight \(lb\)/ ],
	[ 'How many times did testing start?', qa({ mode => 'summary', movement => 'start' }), qr/1 record, totaling 1h/ ],
	# streaks, active periods, empty periods (77-81)
	[ 'What is my testing day streak?', qa({ mode => 'streak', length => 'day' }), qr/current streak is 1 day; its longest streak is 1 day/ ],
	[ 'What is my testing week streak?', qa({ mode => 'streak', length => 'week' }), qr/current streak is 1 week/ ],
	[ 'On how many days have I recorded testing?', qa({ mode => 'active', length => 'day' }), qr/on 5 distinct days/ ],
	[ 'In how many months have I recorded testing?', qa({ mode => 'active', length => 'month' }), qr/on 3 distinct months/ ],
	[ 'Which of the last seven days had no testing?', qa({ mode => 'empty', length => 'day', count => 7 }), qr/nothing recorded in 4 of the last 7 days: last day, 2 days ago, 3 days ago, 5 days ago/ ],
	# budget (82-83)
	[ 'How does testing today look against its budget?', qa({ mode => 'budget', display => 'occurences', length => 'day' }), qr/records is 3 against its budget/ ],
	[ 'How does my testing time this week look against its budget?', qa({ mode => 'budget', display => 'duration', length => 'week' }), qr/time is 8h against its budget/ ],
	# a session split across midnight, the way the panel splits it (84-86)
	[ 'How long did I spend testingser yesterday?', { app => 'testingser', timestamp => $now, mode => 'statistic', display => 'duration', period => 'yesterday' }, qr/last day time totals 1h/ ],
	[ 'How long did I spend testingser today?', { app => 'testingser', timestamp => $now, mode => 'statistic', display => 'duration', period => 'today' }, qr/this day time totals 1h/ ],
	[ 'How many testingser records start today?', { app => 'testingser', timestamp => $now, mode => 'statistic', display => 'occurences', period => 'today' }, qr/nothing recorded this day/ ],
	# average/total scopes, all time, hour and minute windows (87-92)
	[ 'How many testing records per day on average this week?', qa({ mode => 'statistic', display => 'occurences', length => 'day', scope => 'average', count => 7 }), qr/averages 0\.71 of records per day/ ],
	[ 'How much testing time in the last seven days in total?', qa({ mode => 'statistic', display => 'duration', length => 'day', scope => 'total', count => 7 }), qr/totals 8h/ ],
	[ 'How many steps has testing ever recorded?', qa({ mode => 'statistic', display => 'steps', period => 'all time' }), qr/all-time steps is 19600/ ],
	[ 'How many testing records this hour?', qa({ mode => 'statistic', display => 'occurences', length => 'hour', scope => 'this' }), qr/nothing recorded this hour/ ],
	[ 'How long was the testing session last hour?', qa({ mode => 'statistic', display => 'duration', length => 'hour', scope => 'last' }), qr/last hour time totals 2h/ ],
	[ 'How many testing records this minute?', qa({ mode => 'statistic', display => 'occurences', length => 'minute', scope => 'this' }), qr/nothing recorded this minute/ ],
	# amount, and the remaining calc/display corners (93-97)
	[ 'What amount did testing record this week?', qa({ mode => 'statistic', display => 'amount', period => 'this week' }), qr/\$65\.00/ ],
	[ 'What was my smallest testing quantity this month?', qa({ mode => 'statistic', display => 'quantity', calc => 'low', period => 'this month' }), qr/bottoms at 1 g/ ],
	[ 'How many steps readings did testing take this week?', qa({ mode => 'statistic', display => 'steps', calc => 'count', period => 'this week' }), qr/this week steps is 4/ ],
	[ 'What was my lightest weight reading this week?', qa({ mode => 'statistic', display => 'weight', calc => 'low', period => 'this week' }), qr/bottoms at 160 lb/ ],
	[ 'How many testing records per week on average over the last month?', qa({ mode => 'statistic', display => 'occurences', length => 'week', scope => 'average', count => 4 }), qr/averages 1\.25 of records per week/ ],
	# edges (98-100)
	[ 'How much email_test have I logged?', { app => 'email_test', timestamp => $now, mode => 'summary' }, qr/has no records yet/ ],
	[ 'Inventory with no app named.', { timestamp => $now, mode => 'summary' }, qr/Name the app/ ],
	[ 'Inventory with a mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that inventory question/ ],
);

is(scalar @vectors, 100, 'the list holds exactly one hundred questions');
foreach my $vector (@vectors) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_inventory_answer($args);
	my $refused = !length($args->{'app'} // '') || ($args->{'mode'} // '') eq 'teleport';
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'inventory_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds inventory_query');
ok($tool && ($tool->{'desc'} // '') =~ /inventory panel/, 'its words name the inventory panel');
ok($tool && ($tool->{'args'} // {})->{'display'}, 'it takes a display');
ok($tool && ($tool->{'args'} // {})->{'movement'}, 'and a movement filter');
ok($tool && ($tool->{'args'} // {})->{'from'}, 'and a custom window start');
ok($tool && ($tool->{'args'} // {})->{'to'}, 'and a custom window end');
my ($fallback) = grep { ($_->{'name'} // '') eq 'inventory_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is($fallback->{'example'} // '', $tool->{'example'} // $fallback->{'example'}, 'fallback and runtime agree on the example') if $tool && $fallback;

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/inventory_query'}, 'action_37727', 'the route names its action');
ok(defined &main::Manager::action_37727, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/inventory_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'inventory_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/inventory_query => \{ path => '\/manager\/help\/inventory_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?inventory_query/s, 'programs treat it as a read, no confirmation');

my $ai_src = read_file('lib/JawnOS/Domain/Ai.pm');
like($ai_src, qr/inventory_query => 'records'/, 'the voice controls group it with the records');
like($ai_src, qr/VOICE_READ_VERB.*?inventory_query/s, 'the voice read map carries it');
is(eval { &subs::voice_verb_group('inventory_query') }, 'records', 'its voice group resolves to records');

# ------------------------------------------------------------ through the controller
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
my $c = $controller->('/manager/help/inventory_query');
$c->req->url->query({ app => 'testing', mode => 'statistic', display => 'duration', period => 'today', timestamp => $now });
&main::Manager::action_37727($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/this day time totals 5h/, 'with the same sentence the domain sub gives');

$c = $controller->('/manager/help/inventory_query');
$c->req->url->query({ mode => 'summary' });
&main::Manager::action_37727($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'a call with no app is an error, not a guess');
like($body->{'error'} // '', qr/Name the app/, 'and says what is missing');

# ------------------------------------------------------------ a custom since window
{
	my $since = &subs::guide_inventory_answer({
		app => 'testing', timestamp => $now, mode => 'statistic', display => 'duration',
		from => ts(2026, 11, 7, 10), to => $now,
	});
	ok($since->{'ok'}, 'a since window answers');
	like($since->{'speech'}, qr/since Saturday, November 07, 2026 at 10:00 AM totals 3h/,
		'and counts only the span from the moment asked');
	my $time_machine_spec;
	{
		local *subs::rightNow = sub { $now };
		local *subs::_voice_funnel_fast_visible = sub { 1 };
		local *Manager::time_machine_read = sub {
			my ($spec, $ts, $deep, $time_only) = @_;
			$time_machine_spec = [ $spec, $ts, $deep, $time_only ];
			return ts(2026, 11, 7, 9) if $spec eq 'yesterday at 9pm';
			return undef;
		};
		my $p = &subs::_voice_funnel_inventory_params('how much time have i spent testing since 9pm last night?', {});
		ok($p && ref $p eq 'HASH', 'the voice funnel parses a since phrase');
		is($p->{'app'} // '', 'testing', 'for the app');
		is($p->{'display'} // '', 'duration', 'and duration');
		is($p->{'from'} // '', ts(2026, 11, 7, 9), 'with the moment the time machine read');
		is($time_machine_spec->[0] // '', 'yesterday at 9pm', 'time_machine_read read the normalized phrase');
		is($time_machine_spec->[3] // '', 1, 'time-only, so it can never create anything');
	}
	like(read_file('public/js/manager/help.js'), qr/from: a\.from \|\| '', to: a\.to \|\| ''/,
		'the browser forwards the custom window bounds');
}

done_testing();
