# Transcription roadmap — the handoff

What is built, what is frozen, and what is left. Written 2026-11-27 so the work can be
picked up cold. Design rationale lives in `docs/voice-inputs.md`; this file is the order
of work. Everything below assumes the house rules in `AGENTS.md` (worktree per task,
`tests_for.pl --staged --run` before a commit, `land_enqueue.pl --wait` to land).

**Canonical home:** the ASR engine, streaming/partials and the OEM-versus-file split.
The `engine/` workspace also builds `jawn-audio`, whose roadmap is
`docs/studio-audio-roadmap.md`; that document owns the audio engine, this one the ASR binary.

## Status: complete — 2026-11-27

### 2026-12-18 — English-only base.en-q5_1 replaces small

`ggml-base.en-q5_1.bin` (59.7 MB, English-only) is now the model for English:
`whisper_warm_model`, the one-shot CLI and the screened-call reader use it when
it is installed, falling back to multilingual base (148 MB) and then tiny
(77 MB). On the same 170-clip corpus at 4 threads on the laptop:

| model | size | clean | noisy | 8 kHz | commands | cold | warm |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| base.en-q5_1 Vulkan | 60 MB | 3.9% | 6.0% | 3.9% | 6.4% | 0.59–0.82 s | 0.36–0.48 s |
| base (multilingual) Vulkan | 148 MB | 5.5% | 6.5% | 4.8% | 5.8% | 0.71–0.93 s | 0.73–0.82 s |
| small.en-q5_1 Vulkan | 190 MB | 3.8% | 3.8% | 3.3% | 3.7% | 1.7–2.1 s | 1.57–1.85 s |
| tiny.en-q5_1 Vulkan | 32 MB | 6.8% | 11.5% | 6.2% | 6.8% | 0.39–0.60 s | — |

`base.en-q5_1` beats multilingual base on clean, noisy and 8 kHz speech, is
faster, and is 88 MB smaller; commands are 0.6 points worse (6.4% vs 5.8%).
It is about 2.5× faster and 3× smaller than `small.en-q5_1` for 2.7 points more
command WER. `tiny.en-q5_1` is 32 MB and faster still but loses badly on noisy
and clean speech (11.5% / 6.8%), so it is not kept. On the 60-clip warm subset
(30 clean + 30 commands), base.en measured 0.48 s / 3.8% clean and 0.36 s /
9.9% commands (base 0.82 s / 4.8% and 0.73 s / 9.3%; small 1.85 s / 3.3% and
1.57 s / 6.2%). The 60 s bench: base.en CPU 8.99 s / Vulkan 5.14 s (1.75×).

The installer (`scripts/jawnos_deps.pl`) now installs base.en-q5_1 by default
alongside base and tiny, so new machines get it automatically.

`ggml-small.en-q5_1.bin` and the test `ggml-tiny.en-q5_1.bin` were deleted from
the laptop; the marker `benches` map now holds `base` and `base.en-q5_1`.
Explicit non-English language codes (`fr`, `hi`, ...) skip the English-only
model and use multilingual base; an absent or `auto` language uses English.

### 2026-12-18 — Moonshine measured; whisper stays, the iGPU is per model

Moonshine (v1 tiny/base and v2 tiny/base, via the vendored sherpa-onnx v2.0.3)
was measured on the same 170-clip shape: 50 real LibriSpeech test-clean
utterances, 30 with white noise, 30 band-limited to 8 kHz, and 60 house commands
synthesized with the piper `en_US-ljspeech-medium` voice (the original 60
recordings were not in the tree, so this run uses a TTS proxy). whisper.cpp and
Moonshine ran on the laptop (i5-1235U, Iris Xe), 4 threads, one process per clip.
WER is after lowercase/punctuation normalization; wall time is the median cold
one-shot call (model load included), in seconds.

| engine | clean WER | noisy | 8 kHz | commands | cold wall s |
| --- | ---: | ---: | ---: | ---: | ---: |
| whisper Vulkan small.en-q5_1 | 3.8 | 3.8 | 3.3 | 3.7 | 1.7–2.1 |
| whisper CPU small.en-q5_1 | 3.8 | 3.8 | 3.3 | 3.7 | 6.2–7.3 |
| whisper Vulkan base | 5.5 | 6.5 | 4.8 | 5.8 | 0.7–0.9 |
| whisper CPU base | 5.5 | 6.9 | 4.8 | 6.1 | 1.8–2.2 |
| whisper wheel base (today) | 6.5 | 6.7 | 4.8 | 8.1 | 2.2–2.3 |
| Moonshine v1 tiny | 4.8 | 6.7 | 4.8 | 8.1 | 0.9–1.1 |
| Moonshine v1 base | 5.0 | 5.3 | 4.3 | 7.1 | 1.3–1.6 |
| Moonshine v2 tiny | 4.9 | 7.9 | 4.8 | 12.5 | 0.6–0.7 |
| Moonshine v2 base | 5.1 | 5.0 | 4.1 | 6.4 | 1.0–1.2 |

**Moonshine is not chosen.** It matches whisper-small on real clean speech and
is faster cold, but it is worse on the house commands (v2 tiny 12.5%, v2 base
6.4% against whisper-small 3.7%) and v1/v2 base are no faster than whisper
Vulkan base while also missing the 16-language coverage. Whisper stays the
engine; no role offers Moonshine.

The iGPU was rebuilt (`~/whisper.cpp/build-vulkan`, whisper.cpp 1.9.4-dev,
commit a664346e) and the marker now carries per-model bench results. On 60 s of
the corpus at 4 threads: `base` CPU 12.71 s / Vulkan 6.35 s (2.00x),
`small.en-q5_1` CPU 28.91 s / Vulkan 11.19 s (2.58x). The warm path was measured
on a 60-clip subset (30 clean + 30 commands) with the server loaded: the old
wheel base took 3.9 s per clip at 13.0% command WER, native Vulkan base
0.73–0.82 s at 9.3%, and native Vulkan small 1.57–1.85 s at 6.2% (the old wheel
small was 11.8–13.5 s). Dropping the server's redundant `--convert` (the
manager already sends 16 kHz mono WAV) accounted for most of the base gain.

The runtime now:
- prefers `~/whisper.cpp/build/bin/whisper-*` over the pip wheel wrapper (native
  1.9.4 measured lower WER and lower wall time than the wheel's libwhisper 1.8.5);
- reads the marker in `whisper_vulkan_bin` and uses the Vulkan CLI/server only
  for a model whose `benches` entry says `faster: vulkan` (`JAWNOS_WHISPER_*`
  still wins; an unmeasured model stays on the CPU);
- starts the warm server without `--convert` and skips a raw POST when the
  manager's ffmpeg pass fails;
- picks the warm model with `whisper_warm_model`: `base.en-q5_1` when installed,
  otherwise `base` (tiny fallback); an explicit non-English language code stays
  on multilingual base.

The benchmark harness is `scripts/voice_bench.py` (`prepare`, `run`, `warm`; engine kinds `whisper-cli`, `moonshine`, `tinyasr`).

### 2026-12-18 — the desktop listener streams words, not audio

The always-on listener (`desktop/jawnos_desktop/voice.py`) now sends rolling provisional
reads of the clip it is already capturing to the same `/manager/help/listen` route the
browser uses (`?provisional=1`, which skips prosody), so the words appear in the floating
Jawn's bubble while the person is still talking. The pause read is the turn when it
lands - no second full decode - and the clip comes back once more for its prosody alone,
off the critical path. A final read that is a lone letter or a stock silence line can no
longer replace real rolling words; the pre-roll also carries the whole wake phrase instead
of cutting it. This is whisper on a small sliding buffer, not a second engine: the
transcript is still the house's whisper model, so accuracy is unchanged. If a genuinely
streaming engine is tried later, the shelved benchmark is only the 20M zipformer; a larger
streaming zipformer (the 2023-06-26 or kroko-class English models) was never measured, and
the `jawn-asr` gate and the `local:sherpa` service shape are the way back in.

The transcription engine is **whisper.cpp**: local on a laptop, tablet or phone
(Termux builds it natively, so the phone is independent), or a house peer's through
the `whisper.transcribe` Crew job as a last resort. The Guide and the soft keyboard
can also name **Android on-device (OEM)**, a live-microphone service the manager
never runs. Every transcription row offers whisper — this machine or another —
including the watch and deck rows; the live rows also offer OEM.

The phone/tablet run the app runtime (`com.jawnos`): it has no compiler, so the
prebuilt arm64 whisper.cpp v1.7.4 binaries (static, no OpenMP, only libc/libm/libdl)
and the models are installed under `~/.local/share/jawnos/whisper`. A Termux install
can build them with `jawnos_deps.pl` instead, and `JAWNOS_WHISPER_PREBUILT` stages a
copy on either. The file engine needs only the CLI/server and a model; the Python
streamer is the live-call reader's, so the app runtime (no Python) still transcribes a
clip. The CLI wrapper reads the WAV the tree pipes to `--file -`, and the manager
converts the browser's webm to 16 kHz WAV before the warm-server POST because the
native server reads WAV only. Android mounts the app's own data directory noexec, so
even a 0755 binary copied there is refused by `exec`; the tree runs an ELF through
`/system/bin/linker64` and reads the shell wrapper with `sh` (`whisper_launch_argv`).

The 20M streaming sherpa-onnx model was **shelved on accuracy**. On 170 clips (50 real
LibriSpeech utterances, 60 house-voice commands, 30 noisy, 30 at 8 kHz) it measured
23.6% WER on real speech and 56.9% on clean commands, against whisper tiny 5.9% / 7.1%
and base 2.5% / 5.7%; on clips under 4 s it was 64.8%. It was not faster on
clip-length audio (RTF 0.13 on real clips, the same as tiny). The `jawn-asr` engine and
its version/ABI gate remain in the tree for a future model, but no role offers it.

What remains is operational, not transcription accuracy: R6–R8 below.

### 2027-01-01 — tinyasr measured against whisper on the house corpus (spike)

tinyasr (`dkaraush/tinyasr`, Apache-2.0, Rust with a C API, INT4 Zipformer, 75 languages in 38 packs; English pack `en-ru-uk` 33.4 MB gzipped) was built from source (`cargo build --release --features c-api`, `libtinyasr.a` 29 MB) and driven by a small C runner (`~/jawnos-bench/tinyasr-run`) over the 169-clip house corpus (50 clean LibriSpeech, 59 house commands, 30 noisy, 30 at 8 kHz). `scripts/voice_bench.py` gained a `tinyasr` engine kind (`t/2028`). The whisper baseline is native whisper.cpp master CPU (`ggml-base.en-q5_1.bin`, 4 threads) on the same box (Xeon E3-1270 v6); the box carried heavy unrelated load (load average 5–20) during the runs, so wall times are inflated for both.

| engine (4 threads) | clean | commands | noisy | 8 kHz | median wall s, one-shot |
| --- | ---: | ---: | ---: | ---: | ---: |
| tinyasr `en-ru-uk`, beam 4 | 6.4% | 4.1% | 8.8% | 5.6% | 0.44–0.57 (includes 0.33 s load) |
| whisper.cpp native `base.en-q5_1` CPU | 5.2% | 7.0% | 9.0% | 5.8% | 3.56–4.34 |

- Warm tinyasr (model loaded once) median wall 0.16–0.44 s (CPU 0.21–0.62 s; 1 thread 0.10–0.56 s). Load ~0.33 s; RSS ~57–67 MB; 1 and 4 threads gave identical text.
- 122 s concatenated file: tinyasr 10.6 s wall (0.087 RTF, 13.4 CPU-s, 67 MB RSS, 327 words, monotonic word times 0.36–121.6 s, 30-cue WebVTT assembled) and 7.2% WER; whisper-cli took 223.5 s (0.55× realtime, 300 MB RSS) and dropped ~72 words (27.7% WER) without `--vad` — the subtitle path can pass `--vad`, so treat that long-form number as default-settings.
- Streaming session (20 ms pushes, realtime pacing): final 0.7–0.9 s after the last audio, first eou 4.0 s at a pause, ~1× realtime CPU (5.7 CPU-s for 6.26 s). File mode on the same clip is 0.25 s (25× realtime): use file mode for endpointed clips and reserve sessions for live partials.
- `tinylid` (4 MiB, exact=1) on 30 real clips: 29/30 `en`; the miss was a low-confidence `my` at p=0.34 (English p median 0.95, min 0.62). Auto language needs candidates, thresholds and a fallback per `INTEGRATION.md`.
- Context biasing (`tinyasr_file_set_context`) with a list of house terms was neutral on the 59 commands (4.1% with and without).
- All 16 house languages are covered by tinyasr packs (`en-ru-uk`, `en-es-it-pt`, `fr-de`, `hi-mr-ur`, `bn`, `gu-bn-pa-si-or-as`, `zh`, `ja`, `ko`, `ar`, `id-ms`, `tr-az`; 12 packs, ~400 MB for all 16, 33 MB for English) vs 60 MB `base.en-q5_1` + 148 MB multilingual base.

### 2027-01-01 — `local:tinyasr` opt-in engine landed (job 00001328)

The local engine seam, installer and language map are wired; whisper remains the default and last resort.

- `scripts/tinyasr_run.c` (`tinyasr-run`: `--version`, `--file`/`--stdin`, one JSON pieces result; bounded WAV data size, bounded `--threads`/`--beam`, chunk skipping by reading so ffmpeg's streaming stdin WAV works) and `scripts/tinyasr_build.pl` (sparse tinyasr clone into `<tree>/src`, `cargo build --release --features c-api`, cc link, `models.json` pack resolution with the version ≤ `tinyasr_version()` rule, `packs.json` state (written with a UTF-8 layer by `state_json`: a resolved code with a non-ASCII character, no-Bokmål in a multi-language install, used to write Latin-1 bytes that failed the runtime's `decode_json` and lost the whole language map); stdout/stderr carry a UTF-8 output layer). Installer: `scripts/jawnos_deps.pl` optional application `tinyasr`, or `perl scripts/tinyasr_build.pl --install [--languages en,fr]`; the English pack (`en-ru-uk`) is the default, `--languages` or `$JAWNOS_TINYASR_LANGS` adds more house languages.
- `lib/JawnOS/Domain/Ai.pm`: `local:tinyasr` in `transcribe_local_engine`; the 16-code house map (`zh` → `zh-Hans`, `hi` → `hi-Deva`, ...); pack lookup from `packs.json` with default-pack fallback; `tinyasr_available`, `tinyasr_pieces_text`, `tinyasr_local_transcribe` (ffmpeg → 16 kHz WAV → `tinyasr-run`, word join rule, stock-silence drop); `ai_transcribe_test` branch; `whisper_transcribe` asks tinyasr's own availability and falls back to whisper when tinyasr or a pack is missing or a decode fails; `whisper_stream_model` keeps live calls on whisper (note says tinyasr cannot read a call yet).
- Plat role picker offers `local:tinyasr · this machine · free` on transcription rows when installed; `perl/help/topics_functions.pl` describes it; `t/2379-tinyasr-engine.t` covers the tree, language map, fallback, runner argv, template and builder version rule.
- No warm server yet (one-shot file mode: ~0.3 s load + decode); silent streaming partials are 00001327, subtitles 00001326, Android JNI 00001325.

### 2027-01-01 — tinyasr subtitles (job 00001326)

The subtitle Quality picker offers `Tinyasr on CPU` beside the whisper models
(`templates/apps/video/markup.html.ep`; `perl/Music/08_music_routes.pl` accepts it only where
tinyasr is installed and explains how to install it otherwise). `Subtitle.pm` gained
`music_subtitle_words` / `music_subtitle_vtt_text` (word timestamps to sentence-broken, monotonic
WebVTT cues, `-->` neutralised, annotation-only cues dropped) and `music_subtitle_tinyasr`
(ffmpeg to 16 kHz WAV, tinylid `--detect` for Auto among installed packs, the explicit language
pack, the show glossary as `--context`, bounded ffmpeg/detect/transcribe with TERM→KILL, decode
progress lines, stock-silence drop), dispatched from `music_subtitle_whisper` when
`subtitles_model=tinyasr`; a missing pack or a failed run falls back to whisper, and
`scripts/subtitle_generate.pl` counts tinyasr as an installed engine. `scripts/tinyasr_run.c`
gained `--detect --lid --candidates` and `--progress`; `t/2380-tinyasr-subtitles.t` covers the
builder, picker, route, stub-runner end-to-end, Auto detection and the fallbacks.

### 2027-01-01 — tinyasr streaming partials (job 00001327)

`scripts/tinyasr_run.c` gained `--stream`: raw mono PCM16 on stdin at `--rate 8000|16000`
(8 kHz upsampled to 16 kHz), pushed in 20 ms chunks into a `tinyasr_session`; an explicit
`--lang` or `--lang auto` with `--lid`/`--candidates` (the first 3 s are buffered for
tinylid), and each session event (commit/partial/eou/replace) printed as one JSON object
line. `scripts/tinyasr_stream.py` (stdlib only) supervises it and maps events to the
existing line protocol: `ready` names `engine: tinyasr`, `partial` combines the committed
line with the open words, `line` closes on `eou` p > 0.5 or a 15 s ceiling, words capped at
500 and partial text at 2000 chars. The gateway streams a screened call through it when the
call's role resolves to `local:tinyasr` and the pack/VAD/streamer are present
(`tinyasr_live_model`), falling back to the warm whisper streamer with a note; `ready`
carries the engine. The desktop listener feeds its captured frames to the same helper when
an installed tinyasr tree is found (one child per capture, stopped at finish/cancel) and
keeps the rolling HTTP provisional reads as fallback. `t/2381-tinyasr-stream.t` covers the
source pieces and the stub-runner event mapping. The live path was then hardened: the gateway
checks the runner, pack and VAD before spawning, `tinyasr_stream.py` drains stderr to EOF and
forces a UTF-8 stdout layer, and the desktop feed uses a zero-timeout select with off-path
abandon/reap and a 300 s backoff after a fast child death.

### 2027-01-01 — Android offline dictation through tinyasr (job 00001325)

The phone app now carries tinyasr itself as a second on-device recogniser beside the
system speech service (`android:oem`): a transcription row names `android:tinyasr`, the
app's WebView gets `window.JawnTinyAsr`, and the speech is recognised on the phone with
nothing sent to a speech service. `scripts/tinyasr_jni.c` is the JNI bridge (model
load/free, language list, session new/push/finish/free, big-core pin, short→float
samples, UTF-8 JSON to UTF-16 Java strings); `scripts/tinyasr_build.pl --android`
cross-compiles tinyasr's `libtinyasr.a` for `aarch64-linux-android` with the NDK and
links the bridge into `libjawn_tinyasr.so` staged in the app's jniLibs (arm64-v8a only,
as the APK; `scripts/app_build.pl` runs it beside the engine build, `--no-tinyasr`
skips it). Packs are not in the APK: the dashboard's new Dictation card lists the
languages from `models.json` (the version ≤ `tinyasr_version()` rule in
`JawnTinyAsrPacks.resolve`), asks for consent, then downloads the pack plus the
silero VAD helper (about 33 MiB + 2 MiB) from huggingface.co into the app's private
`files/tinyasr/models` and writes `packs.json` in the manager's shape. `JawnTinyAsr.java`
records 16 kHz mono PCM16 with AudioRecord, streams partials into
`window.jawnSpeechResult(text, false)` and one final per utterance (at tinyasr's
end-of-turn p > 0.5 or on `stop()`), speaking JawnSpeech's protocol so the dock and the
Guide work unchanged; it is attached to the manager WebView, the app activity, the IME,
the native web bridge host and the floating overlay (which prefers it when a pack is
installed and falls back to the recorder on `unavailable`/`language`).
`transcription_service_is_client` treats `android:tinyasr` as a client-only service like
`android:oem`, so a clip that reaches the manager still falls back to whisper or the
cloud model; `transcription_service_for` resolves the role value for the page, and the
Plat panel offers `tinyasr offline · this phone · free` beside `Android on-device` on
the keyboard and Guide rows. `t/2388-tinyasr-android.t` covers the JNI symbol contract,
the builder, the app wiring, the template and the client-service rule;
`android/app/src/test/java/com/jawnos/app/JawnTinyAsrPacksTest.java` runs the pure
language/pack helpers in `android/scripts/t/sensors.t`. `docs/voice-inputs.md` records
the flow and the fallback chain.

### 2027-01-02 — tinyasr installed and applied across the House (owner directive)

The owner asked for tinyasr to be installed and applied on every House device.
`scripts/tinyasr_build.pl --install --languages en,zh,fr,es,de,pt,hi,ar,bn,ru,ja,pa,id,ko,it,tr`
(tinyasr-run v10 + 12 packs + silero-vad/tinylid/tinypar, 15 files, ~470 MB) ran on dev,
laptop (vivotop), hub and table; hub has no Rust, so dev's x86_64 `tinyasr-run` was
copied there and `install_models` ran through `JAWNOS_TINYASR_BUILD_LIB`. Smoke tests on
all four: 16 house languages resolve to installed packs, `en`/`es`/`zh` clips transcribe
and `tinylid --detect` names `en` (p 0.93). The multi-language install exposed a real bug
fixed in v0.2.118: `packs.json` was written without a UTF-8 layer, so the resolved code
no-Bokmål carried a Latin-1 byte and the runtime's `decode_json` lost the whole language
map (`state_json` now encodes with `->utf8`; `t/2379` pins the wire format; the four
machines' `packs.json` were re-encoded).

Applied through each machine's own `/manager/setting_setter` (ticket login plus
`X-Requested-With`): on dev, laptop and hub `transcription_assistant`, `_keyboard`,
`_guide`, `_watch`, `_teletype` and `_ivr` are `local:tinyasr` with `_fallback` =
`local:whisper.cpp` (the cloud fallback on the shared row was replaced so whisper stays
the local last resort), and `music/subtitles_model` is `tinyasr` on each machine's own
row. Not applied yet: table (tinyasr installed, but its house is padlocked - the
`security` padlock row and `__president/pl_time` gate answer 423 locked, so the roles
wait for an owner unlock) and the phone and goujawn (unreachable: no answer on
45545/45546/3000/5555/8022 from dev, laptop, hub or table; the phone additionally needs
the 1634 APK, a Dictation-card pack download and `android:tinyasr` on its mobile rows;
goujawn has been offline for ~2 days).

Decision unchanged for now: whisper stays the engine and no role offers tinyasr as a
server default; the phone's opt-in `android:tinyasr` row is the app's own choice. The
candidate's follow-up slices are jobs 00001328 (engine seam `local:tinyasr`, installer,
language map), 00001326 (subtitles), 00001327 (streaming partials) and 00001325 (Android
JNI, landed). Before any server role offers it, re-run the corpus on the laptop
(Vulkan + quiet) so the runtime comparison is not skewed by this box's load.

## Where it stands

| Landed | What it did |
| --- | --- |
| v0.1.3922 | Per-surface transcription roles: `transcription_keyboard`, `_guide`, `_watch`, `_teletype`, plus the shared `transcription_assistant`. `android:oem` is a client-only service the manager never runs. |
| v0.1.3924 | `have_whisper` checks `scripts/whisper_stream.py`; the 8 kHz/16 kHz decision is written into `docs/voice-inputs.md`. |
| v0.1.3925 | Watch file records 16 kHz when WiFi is up at capture start, 8 kHz otherwise; the live stream stays 8 kHz. `adpcm_wav_wrap($data, $rate)`. |
| v0.1.3926 | `transcription_ivr` + the Phone pane select; the gateway resolves the role to a concrete local model. |
| v0.1.3928 | The dock keyboard and the Guide use `window.JawnSpeech` when their role is `android:oem`, with the recorder as fallback. |
| v0.1.3929 | Help topics for that choice; the Guide's floating associate follows it too. |
| v0.1.3930 | Engine `PushedSource` + six C exports, so audio pushed from the app is a microphone. |
| v0.1.3933 | Asymmetric file-is-truth: a memo waits for the whole-clip file (stream returns `deferred`), a command takes whichever arrives first. Claim is a marker file under `~/.president/voice-seen` (O_EXCL) because the BLE ingest is forked. A streamed memo withholds `voice_recv` so the file is still retried. |
| v0.1.3934 | `jawn-asr`, a separate binary in the engine crate, sherpa-onnx via the C API behind an off-by-default feature. `docs/engine-asr.md`. |
| App 1374 / 0.118.376 | The IME now exposes `window.JawnSpeech`; commit `247d1b6f` is an ancestor of the published build. |

## Frozen decisions — do not re-litigate

- **Whisper is the engine.** The 20M streaming sherpa model is shelved on accuracy (see Status);
  the engine binary and its version/ABI gate stay for a future model, but no role offers it.
  Moonshine v1/v2 was measured on 2026-12-18 and did not displace it (commands 6.4–12.5% WER
  against whisper-small 3.7%), and the other fifteen languages stay on whisper by design.
  tinyasr was measured on 2027-01-01 (Status): the open candidate, faster and smaller, with
  better command/noisy/8 kHz WER but worse clean English than base.en-q5_1 on this box. Its
  engine seam landed as opt-in `local:tinyasr` (job 00001328) and subtitles use it when chosen
  as the Quality option (job 00001326); streaming partials use it for screened calls and the
  desktop listener (job 00001327) and the app's offline dictation row (job 00001325). whisper stays the
  default and last resort.
- **OEM is a live-microphone service only.** It can never take a file: the watch, deck and IVR
  roles must name a file engine.
- **8 kHz live stream; 16 kHz file only when WiFi carries it.** The MTU was measured on
  2026-11-27: the watch/phone link negotiates **512** (the Android bridge requests it and the
  watch grants it), so a notify carries 509 bytes and the 4 KB stream parts fit in about 11
  notifies each. The old "deferred" note came from the Android display contention during the
  request, not from a 23-byte ceiling. The desktop bridge now reads BlueZ's
  `GattCharacteristic1.MTU` so its status is the negotiated value too. A link that really
  settles at 23 is now visible rather than hidden behind a reported 512.
- **Memos come from the file; commands take whichever transcript arrives first.**
- **sherpa is a separate process** (`jawn-asr`), not inference inside the audio callback.

## Remaining operational work

### 2026-11-27 — the 30–40 s round trip, measured

- **`/watch/voice` no longer ingests inline.** It sends `voice_recv` at once (the receipt the
  BLE path already sent), returns `ok`, and runs whisper + the Guide in a child. The watch's
  POST timeout is 4 s, so the old inline path timed out on every clip, marked the homebase
  down for 20 s and re-shipped the clip over BLE; that is the 30–40 s the person felt.
- **One timing ledger line per stage** in `voice_ingest` and `watch_reply`:
  `voice: timing stage=asr|brain|command ... since_onset=... since_arrival=...`, plus
  `voice: reply transport=wifi|ble`. One spoken command now answers "where did the time go?".
- **Reply audio on a machine without piper.** A phone without the piper bundle (or any device
  with no piper) asks the Crew for a peer with piper (`say.render`, gated on the `piper` tool) and
  uses the 8 kHz PCM it returns, so the house voice stays the house voice; the cloud speech
  model configured for `text_to_audio_assistant` (`groq:playai-tts`, mapped to
  `canopylabs/orpheus-v1-english` because Groq retired PlayAI) is the last resort. Piper stays
  first wherever it can run.
  The phone now runs the aarch64 Linux bundle under the glibc loader the APK carries
  (`libbin_ld_linux.so` linked as `usr/bin/ld-linux-aarch64.so.1`, with the glibc libs
  under `usr/libexec/glibc`): `say_piper_argv` runs `ld-linux --library-path
  <usr/libexec/glibc>:<bundle>` and `jawnos_deps.pl` stages the bundle beside the voices.
- **The WiFi reply no longer probes the device's board server** when the clip itself arrived
  over WiFi: the source address proves the device is reachable, so the reply is served over
  WiFi immediately. The probe remains for the BLE path.
- **Warm Piper, and the phone's own voice.** A peer render was ~3.1–3.5 s for a short
  sentence, nearly all of it piper loading its model per invocation. A demand-started resident
  daemon (loopback 8179, 8 kHz PCM from `POST /render`) keeps the model; `reply_pcm_8k` tries
  it first (`piper-warm`) and falls back to the one-shot (`piper`). `scripts/piper_server.py`
  uses the pip wheel's `PiperVoice` API where the venv can import piper (the wheel's CLI exits
  after one stdin line and buffers its path on stderr); `scripts/piper_server.pl` remains for
  a native piper. A voice clip touches `~/.president/piper-want`, and the Crew job `say.warm`
  (needs `piper`, no cache) warms a peer while whisper and the Guide are thinking; the peer's
  `say.render` then uses the warm process. The daemon stops after four quiet hours and at a
  hard maximum age, and a `say_voice` change reloads it; a machine with no piper never starts
  it. Measured, same sentence: dev cold 0.86–1.10 s / warm 0.31–0.32 s; ARM Table cold ~2–3 s /
  warm 0.27 s first and 0.21 s repeat.
- **Android native TTS to file.** App 0.118.377 added `speech.synth` (writes a WAV under
  `getFilesDir()`). Where a mobile runtime has no piper bundle, `reply_pcm_8k` asks the device
  bridge and transcodes that file to 8 kHz (`device:tts`) before a peer or the cloud, so the
  sentence stays on the device and the reply is faster than either. Order is warm/local
  piper, device TTS on `mobile`, peer piper, cloud. The render log names the source, so cold
  and warm are measurable: `voice: reply audio piper-warm|piper|device:tts|piper@peer|cloud
  ... in Xms`.
- **Streaming replies.** The BLE reply path uses `reply_pcm_8k_stream` and emits each 8 kHz
  chunk as it is made, instead of rendering the whole answer first. The streamable engines
  are the OpenAI-compatible providers (the chunked response body is read as it arrives) and
  one-shot piper (`--output_raw` piped through ffmpeg). The warm daemon, the phone's own
  `speech.synth`, a peer's `say.render` and Cloudflare's base64 JSON return a whole clip and
  hand it over as one chunk - their full-file fallback. The local desktop player takes the
  same stream through SoX `play -t raw -`; a machine with no player sends
  `speech_start`/`speech_chunk`/`speech_end` to the browser, which schedules the PCM with
  Web Audio. A streamed clip cannot know its final length, so the BLE `total` is a generous
  upper-bound estimate (both firmwares clamp it). The watch and the deck play the parts as
  they arrive; the deck sets its `Audio` object aside for the duration, drives I2S0 directly,
  and rebuilds the object afterwards. Its serial log names the buffer size, a part that takes
  over 25 ms, and the playback's preload, underruns, and Audio release/open cost.
  `reply_pcm_8k` remains the collecting form for the WiFi WAV and the tests.

### R1 — Vendor sherpa and prove it (the gate) — **done 2026-11-27**

Nothing downstream is trustworthy until the binary links and transcribes. Network is available
from this shell.

```sh
cd ~/jawnos            # or a worktree; the libs and model are never committed
wget https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-v2.0.3-linux-x64-shared.tar.bz2
wget https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-zipformer-en-20M-2023-02-17.tar.bz2
tar xf sherpa-onnx-v2.0.3-linux-x64-shared.tar.bz2
tar xf sherpa-onnx-streaming-zipformer-en-20M-2023-02-17.tar.bz2
cd engine
SHERPA_ONNX_LIB_DIR="$HOME/jawnos/sherpa-onnx-v2.0.3-linux-x64-shared/lib" \
  cargo build --offline --release --features sherpa --bin jawn-asr
LD_LIBRARY_PATH="$HOME/jawnos/sherpa-onnx-v2.0.3-linux-x64-shared/lib" \
  ./target/release/jawn-asr --model-dir "$HOME/jawnos/sherpa-onnx-streaming-zipformer-en-20M-2023-02-17" \
  -f /path/to/ten-seconds.wav
```

Done when: real text comes back, and the run's wall time and maximum RSS are recorded (the
S922X is roughly 3x slower than this laptop). Then `SHERPA_ONNX_LIB_DIR=… perl
scripts/build_engine.pl --features sherpa` and run `perl/audio/jawn-asr` to prove the `$ORIGIN`
rpath finds its siblings.

**Result (this laptop, x86-64):** 6.6 s of audio in **0.86 s** wall (RTF 0.13) and **86 MiB**
peak RSS, model load included; at the S922X's ~3x that is still under realtime. The staged
`perl/audio/jawn-asr` ran with no `LD_LIBRARY_PATH`, so the `$ORIGIN` rpath finds its siblings.

The proof also found and fixed a real defect: **the opening words of every clip were dropped**
(nothing preceded the take, and the streaming front-end needs silence there). `jawn-asr` now
feeds `lead_silence` (0.5 s) and `tail_silence` (0.8 s), the same padding sherpa's own CLI uses.
On the three test WAVs it matches that CLI word for word, including the CLI's own miss of the
first word on 1.wav and 8k.wav and "BROFFALS" for "BROTHELS".

Risk: the `extern "C"` struct layouts in `engine/src/sherpa.rs` are transcribed from the v2.0.3
`c-api.h`. A different sherpa version needs that header re-checked, not assumed compatible.

### R2 — `local:sherpa` as a service — **shelved 2026-11-27**

Implemented, benchmarked and reverted: see Status. The service code (the `sherpa_*` subs, the
Loader entries, the Plat option and its test) was removed; the engine and its ABI gate stay. If a
future model is evaluated, this is the shape to bring back, but whisper is the engine for now.

### R3 — Wire the engine to the audio — **not pursued (sherpa shelved)**

- **Phone:** the BLE stream decodes to PCM and is pushed through the six `jawn_audio_pushed_*`
  exports (`engine/src/pushed.rs:392`); add the JNI declarations in `JawnAudioEngineJni.cpp` and
  the push in the BLE decode path. 8 kHz in, so a resample to 16 kHz is needed for sherpa —
  `LinearResampler` exists (`engine/crates/jawn-audio-core/src/bearing.rs:965`).
- **Laptop and Gou:** `SystemCapture` already captures a named PipeWire source through `parec`;
  the screened call's `jawn_call_in.monitor` is the source there.
- Done when a pushed clip and the IVR monitor each produce partial lines in the log.

### R4 — Surface partials — **not pursued (sherpa shelved)**

`Domain/Ble2.pm` transcribes every N parts as they arrive instead of only on `last`, and sends a
`voice_partial` message; the phone's transcript pane already renders partials (`public/js/manager/phone.js:1735`).
Caveat: a BLE-only watch at MTU 23 cannot sustain the stream (12 payload bytes per notify), so
partials are real on WiFi and on the laptop; de-scope or wait for the MTU work.

### R5 — Build and stage the watch firmware — **done 2026-12-08**

The 16 kHz change is built and staged on the primary checkout: `jw/build/watch/firmware.bin`
carries `jw/VERSION` 0.1.2303, and `perl scripts/stage_firmware.pl --verify` reports the watch
image current against its sources. A fresh clone has no `jw/build/`, so it still needs the build
step. The manager serves that path, and an unstaged build would OTA the previous firmware — so a
later watch change still runs `cd jw && pio run -j 4` (cap jobs) then
`perl scripts/stage_firmware.pl --target watch`.

### R6 — The claim across machines

`~/.president/voice-seen` is per machine; two machines that both ingest the same relayed clip
would each act on it. Decide: a synced marker / DB row, or accept single-machine atomicity.

### R7 — Phone verification

Install the newest published build (`releases/app_release.json` names 1395 / 0.118.397) and
check, on the device: the IME's recogniser starts (permission already granted?),
a silent press falls back to the recorder instead of dying, the restart-after-phrase loop, and
that `android:oem` set in Plat actually reaches the keyboard page without a reload.

### R8 — Housekeeping

- Rotate the Gou password: it was found in a world-readable systemd drop-in and removed.
- The landed worktrees can be removed (`git worktree list`; `git worktree remove <dir>` and
  `git branch -D <branch>` for each landed branch).

## Gates

`perl scripts/tests_for.pl --staged --run` while iterating; the queue runs the suite on landing.
Prose-only changes (this file) run no test. Never bare `prove -l t`.

## File map

- Roles and services: `lib/JawnOS/Domain/Ai.pm` (`transcription_role_for`, `transcription_service_for`,
  `whisper_transcribe`, `voice_ingest`, `voice_clip_fresh`), `Domain/Ai2.pm` (`ai_role_models`).
- Watch path: `Domain/Ble2.pm`, `perl/watch.pl`, `jw/jw_08_voice.ino`, `jw/jw_09_voice_ship.ino`.
- IVR: `lib/JawnOS/Sco/Gateway.pm`, `templates/apps/phone.html.ep`.
- Engine: `engine/src/pushed.rs`, `engine/src/sherpa.rs`, `engine/src/bin/jawn_asr.rs`,
  `engine/build.rs`, `scripts/build_engine.pl`, `docs/engine-asr.md`.
- App: `JawnSpeech.java`, `JawnImeService.java`, `JawnAudioEngineJni.cpp` (JNI, R3).
- Tests that claim this work: `t/179`, `t/468`, `t/469`, `t/470`, `t/471`, `t/472`, `t/473`;
  the engine's version/ABI gate is `t/332`.
