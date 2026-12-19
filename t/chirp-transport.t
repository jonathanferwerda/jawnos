# tests-for: lib/JawnOS/Domain/ChirpTransport.pm
# covers:    The 48 kHz ultrasonic transport: frame bytes become four-tone
#            symbols after a preamble and a one-byte length, and a captured PCM
#            buffer decodes back to the same frame. The bench profile keeps the
#            test fast; the ultrasonic profile is exercised at 48 kHz as well.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
require JawnOS::Domain::Chirp;
require JawnOS::Domain::ChirpTransport;

my $bench = subs::chirp_transport_profile('bench');
is(ref $bench, 'HASH', 'the bench profile exists');
is($bench->{'rate'}, 8000, 'the bench profile is 8 kHz');
ok(!defined subs::chirp_transport_profile('nope'), 'an unknown profile is refused');

my $key = 'transport-key';
my $frame = subs::chirp_frame_new({
	key => $key, type => subs::chirp_type_id('presence'),
	origin => 0x2222, destination => 0, seq => 9, slot => 100,
	payload => "\x01\x50",
});
my $bytes = subs::chirp_frame_encode($frame);
ok(defined $bytes, 'the frame encodes');

my @symbols = subs::chirp_transport_symbols($bytes, $bench);
is(scalar @symbols, 4 + 4 * (1 + length($bytes)), 'the preamble, length and four symbols per byte');
is_deeply([ @symbols[0..3] ], [ 0, 3, 0, 1 ], 'the preamble is in front');

my $pcm = subs::chirp_transport_pcm($bytes, $bench);
my $stride = int(8000 * 25 / 1000);
is(length($pcm), scalar(@symbols) * $stride * 2, 'the PCM is one symbol window per symbol');

my $decoded = subs::chirp_transport_decode($pcm, $bench);
ok($decoded->{'ok'}, 'the bench PCM decodes');
is($decoded->{'bytes'}, $bytes, 'the frame bytes survive the tone link');
is($decoded->{'length'}, length($bytes), 'the transport length is the frame length');

my $back = subs::chirp_frame_decode($decoded->{'bytes'});
ok($back->{'ok'}, 'the decoded bytes are a frame');
ok(subs::chirp_frame_verify($key, $back->{'frame'}), 'the decoded frame verifies');
is($back->{'frame'}->{'payload'}, "\x01\x50", 'the payload survives the link');

my $router = subs::chirp_router_new({ me => 0x1111, key => $key });
my $routed = subs::chirp_router_receive($router, $decoded->{'bytes'}, 100);
is($routed->{'action'}, 'deliver', 'the decoded frame routes');

my $padded = ("\0\0" x 100) . $pcm;
my $offset = subs::chirp_transport_decode($padded, $bench, { start => 100 });
ok($offset->{'ok'}, 'a capture with leading silence decodes from its start');
is($offset->{'bytes'}, $bytes, 'the offset decode is the same frame');

my $silence = subs::chirp_transport_decode("\0\0" x 5000, $bench);
ok(!$silence->{'ok'}, 'silence has no frame');
is($silence->{'error'}, 'preamble', 'silence fails at the preamble');

# --- the scan picks the centred window, not the first preamble match -------
my $shift = int(8000 * 0.003);    # 3 ms, inside the preamble's +/- search
my $shifted = ("\0\0" x $shift) . $pcm;
my $scanned = subs::chirp_transport_scan($shifted, $bench, { to_ms => 30, step_ms => 1 });
ok($scanned->{'ok'}, 'the scan finds a burst that starts a few milliseconds late');
is($scanned->{'bytes'}, $bytes, 'the scan returns the frame');
cmp_ok(abs($scanned->{'offset_ms'} - 3), '<=', 2, 'the scan lands within two milliseconds of the burst');
cmp_ok($scanned->{'quality'}, '>', 1, 'a decoded frame carries the quality of its best symbol');
cmp_ok($scanned->{'level_peak'}, '>', 0, 'a decoded frame carries the received peak level');
my $nothing = subs::chirp_transport_scan("\0\0" x 40000, $bench, { to_ms => 100 });
ok(!$nothing->{'ok'}, 'the scan reports nothing in silence');

my $truncated = subs::chirp_transport_decode(substr($pcm, 0, 1000), $bench);
ok(!$truncated->{'ok'}, 'a truncated capture does not decode');

# --- the real 48 kHz profile ------------------------------------------------
my $ultra = subs::chirp_transport_profile('ultrasonic');
is($ultra->{'rate'}, 48000, 'the ultrasonic profile is 48 kHz');
is_deeply($ultra->{'tones'}, [ 18500, 19000, 19500, 20000 ], 'the ultrasonic tones are 18.5-20 kHz');
my $upcm = subs::chirp_transport_pcm($bytes, $ultra);
my $udecoded = subs::chirp_transport_decode($upcm, $ultra);
ok($udecoded->{'ok'}, 'the 48 kHz PCM decodes');
is($udecoded->{'bytes'}, $bytes, 'the 48 kHz link returns the same frame');
my $uframe = subs::chirp_frame_decode($udecoded->{'bytes'});
ok(subs::chirp_frame_verify($key, $uframe->{'frame'}), 'the 48 kHz frame verifies');

# --- the tone detector itself ---------------------------------------------
my @tone = map { int(9000 * sin(2 * 3.14159265358979 * 1000 * $_ / 8000)) } 0 .. 159;
my $power_1k = subs::chirp_transport_tone_power(\@tone, 8000, 1000);
my $power_2k = subs::chirp_transport_tone_power(\@tone, 8000, 2000);
cmp_ok($power_1k, '>', $power_2k, 'the detector finds the tone it was given');

done_testing();
