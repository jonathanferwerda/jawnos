# tests-for: jt/jt_14_voice_notes_clips.ino jt/jt_05_loop.ino jt/jt_01_globals_ble_house.ino jt/jt_15_voice_activation.ino jt/jt_16_voice_capture.ino
# covers:    the deck's usb chirp link: a house-generated WAV is uploaded as
#            base64 (JAWNLOAD) and played (JAWNPLAY) beside JAWNREC48/JAWNDUMP,
#            so the deck can send a frame it did not record.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt01 = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jt05 = read_file("$root/jt/jt_05_loop.ino");
my $jt14 = read_file("$root/jt/jt_14_voice_notes_clips.ino");
my $jt15 = read_file("$root/jt/jt_15_voice_activation.ino");
my $jt16 = read_file("$root/jt/jt_16_voice_capture.ino");

like($jt01, qr/static void chirpLoadStart\(String path\);/, 'the loader is declared before the loop');
like($jt01, qr/static void chirpPlay\(String path\);/, 'the player is declared before the loop');
like($jt14, qr/#include <mbedtls\/base64\.h>/, 'the deck decodes base64 with the framework');
like($jt14, qr/mbedtls_base64_decode/, 'the upload is decoded');
like($jt14, qr/store->open\(path\.c_str\(\), FILE_WRITE\)/, 'the upload opens the target for writing');
like($jt14, qr/JAWNLOAD BEGIN/, 'the upload announces itself');
like($jt14, qr/JAWNLOAD END/, 'the upload has an end marker');
like($jt14, qr/JAWNLOAD OK/, 'the upload reports success');
like($jt01, qr/static void chirp_play_pcm\(const char \*path, uint32_t rate\);/, 'the PCM player is declared');
like($jt15, qr/static void chirp_play_pcm\(const char \*path, uint32_t rate\)/, 'the PCM player lives with the voice I2S');
like($jt15, qr/say_i2s_open\(rate\)/, 'the player opens the voice I2S at the requested rate');
like($jt15, qr/i2s_channel_write\(say_i2s/, 'the player writes the PCM to the voice I2S');
like($jt14, qr/chirp_play_pcm\(path\.c_str\(\), 48000\)/, 'JAWNPLAY uses the 48 kHz voice path');
like($jt05, qr/hostLine\.startsWith\("JAWNLOAD "\)/, 'the console starts an upload');
like($jt05, qr/hostLine\.startsWith\("JAWNPLAY "\)/, 'the console plays an uploaded file');
like($jt05, qr/chirpLoadActive\(\)/, 'later lines belong to the upload');
like($jt05, qr/gps_enabled && !chirpLoadActive\(\)/, 'an upload is not mirrored to the GPS, whose full UART would stall the loop');
like($jt01, qr/static void chirpSymbols\(uint32_t tone_ms, uint32_t gap_ms, const String &hex\);/, 'the symbol renderer is declared before the loop');
like($jt05, qr/hostLine\.startsWith\("JAWNSYMS "\)/, 'the console renders a frame from symbol digits');
like($jt15, qr/static void chirpSymbols\(uint32_t tone_ms, uint32_t gap_ms, const String &hex\)/, 'the renderer lives with the voice I2S');
like($jt15, qr/18500\.0f, 19000\.0f, 19500\.0f, 20000\.0f/, 'the renderer plays the ultrasonic tone table');
like($jt15, qr/hex\[k\] - '0'/, 'each digit indexes a tone');
like($jt15, qr/had_audio\) \{ deck_audio_release/, 'the renderer takes the speaker from the music player');
my ($cap) = $jt05 =~ /hostLine\.length\(\) < (\d+)/;
ok($cap && $cap >= 512, 'the console line buffer holds a whole 512-character upload chunk');
my ($say_open) = $jt15 =~ /(static bool say_i2s_open\(uint32_t rate\).*?\n\})/s;
ok($say_open, 'the speaker opener was found');
my ($desc) = ($say_open // '') =~ /dma_desc_num = (\d+)/;
my ($frame) = ($say_open // '') =~ /dma_frame_num = (\d+)/;
cmp_ok(($desc // 0) * ($frame // 0) / 48, '>=', 80,
	'the speaker queue holds at least 80 ms of a burst, so a UI stall cannot skip a symbol');
my ($record) = $jt16 =~ /(static void serialRecordStart\(.*?\n\})/s;
ok($record, 'the timed recorder was found');
my $stop = index($record // '', 'voiceListening = false;');
my $rate_guard = index($record // '', 'if (rate != mic_capture_rate)');
ok($stop >= 0 && ($rate_guard < 0 || $stop < $rate_guard),
	'a timed record stops the voice listener even when the rate is unchanged');
done_testing();
