# tests-for: jt/jt_14_voice_notes_clips.ino jt/jt_05_loop.ino jt/jt_01_globals_ble_house.ino jt/jt_15_voice_activation.ino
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
done_testing();
