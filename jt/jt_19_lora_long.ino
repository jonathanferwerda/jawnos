// ---- long chat over the raw mesh -------------------------------------------
// One raw frame holds 240 bytes of JSON, so a chat longer than that used to be
// dropped ("payload exceeds the 240-byte limit"). It now travels as numbered
// fragments; the receiver acks a bitmap of what it holds and the sender re-sends
// only the holes, giving up after a few passes instead of retransmitting for
// ever. The watch runs the same protocol (jw_18_lora_long.ino), so a long chat
// crosses the mesh in either direction.
//
//   fragment  {"F":<msg>,"n":<index>,"c":<count>,"d":"<chunk>"}
//   ack       {"A":<msg>,"b":<bitmap>,"c":<count>}
//
// Neither frame carries `i`, `m` or `msg`, so the existing chat/ssid/telephone
// handling cannot mistake one for a message, and a short chat still goes out as
// the one `{"u","m","i","t"}` frame it always did. The message is the original
// chat JSON split byte-for-byte: reassembly restores that exact string, so the
// completed message takes the ordinary packet path and the manager files ONE
// row, with the sender's own id and time, not one row per fragment.

#define LORA_LONG_MAX_FRAGS      16     // bounded store for reassembly and retry
#define LORA_LONG_ATTEMPTS       4      // send passes, counting the first
#define LORA_LONG_PASS_GAP_MS    120    // politeness gap between fragments
#define LORA_LONG_ACK_WAIT_MS    8000   // a sender waits this long for a bitmap
#define LORA_LONG_PARTIAL_MS     3000   // a receiver waits for stragglers, then acks
#define LORA_LONG_EXPIRE_MS      20000  // an incomplete inbound message is abandoned
// Escaped JSON bytes reserved for the chunk in one frame. The header is at most
// 38 bytes (`{"F":4294967295,"n":15,"c":16,"d":""}`), so 196 + 38 stays under
// the 240 the queue accepts even when every byte needs an escape.
#define LORA_LONG_CHUNK_ESCAPED  196

struct LoraLongRx {
  bool     active;
  bool     complete;     // all fragments held; waiting for the ack to go out
  uint32_t mid;
  uint8_t  count;
  uint32_t mask;
  uint32_t lastAt;
  bool     ackDue;
  uint32_t ackAt;
  String   parts[LORA_LONG_MAX_FRAGS];
};
static LoraLongRx loraLongRx;

struct LoraLongTx {
  bool     active;
  uint32_t mid;
  uint8_t  count;
  uint32_t acked;
  uint8_t  cursor;       // next fragment this pass may send
  uint8_t  attempts;
  bool     awaiting;     // the pass ended; waiting for a bitmap
  uint32_t nextAt;
  String   parts[LORA_LONG_MAX_FRAGS];
};
static LoraLongTx loraLongTx;

// A completed inbound message waits here for loraLongService(): the packet path
// must not be re-entered from inside the receive parse.
static String loraLongReady;
static bool   loraLongReadySet = false;

static uint32_t loraLongFullMask(uint8_t count) {
  return (count >= 32) ? 0xFFFFFFFFUL : ((1UL << count) - 1UL);
}

// Upper bound on what one byte costs inside a JSON string: quote and backslash
// double, control bytes and anything non-ASCII may become \uXXXX. Printable
// ASCII is never escaped, so this is always an upper bound and the split below
// cannot build a frame over the cap.
static uint8_t loraLongEscaped(uint8_t c) {
  if (c == '"' || c == '\\') { return 2; }
  if (c < 0x20 || c >= 0x80) { return 6; }
  return 1;
}

// Cut the payload into as few fragments as fit. Returns 0 when the message needs
// more than the bounded store holds; the caller drops it rather than truncate.
static uint8_t loraLongSplit(const String& body, String parts[], uint8_t maxParts) {
  const uint16_t n = body.length();
  uint16_t pos = 0;
  uint8_t count = 0;
  while (pos < n && count < maxParts) {
    uint16_t end = pos;
    uint16_t used = 0;
    while (end < n) {
      uint8_t cost = loraLongEscaped((uint8_t)body[end]);
      if (used + cost > LORA_LONG_CHUNK_ESCAPED) { break; }
      used += cost;
      end++;
    }
    if (end == pos) { end = pos + 1; }
    // Never end between the bytes of a UTF-8 character (a continuation byte is
    // 10xxxxxx): back up to the start of the character instead of corrupting it.
    while (end > pos && end < n && ((uint8_t)body[end] & 0xC0) == 0x80) { end--; }
    if (end == pos) { end = pos + 1; }
    parts[count++] = body.substring(pos, end);
    pos = end;
  }
  if (pos < n) { return 0; }
  return count;
}

static String loraLongFragment(uint32_t mid, uint8_t count, uint8_t idx) {
  JSONVar f;
  f["F"] = mid;
  f["n"] = idx;
  f["c"] = count;
  f["d"] = loraLongTx.parts[idx];
  return JSON.stringify(f);
}

static String loraLongAckFrame(uint32_t mid, uint32_t mask, uint8_t count) {
  JSONVar a;
  a["A"] = mid;
  a["b"] = mask;
  a["c"] = count;
  return JSON.stringify(a);
}

// A fresh inbound message (or the first fragment of one) replaces whatever was
// half-built: one bounded reassembly is held, so a chatty sender cannot grow the
// heap past that.
static void loraLongResetRx(uint32_t mid, uint8_t count) {
  for (uint8_t i = 0; i < LORA_LONG_MAX_FRAGS; i++) { loraLongRx.parts[i] = ""; }
  loraLongRx.active = true;
  loraLongRx.complete = false;
  loraLongRx.mid = mid;
  loraLongRx.count = count;
  loraLongRx.mask = 0;
  loraLongRx.ackDue = false;
}

static void loraLongData(uint32_t mid, uint8_t idx, uint8_t count, const String& chunk) {
  if (mid == 0 || count == 0 || count > LORA_LONG_MAX_FRAGS || idx >= count || chunk.length() == 0) {
    deckLog("[lora] long rx: malformed frame (id %lu idx %u of %u)",
            (unsigned long)mid, (unsigned)idx, (unsigned)count);
    return;
  }
  if (!loraLongRx.active || loraLongRx.mid != mid || loraLongRx.count != count) {
    if (loraLongRx.active) {
      deckLog("[lora] long rx id %lu abandoned for id %lu",
              (unsigned long)loraLongRx.mid, (unsigned long)mid);
    }
    loraLongResetRx(mid, count);
  }
  loraLongRx.lastAt = millis();
  uint32_t bit = 1UL << idx;
  if (!(loraLongRx.mask & bit)) {
    loraLongRx.parts[idx] = chunk;
    loraLongRx.mask |= bit;
  }
  // A duplicate is a retry we already hold: keep what we have, and still ack it
  // so the sender learns it can stop.
  uint32_t full = loraLongFullMask(count);
  if (!loraLongRx.complete && loraLongRx.mask == full) {
    String ready;
    for (uint8_t i = 0; i < count; i++) { ready += loraLongRx.parts[i]; }
    loraLongReady = ready;
    loraLongReadySet = true;
    deckLog("[lora] long id %lu: reassembled %u bytes",
            (unsigned long)mid, (unsigned)ready.length());
    loraLongRx.complete = true;
    loraLongRx.ackDue = true;
    loraLongRx.ackAt = millis();
  }
  else if (loraLongRx.complete) {
    // A late retry of an already-complete message: re-ack it, but do not hand
    // it over twice (the id inside the payload also protects the filing).
    loraLongRx.ackDue = true;
    loraLongRx.ackAt = millis();
  }
  else {
    // Give the remaining fragments time to arrive; a gap longer than this means
    // one is missing, and the bitmap is how the sender finds out.
    loraLongRx.ackDue = true;
    loraLongRx.ackAt = millis() + LORA_LONG_PARTIAL_MS;
  }
}

static void loraLongAck(uint32_t mid, uint32_t mask, uint8_t count) {
  if (!loraLongTx.active || loraLongTx.mid != mid || loraLongTx.count != count) {
    // An ack for the other direction, or for a message we already finished.
    return;
  }
  uint32_t full = loraLongFullMask(count);
  loraLongTx.acked |= (mask & full);
  if (loraLongTx.acked == full) {
    loraLongTx.active = false;
    deckLog("[lora] long id %lu: acked, all %u fragments",
            (unsigned long)mid, (unsigned)count);
    return;
  }
  // A partial bitmap while we are mid-pass is just information; once the pass
  // has ended it is the cue to resend the holes now instead of waiting out the
  // whole ack timeout. The attempts budget still bounds it.
  if (loraLongTx.awaiting && loraLongTx.attempts < LORA_LONG_ATTEMPTS) {
    loraLongTx.attempts++;
    loraLongTx.awaiting = false;
    loraLongTx.cursor = 0;
    loraLongTx.nextAt = millis() + LORA_LONG_PASS_GAP_MS;
    deckLog("[lora] long id %lu: partial ack, resending holes (pass %u)",
            (unsigned long)mid, (unsigned)loraLongTx.attempts);
  }
}

// Hand a long message to the transport. The payload is the serialized chat
// frame; it is split as-is so the receiver restores exactly what a short frame
// would have carried. Only one long message may be in flight at a time.
static bool loraLongSend(const String& payload) {
  if (!hasRadio || lorawan_enabled) { return false; }
  if (loraLongTx.active) {
    deckLog("[lora] long message already sending; dropped %u bytes",
            (unsigned)payload.length());
    return false;
  }
  loraLongTx.count = loraLongSplit(payload, loraLongTx.parts, LORA_LONG_MAX_FRAGS);
  if (loraLongTx.count == 0) {
    deckLog("[lora] long message %u bytes needs more than %u fragments; dropped",
            (unsigned)payload.length(), (unsigned)LORA_LONG_MAX_FRAGS);
    return false;
  }
  // Arduino_JSON's integer casts read cJSON's signed valueint, so the id has
  // to stay inside 31 bits to survive the round trip unchanged.
  loraLongTx.mid = esp_random() & 0x7FFFFFFF;
  if (loraLongTx.mid == 0) { loraLongTx.mid = 1; }   // 0 is not a valid id here
  loraLongTx.acked = 0;
  loraLongTx.cursor = 0;
  loraLongTx.attempts = 1;
  loraLongTx.awaiting = false;
  loraLongTx.nextAt = millis();
  loraLongTx.active = true;
  deckLog("[lora] long %u bytes as %u fragments (id %lu)",
          (unsigned)payload.length(), (unsigned)loraLongTx.count,
          (unsigned long)loraLongTx.mid);
  return true;
}

// Consume a fragment or an ack. Returns true when the packet was transport, so
// the caller can leave the chat/ssid/telephone branches to real messages.
static bool loraLongHandle(JSONVar& js) {
  if (js.hasOwnProperty("F")) {
    loraLongData((uint32_t)(unsigned long)js["F"],
                 (uint8_t)(int)js["n"],
                 (uint8_t)(int)js["c"],
                 (const char *)js["d"]);
    return true;
  }
  if (js.hasOwnProperty("A")) {
    loraLongAck((uint32_t)(unsigned long)js["A"],
                (uint32_t)(unsigned long)js["b"],
                (uint8_t)(int)js["c"]);
    return true;
  }
  return false;
}

// The loop's half: hand over a completed message, retire a stale reassembly,
// send a due ack, then advance a pass of the outgoing message. Every send goes
// through loraQueuePayload(), so CAD and the one-frame-in-flight rule are the
// same ones the short path uses.
static void loraLongService() {
  if (loraLongReadySet) {
    String ready = loraLongReady;
    loraLongReady = "";
    loraLongReadySet = false;
    loraDispatchPacket(ready);
  }
  if (loraLongRx.active && !loraLongRx.complete &&
      millis() - loraLongRx.lastAt > LORA_LONG_EXPIRE_MS) {
    deckLog("[lora] long rx id %lu incomplete after %lu ms; dropped",
            (unsigned long)loraLongRx.mid,
            (unsigned long)(millis() - loraLongRx.lastAt));
    loraLongRx.active = false;
    loraLongRx.ackDue = false;
    loraLongRx.mask = 0;
    loraLongRx.mid = 0;
    loraLongRx.count = 0;
    for (uint8_t i = 0; i < LORA_LONG_MAX_FRAGS; i++) { loraLongRx.parts[i] = ""; }
  }
  if (!hasRadio || lorawan_enabled) { return; }
  // One frame in flight at a time, exactly like the short path.
  if (loraTxPending || loraPendingPayload.length()) { return; }

  // An ack for the peer goes before our next fragment: it is small, and it stops
  // the peer retrying what we already hold.
  if (loraLongRx.ackDue && (int32_t)(millis() - loraLongRx.ackAt) >= 0) {
    loraLongRx.ackDue = false;
    String ack = loraLongAckFrame(loraLongRx.mid, loraLongRx.mask, loraLongRx.count);
    if (!loraQueuePayload(ack)) {
      // The channel was busy for too long; keep the ack rather than lose it.
      loraLongRx.ackDue = true;
      loraLongRx.ackAt = millis() + 200;
    }
    else if (loraLongRx.complete) {
      // The bitmap is on its way (or held for its own CAD retry), so the store
      // can go. A duplicate of this message later starts a fresh reassembly,
      // and the id inside the payload keeps the filing single.
      loraLongRx.active = false;
      loraLongRx.complete = false;
      loraLongRx.mask = 0;
      loraLongRx.mid = 0;
      loraLongRx.count = 0;
      for (uint8_t i = 0; i < LORA_LONG_MAX_FRAGS; i++) { loraLongRx.parts[i] = ""; }
    }
    return;
  }

  if (!loraLongTx.active || (int32_t)(millis() - loraLongTx.nextAt) < 0) { return; }

  if (!loraLongTx.awaiting) {
    uint8_t idx = 0xFF;
    for (uint8_t i = loraLongTx.cursor; i < loraLongTx.count; i++) {
      if (!(loraLongTx.acked & (1UL << i))) { idx = i; break; }
    }
    if (idx == 0xFF) {
      loraLongTx.awaiting = true;
      loraLongTx.nextAt = millis() + LORA_LONG_ACK_WAIT_MS;
      deckLog("[lora] long id %lu: %u fragments sent, waiting for ack",
              (unsigned long)loraLongTx.mid, (unsigned)loraLongTx.count);
      return;
    }
    loraLongTx.cursor = idx + 1;
    bool queued = loraQueuePayload(loraLongFragment(loraLongTx.mid, loraLongTx.count, idx));
    if (!queued) {
      // A busy channel or a refused frame: keep the cursor on this fragment and
      // try again shortly instead of skipping it.
      loraLongTx.cursor = idx;
      loraLongTx.nextAt = millis() + LORA_LONG_PASS_GAP_MS;
      return;
    }
    loraLongTx.nextAt = millis() + LORA_LONG_PASS_GAP_MS;
    return;
  }

  uint32_t full = loraLongFullMask(loraLongTx.count);
  if (loraLongTx.acked == full) {
    loraLongTx.active = false;
    deckLog("[lora] long id %lu: complete", (unsigned long)loraLongTx.mid);
    return;
  }
  if (loraLongTx.attempts >= LORA_LONG_ATTEMPTS) {
    uint8_t missing = 0;
    for (uint8_t i = 0; i < loraLongTx.count; i++) {
      if (!(loraLongTx.acked & (1UL << i))) { missing++; }
    }
    deckLog("[lora] long id %lu: gave up after %u passes, %u of %u fragments unacked",
            (unsigned long)loraLongTx.mid, (unsigned)loraLongTx.attempts,
            (unsigned)missing, (unsigned)loraLongTx.count);
    loraLongTx.active = false;
    for (uint8_t i = 0; i < LORA_LONG_MAX_FRAGS; i++) { loraLongTx.parts[i] = ""; }
    return;
  }
  loraLongTx.attempts++;
  loraLongTx.awaiting = false;
  loraLongTx.cursor = 0;
  loraLongTx.nextAt = millis() + LORA_LONG_PASS_GAP_MS;
  deckLog("[lora] long id %lu: ack missing, pass %u",
          (unsigned long)loraLongTx.mid, (unsigned)loraLongTx.attempts);
}
