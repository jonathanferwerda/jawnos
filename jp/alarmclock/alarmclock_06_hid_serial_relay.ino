// jkeyboard: USB HID keyboard + mouse and the serial condition relay.
//
// The Pico 2 W is a composite USB device: the existing CDC Serial port plus an
// HID keyboard, HID consumer and HID mouse report in one interface (the core's
// cores/rp2040/USB.cpp composes all registered HID report descriptors into one
// HID interface; arduino-pico 6.1.0 ships Keyboard and Mouse for the Pico SDK
// USB stack). HID is OFF until the board config says `hid.armed` (default off)
// or an explicit arm command arrives; disarming, host loss, link loss and the
// idle timeout all release every key and button.
//
// USB/HID belongs to core 0 (the core that runs Serial/main loop). Device WS
// and BLE handlers run on core 1 / the CYW43 async context, so they only
// enqueue plain JSON commands into a fixed-size locked queue; core 0 parses and
// executes them in jawn_loop(). Replies and host reports share a locked
// outbound queue drained by loop1() over /device/ws (BLE NUS fallback).
#include <Keyboard.h>
#include <Mouse.h>
// TinyUSB's device symbol from the core library. Declared by hand: tusb.h's
// HID enums/macros collide with the BTstack HID header this sketch already
// includes for BLE NUS (both define HID_REPORT_TYPE_* and HID_USAGE_PAGE_*).
extern "C" bool tud_mounted(void);

#define HID_TEXT_MAX 96
#define HID_CMD_SLOTS 4
#define HID_CMD_LEN 384
#define HID_OUT_SLOTS 8
#define HID_OUT_LEN 512
#define HID_HOST_CMD_SLOTS 2
#define HID_REPORT_MAX 360
#define HID_IDLE_RELEASE_MS 1500

struct hid_slot_t {
  char json[HID_OUT_LEN + 1];
  uint16_t len;
};

static spin_lock_t *hid_lock = nullptr;
static bool hid_begun = false;
static bool hid_armed = false;
static bool hid_config_pending = false;
static bool hid_want_armed = false;
static volatile bool hid_release_requested = false;
static bool hid_any_down = false;
static bool hid_host_last = false;
static uint32_t hid_last_cmd_ms = 0;
static uint32_t hid_cmd_count = 0;
static uint32_t hid_err_count = 0;
static String hid_last_error;
static bool hid_type_active = false;
static bool hid_type_wait_release = false;
static uint8_t hid_type_keys[HID_TEXT_MAX];
static uint8_t hid_type_len = 0;
static uint8_t hid_type_index = 0;
static uint32_t hid_type_release_at = 0;
static String hid_type_op;
static String hid_type_id;
static bool hid_tap_active = false;
static uint8_t hid_tap_key = 0;
static uint8_t hid_tap_mods[6];
static int hid_tap_nmods = 0;
static uint32_t hid_tap_release_at = 0;
static String hid_tap_op;
static String hid_tap_id;

static hid_slot_t hid_commands[HID_CMD_SLOTS];
static volatile uint8_t hid_cmd_head = 0, hid_cmd_tail = 0, hid_cmd_used = 0;

static hid_slot_t hid_outbox[HID_OUT_SLOTS];
static volatile uint8_t hid_out_head = 0, hid_out_tail = 0, hid_out_used = 0;

static hid_slot_t hid_host_cmds[HID_HOST_CMD_SLOTS];
static volatile uint8_t hid_host_head = 0, hid_host_tail = 0, hid_host_used = 0;

void hid_init() {
  if (!hid_lock) {
    hid_lock = spin_lock_init(spin_lock_claim_unused(true));
  }
  hid_begun = false;
  hid_armed = false;
  hid_config_pending = false;
  hid_want_armed = false;
  hid_release_requested = false;
  hid_any_down = false;
  hid_host_last = false;
  hid_last_cmd_ms = millis();
  hid_cmd_count = 0;
  hid_err_count = 0;
  hid_last_error = "";
  hid_cmd_head = hid_cmd_tail = hid_cmd_used = 0;
  hid_out_head = hid_out_tail = hid_out_used = 0;
  hid_host_head = hid_host_tail = hid_host_used = 0;
}

static String hid_json_escape(const String &s) {
  String out;
  out.reserve(s.length() + 8);
  for (size_t i = 0; i < s.length(); i++) {
    char c = s[i];
    if (c == '"' || c == '\\') {
      out += '\\';
      out += c;
    }
    else if (c == '\n') {
      out += "\\n";
    }
    else if (c == '\r') {
      out += "\\r";
    }
    else if ((unsigned char)c < 0x20) {
      out += ' ';
    }
    else {
      out += c;
    }
  }
  return out;
}

static String hid_clip(const String &s, size_t max) {
  return s.length() > max ? s.substring(0, max) : s;
}

static int hid_clamp(int v, int lo, int hi) {
  if (v < lo) { return lo; }
  if (v > hi) { return hi; }
  return v;
}

static bool hid_truthy(JSONVar v) {
  String t = JSON.typeof(v);
  if (t == "number") { return jint(v) != 0; }
  if (t == "string") {
    String s = jstr(v);
    s.toLowerCase();
    return (s == "1" || s == "true" || s == "on" || s == "yes");
  }
  if (t == "boolean") {
    String s = JSON.stringify(v);
    return (s == "true" || s == "1");
  }
  return false;
}

bool hid_is_armed() { return hid_armed; }
bool hid_is_begun() { return hid_begun; }

int hid_host_connected() {
  if (!hid_begun) { return 0; }
  return tud_mounted() ? 1 : 0;
}

void hid_request_release() {
  hid_release_requested = true;
}

static void hid_release_all() {
  hid_type_active = false;
  hid_type_wait_release = false;
  hid_tap_active = false;
  if (hid_begun) {
    Keyboard.releaseAll();
    Mouse.release(MOUSE_ALL);
  }
  hid_any_down = false;
  hid_last_cmd_ms = millis();
}

// Arm/disarm is core-0 only (USB is owned by core 0). `persist` writes the arm
// flag into the board config so a reboot keeps the chosen state; the default
// from config_ensure() is off.
void hid_set_armed(bool on, bool persist) {
  if (on) {
    if (!hid_begun) {
      Keyboard.begin(KeyboardLayout_en_US);
      Mouse.begin();
      hid_begun = true;
      hid_host_last = false;
    }
    hid_armed = true;
    hid_last_cmd_ms = millis();
  }
  else {
    hid_release_all();
    hid_armed = false;
    if (hid_begun) {
      Keyboard.end();
      Mouse.end();
      hid_begun = false;
    }
    hid_host_last = false;
  }
  if (persist) {
    if (cfg_missing(config["hid"]) || JSON.typeof(config["hid"]) != "object") {
      config["hid"] = JSON.parse("{}");
    }
    config["hid"]["armed"] = on ? "1" : "0";
    config_writer();
  }
}

// Called from config_init() (which may run in the BLE async context): only
// record the wanted state; core 0 applies it in hid_core_poll().
void hid_apply_config() {
  JSONVar h = config["hid"];
  bool want = false;
  if (JSON.typeof(h) == "object") {
    want = hid_truthy(h["armed"]);
  }
  hid_want_armed = want;
  hid_config_pending = true;
}

bool hid_command_submit(const String &json) {
  if (!hid_lock || json.length() == 0 || json.length() > HID_CMD_LEN) { return false; }
  uint32_t save = spin_lock_blocking(hid_lock);
  if (hid_cmd_used >= HID_CMD_SLOTS) {
    spin_unlock(hid_lock, save);
    return false;
  }
  hid_slot_t &s = hid_commands[hid_cmd_head];
  memcpy(s.json, json.c_str(), json.length());
  s.len = (uint16_t)json.length();
  s.json[s.len] = 0;
  hid_cmd_head = (uint8_t)((hid_cmd_head + 1) % HID_CMD_SLOTS);
  hid_cmd_used++;
  spin_unlock(hid_lock, save);
  return true;
}

bool hid_host_cmd_submit(const String &json) {
  if (!hid_lock || json.length() == 0 || json.length() > 400) { return false; }
  String clean;
  clean.reserve(json.length());
  for (size_t i = 0; i < json.length(); i++) {
    char c = json[i];
    clean += (c == '\n' || c == '\r') ? ' ' : c;
  }
  uint32_t save = spin_lock_blocking(hid_lock);
  if (hid_host_used >= HID_HOST_CMD_SLOTS) {
    spin_unlock(hid_lock, save);
    return false;
  }
  hid_slot_t &s = hid_host_cmds[hid_host_head];
  memcpy(s.json, clean.c_str(), clean.length());
  s.len = (uint16_t)clean.length();
  s.json[s.len] = 0;
  hid_host_head = (uint8_t)((hid_host_head + 1) % HID_HOST_CMD_SLOTS);
  hid_host_used++;
  spin_unlock(hid_lock, save);
  return true;
}

static bool hid_outbox_push(const String &frame) {
  if (!hid_lock || frame.length() == 0 || frame.length() > HID_OUT_LEN) { return false; }
  uint32_t save = spin_lock_blocking(hid_lock);
  if (hid_out_used >= HID_OUT_SLOTS) {
    spin_unlock(hid_lock, save);
    return false;
  }
  hid_slot_t &s = hid_outbox[hid_out_head];
  memcpy(s.json, frame.c_str(), frame.length());
  s.len = (uint16_t)frame.length();
  s.json[s.len] = 0;
  hid_out_head = (uint8_t)((hid_out_head + 1) % HID_OUT_SLOTS);
  hid_out_used++;
  spin_unlock(hid_lock, save);
  return true;
}

// A line written by the host on the CDC port: JAWNREPORT <json>. Validate it is
// an object and bounded before wrapping it as a host_report frame.
bool hid_host_report_submit(const String &json) {
  if (!hid_lock || json.length() == 0 || json.length() > HID_REPORT_MAX) { return false; }
  JSONVar r = JSON.parse(json);
  if (JSON.typeof(r) != "object") { return false; }
  String frame = "{\"t\":\"host_report\",\"chip_id\":\"" + String(rp2040.getChipID()) + "\",\"report\":" + json + "}";
  if (frame.length() > HID_OUT_LEN) { return false; }
  return hid_outbox_push(frame);
}

static String hid_status_json_fields() {
  return String("\"armed\":") + (hid_armed ? 1 : 0)
    + ",\"begun\":" + (hid_begun ? 1 : 0)
    + ",\"host\":" + String(hid_host_connected());
}

static void hid_send_ack(const String &op, const String &id) {
  String frame = "{\"t\":\"ack\",\"op\":\"" + hid_json_escape(hid_clip(op, 24)) + "\"";
  if (id.length()) { frame += ",\"id\":\"" + hid_json_escape(hid_clip(id, 48)) + "\""; }
  frame += ",\"state\":\"ok\"," + hid_status_json_fields() + "}";
  hid_outbox_push(frame);
}

static void hid_send_error(const String &op, const String &id, const String &err) {
  hid_err_count++;
  hid_last_error = hid_clip(err, 40);
  String frame = "{\"t\":\"err\",\"op\":\"" + hid_json_escape(hid_clip(op, 24)) + "\"";
  if (id.length()) { frame += ",\"id\":\"" + hid_json_escape(hid_clip(id, 48)) + "\""; }
  frame += ",\"error\":\"" + hid_json_escape(hid_clip(err, 40)) + "\"," + hid_status_json_fields() + "}";
  hid_outbox_push(frame);
}

static bool hid_modifier_code(const String &name, uint8_t &code) {
  String n = name;
  n.toLowerCase();
  n.trim();
  if (n == "ctrl" || n == "control" || n == "lctrl") { code = KEY_LEFT_CTRL; return true; }
  if (n == "rctrl") { code = KEY_RIGHT_CTRL; return true; }
  if (n == "shift" || n == "lshift") { code = KEY_LEFT_SHIFT; return true; }
  if (n == "rshift") { code = KEY_RIGHT_SHIFT; return true; }
  if (n == "alt" || n == "lalt") { code = KEY_LEFT_ALT; return true; }
  if (n == "ralt" || n == "altgr") { code = KEY_RIGHT_ALT; return true; }
  if (n == "gui" || n == "win" || n == "cmd" || n == "meta" || n == "super" || n == "lgui") { code = KEY_LEFT_GUI; return true; }
  if (n == "rgui") { code = KEY_RIGHT_GUI; return true; }
  return false;
}

static bool hid_key_code(const String &raw, uint8_t &code) {
  if (raw.length() == 1) {
    unsigned char c = (unsigned char)raw[0];
    if (c >= 0x20 && c < 0x7f) {
      code = (uint8_t)c;
      return true;
    }
  }
  String n = raw;
  n.toLowerCase();
  n.trim();
  if (n == "enter" || n == "return") { code = KEY_RETURN; return true; }
  if (n == "esc" || n == "escape") { code = KEY_ESC; return true; }
  if (n == "backspace" || n == "bksp") { code = KEY_BACKSPACE; return true; }
  if (n == "tab") { code = KEY_TAB; return true; }
  if (n == "space") { code = ' '; return true; }
  if (n == "delete" || n == "del") { code = KEY_DELETE; return true; }
  if (n == "insert" || n == "ins") { code = KEY_INSERT; return true; }
  if (n == "home") { code = KEY_HOME; return true; }
  if (n == "end") { code = KEY_END; return true; }
  if (n == "pageup" || n == "pgup") { code = KEY_PAGE_UP; return true; }
  if (n == "pagedown" || n == "pgdn" || n == "pgdown") { code = KEY_PAGE_DOWN; return true; }
  if (n == "up" || n == "arrowup") { code = KEY_UP_ARROW; return true; }
  if (n == "down" || n == "arrowdown") { code = KEY_DOWN_ARROW; return true; }
  if (n == "left" || n == "arrowleft") { code = KEY_LEFT_ARROW; return true; }
  if (n == "right" || n == "arrowright") { code = KEY_RIGHT_ARROW; return true; }
  if (n == "capslock") { code = KEY_CAPS_LOCK; return true; }
  if (n == "printscreen" || n == "prtscr") { code = KEY_PRINT_SCREEN; return true; }
  if (n == "scrolllock") { code = KEY_SCROLL_LOCK; return true; }
  if (n == "pause") { code = KEY_PAUSE; return true; }
  if (n == "menu") { code = KEY_MENU; return true; }
  if (n == "f1") { code = KEY_F1; return true; }
  if (n == "f2") { code = KEY_F2; return true; }
  if (n == "f3") { code = KEY_F3; return true; }
  if (n == "f4") { code = KEY_F4; return true; }
  if (n == "f5") { code = KEY_F5; return true; }
  if (n == "f6") { code = KEY_F6; return true; }
  if (n == "f7") { code = KEY_F7; return true; }
  if (n == "f8") { code = KEY_F8; return true; }
  if (n == "f9") { code = KEY_F9; return true; }
  if (n == "f10") { code = KEY_F10; return true; }
  if (n == "f11") { code = KEY_F11; return true; }
  if (n == "f12") { code = KEY_F12; return true; }
  uint8_t mod = 0;
  if (hid_modifier_code(n, mod)) { code = mod; return true; }
  return false;
}

static int hid_collect_mods(JSONVar cmd, uint8_t *mods, int cap) {
  int n = 0;
  JSONVar m = cmd["mods"];
  String t = JSON.typeof(m);
  if (t == "array") {
    for (int i = 0; i < (int)m.length() && n < cap; i++) {
      uint8_t code = 0;
      if (hid_modifier_code(jstr(m[i]), code)) { mods[n++] = code; }
    }
  }
  else if (t == "string") {
    String s = jstr(m);
    int start = 0;
    for (int i = 0; i <= (int)s.length(); i++) {
      char c = i < (int)s.length() ? s[i] : ',';
      if (c == ',' || c == ' ' || c == '+') {
        String name = s.substring(start, i);
        uint8_t code = 0;
        if (name.length() && hid_modifier_code(name, code) && n < cap) { mods[n++] = code; }
        start = i + 1;
      }
    }
  }
  return n;
}

// Non-blocking typing/key tap state machine, pumped from hid_core_poll():
// press one key, release it a few milliseconds later, ack when the sequence
// finishes. Never holds core 0 inside a command.
static void hid_input_pump() {
  uint32_t now = millis();
  if (hid_type_active) {
    if (hid_type_wait_release) {
      if ((int32_t)(now - hid_type_release_at) >= 0) {
        Keyboard.release(hid_type_keys[hid_type_index]);
        hid_type_wait_release = false;
        hid_type_index++;
        hid_type_release_at = now + 4;
        if (hid_type_index >= hid_type_len) {
          hid_type_active = false;
          hid_any_down = false;
          hid_last_cmd_ms = now;
          hid_send_ack(hid_type_op, hid_type_id);
        }
      }
    }
    else if ((int32_t)(now - hid_type_release_at) >= 0) {
      uint8_t key = hid_type_keys[hid_type_index];
      Keyboard.press(key);
      hid_any_down = true;
      hid_type_wait_release = true;
      hid_type_release_at = now + 8;
      hid_last_cmd_ms = now;
    }
    return;
  }
  if (hid_tap_active) {
    if ((int32_t)(now - hid_tap_release_at) >= 0) {
      Keyboard.release(hid_tap_key);
      for (int i = hid_tap_nmods - 1; i >= 0; i--) { Keyboard.release(hid_tap_mods[i]); }
      hid_tap_active = false;
      hid_any_down = false;
      hid_last_cmd_ms = now;
      hid_send_ack(hid_tap_op, hid_tap_id);
    }
  }
}

// 1 = acked immediately (down/up), 2 = non-blocking tap pending, 0 = error.
static int hid_do_key(JSONVar cmd, const String &op, const String &id, String &err) {
  String name = jstr(cmd["key"]);
  if (name == "") { name = jstr(cmd["name"]); }
  uint8_t code = 0;
  if (!hid_key_code(name, code)) { err = "bad_key"; return 0; }
  uint8_t mods[6];
  int nm = hid_collect_mods(cmd, mods, 6);
  String dt = JSON.typeof(cmd["down"]);
  bool have_down = (dt != "undefined" && dt != "null");
  if (have_down) {
    bool down = hid_truthy(cmd["down"]);
    if (down) {
      for (int i = 0; i < nm; i++) { Keyboard.press(mods[i]); }
      Keyboard.press(code);
      hid_any_down = true;
    }
    else {
      Keyboard.release(code);
      for (int i = nm - 1; i >= 0; i--) { Keyboard.release(mods[i]); }
      hid_any_down = false;
    }
    hid_last_cmd_ms = millis();
    return 1;
  }
  if (hid_type_active || hid_tap_active) { err = "busy"; return 0; }
  for (int i = 0; i < nm; i++) { Keyboard.press(mods[i]); }
  Keyboard.press(code);
  hid_any_down = true;
  hid_tap_active = true;
  hid_tap_key = code;
  hid_tap_nmods = nm;
  for (int i = 0; i < nm; i++) { hid_tap_mods[i] = mods[i]; }
  hid_tap_release_at = millis() + 12;
  hid_tap_op = op;
  hid_tap_id = hid_clip(id, 48);
  hid_last_cmd_ms = millis();
  return 2;
}

static void hid_execute_obj(JSONVar cmd) {
  String id = jstr(cmd["id"]);
  String op = jstr(cmd["op"]);
  op.toLowerCase();
  op.trim();
  if (op == "" && JSON.typeof(cmd["arm"]) != "undefined" && JSON.typeof(cmd["arm"]) != "null") {
    op = hid_truthy(cmd["arm"]) ? "arm" : "disarm";
  }
  hid_cmd_count++;
  if (op == "arm") {
    hid_set_armed(true, true);
    hid_send_ack(op, id);
    return;
  }
  if (op == "disarm" || op == "off") {
    hid_set_armed(false, true);
    hid_send_ack(op, id);
    return;
  }
  if (op == "release" || op == "release_all") {
    hid_release_all();
    hid_send_ack(op, id);
    return;
  }
  if (op == "state") {
    hid_send_ack(op, id);
    return;
  }
  if (!hid_armed || !hid_begun) {
    hid_send_error(op, id, "not_armed");
    return;
  }
  if (op == "type" || op == "text") {
    if (hid_type_active || hid_tap_active) {
      hid_send_error(op, id, "busy");
      return;
    }
    String text = jstr(cmd["text"]);
    if (text.length() == 0) {
      hid_send_error(op, id, "empty");
      return;
    }
    if (text.length() > HID_TEXT_MAX) { text = text.substring(0, HID_TEXT_MAX); }
    uint8_t n = 0;
    for (size_t i = 0; i < text.length() && n < HID_TEXT_MAX; i++) {
      unsigned char c = (unsigned char)text[i];
      if (c == '\r') { continue; }
      uint8_t key = c;
      if (c == '\n') { key = KEY_RETURN; }
      else if (c == '\t') { key = KEY_TAB; }
      else if (c < 0x20 || c >= 0x7f) { continue; }
      hid_type_keys[n++] = key;
    }
    if (n == 0) {
      hid_send_error(op, id, "empty");
      return;
    }
    hid_type_len = n;
    hid_type_index = 0;
    hid_type_active = true;
    hid_type_wait_release = false;
    hid_type_release_at = millis();
    hid_type_op = op;
    hid_type_id = hid_clip(id, 48);
    hid_last_cmd_ms = millis();
    return;
  }
  if (op == "key" || op == "combo") {
    String err;
    int r = hid_do_key(cmd, op, id, err);
    if (r == 0) {
      hid_send_error(op, id, err);
      return;
    }
    if (r == 1) { hid_send_ack(op, id); }
    return;
  }
  if (op == "move" || op == "wheel") {
    int dx = (int)jint(cmd["dx"]);
    int dy = (int)jint(cmd["dy"]);
    int wheel = (int)jint(cmd["wheel"]);
    if (op == "wheel") {
      // A scroll is vertical wheel only; never yank the pointer by dy too.
      if (wheel == 0) { wheel = dy; }
      dx = 0;
      dy = 0;
    }
    dx = hid_clamp(dx, -127, 127);
    dy = hid_clamp(dy, -127, 127);
    wheel = hid_clamp(wheel, -127, 127);
    Mouse.move(dx, dy, (signed char)wheel);
    hid_last_cmd_ms = millis();
    hid_send_ack(op, id);
    return;
  }
  if (op == "click") {
    String b = jstr(cmd["button"]);
    b.toLowerCase();
    uint8_t mask = MOUSE_LEFT;
    if (b == "right") { mask = MOUSE_RIGHT; }
    else if (b == "middle" || b == "centre" || b == "center") { mask = MOUSE_MIDDLE; }
    Mouse.click(mask);
    hid_last_cmd_ms = millis();
    hid_send_ack(op, id);
    return;
  }
  hid_send_error(op, id, "bad_op");
}

// Core 0: drain commands and host_cmd lines queued by the other cores.
void hid_command_poll() {
  if (!hid_lock) { return; }
  for (;;) {
    char hbuf[HID_OUT_LEN + 1];
    uint16_t hlen = 0;
    bool have = false;
    uint32_t save = spin_lock_blocking(hid_lock);
    if (hid_host_used > 0) {
      hid_slot_t &s = hid_host_cmds[hid_host_tail];
      hlen = s.len;
      memcpy(hbuf, s.json, hlen);
      hbuf[hlen] = 0;
      hid_host_tail = (uint8_t)((hid_host_tail + 1) % HID_HOST_CMD_SLOTS);
      hid_host_used--;
      have = true;
    }
    spin_unlock(hid_lock, save);
    if (!have) { break; }
    Serial.print("JAWNCMD ");
    Serial.println(hbuf);
  }
  if (hid_type_active || hid_tap_active) { return; }
  for (;;) {
    char buf[HID_CMD_LEN + 1];
    uint16_t len = 0;
    bool have = false;
    uint32_t save = spin_lock_blocking(hid_lock);
    if (hid_cmd_used > 0) {
      hid_slot_t &s = hid_commands[hid_cmd_tail];
      len = s.len;
      memcpy(buf, s.json, len);
      buf[len] = 0;
      hid_cmd_tail = (uint8_t)((hid_cmd_tail + 1) % HID_CMD_SLOTS);
      hid_cmd_used--;
      have = true;
    }
    spin_unlock(hid_lock, save);
    if (!have) { break; }
    JSONVar cmd = JSON.parse(String(buf));
    if (JSON.typeof(cmd) != "object") {
      hid_err_count++;
      hid_last_error = "bad_json";
      continue;
    }
    hid_execute_obj(cmd);
    if (hid_type_active || hid_tap_active) { break; }
  }
}

// Core 0: apply the wanted arm state, host-loss and idle safety releases.
void hid_core_poll() {
  if (!hid_lock) { return; }
  if (hid_config_pending) {
    hid_config_pending = false;
    if (hid_want_armed != hid_armed || (hid_want_armed && !hid_begun)) {
      hid_set_armed(hid_want_armed, false);
    }
  }
  if (hid_release_requested) {
    hid_release_requested = false;
    hid_release_all();
  }
  hid_input_pump();
  bool mounted = (hid_begun && tud_mounted());
  if (hid_begun && hid_host_last && !mounted) {
    hid_release_all();
  }
  hid_host_last = mounted;
  if (hid_any_down && (uint32_t)(millis() - hid_last_cmd_ms) > HID_IDLE_RELEASE_MS) {
    hid_release_all();
  }
}

// Core 1: drain replies and host reports over /device/ws, else BLE NUS.
void hid_relay_poll() {
  if (!hid_lock) { return; }
  for (;;) {
    String frame;
    bool have = false;
    uint32_t save = spin_lock_blocking(hid_lock);
    if (hid_out_used > 0) {
      hid_slot_t &s = hid_outbox[hid_out_tail];
      frame = String(s.json);
      hid_out_tail = (uint8_t)((hid_out_tail + 1) % HID_OUT_SLOTS);
      hid_out_used--;
      have = true;
    }
    spin_unlock(hid_lock, save);
    if (!have) { break; }
    bool sent = dev_ws_send_out(frame);
    if (!sent) { ble_send_json(frame); }
  }
}

String hid_status_report() {
  String out = String("armed=") + (hid_armed ? 1 : 0)
    + " begun=" + (hid_begun ? 1 : 0)
    + " host=" + String(hid_host_connected())
    + " down=" + (hid_any_down ? 1 : 0)
    + " cmds=" + String((unsigned long)hid_cmd_count)
    + " errs=" + String((unsigned long)hid_err_count);
  if (hid_last_error.length()) { out += " last=" + hid_last_error; }
  return out;
}
