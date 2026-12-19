#include <freertos/stream_buffer.h>

// The house version this image was built from. scripts/fw_version.py passes it
// from the checkout's VERSION; the fallback keeps an IDE build compiling.
#ifndef JAWN_FW_VERSION
#define JAWN_FW_VERSION "unknown"
#endif

// Bulk files (recordings, voice clips, chimes, the speaker tone) go to the SD
// card when one is mounted and to FFat otherwise. Config and the boot report
// always stay on FFat: they must be readable before the SD is mounted.
static bool sdReady = false;
static fs::FS *store = &FFat;
// FatFS and SDFS expose freeBytes() themselves, not through the FS base class.
static uint32_t store_free_bytes() {
  return sdReady ? (uint32_t)(SD.totalBytes() - SD.usedBytes()) : FFat.freeBytes();
}

// The file helpers at the bottom of this sketch; PlatformIO's .ino preprocessor
// does not inject prototypes for them, the Arduino IDE does.
void writeFile(fs::FS &fs, const char * path, const char * message);
String readFile(fs::FS &fs, const char * path);
void appendFile(fs::FS &fs, const char * path, const char * message);
void createDir(fs::FS &fs, const char * path);
void listDir(fs::FS &fs, const char * dirname, uint8_t levels);
void deleteFile(fs::FS &fs, const char * path);
void https_download(fs::FS &fs, String url, String filename);
// The guarded HTTPS GET lives in jt_07, after this part: declare it here so the
// parts before it (setup, these helpers, the core-0 worker) can call it.
String https_request(String url);
bool sd_tester();
// the deck's serial logger (defined near the bottom); the BLE callbacks run
// before its definition
static void deckLog(const char *fmt, ...);
// defined next to setupMicrophoneI2S() at the bottom, used by the boot rate
// check in setup()
extern i2s_chan_handle_t mic_rx_handle;
// prints a file as base64 over the usb serial, for pulling a recording off the
// deck without wifi (see the "JAWNDUMP" line handling in loop())
static void serialDumpFile(String name);
// the chirp link (jt_14): a WAV the house generates is uploaded over the usb
// console and played, so the deck can send a frame it did not record.
static bool chirpLoadActive();
static void chirpLoadStart(String path);
static void chirpLoadWrite(String line);
static void chirpLoadEnd();
static void chirpPlay(String path);
static void chirp_play_pcm(const char *path, uint32_t rate);
// the chirp sender (jt_15): the host packs the frame and sends one hex digit per
// symbol, so a frame crosses the console as ~90 bytes, not a PCM file.
static void chirpSymbols(uint32_t tone_ms, uint32_t gap_ms, const String &hex);
// ESP-NOW peer mesh (jt_20): shared JWNP ping/pong between the deck and watch.
// setup() starts it, loop() ticks it, the console can query/ping/toggle.
void espnow_setup();
void espnow_loop();
void espnow_send_ping();
void espnow_status();
void espnow_set_enabled(bool on);
void espnow_status_json(JSONVar &g);
// the room bench (jt_08): "JAWNROOM [key] [0|1]" flips a face and redraws it the
// way a push does, over the usb console
static void serialRoomFlip(String args);
// the LoRa bench (jt_18): readRadio() counts what it heard, and loop() drives a
// ping run; both are defined after those callers in the concatenated sketch
void loraBenchRx(unsigned len, float rssi, float snr);
void loraBenchTick();
// starts a recording from the host ("JAWNREC <seconds>") and writes one codec
// register ("JAWNREG <reg> <value>", hex)
static void serialRecordStart(uint32_t seconds, uint32_t rate);
static void serialRegWrite(String args);
static void serialSlotSet(String args);
// the live Studio uplink (jt_17): the capture task starts it before the
// microphone and hands it the mono frames as they are captured
static bool audio_uplink_start(void);
static void audio_uplink_finish(void);
static void audio_uplink_push(const int16_t *samples, size_t count);
// Diagnostic mode (Set -> System -> Diag): persist why each boot happened so a
// crash that ran with no USB host is readable on the next boot.
static void diag_toggle(lv_event_t *e);
static void diagRecordBoot();
static void diagDump();

// the raw radio settings and GPS settings (jt_02/jt_04) are applied from the
// Now Me handlers in jt_03/jt_05 and from the loop
static void loraApply();
static bool loraQueuePayload(const String& payload);
static void loraService();
// the long-chat transport (jt_19): a broadcast over the single-frame cap is
// split here, and a reassembled message re-enters the packet handler in jt_06
static bool loraLongSend(const String& payload);
static bool loraLongHandle(JSONVar& js);
static void loraLongService();
static void loraDispatchPacket(const String& str);
static void gpsApply();

static const uint16_t screenWidth  = 320;
static const uint16_t screenHeight = 240;
#define DEFAULT_COLOR               (lv_color_make(252, 218, 72))
#define MIC_I2S_SAMPLE_RATE         16000
#define MIC_I2S_BITS_PER_SAMPLE     16
#define MIC_I2S_PORT                I2S_NUM_1
#define SPK_I2S_PORT                I2S_NUM_0
// The capture task's rate. The production path is 16 kHz; a chirp test can
// raise it to 48 kHz for one recording and restore it afterwards.
uint32_t mic_capture_rate = MIC_I2S_SAMPLE_RATE;
// the ES7210's four mics arrive as one TDM frame of four 16 bit slots
#define MIC_TDM_SLOTS               4
#define MIC_TDM_FRAMES              512      // frames per read
#define MIC_TDM_BUFFER_BYTES        (MIC_TDM_FRAMES * MIC_TDM_SLOTS * 2)
#define LVGL_BUFFER_SIZE            (TFT_HEIGHT * 40 * sizeof(lv_color_t))
// The loop times itself (jt_05) and names the slow section; these carry the part
// that is not visible from the loop: how much of the panel the passed flush
// pushed, and how long the SPI transfer took. Zeroed at the top of every pass.
static uint32_t dispFlushUs = 0;   // time inside disp_flush() this pass
static uint32_t dispFlushPx = 0;   // pixels pushed to the panel this pass
static uint32_t roomBuildUs = 0;   // time spent rebuilding the room's widgets this pass

// A cheap FNV-1a over a payload: room pushes arrive every couple of seconds and
// most of them say what the screen already shows, so the deck compares rather
// than repaints. Not a checksum for anything but equality.
static uint32_t deck_hash(const String &s) {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < s.length(); i++) {
    h ^= (uint8_t)s[i];
    h *= 16777619u;
  }
  return h;
}
// the payload the panel was last built from: an identical push is dropped
static uint32_t roomPayloadHash = 0;
// a push landed while the panel slept, so the wake has to build the room
static bool room_dirty = false;
// what the page on screen was built for: a push that changes only button faces
// is applied to those widgets instead of rebuilding the room (jt_08)
static int roomDrawnPage = 0;
static int roomDrawnCount = 0;
static uint32_t roomDrawnMeta = 0;
// the page's pending-action LED and its count, so a push can move them without
// rebuilding the room around them
static lv_obj_t *room_meta_led = nullptr;
static lv_obj_t *room_meta_label = nullptr;
// why the last push could not be applied as faces (the bench prints it)
static const char *roomRefuse = "";


WebServer server(3000);
long offset;
static bool webserver_enabled;// = true;
static bool wifi_ap_enabled = false;
static bool wifi_enabled = false;
// set by the {type:'wifi'} BLE message: the panel hands a device that has never
// joined a network its credentials, and loop() joins (wifi_server blocks)
static volatile bool wifi_join_requested = false;
// Set with that push (or an HTTP /wifi_update): the join it triggers is saved
// once wifi_server() reaches WL_CONNECTED. The BLE callback must not touch
// flash; the UI core, where wifi_server() runs, may.
static volatile bool wifi_save_pending = false;
// Diagnostic mode: a crash in an unplugged light sleep has no console, so the
// boot record is written to FFat instead. The Set room's Diag toggle drives it.
static bool diagMode = false;
#define DIAG_PATH "/diag.txt"
#define DIAG_MAX_BYTES 6000
// set by the /now_me web route: applying Now Me drives LVGL, which must not run
// inside the web handler (it nests the TLS client in the HTTP server's stack and
// reboots the deck). loop() draws; the room fetch the redraw needs goes to the
// core-0 network worker (jt_04), so a slow house cannot hold the panel.
static volatile bool now_me_requested = false;
// Voice activation (the panel's voice_trigger setting): loop() keeps a listener
// armed for anything voice_models_has() knows, and stands aside while a manual
// record or playback owns the microphone. The listener itself lives with the
// voice code further down; these are read by loop(), configRestore() and the
// /now_me route.
static bool voiceCaptureEnabled = false;
static String voice_trigger = "off";
static String voice_floor = "auto";
// Now Me's live Studio uplink (docs/studio-audio-roadmap.md P4): the master's
// UDP address, the plan index whose stream this deck claims and the house
// audio session key. Empty/negative means no uplink and the deck records
// locally. The key is a house audio key, not the pairing token, and is never
// printed.
static String audio_uplink = "";
static int audio_stream = -1;
static String audio_key = "";
// the room's own frame RMS, learned while nothing is captured: what the 'auto'
// end-of-speech floor stands on
static uint32_t voice_ambient_rms = 0;
// the run request (cleared to stop the listener) and the task's liveness, which
// loop() keys the start on so a stopping listener and a starting one never
// overlap on the one microphone
static volatile bool voiceListening = false;
static volatile bool voiceTaskAlive = false;
// True from the moment speech commits to a clip until that clip has been shipped
// (or dropped). loop() holds the screen awake on it - a doze part-way through a
// spoken statement changes the panel and writes the config, and both stall the
// microphone - and draws the orange ring the watch shows while it is listening.
static volatile bool voiceRecording = false;
// True from the first frame the model reads (the wake phrase, in wake mode) until
// the utterance closes. It is what lights the panel and draws the ring: the
// capture itself commits a few frames later, and a person who just said the wake
// word should see an answer at once - especially with the screen asleep.
static volatile bool voiceHeard = false;
// When the listener's own acknowledgment beep is playing (a millis deadline). The
// listener reads the microphone through it: the beep is on the speaker bus, so it
// is not the manual-record/playback case that guard exists for.
static volatile uint32_t voiceAckUntil = 0;
// True from a shipped clip until the Guide's answer arrives: loop() holds the
// screen awake on it - a prompt is not answered in a few seconds, and the person
// is waiting on the words - then restarts the idle timer. A reply that never
// comes gives up after a long wait (see loop()).
static volatile bool voiceAwaitingReply = false;
static volatile uint32_t voiceAwaitingSince = 0;
// The house acks a shipped clip twice over: voice_recv the moment it arrives
// whole (Ble2.pm on BLE reassembly, watch.pl on the WiFi POST -- both routed
// to this deck's edt/chip over the BLE bridge) and voice_done once it is
// transcribed. jt_05's dispatch sets this on either; the ship-retry in jt_14
// holds the clip until it matches, exactly as the watch holds its file until
// voice_acked_ts matches (jw_05/jw_09).
static volatile long deck_voice_acked_ts = -1;
// The Guide's answer, shown on the deck's own screen: the words arrive as a
// {type:'say'} message, are drawn on the top layer, and are faded by loop() after
// SAY_TEXT_MS. Declared up here because loop() reads them; the label is built in
// say_label_show with the rest of the voice code.
#define SAY_TEXT_MS 30000
static lv_obj_t *say_label;
static uint32_t say_shown_at = 0;
// WiFi audio reply: the server sends {type:'say_audio_ready'} with a one-shot
// URL; a task downloads it and loop() plays the WAV.
static volatile bool sayFetchPending = false;
static volatile bool sayFetchRunning = false;
static String* sayFetchReq = nullptr;
// One persistent worker owns the HTTPS fetch: the deck's fragmented internal
// heap cannot reliably start a fresh 12 KB task per reply, so the worker is
// created once at boot and waits for a URL here.
static QueueHandle_t sayFetchQueue = nullptr;
static bool sayFetchWorkerOk = false;
static void sayFetchWorker(void *pv);
static volatile bool sayWifiReady = false;
static volatile bool sayWifiPlaying = false;
// The Guide's spoken answer, streamed as BLE say_audio parts. The parts go into
// a PSRAM stream buffer while a playback task drains it into the speaker; the
// Audio library has no raw-PCM input, so that task releases it for the duration
// and drives I2S itself. The bounds are the watch's: 0.75 s of preload, 2 s at
// most, and 4 s of quiet before a stream is called stalled.
#define SAY_STREAM_MIN_BYTES 16384
#define SAY_STREAM_MAX_BYTES 1048576
#define SAY_STREAM_STALL_MS 4000
#define SAY_PRELOAD_MIN 12000
#define SAY_PRELOAD_MAX 32768
static StreamBufferHandle_t say_stream = nullptr;
static uint32_t say_stream_cap = 0;
static volatile bool say_stream_last = false;
static volatile bool say_stream_dead = false;
static volatile bool say_stream_active = false;
static volatile bool say_stream_started = false;
// Reply-stream interruption (packet fw-playback-retry, the watch's jw_01
// pair): say_audio_add bumps the generation on every seq-0 part and hands it
// to the playback task it creates. A task whose generation no longer matches
// stops at its next poll/chunk and leaves the stream state to the producer.
// say_playback_active is set by the starter before creation and cleared LAST
// by the task at every exit, so the producer (loop(), in say_audio_add) can
// wait bounded for the old task to be fully out before resetting the buffer.
static volatile uint32_t say_stream_gen = 0;
static volatile bool say_playback_active = false;
static volatile uint32_t say_stream_rate = 8000;
static volatile uint32_t say_stream_at = 0;
static volatile uint32_t say_stream_preload = SAY_PRELOAD_MIN;
// The playback task cannot destroy the Audio object while loop() is inside
// audio.loop(), so it asks and loop() (the only other core-1 caller) takes it
// down at a safe point, then says so.
static volatile bool say_release_requested = false;
static volatile bool say_audio_released = false;
static volatile uint32_t say_release_ms = 0;
// defined with the voice playback in jt_15; loop() takes the Audio object down
static void deck_audio_release();
// a manual recording is in flight (declared here because loop() reads it; the
// recording code at the bottom owns it)
static volatile bool isRecording = false;
// The Rec hold and the Com push-to-talk, the watch's clock-row pair carried to the
// deck's voice row. The capture task snapshots these at start, so a later press
// cannot retag or overwrite a clip that is still finishing (the watch's
// rec_clip_* trio): which button started it, the clip it writes, and its stamp.
// comRecording is the watch's flag too: loop() holds the screen awake and wears
// the orange ring while it is set. A Rec memo is a capture of its own, recognised
// by isRecording && deck_capture_note, so the same ring can turn teal.
static volatile bool deck_capture_note = true;
static volatile long deck_capture_ts = 0;
static String deck_capture_wav = "";
static volatile bool comRecording = false;
// Which mode the finished manual clip ships as: "note" for Rec, "command" for
// Com. Set by the capture task (not read from the live button) so a later press
// cannot change a clip that is already on its way. deck_ship_ts is the manual
// clip's own stamp, separate from deck_voice_ts (the listener's) so a listener
// capture that commits after Rec/Com is released cannot hand this ship task the
// wrong timestamp.
static volatile bool deck_voice_note = true;
static volatile long deck_ship_ts = 0;
// The room row's buttons, compared by the shared hold handler.
static lv_obj_t *recbtn1 = nullptr;
static lv_obj_t *combtn = nullptr;
// the streamed reply's playback task owns the speaker (the watch's flag; loop()
// and the listener stand aside for any playback)
static volatile bool isPlaying = false;
// Bluetooth (Nordic UART Service), ported from the watch. A saved config that
// says "on" only sets btStartPending: bringing the stack up inside setup()
// panicked the watch, and loop() starts it once the boot has settled.
static bool bt_enabled = false;
static bool btStartPending = false;
// The radio's real state. bt_enabled is the *preference* (what configSave
// writes and the net room button shows); it can be true while a start is still
// pending, so the start/stop guards must not key off it or the radio never
// comes up.
static bool ble_radio_up = false;
String tauth_remote_enabled = "off";
#define DEFAULT_SCREEN_TIMEOUT                  20*1000

// ---- bluetooth: the watch's Nordic UART Service --------------------------
#define SERVICE_UUID           "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
#define CHARACTERISTIC_UUID_RX "6e400002-b5a3-f393-e0a9-e50e24dcca9e"
#define CHARACTERISTIC_UUID_TX "6e400003-b5a3-f393-e0a9-e50e24dcca9e"
BLEServer *pServer = NULL;
BLECharacteristic *pTxCharacteristic = NULL;
bool deviceConnected = false;
QueueHandle_t bleIncomingQueue = NULL;
// when the bridge last showed up; loop() uses it to ask for missed state
volatile uint32_t ble_connected_at = 0;
// the central the bridge attached: its address, and its name once the daemon says
// hello. The net room's BT line (ip_writer) shows one or the other.
static char ble_peer_addr[18] = "";
static char ble_peer_name[32] = "";
// Connected-link RSSI: the deck queries NimBLE's live connection RSSI and
// reports it as a ble_rssi message so a connected board can still be ranged.
static volatile uint16_t ble_conn_handle = 0;
static volatile bool ble_conn_handle_ok = false;
static uint32_t ble_rssi_last_req = 0;
#define BLE_RSSI_INTERVAL_MS 15000UL
String chip_id_maker();

// The bridge daemon frames a payload that does not fit one write as
// "<i>/<n>:" + chunk (i is 0-based). A write with no such prefix is a whole
// message -- an older daemon, or a manual write -- and passes straight through.
static bool ble_frame_split(const String &in, int &index, int &total, String &body) {
  int slash = in.indexOf('/');
  if (slash <= 0) {
    return false;
  }
  int colon = in.indexOf(':', slash);
  if (colon <= slash + 1) {
    return false;
  }
  for (int i = 0; i < slash; i++) {
    if (!isDigit(in[i])) return false;
  }
  for (int i = slash + 1; i < colon; i++) {
    if (!isDigit(in[i])) return false;
  }
  index = in.substring(0, slash).toInt();
  total = in.substring(slash + 1, colon).toInt();
  if (total <= 0 || index < 0 || index >= total) {
    return false;
  }
  body = in.substring(colon + 1);
  return true;
}

// reassembly state for a framed daemon write; the BLE task owns it
static String ble_rx_buffer;
static int ble_rx_next = 0;
static uint32_t ble_rx_last = 0;

static void queue_ble_message(String &message) {
  if (bleIncomingQueue == NULL) {
    return;
  }
  // the buffer is handed over, not copied: the room push is ~25 KB and three
  // live strings of it is what the watch could not afford (2026-10-09). The
  // String is left empty.
  String* msgPtr = new String();
  *msgPtr = std::move(message);
  if (xQueueSend(bleIncomingQueue, &msgPtr, 0) != pdPASS) {
    delete msgPtr;
    deckLog("[bt] queue full, message dropped");
  }
}

// A send needs the radio up AND the central subscribed to the TX characteristic:
// notify() into an unsubscribed link lands nowhere, and a board that talks before
// the phone is listening reads as dead. The descriptor write sets it (MyTxCallbacks).
static volatile bool ble_notify_ready = false;
static inline bool ble_link_ready() {
  return ble_radio_up && deviceConnected && ble_notify_ready && pTxCharacteristic != nullptr;
}

// Send a payload over the Nordic UART TX characteristic as one or more framed
// notifies. A central that negotiates a small MTU (Android leaves it at the BLE
// floor, 23) carries only MTU-3 = 20 bytes per notification, and a longer value
// set on the characteristic is silently truncated there -- which is exactly what
// lost a tap (a ~450 byte envelope) at the first hop. Split it into "<i>/<n>:"
// parts the bridge reassembles. With a big MTU (the desktop's 512) a small
// message stays a single part.
static void ble_notify_payload(const String &payload, uint16_t pace_ms = 8) {
  if (!ble_link_ready()) {
    return;
  }
  uint16_t mtu = 23;
  if (pServer) {
    uint16_t m = pServer->getPeerMTU(pServer->getConnId());
    if (m >= 23) { mtu = m; }
  }
  int frame = (int)mtu - 3;      // the notify payload limit
  int budget = frame - 8;        // room for the "<i>/<n>:" prefix
  if (budget < 1) { budget = 1; }
  int len = (int)payload.length();
  int total = (len + budget - 1) / budget;
  if (total < 1) { total = 1; }
  for (int i = 0; i < total; i++) {
    int from = i * budget;
    int to = from + budget;
    if (to > len) { to = len; }
    String part = String(i) + "/" + String(total) + ":";
    part += payload.substring(from, to);
    pTxCharacteristic->setValue((uint8_t *)part.c_str(), part.length());
    pTxCharacteristic->notify();
    delay(pace_ms);            // pace the parts; a flat burst outruns the link
  }
}

// small outbound message over the Nordic UART TX characteristic; used for the
// bridge requests (state_request / room_request) from either core
static void ble_send(JSONVar message) {
  if (!ble_link_ready()) {
    return;
  }
  ble_notify_payload(JSON.stringify(message));
}

static void ble_peer_grab(uint8_t *b) {
  snprintf(ble_peer_addr, sizeof(ble_peer_addr), "%02x:%02x:%02x:%02x:%02x:%02x",
           b[0], b[1], b[2], b[3], b[4], b[5]);
  ble_peer_name[0] = '\0';     // until the daemon says hello
}

static void ble_rssi_tick() {
  if (!ble_link_ready() || !ble_conn_handle_ok) { return; }
  uint32_t now = millis();
  if (ble_rssi_last_req && (now - ble_rssi_last_req) < BLE_RSSI_INTERVAL_MS) { return; }
  ble_rssi_last_req = now;
  int8_t rssi = 0;
  int rc = ble_gap_conn_rssi((uint16_t)ble_conn_handle, &rssi);
  if (rc != 0 || rssi < -127 || rssi >= 127) { return; }
  JSONVar msg = JSON.parse("{}");
  msg["type"] = "ble_rssi";
  msg["chip_id"] = chip_id_maker();
  msg["edt"] = "teletype";
  msg["rssi"] = (int)rssi;
  msg["version"] = JAWN_FW_VERSION;
  ble_send(msg);
}

class MyServerCallbacks: public BLEServerCallbacks {
  void onConnect(BLEServer* pServer) {
    deviceConnected = true;
    ble_notify_ready = false;   // until the central subscribes to the TX characteristic
    ble_connected_at = millis();
    ble_conn_handle = (uint16_t)pServer->getConnId();
    ble_conn_handle_ok = true;
    ble_rssi_last_req = 0;
    // the address comes straight from the host: this callback always runs, where
    // the address-carrying overload of the pair sits behind a config macro the
    // sketch's compile unit does not reliably see
    struct ble_gap_conn_desc conn_desc;
    if (ble_gap_conn_find((uint16_t)pServer->getConnId(), &conn_desc) == 0) {
      uint8_t *b = conn_desc.peer_id_addr.val;
      bool zero = true;
      for (int i = 0; i < 6; i++) {
        if (b[i] != 0) { zero = false; break; }
      }
      if (zero) {
        b = conn_desc.peer_ota_addr.val;   // no identity without bonding
      }
      ble_peer_grab(b);
    }
    deckLog("[bt] central attached: %s", ble_peer_addr);
  };
  void onDisconnect(BLEServer* pServer) {
    deviceConnected = false;
    ble_notify_ready = false;
    ble_connected_at = 0;
    ble_peer_addr[0] = '\0';
    ble_peer_name[0] = '\0';
    ble_conn_handle_ok = false;
    ble_conn_handle = 0;
    // Bluedroid stops advertising when a central attaches and never resumes
    // it on its own: without this the phone cannot come back after a drop
    // until the deck is rebooted or the radio toggled
    pServer->startAdvertising();
  }
};
static MyServerCallbacks ble_server_callbacks;

// The phone subscribes by writing the notification descriptor; until it does,
// notify() has nowhere to land. Bluedroid reports that write here.
class MyTxCallbacks: public BLECharacteristicCallbacks {
  void onSubscribe(BLECharacteristic *pCharacteristic, ble_gap_conn_desc *desc, uint16_t subValue) {
    ble_notify_ready = (subValue != 0);
    deckLog("[bt] notify %s", subValue ? "on" : "off");
  }
};
static MyTxCallbacks ble_tx_callbacks;

// A large bridge payload (the ~25 KB room push) arrives zlib-compressed: a 0x1e
// byte marks it, then the zlib stream. Inflate it back to the JSON the rest of
// the path expects; the inflater is the ESP32 ROM's miniz, nothing vendored.
#define BLE_ZLIB_MARK 0x1e
static String ble_inflate_if_zlib(const String &in) {
  if (in.length() < 2 || (uint8_t)in[0] != BLE_ZLIB_MARK) { return in; }
  static const size_t cap = 48 * 1024;   // a room push inflates to ~25 KB
  uint8_t *out = (uint8_t *)ps_malloc(cap);   // PSRAM: keep the 48 KB scratch out of internal RAM
  if (!out) { out = (uint8_t *)malloc(cap); }
  if (!out) { deckLog("[bt] inflate: no room"); return in; }
  // tinfl's state is ~11 KB; keep it in PSRAM so the inflate costs no stack
  tinfl_decompressor *dec = (tinfl_decompressor *)ps_malloc(sizeof(tinfl_decompressor));
  if (!dec) { free(out); deckLog("[bt] inflate: no state"); return in; }
  tinfl_init(dec);
  size_t in_bytes = in.length() - 1;
  size_t out_bytes = cap;
  tinfl_status st = tinfl_decompress(dec, (const mz_uint8 *)in.c_str() + 1, &in_bytes,
                                     out, out, &out_bytes,
                                     TINFL_FLAG_PARSE_ZLIB_HEADER |
                                     TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF);
  free(dec);
  if (st != TINFL_STATUS_DONE) {
    deckLog("[bt] inflate failed (%d)", (int)st);
    free(out);
    return in;   // hand the raw bytes on; the parse fails loudly, not a crash
  }
  String s((const char *)out, (unsigned int)out_bytes);
  free(out);
  return s;
}

// One BLE write as it arrives: a whole message, or one chunk of a framed one.
// Runs on the BLE stack's own task, whose stack is small -- nothing here may
// log (the watch measured 1.9 KB of headroom at this point, 2026-10-09, and a
// vfprintf wants more); the reporting lives where the pushed message lands.
static void ble_frame_ingest(const String &rawInput) {
  if (rawInput.length() == 0) {
    return;
  }
  int index = 0, total = 0;
  String body;
  if (ble_frame_split(rawInput, index, total, body)) {
    // a fresh message, a gap, or a long pause restarts the buffer
    if (index == 0 || ble_rx_next != index || millis() - ble_rx_last > 5000) {
      ble_rx_buffer = "";
      // one allocation for the whole message: growing it a chunk at a time
      // fragmented the heap the payload then needed in one block
      ble_rx_buffer.reserve((unsigned int)body.length() * (unsigned int)total + 64);
      ble_rx_next = 0;
    }
    ble_rx_buffer += body;
    ble_rx_last = millis();
    ble_rx_next = index + 1;
    if (ble_rx_buffer.length() > 65536) {
      ble_rx_buffer = "";
      ble_rx_next = 0;
      return;
    }
    if (ble_rx_next >= total) {
      queue_ble_message(ble_rx_buffer);
      ble_rx_buffer = "";
      ble_rx_next = 0;
    }
  }
  else {
    String whole = rawInput;   // an unframed message (a manual write, an older daemon)
    queue_ble_message(whole);
  }
}

class MyCallbacks: public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *pCharacteristic) {
    // A chunk can be binary: a compressed payload arrives as zlib bytes, and
    // c_str() stops at the first NUL - which truncated every compressed part and
    // made the inflate fail on a mangled stream (jw.ino's note; the deck kept the
    // old one-arg form, so the room/now_me push never inflated). Copy the length.
    auto value = pCharacteristic->getValue();
    String rawInput(value.c_str(), (unsigned int)value.length());
    ble_frame_ingest(rawInput);
  }
};
// Which TDM slot the microphone shows up in. The startup dump prints all four,
// and "JAWNSLOT <n>" can change it over the usb serial. On this board the
// microphone is on MIC1 (slot 0, with a mirror image on MIC3/slot 1).
static int mic_mono_slot = 0;
// 1 = mono from mic_mono_slot, 4 = all four TDM slots interleaved into the file
// ("JAWNCH 4"), for finding which channel a board's microphone is wired to
static int mic_channels = 1;
uint8_t currentBrightness = 30;
uint8_t lastBrightness = 30;
int tempBrightness;
static bool screenAsleep = false;
String wifi_update;
JSONVar wigi;

#define IP_FORWARD 1
String roller_ball_direction;
int rb_count = 0;
int touching = 0;
String name = "LilyGo T-Deck Pro";
String ssid = name;
String base_ssid = ssid;
String password = "president";
String base_password = password;
String ap_ssid = ssid;
String base_ap_ssid = ap_ssid;
String ap_password = password;
String base_ap_password = ap_password;
int tauth_watch = 0;
int tauth_count = 0;
int b1_toggle, b2_toggle, b3_toggle, b4_toggle, b5_toggle, b6_toggle, b7_toggle, b8_toggle = 0;
// Room buttons by their house-wide button number, for press feedback. A failed
// relay flashes red, an every-machine command that reached every machine
// flashes green, both for two seconds; jawn_loop() paints them.
#define ROOM_BUTTON_SLOTS 64
static lv_obj_t *room_button_obj[ROOM_BUTTON_SLOTS] = {0};
static volatile int button_face_key = 0;
static volatile bool button_face_dirty = false;
static volatile int button_flash_key = 0;
static volatile uint32_t button_flash_colour = 0;
static volatile uint32_t button_flash_until = 0;
static void button_feedback_tick();
static void button_flash_from_result(int key, JSONVar result);
int last_x, last_y = 0;
int room = 1;
int room_count = 1;
int room_max = 8;
int auth_watch = 0;
int auth_count = 0;
int ws_mouse_to_send = 0;
static RTC_DATA_ATTR int fontSize = 4;
String fontSelect = "";
JSONVar authorization_json;
String authorization;
bool ota_refused = false;
String homebase;
String homebaseIP;
String thomebaseIP;
// The address Now Me handed this deck is the preferred machine; the active
// addresses below may move to another House machine when it stops answering.
static String homebase_preferredIP;
static String thomebase_preferredIP;
static String twshomebase_preferredIP;
// House machines this deck can fail over to (Now Me carries the LAN list;
// mDNS refreshes it). Kept separate from the saved Now Me profiles: the same
// authorization pair is valid on any machine that has synced the record.
#define HOUSE_MAX 8
struct HouseNode { String host; int arm; int coms; int bestow; };
static HouseNode house_nodes[HOUSE_MAX];
static int house_node_count = 0;
static volatile int house_switch_req = -1;
static uint32_t house_last_scan = 0;
// The worker is created only while it has work: the preferred machine answering
// normally means its stack is better left to the UI and voice heap.
static TaskHandle_t house_task_handle = NULL;
static void house_maintain();
static void house_task(void *pvParameters);
static void house_learn_json(const String &js);
static void house_add(const String &host, int arm, int coms, int bestow);
static void house_remember_preferred();
// A homebase that is unreachable - or a link that is not up yet, which is exactly
// what a now_me push arrives into right after the deck joins - turns every
// request into a TLS connect, and hammering it asserts inside lwip's thread/mbox
// setup and reboots the deck (jw.ino documents the same). Back off after a
// failure so a press falls back instead of retrying at once.
static uint32_t homebase_down_until = 0;
String twshomebaseIP;
String homebaseIPArray[10];
String before_me = "";
bool buttoned_before = false;
String computer_name = "";
String chat_room;
String returner;
String community_room;
String club_room;
String team_room;
String project_room;
String account_room;
String person_room;
String contact_room;
bool loraChatBroadcaster = true;
bool loraChatReceiver = true;
String mouse_move_relative = "off";
// Sleep mode (Set room -> System -> Sleep): once the panel's idle timeout has
// passed, stop the radios and the CPU instead of only darkening the screen. It
// wakes on a touch, a key or a move of the trackball. The preference is saved
// with the rest of the config.
static bool lightSleep = false;
// Input caught by the sleep poll and handed back to LVGL's own readers: the
// physical key/tap is usually over by the time the screen is back up.
static char deck_pending_key = 0;
static bool deck_wake_touch_pending = false;
static int16_t deck_wake_touch_x = 0;
static int16_t deck_wake_touch_y = 0;
static bool wifi_restore_pending = false;
// Flag used for acceleration interrupt status
static bool sportsIrq = false;
// Flag used to indicate whether recording is enabled
static bool recordFlag = false;
// Flag used for PMU interrupt trigger status
static bool pmuIrq = false;

char *bufgwIP = new char[40]();
char *bufIP = new char[40]();
char *bufapIP = new char[40]();
char *bufapgwIP = new char[40]();
IPAddress apIP;
String jw_room = "gate";
// The Pen page's target: "guide" sends the typed line to the Guide (its answer
// comes back in the HTTP reply), "pen" keeps it in a Pen conversation.
// pen_room_uuid picks that conversation; empty means the house's default.
String pen_target = "pen";
String pen_room_uuid = "";
String troom = "head";
uint32_t buttonMillis = millis();
uint32_t lastMillis;
uint32_t wsLastMillis;
uint32_t touchLastMillis;
char bufsec[64];
char bufdate[64];
char buftime[64];
static RTC_DATA_ATTR int brightnessLevel = 7;
int vibrateLevel = 50;
int volumeLevel = 5;
Audio audio;
// set when setPinout() succeeded; the streamed reply releases and rebuilds the
// object, and a failed boot must not be destructed twice
static bool deck_audio_ready = false;
void lowPowerEnergyHandler();

#define TOUCH_MODULES_GT911
#include "TouchLib.h"
#include "utilities.h"

// Battery: the T-Deck puts the pack voltage on BOARD_BAT_ADC through a 1:1
// divider. Seven samples, median, doubled - the read LilyGoLib's deck support
// uses - then the same curve to percent, so the deck's number agrees with the
// library's. Cached for ten seconds: the clock redraws every second.
static int deck_battery_percent_cached = -1;
static uint32_t deck_battery_read_at = 0;

static float deck_battery_voltage() {
  const int n = 7;
  uint32_t s[n];
  for (int i = 0; i < n; i++) {
    s[i] = analogReadMilliVolts(BOARD_BAT_ADC);
    delayMicroseconds(200);
  }
  for (int i = 1; i < n; i++) {
    uint32_t v = s[i];
    int j = i - 1;
    while (j >= 0 && s[j] > v) { s[j + 1] = s[j]; j--; }
    s[j + 1] = v;
  }
  return (float)s[n / 2] * 2.0f;
}

static int deck_battery_percent() {
  uint32_t now = millis();
  if (deck_battery_percent_cached >= 0 && now - deck_battery_read_at < 10000) {
    return deck_battery_percent_cached;
  }
  deck_battery_read_at = now;
  static const int mv[] = {3300, 3500, 3600, 3700, 3750, 3800, 3850, 3900, 3950, 4000, 4100, 4200};
  static const int pc[] = {0, 5, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100};
  float v = deck_battery_voltage();
  int pct = 100;
  if (v <= mv[0]) {
    pct = 0;
  }
  else {
    for (int i = 1; i < 12; i++) {
      if (v <= mv[i]) {
        pct = pc[i - 1] + (int)((v - mv[i - 1]) * (pc[i] - pc[i - 1]) / (mv[i] - mv[i - 1]));
        break;
      }
    }
  }
  deck_battery_percent_cached = pct;
  return pct;
}


#if TFT_DC !=  BOARD_TFT_DC || TFT_CS !=  BOARD_TFT_CS || TFT_MOSI !=  BOARD_SPI_MOSI || TFT_SCLK !=  BOARD_SPI_SCK
#error "Not using the already configured T-Deck file, please remove <Arduino/libraries/TFT_eSPI> and replace with <lib/TFT_eSPI>, please do not click the upgrade library button when opening sketches in ArduinoIDE versions 2.0 and above, otherwise the original configuration file will be replaced !!!"
#error "Not using the already configured T-Deck file, please remove <Arduino/libraries/TFT_eSPI> and replace with <lib/TFT_eSPI>, please do not click the upgrade library button when opening sketches in ArduinoIDE versions 2.0 and above, otherwise the original configuration file will be replaced !!!"
#error "Not using the already configured T-Deck file, please remove <Arduino/libraries/TFT_eSPI> and replace with <lib/TFT_eSPI>, please do not click the upgrade library button when opening sketches in ArduinoIDE versions 2.0 and above, otherwise the original configuration file will be replaced !!!"
#endif

TouchLib *touch = NULL;

TFT_eSPI tft;
ESP32Time rtc;
using namespace websockets;
// The deck dials the manager by LAN IP. The house-CA peer leaf the listener
// presents carries that address in its SAN, so ordinary verification succeeds;
// this client pins the house CA. The Now Me authorization token is still the
// secret - TLS protects it (and the injected keystrokes) in flight.
class HouseCaDeckTcpClient : public websockets::network::SecuredEsp32TcpClient {
 public:
  HouseCaDeckTcpClient() {
    client.setCACert(HOUSE_CA_PEM);
    // A dead House machine must not hold the UI: the default TLS handshake
    // timeout is tens of seconds and tauth_connect() runs on the loop. The TCP
    // connect has its own 30 s default, which is what made a boot with an
    // absent homebase take half a minute; cap both.
    client.setHandshakeTimeout(3);
    client.setConnectionTimeout(2000);
  }
};
WebsocketsClient wsclient(std::make_shared<HouseCaDeckTcpClient>());
WiFiClientSecure *connexion = new WiFiClientSecure;
HTTPClient https;
bool ws_connected = 0;
// configRestore() asks for the control socket; loop() makes the dial once the
// screen is up, so a slow or dead homebase never delays the boot.
static bool tauth_connect_pending = false;
// A Now Me push asks for the socket while the person is using the deck. The dial
// spends the connect and TLS timeout (2 s + 3 s, HouseCaDeckTcpClient) on the
// loop, so it waits for the dark panel like the retry does. An explicit choice
// (the remote input button, configRestore) leaves this false and dials at once.
static bool tauth_connect_dark_only = false;
void wsMessageCallback(WebsocketsMessage message) {
  //    Serial.print("Got Message: ");
  //    Serial.println(message.data());
}
void wsEventCallback(WebsocketsEvent event, String data) {
  if (event == WebsocketsEvent::ConnectionOpened) {
    ws_connected = 1;
    deckLog("%s", "[auth] wss open");
  }
  else if (event == WebsocketsEvent::ConnectionClosed) {
    ws_connected = 0;
    deckLog("%s", "[auth] wss closed");
  }
}
void wsClose(WebsocketsMessage closer) {
  //    tauth_cancel();


}
void setupLvgl();
// The keypad only gets registered when the keyboard answers; that can happen
// after setup() has moved on, so loop() retries this.
static void registerKeyboard();
// bluetooth: defined next to net_room() further down, but loop() and
// configRestore() call them
void start_ble_transfer();
void stop_ble_transfer();
// Sleep mode: defined with the Set room's helpers; loop() runs it after the
// panel has gone dark.
static void deck_low_power_sleep();
// voice notes: record to flash with the ES7210 mic array, play it back through
// the speaker (buttons live next to the text box in the chat and pen rooms).
// audio_button is the watch's Rec/Com hold handler; Play stays a tap callback.
// voice_row_build lays the same three buttons out on a screen (the chat/Pen
// input row and the Clk room both use it).
static void audio_button(lv_event_t *e);
static void voice_row_build(int y, int x, int w, int h, int gap, bool group);
static void recordingPlay(lv_event_t *e);
// A Now Me push (BLE or the /now_me route) asks for the control socket without
// dialing it on the loop; defined beside tauth_connect() in jt_10.
static void tauth_request_connect_dark();
// The core-0 network worker (jt_04) hands finished work to loop(), which is the
// only core allowed to touch LVGL. These draw the result where the room lives.
static void deck_room_payload_apply(const String &body, bool now_me);
static void deck_turn_payload_apply(const String &tag, const String &body);
// voice activation: defined with the voice code at the bottom, called by loop(),
// configRestore() and the /now_me route
static void voice_trigger_apply();
static void deckVoiceListenStart();
static void voice_border_show(bool on, bool note);
static void say_label_show(const String &t);
bool es7210Begin(uint32_t rate);
static void speakerSelfTest();
static void chirp_tone(float freq, uint32_t ms, uint32_t rate);
static void pruneRecordings(int keep);
