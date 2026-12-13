# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideSecurity.pm
# covers:    the fast path for security questions: spoken and typed
#           house lock status, paired devices (listed, counted, one
#           named), device requests waiting and lately decided, the
#           padlock contexts and gate, recovery/rotation key status,
#           share counts and a lockdown settle without the model in
#           the watch funnel, the Guide's deterministic rule and its
#           learned fast path - while the parser declines box_office
#           approvals (a different surface), Configure settings,
#           embedded presence, secret-value asks (a recovery code,
#           house key, share codes, a PIN named to be read out), the
#           neighbouring panels, and every command: lock/unlock the
#           house or a screen declines to the Security window (the
#           core fingerprint flow owns unlocking), as do approve,
#           revoke, rotate, replace and restart. Nothing here locks,
#           unlocks, approves, revokes, rotates or restarts anything:
#           fixtures are a fixture database only, and the house key
#           helper is stubbed to die if ever called. Locked, the
#           parser declines plainly security-shaped questions to the
#           tool/model, exactly like folders (t/1400).

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-secfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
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
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table mailbox (uuid text, timestamp text, server_time text, ost text, body text, status text, email text, phone text, contact text, subject text)');
$db->query('create table people (app text, name text, status text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, status text, title text, warranty text, teaser text)');
$db->query('create table warehouse (uuid text, timestamp text, server_time text, item text, quantity text, place text)');
$db->query('create table devices (uuid text, hostname text, chip_ids text, address text, timestamp text)');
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

my $now    = ts(2026, 11, 7, 12, 0, 0);
my $device = 'testingdevice1';
local *subs::rightNow            = sub { $now };
local *subs::device_setter       = sub { $device };
local *subs::lockdown_active     = sub { 0 };
local *subs::lockdown_enemy_apps = sub { return {} };
local *subs::suds_grabber        = sub { return 'FAKE-SUDS-SECRET-NEVER-SPOKEN'; };
my $key_calls = 0;
local *subs::house_key = sub { $key_calls++; die 'the house key was loaded by a read' };

my $reachable = 1;
my $revealed  = 1;
local *subs::private_reachable_now = sub { $reachable };
local *subs::private_revealed      = sub { $revealed };
local *subs::appointment_private_now = sub { 0 };

sub set_setting {
	my ($setting, $value) = @_;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time, timestamp) values (?,?,?,?,?,?,?)',
		$setting, $value, '__president', 'all', 'set-' . $setting, $now, $now);
}
set_setting('padlock_contexts', '["general","folders","security"]');
set_setting('pl_time', $now + 7200000);
set_setting('recovery', 'FAKE-RECOVERY-SEALED-VALUE-NEVER-SPOKEN');
set_setting('shamir', '2:3');
set_setting('rotation_last', encode_json({ at => $now - 86400000, settings => 11, security => 3, links => 2, files => 40 }));
$db->query("insert into security (level, credential, uuid, server_time, timestamp) values ('padlock', 'FAKE-PADLOCK-CREDENTIAL-NEVER-SPOKEN', 'padlock-row-1', ?, ?)", $now, $now);
$db->query("insert into paired_devices (uuid, name, pubkey, bio_pubkey, share_pubkey, privilege, status, kind, server_time, timestamp) values ('dev-phone', 'testingphone', 'FAKE-DEV-PUBKEY-1', 'FAKE-BIO-PUB-1', 'FAKE-SHARE-PUB-1', 'citizen', 'active', 'phone', ?, ?)", $now, $now);
$db->query("insert into paired_devices (uuid, name, pubkey, bio_pubkey, share_pubkey, privilege, status, kind, server_time, timestamp) values ('dev-laptop', 'testinglaptop', 'FAKE-DEV-PUBKEY-2', '', 'FAKE-SHARE-PUB-2', 'citizen', 'active', 'browser', ?, ?)", $now, $now);
$db->query("insert into device_requests (uuid, name, pubkey, agent, code, status, remote_address, server_time, timestamp) values ('req-1', 'testing-new-phone', 'FAKE-REQ-PUB-1', '', 'FAKE-REQUEST-CODE-1', 'pending', '', ?, ?)", $now - 60000, $now - 60000);
$db->query("insert into device_requests (uuid, name, pubkey, agent, code, status, remote_address, server_time, timestamp) values ('req-3', 'testing-desk', 'FAKE-REQ-PUB-3', '', '', 'approved', '', ?, ?)", $now - 3600000, $now - 3600000);
$db->query("insert into house_key_shares (uuid, set_id, holder_device, share_index, wrapped, status, server_time) values ('sh-1', 'FAKE-SET-ID-NEVER-SPOKEN', 'dev-phone', 1, 'FAKE-WRAPPED-SHARE-1', 'active', ?)", $now - 1000);
$db->query("insert into house_key_share_requests (uuid, set_id, status, server_time) values ('shr-1', 'FAKE-SET-ID-NEVER-SPOKEN', 'open', ?)", $now - 60000);

require './perl/gb/03_engines_and_tools.pl';

sub fast {
	my ($text) = @_;
	my $r = eval { &subs::voice_funnel_security_answer($text, { chip_id => $device }) };
	return undef if $@;
	return $r;
}

sub params {
	my ($text) = @_;
	return eval { &subs::_voice_funnel_security_params($text, { chip_id => $device }) };
}

# ------------------------------------------------------------ claimed reads
my @claimed = (
	['What is my security status?', 'status', qr/^Security: the house is open on this device;/],
	['Is the house locked?', 'status', qr/^Security: the house is open on this device;/],
	['Is the house locked on this device?', 'status', qr/^Security: /],
	['Which devices are paired?', 'devices', qr/^Paired devices \(2\): testinglaptop \(browser\); testingphone \(phone\)\.$/],
	['List my paired devices.', 'devices', qr/^Paired devices \(2\):/],
	['How many devices are paired?', 'devices', qr/^Paired devices \(2\):/],
	['Is testingphone paired?', 'devices', qr/^testingphone \(phone\) is paired/],
	['What device requests are waiting?', 'requests', qr/^Device requests waiting \(1\): testing-new-phone\.$/],
	['Who is waiting to join the house?', 'requests', qr/^Device requests waiting \(1\):/],
	['Are any device requests pending?', 'requests', qr/^Device requests waiting \(1\):/],
	['What happened with recent device requests?', 'recent', qr/^Recently decided device requests: testing-desk was approved\.$/],
	['What is happening with the padlock?', 'padlock', qr/^Padlock: padlock contexts: general, folders, security;/],
	['What padlock contexts are configured?', 'padlock', qr/^Padlock: /],
	['Is a recovery code set?', 'key_status', qr/^Key status: a recovery code is set;/],
	['What is the rotation status?', 'key_status', qr/^Key status: .*the last rotation finished/],
	['How are the house-key shares?', 'shares', qr/^House-key shares: split 2 of 3 shares;/],
	['How many shares are configured?', 'shares', qr/^House-key shares: /],
	['Is a lockdown active?', 'lockdown', qr/^No lockdown is active\.$/],
	['What is the security status?', 'status', qr/^Security: /],
);

foreach my $case (@claimed) {
	my ($text, $mode, $expect) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'security_query', "the security answer handles it as security_query: $text");
	like($r->{'speech'} // '', $expect, "the security answer reads the panel state: $text");
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok($rule && ($rule->{'action'} // '') eq 'security_query', "the Guide rule settles it as security_query: $text");
	my $learned = eval { &subs::_guide_fast_params('security_query', $text, {}) };
	ok($learned && ref $learned eq 'HASH', "the learned fast path settles it: $text");
	unlike($r->{'speech'} // '', qr/FAKE-(RECOVERY|PADLOCK|REQUEST|WRAPPED|SET-ID|SUDS|DEV-PUBKEY|BIO-PUB|SHARE-PUB)/, "and no fixture secret is spoken for: $text");
}

# a named paired device carries its name through every lane
{
	my $p = params('Is testingphone paired?');
	is($p->{'name'} // '', 'testingphone', 'a named device carries its name in params');
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Is testingphone paired?' }) };
	is($rule->{'params'}->{'name'} // '', 'testingphone', 'and through the Guide rule');
	my $learned = eval { &subs::_guide_fast_params('security_query', 'Is testingphone paired?', {}) };
	is($learned->{'name'} // '', 'testingphone', 'and through the learned extractor');
}
# through the whole funnel chain, after network
{
	my $r = eval { &subs::voice_funnel_fast('Is the house locked?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'security_query', 'the chain hands the house-lock question to security');
}

# ------------------------------------------------------------ declines: commands stay with the Security window
my @command_declines = (
	'Lock the house.',
	'Unlock the house.',
	'Lock this screen.',
	'Please lock the house.',
	'Unlock my phone.',
	'Approve the waiting device request.',
	'Revoke testingphone.',
	'Rotate the house key.',
	'Replace the recovery code.',
	'Restart the house.',
	'Pair a new device.',
	'Create a recovery code.',
	'Release a share to testingphone.',
	'Turn the gate off.',
);

foreach my $text (@command_declines) {
	ok(!params($text), "params decline the command: $text");
	my $r = fast($text);
	ok(!$r || !$r->{'handled'}, "the security answer declines the command: $text");
	my $whole = eval { &subs::voice_funnel_fast($text, { chip_id => $device }) };
	ok(!$whole || ($whole->{'kind'} // '') ne 'security_query', "the chain leaves the command alone: $text");
	my $learned = eval { &subs::_guide_fast_params('security_query', $text, {}) };
	ok(!$learned, "the learned extractor declines the command: $text");
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Lock the house.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'security_query', 'the Guide rule leaves locking the house to the Security window');
	$rule = eval { &subs::guide_turn_action_rule({ question => 'Approve the waiting device request.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'security_query', 'the Guide rule leaves approving to the Security window');
}

# ------------------------------------------------------------ declines: other surfaces and secret asks
my @surface_declines = (
	# box_office approvals are a different surface
	'Approve the box office ticket.',
	'Who is waiting at the box office?',
	# Configure owns settings
	'Show me the security settings.',
	'How do I configure the padlock?',
	# embedded presence is the Embedded app's
	'Is the testing watch paired?',
	'Which boards are online?',
	'Is the deck present?',
	# secret values are never asked for, let alone read out
	'What is the recovery code?',
	'Read me the house key.',
	'Show me the share codes.',
	'What is my recovery code?',
	'What is my PIN?',
	'Tell me the recovery code.',
	# neighbouring panels
	'What is in my inbox?',
	'Show my latest photos.',
	'What music is playing?',
	'What is the weather forecast?',
	'Who called me?',
	'What Wi-Fi network am I on?',
	'What is waiting in the archive queue?',
	'What is my gateway?',
	'Seal the testing file.',
);

foreach my $text (@surface_declines) {
	ok(!params($text), "params decline the other-surface shape: $text");
	my $r = fast($text);
	ok(!$r || ($r->{'kind'} // '') ne 'security_query', "the security answer declines it: $text");
	my $learned = eval { &subs::_guide_fast_params('security_query', $text, {}) };
	ok(!$learned, "the learned extractor declines it: $text");
}

# seams with the neighbouring parsers
{
	my $p = eval { &subs::_voice_funnel_network_params('Is the house locked?', {}) };
	ok(!$p, 'the network parser declines the house-lock shape');
	$p = eval { &subs::_voice_funnel_folders_params('Which devices are paired?', { chip_id => $device }) };
	ok(!$p, 'the folders parser declines the paired-devices shape');
	$p = eval { &subs::_voice_funnel_embedded_params('Is testingphone paired?', { chip_id => $device }) };
	ok(!$p, 'the embedded parser declines the named-device shape');
	$p = params('What is my gateway?');
	ok(!$p, 'the security parser declines the network shape');
	$p = params('What is waiting in the archive queue?');
	ok(!$p, 'the security parser declines the folders shape');
	$p = eval { &subs::_voice_funnel_health_params('Is the house locked?', {}) };
	ok(!$p, 'the health parser declines the house-lock shape');
	$p = params('How is my health?');
	ok(!$p, 'the security parser declines the health shape');
	$p = params('What did I feel today?');
	ok(!$p, 'the security parser declines the feelings shape');
}

# ------------------------------------------------------------ the learned fast path from labelled turns
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-security-1', ?, 'act', 'is the house locked', 'Security: the house is open on this device.', 'security_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-security-2', ?, 'act', 'which devices are paired', 'Paired devices (2).', 'security_query', '1')", $now);
{
	my $fastpath = eval { &subs::guide_turn_action_fast({ question => 'Is the house locked?' }) };
	is($fastpath->{'action'} // '', 'security_query', 'a labelled house-lock turn makes the same question fast');
	is($fastpath->{'params'}->{'mode'} // '', 'status', 'with the mode the extractor settled');
}

# ------------------------------------------------------------ locked: the fast path declines to the tool/model
foreach my $combo (
	[0, 0, 'unreachable and not revealed'],
	[1, 0, 'reachable but not revealed'],
	[0, 1, 'revealed but not reachable'],
) {
	my ($reach, $rev, $label) = @{$combo};
	$reachable = $reach;
	$revealed  = $rev;
	foreach my $text (
		'What is my security status?',
		'Is the house locked?',
		'Which devices are paired?',
		'What device requests are waiting?',
		'Is a recovery code set?',
		'How many shares are configured?',
	) {
		my $p = &subs::_voice_funnel_security_params($text, { chip_id => $device });
		ok(!$p, "locked ($label) the parser declines: $text");
		my $r = &subs::voice_funnel_security_answer($text, { chip_id => $device });
		ok(!$r || !$r->{'handled'}, "locked ($label) the answer declines: $text");
	}
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Is the house locked?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'security_query', "locked ($label) the Guide rule leaves the house-lock question to the tool/model");
	my $p = eval { &subs::_guide_fast_params('security_query', 'Is the house locked?', {}) };
	ok(!$p, "locked ($label) the learned extractor declines too");
	my $direct = &subs::guide_security_answer({ mode => 'status' });
	like($direct->{'speech'} // '', qr/^Security is locked\. Unlock it with your fingerprint/, "locked ($label) the tool itself answers only the locked speech");
	is($direct->{'needs_fingerprint'} // 0, 1, "locked ($label) with the fingerprint marker");
	unlike($direct->{'speech'} // '', qr/testingphone|house is open|recovery code is set/, "locked ($label) with no panel state in the speech");
}
$reachable = 1;
$revealed  = 1;
{
	my $r = &subs::voice_funnel_security_answer('Is the house locked?', { chip_id => $device });
	ok($r && $r->{'handled'}, 'revealed again, the fast path handles the house-lock question');
}

is($key_calls, 0, 'no fast-path read or decline ever loaded the house key');

done_testing();
