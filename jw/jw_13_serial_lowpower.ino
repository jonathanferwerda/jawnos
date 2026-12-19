static void tilt_serial_command(String line) {
  line.trim();
  line.toLowerCase();
  if (line == "tiltdbg on") {
    tiltDbg = true;
    Serial.println("[tilt] debug on");
  }
  else if (line == "tiltdbg off") {
    tiltDbg = false;
    Serial.println("[tilt] debug off");
  }
  else if (line == "tilt on") {
    tiltWake = true;
    configSave();
    Serial.println("[tilt] wrist wake on");
  }
  else if (line == "tilt off") {
    tiltWake = false;
    configSave();
    Serial.println("[tilt] wrist wake off");
  }
  else if (line == "espnow" || line == "espnow status") {
    espnow_status();
  }
  else if (line == "espnow ping") {
    espnow_send_ping();
  }
  else if (line == "espnow on" || line == "espnow off") {
    espnow_set_enabled(line == "espnow on");
  }
  else if (line == "tiltsim") {
    // feed the machine raises without moving the watch, using the poses the
    // 2026-12-07 field capture actually held (rest z ~9-10, look z ~0-2) and the
    // worn standing raise (arm at the side z ~-1, worn look z ~7.4). The real
    // sensor samples are ignored while this runs. The raise direction is auto,
    // so both rest classes are exercised. If a raise is said while dozing, the
    // doze should end and the screen sit for a short look.
    wrist_sim = true;
    // phase 1: the laptop/lap raise -- resting screen tilted up/away, then a fast
    // turn to the reading pose (z ~1.5). Must detect.
    wristPollReset();
    for (int i = 0; i < 40; i++) { wristPollStep(-2.8f, -1.0f, 9.5f, millis()); delay(30); }
    for (int i = 0; i <= 8; i++) {
      float t = i / 8.0f;
      wristPollStep(-2.8f + 2.2f * t, -1.0f + 10.6f * t, 9.5f - 8.0f * t, millis());
      delay(30);
    }
    bool look = false;
    for (int i = 0; i < 20; i++) {
      if (wristPollStep(-0.6f, 9.6f, 1.5f, millis())) { look = true; }
      delay(30);
    }
    // phase 1b: the standing raise -- arm at the side (screen vertical, z ~-1),
    // then the turn up to the worn look (z ~7.4). Must detect; this is the pose
    // the laptop capture did not cover.
    wristPollReset();
    for (int i = 0; i < 40; i++) { wristPollStep(-0.6f, 9.6f, -1.1f, millis()); delay(30); }
    for (int i = 0; i <= 8; i++) {
      float t = i / 8.0f;
      wristPollStep(-0.6f - 5.6f * t, 9.6f - 8.0f * t, -1.1f + 8.5f * t, millis());
      delay(30);
    }
    bool side = false;
    for (int i = 0; i < 20; i++) {
      if (wristPollStep(-6.2f, 1.6f, 7.4f, millis())) { side = true; }
      delay(30);
    }
    // phase 2: the walk -- the arm swinging at the side with no still pose to arm
    // from, then a turn up to the worn look (z ~7.4). This is the real walking
    // case: the machine must arm while the arm is moving, or the raise is
    // ignored (the 2026-12-09 regression).
    wristPollReset();
    float wx = -0.6f, wy = 9.6f, wz = -1.1f;
    for (int i = 0; i < 80; i++) {
      float th = 0.5f * sinf((float)i * 0.1885f);   // ~1 Hz swing at a 30 ms sample
      wx = -0.6f;
      wy = 9.6f * cosf(th) + 1.1f * sinf(th);
      wz = 9.6f * sinf(th) - 1.1f * cosf(th);
      wristPollStep(wx, wy, wz, millis());
      delay(30);
    }
    for (int i = 0; i <= 8; i++) {
      float t = i / 8.0f;
      wristPollStep(wx + (-6.2f - wx) * t, wy + (1.6f - wy) * t, wz + (7.4f - wz) * t, millis());
      delay(30);
    }
    bool pickup = false;
    for (int i = 0; i < 20; i++) {
      if (wristPollStep(-6.2f, 1.6f, 7.4f, millis())) { pickup = true; }
      delay(30);
    }
    // phase 3: the reading look coming back down to the resting pose. Must stay
    // quiet: it turns away from the face and settles out of the band.
    wristPollReset();
    for (int i = 0; i < 40; i++) { wristPollStep(-0.6f, 9.6f, 1.5f, millis()); delay(30); }
    for (int i = 0; i <= 8; i++) {
      float t = i / 8.0f;
      wristPollStep(-0.6f - 2.2f * t, 9.6f - 10.6f * t, 1.5f + 8.0f * t, millis());
      delay(30);
    }
    bool set_down = false;
    for (int i = 0; i < 20; i++) {
      if (wristPollStep(-2.8f, -1.0f, 9.5f, millis())) { set_down = true; }
      delay(30);
    }
    wrist_sim = false;
    Serial.printf("[tiltsim] worn raise=%s side=%s walk=%s back=%s\n",
                  look ? "detected" : "MISSED", side ? "detected" : "MISSED",
                  pickup ? "detected" : "MISSED",
                  set_down ? "FIRED" : "quiet");
    if ((look || side || pickup) && dozing) {
      Serial.println("[tilt] wrist raise: lighting the screen (sim)");
      tilt_wake_short = true;
      pmuIrq = true;
    }
  }
  else if (line == "tilt now") {
    // a short blocking capture on the same machine the doze loop feeds: move
    // the arm during it and the answer is whatever the machine decides
    bool was = tiltDbg;
    tiltDbg = true;
    uint32_t until = millis() + 3000;
    bool got = false;
    while ((int32_t)(until - millis()) > 0) {
      if (wristPoll()) { got = true; break; }
      delay(20);
    }
    Serial.println(got ? "[tilt] now: raise detected" : "[tilt] now: no raise");
    tiltDbg = was;
  }
  else if (line == "tilt status") {
    const char *dir = (wrist_raise_sign == 0.0f) ? "auto"
                    : (wrist_raise_sign > 0.0f ? "up" : "down");
    Serial.printf("[tilt] wake=%d dbg=%d armed=%d rose=%d have=%d lz=%.1f sz=%.1f sign=%s band=%.1f..%.1f\n",
                  (int)tiltWake, (int)tiltDbg, (int)wrist_armed, (int)wrist_rose,
                  (int)wrist_have, wrist_lz, wrist_sz, dir,
                  wrist_look_zlow, wrist_look_zhigh);
  }
  else if (line.startsWith("tilt sign")) {
    // tune the raise direction from a capture: 0 (the default) chooses it from
    // the rest pose -- a face-up rest turns z down, the arm at the side turns it
    // up; +/-1 forces one direction for a watch whose poses disagree
    float s = 0;
    if (sscanf(line.c_str(), "tilt sign %f", &s) == 1 &&
        (s == 0.0f || s == 1.0f || s == -1.0f)) {
      wrist_raise_sign = s;
    }
    const char *dir = (wrist_raise_sign == 0.0f) ? "auto (face-up rest -> z down, arm at side -> z up)"
                    : (wrist_raise_sign > 0.0f ? "up (dz > 0)" : "down (dz < 0)");
    Serial.printf("[tilt] raise sign %s\n", dir);
  }
  else if (line.startsWith("tilt band")) {
    // tune the settled-pose window: the look must land above <low> and below
    // <high>; keep the resting/away pose outside it
    float lo = 0, hi = 0;
    if (sscanf(line.c_str(), "tilt band %f %f", &lo, &hi) == 2 && hi > lo) {
      wrist_look_zlow = lo;
      wrist_look_zhigh = hi;
    }
    Serial.printf("[tilt] band %.1f..%.1f\n", wrist_look_zlow, wrist_look_zhigh);
  }
  else if (line.startsWith("volset ")) {
    // Bench control for the local codec volume. The Configure slider is the
    // only other way to move it, and a chirp bench has no hand on the watch.
    int v = line.substring(7).toInt();
    if (v >= 0 && v <= 100) {
      volumeLevel = v;
      configSave();
      Serial.printf("VOLUME %d\n", volumeLevel);
    }
  }
  else if (line == "vol+" || line == "vol up" || line == "vol-" || line == "vol down") {
    // The watch has no Vol+/- key of its own yet (the Configure slider is this
    // watch's speaker), so this is the hook a key or a face calls. It sends the
    // house volume tap over BLE; the Pico or the bridge carries it to the
    // manager and the volume_result arrives on loop2.
    int delta = (line.endsWith("+") || line == "vol up") ? 5 : -5;
    bool sent = house_volume_tap(delta, "all");
    Serial.println(sent ? "[vol] sent over BLE" : "[vol] no BLE link");
  }
  else if (line == "crown") {
    // press the crown, then run this: does the PMU latch the event at all?
    uint64_t status = watch.pmic.irq().readStatus();
    Serial.printf("[crown] status=0x%llx short=%d long=%d\n",
                  (unsigned long long)status,
                  (int)watch.pmic.irq().isPekeyShortPress(status),
                  (int)watch.pmic.irq().isPekeyLongPress(status));
  }
  else if (line.startsWith("sleep ")) {
    // The Set room's Sleep toggle without touching the screen: "sleep on",
    // "sleep off", "sleep status". The console is how a watch on USB is driven
    // during a battery or notification test, when nothing can tap the panel.
    String v = line.substring(6);
    v.trim();
    if (v == "on" || v == "off") {
      lightSleep = (v == "on");
      configSave();
      Serial.printf("[sleep] setting %s\n", lightSleep ? "on" : "off");
    }
    else {
      Serial.printf("[sleep] setting %s (use sleep on|off)\n", lightSleep ? "on" : "off");
    }
  }
  else if (line == "wifi on" || line == "wifi off" || line == "wifi status") {
    // The next_appt fetch that arms a notification timer only runs on WiFi (see
    // lowPowerEnergyHandler), so a watch driven over USB needs this to exercise
    // an appointment the same way it runs in the house.
    if (line == "wifi on") {
      wifi_enabled = true;
      configSave();
      wifi_join_requested = true;
      Serial.println("[wifi] joining");
    }
    else if (line == "wifi off") {
      wifi_enabled = false;
      WiFi.disconnect();
      configSave();
      Serial.println("[wifi] off");
    }
    else {
      Serial.printf("[wifi] enabled=%d status=%d ip=%s\n", (int)wifi_enabled,
                    (int)WiFi.status(), WiFi.localIP().toString().c_str());
    }
  }
  else if (line == "sleeptest") {
    // what the light-sleep entry arms, and what the IDF says about it. Run it
    // over USB: the sleep itself needs the cable out, but validation does not.
    watch.pmic.irq().readStatus();
    rtc_gpio_pullup_en((gpio_num_t)PMU_INT);
    rtc_gpio_pulldown_dis((gpio_num_t)PMU_INT);
    esp_err_t e1 = esp_sleep_enable_ext1_wakeup(_BV(PMU_INT), ESP_EXT1_WAKEUP_ALL_LOW);
    esp_err_t e2 = gpio_wakeup_enable((gpio_num_t)SENSOR_INT, GPIO_INTR_HIGH_LEVEL);
    esp_err_t e3 = esp_sleep_enable_gpio_wakeup();
    Serial.printf("[sleeptest] ext1=%d gpio_enable=%d gpio_wakeup=%d pmu_int=%d sensor_int=%d\n",
                  (int)e1, (int)e2, (int)e3, (int)PMU_INT, (int)SENSOR_INT);
    esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_ALL);
  }
  else if (line == "crumb") {
    crumbs_dump();
  }
  else if (line == "diag" || line == "diag dump") {
    diagDump();
  }
  else if (line == "diag on" || line == "diag off") {
    diagMode = (line == "diag on");
    configSave();
    Serial.printf("[diag] %s\n", diagMode ? "on" : "off");
  }
  else if (line == "diag clear") {
    deleteFile(FFat, DIAG_PATH);
    Serial.println("[diag] cleared");
  }
  else if (line == "tiltlog on") {
    tilt_log_flush();
    deleteFile(FFat, TILT_LOG_PATH);
    tilt_log_bytes = 0;
    tiltLog = true;
    Serial.println("[tiltlog] logging poses to " TILT_LOG_PATH);
  }
  else if (line == "tiltlog off") {
    tiltLog = false;
    tilt_log_flush();
    Serial.printf("[tiltlog] stopped, %u bytes\n", (unsigned)tilt_log_bytes);
  }
  else if (line == "tiltlog clear") {
    tiltLog = false;
    tilt_log_len = 0;
    tilt_log_buf[0] = '\0';
    tilt_log_bytes = 0;
    deleteFile(FFat, TILT_LOG_PATH);
    Serial.println("[tiltlog] cleared");
  }
  else if (line == "tiltlog dump") {
    // printed in chunks: one huge Serial.print has wedged the USB console before
    File f = FFat.open(TILT_LOG_PATH, "r");
    if (!f) {
      Serial.println("[tiltlog] none");
    }
    else {
      Serial.printf("[tiltlog] %u bytes\n", (unsigned)f.size());
      char buf[256];
      while (f.available()) {
        int k = f.read((uint8_t *)buf, sizeof(buf) - 1);
        if (k <= 0) {
          break;
        }
        buf[k] = '\0';
        Serial.print(buf);
        delay(2);
      }
      Serial.println("[tiltlog] end");
      f.close();
    }
  }
  else if (line == "crash") {
    // test the breadcrumb path: the next boot should say "crash test"
    crumb("crash test");
    Serial.println("[crumb] aborting now");
    Serial.flush();
    abort();
  }
  else if (line == "heap") {
    // what a room push has to work with: the largest single block matters as
    // much as the total, because the payload needs one contiguous ~25 KB, and
    // the display's SPI flush takes its bounce from the DMA-capable pool - the
    // failures show up there first ("setup_dma_priv_buffer")
    Serial.printf("[heap] free=%u max=%u min=%u psram=%u/%u\n",
                  (unsigned)ESP.getFreeHeap(), (unsigned)ESP.getMaxAllocHeap(),
                  (unsigned)ESP.getMinFreeHeap(),
                  (unsigned)ESP.getFreePsram(), (unsigned)ESP.getPsramSize());
    Serial.printf("[heap] int=%u int_max=%u dma=%u dma_max=%u dma_min=%u\n",
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                  (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_DMA),
                  (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_DMA),
                  (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_DMA));
  }
  else if (line.startsWith("heapfast")) {
    // sample the DMA pool fast while a known-triggering sequence runs (a clip
    // shipping while the screen repaints): the LCD's per-flush bounce fails in a
    // dip that the one-shot 'heap' can miss. On core 0 so the ui keeps drawing.
    int secs = line.substring(8).toInt();
    xTaskCreatePinnedToCore(heapfast_task, "heapfast", 3072, (void *)(intptr_t)secs, 1, NULL, 0);
  }
  else if (line == "awake") {
    // hold the screen on for console-driven testing (voice, LCD): rebase the
    // timeout the way a touch does, so a probe needs no hand on the watch
    buttonMillis = millis();
    wrist_look_watch = false;
    Serial.println("[console] screen timeout rebased");
  }
  else if (line == "time") {
    // the watch face reads the hardware clock; this says what both of them hold
    struct tm pcf_tm = {};
    watch.rtc.getDateTime(&pcf_tm);
    Serial.printf("[rtc] pcf %04d-%02d-%02d %02d:%02d:%02d | esp %s | offset %ld | sys=%ld\n",
                  pcf_tm.tm_year + 1900, pcf_tm.tm_mon + 1, pcf_tm.tm_mday,
                  pcf_tm.tm_hour, pcf_tm.tm_min, pcf_tm.tm_sec,
                  rtc.getTime("%Y-%m-%d %H:%M:%S").c_str(), offset, (long)time(NULL));
  }
  else if (line == "blestop on") {
    ble_state_off = true;   // the watch stops asking, the phone stops pushing
    Serial.println("[ble] state requests off");
  }
  else if (line == "blestop off") {
    ble_state_off = false;
    Serial.println("[ble] state requests on");
  }
  else if (line == "voicedbg on") {
    voiceDbg = true;
    Serial.println("[voice] debug on");
  }
  else if (line == "voicedbg off") {
    voiceDbg = false;
    Serial.println("[voice] debug off");
  }
  else if (line == "voice") {
    // one hands-free capture: record on speech, stop on silence, ship the clip
    // to the homebase for whisper. The console trigger exists so the VAD can be
    // tuned over USB without touching the UI.
    Serial.println("[voice] listening for a command");
    voiceListenStart(true);
  }
  else if (line.startsWith("vtrig")) {
    // pick the voice model from the console, for tuning over USB: the panel's
    // Now Me push is unreliable over BLE. "vtrig hey_jawn" / "vtrig vad" / "vtrig off".
    String m = line.substring(5);
    m.trim();
    voice_trigger = m;
    Serial.printf("[voice] trigger '%s'\n", voice_trigger.c_str());
    voiceCaptureEnabled = (m.length() && m != "off");
    voiceListening = false;          // let any running listener exit so the model reloads
    delay(150);
    if (voiceCaptureEnabled) { voiceListenStart(false); }
  }
  else if (line.startsWith("vfloor")) {
    // the end-of-speech floor, for tuning over USB: "vfloor auto" follows the
    // room, "vfloor 1800" pins it. The room figure the auto floor rides on is
    // printed beside it, so an adjustment is a measurement and not a guess.
    String f = line.substring(6);
    f.trim();
    voice_floor = f.length() ? f : "auto";
    Serial.printf("[voice] floor '%s' (room %u -> %u)\n", voice_floor.c_str(),
                  (unsigned)voice_ambient_rms, (unsigned)voice_end_floor());
  }
  else if (line == "blecycle") {
    // exercise the async bring-up the way a wake does: tear the radio down, then
    // start it from the core-0 task. Run it over USB to prove the task path is
    // sound without needing the cable out.
    Serial.println("[ble] cycle: stop, then async start");
    stop_ble_transfer();
    ble_start_async();
  }
  else if (line == "blesim") {
    // reproduce a 25 KB room push without the phone: same message, same queue,
    // none of the BLE task; if this survives, the panic lives in the radio path.
    // The base is captured once: pushing the payload back into itself would
    // grow the message every run and the sizes would stop being the phone's.
    static String blesim_base;
    if (blesim_base.length() == 0) {
      blesim_base = before_me;
    }
    String pad = "";
    while (pad.length() < 20000) {
      pad += "pad-pad-pad-pad-pad-pad-pad-pad-pad-";
    }
    String inner = blesim_base.substring(1, blesim_base.length() - 1);
    String msg = "{\"type\":\"room\",\"data\":{\"room\":1,\"payload\":{\"pad\":\"" + pad + "\"," + inner + "}}}";
    Serial.printf("[blesim] queueing %u bytes\n", (unsigned)msg.length());
    queue_ble_message(msg);
  }
  else if (line.startsWith("blesimframe")) {
    // the same push as blesim, but through the daemon's framing and split into
    // the 52 chunks it really arrives in, fed from a task with the BLE stack's
    // own stack budget: this is the reassembly path, exercisable without the phone
    int rounds = line.substring(11).toInt();
    if (rounds <= 0) {
      rounds = 1;
    }
    static String blesimframe_base;
    if (blesimframe_base.length() == 0) {
      blesimframe_base = before_me;
    }
    Serial.printf("[blesimframe] %d round(s)\n", rounds);
    xTaskCreatePinnedToCore(blesimframe_task, "bleSimTask", 3584, (void *)(intptr_t)rounds, 1, NULL, 0);
  }
  else if (line == "lora" || line.startsWith("lora ")) {
    // the LoRa bench (jw_17): "lora", "lora cfg sf=12 bw=125 pwr=22",
    // "lora ping n=20 b=48 gap=1200". The deck takes the same commands.
    loraBenchCommand(line.length() > 4 ? line.substring(5) : String(""));
    // This poll also runs inside the doze beat, where readRadio() still hears
    // packets but jawn_loop() (and so the ping tick) does not run. Leave the
    // doze the way a crown press does, and rebase the screen timeout so a run
    // is not cut short by the screen going dark.
    buttonMillis = millis();
    pmuIrq = true;
  }
  else if (line == "nap" || line.startsWith("nap ")) {
    // The nap journal (jw_19): "nap" reports, "nap clear" starts a run from an
    // empty file, and "nap rx=on" leaves the modem listening through the naps so
    // an overnight drain can be compared with the parked build.
    String what = line.length() > 4 ? line.substring(4) : String("");
    what.trim();
    if (what == "clear") {
      nap_log_clear();
    }
    else if (what == "rx=on") {
      nap_rx_during_nap = true;
      Serial.println("[nap] rx during nap on: the modem listens through the naps");
    }
    else if (what == "rx=off") {
      nap_rx_during_nap = false;
      Serial.println("[nap] rx during nap off: the modem parks");
    }
    else {
      nap_log_report();
    }
  }
  else if (line == "dump") {
    // the CSV the overnight run wrote, for a bench read once the cable is back
    nap_log_dump();
  }
  else if (line == "irtest" || line.startsWith("irtest ")) {
    // A watch on USB can prove the emitter's carrier: `irtest` sends one known
    // NEC frame, `irtest burst`/`on` a 200 ms 38 kHz burst, and `irtest off`
    // the same burst with the carrier disabled. The transmitter logs the
    // carrier result, so a silent LED is told apart from an unmodulated one.
    String what = (line == "irtest") ? String("nec") : line.substring(7);
    what.trim();
    int symbols = 0;
    const char *error = nullptr;
    bool ok = false;
    if (what == "nec") {
      ok = jw_ir_test_nec(&symbols, &error);
    }
    else if (what == "burst" || what == "on" || what == "off") {
      uint32_t khz = (what == "off") ? 0 : 38;
      ok = jw_ir_send_raw(String("200000"), khz, &symbols, &error);
    }
    else {
      Serial.println("[ir] use irtest, irtest burst, irtest on or irtest off");
      return;
    }
    Serial.printf("[ir] irtest %s symbols=%d ok=%d error=%s\n",
                  what.c_str(), symbols, ok ? 1 : 0, error ? error : "-");
  }
  else if (line == "tone16") {
    Serial.println("TONE16 cmd");
    chirp_tone(1000, 200, 16000);
  }
  else if (line == "tone19") {
    Serial.println("TONE19 cmd");
    chirp_tone(19000, 200, 48000);
  }
  else if (line.startsWith("tone ")) {
    int sp1 = line.indexOf(' ', 5);
    int sp2 = (sp1 > 0) ? line.indexOf(' ', sp1 + 1) : -1;
    String fs = line.substring(5, (sp1 > 0) ? sp1 : line.length());
    String ms = (sp1 > 0) ? line.substring(sp1 + 1, (sp2 > 0) ? sp2 : line.length()) : String("");
    float freq = fs.toFloat();
    uint32_t dur = (uint32_t)ms.toInt();
    uint32_t rate = (sp2 > 0) ? (uint32_t)line.substring(sp2 + 1).toInt() : 48000;
    Serial.printf("TONE cmd %d %u %u\n", (int)freq, (unsigned)dur, (unsigned)rate);
    if (freq >= 100 && dur >= 10) {
      chirp_tone(freq, dur, rate);
    }
    else {
      Serial.println("TONE ERR freq ms [rate]");
    }
  }
  else if (line.startsWith("rec ")) {
    unsigned long sec = 0, rate = 0;
    int got = sscanf(line.c_str() + 4, "%lu %lu", &sec, &rate);
    if (got >= 1) {
      chirp_record((uint32_t)(sec ? sec : 2), (uint32_t)((got >= 2 && rate) ? rate : 48000));
    }
    else {
      Serial.println("REC ERR seconds [rate]");
    }
  }
  else if (line.startsWith("dump ")) {
    chirp_dump(line.substring(5));
  }
  else if (line.startsWith("syms ")) {
    // "SYMS [tone_ms gap_ms] <hex>": the house packs the frame, the watch plays
    // one tone per digit. The ultrasonic tone table and the timing come from the
    // host profile, so a frame is ninety characters and the watch needs no codec.
    String args = line.substring(5);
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
    chirp_symbols(tone_ms, gap_ms, hex);
  }

}

static void tilt_serial_poll() {
  static String line;
  while (Serial.available()) {
    int c = Serial.read();
    if (c == '\r') {
      continue;
    }
    if (c == '\n') {
      tilt_serial_command(line);
      line = "";
    }
    else if (line.length() < 256) {
      // A chirp symbol line is about ninety characters; the old 48-character
      // cap cut it in half, so the watch played a truncated frame.
      line += (char)c;
    }
  }
}

// How long the bridge is kept up after the screen goes dark. A burst of taps
// arrives within a few seconds of the screen going off; after this the link is
// torn down and the real light sleep starts (see lowPowerEnergyHandler). An
// always-on link is a dozing 80 MHz core plus a radio, which is what drained the
// watch overnight while the setting said it was sleeping.
#define BLE_LINGER_MS 20000
// Guards the one re-entry into lowPowerEnergyHandler below: a doze that started
// with the cable in must hand over to the sleep path when it is pulled, but a
// plug/unplug cycle must not nest deeper than that.
static bool sleep_handler_reentering = false;

void lowPowerEnergyHandler()
{
  Serial.println("Enter light sleep mode!");
 
  // the panel is going dark; a wake should start from the plain clock, while the
  // review ring below keeps the notification for the Not button
  notification_viewing = 0;
  buttonMillis = 0;
  brightnessLevel = watch.getBrightness();
  tilt_log_marker("sleep br", brightnessLevel);
  // straight to black: the 65-step fade cost a few hundred ms of the user's
  // "slow to turn the screen off" and bought nothing
  watch.setBrightness(0);

  sportsIrq = false;
  tapWake = false;          // a tap from before the screen went dark is not a wake request
  pmuIrq = false;
  // any marker from a past raise is about that wake, not this one
  tilt_wake_short = false;
  // going back down cancels a radio restore the last wake scheduled: a glance
  // that ended before it came due should never pay the bring-up
  ble_restore_at = 0;
  if (WiFi.status() == WL_CONNECTED && buttoned_before && homebaseIP.length() > 0) {
    String req = "https://" + homebaseIP + "/watch/next_appt?format=sleep";
    Serial.println(req);
    wakeup_time = 0;
    String wakeup_string = https_request(req);
    if (wakeup_string != "failure") {
      Serial.println(wakeup_string);
      notifications = JSON.parse(wakeup_string);

    }
    notifications_processor();

  }
  else { notifications_processor(); }
  //TODO: Low power consumption not debugged
  configSave();
 // Serial.flush(); 
  watch.sleepDisplay();

  // everything from here until the screen is back is "asleep": the crown click
  // that ends a real light sleep is still latched in the PMU, and without this it
  // would read as a click while awake and put the watch straight back to sleep
  dozing = true;
  wrist_look_watch = false;   // the glance ends with the screen
  wristPollReset();    // both sleep paths start their pose from scratch

  // A burst of taps has to ride one connection: the real sleep below tears the
  // radio down (stop_ble_transfer) and only the crown wakes the chip, so every
  // press after the screen went dark paid for a fresh bring-up and a central
  // reconnect. Hold the bridge for a short window after the screen goes off -
  // long enough for a run of presses - and then tear it down and sleep. Keeping
  // the link for as long as a central was attached (the 2026-11-07 build) meant
  // the watch never entered the real sleep at home at all: the doze runs at
  // 80 MHz with the radio up, which is the battery drain, not the saving.
  const bool want_sleep = lightSleep && !watch.isUsbIn();
  // A bridge push that asked for the house Wi-Fi must not be slept through: the
  // join lives in jawn_loop(), which this handler owns until it returns, so get
  // out now and let it run with the panel dark. The doze state and the panel are
  // left as they were; jawn_loop() joins whether or not dozing is set, and a
  // crown in the same pass still earns its screen through the tail below.
  if (wifi_join_requested && !pmuIrq) {
    Serial.println("[sleep] wifi push: staying up to join");
    // only the clock the wake tail would have restored is needed now
    setCpuFrequencyMhz(240);
    return;
  }
  if (want_sleep && ble_link_ready()) {
    Serial.println("[sleep] bridge held for a tap burst");
    doze_until_crown(millis() + BLE_LINGER_MS);
    if (pmuIrq) {
      Serial.println("[sleep] wake inside the bridge window");
    }
  }
  // the linger keeps the radio up, so a push may land after the check above:
  // same reason, and a crown caught inside the window still gets its screen.
  // The doze state and the panel are left as they were; the join runs in
  // jawn_loop() with the screen dark.
  if (wifi_join_requested && !pmuIrq) {
    Serial.println("[sleep] wifi push in the bridge window: staying up to join");
    // the linger's doze exits with dozing cleared; the panel is dark, so put
    // the asleep state back for the voice gate and the radio restore
    dozing = true;
    setCpuFrequencyMhz(240);   // the wake tail is skipped; the join needs the clock
    return;
  }
  if (want_sleep && !pmuIrq) {
    // a bridge linger ends with dozing cleared; the real sleep is still "asleep"
    // for the voice ship task, which must not start a send while the radio goes
    dozing = true;
    Serial.println("right before sleep");
    crumb("ls enter");
    // what the battery was as the screen went down: the wake row pairs with it
    nap_log_write("sleep");
    nap_log_wake_pending = true;
    // a latched PMU event keeps PMU_INT pulled low, and EXT1 would read that as
    // "the crown is being held" and bounce straight back out of the sleep
    watch.pmic.irq().readStatus();
    crumb("ls pmu");
    // the pin is pulled up in the digital domain, but the RTC pad has its own
    // pull state that has to be set for the wake to be seen
    rtc_gpio_pullup_en((gpio_num_t)PMU_INT);
    uint64_t wakeup_pin = _BV(PMU_INT);
    esp_sleep_enable_ext1_wakeup((wakeup_pin), ESP_EXT1_WAKEUP_ALL_LOW);
    crumb("ls ext1");
    // the sensor line is active high and level triggered, so it cannot ride
    // EXT1's one level setting along with the crown's active-low PMU_INT; the
    // GPIO wake configures the pin on its own. Any tilt/tap/step already
    // latched is drained first, so the sleep does not bounce back up on a
    // stale event.
    watch.loopSensor();
    tapWake = false;          // drop any tap this drain just re-delivered
    crumb("ls sensor");
    // The sensor line is deliberately NOT a wake source: this board's sensor
    // interrupt pin is the one that crash-looped the radio when wired up (see
    // settingSensor), and a raise only needs a sample every 100 ms, which the
    // nap timer already gives. So the crown rides EXT1 alone and nothing
    // competes with the button for the wake (2026-10-10).
 
    int default_wakeup = (60 * 60 * 3);
    int64_t notify_us = -1;      // no notification scheduled: sleep until a pin moves
    if (wakeup_time != 0) {
      if (wakeup_time > default_wakeup) {
        wakeup_time = default_wakeup;
      }
      Serial.printf("Waking in %ld seconds\n", (long)wakeup_time);
      notify_us = (int64_t)wakeup_time * 1000000LL;
    }
    bool temp_bt_enabled = bt_enabled;
    crumb("ls ble");
    stop_ble_transfer();
    wifi_down_for_nap();
    // Only the crown may wake the chip from here: with the battery and charger
    // IRQs enabled, any VBUS or charge event would assert the PMU line and
    // bounce the chip out of light sleep. This is the masking the library's own
    // lightSleep() uses; the full set is restored once the naps are over.
    watch.pmic.irq().disable(AXP2101Irq::IRQ_ALL_MASK);
    watch.pmic.irq().enable(AXP2101Irq::IRQ_PEKEY_SHORT_PRESS | AXP2101Irq::IRQ_PEKEY_LONG_PRESS);
    watch.pmic.irq().clearStatus();
    crumb("ls irq");

    // The modem goes to sleep for the nap loop below: it cannot wake this chip
    // (DIO1 is a plain GPIO, and only PMU_INT and the timer are armed), so a
    // listening SX1262 would draw its receive current through every nap and
    // still be deaf. Parked once here rather than around each nap, which would
    // pay the SPI wake/sleep pair ten times a second on a wrist-raise nap.
    radio_park_for_nap();

    // Only the crown (EXT1) and the nap timer wake the chip. While the wrist
    // raise is on the naps stay short, so a stall in here is a bug, not a long
    // sleep: put the main task on the watchdog so a hang reboots the watch
    // instead of leaving a dead, dark screen that only a power cycle clears
    // (2026-10-10). Only a raise that passes the state machine earns the screen.
    bool wdt_here = tiltWake && (esp_task_wdt_add(NULL) == ESP_OK);
    bool wrist_wake = false;
    bool tap_wake = false;
    bool ext1_warned = false;
    bool nap_marked = false;
    nap_phase = 0;
    nap_count = 0;
    uint32_t last_real_nap = millis();
    uint32_t sleep_began = millis();
    esp_sleep_wakeup_cause_t wakeup_reason = ESP_SLEEP_WAKEUP_UNDEFINED;
    while (true) {
      // Pump the library's own event path before the sleep decision: the doze
      // loop catches the crown through it, and here it is a second, independent
      // way to see a press alongside the direct PMU status read below.
      watch.loop();
      if (wdt_here) {
        esp_task_wdt_reset();
      }
      if (pmuIrq) {
        pmuIrq = false;
        Serial.println("[tilt] crown latched between naps");
        crumb("ls crown latched");
        wakeup_reason = ESP_SLEEP_WAKEUP_EXT1;
        break;
      }
      // A crown press latched while the chip was up between naps must not be
      // slept through: reading the status reports it and clears the latch, so
      // EXT1 is armed against a clean line. The doze path catches presses the
      // same way.
      if (crown_irq_pending()) {
        Serial.println("[tilt] crown latched between naps");
        crumb("ls crown latched");
        wakeup_reason = ESP_SLEEP_WAKEUP_EXT1;
        break;
      }
      if (millis() - last_real_nap > 15000) {
        // fifteen seconds without one real nap: something (a phantom PMU level)
        // is bouncing every sleep. Come back up rather than stay dark and
        // unpressable.
        Serial.println("[tilt] no real nap for 15s; waking");
        crumb("ls no-nap wake");
        wrist_wake = true;
        break;
      }
      int64_t remaining_us = notify_us;
      if (notify_us > 0) {
        remaining_us = notify_us - (int64_t)(millis() - sleep_began) * 1000LL;
        if (remaining_us <= 0) {
          wakeup_reason = ESP_SLEEP_WAKEUP_TIMER;
          nap_phase = 8;
          break;                  // the notification is due
        }
      }
      int64_t nap_us = remaining_us;
      if (tiltWake) {
        // The raise machine needs a sample every ~100 ms at rest and every
        // ~40 ms while the arm is doing something (WRIST_REST_MS/WRIST_ARM_MS).
        // A 200 ms nap only gave it 5 Hz, and a raise whose turn happened
        // between two samples was rejected — that is why wrist wake worked
        // with light sleep off (the doze loop polls at ~15 ms) and not with it
        // on. 100 ms is the machine's own "still" rate; a fast turn pulls the
        // next naps down to 40 ms.
        int64_t poll_us = (millis() < wrist_fast_until) ? 40000LL : 100000LL;
        if (nap_us < 0 || poll_us < nap_us) {
          nap_us = poll_us;
        }
      }
      nap_phase = 11;
      rtc_gpio_pullup_en((gpio_num_t)PMU_INT);
      rtc_gpio_pulldown_dis((gpio_num_t)PMU_INT);
      esp_err_t ext1_arm = esp_sleep_enable_ext1_wakeup(_BV(PMU_INT), ESP_EXT1_WAKEUP_ALL_LOW);
      if (ext1_arm != ESP_OK && !ext1_warned) {
        // if this ever fails the crown cannot wake the watch from light sleep;
        // say so once instead of sleeping into a dead button
        Serial.printf("[sleep] ext1 arm failed: %d\n", (int)ext1_arm);
        crumb("ls ext1 arm fail");
        ext1_warned = true;
      }
      uint32_t nap_began = millis();
      nap_count++;
      if (!nap_marked) {
        crumb("ls nap");
      }
      nap_phase = 12;
      if (nap_us > 0) {
        // Armed last, immediately before the sleep. The 40-100 ms countdown
        // used to start before the RTC-pin and EXT1 setup above, and a nap
        // that expired in that window was lost: the watch then slept with only
        // the crown armed and the watchdog reset it (reason 7, last "ls woke").
        esp_sleep_enable_timer_wakeup((uint64_t)nap_us);
      }
      nap_phase = 13;
      esp_light_sleep_start();
      nap_phase = 2;
      if (!nap_marked) {
        crumb("ls woke");
        nap_marked = true;
      }
      if (millis() - nap_began > 50) {
        last_real_nap = millis();
      }
      wakeup_reason = esp_sleep_get_wakeup_cause();
      nap_phase = 3;
      // The cause names one source; read the PMU too, so a press the EXT1
      // wakeup missed is still caught before the decision (2026-10-10).
      if (wakeup_reason != ESP_SLEEP_WAKEUP_EXT1 && crown_irq_pending()) {
        Serial.println("[tilt] crown found latched after a nap");
        crumb("ls crown after nap");
        wakeup_reason = ESP_SLEEP_WAKEUP_EXT1;
      }
      if (wakeup_reason == ESP_SLEEP_WAKEUP_EXT1) {
        // the press was meant for the sleep; read the status once more so the
        // awake path does not handle the same click as a fresh one
        nap_phase = 7;
        watch.pmic.irq().readStatus();
        crumb("ls crown");
        break;                    // the crown
      }
      if (wakeup_reason == ESP_SLEEP_WAKEUP_TIMER && tiltWake) {
        // a nap, not the notification (that is checked at the top): sample the
        // wrist and sink back down
        nap_phase = 4;
        watch.loopSensor();
        nap_phase = 5;
        // A double tap is read here, not by an ESP wake source: SENSOR_INT stays
        // unarmed (settingSensor), so the <=100 ms nap is what catches the
        // latched event. Consume it so the next nap does not see it again.
        if (tapWake) {
          tapWake = false;
          tap_wake = true;
          crumb("ls tap");
          nap_phase = 9;
          break;
        }
        // The nap paces the sampling here, but wristPoll's throttle is the same
        // 100 ms as the nap: a nap that returned a hair early failed `now -
        // wrist_last_sample < interval` and skipped its sample, so the arm's
        // turn could fall between two of them. The pose log replays a look on
        // every sample while the wrist missed it -- so take this nap's sample.
        wrist_last_sample = 0;
        nap_phase = 6;
        if (wristPoll()) {
          wrist_wake = true;
          tilt_log_marker("ls raise", (long)(wrist_lz * 10));
          crumb("ls raise");
          nap_phase = 9;
          break;
        }
        continue;
      }
      nap_phase = 9;
      break;                      // the notification timer, or a refused sleep
    }
    if (wdt_here) {
      esp_task_wdt_delete(NULL);
    }
    // Every way out of the nap loop lands here - the timer, the crown, a tap, a
    // raise, a sleep the chip refused - so this is where the parked modem is
    // armed again. It comes before anything below that can run the doze loop,
    // whose readRadio() still has to hear packets.
    radio_rearm_after_nap();
    wifi_wake_from_nap();
    Serial.println("right after sleep");
    crumb("ls exit");
    // the awake watch wants the whole event set back (charger, battery, key)
    watch.pmic.irq().disable(AXP2101Irq::IRQ_ALL_MASK);
    watch.pmic.irq().enable(
      AXP2101Irq::IRQ_VBUS_INSERT |
      AXP2101Irq::IRQ_VBUS_REMOVE |
      AXP2101Irq::IRQ_BAT_CHG_START |
      AXP2101Irq::IRQ_BAT_CHG_DONE |
      AXP2101Irq::IRQ_PEKEY_SHORT_PRESS |
      AXP2101Irq::IRQ_PEKEY_LONG_PRESS);
    watch.pmic.irq().clearStatus();
    // the screen comes back before the radio: the BLE stack takes seconds to
    // come up, and waking it first left the display dark while it did
    // instant, like the sleep side: no fade to sit through on the way up
    watch.setBrightness(brightnessLevel);
    tilt_log_marker("ls wake br", watch.getBrightness());
    // The other half of the journal pair, now that the screen is back: a flash
    // append is not something to do while a wrist raise is still lighting up.
    if (nap_log_wake_pending) {
      nap_log_wake_pending = false;
      nap_log_write("wake");
    }
    if (temp_bt_enabled == true) {
      // off the wake's critical path: the screen is already back. A wrist glance
      // used to skip this, but a button pressed on a freshly woken watch then had
      // no link to send over - so the radio now comes up on every wake and a tap
      // works straight away.
      ble_restore_at = millis() + 1200;
    }

    if (tap_wake) {
      Serial.println("[tap] double tap: lighting the screen");
      tilt_wake_short = true;
    } else if (wrist_wake) {
      Serial.println("[tilt] wrist raise: screen up");
      tilt_wake_short = true;
    } else if (wakeup_reason == ESP_SLEEP_WAKEUP_TIMER) {
      crumb("ls notify");
      Serial.println("Wakeup was caused by the timer!");
      // the timer was armed for next_notification_index, not for slot 0
      int idx = next_notification_index;
      if (idx < 0 || idx >= notifications.length()) {
        idx = 0;
      }
      next_notification = 0;
      if (notifications.length() > 0) {
        notification_display(notifications[idx]);
        notifications[idx] = undefined;
      }
      next_notification_index = -1;
    } else if (wakeup_reason == ESP_SLEEP_WAKEUP_EXT0 || wakeup_reason == ESP_SLEEP_WAKEUP_EXT1) {
        Serial.println("Wakeup was caused by an external GPIO button!");
    } else {
        // Returns ESP_SLEEP_WAKEUP_UNDEFINED (0) if it was a normal power-on or hard reset
        Serial.printf("Wakeup was not from sleep. Code: %d\n", wakeup_reason);
        if (wakeup_reason == ESP_SLEEP_WAKEUP_UNDEFINED) {
          // the chip refused the light sleep (an attached USB serial does that), so the
          // "sleep" returned at once; doze properly instead of bouncing the screen
          // off and on again every few seconds. If the cable is what refused it, a
          // later unplug ends the doze rather than leaving the core at 80 MHz.
          doze_until_crown(0, lightSleep && watch.isUsbIn());
          if (lightSleep && !watch.isUsbIn() && !sleep_handler_reentering) {
            sleep_handler_reentering = true;
            lowPowerEnergyHandler();
            sleep_handler_reentering = false;
            return;
          }
        }
    }


  } else if (!want_sleep) {
    if (lightSleep) {
      // an attached USB serial both refuses the light sleep and wakes the chip
      // straight out of it, so doze properly until the cable is out
      Serial.println("[sleep] USB is attached, dozing instead of light sleeping");
    }
    doze_until_crown(0, lightSleep);
    if (wifi_join_requested && !pmuIrq) {
      // the doze ended on a bridge push, not on the crown: return before the
      // wake tail so the join runs with the display still dark. The doze state
      // and the panel are left as they were; jawn_loop() joins regardless.
      Serial.println("[sleep] wifi push: staying up to join");
      // doze_until_crown leaves dozing cleared; the panel is dark, so put the
      // asleep state back for the voice gate and the radio restore
      dozing = true;
      setCpuFrequencyMhz(240);   // the tail is where 240 comes back; skip the screen only
      return;
    }
    if (lightSleep && !watch.isUsbIn() && !sleep_handler_reentering) {
      // the cable was pulled while we dozed: run the decision again so the real
      // light sleep (and the notification fetch) starts now
      sleep_handler_reentering = true;
      lowPowerEnergyHandler();
      sleep_handler_reentering = false;
      return;
    }
  }
  if (brightnessLevel <= 1) {
    brightnessLevel = 20;
  }
  dozing = false;
  watch.wakeupDisplay();

  watch.setBrightness(brightnessLevel);
  tilt_log_marker("wake br", watch.getBrightness());
  Serial.println("just before frequency");
  setCpuFrequencyMhz(240);
  step_writer();
  if (tilt_wake_short) {
    // a wrist raise earns a glance, not the full timeout: arm the deadline as
    // if the full timeout had almost elapsed, leaving TILT_WAKE_LOOK_MS. A
    // touch rebases buttonMillis through touch_watch() and the full timeout
    // is back. The tail is where this belongs: loop()'s wake block can be
    // starved by the motion that always follows a raise.
    tilt_wake_short = false;
    if (DEFAULT_SCREEN_TIMEOUT > (long)TILT_WAKE_LOOK_MS) {
      buttonMillis = millis() - (uint32_t)(DEFAULT_SCREEN_TIMEOUT - TILT_WAKE_LOOK_MS);
      Serial.printf("[tilt] short wake: %ld seconds\n", (long)TILT_WAKE_LOOK_MS / 1000);
    }
    // the arm is up: keep the glance alive while it stays there and drop the
    // screen the moment it comes down (wrist_look_monitor)
    wrist_look_watch = true;
    wrist_look_since = millis();
    wrist_look_release = 0;
  }
  // the event that woke us is spent, loop() would only re-run wakeup() for it
  pmuIrq = false;
  //JSONVar dct;
  //dct["task"] = "homebasePing";
  //dualCoreTaskMaker(dct);

}

