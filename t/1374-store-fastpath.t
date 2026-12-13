# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideStore.pm lib/JawnOS/Domain/DailyVoice.pm
# covers:    the fast path for store questions: spoken and typed questions
#           about the till settle without the model - open orders and
#           their totals, catalogue prices, what sold in a period, who is
#           on shift and the drawer, customers, quotes, the floor and the
#           printers - in the watch funnel (voice_funnel_store_answer),
#           the Guide's deterministic rule and its learned fast path,
#           while money, budget, on-hand and shopping-list shapes stay
#           with their own tools and till commands stage through the
#           daily voice mirror.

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
my ($fh, $dbfile) = tempfile('jawnos-storefp-XXXXXX', TMPDIR => 1, UNLINK => 1);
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


# ------------------------------------------------------------ store, spoken
my @questions = (
	[ 'What is open on the till?', qr/2 open orders totalling \$23\.75/ ],
	[ 'What orders are open?', qr/Customer 1 for Customer at seat seat-1/ ],
	[ 'How many open orders are there?', qr/open orders totalling/ ],
	[ 'What is the price of testing in the store?', qr/^Testing at \$3\.50/ ],
	[ 'How much is testing in the store?', qr/Testing at \$3\.50/ ],
	[ 'Do we sell testing in the store?', qr/testing at \$3\.50|Testing at/ ],
	[ 'Find testing in the store.', qr/testing at \$3\.50/ ],
	[ 'What did we sell today?', qr/2 sales today for \$23\.75/ ],
	[ 'How much has the till sold this month?', qr/3 sales this month for \$123\.75/ ],
	[ 'Sales today?', qr/2 sales today/ ],
	[ 'Who is on shift today?', qr/on the till today, 1 open: Testing/ ],
	[ 'Who is working the till?', qr/Testing \(open\)/ ],
	[ 'What should the drawer hold?', qr/expected \$117\.00/ ],
	[ 'Find customer testing.', qr/customers matching testing/ ],
	[ 'Show me the quotes for testing.', qr/quote Q-1 for testing/ ],
	[ 'Which tables are free?', qr/free of 2/ ],
	[ 'What printers does the store use?', qr/testing_printer/ ],
	[ 'What store categories are there?', qr/Categories: product \(3\)/ ],
);
foreach my $case (@questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_store_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'store', "store fast path handles: $text");
	like($r->{'speech'} // '', $expect, "store fast path answers: $text");
}

foreach my $text (
	'How much money is available?',
	'What is my cash balance?',
	'How is testing doing against its budget?',
	'How much testing is on hand?',
	'How many hours of testing did I do three weeks ago?',
	'What is on my shopping list?',
	'What is the weather today?',
	'What is the price of zzznope in the store?',
	'Ring up testing',
	'Complete the sale',
) {
	my $r = eval { &subs::voice_funnel_store_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "store fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('What is open on the till?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'store', 'the chain hands the open till question to store');
	like($r->{'speech'} // '', qr/open orders totalling/, 'through the whole funnel');
}
{
	my $r = eval { &subs::voice_funnel_fast('What did we sell today?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'store', 'the chain answers the sales question as store');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market|store)$/, 'a money question is not claimed by the panels');
}
{
	my $r = eval { &subs::voice_funnel_fast('Ring up testing', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'store', 'a ring-up is not read as a store question');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is open on the till?' }) };
	is($rule->{'action'} // '', 'store_query', 'the Guide rule routes the open till question');
	is($rule->{'params'}->{'mode'} // '', 'open', 'as an open read');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What did we sell today?' }) };
	is($rule->{'action'} // '', 'store_query', 'the Guide rule routes the sales question');
	is($rule->{'params'}->{'mode'} // '', 'sales', 'as a sales read');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the balance of my koho account?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'store_query', 'the Guide rule leaves the balance question to money');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How is testing doing against its budget this week?' }) };
	is($rule->{'action'} // '', 'budget_query', 'a budget question still routes to budget, not store');
}

# ------------------------------------------------------------ the learned fast path
$db->query('create table if not exists guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-store-1', ?, 'act', 'till sales today', '2 sales today.', 'store_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'Till sales today?' }) };
	is($fast->{'action'} // '', 'store_query', 'a labelled store turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'sales', 'with the mode the extractor settled');
}

done_testing();
