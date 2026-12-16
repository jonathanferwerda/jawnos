# tests-for: lib/JawnOS/Domain/GuidePrivate.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideFolders.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part31.pm lib/JawnOS/Manager/Part27.pm lib/JawnOS/Domain/Ai.pm public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js public/js/universal/03_unlock_requests_media_locks.js public/js/universal/06_biometric_unlock.js public/js/manager/security/01_house_key.js templates/locked_screen/script.html.ep
# covers:    the private unlock core - the one gate (private_reachable_now &&
#           private_revealed), the folders contract markers
#           (needs_fingerprint locked / ephemeral revealed), one 30s padlock
#           episode per device with attempts counted from padlock_bio_fail
#           rows (+ explicit notes), timeout and 5-failure terminal "Locked.",
#           success via the ordinary media_unlock grant (window from
#           me/activity_timeout, no parallel timeout), and private verbs
#           recognised for the executor interrupt. Fixtures only: stubbed
#           gate, stubbed clock, temp sqlite - never a real fingerprint,
#           padlock relay or phone.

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
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-privunlock-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table guide_turn (uuid text, timestamp text, device text, person text, conversation text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, action_result_uuid text, verdict text, verdict_at text, outcome text, outcome_at text, model text, fallback text, latency_ms text, path text, cache_hit text, rescue text, error text)');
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

my $now = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };

my $DEVICE = 'testdevice1';
my $reachable = 1;
my $revealed  = 0;
local *subs::private_reachable_now = sub { $reachable };
local *subs::private_revealed      = sub { $revealed };
local *subs::device_setter         = sub { $DEVICE };
local *subs::setting_grabber       = sub {
	my ($a) = @_;
	return '-1h' if ref $a eq 'HASH' && ($a->{'app'} // '') eq 'me' && ($a->{'setting'} // '') eq 'activity_timeout';
	return undef;
};
local *subs::padlock_request_store = sub { return 'testrequest1' };
# subs::db_insert/db_query run against the temp sqlite above via JawnOSTest's
# holder; guide_private_* use them directly.

sub grant_row {
	my ($until) = @_;
	$db->query('insert into cache (uuid, context, app, device, data, timestamp, server_time) values (?,?,?,?,?,?,?)',
		'grant' . int(rand(1e9)), 'media_unlock', 'private', $DEVICE,
		&subs::encode_json({ token => 't', until => $until }), $now, $now);
}
sub bio_fail_row {
	my ($at) = @_;
	$db->query('insert into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)',
		'10.0.0.1:' . int(rand(1e9)), 'padlock_bio_fail', '__president', $at, $at);
}
sub episode_rows {
	my $r = $db->query("select count(*) as n from cache where context = 'guide_private_unlock' and device = ?", $DEVICE)->hash;
	return $r->{'n'};
}

# ------------------------------------------------------------ the one gate
ok(!&subs::guide_private_open($DEVICE), 'locked: reachable but not revealed is shut');
$revealed = 1; $reachable = 0;
ok(!&subs::guide_private_open($DEVICE), 'locked: revealed but not reachable is shut');
$reachable = 1;
ok(&subs::guide_private_open($DEVICE), 'open: reachable and revealed is the one gate');
$revealed = 0;

# ------------------------------------------------------------ private verbs
ok(&subs::guide_private_verb('folders_query'), 'folders_query is a private verb');
ok(&subs::guide_private_verb('gallery_query'), 'gallery_query is a private verb');
ok(!&subs::guide_private_verb('weather'), 'weather is not a private verb');
ok(!&subs::guide_private_verb(undef), 'no verb is not a private verb');

# ------------------------------------------------------------ folders contract
{
	my $r = &subs::guide_folders_answer({ mode => 'queue' });
	ok($r && $r->{'ok'} && $r->{'needs_fingerprint'}, 'locked folders answer carries needs_fingerprint');
	like($r->{'speech'} // '', qr/fingerprint/, 'locked folders speech names the fingerprint');
	ok(!$r->{'ephemeral'}, 'locked folders answer is not ephemeral data');
	$revealed = 1;
	$r = &subs::guide_folders_answer({ mode => 'queue' });
	ok($r && $r->{'ok'} && $r->{'ephemeral'}, 'revealed folders answer carries ephemeral');
	ok(!$r->{'needs_fingerprint'}, 'revealed folders answer needs no fingerprint');
	$revealed = 0;
}

# ------------------------------------------------------------ one episode, 30s
my $ep = &subs::guide_private_unlock_begin({ device => $DEVICE, conversation => 'conv1', question => 'what is in my folders queue' });
ok($ep && $ep->{'episode'}, 'an episode begins');
is($ep->{'deadline'} - $ep->{'started'}, 30_000, 'the episode window is 30s');
is($ep->{'max_attempts'}, 5, 'the episode allows 5 attempts');
is(episode_rows(), 1, 'one episode row stands for the device');
my $ep2 = &subs::guide_private_unlock_begin({ device => $DEVICE, conversation => 'conv1', question => 'again' });
is(episode_rows(), 1, 'a new episode replaces, never stacks');

{
	my $s = &subs::guide_private_unlock_status($DEVICE);
	is($s->{'state'}, 'pending', 'a fresh episode is pending');
	ok($s->{'remaining_ms'} > 0 && $s->{'remaining_ms'} <= 30_000, 'pending reports the remaining window');
}

# counted failures: explicit notes only (no bio rows yet)
&subs::guide_private_unlock_note_failure($DEVICE);
&subs::guide_private_unlock_note_failure($DEVICE);
{
	my $s = &subs::guide_private_unlock_status($DEVICE);
	is($s->{'attempts'}, 2, 'two noted failures counted');
	is($s->{'state'}, 'pending', 'two failures still pending');
}

# ------------------------------------------------------------ 5 fails => Locked.
&subs::guide_private_unlock_note_failure($DEVICE);
&subs::guide_private_unlock_note_failure($DEVICE);
&subs::guide_private_unlock_note_failure($DEVICE);
{
	my $s = &subs::guide_private_unlock_status($DEVICE);
	is($s->{'state'}, 'locked', 'five counted failures lock the episode');
	is($s->{'reason'}, 'attempts', 'the lock reason is attempts');
	is($s->{'speech'}, 'Locked.', 'the terminal reply is exactly Locked.');
	is(episode_rows(), 0, 'the spent episode row is cleared');
}

# ------------------------------------------------------------ bio_fail rows count too
$ep = &subs::guide_private_unlock_begin({ device => $DEVICE, conversation => 'conv1', question => 'q' });
bio_fail_row($now + 1000);
bio_fail_row($now + 2000);
{
	my $s = &subs::guide_private_unlock_status($DEVICE);
	is($s->{'attempts'}, 2, 'padlock_bio_fail rows since the episode start counted');
}

# ------------------------------------------------------------ 30s timeout => Locked.
$now += 30_001;
{
	my $s = &subs::guide_private_unlock_status($DEVICE);
	is($s->{'state'}, 'locked', 'past the deadline the episode is locked');
	is($s->{'reason'}, 'timeout', 'the lock reason is timeout');
	is($s->{'speech'}, 'Locked.', 'timeout answers Locked.');
	is(episode_rows(), 0, 'the timed-out episode row is cleared');
}
$now -= 30_001;

# ------------------------------------------------------------ success mirrors the grant
$ep = &subs::guide_private_unlock_begin({ device => $DEVICE, conversation => 'conv1', question => 'what is in my folders queue' });
$revealed = 1;
grant_row($now + 3_600_000);   # me/activity_timeout stub is -1h; this row is the ordinary media_unlock grant shape
{
	my $until = &subs::guide_private_grant_until($DEVICE);
	is($until, $now + 3_600_000, 'grant until read from the media_unlock row');
	my $s = &subs::guide_private_unlock_status($DEVICE);
	is($s->{'state'}, 'open', 'a standing grant opens the episode');
	is(episode_rows(), 0, 'the opened episode is spent');
	my $rows = &subs::guide_private_ephemeral_list($DEVICE, 'conv1');
	ok((grep { ($_->{'question'} // '') eq 'what is in my folders queue' } @{$rows}), 'the pending question graduated into ephemeral context');
}
# inactivity expiry: the grant's own until passes, revealed falls with it
$now += 3_600_001;
$revealed = 0;
{
	is(&subs::guide_private_grant_until($DEVICE), 0, 'an expired grant until reads as no grant (activity window mirrored, no parallel timeout)');
	is(&subs::guide_private_ephemeral_list($DEVICE, 'conv1')->[0], undef, 'ephemeral context is gone once the grant expires');
}
$now -= 3_600_001;
$revealed = 0;

# ------------------------------------------------------------ wiring (static)
my $act = read_file('lib/JawnOS/Controller/manager_help.pm');
like($act, qr/guide_private_verb\(\$verb\)/, 'act interrupts on a private verb before opening a turn');
like($act, qr/guide_private_unlock_prompt/, 'act initiates the padlock prompt for mode private');
like($act, qr/needs_fingerprint => 1/, 'act carries the needs_fingerprint marker');
like($act, qr/ephemeral => 1/, 'act carries the ephemeral marker while open');
my $part31 = read_file('lib/JawnOS/Manager/Part31.pm');
like($part31, qr/sub guide_private_unlock_prompt/, 'the Manager prompt helper exists in Part31');
like($part31, qr/padlock_request_store\(\$device, 'private'/, 'the prompt stores a padlock request for mode private');
like($part31, qr/padlock_key_show_relay/, 'the prompt relays to the requesting device');
my $part27 = read_file('lib/JawnOS/Manager/Part27.pm');
like($part27, qr/guide_private_ephemeral_purge/, 'private_relock purges ephemeral history');
my $help_js = read_file('public/js/manager/help/02_converse_coding_wiring.js');
like($help_js, qr/result\.needs_fingerprint/, 'the browser step loop interrupts on needs_fingerprint');
like($help_js, qr/result\.ephemeral/, 'the browser step loop keeps ephemeral answers ephemeral');
my $uni = read_file('public/js/universal/03_unlock_requests_media_locks.js');
like($uni, qr/helpPrivatePurgeEphemeral/, 'the private refresh purge hook fires on relock');
my $ai = read_file('lib/JawnOS/Domain/Ai.pm');
like($ai, qr/guide_private_unlock_begin/, 'the voice path begins an unlock episode');
like($ai, qr/guide_private_ephemeral_store/, 'the voice path stores ephemeral context instead of the ledger');

# ------------------------------------------------------------ unlock latency
# The requested app opens before any other surface is redrawn, the redraws
# follow on idle, one grant delivered twice (websocket + reply token) redraws
# once, and the local reader's result is polled tight over the same ~21s
# window it always had - so a fingerprint opens its page in hundreds of
# milliseconds, not seconds.
my $refresh = substr($uni, index($uni, 'function jawnosPrivateRefresh'));
my $grabber_at = index($refresh, 'appointmentGrabber(app, ts)');
my $calculator_at = index($refresh, 'calculator();');
ok($grabber_at > -1 && $calculator_at > -1 && $grabber_at < $calculator_at,
	'the asked-for app opens before the timeline redraw');
like($refresh, qr/requestIdleCallback\(redraw/, 'the other surfaces redraw on idle, after the app opens');
like($refresh, qr/jawnosPrivateOpenedAt/, 'a grant delivered twice redraws once (coalesced)');
my $uni06 = read_file('public/js/universal/06_biometric_unlock.js');
ok(index($uni06, 'poll(token, tries + 1, attempt); }, 120)') > -1 && index($uni06, 'tries > 180') > -1,
	'local fingerprint poll ticks at 120ms over the same ~21s window');
my $locked = read_file('templates/locked_screen/script.html.ep');
ok(index($locked, 'poll(token, tries + 1, attempt); }, 120)') > -1 && index($locked, 'tries > 180') > -1,
	'the locked page fingerprint poll ticks at 120ms over the same ~21s window');
ok(index($uni06, "say((e === 'timeout') ? ''") > -1,
	'a fingerprint timeout on any padlock hides the being-read message instead of saying try again');
ok(index($uni06, "e === 'not accepted' && attempt <= max_retries") > -1 && index($uni06, "e === 'timeout' && mode") == -1,
	'a timeout is not retried into a fresh being-read message');
ok(index($uni06, "if (err_code === 'timeout' || err_code === 'cancelled') { note.text(''); }") > -1,
	'a phone prompt that times out (reported cancelled) clears its status line on any padlock');
ok(index($locked, "note.textContent = (e === 'timeout') ? ''") > -1 && index($locked, "e === 'not accepted' && attempt <= max_retries") > -1,
	'the locked screen padlock hides its being-read message on timeout too');
ok(index($uni06, 'No fingerprint was read') == -1 && index($locked, 'No fingerprint was read') == -1,
	'neither padlock copy leaves a try-again message behind after a timeout');
my $house_key = read_file('public/js/manager/security/01_house_key.js');
ok(index($house_key, 'setTimeout(poll, 150)') > -1 && index($house_key, 'tries++ > 140') > -1,
	'the security reader poll ticks at 150ms over the same ~21s window');
ok(index($house_key, "if (e === 'not accepted' && attempt <= max_retries)") > -1,
	'the security door does not retry a fingerprint timeout into another read');
ok(index($house_key, "if (e && e.error === 'timeout') { hideAskStatus(st); return; }") > -1,
	'the security door hides its being-read toast on a reader timeout instead of asking the phone');
ok(index($house_key, "if (err_code === 'timeout' || err_code === 'cancelled') { hideAskStatus(st); }") > -1 && index($house_key, 'return s.show();') > -1,
	'a security-door phone prompt that times out hides the toast, and the next press shows it again');

diag('episode window 30s, max attempts 5, grant mirrored from media_unlock/activity_timeout');
done_testing();
