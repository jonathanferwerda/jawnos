# tests-for: lib/JawnOS/Manager/Part18.pm templates/budget_reconcile.html.ep public/js/manager/budget/01_reconcile_payables.js
# covers:    A bank line the file itself calls a transfer (a Type column, Libro's
#            "E-TRANSFER", an OFX XFER) starts on Transfer rather than the
#            movement select's first option (Expense), even before a counterpart
#            is found. Recording a new transfer writes both ends, one out of the
#            reconciled account and one into the account the person names, so the
#            two balances move together; a transfer whose other end is already in
#            the ledger writes only the missing end.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);
use Mojo::SQLite;
use Time::Local qw(timelocal);

# A throwaway database, never the live one. The reconcile reads and writes the
# real tables, so the test drives the real functions against a copy.
my ($fh, $dbfile) = tempfile('jawnos-reconcile-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, app_uuid text, account text, '
	. 'movement text, type text, amount real, total real, timestamp text, server_time text, '
	. 'ost text, source text, source_uuid text, item text, vendor text, currency text, data text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, '
	. 'app text, project text, item text, model text, quantity real, unit text, amount real, '
	. 'tax real, aux real, total real, duration text, vendor text, manufacturer text, '
	. 'currency text, notes text, state text, warranty text, place text, data text, '
	. 'app_uuid text, source_uuid text, timestamp text, server_time text, ost text)');
$db->query('create table settings (uuid text, app text, device text, setting text, value text, ' . 'subsetting text, server_time text, ost text, browser_tab_id text, seed text)');
$db->query('create table cache (app text, device text, context text, subcontext text, data text, uuid text, warranty text)');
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

require JawnOS::Manager::Part18;

my $day = 24 * 3600 * 1000;
my $t   = &subs::rightNow() - 5 * $day;

sub reset_db {
	$db->query('delete from warehouse');
	$db->query('delete from appointments');
	$db->query('delete from settings');
}
sub add_warehouse {
	my (%r) = @_;
	$db->query('insert into warehouse (uuid,kind,type,movement,account,app,total,amount,timestamp,item,vendor,source_uuid) '
		. 'values (?,?,?,?,?,?,?,?,?,?,?,?)',
		$r{'uuid'} || ('w-' . rand()), 'money', 'transaction', $r{'movement'} || 'expense',
		$r{'account'}, $r{'app'} || '', $r{'total'}, $r{'total'}, $r{'timestamp'} . '',
		$r{'item'} || '', $r{'vendor'} || '', $r{'source_uuid'} || '');
}
sub line {
	my (%r) = @_;
	return { timestamp => $r{'timestamp'}, amount => $r{'amount'},
		description => $r{'description'}, type => ($r{'type'} || '') };
}
# Pre-seed the construct id so the appointment write does not reach for the
# settings writer on this throwaway database.
sub seed_app {
	my ($app) = @_;
	$db->query("insert into settings (uuid,app,device,setting,value,server_time) values (?,?,'all','construct_uuid',?,?)",
		's-' . $app, $app, 'cu-' . $app, time * 1000);
}
sub seed_accounts {
	seed_app($_) for qw/libro_chequing koho e-transfer coffee/;
	$db->query("insert into settings (uuid,app,device,setting,value,server_time) values ('pos-koho','koho','all','pos','account',?)", time * 1000);
}

# --- the file's own word for a transfer ------------------------------------
my $csv = "Date,Description,Type,Amount\n"
	. "01/10/2026,E-TRANSFER TO KOHO,Transfer,-100.00\n"
	. "02/10/2026,COFFEE SHOP,Purchase,-5.00\n";
my ($lines) = Manager::bank_statement_parse_csv($csv, 'dmy');
is(scalar @{$lines}, 2, 'both csv rows parse');
is($lines->[0]->{'type'}, 'Transfer', 'the type column is carried on the line');
ok(Manager::bank_line_transfer_like($lines->[0]), 'a Transfer line is transfer-like');
ok(!Manager::bank_line_transfer_like($lines->[1]), 'a Purchase line is not');
ok(Manager::bank_line_transfer_like({ description => 'E-TRANSFER TO MOM' }),
	'Libro\'s e-transfer description is transfer-like');
ok(Manager::bank_line_transfer_like({ description => 'INTERAC E TRANSFER' }),
	'an interac e transfer is transfer-like');
ok(!Manager::bank_line_transfer_like({ description => 'TRANSFERWISE PAYMENT' }),
	'transferwise is a payment, not a transfer');
ok(Manager::bank_line_transfer_like({ type => 'XFER' }), 'an OFX XFER type is transfer-like');

# --- classification: counterpart, file type, plain expense ----------------
reset_db();
add_warehouse(uuid => 'k-1', account => 'koho', movement => 'transfer', app => 'e-transfer', total => 100, timestamp => $t);

my $with_counterpart = Manager::bank_reconcile_result('libro_chequing',
	[ line(timestamp => $t, amount => -100, description => 'E-TRANSFER FROM KOHO') ],
	'libro.csv', undef, undef, undef);
my ($cp) = @{$with_counterpart->{'lines'}};
is($cp->{'movement'}, 'transfer', 'an opposite leg on another account makes the line a transfer');
is($cp->{'counterpart'}->{'account'}, 'koho', 'and names the account it came from');
is($cp->{'app_default'}, 'e-transfer', 'a transfer whose other leg is in the ledger keeps the transfer label, not the other account');

my $typed = Manager::bank_reconcile_result('libro_chequing',
	[ line(timestamp => $t, amount => -50, description => 'SAVINGS MOVE', type => 'Transfer') ],
	'libro.csv', undef, undef, undef);
is($typed->{'lines'}->[0]->{'movement'}, 'transfer', 'a file type of Transfer is not turned into an expense');
is($typed->{'lines'}->[0]->{'app_default'}, 'e-transfer', 'and takes the label the house files transfers under');

my $plain = Manager::bank_reconcile_result('libro_chequing',
	[ line(timestamp => $t, amount => -5, description => 'COFFEE SHOP') ],
	'libro.csv', undef, undef, undef);
is($plain->{'lines'}->[0]->{'movement'}, 'expense', 'a plain purchase is still an expense');

# --- recording a new transfer writes both ends -----------------------------
reset_db();
seed_accounts();
my $result = Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => -75, timestamp => $t, movement => 'transfer',
	  app => 'e-transfer', to_account => 'koho', description => 'E-TRANSFER TO KOHO' }
]);
my $legs = $db->query("select account, movement, total, source_uuid, uuid from warehouse where kind='money' order by account")->hashes;
is(scalar @{$legs}, 2, 'a new transfer writes two ledger legs');
my ($libro) = grep { $_->{'account'} eq 'libro_chequing' } @{$legs};
my ($koho)  = grep { $_->{'account'} eq 'koho' } @{$legs};
is($libro->{'total'}, -75, 'the reconciled account loses the money');
is($koho->{'total'}, 75, 'and the named account gains it');
is($libro->{'movement'}, 'transfer', 'both legs are transfers');
is($koho->{'movement'}, 'transfer', 'including the far end');
is($libro->{'source_uuid'}, $koho->{'uuid'}, 'the legs point at one another');
is($koho->{'source_uuid'}, $libro->{'uuid'}, 'in both directions');

# --- a transfer already recorded on the other end is not doubled -----------
reset_db();
seed_accounts();
add_warehouse(uuid => 'k-2', account => 'koho', movement => 'transfer', app => 'e-transfer', total => 60, timestamp => $t);
Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => -60, timestamp => $t, movement => 'transfer',
	  app => 'e-transfer', to_account => 'koho', description => 'E-TRANSFER FROM KOHO' }
]);
my $after = $db->query("select account, total, source_uuid from warehouse where kind='money' order by account")->hashes;
is(scalar @{$after}, 2, 'the missing end is added and the existing end is left alone');
my ($new_libro) = grep { $_->{'account'} eq 'libro_chequing' } @{$after};
is($new_libro->{'total'}, -60, 'the missing leg carries the statement amount');

# --- an expense still writes one leg --------------------------------------
reset_db();
seed_accounts();
Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => -12, timestamp => $t, movement => 'expense',
	  app => 'coffee', description => 'COFFEE SHOP' }
]);
my $expenses = $db->query("select account, movement, total from warehouse where kind='money'")->hashes;
is(scalar @{$expenses}, 1, 'an expense is one move');
is($expenses->[0]->{'movement'}, 'expense', 'and stays an expense');
is($expenses->[0]->{'total'}, -12, 'with its amount');

# --- a lumped e-transfer splits into the transfer and its service charge ---
reset_db();
my $lumped = Manager::bank_reconcile_result('libro_chequing',
	[ { timestamp => $t, amount => -6.00, type => 'Transfer',
	    description => 'e-Transfer - Out, Koho including Service Charge of $-1.50', service_charge => 1.50 } ],
	'Libro.screen', undef, undef, undef);
my $split_line = $lumped->{'lines'}->[0];
is($split_line->{'movement'}, 'transfer', 'a lumped e-transfer stays a transfer');
is($split_line->{'principal_amount'}, -4.50, 'its principal is the transfer amount (6.00 less the 1.50 service charge)');
is($split_line->{'fee_amount'}, -1.50, 'and the service charge is carried as a separate fee');

reset_db();
add_warehouse(uuid => 'k-3', account => 'koho', movement => 'transfer', app => 'e-transfer', total => 4.50, timestamp => $t);
my $paired = Manager::bank_reconcile_result('libro_chequing',
	[ { timestamp => $t, amount => -6.00, type => 'Transfer',
	    description => 'e-Transfer - Out, Koho including Service Charge of $-1.50', service_charge => 1.50 } ],
	'Libro.screen', undef, undef, undef);
is($paired->{'lines'}->[0]->{'counterpart'}->{'account'}, 'koho',
	'the lumped line pairs with the other account leg at the principal amount');

reset_db();
seed_accounts();
Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => -6.00, principal_amount => -4.50, fee_amount => -1.50,
	  timestamp => $t, movement => 'transfer', app => 'e-transfer',
	  vendor => 'e-Transfer - Out, Koho including Service Charge of $-1.50',
	  description => 'e-Transfer - Out, Koho including Service Charge of $-1.50' }
]);
my $split_rows = $db->query("select account, movement, total, vendor, app from warehouse where kind='money' order by movement, total")->hashes;
is(scalar @{$split_rows}, 2, 'the lumped transfer writes the transfer and the fee as two moves');
my ($book_transfer) = grep { $_->{'movement'} eq 'transfer' } @{$split_rows};
my ($book_fee) = grep { $_->{'movement'} eq 'expense' } @{$split_rows};
is($book_transfer->{'total'}, -4.50, 'the transfer carries the principal, not the lumped amount');
is($book_fee->{'total'}, -1.50, 'the service charge is its own expense');
is($book_fee->{'app'}, 'e-transfer', 'the fee is filed under the transfer label');
my $bank_vendor = &subs::unformat_name('libro_chequing');
$bank_vendor =~ s/_.*$//;
is($book_fee->{'vendor'}, $bank_vendor, 'the fee is filed under the bank that charged it');

reset_db();
seed_accounts();
add_warehouse(uuid => 'k-4', account => 'koho', movement => 'transfer', app => 'e-transfer', total => 4.50, timestamp => $t);
Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => -6.00, principal_amount => -4.50, fee_amount => -1.50,
	  timestamp => $t, movement => 'transfer', app => 'e-transfer',
	  vendor => 'e-Transfer - Out, Koho including Service Charge of $-1.50',
	  description => 'e-Transfer - Out, Koho including Service Charge of $-1.50' }
]);
my $linked = $db->query("select account, movement, total, source_uuid, uuid from warehouse where kind='money' order by movement")->hashes;
is(scalar @{$linked}, 3, 'the existing far leg is linked and the fee added');
my ($far_leg) = grep { $_->{'account'} eq 'koho' } @{$linked};
my ($near_leg) = grep { $_->{'account'} eq 'libro_chequing' && $_->{'movement'} eq 'transfer' } @{$linked};
is($near_leg->{'total'}, -4.50, 'the near leg is the principal');
is($near_leg->{'source_uuid'}, $far_leg->{'uuid'}, 'the near leg links to the far leg');

# --- the browser carries the split through to the writer --------------------
my $tpl = read_file('templates/budget_reconcile.html.ep');
like($tpl, qr/principal_amount=/, 'the reconcile row carries the principal amount');
like($tpl, qr/fee_amount=/, 'and the service charge');
my $js = read_file('public/js/manager/budget/01_reconcile_payables.js');
like($js, qr/principal_amount: row\.attr\('principal_amount'\)/, 'the browser sends the principal to the writer');
like($js, qr/fee_amount: row\.attr\('fee_amount'\)/, 'the browser sends the fee to the writer');

# --- merchant memory matches the vendor or the item, and files child apps ---
reset_db();
seed_accounts();
seed_app($_) for qw/ontario_works county_of_lambton basic_shelter/;
$db->query("insert into settings (uuid,app,device,setting,value,server_time) values (?,?,?, ?,?,?)", 'ow-ri', 'ontario_works', 'all', 'record_item', 'on', time * 1000);
$db->query("insert into settings (uuid,app,device,setting,value,server_time) values (?,?,?, ?,?,?)", 'ow-rv', 'ontario_works', 'all', 'record_vendor', 'on', time * 1000);
add_warehouse(uuid => 'ow-old', account => 'libro_chequing', movement => 'income', app => 'ontario_works', total => 333, timestamp => $t - 40 * $day, item => 'basic_shelter', vendor => 'county_of_lambton');
my $memory = Manager::bank_merchant_memory();
my $by_vendor = Manager::bank_merchant_lookup($memory, 'Pre-Authorized Credit; LAMBTON CMSM', 'income');
is($by_vendor->{'app'}, 'ontario_works', 'a vendor word matches the merchant memory app');
is($by_vendor->{'vendor'}, 'county_of_lambton', 'and keeps the recorded vendor');
is($by_vendor->{'item'}, 'basic_shelter', 'and the recorded item child app');
my $by_item = Manager::bank_merchant_lookup($memory, 'Basic Shelter', 'income');
is($by_item->{'app'}, 'ontario_works', 'a line that names the item still matches the memory');
is($by_item->{'item'}, 'basic_shelter', 'and files that item child app');
ok(!Manager::bank_merchant_lookup($memory, 'Service Fee', 'income'), 'generic banking words do not match a merchant');
my $ow_result = Manager::bank_reconcile_result('libro_chequing',
	[ line(timestamp => $t, amount => 333, description => 'Pre-Authorized Credit; LAMBTON CMSM') ],
	'Libro.screen', undef, undef, undef);
my $ow_line = $ow_result->{'lines'}->[0];
is($ow_line->{'suggested_app'}, 'ontario_works', 'the reconcile line suggests ontario_works');
is($ow_line->{'app_default'}, 'ontario_works', 'and starts on that app');
is($ow_line->{'suggested_vendor'}, 'county_of_lambton', 'with the county vendor');
is($ow_line->{'suggested_item'}, 'basic_shelter', 'and the basic_shelter item');
Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => 333, timestamp => $t, movement => 'income',
	  app => 'ontario_works', vendor => 'county_of_lambton', item => 'basic_shelter',
	  description => 'Pre-Authorized Credit; LAMBTON CMSM' }
]);
my $filed = $db->query("select uuid,app,type,movement,total,source_uuid from appointments order by app")->hashes;
is(scalar @{$filed}, 3, 'recording writes the transaction and its two child apps');
my ($ow_main) = grep { $_->{'type'} eq 'transaction' } @{$filed};
my ($ow_item) = grep { $_->{'app'} eq 'basic_shelter' } @{$filed};
my ($ow_vendor) = grep { $_->{'app'} eq 'county_of_lambton' } @{$filed};
is($ow_main->{'app'}, 'ontario_works', 'the transaction is filed under ontario_works');
ok($ow_item && $ow_item->{'source_uuid'} eq $ow_main->{'uuid'}, 'the basic_shelter child app rides on the transaction');
ok($ow_vendor && $ow_vendor->{'source_uuid'} eq $ow_main->{'uuid'}, 'the vendor child app rides on the transaction');
is($ow_item->{'type'}, 'sale', 'an income child is a sale');
is($ow_item->{'total'}, 333, 'the child carries the amount');

# --- a date-only line reconciled on its own day takes the recorded time ----
reset_db();
seed_accounts();
my @now = localtime(int(&subs::rightNow() / 1000));
my $today_noon = timelocal(0, 0, 12, $now[3], $now[4], $now[5]) * 1000;
my $before_record = &subs::rightNow();
Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => -12, timestamp => $today_noon, movement => 'expense',
	  app => 'coffee', description => 'COFFEE SHOP' }
]);
my ($today_row) = @{ $db->query("select timestamp from warehouse where kind='money'")->hashes };
ok(abs(($today_row->{'timestamp'} || 0) - $before_record) < 10000,
	'a same-day date-only line is stamped with the recording time, not noon');
reset_db();
seed_accounts();
my $yesterday_noon = $today_noon - 24 * 3600 * 1000;
Manager::budget_reconcile_apply('libro_chequing', undef, undef, [
	{ action => 'record', amount => -12, timestamp => $yesterday_noon, movement => 'expense',
	  app => 'coffee', description => 'COFFEE SHOP' }
]);
my ($old_row) = @{ $db->query("select timestamp from warehouse where kind='money'")->hashes };
is(($old_row->{'timestamp'} || 0) + 0, $yesterday_noon,
	'a date-only line from another day keeps its noon default');

done_testing();
