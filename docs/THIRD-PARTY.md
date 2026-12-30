# Third-party notices

JawnOS is mostly a runtime that *uses* other people's software. This file covers the
narrower set of third-party assets that JawnOS itself **bundles or redistributes** — the
things that actually ship in (or alongside) the repo or its blob store. It does **not**
cover the packages JawnOS merely depends on and installs from your own distribution
(see the last section).

Each entry was verified against the upstream source at the time of writing. Where a
licence could not be verified, it is marked **unverified** rather than guessed.

Legend: **bundled** = the file is redistributed by JawnOS; **blob store** = redistributed
through JawnOS's own blob-sync mechanism rather than committed to git.

---

## 1. JawnOS itself

| Asset | Licence (SPDX) | Where |
| --- | --- | --- |
| JawnOS | **BSD-2-Clause** | `LICENSE` |

`LICENSE` is the BSD 2-Clause License, Copyright (c) 2026, Jonathan Ferwerda. Everything
first-party in this repository (the Perl services, templates, `public/` assets and firmware)
is under that licence unless a file says otherwise. The `releases/` APKs are **not** covered
by it: the Android host app is a GPL-3.0-only derivative of Termux (see 2.14), and the
runtime archives carry their own licences (see 2.15).

---

## 2. Bundled / redistributed assets

| # | Asset | Upstream source | Licence (SPDX) | Where it lives |
| --- | --- | --- | --- | --- |
| 2.1 | Piper TTS engine (prebuilt Linux binary) | https://github.com/rhasspy/piper (v1.2.0) | **MIT** | `voices/piper/piper` (blob store) |
| 2.1a | ↳ espeak-ng 1.52.0 (bundled inside the Piper build) | https://github.com/espeak-ng/espeak-ng | **GPL-3.0-or-later** | `voices/piper/espeak-ng`, `libespeak-ng.so.1.52.0.1`, `espeak-ng-data/` |
| 2.1b | ↳ ONNX Runtime 1.14.1 | https://github.com/microsoft/onnxruntime | **MIT** | `voices/piper/libonnxruntime.so.1.14.1` |
| 2.1c | ↳ piper-phonemize 1.2.0 | https://github.com/rhasspy/piper-phonemize | **MIT** | `voices/piper/libpiper_phonemize.so.1.2.0`, `piper_phonemize` |
| 2.1d | ↳ libtashkeel diacritization model | https://github.com/mush42/libtashkeel | **MIT** (model artifact — see note) | `voices/piper/libtashkeel_model.ort` |
| 2.1e | Piper1-gpl libpiper 1.9.2 CLI and ONNX Runtime 1.22.0 (aarch64, Android APK) | https://github.com/OHF-Voice/piper1-gpl (v1.9.2); https://github.com/microsoft/onnxruntime (1.22.0) | **GPL-3.0-or-later** (piper1-gpl); **MIT** (onnxruntime) | APK jniLibs: `libbin_piper.so` (`usr/bin/piper`), `libbin_piper_lib.so`, `libbin_piper_ort.so`, `libbin_piper_ort_shared.so` (`usr/libexec/piper/`) |
| 2.2 | Piper voice models `.onnx` (+ `.onnx.json`) | https://huggingface.co/rhasspy/piper-voices | **MIT** (repo-level; per-voice notes below) | `voices/*.onnx` (blob store) |
| 2.3 | Noto Sans Bold webfonts (C headers) | https://github.com/notofonts/noto-fonts | **OFL-1.1** | `jt/NotoSansBold15.h`, `jt/NotoSansBold36.h`; text in `jt/OFL-NotoSans.txt` |
| 2.4 | Montserrat clock digits (C source) | https://github.com/JulietaUla/Montserrat | **OFL-1.1** | `jw/fonts/clock_font_72.c`; text in `jw/OFL-Montserrat.txt` |
| 2.5 | Montserrat fonts in LVGL | https://github.com/JulietaUla/Montserrat | **OFL-1.1** (LVGL itself is MIT) | used via `lv_font_montserrat_*` in `jw/jw.ino`; text in `jw/OFL-Montserrat.txt` |
| 2.6 | Final_Frontier_28 (TFT_eSPI smooth font) | https://github.com/Bodmer/TFT_eSPI (`examples/Smooth Fonts/FLASH_Array/Unicode_test`) | **BSD-2-Clause** (FreeBSD) | `jt/Final_Frontier_28.h`; text in `jt/TFT_eSPI-LICENSE.txt` |
| 2.7 | Latin_Hiragana_24 (TFT_eSPI smooth font) | same TFT_eSPI example | **BSD-2-Clause** (FreeBSD) | `jt/Latin_Hiragana_24.h`; text in `jt/TFT_eSPI-LICENSE.txt` |
| 2.8 | Unicode_Test_72 (TFT_eSPI smooth font) | same TFT_eSPI example | **BSD-2-Clause** (FreeBSD) | `jt/Unicode_Test_72.h`; text in `jt/TFT_eSPI-LICENSE.txt` |
| 2.9 | jQuery 3.6.1 | https://jquery.com | **MIT** | `public/js/jquery.js` |
| 2.10 | jQuery UI 1.13.2 | https://jqueryui.com | **MIT** | `public/js/jquery-ui.js`, `public/css/jquery-ui.css`, `public/css/images/ui-icons_*.png` |
| 2.11 | jQuery UI Touch Punch 0.2.3 | https://github.com/furf/jquery-ui-touch-punch | **MIT** or **GPL-2.0** (dual) | `public/js/jquery.ui.touch-punch.min.js` |
| 2.12 | numeral.js 2.0.6 | https://github.com/adamwdraper/Numeral-js | **MIT** | `public/js/numeral.min.js` |
| 2.13 | Moment.js 2.29.4 | https://momentjs.com | **MIT** | `public/js/moment.js` |
| 2.14 | JawnOS Android host app | `android/` in this repository (https://github.com/jonathanferwerda/jawnos; clean-room rewrite of the old `termux-app` fork) | **BSD-2-Clause** (app source; bundled runtime binaries keep their own licences) | `android/`, `releases/jawnos-app-*.apk` (blob store) |
| 2.15 | JawnOS runtime archives | built from `termux/termux-packages` recipes | **mixed** (GPL-3.0, GPL-2.0, LGPL-2.1+, MIT, BSD, Apache-2.0, Artistic-1.0, public domain) | `releases/jawnrt-*.zip` (blob store) |
| 2.19 | js-dos 8.3.0 and emulators 8.2.1 (DOSBox in WebAssembly) | https://github.com/caiiiycuk/js-dos (tag `v8.3.0`); https://github.com/caiiiycuk/emulators (8.2.1) | **GPL-2.0** | `public/js/dos/` (bundled, unmodified) |
| 2.20 | JSZip 3.10.1 | https://github.com/Stuk/jszip | **MIT** | `public/js/office/vendor/jszip.min.js` (bundled, unmodified) |
| 2.21 | docx-preview 0.4.1 | https://github.com/VolodymyrBaydalka/docxjs | **Apache-2.0** | `public/js/office/vendor/docx-preview.min.js` (bundled, unmodified) |
| 2.22 | SheetJS Community Edition 0.18.5 | https://github.com/SheetJS/sheetjs | **Apache-2.0** | `public/js/office/vendor/xlsx.full.min.js` (bundled, unmodified) |
| 2.23 | PDF.js 3.11.174 | https://github.com/mozilla/pdf.js | **Apache-2.0** | `public/js/office/vendor/pdf.min.js`, `pdf.worker.min.js` (bundled, unmodified) |
| 2.24 | pdf-lib 1.17.1 | https://github.com/Hopding/pdf-lib | **MIT** | `public/js/office/vendor/pdf-lib.min.js` (bundled, unmodified) |
| 2.25 | 5x7 bitmap font glyph data (ASCII 32–126) | X11 `font-misc-misc` (`5x7.pcf.gz`) | **public domain** ("Public domain font. Share and enjoy.") | `engine/crates/jawn-ui/src/text.rs` |
| 2.25 | face-api.js 0.22.2 (with TensorFlow.js 1.7.0 core) | https://github.com/justadudewhohacks/face-api.js | **MIT** (face-api.js); **Apache-2.0** (TensorFlow.js) | `public/js/vendor/face-api/face-api.min.js` (bundled, unmodified) |
| 2.26 | face-api.js Tiny Face Detector, Face Landmark 68 and Face Recognition models | https://github.com/justadudewhohacks/face-api.js (`weights/`) | **MIT** | `public/js/vendor/face-api/weights/` (bundled, unmodified) |
| 2.27 | MediaPipe Tasks Vision JavaScript 0.10.14 (ESM bundle + wasm loader) | https://github.com/google-ai-edge/mediapipe (npm `@mediapipe/tasks-vision`) | **Apache-2.0** | `public/js/vendor/mediapipe/vision_bundle.mjs`, `wasm/` (bundled, unmodified); text in `LICENSE-mediapipe.txt` |
| 2.28 | MediaPipe Gesture Recognizer model (float16 v1) | https://storage.googleapis.com/mediapipe-models/gesture_recognizer/gesture_recognizer/float16/1/gesture_recognizer.task | **Apache-2.0** | `public/js/vendor/mediapipe/gesture_recognizer.task` (bundled, unmodified) |
| 2.29 | glibc 2.44 runtime (aarch64, Termux glibc package) | https://packages.termux.dev/apt/termux-glibc/ (https://www.gnu.org/software/libc/) | **LGPL-2.1-or-later** | Android APK jniLibs: `libbin_ld_linux.so` (`usr/bin/ld-linux-aarch64.so.1`), `libgc_libc.so`, `libgc_libm.so`, `libgc_libpthread.so`, `libgc_libdl.so`, `libgc_librt.so`, `libgc_libresolv.so`, `libgc_libutil.so`, `libgc_libnss_files.so` (linked under `usr/libexec/glibc/`) |
| 2.30 | GCC 14.2.1 runtime libraries (libstdc++, libgcc_s, aarch64 Termux glibc package) | https://packages.termux.dev/apt/termux-glibc/ (https://gcc.gnu.org/) | **GPL-3.0-or-later WITH GCC-runtime-library-exception-3.1** | Android APK jniLibs: `libgc_libstdcxx.so`, `libgc_libgcc_s.so` (linked under `usr/libexec/glibc/`) |

### 2.1 Piper TTS engine

The phone's `piper` CLI is the piper1-gpl `libpiper` 1.9.2 C++ CLI built for
aarch64 Linux, with `--output_raw` added as a compatibility flag for the
streaming path. `libpiper.so` statically carries espeak-ng and open_jtalk and
loads ONNX Runtime 1.22.0. All four binaries ride in the APK as `libbin_piper.so`
(`usr/bin/piper`) and `libbin_piper_lib.so`, `libbin_piper_ort.so`,
`libbin_piper_ort_shared.so` (`usr/libexec/piper/`); the aarch64 bundle's
espeak-ng-data and the voice models still come from the asset below and the
voices/ blob store. piper1-gpl is GPL-3.0-or-later (source:
https://github.com/OHF-Voice/piper1-gpl v1.9.2); the 2023 1.2.0 bundle remains
the desktop fallback above.

The prebuilt Linux binary under `voices/piper/` reports `piper --version` = `1.2.0` and
corresponds to the `rhasspy/piper` release asset
`https://github.com/rhasspy/piper/releases/download/2023.11.14-2/piper_linux_x86_64.tar.gz`
(the `2023.11.14-2` release; use `piper_linux_aarch64.tar.gz` for arm64 hosts).

- `rhasspy/piper` is licensed **MIT** (its `LICENSE.md`: "MIT License, Copyright (c)
  2022 Michael Hansen"). The repository is now **archived**, and development has moved to
  https://github.com/OHF-Voice/piper1-gpl, which is **GPL-3.0**. The vendored binary here
  is the older, MIT-licensed 1.2.0 build — that is the version this notice describes.
- The Piper release archive is not the engine alone: it also redistributes **espeak-ng**,
  **ONNX Runtime**, **piper-phonemize** and a **libtashkeel** model. Their licences are
  listed as `2.1a`–`2.1d`. Note in particular that **espeak-ng is GPL-3.0-or-later**, so
  the Piper bundle as a whole contains a copyleft component even though Piper itself is
  MIT.
- The binary and its library/data files are carried as blobs (like the APKs), not committed
  to git; only `say_piper_binary()` in `subroutines.pl` and the sync loop reference them.
- Because espeak-ng is **GPL-3.0-or-later**, the source offer travels with the
  bundle: `scripts/jawnos_deps.pl` writes `SOURCE.txt` and a `COPYING` (the
  GPL-3.0 text) beside the installed piper binary (`piper_offer()`), and the
  same text is in `docs/licenses/runtime/GPL-3.0.txt`. The source is espeak-ng
  1.52.0: https://github.com/espeak-ng/espeak-ng/tree/1.52.0.

### 2.2 Piper voice models
The `*.onnx` models (and their `*.onnx.json` configs) are downloaded from the HuggingFace
**model** repository `rhasspy/piper-voices`. Its `README.md` front-matter declares
`license: mit`, and the repository's HuggingFace tags include `license:mit`. The related
dataset repository `rhasspy/piper-checkpoints` also declares `license:mit`.

Each voice also has a per-voice `MODEL_CARD` naming the **training dataset**, whose licence
can differ from the model repository's MIT declaration. For the three voices JawnOS ships:

| Voice | Upstream folder | Training dataset / licence |
| --- | --- | --- |
| `en_US-ljspeech-medium` | `en/en_US/ljspeech/medium` | LJSpeech (keithito.com/LJ-Speech-Dataset) — **public domain** |
| `en_US-libritts_r-medium` | `en/en_US/libritts_r/medium` | LibriTTS-R (OpenSLR 141) — **CC BY 4.0** |
| `en_GB-alba-medium` | `en/en_GB/alba/medium` | Edinburgh DataShare 10283/3270 — **CC BY 4.0** |

Each voice's training dataset carries its own licence, which the repository-level MIT tag
does not override, so JawnOS ships only cleanly-permissive voices (public domain or CC BY —
never NC or ND). Two earlier voices were dropped for exactly this reason:
`en_US-amy-medium` (dataset "see URL") and `en_US-ryan-medium` (**CC BY-NC-SA 4.0**,
non-commercial). A voice removed from `say_voices()` is deleted from `voices/` and pruned
from every device by `voice_sync`.

The two CC BY 4.0 voices require attribution: the dataset, author, and licence
are recorded in `docs/voice-attribution.md`, and `voice_sync` writes the same
notice to `~/jawnos/voices/ATTRIBUTION.md` on every device.

### 2.3–2.5 Fonts

- `jt/NotoSansBold15.h` and `jt/NotoSansBold36.h` are the Noto Sans family (Bold),
  licensed **OFL-1.1** by Google/Noto. The headers carry no attribution of their own; the
  font name is in the array identifier and matches Noto Sans.
- `jw/fonts/clock_font_72.c` states it was "generated from Montserrat-Medium.ttf by
  tools/lv_font_digits.py". The Montserrat typeface is **OFL-1.1**.
- The watch's `lv_font_montserrat_*` fonts come from LVGL. The **Montserrat typeface is
  OFL-1.1**; the LVGL library that bundles the converted tables is **MIT** and is fetched
  by the PlatformIO build (see the dependency note below).

### 2.6–2.8 TFT_eSPI smooth fonts

The three smooth-font headers are **byte-identical** to the fonts in TFT_eSPI's
`examples/Smooth Fonts/FLASH_Array/Unicode_test/` example (the md5s match
upstream): `Final_Frontier_28.h`, `Latin_Hiragana_24.h` and
`Unicode_Test_72.h`. TFT_eSPI is **BSD-2-Clause** (its “FreeBSD License”),
Copyright (c) Bodmer; the text travels with the sketch as
`jt/TFT_eSPI-LICENSE.txt`. The headers' own comments name only the vlw-to-array
tool, which is why they looked unattributed.
### 2.19 js-dos

`public/js/dos/` carries the browser DOS player used by the games shelf on a
desktop or a phone. The files are the unmodified js-dos 8.3.0 distribution and
the emulators 8.2.1 modules it loads (`wdosbox`, `wlibzip`); the game itself is
never part of the bundle.

- **js-dos** is Copyright Alexander Guryanov and is licensed **GPL-2.0**
  (`package.json`: `"license": "GPL-2.0"`). Release: tag `v8.3.0` at
  https://github.com/caiiiycuk/js-dos.
- **emulators** is the same author's WebAssembly DOSBox build, also
  **GPL-2.0**; js-dos 8.3.0 declares `emulators` 8.2.1. Release:
  https://github.com/caiiiycuk/emulators.
- The full GPL-2.0 text travels beside the files as
  `public/js/dos/COPYING`; `public/js/dos/SOURCE.txt` names the upstream
  versions and is the source offer for the binaries. This repository already
  carries the same licence at `docs/licenses/runtime/GPL-2.0.txt`.
- The files are fetched into the tree from the npm/CDN distribution and are
  not edited. `t/233-games-library.t` pins their names and the player's
  options, and `t/99-untested.t` treats the folder as vendored code.

### 2.20–2.23 Office preview libraries

`public/js/office/vendor/` carries the read-only parsers the Office app loads on
demand. The files are the unmodified npm distribution builds; the app fetches
nothing else for them.

- **JSZip 3.10.1** — https://github.com/Stuk/jszip — **MIT** — `jszip.min.js`.
  Required by docx-preview.
- **docx-preview 0.4.1** — https://github.com/VolodymyrBaydalka/docxjs —
  **Apache-2.0** — `docx-preview.min.js`. The `.docx` renderer.
- **SheetJS Community Edition 0.18.5** — https://github.com/SheetJS/sheetjs —
  **Apache-2.0** — `xlsx.full.min.js`. The workbook reader.
- **PDF.js 3.11.174** — https://github.com/mozilla/pdf.js — **Apache-2.0** —
  `pdf.min.js` and `pdf.worker.min.js`. The PDF canvas viewer; the worker parses
  the file and the pages are drawn to canvases, not a native PDF plugin.
- **pdf-lib 1.17.1** — https://github.com/Hopding/pdf-lib — **MIT** —
  `pdf-lib.min.js`. The Office PDF surface's structural writer: it reorders,
  deletes and rotates pages, carries form values and draws the house marks into
  the new copy. PDF.js remains the renderer; pdf-lib never parses a page for
  display.
- The Office app loads each file only when a preview of that kind opens, and
  `t/99-untested.t` treats the folder as vendored code.

### 2.9–2.13 JavaScript libraries

These are loaded by `templates/layouts/manager.html.ep:13,205-209`; the gate,
homepage and locked layouts load jQuery and numeral too. All are unmodified
except for the minified Touch Punch build.

Each file's copyright line, followed by the shared MIT text:

- **jQuery 3.6.1** — Copyright OpenJS Foundation and other contributors, https://openjsf.org/
- **jQuery UI 1.13.2** — Copyright jQuery Foundation and other contributors, https://jquery.org/
  (includes the Smoothness theme images under `public/css/images/`)
- **numeral.js 2.0.6** — Copyright (c) 2012 Adam Draper
- **Moment.js 2.29.4** — Copyright (c) JS Foundation and other contributors
- **jQuery UI Touch Punch 0.2.3** — Copyright 2011–2014, Dave Furfero
  (dual MIT / GPL-2.0; used here under MIT)

> Permission is hereby granted, free of charge, to any person obtaining a copy of
> this software and associated documentation files (the "Software"), to deal in
> the Software without restriction, including without limitation the rights to
> use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
> of the Software, and to permit persons to whom the Software is furnished to do
> so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all
> copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
> IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
> FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
> AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
> LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
> OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.


### Firmware assets bundled as C headers (outside the font scope)

The watch firmware also embeds model weights as C headers, generated from `.tflite` files
under `~/jawnos-fw/models/`:

- `jw/vad_model.h` — the `vad.tflite` model from
  https://github.com/esphome/micro-wake-word-models (v2), **Apache-2.0**; the text is
  `jw/Apache-2.0.txt`, and the attribution is `jw/NOTICE.txt`.
- `jw/hey_jawn_model.h`, `jw/jawn_do_model.h` — **JawnOS-trained** models (the Colab
  recipe is `docs/jawn_do_colab.ipynb`), first-party under BSD-2. The training framework,
  microWakeWord (https://github.com/kahrendt/microWakeWord), and the on-device runtime,
  TensorFlow Lite Micro (https://github.com/tensorflow/tflite-micro), are **Apache-2.0**.

### 2.14 JawnOS Android host app (BSD-2-Clause)

The app now lives at `android/` in this repository. It began as a fork of Termux's
`termux-app` (base tag `v0.118.3`); the last termux-derived app files
(`JawnInstaller`, `CrashUtils`, `UserAction`) and six byte-identical resources were
rewritten from scratch on 2026-12-30, and `jawnos-shared`'s Oracle
GPLv2-with-Classpath filesystem classes were removed and replaced by
`FileTypes`' direct `Os.stat`/`Os.lstat` checks. The app module is BSD-2-Clause;
the APK still carries separate GPL-3.0/LGPL runtime executables as jniLibs (see
2.1e and 2.29/2.30), whose notices remain in the APK.

- Source: `android/` at https://github.com/jonathanferwerda/jawnos (`working`
  branch). `scripts/app_publish.pl` records the exact commit a build came from in
  `releases/app_release.json` and `server/downloads.json` (`sourceCommit`), and a
  commit archive is available at
  `https://github.com/jonathanferwerda/jawnos/archive/<sourceCommit>.tar.gz`.
  Old GPL-3 APK releases remain at https://github.com/jonathanferwerda/termux-app
  (branch `jawnos`).
- Licence text: `android/app/src/main/assets/licenses/BSD-2-Clause.txt`,
  `GPL-3.0.txt` and `Apache-2.0.txt`, also inside the APK under
  `assets/licenses/`.
- Notices: `android/app/src/main/assets/licenses/NOTICE.md` lists the Apache-2.0
  components (AndroidX, Guava, Markwon, android-smsmms), the BSD-3-Clause
  `libtailscale`, the bundled runtime binaries, and the download archive's
  licences.

### 2.15 Runtime archives (mixed licences)

`jawnrt-*.zip` are built by `scripts/runtime_build.pl` and `runtime_zip.pl` from
Termux packages and are redistributed as release assets; the app downloads the
archive pinned in `app/src/main/assets/jawnrt.json`. They aggregate separate
programs, each under its own licence:

- bash, coreutils, findutils, sed, grep, gawk, rsync — **GPL-3.0**
- git — **GPL-2.0-only**
- ffmpeg — **LGPL-2.1-or-later**, or GPL if the build enables GPL-only codecs
- perl — **Artistic-1.0 or GPL**
- openssl — **Apache-2.0**; sqlite3 — **public domain**; curl — **curl licence**
- OpenSSH — **BSD**; zip — **Info-ZIP**; xz — **public domain**; zstd — **BSD**
- ImageMagick — **ImageMagick licence**
- ripgrep — **MIT or Unlicense**

The corresponding source for each program is the Termux recipe and the upstream
release at the version named in the pin
(https://github.com/termux/termux-packages). Keep the pin with the archive: the
archive is only compliant while its exact versions can be rebuilt from those
recipes.

Every archive built by `scripts/runtime_zip.pl` copies
`docs/licenses/runtime/` into `licenses/` at the archive root, because the
runtime is a stripped Termux prefix with no `share/doc` of its own. The notice
there names each component and the text to read.

### 2.18 First-party assets recorded for review

These are JawnOS's own works (BSD-2), listed because they are the assets most
often mistaken for third-party material:

- `public/images/cards/*.png` — the “Deck of Jawn!” tarot deck, hand-drawn in
  pencil crayon and scanned by Jonathan Ferwerda. No third-party deck art is used.
- `public/sounds/alarms/*.mp3` and the hand-recorded `public/sounds/notifications/*.mp3` — written
  and recorded by Jonathan Ferwerda. The four generated chimes (`bell.mp3`,
  `marimba.mp3`, `soft-pulse.mp3`, `tri-tone.mp3`) are original tones synthesised
  for this tree and released CC0; `public/sounds/CREDITS.md` records the
  provenance and the free sources a future sound may come from.
- `public/js/manager/twirl/*.js` — an original falling-block implementation with
  original art (the brick wall and the house palette). The genre's rules are not
  copyrightable and no Tetris art, palette or naming is used.
- `public/images/make believe/*`, `public/images/decipherable/*`,
  `public/images/jbuttons/*`, `public/images/studio/*`,
  `public/images/palette/*`, `public/images/jonathans/*` — original hand-drawn
  artwork.

### 2.17 Residual notes

- Both core runtimes (aarch64 and x86_64 0.1.1751) now carry `licenses/`. The
  optional parts (0.1.1750) predate the injection and will carry it on their
  next build; the same texts are attached to the release as
  `jawnrt-licenses.tar.gz` until then.
- The three TFT_eSPI smooth fonts are covered by TFT_eSPI's FreeBSD licence, but
  the typefaces they were converted from are not named upstream. If you want to
  remove even that ambiguity, regenerate `Final_Frontier_28` from Montserrat
  (OFL-1.1); the other two are used only by the Unicode test screen.
- `android/app/dev_keystore.jks` is the **debug** signing key, not the release
  key, and `android/app/build.gradle` uses it for the debug build. It is public
  by design; the release key is `.secrets/jawnos-release.jks` and stays
  gitignored.
- Publishing from a dirty `android/` tree still warns rather than refusing, so
  commit `android/` before a publish to keep `sourceCommit` exact.

---

## 3. Dependencies JawnOS does NOT redistribute

The apt / pacman / Termux packages and the CPAN Perl modules listed in
`scripts/jawnos_deps.pl` are **not** bundled or redistributed by JawnOS. They are installed
by the user from their own distribution's repositories (or from CPAN), under those
projects' own licences, and are therefore out of scope for this file. This includes the
command-line tools (Perl, OpenSSL, SQLite, curl, FFmpeg, ImageMagick, Tesseract, SoX,
espeak, …), the desktop extras (Qt WebEngine/PySide6, Qt Wayland, WebKitGTK,
GStreamer), and the Perl modules (Mojolicious, Minion, CryptX, …).

The exception is the desktop image built by `desktop/mkosi`: it installs Debian
packages and redistributes them inside the image. Each package carries its own
`/usr/share/doc/<pkg>/copyright` in the image, and the image also carries this
file and `docs/licenses/`. The firmware's PlatformIO-managed libraries (LVGL,
TFT_eSPI, TinyGPS++, tflite-micro, etc.) are fetched by the build rather than
committed here; only the headers and models enumerated in section 2 are
actually redistributed.

---

## 4. How to refresh / verify

Re-run these against upstream before relying on this file:

```sh
# JawnOS's own licence
head -3 LICENSE

# Piper engine + its bundled libraries (repo licence; note it is archived and MIT)
curl -s https://api.github.com/repos/rhasspy/piper | grep -A3 '"license"'
curl -s https://raw.githubusercontent.com/rhasspy/piper/master/LICENSE.md | head -3
curl -s https://api.github.com/repos/espeak-ng/espeak-ng        | grep '"spdx_id"'   # GPL-3.0
curl -s https://api.github.com/repos/microsoft/onnxruntime      | grep '"spdx_id"'   # MIT
curl -s https://api.github.com/repos/rhasspy/piper-phonemize    | grep '"spdx_id"'   # MIT
curl -s https://api.github.com/repos/mush42/libtashkeel         | grep '"spdx_id"'   # MIT
# vendored build version:
voices/piper/piper --version

# Voice models: canonical repo is the MODEL repo, not the /datasets/ path
# (the /datasets/ URL currently returns HTTP 401 for anonymous access)
curl -sL https://huggingface.co/rhasspy/piper-voices/raw/main/README.md | sed -n '1,3p'
curl -sL https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/ljspeech/medium/MODEL_CARD
curl -sL https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_US/libritts_r/medium/MODEL_CARD
curl -sL https://huggingface.co/rhasspy/piper-voices/raw/main/en/en_GB/alba/medium/MODEL_CARD

# Fonts
curl -s https://api.github.com/repos/notofonts/noto-fonts   | grep '"spdx_id"'   # OFL-1.1
curl -s https://api.github.com/repos/JulietaUla/Montserrat  | grep '"spdx_id"'   # OFL-1.1

# Firmware model framework
curl -s https://api.github.com/repos/kahrendt/microWakeWord | grep '"spdx_id"'   # Apache-2.0
```

The three smooth-font headers in 2.6–2.8 are byte-identical to TFT_eSPI's
`Unicode_test` example; re-verify with
`https://github.com/Bodmer/TFT_eSPI/tree/master/examples/Smooth%20Fonts/FLASH_Array/Unicode_test`.
