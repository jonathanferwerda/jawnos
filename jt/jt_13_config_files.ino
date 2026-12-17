void configSave() {
  JSONVar conf;
  if (wifi_ap_enabled == true) {
    conf["wifi_ap_enabled"] = "on";
  }
  else {
    conf["wifi_ap_enabled"] = "off";
  }
  if (wifi_enabled == true) {
    conf["wifi_enabled"] = "on";
  }
  else {
    conf["wifi_enabled"] = "off";
  }
  if (bt_enabled == true) {
    conf["bt_enabled"] = "on";
  }
  else {
    conf["bt_enabled"] = "off";
  }
  if (lightSleep == true) {
    conf["lightsleep"] = "on";
  }
  else {
    conf["lightsleep"] = "off";
  }
  // the diagnostic toggle rides with the rest of the picture, so the next boot
  // knows whether to record its reason to /diag.txt
  conf["diag"] = diagMode ? "on" : "off";
  if (loraChatBroadcaster == true) {
    conf["loraChatBroadcaster"] = "on";
  }
  else {
    conf["loraChatBroadcaster"] = "off";
  }
  if (loraChatReceiver == true) {
    conf["loraChatReceiver"] = "on";
  }
  else {
    conf["loraChatReceiver"] = "off";
  }
  conf["lorawan_enabled"] = lorawan_enabled ? "on" : "off";
  conf["lorawan_band"] = lorawan_band;
  conf["lorawan_subband"] = lorawan_subband;
  conf["lorawan_join_eui"] = lorawan_join_eui;
  conf["lorawan_dev_eui"] = lorawan_dev_eui;
  conf["lorawan_app_key"] = lorawan_app_key;
  conf["lorawan_fport"] = lorawan_fport;
  conf["lorawan_confirmed"] = lorawan_confirmed ? "on" : "off";
  // raw LoRa and GPS settings: these describe the modem and receiver the panel
  // tuned, so they survive a reboot even before the next Now Me
  conf["lora_frequency"] = lora_frequency;
  conf["lora_spreading_factor"] = lora_spreading_factor;
  conf["lora_bandwidth"] = lora_bandwidth;
  conf["lora_tx_power"] = lora_tx_power;
  conf["gps_enabled"] = gps_enabled ? "on" : "off";
  conf["gps_constellation"] = gps_constellation;
  conf["gps_rate"] = gps_rate;
  if (buttoned_before == true) {
    conf["buttoned_before"] = "on";
  }
  else {
    conf["buttoned_before"] = "off";
  }

  conf["tauth_remote_enabled"] = tauth_remote_enabled;
  conf["offset"] = offset;
  conf["mouse_move_relative"] = mouse_move_relative;
  conf["before_me"] = before_me;
  conf["jw_room"] = jw_room;
  conf["pen_target"] = pen_target;
  conf["pen_room_uuid"] = pen_room_uuid;
  conf["name"] = name;
  conf["authorization"] = authorization;
  conf["ssid"] = ssid;
  conf["password"] = password;
  conf["ap_ssid"] = ap_ssid;
  conf["ap_password"] = ap_password;
  String aj = JSON.stringify(authorization_json);
  conf["aj"] = aj;
  conf["auth_count"] = auth_count;
  conf["before_me"] = before_me;
  conf["homebase"] = homebase;
  conf["homebaseIP"] = homebaseIP;
  conf["twshomebaseIP"] = twshomebaseIP;
  conf["thomebaseIP"] = thomebaseIP;
  // The preferred House machine is what a reboot restores; the active
  // addresses may name a temporary fallback.
  conf["homebase_preferredIP"] = homebase_preferredIP.length() ? homebase_preferredIP : homebaseIP;
  conf["thomebase_preferredIP"] = thomebase_preferredIP.length() ? thomebase_preferredIP : thomebaseIP;
  conf["twshomebase_preferredIP"] = twshomebase_preferredIP.length() ? twshomebase_preferredIP : twshomebaseIP;
  conf["computer_name"] = computer_name;
  conf["brightness"] = brightnessLevel;
  conf["room_count"] = room_count;
  // the panel's voice setting: the trigger names the model voice_trigger_apply()
  // arms, the floor is what a wake capture ends on. Kept so the choice survives
  // a restart even before the next Now Me.
  conf["voice_trigger"] = voice_trigger;
  conf["voice_floor"] = voice_floor;
  // the live Studio uplink Now Me delivered (address, stream index, key)
  conf["audio_uplink"] = audio_uplink;
  conf["audio_stream"] = audio_stream;
  conf["audio_key"] = audio_key;
  conf["volume"] = volumeLevel;
  conf["fontSize"] = fontSize;
  conf["fontSelect"] = fontSelect;
  conf["community_room"] = community_room;
  conf["account_room"] = account_room;
  conf["project_room"] = project_room;
  conf["club_room"] = club_room;
  conf["team_room"] = team_room;
  conf["contact_room"] = contact_room;
  String wigi_wah = JSON.stringify(wigi);
  conf["wigi"] = wigi_wah;
  String returner = JSON.stringify(conf);
  // keep the clean-boot marker honest even when the picture is unchanged: setup()
  // wrote "saving" as it restored, and a failed fetch writes "failure", and a
  // boot that reads either would restore from the backup. A tiny read, and a
  // write only when the marker is not already clean.
  if (!bootreport_is_clean()) {
    writeFile(FFat, "/bootreport.txt", "success");
  }
  // a deck that has nothing configured must not write the empty picture over
  // its own flash: a blank save cements a wipe for good
  if (homebaseIP.length() == 0 && authorization.length() == 0 &&
      ssid.length() == 0 && buttoned_before == false) {
    deckLog("[config] nothing configured yet; not saving");
    return;
  }
  // an unchanged picture is not written at all: the screen-sleep save used to
  // flash the whole config every time
  if (returner == config_saved_sig) {
    return;
  }
  deckLog("[config] saving %u bytes", (unsigned)returner.length());
  // LittleFS truncates in place, so a reset mid-save leaves a clobbered
  // config.json; stage in a temp file, drop the old one, then rename over it
  writeFile(FFat, "/config.tmp", returner.c_str());
  if (FFat.exists("/config.json")) {
    FFat.remove("/config.json");
  }
  if (!FFat.rename("/config.tmp", "/config.json")) {
    writeFile(FFat, "/config.json", returner.c_str());
  }
  config_saved_sig = returner;
}

// the picture a never-configured deck comes up with: a boot with nothing
// usable to restore, and Configure's Delete, both start from here
void configDefaults() {
  before_me = "";
  jw_room = "gate";
  pen_target = "pen";
  pen_room_uuid = "";
  homebase = "";
  name = "LilyGo T-Deck Pro";
  homebaseIP = "";
  thomebaseIP = "";
  twshomebaseIP = "";
  homebase_preferredIP = "";
  thomebase_preferredIP = "";
  twshomebase_preferredIP = "";
  house_node_count = 0;
  offset = 0;
  rtc.offset = 0;
  computer_name = "";
  authorization = "";
  ssid = "";
  room_count = 6;
  brightnessLevel = 5;
  volumeLevel = 5;
  fontSize = 4;
  fontSelect = "";
  password = "";
  ap_ssid = base_ap_ssid;
  ap_password = base_ap_password;
  authorization_json = JSON.parse("[]");
  wigi = JSON.parse("[]");
  auth_count = 0;
  mouse_move_relative = "off";
  buttoned_before = false;
  wifi_ap_enabled = false;
  wifi_enabled = false;
  bt_enabled = true;      // the preference: the radio is wanted
  lightSleep = false;
  diagMode = false;
	  loraChatBroadcaster = false;
	  loraChatReceiver = false;
	  lorawan_enabled = false;
	  lorawan_band = "EU433";
	  lorawan_subband = 1;
	  lorawan_join_eui = "";
	  lorawan_dev_eui = "";
	  lorawan_app_key = "";
	  lorawan_fport = 1;
	  lorawan_confirmed = false;
	  lorawan_last_error = "";
	  lora_frequency = 433.0;
	  lora_spreading_factor = 9;
	  lora_bandwidth = 125.0;
	  lora_tx_power = 22;
	  lora_last_rssi = 0;
	  lora_last_snr = 0;
	  gps_enabled = true;
	  gps_constellation = "gps_glonass";
	  gps_rate = 1;
  tauth_remote_enabled = "off";
  voice_trigger = "off";
  voice_floor = "auto";
  audio_uplink = "";
  audio_stream = -1;
  audio_key = "";
  voiceCaptureEnabled = false;
  account_room, community_room, club_room, team_room, contact_room, project_room = "";
}

void configDelete() {
  deleteFile(FFat, "/config.json");
  deckLog("[config] deleted");
  writeFile(FFat, "/bootreport.txt", "deleting");
  configDefaults();
}


// a config file is only worth restoring if it says the deck has been set up;
// a clobbered or half-written one parses fine but every field is null/zero,
// and that picture must never win
static bool config_is_live(JSONVar conf) {
  if (String((const char *)conf["homebaseIP"]).length() > 0) return true;
  if (String((const char *)conf["ssid"]).length() > 0) return true;
  if (String((const char *)conf["authorization"]).length() > 0) return true;
  if (String((const char *)conf["buttoned_before"]) == "on") return true;
  return false;
}

void configRestore() {
  // start from the factory picture and let the file overlay it: a clobbered
  // field then falls back to its default instead of dragging the deck to zero
  configDefaults();
  returner = "";
  returner = readFile(FFat, "/config.json");
  writeFile(FFat, "/bootreport.txt", "saving");

  JSONVar conf = JSON.parse(returner);
  if (config_is_live(conf)) {
    before_me = (const char *)conf["before_me"];
    community_room = (const char *)conf["community_room"];
    club_room = (const char *)conf["club_room"];
    team_room = (const char *)conf["team_room"];
    project_room = (const char *)conf["project_room"];
    account_room = (const char *)conf["account_room"];
    contact_room = (const char *)conf["contact_room"];
    name = (const char *)conf["name"];
    offset = conf["offset"];
    rtc.offset = offset;
    homebase = (const char *)conf["homebase"];
    homebaseIP = (const char *)conf["homebaseIP"];
    twshomebaseIP = (const char *)conf["twshomebaseIP"];
    thomebaseIP = (const char *)conf["thomebaseIP"];
    homebase_preferredIP = (const char *)conf["homebase_preferredIP"];
    thomebase_preferredIP = (const char *)conf["thomebase_preferredIP"];
    twshomebase_preferredIP = (const char *)conf["twshomebase_preferredIP"];
    if (homebase_preferredIP.length() == 0) { homebase_preferredIP = homebaseIP; }
    if (thomebase_preferredIP.length() == 0) { thomebase_preferredIP = thomebaseIP; }
    if (twshomebase_preferredIP.length() == 0) { twshomebase_preferredIP = twshomebaseIP; }
    house_remember_preferred();
    computer_name = (const char *)conf["computer_name"];
    authorization = (const char *)conf["authorization"];
    ssid = (const char *)conf["ssid"];

    brightnessLevel = conf["brightness"];
    volumeLevel = conf["volume"];
    room_count = conf["room_count"];
    // A config that could not be written (a full flash leaves config.json at 0
    // bytes) parses as all zeroes, which would boot to a dark, silent device
    // with 0 rooms. Keep the device usable enough to fix itself.
    if (brightnessLevel < 1) {
      brightnessLevel = 5;
    }
    if (volumeLevel < 1) {
      volumeLevel = 5;
    }
    if (room_count < 1) {
      room_count = 6;
    }
    fontSize = conf["fontSize"];
    fontSelect = (const char * )conf["fontSelect"];
    setBrightness(brightnessLevel);
    password = (const char *)conf["password"];
    ap_ssid = (const char *)conf["ap_ssid"];
    ap_password = (const char *)conf["ap_password"];
    String aj = (const char *)conf["aj"];
    authorization_json = JSON.parse(aj);
    String wigi_wah = (const char *)conf["wigi"];
    wigi = JSON.parse(wigi_wah);

    auth_count = conf["auth_count"];
    authorization_dedupe();   // a save from before the replacement rule can hold one house many times
    mouse_move_relative = (const char *)conf["mouse_move_relative"];
    { String vt = (const char *)conf["voice_trigger"]; if (vt.length()) { voice_trigger = vt; } }
    { String vf = (const char *)conf["voice_floor"]; if (vf.length()) { voice_floor = vf; } }
    // A config from before the uplink has no key here; the defaults above stand.
    if (conf.hasOwnProperty("audio_uplink")) { audio_uplink = (const char *)conf["audio_uplink"]; }
    if (conf.hasOwnProperty("audio_stream")) { audio_stream = (int)conf["audio_stream"]; }
    if (conf.hasOwnProperty("audio_key")) { audio_key = (const char *)conf["audio_key"]; }

    String bb = (const char *)conf["buttoned_before"];
    if (bb == "on") {
      buttoned_before = true;
    }
    else {
      buttoned_before = false;
    }
    String wpae = (const char *)conf["wifi_ap_enabled"];
    if (wpae == "on") {
      wifi_ap_enabled = true;
      accesspoint_start();
    }
    else {
      wifi_ap_enabled = false;
    }

    String we = (const char *)conf["wifi_enabled"];
    if (we == "on") {
      wifi_enabled = true;
    }
    else {
      wifi_enabled = false;
    }
    String bte = (const char *)conf["bt_enabled"];
    if (bte == "on") {
      bt_enabled = true;
      btStartPending = true;   // loop() starts it; doing it here panicked boards on boot
    }
    else {
      bt_enabled = false;
      stop_ble_transfer();
    }
    String ls = (const char *)conf["lightsleep"];
    if (ls == "on") {
      lightSleep = true;
    }
    else {
      lightSleep = false;
    }
    String dg = (const char *)conf["diag"];
    if (dg == "on") {
      diagMode = true;
    }
    else {
      diagMode = false;
    }
    wifi_start_async();
    String lcb = (const char *)conf["loraChatBroadcaster"];
    if (lcb == "on") {
      loraChatBroadcaster = true;
    }
    else {
      loraChatBroadcaster = false;
    }
    String lcr = (const char *)conf["loraChatReceiver"];
    if (lcr == "on") {
      loraChatReceiver = true;
    }
    else {
      loraChatReceiver = false;
    }
    String lwe = (const char *)conf["lorawan_enabled"];
    lorawan_enabled = (lwe == "on");
    String lwb = (const char *)conf["lorawan_band"];
    if (lwb.length()) { lorawan_band = lwb; }
	    int lws = conf["lorawan_subband"];
	    lorawan_subband = (lws >= 1 && lws <= 8) ? (uint8_t)lws : 1;
    lorawan_join_eui = (const char *)conf["lorawan_join_eui"];
    lorawan_dev_eui = (const char *)conf["lorawan_dev_eui"];
    lorawan_app_key = (const char *)conf["lorawan_app_key"];
	    int lwf = conf["lorawan_fport"];
	    lorawan_fport = (lwf >= 1 && lwf <= 223) ? (uint8_t)lwf : 1;
    lorawan_confirmed = (String((const char *)conf["lorawan_confirmed"]) == "on");
    // raw LoRa and GPS settings; a value the modem/PCAS cannot use falls back
    // to the default configDefaults() just installed
    double lfq = conf["lora_frequency"];
    if (lfq >= 150.0 && lfq <= 960.0) { lora_frequency = (float)lfq; }
    int lsf = conf["lora_spreading_factor"];
    if (lsf >= 7 && lsf <= 12) { lora_spreading_factor = (uint8_t)lsf; }
    double lbw = conf["lora_bandwidth"];
    if (lbw == 125.0 || lbw == 250.0 || lbw == 500.0) { lora_bandwidth = (float)lbw; }
    int ltp = conf["lora_tx_power"];
    if (ltp >= 0 && ltp <= 22) { lora_tx_power = (int8_t)ltp; }
    String gps_en = (const char *)conf["gps_enabled"];
    if (gps_en == "on" || gps_en == "off") { gps_enabled = (gps_en == "on"); }
    String gps_c = (const char *)conf["gps_constellation"];
    if (gps_c == "gps_glonass" || gps_c == "all" || gps_c == "gps_bds" ||
        gps_c == "gps" || gps_c == "glonass" || gps_c == "bds") {
      gps_constellation = gps_c;
    }
    // configSave writes this as a JSON number, so read it as one
    int gps_r = conf["gps_rate"];
    if (gps_r == 1 || gps_r == 2 || gps_r == 5) { gps_rate = (uint8_t)gps_r; }
    tauth_remote_enabled = (const char *)conf["tauth_remote_enabled"];
    if (tauth_remote_enabled == "on") {
      // Not here: the dial blocks on the connect timeout, and this is setup().
      // loop() makes it once the room is on screen.
      tauth_connect_pending = true;
    }
    else {
      tauth_cancel();
    }
  }
  if (bt_enabled == true && btStartPending == false) {
    // the defaults (or a live config) say the radio should be on; arm the
    // deferred start that loop() runs once the boot has settled
    btStartPending = true;
  }
  voice_trigger_apply();   // arm the listener for the restored voice setting
  call_the_president("restore");
  jw_room = (const char *)conf["jw_room"];
  // An older config has no target yet; the Pen conversation stays the default.
  if (conf.hasOwnProperty("pen_target")) {
    String pt = (const char *)conf["pen_target"];
    pen_target = (pt == "guide") ? "guide" : "pen";
  }
  if (conf.hasOwnProperty("pen_room_uuid")) {
    pen_room_uuid = (const char *)conf["pen_room_uuid"];
  }
  troom = "home";
  if (jw_room == "room") {
    rb_count = 0;    
    remote_room();


  }
  else if (jw_room == "watch") {
    clock_writer();
  }
  else if (jw_room == "configure") {
    setting_room();
  }
  else if (jw_room == "net") {
    net_room();
  }
  else if (jw_room == "chat") {
    chat_displayer();
  }
  else if (jw_room == "pen") {
    pen_room();
  }
  else {
    clock_writer();
  }
  lv_task_handler();

}


void writeFile(fs::FS &fs, const char * path, const char *  message) {
  Serial.printf("Writing file: %s\r\n", path);
  File file = fs.open(path, FILE_WRITE);
  if (!file) {
    Serial.println("- failed to open file for writing");
    return;
  }
  if (file.print(message)) {
    Serial.println("- file written");
  } else {
    Serial.println("- write failed");
  }
  listDir(FFat, "/", 0);
  file.close();
}

String readFile(fs::FS &fs, const char * path) {
  // Serial.printf("Reading file: %s\r\n", path);

  File file = fs.open(path);
  if (!file || file.isDirectory()) {
     Serial.println("- failed to open file for reading");
    return "failure";
  }

  // A damaged FAT can report a size its truncated cluster chain cannot deliver:
  // `available()` then never reaches zero and the boot spins here for ever (the
  // deck sat at 90% after a power cut mid-write). Bound the read, and stop on a
  // read error instead of treating it as a byte.
  while (file.available() && returner.length() < 65536) {
    int c = file.read();
    if (c < 0) { break; }
    returner += (char)c;
  }
  if (file.available()) {
    deckLog("[file] %s: stopped at %u bytes, the FAT says %u", path,
            (unsigned)returner.length(), (unsigned)file.size());
  }
  file.close();
  // a size, not the file: this used to print it a character at a time, and a
  // 25 KB config walked the console into a wedge on every boot
  deckLog("[file] %s: %u bytes", path, (unsigned)returner.length());
  return returner;
}

void appendFile(fs::FS &fs, const char * path, const char * message) {
  // Serial.printf("Appending to file: %s\r\n", path);

  File file = fs.open(path, FILE_APPEND);
  if (!file) {
    // Serial.println("- failed to open file for appending");
    return;
  }
  if (file.print(message)) {
    // Serial.println("- message appended");
  } else {
    // Serial.println("- append failed");
  }

  file.close();
}

// phase ids from jt_12 (the sleep path's last breadcrumb)
static const char *diag_phase_name(uint32_t p) {
  switch (p) {
    case DIAG_PHASE_TEARDOWN: return "teardown";
    case DIAG_PHASE_NAP_LOOP: return "nap-loop";
    case DIAG_PHASE_SLEEP:    return "sleep";
    case DIAG_PHASE_WOKE:     return "woke";
    case DIAG_PHASE_REFUSED:  return "refused";
    case DIAG_PHASE_EXIT:     return "exit";
    default:                  return "boot";
  }
}

// A light-sleep crash reboots with no host on the USB, so the boot banner and
// the panic dump go nowhere. Record them to FFat instead: the reason this boot
// happened, the sleep/wake cause, and the last breadcrumb the nap left in
// RTC_NOINIT (with its free heap). The Set room's Diag toggle decides whether a
// boot writes one.
static void diagRecordBoot() {
  if (!diagMode) {
    return;
  }
  String when = rtc.getTime("%Y-%m-%d %H:%M:%S");
  const char *phase = "boot";
  uint32_t naps = 0;
  if (diag_magic == DIAG_MAGIC) {
    phase = diag_phase_name(diag_phase);
    naps = diag_naps;
  }
  char line[160];
  snprintf(line, sizeof(line),
           "[diag] %s reason=%d wake=%d phase=%s nap=%u free=%u\n",
           when.c_str(), (int)esp_reset_reason(),
           (int)esp_sleep_get_wakeup_cause(), phase, (unsigned)naps,
           (unsigned)ESP.getFreeHeap());
  // a short history, not an unbounded log: start over once it fills
  File f = FFat.open(DIAG_PATH, FILE_APPEND);
  if (!f) {
    return;
  }
  if (f.size() > DIAG_MAX_BYTES) {
    f.close();
    deleteFile(FFat, DIAG_PATH);
    f = FFat.open(DIAG_PATH, FILE_APPEND);
    if (!f) {
      return;
    }
  }
  f.print(line);
  f.close();
  Serial.print(line);
}

// The `diag` console command: dump what the boots recorded. Printed in chunks:
// one huge Serial.print has wedged the USB console before.
static void diagDump() {
  File f = FFat.open(DIAG_PATH, "r");
  if (!f) {
    Serial.println("[diag] none");
    return;
  }
  Serial.printf("[diag] %u bytes\n", (unsigned)f.size());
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
  Serial.println("[diag] end");
  f.close();
}

void createDir(fs::FS &fs, const char * path){
    Serial.printf("Creating Dir: %s\n", path);
    if (!fs.open(path)) {
      if(fs.mkdir(path)){
          Serial.println("Dir created");
      } else {
          Serial.println("mkdir failed");
      }
    }
    else {
      Serial.println("Directory Exists");
    }
}

void listDir(fs::FS &fs, const char * dirname, uint8_t levels) {
  Serial.printf("Listing directory: %s\r\n", dirname);

  File root = fs.open(dirname);
  if (!root) {
    Serial.println("- failed to open directory");
    return;
  }
  if (!root.isDirectory()) {
    Serial.println(" - not a directory");
    return;
  }

  File file = root.openNextFile();
  while (file) {
    if (file.isDirectory()) {
      Serial.print("  DIR : ");
      Serial.println(file.name());
      if (levels) {
        listDir(fs, file.path(), levels - 1);
      }
    } else {
      Serial.print("  FILE: ");
      Serial.print(file.name());
      Serial.print("\tSIZE: ");
      Serial.println(file.size());
    }
    file = root.openNextFile();
  }
}

void deleteFile(fs::FS &fs, const char * path) {
  // Serial.printf("Deleting file: %s\r\n", path);

  if (fs.remove(path)) {
    // Serial.println("- file deleted");
  } else {
    // Serial.println("- delete failed");
  }
}

