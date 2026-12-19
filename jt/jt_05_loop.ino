void jawn_loop() {
  // The UI has been answering keystrokes and roller clicks late, so the loop
  // times itself and names the slow section instead of us guessing.
  uint32_t loopStart = millis();
  dispFlushUs = 0;
  dispFlushPx = 0;
  roomBuildUs = 0;
  // The ui half of the pass, split so the [perf] line can say which part of it
  // costs the idle milliseconds: the network/queue front, the touch read, and
  // LVGL's own pass.
  uint32_t tUiPoll = 0, tUiTouch = 0, tUiGl = 0;
  // a press's relay outcome paints its button for two seconds
  button_feedback_tick();
  // Work finished on the core-0 network worker: adopt a room payload, draw a
  // Guide/Pen reply. This is the only place those bodies touch LVGL, and it is
  // one non-blocking queue test per pass.
  deck_net_poll();
  // ESP-NOW peer mesh tick: early return until WiFi is up and init succeeded.
  espnow_loop();
  ble_rssi_tick();
  static uint32_t lastKbProbe = 0;
  char keyValue = 0;
  // Only poll a live socket: a stopped TLS client can block in its read path
  // and stall the whole UI.
  if (ws_connected == 1) { wsclient.poll(); }
  tUiPoll = millis();

  // The House task found a live machine: move every address the deck dials onto
  // it (HTTP, teletype, wss) and reopen the control socket. The preferred
  // machine reclaims all of them the same way when it answers again.
  {
    int next = house_switch_req;
    if (next >= 0 && next < house_node_count) {
      house_switch_req = -1;
      String host = house_nodes[next].host;
      int arm = house_nodes[next].arm;
      int bestow = house_nodes[next].bestow > 0 ? house_nodes[next].bestow : arm + 1;
      int coms = house_nodes[next].coms > 0 ? house_nodes[next].coms : arm + 2;
      homebase = host;
      homebaseIP = host + ":" + String(arm);
      thomebaseIP = host + ":" + String(bestow);
      twshomebaseIP = host + ":" + String(coms);
      homebase_down_until = 0;
      buttoned_before = false;   // re-fetch the room from the machine now serving
      deckLog("[house] now using %s:%d", host.c_str(), arm);
      if (tauth_remote_enabled == "on" && authorization != "") {
        // The new machine's socket is a fresh dial: ask for it, do not spend the
        // connect and TLS timeout on the loop in front of the person.
        tauth_request_connect_dark();
      }
    }
  }

  // The failover worker exists only while it has work. A deck whose preferred
  // House machine is answering keeps its 8 KB stack for the UI and the voice.
  {
    bool down = ((int32_t)(millis() - homebase_down_until) < 0);
    bool on_preferred = (homebase_preferredIP.length() == 0 || homebaseIP == homebase_preferredIP);
    if ((down || !on_preferred) && house_task_handle == NULL) {
      if (xTaskCreatePinnedToCore(house_task, "HouseTask", 8192, NULL, 1, &house_task_handle, 0) != pdPASS) {
        house_task_handle = NULL;
      }
    }
  }

  // The wss control socket follows Now Me, but a handshake can fail while the
  // radio or a TLS buffer is still coming up. Retry it while remote input is on
  // and a Now Me pair is held, instead of waiting for the next key press.
  {
    static uint32_t ws_retry_at = 0;
    static uint32_t ws_backoff = 30000;
    // A dial a Now Me push asked for waits for the panel to be dark; a person
    // who switched remote input on, or a boot restoring its config, still dials
    // at once.
    bool dial_allowed = (!tauth_connect_dark_only || screenAsleep);
    if (tauth_remote_enabled == "on" && ws_connected == 0 && authorization != ""
        && twshomebaseIP.length() && WiFi.status() == WL_CONNECTED
        && dial_allowed
        && (tauth_connect_pending || (screenAsleep && millis() - ws_retry_at > ws_backoff))) {
      // A failed dial spends the whole connect and TLS timeout (2 s + 3 s, see
      // HouseCaDeckTcpClient), and it used to do that on the loop every half
      // minute: a freeze of several seconds with the room on screen. A retry now
      // waits for the panel to be dark - the rule the GPS probe already follows -
      // and doubles its wait up to five minutes while the listener keeps
      // refusing. A person switching remote input on still dials at once, and
      // the socket is up again before they wake the screen.
      tauth_connect_pending = false;
      tauth_connect_dark_only = false;
      ws_retry_at = millis();
      tauth_connect();
      if (ws_connected) {
        ws_backoff = 30000;
      }
      else if (ws_backoff < 300000) {
        ws_backoff *= 2;
      }
    }
  }

  // Bluetooth asked for by the saved config comes up here, well away from
  // setup(), where initialising the stack used to panic the board
  if (btStartPending && millis() > 2000) {
    btStartPending = false;
    start_ble_transfer();
  }
  // Sleep mode restores the station link without the blocking wifi_server()
  // join: the server and mDNS come up here once association completes.
  if (wifi_restore_pending && WiFi.status() == WL_CONNECTED) {
    wifi_restore_pending = false;
    if (!wifi_ap_enabled) {
      server.begin();
      webserver_enabled = true;
    }
    jawnos_mdns_start();
  }

  // messages written to the NUS RX characteristic are queued by the stack's
  // task; the JSON is handled here, on the same thread as everything else
  String* incomingMsgPtr = nullptr;
  if (bleIncomingQueue != NULL && xQueueReceive(bleIncomingQueue, &incomingMsgPtr, 0) == pdTRUE) {
    if (incomingMsgPtr != nullptr) {
      String btmsg;
      btmsg = std::move(*incomingMsgPtr);   // steal the buffer: the push can be 25 KB
      delete incomingMsgPtr;
      btmsg = ble_inflate_if_zlib(btmsg);   // the bridge deflates a large push
      // a length, not the map: the message can be 25 KB of JSON
      deckLog("[bt] rx %u bytes", (unsigned)btmsg.length());
      JSONVar btMsg = JSON.parse(btmsg);
      if (JSON.typeof(btMsg) != "undefined") {
        String mtype = btMsg.hasOwnProperty("type") ? String((const char *)btMsg["type"]) : String("");
        // A relay envelope from the house: unwrap it when it names this deck.
        // The manager has already routed it, so a copy naming another chip is
        // stale and must not be applied here.
        if (mtype == "relay") {
          String relay_to = btMsg.hasOwnProperty("to") ? String((const char *)btMsg["to"]) : String("");
          if (relay_to == "" || relay_to == chip_id_maker()) {
            JSONVar relay_inner = btMsg["message"];
            if (JSON.typeof(relay_inner) == "object") {
              btMsg = relay_inner;
              mtype = btMsg.hasOwnProperty("type") ? String((const char *)btMsg["type"]) : String("");
            }
            else { btMsg = JSON.parse("{}"); mtype = ""; }
          }
          else { btMsg = JSON.parse("{}"); mtype = ""; }
        }
        if (mtype == "button") {
          if (before_me == "") {
            before_me = "{}";
          }
          JSONVar bm = JSON.parse(before_me);
          if (btMsg.hasOwnProperty("data") && btMsg["data"].hasOwnProperty("button")) {
            int button = 0;
            if (JSON.typeof(btMsg["data"]["button"]) == "string") {
              button = String((const char *)btMsg["data"]["button"]).toInt();
            }
            else {
              button = (int)btMsg["data"]["button"];
            }
            String buttonKey = "b" + String(button);
            bm[buttonKey] = btMsg["data"];
            before_me = JSON.stringify(bm);
            // The press's outcome: a named command that did not land, or an
            // every-machine command that missed a machine, flashes red; an
            // every-machine command that reached all of them flashes green.
            button_face_key = button;
            button_face_dirty = true;
            button_flash_from_result(button, btMsg["data"]);
          }
        }
        else if (mtype == "hello") {
          // the bridge names itself (this machine's name): what the net room's
          // BT line shows in place of the address, which rotates underneath it
          const char *who = (const char *)btMsg["name"];
          if (who != nullptr) {
            snprintf(ble_peer_name, sizeof(ble_peer_name), "%s", who);
          }
          deckLog("[bt] hello: %s", ble_peer_name);
        }
        else if (mtype == "battery") {
          // The house asked for the pack over the link it is already holding.
          // The same reading /device_query answers with, so a deck whose WiFi
          // is asleep still appears in the levels view.
          int bp = deck_battery_percent();
          int bmv = (int)deck_battery_voltage();
          JSONVar reply;
          reply["type"] = "battery";
          reply["chip_id"] = chip_id_maker();
          reply["edt"] = "teletype";
          reply["battery"] = bp;
          reply["battery_mv"] = bmv;
          reply["battery_status"] = (bmv > 4300) ? (bp >= 100 ? "full" : "charging") : "discharging";
          ble_send(reply);
          deckLog("[bt] battery %d%% (%d mV)", bp, bmv);
        }
        else if (mtype == "now_me") {
          // the phone pushes the whole picture over BLE: the homebase, the
          // authorization (freshly rotated), the clock offset and the room
          // shape. No network needed on this side.
          JSONVar params = btMsg["data"];
          homebaseIP = (const char *)params["homebase"];
          homebase = (const char *)params["ip"];
          authorization = (const char *)params["authorization"];
          twshomebaseIP = (const char *)params["twshomebase"];
          thomebaseIP = (const char *)params["thomebase"];
          homebase_preferredIP = homebaseIP;
          thomebase_preferredIP = thomebaseIP;
          twshomebase_preferredIP = twshomebaseIP;
          if (params.hasOwnProperty("houses")) {
            house_learn_json(String((const char *)params["houses"]));
          }
          house_remember_preferred();
          house_last_scan = 0;
          offset = params["offset"];
          rtc.offset = offset;
          long timestamp = params["timestamp"];
          // Time only moves forward, exactly as the watch's now_me guard does: a
          // retried or queued push must not walk the deck's clock minutes back.
          // A clock still at 1970 (cold boot) accepts anything.
          long clock_now = (long)rtc.getLocalEpoch();
          if (clock_now < 1700000000L || timestamp + offset + 60 >= clock_now) {
            rtc.setTime(timestamp + offset);
          }
          else {
            deckLog("[rtc] stale now_me time ignored (%ld s behind)",
                    (long)(clock_now - (timestamp + offset)));
          }
          room_count = params["room_count"] || room_count;
          room_max = params["room_max"] || room_max;
          if (params.hasOwnProperty("voice_trigger")) {
            const char *vt = (const char *)params["voice_trigger"];
            if (vt) { voice_trigger = vt; }
          }
          if (params.hasOwnProperty("voice_floor")) {
            const char *vf = (const char *)params["voice_floor"];
            if (vf) { voice_floor = vf; }
          }
          // the live Studio uplink: address, stream index and house audio key
          if (params.hasOwnProperty("audio_uplink")) {
            const char *au = (const char *)params["audio_uplink"];
            audio_uplink = au ? au : "";
            audio_uplink.trim();
          }
          if (params.hasOwnProperty("audio_stream")) {
            audio_stream = (int)params["audio_stream"];
          }
          if (params.hasOwnProperty("audio_key")) {
            const char *ak = (const char *)params["audio_key"];
            audio_key = ak ? ak : "";
            audio_key.trim();
          }
          // Raw LoRa and GPS settings from the room's __specs. A bad value
          // leaves the current one alone; the radio/GPS apply at the end of
          // this block, away from the BLE callback's own stack.
          if (params.hasOwnProperty("lora_frequency")) {
            float f = String((const char *)params["lora_frequency"]).toFloat();
            if (f >= 150.0 && f <= 960.0) { lora_frequency = f; loraApplyRequested = true; }
          }
          if (params.hasOwnProperty("lora_spreading_factor")) {
            int sf = String((const char *)params["lora_spreading_factor"]).toInt();
            if (sf >= 7 && sf <= 12) { lora_spreading_factor = (uint8_t)sf; loraApplyRequested = true; }
          }
          if (params.hasOwnProperty("lora_bandwidth")) {
            float bw = String((const char *)params["lora_bandwidth"]).toFloat();
            if (bw == 125.0 || bw == 250.0 || bw == 500.0) { lora_bandwidth = bw; loraApplyRequested = true; }
          }
          if (params.hasOwnProperty("lora_tx_power")) {
            int p = String((const char *)params["lora_tx_power"]).toInt();
            if (p >= 0 && p <= 22) { lora_tx_power = (int8_t)p; loraApplyRequested = true; }
          }
          if (params.hasOwnProperty("gps_enabled")) {
            String ge = String((const char *)params["gps_enabled"]); ge.trim();
            if (ge == "on" || ge == "off") { gps_enabled = (ge == "on"); gpsApplyRequested = true; }
          }
          if (params.hasOwnProperty("gps_constellation")) {
            String gc = String((const char *)params["gps_constellation"]); gc.trim();
            if (gc == "gps_glonass" || gc == "all" || gc == "gps_bds" ||
                gc == "gps" || gc == "glonass" || gc == "bds") {
              gps_constellation = gc;
              gpsApplyRequested = true;
            }
          }
          if (params.hasOwnProperty("gps_rate")) {
            String gr = String((const char *)params["gps_rate"]); gr.trim();
            if (gr == "1" || gr == "2" || gr == "5") {
              gps_rate = (uint8_t)gr.toInt();
              gpsApplyRequested = true;
            }
          }
          voice_trigger_apply();
          if (loraApplyRequested) { loraApply(); }
          if (gpsApplyRequested) { gpsApply(); }
          buttoned_before = false;   // ask the bridge for fresh buttons
          deckLog("[bt] now_me applied");
          remote_room();
          // Now Me is the whole authorization: remote input follows it with no
          // password step, and it may name a different House machine. The dial
          // itself waits for the dark panel (see the retry gate above).
          tauth_request_connect_dark();
        }
        else if (mtype == "room") {
          // a room payload pushed by the bridge: the same picture the http
          // fetch returns. It is carved out of the raw message in place --
          // parsing the envelope only to stringify the payload held three
          // 25 KB strings at once (the watch's heap crash, 2026-10-09)
          int payload_at = 0, payload_len = 0;
          if (raw_json_field_span(btmsg, "payload", payload_at, payload_len) && payload_len > 2) {
            btmsg.remove(0, payload_at);
            btmsg.remove(payload_len);
            uint32_t h = deck_hash(btmsg);
            // The bridge pushes the room every few seconds and almost always
            // describes the panel that is already there. Rebuilding ~40 widgets
            // and repainting for that was 220 ms per push, so compare first.
            bool same = buttoned_before && btmsg.length() == before_me.length()
                        && h == roomPayloadHash;
            before_me = std::move(btmsg);
            buttoned_before = true;
            roomPayloadHash = h;
            String specs_str = raw_json_field(before_me, "__specs");
            if (specs_str.length() > 2) {
              JSONVar specs = JSON.parse(specs_str);
              int32_t year = specs["time"]["year"];
              if (year > 2020) {
                rtc.setTime(specs["time"]["sec"], specs["time"]["min"], specs["time"]["hour"],
                            specs["time"]["day"], specs["time"]["month"], year);
              }
            }
            bool inplace = false;
            if (jw_room == "room") {
              if (same) {
                // nothing on the panel moved; leave it alone
              }
              else if (screenAsleep) {
                // Nobody is looking: adopt the payload and let the wake build it
                // rather than repaint a dark panel for 220 ms.
                room_dirty = true;
              }
              else {
                uint32_t b0 = micros();
                // The page is usually the same page with different faces (a
                // toggle somewhere, an appointment running). Try that first:
                // it costs the parse and eight recolours, not 40 widgets and a
                // whole screen of paint.
                inplace = room_redraw_for_push();
                roomBuildUs = micros() - b0;
                room_dirty = false;
              }
            }
            deckLog("[bt] room pushed (%u bytes %08x %s)", (unsigned)before_me.length(),
                    (unsigned)h, same ? "same" : (screenAsleep ? "asleep"
                                                              : (inplace ? "faces" : "rebuild")));
          }
        }
        else if (mtype == "say") {
          // The Guide's answer to a spoken request: the words, drawn on the top
          // layer for a while. (The sound half arrives as say_audio parts, which
          // the deck does not play yet.)
          const char *words = (const char *)btMsg["data"]["text"];
          deckLog("[voice] guide says: %s", words ? words : "");
          if (words) { say_label_show(String(words)); }
          // the hold ends when the spoken answer has played (or in loop()'s
          // timeout), not here: the words arrive before the sound
        }
        else if (mtype == "say_audio") {
          // the Guide's spoken answer in PCM parts; the playback task starts on
          // the first one and drains them into the speaker while more arrive
          say_audio_add(btMsg["data"]);
        }
        else if (mtype == "voice_recv" || mtype == "voice_done") {
          // The house has the clip (voice_recv: arrived whole; voice_done:
          // transcribed and filed). The ship-retry in jt_14 holds the clip
          // until this matches its timestamp. (Added by fw-playback-retry:
          // the deck had no ack handler, so no retry could ever stop on an
          // ack arriving over the bridge.)
          long t = btMsg["ts"];
          deck_voice_acked_ts = t;
          deckLog("[voice] %s ack ts=%ld", mtype.c_str(), t);
        }
        else if (mtype == "say_audio_ready") {
          // the answer is on the server: pull the one WAV over WiFi. The server
          // only sends this after the deck's web server answered, but WiFi can
          // have dropped since, so check again before starting a fetch.
          String id = (const char *)btMsg["data"]["id"];
          String base = (const char *)btMsg["data"]["base"];
          if (id.length() && base.length() && WiFi.status() == WL_CONNECTED) {
            if (sayFetchReq) { delete sayFetchReq; }
            sayFetchReq = new String(base + "/watch/reply_audio?id=" + id);
            if (sayFetchReq) { sayFetchPending = true; }
            deckLog("%s", "[voice] WiFi audio ready; fetching");
          }
          else {
            deckLog("%s", "[voice] WiFi audio ready but no WiFi; waiting for BLE parts");
          }
        }
        else if (mtype == "toggle" || mtype == "toggles") {
          // a toggle flipped somewhere else (a phone press, an alarm, an
          // appointment): light up every button that has that app
          JSONVar updates = JSON.parse("{}");
          if (mtype == "toggles") {
            updates = btMsg["data"];
          }
          else {
            updates[(const char *)btMsg["data"]["app"]] = btMsg["data"]["state"];
          }
          JSONVar bm = JSON.parse(before_me);
          JSONVar keys = bm.keys();
          String changed;
          for (int i = 0; i < keys.length(); i++) {
            String k = keys[i];
            String app = (const char *)bm[k]["app"];
            if (app.length() > 0 && updates.hasOwnProperty(app.c_str())) {
              String state = (const char *)updates[app.c_str()];
              int tog = (state == "on") ? 1 : 0;
              if (tog != (int)bm[k]["toggle"]) {
                bm[k]["toggle"] = tog;
                changed += k.substring(1) + ",";
              }
            }
          }
          before_me = JSON.stringify(bm);
          // A toggle changes one face, not the room: rebuilding every widget on
          // a push from the panel or a watch press is what made a busy room
          // crawl. The button under a live flash is left alone - the tick puts
          // its face back when the flash ends.
          if (jw_room == "room" && changed.length()) {
            bool flashing = (button_flash_until != 0
                             && (int32_t)(millis() - button_flash_until) < 0);
            int at = 0;
            while (at < (int)changed.length()) {
              int comma = changed.indexOf(',', at);
              if (comma < 0) { break; }
              int key = changed.substring(at, comma).toInt();
              if (key > 0 && key < ROOM_BUTTON_SLOTS
                  && !(flashing && key == button_flash_key)) {
                lv_obj_t *b = room_button_obj[key];
                if (b) { deck_button_face(b, bm["b" + String(key)]); }
              }
              at = comma + 1;
            }
          }
          deckLog("[bt] toggles applied");
        }
        else if (mtype == "wifi") {
          // the panel sent our network credentials over BLE (a deck that has
          // never joined a network cannot fetch them). Store them and let loop()
          // join; wifi_server() blocks, and this dispatch is the main loop.
          JSONVar w = btMsg["data"];
          String pushed_ssid = ssid;
          if (w.hasOwnProperty("ssid")) { ssid = (const char *)w["ssid"]; pushed_ssid = ssid; }
          if (w.hasOwnProperty("password")) { password = (const char *)w["password"]; }
          if (w.hasOwnProperty("ap_ssid")) { ap_ssid = (const char *)w["ap_ssid"]; }
          if (w.hasOwnProperty("ap_password")) { ap_password = (const char *)w["ap_password"]; }
          wifi_enabled = true;
          wifi_join_requested = true;
          // This callback must not touch flash; wifi_server() saves once the
          // join it triggers reaches WL_CONNECTED, so the next boot keeps it.
          wifi_save_pending = true;
          deckLog("[bt] wifi push for %s", pushed_ssid.c_str());
        }
      }
    }
  }

  // the panel handed us network credentials over BLE: join now (the same
  // blocking join the deck's Net-room WiFi button runs)
  if (wifi_join_requested) {
    wifi_join_requested = false;
    deckLog("[wifi] joining from BLE credentials");
    wifi_server();
  }

  // Now Me arrived on the /now_me web route: draw it here, not in the web
  // handler (driving LVGL from the HTTP server's stack reboots the deck)
  if (now_me_requested) {
    now_me_requested = false;
    // Ask for the room before drawing: the fetch is seconds of TLS on a slow or
    // absent house, so it runs on core 0 and this pass shows what it has.
    deck_net_room_fetch(true);
    remote_room();
    buttonMillis = millis();
    lastMillis = millis();
    // authorization_pusher() runs when the fetched room lands: the body is what
    // names the house, and it is not here yet (see deck_room_payload_apply).
    // Now Me is the whole authorization: the wss control socket opens on the
    // pair it just delivered, with no password to type. It may also name a
    // different House machine, so drop the old socket before redialing.
    tauth_request_connect_dark();
    voice_trigger_apply();
    if (loraApplyRequested) { loraApply(); }
    if (gpsApplyRequested) { gpsApply(); }
    // Persist the uplink now, unless the microphone is busy: a flash write
    // during a capture is the buzz the PSRAM buffer exists to avoid. An idle
    // deck writes its config; a busy one keeps the choice until the next save.
    if (!isRecording && !voiceRecording && !voiceTaskAlive) {
      configSave();
    }
  }

  // the panel's voice setting: keep a listener armed for a model we have, and
  // hold while a manual record or playback owns the microphone (the listener
  // task also stands aside itself; this is what re-arms it afterwards)
  if (voiceCaptureEnabled && !voiceTaskAlive && !isRecording && !isPlaying && !say_stream_active
      && !audio.isRunning() && !voiceAwaitingReply) {
    deckVoiceListenStart();
  }

  // The room can go blank: a Now Me clears buttoned_before, and the room push the
  // bridge is then asked for can be missed - which leaves the screen with no
  // buttons until something else draws. Ask over the bridge again, and if that
  // still says nothing, fetch it over the network the deck already has (the same
  // route the bridge would have called). The clip is a message either way.
  if (jw_room == "room" && !buttoned_before) {
    static uint32_t last_room_ask = 0;
    static int room_ask_tries = 0;
    if (millis() - last_room_ask > 4000) {
      last_room_ask = millis();
      room_ask_tries++;
      if (deviceConnected && room_ask_tries < 3) {
        deckLog("[room] blank, asking the bridge (try %d)", room_ask_tries);
        call_the_president("room_ask");          // over the bridge: a message, no wait
      }
      else if (homebaseIP.length() && WiFi.status() == WL_CONNECTED) {
        room_ask_tries = 0;
        // The fetch belongs on core 0; the result redraws the room when it
        // lands. A retry while one is still in flight is a no-op.
        deck_net_room_fetch(false);
      }
    }
  }

  // the bridge just came up: ask for anything that changed while it was down,
  // and hand over the taps that queued in the meantime
  static bool state_requested = false;
  static String state_ip = "";
  String state_ip_now = (WiFi.status() == WL_CONNECTED) ? WiFi.localIP().toString() : String("0.0.0.0");
  if (!deviceConnected) {
    state_requested = false;
    state_ip = "";
  }
  else if (state_ip_now != state_ip) {
    // The address moved (DHCP) or the link came up/down: the homebase may still
    // be holding the old one, so send again with the address we have now.
    state_ip = state_ip_now;
    state_requested = false;
  }
  else if (!state_requested && ble_connected_at != 0 && millis() - ble_connected_at > 3000) {
    state_requested = true;
    JSONVar req = JSON.parse("{}");
    req["type"] = "state_request";
    req["chip_id"] = chip_id_maker();
    req["edt"] = "teletype";
    req["version"] = JAWN_FW_VERSION;
    req["ip"] = state_ip;          // 0.0.0.0 means the WiFi link is down
    ble_send(req);
    deckLog("[bt] state requested");
  }
  static bool ble_link_was_up = false;
  static uint32_t ble_link_up_at = 0;
  if (deviceConnected && !ble_link_was_up) {
    ble_link_was_up = true;
    ble_link_up_at = millis();
  }
  else if (!deviceConnected) {
    ble_link_was_up = false;
  }
  if (deviceConnected && ble_link_up_at != 0 && millis() - ble_link_up_at > 2500) {
    ble_link_up_at = 0;
    ble_flush_wigi();
  }
  // The audio library is pumped by hand, from here. A task turned out to be
  // worse than useless: if its creation failed or it exited early the flag that
  // said "a task owns the pump" stayed set and nothing drove the I2S at all,
  // which sounds exactly like a silent file. This is reported below when a
  // stream ends.
  static bool audioWasRunning = false;
  if (sayFetchPending && !sayFetchRunning) {
    sayFetchPending = false;
    String* req = sayFetchReq;
    sayFetchReq = nullptr;
    if (req) {
      sayFetchRunning = true;
      if (sayFetchWorkerOk && sayFetchQueue && xQueueSend(sayFetchQueue, &req, 0) == pdPASS) {
        // the worker owns req now and clears sayFetchRunning when it lands
      }
      else {
        delete req;
        sayFetchRunning = false;
        deckLog("%s", "[voice] WiFi fetch queue unavailable");
      }
    }
  }
  // A streamed reply asked for the Audio object so its playback task can drive
  // I2S0. Take it down here, where audio.loop() is not on the stack, and tell
  // the task it may open the channel.
  if (say_release_requested && !say_stream_active) {
    say_stream_active = true;
    uint32_t r0 = millis();
    deck_audio_release();
    say_release_ms = millis() - r0;
    say_audio_released = true;
  }
  if (!say_stream_active) {
    if (sayWifiReady && !isRecording && !isPlaying && !audio.isRunning()) {
      sayWifiReady = false;
      sayWifiPlaying = true;
      audio.setVolume(volumeLevel);
      bool ok = audio.connecttoFS(*store, "/jawn/reply.wav");
      audio.setVolume(volumeLevel);
      deckLog("[voice] answer pulled over WiFi (%d)", (int)ok);
      if (!ok) {
        sayWifiPlaying = false;
        if (voiceAwaitingReply) { voiceAwaitingReply = false; buttonMillis = millis(); }
      }
    }
    if (audio.isRunning()) {
      audio.loop();
      audioWasRunning = true;
    }
    else if (audioWasRunning) {
      audioWasRunning = false;
      voiceAckUntil = 0;   // the acknowledgment beep (or a reply) has finished
      deckLog("[mic] playback finished (or gave up)");
      if (sayWifiPlaying) {
        sayWifiPlaying = false;
        store->remove("/jawn/reply.wav");
      }
      // the Guide's answer has been said: the screen may time out again from now
      if (!isPlaying && voiceAwaitingReply) {
        voiceAwaitingReply = false;
        buttonMillis = millis();
      }
    }
  }

  if (digitalRead(BOARD_TOUCH_INT)) {
    bool res =  touch->read();
    if (res) {
      // A touch has to reset the idle timer like a key or the roller does: with
      // this commented out, tapping a dozing deck did nothing at all - only a key
      // press or a roll of the ball brought the panel back (the getTouch() indev
      // path sets it, but only when LVGL is the one that reads the panel).
      buttonMillis = millis();

      TP_Point  p = touch->getPoint(0);
      static uint32_t lastTouchLog = 0;
      if (millis() - lastTouchLog > 1000) {
        lastTouchLog = millis();
        deckLog("[deck] touch x=%d y=%d int=%d", p.x, p.y, digitalRead(BOARD_TOUCH_INT));
      }
      if (troom == "typewriter" && jw_room == "room") {
        if (millis() >= touchLastMillis + 50 && ws_connected == 1 && ws_mouse_to_send <= 3) {
          ws_mouse_to_send++;
          touchLastMillis = millis();
          JSONVar wsdata;
          wsdata["command"] = "touch";
          wsdata["res_x"] = screenWidth;
          wsdata["res_y"] = screenHeight;
          wsdata["x"] = p.x;
          wsdata["y"] = p.y;
          wsdata["t"] = millis();
          wsdata["r"] = tft.getRotation();
          wsdata["mmr"] = mouse_move_relative;

          if (mouse_move_relative == "on") {
            wsdata["last_x"] = last_x;
            wsdata["last_y"] = last_y;
            wsdata["touching"] = touching;
          }
          String jsonwsdata = JSON.stringify(wsdata);
          wsclient.send(jsonwsdata);
          touching = 1;
          last_x = p.x;
          last_y = p.y;
          ws_mouse_to_send--;
        }
      }
      else if (jw_room == "room") {
        button_writer();
        lv_task_handler();
      }
    }
    else {
      touching = 0;
    }
  }
  tUiTouch = millis();
  // One render pass per loop: this pair used to run twice whenever neither room
  // was the typewriter, and every pass walks and flushes the whole screen.
  if (troom != "typewriter" || jw_room != "typewriter") {
    lv_task_handler();
  }
  tUiGl = millis();
  if (jw_room == "watch") {
    time_writer("loop");
  }
  if (jw_room == "net") {
    ip_writer();
  }
  static  int16_t last_x;
  static int16_t last_y;
  bool left_button_down = false;
  const uint8_t dir_pins[5] = {1, 2, 3, 15, 0};
  static bool last_dir[5];
  uint8_t pos = 1;
  String movement;
  for (int i = 0; i < 5; i++) {
    bool dir = digitalRead(dir_pins[i]);
    // Serial.println(dir);
    if (last_dir[i] != dir) {
      buttonMillis = millis();
      last_dir[i] = dir;
      if (dir_pins[i] == 1) {
        movement = "left";
        if (roller_ball_direction == "left" && rb_count >= 5) {
          troom = "home";
          jw_room = "room";
          rb_count = 0;
          //authorization_changer("down");
          remote_room();
        }
        else if (roller_ball_direction == "left") {
          rb_count++;
        }
        else {
          rb_count = 0;
        }
        roller_ball_direction = "left";
      }
      if (dir_pins[i] == 2) {
        movement = "right";
        if (roller_ball_direction == "right" && rb_count >= 5) {
          troom = "home";
          clock_writer();          // right is the clock (was the pen room)
          rb_count = 0;
        }
        else if (roller_ball_direction == "right") {
          rb_count++;
        }
        else {
          rb_count = 0;
        }
        roller_ball_direction = "right";
      }
      if (dir_pins[i] == 15) {
        movement = "down";
        if (roller_ball_direction == "down" && rb_count >= 5) {
          troom = "home";
          rb_count = 0;
          pen_room();              // down is the pen room (was configure; the
          //                        configure room is still on the third room
          //                        button)
        }
        else if (roller_ball_direction == "down") {
          rb_count++;
        }
        else {
          rb_count = 0;
        }
        roller_ball_direction = "down";
      }
      if (dir_pins[i] == 3) {
        movement = "up";
        if (roller_ball_direction == "up" && rb_count >= 5) {
          troom = "home";
          jw_room = "chat";
          display_exit();
          button_writer();
          chat_displayer();
          rb_count = 0;
        }
        else if (roller_ball_direction == "up") {
          rb_count++;
        }
        else {
          rb_count = 0;
        }
        roller_ball_direction = "up";
      }
      if (dir_pins[i] == 0) {
        movement = "button";
        if (jw_room == "room" && ws_connected == 1) {
          long timestamp = rtc.getLocalEpoch() - rtc.offset;
  
          JSONVar json;
          json["value"] = dir;
          json["command"] = "mouse";
          json["movement"] = movement;
          json["timestamp"] = timestamp;
  
          String json_p = JSON.stringify(json);
          wsclient.send(json_p);
        }
      }
    }
  }
  if (millis() - wsLastMillis > 2000 && ws_connected == 1) {
    wsclient.send("hey");
    wsLastMillis = millis();

  }

  uint32_t tBeforeServer = millis();
  if (!kb_indev && millis() - lastKbProbe > 5000) {
    lastKbProbe = millis();
    registerKeyboard();
  }
  server.handleClient();
  readRadio();
  loraService();
  loraBenchTick();   // a bench ping run advances one packet at a time
  uint32_t tAfterRadio = millis();
    // The GPS bring-up retries in the background: bounded, and it stops trying
    // after a few goes so a missing module costs nothing after that. Only while
    // the panel is asleep: the probe blocks for up to a couple of seconds and
    // must not stall a room the person is using.
    if (gps_enabled && !gpsReady && gpsAttempts < GPS_MAX_ATTEMPTS && millis() > gpsRetryAt && screenAsleep) {
      gpsAttempts++;
      gpsRetryAt = millis() + GPS_RETRY_INTERVAL;
      deckLog("[gps] retry %u of %u", (unsigned)gpsAttempts, (unsigned)GPS_MAX_ATTEMPTS);
      gpsReady = gpsBringUp(1000, 300, 1, 300);
      if (gpsReady) {
        deckLog("[gps] module ready");
      } else if (gpsAttempts >= GPS_MAX_ATTEMPTS) {
        deckLog("[gps] giving up on the module; the deck runs fine without it");
      }
    }

    // Host -> GPS bridge. One exception: a line that arrives as "JAWNDUMP
    // <path>" is a request to print that file as base64 back up this port, so a
    // recording can be pulled for analysis without wifi. Those bytes still go
    // to the GPS (gibberish to it) so a config tool keeps working.
    static String hostLine;
    while (Serial.available()) {
        char ch = Serial.read();
        // An upload is pure base64 bound for the SD card. SerialGPS.write()
        // blocks when the module's UART is full, so mirroring hundreds of
        // kilobytes of base64 to the GPS would stall the loop mid-frame. The
        // command line itself still goes through, which is what a config tool sees.
        if (gps_enabled && !chirpLoadActive()) { SerialGPS.write(ch); }
        if (ch == '\n') {
            if (chirpLoadActive()) {
                chirpLoadWrite(hostLine);
            }
            else if (hostLine.startsWith("JAWNDUMP ")) {
                serialDumpFile(hostLine.substring(9));
            }
            else if (hostLine.startsWith("JAWNLOAD ")) {
                chirpLoadStart(hostLine.substring(9));
            }
            else if (hostLine.startsWith("JAWNPLAY ")) {
                chirpPlay(hostLine.substring(9));
            }
            else if (hostLine.startsWith("JAWNSYMS ")) {
                // "JAWNSYMS [tone_ms gap_ms] <hex>": one symbol index per digit.
                // The timing is the host profile's, so the deck holds no chirp
                // timing of its own; absent numbers keep the ultrasonic defaults.
                String args = hostLine.substring(9);
                args.trim();
                uint32_t tone_ms = 12, gap_ms = 8;
                String hex = args;
                int sp1 = args.indexOf(' ');
                int sp2 = sp1 < 0 ? -1 : args.indexOf(' ', sp1 + 1);
                if (sp2 > 0) {
                    tone_ms = (uint32_t)args.substring(0, sp1).toInt();
                    gap_ms = (uint32_t)args.substring(sp1 + 1, sp2).toInt();
                    hex = args.substring(sp2 + 1);
                    hex.trim();
                }
                chirpSymbols(tone_ms, gap_ms, hex);
            }
            else if (hostLine.startsWith("JAWNROOM")) {
                serialRoomFlip(hostLine.substring(8));
            }
            else if (hostLine.startsWith("JAWNREC48 ")) {
                serialRecordStart((uint32_t)hostLine.substring(10).toInt(), 48000);
            }
            else if (hostLine.startsWith("JAWNREC ")) {
                serialRecordStart((uint32_t)hostLine.substring(8).toInt(), MIC_I2S_SAMPLE_RATE);
            }
            else if (hostLine.startsWith("JAWNTONE ")) {
                float freq = 0;
                unsigned long ms = 0, rate = 0;
                int got = sscanf(hostLine.c_str() + 9, "%f %lu %lu", &freq, &ms, &rate);
                if (got >= 2 && freq >= 100 && ms >= 10) {
                    chirp_tone(freq, (uint32_t)ms, (uint32_t)((got >= 3 && rate) ? rate : 48000));
                }
                else {
                    Serial.println("JAWNTONE ERR freq ms [rate]");
                }
            }
            else if (hostLine.startsWith("JAWNREG ")) {
                serialRegWrite(hostLine.substring(8));
            }
            else if (hostLine.startsWith("JAWNSLOT ")) {
                serialSlotSet(hostLine.substring(9));
            }
            else if (hostLine.startsWith("JAWNCH ")) {
                int ch = hostLine.substring(7).toInt();
                mic_channels = (ch == MIC_TDM_SLOTS) ? MIC_TDM_SLOTS : 1;
                Serial.printf("JAWNCH %d\n", mic_channels);
            }
            else if (hostLine.startsWith("JAWNBT ")) {
                String onoff = hostLine.substring(7);
                onoff.trim();
                if (onoff == "on") {
                    start_ble_transfer();
                }
                else {
                    stop_ble_transfer();
                }
                // persist it the way the net room's toggle does at the next
                // screen sleep, so the boot-time start can be tested from here
                configSave();
                Serial.printf("JAWNBT %s\n", bt_enabled ? "on" : "off");
            }
            else if (hostLine.startsWith("JAWNWIFI ")) {
                // Provision over the USB console, the out-of-band path for a
                // deck whose config was cleared or whose AP is unreachable:
                // "JAWNWIFI <ssid>|<password>". The pipe keeps an SSID with
                // spaces ("Digby Digs") as one argument. The join itself runs
                // on the next loop pass through wifi_server(), which saves the
                // credentials once association succeeds.
                String args = hostLine.substring(9);
                int bar = args.indexOf('|');
                if (bar < 0) {
                    Serial.println("JAWNWIFI ERR need ssid|password");
                }
                else {
                    String new_ssid = args.substring(0, bar);
                    String new_pass = args.substring(bar + 1);
                    new_ssid.trim();
                    if (!new_ssid.length()) {
                        Serial.println("JAWNWIFI ERR empty ssid");
                    }
                    else {
                        ssid = new_ssid;
                        password = new_pass;
                        wifi_enabled = true;
                        wifi_ap_enabled = false;
                        wifi_save_pending = true;
                        wifi_join_requested = true;
                        Serial.printf("JAWNWIFI %s (joining)\n", ssid.c_str());
                    }
                }
            }
            else if (hostLine.startsWith("JAWNVOICE ")) {
                // pick the voice model from the host, for tuning without the
                // panel: "JAWNVOICE hey_jawn" / "JAWNVOICE vad" / "JAWNVOICE off"
                String m = hostLine.substring(10);
                m.trim();
                voice_trigger = m.length() ? m : "off";
                voice_trigger_apply();
                Serial.printf("JAWNVOICE %s\n", voice_trigger.c_str());
            }
            else if (hostLine.startsWith("JAWNFLOOR ")) {
                // the end-of-speech floor: "JAWNFLOOR auto" follows the room,
                // "JAWNFLOOR 1800" pins it. The room figure it rides on is printed
                // beside it, so an adjustment is a measurement and not a guess.
                String fl = hostLine.substring(10);
                fl.trim();
                voice_floor = fl.length() ? fl : "auto";
                Serial.printf("JAWNFLOOR %s (room %u -> %u)\n", voice_floor.c_str(),
                              (unsigned)voice_ambient_rms, (unsigned)voice_end_floor());
            }
            else if (hostLine.startsWith("JAWNLORA")) {
                // the LoRa bench (jt_18): "JAWNLORA INFO", "RX ON", "CFG SF=12",
                // "PING N=20 B=48 GAP=1200". The watch takes the same commands.
                loraBenchCommand(hostLine.substring(8));
            }
            else if (hostLine.startsWith("JAWNDIAG")) {
                // "JAWNDIAG on|off|clear|dump": a boot that crashed in an
                // unplugged light sleep has no console, so the record is kept on
                // FFat and read back here.
                String arg = hostLine.substring(8);
                arg.trim();
                if (arg == "on" || arg == "off") {
                    diagMode = (arg == "on");
                    configSave();
                    Serial.printf("JAWNDIAG %s\n", diagMode ? "on" : "off");
                }
                else if (arg == "clear") {
                    deleteFile(FFat, DIAG_PATH);
                    Serial.println("JAWNDIAG cleared");
                }
                else {
                    diagDump();
                }
            }
            else if (hostLine.startsWith("JAWNESPNOW")) {
                // ESP-NOW peer mesh (jt_20): "JAWNESPNOW" status,
                // "JAWNESPNOW ping" immediate broadcast ping, on|off toggle.
                String arg = hostLine.substring(10);
                arg.trim();
                if (arg == "ping") {
                    espnow_send_ping();
                }
                else if (arg == "on" || arg == "off") {
                    espnow_set_enabled(arg == "on");
                }
                else {
                    espnow_status();
                }
            }
            hostLine = "";
        }
        else if (ch != '\r' && hostLine.length() < 1024) {
            // A JAWNLOAD chunk is 512 base64 characters and a symbol line is a
            // little over ninety. The old 96-character cap silently cut every
            // upload line to 72 bytes and dropped the tail of a frame, so the
            // buffer is sized for the largest line the console accepts.
            hostLine += ch;
        }
    }

    {
        // Keep the GPS off the loop's critical path: a backlog of NMEA at the
        // wrong baud used to hold this loop for seconds. Parse at most 10 ms
        // worth per pass; the rest waits for the next pass.
        uint32_t gps_started = millis();
        while (gps_enabled && gpsReady && SerialGPS.available() && millis() - gps_started < 10) {
            int c = SerialGPS.read();
            // Serial.write(c);
            if (gps.encode(c)) {
                displayInfo();
            }
        }
    }

    // A missing GPS used to warn here on EVERY pass, with a one-second delay:
    // a deck whose module never answered ran at one frame per second for ever.
    // The bounded bring-up above is the only thing that reports a missing module
    // now (it logs "giving up" once), so there is nothing to do per pass.
  uint32_t tAfterGps = millis();
  // A spoken command needs the panel to itself: hold the idle timeout off while a
  // clip is being captured and sent, since a doze writes the config and changes
  // the panel, and both stall the microphone. Show the watch's capture ring while
  // it is in flight - teal for a Rec memo, orange for the listener or Com - so it
  // is clear what the words will become. voiceHeard is set on the first frame the
  // model reads, so the panel lights the moment the wake phrase lands - not after
  // the capture commits. note_capture is the Rec hold: the watch's
  // isRecording && rec_is_note, carried here as deck_capture_note.
  bool note_capture = isRecording && deck_capture_note;
  if (voiceHeard || voiceRecording || comRecording || note_capture) { buttonMillis = millis(); }
  if (voiceAwaitingReply) {
    buttonMillis = millis();
    // a reply that never comes must not hold the panel on for ever; while it is
    // actually being spoken the hold continues
    if (!isPlaying && !say_stream_active && !audio.isRunning() && millis() - voiceAwaitingSince > 30000) {
      voiceAwaitingReply = false;
      buttonMillis = millis();
    }
  }
  {
    static bool voice_border_on = false;
    static bool voice_border_note = false;
    bool want_border = voiceHeard || voiceRecording || comRecording || note_capture;
    bool want_note = note_capture;
    if (want_border != voice_border_on
        || (want_border && want_note != voice_border_note)) {
      voice_border_on = want_border;
      voice_border_note = want_note;
      voice_border_show(want_border, want_note);
    }
  }
  // the Guide's answer is a few seconds' notice, not a screen of its own
  if (say_shown_at && millis() - say_shown_at > SAY_TEXT_MS) {
    say_shown_at = 0;
    if (say_label) { lv_obj_add_flag(say_label, LV_OBJ_FLAG_HIDDEN); }
  }
  // The panel sleeps after the idle timeout and any input (anything that
  // refreshes buttonMillis) brings it back. The flag makes each transition
  // happen exactly once: the wake branch used to re-run tft.begin() - a
  // half-second panel re-init - on every loop whenever brightness restored as
  // 0, which is what a wiped config produces.
  if (millis() - buttonMillis > DEFAULT_SCREEN_TIMEOUT && !screenAsleep) {
    tempBrightness = lastBrightness;
    configSave();

    // instant: the old 16-step fade cost ~0.5 s of the sleep transition and
    // nobody is reading the screen at that point
    setBrightness(0);

      //If you need other peripherals to maintain power, please set the IO port to hold

    tft.writecommand(0x10);      //set display enter sleep mode
    screenAsleep = true;
    // Sleep mode stops more than the panel: the radios and the CPU go down too,
    // and the first touch, key or trackball move brings them back. A clip being
    // recorded or played (or an answer still on its way) keeps the deck awake -
    // light sleep would stall the microphone and the network fetch.
    if (lightSleep) {
      bool busy = isPlaying || say_stream_active || isRecording || audio.isRunning() || sayFetchRunning ||
                  voiceRecording || comRecording || voiceAwaitingReply;
      if (!busy) {
        deck_low_power_sleep();
        buttonMillis = millis();
      }
    }
  }
  else if (screenAsleep && millis() - buttonMillis < DEFAULT_SCREEN_TIMEOUT) {
    // Wake the panel out of its own sleep command; a full tft.begin() here was
    // a ~half-second re-init of a display that was never reset.
    screenAsleep = false;
    tft.writecommand(0x11);      // sleep out
    delay(120);
    tft.writecommand(0x29);      // display on
    uint8_t target = brightnessLevel > 0 ? (uint8_t)brightnessLevel : (uint8_t)7;
    setBrightness(target);
    // A room push that landed while the panel was dark is waiting: build it in
    // the same pass that lights the screen, not from the push.
    if (room_dirty && jw_room == "room") {
      room_dirty = false;
      uint32_t b0 = micros();
      presidents_buttons();
      remote_writer();
      presidents_title();
      roomBuildUs = micros() - b0;
    }
    lv_task_handler();
  }
  uint32_t tAfterSleep = millis();
  // The radio's power save follows the panel: quiet while the deck is lit, and
  // back to modem sleep once it is dark (see deck_wifi_sleep).
  deck_wifi_sleep(!screenAsleep);

  // [perf]: what the passes since the last line cost, so the panel's share is
  // visible without catching the moment it stalls on USB. The averages are over
  // the window; a full 320x240 screen is 76800 px.
  static uint32_t perfAt = 0, perfLoops = 0, perfLoopMs = 0, perfUiMs = 0,
                  perfSrvMs = 0, perfFlushUs = 0, perfPx = 0, perfMaxMs = 0,
                  perfFront = 0, perfTouch = 0, perfGl = 0, perfTail = 0;
  {
    uint32_t pass = millis() - loopStart;
    perfLoops++;
    perfLoopMs += pass;
    perfUiMs += tBeforeServer - loopStart;
    perfSrvMs += tAfterRadio - tBeforeServer;
    perfFlushUs += dispFlushUs;
    perfPx += dispFlushPx;
    perfFront += tUiPoll - loopStart;
    perfTouch += tUiTouch - tUiPoll;
    perfGl += tUiGl - tUiTouch;
    perfTail += tBeforeServer - tUiGl;
    if (pass > perfMaxMs) { perfMaxMs = pass; }
    uint32_t now = millis();
    if (perfAt && now - perfAt >= 5000) {
      uint32_t span = now - perfAt;
      uint32_t pxps = (uint32_t)((uint64_t)perfPx * 1000 / span);
      deckLog("[perf] %u loops %ums avg=%ums ui=%ums[front %u touch %u lvgl %u tail %u] srv=%ums flush=%ums px=%u ps=%d max=%ums",
              (unsigned)perfLoops, (unsigned)span,
              (unsigned)(perfLoopMs / perfLoops),
              (unsigned)(perfUiMs / perfLoops),
              (unsigned)(perfFront / perfLoops),
              (unsigned)(perfTouch / perfLoops),
              (unsigned)(perfGl / perfLoops),
              (unsigned)(perfTail / perfLoops),
              (unsigned)(perfSrvMs / perfLoops),
              (unsigned)(perfFlushUs / 1000 / perfLoops),
              (unsigned)pxps, (int)WiFi.getSleep(), (unsigned)perfMaxMs);
      perfLoops = perfLoopMs = perfUiMs = perfSrvMs = perfFlushUs = perfPx = perfMaxMs = 0;
      perfFront = perfTouch = perfGl = perfTail = 0;
      perfAt = now;
    }
    else if (!perfAt) { perfAt = now; }
  }

  // A quiet heartbeat. The USB CDC only talks while a host is listening, and a
  // periodic line makes "is the deck alive, and is the GPS up?" answerable
  // without having to catch the boot output.
  uint32_t loopEnd = millis();
  if (loopEnd - loopStart > 200) {
    deckLog("[deck] slow loop %u ms (ui %u, server+radio %u, gps %u, sleep %u, rest %u) flush %u ms/%u px build %u ms bright=%u last=%u lvl=%u idle=%u",
            (unsigned)(loopEnd - loopStart), (unsigned)(tBeforeServer - loopStart),
            (unsigned)(tAfterRadio - tBeforeServer), (unsigned)(tAfterGps - tAfterRadio),
            (unsigned)(tAfterSleep - tAfterGps), (unsigned)(loopEnd - tAfterSleep),
            (unsigned)(dispFlushUs / 1000), (unsigned)dispFlushPx, (unsigned)(roomBuildUs / 1000),
            (unsigned)(currentBrightness), (unsigned)lastBrightness, (unsigned)brightnessLevel,
            (unsigned)(millis() - buttonMillis));
  }
  static uint32_t lastBeat = 0;
  if (millis() - lastBeat > 30000) {
    lastBeat = millis();
    deckLog("[deck] alive heap=%u room=%s gps=%d",
            (unsigned)ESP.getFreeHeap(), jw_room.c_str(), (int)gpsReady);
  }
}

