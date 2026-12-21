# tests-for: lib/JawnOS/Domain/GuideAccounting.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/DailyVoice.pm public/js/manager/help.js
# covers:    two hundred statements a normal person would use on the
#           Accounting panel: balances and available cash (now and at a
#           past moment), statement lines, breakdowns by vendor/app/
#           account/project/item/movement, income, refunds, transfers,
#           averages, period compares, open bills with ages and buckets,
#           bill schedules and next-due dates, payments made, biggest
#           expenses, net worth, the trial balance, receivables - and the
#           commands (pay a bill, add a bill, record a spend) routed to
#           their staged app actions. Plus declaration, route, controller,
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
use Mojo::JSON qw(decode_json encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-acctq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, app text, vendor text, item text, total text, amount text, tax text, aux text, timestamp text, server_time text, quantity text, unit text, place text, serial_number text, batch_uuid text, app_uuid text, project text, warranty text, manufacturer text, currency text, duration text, notes text, state text, source_uuid text, data text, model text, options text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table journal (uuid text, entry_uuid text, timestamp text, account_code text, debit text, credit text, currency text, memo text, source_uuid text, source_kind text, app text, account text)');
$db->query('create table ledger_accounts (uuid text, code text, name text, type text, normal text, app text, parent text, active text)');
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
my $now    = ts(2026, 11, 7, 12, 0, 0);   # a Saturday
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
my $schedules = [
	{ uuid => 'sched-hydro', vendor => 'hydro', app => 'utilities', item => 'power', amount => 120, tax => 0, currency => 'CAD', every => 'monthly', anchor_day => 20, next => ts(2026, 11, 20, 10), active => 'on' },
	{ uuid => 'sched-city', vendor => 'city', app => 'utilities', item => 'water', amount => 40, tax => 0, currency => 'CAD', every => 'monthly', anchor_day => 25, next => ts(2026, 11, 25, 10), active => 'on' },
	{ uuid => 'sched-old', vendor => 'old shop', app => 'food', item => '', amount => 10, tax => 0, currency => 'CAD', every => 'monthly', next => 0, active => 'off', finished => 1 },
];
setting('budget', 'payable_schedules', encode_json($schedules));

# Balance anchors at the start of the year, and two open invoices.
my $appt_n = 0;
sub appt_row {
	my ($fields) = @_;
	$appt_n++;
	my %row = (
		uuid => 'bq-appt-' . $appt_n, app => '', model => '', type => '', timestamp => $now,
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
appt_row({ app => 'testing', type => 'invoice', timestamp => ts(2026, 8, 1, 10), data => encode_json({ id => 'INV-0', numbers => { total => 90, tax => 0, balance => 0 }, payments => [{ amount => 90 }] }) });

my $wh_n = 0;
sub w {
	my ($fields) = @_;
	$wh_n++;
	my %row = (
		uuid => 'bq-wh-' . $wh_n, kind => 'money', type => 'transaction', movement => '', account => '',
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

# A balanced two-entry journal for the trial balance.
$db->query("insert into ledger_accounts (uuid, code, name, type, normal, app, parent, active) values ('la-1000','1000','Cash','asset','debit','cash','','1'), ('la-4000','4000','Revenue','income','credit','salary','','1'), ('la-5000','5000','Food','expense','debit','food','','1')");
$db->query("insert into journal (uuid, entry_uuid, timestamp, account_code, debit, credit, currency, memo, source_uuid, source_kind, app, account) values ('j1','e1',?,'1000',100,0,'CAD','','','warehouse','salary','cash'), ('j2','e1',?,'4000',0,100,'CAD','','','warehouse','salary','cash'), ('j3','e2',?,'5000',25.5,0,'CAD','','','warehouse','food','cash'), ('j4','e2',?,'1000',0,25.5,'CAD','','','warehouse','food','cash')",
	ts(2026, 11, 1, 10), ts(2026, 11, 1, 10), ts(2026, 11, 5, 10), ts(2026, 11, 5, 10));

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ 180 reads
sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}
sub at {
	my ($when, $extra) = @_;
	return { timestamp => $when, %{ $extra } };
}

my @reads = (
	# balances, available, accounts (1-20)
	[ 'What are my account balances?', qa({ mode => 'balance' }), qr/bank \$5350\.00.*cash \$2625\.00|cash \$2625\.00.*bank \$5350\.00/s ],
	[ 'What is my cash balance?', qa({ mode => 'balance', account => 'cash' }), qr/cash \$2625\.00/ ],
	[ 'What is my bank balance?', qa({ mode => 'balance', account => 'bank' }), qr/bank \$5350\.00/ ],
	[ 'What is the zzzacc balance?', qa({ mode => 'balance', account => 'zzzacc' }), qr/no account called zzzacc/ ],
	[ 'How much money is available?', qa({ mode => 'available' }), qr/\$7875\.00 available in total/ ],
	[ 'How much cash is available?', qa({ mode => 'available', account => 'cash' }), qr/\$2525\.00 available in cash/ ],
	[ 'How much bank money is available?', qa({ mode => 'available', account => 'bank' }), qr/\$5350\.00 available in bank/ ],
	[ 'Which accounts do I have?', qa({ mode => 'accounts' }), qr/Accounts: bank \$5350\.00, cash \$2625\.00/ ],
	[ 'What was my cash balance at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'balance', account => 'cash' }), qr/cash \$990\.00/ ],
	[ 'What was my bank balance at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'balance', account => 'bank' }), qr/bank \$4650\.00/ ],
	[ 'What were my balances at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'balance' }), qr/cash \$990\.00.*bank \$4650\.00|bank \$4650\.00.*cash \$990\.00/s ],
	[ 'How much cash was available at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'available', account => 'cash' }), qr/\$890\.00 available in cash/ ],
	[ 'What were my balances in mid-January?', at(ts(2026, 1, 15, 12), { mode => 'balance' }), qr/cash \$1000\.00.*bank \$5000\.00|cash \$1000\.00/ ],
	[ 'What were my balances before the year started?', at(ts(2025, 12, 31, 12), { mode => 'balance' }), qr/cash \$0\.00/ ],
	[ 'What was my cash balance on November 1?', at(ts(2026, 11, 1, 12), { mode => 'balance', account => 'cash' }), qr/cash \$2990\.00/ ],
	[ 'How much bank money was available at the end of September?', at(ts(2026, 9, 30, 12), { mode => 'available', account => 'bank' }), qr/\$4650\.00 available in bank/ ],
	[ 'Which accounts did I have at the end of October, with balances?', at(ts(2026, 10, 31, 12), { mode => 'accounts' }), qr/cash \$990\.00/ ],
	[ 'What is my Cash balance, capitalised?', qa({ mode => 'balance', account => 'Cash' }), qr/cash \$2625\.00/ ],
	[ 'How much was available in total in mid-January?', at(ts(2026, 1, 15, 12), { mode => 'available' }), qr/\$5900\.00 available in total/ ],
	[ 'What was my bank balance at the end of August?', at(ts(2026, 8, 31, 12), { mode => 'balance', account => 'bank' }), qr/bank \$4750\.00/ ],
	# statement lines (21-44)
	[ 'Show my statement this month.', qa({ mode => 'statement', period => 'this month' }), qr/Statement this month: Nov 07, 2026 corner shop -\$4\.50/ ],
	[ 'Show my cash statement this month.', qa({ mode => 'statement', account => 'cash', period => 'this month' }), qr/cash/ ],
	[ 'Show my bank statement this month.', qa({ mode => 'statement', account => 'bank', period => 'this month' }), qr/market -\$100\.00/ ],
	[ 'Show my corner shop transactions this month.', qa({ mode => 'statement', vendor => 'corner shop', period => 'this month' }), qr/corner shop -\$25\.50/ ],
	[ 'Show my food transactions this month.', qa({ mode => 'statement', app => 'food', period => 'this month' }), qr/food/ ],
	[ 'Show my house project transactions this month.', qa({ mode => 'statement', project => 'house', period => 'this month' }), qr/house|testing/ ],
	[ 'Show my income lines this month.', qa({ mode => 'statement', movement => 'income', period => 'this month' }), qr/employer \$2000\.00/ ],
	[ 'Show my last three expenses this month.', qa({ mode => 'statement', movement => 'expense', period => 'this month', count => 3 }), qr/market -\$100\.00/ ],
	[ 'Show my statement last month.', qa({ mode => 'statement', period => 'last month' }), qr/Oct 15, 2026 corner shop -\$10\.00/ ],
	[ 'Show my statement today.', qa({ mode => 'statement', period => 'today' }), qr/Nov 07, 2026 corner shop -\$4\.50/ ],
	[ 'Show my statement yesterday.', qa({ mode => 'statement', period => 'yesterday' }), qr/Nov 06, 2026 corner shop -\$50\.00/ ],
	[ 'Show two statement lines this month.', qa({ mode => 'statement', period => 'this month', count => 2 }), qr/and 8 more/ ],
	[ 'Show twenty statement lines this month.', qa({ mode => 'statement', period => 'this month', count => 20 }), qr/employer \$2000\.00/ ],
	[ 'Show my statement for the trailing year.', qa({ mode => 'statement', period => 'trailing_year', count => 20 }), qr/travel co -\$250\.00/ ],
	[ 'Show my market transactions this month.', qa({ mode => 'statement', vendor => 'market', period => 'this month' }), qr/market -\$100\.00/ ],
	[ 'Show my groceries transactions this year.', qa({ mode => 'statement', app => 'groceries', period => 'this year' }), qr/groceries/ ],
	[ 'Show my transfers this month.', qa({ mode => 'statement', movement => 'transfer', period => 'this month' }), qr/transfer/ ],
	[ 'Show my refunds this month.', qa({ mode => 'statement', movement => 'refund', period => 'this month' }), qr/corner shop \$15\.00/ ],
	[ 'Show transactions for a vendor I never used.', qa({ mode => 'statement', vendor => 'zzznope', period => 'this month' }), qr/No transactions this month/ ],
	[ 'Show my statement last year.', qa({ mode => 'statement', period => 'last year' }), qr/No transactions last year/ ],
	[ 'Show my cash corner shop lines this month.', qa({ mode => 'statement', account => 'cash', vendor => 'corner shop', period => 'this month' }), qr/corner shop -\$25\.50/ ],
	[ 'Show my travel transactions in the trailing year.', qa({ mode => 'statement', app => 'travel', period => 'trailing_year' }), qr/travel co -\$250\.00/ ],
	[ 'Show my payments this month as a statement.', qa({ mode => 'statement', movement => 'payment', period => 'this month' }), qr/corner shop -\$50\.00/ ],
	[ 'Show my house project lines last month.', qa({ mode => 'statement', project => 'house', period => 'last month' }), qr/corner shop -\$10\.00/ ],
	# breakdowns (45-69)
	[ 'Break my spending down by vendor this month.', qa({ mode => 'breakdown', group => 'vendor', period => 'this month' }), qr/Spend by vendor this month: market \$100\.00 \(1\), corner shop \$30\.00 \(2\)/ ],
	[ 'Break my spending down by category this month.', qa({ mode => 'breakdown', group => 'app', period => 'this month' }), qr/by app this month: groceries \$100\.00 \(1\), food \$30\.00 \(2\)/ ],
	[ 'Break my spending down by account this month.', qa({ mode => 'breakdown', group => 'account', period => 'this month' }), qr/by account this month: bank \$100\.00 \(1\), cash \$30\.00 \(2\)/ ],
	[ 'Break my spending down by project this month.', qa({ mode => 'breakdown', group => 'project', period => 'this month' }), qr/by project this month: \(none\) \$104\.50 \(2\), house \$25\.50 \(1\)/ ],
	[ 'Break my spending down by item this month.', qa({ mode => 'breakdown', group => 'item', period => 'this month' }), qr/by item this month: email_test \$100\.00 \(1\), testing \$25\.50 \(1\), \(no item\) \$4\.50 \(1\)/ ],
	[ 'Break money by movement this month.', qa({ mode => 'breakdown', group => 'movement', movement => 'income,expense', period => 'this month' }), qr/by movement this month: income \$2500\.00 \(2\), expense \$130\.00 \(3\)/ ],
	[ 'Break my spending down by vendor last month.', qa({ mode => 'breakdown', group => 'vendor', period => 'last month' }), qr/by vendor last month: corner shop \$10\.00 \(1\)/ ],
	[ 'Break my spending down by vendor over the trailing year.', qa({ mode => 'breakdown', group => 'vendor', period => 'trailing_year' }), qr/by vendor the last year: travel co \$250\.00 \(1\), market \$200\.00 \(2\), corner shop \$40\.00 \(3\)/ ],
	[ 'Break my income down by vendor this month.', qa({ mode => 'breakdown', movement => 'income', group => 'vendor', period => 'this month' }), qr/Income by vendor this month: employer \$2500\.00 \(2\)/ ],
	[ 'Break my income down by account this month.', qa({ mode => 'breakdown', movement => 'income', group => 'account', period => 'this month' }), qr/Income by account this month: cash \$2000\.00 \(1\), bank \$500\.00 \(1\)/ ],
	[ 'Break my payments down by vendor this month.', qa({ mode => 'breakdown', movement => 'payment', group => 'vendor', period => 'this month' }), qr/Payments made by vendor this month: corner shop \$50\.00 \(1\)/ ],
	[ 'Break my refunds down by vendor this month.', qa({ mode => 'breakdown', movement => 'refund', group => 'vendor', period => 'this month' }), qr/Refunds by vendor this month: corner shop \$15\.00 \(1\)/ ],
	[ 'Break my transfers down by account this month.', qa({ mode => 'breakdown', movement => 'transfer', group => 'account', period => 'this month' }), qr/Transfers by account this month: (bank|cash) \$300\.00 \(1\), (bank|cash) \$300\.00 \(1\)/ ],
	[ 'Break my food spending down by vendor this month.', qa({ mode => 'breakdown', app => 'food', group => 'vendor', period => 'this month' }), qr/by vendor this month: corner shop \$30\.00 \(2\)/ ],
	[ 'Break my corner shop spending down by category this month.', qa({ mode => 'breakdown', vendor => 'corner shop', group => 'app', period => 'this month' }), qr/by app this month: food \$30\.00 \(2\)/ ],
	[ 'Break my cash spending down by vendor this month.', qa({ mode => 'breakdown', account => 'cash', group => 'vendor', period => 'this month' }), qr/by vendor this month: corner shop \$30\.00 \(2\)/ ],
	[ 'Break my house project spending by vendor over the year.', qa({ mode => 'breakdown', project => 'house', group => 'vendor', period => 'this year' }), qr/by vendor this year: corner shop \$35\.50 \(2\)/ ],
	[ 'Break my spending down by vendor this week.', qa({ mode => 'breakdown', group => 'vendor', period => 'this week' }), qr/by vendor this week: market \$100\.00 \(1\), corner shop \$30\.00 \(2\)/ ],
	[ 'Break my income down by category this month.', qa({ mode => 'breakdown', movement => 'income', group => 'app', period => 'this month' }), qr/by app this month: salary \$2500\.00 \(2\)/ ],
	[ 'Break my spending down by item over the trailing year.', qa({ mode => 'breakdown', group => 'item', period => 'trailing_year' }), qr/by item the last year: \(no item\) \$364\.50 \(4\), email_test \$100\.00 \(1\), testing \$25\.50 \(1\)/ ],
	[ 'Break my spending down by a bogus grouping.', qa({ mode => 'breakdown', group => 'bogus', period => 'this month' }), qr/by vendor this month: market \$100\.00/ ],
	[ 'Break my spending down by vendor in a month with none.', qa({ mode => 'breakdown', group => 'vendor', period => 'last year' }), qr/Nothing recorded last year/ ],
	[ 'Break my income down by vendor last month.', qa({ mode => 'breakdown', movement => 'income', group => 'vendor', period => 'last month' }), qr/Nothing recorded last month/ ],
	[ 'Break my refunds down by vendor over the trailing year.', qa({ mode => 'breakdown', movement => 'refund', group => 'vendor', period => 'trailing_year' }), qr/Refunds by vendor the last year: corner shop \$15\.00 \(1\)/ ],
	[ 'Break my payments down by account this month.', qa({ mode => 'breakdown', movement => 'payment', group => 'account', period => 'this month' }), qr/Payments made by account this month: cash \$50\.00 \(1\)/ ],
	# income, refunds, transfers, averages (70-95)
	[ 'What income did I get this month?', qa({ mode => 'income', period => 'this month' }), qr/Income this month: \$2500\.00 across 2 receipts, averaging \$1250\.00 each/ ],
	[ 'What income did I get last month?', qa({ mode => 'income', period => 'last month' }), qr/No income last month/ ],
	[ 'What income did I get this year?', qa({ mode => 'income', period => 'this year' }), qr/Income this year: \$2500\.00/ ],
	[ 'What income did I get in the trailing year?', qa({ mode => 'income', period => 'trailing_year' }), qr/Income the last year: \$2500\.00/ ],
	[ 'What income came from my employer this month?', qa({ mode => 'income', vendor => 'employer', period => 'this month' }), qr/Income this month: \$2500\.00/ ],
	[ 'What income landed in my bank account this month?', qa({ mode => 'income', account => 'bank', period => 'this month' }), qr/Income this month: \$500\.00 across 1 receipt/ ],
	[ 'What income came today?', qa({ mode => 'income', period => 'today' }), qr/No income today/ ],
	[ 'What income came yesterday?', qa({ mode => 'income', period => 'yesterday' }), qr/No income yesterday/ ],
	[ 'What refunds did I get this month?', qa({ mode => 'refunds', period => 'this month' }), qr/Refunds this month: \$15\.00 back across 1 refund/ ],
	[ 'What refunds did I get last month?', qa({ mode => 'refunds', period => 'last month' }), qr/No refunds last month/ ],
	[ 'What refunds did I get in the trailing year?', qa({ mode => 'refunds', period => 'trailing_year' }), qr/Refunds the last year: \$15\.00/ ],
	[ 'What refunds came from the corner shop this month?', qa({ mode => 'refunds', vendor => 'corner shop', period => 'this month' }), qr/Refunds this month: \$15\.00/ ],
	[ 'What transfers did I make this month?', qa({ mode => 'transfers', period => 'this month' }), qr/Transfers this month: \$300\.00 moved across 2 transfer rows/ ],
	[ 'What transfers did I make last month?', qa({ mode => 'transfers', period => 'last month' }), qr/No transfers last month/ ],
	[ 'What transfers did I make in the trailing year?', qa({ mode => 'transfers', period => 'trailing_year' }), qr/Transfers the last year: \$300\.00 moved/ ],
	[ 'What transfers landed in my bank account this month?', qa({ mode => 'transfers', account => 'bank', period => 'this month' }), qr/Transfers this month: \$300\.00 moved/ ],
	[ 'What is my average spending this month?', qa({ mode => 'average', period => 'this month' }), qr/Spend this month: \$130\.00 across 3 rows, averaging \$43\.33 each \(\$4\.33 a day\)/ ],
	[ 'What is my average spending last month?', qa({ mode => 'average', period => 'last month' }), qr/ averaging \$10\.00 each \(\$0\.32 a day\)/ ],
	[ 'What is my average income this month?', qa({ mode => 'average', movement => 'income', period => 'this month' }), qr/Income this month: \$2500\.00 across 2 rows, averaging \$1250\.00 each \(\$83\.33 a day\)/ ],
	[ 'What is my average spending this week?', qa({ mode => 'average', period => 'this week' }), qr/\$18\.57 a day/ ],
	[ 'What is my average payment this month?', qa({ mode => 'average', movement => 'payment', period => 'this month' }), qr/\$1\.67 a day/ ],
	[ 'What is my average refund over the trailing year?', qa({ mode => 'average', movement => 'refund', period => 'trailing_year' }), qr/\$0\.04 a day/ ],
	[ 'What is my average spending today?', qa({ mode => 'average', period => 'today' }), qr/averaging \$4\.50 each \(\$4\.50 a day\)/ ],
	[ 'What is my average corner shop spending this month?', qa({ mode => 'average', vendor => 'corner shop', period => 'this month' }), qr/\$1\.00 a day/ ],
	[ 'What is my average bank spending this month?', qa({ mode => 'average', account => 'bank', period => 'this month' }), qr/\$3\.33 a day/ ],
	[ 'What was my average income last month?', qa({ mode => 'average', movement => 'income', period => 'last month' }), qr/Nothing recorded last month/ ],
	[ 'What is my average refund this month?', qa({ mode => 'average', movement => 'refund', period => 'this month' }), qr/\$0\.50 a day/ ],
	[ 'What is my average transfer this month?', qa({ mode => 'average', movement => 'transfer', period => 'this month' }), qr/\$600\.00 across 2 rows, averaging \$300\.00 each \(\$20\.00 a day\)/ ],
	[ 'What is my average food spending this month?', qa({ mode => 'average', app => 'food', period => 'this month' }), qr/Spend this month: \$30\.00 across 2 rows/ ],
	[ 'What was my average spending last year?', qa({ mode => 'average', period => 'last year' }), qr/Nothing recorded last year/ ],
	# compares (96-110)
	[ 'Compare my spending this month with last month.', qa({ mode => 'compare', period => 'this month' }), qr/Spend this month: \$130\.00 vs \$10\.00 in the period before, up 1200% \(\$120\.00 more\)/ ],
	[ 'Compare my income this month with last month.', qa({ mode => 'compare', movement => 'income', period => 'this month' }), qr/Income this month: \$2500\.00 vs \$0\.00 in the period before, up from nothing \(\$2500\.00 more\)/ ],
	[ 'Compare my spending this week with last week.', qa({ mode => 'compare', period => 'this week' }), qr/Spend this week: \$130\.00 vs \$0\.00 in the period before, up from nothing \(\$130\.00 more\)/ ],
	[ 'Compare my spending today with yesterday.', qa({ mode => 'compare', period => 'today' }), qr/Spend today: \$4\.50 vs \$0\.00 in the period before, up from nothing/ ],
	[ 'Compare my payments this month with last month.', qa({ mode => 'compare', movement => 'payment', period => 'this month' }), qr/Payments made this month: \$50\.00 vs \$0\.00/ ],
	[ 'Compare my refunds this month with last month.', qa({ mode => 'compare', movement => 'refund', period => 'this month' }), qr/Refunds this month: \$15\.00 vs \$0\.00/ ],
	[ 'Compare my transfers this month with last month.', qa({ mode => 'compare', movement => 'transfer', period => 'this month' }), qr/Transfers this month: \$600\.00 vs \$0\.00/ ],
	[ 'Compare my spending in the trailing year with the year before.', qa({ mode => 'compare', period => 'trailing_year' }), qr/Spend the last year: \$490\.00 vs \$0\.00 in the period before/ ],
	[ 'Compare my spending this year with last year.', qa({ mode => 'compare', period => 'this year' }), qr/Spend this year: \$490\.00 vs \$0\.00/ ],
	[ 'Compare my cash income this month with last month.', qa({ mode => 'compare', movement => 'income', account => 'cash', period => 'this month' }), qr/Income this month: \$2000\.00 vs \$0\.00/ ],
	[ 'Compare my corner shop spending this month with last month.', qa({ mode => 'compare', vendor => 'corner shop', period => 'this month' }), qr/Spend this month: \$30\.00 vs \$10\.00 in the period before, up 200% \(\$20\.00 more\)/ ],
	[ 'Compare my food spending this month with last month.', qa({ mode => 'compare', app => 'food', period => 'this month' }), qr/Spend this month: \$30\.00 vs \$10\.00/ ],
	[ 'Compare my house project spending this month with last month.', qa({ mode => 'compare', project => 'house', period => 'this month' }), qr/up 155% \(\$15\.50 more\)/ ],
	[ 'Compare my spending yesterday with the day before.', qa({ mode => 'compare', period => 'yesterday' }), qr/Spend yesterday: \$0\.00 vs \$25\.50 in the period before, down 100% \(\$25\.50 less\)/ ],
	[ 'Compare my refunds this year with last year.', qa({ mode => 'compare', movement => 'refund', period => 'this year' }), qr/Refunds this year: \$15\.00 vs \$0\.00/ ],
	# bills and schedules (111-135)
	[ 'What bills do I owe?', qa({ mode => 'bills' }), qr/3 open bills totaling \$190\.00 \(current \$150\.00, 31-60 \$40\.00, 61-90 \$0\.00, over 90 \$0\.00\); oldest is city \$40\.00, 53 days old/ ],
	[ 'What do I owe hydro?', qa({ mode => 'bills', vendor => 'hydro' }), qr/1 open bill totaling \$120\.00/ ],
	[ 'What do I still owe the corner shop?', qa({ mode => 'bills', vendor => 'corner shop' }), qr/1 open bill totaling \$30\.00/ ],
	[ 'What do I owe a vendor I never used?', qa({ mode => 'bills', vendor => 'zzznope' }), qr/Nothing is owed on open bills/ ],
	[ 'What bills were open at the end of September?', at(ts(2026, 9, 30, 12), { mode => 'bills' }), qr/1 open bill totaling \$40\.00/ ],
	[ 'What bills were open on November 4?', at(ts(2026, 11, 4, 12), { mode => 'bills' }), qr/3 open bills totaling \$240\.00/ ],
	[ 'When are my recurring bills?', qa({ mode => 'schedule' }), qr/Bill schedules: hydro \$120\.00 - next Nov 20, 2026 \(every monthly\); city \$40\.00 - next Nov 25, 2026 \(every monthly\); old shop \$10\.00 - finished/ ],
	[ 'When is the hydro bill next due?', qa({ mode => 'schedule', vendor => 'hydro' }), qr/hydro \$120\.00 - next Nov 20, 2026/ ],
	[ 'When is the city bill next due?', qa({ mode => 'schedule', vendor => 'city' }), qr/city \$40\.00 - next Nov 25, 2026/ ],
	[ 'What schedules does zzznope have?', qa({ mode => 'schedule', vendor => 'zzznope' }), qr/No bill schedule for zzznope/ ],
	[ 'Is the old shop schedule finished?', qa({ mode => 'schedule', vendor => 'old shop' }), qr/old shop \$10\.00 - finished/ ],
	[ 'What is my oldest open bill?', qa({ mode => 'bills' }), qr/oldest is city \$40\.00, 53 days old/ ],
	[ 'How much of my open bills is current?', qa({ mode => 'bills' }), qr/current \$150\.00/ ],
	[ 'How much of my open bills is 31 to 60 days old?', qa({ mode => 'bills' }), qr/31-60 \$40\.00/ ],
	[ 'How much do I owe in total on bills?', qa({ mode => 'bills' }), qr/3 open bills totaling \$190\.00/ ],
	[ 'How much is the hydro schedule for?', qa({ mode => 'schedule', vendor => 'hydro' }), qr/hydro \$120\.00/ ],
	[ 'When is the city schedule next due?', qa({ mode => 'schedule', vendor => 'city' }), qr/next Nov 25, 2026/ ],
	[ 'What bills were open at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'bills' }), qr/2 open bills totaling \$160\.00/ ],
	[ 'What bills were open on December 1?', at(ts(2026, 12, 1, 12), { mode => 'bills' }), qr/31-60 \$120\.00/ ],
	[ 'What bills will be over 90 days old on December 25?', at(ts(2026, 12, 25, 12), { mode => 'bills' }), qr/over 90 \$40\.00/ ],
	[ 'How often does the hydro bill repeat?', qa({ mode => 'schedule', vendor => 'hydro' }), qr/every monthly/ ],
	[ 'What did I owe hydro at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'bills', vendor => 'hydro' }), qr/1 open bill totaling \$120\.00/ ],
	[ 'What bills were open on November 3?', at(ts(2026, 11, 3, 12), { mode => 'bills' }), qr/3 open bills totaling \$240\.00/ ],
	[ 'What is the next bill coming due, by schedule?', qa({ mode => 'schedule' }), qr/Bill schedules: hydro/ ],
	[ 'How much is the city schedule for?', qa({ mode => 'schedule', vendor => 'city' }), qr/city \$40\.00/ ],
	# payments and biggest (136-150)
	[ 'What payments did I make this month?', qa({ mode => 'payments', period => 'this month' }), qr/Payments made this month: Nov 06, 2026 corner shop -\$50\.00/ ],
	[ 'What payments did I make last month?', qa({ mode => 'payments', period => 'last month' }), qr/No transactions last month/ ],
	[ 'What payments did I make to the corner shop this month?', qa({ mode => 'payments', vendor => 'corner shop', period => 'this month' }), qr/Payments made this month: .*corner shop -\$50\.00/ ],
	[ 'What payments did I make in the trailing year?', qa({ mode => 'payments', period => 'trailing_year' }), qr/Payments made the last year: .*corner shop -\$50\.00/ ],
	[ 'What payments did I make today?', qa({ mode => 'payments', period => 'today' }), qr/No transactions today/ ],
	[ 'What payments did I make yesterday?', qa({ mode => 'payments', period => 'yesterday' }), qr/Payments made yesterday: .*corner shop -\$50\.00/ ],
	[ 'What was my biggest expense this month?', qa({ mode => 'biggest', period => 'this month' }), qr/Biggest expense this month: \$100\.00 at Nov 02, 2026 market -\$100\.00/ ],
	[ 'What was my biggest expense last month?', qa({ mode => 'biggest', period => 'last month' }), qr/Biggest expense last month: \$10\.00/ ],
	[ 'What was my biggest expense in the trailing year?', qa({ mode => 'biggest', period => 'trailing_year' }), qr/Biggest expense the last year: \$250\.00/ ],
	[ 'What was my biggest corner shop expense?', qa({ mode => 'biggest', vendor => 'corner shop', period => 'trailing_year' }), qr/Biggest expense the last year: \$25\.50/ ],
	[ 'What was my biggest bank expense this month?', qa({ mode => 'biggest', account => 'bank', period => 'this month' }), qr/Biggest expense this month: \$100\.00/ ],
	[ 'What was my biggest expense today?', qa({ mode => 'biggest', period => 'today' }), qr/Biggest expense today: \$4\.50/ ],
	[ 'What was my biggest expense yesterday?', qa({ mode => 'biggest', period => 'yesterday' }), qr/No expenses yesterday/ ],
	[ 'What was my biggest income this month?', qa({ mode => 'biggest', movement => 'income', period => 'this month' }), qr/Biggest income this month: \$2000\.00/ ],
	[ 'What was my biggest food expense this month?', qa({ mode => 'biggest', app => 'food', period => 'this month' }), qr/Biggest expense this month: \$25\.50/ ],
	# net worth, trial balance, receivables (151-165)
	[ 'What is my net worth?', qa({ mode => 'networth' }), qr/Net worth: \$7785\.00 \(assets \$7975\.00 less \$190\.00 owed on open bills\)/ ],
	[ 'What was my net worth at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'networth' }), qr/Net worth: \$5480\.00/ ],
	[ 'What was my net worth in mid-January?', at(ts(2026, 1, 15, 12), { mode => 'networth' }), qr/Net worth: \$6000\.00/ ],
	[ 'Does my trial balance balance?', qa({ mode => 'trial' }), qr/Trial balance at Nov 07, 2026: debits \$100\.00, credits \$100\.00 - balanced across 2 entries/ ],
	[ 'Did my trial balance balance before the year?', at(ts(2025, 12, 31, 12), { mode => 'trial' }), qr/balanced across 0 entries/ ],
	[ 'Did my trial balance balance on November 1?', at(ts(2026, 11, 1, 12), { mode => 'trial' }), qr/balanced across 1 entry/ ],
	[ 'What is owed to me on invoices?', qa({ mode => 'receivables' }), qr/2 open invoices owing \$700\.00/ ],
	[ 'What was owed to me in mid-October?', at(ts(2026, 10, 15, 12), { mode => 'receivables' }), qr/2 open invoices owing \$700\.00/ ],
	[ 'What was owed to me at the end of August?', at(ts(2026, 8, 31, 12), { mode => 'receivables' }), qr/Nothing is owed to you on open invoices/ ],
	[ 'What is the oldest invoice owed to me?', qa({ mode => 'receivables' }), qr/Sep 01, 2026 email_test \$500\.00/ ],
	[ 'What was my net worth on December 25?', at(ts(2026, 12, 25, 12), { mode => 'networth' }), qr/Net worth: \$7785\.00/ ],
	[ 'Did my trial balance balance on November 5?', at(ts(2026, 11, 5, 12), { mode => 'trial' }), qr/balanced across 2 entries/ ],
	[ 'What was owed to me on November 3?', at(ts(2026, 11, 3, 12), { mode => 'receivables' }), qr/owing \$700\.00/ ],
	[ 'Which accounts did I have at the end of October?', at(ts(2026, 10, 31, 12), { mode => 'accounts' }), qr/Accounts: bank \$4650\.00, cash \$990\.00/ ],
	[ 'How much was available in total on November 1?', at(ts(2026, 11, 1, 12), { mode => 'available' }), qr/\$7540\.00 available in total/ ],
	# edges (166-180)
	[ 'An accounting mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that accounting question/ ],
	[ 'What is the balance of the zzzacc account?', qa({ mode => 'balance', account => 'zzzacc' }), qr/no account called zzzacc/ ],
	[ 'Show transactions for an app I never used.', qa({ mode => 'statement', app => 'zzzapp', period => 'this month' }), qr/No transactions this month/ ],
	[ 'Break spending by vendor for a vendor I never used.', qa({ mode => 'breakdown', vendor => 'zzznope', group => 'vendor', period => 'this month' }), qr/Nothing recorded this month/ ],
	[ 'What income came from a vendor I never used?', qa({ mode => 'income', vendor => 'zzznope', period => 'this month' }), qr/No income this month/ ],
	[ 'What refunds came from the market?', qa({ mode => 'refunds', vendor => 'market', period => 'this month' }), qr/No refunds this month/ ],
	[ 'What transfers went through the zzzacc account?', qa({ mode => 'transfers', account => 'zzzacc', period => 'this month' }), qr/no account called zzzacc/ ],
	[ 'Did my trial balance balance in 2020?', at(ts(2020, 1, 15, 12), { mode => 'trial' }), qr/balanced across 0 entries/ ],
	[ 'What was owed to me in 2020?', at(ts(2020, 1, 15, 12), { mode => 'receivables' }), qr/Nothing is owed/ ],
	[ 'What was my net worth in 2020?', at(ts(2020, 1, 15, 12), { mode => 'networth' }), qr/Net worth: \$0\.00/ ],
	[ 'What was my biggest expense at a vendor I never used?', qa({ mode => 'biggest', vendor => 'zzznope', period => 'this month' }), qr/No expenses this month/ ],
	[ 'Compare spending at a vendor I never used, this month with last.', qa({ mode => 'compare', vendor => 'zzznope', period => 'this month' }), qr/unchanged \(\$0\.00 difference\)/ ],
	[ 'Show my statement for a banana period.', qa({ mode => 'statement', period => 'banana' }), qr/Statement this month/ ],
	[ 'What is my BANK balance, shouted?', qa({ mode => 'balance', account => 'BANK' }), qr/bank \$5350\.00/ ],
	[ 'What payments did I make to the market this month?', qa({ mode => 'payments', vendor => 'market', period => 'this month' }), qr/No transactions this month/ ],
);

is(scalar @reads, 184, 'the hundred and eighty-four read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_accounting_answer($args);
	my $refused = ($args->{'mode'} // '') eq 'teleport';
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ 20 commands
my @commands;
sub command_ok {
	my ($label, $cond) = @_;
	ok($cond, $label);
	push @commands, $label;
}

# Pay a bill plans (181-186).
{
	my $plan = help::bill_intent_plan('pay the hydro bill');
	is($plan->{'do'} // '', 'pay_bill', 'pay the hydro bill plans a payment');
	is($plan->{'params'}->{'vendor'} // '', 'hydro', 'for hydro');
	push @commands, 'pay hydro bill';
	$plan = help::bill_intent_plan('pay $100 to the corner shop from cash');
	is($plan->{'do'} // '', 'pay_bill', 'pay $100 to the corner shop plans a payment');
	is($plan->{'params'}->{'vendor'} // '', 'corner shop', 'vendor cleaned of amount and to');
	is($plan->{'params'}->{'amount'} // '', '100.00', 'with the amount');
	is($plan->{'params'}->{'account'} // '', 'cash', 'from the named account');
	push @commands, 'pay $100 to corner shop from cash';
	$plan = help::bill_intent_plan('pay the city bill from bank');
	is($plan->{'params'}->{'account'} // '', 'bank', 'pay bill from bank names the account');
	push @commands, 'pay city bill from bank';
	$plan = help::bill_intent_plan('pay the bill');
	ok(!$plan, 'pay with no vendor declines');
	push @commands, 'pay decline no vendor';
	$plan = help::bill_intent_plan('pay');
	ok(!$plan, 'bare pay declines');
	push @commands, 'pay decline bare';
}

# Add-a-bill plans (187-192).
{
	my $plan = help::bill_intent_plan('add a bill from hydro for $120');
	is($plan->{'do'} // '', 'record_payable', 'add a bill from hydro plans a payable');
	is($plan->{'params'}->{'vendor'} // '', 'hydro', 'for hydro');
	is($plan->{'params'}->{'total'} // '', '120.00', 'for $120');
	is($plan->{'params'}->{'app'} // '', 'hydro', 'filed under hydro');
	push @commands, 'add a bill from hydro for $120';
	$plan = help::bill_intent_plan('i owe the city $40');
	is($plan->{'params'}->{'vendor'} // '', 'city', 'i owe names the city');
	is($plan->{'params'}->{'total'} // '', '40.00', 'for $40');
	push @commands, 'i owe the city $40';
	$plan = help::bill_intent_plan('record a bill from market for $55 every month');
	is($plan->{'params'}->{'repeat'} // '', 'every month', 'a repeating bill carries its repeat');
	push @commands, 'add repeat';
	$plan = help::bill_intent_plan('add a bill from hydro');
	ok(!$plan, 'add a bill with no amount declines');
	push @commands, 'add decline no amount';
	$plan = help::bill_intent_plan('what is my hydro bill');
	ok(!$plan, 'a bill read is not a write plan');
	push @commands, 'add decline read';
}

# The ledger plan still owns plain spends (193-196).
{
	my $plan = help::ledger_intent_plan('record a $12 expense at the hardware store from cash', { accounts => ['cash', 'bank'] });
	is($plan->{'do'} // '', 'record_spend', 'record a spend still plans record_spend');
	is($plan->{'params'}->{'account'} // '', 'cash', 'from the named cash account');
	is($plan->{'params'}->{'total'} // '', '-12.00', 'as a signed expense');
	push @commands, 'record a $12 expense at the hardware store from cash';
	$plan = help::ledger_intent_plan('i sold a tablet for $275 cash, no tax', { accounts => ['cash', 'bank'] });
	is($plan->{'do'} // '', 'record_spend', 'a sale still plans record_spend');
	is($plan->{'params'}->{'movement'} // '', 'income', 'as income');
	is($plan->{'params'}->{'total'} // '', '275.00', 'for $275');
	push @commands, 'i sold a tablet for $275 cash, no tax';
	$plan = help::ledger_intent_plan('how much did I spend this week', { accounts => ['cash', 'bank'] });
	ok(!$plan, 'a spend read is not a ledger plan');
	push @commands, 'ledger decline read';
}

# The watch: pay and add-bill stage through the executor, never run blind.
{
	my $captured;
	local *subs::controller_builder = sub { return {} };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can pay that bill. Confirm it and I will.' };
	};
	my $r = &subs::voice_daily_answer('pay $100 to corner shop', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'}, 'watch pay stages a bill payment');
	is(($captured->{'params'} || {})->{'vendor'} // '', 'corner shop', 'watch pay cleans the vendor of its amount and to');
	is(($captured->{'params'} || {})->{'amount'} // '', '100', 'watch pay carries the amount');
	push @commands, 'watch pay $100 to corner shop';
}
{
	my $captured;
	local *subs::controller_builder = sub { return {} };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can record that bill. Confirm it and I will.' };
	};
	my $r = &subs::voice_daily_answer('add a bill from hydro for $120', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'add_bill', 'watch add-bill stages a payable');
	is(($captured->{'params'} || {})->{'vendor'} // '', 'hydro', 'watch add-bill names hydro');
	like($r->{'speech'} // '', qr/\$120\.00 from hydro.*I can record/s, 'watch add-bill echoes vendor and amount before the confirm');
	push @commands, 'watch add a bill from hydro for $120';
	my $r2 = &subs::voice_daily_answer('i owe the city $40', { chip_id => 'watch-test' });
	ok($r2 && $r2->{'handled'}, 'watch i-owe stages a payable');
	is(($captured->{'params'} || {})->{'vendor'} // '', 'city', 'watch i-owe names the city');
	push @commands, 'watch i owe the city $40';
}

is(scalar @commands, 16, 'the sixteen commands are all here');
is(scalar(@reads) + scalar(@commands), 200, 'two hundred statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'accounting_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds accounting_query');
like($tool->{'desc'} // '', qr/ledger the Accounting panel shows/, 'its words name the ledger');
ok($tool && ($tool->{'args'} // {})->{'group'}, 'it takes a grouping');
my ($fallback) = grep { ($_->{'name'} // '') eq 'accounting_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('accounting_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/accounting_query'}, 'action_37730', 'the accounting route names its action');
ok(defined &main::Manager::action_37730, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/accounting_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'accounting_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/accounting_query => \{ path => '\/manager\/help\/accounting_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?accounting_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/accounting_query');
$c->req->url->query({ mode => 'balance', account => 'cash', timestamp => $now });
&main::Manager::action_37730($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/cash \$2625\.00/, 'with the ledger figure');

$c = $controller->('/manager/help/accounting_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37730($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
