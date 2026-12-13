# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideMarket.pm lib/JawnOS/Domain/ErrandVoice.pm
# covers:    the fast path for market questions: spoken and typed questions
#           about the shopping list settle without the model - what is on
#           the list, needs and wants, what is due to buy, one item's place,
#           counts, receipts, purchase history, cart, vendors, lists and
#           barcodes - in the watch funnel (voice_funnel_market_answer),
#           the Guide's deterministic rule and its learned fast path, while
#           balances, budget, duration and accounting shapes stay with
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
my ($fh, $dbfile) = tempfile('jawnos-marketfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text)');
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
setting('testing', 'budget', '5/week,2h/week,$40/week,3quantity/week,190weight');
setting('testing', 's_lock', 'on');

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
]));

my $appt_n = 0;
sub purchase {
	my ($item, $vendor, $total, $at) = @_;
	$appt_n++;
	$db->query(
		'insert into appointments (uuid, app, type, movement, timestamp, server_time, total, amount, item, vendor, account) values (?,?,?,?,?,?,?,?,?,?,?)',
		'mfp-buy-' . $appt_n, 'food', 'transaction', 'expense', $at, $at, $total, $total, $item, $vendor, 'cash',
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
		uuid => 'mfp-wh-' . $wh_n, kind => 'stock', type => '', movement => '', account => '',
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
w({ item => 'testingser', quantity => 6, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 1, 10) });
w({ item => 'testingser', quantity => -5, unit => 'each', place => 'garage', timestamp => ts(2026, 11, 6, 10) });
w({ item => 'testings', quantity => 8, unit => 'g', place => 'pantry', timestamp => ts(2026, 11, 1, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', account => 'cash', app => 'food', vendor => 'corner_shop', item => 'testing', total => -7, amount => -7, timestamp => ts(2026, 11, 5, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', account => 'bank', app => 'groceries', vendor => 'market', item => 'testing', total => -6.5, amount => -6.5, timestamp => ts(2026, 9, 10, 10) });
w({ kind => 'money', type => 'transaction', movement => 'expense', account => 'bank', app => 'groceries', vendor => 'market', item => 'email_test', total => -100, amount => -100, timestamp => ts(2026, 11, 2, 10) });

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ market, spoken
my @questions = (
	[ 'What is on my shopping list?', qr/On your shopping list \(10 items\): milk/ ],
	[ 'What do I need from the store?', qr/You need 4 things from the store/ ],
	[ 'What is on my wish list?', qr/Your wish list has 6 things/ ],
	[ 'What is due to buy?', qr/Due to buy: testingser.*due in 6 days/ ],
	[ 'Is milk on my list?', qr/^Milk is on your list as a need/ ],
	[ 'Is testingser due to buy?', qr/due in 6 days/ ],
	[ 'How many things are on my shopping list?', qr/Your shopping list has 10 items: 4 needed/ ],
	[ 'What receipts do I have?', qr/2 kept receipts: 2026-11-05 corner shop/ ],
	[ 'When did I last buy testing?', qr/Last bought testing on Nov 05, 2026 for \$7\.00 at corner shop/ ],
	[ 'What is in my cart?', qr/In your cart: email_test, email_tester\. Picked off: coffee/ ],
	[ 'Which vendors do I shop at?', qr/Vendors: corner shop, market/ ],
	[ 'What lists do I have?', qr/Lists: garage, house, food, gadgets/ ],
	[ 'What is barcode 1234567890123?', qr/Code 1234567890123 is testing \(food\) in each/ ],
	[ 'What is on my grocery list?', qr/Nothing on the list matches that/ ],
	[ 'What house list needs do I have?', qr/coffee \(need, list house, picked off\)/ ],
	[ 'Is testing in my cart?', qr/^Testing is on your list as a want/ ],
);
foreach my $case (@questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_market_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'market', "market fast path handles: $text");
	like($r->{'speech'} // '', $expect, "market fast path answers: $text");
}

foreach my $text (
	'How much money is available?',
	'What is my cash balance?',
	'How many hours of testing did I do three weeks ago?',
	'How is testing doing against its budget?',
	'Break my spending down by vendor this month.',
	'What is the weather today?',
	'Is zzznope on my list?',
) {
	my $r = eval { &subs::voice_funnel_market_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "market fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('What is on my shopping list?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'market', 'the chain hands the list question to market');
	like($r->{'speech'} // '', qr/On your shopping list/, 'through the whole funnel');
}
{
	my $r = eval { &subs::voice_funnel_fast('What do I need from the store?', { chip_id => $device }) };
	ok($r && $r->{'handled'}, 'the chain answers the needs question');
	ok(($r->{'kind'} // '') eq 'market' || ($r->{'kind'} // '') =~ /^market_/, 'as a market answer, not another panel');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market)$/, 'a money question is not claimed by the panels');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is on my shopping list?' }) };
	is($rule->{'action'} // '', 'market_query', 'the Guide rule routes the list question');
	is($rule->{'params'}->{'mode'} // '', 'list', 'as a list read');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the balance of my koho account?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'market_query', 'the Guide rule leaves the balance question to money');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How is testing doing against its budget this week?' }) };
	is($rule->{'action'} // '', 'budget_query', 'a budget question still routes to budget, not market');
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-mkt-1', ?, 'act', 'what is on my shopping list', 'On your shopping list (10 items): milk.', 'market_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What is on my shopping list?' }) };
	is($fast->{'action'} // '', 'market_query', 'a labelled market turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'list', 'with the mode the extractor settled');
}

done_testing();
