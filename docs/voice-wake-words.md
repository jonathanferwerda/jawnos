# Voice & wake words (watch, deck, and later Pico)

On-device, hands-free voice for JawnOS: the watch/deck detect speech (and a wake
word), capture a clip, and ship it over BLE/WiFi to the server, where whisper
transcribes it and `subs::voice_command_parse` decides command vs. note. This
file records the runtime pieces and the plan, so it can be picked up later.

## The big finding (do not re-do this work)

The **ESP32 Arduino core (3.3.12) already bundles the runtime, prebuilt for the
S3** — nothing needs porting or vendoring:

- `esp-tflite-micro` — interpreter + kernels, as a prebuilt `.a` with headers:
  `~/jawnos-fw/data/packages/esp32/tools/esp32s3-libs/<ver>/lib/libespressif__esp-tflite-micro.a`
  and headers under `.../include/espressif__esp-tflite-micro/`. Include
  `tensorflow/lite/micro/...` and it links (verified by compiling a test sketch
  for `esp32:esp32:twatchs3`).
- `esp-sr` — Espressif's Speech Recognition, also prebuilt: `esp_vad` (VAD),
  `esp_wn_iface`/WakeNet (stock wake words), MultiNet, the audio front-end, and
  the model data `.../esp32s3-libs/<ver>/esp_sr/srmodels.bin`. This is where the
  T-Deck's `#include <esp_vad.h>` comes from.

So the "port TFLite-Micro to the watch" task is a **wiring** job, not a build job.

## Path chosen: microWakeWord (custom words)

Only microWakeWord trains *custom* phrases ("hey jawn", …). WakeNet only has
Espressif's fixed words (alexa, hilexin, xiaoaitongxue). Pieces:

| Piece | Where |
| --- | --- |
| Interpreter + kernels | bundled in the core (above) |
| 40-feature audio front-end (the "microfrontend") | upstream `tensorflow/tflite-micro`, `tensorflow/lite/experimental/microfrontend/lib/` (Espressif's fork trimmed it). Fetched via a sparse checkout. |
| Models | `vad.tflite` etc. from `esphome/micro-wake-word-models` (v2); custom models trained with `kahrendt/microWakeWord` |

**Front-end settings must match training exactly:** 16 kHz, 30 ms window, 10 ms
step, 40 channels, PCAN on, 125–7500 Hz, `out_type` uint16. Feed **160 samples
(10 ms)** at a time. (Source of truth: `microwakeword/audio/audio_utils.py`.)

## Wake phrases (target list)

`hey jawn`, `sup jawn`, `jawnski`, `sup ya hoser` (and `jawn do`) —
multi-syllable and distinctive, which train reliably and false-fire less than a
lone "Jawn". **Each phrase is its own `.tflite`** (one training run each, ~a day
on Colab); the firmware holds a **list of models** (`voice_words[]` in
`jw/voice_models.h`) so adding a phrase later is a file drop. `hey jawn` and
`jawn do` are trained; `sup jawn`, `jawnski`, `sup ya hoser` are still to do.

## Setting plumbing (already built)

`operator_door.__specs.voice_trigger` on a watch/deck, values `off` / `vad` /
`<phrase>`. The Embedded panel writes it and pushes a fresh Now Me
(`templates/embedded/embedded.html.ep` + `public/js/manager/embedded.js`);
`now_me` carries it to the device in the payload. Firmware maps it onto the
capture listener (`voice_trigger_apply()` in `jw/jw.ino`).

## Boards

- `jw/` — T-Watch S3 (I2S mic already at 16 kHz mono). Neural VAD + two wake words.
- `jt/` — T-Deck (ESP32-S3, ES7210 mic, **already uses `esp_vad`**, more
  flash/PSRAM + SD). VAD design is largely there; needs the wake word.
- Runtime wiring is chip-level, so a shared library under
  `~/jawnos-fw/watch-libs/` serves both.

## T-Deck parity (required)

The deck has **fallen behind the watch** and must be brought to the same feature set.
The panel already offers a `voice_trigger` for a deck, but on the deck it currently
arms nothing. This is the second half of the voice work and it is the *easier* of the
two: an ESP32-S3 with the **ES7210 mic already streaming 16 kHz**, `esp_vad` already
initialised, more flash/PSRAM, and an SD card.

**Reuse, do not reinvent.** All of this is chip-level and compiles for the deck as-is:

- `jw/voice_models.h` and the model headers (`vad`, `hey_jawn`, `jawn_do`) — the whole
  table-driven listener.
- The `jawn_micro_features` front-end in `~/jawnos-fw/watch-libs/`.

Only the *mic feed* differs: the deck's ES7210 arrives as one TDM frame of four slots,
so MIC1 (the first) is the mono track the front-end wants.

**Checklist — the watch behaviours the deck's parity work covers:**

1. **microWakeWord listener.** Replace the deck's `esp_vad`-only capture with the
   model table (`voice_words[]`), one model at a time, tensor arena in PSRAM.
2. **`voice_trigger` plumbing.** `voice_trigger_apply()` arming on
   `voice_models_has()`, driven by the panel's `now_me` push (and the BLE path the
   watch already uses).
3. **Automatic capture.** A task that captures on wake / any speech, ships, and keeps
   listening. The deck's listener is `jt_15`; the room row's Rec/Com holds are the
   manual path.
4. **Clip compaction + ship.** IMA ADPCM WAV (~4:1, ffmpeg reads it as-is) over
   **WiFi-first, BLE fallback**, tagged with the *active* model (`voice_mode_name`),
   stamped at **utterance onset** (`onset_ts`). Inflate the deflate'd payload in a task
   with the ROM miniz — never in the BLE callback.
5. **Acks + feedback.** `voice_recv` / `voice_done`, the on-screen listening border,
   and the keep-the-screen-awake-while-capturing rule.
6. **Serial tools.** `voicedbg on`, `vtrig <mode>`, `voice` — same names as the watch.
7. **WiFi creds over BLE.** The `type:"wifi"` push the Embedded panel already sends.

**Check early:** the ES7210's **channel routing / gain** (MIC1 of four, 37.5 dB — that
is already its maximum) has to match what the watch's mono mic gives the model, and the
deck's larger buffers may want the same `loop2` split for inflate and capture.

## Pico 2 W (later, different ecosystem)

RP2350 — **not** ESP32, so none of the bundled Espressif libs apply. The
*approach* ports: build TFLite-Micro + the microfrontend with the **Pico SDK**,
use microWakeWord's own `vad.tflite` (no `esp-sr`), and add an external **I2S
mic** (the Pico has none). The trained `.tflite` models are identical across
watch, deck, laptop, and Pico.

## Status

- **VAD and two custom wake words are in the watch firmware.** `jw/voice_models.h`
  is table-driven (`voice_words[]`): one row per voice, holding its `.tflite` bytes
  and its `probability_cutoff`. `voice_models_init()` loads whichever row the
  setting asks for (one at a time) over the shared `micro_features` front-end;
  tensor arenas are in PSRAM. Adding a phrase is a file drop (train, run
  `.shots/tflite_to_header.py`, add an include and a row).
- **`voice_active_frame()` reports a state, not a self-clearing one-shot.** It
  used to clear its sliding window on every hit (a "cool off" to avoid a double
  detect), but the listener counts consecutive speech frames before it commits a
  capture, so that count reset every time and *no capture ever committed* - the
  VAD read speech (peak 255) yet nothing recorded, so no clip and no orange ring.
  It now returns "is there speech now?". Debug the path over serial with
  `voicedbg on` (prints `frames/maxamp/peak/fires/stride` once a second).
- **`hey_jawn`** is embedded as `jw/hey_jawn_model.h` (62 KB, trained on Colab).
  **`jawn_do` is still the placeholder in the tree** (same bytes as hey_jawn
  under another name, md5 `a3da6184…`): a real phrase was trained on Colab in
  Dec 2026 (62,536 bytes, md5 `4279129477c67e5eaf63db8729fdbc9b`) but test-fired
  badly and was **not wired in** — see the findings below. The notebook is
  `docs/jawn_do_colab.ipynb` (`target_word = 'jawn do'`, export
  `jawn_do.tflite`); verify *model bytes* by md5, never the whole header
  (comment/array name always differ — that is how the copy slipped through).

  **Dec 2026 Colab run — what broke and what we changed** (the notebook cells
  now carry these fixes; details in its run notes):

  - HF `datasets` now returns torchcodec decoder objects for audio, so the
    old `row['audio']['path'/'array']` access dies with
    `'torchcodec.decoders.AudioDecoder' object is not subscriptable`. Cell 6
    decodes via a helper handling both dicts and `get_all_samples()`
    (channels-first), and reads local AudioSet/FMA files directly.
  - The AudioSet `bal_train09.tar` is gone upstream; `agkphysics/AudioSet`
    is now parquet shards (`data/bal_train/09.parquet` = the old shard:
    500 clips, 692,591,080 bytes). MIT RIRs (270) and FMA (210) unchanged.
  - Cell 7 imports need `sys.path.insert(0, abspath("microWakeWord"))` (the
    editable install is not always importable in the kernel) and
    `audiomentations==0.42.0`: piper-sample-generator pins 0.33.0, which
    lacks `AddColorNoise`/`GainTransition`, and ≤0.41 requires Python <3.13
    (0.42.0 is the first 3.13 release; its signatures match microWakeWord's
    calls). Upgrading mid-kernel also needs every `audiomentations*` module
    purged from `sys.modules` first, or the reload mixes 0.33/0.42 submodules.
  - **Validation OOMs a 12 GB free runtime at the first eval (step 500), every
    time.** `validate_nonstreaming` loads the whole validation set via
    `get_data` (~116,022 spectrograms = a 3,786,958,080-byte float32 array),
    then copies it again for `np.array(...)` and again for shuffle indexing;
    the process is killed during that pass (log stops right after the
    `cpu_allocator` allocation warning, no traceback). In the foreground a
    `!python …` cell still shows green and the kill presents as `^C` —
    green never means trained; verify the `.tflite` artifact.
  - Workarounds that got a file produced: `eval_step_interval = 10000`
    (validation deferred to the final step), training launched detached in
    the background (`start_new_session`, log file, poll — foreground runs
    died at the step-500 validation), then export-only from
    `last_weights.weights.h5` (`--train 0 --use_weights last_weights`) when
    the final validation OOMed after step 10,000. Train-batch metrics looked
    perfect (100% by step ~600, loss ~0 by 10,000).
  - **Why that model was rejected:** it skipped `best_weights` selection
    (average viable recall vs ambient false-accepts), and the final weights
    false-fire everywhere. Desktop-gate test (synthesized Piper speech,
    cutoff 0.55): libritts "jawn do" WAKE maxPROB 255 mean 92.5, libritts
    "hey jawn" WAKE 255 mean 77.4, control sentence WAKE 251 mean 13.8,
    john "jawn do" WAKE, john "hey jawn" WAKE; at cutoff 0.99 it still woke
    on "hey jawn" in both voices (control did not). The partial Colab ROC
    agreed (AUC 0.623; cutoff 0.99: false-reject 4.7%, 1.125 false
    accepts/hour, sweep died at cutoff 0.96). By contrast the hey_jawn gate
    on the same audio fired only on "hey jawn" (maxPROB 73 on the rest).

  **Next jawn_do run — requirements before wiring anything in:**

  1. Keep validation: the notebook now carries the chunked-validation patch
     as cell 9b (run it before the training cell). It rewrites the cloned
     microWakeWord's `validate_nonstreaming` and `tflite_streaming_model_roc`
     to stream each provider's `get_feature_generator` in ~512-spectrogram
     batches through `model.evaluate` with `reset_metrics` suppressed —
     the Keras tp/fp/tn/fn threshold metrics accumulate across calls, as
     the existing ambient hack relies on — instead of materialising whole
     float32 sets. It asserts the exact upstream text it replaces (fails
     loudly if microWakeWord drifts), is idempotent, and was verified
     locally against a fresh clone (compiles; fake-model test confirms
     batched counts and ambient accumulation) but is **not yet
     Colab-proven**. Cell 9 again sets `eval_step_interval = 500` so
     `best_weights` selection runs. A high-RAM runtime (Kaggle ~30 GB,
     Colab Pro high-RAM) remains the alternative if the patch cannot apply.
  2. Prefer the background/detached launch with a log file either way;
     verify artifacts (`best_weights.weights.h5`, the streaming
     `.tflite`), not cell colour.
  3. Acceptance-test the exported model through `desktop/wakeword` before
     generating any header: it must fire on "jawn do" (both training and
     unseen voices) and *not* fire on "hey jawn" or plain control speech at
     the chosen cutoff, with a completed ROC to pick that cutoff.
  4. Only then generate `jw/jawn_do_model.h` (and `jt/jawn_do_model.h` for
     the deck, which has no jawn_do row yet) in the usual format (16 bytes
     per line, `*_model_len` trailer), check the array md5 against the
     `.tflite`, and rebuild firmware + desktop gate.
- **A wake-word capture ends on frame energy, not on the model.** The model only
  speaks for its phrase, so using its output as the silence detector ended every
  command ~900 ms after "hey jawn" (the clip carried the wake word and nothing
  else, and the server heard a blank/fragmentary transcript). While recording a
  wake-word capture, `voiceListenTask` now ends on `VOICE_WAKE_RMS_FLOOR` instead;
  a VAD capture still uses the model.
- **The Embedded panel's voice select now arms the wake words too.**
  `voice_trigger_apply()` in `jw/jw.ino` asks `voice_models_has()` (true for `vad`
  and any phrase with a model), so picking a phrase in the panel starts the
  listener instead of disarming it as it did before the runtime landed.
- `micro_features` (the front-end) lives in `~/jawnos-fw/watch-libs/`, built by
  `.shots/micro_features_vendor.sh`.
- The interpreter is the ESP32 core's bundled `esp-tflite-micro`; nothing is
  vendored for it.
- The panel can't always push the setting over BLE (the phone usually owns the
  link), so the console has `vtrig hey_jawn` / `vtrig jawn_do` / `vtrig vad` /
  `vtrig off` for tuning. Two more console commands help testing with no hand on
  the watch: `awake` rebases the screen timeout (a tilt-sim raise only holds the
  screen ~5 s), and `heapfast <secs>` samples the DMA heap from a core-0 task
  while a sequence runs.
- **The payload path carries binary safely now, and the wake word persists.** The
  compressed daemon->watch payload is binary, but the BLE write callback built its
  chunk with `String(getValue().c_str())`, which stops at the first NUL -- every
  compressed part was truncated, so the inflate failed (`[ble] inflate failed`) and
  the big pushes (the room, the Now Me that carries `voice_trigger`) never applied.
  The callback copies the full length now. And `tinfl_decompress_mem_to_mem` keeps
  a ~10.5 KB `tinfl_decompressor` on the stack, so `loop2` went from 12 KB to 20 KB
  (its headroom during an inflate went from ~0.4 KB to ~8 KB). The chosen phrase is
  also saved in `config.json` (`voice_trigger`), so it no longer reverts to the VAD
  on every reboot.
- **The voice model's arenas live in PSRAM, so they stop starving the LCD.** The
  resource-variable arena is 8 KB per `voice_slots[]` row (three rows, one model
  active) -- ~24 KB of internal `.bss`. Once the room payloads started applying,
  that was enough to push the LCD's SPI DMA bounce (`max_transfer_sz`, 24 rows =
  11520 bytes) past the largest free internal block: `spi_master` could not
  allocate the bounce, draws failed, and the screen kept stale room pixels while
  taps appeared dead. The arena is `ps_malloc`'d with the tensor arena now, and the
  48 KB inflate scratch is PSRAM too; internal heap went ~39 KB -> ~64 KB and the
  DMA errors stopped.
- **`jawn_features_init` populates once.** Every listener arm called it, and each
  call ran `FrontendPopulateState` again -- which mallocs the window, filterbank,
  FFT and noise-reduction buffers -- without freeing the old ones. That leaked
  ~11.7 KB of internal RAM per screen wake (the same wake sequence with the
  listener off was perfectly flat), enough that a walk's wrist raises drained the
  heap into aborts. Populate now returns early once ready (`if (g_ready) { return
  true; }`); a three-wake probe holds one int figure the whole way. The vendor tree
  is not a repo: `jw/patches/microfeatures-populate-once.patch`.

## Multi-device arbitration ("I got this")

When several listeners hear the same wake phrase, only one owns the room's
microphone. The manager is the referee (`lib/JawnOS/Domain/VoiceClaim.pm`,
`POST /manager/sound/wake/claim` and the board route
`POST /watch/voice/claim`):

- The watch and deck ask for a lease at wake onset, before their chime and capture;
  the desktop starts its capture and listening ring at once, with the claim behind
  it. The manager holds a short claim window (220 ms by default) so a slower link
  still arrives, then ranks the claims: explicit action, the device's own
  preference (Sound -> Voice: Prefer this device, Automatic, or Avoid this
  device), focused page/companion, acoustic closeness (wake confidence plus mic
  SNR above the learned room floor), capability (desktop > deck/phone > watch),
  earliest onset, then device id. The preference rides the claim as
  `preference=auto|prefer|avoid`; automatic is the default.
- The winner gets `decision: go`; the others get `decision: yield` and stay
  armed without a chime, ring, record or upload. The desktop drops its optimistic
  capture, puts the volume back and clears the listening ring on a yield. A lease
  lives 30 s and renews with the holder's own claims, so a follow-up turn stays on
  the same device. An explicit claim (the phone's tap to listen) takes the room
  from a passive wake.
- The claim state is a locked JSON file under the machine's state dir; when the
  house has a `sync_hub`, a machine forwards the claim to the hub over the
  signed peer rail so one arbiter sees every manager. If the hub is unreachable
  the claim falls back locally.
- A device that cannot claim proceeds optimistically; `voice_ingest`'s group
  guard drops a second device's clip arriving within 5 s of the first and acks
  it so the loser drops its copy. `/manager/sound/wake/ask` also refuses a
  desktop turn when another device holds the room.
- The desktop listener (`desktop/jawnos_desktop/voice.py`), the T-Deck
  (`jt_14`/`jt_15`) and the watch (`jw_08`/`jw_09`) send the claim over WiFi; the
  Android companion (`JawnCompanionOverlay`) claims on its double-tap listen and
  releases on stop, and plays no chime. The phone's always-on gate is
  `JawnWakeService` (a `microphone` foreground service running the same
  microWakeWord model through the native `micro_features` front-end and TFLite);
  a wake makes a passive claim carrying the model probability before the
  recognizer, and a `yield` drops the turn and re-arms the gate. The Sound
  page's Voice controls on a phone start, stop and configure that service over
  the `JAWN_WAKE_WORD` broadcast, and its Preference dropdown applies to the
  phone's claim too.
- The watch and deck play a soft two-note chime: A5 (880 Hz, 75 ms) then E6
  (1319 Hz, 55 ms) for the wake, the pair reversed for unlistening, with an 8 ms
  rise, a natural decay (about 139 ms total) and quiet octave and twelfth
  overtones. The phone, desktop and web page's clip listener deliberately do not
  chime into their open microphones.
- Music does not close the desktop wake gate. When the jawn-audio engine publishes
  its echo-cancelled voice node (`jawn_voice_aec.monitor`) or the WebRTC module owns
  the canceller, the listener uses the quiet-residual gate only; the output-monitor
  envelope filter (`MachineAudioFilter`, the no-canceller fallback) must not also run
  over that cleaned source. A late or stale monitor frame used to classify the
  canceller's residual as machine-only and feed the wake helper silence for the length
  of a song, so the wake word was missed while music played; the frame-level
  `_echo_active()` guard now keeps near-end speech reaching the helper. Regression:
  `EndpointTests.test_engine_aec_keeps_the_wake_gate_open_while_music_plays` in
  `desktop/tests/test_voice.py`.
- The engine-AEC gain reduction on an ALSA card is floored at Capture index 47:
  `desktop/jawnos_desktop/voice.py` (`ALSA_AEC_CAPTURE_FLOOR`) leaves a microphone
  already at 47 untouched instead of driving it to 33 and deafening the gate;
  `desktop/tests/test_voice.py` pins the floor.

## Next steps

1. **Desktop wake word landed.** `desktop/jawnos-voice-daemon` compiles this file's
   `hey_jawn` model and the same `micro_features` front-end for the host and gates the
   Guide's microphone on it (see `docs/voice-inputs.md`, "Desktop listener (landed)").
   It consumes `jw/hey_jawn_model.h` directly, so a retrained phrase reaches the
   desktop by rebuilding the gate (`jawnosctl voice build --force`).
2. Train the other phrases (`sup jawn`, `jawnski`, `sup ya hoser`) the same way;
   embed each as another `*_model.h` and add a `voice_words[]` row.
3. Tune each model's `probability_cutoff` from its `tflite_streaming_roc.txt`
   (was 0.90 and hey jawn did not fire on a walk; lowered to 0.75 for both wake
   words. The hey jawn ROC file was lost, so 0.75 is still a guess - retrain for
   the curve, or lower further if it still misses).
4. **Deck parity (`jt/`).** The listener, capture, compaction/ship and acks have
   landed (`jt_14`–`jt_16`), and the manual Rec/Com row mirrors the watch. The serial
   tool names are the remaining difference — see **T-Deck parity** above.
