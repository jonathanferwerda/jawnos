# tests-for: lib/JawnOS/Controller/manager_budget2.pm lib/JawnOS/Controller/manager_transaction.pm lib/JawnOS/Controller/manager_transaction2.pm perl/gb/app_actions.jawncode perl/gb/09_voice_actions_house.pl perl/gb/app_actions_generated.pl t/fixtures/jawncode-app-actions.json
# covers:    Paying an open bill or advance by uuid and date (settle writes a
#            payment row named by payment_uuid/bill_uuid); the vendor settle
#            path still chooses the oldest open bill; the pay route also
#            returns its payment_uuid; a transfer's response uuid is the
#            persisted source leg and can be read back by transaction
#            information; transaction/information falls back to a warehouse
#            money row, and an appointment without data is not autovivified;
#            the budget_pay_bill action declares uuid/date and verifies the
#            payment uuid through transaction_information.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Date::Parse qw(str2time);
use File::Temp qw(tempfile);
use JSON::PP ();
use Mojo::SQLite;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part01.pm';
require 'JawnOS/Manager/Part07.pm';
require 'JawnOS/Manager/Part18.pm';
require 'JawnOS/Manager/Part19.pm';
require 'JawnOS/Controller/manager_budget2.pm';
require 'JawnOS/Controller/manager_transaction.pm';
require 'JawnOS/Controller/manager_transaction2.pm';

package FakeRouteController;
sub new {
	my ($class, $params) = @_;
	return bless { params => $params || {}, out => undef }, $class;
}
sub param { my ($s, $k) = @_; return $s->{'params'}{$k} }
sub render {
	my ($s, %how) = @_;
	$s->{'out'} = exists $how{'json'} ? $how{'json'} : $how{'text'};
	return;
}
sub render_to_string { my ($s, %how) = @_; return '' }
sub session { my ($s, $k) = @_; return undef }
package main;

my $NOW = 1_800_000_000_000;

# A self-contained ledger and appointment table set, so the routes run against
# a real SQLite database without depending on the sandbox seed's column set.
my ($fh, $dbfile) = tempfile('jawnos-budget-pay-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table appointments (uuid text, app text, app_uuid text, account text, project text, '
	. 'movement text, type text, amount real, total real, tax real, aux real, timestamp text, '
	. 'server_time text, ost text, source text, source_uuid text, item text, vendor text, '
	. 'currency text, data text, notes text, state text, warranty text, duration text, '
	. 'has_tax text, has_totes text, unit text, quantity text, model text, manufacturer text, '
	. 'taxes text, tax_exemption text, aux_description text, status text, seen text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, '
	. 'app text, project text, item text, model text, quantity real, unit text, amount real, '
	. 'tax real, aux real, total real, duration text, vendor text, manufacturer text, '
	. 'currency text, notes text, state text, warranty text, place text, data text, '
	. 'app_uuid text, source_uuid text, timestamp text, server_time text, ost text)');
$db->query('create table settings (uuid text, app text, device text, setting text, value text, '
	. 'subsetting text, server_time text, ost text, browser_tab_id text, seed text)');
$db->query('create table model (uuid text, name text, price real, tax real, aux real, quantity real)');
$db->query('create table people (uuid text, app text)');
$db->query('create table cache (app text, device text, context text, subcontext text, data text, uuid text, warranty text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => $NOW,
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

local *subs::rightNow = sub { $NOW };
local *Manager::payable_schedule_run = sub { 0 };
local *Manager::notification_payable_autobook = sub { 0 };

sub call_action {
	my ($handler, %params) = @_;
	my $c = FakeRouteController->new({ %params });
	no strict 'refs';
	&{$handler}($c);
	return $c->{'out'} || {};
}

my @cleanup_warehouse;
my @cleanup_appointments;

# ------------------------------------------- settle a chosen bill by uuid
my $bill_uuid = 't2042-bill-uuid';
push @cleanup_warehouse, $bill_uuid;
&subs::db_insert('warehouse', {
	kind => 'money', type => 'transaction', movement => 'payable',
	account => 'accounts_payable', app => 'hydro2042', vendor => 'hydro2042',
	item => 'water', amount => 120, tax => 0, total => 120, currency => 'CAD',
	uuid => $bill_uuid, timestamp => $NOW - 5 * 86400000, server_time => $NOW,
});

my $date_text = '2026-12-10';
my $date_ts = (str2time($date_text) || 0) * 1000;
my $settled = call_action('Manager::action_22115',
	uuid => $bill_uuid, account => 'chequing', date => $date_text);
is($settled->{'ok'}, 1, 'settling a bill by uuid answers ok');
is($settled->{'uuid'}, $bill_uuid, 'the response keeps uuid as the bill uuid for compatibility');
is($settled->{'bill_uuid'}, $bill_uuid, 'and names bill_uuid');
ok(length($settled->{'payment_uuid'} // ''), 'and returns the new payment_uuid');
is($settled->{'vendor'}, 'hydro2042', 'the response names the bill vendor');
is($settled->{'item'}, 'water', 'and item');
is($settled->{'amount'}, 120, 'the whole open balance is paid by default');
is($settled->{'account'}, 'chequing', 'from the given account');
push @cleanup_warehouse, $settled->{'payment_uuid'} if $settled->{'payment_uuid'};

my $payment = &subs::db_query(
	"select * from warehouse where kind='money' and movement='payment' and uuid=?",
	$settled->{'payment_uuid'})->hashes->[0];
ok($payment, 'the payment row is persisted under payment_uuid');
is($payment->{'source_uuid'}, $bill_uuid, 'and names the bill in source_uuid');
is($payment->{'timestamp'}, $date_ts, 'and carries the supplied payment date');
is($payment->{'total'} + 0, -120, 'with a negative payment total');

my $again = call_action('Manager::action_22115', uuid => $bill_uuid, account => 'chequing');
ok(!$again->{'ok'}, 'a paid bill is refused a second time');
like($again->{'error'} // '', qr/already paid/i, 'saying it is already paid');

my $missing = call_action('Manager::action_22115', uuid => 't2042-no-such-bill', account => 'chequing');
like($missing->{'error'} // '', qr/not found/i, 'an unknown bill uuid is reported as not found');

# ------------------------------------------ settle the oldest vendor bill
my $vendor_bill = 't2042-bill-vendor';
push @cleanup_warehouse, $vendor_bill;
&subs::db_insert('warehouse', {
	kind => 'money', type => 'transaction', movement => 'advance',
	account => 'accounts_payable', app => 'zephyr2042', vendor => 'zephyr2042',
	item => 'loan', amount => 50, tax => 0, total => 50, currency => 'CAD',
	uuid => $vendor_bill, timestamp => $NOW - 2 * 86400000, server_time => $NOW,
});

my $vendor_date = '2026-12-11';
my $vendor_ts = (str2time($vendor_date) || 0) * 1000;
my $vendor_settled = call_action('Manager::action_22115',
	vendor => 'zephyr2042', account => 'chequing', date => $vendor_date);
is($vendor_settled->{'ok'}, 1, 'settling without a uuid still finds the vendor bill');
is($vendor_settled->{'uuid'}, $vendor_bill, 'and answers the bill uuid');
is($vendor_settled->{'bill_uuid'}, $vendor_bill, 'as bill_uuid too');
ok(length($vendor_settled->{'payment_uuid'} // ''), 'with a payment_uuid');
is($vendor_settled->{'amount'}, 50, 'paying the open balance');
push @cleanup_warehouse, $vendor_settled->{'payment_uuid'} if $vendor_settled->{'payment_uuid'};
my $vendor_payment = &subs::db_query(
	"select * from warehouse where kind='money' and movement='payment' and uuid=?",
	$vendor_settled->{'payment_uuid'})->hashes->[0];
ok($vendor_payment, 'the vendor settlement payment is persisted');
is($vendor_payment->{'source_uuid'}, $vendor_bill, 'linked back to the bill');
is($vendor_payment->{'timestamp'}, $vendor_ts, 'and honors the date on the vendor path');

# ------------------------------------------------- pay route exposes ids too
my $pay_bill = 't2042-bill-pay';
push @cleanup_warehouse, $pay_bill;
&subs::db_insert('warehouse', {
	kind => 'money', type => 'transaction', movement => 'payable',
	account => 'accounts_payable', app => 'pay2042', vendor => 'pay2042',
	item => 'service', amount => 30, tax => 0, total => 30, currency => 'CAD',
	uuid => $pay_bill, timestamp => $NOW - 86400000, server_time => $NOW,
});
my $paid = call_action('Manager::action_22201', uuid => $pay_bill, account => 'chequing');
is($paid->{'ok'}, 1, 'the pay route settles the bill');
is($paid->{'bill_uuid'}, $pay_bill, 'the pay route returns bill_uuid');
ok(length($paid->{'payment_uuid'} // ''), 'and payment_uuid');
push @cleanup_warehouse, $paid->{'payment_uuid'} if $paid->{'payment_uuid'};
my $pay_row = &subs::db_query(
	"select * from warehouse where kind='money' and movement='payment' and uuid=?",
	$paid->{'payment_uuid'})->hashes->[0];
ok($pay_row, 'the pay route payment row exists under the returned uuid');
is($pay_row->{'source_uuid'}, $pay_bill, 'and records its source bill');

# --------------------------------------------- a transfer names a real leg
my $transfer_ts = $NOW - 60000;
my $transfer;
{
	no warnings 'redefine';
	local *Manager::warehouse_money_mirror = sub { 0 };
	local *Manager::log_reader = sub { {} };
	local *subs::appt_header_printer = sub { '' };
	local *subs::config_reader = sub { {} };
	local *subs::appointment_theme_push = sub { 0 };
	local *Manager::centre_view_grabber = sub { '' };
	local *Manager::budget_runner = sub { 0 };
	local *Websocket::send = sub { 0 };
	local *subs::session_suds = sub { '' };
	local *subs::note_encrypter = sub { undef };
	local *subs::crypto_account_asset = sub { undef };
	$transfer = call_action('Manager::action_16986',
		app => 'probe2042', account => 'chequing', to_account => 'savings',
		movement => 'transfer', transfer_amount => '25.00', currency => 'CAD',
		model => 'no-such-model', timestamp => $transfer_ts, notes => 'move');
}
ok(!$transfer->{'error'}, 'the transfer is accepted');
ok(length($transfer->{'uuid'} // ''), 'the transfer response carries a uuid');
my $out_leg = &subs::db_query('select * from appointments where uuid=?', $transfer->{'uuid'})->hashes->[0];
ok($out_leg, 'the response uuid is a persisted appointment leg');
is($out_leg->{'movement'}, 'transfer', 'on the transfer movement');
is($out_leg->{'account'}, 'chequing', 'as the source/out leg');
is($out_leg->{'amount'} + 0, -25, 'with the negative amount');
ok(length($out_leg->{'source_uuid'} // ''), 'cross-linked to the in leg');
my $in_leg = &subs::db_query('select * from appointments where uuid=?', $out_leg->{'source_uuid'})->hashes->[0];
ok($in_leg, 'the in leg exists');
is($in_leg->{'account'}, 'savings', 'landing in the destination account');
is($in_leg->{'amount'} + 0, 25, 'with the positive amount');
is($in_leg->{'source_uuid'}, $transfer->{'uuid'}, 'and links back to the out leg');
push @cleanup_appointments, $transfer->{'uuid'}, $out_leg->{'source_uuid'};

my $transfer_read = call_action('Manager::action_16939', uuid => $transfer->{'uuid'});
is($transfer_read->{'transaction'}{'uuid'} // '', $transfer->{'uuid'},
	'transaction/information reads the transfer leg by the response uuid');

# --------------------------------- transaction/information reads warehouse
my $read_payment = call_action('Manager::action_16939', uuid => $settled->{'payment_uuid'});
my $tx = $read_payment->{'transaction'};
is(ref $tx, 'HASH', 'a warehouse-only payment row is returned as transaction');
is($tx->{'uuid'}, $settled->{'payment_uuid'}, 'with its uuid');
is($tx->{'account'}, 'chequing', 'account');
is($tx->{'total'} + 0, -120, 'total');
is($tx->{'vendor'}, 'hydro2042', 'vendor');
is($tx->{'item'}, 'water', 'item');
is($tx->{'movement'}, 'payment', 'movement');
is($tx->{'app'}, 'hydro2042', 'app');
ok(defined $tx->{'timestamp'}, 'and timestamp');
ok(!exists $tx->{'data'}, 'a warehouse read does not invent a data blob');

my $appt_uuid = 't2042-appt-nodata';
push @cleanup_appointments, $appt_uuid;
&subs::db_insert('appointments', {
	uuid => $appt_uuid, app => 'probe2042', type => 'transaction',
	movement => 'expense', total => 10, account => 'chequing',
	timestamp => $NOW - 1000, server_time => $NOW,
});
my $appt_read = call_action('Manager::action_16939', uuid => $appt_uuid);
is($appt_read->{'transaction'}{'uuid'} // '', $appt_uuid, 'an appointment still reads by uuid');
ok(!defined $appt_read->{'transaction'}{'data'}, 'an appointment without data is not autovivified');

# --------------------------------------------------- the app action contract
my $row = help::app_action_find('budget', 'pay_bill');
ok($row, 'the budget pay_bill action is declared');
is($row->{'desc'}, 'pay an open bill or advance by vendor or by uuid', 'its desc covers vendor and uuid');
ok(exists $row->{'params'}{'uuid'}, 'it declares the optional uuid slot');
is($row->{'params'}{'uuid'}, 'the specific bill or advance uuid, optional', 'with the uuid prose');
ok(exists $row->{'params'}{'date'}, 'and the optional date slot');
is($row->{'params'}{'date'}, 'the payment\'s date, optional', 'with the date prose');
is_deeply($row->{'verify'}, {
	do => 'transaction_information',
	field => 'transaction.uuid',
	equals => '$result.payment_uuid',
	read_params => { uuid => '$result.payment_uuid' },
	miss => 'the payment was not recorded',
}, 'it verifies transaction.uuid against the returned payment_uuid');

my ($gen) = grep {
	($_->{'app'} // '') eq 'budget' && ($_->{'do'} // '') eq 'pay_bill'
} @gb::app_actions_generated;
ok($gen, 'the generated registry carries the pay_bill row');
is_deeply($gen->{'verify'}, $row->{'verify'}, 'the generated row carries the same verify clause');

open(my $ffh, '<:raw', root() . '/t/fixtures/jawncode-app-actions.json')
	or die "cannot read fixture: $!\n";
my $fixture_bytes = do { local $/; <$ffh> };
close $ffh;
my $fixture = JSON::PP->new->utf8(1)->decode($fixture_bytes);
my ($fixture_row) = grep {
	($_->{'name'} // '') eq 'budget_pay_bill'
} @{ $fixture->{'app_actions'} || [] };
ok($fixture_row, 'the fixture carries budget_pay_bill');
like($fixture_row->{'source'} // '', qr/\(uuid string "the specific bill or advance uuid, optional"\)/,
	'the fixture source declares the uuid slot');
like($fixture_row->{'source'} // '', qr/\(read_param uuid "\$result\.payment_uuid"\)/,
	'and the payment uuid read-back');

for my $uuid (@cleanup_warehouse) {
	next unless defined $uuid && length $uuid;
	&subs::db_query("delete from warehouse where uuid=? or source_uuid=?", $uuid, $uuid);
}
for my $uuid (@cleanup_appointments) {
	next unless defined $uuid && length $uuid;
	&subs::db_query('delete from appointments where uuid=?', $uuid);
}

done_testing();
