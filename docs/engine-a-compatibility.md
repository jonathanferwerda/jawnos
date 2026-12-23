# Engine A compatibility — slice 0

**Status:** slice 0 inventory, 2026-12-23. **A destination:** the JawnOS-owned
web engine that must render the current HTML/CSS/JS WebUI on table, laptop and
phone. **B checkpoint:** the native engine spine in
`docs/compositor-backed-engine.md`; this file is the A compatibility matrix and
acceptance plan and does not change B's slices.

Related: `docs/compositor-backed-engine.md` (A destination, B checkpoint, slice
0 and slice 4), `docs/webengine-interface.md` (capability record and degradation
rules), `docs/roadmap.md`.

`scripts/webui_api_inventory.pl` scans `public/js`, `templates` and the desktop
bridge JS for the browser APIs below. Run it with `--json` for the machine
form. The counts include vendored code (`public/js/dos`, `public/js/office/vendor`,
jQuery, ...) and tests/fixtures; read them as evidence of "the current WebUI
uses this and here is where", not as a size budget.

## 1. Baselines

| Machine | Session / engine | Measurement | State |
| --- | --- | --- | --- |
| table | Sway/Wayland, i5-6500T, Skylake HD 530 (`0x1912`), Qt WebEngine 6.14 | renderer ~49% + app ~34% of one core while idle; Skylake is sent to the software path (`--disable-gpu --disable-gpu-compositing --use-angle=swiftshader`) | measured in `docs/compositor-backed-engine.md` §1 |
| laptop | XFCE/X11, i5-1235U, Iris Xe (`0x46a8`), Qt WebEngine 6.14 | renderer 23–50% CPU, ~920 MB RSS; 3 s trace = 2.1 s idle main thread, ~40 ms JS, ~9 commits/s | measured in `docs/compositor-backed-engine.md` §1 |
| phone | Android 17, SM-S721W, WebView 159.0.8154.107, JawnOS app 0.118.543 foreground | **measured 2026-12-23, foreground idle 30 s:** app process ~14.0% avg CPU (max 29%), WebView sandboxed process ~10.8% avg (max 41%) of one core; TOTAL PSS 323–327 MB app + 187 MB WebView sandbox; screen awake, USB powered | measured below; background/active/battery **TO MEASURE** |

Phone baseline commands (run on the phone/adb host; replace `<pkg>` with the
applicationId from `~/jawnos-app/termux-app/app/build.gradle`):

```sh
adb shell dumpsys meminfo <pkg>
adb shell top -b -n 30 -d 1 | grep <pkg>
adb shell dumpsys gfxinfo <pkg> framestats
```

### Phone baseline — measured 2026-12-23

Device/app facts: SM-S721W, Android 17, WebView `com.google.android.webview`
159.0.8154.107, JawnOS app version 0.118.543 (versionCode 1541), USB powered,
screen awake; the foreground activity was the JawnOS launcher/WebView.

Method: resolved the app package from `adb shell dumpsys window` (current
focus) and its pid; ran `adb shell top -b -n 31 -d 1` (30 one-second samples)
and averaged the `%CPU` column for the app pid and its WebView sandboxed
process; read `adb shell dumpsys meminfo <pkg>` twice. `top` values are on the
per-core scale (100% = one core; Android's total line uses 1000% across the
phone's cores).

| Reading | Result |
| --- | --- |
| App process CPU | **14.03% avg** of one core (min 0, max 29) over 30 samples |
| WebView sandboxed process CPU | **10.84% avg** of one core (min 0, max 41) over 30 samples |
| Combined WebView cost | ~**25% of one core** average while the app is foreground and idle |
| App `TOTAL PSS` | **323,035–326,986 KB** (~315–319 MiB) across two reads; `TOTAL RSS` 378,325–398,085 KB |
| WebView sandbox `TOTAL PSS` | **186,839 KB** (~182 MiB), `TOTAL RSS` 250,184 KB |
| App `WebViews` | 2; graphics `EGL mtrack` 83,873 KB + `GL mtrack` 35,360 KB |

Still **TO MEASURE**: active interaction, home/background, and screen-off
battery cost. The app was left foreground after the sample.

Desktop baseline commands remain the house audit tools:
`scripts/webui_audit.pl --seconds 30` (with `--json` and the client-tree
options) beside `scripts/power_audit.pl`; focus the window before judging the
focus-gated path. The roadmap targets stay < 3% idle CPU and < 800 MB PSS for
the whole tree (`docs/roadmap.md`).

## 2. Browser-API inventory

From `perl scripts/webui_api_inventory.pl` (709 files scanned; vendored
`public/js/vendor` and `public/js/office/vendor` trees and `.wasm` binaries are
skipped; counts are regex matches / files containing at least one match):

| Feature | Key | Matches / files | Evidence samples | House impact / A requirement |
| --- | --- | --- | --- | --- |
| DOM / jQuery | `dom_jquery` | 14997 / 317 | `public/js/chunks/backgroundprinter.js`, `public/js/manager/windows.js` | The whole page DOM, events, jQuery selectors. A must run the current bundled JS/DOM or the house UI protocol replaces it. |
| Canvas 2D | `canvas_2d` | 145 / 65 | `backgroundprinter.js`, `timelineprinter.js`, `public/js/chunks/clockfac*.js` | Backdrop, timeline, clock, calendar, games, charts. Must be hardware/CPU-tested in the A engine. |
| WebGL / WebGL2 | `webgl` | 8 / 4 | `public/js/dos/js-dos.js`, `public/js/manager/guide_feedback.js`, `public/js/manager/travel/03_near3d.js` | DOS emulator and 3D previews; check if legacy/optional or required. |
| RTCPeerConnection | `rtc_peer_connection` | 14 / 5 | `public/js/manager/jp/01_watcher_webrtc.js`, `junderground/01_junderground_iife.js`, `remote/02_webrtc.js` | Screening, calls, remote screen. A web engine with no RTC needs the `jawn-video`/sidecar shim or a legacy view. |
| RTC data channel | `rtc_data_channel` | 1 / 1 | `public/js/manager/remote/02_webrtc.js` | Remote desktop data channel. |
| getUserMedia | `get_user_media` | 42 / 14 | `public/js/manager/camera.js`, `face_tracking.js`, `jp.js` | Camera, gestures, scanning, calls. Needs camera permission and capture bridge. |
| getDisplayMedia | `get_display_media` | 28 / 6 | `public/js/manager/jp.js`, `junderground/01_junderground_iife.js`, `screen_sources.js` | Screen share / remote; must be probed or shimmed. |
| MediaSource / MSE | `media_source_mse` | 18 / 1 | `public/js/music.js` | Music playback. The house already has `jawn-video`; a JS shim or native video path may replace browser MSE. |
| WebAudio | `web_audio` | 105 / 21 | `public/js/manager/junderground/01_junderground_iife.js`, `public/js/dos/js-dos.js` | Calls, music, synthetic audio; reuse `jawn-audio` where possible. |
| Audio / video elements | `audio_video_elements` | 92 / 41 | `public/js/images.js`, `public/js/manager/camera.js`, `public/js/manager/editor.js` | Media playback and native video embed contract. |
| WebSocket | `websocket` | 35 / 16 | `public/js/manager/websocket.js`, `mailbox.js` | The Manager live socket and per-window streams; A must carry WebSocket (or a native equivalent). |
| fetch / XHR | `fetch`, `xmlhttp_request` | 90 / 39, 34 / 14 | `public/js/dos/emulators/*`, manager routes | Almost every app; standard HTTP(S) with the ticket cookie and CSRF guard. |
| Service worker | `service_worker` | 5 / 2 | `public/js/manager/manager.js`, `public/js/universal/09_webui_diag.js` | Registration is already guarded; verify `navigator.serviceWorker` parity or a no-op path. |
| IndexedDB | `indexed_db` | 20 / 8 | `public/js/device.js`, `public/js/manager/idb.js` | Offline/per-device state. |
| localStorage / sessionStorage | `local_storage`, `session_storage` | 725 / 143, 133 / 42 | `backgroundprinter.js`, `padlock.js`, `homepage.js` | App state, window layout, theme. Must share the same origin/profile across A's views. |
| WebAuthn / credentials | `webauthn` | 42 / 8 | `public/js/manager/security/01_house_key.js`, `public/js/store/register.js` | Passkeys and security; `engine.py` already has a `webauthn` capability slot. |
| File / Blob API | `file_api` | 83 / 48 | `public/js/dos/emulators/*.wasm`, `public/js/dos/js-dos.js` | File pickers, uploads, Office/PDF/preview; needs a host file dialog on desktop and Android. |
| Notification API | `notification_api` | 0 / 0 | — | The page uses its own notices and the native bridge; do not require browser `Notification`. |
| JawnDesktop bridge | `jawn_desktop_bridge` | 31 / 9 | `public/js/manager/eye_tracking.js`, `public/js/manager/manager/11_lock_session.js`, `public/js/manager/packages.js` | The app key, peer windows, media, permissions and lock; A must inject the same contract. |
| `webkit.messageHandlers` | `webkit_message_handlers` | 31 / 11 | `public/js/manager/eye_tracking.js`, `public/js/manager/junderground/01_junderground_iife.js`, `public/js/manager/keyboard.js` | Both shells install this shim; A's host must provide it. |
| JawnBrowse | `jawn_browse` | 3 / 1 | `public/js/manager/internet.js` | External Browse launcher; host-side action, not engine. |
| Web Worker | `workers` | 1 / 1 | `public/js/dos/emulators/emulators.js` | Legacy DOS/PDF workers; check whether A can host them or keep those views on a fallback. |
| WebAssembly | `web_assembly` | 17 / 3 | `public/js/dos/emulators/*.js` | DOS emulators; candidate for legacy/fallback view. |
| EventSource | `event_source` | 0 / 0 | — | Not used. |
| Clipboard | `clipboard` | 65 / 13 | `public/js/manager/chat/01_lorawan.js`, `public/js/manager/configure/06_watch_pay.js` | Copy/paste from tools; needs a host clipboard permission on desktop and Android. |
| Fullscreen | `fullscreen` | 41 / 11 | `public/js/manager/gaze_tracking.js`, `public/js/manager/keyboard/03_editor_switcher.js` | Fullscreen video/pads; compositor and Android window flags. |
| Drag and drop | `drag_drop` | 341 / 107 | `public/js/chunks/assistant.js`, `backgroundprinter.js` | In-page window dragging and file drop; pointer/touch mapping. |
| contenteditable / IME | `ime_contenteditable` | 101 / 41 | `public/js/manager/chat/03_photos.js`, `public/js/manager/clock.js` | Text entry and IME; must be tested with soft keyboard on phone. |
| Android native bridges | — (app repo) | TO INVENTORY | `~/jawnos-app/termux-app` Java bridges: SMS, contacts, camera, location, audio, notifications | A must call the same JNI/JS bridge contract; reuse existing classes, do not rewrite them in the engine. |

**Reading of the matrix:** DOM/jQuery, canvas 2D, WebSockets/fetch, storage and
the house bridge are the non-negotiable core. RTC, display capture, MSE, WebGL,
WebAssembly and Workers are the gap-prone rows; each needs a measured Servo
answer and a fallback decision. DOS/Office vendor code is the clearest candidate
to keep on a legacy content view until the A engine covers it.

## 3. Servo spike plan (time-boxed)

Servo is the leading candidate foundation for A: a Rust web engine with Linux
and Android support, WebGL/WebGPU, WebView API work in progress, and
`servo-gtk`/`tauri-runtime-verso` embeddings; 0.9.0 shipped December 2026. Its
JS runtime is SpiderMonkey (C++), so the spike must treat Rust as the engine/host
language, not a pure-Rust promise.

1. **Build (table and laptop).** Pin a Servo commit and build `servoshell` and
   the embedding path (`servo-gtk` or `tauri-runtime-verso`) against the existing
   Rust toolchain; record commit, build time, OS packages and binary size.
2. **Load the real Manager.** Open the ticket URL
   (`https://<manager>/box_office/<uuid>?s=<token>`) or an equivalent test
   profile, confirm the session cookie, the `/manager` redirect, the live
   WebSocket, and the page's console errors. Record startup time, CPU/PSS idle
   and active, and frame pacing with `scripts/webui_audit.pl` if the probe can
   reach the A view.
3. **Bridge.** Inject the desktop marker and bridge (`window.JawnDesktop`,
   `window.webkit.messageHandlers` shim, `JawnBrowse`, app key signing path,
   permissions/screen capture, downloads/notifications) and exercise one real
   action (app login, peer window, media keep-awake or video embed).
4. **Compatibility harness.** Run one test page per matrix row: canvas 2D and
   WebGL, RTCPeerConnection/data channel, getUserMedia/getDisplayMedia, MSE and
   WebAudio, WebSocket/fetch, service worker/IndexedDB/localStorage, WebAuthn,
   file picker/download, clipboard/fullscreen, contenteditable/IME, Workers and
   WebAssembly. Mark each PASS / FAIL / SHIM-NEEDED with the exact build.
5. **Android.** Cross-compile Servo for the app's ABI and NDK (the app currently
   uses NDK r30; Servo's README names NDK 28.2/29, so verify the toolchain first),
   render into a `SurfaceView`/`ANativeWindow` or the Android servoshell, wire
   the existing Java JNI bridges from `~/jawnos-app/termux-app`, and repeat the
   harness on the phone including touch, soft keyboard/IME and lifecycle.
6. **Measure and decide.** Compare CPU/PSS/startup idle and active against the
   Qt WebEngine, WebKitGTK and Android WebView baselines. Record a written
   Go/No-Go at the 3-month gate.

**Go/No-Go criteria:** the real Manager loads and logs in; the house bridge
works; the non-negotiable matrix rows pass (or have a concrete house-shim plan
using `jawn-video`/`jawn-audio`); Android is viable on the table's and phone's
toolchains; idle CPU/PSS are at or below today's figures or have a credible
path; the maintenance/fork cost is acceptable. A No-Go re-plans the A
foundation before more time is spent.

**License and contribution policy:** Servo is MPL-2.0. Servo's documented
no-AI contribution policy forbids AI-generated code, prose, issues and pull
requests; our changes stay in JawnOS crates or a JawnOS fork, and any upstream
patch must be human-authored and human-verified. Do not post AI-generated
issues or pull-request text to Servo.

## 4. Open questions and next measurements

- Phone background/active and battery cost (TO MEASURE) — foreground idle is
  measured above; the next sample should cover background/home and active use.
- Which matrix rows are actually required in v1: DOS/WebAssembly/WebGL and
  Office vendor code may stay on a legacy content view; confirm with usage.
- Can `jawn-video`/`jawn-audio` replace RTC/MSE/WebAudio in the page, or does A
  need a real WebRTC/MSE implementation? The spike's harness answers this.
- Servo Android build against the app's NDK and existing JNI bridge classes —
  probe first; do not assume the documented NDK version matches the app.
- The runtime matrix harness (one page per row) and the phone measurement
  runbook belong in the same slice; `scripts/webui_api_inventory.pl` is the
  static half.
