# tests-for: jw/jw_20_chirp.ino jw/jw_13_serial_lowpower.ino jw/jw_01_globals.ino
# covers:    The watch's send half of the chirp link. The house packs the frame
#            and sends one hex digit per symbol over the console; the watch
#            renders the 18.5-20 kHz tones on its 48 kHz codec, so a frame is
#            about ninety characters instead of a PCM upload. The watch cannot
#            hear the band, so there is no receive side here.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jw01 = read_file("$root/jw/jw_01_globals.ino");
my $jw13 = read_file("$root/jw/jw_13_serial_lowpower.ino");
my $jw20 = read_file("$root/jw/jw_20_chirp.ino");

like($jw01, qr/static void chirp_symbols\(uint32_t tone_ms, uint32_t gap_ms, const String &hex\);/,
	'the symbol renderer is declared before the console parser');
like($jw13, qr/line\.startsWith\("syms "\)/, 'the console accepts a symbol line (the parser lowercases every line)');
like($jw20, qr/static void chirp_symbols\(uint32_t tone_ms, uint32_t gap_ms, const String &hex\)/,
	'the renderer lives with the chirp helpers');
like($jw20, qr/18500\.0f, 19000\.0f, 19500\.0f, 20000\.0f/, 'it plays the ultrasonic tone table');
like($jw20, qr/codec->open\(16, 1, 48000\)/, 'it opens the codec at 48 kHz');
like($jw20, qr/hex\[k\] - '0'/, 'each digit indexes a tone');
like($jw20, qr/voice_speaker_take\(500\)/, 'it takes the speaker from the voice ack');
like($jw20, qr/delay\(40\);\s*\n\s*codec->close\(\)/, 'it drains the codec queue before closing');
like($jw13, qr/line\.startsWith\("volset "\)/, 'a bench command sets the local codec volume');
like($jw20, qr/while \(sent < olen\)/, 'a dump sends the whole base64 line, not one TX ring');
my ($cap) = $jw13 =~ /line\.length\(\) < (\d+)/;
ok($cap && $cap >= 96, 'the console line buffer holds a whole symbol line');

done_testing();
