// The house version this image was built from. scripts/fw_version.py passes it
// from the checkout's VERSION; the fallback keeps an IDE build compiling.
#ifndef JAWN_FW_VERSION
#define JAWN_FW_VERSION "unknown"
#endif


// The file helpers at the bottom of this sketch; PlatformIO's .ino preprocessor
// does not inject prototypes for them, the Arduino IDE does.
void writeFile(fs::FS &fs, const char * path, const char * message);
String readFile(fs::FS &fs, const char * path);
void appendFile(fs::FS &fs, const char * path, const char * message);
void createDir(fs::FS &fs, const char * path);
void deleteFile(fs::FS &fs, const char * path);
void listDir(fs::FS &fs, const char * dirname, uint8_t levels);
void listJsonDir(fs::FS &fs, const char * dirname, JSONVar &list);
void saveFileToFolder(const char * folderPath, const char * fileName);
String getContentType(String filename);
String https_request_raw(String url, String method, String payloadData);
void apply_president_payload();
static void clock_apply_to_face();
static void clock_sync_system();

// The LoRa bench (jw_17): readRadio() counts what it heard and loop() drives a
// ping run, both defined later in the concatenated sketch.
void loraBenchRx(unsigned len, float rssi, float snr);
void loraBenchTick();
void loraBenchCommand(String rest);
// ESP-NOW peer mesh (jw_21): shared JWNP ping/pong between the watch and deck.
// setup() starts it, loop() ticks it, the console can query/ping/toggle.
void espnow_setup();
void espnow_loop();
void espnow_send_ping();
void espnow_status();
void espnow_set_enabled(bool on);
void espnow_status_json(JSONVar &g);

// The Rec button's memo ships with the voice helpers in jw_08/jw_09 but stops in
// jw_07, so name them here for PlatformIO's .ino preprocessor.
static bool voice_compress_clip(const String &in_path, const String &out_path, bool fold_half, uint32_t rate);
static bool voice_ship_clip(const String &path, long ts, const char *mode);
// The manual recorder takes the microphone from the listener (jw_09) and, for a
// Com push-to-talk, streams its blocks to the house over WiFi (jw_08).
static void voiceListenStopAndWait();
static void chirp_tone(float freq, uint32_t ms, uint32_t rate);
static void chirp_symbols(uint32_t tone_ms, uint32_t gap_ms, const String &hex);
static void chirp_record(uint32_t seconds, uint32_t rate);
static void chirp_dump(String path);
static void com_stream_begin(long ts);
static void com_stream_feed(const int16_t *s, int n);
static bool com_stream_end();
static void com_stream_abort();
// The IR blaster's BLE entry point lives in jw_16_ir.ino; loop2 dispatches to
// it before the Arduino preprocessor would otherwise have seen the definition.
// The HTTP /relay route in jw_03_setup.ino reuses the same raw sender, and both
// parts name the emitter pin, so those are declared here (jw_16 has not been
// seen yet when jw_03 is preprocessed).
#define JW_IR_PIN 2
bool jw_ir_send_raw(const String &raw, uint32_t khz, int *symbols_out, const char **error);
bool jw_ir_test_nec(int *symbols_out, const char **error);
void jw_ir_handle(JSONVar &m);

// lv_label_set_text() frees and reallocates the label's text and invalidates the
// area even when the text is identical, and the loop calls the face writers on
// every pass (~5 ms). Compare first: an unchanged label then costs one strcmp and
// no heap churn, no redraw. Used by ip_writer() and the battery/clock strip.
static void label_set_if_changed(lv_obj_t *obj, const char *text) {
  if (!obj || !text) {
    return;
  }
  const char *old = lv_label_get_text(obj);
  if (old && strcmp(old, text) == 0) {
    return;
  }
  lv_label_set_text(obj, text);
}

// The current LilyGoLib keeps its board object in a global reference called
// `instance` (LilyGoWatch2022 for the T-Watch S3). The rest of this sketch was
// written against the old fork, which called it `watch`.
#define watch instance

ESP32Time rtc;

int screenRotation = 0;
// Flag used to indicate whether to use light sleep, currently unavailable
static bool lightSleep = false;
// Diagnostic mode: persist why each boot happened (reset reason, sleep/wake
// cause and the last breadcrumb) to FFat. A light-sleep crash runs with the
// cable out, so its boot banner and panic dump have no host; this is the record
// that survives to the next boot. The Set room's Diag toggle drives it.
static bool diagMode = false;
#define DIAG_PATH "/diag.txt"
#define DIAG_MAX_BYTES 6000
double wakeup_time = 0;
// Flag used for acceleration interrupt status
static bool sportsIrq = false;
// A double tap asked for the screen. The sensor library latches it on its
// interrupt line, but SENSOR_INT is deliberately not an ESP wake source (see
// settingSensor); the doze and nap beats read this flag on their next pass
// (<=100 ms) and light the screen. Only SENSOR_DOUBLE_TAP_DETECTED sets it --
// steps, tilt, activity and a single tap stay on sportsIrq.
static bool tapWake = false;
// Wrist-raise wake. The BMA423's interrupt line wakes the chip when it notices
// movement even with the screen off; the doze loop then feeds each pose to the
// gesture check below, and only a look brings the screen back -- fidgeting
// does not.
static bool tiltWake = true;
// Streams raw accelerometer samples over USB for tuning ("tiltdbg on").
static bool tiltDbg = false;
// Raw pose logging to the flash filesystem: the USB console cannot be used for
// the worn gesture (light sleep refuses the cable), so a capture done off-cable
// is written to /tiltlog.txt and read back later ("tiltlog on", "tiltlog
// dump").
static bool tiltLog = false;
static char tilt_log_buf[1024];
static int tilt_log_len = 0;
static uint32_t tilt_log_flushed_at = 0;
static uint32_t tilt_log_bytes = 0;
#define TILT_LOG_PATH "/tiltlog.txt"
#define TILT_LOG_MAX  300000UL
// A wrist raise earns a glance, not the full screen timeout; a touch inside it
// hands the wake back to the usual timeout (see the wake block in loop()).
#define TILT_WAKE_LOOK_MS 5000
static bool tilt_wake_short = false;
// A tilt raise lights the screen for a glance at most TILT_WAKE_LOOK_MS; while
// the glance is up the arm is watched so it can end early, and a touch hands the
// wake back to the usual timeout (see wrist_look_monitor).
static bool wrist_look_watch = false;
// Flag used to indicate whether recording is enabled
static bool recordFlag = false;
// Flag used for PMU interrupt trigger status
static bool pmuIrq = false;
// Set when the crown is held down: the user wants the watch to sleep now
static bool sleepRequested = false;
// True while doze_until_crown() waits, so a crown click can tell "wake the screen
// back up" (the doze) from "go to sleep" (the face is already on)
static volatile bool dozing = false;
static bool webserver_enabled;// = true;
// Set when a light-sleep nap stopped WiFi; loop() restarts the server and mDNS
// once the link is back, so the wake is not held for the join.
static bool wifi_restore_pending = false;
static bool wifi_ap_enabled = false;
static bool wifi_enabled = false;
// Set when the panel hands us network credentials over BLE: the watch cannot
// fetch them from a LAN it is not yet on, so loop() does the (blocking) join.
static volatile bool wifi_join_requested = false;
// Set with that push: the join it triggers is saved once wifi_server() reaches
// WL_CONNECTED. The BLE handler must not touch flash, and the UI core may.
static volatile bool wifi_save_pending = false;
static bool bt_enabled = false;
// Voice capture: loop() arms a VAD listener while this is on (Configure >
// System). Declared up here because loop() reads it; the listener itself lives
// with the rest of the voice code further down.
static bool voiceCaptureEnabled = false;
// Serial 'voicedbg on': print the listener's mic level and model peak once a
// second, so a quiet or wedged voice path is visible over USB without speaking.
static bool voiceDbg = false;
// The voice mode the panel set (operator_door.__specs.voice_trigger): 'off',
// 'vad', or a wake word we have a model for. It rides in a Now Me;
// voice_trigger_apply() arms the listener for anything voice_models_has() knows.
static String voice_trigger = "off";
// The end-of-speech floor the panel set (operator_door.__specs.voice_floor):
// 'auto' - the default - follows the room's own level, a number pins it by hand.
// A watch carries a steady tone of its own (the board, not the room), and it
// sits well above any fixed number that reads as silence, so with a pinned
// floor the wake capture never saw the room go quiet and every command ran to
// the 6 s cap. 'vfloor auto' / 'vfloor 1800' sets it from the console.
static String voice_floor = "auto";
// The room's own frame RMS, learned while nothing is being captured: what the
// 'auto' floor stands on. It falls to a quieter frame at once and climbs only a
// little per frame, so a voice can never drag the room estimate up with it.
static uint32_t voice_ambient_rms = 0;
static volatile bool voiceListening = false;
static volatile bool voiceOneShot = false;   // a serial "voice" capture, not the setting
// Microphone ownership. The always-on listener opens the I2S device and keeps it
// across utterances; a manual Rec/Com capture opens the same device. Opening it
// while the listener still held it made the recorder read all zeros (the server
// decoded a memo and a command as silence), so a manual capture now stops the
// listener and waits for its close first. These flags are how that hand-off is
// known across the two cores.
static volatile bool voiceTaskAlive = false;      // the listener task is running
static volatile bool voiceStopRequested = false;  // a manual capture asked it to end
static volatile bool voiceMicOpen = false;        // the listener holds the mic
// A manual capture owns the mic from before the stop until after mic->close();
// loop() must not restart the listener inside that window.
static volatile bool manualCaptureActive = false;
// True while a command is being recorded: loop() holds the screen timeout off
// then, so a spoken command is not cut short by the watch dozing (the tilt-wake
// delay the user asked for).
static volatile bool voiceRecording = false;
// The Com button records a push-to-talk command with the manual recorder, so it
// needs its own flag: the hands-free listener's cleanup sets voiceRecording
// false when it hands the mic over, and must not put the Com ring out.
static volatile bool comRecording = false;
// True from the moment a clip starts shipping until the server acks it: the send
// is hundreds of paced notifications, and the screen's short look would doze (and
// light-sleep, which drops the radio) part-way through - exactly how a spoken
// command went missing while a glance's worth of frames came through. loop() holds
// the screen awake while either flag is set.
static volatile bool voiceShipping = false;
// True from the end of a capture until the Guide's answer has been spoken. loop()
// holds the screen on through the wait and the answer - a prompt is not answered
// in a few seconds - and then restarts the idle timer. A reply that never comes
// gives up after a long wait (see loop()).
static volatile bool voiceAwaitingReply = false;
static volatile uint32_t voiceAwaitingSince = 0;
// Set on the first frame of speech (the wake phrase) and held until that
// utterance is over: the tilt glance's 5 s must not put the screen back down
// between hearing "hey jawn" and the capture committing.
static volatile uint32_t voiceWakeHoldUntil = 0;
// True while the panel has been darkened because a send is holding the chip
// awake: the screen is off, but the loop keeps running so a touch brings it back
// and the payload finishes in the background.
static bool ship_dim = false;
// The clip's own timestamp: it rides with the clip to the server and comes back on
// the voice_done ack, so the watch deletes the file only for the clip that was
// transcribed (not a newer one that has since been recorded over it).
static volatile long voice_clip_ts = 0;
// Set by loop2 when the server acks a transcribed clip; loop() (same core as the
// mic task) does the delete so the filesystem is not touched from two cores.
static volatile long voice_done_ts = -1;
// A second view of the same clip for the voice task, which holds the file until it
// is written down: the server sends voice_recv the moment the clip arrives whole
// (so the task stops retrying) and voice_done after it is transcribed and filed
// (so loop() deletes the file). loop2 sets both.
static volatile long voice_acked_ts = -1;
// Reply-stream interruption (packet fw-playback-retry): loop2 bumps the
// generation on every seq-0 say_audio part, and say_stream_play() hands the
// generation to the playback task it creates. A task whose generation no
// longer matches has been superseded by a newer reply: it stops at the next
// chunk/poll, closes the codec and leaves the stream buffer, dead flag and
// reply hold alone (the producer owns them now). say_playback_active is set
// by the starter before the task is created and cleared LAST by the task at
// every exit, so the producer can wait (bounded) for the old task to be
// fully out before resetting the buffer for the new reply.
static volatile uint32_t say_stream_gen = 0;
static volatile bool say_playback_active = false;
// One owner of the watch's I2S speaker at a time. The ack chime (AckTask, jw_09)
// and the reply playback (SayTask, jw_10) each open, write and close the same
// AudioOutputIf, and nothing in that lib is known to admit a second opener: a
// chime firing as a reply arrives (exactly the interruption path the generation
// above handles for the stream) put two tasks in open() at once. Taking this
// mutex around the whole open..close keeps them serial; a task that cannot get
// it within its short try simply skips its sound rather than racing.
static SemaphoreHandle_t voice_speaker_mutex = nullptr;
// The one clip file the capture writes and the server's ack deletes.
static String VOICE_WAV_PATH = "/voice.wav";
// The same clip compacted to an IMA ADPCM WAV (~4:1) before it ships: the BLE
// link is the slow part off WiFi, and ffmpeg (the server's transcriber) reads
// this container natively, so nothing server-side changes.
static String VOICE_ADPCM_PATH = "/voice.adpcm";
// The Rec button records a spoken memo to /recordings/<epoch>.wav (16 kHz). Once
// the capture stops, the clip is compressed and shipped tagged "note", which the
// server files in the Notes app instead of reading it as a command. The same
// folder keeps at most REC_NOTE_LIMIT memos: a quick jot is useful, and a full
// flash is a worn watch.
#define REC_NOTE_MODE "note"
// A Com clip is a push-to-talk command: the server reads it as if the wake word
// had already been said (command first, then the Guide), so it ships with this
// non-vad tag.
#define COMMAND_MODE "command"
#define REC_NOTE_LIMIT 10
// The memo's own epoch (seconds) and the file it was written to, set at the
// press and handed to the shipping task when the capture stops.
static volatile long rec_clip_ts = 0;
static String rec_clip_wav;
// Which button started the capture: true for Rec (a note), false for Com (a
// command). Snapshot at the press and again for the ship task, so a later press
// cannot retag a clip already being recorded or sent.
static volatile bool rec_is_note = true;
static volatile bool rec_ship_is_note = true;
static volatile long rec_ship_ts = 0;
static String rec_ship_path;
// True when a Com capture already reached the house chunk by chunk over WiFi, so
// the ship task must not POST the whole file again.
static volatile bool rec_ship_streamed = false;
// Set when the saved config says BLE should be on. Starting the BLE stack from
// setup() crashes the watch, so the start is deferred to loop() once the rest of
// the boot (display, LVGL, WiFi) has settled.
static bool btStartPending = false;
// The radio's real state. bt_enabled is the *preference* (what configSave writes
// and the net room button shows); it can be true while a start is still pending,
// so the start/stop guards must not key off it or the radio never comes up.
static bool ble_radio_up = false;
// BLE comes back after a light sleep, but never on the wake's critical path:
// the stack bring-up blocks the loop for seconds, and waking straight into it
// left the clock frozen while the radio came up (user, 2026-10-10). The sleep
// handler only schedules the restore; loop() runs it once the display is back.
// Zero means nothing is pending, and a new sleep cancels a pending restore.
static uint32_t ble_restore_at = 0;
// A BLE bring-up task is in flight (see ble_start_async): stop_ble_transfer waits
// for it, and loop() runs the LVGL repaint the task owes the ui core.
static volatile bool ble_start_running = false;
static volatile bool ble_refresh_pending = false;
char standby_en = 1;
long DEFAULT_SCREEN_TIMEOUT = 60*1000;
String jw_room = "watch";
void settingSensor();
void settingPMU();
uint16_t t_x = 0, t_y = 0;
String authorization;
bool ota_refused = false;
String authorization_json;
WebServer server(3000);
WiFiClientSecure *connexion = new WiFiClientSecure;
HTTPClient https;
String name = "LilyGo T-Watch S3";
String ssid = name;
String base_ssid = ssid;
String password = "president";
String base_password = password;
String ap_ssid = ssid;
String base_ap_ssid = ap_ssid;
String ap_password = "president";
String base_ap_password = ap_password;
long offset;
int room = 1;
int room_count = 1;
int room_max = 6;
int b1_toggle, b2_toggle, b3_toggle, b4_toggle, b5_toggle, b6_toggle = 0;
String returner;
uint32_t lastMillis;
uint32_t buttonMillis = 0;
String before_me = "";
bool buttoned_before = false;
// The president room's button state lives on the homebase; the fetch runs on
// core 0 (it is a one to two second TLS round trip) and loop() applies it.
static volatile bool president_fetch_running = false;
static volatile bool president_data_ready = false;
static String president_payload;
static int president_fetch_room = 1;
// Set when a BLE room_request goes out, cleared when a payload lands (or when
// we leave the room). If the bridge never answers it (a sleeping phone, an app
// that does not forward it) loop() falls back to the direct http fetch.
static volatile uint32_t ble_room_requested_at = 0;
static volatile int ble_room_requested_room = 0;
// loop2 sets these when a BLE message changed what belongs on screen; the LVGL
// work itself stays on core 1 in loop()
static volatile bool ble_toggle_refresh = false;
static volatile bool ble_now_me_ready = false;
// when the bridge last showed up; loop2 uses it to ask for missed state
volatile uint32_t ble_connected_at = 0;
char bufsec[64];
char bufdate[64];
char buftime[64];
char *bufgwIP = new char[40]();
char *bufIP = new char[40]();
char *bufapIP = new char[40]();
char *bufapgwIP = new char[40]();
IPAddress apIP;
String homebase;
String homebaseIP;
// The address Now Me handed this watch is the *preferred* House machine. The
// active address (homebaseIP) may move to another House machine when that one
// stops answering; the preferred one is restored as soon as it comes back, and
// only the preferred address is written to the config.
static String homebase_preferredIP;
// The House machines this watch can fall back to. Now Me carries a list (the
// other machines on the LAN, with their ports) and mDNS refreshes it, so a
// watch whose laptop went to sleep lands on another computer/mobile/server
// instead of going dark until the next Now Me.
#define HOUSE_MAX 8
struct HouseNode { String host; int arm; int coms; int bestow; };
static HouseNode house_nodes[HOUSE_MAX];
static int house_node_count = 0;
static volatile int house_switch_req = -1;
static uint32_t house_last_scan = 0;
static TaskHandle_t house_task_handle = NULL;
static void house_maintain();
static void house_task(void *pvParameters);
static void house_learn_json(const String &js);
static void house_add(const String &host, int arm, int coms, int bestow);
static void house_remember_preferred();
// While the homebase is away every https_request is a TLS connect that times
// out; after one fails, skip the attempts for a while (see https_request_raw).
static uint32_t homebase_down_until = 0;
String homebaseIPArray[10];
String wifi_update;
JSONVar wigi;
JSONVar notifications = JSON.parse("[]");
String computer_name;
static RTC_DATA_ATTR int brightnessLevel = 50;

// Breadcrumbs in RTC memory survive a panic reset even when the panic handler
// cannot print anything (the silent double-faults after the 25 KB pushes on
// 2026-10-09): the boot after a crash says where the last one stood. Plain
// RTC_DATA_ATTR is reloaded from the image on this reset type, so the crumbs
// live in the no-init section behind a magic word instead. A ring, not one
// slot: both cores write crumbs, and the newest write is not always the story
// (during a push core 0 sits in loop2 while core 1 applies the last payload).
#define CRUMB_RING 32
#define CRUMB_MAGIC 0x4A574E21u   // "JWN!"
static RTC_NOINIT_ATTR uint32_t crumb_magic;
static RTC_NOINIT_ATTR uint8_t crumb_head;
static RTC_NOINIT_ATTR char crumb_tag[CRUMB_RING][20];
static RTC_NOINIT_ATTR uint32_t crumb_heap[CRUMB_RING];
static RTC_NOINIT_ATTR uint8_t crumb_core[CRUMB_RING];
// The nap loop passes every ~100 ms, so a crumb per pass would flood the ring.
// Keep the last phase and the pass count in RTC_NOINIT and report them in the
// boot record: a watchdog reset then names the step it died on and how many
// naps it survived.
static RTC_NOINIT_ATTR uint8_t nap_phase;
static RTC_NOINIT_ATTR uint32_t nap_count;
// The nap journal (jw_19): one CSV row as the screen goes down and one as it
// comes back, so an overnight run on battery yields the drain and the nap duty
// cycle - the AXP2101 has no battery-current ADC to read instead, and the cable
// that a meter needs keeps the watch out of the nap being measured.
// "nap rx=on" leaves the modem listening through the nap for the counterfactual
// run; RAM only, so a reboot restores the park.
static bool nap_rx_during_nap = false;
// a sleep row was written and its wake row is still owed (jw_13 writes it once
// the screen is back, so a wrist raise never waits on a flash append)
static bool nap_log_wake_pending = false;
static void nap_log_write(const char *event);
static void nap_log_report();
static void nap_log_clear();
static void nap_log_dump();

static void crumb(const char *tag) {
  crumb_magic = CRUMB_MAGIC;
  uint8_t h = (uint8_t)((crumb_head + 1) % CRUMB_RING);
  crumb_head = h;
  strncpy(crumb_tag[h], tag, sizeof(crumb_tag[h]) - 1);
  crumb_tag[h][sizeof(crumb_tag[h]) - 1] = '\0';
  crumb_heap[h] = ESP.getFreeHeap();
  crumb_core[h] = (uint8_t)xPortGetCoreID();
}

static void crumbs_dump() {
  if (crumb_magic != CRUMB_MAGIC) {
    Serial.println("[crumbs] none");
    return;
  }
  for (int i = 1; i <= CRUMB_RING; i++) {
    int idx = (crumb_head + i) % CRUMB_RING;
    if (!crumb_tag[idx][0]) continue;
    Serial.printf("[crumbs] c%u %-16s free=%u\n",
                  (unsigned)crumb_core[idx], crumb_tag[idx], (unsigned)crumb_heap[idx]);
  }
}
int vibrateLevel = 50;
int volumeLevel = 50;
// The house's answer to the last Vol+/- tap sent over BLE (see
// house_volume_tap in jw_10_playback.ino). -1 until one arrives, then the
// level the manager set, so a face can show it without a second round trip.
static int house_volume_last = -1;
static bool house_volume_ok = false;
void lowPowerEnergyHandler();
static bool accel_sample(float &x, float &y, float &z);
static void radio_follow_receive(bool force = false);
static void tilt_serial_poll();
static void tilt_dbg_stream();
static void tilt_wake_control(lv_event_t *e);
static void diag_toggle(lv_event_t *e);
static void diagRecordBoot();
static void diagDump();
void wifi_down_for_nap();
void wifi_wake_from_nap();
void wifi_restore_tick();
void accesspoint_start();
static bool room_has_buttons(int r);
static void screen_gesture(lv_event_t *e);
static void ble_push_steps(bool force);
static void voiceListenStart(bool one_shot);
static void voice_control(lv_event_t *e);
static void voice_border_show(bool on, bool note);
static void voice_trigger_apply();
void setting_room();
String chat_room;
bool loraChatBroadcaster = false;
bool loraChatReceiver = false;

// ---- raw point-to-point LoRa ------------------------------------------------
// The SX1262 settings arrive from Now Me and live in config.json, so a watch
// comes back on the channel it was tuned to. `hasRadio` is false once a begin()
// fails: every radio path checks it instead of parking in a while(true) that
// froze the watch with nothing on the console.
float   lora_frequency = 433.0;
uint8_t lora_spreading_factor = 9;
float   lora_bandwidth = 125.0;
int8_t  lora_tx_power = 22;
float   lora_last_rssi = 0;
float   lora_last_snr = 0;
bool    lora_has_signal = false;
static bool     hasRadio = true;
static bool     loraBegun = false;      // false until a begin() succeeds
static bool     loraTxPending = false;
static uint32_t loraTxAt = 0;
static bool     loraApplyRequested = false;
// Listen-before-talk holds one payload while the channel is busy (see
// loraQueuePayload): a jittered retry, dropped after a few tries. One slot, so a
// second send while a retry waits is refused rather than queued behind it.
static String   loraPendingPayload = "";
static uint32_t loraPendingAt = 0;
static uint8_t  loraPendingTries = 0;
// Every broadcast carries an id so a copy that reaches the watch twice (two
// hops, a relay echo) is filed once; the ring only holds the recent ids.
static uint32_t lora_msg_counter = 0;
static String   lora_seen_ids[8];
static uint8_t  lora_seen_head = 0;
// The Radio tab's status line. The pointer is nulled wherever the screen is
// wiped: a label pointer left behind after lv_obj_clean() is a use-after-free.
static bool loraSignalDirty = false;
lv_obj_t *lora_signal_label = nullptr;

// Forward declarations, so every part sees the one radio helper set.
static void loraApply();
static bool loraQueuePayload(const String &payload);
static bool loraSend(const String &payload);
static void loraService();
static void loraSignalWriter();
static bool loraSeen(const String &id);
static void loraRemember(const String &id);
// the long-chat transport (jw_18): a broadcast over the single-frame cap is
// split here, and a reassembled message re-enters the packet handler in jw_06
static bool loraLongSend(const String &payload);
static bool loraLongHandle(JSONVar &js);
static void loraLongService();
static void loraDispatchPacket(const String &str);

bool stepCounter = true;
uint32_t steps;
uint32_t stepSampleMillis = 0;
// the pedometer value at the last BLE hand-off: what the next push deltas from
static uint32_t bleStepsBase = 0;
// A link-up fires on every reconnect and a worn watch almost always has a new
// step by then, so the recovery push spammed once per tap and wake. Automatic
// pushes wait at least this long; the forced 60 s sample never is held back.
#define BLE_STEPS_MIN_INTERVAL_MS 60000UL
static uint32_t ble_steps_pushed_at = 0;
JSONVar stepped;
#include <driver/gpio.h>
#include <driver/rtc_io.h>

/// Include the official playback engine libraries from the template
#include <AudioOutputI2S.h>
#include <AudioFileSourceFATFS.h>
#include "AudioGeneratorWAV.h"
#include "AudioFileSourceFunction.h"
// the guide associate's spoken reply arrives as streamed PCM parts (see the
// say_audio handler): the watch writes them straight to the codec, so no decoder
// is involved and the rate is whatever the message names
#include "freertos/stream_buffer.h"
String https_request(String url, String method = "GET", String payloadData = "");

// Hardware settings matching the template parameters
String WAV_FILE_PATH = "/rec.wav";
#define AUDIO_BUFFER_CHUNK_SIZE 2048

// The recording path still needs these two, they used to come from the old fork's header
#define MIC_I2S_SAMPLE_RATE 16000
#define MIC_I2S_BITS_PER_SAMPLE 16

// ESP8266Audio normally drives the I2S DAC itself with AudioOutputI2S; the LilyGo
// library owns the codec now, so this hands the generator's samples to it instead.
class LilyGoAudioSink : public AudioOutput
{
  public:
    LilyGoAudioSink(AudioOutputIf *codec) : codec(codec) {}
    bool begin() override {
      if (!codec) {
        return false;
      }
      bool ok = codec->open(16, (uint8_t)channels, (uint32_t)hertz);
      Serial.printf("[Player] codec open %s at %d Hz, %d ch\n", ok ? "ok" : "failed", hertz, channels);
      return ok;
    }
    bool ConsumeSample(int16_t sample[2]) override {
      if (!codec) {
        return false;
      }
      MakeSampleStereo16(sample);
      // The sink was opened with the file's own channel count, so a mono file is
      // being pushed into a mono stream: one 16-bit sample per frame period.
      // Writing both halves of the frame hands the hardware two samples per file
      // sample, which plays everything back at half speed and an octave low.
      if (channels == 1) {
        int16_t mono = sample[LEFTCHANNEL];
        return codec->write((const uint8_t *)&mono, sizeof(mono)) == (int)sizeof(mono);
      }
      int16_t frame[2] = { sample[LEFTCHANNEL], sample[RIGHTCHANNEL] };
      return codec->write((const uint8_t *)frame, sizeof(frame)) == (int)sizeof(frame);
    }
    bool stop() override {
      if (codec) {
        codec->close();
      }
      return true;
    }
  private:
    AudioOutputIf *codec;
};

// both generators derive from AudioGenerator, so the player task does not care
// which one a clip was: the base class is what it drives
AudioGenerator         *wav = nullptr;
AudioFileSourceFATFS    *file_source = nullptr;
LilyGoAudioSink         *out_hardware = nullptr;

// The watch face labels (see watch_face_maker); declared up here because loop()
// refreshes the status bar before they are defined further down the file.
static lv_obj_t *face_date = nullptr;
static lv_obj_t *face_time = nullptr;
static lv_obj_t *face_sec = nullptr;
static lv_obj_t *face_steps = nullptr;
static lv_obj_t *face_battery = nullptr;
static lv_obj_t *face_percent = nullptr;
static lv_obj_t *face_name = nullptr;
static lv_obj_t *face_ip = nullptr;
static lv_obj_t *face_gw = nullptr;
static lv_obj_t *face_ap = nullptr;
static lv_obj_t *face_apgw = nullptr;
// the net room's "BT:" line: which device the bridge is (see ip_writer)
static lv_obj_t *face_bt = nullptr;
// set from a gesture or a page button; loop() does the redraw, because the
// screen cannot be rebuilt while its own event is running
static volatile bool room_redraw = false;
// Room buttons by their house-wide button number, for press feedback. The BLE
// task only sets the key and colour; loop() paints the button, because LVGL
// lives on the other core. A failed relay flashes red, an every-machine command
// that reached every machine flashes green, both for two seconds.
#define ROOM_BUTTON_SLOTS 64
static lv_obj_t *room_button_obj[ROOM_BUTTON_SLOTS] = {0};
static volatile int button_face_key = 0;        // a press result arrived for this key
static volatile bool button_face_dirty = false;
static volatile int button_flash_key = 0;
static volatile uint32_t button_flash_colour = 0;
static volatile uint32_t button_flash_until = 0;
static void button_feedback_tick();
static void button_feedback_forget();
static void button_flash_from_result(int key, JSONVar result);
// "blestop on": stop asking the bridge for state after a connect, which is what
// makes the phone push the big room payload back. A debugging switch for the
// 25 KB push panic (2026-10-09), while the fix is worked out.
static bool ble_state_off = false;
static lv_obj_t *face_presidente = nullptr;
static lv_obj_t *notification_lines[4] = { nullptr, nullptr, nullptr, nullptr };
// the clock room's Wigi button carries the count of taps waiting in wigi
static lv_obj_t *wigi_count_label = nullptr;

// Tracking operation status flags across threads
volatile bool isRecording = false;
volatile bool isPlaying = false;

#define FORMAT_FFAT true

// `radio` is now the global SX1262 that LilyGoLib creates for this board
volatile bool operationDone = false;
bool transmitFlag = false;
void setFlag(void) {
  // we sent or received a packet, set the flag
  operationDone = true;
}

lv_obj_t * btn1;
lv_obj_t * btn2;
lv_obj_t * btn3;
lv_obj_t * btn4;
lv_obj_t * btn5;
lv_obj_t * btn6;
lv_obj_t * notification_btn;
lv_obj_t * wigi_btn;
lv_obj_t * recbtn1;
lv_obj_t *playbtn1;
lv_obj_t * combtn;

// The last few notifications that actually fired, newest first via
// notification_memory_get(). The pending `notifications` array is the house's
// schedule; a fired entry is nulled, so a review needs its own ring or the Not
// button would always find an emptied list.
#define NOTIFY_HISTORY_MAX 6
struct NotifyMemory {
  char title[40];
  char text[96];
  char when[32];
  uint32_t colour;
};
NotifyMemory notify_memory[NOTIFY_HISTORY_MAX];
int notify_memory_count = 0;   // filled slots, capped at NOTIFY_HISTORY_MAX
int notify_memory_head = 0;    // slot the next fired notification goes into

int notification_view = 0;
int notification_viewing = 0;
long next_notification = 0;
int next_notification_index = -1;   // the `notifications` slot that armed the timer
long notMillis;

TaskHandle_t Core0TaskHandle;
SemaphoreHandle_t taskMutex;

JSONVar dualCoreTasks;


BLEServer *pServer = NULL;
BLECharacteristic *pTxCharacteristic = NULL;
BLECharacteristic *pRxCharacteristic = NULL;
BLEService *pService = NULL;
BLE2902 *pCccd = NULL;
// written by the BLE stack task, read by the ui core: volatile so neither core
// caches it across the sleep teardown (see ble_link_ready)
volatile bool deviceConnected = false;
// Who is on the other end of the bridge. The address comes from the connect
// event; the name arrives with the daemon's hello (Android rotates the
// address underneath the connection, a name does not). Fixed buffers, not
// String: the BLE callback and the ui run on different cores, and a String's
// heap can tear under that.
static char ble_peer_addr[18] = "";
static char ble_peer_name[32] = "";
// Connected-link RSSI: the watch queries NimBLE's live connection RSSI and
// reports it as a ble_rssi message, so the house can range a connected board
// that is no longer advertising.
static volatile uint16_t ble_conn_handle = 0;
static volatile bool ble_conn_handle_ok = false;
static uint32_t ble_rssi_last_req = 0;
#define BLE_RSSI_INTERVAL_MS 15000UL

// The phone can only hear a notify once it has written the notification
// descriptor (its CCCD). The bridge subscribes a beat after the link comes up,
// and a tap pressed in that gap used to look sent and vanish; this flag makes
// the watch queue it instead (see ble_link_ready).
static volatile bool ble_notify_ready = false;

// Every write to the phone must pass this. ble_radio_up is the radio's own
// state; deinit() deletes the server and its characteristics, so after a sleep
// teardown deviceConnected and pTxCharacteristic alone can lie (stale true /
// dangling) until the next bring-up - a steps push in that window wrote into
// freed memory, the StoreProhibited panic on the first wrist raise after a
// walk's minute's worth of steps. The subscription flag covers the other
// half: a notify before the phone subscribes is dropped without an error.
