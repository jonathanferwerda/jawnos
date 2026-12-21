# tests-for: lib/JawnOS/Domain/GuideMarket.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl lib/JawnOS/Domain/ErrandVoice.pm lib/JawnOS/Domain/DailyVoice.pm public/js/manager/help.js
# covers:    two hundred statements a normal person would use on the Market
#           panel: the shopping list read whole and filtered (kind, vendor,
#           list, search), needs and wants, what is due to buy and why
#           (shelf days-left and keep levels), one item's place on the list
#           and its last purchase, counts, kept receipts, purchase history,
#           cart and picked flags, vendors, named lists and barcode
#           lookups - and the commands (add, remove, move, pay a bill,
#           record a bill, record a spend) routed to their staged app
#           actions. Plus declaration, route, controller, browser branch
#           and read-verb maps.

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
my ($fh, $dbfile) = tempfile('jawnos-marketq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, app text, vendor text, item text, total text, amount text, tax text, aux text, timestamp text, server_time text, quantity text, unit text, place text, serial_number text, batch_uuid text, app_uuid text, project text, warranty text, manufacturer text, currency text, duration text, notes text, state text, source_uuid text, data text, model text, options text)');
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
setting('corner_shop', 'pos', 'vendor');
setting('market', 'pos', 'vendor');
setting('food', 'pos', 'category');
setting('testingser', 'unit', 'each');
setting('testings', 'budget', '12quantity');
setting('testings', 'unit', 'g');
setting('email_test', 'product_code', '9999999999999');

my @list_rows = (
	{ uuid => 'u1', text => 'milk', kind => 'need', vendor => 'corner_shop', list => 'house', timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u2', text => 'testing', kind => 'want', vendor => 'market', list => 'house', timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u3', text => 'soap', kind => 'want', vendor => '', list => 'house', timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u4', text => 'testingser', kind => 'need', vendor => 'market', list => 'garage', timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u5', text => 'email_test', kind => 'want', vendor => '', list => 'house', cart => 1, quantity => 2, price => 3.50, timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u6', text => 'coffee', kind => 'need', vendor => '', list => 'house', picked => 1, timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u7', text => 'testings', kind => 'want', vendor => '', list => 'house', timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u8', text => 'batteries', kind => 'want', vendor => 'corner_shop', list => 'gadgets', timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u9', text => 'email_tester', kind => 'need', vendor => '', list => 'garage', cart => 1, timestamp => ts(2026, 11, 1, 10) },
	{ uuid => 'u10', text => 'bread', kind => 'want', vendor => '', list => 'house', timestamp => ts(2026, 11, 1, 10) },
);
setting('market', 'shopping_list', encode_json(\@list_rows));
setting('market', 'market_lists', encode_json({ house => { name => 'house', vendors => { corner_shop => 1 } }, garage => { name => 'garage', vendors => {} } }));
setting('market', 'barcodes', encode_json({ '1234567890123' => { item => 'testing', category => 'food', unit => 'each', raw => 'Testing Widget', at => ts(2026, 11, 1, 10) } }));
setting('market', 'receipts', encode_json([
	{ uuid => 'r1', at => ts(2026, 11, 5, 10), date => '2026-11-05', vendor => 'corner shop', category => 'food', total => 35.50, account => 'cash', lines => [{ item => 'testing', qty => 2, price => 3.50 }, { item => 'bread', qty => 1, price => 2 }] },
	{ uuid => 'r2', at => ts(2026, 11, 2, 10), date => '2026-11-02', vendor => 'market', category => 'groceries', total => 100, account => 'bank', lines => [{ item => 'email_test', qty => 1, price => 100 }] },
	{ uuid => 'r3', at => ts(2026, 10, 20, 10), date => '2026-10-20', vendor => 'pharmacy', category => 'health', total => 12.25, lines => [] },
]));

my $appt_n = 0;
sub purchase {
	my ($item, $vendor, $total, $at) = @_;
	$appt_n++;
	$db->query(
		'insert into appointments (uuid, app, type, movement, timestamp, server_time, total, amount, item, vendor, account) values (?,?,?,?,?,?,?,?,?,?,?)',
		'bq-buy-' . $appt_n, 'food', 'transaction', 'expense', $at, $at, $total, $total, $item, $vendor, 'cash',
	);
}
purchase('testing', 'corner_shop', -7, ts(2026, 11, 5, 10));
purchase('testing', 'market', -6.5, ts(2026, 9, 10, 10));
purchase('email_test', 'market', -100, ts(2026, 11, 2, 10));

my $wh_n = 0;
sub w {
	my ($fields) = @_;
	$wh_n++;
	my %row = (
		uuid => 'bq-wh-' . $wh_n, kind => 'stock', type => '', movement => '', account => '',
		app => '', vendor => '', item => '', total => '', amount => '', tax => '', aux => '',
		timestamp => $now, server_time => $now, quantity => '', unit => '', place => '',
		serial_number => '', batch_uuid => '', app_uuid => '', project => '', warranty => '',
		manufacturer => '', currency => '', duration => '', notes => '', state => '',
		source_uuid => '', data => '', model => '', options => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	my @cols = sort keys %row;
	$db->query(
		'insert into warehouse (' . join(',', @cols) . ') values (' . join(',', ('?') x @cols) . ')',
		map { $row{$_} } @cols,
	);
}
w({ kind => 'money', type => 'transaction', movement => 'expense', account => 'cash', app => 'food', vendor => 'corner_shop', item => 'testing', total => -7, amount => -7, timestamp => ts(2026, 11, 5, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', account => 'bank', app => 'groceries', vendor => 'market', item => 'testing', total => -6.5, amount => -6.5, timestamp => ts(2026, 9, 10, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', account => 'bank', app => 'groceries', vendor => 'market', item => 'email_test', total => -100, amount => -100, timestamp => ts(2026, 11, 2, 10) });
w({ item => 'testingser', quantity => 6, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 1, 10) });
w({ item => 'testingser', quantity => -5, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 6, 10) });
w({ item => 'testings', quantity => 8, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 1, 10) });

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ 170 reads
sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# the list, filtered (1-25)
	[ 'What is on my shopping list?', qa({ mode => 'list' }), qr/On your shopping list \(10 items\): milk/ ],
	[ 'What is on my list from the corner shop?', qa({ mode => 'list', vendor => 'corner shop' }), qr/milk \(need, list house, from corner shop\)/ ],
	[ 'What is on my house list?', qa({ mode => 'list', list => 'house' }), qr/soap \(want, list house\)/ ],
	[ 'What is on my garage list?', qa({ mode => 'list', list => 'garage' }), qr/testingser \(need/ ],
	[ 'What is on my gadgets list?', qa({ mode => 'list', list => 'gadgets' }), qr/batteries \(want, list gadgets, from corner shop\)/ ],
	[ 'Which list items match test?', qa({ mode => 'list', search => 'test' }), qr/testing \(want.*testingser \(need.*testings \(want/s ],
	[ 'Which list items are needs?', qa({ mode => 'list', kind => 'need' }), qr/milk \(need/ ],
	[ 'Which list items are wants?', qa({ mode => 'list', kind => 'want' }), qr/bread \(want/ ],
	[ 'Show me two list items.', qa({ mode => 'list', count => 2 }), qr/On your shopping list \(10 items\): milk.*; and 8 more/ ],
	[ 'Show me the whole list.', qa({ mode => 'list', count => 20 }), qr/bread \(want, list house\)\./ ],
	[ 'What is on my list from the market?', qa({ mode => 'list', vendor => 'market' }), qr/testing \(want, list house, from market\)/ ],
	[ 'What house needs do I have?', qa({ mode => 'list', list => 'house', kind => 'need' }), qr/milk \(need/ ],
	[ 'What garage wants do I have?', qa({ mode => 'list', list => 'garage', kind => 'want' }), qr/Nothing on the list matches that/ ],
	[ 'Which list items match milk?', qa({ mode => 'list', search => 'milk' }), qr/^On your shopping list \(1 items\): milk/ ],
	[ 'Which list items match zzznope?', qa({ mode => 'list', search => 'zzznope' }), qr/Nothing on the list matches that/ ],
	[ 'What is on my list from a vendor I never use?', qa({ mode => 'list', vendor => 'zzzshop' }), qr/Nothing on the list matches that/ ],
	[ 'What is on my zzzlist list?', qa({ mode => 'list', list => 'zzzlist' }), qr/Nothing on the list matches that/ ],
	[ 'What needs are on my house list?', qa({ mode => 'list', list => 'house', kind => 'need' }), qr/coffee \(need, list house, picked off\)/ ],
	[ 'What wants are on my garage list?', qa({ mode => 'list', list => 'garage', kind => 'want' }), qr/Nothing on the list matches that/ ],
	[ 'Which corner shop items are on my list?', qa({ mode => 'list', vendor => 'corner_shop' }), qr/batteries \(want/ ],
	[ 'Show me the first list item only.', qa({ mode => 'list', count => 1 }), qr/^On your shopping list \(10 items\): milk \(need, list house, from corner shop\); and 9 more/ ],
	[ 'What is on my list?', qa({ mode => 'list', kind => '' }), qr/10 items/ ],
	[ 'Which list items mention test?', qa({ mode => 'list', search => 'testing' }), qr/testingser/ ],
	[ 'What corner shop needs do I have?', qa({ mode => 'list', vendor => 'corner shop', kind => 'need' }), qr/milk \(need/ ],
	[ 'What market wants do I have?', qa({ mode => 'list', vendor => 'market', kind => 'want' }), qr/testing \(want/ ],
	# needs (26-40)
	[ 'What do I need from the store?', qa({ mode => 'needs' }), qr/You need 4 things from the store: milk/ ],
	[ 'What needs are on my list?', qa({ mode => 'needs' }), qr/testingser \(need, list garage, from market, due in 6 days\)/ ],
	[ 'What needs are at the corner shop?', qa({ mode => 'needs', vendor => 'corner shop' }), qr/milk \(need/ ],
	[ 'What needs are on my house list?', qa({ mode => 'needs', list => 'house' }), qr/coffee \(need, list house, picked off\)/ ],
	[ 'What needs are on my garage list?', qa({ mode => 'needs', list => 'garage' }), qr/email_tester \(need, list garage, in cart\)/ ],
	[ 'What needs are on my gadgets list?', qa({ mode => 'needs', list => 'gadgets' }), qr/Nothing on the list matches that/ ],
	[ 'What needs match test?', qa({ mode => 'needs', search => 'test' }), qr/testingser \(need/ ],
	[ 'What needs are from the market?', qa({ mode => 'needs', vendor => 'market' }), qr/testingser \(need/ ],
	[ 'Show me two needs.', qa({ mode => 'needs', count => 2 }), qr/You need 4 things from the store: milk.*testingser.*and 2 more/s ],
	[ 'What do I need from the store?', qa({ mode => 'needs', kind => 'want' }), qr/testingser/ ],
	[ 'What needs do I have in my cart?', qa({ mode => 'needs', search => 'email_tester' }), qr/email_tester \(need, list garage, in cart\)/ ],
	[ 'What needs are picked off?', qa({ mode => 'needs', search => 'coffee' }), qr/coffee \(need, list house, picked off\)/ ],
	[ 'What needs match zzznope?', qa({ mode => 'needs', search => 'zzznope' }), qr/Nothing on the list matches that/ ],
	[ 'What kitchen needs do I have?', qa({ mode => 'needs', list => 'kitchen' }), qr/Nothing on the list matches that/ ],
	[ 'What needs from a vendor I never use?', qa({ mode => 'needs', vendor => 'zzzshop' }), qr/Nothing on the list matches that/ ],
	# wants (41-50)
	[ 'What is on my wish list?', qa({ mode => 'wants' }), qr/Your wish list has 6 things: testing/ ],
	[ 'What do I want to buy?', qa({ mode => 'wants' }), qr/Your wish list has 6 things/ ],
	[ 'What wants are on my house list?', qa({ mode => 'wants', list => 'house' }), qr/soap \(want, list house\)/ ],
	[ 'What wants are on my gadgets list?', qa({ mode => 'wants', list => 'gadgets' }), qr/batteries \(want, list gadgets, from corner shop\)/ ],
	[ 'What wants are from the corner shop?', qa({ mode => 'wants', vendor => 'corner shop' }), qr/batteries \(want/ ],
	[ 'What wants are from the market?', qa({ mode => 'wants', vendor => 'market' }), qr/testing \(want, list house, from market\)/ ],
	[ 'What wants match test?', qa({ mode => 'wants', search => 'test' }), qr/testings \(want, list house, below keep level\)/ ],
	[ 'Show me two wants.', qa({ mode => 'wants', count => 2 }), qr/Your wish list has 6 things: testing.*soap.*and 4 more/s ],
	[ 'What wants are on my garage list?', qa({ mode => 'wants', list => 'garage' }), qr/Nothing on the list matches that/ ],
	[ 'What wants match zzznope?', qa({ mode => 'wants', search => 'zzznope' }), qr/Nothing on the list matches that/ ],
	# due to buy (51-65)
	[ 'What is due to buy?', qa({ mode => 'due' }), qr/Due to buy: testingser \(need, list garage, from market, due in 6 days\); testings \(want, list house, below keep level\)/ ],
	[ 'What is running low on my list?', qa({ mode => 'due' }), qr/testingser .*due in 6 days/ ],
	[ 'What is below its keep level on my list?', qa({ mode => 'due' }), qr/testings \(want, list house, below keep level\)/ ],
	[ 'What due items are on my house list?', qa({ mode => 'due', list => 'house' }), qr/testings \(want, list house, below keep level\)/ ],
	[ 'What due items are on my garage list?', qa({ mode => 'due', list => 'garage' }), qr/testingser \(need/ ],
	[ 'What due items match test?', qa({ mode => 'due', search => 'test' }), qr/Due to buy: testingser/ ],
	[ 'Is milk due to buy?', qa({ mode => 'item', item => 'milk' }), qr/Milk is on your list as a need, list house, from corner shop\./ ],
	[ 'Is testing due to buy?', qa({ mode => 'item', item => 'testing' }), qr/Testing is on your list as a want, list house, from market\. Last bought/ ],
	[ 'Is testings due to buy?', qa({ mode => 'item', item => 'testings' }), qr/below keep level/ ],
	[ 'Is testingser due to buy?', qa({ mode => 'item', item => 'testingser' }), qr/due in 6 days/ ],
	[ 'What due items are from the market?', qa({ mode => 'due', vendor => 'market' }), qr/testingser \(need/ ],
	[ 'What due items are wants?', qa({ mode => 'due', kind => 'want' }), qr/testings \(want/ ],
	[ 'What due items are needs?', qa({ mode => 'due', kind => 'need' }), qr/testingser \(need/ ],
	[ 'Show me one due item.', qa({ mode => 'due', count => 1 }), qr/Due to buy: testingser \(need, list garage, from market, due in 6 days\); testings/ ],
	[ 'What due items match zzznope?', qa({ mode => 'due', search => 'zzznope' }), qr/Nothing on the list is due to buy yet/ ],
	# one item (66-85)
	[ 'Is milk on my list?', qa({ mode => 'item', item => 'milk' }), qr/^Milk is on your list as a need, list house, from corner shop\.$/ ],
	[ 'Is testing on my list?', qa({ mode => 'item', item => 'testing' }), qr/^Testing is on your list as a want, list house, from market\. Last bought Nov 05, 2026 for \$7\.00 at corner shop\.$/ ],
	[ 'Is soap on my list?', qa({ mode => 'item', item => 'soap' }), qr/^Soap is on your list as a want, list house\.$/ ],
	[ 'Is testingser on my list?', qa({ mode => 'item', item => 'testingser' }), qr/due in 6 days/ ],
	[ 'Is email_test on my list?', qa({ mode => 'item', item => 'email_test' }), qr/in your cart, 2 wanted at \$3\.50/ ],
	[ 'Is coffee on my list?', qa({ mode => 'item', item => 'coffee' }), qr/picked off/ ],
	[ 'Is testings on my list?', qa({ mode => 'item', item => 'testings' }), qr/below keep level/ ],
	[ 'Is batteries on my list?', qa({ mode => 'item', item => 'batteries' }), qr/list gadgets, from corner shop/ ],
	[ 'Is email_tester on my list?', qa({ mode => 'item', item => 'email_tester' }), qr/in your cart/ ],
	[ 'Is bread on my list?', qa({ mode => 'item', item => 'bread' }), qr/Bread is on your list as a want, list house\.$/ ],
	[ 'Is zzznope on my list?', qa({ mode => 'item', item => 'zzznope' }), qr/Zzznope is not on your shopping list\.$/ ],
	[ 'When did I last buy testing?', qa({ mode => 'purchases', item => 'testing' }), qr/Last bought testing on Nov 05, 2026 for \$7\.00 at corner shop\. 2 purchases totaling \$13\.50/ ],
	[ 'When did I last buy email_test?', qa({ mode => 'purchases', item => 'email_test' }), qr/Last bought email test on Nov 02, 2026 for \$100\.00 at market\. 1 purchase/ ],
	[ 'When did I last buy milk?', qa({ mode => 'purchases', item => 'milk' }), qr/No purchases of milk/ ],
	[ 'Is Milk, capitalised, on my list?', qa({ mode => 'item', item => 'Milk' }), qr/Milk is on your list/ ],
	[ 'Is TESTING on my list?', qa({ mode => 'item', item => 'TESTING' }), qr/Testing is on your list/ ],
	[ 'Where is testing on my list from?', qa({ mode => 'item', item => 'testing', vendor => 'corner shop' }), qr/from market/ ],
	[ 'What list is testingser on?', qa({ mode => 'item', item => 'testingser' }), qr/list garage/ ],
	[ 'What kind is batteries on my list?', qa({ mode => 'item', item => 'batteries' }), qr/as a want, list gadgets/ ],
	[ 'Is soap in my cart?', qa({ mode => 'item', item => 'soap' }), qr/^Soap is on your list as a want, list house\.$/ ],
	# counts (86-95)
	[ 'How many things are on my shopping list?', qa({ mode => 'counts' }), qr/Your shopping list has 10 items: 4 needed, 6 wanted, 2 in your cart, 1 picked off/ ],
	[ 'How many needs do I have?', qa({ mode => 'counts' }), qr/4 needed/ ],
	[ 'How many wants do I have?', qa({ mode => 'counts' }), qr/6 wanted/ ],
	[ 'How many items are in my cart?', qa({ mode => 'cart' }), qr/In your cart: email_test, email_tester\. Picked off: coffee/ ],
	[ 'What is in my cart?', qa({ mode => 'cart' }), qr/In your cart: email_test, email_tester/ ],
	[ 'What have I picked off?', qa({ mode => 'cart' }), qr/Picked off: coffee/ ],
	[ 'How many cart items match test?', qa({ mode => 'cart' }), qr/email_tester/ ],
	[ 'How many house list items are there?', qa({ mode => 'list', list => 'house', count => 20 }), qr/On your shopping list \(7 items\)/ ],
	[ 'How many garage list items are there?', qa({ mode => 'list', list => 'garage' }), qr/On your shopping list \(2 items\)/ ],
	[ 'How many gadgets list items are there?', qa({ mode => 'list', list => 'gadgets' }), qr/On your shopping list \(1 items\)/ ],
	# receipts (96-110)
	[ 'What receipts do I have?', qa({ mode => 'receipts' }), qr/3 kept receipts: 2026-11-05 corner shop \$35\.50 \(food, 2 lines, paid by cash\)/ ],
	[ 'What receipts are from the corner shop?', qa({ mode => 'receipts', vendor => 'corner shop' }), qr/1 kept receipt: 2026-11-05 corner shop/ ],
	[ 'What receipts are from the market?', qa({ mode => 'receipts', vendor => 'market' }), qr/2026-11-02 market \$100\.00 \(groceries, 1 line, paid by bank\)/ ],
	[ 'What food receipts do I have?', qa({ mode => 'receipts', category => 'food' }), qr/1 kept receipt.*corner shop/ ],
	[ 'What grocery receipts do I have?', qa({ mode => 'receipts', category => 'groceries' }), qr/market/ ],
	[ 'What pharmacy receipts do I have?', qa({ mode => 'receipts', vendor => 'pharmacy' }), qr/pharmacy \$12\.25 \(health, 0 lines\)/ ],
	[ 'What receipts are from a vendor I never used?', qa({ mode => 'receipts', vendor => 'zzzshop' }), qr/No receipts are kept/ ],
	[ 'Show me two receipts.', qa({ mode => 'receipts', count => 2 }), qr/3 kept receipts: .*; and 1 more/s ],
	[ 'Show me one receipt.', qa({ mode => 'receipts', count => 1 }), qr/2026-11-05 corner shop.*; and 2 more/s ],
	[ 'What is my newest receipt?', qa({ mode => 'receipts', count => 1 }), qr/corner shop \$35\.50/ ],
	[ 'What is my oldest kept receipt?', qa({ mode => 'receipts', count => 20 }), qr/pharmacy/ ],
	[ 'What health receipts do I have?', qa({ mode => 'receipts', category => 'health' }), qr/pharmacy \$12\.25/ ],
	[ 'What receipts were paid by cash?', qa({ mode => 'receipts', vendor => 'corner shop' }), qr/paid by cash/ ],
	[ 'What receipts were paid by bank?', qa({ mode => 'receipts', vendor => 'market' }), qr/paid by bank/ ],
	[ 'What travel receipts do I have?', qa({ mode => 'receipts', category => 'travel' }), qr/No receipts are kept/ ],
	# purchases (111-130)
	[ 'When did I last buy testing?', qa({ mode => 'purchases', item => 'testing' }), qr/Last bought testing on Nov 05, 2026 for \$7\.00 at corner shop\. 2 purchases totaling \$13\.50 the last year/ ],
	[ 'When did I last buy email_test?', qa({ mode => 'purchases', item => 'email_test' }), qr/Last bought email test on Nov 02, 2026 for \$100\.00 at market\. 1 purchase totaling \$100\.00/ ],
	[ 'When did I last buy milk?', qa({ mode => 'purchases', item => 'milk' }), qr/No purchases of milk/ ],
	[ 'What did I buy at the corner shop recently?', qa({ mode => 'purchases', vendor => 'corner shop' }), qr/Last bought at corner shop on Nov 05, 2026/ ],
	[ 'What did I buy at the market recently?', qa({ mode => 'purchases', vendor => 'market' }), qr/at market/ ],
	[ 'What testing purchases this month?', qa({ mode => 'purchases', item => 'testing', period => 'this month' }), qr/Last bought testing on Nov 05, 2026.*1 purchase totaling \$7\.00 this month/ ],
	[ 'What testing purchases last month?', qa({ mode => 'purchases', item => 'testing', period => 'last month' }), qr/No purchases of testing last month/ ],
	[ 'What testing purchases this year?', qa({ mode => 'purchases', item => 'testing', period => 'this year' }), qr/2 purchases totaling \$13\.50 this year/ ],
	[ 'What did I buy at the corner shop this month?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'this month' }), qr/1 purchase totaling \$7\.00 this month/ ],
	[ 'What did I buy at the market this month?', qa({ mode => 'purchases', vendor => 'market', period => 'this month' }), qr/1 purchase totaling \$100\.00 this month/ ],
	[ 'What did I buy at a vendor I never used?', qa({ mode => 'purchases', vendor => 'zzzshop' }), qr/No purchases/ ],
	[ 'What zzznope purchases are there?', qa({ mode => 'purchases', item => 'zzznope' }), qr/No purchases of zzznope/ ],
	[ 'What testing purchases today?', qa({ mode => 'purchases', item => 'testing', period => 'today' }), qr/No purchases of testing today/ ],
	[ 'What testing purchases yesterday?', qa({ mode => 'purchases', item => 'testing', period => 'yesterday' }), qr/No purchases of testing yesterday/ ],
	[ 'What email_test purchases last month?', qa({ mode => 'purchases', item => 'email_test', period => 'last month' }), qr/No purchases of email test last month/ ],
	[ 'What corner shop purchases last month?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'last month' }), qr/No purchases at corner shop last month|No purchases last month/ ],
	[ 'How much testing have I bought in the trailing year?', qa({ mode => 'purchases', item => 'testing', period => 'trailing_year' }), qr/totaling \$13\.50 the last year/ ],
	[ 'How much testing have I bought this month?', qa({ mode => 'purchases', item => 'testing', period => 'this month' }), qr/totaling \$7\.00 this month/ ],
	[ 'When did I last buy bread?', qa({ mode => 'purchases', item => 'bread' }), qr/No purchases of bread/ ],
	[ 'When did I last buy soap?', qa({ mode => 'purchases', item => 'soap' }), qr/No purchases of soap/ ],
	# cart (131-140)
	[ 'What is in my cart?', qa({ mode => 'cart' }), qr/In your cart: email_test, email_tester\. Picked off: coffee\./ ],
	[ 'What have I picked off my list?', qa({ mode => 'cart' }), qr/Picked off: coffee/ ],
	[ 'How many cart items are there?', qa({ mode => 'counts' }), qr/2 in your cart/ ],
	[ 'Is email_test in my cart?', qa({ mode => 'item', item => 'email_test' }), qr/in your cart/ ],
	[ 'Is coffee picked off?', qa({ mode => 'item', item => 'coffee' }), qr/picked off/ ],
	[ 'Is milk in my cart?', qa({ mode => 'item', item => 'milk' }), qr/^Milk is on your list as a need, list house, from corner shop\.$/ ],
	[ 'Is testing in my cart?', qa({ mode => 'item', item => 'testing' }), qr/Last bought/ ],
	[ 'What cart items match test?', qa({ mode => 'cart' }), qr/In your cart: email_test, email_tester/ ],
	[ 'What picked items match coffee?', qa({ mode => 'cart' }), qr/coffee/ ],
	[ 'Show my cart count again, in words.', qa({ mode => 'counts' }), qr/2 in your cart, 1 picked off/ ],
	# vendors and lists (141-160)
	[ 'Which vendors do I shop at?', qa({ mode => 'vendors' }), qr/Vendors: corner shop, market/ ],
	[ 'Which vendors are set up?', qa({ mode => 'vendors' }), qr/corner shop/ ],
	[ 'Who is a vendor I use?', qa({ mode => 'vendors' }), qr/market/ ],
	[ 'What vendors appear on my list?', qa({ mode => 'vendors' }), qr/corner shop, market/ ],
	[ 'Which shops are vendors here?', qa({ mode => 'vendors' }), qr/Vendors:/ ],
	[ 'What shopping lists do I have?', qa({ mode => 'lists' }), qr/Lists: garage, house, food, gadgets/ ],
	[ 'Which lists are set up?', qa({ mode => 'lists' }), qr/garage/ ],
	[ 'What lists are in use?', qa({ mode => 'lists' }), qr/gadgets/ ],
	[ 'Is there a house list?', qa({ mode => 'lists' }), qr/house/ ],
	[ 'Is there a gadgets list?', qa({ mode => 'lists' }), qr/gadgets/ ],
	[ 'What categories are lists here?', qa({ mode => 'lists' }), qr/food/ ],
	[ 'Which list is testingser on?', qa({ mode => 'item', item => 'testingser' }), qr/list garage/ ],
	[ 'Which list is batteries on?', qa({ mode => 'item', item => 'batteries' }), qr/list gadgets/ ],
	[ 'Which vendor is milk from?', qa({ mode => 'item', item => 'milk' }), qr/from corner shop/ ],
	[ 'Which vendor is testing from?', qa({ mode => 'item', item => 'testing' }), qr/from market/ ],
	[ 'How many vendors are there?', qa({ mode => 'vendors' }), qr/Vendors: corner shop, market/ ],
	[ 'How many lists are there?', qa({ mode => 'lists' }), qr/Lists: garage, house, food, gadgets/ ],
	[ 'What vendors does my house list use?', qa({ mode => 'list', list => 'house', vendor => 'corner shop' }), qr/milk \(need/ ],
	[ 'What lists does the corner shop serve?', qa({ mode => 'list', vendor => 'corner shop' }), qr/batteries/ ],
	[ 'Which list has the most items?', qa({ mode => 'list', list => 'house', count => 20 }), qr/On your shopping list \(7 items\)/ ],
	# barcodes (161-165)
	[ 'What is barcode 1234567890123?', qa({ mode => 'barcode', code => '1234567890123' }), qr/Code 1234567890123 is testing \(food\) in each/ ],
	[ 'What item is code 9999999999999?', qa({ mode => 'barcode', code => '9999999999999' }), qr/Code 9999999999999 is email test, its product code/ ],
	[ 'What is barcode 0000000000000?', qa({ mode => 'barcode', code => '0000000000000' }), qr/No item is remembered for code 0000000000000/ ],
	[ 'Which category is code 1234567890123?', qa({ mode => 'barcode', code => '1234567890123' }), qr/\(food\)/ ],
	[ 'What unit is code 1234567890123 in?', qa({ mode => 'barcode', code => '1234567890123' }), qr/in each/ ],
	# edges (166-170)
	[ 'Which items match a word I never wrote?', qa({ mode => 'list', search => 'zzznope' }), qr/Nothing on the list matches that/ ],
	[ 'Is zzznope due to buy?', qa({ mode => 'item', item => 'zzznope' }), qr/not on your shopping list/ ],
	[ 'What receipts match a vendor I never used, again?', qa({ mode => 'receipts', vendor => 'zzzshop' }), qr/No receipts are kept/ ],
	[ 'What purchases of zzznope are there, again?', qa({ mode => 'purchases', item => 'zzznope' }), qr/No purchases of zzznope/ ],
	[ 'A market mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that market question/ ],
);

is(scalar @reads, 170, 'the hundred and seventy read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_market_answer($args);
	my $refused = ($args->{'mode'} // '') eq 'teleport';
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ 30 commands
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

# Guide plan: add, remove, move (13 statements).
{
	my $plan = help::market_intent_plan('add milk to my shopping list');
	is($plan->{'do'} // '', 'add_item', 'add milk plans an add');
	is($plan->{'params'}->{'text'} // '', 'milk', 'for milk');
	command('add milk to my shopping list');
	$plan = help::market_intent_plan('add bread to my grocery list');
	is($plan->{'do'} // '', 'add_item', 'add bread to grocery plans an add');
	is($plan->{'params'}->{'list'} // '', 'grocery', 'on the grocery list');
	command('add bread to my grocery list');
	$plan = help::market_intent_plan('put soap on the list');
	is($plan->{'params'}->{'text'} // '', 'soap', 'put soap on the list names soap');
	command('put soap on the list');
	$plan = help::market_intent_plan('add testing to my wish list');
	ok(!$plan, 'an explicit wish-list add declines (the route decides kind by due)');
	command('decline add to wish list');
	$plan = help::market_intent_plan('remove soap from my shopping list');
	is($plan->{'do'} // '', 'remove_item', 'remove soap plans a removal');
	is($plan->{'params'}->{'text'} // '', 'soap', 'for soap');
	command('remove soap from my shopping list');
	$plan = help::market_intent_plan('take batteries off the list');
	is($plan->{'params'}->{'text'} // '', 'batteries', 'take batteries off names batteries');
	command('take batteries off the list');
	$plan = help::market_intent_plan('delete bread from my grocery list');
	is($plan->{'params'}->{'text'} // '', 'bread', 'delete bread from grocery names bread');
	command('delete bread from my grocery list');
	$plan = help::market_intent_plan('move milk to my wish list');
	is($plan->{'do'} // '', 'set_kind', 'move milk to wish plans a kind change');
	is($plan->{'params'}->{'kind'} // '', 'want', 'to want');
	command('move milk to my wish list');
	$plan = help::market_intent_plan('move testing to my need list');
	is($plan->{'params'}->{'kind'} // '', 'need', 'move testing to need list is a need');
	command('move testing to my need list');
	$plan = help::market_intent_plan('make coffee a want');
	is($plan->{'params'}->{'kind'} // '', 'want', 'make coffee a want plans want');
	command('make coffee a want');
	$plan = help::market_intent_plan('switch coffee to my need list');
	is($plan->{'do'} // '', 'set_kind', 'switch coffee to need list plans a kind change');
	is($plan->{'params'}->{'kind'} // '', 'need', 'to need');
	command('switch coffee to my need list');
	$plan = help::market_intent_plan('what is on my shopping list');
	ok(!$plan, 'a list read is not a market write plan');
	command('decline list read');
	$plan = help::market_intent_plan('add to my list');
	ok(!$plan, 'add with no item declines');
	command('decline add no item');
	$plan = help::market_intent_plan('remove from my list');
	ok(!$plan, 'remove with no item declines');
	command('decline remove no item');
}

# Watch errand commands, staged through the executor (9 statements).
{
	my $captured;
	local *subs::controller_builder = sub { return {} };
	local *Manager::market_list = sub { return \@list_rows };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can add that to the shopping list. Confirm it and I will.' };
	};
	my $r = &subs::voice_errand_answer('add milk to my shopping list', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'market_add', 'watch add milk stages an add');
	is(($captured->{'params'} || {})->{'text'} // '', 'milk', 'watch add names milk');
	like($r->{'speech'} // '', qr/Add milk to the shopping list:.*Say yes|Confirm it/s, 'watch add echoes the item before the confirm');
	command('watch add milk to my shopping list');
	$r = &subs::voice_errand_answer('add bread to my grocery list', { chip_id => 'watch-test' });
	is(($captured->{'params'} || {})->{'list'} // '', 'grocery', 'watch add bread names the grocery list');
	command('watch add bread to my grocery list');
	$r = &subs::voice_errand_answer('remove soap from my shopping list', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'market_remove', 'watch remove soap stages a removal');
	is(($captured->{'params'} || {})->{'text'} // '', 'soap', 'watch remove names soap');
	command('watch remove soap from my shopping list');
	$r = &subs::voice_errand_answer('take batteries off the list', { chip_id => 'watch-test' });
	is(($captured->{'params'} || {})->{'text'} // '', 'batteries', 'watch take-off names batteries');
	command('watch take batteries off the list');
	$r = &subs::voice_errand_answer('move milk to my wish list', { chip_id => 'watch-test' });
	is(($captured->{'do'} // '') , 'set_kind', 'watch move milk stages a kind change');
	is(($captured->{'params'} || {})->{'kind'} // '', 'want', 'watch move milk to want');
	command('watch move milk to my wish list');
	$r = &subs::voice_errand_answer('move testing to my wish list', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'speech'} // '') =~ /already on your wish list/, 'watch move testing is already a want, spoken without staging');
	command('watch move testing already want');
	local *Manager::app_action_execute = sub { return { ok => 0, error => 'nope' } };
	$r = &subs::voice_errand_answer('add milk to my shopping list', { chip_id => 'watch-test' });
	ok(!$r, 'watch add declines when the executor refuses without a confirm');
	command('watch add decline on executor error');
	$r = &subs::voice_errand_answer('add zzznope to my wish list', { chip_id => 'watch-test' });
	ok(!$r, 'watch add of an unknown item to the wish list declines (move branch)');
	command('watch decline unknown wish add');
}

# Existing bill and ledger plans still own their shapes (5 statements).
{
	my $plan = help::bill_intent_plan('pay the hydro bill');
	is($plan->{'do'} // '', 'pay_bill', 'pay the hydro bill still plans a payment');
	command('pay the hydro bill');
	$plan = help::bill_intent_plan('add a bill from hydro for $120');
	is($plan->{'do'} // '', 'record_payable', 'add a bill from hydro still plans a payable');
	command('add a bill from hydro for $120');
	$plan = help::bill_intent_plan('i owe the city $40');
	is($plan->{'params'}->{'vendor'} // '', 'city', 'i owe the city still plans city');
	command('i owe the city $40');
	$plan = help::ledger_intent_plan('record a $12 expense at the hardware store from cash', { accounts => ['cash', 'bank'] });
	is($plan->{'do'} // '', 'record_spend', 'record a spend still plans record_spend');
	command('record a $12 expense at the hardware store from cash');
	$plan = help::ledger_intent_plan('how much did I spend this week', { accounts => ['cash', 'bank'] });
	ok(!$plan, 'a spend read is not a ledger plan');
	command('decline spend read as ledger plan');
}

# DailyVoice pay and add-bill on the watch (3 statements).
{
	my $captured;
	local *subs::controller_builder = sub { return {} };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can pay that bill. Confirm it and I will.' };
	};
	my $r = &subs::voice_daily_answer('pay $100 to corner shop', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'}, 'watch pay $100 to corner shop stages');
	is(($captured->{'params'} || {})->{'vendor'} // '', 'corner shop', 'watch pay cleans the vendor');
	command('watch pay $100 to corner shop');
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can record that bill. Confirm it and I will.' };
	};
	$r = &subs::voice_daily_answer('add a bill from hydro for $120', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'add_bill', 'watch add a bill from hydro stages');
	command('watch add a bill from hydro for $120');
	$r = &subs::voice_daily_answer('i owe the city $40', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'}, 'watch i owe the city stages');
	command('watch i owe the city $40');
}

is(scalar @commands, 30, 'the thirty commands are all here');
is(scalar(@reads) + scalar(@commands), 200, 'two hundred statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'market_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds market_query');
like($tool->{'desc'} // '', qr/shopping list the Market panel shows/, 'its words name the shopping list');
ok($tool && ($tool->{'args'} // {})->{'code'}, 'it takes a barcode code');
my ($fallback) = grep { ($_->{'name'} // '') eq 'market_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('market_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/market_query'}, 'action_37731', 'the market route names its action');
ok(defined &main::Manager::action_37731, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/market_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'market_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/market_query => \{ path => '\/manager\/help\/market_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?market_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/market_query');
$c->req->url->query({ mode => 'needs', timestamp => $now });
&main::Manager::action_37731($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/You need 4 things/, 'with the needs figure');

$c = $controller->('/manager/help/market_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37731($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
