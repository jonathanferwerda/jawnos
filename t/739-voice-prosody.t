# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Feel.pm
# covers:    The clip analyzer reads a PCM or IMA ADPCM WAV into energy, peak,
#            zero-crossing rate and seconds, so a voice feeling can carry the
#            acoustic half; a malformed clip has no prosody.

use strict;
use warnings;
no warnings 'once';
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

require "$FindBin::Bin/../lib/JawnOS/Domain/Ai.pm";

sub wav {
	my ($fmt, $ch, $rate, $bits, $align, $data) = @_;
	my $fmt_chunk = pack('vvVVvv', $fmt, $ch, $rate, $rate * $ch, $align, $bits);
	my $body = 'WAVE' . 'fmt ' . pack('V', length $fmt_chunk) . $fmt_chunk
		. 'data' . pack('V', length $data) . $data;
	return 'RIFF' . pack('V', length $body) . $body;
}

# PCM 16-bit silence.
my $sil = wav(1, 1, 8000, 16, 2, "\0\0" x 800);
my $p = &subs::voice_prosody($sil);
ok($p->{'ok'}, 'a 16-bit PCM clip reads');
is($p->{'samples'}, 800, 'the sample count is the data length / 2');
is($p->{'rms'}, 0, 'silence has no energy');
is($p->{'seconds'}, 0.1, '800 samples at 8 kHz is a tenth of a second');

# PCM 16-bit full-scale alternating signal.
my $sq = wav(1, 1, 8000, 16, 2, pack('s<*', map { $_ % 2 ? 16000 : -16000 } 1 .. 800));
$p = &subs::voice_prosody($sq);
ok($p->{'ok'}, 'the alternating PCM clip reads');
cmp_ok($p->{'rms'}, '>', 0.4, 'a loud clip has high RMS');
cmp_ok($p->{'peak'}, '>', 0.4, 'and a high peak');
cmp_ok($p->{'zcr'}, '>', 0.9, 'and crosses zero almost every sample');

# PCM 8-bit unsigned.
my $p8 = wav(1, 1, 8000, 8, 1, pack('C*', map { $_ % 2 ? 255 : 0 } 1 .. 400));
$p = &subs::voice_prosody($p8);
ok($p->{'ok'}, 'an 8-bit PCM clip reads');
cmp_ok($p->{'rms'}, '>', 0.9, 'unsigned full scale is loud');
is($p->{'samples'}, 400, 'the 8-bit sample count is the data length');

# IMA ADPCM: header predictor 0, step 0, then nibbles of 7 (a step up each time).
my $adpcm = wav(0x11, 1, 8000, 4, 64, "\0\0\0\0" . ("\x77" x 60));
$p = &subs::voice_prosody($adpcm);
ok($p->{'ok'}, 'an IMA ADPCM clip reads');
cmp_ok($p->{'samples'}, '>', 1, 'the block yields samples');
cmp_ok($p->{'rms'}, '>', 0, 'nibbles that step up produce energy');
is($p->{'format'}, 0x11, 'the format is reported');

# An all-zero ADPCM block is silence.
my $adpcm_sil = wav(0x11, 1, 8000, 4, 64, "\0\0\0\0" . ("\x00" x 60));
$p = &subs::voice_prosody($adpcm_sil);
ok($p->{'ok'}, 'an all-zero ADPCM block reads');
is($p->{'rms'}, 0, 'and has no energy');

# Malformed input.
$p = &subs::voice_prosody('not a wav at all');
ok(!$p->{'ok'}, 'a non-WAV clip has no prosody');

done_testing();
