package subs;

# Wave 3, the machine: devices, folders/archive, backups, embedded boards, QA,
# security, network and dictation. The fast path calls this after the errand
# resolver; a question with no data returns undef and the Guide keeps the turn.
#
# This is a natural-language funnel, not a command parser: each helper accepts
# the phrasings a person actually uses and declines when the words are
# ambiguous or the house holds no reading. A write still runs through the app's
# declared action and its own route; a voice turn stages it for the next "yes".
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

# Lowercased, with the punctuation that would split a word removed. The
# apostrophe and hyphen are kept ("what's", "t-deck").
sub _machine_flat($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/\x{2018}|\x{2019}/'/g;
	$s =~ s/[^\p{L}\p{N}'\-\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# Run one declared app action through the same bridge the Guide uses. A voice
# turn is marked so a write is held for the next utterance; a read runs now.
sub _machine_app_action($app, $do, $params, $meta) {
	my $c = eval { &subs::controller_builder() };
	return undef unless $c;
	my $r = eval {
		&Manager::app_action_execute($c, {
			action => 'app',
			app    => $app,
			do     => $do,
			params => (ref $params eq 'HASH' ? $params : {}),
		}, {
			voice   => 1,
			chip_id => (defined $meta && ref $meta eq 'HASH' ? ($meta->{'chip_id'} // '') : ''),
		});
	};
	return ref $r eq 'HASH' ? $r : undef;
}

# A handled read or a staged write is worth speaking; an error with no confirm
# step is not (the house may simply hold no reading), so the Guide keeps it.
sub _machine_spoken($r, $kind) {
	return undef unless ref $r eq 'HASH';
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	if ($r->{'ok'} || $r->{'confirm'}) {
		return { handled => 1, kind => $kind, speech => $speech,
			($r->{'staged'} ? (staged => $r->{'staged'}) : ()) };
	}
	return undef;
}

# ---- 177. the flashlight ----------------------------------------------------
# "Turn on the flashlight", "turn the flashlight on", "switch off the torch".
# The noun is part of the shape: "turn on the lights" is the house, not the
# handset's torch, and is left to the Guide. A question ("is the flashlight on")
# is not a command.
sub _machine_flashlight($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:flashlight|flash light|torch)\b/;
	return undef if $low =~ /^(?:is|are|does|did|was|were|what|how|why|where|when|who)\b/;
	my $state;
	if ($low =~ /\bturn\s+(?:the\s+)?(?:flashlight|flash light|torch)\s+(on|off)\b/) { $state = $1; }
	elsif ($low =~ /\bturn\s+(on|off)\s+(?:the\s+)?(?:flashlight|flash light|torch)\b/) { $state = $1; }
	elsif ($low =~ /\b(?:switch|put)\s+(on|off)\s+(?:the\s+)?(?:flashlight|flash light|torch)\b/) { $state = $1; }
	elsif ($low =~ /\b(?:switch|put)\s+(?:the\s+)?(?:flashlight|flash light|torch)\s+(on|off)\b/) { $state = $1; }
	elsif ($low =~ /\b(?:flashlight|flash light|torch)\s+(on|off)\b/) { $state = $1; }
	return undef unless defined $state && length $state;
	# "on and off" is not a state.
	return undef if $low =~ /\bon\s+and\s+off\b/ || $low =~ /\boff\s+and\s+on\b/;
	my $r = _machine_app_action('embedded', 'flashlight', { state => $state }, $meta);
	return _machine_spoken($r, 'flashlight');
}

# ---- 185. the archive queue -------------------------------------------------
# "What's waiting in the archive queue?", "anything queued for the archive?",
# "how many archive jobs are pending?". A question about the archive folder's
# contents is not the queue and is left to the Guide.
sub _machine_archive_queue($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\barchive\b/;
	return undef unless $low =~ /\b(?:queue|queued|waiting|pending|backlog|jobs?)\b/;
	my $r = _machine_app_action('folders', 'queue', {}, $meta);
	return _machine_spoken($r, 'archive_queue');
}

# ---- 187. room for the sync -------------------------------------------------
# "How much room does the laptop have for the sync?", "free space on the
# server", "how much disk space is left on the tablet?". The machine is named;
# an unnamed "how much room is there" is ambiguous and returns undef.
sub _machine_disk_room($text, $meta) {
	my $low = _machine_flat($text);
	my $asks = $low =~ /\bhow much\s+(?:room|space|storage|disk space)\b/
		|| $low =~ /\b(?:free|available)\s+(?:room|space|storage|disk space)\b/
		|| $low =~ /\bdisk space\b/
		|| $low =~ /\bstorage\s+(?:left|free|remaining)\b/;
	return undef unless $asks;
	my $name;
	if ($low =~ /\b(?:does|do|has)\s+(?:the\s+|my\s+|our\s+|this\s+)?(.+?)\s+(?:have|got|left)\b/) { $name = $1; }
	elsif ($low =~ /\b(?:on|for)\s+(?:the\s+|my\s+|our\s+)?(.+?)\s*$/) { $name = $1; }
	return undef unless defined $name;
	$name =~ s/\s+\b(?:for|to)\b.*$//;
	$name =~ s/\b(?:the|my|our|sync|backup)\b//g;
	$name =~ s/^\s+|\s+$//g;
	return undef unless length $name;
	my $r = _machine_app_action('folders', 'space', { host => $name }, $meta);
	return _machine_spoken($r, 'disk_room');
}

# ---- 189. is the backup sound ----------------------------------------------
# "Is my backup sound?", "are the backups healthy?", "did the backup pass?".
# "Check the database backup" names both a backup and the database, so it is
# ambiguous and is left to the Guide.
sub _machine_backup($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\bbackups?\b/;
	return undef if $low =~ /\bdatabase\b/;
	return undef unless $low =~ /\b(?:sound|safe|healthy|ok|okay|good|verified|verify|pass|passed|check|tested|test)\b/;
	my $r = _machine_app_action('configure', 'backup_verify', {}, $meta);
	return _machine_spoken($r, 'backup');
}

# ---- 192. is the deck online -----------------------------------------------
# "Is the deck online?", "is the watch connected?", "are the boards up?". Only
# an embedded device is claimed here; "is the internet up" belongs to the
# network helper below.
sub _machine_presence($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:is|are)\b/;
	my $name;
	if ($low =~ /\b(?:is|are)\s+(?:the\s+|my\s+|our\s+)?(.+?)\s+(?:online|offline|connected|awake|reachable|up)\b/) { $name = $1; }
	return undef unless defined $name;
	$name =~ s/^\s+|\s+$//g;
	return undef unless $name =~ /\b(?:watch|deck|t-deck|board|boards|pico|microcontroller|teletype)\b/;
	$name =~ s/\bthe\b//g;
	$name =~ s/^\s+|\s+$//g;
	return undef unless length $name;
	my $r = _machine_app_action('embedded', 'presence', { name => $name }, $meta);
	return _machine_spoken($r, 'presence');
}

# ---- 197. the shortcut for a window ----------------------------------------
# "What's the shortcut for closing a window?", "how do I close a window with
# the keyboard?", "what key minimises a window?". A bare "close the window" is
# an action, not a question, and is left to the Guide.
sub _machine_shortcut($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:shortcut|shortcuts|key|keys|keyboard)\b/;
	my $what;
	$what = 'close'    if $low =~ /\bclos(?:e|es|ing)\b/;
	$what = 'minimise' if !defined $what && $low =~ /\bminimi[sz](?:e|es|ing)\b/;
	$what = 'maximise' if !defined $what && $low =~ /\bmaximi[sz](?:e|es|ing)\b/;
	$what = 'start menu' if !defined $what && $low =~ /\bstart menu\b/;
	$what = 'help'     if !defined $what && $low =~ /\bhelp\b/;
	return undef unless defined $what;
	my $r = _machine_app_action('help', 'shortcuts', { what => $what }, $meta);
	return _machine_spoken($r, 'shortcut');
}

# ---- 234. is the house locked ----------------------------------------------
# "Is the house locked?", "are we locked?", "is there a lockdown?". A command to
# lock ("lock the house") is a write and is not claimed here.
sub _machine_lock($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:locked|unlocked|lockdown)\b/;
	return undef if $low =~ /\b(?:lock|unlock)\s+(?:the|this|it|my|our)\b/;
	my $asks = $low =~ /\b(?:is|are|am i|was)\b/
		|| $low =~ /\b(?:house|doors?)\b.*\b(?:locked|unlocked)\b/;
	return undef unless $asks;
	my $r = _machine_app_action('security', 'lock_state', {}, $meta);
	return _machine_spoken($r, 'lock');
}

# ---- 237. is the internet up ------------------------------------------------
# "Is the internet up?", "do we have internet?", "is the network working?".
# Wi-Fi and VPN status are their own shapes and stay with the Guide.
sub _machine_internet($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:internet|connection|network|web)\b/;
	return undef if $low =~ /\b(?:wifi|wi-fi|vpn|bluetooth)\b/ && $low !~ /\binternet\b/;
	my $asks = $low =~ /\b(?:is|are|do|does|did|have|has)\b/
		|| $low =~ /\b(?:up|down|working|online|offline|connected|reachable)\b/;
	return undef unless $asks;
	my $r = _machine_app_action('network', 'internet', {}, $meta);
	return _machine_spoken($r, 'internet');
}

# ---- 239. the last test report ---------------------------------------------
# "Show me the last test report", "what did the last QA run say?", "how did the
# tests go?". A test with no report word ("the test failed") is left to the
# Guide.
sub _machine_qa_report($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:test|tests|qa|quality)\b/;
	my $go = $low =~ /\bhow did the (?:tests?|qa|run) go\b/;
	return undef unless $go || $low =~ /\b(?:report|reports|result|results|run|passed|failed|status)\b/;
	my $asks = $go
		|| $low =~ /\b(?:last|latest|most recent|newest|recent)\b/
		|| $low =~ /^show (?:me )?the\b/;
	return undef unless $asks;
	my $r = _machine_app_action('configure', 'qa_report', {}, $meta);
	return _machine_spoken($r, 'qa_report');
}

# ---- 240. check the database -----------------------------------------------
# "Check the database", "is the database okay?", "run a database integrity
# check". A backup named in the same breath is ambiguous (row 189 may claim it)
# and is left to the Guide.
sub _machine_database($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:database|db|records)\b/;
	return undef if $low =~ /\bbackups?\b/;
	return undef unless $low =~ /\b(?:check|scan|verify|integrity|ok|okay|healthy|sound|damaged|corrupt|doctor)\b/;
	my $r = _machine_app_action('configure', 'database', {}, $meta);
	return _machine_spoken($r, 'database');
}

# ---- 238. restart the house ------------------------------------------------
# "Restart the house", "reboot JawnOS", "restart the server". A restart of one
# app ("restart the music") is not the house and is left to the Guide. The
# action is a write, so the bridge stages it for the next "yes".
sub _machine_restart($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:restart|reboot|bounce)\b/;
	return undef unless $low =~ /\b(?:house|jawnos|jawn|system|server|manager|master|president)\b/;
	my $r = _machine_app_action('security', 'restart', { json => 1 }, $meta);
	return _machine_spoken($r, 'restart');
}

# ---- 178. scan an NFC tag --------------------------------------------------
# "Scan this NFC tag", "read this tag", "tap an NFC tag". A document scan names
# the scanner, not NFC, and is left to the Guide.
sub _machine_nfc($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:nfc|tag)\b/;
	return undef unless $low =~ /\b(?:scan|read|tap)\b/;
	return undef if $low =~ /\b(?:scanner|document|paper|photo|page)\b/ && $low !~ /\bnfc\b/;
	my $r = _machine_app_action('embedded', 'nfc', {}, $meta);
	return _machine_spoken($r, 'nfc');
}

# ---- 193. update a device over wifi ----------------------------------------
# "Update the watch over wifi", "send the firmware to the deck wirelessly",
# "push the firmware to the pico". The purpose names the staged image the house
# already holds; the board's own address is looked up server-side.
my %MACHINE_FIRMWARE = (
	watch          => 'watch',
	deck           => 'teletype',
	't-deck'       => 'teletype',
	teletype       => 'teletype',
	pico           => 'microcontroller',
	board          => 'microcontroller',
	microcontroller => 'microcontroller',
	alarmclock     => 'microcontroller',
);

sub _machine_firmware($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:update|upgrade|flash|firmware|ota|reflash)\b/;
	return undef unless $low =~ /\b(?:wifi|wi-fi|wireless(?:ly)?|over the air|ota|network)\b/;
	my $device;
	if ($low =~ /\b(?:the|my|our)?\s*(watch|t-deck|deck|teletype|pico|board|microcontroller|alarmclock)\b/) { $device = $1; }
	return undef unless defined $device;
	my $edt = $MACHINE_FIRMWARE{$device};
	return undef unless defined $edt;
	my $r = _machine_app_action('embedded', 'ota_wifi', { edt => $edt, device => $device }, $meta);
	return _machine_spoken($r, 'firmware');
}

# ---- 200. dictate into the note --------------------------------------------
# "Start dictating into the note", "dictate a note", "take a note by voice".
# The words start a browser dictation session; the note is the field the
# console handler opens or finds.
sub _machine_dictate($text, $meta) {
	my $low = _machine_flat($text);
	return undef unless $low =~ /\b(?:dictate|dictating|dictation|transcribe|voice memo)\b/;
	my $about_note = $low =~ /\b(?:note|notes)\b/ || $low =~ /\b(?:dictate|dictating|transcribe)\b/;
	return undef unless $about_note;
	return undef if $low =~ /\b(?:meeting|call|phone)\b/ && $low !~ /\bnote\b/;
	my $r = _machine_app_action('notes', 'dictate', {}, $meta);
	return _machine_spoken($r, 'dictate');
}

sub voice_machine_answer($text, $meta = {}) {
	return undef unless defined $text && length $text;
	$meta = {} unless ref $meta eq 'HASH';
	my $r;
	for my $helper (
		\&_machine_flashlight,
		\&_machine_archive_queue,
		\&_machine_disk_room,
		\&_machine_backup,
		\&_machine_presence,
		\&_machine_shortcut,
		\&_machine_lock,
		\&_machine_internet,
		\&_machine_qa_report,
		\&_machine_database,
		\&_machine_restart,
		\&_machine_nfc,
		\&_machine_firmware,
		\&_machine_dictate,
	) {
		$r = $helper->($text, $meta);
		return $r if $r;
	}
	return undef;
}

1;
