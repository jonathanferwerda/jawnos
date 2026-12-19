# tests-for: lib/JawnOS/Domain/Web.pm lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Domain/Appointment2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_transaction2.pm lib/JawnOS/Manager/Part07.pm lib/JawnOS/Manager/Part14.pm lib/JawnOS/Controller/manager_configure3.pm lib/JawnOS/Domain/UsualWrite.pm templates/apps/appointment_stats.html.ep public/js/manager/transaction.js public/js/manager/transaction/01_record_crypto.js perl/gb/05_abilities_and_studio.pl perl/help/topics_functions.pl perl/help/topics_business.pl perl/help/topics_features.pl
# covers:    the signed quantity rule (buy +, sell -, refund inverse of money),
#            the transaction form's sign normalization, umbrella stock items
#            (vape -> product shelves), the calibrated mL/hour rate shown per
#            period in the bottom line, umbrella FIFO consumption, and the
#            historical sign and vape stock/usage backfills.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
use RepoSource;

my $root = repo_root();

# --------------------------------------------------------------- the rule
is(subs::transaction_quantity_signed('expense', '30'), '30', 'a purchase gains a positive quantity');
is(subs::transaction_quantity_signed('expense', '-20.00'), '20.00', 'a stale negative purchase quantity flips positive');
is(subs::transaction_quantity_signed('income', '30'), '-30', 'a sale carries a negative quantity');
is(subs::transaction_quantity_signed('income', '-30'), '-30', 'a sale already negative stays negative');
is(subs::transaction_quantity_signed('refund', '30', 'in'), '-30', 'refunding an expense takes goods back out');
is(subs::transaction_quantity_signed('refund', '30', 'out'), '30', 'refunding an income brings goods back in');
is(subs::transaction_quantity_signed('refund', '-12', ''), '-12', 'a refund with no direction keeps its sign');
is(subs::transaction_quantity_signed('expense', '30mL'), '30mL', 'a quantity with its unit keeps the unit');
is(subs::transaction_quantity_signed('expense', ''), '', 'a blank quantity is left alone');

# --------------------------------------------------------------- the form
my $js   = js_source('public/js/manager/transaction.js');
my $part = read_file("$root/public/js/manager/transaction/01_record_crypto.js");
like($js, qr/if \(input\.hasClass\('quantity'\)\)/, 'the sign helper dispatches quantity separately from money');
like($js, qr/transactionSignNormalize/, 'the normalizer stays one entry point');
like($js, qr/\.purchase_details \.quantity/, 'quantity changes are normalized with the money fields');
like($js, qr/Math\.abs\(numeral\(quantity_in\.val\(\) \|\| 1\)\.value\(\)\)/,
	'the quantity magnitude, not its sign, multiplies the line');
like($part, qr/quantity_value = Math\.abs\(numeral\(quantity\.val\(\)\)\.value\(\)\)/,
	'tax and totes arithmetic uses the quantity magnitude');

# ------------------------------------------------------ the statistics shelf
my ($fh, $dbfile) = tempfile('jawnos-vape-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (app text, timestamp text, stop_timestamp text, type text, duration text, total text, measures text, server_time text, uuid text, movement text, quantity text, data text, item text, unit text, refund_direction text, refund_of text)');
$db->query('create table warehouse (item text, unit text, quantity text, kind text, type text, account text, timestamp text, server_time text, uuid text, place text, app_uuid text, data text, model text, options text, project text, warranty text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(), database => $dbfile, db => $db, dbh => $db->dbh,
	sql => $sql, pid => $$, dev => $st[0], ino => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };
my $device = &subs::device_setter();
my $now = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);
sub setv {
	my ($app, $key, $value) = @_;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$key, $value, $app, $device, "set-$app-$key-" . int(rand(1e9)), $now);
}
sub stock {
	my ($item, $qty, $at, $uuid, $kind, $account) = @_;
	$db->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp, place, app_uuid, uuid, server_time) values (?,?,?,?,?,?,?,?,?,?,?)',
		$item, 'mL', $qty, ($kind || 'stock'), 'stock', ($account || ''), $at, 'home', ($uuid || ''), ($uuid || ''), $now);
}
sub appt_row {
	my ($app, $at, $ms, $type, $uuid, $movement, $qty, $data, $stop_at) = @_;
	$db->query('insert into appointments (app, timestamp, stop_timestamp, type, duration, total, measures, server_time, uuid, movement, quantity, data) values (?,?,?,?,?,?,?,?,?,?,?,?)',
		$app, $at, $stop_at, $type, ($ms ? -$ms : 0), 0, undef, $now, $uuid, $movement, $qty, $data);
}

setv('vape', 'unit', 'mL');
setv('vape', 'stock_items', encode_json([ 'stlth', 'geek_bar' ]));
setv('vape', 'stock_movement', 'consume');
stock('stlth', 30, ts(2026, 10, 28, 10), 'buy-1');
stock('geek_bar', 20, ts(2026, 10, 29, 10), 'buy-2');
stock('geek_bar', 10, ts(2026, 10, 30, 10), 'buy-3', 'stock', 'cash');
stock('stlth', -10, ts(2026, 11, 7, 10), 'stop-today');
appt_row('vape', ts(2026, 11, 7, 10), 7200000, 'stop', 'stop-today', undef, '', undef, ts(2026, 11, 7, 12));
appt_row('vape', ts(2026, 11, 6, 10), 10800000, 'stop', 'stop-yest', undef, '', undef, ts(2026, 11, 6, 13));

my $stats = &subs::appointment_statistics_for('vape', $now);
is(scalar @{ $stats->{'inventory'}->{'units'} }, 1, 'the umbrella shelves merge into one unit reading');
my $unit = $stats->{'inventory'}->{'units'}->[0];
is($unit->{'in'}, 60, 'the umbrella counts the supply of both shelves, including an account-tagged stock row');
is($unit->{'out'}, 10, 'and the draw from either shelf');
is($unit->{'on_hand'}, 50, 'leaving the combined level on hand');
my %p = map { $_->{'key'} => $_ } @{ $stats->{'periods'} };
my ($group) = @{ $stats->{'inventory'}->{'periods'} };
my %ip = map { $_->{'key'} => $_ } @{ $group->{'rows'} };
is($ip{'today'}->{'out'}, 10, 'today holds the draw from the umbrella shelf');
cmp_ok(abs($ip{'today'}->{'rate'} - 5), '<', 1e-9, 'today rate is the draw over the time the app ran');
is($ip{'today'}->{'rate'}, $ip{'today'}->{'out'} / 2, 'two hours of use at ten mL makes five mL/h');
cmp_ok(abs($ip{'week'}->{'rate'} - $ip{'week'}->{'out'} / 5), '<', 1e-9,
	'a period with five hours and the same draw reads the rate over its own time');

my $auto = &subs::usage_rate_for('vape', $now);
cmp_ok(abs($auto->{'value'} - 12), '<', 1e-9, 'auto rate reads the last year of supply over session time');
setv('vape', 'usage_rate', '2.9 mL/h');
my $stored = &subs::usage_rate_for('vape', $now);
is($stored->{'source'}, 'setting', 'a stored usage rate wins over the auto reading');
cmp_ok(abs($stored->{'value'} - 2.9), '<', 1e-9, 'and keeps its number');

# umbrella consumption: oldest shelf first
&subs::warehouse_app_consume({ app => 'vape', quantity => 35, unit => 'mL', timestamp => $now, app_uuid => 'stop-consume' });
my $rows = $db->query("select item, quantity, app_uuid from warehouse where app_uuid = 'stop-consume' order by cast(quantity as real) desc")->hashes;
is(scalar @{$rows}, 2, 'umbrella consumption drains two shelves when one is short');
my %drew = map { ($_->{'item'} => $_->{'quantity'} + 0) } @{$rows};
is($drew{'stlth'}, -20, 'the oldest shelf gives what it has');
is($drew{'geek_bar'}, -15, 'the next shelf covers the rest');

# --------------------------------------------------- transaction sign backfill
{
	my ($fh2, $dbfile2) = tempfile('jawnos-txsign-XXXXXX', TMPDIR => 1, UNLINK => 1);
	close $fh2;
	my $sql2 = Mojo::SQLite->new('sqlite:' . $dbfile2);
	my $db2 = $sql2->db;
	$db2->query('create table appointments (app text, timestamp text, stop_timestamp text, type text, duration text, total text, measures text, server_time text, uuid text, movement text, quantity text, data text, item text, unit text, refund_direction text, refund_of text)');
	$db2->query('create table warehouse (item text, unit text, quantity text, kind text, type text, account text, timestamp text, server_time text, uuid text, place text, app_uuid text, data text, model text, options text, project text, warranty text, ost text)');
	$db2->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
	my @st2 = stat($dbfile2);
	$gb::database_holder = {
		server_time => &subs::rightNow(), database => $dbfile2, db => $db2, dbh => $db2->dbh,
		sql => $sql2, pid => $$, dev => $st2[0], ino => $st2[1],
	};
	my $bad = encode_json({ expense => { totals => { quantity => '-20.00' }, l1 => { item => 'widget', quantity => '-20.00', unit => 'mL' } } });
	my $sale = encode_json({ income => { totals => {}, l1 => { quantity => '30', unit => 'mL' } } });
	$db2->query('insert into appointments (app, timestamp, type, movement, quantity, data, uuid) values (?,?,?,?,?,?,?)', 'shop', $now, 'transaction', 'expense', '-20.00', $bad, 'tx-bad');
	$db2->query('insert into appointments (app, timestamp, type, movement, quantity, data, uuid) values (?,?,?,?,?,?,?)', 'shop', $now, 'transaction', 'income', '30', $sale, 'tx-sale');
	$db2->query('insert into warehouse (item, quantity, kind, uuid, app_uuid, data) values (?,?,?,?,?,?)', 'widget', '-20', 'stock', 's-tx-bad', 'tx-bad', '{}');
	$db2->query('insert into warehouse (item, quantity, kind, uuid, app_uuid, data) values (?,?,?,?,?,?)', 'widget', '-20.00', 'money', 'tx-bad', 'tx-bad', $bad);
	$db2->query('insert into warehouse (item, quantity, kind, uuid, app_uuid, data) values (?,?,?,?,?,?)', 'widget', '30', 'money', 'tx-sale', 'tx-sale', $sale);
	&subs::backfills()->{'transaction_quantity_sign_v1'}->();
	my $e = $db2->query("select quantity, data from appointments where uuid='tx-bad'")->hash;
	is($e->{'quantity'}, '20.00', 'the backfill turns a negative expense quantity positive');
	is(decode_json($e->{'data'})->{'expense'}->{'l1'}->{'quantity'}, '20.00', 'and fixes the line inside its data');
	my $i = $db2->query("select quantity from appointments where uuid='tx-sale'")->hash;
	is($i->{'quantity'}, '-30', 'the backfill turns a sale quantity negative');
	is($db2->query("select quantity from warehouse where uuid='tx-bad' and kind='money'")->hash->{'quantity'}, '20.00',
		'the money mirror shares the corrected purchase quantity');
	is($db2->query("select quantity from warehouse where uuid='s-tx-bad' and kind='stock'")->hash->{'quantity'}, '20',
		'a purchase stock row written backwards is put back positive');
	is($db2->query("select quantity from warehouse where uuid='tx-sale' and kind='money'")->hash->{'quantity'}, '-30',
		'the money mirror shares the corrected sale quantity');
}

# ------------------------------------------------ vape stock/usage backfill
{
	my ($fh3, $dbfile3) = tempfile('jawnos-vapebackfill-XXXXXX', TMPDIR => 1, UNLINK => 1);
	close $fh3;
	my $sql3 = Mojo::SQLite->new('sqlite:' . $dbfile3);
	my $db3 = $sql3->db;
	$db3->query('create table appointments (app text, timestamp text, stop_timestamp text, type text, duration text, total text, measures text, server_time text, uuid text, movement text, quantity text, data text, item text, unit text, refund_direction text, refund_of text)');
	$db3->query('create table warehouse (item text, unit text, quantity text, kind text, type text, account text, timestamp text, server_time text, uuid text, place text, app_uuid text, data text, model text, options text, project text, warranty text, ost text)');
	$db3->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
	my @st3 = stat($dbfile3);
	$gb::database_holder = {
		server_time => &subs::rightNow(), database => $dbfile3, db => $db3, dbh => $db3->dbh,
		sql => $sql3, pid => $$, dev => $st3[0], ino => $st3[1],
	};
	my $doc = encode_json({ expense => { totals => {}, l1 => { item => 'Stlth', quantity => '30', unit => 'mL' } } });
	$db3->query('insert into appointments (app, timestamp, type, movement, quantity, data, item, unit, uuid) values (?,?,?,?,?,?,?,?,?)',
		'vape', ts(2026, 10, 1, 10), 'transaction', 'expense', '30', $doc, 'Stlth', 'mL', 'tx-vape');
	$db3->query('insert into appointments (app, timestamp, stop_timestamp, type, duration, uuid) values (?,?,?,?,?,?)',
		'vape', ts(2026, 11, 6, 10), ts(2026, 11, 6, 12), 'stop', -7200000, 'stop-vape');
	local *subs::warehouse_place_for = sub { return 'home' };
	local *subs::current_place = sub { return 'home' };
	local *subs::warranty_device = sub { return $device };
	&subs::backfills()->{'vape_stock_usage_v1'}->();
	my $all = $db3->query("select quantity, kind, app_uuid from warehouse where app_uuid='tx-vape' or app_uuid='stop-vape' order by cast(quantity as real) desc")->hashes;
	is(scalar @{$all}, 2, 'the backfill writes one purchase and one consumption row');
	is($all->[0]->{'quantity'} + 0, 30, 'the historical purchase goes onto the shelf');
	is($all->[1]->{'quantity'} + 0, -30, 'the two-hour session draws the rate from the shelf');
	my $rate = $db3->query("select value from settings where app='vape' and setting='usage_rate'")->hash;
	is($rate->{'value'}, '15.0000 mL', 'the rate is calibrated from the year of supply and time and stored');
	is($db3->query("select value from settings where app='vape' and setting='stock_movement'")->hash->{'value'}, 'consume',
		'the backfill turns vape consumption on');
	like($db3->query("select value from settings where app='vape' and setting='stock_items'")->hash->{'value'},
		qr/"stlth"/, 'and records the umbrella shelves');
	# The recalibration backfill ignores the stored rate, counts an account-tagged
	# stock row, and writes the corrected figure back.
	$db3->query('create table backfills (name text, server_time text)');
	my $tnow = ts(2026, 11, 7, 12);
	$db3->query("update settings set value='1.0000 mL' where app='vape' and setting='usage_rate'");
	$db3->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp, place, app_uuid, uuid, server_time, ost) values (?,?,?,?,?,?,?,?,?,?,?,?)',
		'stlth', 'mL', '10', 'stock', 'stock', 'cash', $tnow, 'home', 'old-buy', 'old-buy', $tnow, $tnow);
	&subs::backfills()->{'vape_usage_rate_recompute_v1'}->();
	is($db3->query("select value from settings where app='vape' and setting='usage_rate'")->hash->{'value'},
		'20.0000 mL', 'the recalibration backfill counts the account-tagged stock and stores the corrected rate');
	# A concurrent first run wrote the same source rows more than once; the
	# dedupe backfill keeps one copy and v2 recalculates the final rate.
	$db3->query("insert into warehouse (item, unit, quantity, kind, type, account, timestamp, server_time, uuid, place, app_uuid, data, ost) select item, unit, quantity, kind, type, account, timestamp, server_time, uuid || '-dup', place, app_uuid, data, ost from warehouse where app_uuid in ('tx-vape','stop-vape')");
	is($db3->query("select count(*) c from warehouse where app_uuid in ('tx-vape','stop-vape')")->hash->{'c'}, 4,
		'the fixture has duplicated source rows before dedupe');
	&subs::backfills()->{'vape_backfill_dedupe_v1'}->();
	is($db3->query("select count(*) c from warehouse where app_uuid in ('tx-vape','stop-vape')")->hash->{'c'}, 2,
		'the dedupe backfill keeps one row per source identity');
	is($db3->query("select round(sum(cast(quantity as real)),1) q from warehouse where app_uuid in ('tx-vape','stop-vape')")->hash->{'q'} + 0, 0,
		'and the shelf balance returns to its single-run value');
	$db3->query("update settings set value='1.0000 mL' where app='vape' and setting='usage_rate'");
	&subs::backfills()->{'vape_usage_rate_recompute_v2'}->();
	is($db3->query("select value from settings where app='vape' and setting='usage_rate'")->hash->{'value'},
		'20.0000 mL', 'the final recompute restores the correct rate after dedupe');
}

# ------------------------------------------ slth merge and 1 -> 20/30 repair
{
	my ($fh4, $dbfile4) = tempfile('jawnos-vape-repair-XXXXXX', TMPDIR => 1, UNLINK => 1);
	close $fh4;
	my $sql4 = Mojo::SQLite->new('sqlite:' . $dbfile4);
	my $db4 = $sql4->db;
	$db4->query('create table appointments (app text, timestamp text, stop_timestamp text, type text, duration text, total text, measures text, server_time text, uuid text, movement text, quantity text, data text, item text, unit text, refund_direction text, refund_of text, source_uuid text)');
	$db4->query('create table warehouse (item text, unit text, quantity text, kind text, type text, account text, timestamp text, server_time text, uuid text, place text, app_uuid text, data text, model text, options text, project text, warranty text, ost text)');
	$db4->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
	my @st4 = stat($dbfile4);
	$gb::database_holder = {
		server_time => &subs::rightNow(), database => $dbfile4, db => $db4, dbh => $db4->dbh,
		sql => $sql4, pid => $$, dev => $st4[0], ino => $st4[1],
	};
	my $tx = sub {
		my ($uuid, $qty, $unit, $total, $item, $doc, $source) = @_;
		$db4->query('insert into appointments (app, timestamp, type, movement, quantity, unit, total, item, data, uuid, source_uuid, server_time) values (?,?,?,?,?,?,?,?,?,?,?,?)',
			'vape', $now, 'transaction', 'expense', $qty, $unit, $total, $item, $doc, $uuid, $source, $now);
	};
	my $line = sub {
		my ($it, $q, $u) = @_;
		return encode_json({ expense => { totals => {}, l1 => { item => $it, quantity => $q, unit => $u } } });
	};
	$db4->query('insert into settings (app, setting, value, device, uuid, server_time) values (?,?,?,?,?,?)',
		'vape', 'stock_items', encode_json([ 'slth', 'stlth', 'geek_bar' ]), $device, 'set-stock-items', $now);
	$tx->('tx-top', '1', 'mL', -40.67, '', $line->('oxbar', '20', 'mL'), '');
	$tx->('tx-slth', '1', 'mL', -49.72, '', $line->('Slth', '1', 'mL'), '');
	$tx->('tx-blank', '1', 'mL', -11.3, '', encode_json({ expense => { totals => {}, l1 => { quantity => '1', unit => 'mL' } } }), '');
	$tx->('tx-geek', '1', 'mL', -56, '', $line->('Geek Bar', '1', 'mL'), '');
	$tx->('tx-titan', '1', 'mL', -52, '', $line->('Stlth Titan', '1', 'stlth_titan'), '');
	$tx->('tx-old', '30', 'mL', -50, 'slth', encode_json({ expense => { totals => {}, l1 => { item => 'Slth', quantity => '30', unit => 'mL' } } }), '');
	$db4->query('insert into appointments (app, timestamp, type, quantity, unit, source_uuid, uuid, server_time) values (?,?,?,?,?,?,?,?)',
		'slth', $now, 'purchase', '1', 'mL', 'tx-slth', 'child-slth', $now);
	my $stock4 = sub {
		my ($item, $qty, $uuid, $data) = @_;
		$db4->query('insert into warehouse (item, unit, quantity, kind, type, account, timestamp, server_time, uuid, place, app_uuid, data, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?)',
			$item, 'mL', $qty, 'stock', 'stock', '', $now, $now, "s-$uuid", 'home', $uuid, $data, $now);
	};
	my $money4 = sub {
		my ($uuid, $qty, $doc) = @_;
		$db4->query('insert into warehouse (item, unit, quantity, kind, type, timestamp, server_time, uuid, app_uuid, data) values (?,?,?,?,?,?,?,?,?,?)',
			'', 'mL', $qty, 'money', 'transaction', $now, $now, $uuid, $uuid, $doc);
	};
	$stock4->('slth', '1', 'tx-slth', '{"reason":"expense"}');
	$stock4->('geek_bar', '1', 'tx-geek', '{"reason":"expense"}');
	$stock4->('oxbar', '20', 'tx-top', '{"reason":"expense"}');
	$money4->($_->[0], $_->[1], $_->[2]) for (
		[ 'tx-top', '1', '' ],
		[ 'tx-slth', '1', $line->('Slth', '1', 'mL') ],
		[ 'tx-geek', '1', $line->('Geek Bar', '1', 'mL') ],
		[ 'tx-titan', '1', $line->('Stlth Titan', '1', 'stlth_titan') ],
	);
	local *subs::warehouse_place_for = sub { return 'home' };
	local *subs::current_place = sub { return 'home' };
	local *subs::warranty_device = sub { return $device };
	&subs::backfills()->{'vape_merge_slth_v1'}->();
	is($db4->query("select count(*) c from warehouse where lower(item)='slth'")->hash->{'c'}, 0,
		'the merge moves every slth warehouse row to stlth');
	is($db4->query("select count(*) c from warehouse where item='stlth'")->hash->{'c'}, 1,
		'and leaves one stlth shelf row instead of two spellings');
	is(decode_json($db4->query("select data from appointments where uuid='tx-slth'")->hash->{'data'})->{'expense'}->{'l1'}->{'item'}, 'Stlth',
		'the transaction line item is renamed Stlth');
	is($db4->query("select item from appointments where uuid='tx-old'")->hash->{'item'}, 'stlth',
		'a top-level slth item is renamed stlth');
	is($db4->query("select app from appointments where uuid='child-slth'")->hash->{'app'}, 'stlth',
		'the child purchase row follows the merge');
	my $items = decode_json($db4->query("select value from settings where app='vape' and setting='stock_items'")->hash->{'value'});
	is_deeply($items, [ 'stlth', 'geek_bar' ], 'the umbrella list is deduped to one stlth');

	&subs::backfills()->{'vape_quantity_one_repair_v1'}->();
	is($db4->query("select quantity from appointments where uuid='tx-top'")->hash->{'quantity'}, '20',
		'a top-level 1 takes the real 20 from its line');
	is($db4->query("select quantity from appointments where uuid='tx-slth'")->hash->{'quantity'}, '30',
		'the Slth 1 mL purchase becomes 30 mL');
	is(decode_json($db4->query("select data from appointments where uuid='tx-slth'")->hash->{'data'})->{'expense'}->{'l1'}->{'quantity'}, '30',
		'and its line follows');
	is($db4->query("select quantity from appointments where uuid='tx-blank'")->hash->{'quantity'}, '20',
		'the cheap blank 1 mL purchase becomes 20 mL');
	is($db4->query("select quantity from appointments where uuid='tx-geek'")->hash->{'quantity'}, '30',
		'a Geek Bar 1 mL purchase becomes 30 mL');
	is($db4->query("select quantity from appointments where uuid='tx-titan'")->hash->{'quantity'}, '30',
		'a Stlth Titan 1 mL purchase becomes 30 mL');
	is($db4->query("select unit from appointments where uuid='tx-titan'")->hash->{'unit'}, 'mL',
		'and its junk unit is fixed to mL');
	is(decode_json($db4->query("select data from appointments where uuid='tx-titan'")->hash->{'data'})->{'expense'}->{'l1'}->{'unit'}, 'mL',
		'including the line unit');
	is($db4->query("select quantity from warehouse where item='stlth' and kind='stock'")->hash->{'quantity'} + 0, 30,
		'the slth shelf row now holds 30 mL');
	is($db4->query("select quantity from warehouse where item='geek_bar' and kind='stock'")->hash->{'quantity'} + 0, 30,
		'the geek_bar shelf row now holds 30 mL');
	is($db4->query("select quantity from warehouse where item='stlth_titan' and kind='stock'")->hash->{'quantity'} + 0, 30,
		'a shelf row is created for the repaired Stlth Titan purchase');
	is($db4->query("select quantity from warehouse where kind='money' and uuid='tx-top'")->hash->{'quantity'}, '20',
		'the money mirror carries the repaired quantity');
	is($db4->query("select quantity from appointments where uuid='child-slth'")->hash->{'quantity'}, '30',
		'the child purchase quantity is repaired too');
}

# ------------------------------------------------------------- the help
my $help_business = read_file("$root/perl/help/topics_business.pl");
my $help_functions = read_file("$root/perl/help/topics_functions.pl");
my $help_features = read_file("$root/perl/help/topics_features.pl");
like($help_functions, qr/Quantity follows the goods instead of the money/, 'the transactions topic explains the quantity sign');
like($help_business, qr/umbrella app that draws from several shelves/, 'the warehouse topic explains Stock Items');
like($help_business, qr/Usage Rate/, 'and the derived usage rate');
like($help_features, qr/Rate column giving the out divided by the time/, 'the bottom-line topic explains the Rate column');

done_testing();
