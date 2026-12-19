// ---- over the air updates -----------------------------------------------------
// The embedded panel posts a compiled .bin here over the LAN and the board reboots
// into it. The board has to have this in it once (flashed over USB); after that the
// panel can replace the firmware whenever there is a new build.
//
// The WebServer reads an upload one byte at a time and gives up after its 5 s
// client timeout. With the default modem sleep the radio stops draining the
// socket long enough to trip that timeout, so an image larger than the socket
// buffer could never be OTA'd. Quiet the sleep for the transfer only and put the
// mode the watch had back afterwards: it runs on a battery.
static wifi_ps_type_t ota_saved_ps = WIFI_PS_MIN_MODEM;
static bool ota_ps_quiet = false;

static void ota_sleep_restore() {
  if (ota_ps_quiet) {
    ota_ps_quiet = false;
    WiFi.setSleep(ota_saved_ps);
  }
}

void ota_upload() {
  HTTPUpload &upload = server.upload();
  if (upload.status == UPLOAD_FILE_START) {
    String rauth = server.header("authorization");
    if (rauth == "") { rauth = server.arg("authorization"); }
    if (authorization.length() == 0 || rauth != authorization) {
      ota_refused = true;
      Serial.println("ota: refused (authorization)");
      return;
    }
    Serial.println("ota: " + upload.filename);
    ota_saved_ps = WiFi.getSleep();
    ota_ps_quiet = true;
    WiFi.setSleep(WIFI_PS_NONE);
    if (!Update.begin(UPDATE_SIZE_UNKNOWN)) {
      Update.printError(Serial);
    }
  }
  else if (upload.status == UPLOAD_FILE_WRITE) {
    if (Update.write(upload.buf, upload.currentSize) != upload.currentSize) {
      Update.printError(Serial);
    }
  }
  else if (upload.status == UPLOAD_FILE_END) {
    if (Update.end(true)) {
      Serial.println("ota written");
    }
    else {
      Update.printError(Serial);
    }
    ota_sleep_restore();
  }
  else if (upload.status == UPLOAD_FILE_ABORTED) {
    ota_sleep_restore();
  }
}

// Apply the panel's voice mode onto the capture listener. A mode we have a model
// for ('vad' or a wake phrase) arms the listener (capture on speech / after the
// phrase); 'off' and unknown names disarm it and are logged - the round-trip from
// the Embedded panel shows up on the serial console.
static void voice_trigger_apply() {
  if (voice_models_has(voice_trigger)) {
    voiceCaptureEnabled = true;
  } else {
    voiceCaptureEnabled = false;
    if (voice_trigger.length() && voice_trigger != "off") {
      Serial.printf("[voice] no model for '%s'\n", voice_trigger.c_str());
    }
  }
  Serial.printf("[voice] mode=%s\n", voice_trigger.c_str());
}

// ---- boot overlay -------------------------------------------------------------
// A temporary full-screen LVGL overlay over the room button_writer() builds: the
// glowing Jawn logo and a progress bar advanced as the real boot stages finish.
// The logo is native little-endian RGB565 (see boot_logo.h) - do not byte-swap it.
#include "boot_logo.h"

static lv_image_dsc_t boot_logo_dsc = {
  // lv_image_header_t: magic, cf, flags, w, h, stride (bytes), reserved
  { LV_IMAGE_HEADER_MAGIC, LV_COLOR_FORMAT_RGB565, 0,
    BOOT_LOGO_W, BOOT_LOGO_H, BOOT_LOGO_W * 2, 0 },
  BOOT_LOGO_W * BOOT_LOGO_H * 2,
  (const uint8_t *)boot_logo,
  NULL,
  NULL,
};

static lv_obj_t *boot_overlay = NULL;
static lv_obj_t *boot_bar = NULL;

static void boot_show_overlay() {
  // The top layer, not the screen: configRestore() draws the room with
  // lv_obj_clean(lv_scr_act()), which would delete a screen child and leave
  // boot_bar dangling. The top layer survives the room rebuilds, like the
  // capture ring in jw_09.
  boot_overlay = lv_obj_create(lv_layer_top());
  lv_obj_remove_flag(boot_overlay, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_remove_flag(boot_overlay, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_set_pos(boot_overlay, 0, 0);
  lv_obj_set_size(boot_overlay, lv_pct(100), lv_pct(100));
  lv_obj_set_style_bg_color(boot_overlay, lv_color_hex(0x000000), LV_PART_MAIN);
  lv_obj_set_style_bg_opa(boot_overlay, LV_OPA_COVER, LV_PART_MAIN);
  lv_obj_set_style_border_width(boot_overlay, 0, LV_PART_MAIN);
  lv_obj_set_style_radius(boot_overlay, 0, LV_PART_MAIN);
  lv_obj_set_style_pad_all(boot_overlay, 0, LV_PART_MAIN);

  lv_obj_t *logo = lv_image_create(boot_overlay);
  lv_image_set_src(logo, &boot_logo_dsc);
  lv_obj_align(logo, LV_ALIGN_TOP_MID, 0, 35);

  boot_bar = lv_bar_create(boot_overlay);
  lv_obj_set_size(boot_bar, 160, 6);
  lv_obj_align(boot_bar, LV_ALIGN_BOTTOM_MID, 0, -30);
  lv_bar_set_range(boot_bar, 0, 100);
  lv_bar_set_value(boot_bar, 0, LV_ANIM_OFF);
  // dark track, yellow/gold fill (the Clk button's colour)
  lv_obj_set_style_bg_color(boot_bar, lv_color_hex(0x202020), LV_PART_MAIN);
  lv_obj_set_style_bg_opa(boot_bar, LV_OPA_COVER, LV_PART_MAIN);
  lv_obj_set_style_radius(boot_bar, 3, LV_PART_MAIN);
  lv_obj_set_style_bg_color(boot_bar, lv_color_hex(0xffca38), LV_PART_INDICATOR);
  lv_obj_set_style_bg_opa(boot_bar, LV_OPA_COVER, LV_PART_INDICATOR);
  lv_obj_set_style_radius(boot_bar, 3, LV_PART_INDICATOR);

  lv_task_handler();
}

static void boot_progress(int pct) {
  if (boot_bar && lv_obj_is_valid(boot_bar)) {
    lv_bar_set_value(boot_bar, pct, LV_ANIM_OFF);
  }
  lv_task_handler();
}

void jawn_setup() {
  const char *jawn_ota_headers[] = { "authorization" };
  server.collectHeaders(jawn_ota_headers, 1);
  Serial.begin(921600);
  // Never let the console block the UI. The USB-Serial/JTAG CDC write waits up
  // to 20 x 100 ms (2 s) per call when the host is not reading -- which is
  // exactly the state of a watch plugged into a computer with no serial monitor
  // open. The screen builders and the tap path print a few lines each, so a
  // switch or a press froze for seconds; a zero timeout drops the output
  // instead (best-effort logging).
  Serial.setTxTimeoutMs(0);
  // The mDNS stack logs from lwip's tcpip thread, and that thread's first console
  // write allocates the console's stdio lock; a failed malloc there aborts the
  // board (the deck hit exactly that). Prime the lock now, while the heap is
  // large, and leave the mDNS log off - nothing here reads it.
  esp_log_level_set("mdns", ESP_LOG_NONE);
  esp_log_level_set("mdns_networking", ESP_LOG_NONE);
  fprintf(stdout, "\n");
  fflush(stdout);

  watch.begin();
  watch.initMicrophone();

	taskMutex = xSemaphoreCreateMutex(); 

  xTaskCreatePinnedToCore(
    // 12 KB: this task parses the whole pushed payload (a room push is 25 KB of
    // JSON); 4 KB overflowed the stack and aborted the watch on 2026-10-09. The
    // compressed-payload inflate used to add ~10 KB more (miniz's state on the
    // stack), which is why this was briefly 20 KB -- but that permanent 8 KB
    // starved the LCD's SPI DMA pool and froze the display. The inflate keeps
    // its state in PSRAM now (see ble_inflate_if_zlib), so 12 KB holds.
    loop2, "Core0Task", 12288, NULL, 1, &Core0TaskHandle, 0
  );
  bleIncomingQueue = xQueueCreate(5, sizeof(String*));

  Serial.println("starting");
  // a doze or crown-press that ends in a reset is otherwise invisible here
  Serial.printf("[boot] reset reason: %d\n", (int)esp_reset_reason());
  if (crumb_magic == CRUMB_MAGIC) {
    // not cleared: a missed log line can be read back with the crumb command
    // (crumbs_dump has the whole ring and the heap at every mark)
    Serial.printf("[crumb] the reset happened after: %s\n",
                  crumb_tag[crumb_head][0] ? crumb_tag[crumb_head] : "(?)");
  }
  else {
    crumb_tag[0][0] = '\0';
  }
  // If loop2 stops feeding this, the chip reboots instead of hanging until a
  // hard reset (the 25 KB pushes have hung it, 2026-10-09); the panic dump
  // that follows names the task that stalled.
  esp_task_wdt_config_t twdt_cfg = {};
  twdt_cfg.timeout_ms = 20000;
  twdt_cfg.idle_core_mask = 0;
  twdt_cfg.trigger_panic = true;
  if (esp_task_wdt_init(&twdt_cfg) == ESP_ERR_INVALID_STATE) {
    esp_task_wdt_reconfigure(&twdt_cfg);
  }
  watch.setRotation(screenRotation);  
  setCpuFrequencyMhz(240);
  time_writer("now");

  settingSensor();

 //if (FORMAT_FFAT) FFat.format();
  if (!FFat.begin()) {
    Serial.println("FFat Mount Failed");
    return;
  }
  else {
    Serial.println("Mounted FFat partition");
    Serial.printf("Total space: %10u\n", FFat.totalBytes());
    Serial.printf("Free space: %10u\n", FFat.freeBytes());    
  }

  // The SX1262 is brought up later, once configRestore() has loaded the channel
  // and power the panel picked (loraApply() below). A begin() here would only be
  // reset by that one, and a failed begin no longer freezes the watch.

  beginLvglHelper(instance);
  lv_obj_set_style_bg_color(lv_scr_act(), lv_color_hex(0x000000), LV_PART_MAIN);


  // the old fork dropped to 80 MHz here and only came back up after a sleep; 240
  // is what the sleep handler restores anyway, so start there
  setCpuFrequencyMhz(240);
  button_writer();

  // temporary boot overlay on top of the room button_writer() just drew
  boot_show_overlay();
  boot_progress(20);

  settingPMU();
  // The journal's first row: a run that ends in a crash or a flat battery still
  // shows what the watch started from (jw_19).
  nap_log_write("boot");
  server.on("/", []() {
    String html = R"(
      <!DOCTYPE html>
      <html>
        <title>T-Watch Initial Config</title>
        <body style="text-align:center;position:fixed;top: 50%;left: 50%; transform: translate(-50%, -50%);">
          <form action="/initial_config" id="form" method="POST">
            <h1>T-Watch</h1>
            <h4>Wifi SSID</h4>
            <input name="wifi_ssid">
            <h4>Wifi Password</h4>
            <input name="wifi_password" type="password">
            <h4>AP SSID</h4>
            <input name="ap_ssid">
            <h4>AP Password</h4>
            <input name="ap_password" type="password">
            <br><br>
            <button type="submit" id="submit">Submit</button>
            <br><br>
            <div id="log"></div>
          </form>
        </body>
        <style>
          input { text-align:left; height: 28px; font-size: 20px; border-width: 1px; border: solid; border-radius: 5px; }	
          button { text-align:center; height: 34px; min-width: 30px; font-size: 20px; border-width: 1px; border: solid; border-radius: 5px; }
        </style>
        <script>
          const form = document.getElementById('form');
          const log = document.getElementById('log');
          function formSubmitted() {
            log.textContent = "Form Submitted! Restarting Networks";
          }
          form.addEventListener('submit', formSubmitted);
        </script>
      </html>
    )";
    server.send(200, "text/html", html);
  });
  server.on("/initial_config", []() {
    String t_ssid = server.arg("wifi_ssid");
    String t_password = server.arg("wifi_password");
    String t_ap_ssid = server.arg("ap_ssid");
    String t_ap_password = server.arg("ap_password");
    if (t_ap_password != "" && t_ap_ssid != "") {
      ap_password = t_ap_password;
      ap_ssid = t_ap_ssid;
      accesspoint_stop();
      delay(400);
      accesspoint_start();
    }
    if (t_ssid != "" && t_password != "") {
      ssid = t_ssid;
      password = t_password;
      WiFi.disconnect();
      delay(400);
      wifi_server();
    }
    
    configSave();
    server.send(200, "text/html", "<h1>Success!</h1><a href='/'>Back</a>");
    

  });
  server.on("/notification", []() {
    JSONVar note;
    note["title"] = server.arg("title");
    note["notification"] = server.arg("notification");
    notification_display(note);
    server.send(200, "text/plain", "this works as well");
  });
  server.on("/wifi_update", []() {
    String req = "https://" + homebaseIP + "/teletype/wifi_update?timestamp=" + timestamp_maker();
    // Serial.println(req);
    wifi_update = https_request(req);
    // Serial.println(wifi_update);
    JSONVar info = JSON.parse(wifi_update);
    if (ssid != (const char *)info["ssid"] || password != (const char *)info["password"]) {
      ssid = (const char *)info["ssid"];
      password = (const char *)info["password"];
      // This join must be durable. When no bridge holds the link the panel's
      // Update WiFi reaches the watch here; only wifi_server() writes the
      // picture, and it does so only for a pending save. Without this flag the
      // next boot restored the old network (the watch kept coming back to jawn
      // after being set to Digby Digs).
      wifi_save_pending = true;
      WiFi.disconnect();
      delay(400);
      wifi_server();
    }
    if (ap_ssid != (const char *)info["ap_ssid"] && ap_password != (const char *)info["ap_password"]) {
      ap_ssid = (const char *)info["ap_ssid"];
      ap_password = (const char *)info["ap_password"];
      // Serial.println(ssid);
      // Serial.println(password);
      // Serial.println(ap_ssid);
      // Serial.println(ap_password);
      accesspoint_stop();
      delay(400);
      accesspoint_start();
    }

    JSONVar pa;
    pa["ap_ssid"] = ap_ssid;
    pa["ap_password"] = ap_password;
    String public_announcement = JSON.stringify(pa);
  //  radio.startTransmit(public_announcement);
  //  server.send(200, "text/plain", "done");
  //  delay(1000);
    radio_follow_receive(true);
    server.send(200, "text/plain", "sent wifi info");
  });
  server.on("/send_telephone", []() {
    Serial.println("send telephone");
    String temp_authorization = server.arg("authorization");
    // the pairing token is never printed: it belongs in the request only
      Serial.println("in the temp auth");
      JSONVar m;
      m["msg"] = server.arg("msg");
      m["app"] = server.arg("app");
      String jsm = JSON.stringify(m);
      Serial.println("Sending msg: " + jsm);
      // loraSend() is asynchronous; loraService() in jawn_loop() finishes the
      // transmit when DIO1 fires and re-arms receive, so this route must not
      // block or touch the radio state itself.
      loraSend(jsm);
      server.send(200, "text/plain", "transmission sent");
      buttonMillis = millis();
      lastMillis = millis();
      pmuIrq = true;
  });
  
  server.on("/chat_received", []() {
    if (buttoned_before) {
      Serial.println(server.arg("s"));
      String s = server.arg("s");
      String uuid = server.arg("uuid");
      chat_grabber(s,uuid);
      server.send(200, "text/plain", "done");
    }
    else {
      server.send(200, "text/plain", "unknown");
    }
  });
  server.on("/device_query", []() {
    JSONVar g;
    String chip_id = chip_id_maker();
    g["chip_id"] = chip_id;
    JSONVar macs = printAllMacAddresses();
    g["mac_addresses"] = macs;
    g["SERVICE_UUID"] = SERVICE_UUID;
    g["CHARACTERISTIC_UUID_RX"] = CHARACTERISTIC_UUID_RX;
    g["CHARACTERISTIC_UUID_TX"] = CHARACTERISTIC_UUID_TX;
    g["name"] = name;
    g["uptime"] = millis();
    g["purpose"] = "watch";
    g["wigi"] = wigi;
    g["steps"] = stepped;
    // The face already reads these every loop; reporting them here lets the
    // house's levels view show the watch beside the machines, not just on it.
    int bp = (int)watch.getBatteryPercent();
    g["battery"] = bp;
    // getBattVoltage() already returns millivolts (XPowersLib reads the ADC into
    // a uint16_t); the house divides this by 1000 for display, so multiplying it
    // here reported 4,248,000 mV.
    g["battery_mv"] = (int)watch.getBattVoltage();
    g["battery_status"] = watch.isCharging() ? (bp >= 100 ? "full" : "charging") : "discharging";
    // The radio and receiver settings, so the panel can show what the watch is
    // actually doing (a stale config.json is visible here, not just in the UI).
    g["has_radio"] = hasRadio ? "on" : "off";
    g["lora_frequency"] = lora_frequency;
    g["lora_spreading_factor"] = lora_spreading_factor;
    g["lora_bandwidth"] = lora_bandwidth;
    g["lora_tx_power"] = lora_tx_power;
    g["lora_last_rssi"] = lora_last_rssi;
    g["lora_last_snr"] = lora_last_snr;
    espnow_status_json(g);
    JSONVar fileList = JSON.parse("[]");
    listJsonDir(FFat,"/", fileList);
    g["files"] = fileList;
    JSONVar jonfig = g;
    jonfig["ssid"] = undefined;
    jonfig["password"] = undefined;
    jonfig["ap_password"] = undefined;
    jonfig["ap_ssid"] = undefined;
    // This rail answers anyone on the LAN: the pairing token is not a diagnostic.
    jonfig["authorization"] = undefined;
    String gs = JSON.stringify(jonfig);    
    server.send(200, "text/plain", gs);

  });
  server.on("/delete_file", []() {
    String rauth = server.arg("authorization");
    Serial.println("in the deleter");
    if (authorization.length() > 0 && rauth == authorization) {
      String file = server.arg("file");
      Serial.println(file);
      deleteFile(FFat, file.c_str());
      server.send(200, "text/plain", "file deleted");

    }
  });
  server.on("/get_file", HTTP_GET, []() {
    // 1. Check authorization
    String rauth = server.arg("authorization");
    if (!(authorization.length() > 0 && rauth == authorization)) {
      server.send(401, "text/plain", "Unauthorized");
      return;
    }

    // 2. Get the requested filename
    String fileName = server.arg("file");
    if (fileName == "") {
        server.send(400, "text/plain", "Missing file parameter");
        return;
    }

    // Ensure the filename starts with a forward slash for SPIFFS/FFat compatibility
    if (!fileName.startsWith("/")) {
        fileName = "/" + fileName;
    }

    // 3. Attempt to open the file from FFat storage
    if (FFat.exists(fileName)) {
      File file = FFat.open(fileName, "r");
      
      // 4. Resolve the correct MIME header dynamically
      String contentType = getContentType(fileName);
      
      // 5. Stream the file directly to the client (very RAM efficient!)
      server.streamFile(file, contentType);
      
        // 6. Close the file immediately after streaming to prevent memory leaks
      file.close(); 
    } else {
        // Fallback if the file isn't found
      server.send(404, "text/plain", "File Not Found");
    }
  });

  server.on("/update", HTTP_POST, []() {
    server.sendHeader("Connection", "close");
    if (ota_refused) {
      ota_refused = false;
      server.send(403, "text/plain", "no");
      return;
    }
    server.send(200, "text/plain", Update.hasError() ? "failed" : "ok");
    delay(500);
    ESP.restart();
  }, ota_upload);

  server.on("/wigi", []() {
    String rauth = server.arg("authorization");
    if (authorization.length() > 0 && rauth == authorization) {

      JSONVar wigi_s;
      wigi_s["buttons"] = wigi;
      wigi_s["measures"]["steps"] = stepped;
      wigi_s["authorization"] = authorization;
      JSONVar fileList = JSON.parse("[]");
      listJsonDir(FFat,"/", fileList);
      wigi_s["files"] = fileList;
      long timestamp = timestamp_maker(); 

      wigi_s["timestamp"] = timestamp;
      String wigis = JSON.stringify(wigi_s);
      server.send(200,"text/plain", wigis);
      String resetter = "[]";
      wigi = JSON.parse(resetter);
      stepped = JSON.parse(resetter);
      watch.resetStepCounter();
      // the counter starts again from zero, so start the next batch there too
      // instead of recording the reset as a step
      steps = 0;
      sportsIrq = false;
      stepSampleMillis = millis();
    }
    else {
      server.send(200,"text/plain", "{}");
    }
  });
  server.on("/now_me", []() {
    // Only the holder of the stored token may rewrite the pairing; an empty
    // stored token is first contact, which is how the watch learns one.
    String rauth = server.arg("authorization");
    if (authorization.length() > 0 && rauth != authorization) {
      server.send(403, "text/plain", "no");
      return;
    }
    // an authenticated push may change the room shape but must not yank the
    // person off their page: remember it now, restore it once the params land
    now_me_page_remember();
    homebaseIP = server.arg("homebase");
    homebase = server.arg("ip");
    // This is the machine the person paired us to; a fallback House machine is
    // temporary, so this is the address a config save keeps and the one the
    // House task returns to when it answers again.
    homebase_preferredIP = homebaseIP;
    house_learn_json(server.arg("houses"));
    house_remember_preferred();
    house_last_scan = 0;
    authorization = server.arg("authorization");
    DEFAULT_SCREEN_TIMEOUT = server.arg("screen_timeout").toInt();
    long timestamp = server.arg("timestamp").toInt();
    // Time only moves forward: a replayed now_me (a retried relay, a stale queue)
    // must not walk the clock back. The room payload already applies this rule;
    // this path did not, and a late push moved the watch minutes into the past.
    long clock_now = timestamp_maker();
    if (clock_now < 1700000000L || timestamp + 60 >= clock_now) {
      rtc.setTime(timestamp);
    }
    else {
      Serial.printf("[rtc] stale now_me time ignored (%ld s behind)\n",
                    (long)(clock_now - timestamp));
    }
    offset = server.arg("offset").toInt();
    rtc.offset = offset;
    // correct the face's hardware RTC now, not only when a room payload comes
    // back (see clock_apply_to_face)
    clock_apply_to_face();
    Serial.println("Homebase: " + homebase);
    Serial.println("homebase ip:" + homebaseIP);
    
    room_count = server.arg("room_count").toInt();
  //  room_max = server.arg("room_max").toInt();
    { String vt = server.arg("voice_trigger"); if (vt.length()) { voice_trigger = vt; voice_trigger_apply(); } }
    { String vf = server.arg("voice_floor"); if (vf.length()) { voice_floor = vf; } }
    { String cn = server.arg("computer_name"); if (cn.length()) { computer_name = cn; } }
    // The raw LoRa channel: absent params leave the current value, and a value
    // the modem cannot use is ignored, so a partial push never resets the radio.
    {
      String lf = server.arg("lora_frequency");
      if (lf.length()) {
        float f = lf.toFloat();
        if (f >= 150.0 && f <= 960.0) { lora_frequency = f; loraApplyRequested = true; }
      }
    }
    {
      String sf = server.arg("lora_spreading_factor");
      if (sf.length()) {
        int v = sf.toInt();
        if (v >= 7 && v <= 12) { lora_spreading_factor = (uint8_t)v; loraApplyRequested = true; }
      }
    }
    {
      String bw = server.arg("lora_bandwidth");
      if (bw.length()) {
        float v = bw.toFloat();
        if (v == 125.0 || v == 250.0 || v == 500.0) { lora_bandwidth = v; loraApplyRequested = true; }
      }
    }
    {
      String tp = server.arg("lora_tx_power");
      if (tp.length()) {
        int v = tp.toInt();
        if (v >= 0 && v <= 22) { lora_tx_power = (int8_t)v; loraApplyRequested = true; }
      }
    }

    pmuIrq = true;
    buttoned_before = false;
    // Serial.println("now me in room " + room);
    b1_toggle, b2_toggle, b3_toggle, b4_toggle, b5_toggle, b6_toggle = 0;
     //call_the_president();
    now_me_page_restore();
    buttonMillis = millis();
    lastMillis = millis();
    setSportsFlag();
    settingPMU();
    pmuIrq = false;
    buttonMillis = millis();
    Serial.println("Called President at " + homebaseIP);
    server.send(200, "text/plain", "homebase ip is now " + homebaseIP);
  });
  // The manager's remote_send_http() road (lib/JawnOS/Domain/Remotes.pm) sends
  // a learned IR sequence here when its websocket frame did not land. The code
  // is the same comma-separated microseconds the BLE "ir" message carries, so
  // both roads hand off to jw_ir_send_raw() and behave identically. WiFi must be
  // up for this route; the BLE "ir" message remains the fallback when it is not.
  //
  //   GET /relay?component=ir&pin=2&code=9000,4500,...&when=now
  //              &authorization=...&timestamp=...&uuid=...
  //
  // The pairing token is checked only when the watch already holds one, the
  // same rule /now_me uses. A refusal is a non-2xx status so the manager's
  // remote_send_http() does not read it as a send.
  server.on("/relay", []() {
    String rauth = server.arg("authorization");
    if (authorization.length() > 0 && rauth != authorization) {
      server.send(403, "application/json", "{\"ok\":0,\"error\":\"unauthorized\"}");
      return;
    }
    String component = server.arg("component");
    if (component != "ir" && component != "irtx") {
      server.send(400, "application/json", "{\"ok\":0,\"error\":\"bad_component\"}");
      return;
    }
    String spin = server.arg("pin");
    if (spin.length() > 0 && spin.toInt() != JW_IR_PIN) {
      // The watch has one emitter; a sequence pinned elsewhere is a mistake,
      // not a request to drive another GPIO.
      server.send(400, "application/json", "{\"ok\":0,\"error\":\"bad_pin\"}");
      return;
    }
    String when = server.arg("when");
    if (when.length() > 0 && when != "now") {
      // This route has no deferred job runner; the manager only sends now.
      server.send(400, "application/json", "{\"ok\":0,\"error\":\"bad_when\"}");
      return;
    }
    String code = server.arg("code");
    if (code.length() == 0) {
      server.send(400, "application/json", "{\"ok\":0,\"error\":\"bad_code\"}");
      return;
    }
    const char *error = nullptr;
    int symbols = 0;
    bool ok = jw_ir_send_raw(code, 38, &symbols, &error);
    if (!ok) {
      server.send(500, "application/json",
                  "{\"ok\":0,\"error\":\"" + String(error ? error : "tx_failed") + "\"}");
      Serial.printf("[ir] http raw refused: %s\n", error ? error : "tx_failed");
      return;
    }
    server.send(200, "application/json",
                "{\"ok\":1,\"state\":\"sent\",\"pin\":" + String(JW_IR_PIN) + "}");
    Serial.printf("[ir] http raw %d symbols sent\n", symbols);
  });
//  wifi_server();
  // battery/system voltage measurement is part of the library's PMU setup now
  readFile(FFat, "/bootreport.txt");
  if (returner == "success") {
    configRestore();
    Serial.println("After the restore");
  }
  else if (returner != "epic_failure") {
    writeFile(FFat, "/bootreport.txt", "epic_failure");
    configRestoreBackup();
    configRestore();
  }
  boot_progress(60);
  // bring the modem up on the channel configRestore() just loaded: loraApply()
  // owns begin(), power and current limit (begin() resets the last two)
  loraApply();
  // follow the saved Receive setting
  radio_follow_receive();
  // With Diag on, record this boot before anything else runs: the reason and
  // the last breadcrumb belong to the reset that happened with no console.
  diagRecordBoot();
  // what the hardware clock holds at boot: the watch face reads it directly,
  // so a wrong morning clock shows up here before anything else can fix it
  {
    struct tm boot_tm = {};
    watch.rtc.getDateTime(&boot_tm);
    Serial.printf("[rtc] boot clock %04d-%02d-%02d %02d:%02d:%02d\n",
                  boot_tm.tm_year + 1900, boot_tm.tm_mon + 1, boot_tm.tm_mday,
                  boot_tm.tm_hour, boot_tm.tm_min, boot_tm.tm_sec);
    if (boot_tm.tm_year + 1900 < 2024) {
      Serial.println("[rtc] the hardware clock is unset");
    }
  }
  boot_progress(90);
  // the boot screen is temporary: drop it so the room drawn underneath shows
  if (boot_overlay && lv_obj_is_valid(boot_overlay)) {
    lv_obj_delete(boot_overlay);
    boot_overlay = NULL;
    boot_bar = NULL;
  }
  lv_task_handler();
  // ESP-NOW peer mesh (jw_21): only when WiFi already has a mode; loop retries
  // when a join brings WiFi up.
  espnow_setup();

}

