// ---- LoRa bench harness -----------------------------------------------------
// The watch's half of the deck's console harness (jt_18_lora_bench.ino): the
// same commands, so one run is read from either end over USB.
//
//   lora                                modem state, counters, last signal
//   lora rx on|off                      the mesh receiver
//   lora tx on|off                      the mesh broadcaster flag
//   lora cfg sf=12 bw=125 freq=433.0 pwr=22
//   lora ping n=20 b=48 gap=1200        n numbered packets, then a summary
//   lora stop
//
// The payload is JSON (`{"p":n,"b":"xxxx"}`) and goes out through loraSend(),
// the one helper that owns a transmit, so it can never abort the frame the way
// a second startReceive() did. Every packet heard is counted by loraBenchRx(),
// called from readRadio() beside the RSSI/SNR read: a walk with the devices
// apart is measured at the receiving end, packet by packet.
//
// The console line cap is 48 characters (jw_13), which fits every form above.
// Nothing here persists; a bench setting lives until the next boot or push.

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
  if (!hasRadio || !loraBegun) {
    Serial.println("[lorabench] no radio (begin failed; see [lora] init failed)");
    return;
  }
  Serial.printf("[lorabench] raw freq=%.3f SF%u BW%.1f pwr=%d tx=%s rx=%s\n",
                lora_frequency, (unsigned)lora_spreading_factor, lora_bandwidth,
                (int)lora_tx_power,
                loraChatBroadcaster ? "on" : "off", loraChatReceiver ? "on" : "off");
  if (lora_has_signal) {
    Serial.printf("[lorabench] last rx rssi %.1f dBm snr %.1f dB\n",
                  lora_last_rssi, lora_last_snr);
  }
  Serial.printf("[lorabench] heard %u (min rssi %.1f, max snr %.1f), sent %u\n",
                loraRxCount, loraRxMinRssi, loraRxMaxSnr, loraPingSent);
}

// Counted from readRadio(), where the figures describe the packet just read.
void loraBenchRx(unsigned len, float rssi, float snr) {
  loraRxCount++;
  if (loraRxCount == 1 || rssi < loraRxMinRssi) { loraRxMinRssi = rssi; }
  if (loraRxCount == 1 || snr > loraRxMaxSnr)   { loraRxMaxSnr = snr; }
  if (loraPingSent > 0) {
    Serial.printf("[lorabench] rx %uB rssi %.1f snr %.1f\n", len, rssi, snr);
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
  Serial.printf("[lorabench] done %u sent, %u refused, %uB, %lu ms, air %lu ms (%.1f%% of the window)\n",
                loraPingSent, loraPingRefused, loraPingSize, (unsigned long)elapsed,
                (unsigned long)loraPingAir,
                elapsed ? (100.0 * (double)loraPingAir / (double)elapsed) : 0.0);
  loraPingLeft = 0;
}

// Called every pass from loop(). One packet at a time: a payload the channel was
// busy for is still pending, so the next one waits rather than stacking up.
void loraBenchTick() {
  if (loraPingLeft <= 0) { return; }
  if (!hasRadio || !loraBegun) {
    Serial.println("[lorabench] stopped: the radio is down");
    loraPingLeft = 0;
    return;
  }
  if (loraTxPending || loraPendingPayload.length()) { return; }
  if ((int32_t)(millis() - loraPingAt) < 0) { return; }

  String body = loraPingPayload(++loraPingSeq, loraPingSize);
  // RadioLib's time-on-air is in microseconds (see calculateTimeOnAir), so the
  // millisecond figure the run reports is a division, not a unit it returns.
  unsigned air_ms = (unsigned)(radio.getTimeOnAir(body.length()) / 1000);
  bool queued = loraSend(body);
  loraPingAir += air_ms;
  if (!queued) { loraPingRefused++; } else { loraPingSent++; }
  loraPingLeft--;
  loraPingAt = millis() + loraPingGap;
  Serial.printf("[lorabench] tx %u/%u %uB air %ums%s\n", loraPingSent,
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
    // Arm the receiver through the one helper that knows a transmit is in
    // flight; startReceive() during one would abort the frame.
    if (verb == "RX" && hasRadio && loraBegun && !loraTxPending) {
      radio_follow_receive(true);
    }
    Serial.printf("[lorabench] %s %s\n", verb.c_str(), on ? "on" : "off");
    return;
  }

  bool cfg = false, ping = false, longmsg = false;
  if (verb == "CFG")       { cfg = true; }
  else if (verb == "PING") { ping = true; }
  else if (verb == "LONG") { longmsg = true; }
  else { Serial.printf("[lorabench] unknown: %s\n", rest.c_str()); return; }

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
    Serial.printf("[lorabench] cfg freq=%.3f SF%u BW%.1f pwr=%d\n",
                  lora_frequency, (unsigned)lora_spreading_factor, lora_bandwidth,
                  (int)lora_tx_power);
  }
  if (ping) {
    if (loraPingLeft <= 0) {
      Serial.println("[lorabench] PING needs N=<count>");
      return;
    }
    loraPingSent = 0;
    loraPingRefused = 0;
    loraPingAir = 0;
    loraPingSeq = 0;
    loraPingRunAt = millis();
    loraPingAt = millis();
    Serial.printf("[lorabench] ping %d x %uB every %ums\n", loraPingLeft, loraPingSize, loraPingGap);
  }
  if (longmsg) {
    // A chat long enough to need fragments, through the same broadcast entry a
    // typed message uses, so the whole transport is exercised without the UI.
    unsigned want = loraBenchLong;
    String body = "LORATEST ";
    while (body.length() + 8 < want) { body += "0123456789"; }
    body += " END";
    loraChatBroadcaster = true;   // the broadcast entry checks the flag
    Serial.printf("[lorabench] long %u bytes\n", (unsigned)body.length());
    loraChatBroadcast("lora-bench", body, rtc.getLocalEpoch());
  }
}
