// ---- LoRaWAN ---------------------------------------------------------------

// The last uplink's verdict, for lorawanStatusJson: "ok", "no_ack" (a
// confirmed frame went out but no downlink acknowledged it) or "too_long" (the
// message did not fit one frame). Kept beside lorawan_last_error so the panel
// can show what actually happened instead of a bare success.
String lorawan_last_result = "ok";

// RadioLib has no NO_ACK code; this local sentinel says "sent, not acknowledged"
// and stays negative so a caller testing `state < 0` still sees a non-success.
#define LORAWAN_ERR_NO_ACK (-1200)

#define LORAWAN_SESSION_PATH "/jawn/lorawan.session"
#define LORAWAN_NONCES_PATH  "/jawn/lorawan.nonces"

// Session persistence so a warm boot resumes its frame counters instead of
// spending the duty-cycle window on another OTAA join. Every FFat operation is
// guarded: a missing, short or corrupt file simply falls back to a fresh join.
static bool lorawanReadBuffer(const char *path, uint8_t *buf, size_t want) {
  if (buf == nullptr || want == 0 || !FFat.exists(path)) { return false; }
  File f = FFat.open(path, "r");
  if (!f) { return false; }
  bool ok = ((size_t)f.size() == want);
  if (ok) { ok = (f.read(buf, want) == want); }
  f.close();
  return ok;
}

static void lorawanWriteBuffer(const char *path, const uint8_t *buf, size_t len) {
  if (buf == nullptr || len == 0) { return; }
  if (!FFat.exists("/jawn")) { createDir(FFat, "/jawn"); }
  File f = FFat.open(path, "w");
  if (!f) { return; }
  f.write(buf, len);
  f.close();
}

static void lorawanLoadSession() {
  if (lorawanNode == nullptr) { return; }
  // The session lives beside the rest of the deck's state; make sure the folder
  // exists so a later save does not depend on config having created it.
  if (!FFat.exists("/jawn")) { createDir(FFat, "/jawn"); }
  uint8_t session[RADIOLIB_LORAWAN_SESSION_BUF_SIZE];
  uint8_t nonces[RADIOLIB_LORAWAN_NONCES_BUF_SIZE];
  // The buffers are independent: a corrupt session must not discard good nonces.
  if (lorawanReadBuffer(LORAWAN_SESSION_PATH, session, sizeof(session))) {
    lorawanNode->setBufferSession(session);
  }
  if (lorawanReadBuffer(LORAWAN_NONCES_PATH, nonces, sizeof(nonces))) {
    lorawanNode->setBufferNonces(nonces);
  }
}

static void lorawanSaveSession() {
  if (lorawanNode == nullptr) { return; }
  lorawanWriteBuffer(LORAWAN_SESSION_PATH, lorawanNode->getBufferSession(), RADIOLIB_LORAWAN_SESSION_BUF_SIZE);
  lorawanWriteBuffer(LORAWAN_NONCES_PATH, lorawanNode->getBufferNonces(), RADIOLIB_LORAWAN_NONCES_BUF_SIZE);
}

String lorawanCleanHex(String value) {
  String out = "";
  for (size_t i = 0; i < value.length(); i++) {
    char c = value[i];
    if (c >= '0' && c <= '9') { out += c; }
    else if (c >= 'a' && c <= 'f') { out += (char)(c - 32); }
    else if (c >= 'A' && c <= 'F') { out += c; }
  }
  return out;
}

int lorawanNibble(char c) {
  if (c >= '0' && c <= '9') { return c - '0'; }
  if (c >= 'A' && c <= 'F') { return c - 'A' + 10; }
  if (c >= 'a' && c <= 'f') { return c - 'a' + 10; }
  return 0;
}

uint64_t lorawanEui(const String& hex) {
  uint64_t value = 0;
  for (int i = 0; i < 16 && i < (int)hex.length(); i++) {
    value = (value << 4) | (uint64_t)lorawanNibble(hex[i]);
  }
  return value;
}

bool lorawanKey(const String& hex, uint8_t *out) {
  if (hex.length() != 32 || out == NULL) { return false; }
  for (int i = 0; i < 16; i++) {
    out[i] = (uint8_t)((lorawanNibble(hex[i * 2]) << 4) | lorawanNibble(hex[i * 2 + 1]));
  }
  return true;
}

const LoRaWANBand_t* lorawanBandFor(const String& band) {
  if (band == "EU868") { return &EU868; }
  if (band == "US915") { return &US915; }
  if (band == "AU915") { return &AU915; }
  if (band == "AS923") { return &AS923; }
  if (band == "AS923_2") { return &AS923_2; }
  if (band == "AS923_3") { return &AS923_3; }
  if (band == "AS923_4") { return &AS923_4; }
  if (band == "KR920") { return &KR920; }
  if (band == "IN865") { return &IN865; }
  if (band == "CN470") { return &CN470; }
  return &EU433;
}

void lorawanBegin() {
  lorawan_last_error = "";
  lorawan_last_result = "ok";
  if (!lorawan_enabled) { return; }
  if (!hasRadio) { lorawan_last_error = "no radio"; return; }
  String join = lorawanCleanHex(lorawan_join_eui);
  String dev = lorawanCleanHex(lorawan_dev_eui);
  String key = lorawanCleanHex(lorawan_app_key);
  if (join.length() != 16 || dev.length() != 16 || key.length() != 32) {
    lorawan_last_error = "credentials incomplete";
    return;
  }
  uint8_t appKey[16];
  if (!lorawanKey(key, appKey)) {
    lorawan_last_error = "bad app key";
    return;
  }
  if (lorawanNode != nullptr) {
    delete lorawanNode;
    lorawanNode = nullptr;
  }
  lorawanNode = new LoRaWANNode(&radio, lorawanBandFor(lorawan_band), lorawan_subband ? lorawan_subband : 1);
  // NULL nwkKey selects LoRaWAN 1.0.x, where the AppKey derives both keys.
  int16_t state = lorawanNode->beginOTAA(lorawanEui(join), lorawanEui(dev), NULL, appKey);
  if (state != RADIOLIB_ERR_NONE) {
    lorawan_last_error = "begin failed " + String(state);
    delete lorawanNode;
    lorawanNode = nullptr;
    return;
  }
  // Restore a saved session before activation: a warm boot keeps its frame
  // counters and skips the OTAA join, which itself spends the duty window.
  lorawanLoadSession();
  lorawanNode->setDutyCycle(true);
  lorawanNode->setADR(true);
  // CSMA (TR013) listens before an uplink on the shared 433 MHz band so two
  // house nodes do not talk over each other. Args: enabled, hops, backoff.
  lorawanNode->setCSMA(true, 4, 2);
  deckLog("[lorawan] ready band=%s sub=%u", lorawan_band.c_str(), (unsigned)lorawan_subband);
}

int16_t lorawanJoin() {
  if (!lorawan_enabled) {
    lorawan_last_error = "LoRaWAN is off";
    return RADIOLIB_ERR_NETWORK_NOT_JOINED;
  }
  if (lorawanNode == nullptr) { lorawanBegin(); }
  if (lorawanNode == nullptr) { return RADIOLIB_ERR_NETWORK_NOT_JOINED; }
  int16_t state = lorawanNode->activateOTAA();
  if (state == RADIOLIB_ERR_NONE || state == RADIOLIB_LORAWAN_SESSION_RESTORED) {
    lorawan_last_error = "";
    // Persist the freshly minted (or restored) session for the next boot.
    lorawanSaveSession();
    deckLog("[lorawan] joined%s", state == RADIOLIB_LORAWAN_SESSION_RESTORED ? " (restored)" : "");
    return RADIOLIB_ERR_NONE;
  }
  lorawan_last_error = "join failed " + String(state);
  deckLog("[lorawan] %s", lorawan_last_error.c_str());
  return state;
}

int16_t lorawanSend(const String& text, bool confirmed) {
  int16_t state = lorawanJoin();
  if (state != RADIOLIB_ERR_NONE) { lorawan_last_result = "error"; return state; }
  if (lorawanNode == nullptr) { lorawan_last_result = "error"; return RADIOLIB_ERR_NETWORK_NOT_JOINED; }
  uint8_t maxLen = lorawanNode->getMaxPayloadLen();
  int total = (int)text.length();
  // One message is one uplink. With the duty cycle on, a second back-to-back
  // chunk cannot go out (RADIOLIB_ERR_UPLINK_UNAVAILABLE), so a message over the
  // frame limit is refused whole rather than cut, which also keeps UTF-8 intact.
  if (total > (int)maxLen) {
    lorawan_last_result = "too_long";
    lorawan_last_error = "message too long: " + String(total) + " > " + String(maxLen);
    deckLog("[lorawan] %s", lorawan_last_error.c_str());
    #ifdef RADIOLIB_ERR_PACKET_TOO_LONG
    return RADIOLIB_ERR_PACKET_TOO_LONG;
    #else
    return RADIOLIB_ERR_UNKNOWN;
    #endif
  }
  String down = "";
  LoRaWANEvent_t eventDown;
  int16_t rx = lorawanNode->sendReceive(text, lorawan_fport ? lorawan_fport : 1, down, confirmed, NULL, &eventDown);
  if (rx < RADIOLIB_ERR_NONE) {
    lorawan_last_result = "error";
    lorawan_last_error = "send failed " + String(rx);
    deckLog("[lorawan] %s", lorawan_last_error.c_str());
    return rx;
  }
  // The frame counter advanced even if no ACK came back, so persist now.
  lorawanSaveSession();
  if (rx > 0 && down.length()) {
    lorawan_last_rssi = eventDown.power;
    if (authorization != "") {
      String request = "https://" + homebaseIP + "/watch/chat_received?message=" + urlEncode(down)
                       + "&username=" + urlEncode(computer_name)
                       + "&transport=lorawan&contact=lora";
      // The downlink is already in hand; reporting it is fire and forget, so a
      // slow house does not hold the caller while the radio is still busy.
      deck_net_post(request);
    }
  }
  // rx is the receive window the node opened (0 = no downlink arrived). An
  // unconfirmed frame needs none; a confirmed frame with no ACK was sent, not
  // delivered. One frame per call: a retry would spend more airtime and can hit
  // the duty-cycle limit.
  if (confirmed && rx <= 0) {
    lorawan_last_result = "no_ack";
    lorawan_last_error = "no ACK";
    deckLog("[lorawan] confirmed frame sent, no ACK");
    #ifdef RADIOLIB_ERR_NO_ACK
    return RADIOLIB_ERR_NO_ACK;
    #else
    return LORAWAN_ERR_NO_ACK;
    #endif
  }
  lorawan_last_result = "ok";
  lorawan_last_error = "";
  return RADIOLIB_ERR_NONE;
}

String lorawanStatusJson() {
  JSONVar st;
  st["enabled"] = lorawan_enabled ? "on" : "off";
  st["band"] = lorawan_band;
  st["subband"] = lorawan_subband;
  st["fport"] = lorawan_fport;
  st["confirmed"] = lorawan_confirmed ? "on" : "off";
  st["has_key"] = lorawan_app_key.length() ? "yes" : "no";
  st["joined"] = (lorawanNode != nullptr && lorawanNode->isActivated()) ? "yes" : "no";
  st["error"] = lorawan_last_error;
  st["last_result"] = lorawan_last_result;
  st["rssi"] = lorawan_last_rssi;
  st["max_payload"] = 0;
  if (lorawanNode != nullptr && lorawanNode->isActivated()) {
    st["max_payload"] = lorawanNode->getMaxPayloadLen();
  }
  return JSON.stringify(st);
}

// The input half of the chat and pen rooms: a scrolling log on top and a one
// line textarea underneath, focused in the keypad group so the keyboard types
// straight into it. LVGL fires LV_EVENT_READY when Enter is pressed.
static void roomInputSend(lv_event_t *e) {
  lv_obj_t *ta = lv_event_get_target_obj(e);
  String text = String(lv_textarea_get_text(ta));
  lv_textarea_set_text(ta, "");
  if (text.length() == 0) {
    return;
  }
  long timestamp = rightNow();
  if (jw_room == "chat") {
    chat_text_writer(computer_name, text, timestamp);
    if (authorization != "") {
      String request = "https://" + homebaseIP + "/watch/chat_received?message=" + urlEncode(text)
                       + "&username=" + urlEncode(computer_name)
                       + "&community=" + urlEncode(community_room) + "&club=" + urlEncode(club_room)
                       + "&team=" + urlEncode(team_room) + "&account=" + urlEncode(account_room)
                       + "&project=" + urlEncode(project_room) + "&contact=" + urlEncode(contact_room)
                       + "&person=" + urlEncode(person_room);
      // No reply is drawn for our own line, so the post goes to core 0 and the
      // keyboard stays responsive while it is on the wire.
      deck_net_post(request);
    }
    loraChatBroadcast(computer_name, text, timestamp);
  }
  else if (jw_room == "pen") {
    chat_text_writer("Me", text, timestamp);
    if (authorization != "") {
      if (pen_target == "guide") {
        String request = "https://" + homebaseIP + "/teletype/guide?message=" + urlEncode(text);
        // A turn waits on a language model: tens of seconds on the loop with the
        // panel frozen. The reply is drawn when it lands.
        deck_net_turn_fetch(request, "Guide");
      }
      else {
        String request = "https://" + homebaseIP + "/teletype/pen?message=" + urlEncode(text)
                         + "&username=" + urlEncode(computer_name);
        if (pen_room_uuid.length()) {
          request += "&conversation_uuid=" + urlEncode(pen_room_uuid);
        }
        deck_net_turn_fetch(request, "Pen");
      }
    }
  }
}

static void roomInputBuild(const char *placeholder, int logTop, int logHeight) {
  room_log_text = "";
  lv_obj_t *box = lv_obj_create(lv_scr_act());
  lv_obj_set_pos(box, 5, logTop);
  lv_obj_set_size(box, 310, logHeight);
  lv_obj_set_style_pad_all(box, 4, 0);
  lv_obj_set_style_radius(box, 0, 0);
  lv_obj_set_style_bg_color(box, lv_color_black(), 0);
  lv_obj_set_style_border_width(box, 1, 0);
  lv_obj_set_style_border_color(box, lv_color_hex(0x606060), 0);
  room_log = lv_label_create(box);
  lv_obj_set_width(room_log, 292);
  lv_label_set_long_mode(room_log, LV_LABEL_LONG_WRAP);
  lv_obj_set_style_text_color(room_log, lv_color_white(), 0);
  lv_label_set_text(room_log, "");

  room_input = lv_textarea_create(lv_scr_act());
  lv_obj_set_pos(room_input, 5, 158);
  lv_obj_set_size(room_input, 175, 36);
  lv_textarea_set_one_line(room_input, true);
  lv_textarea_set_placeholder_text(room_input, placeholder);
  lv_obj_add_event_cb(room_input, roomInputSend, LV_EVENT_READY, NULL);
  lv_group_t *group = lv_group_get_default();
  if (group) {
    lv_group_add_obj(group, room_input);
    lv_group_focus_obj(room_input);
  }

  // The watch's clock row, carried into the room: Rec and Com are held to record
  // (LV_EVENT_ALL, so the release ends the capture) and Play is a tap. Rec is a
  // memo for Notes; Com is push-to-talk, shipped as a command.
  lv_obj_t *rec = lv_btn_create(lv_scr_act());
  lv_obj_set_pos(rec, 184, 158);
  lv_obj_set_size(rec, 40, 36);
  lv_obj_add_event_cb(rec, audio_button, LV_EVENT_ALL, NULL);
  lv_obj_set_style_bg_color(rec, lv_color_hex(0x5ec1ff), LV_PART_MAIN);
  lv_obj_t *rec_label = lv_label_create(rec);
  lv_label_set_text(rec_label, "Rec");
  lv_obj_center(rec_label);
  recbtn1 = rec;

  lv_obj_t *com = lv_btn_create(lv_scr_act());
  lv_obj_set_pos(com, 228, 158);
  lv_obj_set_size(com, 40, 36);
  lv_obj_add_event_cb(com, audio_button, LV_EVENT_ALL, NULL);
  lv_obj_set_style_bg_color(com, lv_color_hex(0xff8000), LV_PART_MAIN);
  lv_obj_t *com_label = lv_label_create(com);
  lv_label_set_text(com_label, "Com");
  lv_obj_center(com_label);
  combtn = com;

  lv_obj_t *play = lv_btn_create(lv_scr_act());
  lv_obj_set_pos(play, 272, 158);
  lv_obj_set_size(play, 43, 36);
  lv_obj_add_event_cb(play, recordingPlay, LV_EVENT_CLICKED, NULL);
  lv_obj_set_style_bg_color(play, lv_color_hex(0x5df796), LV_PART_MAIN);
  lv_obj_t *play_label = lv_label_create(play);
  lv_label_set_text(play_label, "Play");
  lv_obj_center(play_label);

  if (group) {
    lv_group_add_obj(group, rec);
    lv_group_add_obj(group, com);
    lv_group_add_obj(group, play);
    lv_group_focus_obj(room_input);
  }
  buttonMillis = millis();
}

long rightNow() {
  long timestamp = rtc.getLocalEpoch() - rtc.offset;

  return timestamp;
}

// A Guide or Pen turn came back on core 0. The reply belongs on the log in the
// pen room that asked for it; drawing is the UI core's job, so it happens here.
static void deck_turn_payload_apply(const String &tag, const String &body) {
  if (jw_room != "pen") {
    deckLog("[pen] %s reply arrived after the room closed", tag.c_str());
    return;
  }
  bool guide = (tag == "Guide");
  if (body == "failure" || body.length() <= 2) {
    if (guide) { chat_text_writer("Guide", "I could not reach the Guide.", rightNow()); }
    else { chat_text_writer("Pen", "Pen did not answer.", rightNow()); }
    return;
  }
  JSONVar info = JSON.parse(body);
  String reply = (JSON.typeof(info["message"]) == "string")
                   ? String((const char *)info["message"]) : String("");
  if (guide) {
    chat_text_writer("Guide", reply.length() ? reply : String("I could not reach the Guide."), rightNow());
  }
  else {
    chat_text_writer("Pen", reply.length() ? reply : String("Pen did not answer."), rightNow());
  }
}

void https_download(fs::FS &fs, String url, String filename) {
  // The same link guard as https_request: a download reaches a LAN homebase, so
  // there is nothing to try without a link (the TLS connect is what reboots).
  if (WiFi.status() != WL_CONNECTED || (int32_t)(millis() - homebase_down_until) < 0) {
    Serial.println("[https] no link; download skipped");
    return;
  }
  url = url_maker(url);
  Serial.println("In the https download");
  Serial.println("writing to " + filename);
  deleteFile(fs, filename.c_str());

  Serial.println(url);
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
      Serial.println("Done downloading");
    }
  }
}

String url_maker(String url) {
  long timestamp = rtc.getLocalEpoch() - rtc.offset;
  String chip_id = chip_id_maker();
  // Both are base64 (and may carry '+', '/' or '='), so they must be escaped
  // or the request decoder turns '+' into a space and the token stops matching.
  url = url + "&edt=teletype&chip_id=" + chip_id + "&authorization=" + urlEncode(authorization) + "&timestamp=" + timestamp;
  return url;
}


String https_request(String url) {
  // A TLS connect needs a live link: with the deck off WiFi - or the link still
  // flapping from a join the now_me push just triggered - the connect itself is
  // what asserts inside lwip's thread/mbox setup and reboots the deck. Every
  // request here is to a LAN homebase, so with no link there is nothing to reach:
  // return before the TLS stack.
  if (homebaseIP.length() == 0 || authorization.length() == 0) {
    return "failure";
  }
  if (WiFi.status() != WL_CONNECTED) {
    return "failure";
  }
  if ((int32_t)(millis() - homebase_down_until) < 0) {
    return "failure";
  }
  // A Guide or Pen turn waits on a language model, which can take tens of
  // seconds; the default HTTPClient deadline would cut the answer off. Every
  // other request keeps the short default.
  bool brain_turn = url.indexOf("/teletype/guide") >= 0 || url.indexOf("/teletype/pen") >= 0;
  url = url_maker(url);
  // The authorization token rides the URL; never print it to the console. The
  // request line is still useful for a stuck room, so show everything but it.
  String shown = url;
  int auth_at = shown.indexOf("&authorization=");
  if (auth_at >= 0) { shown = shown.substring(0, auth_at) + "&authorization=***"; }
  Serial.println("In the https request");
  Serial.println(shown);
  // A stack client, not `new`: one leaked WiFiClientSecure per request (and
  // its TLS buffers) ground the heap down until a handshake could no longer
  // allocate -- every fetch then failed as "connection refused" with ~30 KB
  // still free, and the room's buttons never arrived (2026-10-09). The watch
  // was fixed the same way earlier.
  WiFiClientSecure connexion;
  connexion.setCACert(HOUSE_CA_PEM);
  HTTPClient https;
  if (!https.begin(connexion, url)) {
    return "failure";
  }
  if (brain_turn) {
    https.setTimeout(30000);
    https.setConnectTimeout(12000);
  }
  int httpCode = https.GET();
  String answer = "failure";
  if (httpCode == HTTP_CODE_OK) {
    answer = https.getString();
    homebase_down_until = 0;
  }
  else {
    Serial.printf("HTTPS FAILED error: %s\n", https.errorToString(httpCode).c_str());
    writeFile(FFat, "/bootreport.txt", "failure");
    homebase_down_until = millis() + 20000;
  }
  https.end();
  return answer;
}


// ---- House machines -------------------------------------------------------
// The deck talks to one House machine at a time. When that machine leaves the
// LAN, this finds another computer/mobile/server that answers with the deck's
// own Now Me pair, and moves the HTTP and wss addresses together. The stored
// (preferred) machine always reclaims the deck when it comes back.
static void house_add(const String &host, int arm, int coms, int bestow) {
  if (host.length() == 0 || host == "0.0.0.0" || arm <= 0) { return; }
  for (int i = 0; i < house_node_count; i++) {
    if (house_nodes[i].host == host && house_nodes[i].arm == arm) {
      if (coms > 0) { house_nodes[i].coms = coms; }
      if (bestow > 0) { house_nodes[i].bestow = bestow; }
      return;
    }
  }
  if (house_node_count >= HOUSE_MAX) { return; }
  house_nodes[house_node_count].host = host;
  house_nodes[house_node_count].arm = arm;
  house_nodes[house_node_count].coms = coms;
  house_nodes[house_node_count].bestow = bestow;
  house_node_count++;
}

static void house_learn_json(const String &js) {
  // Now Me's `houses` value: [{"ip":"192.168.2.3","arm":45547,...}, ...]
  if (js.length() < 2) { return; }
  JSONVar list = JSON.parse(js);
  if (JSON.typeof(list) != "array") { return; }
  for (int i = 0; i < (int)list.length(); i++) {
    JSONVar h = list[i];
    if (JSON.typeof(h) != "object") { continue; }
    String ip = (const char *)h["ip"];
    int arm = (int)h["arm"];
    int coms = JSON.typeof(h["coms"]) != "undefined" ? (int)h["coms"] : 0;
    int bestow = JSON.typeof(h["bestow"]) != "undefined" ? (int)h["bestow"] : 0;
    if (arm <= 0 && ip.length()) { arm = 45547; }
    house_add(ip, arm, coms, bestow);
  }
}

static void house_remember_preferred() {
  if (homebaseIP.length() == 0) { return; }
  String host = homebaseIP;
  int arm = 0;
  int split = host.lastIndexOf(':');
  if (split > 0) {
    arm = host.substring(split + 1).toInt();
    host = host.substring(0, split);
  }
  int coms = 0;
  int bestow = 0;
  String ws = twshomebaseIP;
  int wsp = ws.lastIndexOf(':');
  if (wsp > 0) { coms = ws.substring(wsp + 1).toInt(); }
  String bs = thomebaseIP;
  int bsp = bs.lastIndexOf(':');
  if (bsp > 0) { bestow = bs.substring(bsp + 1).toInt(); }
  if (arm > 0) { house_add(host, arm, coms, bestow); }
}

static bool house_probe(const String &host, int arm) {
  // A TLS handshake plus HTTPClient needs tens of KB. Under pressure the deck's
  // own display/voice path needs that heap more than an optional fallback, and
  // an allocation failure aborts the whole chip (lock_init_generic). Wait for
  // room rather than risk the device.
  if (ESP.getFreeHeap() < 60000) { return false; }
  if (WiFi.status() != WL_CONNECTED || authorization.length() == 0) { return false; }
  if (host.length() == 0 || arm <= 0) { return false; }
  String url = "https://" + host + ":" + String(arm) + "/watch/time?edt=teletype&chip_id="
             + urlEncode(chip_id_maker()) + "&authorization=" + urlEncode(authorization)
             + "&timestamp=" + String(rtc.getLocalEpoch() - rtc.offset);
  WiFiClientSecure conn;
  conn.setCACert(HOUSE_CA_PEM);
  HTTPClient https;
  https.setTimeout(2500);
  if (!https.begin(conn, url)) { return false; }
  int code = https.GET();
  // A denial is a template, and Mojo answers it 200 with a ~130 KB body, so the
  // status and even the content type are the same as the timestamp answer. The
  // length is what tells them apart; never read the denial into the heap.
  int size = https.getSize();
  if (code != HTTP_CODE_OK || size <= 0 || size > 4096) { https.end(); return false; }
  String body = https.getString();
  https.end();
  return body.indexOf("timestamp") >= 0;
}

static int house_active_index() {
  String host = homebaseIP;
  int arm = 0;
  int split = host.lastIndexOf(':');
  if (split > 0) {
    arm = host.substring(split + 1).toInt();
    host = host.substring(0, split);
  }
  if (arm <= 0) { return -1; }
  for (int i = 0; i < house_node_count; i++) {
    if (house_nodes[i].host == host && house_nodes[i].arm == arm) { return i; }
  }
  return -1;
}

static void house_scan_mdns() {
  if (WiFi.status() != WL_CONNECTED) { return; }
  int n = MDNS.queryService("jawnos-house", "tcp");
  for (int i = 0; i < n; i++) {
    String purpose = MDNS.txt(i, "purpose");
    if (purpose != "computer" && purpose != "mobile" && purpose != "server") { continue; }
    String host = MDNS.address(i).toString();
    if (host == "0.0.0.0" || host.length() == 0) { host = MDNS.hostname(i); }
    int arm = MDNS.txt(i, "arm").toInt();
    int coms = MDNS.txt(i, "coms").toInt();
    int bestow = MDNS.txt(i, "bestow").toInt();
    if (arm <= 0) {
      int main_port = MDNS.port(i);
      if (main_port > 0) { arm = main_port + 2; }
    }
    house_add(host, arm, coms, bestow);
  }
}

static void house_maintain() {
  if (WiFi.status() != WL_CONNECTED || authorization.length() == 0) { return; }
  // Never open a TLS client while the microphone or speaker owns the radio and
  // the heap: a fallback can wait a few seconds, a dropped capture cannot.
  if (isPlaying || say_stream_active || isRecording || audio.isRunning() || voiceAwaitingReply) { return; }
  bool down = ((int32_t)(millis() - homebase_down_until) < 0);
  uint32_t wait = down ? 15000 : 300000;
  if (house_last_scan != 0 && millis() - house_last_scan < wait) { return; }
  house_last_scan = millis();
  house_scan_mdns();
  house_remember_preferred();
  if (house_node_count == 0) { return; }
  int active = house_active_index();
  int preferred = -1;
  for (int i = 0; i < house_node_count; i++) {
    String addr = house_nodes[i].host + ":" + String(house_nodes[i].arm);
    if (homebase_preferredIP.length() && addr == homebase_preferredIP) { preferred = i; break; }
  }
  bool need_preferred = (!down && preferred >= 0 && preferred != active);
  if (!down && !need_preferred && active >= 0) { return; }
  int order[HOUSE_MAX];
  int n = 0;
  if (preferred >= 0) { order[n++] = preferred; }
  for (int i = 0; i < house_node_count; i++) {
    if (i != preferred) { order[n++] = i; }
  }
  int tries = 0;
  for (int k = 0; k < n && tries < 2; k++) {
    int i = order[k];
    if (i == active) { continue; }
    tries++;
    if (house_probe(house_nodes[i].host, house_nodes[i].arm)) {
      house_switch_req = i;
      return;
    }
  }
}

static void house_task(void *pvParameters) {
  int quiet = 0;
  for (;;) {
    house_maintain();
    bool down = ((int32_t)(millis() - homebase_down_until) < 0);
    bool on_preferred = (homebase_preferredIP.length() == 0 || homebaseIP == homebase_preferredIP);
    if (!down && on_preferred) {
      // Two quiet passes: the preferred machine is serving. Give the stack back
      // to the UI/voice heap; a fresh failure starts a new worker.
      if (++quiet >= 2) { break; }
    }
    else { quiet = 0; }
    vTaskDelay(pdMS_TO_TICKS(5000));
  }
  house_task_handle = NULL;
  vTaskDelete(NULL);
}

