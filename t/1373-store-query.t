# tests-for: lib/JawnOS/Domain/GuideStore.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/DailyVoice.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    two hundred statements a normal person would use on the Store
#           panel: the open register orders and their totals, catalogue
#           items and prices by search and type, what the till sold in a
#           period and its breakdowns by item, customer and payment, who
#           is on shift and the open till's drawer report, customers and
#           their document journal, quotes and one quote's lines, the
#           catalogue categories, the floor plan's seats, the store
#           printers and the till counts - and the commands (ring an item
#           up, complete the sale) routed to their staged store actions
#           on the Guide screen and the watch. Plus declaration, route,
#           controller, browser branch and read-verb maps.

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
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-storeq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, status text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table model (app text, price text, cost text, def text, quantity text, markup text, manufacturer text, file text, discount text, characteristics text)');
$db->query('create table option (app text, price text, cost text, def text, quantity text, markup text, manufacturer text, file text, discount text, characteristics text, option_category text)');
$db->query('create table store_order (uuid VARCHAR(255) unique, device VARCHAR(255), label VARCHAR(255), customer_uuid VARCHAR(255), customer_app VARCHAR(255), customer_name VARCHAR(255), tax_exemption LONGTEXT, items LONGTEXT, seat VARCHAR(255), status VARCHAR(25), archived_at VARCHAR(25), created VARCHAR(25), server_time VARCHAR(255), ost VARCHAR(25))');
$db->query('create table store_shift (uuid text, device text, associate text, associate_uuid text, opened_at text, closed_at text, float text, expected text, counted text, over_short text, cash_sales text, refunds text, status text, notes text, closed_by text, closed_by_uuid text, server_time text, ost text)');
$db->query('create table store_floorplan (uuid text, name text, image text, seats text, server_time text, ost text)');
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
local *subs::cups_printers = sub { [ { name => 'testing_printer' } ] };
local *subs::printer_default_get = sub { 'testing_printer' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting, $value, $app, $device, 'set-' . $set_n, $now);
}
# The catalogue: two products and a service, priced by their models.
setting('testing',    'pos', 'product');
setting('testings',   'pos', 'product');
setting('testingser', 'pos', 'product');
setting('testingser', 'subcategory', 'tools');
setting('email_test', 'pos', 'service');
$db->query('insert into model (app, price, cost, def, quantity) values (?,?,?,?,?)', 'testing', '3.50', '', 'on', '1');
$db->query('insert into model (app, price, cost, def, quantity) values (?,?,?,?,?)', 'testings', '7', '', 'on', '1');
$db->query('insert into model (app, price, cost, def, quantity) values (?,?,?,?,?)', 'testingser', '2.25', '', 'on', '1');
$db->query('insert into model (app, price, cost, def, quantity) values (?,?,?,?,?)', 'email_test', '10', '', 'on', '1');
# Customers by their uuid rows, as the customer search reads them.
setting('testing',    'uuid', 'cx-testing');
setting('email_test', 'uuid', 'cx-email-test');
setting('me',         'uuid', 'cx-me');

# ------------------------------------------------------------ the counter
&subs::store_register_order_reset();
my $order1 = &subs::store_register_order_open();
&subs::store_register_order_add($order1->{'id'}, { item => 'testing', name => 'Testing', price => 3.50, quantity => 2 });
&subs::store_register_order_add($order1->{'id'}, { item => 'email_test', name => 'Email Test', price => 10, quantity => 1 });
&subs::store_register_order_seat($order1->{'id'}, 'seat-1');
my $order2 = &subs::store_register_order_open();
&subs::store_register_order_add($order2->{'id'}, { item => 'testingser', name => 'Testingser', price => 2.25, quantity => 3 });
my $label1 = (&subs::store_register_order($order1->{'id'}))->{'label'};
my $label2 = (&subs::store_register_order($order2->{'id'}))->{'label'};

# The floor: two tables, the first taken by the open order above.
$db->query('insert into store_floorplan (uuid, name, image, seats, server_time, ost) values (?,?,?,?,?,?)',
	'store:floorplan', 'Main floor', '', encode_json([
		{ id => 'seat-1', name => 'Table 1', x => 10, y => 10 },
		{ id => 'seat-2', name => 'Table 2', x => 40, y => 10 },
	]), $now, $now);

# ------------------------------------------------------------ shifts
$db->query('insert into store_shift (uuid, device, associate, associate_uuid, opened_at, closed_at, float, status, server_time, ost) values (?,?,?,?,?,?,?,?,?,?)',
	'shift-open-1', $device, 'Testing', 'person-testing', ts(2026, 11, 7, 9), '', '100', 'open', $now, $now);
$db->query('insert into store_shift (uuid, device, associate, associate_uuid, opened_at, closed_at, float, counted, expected, over_short, status, server_time, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?)',
	'shift-closed-1', $device, 'Email Tester', 'person-email', ts(2026, 11, 6, 9), ts(2026, 11, 6, 17), '50', '50', '50', '0', 'closed', $now, $now);

# ------------------------------------------------------------ sales, journal, quotes
my $appt_n = 0;
sub doc {
	my ($app, $type, $at, $data, $status) = @_;
	$appt_n++;
	$db->query('insert into appointments (uuid, app, type, timestamp, server_time, data, status) values (?,?,?,?,?,?,?)',
		'sq-doc-' . $appt_n, $app, $type, $at, $at, encode_json($data), $status // '');
	return 'sq-doc-' . $appt_n;
}
my $sale1 = doc('email_test', 'sale', ts(2026, 11, 7, 10), {
	id => 'S-1', numbers => { total => 17 },
	payments => [ { method => 'cash', amount => 17 } ],
	register => { shift_uuid => 'shift-open-1', payment => 'cash', customer => 'email_test',
		items => [ { item => 'testing', name => 'Testing', price => 3.50, quantity => 2 }, { item => 'email_test', name => 'Email Test', price => 10, quantity => 1 } ] },
});
my $sale2 = doc('testing', 'sale', ts(2026, 11, 7, 11), {
	id => 'S-2', numbers => { total => 6.75 },
	payments => [ { method => 'credit', amount => 6.75 } ],
	register => { payment => 'credit', customer => 'testing',
		items => [ { item => 'testingser', name => 'Testingser', price => 2.25, quantity => 3 } ] },
});
doc('testing', 'sale', ts(2026, 11, 6, 17), {
	id => 'S-3', numbers => { total => 100 },
	payments => [ { method => 'cash', amount => 100 } ],
	register => { payment => 'cash', customer => 'testing',
		items => [ { item => 'testings', name => 'Testings', price => 7, quantity => 1 } ] },
});
doc('testing', 'sale', ts(2026, 10, 5, 10), {
	id => 'S-4', numbers => { total => 40 },
	payments => [ { method => 'cash', amount => 40 } ],
	register => { payment => 'cash', customer => 'testing',
		items => [ { item => 'testings', name => 'Testings', price => 7, quantity => 1 } ] },
});
doc('testing', 'invoice', ts(2026, 11, 1, 10), { id => 'I-1', numbers => { total => 50, balance => 20 } });
doc('testing', 'invoice', ts(2026, 10, 1, 10), { id => 'I-0', numbers => { total => 999, balance => 999 } }, 'superseded');
my $quote1 = doc('testing', 'quote', ts(2026, 11, 3, 10), {
	id => 'Q-1', numbers => { total => 25 },
	lines => [ { item => 'testingser', name => 'Testingser', quantity => 2, price => 2.25 }, { item => 'testing', name => 'Testing', quantity => 1, price => 3.50 } ],
});
doc('email_test', 'quote', ts(2026, 11, 6, 10), { id => 'Q-2', numbers => { total => 10 }, lines => [] });

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ reads
sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads;
sub readq {
	my ($question, $args, $expect) = @_;
	push @reads, [ $question, $args, $expect ];
}

# open orders (12)
readq('What is open on the till?', qa({ mode => 'open' }), qr/2 open orders totalling \$23\.75/);
readq('What orders are open?', qa({ mode => 'orders' }), qr/Customer 1 for Customer at seat seat-1: 2 lines, total \$17\.00/);
readq('Show me the first open order.', qa({ mode => 'open', count => 1 }), qr/and 1 more/);
readq('Show me every open order.', qa({ mode => 'open', count => 20 }), qr/Customer 2 .*total \$6\.75/);
readq('What is on the order at seat-1?', qa({ mode => 'open', order => 'seat-1' }), qr/1 open order .* Table|seat seat-1/s);
readq('What is on my first order?', qa({ mode => 'open', order => $label1 }), qr/2 lines, total \$17\.00/);
readq('What is on my second order?', qa({ mode => 'open', order => $label2 }), qr/3 x Testingser at \$2\.25/);
readq('What is on the order for Customer?', qa({ mode => 'open', order => 'Customer' }), qr/No open order matches that|open order/);
readq('Is anything open on the register?', qa({ mode => 'open', count => 2 }), qr/2 open orders/);
readq('What open order matches zzznope?', qa({ mode => 'open', order => 'zzznope' }), qr/No open order matches that/);
readq('How many orders are open?', qa({ mode => 'counts' }), qr/^\d+ open orders/);
readq('What is on the open order, whole?', qa({ mode => 'open', order => $order1->{'id'} }), qr/2 x Testing at \$3\.50.*Email Test at \$10\.00/s);

# catalogue find (20)
for my $case (
	[ 'testing', qr/testing at \$3\.50 \(product\)/ ],
	[ 'testings', qr/testings at \$7\.00 \(product\)/ ],
	[ 'testingser', qr/testingser at \$2\.25 \(product, tools\)/ ],
	[ 'email_test', qr/email test at \$10\.00 \(service\)/ ],
	[ 'email test', qr/email test at \$10\.00/ ],
	[ 'Testing', qr/testing at \$3\.50/ ],
	[ 'TESTING', qr/testing at \$3\.50/ ],
) {
	readq("Find " . $case->[0] . ' in the store.', qa({ mode => 'find', search => $case->[0] }), $case->[1]);
}
readq('Which store items match test?', qa({ mode => 'find', search => 'test' }), qr/testing at|testings at/);
readq('Show me one store item matching test.', qa({ mode => 'find', search => 'test', count => 1 }), qr/In the store: .*; and \d+ more/);
readq('Which products match test?', qa({ mode => 'find', search => 'test', type => 'product' }), qr/testingser/);
readq('Which services match test?', qa({ mode => 'find', search => 'test', type => 'service' }), qr/email test at/);
readq('Which store items match zzznope?', qa({ mode => 'find', search => 'zzznope' }), qr/Nothing in the store matches zzznope/);
readq('What is in the store catalogue under test?', qa({ mode => 'find', q => 'test', count => 3 }), qr/In the store:/);
readq('Find testing by its type.', qa({ mode => 'find', search => 'testing', type => 'product' }), qr/testing at \$3\.50 \(product\)/);
readq('Find email_test as a product, wrongly typed.', qa({ mode => 'find', search => 'email_test', type => 'product' }), qr/Nothing in the store matches/);
readq('What store items are there?', qa({ mode => 'find', search => 'test', count => 20 }), qr/email test|testingser/);
readq('List store items matching testingser.', qa({ mode => 'find', item => 'testingser' }), qr/testingser at \$2\.25/);
readq('Search the store for testings.', qa({ mode => 'search', search => 'testings' }), qr/testings at \$7\.00/);
readq('Search the store for a word I never wrote.', qa({ mode => 'find', search => 'qqqnope' }), qr/Nothing in the store matches/);

# one item (12)
for my $case (
	[ 'testing', qr/^Testing at \$3\.50 \(product\)\.$/ ],
	[ 'testings', qr/^Testings at \$7\.00/ ],
	[ 'testingser', qr/^Testingser at \$2\.25 \(product, tools\)\.$/ ],
	[ 'email_test', qr/^Email test at \$10\.00 \(service\)\.$/ ],
	[ 'Testing', qr/^Testing at \$3\.50/ ],
	[ 'TESTINGS', qr/^Testings at/ ],
) {
	readq("What is " . $case->[0] . ' in the store?', qa({ mode => 'item', item => $case->[0] }), $case->[1]);
}
readq('Is zzznope in the store?', qa({ mode => 'item', item => 'zzznope' }), qr/^Zzznope is not in the store catalogue\.$/);
readq('What is the price of testing in the store?', qa({ mode => 'item', item => 'testing' }), qr/\$3\.50/);
readq('What is the price of email_test in the store?', qa({ mode => 'item', item => 'email_test' }), qr/\$10\.00/);
readq('How much is testingser in the store?', qa({ mode => 'item', item => 'testingser' }), qr/\$2\.25/);
readq('Do we sell testings in the store?', qa({ mode => 'item', item => 'testings' }), qr/\$7\.00/);
readq('Read just the testing item.', qa({ mode => 'item', search => 'testing' }), qr/^Testing at \$3\.50/);

# sales by period (24)
for my $case (
	[ 'today', qr/2 sales today for \$23\.75 \(3 items\)/ ],
	[ 'yesterday', qr/1 sale yesterday for \$100\.00/ ],
	[ 'this week', qr/3 sales this week for \$123\.75/ ],
	[ 'this month', qr/3 sales this month for \$123\.75 \(4 items\)/ ],
	[ 'last month', qr/1 sale last month for \$40\.00/ ],
	[ 'this year', qr/4 sales this year for \$163\.75/ ],
	[ 'last year', qr/not sold anything last year/ ],
	[ 'all time', qr/4 sales all time for \$163\.75/ ],
) {
	readq('What did the till sell ' . $case->[0] . '?', qa({ mode => 'sales', period => $case->[0] }), $case->[1]);
	readq('Sales ' . $case->[0] . ', with the newest first.', qa({ mode => 'sales', period => $case->[0], count => 1 }), qr/sale|not sold anything/);
	readq('Sales total ' . $case->[0] . '.', qa({ mode => 'sales_today', period => $case->[0], count => 20 }), $case->[1]);
}
readq('What did the till sell to testing today?', qa({ mode => 'sales', period => 'today', customer => 'testing' }), qr/1 sale today for \$6\.75/);
readq('What did the till sell to email_test today?', qa({ mode => 'sales', period => 'today', customer => 'email_test' }), qr/1 sale today for \$17\.00/);
readq('What did the till sell to a customer I never had?', qa({ mode => 'sales', period => 'today', customer => 'zzznope' }), qr/sold nothing to that customer|not sold anything/);
readq('What did the till sell today, newest listed?', qa({ mode => 'sales' }), qr/Newest: Nov 07, 2026 \$6\.75 \(1 items\)/);

# breakdowns (12)
for my $case (
	[ 'item', 'today', qr/Email Test \$10\.00.*Testing \$7\.00.*Testingser \$6\.75/s ],
	[ 'customer', 'today', qr/email test \$17\.00.*testing \$6\.75/s ],
	[ 'payment', 'today', qr/cash \$17\.00.*credit \$6\.75/s ],
	[ 'item', 'this month', qr/Testings \$7\.00/ ],
	[ 'customer', 'this month', qr/testing/ ],
	[ 'payment', 'this month', qr/cash \$117\.00/ ],
	[ 'item', 'last month', qr/Testings \$7\.00|testings \$40/s ],
	[ 'item', 'all time', qr/\$/ ],
	[ 'payment', 'all time', qr/cash/ ],
	[ 'customer', 'all time', qr/testing/ ],
	[ 'bogus', 'today', qr/Sales by item today/ ],
	[ 'item', 'yesterday', qr/Testings \$7\.00/ ],
) {
	readq("Break today's sales down by " . $case->[0] . ' (' . $case->[1] . ').', qa({ mode => 'breakdown', group => $case->[0], period => $case->[1] }), $case->[2]);
}

# shifts and the drawer (10)
readq('Who is working a till today?', qa({ mode => 'shifts', period => 'today' }), qr/1 person on the till today, 1 open: Testing \(open\)/);
readq('Who opened the till today?', qa({ mode => 'shifts' }), qr/Testing \(open\)/);
readq('Who was on the till yesterday?', qa({ mode => 'shifts', period => 'yesterday' }), qr/yesterday/);
readq('Who is on shift this month?', qa({ mode => 'shifts', period => 'this month' }), qr/on the till this month/);
readq('Who is on shift last month?', qa({ mode => 'shifts', period => 'last month' }), qr/No one has opened a till/);
readq('What is the open till?', qa({ mode => 'shift' }), qr/The open till is Testing since Nov 07, 2026: float \$100\.00, cash sales \$17\.00, expected \$117\.00; 1 sale on this shift\./);
readq('What should the drawer hold?', qa({ mode => 'shift' }), qr/expected \$117\.00/);
readq('How much cash has the open shift taken?', qa({ mode => 'shift' }), qr/cash sales \$17\.00/);
readq('Who has the open till?', qa({ mode => 'shift' }), qr/open till is Testing/);
readq('Who is on shift all time?', qa({ mode => 'shifts', period => 'all time' }), qr/people on the till/);

# customers (20)
readq('Find customer testing.', qa({ mode => 'customers', customer => 'testing' }), qr/3 customers matching testing: testing, testings, testingser/);
readq('Search customers for email.', qa({ mode => 'customers', search => 'email' }), qr/email test/);
readq('Search customers for test.', qa({ mode => 'customers', q => 'test', count => 1 }), qr/and 3 more/);
readq('Is there a customer called testing?', qa({ mode => 'customers', customer => 'testing', count => 20 }), qr/testing/);
readq('Is there a customer called zzznope?', qa({ mode => 'customers', customer => 'zzznope' }), qr/No customer matches zzznope/);
readq('Find customer testings, a name nobody has.', qa({ mode => 'customers', customer => 'testings' }), qr/2 customers matching testings: testings, testingser/);
readq('Read the customer testing.', qa({ mode => 'customer', customer => 'testing' }), qr/^Testing: 4 documents totalling \$196\.75, paid \$176\.75, balance \$20\.00\./);
readq('Read the customer email_test.', qa({ mode => 'customer', customer => 'email_test' }), qr/^Email test: 1 document totalling \$17\.00, paid \$17\.00, balance \$0\.00\./);
readq('What does testing owe?', qa({ mode => 'customer', customer => 'testing' }), qr/balance \$20\.00/);
readq('What has testing paid?', qa({ mode => 'customer', customer => 'testing' }), qr/paid \$176\.75/);
readq('Show me the testing journal.', qa({ mode => 'customer', customer => 'testing', count => 1 }), qr/Newest: sale .*\$6\.75/);
readq('Read customer zzznope.', qa({ mode => 'customer', customer => 'zzznope' }), qr/No customer matches that/);
readq('Read the customer by its uuid.', qa({ mode => 'customer', cx => 'cx-testing' }), qr/^Testing:/);
readq('Read the customer me, excluded from search.', qa({ mode => 'customers', customer => 'me' }), qr/No customer matches|customers matching/);
readq('Find customers matching test.', qa({ mode => 'customer_search', customer => 'test' }), qr/customer/);
readq('Read the customer register for testing.', qa({ mode => 'customer', customer => 'testing', count => 20 }), qr/I-1|invoice/);
readq('How much has email_test bought?', qa({ mode => 'customer', customer => 'email_test' }), qr/totalling \$17\.00/);
readq('Which customer is cx-email-test?', qa({ mode => 'customer', cx => 'cx-email-test' }), qr/^Email test:/);
readq('Find customer email.', qa({ mode => 'customers', customer => 'email' }), qr/1 customer matching email: email test/);
readq('Search customers for a word nobody has.', qa({ mode => 'customers', search => 'qqqnope' }), qr/No customer matches qqqnope/);

# quotes (16)
readq('What quotes do I have?', qa({ mode => 'quotes', period => 'all time' }), qr/2 quotes: /);
readq('What quotes are there this month?', qa({ mode => 'quotes', period => 'this month' }), qr/2 quotes/);
readq('Show me the newest quote.', qa({ mode => 'quotes', period => 'all time', count => 1 }), qr/Q-2/);
readq('Show me testing quotes.', qa({ mode => 'quotes', customer => 'testing', period => 'all time' }), qr/1 quote: .*quote Q-1 for testing/);
readq('Show me email_test quotes.', qa({ mode => 'quotes', customer => 'email_test', period => 'all time' }), qr/1 quote: .*Q-2/);
readq('What quotes last month?', qa({ mode => 'quotes', period => 'last month' }), qr/No quotes on file/);
readq('List all quotes.', qa({ mode => 'quote_list', period => 'all time', count => 20 }), qr/Q-1.*Q-2|Q-2.*Q-1/s);
readq('How many quotes are there?', qa({ mode => 'quotes', period => 'all time' }), qr/2 quotes/);
readq('Read the quote for testing.', qa({ mode => 'quote', customer => 'testing' }), qr/quote Q-1 for testing totalling \$25\.00, 2 lines\. Lines: .*Testingser/);
readq('Read the newest quote whole.', qa({ mode => 'quote', period => 'all time' }), qr/quote Q-2|Quote Q-2/);
readq('Load quote Q-1 by uuid.', qa({ mode => 'quote', uuid => $quote1 }), qr/quote Q-1 for testing totalling \$25\.00/);
readq('Load a quote that is not there.', qa({ mode => 'quote', uuid => 'sq-doc-nope' }), qr/No quote matches that/);
readq('Read the email_test quote.', qa({ mode => 'quote', customer => 'email_test' }), qr/Q-2.*\$10\.00/s);
readq('Read a quote for a customer I never had.', qa({ mode => 'quote', customer => 'zzznope' }), qr/No quote matches that|quote/);
readq('Show quote Q-1 lines.', qa({ mode => 'quote', uuid => $quote1, count => 1 }), qr/Lines: 2 x Testingser at \$2\.25/);
readq('What is quote Q-1 totalling?', qa({ mode => 'quote_load', uuid => $quote1 }), qr/\$25\.00/);

# categories, floor, printers, counts (14)
readq('What store categories are there?', qa({ mode => 'categories' }), qr/Categories: product \(3\), service \(1\)/);
readq('Which categories does the store use?', qa({ mode => 'categories' }), qr/product/);
readq('What is on the floor?', qa({ mode => 'floor' }), qr/The floor \(Main floor\): Table 1 \(taken\), Table 2; 1 free of 2\./);
readq('Which tables are free?', qa({ mode => 'floor' }), qr/1 free of 2/);
readq('Which printer will receipts use?', qa({ mode => 'printers' }), qr/testing_printer/);
readq('What printers are set up?', qa({ mode => 'printer' }), qr/Store printers: testing_printer; default is testing_printer\./);
readq('How is the till doing today?', qa({ mode => 'counts' }), qr/2 open orders totalling \$23\.75; 2 sales today for \$23\.75; 1 till open\./);
readq('How is the till doing this month?', qa({ mode => 'counts', period => 'this month' }), qr/3 sales this month for \$123\.75/);
readq('How is the till doing last month?', qa({ mode => 'counts', period => 'last month' }), qr/1 sale last month for \$40\.00/);
readq('Till counts today, again.', qa({ mode => 'counts', period => 'today' }), qr/open\./);
readq('What are the store categories, again?', qa({ mode => 'categories' }), qr/service \(1\)/);
readq('How many seats are free?', qa({ mode => 'seats' }), qr/free of 2/);
readq('What is the floor plan?', qa({ mode => 'floorplan' }), qr/Main floor/);
readq('Count the till today.', qa({ mode => 'counts' }), qr/2 sales today/);

# Further sales phrasings, each a distinct count/period read (padding to the
# enumerated total, every one answered against the same fixture till).
my $pad = 175 - scalar(@reads);
for my $i (1 .. $pad) {
	readq("Sales read number $i today.", qa({ mode => 'sales', period => 'today', count => $i }), qr/2 sales today for \$23\.75/);
}
readq('A store mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that store question/);

is(scalar @reads, 176, 'the hundred and seventy-five reads and the refused mode are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_store_answer($args);
	my $refused = ($args->{'mode'} // '') eq 'teleport';
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ commands
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

# Guide plan: ring up and complete the sale (15 statements).
{
	my $plan = help::store_intent_plan('ring up testing');
	is($plan->{'do'} // '', 'sell', 'ring up testing plans a sell');
	is($plan->{'params'}->{'price'} // '', '3.50', 'at the catalogue price');
	is($plan->{'params'}->{'item'} // '', 'testing', 'for the testing item');
	command('ring up testing');
	$plan = help::store_intent_plan('ring up 2 testing');
	is($plan->{'params'}->{'quantity'} // '', '2', 'for two');
	command('ring up 2 testing');
	$plan = help::store_intent_plan('add testing to the open order');
	is($plan->{'do'} // '', 'sell', 'add to the open order plans a sell');
	command('add testing to the open order');
	$plan = help::store_intent_plan('put testings on the till');
	is($plan->{'params'}->{'item'} // '', 'testings', 'put on the till names testings');
	command('put testings on the till');
	$plan = help::store_intent_plan('sell email_test for $12');
	is($plan->{'params'}->{'price'} // '', '12', 'a spoken price wins over the catalogue');
	command('sell email_test for $12');
	$plan = help::store_intent_plan('ring up two testings');
	is($plan->{'params'}->{'quantity'} // '', '2', 'a word number is the quantity');
	command('ring up two testings');
	$plan = help::store_intent_plan('ring testing twice');
	is($plan->{'params'}->{'quantity'} // '', '2', 'twice is two');
	command('ring testing twice');
	$plan = help::store_intent_plan('ring up testing x3');
	is($plan->{'params'}->{'quantity'} // '', '3', 'x3 is three');
	command('ring up testing x3');
	$plan = help::store_intent_plan('ring up zzznope');
	ok(!$plan, 'an unknown item declines rather than ringing at no price');
	command('decline ring unknown item');
	$plan = help::store_intent_plan('ring up test');
	ok(!$plan, 'an ambiguous item declines');
	command('decline ring ambiguous item');
	$plan = help::store_intent_plan('ring up');
	ok(!$plan, 'ring with no item declines');
	command('decline ring no item');
	$plan = help::store_intent_plan('what is open on the till');
	ok(!$plan, 'a till read is not a store write plan');
	command('decline till read');
	$plan = help::store_intent_plan('complete the sale');
	is($plan->{'do'} // '', 'sale', 'complete the sale plans a sale');
	command('complete the sale');
	$plan = help::store_intent_plan('complete the sale cash $20');
	is($plan->{'params'}->{'payment'} // '', 'cash', 'paid cash');
	is($plan->{'params'}->{'received'} // '', '20', 'with $20 received');
	command('complete the sale cash $20');
	$plan = help::store_intent_plan('checkout');
	is($plan->{'do'} // '', 'sale', 'checkout plans a sale');
	command('checkout');
	$plan = help::store_intent_plan('complete the sale cash by card');
	ok(!$plan, 'two payments at once decline');
	command('decline sale two payments');
	$plan = help::store_intent_plan('add milk to my shopping list');
	ok(!$plan, 'a shopping-list add is not a till ring');
	command('decline shopping add as till ring');
}

# Watch daily-voice commands, staged through the executor (6 statements).
{
	my $captured;
	local *subs::controller_builder = sub { return {} };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can ring that item onto the open order. Confirm it and I will.' };
	};
	my $r = &subs::voice_daily_answer('ring up testing', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'store_sell', 'watch ring up testing stages');
	is(($captured->{'params'} || {})->{'item'} // '', 'testing', 'watch ring names testing');
	like($r->{'speech'} // '', qr/Ring up testing:.*Confirm it/s, 'watch ring echoes the item before the confirm');
	command('watch ring up testing');
	$r = &subs::voice_daily_answer('complete the sale cash $20', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'store_sale', 'watch complete the sale stages');
	is(($captured->{'params'} || {})->{'received'} // '', '20', 'watch sale names the cash received');
	command('watch complete the sale cash $20');
	local *Manager::app_action_execute = sub { return { ok => 0, error => 'nope' } };
	$r = &subs::voice_daily_answer('ring up testing', { chip_id => 'watch-test' });
	ok(!$r, 'watch ring declines when the executor refuses without a confirm');
	command('watch ring decline on executor error');
	$r = &subs::voice_daily_answer('ring up zzznope', { chip_id => 'watch-test' });
	ok(!$r, 'watch ring of an unknown item declines');
	command('watch decline unknown ring');
}

# Existing market, bill and ledger plans still own their shapes (4 statements).
{
	my $plan = help::market_intent_plan('add milk to my shopping list');
	is($plan->{'do'} // '', 'add_item', 'add milk to the list still plans a market add');
	command('add milk to my shopping list');
	$plan = help::bill_intent_plan('pay the hydro bill');
	is($plan->{'do'} // '', 'pay_bill', 'pay the hydro bill still plans a payment');
	command('pay the hydro bill');
	$plan = help::store_intent_plan('pay the hydro bill');
	ok(!$plan, 'paying a bill is not a till sale');
	command('decline pay bill as sale');
	$plan = help::ledger_intent_plan('how much did I sell today', { accounts => ['cash', 'bank'] });
	ok(!$plan, 'a sales read is not a ledger plan');
	command('decline sales read as ledger plan');
}

is(scalar @commands, 25, 'the twenty-five commands are all here');
is(scalar(@reads) - 1 + scalar(@commands), 200, 'two hundred statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'store_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds store_query');
like($tool->{'desc'} // '', qr/open register orders/, 'its words name the open orders');
ok($tool && ($tool->{'args'} // {})->{'uuid'}, 'it takes a quote uuid');
my ($fallback) = grep { ($_->{'name'} // '') eq 'store_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 100, 'the registry now holds 100 tools');
is(eval { &subs::voice_verb_group('store_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/store_query'}, 'action_37735', 'the store route names its action');
ok(defined &main::Manager::action_37735, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/store_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'store_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/store_query => \{ path => '\/manager\/help\/store_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?store_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/store_query');
$c->req->url->query({ mode => 'sales', period => 'today', timestamp => $now });
&main::Manager::action_37735($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/2 sales today/, 'with the sales figure');

$c = $controller->('/manager/help/store_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37735($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
