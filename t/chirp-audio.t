#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/ChirpAudio.pm lib/JawnOS/Domain/Chirp.pm lib/JawnOS/Domain/ChirpTransport.pm perl/jobs.pl perl/President.pl templates/configure/device_lister/body.html.ep templates/configure/misc_setting_list.html.ep perl/help/topics_configure.pl docs/voice-inputs.md
# covers:    The live edge of the ultrasonic mesh: the slot-paced tone profile, a
#            capture scanner that finds a burst at an unknown offset, the house
#            clock the slots are counted on, the send-slot phase, the merge that
#            keeps a stronger live place lease, the busy-stream check that makes a
#            chirp yield the microphone or speaker, the capture broker that follows
#            the engine input and reads one open stream, and the two jobs that run it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use RepoSource;
require JawnOS::Domain::Chirp;
require JawnOS::Domain::ChirpTransport;
require JawnOS::Domain::ChirpAudio;

my $root = repo_root();
my $dir  = tempdir(CLEANUP => 1);

# --- the profile fits one slot ---------------------------------------------
my $ultra = subs::chirp_transport_profile('ultrasonic');
is($ultra->{'symbol_ms'}, 12, 'the ultrasonic symbol is twelve milliseconds');
is($ultra->{'gap_ms'}, 8, 'the gap is eight milliseconds');
is($ultra->{'rate'}, 48000, 'the ultrasonic rate is 48 kHz');

my $key = 'chirp-audio-key';
local $ENV{'JAWNOS_CHIRP_NEIGHBOURS'} = "$dir/neighbours.json";
my $neighbour_path = "$dir/neighbours.json";
my $presence = subs::chirp_frame_new({
	key => $key, type => subs::chirp_type_id('presence'),
	origin => 0x3333, destination => 0, seq => 7, slot => 1234,
	payload => subs::chirp_presence_payload(1, 200),
});
my $presence_bytes = subs::chirp_frame_encode($presence);
my $presence_burst = subs::chirp_transport_burst_ms($presence_bytes, $ultra);
cmp_ok($presence_burst, '<', subs::chirp_slot_ms(), 'a presence burst fits inside one slot');

my $full = subs::chirp_frame_new({
	key => $key, type => subs::chirp_type_id('fragment'),
	origin => 0x3333, destination => 0, seq => 8, slot => 1234,
	payload => 'x' x 16,
});
my $full_burst = subs::chirp_transport_burst_ms(subs::chirp_frame_encode($full), $ultra);
cmp_ok($full_burst, '<=', 2 * subs::chirp_slot_ms(),
	'a full payload spans at most two slots, so it must be fragmented');

# --- the scanner finds a burst at an unknown offset ------------------------
my $bench = subs::chirp_transport_profile('bench');
my $bench_pcm = subs::chirp_transport_pcm($presence_bytes, $bench);
my $padded = ("\0\0" x 600) . $bench_pcm . ("\0\0" x 600);    # 75 ms at 8 kHz
my $scan = subs::chirp_transport_scan($padded, $bench, { from_ms => 0, to_ms => 200, step_ms => 2 });
ok($scan->{'ok'}, 'the scanner finds a padded burst');
is($scan->{'bytes'}, $presence_bytes, 'the scan returns the same frame bytes');
cmp_ok(abs($scan->{'offset_ms'} - 75), '<=', 12, 'the scan names an offset at the start of the padded burst');
my $none = subs::chirp_transport_scan("\0\0" x 8000, $bench, { from_ms => 0, to_ms => 100, step_ms => 4 });
ok(!$none->{'ok'}, 'silence has no burst');
is($none->{'error'}, 'not found', 'the miss is named');

# --- the house clock -------------------------------------------------------
my $clock_path = "$dir/clock.json";
is(subs::chirp_house_skew($clock_path), 0, 'no clock file means no skew');
is(subs::chirp_house_at(10_000_000, $clock_path), 10_000_000, 'house time is wall time at zero skew');
ok(subs::chirp_house_clock_write({ skew_ms => 750, learned_at => 1 }, $clock_path), 'a skew is written');
is(subs::chirp_house_skew($clock_path), 750, 'the skew reads back');
is(subs::chirp_house_at(10_000_000, $clock_path), 10_000_750, 'house time carries the skew');
is(([ stat($clock_path) ])->[2] & 07777, 0600, 'the clock file is private to the machine');
ok(subs::chirp_house_clock_write({ skew_ms => 60_000 }, $clock_path), 'a wild skew is written to the file');
is(subs::chirp_house_skew($clock_path), 0, 'a skew beyond ten seconds is refused');

# A sender three seconds ahead transmits at house 10,003,000, which is slot
# 5001 starting at 10,002,000. We hear it at wall 10,000,000.
subs::chirp_house_clock_write({ skew_ms => 0 }, $clock_path);
my $learned = subs::chirp_house_learn(5001, { wall_ms => 10_000_000, path => $clock_path });
is($learned, 1000, 'a time frame moves the clock half-way toward the sender');
is(subs::chirp_house_skew($clock_path), 1000, 'the learned skew is stored');
my $again = subs::chirp_house_learn(5001, { wall_ms => 10_000_000, path => $clock_path });
is($again, 1500, 'another look converges further toward the same target');
subs::chirp_house_clock_write({ skew_ms => 100 }, $clock_path);
is(subs::chirp_house_learn(5000, { wall_ms => 10_000_000, path => $clock_path }), 0,
	'a skew inside a quarter slot is left alone');
ok(!subs::chirp_house_learn(5000, {}), 'a frame with no transmit moment teaches nothing');

# --- the send-slot phase ---------------------------------------------------
my $phase = subs::chirp_send_phase('jawnos-watch', 4);
cmp_ok($phase, '<', 4, 'the phase is inside the period');
is(subs::chirp_send_phase('jawnos-watch', 4), $phase, 'the same name keeps its phase');
ok(subs::chirp_send_slot($phase, $phase, 4), 'the phase itself is a send slot');
ok(!subs::chirp_send_slot(($phase + 1) % 4, $phase, 4), 'the next slot is not');
ok(subs::chirp_send_slot($phase + 4, $phase, 4), 'the slot four on is');
ok(subs::chirp_send_slot(65535 + $phase - 65535, $phase, 4), 'the ring arithmetic keeps the phase');

# The live beacon speaks every 32 seconds: sixteen two-second slots per phase.
is(subs::chirp_send_period(), 16, 'the live beacon period is sixteen two-second slots');
my $slow_phase = subs::chirp_send_phase('jawnos-watch', subs::chirp_send_period());
ok(subs::chirp_send_slot($slow_phase, $slow_phase, subs::chirp_send_period()),
	'the slow phase is a send slot');
ok(!subs::chirp_send_slot($slow_phase + 4, $slow_phase, subs::chirp_send_period()),
	'a slot four on is kept shut');
ok(subs::chirp_send_slot($slow_phase + 16, $slow_phase, subs::chirp_send_period()),
	'and sixteen slots on speaks again');
ok(!subs::chirp_listen_slot_wanted($slow_phase + 8, subs::chirp_send_period(), [ $slow_phase ]),
	'a listener leaves the microphone shut on a slot no peer uses');

# --- the listening window ---------------------------------------------------
ok(subs::chirp_listen_slot_wanted(7, 4, []), 'an empty table listens every slot');
ok(subs::chirp_listen_slot_wanted(9, 4, [ 1 ]), 'a known phase opens the microphone in its slot');
ok(subs::chirp_listen_slot_wanted(13, 4, [ 1 ]), 'and again four slots on');
ok(!subs::chirp_listen_slot_wanted(10, 4, [ 1 ]), 'a slot no known peer uses keeps it shut');
ok(subs::chirp_listen_slot_wanted(10, 4, [ 1, 2 ]), 'any known phase is enough');
ok(subs::chirp_listen_slot_wanted(10, 4, [ 'x', undef ]), 'junk in the table leaves nothing learned, so the slot is listened to');

# A learned phase expires with the neighbour lease. An adjacent stale phase
# otherwise overlaps a live peer's capture every other period, so the live
# peer is only heard every 64 s and its 70 s lease lapses between visits.
is_deeply([ subs::chirp_listen_phases({
	a => { phase => 9, at => 1000 },
	b => { phase => 8, at => 900 },
	c => { phase => 9, at => 1010 },
}, 1000, 70) ], [ 9 ], 'a phase heard only outside the lease leaves the listen rotation');
is_deeply([ subs::chirp_listen_phases({
	a => { phase => 9, at => 1000 },
	b => { phase => 8, at => 995 },
}, 1000, 70) ], [ 8, 9 ], 'fresh phases stay in the rotation');
is_deeply([ subs::chirp_listen_phases({}, 1000, 70) ], [], 'no learned peers leaves the rotation empty');
like(scalar read_file("$root/lib/JawnOS/Domain/ChirpAudio.pm"),
	qr/\$settling \? \(\) : &chirp_listen_phases\(/,
	'the listener uses only the live learned phases');

# --- the place lease merges rather than overwrites -------------------------
my $lease_path = "$dir/place.json";
my $now = 5_000_000;
my $private = { rating => 1, source => 'chirp', sender => 0x3333, slot => 1234, heard_at => $now, until => $now + 15_000 };
my $public  = { %{$private}, rating => 2, sender => 0x4444 };
my $danger  = { %{$private}, rating => 3, sender => 0x5555 };
is(subs::chirp_lease_offer($private, $lease_path, $now), 'written', 'the first lease is written');
is(subs::chirp_lease_offer($public, $lease_path, $now + 1000), 'kept', 'a public chirp does not erase a private lease');
is(subs::chirp_lease_rating($now + 1000, $lease_path), 1, 'the private rating survives');
is(subs::chirp_lease_offer($danger, $lease_path, $now + 2000), 'written', 'a dangerous chirp takes the lease');
is(subs::chirp_lease_offer($private, $lease_path, $now + 3000), 'kept', 'a private chirp does not lower a dangerous lease');
is(subs::chirp_lease_rating($now + 3000, $lease_path), 3, 'the dangerous rating survives');
is(subs::chirp_lease_offer({ %{$private}, until => $now + 5000 }, $lease_path, $now + 18_000), '', 'a lease already expired is not written');
my $fresh = { %{$private}, heard_at => $now + 18_000, until => $now + 33_000 };
is(subs::chirp_lease_offer($fresh, $lease_path, $now + 18_000), 'written', 'an expired dangerous lease gives way');
is(subs::chirp_lease_rating($now + 18_000, $lease_path), 1, 'the fresh private lease reads');

# --- the listener's meaning path, without a microphone ---------------------
subs::chirp_lease_clear($lease_path);
my $router = subs::chirp_router_new({ me => 0x1111, key => $key });
my $routed = subs::chirp_listen_bytes($router, $scan->{'bytes'}, {
	now_slot => 1234, now_ms => $now, path => $lease_path,
});
is($routed->{'action'}, 'deliver', 'a scanned presence frame is delivered');
is($routed->{'lease_state'}, 'written', 'the listener writes the place lease');
is(subs::chirp_lease_rating($now, $lease_path), 1, 'the leased place is private');
is($routed->{'lease'}->{'sender'}, 0x3333, 'the lease names the chirping device');
is($routed->{'neighbour_state'}, 'written', 'the listener writes the neighbour row');
is(scalar @{ subs::chirp_neighbours($neighbour_path, $now) }, 1, 'the member is in the neighbour table');
my $duplicate = subs::chirp_listen_bytes($router, $scan->{'bytes'}, {
	now_slot => 1234, now_ms => $now, path => $lease_path,
});
is($duplicate->{'error'}, 'duplicate', 'the same frame is not leased twice');

# A frame for another machine is relayed rather than delivered.
my $for_other = subs::chirp_frame_new({
	key => $key, flags => subs::chirp_flag_mask('relay'),
	type => subs::chirp_type_id('state'), origin => 0x3333,
	destination => 0x9999, seq => 12, slot => 1240, payload => "\x01",
});
my $other_router = subs::chirp_router_new({ me => 0x1111, key => $key });
my $relay = subs::chirp_listen_bytes($other_router, subs::chirp_frame_encode($for_other), {
	now_slot => 1240, now_ms => $now, path => $lease_path,
});
is($relay->{'action'}, 'relay', 'a frame for another machine is relayed');
ok(subs::chirp_frame_verify($key, $relay->{'frame'}), 'the relay frame keeps a valid origin tag');
is($relay->{'frame'}->{'ttl'}, subs::chirp_frame_new({})->{'ttl'} - 1, 'the relay spends one hop');

# A time frame moves the clock only when the transmit moment is known.
subs::chirp_house_clock_write({ skew_ms => 0 }, $clock_path);
my $time_frame = subs::chirp_frame_new({
	key => $key, type => subs::chirp_type_id('time'), origin => 0x6666,
	destination => 0, seq => 1, slot => 5001, payload => '',
});
my $time_router = subs::chirp_router_new({ me => 0x1111, key => $key });
subs::chirp_listen_bytes($time_router, subs::chirp_frame_encode($time_frame), {
	now_slot => 5001, now_ms => $now, clock_path => $clock_path, path => $lease_path,
});
is(subs::chirp_house_skew($clock_path), 0, 'a time frame without a transmit moment does not move the clock');
my $timed_router = subs::chirp_router_new({ me => 0x1111, key => $key });
subs::chirp_listen_bytes($timed_router, subs::chirp_frame_encode($time_frame), {
	now_slot => 5001, now_ms => $now, clock_path => $clock_path,
	transmit_wall_ms => 10_000_000, path => $lease_path,
});
is(subs::chirp_house_skew($clock_path), 1000, 'a time frame with its transmit moment moves the clock');

# --- a frame from another house is refused before it is recorded ------------
# The router is built with this house's key, so a foreign origin tag fails
# verification before freshness, lease or clock. A neighbour's House therefore
# cannot make this one adopt its place or move its clock, even though it uses
# the same frame format on the same tones.
subs::chirp_lease_clear($lease_path);
subs::chirp_house_clock_write({ skew_ms => 0 }, $clock_path);
my $foreign_key = 'another-house-key';
my $foreign_presence = subs::chirp_frame_new({
	key => $foreign_key, type => subs::chirp_type_id('presence'),
	origin => 0x7777, destination => 0, seq => 1, slot => 1234,
	payload => subs::chirp_presence_payload(1, 200),
});
my $foreign = subs::chirp_listen_bytes(subs::chirp_router_new({ me => 0x1111, key => $key }),
	subs::chirp_frame_encode($foreign_presence), {
		now_slot => 1234, now_ms => $now, path => $lease_path, clock_path => $clock_path,
	});
is($foreign->{'error'}, 'origin_mac', 'a foreign presence frame fails the origin tag');
ok(!defined $foreign->{'lease'}, 'a foreign presence frame reports no lease');
ok(!subs::chirp_lease_read($lease_path, $now), 'a foreign presence frame writes no lease file');
my $after = subs::chirp_neighbours($neighbour_path, $now);
ok(!scalar(grep { ($_->{'origin'} // 0) == 0x7777 } @{$after}),
	'a foreign frame adds no neighbour row');

my $foreign_time = subs::chirp_frame_new({
	key => $foreign_key, type => subs::chirp_type_id('time'),
	origin => 0x7778, destination => 0, seq => 2, slot => 5001, payload => '',
});
my $foreign_clock = subs::chirp_listen_bytes(subs::chirp_router_new({ me => 0x1111, key => $key }),
	subs::chirp_frame_encode($foreign_time), {
		now_slot => 5001, now_ms => $now, clock_path => $clock_path,
		transmit_wall_ms => 10_000_000, path => $lease_path,
	});
is($foreign_clock->{'error'}, 'origin_mac', 'a foreign time frame fails the origin tag');
is(subs::chirp_house_skew($clock_path), 0, 'a foreign time frame does not move the clock');

my $foreign_relay = subs::chirp_frame_new({
	key => $foreign_key, flags => subs::chirp_flag_mask('relay'),
	type => subs::chirp_type_id('state'), origin => 0x7779, destination => 0x9999,
	seq => 3, slot => 1240, payload => "\x01",
});
my $foreign_hop = subs::chirp_listen_bytes(subs::chirp_router_new({ me => 0x1111, key => $key }),
	subs::chirp_frame_encode($foreign_relay), {
		now_slot => 1240, now_ms => $now, path => $lease_path,
	});
is($foreign_hop->{'error'}, 'origin_mac', 'a foreign frame for another machine is not relayed');
ok(!defined $foreign_hop->{'frame'}, 'a foreign frame is never passed on');

# --- the busy-stream check -------------------------------------------------
my $ours = { properties => { 'application.name' => 'jawn-chirp', 'media.name' => 'jawn-chirp' } };
my $other = { properties => { 'application.name' => 'Firefox', 'media.name' => 'playback' } };
my $call = { properties => { 'application.name' => 'jawn-sco-bridge' } };
is(subs::chirp_audio_stream_busy([]), 0, 'no streams is not busy');
is(subs::chirp_audio_stream_busy([$ours]), 0, 'our own listener is not a busy stranger');
is(subs::chirp_audio_stream_busy([$ours, { properties => { 'media.name' => 'jawn-chirp-listen' } }]), 0,
	'both chirp jobs are ours');
is(subs::chirp_audio_stream_busy([$ours, $other]), 1, 'a track on the device makes a chirp yield');
is(subs::chirp_audio_stream_busy([$call]), 1, 'a call on the device makes a chirp yield');
is(subs::chirp_audio_stream_busy([{ properties => { 'application.process.binary' => 'parec' } }]), 1,
	'a recorder with no name still counts');

# --- the capture broker -----------------------------------------------------
# The device follows the engine's bound input, and the broker reads (or drains)
# from one open stream so the desktop's indicator does not blink per slot.
is(subs::chirp_audio_engine_device({ plan => { inputs => [
	{ id => 'mic',    node => 'alsa_input.usb-Mic' },
	{ id => 'guitar', node => 'alsa_input.usb-Guitar' },
] } }), 'alsa_input.usb-Mic', 'the engine microphone node is the capture device');
is(subs::chirp_audio_engine_device({ plan => { inputs => [
	{ id => 'guitar', node => 'alsa_input.usb-Guitar' },
] } }), 'alsa_input.usb-Guitar', 'with no named microphone the first bound input is used');
is(subs::chirp_audio_engine_device({ plan => { inputs => [
	{ id => 'mic', node => '@DEFAULT_SOURCE@' },
] } }), '', 'the default-source alias falls through to the system default');
is(subs::chirp_audio_engine_device({ ok => 0 }), '', 'an engine with no plan has no device');
is(subs::chirp_audio_device({ device => 'alsa_input.usb-Explicit' }), 'alsa_input.usb-Explicit',
	'an explicit device wins over the engine');
is(subs::chirp_audio_stream_busy([{ properties => { 'application.name' => 'jawn-voice' } }]), 0,
	'the wake listener is a house stream, not a busy stranger');
is(subs::chirp_audio_stream_busy([{ properties => { 'application.process.binary' => 'jawn-wake' } }]), 0,
	'the wake gate is ours too');
is(subs::chirp_audio_stream_busy([{ properties => { 'application.name' => 'jawn-audio-monitor' } }]), 0,
	'the audio engine capture is a house stream the chirp may share');

pipe(my $broker_read, my $broker_write) or die "pipe: $!";
my $broker = { pid => 0, fh => $broker_read, rate => 8000 };
print {$broker_write} ("\0\0" x 800);    # 100 ms at 8 kHz mono s16le
close $broker_write;
is(length(subs::chirp_audio_broker_read($broker, 100, 1, 2)), 1600,
	'the broker reads a slot of PCM from one open stream');
is(subs::chirp_audio_broker_read({ %{$broker}, fh => undef }, 100, 1, 0.2), undef,
	'a broker with no stream reads nothing');
pipe(my $exact_read, my $exact_write) or die "pipe: $!";
print {$exact_write} ("\0\0" x 1000);    # 2000 bytes, 250 ms at 8 kHz
close $exact_write;
my $exact_broker = { pid => 0, fh => $exact_read, rate => 8000 };
is(length(subs::chirp_audio_broker_read($exact_broker, 100, 1, 2)), 1600,
	'the broker reads exactly the requested window, never a byte past it');
is(length(subs::chirp_audio_broker_read($exact_broker, 100, 1, 2)), 400,
	'and leaves the next slot bytes in the pipe');

pipe(my $drain_read, my $drain_write) or die "pipe: $!";
my $drain = { pid => 0, fh => $drain_read, rate => 8000 };
print {$drain_write} ("\0\0" x 800);
close $drain_write;
is(subs::chirp_audio_broker_read($drain, 100, 0, 2), '', 'a drain reads and discards between slots');

pipe(my $dead_read, my $dead_write) or die "pipe: $!";
close $dead_write;
is(subs::chirp_audio_broker_read({ pid => 0, fh => $dead_read, rate => 8000 }, 100, 1, 0.2), undef,
	'a closed stream reads as a dead broker so the caller reopens');

# A slot wait draining a dead broker must stop at the dead read, not spin on
# pipe EOF until the boundary: a recorder that dies on open (no microphone
# device) otherwise burns a core for as long as listening is on.
pipe(my $wait_dead_read, my $wait_dead_write) or die "pipe: $!";
close $wait_dead_write;
my $wait_dead = { pid => 0, fh => $wait_dead_read, rate => 8000 };
my $wait_dead_started = time();
is(subs::chirp_wait_slot(250, $wait_dead), 0,
	'a slot wait on a dead recorder returns dead instead of spinning to the boundary');
cmp_ok(time() - $wait_dead_started, '<=', 1, 'and does not burn the slot doing it');
close $wait_dead_read;

pipe(my $wait_live_read, my $wait_live_write) or die "pipe: $!";
print {$wait_live_write} ("\0\0" x 16000);    # 2 s of PCM at 8 kHz; the pipe stays open
my $wait_live = { pid => 0, fh => $wait_live_read, rate => 8000 };
is(subs::chirp_wait_slot(250, $wait_live), 1,
	'a slot wait on a live stream drains to the boundary and returns waited');
close $wait_live_write;
close $wait_live_read;
SKIP: {
	skip 'pipe capacity is a Linux fcntl', 1 unless $^O eq 'linux';
	my $fake = "$dir/fake-recorder";
	open(my $rf, '>', $fake) or die "cannot write $fake: $!";
	print {$rf} "#!$^X\nsleep 5;\n";
	close $rf;
	chmod 0755, $fake;
	my $opened = subs::chirp_audio_broker_open({ record => $fake, rate => 48000, device => 'test' });
	my $cap = $opened ? (fcntl($opened->{'fh'}, 1032, 0) || 0) : 0;
	cmp_ok($cap, '>=', 1048576,
		'the broker widens its pipe so the recorder does not block while a frame is decoded');
	subs::chirp_audio_broker_close($opened);
}

# --- the argv shapes -------------------------------------------------------
my @capture = subs::chirp_audio_argv('capture', '/usr/bin/parec');
is($capture[0], '/usr/bin/parec', 'the resolved recorder leads the capture argv');
ok(grep { $_ eq '--rate=48000' } @capture, 'the capture is 48 kHz');
ok(grep { $_ eq '--channels=1' } @capture, 'the capture is mono');
ok(grep { $_ eq '--client-name=jawn-chirp' } @capture, 'the capture names its stream');
ok(grep { $_ eq '--raw' } @capture, 'the capture is raw PCM');
my @bench_argv = subs::chirp_audio_argv('capture', '/usr/bin/parec', 8000);
ok(grep { $_ eq '--rate=8000' } @bench_argv, 'the bench profile captures at its own 8 kHz');
my @mirror = subs::chirp_audio_argv('capture', '/usr/bin/parec', 48000, 'sink.monitor');
ok(grep { $_ eq '--device=sink.monitor' } @mirror, 'a chosen device reaches the argv');
my @playback = subs::chirp_audio_argv('playback', '/usr/bin/pacat');
is($playback[0], '/usr/bin/pacat', 'the resolved player leads the playback argv');
ok(grep { $_ eq '--playback' } @playback, 'the playback argv plays');
ok(grep { $_ eq '--rate=48000' } @playback, 'the playback is 48 kHz');
my $nokey = subs::chirp_presence_send({ key => '', rating => 1 });
is($nokey->{'error'}, 'key', 'a send without a house key never opens the speaker');
my $tools = subs::chirp_audio_tools();
is(ref $tools, 'HASH', 'the tool probe answers a hash even with no sound server');
ok(!defined $tools->{'record'} || -x $tools->{'record'}, 'a recorder answer is an executable path');

# --- the jobs are wired ----------------------------------------------------
my $jobs = read_file("$root/perl/jobs.pl");
like($jobs, qr/sub job_chirp_listener/, 'the listener job exists');
like($jobs, qr/sub job_chirp_beacon/, 'the beacon job exists');
like($jobs, qr/'chirp listener' => \\&job_chirp_listener/, 'the listener job is named');
like($jobs, qr/'chirp beacon' => \\&job_chirp_beacon/, 'the beacon job is named');
my $president = read_file("$root/perl/President.pl");
like($president, qr/jobs::job_chirp_listener/, 'President starts the listener');
like($president, qr/jobs::job_chirp_beacon/, 'President starts the beacon');


# --- the phone's native audio edge ------------------------------------------
# Android has no PulseAudio; the host hands JawnChirpService a WAV and a status
# path through its exported receiver, and reads the JSON status back.
{
	my $am = "$dir/fake-am";
	open(my $am_fh, '>', $am) or die "cannot write $am: $!";
	print {$am_fh} "#!$^X\n";
	print {$am_fh} <<'AM';
use strict;
use warnings;
my %v;
my $i = 0;
while ($i < @ARGV) {
	my $a = $ARGV[$i];
	if ($a eq '--es' || $a eq '--ed') {
		$v{$ARGV[$i + 1]} = $ARGV[$i + 2];
		$i += 3;
	}
	else { $i++; }
}
my $op = $v{'op'} // '';
my $pcm = 'rawpcm!!';
my $wav = $v{'out'} // '';
if ($op eq 'capture' && length $wav) {
	open(my $w, '>:raw', $wav) or die $!;
	my $rate = 8000;
	my $frame = 2;
	my $n = length $pcm;
	my $hdr = 'RIFF' . pack('V', 36 + $n) . 'WAVE' . 'fmt ' . pack('V', 16)
		. pack('v v V V v v', 1, 1, $rate, $rate * $frame, $frame, 16)
		. 'data' . pack('V', $n);
	print {$w} $hdr . $pcm;
	close $w;
}
my $status = $v{'status'} // '';
if (length $status) {
	open(my $s, '>:raw', $status) or die $!;
	print {$s} '{"ok":1,"op":"' . $op . '"}';
	close $s;
}
if ($ENV{'JAWNOS_CHIRP_AM_LOG'}) {
	open(my $log, '>>', $ENV{'JAWNOS_CHIRP_AM_LOG'}) or die $!;
	print {$log} join(' ', @ARGV), "\n";
	close $log;
}
AM
	close $am_fh;
	chmod 0755, $am;
	local $ENV{'JAWNOS_CHIRP_ANDROID'} = '1';
	local $ENV{'JAWNOS_CHIRP_AM'} = $am;
	local $ENV{'JAWNOS_CHIRP_DIR'} = "$dir/android";
	local $ENV{'JAWNOS_CHIRP_AM_LOG'} = "$dir/am.log";
	my $phone_tools = subs::chirp_audio_tools();
	is($phone_tools->{'record'}, 'android', 'Android uses the app for capture');
	is($phone_tools->{'play'}, 'android', 'and for playback');
	is(subs::chirp_capture_lead_ms(), 800,
		'the Android capture lead covers the settling warmup and the broadcast launch');
	is(subs::chirp_send_lead_ms(), 410,
		'the Android beacon wakes early enough for the broadcast launch');
	my $captured = subs::chirp_audio_capture(40, { rate => 8000 });
	is($captured, 'rawpcm!!', 'the host reads the PCM out of the WAV the app wrote');
	ok(subs::chirp_audio_play($captured, { rate => 8000 }), 'the host hands the app a WAV to play');
	my $hdr = subs::_chirp_android_wav_header(8000, 1, length $captured);
	is(length $hdr, 44, 'the host writes a 44-byte PCM WAV header');
	my $round = subs::_chirp_android_wav_parse("$dir/android.wav");
	ok(!defined $round, 'a missing WAV parses as nothing');
	like(scalar read_file("$dir/am.log"), qr/--user 0/, 'the Android broadcast targets user 0');

	# A loaded phone's binder call can fail once and succeed on a retry.
	my $flaky = "$dir/flaky-am";
	open(my $fl, '>', $flaky) or die "cannot write $flaky: $!";
	print {$fl} "#!$^X\n";
	print {$fl} <<'FLAKY';
use strict;
use warnings;
my $cf = $ENV{'FLAKY_COUNT'} or exit 9;
my $n = 0;
if (-f $cf) { open(my $f, '<', $cf); $n = <$f> // 0; close $f; $n += 0; }
++$n;
open(my $o, '>', $cf); print {$o} $n; close $o;
if ($n == 1) {
	print STDERR "cmd: Failure calling service activity: Failed transaction (2147483646)\n";
	exit 2;
}
exit 0;
FLAKY
	close $fl;
	chmod 0755, $flaky;
	local $ENV{'JAWNOS_CHIRP_AM'} = $flaky;
	local $ENV{'JAWNOS_CHIRP_DIR'} = "$dir/flaky";
	local $ENV{'FLAKY_COUNT'} = "$dir/flaky.count";
	ok(subs::_chirp_android_broadcast('capture', []),
		'a transient am broadcast failure is retried');
	is(scalar read_file("$dir/flaky.count"), 2, 'and the retry reaches am');
}

# --- a browser UI stream does not silence the speaker -----------------------
{
	local *JawnOS::Platform::Audio::stream_inputs = sub {
		[ { properties => { 'application.name' => 'Chromium' } } ]
	};
	is(subs::chirp_audio_busy('output'), 0, 'a Chromium UI playback stream does not block the chirp');
	local *JawnOS::Platform::Audio::stream_inputs = sub {
		[ { properties => { 'application.name' => 'Spotify' } } ]
	};
	is(subs::chirp_audio_busy('output'), 1, 'a track still makes the speaker yield');
}

# --- the deck renders the frame over its USB console ------------------------
is(subs::chirp_deck_mac_matches('usb-Espressif_USB_JTAG_serial_debug_unit_98:A3:16:CD:EC:8C-if00', '98A316CDEC8D'), 1,
	'the USB serial label matches the deck radio by 40-bit prefix');
is(subs::chirp_deck_mac_matches('usb-Espressif_other_00:11:22:33:44:55-if00', '98A316CDEC8D'), 0,
	'another board does not match the deck');
{
	package FakeDeviceQuery;
	sub hashes {
		return bless([ { chip_ids => '[{"id":"13495436","purpose":"teletype","name":"T-Deck","bluetooth":"98A316CDEC8D"}]' } ], 'FakeRows');
	}
	package main;
	local *subs::db_select = sub { return bless({}, 'FakeDeviceQuery'); };
	my $decks = subs::chirp_deck_devices();
	is(scalar @{$decks}, 1, 'a blessed row collection still yields the deck');
	is($decks->[0]{'chip_id'}, '13495436', 'with its chip id');
}
{
	my $port = "$dir/deck.tty";
	open(my $pf, '>', $port) or die $!;
	close $pf;
	my $fakebin = "$dir/fakebin";
	mkdir($fakebin) or die $!;
	open(my $st, '>', "$fakebin/stty") or die $!;
	print {$st} "#!/bin/sh\nexit 0\n";
	close $st;
	chmod 0755, "$fakebin/stty";
	local $ENV{'PATH'} = "$fakebin:$ENV{'PATH'}";
	local $ENV{'JAWNOS_CHIRP_SENT'} = "$dir/sent.json";
	my $res = subs::chirp_deck_send({
		deck => { port => $port, chip_id => '13495436', name => 'T-Deck' },
		slot => 555, origin => 47883, key => $key, rating => 1,
	});
	ok($res->{'ok'}, 'the deck frame is written to the console');
	my $line = scalar read_file($port);
	like($line, qr/^JAWNSYMS 12 8 [0-3]+\n$/, 'the console line is a symbol frame');
	my ($hex) = $line =~ /^JAWNSYMS 12 8 ([0-3]+)\n$/;
	is(length($hex // ''), 96, 'the deck frame carries preamble, length and frame as 96 symbols');
	my $sent = subs::chirp_sent_read();
	is(scalar @{$sent}, 1, 'the deck send is recorded for the map');
	is($sent->[0]{'device'}, 'deck:13495436', 'with the deck device id');
	is($sent->[0]{'place'}, 'private', 'and the place it sent');
}
{
	package FakeRemoteMachines;
	sub hashes { return $_[0]->{'rows'}; }
	package main;
	local $ENV{'JAWNOS_CHIRP_NEIGHBOURS'} = "$dir/beacon-neighbours.json";
	open(my $nf, '>', "$dir/beacon-neighbours.json") or die $!;
	print {$nf} '{"47883":{"origin":47883,"until":9999999999999}}';
	close $nf;
	local *subs::signatorial_designer = sub { 'de3f1c63ba2b3cfe3910ad2742c5a556' };
	local *subs::db_select = sub {
		return bless({ rows => [
			{ signatorial => 'e397332d658f988006abc0dbc57e6f9b' },
		] }, 'FakeRemoteMachines');
	};
	my $senders = subs::chirp_beacon_senders($key, 1, {
		deck => { port => '/dev/null', chip_id => '13495436', name => 'Deck' },
	});
	my ($deck_sender) = grep { ($_->{'kind'} // '') eq 'deck' } @{$senders};
	ok($deck_sender, 'the deck has its own sender');
	is($deck_sender->{'phase'}, $deck_sender->{'origin'} % subs::chirp_send_period(),
		'the deck phase follows its origin and stays out of the host slot');
	isnt($deck_sender->{'phase'}, 1, 'the deck stays out of the host slot');
	is($deck_sender->{'origin'}, 47883,
		'a deck heard on its own earlier origin does not move itself every minute');
}

# --- the first listen pass covers every send phase --------------------------
my $chirp_audio_src = scalar read_file("$root/lib/JawnOS/Domain/ChirpAudio.pm");
like($chirp_audio_src,
	qr/\(\$slot % \$CHIRP_FIRST_LOOK_SLOTS\) < \$CHIRP_SEND_PERIOD/,
	'the pre-peer listen pass covers all four phases, not only slot 0');
like($chirp_audio_src, qr/\$start_wall \+ 0\.15/,
	'the beacon waits past its slot boundary before the next send');
like($chirp_audio_src, qr/\$CHIRP_DECK_SEND_LEAD_MS/,
	'the deck wakes with its own serial startup lead');
like($chirp_audio_src, qr/\$settling = \(time\(\) - \$started_at\) < \$CHIRP_SETTLE_SECONDS/,
	'a new listener keeps looking at every phase while it settles');
like($chirp_audio_src, qr/\$CHIRP_LISTEN_WINDOW_MS = 2400/,
	'the desktop listener reads a wider window so timing jitter still fits the frame');
like($chirp_audio_src, qr/\$slot_wanted->\(\$slot, \\\@phases, \$settling\)/,
	'a settling listener keeps every phase open');
like($chirp_audio_src, qr/chirp_audio_broker_read\(\$broker, \$slice, 0, \$left\)/,
	'the broker drains in real time instead of falling behind the slot clock');
like($chirp_audio_src, qr/return 0 unless defined \$drained/,
	'a slot wait on a dead recorder stops instead of spinning on pipe EOF');
like($chirp_audio_src, qr/my \$broker_backoff = sub/,
	'the listener backs off between tries on a recorder that keeps dying');
like($chirp_audio_src, qr/read_ms => \$read_ms, scan_ms => \$scan_ms/,
	'the listener reads the whole frame window, not only the scan window');
like($chirp_audio_src, qr/open\(STDIN, '<', File::Spec->devnull\(\)\)/,
	'the Android broadcast detaches stdin so a background PTY does not break am');

# --- a private place is what the presence payload leads with ----------------
my $private_payload = subs::chirp_send_payload(1, { roles => subs::chirp_role_mask('phone') });
is(subs::chirp_presence_rating($private_payload), 1, 'a private place leads its presence payload');
is(subs::chirp_place_type(1), 'private', 'rating 1 names the private place');
is(subs::chirp_place_type(2), 'public', 'rating 2 names the public place');
is(subs::chirp_place_type(3), 'dangerous', 'rating 3 names the dangerous place');
is(subs::chirp_place_type(0), '', 'no rating names no place');


# --- Network -> P2P carries the mesh switches --------------------------------
my $net_tpl = read_file("$root/templates/apps/network.html.ep");
like($net_tpl, qr/app="__president" setting="chirp_mesh" device="<%= \$chirp_dev %>"/,
	'Network -> P2P carries the chirp mesh switch on the __president row');
like($net_tpl, qr/app="__president" setting="chirp_send" device="<%= \$chirp_dev %>"/,
	'and the beacon switch');
like($net_tpl, qr/id="chirp_mesh_card"/, 'under the P2P map as its own card');
like($net_tpl, qr/my \$chirp_dev = &subs::device_setter\(\)/, 'bound to this machine\'s device');
my $dev_tpl = read_file("$root/templates/configure/device_lister/body.html.ep");
unlike($dev_tpl, qr/setting="chirp_mesh"/, 'the chirp switch is no longer in Configure Dev');
my $conf_help = read_file("$root/perl/help/topics_configure.pl");
like($conf_help, qr/Ultrasonic chirp mesh, in the Network app.*?P2P tab under the map/,
	'the Configure topic places the switch in the Network P2P tab');
like($conf_help, qr/Turn the mesh off on a device to hold no microphone or speaker/, 'and says what turning it off holds');

done_testing();
