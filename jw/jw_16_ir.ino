// ---- IR blaster -------------------------------------------------------------
//
// The T-Watch S3's infrared LED is GPIO 2 (LilyGoLib's hardware note lists
// "Infrared transmitter | 2"). LilyGoLib defines IR_SEND in the 2020 V3 board
// header as 13, which is not this board, so the watch names its own pin in
// jw_01_globals.ino (both this sender and jw_03_setup.ino's /relay route use it).
//
// The house drives the emitter over the BLE JSON channel (jw_05_loop2.ino): a
// top-level "ir" type carries either a protocol frame or a learned raw code.
//
//   {"type":"ir","protocol":"NEC","address":0,"command":0,"bits":32,"repeats":1}
//   {"type":"ir","raw":"9000,4500,560,560,1690,560,...","khz":38}
//
// NEC builds the standard frame: a 9 ms mark, a 4.5 ms space, `bits` bits LSB
// first (560 us mark + 560 us space for a 0, 1690 us space for a 1) and a
// 560 us trailing mark. An 8-bit address and command carry their complements;
// wider values pack as address | (command << 16). `repeats` follows the first
// frame with the NEC repeat frame (9 ms / 2.25 ms / 560 us), one per repeat.
//
// `raw` is the same comma-separated microsecond list the alarm clock learns and
// replays: mark first, then alternating marks and spaces. `khz` (default 38)
// selects the carrier; 0 turns it off.
//
// The reply travels back over the same characteristic:
//   {"type":"ir_result","ok":1,"edt":"watch","protocol":"NEC","symbols":34,"khz":38}
//   {"type":"ir_result","ok":0,"edt":"watch","error":"bad_raw"}
//
// The sender uses the ESP32's RMT peripheral at a 1 MHz resolution (one tick
// per microsecond). The hardware drives the carrier, so nothing busy-waits in
// delayMicroseconds() the way the Pico's bit-banged blaster does.

#include <driver/rmt_tx.h>
#include <esp_err.h>

#define JW_IR_RES_HZ        1000000u
#define JW_IR_MAX_LEGS      1024
#define JW_IR_MAX_LEG_US    200000UL
#define JW_IR_MAX_FRAME_US  1500000UL
#define JW_IR_MAX_SYMBOLS   1400
#define JW_IR_MAX_REPEATS   10
#define JW_IR_DUTY          0.33f
// The largest duration one 15-bit RMT half-period can hold, in 1 us ticks.
#define JW_IR_PIECE_US      32767u

static rmt_channel_handle_t jw_ir_chan = nullptr;
static rmt_encoder_handle_t jw_ir_enc = nullptr;
static bool jw_ir_alloc_failed = false;

struct jw_ir_builder {
  rmt_symbol_word_t *sym;
  int cap;        // symbols allocated
  int halves;     // half-periods written (two make one symbol)
  bool overflow;
};

// PlatformIO's .ino preprocessor hoists a prototype for every function to the
// top of the merged sketch, where this part's RMT and builder types do not exist
// yet. Declaring these here tells that pass they are already declared, so it
// leaves signatures the compiler would otherwise see out of order alone.
static void jw_ir_push(jw_ir_builder &b, int level, uint32_t us);
static bool jw_ir_build_raw(jw_ir_builder &b, const String &raw);
static void jw_ir_push_nec(jw_ir_builder &b, uint32_t code, int bits);
static void jw_ir_push_nec_repeat(jw_ir_builder &b);
static bool jw_ir_transmit(jw_ir_builder &b, uint32_t khz);

// Configure the channel and the copy encoder once. A failure is sticky: the
// hardware is not going to appear later, and retrying every message would just
// log the same fault.
static bool jw_ir_ready() {
  if (jw_ir_chan) { return true; }
  if (jw_ir_alloc_failed) { return false; }

  rmt_tx_channel_config_t cfg = {};
  cfg.gpio_num = (gpio_num_t)JW_IR_PIN;
  cfg.clk_src = RMT_CLK_SRC_DEFAULT;
  cfg.resolution_hz = JW_IR_RES_HZ;
  cfg.mem_block_symbols = 64;     // two memory blocks; ping-pong refills the rest
  cfg.trans_queue_depth = 2;
  if (rmt_new_tx_channel(&cfg, &jw_ir_chan) != ESP_OK) {
    jw_ir_chan = nullptr;
    jw_ir_alloc_failed = true;
    Serial.println("[ir] tx channel alloc failed");
    return false;
  }

  rmt_copy_encoder_config_t ecfg = {};
  if (rmt_new_copy_encoder(&ecfg, &jw_ir_enc) != ESP_OK) {
    rmt_del_channel(jw_ir_chan);
    jw_ir_chan = nullptr;
    jw_ir_alloc_failed = true;
    Serial.println("[ir] copy encoder alloc failed");
    return false;
  }

  if (rmt_enable(jw_ir_chan) != ESP_OK) {
    rmt_del_encoder(jw_ir_enc);
    rmt_del_channel(jw_ir_chan);
    jw_ir_enc = nullptr;
    jw_ir_chan = nullptr;
    jw_ir_alloc_failed = true;
    Serial.println("[ir] tx channel enable failed");
    return false;
  }
  return true;
}

// Append one leg (a mark=1 or a space=0) to the symbol stream. A leg longer
// than a 15-bit half-period is split into consecutive equal-level pieces; the
// RMT hardware emits them as one continuous level.
static void jw_ir_push(jw_ir_builder &b, int level, uint32_t us) {
  while (us > 0 && !b.overflow) {
    uint32_t piece = (us > JW_IR_PIECE_US) ? JW_IR_PIECE_US : us;
    int half = b.halves;
    int idx = half >> 1;
    if (idx >= b.cap) { b.overflow = true; return; }
    if ((half & 1) == 0) {
      b.sym[idx].level0 = level;
      b.sym[idx].duration0 = (uint16_t)piece;
      // A lone first half ends the frame; the next leg overwrites this.
      b.sym[idx].level1 = level;
      b.sym[idx].duration1 = 0;
    }
    else {
      b.sym[idx].level1 = level;
      b.sym[idx].duration1 = (uint16_t)piece;
    }
    b.halves = half + 1;
    us -= piece;
  }
}

// Parse "9000,4500,560,..." into mark/space legs. Returns false on an empty or
// absurdly long frame, which the caller reports rather than sending garbage.
static bool jw_ir_build_raw(jw_ir_builder &b, const String &raw) {
  int leg = 0;
  int start = 0;
  int len = (int)raw.length();
  uint32_t total = 0;
  for (int i = 0; i <= len; i++) {
    if (i != len && raw[i] != ',') { continue; }
    String tok = raw.substring(start, i);
    start = i + 1;
    tok.trim();
    if (tok.length() == 0) { continue; }
    uint32_t us = (uint32_t)strtoul(tok.c_str(), nullptr, 10);
    if (us > JW_IR_MAX_LEG_US) { us = JW_IR_MAX_LEG_US; }
    if (us > 0) {
      total += us;
      if (total > JW_IR_MAX_FRAME_US) { return false; }
      jw_ir_push(b, (leg & 1) ? 0 : 1, us);   // even legs are marks
      if (b.overflow) { return false; }
    }
    leg++;
    if (leg >= JW_IR_MAX_LEGS) { break; }
  }
  return leg > 0;
}

// Standard NEC for an 8-bit address and command (each with its complement).
// A wider pair is packed address | (command << 16), which is the extended NEC
// shape a 16-bit address uses.
static uint32_t jw_ir_nec_code(uint32_t address, uint32_t command) {
  if (address <= 0xFF && command <= 0xFF) {
    uint32_t a = address & 0xFF;
    uint32_t c = command & 0xFF;
    return a | ((~a & 0xFF) << 8) | (c << 16) | ((~c & 0xFF) << 24);
  }
  return (address & 0xFFFF) | ((command & 0xFFFF) << 16);
}

static void jw_ir_push_nec(jw_ir_builder &b, uint32_t code, int bits) {
  jw_ir_push(b, 1, 9000);           // leader mark
  jw_ir_push(b, 0, 4500);           // leader space
  for (int i = 0; i < bits && !b.overflow; i++) {
    jw_ir_push(b, 1, 560);
    jw_ir_push(b, 0, ((code >> i) & 1) ? 1690 : 560);
  }
  jw_ir_push(b, 1, 560);            // trailing mark
}

static void jw_ir_push_nec_repeat(jw_ir_builder &b) {
  jw_ir_push(b, 1, 9000);
  jw_ir_push(b, 0, 2250);
  jw_ir_push(b, 1, 560);
}

// Hand the built symbols to RMT and wait for them to leave the wire. The wait
// is bounded well under the loop2 watchdog; the copy encoder needs the buffer
// to stay valid until then, so nothing is freed before this returns.
static bool jw_ir_transmit(jw_ir_builder &b, uint32_t khz) {
  int symbols = (b.halves + 1) / 2;
  if (symbols <= 0 || b.overflow || !jw_ir_ready()) { return false; }

  rmt_carrier_config_t carrier = {};
  carrier.frequency_hz = khz ? khz * 1000u : 0;
  carrier.duty_cycle = JW_IR_DUTY;   // a fraction, not a percentage
  esp_err_t carrier_err = rmt_apply_carrier(jw_ir_chan, &carrier);
  Serial.printf("[ir] carrier %s %u Hz duty %.2f\n",
                esp_err_to_name(carrier_err), (unsigned)carrier.frequency_hz, carrier.duty_cycle);
  if (carrier_err != ESP_OK) {
    return false;
  }

  rmt_transmit_config_t tx = {};
  tx.loop_count = 0;                 // send once
  tx.flags.eot_level = 0;
  esp_err_t tx_err = rmt_transmit(jw_ir_chan, jw_ir_enc, b.sym,
                                  (size_t)symbols * sizeof(rmt_symbol_word_t), &tx);
  if (tx_err != ESP_OK) {
    Serial.printf("[ir] transmit %s\n", esp_err_to_name(tx_err));
    return false;
  }
  esp_err_t wait_err = rmt_tx_wait_all_done(jw_ir_chan, 3000);
  Serial.printf("[ir] transmit %s symbols=%d\n", esp_err_to_name(wait_err), symbols);
  return wait_err == ESP_OK;
}

// Build and send one raw mark/space sequence on JW_IR_PIN. Shared by the BLE
// "ir" message below and the HTTP /relay route in jw_03_setup.ino, so a learned
// code parses, bounds and transmits the same whichever road reaches the watch.
// `symbols_out` receives the RMT symbol count; on refusal `error` names
// "no_mem", "bad_raw" or "tx_failed". The frame limits live in jw_ir_build_raw.
bool jw_ir_send_raw(const String &raw, uint32_t khz, int *symbols_out, const char **error) {
  if (symbols_out) { *symbols_out = 0; }
  if (error) { *error = nullptr; }

  rmt_symbol_word_t *sym = (rmt_symbol_word_t *)malloc(JW_IR_MAX_SYMBOLS * sizeof(rmt_symbol_word_t));
  if (!sym) {
    if (error) { *error = "no_mem"; }
    return false;
  }
  jw_ir_builder b = { sym, JW_IR_MAX_SYMBOLS, 0, false };
  bool built = jw_ir_build_raw(b, raw);
  if (!built) {
    free(sym);
    if (error) { *error = "bad_raw"; }
    return false;
  }

  bool ok = jw_ir_transmit(b, khz);
  int symbols = (b.halves + 1) / 2;
  if (symbols_out) { *symbols_out = symbols; }
  free(sym);
  if (!ok) {
    if (error) { *error = "tx_failed"; }
    return false;
  }
  return true;
}

// The serial `irtest` command: one known NEC frame through the same builder and
// transmitter as a real send, so a watch on USB can show the carrier result.
bool jw_ir_test_nec(int *symbols_out, const char **error) {
  if (symbols_out) { *symbols_out = 0; }
  if (error) { *error = nullptr; }
  rmt_symbol_word_t sym[64];
  jw_ir_builder b = { sym, 64, 0, false };
  jw_ir_push_nec(b, jw_ir_nec_code(32, 14), 32);
  int symbols = (b.halves + 1) / 2;
  if (symbols_out) { *symbols_out = symbols; }
  if (!jw_ir_transmit(b, 38)) {
    if (error) { *error = "tx_failed"; }
    return false;
  }
  return true;
}

// The BLE "ir" message. Called from loop2 (core 0); it answers over the same
// characteristic with ir_result, so a phone/laptop knows whether it went out.
void jw_ir_handle(JSONVar &m) {
  JSONVar reply;
  reply["type"] = "ir_result";
  reply["edt"] = "watch";
  reply["chip_id"] = chip_id_maker();

  uint32_t khz = 38;
  if (m.hasOwnProperty("khz")) {
    khz = (uint32_t)json_int(m["khz"]);
    if (khz > 500) { khz = 500; }
  }

  bool is_raw = m.hasOwnProperty("raw");
  int symbols = 0;
  bool ok = false;
  if (is_raw) {
    const char *raw = (const char *)m["raw"];   // NULL unless m["raw"] is a string
    if (!raw) {
      reply["ok"] = 0;
      reply["error"] = "raw_not_string";
      ble_send(reply);
      Serial.println("[ir] raw refused: raw_not_string");
      return;
    }
    const char *error = nullptr;
    ok = jw_ir_send_raw(String(raw), khz, &symbols, &error);
    if (!ok) {
      reply["ok"] = 0;
      reply["error"] = error ? error : "tx_failed";
      ble_send(reply);
      Serial.printf("[ir] raw refused: %s\n", error ? error : "tx_failed");
      return;
    }
    reply["protocol"] = "RAW";
  }
  else {
    rmt_symbol_word_t *sym = (rmt_symbol_word_t *)malloc(JW_IR_MAX_SYMBOLS * sizeof(rmt_symbol_word_t));
    if (!sym) {
      reply["ok"] = 0;
      reply["error"] = "no_mem";
      ble_send(reply);
      return;
    }
    jw_ir_builder b = { sym, JW_IR_MAX_SYMBOLS, 0, false };

    const char *proto = m.hasOwnProperty("protocol") ? (const char *)m["protocol"] : nullptr;
    String protocol = proto ? String(proto) : String("NEC");
    protocol.toUpperCase();
    if (protocol != "NEC") {
      free(sym);
      reply["ok"] = 0;
      reply["error"] = "bad_protocol";
      ble_send(reply);
      Serial.printf("[ir] unsupported protocol: %s\n", protocol.c_str());
      return;
    }
    uint32_t address = m.hasOwnProperty("address") ? (uint32_t)json_int(m["address"]) : 0;
    uint32_t command = m.hasOwnProperty("command") ? (uint32_t)json_int(m["command"]) : 0;
    int bits = m.hasOwnProperty("bits") ? json_int(m["bits"]) : 32;
    if (bits < 1) { bits = 1; }
    if (bits > 32) { bits = 32; }
    int repeats = m.hasOwnProperty("repeats") ? json_int(m["repeats"]) : 1;
    if (repeats < 1) { repeats = 1; }
    if (repeats > JW_IR_MAX_REPEATS) { repeats = JW_IR_MAX_REPEATS; }

    uint32_t code = jw_ir_nec_code(address, command);
    if (bits < 32) { code &= (1UL << bits) - 1; }
    jw_ir_push_nec(b, code, bits);
    for (int r = 1; r < repeats && !b.overflow; r++) {
      jw_ir_push(b, 0, 40000);        // the gap before a repeat frame
      jw_ir_push_nec_repeat(b);
    }
    if (b.overflow) {
      free(sym);
      reply["ok"] = 0;
      reply["error"] = "too_long";
      ble_send(reply);
      Serial.println("[ir] NEC frame refused (too long)");
      return;
    }
    ok = jw_ir_transmit(b, khz);
    symbols = (b.halves + 1) / 2;
    free(sym);
    reply["protocol"] = "NEC";
    reply["bits"] = bits;
    reply["repeats"] = repeats;
  }

  reply["ok"] = ok ? 1 : 0;
  reply["symbols"] = symbols;
  reply["khz"] = (int)khz;
  if (!ok) { reply["error"] = "tx_failed"; }
  ble_send(reply);
  Serial.printf("[ir] %s %d symbols khz=%u ok=%d\n",
                is_raw ? "raw" : "NEC", symbols, (unsigned)khz, ok ? 1 : 0);
}
