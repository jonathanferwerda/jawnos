#!/usr/bin/perl
package subs;

# ChirpAudio: the live audio edge of the chirp mesh. The frame, the house clock
# and the place lease live in Chirp.pm; the tones live in ChirpTransport.pm. This
# file is the only part that touches a sound device: it opens the microphone
# around a slot, finds a burst, hands the bytes to the router, writes the lease,
# and plays a frame when this machine's own slot comes round.
#
# The microphone and the speaker are shared with everything else on the machine,
# so a chirp yields rather than compete. A recording or playback stream that is
# not ours means someone is on a call or listening to music: the slot is skipped
# and the lease simply is not refreshed this time. A capture never runs longer
# than a slot and a playback never runs longer than its burst, so neither can
# hold the device for a whole minute.
#
# Nothing here knows about ESP-NOW or BLE. A future transport calls the same
# chirp_frame_encode/route/lease helpers with its own bytes; only the microphone
# and speaker code in this file is ultrasonic-only.

use strict;
use warnings;
use utf8;
use IO::Select ();
use Time::HiRes ();
use File::Spec ();
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json);

our $CHIRP_AUDIO_RATE = 48000;
our $CHIRP_AUDIO_STREAM = 'jawn-chirp';
# Streams of the same house that may share the microphone: our own chirp
# capture, the jawnos-audio engine and the desktop wake listener. A call or a
# track by any other program is still a stranger, so a chirp yields to it.
our @CHIRP_HOUSE_STREAMS = ($CHIRP_AUDIO_STREAM, 'jawn-audio', 'jawn-voice', 'jawn-wake');
# The speaker side shares the house's own UI playback. A desktop browser or the
# JawnOS webview keeps an audio stream open while a page has WebAudio; treating
# that as a track made every beacon slot yield and no chirp left the laptop.
our @CHIRP_OUTPUT_SHARE = ($CHIRP_AUDIO_STREAM, 'JawnOS', 'Chromium');
our $CHIRP_CAPTURE_LEAD_MS = 100;
our $CHIRP_CAPTURE_TAIL_MS = 300;
our $CHIRP_SCAN_MS = 400;
our $CHIRP_SCAN_STEP_MS = 4;
our $CHIRP_SEND_PERIOD = 16;    # thirty-two seconds: a seventy second lease survives one lost burst
our $CHIRP_DISCOVER_SLOTS = 120;    # a sixteen-slot listening pass every four minutes
our $CHIRP_FIRST_LOOK_SLOTS = 32;    # before any peer is known, a look every sixty-four seconds
our $CHIRP_SETTLE_SECONDS = 60;     # keep every phase open while a new listener settles
# The Android app's JawnChirpService records and plays 48 kHz PCM on the built-in
# microphone and speaker. A phone has no PulseAudio, so the host hands it WAV
# files and a JSON status through JAWN_CHIRP; the service discards 200 ms of ADC
# settling before the take, so the listener wakes that much earlier to keep the
# slot window aligned.
our $CHIRP_SEND_LEAD_MS = 180;
# A frame is 1.92 s inside a 2 s slot, so it has to start just before the
# boundary: measured live, desktop pacat takes about 115 ms and the phone's am
# plus message check and encode about 345 ms before audio starts. Wake that
# much early. The deck has its own serial parse and speaker start latency.
our $CHIRP_ANDROID_SEND_LEAD_MS = 410;
our $CHIRP_DECK_SEND_LEAD_MS = 260;
# The watch also parses the console line and opens its own codec before the
# first symbol plays; measure its own startup rather than the deck's.
our $CHIRP_WATCH_SEND_LEAD_MS = 300;
our $CHIRP_ANDROID_WARMUP_MS = 200;
# A capture broadcast has a variable launch before AudioRecord settles. Its
# one-shot take reads a wider window than a desktop broker slot, starting one
# scan window early so the launch jitter still lands inside the scan.
our $CHIRP_ANDROID_LEAD_MS = 500;
our $CHIRP_ANDROID_CAPTURE_MS = 2600;
our $CHIRP_ANDROID_SCAN_MS = 600;
# The desktop listener widens its slot window so a frame that starts a little
# early or late still fits; the stream clock jumps to the next wanted slot.
our $CHIRP_LISTEN_LEAD_MS = 250;
our $CHIRP_LISTEN_WINDOW_MS = 2400;
our $CHIRP_ANDROID_TIMEOUT_MS = 6000;
our $CHIRP_ANDROID_SEQ = 0;

our $CHIRP_SEQ = 0;
our %chirp_logged;
our %chirp_announced;
our $chirp_key_cache;
our $chirp_volume_memo;

sub chirp_next_seq {
	$CHIRP_SEQ = ($CHIRP_SEQ + 1) & 0xFFFF;
	return $CHIRP_SEQ;
}

# The phase period the live beacon and listener use. The map reads it so an
# embedded board's phase on the drawing matches the slot the beacon asks for.
sub chirp_send_period {
	return $CHIRP_SEND_PERIOD;
}

# The two tools this machine would run, resolved to a path. A machine without a
# recorder is a listener-less leaf (a server, a board with no PulseAudio); one
# without a player can only hear. Both answers are undef rather than a bare name,
# so a caller can tell "not installed" from "installed".
sub chirp_audio_tools {
	require JawnOS::Platform::Audio;
	my $record = JawnOS::Platform::Audio::which('parec');
	my $play   = JawnOS::Platform::Audio::which('pacat');
	my %tools = (
		record => (defined $record && length $record ? $record : undef),
		play   => (defined $play   && length $play   ? $play   : undef),
	);
	my $force_android = $ENV{'JAWNOS_CHIRP_ANDROID'} && $ENV{'JAWNOS_CHIRP_ANDROID'} =~ /^(?:1|on|yes|true)$/i;
	if (&chirp_android_active() && ($force_android || !$tools{'record'} || !$tools{'play'})) {
		$tools{'android'} = 1;
		$tools{'record'} = 'android' if $force_android || !$tools{'record'};
		$tools{'play'} = 'android' if $force_android || !$tools{'play'};
	}
	return \%tools;
}

# The phone's own audio edge. Android has no PulseAudio, so the host drives
# JawnChirpService through the app's exported receiver and reads a status file;
# the service reads and writes 48 kHz mono WAV. Only an Android app install has
# both /system/bin/am and its data directory; JAWNOS_CHIRP_ANDROID/AM/DIR exist
# for the tests and an unusual install.
sub chirp_android_am_path {
	my $env = $ENV{'JAWNOS_CHIRP_AM'};
	return $env if defined $env && length $env;
	return '/system/bin/am';
}

sub chirp_android_active {
	my $flag = $ENV{'JAWNOS_CHIRP_ANDROID'};
	return 1 if defined $flag && $flag =~ /^(?:1|on|yes|true)$/i;
	return 0 if defined $flag && $flag =~ /^(?:0|off|no|false)$/i;
	return 0 unless -x '/system/bin/am';
	my $pkg = eval { &subs::app_package() } || '';
	return 0 unless length $pkg;
	return (-d "/data/data/$pkg") ? 1 : 0;
}

sub chirp_android_dir {
	my $env = $ENV{'JAWNOS_CHIRP_DIR'};
	return $env if defined $env && length $env;
	my $home = eval { &subs::home('~/.president') } || '';
	$home = ($ENV{'HOME'} // '') . '/.president' unless length $home;
	return length $home ? "$home/chirp" : '';
}

sub _chirp_android_broadcast {
	my ($op, $extras) = @_;
	my $am = &chirp_android_am_path();
	return 0 unless defined $am && length $am;
	my $action = eval { &subs::app_action('JAWN_CHIRP') } || 'com.jawnos.app.JAWN_CHIRP';
	my $component = eval { &subs::app_component('JawnWakeReceiver') } || 'com.jawnos/.app.JawnWakeReceiver';
	my @argv = ($am, 'broadcast', '--user', '0', '-a', $action, '-n', $component, '--es', 'op', $op);
	push @argv, @{ (ref $extras eq 'ARRAY' ? $extras : []) };
	my $dir = &chirp_android_dir();
	my $last_err = '';
	my $attempts = 3;
	for my $try (1 .. $attempts) {
		my $errfile = length $dir ? "$dir/am_" . $$ . '_' . (++$CHIRP_ANDROID_SEQ) : '';
		my $pid = fork();
		unless (defined $pid) {
			$last_err = 'fork failed: ' . ($! // 'unknown');
			last;
		}
		if (!$pid) {
			# Android's am fails with "Failed transaction (2147483646)" when its
			# stdin is a terminal. The jobs inherit President's PTY, so detach
			# stdin as well as the output files before running it.
			open(STDIN, '<', File::Spec->devnull());
			if (length $errfile) {
				open(STDOUT, '>', $errfile);
				open(STDERR, '>&', \*STDOUT);
			}
			else {
				open(STDOUT, '>', File::Spec->devnull());
				open(STDERR, '>&', \*STDOUT);
			}
			{ no warnings 'exec'; exec { $argv[0] } @argv; }
			print STDOUT "exec failed: $!\n";
			exit 127;
		}
		waitpid($pid, 0);
		my $rc = $? >> 8;
		my $err = '';
		if (length $errfile && -f $errfile) {
			$err = eval { scalar read_file($errfile) } || '';
			unlink $errfile;
		}
		return 1 if $rc == 0;
		$err =~ s/\s+/ /g;
		$last_err = 'rc=' . $rc . ': ' . substr($err, 0, 160);
		last if $try == $attempts;
		# The binder call can fail transiently under load; try again shortly.
		select(undef, undef, undef, $try == 1 ? 0.05 : 0.15);
	}
	&_chirp_android_log('broadcast', 'Android broadcast failed (' . $last_err . ')');
	return 0;
}

sub _chirp_android_wait_status {
	my ($path, $timeout_ms) = @_;
	$timeout_ms = $CHIRP_ANDROID_TIMEOUT_MS unless defined $timeout_ms && $timeout_ms =~ /^\d+$/;
	my $deadline = Time::HiRes::time() + ($timeout_ms / 1000);
	while (Time::HiRes::time() < $deadline) {
		if (-f $path) {
			open(my $fh, '<:raw', $path) or do { Time::HiRes::sleep(0.02); next; };
			local $/;
			my $json = <$fh>;
			close $fh;
			if (defined $json && length $json) {
				my $status = eval { decode_json($json) };
				return $status if ref $status eq 'HASH';
			}
		}
		Time::HiRes::sleep(0.02);
	}
	return undef;
}

sub _chirp_android_wav_parse {
	my ($path) = @_;
	return undef unless defined $path && length $path && -f $path;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return undef unless defined $bytes && length($bytes) >= 44;
	return undef unless substr($bytes, 0, 4) eq 'RIFF' && substr($bytes, 8, 4) eq 'WAVE';
	my ($rate, $channels, $bits, $data) = (0, 0, 0, undef);
	my $at = 12;
	while ($at + 8 <= length $bytes) {
		my $id = substr($bytes, $at, 4);
		my $size = unpack('V', substr($bytes, $at + 4, 4));
		my $body = $at + 8;
		last if $body > length $bytes;
		if ($id eq 'fmt ' && $size >= 16 && $body + 16 <= length $bytes) {
			my ($tag, $ch, $sr, $byte_rate, $align, $b) = unpack('v v V V v v', substr($bytes, $body, 16));
			return undef unless $tag == 1;
			($channels, $rate, $bits) = ($ch, $sr, $b);
		}
		elsif ($id eq 'data') {
			$size = length($bytes) - $body if $body + $size > length $bytes;
			$data = substr($bytes, $body, $size);
			last;
		}
		$at = $body + $size + ($size & 1);
	}
	return undef unless defined $data && length $data && $rate > 0 && $channels > 0 && $bits == 16;
	return { pcm => $data, rate => $rate, channels => $channels, bits => $bits };
}

sub _chirp_android_wav_header {
	my ($rate, $channels, $data_bytes) = @_;
	$rate = $CHIRP_AUDIO_RATE unless defined $rate && $rate =~ /^\d+$/ && $rate > 0;
	$channels = 1 unless defined $channels && $channels =~ /^\d+$/ && $channels > 0;
	$data_bytes = 0 unless defined $data_bytes && $data_bytes =~ /^\d+$/;
	my $frame = $channels * 2;
	return 'RIFF' . pack('V', 36 + $data_bytes) . 'WAVE'
		. 'fmt ' . pack('V', 16) . pack('v v V V v v', 1, $channels, $rate, $rate * $frame, $frame, 16)
		. 'data' . pack('V', $data_bytes);
}

sub _chirp_android_temp {
	my ($op) = @_;
	my $dir = &chirp_android_dir();
	return (undef, undef) unless length $dir;
	eval { make_path($dir) } unless -d $dir;
	my $base = 'chirp_' . ($op // 'x') . '_' . $$ . '_' . (++$CHIRP_ANDROID_SEQ);
	my $wav = "$dir/$base.wav";
	my $status = "$dir/$base.json";
	unlink $wav, $status;
	return ($wav, $status);
}

our %CHIRP_ANDROID_LOGGED;

sub _chirp_android_log {
	my ($key, $text) = @_;
	$key = '' unless defined $key;
	return if ($CHIRP_ANDROID_LOGGED{$key} || 0) > time() - 60;
	$CHIRP_ANDROID_LOGGED{$key} = time();
	eval { &subs::log_writer('chirp: ' . $text) };
	return;
}

sub _chirp_android_capture {
	my ($ms, $rate, $args) = @_;
	$args ||= {};
	my ($wav, $status) = &_chirp_android_temp('capture');
	return undef unless defined $wav;
	my $seconds = sprintf('%.3f', $ms / 1000);
	my $sent = &_chirp_android_broadcast('capture', [
		'--es', 'out', $wav,
		'--es', 'status', $status,
		'--ed', 'seconds', $seconds,
	]);
	unless ($sent) { &_chirp_android_log('capture-broadcast', 'Android capture broadcast failed'); unlink $wav, $status; return undef; }
	my $answer = &_chirp_android_wait_status($status, $ms + 5000);
	unlink $status;
	unless (ref $answer eq 'HASH' && ($answer->{'ok'} // 0)) {
		my $why = ref $answer eq 'HASH' ? ($answer->{'error'} // 'refused') : 'no status';
		&_chirp_android_log('capture', 'Android capture failed (' . $why . ')');
		unlink $wav;
		return undef;
	}
	my $parsed = &_chirp_android_wav_parse($wav);
	unlink $wav;
	return undef unless $parsed;
	return $parsed->{'pcm'};
}

sub _chirp_android_play {
	my ($pcm, $rate, $args) = @_;
	$args ||= {};
	my ($wav, $status) = &_chirp_android_temp('play');
	return 0 unless defined $wav;
	my $bytes = &_chirp_android_wav_header($rate, 1, length $pcm) . $pcm;
	open(my $fh, '>:raw', $wav) or return 0;
	my $ok = print {$fh} $bytes;
	close $fh;
	unless ($ok) { unlink $wav; return 0; }
	my $sent = &_chirp_android_broadcast('play', [
		'--es', 'in', $wav,
		'--es', 'status', $status,
	]);
	unless ($sent) { &_chirp_android_log('play-broadcast', 'Android playback broadcast failed'); unlink $wav, $status; return 0; }
	my $timeout = int(length($pcm) / ($rate * 2) * 1000) + 4000;
	my $answer = &_chirp_android_wait_status($status, $timeout);
	unlink $wav, $status;
	unless (ref $answer eq 'HASH' && ($answer->{'ok'} // 0)) {
		my $why = ref $answer eq 'HASH' ? ($answer->{'error'} // 'refused') : 'no status';
		&_chirp_android_log('play', 'Android playback failed (' . $why . ')');
		return 0;
	}
	return 1;
}

# ---- the deck on the USB console -------------------------------------------
# A T-Deck plugged into this machine renders the frame itself from the symbol
# digits the host sends over its console (JAWNSYMS); the deck has its own
# speaker and clock, so the laptop does not have to play the frame for it. Its
# chip id is hashed into the same 16-bit origin space as a JawnOS signatorial and
# its send slot is kept out of the host's own.
sub chirp_deck_mac_key {
	my ($mac) = @_;
	$mac = uc($mac // '');
	$mac =~ s/[^0-9A-F]//g;
	return $mac;
}

sub chirp_deck_mac_matches {
	my ($label, $mac) = @_;
	my $key = &chirp_deck_mac_key($label);
	my $m = &chirp_deck_mac_key($mac);
	return 0 unless length $key && length $m;
	return 1 if index($key, $m) >= 0;
	# The USB serial number is the radio's neighbour MAC (the T-Deck's label
	# ends EC:8C while its Bluetooth MAC ends EC:8D), so fall back to the
	# 40-bit prefix when the whole 48-bit address is not present.
	my $prefix = length($m) >= 10 ? substr($m, 0, 10) : '';
	return (length $prefix && index($key, $prefix) >= 0) ? 1 : 0;
}

# Every chip row the devices table knows, with its lower-cased purpose. A
# device row's chip_ids column is a JSON array; a live query answers a blessed
# list-like collection, so dereference it rather than trust a plain ARRAY.
sub _chirp_chip_rows {
	my $rows = eval { &subs::db_select('devices')->hashes } || [];
	my $list = eval { [ @{$rows} ] } || [];
	my @chips;
	foreach my $d (@{$list}) {
		next unless ref $d eq 'HASH' && $d->{'chip_ids'};
		my $chips = eval { decode_json($d->{'chip_ids'}) } || [];
		foreach my $c (@{ (ref $chips eq 'ARRAY' ? $chips : []) }) {
			next unless ref $c eq 'HASH';
			next unless defined $c->{'id'} && length $c->{'id'};
			push @chips, { chip => $c, purpose => lc($c->{'purpose'} // '') };
		}
	}
	return \@chips;
}

sub chirp_deck_devices {
	my @decks;
	foreach my $r (@{ &_chirp_chip_rows() }) {
		my $purpose = $r->{'purpose'};
		next unless $purpose eq 'teletype' || $purpose eq 'deck';
		my $c = $r->{'chip'};
		push @decks, {
			chip_id   => $c->{'id'},
			name      => $c->{'name'} || 'T-Deck',
			bluetooth => $c->{'bluetooth'} || '',
			ip        => $c->{'ip'} || '',
			version   => $c->{'version'} || '',
		};
	}
	return \@decks;
}

# The T-Watch S3 sends the same chirp frame from its own speaker; it is listed
# with its own purpose so the beacon drives it beside a T-Deck.
sub chirp_watch_devices {
	my @watches;
	foreach my $r (@{ &_chirp_chip_rows() }) {
		next unless $r->{'purpose'} eq 'watch';
		my $c = $r->{'chip'};
		push @watches, {
			chip_id   => $c->{'id'},
			name      => $c->{'name'} || 'T-Watch',
			bluetooth => $c->{'bluetooth'} || '',
			ip        => $c->{'ip'} || '',
			version   => $c->{'version'} || '',
			kind      => 'watch',
			purpose   => 'watch',
		};
	}
	return \@watches;
}

# Every board the host can drive the chirp on (deck and watch), each carrying
# its kind and stored purpose for the map and the P2P roster.
sub chirp_embedded_devices {
	my @embedded;
	foreach my $r (@{ &_chirp_chip_rows() }) {
		my $purpose = $r->{'purpose'};
		next unless $purpose eq 'teletype' || $purpose eq 'deck' || $purpose eq 'watch';
		my $c = $r->{'chip'};
		my $kind = $purpose eq 'watch' ? 'watch' : 'deck';
		push @embedded, {
			chip_id   => $c->{'id'},
			name      => $c->{'name'} || ($kind eq 'watch' ? 'T-Watch' : 'T-Deck'),
			bluetooth => $c->{'bluetooth'} || '',
			ip        => $c->{'ip'} || '',
			version   => $c->{'version'} || '',
			kind      => $kind,
			purpose   => $purpose,
		};
	}
	return \@embedded;
}

# The board's USB serial port: match the MAC in /dev/serial/by-id against the
# stored Bluetooth address. A Pico on the same desk has a different label, so
# the board is picked without guessing.
sub _chirp_serial_port {
	my ($args, $devices_key, $env_key, $discover) = @_;
	$args ||= {};
	my $devices = ref $args->{$devices_key} eq 'ARRAY' ? $args->{$devices_key} : &$discover();
	my $env = $ENV{$env_key};
	if (defined $env && length $env) {
		my $device = ref $devices eq 'ARRAY' && @{$devices} ? $devices->[0] : {};
		return { port => $env, %{ ref $device eq 'HASH' ? $device : {} } };
	}
	require JawnOS::Platform::Serial;
	my $ports = JawnOS::Platform::Serial::devices();
	return undef unless ref $ports eq 'ARRAY' && @{$ports};
	my %mac;
	foreach my $d (@{ (ref $devices eq 'ARRAY' ? $devices : []) }) {
		next unless ref $d eq 'HASH';
		my $key = &chirp_deck_mac_key($d->{'bluetooth'});
		$mac{$key} = $d if length $key;
	}
	foreach my $link (sort glob('/dev/serial/by-id/*')) {
		my $target = readlink($link);
		next unless defined $target && length $target;
		my $port = $target;
		$port =~ s{.*/}{};
		$port = "/dev/$port" if length $port && $port !~ m{^/};
		next unless grep { $_ eq $port } @{$ports};
		my $label = $link;
		$label =~ s{.*/}{};
		foreach my $m (sort keys %mac) {
			return { port => $port, %{ $mac{$m} } }
				if &chirp_deck_mac_matches($label, $mac{$m}->{'bluetooth'} // '');
		}
	}
	return undef;
}

sub chirp_deck_port {
	my ($args) = @_;
	return &_chirp_serial_port($args, 'decks', 'JAWNOS_CHIRP_DECK_PORT', \&chirp_deck_devices);
}

sub chirp_watch_port {
	my ($args) = @_;
	return &_chirp_serial_port($args, 'watches', 'JAWNOS_CHIRP_WATCH_PORT', \&chirp_watch_devices);
}

sub chirp_deck_device {
	my ($args) = @_;
	$args ||= {};
	my $decks = ref $args->{'decks'} eq 'ARRAY' ? $args->{'decks'} : &chirp_deck_devices();
	my $found = &chirp_deck_port({ decks => $decks });
	return undef unless ref $found eq 'HASH' && $found->{'port'} && $found->{'chip_id'};
	return $found;
}

sub chirp_watch_device {
	my ($args) = @_;
	$args ||= {};
	my $watches = ref $args->{'watches'} eq 'ARRAY' ? $args->{'watches'} : &chirp_watch_devices();
	my $found = &chirp_watch_port({ watches => $watches });
	return undef unless ref $found eq 'HASH' && $found->{'port'} && $found->{'chip_id'};
	return $found;
}

# Pack a presence frame for a board on its USB console and write the symbol
# line the sketch renders. A deck speaks as a controller with a display and a
# microphone; a watch is a relay speaker with no microphone, and its console
# takes the lower-case `syms` bench line rather than the deck's `JAWNSYMS`.
sub _chirp_device_send {
	my ($kind, $args) = @_;
	$args ||= {};
	my $device = ref $args->{$kind} eq 'HASH'
		? $args->{$kind}
		: ($kind eq 'watch' ? &chirp_watch_device($args) : &chirp_deck_device($args));
	return { ok => 0, error => $kind }
		unless ref $device eq 'HASH' && $device->{'port'} && $device->{'chip_id'};
	my $key = $args->{'key'};
	$key = &chirp_audio_key() unless defined $key && length $key;
	return { ok => 0, error => 'key' } unless defined $key && length $key;
	my $profile = &chirp_transport_profile($args->{'profile'});
	$profile = &chirp_transport_profile('ultrasonic') unless ref $profile eq 'HASH';
	my $slot = $args->{'slot'};
	$slot = &chirp_slot(&chirp_house_now()) unless defined $slot && $slot =~ /^\d+$/;
	my $origin = $args->{'origin'};
	$origin = &chirp_embedded_origin($device->{'chip_id'}, $args->{'avoid_phase'}, $CHIRP_SEND_PERIOD)
		unless defined $origin && $origin =~ /^\d+$/;
	my $roles = $args->{'roles'};
	unless (defined $roles && $roles =~ /^\d+$/) {
		$roles = $kind eq 'watch'
			? &chirp_role_mask(qw(relay watch speaker))
			: &chirp_role_mask(qw(relay controller speaker microphone display));
	}
	my $rating = $args->{'rating'};
	$rating = eval { &visibility_site_rating() } unless defined $rating && $rating =~ /^[123]$/;
	$rating = 2 unless defined $rating && $rating =~ /^[123]$/;
	my $volume = $args->{'volume'};
	unless (defined $volume) {
		$volume = $kind eq 'watch' ? 0 : (eval { &chirp_output_volume_level() } // 0);
	}
	my $hello = &chirp_hello_payload({
		roles  => $roles,
		state  => $args->{'state'} // &chirp_state_id('has_homebase'),
		volume => $volume,
	});
	my $payload = &chirp_presence_payload($rating, $rating == 2 ? 0 : 200, $hello);
	my $frame = &chirp_frame_new({
		key         => $key,
		flags       => &chirp_flag_mask('relay'),
		type        => &chirp_type_id('presence'),
		origin      => $origin,
		destination => 0,
		seq         => &chirp_next_seq(),
		slot        => $slot,
		payload     => $payload,
	});
	my $bytes = &chirp_frame_encode($frame);
	return { ok => 0, error => 'encode' } unless defined $bytes;
	my @symbols = &chirp_transport_symbols($bytes, $profile);
	return { ok => 0, error => 'symbols' } unless @symbols;
	my $hex = join('', @symbols);
	require JawnOS::Platform::Serial;
	JawnOS::Platform::Serial::prepare($device->{'port'}) or return { ok => 0, error => 'port' };
	my $fh = JawnOS::Platform::Serial::open_read($device->{'port'}) or return { ok => 0, error => 'open' };
	my $prefix = $kind eq 'watch' ? 'syms ' : 'JAWNSYMS ';
	my $line = $prefix . $profile->{'symbol_ms'} . ' ' . $profile->{'gap_ms'} . ' ' . $hex . "\n";
	my $sent_at = int(Time::HiRes::time() * 1000);
	my $wrote = JawnOS::Platform::Serial::write_paced($fh, $line, 64, 4);
	close $fh;
	return { ok => 0, error => 'write' } unless $wrote;
	&chirp_sent_record({
		at         => $sent_at,
		slot       => $slot,
		seq        => $frame->{'seq'},
		origin     => $origin,
		rating     => $rating,
		place      => &chirp_place_type($rating),
		roles      => $roles,
		role_names => [ &chirp_role_names($roles) ],
		device     => $kind . ':' . $device->{'chip_id'},
		chip_id    => $device->{'chip_id'},
		name       => $device->{'name'} // ($kind eq 'watch' ? 'T-Watch' : 'T-Deck'),
	});
	return {
		ok => 1, slot => $slot, seq => $frame->{'seq'}, origin => $origin,
		device => $kind . ':' . $device->{'chip_id'}, symbols => scalar(@symbols),
	};
}

sub chirp_deck_send {
	my ($args) = @_;
	return &_chirp_device_send('deck', $args);
}

sub chirp_watch_send {
	my ($args) = @_;
	return &_chirp_device_send('watch', $args);
}

# The speaker level the next frame should advertise: 0..31, 0 when unknown.
# The desktop reads its default sink through the platform audio layer; Android
# asks its media stream, cached for thirty seconds because the query forks cmd.
sub chirp_output_volume_level {
	my ($args) = @_;
	$args ||= {};
	my $now = time();
	return $chirp_volume_memo->{'level'}
		if $chirp_volume_memo && ($now - ($chirp_volume_memo->{'at'} // 0)) < 30
		&& !$args->{'fresh'};
	my $pct;
	my $tools = eval { &chirp_audio_tools() } || {};
	if (($tools->{'play'} // '') eq 'android') {
		my $cmd = '/system/bin/cmd';
		if (-x $cmd) {
			my $fh;
			if (open($fh, '-|', $cmd, 'media_session', 'volume', '--stream', '3', '--get')) {
				local $/;
				my $out = <$fh> // '';
				close $fh;
				if ($out =~ /volume is (\d+) in range \[0\.\.(\d+)\]/) {
					my ($v, $max) = ($1 + 0, $2 + 0);
					$pct = $max > 0 ? int($v * 100 / $max + 0.5) : undef;
				}
			}
		}
	}
	else {
		require JawnOS::Platform::Audio;
		$pct = eval { JawnOS::Platform::Audio::get_volume('output') };
	}
	return 0 unless defined $pct && $pct =~ /^\d+$/;
	my $level = int($pct * 31 / 100 + 0.5);
	$level = 0 if $level < 0;
	$level = 31 if $level > 31;
	$chirp_volume_memo = { at => $now, level => $level };
	return $level;
}

# The argv for one capture or one playback. Kept separate from the fork so a test
# can pin the rate, the mono channel and the stream name without a sound server.
# The rate follows the profile: the ultrasonic link is 48 kHz, and the bench
# profile is 8 kHz so the codec can be proved on an ordinary machine's speaker
# and microphone.
sub chirp_audio_argv {
	my ($mode, $tool, $rate, $device) = @_;
	$rate = $CHIRP_AUDIO_RATE unless defined $rate && $rate =~ /^\d+$/ && $rate > 0;
	require JawnOS::Platform::Audio;
	my %opt = (
		client   => $CHIRP_AUDIO_STREAM,
		stream   => $CHIRP_AUDIO_STREAM,
		rate     => $rate,
		channels => 1,
		latency  => 20,
	);
	$opt{'device'} = $device if defined $device && length $device;
	my @argv = ($mode // '') eq 'capture'
		? JawnOS::Platform::Audio::record_argv(%opt)
		: JawnOS::Platform::Audio::play_argv(%opt);
	$argv[0] = $tool if defined $tool && length $tool;
	return @argv;
}

# The lease key: the same house secret the rest of the mesh signs with, hashed
# into the HMAC key the frame carries. A real key is cached for the life of the
# process; an empty answer is not, so a listener that starts before the vault is
# open tries again on its next pass instead of staying deaf until a restart.
sub chirp_audio_key {
	return $chirp_key_cache if defined $chirp_key_cache && length $chirp_key_cache;
	my $suds = eval { &subs::suds_grabber() } || '';
	return '' unless length $suds;
	return $chirp_key_cache = &chirp_key_from_secret($suds);
}

sub chirp_setting_on {
	my ($name) = @_;
	my $value = eval { &subs::setting_grabber({ app => '__president', setting => $name }) };
	return 1 unless defined $value && length $value;
	return lc($value) =~ /^(?:off|no|0|false|disabled)$/ ? 0 : 1;
}

# Is another program on this direction? `stream_outputs` is the recording side
# (source-outputs) and `stream_inputs` the playback side; the names are the
# server's, not a direction a reader would guess. Our own streams are ignored:
# the listener and the beacon are two jobs of the same house, and treating one as
# a busy stranger would make each wait for the other forever. `$share` lists the
# extra prefixes that are ours for this call: the microphone side shares the
# engine and the wake listener, but the speaker side keeps the house silent.
sub chirp_audio_stream_busy {
	my ($rows, $tag, $share) = @_;
	$tag = $CHIRP_AUDIO_STREAM unless defined $tag && length $tag;
	$share = \@CHIRP_HOUSE_STREAMS unless ref $share eq 'ARRAY';
	foreach my $row (@{ (ref $rows eq 'ARRAY' ? $rows : []) }) {
		next unless ref $row eq 'HASH';
		my $props = ref $row->{'properties'} eq 'HASH' ? $row->{'properties'} : {};
		my @names = map { defined $props->{$_} ? $props->{$_} : '' }
			qw(application.name media.name application.process.binary);
		my $house = 0;
		for my $name (@names) {
			for my $prefix ($tag, @{$share}) {
				next unless defined $prefix && length $prefix;
				$house = 1 if index($name, $prefix) == 0;
			}
		}
		next if $house;
		return 1;
	}
	return 0;
}

sub chirp_audio_busy {
	my ($direction) = @_;
	require JawnOS::Platform::Audio;
	my $output = ($direction // 'input') eq 'output';
	my $rows = $output
		? JawnOS::Platform::Audio::stream_inputs()
		: JawnOS::Platform::Audio::stream_outputs();
	# Only the microphone side shares house streams; the speaker still
	# yields to the engine's music and to any other playback.
	return &chirp_audio_stream_busy($rows, undef, $output ? \@CHIRP_OUTPUT_SHARE : \@CHIRP_HOUSE_STREAMS);
}

# Read a bounded amount from a recorder. The deadline is the capture length plus
# a second: a recorder that never starts answers a short buffer, which the scan
# reads as silence, rather than holding the job.
sub chirp_audio_read_pcm {
	my ($fh, $want, $timeout) = @_;
	my $select = IO::Select->new($fh);
	my $pcm = '';
	my $deadline = Time::HiRes::time() + $timeout;
	while (length($pcm) < $want) {
		my $left = $deadline - Time::HiRes::time();
		last if $left <= 0;
		$select->can_read($left > 0.25 ? 0.25 : $left) or next;
		# Read only what this window still needs: asking for a full chunk
		# could take the first bytes of the next slot out of the pipe and
		# drop them, drifting the listener's slot alignment.
		my $need = $want - length($pcm);
		$need = 16384 if $need > 16384;
		my $got = sysread($fh, my $chunk, $need);
		last unless defined $got && $got > 0;
		$pcm .= $chunk;
	}
	return $pcm;
}

sub chirp_audio_capture {
	my ($ms, $args) = @_;
	$args ||= {};
	$ms = 1500 unless defined $ms && $ms =~ /^\d+$/ && $ms > 0;
	my $rate = $args->{'rate'};
	$rate = $CHIRP_AUDIO_RATE unless defined $rate && $rate =~ /^\d+$/ && $rate > 0;
	my $tool = $args->{'record'};
	$tool = &chirp_audio_tools()->{'record'} unless defined $tool && length $tool;
	return undef unless defined $tool && length $tool;
	return &_chirp_android_capture($ms, $rate, $args) if $tool eq 'android';
	my @argv = &chirp_audio_argv('capture', $tool, $rate, $args->{'device'});
	pipe(my $out, my $in) or return undef;
	my $pid = fork();
	unless (defined $pid) {
		close $out;
		close $in;
		return undef;
	}
	if (!$pid) {
		close $out;
		open(STDOUT, '>&', $in) or exit 127;
		open(STDERR, '>', File::Spec->devnull());
		exec { $argv[0] } @argv;
		exit 127;
	}
	close $in;
	binmode $out;
	my $pcm = &chirp_audio_read_pcm($out, int($rate * $ms / 1000) * 2, ($ms / 1000) + 1);
	kill 'TERM', $pid;
	waitpid($pid, 0);
	close $out;
	return $pcm;
}

sub chirp_audio_play {
	my ($pcm, $args) = @_;
	$args ||= {};
	return 0 unless defined $pcm && length $pcm;
	my $rate = $args->{'rate'};
	$rate = $CHIRP_AUDIO_RATE unless defined $rate && $rate =~ /^\d+$/ && $rate > 0;
	my $tool = $args->{'play'};
	$tool = &chirp_audio_tools()->{'play'} unless defined $tool && length $tool;
	return 0 unless defined $tool && length $tool;
	return &_chirp_android_play($pcm, $rate, $args) if $tool eq 'android';
	my @argv = &chirp_audio_argv('playback', $tool, $rate, $args->{'device'});
	pipe(my $reader, my $writer) or return 0;
	my $pid = fork();
	unless (defined $pid) {
		close $reader;
		close $writer;
		return 0;
	}
	if (!$pid) {
		close $writer;
		open(STDIN, '<&', $reader) or exit 127;
		open(STDERR, '>', File::Spec->devnull());
		exec { $argv[0] } @argv;
		exit 127;
	}
	close $reader;
	binmode $writer;
	my $deadline = Time::HiRes::time() + (length($pcm) / ($rate * 2)) + 2;
	while (length $pcm) {
		last if Time::HiRes::time() > $deadline;
		my $got = syswrite($writer, $pcm, length($pcm) > 32768 ? 32768 : length($pcm));
		last unless defined $got && $got > 0;
		substr($pcm, 0, $got, '');
	}
	close $writer;
	waitpid($pid, 0);
	my $status = $?;
	return ($status == 0) ? 1 : 0;
}

# Hand one captured frame to the router and act on what it says: write the place
# lease, move the house clock on a time frame, and encode a relay. The caller owns
# the audio; this owns the meaning. Split from the capture so a test can feed it
# the codec's own PCM and check the lease without a microphone.
sub chirp_listen_bytes {
	my ($router, $bytes, $args) = @_;
	$args ||= {};
	return { ok => 0, error => 'router' } unless ref $router eq 'HASH';
	my $now_slot = $args->{'now_slot'};
	$now_slot = &chirp_slot(&chirp_house_now()) unless defined $now_slot && $now_slot =~ /^\d+$/;
	my $routed = &chirp_router_receive($router, $bytes, $now_slot);
	return $routed unless $routed->{'ok'};
	my $frame = $routed->{'frame'};
	# Decision: nothing sends a time frame yet, so a machine without NTP stays on
	# wall time. The learner below is kept and tested so a future time beacon needs
	# no listener change, but the mesh does not currently sync a house clock.
	if (($frame->{'type'} // 0) == &chirp_type_id('time')
		&& defined $args->{'transmit_wall_ms'} && $args->{'transmit_wall_ms'} =~ /^\d+$/) {
		&chirp_house_learn($frame->{'slot'}, {
			wall_ms => $args->{'transmit_wall_ms'},
			path    => $args->{'clock_path'},
		});
	}
	return $routed unless ($routed->{'action'} // '') eq 'deliver';
	my $now_ms = $args->{'now_ms'};
	$now_ms = int(Time::HiRes::time() * 1000) unless defined $now_ms && $now_ms =~ /^\d+$/;
	my $lease = &chirp_lease_from_frame($frame, $now_ms);
	if ($lease) {
		$routed->{'lease'} = $lease;
		$routed->{'lease_state'} = &chirp_lease_offer($lease, $args->{'path'}, $now_ms);
	}
	# Any delivered frame is a neighbour: the place lease is about privacy, the
	# neighbour row is about who is here and what they offer.
	my $neighbour = &chirp_neighbour_from_frame($frame, {
		key        => $router->{'key'},
		now_ms     => $now_ms,
		quality    => $args->{'quality'},
		level_peak => $args->{'level_peak'},
		level_rms  => $args->{'level_rms'},
		name       => $args->{'name'},
	});
	if ($neighbour) {
		$routed->{'neighbour'} = $neighbour;
		$routed->{'neighbour_state'} = &chirp_neighbour_offer(
			$neighbour, $args->{'neighbour_path'}, $now_ms);
	}
	# A delivered message or fragment goes into the durable inbox; the ack the
	# sender's outbox waits for comes back for the caller (the capture edge, or a
	# test) to speak. An ack addressed to this machine marks the fragment sent and
	# stops its retry. The router has already verified the origin tag, and the
	# receiver checks it again because a future transport may hand it bytes from
	# anywhere.
	my $type = $frame->{'type'} // 0;
	if ($type == &chirp_type_id('message') || $type == &chirp_type_id('fragment')) {
		my $received = eval { &chirp_message_receive($frame, {
			key          => $router->{'key'},
			me           => $router->{'me'} // 0,
			now_slot     => $now_slot,
			now_ms       => $now_ms,
			path         => $args->{'inbox_path'},
			expire_slots => $args->{'expire_slots'},
			ack_seq      => $args->{'ack_seq'},
		}) };
		if (ref $received eq 'HASH') {
			$routed->{'message'} = $received;
			$routed->{'ack'} = $received->{'ack'}
				if ref $received->{'ack'} eq 'HASH';
		}
	}
	elsif ($type == &chirp_type_id('ack')) {
		my $read = &chirp_ack_read($frame->{'payload'});
		if ($read) {
			my $acked = eval { &chirp_message_ack($read->{'seq'}, {
				path => $args->{'outbox_path'},
			}) };
			$routed->{'ack_state'} = $acked if ref $acked eq 'HASH';
		}
	}
	return $routed;
}

# The place this machine would lend: its own reading, with an unexpired chirp
# lease already folded in, so a machine that borrowed a private place repeats it
# rather than falling back to public. An unreadable place is not a public one;
# the payload's confidence says how much the sender trusts it.
# The roles this machine advertises with every beacon. The house's own purpose
# is the only local hint; a device's frame is built by the host that talks to
# it, which passes that device's roles in. The watch has no microphone, so it
# never claims one.
sub chirp_roles_this_machine {
	my $purpose = lc($ENV{'PURPOSE'} // $ENV{'JAWNOS_PURPOSE'} // '');
	my $roles = &chirp_role_mask('relay');
	if ($purpose =~ /watch/) {
		$roles |= &chirp_role_mask(qw(watch speaker));
	}
	elsif ($purpose =~ /deck|teletype/) {
		$roles |= &chirp_role_mask(qw(controller speaker microphone display));
	}
	elsif ($purpose =~ /mobile|phone/) {
		$roles |= &chirp_role_mask(qw(phone homebase ivr speaker microphone display));
	}
	elsif ($purpose =~ /server/) {
		$roles |= &chirp_role_mask(qw(server homebase ivr speaker microphone));
	}
	else {
		$roles |= &chirp_role_mask(qw(computer homebase ivr speaker microphone display));
	}
	return $roles;
}

sub chirp_send_payload {
	my ($rating, $args) = @_;
	$args ||= {};
	$rating = eval { &visibility_site_rating() } unless defined $rating && $rating =~ /^[123]$/;
	$rating = 2 unless defined $rating && $rating =~ /^[123]$/;
	my $roles = $args->{'roles'};
	$roles = &chirp_roles_this_machine() unless defined $roles && $roles =~ /^\d+$/;
	my $state = $args->{'state'} // 0;
	my $hello = &chirp_hello_payload({
		roles => $roles, state => $state,
		volume => ($args->{'volume'} // $args->{'volume_level'} // 0),
	});
	return &chirp_presence_payload($rating, $rating == 2 ? 0 : 200, $hello);
}

sub chirp_presence_send {
	my ($args) = @_;
	$args ||= {};
	my $key = $args->{'key'};
	$key = &chirp_audio_key() unless defined $key;
	return { ok => 0, error => 'key' } unless defined $key && length $key;
	my $slot = $args->{'slot'};
	$slot = &chirp_slot(&chirp_house_now()) unless defined $slot && $slot =~ /^\d+$/;
	my $origin = $args->{'origin'};
	$origin = &chirp_short_id(&signatorial_designer()) unless defined $origin && $origin =~ /^\d+$/;
	my $payload = $args->{'payload'};
	unless (defined $payload) {
		my $volume = defined $args->{'volume'} ? $args->{'volume'}
			: (eval { &chirp_output_volume_level() } // 0);
		$payload = &chirp_send_payload($args->{'rating'}, { %{$args}, volume => $volume });
	}
	my $frame = &chirp_frame_new({
		key         => $key,
		flags       => &chirp_flag_mask('relay'),
		type        => &chirp_type_id('presence'),
		origin      => $origin,
		destination => 0,
		seq         => &chirp_next_seq(),
		slot        => $slot,
		payload     => $payload,
	});
	my $bytes = &chirp_frame_encode($frame);
	return { ok => 0, error => 'encode' } unless defined $bytes;
	my $profile = &chirp_transport_profile($args->{'profile'});
	my $pcm = &chirp_transport_pcm($bytes, $profile);
	my $sent_at = int(Time::HiRes::time() * 1000);
	my $played = &chirp_audio_play($pcm, { %{$args}, rate => $profile->{'rate'} });
	my $sent_rating = &chirp_presence_rating($payload);
	if ($played) {
		my $sent_roles = $args->{'roles'};
		$sent_roles = &chirp_roles_this_machine() unless defined $sent_roles && $sent_roles =~ /^\d+$/;
		&chirp_sent_record({
			at         => $sent_at,
			slot       => $slot,
			seq        => $frame->{'seq'},
			origin     => $origin,
			rating     => $sent_rating,
			place      => &chirp_place_type($sent_rating),
			roles      => $sent_roles,
			role_names => [ &chirp_role_names($sent_roles) ],
			device     => 'self',
		});
	}
	return {
		ok      => $played ? 1 : 0,
		slot    => $slot,
		seq     => $frame->{'seq'},
		rating  => $sent_rating,
		bytes   => length $bytes,
		burst_ms => &chirp_transport_burst_ms($bytes, $profile),
	};
}

# A relay is the same frame one hop on, so it is just its bytes on the same
# speaker. It waits for a free output line and gives up after one try; the origin
# will speak again in a few slots and a lost hop is not worth holding the device.
sub chirp_relay_send {
	my ($frame, $args) = @_;
	$args ||= {};
	my $bytes = &chirp_frame_encode($frame);
	return 0 unless defined $bytes;
	return 0 if &chirp_audio_busy('output');
	my $profile = &chirp_transport_profile($args->{'profile'});
	return &chirp_audio_play(&chirp_transport_pcm($bytes, $profile), { %{$args}, rate => $profile->{'rate'} });
}

# The acknowledgement to a message frame is an ordinary frame, so it leaves on
# the same speaker path as a relay: yield to a call or a track, then play. The
# capture that heard the request has just ended, which is the start of the reply
# slot the sender reserved.
sub chirp_ack_send {
	my ($frame, $args) = @_;
	$args ||= {};
	my $bytes = &chirp_frame_encode($frame);
	return 0 unless defined $bytes;
	return 0 if &chirp_audio_busy('output');
	my $profile = &chirp_transport_profile($args->{'profile'});
	return &chirp_audio_play(&chirp_transport_pcm($bytes, $profile), { %{$args}, rate => $profile->{'rate'} });
}

# The lead-in before a slot boundary. The Android service discards 200 ms of
# settling before it writes PCM and its broadcast has a launch delay, so the
# host wakes with both already paid and the recorded window begins early
# enough for the scan to absorb the remaining launch jitter.
sub chirp_capture_lead_ms {
	my $tools = eval { &chirp_audio_tools() } || {};
	if (($tools->{'record'} // '') eq 'android') {
		return $CHIRP_CAPTURE_LEAD_MS + $CHIRP_ANDROID_WARMUP_MS + $CHIRP_ANDROID_LEAD_MS;
	}
	return $CHIRP_CAPTURE_LEAD_MS;
}

# One slot of listening: wait for the window, capture across it, scan, then route
# what came back. The slot is the boundary the capture is aimed at, so a frame
# sent at its start is fresh even though the capture ends a little after it.
sub chirp_capture_slot {
	my ($router, $args) = @_;
	$args ||= {};
	my $profile = &chirp_transport_profile($args->{'profile'});
	my $slot = $args->{'slot'};
	$slot = &chirp_slot(&chirp_house_now() + &chirp_capture_lead_ms())
		unless defined $slot && $slot =~ /^\d+$/;
	my $ms = $args->{'read_ms'};
	$ms = $CHIRP_CAPTURE_LEAD_MS + &chirp_slot_ms() + $CHIRP_CAPTURE_TAIL_MS
		unless defined $ms && $ms =~ /^\d+$/ && $ms > 0;
	my $pcm;
	if (ref $args->{'broker'} eq 'HASH') {
		$pcm = &chirp_audio_broker_read($args->{'broker'}, $ms, 1, ($ms / 1000) + 1);
	}
	else {
		$pcm = &chirp_audio_capture($ms, { %{$args}, rate => $profile->{'rate'} });
	}
	return { ok => 0, error => 'capture' } unless defined $pcm && length $pcm;
	my $scan = &chirp_transport_scan($pcm, $profile, {
		from_ms  => 0,
		to_ms    => $args->{'scan_ms'} // $CHIRP_SCAN_MS,
		step_ms  => $CHIRP_SCAN_STEP_MS,
	});
	unless ($scan->{'ok'}) {
		# A miss is the common case on a quiet house, so the level is sampled
		# rather than unpacked whole: silence and a masked chirp are told apart
		# by the peak, and a sample every sixteenth is enough for that.
		my $peak = 0;
		for (my $i = 0; $i + 1 < length($pcm); $i += 32) {
			my $sample = unpack('s<', substr($pcm, $i, 2));
			my $abs = $sample < 0 ? -$sample : $sample;
			$peak = $abs if $abs > $peak;
		}
		return { ok => 1, heard => 0, slot => $slot, peak => $peak,
			capture_ms => int(length($pcm) / 2 / $profile->{'rate'} * 1000) };
	}
	my $capture_wall = int(Time::HiRes::time() * 1000) - int(length($pcm) / 2 / $profile->{'rate'} * 1000);
	# A dominant preamble can still be a neighbour's window if the capture is
	# noisy; the MAC is the authority, so try the next candidate rather than give
	# up on the slot. A frame that fails verification leaves the router untouched.
	my ($routed, $tries, $from) = (undef, 0, 0);
	while ($tries++ < 16) {
		$routed = &chirp_listen_bytes($router, $scan->{'bytes'}, {
			now_slot         => $slot,
			now_ms           => int(Time::HiRes::time() * 1000),
			transmit_wall_ms => $capture_wall + $scan->{'offset_ms'},
			path             => $args->{'path'},
			clock_path       => $args->{'clock_path'},
			neighbour_path   => $args->{'neighbour_path'},
			quality          => $scan->{'quality'},
			level_peak       => $scan->{'level_peak'} // 0,
			level_rms        => $scan->{'level_rms'} // 0,
		});
		last if $routed->{'ok'};
		$from = $scan->{'offset_ms'} + $CHIRP_SCAN_STEP_MS;
		$scan = &chirp_transport_scan($pcm, $profile, {
			from_ms => $from, to_ms => $args->{'scan_ms'} // $CHIRP_SCAN_MS, step_ms => $CHIRP_SCAN_STEP_MS,
		});
		last unless $scan->{'ok'};
	}
	return { ok => 0, error => 'not found', slot => $slot } unless $routed && $routed->{'ok'};
	$routed->{'heard'} = 1;
	$routed->{'slot'} = $slot;
	$routed->{'offset_ms'} = $scan->{'offset_ms'};
	$routed->{'capture_ms'} = int(length($pcm) / 2 / $profile->{'rate'} * 1000);
	if (($routed->{'action'} // '') eq 'relay' && ref $routed->{'frame'} eq 'HASH') {
		$routed->{'relayed'} = &chirp_relay_send($routed->{'frame'}, $args);
	}
	# The acknowledgement to a message frame is spoken here, while the capture that
	# heard the request has just closed and the reserved reply slot has begun.
	if (ref $routed->{'ack'} eq 'HASH') {
		$routed->{'ack_sent'} = &chirp_ack_send($routed->{'ack'}, $args);
	}
	&chirp_announce($routed);
	return $routed;
}

# Tell the start menu the place moved, at most once a couple of seconds for a
# given sender and rating, and leave one line in the log per sender a minute.
sub chirp_announce {
	my ($routed) = @_;
	return unless ref $routed eq 'HASH' && $routed->{'heard'};
	my $frame = $routed->{'frame'};
	return unless ref $frame eq 'HASH';
	my $sender = $frame->{'origin'} // 0;
	my $type = $frame->{'type'} // 0;
	# Only a presence payload starts with a rating; a hello's first byte is the
	# high half of its role mask and must not be mistaken for a place.
	my $rating = $type == &chirp_type_id('presence')
		? &chirp_presence_rating($frame->{'payload'}) : 0;
	my $neighbour = ref $routed->{'neighbour'} eq 'HASH' ? $routed->{'neighbour'} : {};
	my $roles = $neighbour->{'roles'} // 0;
	return unless $rating || $roles;
	my $now = time();
	if (($routed->{'lease_state'} // '') eq 'written') {
		my $seen = $chirp_announced{$sender} || 0;
		my $changed = !defined $chirp_announced{"$sender:$rating"};
		if ($changed || $now - $seen >= 2) {
			$chirp_announced{$sender} = $now;
			$chirp_announced{"$sender:$rating"} = $now;
			eval { &Websocket::send('tab', { console => &Websocket::console_command('startMenuRefresh') }) };
		}
	}
	my $last = $chirp_logged{$sender} || 0;
	return if $last && $now - $last < 60;
	$chirp_logged{$sender} = $now;
	my $place = !$rating ? 'hello' : &chirp_place_type($rating);
	$place = 'hello' unless length $place;
	my $names = join(',', &chirp_role_names($roles));
	$names = 'member' unless length $names;
	my $near = ($neighbour->{'direct_until'} // 0) > ($neighbour->{'heard_at'} // 0)
		? 'near' : 'relayed';
	eval { &subs::log_writer(sprintf('chirp: heard %d (%s, %s) say %s in slot %d',
		$sender, $names, $near, $place, $frame->{'slot'} // 0)) };
	return;
}

# Sleep until the lead-in of the next slot boundary, keeping the supervisor's
# lease. House time maps one-to-one onto wall time, so the wait is measured on
# the wall clock that chirp_house_now reads. Returns 1 once the boundary is
# waited out, or 0 when the broker's recorder died under the wait.
sub chirp_wait_slot {
	my ($lead_ms, $broker) = @_;
	$lead_ms = &chirp_capture_lead_ms() unless defined $lead_ms && $lead_ms =~ /^\d+$/;
	my $now = &chirp_house_now();
	my $slot_ms = &chirp_slot_ms();
	my $next = (int($now / $slot_ms) + 1) * $slot_ms;
	my $wait_ms = $next - $lead_ms - $now;
	$wait_ms += $slot_ms if $wait_ms < 0;
	my $until = Time::HiRes::time() + ($wait_ms / 1000);
	while (1) {
		my $left = $until - Time::HiRes::time();
		last if $left <= 0;
		&subs::subprocessor_heartbeat();
		if (ref $broker eq 'HASH') {
			# Drain the open stream in real time. Sleeping after a drain let
			# the pipe fall seconds behind, so the capture a slot later was
			# reading stale audio and missed the burst.
			my $slice = $left > 0.1 ? 100 : int($left * 1000);
			$slice = 1 if $slice < 1;
			my $drained = &chirp_audio_broker_read($broker, $slice, 0, $left);
			# A recorder that died on open (a bogus default source, a device
			# that vanished) sits at pipe EOF, which reads back instantly
			# forever: honour the dead read instead of burning the rest of
			# the slot spinning on it. The caller closes and backs off.
			return 0 unless defined $drained;
		}
		else {
			select(undef, undef, undef, $left > 0.5 ? 0.5 : $left);
		}
	}
	return 1;
}

# The listener job. A machine with no recorder, no house key, or the chirp_mesh
# setting off sleeps instead of holding a device; the job wrapper calls again
# after a pause, so turning the setting on needs no restart.
sub chirp_listen_loop {
	my $tools = &chirp_audio_tools();
	unless (defined $tools->{'record'}) {
		&chirp_idle(60);
		return;
	}
	unless (&chirp_setting_on('chirp_mesh')) {
		&chirp_idle(60);
		return;
	}
	my $key = &chirp_audio_key();
	unless (length $key) {
		&chirp_idle(300);
		return;
	}
	my $name = &signatorial_designer();
	my $router = &chirp_router_new({
		me  => &chirp_short_id($name),
		key => $key,
	});
	my $phase = &chirp_send_phase($name, $CHIRP_SEND_PERIOD);
	my $started_at = time();
	my %known;    # origin => { phase => int, at => wall time heard }
	my %last_attempt;    # phase => wall time it was last listened to
	my $busy_logged = 0;
	my $broker_failures = 0;    # consecutive dead-recorder failures in this pass
	my $broker_fail_logged_at = 0;
	my $next_setting = time() + 60;
	my $broker;
	my $aligned = 0;
	my $stream_house_ms = 0;
	my $is_android = (($tools->{'record'} // '') eq 'android');
	my $slot_ms = &chirp_slot_ms();
	my $scan_ms = $is_android ? $CHIRP_ANDROID_SCAN_MS : $CHIRP_SCAN_MS;
	my $read_ms = $is_android ? $CHIRP_ANDROID_CAPTURE_MS : $CHIRP_LISTEN_WINDOW_MS;
	my $slot_wanted = sub {
		my ($slot, $phases, $open) = @_;
		return 1 if $open;
		my $discover = (($slot % $CHIRP_DISCOVER_SLOTS) < $CHIRP_SEND_PERIOD) ? 1 : 0;
		return 1 if $discover;
		return &chirp_listen_slot_wanted($slot, $CHIRP_SEND_PERIOD, $phases) if @{$phases};
		return (($slot % $CHIRP_FIRST_LOOK_SLOTS) < $CHIRP_SEND_PERIOD) ? 1 : 0;
	};
	my $learn = sub {
		my ($routed) = @_;
		return unless ref $routed eq 'HASH';
		if (($routed->{'action'} // '') eq 'deliver' || ($routed->{'action'} // '') eq 'relay') {
			my $frame = $routed->{'frame'};
			my $sender = ref $frame eq 'HASH' ? $frame->{'origin'} : undef;
			$known{$sender} = { phase => $sender % $CHIRP_SEND_PERIOD, at => time() }
				if defined $sender && $sender =~ /^\d+$/;
		}
	};
	# A recorder that dies on open must not be reopened in a tight loop:
	# pause between tries, growing to a minute, and say so in the log at
	# most every five minutes. Any healthy stream window resets the count.
	my $broker_backoff = sub {
		$broker_failures++;
		my $pause = $broker_failures >= 5 ? 60 : 5 * (2 ** ($broker_failures - 1));
		if (time() - $broker_fail_logged_at >= 300) {
			$broker_fail_logged_at = time();
			eval { &subs::log_writer('chirp: capture recorder keeps dying; backing off ' . $pause . 's between tries') };
		}
		&chirp_idle($pause);
	};
	while (1) {
		&subs::subprocessor_heartbeat();
		if (time() >= $next_setting) {
			$next_setting = time() + 60;
			# A setting turned off must stop the microphone without a restart.
			unless (&chirp_setting_on('chirp_mesh')) {
				&chirp_audio_broker_close($broker) if ref $broker eq 'HASH';
				return;
			}
		}
		# One capture stays open across slots so the desktop's indicator does not
		# blink; a stranger on the microphone closes it for the pause and the
		# next free slot opens it again.
		if (&chirp_audio_busy('input')) {
			if (ref $broker eq 'HASH') {
				&chirp_audio_broker_close($broker);
				$broker = undef;
				$aligned = 0;
			}
			unless ($busy_logged++) {
				eval { &subs::log_writer('chirp: the microphone is in use; listening paused') };
			}
			&chirp_wait_slot();
			next;
		}
		$busy_logged = 0;
		# Hearing one peer must not close the microphone to the other phases
		# before the listener has had a full pass over them; one T-Deck on
		# phase 0 would otherwise hide the phone on phase 3 for two minutes.
		my $settling = (time() - $started_at) < $CHIRP_SETTLE_SECONDS
			&& scalar(keys %known) < 2;
		my @phases = $settling ? () : &chirp_listen_phases(\%known, time());
		if (!$is_android) {
			$broker = eval { &chirp_audio_broker_open({}) } unless ref $broker eq 'HASH';
			unless (ref $broker eq 'HASH') {
				&chirp_wait_slot();
				next;
			}
			unless ($aligned) {
				unless (&chirp_wait_slot($CHIRP_LISTEN_LEAD_MS, $broker)) {
					&chirp_audio_broker_close($broker);
					$broker = undef;
					$broker_backoff->();
					next;
				}
				$broker_failures = 0;
				$stream_house_ms = &chirp_house_now();
				$aligned = 1;
			}
			my $base = int(($stream_house_ms + $CHIRP_LISTEN_LEAD_MS + $slot_ms - 1) / $slot_ms);
			$base++ while ($base * $slot_ms - $CHIRP_LISTEN_LEAD_MS) < $stream_house_ms;
			my ($pick_abs, $pick_phase, $pick_score);
			for my $step (0 .. 2 * $CHIRP_SEND_PERIOD - 1) {
				my $cand = $base + $step;
				my $slot = $cand & 0xFFFF;
				# This machine speaks in its own slot; hearing itself would mask
				# the neighbour it is beside, so the capture yields to the beacon.
				next if &chirp_send_slot($slot, $phase, $CHIRP_SEND_PERIOD);
				next unless $slot_wanted->($slot, \@phases, $settling);
				my $p = $slot % $CHIRP_SEND_PERIOD;
				my $score = defined $last_attempt{$p} ? $last_attempt{$p} : -1;
				if (!defined $pick_abs || $score < $pick_score) {
					($pick_abs, $pick_phase, $pick_score) = ($cand, $p, $score);
				}
			}
			unless (defined $pick_abs) {
				# Nothing due in this window; drain one slot so the stream clock
				# moves on, then look again.
				my $gap = $slot_ms;
				my $drain_dead = 0;
				while ($gap > 0) {
					&subs::subprocessor_heartbeat();
					my $chunk = $gap > 500 ? 500 : $gap;
					my $drained = eval { &chirp_audio_broker_read($broker, $chunk, 0, ($chunk / 1000) + 2) };
					if (!defined $drained) {
						&chirp_audio_broker_close($broker);
						$broker = undef;
						$aligned = 0;
						$drain_dead = 1;
						last;
					}
					$stream_house_ms += $chunk;
					$gap -= $chunk;
				}
				if ($drain_dead) {
					$broker_backoff->();
				}
				else {
					$broker_failures = 0;
				}
				next;
			}
			my $win_start = $pick_abs * $slot_ms - $CHIRP_LISTEN_LEAD_MS;
			my $gap = $win_start - $stream_house_ms;
			my $drain_ok = 1;
			while ($gap > 0 && $drain_ok) {
				&subs::subprocessor_heartbeat();
				if (time() >= $next_setting) {
					$next_setting = time() + 60;
					unless (&chirp_setting_on('chirp_mesh')) {
						&chirp_audio_broker_close($broker);
						return;
					}
				}
				my $chunk = $gap > 500 ? 500 : $gap;
				my $drained = eval { &chirp_audio_broker_read($broker, $chunk, 0, ($chunk / 1000) + 2) };
				if (!defined $drained) { $drain_ok = 0; last; }
				$stream_house_ms += $chunk;
				$gap -= $chunk;
			}
			unless ($drain_ok) {
				&chirp_audio_broker_close($broker);
				$broker = undef;
				$aligned = 0;
				$broker_backoff->();
				next;
			}
			$broker_failures = 0;
			my $slot = $pick_abs & 0xFFFF;
			$last_attempt{$pick_phase} = time();
			# Read the wider window: the scan looks at its first 400 ms for the
			# preamble, and the decoder needs the whole 1.92 s frame that follows.
			my $routed = eval { &chirp_capture_slot($router, {
				slot => $slot, broker => $broker, read_ms => $read_ms, scan_ms => $scan_ms,
			}) };
			if (!ref $routed || (($routed->{'ok'} // 1) == 0 && ($routed->{'error'} // '') eq 'capture')) {
				# A broker that died leaves the next slot to a fresh open,
				# after a pause: reopening at once is the spin this avoids.
				&chirp_audio_broker_close($broker);
				$broker = undef;
				$aligned = 0;
				$broker_backoff->();
				next;
			}
			$broker_failures = 0;
			$stream_house_ms += $read_ms;
			$learn->($routed);
			next;
		}
		# Android captures are one broadcast each: the launch, the 200 ms
		# settling warmup and the full frame take more than a slot, so the next
		# reachable slot is picked by rotating through the due phases instead of
		# getting stuck on one slot parity.
		my $lead_ms = &chirp_capture_lead_ms();
		my $house = &chirp_house_now();
		my $wall = Time::HiRes::time();
		my $abs = int($house / $slot_ms) + 1;
		$abs++ while (($abs * $slot_ms - $lead_ms) < ($house + 50));
		my ($pick_abs, $pick_phase, $pick_score);
		for my $step (0 .. 2 * $CHIRP_SEND_PERIOD - 1) {
			my $cand = $abs + $step;
			my $slot = $cand & 0xFFFF;
			next if &chirp_send_slot($slot, $phase, $CHIRP_SEND_PERIOD);
			next unless $slot_wanted->($slot, \@phases, $settling);
			my $p = $slot % $CHIRP_SEND_PERIOD;
			my $score = defined $last_attempt{$p} ? $last_attempt{$p} : -1;
			if (!defined $pick_abs || $score < $pick_score) {
				($pick_abs, $pick_phase, $pick_score) = ($cand, $p, $score);
			}
		}
		unless (defined $pick_abs) {
			select(undef, undef, undef, 1.0);
			next;
		}
		my $target_wall = $wall + (($pick_abs * $slot_ms - $lead_ms - $house) / 1000);
		while (1) {
			&subs::subprocessor_heartbeat();
			if (time() >= $next_setting) {
				$next_setting = time() + 60;
				unless (&chirp_setting_on('chirp_mesh')) { return; }
			}
			my $left = $target_wall - Time::HiRes::time();
			last if $left <= 0;
			select(undef, undef, undef, $left > 0.5 ? 0.5 : $left);
		}
		my $slot = $pick_abs & 0xFFFF;
		$last_attempt{$pick_phase} = time();
		my $routed = eval { &chirp_capture_slot($router, {
			slot => $slot, read_ms => $read_ms, scan_ms => $scan_ms,
		}) };
		if (!ref $routed || (($routed->{'ok'} // 1) == 0 && ($routed->{'error'} // '') eq 'capture')) {
			# The service refused or died; pause so a missing permission or a
			# busy device does not spin.
			select(undef, undef, undef, 1.0);
			next;
		}
		$learn->($routed);
	}
}

# How early the beacon opens the speaker: a desktop player and the phone's
# foreground service both take a moment to start, and the listener scans from
# the slot's lead. Starting just before the boundary puts the burst where the
# listener looks instead of anywhere in the two-second slot.
sub chirp_send_lead_ms {
	my $tools = eval { &chirp_audio_tools() } || {};
	return $CHIRP_ANDROID_SEND_LEAD_MS if ($tools->{'play'} // '') eq 'android';
	return $CHIRP_SEND_LEAD_MS;
}

# Who this machine speaks for in a slot: itself and, when plugged into its USB
# console, the T-Deck and the T-Watch. Each embedded chip id is hashed to an
# origin whose send slot does not collide with the host's or the house's.
sub _chirp_beacon_avoid_phases {
	my ($phase, $chip_id, $extra) = @_;
	# The host's slot is first, then any other embedded sender (the deck for
	# the watch) so chirp_embedded_origin keeps the two boards in separate slots
	# even when every phase is already claimed by peers.
	my @avoid = ($phase);
	if (ref $extra eq 'ARRAY') {
		foreach my $p (@{$extra}) {
			next unless defined $p && $p =~ /^\d+$/;
			$p = $p % $CHIRP_SEND_PERIOD;
			push @avoid, $p unless grep { $_ == $p } @avoid;
		}
	}
	my %own_origin;
	foreach my $origin (&chirp_embedded_origins($chip_id)) {
		$own_origin{$origin} = 1 if $origin;
	}
	my $seen = eval { &chirp_neighbour_read() } || {};
	foreach my $row (values %{$seen}) {
		next unless ref $row eq 'HASH';
		my $o = $row->{'origin'};
		next unless defined $o && $o =~ /^\d+$/;
		# A board heard on its own earlier origin must not push itself to
		# another candidate every minute.
		next if $own_origin{$o};
		my $p = $o % $CHIRP_SEND_PERIOD;
		push @avoid, $p unless grep { $_ == $p } @avoid;
	}
	my $rows = eval { &subs::db_select('remote_machines')->hashes } || [];
	$rows = eval { [ @{$rows} ] } || [];
	foreach my $rm (@{$rows}) {
		next unless ref $rm eq 'HASH';
		my $sig = $rm->{'signatorial'} // '';
		next unless length $sig;
		my $o = eval { &chirp_short_id($sig) } || 0;
		next unless $o;
		my $p = $o % $CHIRP_SEND_PERIOD;
		push @avoid, $p unless grep { $_ == $p } @avoid;
	}
	return \@avoid;
}

sub chirp_beacon_senders {
	my ($key, $phase, $args) = @_;
	$args ||= {};
	my $name = &signatorial_designer();
	my $origin = &chirp_short_id($name);
	my @senders = ({
		kind => 'self', name => $name, origin => $origin, phase => $phase, device => 'self',
	});
	my $deck = ref $args->{'deck'} eq 'HASH' ? $args->{'deck'} : &chirp_deck_device($args);
	my $deck_phase;
	if (ref $deck eq 'HASH' && $deck->{'port'} && $deck->{'chip_id'}) {
		# Keep the deck out of the host's slot and out of the slots the house
		# already uses. The phone and the first T-Deck candidate both hash to
		# phase 3, so choosing a new deck origin every beacon would make the
		# two garble each other in the same slot.
		my $avoid = &_chirp_beacon_avoid_phases($phase, $deck->{'chip_id'});
		my $deck_origin = &chirp_embedded_origin($deck->{'chip_id'}, $avoid, $CHIRP_SEND_PERIOD);
		$deck_phase = $deck_origin % $CHIRP_SEND_PERIOD;
		push @senders, {
			kind   => 'deck',
			deck   => $deck,
			origin => $deck_origin,
			phase  => $deck_phase,
			device => 'deck:' . $deck->{'chip_id'},
			name   => $deck->{'name'} // 'T-Deck',
		};
	}
	my $watch = ref $args->{'watch'} eq 'HASH' ? $args->{'watch'} : &chirp_watch_device($args);
	if (ref $watch eq 'HASH' && $watch->{'port'} && $watch->{'chip_id'}) {
		# The watch must also stay out of the deck's slot when both boards are
		# plugged in, or the two garble each other.
		my @extra = defined $deck_phase ? ($deck_phase) : ();
		my $avoid = &_chirp_beacon_avoid_phases($phase, $watch->{'chip_id'}, \@extra);
		my $watch_origin = &chirp_embedded_origin($watch->{'chip_id'}, $avoid, $CHIRP_SEND_PERIOD);
		push @senders, {
			kind   => 'watch',
			watch  => $watch,
			origin => $watch_origin,
			phase  => $watch_origin % $CHIRP_SEND_PERIOD,
			device => 'watch:' . $watch->{'chip_id'},
			name   => $watch->{'name'} // 'T-Watch',
		};
	}
	return \@senders;
}

# The beacon job: speak this machine's place once every period, in the slot its
# routing id owns, and do the same for a deck on its USB console in the deck's
# own slot. It never captures, so it cannot hear and repeat itself.
sub chirp_beacon_loop {
	my $tools = &chirp_audio_tools();
	unless (defined $tools->{'play'}) {
		eval { &subs::log_writer('chirp: no player is available; the beacon is idle') };
		&chirp_idle(60);
		return;
	}
	unless (&chirp_setting_on('chirp_mesh') && &chirp_setting_on('chirp_send')) {
		eval { &subs::log_writer('chirp: mesh or send is off; the beacon is idle') };
		&chirp_idle(60);
		return;
	}
	my $key = &chirp_audio_key();
	unless (length $key) {
		eval { &subs::log_writer('chirp: no house key is available; the beacon is idle') };
		&chirp_idle(15);
		return;
	}
	my $name = &signatorial_designer();
	my $phase = &chirp_send_phase($name, $CHIRP_SEND_PERIOD);
	my $origin = &chirp_short_id($name);
	my $senders = &chirp_beacon_senders($key, $phase, {});
	my $next_refresh = time() + 60;
	my $busy_logged = 0;
	my %logged_at;
	my $log_once = sub {
		my ($key, $text) = @_;
		return if ($logged_at{$key} || 0) > time() - 60;
		$logged_at{$key} = time();
		eval { &subs::log_writer($text) };
	};
	my $next_setting = time() + 60;
	while (1) {
		&subs::subprocessor_heartbeat();
		if (time() >= $next_setting) {
			$next_setting = time() + 60;
			return unless &chirp_setting_on('chirp_mesh') && &chirp_setting_on('chirp_send');
		}
		if (time() >= $next_refresh) {
			$next_refresh = time() + 60;
			$senders = &chirp_beacon_senders($key, $phase, {});
		}
		my $now_ms = &chirp_house_now();
		my $now_wall = Time::HiRes::time();
		my $slot_ms = &chirp_slot_ms();
		my $cur = &chirp_slot($now_ms);
		my ($pick, $pick_slot, $pick_start);
		foreach my $sender (@{$senders}) {
			my $next = $cur + 1;
			my $guard = 0;
			while (!&chirp_send_slot($next, $sender->{'phase'}, $CHIRP_SEND_PERIOD) && $guard++ < 512) {
				$next++;
			}
			my $start_ms = &chirp_slot_start_ms($next, $now_ms + $slot_ms);
			if (!$pick || $start_ms < $pick_start) {
				($pick, $pick_slot, $pick_start) = ($sender, $next, $start_ms);
			}
		}
		last unless $pick;
		# House time may carry a learned skew; measure the wait from the same
		# clock it names, then wait on the wall clock that ticks at the same rate.
		my $start_wall = $now_wall + (($pick_start - $now_ms) / 1000);
		my $pick_kind = $pick->{'kind'} // '';
		my $lead_ms = $pick_kind eq 'deck' ? $CHIRP_DECK_SEND_LEAD_MS
			: $pick_kind eq 'watch' ? $CHIRP_WATCH_SEND_LEAD_MS
			: &chirp_send_lead_ms();
		my $wake_wall = $start_wall - ($lead_ms / 1000);
		while (1) {
			&subs::subprocessor_heartbeat();
			if (time() >= $next_setting) {
				$next_setting = time() + 60;
				return unless &chirp_setting_on('chirp_mesh') && &chirp_setting_on('chirp_send');
			}
			my $left = $wake_wall - Time::HiRes::time();
			last if $left <= 0;
			select(undef, undef, undef, $left > 0.5 ? 0.5 : $left);
		}
		my $slot = $pick_slot & 0xFFFF;
		if ($pick->{'kind'} eq 'deck') {
			my $res = eval { &chirp_deck_send({
				deck        => $pick->{'deck'},
				slot        => $slot,
				origin      => $pick->{'origin'},
				avoid_phase => $phase,
				key         => $key,
			}) };
			unless (ref $res eq 'HASH' && $res->{'ok'}) {
				my $why = ref $res eq 'HASH' ? ($res->{'error'} // 'refused') : 'failed';
				$log_once->('deck', 'chirp: the deck did not take the frame (' . $why . ')');
			}
			my $after = ($start_wall + 0.15) - Time::HiRes::time();
			select(undef, undef, undef, $after) if $after > 0;
			next;
		}
		if ($pick->{'kind'} eq 'watch') {
			my $res = eval { &chirp_watch_send({
				watch       => $pick->{'watch'},
				slot        => $slot,
				origin      => $pick->{'origin'},
				avoid_phase => $phase,
				key         => $key,
			}) };
			unless (ref $res eq 'HASH' && $res->{'ok'}) {
				my $why = ref $res eq 'HASH' ? ($res->{'error'} // 'refused') : 'failed';
				$log_once->('watch', 'chirp: the watch did not take the frame (' . $why . ')');
			}
			my $after = ($start_wall + 0.15) - Time::HiRes::time();
			select(undef, undef, undef, $after) if $after > 0;
			next;
		}
		if (&chirp_audio_busy('output')) {
			unless ($busy_logged++) {
				eval { &subs::log_writer('chirp: the speaker is in use; this slot was skipped') };
			}
			my $after = ($start_wall + 0.25) - Time::HiRes::time();
			select(undef, undef, undef, $after > 0.5 ? 0.5 : ($after > 0 ? $after : 0.1));
			next;
		}
		$busy_logged = 0;
		# The outbox has priority in this machine's own slot: one message
		# frame replaces the presence, and the presence resumes as soon as
		# nothing is pending. A message waiting for its retry slot or for an
		# ack still leaves the presence to keep the place lease alive.
		my $step = eval { &chirp_message_step($slot, {
			key     => $key,
			origin  => $origin,
			audio   => 1,
			play    => 1,
		}) };
		unless (ref $step eq 'HASH' && $step->{'sent'}) {
			my $pres = eval { &chirp_presence_send({ slot => $slot }) };
			unless (ref $pres eq 'HASH' && $pres->{'ok'}) {
				my $why = ref $pres eq 'HASH' ? ($pres->{'error'} // 'refused')
					: ($@ ? ($@ =~ s/\s+/ /gr) : 'failed');
				$log_once->('send', 'chirp: the presence frame failed (' . $why . ')');
			}
		}
		my $after = ($start_wall + 0.15) - Time::HiRes::time();
		select(undef, undef, undef, $after) if $after > 0;
	}
}

# Wait without holding a device, still beating. The job wrappers call this when
# the machine cannot take part and then try again.
sub chirp_idle {
	my ($seconds) = @_;
	$seconds = 60 unless defined $seconds && $seconds =~ /^\d+$/ && $seconds > 0;
	my $until = Time::HiRes::time() + $seconds;
	while (1) {
		my $left = $until - Time::HiRes::time();
		last if $left <= 0;
		&subs::subprocessor_heartbeat();
		select(undef, undef, undef, $left > 10 ? 10 : $left);
	}
	return;
}

# ---- the capture broker ----------------------------------------------------
# Opening the microphone per slot is what makes the desktop's capture indicator
# blink: every fork and close toggles it. The broker opens one recorder and keeps
# it open across slots, draining between them so the pipe never backs up and each
# slot is a window on the same stream. The device follows the jawnos-audio engine
# when it is serving a patch (the engine already holds that node, so the broker
# rides it) and falls back to the system default when the engine is off.

# The engine's bound input node from a status answer, or '' when the engine is
# not serving a plan. A plan may carry the guitar first; the room microphone is
# the one the house names mic/voice/talk, and otherwise the first bound input.
# `@DEFAULT_SOURCE@` is the engine's own alias, not a usable parec device.
sub chirp_audio_engine_device {
	my ($status) = @_;
	return '' unless ref $status eq 'HASH';
	my $plan = $status->{'plan'};
	return '' unless ref $plan eq 'HASH';
	my $rows = $plan->{'inputs'};
	return '' unless ref $rows eq 'ARRAY';
	my @usable;
	for my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $node = defined $row->{'node'} ? $row->{'node'} : '';
		next unless length $node;
		next if $node eq '@DEFAULT_SOURCE@';
		push @usable, [ defined $row->{'id'} ? $row->{'id'} : '', $node ];
	}
	for my $u (@usable) {
		return $u->[1] if lc($u->[0]) =~ /mic|voice|talk/;
	}
	return @usable ? $usable[0][1] : '';
}

# The source one capture should open. An explicit device wins; otherwise follow
# the engine's bound input; otherwise the system default (''). The engine query
# is a short probe so a busy or wedged engine costs a second at most.
sub chirp_audio_device {
	my ($args) = @_;
	$args ||= {};
	my $explicit = $args->{'device'};
	return $explicit if defined $explicit && length $explicit;
	my $status = eval {
		require JawnOS::Audio::Engine;
		JawnOS::Audio::Engine::audio_engine_command({ cmd => 'status', probe => 1 }, 1);
	};
	return &chirp_audio_engine_device($status);
}

# One long-lived recorder. The handle carries its pid, pipe and rate; the caller
# reads windows from it and closes it when the stream dies or a stranger takes
# the microphone. Forked rather than shelled so the job can terminate it
# cleanly; a recorder writing into a pipe whose reader is gone gets SIGPIPE.
sub chirp_audio_broker_open {
	my ($args) = @_;
	$args ||= {};
	my $rate = $args->{'rate'};
	$rate = $CHIRP_AUDIO_RATE unless defined $rate && $rate =~ /^\d+$/ && $rate > 0;
	my $tool = $args->{'record'};
	$tool = &chirp_audio_tools()->{'record'} unless defined $tool && length $tool;
	return undef unless defined $tool && length $tool;
	return undef if $tool eq 'android';
	my $device = exists $args->{'device'} ? $args->{'device'} : &chirp_audio_device($args);
	my @argv = &chirp_audio_argv('capture', $tool, $rate, $device);
	pipe(my $out, my $in) or return undef;
	my $pid = fork();
	unless (defined $pid) {
		close $out;
		close $in;
		return undef;
	}
	if (!$pid) {
		close $out;
		open(STDOUT, '>&', $in) or exit 127;
		open(STDERR, '>', File::Spec->devnull());
		exec { $argv[0] } @argv;
		exit 127;
	}
	close $in;
	binmode $out;
	# A frame takes half a second to decode; the default 64 KB pipe holds only
	# 0.68 s at 48 kHz mono, so widen it and let the recorder run ahead while
	# Perl scans instead of blocking and dropping the next slot.
	if ($^O eq 'linux') {
		eval { fcntl($out, 1031, 1048576) };    # F_SETPIPE_SZ
	}
	return { pid => $pid, fh => $out, rate => $rate, device => $device };
}

# Read (or discard) the next $ms of PCM from the broker. A live recorder always
# returns bytes -- silence is zeros -- so a short read means the process died and
# the caller should reopen. A false $keep drains the stream between slots.
sub chirp_audio_broker_read {
	my ($broker, $ms, $keep, $timeout) = @_;
	return undef unless ref $broker eq 'HASH' && $broker->{'fh'};
	$ms = 200 unless defined $ms && $ms =~ /^\d+$/ && $ms > 0;
	$timeout = ($ms / 1000) + 0.5
		unless defined $timeout && $timeout =~ /^\d+(?:\.\d+)?$/ && $timeout > 0;
	my $want = int($broker->{'rate'} * $ms / 1000) * 2;
	return '' if $want <= 0;
	my $pcm = &chirp_audio_read_pcm($broker->{'fh'}, $want, $timeout);
	return undef unless defined $pcm && length $pcm;
	return $keep ? $pcm : '';
}

sub chirp_audio_broker_close {
	my ($broker) = @_;
	return unless ref $broker eq 'HASH';
	close $broker->{'fh'} if $broker->{'fh'};
	if (($broker->{'pid'} // 0) > 0) {
		kill 'TERM', $broker->{'pid'};
		waitpid($broker->{'pid'}, 0);
	}
	$broker->{'fh'} = undef;
	$broker->{'pid'} = 0;
	return;
}

1;
