// Bench-only chirp helpers: a 48 kHz tone out and a timed 48 kHz capture in,
// driven from the USB console so the microphone can be measured without
// touching the screen. Nothing here runs unless a command asks for it.
static void chirp_tone(float freq, uint32_t ms, uint32_t rate) {
  Serial.printf("TONE go %d %u %u\n", (int)freq, (unsigned)ms, (unsigned)rate);
  if (isPlaying || isRecording || voiceAckPlaying) {
    Serial.println("TONE busy");
    return;
  }
  if (rate < 8000 || rate > 96000 || freq < 100.0f || freq > (float)rate / 2.0f - 100.0f) {
    Serial.println("TONE bad freq/rate");
    return;
  }
  if (!voice_speaker_take(500)) {
    Serial.println("TONE speaker busy");
    return;
  }
  AudioOutputIf *codec = watch.getAudioOutput();
  if (!codec || !codec->open(16, 1, rate)) {
    Serial.println("TONE open failed");
    voice_speaker_release();
    return;
  }
  codec->setVolume(volumeLevel);
  isPlaying = true;
  int16_t buf[512];
  const uint32_t total = (uint32_t)(((uint64_t)rate * ms) / 1000);
  uint32_t done = 0;
  const float amp = 9000.0f;
  while (done < total) {
    uint32_t n = total - done;
    if (n > 512) { n = 512; }
    for (uint32_t i = 0; i < n; i++) {
      float t = (float)(done + i) / (float)rate;
      buf[i] = (int16_t)(amp * sinf(2.0f * 3.14159265f * freq * t));
    }
    codec->write((const uint8_t *)buf, n * 2);
    done += n;
  }
  codec->close();
  isPlaying = false;
  voice_speaker_release();
  Serial.printf("TONE %.0f Hz %u ms at %u Hz\n", freq, (unsigned)ms, (unsigned)rate);
}

// The chirp sender. The watch cannot hear the ultrasonic band, so it only sends;
// the house packs the frame and sends one hex digit per symbol, and the watch
// renders the tones on the same 48 kHz codec path as TONE. Ninety characters on
// the console replace the PCM upload, and the watch keeps its own clock.
static void chirp_symbols(uint32_t tone_ms, uint32_t gap_ms, const String &hex) {
  Serial.printf("SYMS go %u %u %u\n", (unsigned)tone_ms, (unsigned)gap_ms, (unsigned)hex.length());
  if (isPlaying || isRecording || voiceAckPlaying) {
    Serial.println("SYMS busy");
    return;
  }
  if (tone_ms < 4 || tone_ms > 100 || gap_ms > 100 || hex.length() == 0 || hex.length() > 512) {
    Serial.println("SYMS ERR tone_ms gap_ms hex");
    return;
  }
  for (size_t k = 0; k < hex.length(); k++) {
    char c = hex[k];
    if (c < '0' || c > '3') {
      Serial.println("SYMS ERR symbol not 0-3");
      return;
    }
  }
  static const float tones[4] = { 18500.0f, 19000.0f, 19500.0f, 20000.0f };
  if (!voice_speaker_take(500)) {
    Serial.println("SYMS speaker busy");
    return;
  }
  AudioOutputIf *codec = watch.getAudioOutput();
  if (!codec || !codec->open(16, 1, 48000)) {
    Serial.println("SYMS open failed");
    voice_speaker_release();
    return;
  }
  codec->setVolume(volumeLevel);
  isPlaying = true;
  int16_t buf[512];
  int16_t silence[512];
  memset(silence, 0, sizeof(silence));
  const uint32_t rate = 48000;
  const uint32_t tone_n = rate * tone_ms / 1000;
  const uint32_t gap_n = rate * gap_ms / 1000;
  const uint32_t edge = rate / 500;  // 2 ms fade at each end
  for (size_t k = 0; k < hex.length(); k++) {
    const float freq = tones[hex[k] - '0'];
    uint32_t done = 0;
    while (done < tone_n) {
      uint32_t n = tone_n - done;
      if (n > 512) { n = 512; }
      for (uint32_t i = 0; i < n; i++) {
        uint32_t pos = done + i;
        float env = 1.0f;
        if (edge > 0 && pos < edge) { env = (float)pos / (float)edge; }
        else if (edge > 0 && tone_n - 1 - pos < edge) { env = (float)(tone_n - 1 - pos) / (float)edge; }
        buf[i] = (int16_t)(9000.0f * env * sinf(2.0f * 3.14159265f * freq * (float)pos / (float)rate));
      }
      if (k == 0 && done == 0) {
        int16_t peak = 0;
        for (uint32_t j = 0; j < n; j++) {
          if (abs(buf[j]) > peak) { peak = abs(buf[j]); }
        }
        Serial.printf("SYMS pcm peak %d\n", (int)peak);
      }
      codec->write((const uint8_t *)buf, n * 2);
      done += n;
    }
    done = 0;
    while (done < gap_n) {
      uint32_t n = gap_n - done;
      if (n > 512) { n = 512; }
      codec->write((const uint8_t *)silence, n * 2);
      done += n;
    }
  }
  // Let the codec's queue play the last symbols out before closing, or the tag
  // byte of the frame is cut off.
  delay(40);
  codec->close();
  isPlaying = false;
  voice_speaker_release();
  Serial.printf("SYMS %u symbols done\n", (unsigned)hex.length());
}

static void chirp_record(uint32_t seconds, uint32_t rate) {
  if (isRecording || isPlaying) {
    Serial.println("REC busy");
    return;
  }
  if (seconds < 1) { seconds = 1; }
  if (seconds > 10) { seconds = 10; }
  voiceListenStopAndWait();
  AudioInputIf *mic = watch.getAudioInput();
  if (!mic || !mic->open(16, 1, rate)) {
    Serial.println("REC open failed");
    return;
  }
  isRecording = true;
  const uint32_t frames = rate * seconds;
  int16_t *buf = (int16_t *)ps_malloc((size_t)frames * 2);
  if (!buf) { buf = (int16_t *)malloc((size_t)frames * 2); }
  if (!buf) {
    Serial.println("REC no buffer");
    mic->close();
    isRecording = false;
    return;
  }
  uint8_t chunk[1024];
  uint32_t warm = rate / 5;   // 200 ms of warm-up transient, as the listener does
  while (warm) {
    uint32_t n = warm > 512 ? 512 : warm;
    mic->read(chunk, n * 2);
    warm -= n;
  }
  uint32_t got = 0;
  while (got < frames) {
    uint32_t n = frames - got;
    if (n > 512) { n = 512; }
    int r = mic->read(chunk, n * 2);
    if (r <= 0) { break; }
    memcpy((uint8_t *)buf + got * 2, chunk, r);
    got += r / 2;
  }
  mic->close();
  if (!create_wav_header_on_flash("/chirp.wav", rate, MIC_I2S_BITS_PER_SAMPLE)) {
    Serial.println("REC header failed");
  }
  else {
    File f = FFat.open("/chirp.wav", FILE_APPEND);
    if (f) {
      f.write((uint8_t *)buf, got * 2);
      f.close();
    }
    finalize_wav_sizes("/chirp.wav", got * 2, rate);
  }
  free(buf);
  isRecording = false;
  Serial.printf("REC %u frames at %u Hz -> /chirp.wav\n", (unsigned)got, (unsigned)rate);
}

static void chirp_dump(String path) {
  path.trim();
  File f = FFat.open(path.c_str(), "r");
  if (!f) {
    Serial.printf("DUMP no file %s\n", path.c_str());
    return;
  }
  Serial.printf("DUMP BEGIN %s %u\n", path.c_str(), (unsigned)f.size());
  static uint8_t raw[768];
  static unsigned char out[1100];
  while (true) {
    size_t got = f.read(raw, sizeof(raw));
    if (!got) { break; }
    size_t olen = 0;
    if (mbedtls_base64_encode(out, sizeof(out), &olen, raw, got) != 0) { break; }
    // Serial.write may take only what its TX ring holds; the rest of a
    // 1024-character line used to be dropped, so a dump came back in 256-byte
    // pieces. Send the whole line, waiting briefly when the host is behind.
    size_t sent = 0;
    uint32_t waited = millis();
    while (sent < olen) {
      size_t n = Serial.write(out + sent, olen - sent);
      if (n) {
        sent += n;
      }
      else {
        if (millis() - waited > 1000) { break; }
        delay(1);
      }
    }
    Serial.println();
    delay(1);
  }
  f.close();
  Serial.println("DUMP END");
}
