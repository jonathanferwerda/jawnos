# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideInventory.pm lib/JawnOS/Domain/GuideWarehouse.pm
# covers:    the fast path for the inventory and warehouse questions: spoken
#           questions settle without the model - "how many hours of testing
#           did I do three weeks ago", "compare this week to last week, how
#           many more hours", on-hand and running-low shelf questions - in
#           the watch voice funnel (voice_funnel_inventory_answer /
#           voice_funnel_warehouse_answer), in the Guide's deterministic
#           rule (guide_turn_action_rule), and in its learned fast path
#           (guide_turn_action_fast). Anything that does not settle on one
#           app or item declines, so the Guide keeps the turn.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-fastpath-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, app text, vendor text, item text, total text, amount text, tax text, aux text, timestamp text, server_time text, quantity text, unit text, place text, serial_number text, batch_uuid text, app_uuid text, project text, warranty text, manufacturer text, currency text, duration text, notes text, state text, source_uuid text, data text, model text, options text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table people (app text, name text, status text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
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
my $packs = '{"bag":{"name":"bag","quantity":10},"crate":{"name":"crate","quantity":100,"expires":"3w","default_place":"pantry"}}';
setting('testing', 'app_packaging', $packs);
setting('testing', 'packaging', $packs);
setting('testingser', 'unit', 'each');
setting('email_test', 'unit', 'ml');
setting('email_tester', 'unit', 'each');
setting('testings', 'unit', 'g');
setting('testings', 'packaging', '{"tin":{"name":"tin","quantity":1,"expires":"1w"}}');

my $H = 3600000;
my $row_n = 0;
sub appt {
	my ($app, $at, $duration_ms, $quantity, $total, $steps, $weight, $type) = @_;
	$row_n++;
	my $measures = '';
	if (defined $steps) {
		$measures = '[{"steps":"' . $steps . '","weight":"' . $weight . '","ts":"' . $at . '","timestamp":"' . $at . '","uuid":"m' . $row_n . '"}]';
	}
	$db->query(
		'insert into appointments (uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source) values (?,?,?,?,?,?,?,?,?,?,?,?,?)',
		'fp-' . $row_n, $app, '', $type || 'stop', $at, $duration_ms, $total, $quantity, $total, 'g', $measures, $at, '',
	);
}
# testing by the week around the anchor (see t/1354 for the full pattern).
appt('testing', ts(2026, 9, 27, 10), -2 * $H, 2, 20, 2000, 200);
appt('testing', ts(2026, 10, 11, 10), -4 * $H, 4, 40, 4000, 180);
appt('testing', ts(2026, 10, 18, 10), -5 * $H, 5, 50, 5000, 170);
appt('testing', ts(2026, 10, 25, 10), -6 * $H, 6, 60, 6000, 160);
appt('testing', ts(2026, 11, 1, 10), -7 * $H, 7, 70, 7000, 150);
appt('testing', ts(2026, 11, 7, 9), -1 * $H, 1, 10, 100, 140);
appt('testing', ts(2026, 11, 8, 10), -9 * $H, 9, 90, 9000, 130);
# testingser is running since 11:00 today.
appt('testingser', ts(2026, 11, 7, 11), 0, '', '', undef, undef, 'start');

my $wh_n = 0;
sub w {
	my ($fields) = @_;
	$wh_n++;
	my %row = (
		uuid => 'fwh-' . $wh_n, kind => 'stock', type => '', movement => '', account => '', app => '',
		vendor => '', item => '', total => '', amount => '', tax => '', aux => '', timestamp => $now,
		server_time => $now, quantity => '', unit => 'each', place => '', serial_number => '',
		batch_uuid => '', app_uuid => '', project => '', warranty => '', manufacturer => '',
		currency => '', duration => '', notes => '', state => '', source_uuid => '', data => '',
		model => '', options => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	my @cols = sort keys %row;
	$db->query(
		'insert into warehouse (' . join(',', @cols) . ') values (' . join(',', ('?') x @cols) . ')',
		map { $row{$_} } @cols,
	);
}
w({ item => 'testing', quantity => 1000, unit => 'g', place => 'pantry', timestamp => ts(2026, 10, 1, 10) });
w({ item => 'testing', quantity => -200, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 5, 10) });
w({ item => 'testing', quantity => 500, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 6, 10) });
w({ item => 'testing', quantity => -100, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 7, 10) });
w({ item => 'testing', quantity => 300, unit => 'g', place => 'garage', timestamp => ts(2026, 10, 20, 10) });
w({ kind => 'usage', item => 'testing', quantity => -50, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 6, 11) });
w({ item => 'testingser', quantity => 6, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 1, 10) });
w({ item => 'testingser', quantity => -5, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 6, 10) });
w({ item => 'email_test', quantity => 100, unit => 'ml', place => 'pantry', timestamp => ts(2026, 9, 1, 10) });
w({ item => 'email_test', quantity => -20, unit => 'ml', place => 'pantry', timestamp => ts(2026, 11, 6, 10) });
w({ item => 'email_tester', quantity => 10, unit => 'each', place => 'pantry', timestamp => ts(2026, 11, 1, 10) });
w({ item => 'email_tester', quantity => -9.5, unit => 'each', place => 'pantry', timestamp => ts(2026, 11, 6, 10) });
w({ item => 'testings', quantity => 10, unit => 'g', place => 'pantry', timestamp => ts(2026, 10, 1, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', vendor => 'corner shop', account => 'cash', app => 'testing', item => 'testing', total => -25.5, timestamp => ts(2026, 11, 5, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', vendor => 'corner shop', account => 'cash', app => 'testingser', item => 'testingser', total => -10, timestamp => ts(2026, 10, 15, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', vendor => 'corner shop', account => 'cash', app => '', item => '', total => -4.5, timestamp => ts(2026, 11, 7, 9) });
w({ kind => 'inventory', account => 'cash', currency => 'CAD', unit => 'CAD', quantity => 200, timestamp => ts(2026, 11, 1, 10) });
w({ kind => 'inventory', account => 'cash', currency => 'CAD', unit => 'CAD', quantity => 25, timestamp => ts(2026, 11, 2, 10) });
w({ kind => '', type => 'inventory', account => 'cash', currency => 'CAD', unit => 'CAD', quantity => 20, timestamp => ts(2026, 11, 3, 10) });
w({ kind => 'inventory', account => 'bank', currency => 'USD', unit => 'USD', quantity => 75, timestamp => ts(2026, 11, 1, 10) });

# The structured tools read the anchor the funnel's clock gives them; pin
# the clock so the relative answers are the fixture's.
local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ inventory, spoken
my @inventory_questions = (
	[ 'How many hours of testing did I do three weeks ago?', qr/3 weeks ago time totals 4h/ ],
	[ 'Compare this week to last week: how many more hours of testing did I do?', qr/up 33% \(2h more\)/ ],
	[ 'How much time did I spend testing last week?', qr/last week time totals 6h/ ],
	[ 'How many testing records today?', qr/this day records is 1/ ],
	[ 'How many steps did testing record two weeks ago?', qr/2 weeks ago steps totals 5000/ ],
	[ 'What was my average weight for testing last week?', qr/averages 160 lb/ ],
	[ 'When did I first record testing?', qr/Sunday, September 27, 2026/ ],
	[ 'When did I last record testing?', qr/Saturday, November 07, 2026 at 09:00 AM/ ],
	[ 'When is my next testing record?', qr/Sunday, November 08, 2026/ ],
	[ 'What is my testing streak?', qr/current streak is 1 day/ ],
	[ 'How much testing time in the last three weeks in total?', qr/totals 19h/ ],
	[ 'What was my longest testing session ever?', qr/highest time .* is 9h, on Sunday, November 08, 2026/ ],
	[ 'How many testing records in all?', qr/7 records, totaling/ ],
	[ 'Show my testing time day by day over the last week.', qr/Sat Nov 07 1h/ ],
	[ 'Is my testing time rising or falling over the last three weeks?', qr/is rising over the last 3 weeks/ ],
	[ 'How much quantity did testing have three weeks ago?', qr/3 weeks ago quantity totals 4 g/ ],
	[ 'What did testing total last week?', qr/last week total totals \$60\.00/ ],
	[ 'How many hours of testing next week?', qr/next week time totals 9h/ ],
	[ 'How much testing time a fortnight ago?', qr/2 weeks ago time totals 5h/ ],
	[ 'How many hours of testing did I do in two weeks?', qr/nothing recorded in 2 weeks/ ],
	[ 'Compare last week with the week before: how many more hours of testing?', qr/last week time is 6h vs 5h 2 weeks ago, up 20% \(1h more\)/ ],
	[ 'What kinds of testing events are there?', qr/events: stop 7/ ],
	[ 'What readings does testing hold?', qr/readings: time, records, quantity \(g\), total, steps, weight \(lb\)/ ],
	[ 'Is testingser running?', qr/Testingser is running since Saturday, November 07, 2026 at 11:00 AM, about 1h so far/ ],
	[ 'How many hours of testing did I do last week?', qr/last week time totals 6h/ ],
	[ 'How much testing time yesterday?', qr/nothing recorded last day/ ],
);
foreach my $case (@inventory_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_inventory_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'inventory', "inventory fast path handles: $text");
	like($r->{'speech'} // '', $expect, "inventory fast path answers: $text");
}

# Declines stay declines, so the model keeps those turns.
foreach my $text (
	'How many hours did I do three weeks ago?',
	'How many hours of zzznope did I do last week?',
	'What is the weather today?',
	'How much money do I have left?',
	'How much testing is on hand?',
) {
	my $r = eval { &subs::voice_funnel_inventory_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "inventory fast path declines: $text");
}

# ------------------------------------------------------------ warehouse, spoken
my @warehouse_questions = (
	[ 'How much testing is on hand?', qr/Testing: 1500 g on hand/ ],
	[ 'How much testing is in the pantry?', qr/Testing at pantry: 1200 g on hand/ ],
	[ 'What is running low?', qr/2 items running low: Email Tester \(urgent/ ],
	[ 'How long will the testingser last?', qr/6 days left, low/ ],
	[ 'How much testing should I buy to reach 2000?', qr/buy 5 crate \(500 g\)/ ],
	[ 'What did I buy at the corner shop this month?', qr/At Corner Shop this month: 2 purchases totaling \$30\.00/ ],
	[ 'What arrived this week?', qr/Arrived this week: .*Testing 500 g at pantry/ ],
	[ 'Where is stock kept?', qr/Stock is kept at: garage \(2 items\), pantry \(4 items\)/ ],
	[ 'What has passed its shelf life?', qr/1 item past its shelf life: Testings/ ],
	[ 'Is the testings still good?', qr/past its shelf life/ ],
	[ 'What are the last two movements?', qr/Testing -100 g.*cash -\$4\.50/s ],
	[ 'What is on the shelf?', qr/On the shelf: 6 entries across 5 items/ ],
	[ 'Which shelf entries are below 1?', qr/1 entry across 1 item/ ],
	[ 'Show me everything email on the shelf.', qr/Email Test 80 ml.*Email Tester 0\.5 each/s ],
	[ 'What account balances are anchored?', qr/cash 245 CAD/ ],
	[ 'When did testing first move?', qr/first moved Thursday, October 01, 2026/ ],
	[ 'How much testingser is on hand in the garage?', qr/Testingser at garage: 1 each on hand/ ],
	[ 'How much email_test is on hand?', qr/80 ml on hand/ ],
	[ 'What is testingser history?', qr/first moved Sunday, November 01/ ],
);
foreach my $case (@warehouse_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_warehouse_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'warehouse', "warehouse fast path handles: $text");
	like($r->{'speech'} // '', $expect, "warehouse fast path answers: $text");
}

foreach my $text (
	'How much money do I have left?',
	'How many hours of testing did I do three weeks ago?',
	'What is the weather today?',
	'How much zzznope is on hand?',
) {
	my $r = eval { &subs::voice_funnel_warehouse_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "warehouse fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('How many hours of testing did I do three weeks ago?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'inventory', 'the chain hands the relative-hours question to inventory');
	like($r->{'speech'} // '', qr/3 weeks ago time totals 4h/, 'through the whole funnel');
}
{
	my $r = eval { &subs::voice_funnel_fast('Compare this week to last week: how many more hours of testing did I do?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'inventory', 'the chain hands the compare question to inventory');
	like($r->{'speech'} // '', qr/up 33% \(2h more\)/, 'with the difference in hours');
}
{
	my $r = eval { &subs::voice_funnel_fast('What is running low?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'warehouse', 'the chain hands the shelf question to warehouse');
	like($r->{'speech'} // '', qr/running low/, 'through the whole funnel');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse)$/, 'a money question is not claimed by either panel');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How many hours of testing did I do three weeks ago?' }) };
	is($rule->{'action'} // '', 'inventory_query', 'the Guide rule routes the relative-hours question');
	is_deeply($rule->{'params'}, { app => 'testing', display => 'duration', mode => 'statistic', length => 'week', scope => '3last' }, 'with the settled params');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Compare this week to last week: how many more hours of testing did I do?' }) };
	is($rule->{'action'} // '', 'inventory_query', 'the Guide rule routes the compare question');
	is($rule->{'params'}->{'mode'} // '', 'compare', 'as a compare');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How much testing is on hand?' }) };
	is($rule->{'action'} // '', 'warehouse_query', 'the Guide rule routes the on-hand question');
	is($rule->{'params'}->{'item'} // '', 'testing', 'with the settled item');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How much money do I have left?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'warehouse_query', 'the Guide rule leaves the money question to money');
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-inv-1', ?, 'act', 'how many hours of testing did I do three weeks ago', 'Testing 3 weeks ago time totals 4h.', 'inventory_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-wh-1', ?, 'act', 'how much testing is on hand', 'Testing: 1500 g on hand.', 'warehouse_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How many hours of testing did I do three weeks ago?' }) };
	is($fast->{'action'} // '', 'inventory_query', 'a labelled inventory turn makes the same question fast');
	is($fast->{'params'}->{'scope'} // '', '3last', 'with the scope the extractor settled');
	is($fast->{'params'}->{'app'} // '', 'testing', 'and the app');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How much testing is on hand?' }) };
	is($fast->{'action'} // '', 'warehouse_query', 'a labelled warehouse turn makes the same question fast');
	is($fast->{'params'}->{'item'} // '', 'testing', 'with the item the extractor settled');
}

done_testing();
