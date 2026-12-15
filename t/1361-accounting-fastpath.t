# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideAccounting.pm
# covers:    the fast path for accounting questions: spoken and typed
#           questions about statement lines, breakdowns, income, refunds,
#           transfers, averages, compares, open bills and schedules,
#           payments made, receivables and the trial balance settle
#           without the model - in the watch funnel
#           (voice_funnel_accounting_answer), the Guide's deterministic
#           rule and its learned fast path - while plain balances, spend
#           totals, budget questions and duration questions stay with
#           their own tools.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use JawnOSTest;

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-acctfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, app text, vendor text, item text, total text, amount text, tax text, aux text, timestamp text, server_time text, quantity text, unit text, place text, serial_number text, batch_uuid text, app_uuid text, project text, warranty text, manufacturer text, currency text, duration text, notes text, state text, source_uuid text, data text, model text, options text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table journal (uuid text, entry_uuid text, timestamp text, account_code text, debit text, credit text, currency text, memo text, source_uuid text, source_kind text, app text, account text)');
$db->query('create table ledger_accounts (uuid text, code text, name text, type text, normal text, app text, parent text, active text)');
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
setting('cash', 'pos', 'account');
setting('cash', 'minimum', '100');
setting('bank', 'pos', 'account');
setting('testing', 'budget', '5/week,2h/week,$40/week,3quantity/week,190weight');
setting('testing', 's_lock', 'on');
my $schedules = [
	{ uuid => 'sched-hydro', vendor => 'hydro', app => 'utilities', item => 'power', amount => 120, tax => 0, currency => 'CAD', every => 'monthly', anchor_day => 20, next => ts(2026, 11, 20, 10), active => 'on' },
	{ uuid => 'sched-city', vendor => 'city', app => 'utilities', item => 'water', amount => 40, tax => 0, currency => 'CAD', every => 'monthly', anchor_day => 25, next => ts(2026, 11, 25, 10), active => 'on' },
];
setting('budget', 'payable_schedules', encode_json($schedules));

my $appt_n = 0;
sub appt_row {
	my ($fields) = @_;
	$appt_n++;
	my %row = (
		uuid => 'afp-appt-' . $appt_n, app => '', model => '', type => '', timestamp => $now,
		duration => '', total => '', quantity => '', amount => '', unit => '', measures => '',
		server_time => $now, source => '', account => '', movement => '', data => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$db->query(
		'insert into appointments (uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source, account, movement, data) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid app model type timestamp duration total quantity amount unit measures server_time source account movement data),
	);
}
appt_row({ app => 'cash', type => 'transaction', movement => 'inventory', account => 'cash', total => 1000, timestamp => ts(2026, 1, 1, 10) });
appt_row({ app => 'bank', type => 'transaction', movement => 'inventory', account => 'bank', total => 5000, timestamp => ts(2026, 1, 1, 10) });
appt_row({ app => 'testing', type => 'invoice', timestamp => ts(2026, 10, 1, 10), data => encode_json({ id => 'INV-1', numbers => { total => 300, tax => 0, balance => 200 }, payments => [{ amount => 100 }] }) });
appt_row({ app => 'email_test', type => 'invoice', timestamp => ts(2026, 9, 1, 10), data => encode_json({ id => 'INV-2', numbers => { total => 500, tax => 0, balance => 500 }, payments => [] }) });

my $wh_n = 0;
sub w {
	my ($fields) = @_;
	$wh_n++;
	my %row = (
		uuid => 'afp-wh-' . $wh_n, kind => 'money', type => 'transaction', movement => '', account => '',
		app => '', vendor => '', item => '', total => '', amount => '', tax => '', aux => '',
		timestamp => $now, server_time => $now, quantity => '', unit => '', place => '',
		serial_number => '', batch_uuid => '', app_uuid => '', project => '', warranty => '',
		manufacturer => '', currency => 'CAD', duration => '', notes => '', state => '',
		source_uuid => '', data => '', model => '', options => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	my @cols = sort keys %row;
	$db->query(
		'insert into warehouse (' . join(',', @cols) . ') values (' . join(',', ('?') x @cols) . ')',
		map { $row{$_} } @cols,
	);
}
w({ movement => 'income', account => 'cash', app => 'salary', vendor => 'employer', total => 2000, timestamp => ts(2026, 11, 1, 10) });
w({ movement => 'income', account => 'bank', app => 'salary', vendor => 'employer', total => 500, timestamp => ts(2026, 11, 3, 10) });
w({ movement => 'expense', account => 'cash', app => 'food', vendor => 'corner shop', item => 'testing', project => 'house', total => -25.5, amount => -25.5, timestamp => ts(2026, 11, 5, 10) });
w({ movement => 'expense', account => 'cash', app => 'food', vendor => 'corner shop', project => 'house', total => -10, amount => -10, timestamp => ts(2026, 10, 15, 10) });
w({ movement => 'expense', account => 'bank', app => 'groceries', vendor => 'market', item => 'email_test', total => -100, amount => -100, timestamp => ts(2026, 11, 2, 10) });
w({ movement => 'expense', account => 'bank', app => 'groceries', vendor => 'market', total => -100, amount => -100, timestamp => ts(2026, 9, 10, 10) });
w({ movement => 'expense', account => 'bank', app => 'travel', vendor => 'travel co', total => -250, amount => -250, timestamp => ts(2026, 8, 15, 10) });
w({ movement => 'expense', account => 'cash', app => 'food', vendor => 'corner shop', total => -4.5, amount => -4.5, timestamp => ts(2026, 11, 7, 9) });
w({ movement => 'payment', account => 'cash', app => 'food', vendor => 'corner shop', total => -50, amount => -50, source_uuid => 'bill-1', timestamp => ts(2026, 11, 6, 10) });
w({ uuid => 'bill-1', movement => 'payable', account => 'accounts_payable', app => 'food', vendor => 'corner shop', item => 'testing', total => -80, amount => -80, timestamp => ts(2026, 11, 3, 10) });
w({ uuid => 'bill-2', movement => 'payable', account => 'accounts_payable', app => 'utilities', vendor => 'hydro', total => -120, amount => -120, timestamp => ts(2026, 10, 20, 10) });
w({ uuid => 'bill-3', movement => 'advance', account => 'accounts_payable', app => 'utilities', vendor => 'city', total => -40, amount => -40, timestamp => ts(2026, 9, 15, 10) });
w({ movement => 'refund', account => 'cash', app => 'food', vendor => 'corner shop', total => 15, amount => 15, timestamp => ts(2026, 11, 4, 10) });
w({ movement => 'transfer', account => 'cash', app => 'transfer', total => -300, amount => -300, timestamp => ts(2026, 11, 3, 10) });
w({ movement => 'transfer', account => 'bank', app => 'transfer', total => 300, amount => 300, timestamp => ts(2026, 11, 3, 10) });
# An older expense at a slug vendor: the "ham hardware" / "last transaction"
# fixture, outside the trailing year so earlier questions are unaffected.
w({ movement => 'expense', account => 'libro_chequing', app => 'computer_repair', vendor => 'home_hardware', item => 'vga_cable', total => -9.04, amount => -9.04, timestamp => ts(2025, 7, 3, 10) });

$db->query("insert into ledger_accounts (uuid, code, name, type, normal, app, parent, active) values ('la-1000','1000','Cash','asset','debit','cash','','1'), ('la-4000','4000','Revenue','income','credit','salary','','1'), ('la-5000','5000','Food','expense','debit','food','','1')");
$db->query("insert into journal (uuid, entry_uuid, timestamp, account_code, debit, credit, currency, memo, source_uuid, source_kind, app, account) values ('j1','e1',?,'1000',100,0,'CAD','','','warehouse','salary','cash'), ('j2','e1',?,'4000',0,100,'CAD','','','warehouse','salary','cash'), ('j3','e2',?,'5000',25.5,0,'CAD','','','warehouse','food','cash'), ('j4','e2',?,'1000',0,25.5,'CAD','','','warehouse','food','cash')",
	ts(2026, 11, 1, 10), ts(2026, 11, 1, 10), ts(2026, 11, 5, 10), ts(2026, 11, 5, 10));

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ accounting, spoken
my @questions = (
	[ 'Show my cash statement this month.', qr/Nov 07, 2026 corner shop -\$4\.50/ ],
	[ 'Break my spending down by vendor this month.', qr/Spend by vendor this month: market \$100\.00/ ],
	[ 'Break my spending down by category this month.', qr/by app this month: groceries \$100\.00/ ],
	[ 'What income did I get this month?', qr/Income this month: \$2500\.00 across 2 receipts/ ],
	[ 'What refunds did I get this month?', qr/Refunds this month: \$15\.00 back/ ],
	[ 'What transfers did I make this month?', qr/Transfers this month: \$300\.00 moved/ ],
	[ 'What is my average spending this month?', qr/averaging \$43\.33 each/ ],
	[ 'Compare my spending this month with last month.', qr/up 1200% \(\$120\.00 more\)/ ],
	[ 'What bills do I owe?', qr/3 open bills totaling \$190\.00/ ],
	[ 'When is the hydro bill next due?', qr/hydro \$120\.00 - next Nov 20, 2026/ ],
	[ 'What payments did I make this month?', qr/Payments made this month: Nov 06, 2026 corner shop -\$50\.00/ ],
	[ 'What is owed to me on invoices?', qr/2 open invoices owing \$700\.00/ ],
	[ 'Does my trial balance balance?', qr/balanced across 2 entries/ ],
	[ 'What was my biggest expense this month?', qr/Biggest expense this month: \$100\.00/ ],
	[ 'Show my transactions for the corner shop this month.', qr/corner shop -\$25\.50/ ],
	[ 'Show my statement for the house project this month.', qr/house/ ],
	[ 'What income came from my employer this month?', qr/Income this month: \$2500\.00/ ],
);
foreach my $case (@questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_accounting_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'accounting', "accounting fast path handles: $text");
	like($r->{'speech'} // '', $expect, "accounting fast path answers: $text");
}

foreach my $text (
	'What is my cash balance?',
	'How much money is available?',
	'How much did I spend this month?',
	'How is testing doing against its budget this week?',
	'How many hours of testing did I do three weeks ago?',
	'How much testing is on hand?',
	'What is the weather today?',
	'What is the balance of my koho account?',
) {
	my $r = eval { &subs::voice_funnel_accounting_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "accounting fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('Break my spending down by vendor this month.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'accounting', 'the chain hands the breakdown question to accounting');
	like($r->{'speech'} // '', qr/by vendor this month/, 'through the whole funnel');
}
{
	my $r = eval { &subs::voice_funnel_fast('What bills do I owe?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'accounting', 'the chain hands the bills question to accounting');
}
{
	my $r = eval { &subs::voice_funnel_fast('What is my cash balance?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'accounting', 'a plain balance is not claimed by accounting');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting)$/, 'a money question is not claimed by the panels');
}

# ------------------------------------------------------------ the Guide's rule
{
	# The deterministic rule deliberately leaves money figures (bills,
	# biggest, payment-due) to the model money tool - t/600 pins that
	# decline - so accounting reads reach the screen through the learned
	# fast path below, not the rule.
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Break my spending down by vendor this month.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'accounting_query', 'the Guide rule leaves money figures to the model, as pinned');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the balance of my koho account?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'accounting_query', 'the Guide rule leaves the balance question to money');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How is testing doing against its budget this week?' }) };
	is($rule->{'action'} // '', 'budget_query', 'a budget question still routes to budget, not accounting');
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-acct-1', ?, 'act', 'break my spending down by vendor this month', 'Spend by vendor this month: market 100 dollars (1).', 'accounting_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'Break my spending down by vendor this month.' }) };
	is($fast->{'action'} // '', 'accounting_query', 'a labelled accounting turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'breakdown', 'with the mode the extractor settled');
}

# ------------------------------------------------------------ last transaction at a spoken vendor
{
	my $vendor = &subs::guide_resolve_vendor('ham hardware');
	ok($vendor && $vendor->{'ok'}, 'the spoken ham hardware resolves to a vendor');
	is($vendor->{'target'}->{'vendor'} // '', 'home_hardware', 'to the canonical home_hardware key');
	is($vendor->{'target'}->{'name'} // '', 'Home Hardware', 'and its display name');
	my $none = &subs::guide_resolve_vendor('zzznope');
	ok(!$none->{'ok'}, 'an unknown vendor does not resolve');
	is($none->{'reason'} // '', 'none', 'with reason none');
}
{
	my $p = &subs::_voice_funnel_accounting_params('What was my last transaction at ham hardware?', {});
	ok($p && ref $p eq 'HASH', 'the last-transaction question parses');
	is($p->{'mode'} // '', 'statement', 'as a statement');
	is($p->{'vendor'} // '', 'ham hardware', 'keeping ham hardware without question punctuation');
	is($p->{'period'} // '', 'all time', 'defaulting to all time');
	is($p->{'count'} // 0, 1, 'and one line');

	my $q = &subs::_voice_funnel_accounting_params('What was my most recent purchase at ham hardware last month?', {});
	is($q->{'mode'} // '', 'statement', 'a most-recent purchase is a statement too');
	is($q->{'period'} // '', 'last month', 'an explicit period is kept over all time');
	is($q->{'vendor'} // '', 'ham hardware', 'and the vendor is still clean');
	is($q->{'count'} // 0, 1, 'with one row');
}
{
	my $rule = &subs::guide_turn_action_rule({ question => 'What was my last transaction at ham hardware?' });
	is($rule->{'action'} // '', 'accounting_query', 'the Guide rule routes the last transaction to accounting');
	is($rule->{'params'}->{'mode'} // '', 'statement', 'in statement mode');
	is($rule->{'params'}->{'vendor'} // '', 'ham hardware', 'with the spoken vendor');
	is($rule->{'params'}->{'period'} // '', 'all time', 'over all time');
	is($rule->{'params'}->{'count'} // 0, 1, 'and one line');

	my $r = &subs::voice_funnel_accounting_answer('What was my last transaction at ham hardware?', { chip_id => $device });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'accounting', 'the watch fast path answers it');
	like($r->{'speech'} // '', qr/Jul 03, 2025 Home Hardware -\$9\.04/, 'naming the date, formatted vendor and amount');
	like($r->{'speech'} // '', qr/vga_cable/, 'and the item');
	unlike($r->{'speech'} // '', qr/No transactions/, 'never the empty this-month answer');

	my $ans = &subs::guide_accounting_answer({ mode => 'statement', vendor => 'ham hardware', period => 'all time', count => 1 });
	ok($ans && $ans->{'ok'}, 'the accounting answer resolves the spoken vendor');
	like($ans->{'speech'} // '', qr/Jul 03, 2025 Home Hardware -\$9\.04/, 'with the same readable line');
}
{
	package FakeVendorRows;
	sub new { bless { rows => $_[1] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }
	package main;
	{
		no warnings 'redefine';
		local *subs::db_query = sub {
			my ($sql) = @_;
			if ($sql =~ /distinct vendor from warehouse/) {
				return FakeVendorRows->new([ { vendor => 'home_hardware' }, { vendor => 'home_hardwares' } ]);
			}
			return FakeVendorRows->new([]);
		};
		my $amb = &subs::guide_resolve_vendor('ham hardware');
		ok(!$amb->{'ok'}, 'two near vendors are not silently picked');
		is($amb->{'reason'} // '', 'ambiguous', 'the resolver reports ambiguous');
		my $ans = &subs::guide_accounting_answer({ mode => 'statement', vendor => 'ham hardware', period => 'all time' });
		like($ans->{'speech'} // '', qr/No transactions all time/, 'an ambiguous vendor matches nothing rather than guessing one');
	}
}
{
	my $wh = &subs::guide_warehouse_answer({ mode => 'purchases', vendor => 'ham hardware', period => 'last year' });
	ok($wh && $wh->{'ok'}, 'warehouse purchases resolves the same spoken vendor');
	like($wh->{'speech'} // '', qr/At Home Hardware last year: 1 purchase totaling \$9\.04/, 'and names the canonical vendor');
}

done_testing();
