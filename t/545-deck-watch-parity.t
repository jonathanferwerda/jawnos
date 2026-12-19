# tests-for: jt/jt_01_globals_ble_house.ino jt/jt_03_setup.ino jt/jt_04_gps_wifi_helpers.ino jt/jt_05_loop.ino jt/jt_06_ui_lora_keypad.ino jt/jt_07_lorawan_house_net.ino jt/jt_09_mb_buttons_config.ino jt/jt_10_remote_auth.ino jt/jt_11_chat_ble_net.ino jt/jt_12_sleep_brightness.ino jt/jt_13_config_files.ino jt/jt_14_voice_notes_clips.ino jt/jt_15_voice_activation.ino jt/jt_16_voice_capture.ino
# covers:    The deck catches up with the watch on five points. A now_me that
#            arrives late cannot walk the deck's clock back, on either the BLE
#            or the HTTP path. A pushed network joins from cold (mode set, old
#            link dropped), is saved once it connects, and re-arms the bridge's
#            state_request with the address the deck has now. The voice POST
#            gets a connect deadline, 2xx-only success, host/heap/TLS
#            diagnostics, and one retry on a refused connect. A Diag toggle
#            persists why each boot happened, with a breadcrumb from the sleep
#            path, to /diag.txt. The deck's clock is NOT re-synced: ESP32Time's
#            setTime already calls settimeofday, and the stored value is local
#            wall time, so subtracting the offset would shift it. The Clk room
#            carries the watch's Rec/Com/Play through a shared builder: hold Rec
#            for a "note" memo, hold Com for a "command", with the teal/orange
#            capture ring. The chat/Pen text box stays text-only.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt_globals = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jt_setup   = read_file("$root/jt/jt_03_setup.ino");
my $jt_gps     = read_file("$root/jt/jt_04_gps_wifi_helpers.ino");
my $jt_loop    = read_file("$root/jt/jt_05_loop.ino");
my $jt_house   = read_file("$root/jt/jt_07_lorawan_house_net.ino");
my $jt_conf_ui = read_file("$root/jt/jt_09_mb_buttons_config.ino");
my $jt_auth    = read_file("$root/jt/jt_10_remote_auth.ino");
my $jt_sleep   = read_file("$root/jt/jt_12_sleep_brightness.ino");
my $jt_config  = read_file("$root/jt/jt_13_config_files.ino");
my $jt_voice   = read_file("$root/jt/jt_14_voice_notes_clips.ino");
my $jt_chat    = read_file("$root/jt/jt_11_chat_ble_net.ino");
my $jt_keypad  = read_file("$root/jt/jt_06_ui_lora_keypad.ino");
my $jt_say     = read_file("$root/jt/jt_15_voice_activation.ino");
my $jt_capture = read_file("$root/jt/jt_16_voice_capture.ino");

# --- 1. now_me may not walk the clock back (BLE and HTTP) --------------------
for my $pair (
	['jt_03 (HTTP)', $jt_setup],
	['jt_05 (BLE)',  $jt_loop],
) {
	my ($where, $src) = @$pair;
	like($src, qr/long clock_now = (?:\(long\))?rtc\.getLocalEpoch\(\);/,
		"$where reads the current clock before applying now_me");
	like($src, qr/timestamp \+ offset \+ 60 >= clock_now/,
		"$where applies only a time less than a minute behind");
	like($src, qr/if \(clock_now < 1700000000L \|\| timestamp \+ offset \+ 60 >= clock_now\) \{\s*\n\s*rtc\.setTime\(timestamp \+ offset\);/,
		"$where still accepts the first contact on a 1970 clock");
}

# --- 2. a pushed network joins from cold, switches, and persists -------------
like($jt_gps, qr/bool rejoin = \(WiFi\.status\(\) != WL_CONNECTED\) \|\| \(WiFi\.SSID\(\) != ssid\);/,
	'wifi_server rejoins when the link is down or the ssid differs');
like($jt_gps, qr/WiFi\.mode\(wifi_ap_enabled \? WIFI_AP_STA : WIFI_STA\);/,
	'wifi_server sets the mode before begin(), so a cold join is not status 254');
ok(index($jt_gps, 'WiFi.mode(wifi_ap_enabled ? WIFI_AP_STA : WIFI_STA);') <
   index($jt_gps, 'WiFi.begin(ssid, password);'),
	'the mode is set before begin()');
like($jt_gps, qr/if \(wifi_save_pending\) \{\s*\n\s*wifi_save_pending = false;\s*\n\s*configSave\(\);/,
	'a join the bridge asked for is saved once it connects');
my $clears = () = $jt_gps =~ /wifi_save_pending = false;/g;
cmp_ok($clears, '>=', 3, 'the pending save is also cleared on each failure and after saving');

like($jt_globals, qr/static volatile bool wifi_save_pending = false;/,
	'the pending-save flag lives in the globals');
like($jt_setup, qr/wifi_save_pending = true;\s*\n\s*WiFi\.disconnect\(\);/,
	'an HTTP /wifi_update marks its join pending before dropping the old link');
like($jt_loop, qr/wifi_save_pending = true;/, 'a BLE wifi push marks its join pending');
like($jt_loop, qr/wifi push for %s/, 'and names only the pushed ssid');
unlike($jt_loop, qr/deckLog\([^;]*password[^;]*\);/,
	'no deckLog call carries the password');

# --- 3. state_request carries the address and re-arms on a change ------------
like($jt_loop, qr/String state_ip_now = \(WiFi\.status\(\) == WL_CONNECTED\) \? WiFi\.localIP\(\)\.toString\(\) : String\("0\.0\.0\.0"\);/,
	'the request computes the current address');
like($jt_loop, qr/state_ip_now != state_ip/, 'a changed address re-arms the request');
like($jt_loop, qr/req\["ip"\] = state_ip;/, 'the request hands the address to the bridge');

# --- 4. the voice POST is bounded, honest, and diagnosable ------------------
like($jt_voice, qr/https\.setTimeout\(12000\);/, 'the clip POST gets a longer read deadline');
like($jt_voice, qr/https\.setConnectTimeout\(12000\);/,
	'and a connect deadline separate from the read');
like($jt_voice, qr/ok = \(code >= 200 && code < 300\);/, 'only a 2xx counts as a shipped clip');
unlike($jt_voice, qr/code > 0 && code < 400/, 'a 3xx/4xx is no longer success');
like($jt_voice, qr/host=%s local=%s heap free=%u max=%u/,
	'the log names the host, the deck address and the heap');
like($jt_voice, qr/client\.lastError\(/, 'a refused TLS connect reports its error');
like($jt_voice, qr/f\.seek\(0\);/, 'a retry rewinds the clip before resending');

# The deck's ESP32Time::setTime() already calls settimeofday(); copying the RTC
# with the UTC expression (getLocalEpoch - offset) would move the stored local
# wall time by the DST offset. Pin the removal.
unlike($jt_house, qr/clock_sync_system|settimeofday/,
	'the deck does not re-sync a clock that ESP32Time already sets');

# --- 5. the Diag probe ------------------------------------------------------
like($jt_globals, qr/static bool diagMode = false;/s, 'Diagnostic mode has a global');
like($jt_globals, qr/#define DIAG_PATH "\/diag\.txt"/, 'the record has a fixed path');
like($jt_globals, qr/#define DIAG_MAX_BYTES 6000/, 'and a size cap');
like($jt_config, qr/conf\["diag"\] = diagMode \? "on" : "off";/,
	'configSave writes the Diag choice');
like($jt_config, qr/String dg = \(const char \*\)conf\["diag"\];/, 'configRestore reads it');
like($jt_config, qr/diagMode = false;/, 'the defaults clear it');

like($jt_config, qr/static void diagRecordBoot\(\)/, 'the boot record is defined');
like($jt_config, qr/static void diagDump\(\)/, 'and its dump helper');
like($jt_config, qr/esp_reset_reason\(\)/, 'the record names the reset reason');
like($jt_config, qr/esp_sleep_get_wakeup_cause\(\)/, 'and the sleep/wake cause');
like($jt_config, qr/if \(f\.size\(\) > DIAG_MAX_BYTES\)/, 'the record is capped');

my $restore_at = index($jt_setup, 'configRestore();');
my $record_at  = index($jt_setup, 'diagRecordBoot();');
ok($restore_at >= 0 && $record_at > $restore_at,
	'setup records the boot after configRestore, so the toggle is known');

like($jt_sleep, qr/RTC_NOINIT_ATTR uint32_t diag_phase;/, 'the sleep path keeps a breadcrumb');
like($jt_sleep, qr/diag_phase_set\(DIAG_PHASE_SLEEP\);/, 'it marks the sleep entry');
ok(index($jt_sleep, 'diag_phase_set(DIAG_PHASE_SLEEP);') <
   index($jt_sleep, 'esp_light_sleep_start();'),
	'before calling esp_light_sleep_start()');
like($jt_sleep, qr/DIAG_PHASE_WOKE/, 'and marks the wake');

like($jt_conf_ui, qr/configure_button\("Diag", diag_toggle,/, 'the Set room has a Diag button');
like($jt_auth, qr/static void diag_toggle\(lv_event_t \*e\)/, 'the toggle flips and saves the mode');
like($jt_loop, qr/hostLine\.startsWith\("JAWNDIAG"\)/, 'and the console can drive it');

# --- 6. the Pen page's target selector --------------------------------------
like($jt_globals, qr/String pen_target = "pen";/, 'the Pen target defaults to Pen');
like($jt_globals, qr/String pen_room_uuid = "";/, 'and its conversation defaults to empty');
like($jt_config, qr/conf\["pen_target"\] = pen_target;/, 'configSave writes the target');
like($jt_config, qr/conf\["pen_room_uuid"\] = pen_room_uuid;/, 'and the conversation');
like($jt_config, qr/pen_target = "pen";/, 'configDefaults installs the Pen target');
like($jt_config, qr/String pt = \(const char \*\)conf\["pen_target"\];/, 'configRestore reads the target');
like($jt_config, qr/pen_room_uuid = \(const char \*\)conf\["pen_room_uuid"\];/, 'and the conversation');
like($jt_chat, qr/lv_dropdown_set_options\(target_dd, "Guide\\nPen\\n"\);/, 'the Pen page has a Guide/Pen target dropdown');
like($jt_chat, qr/pen_room_option_uuids = uuids;/, 'its conversation dropdown carries the UUID order');
like($jt_chat, qr/roomInputBuild\("pen", 34, 120\);/, 'the log moves down to fit the selectors');
like($jt_house, qr{/teletype/guide\?message=}, 'a Guide turn goes to /teletype/guide');
like($jt_house, qr{/teletype/pen\?message=}, 'a Pen turn goes to /teletype/pen');
like($jt_house, qr/&conversation_uuid=" \+ urlEncode\(pen_room_uuid\)/, 'and names the chosen conversation');
like($jt_house, qr/chat_text_writer\("Guide"/, 'a Guide reply is labelled Guide');
like($jt_house, qr/https\.setTimeout\(30000\);/, 'a model turn gets a longer read deadline');
like($jt_house, qr/https\.setConnectTimeout\(12000\);/, 'and a connect deadline');
like($jt_keypad, qr{/teletype/guide\?message=}, 'the legacy key path can reach the Guide too');

# --- 7. the Guide's spoken answer streams into the speaker -------------------
# The reply arrives as say_audio parts while it is still being synthesized. The
# deck used to collect the whole clip in PSRAM and write a WAV before playing,
# which is what bogged it down; now a task drains a PSRAM stream buffer straight
# into I2S0 while the Audio object is set aside, then rebuilds it.
like($jt_globals, qr/static StreamBufferHandle_t say_stream/, 'the reply has a stream buffer');
like($jt_say, qr/xStreamBufferCreateWithCaps\(cap, 128, MALLOC_CAP_SPIRAM\)/, 'allocated in PSRAM');
like($jt_say, qr/xTaskCreatePinnedToCore\(say_playback_task, "SayStream"/, 'with a playback task');
like($jt_say, qr/audio\.~Audio\(\)/, 'the Audio object is released for raw I2S');
like($jt_say, qr/i2s_new_channel\(&chan_cfg, &say_i2s/, 'I2S0 is opened directly');
like($jt_say, qr/xStreamBufferReceive\(say_stream/, 'the task drains the stream as it arrives');
like($jt_say, qr/deck_audio_rebuild\(\)/, 'and the Audio object is rebuilt after');
unlike($jt_say, qr/say_wav_write/, 'the reply is no longer written to flash first');
like($jt_say, qr/\[say\] part %d took %u ms/, 'a slow part is timed for the serial log');
like($jt_say, qr/underruns %u, max write %u ms, release %u, open %u/, 'and playback reports its underruns and setup cost');
like($jt_loop, qr/say_release_requested && !say_stream_active/, 'loop() takes the Audio object down at a safe point');
like($jt_loop, qr/if \(!say_stream_active\) \{/, 'and skips its own audio while the task owns the speaker');
like($jt_loop, qr/busy = isPlaying \|\| say_stream_active/, 'the light-sleep guard knows about the stream');
like($jt_loop, qr/!isPlaying && !say_stream_active/, 'and the voice listener waits for it');

# --- 8. the listener never re-arms on its own chime -------------------------
# The deck plays its soft ack chime (A5/E6, ~139 ms, amp 6000) on the speaker bus while
# the capture loop keeps reading. A capture already in flight reads through it on
# purpose, but a not-yet-recording pass must not answer it: the tone clears the
# onset gate as surely as a word, so left ungated it re-arms a capture that beeps
# again - the "prompt sound several times" burst the watch hit. The gate is the
# deck's voice_ack_playing() (voiceAckUntil, set at chime start): a listening and
# not-recording frame is neither speech nor room while it is true.
like($jt_say, qr/if \(!recording && voice_ack_playing\(\)\) \{\s*speech_run = 0;\s*voiceHeard = false;\s*continue;/,
	'a listening pass drops the onset while its own beep plays');
like($jt_say, qr/if \(!recording && !voice_ack_playing\(\)\) \{\s*if \(!voice_ambient_rms/,
	'and does not learn the room from the beep');
# The capture-in-flight path still reads through the beep by design (line 759's
# abort guard excludes voice_ack_playing), so the gate above is only the outer pass.
like($jt_say, qr/audio\.isRunning\(\) && !voice_ack_playing\(\)\)\)/, 
	'a capture in flight still reads through the beep');

# --- 9. the Clk room carries the watch's Rec/Com/Play ----------------------
# The watch holds Rec for a memo and Com for a push-to-talk command; the deck
# used to have a single tap-to-toggle Rec and no Com at all. The hold handler
# snapshots the press's own mode, path and stamp so a later press cannot retag
# a clip that is still finishing. The clock face builds the row through
# voice_row_build; the chat/Pen text box is text-only, so there is one home.
like($jt_globals, qr/static volatile bool deck_capture_note = true;/,
	'the deck tracks whether the hold is a memo or a command');
like($jt_globals, qr/static volatile bool comRecording = false;/,
	'and the Com capture flag that holds the screen and rings the border');
like($jt_globals, qr/static volatile bool deck_voice_note = true;/,
	'the finished clip carries its mode to the ship task');
like($jt_globals, qr/static volatile long deck_ship_ts = 0;/,
	'and its own stamp, separate from the listener clip');
like($jt_globals, qr/static lv_obj_t \*recbtn1 = nullptr;/,
	'the shared hold handler can identify Rec');
like($jt_globals, qr/static lv_obj_t \*combtn = nullptr;/,
	'and Com');
like($jt_globals, qr/static void audio_button\(lv_event_t \*e\);/,
	'one handler serves both holds');
like($jt_globals, qr/static void voice_row_build\(int y, int x, int w, int h, int gap, bool group\);/,
	'and one builder lays the row out on the clock face');

like($jt_house, qr/lv_obj_set_size\(room_input, 232, 36\);/,
	'the chat/Pen text box is back to full width');
unlike($jt_house, qr/voice_row_build/,
	'and the chat/Pen pages no longer build a duplicate voice row');

like($jt_conf_ui, qr/voice_row_build\(160, 10, 90, 36, 10, true\);/,
	'the Clk room carries the Rec/Com/Play row under the clock');

like($jt_capture, qr/static void voice_row_build\(int y, int x, int w, int h, int gap, bool group\)/,
	'the shared builder is defined with the voice code');
like($jt_capture, qr/lv_obj_add_event_cb\(rec, audio_button, LV_EVENT_ALL, NULL\);/,
	'Rec is a hold, not a tap');
like($jt_capture, qr/lv_obj_set_style_bg_color\(rec, lv_color_hex\(0x5ec1ff\), LV_PART_MAIN\);/,
	'Rec wears the watch\'s blue');
like($jt_capture, qr/lv_obj_set_pos\(com, x \+ w \+ gap, y\);/,
	'Com sits between Rec and Play');
like($jt_capture, qr/lv_obj_add_event_cb\(com, audio_button, LV_EVENT_ALL, NULL\);/,
	'and is held the same way');
like($jt_capture, qr/lv_obj_set_style_bg_color\(com, lv_color_hex\(0xff8000\), LV_PART_MAIN\);/,
	'Com wears the watch\'s orange');
like($jt_capture, qr/lv_obj_set_pos\(play, x \+ 2 \* \(w \+ gap\), y\);/,
	'Play ends the row');
like($jt_capture, qr/if \(!lv_group_get_focused\(g\)\) \{ lv_group_focus_obj\(rec\); \}/,
	'and the clock face focuses the first button when there is no text box');

like($jt_capture, qr/String clip_path = deck_capture_wav;/,
	'the capture task snapshots the press\'s clip');
like($jt_capture, qr/bool note = deck_capture_note;/,
	'and its mode');
like($jt_capture, qr/deck_capture_note = true;/,
	'a Rec press asks for a note');
like($jt_capture, qr/deck_capture_note = false;/,
	'a Com press asks for a command');
like($jt_capture, qr{deck_capture_wav = "/jawn/com\.wav";},
	'Com writes its own clip, leaving Play on the last memo');
like($jt_capture, qr{deck_capture_wav = "/jawn/recordings/" \+ String\(deck_capture_ts\) \+ "\.wav";},
	'Rec keeps the watch\'s stamped recordings path');
like($jt_capture, qr/lv_label_set_text\(btn_label, "Recording\.\.\."\);/,
	'Rec says it is recording');
like($jt_capture, qr/lv_label_set_text\(btn_label, "Listening\.\.\."\);/,
	'Com says it is listening');
like($jt_capture, qr/deck_ship_ts = clip_ts;/,
	'and the ship task gets the clip\'s own stamp');
like($jt_capture, qr/deck_voice_note = note;/,
	'and its own mode');

like($jt_voice, qr/bool note = deck_voice_note;/,
	'the ship task reads the snapshot mode');
like($jt_voice, qr/const char \*mode = note \? "note" : "command";/,
	'a Rec clip ships as note and a Com clip as command');
like($jt_voice, qr/deck_voice_ship_retried\(wav, ts, mode\)/,
	'and the mode rides with the clip');
like($jt_voice, qr/voiceAwaitingReply = true;/,
	'a shipped Com command waits on the deck for its answer');

like($jt_loop, qr/bool note_capture = isRecording && deck_capture_note;/,
	'a Rec hold counts as a capture for the ring');
like($jt_loop, qr/bool want_border = voiceHeard \|\| voiceRecording \|\| comRecording \|\| note_capture;/,
	'the ring covers the listener, Com and a Rec hold');
like($jt_loop, qr/voice_border_show\(want_border, want_note\);/,
	'and is told a memo from a command');
like($jt_loop, qr/voiceRecording \|\| comRecording \|\| voiceAwaitingReply/,
	'the light-sleep guard knows about a Com capture');

like($jt_say, qr/#define VOICE_BORDER_NOTE\s+0x00b3b3/,
	'a Rec memo wears a teal ring');
like($jt_say, qr/static void voice_border_show\(bool on, bool note\)/,
	'the ring takes the note flag');
like($jt_say, qr/lv_color_hex\(note \? VOICE_BORDER_NOTE : VOICE_BORDER_CAPTURE\)/,
	'and recolors on every call');

 done_testing();
