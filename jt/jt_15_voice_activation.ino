// ---- voice activation: the watch's listener on the deck's TDM microphone ----
// The panel's voice_trigger setting names what starts a capture: 'vad' (the
// neural voice-activity model - capture on any speech) or a wake phrase whose
// model voice_models.h carries. This task reads the ES7210 through the same TDM
// channel micCaptureTask uses, hands the mono slot to the model frame by frame,
// and - when the model reads speech - buffers the utterance in PSRAM and ships
// it over the BLE bridge as a "voice" message, exactly as a manual recording is
// sent. Nothing touches the flash while the microphone is live (see
// micCaptureTask's note): the clip is written out once, when the utterance ends.
#define VOICE_FRAME_MS 30
#define VOICE_ONSET_FRAMES 4         // held-speech frames before a capture commits (a lone loud frame is the room, not a word)
#define VOICE_SILENCE_MS 450         // trailing quiet that ends a command
#define VOICE_MAX_MS 6000            // a command, not a lecture
#define VOICE_MIN_MS 300             // shorter than a word is a cough
#define VOICE_WAKE_RMS_FLOOR 400     // fallback end floor, before the room has been read
#define VOICE_AUTO_MARGIN 120        // the 'auto' floor holds at least this far above the room it read
#define VOICE_AUTO_DIVIDER 8         // ... and a further eighth of the room's own level, so a loud room scales
#define VOICE_AMBIENT_RISE 8         // the most the room estimate may climb in one frame: a voice cannot drag it up faster
#define VOICE_FLOOR_MAX 12000        // a very loud room must not push the floor past a shout
#define VOICE_COMMAND_MS 900         // a burst this long is the phrase and the command run together, not the phrase alone
#define VOICE_GAP_MS 200             // a burst after this much quiet is the command, not the tail of the phrase
#define VOICE_LEAD_MS 2000           // a wake capture with no command at all gives up after this much quiet
#define VOICE_CAPTURE_PATH "/jawn/voice.wav"

// The frame RMS a wake capture holds above once the voice stops: the room's own
// level - measured by voice_ambient_rms while nothing was being captured - plus a
// margin, or the number the panel pinned. It decides that a capture has ended, so
// it must sit above the room and below a spoken word. A VAD capture reads its
// model instead and needs no floor at all.
static uint32_t voice_end_floor() {
  if (voice_floor.length() && voice_floor != "auto" && voice_floor != "off") {
    uint32_t manual = (uint32_t)voice_floor.toInt();
    if (manual) { return manual; }
  }
  if (!voice_ambient_rms) { return VOICE_WAKE_RMS_FLOOR; }
  uint32_t margin = voice_ambient_rms / VOICE_AUTO_DIVIDER;
  if (margin < VOICE_AUTO_MARGIN) { margin = VOICE_AUTO_MARGIN; }
  uint32_t f = voice_ambient_rms + margin;
  if (f > VOICE_FLOOR_MAX) { f = VOICE_FLOOR_MAX; }
  return f;
}

// The microphone arrives on a pedestal: a steady offset rides on every sample.
// It is board and codec, not sound, but the model's front-end turns it into
// log-mel features where it dwarfs the speech, and every level test sees a room
// that never goes quiet. One pole of high pass takes it off before either reads
// the frame (the watch's voice_dc_block).
static float voice_dc_x1 = 0.0f, voice_dc_y1 = 0.0f;
static bool voice_dc_primed = false;
static void voice_dc_reset() {
  voice_dc_x1 = voice_dc_y1 = 0.0f;
  voice_dc_primed = false;
}
static void voice_dc_block(int16_t *s, int n) {
  const float R = 0.995f;             // ~13 Hz corner at 16 kHz, far below speech
  for (int i = 0; i < n; i++) {
    float x = (float)s[i];
    if (!voice_dc_primed) {
      // start level with the first sample, so the pedestal is never a step in
      voice_dc_x1 = x;
      voice_dc_y1 = 0.0f;
      voice_dc_primed = true;
    }
    float y = x - voice_dc_x1 + R * voice_dc_y1;
    voice_dc_x1 = x;
    voice_dc_y1 = y;
    if (y > 32767.0f) { y = 32767.0f; }
    else if (y < -32768.0f) { y = -32768.0f; }
    s[i] = (int16_t)y;
  }
}

// The two acknowledgment chimes: a soft two-note mallet pair. Each note is a
// decaying tone with quiet octave and twelfth overtones, so it sounds musical
// rather than a pure beeper. The closing one is high then low (E6 then A5); the
// opening one is the same pair reversed (A5 then E6), played as soon as the wake
// phrase commits. The files are written once and reused, the way
// speakerSelfTest's tone is.
#define VOICE_ACK_PATH "/jawn/chime_hi_lo.wav"
#define VOICE_ACK_WAKE_PATH "/jawn/chime_lo_hi.wav"
#define VOICE_ACK_FREQ1 1319      // E6
#define VOICE_ACK_FREQ2 880       // A5
#define VOICE_ACK_TONE1_MS 55
#define VOICE_ACK_TONE2_MS 75
#define VOICE_ACK_GAP_MS 9
#define VOICE_ACK_AMP 6000

static bool voice_ack_file(bool wake) {
  const char *path = wake ? VOICE_ACK_WAKE_PATH : VOICE_ACK_PATH;
  const uint32_t total_frames = MIC_I2S_SAMPLE_RATE * VOICE_ACK_TONE1_MS / 1000
                              + MIC_I2S_SAMPLE_RATE * VOICE_ACK_GAP_MS / 1000
                              + MIC_I2S_SAMPLE_RATE * VOICE_ACK_TONE2_MS / 1000;
  const uint32_t expected = 44 + total_frames * 2;
  File check = store->open(path);
  if (check) {
    uint32_t have = check.size();
    check.close();
    if (have == expected) { return true; }
    store->remove(path);   // an older tone or a dud from a full filesystem
  }
  if (!create_wav_header_on_flash(path, MIC_I2S_SAMPLE_RATE, MIC_I2S_BITS_PER_SAMPLE, 1)) {
    return false;
  }
  File f = store->open(path, FILE_APPEND);
  if (!f) { return false; }
  // the wake chime swaps the notes but keeps each note's own length
  const uint32_t tone1_ms = wake ? VOICE_ACK_TONE2_MS : VOICE_ACK_TONE1_MS;
  const uint32_t tone2_ms = wake ? VOICE_ACK_TONE1_MS : VOICE_ACK_TONE2_MS;
  const float freq1 = wake ? VOICE_ACK_FREQ2 : VOICE_ACK_FREQ1;
  const float freq2 = wake ? VOICE_ACK_FREQ1 : VOICE_ACK_FREQ2;
  const uint32_t seg1 = MIC_I2S_SAMPLE_RATE * tone1_ms / 1000;
  const uint32_t gap = MIC_I2S_SAMPLE_RATE * VOICE_ACK_GAP_MS / 1000;
  const uint32_t seg2 = MIC_I2S_SAMPLE_RATE * tone2_ms / 1000;
  const uint32_t frames = seg1 + gap + seg2;
  const uint32_t attack = MIC_I2S_SAMPLE_RATE / 125;   // 8 ms soft rise
  const uint32_t release = MIC_I2S_SAMPLE_RATE / 160;  // 6 ms tail fade
  int16_t chunk[256];
  uint32_t written = 0;
  for (uint32_t done = 0; done < frames;) {
    uint32_t n = frames - done;
    if (n > 256) { n = 256; }
    for (uint32_t i = 0; i < n; i++) {
      uint32_t at = done + i;
      float v = 0.0f;
      uint32_t local = 0, len = 0;
      float freq = 0.0f;
      if (at < seg1) { local = at; len = seg1; freq = freq1; }
      else if (at >= seg1 + gap) { local = at - seg1 - gap; len = seg2; freq = freq2; }
      if (len) {
        float x = (float)local / (float)len;
        float rise = (float)local / (float)attack;
        if (rise > 1.0f) { rise = 1.0f; }
        float env = rise * rise * (3.0f - 2.0f * rise);
        env *= expf(-2.6f * x);
        if (len - 1 - local < release) {
          env *= (float)(len - 1 - local) / (float)release;
        }
        float phase = 2.0f * 3.14159265f * freq * (float)local / MIC_I2S_SAMPLE_RATE;
        float tone = sinf(phase) + 0.20f * sinf(2.0f * phase) + 0.07f * sinf(3.0f * phase);
        v = env * tone;
      }
      chunk[i] = (int16_t)(VOICE_ACK_AMP * v);
    }
    f.write((uint8_t *)chunk, n * 2);
    written += n * 2;
    done += n;
  }
  f.close();
  finalize_wav_sizes(path, written, 1, MIC_I2S_SAMPLE_RATE);
  return written > 0;
}

// True while the listener's own chime is playing. The deadline is generous (the
// chime is ~139 ms) and loop() clears it as soon as playback ends; it only has
// to cover the gap between connecttoFS and audio.isRunning() turning true.
static inline bool voice_ack_playing() {
  return voiceAckUntil && (int32_t)(millis() - voiceAckUntil) < 0;
}

static void voice_ack(bool wake) {
  if (isPlaying || say_stream_active) {
    deckLog("%s", "[voice] ack skipped (reply playing)");
    return;
  }
  if (audio.isRunning()) {
    deckLog("%s", "[voice] ack skipped (speaker busy)");
    return;   // something else owns the speaker
  }
  if (!voice_ack_file(wake)) {
    deckLog("%s", "[voice] ack file failed");
    return;
  }
  voiceAckUntil = millis() + 2000;
  audio.setVolume(volumeLevel);
  audio.connecttoFS(*store, wake ? VOICE_ACK_WAKE_PATH : VOICE_ACK_PATH);
  audio.setVolume(volumeLevel);
  deckLog("%s", wake ? "[voice] wake chime" : "[voice] ack chime");
}

// The capture ring the watch draws while a capture is in flight: the answer that
// the listener heard you, since the deck's own screen may be on another room.
// Orange for the listener or a Com command; teal while the Rec button's memo is
// the capture, so a glance says whether the words go to the Guide or to Notes.
// Built on lv_layer_top() so a room rebuild never sweeps it away, and only ever
// touched from loop() (LVGL is not thread-safe; the listener sets voiceRecording
// and loop() draws).
#define VOICE_BORDER_CAPTURE 0xff8000   // hey jawn or Com: a command
#define VOICE_BORDER_NOTE    0x00b3b3   // Rec: a memo for Notes
static lv_obj_t *voice_border = nullptr;
static void voice_border_maker() {
  if (voice_border) { return; }
  voice_border = lv_obj_create(lv_layer_top());
  lv_obj_remove_flag(voice_border, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_remove_flag(voice_border, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_set_size(voice_border, LV_PCT(100), LV_PCT(100));
  lv_obj_set_pos(voice_border, 0, 0);
  lv_obj_set_style_bg_opa(voice_border, LV_OPA_TRANSP, LV_PART_MAIN);
  lv_obj_set_style_radius(voice_border, 0, LV_PART_MAIN);
  lv_obj_set_style_border_color(voice_border, lv_color_hex(VOICE_BORDER_CAPTURE), LV_PART_MAIN);
  lv_obj_set_style_border_width(voice_border, 6, LV_PART_MAIN);
  lv_obj_add_flag(voice_border, LV_OBJ_FLAG_HIDDEN);
}

// `note` recolors the ring teal for a Rec memo; the color is set on every call,
// not only when the ring appears, so a Rec -> Com hand-off recolors a ring that
// never went out between the two captures.
static void voice_border_show(bool on, bool note) {
  voice_border_maker();
  if (!voice_border) { return; }
  lv_obj_set_style_border_color(voice_border,
      lv_color_hex(note ? VOICE_BORDER_NOTE : VOICE_BORDER_CAPTURE), LV_PART_MAIN);
  if (on) {
    lv_obj_remove_flag(voice_border, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(voice_border);
  }
  else {
    lv_obj_add_flag(voice_border, LV_OBJ_FLAG_HIDDEN);
  }
}

// The Guide's answer, on the deck's own screen. The server sends the words as a
// {type:'say'} message (the sound follows as say_audio parts, not played here), so
// a request spoken to the deck is readable on it. Drawn on lv_layer_top() and
// hidden by loop() after SAY_TEXT_MS, the way the watch does it.
static void say_label_show(const String &t) {
  if (!say_label) {
    say_label = lv_label_create(lv_layer_top());
    lv_obj_set_width(say_label, LV_PCT(92));
    lv_label_set_long_mode(say_label, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_bg_opa(say_label, LV_OPA_80, LV_PART_MAIN);
    lv_obj_set_style_bg_color(say_label, lv_color_hex(0x101428), LV_PART_MAIN);
    lv_obj_set_style_text_color(say_label, lv_color_white(), LV_PART_MAIN);
    lv_obj_set_style_radius(say_label, 10, LV_PART_MAIN);
    lv_obj_set_style_pad_all(say_label, 8, LV_PART_MAIN);
    lv_obj_align(say_label, LV_ALIGN_TOP_MID, 0, 8);
    lv_obj_add_flag(say_label, LV_OBJ_FLAG_HIDDEN);
  }
  if (t.length()) {
    lv_label_set_text(say_label, t.c_str());
    lv_obj_remove_flag(say_label, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(say_label);
    say_shown_at = millis();
  }
  else {
    lv_obj_add_flag(say_label, LV_OBJ_FLAG_HIDDEN);
  }
}

// The Guide's spoken answer. The server streams the reply's PCM as
// {type:'say_audio', data:{seq,last,rate,total,audio}} parts (8 kHz mono s16 when
// ffmpeg resampled it, else the synthesizer's own rate). The parts go into a
// stream buffer as they arrive; a playback task drains it into the speaker, so
// the first words are heard before the last part lands. The Audio library has no
// raw-PCM input, so that task releases it (taking back I2S0) and rebuilds it
// afterwards; every other reader of `audio` checks say_stream_active first.
static int say_b64_val(char c) {
  if (c >= 'A' && c <= 'Z') { return c - 'A'; }
  if (c >= 'a' && c <= 'z') { return c - 'a' + 26; }
  if (c >= '0' && c <= '9') { return c - '0' + 52; }
  if (c == '+') { return 62; }
  if (c == '/') { return 63; }
  return -1;
}

static size_t say_b64_decode(const char *s, size_t n, uint8_t *out, size_t cap) {
  size_t o = 0;
  uint32_t acc = 0;
  int bits = 0;
  for (size_t i = 0; i < n && o < cap; i++) {
    int v = say_b64_val(s[i]);
    if (v < 0) { continue; }        // padding and whitespace
    acc = (acc << 6) | (uint32_t)v;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out[o++] = (uint8_t)((acc >> bits) & 0xff);
    }
  }
  return o;
}

// The reply's I2S output. The Audio object is gone while this is open, so this
// is the only writer on I2S0. Stereo 16-bit with the mono sample in both
// channels: the deck's amp may listen to either slot, and duplicating is cheaper
// than guessing which one it wants.
static i2s_chan_handle_t say_i2s = nullptr;

static bool say_i2s_open(uint32_t rate) {
  i2s_chan_config_t chan_cfg = I2S_CHANNEL_DEFAULT_CONFIG(SPK_I2S_PORT, I2S_ROLE_MASTER);
  // A chirp is a run of 12 ms symbols, and the renderer runs in loop() beside
  // LVGL, WiFi and the BLE bridge. A stall longer than the DMA queue is heard
  // as a skipped symbol, which shifts the rest of the frame by one: the old
  // 6 x 256-frame queue (32 ms) dropped the same symbol every few bursts. Eight
  // 512-frame descriptors hold 85 ms, so a UI flush or a radio pass no longer
  // cuts the burst.
  chan_cfg.dma_desc_num = 8;
  chan_cfg.dma_frame_num = 512;
  if (i2s_new_channel(&chan_cfg, &say_i2s, NULL) != ESP_OK) { say_i2s = nullptr; return false; }
  i2s_std_config_t cfg = {};
  cfg.clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(rate);
  cfg.slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_STEREO);
  cfg.gpio_cfg.mclk = I2S_GPIO_UNUSED;
  cfg.gpio_cfg.bclk = (gpio_num_t)BOARD_I2S_BCK;
  cfg.gpio_cfg.ws = (gpio_num_t)BOARD_I2S_WS;
  cfg.gpio_cfg.dout = (gpio_num_t)BOARD_I2S_DOUT;
  cfg.gpio_cfg.din = I2S_GPIO_UNUSED;
  esp_err_t err = i2s_channel_init_std_mode(say_i2s, &cfg);
  if (err == ESP_OK) { err = i2s_channel_enable(say_i2s); }
  if (err != ESP_OK) {
    i2s_channel_disable(say_i2s);
    i2s_del_channel(say_i2s);
    say_i2s = nullptr;
    return false;
  }
  return true;
}

static void say_i2s_close() {
  if (!say_i2s) { return; }
  i2s_channel_disable(say_i2s);
  i2s_del_channel(say_i2s);
  say_i2s = nullptr;
}

static void deck_audio_release() {
  if (!deck_audio_ready) { return; }
  audio.~Audio();
  deck_audio_ready = false;
}

static bool deck_audio_rebuild() {
  if (deck_audio_ready) { return true; }
  ::new (&audio) Audio();
  bool ok = audio.setPinout(BOARD_I2S_BCK, BOARD_I2S_WS, BOARD_I2S_DOUT);
  if (ok) {
    audio.setVolume(volumeLevel);
    deck_audio_ready = true;
  }
  else {
    deckLog("%s", "[say] Audio rebuild failed");
  }
  return ok;
}

static void say_playback_task(void *pv) {
  // The generation this task was started for. A seq-0 part bumps
  // say_stream_gen; a mismatch means a newer reply has taken over (the
  // producer in say_audio_add is waiting for say_playback_active to clear)
  // and this task must stop without touching the stream state it now owns.
  uint32_t my_gen = (uint32_t)(uintptr_t)pv;
  if (say_stream_gen != my_gen) {
    // Superseded before it even started: nothing was released or opened.
    deckLog("%s", "[say] superseded before starting; exiting");
    isPlaying = false;
    say_stream_started = false;
    say_playback_active = false;
    vTaskDelete(NULL);
  }
  uint32_t rate = say_stream_rate ? say_stream_rate : 8000;
  // Hold back until the cushion the first part named is in hand (or the sender
  // has sent everything): speaking too early is what made the watch stutter.
  uint32_t waited = millis();
  while (!say_stream_last && say_stream &&
         xStreamBufferBytesAvailable(say_stream) < say_stream_preload &&
         millis() - waited < 4000 && !say_stream_dead && say_stream_gen == my_gen) {
    vTaskDelay(pdMS_TO_TICKS(20));
  }
  uint32_t preload = say_stream ? xStreamBufferBytesAvailable(say_stream) : 0;
  if (say_stream_gen != my_gen) {
    // Interrupted during the cushion wait, before the Audio object was
    // touched: nothing to rebuild, and the new reply's state is the
    // producer's to reset.
    deckLog("[say] interrupted in preload (preload %u bytes)", (unsigned)preload);
    isPlaying = false;
    say_stream_started = false;
    say_playback_active = false;
    vTaskDelete(NULL);
  }
  // loop() owns every other audio call, so it takes the Audio object down at a
  // safe point; this task waits for that acknowledgement before touching I2S0.
  say_release_requested = true;
  uint32_t rwait = millis();
  while (!say_audio_released && millis() - rwait < 2500 && !say_stream_dead
         && say_stream_gen == my_gen) {
    vTaskDelay(pdMS_TO_TICKS(10));
  }
  if (!say_audio_released || say_stream_gen != my_gen) {
    bool superseded = (say_stream_gen != my_gen);
    if (superseded) {
      deckLog("%s", "[say] interrupted while awaiting Audio release");
      // loop() may already have taken the Audio object down for us: put it
      // back so the deck is not left audioless, then clear the release flags.
      if (say_audio_released || say_stream_active) { deck_audio_rebuild(); }
    } else {
      deckLog("[say] playback release timeout");
      say_stream_dead = true;
      if (say_stream) { xStreamBufferReset(say_stream); }
    }
    say_release_requested = false;
    say_audio_released = false;
    say_stream_active = false;
    isPlaying = false;
    say_stream_started = false;
    if (!superseded && voiceAwaitingReply) { voiceAwaitingReply = false; buttonMillis = millis(); }
    say_playback_active = false;   // last: the producer waits on this
    vTaskDelete(NULL);
  }
  uint32_t released = say_release_ms;
  uint32_t t0 = millis();
  bool opened = say_i2s_open(rate);
  uint32_t open_ms = millis() - t0;
  if (!opened) {
    bool superseded = (say_stream_gen != my_gen);
    deckLog("[say] i2s open failed rate=%u (release %u ms)", (unsigned)rate, (unsigned)released);
    deck_audio_rebuild();
    say_stream_active = false;
    say_audio_released = false;
    say_release_requested = false;
    isPlaying = false;
    say_stream_started = false;
    if (!superseded) {
      say_stream_dead = true;
      if (say_stream) { xStreamBufferReset(say_stream); }
      if (voiceAwaitingReply) { voiceAwaitingReply = false; buttonMillis = millis(); }
    }
    say_playback_active = false;   // last: the producer waits on this
    vTaskDelete(NULL);
  }
  uint8_t mono[512];
  uint8_t stereo[1024];
  uint32_t started = millis();
  uint32_t first_at = 0;
  uint32_t bytes = 0, underruns = 0, max_write = 0;
  bool starved = false;
  bool interrupted = false;
  bool stall_counted = false;   // this gap already raised the underrun count
  while (true) {
    // A newer reply (seq 0) superseded this one: stop at the next chunk.
    // say_audio_add (in loop()) is waiting for say_playback_active to clear.
    if (say_stream_gen != my_gen) { interrupted = true; break; }
    // The last part is empty by design: when it has arrived and the buffer is
    // drained, stop now instead of waiting out the stall timeout.
    if (say_stream_last && (!say_stream || xStreamBufferIsEmpty(say_stream))) {
      break;   // the answer has arrived and played
    }
    // Poll in short slices so interruption is prompt; the stall accounting
    // below keeps the old meaning (one underrun per >= SAY_STREAM_STALL_MS
    // gap, starved when nothing has landed for 6 s). An underrun does NOT
    // restart the preload cushion: playback carries on when the next part
    // lands.
    size_t n = say_stream ? xStreamBufferReceive(say_stream, mono, sizeof(mono), pdMS_TO_TICKS(50)) : 0;
    if (!n) {
      if (say_stream_last && (say_stream ? xStreamBufferIsEmpty(say_stream) : true)) {
        break;   // the answer has arrived and played
      }
      if (millis() - say_stream_at > 6000) { starved = true; break; }
      if (!stall_counted && millis() - say_stream_at >= SAY_STREAM_STALL_MS) {
        underruns++;
        stall_counted = true;
      }
      continue;
    }
    stall_counted = false;
    size_t frames = n / 2;
    int gain = volumeLevel;
    if (gain < 0) { gain = 0; }
    if (gain > 21) { gain = 21; }
    for (size_t i = 0; i < frames; i++) {
      int32_t s = ((int16_t)(((uint16_t)mono[i * 2 + 1] << 8) | mono[i * 2]));
      s = (s * gain) / 21;
      uint16_t u = (uint16_t)(int16_t)s;
      stereo[i * 4] = (uint8_t)(u & 0xff);
      stereo[i * 4 + 1] = (uint8_t)((u >> 8) & 0xff);
      stereo[i * 4 + 2] = stereo[i * 4];
      stereo[i * 4 + 3] = stereo[i * 4 + 1];
    }
    size_t out = frames * 4;
    size_t written = 0;
    uint32_t w0 = millis();
    esp_err_t err = i2s_channel_write(say_i2s, stereo, out, &written, pdMS_TO_TICKS(1000));
    uint32_t wms = millis() - w0;
    if (wms > max_write) { max_write = wms; }
    if (err != ESP_OK || written == 0) {
      deckLog("[say] i2s write stopped err=%d written=%u", (int)err, (unsigned)written);
      break;
    }
    if (!first_at) { first_at = millis(); }
    bytes += n;
  }
  say_i2s_close();
  deck_audio_rebuild();
  uint32_t spent = millis() - started;
  deckLog("[say] played %u bytes in %u ms%s (preload %u, first %u ms, underruns %u, max write %u ms, release %u, open %u)",
          (unsigned)bytes, (unsigned)spent, starved ? " starved" : (interrupted ? " interrupted" : ""),
          (unsigned)preload, (unsigned)(first_at ? first_at - started : 0),
          (unsigned)underruns, (unsigned)max_write, (unsigned)released, (unsigned)open_ms);
  bool superseded = (say_stream_gen != my_gen);
  if (!superseded) {
    // A superseded task leaves dead/reset alone: say_audio_add owns the
    // stream state for the new reply now.
    say_stream_dead = true;
    if (say_stream) { xStreamBufferReset(say_stream); }
  }
  say_stream_started = false;
  say_stream_active = false;
  say_audio_released = false;
  say_release_requested = false;
  isPlaying = false;
  if (!superseded && voiceAwaitingReply) { voiceAwaitingReply = false; buttonMillis = millis(); }
  say_playback_active = false;   // last: the producer waits on this
  vTaskDelete(NULL);
}

// Start the spoken answer: called from say_audio_add on the first part. loop()
// has already yielded for this turn, so the task lives where LVGL and the rest
// of the audio do.
static void say_stream_play() {
  if (isPlaying || isRecording) {
    // Cannot speak now (the person is recording, or another reply is already
    // playing): let the parts go instead of holding sound nobody will hear.
    say_stream_dead = true;
    if (say_stream) { xStreamBufferReset(say_stream); }
    return;
  }
  if (!say_stream) { return; }
  // A chime or a WiFi clip owns the speaker for a moment: stop it so the spoken
  // answer is not dropped just because a notification rang first.
  if (audio.isRunning()) { audio.stopSong(); }
  say_stream_dead = false;
  isPlaying = true;
  // Set before creation (say_audio_add's seq-0 wait keys off it) with the
  // generation as the task parameter, as on the watch.
  say_playback_active = true;
  // If the task cannot be created, isPlaying would stay set with nothing left
  // to clear it - and the listener stands aside for any playback, so voice
  // would go quietly deaf until the next reboot. Clear it here instead.
  if (xTaskCreatePinnedToCore(say_playback_task, "SayStream", 5120, (void *)(uintptr_t)say_stream_gen, 2, NULL, 1) != pdPASS) {
    deckLog("%s", "[say] playback task could not start");
    isPlaying = false;
    say_playback_active = false;
    say_stream_dead = true;
    if (say_stream) { xStreamBufferReset(say_stream); }
  }
}

static void say_audio_add(JSONVar d) {
  uint32_t rate = (uint32_t)(int)d["rate"];
  if (rate < 4000 || rate > 96000) { rate = 8000; }
  uint32_t total = (uint32_t)(int)d["total"];
  int seq = (int)d["seq"];
  bool last = ((int)d["last"]) != 0;
  uint32_t t0 = millis();
  if (seq <= 0) {
    // A new reply supersedes one already playing: bump the generation so
    // the playback task stops at its next poll (20-50 ms, and between I2S
    // writes), then wait -- bounded -- for it to close its channel, rebuild
    // the Audio object and clear say_playback_active before the buffer is
    // reset/grown for this reply below. Resetting under it (the old
    // behaviour) starved the old task for up to 6 s, and say_stream_play()
    // then marked this stream dead, dropping the new reply entirely. This
    // runs in loop(), so the wait also covers a task still awaiting the
    // Audio release that only loop() can grant: such a task sees the
    // generation change in its release wait and bails out on its own.
    say_stream_gen++;
    if (say_playback_active) {
      uint32_t w0 = millis();
      while (say_playback_active && millis() - w0 < 3000) {
        vTaskDelay(pdMS_TO_TICKS(10));
      }
      if (say_playback_active) {
        deckLog("%s", "[say] interruption timeout; new stream dropped");
        say_stream_dead = true;
        return;   // dead drops this and the following parts of this reply
      }
      deckLog("%s", "[say] previous reply interrupted by a new one");
    }
  }
  if (seq <= 0 || !say_stream) {
    size_t cap = total ? (size_t)total : 262144;
    if (cap < SAY_STREAM_MIN_BYTES) { cap = SAY_STREAM_MIN_BYTES; }
    if (cap > SAY_STREAM_MAX_BYTES) { cap = SAY_STREAM_MAX_BYTES; }
    // Keep the buffer between replies, but grow it when a longer answer asks
    // for more room than the last one did.
    if (say_stream && cap > say_stream_cap) {
      vStreamBufferDelete(say_stream);
      say_stream = nullptr;
      say_stream_cap = 0;
    }
    if (say_stream) {
      xStreamBufferReset(say_stream);
    }
    else {
      say_stream = xStreamBufferCreateWithCaps(cap, 128, MALLOC_CAP_SPIRAM);
      if (!say_stream) { say_stream = xStreamBufferCreate(cap, 128); }
      say_stream_cap = say_stream ? cap : 0;
      deckLog("[say] stream buffer %u bytes (total %u)%s", (unsigned)cap, (unsigned)total,
              say_stream ? "" : " allocation failed");
      if (!say_stream) { return; }
    }
    say_stream_last = false;
    say_stream_dead = false;
    say_stream_started = false;
    say_stream_rate = rate;
    // The sender names the cushion itself (`pre`, its 12000-byte floor), so
    // honour a numeric one instead of deriving two seconds from `total`.
    // Sanity bounds for a named value: 1000 bytes (~62 ms at 8 kHz) low, so a
    // bogus near-zero cannot start playback on almost nothing, and
    // SAY_PRELOAD_MAX (the existing ~2 s cushion bound the playback wait is
    // built around) high. Absent/invalid (an older sender) keeps the
    // total-based derivation unchanged.
    uint32_t pre = 0;
    if (d.hasOwnProperty("pre")) {
      int named = (int)d["pre"];
      if (named > 0) { pre = (uint32_t)named; }
    }
    if (pre) {
      if (pre < 1000) { pre = 1000; }
      if (pre > SAY_PRELOAD_MAX) { pre = SAY_PRELOAD_MAX; }
    }
    else {
      pre = total ? total : SAY_PRELOAD_MIN;
      if (pre < SAY_PRELOAD_MIN) { pre = SAY_PRELOAD_MIN; }
      if (pre > SAY_PRELOAD_MAX) { pre = SAY_PRELOAD_MAX; }
    }
    say_stream_preload = pre;
    say_stream_at = millis();
  }
  const char *a = (const char *)d["audio"];
  if (a && say_stream && !say_stream_dead) {
    // 512 bytes of PCM is the sender's part size; 768 covers its base64 and
    // leaves the decode a static buffer instead of an allocation per part.
    static uint8_t dec[768];
    size_t declen = say_b64_decode(a, strlen(a), dec, sizeof(dec));
    if (declen) {
      size_t sent = xStreamBufferSend(say_stream, dec, declen, 0);
      if (sent < declen) {
        deckLog("[say] part %d dropped %u of %u bytes (buffer full)",
                seq, (unsigned)(declen - sent), (unsigned)declen);
      }
      say_stream_at = millis();
    }
  }
  if (last) { say_stream_last = true; }
  uint32_t dt = millis() - t0;
  if (dt > 25) {
    deckLog("[say] part %d took %u ms (%u bytes, %u queued)", seq, (unsigned)dt,
            (unsigned)strlen(a ? a : ""),
            (unsigned)(say_stream ? xStreamBufferBytesAvailable(say_stream) : 0));
  }
  if (!say_stream_started) {
    say_stream_started = true;
    say_stream_play();
  }
}

// Fetch a WiFi reply WAV the server announced. The URL was handed over from
// loop() (the BLE message task) through sayFetchReq and is queued to the
// persistent worker below; loop() plays the file when it lands.
static void sayFetchWorker(void *pv) {
  (void)pv;
  for (;;) {
    String* req = nullptr;
    if (xQueueReceive(sayFetchQueue, &req, portMAX_DELAY) != pdTRUE || !req) { continue; }
    String url = *req;
    delete req;
    if (url.length()) {
      sayWifiReady = false;
      https_download(*store, url, "/jawn/reply.wav");
      File f = store->open("/jawn/reply.wav");
      if (f && f.size() > 44) { sayWifiReady = true; }
      if (f) { f.close(); }
      deckLog("[voice] WiFi audio %s", sayWifiReady ? "ready" : "fetch failed");
    }
    sayFetchRunning = false;
  }
}

// The panel's voice_trigger names the model to run; anything we have no model for
// ('off', or a phrase still to be trained) leaves the listener disarmed. A
// running listener is stopped so the model reloads on the way back up.
static void voice_trigger_apply() {
  bool on = voice_models_has(voice_trigger);
  // Only tear a running listener down when the model actually changes (or the
  // setting goes off): a Now Me that re-sends the same setting - the panel does
  // on every push - must not cut a capture in flight short.
  const char *want = on ? voice_trigger.c_str() : "off";
  if (voiceTaskAlive && strcmp(voice_mode_name ? voice_mode_name : "off", want) != 0) {
    voiceListening = false;
    uint32_t t0 = millis();
    while (voiceTaskAlive && millis() - t0 < 1000) { vTaskDelay(pdMS_TO_TICKS(20)); }
  }
  voiceCaptureEnabled = on;
  if (!on && voice_trigger.length() && voice_trigger != "off") {
    deckLog("[voice] no model for '%s'", voice_trigger.c_str());
  }
  deckLog("[voice] mode=%s", voice_trigger.c_str());
}

static void deckVoiceListenTask(void *pv);

// Arm the listener the setting asks for: it needs somewhere to send a clip (the
// bridge, wifi, or the radio loop() brings up for it).
static void deckVoiceListenStart() {
  if (voiceTaskAlive) { return; }
  if (!deviceConnected && WiFi.status() != WL_CONNECTED && !bt_enabled) {
    deckLog("%s", "[voice] no radio to ship a clip on; not listening");
    return;
  }
  voiceListening = true;
  xTaskCreatePinnedToCore(deckVoiceListenTask, "DeckVoice", 8192, NULL, 2, NULL, 1);
}

static void deckVoiceListenTask(void *pv) {
  (void)pv;
  voiceTaskAlive = true;
  int16_t *buf = (int16_t *)ps_malloc(MIC_TDM_BUFFER_BYTES);
  if (!buf) { buf = (int16_t *)malloc(MIC_TDM_BUFFER_BYTES); }
  // the whole utterance is held here and written to flash once, at the end: a
  // flash erase stalls the cpu with the cache off, and the i2s DMA overruns
  // while that happens (see micCaptureTask)
  uint32_t max_samples = (uint32_t)MIC_I2S_SAMPLE_RATE / 1000 * VOICE_MAX_MS;
  int16_t *stage = (int16_t *)ps_malloc((size_t)max_samples * 2);
  if (!buf || !stage) {
    deckLog("[voice] no buffer (i2s %d, psram %d)", buf ? 1 : 0, stage ? 1 : 0);
    if (buf) { free(buf); }
    if (stage) { free(stage); }
    voiceTaskAlive = false;
    vTaskDelete(NULL);
    return;
  }
  const int mono_slot = (mic_mono_slot >= 0 && mic_mono_slot < MIC_TDM_SLOTS) ? mic_mono_slot : 1;
  // the channel has been enabled since boot and nobody read it: drop what is
  // sitting in the DMA and start from now
  i2s_channel_disable(mic_rx_handle);
  i2s_channel_enable(mic_rx_handle);
  // the first frames after the flush are a loud transient: the microphone warming
  // up, not a word. Discard ~400 ms of it, the way the watch does, so the energy
  // gate (and the model) never read the power-on as speech.
  {
    uint32_t warm = millis();
    size_t g = 0;
    while (voiceListening && millis() - warm < 400) {
      i2s_channel_read(mic_rx_handle, buf, MIC_TDM_BUFFER_BYTES, &g, 50);
      vTaskDelay(pdMS_TO_TICKS(10));
    }
  }
  voice_dc_reset();   // the mic has just been flushed: prime the pedestal filter on it
  if (!voice_models_init(voice_trigger)) { deckLog("%s", "[voice] no voice model loaded"); }
  deckLog("[voice] listening: %s (slot %d) int=%u", voice_mode_name, mono_slot,
          (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
  // Build both chime files now, before any capture: a flash write while the
  // microphone is recording overruns the i2s DMA (see micCaptureTask), and the
  // first wake would otherwise write the opening chime mid-capture.
  voice_ack_file(false);
  voice_ack_file(true);

  static int16_t mono[MIC_TDM_FRAMES];
  while (voiceListening) {
    // The Guide's answer is about to be spoken: do not listen for it, or the
    // deck records its own speaker (setting isRecording) and say_audio_add
    // then refuses to play the reply. The hold ends in loop() when playback
    // finishes (or the reply times out).
    if (voiceAwaitingReply) {
      vTaskDelay(pdMS_TO_TICKS(100));
      continue;
    }
    if (isRecording || isPlaying || say_stream_active || (audio.isRunning() && !voice_ack_playing())) {
      // a manual record or playback owns the microphone: hold without reading,
      // so the two never slice the same DMA buffer. The listener's own beep is
      // the exception: it is on the speaker bus, and the wake word has already
      // been read, so the capture reads through it.
      vTaskDelay(pdMS_TO_TICKS(100));
      continue;
    }
    bool recording = false;
    bool aborted = false;   // cut short by a manual record / playback, or by the setting going off
    bool gave_up = false;   // a wake phrase with no command behind it
    bool wake_mode = (voice_mode_name && strcmp(voice_mode_name, "vad") != 0);
    int speech_run = 0;      // held-speech frames seen before a capture commits
    bool have_onset = false; // the first speech of this utterance stamps the clip
    uint32_t onset_ts = 0;
    uint32_t end_floor = 0;  // fixed when the capture commits
    uint32_t loud_ms = 0;    // the run above the floor, currently
    bool command_seen = false;
    uint32_t rec_ms = 0, silence_ms = 0, pcm_bytes = 0;

    while (voiceListening) {
      if (isRecording || isPlaying || say_stream_active || (audio.isRunning() && !voice_ack_playing())) { aborted = true; break; }
      size_t got = 0;
      if (i2s_channel_read(mic_rx_handle, buf, MIC_TDM_BUFFER_BYTES, &got, 100) != ESP_OK
          || got < MIC_TDM_SLOTS * 2) {
        vTaskDelay(pdMS_TO_TICKS(1));
        continue;
      }
      int frames = got / (MIC_TDM_SLOTS * 2);
      if (frames > MIC_TDM_FRAMES) { frames = MIC_TDM_FRAMES; }
      for (int i = 0; i < frames; i++) { mono[i] = buf[i * MIC_TDM_SLOTS + mono_slot]; }
      int n = frames;
      int16_t *s = mono;
      // the pedestal comes off first: the model's features and every level read
      // what is left
      voice_dc_block(s, n);
      bool speech = voice_active_frame(s, n);
      // The deck's own beep plays on the speaker bus while this loop keeps reading
      // (see the capture guard above: the listener reads through its own beep so a
      // command spoken over the chime's tail is heard). That is right for a capture
      // already in flight, but a not-yet-recording pass must not answer its own
      // chime: the ~139 ms, amp-6000 tone still clears the onset gate as surely as a word,
      // so left ungated it re-arms a capture that chimes again - the "prompt sound
      // several times" burst. So while a chime plays, a listening (not recording)
      // frame is neither speech nor room: drop the onset run and carry on.
      if (!recording && voice_ack_playing()) {
        speech_run = 0;
        voiceHeard = false;
        continue;
      }
      // the frame's own level, taken once: the room estimate and the
      // end-of-speech floor both read this same figure. 64-bit: a 512 sample
      // frame of loud speech squares past what int32 holds.
      int64_t sq = 0;
      for (int k = 0; k < n; k++) { sq += (int32_t)s[k] * (int32_t)s[k]; }
      uint32_t rms = (uint32_t)sqrtf((float)sq / (float)(n > 0 ? n : 1));
      // learn the room while nothing is captured, and never during one: a quieter
      // frame is the room and is taken at once, a louder one is climbed towards at
      // a capped pace, so a voice cannot drag the room estimate up with it
      if (!recording && !voice_ack_playing()) {
        if (!voice_ambient_rms || rms <= voice_ambient_rms) { voice_ambient_rms = rms; }
        else {
          uint32_t step = (rms - voice_ambient_rms) / 8;
          if (step > VOICE_AMBIENT_RISE) { step = VOICE_AMBIENT_RISE; }
          voice_ambient_rms += step;
        }
        // once a second, say what the microphone and the model are reading, so a
        // quiet or wedged voice path is visible over USB without speaking
        static uint32_t vdbg_at = 0, vdbg_frames = 0, vdbg_peak = 0;
        if (voice_dbg_peak > vdbg_peak) { vdbg_peak = voice_dbg_peak; }
        vdbg_frames++;
        if (millis() - vdbg_at >= 1000) {
          deckLog("[vdbg] frames=%u rms=%u ambient=%u efloor=%u peak=%u fires=%u",
                  (unsigned)vdbg_frames, (unsigned)rms, (unsigned)voice_ambient_rms,
                  (unsigned)voice_end_floor(), (unsigned)vdbg_peak, (unsigned)voice_dbg_fires);
          vdbg_at = millis(); vdbg_frames = 0; vdbg_peak = 0;
          voice_dbg_peak = 0; voice_dbg_fires = 0;
        }
      }
      if (!recording) {
        // a single loud frame is not a word: hold the speech for a short run
        // before committing, so the listener answers speech, not the room
        if (!speech) { speech_run = 0; voiceHeard = false; continue; }
        // the clip's timestamp is when the utterance STARTED - the wake word,
        // not the command after a pause - so stamp the first speech frame and keep it
        if (!have_onset) { have_onset = true; onset_ts = (uint32_t)rightNow(); voiceHeard = true; }
        if (++speech_run < VOICE_ONSET_FRAMES) { continue; }
        // A wake word asks the house first: another listener that is closer or
        // already focused gets the room and this one stays armed and silent.
        if (wake_mode) {
          float snr = (float)rms / (float)(voice_ambient_rms ? voice_ambient_rms : 1);
          int claim = deck_voice_claim(rightNow(), voice_dbg_peak, snr);
          if (claim == 0) {
            deckLog("%s", "[voice] wake yielded to another listener");
            speech_run = 0;
            voiceHeard = false;
            have_onset = false;
            onset_ts = 0;
            continue;
          }
        }
        if (!create_wav_header_on_flash(VOICE_CAPTURE_PATH, MIC_I2S_SAMPLE_RATE, MIC_I2S_BITS_PER_SAMPLE, 1)) { break; }
        recording = true;
        rec_ms = 0;
        silence_ms = 0;
        pcm_bytes = 0;
        deck_voice_ts = have_onset ? (long)onset_ts : rightNow();
        end_floor = voice_end_floor();
        voiceRecording = true;   // loop() holds the screen awake and rings the border
        // answer the wake word at once: A5 then E6, the reverse of the closing pair
        if (wake_mode) { voice_ack(true); }
        deckLog("[voice] speech (%s), recording", voice_mode_name);
      }
      // keep the frame (16 kHz mono); the compressor folds it to 8 kHz when it ships
      uint32_t room = max_samples - pcm_bytes / 2;
      int m = ((uint32_t)n < room) ? n : (int)room;
      for (int i = 0; i < m; i++) { stage[pcm_bytes / 2 + i] = s[i]; }
      pcm_bytes += (uint32_t)m * 2;
      // end of speech. A wake-word model speaks only for its phrase, so its
      // output cannot be the silence detector once the capture has started - a
      // command would end about a second after "hey jawn" with nothing in it. A
      // wake capture therefore ends on the frame's energy; a VAD capture keeps
      // using the model, which is speech for as long as the person speaks. The
      // phrase and the command are two bursts with a pause between them, so a
      // short first burst does not end the capture: it arms a window for the command.
      bool quiet = speech;
      if (wake_mode) {
        bool loud = (rms >= end_floor);
        if (loud) {
          if (!loud_ms && silence_ms >= VOICE_GAP_MS) { command_seen = true; }
          loud_ms += VOICE_FRAME_MS;
        }
        else {
          if (loud_ms >= VOICE_COMMAND_MS) { command_seen = true; }
          loud_ms = 0;
        }
        quiet = !loud;
      }
      rec_ms += VOICE_FRAME_MS;
      silence_ms = quiet ? silence_ms + VOICE_FRAME_MS : 0;
      if (silence_ms >= VOICE_SILENCE_MS && rec_ms >= VOICE_MIN_MS) {
        // a wake capture the command never reached waits the lead window out, so
        // a pause after the phrase is not mistaken for the end of one
        if (!wake_mode || command_seen) { break; }
        if (silence_ms >= VOICE_LEAD_MS) { gave_up = true; break; }
      }
      if (rec_ms >= VOICE_MAX_MS) { break; }
    }
    if (!voiceListening) { aborted = true; }
    if (recording && !aborted && !gave_up && pcm_bytes > 0) {
      File f = store->open(VOICE_CAPTURE_PATH, FILE_APPEND);
      if (f) {
        uint8_t *p = (uint8_t *)stage;
        uint32_t remaining = pcm_bytes;
        while (remaining > 0) {
          size_t chunk = remaining > 32768 ? 32768 : remaining;
          f.write(p, chunk);
          p += chunk;
          remaining -= (uint32_t)chunk;
        }
        f.close();
        finalize_wav_sizes(VOICE_CAPTURE_PATH, pcm_bytes, 1, MIC_I2S_SAMPLE_RATE);
        // listening has finished: acknowledge with the high-then-low chime
        if (wake_mode) { voice_ack(false); }
        deckLog("[voice] clip %u bytes ts=%ld -> bridge", (unsigned)pcm_bytes, (long)deck_voice_ts);
        // Compact and ship with the ack retry (jt_14): the clip is held and
        // re-sent (WiFi POST or BLE, whichever is up that round) until the
        // house's voice_recv matches or the 45 s cap runs out, instead of
        // one attempt that a single dropped frame silently loses.
        if (!deck_voice_ship_retried(VOICE_CAPTURE_PATH, deck_voice_ts, voice_mode_name)) {
          deckLog("%s", "[voice] clip NOT shipped (no ack in 45 s / replaced)");
        }
        else {
          // hold the screen on until the Guide answers
          voiceAwaitingSince = millis();
          voiceAwaitingReply = true;
        }
      }
    }
    else if (recording) {
      // a clip cut short by a manual record, or a wake phrase with no command
      // behind it, is dropped rather than shipped: a near-silent clip is what the
      // transcribers turn into a stock phrase, and the guide then answers nobody
      // -- but the listening still finished, so still give the chime (unless the
      // microphone was taken away mid-capture)
      if (!aborted && wake_mode) { voice_ack(false); }
      deckLog("[voice] clip dropped (%s)", aborted ? "mic taken" : "no command");
    }
    // the clip is written and away (or dropped): the screen may time out again
    voiceRecording = false;
    voiceHeard = false;
    if (!voiceCaptureEnabled) { break; }
    vTaskDelay(1);
  }
  free(stage);
  free(buf);
  voiceRecording = false;
  voiceHeard = false;
  voiceTaskAlive = false;
  deckLog("%s", "[voice] listener end");
  vTaskDelete(NULL);
}

// A bench tone for the chirp work: write a sine straight to the speaker's I2S
// channel at any rate the codec will take, with no WAV and no SD card. It takes
// the speaker away from the Audio object for the burst and puts it back after,
// so the normal reply path is unchanged.
static void chirp_tone(float freq, uint32_t ms, uint32_t rate) {
  if (isRecording || isPlaying || say_stream_active || say_i2s) {
    Serial.println("JAWNTONE busy");
    return;
  }
  if (rate < 8000 || rate > 96000 || freq < 100.0f || freq > (float)rate / 2.0f - 100.0f) {
    Serial.println("JAWNTONE bad freq/rate");
    return;
  }
  const bool had_audio = deck_audio_ready;
  if (had_audio) { deck_audio_release(); }
  if (!say_i2s_open(rate)) {
    Serial.println("JAWNTONE open failed");
    if (had_audio) { deck_audio_rebuild(); }
    return;
  }
  isPlaying = true;
  int16_t buf[512 * 2];
  const uint32_t total = (uint32_t)(((uint64_t)rate * ms) / 1000);
  uint32_t done = 0;
  const float amp = 9000.0f;
  while (done < total) {
    uint32_t n = total - done;
    if (n > 512) { n = 512; }
    for (uint32_t i = 0; i < n; i++) {
      float t = (float)(done + i) / (float)rate;
      int16_t s = (int16_t)(amp * sinf(2.0f * 3.14159265f * freq * t));
      buf[i * 2] = s;
      buf[i * 2 + 1] = s;
    }
    size_t written = 0;
    i2s_channel_write(say_i2s, buf, n * 4, &written, portMAX_DELAY);
    done += n;
  }
  say_i2s_close();
  isPlaying = false;
  if (had_audio) { deck_audio_rebuild(); }
  Serial.printf("JAWNTONE %.0f Hz %u ms at %u Hz\n", freq, (unsigned)ms, (unsigned)rate);
}

// The chirp link's player: a raw PCM or WAV from the console, straight to the
// voice I2S at 48 kHz. The music player's WAV path resamples and would shift
// the tones off the chirp's bins; this is the same path chirp_tone uses.
static void chirp_play_pcm(const char *path, uint32_t rate) {
  if (isRecording || isPlaying || say_stream_active || say_i2s) {
    Serial.println("JAWNPLAY busy");
    return;
  }
  File f = store->open(path);
  if (!f) {
    Serial.println("JAWNPLAY no file");
    return;
  }
  uint8_t hdr[44];
  size_t h = f.read(hdr, sizeof(hdr));
  if (!(h == sizeof(hdr) && memcmp(hdr, "RIFF", 4) == 0)) {
    f.seek(0);
  }
  const bool had_audio = deck_audio_ready;
  if (had_audio) { deck_audio_release(); }
  if (!say_i2s_open(rate)) {
    Serial.println("JAWNPLAY open failed");
    f.close();
    if (had_audio) { deck_audio_rebuild(); }
    return;
  }
  isPlaying = true;
  static int16_t in[512];
  static int16_t out[512 * 2];
  size_t frames = 0;
  while (true) {
    size_t got = f.read((uint8_t *)in, sizeof(in));
    if (!got) { break; }
    size_t n = got / 2;
    for (size_t i = 0; i < n; i++) {
      out[i * 2] = in[i];
      out[i * 2 + 1] = in[i];
    }
    size_t written = 0;
    i2s_channel_write(say_i2s, out, n * 4, &written, portMAX_DELAY);
    frames += n;
  }
  f.close();
  say_i2s_close();
  isPlaying = false;
  if (had_audio) { deck_audio_rebuild(); }
  Serial.printf("JAWNPLAY %s done %u frames\n", path, (unsigned)frames);
}

// The chirp sender proper. The house packs the frame and picks a tone per
// symbol (two bits each); all that crosses the console is one hex digit per
// symbol. Rendering here keeps each endpoint on its own clock and avoids the
// base64 upload, which the deck's tiny USB receive buffer truncates around a
// kilobyte. Same 48 kHz voice path, same two millisecond fade as chirp_tone, so
// the listener sees exactly the burst it would have decoded from the host PCM.
static void chirpSymbols(uint32_t tone_ms, uint32_t gap_ms, const String &hex) {
  if (isRecording || isPlaying || say_stream_active || say_i2s) {
    Serial.println("JAWNSYMS busy");
    return;
  }
  if (tone_ms < 4 || tone_ms > 100 || gap_ms > 100 || hex.length() == 0 || hex.length() > 512) {
    Serial.println("JAWNSYMS ERR tone_ms gap_ms hex");
    return;
  }
  for (size_t k = 0; k < hex.length(); k++) {
    char c = hex[k];
    if (c < '0' || c > '3') {
      Serial.println("JAWNSYMS ERR symbol not 0-3");
      return;
    }
  }
  static const float tones[4] = { 18500.0f, 19000.0f, 19500.0f, 20000.0f };
  const bool had_audio = deck_audio_ready;
  if (had_audio) { deck_audio_release(); }
  if (!say_i2s_open(48000)) {
    Serial.println("JAWNSYMS open failed");
    if (had_audio) { deck_audio_rebuild(); }
    return;
  }
  isPlaying = true;
  const uint32_t rate = 48000;
  const uint32_t tone_n = rate * tone_ms / 1000;
  const uint32_t gap_n = rate * gap_ms / 1000;
  const uint32_t edge = rate / 500;  // 2 ms fade at each end
  static int16_t buf[256 * 2];
  static int16_t silence[256 * 2];
  for (size_t k = 0; k < hex.length(); k++) {
    uint32_t done = 0;
    const float freq = tones[hex[k] - '0'];
    while (done < tone_n) {
      uint32_t n = tone_n - done;
      if (n > 256) { n = 256; }
      for (uint32_t i = 0; i < n; i++) {
        uint32_t pos = done + i;
        float env = 1.0f;
        if (edge > 0 && pos < edge) { env = (float)pos / (float)edge; }
        else if (edge > 0 && tone_n - 1 - pos < edge) { env = (float)(tone_n - 1 - pos) / (float)edge; }
        int16_t s = (int16_t)(9000.0f * env * sinf(2.0f * 3.14159265f * freq * (float)pos / (float)rate));
        buf[i * 2] = s;
        buf[i * 2 + 1] = s;
      }
      size_t written = 0;
      i2s_channel_write(say_i2s, buf, n * 4, &written, portMAX_DELAY);
      done += n;
    }
    done = 0;
    while (done < gap_n) {
      uint32_t n = gap_n - done;
      if (n > 256) { n = 256; }
      size_t written = 0;
      i2s_channel_write(say_i2s, silence, n * 4, &written, portMAX_DELAY);
      done += n;
    }
  }
  // The last symbols are still in the DMA when the loop ends. Disabling the
  // channel now would eat the tail of the frame (the last byte, which carries
  // the tag), so let the queue play out first: the descriptors now hold 85 ms.
  delay(120);
  say_i2s_close();
  isPlaying = false;
  if (had_audio) { deck_audio_rebuild(); }
  Serial.printf("JAWNSYMS %u symbols done\n", (unsigned)hex.length());
}
