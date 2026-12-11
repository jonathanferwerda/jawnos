# tests-for: perl/gb/03_engines_and_tools.pl perl/gb/09_voice_actions_house.pl lib/JawnOS/Routes/manager_clock.pm lib/JawnOS/Routes/manager_misc6.pm lib/JawnOS/Routes/manager_transaction2.pm lib/JawnOS/Routes/manager_budget.pm lib/JawnOS/Routes/manager_budget2.pm lib/JawnOS/Routes/manager_crypto.pm lib/JawnOS/Routes/manager_misc.pm lib/JawnOS/Routes/manager_misc5.pm lib/JawnOS/Routes/manager_store.pm lib/JawnOS/Controller/manager_store.pm lib/JawnOS/Domain/Warehouse.pm lib/JawnOS/Routes/manager_weather.pm lib/JawnOS/Controller/manager_weather.pm lib/JawnOS/Domain/Weather.pm lib/JawnOS/Routes/manager_health_app.pm lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Routes/manager_box_office.pm lib/JawnOS/Controller/manager_box_office.pm perl/help/topics_business.pl
# covers:    The house-side actions voice was missing: the clock's alarm and
#           timer, the tasks list/add/tick, a recorded spend and an account
#           balance, a bill and the runway, the warehouse shelf and an app's
#           inventory, the Weather app's current card, the Self app's record
#           search, and the box office's door queue and approve/decline. Every
#           entry names a route the server dispatches, a kind and method that
#           agree, an app-scoped help topic, a speech sub and a parameter map
#           whose required fields are declared. The money reads also answer the
#           biggest expense of a period, the balance sheet's net worth, and a
#           coin's rate and the wallets' holdings.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
my $base = scalar @gb::app_actions;
require './perl/gb/09_voice_actions_house.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';

my %mine_key = map { $_ => 1 } qw(clock/alarm clock/timer tasks/list tasks/add tasks/tick budget/record_spend budget/account_balance budget/balance_sheet budget/record_payable budget/runway budget/spend_summary budget/payments budget/bills_due budget/biggest_expense crypto/rate crypto/holdings store/sell store/sale warehouse/on_hand warehouse/moves warehouse/stock_in warehouse/low inventory/usage weather/now health/search box_office/requests box_office/approve box_office/decline);
my @mine = grep { $mine_key{ ($_->{'app'} // '') . '/' . ($_->{'do'} // '') } } @gb::app_actions;
ok(scalar @mine, 'the house actions file declares entries');

# ------------------------------------------------------------ every entry
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
my %topic_app = map { (help::get($_->{'id'})->{'app'} // '') => 1 } help::catalogue();
my %seen;
foreach my $a ( @mine ) {
	my $label = $a->{'app'} . ' ' . $a->{'do'};
	ok(!$seen{$label}++, $label . ' is declared once');
	ok(defined $a->{'desc'} && length $a->{'desc'}, $label . ' has a description');
	my $key = lc($a->{'method'} // '') . ' ' . ($a->{'route'} // '');
	ok($route{$key}, $label . ' names a real route');
	like($a->{'kind'} // '', qr/^(?:read|write)$/, $label . ' has a known kind');
	is(lc($a->{'method'} // ''), ($a->{'kind'} // '') eq 'read' ? 'get' : 'post',
		$label . ' uses the method its kind requires');
	ok($topic_app{ $a->{'app'} }, $label . ' names an app with a help topic');
	ok(ref $a->{'speech'} eq 'CODE', $label . ' can speak its result');
	like($a->{'confirm'} // '', qr/\S/, $label . ' carries a confirmation')
		if ($a->{'kind'} // '') eq 'write';
	is(ref $a->{'params'}, 'HASH', $label . ' declares a parameter map');
	foreach my $p ( sort keys %{ $a->{'params'} || {} } ) {
		like($p, qr/^[a-z][a-z0-9_]*$/, $label . ' parameter name is a plain key');
	}
	foreach my $r ( sort keys %{ $a->{'required'} || {} } ) {
		ok($a->{'params'}->{$r}, $label . ' declares required parameter ' . $r);
	}
	my $said = eval { $a->{'speech'}->({}, {}) };
	ok(defined $said && length $said, $label . ' speaks a sentence from an empty answer');
}

# ------------------------------------------------------------ the families
my %by;
$by{ $_->{'app'} . '/' . $_->{'do'} } = $_ for @mine;

sub entry_is {
	my ($key, $kind, $method, $path, $name) = @_;
	my $a = $by{$key};
	ok($a, $name . ' is declared') or return;
	is($a->{'kind'}, $kind, $name . ' is a ' . $kind);
	is(lc($a->{'method'}), $method, $name . ' uses ' . uc($method));
	is($a->{'route'}, $path, $name . ' names ' . $path);
	is(ref $a->{'params'}, 'HASH', $name . ' declares parameters');
	return $a;
}

# Clock: the read lives in 03; these are the alarm edit and a timer.
my $alarm = entry_is('clock/alarm', 'write', 'post', '/manager/clock/alarm', 'clock alarm');
for my $p ( qw(action uuid hour minute days label enabled) ) {
	ok($alarm->{'params'}->{$p}, 'clock alarm declares ' . $p);
}
ok($alarm->{'required'}->{'action'}, 'clock alarm requires the action');
my $timer = entry_is('clock/timer', 'write', 'post', '/manager/clock/timer', 'clock timer');
for my $p ( qw(action hours minutes seconds label uuid) ) {
	ok($timer->{'params'}->{$p}, 'clock timer declares ' . $p);
}

# Weather: the current card, read for this device or another machine.
my $weather = entry_is('weather/now', 'read', 'get', '/manager/weather/data', 'weather now');
ok($weather->{'params'}->{'device'}, 'weather now can name the device or place');
like($weather->{'speech'}->({
	current => { temperature => 12, condition => 'Cloudy', high => 15, low => 7 },
	source => 'This device',
}), qr/12 degrees.*cloudy.*high is 15 degrees.*low is 7 degrees/,
	'weather now speaks the current card');
like($weather->{'speech'}->({ error => 'No recent GPS fix for this device.' }),
	qr/No recent GPS fix/, 'weather now speaks the route error');

# Health (Self): the record search, with the private grant.
my $health = entry_is('health/search', 'read', 'get', '/manager/wellness/search', 'health search');
ok($health->{'required'}->{'q'}, 'health search requires the words');
like($health->{'speech'}->({ ok => 1, results => [ { title => 'Blood pressure' }, { notes => 'Walked the trail' } ] }),
	qr/2 matching records.*Blood pressure.*Walked the trail/, 'health search speaks the matches');
like($health->{'speech'}->({ ok => 0, error => 'locked' }),
	qr/records are locked/, 'health search says when the grant is closed');

# Box office: the door queue and the desk's two decisions.
my $queue = entry_is('box_office/requests', 'read', 'get', '/manager/box_office/requests', 'box office requests');
like($queue->{'speech'}->({ requests => [ { name => 'Alice' }, { name => 'Bob' } ] }),
	qr/2 people are waiting at the door.*Alice.*Bob/, 'box office requests speaks the queue');
like($queue->{'speech'}->({ requests => [] }),
	qr/No one is waiting at the door/, 'box office requests says the door is clear');
like($queue->{'speech'}->({ error => 'denied' }), qr/Denied/, 'box office requests speaks a refusal');
my $approve = entry_is('box_office/approve', 'write', 'post', '/manager/box_office/approve', 'box office approve');
ok($approve->{'required'}->{'ticket'}, 'box office approve requires the request');
like($approve->{'speech'}->({ ticket => 'abc', url => '/box_office/abc' }),
	qr/ticket is ready/, 'box office approve speaks the ticket');
like($approve->{'speech'}->({ error => 'denied' }), qr/Denied/, 'box office approve speaks a refusal');
my $decline = entry_is('box_office/decline', 'write', 'post', '/manager/box_office/decline', 'box office decline');
ok($decline->{'required'}->{'ticket'}, 'box office decline requires the request');
like($decline->{'speech'}->({ declined => 'abc' }),
	qr/request was declined/, 'box office decline speaks the decision');

# Budget: the balance sheet's net worth.
my $sheet = entry_is('budget/balance_sheet', 'read', 'get', '/manager/budget', 'budget balance_sheet');
ok($sheet->{'required'}->{'display'}, 'budget balance_sheet requires the display');
like($sheet->{'speech'}->({ reports => { equity => 1234.5, assets_total => 2000, liabilities_total => 765.5 } }),
	qr/Your net worth is \$1234\.50: assets of \$2000\.00 and liabilities of \$765\.50/,
	'budget balance_sheet speaks the equity');
like($sheet->{'speech'}->({ reports => {} }), qr/could not read the balance sheet/,
	'budget balance_sheet says when it cannot read it');

# Tasks: one list, one add, one tick, all on the same two-verb route.
my $tlist = entry_is('tasks/list', 'read', 'get', '/manager/tasks', 'tasks list');
is_deeply([ sort keys %{ $tlist->{'params'} } ], [ 'app', 'timestamp' ], 'tasks list reads an app');
ok($tlist->{'required'}->{'app'}, 'tasks list requires the app');
my $tadd = entry_is('tasks/add', 'write', 'post', '/manager/tasks', 'tasks add');
for my $p ( qw(app uuid name value) ) {
	ok($tadd->{'params'}->{$p}, 'tasks add declares ' . $p);
	ok($tadd->{'required'}->{$p}, 'tasks add requires ' . $p);
}
my $ttick = entry_is('tasks/tick', 'write', 'post', '/manager/tasks', 'tasks tick');
for my $p ( qw(app uuid name value) ) {
	ok($ttick->{'params'}->{$p}, 'tasks tick declares ' . $p);
}
for my $p ( qw(app uuid name value) ) {
	ok($ttick->{'required'}->{$p}, 'tasks tick requires ' . $p);
}

# Money: the spend is a transaction; the balance is the budget's account view.
my $spend = entry_is('budget/record_spend', 'write', 'post', '/manager/transaction/record', 'money record_spend');
for my $p ( qw(app account movement total vendor) ) {
	ok($spend->{'params'}->{$p}, 'money record_spend declares ' . $p);
}
for my $p ( qw(app account movement total) ) {
	ok($spend->{'required'}->{$p}, 'money record_spend requires ' . $p);
}
my $balance = entry_is('budget/account_balance', 'read', 'get', '/manager/budget', 'money account_balance');
is_deeply([ sort keys %{ $balance->{'params'} } ], [ 'accounts', 'display', 'timestamp' ], 'money account_balance reads the account view');
ok($balance->{'required'}->{'display'}, 'money account_balance requires the display');
ok($balance->{'required'}->{'accounts'}, 'money account_balance requires the accounts');
like($balance->{'speech'}->({ reports => { activity => [ { app => 'libro_chequing', closing => 0 } ] } }),
	qr/Libro Chequing at 0\.00/, 'money account_balance names the account in display form');

# Budget: a payable write and the runway read.
my $payable = entry_is('budget/record_payable', 'write', 'post', '/manager/budget/payable/add', 'budget record_payable');
for my $p ( qw(vendor total app item tax date repeat) ) {
	ok($payable->{'params'}->{$p}, 'budget record_payable declares ' . $p);
}
ok($payable->{'required'}->{'vendor'}, 'budget record_payable requires the vendor');
ok($payable->{'required'}->{'total'}, 'budget record_payable requires the total');
my $runway = entry_is('budget/runway', 'read', 'get', '/manager/budget', 'budget runway');
ok($runway->{'params'}->{'display'}, 'budget runway declares the display');
ok($runway->{'required'}->{'display'}, 'budget runway requires the display');

# The two read answers the money voice was missing: a spend total for a period
# (optionally one vendor or one app) and the open bills.
my $spendsum = entry_is('budget/spend_summary', 'read', 'get', '/manager/budget/spend_summary', 'budget spend_summary');
for my $p ( qw(period vendor app timestamp) ) {
	ok($spendsum->{'params'}->{$p}, 'budget spend_summary declares ' . $p);
}
like($spendsum->{'speech'}->({ ok => 1, period => 'month', total => 88.5, app => 'groceries' }),
	qr/You spent 88\.50 on groceries this month\./, 'budget spend_summary speaks the app total');
my $payments = entry_is('budget/payments', 'read', 'get', '/manager/budget/payments', 'budget payments');
for my $p ( qw(period vendor timestamp) ) {
	ok($payments->{'params'}->{$p}, 'budget payments declares ' . $p);
}
like($payments->{'speech'}->({ ok => 1, period => 'month', total => 120, count => 2, vendor => 'hydro' }),
	qr/You paid 120\.00 to hydro this month\./, 'budget payments speaks the total');
like($payments->{'speech'}->({ ok => 1, period => 'month', total => 0, count => 0, vendor => 'hydro' }),
	qr/You have not paid hydro this month\./, 'budget payments says when nothing was paid');
my $bills = entry_is('budget/bills_due', 'read', 'get', '/manager/budget/bills_due', 'budget bills_due');
ok($bills->{'params'}->{'timestamp'}, 'budget bills_due declares the timestamp');
my $biggest = entry_is('budget/biggest_expense', 'read', 'get', '/manager/budget/biggest_expense', 'budget biggest_expense');
for my $p ( qw(period timestamp) ) {
	ok($biggest->{'params'}->{$p}, 'budget biggest_expense declares ' . $p);
}

# Crypto: one coin's rate and the wallets' holdings, both app-scoped to crypto.
my $crate = entry_is('crypto/rate', 'read', 'get', '/manager/crypto/rate', 'crypto rate');
for my $p ( qw(coin base) ) {
	ok($crate->{'params'}->{$p}, 'crypto rate declares ' . $p);
}
ok($crate->{'required'}->{'coin'}, 'crypto rate requires the coin');
my $chold = entry_is('crypto/holdings', 'read', 'get', '/manager/crypto/holdings', 'crypto holdings');
is_deeply([ sort keys %{ $chold->{'params'} } ], [], 'crypto holdings takes no parameter');
ok(help::get('crypto'), 'crypto rate and holdings name the crypto help topic');

# Store: ring an item onto the open order, then complete the sale.
my $sell = entry_is('store/sell', 'write', 'post', '/manager/store/register/item', 'store sell');
for my $p ( qw(id order item name price quantity tax_codes) ) {
	ok($sell->{'params'}->{$p}, 'store sell declares ' . $p);
}
ok($sell->{'required'}->{'name'}, 'store sell requires the item to ring up');
my $sale = entry_is('store/sale', 'write', 'post', '/manager/store/register/sale', 'store sale');
for my $p ( qw(id order payment received tax_exempt tax_exemption) ) {
	ok($sale->{'params'}->{$p}, 'store sale declares ' . $p);
}
my $store_help = help::get('store') || {};
like(join(' ', @{ $store_help->{'body'} || [] }), qr/ring an item onto the open order/,
	'the store help names the spoken sale write');

# Warehouse: on hand and stock in.
my $onhand = entry_is('warehouse/on_hand', 'read', 'get', '/manager/warehouse/on_hand', 'warehouse on_hand');
ok($onhand->{'params'}->{'item'}, 'warehouse on_hand declares the item');
ok($onhand->{'required'}->{'item'}, 'warehouse on_hand requires the item');
my $stockin = entry_is('warehouse/stock_in', 'write', 'post', '/manager/warehouse/stock_in', 'warehouse stock_in');
for my $p ( qw(item place quantity reason) ) {
	ok($stockin->{'params'}->{$p}, 'warehouse stock_in declares ' . $p);
}
for my $p ( qw(item place quantity) ) {
	ok($stockin->{'required'}->{$p}, 'warehouse stock_in requires ' . $p);
}
my $low = entry_is('warehouse/low', 'read', 'get', '/manager/warehouse/low', 'warehouse low');
is_deeply([ sort keys %{ $low->{'params'} } ], [], 'warehouse low takes no parameter');
my $moves = entry_is('warehouse/moves', 'read', 'get', '/manager/warehouse/moves', 'warehouse moves');
for my $p ( qw(item limit) ) {
	ok($moves->{'params'}->{$p}, 'warehouse moves declares ' . $p);
}
ok($moves->{'required'}->{'item'}, 'warehouse moves requires the item');
my $warehouse_help = help::get('warehouse') || {};
like(join(' ', @{ $warehouse_help->{'body'} || [] }), qr/Low stock days/,
	'the warehouse help states the Low stock days rule the sweep uses');
like(join(' ', @{ $warehouse_help->{'body'} || [] }), qr/newest moves from the journal/,
	'the warehouse help names the spoken moves answer');

# Inventory: the app's details route.
my $usage = entry_is('inventory/usage', 'read', 'get', '/manager/inventory/details', 'inventory usage');
ok($usage->{'params'}->{'app'}, 'inventory usage declares the app');
ok($usage->{'required'}->{'app'}, 'inventory usage requires the app');

# ------------------------------------------------------------ speech shapes
like($alarm->{'speech'}->({ error => 'full' }, { action => 'add' }),
	qr/ten alarms/, 'an alarm refusal names the limit');
is($alarm->{'speech'}->({ ok => 1 }, { action => 'add' }), 'The alarm is set.',
	'an alarm add speaks success');
like($alarm->{'speech'}->({ ok => 1 }, { action => 'delete' }), qr/removed that alarm/,
	'an alarm delete speaks removal');

like($timer->{'speech'}->({ error => 'time' }, { action => 'start' }),
	qr/timer length is not valid/, 'a bad timer length says so');
like($timer->{'speech'}->({ ok => 1 }, { action => 'start' }), qr/timer is running/,
	'a started timer says it is running');
like($timer->{'speech'}->({ ok => 1 }, { action => 'stop' }), qr/timer is stopped/,
	'a stopped timer says so');

like($tlist->{'speech'}->({ tasks => [
	{ uuid => 'a', completed => 'off' },
	{ uuid => 'b', completed => 'on' },
	{ uuid => 'new' },
] }, { app => 'water' }), qr/2 tasks for water, 1 open, 1 done/,
	'tasks list counts the real rows and skips the new-task blank');
like($tlist->{'speech'}->({ tasks => [ { uuid => 'new' } ] }, { app => 'water' }),
	qr/no tasks for water/, 'an empty checklist says so');

like($tadd->{'speech'}->({}, { value => 'milk' }), qr/added "milk" to the list/,
	'tasks add names the task');
like($ttick->{'speech'}->({}, { value => 'on' }), qr/ticked that task off/,
	'a tick speaks the tick');
like($ttick->{'speech'}->({}, { value => 'off' }), qr/opened that task again/,
	'an untick speaks the reopen');

like($spend->{'speech'}->({ uuid => 'x' }, { vendor => 'the store', total => '12' }),
	qr/recorded the transaction for the store/, 'a transaction names the vendor');
like($spend->{'speech'}->({ error => 'no account' }, {}), qr/could not record the transaction.*no account/,
	'a refused transaction reports the error');

like($balance->{'speech'}->({ reports => { activity => [
	{ app => 'cash', closing => 120.5 },
	{ app => 'bank', closing => 300 },
] } }, {}), qr/Cash at 120\.50, Bank at 300\.00/,
	'the balance names each account and its closing figure');
like($balance->{'speech'}->({ reports => { activity => [] } }, {}), qr/could not read the balance/,
	'an empty account view says it could not read');

like($payable->{'speech'}->({ ok => 1, uuid => 'x' }, { vendor => 'hydro' }),
	qr/recorded the bill for hydro/, 'a bill names the vendor');
like($payable->{'speech'}->({ ok => 1, scheduled => 1 }, {}), qr/repeating bill/,
	'a repeating bill says it was scheduled');

like($runway->{'speech'}->({ runway => { held => 500, available => 300 } }, {}),
	qr/300\.00 available of 500\.00 held/, 'the runway leads with the available money');

is($spendsum->{'speech'}->({ period => 'month', total => 123.45, count => 2 }, {}),
	'You spent 123.45 this month.', 'the spend summary speaks the total and the period');
is($spendsum->{'speech'}->({ period => 'week', total => 12, vendor => 'wal-mart' }, {}),
	'You spent 12.00 at wal-mart this week.', 'a spend summary names the vendor when given');
is($bills->{'speech'}->({ count => 0, total => 0, rows => [] }, {}),
	'Nothing is due.', 'an empty bill set is an honest answer, not an error');
like($bills->{'speech'}->({ count => 1, total => 42.5, rows => [ { vendor => 'wal-mart', age => 12 } ] }, {}),
	qr/One bill is due now, totalling 42\.50 for wal-mart\. The oldest is 12 days old\./,
	'the bills due speaks the count, total, vendor and age');
is($biggest->{'speech'}->({ period => 'month', amount => 123.45, vendor => 'wal-mart' }, {}),
	'Your biggest expense this month was 123.45 at wal-mart.',
	'the biggest expense names the amount, vendor and period');
is($biggest->{'speech'}->({ period => 'year', amount => 0, has => 0 }, {}),
	'You had no expenses the last year.', 'an empty rolling year says there was no expense');
is($crate->{'speech'}->({ coin => 'BTC', base => 'CAD', rate => 60000, snapshot => 1 }, {}),
	'BTC is 60000.00 CAD.', 'a coin rate speaks the coin, figure and currency');
is($crate->{'speech'}->({ coin => 'BTC', base => 'CAD', snapshot => 0 }, {}),
	'I do not have coin rates yet. Refresh them in Configure.',
	'an empty snapshot is an honest answer, not a zero');
like($crate->{'speech'}->({ coin => 'ETH', base => 'CAD', rate => undef, snapshot => 1 }, {}),
	qr/do not have a rate for ETH/, 'a coin with no rate is named');
is($chold->{'speech'}->({ count => 0, wallets => [] }, {}),
	'You have no crypto wallets.', 'an empty wallet list is an honest answer');
like($chold->{'speech'}->({ base => 'CAD', count => 1, wallets => [
	{ asset => 'BTC', native_display => '0.5 BTC', rate => 60000, value => 30000 },
] }, {}), qr/Your BTC wallet holds 0\.5 BTC, valued at 30000\.00 CAD/,
	'the holdings speak the asset, the native amount and the value');
like($chold->{'speech'}->({ base => 'CAD', count => 1, wallets => [
	{ asset => 'BTC', native_display => '0.5 BTC', rate => undef, value => 250 },
] }, {}), qr/no rate for it yet/,
	'a wallet valued without a snapshot is not given a market figure');

like($sell->{'speech'}->({ ok => 1, order => { totals => { total => 4.5 } } }, { name => 'coffee', price => '4.50', id => 'o1' }),
	qr/^I rang up Coffee on the open order, which now totals 4\.50\.$/, 'a sale names the item and the order total');
like($sell->{'speech'}->({}, {}), qr/rang up the item on the open order/,
	'an empty sell answer still speaks');
like($sale->{'speech'}->({ sale => { total => 9, items => [ {}, {} ] } }, {}),
	qr/^I completed the sale of 2 items for 9\.00\.$/, 'the completed sale names the count and total');
like($sale->{'speech'}->({}, {}), qr/completed the sale\./,
	'an empty sale answer still speaks');

like($onhand->{'speech'}->({ item => 'milk', on_hand => { each => 12 } }, { item => 'milk' }),
	qr/Milk: 12 each on hand/, 'on hand names the item and its units');
like($onhand->{'speech'}->({ item => 'milk', on_hand => {} }, { item => 'milk' }),
	qr/no milk on hand/, 'an empty shelf says none is on hand');

is($low->{'speech'}->({ count => 0, items => [] }, {}), 'Nothing is running low.',
	'an empty sweep is an honest answer, not an error');
like($low->{'speech'}->({ count => 1, items => [ { item => 'email_test' } ] }, {}),
	qr/One item is running low: email_test\./, 'a single low item is named');
like($low->{'speech'}->({ count => 4, items => [ map { { item => $_ } } qw(email_test email_tester testing testings) ] }, {}),
	qr/4 items are running low: email_test, email_tester, testing, and 1 more/,
	'a long sweep names three and counts the rest');
is($low->{'speech'}->({}, {}), 'I could not read the shelves.',
	'a missing answer says it could not read');

is($moves->{'speech'}->({}, {}), 'There are no moves for that item.',
	'a missing move history is an honest answer');
like($moves->{'speech'}->({ item => 'email_test', count => 2, moves => [
	{ quantity => -1, unit => 'each', when => 'Tue Dec 01 2026, 09:00am' },
	{ quantity => 12, unit => 'each', when => 'Sun Nov 30 2026, 05:00pm' },
] }, { item => 'email_test' }),
	qr/^Email Test: -1 each on Tue Dec 01 2026, 09:00am; \+12 each on Sun Nov 30 2026, 05:00pm\.$/,
	'the moves answer names the item, each change and when');
like($moves->{'speech'}->({ item => 'email_test', count => 4, moves => [
	map { { quantity => 1, unit => 'each', when => 'Dec 01 2026' } } 1 .. 4,
] }, {}), qr/and 1 more/, 'a long history names three and counts the rest');

like($stockin->{'speech'}->({ ok => 1, item => 'milk', quantity => 12, unit => 'each' }, {}),
	qr/added 12 each of milk to the shelf/, 'stock in names the amount and item');
like($stockin->{'speech'}->({ ok => 0, error => 'quantity' }, {}),
	qr/quantity above zero/, 'a refused stock in names the missing fact');

like($usage->{'speech'}->({ app => 'water', total_occurences => 3, total_duration => 5400000 }, {}),
	qr/Water has 3 records and about 1 hour 30 minutes/, 'usage counts records and hours');
like($usage->{'speech'}->({ app => 'water', total_occurences => 0 }, {}),
	qr/no record for water/, 'an app with no records says so');

# ------------------------------------------------------------ the sweep
# One rule, its own throwaway database: a drawn shelf inside Low stock days is
# low, a well-stocked shelf is not, and a shelf with no draw has no pace to
# read. Fixture names only.
my ($fh, $dbfile) = tempfile('jawnos-stock-low-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table warehouse (item text, unit text, quantity text, kind text, type text, account text, timestamp text)');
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
my $now = ts(2026, 12, 2, 12, 0, 0);
# email_test: one left, five drawn in the window - six days of stock.
$db->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp) values (?,?,?,?,?,?,?)',
	'email_test', 'each', '6', 'stock', 'purchase', '', $now - 5 * 86400000);
$db->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp) values (?,?,?,?,?,?,?)',
	'email_test', 'each', '-5', 'stock', 'usage', '', $now - 2 * 86400000);
# email_tester: plenty left.
$db->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp) values (?,?,?,?,?,?,?)',
	'email_tester', 'each', '100', 'stock', 'purchase', '', $now - 5 * 86400000);
$db->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp) values (?,?,?,?,?,?,?)',
	'email_tester', 'each', '-5', 'stock', 'usage', '', $now - 2 * 86400000);
# testing: empty, but no draw in the window - no pace to read.
$db->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp) values (?,?,?,?,?,?,?)',
	'testing', 'each', '0', 'stock', 'purchase', '', $now - 5 * 86400000);

my $sweep = &subs::warehouse_low_stock($now);
is($sweep->{'count'}, 1, 'the sweep finds the one drawn shelf that is low');
is($sweep->{'items'}->[0]->{'item'}, 'email_test', 'it names the low item');
is($sweep->{'items'}->[0]->{'state'}, 'low', 'its reading is low, not urgent');
cmp_ok($sweep->{'items'}->[0]->{'days_left'}, '<', 7,
	'its Days left is inside the Low stock days threshold');
like($low->{'speech'}->($sweep, {}), qr/One item is running low: email_test\./,
	'the spoken answer reads the sweep');

done_testing();
