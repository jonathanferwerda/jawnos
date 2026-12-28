#!/usr/bin/perl
# tests-for: lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Part19.pm lib/JawnOS/Manager/Part21.pm lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Controller/manager_configure5.pm lib/JawnOS/Routes/manager_configure5.pm templates/budget/statement.html.ep public/js/manager/budget/01_reconcile_payables.js perl/Alarm.pl
# covers:    a screen recording becomes the same dated lines a statement does,
#            the plan that samples it, and the de-duplication of rows that
#            overlap between frames; a phone notification that carries only a
#            package (the app bridge shape) is attributed to the bank and books
#            its payment; the Alarm watcher exists and a desktop does not call
#            the phone bridge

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

# A throwaway database for the notification booking. The live database is never
# touched; the functions run their real queries against this one.
my ($fh, $dbfile) = tempfile('jawnos-screen-reconcile-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (app text, setting text, value text, device text, '
	. 'subsetting text, server_time text, uuid text, ost text, seed text, browser_tab_id text, '
	. 'timestamp text, id integer)');
$db->query('create table notifications (uuid text, timestamp text, message text, title text, '
	. 'tag text, key text, id integer, image text, server_time text, ost text, role text, app text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, '
	. 'app text, vendor text, item text, amount real, tax real, total real, currency text, '
	. 'source_uuid text, timestamp text, server_time text, ost text)');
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
require JawnOS::Manager::Part19;
require JawnOS::Manager::Part21;

# --- a recording becomes lines ---------------------------------------------
is(Manager::bank_video_extension('Screen_Recording_20261203_104501_KOHO.mp4'), 'mp4',
	'an mp4 is a recording');
is(Manager::bank_video_extension('Screen_Recording_20261203_104501_KOHO.MOV'), 'mov',
	'the extension is case-insensitive');
is(Manager::bank_video_extension('statement.csv'), '',
	'a statement file is not a recording');

my $plan = Manager::bank_video_frame_plan("20.4442\n", 60);
ok(abs($plan->{'fps'} - 2) < 0.0001, 'a short recording is sampled at two frames a second');
is($plan->{'expect'}, 41, 'a 20-second recording yields forty-one samples');
$plan = Manager::bank_video_frame_plan(120, 60);
ok(abs($plan->{'fps'} - 0.5) < 0.0001, 'a long recording is thinned to its frame cap');
is($plan->{'expect'}, 60, 'and the cap is the number of samples');
$plan = Manager::bank_video_frame_plan(0, 60);
is($plan->{'expect'}, 0, 'a file with no duration yields no samples');

my ($lines,$undated) = Manager::bank_video_lines_from_model({ lines => [
	{ date => '2026-12-02', description => 'Ovhcloud', amount => -42.19, time => '8:11 am', category => 'Pending' },
	{ date => '2026-12-02', description => 'Ovhcloud', amount => -42.19, time => '8:11 am' },
	{ date => '2026-11-30', merchant => 'E-Transfer From: Jonathan Ferwerda', amount => '+$200.00', time => '4:41 pm' },
	{ date => '2026-11-25', description => 'Ollama', amount => '148.63', direction => 'out', time => '4:43 pm' },
	{ date => '2026-11-29', description => 'Cover Bundle Fee', amount => '-30.00', time => '4:20 am' },
	{ date => '', description => 'No date', amount => -5 },
	{ date => '2026-11-20', description => 'Foreign_Txn', amount => -1.14, direction => 'out' },
] });
is(scalar @{$lines}, 5, 'the overlapping frame repeats one row, and the undated row is left out');
is($undated, 1, 'the caller is told how many rows had no date');
is($lines->[0]->{'description'}, 'Foreign_Txn', 'the rows are in time order');
is($lines->[0]->{'amount'}, -1.14, 'money out is negative');
is($lines->[1]->{'description'}, 'Ollama', 'a plain printed number follows its direction');
is($lines->[1]->{'amount'}, -148.63, 'and becomes an expense');
is($lines->[3]->{'description'}, 'E-Transfer From: Jonathan Ferwerda', 'the merchant survives');
is($lines->[3]->{'amount'}, 200, 'a printed plus is money in');
is($lines->[2]->{'amount'}, -30, 'a negative amount is money out');
ok($lines->[2]->{'timestamp'} < $lines->[3]->{'timestamp'}, 'the timestamps rise');
like(Manager::bank_video_prompt(), qr/Return ONLY JSON/, 'the model is asked for strict JSON');

# --- a package-only notification is attributed and booked -----------------
$db->query("insert into settings (app, setting, value, device) values ('koho', 'pos', 'account', 'tablet')");
is(Manager::notification_bridge_key({ package => 'ca.koho', id => 7, tag => 'tx' }),
	'0|ca.koho|7|tx', 'the app bridge package becomes a termux-shaped key');
is(Manager::notification_bridge_key({ key => '0|ca.koho|1|x' }), '0|ca.koho|1|x',
	'a key that is already there is left alone');
is(Manager::notification_bridge_key({ package => 'ca.koho', id => 7, tag => 'tx', when => 1796313274817 }),
	'0|ca.koho|7|tx|1796313274817', 'the posting time keeps a reused notification id apart');
is(Manager::notification_account({ package => 'ca.koho', message => 'You spent $1.00 at X' }), 'koho',
	'the package alone names the bank account');
is(Manager::notification_account({ key => '0|ca.koho|7|tx' }), 'koho',
	'the synthesized key names the bank account');
is(Manager::notification_account({ message => 'Your spendable balance is $1.00' }), 'koho',
	'the spendable fallback still works');
is(Manager::notification_account({ message => 'hello' }), undef, 'an unknown notice names no account');

my $key = '0|ca.koho|77|tx';
$db->query('insert into notifications (uuid, key, title, message, timestamp) values (?,?,?,?,?)',
	'n-1', $key, 'Koho', 'You spent $29.38 at PUBLIC MOBILE SELF', &subs::rightNow());
my $made = Manager::notification_payable_autobook();
is($made, 1, 'one bank notice books one bill and its payment');
my $bill = $db->query("select * from warehouse where movement='payable' and substr(uuid,1,5)='note-'")->hash;
ok($bill, 'the bill is written');
is($bill->{'account'}, 'accounts_payable', 'the bill is owed on Accounts Payable');
is($bill->{'total'}, 29.38, 'the bill carries the notified amount');
is($bill->{'vendor'}, 'public_mobile_self', 'the merchant is the vendor');
my $payment = $db->query("select * from warehouse where movement='payment' and source_uuid=?", $bill->{'uuid'})->hash;
ok($payment, 'the payment is written against the bill');
is($payment->{'account'}, 'koho', 'the payment leaves the account the notice came from');
is($payment->{'total'}, -29.38, 'and it is money out');
is(Manager::notification_payable_autobook(), 0, 'a notification already booked is not booked again');

# --- the package -> account map is configurable ----------------------------
$db->query("insert into settings (app, setting, value, device) values ('libro_chequing', 'pos', 'account', 'tablet')");
$db->query("insert into settings (app, setting, value, device) values ('notifications', 'accounts', ?, 'computer')",
	'{"CA.KOHO":"libro_chequing","Com.Example.Bank":"libro_chequing"}');
is(Manager::notification_account({ package => 'ca.koho', message => 'You spent $1.00 at X' }), 'libro_chequing',
	'a configured package mapping wins over the built-in Koho rule');
is(Manager::notification_account({ package => 'com.example.bank', message => 'You spent $2.00 at Y' }), 'libro_chequing',
	'package names and configured keys match case-insensitively');
$db->query("update settings set value=? where app='notifications' and setting='accounts'", '{"ca.koho":"no_such_account"}');
is(Manager::notification_account({ package => 'ca.koho', message => 'You spent $1.00 at X' }), undef,
	'a configured mapping to an unknown account is refused rather than falling back');
$db->query("update settings set value=? where app='notifications' and setting='accounts'", '{"org.other":"libro_chequing"}');
is(Manager::notification_account({ package => 'ca.koho', message => 'You spent $1.00 at X' }), 'koho',
	'an unrelated configured map leaves the built-in fallback in place');
is(Manager::notification_account({ package => 'org.other', message => 'You spent $3.00 at Z' }), 'libro_chequing',
	'and the configured account still resolves');
$db->query("delete from settings where app='notifications' and setting='accounts'");

# --- the watcher and the upload are wired ----------------------------------
like(source('lib/JawnOS/Routes/manager_configure5.pm'), qr{/manager/configure/notification_check},
	'the instant notification check route exists');
like(source('lib/JawnOS/Controller/manager_configure5.pm'), qr/Manager::notification_grabber\(\{ ingest => 1 \}\)/,
	'the route ingests through the same notification pass as the watcher');
like(source('perl/Alarm.pl'), qr/&Manager::notification_watcher\(\)/,
	'the Alarm server calls the notification watcher');
like(source('perl/Alarm.pl'), qr/recurring\(60\s*=>\s*sub/,
	'and does it once a minute');
like(source('lib/JawnOS/Controller/manager_budget.pm'), qr/bank_video_read/,
	'the import route reads a recording through the video reader');
like(source('templates/budget/statement.html.ep'), qr/accept="[^"]*\.mp4/,
	'the reconcile file picker accepts a recording');
like(source('public/js/manager/budget/01_reconcile_payables.js'), qr/Reading the recording/,
	'the browser says a recording is being read');

local $Manager::device = 'computer';
is(Manager::notification_watcher(), 0, 'a desktop does not call the phone bridge');
local $ENV{'JAWNOS_DEVICE_TOKEN'} = '/nonexistent/jawnos-token';
local $Manager::device = 'mobile';
is(Manager::notification_watcher(), 0, 'a phone with no bridge has no fresh notice');

# --- ongoing drawer tiles are not notices -----------------------------------
# The app bridge keeps returning what is still in the shade; Android reposts a
# GPS, media or JawnOS service tile with a fresh posting time. Those are not
# notices that arrived, and an older notice already stored must stay seen even
# after 100 newer rows go past it.
{
	local $Manager::device = 'mobile';
	my $sms = {
		package => 'com.example.sms', id => 2, tag => 'tx',
		title => 'SMS', content => 'hello', when => 1798234000000, ongoing => 0,
	};
	my $sms_key = Manager::notification_bridge_key($sms);
	$db->query('insert into notifications (uuid, key, title, message, timestamp, id) values (?,?,?,?,?,?)',
		'old-sms', $sms_key, 'SMS', 'hello', 1798234000000, 2);
	for my $i (1 .. 120) {
		$db->query('insert into notifications (uuid, key, title, message, timestamp) values (?,?,?,?,?)',
			"newer-$i", "0|com.example.other|$i||" . (1798235000000 + $i), 'Other', 'x', 1798235000000 + $i);
	}
	my $fresh_sms = {
		package => 'com.example.sms', id => 5, tag => '',
		title => 'SMS', content => 'a brand new message', when => 1798236000000, ongoing => 0,
	};
	my @drawer = (
		$sms,
		{ package => 'com.example.gps', id => 19020, tag => '', title => 'JawnOS GPS', content => 'GPS 15 m', when => 1798235108087, ongoing => 1 },
		# This SystemUI media-carrier host is really posted non-ongoing (isOngoing() false,
			# no transport category/session), so the ongoing skip and the on-device media filter
			# both miss it; the grabber package+title media-carrier rule drops it. Keep
			# ongoing => 0 to pin the production leak, not the broad ongoing filter.
			{ package => 'com.android.systemui', id => 12030705, tag => '', title => 'MediaOngoingActivity', content => '', when => 1798235090819, ongoing => 0 },
		{ package => subs::app_package(), id => 19010, tag => '', title => 'JawnOS Tailnet', content => 'Connected', when => 1798231399394, ongoing => 0 },
		$fresh_sms,
	);
	local *subs::device_call = sub {
		my ($method) = @_;
		return undef unless ($method || '') eq 'notification.list';
		return { notifications => [ @drawer ] };
	};
	my $first = Manager::notification_grabber({ ingest => 1 });
	is($first->{'fresh'}, 1, 'only the new non-ongoing notice is ingested');
	is($db->query('select * from notifications where title = ?', 'JawnOS GPS')->hashes->size, 0,
		'the ongoing GPS tile is not stored');
	is($db->query('select * from notifications where title = ?', 'MediaOngoingActivity')->hashes->size, 0,
		'the system media tile is not stored');
	is($db->query('select * from notifications where title = ?', 'JawnOS Tailnet')->hashes->size, 0,
		'a JawnOS own-app notice is not stored');
	is($db->query('select * from notifications where key = ?', $sms_key)->hashes->size, 1,
		'the older notice that crossed the 100-row window is not inserted twice');
	my $second = Manager::notification_grabber({ ingest => 1 });
	is($second->{'fresh'}, 0, 'a second poll of the same drawer writes nothing');
}

done_testing();
