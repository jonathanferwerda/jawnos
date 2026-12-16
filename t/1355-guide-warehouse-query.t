# tests-for: lib/JawnOS/Domain/GuideWarehouse.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    the Guide's warehouse_query tool: one hundred questions about
#           the shelf and money ledger the Warehouse app shows - on hand by
#           item and place, the Levels grouping (search, place, under),
#           days-left readings, restock plans against packaging, what is
#           running low, anchored account balances, places, shelf lives and
#           expiry, an item's history, recent movements, purchases at a
#           vendor by period and arrivals. Plus declaration, route,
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
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-whquery-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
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
my $now    = ts(2026, 11, 7, 12, 0, 0);   # a Saturday
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting, $value, $app, $device, 'set-' . $set_n, $now);
}
setting('testing', 'unit', 'g');
my $packs = '{"bag":{"name":"bag","quantity":10},"crate":{"name":"crate","quantity":100,"expires":"3w","default_place":"pantry"}}';
setting('testing', 'app_packaging', $packs);
setting('testing', 'packaging', $packs);
setting('testingser', 'unit', 'each');
setting('email_test', 'unit', 'ml');
setting('email_tester', 'unit', 'each');
setting('testings', 'unit', 'g');
setting('testings', 'packaging', '{"tin":{"name":"tin","quantity":1,"expires":"1w"}}');

my $row_n = 0;
sub w {
	my ($fields) = @_;
	$row_n++;
	my %row = (
		uuid => 'wh-' . $row_n, kind => 'stock', type => '', movement => '', account => '', app => '',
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

# testing: 1200 g in the pantry, 300 g in the garage; one usage row that is
# history, not stock.
w({ item => 'testing', quantity => 1000, unit => 'g', place => 'pantry', timestamp => ts(2026, 10, 1, 10) });
w({ item => 'testing', quantity => -200, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 5, 10), data => '{"reason":"used for dinner"}' });
w({ item => 'testing', quantity => 500, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 6, 10) });
w({ item => 'testing', quantity => -100, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 7, 10) });
w({ item => 'testing', quantity => 300, unit => 'g', place => 'garage', timestamp => ts(2026, 10, 20, 10) });
w({ kind => 'usage', item => 'testing', quantity => -50, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 6, 11) });
# testingser: 1 each left in the garage, drawn 5 in the last 30 days (low).
w({ item => 'testingser', quantity => 6, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 1, 10) });
w({ item => 'testingser', quantity => -5, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 6, 10) });
# email_test: 80 ml in the pantry, a comfortable 120 days at recent draw.
w({ item => 'email_test', quantity => 100, unit => 'ml', place => 'pantry', timestamp => ts(2026, 9, 1, 10) });
w({ item => 'email_test', quantity => -20, unit => 'ml', place => 'pantry', timestamp => ts(2026, 11, 6, 10) });
# email_tester: half an each left after drawing 9.5 in 30 days (urgent).
w({ item => 'email_tester', quantity => 10, unit => 'each', place => 'pantry', timestamp => ts(2026, 11, 1, 10) });
w({ item => 'email_tester', quantity => -9.5, unit => 'each', place => 'pantry', timestamp => ts(2026, 11, 6, 10) });
# testings: 10 g stocked five weeks ago on a one-week shelf life (expired),
# never drawn since.
w({ item => 'testings', quantity => 10, unit => 'g', place => 'pantry', timestamp => ts(2026, 10, 1, 10) });
# money: purchases at two vendors, one income row that is not a purchase.
w({ kind => 'money', type => 'transaction', movement => 'expense', vendor => 'corner shop', account => 'cash', app => 'testing', item => 'testing', total => -25.5, timestamp => ts(2026, 11, 5, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', vendor => 'corner shop', account => 'cash', app => 'testingser', item => 'testingser', total => -10, timestamp => ts(2026, 10, 15, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', vendor => 'corner shop', account => 'cash', app => '', item => '', total => -4.5, timestamp => ts(2026, 11, 7, 9) });
w({ kind => 'money', type => 'transaction', movement => 'expense', vendor => 'market', account => 'bank', app => 'email_test', item => 'email_test', total => -100, timestamp => ts(2026, 11, 2, 10) });
w({ kind => 'money', type => 'transaction', movement => 'income', vendor => 'corner shop', account => 'cash', app => '', item => '', total => 500, timestamp => ts(2026, 11, 3, 10) });
# anchored balances: cash CAD 200 + 25 + a legacy 20, bank USD 75.
w({ kind => 'inventory', account => 'cash', currency => 'CAD', unit => 'CAD', quantity => 200, timestamp => ts(2026, 11, 1, 10) });
w({ kind => 'inventory', account => 'cash', currency => 'CAD', unit => 'CAD', quantity => 25, timestamp => ts(2026, 11, 2, 10) });
w({ kind => '', type => 'inventory', account => 'cash', currency => 'CAD', unit => 'CAD', quantity => 20, timestamp => ts(2026, 11, 3, 10) });
w({ kind => 'inventory', account => 'bank', currency => 'USD', unit => 'USD', quantity => 75, timestamp => ts(2026, 11, 1, 10) });

# ------------------------------------------------------------ the hundred questions
sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @vectors = (
	# on hand (1-12)
	[ 'How much testing is on hand?', qa({ mode => 'on_hand', item => 'testing' }), qr/Testing: 1500 g on hand/ ],
	[ 'How much testing is in the pantry?', qa({ mode => 'on_hand', item => 'testing', place => 'pantry' }), qr/Testing at pantry: 1200 g on hand/ ],
	[ 'How much testing is in the garage?', qa({ mode => 'on_hand', item => 'testing', place => 'garage' }), qr/Testing at garage: 300 g on hand/ ],
	[ 'How much testingser is on hand?', qa({ mode => 'on_hand', item => 'testingser' }), qr/Testingser: 1 each on hand/ ],
	[ 'How much email_test is on hand?', qa({ mode => 'on_hand', item => 'email_test' }), qr/80 ml on hand/ ],
	[ 'How much email_tester is on hand?', qa({ mode => 'on_hand', item => 'email_tester' }), qr/0\.5 each on hand/ ],
	[ 'How much testings is on hand?', qa({ mode => 'on_hand', item => 'testings' }), qr/Testings: 10 g on hand/ ],
	[ 'How much testingser is in the pantry?', qa({ mode => 'on_hand', item => 'testingser', place => 'pantry' }), qr/has nothing on the shelf at pantry/ ],
	[ 'How much testings is in the garage?', qa({ mode => 'on_hand', item => 'testings', place => 'garage' }), qr/has nothing on the shelf at garage/ ],
	[ 'How much email test is on hand? (in their words)', qa({ mode => 'on_hand', item => 'email test' }), qr/80 ml on hand/ ],
	[ 'How much testingser is in the garage?', qa({ mode => 'on_hand', item => 'testingser', place => 'garage' }), qr/Testingser at garage: 1 each on hand/ ],
	[ 'How much email_test is in the pantry?', qa({ mode => 'on_hand', item => 'email_test', place => 'pantry' }), qr/at pantry: 80 ml on hand/ ],
	# the shelf levels (13-24)
	[ 'What is on the shelf?', qa({ mode => 'levels' }), qr/On the shelf: 6 entries across 5 items/ ],
	[ 'What is on the shelf in the pantry?', qa({ mode => 'levels', place => 'pantry' }), qr/pantry: Testing 1200 g/ ],
	[ 'Show me the testings on the shelf.', qa({ mode => 'levels', search => 'testings' }), qr/Testings 10 g/ ],
	[ 'How many shelf entries match testings? (testingser contains the word too)', qa({ mode => 'levels', search => 'testings' }), qr/2 entries across 2 items/ ],
	[ 'What is in the garage?', qa({ mode => 'levels', place => 'garage' }), qr/garage: Testingser 1 each/ ],
	[ 'How much testing is in the garage, from the shelf list?', qa({ mode => 'levels', place => 'garage' }), qr/garage: Testing 300 g/ ],
	[ 'Which shelf entries are below 2?', qa({ mode => 'levels', under => 2 }), qr/2 entries across 2 items/ ],
	[ 'What is below 2 on the shelf?', qa({ mode => 'levels', under => 2 }), qr/Testingser 1 each.*Email Tester 0\.5 each/s ],
	[ 'What is below 1 on the shelf?', qa({ mode => 'levels', under => 1 }), qr/1 entry across 1 item/ ],
	[ 'What is below 0.4 on the shelf?', qa({ mode => 'levels', under => 0.4 }), qr/Nothing on the shelf matches that/ ],
	[ 'Show me everything email on the shelf.', qa({ mode => 'levels', search => 'email' }), qr/Email Test 80 ml.*Email Tester 0\.5 each/s ],
	[ 'How many pantry entries are there?', qa({ mode => 'levels', place => 'pantry' }), qr/4 entries across 4 items/ ],
	# days left (25-32)
	[ 'How long will the testing last?', qa({ mode => 'days', item => 'testing' }), qr/150 days left/ ],
	[ 'What has testing taken in and given out?', qa({ mode => 'days', item => 'testing' }), qr/1800 g in, 300 g out/ ],
	[ 'How long will the testingser last?', qa({ mode => 'days', item => 'testingser' }), qr/6 days left, low/ ],
	[ 'How long will the email_tester last?', qa({ mode => 'days', item => 'email_tester' }), qr/1\.6 days left, urgent/ ],
	[ 'How long will the email_test last?', qa({ mode => 'days', item => 'email_test' }), qr/120 days left/ ],
	[ 'How long will the testings last?', qa({ mode => 'days', item => 'testings' }), qr/no recent draw/ ],
	[ 'How much testing was drawn in the last thirty days?', qa({ mode => 'days', item => 'testing' }), qr/300 g drawn in the last 30 days/ ],
	[ 'How much email_tester is on hand, from its days reading?', qa({ mode => 'days', item => 'email_tester' }), qr/0\.5 each on hand/ ],
	# restock (33-40)
	[ 'How much testing should I buy to reach 2000?', qa({ mode => 'restock', item => 'testing', target => 2000 }), qr/buy 5 crate \(500 g\)/ ],
	[ 'How much testing should I buy to reach 1600?', qa({ mode => 'restock', item => 'testing', target => 1600 }), qr/buy 1 crate \(100 g\)/ ],
	[ 'Do I need more testing to reach 1500?', qa({ mode => 'restock', item => 'testing', target => 1500 }), qr/no need to buy to reach 1500 g/ ],
	[ 'Do I need more testing to reach 1000?', qa({ mode => 'restock', item => 'testing', target => 1000 }), qr/no need to buy to reach 1000 g/ ],
	[ 'How much testingser should I buy to reach 10?', qa({ mode => 'restock', item => 'testingser', target => 10 }), qr/buy 9 each/ ],
	[ 'Do I need more testingser to reach 1?', qa({ mode => 'restock', item => 'testingser', target => 1 }), qr/no need to buy/ ],
	[ 'How much email_test should I buy to reach 100?', qa({ mode => 'restock', item => 'email_test', target => 100 }), qr/buy 20 each \(20 ml\)/ ],
	[ 'How much email_tester should I buy to reach 5?', qa({ mode => 'restock', item => 'email_tester', target => 5 }), qr/buy 4\.5 each/ ],
	# running low (41-45)
	[ 'What is running low?', qa({ mode => 'low' }), qr/2 items running low: Email Tester \(urgent/ ],
	[ 'Is testingser running low?', qa({ mode => 'low' }), qr/Testingser \(low, 6 days left\)/ ],
	[ 'Is email_tester running low?', qa({ mode => 'low' }), qr/Email Tester \(urgent, 1\.6 days left\)/ ],
	[ 'What is running low, soonest first?', qa({ mode => 'low' }), qr/Email Tester \(urgent.*Testingser \(low/s ],
	[ 'Was anything running low in mid-October?', qa({ mode => 'low', timestamp => ts(2026, 10, 15, 12) }), qr/Nothing is running low/ ],
	# anchored accounts (46-49)
	[ 'What account balances are anchored?', qa({ mode => 'accounts' }), qr/2 anchored account balances/ ],
	[ 'How much cash is anchored?', qa({ mode => 'accounts' }), qr/cash 245 CAD/ ],
	[ 'How much is in the bank account, anchored?', qa({ mode => 'accounts' }), qr/bank 75 USD/ ],
	[ 'Which accounts hold anchored balances?', qa({ mode => 'accounts' }), qr/anchored account balances: (cash|bank)/ ],
	# places (50-54)
	[ 'Where is stock kept?', qa({ mode => 'places' }), qr/Stock is kept at: garage \(2 items\), pantry \(4 items\)/ ],
	[ 'What places hold stock?', qa({ mode => 'places' }), qr/garage \(2 items\)/ ],
	[ 'How many items are in the pantry?', qa({ mode => 'places' }), qr/pantry \(4 items\)/ ],
	[ 'Is anything kept in the garage?', qa({ mode => 'places' }), qr/garage/ ],
	[ 'Is anything kept in the pantry?', qa({ mode => 'places' }), qr/pantry/ ],
	# shelf lives and expiry (55-60)
	[ 'What has passed its shelf life?', qa({ mode => 'expiry' }), qr/1 item past its shelf life: Testings/ ],
	[ 'Is anything on the shelf expired?', qa({ mode => 'expiry' }), qr/past its shelf life: Testings/ ],
	[ 'What is the shelf life of testing, and is it still good?', qa({ mode => 'expiry', item => 'testing' }), qr/keeps 3w.*still in date/s ],
	[ 'Is the testings still in date?', qa({ mode => 'expiry', item => 'testings' }), qr/past its shelf life/ ],
	[ 'Does email_test have a shelf life?', qa({ mode => 'expiry', item => 'email_test' }), qr/no shelf life declared/ ],
	[ 'Does testingser have a shelf life?', qa({ mode => 'expiry', item => 'testingser' }), qr/no shelf life declared/ ],
	# an item's history (61-68)
	[ 'When did testing first move?', qa({ mode => 'history', item => 'testing' }), qr/first moved Thursday, October 01, 2026/ ],
	[ 'When did testing last move?', qa({ mode => 'history', item => 'testing' }), qr/last moved Saturday, November 07, 2026 at 10:00 AM/ ],
	[ 'What has testing taken in and given out all along?', qa({ mode => 'history', item => 'testing' }), qr/g 1800 in, 300 out/ ],
	[ 'When did testingser first and last move?', qa({ mode => 'history', item => 'testingser' }), qr/first moved Sunday, November 01, 2026.*last moved Friday, November 06, 2026/s ],
	[ 'What has testingser taken in and given out?', qa({ mode => 'history', item => 'testingser' }), qr/each 6 in, 5 out/ ],
	[ 'When did email_test last move?', qa({ mode => 'history', item => 'email_test' }), qr/last moved Friday, November 06, 2026/ ],
	[ 'When did testings move, first and last?', qa({ mode => 'history', item => 'testings' }), qr/October 01, 2026.*October 01, 2026/s ],
	[ 'What is email_tester history?', qa({ mode => 'history', item => 'email_tester' }), qr/first moved Sunday, November 01.*each 10 in, 9\.5 out/s ],
	# recent movements (69-80)
	[ 'What moved most recently?', qa({ mode => 'moves', count => 1 }), qr/Recent movements: Nov 07 10:00 AM Testing -100 g/ ],
	[ 'Show the last two movements.', qa({ mode => 'moves', count => 2 }), qr/Testing -100 g.*cash -\$4\.50/s ],
	[ 'What are the last two testing movements?', qa({ mode => 'moves', item => 'testing', count => 2 }), qr/Testing -100 g.*used 50 g/s ],
	[ 'What are the testingser movements?', qa({ mode => 'moves', item => 'testingser' }), qr/Testingser -5 each.*Testingser 6 each/s ],
	[ 'What moved in the garage?', qa({ mode => 'moves', place => 'garage' }), qr/garage/ ],
	[ 'What did email_tester do lately?', qa({ mode => 'moves', search => 'email_tester' }), qr/Email Tester -9\.5 each.*Email Tester 10 each/s ],
	[ 'What cash movements were there?', qa({ mode => 'moves', search => 'cash' }), qr/cash -\$4\.50/s ],
	[ 'What did testing do in the garage?', qa({ mode => 'moves', item => 'testing', place => 'garage' }), qr/Testing 300 g at garage/ ],
	[ 'What moved lately, five of them?', qa({ mode => 'moves', count => 5 }), qr/Nov 07 10:00 AM Testing -100 g/ ],
	[ 'What did email_test do lately?', qa({ mode => 'moves', item => 'email_test' }), qr/Email Test -20 ml.*Email Test 100 ml/s ],
	[ 'Show me a long movement history.', qa({ mode => 'moves', count => 50 }), qr/Testings 10 g/ ],
	[ 'What movements match zzznope?', qa({ mode => 'moves', search => 'zzznope' }), qr/No recent movements match that/ ],
	# purchases at a vendor (81-88)
	[ 'What did I buy at the corner shop this month?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'this month' }), qr/At Corner Shop this month: 2 purchases totaling \$30\.00 \(Testing\)/ ],
	[ 'What did I buy at the corner shop last month?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'last month' }), qr/At Corner Shop last month: 1 purchase totaling \$10\.00/ ],
	[ 'What have I spent at the corner shop this year?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'this year' }), qr/3 purchases totaling \$40\.00/ ],
	[ 'What did I buy at the corner shop today?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'today' }), qr/1 purchase totaling \$4\.50/ ],
	[ 'What did I buy at the corner shop yesterday?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'yesterday' }), qr/0 purchases totaling \$0\.00/ ],
	[ 'What did I buy at the market this month?', qa({ mode => 'purchases', vendor => 'market', period => 'this month' }), qr/At Market this month: 1 purchase totaling \$100\.00/ ],
	[ 'What did I buy at a shop that has none of my money?', qa({ mode => 'purchases', vendor => 'nowhere shop', period => 'this month' }), qr/0 purchases totaling \$0\.00/ ],
	[ 'What did I buy at the corner shop last week?', qa({ mode => 'purchases', vendor => 'corner shop', period => 'last week' }), qr/At Corner Shop last week: 0 purchases/ ],
	# arrivals (89-95)
	[ 'What arrived this week?', qa({ mode => 'arrivals', period => 'this week' }), qr/Arrived this week: .*Testing 500 g at pantry/ ],
	[ 'What arrived last month?', qa({ mode => 'arrivals', period => 'last month' }), qr/Arrived last month: Testing 1000 g at pantry.*Testing 300 g at garage/s ],
	[ 'What arrived today?', qa({ mode => 'arrivals', period => 'today' }), qr/Nothing arrived today/ ],
	[ 'What arrived yesterday?', qa({ mode => 'arrivals', period => 'yesterday' }), qr/Arrived yesterday: Testing 500 g/ ],
	[ 'What email_test arrived this month?', qa({ mode => 'arrivals', period => 'this month', item => 'email_test' }), qr/Nothing arrived this month/ ],
	[ 'What testing arrived this month?', qa({ mode => 'arrivals', period => 'this month', item => 'testing' }), qr/Testing 500 g/ ],
	[ 'What arrived three weeks ago?', qa({ mode => 'arrivals', period => 'three weeks ago' }), qr/Nothing arrived 3 weeks ago/ ],
	# edges (96-100)
	[ 'How much is on hand, item not named.', qa({ mode => 'on_hand' }), qr/Name the item/ ],
	[ 'Restock testing, target not named.', qa({ mode => 'restock', item => 'testing' }), qr/Name the target/ ],
	[ 'Purchases, vendor not named.', qa({ mode => 'purchases', period => 'this month' }), qr/Name the vendor/ ],
	[ 'A warehouse mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that warehouse question/ ],
	[ 'Shelf entries matching zzznope.', qa({ mode => 'levels', search => 'zzznope' }), qr/Nothing on/ ],
);

is(scalar @vectors, 100, 'the hundred warehouse questions are all here');
foreach my $vector (@vectors) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_warehouse_answer($args);
	my $refused = !length($args->{'item'} // '') && ($args->{'mode'} // '') eq 'on_hand'
		|| (($args->{'mode'} // '') eq 'restock' && !length($args->{'target'} // ''))
		|| (($args->{'mode'} // '') eq 'purchases' && !length($args->{'vendor'} // ''))
		|| ($args->{'mode'} // '') eq 'teleport';
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'warehouse_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds warehouse_query');
like($tool->{'desc'} // '', qr/shelf and money ledger/, 'its words name the shelf and ledger');
ok($tool && ($tool->{'args'} // {})->{'vendor'}, 'it takes a vendor');
my ($fallback) = grep { ($_->{'name'} // '') eq 'warehouse_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 100, 'the registry now holds 100 tools');
is(eval { &subs::voice_verb_group('warehouse_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/warehouse_query'}, 'action_37728', 'the warehouse route names its action');
ok(defined &main::Manager::action_37728, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/warehouse_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'warehouse_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/warehouse_query => \{ path => '\/manager\/help\/warehouse_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?warehouse_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/warehouse_query');
$c->req->url->query({ mode => 'on_hand', item => 'testing', timestamp => $now });
&main::Manager::action_37728($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/1500 g on hand/, 'with the shelf figure');

$c = $controller->('/manager/help/warehouse_query');
$c->req->url->query({ mode => 'on_hand' });
&main::Manager::action_37728($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'a call with no item is an error, not a guess');
like($body->{'error'} // '', qr/Name the item/, 'and says what is missing');

done_testing();
