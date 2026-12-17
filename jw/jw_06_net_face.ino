void stream_large_payload(String massive_string) {
  if (!ble_link_ready()) {
    return;
  }
  // 1. Define packet size based on standard safe MTU lengths
  const int CHUNK_SIZE = 240; 
  int total_length = massive_string.length();
  int position = 0;

  Serial.printf("Starting 100KB stream. Total Bytes: %d\n", total_length);

  // 2. Loop through the string and chop it into pieces
  while (position < total_length) {
    // Take a slice of the string up to the chunk limit
    String chunk = massive_string.substring(position, position + CHUNK_SIZE);
    
    // Pass the raw data slice to your Nordic TX characteristic pointer
    pTxCharacteristic->setValue((uint8_t*)chunk.c_str(), chunk.length());
    pTxCharacteristic->notify(); // Push to Tasker
    
    position += CHUNK_SIZE;

    // 3. FLOW CONTROL: Give the Bluetooth stack 15ms to physically send the radio frame
    // This stops the chip's memory buffer from overflowing and crashing
    vTaskDelay(pdMS_TO_TICKS(15)); 
  }

  // 4. END OF FILE (EOF) MARKER: Tell Tasker the full transmission is finished!
  String eof_marker = "===EOF===";
  pTxCharacteristic->setValue((uint8_t*)eof_marker.c_str(), eof_marker.length());
  pTxCharacteristic->notify();
  
  Serial.println("100KB Stream finished completely.");
}


void awake_notifications() {
  if (millis() - notMillis > 1000) {
    notMillis = millis();
    long ts = timestamp_maker();
    // next_notification_index is the slot notifications_processor() armed. Firing
    // slot 0 every time left every notification after the first reading a slot
    // that had already been nulled, so only the first one ever showed words.
    int idx = next_notification_index;
    if (next_notification != 0 && ts > next_notification
        && idx >= 0 && idx < notifications.length()) {
      notification_display(notifications[idx]);
      notifications[idx] = undefined;
      next_notification = 0;
      next_notification_index = -1;
      notifications_processor();
    }
  }
}

// The SX1262 draws its receive current from the PMU rail as long as it is
// listening, and setup() boots it into continuous receive whatever the saved
// setting says (both LoRa directions default to off). Follow the Receive toggle:
// listen only while it is on, sleep the radio otherwise. This is a few mA the
// watch was paying awake and, because the sleep path never touched the radio,
// asleep as well. `force` re-applies the state even if the setting did not
// change: a transmit leaves the radio in standby, so the listen state has to be
// restored after one.
static void radio_follow_receive(bool force) {
  static bool armed = false;
  static bool known = false;
  // Nothing to arm before the modem is up, and startReceive() must never run
  // while a transmit is in flight: RadioLib's startTransmit() is asynchronous,
  // so the receive command would abort the frame already going out.
  if (!hasRadio || !loraBegun || loraTxPending) {
    return;
  }
  if (!force && known && armed == loraChatReceiver) {
    return;
  }
  known = true;
  armed = loraChatReceiver;
  if (armed) {
    radio.startReceive();
    Serial.println("[lora] receive on");
  }
  else {
    radio.sleep();
    Serial.println("[lora] receive off; radio asleep");
  }
}

// A real light sleep parks the modem. A packet cannot wake the chip - DIO1 is a
// plain GPIO (LORA_IRQ) and the nap arms only PMU_INT and the timer - so a
// listening SX1262 draws its receive current for the whole nap and hears
// nothing the watch can act on. radio.sleep() is the low-current state;
// standby() still draws milliamps.
static bool radio_parked_for_nap = false;

static void radio_park_for_nap() {
  // "nap rx=on" (jw_19) is the bench's counterfactual: leave the receiver
  // listening so an overnight run can price what parking it saves.
  if (nap_rx_during_nap) {
    return;
  }
  // A transmit in flight is left alone: radio.sleep() would abort the frame
  // going out, and the transmit's own completion or timeout re-arms receive.
  if (!hasRadio || !loraBegun || loraTxPending || radio_parked_for_nap) {
    return;
  }
  radio.sleep();
  radio_parked_for_nap = true;
  Serial.println("[lora] radio asleep for the nap");
}

// The nap does not change the Receive setting, so `armed`/`known` below still
// describe the state the radio was put in before it slept and the unforced
// call would answer "already in that state" without touching the chip. The
// force re-applies it, which is what a chip coming back from sleep() needs.
// loraApply() would also wake it, but it re-runs begin() and drops a pending
// retry, and this is a wake path, not a settings change.
static void radio_rearm_after_nap() {
  if (!radio_parked_for_nap) {
    return;
  }
  radio_parked_for_nap = false;
  radio_follow_receive(true);
}

// The Radio tab's status line, rebuilt from the live globals so it says what the
// modem is on. A null label means the tab is not on screen, so the write is a
// no-op rather than a write to a freed object.
static void loraSignalWriter() {
  loraSignalDirty = false;
  if (!lora_signal_label) {
    return;
  }
  char buf[72];
  if (!hasRadio) {
    snprintf(buf, sizeof(buf), "LoRa: radio not detected");
  }
  else if (!lora_has_signal) {
    snprintf(buf, sizeof(buf), "%.1f SF%u | no packet yet",
             lora_frequency, (unsigned)lora_spreading_factor);
  }
  else {
    snprintf(buf, sizeof(buf), "%.1f SF%u | RX %.0f dBm SNR %.1f",
             lora_frequency, (unsigned)lora_spreading_factor,
             lora_last_rssi, lora_last_snr);
  }
  lv_label_set_text(lora_signal_label, buf);
}

// Bring the modem up for the configured raw settings. Output power and current
// limit belong after begin(): SX1262::begin() calls setCurrentLimit(60) and
// setOutputPower(cfg.power) itself, so a limit applied before begin is gone by
// the time it returns - which is why 22 dBm never reached the antenna.
static void loraApply() {
  loraApplyRequested = false;
  loraTxPending = false;
  operationDone = false;
  // A pending listen-before-talk retry belongs to the old settings; a re-apply
  // must not resurrect it on the new channel.
  loraPendingPayload = "";
  loraPendingAt = 0;
  loraPendingTries = 0;
  lora_has_signal = false;
  loraSignalDirty = true;
  int state = radio.begin(lora_frequency, lora_bandwidth, lora_spreading_factor, 7,
                          RADIOLIB_SX126X_SYNC_WORD_PRIVATE, lora_tx_power, 8, 1.6, false);
  if (state != RADIOLIB_ERR_NONE) {
    hasRadio = false;
    loraBegun = false;
    Serial.printf("[lora] init failed (%d) at %.3f MHz\n", state, lora_frequency);
    return;
  }
  radio.setOutputPower(lora_tx_power);                              // begin() reset it
  radio.setCurrentLimit(lora_tx_power >= 20 ? 140.0 : 80.0);
  radio.setDio1Action(setFlag);
  hasRadio = true;
  loraBegun = true;
  // Arm the receive side only after the modem is configured; the listen state
  // follows the saved Receive toggle.
  if (loraChatReceiver) {
    radio.startReceive();
  }
  else {
    radio.sleep();
  }
  Serial.printf("[lora] up: %.3f MHz SF%u BW%.1f %d dBm\n", lora_frequency,
                (unsigned)lora_spreading_factor, lora_bandwidth, (int)lora_tx_power);
}

// The listen-before-talk path, shared by a fresh send and the pending retry in
// loraService(). The SX1262 can CAD, so a message waits out a busy channel
// instead of talking over a packet already in the air. One payload is held; each
// try is bounded, then dropped and the receive state is re-armed. Returns true
// when the frame was started or is queued for a retry, false when it could not
// go out at all.
static bool loraQueuePayload(const String &payload) {
  if (!hasRadio || !loraBegun || payload.length() == 0) {
    return false;
  }
  int16_t cad = radio.scanChannel();
  // scanChannel() is blocking and its CAD_DONE also fires DIO1, so the flag it
  // leaves behind is not a received packet.
  operationDone = false;
  if (cad == RADIOLIB_LORA_DETECTED) {
    loraPendingPayload = payload;
    if (loraPendingTries < 255) { loraPendingTries++; }
    if (loraPendingTries <= 4) {
      loraPendingAt = millis() + 80 + (esp_random() % 120);
      Serial.printf("[lora] channel busy, retrying (%u)\n", (unsigned)loraPendingTries);
    }
    else {
      Serial.printf("[lora] channel busy, dropped after %u tries\n", (unsigned)loraPendingTries);
      loraPendingPayload = "";
      loraPendingTries = 0;
      // The CAD put the radio in standby; a dropped message must not leave it
      // deaf for the next packet.
      radio_follow_receive(true);
    }
    return true;
  }
  if (cad != RADIOLIB_CHANNEL_FREE) {
    // CAD could not answer; a message is better late than never
    Serial.printf("[lora] channel scan failed (%d); sending anyway\n", cad);
  }
  loraTxPending = true;
  loraTxAt = millis();
  operationDone = false;
  // A send can be asked for while Receive is off (the radio is parked in sleep),
  // so bring it to standby first: SET_TX must not be issued from a sleeping chip.
  radio.standby();
  // RadioLib's startTransmit takes a non-const reference
  String out = payload;
  int st = radio.startTransmit(out);
  if (st != RADIOLIB_ERR_NONE) {
    loraTxPending = false;
    Serial.printf("[lora] transmit start failed (%d)\n", st);
    radio_follow_receive(true);
    return false;
  }
  loraPendingPayload = "";
  loraPendingTries = 0;
  Serial.printf("[lora] queued %u bytes\n", (unsigned)payload.length());
  return true;
}

// One raw transmit. startTransmit() is asynchronous: the frame is done when
// DIO1 fires and loraService() calls finishTransmit(), so this only arms it and
// returns. A second send while a transmit is in flight or a busy-channel retry
// is waiting is refused, and the payload is bounded to what the SX1262 holds in
// one frame. A busy channel accepts the send and holds it for the retry.
static bool loraSend(const String &payload) {
  if (!hasRadio || !loraBegun || payload.length() == 0 || payload.length() > 240) {
    Serial.printf("[lora] send refused (%u bytes, radio %d)\n",
                  (unsigned)payload.length(), (int)(hasRadio && loraBegun));
    return false;
  }
  if (loraTxPending) {
    Serial.println("[lora] send refused: a transmit is already in flight");
    return false;
  }
  if (loraPendingPayload.length()) {
    Serial.println("[lora] send refused: a retry is already pending");
    return false;
  }
  loraPendingTries = 0;
  return loraQueuePayload(payload);
}

// A packet id already in the ring is a duplicate that must not file twice.
static bool loraSeen(const String &id) {
  for (uint8_t i = 0; i < 8; i++) {
    if (lora_seen_ids[i] == id) {
      return true;
    }
  }
  return false;
}

static void loraRemember(const String &id) {
  lora_seen_ids[lora_seen_head] = id;
  lora_seen_head = (lora_seen_head + 1) % 8;
}

// The loop's half of the radio. A transmit finishes when its DIO1 arrives; a
// DIO1 that never comes must not leave the radio in TX for ever, so a pending
// transmit times out and the radio goes back to listening. The status line is
// refreshed here because it depends on values the receive path updates.
static void loraService() {
  if (loraApplyRequested) {
    loraApply();
  }
  // The long-chat transport runs even with the modem down: a message already
  // reassembled still has to reach the house.
  loraLongService();
  if (!hasRadio || !loraBegun) {
    if (loraSignalDirty) {
      loraSignalWriter();
    }
    return;
  }
  if (operationDone && loraTxPending) {
    // The DIO1 was this transmit finishing, not a packet arriving.
    loraTxPending = false;
    operationDone = false;
    radio.finishTransmit();
    radio_follow_receive(true);
    Serial.println("[lora] transmit done");
    return;
  }
  // A payload the channel was busy for waits here, then re-enters the CAD path
  // (which either starts the transmit or schedules the next jittered try).
  if (loraPendingPayload.length() && millis() >= loraPendingAt) {
    String pending = loraPendingPayload;
    loraQueuePayload(pending);
  }
  if (loraTxPending && millis() - loraTxAt > 5000) {
    loraTxPending = false;
    radio.finishTransmit();
    radio_follow_receive(true);
    Serial.println("[lora] transmit timeout; back to listening");
  }
  if (loraSignalDirty) {
    loraSignalWriter();
  }
}

// Everything that happens to a complete packet, whether it arrived as one frame
// or was rebuilt from the fragments of a long chat. The caller has already put
// the radio back into receive, so this only parses and files.
static void loraDispatchPacket(const String& str) {
  JSONVar js = JSON.parse(str);
  // A long-chat fragment or an ack is transport, not a message: consume it here
  // so the chat/ssid/telephone branches only ever see a whole payload.
  if (loraLongHandle(js)) { return; }
  String string = JSON.stringify(js);
  Serial.println(str);
  String id = (const char *)js["i"];
  String ssid_check = (const char *)js["ap_ssid"];
  String msg_check = (const char *)js["msg"];
  String chat_check = (const char *)js["m"];
  // A packet carrying an id this watch already fielded is a second hop; the
  // receive was already re-armed, so it is simply dropped. A packet with no id
  // is an older sender and still files.
  if (id.length() && loraSeen(id)) {
    Serial.println("[lora] duplicate packet ignored");
    return;
  }
  if (id.length()) {
    loraRemember(id);
  }
  if (chat_check != "") {
    String username = js["u"];
    String message = js["m"];
    long timestamp = (long)js["t"];
    Serial.printf("[lora] chat id=%s t=%ld\n", id.c_str(), timestamp);
    Serial.println(str);
    if (authorization != "") {
      String request = "https://" + homebaseIP + "/watch/chat_received?message=" + urlEncode(message) + "&username=" + urlEncode(username);
      // A mesh copy names its id and transport so the house can tell a relayed
      // chat from a direct one, and a second hop is still filed once.
      if (id.length()) {
        request += "&uuid=" + urlEncode(id) + "&contact=lora&transport=mesh";
      }
      Serial.println(request);
      String information = https_request(request);
      Serial.println(information);
    }
  }
  else if (ssid_check != "") {
    Serial.println("Got an ssid " + ssid_check);
    ssid = (const char *)js["ap_ssid"];
    password = (const char *)js["ap_password"];

    webserver_enabled = true;
    wifi_server();
    delay(1000);
    // Serial.print("Transmitting...");

    JSONVar returner;
    returner["time"] = timestamp_maker();
    String returns = JSON.stringify(returner);
 //   radio.startTransmit(returns);
 //   Serial.println(returns);
 //   delay(1000);
  }
  else if (msg_check != "") {
    buttonMillis = millis();
    lastMillis = millis();
    pmuIrq = true;
    String app = (const char *)js["app"];

    Serial.println("Got a message: " + msg_check);
    JSONVar result = JSON.parse(https_request(
      "https://" + homebaseIP +
      "/watch/telephone_msg?timestamp=" + timestamp_maker() +
      "&msg=" + msg_check + "&app=" + app
    ));
    String rs = JSON.stringify(result);
    Serial.println(rs);
  }
}

void readRadio() {
  if (!hasRadio || !operationDone) {
    return;
  }
  // A transmit's DIO1 looks exactly like a received packet's; loraService()
  // finishes a pending transmit, so readRadio only ever files a receive.
  if (loraTxPending) {
    return;
  }
  operationDone = false;
  String str;
  int state = radio.readData(str);
  if (state != RADIOLIB_ERR_NONE) {
    // A spurious DIO1 (or a CRC-dropped frame) still has to put the radio back
    // into receive, or the next packet is missed.
    Serial.printf("[lora] readData failed (%d); re-arming receive\n", state);
    radio.startReceive();
    return;
  }
  // Read the figures before the radio is put back into receive: they describe
  // the packet that just arrived, not whatever the next one will be.
  lora_last_rssi = radio.getRSSI();
  lora_last_snr = radio.getSNR();
  lora_has_signal = true;
  loraSignalDirty = true;
  Serial.printf("[lora] rx %u bytes rssi %.1f dBm snr %.1f dB\n",
                (unsigned)str.length(), lora_last_rssi, lora_last_snr);
  loraBenchRx(str.length(), lora_last_rssi, lora_last_snr);
  radio.startReceive();
  loraDispatchPacket(str);
}
// What this device is, advertised over mDNS so the Dev panel names it the moment
// it joins (see the server's subs::mdns_devices): purpose, model and abilities, on
// _jawnos._tcp. setup() silences the responder's log and primes the console lock
// its log path needs, which is what made it safe to keep.
#define JAWNOS_CAPS "screen,touch,button,crown,mic,speaker,imu,steps,vibe,ble,wifi,lora"

static bool jawnos_mdns_up = false;
static void jawnos_mdns_start() {
  if (jawnos_mdns_up || WiFi.status() != WL_CONNECTED) { return; }
  String chip_id = chip_id_maker();
  String host = "jawn-" + chip_id;
  if (!MDNS.begin(host.c_str())) {
    Serial.println("[mdns] begin failed");
    return;
  }
  MDNS.addService("jawnos", "tcp", 3000);
  MDNS.addServiceTxt("jawnos", "tcp", "chip_id", chip_id.c_str());
  MDNS.addServiceTxt("jawnos", "tcp", "name", name.c_str());
  MDNS.addServiceTxt("jawnos", "tcp", "purpose", "watch");
  MDNS.addServiceTxt("jawnos", "tcp", "model", "T-Watch S3");
  MDNS.addServiceTxt("jawnos", "tcp", "caps", JAWNOS_CAPS);
  MDNS.addServiceTxt("jawnos", "tcp", "port", "3000");
  // the Bluetooth address, so the server can bridge this watch without waiting on
  // a /device_query (bluetooth_sender connects the daemon to it)
  uint8_t bmac[6];
  if (esp_read_mac(bmac, (esp_mac_type_t)2) == ESP_OK) {
    char mstr[18];
    sprintf(mstr, "%02X:%02X:%02X:%02X:%02X:%02X", bmac[0], bmac[1], bmac[2], bmac[3], bmac[4], bmac[5]);
    MDNS.addServiceTxt("jawnos", "tcp", "mac", (const char *)mstr);
  }
  jawnos_mdns_up = true;
  Serial.println("[mdns] jawnos._tcp up as " + host);
}

void wifi_server() {
  if (ssid == "" && password == "") {
    wifi_enabled = false;
    return;
  }
  if (wifi_enabled == true) {
    // A cold start needs the mode set before begin(): on a watch that had never
    // joined, WiFi.begin() alone left the radio off (status 254) with correct
    // credentials. The deck's wifi_start_async() does the same. A push that
    // names another network must also drop the live link, or begin() is skipped
    // and the new credentials never take over (the deck's /wifi_update
    // disconnects first).
    bool rejoin = (WiFi.status() != WL_CONNECTED) || (WiFi.SSID() != ssid);
    if (rejoin) {
      WiFi.mode(wifi_ap_enabled ? WIFI_AP_STA : WIFI_STA);
      if (WiFi.status() == WL_CONNECTED) {
        WiFi.disconnect();
        delay(200);
      }
      WiFi.begin(ssid, password);
    }
    int tryDelay = 420;
    int numberOfTries = 12;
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
          // this join was asked for by a bridge push: make it durable now that
          // it works (the BLE handler never touches flash, and this is the UI
          // core, where configSave() is safe)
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
        // the ssid only: this line used to print the password too
        Serial.println("Wifi failed to connect " + ssid);
        wifi_save_pending = false;
        WiFi.disconnect();
        wifi_enabled = false;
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

// A real light sleep must be entered with the WiFi stack, the web server and
// mDNS down. Left up, esp_light_sleep_start() hangs in its critical section
// after a while and the RTC watchdog resets the watch (reason 7, last "ls
// woke"/"ls nap"). The deck sleeps this way; the watch kept the link.
static bool wifi_slept_down = false;

void wifi_down_for_nap() {
  if (WiFi.status() != WL_CONNECTED && !webserver_enabled && !jawnos_mdns_up) {
    return;
  }
  if (webserver_enabled) {
    server.stop();
    webserver_enabled = false;
  }
  if (jawnos_mdns_up) {
    MDNS.end();
    jawnos_mdns_up = false;
  }
  WiFi.disconnect(true);
  WiFi.mode(WIFI_OFF);
  wifi_slept_down = true;
}

void wifi_wake_from_nap() {
  if (!wifi_slept_down) {
    return;
  }
  wifi_slept_down = false;
  if (!wifi_enabled || ssid.length() == 0) {
    return;
  }
  WiFi.mode(wifi_ap_enabled ? WIFI_AP_STA : WIFI_STA);
  if (wifi_ap_enabled) {
    accesspoint_start();
  }
  // begin() is asynchronous; loop() starts the server and mDNS once the link is
  // up, so the screen wake is not held for the join.
  WiFi.begin(ssid.c_str(), password.c_str());
  wifi_restore_pending = true;
}

void wifi_restore_tick() {
  if (wifi_restore_pending && WiFi.status() == WL_CONNECTED) {
    wifi_restore_pending = false;
    if (!wifi_ap_enabled) {
      server.begin();
      webserver_enabled = true;
    }
    jawnos_mdns_start();
  }
}

void homebasePing() {
  if (wifi_enabled == true && buttoned_before) {
    String https = https_request(
      "https://" + homebaseIP + "/watch/alive?millis=" + millis()
    );
    JSONVar alive;
    if (https != "failure") {
      alive = JSON.parse(https);
    }
  }
}

void notifications_processor() {
  double next_time = 0;
  String check = "no";
  long timestamp = timestamp_maker();
  wakeup_time = 0;
  // arm from scratch: an all-past list used to leave the old deadline (and the
  // slot it pointed at) behind
  next_notification = 0;
  next_notification_index = -1;
  int length = notifications.length();
  if (length > 0) {
    for (int i = 0; i < length; i++) {

      String times = notifications[i]["timestamp"];
      long ts = times.toInt();
      if (timestamp < ts) {
        if (check == "no") {
          check = "yes";
          Serial.println("checking");
          wakeup_time = (double)notifications[i]["next_time"];
          next_notification = ts;
          next_notification_index = i;
        }
      }
      else {
        notifications[i] = undefined;
      }
    }
  }
}

// Copy one fired notification into the small review ring. The newest is at
// notify_memory_head - 1, which notification_memory_get(0) returns.
static void notification_remember(String title, String text, String when, uint32_t colour) {
  NotifyMemory &m = notify_memory[notify_memory_head];
  snprintf(m.title, sizeof(m.title), "%s", title.c_str());
  snprintf(m.text, sizeof(m.text), "%s", text.c_str());
  snprintf(m.when, sizeof(m.when), "%s", when.c_str());
  m.colour = colour;
  notify_memory_head = (notify_memory_head + 1) % NOTIFY_HISTORY_MAX;
  if (notify_memory_count < NOTIFY_HISTORY_MAX) {
    notify_memory_count++;
  }
}

// `i` is a review index: 0 is the newest notification, 1 the one before it.
static NotifyMemory *notification_memory_get(int i) {
  if (i < 0 || i >= notify_memory_count) {
    return nullptr;
  }
  int slot = (notify_memory_head - 1 - i + 2 * NOTIFY_HISTORY_MAX) % NOTIFY_HISTORY_MAX;
  return &notify_memory[slot];
}

void notification_display(JSONVar n) {
  String title = n["title"];
  if (title.length() == 0) {
    return;
  }
  String text = n["notification"];
  String when = n["formatted_time"];
  uint32_t colour = 0xFFFFFF;
  JSONVar rgb = n["rgb"];
  if (rgb.length() >= 3) {
    colour = ((uint32_t)(uint8_t)rgb[0] << 16)
           | ((uint32_t)(uint8_t)rgb[1] << 8)
           |  (uint32_t)(uint8_t)rgb[2];
  }
  // the console is the only record of a wake that happened with the screen off
  // (and the cable cannot be attached through a light sleep), so name the
  // notification it fired for
  Serial.printf("[notify] %s: %s\n", title.c_str(), text.c_str());
  notification_remember(title, text, when, colour);
  // Show it in the clock room's review lines, not a modal message box: the box
  // was wider than the 240 px panel, sat over the bottom row, had no close, and
  // outlived the screen it covered. The review leaves every button reachable and
  // a tap on the face dismisses it (notification_dismiss).
  notification_view = 0;
  notification_viewing = 1;
  clock_writer();
  wakeup();
}

void wakeup() {
  // Serial.println("Wakeup");
  watch.setBrightness(brightnessLevel);
  //display_exit();
  buttonMillis = millis();
  lastMillis = millis();
  pmuIrq = false;
  watch.setHapticEffects(vibrateLevel);
  watch.vibrator();

  
}

// ---- the watch face ----------------------------------------------------------
// The old fork drew this text straight onto the panel with TFT_eSPI; LVGL owns the
// screen now, so the same lines are labels that get refreshed in place.
static lv_obj_t *face_label_maker(int x, int y, const lv_font_t *font, lv_color_t colour,
                                  int width = 0, lv_align_t align = LV_ALIGN_TOP_LEFT)
{
  lv_obj_t *label = lv_label_create(lv_scr_act());
  if (width > 0) {
    lv_obj_set_width(label, width);
    lv_label_set_long_mode(label, LV_LABEL_LONG_DOT);  // text never runs off the panel
  }
  if (align == LV_ALIGN_TOP_LEFT) {
    lv_obj_set_pos(label, x, y);
    lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_LEFT, LV_PART_MAIN);
  }
  else {
    lv_obj_align(label, align, x, y);
    lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_CENTER, LV_PART_MAIN);
  }
  lv_obj_set_style_text_font(label, font, LV_PART_MAIN);
  lv_obj_set_style_text_color(label, colour, LV_PART_MAIN);
  lv_label_set_text(label, "");
  return label;
}

static void face_forget()
{
  face_date = nullptr;
  face_time = nullptr;
  face_sec = nullptr;
  face_steps = nullptr;
  face_battery = nullptr;
  face_percent = nullptr;
  face_name = nullptr;
  face_ip = nullptr;
  face_gw = nullptr;
  face_bt = nullptr;
  face_ap = nullptr;
  face_apgw = nullptr;
  face_presidente = nullptr;
  for (int i = 0; i < 4; i++) {
    notification_lines[i] = nullptr;
  }
}

// A tap anywhere the buttons do not cover dismisses the notification review.
// Events do not bubble, so a press on Clk/Rom/Set/Net or the control row keeps
// its own click and this only fires on the open face.
static void notification_dismiss(lv_event_t *e) {
  if (notification_viewing == 1 && jw_room == "watch") {
    notification_viewing = 0;
    clock_writer();
  }
}

void watch_face_maker()
{
  if (face_time) {
    return;                     // already on this screen
  }
  // the room swipe; the screen object outlives lv_obj_clean, so once
  static bool gesture_registered = false;
  if (!gesture_registered) {
    gesture_registered = true;
    lv_obj_add_event_cb(lv_scr_act(), screen_gesture, LV_EVENT_GESTURE, NULL);
  }
  // ... and the same once for the notification review's tap-to-dismiss. The
  // screen is not clickable by default, so give it that flag first.
  static bool dismiss_registered = false;
  if (!dismiss_registered) {
    dismiss_registered = true;
    lv_obj_add_flag(lv_scr_act(), LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(lv_scr_act(), notification_dismiss, LV_EVENT_CLICKED, NULL);
  }
  // the panel only scrolls up and down, sideways nothing is allowed to stick out
  lv_obj_set_scroll_dir(lv_scr_act(), LV_DIR_VER);

  // status bar along the top: the battery (or, off the clock room, the time) on
  // the left, and the serving machine's name hard against the right edge - the
  // label sizes itself, so its LAST character sits 2 px from the edge whatever
  // the name is. The label box is auto-width for exactly that.
  face_battery = face_label_maker(10, 4, &lv_font_montserrat_16, lv_color_hex(0x00FF00));
  face_percent = face_label_maker(42, 4, &lv_font_montserrat_16, lv_color_hex(0x00FF00), 14);
  face_name = face_label_maker(-2, 4, &lv_font_montserrat_14, lv_color_hex(0x00FF00), 0, LV_ALIGN_TOP_RIGHT);

  // the clock, centred under the status bar; the digits come from clock_font
  // (72 px). The label box is nudged left so the seconds fit beside it.
  face_date = face_label_maker(0, 26, &lv_font_montserrat_16, lv_color_hex(0xFFE000), 220, LV_ALIGN_TOP_MID);
  face_time = face_label_maker(-10, 44, &clock_font, lv_color_hex(0xFFE000), 220, LV_ALIGN_TOP_MID);

  // the seconds sit right beside the clock (same 24 px, vertically centred on
  // it); the step count is small and out of the way in the top-right corner
  face_sec = face_label_maker(-4, 70, &lv_font_montserrat_24, lv_color_hex(0xFFE000), 0, LV_ALIGN_TOP_RIGHT);
  face_steps = face_label_maker(-8, 26, &lv_font_montserrat_14, lv_color_hex(0x5afcdd), 0, LV_ALIGN_TOP_RIGHT);

  // the net room; ip_writer() blanks these rows everywhere else
  face_ip = face_label_maker(20, 140, &lv_font_montserrat_16, lv_color_hex(0xFFFFFF), 100);
  face_gw = face_label_maker(130, 140, &lv_font_montserrat_16, lv_color_hex(0xFFFFFF), 100);
  face_ap = face_label_maker(20, 160, &lv_font_montserrat_16, lv_color_hex(0xFFFFFF), 100);
  face_apgw = face_label_maker(130, 160, &lv_font_montserrat_16, lv_color_hex(0xFFFFFF), 100);
}

// The Wigi count last drawn, so a 1 Hz poll does not rewrite an unchanged label.
static int wigi_shown = -1;

void display_exit( void ) {
  lv_obj_clean ( lv_scr_act() ); // Clean objects from current screen.
  lv_obj_invalidate( lv_scr_act() ); // Invalidate objects for redraw.
  face_forget();
  lora_signal_label = nullptr;  // the Radio tab's label died with lv_obj_clean
  loraSignalDirty = true;       // a rebuilt tab repaints from the live state
  wigi_count_label = nullptr;   // the Wigi button died with lv_obj_clean
  wigi_btn = nullptr;           // and so did the button itself
  wigi_shown = -1;              // a rebuilt button starts from its own label
  combtn = nullptr;             // the clock row's buttons are rebuilt on return
  // ... and so did the bottom row and the room's buttons
  btn1 = btn2 = btn3 = btn4 = btn5 = btn6 = nullptr;
  for (int i = 0; i < ROOM_BUTTON_SLOTS; i++) { room_button_obj[i] = nullptr; }
  button_feedback_forget();
  ble_room_requested_at = 0;    // leaving the room: cancel an unanswered request
  button_writer();
//  time_writer("now");
}

// With Bluetooth up the panel's DMA buffers get starved for a moment, and a
// dropped SPI transfer leaves that region holding the previous room's pixels
// (LVGL believes the frame went out, so nothing ever repaints it). Every room
// draw ends with two full passes: whatever the first lost, the second redraws.
void full_refresh() {
  lv_obj_invalidate(lv_scr_act());
  lv_task_handler();
  lv_obj_invalidate(lv_scr_act());
  lv_task_handler();
}

long timestamp_maker() {
  struct tm timeinfo;
  watch.rtc.getDateTime(&timeinfo);

  time_t timestamp = mktime(&timeinfo);
  long ts = (long)timestamp;
  if (offset) {
    ts = timestamp - rtc.offset;
  }
  return ts;
}

void time_writer(char * situation) {
  if (millis() - lastMillis > 1000 || situation == "now") {
    lastMillis = millis();
    if (notification_viewing == 1) {
      notification_review();
    }
    else {
      struct tm timeinfo;
      // Get the time C library structure
      watch.rtc.getDateTime(&timeinfo);
      size_t written_date = strftime(bufdate, 64, "%a %b %d %Y", &timeinfo);
      size_t written_time = strftime(buftime, 64, "%H:%M", &timeinfo);
      size_t written_sec = strftime(bufsec, 64, "%S", &timeinfo);
      if (face_date && written_date != 0) {
        lv_label_set_text(face_date, bufdate);
      }
      if (face_time && written_time != 0) {
        lv_label_set_text(face_time, buftime);
      }
      if (face_sec && written_sec != 0) {
        lv_label_set_text(face_sec, bufsec);
      }
      if (face_steps && stepCounter == true) {
        lv_label_set_text_fmt(face_steps, "%u", (unsigned)steps);
      }
    }
  }
}

// The room views used to carry a red LED and a count for taps that could not be
// delivered; they crowded the buttons down there, so the indicator lives on the
// Net page's Wigi button instead: the count rides in its label and the button
// turns red while anything is waiting. `wigi_shown` keeps a 1 Hz poll from
// rewriting (and redrawing) the same label, and is reset when the button is
// rebuilt.
void update_wigi_indicator() {
  if (!wigi_count_label) {
    return;
  }
  int pending = wigi.length();
  if (pending == wigi_shown) {
    return;
  }
  wigi_shown = pending;
  if (pending > 0) {
    lv_label_set_text_fmt(wigi_count_label, "Wigi %d", pending);
    if (wigi_btn) {
      lv_obj_set_style_bg_color(wigi_btn, lv_color_hex(0xde2716), LV_PART_MAIN);
    }
  }
  else {
    lv_label_set_text(wigi_count_label, "Wigi");
    if (wigi_btn) {
      lv_obj_set_style_bg_color(wigi_btn, lv_color_hex(0x27de16), LV_PART_MAIN);
    }
  }
}

void ip_writer() {
  if (face_bt) {
    // the net room's BT line: the bridge's own name when it sent one, else
    // the address the connect event carried, else the state of the radio.
    // The style is set only when the state changes: a style write invalidates
    // the label, and this runs on every ~5 ms pass.
    static int bt_state = -1;   // -1 unknown, else 0 off / 1 linked / 2 waiting / 3 starting
    char bt_line[64];
    int state;
    if (bt_enabled == false) {
      state = 0;
      snprintf(bt_line, sizeof(bt_line), "BT: off");
    }
    else if (deviceConnected) {
      state = 1;
      const char *who = ble_peer_name[0] ? ble_peer_name : (ble_peer_addr[0] ? ble_peer_addr : "?");
      snprintf(bt_line, sizeof(bt_line), "BT: %s", who);
    }
    else if (ble_radio_up) {
      state = 2;
      snprintf(bt_line, sizeof(bt_line), "BT: waiting");
    }
    else {
      state = 3;
      snprintf(bt_line, sizeof(bt_line), "BT: starting");
    }
    if (state != bt_state) {
      bt_state = state;
      static const uint32_t bt_colours[] = { 0xb0b0b0, 0x00FF00, 0xFFE000, 0xFFFFFF };
      lv_obj_set_style_text_color(face_bt, lv_color_hex(bt_colours[state]), LV_PART_MAIN);
    }
    label_set_if_changed(face_bt, bt_line);
  }
  // The Wigi button lives on the Net page, whose per-second tick is here (the
  // clock's time_writer does not run off the clock room). Throttled, and
  // update_wigi_indicator skips an unchanged count.
  static uint32_t wigi_at = 0;
  if (wigi_count_label && millis() - wigi_at >= 1000) {
    wigi_at = millis();
    update_wigi_indicator();
  }
  if (!face_ip) {
    return;
  }
  // the addresses only belong on the screen in the net room; everywhere else the
  // row stays blank so it cannot sit on top of a room's buttons
  if (jw_room != "net") {
    label_set_if_changed(face_ip, "");
    label_set_if_changed(face_gw, "");
    label_set_if_changed(face_ap, "");
    label_set_if_changed(face_apgw, "");
    return;
  }
  IPAddress ip = WiFi.localIP();
  sprintf(bufIP, "%d.%d.%d.%d", ip[0], ip[1], ip[2], ip[3]);
  IPAddress gw_ip = WiFi.gatewayIP();
  sprintf(bufgwIP, "%d.%d.%d.%d", gw_ip[0], gw_ip[1], gw_ip[2], gw_ip[3]);
  label_set_if_changed(face_ip, bufIP);
  label_set_if_changed(face_gw, bufgwIP);
  if (wifi_ap_enabled) {
    apIP = WiFi.softAPIP();
    // the soft AP is its own gateway on this little subnet
    sprintf(bufapIP, "%d.%d.%d.%d", apIP[0], apIP[1], apIP[2], apIP[3] );
    sprintf(bufapgwIP, "%d.%d.%d.%d", apIP[0], apIP[1], apIP[2], apIP[3] );
    label_set_if_changed(face_ap, bufapIP);
    label_set_if_changed(face_apgw, bufapgwIP);
  }
  else {
    label_set_if_changed(face_ap, "");
    label_set_if_changed(face_apgw, "");
  }
}

void button_writer() {
  // Built once per screen: remote_room() used to call this after display_exit()
  // had already built the row, leaving a second set of buttons and labels behind
  // on every room entry.
  if (btn1) { return; }
  watch_face_maker();

  btn1 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn1, touch_button1, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn1, 65, 190 );
  lv_obj_set_size(btn1, 50, 50 );
  lv_obj_set_style_bg_color(btn1, lv_color_hex(0xde2716), LV_PART_MAIN);

  lv_obj_t *l1;
  lv_color_t t1;
  t1 = lv_color_make(0,0,0);
  lv_obj_set_style_text_color(btn1, t1, LV_PART_MAIN);
  l1 = lv_label_create(btn1);
  lv_label_set_text(l1, "Rom");
  lv_obj_center(l1);

  btn2 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn2, touch_button2, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn2, 10, 190 );
  lv_obj_set_size(btn2, 50, 50 );
  lv_obj_set_style_bg_color(btn2, lv_color_hex(0xffca38), LV_PART_MAIN);

  lv_obj_t *l2;
  lv_color_t t2;
  t2 = lv_color_make(0,0,0);
  lv_obj_set_style_text_color(btn2, t2, LV_PART_MAIN);
  l2 = lv_label_create(btn2);
  lv_label_set_text(l2, "Clk");
  lv_obj_center(l2);

  btn3 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn3, touch_button3, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn3, 120, 190 );
  lv_obj_set_size(btn3, 50, 50 );
  lv_obj_set_style_bg_color(btn3, lv_color_hex(0xfa3ced), LV_PART_MAIN);

  lv_obj_t *l3;
  lv_color_t t3;
  t3 = lv_color_make(0,0,0);
  lv_obj_set_style_text_color(btn3, t3, LV_PART_MAIN);
  l3 = lv_label_create(btn3);
  lv_label_set_text(l3, "Set");
  lv_obj_center(l3);

  btn6 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn6, touch_button4, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn6, 175, 190 );
  lv_obj_set_size(btn6, 50, 50 );
  lv_obj_set_style_bg_color(btn6, lv_color_hex(0x1aacfd), LV_PART_MAIN);

  lv_obj_t *l6;
  lv_color_t t6;
  t6 = lv_color_make(0,0,0);
  lv_obj_set_style_text_color(btn6, t6, LV_PART_MAIN);
  l6 = lv_label_create(btn6);
  lv_label_set_text(l6, "Net");
  lv_obj_center(l6);
}


void https_download(fs::FS &fs, String url, String filename) {
  url = url_maker(url);
  Serial.println("In the https download");
  Serial.println(url);
  // Start from an empty file: FILE_APPEND is used below so binary bytes are
  // written with their exact length, but appending a new reply onto an old one
  // would leave the WAV's data chunk pointing at the previous clip.
  fs.remove(filename.c_str());
  // TLS checks the leaf against time(); the C library starts at 1970.
  clock_sync_system();
  connexion -> setCACert(HOUSE_CA_PEM);
  if (connexion) {
    {
      if (https.begin(*connexion, url)) {

        int httpCode = https.GET();
        Serial.println("Did a get");
        Serial.println(httpCode);
        if (httpCode > 0) {

          if (httpCode == HTTP_CODE_OK) {
            //  writeFile(FFat, filename.c_str(), "");

            int len = https.getSize();
            Serial.println(len);
            uint8_t buff[1024];
            File out = fs.open(filename.c_str(), FILE_APPEND);
            WiFiClient * stream = https.getStreamPtr();
            uint32_t dl_started = millis();
            // A reply fetch must never wedge the network stack: a peer that
            // stops mid-body is cut off after 15 s instead of spinning forever.
            while (https.connected() && (len > 0 || len == -1) && millis() - dl_started < 15000) {
              // read in chunks and write exactly the bytes read: appendFile's
              // file.print() treats the buffer as a C string, so binary data
              // (a WAV's NUL bytes) was truncated to a few bytes
              size_t size = stream->available();
              if (!size) { delay(1); continue; }
              int c = stream->readBytes(buff, ((size > sizeof(buff)) ? sizeof(buff) : size));
              if (c > 0 && out) { out.write(buff, c); }
              if (len > 0) {
                len -= c;
              }
            }
            if (out) { out.close(); }
          }
        }
      }
      https.end();

    }
  }
}

String chip_id_maker() {
  uint32_t chipId = 0;
  for(int i=0; i<17; i=i+8) {
    chipId |= ((ESP.getEfuseMac() >> (40 - i)) & 0xff) << i;
  }
  String chip_id = String(chipId);
  return chip_id;
}

String url_maker(String url) {
  String chip_id = chip_id_maker();
  long timestamp = timestamp_maker();
  // The token is base64 and may carry '+', '/', or '=', so escape it: the
  // route decoder turns an unescaped '+' into a space and the token stops
  // matching (the t-deck has always done this).
  url = url + "&edt=watch&chip_id=" + chip_id + "&authorization=" + urlEncode(authorization) + "&timestamp=" + timestamp;
  return url;
}

String https_request(String url, String method, String payloadData) {
  uint32_t started = millis();
  String answer = https_request_raw(url, method, payloadData);
  Serial.printf("[https] %u ms %s\n", millis() - started, url.c_str());
  return answer;
}

String https_request_raw(String url, String method, String payloadData) {
  // An empty homebase used to become "https:///" and the name lookup that
  // followed panicked the chip (a FreeRTOS assert inside lwip) whenever the
  // config had been wiped. Nothing to talk to means nothing to try.
  if (homebaseIP.length() == 0 || authorization.length() == 0) {
    return "failure";
  }
  // A TLS connect needs a live link: with the watch off WiFi (or the link
  // flapping) the connect itself is what asserts inside lwip's thread/mbox setup
  // and reboots the watch (see the notes, symbolised start_ssl_client). The watch
  // reports WiFi 254 = not connected, and every request here is to a LAN homebase,
  // so with no link there is nothing to reach - return before the TLS stack.
  if (WiFi.status() != WL_CONNECTED) {
    return "failure";
  }
  // A homebase that has gone away (a sleeping laptop) turns every request into a
  // TLS connect that times out. Hammering it -- a button press each time --
  // asserts inside lwip's thread/mbox setup and reboots the watch (the longer it
  // is tried, the more likely). Back off after a failure: the caller's fallback
  // (queue the tap, or hand it over BLE) is what a press should do while the
  // homebase is away.
  if ((int32_t)(millis() - homebase_down_until) < 0) {
    return "failure";
  }
  url = url_maker(url);
  Serial.println(url);
  // TLS checks the leaf against time(); the C library starts at 1970.
  clock_sync_system();
  // A stack client, not "new": one leaked WiFiClientSecure per request is what
  // ground the heap down until the panel's SPI DMA buffers stopped allocating.
  WiFiClientSecure connexion;
  connexion.setCACert(HOUSE_CA_PEM);
  bool reached = false;
  {
    HTTPClient https;
    https.setTimeout(4000);   // a slow homebase must not freeze the loop for long
    if (https.begin(connexion, url)) {
       Serial.println("est connection");
      int httpCode = https.GET();
      if (method == "POST") {
        Serial.println("Executing HTTPS POST...");
        httpCode = https.POST("");
      }
      String answer = "failure";
      if (httpCode > 0) {
        reached = true;
         Serial.printf("HTTPS GET code: %d\n", httpCode);
        if (httpCode == HTTP_CODE_OK) {
          answer = https.getString();
          // a room fetch is tens of KB: do not push the whole body at the
          // console (it wedged the USB-JTAG TX when nothing was reading)
          Serial.printf("[https] answer %u bytes\n", (unsigned)answer.length());
        }
      }
      else {
        writeFile(FFat, "/bootreport.txt", "failure");
      }
      https.end();
      homebase_down_until = reached ? 0 : millis() + 20000;
      return answer;
    }
  }
  homebase_down_until = millis() + 20000;
  return "failure";
}

