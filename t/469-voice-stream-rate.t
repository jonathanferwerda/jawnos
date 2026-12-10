# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Ble2.pm jw/jw_01_globals.ino jw/jw_05_loop2.ino jw/jw_07_house_audio.ino jw/jw_08_voice.ino jw/jw_09_voice_ship.ino jw/jw_10_playback.ino
# covers:    A streamed watch clip carries its capture rate: adpcm_wav_wrap writes
#           it into the WAV header (and still defaults to 8 kHz for an older watch),
#           and Ble2 forwards the voice_stream message's rate to that wrapper. The
#           IMA ADPCM block layout stays 1024 bytes / 2041 samples at either rate.
#           The BLE stream's parts must run seq 0, 1, 2, ...: a gap or a repeat
#           (a framed part the bridge dropped) discards the stream unwrapped, so
#           a holed clip is never ingested or claimed ahead of the whole file.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use MIME::Base64 qw(encode_base64);
use Mojo::JSON qw(encode_json);
use File::Slurp qw(read_file);

use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Ai.pm');
require JawnOS::Domain::Ble2;

# adpcm_wav_wrap writes a 60-byte RIFF/fmt/fact/data header. These read the same
# fields the server's wrapper and the watch's file path name.
sub header_u32 { return unpack('V', substr($_[0], $_[1], 4)); }
sub header_u16 { return unpack('v', substr($_[0], $_[1], 2)); }

# Two IMA ADPCM blocks. The wrapper only reads the length, so the bytes are filler.
my $audio = 'Z' x 2048;

# ------------------------------------------------------------ the default rate
{
	my $wav = subs::adpcm_wav_wrap($audio);
	is(length($wav), 60 + length($audio), 'a 60-byte header rides in front of the blocks');
	is(substr($wav, 0, 4), 'RIFF', 'and starts as a RIFF file');
	is(header_u32($wav, 24), 8000, 'an absent rate is 8 kHz, for an older watch');
	is(header_u32($wav, 28), int(8000 * 1024 / 2041), 'the byte rate follows 8 kHz');
	is(header_u16($wav, 32), 1024, 'the block align is 1024 bytes');
	is(header_u16($wav, 38), 2041, 'and a block carries 2041 samples');
	is(header_u32($wav, 48), 2 * 2041, 'fact counts both blocks at 2041 samples');
	is(header_u32($wav, 56), length($audio), 'the data size is the encoded length');
	is(substr($wav, 60), $audio, 'the encoded bytes are untouched');
}

# An explicit 8 kHz is what every watch sent before the rate field existed.
is(subs::adpcm_wav_wrap($audio, 8000), subs::adpcm_wav_wrap($audio),
	'explicit 8 kHz is byte-identical to the default');

# ------------------------------------------------------------ 16 kHz
{
	my $wav = subs::adpcm_wav_wrap($audio, 16000);
	is(header_u32($wav, 24), 16000, '16 kHz is written into the fmt header');
	is(header_u32($wav, 28), int(16000 * 1024 / 2041), 'and the byte rate follows 16 kHz');
	is(header_u16($wav, 32), 1024, 'a 16 kHz block is still 1024 bytes');
	is(header_u16($wav, 38), 2041, 'and still 2041 samples: the layout is rate-independent');
	is(header_u32($wav, 48), 2 * 2041, 'so the fact sample count does not move either');
	is(length($wav), 60 + length($audio), 'the header is the same length');
	is(substr($wav, 60), $audio, 'and the encoded bytes ride through untouched');
}

# ------------------------------------------------------------ Ble2 forwards it
# The watch streams in parts; only the part marked last is reassembled and
# wrapped. Feed each clip two parts and check what the wrapper was handed.
{
	local $gb::voice_rx = {};
	my @rates;
	{
		no warnings 'redefine';
		local *subs::ble_link_key = sub { return '' };
		local *subs::ble_device_record = sub { };
		local *subs::voice_clip_fresh = sub { return 1 };
		local *subs::adpcm_wav_wrap = sub {
			my ($bytes, $rate) = @_;
			push @rates, $rate;
			return 'WAV';
		};
		local *subs::bluetooth_sender_async = sub { };
		local *subs::subprocessor = sub { };

		my $part = encode_base64('A' x 200, '');
		my $stream = sub {
			my ($ts, $rate) = @_;
			foreach my $last (0, 1) {
				my $msg = {
					type => 'voice_stream', chip_id => 'watch-1', edt => 'watch',
					ts => $ts, voice => 'vad', seq => $last, last => $last,
					audio => $part,
				};
				$msg->{'rate'} = $rate if defined $rate;
				subs::ble_message_processor(encode_json($msg), '');
			}
		};
		$stream->(1, 16000);
		$stream->(2, 8000);
		$stream->(3, undef);
	}
	is(scalar @rates, 3, 'each completed clip is wrapped once');
	is($rates[0], 16000, 'a 16 kHz stream reaches the wrapper as 16000');
	is($rates[1], 8000, 'an 8 kHz stream reaches it as 8000');
	ok(!defined $rates[2], 'no rate in the message reaches it as absent, so 8 kHz is the default');
}

# ------------------------------------------------------------ Ble2 drops a holed stream
# Feed seq 0, then a part that skips (or repeats) a number, marked last: the
# assembly must never reach the wrapper. A clean 0,1 run is the control.
{
	local $gb::voice_rx = {};
	my @wrapped;
	{
		no warnings 'redefine';
		local *subs::ble_link_key = sub { return '' };
		local *subs::ble_device_record = sub { };
		local *subs::voice_clip_fresh = sub { return 1 };
		local *subs::adpcm_wav_wrap = sub {
			my ($bytes, $rate) = @_;
			push @wrapped, $bytes;
			return 'WAV';
		};
		local *subs::bluetooth_sender_async = sub { };
		local *subs::subprocessor = sub { };

		my $part = encode_base64('A' x 200, '');
		my $send = sub {
			my ($ts, $seq, $last) = @_;
			subs::ble_message_processor(encode_json({
				type => 'voice_stream', chip_id => 'watch-1', edt => 'watch',
				ts => $ts, voice => 'vad', seq => $seq, last => $last,
				rate => 8000, audio => $part,
			}), '');
		};

		$send->(11, 0, 0);
		$send->(11, 2, 1);
		is(scalar @wrapped, 0, 'a stream that skips seq 1 is never wrapped');
		$send->(11, 3, 1);
		is(scalar @wrapped, 0, 'and its later parts stay discarded');

		$send->(12, 0, 0);
		$send->(12, 1, 0);
		$send->(12, 1, 1);
		is(scalar @wrapped, 0, 'a repeated seq is never wrapped either');

		$send->(13, 0, 0);
		$send->(13, 1, 1);
		is(scalar @wrapped, 1, 'a clean 0,1 stream still wraps exactly once');
	}
}

# ------------------------------------------------------------ the watch's choice
# The firmware cannot run here, so pin the decision points the server's rate
# field depends on: which copy each transport gets, and what names its rate.
my $voice = read_file('jw/jw_08_voice.ino');
like($voice, qr/voice_compress_clip\(const String &in_path, const String &out_path, bool fold_half, uint32_t rate\)/,
	'the compressor takes the output rate');
like($voice, qr/voice_wr32\(buf \+ 24, rate\); voice_wr32\(buf \+ 28, abps\)/,
	'and writes that rate into the fmt header and byte rate');
like($voice, qr/\\"rate\\":8000/, 'the live stream message carries its fixed 8 kHz rate');

my $ship = read_file('jw/jw_09_voice_ship.ino');
like($ship, qr/capture_rate = \(WiFi\.status\(\) == WL_CONNECTED\) \? MIC_I2S_SAMPLE_RATE : VOICE_SAMPLE_RATE/,
	'the file rate is chosen from WiFi at capture start');
like($ship, qr/f\.write\(\(uint8_t \*\)in16, n \* 2\)/, 'a WiFi capture writes the full-rate samples');
like($ship, qr/f\.write\(\(uint8_t \*\)folded, m \* 2\)/, 'otherwise it writes the folded samples');
like($ship, qr/voice_stream_feed\(folded, m\)/, 'the live stream always gets the folded copy');
like($ship, qr/finalize_wav_sizes\(VOICE_WAV_PATH\.c_str\(\), pcm_bytes, capture_rate\)/,
	'the WAV header is finalized at that same rate');
like($ship, qr/voice_compress_clip\(VOICE_WAV_PATH, VOICE_ADPCM_PATH, false, capture_rate\)/,
	'and the compressed header carries it too');

my $globals = read_file('jw/jw_01_globals.ino');
like($globals, qr/voice_compress_clip\(const String &in_path, const String &out_path, bool fold_half, uint32_t rate\)/,
	'the forward declaration takes the rate');

my $house = read_file('jw/jw_07_house_audio.ino');
like($house, qr/voice_compress_clip\(src, packed, true, MIC_I2S_SAMPLE_RATE \/ 2\)/,
	'the Rec memo folds to half the mic rate and names it');

# --------------------------------------------------- the Com WiFi upload
# While Com is held, its 8 kHz IMA ADPCM goes up block by block over WiFi; the
# whole-file POST stays the fallback, and a note is never streamed.
like($voice, qr{/watch/voice/stream}, 'a Com capture streams to the stream route');
like($voice, qr{static bool com_stream_post\(.*?https\.addHeader\("X-Jawn-Authorization", authorization\)}s,
    'the upload carries the authorization in a header, not the query');
unlike($voice, qr{com_stream_base\s*=\s*"https[^;]*authorization=}, 'and not in the stream URL');
like($voice, qr{voice=" \+ COMMAND_MODE}, 'and is tagged as a command');
like($voice, qr{session=" \+ com_stream_session}, 'with a per-capture session id');
like($voice, qr{seq=" \+ String\(com_stream_seq\)}, 'a per-chunk sequence number');
like($voice, qr{last=" \+ \(last \? "1" : "0"\)}, 'and a last flag');
like($voice, qr{https\.addHeader\("Content-Type", "application/octet-stream"\)}, 'raw block bodies');
like($voice, qr{com_stream_post\(client, nullptr, 0, true\)}, 'an empty final chunk closes a full last block');
like($voice, qr{#define COM_STREAM_QUEUE 6}, 'blocks wait in a small queue for the upload task');
like($voice, qr{Hold one block back}, 'the last block is held back so it can carry last=1');
like($voice, qr{voice_adpcm_block\(com_sblk, com_sblk_have, blk\)}, 'the upload reuses the IMA block encoder');
like($voice, qr{com_sblk\[com_sblk_have\+\+\] = samples\[i\]}, 'and encodes 8 kHz blocks as they fill');
like($house, qr/com_stream_begin\(clip_ts\)/, 'the Com capture starts the upload');
like($house, qr/rec_ship_streamed = com_stream_end\(\)/, 'and records whether the house has the whole clip');
like($house, qr/via=wifi-stream/, 'a streamed command skips the whole-file POST');

# ---------------------------------------------- the watch's spoken reply stream
# The reply is played as it arrives. The playback task breaks at once when the
# empty last part lands and the buffer is drained (instead of waiting out the
# stall timeout), and the BLE path decodes parts into a static buffer so a long
# reply does not fragment the heap one 400-byte allocation at a time.
my $play = read_file('jw/jw_10_playback.ino');
like($play, qr/if \(say_stream_last && \(!say_stream \|\| xStreamBufferIsEmpty\(say_stream\)\)\)/,
	'a drained last part ends playback immediately');
like($play, qr/underruns %u, max write %u ms/, 'and the log names underruns and the slowest write');
my $loop2 = read_file('jw/jw_05_loop2.ino');
like($loop2, qr/static uint8_t say_dec\[768\];/, 'reply parts decode into a static buffer');
like($loop2, qr/\[say\] part %d took %u ms/, 'a slow part is timed for the serial log');

# ------------------------------------------------ the listener never hears its chime
# The watch's own ack chime plays on the speaker while the PDM microphone keeps
# reading. Left ungated, that loud tone re-arms a capture, which chimes again -
# the "prompt sound several times, then reboot" report. So a listening (not
# recording) pass drops the onset run and skips the ambient update while a
# chime plays. The speaker is also serialized: the ack chime and the reply
# playback each open the same I2S device, and an interruption can put them head
# to head, so both take one mutex around open..close.
like($ship, qr/if \(!recording && voiceAckPlaying\) \{\s*speech_run = 0;\s*continue;/,
	'a listening pass drops the onset while its own chime plays');
like($ship, qr/if \(!recording && !voiceAckPlaying\) \{\s*if \(!voice_ambient_rms/,
	'and does not learn the room from the chime');
like($ship, qr/voice_speaker_take\(300\)/, 'the ack chime takes the shared speaker mutex');
like($ship, qr/voice_speaker_release\(\);\s*voiceAckPlaying = false;/, 'and releases it before clearing the flag');
like($play, qr/voice_speaker_take\(1000\)/, 'the reply playback takes the same speaker mutex');
like($play, qr/codec->close\(\);\s*voice_speaker_release\(\);/, 'and releases it right after the codec closes');
like($globals, qr/static SemaphoreHandle_t voice_speaker_mutex/, 'one speaker mutex is shared from the globals');

# The seq-0 interruption wait runs on core 0 (loop2); it stays short and feeds
# the WDT so several superseded replies cannot stall the BLE path for seconds.
like($loop2, qr/while \(say_playback_active && millis\(\) - w0 < 500\) \{\s*esp_task_wdt_reset\(\);/,
	'the interruption wait is short and feeds the watchdog');
unlike($loop2, qr/while \(say_playback_active && millis\(\) - w0 < 2000\)/,
	'and no longer blocks core 0 for two seconds');

# ---------------------------------- the capture does not count its own chime
# The opening wake chime is a loud burst that arrives right after the natural
# pause following "hey jawn". Counted in the end-of-speech logic it tripped the
# VOICE_GAP_MS test (command_seen) and then its trailing quiet ended the capture
# about a second later - the closing chime heard "before you could say anything".
# The capture skips its own chime frames entirely (they are not the command, not
# silence, and not written into the clip).
like($ship, qr/if \(recording && voiceAckPlaying\) \{\s*continue;/,
	'the capture skips its own opening chime, so it is neither command nor silence');

# A longer trailing-silence window lets a few sayings be stacked into one command
# with pauses between them; the max grows to hold them, and the no-command lead
# stays above the silence window so a pause after the phrase is not the end.
my ($silence) = $voice =~ /#define VOICE_SILENCE_MS\s+(\d+)/;
my ($maxms)   = $voice =~ /#define VOICE_MAX_MS\s+(\d+)/;
my ($lead)    = $voice =~ /#define VOICE_LEAD_MS\s+(\d+)/;
ok(defined $silence && $silence >= 1000, "the trailing-silence window is at least a second (" . ($silence // 'undef') . " ms)");
ok(defined $maxms && $maxms >= 10000, "a capture can run long enough to stack sayings (" . ($maxms // 'undef') . " ms)");
ok(defined $lead && defined $silence && $lead > $silence,
	"the no-command lead (" . ($lead // 'undef') . " ms) outlasts the silence window (" . ($silence // 'undef') . " ms)");

 done_testing();
