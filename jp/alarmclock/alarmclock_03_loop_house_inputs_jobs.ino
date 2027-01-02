// The OTA staging state. The upload handler cannot answer the request itself
// (the WebServer sends the response in handleCreate after the body), so a
// failure is named here and sent there.
static bool ota_failed = false;
static String ota_error;
static int ota_error_code = 0;
static size_t ota_received = 0;

void handleCreate() {
  if (ota_failed) {
    int code = ota_error_code ? ota_error_code : 500;
    server.send(code, "text/plain", ota_error);
    ota_failed = false;
    ota_error_code = 0;
    ota_error = "";
    return;
  }
  server.send(200, "text/plain", "");
}
unsigned long lastOTAMillis = millis();
unsigned long lastOTASendMillis = millis();

// Report the upload inline. A queued coreJobs entry waits behind this very
// upload (handle_jobs does not run until the request ends), which is why the
// panel showed nothing until the burst at the end.
static void ota_status_send(size_t received, const char *status) {
  https_request("https://" + homebaseIP +
    "/watch/ota_status?current_size=" + String((unsigned long)received) +
    "&status=" + status);
}
void ledFlasher(int interval, int duration) {
  pinMode(led, OUTPUT);
  unsigned long end_time = millis() + duration;
  while ((long)(millis() - end_time) < 0) {
    if (digitalRead(led) == 1) {
      digitalWrite(led, LOW);
    }
    else {
      digitalWrite(led, HIGH);
    }
    delay(interval);
  }
  digitalWrite(led, HIGH);
}


void handleCreateProcess() {
  // A raw upload never goes through the WebServer's query-argument parser, so
  // server.arg() is empty there. The manager sends the device authorization as
  // a collected header; keep the query fallback for a plain upload or an older
  // manager.
  String rauth = server.header("authorization");
  if (rauth == "") { rauth = server.arg("authorization"); }
  if (authorization.length() > 0 && rauth == authorization) {
    pinMode(led, OUTPUT);
    int brightness = 255;
    String path = "/" + server.pathArg(0);
    HTTPRaw& raw = server.raw();
    
    if (raw.status == RAW_START) {
      rp2040.wdt_reset();
      ota_received = 0;
      ota_failed = false;
      if (LittleFS.exists((char *)path.c_str())) {
        LittleFS.remove((char *)path.c_str());
      }
      // The image lives in LittleFS until the shim reads it after the reboot.
      // A write with no room used to wedge the board and leave the relay dark;
      // refuse it up front and tell the manager instead.
      fs::FSInfo fi;
      size_t room = 0;
      if (LittleFS.info(fi)) { room = (size_t)(fi.totalBytes - fi.usedBytes); }
      size_t need = (size_t)raw.totalSize + 4096;
      if (raw.totalSize > 0 && room < need) {
        ota_failed = true;
        ota_error = "no room in LittleFS";
        ota_error_code = 507;
        Serial.println("[ota] no room: " + String((unsigned long)room) + " < " + String((unsigned long)need));
        return;
      }
      rawFile = LittleFS.open(path.c_str(), "w");
      if (!rawFile) {
        ota_failed = true;
        ota_error = "cannot open the image";
        ota_error_code = 507;
        Serial.println("[ota] cannot open " + path);
        return;
      }
    } else if (raw.status == RAW_WRITE) {
      // The upload can outlast the 45 s watchdog: keep it fed or the board
      // reboots mid-image and the manager sees a closed connection.
      rp2040.wdt_reset();
      if (rawFile && !ota_failed) {
        size_t wrote = rawFile.write(raw.buf, raw.currentSize);
        if (wrote != raw.currentSize) {
          ota_failed = true;
          ota_error = "short write: LittleFS is full";
          ota_error_code = 507;
          Serial.println("[ota] short write " + String((unsigned long)wrote) + "/" + String((unsigned long)raw.currentSize));
          rawFile.close();
          LittleFS.remove((char *)path.c_str());
          return;
        }
        ota_received += raw.currentSize;
      }
      if ((unsigned long)(millis() - lastOTAMillis) > 20) {
        lastOTAMillis = millis();
        if (digitalRead(led) == 1) {
          digitalWrite(led, LOW);
        }
        else {
          digitalWrite(led, HIGH);
        }
      }
      if (!ota_failed && (unsigned long)(millis() - lastOTASendMillis) > 2500) {
        lastOTASendMillis = millis();
        ota_status_send(ota_received, "uploading");
      }
    } else if (raw.status == RAW_END) {
      rp2040.wdt_reset();
      if (ota_failed) {
        if (rawFile) { rawFile.close(); }
        return;
      }
      if (rawFile) {
        // The OTA shim programs whole 4 KB pages; an image that ends mid-page
        // would carry whatever followed it in the read buffer into the last
        // page. Pad with erased-flash bytes so the tail is harmless.
        size_t pad = (4096 - (ota_received % 4096)) % 4096;
        uint8_t fill[256];
        memset(fill, 0xFF, sizeof(fill));
        while (pad) {
          size_t n = pad < sizeof(fill) ? pad : sizeof(fill);
          size_t wrote = rawFile.write(fill, n);
          if (wrote != n) {
            ota_failed = true;
            ota_error = "short write while padding";
            ota_error_code = 507;
            break;
          }
          pad -= n;
        }
        rawFile.close();
        if (ota_failed) {
          LittleFS.remove((char *)path.c_str());
          Serial.println("[ota] short pad write");
          return;
        }
        // What the shim will read must be the whole image; a short file would
        // be flashed as a truncated firmware and boot dark.
        File check = LittleFS.open(path.c_str(), "r");
        size_t got = check ? check.size() : 0;
        if (check) { check.close(); }
        if (got < ota_received) {
          ota_failed = true;
          ota_error = "staged image is short";
          ota_error_code = 507;
          LittleFS.remove((char *)path.c_str());
          Serial.println("[ota] staged " + String((unsigned long)got) + " < " + String((unsigned long)ota_received));
          return;
        }
      }
      ota_status_send(ota_received, "updating");
      picoOTA.begin();
      picoOTA.addFile(path.c_str());
      picoOTA.commit();
      // The shim reads this file from LittleFS after the reboot, so it must
      // stay until then. The next boot removes it once the shim has run.
      ota_status_send(ota_received, "complete");
      delay(1000);
      rp2040.wdt_reset();
      rebooting = 1;
    }
  }
}
// ---- IR: raw capture and replay, no protocol library ----------------------
// A remote is a 38 kHz carrier plus a list of mark/space durations. Both
// directions deal in raw microseconds, so no brand, model or protocol table is
// involved: anything the receiver can see can be cloned and replayed.
//
// Capture is edge-driven. A tiny ISR records the duration between edges into a
// fixed buffer; the loop only starts it, watches the deadline and formats the
// result. Nothing here waits on the radio or the network, so a learn never
// blocks the USB console.
#define IR_RX_MAX 512
#define IR_RX_MAX_MS 5000
#define IR_TX_MAX_LEG_US 200000UL
#define IR_TX_MAX_FRAME_US 4000000UL

static volatile uint16_t ir_rx_durs[IR_RX_MAX];
static volatile uint16_t ir_rx_n = 0;
static volatile uint32_t ir_rx_prev = 0;
static volatile bool ir_rx_active = false;
static int ir_rx_pin = -1;
static uint32_t ir_rx_deadline = 0;
// -2 = nothing requested, -1 = stop, >=0 = start on that pin. The command path
// may be core 1, so it only records the request; irrx_poll() on core 0 performs
// the attach/detach, which keeps the edge ISR on this core.
static volatile int ir_learn_pin = -2;
static volatile uint32_t ir_learn_ms = 0;

static void ir_rx_isr() {
  if (!ir_rx_active) { return; }
  uint32_t now = micros();
  uint32_t d = now - ir_rx_prev;
  ir_rx_prev = now;
  if (d > 65535UL) { d = 65535UL; }   // a gap between frames, not a timing
  if (ir_rx_n < IR_RX_MAX) {
    ir_rx_durs[ir_rx_n] = (uint16_t)d;
    ir_rx_n = ir_rx_n + 1;
    if (ir_rx_n >= IR_RX_MAX) { ir_rx_active = false; }   // buffer full
  }
}

static void irrx_detach() {
  if (ir_rx_pin >= 0) { detachInterrupt(digitalPinToInterrupt(ir_rx_pin)); }
  ir_rx_active = false;
}

static void irrx_begin(int pin, uint32_t ms) {
  irrx_detach();
  ir_rx_pin = -1;
  ir_rx_n = 0;
  if (!pin_ok(pin) || ms == 0) { return; }
  if (ms > IR_RX_MAX_MS) { ms = IR_RX_MAX_MS; }   // never capture longer than 5 s
  pinMode(pin, INPUT_PULLUP);   // most IR receivers are active-low open collector
  ir_rx_pin = pin;
  ir_rx_prev = micros();
  ir_rx_deadline = millis() + ms;
  ir_rx_active = true;
  attachInterrupt(digitalPinToInterrupt(pin), ir_rx_isr, CHANGE);
}

// The learn command's entry point. `ms == 0` stops the current capture and
// posts what was seen; otherwise it (re)starts one for at most 5 s.
void irrx_request_learn(int pin, uint32_t ms) {
  ir_learn_ms = ms;
  ir_learn_pin = (ms == 0) ? -1 : pin;
}

static void irrx_poll() {
  int want = ir_learn_pin;
  if (want != -2) {
    ir_learn_pin = -2;
    if (want < 0 || ir_learn_ms == 0) { irrx_detach(); }
    else { irrx_begin(want, ir_learn_ms); }
  }
  if (ir_rx_pin < 0) { return; }
  if (ir_rx_active) {
    if ((int32_t)(millis() - ir_rx_deadline) < 0) { return; }   // still capturing
    irrx_detach();
  }
  int pin = ir_rx_pin;
  ir_rx_pin = -1;
  uint16_t n = ir_rx_n;
  ir_rx_n = 0;
  if (n == 0) { return; }   // no edges seen: there is nothing to report
  String seq;
  seq.reserve((size_t)n * 6);
  for (uint16_t i = 0; i < n; i++) {
    if (i) { seq += ','; }
    seq += String((unsigned)ir_rx_durs[i]);
  }
  // Same road as a switch/button event: a core-1 HTTPS job, with the Now Me
  // authorization in the URL (https_post -> url_maker) and a bounded retry.
  String body = "{\"chip_id\":\"" + String(rp2040.getChipID()) + "\",\"pin\":" + String(pin)
              + ",\"seq\":\"" + seq + "\",\"timestamp\":\"" + event_timestamp() + "\"}";
  String jobTime = "ir-" + String((unsigned long)millis());
  coreJobs[jobTime]["type"] = "ir_post";
  coreJobs[jobTime]["path"] = "/watch/ir";
  coreJobs[jobTime]["body"] = body;
  coreJobs[jobTime]["response"] = "ir";
}

// A 38 kHz carrier, bit-banged: 13 us on, 13 us off. analogWriteFreq() would
// change the PWM clock shared by other slices (a servo on another pin), so the
// tight micros() loop is the safer choice. Every leg and the whole frame are
// bounded, so a corrupt code cannot hold this core.
static void ir_mark(int pin, uint32_t us) {
  uint32_t start = micros();
  while ((uint32_t)(micros() - start) < us) {
    digitalWrite(pin, HIGH);
    delayMicroseconds(13);
    digitalWrite(pin, LOW);
    delayMicroseconds(13);
  }
}

// irtx: replay `code` (mark, space, mark, ... in microseconds) on `pin`.
String ir_toggle(int pin, const String &code) {
  if (!pin_ok(pin) || code == "") { return "off"; }
  pinMode(pin, OUTPUT);
  digitalWrite(pin, LOW);
  uint32_t frame_end = micros() + IR_TX_MAX_FRAME_US;
  int leg = 0;
  int start = 0;
  int len = (int)code.length();
  for (int i = 0; i <= len; i++) {
    if (i != len && code[i] != ',') { continue; }
    String tok = code.substring(start, i);
    start = i + 1;
    tok.trim();
    uint32_t us = (uint32_t)strtoul(tok.c_str(), nullptr, 10);
    if (us > 0) {
      if ((int32_t)(micros() - frame_end) >= 0) { break; }   // bounded frame
      if (us > IR_TX_MAX_LEG_US) { us = IR_TX_MAX_LEG_US; }
      if (leg % 2 == 0) { ir_mark(pin, us); }                // mark: carrier on
      else { digitalWrite(pin, LOW); delayMicroseconds(us); } // space: off
    }
    leg++;
  }
  digitalWrite(pin, LOW);
  return "sent";
}

void jawn_loop() {
  // Feed the hardware watchdog before anything that can block. If this loop
  // stops turning, the chip resets in JAWNOS_WDT_MS instead of going dark and
  // waiting for someone to unplug it.
  rp2040.wdt_reset();
  // Start/stop/finish an IR capture on this core, so the edge ISR stays here.
  // The poll only moves a state machine; it never waits.
  irrx_poll();
  // Switches first. A board's own switch must not wait behind an HTTP request
  // or the LCD, and the local internal job below is the fast path to its relay.
  input_scanner();
  // The USB console next, before the network and BLE. JAWNCFG?/JAWNPINS? must
  // still answer while a BLE central is busy; nothing below this line may hold
  // the radio's async lock (see ble_send_json in alarmclock_01).
  usb_config_loop();
  // jkeyboard: HID commands/host lines queued by core 1 or the USB console run
  // here, on the core that owns USB; host-loss/idle releases are checked too.
  hid_command_poll();
  hid_core_poll();
  server.handleClient();
  read_time();
  ble_loop();
  if (config_reload_pending) {
    config_reload_pending = false;
    config_init();
  }
  // Scheduled output jobs read/write the config document, so they belong on
  // this core with the switch scanner.
  run_local_jobs();
  // Persist a switch/relay change once it has been quiet for a moment. Doing
  // it inline made a flick wait on a LittleFS rewrite.
  if (config_dirty && (uint32_t)(millis() - config_dirty_at) > 2000) {
    config_dirty = false;
    config_writer();
  }

  if (BOOTSEL) {
    File f = LittleFS.open("config.txt", "w");
    f.print("");
    Serial.println(rp2040.getChipID());
    rp2040.reboot();
  }

  // The console's liveness counter. A gap here means the previous pass took
  // that long; it is printed by JAWNCFG? and never triggers a reboot (the 45 s
  // hardware watchdog owns that decision).
  core0_passes++;
  uint32_t pass_now = millis();
  if (core0_last_pass != 0 && (uint32_t)(pass_now - core0_last_pass) > 2000) {
    core0_stalls++;
    core0_stall_ms = pass_now - core0_last_pass;
  }
  core0_last_pass = pass_now;

  delay(10);
}

void loop1() {
  if ((unsigned long)(millis() - lastPing) > 60000) {
    homebasePing();
  }
  if ((unsigned long)(millis() - lastWifiCheck) > 10000) {
    lastWifiCheck = millis();
    wifi_supervise();
  }
  // the crystal drifts; re-anchor the epoch from the (NTP-synced) house every
  // six hours, so a long uptime never accumulates the old 9-minute offset
  if ((unsigned long)(millis() - lastTimeSync) > 21600000UL && wifiState == "connected" && homebaseIP != "") {
    request_time();
  }
  if (rebooting == 1) {
    rp2040.reboot();
  }
  // Pull the role (components and internal_jobs) from the house. A blocking
  // HTTPS call, so it runs on this core: putting it on core 0 spent most of a
  // loop downloading a refusal page and starved the switch scanner.
  if (!president_loaded && wifiState == "connected" && homebaseIP != "" && (millis() - lastPresidentTry > 20000)) {
    lastPresidentTry = millis();
    call_the_president();
  }
  handle_jobs();
  // The device bus: the manager pushes relay/led/servo commands here instead of
  // dialing the board per command. Non-blocking, and it backs off on its own.
  device_ws_poll();
  // Drain HID acks and host reports over the device socket, else BLE NUS.
  hid_relay_poll();
//  delay(10);
}

void homebasePing() {
  if (wifiState == "connected") {
    homebaseOnline = 1;  // this IS the probe: allow it to run after a failure
    String https = https_request(
      "https://" + homebaseIP +
      "/watch/alive?millis=" + millis()
    );
    JSONVar alive;
    if (https != "failure") {
      alive = JSON.parse(https);
    }
    Serial.println(https);
    if (String(alive["status"]) == "alive") {
      homebaseChecked();
      // The preferred machine wins the moment it answers again, so the phone or
      // laptop the board was paired to reclaims it from a temporary fallback.
      if (homebasePreferredIP != "" && homebasePreferredIP != homebaseIP) {
        houseAdoptIfAlive(homebasePreferredIP);
      }
      lastPing = millis();
      return;
    }
    Serial.println("no ping");
    if (houseTryFallback()) {
      lastPing = millis();
      return;
    }
    homebaseOnline = 0;
  }
  else {
    // wifi_supervise() owns reconnecting and the AP, so there is one owner.
    wifiState = "disconnected";
  }
  lastPing = millis();
}

// A house entry is "ip:arm". Add it once.
void houseAdd(const String &ip, int arm) {
  if (ip == "" || arm <= 0) { return; }
  String addr = ip + ":" + String(arm);
  for (int i = 0; i < houseCount; i++) {
    if (houseAddr[i] == addr) { return; }
  }
  if (houseCount >= HOUSE_MAX) { return; }
  houseAddr[houseCount++] = addr;
}

void houseLearnJson(const String &js) {
  // Now Me's "houses": [{"ip":"192.168.2.3","arm":45547,...}, ...]
  if (js.length() < 2) { return; }
  JSONVar list = JSON.parse(js);
  if (JSON.typeof(list) != "array") { return; }
  for (int i = 0; i < (int)list.length(); i++) {
    JSONVar h = list[i];
    if (JSON.typeof(h) != "object") { continue; }
    String ip = jstr(h["ip"]);
    int arm = (int)jint(h["arm"]);
    if (arm <= 0 && ip != "") { arm = 45547; }
    houseAdd(ip, arm);
  }
}

void houseRememberPreferred(const String &hb) {
  if (hb == "") { return; }
  homebasePreferredIP = hb;
  config["homebasePreferredIP"] = homebasePreferredIP;
  // the preferred machine is also a candidate, so a reboot with no fresh Now Me
  // can still return to it
  String ip = hb;
  int split = ip.lastIndexOf(':');
  int arm = 0;
  if (split > 0) { arm = ip.substring(split + 1).toInt(); ip = ip.substring(0, split); }
  houseAdd(ip, arm);
}

// Probe one address quietly, without disturbing the active homebase unless it
// answers. Returns true and adopts it on success.
bool houseAdoptIfAlive(const String &addr) {
  if (addr == "" || addr == "failure") { return false; }
  String saved = homebaseIP;
  homebaseOnline = 1;
  homebaseIP = addr;
  String r = https_request("https://" + addr + "/watch/time?");
  // A denial is a template answered 200 with a ~130 KB body; the timestamp is
  // the one answer that proves the machine accepted the pair. `https_request`
  // keeps the short answer only, so a long body is a refusal too.
  if (r == "failure" || r == "no ping" || r.indexOf("timestamp") < 0 || r.length() > 4096) {
    homebaseIP = saved;
    homebaseOnline = millis();
    return false;
  }
  int split = addr.lastIndexOf(':');
  homebase = (split > 0) ? addr.substring(0, split) : addr;
  config["homebaseIP"] = addr;
  config["homebase"] = homebase;
  config_writer();
  Serial.println("[house] now using " + addr);
  return true;
}

bool houseTryFallback() {
  for (int i = 0; i < houseCount; i++) {
    if (houseAddr[i] == homebaseIP) { continue; }
    if (houseAdoptIfAlive(houseAddr[i])) { return true; }
  }
  return false;
}

void homebaseChecked() {
  homebaseOnline = millis();
  lastPing = millis();
}

void request_time() {
  if (homebaseIP == "") { return; }
  String req = "https://" + homebaseIP + "/watch/time?";
  String jobTime = String(millis());
  coreJobs[jobTime]["type"] = "https";
  coreJobs[jobTime]["url"] = req;
  coreJobs[jobTime]["response"] = "time";
  lastTimeSync = millis();
}

// A joined link is only usable once DHCP has handed it an address. The CYW43
// can report WL_CONNECTED while localIP() is still 0.0.0.0 - the association is
// up, the lease is not - and treating that as a successful join dropped the
// provisioning AP and then returned early on every later tick, so the board sat
// on the network with no address and no way back in.
bool wifi_addressed() {
  return WiFi.status() == WL_CONNECTED && !(WiFi.localIP() == IPAddress(0, 0, 0, 0));
}

// How long an address-less association may persist before it is torn down so
// DHCP runs again. wifi_supervise ticks every 10s, so six ticks is a minute.
static const int DHCP_RETRY_TICKS = 6;

// Turning the provisioning AP off in the same breath as a join dropped the
// station a few seconds later on this driver: wifi_supervise then put the AP
// back up, and the board flapped on a ~30 s cycle (join, drop, AP up, join).
// Keep the AP up until the link has actually held, then take it down once.
static bool wifi_ap_down_pending = false;
static unsigned long wifi_ap_down_at = 0;

// A successful join: drop the provisioning AP and bring mDNS and the clock up
// on the network we just rejoined. Do not switch to WIFI_STA here: the join
// often happens in AP_STA after the provisioning AP came up, and changing the
// mode at that moment drops the station it just established. The AP is off;
// leaving the mode as it is keeps the link.
void wifi_join_done() {
  if (!wifi_addressed()) {
    // No lease, so nothing here can reach the house. Keep the AP up and stay
    // disconnected so wifi_supervise keeps retrying.
    wifiState = "disconnected";
    return;
  }
  if (WiFi.getMode() == WIFI_AP_STA) {
    // The AP was up before this join. Take it down only after the link has
    // held for one supervisor window; doing it here was the flap.
    wifi_ap_down_pending = true;
    wifi_ap_down_at = millis() + 30000UL;
  }
  wifiState = "connected";
  wifiDownTicks = 0;
  president_loaded = false;
  jawnos_mdns_up = false;
  jawnos_mdns_start();
  server.begin();
  request_time();
  Serial.println("[wifi] reconnected" + String(wifi_ap_down_pending ? "; AP kept for now" : "; AP down"));
  homebasePing();
}

// The saved SSID is not a one-shot. When the router goes away, keep an AP up so
// the device is still reachable for provisioning, and keep trying the saved
// network; the moment it comes back, the AP goes down again.
void wifi_supervise() {
  bool has_creds = config["ssid"] != "" && config["password"] != "";

  if (wifi_addressed()) {
    wifiDownTicks = 0;
    if (wifiState != "connected") { wifi_join_done(); }
    if (wifi_ap_down_pending && (int32_t)(millis() - wifi_ap_down_at) >= 0) {
      wifi_ap_down_pending = false;
      WiFi.softAPdisconnect(true);
      Serial.println("[wifi] link held; AP down");
    }
    return;
  }

  if (wifiState == "connected") {
    // Say why the link went. A drop at -70 dBm is the router; one at -82 is
    // distance or an access point that will not hold the client.
    Serial.println("[wifi] link lost rssi=" + String(WiFi.RSSI())
      + " status=" + String((int)WiFi.status())
      + " bssid=" + bssid_str());
    wifi_ap_down_pending = false;
    wifiState = "disconnected";
    jawnos_mdns_up = false;
  }

  wifiDownTicks++;
  if (!has_creds) { return; }

  if (wifiDownTicks == 3) {
    WiFi.mode(WIFI_AP_STA);
    // A mode change can restore the core's default power save; ask again.
    WiFi.noLowPowerMode();
    if (WiFi.softAPIP() == IPAddress(0, 0, 0, 0)) {
      WiFi.softAP(ap_ssid.c_str(), ap_password.c_str());
      Serial.println("[wifi] router away; AP up while retrying");
    }
  }
  // Associated but still 0.0.0.0: the AP is up, so every DHCP_RETRY_TICKS
  // tear the association down and let the join below run a fresh DHCP. A link
  // with no address cannot dial the house, and without this the board held it
  // forever.
  if (WiFi.status() == WL_CONNECTED && (wifiDownTicks % DHCP_RETRY_TICKS) == 0) {
    Serial.println("[wifi] associated but no address; rejoining for a lease");
    WiFi.disconnect();
  }
  // Try on every tick while the link is down. Every third tick meant a drop
  // cost up to 30 s before the first retry, and a command minted in that window
  // was already old.
  if (multi.run() == WL_CONNECTED && wifi_addressed()) { wifi_join_done(); }
}

static void local_apply(int idx, const String &state) {
  local_in_t &in = local_ins[idx];
  // The switch just moved, so it is the newest word on these pins. Stamp them
  // with the event time the manager's commands are ordered by; a relay command
  // that was minted before this flip and arrives late is then dropped instead
  // of turning the relay back on.
  int64_t ev = event_ms();
  for (int o = 0; o < in.out_n; o++) {
    int op = in.out_pin[o];
    String st = state;
    if (in.out_inv[o] == 1) { st = (st == "on") ? "off" : "on"; }
    pinMode(op, OUTPUT);
    digitalWrite(op, st == "on" ? HIGH : LOW);
    if (in.out_comp[o] == "relay") { config["relay"][String(op)] = st; }
    else if (in.out_comp[o] == "led") { config["led"][String(op)] = st; }
    command_mark_pin(op, ev);
    event_log(op, st == "on", 1);
    local_out_changed_at = millis();
  }
}

// Is this output pin driven by a switch on this board? If so the switch owns
// it: an app toggle must not fight the physical position (that is what made a
// replug flash the relay before the switch was read).
static bool pin_is_switch_driven(int pin) {
  for (int i = 0; i < local_in_count; i++) {
    if (!local_ins[i].is_switch) { continue; }
    for (int o = 0; o < local_ins[i].out_n; o++) {
      if (local_ins[i].out_pin[o] == pin) { return true; }
    }
  }
  return false;
}

// Which road a switch/button report takes. The LAN is the reliable one: a
// Bluetooth link can still read as up after its listener closed, and the event
// then disappears (the relay moves, the Manager never hears the stop). Use
// Bluetooth only when the board has no working network to report over - the
// crash, the fresh board, or the provisioning AP that cannot reach the house.
static bool lan_report_ready() {
  return wifiState == "connected" && homebaseIP != "" && homebaseOnline != 0;
}

// At boot or a role reload, put every switch-driven output at the position the
// switch is actually in. Otherwise the relay is restored from the app's toggle
// and the first scan fights it.
static void local_inputs_apply_all() {
  for (int i = 0; i < local_in_count; i++) {
    local_in_t &in = local_ins[i];
    if (!in.is_switch) { continue; }
    int r = digitalRead(in.pin);
    String state = ((r ^ in.inverted) ? "on" : "off");
    local_apply(i, state);
  }
}

static void local_input_scanner() {
  static int raw[LOCAL_IN_MAX];
  static uint32_t raw_at[LOCAL_IN_MAX];
  static bool raw_seen[LOCAL_IN_MAX];
  for (int i = 0; i < local_in_count; i++) {
    local_in_t &in = local_ins[i];
    int r = digitalRead(in.pin);
    if (!raw_seen[i] || raw[i] != r) {
      raw_seen[i] = true;
      raw[i] = r;
      raw_at[i] = millis();
      continue;
    }
    if ((uint32_t)(millis() - raw_at[i]) < 80) { continue; }
    if (in.is_switch) {
      // The relay coil firing right now can glitch this line. Re-arm the
      // settle timer instead of swallowing the change, so a real flick during
      // the blanking window is still seen when it ends.
      if ((uint32_t)(millis() - local_out_changed_at) < OUTPUT_BLANK_MS) {
        raw_at[i] = millis();
        continue;
      }
      if (local_sw_seen[in.pin] && r == local_sw_state[in.pin]) { continue; }
      local_sw_seen[in.pin] = true;
      local_sw_state[in.pin] = r;
      // The role says whether the input is active-low. A switch that reads
      // HIGH when it is off otherwise reports the opposite of its position -
      // and drives the relay the wrong way.
      String state = ((r ^ in.inverted) ? "on" : "off");
      event_log(in.pin, r, 0);
      local_apply(i, state);
      if (!lan_report_ready() && ble_up && ble_notify_enabled) {
        JSONVar sm;
        sm["type"] = "switch";
        sm["chip_id"] = String(rp2040.getChipID());
        sm["edt"] = "microcontroller";
        JSONVar sd;
        sd["room"] = "1";
        sd["switch"] = String(in.pin);
        sd["state"] = state;
        sd["timestamp"] = event_timestamp();
        sd["timestamp_ms"] = event_timestamp_ms();
        sd["ms"] = String(millis());
        sm["data"] = sd;
        ble_send_json(JSON.stringify(sm));
      }
      else {
        String jobTime = String(millis());
        coreJobs[jobTime]["type"] = "https";
        coreJobs[jobTime]["url"] = "https://" + homebaseIP +
          "/watch/switch?room=1&switch=" + String(in.pin) + "&state=" + state +
          "&chip_id=" + String(rp2040.getChipID()) +
          "&timestamp=" + event_timestamp() + "&timestamp_ms=" + event_timestamp_ms();
        coreJobs[jobTime]["response"] = "switch";
      }
      config_dirty = true;
      config_dirty_at = millis();
    }
    else {
      bool pressed = (r ^ in.inverted) ? true : false;
      if (pressed && local_btn_pressed[in.pin] == 0) {
        local_btn_pressed[in.pin] = 1;
        String nstate = "on";
        if (in.out_n > 0) { nstate = (digitalRead(in.out_pin[0]) == HIGH) ? "off" : "on"; }
        local_apply(i, nstate);
        String toggle = (nstate == "on") ? "1" : "0";
        if (!lan_report_ready() && ble_up && ble_notify_enabled) {
          JSONVar bm;
          bm["type"] = "button";
          bm["chip_id"] = String(rp2040.getChipID());
          bm["edt"] = "microcontroller";
          JSONVar bp;
          bp["room"] = "1";
          bp["button"] = String(in.pin);
          bp["toggle"] = toggle;
          bp["timestamp"] = event_timestamp();
          bp["timestamp_ms"] = event_timestamp_ms();
          bp["ms"] = String(millis());
          bm["payload"] = bp;
          ble_send_json(JSON.stringify(bm));
        }
        else {
          String jobTime = String(millis());
          coreJobs[jobTime]["type"] = "https";
          coreJobs[jobTime]["url"] = "https://" + homebaseIP +
            "/watch/button?room=1&button=" + String(in.pin) + "&toggle=" + toggle +
            "&chip_id=" + String(rp2040.getChipID()) +
            "&timestamp=" + event_timestamp() + "&timestamp_ms=" + event_timestamp_ms();
          coreJobs[jobTime]["response"] = "button";
        }
        config_dirty = true;
        config_dirty_at = millis();
      }
      else if (!pressed) { local_btn_pressed[in.pin] = 0; }
    }
  }
}

void input_scanner() {
  if (input_working == 1) {
    return;
  }
  input_working = 1;
  local_input_scanner();
  JSONVar potKeys = config["pot"].keys();
  for (int i = 0; i < potKeys.length(); i++) {
    String spin = potKeys[i];
    int pin = spin.toInt();
    if (!pin_ok(pin)) { continue; }
    int potState = analogRead(pin);
   // Serial.println(potState);
    String bs = String(potState);
    int lbs = String(config["pot"][spin]["lastValue"]).toInt();
    String changed = String(config["pot"][spin]["changed"]);
    String ls = (const char *)config["pot"][spin]["lastSend"];
    uint32_t lastSend = (uint32_t)strtoul(ls.c_str(), nullptr, 10);
    if (potState != lbs || changed == "yes") {
      int min = lbs - 12;
      int max = lbs + 12;
      String lm = (const char *)config["pot"][spin]["lastMove"];
      uint32_t lastMove = (uint32_t)strtoul(lm.c_str(), nullptr, 10);
      lastMove = lastMove + 300;

      if (potState < min || potState > max) {
        config["pot"][spin]["lastMove"] = String(millis());
        lastMove = millis();
        lastMove = lastMove;// + 300;

        String name = String(config["pot"][potKeys[i]]["name"]);
        String jij = config["internal_jobs"];
        JSONVar ij = JSON.parse(jij);
        if (ij[name].length() > 0) {
          config["pot"][spin]["lastValue"] = bs;          

          for (int j = 0; j < ij[name].length(); j++) {
            int p = String(ij[name][j]["numero"]).toInt();
            int inv = String(ij[name][j]["inverted"]).toInt();
            String tp = String(ij[name][j]["threshold_percentage"]);
            double thresh = tp.toDouble();
            
            thresh = ( thresh / 100 ) * 1024;
            String jState = "off";
            if (inv == 1) {
              if (potState <= thresh) {
                jState = "on";
              }
            }
            else {
              if (potState >= thresh) {
                jState = "on";
              }
            }
            if (String(ij[name][j]["component"]) == "relay") {
              relay_toggle(p, jState, false, 6);
            }
            if (String(ij[name][j]["component"]) == "led") {
              led_toggle(p, jState, false);
            }
          }
          
          config["pot"][spin]["changed"] = "yes";

          config_writer();
        }

      }


      // wrap-safe: a negative delta means the stored millis is "ahead" (the
      // counter wrapped), so re-base it; otherwise require 500 ms since the last
      // send and the 300 ms move debounce to have passed.
      if ((int32_t)(millis() - lastSend) < 0) {
        lastSend = millis();
        config["pot"][spin]["lastSend"] = String(lastSend);
      }
      changed = String(config["pot"][spin]["changed"]);
      bool send_due = (int32_t)(millis() - lastSend) >= 500;
      bool move_due = (int32_t)(millis() - lastMove) >= 0;
      if (send_due && move_due && changed == "yes") {
        config["pot"][spin]["lastSend"] = String(millis());
          
        potState = analogRead(pin);
          // Serial.println(potState);
        bs = String(potState);
        config["pot"][spin]["lastValue"] = bs;
        config["pot"][spin]["changed"] = "no";
        
        config_writer();
        if (ble_up && ble_notify_enabled) {
          JSONVar mm;
          mm["type"] = "measure";
          mm["chip_id"] = String(rp2040.getChipID());
          mm["edt"] = "microcontroller";
          JSONVar md;
          md["room"] = "1";
          md["component"] = "pot";
          md["button"] = String(spin.toInt());
          md["measure"] = bs;
          md["min"] = "0";
          md["max"] = "1024";
          md["timestamp"] = event_timestamp();
          mm["data"] = md;
          ble_send_json(JSON.stringify(mm));
        }
        else {
          String jobTime = String(millis());
          coreJobs[jobTime]["type"] = "https";
          coreJobs[jobTime]["url"] = "https://" + homebaseIP +
            "/watch/measure?room=1&button=" + spin + "&measure=" + bs +
            "&component=pot&min=0&max=1024";
          coreJobs[jobTime]["response"] = "pot";
        }

      }
    }
  }
  input_working = 0;
}

String led_toggle(int pin, String state, bool persist) {

  pinMode(pin, OUTPUT);

  if (state == "on") {
    digitalWrite(pin, HIGH);
  }
  else {
    digitalWrite(pin, LOW);
  }
  local_out_changed_at = millis();
  String spin = String(pin);
  config["led"][spin] = state;
  if (persist) { config_writer(); }
  return state;
}

String relay_toggle(int pin, String state, bool persist, int src) {

  pinMode(pin, OUTPUT);

  if (state == "on") {
    digitalWrite(pin, HIGH);
  }
  else {
    digitalWrite(pin, LOW);
  }
  event_log(pin, state == "on", src);
  local_out_changed_at = millis();
  String spin = String(pin);
  config["relay"][spin] = state;
  if (persist) { config_writer(); }
  return state;
}

String servo_toggle(int pin, String state) {
  int stat = state.toInt();

  int val = (stat / 100);
  Serial.println(val);
  val = val * 180;
  String spin = String(pin);
  Serial.println(val);
  Serial.println(stat);
  
  if (!myservo.attached()) {
    myservo.attach(pin);
  }
  myservo.write(stat);
  String vale = String(val);
  config["servo"][spin] = vale;
  config_writer();
  return vale;
}
void push_job(String component,int pin, String state, String timestamp, String uuid, String appt_uuid) {
  String spin = String(pin);
  Serial.println("pushing job " + uuid + " " + timestamp);
  config["jobs"][uuid]["pin"] = spin;
  config["jobs"][uuid]["timestamp"] = timestamp;
  config["jobs"][uuid]["component"] = component;
  config["jobs"][uuid]["state"] = state;
  config["jobs"][uuid]["uuid"] = uuid;
  config["jobs"][uuid]["appt_uuid"] = appt_uuid;
}

// Scheduled output jobs. This reads and rewrites the config document, so it
// runs on core 0 with the switch scanner; only the blocking network work below
// stays on core 1.
void run_local_jobs() {
  if (time_defined && config["jobs"].keys().length() > 0) {
    // local epoch -> the UTC milliseconds the appointments carry
    int64_t timestamp = now_ms() - (offset * 1000);

    JSONVar jobKeys = config["jobs"].keys();
    for (int i = 0; i < jobKeys.length(); i++) {
      String times = String(config["jobs"][jobKeys[i]]["timestamp"]);
      int64_t ts = times.toDouble();

      if (timestamp >= ts) {
        Serial.print(jobKeys[i]);
        Serial.println(ts);
        String spin = config["jobs"][jobKeys[i]]["pin"];
        String component = config["jobs"][jobKeys[i]]["component"];
        String state = config["jobs"][jobKeys[i]]["state"];
        String uuid = config["jobs"][jobKeys[i]]["uuid"];

        int pin = spin.toInt();
        String cid = command_id(uuid, component, "", state, ts);
        // A delay pushed this job after another road already carried the same
        // command; it has already been applied, so do not click again.
        if (!command_redundant(cid, pin, component, state, ts)) {
          if (component == "relay") {
            state = relay_toggle(pin,state,false,5);
            config_dirty = true;
            config_dirty_at = millis();
          }
          else if (component == "led") {
            state = led_toggle(pin,state,false);
            config_dirty = true;
            config_dirty_at = millis();
          }
          else if (component == "servo") {
            state = servo_toggle(pin,state);
          }
          else if (component == "ir" || component == "irtx") {
            // The job's `state` slot holds the raw sequence, exactly as the
            // live command carries it in `code`.
            state = ir_toggle(pin, state);
          }
        }
        command_mark_pin(pin, ts);
        command_remember(cid, component, "", ts);

        config["jobs"][uuid] = undefined;
      }
    }
  }
}

