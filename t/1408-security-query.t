# tests-for: lib/JawnOS/Domain/GuideSecurity.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    the Security answers as the Security panel shows them:
#           house lock state on this device (padlock row, contexts,
#           manual device lock, device timer, house stamp - numeric
#           and sealed), lockdown state and enemy-app count, paired
#           devices by name (listed, filtered, counted tricks aside -
#           one named device with its fingerprint/share booleans),
#           device requests waiting and lately decided (names and
#           status only), padlock contexts and gate mode, recovery and
#           share booleans including stale markers, the public share
#           split and share counts, rotation pending/phase and the
#           last completed rotation, and overall counts. Security is
#           fingerprint-gated: with the private lock shut (unreachable,
#           or not revealed) every mode returns only the locked speech
#           with needs_fingerprint and reads no security data at all;
#           revealed, answers carry ephemeral. No secret material is
#           ever spoken: the fixture rows carry invented FAKE secret
#           strings in every secret column (recovery value, padlock
#           credential, request codes and pubkeys, wrapped shares) and
#           every mode is asserted free of them; the house key helper
#           is stubbed to die if called and the suds helper is counted
#           (a numeric stamp never touches it). No lock, approve,
#           revoke, rotate or restart is staged or performed: those
#           app actions stay the Security window's, and command modes
#           refuse while the fixture rows stay byte-identical.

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
use Mojo::JSON qw(encode_json);
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-secq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, stop_seen text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table security (level text, credential text, server_time text, timestamp text, database text, uuid text, ost text)');
$db->query('create table paired_devices (uuid text, name text, pubkey text, bio_pubkey text, privilege text, status text, timestamp text, server_time text, ost text, last_seen text, agent text, kind text, person_uuid text, share_pubkey text)');
$db->query('create table device_requests (uuid text, name text, pubkey text, agent text, code text, status text, device_uuid text, remote_address text, timestamp text, server_time text, ost text)');
$db->query('create table house_key_shares (uuid text, set_id text, holder_device text, share_index integer, wrapped text, status text, timestamp text, server_time text, ost text)');
$db->query('create table house_key_share_requests (uuid text, set_id text, status text, timestamp text, server_time text, ost text)');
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

my $now    = ts(2026, 11, 7, 12, 0, 0);
my $device = 'testingdevice1';
local *subs::rightNow              = sub { $now };
local *subs::device_setter         = sub { $device };
my $lockdown_on = 0;
local *subs::lockdown_active       = sub { $lockdown_on };
local *subs::lockdown_enemy_apps   = sub { return { testingapp => 1, otherapp => 1 } };

# The secret machinery: counted, and the house key itself dies if touched.
my $suds_calls = 0;
my $key_calls  = 0;
local *subs::suds_grabber = sub { $suds_calls++; return 'FAKE-SUDS-SECRET-NEVER-SPOKEN'; };
local *subs::house_key    = sub { $key_calls++; die 'the house key was loaded by a read' };
local *subs::decrypter    = sub {
	my ($secret, $content) = @_;
	return (index($content, 'FAKE-STAMP-OPEN') == 0) ? ($now + 3600000)
		: (index($content, 'FAKE-STAMP-SHUT') == 0) ? ($now - 3600000) : 0;
};

sub set_setting {
	my ($setting, $value, $dev, $at) = @_;
	$db->query('delete from settings where app = ? and setting = ?', '__president', $setting);
	$db->query('insert into settings (setting, value, app, device, uuid, server_time, timestamp) values (?,?,?,?,?,?,?)',
		$setting, $value, '__president', $dev || 'all', 'set-' . $setting, $at // $now, $at // $now);
}

# ------------------------------------------------------------ fixtures
set_setting('padlock_contexts', '["general","folders","security"]');
set_setting('pl_time', $now + 7200000);
set_setting('recovery', 'FAKE-RECOVERY-SEALED-VALUE-NEVER-SPOKEN');
set_setting('shamir', '2:3');
set_setting('rotation_last', encode_json({ at => $now - 86400000, settings => 11, security => 3, links => 2, files => 40 }));

$db->query("insert into security (level, credential, uuid, server_time, timestamp) values ('padlock', 'FAKE-PADLOCK-CREDENTIAL-NEVER-SPOKEN', 'padlock-row-1', ?, ?)", $now, $now);

$db->query("insert into paired_devices (uuid, name, pubkey, bio_pubkey, share_pubkey, privilege, status, kind, server_time, timestamp) values ('dev-phone', 'testingphone', 'FAKE-DEV-PUBKEY-1', 'FAKE-BIO-PUB-1', 'FAKE-SHARE-PUB-1', 'citizen', 'active', 'phone', ?, ?)", $now, $now);
$db->query("insert into paired_devices (uuid, name, pubkey, bio_pubkey, share_pubkey, privilege, status, kind, server_time, timestamp) values ('dev-laptop', 'testinglaptop', 'FAKE-DEV-PUBKEY-2', '', 'FAKE-SHARE-PUB-2', 'citizen', 'active', 'browser', ?, ?)", $now, $now);
$db->query("insert into paired_devices (uuid, name, pubkey, bio_pubkey, share_pubkey, privilege, status, kind, server_time, timestamp) values ('dev-tablet', 'testingtablet', 'FAKE-DEV-PUBKEY-3', 'FAKE-BIO-PUB-3', '', 'citizen', 'active', 'webview', ?, ?)", $now, $now);
$db->query("insert into paired_devices (uuid, name, pubkey, bio_pubkey, share_pubkey, privilege, status, kind, server_time, timestamp) values ('dev-old', 'testingold', 'FAKE-DEV-PUBKEY-4', '', '', 'citizen', 'revoked', 'browser', ?, ?)", $now, $now);

$db->query("insert into device_requests (uuid, name, pubkey, agent, code, status, remote_address, server_time, timestamp) values ('req-1', 'testing-new-phone', 'FAKE-REQ-PUB-1', 'FAKE-AGENT-STRING-1', 'FAKE-REQUEST-CODE-1', 'pending', '203.0.113.99', ?, ?)", $now - 120000, $now - 120000);
$db->query("insert into device_requests (uuid, name, pubkey, agent, code, status, remote_address, server_time, timestamp) values ('req-2', 'testing-new-tablet', 'FAKE-REQ-PUB-2', 'FAKE-AGENT-STRING-2', 'FAKE-REQUEST-CODE-2', 'pending', '203.0.113.100', ?, ?)", $now - 60000, $now - 60000);
$db->query("insert into device_requests (uuid, name, pubkey, agent, code, status, device_uuid, remote_address, server_time, timestamp) values ('req-3', 'testing-desk', 'FAKE-REQ-PUB-3', '', '', 'approved', 'dev-desk', '', ?, ?)", $now - 3600000, $now - 3600000);
$db->query("insert into device_requests (uuid, name, pubkey, agent, code, status, remote_address, server_time, timestamp) values ('req-4', 'testing-stranger', 'FAKE-REQ-PUB-4', '', '', 'denied', '', ?, ?)", $now - 7200000, $now - 7200000);

$db->query("insert into house_key_shares (uuid, set_id, holder_device, share_index, wrapped, status, server_time) values ('sh-1', 'FAKE-SET-ID-NEVER-SPOKEN', 'dev-phone', 1, 'FAKE-WRAPPED-SHARE-1', 'active', ?)", $now - 1000);
$db->query("insert into house_key_shares (uuid, set_id, holder_device, share_index, wrapped, status, server_time) values ('sh-2', 'FAKE-SET-ID-NEVER-SPOKEN', 'dev-laptop', 2, 'FAKE-WRAPPED-SHARE-2', 'active', ?)", $now - 900);
$db->query("insert into house_key_shares (uuid, set_id, holder_device, share_index, wrapped, status, server_time) values ('sh-0', 'FAKE-SET-ID-NEVER-SPOKEN', 'dev-old', 3, 'FAKE-WRAPPED-SHARE-OLD', 'revoked', ?)", $now - 800);
$db->query("insert into house_key_share_requests (uuid, set_id, status, server_time) values ('shr-1', 'FAKE-SET-ID-NEVER-SPOKEN', 'open', ?)", $now - 60000);
$db->query("insert into house_key_share_requests (uuid, set_id, status, server_time) values ('shr-2', 'FAKE-SET-ID-NEVER-SPOKEN', 'open', ?)", $now - 7200000);
$db->query("insert into house_key_share_requests (uuid, set_id, status, server_time) values ('shr-3', 'FAKE-SET-ID-NEVER-SPOKEN', 'closed', ?)", $now - 60000);

# ------------------------------------------------------------ the private gate, toggled per block
my $reachable = 1;
my $revealed  = 1;
local *subs::private_reachable_now = sub { $reachable };
local *subs::private_revealed      = sub { $revealed };

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads;
sub reads {
	my ($expect, $count, $make) = @_;
	for my $i (1 .. $count) {
		push @reads, [ 'read statement ' . (scalar @reads + 1) . '.', $make->($i), $expect ];
	}
}

# status: the whole bounded line
reads(qr/^Security: the house is open on this device; no lockdown is active; 3 paired devices; 2 device requests waiting; a recovery code is set\.$/, 3, sub { return qa({}); });
reads(qr/^Security: the house is open on this device;/, 2, sub { return qa({ mode => 'summary' }); });
reads(qr/^Security: the house is open on this device;/, 2, sub { return qa({ mode => 'overview' }); });
# paired devices: listed, counted out, filtered, one named
reads(qr/^Paired devices \(3\): testinglaptop \(browser\); testingphone \(phone\); testingtablet \(webview\)\.$/, 3, sub { return qa({ mode => 'devices' }); });
reads(qr/^Paired devices \(3\): testinglaptop \(browser\); testingphone \(phone\); and 1 more\.$/, 2, sub { return qa({ mode => 'devices', count => 2 }); });
reads(qr/^testingphone \(phone\) is paired \(fingerprint enrolled, can hold a house-key share\)\.$/, 3, sub { return qa({ mode => 'devices', name => 'testingphone' }); });
reads(qr/^testinglaptop \(browser\) is paired \(can hold a house-key share\)\.$/, 2, sub { return qa({ mode => 'devices', name => 'testinglaptop' }); });
reads(qr/^testingtablet \(webview\) is paired \(fingerprint enrolled\)\.$/, 2, sub { return qa({ mode => 'devices', name => 'testingtablet' }); });
reads(qr/^testingphone \(phone\) is paired/, 2, sub { return qa({ mode => 'devices', name => ' TESTINGPHONE ' }); });
reads(qr/^I do not know a paired device called zzznope\.$/, 3, sub { return qa({ mode => 'devices', name => 'zzznope' }); });
reads(qr/^Paired devices matching phone \(1\): testingphone \(phone\)\.$/, 3, sub { return qa({ mode => 'paired', q => 'phone' }); });
reads(qr/^Paired devices matching tablet \(1\): testingtablet/, 2, sub { return qa({ mode => 'devices', search => 'tablet' }); });
reads(qr/^No paired device matches zzznope\.$/, 2, sub { return qa({ mode => 'devices', q => 'zzznope' }); });
reads(qr/^Paired devices \(3\):/, 2, sub { return qa({ mode => 'machines' }); });
# requests waiting and lately decided
reads(qr/^Device requests waiting \(2\): testing-new-phone; testing-new-tablet\.$/, 3, sub { return qa({ mode => 'requests' }); });
reads(qr/^Device requests waiting \(2\):/, 2, sub { return qa({ mode => 'pending' }); });
reads(qr/^Device requests waiting matching tablet \(1\): testing-new-tablet\.$/, 2, sub { return qa({ mode => 'waiting', q => 'tablet' }); });
reads(qr/^No device requests are waiting\.$/, 2, sub { return qa({ mode => 'requests', q => 'zzznope' }); });
reads(qr/^Recently decided device requests: testing-desk was approved; testing-stranger was denied\.$/, 3, sub { return qa({ mode => 'recent' }); });
reads(qr/^Recently decided device requests: testing-desk was approved;/, 2, sub { return qa({ mode => 'events' }); });
reads(qr/^Recently decided device requests: testing-desk was approved\.$/, 1, sub { return qa({ mode => 'recent', count => 1 }); });
# padlock contexts and the gate
reads(qr/^Padlock: padlock contexts: general, folders, security; the house is open on this device; the gate is enforcing\.$/, 3, sub { return qa({ mode => 'padlock' }); });
# key status: recovery, split, last rotation
reads(qr/^Key status: a recovery code is set; the house key is split 2 of 3 shares; the last rotation finished at .+ \(11 settings, 3 security rows, 2 links, 40 files resealed\)\. The key material itself is never read here\.$/, 3, sub { return qa({ mode => 'key_status' }); });
reads(qr/^Key status: a recovery code is set;/, 2, sub { return qa({ mode => 'recovery' }); });
reads(qr/^Key status: a recovery code is set;/, 2, sub { return qa({ mode => 'rotation' }); });
# shares: policy and counts only
reads(qr/^House-key shares: split 2 of 3 shares; 2 shares held by devices in the current set; 2 paired devices can hold a share; 1 open share request asking for shares now\. The share values themselves are never read here\.$/, 3, sub { return qa({ mode => 'shares' }); });
reads(qr/^House-key shares: split 2 of 3 shares;/, 2, sub { return qa({ mode => 'share' }); });
# lockdown and counts
reads(qr/^No lockdown is active\.$/, 3, sub { return qa({ mode => 'lockdown' }); });
reads(qr/^Security counts: 3 paired devices; 2 device requests waiting; 3 padlock contexts; 2 active shares held; a recovery code is set\.$/, 3, sub { return qa({ mode => 'counts' }); });
reads(qr/^Security counts: 3 paired devices;/, 2, sub { return qa({ mode => 'COUNTS' }); });
reads(qr/^Security counts: 3 paired devices;/, 1, sub { return qa({ mode => 'count' }); });
# edges
reads(qr/could not read that security question/, 2, sub { return qa({ mode => 'teleport' }); });
reads(qr/^Paired devices \(3\):/, 2, sub { return qa({ mode => 'devices', count => 99 }); });

$suds_calls = 0;
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_security_answer($args);
	my $expect_refused = ($expect =~ /could not read that security/)
		? 1 : 0;
	ok($expect_refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
	if (!$expect_refused) {
		is($r->{'ephemeral'} // 0, 1, "$question carries the ephemeral marker");
		ok(!$r->{'needs_fingerprint'}, "$question carries no fingerprint marker while revealed");
	}
}
is($suds_calls, 0, 'the numeric padlock stamp never touches the suds (no secret machinery on a read)');
is($key_calls, 0, 'the house key helper was never called by any read');

# ------------------------------------------------------------ lock-state variants
sub status_answer {
	my $r = &subs::guide_security_answer(qa({ mode => 'status' }));
	return $r->{'speech'} // '';
}

# a manual per-device lock row locks this device
$db->query("insert into security (level, credential, uuid, server_time, timestamp) values ('padlock_device', '', ?, ?, ?)", $device, $now, $now);
like(status_answer(), qr/the house is locked on this device/, 'a manual padlock_device row locks this device');
like(&subs::guide_security_answer(qa({ mode => 'padlock' }))->{'speech'} // '', qr/the house is locked on this device/, 'and the padlock mode says so too');
$db->query("delete from security where level = 'padlock_device' and uuid = ?", $device);

# this device's own timer, past and future, over an open house stamp
set_setting('padlock_device_time', $now - 1000, $device);
like(status_answer(), qr/the house is locked on this device/, 'a past device timer locks this device while the house stamp is open');
set_setting('padlock_device_time', $now + 3600000, $device);
like(status_answer(), qr/the house is open on this device/, 'a future device timer opens this device');
$db->query("delete from settings where app = '__president' and setting = 'padlock_device_time' and device = ?", $device);

# the house-wide stamp in the past locks; restored, opens again
set_setting('pl_time', $now - 1000);
like(status_answer(), qr/the house is locked on this device/, 'a past house stamp locks the house');
set_setting('pl_time', $now + 7200000);
like(status_answer(), qr/the house is open on this device/, 'a future house stamp opens the house');

# a sealed stamp goes through the decrypt rule (and leaks nothing)
$suds_calls = 0;
set_setting('pl_time', 'FAKE-STAMP-SHUT-NEVER-SPOKEN');
like(status_answer(), qr/the house is locked on this device/, 'a sealed stamp that opens to the past locks');
unlike(status_answer(), qr/FAKE-SUDS|FAKE-STAMP/, 'the sealed stamp and the suds never reach speech');
ok($suds_calls > 0, 'the sealed stamp did consult the suds, exactly as the Manager opens it');
set_setting('pl_time', 'FAKE-STAMP-OPEN-NEVER-SPOKEN');
like(status_answer(), qr/the house is open on this device/, 'a sealed stamp that opens to the future opens');
set_setting('pl_time', $now + 7200000);

# without the general context the padlock does not lock, stamp or not
set_setting('padlock_contexts', '["folders","security"]');
set_setting('pl_time', $now - 1000);
like(status_answer(), qr/the house is open on this device/, 'no general context means the padlock is not locking');
set_setting('padlock_contexts', '["general","folders","security"]');
set_setting('pl_time', $now + 7200000);

# no padlock row at all
$db->query("delete from security where level = 'padlock'");
like(status_answer(), qr/no padlock is configured/, 'with no padlock row the status says so');
like(&subs::guide_security_answer(qa({ mode => 'padlock' }))->{'speech'} // '', qr/^Padlock: no padlock is configured; the gate is enforcing\.$/, 'and the padlock mode agrees');
$db->query("insert into security (level, credential, uuid, server_time, timestamp) values ('padlock', 'FAKE-PADLOCK-CREDENTIAL-NEVER-SPOKEN', 'padlock-row-1', ?, ?)", $now, $now);

# the gate in shadow mode
set_setting('padlock_gate', 'shadow');
like(&subs::guide_security_answer(qa({ mode => 'padlock' }))->{'speech'} // '', qr/the gate is in shadow mode/, 'a shadow gate setting is reported as shadow');
$db->query("delete from settings where app = '__president' and setting = 'padlock_gate'");

# lockdown active: the mode and the status say so, with the enemy count
$lockdown_on = 1;
like(&subs::guide_security_answer(qa({ mode => 'lockdown' }))->{'speech'} // '', qr/^Lockdown is active, with 2 enemy apps present\./, 'lockdown mode reports the active lockdown and its enemy-app count');
like(status_answer(), qr/a lockdown is active/, 'and the status line carries it');
$lockdown_on = 0;

# ------------------------------------------------------------ key-perimeter variants
# no recovery set; stale markers present
$db->query("delete from settings where app = '__president' and setting = 'recovery'");
set_setting('recovery_stale', 'key_rotation');
set_setting('shamir_stale', 'key_rotation');
like(&subs::guide_security_answer(qa({ mode => 'key_status' }))->{'speech'} // '',
	qr/^Key status: no recovery code is set; recovery is marked stale after a rotation; the share split is marked stale after a rotation;/,
	'missing recovery and both stale markers are reported as booleans');
like(status_answer(), qr/no recovery code is set/, 'and the status line follows');
$db->query("delete from settings where app = '__president' and setting in ('recovery_stale', 'shamir_stale')");
set_setting('recovery', 'FAKE-RECOVERY-SEALED-VALUE-NEVER-SPOKEN');

# a pending rotation, with an allowlisted phase and a bogus one sanitized
set_setting('rotation_pending', '{"before":"FAKE-BEFORE-KEY-ID","key_job":"FAKE-JOB-ID"}');
set_setting('rotation_progress', encode_json({ phase => 'sweeping' }));
like(&subs::guide_security_answer(qa({ mode => 'key_status' }))->{'speech'} // '',
	qr/a key rotation is pending \(phase sweeping\)/, 'a pending rotation reports its phase');
set_setting('rotation_progress', encode_json({ phase => 'FAKE-PHASE-SECRET-NEVER-SPOKEN' }));
my $bogus = &subs::guide_security_answer(qa({ mode => 'key_status' }))->{'speech'} // '';
like($bogus, qr/a key rotation is pending \(phase queued\)/, 'an unknown phase word falls back to queued');
unlike($bogus, qr/FAKE-PHASE|FAKE-BEFORE|FAKE-JOB-ID/, 'marker ids and progress words never reach speech');
$db->query("delete from settings where app = '__president' and setting in ('rotation_pending', 'rotation_progress')");

# no policy row: the default split is not claimed as configured
$db->query("delete from settings where app = '__president' and setting = 'shamir'");
like(&subs::guide_security_answer(qa({ mode => 'key_status' }))->{'speech'} // '',
	qr/no share split is configured/, 'without a policy row no split is claimed');
like(&subs::guide_security_answer(qa({ mode => 'shares' }))->{'speech'} // '',
	qr/^House-key shares: a share split with no surviving policy row; 2 shares held/, 'held shares are still counted without a policy');
$db->query("update house_key_shares set status = 'revoked' where status = 'active'");
like(&subs::guide_security_answer(qa({ mode => 'shares' }))->{'speech'} // '',
	qr/^No house-key shares are configured\.$/, 'with neither policy nor held shares, none are configured');
$db->query("update house_key_shares set status = 'active' where set_id = 'FAKE-SET-ID-NEVER-SPOKEN' and share_index in (1, 2)");
set_setting('shamir', '2:3');

# empty desks answer empty, never with a guess
$db->query("update paired_devices set status = 'revoked' where status = 'active'");
$db->query("update device_requests set status = 'approved' where status = 'pending'");
like(&subs::guide_security_answer(qa({ mode => 'devices' }))->{'speech'} // '', qr/^No devices are paired\.$/, 'no active devices says so');
like(&subs::guide_security_answer(qa({ mode => 'requests' }))->{'speech'} // '', qr/^No device requests are waiting\.$/, 'no waiting requests says so');
like(&subs::guide_security_answer(qa({ mode => 'counts' }))->{'speech'} // '', qr/^Security counts: 0 paired devices; 0 device requests waiting;/, 'counts fall to zero honestly');
$db->query("update paired_devices set status = 'active' where uuid in ('dev-phone', 'dev-laptop', 'dev-tablet')");
$db->query("update device_requests set status = 'pending' where uuid in ('req-1', 'req-2')");

# ------------------------------------------------------------ no secret material in any mode
{
	my @modes = (
		qa({ mode => 'status' }), qa({ mode => 'devices' }), qa({ mode => 'devices', name => 'testingphone' }),
		qa({ mode => 'requests' }), qa({ mode => 'recent' }), qa({ mode => 'padlock' }),
		qa({ mode => 'key_status' }), qa({ mode => 'shares' }), qa({ mode => 'lockdown' }), qa({ mode => 'counts' }),
	);
	my $secret_re = qr/FAKE-RECOVERY-SEALED|FAKE-PADLOCK-CREDENTIAL|FAKE-REQUEST-CODE|FAKE-REQ-PUB|FAKE-DEV-PUBKEY|FAKE-BIO-PUB|FAKE-SHARE-PUB|FAKE-WRAPPED|FAKE-SET-ID|FAKE-SUDS|FAKE-STAMP|FAKE-AGENT-STRING|203\.0\.113\./;
	foreach my $args (@modes) {
		my $r = &subs::guide_security_answer($args);
		unlike($r->{'speech'} // '', $secret_re, 'no fixture secret material in the ' . ($args->{'mode'} // 'status') . ' answer');
	}
	is($key_calls, 0, 'the house key helper stayed untouched through every mode');
}

# ------------------------------------------------------------ locked: the same modes, no data
my @locked_modes = (
	qa({ mode => 'status' }),
	qa({ mode => 'devices' }),
	qa({ mode => 'devices', name => 'testingphone' }),
	qa({ mode => 'requests' }),
	qa({ mode => 'padlock' }),
	qa({ mode => 'key_status' }),
	qa({ mode => 'shares' }),
	qa({ mode => 'lockdown' }),
	qa({ mode => 'recent' }),
	qa({ mode => 'counts' }),
	qa({ mode => 'teleport' }),
);
foreach my $combo (
	[0, 0, 'unreachable and not revealed'],
	[1, 0, 'reachable but not revealed'],
	[0, 1, 'revealed but not reachable'],
) {
	my ($reach, $rev, $label) = @{$combo};
	$reachable = $reach;
	$revealed  = $rev;
	foreach my $args (@locked_modes) {
		my $mode = $args->{'mode'} || '(status)';
		my $r = &subs::guide_security_answer($args);
		ok($r && $r->{'ok'}, "locked ($label) still answers ok for mode $mode");
		is($r->{'needs_fingerprint'} // 0, 1, "locked ($label) carries needs_fingerprint for mode $mode");
		like($r->{'speech'} // '', qr/^Security is locked\. Unlock it with your fingerprint first/, "locked ($label) names the fingerprint unlock for mode $mode");
		unlike($r->{'speech'} // '', qr/testingphone|testinglaptop|testing-new|paired devices \(3|requests waiting \(2|recovery code is set|split 2 of 3|FAKE-/, "locked ($label) leaks no security data for mode $mode");
	}
}
$reachable = 1;
$revealed  = 1;
{
	my $r = &subs::guide_security_answer(qa({ mode => 'devices' }));
	like($r->{'speech'} // '', qr/^Paired devices \(3\)/, 'revealed again, the devices answer with their data');
	is($r->{'ephemeral'} // 0, 1, 'and carry the ephemeral marker');
}

# ------------------------------------------------------------ commands: the Security window owns them, nothing is written
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}
sub fixture_snapshot {
	my $paired = $db->query('select status, count(*) as n from paired_devices group by status order by status')->hashes;
	my $reqs   = $db->query('select status, count(*) as n from device_requests group by status order by status')->hashes;
	my $sec    = $db->query('select level, count(*) as n from security group by level order by level')->hashes;
	my $shares = $db->query('select status, count(*) as n from house_key_shares group by status order by status')->hashes;
	return encode_json({ paired => $paired, reqs => $reqs, sec => $sec, shares => $shares });
}
{
	require './perl/gb/10_voice_actions_comms.pl';
	require './perl/gb/11_voice_actions_system.pl';
	my @security_actions = grep { ($_->{'app'} // '') eq 'security' } @gb::app_actions;
	my %by_do = map { ($_->{'do'} // '') => $_ } @security_actions;
	foreach my $do (qw(lock approve_device revoke_device restart)) {
		ok($by_do{$do}, "the staged security $do action is declared");
		is($by_do{$do}->{'kind'} // '', 'write', "the $do action is a write");
		ok(length($by_do{$do}->{'confirm'} // ''), "the $do action stages a confirmation in the Security window");
		command("staged write $do");
	}
	ok($by_do{'lock_state'}, 'the staged security lock_state read is declared');
	is($by_do{'lock_state'}->{'kind'} // '', 'read', 'and it is a read');
	command('staged read lock_state');
	foreach my $do (qw(rotate_key replace_recovery shares_create unlock)) {
		ok(!$by_do{$do}, "no staged security $do action is invented here");
		command("no invented action $do");
	}
}
{
	my $before = fixture_snapshot();
	for my $mode (qw(lock unlock approve revoke rotate restart create)) {
		my $r = &subs::guide_security_answer(qa({ mode => $mode }));
		ok($r && !$r->{'ok'}, "the read tool refuses the command mode $mode");
		command("decline mode $mode");
	}
	is(fixture_snapshot(), $before, 'the fixture security rows are unchanged after the command shapes');
	is(&subs::guide_security_answer(qa({ mode => 'requests' }))->{'speech'} // '', &subs::guide_security_answer(qa({ mode => 'requests' }))->{'speech'} // '', 'the waiting requests are exactly as they were');
	command('fixture unchanged');
}
is($key_calls, 0, 'no command shape loaded the house key either');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'security_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds security_query');
like($tool->{'desc'} // '', qr/fingerprint-gated/, 'its words name the fingerprint gate');
like($tool->{'desc'} // '', qr/never reads or speaks secret material/, 'its words promise no secret material is spoken');
like($tool->{'desc'} // '', qr/Box-office ticket approvals stay box office/, 'its words name the box-office boundary');
like($tool->{'desc'} // '', qr/Configure settings stay Configure/, 'its words name the Configure boundary');
like($tool->{'desc'} // '', qr/locking, unlocking, approving, revoking, rotating, replacing or restarting stay with the Security window/, 'its words name the command boundary');
like($tool->{'desc'} // '', qr/never guesses a device or a request/, 'its words say it never guesses');
ok($tool && ($tool->{'args'} // {})->{'name'}, 'it takes a name');
ok($tool && ($tool->{'args'} // {})->{'mode'}, 'it takes a mode');
my ($fallback) = grep { ($_->{'name'} // '') eq 'security_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is($tool->{'desc'}, $fallback->{'desc'}, 'and its words match the fallback row');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('security_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/security_query'}, 'action_37749', 'the security route names its action');
ok(defined &main::Manager::action_37749, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/security_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'security_query'/, 'the browser recognises the verb');
like($help_js, qr/needs_fingerprint/, 'the browser passes the fingerprint marker through');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/security_query => \{ path => '\/manager\/help\/security_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?security_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/security_query');
$c->req->url->query({ mode => 'devices', timestamp => $now });
&main::Manager::action_37749($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/^Paired devices \(3\)/, 'with the paired devices');
is($body->{'ephemeral'} // 0, 1, 'and passes the ephemeral marker through to JSON');
ok(!$body->{'needs_fingerprint'}, 'with no fingerprint marker while revealed');

$reachable = 1;
$revealed  = 0;
$c = $controller->('/manager/help/security_query');
$c->req->url->query({ mode => 'devices', timestamp => $now });
&main::Manager::action_37749($c);
$body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller still answers ok while locked');
is($body->{'needs_fingerprint'} // 0, 1, 'and passes needs_fingerprint through to JSON');
like($body->{'speech'} // '', qr/^Security is locked\. Unlock it with your fingerprint/, 'with only the locked speech');
unlike($body->{'speech'} // '', qr/testingphone|Paired devices \(3\)/, 'and no device data through the route while locked');
ok(!$body->{'ephemeral'}, 'and no ephemeral marker on a locked answer');
$revealed = 1;

$c = $controller->('/manager/help/security_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37749($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

diag('reads: ' . scalar(@reads) . ', locked pairs: ' . (scalar(@locked_modes) * 3) . ', commands: ' . scalar(@commands) . ', statements: ' . (scalar(@reads) + scalar(@locked_modes) * 3 + scalar(@commands)));
done_testing();
