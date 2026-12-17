// ---- LoRa bench harness -----------------------------------------------------
// A console-driven way to prove the SX1262 and to measure a link without the UI.
// The watch takes the same commands (jw_17_lora_bench.ino), so one run can be
// read from either end over USB.
//
//   JAWNLORA INFO                      modem state, counters, last signal
//   JAWNLORA RX ON|OFF                 the mesh receiver (readRadio's gate)
//   JAWNLORA TX ON|OFF                 the mesh broadcaster flag
//   JAWNLORA CFG SF=12 BW=125 FREQ=433.0 PWR=22
//   JAWNLORA PING N=20 B=48 GAP=1200   N numbered packets, then a summary
//   JAWNLORA STOP                      end a ping run early
//
// The payload is JSON (`{"p":n,"b":"xxxx"}`) so it travels the ordinary receive
// path instead of tripping it: readRadio() parses it, finds no `m`, and files
// nothing. Every packet heard, whatever its kind, is counted by loraBenchRx(),
// called from readRadio() beside the RSSI/SNR read - so a walk with the devices
// apart is measured at the receiving end, packet by packet.
//
// Nothing here persists: a bench setting is applied with loraApply() and lives
// until the next boot or the next Now Me push.

static int      loraPingLeft = 0;
static int      loraPingSent = 0;
static int      loraPingRefused = 0;
static unsigned loraPingSize = 48;
static unsigned loraPingGap  = 1200;
// The long-chat test body size. A ping frame has to fit one packet (240); a
// fragment test is exactly the case where it does not, so B= sets both and only
// this one may exceed a frame (16 fragments of 196 escaped bytes is the most the
// transport holds).
static unsigned loraBenchLong = 600;
static uint32_t loraPingAt = 0;
static uint32_t loraPingRunAt = 0;
static uint32_t loraPingAir = 0;      // summed time-on-air of the run, ms
static uint32_t loraPingSeq = 0;

static unsigned loraRxCount = 0;
static float    loraRxMinRssi = 0;
static float    loraRxMaxSnr = -99;

void loraBenchInfo() {
  if (!hasRadio) {
    deckLog("%s", "[lorabench] no radio (begin failed; see [radio] init failed)");
    return;
  }
  deckLog("[lorabench] %s freq=%.3f SF%u BW%.1f pwr=%d tx=%s rx=%s",
          lorawan_enabled ? "lorawan" : "raw",
          lora_frequency, (unsigned)lora_spreading_factor, lora_bandwidth,
          (int)lora_tx_power,
          loraChatBroadcaster ? "on" : "off", loraChatReceiver ? "on" : "off");
  if (lora_has_signal) {
    deckLog("[lorabench] last rx rssi %.1f dBm snr %.1f dB",
            lora_last_rssi, lora_last_snr);
  }
  deckLog("[lorabench] heard %u (min rssi %.1f, max snr %.1f), sent %u",
          loraRxCount, loraRxMinRssi, loraRxMaxSnr, loraPingSent);
}

// Counted from readRadio(), where the figures describe the packet just read.
void loraBenchRx(unsigned len, float rssi, float snr) {
  loraRxCount++;
  if (loraRxCount == 1 || rssi < loraRxMinRssi) { loraRxMinRssi = rssi; }
  if (loraRxCount == 1 || snr > loraRxMaxSnr)   { loraRxMaxSnr = snr; }
  if (loraPingSent > 0) {
    deckLog("[lorabench] rx %uB rssi %.1f snr %.1f", len, rssi, snr);
  }
}

// A frame small enough for one RadioLib packet, and valid JSON.
static String loraPingPayload(uint32_t n, unsigned bytes) {
  String s = "{\"p\":" + String(n) + ",\"b\":\"";
  int pad = (int)bytes - (int)s.length() - 2;
  if (pad < 0) { pad = 0; }
  for (int i = 0; i < pad; i++) { s += 'x'; }
  s += "\"}";
  return s;
}

static void loraBenchSummary() {
  uint32_t elapsed = millis() - loraPingRunAt;
  deckLog("[lorabench] done %u sent, %u refused, %uB, %lu ms, air %lu ms (%.1f%% of the window)",
          loraPingSent, loraPingRefused, loraPingSize, (unsigned long)elapsed,
          (unsigned long)loraPingAir,
          elapsed ? (100.0 * (double)loraPingAir / (double)elapsed) : 0.0);
  loraPingLeft = 0;
}

// Called every pass from loop(). One packet at a time: a payload the channel was
// busy for is still pending, so the next one waits rather than stacking up.
void loraBenchTick() {
  if (loraPingLeft <= 0) { return; }
  if (!hasRadio || lorawan_enabled) {
    deckLog("%s", "[lorabench] stopped: the radio is down or LoRaWAN owns it");
    loraPingLeft = 0;
    return;
  }
  if (loraTxPending || loraPendingPayload.length()) { return; }
  if ((int32_t)(millis() - loraPingAt) < 0) { return; }

  String body = loraPingPayload(++loraPingSeq, loraPingSize);
  // RadioLib's time-on-air is in microseconds (see calculateTimeOnAir), so the
  // millisecond figure the run reports is a division, not a unit it returns.
  unsigned air_ms = (unsigned)(radio.getTimeOnAir(body.length()) / 1000);
  bool queued = loraQueuePayload(body);
  loraPingAir += air_ms;
  if (!queued) { loraPingRefused++; } else { loraPingSent++; }
  loraPingLeft--;
  loraPingAt = millis() + loraPingGap;
  deckLog("[lorabench] tx %u/%u %uB air %ums%s", loraPingSent,
          loraPingSent + loraPingLeft, (unsigned)body.length(), air_ms,
          queued ? "" : " REFUSED");
  if (loraPingLeft == 0) { loraBenchSummary(); }
}

void loraBenchCommand(String rest) {
  rest.trim();
  rest.toUpperCase();
  if (!rest.length() || rest == "INFO") { loraBenchInfo(); return; }
  if (rest == "STOP") { loraBenchSummary(); return; }

  int sp = rest.indexOf(' ');
  String verb = (sp < 0) ? rest : rest.substring(0, sp);
  String args = (sp < 0) ? String("") : rest.substring(sp + 1);
  args.trim();

  if (verb == "RX" || verb == "TX") {
    bool on = (args == "ON" || args == "1");
    if (verb == "RX") { loraChatReceiver = on; } else { loraChatBroadcaster = on; }
    // Arm the receiver only after the flag, and never during a transmit:
    // RadioLib's startReceive() would abort the frame already going out.
    if (verb == "RX" && hasRadio && !lorawan_enabled && !loraTxPending && !loraPendingPayload.length()) {
      if (loraChatReceiver) { radio.startReceive(); } else { radio.standby(); }
    }
    deckLog("[lorabench] %s %s", verb.c_str(), on ? "on" : "off");
    return;
  }

  bool cfg = false, ping = false, longmsg = false;
  if (verb == "CFG")       { cfg = true; }
  else if (verb == "PING") { ping = true; }
  else if (verb == "LONG") { longmsg = true; }
  else { deckLog("[lorabench] unknown: %s", rest.c_str()); return; }

  while (args.length()) {
    int cut = args.indexOf(' ');
    String tok = (cut < 0) ? args : args.substring(0, cut);
    args = (cut < 0) ? String("") : args.substring(cut + 1);
    args.trim();
    int eq = tok.indexOf('=');
    if (eq < 0) { continue; }
    String k = tok.substring(0, eq);
    String v = tok.substring(eq + 1);
    if (k == "SF") {
      int n = v.toInt();
      if (n >= 7 && n <= 12) { lora_spreading_factor = (uint8_t)n; loraApplyRequested = true; }
    }
    else if (k == "BW") {
      float f = v.toFloat();
      if (f == 125.0 || f == 250.0 || f == 500.0) { lora_bandwidth = f; loraApplyRequested = true; }
    }
    else if (k == "FREQ") {
      float f = v.toFloat();
      if (f >= 150.0 && f <= 960.0) { lora_frequency = f; loraApplyRequested = true; }
    }
    else if (k == "PWR") {
      int n = v.toInt();
      if (n >= 0 && n <= 22) { lora_tx_power = (int8_t)n; loraApplyRequested = true; }
    }
    else if (k == "N") {
      loraPingLeft = v.toInt();
      if (loraPingLeft < 0) { loraPingLeft = 0; }
    }
    else if (k == "B") {
      // the modem's own frame limit is 255; the chat path caps at 240
      int n = v.toInt();
      loraPingSize = (n > 0 && n <= 240) ? (unsigned)n : 48;
      if (n > 0 && n <= 3000) { loraBenchLong = (unsigned)n; }
    }
    else if (k == "GAP") {
      int n = v.toInt();
      loraPingGap = (n >= 100) ? (unsigned)n : 1200;
    }
  }

  if (cfg) {
    loraApplyRequested = true;
    deckLog("[lorabench] cfg freq=%.3f SF%u BW%.1f pwr=%d",
            lora_frequency, (unsigned)lora_spreading_factor, lora_bandwidth,
            (int)lora_tx_power);
  }
  if (ping) {
    if (loraPingLeft <= 0) {
      deckLog("%s", "[lorabench] PING needs N=<count>");
      return;
    }
    loraPingSent = 0;
    loraPingRefused = 0;
    loraPingAir = 0;
    loraPingSeq = 0;
    loraPingRunAt = millis();
    loraPingAt = millis();
    deckLog("[lorabench] ping %d x %uB every %ums", loraPingLeft, loraPingSize, loraPingGap);
  }
  if (longmsg) {
    // A chat long enough to need fragments, through the same broadcast entry a
    // typed message uses, so the whole transport (split, ack, retry, refile) is
    // exercised without a keyboard. B= sets the body size, as for a ping.
    unsigned want = loraBenchLong;
    String body = "LORATEST ";
    while (body.length() + 8 < want) { body += "0123456789"; }
    body += " END";
    loraChatBroadcaster = true;   // the broadcast entry checks the flag
    deckLog("[lorabench] long %u bytes", (unsigned)body.length());
    loraChatBroadcast("lora-bench", body, rightNow());
  }
}
