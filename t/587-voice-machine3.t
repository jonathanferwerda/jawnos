#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/MachineVoice.pm perl/gb/11_voice_actions_system.pl lib/JawnOS/Routes/manager_device.pm lib/JawnOS/Controller/manager_device.pm lib/JawnOS/Routes/manager_embedded.pm lib/JawnOS/Controller/manager_embedded.pm lib/JawnOS/Routes/manager_folders2.pm lib/JawnOS/Controller/manager_folders2.pm lib/JawnOS/Routes/manager_security.pm lib/JawnOS/Controller/manager_security.pm lib/JawnOS/Routes/manager_misc2.pm lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_configure2.pm lib/JawnOS/Controller/manager_configure2.pm lib/JawnOS/Controller/manager_misc14.pm perl/help/topics_devices.pl perl/help/topics_functions.pl public/js/manager/websocket/00_console_router.js
# covers:    The wave-3 machine resolver: the flashlight, the archive queue, a
#           peer's room for a sync, a backup check, board presence, the keyboard
#           sheet, the house lock, the internet, the last test report, the
#           database, a restart, NFC, a wifi firmware push and dictation. Each
#           row accepts several phrasings, declines when the words are
#           ambiguous or the house holds no reading, and every declared app
#           action names a route that exists. Writes (the flashlight, a wifi
#           push, a restart) stage a confirm; the restart is pinned for it.
#           The three gap fills are pinned too: NFC and dictation have console
#           handlers, and the wifi OTA route pushes the staged firmware.
use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib", "$FindBin::Bin/../qa/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use Probe;

require 'JawnOS/Domain/MachineVoice.pm';
require './perl/gb/11_voice_actions_system.pl';

# ---- the routes a declared action may name ----------------------------------
my $root = JawnOSTest::root();
my %ROUTE = map { lc($_->{'method'}) . ' ' . $_->{'path'} => $_ } @{ Probe::routes($root) };

# ---- the app actions, with a canned reading each ---------------------------
# The fake executor runs the entry's own speech sub over this data, so the
# resolver test exercises the words a person would hear, not a stand-in.
my %DATA = (
	'embedded/flashlight'          => { ok => 1, state => 'on' },
	'folders/queue'                => { status => 'ok', jobs => [
		{ state => 'inactive' }, { state => 'active' }, { state => 'finished' },
	] },
	'folders/space'                => { ok => 1, host => 'Laptop', free_bytes => 128849018880, free_human => '120 GB', enough => 1 },
	'configure/backup_verify'      => { ok => 1, checked => 3, note => 'Backup verification passed - 3 - now' },
	'embedded/presence'            => { ok => 1, name => 'Deck', purpose => 'teletype', online => 1 },
	'help/shortcuts'               => { ok => 1, groups => [
		{ id => 'windows', title => 'Windows', rows => [
			[ 'Super+Q', 'Close the front window' ],
			[ 'Super+Down', 'Minimise the front window' ],
		] },
	] },
	'security/lock_state'          => { ok => 1, locked => 1, lockdown => 0 },
	'network/internet'             => { ok => 1, online => 1 },
	'configure/qa_report'          => { ok => 1, reports => [
		{ kind => 'nightly', status => 'ok', stamp => '20251202T040000Z' },
	] },
	'configure/database'           => { ok => 1, integrity => [], data_damage => 0 },
	'embedded/nfc'                 => { ok => 1, started => 1 },
	'embedded/ota_wifi'            => { success => 1, version => 'v1.2.3', result => 'accepted' },
	'notes/dictate'                => { ok => 1, started => 1 },
);

our %CALLS;

sub Manager::app_action_execute {
	my ($c, $action, $opts) = @_;
	my $key = ($action->{'app'} // '') . '/' . ($action->{'do'} // '');
	push @{ $CALLS{$key} }, { %{ $action->{'params'} || {} } };
	my ($entry) = grep { ($_->{'app'} // '') eq ($action->{'app'} // '') && ($_->{'do'} // '') eq ($action->{'do'} // '') } @gb::app_actions;
	return { ok => 0, error => 'I do not know that action.' } unless $entry;
	# A write is held for the next utterance, exactly as the real bridge does.
	if (($entry->{'kind'} // 'read') ne 'read') {
		return {
			ok => 0, confirm => 1,
			staged => { app => $entry->{'app'}, do => $entry->{'do'}, params => $action->{'params'} || {} },
			speech => ($entry->{'confirm'} || 'Confirm that and I will.') . ' Say yes to confirm.',
		};
	}
	my $data = $DATA{$key};
	return { ok => 0, error => 'no reading' } unless defined $data;
	my $speech = ref $entry->{'speech'} eq 'CODE'
		? $entry->{'speech'}->($data, $action->{'params'} || {})
		: ($entry->{'desc'} || 'Done') . '.';
	return { ok => 1, speech => $speech, data => $data, app => $entry->{'app'}, do => $entry->{'do'} };
}

local *subs::controller_builder = sub { bless {}, 'FakeCtl' };

sub answer { return &subs::voice_machine_answer($_[0], { chip_id => 'device123' }) }

# ============================================================ the action registry
my %EXPECT = (
	'embedded/flashlight'     => [ 'write', 'post', '/manager/device/flashlight' ],
	'folders/queue'           => [ 'read',  'get',  '/manager/folders/archive' ],
	'folders/space'           => [ 'read',  'get',  '/manager/folders/cloud/peer_space' ],
	'configure/backup_verify' => [ 'read',  'post', '/manager/configure/backup_verify' ],
	'embedded/presence'       => [ 'read',  'get',  '/manager/embedded/presence' ],
	'help/shortcuts'          => [ 'read',  'get',  '/manager/device/keyboard_shortcuts' ],
	'security/lock_state'     => [ 'read',  'get',  '/manager/security/lock_state' ],
	'network/internet'        => [ 'read',  'get',  '/manager/network/internet' ],
	'configure/qa_report'     => [ 'read',  'get',  '/manager/configure/qa_report_latest' ],
	'configure/database'      => [ 'read',  'get',  '/manager/configure/database_doctor' ],
	'security/restart'        => [ 'write', 'post', '/manager/president/restart' ],
	'embedded/nfc'            => [ 'read',  'post', '/manager/device/nfc_scan' ],
	'embedded/ota_wifi'       => [ 'write', 'post', '/manager/embedded/ota_uploader_wifi' ],
	'notes/dictate'           => [ 'read',  'post', '/manager/device/dictate' ],
);

for my $key ( sort keys %EXPECT ) {
	my ($kind, $method, $route) = @{ $EXPECT{$key} };
	my ($entry) = grep { ($_->{'app'} // '') . '/' . ($_->{'do'} // '') eq $key } @gb::app_actions;
	ok($entry, "the action $key is declared");
	next unless $entry;
	is($entry->{'kind'}, $kind, "$key is a $kind");
	is(lc($entry->{'method'}), $method, "$key uses $method");
	is($entry->{'route'}, $route, "$key names $route");
	ok($ROUTE{ lc($method) . ' ' . $route }, "the route $method $route exists");
	if ($kind eq 'write') {
		ok(defined $entry->{'confirm'} && length $entry->{'confirm'}, "$key carries a confirm");
	}
}

# ============================================================ the natural speech
# [ phrase, expected kind, speech regexp, check ]
my @CASES = (
	# 177 flashlight
	[ 'turn on the flashlight', 'flashlight', qr/flashlight/i, sub { ok($_[0]->{'staged'}, 'the flashlight waits for a confirm') } ],
	[ 'turn the flashlight on', 'flashlight', qr/flashlight/i, undef ],
	[ 'switch off the torch', 'flashlight', qr/flashlight/i, undef ],
	# 185 archive queue
	[ "what's waiting in the archive queue", 'archive_queue', qr/2 jobs waiting in the archive queue/i, undef ],
	[ 'anything queued for the archive', 'archive_queue', qr/archive queue/i, undef ],
	[ 'how many archive jobs are pending', 'archive_queue', qr/archive queue/i, undef ],
	# 187 room for the sync
	[ 'how much room does the laptop have for the sync', 'disk_room', qr/Laptop has 120 GB free/i, undef ],
	[ 'free space on the laptop', 'disk_room', qr/Laptop has 120 GB free/i, undef ],
	[ 'how much disk space is left on the server', 'disk_room', qr/Laptop has 120 GB free/i, undef ],
	# 189 backup sound
	[ 'is my backup sound', 'backup', qr/backups are sound; 3 snapshots verified/i, undef ],
	[ 'are the backups healthy', 'backup', qr/backups are sound/i, undef ],
	[ 'did the backup pass', 'backup', qr/backups are sound/i, undef ],
	# 192 board presence
	[ 'is the deck online', 'presence', qr/Deck is online/i, undef ],
	[ 'is the watch connected', 'presence', qr/Deck is online/i, undef ],
	[ 'are the boards up', 'presence', qr/Deck is online/i, undef ],
	# 197 shortcut
	[ "what's the shortcut for closing a window", 'shortcut', qr/Press Super\+Q to close the front window/i, undef ],
	[ 'how do i close a window with the keyboard', 'shortcut', qr/Super\+Q/i, undef ],
	[ 'what key minimises a window', 'shortcut', qr/Press Super\+Down/i, undef ],
	# 234 house locked
	[ 'is the house locked', 'lock', qr/house is locked/i, undef ],
	[ 'are we locked', 'lock', qr/house is locked/i, undef ],
	[ 'is there a lockdown', 'lock', qr/house is locked/i, undef ],
	# 237 internet
	[ 'is the internet up', 'internet', qr/internet is up/i, undef ],
	[ 'do we have internet', 'internet', qr/internet is up/i, undef ],
	[ 'is the network working', 'internet', qr/internet is up/i, undef ],
	# 239 last test report
	[ 'show me the last test report', 'qa_report', qr/last test report,.*passed/i, undef ],
	[ 'what did the last qa run say', 'qa_report', qr/nightly run, passed/i, undef ],
	[ 'how did the tests go', 'qa_report', qr/passed/i, undef ],
	# 240 database
	[ 'check the database', 'database', qr/database passes its integrity check/i, undef ],
	[ 'is the database okay', 'database', qr/integrity check/i, undef ],
	[ 'run a database integrity check', 'database', qr/integrity check/i, undef ],
	# 238 restart (must confirm)
	[ 'restart the house', 'restart', qr/restart the house/i, sub {
		ok($_[0]->{'staged'}, 'the restart is held for a confirm');
		like($_[0]->{'speech'}, qr/say yes to confirm/i, 'and asks for a yes');
	} ],
	[ 'reboot jawnos', 'restart', qr/restart the house/i, undef ],
	[ 'restart the server', 'restart', qr/restart the house/i, undef ],
	# 178 gap: NFC
	[ 'scan this nfc tag', 'nfc', qr/started the nfc reader/i, undef ],
	[ 'read this tag', 'nfc', qr/tap the tag now/i, undef ],
	[ 'tap an nfc tag', 'nfc', qr/nfc reader/i, undef ],
	# 193 gap: wifi firmware
	[ 'update the watch over wifi', 'firmware', qr/wifi/i, sub { ok($_[0]->{'staged'}, 'the firmware push waits for a confirm') } ],
	[ 'send the firmware to the deck wirelessly', 'firmware', qr/wifi/i, undef ],
	[ 'push the firmware to the pico over wifi', 'firmware', qr/wifi/i, undef ],
	# 200 gap: dictation
	[ 'start dictating into the note', 'dictate', qr/dictating into the note/i, undef ],
	[ 'dictate a note', 'dictate', qr/dictating into the note/i, undef ],
	[ 'transcribe into the note', 'dictate', qr/dictating into the note/i, undef ],
);

for my $case ( @CASES ) {
	my ($text, $kind, $re, $check) = @{$case};
	my $r = answer($text);
	ok($r && $r->{'handled'}, 'answers: "' . $text . '"');
	is($r->{'kind'}, $kind, 'names ' . $kind . ': "' . $text . '"') if $r;
	like($r->{'speech'} // '', $re, 'speech: "' . $text . '"') if $r && $re;
	$check->($r) if $r && $check;
}

# A decline for every row: ambiguous, another app's shape, or no data.
my @DECLINES = (
	'turn on the kitchen light',          # the house, not the torch
	"what's in the archive folder",       # the folder, not the queue
	'how much room is there',             # no machine named
	'when is my next backup',             # not a soundness question
	'is the printer online',              # not an embedded board
	'close this window',                  # an action, not a shortcut question
	'lock the house',                     # a command, not a state question
	'is the wifi up',                     # the radio, not the internet
	'show me the last report',            # no test named
	'check the database backup',          # both rows, so neither guesses
	'restart the music',                  # one app, not the house
	'scan this document',                 # the scanner, not NFC
	'update the app over wifi',           # not a board
	'dictate a meeting',                  # not a note
	'turn the flashlight on and off',     # both states at once
);
for my $text ( @DECLINES ) {
	ok(!defined answer($text), 'declines: "' . $text . '"');
}

# ============================================================ the three gap fills
# 178: the route names the console verb and the page has a handler for it.
is($ROUTE{'post /manager/device/nfc_scan'}{'action'} // '', 'action_99722', 'NFC has a json route');
my $router = read_file("$root/public/js/manager/websocket/00_console_router.js");
like($router, qr/^\s*nfcListen\s*:\s*function/m, 'the page has an NFC console handler');
like($router, qr/nfcListener\(\)/, 'the handler starts the Web NFC reader');

# 193: the wifi OTA route pushes the staged firmware server-side.
my $embedded = read_file("$root/lib/JawnOS/Controller/manager_embedded.pm");
like($embedded, qr/firmware_push\(\{/, 'the wifi OTA route calls firmware_push');
like($embedded, qr/staged image/, 'and documents the server-side staged image');
is($ROUTE{'post /manager/embedded/ota_uploader_wifi'}{'action'} // '', 'action_43620', 'the wifi OTA route is the panel route');
my ($wf) = grep { ($_->{'app'} // '') eq 'embedded' && ($_->{'do'} // '') eq 'ota_wifi' } @gb::app_actions;
is($wf->{'speech'}->({ success => 1, version => 'v9' }, { device => 'watch' }),
	'I sent the firmware to watch, version v9.', 'the wifi push speaks what it sent');

# 200: dictation asks the page to start, and has a handler for it.
is($ROUTE{'post /manager/device/dictate'}{'action'} // '', 'action_99723', 'dictation has a json route');
like($router, qr/^\s*dictateNote\s*:\s*function/m, 'the page has a dictation console handler');
like($router, qr/#notes_edit_view \.text_editor/, 'the handler aims at the note editor');
my ($dict) = grep { ($_->{'app'} // '') eq 'notes' && ($_->{'do'} // '') eq 'dictate' } @gb::app_actions;
like($dict->{'speech'}->({ ok => 1, started => 1 }, {}), qr/dictating into the note/i,
	'the dictation action says what started');

# ============================================================ direct speech checks
sub speech_for {
	my ($app, $do, $data, $params) = @_;
	my ($e) = grep { ($_->{'app'} // '') eq $app && ($_->{'do'} // '') eq $do } @gb::app_actions;
	return $e ? $e->{'speech'}->($data, $params || {}) : '';
}

is(speech_for('embedded', 'flashlight', { state => 'off' }, {}), 'The flashlight is off.',
	'the flashlight speaks off');
is(speech_for('security', 'restart', { ok => 1, status => 'restarting' }, {}), 'The house is restarting.',
	'the restart speaks once it runs');
is(speech_for('configure', 'database', { integrity => ['row 4 is unreadable'], data_damage => 1 }, {}),
	'The database reported a problem. row 4 is unreadable', 'the database names a problem');
is(speech_for('configure', 'qa_report', { reports => [] }, {}), 'There is no test report yet.',
	'the QA action declines an empty report tree');
is(speech_for('folders', 'queue', { jobs => [] }, {}), 'The archive queue is empty.',
	'the archive queue speaks an empty queue');

# The restart controller answers JSON when the bridge asks for it, and is guarded.
my $misc14 = read_file("$root/lib/JawnOS/Controller/manager_misc14.pm");
like($misc14, qr/param\('json'\)/, 'the restart route answers JSON for the bridge');
like($misc14, qr/status => 'restarting'/, 'and says it is restarting');
like($misc14, qr/not signed in/, 'the restart route refuses a stranger');

# The domain loader names every helper (t/91 pins the map; this is the local claim).
ok(eval { subs::provides('_machine_flashlight') }, 'the machine helpers are in the domain loader');

done_testing;
