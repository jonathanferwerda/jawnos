// ---- nap journal: what the battery did across the naps ----------------------
// The AXP2101 has no battery-current ADC (XPowersLib exposes a discharge reading
// for the AXP192/202 only), so milliamps need a meter on the bench - and the
// cable that would carry the reading also keeps the watch out of the nap, which
// is the state being measured. This is the next best thing, kept on the watch
// itself: one CSV row as the screen goes down and one as it comes back, with the
// PMU's voltage and its percentage. An overnight run then gives both the drain
// and the nap duty cycle, and the serial console can dump the file once the
// cable is back.
//
//   time,up_s,event,mv,pct,vbus,rx,naps
//
//   event  boot | sleep | wake
//   rx     1 when the modem was deliberately left listening through the nap (the
//          "nap rx=on" experiment), so a run with the park can be priced against
//          one without it, on the same watch and the same sleep schedule.
//
// Rows are about 45 bytes; the file is capped and starts over rather than
// growing without bound, the same shape as the boot record in jw_15.
//
//   nap            journal size and the experiment state
//   nap clear      start a run from an empty journal
//   nap rx=on|off  skip the park (or restore it); RAM only, a reboot clears it
//   dump           print the journal over USB as CSV

#define NAP_LOG_PATH "/nap.csv"
#define NAP_LOG_MAX_BYTES 65536

static void nap_log_write(const char *event) {
  struct tm t = {};
  watch.rtc.getDateTime(&t);
  int mv = (int)watch.getBattVoltage();   // millivolts already, not volts
  int pct = (int)watch.getBatteryPercent();
  bool vbus = watch.isUsbIn();
  char line[96];
  snprintf(line, sizeof(line), "%04d-%02d-%02dT%02d:%02d:%02d,%lu,%s,%d,%d,%d,%d,%lu\n",
           t.tm_year + 1900, t.tm_mon + 1, t.tm_mday,
           t.tm_hour, t.tm_min, t.tm_sec,
           (unsigned long)(millis() / 1000), event,
           mv, pct, vbus ? 1 : 0, nap_rx_during_nap ? 1 : 0,
           (unsigned long)nap_count);
  File f = FFat.open(NAP_LOG_PATH, FILE_APPEND);
  if (!f) {
    return;
  }
  if ((size_t)f.size() > NAP_LOG_MAX_BYTES) {
    f.close();
    FFat.remove(NAP_LOG_PATH);
    f = FFat.open(NAP_LOG_PATH, FILE_APPEND);
    if (!f) {
      return;
    }
  }
  f.print(line);
  f.close();
  // One short line on the console too: the bench reads the pair live while it
  // decides whether a run is behaving, and the file is for the hours after.
  Serial.printf("[nap] %s %d mV %d%% vbus=%d rx=%d naps=%lu\n", event, mv, pct,
                vbus ? 1 : 0, nap_rx_during_nap ? 1 : 0, (unsigned long)nap_count);
}

static void nap_log_report() {
  File f = FFat.open(NAP_LOG_PATH, FILE_READ);
  if (f) {
    Serial.printf("[nap] journal %u bytes, rx during nap %s\n", (unsigned)f.size(),
                  nap_rx_during_nap ? "on" : "off");
    f.close();
  }
  else {
    Serial.printf("[nap] no journal, rx during nap %s\n", nap_rx_during_nap ? "on" : "off");
  }
}

static void nap_log_clear() {
  FFat.remove(NAP_LOG_PATH);
  Serial.println("[nap] journal cleared");
}

static void nap_log_dump() {
  File f = FFat.open(NAP_LOG_PATH, FILE_READ);
  if (!f) {
    Serial.println("[nap] no journal");
    return;
  }
  Serial.printf("[nap] %u bytes\n", (unsigned)f.size());
  char buf[256];
  size_t n;
  while ((n = f.read((uint8_t *)buf, sizeof(buf))) > 0) {
    Serial.write((const uint8_t *)buf, n);
  }
  f.close();
  Serial.println("[nap] end");
}
