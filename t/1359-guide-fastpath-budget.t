# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideBudget.pm
# covers:    the fast path for budget questions: spoken and typed questions
#           about how an app is doing against the budgets it has set settle
#           without the model - in the watch voice funnel
#           (voice_funnel_budget_answer), the Guide's deterministic rule
#           (guide_turn_action_rule) and its learned fast path
#           (guide_turn_action_fast) - while live balances, duration
#           questions and shelf questions stay with their own tools.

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
my ($fh, $dbfile) = tempfile('jawnos-budgetfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, app text, vendor text, item text, total text, amount text, tax text, aux text, timestamp text, server_time text, quantity text, unit text, place text, serial_number text, batch_uuid text, app_uuid text, project text, warranty text, manufacturer text, currency text, duration text, notes text, state text, source_uuid text, data text, model text, options text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (app text, context text, subcontext text, device text, data blob, timestamp text, server_time text, uuid text, ost text, warranty text, id integer primary key autoincrement)');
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
my $now    = ts(2026, 11, 7, 12, 0, 0);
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
my $packs = '{"bag":{"name":"bag","quantity":10},"crate":{"name":"crate","quantity":100,"expires":"3w","default_place":"pantry"}}';
setting('testing', 'app_packaging', $packs);
setting('testing', 'packaging', $packs);
setting('testings', 'budget', '12quantity');
setting('testings', 's_lock', 'on');
setting('testings', 'unit', 'g');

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
		'bfp-' . $row_n, $app, '', 'stop', $at, $duration_ms, $total, $quantity, $total, 'g', $measures, $at, '',
	);
}
appt('testing', ts(2026, 11, 1, 10), -1 * $H, 2, 15, 2000, 190);
appt('testing', ts(2026, 11, 3, 10), -30 * 60000, 1, 10, 1000, 185);
appt('testing', ts(2026, 11, 7, 9), -30 * 60000, 1, 5, 500, 180);
appt('testing', ts(2026, 10, 25, 10), -1 * $H, 1, 10, 1500, 175);
appt('testing', ts(2026, 10, 27, 10), -1 * $H, 2, 20, 2500, 172);
appt('testing', ts(2026, 11, 8, 10), -3 * $H, 1, 10, 500, 170);
appt('email_test', ts(2026, 11, 1, 10), -1 * $H, 1, 5, 100, 150);
appt('email_test', ts(2026, 11, 3, 10), -90 * 60000, 1, 5, 100, 150);
appt('email_test', ts(2026, 10, 26, 10), -1 * $H, 1, 5, 100, 150);
appt('email_tester', ts(2026, 11, 2, 10), -30 * 60000, '', '', 100, 160);
appt('email_tester', ts(2026, 11, 6, 10), -30 * 60000, '', '', 100, 170);
appt('testings', ts(2026, 11, 1, 10), -30 * 60000, '', '', undef, undef);

my $wh_n = 0;
sub w {
	my ($fields) = @_;
	$wh_n++;
	my %row = (
		uuid => 'bfp-wh-' . $wh_n, kind => 'stock', type => '', movement => '', account => '', app => '',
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
w({ item => 'testings', quantity => 8, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 1, 10) });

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

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ budget, spoken
my @budget_questions = (
	[ 'How is testing doing against its budget this week?', qr/this week records: 3 .*achievable/ ],
	[ 'How is my testing budget doing this week?', qr/this week records: 3 .*achievable/ ],
	[ 'Am I over my testing budget this week?', qr/2 left of the records budget/ ],
	[ 'How much time has testing used of its budget this week?', qr/this week time: 2h .*accomplished/ ],
	[ 'Am I on pace for testing this week?', qr/behind pace/ ],
	[ 'How much is left in my testing budget this week?', qr/2 left of the records budget/ ],
	[ "What is testing's budget?", qr/budgets: 5\/week/ ],
	[ 'Is email_test over its budget this week?', qr/30m over the time budget/ ],
	[ 'How is email_test doing against its budget?', qr/this week time: 2h 30m .*overkill/ ],
	[ 'Where is testing weight against its goal?', qr/reached/ ],
	[ 'What is the typical testing time per week?', qr/typical time is 2h\/week/ ],
	[ 'How far is testing weight from its level?', qr/8\.75 lb below/ ],
	[ 'Compare testing this week with last week against budget?', qr/up 50% \(1 more\)/ ],
	[ 'How many testing records against budget three weeks ago?', qr/3 weeks ago records: 0 .*abandoned/ ],
	[ 'What did testing spend against its budget last week?', qr/\$30\.00 .*achievable/ ],
);
foreach my $case (@budget_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_budget_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'budget', "budget fast path handles: $text");
	like($r->{'speech'} // '', $expect, "budget fast path answers: $text");
}

foreach my $text (
	'How much money do I have left?',
	'What is the balance of my koho account?',
	'How many hours of testing did I do three weeks ago?',
	'How much testing is on hand?',
	'What is the weather today?',
	'How is zzznope doing against its budget?',
) {
	my $r = eval { &subs::voice_funnel_budget_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "budget fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('How is testing doing against its budget this week?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'budget', 'the chain hands the budget question to budget');
	like($r->{'speech'} // '', qr/achievable/, 'through the whole funnel');
}
{
	my $r = eval { &subs::voice_funnel_fast('Am I over my testing budget this week?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'budget', 'the chain hands the over-budget question to budget');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget)$/, 'a money question is not claimed by the panels');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How is testing doing against its budget this week?' }) };
	is($rule->{'action'} // '', 'budget_query', 'the Guide rule routes the budget question');
	is($rule->{'params'}->{'app'} // '', 'testing', 'with the settled app');
	is($rule->{'params'}->{'mode'} // '', 'status', 'as a status read');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the balance of my koho account?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'budget_query', 'the Guide rule leaves the balance question to money');
}
{
	my $wp = eval { &subs::_voice_funnel_warehouse_params('How much testing should I buy to reach 2000?', {}) };
	ok($wp && $wp->{'mode'} eq 'restock', 'the warehouse parser settles the restock question');
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How much testing should I buy to reach 2000?' }) };
	is($rule->{'action'} // '', 'warehouse_query', 'a restock question still routes to warehouse, not budget');
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-bud-1', ?, 'act', 'how is testing doing against its budget this week', 'Testing this week records: 3 of 5/week - achievable.', 'budget_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How is testing doing against its budget this week?' }) };
	is($fast->{'action'} // '', 'budget_query', 'a labelled budget turn makes the same question fast');
	is($fast->{'params'}->{'app'} // '', 'testing', 'with the app the extractor settled');
}

done_testing();
