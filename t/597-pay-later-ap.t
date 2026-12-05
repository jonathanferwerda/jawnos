# tests-for: lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Manager/Part19.pm lib/JawnOS/Manager/Part32.pm lib/JawnOS/Controller/manager_budget2.pm lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Routes/manager_budget.pm perl/gb/06_movements_and_inputs.pl templates/budget_reconcile.html.ep public/js/manager/budget/01_reconcile_payables.js perl/help/topics_people.pl
# covers:    a Pay Later advance posts as cash against Accounts Payable, not
#            income; a principal payment reduces Accounts Payable, a fee is an
#            expense; the Payables screen counts an advance and its payment; the
#            Available input and Mark reviewed action are wired

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);
use Mojo::SQLite;

my $root = "$FindBin::Bin/..";
sub source { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my ($fh, $dbfile) = tempfile('jawnos-paylater-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, app_uuid text, account text, '
	. 'movement text, type text, amount real, total real, timestamp text, server_time text, '
	. 'ost text, source text, source_uuid text, item text, vendor text, currency text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, '
	. 'app text, project text, item text, model text, quantity real, unit text, amount real, '
	. 'tax real, aux real, total real, duration text, vendor text, manufacturer text, '
	. 'currency text, notes text, state text, warranty text, place text, data text, '
	. 'app_uuid text, source_uuid text, timestamp text, server_time text, ost text)');
$db->query('create table settings (uuid text, app text, device text, setting text, value text, '
	. 'subsetting text, server_time text, ost text, browser_tab_id text, seed text)');
$db->query('create table notifications (uuid text, timestamp text, message text, title text, '
	. 'tag text, key text, id integer, image text, server_time text, ost text, role text, app text)');
$db->query('create table ledger_accounts (uuid text, code text, name text, type text, normal text, '
	. 'app text, parent text, active text, server_time text, ost text)');
$db->query('create table journal (uuid text, entry_uuid text, timestamp text, account_code text, '
	. 'debit text, credit text, currency text, memo text, source_uuid text, source_kind text, '
	. 'app text, account text, server_time text, ost text)');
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

require JawnOS::Manager::Part19;
require JawnOS::Domain::Accounting;

my $now = &subs::rightNow();
my $day = 24 * 3600 * 1000;
$db->query("insert into settings (uuid,app,device,setting,value,server_time) values ('s-koho','koho','all','pos','account',?)", $now);
$db->query("insert into settings (uuid,app,device,setting,value,server_time) values ('s-pay','pay_later','all','construct_uuid','cu-pay',?)", $now);

# An advance, the principal paid against it, and its fee.
$db->query('insert into warehouse (uuid,kind,type,movement,account,app,vendor,item,total,amount,timestamp,server_time) '
	. 'values (?,?,?,?,?,?,?,?,?,?,?,?)', 'adv-1','money','transaction','advance','koho','koho','koho','pay_later',384.74,384.74,$now - 40*$day,$now);
$db->query('insert into warehouse (uuid,kind,type,movement,account,app,vendor,item,total,amount,source_uuid,timestamp,server_time) '
	. 'values (?,?,?,?,?,?,?,?,?,?,?,?,?)', 'pay-1','money','transaction','payment','koho','koho','koho','pay_later',-128.25,-128.25,'adv-1',$now - 30*$day,$now);
$db->query('insert into warehouse (uuid,kind,type,movement,account,app,vendor,item,total,amount,timestamp,server_time) '
	. 'values (?,?,?,?,?,?,?,?,?,?,?,?)', 'fee-1','money','transaction','expense','koho','pay_later','koho','pay_later_fee',-6.80,-6.80,$now - 30*$day,$now);

my $built = &subs::accounting_journal_rebuild();
ok($built && $built->{'lines'} > 0, 'the journal rebuilds with an advance');

my $bank = &subs::accounting_bank_account('koho');
my $ap = &subs::db_query("select code from ledger_accounts where code='2000'")->hash->{'code'};
is($ap, '2000', 'Accounts Payable is the 2000 liability account');

my $adv = &subs::db_query("select sum(cast(debit as real)) as d, sum(cast(credit as real)) as c from journal where source_uuid='adv-1'")->hash;
is($adv->{'d'}, 384.74, 'the advance debits the bank');
is($adv->{'c'}, 384.74, 'and credits Accounts Payable');
my $adv_ap = &subs::db_query("select cast(debit as real) as d, cast(credit as real) as c from journal where source_uuid='adv-1' and account_code='2000'")->hash;
is($adv_ap->{'c'}, 384.74, 'the advance is a liability, not income');

my $pay = &subs::db_query("select cast(debit as real) as d, cast(credit as real) as c from journal where source_uuid='pay-1' and account_code='2000'")->hash;
is($pay->{'d'}, 128.25, 'the principal payment debits Accounts Payable');
my $pay_bank = &subs::db_query("select cast(debit as real) as d, cast(credit as real) as c from journal where source_uuid='pay-1' and account_code=?", $bank)->hash;
is($pay_bank->{'c'}, 128.25, 'and credits the bank');

my $fee = &subs::db_query("select sum(cast(debit as real)) as d, sum(cast(credit as real)) as c from journal where source_uuid='fee-1'")->hash;
is($fee->{'d'}, 6.80, 'the fee is an expense');
is($fee->{'c'}, 6.80, 'and balances against the bank');

my $payables = &Manager::accounting_payables($now);
is($payables->{'count'}, 1, 'the advance is on the Payables screen');
is($payables->{'rows'}->[0]->{'movement'}, 'advance', 'named as an advance');
is($payables->{'rows'}->[0]->{'balance'}, 256.49, 'with the principal paid against it');
is(&Manager::accounting_open_payables($now), 256.49, 'and the runway owes the same figure');

# UI and route wiring.
like(source('templates/budget_reconcile.html.ep'), qr/id="budget_reconcile_available"/,
	'the review offers an available figure');
like(source('templates/budget_reconcile.html.ep'), qr/data-minimum=/,
	'the available figure carries the account minimum');
like(source('templates/budget_reconcile.html.ep'), qr/added to the account minimum/,
	'and says it is added to the minimum');
like(source('public/js/manager/budget/01_reconcile_payables.js'), qr/data-minimum/,
	'the available figure is combined with the minimum');
like(source('templates/budget_reconcile.html.ep'), qr/id="budget_reconcile_mark"/,
	'and a Mark reviewed action');
like(source('public/js/manager/budget/01_reconcile_payables.js'), qr{watch/mark},
	'the mark action posts to its route');
like(source('lib/JawnOS/Routes/manager_budget.pm'), qr{/manager/budget/watch/mark},
	'the mark route exists');
like(source('perl/gb/06_movements_and_inputs.pl'), qr/advance => \{\}/,
	'the transaction form offers Advance');

done_testing();
