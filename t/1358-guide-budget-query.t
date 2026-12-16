# tests-for: lib/JawnOS/Domain/GuideBudget.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    the Guide's budget_query tool: one hundred questions about how
#           an app is doing against the budgets it has set - the entries
#           themselves, status readings for occurences/duration/total/
#           quantity and fixed weight levels across scopes and calendar
#           periods, pace (due by now, ahead/behind, projection), remaining
#           and over, ceiling budgets, scopes tables, anchored compares,
#           autocalc typicals, goals, measures with no budget entry, and
#           the no-budget edges. Plus declaration, route, controller,
#           browser branch and read-verb maps.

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


# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-budgetq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, app text, vendor text, item text, total text, amount text, tax text, aux text, timestamp text, server_time text, quantity text, unit text, place text, serial_number text, batch_uuid text, app_uuid text, project text, warranty text, manufacturer text, currency text, duration text, notes text, state text, source_uuid text, data text, model text, options text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (app text, context text, subcontext text, device text, data blob, timestamp text, server_time text, uuid text, ost text, warranty text, id integer primary key autoincrement)');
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
my $now    = ts(2026, 11, 7, 12, 0, 0);   # a Saturday; the week began Sunday November 1, 6.5 of 7 days in
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value, $subsetting) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, subsetting, uuid, server_time) values (?,?,?,?,?,?,?)',
		$setting, $value, $app, $device, $subsetting, 'set-' . $set_n, $now);
}
setting('testing', 'budget', '5/week,2h/week,$40/week,3quantity/week,190weight');
setting('testing', 'goals', '175weight');
setting('testing', 's_lock', 'on');
setting('testing', 's_display', 'duration');
setting('testing', 'unit', 'g');
setting('testing', 'app_measures', '{"steps":{"type":"number"},"weight":{"type":"number","unit":"lb"}}');
setting('testing', 'measure_calc', 'average', 'weight');
setting('email_test', 'budget', '<=2h/week');
setting('email_test', 's_lock', 'on');
setting('email_tester', 'budget', '<=160weight');
setting('email_tester', 'goals', '<=160weight');
setting('email_tester', 's_lock', 'on');
setting('email_tester', 'unit', 'each');
setting('email_tester', 'app_measures', '{"steps":{"type":"number"},"weight":{"type":"number","unit":"lb"}}');
setting('email_tester', 'measure_calc', 'average', 'weight');
setting('testings', 'budget', '12quantity');
setting('testings', 's_lock', 'on');
setting('testings', 'unit', 'g');
setting('testingser', 's_lock', 'on');

my $H = 3600000;
my $row_n = 0;
sub appt {
	my ($app, $at, $duration_ms, $quantity, $total, $steps, $weight) = @_;
	$row_n++;
	my $measures = '';
	if (defined $steps) {
		$measures = '[{"steps":"' . $steps . '","weight":"' . $weight . '","ts":"' . $at . '","timestamp":"' . $at . '","uuid":"m' . $row_n . '"}]';
	}
	$db->query(
		'insert into appointments (uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source) values (?,?,?,?,?,?,?,?,?,?,?,?,?)',
		'bq-' . $row_n, $app, '', 'stop', $at, $duration_ms, $total, $quantity, $total, 'g', $measures, $at, '',
	);
}
# testing: this week 2h / 3 records / $30 / qty 4 / weight avg 185;
# last week 2h / 2 / $30 / qty 3 / weight avg 173.5; next week 3h / 1 / $10.
appt('testing', ts(2026, 11, 1, 10), -1 * $H, 2, 15, 2000, 190);
appt('testing', ts(2026, 11, 3, 10), -30 * 60000, 1, 10, 1000, 185);
appt('testing', ts(2026, 11, 7, 9), -30 * 60000, 1, 5, 500, 180);
appt('testing', ts(2026, 10, 25, 10), -1 * $H, 1, 10, 1500, 175);
appt('testing', ts(2026, 10, 27, 10), -1 * $H, 2, 20, 2500, 172);
appt('testing', ts(2026, 11, 8, 10), -3 * $H, 1, 10, 500, 170);
# email_test against its 2h/week ceiling: 2h30m this week, 1h last, 2h next.
appt('email_test', ts(2026, 11, 1, 10), -1 * $H, 1, 5, 100, 150);
appt('email_test', ts(2026, 11, 3, 10), -90 * 60000, 1, 5, 100, 150);
appt('email_test', ts(2026, 10, 26, 10), -1 * $H, 1, 5, 100, 150);
appt('email_test', ts(2026, 11, 8, 10), -2 * $H, 1, 5, 100, 150);
# email_tester weight readings averaging 165 this month, over its 160 ceiling.
appt('email_tester', ts(2026, 11, 2, 10), -30 * 60000, '', '', 100, 160);
appt('email_tester', ts(2026, 11, 6, 10), -30 * 60000, '', '', 100, 170);
# testings has a fixed quantity level read from the shelf: 8 g held of 12.
appt('testings', ts(2026, 11, 1, 10), -30 * 60000, '', '', undef, undef);
$db->query("insert into warehouse (uuid, kind, item, quantity, unit, place, timestamp, server_time) values ('bq-wh-1', 'stock', 'testings', 8, 'g', 'pantry', ?, ?)", ts(2026, 11, 1, 10), ts(2026, 11, 1, 10));

# The banked autocalc typicals for testing duration.
my $autocalc_ok = eval {
	&subs::cache_set(
		{ app => 'testing', context => 'autocalc', subcontext => 'duration' },
		{
			week => { result => 7199000, formatted_result => '2h/week' },
			day  => { result => 1799000, formatted_result => '30m/day' },
		},
	);
	1;
};
diag('autocalc fixture banked: ' . ($autocalc_ok ? 'yes' : 'no')) unless $autocalc_ok;

# ------------------------------------------------------------ the hundred questions
sub qa {
	my ($app, $extra) = @_;
	return { app => $app, timestamp => $now, %{ $extra } };
}

my @vectors = (
	# the entries themselves (1-8)
	[ 'What budgets has testing set?', qa('testing', { mode => 'budgets' }), qr/budgets: 5\/week \(records\), 2h\/week \(time\), \$40\/week \(total\), 3quantity\/week \(quantity\), 190weight \(weight level\)/ ],
	[ 'What budgets has testingser set?', qa('testingser', { mode => 'budgets' }), qr/has no budget set/ ],
	[ 'What budget has email_test set?', qa('email_test', { mode => 'budgets' }), qr/<=2h\/week \(time\)/ ],
	[ 'What budget has email_tester set?', qa('email_tester', { mode => 'budgets' }), qr/<=160weight \(weight level\)/ ],
	[ 'What budget has testings set?', qa('testings', { mode => 'budgets' }), qr/12quantity \(quantity level\)/ ],
	[ 'What total budget has testing set?', qa('testing', { mode => 'budgets', display => 'total' }), qr/\$40\/week \(total\)/ ],
	[ 'What steps budget has testing set?', qa('testing', { mode => 'budgets', display => 'steps' }), qr/no steps budget set/ ],
	[ 'What records budget has email_test set?', qa('email_test', { mode => 'budgets', display => 'occurences' }), qr/no records budget set/ ],
	# typical amounts (9-12)
	[ 'What is the typical testing time per week?', qa('testing', { mode => 'autocalc', display => 'duration', length => 'week' }), qr/typical time is 2h\/week \(autocalc\)/ ],
	[ 'What is the typical testing time per day?', qa('testing', { mode => 'autocalc', display => 'duration', length => 'day' }), qr/typical time is 30m\/day \(autocalc\)/ ],
	[ 'What is the typical testing record count?', qa('testing', { mode => 'autocalc', display => 'occurences' }), qr/no autocalc typical banked for records/ ],
	[ 'What is the typical email_test time?', qa('email_test', { mode => 'autocalc', display => 'duration' }), qr/no autocalc typical banked for time/ ],
	# occurences against 5/week (13-18)
	[ 'How are testing records against budget this week?', qa('testing', { mode => 'status', display => 'occurences', length => 'week' }), qr/this week records: 3 of 5\/week - achievable \(4\.6 due by now/ ],
	[ 'How were testing records against budget last week?', qa('testing', { mode => 'status', display => 'occurences', length => 'week', scope => 'last' }), qr/last week records: 2 of 5\/week - neglected/ ],
	[ 'How are testing records against budget next week?', qa('testing', { mode => 'status', display => 'occurences', length => 'week', scope => 'next' }), qr/next week records: 1 .*abandoned/ ],
	[ 'How are testing records against budget this month?', qa('testing', { mode => 'status', display => 'occurences', length => 'month' }), qr/this month records: 4 of 21\.43\/month - burnt out/ ],
	[ 'How are testing records against budget today?', qa('testing', { mode => 'status', display => 'occurences', length => 'day' }), qr/this day records: 1 .*overkill/ ],
	[ 'How were testing records against budget three weeks ago?', qa('testing', { mode => 'status', display => 'occurences', length => 'week', scope => '3last' }), qr/3 weeks ago records: 0 of 5\/week - abandoned/ ],
	# duration against 2h/week (19-24)
	[ 'How is testing time against budget this week?', qa('testing', { mode => 'status', display => 'duration', length => 'week' }), qr/this week time: 2h of .*accomplished/ ],
	[ 'How was testing time against budget last week?', qa('testing', { mode => 'status', display => 'duration', length => 'week', scope => 'last' }), qr/last week time: 2h of 2h\/week - accomplished/ ],
	[ 'How is testing time against budget next week?', qa('testing', { mode => 'status', display => 'duration', length => 'week', scope => 'next' }), qr/next week time: 3h .*burnt out/ ],
	[ 'How is testing time against budget this month?', qa('testing', { mode => 'status', display => 'duration', length => 'month' }), qr/this month time: 5h of .* - overkill/ ],
	[ 'How is testing time against budget today?', qa('testing', { mode => 'status', display => 'duration', length => 'day' }), qr/this day time: 30m .*overkill/ ],
	[ 'How was testing time against budget yesterday?', qa('testing', { mode => 'status', display => 'duration', length => 'day', scope => 'last' }), qr/last day time: 0s .*abandoned/ ],
	# total against $40/week (25-28)
	[ 'How is testing total against budget this week?', qa('testing', { mode => 'status', display => 'total', length => 'week' }), qr/this week total: \$30\.00 of \$40\.00\/week - budgeted/ ],
	[ 'How was testing total against budget last week?', qa('testing', { mode => 'status', display => 'total', length => 'week', scope => 'last' }), qr/last week total: \$30\.00 of \$40\.00\/week - achievable/ ],
	[ 'How is testing total against budget next week?', qa('testing', { mode => 'status', display => 'total', length => 'week', scope => 'next' }), qr/next week total: \$10\.00 .*abandoned/ ],
	[ 'How is testing total against budget this month?', qa('testing', { mode => 'status', display => 'total', length => 'month' }), qr/this month total: \$40\.00 .*burnt out/ ],
	# quantity against 3/week (29-32)
	[ 'How is testing quantity against budget this week?', qa('testing', { mode => 'status', display => 'quantity', length => 'week' }), qr/this week quantity: 4 g .*burnt out/ ],
	[ 'How was testing quantity against budget last week?', qa('testing', { mode => 'status', display => 'quantity', length => 'week', scope => 'last' }), qr/last week quantity: 3 g .*accomplished/ ],
	[ 'How is testing quantity against budget next week?', qa('testing', { mode => 'status', display => 'quantity', length => 'week', scope => 'next' }), qr/next week quantity: 1 g .*neglected/ ],
	[ 'How is testing quantity against budget today?', qa('testing', { mode => 'status', display => 'quantity', length => 'day' }), qr/this day quantity: 1 g .*overkill/ ],
	# the fixed weight level, 190 (33-36)
	[ 'Where does testing weight stand?', qa('testing', { mode => 'status', display => 'weight', length => 'week' }), qr/this week weight: 185 lb .*budgeted/ ],
	[ 'Where did testing weight stand last week?', qa('testing', { mode => 'status', display => 'weight', length => 'week', scope => 'last' }), qr/last week weight: 173\.5 lb .*budgeted/ ],
	[ 'Where does testing weight stand today?', qa('testing', { mode => 'status', display => 'weight', length => 'day' }), qr/this day weight: 180 lb .*budgeted/ ],
	[ 'Where will testing weight stand next week?', qa('testing', { mode => 'status', display => 'weight', length => 'week', scope => 'next' }), qr/next week weight: 170 lb .*budgeted/ ],
	# fixed levels against their target or limit (37-41)
	[ 'How far is testing weight from its level?', qa('testing', { mode => 'target', display => 'weight' }), qr/reads 181\.25 lb against a level of 190 lb .*8\.75 lb below the target/s ],
	[ 'How far is email_tester weight from its limit?', qa('email_tester', { mode => 'target', display => 'weight', length => 'month' }), qr/reads 165 lb .*5 lb over the limit/ ],
	[ 'How far is testings quantity from its level?', qa('testings', { mode => 'target', display => 'quantity' }), qr/reads 8 g .*4 g below the target/ ],
	[ 'How far was testing weight from its level last week?', qa('testing', { mode => 'target', display => 'weight', length => 'week', scope => 'last' }), qr/16\.5 lb below the target/ ],
	[ 'How far is email_test time from its weekly limit?', qa('email_test', { mode => 'target', display => 'duration', length => 'week' }), qr/30m over the limit/ ],
	# the 2h/week ceiling (42-46)
	[ 'Is email_test over its time budget this week?', qa('email_test', { mode => 'status', display => 'duration', length => 'week' }), qr/this week time: 2h 30m .*overkill/ ],
	[ 'Was email_test under its time budget last week?', qa('email_test', { mode => 'status', display => 'duration', length => 'week', scope => 'last' }), qr/last week time: 1h .*budgeted/ ],
	[ 'Will email_test hit its time budget next week exactly?', qa('email_test', { mode => 'status', display => 'duration', length => 'week', scope => 'next' }), qr/next week time: 2h .*accomplished/ ],
	[ 'Is email_test over its time budget today?', qa('email_test', { mode => 'status', display => 'duration', length => 'day' }), qr/this day time: 0s .*budgeted/ ],
	[ 'Is email_test over its time budget this month?', qa('email_test', { mode => 'status', display => 'duration', length => 'month' }), qr/this month time: 4h 30m of .* - budgeted \(/ ],
	# pace (47-54)
	[ 'Am I on pace for testing records this week?', qa('testing', { mode => 'pace', display => 'occurences', length => 'week' }), qr/93% through the week, 4\.6 due by now, 3 done - 1\.6 behind pace/ ],
	[ 'Am I on pace for testing time this week?', qa('testing', { mode => 'pace', display => 'duration', length => 'week' }), qr/9m 31s ahead of pace/ ],
	[ 'Was I on pace for testing records last week?', qa('testing', { mode => 'pace', display => 'occurences', length => 'week', scope => 'last' }), qr/the full window, no part-period pace/ ],
	[ 'Is there a pace for the testing weight level?', qa('testing', { mode => 'pace', display => 'weight', length => 'week' }), qr/reads as a level, no pace/ ],
	[ 'How is email_test pace against its ceiling this week?', qa('email_test', { mode => 'pace', display => 'duration', length => 'week' }), qr/pace projects/ ],
	[ 'Am I on pace for testing total this week?', qa('testing', { mode => 'pace', display => 'total', length => 'week' }), qr/\$6\.83 behind pace/ ],
	[ 'Am I on pace for testing quantity this week?', qa('testing', { mode => 'pace', display => 'quantity', length => 'week' }), qr/1\.24 g ahead of pace/ ],
	[ 'Am I on pace for testing time today?', qa('testing', { mode => 'pace', display => 'duration', length => 'day' }), qr/27m 8s ahead of pace/ ],
	# remaining and over (55-62)
	[ 'How many testing records are left this week?', qa('testing', { mode => 'remaining', display => 'occurences', length => 'week' }), qr/2 left of the records budget/ ],
	[ 'How much testing time is left this week?', qa('testing', { mode => 'remaining', display => 'duration', length => 'week' }), qr/0s left of the time budget/ ],
	[ 'How much testing money is left this week?', qa('testing', { mode => 'remaining', display => 'total', length => 'week' }), qr/\$10\.00 left of the total budget/ ],
	[ 'How far over its time budget is email_test this week?', qa('email_test', { mode => 'remaining', display => 'duration', length => 'week' }), qr/30m over the time budget/ ],
	[ 'How much email_test time was left under last week?', qa('email_test', { mode => 'remaining', display => 'duration', length => 'week', scope => 'last' }), qr/1h left under the time budget/ ],
	[ 'How far is testing weight from its level, as remaining?', qa('testing', { mode => 'remaining', display => 'weight' }), qr/5 lb left of the weight budget/ ],
	[ 'How much testings quantity is left to its level?', qa('testings', { mode => 'remaining', display => 'quantity' }), qr/4 g left of the quantity budget/ ],
	[ 'How many testing records are left next week?', qa('testing', { mode => 'remaining', display => 'occurences', length => 'week', scope => 'next' }), qr/4 left of the records budget/ ],
	# scopes tables (63-68)
	[ 'Testing time by scope against its budget?', qa('testing', { mode => 'scopes', display => 'duration' }), qr/week: 2h of .*month: 5h of .*year: 7h of/s ],
	[ 'Testing records by scope against budget?', qa('testing', { mode => 'scopes', display => 'occurences' }), qr/week: 3 of .*month: 4 of .*year: 6 of/s ],
	[ 'Testing total by scope against budget?', qa('testing', { mode => 'scopes', display => 'total' }), qr/\$30\.00 of .*month: \$40\.00 of .*year: \$70\.00 of/s ],
	[ 'Email_test time by scope against its ceiling?', qa('email_test', { mode => 'scopes', display => 'duration' }), qr/week: 2h 30m of .*overkill/s ],
	[ 'Testing weight by scope against its level?', qa('testing', { mode => 'scopes', display => 'weight', length => 'day' }), qr/day: 180 lb of .*week: 185 lb of .*month: 181\.25 lb of/s ],
	[ 'Testingser time by scope, with no budget set?', qa('testingser', { mode => 'scopes', display => 'duration' }), qr/has no budget set/ ],
	# compares (69-76)
	[ 'Compare testing time this week with last.', qa('testing', { mode => 'compare', display => 'duration', length => 'week' }), qr/this week time is 2h \(accomplished\) vs 2h last week \(accomplished\), unchanged/ ],
	[ 'Compare testing records this week with last.', qa('testing', { mode => 'compare', display => 'occurences', length => 'week' }), qr/3 \(achievable\) vs 2 last week \(neglected\), up 50% \(1 more\)/ ],
	[ 'Compare testing total this week with last.', qa('testing', { mode => 'compare', display => 'total', length => 'week' }), qr/\$30\.00 \(budgeted\) vs \$30\.00 last week \(achievable\), unchanged/ ],
	[ 'Compare testing quantity this week with last.', qa('testing', { mode => 'compare', display => 'quantity', length => 'week' }), qr/4 g \(burnt out\) vs 3 g last week \(accomplished\), up 33% \(1 g more\)/ ],
	[ 'Compare testing weight this month with last month.', qa('testing', { mode => 'compare', display => 'weight', length => 'month' }), qr/up 4% \(7\.75 lb more\)/ ],
	[ 'Compare email_test time this week with last.', qa('email_test', { mode => 'compare', display => 'duration', length => 'week' }), qr/2h 30m \(overkill\) vs 1h last week \(budgeted\), up 150% \(1h 30m more\)/ ],
	[ 'Compare testingser time this week with last, no budget.', qa('testingser', { mode => 'compare', display => 'duration', length => 'week' }), qr/has no budget set/ ],
	[ 'Compare testing time last week with the week before.', qa('testing', { mode => 'compare', display => 'duration', length => 'week', scope => 'last' }), qr/up from nothing \(2h more\)/ ],
	# goals (79-80)
	[ 'Where is testing weight against its goal?', qa('testing', { mode => 'goal', display => 'weight' }), qr/goal for weight: 181\.25 lb against 175 lb - reached/ ],
	[ 'Where is email_tester weight against its goal?', qa('email_tester', { mode => 'goal', display => 'weight' }), qr/not trending toward it/ ],
	[ 'What is the testing time goal?', qa('testing', { mode => 'goal', display => 'duration' }), qr/no time goal set/ ],
	[ 'What is the testings quantity goal?', qa('testings', { mode => 'goal', display => 'quantity' }), qr/no quantity goal set/ ],
	# a reading with no budget entry (81-84)
	[ 'How are testing steps against budget this week?', qa('testing', { mode => 'status', display => 'steps', length => 'week' }), qr/this week steps: 3500 against its budget \(5\/week,2h\/week/ ],
	[ 'How were testing steps against budget last week?', qa('testing', { mode => 'status', display => 'steps', length => 'week', scope => 'last' }), qr/last week steps: 4000 against its budget/ ],
	[ 'How are email_test steps against budget this week?', qa('email_test', { mode => 'status', display => 'steps', length => 'week' }), qr/200 against its budget \(<=2h\/week\)/ ],
	[ 'How is testingser time against budget, none set?', qa('testingser', { mode => 'status', display => 'duration', length => 'week' }), qr/has no budget set/ ],
	# edges (85-100)
	[ 'Budget question with no app named.', { timestamp => $now, mode => 'status' }, qr/Name the app/ ],
	[ 'A budget mode nobody asked for.', qa('testing', { mode => 'teleport' }), qr/could not read that budget question/ ],
	[ 'How is testing bogusmeas against budget?', qa('testing', { mode => 'status', display => 'bogusmeas', length => 'week' }), qr/against its budget \(5\/week/ ],
	[ 'How were testing records against budget ten weeks ago?', qa('testing', { mode => 'status', display => 'occurences', length => 'week', scope => '10last' }), qr/abandoned/ ],
	[ 'How are testing records against budget all time?', qa('testing', { mode => 'status', display => 'occurences', period => 'all time' }), qr/all time records: 6 .*burnt out/ ],
	[ 'Average testing time per week over the last three weeks, budget window?', qa('testing', { mode => 'status', display => 'duration', length => 'week', scope => 'average', count => 3 }), qr/over the last 3 weeks is 1h 20m/ ],
	[ 'Total testing time over the last three weeks, budget window?', qa('testing', { mode => 'status', display => 'duration', length => 'week', scope => 'total', count => 3 }), qr/over the last 3 weeks is 4h/ ],
	[ 'Where is email_tester weight today, no readings?', qa('email_tester', { mode => 'status', display => 'weight', length => 'day' }), qr/this day weight: 0 lb .*budgeted/ ],
	[ 'How is testings quantity against its level this week?', qa('testings', { mode => 'status', display => 'quantity', length => 'week' }), qr/8 g .*achievable/ ],
	[ 'How is testing time against budget, stop events only?', qa('testing', { mode => 'status', display => 'duration', length => 'week', movement => 'stop' }), qr/this week time: 2h/ ],
	[ 'How was testing time against budget three weeks ago?', qa('testing', { mode => 'status', display => 'duration', period => 'three weeks ago' }), qr/3 weeks ago time: 0s .*abandoned/ ],
	[ 'How was email_test time against budget yesterday?', qa('email_test', { mode => 'status', display => 'duration', length => 'day', scope => 'last' }), qr/last day time: 0s .*budgeted/ ],
	[ 'How is testing total against budget today?', qa('testing', { mode => 'status', display => 'total', length => 'day' }), qr/\$5\.00 .*overkill/ ],
	[ 'How are testing records against budget today, again?', qa('testing', { mode => 'status', display => 'occurences', length => 'day' }), qr/this day records: 1 .*overkill/ ],
	[ 'Where was testing weight yesterday?', qa('testing', { mode => 'status', display => 'weight', length => 'day', scope => 'last' }), qr/last day weight: 0 lb .*abandoned/ ],
	[ 'What duration budgets has testingser set?', qa('testingser', { mode => 'budgets', display => 'duration' }), qr/has no budget set/ ],
);

is(scalar @vectors, 100, 'the hundred budget questions are all here');
foreach my $vector (@vectors) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_budget_answer($args);
	my $refused = !length($args->{'app'} // '') || ($args->{'mode'} // '') eq 'teleport';
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'budget_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds budget_query');
like($tool->{'desc'} // '', qr/floor or ceiling/, 'its words name floor and ceiling entries');
ok($tool && ($tool->{'args'} // {})->{'display'}, 'it takes a display');
my ($fallback) = grep { ($_->{'name'} // '') eq 'budget_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 100, 'the registry now holds 100 tools');
is(eval { &subs::voice_verb_group('budget_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/budget_query'}, 'action_37729', 'the budget route names its action');
ok(defined &main::Manager::action_37729, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/budget_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'budget_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/budget_query => \{ path => '\/manager\/help\/budget_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?budget_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/budget_query');
$c->req->url->query({ app => 'testing', mode => 'status', display => 'duration', length => 'week', timestamp => $now });
&main::Manager::action_37729($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/this week time: 2h/, 'with the panel figure');

$c = $controller->('/manager/help/budget_query');
$c->req->url->query({ mode => 'status' });
&main::Manager::action_37729($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'a call with no app is an error, not a guess');
like($body->{'error'} // '', qr/Name the app/, 'and says what is missing');

done_testing();
