// L76K PCAS helpers. Both commands take a decimal argument and end with the
// NMEA XOR checksum, so the payload is built once here and the checksum is
// computed instead of being kept by hand in every command string.
static uint8_t gpsConstellationMode() {
  // PCAS04 mode table (L76K): 1 GPS, 2 BeiDou, 3 GPS+BeiDou, 4 GLONASS,
  // 5 GPS+GLONASS (the module's default), 6 BeiDou+GLONASS, 7 all three.
  // The M10Q has no Galileo either, and keeps its own default instead.
  if (gps_constellation == "gps")     { return 1; }
  if (gps_constellation == "bds")     { return 2; }
  if (gps_constellation == "gps_bds") { return 3; }
  if (gps_constellation == "glonass") { return 4; }
  if (gps_constellation == "all")     { return 7; }
  return 5;   // gps_glonass
}

static uint16_t gpsRateMs() {
  // PCAS02 interval in ms: 200 = 5 Hz, 500 = 2 Hz, 1000 = 1 Hz
  if (gps_rate == 2) { return 500; }
  if (gps_rate == 5) { return 200; }
  return 1000;
}

static void gpsNmeaWrite(const String& body) {
  char line[96];
  uint8_t sum = 0;
  for (size_t i = 0; i < body.length(); i++) { sum ^= (uint8_t)body[i]; }
  snprintf(line, sizeof(line), "$%s*%02X\r\n", body.c_str(), (unsigned)sum);
  SerialGPS.write((const uint8_t *)line, strlen(line));
}

bool setupGPS(uint32_t stopWaitMs, uint32_t verWaitMs, int tries) {
  // L76K GPS USE 9600 BAUDRATE
  SerialGPS.begin(9600, SERIAL_8N1, BOARD_GPS_RX_PIN, BOARD_GPS_TX_PIN);
  bool result = false;
  uint32_t startTimeout ;
  for (int i = 0; i < tries; ++i) {
    SerialGPS.write("$PCAS03,0,0,0,0,0,0,0,0,0,0,,,0,0*02\r\n");
    delay(5);
    // Get version information
    startTimeout = millis() + stopWaitMs;
    Serial.print("Try to init L76K . Wait stop .");
    // Drain with read(), not readString(): readString() only comes back when the
    // line goes quiet (it waits up to its own timeout per byte), so a module
    // that is talking at another baud rate - which is exactly what the u-blox
    // here does once it has been configured for 38400 - feeds it garbage
    // forever and the deadline check below it never gets a chance to run. This
    // is the "GPS freezes the deck on boot" symptom, and it hangs the whole
    // deck, including the retries from loop().
    while (SerialGPS.available() && millis() < startTimeout) {
        SerialGPS.read();
    };
    Serial.println();
    if (millis() >= startTimeout) {
        Serial.println("Wait L76K stop NMEA timeout!");
        return false;
    }
    SerialGPS.flush();
    delay(200);

    SerialGPS.write("$PCAS06,0*1B\r\n");
    startTimeout = millis() + verWaitMs;
    String ver = "";
    while (!SerialGPS.available()) {
        if (millis() > startTimeout) {
            Serial.println("Get L76K timeout!");
            return false;
        }
    }
    SerialGPS.setTimeout(10);
    ver = SerialGPS.readStringUntil('\n');
    if (ver.startsWith("$GPTXT,01,01,02")) {
        Serial.println("L76K GNSS init succeeded, using L76K GNSS Module\n");
        gps_is_l76k = true;
        result = true;
        break;
    }
    delay(500);
  }
  // Initialize the L76K Chip with the panel's constellation and rate
  gpsNmeaWrite("PCAS04," + String(gpsConstellationMode()));
  delay(250);
  gpsNmeaWrite("PCAS02," + String(gpsRateMs()));
  delay(250);
  gpsNmeaWrite("PCAS03,1,1,1,1,1,1,1,1,1,1,,,0,0");
  delay(250);
  // Switch to Vehicle Mode, since SoftRF enables Aviation < 2g
  gpsNmeaWrite("PCAS11,3");
  return result;
}

static bool GPS_Recovery(uint32_t ackMs)
{
    uint8_t cfg_clear1[] = {0xB5, 0x62, 0x06, 0x09, 0x0D, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x1C, 0xA2};
    uint8_t cfg_clear2[] = {0xB5, 0x62, 0x06, 0x09, 0x0D, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x1B, 0xA1};
    uint8_t cfg_clear3[] = {0xB5, 0x62, 0x06, 0x09, 0x0D, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0x03, 0x1D, 0xB3};
    uint32_t t0;
    int got;

    SerialGPS.write(cfg_clear1, sizeof(cfg_clear1));
    t0 = millis();
    got = getAck(buffer, 256, 0x05, 0x01, ackMs);
    deckLog("[gps] vals clear 1 -> %d in %u ms", got, millis() - t0);

    SerialGPS.write(cfg_clear2, sizeof(cfg_clear2));
    t0 = millis();
    got = getAck(buffer, 256, 0x05, 0x01, ackMs);
    deckLog("[gps] vals clear 2 -> %d in %u ms", got, millis() - t0);

    SerialGPS.write(cfg_clear3, sizeof(cfg_clear3));
    t0 = millis();
    got = getAck(buffer, 256, 0x05, 0x01, ackMs);
    deckLog("[gps] vals clear 3 -> %d in %u ms", got, millis() - t0);

    // UBX-CFG-RATE, Size 8, 'Navigation/measurement rate settings'
    uint8_t cfg_rate[] = {0xB5, 0x62, 0x06, 0x08, 0x00, 0x00, 0x0E, 0x30};
    SerialGPS.write(cfg_rate, sizeof(cfg_rate));
    t0 = millis();
    got = getAck(buffer, 256, 0x06, 0x08, ackMs);
    deckLog("[gps] rate poll -> %d in %u ms", got, millis() - t0);
    if (!got) {
        return false;
    }
    return true;
}

// One bounded bring-up attempt: L76K first, then the u-blox M10Q that other
// decks ship with. Returns as soon as a module answers, and gives up quickly
// when none does.
static bool gpsBringUp(uint32_t stopWaitMs, uint32_t verWaitMs, int tries, uint32_t ackMs)
{
  deckLog("[gps] trying the L76K protocol");
  if (setupGPS(stopWaitMs, verWaitMs, tries)) {
    return true;
  }
  // maybe it is a u-blox M10Q at 38400 instead of an L76K at 9600
  gps_is_l76k = false;
  deckLog("[gps] no L76K, trying u-blox at 38400");
  SerialGPS.begin(38400, SERIAL_8N1, BOARD_GPS_RX_PIN, BOARD_GPS_TX_PIN);
  if (GPS_Recovery(ackMs)) {
    return true;
  }
  deckLog("[gps] trying u-blox at 9600");
  SerialGPS.updateBaudRate(9600);
  if (GPS_Recovery(ackMs)) {
    // UBX constellation/rate configuration is deliberately not attempted: the
    // M10Q keeps its own default constellation and 1 Hz.
    gps_is_l76k = false;
    return true;
  }
  return false;
}

// Apply a constellation or rate change to an already-brought-up module. A
// module that is not up yet is only scheduled: the retry in loop() owns the
// blocking bring-up, so this never stalls the UI.
static void gpsApply() {
  gpsApplyRequested = false;
  if (!gps_enabled) {
    SerialGPS.end();
    gpsReady = false;
    gpsAttempts = 0;
    deckLog("[gps] disabled");
    return;
  }
  if (gpsReady && gps_is_l76k) {
    gpsNmeaWrite("PCAS04," + String(gpsConstellationMode()));
    delay(100);
    gpsNmeaWrite("PCAS02," + String(gpsRateMs()));
    deckLog("[gps] constellation %u at %u ms", (unsigned)gpsConstellationMode(),
            (unsigned)gpsRateMs());
    return;
  }
  if (gpsReady) {
    deckLog("[gps] u-blox keeps its default constellation and 1 Hz");
    return;
  }
  gpsAttempts = 0;
  gpsRetryAt = millis() + 1000;
  deckLog("[gps] scheduled bring-up");
}


int getAck(uint8_t *buffer, uint16_t size, uint8_t requestedClass, uint8_t requestedID, uint32_t timeoutMs)
{
    uint16_t    ubxFrameCounter = 0;
    bool        ubxFrame = 0;
    uint32_t    startTime = millis();
    uint16_t    needRead;

    // The deadline has to be checked in here as well: a module that keeps
    // streaming NMEA leaves this inner loop with data available forever, and
    // the outer check only runs once it drains - which is never.
    while (millis() - startTime < timeoutMs) {
        while (SerialGPS.available() && (millis() - startTime < timeoutMs)) {
            int c = SerialGPS.read();
            switch (ubxFrameCounter) {
            case 0:
                if (c == 0xB5) {
                    ubxFrameCounter++;
                }
                break;
            case 1:
                if (c == 0x62) {
                    ubxFrameCounter++;
                } else {
                    ubxFrameCounter = 0;
                }
                break;
            case 2:
                if (c == requestedClass) {
                    ubxFrameCounter++;
                } else {
                    ubxFrameCounter = 0;
                }
                break;
            case 3:
                if (c == requestedID) {
                    ubxFrameCounter++;
                } else {
                    ubxFrameCounter = 0;
                }
                break;
            case 4:
                needRead = c;
                ubxFrameCounter++;
                break;
            case 5:
                needRead |=  (c << 8);
                ubxFrameCounter++;
                break;
            case 6:
                if (needRead >= size) {
                    ubxFrameCounter = 0;
                    break;
                }
                if (SerialGPS.readBytes(buffer, needRead) != needRead) {
                    ubxFrameCounter = 0;
                } else {
                    return needRead;
                }
                break;

            default:
                break;
            }
        }
    }
    return 0;
}

void displayInfo()
{
  // Keep the RTC on GPS time when the module has a date for us
  if (gps.time.isValid() && gps.date.year() != 2000) {
    rtc.setTime(gps.time.second(), gps.time.minute(), gps.time.hour(),
                gps.date.day(), gps.date.month(), gps.date.year());
    rtc.setTime(rtc.getEpoch());
  }

  // one compact line every ten seconds, instead of a wall of half printed
  // sentences for every NMEA burst the module sends
  static uint32_t lastReport = 0;
  if (millis() - lastReport < 10000) {
    return;
  }
  lastReport = millis();
  if (gps.location.isValid()) {
    Serial.printf("[gps] sats %d  %.5f,%.5f  time age %u ms\n",
                  (int)gps.satellites.value(), gps.location.lat(), gps.location.lng(),
                  (unsigned)gps.time.age());
  } else {
    Serial.printf("[gps] no fix yet, sats %d, sentences %u\n",
                  (int)gps.satellites.value(), (unsigned)gps.sentencesWithFix());
  }
}

void chat_grabber(String s, String uuid) {
  Serial.println(s);
  if (authorization) {
    String request = "https://" + homebaseIP + "/watch/chat_grabber?s=" + s + "&uuid=" + uuid;
    Serial.println(request);
    String response = https_request(request);
    Serial.println(response);
    JSONVar mail = JSON.parse(response);
    buttonMillis = millis();
    String manager_file = mail["manager_file"];
    String body = mail["body"];
    long timestamp = mail["timestamp"];
    chat_text_writer(manager_file, body, timestamp);
    loraChatBroadcast(manager_file, body, timestamp);

  }

}

int last_chat_y;

// ---- the chat and pen rooms' text input --------------------------------------
// Those two rooms used to print every keystroke straight onto the panel from
// keypad_read() and keep their own String of what had been typed. That is why
// putting a real widget in here double-typed everything: both the widget and
// the raw code were handed the same key. Now the log is an LVGL label, the
// input is a real textarea in the keypad group, and keypad_read() passes these
// rooms straight to LVGL.
static lv_obj_t *room_log = NULL;     // label holding the message log
static lv_obj_t *room_input = NULL;   // the textarea being typed into
static String room_log_text;

static void roomLogAppend(String who, String body) {
  if (room_log == NULL) {
    return;
  }
  room_log_text += who + ": " + body + "\n";
  lv_label_set_text(room_log, room_log_text.c_str());
  lv_obj_scroll_to_y(lv_obj_get_parent(room_log), LV_COORD_MAX, LV_ANIM_OFF);
}

void chat_text_writer(String manager_file, String body, long timestamp) {
  buttonMillis = millis();
  // in the chat and pen rooms the log lives in LVGL above the input; the raw
  // TFT path below is what the other rooms still draw with
  if (room_log != NULL && (jw_room == "chat" || jw_room == "pen")) {
    roomLogAppend(manager_file, body);
    return;
  }
  int y = tft.getCursorY();
  int x = tft.getCursorX();
  JSONVar president;
  if (buttoned_before) {
    president = JSON.parse(before_me);
    tft.setTextColor(tft.color565(president["__specs"]["chat_text_colour_rgb"][0], president["__specs"]["chat_text_colour_rgb"][1], president["__specs"]["chat_text_colour_rgb"][2]), tft.color565(president["__specs"]["chat_background_colour_rgb"][0], president["__specs"]["chat_background_colour_rgb"][1], president["__specs"]["chat_background_colour_rgb"][2]));
  }
  else {
    tft.setTextColor(TFT_WHITE, TFT_BLACK);
  }
  fontLoader();
  tft.setTextWrap(true, true);

  if (last_chat_y > 200) {
    last_chat_y = y + 26;
  }
  else {
    last_chat_y = last_chat_y + 26;
  }
  tft.setCursor(1, last_chat_y);
  tft.print(manager_file + ": " + body);
  last_chat_y = tft.getCursorY();
  buttonMillis = millis();
  tft.setCursor(x, y);
  fontUnloader();

}

void notification_display(String title, String notification) {
  jw_room = "message";

  static const char *btns[] = {""};

  int t_length = title.length() + 1;
  int n_length = notification.length() + 1;
  char t[t_length];
  char n[n_length];

  title.toCharArray(t, t_length);
  notification.toCharArray(n, n_length);

  lv_obj_t * mb = lv_msgbox_create(lv_scr_act());
  lv_msgbox_add_title(mb, t);
  lv_msgbox_add_text(mb, n);


  //  lv_obj_center(mb);
  lv_obj_set_y(mb, 35);

  lv_task_handler();

  //display_exit();
  buttonMillis = millis();
  lastMillis = millis();
  pmuIrq = false;
 

  if (!isPlaying && !say_stream_active) {
    bool findMp3 = audio.connecttoFS(*store, "/jawn/ding.mp3");
    if (findMp3 == false && homebaseIP) {
      String request = "https://" + homebaseIP + "/watch/asset?filename=/sounds/notifications/ding.mp3";
      Serial.println(request);
      https_download(*store, request, "/jawn/ding.mp3");
      findMp3 = audio.connecttoFS(*store, "/jawn/ding.mp3");
    }
  }
}

// What this device is, advertised over mDNS so the Dev panel names it the moment
// it joins: purpose, model and abilities. The responder lives in lwip's tcpip
// thread; setup() silences its log and primes the console lock the log path needs
// (see the note there), which is what made it safe to keep.
#define JAWNOS_CAPS "screen,touch,keyboard,trackball,mic,speaker,gps,lora,ble,wifi,sd"

static bool jawnos_mdns_up = false;
static void jawnos_mdns_start() {
  if (jawnos_mdns_up || WiFi.status() != WL_CONNECTED) { return; }
  String chip_id = chip_id_maker();
  String host = "jawn-" + chip_id;
  if (!MDNS.begin(host.c_str())) {
    deckLog("%s", "[mdns] begin failed");
    return;
  }
  MDNS.addService("jawnos", "tcp", 3000);
  MDNS.addServiceTxt("jawnos", "tcp", "chip_id", chip_id.c_str());
  MDNS.addServiceTxt("jawnos", "tcp", "name", name.c_str());
  MDNS.addServiceTxt("jawnos", "tcp", "purpose", "teletype");
  MDNS.addServiceTxt("jawnos", "tcp", "model", "T-Deck");
  MDNS.addServiceTxt("jawnos", "tcp", "caps", JAWNOS_CAPS);
  MDNS.addServiceTxt("jawnos", "tcp", "port", "3000");
  // the Bluetooth address, so the server can bridge this deck without waiting on
  // a /device_query (bluetooth_sender connects the daemon to it)
  uint8_t bmac[6];
  if (esp_read_mac(bmac, (esp_mac_type_t)2) == ESP_OK) {
    char mstr[18];
    sprintf(mstr, "%02X:%02X:%02X:%02X:%02X:%02X", bmac[0], bmac[1], bmac[2], bmac[3], bmac[4], bmac[5]);
    MDNS.addServiceTxt("jawnos", "tcp", "mac", (const char *)mstr);
  }
  jawnos_mdns_up = true;
  deckLog("[mdns] jawnos._tcp up as %s", host.c_str());
}

void wifi_server() {
  if (ssid == "" && password == "") {
    wifi_enabled = false;
    return;
  }

  if (wifi_enabled == true) {

    // A cold deck has no WiFi mode set, and a push can name a different network
    // while the old link is still up; either way begin() on its own never joins.
    // Set the mode (AP+STA when the soft AP is up) and drop the old link first.
    bool rejoin = (WiFi.status() != WL_CONNECTED) || (WiFi.SSID() != ssid);
    if (rejoin) {
      WiFi.mode(wifi_ap_enabled ? WIFI_AP_STA : WIFI_STA);
      if (WiFi.status() == WL_CONNECTED) {
        // begin() ignores a new SSID while the station is associated
        WiFi.disconnect();
        delay(200);
      }
      WiFi.begin(ssid, password);
    }

    int tryDelay = 420;
    int numberOfTries = 10;
    while (true) {
      switch (WiFi.status()) {
        case WL_NO_SSID_AVAIL:
          // Serial.println("[WiFi] SSID not found");
          break;
        case WL_CONNECT_FAILED:
          // Serial.print("[WiFi] Failed - WiFi not connected! Reason: ");
          wifi_save_pending = false;
          return;
          break;
        case WL_CONNECTION_LOST:
          // Serial.println("[WiFi] Connection was lost");
          break;
        case WL_SCAN_COMPLETED:
          // Serial.println("[WiFi] Scan is completed");
          break;
        case WL_DISCONNECTED:
          // Serial.println("[WiFi] WiFi is disconnected");
          break;
        case WL_CONNECTED:
          // Serial.println("[WiFi] WiFi is connected!");
          // Serial.print("[WiFi] IP address: ");
          // Serial.println(WiFi.localIP());
          server.begin();
          webserver_enabled = true;
          wifi_enabled = true;
          jawnos_mdns_start();
          // The join that a BLE push or /wifi_update asked for is only worth
          // keeping once it works. This runs on the UI core, where configSave's
          // flash write is allowed; the BLE callback that set the flag is not.
          if (wifi_save_pending) {
            wifi_save_pending = false;
            configSave();
          }
          return;
          break;
        default:
          // Serial.print("[WiFi] WiFi Status: ");
          // Serial.println(WiFi.status());
          break;
      }
      delay(tryDelay);
      if (numberOfTries <= 0) {
        // Serial.print("Wifi failed to connect");
        wifi_save_pending = false;
        WiFi.disconnect();
        // wifi_enabled = false;
        return;
      }
      else {
        numberOfTries--;
      }
    }
    while (WiFi.status() != WL_CONNECTED) {
      delay(100);
      // Serial.print(".");
    }
  }
}

// The radio's power save follows the panel. Modem sleep is what makes the deck
// answer a request 50-100 ms late when it is idle (ping measured on this deck:
// 2 ms minimum, 55 ms average), and a light nap can eat the SYN for a 1 s and a
// 3 s TCP retry. That delay is only felt while someone is using the deck - the
// panel lit means taps, the house's room pushes and the wss socket are all
// waiting on it - so the radio is quiet then and sleeps once the panel is dark.
// The same trick the OTA upload uses, for the same reason.
static bool wifi_ps_quiet = false;
static void deck_wifi_sleep(bool quiet) {
  if (quiet == wifi_ps_quiet) { return; }
  if (WiFi.getMode() == WIFI_OFF) { return; }
  wifi_ps_quiet = quiet;
  WiFi.setSleep(quiet ? WIFI_PS_NONE : WIFI_PS_MIN_MODEM);
}

// Start (or resume) the station link without waiting for it. setup() and
// configRestore() used to call wifi_server(), whose join loop holds the room off
// the screen for up to ~4 s; loop() starts the web server and mDNS when the link
// comes up, the same path a wake from Sleep mode uses.
static void wifi_start_async() {
  if (WiFi.status() == WL_CONNECTED) {
    if (!webserver_enabled) {
      server.begin();
      webserver_enabled = true;
    }
    jawnos_mdns_start();
    return;
  }
  if (ssid.length() == 0 || password.length() == 0) {
    wifi_enabled = false;
    return;
  }
  wifi_enabled = true;
  WiFi.mode(wifi_ap_enabled ? WIFI_AP_STA : WIFI_STA);
  WiFi.begin(ssid.c_str(), password.c_str());
  wifi_restore_pending = true;
  deckLog("[wifi] joining %s in the background", ssid.c_str());
}


// Find a field's value in raw JSON text: where it starts and how long it is,
// without copying it out. A room push is ~25 KB and the enclosure only needs
// cutting away, so the payload is reached as a span and carved in place.
static bool raw_json_field_span(const String &src, const char *key, int &start, int &len) {
  String needle = String("\"") + key + "\":";
  int k = src.indexOf(needle);
  if (k < 0) {
    return false;
  }
  int i = k + needle.length();
  while (i < (int)src.length() && (src[i] == ' ' || src[i] == '\t')) {
    i++;
  }
  if (i >= (int)src.length()) {
    return false;
  }
  int from = i;
  char c = src[i];
  if (c == '"') {
    i++;
    bool esc = false;
    while (i < (int)src.length()) {
      char d = src[i];
      if (esc) { esc = false; }
      else if (d == '\\') { esc = true; }
      else if (d == '"') { break; }
      i++;
    }
    if (i >= (int)src.length()) {
      return false;
    }
    start = from;
    len = i + 1 - from;      // keeps the quotes
    return true;
  }
  if (c == '{' || c == '[') {
    char close = (c == '{') ? '}' : ']';
    int depth = 0;
    bool in_str = false, esc = false;
    for (; i < (int)src.length(); i++) {
      char d = src[i];
      if (in_str) {
        if (esc) { esc = false; }
        else if (d == '\\') { esc = true; }
        else if (d == '"') { in_str = false; }
        continue;
      }
      if (d == '"') { in_str = true; }
      else if (d == c) { depth++; }
      else if (d == close) {
        depth--;
        if (depth == 0) {
          start = from;
          len = i + 1 - from;
          return true;
        }
      }
    }
    return false;
  }
  while (i < (int)src.length() && src[i] != ',' && src[i] != '}' && src[i] != ']' && src[i] != ' ') {
    i++;
  }
  start = from;
  len = i - from;
  return len > 0;
}

// Lift a value out of raw JSON text without building a tree.
static String raw_json_field(const String &src, const char *key) {
  int start = 0, len = 0;
  if (!raw_json_field_span(src, key, start, len)) {
    return "";
  }
  return src.substring(start, start + len);
}

// ---- background network work (core 0) --------------------------------------
// The deck answers /device_query once per loop pass, so a TLS round trip taken
// on the loop is that much latency the house sees, and seconds of it whenever a
// Now Me push asks for the room from a slow or absent machine. The fetch runs on
// a core-0 worker instead: the loop enqueues a URL, keeps working, and adopts
// the body when it lands. LVGL is still only touched from loop() - the worker
// returns text, never a widget.
//
// Jobs and results travel as heap pointers through FreeRTOS queues, following
// sayFetchWorker (jt_15): the deck's fragmented internal heap cannot reliably
// start a fresh 8 KB task per fetch, so this worker is created once, on first
// use, and then waits for work.
//
enum DeckNetKind : uint8_t {
  DECK_NET_ROOM = 1,   // /watch?room=N: loop() adopts the body and redraws
  DECK_NET_TURN = 2,   // a Guide/Pen turn: loop() draws the reply
  DECK_NET_POST = 3,   // fire and forget (a chat line, a LoRa downlink)
};

struct DeckNetJob {
  uint8_t kind = 0;
  uint32_t gen = 0;
  bool now_me = false;   // this room fetch is the one a Now Me push asked for
  String url;
  String tag;            // "Guide" / "Pen" for a turn
};

struct DeckNetResult {
  uint8_t kind = 0;
  uint32_t gen = 0;
  bool now_me = false;
  bool ok = false;
  String tag;
  String body;
};

static QueueHandle_t deck_net_jobs = nullptr;
static QueueHandle_t deck_net_results = nullptr;
static bool deck_net_worker_ok = false;
static bool deck_net_warned = false;   // a start failure is reported once, not every retry
// One room fetch in flight. The worker clears it when the request returns, so a
// dead house cannot wedge the room's retry. The timestamp is a backstop for a
// request that never returns at all.
static volatile bool deck_net_room_busy = false;
static uint32_t deck_net_room_started = 0;
// Bumped whenever a room fetch is asked for. A result carrying any other number
// belongs to a room or a House machine that is no longer on screen.
static volatile uint32_t deck_net_room_gen = 0;
// A Now Me push set the room fetch that is running, or one that is still to
// come (the push can land while an older fetch holds the slot).
static bool deck_net_room_now_me = false;

static void deck_net_worker(void *pv) {
  (void)pv;
  for (;;) {
    DeckNetJob *job = nullptr;
    if (xQueueReceive(deck_net_jobs, &job, portMAX_DELAY) != pdTRUE || !job) { continue; }
    uint8_t kind = job->kind;
    uint32_t gen = job->gen;
    bool now_me = job->now_me;
    String url = job->url;
    String tag = job->tag;
    delete job;
    if (kind == DECK_NET_POST) {
      // Nobody waits on this one: the room already shows what was sent.
      https_request(url);
      continue;
    }
    String body = https_request(url);
    if (kind == DECK_NET_ROOM) { deck_net_room_busy = false; }
    DeckNetResult *res = new DeckNetResult();
    if (!res) {
      deckLog("[net] result dropped (%u bytes, out of heap)", (unsigned)body.length());
      continue;
    }
    res->kind = kind;
    res->gen = gen;
    res->now_me = now_me;
    res->ok = (body != "failure" && body.length() > 2);
    res->tag = tag;
    res->body = body;
    if (xQueueSend(deck_net_results, &res, pdMS_TO_TICKS(2000)) != pdPASS) {
      deckLog("%s", "[net] result queue full; dropped");
      delete res;
    }
  }
}

static bool deck_net_ready() {
  if (deck_net_worker_ok) { return true; }
  if (!deck_net_jobs) { deck_net_jobs = xQueueCreate(4, sizeof(DeckNetJob *)); }
  if (!deck_net_results) { deck_net_results = xQueueCreate(4, sizeof(DeckNetResult *)); }
  if (!deck_net_jobs || !deck_net_results) { return false; }
  deck_net_worker_ok = (xTaskCreatePinnedToCore(deck_net_worker, "NetFetch", 8192, NULL, 1, NULL, 0) == pdPASS);
  if (!deck_net_worker_ok && !deck_net_warned) {
    deck_net_warned = true;
    deckLog("%s", "[net] worker could not start");
  }
  return deck_net_worker_ok;
}

static bool deck_net_submit(uint8_t kind, const String &url, uint32_t gen, bool now_me, const String &tag) {
  if (url.length() == 0) { return false; }
  if (!deck_net_ready()) { return false; }
  DeckNetJob *job = new DeckNetJob();
  if (!job) {
    deckLog("%s", "[net] job allocation failed");
    return false;
  }
  job->kind = kind;
  job->gen = gen;
  job->now_me = now_me;
  job->url = url;
  job->tag = tag;
  if (xQueueSend(deck_net_jobs, &job, 0) != pdPASS) {
    delete job;
    return false;
  }
  return true;
}

// Ask for the room the deck is showing. Exactly one fetch is in flight; the
// caller draws what it has and the result redraws the room.
static bool deck_net_room_fetch(bool now_me) {
  if (now_me) {
    // The room may now belong to a different House machine: whatever is already
    // in flight is not this deck's room any more, so its result is stale.
    // A plain store, not ++: the counter is volatile (read by the worker).
    deck_net_room_gen = deck_net_room_gen + 1;
    deck_net_room_now_me = true;
  }
  if (deck_net_room_busy && millis() - deck_net_room_started > 20000) {
    // The worker serialises the jobs anyway, so releasing the slot cannot put
    // two TLS clients on the wire at once; it only lets the room try again.
    deckLog("%s", "[room] fetch past its deadline; asking again");
    deck_net_room_busy = false;
  }
  if (deck_net_room_busy) { return false; }
  if (homebaseIP.length() == 0 || authorization.length() == 0) { return false; }
  if (WiFi.status() != WL_CONNECTED) { return false; }
  deck_net_room_gen = deck_net_room_gen + 1;
  uint32_t gen = deck_net_room_gen;
  // The room and address are snapshotted here, on the UI core: the fetch keeps
  // the room the person is on even if they turn the roller while it runs.
  // https_request appends the pairing parameters on the worker, as every other
  // request does.
  String url = "https://" + homebaseIP + "/watch?room=" + String(room);
  bool push_auth = deck_net_room_now_me;
  if (!deck_net_submit(DECK_NET_ROOM, url, gen, push_auth, "")) { return false; }
  // The push stays wanted until an attempt actually lands: a failed fetch (a
  // house still coming up) must not lose the auth entry the push carried.
  deck_net_room_busy = true;
  deck_net_room_started = millis();
  return true;
}

// A line to post, or a LoRa downlink to report: no reply is drawn, so the caller
// does not wait for it.
static void deck_net_post(const String &url) {
  if (!deck_net_submit(DECK_NET_POST, url, 0, false, "")) {
    deckLog("%s", "[net] post not queued");
  }
}

// A Guide or Pen turn. The URL names the brain route, so https_request keeps
// the long timeout that allows a model to answer.
static void deck_net_turn_fetch(const String &url, const char *tag) {
  if (!deck_net_submit(DECK_NET_TURN, url, 0, false, tag ? tag : "")) {
    deckLog("[pen] %s request not queued", tag ? tag : "");
  }
}

// Take everything the worker finished and apply it. loop() calls this: the
// bodies draw, and drawing belongs to the UI core.
static void deck_net_poll() {
  if (!deck_net_results) { return; }
  DeckNetResult *res = nullptr;
  for (int drained = 0; drained < 4; drained++) {
    if (xQueueReceive(deck_net_results, &res, 0) != pdTRUE) { break; }
    if (!res) { continue; }
    if (res->kind == DECK_NET_ROOM) {
      if (res->gen != deck_net_room_gen) {
        deckLog("%s", "[room] stale fetch discarded");
      }
      else if (!res->ok) {
        deckLog("%s", "[room] wifi fetch failed; will try again");
      }
      else {
        if (res->now_me) { deck_net_room_now_me = false; }
        deck_room_payload_apply(res->body, res->now_me);
      }
    }
    else if (res->kind == DECK_NET_TURN) {
      deck_turn_payload_apply(res->tag, res->body);
    }
    delete res;
  }
}

