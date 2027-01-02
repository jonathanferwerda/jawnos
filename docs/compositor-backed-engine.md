# Compositor-backed engine — design note

**Status:** active, 2026-12-23. **A (destination):** a JawnOS-owned engine that
renders the current HTML/CSS/JS WebUI on table, laptop and phone.
**B (checkpoint):** the native engine spine — scene, damage, idle, text, input
and platform hosts — and one real native screen on all three machines.

The compositor stays C/wlroots and composites engine surfaces; it does not grow
a UI renderer. The language is chosen per component: Rust for the engine spine
unless a component's ecosystem makes C or C++ the better tool, C for the
compositor, assembly only for a measured hot loop. The seam is language-neutral
(Wayland surfaces/dmabuf, Android `ANativeWindow`/JNI, JSON/line IPC) so A can
be Rust, C++ or a mix without rewriting B.

Related: `docs/jawnos-compositor-handoff.md` (the compositor and its contracts),
`docs/desktop-wayland.md` (the session), `docs/webengine-interface.md` (the
engine capability record), `docs/workspace-per-window-apps.md` (window identity
and per-window state), `docs/engine-a-compatibility.md` (A matrix and
acceptance plan), `docs/roadmap.md`.

## 1. The measured problem

The page is idle in JavaScript; the cost is engine composition and full-surface
repaint, not app logic. Measured 2026-12-22 on the two desktop machines:

| Machine | Session / GPU | What was measured |
| --- | --- | --- |
| table | Sway/Wayland, i5-6500T, Skylake HD 530 (`0x1912`) | Qt WebEngine renderer ~49% + app ~34% of one core while idle. `gpu.py` deliberately sends weak integrated Intel to the software path: `_INTEL_WEAK_RANGES` covers Skylake (`desktop/jawnos_desktop/gpu.py:114-118`), and `prepare_env` picks `--disable-gpu --disable-gpu-compositing --use-angle=swiftshader` (`:389-396`, `:97-104`). Full-screen raster and compositing run on the CPU. |
| laptop | XFCE/X11, i5-1235U, Iris Xe (`0x46a8`) | Qt WebEngine renderer 23–50% CPU, ~920 MB RSS; a 3 s trace showed 2.1 s idle main thread, only ~40 ms JS, and ~9 commits/s. The GPU path is selected. |

The phone is Android WebView (`JawnWebViewActivity`/`JawnAppActivity` in the
app repo) with JNI bridges for SMS, contacts, camera, location and audio. All
three clients are Chromium-family today, so one engine is also a unification
win; the phone baseline still has to be measured.

The page itself is quiet: 958 DOM nodes, 33 MB JS heap, no `requestAnimationFrame`
loop and no CSS animation. The full-screen `JawnView` (`desktop/jawnos_desktop/qt_shell.py:1739`,
created around `:2047`) holds the backdrop canvas (`templates/manager.html.ep:27`,
`public/js/chunks/backgroundprinter.js:89-105`), the in-page window layer
(`.wind` elements, `public/js/manager/windows.js:796`) and every app view in one
surface. On mains, `desktop/jawnos-desktop:47-52` disables Chromium's background
and occlusion throttling so the page's sockets keep working behind another
window; that also lets the full-surface compositor keep committing.

The focus-gated JS pause landed as v0.1.6844 (`public/js/universal.js:53`,
`public/js/manager/manager/07_timeshift.js:476-477`; the backdrop watchdog is
now 30 s and skips hidden pages at `backgroundprinter.js:114-150`). That removes
page-side work out of focus, but it cannot make Chromium stop compositing the
whole surface, and it does nothing about a hidden native window covering the
page.

The compositor already has the pieces the engine needs: one wlroots scene graph
(`desktop/compositor/main.c:1524-1527`), damage-committed frames
(`main.c:932-943`), a pure window model (`desktop/compositor/wm.c`), per-window
capture (`main.c:480-531`), and a one-line JSON IPC (`desktop/compositor/ipc.h:20-32`,
`desktop/jawnos_desktop/compositor_ipc.py`). It sees the whole page as one
toplevel (`jw_is_page_app`, `wm.c:13-19`); in-page windows are DOM, so native
windows cannot interleave with them and the compositor cannot tell the engine
which window is hidden or covered (`docs/jawnos-compositor-handoff.md`, "Known
gaps / next slices").

## 2. Two layers: A (web engine) and B (engine spine)

```mermaid
flowchart TB
  Manager["JawnOS Manager · Perl/Python · routes · app key · bridge"]
  Host["jawn-engine-host · windows · damage · input · lifecycle"]
  subgraph Spine["B · engine spine"]
    Scene["jawn-scene · retained scene · text · damage · zero idle"]
    Proto["jawn-protocol · state and actions"]
  end
  subgraph Web["A · web engine (Servo candidate)"]
    WebView["jawn-web · current HTML/CSS/JS · bridge · profiles"]
  end
  Comp["jawnos-compositor · wlroots C · window policy / input / output"]
  Android["Android app · SurfaceView / JNI bridges"]
  Manager --> Host
  Host --> Scene
  Host --> WebView
  Scene --> Comp
  WebView --> Comp
  Host --> Android
```

**B is the shared spine and the first checkpoint.** It owns the host, retained
scene, damage/idle rules, input, text, protocol and the Wayland and Android
adapters. It gives an immediate CPU win and proves the same code on table,
laptop and phone. B is not the final product: after its checkpoint, effort goes
to A, not to moving more screens away from the WebUI.

**A is the web engine.** Rendering arbitrary HTML/CSS/JS means a browser-class
engine. JawnOS is building its own `jawn-web` engine (`engine/crates/jawn-web`)
in Rust on the B spine: the first slice parses HTML and CSS, resolves a small
cascade, lays out blocks and inline text and paints into the retained scene.
Script execution, networking, forms, media, security and the rest of the house
compatibility matrix are later slices.

Existing engines — Qt WebEngine, WebKitGTK, WPE WebKit and Android WebView —
remain the **reference, baseline and fallback** content views. A window can be
hosted by a legacy engine while `jawn-web` climbs the compatibility matrix.

### The seam

The content view contract gives the host, compositor and engine these facts in
the vocabulary `engine.py` already uses:

- **identity:** window id, app, desk, title and semantic size
  (`docs/workspace-per-window-apps.md`, `docs/workspaces-house.md`);
- **visibility and focus:** from the compositor's real scene stack, not a DOM
  `blur` event — hidden or fully occluded views stop producing frames;
- **damage:** the dirty rectangle the view asks to update; the compositor
  redraws only damage and stays idle otherwise;
- **capabilities:** `rtc`, `getUserMedia`, `displayCapture`, `bridge`, `profiles`,
  `downloads`, `serviceWorkers`, `virtualScreen` and codecs, probed per build and
  degraded per `docs/webengine-interface.md` §4. The registry stays
  `desktop/jawnos_desktop/engine.py:104-134` / `:140-175`;
- **input:** pointer, keyboard, touch and IME from the compositor seat or the
  Android view to the focused surface;
- **capture:** the existing per-window `snapshot` path and Guide `--read` keep
  working, now per view as well as per native toplevel.

House APIs stay out of the engine: the app key, peer windows, Browse, media
keep-awake and video embed remain in `desktop/jawnos_desktop/bridge.py` and the
Manager; media/RTC work can use the existing Rust `jawn-video`/`jawn-audio`
engines behind JS shims where the web engine lacks the platform API. `wm.c`
remains pure and unit-tested; IPC stays one line JSON; the Sway and XFCE
sessions remain fallbacks. The laptop stays on XFCE until the compositor session
is solid on the table (`docs/desktop-wayland.md`).

### Language rule

- **Rust** is the default for the engine spine: it fits the existing `engine/`
  workspace, builds native and Android `.so` with the NDK
  (`scripts/build_engine.pl --android`), and gives safe ownership of scene,
  damage and input state. `jawn-ui` is the first crate; `jawn-web` is A's own
  web engine crate (HTML/CSS/layout/paint first).
- **C** stays for the compositor and wlroots glue. The engine talks to it over
  Wayland surfaces/dmabuf and the existing IPC; it does not link wlroots.
- **C++** is allowed where its ecosystem is the best tool (text shaping, Skia/
  HarfBuzz/FreeType, a Servo embedding seam, Android NDK APIs).
- **Kotlin/Java** stays the Android app shell, permissions and existing native
  bridges; the Rust engine is a `.so` behind JNI/`ANativeWindow`.
- **Assembly** only after profiling names a hot loop; it is not a plan for the
  engine.
- The boundary stays language-neutral, so choosing a C++ component or a
  different web engine for A does not force a rewrite of B.

## 3. Options considered

| Candidate | CPU / memory | Fit and gaps | Verdict |
| --- | --- | --- | --- |
| **Servo** | Rust engine designed for embedding (lightweight/high-performance); Linux/Android; WebGL/WebGPU; 0.9.0 Dec 2026 | WebView API still in progress; RTC, capture, MSE, storage, downloads and Android bridges to probe; JS is SpiderMonkey (C++); no-AI upstream policy | Reference engine and prior candidate; kept as a measured oracle, not A's base |
| **Qt WebEngine** (current desktop) | Heavy multi-process; full-surface software compositing on the table; acceptable on the laptop GPU | Complete house matrix (RTC, capture, bridge); the Qt shell already owns it | Reference/fallback and baseline; not the v1 engine |
| **WebKitGTK 4.1/2.54** | Smaller GTK host/web process; Skylake-X11 software fallback (`gtk_shell.py:57-79`, `:89-117`) | Installed on table; RTC build-dependent, probed; GTK widget surface | Reference/fallback; A/B on both machines |
| **Android WebView** (current phone) | Chromium inside the app; current phone baseline to measure | Complete platform bridges via JNI; same Chromium family as Qt | Reference/fallback and bridge oracle |
| **WPE WebKit** | WebKit without GTK, EGL/dmabuf-friendly | Same WebKit platform/RTC caveat; packaging probe | Reference/fallback candidate if `jawn-web` needs an engine oracle or backend |
| **Ladybird** | Unmeasured on the house page | Not embeddable, incomplete media/RTC, no distro package | Deferred, as `engine.py` records |
| **Verso** | Servo-based browser | Archived; contributions integrated into Servo | Use Servo directly (`servo-gtk`/`tauri-runtime-verso`) |
| **CEF / Electron** | Same Chromium cost, larger bundle | No CPU advantage over Qt WebEngine | Not worth hosting |
| **Ultralight** | Lightweight HTML renderer | Commercial; partial web platform, no WebRTC/media stack | Only for simple panels, not the Manager |
| **JawnOS `jawn-web`** (own engine, chosen) | Rust; starts on the B retained scene with dependency-free HTML/CSS/layout/paint; browser breadth is a multi-slice build | DOM, CSS, a JS runtime, networking, media, security and platform APIs still to grow; legacy engines stay reference/fallback | **A's engine**; first slice landed (`engine/crates/jawn-web`) |
| **Native scene renderer (B)** | Cheapest for static chrome and simple screens | Hand-written UI, not web content | The engine spine and checkpoint; not a web engine |

**Decision (2026-12-23):** A is the destination and is JawnOS's own `jawn-web`
engine, built on the B spine; B remains the active checkpoint. Qt WebEngine,
WebKitGTK, WPE WebKit and Android WebView stay the measured reference, baseline
and fallback; Servo/WPE probes remain useful comparisons, not the choice.

### Locked decisions — `jawn-web` (2026-12-23)

These are settled before the DOM/script slice grows; the remaining questions
stay in §6.

- **JS runtime: `jawnjs`, our own Rust runtime.** `jawn-web` runs page script
  through `jawnjs` behind the neutral `JsRuntime` seam. The embedded C/C++ VM
  (V8/SpiderMonkey) was removed 2026-12-25; there is no C shim and no system
  JS library to link. A4.6 finishes `jawnjs` against the compatibility matrix.
- **House UI protocol replaces DOM/jQuery for the Manager's own UI.** House
  screens move to the declarative state/action protocol already in
  `engine/crates/jawn-ui/src/protocol.rs` (`UiState`/`UiItem` state lines and
  `UiAction` replies, as the Clock and coordinator screens use), so `jawn-web`
  does not need a browser DOM plus jQuery to run the bundled WebUI for JawnOS's
  own apps. HTML/CSS and the JS runtime still serve arbitrary web content and
  pages; the DOM grows only to the level page scripts require. Legacy Qt WebEngine
  and WebKitGTK keep running the current WebUI unchanged as the fallback until
  cutover. The generic Manager-side `UiState` streaming route is the next piece
  of this path.
- **DOS leaves the web UI (OS-level app).** The DOS emulator is pulled out of the
  WebUI and built as an OS-level app; the WebAssembly/WebGL/Workers rows it drove
  drop off `jawn-web`'s required v1 matrix (the remaining non-DOS WebGL uses are
  probed separately). Office vendor code is the remaining legacy-content-view
  candidate.
- **Multimedia is `jawn-video`/`jawn-audio`.** Video/audio playback, MSE,
  WebRTC/capture and WebAudio are handled by the existing Rust
  `jawn-video`/`jawn-audio` engines behind the seam with JS shims; `jawn-web`
  does not grow a native WebRTC/MSE/WebAudio stack. Canvas 2D and image decoding
  stay engine-side rendering.
- **As much as possible lives in the engine.** Browser-platform work (DOM/events,
  CSS/layout, JS runtime, fetch/XHR, WebSocket, cookies/storage, profiles, cache,
  downloads) is `jawn-web`'s; the host seam keeps house contracts only (app key,
  peer windows, Browse, media keep-awake, permissions, capture, video embed).
- **Multi-process.** `jawn-web` is multi-process: isolated sandboxed content
  processes beside the host, IPC for surface/input/state, crash containment and
  recovery, per-view/per-origin isolation — designed with the security model
  before it is exposed to untrusted content.
- **Rust text stack.** Web text uses a Rust shaping/rasterization/font stack (no
  Cairo/Pango/HarfBuzz/FreeType dependency for `jawn-web`); the B spine keeps
  the existing bitmap text for native chrome until a shared Rust stack replaces
  it.
- **Android reuses the existing JNI bridge classes.** The Rust engine builds as
  a `.so` behind `ANativeWindow`/JNI and calls the app's existing Java bridge
  classes (SMS, contacts, camera, location, audio, notifications, permissions),
  extending them only for new capabilities; no rewrite in the engine.
- **Qt WebEngine and WebKitGTK stay the legacy engines.** They (and Android
  WebView on the phone) remain the legacy fallback until cutover; no new
  reference-engine build or fork work is planned (Servo/WPE stay comparison
  oracles only).
- **Accessibility is a required exit row.** The accessibility tree
  (roles/names/states), keyboard focus/navigation, AT-SPI on Linux and Android
  accessibility are designed with the DOM/layout slices and audited before
  cutover.
- **Registers behind the engine seam.** `jawn-web` plugs into the `engine.py`
  registry with its capability probe and the degradation rules in
  `webengine-interface.md` §4, and into the slice-3 per-window content-view
  surface seam; legacy selection and rollback stay available.

## 4. Slices

### Slice 0 — Inventory and baselines

- Record table, laptop and **phone** baselines (idle focused/unfocused, active,
  CPU/PSS/wakeups) with `scripts/webui_audit.pl` and `scripts/power_audit.pl`;
  sample the phone WebView process too.
- Extract the WebUI's actual browser-API usage into the **compatibility matrix**
  for A: canvas 2D/WebGL, WebRTC, getUserMedia/getDisplayMedia, MSE/video/WebAudio,
  service workers, IndexedDB/localStorage, WebAuthn, downloads, notifications,
  custom protocols, file input, IME, accessibility and the Android JNI bridges.
  Each row gets a test page or harness so A can be measured, not guessed.
- Keep the cheap probes: `desktop/jawnos-desktop --probe`,
  `--engine webkit --probe`, and the table `JAWNOS_GPU=1` experiment under Qt
  6.14 on the Skylake HD 530. A stable GPU result updates `gpu.py` and its test;
  otherwise record the failure mode.
- Run the WebKitGTK Wayland probe on the table; its X11 Skylake fallback is
  explicit in `gtk_shell.py`, so do not assume the Wayland result.

The inventory and matrix live in `docs/engine-a-compatibility.md`
(`scripts/webui_api_inventory.pl` is the static scanner).

**Exit:** baseline table in that note (desktop and phone), the compatibility
matrix, and a measured WebKitGTK/GPU verdict.

### Slice 1 — Engine spine (B, started)

- `engine/crates/jawn-ui` (workspace member): pure retained scene, geometry,
  damage union, idle detection and a CPU fallback target; no wlroots, Qt,
  WebKit or JNI dependency. Landed: the renderer-target seam, an optional
  `gpu` feature with an offscreen wgpu renderer + readback test, an optional
  `wayland` feature with a `wl_shm`/xdg toplevel client adapter, and the
  dependency-free ARGB8888/damage mapping; the default build stays zero-dependency.
- Next on the same spine: the laptop host check and the Clock screen's
  CPU/PSS, input/IME and lifecycle measurements.
- Text, shapes, input, the Manager state/action protocol and the Android adapter
  landed 2026-12-23: `src/text.rs` paints a dependency-free 5x7 bitmap font as
  clipped runs through `RenderTarget`, `src/shape.rs` adds rounded rectangles
  and circles, and `Node` carries `Paint` plus `action`/`item_id` metadata with
  `Scene::hit_test`. `src/input.rs` models pointer/key/axis/touch events, evdev
  translation and a pure `InputState`; the Wayland adapter binds
  `wl_seat`/pointer/keyboard/touch and `WaylandHost::pump_input` feeds events
  into the host. `src/protocol.rs` over the in-tree `src/json.rs` is the
  one-line JSON state/action protocol: `Message::State` applies a screen
  snapshot to the scene, and clicks/keys/text on items queue `Message::Action`
  lines. `src/android.rs` behind the `android` feature converts the frame to
  `ANativeWindow_Buffer` formats/stride and wraps `ANativeWindow_fromSurface`
  plus lock/post for `AndroidHost`; the pure conversion tests run on the host
  and `cargo check --target aarch64-linux-android --features android` passed
  (device run pending). Verified live on the table (Sway 1.12, `wayland-1`,
  2026-12-23): `examples/host` opened 320x200 with the bitmap text/button state,
  presented one frame and idled; a ydotool pointer click on the button emitted
  `{"type":"action","revision":1,"kind":"press","target":"click","value":"host.click"}`.
  Tests: `t/2101-jawn-ui-engine.t` and the crate tests.
- Runnable host landed 2026-12-23: `engine/crates/jawn-ui/src/host.rs` owns the
  scene, CPU target, damage claim and lazy wgpu paint/readback; `render()`
  returns `None` while idle so the presenter commits nothing. `WaylandHost` in
  `src/wayland.rs` drives the toplevel event loop: configure/resize updates the
  host, buffer release gates the next commit, only the scene's damage rectangle
  is sent to `wl_surface.damage`, close exits, and idle waits block on the
  Wayland socket with zero frames. `examples/host.rs` runs it on a live session;
  `wayland_demo` now pumps events between frames. Tests:
  `t/2101-jawn-ui-engine.t` and the crate's host/Wayland unit tests. Verified
  live on the table in the compositor session (`wayland-0`, 2026-12-23):
  `examples/host` opened a toplevel at the compositor's 956x516 configure size,
  presented one frame and stayed idle for 2 s; `wayland_demo` presented its two
  frames and exited cleanly.
- **Host binaries staged 2026-12-23:** `scripts/build_web.pl` builds
  `engine/crates/jawn-ui/src/bin/jawn_ui_host.rs` as `jawn-ui-host` and
  `engine/crates/jawn-web/src/bin/jawn_web.rs` as `jawn-web` (`render` writes a
  PPM, `host` presents a page in a Wayland toplevel), both behind the `wayland`
  feature, and stages them as `perl/ui/jawn-ui-host` and `perl/web/jawn-web`.
  The git watcher restages a staged host with `--if-stale` after a pull;
  `t/2109-web-engine-build.t` covers the build and staleness rules.
- Damage-clipped CPU painting landed 2026-12-23: `RenderTarget::clear_rect`
  replaces only the damage rectangle and `Scene::paint_damage` clips every node
  (fill, rounded rect, circle and bitmap text) to it, so `Host::render` repaints
  only dirty pixels on the CPU fallback; pixels outside the damage keep the
  previous frame. The GPU readback path still paints the full scene. Tests:
  `t/2101-jawn-ui-engine.t` and the crate's pixel/renderer/scene tests.
- Live line bridge landed 2026-12-23 (engine side): `src/bridge.rs` wraps any
  `BufRead`/`Write` transport around a `Host`: it greets with the protocol
  version, applies `state` lines, answers `ack`, replies to `hello` and flushes
  input actions as `action` lines; `examples/bridge.rs` runs it on
  stdin/stdout. The generic Manager-side `UiState` streaming route is still
  next; the Clock screen's own live stream landed below. Tests:
  `t/2101-jawn-ui-engine.t` and the crate's bridge tests.
- Font selection and text shaping landed 2026-12-23: `src/text.rs` adds
  `FontFamily::{Mono, Proportional}`, `TextAlign`, `TextStyle` and the shared
  `text_size_styled` / `draw_text_styled` shaping path (multi-line, per-line
  alignment, scale, tracking and small proportional kerning pairs). The legacy
  `text_size` / `draw_text` remain the Mono default. Tests:
  `t/2101-jawn-ui-engine.t` and the crate's text tests.
- Manager-side Clock stream landed 2026-12-23: `scripts/engine_clock_bridge.pl`
  keeps one persistent line session for the Clock screen: it emits the raw
  clock state only on change or a `clock.refresh` action, reads action lines
  from stdin and exits on EOF. `examples/clock.rs --bridge` (or
  `--bridge-command`) spawns it once, and `WaylandHost::pump_with_fd` waits on
  the Wayland fd plus the bridge's stdout so an idle screen adds no wakeup
  timer. Verified on the table (Sway 1.12, `wayland-1`, 2026-12-23): the bridge
  read the live Manager clock state, emitted the initial line plus one after a
  `clock.refresh` action and exited cleanly on stdin close; `examples/clock
  --bridge` presented one frame over 3 s and exited. Tests:
  `t/2104-engine-clock-bridge.t`.
- Verified live on the table (Sway 1.12, `wayland-1`, 2026-12-23):
  `wayland_demo` opened a 320x200 toplevel, Sway's tree listed
  `floating_con 'jawn-ui wayland demo'` focused, two frames presented and it
  exited cleanly.
- Keep the C compositor as the window/scene compositor; the engine produces
  surfaces/buffers. A compositor-owned background/backdrop handoff remains a
  cheap win and may land before the engine host is ready.

**Compositor background/backdrop handoff landed 2026-12-23** (the cheap
win named above, before the engine host): named scene trees
(`background_tree`, `windows_tree`, `chrome_tree`, `overlay_tree`), the
compositor IPC `background plain <#RRGGBB>` / `background image <PPM>
[<#RRGGBB>]` commands, `jawnos-wallpaper` feeding the compositor on its
session (Sway keeps `swaybg`), and the page's `host_backdrop` bridge
marker: the main page uses a transparent Qt WebEngine surface and leaves
`#background` empty while keeping the tone/ink helpers. Tests:
`t/jawnos-compositor.t`, `t/jawnos-compositor-ipc.t`,
`t/2088-sway-wallpaper.t`, `t/736-background-repaint.t`,
`t/185-desktop-qt-shell.t`, `desktop/tests/test_wallpaper.py`.

**Compositor chrome and page-window registry landed next:** native toplevels
wear a 1px/2px JawnOS frame that follows focus, desk and lock visibility, with
a 200ms open slide and 160ms geometry-change animation on the compositor event
loop (`JAWNOS_COMPOSITOR_ANIMATIONS=0` turns motion off). Close stays immediate
until per-window surfaces can outlive the client's unmap. The page reports its
DOM windows over the bridge into the `wm.c` page-window registry; `list`
returns both kinds sorted by stack (`kind:page`/`kind:native`). Tests:
`t/jawnos-compositor.t`, `t/jawnos-compositor-ipc.t`,
`desktop/tests/test_compositor_ipc.py`.

**Exit:** the same scene renders through wgpu on the table/laptop and through
the Android adapter; idle produces zero frames; host tests pass on a machine
with no GPU.

### Slice 2 — First native screen (B checkpoint)

- Pick one real, simple Manager screen (Clock/Status) and render it through the
  engine spine on table, laptop and phone from the existing Manager state/routes;
  the WebUI stays the fallback on every machine.
- **First native Clock screen landed 2026-12-23:** `src/clock.rs` parses the
  existing `/manager/clock/state` JSON shape (now/alarms/timers), computes
  Eastern wall time (house rule; US DST rules), and builds a `UiState` with a
  large time card, date, next/ringing alarm status, running timer countdowns
  and a Refresh button (`clock.refresh`). `examples/clock.rs` runs it on
  Wayland, polls the existing Manager state through
  `scripts/engine_clock_state.pl` (`subs::clock_state`), ticks on the minute (or
  per second while a timer runs), and only calls `set_state` when the rendered
  `UiState` changes, so idle produces zero frames. Verified on the table
  (`wayland-0` compositor session, 2026-12-23): the screen opened, read the live
  Manager state and presented one frame over 2 s (state polling did not
  redraw); an 8 s idle sample after startup used 0 CPU ticks and ~5.7 MB RSS
  (debug build). Re-checked in the table's Sway session (`wayland-1`, Sway 1.12,
  2026-12-23): the floating 480x320 window rendered the exact UI colours, read
  the live Manager state and presented one frame; a 4 s idle sample used 0 CPU
  ticks and ~4.3 MB RSS. On the phone the app pilot
  (`JawnNativeClockActivity`, `JawnNativeUi` and `JawnNativeUiJni.cpp` in the
  app repo, build 1544 / 0.118.546) presents the same engine scene in a
  SurfaceView, reads `/manager/clock/state` with the app's cookie (reminting a
  stale session on 401) and forwards touches; verified on the SM-S721W
  (2026-12-23): the live time/date/next alarm rendered, a Refresh tap
  re-fetched the state, and the activity hid the system bars. The laptop stays
  on XFCE/X11; only the headless compositor run is measured there.
- **Table idle measurement (2026-12-23, Sway 1.12, `wayland-1`, debug build):**
  `examples/clock --bridge 20` presented **1 frame** (the initial frame) and
  stayed idle otherwise. A 15 s sample after a 2 s warm-up used **0 CPU ticks**
  (clock-tick delta) with 3 voluntary + 1 nonvoluntary context switches (the
  bridge's 5 s state check); `/proc/<pid>` reported VmRSS **4400 kB**, VmHWM
  4764 kB and PSS **2367 kB**. The process's only child was
  `perl scripts/engine_clock_bridge.pl`; the native screen spawns no web-engine
  process (the session's Qt WebEngine belongs to the separately running desktop
  app).
- **Phone idle measurement (2026-12-23, SM-S721W, Android 17, app
  0.118.546 / build 1544, native Clock activity):** with the app force-stopped
  and only `JawnNativeClockActivity` launched (1080x2340 surface),
  `dumpsys meminfo` reported **TOTAL PSS 127,868 kB → 102,716 kB** and **TOTAL
  RSS 197,949 kB → 164,817 kB** across startup and settled reads, with
  **WebViews: 0** (no web-engine process in the app). Steady idle CPU was
  **~122 clock ticks / 30 s (~4.1% of one core)**, the same as a paused 30 s
  sample (123 ticks), so the native activity's 1 s tick and 15 s state fetch
  add no measurable CPU above the app-process baseline; the first 31 s
  warm-up sample used 300 ticks (~9.7%) while the initial 401 cookie remint
  settled. A Refresh tap (`input tap` on the bottom-right button) re-fetched
  state (`setState=1 present=0`, unchanged); HOME paused the activity and
  relaunching it re-attached the 1080x2340 surface and re-read the state. The
  Clock screen has no text field, so no IME path was exercised.
- Remaining: measure the Clock screen on the laptop, finish the slice 0
  baselines (phone background/active/battery, table probes), and grow the
  first `jawn-web` slices against the compatibility matrix.

**Laptop unavailable; table ssh live probe 2026-12-26 (owner-directed, job 00000403):** the laptop (vivotop) is unavailable, so the third-machine interactive parity / text-IME / lifecycle run is deferred; the table and phone remain the measured B-checkpoint native screens. Over `remote_machine` ssh to the live compositor box (`WAYLAND_DISPLAY=wayland-0`, X11 `X0`/`X1`, `/dev/dri/card1` + `renderD128`, uid jawn): the checkout and the staged `perl/web/jawn-web` + `perl/ui/jawn-ui-host` were already at v0.1.7493 (the git watcher auto-pulled and restaged ~19:03/19:30 local), WebKitGTK **2.54.2** (`webkit2gtk-4.1`), system Qt `qmake6` **6.12.0**. A bounded `engine/target/debug/examples/clock --bridge` run against the live session started the Manager clock bridge and was timeout-closed with no Wayland/display connection fatal; startup emitted pre-existing, non-fatal Exporter `encode_json` prototype-mismatch and `Music.pl` `@st` scalar-sigil warnings (follow-up job 00000417). Precise idle tick / PSS / presented-frame counts are not reliably readable through the filtered non-interactive ssh (pid and large-numeric masking; the standalone Dec-23 debug example is quiet), so no new numeric claim is made; the authoritative table Clock baseline remains the interactive 2026-12-23 measurement above (one presented frame, then 0 idle CPU ticks, ~2.4 MB PSS / 2367 kB, `wayland-0`). The v0.1.7493 hidden-view JS-pump freeze (job 00000404) is source-landed with its binary unit test and the green t/2105 landing gate, and is deployed in the 19:30 staged jawn-web/jawn-ui hosts; a live hidden-solo-view pump/resume/WebSocket soak on the compositor is deferred to a coordinated interactive window (companion-CPU job 00000411 / claim 00000050 owns live pump measurement; the clean solo Manager view needs the desktop-shell content-view flow, not the standalone Clock example). B-checkpoint status: table + phone native parity and idle cost are measured; laptop parity, text IME and the live freeze soak remain open on hardware/session availability, so job 00000403 is intentionally left open.

**Follow-up instrumented ssh run, later the same evening (table, `wayland-0`, current v0.1.7493 bridge/session; self-contained `/proc` sampling over `remote_machine` stdin, job 00000403):** the native Clock host stayed alive through a 9s warm-up/first-frame and a 12s idle window with **0 CPU ticks (0.0% of one core)**, VmRSS **5.6 MB** / HWM **7.2 MB**, **3** voluntary context switches, **0** error-log lines, and clean SIGTERM close with bridge stdin-EOF exit. This reproduces the interactive 2026-12-23 idle result (one presented frame, then about 0 idle CPU, few MB RSS) on the live session. The standalone `engine/target/debug/examples/clock` is the Dec-23 debug build driven by current bridge scripts; the best-effort `WAYLAND_DEBUG` commit counter did not match the log format (`0` is a non-functional regex count, not zero presented frames; the present-once-then-block-idle host path plus an alive, error-free process is the idle signal). The `encode_json`/`Music.pl` bridge warnings remain non-fatal (follow-up job 00000417). This re-confirms table native Clock present + idle + bridge lifecycle; it does not cover laptop parity, text IME (the Clock screen has no text field), or the jawn-web solo-view pump/resume/WebSocket soak, which remain the open hardware/interactive-session items above.

**Exit:** B checkpoint signed off: a native screen reaches parity on all three
machines and beats the current idle cost. After this, effort moves to A.

### Slice 3 — Compositor seam and per-window surfaces

- **Landed:** the page reports its `.wind`/`.assistant_view` windows (id, app,
  title, desk, rect, z/visible) over the `page_windows` bridge action;
  `native_windows.report_page_windows` sends `desk`, `page-windows clear` and
  `page-window` rows to the compositor. `wm.c` has a bounded page-window
  registry and `jw_wm_stack_rows` merges page and native rows by stack;
  `ipc.c` `list` exposes `kind:page`/`kind:native` rows, and
  `compositor_ipc.py` splits `windows()` (native) from `page_rows()` and
  `page_rows_from_response()`, requires a live Unix socket in `available()`,
  and validates `cycle()` direction. `native_windows.report_page_windows`
  stops on a failed desk switch, `compositor-ctl pages` errors on a failed
  list, and the Guide preserves compositor JSON error replies. The
  compositor session marks `JawnDesktop.hostWindows`; Sway/plain pages do no
  reporting work. Tests: `t/jawnos-compositor.t`,
  `t/jawnos-compositor-ipc.t`, `desktop/tests/test_compositor_ipc.py`.
- Legacy content views and, later, `jawn-web` views each produce their own
  surface; the compositor places them at the window rect/stack, sends real
  visibility/focus/occlusion, and keeps per-window `snapshot`/Guide readback.
  The registry above is the model half; the surface half is next.
- **Compositor surface half landed 2026-12-23:** a content surface sets its
  xdg app_id to `jawnos-window:<page window id>`; `main.c`
  (`toplevel_sync_role`, `restack_windows`) binds it to the `wm.c` row instead
  of the native window table, places/sizes it at the reported rect, shows it
  only on the row's active desk and reported visibility, orders it with native
  toplevels by the merged stack, focuses it (`page-focus`) and captures it
  (`page-snapshot`). `list` reports `surface`, `focused` and effective
  `visible` per page row. `compositor_ipc.page_surface_app_id`/`page_focus`/
  `page_snapshot` wrap the seam, and the engine Wayland adapter exposes
  `WaylandWindow::open_with_app_id` with `page_surface_app_id`. Remaining for
  this slice: the page/legacy views actually producing these surfaces and the
  single-window Manager route/coordinator page.
- **Content-view half landed 2026-12-23:** on the compositor session the Qt
  shell treats the main Manager page as the coordinator and opens one
  top-level Manager view per reported page window in solo mode
  (`/manager?solo=1&app=...&timestamp=...`). The solo layout hides the desk
  chrome, opens one window through `appWindowOpener`, skips restore/roster/
  heartbeat layout writes and does not report rows back. The view binds its
  surface by the `jawnos-window:<id>` xdg title prefix (legacy Qt views cannot
  set a per-window app id), the coordinator marks that `.wind`
  `host_surface_window` so it stops painting, and `content_views.py` plans
  open/update/close plus the solo URL. The compositor now reports `occluded`
  when a higher visible row covers a row whole; hidden or occluded views are
  hidden (unmapped) so they produce no frames, and removed rows close their
  views. Tests: `t/2102-compositor-content-views.t`,
  `desktop/tests/test_content_views.py`, `t/jawnos-compositor.t`. Guide
  `--windows`/`--act`/`--read` (`scripts/desktop_x11.pl`) now include page
  rows, focus them with `page-focus` and read them with `page-snapshot`.
- **Native coordinator screen (engine side) landed 2026-12-23:**
  `engine/crates/jawn-ui/src/coordinator.rs` parses the compositor `list`
  line into `CoordinatorScreen`/`CoordinatorRow`, filters visible active-desk
  rows and builds a coordinator bar `UiState` with `window.focus:page:<id>` /
  `window.focus:native:<id>`, `coordinator.cycle:<1|-1>` and
  `coordinator.refresh` actions. `examples/coordinator.rs` runs it on Wayland
  with `--bridge`/`--state-command`, and `scripts/engine_coordinator_bridge.pl`
  streams the compositor `list` line over the socket while mapping engine
  actions to `page-focus`, `focus`, `desk` and `cycle`. This is the engine-spine
  replacement for the coordinator page; the Qt shell still runs the existing
  coordinator until it is switched over. Tests:
  `t/2105-engine-coordinator.t`.
- **Compositor chrome landed 2026-12-23:** `desktop/compositor/titlebar.c`
  renders compositor-drawn title bars (5x7 bitmap font, focus-aware, excluded
  from snapshot capture) with minimize/fullscreen/close buttons on native
  windows and a title-bar drag-move; `main.c` animates
  open/move/resize/pile motion for page surfaces and leaves a fading close
  ghost that outlives client unmap.
- **jawn-web host content-surface binding landed 2026-12-25 (job 00000247):**
  `engine/crates/jawn-web/src/bin/jawn_web.rs` accepts `--content-view --app-id ID`
  and `--rect X,Y,W,H`, opens its toplevel through `WaylandWindow::open_with_app_id`
  with the `jawnos-window:<id>` app id, follows the compositor `list` row
  (visible/occluded/minimized/desk) to suppress frames, drains `page-actions`
  (close exits, minimize toggles hidden, fullscreen re-presents) and routes seat
  input to the page DOM/forms. Pure identity, rect, row-state and action tests
  run in the binary target; `t/2118-compositor-headless.t` stays the wlroots-box
  check.
- **jawn-web content-view selection landed 2026-12-25 (job 00000250):**
  `desktop/jawnos_desktop/content_views.py` selects the engine from
  `JAWNOS_CONTENT_VIEW_ENGINE` or the `content_view_engine` setting (default `qt`)
  and builds `jawn_web_host_argv`; `qt_shell.py` opens one jawn-web content view per
  row through the jawn-web shell proxy and login session, closes its proxy and
  process with the row, and falls back to the legacy Qt solo view when the host,
  backend or Wayland session is unavailable. Tests: `desktop/tests/test_content_views.py`.
- **Coordinator WebEngine page retirement landed 2026-12-25 (job 00000124):**
  `content_views.py` adds `self_report_js`/`merge_rows`/`rows_covered`/`view_ident_for`
  and `saved_window_rows`; `03_page_windows.js` lets a solo view with the
  `JawnDesktop.hostSoloView` marker report its own row; `qt_shell.py` merges solo
  and coordinator snapshots and calls `native_coordinator.page_retirable` to hide
  and unload the coordinator Manager document once the native bar, content views
  and full row coverage are present (legacy coordinator page remains default).
  Tests: `desktop/tests/test_native_coordinator.py`, `desktop/tests/test_content_views.py`,
  `t/2102-compositor-content-views.t`.
- A single-window Manager route/mode and a small coordinator page keep sockets
  alive while hidden app views throttle/freeze instead of the mains no-throttle
  rule.
  **Landed 2026-12-26 (job 00000404):** the first-party solo content-view host
  loop (`engine/crates/jawn-web/src/bin/jawn_web.rs`) now freezes its JavaScript
  timer/async/rAF pump while the bound compositor row is hidden, occluded,
  minimized or off-desk. A pure `content_view_js_pump_allowed(content_view,
  visible)` gate skips `page.pump_async_at` and page-timer wakeups for a frozen
  hidden view; the content process, bridge/transport, compositor `list` +
  `page-actions` poll, Wayland event loop and close/minimize/fullscreen handling
  stay alive at the slow 500ms `content_refresh` control poll, and showing the
  row resumes pump, input and presentation. Legacy/demo toplevels are not
  row-bound and always pump (`visible` stays true). **Landed 2026-12-27 (job
  00000316):** the untrusted isolated `WindowContentHost`/ProcessHost path
  (`run_isolated_host`) binds to a compositor row when launched with
  `--content-view` + `--app-id` (`WaylandWindow::open_with_app_id`, `PageRowState`
  from compositor `list`, `page-actions` for close/minimize/fullscreen) and freezes
  its guest pump, input and presentation while the row is hidden, occluded or
  minimized, keeping the content process, health poll and page-actions channel
  alive; `isolated_host_binds_to_a_row_only_with_a_page_id` covers the binding gate
  and `t/2209` pins it.
  `content_views.py`/`qt_shell.py` already report visible/occluded rows and
  unmap hidden views, so no Python lifecycle change was needed. Unit coverage:
  `hidden_content_views_freeze_their_js_pump_but_legacy_hosts_do_not` in the
  jawn-web binary target; the row/actions/unmap compositor behavior is covered
  by the headless/content-view suites from jobs 00000247/00000251/00000387.

**Exit:** two app windows and one native window interleave; hidden or occluded
views produce no frames; closing all apps leaves no web-engine process. All
three are met as of v0.1.7464 (jobs 00000251, 00000387): two jawn-web content
views interleaved with a native window on the box compositor, hidden/occluded
views emit no frames, and coordinator retirement destroys the page/view/profile
so closing all apps leaves no `QtWebEngineProcess`. Page-surface title-bar controls already route through the `page-actions`
channel (`close`/`minimize`/`fullscreen`): the jawn-web host drains
`page-actions <id>` and page-window reporting returns queued actions to
legacy views (`native_windows.report_page_windows`); the compositor frame,
22px bar and server-side xdg-decoration are in, and the row-scoped drain keeps
one content view from taking another's actions (jobs 00000247/00000387/00000092;
`docs/jawnos-compositor-handoff.md`). The open Slice 3 tail is hidden-view
throttle/freeze while the solo/coordinator socket stays alive (job 00000404).

**Live verification 2026-12-26 (table compositor session, v0.1.7443, job 00000251):** with `--engine qt`, `JAWNOS_NATIVE_COORDINATOR=1` and `JAWNOS_CONTENT_VIEW_ENGINE=jawn-web`, two app windows (`clock`, `folders`) opened as jawn-web content views (`surface:true` page rows, 16 scripts each, 0 failures) interleaved with the native `xfce4-terminal`; native/page focus, `cycle`, `page-snapshot`, Guide `--act activate --target` (`page-focus`) and `--read` (page capture), and `page-action`/`page-actions` worked. Closing both apps removed both content-view hosts and rows, but the coordinator `QtWebEngineProcess` remained: the coordinator page did not retire because the hidden `assistant_view` row has no solo view (`rows_covered` false), and `qt_shell` only hides/unloads the coordinator document (job 00000387). `t/2118-compositor-headless.t` now covers overlapping page-row occlusion, `page-actions` queue/drain and a bound `foot` `jawnos-window:` surface with `page-focus`/`page-snapshot` (57/57 on the box).

**Coordinator retirement fixed 2026-12-26 (job 00000387):** jawn-web solo
content views inject the `hostSoloView` self-report marker and report
`page_windows` through `qt_shell` so the merged reports cover each row;
`rows_covered` ignores hidden rows with no solo query (the hidden
`assistant_view`) while keeping a visible uncoverable row; retirement destroys
the coordinator page/view/profile on the GUI thread so `QtWebEngineProcess`
exits while the desktop process, native coordinator bar and content views
stay up, and exited/closed content views are reaped from the merged rows.
`page-actions [id]` drains only one page row's action so multiple views cannot
steal each other's close actions; the jawn-web host sends it. Verified live on
the box (no `QtWebEngineProcess`, content views 17 scripts/0 failures) and
headless (`t/2118` 60/60; content_views, native_coordinator and jawn-web bin
tests).

**Slice 3 exit met 2026-12-26 (jobs 00000251, 00000387, v0.1.7464):** the two
jawn-web content views (`clock`, `folders`) and the native `xfce4-terminal`
interleaved through `focus`/`cycle`/`page-focus` on the box compositor
session, hidden and occluded views are unmapped (headless
`t/2118-compositor-headless.t` 60/60), and closing both apps left the desktop
process and native coordinator bar up with no `QtWebEngineProcess`; the live
run is recorded in `docs/jawnos-compositor-handoff.md`.

### Slice 4 — Web engine A (`jawn-web`, own engine)

- **First slice landed 2026-12-23:** `engine/crates/jawn-web` is a workspace
  member depending only on `jawn-ui`. `src/html.rs` tokenizes and builds a
  tolerant tree (tags, attributes, void/self-closing tags, comments, entities,
  raw `<style>`/`<script>` text); `src/css.rs` parses rules, descendant/tag/
  class/id selectors, specificity and declarations; `src/style.rs` resolves UA
  defaults, the cascade, inline styles and inherited color/font scale/align;
  `src/layout.rs` lays out blocks, margins/padding, inline wrapping and
  alignment and paints fills/text into the retained scene. `Page::parse`,
  `Page::scene`, `Page::frame`, `render_html` and `examples/render.rs` (PPM)
  are the first API. Tests: `t/2105-jawn-web-engine.t` and the crate's unit
  tests. No VM backend, networking, images or forms yet.
- **HTML RCDATA parsing landed 2026-12-23:** `src/html.rs` treats `<textarea>`
  and `<title>` as RCDATA (tags stay literal text, entities decode) and closes
  raw `<style>`/`<script>` and RCDATA elements only on a real closing tag
  boundary (`</stylex>` does not close a style). Tests: the crate's
  `textarea_and_title_are_rcdata_and_decode_entities` and
  `raw_text_closes_only_on_a_tag_boundary`, plus `t/2105-jawn-web-engine.t`.
- **Runtime seam landed 2026-12-23:** `engine/crates/jawn-web-core/src/runtime.rs`
  defines the object-safe `JsRuntime` trait (`eval`, `define_host_function`,
  `call_global`, `drain_jobs`), `JsValue`/`JsError`/`HostFunction` and the
  dependency-free `NullRuntime` default; `Page::scripts`/`Page::run_scripts`
  evaluate executable `<script>` elements in document order and drain promise
  jobs. Backends plug in behind this trait
  with no API change (`jawnjs` today; `v8` is a reserved name). Tests: the crate's runtime/script tests and
  `t/2105-jawn-web-engine.t`.
- **A3 CSS/layout breadth started 2026-12-23:** `src/style.rs` resolves an
  explicit `width` (pixels or a percentage of the containing block),
  `min-width`/`max-width`, horizontal `margin: auto` centring, `border`
  (`border`/`border-<side>`/`border-width`/`border-color` shorthands and sides;
  the colour defaults to the element's `text` colour) and `height`;
  `src/layout.rs` resolves percentages against the containing block's content
  width, clamps with the min/max widths, centres a declared width between auto
  margins, sizes the border box from the content width, paints the four border
  strips inside the margin and outside the padding (percentage margin and
  padding resolve against the containing block's content width), paints each inline
  element's background/border/padding box around its run on each line (nested
  spans extend their ancestors and paint outer first), and lays out a
  `display: inline-block` element as an atomic box on the line (shrink-to-fit
  or its declared width, clamped to the line, with its own block box painted).
  Tests: the crate's border/width/margin/inline tests (`parses_percent_and_min_max_widths`,
  `percentage_width_resolves_against_the_containing_block`,
  `min_and_max_width_clamp_the_resolved_width`, `parses_auto_horizontal_margins`,
  `auto_horizontal_margins_center_a_declared_width`,
  `inline_span_paints_background_border_and_padding`,
  `nested_inline_spans_paint_outer_first_and_padding_extends_the_box`,
  `inline_block_sits_on_the_line_as_an_atomic_box`,
  `inline_block_uses_declared_width_and_clamps_to_the_line`,
  `parses_percentage_margin_and_padding`, `auto_margins_clear_percentage_sides`,
  `percentage_padding_insets_the_content`, `percentage_margin_shifts_the_box`)
  and `t/2105-jawn-web-engine.t`. Percentage margin and padding resolve against
  the containing block's content width.
- **Text-stack seam started 2026-12-23:** `src/text.rs` adds the dependency-free
  `TextEngine` trait and `UiTextEngine` default: layout measures widths and
  splits text into runs through `width`/`space_width`/`collapse`/`pieces`, and
  breaks long runs at whitespace, after `-` and between CJK ideographs
  (`break_before`/`split_to_fit`). Fonts, shaping, line-break and bidi plug in
  as another impl with no layout change. Tests: the crate's text tests
  (`ui_engine_collapses_runs_of_whitespace`,
  `ui_engine_measures_through_the_ui_metrics`,
  `ui_engine_offers_space_hyphen_and_cjk_break_opportunities`,
  `ui_engine_splits_text_into_words_and_collapsed_spaces`,
  `long_cjk_words_break_between_ideographs`) and `t/2105-jawn-web-engine.t`.
- **A3 text line-break and whitespace classes landed 2026-12-23:**
  `src/text.rs` keeps CSS-collapsible whitespace (space, tab, CR/LF, form feed)
  apart from a no-break space, treats zero-width space/word-joiner (U+200B,
  U+FEFF) and soft hyphen (U+00AD) as zero-width break points that split runs
  without a space, and applies line-break classes in `break_before` (no break
  before closing brackets, sentence punctuation or CJK closing marks, no break
  after opening brackets, break after `-` and `/`, between CJK ideographs, and
  with a visible `-` when a soft hyphen is chosen in `split_to_fit`). Tests:
  the crate's text tests
  (`line_break_respects_punctuation_nbsp_and_zero_width_controls`,
  `soft_hyphen_breaks_with_a_visible_hyphen`, updated
  `ui_engine_collapses_runs_of_whitespace`) and `t/2105-jawn-web-engine.t`.
- **A3 text Latin-1 glyph coverage landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` decodes the Latin-1 Supplement:
  accented upper/lowercase letters compose from their ASCII base with
  acute/grave/circumflex/diaeresis/tilde/ring accents and cedilla, ligatures
  and straight letters (`Æ æ Ø ø Ð ð Þ þ ß`) and punctuation/symbols
  (`¡ ¢ £ ¥ © ® « » ° × ÷ ¼ ½ ¾`) have their own 5x7 shapes, NBSP and soft
  hyphen are blank, and characters outside the table still fall back to `?`.
  Tests: `latin1_accented_letters_compose_and_draw`,
  `latin1_symbols_have_distinct_glyphs` and `t/2101-jawn-ui-engine.t`.
- **A3 text bidi seam started 2026-12-23:** `src/bidi.rs` adds `Direction`,
  `paragraph_direction` (first strong character, LTR default) and
  `visual_runs` (UAX #9 subset: explicit LRE/RLE/LRO/RLO/LRI/RLI/FSI/PDI/PDF
  embeddings, W7 European numbers, N1/N2 neutral runs and I1/I2 level raising,
  then L2 reordering into visual runs flagged `reversed` for odd levels).
  Exported from the crate root for layout to paint mixed-direction text. Tests:
  `bidi_detects_paragraph_direction_and_strong_runs`,
  `bidi_reorders_rtl_numbers_and_explicit_embeddings` and
  `t/2105-jawn-web-engine.t`.
- **A3 text punctuation and currency glyphs landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` shapes General Punctuation and the euro
  (`– — ‘ ’ “ ” „ … • † ‡ ′ ″ ‹ › €`) with their own 5x7 rows instead of the
  `?` fallback. Tests: `punctuation_and_currency_glyphs_have_shapes` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text Latin Extended-A glyph coverage landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` composes Latin Extended-A letters from
  ASCII bases with macron, breve, dot-above, double-acute and caron accents,
  ogonek/cedilla below-marks and strokes (`Đ đ Ħ ħ Ł ł Ŧ ŧ`), and shapes
  dotless `ı`, `Ĳ ĳ`, `Œ œ`, `Ŀ ŀ`, `Ŋ ŋ`, `ŉ`, `ſ` and `ĸ` directly. Tests:
  `latin_extended_a_glyphs_compose_and_shape` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text Greek glyph coverage landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` covers Greek and Coptic (U+0370–U+03FF):
  shared-shape letters reuse the Latin glyphs and the rest
  (`Γ Δ Θ Λ Ξ Π Σ Φ Ψ Ω`, `α β γ δ ε ζ η θ ι κ λ μ ν ξ π ρ σ ς τ υ φ χ ψ ω`)
  have their own 5x7 rows. Tests: `greek_glyphs_have_shapes` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text Cyrillic glyph coverage landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` covers Cyrillic (U+0400–U+04FF):
  shared-shape letters reuse Latin glyphs, `Ё ё ї` compose a diaeresis and
  the Russian/Ukrainian alphabet (`Б Г Д Ж З И Й Л П Ф Ц Ч Ш Щ Ъ Ы Ь Э Ю Я`
  and lowercase, plus `Є є І і Ґ ґ`) has its own 5x7 rows. Tests:
  `cyrillic_glyphs_have_shapes` and `t/2101-jawn-ui-engine.t`.
- **A3 text wrapping helper landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` adds `wrap_text(text, style, max_width)`
  (exported from the crate root): it collapses whitespace, breaks at spaces,
  after hyphens and between CJK ideographs, hard-breaks an over-wide word
  between characters and keeps explicit `\n` paragraphs. Tests:
  `wrap_text_breaks_at_spaces_hyphens_and_cjk`,
  `wrap_text_hard_breaks_long_words` and `t/2101-jawn-ui-engine.t`.
- **A3 text ellipsize helper landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` adds `ellipsize(text, style, max_width)`
  (exported from the crate root): it keeps the first line, appends `…` when
  the text overflows and returns an empty string when the width cannot hold
  the ellipsis. Tests: `ellipsize_fits_text_to_width_with_ellipsis` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text line-height support landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` adds `TextStyle::line_height` with
  `with_line_height(px)` (0 keeps `LINE_STEP`): `text_size_styled` and
  `draw_text_styled` step lines by the chosen height scaled by the font
  scale. Tests: `line_height_changes_line_steps` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text arrows and math glyphs landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` covers arrows and common mathematical
  operators (`← → ↑ ↓ ↔ ⇒ ∀ ∂ ∃ ∅ ∇ ∈ ∉ ∋ ∏ ∑ − ∗ √ ∝ ∞ ∠ ∧ ∨ ∩ ∪ ∫ ∴ ∵ ∼ ≅ ≈ ≠ ≡ ≤ ≥ ⊂ ⊃ ⊆ ⊇ ⊕ ⊗ ⊥ ⋅`)
  with their own 5x7 rows. Tests: `arrows_and_math_glyphs_have_shapes` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text accented Greek glyphs landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` generalizes accent composition to any
  base glyph and composes Greek tonos/dialytika vowels (`Ά Έ Ή Ί Ό Ύ Ώ Ϊ Ϋ ά έ
  ή ί ό ύ ώ ϊ ϋ ΐ ΰ`) onto their base Greek letter. Tests:
  `greek_accented_glyphs_compose` and `t/2101-jawn-ui-engine.t`.
- **A3 text underline styling landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` adds `TextStyle::underline` with
  `with_underline(bool)`; `draw_text_styled` paints a `scale`-thick line under
  each shaped line at its alignment offset, clipped to the bounds. Tests:
  `underline_draws_a_line_under_the_text` and `t/2101-jawn-ui-engine.t`.
- **A3 text wrapped block measurement landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` adds `wrap_text_size(text, style,
  max_width)` (exported from the crate root): it wraps with `wrap_text` and
  returns the widest line's width and the block height using the style's line
  step. Tests: `wrap_text_size_measures_the_wrapped_block` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text wrapped drawing helper landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` adds `draw_text_wrapped(target, bounds,
  text, style, color)` (exported from the crate root): it wraps to
  `bounds.width` and paints each line at the style's line step, clipping to
  the bounds. Tests: `draw_text_wrapped_paints_lines_and_clips_to_bounds` and
  `t/2101-jawn-ui-engine.t`.
- **A3 text strikethrough and overline styling landed 2026-12-23:**
  `engine/crates/jawn-ui/src/text.rs` adds `TextStyle::strikethrough`/
  `overline` with `with_strikethrough`/`with_overline`; `draw_text_styled`
  paints the rules at the middle and top of each shaped line. Tests:
  `strikethrough_and_overline_draw_text_lines` and
  `t/2101-jawn-ui-engine.t`.
- **A3 flexbox landed 2026-12-23:** `src/style.rs` parses `display: flex`/
  `inline-flex`, `flex-direction` (row/column and their reverses),
  `justify-content` (flex-start/end, center, space-between/around/evenly),
  `align-items` (stretch/flex-start/end/center),
  `gap`/`row-gap`/`column-gap`, `flex-grow`/`flex-shrink`/`flex-basis`, the
  `flex` shorthand and `flex-wrap` (`wrap`/`wrap-reverse`); `src/layout.rs` lays
  out single-line row and column flex containers and wraps row items onto
  multiple flex lines (`layout_flex_row`/`layout_flex_column`): max-content
  item sizing with min/max-width clamping, grow/shrink distribution, gap and
  justify spacing, cross-axis stretch/alignment, reverse directions, wrapped
  lines stacked with `row-gap` (reverse order for `wrap-reverse`) and anonymous
  text items. Tests: the crate's flex tests (`flex_row_places_items_with_gap`,
  `flex_grow_shares_free_space`, `flex_shrink_fits_overflowing_items`,
  `justify_content_center_and_space_between`,
  `align_items_center_and_stretch_on_a_row`,
  `row_reverse_mirrors_item_positions`,
  `flex_column_stacks_with_gap_and_centers_items`,
  `flex_column_grows_items_in_a_definite_height`,
  `flex_column_justify_end_offsets_the_stack`,
  `flex_text_children_become_anonymous_items`,
  `flex_wrap_breaks_items_onto_new_lines`,
  `flex_wrap_reverse_stacks_the_last_line_on_top`,
  `flex_wrap_centers_items_within_their_line`,
  `parses_flex_display_direction_alignment_and_gap`,
  `parses_flex_wrap`, `parses_flex_grow_shrink_basis_and_shorthand`) and
  `t/2105-jawn-web-engine.t`.
- **A3 grid layout landed 2026-12-23:** `src/style.rs` resolves `display: grid`/
  `inline-grid` and `grid-template-columns`/`grid-template-rows` tracks (px,
  percent, `fr`, `auto` and `repeat(N, track)`, cut at eight tracks into a
  `Copy` `GridTemplate`); `src/layout.rs` lays out grid containers
  (`layout_grid_children`): auto columns size to their items' max-content
  width, `fr` tracks share the leftover space, items place row-major, an
  explicit `grid-template-rows` track overrides the auto row height,
  `column-gap`/`row-gap` separate tracks and `justify-content` offsets the
  leftover track space (with `align-items` stretch/flex-start/center/flex-end
  per row). Track spans and named areas landed 2026-12-24 below. Tests: the crate's grid tests
  (`grid_columns_place_items_and_fr_tracks_split_space`,
  `grid_wraps_items_into_rows_with_row_gap_and_template_rows`,
  `grid_auto_columns_size_to_their_content`,
  `grid_stretch_and_center_align_items_within_their_row`,
  `grid_justify_content_offsets_fixed_tracks_and_text_becomes_an_item`,
  `parses_grid_display_and_templates`) and `t/2105-jawn-web-engine.t`.
- **A5 origin storage landed 2026-12-23:** `src/storage.rs` parses absolute
  URLs into origins (`parse_origin`/`origin_of`/`url_path`), owns a shareable
  `CookieJar` (host-only/domain, path, `Secure`, `HttpOnly`, `SameSite` and
  `Max-Age` rules, longest-path ordering, expiry pruning and `Max-Age <= 0`
  deletion) and per-origin `Storage` for `localStorage`/`sessionStorage`
  (`get_item`/`set_item`/`remove_item`/`clear`/`length`/`key`, a 5 MiB default
  quota and session clearing). `Page` owns `storage`/`cookies` and
  `install_storage_host_functions`/`run_scripts_for_url` register the
  `__jawn_storage_*`/`__jawn_cookie_*` host functions and evaluate
  `STORAGE_SHIM_JS` (`globalThis.localStorage`/`sessionStorage`) before page
  scripts. Tests: the crate's storage tests
  (`parses_origins_default_ports_and_paths`,
  `cookies_match_domain_path_secure_and_order`,
  `cookies_replace_expire_and_delete`,
  `cookies_reject_bad_input_and_foreign_domains`,
  `storage_isolates_origins_and_respects_quota`,
  `storage_and_cookie_host_functions_cross_the_runtime_seam`,
  `run_scripts_for_url_installs_storage_and_cookies`) and
  `t/2105-jawn-web-engine.t`. IndexedDB and profiles remain.
- **A5 fetch core landed 2026-12-23:** `src/net.rs` resolves relative URLs
  (`resolve_url`), models HTTP/1.1 requests and responses (`HeaderMap`,
  `HttpRequest::to_http1`, `HttpResponse::parse_http1` with Content-Length and
  chunked bodies) and hands the exchange to a `Transport` seam (`TcpTransport`
  for plain HTTP, `OfflineTransport` default, `ScriptedTransport` for tests).
  `Network::fetch` applies `RequestInit` (method/headers/body, credentials
  omit/same-origin/include, Cors/NoCors/SameOrigin, follow/error/manual
  redirects with a 20-hop cap and POST->GET rewriting), attaches/stores cookies
  through the `CookieJar`, sends `Origin` on cross-origin non-GET/HEAD and
  enforces the CORS ACAO/allow-credentials check. `Page` owns `network` and
  `run_scripts_for_url` installs `__jawn_fetch*` host functions plus
  `FETCH_SHIM_JS` (`globalThis.fetch` over synchronous host calls). Tests: the
  crate's net tests (`headers_are_case_insensitive_and_keep_duplicates`,
  `resolves_relative_absolute_and_dot_segment_urls`,
  `parses_http1_response_with_content_length_and_chunks`,
  `serializes_http1_requests_with_host_and_length`,
  `fetch_attaches_headers_and_cookies_and_stores_set_cookie`,
  `fetch_follows_redirects_and_rewrites_post_to_get`,
  `fetch_redirect_modes_error_and_manual_and_loop_limit`,
  `credentials_and_cors_rules_gate_cookies_and_cross_origin`,
  `fetch_host_functions_expose_status_body_header_and_url`,
  `tcp_transport_fetches_a_plain_http_response`) and
  `t/2105-jawn-web-engine.t`. WebSocket `wss://`, TLS and the HTTP cache follow
  below.
- **A5 WebSocket and XHR landed 2026-12-23:** `src/websocket.rs` implements
  RFC 6455 (SHA-1/base64 handshake keys and accept validation,
  `handshake_request`/`validate_handshake`, masked/unmasked `Frame` encode and
  `decode_frame`, `MessageAssembler` fragmentation, ping/pong and close
  frames, `WebSocket` over a `WebSocketStream` seam, `MemoryStream`, and plain
  `ws://` `connect_tcp`). `src/xhr.rs` is the `XmlHttpRequest` ready-state
  machine over `Network::fetch` plus an `XhrHub` backing `__jawn_xhr_*` host
  functions and `XHR_SHIM_JS` (`globalThis.XMLHttpRequest`); `Page` owns `xhr`
  and `run_scripts_for_url` installs it with storage/fetch. Tests: the crate's
  websocket tests (`computes_the_rfc6455_accept_key`,
  `builds_and_validates_the_handshake`,
  `frames_roundtrip_masked_unmasked_and_extended_lengths`,
  `rejects_bad_frames_and_assembles_fragments`,
  `client_handshake_sends_masked_frames_and_handles_ping_and_close`,
  `tcp_client_connects_and_echoes_a_text_frame`) and xhr tests
  (`xhr_sends_request_and_exposes_response_state`,
  `xhr_records_errors_and_requires_open_before_headers_or_send`,
  `xhr_host_functions_cross_the_runtime_seam`) plus `t/2105-jawn-web-engine.t`.
  The JS `WebSocket` event-loop binding remains.
- **A5 cache, async XHR streaming and TLS landed 2026-12-23:** `src/cache.rs`
  adds `HttpCache` (method+URL with `Vary` variants, `Cache-Control`
  `no-store`/`no-cache`/`max-age`, `Expires` dates, `ETag`/`Last-Modified`
  validators and oldest-entry eviction) wired into `Network::fetch`: fresh
  entries skip the transport, stale validators add
  `If-None-Match`/`If-Modified-Since` and merge `304` onto the cached body,
  and `HttpResponse::from_cache` marks cache returns. `src/xhr.rs` adds
  `send_async`/`XhrHub::pump` streaming with partial `responseText` bytes,
  chunked `progress`/`readystatechange`/`load`/`error`/`loadend` events to a
  registered global handler, abort, and the `open(method, url, async)` shim.
  Cargo feature `native-tls` links the system OpenSSL through `native-tls` for
  `NativeTlsTransport` (HTTPS and plain HTTP) and `websocket::connect_tls`
  (`wss://`); the default build stays dependency-free. Tests: the crate's
  cache tests (`parses_http_dates_for_expires`,
  `fresh_cache_entries_skip_the_transport`,
  `validators_revalidate_with_304_and_refresh_freshness`,
  `no_store_is_never_cached_and_vary_separates_variants`,
  `cache_api_handles_invalidate_and_limits`), async XHR tests
  (`xhr_async_streaming_pumps_chunks_and_events`,
  `xhr_async_abort_and_transport_error_finish_the_request`) and feature tests
  (`native_tls_transport_builds_and_reports_unreachable_https`,
  `tls_websocket_builds_a_wss_request_and_reports_unreachable_handshake`) plus
  `t/2105-jawn-web-engine.t`. Host-level event-loop scheduling, WebSocket
  cookies/Origin headers and IndexedDB remain.
- **A5 request Cache-Control landed 2026-12-23:** `HttpCache::lookup` and
  `store_response` honour request `Cache-Control`: `no-store` skips cache reuse
  and storage, `no-cache` and `max-age=0` force revalidation, and `max-age=N`
  caps entry freshness by age. Tests: the crate's
  `request_cache_control_directives_bypass_or_revalidate` and
  `t/2105-jawn-web-engine.t`.
- **A5 WebSocket event loop, async XHR host loop and persistent cache landed
  2026-12-23:** `WebSocketHub` owns per-page `WebSocket` clients, polls them
  non-blockingly (`WebSocket::poll_message`, `WebSocketStream::poll_read`/
  `set_blocking`) and delivers `open`/`message`/`close`/`error` events to
  global handlers; `WEBSOCKET_SHIM_JS` installs `globalThis.WebSocket` over
  `__jawn_ws_*`. `Page::pump_async` runs one host-loop turn (XHR streaming
  chunks, WebSocket polling, promise job drain), and `run_scripts_for_url`/
  `run_scripts_with_routes` install the WebSocket host functions.
  `HttpCache::save_to_path`/`load_from_path` persist entries atomically in a
  versioned binary format; malformed files are rejected without touching the
  current entries. Tests: the crate's WebSocket hub tests
  (`web_socket_hub_pumps_open_message_and_close_events`,
  `web_socket_hub_sends_frames_and_closes_with_the_peer`,
  `web_socket_hub_reports_connection_failures_and_exposes_host_functions`) and
  cache persistence tests (`cache_persists_to_disk_and_loads_back`,
  `corrupt_cache_files_are_rejected_without_touching_entries`) plus
  `t/2105-jawn-web-engine.t`.
- **A5 XHR responseType landed 2026-12-23:** `XmlHttpRequest`/`XhrHub` add a
  validated `responseType` (`""`/`text`/`json`/`arraybuffer`/`blob`/`document`,
  refused after loading starts) with `__jawn_xhr_set_response_type`/
  `__jawn_xhr_response_type` host functions, and `XHR_SHIM_JS` computes
  `response` as text or parsed JSON (null on bad JSON or unsupported types) on
  sync, async and `open()` updates. Tests: the crate's
  `xhr_response_type_validates_and_exposes_host_functions` and
  `t/2105-jawn-web-engine.t`.
- **A5 XHR binary response types landed 2026-12-23:** `XhrHub::response_bytes`
  and the `__jawn_xhr_response_b64` host function expose the body bytes as
  base64; `XHR_SHIM_JS` turns `responseType = "arraybuffer"` into an
  `ArrayBuffer` and `"blob"` into a `Blob` (bytes array when those types are
  absent). Tests: the crate's
  `xhr_binary_response_types_expose_base64_bytes` and
  `t/2105-jawn-web-engine.t`.
- **A5 WebSocket Origin and cookies landed 2026-12-23:** `WebSocketHub`
  configures the page origin and shares the page `CookieJar`, so every
  handshake sends the page `Origin` and the matching `Cookie` header (HttpOnly
  cookies included, with `wss://` matching Secure cookies through the
  equivalent https URL). `handshake_request_with_headers`,
  `handshake_with_headers`, `handshake_with_key_and_headers`,
  `connect_tcp_with_headers` and `connect_tls_with_headers` carry the headers,
  allowing only `Origin` and `Cookie` so page-controlled values cannot replace
  `Upgrade`, `Connection` or `Sec-WebSocket-Key`. Tests: the crate's
  `handshake_headers_carry_page_origin_and_cookies` and
  `t/2105-jawn-web-engine.t`.
- **A5 WebSocket subprotocols and close reason landed 2026-12-23:**
  `Sec-WebSocket-Protocol` is accepted from the page
  (`new WebSocket(url, protocols)`), token-validated in
  `handshake_request_with_headers`, offered by the hub and selected by the
  server; `WebSocket::protocol`/`WebSocketHub::protocol` and
  `__jawn_ws_protocol` expose the negotiated protocol (the shim sets
  `ws.protocol` on `open` and rejects an unrequested server choice). Close
  frames carry their reason through `parse_close_reason`, `close_reason` on the
  socket/hub and the JS `CloseEvent.reason`. Tests: the crate's
  `handshake_negotiates_a_requested_subprotocol`,
  `close_reason_parses_from_the_close_frame`,
  `hub_negotiates_subprotocol_and_delivers_the_close_reason` and
  `t/2105-jawn-web-engine.t`.
- **A5 WebSocket binary messages and binaryType landed 2026-12-23:**
  `WebSocketHub::send_binary`, the `__jawn_ws_send_binary` host function and
  `base64_decode` send binary frames from the shim (`send(ArrayBuffer | TypedArray)`
  encodes to base64); incoming binary messages reach the JS handler as the
  `binary` event with base64 data and `ws.binaryType` (`'blob'` default,
  `'arraybuffer'`, invalid values ignored) turns them into a `Blob`,
  `ArrayBuffer` or binary string. Tests: the crate's
  `base64_decodes_and_rejects_invalid_input`,
  `web_socket_hub_sends_and_receives_binary_messages` and
  `t/2105-jawn-web-engine.t`.
- **A5 trust policy landed 2026-12-23:** `src/trust.rs` adds `TrustPolicy`
  (per-host `Strict-Transport-Security` parsing with `max-age`/
  `includeSubDomains`/expiry, `upgrade_url` for HTTP targets, mixed-content
  blocking for insecure subresources on a secure context and
  `is_secure_context`) plus `TRUST_SHIM_JS` (`isSecureContext`, `jawnTrust`);
  `Network` owns the policy, upgrades/guards fetch targets and records HSTS
  headers. Tests: the crate's trust tests
  (`parses_hsts_max_age_and_include_subdomains`,
  `trust_policy_upgrades_hsts_and_blocks_mixed_content`,
  `network_upgrades_hsts_targets_and_blocks_mixed_content`,
  `trust_host_functions_cross_the_runtime_seam`) and
  `t/2105-jawn-web-engine.t`.
- **A5 CORS preflight landed 2026-12-23:** `Network::fetch` sends an `OPTIONS`
  preflight for cross-origin non-simple requests (a method other than
  GET/HEAD/POST or a non-simple header), validating
  `Access-Control-Allow-Origin`, `-Methods`, `-Headers` and `-Credentials`
  against `RequestInit` before the real request (`NetError::PreflightBlocked`);
  simple requests skip it. Tests: the crate's preflight tests
  (`preflight_runs_for_non_simple_cross_origin_requests`,
  `preflight_refusal_blocks_the_request`) and `t/2105-jawn-web-engine.t`.
- **A5 Content Security Policy landed 2026-12-23:** `src/csp.rs` adds
  `ContentSecurityPolicy` (`default-src`/`connect-src`/`script-src`/... parsing,
  `'none'`/`'self'`/`*`/scheme/host-source matching, multi-policy AND,
  `allows_inline_script`); `<meta http-equiv="Content-Security-Policy">` sets
  `Page::csp`, `Network` enforces `connect-src` (`NetError::CspBlocked`) and
  `Page::run_scripts` blocks inline scripts without `'unsafe-inline'`. Tests:
  the crate's CSP tests (`parses_csp_directives_and_matches_sources`,
  `csp_blocks_inline_scripts_unless_unsafe_inline`,
  `network_blocks_connect_src_violations`,
  `page_meta_csp_blocks_inline_scripts`) and `t/2105-jawn-web-engine.t`.
- **A2 DOM + events started 2026-12-23:** `src/dom.rs` turns the parsed tree
  into a live arena DOM (`NodeId` handles, parent/child links,
  `append_child`/`insert_before`/`replace_child`/`remove_child`, attribute
  and text mutation, `get_element_by_id`/`elements_by_tag_name`/
  `query_selector`, style/layout `Invalidation` flags and
  `to_document`/`style_text`); `src/events.rs` dispatches
  capture/target/bubble listeners with `prevent_default`,
  `stop_propagation` and once listeners, taking the listener store out during
  dispatch so callbacks can mutate the DOM; `src/forms.rs` keeps control
  value/checked state, collects `form_data`, validates `required`/`email`,
  dispatches cancelable `submit`/`reset` and applies click defaults for
  checkbox/radio/submit/reset. `Page` now holds the live `Dom` (`dom`,
  `document()`, `refresh_styles`, `take_invalidation`, `is_dirty`). Tests:
  the crate's dom/events/forms tests and `t/2105-jawn-web-engine.t`. Full
  form-control layout and focus/IME remain; the JS DOM bindings landed below.
- **A2 DOM follow-up started 2026-12-23:** `src/dom.rs` adds
  `inner_html`/`outer_html`/`set_inner_html`, `clone_node`, sibling and
  `contains`/document-element helpers, class/name queries and a
  `MutationRecord` log (`take_mutations`); `src/events.rs` keeps callbacks
  behind a shared cell so listener removal and re-entrant dispatch work, and
  adds `stop_immediate_propagation`, the dispatch `path`/`composed_path` and
  `add_listener_with_options`; `src/forms.rs` adds focus/blur with
  `active_element`, disabled-fieldset handling, label activation,
  `novalidate`/`formnovalidate`, `formaction`/`formmethod` and
  `minlength`/`maxlength`/number `min`/`max` validation; `SceneCache` in
  `src/lib.rs` re-lays out only when the DOM revision or viewport changes and
  refreshes styles when style work is queued. Tests: the crate's
  dom/events/forms/SceneCache tests and `t/2105-jawn-web-engine.t`. Full
  form-control layout and IME remain; the JS DOM bindings landed below.
- **A2 selectors and observers started 2026-12-23:** `src/css.rs` adds
  attribute selectors (`[attr]`, `=`, `~=`, `^=`, `$=`, `*=`) and `>`, `+`,
  `~` combinators beside the descendant combinator (both the stylesheet
  path via `Selector::matches_tree` and the live DOM resolve all four);
  `src/dom.rs` adds the `MutationObserver` registry (`MutationObserverInit`,
  `add_mutation_observer`, `flush_mutation_observers`,
  `remove_mutation_observer`), filtering by scope, kind and attribute name,
  batching queued `MutationRecord`s and clearing the batch before callbacks so
  callback mutations queue for the next flush, with
  `next_element_sibling`/`previous_element_sibling` backing the sibling
  combinators. Tests: the crate's css/dom tests and
  `t/2105-jawn-web-engine.t`.
- **A2 pseudo-classes and form-control painting started 2026-12-23:**
  `src/css.rs` parses `:checked`, `:disabled`, `:first-child`, `:last-child`,
  `:empty`, `:focus` and `:not(<compound>)` through the `SelectorTarget`
  trait; the live DOM target resolves them against form state, disabled
  fieldsets, sibling lists, empty children and focus, and
  `Dom::to_document` bakes live input/checkbox/textarea/select state into the
  layout snapshot; `src/style.rs` gives inputs, textareas, selects and
  buttons default inline-block boxes (borders, padding, colours, input
  widths, hidden inputs) and `src/layout.rs` paints control boxes, text
  labels, selected options and check marks. Tests: the crate's css/dom/
  style/layout tests (`parses_and_matches_pseudo_classes`,
  `selector_pseudo_classes_follow_live_dom_state`,
  `form_controls_get_ua_box_defaults`,
  `form_controls_paint_boxes_labels_and_check_marks`,
  `live_form_state_reaches_the_painted_frame`) and
  `t/2105-jawn-web-engine.t`.
- **A2 cascade and form extras started 2026-12-23:** `Selector::matches_tree`
  resolves sibling combinators and `:first-child`/`:last-child` (and
  fieldset-disabled state) from the parsed ancestor children list, and
  `compute_style` uses it so stylesheet rules match like DOM queries;
  `src/forms.rs` adds `pattern` validation (anchored regex subset with
  classes/ranges and `* + ?`), `<select multiple>` selected values
  (`selected_values`, `set_selected_values`) and repeated `form_data`
  pairs; `Dom::to_document` bakes multi-select state, `src/layout.rs` joins
  the selected option labels and insets radio check marks as dots. Tests:
  the crate's css/forms/layout tests
  (`matches_tree_resolves_sibling_combinators_and_pseudo_classes`,
  `multiple_select_and_pattern_validate_and_collect_values`,
  `cascade_matches_sibling_combinators_and_pseudo_classes`,
  `radio_check_marks_and_multiple_select_paint`) and
  `t/2105-jawn-web-engine.t`.
- **A2 validity and focus navigation started 2026-12-23:** `:valid`/`:invalid`
  evaluate constraint validation on controls and forms in both the parsed
  tree (`Selector::matches_tree`) and the live DOM (`control_validity`/
  `form_validity` share `control_value_valid`, with disabled, readonly,
  button and hidden controls barred); `tab_order`, `focus_next` and
  `focus_previous` walk positive `tabindex` ascending then natural order,
  keeping negative `tabindex` programmatic and skipping disabled and hidden
  inputs. Tests: the crate's css/dom/forms/layout tests
  (`control_and_form_validity_state`,
  `tab_order_follows_tabindex_and_moves_focus`,
  `selector_validity_pseudo_classes_follow_constraints`,
  `matches_tree_checks_validity_pseudo_classes`,
  `cascade_matches_validity_pseudo_classes`) and
  `t/2105-jawn-web-engine.t`.
- **A2 input events and file inputs started 2026-12-23:** `Dom::edit_value`
  updates a control and dispatches bubbling `input`, marking it dirty;
  `commit_value` and `blur` dispatch bubbling `change`; select edits and
  checkbox/radio clicks dispatch `input` and `change` immediately, while
  programmatic `set_value` stays silent; `<input type="file">` gains
  `files`/`set_files` (bubbling `input`/`change`, multi-file `form_data`,
  required validation, no programmatic value) and layout paints the chosen
  names or `Choose File`. Tests: the crate's forms/layout tests
  (`user_edits_dispatch_input_commit_and_blur_change`,
  `checkbox_click_and_file_inputs_dispatch_and_validate`,
  `file_input_paints_names_or_choose_file`) and
  `t/2105-jawn-web-engine.t`.
- **A2 IME composition and text editing started 2026-12-23:** `src/forms.rs`
  adds `Selection` and a per-control caret/selection with an IME preedit
  buffer: `selection`/`set_selection`/`select_all`, `insert_text`,
  `delete_backward`/`delete_forward` (each dispatches a cancelable
  `beforeinput` before updating the value and emitting `input`, with the
  caret moved after the edit), and `composition_start`/`composition_update`/
  `composition_commit`/`composition_cancel`/`composition_text` dispatching
  bubbling `compositionstart`/`compositionupdate`/`compositionend` (commit
  inserts the committed text; cancel leaves the value untouched). Tests: the
  crate's forms tests (`selection_caret_insert_and_delete_edit_the_value`,
  `ime_composition_events_and_commit_insert_text`) and
  `t/2105-jawn-web-engine.t`.
- **A2 focus events and relatedTarget started 2026-12-23:** `Event` gains
  `related_target` (`with_related_target`) and a `cancel_bubble` flag with
  `Event::cancel_bubble()` (also set by `stop_propagation` and
  `stop_immediate_propagation`, reset per dispatch); `Dom::focus` and `blur`
  dispatch non-bubbling `focus`/`blur` then bubbling `focusin`/`focusout`
  carrying the previous/next element as `related_target` in spec order (blur,
  focusout, focus, focusin). Tests: the crate's events/forms tests
  (`cancel_bubble_stops_propagation_and_related_target_is_kept`,
  `focusin_and_focusout_bubble_with_related_target`) and
  `t/2105-jawn-web-engine.t`.
- **A2 keyboard events and editing defaults started 2026-12-23:** `Event`
  gains `key` and `modifiers` (`Modifiers` shift/ctrl/alt/meta flags,
  `with_key`/`with_modifiers`); `Dom::key_down` dispatches a bubbling,
  cancelable `keydown` and then applies the default action unless prevented:
  Backspace/Delete and printable characters edit the text control through
  `beforeinput`/`input`, Arrow/Home/End move the caret, `Ctrl+A` selects all,
  Enter commits `change`, Tab/Shift+Tab move focus and an active IME
  composition suppresses printable insertion; `Dom::key_up` dispatches a
  bubbling, non-cancelable `keyup`. Tests: the crate's events/forms tests
  (`key_and_modifiers_ride_the_event`,
  `key_down_edits_caret_commits_and_moves_focus`) and
  `t/2105-jawn-web-engine.t`.
- **A2 validity state and invalid events started 2026-12-23:** `src/forms.rs`
  adds `ValidityState` (value missing, type/pattern mismatch, length, range
  under/overflow, step mismatch, bad input, custom error) and `validity`,
  widening the shared checks with URL, multiple-email and `step`/`range`
  validation; `set_custom_validity` stores (or clears) a message cleared by
  reset, and `check_validity`/`report_validity` dispatch non-bubbling
  cancelable `invalid` events on every or the first invalid control. Tests:
  the crate's forms tests
  (`validity_state_flags_cover_email_url_pattern_range_step_and_custom`,
  `check_and_report_validity_dispatch_invalid_events`) and
  `t/2105-jawn-web-engine.t`.
- **A2 submission encoding and submitter data started 2026-12-23:**
  `FormSubmission` gains `enctype`/`target` and `to_urlencoded`,
  `to_text_plain`, `to_multipart(boundary)`, `encode` and `content_type`
  (percent-encoded form bodies and escaped multipart part headers);
  `submit_form_with` is public, reads `formenctype`/`formtarget` and the
  submit button's `name`/`value` (appended to the data), and an unknown
  enctype falls back to `application/x-www-form-urlencoded`. Tests: the
  crate's forms tests
  (`submitter_name_value_enctype_target_choose_the_submission`,
  `submission_encodes_urlencoded_multipart_and_text_plain_bodies`) and
  `t/2105-jawn-web-engine.t`.
- **A2 input event payloads started 2026-12-23:** `Event` gains
  `input_type`/`data` (`with_input_type`/`with_data`); `beforeinput` and
  `input` from `insert_text`, `delete_*`, printable `key_down` and IME
  commits carry `InputEvent.inputType` (`insertText`,
  `deleteContentBackward`, `deleteContentForward`, `insertCompositionText`)
  and the inserted data, while `detail` stays the new value. Tests: the
  crate's events/forms tests (`input_event_fields_ride_the_event`,
  `beforeinput_and_input_carry_input_type_and_data`) and
  `t/2105-jawn-web-engine.t`.
- **A2 FormData object started 2026-12-23:** `src/forms.rs` adds `FormData`
  (ordered name/value pairs with `append`/`set`/`get`/`get_all`/`has`/
  `delete`/`len`/`entries`/`into_entries`/`to_urlencoded`) and
  `Dom::form_data_object`/`form_data_object_with`/`form_data_with` (the
  successful controls, optionally with the submitter's pair). Tests: the
  crate's forms test (`form_data_object_supports_listed_mutations_and_encoding`)
  and `t/2105-jawn-web-engine.t`.
- **A2 disabled legend, optgroup and select index started 2026-12-23:**
  `Dom::is_disabled` exempts the first `<legend>` child of a disabled
  `<fieldset>` and honours disabled `<optgroup>`s; `selected_values` skips
  disabled options for a single select's implicit default;
  `selected_index`/`set_selected_index` select or clear a single select
  (refusing disabled and out-of-range options) and `set_selected_values` with
  an empty list clears a single select. Tests: the crate's forms test
  (`fieldset_legend_stays_enabled_and_optgroups_disable_options`) and
  `t/2105-jawn-web-engine.t`.
- **A2 form reset breadth started 2026-12-23:** `Dom::reset_form` clears the
  full live state (value, checked/file state, selection, IME preedit, custom
  validity and the dirty flag) of every form-owned control, including
  controls associated through `form="..."` outside the form, while leaving
  unrelated controls untouched; a cancelable `reset` event still runs first.
  Tests: the crate's forms test
  (`reset_form_clears_associated_outside_controls_and_all_state`) and
  `t/2105-jawn-web-engine.t`.
- **A2 submission request builder started 2026-12-23:**
  `FormSubmission::to_request(boundary)` returns a `SubmissionRequest`
  (method, url, content_type, body): GET/HEAD data is appended as a
  urlencoded query before any `#fragment` (honouring an existing `?`/`&`),
  while other methods send the encoded body and content type. Tests: the
  crate's forms test
  (`submission_request_appends_get_queries_and_post_bodies`) and
  `t/2105-jawn-web-engine.t`.
- **A2 form state pseudo-classes started 2026-12-23:** `src/css.rs` parses
  and matches `:required`, `:optional`, `:read-only`, `:read-write`,
  `:enabled`, `:in-range` and `:out-of-range` through `SelectorTarget`; the
  parsed-tree and live DOM targets resolve them from control tags/attributes,
  disabled state, `contenteditable`, and `min`/`max` range status shared with
  validation (`forms::control_range_status`, `Dom::range_status`). Tests: the
  crate's css/forms tests (`parses_and_matches_form_state_pseudo_classes`,
  `form_state_pseudo_classes_follow_live_dom`) and
  `t/2105-jawn-web-engine.t`.
- **A2 click_at mouse dispatch started 2026-12-23:** `Dom::click_at`
  dispatches `click` with `client_x`/`client_y`, `button` and a buttons
  bitmask, forwards the pointer fields through label activation and applies
  the same default actions and `preventDefault` handling as `click`. Tests:
  the crate's forms test
  (`click_at_carries_coordinates_and_applies_defaults`) and
  `t/2105-jawn-web-engine.t`.
- **A2 SubmitEvent submitter and image coordinates started 2026-12-23:**
  `Event` gains `submitter` (`SubmitEvent.submitter`, `with_submitter`);
  `submit_form_with` sets it on the dispatched `submit` event,
  `submit_form_at(form, submitter, x, y)` adds `name.x`/`name.y` entries for
  an `<input type="image">` submitter (replacing the single-pair
  `submitter_entry`, with `0,0` when no click point is given), and `click_at`
  on an image submits with the click coordinates. Tests: the crate's
  events/forms tests (`submitter_rides_the_submit_event`,
  `submit_event_carries_submitter_and_image_coordinates`) and
  `t/2105-jawn-web-engine.t`.
- **A2 mouse move and dblclick dispatch started 2026-12-23:**
  `Dom::mouse_over`/`mouse_out` dispatch bubbling, cancelable events with
  `related_target` and `client_x`/`client_y`; `mouse_enter`/`mouse_leave`
  dispatch non-bubbling, non-cancelable ones; `double_click` dispatches a
  bubbling, cancelable `dblclick` with coordinates, `button` and its buttons
  bitmask. Tests: the crate's events test
  (`mouse_over_out_enter_leave_and_dblclick_dispatch`) and
  `t/2105-jawn-web-engine.t`.
- **A2 implicit form submission on Enter started 2026-12-23:**
  `Dom::default_submit_button` finds a form's first submit button (or
  image) and `implicit_submit` clicks it (honouring a prevented click) or,
  with no default button and at most one blocking text input, submits the
  form; `key_down` Enter on an `<input>` commits the value and calls
  `implicit_submit` (textareas and multi-input forms stay put). Tests: the
  crate's forms test
  (`enter_implicitly_submits_a_form_via_its_default_button`) and
  `t/2105-jawn-web-engine.t`.
- **A2 keyboard activation started 2026-12-23:** `Dom::key_down` activates
  buttons and inputs through `click`: Enter on `button`/
  submit/reset/button/image inputs, and Space on those plus checkboxes and
  radios, honouring `preventDefault` on the `keydown`; Space still types into
  an editable control and Enter on a text input still commits and
  implicitly submits. Tests: the crate's forms test
  (`key_down_activates_buttons_with_enter_and_space`) and
  `t/2105-jawn-web-engine.t`.
- **A2 radio group required validation started 2026-12-23:** live validity
  checks whether any radio in the same `name`/form-owner group is checked
  before reporting `value_missing` for a required radio, so one checked
  radio satisfies the group (unnamed radios and other forms' radios stay
  separate groups). Tests: the crate's forms test
  (`required_radio_group_needs_one_checked_radio`) and
  `t/2105-jawn-web-engine.t`.
- **A2 maxlength enforcement started 2026-12-23:** `insert_text` clamps
  inserted text to the control's `maxlength` (text-entry input types and
  textarea; number and programmatic `set_value` are unaffected), trims the
  `beforeinput`/`input` data to the inserted part, emits no events when the
  value is already full and leaves the caret after the inserted text. Tests:
  the crate's forms test (`insert_text_respects_maxlength`) and
  `t/2105-jawn-web-engine.t`.
- **A2 select event and set_range_text started 2026-12-23:** `Dom::select`
  selects the whole editable value and dispatches a bubbling,
  non-cancelable `select` event (detail = value) when the selection changes;
  `Dom::set_range_text` replaces a clamped, ordered character range, moves the
  caret after the replacement, updates the value silently (no
  `input`/`beforeinput`) and reports whether it changed. Tests: the crate's
  forms test (`select_event_and_set_range_text_edit_without_input_events`)
  and `t/2105-jawn-web-engine.t`.
- **A1 protocol screen platform started 2026-12-23:** the generic Manager
  `UiState` stream route (`GET /manager/ui/state`, `WEBSOCKET
  /manager/ui/stream` in `lib/JawnOS/Controller/manager_ui.pm` +
  `lib/JawnOS/Routes/manager_ui.pm`) and the line transport
  `scripts/engine_ui_bridge.pl` share one screen registry in
  `lib/JawnOS/Domain/UiProtocol.pm` (`ui_protocol_item`/`panel`/`text`/`button`,
  `ui_protocol_state`, `ui_protocol_action`). The Clock screen is the first
  protocol screen (`clock.refresh`). The next app ports remain. Tests:
  `t/2108-engine-ui-protocol.t`.
- **A1 widget/role set landed 2026-12-23:** the protocol adds `input` (value,
  placeholder, caret, focus), `list` (scroll offset/extent, wheel `scroll`
  actions, keyboard Up/Down/PageUp/PageDown/Home/End, a painted scrollbar) and
  `image` (base64 raw RGBA decoded by `src/image.rs` into `Paint::Image`), plus
  node clip rectangles and engine-owned focus (`Tab`/`Shift+Tab`, a focus ring,
  focus surviving state snapshots, the Manager `focused` hint). Inputs emit
  `text` actions for characters/IME commits (a local `Preedit` event shows the
  composition and clears on commit), and Wayland binds
  `zwp_text_input_manager_v3`/`zwp_text_input_v3` to enable the IME with input
  focus and carry preedit/commit strings. The Perl builders
  (`ui_protocol_input`/`list`/`image`/`image_rgba`) and a self-contained
  `widgets` demo screen drive `examples/screen.rs` through the live bridge.
  Verified on the table (Sway 1.12, `wayland-1`, 2026-12-23): the 480x320 screen
  presented one frame over five idle seconds; clicking the input and typing `ada`,
  selecting row 0, pressing Down twice, a wheel notch over the list and the Add
  button emitted the expected `text`/`press`/`key`/`scroll` actions (13 frames);
  the screenshot showed the focus ring `#4da3ff`, the 16x16 RGBA logo colours
  and the typed text. Tests: the crate's widget tests and
  `t/2109-engine-ui-widgets.t`.
- **SpiderMonkey backend removed 2026-12-25:** the opt-in `spidermonkey`
  feature, `src/spidermonkey.rs`, `c/spidermonkey_shim.cpp`, `build.rs` and the
  `route_page` example were deleted. `jawnjs` is the engine's JavaScript
  runtime behind the `JsRuntime` seam; `v8` stays a reserved name that degrades
  to `none`.
- **Typed route bridge landed 2026-12-23:** `src/routes.rs` +
  `src/routes_generated.rs` (196 routes, generated by
  `scripts/engine_route_catalog.pl` from `perl/gb/app_actions_generated.pl`)
  give each declared `app.do` action its method, path, kind, declared and
  required parameters and confirm line; `src/route_bridge.rs` validates
  `jawnos_route(name, key, value, ...)`, `RouteBridge` installs it on the
  `JsRuntime` seam and `LineRouteTransport` speaks the line protocol of
  `scripts/engine_route_bridge.pl`, which resolves the route in
  `JawnOS::Routes` and dispatches it through a synthetic Mojo transaction like
  `Manager::app_action_execute`. `ROUTE_SHIM_JS` exposes
  `jawnos.route(name, params)` over the host function; `RouteBridge::install`
  (and `Page::install_route_bridge`/`run_scripts_with_routes`) hand the bridge
  to any `JsRuntime` backend and install storage, cookies, fetch and routes
  before page script. Tests: the crate's route tests (including `jawnjs`
  evaluating `jawnos.route`), `t/2109-engine-route-bridge.t` and
  `t/2105-jawn-web-engine.t`.
- **A1 per-window solo/coordinator switch landed 2026-12-23:**
  `src/screen_mode.rs` adds `ScreenMode` (`solo`/`coordinator`) and
  `WindowProfile` (solo binds its surface to `jawnos-window:<window_id>` via
  `page_surface_app_id`, coordinator advertises `jawnos-coordinator`; mode
  actions `window.mode:solo|coordinator|switch|toggle`); `WaylandWindow::
  set_title`/`set_app_id` and `WaylandHost::set_window_identity` follow a
  runtime switch. `examples/screen.rs` is the unified runner: `--mode`,
  `--window-id`, `--app`, `--title`, `--solo-bridge`/`--coordinator-bridge`; it
  reads a Manager protocol screen or the compositor list, starts coordinator
  mode with the offline bar until the first list line, and respawns the bridge
  on a mode switch. The coordinator bar and the Widgets demo screen expose
  `window.mode:switch` controls. Verified on the table (Sway 1.12,
  `wayland-1`, 2026-12-23): a solo `widgets` window
  (`jawnos-window:window_10`, 480x320) clicked Mode and became the coordinator
  (`jawnos-coordinator`, `JawnOS Coordinator`), then clicked App and returned
  to `JawnOS widgets`; the log recorded both mode actions and 5 frames total.
  Tests: the crate's `screen_mode` tests and `t/2110-engine-window-mode.t`.
- **JS DOM bindings landed 2026-12-23:** `src/dom_bindings.rs` exposes the live
  `Dom` through `__jawn_dom_*` host functions and `DOM_SHIM_JS` builds
  `document` (query/id/create/body/head/documentElement/title), node/element
  wrappers (`textContent`, `innerHTML`, attributes, children, mutation,
  `querySelector`, `matches`, `cloneNode`), `window.location`,
  `Event`/`CustomEvent` and capture/target/bubble listeners. Host functions are
  linked to the borrowed DOM for one script turn by a guard that unlinks on
  drop; `Page::run_scripts_for_url_with_dom` / `run_scripts_with_dom` install
  the bindings and run page scripts. Tests: the crate's DOM-binding tests
  (including `jawnjs_renders_route_data_into_the_page`),
  `t/2109-engine-route-bridge.t` and `t/2105-jawn-web-engine.t`. Full form
  state/focus/IME bindings remain.
- **A2 JS form state and focus bindings landed 2026-12-23:**
  `src/dom_bindings.rs` exposes `__jawn_dom_value`/`__jawn_dom_set_value`,
  `checked`, `disabled`, `focus`/`blur`, `activeElement`, `form` and
  `form.elements` host functions and adds element `value`/`checked`/`disabled`/
  `name`/`type`/`form`/`elements` properties plus `focus()`/`blur()` and
  `document.activeElement` to `DOM_SHIM_JS`. Tests: the crate's
  `form_state_and_focus_host_functions_update_the_dom` and
  `t/2105-jawn-web-engine.t`.
- **A2 DOM classList, dataset, style and closest landed 2026-12-23:**
  `src/dom_bindings.rs` adds `__jawn_dom_attr_names`,
  `__jawn_dom_class_list`/`has_class`/`add_class`/`remove_class`/
  `toggle_class` and `__jawn_dom_closest` host functions; `DOM_SHIM_JS` builds
  element `classList` (`add`/`remove`/`toggle`/`contains`/`replace`/`item` and
  `length`/`value`), `dataset` (camelCase `data-*` attributes, a Proxy when
  available), `style` (`cssText`, `getPropertyValue`/`setProperty`/
  `removeProperty`, property access) and `closest()`. `classList` keeps the
  class attribute in sync (emptying removes it) and `closest()` walks element
  ancestors with the live selector matcher. Tests: the crate's
  `class_list_attr_names_and_closest_host_functions_drive_the_dom` and
  `t/2105-jawn-web-engine.t`.
- **A2 DOM insertion APIs and fragments landed 2026-12-23:** `src/dom.rs` adds
  `insert_adjacent_html` (beforebegin/afterbegin/beforeend/afterend, parsed
  fragments inserted in source order with mutation records); `src/dom_bindings.rs`
  adds the `__jawn_dom_insert_adjacent_html`/`__jawn_dom_next_sibling` host
  functions and `DOM_SHIM_JS` element `before`/`after`/`replaceWith`,
  `prepend`/`append`/`replaceChildren`, `insertAdjacentHTML`/
  `insertAdjacentText`/`insertAdjacentElement` and
  `document.createDocumentFragment()` (nodeType 11; fragments expand when
  appended or inserted). Tests: the crate's
  `insert_adjacent_html_places_fragments`,
  `insertion_apis_and_fragments_drive_the_live_dom` and
  `t/2105-jawn-web-engine.t`.
- **A1 real app ports landed 2026-12-23:** Music
  (`lib/JawnOS/Domain/UiMusic.pm`), Weather (`UiWeather.pm`) and Store
  (`UiStore.pm`) register protocol screens beside Clock. Music shows the
  cached track title, artist/album, playback state and progress bar and drives
  Prev/Play-Pause/Next/Refresh through `Manager::music_transport_local()`.
  Weather shows the home place's kept reading: location, temperature,
  condition, feels-like, high/low/rain and up to three daily lines; Refresh
  asks `weather_fetch` for a fresh reading. Store lists the open orders with
  their totals and a scrollable list (wheel and keyboard) and opens a new
  walk-in order through `store_register_order_open()`. Shared text fitting is
  `ui_protocol_fit_text`; the three screens are loaded by `UiProtocol` and
  mapped in `Domain/Loader.pm`. Verified on the table (Sway 1.12,
  `wayland-1`, 2026-12-23): live Music, Weather and Store solo windows each
  read the running Manager, opened with their page-window app_id and presented
  one frame over a five-second idle run; Store's Refresh press emitted
  `store.refresh` and presented two more frames. Tests:
  `t/2111-engine-ui-apps.t`.
- **A1 Activity protocol screen landed 2026-12-23:** `lib/JawnOS/Domain/UiActivity.pm`
  registers the `activity` screen over `subs::activity_recent(20)`: it lists the
  devices stamped active (newest first, a relative last-seen line computed from
  the row's epoch ms), scrolls with wheel and keyboard like the Store list and
  refreshes with `activity.refresh`; it is loaded by `UiProtocol` and mapped in
  `Domain/Loader.pm`. Tests: `t/2111-engine-ui-apps.t`.
- **A1 Notes protocol screen landed 2026-12-23:** `lib/JawnOS/Domain/UiNotes.pm`
  registers the `notes` screen over `subs::notes_category_rows()` and
  `subs::notes_category_list()`: it lists note rows for the selected category
  (All notes plus each house category, cycled with the Category button),
  collapses note whitespace, marks completed notes `(done)`, scrolls with wheel
  and keys and refreshes with `notes.refresh`; it is loaded by `UiProtocol` and
  mapped in `Domain/Loader.pm`. Tests: `t/2111-engine-ui-apps.t`.
- **A1 Engine, Power, Vacation, Climate and Network protocol screens landed 2026-12-24:**
  five more read-only protocol screens join the first ports. `lib/JawnOS/Domain/UiEngines.pm`
  reads `engine_status_report()` and lists the Audio/Video supervisors with
  running/stale state, pid and restarts (`engines.refresh`). `UiPower.pm` reads
  `power_battery_read()` and shows the battery percentage, charging state, AC,
  voltage, temperature and ETA (`power.refresh`). `UiVacation.pm` reads
  `vacation_status()` and lists the active state and each stored period with its
  range and state (`vacation.refresh`). `UiClimate.pm` reads the `room_climate`
  document (and `sensor_house_room_read()`) and lists each room's temperature
  and humidity (`climate.refresh`). `UiNetwork.pm` reads
  `network_takeover_state()` and lists the managed dhcpcd/connman units with
  their enabled state (`network.refresh`). All five register through `UiProtocol`
  and map in `Domain/Loader.pm`. Tests: `t/2111-engine-ui-apps.t`.
- **A1 Packages, Clothesline, Notifications, People and Tasks protocol screens landed 2026-12-24:**
  five more read-only protocol screens join the app ports. `lib/JawnOS/Domain/UiPackages.pm`
  reads `packages_status()` and lists the detected package managers with their versions
  (`packages.refresh`). `UiClothesline.pm` reads `clothesline_app_setting()` and lists each
  clothesline schedule with its plan, next date and visibility (`clothesline.refresh`).
  `UiNotifications.pm` reads `Manager::notification_grabber({})` and lists recent notices
  with their message and relative time (`notifications.refresh`). `UiPeople.pm` reads
  `people_index()` and the active `people` rows and lists each person with their
  relationship (`people.refresh`). `UiTasks.pm` reads the app's `settings.tasks` checklist
  and lists each task with its open, done or expired state (`tasks.refresh`). All five
  register through `UiProtocol` and map in `Domain/Loader.pm`. Tests:
  `t/2111-engine-ui-apps.t`.
- **A1 Stage, Help, Games, Phone and Search protocol screens landed 2026-12-24:**
  five more protocol screens join the app ports. `lib/JawnOS/Domain/UiStage.pm`
  reads the stored Stage scene catalogue and device registry and lists each scene
  with its room and mode (`stage.refresh`). `UiHelp.pm` reads `help::catalogue()`
  and lists topics by category, cycling the category filter (`help.category`,
  `help.refresh`). `UiGames.pm` reads `game_library()` through a cache keyed by
  `game_revision()` and lists each game with its system (`games.refresh`).
  `UiPhone.pm` reads recent phone appointments through
  `Manager::_phone_recent_calls()` and lists each call with its number, type,
  duration and relative time (`phone.refresh`). `UiSearch.pm` keeps a typed term
  and calls `Manager::search_app_matches()` on Enter or Search to list matching
  apps (`search.go`, `search.clear`). All five register through `UiProtocol` and
  map in `Domain/Loader.pm`. Tests: `t/2111-engine-ui-apps.t`.
- **A1 Office, Display, Sound, Email and Camera protocol screens landed 2026-12-24:**
  five more protocol screens join the app ports. `lib/JawnOS/Domain/UiOffice.pm`
  reads `JawnOS::Office::Store::office_document_list()` and lists each document
  with its kind, hiding private documents while the private grant is closed
  (`office.refresh`). `UiDisplay.pm` reads `remote_machine_lister()` and lists
  each linked peer with its reachable state and privilege (`display.refresh`).
  `UiSound.pm` reads `sound_channels()` and lists each house channel with its
  volume and mute state (`sound.refresh`). `UiEmail.pm` reads
  `Manager::email_folder_counts()` and `Manager::email_extra_folders()` and
  lists each mail folder with its count (`email.refresh`). `UiCamera.pm` reads
  the unclaimed Camera appointments and lists each waiting file with its type
  (`camera.refresh`). All five register through `UiProtocol` and map in
  `Domain/Loader.pm`. Tests: `t/2111-engine-ui-apps.t`.
- **A1 Health, Reminders, Embedded, Crypto and Process Monitor protocol screens landed 2026-12-24:**
  five more read-only protocol screens join the app ports. `lib/JawnOS/Domain/UiHealth.pm`
  reads the canonical Health projection (`health_logic_projection('health')`) and lists its
  rest/recurrence sentences (`health.refresh`). `UiReminders.pm` reads `clock_state()` and lists
  every alarm and timer (`reminders.refresh`). `UiEmbedded.pm` reads `ble_device_listing()` and
  lists the sighted BLE radios with hostname, last-seen and distance (`embedded.refresh`).
  `UiCrypto.pm` reads `crypto_wallets_report()` and lists each wallet with native amount, fiat
  value and tx count (`crypto.refresh`). `UiProcesses.pm` reads load average, memory and uptime
  through `JawnOS::Platform::Process` (no remote relay, no raw pid table) for the Process Monitor
  headline (`process_monitor.refresh`). All five register through `UiProtocol`, require in
  `UiProtocol.pm` and map in `Domain/Loader.pm`. Tests: `t/2111-engine-ui-apps.t`.
- **A1 Scan pool reads OCR without a controller landed 2026-12-25 (job 00000232):**
  `lib/JawnOS/Domain/Scan.pm` adds `subs::scan_pool_items($suds)`, the unclaimed scan
  pool read with a supplied decryption key (an empty key leaves OCR blank and the
  kind `blank`); `Manager::scan_pool_items($c)` delegates with the session key and
  `UiScan.pm` calls it with `subs::session_suds(undef)`. Tests:
  `t/2111-engine-ui-apps.t`, `t/293-scan-app.t`.
- **A1 Market, Warehouse, Accounting, Cards and Scan protocol screens landed 2026-12-25:**
  five more read-only protocol screens join the app ports. `lib/JawnOS/Domain/UiMarket.pm`
  reads the shopping list through `Manager::market_list()` and lists each row with its
  need/want kind, vendor and cart flag (`market.refresh`). `UiWarehouse.pm` reads the shelf's
  low-stock rule (`subs::warehouse_low_stock`) and lists each low item with its state and days
  left (`warehouse.refresh`). `UiBudget.pm` reads open payables through
  `Manager::accounting_payables` and lists each bill with vendor or item, app, balance and age
  plus the total (`budget.refresh`). `UiCards.pm` reads the kept draw history
  (`subs::cards_list`) for the stored cards mode and lists each draw's title and cards
  (`cards.refresh`). `UiScan.pm` reads the unclaimed scan pool (`Manager::scan_pool_items`) and
  lists each waiting page with its kind and file type (`scan.refresh`). All five register
  through `UiProtocol`, require in `UiProtocol.pm` and map in `Domain/Loader.pm`. Tests:
  `t/2111-engine-ui-apps.t`.
- **A1 Travel, Inventory, Folders, Chat and Measures protocol screens landed 2026-12-25:**
  five more read-only protocol screens join the app ports, with public domain readers where
  the panels had private or controller-bound helpers. `lib/JawnOS/Domain/UiTravel.pm` reads the
  saved places and recent trips through `subs::travel_place_list`/`subs::travel_trip_list`
  (wrapping `GuideTravel`'s private readers) and lists each place with coordinates and each
  trip with its day and fix count (`travel.refresh`). `UiInventory.pm` reads
  `subs::inventory_app_overview` (new in `GuideInventory.pm`) and lists each tracked app with
  its record count, total time and total money (`inventory.refresh`). `UiFolders.pm` reads
  `subs::folders_home_listing` (new in `GuideFolders.pm`, keeping the private gate, home-only
  bound and sealed-name rule) and lists folders first, files and sealed names (`folders.refresh`).
  `UiChat.pm` reads `subs::chat_conversation_list` (new in `GuideChat.pm`) and lists each
  conversation with kind, latest preview and unread count (`chat.refresh`). `UiMeasures.pm`
  reads the stored `settings.measures` JSON (falling back to `$gb::measures`) and lists each
  measure with its name, app and PV (`measures.refresh`). All five register through
  `UiProtocol`, require in `UiProtocol.pm` and map in `Domain/Loader.pm`. Tests:
  `t/2111-engine-ui-apps.t`.
- **A1 Appointments, Remote, Security, Studio and Synth protocol screens landed 2026-12-25 (job 00000259):**
  five more read-only protocol screens join the app ports, with public domain readers
  (`appointments_recent` in `GuideAppointments.pm`, `security_overview` in `GuideSecurity.pm`,
  `studio_overview` in `GuideStudio.pm`, `synth_overview` in `GuideSynth.pm`; `subs::remote_machine_lister`
  for Remote). `UiAppointments.pm` lists recent appointments through the panel visibility and
  private gate (`appointments.refresh`); `UiRemote.pm` lists each linked peer with address,
  reachable state and privilege (`remote.refresh`); `UiSecurity.pm` reads `security_overview`,
  which keeps the fingerprint gate first and returns no items while locked (`security.refresh`);
  `UiStudio.pm` lists the Studio songs, last song and engine/transport status (`studio.refresh`);
  `UiSynth.pm` lists the preset families with counts from the shipped presets file, parsed as data
  (`synth.refresh`). All five register through `UiProtocol`, require in `UiProtocol.pm` and map in
  `Domain/Loader.pm`. Tests: `t/2111-engine-ui-apps.t`.
- **A1 Folders navigation, Inventory measures and Travel route detail landed 2026-12-25 (job 00000260):**
  the three A1 depth screens add read-only depth behind the landed readers. `UiFolders.pm` keeps
  the current folder in its view, opens a child folder (`folders.open:<n>`) and goes back
  (`folders.back`), and shows the archive queue (`subs::folders_pending_queue`) and this machine's
  free space (`subs::folders_home_status`); it still keeps the private lock and home-only bound.
  `UiInventory.pm` lets a tracked app row be selected (`inventory.select:<n>`), reads its measures
  through `subs::inventory_app_measures` (new in `GuideInventory.pm`) and cycles them with
  `inventory.measure`, with `inventory.back` to the overview. `UiTravel.pm` cycles the trip
  window between 7, 30 and 90 days (`travel.period`) and selects a trip (`travel.select:<n>`) for
  its route and nearest-place detail through `subs::travel_trip_detail` (new in `GuideTravel.pm`),
  with `travel.back` to close the detail. All three map their new helpers in `Domain/Loader.pm`.
  Tests: `t/2111-engine-ui-apps.t`.
- **A1 next five protocol screens landed 2026-12-26 (A10.2):** the remaining read-only Manager pages port to native protocol screens behind the existing UiProtocol entry: Evaluation headlines (`UiEvalHeadlines.pm`, over `evaluation_headline_list`), Evaluation reports (`UiEvalReports.pm`, over `evaluation_history_reports`), Handbook journal (`UiHandbookJournal.pm`, over `Manager::handbook_journal_entries`), Appointment activity (`UiApptRollup.pm`, over `appointment_rollup('__president')`) and Tracked apps (`UiApptNames.pm`, over `appointment_names`). All five register through `UiProtocol`, are required in `UiProtocol.pm`, map their view subs in `Domain/Loader.pm` and are covered by `t/2192-jawn-web-ui-a10-screens.t`; `t/2111-engine-ui-apps.t` and `t/91-domain-loader-qa.t` stay green.
- **A1 next five protocol screens landed 2026-12-26 (A10.2, second batch):** the remaining tractable list/detail pages port to native protocol screens: Mailbox messages (`UiMailbox.pm`, over `Manager::email_folder_rows`/`email_threads`/`email_thread_annotate`), People relationships (`UiPeopleRels.pm`, over `people_index`/`people_chips`), People duplicates (`UiPeopleDupes.pm`, over `people_list`/`people_duplicate_groups`), Appointment stats (`UiApptStats.pm`, over `appointment_rollup`/`appointment_statistics_for`) and Video sources (`UiVideo.pm`, over the optional `JawnOS::Video::Engine` status/cameras socket). All five register through `UiProtocol`, are required in `UiProtocol.pm`, map their view subs in `Domain/Loader.pm` and are covered by `t/2193-jawn-web-ui-a10-screens2.t`; `t/2111-engine-ui-apps.t` and `t/91-domain-loader-qa.t` stay green.
- **A10.2 legacy-view exceptions recorded 2026-12-26 (job 00000328 close):** after ten native protocol screens in two five-screen batches (`v0.1.7445`, `v0.1.7450`), the remaining Manager templates are not read-only list/detail views and stay on the legacy WebUI/Qt content view (the per-window fallback from the content-view seam, jobs `00000247`/`00000250`) for the native v1 migration. Excepted until a dedicated bridge, reader or engine lands: terminal/pty (`terminal`, `terminal/*`); code/text editors and the IDE (`ide`, `ide_agent`, `ide_files`, `project`, `text_editor`, `editor`); the in-engine browser (`internet`, `web/*`), itself the jawn-web A-engine compatibility-matrix target (A7/A11); streaming rich chat/pen (`pen`, `coding_chat`); write-heavy configure/controller/settings forms (`configure/*`, `controller`, `controllers/*`); and rich media plus single-record detail needing media-store readers or list-to-detail/depth navigation (`gallery_home`, `gallery_album`, `image_functions`, the `video` player, `box_office`/office detail, `people_person`, `appointment_details`/`appointment_wrapper`). Each keeps the legacy content view with no loss of function; the native pty/editor/web/rich-edit engines, media-store readers and detail/depth protocol are the deferred follow-ups, tracked in the active A6/A8/A9/A11 engine lanes and revisited at the A11 cutover. This is the documented "ported or legacy-view exception" completion for the A10.2 umbrella: job `00000328` closes, with the not-yet-native work living on in those engine/follow-up lanes rather than as read-only protocol lists.
- **A10.4 Intelligence protocol screen landed 2026-12-27 (job 00000502):** the Intelligence
  app's Overview (`templates/apps/intelligence.html.ep`, its overview panel) ports read-only
  behind `UiProtocol` as `lib/JawnOS/Domain/UiIntelligence.pm` over
  `subs::intelligence_summary`: the three token windows, the house daily budget, the provider
  split, the top agents and evaluations, and the recent calls, with refresh and scroll
  actions. Required in `UiProtocol.pm`, mapped in `Domain/Loader.pm`, covered by
  `t/2197-jawn-web-ui-a10-screens3.t`; `t/2111` and `t/91` stay green. Still on the legacy
  view from the A10.2 exception list: `window_share` (a live window pixel-stream viewer
  needing a streaming protocol view) and `information` (a single-transaction detail, the
  `box_office`/office detail exception).
- **A3 floats and clear landed 2026-12-23:** `src/style.rs` parses `float`
  (left/right/none) and `clear` (left/right/both/none); `src/layout.rs` adds a
  `FloatContext` that places shrink-to-fit floats at the container edge
  (wrapping beside same-side floats and onto a new line when the row is full),
  narrows following inline lines beside active floats (moving a line below the
  float when no width remains) and moves `clear`ed boxes below the named
  floats. Tests: the crate's float tests
  (`float_left_pushes_following_text_to_the_right`,
  `float_right_sits_at_the_right_edge_and_text_wraps_left`,
  `two_left_floats_sit_side_by_side_and_wrap_onto_a_new_line`,
  `clear_both_moves_the_next_block_below_the_float`, `parses_float_and_clear`)
  and `t/2105-jawn-web-engine.t`.
- **A5 durable profile store landed 2026-12-23:** `src/storage.rs` adds
  `Profile` (persistent cookies plus per-origin `localStorage`),
  `Profile::capture`/`apply`, atomic `save_to_path`/`load_from_path` in a
  versioned length-prefixed binary format, `save_profile`/`load_profile`, and
  `CookieJar::all_cookies`/`replace_cookies` plus `Storage::local_origins`/
  `replace_local`. Session cookies and `sessionStorage` are dropped on load and
  expired cookies are pruned on capture/apply; malformed or truncated files are
  refused without touching the current jar or storage. Tests: the crate's
  profile tests
  (`profile_persists_cookies_and_local_storage_and_drops_session_state`,
  `profile_drops_expired_cookies_on_load`,
  `corrupt_profile_files_are_rejected_without_touching_state`) and
  `t/2105-jawn-web-engine.t`.
- **A5 XHR timeout and withCredentials landed 2026-12-23:** `src/xhr.rs` adds
  `XmlHttpRequest::timeout_ms`/`with_credentials` with `set_timeout`/
  `set_with_credentials`, `XhrHub::set_timeout`/`set_with_credentials`,
  `send_async_at`/`pump_at` (explicit millisecond clock) and `pump` over the
  system clock; an async request whose timeout expires before connect or while
  streaming clears its response, sets status `0` and error `timeout`, and
  delivers `readystatechange`/`timeout`/`loadend`; `withCredentials` maps to
  `Credentials::Include` on fetch. The JS shim gains `timeout`,
  `withCredentials`, `ontimeout`, `onprogress`, `onloadstart`/`onloadend` and
  the `__jawn_xhr_set_timeout`/`__jawn_xhr_set_with_credentials` host
  functions. Tests: the crate's XHR tests
  (`xhr_async_timeout_fires_timeout_and_loadend_before_connect`,
  `xhr_async_timeout_stops_streaming_and_fires_timeout`,
  `xhr_host_functions_cross_the_runtime_seam`) and `t/2105-jawn-web-engine.t`.
- **A3 replaced elements landed 2026-12-23:** `src/style.rs` gives `img`,
  `canvas`, `video`, `iframe`, `embed`, `object` and `svg` inline-block UA
  boxes sized from the presentational `width`/`height` attributes (CSS rules
  override them) with defaults of 16×16 for `img` and 300×150 for the other
  replaced tags plus a neutral placeholder fill; `src/layout.rs` paints `img`
  `alt` text in the box. Tests: the crate's replaced-element tests
  (`replaced_elements_get_ua_boxes_and_attribute_dimensions`,
  `replaced_elements_paint_boxes_from_attributes_and_alt_text`,
  `replaced_default_sizes_and_canvas_iframe_boxes`) and
  `t/2105-jawn-web-engine.t`.
- **A3 vertical-align length and percentage offsets landed 2026-12-25:**
  `src/style.rs` parses `vertical-align` lengths (`4px`, `-2px`) and
  percentages (`50%` of the line box) into `VerticalAlign::Length`/`Percent`;
  `src/layout.rs` shifts an inline-block/replaced box up for a positive offset
  and down for a negative one without changing the line height. Tests:
  `parses_vertical_align`,
  `vertical_align_offsets_inline_blocks_by_length_and_percentage` and
  `t/2105-jawn-web-engine.t`.
- **A3 positioning landed 2026-12-23:** `src/style.rs` parses `position`
  (`static`/`relative`/`absolute`/`fixed`) and the `top`/`right`/`bottom`/`left`
  insets (pixels or percentages); `src/layout.rs` offsets a `relative` block or
  inline-block visually without moving following content, and takes
  `absolute`/`fixed` boxes out of flow at their insets against the parent's
  content box (a parent `height` resolves `bottom`; nested positioned ancestors
  and inline relative offsets landed 2026-12-24 below). Tests: the crate's position tests
  (`parses_position_and_offsets`,
  `relative_position_offsets_a_block_without_moving_following_content`,
  `absolute_position_places_boxes_out_of_flow`) and
  `t/2105-jawn-web-engine.t`.
- **A5 profile page wiring landed 2026-12-23:** `lib.rs` exports `Profile`,
  `save_profile` and `load_profile` from `storage`, and `Page::save_profile`/
  `load_profile` capture/apply the page's persistent cookies and local storage
  at the current time (session state dropped; a corrupt file leaves the page
  unchanged). Tests: the crate's
  `page_profile_helpers_persist_and_restore_state` and
  `page_profile_load_rejects_corrupt_files_without_changing_state` plus
  `t/2105-jawn-web-engine.t`.
- **A2 selector breadth landed 2026-12-23:** `src/css.rs` adds the `an+b`
  microsyntax (`AnPlusB`), `:nth-child`/`:nth-last-child`/`:nth-of-type`/
  `:nth-last-of-type`, `:first-of-type`/`:last-of-type`/`:only-of-type`,
  `:only-child`, `:root` and `:is()`/`:where()` compound selector lists with
  specificity (`:is` takes its most specific argument, `:where` is zero);
  `SelectorTarget` exposes root and child/type positions, resolved by the
  parsed-tree target and the live `DomTarget`. Tests: the crate's css/dom
  tests (`parses_an_plus_b_formulas`,
  `parses_selector_lists_and_nth_pseudo_classes`,
  `matches_tree_resolves_nth_child_and_of_type`,
  `selector_nth_and_type_pseudo_classes_follow_live_dom`) and
  `t/2105-jawn-web-engine.t`.
- **A2 selector :lang and attribute flags landed 2026-12-23:** `src/css.rs`
  parses the attribute selector `i`/`s` case flags (`[type="text" i]` compares
  ASCII case-insensitively across `=`, `~=`, `^=`, `$=`, `*=`) and `:lang(en,
  fr)`; `SelectorTarget::language` resolves the nearest `lang` attribute for
  the parsed tree (`ElementTreeTarget` walks its ancestors) and the live DOM
  (`DomTarget` walks ancestors). Tests: the crate's
  `parses_and_matches_attribute_flags_and_lang`,
  `selector_lang_and_attribute_flags_follow_the_live_dom` and
  `t/2105-jawn-web-engine.t`.
- **A9 accessibility tree landed 2026-12-23:** `src/accessibility.rs` builds an
  `AccessibilityNode` tree (`Role`, `name`, `description`, `level`, `value`,
  `checked`, `selected`, `expanded`, `disabled`/`required`/`readonly`,
  `focused`) from the live DOM (`build_accessibility_tree`,
  `Page::accessibility_tree`): `role` attribute or tag roles, ARIA name order
  (`aria-labelledby`, `aria-label`, labels, `alt`/`value`, contents,
  `placeholder`, `title`), hidden-subtree omission and
  `presentation`/`none` unwrapping. Tests: the crate's accessibility tests
  (`builds_roles_names_and_states_from_a_form`,
  `hides_hidden_subtrees_and_unwraps_presentation_roles`,
  `focus_disabled_and_aria_states_follow_the_dom`,
  `names_use_labelledby_aria_label_placeholder_and_roles`) and
  `t/2105-jawn-web-engine.t`.
- **A9 accessibility ARIA breadth landed 2026-12-23:** `src/accessibility.rs`
  adds `pressed` (`aria-pressed`, mixed stays `None`), `invalid`
  (`aria-invalid`), `current` (`aria-current`), `live` (`aria-live`
  polite/assertive) and `multiselectable` states, `aria-checked` for
  checkboxes, radios, switches and options, `aria-selected` on options, and
  roles `Slider` (`input type=range`, `role=slider`), `ProgressBar`
  (`progress`/`meter`, `role=progressbar`), `Switch`, `RowHeader` (`th
  scope=row`), `Tab`, `TabPanel`, `Toolbar` and `MenuItem`, with
  `aria-valuenow`/`value` exposed on slider/progress values. Tests: the
  crate's `aria_states_and_roles_follow_the_dom` and `t/2105-jawn-web-engine.t`.
- **A9 accessibility descriptions and landmark roles landed 2026-12-23:**
  `src/accessibility.rs` takes `description` from `aria-describedby` before
  `aria-description`/`title`, gives `alert`/`status` their implicit
  `assertive`/`polite` `aria-live` defaults, and maps the `Alert`, `Status`,
  `Note`, `Article`, `Complementary`, `Search`, `TabList`, `Menu`, `MenuBar`,
  `Tooltip`, `Tree`, `TreeItem` and `RowGroup` roles (plus `menu`/`article`/
  `search`/`tbody`/`thead`/`tfoot` tags); `treeitem` names come from its
  contents. Tests: the crate's
  `aria_describedby_landmark_roles_and_live_defaults` and
  `t/2105-jawn-web-engine.t`.
- **A5 downloads landed 2026-12-23:** `src/download.rs` adds `DownloadManager`
  and `Download` with `is_attachment_response`/`record_if_attachment`,
  `Content-Disposition` `filename`/`filename*` parsing,
  `suggested_filename`/`sanitize_filename` (drops directory components and
  illegal characters so `../../etc/passwd` cannot escape the target directory)
  and `save_to_dir`; `Page` owns `downloads` with `record_download` and
  `download_url`. Tests: the crate's download tests
  (`parses_content_disposition_filenames`,
  `suggested_filenames_sanitize_and_fall_back`,
  `download_manager_records_attachments_and_saves_files`,
  `page_downloads_through_the_page_api`) and `t/2105-jawn-web-engine.t`.
- **A5 IndexedDB core landed 2026-12-23:** `src/indexeddb.rs` adds an
  origin-scoped `IndexedDb` (`open` with `StoreOptions` key path/auto-increment,
  `put`/`add`/`get`/`delete`/`clear`/`keys`/`entries`/`count`, database and
  store listing/deletion, validated keys and generated keys); host functions
  `__jawn_idb_*` and `INDEXEDDB_SHIM_JS` (`jawnosIDB`) expose it to page
  script, and `Page` owns `indexeddb` with `install_indexeddb_host_functions`
  wired into `run_scripts_for_url`. Tests: the crate's indexeddb tests
  (`indexeddb_stores_records_per_origin_and_database`,
  `indexeddb_host_functions_cross_the_runtime_seam`,
  `page_indexeddb_round_trips_through_the_page_api`) and
  `t/2105-jawn-web-engine.t`. The asynchronous `indexedDB` API shim landed in v0.1.7100 and has been gated by the house storage policy since A4.12 (2026-12-30, job 00000887).
- **HTML optional end tags landed 2026-12-23:** `src/html.rs` auto-closes an
  open `p` when a block-level start tag begins and `li`, `dt`/`dd`, `option`,
  `optgroup`, `tr`, `td`/`th` and `thead`/`tbody`/`tfoot` when a sibling of
  the same group starts, so tolerant pages parse the intended tree. Tests: the
  crate's `optional_end_tags_close_automatically` and
  `t/2105-jawn-web-engine.t`.
- **HTML named entity breadth landed 2026-12-23:** `src/html.rs` decodes common
  named references beyond `amp`/`lt`/`gt`/`quot`/`apos` (`copy`, `reg`,
  `trade`, dashes, quotes, currency, math/arrows, Latin-1 accents and a few
  Greek letters) in text, RCDATA and attribute values; unknown names stay
  literal. Tests: the crate's `decodes_named_entities_breadth` and
  `t/2105-jawn-web-engine.t`.
- **HTML rawtext elements landed 2026-12-23:** `src/html.rs` parses `xmp`,
  `iframe`, `noembed` and `noframes` content as raw text (markup kept literal,
  entities not decoded, closing tag only on a real tag boundary) and
  `plaintext` consumes everything after its start tag through the end of the
  document. Tests: the crate's `rawtext_elements_keep_markup_as_text`,
  `plaintext_consumes_the_rest_of_the_document` and
  `t/2105-jawn-web-engine.t`.
- **A3 box-sizing and height limits landed 2026-12-23:** `src/style.rs`
  parses `box-sizing` (`content-box`/`border-box`), `min-height` and
  `max-height`; `src/layout.rs` makes a `border-box` width include padding and
  border and clamps the content height with the min/max heights. Tests: the
  crate's sizing tests (`parses_box_sizing_and_min_max_height`,
  `border_box_width_includes_padding_and_border`,
  `min_and_max_height_clamp_the_box`) and `t/2105-jawn-web-engine.t`.
- **A3 text-transform landed 2026-12-23:** `src/style.rs` parses and inherits
  `text-transform` (`uppercase`, `lowercase`, `capitalize`, `none`);
  `src/layout.rs` applies it when text is collected for blocks, inline spans,
  flex and grid items. Tests: the crate's text-transform tests
  (`parses_text_transform_and_inherits_it`,
  `text_transform_changes_painted_text_and_inherits`) and
  `t/2105-jawn-web-engine.t`.
- **A3 overflow hidden clipping landed 2026-12-23:** `src/style.rs` parses
  `overflow` (and `overflow-x`/`overflow-y`) as visible or hidden (scroll/auto
  clip too); `src/layout.rs` clips an overflow-hidden block's child nodes to
  its padding box, intersecting existing clips and shifting clips with
  relative offsets. Tests: the crate's overflow tests (`parses_overflow`,
  `overflow_hidden_clips_children_to_the_box`) and
  `t/2105-jawn-web-engine.t`.
- **A3 border-radius landed 2026-12-23:** `src/style.rs` parses `border-radius`
  (pixels); `src/layout.rs` paints a rounded background (`Node::rounded`) and,
  with a background and border set, a rounded outer border colour with the
  rounded background inset by the border widths (a border-only box keeps
  square strips). Tests: the crate's border-radius tests
  (`parses_border_radius`, `border_radius_rounds_background_and_border`) and
  `t/2105-jawn-web-engine.t`.
- **A3 border-style landed 2026-12-23:** `src/style.rs` parses `border-style`
  (`solid`/`dashed`/`dotted`/`none`) and a style keyword in the `border`
  shorthand/sides; `src/layout.rs` paints dashed (2px on, 2px off) and dotted
  (1px on, 1px off) strips for block and inline borders and skips `none`.
  Tests: the crate's border-style tests
  (`parses_border_style_and_shorthand`,
  `border_style_draws_dashed_and_dotted_borders`) and
  `t/2105-jawn-web-engine.t`.
- **A3 text-decoration landed 2026-12-23:** `src/style.rs` parses and inherits
  `text-decoration` (`underline`, `line-through`, `overline`, `none`; combined
  keywords supported); `src/layout.rs` carries it on inline text runs and
  paints scaled rules under, through or over each text piece. Tests: the
  crate's decoration tests (`parses_text_decoration_and_inherits`,
  `text_decoration_paints_underline_line_through_and_overline`) and
  `t/2105-jawn-web-engine.t`.
- **A3 text-decoration styles landed 2026-12-25:** `src/style.rs` adds
  `text-decoration-color` and `text-decoration-style` (`solid`/`double`/
  `dotted`/`dashed`), also parsed in the `text-decoration` shorthand, and keeps
  `text-decoration-line` from resetting them; `src/layout.rs`
  (`paint_decoration_line`) paints the underline/line-through/overline rules
  with the chosen colour and pattern. Tests:
  `parses_text_decoration_color_and_style`,
  `text_decoration_color_and_styles_paint` and `t/2105-jawn-web-engine.t`.
- **A3 white-space nowrap landed 2026-12-23:** `src/style.rs` parses and
  inherits `white-space` (`normal`/`nowrap`); `src/layout.rs` carries the flag
  on inline text runs and suppresses line wrapping for a nowrap run so its
  words stay on one line. Tests: the crate's nowrap tests
  (`parses_white_space_and_inherits`,
  `white_space_nowrap_keeps_text_on_one_line`) and
  `t/2105-jawn-web-engine.t`.
- **A3 text-indent landed 2026-12-23:** `src/style.rs` parses and inherits
  `text-indent` (pixels); `src/layout.rs` shifts a block's first line right by
  the indent and reduces its first-line width, leaving wrapped lines at the
  container edge. Tests: the crate's text-indent tests
  (`parses_text_indent_and_inherits`,
  `text_indent_shifts_the_first_line_only`) and
  `t/2105-jawn-web-engine.t`.
- **A3 vertical-align landed 2026-12-23:** `src/style.rs` parses
  `vertical-align` (`baseline`/`top`/`middle`/`bottom`); `src/layout.rs`
  offsets an inline-block box on its line for middle and bottom alignment.
  Tests: the crate's vertical-align tests (`parses_vertical_align`,
  `vertical_align_positions_inline_blocks_on_the_line`) and
  `t/2105-jawn-web-engine.t`.
- **A3 UA typography defaults landed 2026-12-23:** `src/style.rs` gives
  headings `h1`/`h2` a 2x font scale and vertical margins (and smaller margins
  for `h3`—`h6`), `hr` vertical margins and a 1px top border, `ul`/`ol` a 14px
  left padding and `blockquote` side/top margins; stylesheet rules and inline
  styles override them. Tests: the crate's UA typography tests
  (`ua_typography_sets_heading_sizes_margins_and_list_indent`,
  `ua_typography_renders_heading_hr_and_list_indent`) and
  `t/2105-jawn-web-engine.t`.
- **A3 vertical margin collapsing landed 2026-12-23:** `src/layout.rs`
  collapses adjacent block siblings' vertical margins to the larger of the
  previous bottom margin and the next top margin, while inline content resets
  the adjacent margin chain. Tests:
  `adjacent_block_margins_collapse_to_the_larger` and
  `t/2105-jawn-web-engine.t`.
- **A3 white-space pre modes landed 2026-12-23:** `src/style.rs` parses and
  inherits `white-space: pre`, `pre-wrap` and `pre-line`; `src/layout.rs`
  preserves spaces and line feeds in the pre modes, wraps only `pre-wrap`,
  and keeps collapsed spaces with line feeds in `pre-line`. Tests:
  `white_space_pre_preserves_spaces_and_newlines`,
  `white_space_pre_wrap_wraps_while_preserving_spaces`,
  `white_space_pre_line_keeps_newlines_but_collapses_spaces` and
  `t/2105-jawn-web-engine.t`.
- **A3 line-height landed 2026-12-23:** `src/style.rs` parses and inherits
  `line-height: normal`, a unitless multiplier or a pixel length;
  `src/layout.rs` advances a line by the largest resolved line height on it
  (at least the natural glyph box). Tests: the crate's line-height tests
  (`parses_line_height_and_inherits`, `line_height_advances_wrapped_lines`)
  and `t/2105-jawn-web-engine.t`.
- **A3 list markers landed 2026-12-23:** `src/style.rs` parses and inherits
  `list-style`/`list-style-type` (`disc`/`circle`/`square`, `decimal`,
  `none`), with `ul` defaulting to a bullet and `ol` to decimal; `src/layout.rs`
  paints a `<li>`'s marker before its content, numbering `<ol>` items from the
  `start` attribute. Tests: the crate's list markers test
  (`parses_list_style_and_inherits`,
  `list_items_paint_bullet_and_decimal_markers`) and
  `t/2105-jawn-web-engine.t`.
- **A3 overflow scrollbars landed 2026-12-23:** `src/style.rs` distinguishes
  `overflow: scroll` and `auto` from `hidden`; `src/layout.rs` clamps a
  scrolling box to its declared height, clips content, and paints a vertical
  scrollbar track and proportional thumb (`auto` only when content overflows,
  `scroll` always). Tests: the crate's
  `overflow_auto_paints_a_vertical_scrollbar_when_content_overflows` test and
  `t/2105-jawn-web-engine.t`.
- **Hidden scrollbars and percentage radii landed 2026-12-28:** the WebUI hides
  every scrollbar (`public/css/universal.css`: `* { scrollbar-width: none }` and
  `*::-webkit-scrollbar { display: none }`); `src/style.rs` now parses
  `scrollbar-width: none` into a per-box flag and `src/layout.rs` skips the
  engine's painted track/thumb for those boxes, so the floating
  `#thejawn_companion` bubble and other `overflow-y: auto` regions no longer
  show a scrollbar no reference browser paints. `border-radius` percentages
  (`50%`, used by status dots, avatars and badges) no longer parse-and-drop:
  `src/style.rs` stores a per-corner percent alongside pixels and
  `src/layout.rs` resolves it against the border box at paint time, so circular
  dots stay round instead of falling back to squares; pixel radii and the px
  longhands are unchanged. Tests: the crate's
  `scrollbar_width_none_hides_the_painted_scrollbar` and
  `percentage_border_radius_rounds_a_square_dot` tests and
  `t/2105-jawn-web-engine.t`. The macOS traffic-light window controls are
  `<img>` icons served as WebP sidecars; a flattened-alpha mirror issue is
  tracked separately as job 00000561.
- **A3 opacity landed 2026-12-23:** `src/style.rs` parses `opacity` (clamped
  to 0–1, stored in hundredths, not inherited); `src/layout.rs` scales the
  alpha of a block's box, scrollbar and descendants, so nested opacity
  compounds. Tests: the crate's opacity tests (`parses_opacity_and_does_not_inherit`,
  `opacity_blends_the_block_and_its_children`) and
  `t/2105-jawn-web-engine.t`.
- **A5 cache heuristic freshness landed 2026-12-23:** `src/cache.rs` gives a
  response with `Last-Modified` and no explicit freshness a heuristic lifetime
  of 10% of its age at store time (capped at one day); `Cache-Control`
  `max-age`/`Expires` still win and a future `Last-Modified` yields no
  heuristic (stored only for revalidation). Tests: the crate's cache tests
  (`heuristic_freshness_uses_ten_percent_of_last_modified_age`,
  `explicit_freshness_overrides_heuristic_and_future_last_modified_is_not_fresh`)
  and `t/2105-jawn-web-engine.t`.
- **A4 slices 0–4 landed 2026-12-23:** `src/runtime.rs` adds
  `RuntimeCapabilities`/`capabilities()` (`jawnjs` reports its version and features)
  and the shared `CONFORMANCE_SCRIPTS` corpus; `src/scripts.rs` collects
  inline/external/module/defer/async specs, fetches external scripts through
  `Network` under `ScriptPolicy`, defers modules, contains per-script failures
  in `ScriptReport` and dispatches guarded `DOMContentLoaded`/`load`;
  `src/timers.rs` owns the clamped/capped timer and animation-frame queue with
  hidden-view suspension, `Page::pump_async_at` turns and `next_wakeup_ms`;
  `src/policy.rs`/`src/storage.rs` add `PagePolicy`, `ScriptPolicy`,
  `CookiePolicy` and `StoragePolicy` (first-party/untrusted presets, cookie and
  storage refusals, route-bridge default-deny, quota/origin allowlists) and
  the house user stylesheet (`HOUSE_STYLESHEET`, `StyleSheet::user_rules`
  applied after inline style); `src/dom_bindings.rs` adds selection/caret/edit,
  IME composition, `selectedValues`/`files`/`validity`, `options`/
  `selectedIndex`, the native↔JS event bridge (`__jawn_dom_dispatch_native`/
  `__jawn_dom_dispatch_js`, `Page::dispatch_event_to_js`), curated
  `navigator`/`console` and the 8 MiB/NUL host-string boundary; `Page::run_page`
  applies policy, installs storage/fetch/XHR/WebSocket/timers/DOM and runs
  scripts. Tests: the crate's policy, script, timer, DOM-binding and storage
  tests (`script_policy_checks_origin_allowlists_and_caps`,
  `external_scripts_fetch_under_policy_and_run_before_deferred_scripts`,
  `script_failures_are_contained_and_reported_per_script`,
  `clamps_short_and_long_delays_order_and_reschedule_intervals`,
  `hidden_pages_suspend_timers_and_animation_frames`,
  `pump_async_fires_due_timers_and_animation_frames_when_visible`,
  `form_selection_ime_files_and_validity_host_functions_roundtrip`,
  `native_event_dispatch_reaches_rust_listeners_and_js_bridge_is_installed`,
  `host_boundary_rejects_oversized_and_nul_strings_and_logs_console`,
  `cookie_policy_refuses_script_cookies_blocked_hosts_and_large_jars`,
  `storage_policy_enforces_origins_ephemeral_profiles_and_quota`,
  `house_user_stylesheet_overrides_site_and_inline_css`,
  `policy_bounds_route_bridge_cookies_storage_and_house_stylesheet`,
  `run_page_applies_policy_and_contains_script_failures`,
  `dispatch_event_to_js_reaches_rust_and_shim_listeners`,
  `runtime_capabilities_report_the_backend_and_features`,
  `conformance_corpus_runs_every_script_through_the_seam`) and
  `t/2105-jawn-web-engine.t`.
- **A5 XHR upload and MIME override landed 2026-12-23:** `src/xhr.rs` adds the
  `XMLHttpRequestUpload` `upload` object (`loadstart`/`progress`/`load`/
  `error`/`loadend` events), `overrideMimeType(mime)` with state and MIME
  validation plus `response_mime_type`, and the
  `__jawn_xhr_override_mime_type`/`__jawn_xhr_response_mime_type` host
  functions. Tests: the crate's XHR tests
  (`override_mime_type_validates_state_and_reports_response_type`,
  `xhr_upload_and_override_mime_host_functions_cross_the_seam`) and
  `t/2105-jawn-web-engine.t`.
- **A2 mouse and pointer event fields landed 2026-12-23:** `src/events.rs` adds
  `button`, `buttons`, `client_x`/`client_y`, `screen_x`/`screen_y`,
  `delta_x`/`delta_y` and pointer `pointer_id`/`pointer_type`/`is_primary` to
  `Event` with `with_button`/`with_buttons`/`with_client`/`with_screen`/
  `with_delta`/`with_pointer` builders. Tests: the crate's
  `mouse_pointer_and_wheel_fields_ride_the_event` and
  `t/2105-jawn-web-engine.t`.
- **A5 cache directives breadth landed 2026-12-23:** `src/cache.rs` honours
  response `Age` (reducing freshness), `immutable` (fresh entries skip reload
  `no-cache`/`max-age=0` revalidation), `must-revalidate`, request
  `max-stale[=N]`/`min-fresh=N` and `Pragma: no-cache` when no
  `Cache-Control` is sent. Tests: the crate's cache tests
  (`age_header_reduces_freshness_and_immutable_skips_reload_revalidation`,
  `request_max_stale_and_min_fresh_gate_stale_responses`,
  `pragma_no_cache_revalidates_when_no_cache_control_is_sent`) and
  `t/2105-jawn-web-engine.t`.
- **A5 Cache Storage core landed 2026-12-23:** `src/cache_storage.rs` adds an
  origin-scoped `CacheStorage`/`Cache` (`open`/`has`/`delete`/`keys`,
  `put`/`match_response`/`match_ignore_search`/`delete`/`keys`/`clear`,
  http(s)-URL validation, `206` and `Vary: *` refusal, `Set-Cookie` stripping);
  host functions `__jawn_caches_*` and `JAWNOS_CACHES_SHIM_JS`
  (`jawnosCaches`) expose it to page script, and `Page` owns `cache_storage`
  with `install_cache_storage_host_functions` wired into `run_scripts_for_url`.
  Tests: the crate's cache-storage tests
  (`cache_storage_is_origin_scoped_and_stores_responses`,
  `cache_storage_validates_urls_status_and_vary_star`,
  `cache_storage_host_functions_cross_the_runtime_seam`,
  `page_cache_storage_round_trips_through_the_page_api`) and
  `t/2105-jawn-web-engine.t`. The asynchronous `caches` API shim is recorded in
  the async Cache Storage API slice below.
- **A7 canvas 2D core landed 2026-12-23:** `src/canvas.rs` adds an RGBA
  `Canvas` (`fill_rect`, `clear_rect`, `stroke_rect`, `stroke_line`,
  `fill_polygon`, source-over alpha blending, bounds clipping) and a `Canvas2D`
  drawing state (`fillStyle`/`strokeStyle` from CSS colours, `lineWidth`,
  `globalAlpha`, path `move_to`/`line_to`/`close_path`/`fill`/`stroke`).
  Tests: the crate's canvas tests (`fill_rect_blends_clips_and_clears`,
  `stroke_rect_and_line_paint_once`, `fill_polygon_scanline_fills_interior`,
  `canvas2d_state_styles_paths_and_global_alpha`) and
  `t/2105-jawn-web-engine.t`. The JS canvas shim is in the A7 canvas shim
  slice and scene presentation is in the canvas scene presentation slice below.
- **A4.1 ES module loader and inline handlers landed 2026-12-23:**
  `src/modules.rs` (`transform_module`, `static_imports`, `run_entry_module`)
  lowers top-level static `import`/`export` into `globalThis.__jawn_modules`,
  resolves and fetches dependencies under `ScriptPolicy`/`Network`, detects
  cycles/depth/count/size, and reports contained `ModuleFailure`s;
  `src/scripts.rs` routes module specs through it; `src/dom_bindings.rs` adds
  `__jawn_dom_inline_handler(s)` with `install_dom_host_functions_with_policy`,
  and the dispatch hook runs `on*` attributes only when
  `ScriptPolicy::allow_inline_handlers` is set. Dynamic `import()` and live
  bindings landed 2026-12-24 below; full export syntax remains.
- **A5 service-worker guard landed 2026-12-23:** `src/service_worker.rs` adds a
  default-deny `ServiceWorkerGuard`: an origin allowlist, same-origin script and
  scope checks, a scope capped to the script's directory, registration storage
  and an attempt log; `__jawn_sw_*` host functions and
  `SERVICE_WORKER_SHIM_JS` install promise-based `navigator.serviceWorker`
  (`register`/`getRegistration`/`getRegistrations`/`unregister`). `Page` owns
  `service_workers` and `run_scripts_for_url*` installs the guard. Tests: the
  crate's service-worker tests
  (`service_worker_guard_refuses_untrusted_origin_and_records_attempt`,
  `service_worker_guard_enforces_same_origin_and_scope_below`,
  `service_worker_host_functions_cross_the_runtime_seam`,
  `run_scripts_for_url_installs_the_service_worker_guard`) and
  `t/2105-jawn-web-engine.t`.
- **A5 IndexedDB persistence landed 2026-12-23:** `src/indexeddb.rs` adds
  `IndexedDb::save_to_path`/`load_from_path` (versioned length-prefixed binary
  format written atomically through a temp file and rename), persisting origins,
  databases, store options, auto-increment state and records; malformed,
  truncated or oversized files are refused with `InvalidData` without touching
  the live store. `Page::save_indexeddb`/`load_indexeddb` expose it to the
  host. Tests: the crate's indexeddb tests
  (`indexeddb_persists_to_disk_and_loads_back`,
  `corrupt_indexeddb_files_are_rejected_without_touching_state`) and
  `t/2105-jawn-web-engine.t`.
- **A5 public-suffix cookie protection landed 2026-12-23:** `src/storage.rs`
  adds `is_public_suffix` with a built-in subset of common multi-label public
  suffixes beside single-label TLDs; `CookieJar::store_set_cookie` refuses any
  public-suffix `Domain` attribute (`com`, `co.uk`, `github.io`, ...), while
  registrable parent domains and host-only cookies still work. Tests: the
  crate's storage tests (`refuses_a_single_label_domain_attribute`,
  `refuses_a_multi_label_public_suffix_domain_attribute`) and
  `t/2105-jawn-web-engine.t`.
- **A5 cookie name prefixes landed 2026-12-23:** `CookieJar::store_set_cookie`
  and `store_cookie_from_script` enforce the RFC 6265bis name prefixes:
  `__Secure-` cookies require `Secure`, and `__Host-` cookies also require
  `Path=/` with no `Domain` attribute (host-only); the prefix match is
  case-sensitive. Tests: the crate's
  `cookie_name_prefixes_require_secure_host_and_root_path` and
  `t/2105-jawn-web-engine.t`.
- **A5 cookie Expires and SameSite=None landed 2026-12-23:** `src/storage.rs`
  parses the `Expires` attribute (IMF-fixdate / RFC 850 / asctime shapes,
  two- and four-digit years) as a unix expiry when `Max-Age` is absent
  (`Max-Age` still wins) and treats an already-expired `Expires` as deletion;
  `SameSite=None` without `Secure` is refused for HTTP and script cookies.
  Tests: the crate's
  `cookie_expires_attribute_parses_and_samesite_none_requires_secure` and
  `t/2105-jawn-web-engine.t`.
- **A5 download history persistence landed 2026-12-23:** `src/download.rs` adds
  `DownloadManager::save_to_path`/`load_from_path` (versioned binary format,
  atomic temp file + rename) persisting ids, URLs, safe filenames, content
  types, attachment flags and bytes; malformed, truncated or oversized files
  are refused with `InvalidData` without touching the live history.
  `Page::save_downloads`/`load_downloads` expose both. Tests: the crate's
  download tests (`downloads_persist_to_disk_and_load_back`,
  `corrupt_download_files_are_rejected_without_touching_state`) and
  `t/2105-jawn-web-engine.t`.
- **A5 asynchronous IndexedDB API landed 2026-12-23:** `src/indexeddb.rs`
  extends `INDEXEDDB_SHIM_JS` with `globalThis.indexedDB`
  (`open`/`deleteDatabase`/`databases`, `createObjectStore`, `transaction`,
  `objectStore().put/add/get/delete/clear/count/getAllKeys/getAll`) over
  promise-scheduled requests with `onsuccess`/`onerror`/`onupgradeneeded` and
  transaction `oncomplete`; `__jawn_idb_open_database`/`create_store`/`databases`/
  `stores` host functions back it while `jawnosIDB` stays. JSON values
  round-trip in the async layer. Tests: the crate's
  `indexeddb_host_functions_cross_the_runtime_seam` and
  `t/2105-jawn-web-engine.t`.
- **A4.2 microtasks and rejection reporting landed 2026-12-23:**
  `src/timers.rs` `TIMER_SHIM_JS` installs `queueMicrotask` over
  `Promise.resolve().then`; `src/rejections.rs` adds `RejectionLog`/`Rejection`
  (dedupe, repeat counts, 64-entry cap, 1 KiB reason cap),
  `MICROTASK_SHIM_JS` (`__jawn_report_rejection`/`__jawn_promise_reject`) and
  host functions; `Page` owns `rejections` with
  `install_rejection_host_functions`/`take_rejections` wired into `run_page`.
  Automatic VM promise-rejection tracking (`jawnjs` tracker
  hook) remains.
- **A4 performance.now and timeOrigin landed 2026-12-23:** `src/timers.rs`
  registers `__jawn_perf_now`/`__jawn_perf_origin` (monotonic elapsed ms from
  an `Instant` and the epoch ms start time) and `TIMER_SHIM_JS` installs
  `globalThis.performance` with `now()` and `timeOrigin`. Tests: the crate's
  `performance_now_and_time_origin_cross_the_timer_shim` and
  `t/2105-jawn-web-engine.t`.
- **A4.1 script watchdog landed 2026-12-24:** `src/watchdog.rs`
  (`ScriptWatchdog`, `WatchdogBudget`, `WatchdogLimits`, `WatchdogStop`)
  enforces per-script instruction/time and per-turn wall-clock budgets;
  `ScriptPolicy` carries `max_script_steps`/`max_script_time_ms`/
  `max_turn_time_ms`; `JsRuntime::set_watchdog` passes the per-script budget to
  the backend; `scripts.rs` reports a killed script under the `watchdog`
  phase, clears the budget and continues with the next script, and skips
  remaining scripts once the turn budget is spent; the `jawnjs` adapter
  forwards the step cap and wall-clock budget to the interpreter. Tests: the crate's
  `watchdog`/`scripts` unit tests,
  `tests/a4_watchdog.rs` and `t/2105-jawn-web-engine.t`.
- **A3 CSS media queries landed 2026-12-23:** `src/css.rs` parses `@media`
  rules (comma-separated queries, `not`/`only`, `screen`/`all`/`print`,
  `min-width`/`max-width`/`width` in px/em) into `MediaQuery`-guarded rules and
  `StyleSheet::for_viewport` filters them in source order; `src/style.rs` skips
  raw media rules and `src/layout.rs` lays out with the viewport-filtered sheet.
  Tests: the crate's css/style/layout tests
  (`parses_media_queries_and_filters_by_viewport`,
  `media_rules_apply_only_in_their_viewport`,
  `media_queries_change_painted_text_with_viewport`) and
  `t/2105-jawn-web-engine.t`.
- **A5 WebAuthn core landed 2026-12-23:** `src/webauthn.rs` adds an
  origin-scoped `WebAuthn` credential store (`register`/`authenticate`/
  `credentials`/`remove`) enforcing secure contexts, effective-domain `rp_id`
  matching (no single-label public suffix), base64url challenges and printable
  user handles, with a per-credential signature counter; host functions
  `__jawn_webauthn_*` + `JAWNOS_WEBAUTHN_SHIM_JS` (`jawnosWebAuthn`) expose it
  and `Page` owns `webauthn` with `install_webauthn_host_functions` wired into
  `run_scripts_for_url`. Tests: the crate's WebAuthn tests
  (`webauthn_registers_credentials_under_the_effective_domain`,
  `webauthn_authenticate_increments_the_signature_counter`,
  `webauthn_host_functions_cross_the_runtime_seam`,
  `page_webauthn_wiring_uses_the_page_url`) and `t/2105-jawn-web-engine.t`.
  Attestation object decoding and ES256 packed self-attestation landed
  2026-12-24 below.
- **A5 WebAuthn navigator.credentials shim landed 2026-12-23:**
  `NAVIGATOR_CREDENTIALS_SHIM_JS` installs `navigator.credentials.create/get`
  and `PublicKeyCredential` over `jawnosWebAuthn` (base64url option encoding,
  `clientDataJSON`, attestation/assertion response shapes, `allowCredentials`/
  `list` lookup), evaluated in the same shim step; `Page` wiring stays one
  eval. Tests: `navigator_credentials_shim_maps_create_get_and_platform_availability`
  and `t/2105-jawn-web-engine.t`.
- **A6 site isolation and permission broker landed 2026-12-23:** `src/process.rs`
  adds `SiteKey`/`ProcessTable`/`ProcessPolicy` (origin+profile isolation, shared
  mode, process cap), `SandboxProfile` (untrusted network-only/no bridge,
  first-party bridge) and `ProcessSupervisor` (bounded crash restarts and
  termination); `src/permissions.rs` adds `Permission`/`PermissionDecision`/
  `PermissionPolicy` (untrusted deny-by-default with WebAuthn allowed and
  gesture-gated prompts; first-party house actions) and `PermissionBroker`
  (stored per-origin decisions, request log, forget/clear). OS content-process
  spawn/IPC and platform permission dialogs remain. Tests: the crate's
  `process`/`permissions` tests and `t/2105-jawn-web-engine.t`.
- **A7 media element core landed 2026-12-23:** `src/media.rs` adds
  `MediaElement` (`<audio>`/`<video>` state: `load`/`play`/`pause`/`seek`/
  `advance`/volume/mute/playback-rate, media events) and `MediaHub` with
  `__jawn_media_*` host functions + `JAWNOS_MEDIA_SHIM_JS` (`jawnosMedia`);
  `Page` owns `media` with `install_media_host_functions` wired into
  `run_scripts_for_url`. Tests: the crate's media tests
  (`media_element_load_play_advance_and_end`,
  `media_element_pause_seek_volume_and_errors`,
  `media_host_functions_cross_the_runtime_seam`,
  `page_media_wiring_exposes_the_hub`) and `t/2105-jawn-web-engine.t`. The JS
  element shims and device sink are in the slice below; native decoding
  follows.
- **A7 WebAudio graph core landed 2026-12-23:** `src/audio.rs` adds an
  `AudioContext` mono graph (`create_oscillator`/`create_gain`/`connect`/
  `disconnect`/`start`/`stop`/`render`, sine/square/sawtooth/triangle
  waveforms, gain, cycle/self-loop/destination-source rejection); host
  functions `__jawn_audio_*` and `JAWNOS_WEB_AUDIO_SHIM_JS` (`jawnosWebAudio`)
  expose it and `Page` owns `audio` with `install_web_audio_host_functions`
  wired into `run_scripts_for_url`. Tests: the crate's audio tests
  (`audio_context_renders_oscillator_sine_and_gain`,
  `audio_context_waveforms_stop_and_restart`,
  `audio_context_rejects_cycles_self_and_invalid_nodes`,
  `web_audio_host_functions_cross_the_runtime_seam`,
  `page_web_audio_wiring_exposes_the_context`) and `t/2105-jawn-web-engine.t`.
  Scheduled automation landed 2026-12-24 below; stereo output and the device sink are in the
  A7 WebAudio stereo slice below, and the JS element shims and media device
  sink are in the media slice.
- **A7 JS canvas shim landed 2026-12-23:** `src/canvas.rs` adds a `CanvasHub`
  (`create`/`context`/`remove`) with `__jawn_canvas_*` host functions
  (`fillStyle`/`strokeStyle`/`lineWidth`/`globalAlpha`, rect/path operations
  and pixel/size queries) and `JAWNOS_CANVAS_SHIM_JS`
  (`jawnosCanvas.create(width, height)` -> `getContext("2d")`); `Page` owns
  `canvases` with `install_canvas_host_functions` wired into
  `run_scripts_for_url`. Tests: the crate's canvas tests
  (`canvas_hub_host_functions_cross_the_runtime_seam`,
  `page_canvas_wiring_exposes_the_hub`) and `t/2105-jawn-web-engine.t`. Scene
  presentation is in the canvas scene presentation slice and path/state
  breadth is in the Canvas 2D curves/arc/state slice below.
- **A4.1/A4.3 dynamic first-party scripts and stylesheets landed 2026-12-24:**
  `src/dynamic_assets.rs` (`DynamicAssetState`, `DynamicAssetReport`,
  `AssetFailure`, `MAX_DYNAMIC_PASSES`, `MAX_DYNAMIC_STYLE_BYTES`) scans the
  live DOM for `<script>`, `<link rel="stylesheet">` and `<style>` elements on
  `Page::pump_dynamic_assets` (and after `Page::run_page`), so a page can add
  or switch its own scripts and stylesheets without reloading. Requests fetch
  through `Network` under `ScriptPolicy::allows_dynamic_asset`: the page's own
  origin (JawnOS) or an explicitly allowed origin only, with outsider origins
  refused; dynamic scripts run through the script watchdog/containment and
  dispatch `load`/`error`; fetched links merge into `Page::refresh_styles`
  and switched/removed links replace or drop their rules.
  `Page::pump_page` drives async work and the dynamic asset pass together.
  `dom_bindings.rs` keeps a persistent DOM slot for later-turn linking (without
  re-installing the shim/listeners) and exposes `src`/`href`/`rel`/`text`/
  `async`/`defer`/`onload`/`onerror` on element wrappers. Tests: the crate's
  `dynamic_assets`/`policy` tests, `tests/a4_dynamic_assets.rs` and
  `t/2105-jawn-web-engine.t`.
- **A5 async Cache Storage API shim landed 2026-12-24:** `JAWNOS_CACHES_SHIM_JS`
  keeps the synchronous `jawnosCaches` helper and now also installs
  `globalThis.caches` with Promise-returning `open`/`match`/`has`/`delete`/`keys`
  and async `Cache` `put`/`match`/`matchAll`/`keys`/`delete`/`clear` over the
  existing `__jawn_caches_*` host functions, matching URL or `{url}` requests
  and exposing async `Response` objects (`text`/`json`/`clone`/`headers`).
  Tests: `cache_storage_host_functions_cross_the_runtime_seam` in
  `src/cache_storage.rs` and `t/2105-jawn-web-engine.t`.
- **A7 jawn-video/jawn-audio JS shims and device sink landed 2026-12-24:**
  `JAWNOS_MEDIA_SHIM_JS` adds `jawnosVideo.create()`/`jawnosAudio.create()`
  over the same audio/video element shim (with `tagName`/`canPlayType` and
  `present()`), and `MediaHub::present_to_sink`/`present_playing` hand
  `SinkFrame`s to the `MediaSink` device seam (plus a `RecordingSink` fake and
  the `__jawn_media_present` host function). Tests:
  `media_device_sink_records_presented_frames`,
  `media_video_and_audio_shims_expose_the_sink_host` and
  `t/2105-jawn-web-engine.t`.
- **A7 canvas scene presentation landed 2026-12-24:** `Canvas::image_data` and
  `Canvas::scene_node` convert an RGBA canvas into a `jawn-ui` `ImageData`,
  and `CanvasHub::scene_node`/`CanvasHub::present` insert it into a `Scene` as
  a `Paint::Image` node scaled into the canvas bounds. Tests:
  `canvas_scene_node_presents_rgba_pixels_into_the_scene`,
  `canvas_hub_presents_a_canvas_into_a_scene` and `t/2105-jawn-web-engine.t`.
- **A4.2 unhandled-rejection console landed 2026-12-24:** `RejectionLog::console_lines`
  and `Page::rejection_console_lines` expose one console line per pending
  rejection; the microtask/rejection shim dispatches an
  `unhandledrejection` event to `onunhandledrejection` and window listeners
  (`preventDefault()` suppresses reporting) and prints the first occurrence
  of a reason through `console.error`. Tests:
  `rejection_console_lines_report_pending_entries`,
  `rejection_host_function_and_microtask_shim_cross_the_seam` and
  `t/2105-jawn-web-engine.t`.
- **A7 RTC and capture core landed 2026-12-24:** `src/rtc.rs` adds `RtcHub`
  (`RtcConnection`, signalling/ICE/connection state, local/remote SDP,
  ICE candidates and ordered/unordered data channels) and a host-granted
  capture seam (`get_user_media`/`get_display_media` fake camera/microphone/
  display tracks with constraint and permission checks), exposed through
  `__jawn_rtc_*` host functions and `JAWNOS_RTC_SHIM_JS`
  (`RTCPeerConnection`, `navigator.mediaDevices`); `Page` owns `rtc` with
  `install_rtc_host_functions` wired into the script runners. Tests:
  `rtc_connection_offer_answer_and_data_channel_flow`,
  `rtc_capture_requires_host_grant_and_produces_tracks`,
  `rtc_host_functions_cross_the_runtime_seam`,
  `page_rtc_wiring_exposes_the_hub` and `t/2105-jawn-web-engine.t`.
- **A4.4 policy caps landed 2026-12-24:** `src/console_log.rs` adds the
  privacy-filtered, rate-limited `ConsoleLog` wired into `__jawn_console` and
  captured script failures; `Network::max_response_bytes` /
  `PagePolicy::max_response_bytes` cap response bodies per policy;
  `StylePolicy` and `StyleSheet::parse_limited` cap stylesheet bytes/rules/
  declarations, and `HOUSE_STYLESHEET` hides 1px tracking images and sets a
  12px body floor. Tests: `console_log`/`policy`/`css` unit tests,
  `tests/a4_policy_caps.rs` and `t/2105-jawn-web-engine.t`.
- **A4.5 crash containment and measurement helpers landed 2026-12-24:**
  `src/containment.rs` adds `CrashLog`/`CrashReport`, `contain` and
  `contain_js` (`catch_unwind` around script eval, module run, timer/rAF/xhr/
  websocket pumps, job draining and DOM event dispatch); `scripts.rs` reports
  a contained panic as a `crash` failure, `Page::crashes` records the phase/
  message, `Page::needs_reload()` tells the host which view to reload, and
  `take_crashes`/`clear_crashes` drain/acknowledge it. `src/measure.rs` adds
  `sample_process` (Linux `/proc` RSS + CPU) and `measure_page`
  (`Measurement` + `to_json`: startup, frame/active ms, frames, CPU delta,
  RSS) for the box/laptop/phone runs. Tests: the crate's `containment`/
  `measure` unit tests, `tests/a4_containment.rs` and
  `t/2105-jawn-web-engine.t`.
- **A4.2 History API landed 2026-12-24:** `src/history.rs` adds `History`
  entries (URL, title and serialized state) with same-origin
  `push_state`/`replace_state`, relative URL resolution, forward truncation,
  a bounded stack and `go`/`back`/`forward`; `__jawn_history_*` host functions
  and `JAWNOS_HISTORY_SHIM_JS` install `history` and dispatch `popstate`
  (`onpopstate` and window listeners). `Page` owns `history` with
  `install_history_host_functions` wired into the script runners. Tests:
  `history_push_replace_back_forward_and_bounds`,
  `history_host_functions_cross_the_runtime_seam`,
  `page_history_wiring_exposes_the_history` and `t/2105-jawn-web-engine.t`.
- **A5 Clipboard API landed 2026-12-24:** `src/clipboard.rs` adds a text
  `Clipboard` with separate host-granted read/write permissions and a byte
  cap; `__jawn_clipboard_read`/`__jawn_clipboard_write` and
  `JAWNOS_CLIPBOARD_SHIM_JS` expose Promise-returning
  `navigator.clipboard.readText`/`writeText`. `Page` owns `clipboard` with
  `install_clipboard_host_functions` wired into the script runners. Tests:
  `clipboard_requires_host_permission_and_round_trips_text`,
  `clipboard_host_functions_cross_the_runtime_seam`,
  `page_clipboard_wiring_exposes_the_clipboard` and
  `t/2105-jawn-web-engine.t`.
- **A4.1 URL and URLSearchParams landed 2026-12-24:** `src/url_api.rs` adds
  `Url` parsing/resolving against the page base with scheme/userinfo/host/
  port/path/search/hash/origin fields and setters, `UrlSearchParams` with
  append/set/delete/get/getAll/has/sort and form-urlencoded percent encoding,
  and `__jawn_url_*` host functions plus `JAWNOS_URL_SHIM_JS` for the `URL`
  and `URLSearchParams` globals. Tests:
  `url_parses_resolves_and_serializes_parts`,
  `url_search_params_mutate_and_round_trip`,
  `url_host_functions_cross_the_runtime_seam`,
  `page_url_wiring_exposes_the_shim` and `t/2105-jawn-web-engine.t`.
- **A7 WebAudio stereo and device sink landed 2026-12-24:** `AudioContext`
  adds a stereo `render_stereo`, `RenderedAudio`/`AudioSink`/
  `RecordingAudioSink` and `render_to_sink`/`present` over the `jawn-audio`
  device seam, with `__jawn_audio_channels`/`__jawn_audio_render_stereo`/
  `__jawn_audio_present` host functions and `jawnosWebAudio`
  `channels`/`renderStereo`/`present`. Tests:
  `audio_context_renders_stereo_and_device_sink`,
  `web_audio_stereo_and_sink_host_functions_cross_the_seam` and
  `t/2105-jawn-web-engine.t`.
- **A7 Canvas 2D curves, arc and state stack landed 2026-12-24:** `Canvas2D`
  adds `quadratic_curve_to`/`bezier_curve_to`, `arc`, `rect` and a
  `save`/`restore` style stack over the `__jawn_canvas_*` host functions and
  `jawnosCanvas` shim (`quadraticCurveTo`/`bezierCurveTo`/`arc`/`rect`/
  `save`/`restore`). Tests:
  `canvas2d_curves_arc_rect_and_save_restore`,
  `canvas_curves_arc_and_state_host_functions_cross_the_seam` and
  `t/2105-jawn-web-engine.t`.
- **A4.3 layout-visible API landed 2026-12-24:** `src/layout.rs` gains a
  `BoxRecorder` and `layout_element_boxes` recording the border box each
  element was actually placed at (block, flex/grid items, positioned/floated
  and inline-block fragments, relative offsets, scoped atomics);
  `src/layout_api.rs` maps the live DOM to element paths and resolves
  `getBoundingClientRect()`/`getClientRects()`, `clientWidth`/`clientHeight`,
  `window.innerWidth`/`innerHeight` and `getComputedStyle()` (display,
  position, colors, font size, margins/padding/border, sizing, flex, overflow
  and decoration) against the viewport-filtered house stylesheet.
  `Page` tracks the viewport (`set_viewport`/`viewport`, updated by
  `scene`/`frame`/`height`) and shares a stylesheet snapshot refreshed with
  the cascade. Tests: `tests/a4_layout_api.rs` and
  `t/2105-jawn-web-engine.t`.
- **jawn-oracle probe and shared UI judge landed 2026-12-24:**
  `engine/crates/jawn-web/examples/oracle_probe.rs` renders an HTML page (or
  reads a Manager protocol `UiState` line with `--state`) and prints the
  engine-neutral report the QA UI layer already uses (`title`, `url`,
  `hasMenu`, `buttons`, `unlabeled`, `inputs`, `unlabeledInputs`, `imgsNoAlt`,
  `smallTargets`, `overflow`, `nodes`), plus the element `boxes` from
  `layout_element_boxes`, the accessibility role/name summary from
  `build_accessibility_tree` and an optional PPM frame (`--ppm`).
  `qa/lib/Oracle.pm` (`Oracle::judge`) is the one pure judge over that shape;
  `qa/run.pl` l3 applies it to both the Chromium page report and the Qt
  WebEngine report, so a new engine joins the oracle by emitting the same
  report. Tests: `t/2154-jawn-oracle.t` and `t/64-qa-layers.t`.
- **jawn-oracle cross-engine parity landed 2026-12-24:**
  `qa/ui/oracle_parity.pl` renders the same fixture page in every available
  engine (`oracle_probe`, Chromium via `Ui->probe`, Qt WebEngine via
  `Ui->qtwebengine`) and requires one `Oracle::judge` verdict from all of them:
  the clean fixture has no findings and the dirty fixture yields overflow,
  unlabelled controls/inputs, missing alt text and small targets in all three
  engines on the box (3 available engines agree). Tests:
  `t/2156-jawn-oracle-parity.t`.
- **jawn-oracle charm facts landed 2026-12-25:** the Chromium and Qt probes
  emit optional `help` (per-control name/placeholder/title/description, help
  density, duplicate label/help strings) and `palette` (computed colours,
  saturation/hue, neutral ratio, contrast pairs, `focusVisible`) facts;
  `Oracle::judge` adds warn-level `copy_help_bloat` and `visual_flat_palette`
  findings with a remediation hint and evidence (selector, rectangle,
  screenshot/report reference, palette colours). Missing facts are no finding
  (jawn-web still joins parity); `qa/ui/oracle_parity.pl --fixture charm`
  checks the two rules on the fact-emitting engines. Tests:
  `t/2154-jawn-oracle.t` and `t/2156-jawn-oracle-parity.t`.
- Next slices: finishing the protocol screen platform (remaining app ports),
  the remaining A4 items (per-machine measurements), finishing `jawnjs`, CSS breadth,
  form control layout/focus/IME, native RTC/capture transport and the Android
  host/bridges. The jawn-oracle follow-up landed 2026-12-27: jawn-web emits the
  optional help/palette facts (charm parity now includes all three engines),
  `low_contrast` and `focus_not_visible` rules, per-engine/live-URL baselines,
  opt-in charm review notification and promoted report rules (see
  `docs/ferwerda-charm-roadmap.md` and `qa/ui/NOTES.md`).
- Keep the reference engines (Servo, WPE WebKit, WebKitGTK, Qt WebEngine,
  Android WebView) as measured oracles and fallbacks for matrix rows; their
  probes are comparisons, not a choice of foundation.

**Exit:** the current WebUI's compatibility matrix is green on table, laptop and
phone through `jawn-web`; idle CPU/PSS at or below today; no unhandled crash,
security or accessibility gap.

### Slice 5 — A engine integration

- `jawn-web`: profiles/cookies, bridge/login/apps, permissions, downloads,
  notifications, storage/service workers as required.
- Fill media/RTC gaps with the existing Rust `jawn-video`/`jawn-audio` engines
  and JS shims; a feature that cannot clear parity stays on a legacy content
  view behind the seam.
- Android parity: JNI bridges, IME/touch, lifecycle/background audio,
  notifications, permissions; reuse the app's existing Java bridge classes.
- Per-window views and damage/visibility come from slice 3, so A inherits the
  CPU behaviour B proved.

**Exit:** the current WebUI's compatibility matrix is green on table, laptop and
phone; idle CPU/PSS at or below today; no unhandled crash, security or
accessibility gap.

### Slice 6 — v1 cutover

- `jawn-web` is the default engine on table, laptop and phone; B handles the
  native chrome/simple screens; Qt WebEngine/WebKitGTK/Android WebView remain
  optional fallbacks behind the seam.
- Keep Sway/XFCE and the legacy engine selection available; document the
  rollback and the measured result per machine.

**Exit:** v1 ships with the compatibility matrix green and the fallback path
verified.

#### Remaining `jawn-web` build slices and 3-agent estimate (2026-12-23)

Durations are calendar time with three agents in parallel on disjoint
crates/modules, assuming the landed first slice and the B spine. Estimates are
engineering ranges, not commitments.

> **Re-baselined 2026-12-26 (A11.4, job 00000333).** The table below was
> written 2026-12-23 before any slice landed. Measured burn from the first
> `jawn-web` commit (2026-12-23 16:45 UTC, v0.1.6918) to 2026-12-26 00:16 UTC
> (**~55.5 h**): 239 commits touched `engine/crates`, 151,000+ lines added
> across `jawn-web`/`jawnjs`/`jawn-ui`/`jawn-web-android`/`jawn-web-measure`,
> and 154 board jobs completed (about 100 engine-ish). What landed in that
> window is roughly the first three months of the original plan: A2 and A5
> done (6 + 8 jobs), A1 at 40 protocol-screen `Ui*` modules (2 jobs in
> landing), A3 text/CSS through bitmap metrics then the real font stack (13
> jobs; job 00000334 landed), A4 through A4.10 console/REPL (49 jobs; the
> real Manager page exit is job 00000335), A7 breadth + harness (9 jobs; WebP
> job 00000336 open), and the A6/A8/A9 models (live isolation, device parity
> and the D-Bus AT-SPI bridge remain — jobs 00000311–00000326).
>
> **Re-baselined remaining work: ~35–45 agent-weeks** of the original 110–170
> (A6 live multiprocess/sandbox ~6, A8 on-device
> parity ~5.5, A9 live AT-SPI + Android ~4.5, A10 remaining ~32 pages and
> harness decisions ~8–12, A11 live measurements + rollback + cutover ~3.5,
> A1/A4 remainder ~3). The original speed assumption was wrong for breadth
> slice work (it ran ~10th of the budgeted time), but the remaining work is
> a different kind: hardware-bound (phone, box compositor, laptop Wayland
> session — jobs 00000251/00000272/00000304), OS-bound (namespaces/seccomp,
> session D-Bus), and long-tail (32 template apps, harness rows). **Re-baselined
> completion: 3–6 calendar weeks for v1 cutover if the hardware/OS-bound
> slices do not stall (mid-January 2027), 8–12 weeks if A6 OS sandbox or A8
> device parity stalls.** The original 10–13 months and the 3-month gate
> sentence below are superseded by this paragraph: the gate's own criteria
> (protocol screens on real apps, DOM/events, CSS/text, own JS runtime on a
> test page) are essentially met except a zero-failure live
> Manager boot; the <3% idle / <800 MB PSS live target is still **unmeasured**
> (only the laptop one-shot render path is: ~147 MB PSS, 0.54 s CPU).

| Slice | Work | Agents | Calendar |
| --- | --- | --- | --- |
| A1 Protocol screen platform | generic Manager `UiState` stream route + transport, widget/role set (input/IME, list/scroll, image, focus), per-window solo/coordinator switch, port 2–3 real apps | 1–2 | 4–5 weeks |
| A2 DOM + events | DOM tree/mutation/query, event dispatch, style/layout invalidation, forms basics | 1–2 | 5–6 weeks |
| A3 CSS/layout + Rust text stack | box model, borders/backgrounds, inline boxes, floats, flex/grid, replaced elements; shaping/fonts/line-break/bidi, IME (real font stack, IME and 13 CSS/layout slices landed) | 1 | 5–6 weeks |
| A4 JS runtime integration | per the A4 breakdown below: runtime seam/backend contract, script lifecycle, event loop + idle, DOM/window bindings, house policy (cookies/CSS/timers/capabilities), hardening; `jawnjs` stays a parallel long-term track | 1–2 | 4–6 weeks |
| A5 Networking + storage | fetch/XHR, WebSocket, cookies/cache/TLS/trust, origin/profile, localStorage/IndexedDB, service-worker guard, downloads | 1 | 5–6 weeks |
| A6 Process + security | multiprocess host/renderer split, sandbox, IPC, site isolation, crash recovery, permission broker, update cadence | 1–2 | 5–7 weeks |
| A7 Media + canvas | canvas 2D + image decode, `jawn-video`/`jawn-audio` JS shims, video/audio elements, non-DOS WebGL probe | 1 | 4–5 weeks |
| A8 Android host | NDK r30 cross-build, `ANativeWindow`/SurfaceView multiprocess, touch/IME/lifecycle/background audio, existing JNI bridges | 1–2 | 5–6 weeks |
| A9 Accessibility | accessibility tree roles/names/states, keyboard focus/nav, AT-SPI on Linux, Android accessibility | 1 | 4–5 weeks |
| A10 App migration + harness | compatibility harness pages per matrix row, port remaining Manager apps to protocol screens, fallback selection, docs | 1 (continuous) | 12–20 weeks |
| A11 Seam + cutover | `engine.py` entry/capabilities/degradation, slice-3 surfaces, measured per-machine results, rollback, v1 cutover | 1 | 3–4 weeks |

`jawnjs` — the own Rust JS runtime — is the engine's JavaScript runtime behind
the `JsRuntime` seam; the earlier embedded VM was removed 2026-12-25.

**Total:** roughly 110–170 agent-weeks; with three agents that is **about 10–13
months to a v1 cutover**. *Superseded 2026-12-26 by the re-baseline above
(remaining ~35–45 agent-weeks, 3–6 weeks with the measured pace, 8–12 if A6 or
A8 stalls).* The first **3-month gate** is credible as a checkpoint
— protocol screens running real apps, DOM/events and CSS/text rendering, and the
own JS runtime executing scripts on a test page — not matrix parity. Best
case is ~8–10 months; multiprocess/sandbox is the schedule risk. `jawnjs` runs
as a parallel long-term track and is not on this critical path.

Quarter sketch:

- **Months 1–3:** A1 protocol platform + first app ports; A2 DOM/events; A4
  runtime seam + `jawnjs`; A3 text/CSS starts once DOM core exists.
- **Months 4–6:** A3 CSS/text; A4 DOM/async/host-callback bindings; A5
  networking/storage; A9 accessibility with the DOM; A10 harness.
- **Months 7–9:** A6 multiprocess/sandbox; A7 media/canvas; A8 Android host;
  remaining app ports.
- **Months 10–12:** A8 Android parity; matrix completion; migration.
- **Months 13–16:** security hardening, remaining apps, A11 seam/cutover and
  measured targets.

#### A4 breakdown — JS runtime integration (2026-12-23)

A4 is not a standards-purity project. `jawn-web` runs the script JawnOS's own
pages and the compatibility matrix actually need, exposes the surface we
choose, and gates it per origin and per capability. The runtime marches to the
house's drum: sites do not get their CSS as designed, most cookies and storage
are refused or filtered by house policy, timers and animation are throttled to
the visible/idle contract, and untrusted script never sees the trusted
`jawnos.*` route bridge or the Python bridge. Web-standard behavior is a
compatibility convenience where the matrix needs it, not the default or the
goal. `jawnjs` is built from the start to this contract rather than to a
browser spec.

Landed baseline: `JsRuntime` seam (`src/runtime.rs`), `jawnjs` runtime
(`src/jawnjs_backend.rs`), DOM bindings
(`src/dom_bindings.rs`), storage/cookies/fetch/XHR/WebSocket host shims and the
trusted-first-party typed route bridge. The slices below are the gap from that
baseline to A4's exit.

##### A4.0 — Runtime seam and backend contract

Goal: one neutral contract that `jawnjs` implements,
with no API change when a backend is added.

- Landed: object-safe `JsRuntime` (`eval`, `define_host_function`,
  `call_global`, `drain_jobs`), `JsValue`/`JsError`/`HostFunction`,
  dependency-free `NullRuntime`, the `jawnjs` backend and promise
  job draining.
- Landed 2026-12-23: `RuntimeCapabilities` with the trait-default and
  `jawnjs` `capabilities()` report, plus `CONFORMANCE_SCRIPTS` and
  `run_conformance_scripts` for every backend; the `jawnjs` backend test
  `conformance_corpus_runs_through_the_seam` covers it.
- Extend the seam additively for what the bindings need (arrays/objects as
  values, `define_global`/`get_property`/`set_property`, calls with a receiver,
  exceptions with name/stack), keeping the default build dependency-free.
- Add a runtime capability report (`name`/`version`/features) for diagnostics
  and the `engine.py` seam.
- Backend selection policy: `jawnjs` when the feature is built, `v8`
  reserved, and `NullRuntime`
  reporting a clean unavailable error on offline builds.
- One conformance script corpus run against every backend (`RecordingRuntime`
  for host-call plumbing and `jawnjs`); backend parity
  is compared, not assumed.
- Tests: runtime seam, backend parity and `t/2105-jawn-web-engine.t`.

##### A4.1 — Script discovery, loading and lifecycle

- Inline and external `<script>` handling in document order (inline landed;
  external fetch pending), `defer`/`async` scheduling, `type` handling (classic,
  module, non-executable data blocks) and `noscript`.
- Landed 2026-12-23: `src/scripts.rs` (`ScriptSpec`/`ScriptKind`,
  `classify_script_type`, `collect_script_specs`, `collect_inline_scripts`)
  handles inline/external/module/defer/async specs; external scripts fetch
  through `Network` under `ScriptPolicy` (origin allowlist/same-origin cap,
  byte/count limits, no `file:`/other schemes), modules defer and are policy-gated,
  evaluation errors are captured per script in `ScriptReport`, and guarded
  `DOMContentLoaded`/`load` dispatch runs via `LIFECYCLE_JS`. Inline handlers
  and a real ES module loader (`import`/`export`) landed 2026-12-23; the
  script watchdog landed 2026-12-24 below.
- Landed 2026-12-24: `src/watchdog.rs` (`ScriptWatchdog`, `WatchdogBudget`,
  `WatchdogLimits`, `WatchdogStop`) enforces per-script instruction/time and
  per-turn wall-clock budgets: `ScriptPolicy` carries `max_script_steps`,
  `max_script_time_ms` and `max_turn_time_ms`; `JsRuntime::set_watchdog` hands
  the backend its per-script budget; `scripts.rs` reports a killed script
  under the `watchdog` phase, always clears the budget and returns control,
  and skips the document's remaining scripts once the turn budget is spent;
  the `jawnjs` adapter
  forwards the step cap and wall-clock budget to the interpreter's instruction budget. Tests: the
  crate's `watchdog`/`scripts` unit tests, `tests/a4_watchdog.rs` and
  `t/2105-jawn-web-engine.t`.
- External scripts through `Network` with house policy: allowed origins/types,
  response caps, no credentials to foreign origins, optional SRI (landed
  2026-12-24 below), refusal of blocked/mixed content, and no library download
  into the engine tree.
- Event hooks: `DOMContentLoaded` and `load` fire after parse/deferred scripts;
  document/script ordering stays deterministic.
- ES modules: module resolution over the same fetch policy, static
  `import`/`export`, dynamic `import()`, and a house policy that can deny remote
  module graphs; import maps only if the matrix needs them.
- Inline handler attributes (`onclick` and friends) gated by the same script
  policy as external script; default deny for untrusted content.
- Error containment: a parse or runtime error is captured per script with
  source/line, reported to the house console, and never aborts the page render
  or the host. No uncaught exception leaves the engine.
- Script watchdog: instruction/time and stack budgets per script and per turn,
  interrupt and report a killed script, and always return control to the host
  event loop so input and frames stay live.
- Tests: script ordering/defer/module cases, fetch-policy denials, error
  containment and watchdog under a deliberately endless script.

##### A4.2 — Event loop, timers and idle contract

- One host-loop turn owned by `Page::pump_async`: due timers, async XHR chunks,
  WebSocket events and promise/microtask jobs in a defined order; the loop
  sleeps on a deadline with zero frames when nothing is due.
- Landed 2026-12-23: `src/timers.rs` (`TimerQueue`, `TIMER_SHIM_JS`,
  `__jawn_timer_*`/`__jawn_raf_*` host functions) clamps delays to 4 ms–1 day,
  caps live timers/rAFs, reschedules intervals, orders due callbacks and
  suspends everything while hidden; `Page::install_timer_host_functions`,
  `pump_async_at`, `next_wakeup_ms`, `set_visible` and `has_animation_frames`
  expose the idle contract. Unhandled-rejection console reporting and a
  heap-level frame pacer landed 2026-12-24 below.
- `setTimeout`/`setInterval`/`clear*` on a monotonic clock behind host
  functions and a thin shim; no busy ticking, coalesced deadlines, a minimum
  resolution, and a cap on nested/short timers.
- Visibility and idle policy: timers, rAF and jobs are suspended or throttled
  while the view is hidden/occluded (from the real compositor scene stack, not
  a DOM blur); an idle page produces no wakeups and no frames.
- `requestAnimationFrame` tied to the frame/damage loop and visibility, never a
  free-running ticker; `cancelAnimationFrame`.
- Microtasks: `Promise`/`queueMicrotask` drain after each script/event turn;
  unhandled rejections reported to the console once per rejection.
- House clock surface: a deterministic/fake clock for tests and a clamped wall
  clock for pages that probe `Date`/performance now; no page-controlled busy
  loop can defeat the idle target.
- Tests: timer ordering/clamp/suspend, promise/microtask ordering, fake-clock
  determinism, and an idle measurement with zero frames and no timed wakeups.

##### A4.3 — DOM, form, event and window bindings

- Landed: live `document`/node/element wrappers, query/mutation/attributes,
  `innerHTML`/`textContent`, `window.location`, `Event`/`CustomEvent`,
  capture/target/bubble listeners and the `MutationObserver` host registry.
- Landed 2026-12-23: `src/dom_bindings.rs` adds `options`/`selectedIndex`/
  `selectedValues`/`multiple`/`files`/`validity`/`checkValidity`, caret and
  selection (`selectionStart`/`selectionEnd`/`setSelectionRange`/`select`),
  `insertText`/`deleteBackward`/`deleteForward`, composition start/update/
  commit/cancel, `__jawn_dom_dispatch_native` (JS events reach Rust listeners)
  and `__jawn_dom_dispatch_js`/`Page::dispatch_event_to_js` (engine events reach
  JS listeners), plus curated `navigator` and `console`.
  `getBoundingClientRect`/`clientWidth`/`clientHeight`/`getComputedStyle`
  landed 2026-12-24 below; the engine-to-JS focus/keyboard event bridge landed
  below too.
- Finish the bindings: control state (`value`/`checked`/`selected`/`files`/
  validity/selection/caret/IME preedit) and `input`/`change`/`beforeinput`/
  composition events reach JS; focus/blur and `activeElement` mirror the
  engine's focus.
- Bidirectional event bridge: compositor/Android pointer, key, touch and IME
  events become DOM dispatch, JS listeners run, and JS-created/cancelled events
  feed default actions (forms, links, navigation) back into the engine.
- Layout-visible API: `getBoundingClientRect`, `clientWidth`/`clientHeight`
  and `getComputedStyle` report the box and style `jawn-web` actually laid out
  — the house CSS subset/overrides, not a browser's expected answer.
- Minimal curated `window`/`navigator`/`screen`/`console`: house device and
  capability facts, no standard-everything surface; `console` goes to the
  house log with rate limits.
- The `jawnos.*` namespace stays the explicit house surface (capabilities,
  trusted route bridge for first-party only), separate from web globals.
- Async binding correctness: `fetch`/XHR/WebSocket reset points, minimal
  `Response`/`Headers` objects, storage/cookies through policy, and no host
  function leaking a raw pointer past its script turn.
- Tests: form/IME/focus bindings, event round-trip, computed-style/box values
  and DOM mutation observers from real `jawnjs` script.

##### A4.4 — House policy: march to our own drum

This slice makes A4 JawnOS's runtime rather than a browser-spec tax. Policies
are engine-side, per-origin and per-profile, and are visible to JS only as the
answer (not as a standards-shaped promise).

- Landed 2026-12-23: `src/policy.rs` (`PagePolicy`, `ScriptPolicy`,
  `PageTrust`, first-party/untrusted presets), `CookiePolicy` in `storage.rs`
  (script-cookie refusal, domain allow/block, jar/value caps, script exposure
  switch), `StoragePolicy` (area/origin allowlists, quotas, ephemeral/strict),
  `CookieJar::with_policy`/`set_policy`, `Storage::with_policy`,
  `Page::apply_policy`, `HOUSE_STYLESHEET`/`StyleSheet::user_rules` applied
  after inline style, and `Page::install_route_bridge_with_policy` refusing the
  bridge for untrusted content. Landed 2026-12-24: per-policy network body
  caps, the privacy-filter console log and broader CSS caps below.
- Landed 2026-12-24: `src/console_log.rs` (`ConsoleLog`, `ConsoleEntry`,
  `ConsoleLevel`, `PrivacyFilter`, `privacy_filter_text`) logs page
  `console.*` calls and captured script failures through a privacy filter
  (default scrubs password/token/secret pairs, bearer tokens and long
  tokens; the host can install its own), deduplicates with counts and
  enforces entry/line/rate caps; `Network::max_response_bytes` and
  `PagePolicy::max_response_bytes` cap response bodies per policy
  (first-party 16 MiB, untrusted 2 MiB); `StylePolicy` and
  `StyleSheet::parse_limited` cap stylesheet bytes, rules and declarations,
  and `HOUSE_STYLESHEET` hides 1px tracking images and sets a 12px body floor.
  `Page` owns `console` (`take_console`, `set_console_privacy_filter`;
  `apply_policy` applies the limits) and logs captured `ScriptReport`
  failures. Tests: the crate's `console_log`/`policy`/`css` tests,
  `tests/a4_policy_caps.rs` and `t/2105-jawn-web-engine.t`.

- Cookie policy: page script sees only house-accepted cookies; third-party,
  tracker and over-quota cookies are refused; `document.cookie` reads/writes go
  through the same policy, `HttpOnly` stays hidden and non-HTTP writes cannot
  overwrite it; `Set-Cookie` is never readable from response headers. The
  existing jar hardening (`CookieJar`, reject single-label `Domain`) is the
  base.
- Storage policy: per-origin localStorage/sessionStorage quotas, eviction and
  ephemeral/allowlist profiles; IndexedDB is omitted for v1 unless the matrix
  names a row, and then only a small policy-bound store rather than a browser
  database.
- Script policy: first-party Manager pages may install the trusted route
  bridge and `jawnos.*`; arbitrary web content gets DOM/network/storage only and
  default-deny for bridge, media, capture, permissions and routes. Capability
  checks happen at the host-function boundary, not in shim JS.
- CSS/display policy: a house user stylesheet and UA defaults may override or
  cap site CSS (tracking pixels, fixed overlays, scroll-jacking, font-size
  floors), and `getComputedStyle` reports our result; the goal is a readable,
  house-consistent page, not pixel parity.
- Resource policy: caps on script bytes, response bodies, DOM nodes, storage,
  timers, jobs and per-page CPU time (the DOM node cap landed 2026-12-24
  below); over-budget scripts are stopped and reported, never allowed to burn
  the roadmap idle budget.
- Privacy: no fingerprintable surface beyond what a house capability explicitly
  grants; page errors/console go through the privacy filter before the log.
- Tests: one test per refusal (third-party cookie, over-quota storage, blocked
  route, clamped timer, refused bridge from untrusted script, network cap).

##### A4.5 — Hardening and parity measurements

- Host-function boundary: validate every `__jawn_*` argument (types, sizes,
  control characters, null bytes), cap recursion/reentrancy, and keep the shims
  thin so policy lives in Rust.
- Landed 2026-12-23: `dom_bindings.rs` rejects host strings over 8 MiB and NUL
  bytes, the route bridge refuses untrusted policy, and the shared conformance
  corpus gives backends one comparison set; global freezing, re-entrancy
  coverage, crash containment and per-machine measurements remain.
- Global/house-object integrity: install house globals non-configurable/frozen
  where possible; prevent page script from rewriting host shims, prototypes or
  hooks to regain refused authority.
- Value/lifetime safety: values copied across the seam, handle lifetime bounded
  to the turn, no dangling host pointers after script/event dispatch (the
  existing DOM-borrow guard stays the model), and re-entrancy tested (script
  mutates DOM during dispatch, host call inside eval, job drain inside a job).
- Crash containment: a VM panic/OOM/abort cannot take down the host or
  compositor; a crashed script view reports and can reload (designed with the
  A6 process split).
- Measurements on box/laptop/phone: `jawnjs` startup, idle and active CPU,
  RSS/PSS and frames; record the per-machine result.
- Shared taste judge (`jawn-oracle`): every engine probe (Chromium, Qt
  WebEngine, jawn-web) emits one report shape and `qa/lib/Oracle.pm` judges
  console errors, bad assets, failed requests, overflow, unlabelled
  controls/inputs, missing alt text and small targets, plus optional charm
  facts (help bloat, flat palette, low contrast, focus-visible) with remediation
  and evidence; the jawn-web probe
  (`examples/oracle_probe.rs`) also exposes boxes, the accessibility tree and
  the optional help/palette facts. Per-engine baselines (`qa/ui/baselines/`),
  `--url` live pages and the protocol-screen sweep landed 2026-12-27.
- Fuzz/soak corpus: malformed HTML+script, hostile host calls, fuzzed shims and
  a long-running page that must stay idle at rest.

##### A4.6 — `jawnjs` own runtime (parallel, not on v1 critical path)

Built behind the same `JsRuntime` seam in `engine/crates/jawnjs`; it swaps in
only after conformance, security, footprint and idle measurements. Slices are
ordered so the seam stays usable from day one (a proposed jQuery surface is
A4.8 below):

- Parser and AST for the house-required JavaScript subset (ES2017+ core needed
  by the matrix corpus), with clear errors and a resource-bounded parse.
- Bytecode/interpreter baseline (no JIT until profiling names a hot loop), then
  an optional optimizing tier if measurements justify it.
- Object model, prototypes, classes, closures and property semantics; built-ins
  for Object/Array/String/Number/Math/JSON/RegExp core, Map/Set, Promise/async
  and modules, adding typed arrays only where the matrix requires them.
- Garbage collection and heap budgets designed in from the start; the runtime
  reports and enforces memory/CPU budgets as a first-class house feature.
- Host ABI matching `JsRuntime` (host functions, globals, exceptions, job
  draining) with no C shim; clean degradation while incomplete.
- Shared conformance corpus (the same one A4.0 runs), security review, and
  startup/idle/RSS/PSS measurements before the backend flag may select it.
- Each slice keeps its own checklist and exit criteria; the track never blocks
  a `jawn-web` slice or the v1 cutover.

##### A4.7 — Integration, harness and A4 exit

- Wire backend selection and capability reporting through the `jawn-web` host
  binaries and the `engine.py` seam; `jawnjs`/`v8`/`none`
  degrade per `webengine-interface.md` §4.
- Compatibility harness JS rows (DOM/forms/events, fetch/XHR/WebSocket,
  storage/cookies, promises/timers/modules, error containment) marked
  PASS/FAIL/SHIM-NEEDED per backend and machine.
- Real-page check: a first-party Manager page with trusted bindings and an
  untrusted test page with default-deny policy; measure startup, idle/active
  CPU/PSS and frames with `scripts/webui_audit.pl`.
- Tests and docs: extend `t/2105-jawn-web-engine.t` (and the JS-runtime test
  file), and keep `docs/engine-a-compatibility.md` and this slice current.

**A4 exit:** every JS matrix row passes or has a recorded shim/policy decision;
untrusted script cannot reach routes, bridge, media or permissions; an idle
page costs no frames and no wakeups; the house policy decisions above are
enforced at the host boundary; `jawnjs` can run the shared corpus behind the
same seam (it need not be the default yet).

**A4.7 exit batches landed 2026-12-26 (jobs 00000356, 00000375, 00000365, 00000294; umbrella 00000335):** the real Manager page exit work landed as five host-loop slices — async host wakeups, the shell route bridge, a live WebSocket in the jawn-web host loop, the real Manager page boot check, and exit measurements/docs (`src/lib.rs`, `src/xhr.rs`, `src/websocket.rs`, `src/bin/jawn_web.rs`, `tests/a47_real_page.rs`, `desktop/jawnos_desktop/jawn_web_shell.py`, `scripts/jawn_web_harness.pl`); laptop and phone live-host device runs and measurements followed (jobs 00000363/00000364/00000375), and the post-`00000271` pump-callback TypeError remainder closed in job 00000294 (v0.1.7477: a pump callback throw is contained per turn and labelled with its source). Per-machine A4.5/A4.7/A4.8.5/A4.9.5e measurements are recorded in §5. The `cargo test -p jawn-web` step behind `t/2105-jawn-web-engine.t:778` (the exit-101 red in promotion job 00000370) was re-run green on the live compositor host (box) on 2026-12-26 (`CARGO_EXIT=0`, cargo 1.100.0, trunk `3844a8f10`); the live-host/device evidence is the landed box/laptop/phone runs in jobs 00000363/00000364/00000375 with the §5 measurements, and the jawn-web shell/host scoped suite was reported green in the same host handoff. The separate non-engine `t/23-device-methods.t` and `t/255-house-confirm.t` red rows from 00000370 remain disjoint follow-ups. The A4.7 exit slices, device runs, docs, pump fix and the jawn-web cargo gate are green; umbrella 00000335 closes on landing of this closeout note.

**A4 umbrella closed 2026-12-31 (job 00000050; audit claim 00000009):** every A4 child slice is `done` (no active children). Re-verified on trunk 70282a2ac: `perl scripts/jawn_web_harness.pl --json` reports 22/22 rows `PASS` (`none` rows `SHIM-NEEDED` by recorded shim/policy decision), and `perl scripts/run_tests.pl t/2117-jawn-web-a4-tail.t t/2127-jawn-web-a4-exit.t` passes (109 assertions, 20.9 s). The A4 exit criteria are met: every JS matrix row passes or carries a recorded shim/policy decision; untrusted script cannot reach routes, bridge, media or permissions (`house_policy` + real-page refusal); an idle page costs no frames and no wakeups (`event_loop`); house policy is enforced at the host boundary (`hardening`); and `jawnjs` runs the shared corpus behind the same seam (`jawnjs_runtime`). The A4.5/A4.7/A4.8.5/A4.9.5e per-machine measurements and device runs are recorded in section 5; follow-ups outside A4 stay under 00000028.

##### A4.8 — jQuery as a first-class `jawnjs` surface (Option B native core, 2026-12-24)

**Question:** can jQuery be part of the JavaScript language in `jawnjs` instead
of an external script? **Answer:** yes as a built-in library/module, not as new
syntax. jQuery is an ordinary JS library (the tree already vendors 3.6.1 at
`public/js/jquery.js`, MIT, `docs/THIRD-PARTY.md` 2.9); `$`/`jQuery` stay
identifiers and the grammar stays the house JavaScript subset — a grammar-level
selector syntax is neither needed nor recommended. "First-class" means
`jawnjs` provides `$`/`jQuery` (global and `jawnjs:jquery` module) with no page
fetch, backed by the engine's DOM/event/Ajax/timer host bindings under house
policy. The locked `dom_jquery` decision still holds: the Manager's own screens
use the house UI protocol; this is for arbitrary page scripts and legacy web
content.

**Decision (2026-12-24):** Option B, a native jQuery-compatible core built in
Rust behind `JsRuntime` host functions; upstream jQuery 3.6.1
(`public/js/jquery.js`, MIT, `docs/THIRD-PARTY.md` 2.9) stays the compatibility
oracle rather than embedded source. No library download at build or run time.
Status: A4.8 exit met 2026-12-25 — A4.8.1, the first native core surface,
Ajax/Deferred, the effects/wrapping/queue/load rows, origin-policy gating, the
A4.8.5 jQuery measurements and the phone measurement runner (`00000078`)
landed 2026-12-24; A4.8.2 external jQuery 3.6.1 runs under `jawnjs` with 0
script failures (job slice `00000076`, 2026-12-25).
not an A4 exit gate. Compatibility target: `docs/engine-a-compatibility.md`
`dom_jquery` row (14,997 matches / 317 files).

- **Rejected — pinned built-in source (Option A):** embedding the vendored
  jQuery 3.6.1 as an offline resource would reach parity fastest, but costs
  parse/eval startup and puts a third-party library back in the engine tree.
- **Chosen — native jQuery-compatible core (Option B):** the measured subset
  (`$`, selector matching, traversal/manipulation, CSS, events, data, Deferred,
  Ajax, effects) in Rust behind `JsRuntime` host functions. Smallest footprint
  and policy/idle-native; plugin/API compatibility stays a named matrix.
- Upstream jQuery remains the conformance probe/oracle in tests only.

Prerequisites (gaps measured against today's tree):

- `jawnjs` ES5 breadth: jQuery 3.6.1 needs ES5 (no classes/async/await/arrows),
  but the runtime still lacks `arguments`, full Array/String/Object/Function
  prototype breadth, `Date`, `Error` subclasses, `parseInt`/`parseFloat`/URI
  functions, `bind`, `RegExp` exec/test parity, `delete` and property
  descriptor semantics; run unminified jQuery as the probe and make each gap a
  named test.
- `jawn-web` DOM/CSSOM/events: `querySelectorAll`/`matches`/`:scope`,
  fragments/clone/`parseHTML` (`createHTMLDocument`), expando properties on
  node wrappers (`jQuery.expando`/data cache), `style`/computed style/offset/
  scroll, `addEventListener` options/removal and event object fields,
  `DOMContentLoaded`/`ready`, `XMLHttpRequest`/FormData/script transport and
  `setTimeout`/rAF.
- Policy: expose `$`/`jQuery` to page scripts by origin policy (first-party vs
  untrusted); network stays through `Network` caps/CORS/trust policy; effects
  and timers obey the idle/frame pacer; untrusted script still cannot reach
  the `jawnos.*` route bridge; no `eval`/`Function` authority bypass; pages
  must not fetch jQuery at startup.

Slices:

1. **Target matrix (A4.8.1):** inventory `$` call shapes in `public/js` (3.6.1
   baseline) and record supported API rows in `docs/engine-a-compatibility.md`.
2. **jawnjs probe (A4.8.2):** parse and run unminified jQuery under `jawnjs`;
   close ES5 language/built-in gaps until the chosen subset runs, each gap
   pinned by a crate test.
3. **Host parity (A4.8.3):** make the selector/DOM/event/CSS/data/Ajax/effects
   rows pass through `jawn-web` bindings, including expandos and `parseHTML`.
4. **First-class surface (A4.8.4):** install `$`/`jQuery` (global and module)
   offline with a version/capability report and origin policy; keep
   `jawnos.*` separate; update `docs/THIRD-PARTY.md` if source is embedded.
5. **Verification and measurements (A4.8.5):** tests (`cargo test -p jawnjs`,
   `t/...`), real-page check, and startup/idle/RSS/PSS on box, laptop and phone
   versus external jQuery; update this note and `docs/engine-a-compatibility.md`.

**A4.8 exit:** the chosen jQuery pin loads and runs the agreed matrix on
`jawnjs` with no network fetch; `$`/`jQuery` is available in page scripts under
policy with the route bridge unchanged; a page with jQuery loaded produces no
idle timers/frames; startup and footprint are measured per machine.

**Landed 2026-12-24 — A4.8.1 target matrix, first native core surface, Ajax/Deferred and effects:**

- `scripts/jquery_api_inventory.pl` (`--json`, `--top N`) scans `public/js` and
  `templates` (vendored libraries skipped): 713 files, 14,485 selector calls in
  308 files. Top method rows: `.attr` 6,939/261, `.text` 3,588/237, `.on`
  3,281/261, `.find` 3,192/216, `.val` 2,585/212, `.append` 2,518/180,
  `.each` 1,684/211, `.closest` 1,262/202, `.css` 1,221/168; static `$.ajax`
  1,117/199, `$.each` 939/125, `$.post` 281/69. The script reads
  `JQUERY_SUPPORTED_API` from `engine/crates/jawn-web-host/src/jquery.rs` for the
  `implemented`/`needed` status; the recorded rows are in
  `docs/engine-a-compatibility.md` §2/§3 (A4.8 matrix).
- `engine/crates/jawn-web-host/src/jquery.rs` (nested in `dom_bindings`, no upstream
  source) adds `__jawn_jquery_select`, `filter`, `matches_any`, `closest`,
  `children`, `parents` and `contains` host functions over the live `Dom`,
  plus `JQUERY_SHIM_JS`: `$`/`jQuery` selection, traversal, attr/prop/class/
  text/value/html, append/prepend/after/before/remove/empty/clone/replaceWith,
  css/width/height/offset/scrollTop, on/off/one/delegate/trigger and shorthand
  events, data cache, ready, `$.each/map/grep/extend/trim/isArray/contains`
  (version `jawnos-native-1`). `dom_bindings` installs it after `DOM_SHIM_JS`.
- Tests: `engine/crates/jawn-web/tests/a48_native_jquery.rs` (installer
  registration and a real `jawnjs` page run through `Page::run_page`),
  harness row `jquery_native` in `scripts/jawn_web_harness.pl`, and
  `t/2146-jawn-web-a48-jquery.t`.
- A4.8.3 Ajax/Deferred landed 2026-12-24: `$.Deferred` with
  `resolve`/`reject`/`notify`/`resolveWith`/`rejectWith`/`notifyWith`,
  `then`/`pipe`/`catch`/`done`/`fail`/`always`/`progress`/`state`/`promise` and
  `$.when`; `$.ajax` over `XMLHttpRequest` with method/type, query/body data
  serialization (`$.param`, processData, contentType), headers, `dataType`
  (`json`/`text`/`html`/`script` plus Content-Type inference), `beforeSend`,
  `dataFilter`, `success`/`error`/`complete`, `statusCode`, `timeout`,
  `withCredentials`, `context`, prefilters and `$.ajaxSetup`; helpers
  `$.get`, `$.post`, `$.getJSON`, `$.getScript`; jqXHR carries
  `abort`/`setRequestHeader`/`getResponseHeader`/`getAllResponseHeaders` and
  `status`/`statusText`/`readyState`/`responseText`/`responseJSON`. Tests:
  `jawnjs_runs_native_jquery_deferred_and_ajax` in
  `engine/crates/jawn-web/tests/a48_native_jquery.rs` (fake XHR answers the
  request synchronously, so no network is touched). Matrix: 93 used rows
  implemented, 10 needed.
- A4.8.3b effects/wrapping/queue/load landed 2026-12-24: `animate`
  (property interpolation, duration/easing/complete, timer-backed with
  `stop(clear, jump)` and `finish`), `fadeIn`/`fadeOut`/`fadeToggle`/`fadeTo`,
  `slideDown`/`slideUp`/`slideToggle`, `delay`, `queue`/`dequeue`, `wrap`/
  `unwrap`, and Ajax `.load(url, data, callback)` (plus `.load(fn)` event
  shorthand). Tests: `jawnjs_runs_native_jquery_effects_wrapping_queue_and_load`
  in `engine/crates/jawn-web/tests/a48_native_jquery.rs`. Matrix: all 103 used
  rows implemented, 0 needed.
- A4.8.4 origin policy and capability report landed 2026-12-24:
  `JQueryPolicy` in `src/policy.rs` (`enabled`, `allowed_origins`, `enabled`
  defaults on for first-party and untrusted pages; `allow_origin`, `"*"`,
  `disabled()`, `with_caps`), attached to `PagePolicy.jquery`; the DOM binder
  installs `$`/`jQuery` only when `policy.jquery.allows_origin(url)` holds.
  `JQUERY_VERSION` (`jawnos-native-1`), `jquery_capability_report(enabled)` /
  `Page::jquery_capability_report(url)` and `Page::jquery_enabled(url)` expose
  the capability row. `max_animations` and `max_queue` limits are passed to
  the shim via `__jawn_jquery_limits` (excess animations apply immediately,
  excess queue entries are dropped), so page effects stay within the timer/
  idle budget. Tests: `jquery_policy_gates_install_by_origin_and_reports_capability`
  and `jawnjs_honors_jquery_policy_caps` in `a48_native_jquery.rs`. Remaining:
  A4.8.5 startup/idle/RSS measurements on box, laptop and phone.
- A4.8.5 next five slices landed 2026-12-24: jQuery selector extensions
  (`:visible`/`:hidden`, `:first`/`:last`/`:eq`/`:even`/`:odd`/`:gt`/`:lt`,
  `:contains`, `:header`, `:input`/`:button`/`:checkbox`/`:radio`/`:text` and
  the other form pseudo-classes, `:selected`/`:parent`/`:animated`/`:focus`,
  `:not(<extension>)`, `:scope` and comma selector lists); event parity
  (namespaces, `event.data`/`delegateTarget`/`namespace`, `on(map)`, `one`,
  `trigger` extra arguments and namespace filtering, `triggerHandler`,
  `bind`/`unbind` data, handler and data cleanup on `remove`/`empty`);
  utility/plugin breadth (`$.extend(true, ...)`, `$.fn.extend`, `$.isNumeric`,
  `$.type`, `$.makeArray`, `$.inArray`, `$.merge`, `$.unique`, `$.camelCase`,
  `$.nodeName`, `$.escapeSelector`, `$.parseJSON`, `$.hasData`, `$.Event`,
  `$.now`, nested/`traditional` `$.param`); traversal/manipulation
  (`nextAll`/`prevAll` fixes, `nextUntil`/`prevUntil`/`parentsUntil`,
  `contents`, `detach`, `wrapAll`, `wrapInner`, `replaceAll`, `clone(true)`
  data/events, `remove(selector)`, `map` flattening, negative `slice`, `has`,
  select/checkbox `val`, boolean `attr`, content callbacks); and
  data/dimensions/CSS (`$.expando` cache, `.data()` merging `data-*` through
  `__jawn_jquery_data_attrs`, `hasData`/`removeData`, unitless CSS numbers,
  padding/border-aware `width`/`height`/`innerWidth`/`outerWidth`, `offset`
  setter, document/window `scrollTop`). Tests:
  `jawnjs_runs_jquery_selector_extensions`,
  `jawnjs_runs_jquery_event_parity`, `jawnjs_runs_jquery_utilities_and_plugins`,
  `jawnjs_runs_jquery_traversal_and_manipulation` and
  `jawnjs_runs_jquery_data_and_dimensions` in `a48_native_jquery.rs`.
  A4.8.5 measurements landed 2026-12-24 (see §5); the durable phone runner
  (`00000078`) landed 2026-12-24; remaining A4.8.2 external jQuery 3.6.1
  runtime (job slice 00000076) landed 2026-12-25 (below).

**Landed 2026-12-25 — A4.8.2 external jQuery 3.6.1 runs under `jawnjs`:**

- `engine/crates/jawnjs/src/regex.rs`: RegExp lookahead assertions
  `(?=...)`/`(?!...)`, `\xHH`/`\uHHHH`/`\f`/`\v`/`\b` escapes (outside and
  inside character classes) and escaped character-class range endpoints, so
  jQuery 3.6.1's Sizzle selector regexes compile.
- `engine/crates/jawnjs/src/runtime.rs`: assignment evaluates the target
  reference before the right-hand side and reads the target before the RHS for
  compound operators (chained property assignments); named function
  expressions bind their own name in their closure; `String.prototype.concat`;
  `Array.prototype.push` accepts array-like objects.
- `engine/crates/jawn-web-host/src/dom_bindings.rs`: `document.implementation`
  with `createHTMLDocument(title)` so the jQuery `support.createHTMLDocument`
  feature probe returns a document with `head`/`body` and factory methods.
- `engine/crates/jawn-web/examples/measure_jquery.rs` records the page result
  in `measured`; `measure_jquery --mode external` now runs the vendored jQuery
  3.6.1 and the page matrix (`3,one,true,1`) with `scripts_run: 2`,
  `script_failures: 0` and `jquery_enabled: false`; native stays policy-gated.
  Tests: `lookahead_assertions_and_escaped_classes`,
  `assignment_evaluates_target_before_right_hand_side`,
  `named_function_expression_binds_its_own_name`,
  `string_concat_joins_arguments`, `array_push_is_generic_over_array_like_objects`,
  `jawnjs_runs_vendored_jquery_361_as_an_external_script` in
  `engine/crates/jawn-web/tests/a48_native_jquery.rs` and
  `t/2167-jawn-web-a48-external-jquery.t`; see §5 for the dev measurement.

**A4.8 follow-up slices landed 2026-12-25 (jobs 00000252–00000256):**

- Native plugin surface: `jQuery.support` (ajax, checkClone, checkOn,
  clearCloneStyle, cors, createHTMLDocument, noCloneChecked, optSelected,
  radioValue, tbody), `jQuery.cssHooks`, `jQuery.cssNumber`, `jQuery.propHooks`,
  `jQuery.fx` (off/speeds/step) and `jQuery.expr` in
  `engine/crates/jawn-web-host/src/jquery.rs`; `.css()` consults `cssHooks` and
  `cssNumber`, `.prop()` consults `propHooks`, and `fx.off`/`fx.speeds` drive
  animation timing. Test: `jawnjs_runs_native_jquery_plugin_hooks_and_support`.
- Collection parity: `pushStack(elems)` and `prevObject`, collection
  `.promise(type, target)` backed by queue/animation idle waiters (no polling
  timers), and `Deferred.promise(target)` attaching promise methods to a
  target object. Test: `jawnjs_runs_native_jquery_push_stack_and_promise`.
- Ready surface: `jQuery.holdReady(hold)` gating ready callbacks and
  `jQuery.readyException(error)` so a throwing ready handler does not block
  later ones. Test: `jawnjs_runs_native_jquery_hold_ready_and_ready_exception`.
- A4.8 exit checks pinned as tests: native and external jQuery pages schedule no
  idle timers/frames, a jQuery page keeps `jawnos_route`/`jawnos.route`
  unchanged and a page with no fetch/XHR makes no network request. Tests:
  `jquery_pages_have_no_idle_timers_or_frames` and
  `jquery_keeps_the_route_bridge_and_leaves_the_network_offline`.
- A4.8.5 per-machine external measurements recorded below
  (`t/2168-jawn-web-a48-next-five.t`).

##### A4.9 — Multithreaded JavaScript for first-party pages (`jawnjs` only, after A4.6, 2026-12-25)

**Question:** what does it take for `jawn-web` to run multithreaded
JavaScript on JawnOS's own pages? **Answer:** a shared-heap `jawnjs` runtime:
one `jawnjs::Runtime` whose heap, globals and closures are shared by several
threads, so callbacks can fire at once without blocking the page and a script
function can spawn a thread later. `jawn-web` is JawnOS's own presentation
engine, not a standards browser, so a shared heap is the choice; page script
keeps its house contract rather than browser worker semantics.

**Decision (2026-12-25, second pass — shared heap, option 3):**

- **One shared heap, not isolates.** `jawnjs`'s heap, global environment and
  closures are shared across threads (`ObjId`/`EnvId` handles and `Arc`-backed
  objects), so a global or function created on one thread can be read and
  called on another. A worker/thread is not a separate runtime: it is a thread
execution context (own stack, call depth and watchdog budget) over the same
  `SharedRuntime`.
- **Callbacks run concurrently and nothing blocks.** Every JS operation locks
  only the object it touches, never the whole heap for the length of a script;
  a host callback that is slow runs off the page loop. Completion posts back to
  the page turn as a job so promises settle and the host loop keeps pumping
  input and frames.
- **Functions can spawn threads.** A first party script gets `jawnos.spawn(fn,
  args...)` returning a thread handle (`join`, `terminate`, `post`); the
  future path is for script to spawn a thread around any function value, not
  only around a URL.
- **First-party only.** Threads and shared globals are admitted only for
  `PageTrust::FirstParty` on the page's own origin, gated at the host boundary
  in `PagePolicy`/`ScriptPolicy` and reported as a `jawnjs` capability. Outside
  websites never get threads, spawn or shared memory.
- **Main-thread host functions stay safe.** A thread may call only host
  functions tagged thread-safe; a DOM/host call from another thread is refused
  cleanly or posted to the page loop as an async job — a raw `DomSlot` pointer
  never leaves the main thread.

**What blocks it today:** `HostFunction` is
`Box<dyn FnMut(&[JsValue]) -> Result<JsValue, JsError> + Send + 'static>`
(`engine/crates/jawn-web-core/src/runtime.rs:171`) and the watchdog
(`src/watchdog.rs`, `JsRuntime::set_watchdog`) already gives per-script
budgets, but `jawnjs::Runtime` is single-threaded by construction:
`heap: Vec<RefCell<ObjectData>>`, `Rc<RefCell<Env>>` environments and
`NativeFn = Rc<dyn Fn(&mut Runtime, ...)>`
(`engine/crates/jawnjs/src/runtime.rs:63–90, 211–236`), and `DomSlot` is a raw
`Dom` pointer linked for one turn (`src/dom_bindings.rs:1455`). A shared heap
means replacing `Rc`/`RefCell` with shared handles (`Arc` + per-object
locking), making `Value`, `NativeFn` and environments `Send + Sync`, splitting
per-thread execution state from the shared heap/globals, and a GC that parks
all threads at a safepoint. `Page` already shares viewport/style behind
`Arc<Mutex<..>>` and visibility in an `AtomicBool` (`src/lib.rs:309–333`) —
that is the shape the shared heap follows. The locked multiprocess/sandbox
model (A6) still applies: threads live inside one content process, and
untrusted content never shares them. The Office parser is the first real
caller: `officeParseWithWorker` (`public/js/manager/office/02_previews.js:142`)
falls back to `{fallback: true}` until threads exist.

**Slices:**

- **A4.9.0 — Thread-safe shared value model for `jawnjs`.** Replace
  `Rc<RefCell<..>>`/`Vec<RefCell<ObjectData>>` with shared handles: heap
  objects and `Env` behind `Arc` + per-object lock, `Value`/`ObjId`/`EnvId`
  `Send + Sync`, `NativeFn` `Arc<dyn Fn + Send + Sync>` taking `&SharedRuntime`
  plus a thread context; define lock ordering, no long-held lock across a
  script, and re-entrancy rules. Single-threaded conformance still passes.
- **A4.9.1 — Shared runtime and thread execution contexts.** Split
  `SharedRuntime` (heap, globals, jobs) from `ThreadContext` (stack, call
  depth, watchdog budget, current env). Several threads execute over the one
  set of globals; a global, object or closure created on one thread is read
  and called on another (handles passed back and forth, not cloned); tests
  cover shared counters and cross-thread closure calls.
- **A4.9.2 — `jawnos.spawn` and concurrent callbacks.** JS-callable thread
  creation: `jawnos.spawn(fn, args...)` returns a thread handle
  (`join`, `terminate`, `post`) and/or Promise; callbacks run at once while the
  page turn keeps pumping input and frames; slow host work does not block the
  loop; completion posts to the page turn so promise jobs settle; a
  per-page/profile thread cap and a refusing error when at cap.
- **A4.9.3 — Host boundary across threads.** Tag every host function
  thread-safe or main-thread-only; a thread calling a DOM/host function gets a
  clean refusal or an async request posted to the page loop (a job/microtask
  returning a Promise); no `DomSlot` or raw pointer is ever touched off the
  main thread; `hardening.rs` re-entrancy and argument checks apply per
  thread; the route bridge stays main-thread-only.
- **A4.9.4 — GC, budgets and watchdog with shared threads.** Stop-the-world GC
  with per-thread safepoints (cooperative with the watchdog interrupt); per
  thread step/time/heap budgets from `ScriptPolicy`; termining a runaway
  thread cannot deadlock another thread on a held lock; a thread panic/OOM is
  contained and reported (`src/containment.rs`); idle threads park with zero
  wakeups and join deterministically on teardown.
- **A4.9.5 — First-party policy, capability gate and Office parse thread.**
  Admit threads only for `PageTrust::FirstParty` and the page's own origin;
  report the capability (`threads`) only on a `jawnjs` build; expose `Worker`
  as a thin first-party shim over `jawnos.spawn` (or migrate
  `officeParseWithWorker`/`public/js/office/document_parse_worker.js` directly
  onto spawn) with the existing `{fallback: true}` fallback; confirm an
  untrusted page has no spawn/threads; measure startup, active CPU, RSS/PSS
  and page frame responsiveness on box, laptop and phone (record in §5).
- **A4.9.6 (if a house need is measured) — SharedArrayBuffer/Atomics and
  parallel JS.** Shared typed-array views over one backing store with
  `Atomics` under policy caps, and parallel array work (`jawnos.parallel`) over
  the same thread pool. Not required for A4.9 exit. **Decision (2026-12-25, job
  00000274): deferred** — `SharedArrayBuffer`, `Atomics` and `jawnos.parallel`
  are not built and stay undefined on every page; the roadmap stays
  concurrent-callbacks-only until a house page measures a need.

**A4.9 exit:** a first-party JawnOS page runs two callbacks at once on a
shared heap, spawns a thread around a JS function, passes a global/closure
between threads, and the page loop never blocks and stays idle at rest; an
outside page has no threads/spawn/shared memory; budgets, watchdog, GC
safepoints and crash containment hold; the Office parse runs off the page
loop with its measurements recorded. A4.9 is not an A4 v1 exit gate.

**Landed 2026-12-25 — A4.9.0–A4.9.4 shared-heap `jawnjs` (jobs 00000264–00000268):**

- **A4.9.0 thread-safe shared value model (job 00000264):**
  `engine/crates/jawnjs/src/runtime.rs` replaces `Rc<RefCell<Env>>` and
  `Vec<RefCell<ObjectData>>` with `Arc<Mutex<Env>>` and `Mutex<ObjectData>`;
  `Value`, `ObjId` and the new `EnvId` are `Send + Sync`, `NativeFn` is
  `Arc<dyn Fn(&mut Runtime, ..) + Send + Sync>` and `SuspendCont`/`ModuleLoader`
  are `Send`. Lock-order rules: one object/environment lock is taken at a time
  and released before another is requested, the runtime gate holds no object
  lock, and the gate releases only at a turn boundary; re-entrant host calls
  stay on the same thread and use the thread-local hardening depth. Poisoned
  locks recover through `into_inner` so a contained panic never wedges the
  heap. Tests: `shared_value_model_is_send_and_sync`,
  `two_threads_share_globals_objects_and_closures`
  (`engine/crates/jawnjs/tests/a49_threads.rs`).
- **A4.9.1 shared runtime and thread contexts (job 00000265):**
  `engine/crates/jawnjs/src/threads.rs` splits `SharedRuntime` (heap,
  environments, globals, jobs, thread registry) from `ThreadContext` (id,
  interrupt flag, watchdog budgets). Threads over one `SharedRuntime` share
  counters, objects and closures: a global or closure created on one thread is
  read and called on another. Exposed through `jawnjs` and the `jawn-web`
  `JawnJsRuntime` seam (`engine/crates/jawn-web/src/jawnjs_backend.rs`). Tests:
  `two_threads_share_globals_objects_and_closures`,
  `per_thread_budgets_and_thread_admission_are_isolated`.
- **A4.9.2 `jawnos.spawn` and concurrent callbacks (job 00000266):**
  `jawnos.spawn(fn, args...)` returns a handle (`id`, `promise`, `join()`,
  `terminate()`, `post(fn, args...)`) and settles its completion promise on the
  shared job queue; `post` runs further callbacks on the same worker thread.
  Workers run off the page turn, the page loop pumps input/frames with the
  non-blocking `SharedRuntime::try_pump` so a slow host callback never blocks
  the turn, and the per-runtime thread cap refuses a spawn cleanly with
  `thread cap reached`. `jawnos.threads` is reported and the `threads` feature
  only on the `jawnjs` build. Tests: `jawnos_spawn_runs_callback_off_turn_and_settles_promise`,
  `jawnos_thread_post_runs_another_callback_on_the_same_thread`,
  `thread_cap_refuses_a_spawn_cleanly`,
  `slow_host_work_does_not_block_the_page_turn_pump`,
  `first_party_page_admits_jawnos_spawn_and_settles_its_promise`,
  `untrusted_page_has_no_spawn_or_threads`,
  `a_runtime_without_admission_refuses_spawn`.
- **A4.9.3 host boundary across threads (job 00000267):**
  `engine/crates/jawn-web-net/src/spawn.rs` adds `ThreadBoundary`,
  `HostThreadPolicy::{MainThreadOnly, ThreadSafe}` and `PostedHostCall`:
  main-thread-only host functions are refused off the page thread with a
  `SecurityError` before touching any raw pointer, thread-safe hosts run from
  workers, and a worker can post a host call back to the page loop
  (`post_host_call` / `take_posted`). `DomSlot` records the page thread and
  refuses off-thread access; `jawnos_route` refuses a worker call; hardening's
  re-entrancy depth is thread-local so checks apply per thread;
  `PagePolicy::allows_threads` admits threads only for `PageTrust::FirstParty`
  and `Page::run_page` forwards the admission to the runtime
  (`set_thread_admission`). Tests: `main_thread_only_host_is_refused_off_the_page_thread`,
  `thread_safe_host_runs_off_the_page_thread_and_main_only_can_post`,
  `threads_are_admitted_only_for_first_party_policy`,
  `reentrancy_depth_is_per_thread`,
  `dom_slot_refuses_off_thread_access_without_touching_the_pointer`,
  `route_bridge_refuses_a_call_from_a_worker_thread`.
- **A4.9.4 GC, budgets, watchdog and containment (job 00000268):**
  `SharedRuntime::request_gc` is a safepoint request: the running turn
  observes it on its next interpreter tick (`safepoint_hits`) and the
  stop-the-world mark/sweep runs at the turn boundary while other threads sit
  at the runtime gate. `ThreadContext::set_budget` and `set_heap_budget`
  give a thread its own step, wall-clock and live heap-object budgets;
  `terminate` sets a cooperative interrupt checked on
  every tick, stopping a runaway thread without deadlocking another thread on
  the gate. A worker panic is caught and reported in
  `SharedRuntime::panic_reports()`; `spawn_contained_worker` catches and records
  a jawn-web worker crash in `CrashLog`. Idle workers park on a condvar with
  zero wakeups and `SharedRuntime::shutdown` joins them deterministically.
  Tests: `gc_request_is_a_safepoint_and_idle_threads_park_and_join`,
  `terminating_a_runaway_thread_does_not_deadlock_the_gate`,
  `a_panicking_thread_is_contained_and_reported`,
  `per_thread_budgets_and_thread_admission_are_isolated`,
  `hardened_worker_panic_is_contained_and_reported`,
  `watchdog_budget_stops_a_runaway_worker_thread`.

**Landed 2026-12-25 — A4.9.5 first-party policy, capability gate and Office
parse thread (jobs 00000284–00000288):**

- **A4.9.5a origin-bound admission and capability gate (job 00000284):**
  `PagePolicy::allows_threads_for(page_url)` admits threads only for a
  `PageTrust::FirstParty` page on its own origin; an optional `thread_origins`
  allowlist pins the house origin, and `Page::run_page` forwards the decision to
  the runtime. An untrusted or off-origin page has no `jawnos.spawn`,
  `jawnos.threads` or `Worker` (the thread globals are withdrawn, not merely
  refused), and `runtime_capabilities_json` reports `"capabilities":["threads"]`
  only on a `jawnjs` build. Tests:
  `threads_are_admitted_only_for_first_party_on_an_allowed_origin`,
  `capabilities_json_reports_threads_only_on_a_jawnjs_build`,
  `untrusted_page_has_no_spawn_or_threads`,
  `off_origin_first_party_page_has_no_spawn_or_threads`,
  `a_runtime_without_admission_refuses_spawn`.
- **A4.9.5b first-party `Worker` shim over `jawnos.spawn` (job 00000285):**
  `install_worker_api` in `engine/crates/jawnjs/src/threads.rs` exposes `Worker`
  only while threads are admitted. `postMessage` queues the handler on the
  worker thread off the page turn, `onmessage`/`onerror` fire on the page turn
  when its Promise settles, and `terminate` closes the thread. Tests:
  `worker_shim_runs_messages_off_turn_and_terminates`,
  `first_party_page_exposes_the_worker_shim`.
- **A4.9.5c Office parse thread on spawn (job 00000286):**
  `officeParseWithWorker` (`public/js/manager/office/02_previews.js`) runs the
  DOCX/PPTX/XLSX parse off the page loop on `jawnos.spawn(officeParseOnHeap, ...)`
  using the parsers the page already loaded; other engines keep the
  `document_parse_worker.js` Worker path, every engine keeps the
  `{fallback: true}` page fallback, and refusal results stay as-is. Tests:
  `t/office-parse-worker.t`.
- **A4.9.5d exit checks (job 00000287):**
  `two_spawned_callbacks_run_at_once_on_the_shared_heap` (jawnjs) and
  `a49_exit_first_party_page_runs_two_callbacks_at_once_and_passes_a_closure`
  (jawn-web) pin two callbacks at once, a thread around a JS function, a closure
  and global passed between threads, and a page loop that stays idle at rest;
  the untrusted/off-origin tests pin no spawn/threads/`Worker`/shared memory,
  and the A4.9.2–A4.9.4 tests pin budgets, watchdog, GC safepoints and
  containment.
- **A4.9.5e per-machine measurements (job 00000288):** recorded in §5.
- **A4.9.6 decision — SharedArrayBuffer/Atomics deferred (job 00000274,
  2026-12-25):** the A4.9.5 per-machine thread rows (§5) show the first-party
  threads path — two spawned callbacks including a synthetic Office parse off
  the page turn — settling on box, laptop and phone with idle CPU 0.000 ms, no
  idle timer/frame and 28–31 MB RSS / 27–28 MB PSS. No house page measured a
  need for shared typed-array views, `Atomics` or parallel arrays, so A4.9.6 is
  **not taken**: `SharedArrayBuffer` and `Atomics` remain undefined (pinned by
  `a49_exit_first_party_page_runs_two_callbacks_at_once_and_passes_a_closure`),
  `jawnos.parallel` is not installed, and the roadmap stays
  concurrent-callbacks-only until a first-party page measures a need.

## 5. Measurements and targets

Baseline to fill in during slice 0 (the 2026-12-22 desktop values above are the
starting point):

| Metric | Current | Target |
| --- | --- | --- |
| Compositor session, no app window | web engine full-page baseline | compositor/engine < 1% of one core; zero `QtWebEngineProcess`; no idle frames |
| One app window, idle | renderer ~49% (table) / 23–50% (laptop) | renderer ~2–3% or less; hidden/occluded ~0% |
| Client PSS | laptop renderer ~920 MB RSS | lower than today; measured per view and on phone |
| Phone WebView | baseline to measure | A/B v1 at or below the WebView idle cost |
| Whole JawnOS tree idle | roadmap target < 3% of one core, < 800 MB PSS (`docs/roadmap.md`) | unchanged target |
| Active interaction | smooth input and video | no regression; frame pacing checked with `scripts/webui_audit.pl` / `webui` live |

Use the existing audit tools rather than ad-hoc sampling: `scripts/webui_audit.pl`
reports page timers/rAF/frame pacing beside `power_audit.pl`'s CPU/wakeups/PSS,
with options for the client tree and JSON output. Focus the window before
judging the focus-gated path.

### A4.10 console measurements (2026-12-25)

`scripts/jawn_web_measure.pl --runtime jawnjs --frames 30 --machine <label>`
(the page runtime where the console host lives), and the `jawn-web-console`
debug binary on the dev box (200 eval lines in 14.1 ms, ~0.07 ms per line, max
RSS 4544 kB, startup and eval wall under 10 ms):

| Machine | startup_ms | frame_ms | active_ms | fps | cpu_ms | rss_kb | pss_kb |
| --- | --- | --- | --- | --- | --- | --- | --- |
| box (dev) | 4.831 | 4.868 | 146.040 | 205.4 | 150 | 27964 | 26610 |
| laptop | 3.218 | 2.996 | 89.885 | 333.8 | 90 | 29036 | 26640 |
| phone (android-preload) | 0.387 | 0.217 | 6.521 | 4600.3 | 10 | 17188 | 14797 |

Idle CPU was 0.000 ms on all three and no idle frames or wakeups were
recorded; the console host is admitted only on first-party pages and adds no
timers or frames.

### A4.8.5 native jQuery measurements (2026-12-24)

Measured with `engine/crates/jawn-web/examples/measure_jquery.rs` through
`scripts/jawn_web_measure.pl --jquery <mode>` on the box (`dev`, debug build),
the laptop (debug build over ssh) and the phone (SM-S721W, `--peer phone`
auto-detects Android and runs the stripped aarch64 `libjawn_web_measure.so`
through `LD_PRELOAD`; see the phone runner note below). Page: a small list with native `$` selection,
traversal, attribute/class write, delegated click and a DOM event dispatch;
480x160, 30 frames. `native` uses the built-in `$`/`jQuery` under
`JQueryPolicy::house()`; `external` disables the native surface and inlines
the vendored `public/js/jquery.js` 3.6.1; `gated` disables native with no
external script to confirm the policy refusal. Idle timers/frames come from
`Page::next_wakeup_ms()` and `Page::has_animation_frames()` after the page
run; the page issues no fetch/XHR and `Network` stays offline.

| Machine | Mode | Startup ms | Frame ms | Active ms | CPU ms | RSS KiB | PSS KiB | Idle wakeup | Animation frames | Script failures |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | ---: |
| dev | native | 4.985 | 9.008 | 270.249 | 180 | 19,884 | 18,566 | none | false | 0 |
| dev | external | 9.768 | 6.336 | 190.083 | 170 | 20,712 | 19,366 | none | false | 2 (`random is not a function`) |
| dev | gated | 6.731 | 6.672 | 200.150 | 160 | 12,996 | 11,598 | none | false | 1 (`$` not installed) |
| Laptop | native | 2.202 | 2.089 | 62.658 | 70 | 21,124 | 18,715 | none | false | 0 |
| Laptop | external | 2.377 | 2.366 | 70.994 | 70 | 21,816 | 19,407 | none | false | 2 (`random is not a function`) |
| Laptop | gated | 1.747 | 1.851 | 55.518 | 60 | 14,012 | 11,639 | none | false | 1 (`$` not installed) |
| phone | native | 0.327 | 0.190 | 5.687 | 10 | 21,344 | 18,860 | none | false | 0 |
| phone | external | 0.300 | 0.181 | 5.419 | 10 | 22,168 | 19,610 | none | false | 2 (`random is not a function`) |
| phone | gated | 0.502 | 0.267 | 8.006 | 10 | 12,644 | 10,077 | none | false | 1 (`$` not installed) |

Findings: the native surface runs the page script on every machine with no
idle timer/frame, no network fetch and the policy decision recorded
(`jquery_enabled: true` for native, `false` for external/gated). The external
jQuery 3.6.1 path parses through jawnjs (`parse_corpus` lists
`public/js/jquery.js` as parsed) but stops at `Math.random` in its eval
(error `random is not a function`), so its lower startup/active numbers are
an early-abort measurement, not parity; native adds ~1–4 ms startup and
~1–2 MB RSS over the gated page. The house-JS compatibility report beside
these numbers is in `docs/engine-a-compatibility.md` ("jawnjs house
JavaScript compatibility report"), with follow-up slices 00000069–00000077.

**Phone measurement runner (00000078, landed 2026-12-24):** Android peers
have no cargo and Android blocks executing binaries from app data, so
`scripts/jawn_web_measure.pl` probes `test -f /system/build.prop` on the peer,
cross-builds `engine/crates/jawn-web-measure` (`crate-type = ["cdylib"]`,
`libjawn_web_measure.so`) with the NDK's aarch64 clang, strips it, copies it to
`$HOME/libjawn_web_measure.so` on the peer and runs it with `LD_PRELOAD`.
The library's `.init_array` constructor runs only when
`JAWN_MEASURE_PRELOAD=1` is set, prints the same JSON record as
`measure_page`/`measure_jquery` plus `"runner":"android-preload"`, and exits
before the shell runs. `perl scripts/jawn_web_measure.pl --peer phone --jquery
native --machine phone` now records the phone row above (and the base
`measure_page` record with no `--jquery`); `--preload` / `--no-preload` force
either path. A laptop peer keeps the cargo path.

### A4.8.2 external jQuery 3.6.1 measurement (2026-12-25)

`measure_jquery --mode external` now runs the vendored jQuery 3.6.1 and the
page matrix under `jawnjs`. Dev row (debug build): startup 62.852 ms, frame
13.274 ms, active 398.232 ms, CPU 160 ms, RSS 39,872 KiB, PSS 38,530 KiB,
idle wakeup none, animation frames false, `jquery_enabled: false`,
`scripts_run: 2`, `script_failures: 0`, `measured: 3,one,true,1`. Native on the
same run measured `3,one,true,1` with `jquery_enabled: true`; gated still
reports the policy refusal. The 2026-12-24 external rows stopped at
`Math.random` (`random is not a function`); the 00000069–00000075 runtime
slices and the 2026-12-25 slices above clear that path. Per-machine external jQuery 3.6.1 (2026-12-25, `measure_jquery` /
`jawn_web_measure.pl --jquery external`; the phone row ran through the
`android-preload` runner):

| Machine | Mode | Startup ms | Frame ms | Active ms | CPU ms | RSS KiB | PSS KiB | Idle wakeup | Animation frames | Script failures | Measured |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | ---: | --- |
| dev | external | 109.047 | 21.119 | 633.581 | 160 | 39,944 | 38,583 | none | false | 0 | 3,one,true,1 |
| Laptop | external | 3.221 | 3.024 | 90.716 | 90 | 41,676 | 39,307 | none | false | 0 | 3,one,true,1 |
| phone | external | 0.395 | 0.196 | 5.879 | 0 | 40,888 | 38,643 | none | false | 0 | 3,one,true,1 |

Every row runs the page matrix (`3,one,true,1`) with `scripts_run: 2`,
`script_failures: 0`, `jquery_enabled: false` and no idle timer/frame.

### A4.5/A4.7 per-machine runtime measurements (2026-12-25)

`engine/crates/jawn-web/examples/measure_page.rs` and the Android preload
runner (`engine/crates/jawn-web-measure`) now report fps, process CPU and idle
CPU over a 100 ms idle window, RSS/PSS, idle wakeup, animation frames and
script failures. The built backends on the box are `jawnjs` (feature `jawnjs`)
and `none`; SpiderMonkey/V8 are not built in this configuration. Base A4.5
page:

| Machine | Runtime | Startup ms | Frame ms | Active ms | FPS | CPU ms | Idle CPU ms | RSS KiB | PSS KiB | Idle wakeup | Script failures |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| dev | jawnjs | 4.089 | 4.037 | 121.119 | 247.691 | 120 | 0.000 | 25,652 | 24,270 | none | 0 |
| dev | none | 3.615 | 4.303 | 129.085 | 232.404 | 130 | 0.000 | 7,672 | 6,333 | none | 0 |
| Laptop | jawnjs | 3.469 | 3.241 | 97.222 | 308.571 | 100 | 0.000 | 26,128 | 23,763 | none | 0 |
| Laptop | none | 3.664 | 3.251 | 97.539 | 307.569 | 100 | 0.000 | 8,756 | 6,367 | none | 0 |
| phone | jawnjs | 0.450 | 0.215 | 6.461 | 4643.120 | 10 | 0.000 | 25,260 | 23,058 | none | 0 |
| phone | none | 0.809 | 0.393 | 11.792 | 2543.990 | 10 | 0.000 | 4,840 | 2,546 | none | 0 |

Every row has idle wakeup none and animation frames false; the phone rows ran
through the `android-preload` runner. Reproduce with
`perl scripts/jawn_web_measure.pl --runtime jawnjs` (or `--runtime none`) and
`--peer Laptop|Phone`.

### A4.9.5 per-machine thread measurements (2026-12-25)

Measured with `scripts/jawn_web_measure.pl --threads` on the box (`dev`, debug
build), the laptop (debug build over ssh from the branch's engine sources in a
temporary worktree) and the phone (SM-S721W, `android-preload` runner). Page: a
first-party 480x160 page that spawns two `jawnos.spawn` callbacks off the page
turn over the shared heap — a shared-global sum and a synthetic Office-style
parse of 20,000 items. `Threads` is callbacks settled with the expected results
(`threads_ok`); `Wait ms` is from `run_page` start to both callbacks settled;
FPS is the rendered 30-frame loop; idle CPU is over 100 ms after the run. Every
row runs 1 script with 0 failures, no idle timer/frame (`idle_wakeup_ms` null,
`animation_frames` false) and `threads_done` 2.

| Machine | Mode | Startup ms | Frame ms | Active ms | FPS | CPU ms | Idle CPU ms | RSS KiB | PSS KiB | Idle wakeup | Animation frames | Script failures | Threads | Wait ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | ---: | --- | ---: |
| dev | threads | 5.435 | 5.618 | 168.532 | 178.008 | 170 | 0.000 | 29,760 | 28,403 | none | false | 0 | 2/2 ok | 738.364 |
| Laptop | threads | 2.731 | 2.152 | 64.569 | 464.618 | 60 | 0.000 | 30,808 | 28,408 | none | false | 0 | 2/2 ok | 253.612 |
| phone | threads | 0.420 | 0.272 | 8.158 | 3,677.509 | 10 | 0.000 | 29,028 | 26,893 | none | false | 0 | 2/2 ok | 176.986 |

The threads page stays idle at rest (no timer/frame), both spawned callbacks
settle with the expected results on every machine, and RSS/PSS sit near the
base A4.5 runtime rows; the laptop ran with the branch's `PagePolicy` and
`Worker` sources synced into a temporary worktree, and the phone row ran
through the `android-preload` runner (`JAWN_MEASURE_MODE=threads`).

## 6. Risks and open questions

- **Scope and schedule.** A is a browser-engine-class project and `jawn-web` is
  a multi-slice build; the 3-month gate now measures the own-engine slices and
  keeps the reference engines as the production fallback until the matrix is
  green. Do not claim parity from one slice.
- **Own-engine breadth.** DOM, CSS, a JS runtime, networking, media, security,
  accessibility and platform bridges are all still to grow. Use the
  compatibility matrix and the existing engines as measured oracles.
- **JS runtime.** The neutral `JsRuntime` seam, `jawnjs`
  and the first DOM/storage/network/route shims are landed; script lifecycle,
  the event loop/idle contract, full bindings and the house policy layer are
  the A4 slices above. **Locked 2026-12-25:** `jawnjs`, the own Rust runtime,
  is the engine's JavaScript runtime; the earlier embedded C/C++ VM was
  removed. A4.6 finishes `jawnjs` against the compatibility matrix.
- **Security and process model.** **Locked 2026-12-23:** multi-process with
  sandboxed content processes, IPC and a security-update cadence designed with
  the engine before untrusted content is exposed (§3).
- **Reference engines.** **Locked 2026-12-23:** Qt WebEngine and WebKitGTK (and
  Android WebView) stay the legacy fallback until cutover; Servo/WPE stay
  comparison oracles only. Their licences and policies still apply when used as
  an oracle (Servo is MPL-2.0 with a no-AI upstream policy; keep any upstream
  patch human-authored).
- **Per-window memory.** Loading the full Manager bundle in every app view could
  trade CPU for PSS. Mitigate with the protocol screens, a shared host
  process/profile, and PSS measurement.
- **Engine process model.** **Locked 2026-12-23:** `jawn-web` is multi-process;
  process lifetime, surface creation and suspension follow the measured
  behaviour of the host/compositor seam rather than the legacy engines' model.
- **Table graphics.** The Skylake HD 530 software decision in `gpu.py` was made
  for older Qt and a GL_OUT_OF_MEMORY failure; verify Qt 6.14 under the compositor
  before flipping it. wlroots generally renders the compositor through Mesa GL,
  but the browser's SwiftShader path is the measured CPU cost.
- **Wayland gaps.** CSD/decoration, session-lock, screencopy and the portal,
  XWayland, and touch/tablet are in on the compositor handoff; physical
  multi-output and laptop session checks remain. The engine slices must not
  claim them early. Keep Sway/XFCE rollback.
- **Page/bridge coupling.** The page assumes one document owns sockets and
  window state; splitting views must preserve the app key, peer windows, media
  keep-awake, video embed and workspace rosters. Keep `bridge.py` as the house
  contract.
- **Rasterizer dependencies.** **Locked 2026-12-23:** web text uses a Rust
  shaping/rasterization/font stack; no Cairo/Pango/HarfBuzz/FreeType dependency
  for `jawn-web`. The B spine's bitmap text stays for native chrome until a
  shared Rust stack replaces it.
- **Roadmap.** `docs/roadmap.md` now records B as the active checkpoint and A as
  the long-term engine, replacing "native UI is a later project". A still keeps
  the WebUI as fallback until the compatibility matrix is green.

#### Legacy fallback selection policy per matrix row and machine (2026-12-26, A10.3)

Kept per the locked 2026-12-23 decision: the reference engines stay the
production fallback until `jawn-web`'s row is green. The rule for every row
and every legacy view is the same — a row stays on its fallback until its
`scripts/jawn_web_harness.pl` row (or the matching `tests/a7_compat_harness.rs`
page) reports PASS on that machine; a SHIM-NEEDED row stays on the fallback
for the shimmed part with the shim name recorded.

| Area | Fallback until the jawn-web row is PASS | Trigger / condition |
| --- | --- | --- |
| Desktop shell / Manager pages | Qt WebEngine (default; `docs/webengine-interface.md` §4 degradation) | `--engine jawn-web` or the saved setting; a row moves once its harness row is PASS on box and laptop |
| Desktop second engine | WebKitGTK 4.1 | opt-in; RTC is build-dependent and probed; never auto-selected before Qt |
| Phone / Android | Android WebView inside the app, plus the JawnOS JNI bridges | app pilot only (release notes 2026-12-24); A8.1 real Manager boot through JawnNativeWebActivity verified on 0.118.624 and 0.118.627 (2027-01-01, job 00000320), default stays WebView (A8.2/A8.3/A8.4 open) |
| Media (RTC, capture, MSE, WebAudio, media elements) | `jawn-video` / `jawn-audio` behind the seam + JS shims; `a7_get_user_media` is PASS through the host permission broker (job 00000885) | the host grant is wired per origin; otherwise the Qt sidecar opens for calls |
| WebGL (non-DOS 3D previews) | legacy content view for the remaining non-DOS uses | DOS leaves the web UI (locked 2026-12-23) and drops its required row |
| Office vendor code | legacy content view (Office pages stay there) | the remaining legacy-view candidate; Office parse runs on `jawnos.spawn` under jawn-web |
| Manager's own screens | house UI protocol screens (`Ui*` modules, 40 today) | no WebUI fallback once the screen has a `Ui*` port; 32 template apps still lack one (job 00000328) |
| JS runtime | `jawnjs` for first-party pages; `NullRuntime`/`none` reported cleanly on an offline build | `webengine-interface.md` §4 degradation; v8 reserved, never built |
| Accessibility (live AT-SPI / Android bridge) | legacy engine's accessibility until A9.2 (job 00000325) connects the model to the Android device; the Linux A9.1 session-bus bridge is live and verified on box and laptop (2026-12-26) and re-verified on box 2026-12-31 with Manager ARIA gaps closed (aria-selected tabs/rows/cells, expandable/collapsed, busy, live, has-popup, active, fieldset legend and SVG title names) | Android accessibility bridge still the model only |
| Untrusted web content | default-deny house policy; `jawn-web` only for first-party origins until A6 live isolation ships (jobs 00000316–00000319) | no untrusted content while the sandbox is the model only |

The per-row evidence is the harness table in
`docs/engine-a-compatibility.md` (all twelve jawnjs rows PASS on the dev box
2026-12-25; `a7_get_user_media` SHIM-NEEDED; `none` rows SHIM-NEEDED by
design) plus the §5 measurements.

## 7. Next step

B is under way: `engine/crates/jawn-ui` holds the pure scene/damage/idle core,
text/shape rasterization, input, the one-line Manager state/action protocol, the
runnable host, the Android adapter, the first native Clock screen
(`src/clock.rs` and `examples/clock.rs`) and the native coordinator screen
(`src/coordinator.rs`, `examples/coordinator.rs` and
`scripts/engine_coordinator_bridge.pl`). The Clock screen is verified on the
table and on the phone (SM-S721W, build 1544 / 0.118.546); the laptop stays on
XFCE/X11 with only the headless compositor run measured. The first slice of A
is in `engine/crates/jawn-web` (HTML/CSS/style/layout/paint into the B scene).
**B chrome handoff landed 2026-12-24 (default-off, `JAWNOS_NATIVE_COORDINATOR=1`):** the opt-in launch seam (`desktop/jawnos_desktop/native_coordinator.py` gate, session-services launch, staged `jawn-ui-coordinator`) is joined by the Qt-shell half: `qt_shell.py` calls `native_coordinator.evaluate()` and, when enabled, injects `native_coordinator.HOST_MARKER_JS` (marker + `host_native_coordinator` class) so `public/css/universal.css` withdraws the HTML `#taskbar`; the hidden coordinator page keeps the Manager socket, app key and `page_windows` reporting. Tests: `desktop/tests/test_native_coordinator.py`, `t/185-desktop-qt-shell.t`, `t/2102-compositor-content-views.t`; a headless smoke on the box mapped the coordinator toplevel over `engine_coordinator_bridge.pl`. Verify the handoff on the compositor session machine before enabling by default; the Slice 5/6 cutover that kills the hidden WebEngine page is later.
Next is verifying the native coordinator handoff on the compositor session machine,
measuring the Clock screen's CPU/PSS on the laptop, the remaining slice 0
baselines (phone background/active/battery, table probes), and the next
`jawn-web` slices (house UI protocol screens, the A4 slices — script lifecycle,
event loop/idle, DOM/window bindings, house policy and hardening — CSS
breadth, network) so A grows against the
compatibility matrix while the legacy engines stay the fallback. `jawnjs` (own
Rust runtime) runs as a parallel long-term track behind the same seam; A4.8
(proposed) adds a first-class jQuery surface for page scripts on `jawnjs`.

---

## 8. A4 tail progress — hardening, `jawnjs`, harness (2026-12-24)

A separate worktree (`jawn-web-a4-tail`, claim 00000063) took the remaining
A4 tail slices while the A4.0–A4.4 runtime/lifecycle/event-loop/bindings/policy
slices land in parallel (claim 00000027). Shared files stay append-only: new
modules, minimal `lib.rs` re-exports and these doc bullets; no edits to the
in-flight `scripts.rs`/`timers.rs`/`policy.rs`/`dom_bindings.rs` hunks.

- **A4.5 host-boundary hardening landed 2026-12-24:** `src/hardening.rs` adds
  `HostArguments` typed argument validation (arity, string/NUL/8 MiB cap,
  finite numbers, booleans, optional values), `BoundaryError`,
  `validate_host_name`/`validate_host_string`, a thread-local
  `ReentrancyGuard` (depth 8, with a `with_host_boundary` wrapper) and the
  `INTEGRITY_JS`/`install_integrity` step that freezes the `__jawn_*` host
  functions, `jawnos_route` and the `jawnos` namespace as non-writable,
  non-configurable globals after the shims install. Unit tests:
  `host_arguments_refuse_bad_types_nul_oversize_and_non_finite_values`,
  `host_argument_names_reject_empty_control_and_prose`,
  `reentrancy_guard_caps_nested_calls_and_recovers`,
  `integrity_script_locks_host_globals_and_freezes_namespaces`,
  `with_host_boundary_maps_refusals_to_js_errors`. The external integration
  test `tests/a4_hardening.rs` runs a malformed-HTML/script fuzz/soak corpus
  through `Page::parse`/`scene`/`frame`/`run_scripts` with `NullRuntime` and
  exercises the public boundary API. In-process crash containment
  (`src/containment.rs`) and the per-machine measurement helpers
  (`src/measure.rs`) landed 2026-12-24; the process-level A6 split and
  recording the box/laptop/phone numbers remain A4.5/A6 work.
- **A4.6 jawnjs parser/interpreter first slices landed 2026-12-24:** new
  dependency-free crate `engine/crates/jawnjs`, a workspace member in
  `engine/Cargo.toml` (its path-only package is recorded in `engine/Cargo.lock`),
  with `lexer.rs`, `ast.rs`, `parser.rs`, `runtime.rs` behind the same
  `JsRuntime` shape: values/object
  model, environments/closures, user and native functions with the host ABI
  (`define_host_function`/`call_global`/`eval`/`drain_jobs`), exceptions with
  throw/catch/finally, arrays/objects/strings, `new Error`, `typeof`,
  `Promise.resolve`/`.then` microtasks, `globalThis`, instruction and
  call-depth budgets, and the shared `CONFORMANCE_SCRIPTS` corpus. Tests:
  `conformance_corpus_runs_through_the_seam`,
  `closures_objects_arrays_and_methods_work`, `host_functions_cross_the_abi`,
  `thrown_host_errors_are_catchable`,
  `instruction_budget_stops_an_endless_loop`,
  `parser_depth_and_source_bounds_are_enforced`,
  `try_finally_and_loops_complete`. Not yet: the `jawn-web` `JsRuntime`
  adapter/feature wiring, GC/heap budgets, Map/Set/RegExp/modules/async;
  `jawnjs` is the engine's JavaScript runtime (opt-in `--features jawnjs`) once
  the A4.6 conformance/security/footprint/idle gate is met.
- **A4.7 compatibility harness started 2026-12-24:**
  `scripts/jawn_web_harness.pl` (`--list`/`--json`/`--run`) prints the A4 exit
  matrix rows with honest PASS/SHIM-NEEDED/UNKNOWN status and runs the
  `jawnjs` conformance cargo tests under `--run`; `t/2117-jawn-web-a4-tail.t`
  pins the modules, harness, docs and a green `cargo test -p jawnjs`. Backend
  selection through the host binaries/`engine.py`, the real first-party vs
  untrusted page check and marking the DOM/fetch/storage/timer rows per backend
  remain A4.7 exit work.

- **A4.7 backend wiring landed 2026-12-24:** the `jawnjs` runtime sits
  behind the `JsRuntime` seam. `src/jawnjs_backend.rs`
  (`JawnJsRuntime`, `--features jawnjs`) converts values/errors/host callbacks
  and reports capabilities; `src/backend.rs` is the single selection registry
  (`select_runtime`, `available_runtime_names`, `auto_runtime_name`,
  `runtime_capabilities_json`, `jawnjs`/`v8`/`none` with `v8`
  reserved and an unavailable explicit name degrading to a clean error rather
  than a panic); the `jawn-web` host takes `--runtime <name>` and
  `--capabilities`; and `desktop/jawnos_desktop/engine.py` adds the pure
  `js_runtime_status`/`jawn_web_capabilities` seam (tested by
  `desktop/tests/test_jawn_web_runtime.py`). `t/2118-jawn-web-a47-wiring.t` and
  `tests/a47_jawnjs_wiring.rs` pin the adapter, selection, degradation and the
  shared conformance corpus. `jawnjs` is opt-in (`--features jawnjs`), and the
  Wayland host's real
  first-party/trusted vs untrusted page pump plus per-machine CPU/PSS remain
  the A4.7/A4.5 exit checks.

- **A4.7 host script pump landed 2026-12-24:** the `jawn-web` host binary now
  executes page scripts through the selected `--runtime`. `Page::run_page`
  applies the house `PagePolicy` (untrusted by default; `--first-party` opts
  into the trusted Manager policy), installs storage/network/timers/DOM
  bindings and contains per-script failures; `--route-bridge` (first-party
  only) spawns the typed `LineRouteTransport` and installs the trusted
  `jawnos.route` bridge, with `install_route_bridge_with_policy` refusing it
  for untrusted content. The Wayland loop sleeps to `next_wakeup_ms` (zero
  timed wakeups when idle), pumps `pump_async_at` (timers/XHR/jobs) per turn,
  contains pump errors and redraws on DOM damage. `--url` sets the page origin;
  without it or a scriptable backend the viewer stays static. `host_page_policy`
  maps the bin trust flag and is unit-tested; `t/2119-jawn-web-host-pump.t`
  pins the flags and entry points. The live first-party Manager login and
  `scripts/webui_audit.pl` CPU/PSS measurement remain the manual A4.7/A4.5
  box step.

- **A4.6 jawnjs house-shim built-ins landed 2026-12-24:** the table Wayland
  host smoke test (`jawn-web host --runtime jawnjs --url
  https://untrusted.test/` on Sway `wayland-1`) presented the window and
  exited cleanly; the untrusted `--route-bridge` request was refused at the
  host boundary (exit 2) and a page-run error was contained without taking
  down the host. The script run itself stopped at shim install with
  `Object.defineProperty is not a function`. This slice adds the jawnjs
  built-ins the house shims call at load: the `JSON` global
  (`parse`/`stringify`), `Object.defineProperty`/`defineProperties`/
  `create`/`keys`/`getOwnPropertyNames`/`getOwnPropertyDescriptor`/`freeze`,
  accessor descriptor storage with getter invocation on read, and `Array`
  `map`/`filter`/`forEach`/`indexOf` (`engine/crates/jawnjs/src/runtime.rs`,
  unit tests; `t/2120-jawnjs-builtins.t`). Remaining before the full DOM shim
  runs on jawnjs: accessor setter invocation and the prototype/`new` chain
  (`Object.create(proto)` links but does not yet walk); jawnjs is the
  engine's JavaScript runtime, opt-in behind `--features jawnjs`.
  The table box needs a working-branch update plus `scripts/build_web.pl`
  rebuild to re-run the windowed page check.

- **A4.6 jawnjs prototype/new chain and accessor setters landed 2026-12-24:**
  follow-up to the house-shim built-ins from the table host test. Member writes
  now invoke accessor setters (`write_member`; getter-only accessors are sloppy
  no-ops), objects carry a non-enumerable prototype link, `Object.create(proto)`
  and `new F()` wire the instance prototype to `F.prototype`, every function gets
  a lazy default `prototype` with a `constructor` back-reference, and method
  calls resolve through the prototype/accessor chain (`read_member`). Covered by
  jawnjs unit tests (accessor get/set, prototype methods, `new`, `Object.create`;
  `t/2121-jawnjs-proto.t`). The full DOM shim still does not parse on jawnjs: the
  house shims contain regex/template literals the lightweight lexer does not yet
  scan ("unterminated string" at shim load); that lexer/regex slice is the next
  A4.6 increment before the headless `run_page` timer reproduction goes green.

- **A4.6 jawnjs template literals landed 2026-12-24:** the lexer scans backtick
  templates with `${...}` interpolation (nested braces, strings, nested
  templates and comments skipped to the matching `}`), the parser stores
  `Expr::Template` segments and parses each interpolation as an expression, and
  the runtime evaluates them by concatenation with string coercion. Unit test
  `template_literals_interpolate_and_nest`; `t/2122-jawnjs-template.t`.
- **A4.6 jawnjs regex literals and RegExp landed 2026-12-24:** the lexer
  disambiguates `/` (division after a value, regex literal elsewhere) and scans
  `/pattern/flags`; the parser adds `Expr::Regex`; new dependency-free
  `src/regex.rs` compiles and matches the house subset (literals, `.`, character
  classes/ranges, `\d \w \s`, groups/alternation, greedy/lazy quantifiers,
  anchors, `g i m s`) with a bounded backtracking matcher; the runtime adds
  `ObjKind::RegExp`, the `RegExp` constructor, `.test`/`.exec`,
  `source`/`flags`/`global`/`ignoreCase`/`multiline`, and `String.replace` for
  string or regexp searches, `$&`/`$1`/`$$` expansion and callbacks. Tests: the
  `regex` unit tests, `regex_literals_match_and_replace` and
  `t/2123-jawnjs-regex.t`.
- **A4.6 jawnjs object-literal accessors, method shorthand and `this` landed
  2026-12-24:** the parser accepts `get name() {}`, `set name(v) {}` and
  `name(params) {}` in object literals (while `{ get: 1 }` and a method named
  `get` still parse as ordinary members); the AST carries `ObjectEntry`
  properties/getters/setters; the runtime installs accessors and binds `this` to
  the call receiver (top-level `this` is the global object). Tests:
  `object_literal_accessors_methods_and_this_binding` and
  `t/2124-jawnjs-accessors.t`.
- **A4.6 jawnjs shim built-ins and operators landed 2026-12-24:** globals
  `String`, `Number`, `Math` (`floor`/`ceil`/`round`/`abs`/`max`/`min`),
  `isFinite`, `isNaN`; `Function.prototype.call`/`apply` linked as every
  function's internal prototype and `Array.prototype.join/push/slice/indexOf`
  for the `.call` idiom; Array `slice`/`splice`/`shift`/`unshift`,
  `Array.isArray`; String `split`/`trim`; an `arguments` binding in user
  functions; `in`/`instanceof` and bitwise/shift operators; `typeof` reports
  `function`. Tests: `string_number_math_and_array_builtins` and
  `t/2125-jawnjs-builtins.t`.
- **A4.6 jawnjs `Map` and `Set` landed 2026-12-24:** `ObjKind::Map`/`Set` with
  the `Map`/`Set` constructors (`new Map()` and iterable entries) and
  `size`/`set`/`get`/`has`/`delete`/`clear`/`keys`/`values`/`entries`/`forEach`
  (Set: `add`/`has`/`delete`/`clear`/`values`/`forEach`); object keys compare by
  identity. Test: `map_and_set_builtins` and `t/2126-jawnjs-map-set.t`.
- **A4.6 shim parse check landed 2026-12-24:** `tests/a47_jawnjs_wiring.rs` now
  parses all 23 house shim scripts through the `jawnjs` parser (the whole
  `DOM_SHIM_JS` plus timers/XHR/WebSocket/fetch/storage/media/... shims),
  closing the "regex/template literals at shim load" blocker the prototype/setter
  bullet named. `jawnjs` stays opt-in behind `--features jawnjs`; running the shims under the host pump (not just parsing them)
  landed 2026-12-24 below.

- **A5 SameSite and third-party cookie policy landed 2026-12-24:**
  `CookiePolicy` gains `block_third_party` (`house()`/`strict()` on,
  `permissive()` off) with `with_third_party_blocking`;
  `CookieJar::cookies_for_request`/`header_for_request` enforce schemeful
  same-site `Strict`/`Lax`/`None` rules (`Lax` rides a cross-site top-level
  safe `GET`/`HEAD` navigation) and drop third-party cookies under the house
  policy. `Network::fetch` and `WebSocket` handshakes pass the page context.
  Tests: the crate's `storage`/`net`/`websocket` tests and
  `t/2128-jawn-web-five-slices.t`.
- **A4.3/A5 fetch `Headers` and request headers landed 2026-12-24:**
  `FETCH_SHIM_JS` installs `globalThis.Headers`
  (`get`/`set`/`append`/`delete`/`has`/`forEach`/`entries`/`keys`/`values`),
  a `Response`-shaped object with `statusText`/`type`/`clone`/`bodyUsed` and
  iterable headers, and applies `options.headers` through
  `__jawn_fetch_set_header` (forbidden framing/cookie/origin headers refused at
  the boundary); `__jawn_fetch_header_lines`/`__jawn_fetch_status_text` feed
  the shim while `Set-Cookie` stays hidden. Tests: crate `net` tests and
  `t/2128-jawn-web-five-slices.t`.
- **A7 Canvas 2D affine transforms landed 2026-12-24:** `Canvas2D` carries a
  `[a,b,c,d,e,f]` affine matrix with `translate`/`scale`/`rotate`/`transform`/
  `set_transform`/`reset_transform`/`current_transform`, applied to rects,
  paths, curves and arcs and saved/restored with the state stack, exposed
  through `__jawn_canvas_*` host functions and the shim (`translate`, `scale`,
  `rotate`, `transform`, `setTransform`, `resetTransform`, `getTransform`).
  Tests: crate `canvas` tests and `t/2128-jawn-web-five-slices.t`.
- **A4.1 dynamic `import()` landed 2026-12-24:** `modules.rs` lowers
  `import("literal")` to `__jawn_import("literal")`, adds the specifier to the
  graph dependencies and maps it to its resolved URL in the module prelude; a
  runtime specifier is lowered and returns a rejected promise. Tests: crate
  `modules` tests and `t/2128-jawn-web-five-slices.t`.
- **A5 certificate pins landed 2026-12-24:** `src/pins.rs` adds dependency-free
  SHA-256, `CertificatePin` (DER certificate or SPKI base64/hex),
  `CertificatePins` (exact hosts plus `*.example.com` wildcards, pin-file
  loader/writer) and `PinError`; `TrustPolicy` holds the pin set
  (`add_certificate_pin`/`set_certificate_pins`/`load_certificate_pins`/
  `verify_certificate`), and the `native-tls` `NativeTlsTransport::with_pins` /
  `Network::with_native_tls_pins` verify the peer certificate after the chain
  check. A custom root store landed 2026-12-24 below. Tests: crate `pins`/`trust` tests and
  `t/2128-jawn-web-five-slices.t`.
- **A4.7 harness per-backend rows and A4.5/A4.7 exit checks landed 2026-12-24:**
  `scripts/jawn_web_harness.pl` reports the A4 exit matrix rows
  (dom_forms_events, fetch_xhr_websocket, storage_cookies,
  promises_timers_modules, error_containment, house_policy, script_lifecycle,
  event_loop, hardening, runtime_seam, jawnjs_runtime, shim_parse,
  real_page_check, backend_wiring) with a status per backend
  (`jawnjs`/`none`) and a `--machine` label; `--run` executes
  the jawnjs conformance suite, the all-shim parse test and the real-page test
  and reports PASS/FAIL (`SHIM-NEEDED` stays a recorded decision). The A4.7
  real-page check is `tests/a47_real_page.rs`: a first-party Manager page runs
  the DOM shim and the trusted `jawnos.route` bridge on `jawnjs` (and starts
  idle, `next_wakeup_ms() == None`), while an untrusted page is refused the
  bridge at the host boundary, contains the failed route call as a script
  failure, still applies its DOM write, renders and never crashes the host.
  The A4.5 measurement record is reproducible via
  `examples/measure_page.rs` and `scripts/jawn_web_measure.pl` (local or
  `--peer <machine>`); box `dev` (debug, 480x160, 30 frames) measured
  `jawnjs` startup 4.3-6.8 ms, frame 4.8-5.1 ms, active 143-153 ms, CPU
  140-150 ms, RSS 8.7 MB, and `none` startup 4.8 ms, frame 5.07 ms, CPU
  140 ms, RSS 5.3 MB. Laptop/phone numbers
  remain the manual per-machine steps; the dependency-free `jawnjs` is the
  measured backend here. Tests: `tests/a47_real_page.rs` and
  `t/2127-jawn-web-a4-exit.t`.

- **A3 grid track spans and explicit placement landed 2026-12-24:**
  `src/style.rs` parses `grid-column`/`grid-row` shorthands and their
  `-start`/`-end` longhands (1-based lines, negative lines from the end,
  `span N` and `auto`) into `GridItemPlacement`; `src/layout.rs`
  (`place_grid_items`) places items from explicit lines and spans,
  auto-places the rest row-major around occupied cells, sizes `auto` columns
  from items spanning them and grows implicit rows so a row-spanning item's
  height fits. Named areas remain. Tests: the crate's
  `parses_grid_item_placement_and_spans`,
  `grid_item_spans_and_explicit_placement`,
  `grid_auto_span_and_row_span_expand_tracks` and
  `t/2105-jawn-web-engine.t`.

- **A3 flex and grid align-self and order landed 2026-12-24:**
  `src/style.rs` parses `align-self` (`auto`/`stretch`/start/end/center) and
  `order` (clamped integer; neither inherited); `src/layout.rs` sorts flex
  and grid items by `order` (stable, source order for ties) and resolves each
  item's cross-axis alignment from `align-self` over the container's
  `align-items` in flex rows, flex columns and grid cells. Tests: the crate's
  `parses_align_self_and_order_without_inheriting`,
  `flex_order_and_align_self_override_container_alignment`,
  `grid_order_and_align_self_override_container_alignment` and
  `t/2105-jawn-web-engine.t`.

- **A3 text-align justify landed 2026-12-24:** `jawn-ui` `TextAlign` adds
  `Justify` (single-line shaped drawing treats it as left); `src/style.rs`
  parses `text-align: justify`; `src/layout_api.rs` reports it; `src/layout.rs`
  distributes a wrapped line's free space across its collapsed spaces so the
  line fills the available width, leaving the final line left-aligned. Tests:
  `jawn-ui`'s `alignment_offsets_each_line_inside_bounds`, the crate's
  `parses_text_align_justify`,
  `text_align_justify_spreads_words_on_wrapped_lines` and
  `t/2105-jawn-web-engine.t`.

- **A3 word-break and overflow-wrap landed 2026-12-24:** `src/style.rs` parses
  `word-break` (`normal`/`keep-all`/`break-all`/`break-word`) and
  `overflow-wrap`/`word-wrap` (`normal`/`break-word`/`anywhere`) into the
  inherited `WordBreak` mode (break-all dominates); `src/layout.rs` hard-breaks
  a word between characters when it overflows a `break-all` line or when a
  `break-word` word is wider than its line, splitting long words into full-line
  pieces while normal words still wrap whole. Tests: the crate's
  `parses_word_break_and_overflow_wrap_and_inherits`,
  `word_break_break_all_wraps_inside_words`,
  `overflow_wrap_break_word_breaks_only_overlong_words` and
  `t/2105-jawn-web-engine.t`.

- **A3 visibility hidden landed 2026-12-24:** `src/style.rs` parses
  `visibility` (`visible`/`hidden`/`collapse`, inherited); `src/layout.rs`
  keeps a hidden box's layout width/height and text runs in place but skips
  its background, border, form-control marks, list markers, scrollbars and
  text/decoration painting (and an inline span's box), while a descendant that
  sets `visibility: visible` paints normally. Tests: the crate's
  `parses_visibility_and_inherits_with_override`,
  `visibility_hidden_keeps_layout_space_but_paints_nothing`,
  `visibility_hidden_child_can_override_to_visible` and
  `t/2105-jawn-web-engine.t`.

- **A3 `!important` cascade landed 2026-12-24:** `src/css.rs` keeps
  `Declaration.important` when a value ends with `!important`; `src/style.rs`
  applies author and inline normal declarations before every `!important` one,
  with inline `!important` last. Tests: the crate's
  `parses_inline_declarations_and_important`,
  `important_rule_beats_higher_specificity_and_inline_normal`,
  `inline_important_beats_author_important` and
  `t/2131-jawn-web-a3-five-slices.t`.

- **A3 outline landed 2026-12-24:** `src/style.rs` parses `outline`,
  `outline-width`, `outline-style`, `outline-color` and `outline-offset`
  (medium 2px default); `src/layout.rs` paints the outline around the border
  box at its offset. Tests: the crate's `parses_outline_shorthand_and_longhands`,
  `outline_paints_outside_the_border_box_at_its_offset` and
  `t/2131-jawn-web-a3-five-slices.t`.

- **A3 aspect-ratio landed 2026-12-24:** `src/style.rs` parses `aspect-ratio`
  (`auto`, a positive number or `w / h`); `src/layout.rs` derives an auto
  height from the used width (the border box under `border-box`). Tests: the
  crate's `parses_aspect_ratio_and_auto`,
  `aspect_ratio_derives_height_from_width` and
  `t/2131-jawn-web-a3-five-slices.t`.

- **A3 grid justify-items and justify-self landed 2026-12-24:** `src/style.rs`
  parses `justify-items`, `justify-self` and the `place-items`/`place-self`
  shorthands; `src/layout.rs` aligns grid items horizontally inside their cell
  (`stretch` fills, `start`/`center`/`end` offset, `justify-self` overrides the
  container). Tests: the crate's
  `parses_justify_items_self_and_place_shorthands`,
  `grid_justify_items_and_justify_self_align_items_horizontally` and
  `t/2131-jawn-web-a3-five-slices.t`.

- **A3 relative font-size landed 2026-12-24:** `src/style.rs` resolves
  `font-size` `em`/`rem`, a percentage of the parent scale, `larger`/`smaller`,
  the named sizes and `inherit`; pixels still divide by the 7px glyph height.
  Tests: the crate's `font_size_relative_units_keywords_and_inherit` and
  `t/2131-jawn-web-a3-five-slices.t`.

- **A3 text-overflow ellipsis landed 2026-12-24:** `src/style.rs` adds
  `TextOverflow` (`clip`/`ellipsis`); `src/layout.rs` trims an overflowing line
  to a trailing `…` when the block clips horizontally, keeping the truncated
  runs' style, and leaves `clip` (or an unclipped block) with the full text.
  Tests: the crate's `parses_text_overflow`,
  `text_overflow_ellipsis_truncates_the_line_and_clip_keeps_it` and
  `t/2132-jawn-web-a3-five-slices-2.t`.

- **A3 per-corner border-radius landed 2026-12-24:** `jawn-ui`
  `shape::rounded_rect_corners` and `Node::rounded_corners` paint per-corner
  radii; `src/style.rs` stores `border_radius` as
  `[top-left, top-right, bottom-right, bottom-left]`, parses the 1–4 value
  shorthand and the four longhands; `src/layout.rs` paints border and
  background with each corner's inner radius reduced by its adjacent border.
  Tests: `jawn-ui`'s `rounded_rect_corners_round_each_corner_independently`,
  the crate's `parses_border_radius`,
  `per_corner_border_radius_rounds_each_corner` and
  `t/2132-jawn-web-a3-five-slices-2.t`.

- **A3 separate overflow-x/overflow-y landed 2026-12-24:** `src/style.rs`
  splits `overflow` into `overflow_x`/`overflow_y` (the shorthand sets both,
  the longhands set one); `src/layout.rs` clips per axis, keeps a declared
  height when the y axis clips, paints a vertical scrollbar only for y and a
  horizontal scrollbar for x (`scroll` always, `auto` when children overflow);
  `src/layout_api.rs` reports the pair in `getComputedStyle`. Tests: the
  crate's `parses_overflow`, `overflow_axes_clip_and_scroll_independently` and
  `t/2132-jawn-web-a3-five-slices-2.t`.

- **A3 scroll offsets and scroll metrics landed 2026-12-24:** `src/dom.rs`
  stores per-element `(scrollLeft, scrollTop)` (`scroll_offset`/
  `set_scroll_offset`, invalidating layout) and `to_document` bakes it into the
  snapshot `Element`; `src/layout.rs` shifts a scroll container's clipped
  children by the offset clamped to the scrollable extent, shifts recorded
  child boxes with them, and records `scrollWidth`/`scrollHeight` on
  `ElementBox`; `src/layout_api.rs` adds `scroll_metrics_json` and
  `clamped_scroll`; the DOM shim adds `scrollLeft`, `scrollTop`, `scrollWidth`,
  `scrollHeight`, `scrollTo` and `scrollBy`. Tests: the crate's
  `scroll_offset_shifts_clipped_children_and_clamps`,
  `scroll_offset_is_stored_and_baked_into_layout_snapshots`,
  `scroll_metrics_and_clamping_follow_layout`,
  `bounding_rect_follows_scroll_offset_and_overflow_names_clip`,
  `scroll_host_functions_update_and_clamp_the_dom` and
  `t/2133-jawn-web-a3-scroll.t`.

- **A3 `overflow: clip` and two-value shorthand landed 2026-12-24:**
  `src/style.rs` adds `Overflow::Clip` (clips without becoming a scroll
  container) distinct from `Hidden` (a scroll container with no scrollbar) and
  parses `overflow: <x> <y>`; `src/layout.rs` clips `Clip` axes, ignores
  scroll offsets there, still scrolls `Hidden` programmatically, and
  `src/layout_api.rs` reports `clip`. Tests: the crate's `parses_overflow`,
  `overflow_clip_clips_without_scrolling_and_hidden_scrolls` and
  `t/2133-jawn-web-a3-scroll.t`.

- **A4.3 DOM event fields cross the JS bridge landed 2026-12-24:** the DOM
  shim's `Event` carries `key`, modifier booleans, `inputType`/`data`, pointer
  coordinates/button/buttons, wheel deltas, `pointerId`/`pointerType`/
  `isPrimary`, `relatedTarget` and `submitter`; `dispatch_event_to_js` appends
  those fields to `__jawn_dom_dispatch_js` and
  `__jawn_dom_dispatch_native` parses them back into the Rust `Event`. Tests:
  crate `dom_bindings`/`lib` tests and `t/2129-jawn-web-five-slices-2.t`.
- **A5 CSP script nonces and SHA-256 hashes landed 2026-12-24:**
  `ContentSecurityPolicy::allows_inline_script_with(nonce, code)` accepts
  `'unsafe-inline'`, a matching `'nonce-...'` source or the body's
  `'sha256-...'` hash across every policy; `ScriptSpec` carries the element
  `nonce`, inline scripts are checked per element and external scripts honour
  `script-src` before fetching. Report-only policies remain. Tests: crate
  `csp`/`scripts` tests and `t/2129-jawn-web-five-slices-2.t`.
- **A6 content-process IPC line framing landed 2026-12-24:** `src/ipc.rs`
  defines `IpcMessage` (`hello`, `ready`, `surface`, `frame`, `input`,
  `action`, `crash`, `shutdown`, `ping`, `pong`), compact JSON-line
  `to_line`/`from_line` with escaping, a strict bounded parser
  (`MAX_IPC_LINE_BYTES`, depth cap) and typed `IpcError` values. OS process
  spawn and socket wiring remain. Tests: crate `ipc` tests and
  `t/2129-jawn-web-five-slices-2.t`.
- **A6 permission prompt queue landed 2026-12-24:** `PermissionBroker` gains
  `PermissionPrompt` records, `request_with_prompt` (deduped per origin and
  permission, `prompt_timeout_ms`), `answer_prompt` (stores allow/deny or
  refuses `Prompt`/expired/unknown ids) and `expire_prompts` (timeouts are
  denied for the request without a permanent decision). Tests: crate
  `permissions` tests and `t/2129-jawn-web-five-slices-2.t`.
- **A4.2 house clock and Date shim landed 2026-12-24:** `HouseClock` is
  host-controlled wall time (offset) or a fixed test time with clamping at
  the Unix epoch; `Page` owns one (`set_clock_fixed_ms`/`advance_clock_ms`/
  `clock_now_ms`), `__jawn_clock_now` feeds a `HouseDate` wrapper installed as
  `Date` (with `Date.now`/`parse`/`UTC` and the native prototype), and
  `performance.timeOrigin` uses the house clock. Tests: crate `timers`/`lib`
  tests and `t/2129-jawn-web-five-slices-2.t`.

### A6 next five slices landed 2026-12-24

- **A6 URL site keys and view routing landed 2026-12-24:** `SiteKey::from_url`
  builds canonical origin/profile keys from page URLs (scheme/host lowercased,
  default ports dropped; opaque/malformed URLs refused with
  `ProcessError::InvalidUrl`); `ProcessTable` gains `acquire_url`,
  `bind_view`/`bind_view_url`, `view_process`, `release_view` and `views_for`,
  and releasing a process drops its window bindings. Tests: crate `process`
  tests and `t/2130-jawn-web-a6-slices.t`.
- **A6 content-process IPC line channel landed 2026-12-24:** `IpcChannel<S>`
  frames `IpcMessage` lines over any `Read + Write` stream (Unix socket pair
  or in-memory buffer), bounds reads, maps EOF/IO to typed `IpcError` values,
  and implements `hello`/`accept_handshake` (protocol-version and
  site/profile check) plus `ping`. Tests: crate `ipc` tests and
  `t/2130-jawn-web-a6-slices.t`.
- **A6 sandbox launch specification landed 2026-12-24:** `ProcessLaunch`
  encodes `CONTENT_PROCESS_FLAG`, `--ipc-stdio`, site/profile/sandbox args,
  read/write roots and devices, builds a cleared-environment `Command`, and
  `spawn` pipes stdin/stdout for the IPC channel. Tests: crate `process` tests
  and `t/2130-jawn-web-a6-slices.t`.
- **A6 restart backoff landed 2026-12-24:** `ProcessSupervisor::with_backoff`
  adds exponential restart cooldown capped at `max_backoff_ms`;
  `mark_crashed_at` returns the next allowed restart time, `restart_due`
  checks it, `recover_at` refuses with `ProcessError::RestartCooldown` until
  due, and `last_crash_ms`/`next_restart_ms` expose the timestamps. Tests:
  crate `process` tests and `t/2130-jawn-web-a6-slices.t`.
- **A6 permission host bridge landed 2026-12-24:** `PermissionBroker` shares
  state across clones, adds non-recording `check`, and
  `install_host_functions` registers `__jawn_permission_request`/`_query` plus
  `JAWNOS_PERMISSIONS_SHIM_JS` (`navigator.permissions.query` and
  `jawnosPermissions.request`); `Page` owns a broker, default untrusted policy,
  and `apply_policy` maps trust to the house permission policy. Tests: crate
  `permissions`/`lib` tests and `t/2130-jawn-web-a6-slices.t`.

### A6 second five slices landed 2026-12-24

- **A6 content-process session loop landed 2026-12-24:**
  `src/content_process.rs` adds `ContentProcessSession` (`run` performs the
  `hello`/`ready` handshake then `serve` answers `ping` with `pong`, records
  inbound messages and stops on `shutdown`, `crash` or EOF as a
  `ContentProcessOutcome`). Tests: crate `content_process` tests and
  `t/2135-jawn-web-a6-slices-2.t`.
- **A6 IPC window ownership check landed 2026-12-24:** `IpcMessage::window_id`
  names the window of surface/frame/input/action messages and
  `ProcessTable::check_ipc_sender` refuses an unrouted window
  (`ProcessError::UnroutedWindow`) or one owned by another process
  (`ProcessError::WindowOwnership`), while process-scoped messages pass. Tests:
  crate `ipc`/`process` tests and `t/2135-jawn-web-a6-slices-2.t`.
- **A6 sandbox path policy landed 2026-12-24:** `SandboxProfile` gains
  `allows_read_path`/`allows_write_path` over lexically normalized absolute
  paths (no `.`/`..` escape or non-absolute path) and `validate` enforcing a
  non-empty name, normalized roots and root/device caps. Tests: crate
  `process` tests and `t/2135-jawn-web-a6-slices-2.t`.
- **A6 crash stability and reasons landed 2026-12-24:**
  `ProcessSupervisor::mark_running_at`/`recover_at` track `running_since_ms`,
  `mark_crashed_at_with_reason` stores `last_crash_reason`, and
  `observe_running_at` resets the crash count and backoff after the
  `with_stability` window. Tests: crate `process` tests and
  `t/2135-jawn-web-a6-slices-2.t`.
- **A6 update cadence and rollback landed 2026-12-24:** `src/update.rs` adds
  `EngineVersion`, `UpdateChannel`, `UpdatePolicy` (stable/working intervals
  and rollback budget), and `UpdateCadence` with failure backoff, staging,
  activation and quarantine rollback after repeated startup crashes. Tests:
  crate `update` tests and `t/2135-jawn-web-a6-slices-2.t`.

### A4 five slices landed 2026-12-24

- **A4.1 Subresource Integrity landed 2026-12-24:** `src/scripts.rs` parses a
  script element's `integrity` attribute into `ScriptSpec.integrity` and
  verifies fetched bytes before evaluation through
  `verify_subresource_integrity`/`parse_integrity_metadata` (dependency-free
  SHA-256, SHA-384 and SHA-512, standard or base64url digests, multiple
  tokens, `?options` ignored). A mismatch or a present attribute with no
  supported digest is refused under the `integrity` phase; an empty attribute
  passes. Tests: crate `scripts` tests and
  `t/2132-jawn-web-a4-five-slices.t`.
- **A4.2 frame pacer landed 2026-12-24:** `src/timers.rs` gains `FramePacer`
  (default 16 ms interval, clamped 1–1000 ms) behind `TimerQueue`: queued
  `requestAnimationFrame` callbacks coalesce into one presented frame,
  subsequent frames wait out the interval from the last presentation, hidden
  views keep callbacks queued and an idle or hidden queue has no deadline;
  `next_deadline` includes the paced frame deadline so the host loop wakes for
  it. `Page` exposes `set_frame_interval_ms`/`frame_interval_ms`/
  `presented_frames`/`next_frame_ms`. Tests: crate `timers`/`lib` tests and
  `t/2132-jawn-web-a4-five-slices.t`.
- **A4.3 engine event bridge landed 2026-12-24:** `Dom` records dispatched
  events (`begin_event_trace`/`take_event_trace`) and `events.rs` appends to
  the trace; `dom_bindings::forward_event_to_js` feeds the JS shim
  (`__jawn_dom_dispatch_js`) without re-dispatching to Rust listeners, and
  `Page::forward_dom_events_to_js` wraps an action. Engine-side
  `focus_node`/`blur_active`/`tab_focus_next`/`tab_focus_previous`/
  `key_down_to_js`/`key_up_to_js`/`click_to_js` forward blur/focus/in, key,
  beforeinput/input and click events to JS listeners once and in order. Tests:
  crate `dom_bindings` tests and `t/2132-jawn-web-a4-five-slices.t`.
- **A4.4 DOM node cap landed 2026-12-24:** `src/html.rs` adds
  `parse_with_limit`/`count_nodes`/`truncate_document` (default 100,000
  nodes); `Dom` carries `max_nodes` with `parse_with_limit`, `set_max_nodes`
  (trimming an over-cap document), `try_create_element`/`try_create_text`/
  `try_create_comment` and cap checks on `set_inner_html`,
  `insert_adjacent_html` and `clone_node`; host `createElement`/`createTextNode`/
  `createComment` return the boundary error at the cap. `PagePolicy.max_dom_nodes`
  (first party 200,000, untrusted 20,000) is applied by `Page::apply_policy`.
  Tests: crate `html`/`dom` tests and `t/2132-jawn-web-a4-five-slices.t`.
- **A4.6 jawnjs shim built-ins landed 2026-12-24:** `engine/crates/jawnjs`
  adds `Object.assign`, `String.fromCharCode`, `String.prototype.substring`/
  `charCodeAt`/`lastIndexOf` and `Array.prototype.sort` (default string order
  and a user comparator); every house shim executes on `jawnjs` with its host
  functions installed (DOM shim through `Page::run_page`), and module star
  re-export (`Object.assign(__exports, ...)`) works. Tests: crate `jawnjs`
  tests and `t/2132-jawn-web-a4-five-slices.t`.

### A8 Android host five slices landed 2026-12-24

The A8 Android host is a new workspace crate `engine/crates/jawn-web-android`
(`libjawn_web_android.so`), built by `scripts/build_engine.pl --android` with
the app's NDK r30 (`30.0.16248370`) beside `libjawn_ui.so`. The pure host state
runs on the desktop; only `src/abi.rs` and the `ANativeWindow` target are
compiled for Android.

- **A8 NDK r30 cross-build landed 2026-12-24:** `engine/crates/jawn-web-android`
  is an `rlib` + `cdylib` depending on `jawn-web` (`jawnjs` backend) and
  `jawn-ui` (`android` feature); `scripts/build_engine.pl --android` builds and
  stages `arm64-v8a/libjawn_web_android.so` next to `libjawn_ui.so`. Verified
  with NDK r30: ELF 64-bit AArch64, Android 26, exporting the 16
  `jawn_web_android_*` C ABI symbols (`attach`, `detach`, `resize`,
  `load_html`, `present`, `touch`, the `ime_*` set, `lifecycle`, `set_bridge`,
  `error`). Tests: `cargo test -p jawn-web-android` and
  `t/2133-jawn-web-a8-five-slices.t`.
- **A8 SurfaceView page host landed 2026-12-24:** `src/host.rs`
  `AndroidPageHost` binds a page and its site to one content process
  (`ProcessTable`/`SiteKey`/`ProcessPolicy`), owns the selected JS runtime and
  presents through `FrameTarget` (the `AndroidSurface` `ANativeWindow` target
  on device, `RecordingFrameTarget` in tests). Frames post only when the page
  revision or viewport changed (damage-driven: an idle page posts zero frames;
  a background Activity posts none), and `load_html` rebinds the
  site/process and rebuilds the runtime. Tests: `surface_host_*` and
  `t/2133-jawn-web-a8-five-slices.t`.
- **A8 touch input landed 2026-12-24:** `src/input.rs` `TouchAdapter` decodes
  `MotionEvent` action masks (`from_action_mask`), hit-tests the
  `layout_element_boxes` element-index paths back to live DOM nodes
  (`hit_test`/`node_from_element_path`), dispatches `pointerdown`/`pointermove`
  /`pointerup`/`pointercancel` with pointer type `touch`, focuses focusable
  targets (asking for the soft keyboard on editable controls), and turns an
  on-target release inside `TAP_SLOP_PX` into a `click` with its form default
  action. Tests: `touch_hits_laid_out_elements_focuses_inputs_and_clicks` and
  `t/2133-jawn-web-a8-five-slices.t`.
- **A8 IME, lifecycle and background audio landed 2026-12-24:** `src/ime.rs`
  `ImeBridge` maps `InputConnection` composition begin/update/commit/cancel,
  text/delete/selection and `keydown` keys (`Backspace`, `Delete`, `Enter`,
  `Tab`, arrows, printable text) onto the focused control's DOM editing and
  notifies the JS shim once per edit. `src/lifecycle.rs` `LifecycleController`
  tracks foreground/background/background-audio/stopped/destroyed: pause
  suspends `Page::set_visible` rendering/timers and pauses playing media
  (`MediaHub::pause_all_playing`) unless background audio is enabled, in which
  case audio keeps running while frames/timeouts stop. Tests:
  `ime_composes_commits_edits_and_handles_keys`,
  `lifecycle_suspends_timers_and_background_audio_keeps_audio_running` and
  `t/2133-jawn-web-a8-five-slices.t`.
- **A3/A8 phone soft-keyboard IME run recorded 2026-12-25 (job 00000231):**
  `scripts/jawn_web_measure.pl --peer phone --ime` runs the Android preload
  IME probe (`engine/crates/jawn-web-measure`, `mode: ime`) on the phone
  (SM-S721W): `AndroidPageHost` focuses an input, `ImeBridge` runs
  `BeginComposing`, `UpdateComposing("ka")` and `Commit("か")`, and the record
  reads `ok: true`, `preedit: "ka"`, `value: "か"`,
  `composing_after_commit: false` and JS event counts
  `events: "1,1,1,1,insertCompositionText"`. The run exposed one fix: the
  Android bridge called the raw DOM composition/edit methods and dispatched
  JS events without linking the DOM slot, so JS listeners saw no
  composition/input events; it now uses the `Page::*_to_js` wrappers and the
  new `Page::forward_dispatched_event_to_js` links the slot for touch/form
  clicks and input notifications. Tests:
  `ime_composition_and_input_events_reach_js_listeners`,
  `ime_composes_commits_edits_and_handles_keys`, `ime_probe_passes_on_the_host`
  and `t/2133-jawn-web-a8-five-slices.t`.
- **A8.3 background input-suppression regression landed 2026-12-30 (job 00000941, parent 00000322):**
  `AndroidPageHost::touch` and `AndroidPageHost::ime` drop input while
  `LifecycleEffects::visible` is false; `a83_background_activity_blocks_touch_and_ime_until_resume`
  in `tests/a8_android_five_slices.rs` pins foreground touch/IME composition/commit,
  Pause/BackgroundAudio suppression and Resume. Host verification:
  `cargo test --offline -p jawn-web-android --test a8_android_five_slices` -> 9 passed.
  This does not replace the device window: live touch/HOME/background-audio
  verification remains job 00000797, with the 2026-12-25 phone IME run recorded in
  `docs/engine-a-compatibility.md`.
- **A8 existing JNI bridges landed 2026-12-24:** `src/bridge.rs`
  `BRIDGE_CLASSES` declares the existing `com/jawnos/app/Jawn*` Java bridge
  classes (SMS, contacts, camera, location, audio, phone, storage, network,
  sensors, NFC, speech, scan, VPN, biometric) with method arity and JNI return
  types; `AndroidBridge` validates capability/method/arg count, refuses
  untrusted content, installs the `__jawn_android_bridge` host function and
  `jawnos.android.call(...)` shim for first-party pages, and forwards through
  a `BridgeTransport`. On Android `jawn_web_android_set_bridge` installs the
  app shim's C callback (arguments unit-separator joined). The app half landed
  2026-12-24 in the app repo (build 1549 / 0.118.551, rebuilt as 1550 /
  0.118.552): `JawnWebAndroidJni.cpp` in `libjawnaudio.so` dlopen()s
  `libjawn_web_android.so` and exports `Java_com_jawnos_app_JawnWebEngine_*`,
  `JawnNativeWebActivity` hosts the SurfaceView page view, `JawnWebBridgeHost`
  maps the engine's JNI class names onto the app's existing bridge objects
  (`JawnWebBridges`), and `JawnWebNotifyHost` posts through `JawnNotify`'s
  contract. Tests: `jni_bridge_contract_validates_and_crosses_the_js_shim`,
  `t/2133-jawn-web-a8-five-slices.t` and the app repo's
  `scripts/t/native-web.t` + `JawnWebIntentTest`.

### A6 third five slices landed 2026-12-24

- **A6 content-process argument and sandbox parsing landed 2026-12-24:**
  `src/content_process.rs` adds `ContentProcessConfig` and
  `parse_content_process_args`, turning the launch flags
  (`--content-process`, `--ipc-stdio`, `--site`, `--profile`, `--sandbox`,
  `--no-network`, `--no-route-bridge`, `--read-root`, `--write-root`,
  `--device`) into a `SiteKey` and validated `SandboxProfile`. Tests: crate
  `content_process` tests and `t/2136-jawn-web-a6-slices-3.t`.
- **A6 content-process stdio binary entry landed 2026-12-24:**
  `StdioStream` and `run_content_process_stdio` connect
  `ContentProcessSession` to stdin/stdout, and `src/bin/jawn_web.rs` handles
  `--content-process` before host mode, running the handshake/serve loop and
  exiting cleanly on shutdown (or nonzero on crash/IPC error). Tests: crate
  `content_process` tests, `cargo check --features wayland --bin jawn-web` and
  `t/2136-jawn-web-a6-slices-3.t`.
- **A6 spawned child IPC channel landed 2026-12-24:** `ChildStdio` and
  `SpawnedContentProcess::spawn` wrap a `ProcessLaunch` child's piped
  stdin/stdout in an `IpcChannel` with `accept_handshake`, `send`, `recv`,
  `shutdown`, `try_wait`, `wait` and `kill`. Tests: crate `content_process`
  tests and `t/2136-jawn-web-a6-slices-3.t`.
- **A6 process host coordinator landed 2026-12-24:** `ProcessHost` combines
  `ProcessPolicy`, `ProcessTable` and `ProcessSupervisor` for `open_view`,
  `close_view`, `route_message`, `process_crashed`, `restart_due`,
  `observe_running` and `release_process`, releasing a process whose restart
  budget is spent. Tests: crate `process` tests and
  `t/2136-jawn-web-a6-slices-3.t`.
- **A6 permission prompt pump landed 2026-12-24:** `PermissionBroker::expire_prompts`
  records a denied request for each timed-out prompt without a permanent
  decision, and `Page::expire_permission_prompts` /
  `Page::answer_permission_prompt` run expiry and answers on the house clock.
  Tests: crate `permissions`/`lib` tests and `t/2136-jawn-web-a6-slices-3.t`.

### A9/A7/A5/A4 next five slices landed 2026-12-24

- **A9 accessibility keyboard focus navigation landed 2026-12-24:**
  `engine/crates/jawn-web-a11y/src/accessibility.rs` adds `focusable`/`tab_index`
  to `AccessibilityNode`, `focusable_nodes()` in tab order (positive tabindex
  first, hidden/disabled/tabindex<0 excluded), `next_focusable(current,
  forward)` wrapping, `focused_node()`, and `focus_accessibility_node`/
  `activate_accessibility_node` (default `click` action, refused for disabled
  or unreachable nodes). Tests:
  `focus_navigation_follows_tab_order_and_skips_hidden_and_disabled`,
  `accessibility_activation_clicks_controls_and_refuses_disabled` and
  `t/2134-jawn-web-five-slices-3.t`.
- **A7 audio scheduled automation landed 2026-12-24:** `audio.rs` adds
  `AutomationEvent`/`Automation` and `AudioContext::set_value_at_time`,
  `linear_ramp_to_value_at_time`, `exponential_ramp_to_value_at_time`,
  `set_target_at_time`, `cancel_scheduled_values` and `parameter_value_at`
  over oscillator frequency and gain, evaluated per sample by `render`;
  `__jawn_audio_*` host functions and the `jawnosWebAudio` shim expose them.
  Tests: `scheduled_automation_ramps_targets_and_cancels`,
  `automation_host_functions_and_shim_cross_the_seam` and
  `t/2134-jawn-web-five-slices-3.t`.
- **A5 custom root store landed 2026-12-24:** `trust.rs` adds `RootStore` and
  `RootError` (PEM `CERTIFICATE` blocks or DER, `replace_system_roots` to drop
  platform roots) and `TrustPolicy` stores them;
  `NativeTlsTransport::with_root_store`/`with_root_pem` and
  `Network::with_native_tls_root_store`/`with_native_tls_root_pem` install them
  in the native-tls connector (`disable_built_in_roots` when replacing).
  Tests: `root_store_parses_pem_blocks_and_reports_errors`,
  `trust_policy_carries_root_store_entries`, the native-tls transport test and
  `t/2134-jawn-web-five-slices-3.t`.
- **A7 canvas gradients and clipping landed 2026-12-24:** `canvas.rs` adds
  `Gradient`/`GradientKind`/`GradientStop`, `set_fill_gradient`,
  `fill_rect_paint`/`fill_polygon_paint`, a rectangular `clip()`/`clip_rect`
  region saved and restored with the state stack, and
  `__jawn_canvas_*`/`jawnosCanvas` shim support for
  `createLinearGradient`/`createRadialGradient`/`addColorStop`/`clip`. Tests:
  `canvas_gradients_paint_stops_and_radial_rings`,
  `canvas_clip_bounds_paths_and_restores`,
  `canvas_gradient_and_clip_host_functions_cross_the_seam` and
  `t/2134-jawn-web-five-slices-3.t`.
- **A4.1 module live bindings landed 2026-12-24:** `modules.rs` turns exports
  into `Object.defineProperty` getters, rewrites imported bindings to registry
  reads (`__jawn_module(spec).name`, specifiers resolved through
  `__JAWN_DEPS__`), forwards `export *` live getters and keeps strings,
  comments, member access and object keys intact, so an exporting module's
  later reassignment is visible to importers. Tests:
  `exports_are_live_getters_and_imports_read_through_the_registry`,
  `imported_bindings_keep_strings_comments_and_member_access_intact`,
  `live_bindings_reflect_mutation_under_jawnjs` (feature `jawnjs`) and
  `t/2134-jawn-web-five-slices-3.t`.

### A6 fourth five slices landed 2026-12-24

- **A6 sandbox limits and isolation model landed 2026-12-24:**
  `SandboxProfile` gains `SandboxLimits` (memory/open-files/CPU/file-size
  ceilings, `content_process()` defaults 512 MiB/256/60 s/64 MiB, non-zero
  validation) and `SandboxIsolation` (user/pid/mount namespaces and
  no-new-privs); `ProcessLaunch` emits `--limit-memory`,
  `--limit-open-files`, `--limit-cpu-ms`, `--limit-file-size`,
  `--unshare-user`, `--unshare-pid`, `--unshare-mount`, `--unshare-net` and
  `--no-new-privs`. Tests: crate `process` tests and
  `t/2137-jawn-web-a6-slices-4.t`.
- **A6 content-process sandbox argument round-trip landed 2026-12-24:**
  `parse_content_process_args` parses the limit and isolation flags into the
  config's `SandboxProfile` (session round-trips it from a `ProcessLaunch`),
  and `ContentProcessConfig::enforce_sandbox` validates and applies it before
  the session; the binary calls it in content-process mode. Tests: crate
  `content_process` tests and `t/2137-jawn-web-a6-slices-4.t`.
- **A6 OS resource limit and no-new-privs enforcement landed 2026-12-24:**
  `ProcessLaunch::spawn` applies `getrlimit`/`setrlimit` (RLIMIT_AS, NOFILE,
  CPU, FSIZE) and `prctl(PR_SET_NO_NEW_PRIVS)` in the child before exec on
  Unix, and `enforce_sandbox_in_process` is the guest-side path; `libc` is a
  Unix dependency of the crate. Tests: crate `process` tests (a Linux shell
  checks `ulimit` and `NoNewPrivs`) and `t/2137-jawn-web-a6-slices-4.t`.
- **A6 guest sandbox audit landed 2026-12-24:** `src/sandbox.rs` adds
  `SandboxAudit` with `allow_read`/`allow_write`/`allow_device`/
  `allow_network`/`allow_route_bridge` checks, typed `SandboxAction`/
  `SandboxViolation` records and a bounded violation log. Tests: crate
  `sandbox` tests and `t/2137-jawn-web-a6-slices-4.t`.
- **A6 process host launch and spawn landed 2026-12-24:**
  `ProcessHost::launch_plan` builds and validates the content-process launch
  for a process, and `ProcessHost::spawn_launch` checks the site matches,
  spawns through `SpawnedContentProcess`, completes the handshake and marks
  the process running; new `SandboxEnforcement`/`LaunchFailed` errors carry
  refusals. Tests: crate `process` tests and
  `t/2137-jawn-web-a6-slices-4.t`.

### A6 fifth five slices landed 2026-12-24

- **A6 cross-site navigation and process switch landed 2026-12-24:**
  `ProcessTable::navigate_view` routes a window to a new site, releases a
  former process that loses its last view (freeing a slot at the process cap
  first), and reports `ViewNavigation` (`previous`, `process`, `switched`,
  `released`); `ProcessHost::navigate_view` starts and supervises the new
  process, terminates the released one and exposes `view_process`. Tests:
  crate `process` tests and `t/2138-jawn-web-a6-slices-5.t`.
- **A6 content-process surface and input frames landed 2026-12-24:**
  `ContentProcessSession` records host `surface` configurations as
  `SurfaceInfo`, counts `input`/`action` messages, and answers surface, input
  and action messages with per-window numbered `frame` replies
  (`surfaces`/`surface`/`inputs`/`actions`/`frame_sequence` accessors). Tests:
  crate `content_process` tests and `t/2138-jawn-web-a6-slices-5.t`.
- **A6 child health polling and exit crashes landed 2026-12-24:**
  `ProcessHost::check_child` polls a `SpawnedContentProcess`, advances the
  stability window while it runs, and records an exited child as a crash with
  the exit code/signal reason and next restart time (`ChildHealth`); wait
  failures surface as `ProcessError::WaitFailed`. Tests: crate `process` tests
  and `t/2138-jawn-web-a6-slices-5.t`.
- **A6 sandbox audit host bridge landed 2026-12-24:** `SandboxBridge` shares
  one `SandboxAudit` and violation log across clones, registers
  `__jawn_sandbox_*` host functions and `JAWNOS_SANDBOX_SHIM_JS`
  (`jawnosSandbox.canRead`/`canWrite`/`canUseDevice`/`canNetwork`/
  `canRouteBridge`), and `Page` owns a bridge (default untrusted, updated by
  `apply_policy`/`set_sandbox_profile`) with `sandbox_violations` and
  `take_sandbox_violations`. Tests: crate `sandbox`/`lib` tests and
  `t/2138-jawn-web-a6-slices-5.t`.
- **A6 update manifest staging and digest checks landed 2026-12-24:**
  `UpdateManifest` parses and validates the one-line feed record (`version`,
  `channel`, 64-hex `sha256`, `artifact`, optional positive `size`),
  `to_line` round-trips it and `verify_artifact` checks the digest/size;
  `UpdateCadence::record_manifest` stages only a matching-channel, newer,
  non-quarantined manifest and exposes it through `staged_manifest`/
  `take_staged_manifest`, clearing it on `activate`, rollback and bare stages.
  Tests: crate `update` tests and `t/2138-jawn-web-a6-slices-5.t`.

### A4 next five slices landed 2026-12-24

- **A4.1 module namespace re-export landed 2026-12-24:** `src/modules.rs`
  lowers `export * as ns from "m"` to a live
  `Object.defineProperty(__exports, "ns", { get: ... })` namespace getter
  while bare `export * from` still forwards non-default exports; a malformed
  namespace name is refused. Tests:
  `namespace_re_export_keeps_the_namespace_object_live`,
  `namespace_re_export_parses_and_collects_its_dependency` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.1 `<noscript>` raw text landed 2026-12-24:** `src/html.rs` parses
  `<noscript>` as raw text while scripting is enabled (the engine always runs
  scripts), so markup and `<script>` inside it stay inert text instead of
  becoming live elements or collected scripts. Tests:
  `noscript_is_raw_text_when_scripting_is_enabled`,
  `noscript_markup_is_inert_raw_text` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.3 pointer, touch, wheel and IME event bridge landed 2026-12-24:**
  `src/events.rs` adds `pointer_event`/`pointer_down`/`pointer_move`/
  `pointer_up`/`pointer_cancel`, `touch_start`/`move`/`end`/`cancel` and
  `wheel`; `src/dom_bindings.rs` adds the matching `Page` `*_to_js` entry
  points plus `composition_start/update/commit/cancel_to_js`,
  `insert_text_to_js`, `delete_backward_to_js` and `delete_forward_to_js`, all
  forwarding through `forward_dom_events_to_js` so JS listeners see the engine
  events once. Tests:
  `engine_pointer_touch_wheel_and_ime_events_reach_js_listeners` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.4 storage eviction landed 2026-12-24:** `StoragePolicy` gains
  `evict_on_quota` (`house()`/`ephemeral()` on, `permissive()`/`strict()` off,
  `with_eviction(bool)`); `Storage` tracks last use per `(origin, area, key)`
  and evicts least-recently-used entries in the same origin/area to admit a
  write, refusing an item larger than the whole quota without wiping the area.
  Tests:
  `storage_evicts_the_least_recently_used_entry_under_the_house_policy`,
  `house_storage_evicts_least_recently_used_and_can_refuse` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.5 DOM host re-entrancy guard landed 2026-12-24:** `dom_host!` and the
  direct `__jawn_dom_location`/`__jawn_dom_inline_handlers_allowed`/
  `__jawn_dom_environment`/`__jawn_console` registrations now enter
  `hardening::with_host_boundary`, so every DOM host callback is capped at
  `MAX_HOST_REENTRANCY_DEPTH` nested calls and refuses with a boundary error
  instead of re-entering the engine unbounded. Tests:
  `dom_host_functions_refuse_reentrant_calls_past_the_depth_cap`,
  `host_boundary_refuses_deep_reentrancy_and_recovers` and
  `t/2144-jawn-web-a4-five-slices-2.t`.

### A3/A4/A5/A7 next five slices landed 2026-12-24

- **A4.6 jawnjs `switch` statement landed 2026-12-24:** the lexer tokenizes
  `switch`/`case`/`default`, `ast.rs` adds `SwitchCase` and `Stmt::Switch`,
  the parser builds case/default arms with fall-through statement lists and
  `runtime.rs` evaluates the discriminant with strict equality, starts at the
  first matching case or `default`, falls through until `break`, and leaves
  state unchanged when nothing matches. Tests:
  `switch_matches_cases_falls_through_and_runs_default` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A4.6 jawnjs `for...in`/`for...of` loops landed 2026-12-24:**
  `ForEachKind`, `Stmt::ForEach` and `try_parse_for_each` recognize
  `for (var k in obj)`, bare `for (k in obj)` and contextual `of`; the runtime
  walks own enumerable keys (`for_each_keys`) for `in` and array, string, Set
  and Map entries (`for_each_values`) for `of`, honouring `break`/`continue`.
  Tests: `for_in_and_for_of_iterate_keys_and_values` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A7 canvas 2D text (`fillText`/`measureText`) landed 2026-12-24:**
  `Canvas` implements the `jawn-ui` `RenderTarget` and `Canvas2D` gains
  `font`/`textAlign`/`textBaseline`, `measure_text` and `fill_text` over the
  house bitmap text (with `save`/`restore` carrying the text state);
  `__jawn_canvas_font`/`_text_align`/`_text_baseline`/`_fill_text`/
  `_measure_text` and the `jawnosCanvas` shim expose `fillText` and a
  `measureText()` width. Tests: `canvas_text_draws_glyphs_measures_and_aligns`,
  `canvas_text_host_functions_cross_the_seam` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A5 web encodings (`atob`/`btoa`, `TextEncoder`/`TextDecoder`) landed 2026-12-24:**
  `src/encoding.rs` adds a dependency-free base64 codec,
  binary-string `btoa`/`atob`, UTF-8 `text_encode` and label-aware
  `text_decode` (UTF-8 and Latin-1/ASCII), host functions and the
  `ENCODING_SHIM_JS` globals; `Page::install_encoding_host_functions` installs
  them on the full page and script paths. Tests:
  `base64_roundtrips_padding_and_whitespace`,
  `btoa_and_atob_carry_binary_strings`,
  `text_encoder_and_decoder_cover_utf8_and_latin1`,
  `encoding_host_functions_and_shim_cross_the_seam` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A3 CSS `hsl()`/`hsla()` and full named colours landed 2026-12-24:**
  `style.rs` `parse_color` converts HSL/HSLA (degrees, `deg`/`turn`/`grad`/
  `rad`, percentages, alpha numbers/percent, slash separators) and resolves
  the complete CSS named colour table (including `rebeccapurple` and both
  gray/grey spellings). Tests: `parses_hsl_and_full_named_colors` and
  `t/2143-jawn-web-five-slices-4.t`.
### A7 five slices landed 2026-12-24

- **A7 image decode landed 2026-12-24:** `src/image_decode.rs` adds a
  dependency-free `ImageFormat`/`decode_image`/`decode_data_url` path: PNG
  (8-bit grayscale/RGB/palette/gray-alpha/RGBA, non-interlaced) with its own
  stored/fixed/dynamic Huffman inflater, the five row filters, palette/tRNS
  and Adler-32 check, plus uncompressed 24/32-bit BMP; dimensions and decoded
  pixels are capped (`MAX_IMAGE_DIMENSION`, `MAX_IMAGE_PIXELS`) and
  `data:image/...;base64,...` URLs decode into `jawn-ui::ImageData`. Tests:
  `png_decodes_rgba_with_sub_and_up_filters`,
  `png_decodes_palette_and_paeth_rows`,
  `png_decodes_fixed_huffman_deflate_stream`,
  `bmp_decodes_bottom_up_and_top_down_24_bit`,
  `data_url_decodes_png_and_rejects_bad_input`,
  `image_dimension_and_corrupt_stream_caps_are_enforced` and
  `t/2138-jawn-web-a7-five-slices.t`.
- **A7 createImageBitmap landed 2026-12-25 (job 00000222):** `image_decode.rs`
  adds the `createImageBitmap` shim (data URL, existing `Image`, and Blob
  `arrayBuffer`), resolving to a bitmap drawable through `ctx.drawImage`; the
  PNG inflate and GIF LZW decoders were already in. WebP decode remains tracked as
  a follow-up. Tests: crate `image_decode` tests and
  `engine/crates/jawn-web/tests/raster_image.rs`.
- **A7 WebP VP8L decode landed 2026-12-25 (job 00000301):** `image_decode.rs`
  adds `ImageFormat::WebP` (RIFF/WEBP detection and `image/webp`) and a
  dependency-free VP8L reader: RIFF/VP8L chunk parsing, the 5-byte width/height/
  alpha/version header, simple and normal Huffman code tables and literal pixel
  reconstruction into `jawn_ui::ImageData`; a known-vector 4x4 lossless WebP
  (validated with ImageMagick) decodes through `decode_image` and
  `decode_data_url`. VP8L transforms, color cache, meta Huffman and LZ77/cache
  codes, and lossy VP8 chunks return explicit unsupported errors. Tests:
  `webp_vp8l_known_vector_decodes_and_rejects_corrupt_or_lossy`.
- **A7 canvas 2D breadth landed 2026-12-25 (job 00000217):** `canvas.rs` adds
  `CompositeOp` with Porter-Duff and separable/non-separable blend modes
  (`globalCompositeOperation`, applied in `Canvas::blend_pixel`), line
  cap/join/miterLimit state and round/square cap and round join strokes,
  shadowBlur/shadowColor/shadowOffsetX/Y with painted shadows, `roundRect`, and
  `createPattern` over a source canvas snapshot with repeat/repeat-x/repeat-y/
  no-repeat; gradient/pattern fills and clip stay intact and save/restore
  covers all new state. Host functions and the JS shim expose every property,
  roundRect and createPattern. Tests:
  `canvas_composite_modes_change_the_blended_pixel`,
  `canvas_line_cap_join_miter_and_shadow_state`,
  `canvas_shadow_paints_offset_and_blurred_shadows`,
  `canvas_round_rect_clips_the_corners`,
  `canvas_create_pattern_tiles_from_a_canvas` and
  `canvas_breadth_host_functions_cross_the_runtime_seam`.
- **Canvas 2D draw path fast path landed 2026-12-30 (job 00000967):** `Canvas2D::draw_canvas` now clips the destination once and writes the pixels straight into the buffer instead of calling `fill_rect(1, 1)` per pixel, and `composite_pixel` returns an opaque `SourceOver` source without the blend math — the Manager screensaver blits ~100 scaled sprites and full-screen fills per frame (`public/js/screensaver.js:1174 draw3D`), which measured ~145–152 ms/frame on the page worker. Tests: `composite_pixel_opaque_source_over_copies_without_blending`, `draw_canvas_respects_the_clip_and_leaves_outside_pixels_untouched`, `t/2299-jawn-web-perf-screensaver-draw.t`. Details: `docs/engine-a-compatibility.md`.
- **A7 breadth closeout landed 2026-12-25 (job 00000234):** all open A7 breadth
  slices 00000217-00000223 are closed: 218 WebAudio, 219 media, 220 RTC, 221
  WebGL and 223 compatibility harness landed in v0.1.7379; 222 image decode and
  createImageBitmap, 217 canvas 2D breadth and its 00000301 WebP follow-up
  landed 2026-12-25. No open A7 breadth remainder.
- **A7 WebGL shim core landed 2026-12-24:** `src/webgl.rs` adds
  `WebGlHub`/`WebGlContext` with shader/program objects (attribute and uniform
  locations parsed from source), vertex buffers/attributes, a colour uniform,
  `clear`/`clearColor`/`viewport`/`enable`/`disable`, `readPixels`, and a
  software `drawArrays` triangle rasterizer (`TRIANGLES`/`TRIANGLE_STRIP`/
  `TRIANGLE_FAN`, interpolated colour attributes) into the shared `Canvas`
  pixels; `scene_node`/`present` reuse the Canvas 2D scene path. Host
  functions `__jawn_webgl_*` and `JAWNOS_WEBGL_SHIM_JS` expose the context,
  install `WebGLRenderingContext` and let canvas `getContext("webgl")` answer
  the non-DOS 3D previews; `Page` owns `webgl` and installs it in the script
  runners. Tests: `webgl_context_clears_and_rasterizes_a_triangle`,
  `webgl_shader_program_buffers_and_errors`,
  `webgl_host_functions_and_shim_cross_the_seam` and
  `t/2138-jawn-web-a7-five-slices.t`.
- **A7 WebAudio filter and delay nodes landed 2026-12-24:** `src/audio.rs`
  adds `FilterKind` (`lowpass`/`highpass`/`bandpass`), a direct-form-II
  transposed `BiquadFilter` node and a bounded fractional `Delay` node with
  `create_biquad_filter`/`create_delay` and type/frequency/Q/delay-time
  setters; host functions `__jawn_audio_create_filter`/
  `__jawn_audio_filter_*`/`__jawn_audio_create_delay`/`__jawn_audio_delay_time`
  and the `jawnosWebAudio` shim (`createBiquadFilter`, `createDelay`) expose
  them. Tests: `audio_biquad_filter_shapes_low_and_high_frequencies`,
  `audio_delay_node_shifts_samples_and_clamps_time`,
  `audio_filter_and_delay_host_functions_cross_the_seam` and
  `t/2138-jawn-web-a7-five-slices.t`.
- **A7 media text tracks landed 2026-12-24:** `src/media.rs` adds
  `TextTrackKind`/`TextTrackMode`/`TextTrackCue`/`TextTrack` to
  `MediaElement` with `add_text_track`, `add_cue`, `set_text_track_mode`,
  `remove_cue` and `active_cues` (disabled tracks excluded, time-window
  match), host functions `__jawn_media_add_track`/`add_cue`/`track_mode`/
  `active_cues`/`tracks`, and `addTextTrack`/`activeTextCues` in the media
  shim. Tests: `media_text_tracks_and_cues_activate_by_time`,
  `media_text_track_host_functions_cross_the_seam` and
  `t/2138-jawn-web-a7-five-slices.t`.
- **A7 RTC data-channel inbox and capture frames landed 2026-12-24:**
  `src/rtc.rs` adds a per-channel receive queue (`receive_data_channel`,
  `take_data_channel_messages`, `buffered_amount`, `channel_state`), a
  deterministic `CaptureFrame` RGBA seam for video tracks (`capture_frame`,
  `MAX_CAPTURE_FRAME_PIXELS`) and track enabled/muted setters; host functions
  `__jawn_rtc_receive_data`/`take_messages`/`channel_state`/
  `capture_frame`/`track_enabled`/`track_muted` and shim
  `dispatchMessages`/`getFrame`/`bufferedAmount` expose them. Tests:
  `rtc_data_channel_receive_queue_and_buffered_amount`,
  `rtc_capture_frame_seam_produces_rgba_frames`,
  `rtc_data_and_capture_frame_host_functions_cross_the_seam` and
  `t/2138-jawn-web-a7-five-slices.t`.

### A6 sixth five slices landed 2026-12-24

- **A6 crash relaunch landed 2026-12-24:** `ProcessHost::relaunch_crashed`
  relaunches a crashed content process after its backoff cooldown, refuses
  before the cooldown (`RestartCooldown`) or once the budget is spent
  (`RestartLimitReached`) or when the process is not crashed, builds a fresh
  launch plan from the program and completes the handshake before marking it
  running. Tests: crate `process` tests and `t/2139-jawn-web-a6-slices-6.t`.
- **A6 isolated-origin process isolation landed 2026-12-24:**
  `ProcessPolicy::isolated_origins` lists origins that always get their own
  content process even in shared mode, with `isolate_origin`
  (case-insensitive dedupe) and `is_isolated_origin`; `ProcessTable::key_for`
  keeps a pinned origin's key separate from the shared `*` process. Tests:
  crate `process` tests and `t/2139-jawn-web-a6-slices-6.t`.
- **A6 content-process navigation and rendering landed 2026-12-24:**
  `IpcMessage::Navigate { window_id, url, html }` carries a document over the
  line protocol with escaping; `ContentProcessSession` parses it with `Page`,
  lays out and paints a frame at the window surface size (default 480x320),
  records the document URL, node count and non-white pixel count
  (`document_url`/`document_metrics`) and replies with a numbered frame.
  Tests: crate `ipc`/`content_process` tests and
  `t/2139-jawn-web-a6-slices-6.t`.
- **A6 permission decision persistence landed 2026-12-24:**
  `PermissionBroker::export_decisions` writes sorted `origin permission
  decision` lines and `import_decisions` parses them atomically (comments and
  blank lines ignored; malformed, unknown or `prompt` lines refuse with
  `PermissionError::InvalidStoredDecision` without changing state). Tests:
  crate `permissions` tests and `t/2139-jawn-web-a6-slices-6.t`.
- **A6 update state persistence landed 2026-12-24:** `UpdateCadence::to_record`
  and `from_record` round-trip the current, staged and previous versions, the
  staged manifest, the quarantine set, last check time, failure streak and
  startup crash count across restarts; `UpdateError::InvalidState` names bad
  records and mismatched staged manifests. Tests: crate `update` tests and
  `t/2139-jawn-web-a6-slices-6.t`.
### A3/A9/A5/A2 next five slices landed 2026-12-24

- **A9 AT-SPI and Android accessibility bridge landed 2026-12-24:**
  `src/accessibility.rs` adds `Role::atspi_role_name`/`atspi_interfaces`/
  `android_class_name` and `AccessibilityNode::atspi_snapshot_json`/
  `android_snapshot_json` (stable handles, role names, interfaces, state
  names, widget classes and Android `AccessibilityNodeInfo` properties) for
  the Linux AT-SPI and Android accessibility host shells. Tests:
  `atspi_roles_and_interfaces_cover_the_tree`,
  `atspi_snapshot_serializes_roles_states_and_children`,
  `android_snapshot_maps_widgets_and_properties` and
  `t/2145-jawn-web-next-five.t`.
- **A5 IndexedDB secondary indexes and key ranges landed 2026-12-24:**
  `src/indexeddb.rs` adds `IndexSpec`/`KeyRange`, `create_index`/
  `delete_index`/`index_specs`/`index_entries`/`index_keys`/`index_get`/
  `index_count`, unique-index enforcement on `add`/`put`, JSON key-path
  extraction (dot paths), index persistence (JWIDB2 file format, reading
  JWIDB1 files), `__jawn_idb_create_index`/`index_specs`/`index_entries`/
  `index_get`/`index_count` host functions and `IDBKeyRange`, `createIndex`
  and `index(name).get/getAll/getAllKeys/count` shim support. Tests:
  `indexeddb_secondary_indexes_query_and_enforce_uniqueness`,
  `indexeddb_indexes_persist_and_host_functions_cross_the_seam` and
  `t/2145-jawn-web-next-five.t`.
- **A5 WebAuthn attestation object and packed self-attestation landed
  2026-12-24:** `src/webauthn.rs` adds a bounded CBOR decoder,
  `parse_attestation_object`/`parse_authenticator_data` (`AuthenticatorData`
  rpIdHash/flags/signCount/AAGUID/credential id/COSE key/extensions),
  `AttestationObject` (`verify_none`, `verify_packed_self`), DER signature and
  COSE EC2 P-256 key parsing, and a dependency-free ES256 (ECDSA P-256 +
  SHA-256) verifier validated against the RFC 6979 vector. Tests:
  `es256_verifies_the_rfc6979_vector_and_rejects_tampering`,
  `attestation_object_parses_auth_data_and_packed_statement`,
  `packed_self_attestation_verifies_the_signature_over_auth_data` and
  `t/2145-jawn-web-next-five.t`.
- **A3 nested positioned ancestors and inline relative offsets landed
  2026-12-24:** `src/layout.rs` threads the nearest positioned ancestor's
  content box (`PositionedBlock`) so absolute descendants resolve against it
  (not a static intermediate block), keeps the static-position fallback for
  un-inset boxes, isolates local inline-block layout, and applies relative
  `top`/`left`/`right`/`bottom` offsets to inline spans, their text and
  decorations, span boxes and inline atoms. Tests:
  `nested_positioned_ancestor_is_the_absolute_containing_block`,
  `inline_relative_offset_shifts_text_without_moving_the_line` and
  `t/2145-jawn-web-next-five.t`.
- **A2/A3 CSS :has(), :focus-within, :focus-visible and :placeholder-shown
  landed 2026-12-24:** `src/css.rs` adds the pseudo-classes
  (`:has(<compound>[, ...])` and `:has(> <compound>)` direct-child form,
  specificity like `:is`), matching against the parsed tree and the live DOM
  (descendant walks, active element/ancestor walk, placeholder-shown state);
  `src/dom.rs` implements the live-DOM target checks. Tests:
  `parses_and_matches_has_focus_within_and_placeholder_shown`,
  `focus_within_and_has_follow_the_live_dom` and
  `t/2145-jawn-web-next-five.t`.

### A6 seventh five slices landed 2026-12-24

- **A6 host IPC intake landed 2026-12-24:** `ProcessHost::ingest_message`
  enforces window ownership, answers `ping` with a `Pong` reply, validates and
  records `crash` notices (a mismatched claimed process id is
  `ProcessError::CrashSenderMismatch`) through the supervisor, and releases a
  cleanly shut-down process, returning `HostMessageOutcome`. Tests: crate
  `process` tests and `t/2152-jawn-web-a6-slices-7.t`.
- **A6 crash reports and due restarts landed 2026-12-24:**
  `ProcessHost::crash_reports` returns `ProcessCrashReport` records (site,
  sandbox, views, state, crashes, last crash time/reason, next restart and
  running-since) and `due_restarts` lists crashed processes whose backoff has
  elapsed. Tests: crate `process` tests and `t/2152-jawn-web-a6-slices-7.t`.
- **A6 trusted-origin sandbox profiles landed 2026-12-24:**
  `ProcessPolicy::trusted_origins` with `trust_origin`/`is_trusted_origin` and
  `sandbox_for_origin` give trusted origins the first-party sandbox and a
  dedicated process key even in shared mode, so house capabilities are never
  shared with untrusted pages. Tests: crate `process` tests and
  `t/2152-jawn-web-a6-slices-7.t`.
- **A6 idle process reaping landed 2026-12-24:**
  `ProcessHost::close_view_if_idle` closes a view and releases/terminates its
  process when that was its last view, and `reap_idle_processes` releases
  every unviewed process. Tests: crate `process` tests and
  `t/2152-jawn-web-a6-slices-7.t`.
- **A6 content-process document text and site guard landed 2026-12-24:**
  `ContentProcessSession` records collapsed document text (`document_text`)
  and refuses a cross-site `Navigate` URL with a `Crash` reply
  (`refused_navigations`) while same-site and relative URLs load. Tests: crate
  `content_process` tests and `t/2152-jawn-web-a6-slices-7.t`.
### A4 error, rejection, caps, timer boundary and Promise slices landed 2026-12-24

- **A4.0 `JsError` name/stack landed 2026-12-24:** `src/runtime.rs` extends
  `JsError` with `name`, `message`, `stack`, typed constructors
  (`type_error`, `range_error`, `reference_error`, `syntax_error`,
  `with_name`, `with_stack`, `is_named`) and Display (`Name: message`);
  `jawnjs` mirrors the fields and its `thrown_error` extracts
  `name`/`message`/`stack` from a thrown error object, and `jawnjs_backend`
  preserves them across the seam. Tests:
  `js_error_constructors_carry_name_message_and_stack`,
  `thrown_errors_carry_name_message_and_stack`,
  `jawnjs_reports_unhandled_rejections_and_maps_errors` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.2 automatic unhandled-rejection tracking landed 2026-12-24:** `jawnjs`
  marks a promise handled when `then`/`catch`/`finally` attaches, settles
  derived promises through chained reactions and collects rejected promises
  without handlers once per rejection (`take_unhandled_rejections`/
  `unhandled_rejection_count`); `JawnJsRuntime::drain_jobs` reports each
  through the page's `__jawn_report_rejection` shim so
  `onunhandledrejection`, the `RejectionLog` and the house console receive it.
  Tests: `unhandled_rejections_are_tracked_once_and_handled_ones_are_not`,
  `jawnjs_reports_unhandled_rejections_and_maps_errors` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.4 WebSocket frame and message caps landed 2026-12-24:**
  `src/websocket.rs` adds `MAX_FRAME_PAYLOAD_BYTES` (8 MiB) and
  `MAX_MESSAGE_BYTES` (16 MiB); `decode_frame` refuses an oversized payload
  before allocating and `MessageAssembler` enforces a per-assembler limit
  (`with_limit`/`max_message_bytes`) over fragmented messages, clearing
  partial state on refusal. Tests:
  `decode_frame_refuses_payloads_over_the_frame_cap`,
  `message_assembler_refuses_messages_over_its_limit`,
  `websocket_caps_refuse_oversized_frames_and_messages` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.5 timer and clock host boundary landed 2026-12-24:** `src/timers.rs`
  wraps `__jawn_timer_set`/`_clear`, `__jawn_raf_request`/`_cancel`,
  `__jawn_clock_now` and `__jawn_perf_now`/`_origin` in
  `hardening::with_host_boundary`, enforcing arity, finite numbers and the
  shared re-entrancy depth cap. Tests:
  `timer_host_functions_validate_arguments_and_reentrancy_at_the_boundary`,
  `timer_host_functions_enforce_the_boundary` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.6 jawnjs Promise constructor, chaining and combinators landed
  2026-12-24:** `jawnjs` makes `Promise` a constructor (`new Promise(executor)`),
  links promises to `Promise.prototype` (`then`/`catch`/`finally`), settles
  derived promises through chained reactions, and adds `Promise.all`/`race`/
  `allSettled` over arrays, strings and `Map`/`Set`. Tests:
  `promise_constructor_chains_and_combinators`,
  `jawnjs_promise_constructor_and_combinators_cross_the_seam` and
  `t/2147-jawn-web-a4-five-slices-3.t`.

### A4/A7 next five slices landed 2026-12-24

- **A4.6 jawnjs arrow functions landed 2026-12-24:** `Expr::Arrow` with an
  expression or block body parses as `x => ...`, `(a, b) => ...` and
  `() => ...` (lookahead distinguishes arrow parameters from parenthesized
  expressions); `UserFn` carries `arrow` so arrows keep the defining
  environment's `this` and `arguments` bindings. Tests:
  `arrow_functions_parse_expressions_blocks_and_lexical_this` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A4.6 jawnjs destructuring landed 2026-12-24:** `Pattern` parses array and
  object binding patterns (nested, with `{ key: local }` aliases) for
  `var`/`let`/`const` declarations and `for...in`/`for...of` loop targets, and
  `bind_pattern` binds array elements, object properties and loop values
  recursively. Tests: `destructuring_binds_arrays_objects_and_loop_targets` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A4.6 jawnjs spread expansion landed 2026-12-24:** `Expr::Spread` and
  `ObjectEntry::Spread` expand iterable values in call arguments and array
  literals and copy own enumerable properties (invoking getters) in object
  literals. Tests: `spread_expands_call_args_arrays_and_objects` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A7 canvas image data (`getImageData`/`putImageData`) landed 2026-12-24:**
  `Canvas::image_region`/`put_image_region`, `Canvas2D::get_image_data`/
  `put_image_data` (regions outside the canvas are transparent; `put` ignores
  clip and transform) plus `__jawn_canvas_get_image_data`/
  `__jawn_canvas_put_image_data` host functions and shim `getImageData`/
  `putImageData`. Tests: `canvas_image_data_reads_and_replaces_regions`,
  `canvas_image_data_host_functions_cross_the_seam` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A7 canvas text stroke and ellipse landed 2026-12-24:**
  `Canvas2D::stroke_text` outlines a glyph mask with the stroke style, and
  `Canvas2D::ellipse` appends a rotated elliptical arc to the current path,
  with `__jawn_canvas_stroke_text`/`__jawn_canvas_ellipse` host functions and
  shim `strokeText`/`ellipse`. Tests:
  `canvas_stroke_text_and_ellipse_draw_outlines_and_ovals`,
  `canvas_stroke_text_and_ellipse_host_functions_cross_the_seam` and
  `t/2150-jawn-web-five-slices-5.t`.
### A7 second five slices landed 2026-12-24

- **A7 WebGL textures landed 2026-12-24:** `src/webgl.rs` adds texture
  objects (`create_texture`, `delete_texture`, `active_texture`,
  `bind_texture`, `tex_image_2d`, `tex_image_data_url` through
  `image_decode`, `tex_parameteri` for NEAREST/LINEAR and
  CLAMP_TO_EDGE/REPEAT, `uniform1i` sampler units) and samples textures in the
  software triangle rasterizer from the UV attribute, tinted by the vertex or
  constant colour; `__jawn_webgl_*` host functions and the
  `WebGlContext` shim (`createTexture`, `bindTexture`, `texImage2D`,
  `texParameteri`, `uniform1i`) expose them. Tests:
  `webgl_textures_upload_sample_filter_wrap_and_tint`,
  `webgl_texture_host_functions_cross_the_seam` and
  `t/2151-jawn-web-a7-slices-2.t`.
- **A7 GIF first-frame decode landed 2026-12-24:** `src/image_decode.rs`
  adds `ImageFormat::Gif`/`decode_gif` for GIF87a/89a: logical screen and
  global/local colour tables, Graphic Control Extension transparency, image
  descriptor with optional interlacing, LZW decoding with clear/end codes and
  sub-block reassembly; the first frame composites into `ImageData` and
  `data:image/gif;base64,...` URLs decode. Tests:
  `gif_decodes_palette_transparency_and_interlace`,
  `gif_rejects_missing_palette_and_truncated_frames` and
  `t/2151-jawn-web-a7-slices-2.t`.
- **A7 WebAudio buffer source landed 2026-12-24:** `src/audio.rs` adds
  `AudioBuffer`/`create_buffer`/`write_buffer`/`write_buffer_channel`,
  `create_buffer_source` with per-buffer sample playback (offset, loop,
  playback rate, linear interpolation, deferred start frame) and host/shim
  `createBuffer`/`createBufferSource` (`getChannelData`, `setChannelData`,
  `start(when, offset)`). Tests:
  `audio_buffer_source_plays_offset_loop_and_rate`,
  `audio_buffer_source_host_functions_cross_the_seam` and
  `t/2151-jawn-web-a7-slices-2.t`.
- **A7 RTC ICE pairing and stats landed 2026-12-24:** `src/rtc.rs` adds
  local candidate recording, protocol/component candidate pairing with
  priority ordering, `select_candidate_pair`, `restart_ice`,
  `record_round_trip`, channel message/byte counters and `RtcStats`;
  host functions `__jawn_rtc_add_local_candidate`/`candidate_pairs`/
  `select_pair`/`restart_ice`/`record_rtt`/`stats` and shim `getStats`,
  `addLocalIceCandidate`, `selectCandidatePair`, `restartIce` expose them.
  Tests: `rtc_ice_candidates_pair_by_protocol_and_component`,
  `rtc_stats_track_messages_channels_and_round_trip`,
  `rtc_stats_and_pair_host_functions_cross_the_seam` and
  `t/2151-jawn-web-a7-slices-2.t`.
- **A7 media decode probe and video frames landed 2026-12-24:** `src/media.rs`
  adds the `MediaDecoder` seam with `SeamMediaDecoder`, `MediaProbe`/
  `MediaTrackInfo`/`DecodedTrackKind` container and track facts,
  `MediaFrame` deterministic RGBA video frames (`video_frame`,
  `video_frame_now`, `MAX_MEDIA_FRAME_PIXELS`) and host/shim `probe()`/
  `getVideoFrame()`/`videoWidth`/`videoHeight`. Tests:
  `media_probe_and_video_frame_seam`,
  `media_probe_and_frame_host_functions_cross_the_seam` and
  `t/2151-jawn-web-a7-slices-2.t`.

### A6 eighth five slices landed 2026-12-24

- **A6 idle eviction at the process cap landed 2026-12-24:**
  `ProcessHost::open_view` and `navigate_view` reap idle processes and retry
  when the process table is at `max_processes`, so closing views does not
  leave a full table unable to open a new site. Tests: crate `process` tests
  and `t/2153-jawn-web-a6-slices-8.t`.
- **A6 process policy validation landed 2026-12-24:**
  `ProcessPolicy::validate` requires a positive process cap, a valid sandbox
  and canonical isolation/trust origins (`ProcessError::InvalidPolicy`), and
  `ProcessTable::acquire` enforces it; `isolate_origin`/`trust_origin`
  canonicalize URL origins on entry. Tests: crate `process` tests and
  `t/2153-jawn-web-a6-slices-8.t`.
- **A6 content-process resize repaint landed 2026-12-24:**
  `ContentProcessSession` keeps the navigated HTML and repaints the document
  at a new `Surface` size (zero-size surfaces are ignored), updating the
  metrics/text and counting `redraws`. Tests: crate `content_process` tests
  and `t/2153-jawn-web-a6-slices-8.t`.
- **A6 permission origin canonicalization landed 2026-12-24:**
  `PermissionBroker` canonicalizes origins (parsed URL origin or trimmed
  lower-case) for decisions, requests, checks, prompts, forget/clear and
  imported decisions, so URL spelling variants share one decision. Tests:
  crate `permissions` tests and `t/2153-jawn-web-a6-slices-8.t`.
- **A6 due restart batch landed 2026-12-24:** `ProcessHost::relaunch_due`
  relaunches every crashed process whose backoff has elapsed using a
  `program(process)` mapping, returning the per-process outcome and leaving a
  failed launch crashed for the next pass. Tests: crate `process` tests and
  `t/2153-jawn-web-a6-slices-8.t`.

### A8 Android parity five slices landed 2026-12-24

- **A8 notifications landed 2026-12-24:** `engine/crates/jawn-web-android/src/notify.rs`
  adds `NotificationBridge` over a `NotificationTransport`: the engine's
  `Notification` API and `jawnosNotifications` helper post a validated,
  length-capped notice for first-party content only, naming the channel, group
  and small icon the app's `JawnNotify` uses (`jawn_notifications__<app>`,
  `com.jawnos.app:<app>`, `ic_notify_*`), keeping a tap destination only when it
  stays under `/manager`, and refusing untrusted content. The ABI adds
  `jawn_web_android_set_notify` for the Java shim's callback. Tests:
  `notifications_follow_the_jawn_notify_contract_and_refuse_untrusted` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 runtime permissions landed 2026-12-24:** `src/permissions.rs`
  `AndroidPermissionBridge` turns the engine broker's pending `Prompt` into one
  `AndroidPermissionAsk` with the manifest permissions and a distinct request
  code (`REQUEST_CAMERA` 7301, `REQUEST_MICROPHONE` 7302, `REQUEST_LOCATION`
  7303, `REQUEST_NOTIFICATIONS` 7304, `REQUEST_CLIPBOARD` 7305), and
  `on_permission_result` answers the engine prompt from
  `onRequestPermissionsResult` (a stored decision then skips the dialog). The ABI
  exports `jawn_web_android_permission_request`/`_ask`/`_result`. Tests:
  `permission_prompts_bridge_to_android_request_codes_and_results` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 file chooser and downloads landed 2026-12-24:** `src/chooser.rs`
  `FileChooserBridge` opens one pending `<input type=file>` picker (request code
  7310, `multiple`/`accept`), applies the activity result through
  `Dom::set_files` (single-select keeps the first name) forwarding `input`/`change`
  to JS, and supports cancel; `DownloadBridge` records `Content-Disposition:
  attachment` responses in the page's `DownloadManager`, size-caps them and
  delivers a sanitized filename over a `DownloadTransport`. The ABI adds
  `jawn_web_android_file_chooser_open`/`_result`. Tests:
  `file_chooser_and_downloads_cross_the_activity_boundary` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 accessibility bridge landed 2026-12-24:** `src/accessibility.rs`
  `snapshot` flattens the engine accessibility tree into parent/child
  `AndroidAccessibilityNode`s with each node's laid-out viewport bounds, and
  `perform_action` maps `ACTION_CLICK`/`SET_TEXT`/`FOCUS`/`CLEAR_FOCUS`/
  `SCROLL_FORWARD`/`SCROLL_BACKWARD` onto the DOM through the page's forwarded
  events. The ABI exports `jawn_web_android_accessibility_json`/`_action`.
  Tests: `accessibility_snapshot_maps_roles_states_bounds_and_actions` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 Back, key codes and display metrics landed 2026-12-24:** `src/system.rs`
  `BackController` follows the app's Back order (hide the soft keyboard, then a
  page-defined `windowFullViewportBack()`, then session history back firing
  `popstate`, then Activity exit), `key_name` maps Android hardware key codes
  to engine keys, and `DisplayMetrics` maps physical pixels to CSS with
  `devicePixelRatio`, rotation and safe-area insets applied to the viewport.
  The ABI exports `jawn_web_android_back` and `jawn_web_android_set_display`.
  Tests: `back_hides_keyboard_pops_history_and_measures_the_display` and
  `t/2145-jawn-web-a8-parity.t`.
### A2/A3/A5/A9 next five slices landed 2026-12-24

- **A3 CSS `:has(+ …)` and `:has(~ …)` sibling relative selectors landed
  2026-12-24:** `src/css.rs` adds `HasCombinator`
  (`Descendant`/`Child`/`NextSibling`/`SubsequentSibling`), parses
  `:has(+ <compound>)` and `:has(~ <compound>)` alongside the existing forms,
  and matches next/subsequent siblings on the parsed tree and the live DOM
  (`src/dom.rs` `has_sibling_matching`). Tests:
  `has_relative_sibling_selectors_match_next_and_following_siblings` and
  `t/2147-jawn-web-next-five-2.t`.
- **A9 AT-SPI host walker landed 2026-12-24:** `src/accessibility.rs` adds
  `AtspiEntry`/`AtspiWalker` and `AccessibilityNode::atspi_walker`:
  handle-indexed entries matching `atspi_snapshot_json` ids,
  parent/children/path traversal, role/name lookup, and `focus`/`activate`
  against the live DOM; `atspi_states` is shared with the snapshot. Tests:
  `atspi_walker_resolves_handles_parents_children_and_actions` and
  `t/2147-jawn-web-next-five-2.t`.
- **A5 IndexedDB store key ranges and cursors landed 2026-12-24:**
  `src/indexeddb.rs` adds `entries_in_range`/`keys_in_range`/`count_range`
  (optional range bounds on `__jawn_idb_count`/`keys`/`entries`), store-level
  `getAll`/`getAllKeys`/`count` ranges and `openCursor`/`openKeyCursor` with
  `next`/`prev`/`unique` directions for stores and indexes
  (`buildCursorRequest`, cursor `continue`/`advance`/`delete`). Tests:
  `indexeddb_ranges_and_cursor_shim_surface` and
  `t/2147-jawn-web-next-five-2.t`.
- **A3 CSS `calc()` lengths landed 2026-12-24:** `src/style.rs` adds
  `Length::Calc { px, percent }` and a recursive `calc()` parser (px/% terms,
  numbers, `+ - * /`, parentheses), resolves calc edges in margin/padding
  shorthands and longhands, `src/layout.rs` resolves calc against the
  containing block, and `src/layout_api.rs` reports calc widths in
  `getComputedStyle`. Tests: `parses_calc_lengths_widths_and_margins`,
  `calc_width_and_margin_resolve_against_the_containing_block`,
  `computed_style_reports_calc_widths` and `t/2147-jawn-web-next-five-2.t`.
- **A2 drag-and-drop `DataTransfer` and drag session landed 2026-12-24:**
  `src/events.rs` adds `DataTransfer`
  (`setData`/`getData`/`clearData`/`types`/`items`/`files`/effect strings),
  `Event.data_transfer`/`with_data_transfer`, and `DragSession` dispatching
  `dragstart`/`dragenter`/`dragover`/`drop`/`dragend` with acceptance gating.
  Tests: `drag_session_transfers_data_and_respects_acceptance` and
  `t/2147-jawn-web-next-five-2.t`.

### A4 seam, budgets, built-ins, host boundary and privacy slices landed 2026-12-24

- **A4.0 seam global, property and receiver calls landed 2026-12-24:**
  `src/runtime.rs` adds default `define_global`/`get_property`/`set_property`/
  `call_method` seam methods (clean unavailable errors on backends without
  support); `jawnjs` implements them over its global environment,
  `read_member`/`write_member` and method dispatch, and `jawnjs_backend`
  maps them across the seam. Tests: `seam_extension_defaults_degrade_cleanly`,
  `seam_global_property_and_receiver_calls_work`,
  `jawnjs_seam_global_property_and_receiver_calls` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.6 jawnjs heap and wall-clock budgets landed 2026-12-24:** `jawnjs`
  adds `max_heap_objects` (default 500,000,
  `set_max_heap_objects`/`heap_objects`) and per-turn `max_time_ms`
  (`set_max_time_ms`); `tick()` stops a script with `heap budget exceeded`/
  `time budget exceeded`, `features()` reports `heap-budget`/`time-budget`,
  and `JawnJsRuntime::set_watchdog` forwards the time budget. Tests:
  `heap_and_time_budgets_stop_runaway_scripts`,
  `jawnjs_builtins_and_budgets_through_the_seam` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.6 jawnjs built-in breadth landed 2026-12-24:** Array
  `reduce`/`concat`/`reverse`/`every`/`some`/`find`/`findIndex`/`includes`;
  String `includes`/`startsWith`/`endsWith`/`repeat`/`trimStart`/`trimEnd`/
  `padStart`/`padEnd`; Number `isNaN`/`isFinite`/`parseInt`/`parseFloat`
  plus global `parseInt`/`parseFloat`; Math
  `sqrt`/`pow`/`sin`/`cos`/`tan`/`log`/`trunc`/`sign`/`PI`. Tests:
  `array_string_number_and_math_builtins_breadth`,
  `jawnjs_builtins_and_budgets_through_the_seam` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.5 storage, cookie and WebSocket host boundary landed 2026-12-24:**
  `src/storage.rs` wraps `__jawn_storage_*`/`__jawn_cookie_*` and
  `src/websocket.rs` wraps `__jawn_ws_*` in `hardening::with_host_boundary`
  (arity, string NUL/byte caps, finite numbers and the re-entrancy depth
  cap). Tests:
  `storage_and_cookie_host_functions_validate_boundary_arguments`,
  `websocket_host_functions_validate_boundary_arguments`,
  `storage_cookie_and_websocket_host_functions_enforce_the_boundary` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.4 console privacy filter URL/query breadth landed 2026-12-24:**
  `src/console_log.rs` redacts `user:password@` URL userinfo, secret
  query-string parameters (`?token=...`) and `Authorization`/`*-cookie`
  headers before the log while preserving non-secret parameters. Tests:
  `privacy_filter_redacts_url_credentials_and_query_secret_tokens`,
  `console_privacy_filter_redacts_url_and_query_credentials` and
  `t/2153-jawn-web-a4-five-slices-4.t`.

### A6 ninth five slices landed 2026-12-24

- **A6 host window state landed 2026-12-24:** `ProcessHost` tracks per-window
  IPC state: configured surface (`window_surface`), frame count/sequence
  (`window_frames`) and input/action counts (`window_events`), dropping the
  state with the view or process. Tests: crate `process` tests and
  `t/2154-jawn-web-a6-slices-9.t`.
- **A6 launch failure crash recording landed 2026-12-24:**
  `ProcessHost::spawn_launch` records a spawn or handshake failure as a crash
  (`launch failed:`/`handshake failed:` reason) through `process_crashed` and
  still returns `LaunchFailed`. Tests: crate `process` tests and
  `t/2154-jawn-web-a6-slices-9.t`.
- **A6 http/https site keys landed 2026-12-24:** `SiteKey::from_url` accepts
  only `http`/`https` URLs; ftp, javascript, data, opaque and relative URLs
  have no isolation key (`None`). Tests: crate `process` tests and
  `t/2154-jawn-web-a6-slices-9.t`.
- **A6 permission file persistence landed 2026-12-24:**
  `PermissionBroker::save_to_file` writes `export_decisions` atomically via a
  sibling temp file and rename, `load_from_file` imports them, and I/O
  failures surface as `PermissionError::Io`. Tests: crate `permissions` tests
  and `t/2154-jawn-web-a6-slices-9.t`.
- **A6 verified update activation landed 2026-12-24:**
  `UpdateCadence::activate_verified` checks the staged artifact bytes against
  the staged manifest's digest and size before activating, refusing a
  mismatch with `UpdateError::ArtifactMismatch` and leaving the staged build
  in place. Tests: crate `update` tests and `t/2154-jawn-web-a6-slices-9.t`.

### A5 next five slices landed 2026-12-24

- **A5 HTTP content-encoding decoding landed 2026-12-24:**
  `engine/crates/jawn-web-net/src/net/content_encoding.rs` is a dependency-free
  gzip (RFC 1952, CRC-32 + ISIZE trailer) and deflate (zlib or raw, Adler-32)
  inflater; `Network::fetch` advertises `Accept-Encoding: gzip, deflate`
  (`ACCEPT_ENCODING`), decodes the body before the cache/page/download
  manager see it, drops `Content-Encoding`/`Content-Length` and refuses a
  decoded body over the page's response cap (`NetError::ContentEncoding`).
  `accept-encoding` is a forbidden page request header. Tests:
  `decodes_gzip_zlib_and_raw_deflate_bodies`,
  `rejects_corrupt_bombs_and_unknown_encodings`, the integration test
  `gzip_responses_are_decoded_and_headers_dropped_before_the_page` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 fetch binary response bodies landed 2026-12-24:** `FETCH_SHIM_JS`
  gains `response.arrayBuffer()` and `response.blob()` over a `__jawn_fetch_body_b64`
  host function (base64 of the decoded body), and `bodyUsed` is shared across
  them; `clone()` keeps the binary body. Tests: the integration test
  `fetch_binary_body_and_send_beacon_cross_the_seam` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 fetch request options and AbortController landed 2026-12-24:**
  `FETCH_SHIM_JS` maps `credentials` (`omit`/`same-origin`/`include`), `mode`
  (`cors`/`no-cors`/`same-origin`) and `redirect` (`follow`/`error`/`manual`)
  onto `__jawn_fetch`'s trailing arguments, installs `AbortController`/
  `AbortSignal` (`abort()`, `aborted`, `reason`, `throwIfAborted()`,
  `addEventListener`) and rejects `signal.aborted` requests before sending.
  Tests: `fetch_host_function_maps_credentials_mode_and_redirect_options` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 `navigator.sendBeacon` landed 2026-12-24:** `__jawn_send_beacon` sends a
  `POST` with credentials (cookies) through the same fetch policy and returns a
  boolean; the fetch shim installs `navigator.sendBeacon`. Tests: the
  integration test `fetch_binary_body_and_send_beacon_cross_the_seam` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 Cache Storage persistence landed 2026-12-24:** `CacheStorage::save_to_path`/
  `load_from_path` persist every origin, cache name, request URL, status,
  headers and body atomically (`JWCS1`), with `len()`/`is_empty()`; a corrupt
  or trailing file is refused without touching the live caches. Tests:
  `cache_storage_persists_to_disk_and_refuses_corrupt_files`,
  `cache_storage_survives_a_save_and_load_round_trip` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 windows-1252 and UTF-16 `TextDecoder` landed 2026-12-24:**
  `encoding.rs` decodes the `windows-1252` C1 range and `utf-16`/`utf-16le`/
  `utf-16be` (BOM sniff, surrogate pairs, odd-length refusal as
  `EncodingError::InvalidUtf16`) and drops a leading UTF-8 BOM. Tests:
  `windows_1252_decodes_the_c1_range_and_utf16_both_orders`,
  `text_decoder_covers_windows_1252_and_utf16` and
  `t/2151-jawn-web-a5-five-slices.t`.

### A4/A7/A3 next five slices landed 2026-12-24

- **A4.6 jawnjs default parameters landed 2026-12-24:** `Param::Default`
  parses `function f(a = 1)` and `(a = 1) => ...` (later defaults see earlier
  parameters) and binds the default only for a missing or `undefined`
  argument; the parenthesized arrow lookahead is now a speculative parse so
  default expressions and patterns work. Tests:
  `default_parameters_apply_for_missing_or_undefined_arguments` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A4.6 jawnjs rest parameters landed 2026-12-24:** `Param::Rest` parses a
  trailing `...name` in functions, methods and arrows and binds the remaining
  arguments as an array (empty when none remain). Tests:
  `rest_parameters_collect_remaining_arguments` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A4.6 jawnjs destructuring parameters landed 2026-12-24:**
  `Param::Pattern` accepts array/object patterns with an optional default in
  functions, methods and arrows (`function f({ name })`, `([a, b]) => ...`)
  and binds them through `bind_pattern`. Tests:
  `destructuring_parameters_bind_objects_and_arrays` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A7 canvas `drawImage` and `createImageData` landed 2026-12-24:**
  `Canvas2D::draw_canvas`/`CanvasHub::draw_canvas` scale a source canvas
  region into a destination rectangle (nearest neighbour, current clip,
  transform box and global alpha), `__jawn_canvas_draw_canvas` carries it
  through the shim `drawImage` (3/5/9-argument forms), and the shim adds
  `createImageData`. Tests: `canvas_draw_canvas_scales_and_applies_global_alpha`,
  `canvas_draw_image_and_create_image_data_cross_the_seam` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A3 jawn-ui text word spacing landed 2026-12-24:** `TextStyle` gains
  `word_spacing` and `with_word_spacing`, and `jawn-ui` shaping/measurement
  adds the spacing after each space in mono and proportional families. Tests:
  `word_spacing_widens_spaces_in_measure_and_draw` and
  `t/2155-jawn-web-five-slices-6.t`.

### A7 third five slices landed 2026-12-24

- **A7 WebGL depth blend and cull state landed 2026-12-24:** `src/webgl.rs`
  adds `depth_function`/`depth_mask`/`clear_depth_value`/`depth_at` with a
  per-pixel depth buffer and comparison functions, `blend_function` with
  `GL_ZERO`/`GL_ONE`/`GL_SRC_ALPHA`/`GL_ONE_MINUS_SRC_ALPHA` and destination
  alpha factors applied in the rasterizer, `cull_face_mode`
  (`GL_FRONT`/`GL_BACK`/`GL_FRONT_AND_BACK`) and `front_face`
  (`GL_CW`/`GL_CCW`), plus `__jawn_webgl_*` host functions and shim
  `depthFunc`/`depthMask`/`clearDepth`/`blendFunc`/`cullFace`/`frontFace`.
  Tests: `webgl_depth_blend_and_cull_state_shape_drawing` and
  `t/2152-jawn-web-a7-slices-3.t`.
- **A7 WebAudio analyser and wave shaper landed 2026-12-24:**
  `src/audio.rs` adds `Analyser` nodes (fft size 8..=32768, smoothing,
  time-domain ring and radix-2 FFT frequency bins) and `WaveShaper` nodes
  (linear-interpolated curve lookup, identity when empty), with host/shim
  `createAnalyser`/`createWaveShaper`/`getFloatTimeDomainData`/
  `getFloatFrequencyData`/`setCurve`. Tests:
  `audio_analyser_measures_time_and_frequency_and_passes_through`,
  `audio_wave_shaper_curve_identity_interpolates_and_host_seam` and
  `t/2152-jawn-web-a7-slices-3.t`.
- **A7 JPEG baseline decode landed 2026-12-24:** `src/image_decode.rs` adds
  `ImageFormat::Jpeg` and a baseline sequential JPEG decoder (SOF0/SOF1,
  DQT, DHT, DRI restart markers, SOS, Huffman DC/AC, zigzag dequantisation,
  separable 8x8 IDCT, 4:4:4/4:2:0 chroma upsampling and YCbCr to RGB) with
  progressive scans rejected. Tests:
  `jpeg_baseline_decodes_gray_blocks_and_rejects_progressive` and
  `t/2152-jawn-web-a7-slices-3.t`.
- **A7 MediaSource and SourceBuffer shim landed 2026-12-24:**
  `src/media.rs` adds `MediaSource`/`SourceBuffer`/`MediaSourceHub` with
  `addSourceBuffer`, `removeSourceBuffer`, `duration`, `readyState`,
  `endOfStream`, `appendBuffer`, `remove` buffered ranges, `abort` and
  `mode`, coalescing and subtracting buffered ranges, plus host functions and
  a `jawnosMediaSource`/global `MediaSource` shim over the seam. Tests:
  `media_source_shim_appends_removes_and_ends` and
  `t/2152-jawn-web-a7-slices-3.t`.
- **A7 RTC binary data channels landed 2026-12-24:** `src/rtc.rs` adds
  binary send/receive queues on `RtcDataChannel` (capped at
  `MAX_DATA_CHANNEL_MESSAGE_BYTES` and counted in buffered amount, stats and
  channel state), hub wrappers, `__jawn_rtc_send_binary`/
  `__jawn_rtc_receive_binary`/`__jawn_rtc_take_binary_messages` host
  functions and shim `binaryType`/`send` binary handling with
  base64/byte conversion. Tests:
  `rtc_binary_data_channels_queue_cap_and_host_seam` and
  `t/2152-jawn-web-a7-slices-3.t`.

### A3/A5/A2 next five slices 3 landed 2026-12-24

- **A3 CSS `em`/`rem` length units landed 2026-12-24:** `src/style.rs` adds
  `Length::Em`/`Rem`/`CalcEm` and `LinearLength`, parses `em`/`rem` (and inside
  `calc()`), resolves `font-size` first and finalizes `em` against the
  element's font scale and `rem` against the root scale
  (`ComputedStyle::root_font_scale`) for width/min/max/flex-basis/insets and
  margin/padding edges; `src/layout.rs`/`src/layout_api.rs` resolve and report
  them. Tests: `parses_em_rem_and_min_max_clamp_lengths`,
  `em_rem_and_min_max_clamp_resolve_in_layout` and
  `t/2148-jawn-web-next-five-3.t`.
- **A3 CSS `min()`, `max()` and `clamp()` length functions landed
  2026-12-24:** `src/style.rs` parses `min()`/`max()`/`clamp()` into
  `Length::Min`/`Max`/`Clamp` over `LinearLength` px/%/em/rem arguments
  (recursive calc expression parser), folds static px/percent-only arguments
  for margin/padding edges, `src/layout.rs` resolves them against the
  containing block and `src/layout_api.rs` reports them. Tests:
  `parses_em_rem_and_min_max_clamp_lengths`,
  `em_rem_and_min_max_clamp_resolve_in_layout` and
  `t/2148-jawn-web-next-five-3.t`.
- **A5 IndexedDB `getKey`, `cursor.update` and `IDBKeyRange` validation
  landed 2026-12-24:** `src/indexeddb.rs` adds `get_key`/`index_get_key`,
  `__jawn_idb_get_key`/`__jawn_idb_index_get_key`, store/index shim `getKey`,
  cursor `update` over `put`, and `makeKeyRange` with `includes` plus a
  lower>upper `RangeError`. Tests:
  `indexeddb_get_key_cursor_update_and_range_includes` and
  `t/2148-jawn-web-next-five-3.t`.
- **A2 drag-and-drop JS shim and `DragHub` landed 2026-12-24:** `src/events.rs`
  adds `DragHub` (`Arc<Mutex<DataTransfer>>`, `install_host_functions` with
  `__jawn_drag_*`) and `DRAG_DROP_SHIM_JS` installing `DataTransfer`,
  `DragEvent` and `jawnosDrag`; `DragSession::hub` exposes the session payload.
  Tests: `drag_hub_host_functions_and_shim_cross_the_runtime_seam` and
  `t/2148-jawn-web-next-five-3.t`.
- **A3 named grid areas landed 2026-12-24:** `src/style.rs` adds `GridAreas`
  and parses `grid-template-areas` (quoted rows, `.` empty cells,
  rectangular-name validation, bounded to 8×8) and `grid-area: <name>`;
  `src/layout.rs` pre-places named-area grid items by their bounding cell
  rectangle, sizes columns/rows from the area grid and flows auto items around
  them. Tests: `parses_grid_template_areas_and_area_names`,
  `named_grid_areas_place_items_in_their_cells` and
  `t/2148-jawn-web-next-five-3.t`.
### A4 script locations, exports, form/CSP/window bindings landed 2026-12-24

- **A4.1 script error locations landed 2026-12-24:** `ScriptFailure` carries
  `line`/`column` parsed from the backend error by `parse_error_location`
  (`line 3:`, `line 7, column 12`, `source.js:4:6:`; a URL port is not a
  line), adds `location()` (`source:line[:column]`) and `summary()`, and
  `fail_with_location` records them for eval and module failures. The run-page
  console line and the host's failure line print the location instead of the
  bare source. Tests: `error_locations_parse_from_backend_messages`,
  `script_failures_carry_parsed_line_and_column`,
  `script_failure_formats_its_location_and_reaches_the_console` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.1 module multi-name exports landed 2026-12-24:** `src/modules.rs`
  `declared_names`/`split_top_level_commas` lower `export const a = 1, b = 2`
  to one getter per bound name, keeping commas inside strings, parens, braces
  and brackets intact; a destructuring export is refused as unsupported.
  Tests: `multi_name_and_mixed_declarators_export_every_binding`,
  `multi_name_module_exports_bind_every_name` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.3 form validation and submission JS bindings landed 2026-12-24:**
  `Dom::validation_message` (custom validity message or a short reason for
  the first failing flag) and `Dom::script_submit_form` (`form.submit()`
  skipping constraints and the submit event); `dom_bindings.rs` adds
  `__jawn_dom_validity_json` (every `ValidityState` flag),
  `__jawn_dom_validation_message`, `__jawn_dom_check_validity`,
  `__jawn_dom_report_validity`, `__jawn_dom_set_custom_validity`,
  `__jawn_dom_form_submit`, `__jawn_dom_form_request_submit`,
  `__jawn_dom_form_reset` and the shim's `validity`, `validationMessage`,
  `checkValidity`, `reportValidity`, `setCustomValidity`, `submit`,
  `requestSubmit`, `reset`, `action`, `method` and `enctype`. Tests:
  `validation_message_and_script_submit_follow_constraints`,
  `form_validation_submission_and_document_window_host_functions`,
  `form_validation_and_submission_bindings_answer_scripts` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.4 report-only CSP violations landed 2026-12-24:** `ContentSecurityPolicy`
  keeps a separate report-only policy set (`parse_report_only`,
  `add_report_only_header`, `has_report_only`, `enforcing_len`,
  `report_only_len`, `report_only_would_block`,
  `report_only_inline_script_would_block`) that never blocks;
  `CspViolation`/`CspReportLog`/`MAX_CSP_VIOLATIONS` record what it would
  refuse, `<meta http-equiv="Content-Security-Policy-Report-Only">` and
  `Page::apply_csp_report_only_header` install it, and script loading records
  report-only script violations while still running the script. Tests:
  `report_only_policies_never_block_and_report_what_they_would_refuse`,
  `page_report_only_meta_records_violations_without_blocking_scripts`,
  `report_log_is_bounded`,
  `report_only_csp_never_blocks_and_records_violations` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.3 document and window surface landed 2026-12-24:** `dom_bindings.rs`
  adds `document.readyState`, `document.hidden`/`visibilityState` (from the
  view's real visibility via `__jawn_dom_visible`), `document.cookie` over
  the page's cookie host functions, `document.defaultView`,
  `window.addEventListener`/`removeEventListener`/`dispatchEvent` over the
  document, `window.scrollX`/`scrollY`/`pageXOffset`/`pageYOffset`/
  `scrollTo`/`scrollBy` on the root element, `screen` from the viewport,
  `devicePixelRatio`, `outerWidth`/`outerHeight`. Tests:
  `document_visibility_and_window_surface_reach_page_scripts` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
### A5 next five slices (2) landed 2026-12-24

- **A5 Referrer-Policy and the `Referer` header landed 2026-12-24:**
  `net.rs` adds `ReferrerPolicy` (all seven tokens, `parse`/`as_str` and
  `referer_for(page, target)` dropping the fragment, origin-only cross-origin,
  and no referer on an https→http downgrade), `RequestInit.referrer`
  (`Some("")` suppresses) and `referrer_policy`; `Network::fetch` sends the
  computed `Referer` and the fetch shim forwards `options.referrer` and
  `options.referrerPolicy`. Tests: the integration test
  `referrer_policy_trims_and_suppresses_the_referer_header` and
  `t/2158-jawn-web-a5-five-slices-2.t`.
- **A5 `Retry-After` cooldowns landed 2026-12-24:** `parse_retry_after` reads
  delay-seconds or an HTTP date (capped at `MAX_RETRY_AFTER_SECONDS`); a 429 or
  503 with `Retry-After` records an origin cooldown in `Network`, a later fetch
  to that origin is refused with `NetError::Throttled { origin, until }`
  without touching the transport, and `throttled_until`/`clear_throttle` expose
  and reset it. Tests: `retry_after_parse_and_origin_cooldown` and
  `t/2158-jawn-web-a5-five-slices-2.t`.
- **A5 HTTP Range partial and resumable downloads landed 2026-12-24:**
  `range_header`/`parse_content_range` build and parse `Range`/`Content-Range`;
  `Download` records `total_size`/`complete`/`accepts_ranges`,
  `DownloadManager::resume_range` returns the next `Range` for an incomplete
  `Accept-Ranges: bytes` download and `append` merges a `206` whose range
  starts exactly at the held bytes (a mismatch is
  `DownloadResumeError::RangeMismatch` and leaves the bytes untouched); the
  download file format is `JWDL2` and still reads `JWDL1`. Tests:
  `range_headers_and_partial_responses_resume_a_download` and
  `t/2158-jawn-web-a5-five-slices-2.t`.
- **A5 cache `stale-while-revalidate` and `stale-if-error` landed 2026-12-24:**
  `CacheDirectives` parses both windows, `HttpCache::lookup` returns
  `CacheLookup::Stale { response, etag, last_modified }` inside the rebound
  window (the stale copy is served when the refresh transport fails) and
  `HttpCache::stale_for_error` returns the entry for a failed refresh or a
  `5xx` while the `stale-if-error` window holds. Tests: crate `cache` tests
  `stale_while_revalidate_serves_stale_then_revalidates`,
  `stale_if_error_returns_a_rebound_entry_inside_its_window` and
  `stale_while_revalidate_and_stale_if_error_serve_stale_on_failure`.
- **A5 WebSocket send queue and `bufferedAmount` landed 2026-12-24:** a
  CONNECTING `WebSocketHub` connection queues text/binary sends up to
  `MAX_QUEUED_SEND_BYTES` (past it `WebSocketError::QueueFull` refuses and
  leaves the queue untouched), `pump` flushes the queue when the socket opens,
  `close` clears it, and `buffered_amount`/`__jawn_ws_buffered_amount` back
  `WebSocket.bufferedAmount`. Tests:
  `websocket_send_queues_while_connecting_and_reports_queue_full` and
  `t/2158-jawn-web-a5-five-slices-2.t`.

### A4 next five slices landed 2026-12-24

- **A4.6 jawnjs `delete` operator landed 2026-12-24:** `src/runtime.rs`
  evaluates `delete` against the expression target: object data properties and
  accessors are removed, array elements become `undefined` (length unchanged),
  deleting a declared binding returns `false`, and other values return `true`.
  Tests: `delete_removes_object_properties_and_array_elements` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs `Function.prototype.bind` landed 2026-12-24:**
  `src/runtime.rs` installs `bind` on `Function.prototype` with partial
  arguments, a bound `this` that survives method-call receivers, and `new`
  support for bound constructors; binding a non-function throws `TypeError`.
  Tests: `function_bind_binds_this_and_partial_arguments` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs Error subclasses landed 2026-12-24:** `src/runtime.rs` adds
  `TypeError`, `RangeError`, `SyntaxError`, `ReferenceError`, `URIError` and
  `EvalError` constructors with prototypes inheriting from `Error.prototype`,
  so constructed errors satisfy `instanceof` for their subclass and `Error`
  while keeping their own `name` and `message`. Tests:
  `error_subclasses_construct_and_inherit` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs URI functions landed 2026-12-24:** `src/runtime.rs` adds
  `encodeURIComponent`/`decodeURIComponent`/`encodeURI`/`decodeURI` with
  UTF-8 percent encoding, reserved-character preservation for `encodeURI` and
  `decodeURI`, and `URIError` for malformed escapes or invalid UTF-8. Tests:
  `uri_functions_encode_and_decode_with_uri_error` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs `do...while` landed 2026-12-24:** `src/lexer.rs` adds the `do`
  keyword, `src/ast.rs`/`src/parser.rs` parse `do body while (test)` and
  `src/runtime.rs` runs the body before the test while honouring `break` and
  `continue`. Tests:
  `do_while_runs_body_before_test_and_honors_break_continue` and
  `t/2159-jawn-web-a4-five-slices-6.t`.

### A3 text bidi wiring landed 2026-12-24

- **A3 text bidi wiring landed 2026-12-24:** `src/style.rs` parses `direction`
  (`ltr`/`rtl`, inherited) and `unicode-bidi` (`normal`/`embed`/`isolate`/
  `bidi-override`/`isolate-override`/`plaintext`, not inherited); `src/bidi.rs`
  adds `UnicodeBidi` and `visual_runs_with` (plaintext picks the base from the
  first strong character; the override modes force every character to the base
  direction); `src/layout.rs` (`reorder_bidi`) reorders each line's pieces into
  visual order, reverses odd-level runs and threads `direction`/`unicode-bidi`
  through `LineState`/`LineFlow` and every inline, flex and grid text path.
  Tests: the crate's `bidi` tests,
  `parses_direction_and_unicode_bidi_with_inheritance`,
  `bidi_rtl_override_reverses_text`,
  `bidi_rtl_paragraph_orders_runs_and_reverses_hebrew`,
  `bidi_plaintext_uses_first_strong_character` and `t/2105-jawn-web-engine.t`.

### A2 next five slices 4 landed 2026-12-24

- **A2 contenteditable editing landed 2026-12-24:** `src/forms.rs` adds
  `contenteditable_host`/`is_contenteditable` (empty, `true` or
  `plaintext-only`, inherited, a nearer `false` cancels), treats the host as
  text-editable so the selection/caret/IME/`beforeinput`/`input`/`keydown`
  pipeline edits its text content, adds `insert_line_break` for Enter,
  `value`/`set_value` read and replace the host text, and the host joins focus
  and tab order; `:read-write` follows an inherited host (`src/dom.rs`). Tests:
  `contenteditable_accepts_edits_ime_and_keyboard_input` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2 document Selection and Range points landed 2026-12-24:**
  `src/selection.rs` adds `SelectionPoint`/`DocumentSelection`, validated
  child/character offsets, ordered points, cross-node text extraction,
  collapse/extend/select-all-children/select-all/clear and `selectionchange`
  on the document; `src/dom_bindings.rs` exposes `__jawn_selection_*` and
  `window.getSelection()`/`document.getSelection()` with anchor/focus/
  collapsed/text and collapse/extend/selectAllChildren/removeAllRanges.
  Tests: `document_selection_validates_offsets_and_extracts_text`,
  `document_selection_host_functions_roundtrip` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2 MutationObserver, FormData and editor JS bindings landed 2026-12-24:**
  `src/dom.rs` adds `take_observer_records`/`pending_observer_records`;
  `src/dom_bindings.rs` exposes `MutationObserver`
  (observe/disconnect/takeRecords over the live observer registry, callbacks
  delivered in a microtask), `new FormData(form)` over
  `__jawn_dom_form_entries`, and element `setRangeText`, `contentEditable`
  and `isContentEditable`. Tests:
  `mutation_observer_form_data_and_editor_bindings_roundtrip` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2 pointer capture landed 2026-12-24:** `src/events.rs` adds
  `PointerCapture`, `set_pointer_capture`/`set_pointer_capture_as`/
  `release_pointer_capture`/`has_pointer_capture`/`pointer_capture`,
  retargets pointer events to the capturing node, dispatches
  `gotpointercapture`/`lostpointercapture` and releases implicitly on
  `pointerup`/`pointercancel`; `src/dom_bindings.rs` exposes
  `setPointerCapture`/`releasePointerCapture`/`hasPointerCapture`. Tests:
  `pointer_capture_retargets_moves_and_releases`,
  `pointer_capture_host_functions_roundtrip` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2/A3 form control painting breadth landed 2026-12-24:** `src/style.rs`
  adds UA defaults for `range`, `color`, `progress`, `meter` and `textarea`
  `white-space: pre-wrap`; `src/layout.rs` paints the range track/thumb, colour
  swatch, progress/meter bars and multi-line textarea text. Tests:
  `range_color_progress_meter_and_textarea_paint` and
  `t/2159-jawn-web-next-five-4.t`.
- **A4.13 form control layout increment landed 2026-12-30 (job 00000886):**
  `jawn-web-dom` `layout.rs` now paints a control's `placeholder` when an
  `input` (text-like types) or an empty `textarea` has no value, in a muted
  #757575 colour, and includes it in the intrinsic width; a filled value still
  paints in the control colour and non-text types (checkbox/radio/range/color/
  file/buttons) paint no placeholder. The default UA box sizes
  (`apply_form_control_ua`), Tab/Shift+Tab focus order and the IME composition
  commit path were already pinned in `style.rs`/`forms.rs`. Test:
  `form_controls_paint_placeholders_in_a_muted_colour`.
- **A4.13 focus ring and caret landed 2026-12-30 (job 00000886 remainder):**
  `Dom::to_document` bakes the live active element and caret position as
  snapshot attributes (`data-jawnos-live-focus`/`-focus-within`/`-caret`) on
  the element and its ancestors; `css.rs` `ElementTreeTarget` now resolves
  `:focus`/`:focus-visible`/`:focus-within` from them, `style.rs`
  `apply_form_control_ua` gives a focused `input`/`textarea`/`select`/`button`
  the 2px #1a73e8 UA focus ring (an outline, overridable by author CSS) and
  `layout.rs` `control_caret` paints a 1px caret bar at the selection start in
  the focused control. Test:
  `focused_control_paints_focus_ring_and_caret_from_live_dom`.
- **A4.13 IME preedit/commit end to end pinned 2026-12-30 (job 00000886, last
  remainder):** the content-process input path (`encode_input_event`/
  `decode_input_event` -> `Page::handle_input_to_js` -> `Dom::handle_input`)
  already routes `InputEvent::Preedit` (`compositionstart`/`compositionupdate`)
  and the commit `InputEvent::Text` (`compositionend` + `input`) to the focused
  control; the new end-to-end test drives pointer focus, preedit `に` and commit
  `日本` through `ContentProcessSession` and asserts the JS listeners fire and
  the focused input's value is `日本`. Test:
  `preedit_and_commit_reach_the_focused_control_end_to_end`.

### A4 next five slices (2) landed 2026-12-24

- **A4.6 jawnjs `Object.prototype` methods landed 2026-12-24:**
  `src/runtime.rs` adds a shared `Object.prototype` at the root of the
  object/array/function/error/date chains with `hasOwnProperty`,
  `isPrototypeOf`, `propertyIsEnumerable`, `toString` and `valueOf`; objects
  and arrays now inherit it while `Object.create(proto)` still overrides the
  chain. Tests: `object_prototype_methods_check_own_properties_and_tags` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs `Object` static breadth landed 2026-12-24:** `src/runtime.rs`
  adds `Object.values`, `Object.entries`, `Object.fromEntries`, `Object.is`
  (NaN equal, signed zero distinct), `Object.getPrototypeOf` and
  `Object.setPrototypeOf`, with getters read through `read_member`. Tests:
  `object_static_values_entries_from_entries_is_and_prototype` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs String `match`/`search`/`substr` landed 2026-12-24:**
  `src/runtime.rs` adds `String.prototype.match` (global match array or exec
  result with `index`/`input`), `search` (offset or -1) and `substr` (negative
  start, length clamp). Tests: `string_match_search_and_substr_work` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs `Array.from`/`Array.of` landed 2026-12-24:**
  `src/runtime.rs` adds `Array.from` over strings, arrays, sets, maps and
  array-like objects with an optional mapper/thisArg, plus `Array.of`. Tests:
  `array_from_and_array_of_build_arrays` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs `Date` and configurable clock landed 2026-12-24:**
  `src/runtime.rs` adds `ObjKind::Date`, `Date.now`, `new Date(ms|ISO|Date)`,
  `getTime`/`valueOf`/`toISOString`/`toJSON`/`toString`, `Date.parse`,
  `Date.UTC`, and `set_clock_ms`/`clear_clock_ms`/`clock_now_ms` so a host or
  test can pin the house clock (the DOM shim's `HouseDate` still wraps it).
  Tests: `date_uses_the_configurable_clock_and_formats_iso` and
  `t/2160-jawn-web-a4-five-slices-7.t`.

### A5 next five slices (3) landed 2026-12-24

- **A5 CSP report endpoints and delivery landed 2026-12-24:**
  `ContentSecurityPolicy::report_uris`/`report_to_groups` collect deduplicated
  `report-uri` tokens and `report-to` group names; `CspViolation::report_json`
  builds the legacy `{"csp-report":{...}}` payload; `Page`
  `register_report_endpoint`/`csp_report_endpoints`/`deliver_csp_reports` POST
  pending report-only violations as `application/csp-report` to each endpoint
  and drain the log only when an endpoint is configured. Tests:
  `report_endpoints_and_report_json_build_from_policies`,
  `page_delivers_report_only_violations_to_report_uri_and_report_to`,
  `csp_report_endpoints_and_directives_parse` and
  `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 CSP `upgrade-insecure-requests` and `block-all-mixed-content` landed
  2026-12-24:** `ContentSecurityPolicy` exposes both directives and
  `Network::fetch` rewrites `http://` subresources to `https://` under
  `upgrade-insecure-requests` and refuses mixed content under
  `block-all-mixed-content` even when the trust policy would allow it. Tests:
  `csp_upgrade_insecure_requests_and_block_all_mixed_content_apply_to_fetch`
  and `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 IndexedDB store and index deletion and transaction abort landed
  2026-12-24:** `IndexedDb::delete_store`, the `__jawn_idb_delete_store` and
  `__jawn_idb_delete_index` host functions, shim `deleteObjectStore`,
  `TransactionStore.deleteIndex` and `IndexRef.delete`, and `transaction.abort`
  firing `onabort` with an `_aborted` flag. Tests:
  `indexeddb_delete_store_index_and_transaction_abort_shim`,
  `indexeddb_delete_store_and_index_round_trip` and
  `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 Cache Storage query options and `add`/`addAll` landed 2026-12-24:**
  `CacheQueryOptions` (`ignoreSearch`/`ignoreMethod`/`ignoreVary`),
  `Cache::match_request`/`CacheStorage::match_request`, host match functions
  honouring the ignore-search flag, and the async `Cache.add`/`addAll` shim
  over `fetch`. Tests:
  `cache_storage_query_options_and_add_all_shim`,
  `cache_storage_query_options_and_add_all_shim` integration and
  `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 fetch `Request`/`Response` constructors and `cache` option landed
  2026-12-24:** `FETCH_SHIM_JS` installs `Request` and `Response` (headers,
  body, `text`/`json`/`arrayBuffer`/`blob`/`clone`, UTF-8 bodies), `fetch`
  accepts a `Request` and merges `init`, and `RequestCache` maps `default`,
  `no-store`, `reload`, `no-cache`, `force-cache` and `only-if-cached` onto
  HTTP cache directives with an error when `only-if-cached` misses. Tests:
  `fetch_cache_modes_drive_the_http_cache_and_headers`,
  `fetch_shim_installs_request_response_and_cache_option` and
  `t/2160-jawn-web-a5-five-slices-3.t`.

### A3 next five slices landed 2026-12-24

- **A3 replaced elements paint decoded img data URLs landed 2026-12-24:**
  `src/layout.rs` decodes an `img` element's `data:` URL `src` through
  `image_decode::decode_data_url` and paints it into the content box with
  `Node::image`; a missing or undecodable source keeps the attribute-sized box
  and alt text. Tests: `img_src_data_url_paints_the_decoded_image` and
  `t/2105-jawn-web-engine.t`.
- **A3 CSS custom properties and `var()` landed 2026-12-24:** `src/style.rs`
  adds a fixed-size `CustomProperties` map carried on `ComputedStyle` and
  inherited to descendants, collects `--name: value` declarations after the
  cascade, and resolves `var(--name[, fallback])` (nested fallbacks included)
  before applying a property; `font-size` sees resolved vars first. Tests:
  `custom_properties_resolve_var_and_inherit` and `t/2105-jawn-web-engine.t`.
- **A3 CSS box-shadow, linear-gradient backgrounds and sticky landed
  2026-12-24:** `src/style.rs` parses `box-shadow` (offsets, blur, spread,
  colour; `none` clears), `background`/`background-image:
  linear-gradient(...)` (to right/bottom or an angle, up to four stops) and
  `position: sticky`; `src/layout.rs` paints the shadow behind the border box,
  paints gradient bands inside the border box, and treats sticky like relative
  for static layout. Tests: `box_shadow_paints_behind_the_box`,
  `linear_gradient_background_paints_stops`,
  `sticky_position_offsets_like_relative` and `t/2105-jawn-web-engine.t`.
  Remaining: text-shadow, transforms and z-index paint order.
- **A3 CSS per-side borders, flex-flow and grid-template landed 2026-12-24:**
  `src/style.rs` parses `border-*-width/color/style` longhands (per-side colour
  and style arrays), `flex-flow` and `grid-template: rows / columns`;
  `src/layout.rs` (`paint_border_sides`) paints each edge with its own colour
  and style; `layout_api.rs` reports sticky position. Tests:
  `parses_per_side_borders_flex_flow_and_grid_template`,
  `per_side_border_colors_paint_each_edge` and `t/2105-jawn-web-engine.t`.
  Remaining: table display/layout and align-content.
- **A3 desktop host input and IME routing landed 2026-12-24:** `src/forms.rs`
  adds `Dom::element_at_path`/`element_at_point`/`handle_input`: pointer
  presses hit-test `layout_element_boxes`, focus the nearest focusable element
  and click it; keys (including Arrow/Space mapping) dispatch to the active
  element; text, preedit and commit route to the focused editable control's
  insert/composition APIs; `src/bin/jawn_web.rs` feeds `window.take_input()`
  through it and repaints on handled input. Tests:
  `host_input_clicks_focuses_types_and_composes` and
  `t/2105-jawn-web-engine.t`.

### A4 next five slices (3) landed 2026-12-24

- **A4.6 jawnjs classes and inheritance landed 2026-12-24:**
  `src/lexer.rs`/`src/ast.rs`/`src/parser.rs` parse `class Name [extends Base]
  { ... }` with constructor, methods, static methods, getters/setters and
  `super(...)`/`super.method(...)`; `src/runtime.rs` builds the constructor,
  prototype chain, getters/setters and default subclass constructor, so
  `new`, `instanceof` and `super` work. Tests:
  `classes_support_methods_statics_getters_inheritance_and_super` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.6 jawnjs typed arrays and DataView landed 2026-12-24:** `src/runtime.rs`
  adds `ArrayBuffer`, `Uint8Array`/`Int32Array`/`Float64Array` with indexing,
  `length`/`byteLength`/`byteOffset`/`buffer`, `subarray`, `slice`, `set`,
  `fill` and a core `DataView` (`getUint8`/`setUint8`/`getInt32`/`setInt32`/
  `getFloat64`/`setFloat64`, bounds checked, big-endian default). Tests:
  `typed_arrays_and_data_view_share_buffers_and_bounds` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.6 jawnjs heap budgets and mark/sweep landed 2026-12-24:** `src/runtime.rs`
  adds `heap_bytes()` accounting, `set_max_heap_bytes` enforcement, a free list
  and bounded `collect_garbage()` mark/sweep (reclaiming unreachable objects,
  arrays, buffers and views while keeping functions/promises conservative
  roots), `gc_collections`/`gc_reclaimed`. Tests:
  `heap_bytes_accounting_and_mark_sweep_reclaim_unreachable_objects` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.7 harness executes all jawnjs rows landed 2026-12-24:**
  `scripts/jawn_web_harness.pl --run` now runs the script_lifecycle,
  event_loop, dom_forms_events, fetch_xhr_websocket, storage_cookies,
  promises_timers_modules and error_containment rows through cargo tests and
  reports PASS/FAIL while `--list` keeps the recorded SHIM-NEEDED rows. Tests:
  `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.1 module policy edge landed 2026-12-24:** `ScriptPolicy` gains
  `allow_remote_modules` (`deny_remote_modules()`), `allows_module` and the
  first-party/strict presets deny cross-origin module graphs; `modules.rs`
  and `scripts.rs` use it for entry and dependency resolution (import maps
  remain a recorded no-op because the compatibility matrix does not name
  them). Tests: `deny_remote_modules_refuses_cross_origin_graphs`,
  `module_policy_can_deny_remote_graphs` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
### A2 next five slices 5 landed 2026-12-24

- **A2 DOM Range and Selection range API landed 2026-12-24:** `src/selection.rs`
  adds `range_text`/`range_collapsed` over validated points;
  `src/dom_bindings.rs` exposes `document.createRange()`, `Range`
  (`setStart`, `setEnd`, `selectNode`, `selectNodeContents`, `cloneRange`,
  `detach`, `toString`, `collapsed`),
  `getSelection().getRangeAt/addRange/removeRange` and `__jawn_range_text`.
  Tests: `range_text_orders_points_and_rejects_bad_offsets`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 contenteditable designMode and execCommand landed 2026-12-24:**
  `src/dom.rs` adds `design_mode`/`set_design_mode`; `src/forms.rs`
  `contenteditable_host` falls back to the body/element in design mode and adds
  `exec_command` (`insertText`, `delete`, `selectAll`, `insertLineBreak`);
  `src/dom_bindings.rs` exposes `document.designMode` and
  `document.execCommand`. Tests: `design_mode_and_exec_command_edit_the_document`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 form-control reflection, labels and stepUp/stepDown landed
  2026-12-24:** `src/forms.rs` adds `labels`, `default_value`,
  `default_checked`, `step_up`/`step_down` with min/max/step clamping; the DOM
  shim reflects `name`/`type`/`readOnly`/`required`/`placeholder`/
  `defaultValue`/`defaultChecked`/`labels` and `stepUp`/`stepDown`. Tests:
  `form_control_reflection_labels_and_step_up`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 node identity and comparison landed 2026-12-24:** `src/dom.rs` adds
  `node_value`/`set_node_value`, `is_equal_node`, `compare_document_position`
  (disconnected/preceding/following/contains/contained-by), `normalize` and
  focus state; the shim exposes `nodeValue`, `getRootNode`, `contains`,
  `isEqualNode`, `compareDocumentPosition`, `DOCUMENT_POSITION_*`, `normalize`
  and `document.hasFocus()`. Tests:
  `node_identity_comparison_and_normalize_follow_dom_semantics`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 mouse-button events and Event metadata landed 2026-12-24:**
  `src/events.rs` adds `Event.time_stamp`/`is_trusted` with `with_time_stamp`/
  `with_is_trusted`; `click_at` also dispatches `contextmenu` (button 2) and
  `auxclick` (button 1); `forward_event_to_js`/`Page::dispatch_event_to_js`
  carry both fields and the shim Event exposes `timeStamp`/`isTrusted`. Tests:
  `right_and_middle_clicks_dispatch_contextmenu_and_auxclick`,
  `event_metadata_carries_time_stamp_and_trusted` and
  `t/2160-jawn-web-next-five-5.t`.

### A3 final four slices landed 2026-12-24

- **A3 CSS font properties and grid breadth landed 2026-12-24:** `src/style.rs`
  parses and inherits `font-family` (mono/proportional), `font-weight`,
  `font-style`, `letter-spacing`, `word-spacing` and `text-shadow`; adds
  `grid-auto-flow` (row/column/dense), `align-content`, `minmax()` tracks and
  `repeat(auto-fit|auto-fill, ...)`; `td`/`th` get flex grow/shrink so
  `tr`-as-flex rows lay out a table subset. Tests:
  `parses_font_properties_effects_and_grid_breadth`,
  `table_rows_lay_out_cells_side_by_side` and `t/2105-jawn-web-engine.t`.
  Real font loading/shaping/metrics landed 2026-12-25 (job 00000334).
- **A3 CSS effects tail landed 2026-12-24:** `transform: translate(...)` offsets
  a block and inline-block in `src/layout.rs`; `z-index` and `text-shadow` parse
  and inherit (`TextShadow`). Tests: `transform_translate_offsets_a_block`,
  `parses_font_properties_effects_and_grid_breadth` and
  `t/2105-jawn-web-engine.t`. Remaining: text-shadow glyph painting and z-index
  stacking order.
- **A3 CSS at-rules and pseudo-elements landed 2026-12-24:** `src/css.rs`
  evaluates simple `@supports` conditions (including `not`/`and`/`or` over the
  supported property list), keeps `@font-face`/`@keyframes`/`@import` as
  documented no-ops, and parses `::before`/`::after` selectors
  (`PseudoElement`); `src/style.rs` computes pseudo styles with fixed-size
  `ContentString` content; `src/layout.rs` injects generated text before/after
  a block's children. Tests: `pseudo_elements_generate_before_and_after_content`,
  `supports_rules_apply_only_supported_conditions` and
  `t/2105-jawn-web-engine.t`.

### A5 next five slices (4) landed 2026-12-24

- **A5 service worker lifecycle landed 2026-12-24:** `ServiceWorkerGuard`
  `register_with_allowed` honours a `Service-Worker-Allowed` path; `run_lifecycle`
  fetches the worker script through `Network` with the page cookies, evaluates
  it in `SERVICE_WORKER_WORKER_SHIM_JS` (`self`, `addEventListener`,
  `skipWaiting`, `clients.claim`) and fires `install`/`activate`, marking the
  registration installed/activated; `dispatch_fetch` fires a `fetch` event and
  answers from Cache Storage. Tests:
  `service_worker_allowed_header_lifecycle_and_cache_fetch`,
  `service_worker_lifecycle_and_cache_fetch` and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 CSP Reporting API landed 2026-12-24:** `parse_report_to` reads
  `Report-To` response groups with bounded JSON parsing and expiry;
  `Network::observe_report_to` stores them and `report_to_groups`/
  `report_to_endpoints` expose them; enforcing connect-src and script violations
  are recorded (`Network::csp_violations`, `Page::record_csp_enforcing_violation`)
  and `deliver_csp_reports` reports both `report` and `enforce` dispositions to
  `report-uri`, host group endpoints and observed `Report-To` groups. Tests:
  `parses_report_to_groups_and_enforcing_violations_are_reported`,
  `enforcing_connect_csp_violations_are_recorded`,
  `report_to_groups_and_enforcing_csp_violations_are_exposed` and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 profile aggregation and Partitioned cookies landed 2026-12-24:**
  `Cookie` carries `partitioned`/`partition_key` (CHIPS requires `Secure`,
  `store_set_cookie_partitioned`, `site_of`, per-top-level header matching and
  profile v2 persistence); `Page::save_profile_bundle`/`load_profile_bundle`
  round-trip cookies/localStorage, IndexedDB, Cache Storage and downloads as one
  directory. Tests:
  `partitioned_cookies_require_secure_and_isolate_by_top_level_site`,
  `profile_persists_partitioned_cookie_fields`,
  `partitioned_cookies_and_profile_bundle_round_trip` and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 IndexedDB atomic transactions landed 2026-12-24:** `IndexedDb`
  `begin_transaction` clones a database into a staged transaction;
  `transaction_put/get/get_key/delete/clear/count/keys/entries` read and write
  the staged state, `commit_transaction` swaps it into the live database and
  `abort_transaction` discards staged work; host functions and the async
  `indexedDB.transaction` shim route through the staged API. Tests:
  `indexeddb_transactions_stage_commit_and_abort`,
  `indexeddb_transactions_stage_commit_and_abort` integration and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 download streaming, cancel and pause controls landed 2026-12-24:**
  `Download` records `paused`/`cancelled`/`partial_path`; `begin_stream`
  creates a partial file, `append_chunk` writes chunks under pause/complete
  checks, `pause`/`resume`/`finish_stream` drive state and `cancel` removes the
  partial file and frees bytes (`DownloadControlError`). Tests:
  `download_streaming_pause_resume_and_cancel_control_the_partial_file`,
  `download_streaming_pause_resume_and_cancel` and
  `t/2164-jawn-web-a5-five-slices-4.t`.


### A3 five more slices landed 2026-12-24

- **A3 background-image data URLs landed 2026-12-24:** `src/style.rs` parses
  `background-image: url(...)` into a `ContentString` (256-byte cap) and
  `src/layout.rs` decodes a `data:` URL through `image_decode::decode_data_url`
  and paints it into the border box with `Node::image`. Tests:
  `background_image_data_url_paints_the_box` and `t/2105-jawn-web-engine.t`.
- **A3 background repeat, position and size landed 2026-12-25:** `src/style.rs`
  parses `background-repeat` (`repeat`/`repeat-x`/`repeat-y`/`no-repeat`),
  `background-position` (keywords, px and % of the free space) and
  `background-size` (`auto` intrinsic, `cover`, `contain`, explicit
  length/percent pair) into `ComputedStyle`; `src/layout.rs`
  (`paint_background_image`) tiles the decoded `background-image: url(...)`
  inside the inner box clipped to it under the CSS default repeat/auto/0% 0%.
  Tests: `parses_background_repeat_position_and_size`,
  `background_image_repeat_position_and_size_paint` and
  `t/2105-jawn-web-engine.t`.
- **A3 text spacing, shadow and bold landed 2026-12-24:** `src/layout.rs` adds
  `LineTextStyle` (inherited from `ComputedStyle`) threaded into `LineState`:
  `word-spacing` widens space pieces, non-zero `letter-spacing` splits words into
  per-glyph pieces, `font-weight >= 600` paints a synthetic bold duplicate and
  `text-shadow` paints a shadow glyph behind the text. Tests:
  `letter_and_word_spacing_change_text_positions`,
  `text_shadow_and_bold_paint_extra_glyph_nodes` and
  `t/2105-jawn-web-engine.t`. Real font loading/shaping/metrics landed 2026-12-25
  (job 00000334).
- **A3 z-index stacking landed 2026-12-24:** absolute/fixed children are
  collected in `layout_children` and appended after in-flow content sorted by
  `z-index`. Tests: `z_index_orders_absolute_children` and
  `t/2105-jawn-web-engine.t`.
- **A3 flex align-content landed 2026-12-24:** wrapped flex lines distribute
  free container height with `align-content` (`justify_offsets`) in
  `layout_flex_row`. Tests: `flex_align_content_distributes_wrapped_lines` and
  `t/2105-jawn-web-engine.t`.
- **A3 input drag selection and blur landed 2026-12-24:** `Dom` keeps
  `drag_anchor`; `handle_input` sets the caret on press, extends the selection on
  `PointerMove`, clears the drag on release and blurs on `Focus { focused:
  false }`. Tests: `host_input_clicks_focuses_types_and_composes` and
  `t/2105-jawn-web-engine.t`.

### A3 closeout landed 2026-12-24

- **A3 text shaping metrics and glyph fallback landed 2026-12-24:**
  `engine/crates/jawn-ui/src/text.rs` adds `has_glyph` and paints a visible
  tofu box for unknown non-ASCII code points instead of `?`;
  `engine/crates/jawn-web-text/src/text.rs` adds `ShapedGlyph` and
  `TextEngine::shape`/`has_glyph`/`glyph_advance` (per-glyph advances and
  fallback flags) and drives `width` from the shaped metrics. Tests:
  `unknown_glyphs_report_fallback_and_keep_metrics`,
  `unknown_non_ascii_glyphs_use_a_visible_fallback_box` and
  `t/2105-jawn-web-engine.t`.
- **A3 grid-auto-flow and auto-fit landed 2026-12-24:** `src/layout.rs`
  `place_grid_items` takes the `GridAutoFlow` mode and lays out `column`/`dense`
  auto-placement column-major; `GridTrack::AutoFit` expands `repeat(auto-fit,
  <size>)` columns to the container width (`MAX_GRID_TRACKS` cap). Tests:
  `grid_auto_flow_column_places_items_down_columns`,
  `repeat_auto_fit_expands_to_fill_the_track_width` and
  `t/2105-jawn-web-engine.t`.
- **A3 docs dedupe and claim-board duplicate guard landed 2026-12-24:** the
  duplicated `A3 final four slices` roadmap section is removed from both docs;
  `scripts/agent_jobs.pl post` refuses a duplicate job with the same parent and
  normalized title (or an explicit `--task`) unless `--allow-duplicate` is
  passed, with tests in `t/2120-agent-jobs-board.t`.
- **A3 real font stack landed 2026-12-25 (job 00000334):** `engine/crates/jawn-web-text/src/font.rs`
  parses TrueType/sfnt in pure Rust (table directory, `head`/`hhea`/`maxp`/`hmtx`,
  `cmap` format 4 and 12, `loca`/`glyf`, composite glyphs and the `kern` format-0
  pair table) with no Cairo, Pango, HarfBuzz or FreeType. `glyf` quadratic
  outlines are flattened to polygons and rasterized with nonzero winding and 4x4
  supersampled antialiasing (`RasterGlyph` alpha coverage). `FontStack` is an
  ordered fallback chain: a character the primary face lacks (U+26A1 in
  Liberation Sans, CJK in Droid Sans Fallback) shapes and rasterizes from the
  next face. `text.rs` adds `FontTextEngine` (hmtx advances with kerning, scale
  mapped to pixels as `scale * 7`), process-wide `set_font_stack`/`font_stack`,
  and `text_node`, which paints real glyph images in layout when a stack is
  installed while keeping the bitmap metrics as the fallback.
  `engine/crates/jawn-web/tests/a3_font_stack.rs` compares engine and layout page
  widths against the Qt reference (`QFontMetricsF` on Liberation Sans at
  14px/28px, kerning on) and checks antialiased frame output. Tests:
  `font::tests::*`, `a3_font_stack` and `t/2105-jawn-web-engine.t`.
- **A3 native Misc configure fonts landed 2026-12-28:** `src/font.rs` reads each installed `.ttf`'s `name` table into a catalog (`resolve_family_paths`, with Arial/Helvetica→Liberation Sans, Times→Liberation Serif, Courier→Liberation Mono, the Windows families to DejaVu and the generic families) and `FontStack::for_family_list` builds a per-`font-family` stack with the broad system fallback chain. `src/style.rs` keeps the full inherited CSS `font-family` list (`ComputedStyle.font_family_css`, resolving `var(--jawnos-font)`), `src/text.rs` caches stacks per family (`stack_for_family`, `engine_for`, `text_node_for_family`), and `src/layout.rs` measures and paints each inline piece with its own family. All Misc configure choices (System, Noto Sans, Inter, Cantarell, Segoe UI, Helvetica, Arial, Verdana, Trebuchet, Georgia, Palatino, Times, JetBrains Mono, Courier, Comic Sans, Impact) now paint from installed real faces instead of the bitmap fallback. Tests: `font::tests::family_lists_resolve_distinct_installed_faces`, `name_table_reads_a_family_name`, `style::tests::font_family_var_keeps_the_whole_misc_stack`, `a3_font_stack::every_misc_configure_font_family_paints_native_text` and `t/2105-jawn-web-engine.t`.

### A3 replaced-element ratio and alt-text fitting landed 2026-12-25

- **A3 replaced-element attribute ratio and alt-text fitting landed 2026-12-25:**
  `src/style.rs` records a replaced element's `width`/`height` attribute ratio
  (`replaced_intrinsic_size`, cleared when CSS `height` or `aspect-ratio` wins);
  `src/layout.rs` scales the content height from that ratio when CSS changes the
  used width, and truncates an `img`'s `alt` label to the content box (no
  ellipsis). The landed `img` 16×16 default and decoded `img` paint are
  unchanged. Tests:
  `replaced_elements_track_the_attribute_ratio_until_css_overrides_it`,
  `image_scales_height_from_its_attribute_aspect_ratio`,
  `image_css_height_wins_over_the_attribute_aspect_ratio`,
  `image_alt_text_is_truncated_to_the_content_box` and
  `t/2105-jawn-web-engine.t`.
### A5 remaining two slices landed 2026-12-24

- **A5 WebAuthn attestation breadth landed 2026-12-24:** `webauthn.rs` parses
  `fido-u2f`, `android-key` and `tpm` attestation statements (with
  `certInfo`/`pubArea`/`ver` fields) and extracts P-256 certificate keys from
  DER SPKI OIDs; `verify_packed_x5c`/`verify_android_key`/`verify_fido_u2f`/
  `verify_tpm`/`verify_with_roots` verify the format-specific signatures and
  root trust, `verify_assertion_signature` checks assertions and
  `authenticate_with_counter` rejects signature-counter rollback. Tests:
  `x5c_formats_verify_signatures_and_trust_roots`,
  `fido_u2f_assertion_signature_and_counter_rollback_verify`,
  `web_authn_counter_rollback_is_rejected` and
  `t/2165-jawn-web-a5-remaining-2.t`.
- **A5 network breadth landed 2026-12-24:** `Network::fetch_stream` and
  `Transport::send_stream` deliver response chunks incrementally;
  `HttpRequest::to_proxy_http1`, `ProxyTransport` and `Network::with_proxy`
  route plain-HTTP requests in absolute form; `src/http2.rs` adds the preface,
  9-byte frame codec, SETTINGS exchange and `Http2Connection`; WebSocket
  `permessage-deflate` negotiation plus bounded stored-block
  compress/decompress (`parse_permessage_deflate`,
  `compress_permessage_deflate`, `decompress_permessage_deflate`). Tests:
  `fetch_stream_delivers_transport_chunks_incrementally`,
  `proxy_transport_sends_absolute_form_requests`,
  `frames_round_trip_and_settings_update_limits`,
  `permessage_deflate_negotiation_and_round_trip` and
  `t/2165-jawn-web-a5-remaining-2.t`.
### A4 next five slices 9 landed 2026-12-24

- **A4.6 jawnjs numeric literals landed 2026-12-24:** `src/lexer.rs` lexes
  `0x`/`0X` hex, `0b`/`0B` binary and `0o`/`0O` octal literals through
  `from_str_radix`, accepts `_` digit separators in decimal/exponent literals,
  and rejects malformed digits or a misplaced separator with a clear lex error
  instead of reading `0x10` as `0` plus an identifier (job 00000069). Tests:
  `numeric_literals_parse_all_radices_and_separators` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
- **A4.6 jawnjs operator and expression syntax landed 2026-12-24:**
  `src/ast.rs`/`src/parser.rs`/`src/runtime.rs` add `**`/`**=` (right-associative
  exponentiation), the compound bitwise and shift assignments (`&= |= ^= <<=
  >>= >>>=`, with `>>>=` a new four-character lexeme), optional chaining
  (`?.` `?.[` `?.(`), computed object property names (`{ [k]: v }`), and rest
  plus defaults in destructuring (`[...a]`, `{ a, ...b }`, `{ a = 1 }`) (job
  00000070). Tests: `operator_and_expression_syntax_gaps_are_closed` and
  `t/2165-jawn-web-a4-five-slices-9.t`. Unsupported forms still fail with a
  clear error.
- **A4.6 jawnjs Math.random and Math breadth landed 2026-12-24:**
  `src/runtime.rs` adds `Math.random()` over an xorshift64* runtime state
  (seeded per runtime, deterministic for tests) plus `exp`, `log2`, `log10`,
  `asin`, `acos`, `atan`, `atan2`, `cbrt`, `hypot`, `imul`, `clz32`, `fround`
  and the standard constants (`E`, `LN2`, `LN10`, `LOG2E`, `LOG10E`, `SQRT2`,
  `SQRT1_2`) (job 00000072). Tests: `math_random_and_math_breadth_work` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
- **A4.6 jawnjs built-in methods and instanceof breadth landed 2026-12-24:**
  `src/runtime.rs` links arrays to a shared `Array.prototype` so
  `[] instanceof Array` is true; adds `Array.prototype.lastIndexOf`/`flat`/
  `flatMap`/`findLast`/`findLastIndex`/`values`, `String.prototype.codePointAt`/
  `replaceAll`/`matchAll`, `Number.isInteger`/`isSafeInteger`/`toFixed`/
  `toString(radix)`, real `Object.freeze`/`isFrozen`/`seal`/`isSealed`/
  `preventExtensions`/`isExtensible` flags, `Function.length`/`name`, an
  `Error.stack` string, and `JSON.stringify` replacer keys and `space`
  indentation (job 00000073). Tests:
  `builtin_methods_and_instanceof_breadth_work` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
- **A4.6 jawnjs parse budgets landed 2026-12-24:** `src/parser.rs` makes the
  source/token budget explicit per script: `ParseOptions::house()` raises the
  cap to 250,000 tokens and 4 MB so existing house bundles (`jquery-ui.js`
  102,856 tokens, `music.js` 151,761) parse, `ParseOptions::vendor()` stays
  tighter (150,000 tokens, 2 MB) for vendored bundles, and both budget errors
  name the limit and say to raise the script budget or split the bundle (job
  00000075). Tests:
  `parse_budgets_are_explicit_for_house_and_vendor_bundles` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
### A7 fourth five slices landed 2026-12-24

- **A7 Canvas line dash pattern and offset state landed 2026-12-24:** `src/canvas.rs` adds `dash`/`dash_offset` state to `Canvas2D` and the saved state stack, with `set_line_dash` (rejects non-finite/negative segments, repeats an odd list once, empty clears), `line_dash`, `set_line_dash_offset`/`line_dash_offset`, the `__jawn_canvas_set_line_dash`/`__jawn_canvas_set_line_dash_offset` host functions and the `setLineDash`/`getLineDash`/`lineDashOffset` shim. Tests: `canvas_line_dash_validates_odd_repeats_clears_and_offset` and `t/2161-jawn-web-a7-slices-4.t`.
- **A7 WebAudio stereo panner node landed 2026-12-24:** `src/audio.rs` adds `NodeKind::StereoPanner` with equal-power `stereo_pan_gains` (clamped -1..=1), `create_stereo_panner`/`set_pan`/`pan`, the `__jawn_audio_create_stereo_panner`/`__jawn_audio_set_pan` hosts and the `createStereoPanner` shim with an AudioParam-like `pan`; the mono graph passes panner input through until a stereo-aware render applies the gains. Tests: `audio_stereo_panner_gains_clamp_and_node_round_trip` and `t/2161-jawn-web-a7-slices-4.t`.
- **A7 media loop and default playback rate landed 2026-12-24:** `src/media.rs` adds `loop_playback`/`default_playback_rate` state on `MediaElement` with `set_loop`/`is_looping`/`set_default_playback_rate`/`default_playback_rate`, wraps playback at the duration instead of ending while looping (non-loop end behavior unchanged), adds `__jawn_media_set_loop`/`__jawn_media_set_default_rate` hosts and `loop`/`defaultPlaybackRate` shim properties. Tests: `media_loop_wraps_at_end_and_default_rate_is_stored` and `t/2161-jawn-web-a7-slices-4.t`.
- **A7 RTC data channel reliability configuration landed 2026-12-24:** `src/rtc.rs` adds `DataChannelReliability` (`ordered`/`from_ordered`/`default`, `max_retransmits`, `max_packet_life_time_ms`, `protocol`) with `validate()` enforcing the WebRTC mutual exclusion of retransmit and lifetime options via `RtcError::InvalidConfiguration`, and records the init fields on `RtcDataChannel`. Tests: `rtc_data_channel_reliability_validates_and_defaults` and `t/2161-jawn-web-a7-slices-4.t`.
- **A7 WebGL scissor box and color mask state landed 2026-12-24:** `src/webgl.rs` adds a scissor rectangle, scissor-test flag and RGBA color write mask with validating `set_scissor`/`scissor`/`set_scissor_test`/`set_color_mask`/`color_mask`, wires `GL_SCISSOR_TEST` into enable/disable, adds `__jawn_webgl_scissor`/`__jawn_webgl_color_mask` hosts and the `scissor`/`colorMask` shim methods. Tests: `webgl_scissor_and_color_mask_state_validate_and_round_trip` and `t/2161-jawn-web-a7-slices-4.t`.

### A4 next five slices 10 landed 2026-12-25

- **A4.6 jawnjs async/await runtime landed 2026-12-25:** `src/ast.rs` adds
  `Expr::Await`; `src/parser.rs` parses `await` operands inside async function
  and arrow bodies; `src/runtime.rs` marks `UserFn` async, returns a Promise
  from every async call, unwraps a settled awaited promise, propagates a
  rejection as a throw (catchable by `try`/`catch`), pumps queued jobs while a
  promise is pending, and keeps the instruction/time budgets running across
  the pumped turns (job 00000052). Tests:
  `async_functions_await_values_and_propagate_rejections` and
  `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.6 jawnjs await and class/async syntax breadth landed 2026-12-25:**
  `src/parser.rs`/`src/ast.rs`/`src/runtime.rs` add async function expressions
  and arrows, async object and class methods, class expressions, instance and
  static class fields (initializers evaluated per instance/static at class
  creation), private `#x` fields through the lexer, generator function/method
  declarations with `yield`, and labeled statements with `break`/`continue`
  labels (job 00000071). Tests:
  `class_async_fields_expressions_and_generator_syntax` and
  `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.6 jawnjs Symbol, WeakMap/WeakSet and BigInt landed 2026-12-25:**
  `Value` adds `Symbol(id, description)` and `BigInt(i128)`, `typeof` reports
  `symbol`/`bigint`, `Symbol`/`Symbol.for`/`Symbol.keyFor` and the well-known
  symbols install, `WeakMap`/`WeakSet` store object-keyed entries with
  `set`/`get`/`has`/`delete`/`add` and refuse non-object keys, `BigInt()`
  converts strings/numbers, BigInt literals (`10n`, radix forms and `_`
  separators) lex, `+`/`==`/`===` handle BigInt, and the jawn-web seam carries
  the textual form across (job 00000074). Tests:
  `symbol_weak_collections_and_bigint_work` and
  `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.6 jawnjs house WebUI parse/run harness landed 2026-12-25:** the corpus
  report is now 353/364 files (347/347 hand-written house files, 0 house
  failures) and the runtime probe 94/94; a new
  `engine/crates/jawn-web/tests/a4_house_smoke.rs` parses representative
  manager boot, Clock and form-helper scripts and loads the Clock helpers and
  manager boot index under the DOM/native-jQuery shims on jawnjs; the native
  jQuery shim gains `.ready` (job 00000077). Tests:
  `representative_house_scripts_parse_on_jawnjs`,
  `representative_house_scripts_load_under_the_jawn_web_shims`,
  `t/2163-jawnjs-house-js.t` and `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.5 host-boundary audit for newer host surfaces landed 2026-12-25:**
  `src/hardening.rs` adds `guard_host` (re-entrancy guard, bounded argument
  count, NUL/oversized string and non-finite number refusal) and every
  `__jawn_*` registration in XHR/fetch, canvas, media/audio/RTC, WebAuthn,
  URL/history/clipboard/encoding, IndexedDB/Cache Storage/Service Worker and
  trust now registers through it (264 registrations across 15 files). Tests:
  `every_audited_surface_registers_guarded_host_functions`,
  `guard_host_enforces_size_finite_arity_and_reentrancy` and
  `t/2166-jawn-web-a4-five-slices-10.t`.

### Guide companion on jawn-web and the compositor landed 2026-12-25 (job 00000257)

- **In-page Guide companion canvas surface landed 2026-12-25:** `src/canvas.rs`
  exposes `Path2D` (methods, SVG path-data parsing, `addPath`) and accepts
  `ctx.fill/stroke/clip(path)`, resizes a canvas backing in place
  (`__jawn_canvas_resize`) and draws a DOM canvas by `_canvasId`. `src/dom_bindings.rs`
  wires `document.createElement('canvas').getContext('2d')` to `jawnosCanvas`,
  publishes `data-jawn-canvas` on the element, and `src/layout.rs` paints
  canvas elements into the page scene through `render_scene_with_canvases` /
  `render_frame_with_canvases`. `src/lib.rs` installs the canvas host functions
  on the full `Page::run_page` path. Tests: `t/2166` companion additions in
  `tests/canvas_path2d.rs` and `t/2105-jawn-web-engine.t`.
- **Host input reaches JS page listeners landed 2026-12-25:**
  `Page::handle_input_to_js` dispatches pointer, touch and key events to the
  DOM and JS listeners (linking the DOM slot for the dispatch) so the floating
  companion's drag, gaze, click and keyboard handlers work under the jawn-web
  host, which now calls it from `src/bin/jawn_web.rs`. `persona_face.js`
  re-measures the canvas host on every paint so a host without `ResizeObserver`
  sizes the rig after layout. Tests: `pointer_input_reaches_js_listeners_for_the_floating_companion`
  and `t/1625-persona-canvas.t`.
- **Floating Guide obstacles on the compositor landed 2026-12-25:**
  `desktop/jawnos_desktop/desktop_obstacles.py` adds `compositor_windows`, reading
  the compositor `list` rows (native toplevels plus bound page-window content
  surfaces on the active desk, skipping hidden/minimized/occluded rows and
  layer-shell helpers), and the obstacle watcher selects it for the
  `compositor` focus source. `t/1600-desktop-voice.t` runs the new pure test in
  `desktop/tests/test_desktop_obstacles.py`.
- **Raster Guide companion Image/decode landed 2026-12-25 (job 00000262):**
  `src/image_decode.rs` adds `ImageHub` (stores decoded `ImageData`, loads data
  URLs and same-origin paths through `Network::fetch`, decodes PNG/BMP/GIF/JPEG)
  and `IMAGE_SHIM_JS` (`Image` with `src`/`naturalWidth`/`naturalHeight`/
  `complete`/`onload`/`onerror`/`addEventListener`/`decode`). `src/canvas.rs`
  adds `Canvas::from_image_data`, `Canvas2D::draw_image_data`,
  `CanvasHub::draw_image_data` and the `__jawn_canvas_draw_image` path reached
  from the shim's `ctx.drawImage(image)`, plus a `CanvasHub` dirty flag so
  `Page::is_dirty` sees canvas writes. `src/lib.rs` adds `Page.images`, installs
  the image host functions and a `DATE_COMPAT_JS` local-time `Date` shim
  (getters plus multi-argument constructor) on the script paths, and
  `Page::pump_async_at` now keeps the DOM slot linked while timers/rAF/jobs run.
  Tests: `tests/raster_image.rs` (data URL, same-origin fetch, onerror, and
  `persona_canvas.js` painting a raster rig) and `t/2105-jawn-web-engine.t`.
- **Guide companion DOM attach and painted PNG decode landed 2026-12-25
  (job 00000273):** `src/dom_bindings.rs` adds `ownerDocument`, `localName`,
  `isConnected` and `getAttributeNS` on element wrappers and `document.baseURI`,
  so `persona_canvas.js` attaches its canvas under jawn-web (`persona_face.js`
  checked `svg.ownerDocument.createElement`). `src/image_decode.rs` corrects the
  deflate distance extra-bit table for codes 28/29 from 12/13 to 13/13 (RFC
  1951), fixing the 600x720 painted Guide PNG layers (`base`, `festival`,
  `sundress`) that previously failed mid-stream. Tests: `tests/guide_assets_png.rs`,
  `tests/raster_image.rs` and `t/2105-jawn-web-engine.t`.

### A4.6 jawnjs async suspension and generator runtime landed 2026-12-25

- **A4.6 jawnjs async suspension and generator runtime landed 2026-12-25:**
  `src/runtime_suspend.rs` adds a continuation/CPS execution layer for
  functions containing `await` or `yield`: an async function runs
  synchronously to its first `await`, returns a pending promise, attaches a
  promise reaction, and resumes on a later drain/host turn without pumping the
  job queue or throwing when the promise is not yet settled; rejections resume
  as catchable throws and instruction/time budgets keep ticking on every
  resumed slice. Generators return a generator object with
  `next`/`return`/`throw`, resume values into `yield`, and carry `try`/`finally`
  and loop control flow through the same continuations; template
  interpolation inherits the async/generator context; generator objects are
  counted in heap bytes and kept conservative in the mark/sweep GC.
  `examples/runtime_probe.rs` adds generator, resume-value, caught-throw and
  synchronous-await probes (90/90). Tests:
  `async_await_suspends_until_a_later_host_turn`,
  `async_await_in_loops_and_budgets_across_turns`,
  `generators_yield_next_return_and_throw_flow`,
  `generator_loop_budget_is_enforced_across_next_calls` and
  `t/2169-jawnjs-async-generator.t` (job 00000236). Async generators and
  `yield*` delegation are tracked as **00000261**.

### jawn-web desktop engine entry landed 2026-12-25

- **jawn-web desktop engine entry landed 2026-12-25 (job 00000246):**
  `desktop/jawnos_desktop/engine.py` registers `jawn-web` in `ENGINES` beside
  `qt`/`webkit`, looks up the staged `perl/web/jawn-web` host (`JAWNOS_JAWN_WEB`
  overrides) and probes `--capabilities` for availability and JS backends;
  `declared_capabilities("jawn-web")` declares the honest floor (no native
  RTC/capture transport, guard-only service workers, bridge/profiles/downloads/
  webauthn present) so the page takes the §4 degradations, and both panels offer
  the engine with `JAWN_WEB_HINT` when the host is not built.
  `desktop/jawnos-desktop` accepts `--engine jawn-web` (aliases `jawnweb`/
  `jawn_web`), leaves `auto` on Qt then WebKitGTK, and dispatches to the
  `jawn_web_shell` adapter (job 00000248; the launcher names the missing adapter
  until it lands). Tests: `desktop/tests/test_jawn_web_runtime.py`,
  `t/187-desktop-engines.t`, `t/2118-jawn-web-a47-wiring.t`.
### A4.6 jawnjs async generators and yield* delegation landed 2026-12-25

- **A4.6 jawnjs async generators and yield* delegation landed 2026-12-25:**
  `src/ast.rs`/`src/parser.rs` distinguish `yield*` as `Expr::YieldStar`.
  `src/runtime_suspend.rs` delegates `yield*` over generator/custom iterator
  objects (`next`/`return`/`throw` and resume values, awaiting a promise
  result from an async iterator) and over array/string/collection values;
  `GeneratorState` records `is_async`, and async generator
  `next`/`return`/`throw` return promises resolving `{value, done}` (awaiting
  yielded promises and internal `await`, rejecting on uncaught throw, running
  `finally` on return). Budgets keep ticking across resumed slices.
  `examples/runtime_probe.rs` adds `yield*` delegation/array and
  async-generator probes (94/94). Tests:
  `yield_star_delegates_values_return_and_throw`,
  `async_generators_await_yield_and_return_promises`,
  `async_generator_yield_star_delegation_and_budget` and
  `t/2174-jawnjs-async-yieldstar.t` (job 00000261). `for await...of` and
  `Symbol.asyncIterator` are tracked as **00000263**.

### A4.6 jawnjs for-await-of and async iterator protocol landed 2026-12-25

- **A4.6 jawnjs for-await-of and async iterator protocol landed 2026-12-25
  (job 00000263):** `for await (x of iterable)` parses only inside async
  functions (`for await` outside an async function and `for await (… in …)` are
  syntax errors via `ForEachKind::OfAwait`). The CPS loop awaits each `next()`
  result (promise or plain), awaits yielded/sync values, prefers
  `Symbol.asyncIterator` and falls back to `Symbol.iterator`, native
  arrays/strings/Sets/Maps and `for_each_values`; `break`/`return`/`throw` close
  the iterator with an awaited `return()`, and budgets tick each step. Sync
  generators expose `Symbol.iterator` and async generators expose
  `Symbol.asyncIterator`, each returning the generator itself. Tests:
  `for_await_iterates_async_generators_and_async_iterables`,
  `for_await_closes_iterator_on_break_throw_and_return`,
  `for_await_parses_only_in_async_and_honours_budgets`; probes:
  `for_await_syntax`, `async_iterator_hooks` (102/102).

### jawn-web desktop shell adapter landed 2026-12-25

- **jawn-web desktop shell adapter landed 2026-12-25 (job 00000248):**
  `desktop/jawnos_desktop/jawn_web_shell.py` is the shell behind
  `jawnos-desktop --engine jawn-web`: it fetches the Manager page with the
  desktop ticket session (`qt_shell.ticket_candidates`/`manager_url`) and
  serves it to the staged `perl/web/jawn-web host` process through a loopback
  HTTP+WebSocket proxy (session cookie, `Origin`, `Referer` and
  `X-Requested-With` upstream), injecting the marker, the
  `declared_capabilities("jawn-web")` record, the section 4 RTC/mediaDevices
  shim withdrawal and the `window.webkit.messageHandlers` bridge shim
  (`jawnos`, `jawnos_browse`) posting to the token-gated
  `/__jawn_bridge/` endpoint. `BridgeActions` answers the house bridge from
  `bridge.py`/`native_windows.py`/`native_apps.py` (`app_pubkey`/`app_sign`,
  `browse`, `rtc_sidecar`, `media_state`, native window/app actions,
  `page_windows`). The embedding path is a separate Wayland toplevel process
  (the engine has no X11 host); a session without `WAYLAND_DISPLAY` exits 2
  with that message, so the laptop's XFCE/X11 needs Sway/the compositor or
  the render/offscreen path. Tests:
  `desktop/tests/test_jawn_web_shell.py`, `t/2175-jawn-web-desktop-shell.t`.

- **jawn-web X11 host and control panel landed 2026-12-28:** `jawn-ui`
  gains an opt-in `x11` feature (`X11Window`, plain libX11) and the `jawn-web`
  host chooses it on an X11 session with no Wayland compositor, presenting the
  Manager page in a normal X11 window (pointer, keyboard, resize and close
  events mapped into the same `InputEvent`s as the Wayland adapter); the
  adapter also opens an XIM input method and maps its preedit callbacks and
  committed UTF-8 text to `InputEvent::Preedit`/`InputEvent::Text` (the
  content-process IPC carries `preedit` too); composition events expose the
  preedit/commit text in `data` as well as `detail`.
  `scripts/build_web.pl` builds the host with `x11` when libX11 is available;
  `jawn_web_shell` accepts `DISPLAY` as well as `WAYLAND_DISPLAY` and runs
  `jawn_web_panel.py` (the shared Qt `ControlPanel` plus tray, `--panel`/`--no-tray`,
  admin/console bridge action, single-instance focus) around the view. The
  laptop's XFCE/X11 session loaded the real Manager page through it (16 scripts,
  0 failures). Tests: `t/2101-jawn-ui-engine.t`, `t/2109-web-engine-build.t`,
  `desktop/tests/test_jawn_web_shell.py`.

- **X11 IME reaches the ibus bridge without session exports (job 00000770):**
  `x11.rs` `open_ime` gives a graphical session that exported no `XMODIFIERS`
  the ibus XIM bridge anyway: it tries `@im=ibus` first, then Xlib's built-in
  local XIM; when the session does export a value it is tried first and
  `@im=local` is the fallback if that server is not running. The house
  launcher half (`ime_setup.py` env defaults + detached `ibus-daemon -drxR`)
  landed in v0.1.7878; on the laptop `vivotop` the running `jawnos-desktop`
  now carries `XMODIFIERS=@im=ibus`/`GTK_IM_MODULE=ibus`/`QT_IM_MODULE=ibus`,
  `ibus-daemon -drxR`/`ibus-x11` run, and `xprop -root XIM_SERVERS` reports
  `@server=ibus` on `:0`. Tests: `x11.rs`
  `open_ime_tries_ibus_when_session_exports_no_xmodifiers` and
  `open_ime_honors_a_session_xmodifiers_before_the_local_fallback`.
  `docs/webengine-interface.md` carries the full note.

### A4.6/A4.5 five slices landed 2026-12-25

- **A4.6 jawnjs ES modules landed 2026-12-25 (job 00000053):** the parser and
  AST accept static `import`/`export` (default, named, namespace, re-export,
  `export *` and dynamic `import()`); `Runtime::set_module_loader` and
  `Runtime::eval_module` evaluate a module graph through the `ModuleLoader`
  seam with live bindings (environment import map plus export targets),
  namespace objects, cycles, error containment and the jawn-web module limits
  mirrored (64 modules, depth 16). Tests:
  `modules_import_export_live_bindings_and_namespaces` and
  `modules_reexports_cycles_dynamic_import_and_containment`.
- **A4.6 jawnjs class private fields and static semantics landed 2026-12-25
  (job 00000237):** per-class private brands isolate `#` fields, methods and
  getters (outside access refused); field initialization runs at the start of
  a base constructor and right after `super()` in a derived constructor; private
  brands work through generator methods. Tests:
  `class_private_fields_methods_and_getters_are_isolated_per_class` and
  `class_field_init_order_and_generators_use_private_brands`.
- **A4.6 jawnjs vendor and dos parse follow-ups landed 2026-12-25 (job 00000238):**
  computed object methods/accessors, mixed destructuring declarations, logical
  assignment (`||=`, `&&=`, `??=`) and `ParseOptions::vendor_bundle()`
  (600,000 tokens); `parse_corpus` reports 361/364 files parsing under explicit
  house/vendor budgets and three documented exclusions with reasons
  (`office/vendor/pdf.min.js` destructuring assignment;
  `office/vendor/pdf.worker.min.js` and `three.min.js` computed class member
  names).
- **A4.14 jawnjs vendor bundle parse gaps closed 2026-12-30 (job 00000892):**
  destructuring assignment expressions (`[a, b] = ...`, `({ a } = ...)`, elided
  targets `[, a]`), computed class member names (`[expr]() {}`, `get [expr]()`,
  static and instance fields) and the `**`/multiplicative precedence fix;
  runtime execution covers destructuring assignment slots. `parse_corpus` now
  reports 376/376 files parsing under the house/vendor budgets with 0 failed
  and 0 excluded (no vendor exclusions); tests
  `runtime::tests::{computed_class_member_names_are_evaluated_once,
  destructuring_assignment_expressions_assign_slots}`.
- **A4.6 jawnjs house WebUI full-page smoke expansion landed 2026-12-25
  (job 00000239):** `engine/crates/jawn-web/tests/a4_house_smoke.rs` parses 26
  representative scripts (form helpers `handlers.js`, `attributes.js`,
  `soft_keyboard.js`, `remote_input.js`, `taskbar/01_inputs.js`, `editor.js`,
  `notifications.js`, plus `universal.js` and the universal pages) and loads
  each under the DOM/native-jQuery shims on `jawnjs` with 0 unexplained
  failures.
- **A4.5/A4.7 per-machine runtime measurements landed 2026-12-25 (job 00000058):**
  `measure_page` and the preload runner report fps, idle CPU, PSS, idle wakeup
  and animation frames; the dev, Laptop and phone rows for `jawnjs` and `none`
  are recorded in §5 above.
### jawn-web laptop real-Manager measurement landed 2026-12-25

- **jawn-web real Manager on the laptop (job 00000249, 2026-12-25):** the
  laptop (XFCE/X11, no Wayland compositor) ran the adapter's render/offscreen
  path through the real ticket session: Manager 164 KB (title Laptop), bridge
  app_pubkey/app_sign/media_state ok with the desktop key, proxy WebSocket
  tunnel 101 with the page's tail, and a 1280×800 jawnjs load at 0.99 s wall /
  0.54 s CPU / ~147 MB max PSS / ~152 MB max RSS (14 scripts executed, 2
  failures: jQuery UI `toLowerCase` on a non-object — job 00000270 — and the
  Manager bundle interrupted by the watchdog — job 00000271). The host binary
  now installs `TcpTransport`/`NativeTlsTransport` after `Page::parse` (the
  library default was `OfflineTransport`, which failed every external asset),
  and the adapter rewrites the absolute `ws_url` through its `/__jawn_ws/`
  tunnel. The live host loop on the laptop needs a Wayland session (job
  00000272); same-day Qt tree: 103.67% of one core, 875.9 MB PSS, 1117.5 MB
  RSS (`webui_audit.pl`). Details: `docs/engine-a-compatibility.md` §1.

- **jawn-web host Wayland buffer backpressure landed 2026-12-25 (job 00000275):**
  `src/bin/jawn_web.rs` adds `present_frame`: when the compositor resizes the
  toplevel right after the first frame, the host waits briefly (polling up to
  500 ms in 16 ms steps) for the previous wl_shm buffer to be released and
  treats the not-yet-released reply as backpressure instead of exiting. The
  real Manager page in a jawn-web view on the table (1100x768, Sway) now stays
  up through its configure resize; remaining Manager bundle script failures
  are tracked by job 00000270/00000271.

### A4.7 real Manager page exit — live host loop landed 2026-12-26

The A4.7 real-page exit's live-host gap closed in five slices (job 00000335,
claim 00000356):

- **Host-loop async wakeups (slice 1).** `Page::next_wakeup_ms()` no longer
  looks only at timers. `XhrHub::has_pending()` and
  `WebSocketHub::needs_immediate_pump()`/`has_open_socket()` make a queued or
  streaming XHR, or a connecting/open/closing WebSocket, wake the loop: an
  immediate turn while an XHR fetches/streams or a socket connects/closes, and
  a poll every `ASYNC_POLL_MS` (50 ms) while a socket is open. A hidden page
  still sleeps until its next timer. This is what lets the Manager page's async
  bridge POST and live WebSocket deliver their events under the live
  Wayland/Android host loop with no page timer (`src/lib.rs`, `src/xhr.rs`,
  `src/websocket.rs`).
- **Shell and content views carry the typed route bridge (slice 2).**
  `desktop/jawnos_desktop/jawn_web_shell.py` `host_argv` and
  `desktop/jawnos_desktop/content_views.py` `jawn_web_host_argv` pass
  `--route-bridge` for the first-party Manager page, so `jawnos.route` answers
  through `scripts/engine_route_bridge.pl` in the live host (`JAWNOS_ROOT` is
  already set by both launchers). Tests: `desktop/tests/test_jawn_web_shell.py`,
  `desktop/tests/test_content_views.py`.
- **Live-loop integration tests (slices 3–4).**
  `engine/crates/jawn-web/tests/a47_real_page.rs` drives the real
  `TcpTransport` and WebSocket client against a loopback HTTP + WebSocket
  server through the same sleep/pump loop the hosts use:
  `pending_xhr_and_websocket_wake_the_live_host_loop` shows a page with no
  timer still wakes, streams the async bridge response (`bridge-ok`), receives
  a WebSocket text frame (`hello-ws`) and settles idle once the socket closes;
  `real_manager_live_host_loop_boots_with_route_bridge_socket_and_timer` boots
  a Manager-shaped page with the typed `jawnos.route` bridge, the async bridge
  XHR, the live socket and a `setTimeout`, with zero script failures and zero
  contained pump panics.
- **Harness and measurement (slice 5).** `real_page_check` in
  `scripts/jawn_web_harness.pl` now describes and runs the live-loop real
  Manager exit (`a47_real_page`, 5 tests) and reports PASS for `jawnjs`
  (SHIM-NEEDED for `none`). Dev-box run 2026-12-26: 5 passed; the recorded
  real-page measurement is `{"machine":"dev","backend":"default",
  "startup_ms":4.564,"frame_ms":4.455,"active_ms":22.276,"frames":5,
  "cpu_ms":70.000,"rss_kb":63204}`. **Table device run (2026-12-26,
  JawnOS compositor `wayland-0`):** the harness `real_page_check` row is PASS
  on `jawnjs`; `a47_real_page` passed 5 tests with the recorded measurement
  `{"machine":"table","backend":"default","startup_ms":4.357,
  "frame_ms":4.138,"active_ms":20.689,"frames":5,"cpu_ms":50.000,
  "rss_kb":42388}`; and the real Manager page through
  `desktop/jawnos_desktop/jawn_web_shell.py --runtime jawnjs --seconds 20` ran
  16 scripts with 0 failures and no pump errors for the full 20 s live host
  run. **Laptop device run (2026-12-26, `vivotop`):** installed Sway 1.12
  and ran a headless Sway session (`WLR_BACKENDS=headless`, `wayland-1`); the
  harness `real_page_check` row is PASS on `jawnjs`, `a47_real_page` passed 5
  tests with the recorded measurement `{"machine":"vivotop","backend":"default",
  "startup_ms":3.380,"frame_ms":3.234,"active_ms":16.168,"frames":5,
  "cpu_ms":70.000,"rss_kb":84824}`, and the real Manager page through
  `desktop/jawnos_desktop/jawn_web_shell.py --runtime jawnjs --seconds 20` ran
  16 scripts with 0 failures for the 20 s live host run; while the Manager
  companion animation ran the host sampled 990 CPU ticks over 10 s (~99% of
  one core), PSS 864 MB and RSS 867 MB (the known first-paint/companion cost,
  job 00000294). **Phone device run (2026-12-26, SM-S721W, app 1554 /
  0.118.556):** the real Manager page through `JawnNativeWebActivity` on the
  phone's Android host logged `native web: loadHtml=1` on successive 30 s
  refreshes (activity resumed, SurfaceView layer present), with the durable
  phone runner row `{"machine":"phone","mode":"base","runtime":"jawnjs",
  "backend":"jawnjs","startup_ms":0.353,"frame_ms":0.135,"active_ms":4.062,
  "fps":7386.106,"frames":30,"cpu_ms":0.000,"idle_cpu_ms":0.000,
  "rss_kb":17852,"pss_kb":15565,"idle_wakeup_ms":null,
  "animation_frames":false,"jquery_enabled":true,"scripts_run":1,
  "script_failures":0,"runner":"android-preload"}`; the live activity
  measured ~108,634 kB PSS / ~195,673 kB RSS and 38 CPU ticks over 10 s (whole
  app process). Two blockers found and posted: job 00000381 (a stale WebView
  `jawnos_president` cookie for `127.0.0.1` causes 401 `cookie-unreadable`
  and the clear does not stick; the run used a temporary
  `loopback_manager: false` so the domain ticket minted a fresh cookie, then
  restored the config) and job 00000382 (the Android host discards
  `ScriptReport.failures`; the desktop host run of the same page reports 0).

### A4.10.0 jawnjs REPL support landed 2026-12-25

- **A4.10.0 jawnjs REPL support landed 2026-12-25 (claim 00000066):**
  `Runtime::inspect` / `inspect_with_limits` prints values with quoted strings,
  arrays, objects, Map/Set/Weak collections, Date/RegExp/Promise/functions,
  accessors, cycles, and depth/item/character caps. `ConsoleLevel` and
  `ConsoleLine` with `take_console_entries`/`take_console_lines`,
  `clear_console_lines`, `set_console_limits`, `console_dropped`, and
  `console.info`/`warn`/`error`/`debug` give a REPL a bounded, drainable
  console. `interrupt_handle`/`interrupt`/`clear_interrupt`/`is_interrupted`
  and a `tick` check stop the current eval with `script interrupted` while
  globals persist. `JsError` gains `line`, `column`, `incomplete`,
  `with_location`, `with_incomplete` and `is_incomplete`; the lexer adds
  `TokenSpan`/`tokenize_with_spans` with column tracking, the parser adds
  `new_with_spans`/`error_at_token` and marks end-of-input failures incomplete
  (a nested EOF statement is now an incomplete-input error).
  `examples/runtime_probe.rs` adds six rows (100/100). Tests:
  `inspect_formats_values_collections_cycles_and_caps`,
  `console_levels_drain_and_limits_hold`,
  `interrupt_stops_the_current_eval_and_keeps_globals`,
  `parse_errors_carry_location_and_incomplete_input` and
  `t/2182-jawnjs-console-repl.t`.

### A4.10 — jawnjs Terminal console REPL (2026-12-25)

**Question:** what does `jawnjs` need to drive an interactive Terminal console?
**Answer:** a bounded REPL driver over one persistent `jawnjs::Runtime` (A4.10.0
landed the additive surface: `inspect`, console levels/drain, interrupt and
parse locations with an incomplete-input result), surfaced through `jawn-web`
and a Manager Terminal JS console mode, first-party only.

**Slices:**

- **A4.10.1 — `jawnjs` REPL driver.** `engine/crates/jawnjs/src/repl.rs`
  (`Repl`, `ReplOutcome`): one persistent `Runtime`, evaluate a line, continue
  an incomplete input (`JsError::is_incomplete`), inspect the value, drain
  console lines with levels and dropped count, interrupt a runaway turn and
  format errors with line/column. `examples/jawnjs_repl.rs` runs it on stdin.
  Tests and runtime_probe rows.
- **A4.10.2 — `jawn-web` console seam.** Expose the REPL/console surface
  through the `JsRuntime`/`jawnjs` backend and `Page` so a first-party host can
  open a JS console, with a `jawn-web` console entry point and policy gating.
- **A4.10.3 — Terminal JS console mode.** A manager Terminal console mode that
  sends a line to the engine console route/action and renders the result,
  console output and errors, keeping the pty terminal intact.
- **A4.10.4 — Policy, capability gate, help and translation.** The console is
  admitted only for a first-party page/tab on its own origin; budgets and caps
  hold; the Terminal help topic and translated labels cover it.
- **A4.10.5 — Tests, measurements and docs.** Pin the REPL/console behaviour in
  `t/` tests, record startup/CPU/RSS/PSS and frame responsiveness, and update
  `docs/compositor-backed-engine.md` and `docs/engine-a-compatibility.md`.
- **A4.10.6 — pty-backed Terminal session.** `scripts/build_web.pl` stages
  `perl/web/jawn-web-console`; the Terminal's settings panel opens it as a
  `kind => 'js'` pty session on this machine, shown in the Shell view and the
  Open sessions list.

**A4.10 exit:** a first-party Terminal console evaluates JS lines with
inspection, continuation, console drain and interrupt; an untrusted page has no
console; errors carry line/column; tests, measurements and docs are green.

**Landed 2026-12-25 — A4.10.1 `jawnjs` REPL driver (job 00000289):**

- `engine/crates/jawnjs/src/repl.rs` adds `Repl` (persistent `Runtime` + pending
  input buffer) and `ReplTurn`/`ReplError`: one `evaluate(line)` call keeps an
  incomplete statement for more lines, returns the inspected completion value,
  drains console entries with their levels and dropped count, names parse errors
  with line/column, and exposes the shared interrupt handle for a runaway eval
  while globals persist. Input, console and inspect output are capped.
  `examples/jawnjs_repl.rs` runs the prompt on stdin; `lib.rs` exports
  `Repl`/`ReplTurn`/`ReplError`; `runtime_probe.rs` adds four rows (106/106).
  Tests: `engine/crates/jawnjs/tests/a410_repl.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.2 `jawn-web` console seam landed 2026-12-25 (job 00000290):** the
  `JsRuntime` seam gains additive console methods (`inspect`,
  `take_console_entries` returning lines with `JsConsoleLevel` and a dropped
  count, `interrupt_handle`) and `JsError` gains `line`/`column`/`incomplete`
  (`with_location`, `with_incomplete`, `is_incomplete`). `JawnJsRuntime`
  implements them over `SharedRuntime` (`inspect`, `take_console_entries`,
  `interrupt_handle` passthroughs in `jawnjs/src/threads.rs`) and maps the
  jawnjs location/flags. `src/console.rs` adds `Console`, `ConsoleTurn` and
  `ConsoleError`; `Page::console_eval` with `PagePolicy::allows_console_for`
  admits only a first-party page on its http(s) origin.
  `src/bin/jawn_web_console.rs` (bin `jawn-web-console`,
  `required-features = ["jawnjs"]`) is the first-party console entry point.
  Tests: `engine/crates/jawn-web/tests/a410_console.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.3 Terminal JS console mode landed 2026-12-25 (job 00000291):**
  `jawnjs` gains `set_console_admission` and the page host
  `__jawn_console_eval` / `__jawn_console_reset` (bounded console input,
  inspected value, console lines with levels and dropped count, located
  errors, incomplete continuation); `Page::run_page` admits it only for a
  first-party page on its own http(s) origin. The Terminal has a JS console
  view/tab (`templates/terminal/body.html.ep`, `03_js_console.js`,
  `manager_misc9.pm` view allowlist) that evaluates a line through the host
  when present or falls back to page eval, renders the inspected value,
  console lines and located errors, tracks continuation and history, clears
  and resets, and keeps the pty Shell view intact. `console_router.js`
  `terminalJs` uses the host console when present. Tests:
  `engine/crates/jawn-web/tests/a410_console.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.4 Console policy, capability gate and help landed 2026-12-25
  (job 00000292):** `PagePolicy` gains `console_origins` and
  `allow_console_origin`, so `allows_console_for` admits only a first-party
  page on an allowed http(s) origin (empty means its own origin). The host
  capability record (`runtime_capabilities_json`) reports `"console":true`
  only on a build with the `jawnjs` feature (`backend::console_capable`). The
  Terminal help topic in `perl/help/topics_web.pl` describes the JS console
  view, its continuation, history and Clear in the on-screen words; the new UI
  strings use `subs::ui`/`jawnosT` for on-demand translation. Tests:
  `engine/crates/jawn-web/tests/a410_console.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.5 A4.10 exit tests, measurements and docs landed 2026-12-25
  (job 00000293):** the exit is pinned by
  `a410_exit_first_party_console_round_trip_and_untrusted_refusal` plus the
  A4.10.1–A4.10.4 tests: a first-party page console evaluates lines with
  inspection, continuation, console drain and interrupt; an untrusted or
  pinned-away origin has no console host; errors carry line/column. The
  console binary and per-machine page rows are recorded in §5
  (`### A4.10 console measurements (2026-12-25)`). Tests:
  `engine/crates/jawn-web/tests/a410_console.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.6 pty-backed Terminal JS console session landed 2026-12-25
  (job 00000305):** `scripts/build_web.pl` stages the console REPL as
  `perl/web/jawn-web-console` (`--bin jawn-web-console --features jawnjs`,
  `--check` and `--if-stale` cover it). `Part37.pm` learns `kind => 'js'`:
  `terminal_shell_clean` admits it only for the local machine,
  `terminal_shell_label` names it "JawnJS console", `terminal_session_start`
  runs `./perl/web/jawn-web-console` in a sane pty (or prints a not-staged
  message), and the session list/status messages carry the kind.
  `manager_ws.pm` forwards `kind` on `terminal_open`/`terminal_local`;
  `GET /manager/terminal` accepts `session_kind`, seeds the shell label and
  passes it through, and open-session rows carry `data-kind`. The Terminal UI
  adds a JawnJS console button under This machine, keeps the kind on windows
  opened from the session list, marks the console current in the status, and
  `jawn-web-console` prints the `jawnjs>` prompt and strips pty key escapes
  from a line. Tests: `t/2109-web-engine-build.t` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.7 pty console Ctrl+C/Ctrl+D landed 2026-12-25 (job 00000338):**
  `engine/crates/jawn-web/src/bin/jawn_web_console.rs` installs a SIGINT
  handler (the session is no longer killed by an interrupt), reads stdin on
  its own thread and watches for the flag while an eval runs: Ctrl+C sets the
  runtime interrupt handle so a runaway line stops with `script interrupted`
  and globals persist, while at the prompt Ctrl+C drops the pending line and
  redraws `jawnjs> `; Ctrl+D/EOF (including a canonical partial line without
  a newline) closes the session. The Terminal help topic and the pty test in
  `t/2185-jawnjs-repl-terminal-console.t` cover it.
### A4.6/A4.4 real Manager page fixes landed 2026-12-25 (jobs 00000270, 00000271)

- **A4.6 jawnjs real Manager page fixes landed 2026-12-25 (job 00000270):**
  `engine/crates/jawnjs/src/runtime.rs` hoists `var` bindings to their
  function/module/global scope (`collect_var_names`, `var_scope`/`var_env`) so
  an assignment before a trailing `var` keeps its value and a `catch` block's
  `var` binds in the enclosing function; `src/lexer.rs` allows a regex literal
  after a `)` closing an `if`/`while`/`for` head; `src/dom_bindings.rs` builds
  `element.style` from a `styleProto` with camelCase accessors (jawnjs has no
  `Proxy`) and merges `userAgent`/`language`/`platform` into an existing
  `navigator` shim. The vendored `public/js/jquery.js` + `jquery-ui.js` load
  under jawnjs. Tests: `var_declarations_hoist_to_their_function_scope`,
  `regex_literal_may_start_a_statement_after_a_control_flow_head`,
  `slash_after_an_expression_is_division_not_a_regex`, `jquery_ui_loads_under_jawnjs`
  and `t/2177-jawnjs-real-manager-fixes.t`.
- **A4.6 house parse budget covers the real Manager bundle landed 2026-12-25
  (job 00000271):** `ParseOptions::house()` is 8 MB / 2,000,000 tokens (the real
  Manager bundle is ~3.4 MB / ~1.01M tokens); `Parser::err` names the token
  index; `src/watchdog.rs` no longer classifies a parse-budget refusal as a
  watchdog stop and `src/scripts.rs` appends the real error to a watchdog
  failure. Tests: `house_parse_budget_covers_the_real_manager_bundle`,
  `parse_budget_errors_are_not_watchdog_stops`, `scripts/jawn_web_harness.pl`
  row `real_manager_js`.

### A4.4 Guide companion on jawn-web and the compositor landed 2026-12-25 (job 00000283)

- **A4.6 jawnjs real-page gaps fixed for the Guide companion:**
  `engine/crates/jawnjs/src/runtime.rs` treats computed string keys starting
  with `#` (`obj['#thejawn_companion']`) as ordinary properties (the
  private-name error now fires only for unrewritten
  `MemberProp::Named("#...")`), parses negative numbers in `JSON.parse` (the
  `getBoundingClientRect` JSON), implements `RegExp.prototype.exec`/`test`
  `lastIndex` advance for `g`/`y` regexes (the `persona_canvas.js` path-bbox
  loop), resets the step budget in `call_global`/`drain_jobs`, and makes
  `String.prototype.toString`/`valueOf` return the string;
  `engine/crates/jawnjs/src/regex.rs` parses the `y` flag.
- **A4.3/A4.6 jawn-web shims and limits for the real Manager page:**
  `engine/crates/jawn-web-host/src/dom_bindings.rs` exposes
  `getComputedStyle().getPropertyValue` (kebab and `--custom` names),
  `document.elementFromPoint`/`elementsFromPoint` (host hit test over
  `Dom::element_at_point`), and the `hidden` attribute as UA `display:none`;
  `style.rs`/`layout.rs` resolve `height: N%` against the containing block,
  keep a fixed height from growing to overflowing children, include
  `Position::Fixed` in positioned containing blocks and anchor fixed boxes to
  the viewport; `timers.rs` makes `clearTimeout(0/null/NaN)` and
  `cancelAnimationFrame(0)` no-ops; `runtime.rs`/`jawnjs_backend.rs` add
  `JsRuntime::collect_garbage`/`set_heap_objects` and `lib.rs`/`scripts.rs`
  collect garbage at script and pump turn boundaries; `policy.rs` raises
  first-party budgets (500M steps / 30 s per script / 120 s per turn /
  2,000,000 heap objects) for the real bundle. On the table the full Manager
  page runs with 0 script failures and the companion boots, attaches its
  72x86 canvas and paints (`alpha=4936`), visible in the presented frame.
  Tests: `global_regexp_exec_and_test_advance_last_index`,
  `each_top_level_turn_gets_a_fresh_step_budget`,
  `string_to_string_and_value_of_return_the_string`,
  `get_computed_style_offers_get_property_value_and_custom_properties`,
  `elements_from_point_returns_the_hit_stack`,
  `hidden_attribute_maps_to_display_none`,
  `percentage_and_fixed_heights_hold_the_companion_box`,
  `clearing_a_never_set_timer_is_a_noop`.
- **Still open:** the native layer-shell overlay on the compositor session
  remains to be verified live (the table runs Sway; job 00000131).
  The two post-10 s pump errors (`TypeError: value is not a function`) from the
  full Manager page no longer reproduce after the 2026-12-25 host/companion
  presentation fixes (jobs 00000304/00000337), and the live pump path is now
  contained and regression-tested (job 00000294, landed 2026-12-26):
  `Page::pump_async_at` (`engine/crates/jawn-web-host/src/lib.rs:1229`) catches each
  timer/rAF/XHR/WebSocket/jobs callback throw per turn, labels its source
  (`[timer]`, `[raf]`, `[xhr]`, `[websocket]`, `[jobs]`), keeps sibling due
  callbacks, later events and turn-end GC running, and returns the labelled
  error after the turn so the host bin still logs `jawn-web: pump: ...`; a
  contained page throw is not a host panic/crash. Test:
  `ready_exception_timer_throw_is_contained_and_does_not_starve_siblings` in
  `engine/crates/jawn-web/tests/a47_real_page.rs` (jawnjs; 6 a47 + 822 jawn-web
  lib tests pass). The remaining jawnjs first-paint/companion animation CPU
  cost on the real Manager page is the separate performance follow-up
  job 00000397.
### A7 breadth and compatibility harness landed 2026-12-25 (jobs 00000218-00000221, 00000223)

- **A7 WebAudio breadth landed 2026-12-25:** `audio.rs` adds
  `DynamicsCompressor`, `Convolver`, `ChannelMerger`/`ChannelSplitter` and
  spatial `Panner` nodes with hosts and shim, and `render_stereo` is
  stereo-aware so `StereoPanner` gains apply per channel; `OfflineAudioContext`
  is tracked. Tests in `audio` and `t/2181-jawn-web-a7-testing-next5.t`.
- **A7 media breadth landed 2026-12-25:** `media.rs` adds the remaining media
  events (`loadeddata`, `durationchange`, `canplaythrough`, `waiting`,
  `stalled`, `suspend`, `abort`, `emptied`, `progress`), `defaultPlaybackRate`
  and the seam `codec` in the state/frame JSON, active cue lines for overlay
  rendering and the matching hosts/shim. Tests in `media` and
  `t/2181-jawn-web-a7-testing-next5.t`.
- **A7 RTC breadth landed 2026-12-25:** `rtc.rs` wires
  `DataChannelReliability` through the createDataChannel host and shim
  (`maxRetransmits`/`maxPacketLifeTime`/`protocol`), adds a DTMF sender and
  the `RtcTransport` native seam with `RecordingRtcTransport`. Tests in `rtc`
  and `t/2181-jawn-web-a7-testing-next5.t`.
- **A7 WebGL breadth landed 2026-12-25:** `webgl.rs` adds stencil
  function/ops/mask/clear, `polygonOffset` and `lineWidth` with hosts and shim,
  and documents the WebGL2 entry points and the software raster seam. Tests in
  `webgl` and `t/2181-jawn-web-a7-testing-next5.t`.
- **A7 compatibility harness landed 2026-12-25:**
  `engine/crates/jawn-web/tests/a7_compat_harness.rs` runs one runtime page per
  A7 matrix row against a reference oracle (`a7_compat_matrix_rows_report_pass_or_shim`);
  `scripts/jawn_web_harness.pl` carries the six `a7_*` rows and `a7_matrix`
  run; rows report PASS or SHIM-NEEDED (`get_user_media`), never FAIL.
- **JawnOS compositor host frames landed 2026-12-25 (job 00000304):**
  `engine/crates/jawn-ui/src/wayland.rs` presents every frame with full-buffer
  damage (each present allocates a fresh wl_shm buffer, so partial damage left
  the rest blank), keeps the released `wl_buffer`/pool mapped until the next
  present replaces them (destroying on release left the window blank on the
  JawnOS compositor), and the `jawn-web` host consumes the pending configure
  `take_resize` after `WaylandWindow::open` so the first frame is not replaced
  immediately by a duplicate present.
  `engine/crates/jawn-web/src/bin/jawn_web.rs` consumes the DOM invalidation
  after each rendered frame (and refreshes styles when style invalidation is
  queued), ending the idle re-render loop that pinned a CPU core. Verified on
  the table's JawnOS compositor session (`wayland-0`, 956x516 window): the
  minimal red page and `jawn-ui-host` now appear in the compositor screenshot
  and `snapshot`; before the fix the window showed only the compositor
  background. Tests:
  `releasing_a_buffer_clears_the_in_flight_flag_and_keeps_it_mapped`,
  `host_frame_and_take_invalidation_clears_the_dirty_flag`; the crate's Wayland
  unit tests pass (`cargo test -p jawn-ui --lib`, 104 tests).
- **JawnOS compositor host buffer reuse landed 2026-12-25 (job 00000337):**
  `engine/crates/jawn-ui/src/wayland.rs` keeps one wl_shm buffer/pool per
  window size and rewrites its pixels after the previous release (allocating
  anew only when the frame size changes), with full-buffer damage on every
  commit. The JawnOS compositor showed the first buffer but left the window
  blank/white when a second frame attached a new `wl_buffer` on the same xdg
  surface (GTK reuses its `wl_buffer`). Verified on the table's compositor
  with a two-frame page (red to green+blue after 700 ms): the second frame
  appears in the compositor screenshot and snapshot. Tests:
  `a_same_size_present_reuses_the_buffer_and_a_resize_allocates`.

### A3 CSS breadth landed 2026-12-25 (job 00000303)

- **A3 CSS breadth landed 2026-12-25 (job 00000303):** `style.rs` adds
  `object-fit`, `object-position`, `background-clip`, `tab-size` and `hyphens`;
  `layout.rs` paints replaced elements with object-fit positioning, clips the
  background colour to the chosen box and expands/strips text; `text.rs` adds
  `expand_tabs`. Tests in the crate and `t/2186-jawn-web-a3-css-breadth.t`.

### Thumb-scale render parity landed 2026-12-28 (slice 00000599)

A live parity render of the fixed `*_thumb` scale on the table matched Qt
WebEngine 6.12 and WebKitGTK 2.54.2 after four jawn-web gaps were closed:
`style.rs` resolves nested custom properties (`--jawnos-corner:
var(--corner_radius, 12px)`) and `calc()` `border-radius` tokens (split on
top-level whitespace), `css.rs` keeps commas inside `:where(...)` selector
lists whole instead of leaking `img[class*="thumb"]` as a top-level selector,
`layout.rs` centres an `object-fit: cover` crop when the drawn rectangle is
larger than the box, and `jawn-ui`'s `Node::clip_radii` / `rounded_row_insets`
mask the picture inside the rounded frame. Tests:
`t/2263-jawn-web-thumb-parity.t` and the new crate unit tests.

### jawn-web live host dynamic chunks landed 2026-12-29 (slice 00000623)

The live `host` loop (`engine/crates/jawn-web/src/bin/jawn_web.rs`) and the
isolated content process's `pump_document`
(`engine/crates/jawn-web-host/src/content_process.rs`) now call `Page::pump_page`
each JS turn. `pump_page` pumps async work, then dynamic scripts/stylesheets, and
loops while dynamic assets touched the page so onload promises (lazy chunk
mounts, `console_router.js`) and their timers drain before the host sleeps.
This fixes console commands (`webuiDiag`, `webuiDom`, `startMenu`) and lazy app
chunks on the live Manager page. Tests:
`pump_page_drains_async_work_started_by_a_dynamic_script` and
`t/2267-jawn-web-host-dynamic-chunks.t`.

### jawn-web DOM replaceChild for the start menu landed 2026-12-29 (slice 00000623)

The live check after the dynamic-chunk pump exposed the next start-menu blocker:
`startMenuRender` calls jQuery's `replaceWith`, and external jQuery ends in
`parent.replaceChild(e, this)`. `dom_bindings.rs` implemented `replaceWith`
but not `replaceChild`, so the menu XHR callback threw `replaceChild is not
a function` and never showed the panel. The DOM shim now implements
`replaceChild(child, oldChild)` (expanding a DocumentFragment in order,
inserting before the old child and removing it). Tests:
`jawnjs_replace_child_swaps_in_a_fragment` and
`t/2268-jawn-web-dom-replace-child.t`.

**jawnjs Array.prototype.sort/splice properties and createElementNS landed 2026-12-29 (slice 00000623):** the same live check exposed two more page gaps:
external jQuery's `uniqueSort` captures `Array.prototype.sort`/`splice` at load,
and jawnjs only synthesized them in method-call position (`typeof [].sort` was
undefined), so `startMenuSort` stopped on `sort is not a function`; both are now
real native functions generic over array-like objects. The companion face also
calls `document.createElementNS`, so the DOM shim now exposes it beside
`createElement` with a `namespaceURI`. Tests:
`t/2269-jawnjs-array-proto-sort.t`.

### A7 WebP lossless decode landed 2026-12-26 (job 00000336)

`engine/crates/jawn-web-dom/src/image_decode.rs` now decodes full VP8L lossless
WebP: predictor, cross-colour, subtract-green and colour-indexing transforms
(including palette delta coding and pixel bundling), LZ77 backward copies, the
colour cache and meta Huffman groups, verified pixel-for-pixel against libwebp
on real encoder fixtures in `engine/crates/jawn-web/tests/fixtures/webp/`
(`tests/a7_webp_decode.rs`). Lossy VP8 chunks remain open under job 00000336.

### A7 WebP lossy VP8 decode landed 2026-12-26 (job 00000360)

`engine/crates/jawn-web-dom/src/image_decode/vp8.rs` decodes VP8 keyframe lossy
WebP chunks: arithmetic partitions, headers, 4x4/8x8/16x16 intra prediction,
inverse DCT/WHT, loop filter, libwebp fancy chroma upsampling and fixed-point
YUV-to-RGB, with the RFC 6386 probability tables in `vp8_tables.rs`. Real
libwebp lossy fixtures match libwebp RGBA pixel-for-pixel (max channel diff 0)
in `tests/a7_webp_decode.rs`. Inter frames and VP8X/alpha lossy files remain
unsupported.
### A6 live isolation landed 2026-12-26

- **A6 guest Linux namespace isolation landed 2026-12-26 (job 00000311):**
  `enforce_sandbox_in_process` now applies the profile's `SandboxIsolation`
  on Linux: `unshare` with `CLONE_NEWUSER`/`CLONE_NEWPID`/`CLONE_NEWNS`
  (plus `CLONE_NEWNET` when `network` is false), `setgroups` deny and
  uid/gid maps written to `/proc/self/{uid,gid}_map` from stack buffers so
  the calls stay usable between `fork` and `exec`, and a private
  (`MS_REC|MS_PRIVATE`) mount root. Non-Linux Unix and non-Unix profiles
  that request namespaces fail closed with `SandboxEnforcement`. Tests:
  `isolation_flags_follow_the_sandbox_profile`,
  `user_namespace_isolation_is_enforced_in_a_forked_child` (a forked child,
  because `CLONE_NEWUSER` needs a single-threaded caller; skips cleanly when
  the kernel refuses unprivileged user namespaces) and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: seccomp filter and
  `pivot_root` root-filesystem confinement, and the live host still does not
  drive `ProcessHost` for untrusted pages.

- **A4.4 house CSS/display policy caps landed 2026-12-26 (job 00000357):**
  `HOUSE_STYLESHEET` now keeps `html, body` scrollable (`overflow: auto`),
  sets the body font to 14px and hides 1 px `img`/`iframe`/`embed`/`object`
  tracking pixels; when the house stylesheet is installed, `apply_house_caps`
  (`style.rs`) enforces the `HOUSE_MIN_FONT_SCALE` floor (14 px), downgrades
  `position: fixed` overlays to `static` and hides replaced elements resolved
  to 1 px. First-party pages (no house sheet) keep their author styles. Tests:
  `engine/crates/jawn-web/tests/a4_house_css_caps.rs` and
  `t/2204-jawn-web-a4-house-css.t`.

- **A4.4 policy refusal matrix landed 2026-12-26 (job 00000357):**
  `engine/crates/jawn-web/tests/a4_policy_refusals.rs` pins one refusal per
  house policy: third-party and script cookies (house `CookieJar`), over-quota
  and disallowed storage, the untrusted route bridge, the timer cap and delay
  clamp, the DOM node cap (parse truncation and refused growth), the network
  body cap, the privacy-filtered console and the stylesheet caps. Tests:
  `t/2205-jawn-web-a4-policy-refusals.t` and the crate test.

- **A4.5 fuzz/soak corpus landed 2026-12-26 (job 00000357):**
  `engine/crates/jawn-web/tests/a4_fuzz_soak.rs` runs a deterministic LCG
  mutation corpus (256 malformed HTML/script variants) through parse/scene/
  frame/scripts without a panic, refuses hostile host-boundary arguments
  (`validate_host_name`/`validate_host_string` NUL/oversize and the
  re-entrancy depth cap) and drives a long-running page with a one-shot timer
  to idle at rest (`next_wakeup_ms` None, `has_animation_frames` false, hidden
  view zero wakeups). Tests: `t/2206-jawn-web-a4-fuzz-soak.t`.

- **A4.5 jawn-oracle per-page baselines and protocol-screen sweep landed
  2026-12-26 (job 00000357):** `qa/ui/oracle_baselines.pl` runs the jawn-web
  oracle probe on the clean/dirty/charm HTML fixtures and the built-in
  `ui-clock` protocol UiState screen (`--sweep`; more screens with `--state
  FILE`), records each page's finding rules and counts into
  `qa/ui/baselines/jawn-web.json` (`--record`) and checks them (`--check`).
  Tests: `t/2207-jawn-web-a4-oracle-baselines.t`.

- **A4.6 jawnjs first-turn cost and single-lock member lookup landed
  2026-12-26 (job 00000357):** `Runtime::read_member` shares one heap lock
  per prototype level for accessor, data and prototype lookup and
  `write_member` for accessor and prototype, halving the per-level lock
  acquisitions on the hot property path; `engine/crates/jawnjs/tests/
  a46_first_turn.rs` records a bundle-sized script's parse/eval time (27 KB,
  ~200 ms in a debug build on dev) with a generous bound and checks accessor,
  prototype, array, map, function and inherited-setter resolution. Tests:
  `t/2208-jawnjs-a46-first-turn.t`.

### A6 live confinement landed 2026-12-26

- **A6 seccomp and pivot_root confinement landed 2026-12-26 (job 00000311):**
  `enforce_sandbox_in_process` confines the guest's filesystem and syscalls
  on Linux after the namespace unshare: when `isolation.mount` is set it
  mounts a fresh tmpfs root, binds `filesystem_read_roots` read-only and a
  best-effort `/dev/null`, `pivot_root`s into it (via `SYS_pivot_root`) and
  detaches `/oldroot`; any failure returns `SandboxEnforcement` (fail
  closed). After `no_new_privs` it installs a classic seccomp-bpf allowlist
  on x86_64 (memory, stdio, time, signal, futex, file-read and process-info
  syscalls, plus socket syscalls only when `network` is true) with
  `SECCOMP_RET_ERRNO(EPERM)` for everything else, so `fork`, `execve`,
  `ptrace`, `mount`, `unshare` and sockets on a `network: false` profile are
  refused. Tests:
  `seccomp_filter_blocks_unlisted_syscalls_in_a_forked_child`,
  `mount_isolation_pivots_to_a_minimal_root_in_a_forked_child` and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: wiring `ProcessHost`
  into the live host for untrusted pages and the update-cadence hook.

### A6 live host content-process wiring landed 2026-12-26

- **A6 live host content-process wiring landed 2026-12-26 (job 00000311):**
  `ipc.rs` adds `Capture { window_id }` and `Pixels { window_id, sequence,
  width, height, format, data }` (base64 RGB24) messages. `content_process.rs`
  renders each window to RGB24 (shipping pixels only when the base64 line fits
  `MAX_IPC_LINE_BYTES`), answers `Capture` with `Pixels`, and adds
  `WindowContentHost`/`ContentHostStep`: it opens a view through `ProcessHost`,
  spawns the guest, handshakes, sends `Surface`/`Navigate`, forwards input,
  captures rendered frames as RGB bytes and restarts a crashed guest after
  the supervisor's backoff (re-navigating the window). `bin/jawn_web.rs`
  `host` mode routes untrusted (`!first_party`) pages through
  `WindowContentHost` and presents the captured frames in the Wayland
  toplevel; first-party Manager views keep the in-process script path because
  page scripts are not executed in the content process yet. Tests:
  `capture_replies_with_rgb_pixels_for_a_navigated_window`,
  `window_content_host_captures_frames_and_restarts_after_a_crash` and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: update-cadence hook,
  script execution in the content process, and the desktop shell's untrusted
  route.

### Next five engine slices landed 2026-12-26 (job 00000372)

- **A6.4 update cadence landed 2026-12-26:** `update.rs` gains the staged-host
  channel (`staged_host_manifest`, `write_manifest_sidecar`,
  `read_manifest_sidecar`, `check_staged_host`, `apply_staged_host_update`,
  `rollback_staged_host`); `scripts/build_web.pl` writes the
  `perl/web/jawn-web.update` sidecar from VERSION, the channel and the staged
  binary's sha256/size; `examples/jawn_web_update.rs` is the `--check` /
  `--apply` / `--rollback` CLI. Tests: `tests/a6_update_cadence.rs` and
  `t/2210-jawn-web-a6-update-cadence.t`.

- **A9.1 live AT-SPI bridge landed 2026-12-26:** `src/atspi_bridge.rs` adds a
  dependency-free D-Bus wire codec (`DbusMessage`/`DbusValue`), the EXTERNAL
  auth handshake, `BusConnection`/`connect_atspi_bus`/`serve` and an
  `AtspiBridge` over the `AtspiWalker` answering Accessible (children, role,
  name, state, interfaces, parent/application), Action (actions, DoAction),
  Component, Text and Properties calls. Tests: `tests/a9_atspi_bridge.rs`
  (object tree and a scripted bus socket) and `t/2211-jawn-web-a9-atspi-bridge.t`.

- **A10 harness recorded rows landed 2026-12-26:** the six executed jawnjs
  rows (`script_lifecycle`, `event_loop`, `dom_forms_events`,
  `fetch_xhr_websocket`, `storage_cookies`, `promises_timers_modules`) are
  recorded PASS in `scripts/jawn_web_harness.pl` (the `none` fallback stays
  SHIM-NEEDED); `t/2127-jawn-web-a4-exit.t` pins them.

- **A11.2 live-host measurement landed 2026-12-26:** `jawn_web_shell.py` adds
  `sample_host` (/proc CPU ticks, RSS/PSS, context-switch wakeups against the
  roadmap targets) and the `--measure-pid` JSON CLI; `scripts/webui_audit.pl`
  gains `--jawn-web-pid N` and reports `jawn_web_live`. Tests:
  `desktop/tests/test_jawn_web_shell.py` and `t/2212-jawn-web-a11-live-measure.t`.

- **A11.3 default flip landed 2026-12-26:** the `NOT_READY` gate is empty
  (jawn-web is verified for a saved choice); `engine.py` adds
  `default_engine`/`legacy_fallback_order`/`flip_default`/`rollback_default`/
  `engine_for_launch`, and `desktop/jawnos-desktop` `choose_engine` rolls a
  saved jawn-web back to the legacy default when its staged host is
  unavailable. Rollback is saving `engine=qt` or `webkit`. Tests:
  `desktop/tests/test_jawn_web_runtime.py` and `t/2213-jawn-web-a11-default-flip.t`.

- **A11.5 seam capability/degradation report from the real staged host (job 00000315,
  2027-01-02):** the staged `perl/web/jawn-web` (`--capabilities`: `jsBackends`
  `[none, jawnjs]`, `auto` `jawnjs`, `reserved` `[v8]`, `capabilities` `[threads]`, `console`
  true) drives `engine.probe_jawn_web` -> `jawn_web_feature_report` rows (`host`,
  `js_runtime` selected `jawnjs`, `console`, `threads` all available) ->
  `declared_capabilities('jawn-web', record)` floor (`bridge`/`console`/`downloads`/`profiles`/
  `threads`/`webauthn` true; `rtc`, `getUserMedia`, `displayCapture`, `serviceWorkers`,
  `virtualScreen` false) -> `degradation_report`: `display_capture` hides the Screen source,
  `rtc` refuses calls/screening and offers the Qt sidecar, `service_workers` available false
  but not degraded (guarded registration). Rollback verified: `flip_default({'engine':'auto'})`
  -> `jawn-web`, `rollback_default` -> `qt`, `legacy_default_engine()` -> `qt`,
  `legacy_fallback_order()` `[qt, webkit]`, `default_engine()` `jawn-web` here; the launcher
  falls back to the legacy chain when a saved jawn-web host is unavailable (`t/2213`).
  Pinned by `t/2390-jawn-web-seam-report.t`.

### A4.7/A8 Android host cookie remint and script-failure reporting landed 2026-12-26

- **Stale session cookie fix (job 00000381, app build 1555 / 0.118.557):**
  `JawnPhoneBridge.presidentCookie(..., forceMint)` mints from the saved
  ticket after a 401 instead of resending a stale WebView cookie, stores the
  cookie with its server attributes (`Secure`/`HttpOnly`), `JawnNativeWebActivity`
  clears the cookie with secure attributes, `JawnWebViewActivity` copies a
  domain session to loopback before `hasSession`, and the activity logs
  `JawnWebEngine.error()` after `loadHtml`. Verified on the phone (SM-S721W,
  build 1555) under `loopback_manager: true`: `native web: attached
  1080x2340` and `native web: loadHtml=1` on successive 30 s refreshes.
- **Android host script-failure summary (job 00000382):**
  `AndroidPageHost::new`/`load_html` summarize `ScriptReport.failures` into
  `last_error` (`N script failure(s): <first location/phase/message>`),
  `jawn_web_android_load_html` publishes that summary through
  `jawn_web_android_error()` on success and clears it on a clean load.
  `load_html_surfaces_script_failures_in_last_error` and
  `load_result_abi_reports_code_and_summary` pin it; the arm64
  `libjawn_web_android.so` cross-builds cleanly and, staged at the phone's
  `$PREFIX/lib`, a fresh `JawnNativeWebActivity` process logged
  `JawnWebAndroidJni: loaded libjawn_web_android.so from
  .../files/usr/lib/libjawn_web_android.so`, `native web: attached 1080x2340`,
  `native web: loadHtml=1`, and no `native web: engine:` failure summary (0
  script failures). Tests: `cargo test -p jawn-web-android` (8 + 5 passed),
  `t/2133` (66 assertions), app `scripts/t/native-web.t` (39 assertions).

### A8 dashboard web-engine selector landed 2026-12-28

- **The person chooses the phone UI's engine (job 00000648, app build 1571 /
  0.118.573):** the dashboard Open card (`JawnDashboardActivity`) gains a Web
  engine dropdown under the JawnOS UI button - WebView/Chrome (the default)
  or the own jawn-web engine (`JawnNativeWebActivity`). The choice persists
  immediately in the `web_engine` pref (`JawnLauncher.getWebEngine`/
  `setWebEngine`); the pure rules live in the app's `JawnWebEnginePref`
  (absent/unknown values normalize to the WebView, labels centralized there)
  with `JawnWebEnginePrefTest` in the app's `scripts/t/sensors.t` and the
  `:app:testDebugUnitTest` suite. The JawnOS UI button opens the chosen
  activity, and a bare `JawnWebViewActivity` launch (the home-screen icon)
  forwards to `JawnNativeWebActivity` when the own engine is chosen and the
  house is installed. URL-carrying and trusted launches stay in the WebView
  (the native host loads the Manager root and would drop the destination),
  as does first-run provisioning. The on-device parity check remains the
  owner's: the default stays WebView until jawn-web parity is verified on the
  handset.
### A6 content-process script execution landed 2026-12-26

- **A6 content-process script execution landed 2026-12-26 (job 00000311):**
  `ContentProcessConfig` accepts an optional `--runtime NAME` (emitted by
  `WindowContentHost` from the host's selected runtime) and
  `run_content_process_stdio` builds the JS runtime, applies
  `host_page_policy` (untrusted for an untrusted sandbox, first-party for a
  `first-party` sandbox) and constructs `ContentProcessSession::with_runtime`.
  On `Navigate` the session parses the page, installs the TCP/native-tls
  transport, runs `Page::run_page` under its policy (inline/external scripts
  with the house script caps, no route bridge for untrusted content) and
  keeps the `Page` per window so resize and `Capture` render the
  script-mutated DOM; `scripts_executed`/`script_failures` expose the
  counters. The host binary's isolated path now forwards its `--runtime` name
  to the guest instead of warning that scripts are skipped. Tests:
  `parse_content_process_args_reads_optional_runtime`,
  `content_process_session_defaults_to_an_untrusted_policy`,
  `content_process_runs_page_scripts_and_renders_the_mutated_dom` (jawnjs
  feature) and `t/2209-jawn-web-a6-live-isolation.t`. Remaining: timers/async
  pumping and input-to-JS inside the content process, the update-cadence
  hook, and the desktop shell's untrusted route.

### A6 content-process timers and input landed 2026-12-26

- **A6 content-process timers and input landed 2026-12-26 (job 00000311):**
  `ipc.rs` adds `Pump { window_id }` and `Pumped { window_id, changed,
  next_wakeup_ms }`. `ContentProcessSession` now runs due timers, animation
  frames and async jobs in the guest (`pump_async_at` + `is_dirty` +
  re-render via `snapshot_page`/`refresh_document`) when the host sends
  `Pump` or `Capture`, reports `(changed, next_wakeup_ms)` back and counts
  `async_pumps`; `Input` kind/detail events are decoded
  (`decode_input_event`/`encode_input_event`) and dispatched to page scripts
  through `Page::handle_input_to_js` using the window's layout boxes.
  `WindowContentHost` gains `pump()` and `send_input_event()`;
  `bin/jawn_web.rs`'s isolated host loop pumps every wake, sleeps to the
  guest's next wakeup deadline (clamped by the 250 ms health poll), forwards
  typed input events and presents a frame only when the captured pixels
  changed. Tests: `input_events_round_trip_through_kind_and_detail`,
  `pump_runs_timers_and_reports_changes_in_the_session` and
  `input_events_reach_page_scripts_in_the_content_process` (jawnjs) and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: the update-cadence hook
  and the desktop shell's untrusted route.

### A9.1 live AT-SPI runner landed 2026-12-26 (job 00000389)

- **A9.1 live AT-SPI runner (job 00000389):**
  `engine/crates/jawn-web/examples/jawn_web_atspi.rs` runs the bridge on a
  live accessibility bus: `serve --embed` connects through
  `org.a11y.Bus.GetAddress`, registers the page's accessible root with the
  registry (`org.a11y.atspi.Socket.Embed` at `/org/a11y/atspi/accessible/root`) and answers
  AT-SPI calls; `probe` checks the registry for the app and walks roles,
  names and states, activating an action (`Action.DoAction`) and focusing a
  control (`Component.GrabFocus`). `src/atspi_bridge.rs` adds
  `Component.GrabFocus` and `serve_with_actions` (activation and focus
  callbacks; `serve` delegates). Tests: `t/2211-jawn-web-a9-atspi-bridge.t`
  and `tests/a9_atspi_bridge.rs`.

### Hardware verification — live AT-SPI and idle live-host cost (2026-12-26, job 00000389)

**A9.1 live AT-SPI session bus.** `examples/jawn_web_atspi.rs` (built at
v0.1.7462) ran on the box and the laptop. Both used the session bus
`DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus` and the accessibility
bus `unix:path=/run/user/1000/at-spi/bus_0`:

- **Box** (:1.1411) embedded through `org.a11y.atspi.Socket.Embed`; the
  registry's `GetChildren` grew from 3 to 4 apps including `:1.1411`. The
  probe walked 9 nodes (`document web` "jawn-atspi" → landmark → heading
  "JawnOS AT-SPI" → text "Name" → `entry` "Name" → `push button` "Go";
  entry/button state `0x02000900` = enabled+focusable+showing).
  `Component.GrabFocus` on the entry and button and `Action.DoAction(0)` on
  the button all returned true; the server logged `focused handle=8 ok=true`,
  `activated handle=9 ok=true`, `focused handle=9 ok=true`. An external
  `gdbus call` on the a11y bus saw `:1.1411` in the registry and answered
  `GetRoleName` = `'document web'`, `GetChildren` =
  `/org/a11y/atspi/accessible/2`.
- **Laptop** (vivotop, XFCE session bus, :1.3965): the same 9-node walk and
  states, registry with 25 apps including `:1.3965`, the same `GrabFocus` /
  `DoAction` true results and server events, and the same external gdbus
  checks. Only D-Bus was used; Zed and the XFCE session were not touched.

**A11.2 idle live-host cost.** The staged `perl/web/jawn-web` host
(v0.1.7462) hosted a scriptless 800x300 page (`--first-party --runtime
jawnjs --url https://idle.test/`) in a private headless session, with
`WAYLAND_DEBUG=1` counting `wl_surface.commit` frames, 5 s warm-up and a
10 s sample:

| Machine | Session | CPU | RSS | PSS | Wakeups | Frames in 10 s |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| box | JawnOS compositor `--headless 1280x720` | 0.00% of one core | 28.8 MB | 26.4 MB | 0.0/s | 0 (2 initial commits before the window) |
| laptop | headless Sway 1.12 (private runtime dir) | 0.00% of one core | 30.4 MB | 28.1 MB | 0.0/s | 0 (2 initial commits before the window) |

Both idle live views meet the roadmap targets (<3% idle CPU, <800 MB PSS) by
a wide margin against the Qt baseline in §1 (box renderer ~49% + app ~34% of
one core idle; laptop 23–50% CPU / ~920 MB RSS idle, same-day Qt live tree
103.67% of one core / 875.9 MB PSS). The real Manager live view is recorded
in the A4.7 section (box and laptop 16 scripts / 0 failures; with the
companion animation on the laptop ~99% of one core and 864 MB PSS — the known
companion/first-paint cost, job 00000294); the phone live-view row is the
Android host run there (~108,634 kB PSS, 38 CPU ticks / 10 s), while the
phone idle/battery baseline is the A8.4 2027-01-01 entry in `docs/engine-a-compatibility.md` (job 00000323: host 8.61% idle / 12.20% active / 6.75% HOME, WebView 9.09% + 3.16% idle / 13.41% + 5.76% active; on-cable battery method caveat recorded).

### A9.1 box re-verify and Manager ARIA gap coverage (2026-12-31 22:30 EST, job 00000313)

- **Live AT-SPI re-verified on box at origin/working f02448025 (v0.1.8424):** `examples/jawn_web_atspi serve --embed --seconds 12` connected through the session bus and `org.a11y.Bus.GetAddress`, printed `ready bus=:1.39 embedded=true entries=9`; the probe listed the app in the registry (`registry_apps=1`, `registry_contains_app=true`), walked 11 nodes with entry/button state `0x02000900`, `summary activated=1 focused=2`, and the server logged `focused handle=8 ok=true`, `activated handle=9 ok=true`, `focused handle=9 ok=true`. Laptop stays the 2026-12-26 live run.
- **Manager-page ARIA gap audit:** scanning `templates/`, `public/js` and `public/css` found 152 `aria-expanded`, 129 `aria-live`, 109 `aria-selected`, 54 `aria-controls`, 17 `aria-disabled`, 12 `aria-haspopup`, 12 `aria-checked`, 10 `aria-valuenow` and 6 `aria-busy` uses. The tree modeled `expanded` only for `true`, kept `aria-selected` only on `Role::Option` (dropping tab/row/cell/treeitem selection), had no `busy`/`haspopup` fields, and named neither `fieldset` legend nor `svg` title.
- **Closed in `engine/crates/jawn-web-a11y/src/accessibility.rs` and `engine/crates/jawn-web-android/src/accessibility.rs`:** `aria-selected` now applies to tabs, rows, cells and tree items; `aria-busy` and `aria-haspopup` are modeled; AT-SPI states add `selectable`/`expandable`/`collapsed`/`active`/`live`/`busy`/`has-popup`; Android snapshots and the Android flat node JSON add `selected`/`expandable`/`expanded`/`busy`/`live`/`haspopup`; name computation now reads a fieldset's legend and an SVG's `<title>`.
- **Tests:** `manager_aria_gaps_selected_expanded_busy_and_names_are_covered` (jawn-web-a11y), `manager_page_aria_states_selected_expanded_busy_and_names_reach_snapshots` (tests/a9_accessibility_exit.rs) and `snapshot_json_carries_selected_expanded_busy_and_live` (jawn-web-android). Verify: `cargo test --offline -p jawn-web-a11y` (16 passed), `cargo test --offline -p jawn-web --features jawnjs --test a9_accessibility_exit --test a9_atspi_bridge` (5 + 3 passed), `cargo test --offline -p jawn-web-android --lib` (4 passed), `perl scripts/run_tests.pl t/2211-jawn-web-a9-atspi-bridge.t`.
- **Android device row stays the dated gap** (jobs 00000812, 00000325, 00000918): the app-side `AccessibilityNodeProvider` lives in the external `~/jawnos-app` repo and needs a device window; no device pass is claimed.

### A9.2 host-side accessibility bridge verified on box; device row gap dated (2026-12-30 19:34 EST, job 00000325)

- **Host-side verification on the box (origin/working 59a0f2c0b, v0.1.8190):** `cargo test --offline -p jawn-web-android --test a8_android_parity accessibility` -> 1 passed (`accessibility_snapshot_maps_roles_states_bounds_and_actions`: roles, states, bounds and children, actions Click(16)/SetText(32)/Focus(1)/ClearFocus(2)/ScrollForward(4096)/ScrollBackward(8192), unknown id and unknown action refused); `cargo test --offline -p jawn-web-android --lib accessibility` -> 3 passed (`snapshot_json_carries_android_provider_contract`, `action_constants_decode_and_name`, `json_escape_handles_quotes_newlines`). The C ABI exports (`abi.rs` `jawn_web_android_accessibility_json`/`_action`) wrap these model functions; a Kotlin-provider pre-attach/null-safety ABI test was prepared but not landed — the write guard refused `engine/crates/jawn-web-android/tests/a9_android_accessibility_ffi.rs` because job 00000322 (A8.3, claim 00000036) holds the crate. No source change landed.
- **Device row (dated gap, not a pass):** the phone is reachable over SSH and app 1622 / 0.118.624 declares `.app.JawnNativeWebActivity` in source, but no house host has adb transport and the app-uid SSH cannot launch it (`am`/`monkey`/`settings` refused), `DeviceService` accessibility is off and `web_engine = webview` (A8.1 re-check 2026-12-30, job 00000320; follow-up job 00000918). No TalkBack/uiautomator dump, focus or on-device action result is recorded; job 00000325 stays open (acceptance not met; no Jawn-Job trailer). Details: `docs/engine-a-compatibility.md` ("A9.2 host-side accessibility bridge verified on box; device row gap dated").
- **Verify:** the two `cargo test --offline -p jawn-web-android ... accessibility` commands above (docs-only record).

### A9 host-side AT-SPI service for a running host window (2027-01-02, job 00000313)

- **Landed `engine/crates/jawn-web-a11y/src/atspi_host.rs`:** `AtspiHost` is the shared state between a running jawn-web host loop and its session accessibility-bus thread. The host loop calls `refresh(AtspiWalker)` after a pump or layout change; the bus thread answers AT-SPI calls with `serve_host(connection, &host, bus_name, max_messages)`, rebuilding `AtspiBridge` from the latest snapshot per call; a screen reader's `Component.GrabFocus` / `Action.DoAction` is recorded as a `HostA11yRequest` (`request_focus`/`request_activate`, false for a stale handle) for the host loop to drain with `take_request` and apply to the live DOM (`focus_accessibility_node`/`activate_accessibility_node`). `AtspiWalker` now derives `Default` so a host can start with an empty walker.
- **Exports:** `engine/crates/jawn-web-host/src/exports.rs` re-exports `atspi_host` (`AtspiHost`, `HostA11yRequest`, unix `serve_host`), so `jawn_web::*` carries them beside the bridge.
- **Tests:** `atspi_host::tests` (refresh/queue/unknown-handle) and `engine/crates/jawn-web/tests/a9_atspi_host.rs` (`host_service_answers_from_the_latest_snapshot_and_records_requests`: a scripted bus socket answers GetRole, records DoAction and GrabFocus as the two queued requests, and a refreshed snapshot invalidates the old handles), pinned by `t/2211-jawn-web-a9-atspi-bridge.t`. Verify: `cargo test --offline -p jawn-web-a11y` (19 passed), `cargo test --offline -p jawn-web --test a9_atspi_host` (1 passed).
- **Still open:** the content-process split — `WindowContentHost` has no accessibility request over the IPC yet (`ContentProcessSession` holds the `Page` in `DocumentState`), so the host binary (`engine/crates/jawn-web/src/bin/jawn_web.rs`) cannot feed the service and does not start the bus thread; that wiring is a follow-up job. The app-side Android `AccessibilityNodeProvider` and the device row stay the dated A9.2 gap.

### A9.2 Kotlin-provider ABI test landed; app-side provider stays open (2026-12-31, job 00000812, parent 00000325)

- **Landed monorepo remainder (`engine/crates/jawn-web-android/tests/a9_android_accessibility_ffi.rs`, 4 tests):** `src/abi.rs` is `#[cfg(target_os = "android")]` so the exports cannot be linked from a host test; the integration test pins the contract from the shipped source and exercises the pure API the FFI wraps: `#[no_mangle] pub extern "C" fn jawn_web_android_accessibility_json() -> *const c_char` and `jawn_web_android_accessibility_action(accessibility_id: i32, action: i32, text: *const c_char) -> i32`; pre-attach safety through `with_host` (json falls back to `[]`, action returns 0, never panics before `jawn_web_android_attach` or after `detach`); null-safe `c_text` on the nullable text pointer; a thread-local NUL-terminated `CString` for the json pointer; the rich Kotlin-provider payload comes from `accessibility::snapshot_json` (`class/value/description/level/scrollable/children`); and the host-side `jawn_web_android::snapshot` + `AndroidPageHost::accessibility_action` tree (Button/EditText class, value, editable; SetText(32)/Focus(1)/ClearFocus(2)/Click(16) handled; unknown id/action refused). Verify: `cd engine && PATH="$HOME/.cargo/bin:$PATH" cargo test --offline -p jawn-web-android --test a9_android_accessibility_ffi` -> 4 passed.
- **Still open on the external ~/jawnos-app repo (not this tree):** the Android shell must package `JawnNativeWebActivity` in the released APK and add an `AccessibilityNodeProvider`/`AccessibilityDelegate` consuming the two symbols over JNI, wiring performAction Click/SetText/Scroll/Focus/ClearFocus and snapshot refresh; the merged `JawnAccessibilityService` is the assistant/tracked-external-package bridge, not a SurfaceView virtual tree. On-device TalkBack/uiautomator dump/focus remains a dated gap (no adb transport on the house hosts). Details: `docs/engine-a-compatibility.md` ("A9.2 Kotlin-provider ABI test landed; app-side provider stays open").
- **Verify:** `cargo test --offline -p jawn-web-android --test a9_android_accessibility_ffi` -> 4 passed (host-side record; on-device row stays a gap).

### B Slice 1 GPU present: wgpu is offscreen readback; live GPU window present deferred 2026-12-26 (job 00000405)

Slice 1 exit asks for the same scene through wgpu on box/laptop and the Android
adapter, idle zero frames, and host tests green on a machine with no GPU.
Measured status on the `jawn-ui-wgpu` worktree (v0.1.7483):

- **CPU presenters are the signed-off B checkpoint path.** The dependency-free
  CPU/`wl_shm` Wayland host and the Android `ANativeWindow` CPU-buffer presenter
  (`src/android.rs`, `src/wayland_buffer.rs`) are what the box Clock, phone Clock
  pilot and live content-view/coordinator-retirement verification used (box 0
  idle ticks / ~2.4 MB PSS; phone 0 WebViews; jobs 00000251/00000387). The Android
  conversion/host tests and `--features android` build stay green.
- **The wgpu backend is offscreen render + readback, not a window present.**
  `src/gpu.rs` `GpuRenderer` draws the clear/rect scene into an offscreen
  `wgpu::Texture` (`RENDER_ATTACHMENT | COPY_SRC`), copies it back with
  `copy_texture_to_buffer` + `map_async`, and `paint_into` copies the RGBA pixels
  into the CPU `FrameBuffer`. The adapter request uses `compatible_surface: None`;
  there is no `wgpu::Surface`, no `present()`, no raw-window or dmabuf path, and
  the Wayland/Android hosts still present CPU buffers. The opt-in `gpu` feature
  accelerates paint/readback only; it does not scan out a GPU surface today.
- **No GPU device or live session on the build host.** This agent run had
  `WAYLAND_DISPLAY` empty, no Wayland/Sway socket under `/run/user/1000`, no
  `/dev/dri` render nodes and no `vulkaninfo`; `GpuRenderer::new` tries a hardware
  adapter then `force_fallback_adapter` and returns `None` when neither exists,
  so the adapter-gated headless GPU test path was not exercised. The box Skylake
  HD 530 Qt/WebEngine path is already on the software fallback
  (`--disable-gpu-compositing --use-angle=swiftshader`).
- **No-GPU gate is green.** `perl scripts/run_tests.pl t/2101-jawn-ui-engine.t`:
  133 assertions, PASS at `209f18601` (v0.1.7483); the test runs
  `cargo test --offline -p jawn-ui` (default zero-dependency features) and
  `--features android`, plus the feature/file/static assertions, and does not
  require the `gpu` feature.

**Decision:** defer a live GPU window present past the B checkpoint. The B spine
ships and is measured on the CPU/`wl_shm` and Android CPU-buffer presenters; the
`gpu` feature and its adapter-gated headless test stay opt-in and the default
build stays GPU-free. Re-entry to sign off GPU present: on the box compositor
session (`WAYLAND_DISPLAY` + `XDG_RUNTIME_DIR`, `/dev/dri` with Vulkan or
llvmpipe) run `cargo run -p jawn-ui --features gpu,wayland --example host` (or
`clock`) and record the adapter, presented frames and readback on box and
laptop; a zero-copy present additionally needs a new wgpu surface/dmabuf
integration into `wayland_buffer.rs`, which does not exist yet. Live box/laptop
GPU sign-off remains hardware/session-bound work, not a default-build blocker.

### A4.7 adaptive turn-boundary GC landed 2026-12-26 (job 00000397)

The real Manager companion page holds a stable ~195k live objects against the
jawnjs 500k+ heap cap, while its rAF/animation loop drives ~60 pump turns/s.
The host ran a full mark/sweep after every timer/rAF/promise turn
(`Page::pump_async_at` -> `JsRuntime::collect_garbage`), scanning the whole heap
~60x/s even when little garbage accumulated; the per-tick heap cap is a fatal
stop, not a GC trigger, so the every-turn collection was a conservative safety
net for the long-lived companion paint loop.

Turn GC is adaptive now. `SharedRuntime::maybe_collect_at_turn`
(engine/crates/jawnjs/src/threads.rs) runs a full collection only on the first
turn (baseline), on heap growth (10% of post-GC live objects, 4096-object
floor), after a 2 s max interval, or at 85% near-cap pressure; otherwise the
hot turn skips the scan. Explicit teardown `collect_garbage` (scripts.rs), the
worker/safepoint `request_gc` and the A4.9 shared-heap protocol are unchanged.
The neutral seam gains `JsRuntime::collect_garbage_turn(now_ms)` with a default
that delegates to `collect_garbage` (other backends keep per-turn behavior);
the jawnjs backend overrides it to the adaptive path and the pump call site in
engine/crates/jawn-web-host/src/lib.rs is renamed. Policy, baseline state and unit
tests live in jawnjs threads.rs (`turn_gc_is_due`).

Verification on the v0.1.7487 rebase: `cargo test -p jawnjs` (lib +
turn_gc_policy + a49 threads/repl/first-turn) and
`cargo test -p jawn-web --features jawnjs --lib` (822 tests) are green; the
existing GC-safepoint/request_gc test confirms explicit shared-heap GC is
unchanged. Live companion CPU/heap and first-paint numbers on box/laptop/phone
are still pending the next device run; job 00000397 stays open for that
measurement and any threshold tuning.

### A4.7 companion animation CPU cost cut 2026-12-26 (job 00000411)

**Laptop device measurement (2026-12-26, vivotop, git ef512f937 v0.1.7494,
headless Sway, `jawn_web_shell --runtime jawnjs --seconds 22`, host rebuilt
from the branch):** the real Manager page runs **16 scripts, 0 skipped, 0
failures** at **20.38% CPU / 1,295 MB PSS** late (17-21 s; early 9-13 s
66.26% / 1,282 MB, 31.3 wakeups/s). The same page and script against the
staged v0.1.7490 host measured **99.15% CPU / 825.8 MB PSS** late (98.03%
early, 43.8 wakeups/s), so the interpreter/layout cost is down about five
times; the <3% CPU / <800 MB targets are still unmet, and PSS rose because
the faster build boots the page much further (timers/XHR it previously
never reached).

**As built:** live-host gdb stacks found three hot paths and fixed them.
(1) `jawnjs` `Runtime::call_value` cloned `Func`, and `UserFn` owned
`params: Vec<Param>`/`body: Vec<Stmt>`, so every JS call deep-cloned the
whole function AST (`Stmt::clone`); both are now `Arc<Vec<...>>` shared by
the function object, so a call is a refcount bump and the function name is
no longer cloned (`user_function_clone_shares_the_ast_between_calls`).
(2) `Runtime::drain_jobs` ran `collect_unhandled_rejections` over the whole
heap on every host pump turn; rejected promises are now tracked in a
`rejected_promises` candidate list filled by `settle_promise` and the
direct dynamic-import rejections. (3) `getBoundingClientRect()`,
`clientWidth` and `scrollWidth`/`scrollHeight` recomputed
`layout_element_boxes` for the whole document on every call, which the
Guide companion does on every paint frame; `LayoutBindings` now caches the
element boxes keyed by DOM revision + viewport + stylesheet generation
(`layout_cache_reuses_boxes_until_the_dom_or_viewport_changes`).

The host's live loop paints through `SceneCache::paint_frame`:
`render_scene_with_canvas_slots` records each `<canvas data-jawn-canvas>`
node's scene identity and shared image (`CanvasPlacement`,
`Canvas::scene_node_shared`), `CanvasHub::generation` tells a call that a
canvas moved, and a canvas-only frame replaces the cached canvas node's
image and repaints only its damage rectangle (no DOM snapshot, stylesheet
or full-page layout); a DOM/style/viewport change still lays out and paints
the whole frame. `refresh_styles` reuses the parsed stylesheet when the
`<style>` text and house-sheet flag are unchanged, so an element attribute
or CSS-variable write no longer re-parses the whole sheet. Tests:
`refresh_styles_reuses_an_unchanged_sheet_and_parses_a_changed_one`,
`scene_cache_paints_canvas_only_frames_without_relayout`,
`layout_cache_reuses_boxes_until_the_dom_or_viewport_changes`, and the new
`t/2105-jawn-web-engine.t` pins; `cargo test -p jawnjs` (97 + 7 + 2 + 12)
and the scoped `jawn-web --features jawnjs --lib` tests are green.

**Landed-build re-measurement (v0.1.7495, staged host rebuilt 20:09:48
EST):** the same script gave early 9-13 s 61.05% CPU / 1,282 MB PSS / 19.4
wakeups/s and late 17-21 s **83.21% CPU / 1,292 MB PSS** / 173.6 wakeups/s
(16 scripts, 0 failures). Late CPU therefore varies 20-83% across runs of
the same build as the page's timer/activity cadence varies; the targets
remain unmet and **job 00000418** tracks the remaining CPU/PSS profile and
the two pump errors the faster page now reaches (`createDocumentFragment`
on a non-object in timers, xhr `value is not a function`).

### Labelled pump errors 2026-12-26 (job 00000418, diagnostics)

`jawnjs` errors now carry the JS call frames they were thrown through: the
runtime keeps the user-function object ids on a call stack (no name clone on
the hot path) and `error_value` writes them into the error's `stack`
(`error_stack_names_the_calling_functions`). `jawn_web::Page::pump_async_at`
labels contained timer/rAF/XHR/WebSocket/job failures with up to six of
those frames (`pump_error_text`), so the host's `jawn-web: pump:` lines name
the page callers. First live run on the laptop names the
`createDocumentFragment` stop as `at xe <- at He <- at <anonymous> <- at
jawnosShellHandleEnsure` and `... <- at jawnosWorkspaceWidgetSync` — jQuery's
`domManip` (`He`) passing `n[0].ownerDocument` to `buildFragment` (`xe`),
which is null/undefined for the element wrapper those functions append to
(so `X.createDocumentFragment()` runs on a non-object). The xhr
`value is not a function` frames are all anonymous jQuery callbacks. The
root cause and the remaining CPU/PSS profile stay open on **job 00000418**.

### Manager 1 Hz tick and getComputedStyle stylesheet cost cut 2026-12-28

- **Live table profile (jawn-web compositor view, Manager page):**
  stack samples of the jawn-web host showed the 1 Hz desk/taskbar tick
  (`deskClockTick` -> `jawnosClockShow` + `jawnosClockInTaskbar`) dominated by
  `getComputedStyle` and a full-page re-layout: jQuery `:visible` called
  `getComputedStyle(#taskbar)`, whose `computed_style_for` in `layout_api.rs`
  cloned the whole `StyleSheet` via `lock_style` and then called
  `StyleSheet::for_viewport` (another full rules/keyframes clone + rule-index
  rebuild); every scene/frame layout and `sync_css_animations_at` also called
  `for_viewport` from scratch. After a 1 Hz clock text DOM change the host
  re-lays out and paints the whole page, so the clone cost landed every second.
- **Fix:** `layout_api.rs` now borrows the locked stylesheet (`with_style`) and
  caches the viewport-filtered sheet in `LayoutBindings` keyed by stylesheet
  generation + viewport; `Page` caches the viewport-filtered sheet
  (`ViewportSheetCache`, invalidated by `style_generation` bumps) and the
  scene/frame/canvas-slot/`sync_css_animations_at` paths call new
  `render_scene_with_filtered_stylesheet`,
  `render_frame_with_filtered_stylesheet` and
  `layout_element_boxes_with_filtered_animations` entry points in `layout.rs`.
  `jawnosClockInTaskbar()` checks the taskbar's `position="hidden"` attribute,
  inline `display: none` and the `host_native_coordinator` marker instead of
  jQuery `:visible`, removing the per-second `getComputedStyle` call.
- **Tests:** `engine/crates/jawn-web` unit tests
  `layout_api::tests::computed_style_reuses_filtered_sheet_and_follows_viewport_changes`
  and `tests::filtered_stylesheet_cache_reuses_and_follows_generation_and_viewport`;
  `t/167-time-machine-defaults-and-clock.t` pins the taskbar visibility check.

### Manager text-only style cache and animation discovery cache landed 2026-12-28

- **Live table follow-up:** after the filtered-sheet cache (v0.1.7641)
the jawn-web host still sat near 90% CPU. Stack samples showed the per-second
clock text update (non-empty-to-non-empty `textContent` on `#taskbar_clock`, whose
face includes seconds) marking the whole DOM style-dirty, then two full CSS
cascades per second: `anim::collect_animations` walks every element with
`compute_style`, and layout walks them again (`CompoundSelector::matches`,
`has_class`, `parse_declarations`).
- **Fix:** `dom.rs` tracks `style_revision`, which bumps only when a mutation can
change computed style: a non-empty-to-non-empty text content update is
layout-only (`:empty` still bumps it). `lib.rs` adds a `Page` computed-style
cache (`layout::StyleCache`, keyed by `dom_node`, cleared by style revision /
base stylesheet generation / viewport) shared by the scene, frame and
`LayoutBindings` box paths; `layout.rs` `Layout::style_for` reads/writes it, and
`render_scene_with_filtered_stylesheet_and_style_cache` /
`render_frame_with_filtered_stylesheet_and_style_cache` /
`layout_element_boxes_with_filtered_animations_and_style_cache` take it.
`base_style_generation` is bumped only by a stylesheet parse or reduced-motion
change (not animation-override frames), so a running animation does not clear
the style cache. `anim.rs` `CssAnimations::sync_at` skips the full-document
discovery walk when its `(style revision, base stylesheet generation, viewport)`
key is unchanged and advances only running animations/transitions.
- **Tests:** `dom::tests::attributes_and_text_mark_style_and_layout_invalid`
(pins the layout-only text update and `:empty` style bump),
`tests::text_only_dom_change_reuses_computed_styles_and_animation_discovery`
(style-cache hits and no animation rediscovery after a text-only update, both
reset by a class change); full `cargo test -p jawn-web --lib` 862 passed.

### getComputedStyle served from the shared style cache landed 2026-12-28

- **Live table finding:** after the style cache landed (v0.1.7645) the
  jawn-web host still ran at ~85% CPU; timer diagnostics showed the 3 s
  `calculator()` -> `deskShow()` tick costing ~600 ms/call and several 1 s
  timers 20-65 ms each. jQuery `.hide()`/`.show()`/`:visible`/`.css()` call
  `getComputedStyle`, and `layout_api::computed_style_for` still called
  `dom.to_document()` (cloning the whole DOM) and `compute_style` for the
  element chain on every call, ignoring the Page style cache.
- **Fix:** `computed_style_for` prepares the shared `LayoutBindings.style_cache`
  (keyed by `dom.style_revision()`, base stylesheet generation and viewport)
  and serves repeated `getComputedStyle` calls from the cached `ComputedStyle`
  by node id, storing misses after the normal DOM-snapshot + cascade path.
- **Tests:** `layout_api::tests::get_computed_style_uses_the_shared_style_cache`.
- **Idle JS ticks:** `calculator()`'s desk branch skips `deskShow()` when the desk is
  already visible, and the 1 Hz/600 ms loops (`jawnosWindowVisibilitySweep`,
  `jawnosLocalBiometricAuto`, `jawnosDurationTick`, `jawnosClockShow`) pre-check
  with native `document.querySelector`/`getElementsByClassName` before jQuery
  work (t/1613, t/1222, t/1210, t/167).
- **Timer callback retention:** the JS timer shim's `__jawn_timer_due` deletes a
  fired one-shot `setTimeout` entry from `timerCallbacks` (intervals keep
  theirs), so the hundreds of timeout closures/args the Manager's timers create
  are collectable instead of growing the jawnjs heap to the 2M-object budget
  (the GC thrash and ~85% CPU late phase the timer diagnostic exposed). Test:
  `timer_host_functions_install_shim_and_roundtrip`.

### A11.3 default flip made the default real landed 2026-12-27

- **jawn-web is the default when its staged host is verified (job 00000332):**
  `engine.default_engine()` returns `jawn-web` when the staged
  `perl/web/jawn-web` host answers `--capabilities`; otherwise it falls to
  `legacy_default_engine()`, the legacy chain Qt WebEngine then WebKitGTK
  (`legacy_fallback_order()` stays `["qt", "webkit"]`).
  `core.load_settings()` now defaults `engine` to empty (no saved choice) so a
  fresh machine (or one without a saved choice) resolves the flip instead of
  `qt`; a saved `qt`/`webkit` remains an explicit rollback choice.
  `engine_for_launch()` keeps an explicit request or saved legacy choice and
  falls back to `legacy_default_engine()` when a saved engine is unavailable
  (`t/2213`). A11.5 (job 00000315, 2027-01-02) records the real-host
  capability/degradation report and the verified rollback in
  `docs/engine-a-compatibility.md`.
  (so a saved `jawn-web` without its host rolls back to Qt instead of
  bouncing back), and `desktop/jawnos-desktop choose_engine` resolves `auto`
  through `default_engine()`.
- **Rollback:** save `engine` = `qt` (or `webkit`) in
  `~/.config/jawnos/desktop.json`, use the Configure panel's View engine
  selector, or launch `jawnos-desktop --engine qt`;
  `engine.rollback_default(settings)` returns the settings dict for a
  programmatic undo. Restoring the legacy Sway/XFCE session is independent of
  the engine setting; `--engine webkit` keeps WebKitGTK selectable.
- **Measured on the dev box 2026-12-27** (staged host from
  `engine/target/release/jawn-web` via `JAWNOS_JAWN_WEB`, clean config with no
  saved engine): `default_engine()` = `jawn-web`, `engine_for_launch({})` =
  `jawn-web`; `desktop/jawnos-desktop --engine auto --probe` reports
  `"engine": "jawn-web"`, `"available": true`, runtime `jawnjs`, features
  host/js_runtime/console/threads and capabilities
  bridge/profiles/downloads/webauthn/console/threads (rtc/getUserMedia/
  displayCapture false, the declared floor). One-shot `jawn-web render` of a
  local page (1280x800, `--runtime jawnjs --settle-ms 1500`, `/usr/bin/time
  -v`): **1.52 s wall**, **26,496 kB max RSS**, exit 0, 3,072,000-byte PPM.
  Rollback checks on the same box: a saved `qt` launches `qt`;
  `--engine qt` selects the Qt shell (it reaches Qt, which aborts here only
  because the headless agent shell has no display); with no staged host a
  saved `jawn-web` launches `qt` via `legacy_default_engine()`; an explicit
  `--engine qt` over a flipped setting launches `qt`. Tests:
  `desktop/tests/test_jawn_web_runtime.py`, `t/187-desktop-engines.t` and
  `t/2213-jawn-web-a11-default-flip.t`. Remaining for v1 cutover: the live
  host loop on table/laptop/phone and the coordinator page retirement
  (job 00000124).

### A11 seam capability/degradation report and rollback verification (2026-12-31 23:00 EST, job 00000315)

- **Degradation report driven by the staged build:** `engine.degradation_report(caps)` turns a capability record into the `docs/webengine-interface.md` §4 rows (`{feature, capability, degraded, action, reason}`): no `displayCapture` -> `hide_screen_source`, no `bridge` -> `browser_mode`, no `rtc` -> `refuse_calls_and_screening`, `serviceWorkers` false stays `degraded: false` with `action: none` (guarded registration), and missing `downloads`/`webauthn`/`profiles` -> `hide_<feature>_affordance`. `jawn_web_shell.probe_facts` now returns the report under `degradation`, computed from the real `jawn-web --capabilities` host record through `declared_capabilities("jawn-web", record)`; a missing host drops the host-affordance floor (bridge/downloads/webauthn/profiles false) so its report reads browser mode honestly.
- **Rollback path:** `rollback_default(settings, "auto")` resolves to `legacy_default_engine()` (qt then webkit) instead of `default_engine()`, which could resolve back to the flipped jawn-web; `flip_default` refuses a `NOT_READY` engine with ValueError; `engine_for_launch` falls back to `legacy_default_engine()` when a saved or explicit engine is in `NOT_READY` as well as when unavailable. Config rollback remains saving `engine = qt`/`webkit` (or `--engine qt`).
- **Tests:** `desktop/tests/test_jawn_web_runtime.py` adds `test_degradation_report_follows_section4_rules`, `test_probe_facts_reports_capabilities_and_degradation_from_the_host` and `test_rollback_path_not_ready_gate_and_legacy_fallback` (19 tests OK); `t/2213-jawn-web-a11-default-flip.t` pins the symbols and cases. No per-machine measured rows or v1 cutover decision in this slice (owner/hardware gated).

### A8.2 Android multiprocess content process landed 2026-12-27 (job 00000321)

`engine/crates/jawn-web-android/src/content_process.rs` adds `AndroidContentHost`:
a page window hosted in a separate content process (`WindowContentHost`, a
`ProcessLaunch` from `android_content_launch` with the first-party Manager
sandbox or the untrusted one), whose captured RGB24 frames are converted by
`rgb24_frame` and posted into the app's `SurfaceView` `FrameTarget`. `step`
records a crash and relaunches/re-navigates after the supervisor backoff;
`attach`/`detach`/`resize` rebind the surface; input and `pump` cross the IPC
channel. Host tests: `engine/crates/jawn-web-android/tests/a8_android_multiprocess.rs`
(4 passed, 2026-12-27) and the existing crate tests stay green. Device
verification on the phone is still open: the A8.1 blocker cleared 2026-12-29
(job 00000368: phone app 1576 / 0.118.578 with `loopback_manager: true`
loaded the Manager page after a 401 remint and logged `native web: loadHtml=1`
on successive refreshes), but that launch used the in-process fallback; the
separate-content-process device run and app JNI shim (`abi.rs`) wiring are the
follow-up.

### jawnjs function AST sharing and heap stats landed 2026-12-27 (job 00000473)

- `engine/crates/jawnjs/src/threads.rs` (`SharedRuntime`) exposes `heap_bytes`
  and `heap_slots` beside `heap_objects` for the `JsRuntime` seam's
  `heap_stats`/`heap_slots` diagnostics (`JAWN_WEB_STATS=1` in `jawn-web`).
- `engine/crates/jawnjs/src/ast.rs` stores function/arrow params and body
  behind `Arc`, so evaluating a function expression shares the AST instead of
  deep-cloning it. The real Manager page's load RSS fell from 851 MB to 334 MB
  and settle maxrss from 1236 MB to 618 MB; details in
  `docs/engine-a-compatibility.md` section 57.


### A8.2 Android content-process ABI wiring landed 2026-12-27 (job 00000321)

`engine/crates/jawn-web-android/src/abi.rs` exports the content-process host:
`jawn_web_android_content_attach` stashes the Surface,
`jawn_web_android_content_load(program, url, html, first_party)` opens the guest
through `android_content_launch_for_url` + `AndroidContentHost::open_with_launch`,
`_resize`/`_present`/`_input`/`_pump`/`_step`/`_json`/`_detach` drive, poll and
report it. `[[bin]] jawn-web-content` (`src/bin/jawn_web_content.rs`) is the
guest: it applies `enforce_sandbox()` then serves one page window over stdio;
`scripts/build_engine.pl --android` builds it for aarch64 and stages it as
executable `libjawn_web_host.so` in the app's jniLibs. Host tests:
`tests/a8_android_multiprocess.rs` (url-derived launch) and
`tests/a8_android_content_bin.rs` (real guest handshake/navigate/capture/shutdown,
2 passed); `t/2215-jawn-web-a8-content-abi.t` pins it. The app shim/Java/Activity
wiring landed in app 0.118.561 (versionCode 1559, termux-app commit d3981173);
the APK carries `libjawn_web_host.so` beside `libjawn_web_android.so`. A8.1
cleared on the phone 2026-12-29 (job 00000368: app 1576 / 0.118.578 loaded
the Manager page over loopback 127.0.0.1:45545); the separate-content-process
device run is still open.
### jawn-web same-origin img icons landed 2026-12-27 (job 00000475)

`jawn-web` layout now paints same-origin `<img src>` and CSS background images
(the Manager's `/icons/sets/...svg` icon-set icons) instead of only `data:`
URLs: `image_decode.rs` `load_image_source` advertises `Accept: image/webp` so
`lib/JawnOS.pm` answers an icon SVG with its lossless WebP sidecar,
`ImageCache` preloads the document's distinct `<img src>` values once per page
(bounded, failures remembered), and `Page::scene`/`frame`/
`scene_with_canvas_slots` pass the cache to `render_scene_with_images`.
Tests: crate `image_decode`/`layout` tests, `tests/icon_images.rs`
(`page_frame_fetches_and_paints_a_same_origin_icon`) and
`t/2180-jawn-web-images.t`.
### Window effect animations on jawn-web 2026-12-27 (job 00000476)

- The Manager's window effects (`public/js/manager/windows/05_effects.js`,
  `06_emerge.js`, `02_fit.js` + `public/css/manager.css`) now animate on
  `jawn-web` with the Qt WebEngine/Chromium contract: `@keyframes` and
  `animation` shorthand/longhands parse (`css.rs`, `style.rs`), the timeline in
  `anim.rs` samples transform/opacity and returns `animationstart`/
  `animationiteration`/`animationend`, `layout.rs` paints all transform lists
  around `transform-origin`, `Page` (`lib.rs`) syncs overrides per frame and
  wakes the host every 16 ms while running, and the DOM shim provides
  `Element.animate` (`dom_bindings.rs`). Details: `docs/window-animations.md`
  and `docs/engine-a-compatibility.md` §59.
- Fixed the custom-property table (`style.rs`): 8 slots evicted the Manager's
  `--je-*` window-effect variables on the real page; raised to 48.
- Verified: `cargo test -p jawn-web --lib --features jawnjs` (842 passed),
  `cargo test -p jawn-web --test window_animations` (real `manager.css`: all
  keyframes/effect classes, a real bounce with `animationend` and class re-add
  restart) and `a47_real_page` (6 passed).

### A6 site-isolation process switch landed 2026-12-27 (job 00000318)

- **A6.3 site-isolation process switch (job 00000318):** `WindowContentHost::navigate` routes a
  window through `ProcessHost::navigate_view`: a cross-site navigation switches the window to a
  content process for the new site (shutting the old guest down and clearing rendered pixels so
  no state crosses the origin boundary), spawns the new guest with the new site's key, and
  answers `WindowNavigation { switched, process, previous, released, site }`; a same-site
  navigation stays in the same process. Crash relaunch (`step`) re-navigates the current site.
  Tests: `window_content_host_switches_process_on_cross_site_navigation`,
  `window_content_host_captures_frames_and_restarts_after_a_crash` and
  `t/2209-jawn-web-a6-live-isolation.t`.

### A6 isolated host row binding landed 2026-12-27 (job 00000316)

- **A6.1 isolated host row binding (job 00000316):** `run_isolated_host` in
  `engine/crates/jawn-web/src/bin/jawn_web.rs` accepts `--content-view` and `--app-id`:
  `isolated_host_row_bound(content_view, page_id)` binds the untrusted toplevel to the
  compositor row (`WaylandWindow::open_with_app_id`), reads `PageRowState` from the
  compositor `list` line, drains `page-actions <id>` (close/minimize/fullscreen) and freezes
  the guest JS pump, input forwarding and frame presentation while the row is hidden,
  occluded, minimized or off-desk, keeping the content process, 250ms health poll, Wayland
  loop and page-actions poll alive at the 500ms `content_refresh` cadence. Showing the row
  resumes pump, input and presentation. Tests: `isolated_host_binds_to_a_row_only_with_a_page_id`
  and `t/2209-jawn-web-a6-live-isolation.t`. Live results and the production
  update-channel decision are recorded in the 2026-12-29 job 00000500 entry at the end of this file.

### A6 desktop shell untrusted route landed 2026-12-27 (job 00000311)

- **A6.1 desktop shell untrusted route:** `desktop/jawnos_desktop/jawn_web_shell.py` now
  routes a non-Manager `--url` (or any `--url` with `--untrusted`) through the isolated
  sandboxed jawn-web host instead of the first-party Manager view. `url_is_manager(url,
  manager_origin)` classifies an origin; `untrusted_host_argv(host, url, runtime, title,
  width, height, app_id)` is the host argv with no `--first-party` and no `--route-bridge`
  (with `--content-view --app-id` when a page id is given, from `JAWNOS_PAGE_ID`, so the row
  is bound and freezes while hidden); `fetch_untrusted_page` fetches the HTML with plain
  urllib (no Manager session, ticket or cookie jar); `run_untrusted_view` writes the page to
  a temp file and runs the host with it, cleaning up. `main` sends a Manager-origin `--url`
  to the existing first-party `Shell` path unchanged. Tests: `desktop/tests/
  test_jawn_web_shell.py` (`test_untrusted_argv_never_uses_first_party_or_the_route_bridge`,
  `test_untrusted_argv_binds_a_content_view_row`, `test_url_is_manager_classifies_origins`,
  `test_run_untrusted_view_fetches_and_omits_the_manager_session`,
  `test_main_routes_an_external_url_through_the_isolated_host`).

### Window animation follow-ups 2026-12-27 (job 00000490)

- `jawn-ui` scene nodes carry a fixed-point `Node.transform` (`Affine2D`):
  `Scene` damages visual bounds, paints transformed nodes through a transform
  target (axis-aligned fills or rotated scanline quads) and hit-tests by the
  inverse. `jawn-web` layout attaches transforms to the real nodes instead of
  rasterising a subtree per frame, `shift_node` keeps a transform consistent
  across layout shifts, and `BoxRecorder` accumulates transforms so
  `getBoundingClientRect`/`elementsFromPoint` follow an animated transform.
- Animation events sampled during `Page::frame`/`scene` turns are queued and
  delivered on the next `pump_async_at`; `prefers-reduced-motion` media support
  (`StyleSheet.reduced_motion`, `Page::set_prefers_reduced_motion`) shortens
  `manager.css` window effects to 1ms, and `window.matchMedia` is implemented
  over `__jawn_match_media`. Details: `docs/window-animations.md`.
### A10 Gallery protocol screen landed 2026-12-27

`UiGallery` (lib/JawnOS/Domain/UiGallery.pm) ports the Gallery app (gallery_home/gallery_album) to a read-only protocol screen: home lists the appointment-file albums from `GuideGallery::_guide_gallery_tiles` (images/videos; audio recordings stay in the spoken answer), opening an album lists its tiles with Back/Refresh and scroll/key navigation. It reuses the existing controller/session-free tile reader, registers through `UiProtocol`, and is covered in t/2111-engine-ui-apps.t.

### HTMLImageElement size properties and computed visibility/opacity landed 2026-12-27 (job 00000519)

- The DOM element shim reports `img` `width`/`height` (content attribute or the cached
  natural size), `naturalWidth`/`naturalHeight` and `complete` from the Page's image cache
  (`__jawn_dom_image_info`, `layout_api::image_info_json`, `LayoutBindings::with_images`),
  and `getComputedStyle` adds `visibility` and `opacity`. Details:
  `docs/engine-a-compatibility.md` section 61.

### jawn-web host pump-error log throttle and heap diagnostics landed 2026-12-27 (job 00000513)

- **Live table finding:** the jawn-web Manager host left running on the jawnos-compositor
  table desktop (22 h) logged `jawn-web: pump: [timer id=N] heap budget exceeded; script
  stopped` on every turn; `~/.xsession-errors` grew to 59 MB / ~170k lines and the host's
  live heap stayed above the 2,000,000-object first-party cap.
- **Heap diagnostics:** the jawnjs runtime heap budget error now names the numbers
  (`heap budget exceeded; script stopped (heap_objects=N max_heap_objects=N heap_bytes=N)`)
  so an operator log says whether the live set is over the cap or the cap is the issue.
- **Log throttle:** `jawn_web.rs` `LogThrottle` throttles the repeating pump, settle-pump
  and content-process pump error lines: a new message logs at once and the same message at
  most once per 10 s with the number of repeats it stood for
  (`pump_error_log_throttle_keeps_a_new_message_and_aggregates_repeats`).
- **Resolved 2026-12-29 (jobs 00000740 / 00000764):** the live-set growth was the DOM
  shim's `wrappers`/`listeners` caches. Every node ever wrapped (each wrapper carrying
  dozens of closures) and its listeners stayed reachable from the global maps after the
  node was removed or replaced, so the Manager desktop opening network -> p2p walked
  into the 2,000,000-object cap (`heap_objects` at the cap, `heap_bytes` ~169 MB). At
  the cap the near-cap turn GC ran a full mark/sweep on every pump turn (~85% CPU); the
  host stopped servicing Wayland long enough for the compositor to close its connection
  (`[wayland] Data too big for buffer (4088 + 20 > 4096)`, `error in client
  communication (pid ...)`), the host exited with `Io error: Connection reset by peer`
  and the shell respawned it. `DOM_SHIM_JS` `forgetSubtree`/`forgetChildren` now drop the
  cached wrappers and listeners on `remove()`, `replaceChildren()`, `replaceWith()` and
  `innerHTML`/`textContent` replacement (not on `removeChild`, so detach/re-attach keeps
  identity and listeners), and the jQuery shim drops its `eventStore`/`dataStore`
  entries through `__jawn_dom_forget_node`. Regression:
  `dom_bindings::tests::removed_dom_nodes_drop_cached_wrappers_and_listeners`. Addendum (web-a764 / job 00000764, 2026-12-29): the named regression now runs green in-process — its loop discards via the permanent `ChildNode.remove()` shim path (`removeChild` stays the detach/re-attach primitive and does not forget), the post-load evals hold the in-process `DomBindingGuard` + `page.run_scripts` (`run_page`'s turn guard otherwise clears the slot with 'DOM binding scope ended'), and `remove_child_detach_retains_wrapper_identity_and_listeners` locks detach identity/listener/reattach; `cargo test -p jawn-web-host --features jawnjs remove` = 3 passed. Mid-long-pump Wayland servicing, native host restart, route-bridge IPC arity, BLE token-gate and start-menu freeze remain on parent 00000740 / job 00000500; pilot APK + `:45545` serve/VPN on 00000797 / the done 00000320 child.

### jawnos-compositor + jawn-web: window identity/geometry and the video engine native picture landed 2026-12-27 (job 00000513 fixes 2-3)

- **Desktop window identity and saved geometry:** `jawn_web_shell` passes `--window-id jawnos-desktop`
  to the host (`engine/crates/jawn-web/src/bin/jawn_web.rs`: `--window-id` opens the Wayland
  toplevel with that xdg app_id via `open_with_app_id`, without a page-row binding), so the
  compositor lists the Manager view as a native window with app `jawnos-desktop` and its own
  JawnOS titlebar and native controls. After spawning the host, `Shell.run` starts
  `place_desktop_window`, which finds that row in the compositor `list` and restores
  `desktop.json` (`window_x/y/width/height` inside the usable area, or `fullscreen` /
  maximised) through the compositor `move` IPC instead of the floating 956x516 default.
- **Video engine native picture on Wayland:** `jawn_web_shell.capability_js()` injects
  `window.JawnDesktop.videoHost = {kind: "jawn-web", api: 1, canEmbed: false, embedded: false,
  native: <available>, captions: false}` (via `bridge.video_host_js(..., native=...,
  kind="jawn-web")`) when GStreamer's `waylandsink`, `qtdemux`, `h264parse`, `videoconvert`
  and an H.264 decoder are present. `BridgeActions` handles the Music `video_native`
  contract with `video_wayland.WaylandVideoHost`: the engine's loopback stream is decoded by a
  `jawnos-video-picture` GStreamer helper (its own xdg toplevel, app `jawnos-video-picture`)
  and placed at the page's picture rect with the compositor `move` IPC
  (`page_to_screen_rect` maps viewport CSS px to compositor layout px using the desktop
  window row). `hide`/`pause`/`resume`/`rect`/`behind` are answered; windowed and theatre
  modes show the picture and fullscreen "behind" is refused with a named error (the jawn-web
  surface is opaque and the compositor has no lower-than-page video row), so fullscreen keeps
  the page fallback. `video_embed` answers `unavailable` (no child QWebEngineView exists).
  Tests: `desktop/tests/test_video_wayland.py`, `desktop/tests/test_jawn_web_shell.py`
  (`test_video_native_bridge_shows_the_wayland_picture`, `test_place_desktop_window_*`,
  `test_capability_js_advertises_the_jawn_web_video_host`,
  `test_host_argv_names_the_desktop_window_for_the_compositor`), `t/185-desktop-qt-shell.t`,
  `t/2175-jawn-web-desktop-shell.t`.
- **CSS transitions and the Manager dock landed 2026-12-27
  (jobs 00000514/00000517):** `style.rs` parses `transition` shorthand and
  longhands into `TransitionSpec`; `anim.rs` diffs each element's base style
  between syncs and samples running transitions into `AnimationOverride`
  (transform, opacity and the four insets). Signed `parse_offset_length` +
  `layout::resolve_offset_length` let the dock's negative `bottom`/`top`/
  `left`/`right` tuck actually move; `dom_bindings.rs` adds the missing DOM
  sibling getters (real jQuery `.children()` needs `nextSibling`, fixing
  duplicated dock faces) and `LIFECYCLE_JS` advances `document.readyState`.
  Verified by 856 lib tests, 5 `window_animations` tests and laptop Manager
  captures (visible / tucked / mid-transition).

### jawn-web settles the Manager's XHRs and paints the desk clothesline (job 00000483)

`render --settle-ms` now drains XHR replies past its deadline: `Page` exposes
`has_pending_xhr()` (at most two extra pumps with 4 MiB chunks; an open
WebSocket or a re-arming timer does not keep render pumping), and
`XhrHub::pump_at` delivers every collected event even when one page handler
throws. The real Manager page's `$.getJSON`/`$.ajax` now work because jawnjs
has `Function.prototype.toString`, own `constructor` properties, `[object
Window]` for `globalThis`, CRLF-aware multiline regex anchors,
`String.prototype.localeCompare` and `arcTo` on the canvas 2D context and
`Path2D`; DOM node wrappers sit on a `Node` prototype so `jQuery.isPlainObject`
returns false for them. The desk canvas paints the clothesline pill row on the
laptop against the live Manager. Details: `docs/engine-a-compatibility.md` §59.

### jawn-web device audio output and page `AudioContext` landed 2026-12-27 (job 00000513 fix 4)

- **Finding:** `src/audio.rs` had a graph and a `RecordingAudioSink` but nothing reached a
  device: the shim exposed only `jawnosWebAudio`, there was no page `AudioContext`, and the
  host loop never rendered a block, so WebAudio and UI sounds in the jawn-web view were
  silent.
- **Sink:** `CommandAudioSink` spawns a player child (interleaved `f32` little-endian PCM on
  its stdin): `JAWN_AUDIO_SINK` when set (space-separated; `off`/`0`/`none`/empty disables),
  else the first `pw-cat`, `pacat` or `aplay` on `PATH` (`device_sink_command`,
  `pcm_f32le_bytes`). A dead player stops the sink and counts a failure; it never stalls
  the page.
- **Graph:** `AudioContext` gains `attach_device_sink`/`has_device_sink`/`start_output`/
  `stop_output`/`output_running`/`pump_output`/`device_sink_progress`, and host functions
  `__jawn_audio_output_start`/`_stop`/`_available`. `pump_output` renders one block into the
  attached sink and turns output off when the player is gone.
- **Page shim:** `window.AudioContext`/`webkitAudioContext` (when absent) constructs the
  `jawnosWebAudio` context, starts device output at construction, and maps
  `resume`/`suspend`/`close` to the output host functions.
- **Host loop:** `jawn_web.rs` attaches a sink at startup (logs
  `jawn-web: audio output: <command>`) and, while `output_running()` (and the JS pump is
  allowed), caps the loop timeout to 20 ms and pumps `sample_rate / 50` frames per turn.
- **Tests:** `command_audio_sink_pipes_f32le_pcm_to_the_player`,
  `audio_context_pumps_blocks_to_the_attached_device_sink`,
  `web_audio_shim_exposes_audio_context_and_device_output` (crate audio tests) and
  `t/2105-jawn-web-engine.t`.
- **Note:** on the table the `jawn-audio --serve --backend alsa` engine owns the sound card;
  point `JAWN_AUDIO_SINK` at a player the engine or PipeWire exposes when the engine manages
  the device.

### jawn-web WebAudio shim: plain `param.value = x` reaches the host graph landed 2026-12-27 (job 00000531)

- **Live table finding:** an oscillator page that wrote `gain.gain.value = 0.25` rendered at
  full scale (peak 1.0): the shim's `makeParam` exposed `value` as a plain data property, so
  only `setValueAtTime`-style calls reached the host. Real page code sets `.value` directly.
- **Fix:** `makeParam(nodeId, initial, hostSetter)` defines `value` as an accessor that calls
  the node's host setter (`__jawn_audio_set_gain`, `__jawn_audio_set_frequency`,
  `__jawn_audio_filter_frequency`, `__jawn_audio_filter_q`, `__jawn_audio_delay_time`,
  `__jawn_audio_set_pan`); the dynamics-compressor `param` helper gets the same accessor.
  `setValueAtTime` keeps the automation host call and the local value.
- **Tests:** `engine/crates/jawn-web/tests/a47_audio_param.rs`
  (`audio_context_shim_renders_with_plain_value_assignments`,
  `audio_node_param_values_round_trip_through_the_shim`) plus the crate lib tests (871).

### jawn-web host attaches the audio sink before page scripts run landed 2026-12-27 (job 00000530)

- **Live table finding:** a page that calls `new AudioContext()` and starts an oscillator at
  load time executed its script in `Page::run_page` before the host attached its
  `CommandAudioSink` (that code sat just before the Wayland window opened), so
  `start_output()` returned false (no sink yet) and the loop never pumped frames; the page
  reported 0 failures while the sink file stayed empty.
- **Fix:** `jawn_web.rs` attaches the device sink right after `scriptable` is resolved and
  before `run_page`, so a load-time `AudioContext` starts output; `AudioContext::start_output`
  still requires a live sink.
- **Tests:** `t/2119-jawn-web-host-pump.t` pins the attach-before-`run_page` order and the
  `pump_output` call; live check on `table` with an oscillator page and
  `JAWN_AUDIO_SINK=/tmp/audio-sink.sh` wrote nonzero f32le frames.

### jawn-web host `run_page` installs the full browser host function set landed 2026-12-27 (job 00000529)

- **Live table finding:** `jawn-web host` runs `Page::run_page`, which installed only
  storage/encoding/network/XHR/WebSocket/timers/rejection/permission/sandbox/canvas/image —
  it never called `install_media_host_functions` or `install_web_audio_host_functions` (nor
  IndexedDB, Cache Storage, service worker, WebAuthn, WebGL, RTC, trust, history, clipboard
  or URL), unlike `run_scripts_for_url`. A page on the host path saw `typeof AudioContext`,
  `jawnosWebAudio` and `window.AudioContext` all `undefined`, so the job 00000513 fix 4
  WebAudio shim never reached the Manager page.
- **Fix:** `run_page` installs the same full set as `run_scripts_for_url` (media, WebAudio,
  IndexedDB, Cache Storage, service worker, WebAuthn, WebGL, RTC, trust, history, clipboard,
  URL) before the timers, rejection, permission, sandbox, canvas, image and DOM bindings.
- **Tests:** `tests::run_page_installs_media_web_audio_and_the_rest_of_the_browser_host_functions`
  and the full jawn-web crate suite (lib + integration with `jawnjs`).
- **Live verification of fixes 2-5 on `table` (v0.1.7631):** restarting the jawn-web view
  lists the window as `native`, `app: jawnos-desktop`, `x 0 y 30 w 1366 h 738` (saved
  geometry clamped to the usable area); the view fetches the 423 locked page (18 scripts,
  0 failures) and stays up behind the lock surface; `kill -TERM` now stops the host and the
  session supervisor restarts the view in 2 s (previously only SIGKILL worked); the host
  logs `jawn-web: audio output: pw-cat --playback --format f32 --rate 48000 --channels 2 -`
  (the first sink on PATH).

### jawnjs GC: user closures and promises are collectable landed 2026-12-27 (job 00000513 fix 5)

- **Finding:** `collect_garbage` made every `Function` and every `Promise` a
  conservative root, because a few native closures capture opaque `ObjId`s. Measured on the
  runtime: 5 000 unreachable closures, 5 000 handler functions, 1 000 promises with an
  executor, 1 000 `.then` chains, 500 bound functions and 500 await suspensions each leaked
  every object they created, none reclaimed. On the 22 h table Manager host the live set
  therefore climbed past the 2 000 000-object first-party cap.
- **Capture tracking:** `ObjectData` gains `native_captures: Vec<ObjId>` (heap ids a native
  closure captured: resolve/reject handlers, `finally` handlers, bound target/this/args,
  generator `next`/`return`/`throw`/iterator hooks, worker message handlers) and
  `native_root: bool` (a closure holding opaque Rust state the collector cannot see:
  promise combinator `AllState`, worker state, suspended continuations). `record_native_captures`,
  `native_closure_capturing`, `native_closure_rooted`, `native_function_capturing` and
  `native_await_closure` set them; the mark pass traces `native_captures` and roots only
  `native_root` closures, generators and async function objects. Promise combinator handlers
  stay conservative roots with their `resolve`/`reject` captured; await/yield reactions share
  one slot and release both roots when either runs (their continuation is consumed).
- **Other roots traced:** module namespaces and environments, private-brand fields and
  accessors, and the call stack; freed rejected promises are pruned from
  `rejected_promises`. The sweep clears the new fields.
- **Tests:** `engine/crates/jawnjs/tests/gc_reclaims_closures_and_promises.rs`
  (`unreachable_closures_handlers_and_timers_are_reclaimed`,
  `unreachable_promises_chains_and_awaits_are_reclaimed`,
  `reachable_closures_promises_and_bound_values_survive_collection`,
  `generator_and_worker_api_still_survive_collection`) plus the full jawnjs (100 + suite)
  and jawn-web (859 + integration) crate tests.

### jawn-web view lifecycle: locked house page and SIGTERM in the compositor session landed 2026-12-27 (job 00000526)

- **Live table finding:** with the house padlock up, `/manager` answers HTTP 423 Locked with the
  locked screen page; `jawn_web_shell.login_session` only accepted a 200, `fetch_page` raised
  401 and `jawnos-desktop --webview` exited 1 every 2 s (the session supervisor restart loop).
  `manager_session_ok` now treats the 423 as a valid session (the Qt shell already treats a
  423 as a served page in `errorpage.answered_by_server`), and `fetch_page` returns the locked
  page body; because the XHR header makes the padlock gate answer JSON, a 423 JSON body is
  re-read without the header to get the page. The view now stays up behind `jawnos-lock` and
  the locked page reloads itself once the house is opened.
- **SIGTERM was blocked in the session tree:** the compositor installs its SIGINT/SIGTERM
  handlers with `wl_event_loop_add_signal` (a signalfd), which leaves both signals blocked in
  the process signal mask; the `--startup` fork inherits the mask, so the desktop view and the
  jawn-web host ignored `kill -TERM` and `Shell.run`'s `proc.terminate()` only ended after its
  5 s SIGKILL fallback. `desktop/compositor/main.c` now unblocks SIGINT/SIGTERM in the
  `--startup` child before `execl`, and `jawnos-desktop` calls `unblock_termination_signals()`
  at the start of `main()` so its engine children inherit the unblocked mask too.
- **Tests:** `desktop/tests/test_jawn_web_shell.py`
  (`test_login_session_accepts_a_locked_house_and_serves_the_locked_page`),
  `desktop/tests/test_jawn_web_runtime.py`
  (`test_launcher_unblocks_termination_signals_for_its_children`), `t/jawnos-compositor.t`
  (the `sigprocmask(SIG_UNBLOCK, ...)` pin).

### jawn-web idle: event-driven content-child exit wait (job 00000582, 2026-12-28)

- The isolated content-process host loop woke every 250 ms to poll child health even with no page timers or I/O (`bin/jawn_web.rs` `health_poll`). `SpawnedContentProcess` now dups the child's stdout read end as an owned, drop-closed `exit_fd` (`content_process.rs`); on Wayland the host blocks on the window display fd plus the child exit fd through the existing `WaylandWindow::poll_extra`, so an idle standalone window sleeps until a window event, a guest timer or immediate child EOF/exit instead of the timed poll, and crash/respawn detection is immediate rather than up to 250 ms. The 250 ms health cap is unchanged for X11, a crashed/backoff child (`spawned = None`) and the no-backend fallback; bound compositor rows keep their 500 ms `content_refresh` control poll. `host_wait_timeout` is the pure timeout decision, unit-tested in `host_wait_timeout_tests` (7 cases).
- **Verification:** `cargo test -p jawn-web --bin jawn-web host_wait_timeout` (7/7) and `cargo test -p jawn-web --lib content_process` (21/21, incl. spawn/handshake, crash-restart, EOF and cross-site navigation) on `wayland,jawnjs,x11`; the write gate maps `t/2105`, `t/2109`, `t/2215`, `t/332` for the queue.

### jawn-web build time: incremental release profile (2026-12-28, job 00000647)

- **An edit to `jawn-web` recompiles its codegen, not the whole crate.** `[profile.release] incremental = true` in `engine/Cargo.toml`; Cargo keeps incremental codegen off for `--release` by default, so every one-file edit to the 124k-line `jawn-web` crate rebuilt it from scratch. Measured on the 8-core box (`cargo build -p jawn-web --bin jawn-web --features wayland,jawnjs,x11 -j 4 --release`): first build after the profile change 1m02s (codegen cache warm-up), then a one-line source edit 2.6 s (was ~54 s).
- **Modular split is next (job 00000647 child):** the crate is still one package; splitting the 70-module graph into small crates (base runtime/hardening/pins, dom/layout/style, net/storage, media/rtc, leaf features) is the follow-up when `jawn-web/src` is free of the four live claims holding `canvas.rs`, `layout.rs`, `cache.rs`/`image_decode.rs` and `dom_bindings.rs`.

### jawn-web audit fixes: cache invalidation, CSS expansion bounds, XIM decode and tunnel allowlist (2026-12-28)

A same-day audit of the 2026-12-28 jawn-web landings (computed-style caching v0.1.7641–7650, thumb parity v0.1.7694, wheel/pointer-events, X11 IME, WebAudio shim) found gaps the landing tests missed; fixed and regression-tested here:

- **Style-cache invalidation:** `Dom::set_text_content` took the layout-only fast path for non-empty→non-empty text even on `<style>` (whose text is the stylesheet hosts re-parse only on style invalidation) and `<textarea>` (whose text is the baked value `:valid` matches on); both now invalidate styles. Form-state edits (`set_value`, `set_checked` incl. radio peers, `set_selected_values`, `set_files`, `set_custom_validity`, `reset_form`) likewise changed snapshot attributes the cached styles were keyed on while only invalidating layout; they now invalidate styles too.
- **CSS expansion bounds (page CSS must not hang/OOM or crash the host):** `var()` substitution had a depth cap but no fan-out budget — a 96-byte custom value holding ~9 refs branching 16 deep expands exponentially; total substitutions per resolution are now capped (1024). `calc()` parenthesised factors recursed without a depth limit; capped at 64. `color-mix()` sliced `last_space + 1` assuming 1-byte whitespace (panic inside U+00A0), accepted NaN/out-of-range percentages as weights, ignored stops past the second, matched any colour space containing "srgb", and never applied the spec's alpha multiplier for two sub-100% stops; all fixed. `inset:` split on whitespace, shredding `calc(100% - 10px)` into unparseable fragments; it now splits at top level. `border-*-radius` longhands set pixels but never the percent side (and dropped `%`), leaving a stale shorthand percent; they now route through `parse_radius_token`. `env()` used its fallback even for defined names (prefix-matched), dropped fallback components after the first comma, and never rescanned nested `env()`; defined names are now exact and ignore fallbacks, fallbacks join and recurse. `ContentString::set` with a 256-byte value wrapped its u8 length to 0 and >256 kept the previous value; it now always overwrites truncated to 255 bytes at a char boundary. The per-family font-stack cache is bounded (32 entries).
- **Composition/input:** blur never ended a live IME composition (stuck composing suppressed keys and misrouted later text); blur now commits the preedit (cancelling if it cannot). Zero wheel deltas (sub-unit trackpad steps rounded to 0) dispatched spurious consumed wheel events; they now fall through. X11: queued preedit updates from the draw callback of a committing keypress were delivered after the committed text (ghost composition) — pending preedits are purged on commit; `decode_xim_multi_byte` preferred a valid-UTF-8 explicit slice that is a whole-char prefix of the real text when length counts characters, dropping later characters — the longer valid candidate now wins; the NUL-terminated scan is bounded to 4× the IM-supplied length instead of an unbounded `CStr` read; `key_from_keysym` mangled multi-byte fallback text to Latin-1/`Unknown` — it decodes UTF-8 first; and one event drain is capped at 256 so an event flood cannot starve `poll()`.
- **Desktop WS tunnel SSRF:** the loopback proxy decoded any caller-supplied unsigned token naming an arbitrary `ws(s)://` target, connected to it, and computed the Manager cookie for that URL — an unauthenticated SSRF/header-injection oracle for any local process. The proxy now only tunnels exact targets it rewrote into a served page (recorded in `Shell._ws_tunnel_targets` by `rewrite_ws_url`), requires the upstream hostname (Manager sockets run on their own ws port, so port is not compared), and refuses userinfo/control characters in target and forwarded headers.
- **Audio shim:** `AudioParam.setValueAtTime` set the JS mirror `current` unconditionally while the host rejects non-finite values; it now tracks the host result like the `value` setter.
- **Tests:** `style::tests::audit_20261228_style_hardening`, `dom::tests::style_and_textarea_text_and_form_state_bump_style_revision`, `forms::tests::blur_commits_and_ends_live_composition`, x11 `keysym_mapping_covers_named_and_character_keys`/`xim_text_decodes_explicit_utf8_and_nul_terminated_fallback` extensions, and `test_ws_tunnel_target_must_be_rewritten_and_same_host` in `desktop/tests/test_jawn_web_shell.py`. Engine gate (`scripts/engine_tests.pl --run`) and the desktop python suite pass.
- **Deferred (posted as jobs):** GC root tracing for suspended async continuations, `Promise.all` result state and Rust thread queues (the 2026-12-28 GC landing leaves them unrooted; a blanket root currently masks generators/async functions instead); `display:contents` promotion inside flex/grid item collection; the content-process `PointerAxis` IPC arm the wheel landing deferred; the ws fd-release branch (job 00000594) still awaiting landing.

### jawn-web crate split, slice 1: `jawn-web-core` (2026-12-28, job 00000652)

- **The bottom of the dependency graph is its own small crate.** `engine/crates/jawn-web-core` holds `runtime.rs` (`JsRuntime` seam, `JsValue`/`JsError`, `NullRuntime`, `test_support::RecordingRuntime`), `hardening.rs`, `pins.rs` (SHA-256/base64/pins), `watchdog.rs`, `containment.rs` and `rejections.rs`; no dependency beyond `std`. `jawn-web/src/lib.rs` re-exports them (`pub use jawn_web_core::{containment, hardening, pins, rejections, runtime, watchdog};`) so every `crate::runtime` / `crate::pins` path in the remaining modules is unchanged. `test_support` is now public (not `#[cfg(test)]`) because the dependent crate's unit tests use `RecordingRuntime`.
- **Slice 2 (`jawn-web-text`):** `html`, `bidi`, `font`, `text` and `encoding` moved to `engine/crates/jawn-web-text` (re-exported from `jawn-web/src/lib.rs`: `pub use jawn_web_text::{bidi, encoding, font, html, text};`); `encoding` calls `jawn_web_core::{runtime,hardening}` directly, `raster_text_image`/`stack_text_width` are public for `canvas.rs`, and `a4_host_boundary_audit.rs` also looks in the sibling `jawn-web-text/src` for its audited surfaces.
- **Leaf slice (`jawn-web-leaf`):** the independent browser-feature leaves `audio.rs`,
  `media.rs`, `rtc.rs`, `clipboard.rs` and `indexeddb.rs` moved to
  `engine/crates/jawn-web-leaf` (re-exported from `jawn-web/src/lib.rs`:
  `pub use jawn_web_leaf::{audio, clipboard, indexeddb, media, rtc};`). Each
  previously used only the `jawn_web_core` runtime/hardening/pins seam, and the
  leaf crate re-exports those core modules so `crate::runtime` paths are
  unchanged. Tests that construct a `Page` and call its host-wiring helpers stay
  in `jawn-web/src/leaf_page_tests.rs`; `scripts/build_web.pl` watches the new
  crate.
- **Next slices** (job 00000652): dom/style/layout, as the live claims on `jawn-web/src` free up.
- **Slice 3 (`jawn-web-net`, 2026-12-29, job 00000669):** the network, storage and policy layer moved to `engine/crates/jawn-web-net` — `storage`, `net` (+`net/content_encoding`), `cache`, `http2`, `policy`, `trust`, `csp`, `xhr`, `websocket`, `url_api`, `download`, `history`, `webauthn`, `cache_storage`, `service_worker`, `spawn`, `console`, `console_log`, `update`, `routes`, `routes_generated`. `jawn-web/src/lib.rs` re-exports them at the crate root (`pub use jawn_web_net::{...}`); `scripts/engine_route_catalog.pl` writes `routes_generated.rs` into the new crate. `jawnjs_backend` stayed in `jawn-web` because it is feature-gated on `jawnjs` and re-exported from a `#[cfg(feature = "jawnjs")]` module. The Page-level unit tests of the moved modules live in `engine/crates/jawn-web-host/src/page_wiring_tests.rs` (they build `jawn_web::Page` and touch its private fields).
- **Slice 4 (`jawn-web-dom`, 2026-12-29, job 00000686):** the ten-module strongly connected component of the document layer moved to `engine/crates/jawn-web-dom` — `dom`, `events`, `selection`, `css`, `style`, `layout`, `layout_api`, `anim`, `canvas`, `forms`, `image_decode` (+`image_decode/vp8`, `image_decode/vp8_tables`). Those modules call each other in every direction, so they are one crate rather than ten; it depends on `jawn-web-core`, `jawn-web-text`, `jawn-web-net` and `jawn-ui` (no cycle). `jawn-web/src/lib.rs` re-exports them at the crate root (`pub use jawn_web_dom::{anim, canvas, css, dom, events, forms, image_decode, layout, layout_api, selection, style};`), so every `crate::dom` / `crate::style` / `crate::layout` path in the remaining modules is unchanged. The one Page-level unit test among them (`page_canvas_wiring_exposes_the_hub`) moved to `engine/crates/jawn-web-host/src/page_wiring_tests.rs`; `LayoutBindings` and the `*_json` layout-api helpers became public because `dom_bindings` (still in `jawn-web`) calls them through the crate root. `scripts/build_web.pl --if-stale` watches the new crate and `t/2166` / `a4_host_boundary_audit.rs` fall back to `jawn-web-dom/src` for the audited surfaces.
- **Slice 5 (`jawn-web-a11y`, 2026-12-29, job 00000694):** the accessibility tree and the live AT-SPI bridge moved to `engine/crates/jawn-web-a11y` — `accessibility`, `atspi_bridge`; they depend only on `jawn-web-dom` (no cycle). `jawn-web/src/lib.rs` re-exports them at the crate root (`pub use jawn_web_a11y::{accessibility, atspi_bridge};`), so every `crate::accessibility` / `crate::atspi_bridge` path in the remaining modules is unchanged. `scripts/build_web.pl --if-stale` watches the new crate; `t/2285-jawn-web-a11y-crate.t` pins it.
- **Slice 5b (`jawn-web-shims`, 2026-12-29, job 00000694):** the timer/animation-frame queue with the house `Date` clock and the WebGL core shim moved to `engine/crates/jawn-web-shims` — `timers`, `webgl`; the crate depends on `jawn-web-core`, `jawn-web-dom` and `jawn-ui` and re-exports the core/dom modules its files name. The inherent `Page` timer methods stay in `engine/crates/jawn-web-host/src/page_timers.rs` (the page can only impl `Page` in its own crate). `jawn-web/src/lib.rs` re-exports both modules at the crate root (`pub use jawn_web_shims::{timers, webgl};`), so every `crate::timers` / `crate::webgl` path is unchanged. `scripts/build_web.pl --if-stale` watches the new crate; `t/2286-jawn-web-shims-crate.t` pins it.
- **Slice 5c (`jawn-web-host`, 2026-12-29, job 00000694):** the permission prompt queue, Manager route bridge, backend selection/capability reporting and the feature-gated `jawnjs` runtime adapter moved to `engine/crates/jawn-web-host` — `permissions`, `route_bridge`, `backend`, `jawnjs_backend`. The crate depends on `jawn-web-core`, `jawn-web-net`, `jawn-web-shims` and optional `jawnjs`; `jawn-web` forwards its `jawnjs` feature to it. `jawn-web/src/lib.rs` re-exports the modules at the crate root (`pub use jawn_web_host::{backend, permissions, route_bridge};` plus the `jawnjs_backend` under the feature), so every `crate::permissions` / `crate::route_bridge` / `crate::backend` path is unchanged. `scripts/build_web.pl --if-stale` watches the new crate; `t/2287-jawn-web-host-crate.t` pins it.
- **Slice 5d (`jawn-web-host` Page spine, 2026-12-29, job 00000694):** the live `Page` (`lib.rs`) and the remaining Page-bound modules moved into `engine/crates/jawn-web-host` — `dom_bindings` (with its nested `jquery`), `dynamic_assets`, `scripts`, `modules`, `measure`, `page_timers`, `ipc`, `process`, `sandbox`, `content_process` — together with their Page-level tests (`page_wiring_tests`, `leaf_page_tests`). The Page spine and process layer are one strongly connected component (`Page` owns `SandboxBridge`/`SandboxProfile` and `content_process` holds a `Page`), so they live in the host crate rather than a separate process crate. `jawn-web/src/lib.rs` is now a thin facade (`pub use jawn_web_host::*;`) preserving the whole public API and keeping `src/bin/`, `examples/` and `tests/`; its features forward to the host crate (`wayland`, `x11`, `jawnjs`, `native-tls`). `scripts/jquery_api_inventory.pl` follows the moved `jquery.rs`.

### Engine crate split for video and audio, and engine version numbers (2026-12-28, job 00000663)

- **jawn-video** re-exports `engine/crates/jawn-video-core` at its crate root: the
  dependency-free frame graph (`lib.rs` types, `effects/`, `context`, `geometry`,
  `timeline`, `source`, `sink`, `hwaccel`, `ffmpeg`, `camera`, `camera_watch`,
  `publish`, `retime`, `screen`, `overlay`, `plan`, `mixer`). The root crate keeps
  the opt-in `gst`, `remote`, `serve` and `vision` layers, so
  `engine/crates/jawn-video/src/screen.rs` and
  `engine/crates/jawn-video/src/effects/style.rs` moved to the core crate and every
  `jawn_video::Frame` / `jawn_video::Source` path is unchanged.
- **jawn-audio** re-exports `engine/crates/jawn-audio-core` (protocol, auth, session,
  bearing, device/monitor seams, WAV format, backend table, `speaker_math`) and
  `engine/crates/jawn-audio-dsp` (graph, effects, mixer, plan, reverb); the root
  package keeps devices, playback, sockets and the patchbay.
- **Version numbers:** both `build.rs` scripts stamp the repository `VERSION` into
  `JAWNOS_ENGINE_VERSION`, the crates expose `ENGINE_VERSION`, and
  `jawn-video --version` / `jawn-audio --version` print it. `scripts/build_engine.pl`
  and `scripts/build_video.pl` watch the new crates for `--if-stale`;
  `scripts/engine_tests.pl` narrows changes to the new crates; `t/187-desktop-engines.t`
  and the other tests that read the moved files follow. `engine/Cargo.lock`
  records the new workspace path crates and the optional `alsa` dependency that
  `jawn-audio-core`'s `alsa` feature links for its default-PCM probe.




### A6 remainder live verification and production channel decision (2026-12-29, job 00000500)

- **A6.2 privileged jail results:** box (dev) and laptop (`vivotop`) both passed the forked-child enforcement tests with no skip (`cargo test -p jawn-web-host --lib <test> -- --nocapture`): `user_namespace_isolation_is_enforced_in_a_forked_child` (user+pid namespaces enforced), `seccomp_filter_blocks_unlisted_syscalls_in_a_forked_child` (fork and AF_INET denied by the seccomp filter) and `mount_isolation_pivots_to_a_minimal_root_in_a_forked_child` (`/etc/passwd` and `/proc/self/uid_map` denied after `pivot_root`). On the phone (SM-S721W, Android 6.1.162): from the app uid shell `unshare -Ur true`, `unshare -Urp true` and `unshare -Urm true` all return `unshare: Invalid argument`, and no `libjawn_web_host.so` content guest is staged at `/data/data/<pkg>/files/usr/lib/`; the privileged jail cannot run on the phone until the A8.2 guest binary is shipped. Recorded as unavailable on phone, enforced on box and laptop.
- **A6.3 switch/crash:** box and laptop both passed `window_content_host_switches_process_on_cross_site_navigation` and `window_content_host_captures_frames_and_restarts_after_a_crash` (2 passed each). No live compositor session is running on the dev box (headless, no `jawnos-compositor` process) and the laptop is an XFCE/X11 session with no Wayland compositor (`WAYLAND_DISPLAY` unset, no `wayland-0`), so the live row-bound compositor run stays pending on a compositor-session machine; `t/2209-jawn-web-a6-live-isolation.t` pins the row binding and process-switch/crash source.
- **A6.4 production channel decision:** the stable and working feed URLs are `https://dl.jawnos.ca/jawn-web/stable.txt` and `https://dl.jawnos.ca/jawn-web/working.txt` (the same `dl.jawnos.ca` host as `desktop_release.json`). `scripts/build_web.pl` writes the sidecar beside each staged host (`perl/web/jawn-web.update`, channel via `JAWN_WEB_CHANNEL=stable|working`, version from `VERSION`, sha256 + size from the staged binary); rollout publishes the staged host and sidecar to those URLs and applies with `jawn_web_update --host perl/web/jawn-web --apply ARTIFACT`; `--rollback` restores `perl/web/jawn-web.previous` and state in `perl/web/jawn-web.update-state`, with digest/size refusal and crash rollback. Tests: `engine/crates/jawn-web/tests/a6_update_cadence.rs` and `t/2210-jawn-web-a6-update-cadence.t`.
- **v1 cutover:** `default_engine()`/`engine_for_launch`/`rollback_default` are on working (`t/2213-jawn-web-a11-default-flip.t` 15/15 pass). 2026-12-29 probes with `JAWNOS_JAWN_WEB` set: box (`engine/target/release/jawn-web`) and laptop (`/home/jawn/jawnos/perl/web/jawn-web`) both report `--engine auto --probe` -> `"engine": "jawn-web"`, `"available": true`, runtime `jawnjs`, features `host/js_runtime/console/threads`, capabilities `bridge/profiles/downloads/webauthn/console/threads` and the declared floor (`rtc`, `getUserMedia`, `displayCapture` false). The phone loads the real Manager page in the jawn-web host via loopback (A8.1 cleared, job 00000368); its app dashboard engine selection remains a saved choice with rollback to WebView.
- **CSS cursor property landed 2026-12-29 (job 00000747):** the own engine now parses `cursor` into the inherited computed style, reports it from `getComputedStyle`, resolves the pointer-events hit box with `Page::cursor_at`, and shows the shape: `engine/crates/jawn-ui/src/wayland.rs` uploads a drawn ARGB8888 picture as a `wl_shm` cursor surface and calls `wl_pointer.set_cursor` with the enter serial; `engine/crates/jawn-ui/src/x11.rs` maps the shape to an X cursor font glyph with `XCreateFontCursor`/`XDefineCursor`. Details: `docs/engine-a-compatibility.md` section 65.


### A11.2 live-host measurement (2026-12-29, job 00000331, corr web-a112; partial: harness + self-tests landed, persistent-host idle numbers pending)

- **What the loop measures / targets:** an idle live jawn-web host view against the roadmap targets **<3% idle CPU** and **<800 MB PSS** (`ROADMAP_TARGETS` in `desktop/jawnos_desktop/jawn_web_shell.py`). `sample_host(pid, seconds, proc_root, clock_ticks, sleep_fn, now_fn)` reads `/proc/<pid>/stat` (utime+stime ticks → CPU % of one core), `/proc/<pid>/status` (VmRSS + voluntary/nonvoluntary context-switch wakeups), `/proc/<pid>/smaps_rollup` (PSS; RSS fallback), computes `wakeups_per_s`, `rss_mb`, `pss_mb`, and a `meets_targets` map (`idle_cpu`, `pss`); a missing/dead pid returns `{ok:false,error}` instead of raising. The CLI `python3 -m jawnos_desktop.jawn_web_shell --measure-pid <pid> [--measure-seconds S]` prints one JSON line and exits before any GUI, ticket or display startup.
- **Audit integration:** `perl scripts/webui_audit.pl --jawn-web-pid <pid>` parses the flag into `$opt{jawn_web_pid}`, and `webui_audit_jawn_web_live` runs the python helper with `PYTHONPATH=$root/desktop`, decodes the sample, and the human/JSON report renders `live jawn-web host pid …` against the targets alongside the existing `power_audit.pl --pid` client-tree sample (jawnos-desktop / jawnos-qt WebEngine children) used as the Qt/WebEngine baseline. The connected page's `webuiDiag` answer supplies frame pacing, timers, JS heap and DOM counts; the first-party route bridge / ws tunnel is the live socket path the shell proxies.
- **Tests pinning it:** `desktop/tests/test_jawn_web_shell.py` `JawnWebLiveMeasurementTests` — `test_sample_host_reads_cpu_pss_rss_and_wakeups` (fake `/proc` tree: 20 ticks / 100 Hz over 2 s → 10.0% CPU, 20→32 ctxt switches → 10.0 wakeups/s, 2048 kB RSS = 2.0 MB, 1024 kB PSS = 1.0 MB, targets `{idle_cpu_pct:3.0,pss_mb:800.0}`, `meets_targets` idle_cpu False / pss True), `test_sample_host_reports_a_missing_process` (pid 999999 → `ok:false` + error), and `test_cli_measure_pid_prints_json` (`main(["--measure-pid", os.getpid(), "--measure-seconds", "0.1"])` → rc 0, stdout JSON `ok:true`, matching pid). `t/2212-jawn-web-a11-live-measure.t` greps the shell/audit/test/doc contract, runs `perl -Ilib -c scripts/webui_audit.pl` and `python3 -m unittest desktop.tests.test_jawn_web_shell`.
- **Reference one-shot numbers (startup+render, NOT an idle loop):** the existing `scripts/jawn_web_measure.pl` `measure_page` run on the laptop was about **0.99 s wall, 0.54 s CPU, ~147 MB PSS**, with **2 page scripts failing** in that render (a render-quality caveat from the capture/measure output, not a live idle-host sample). That runner exits after a fixed frame count; the Android `--preload` path is an ephemeral NDK `LD_PRELOAD` micro-benchmark (cpu_ms 0, ~15 MB measure process), not a persistent idle host.
- **Per-machine live idle status — dated gaps, not guessed:**
  - **Box/dev + laptop:** the persistent own-engine desktop view is `desktop/jawnos-desktop --engine jawn-web` → `jawn_web_shell.py` → the `jawn-web host` Wayland/X11 window with the ticket loopback proxy. In this headless agent session no persistent jawn-web host view was running/reachable to sample, so a live idle CPU/PSS/wakeups/frame number is **not recorded yet**; the sampler, CLI and audit path are landed and self-tested. Fill on a desktop session: start the jawn-web view, note the host pid, run `python3 -m jawnos_desktop.jawn_web_shell --measure-pid <pid> --measure-seconds 4` (or `perl scripts/webui_audit.pl --jawn-web-pid <pid> [--json]`), compare to the Qt WebEngine `power_audit.pl --pid` client baseline and the <3% / <800 MB targets, then append the measured row.
  - **Phone:** the persistent jawn-web-android host is blocked — stable 1579 / 0.118.581 lacks `JawnNativeWebActivity`, and the `AccessibilityNodeProvider` / native-host packaging is unlanded in `~/jawnos-app` (jobs 00000797, 00000812; parents 00000322 / 00000325). The only phone numbers are the ephemeral `jawn_web_measure.pl --peer phone` preload micro-benchmark and the legacy WebView HOME/background top/meminfo (A8.4, v0.1.7911), neither a jawn-web native idle host; the phone live jawn-web row stays a dated gap pending the dev/pilot host build and a coordinated device window (00000797).
- **Verify:** `perl -Ilib -c scripts/webui_audit.pl`; `python3 -m unittest desktop.tests.test_jawn_web_shell`; `perl scripts/run_tests.pl t/2212-jawn-web-a11-live-measure.t t/2105-jawn-web-engine.t`.


### A11.2 live-host measurement — dev box real Manager page (2026-12-30 18:39 EST, job 00000331, corr web-a112)

- **Setup:** the existing harness (`jawn_web_shell.Shell`: `start_proxy` + `injected_page` + `host_argv` = `host --url http://127.0.0.1:<proxy>/manager --runtime jawnjs --first-party --route-bridge --window-id … --width 1024 --height 600`, 160,872-byte injected page from the live login session `https://<host>:3001`) drove the staged `engine/target/release/jawn-web` host (`--capabilities` = `jsBackends ["none","jawnjs"]`, auto `jawnjs`, console true) on a private Xvfb X11 display (`Xvfb :77 -screen 0 1280x800x24`), 15 s warm-up then two `sample_host` 8 s windows.
- **Measured:** page scripts `16 executed, 0 skipped, 0 failures`; sample A **54.22% CPU of one core, PSS 574.6 MB, RSS 576.7 MB, 185.2 wakeups/s**; sample B **51.74% CPU, PSS 574.6 MB, RSS 576.8 MB, 466.4 wakeups/s**. The <800 MB PSS target holds; the <3% idle CPU target does **not** — the visible live Manager page's timers/companion work dominate, like the laptop real-page 20–99% CPU / ~1.3 GB PSS in A4.7/A4.11.
- **Frames:** the X11 host path has no `WAYLAND_DEBUG` commit count, so presented frames were not counted in this run; the headless Wayland/compositor zero-commit idle row above (2026-12-26) stays the idle-frames number.
- **Gaps:** the box and laptop rows are recorded in the next section; the phone persistent native host remains a dated gap (still blocked on the dev/pilot APK, jobs 00000797, 00000812).


### A11.2 live-host measurement — box and laptop, real Manager page (2026-12-30 18:40–18:46 EST, job 00000331, corr web-a112)

- **Method (same harness on each machine):** `jawn_web_shell.Shell` (`start_proxy` + `injected_page` + `host_argv`: `host --url http://127.0.0.1:<proxy>/manager --runtime jawnjs --first-party --route-bridge --window-id jawnos-desktop --title JawnOS --width 1024 --height 600 <view.html>`) against the machine's own live login session, 18 s warm-up then two 10 s `sample_host` windows; presented frames = `wl_surface#N.commit` lines in `WAYLAND_DEBUG=1` stderr between sample start and end. `table` (v0.1.8140, staged `perl/web/jawn-web` Dec 30 16:01) ran under a private `jawnos-compositor --headless 1280x720` (`XDG_RUNTIME_DIR=/tmp/jwrt-*`); laptop `vivotop` (v0.1.8144, staged host Dec 30 15:28) under headless Sway 1.12 (`WLR_BACKENDS=headless WLR_RENDERER=pixman`, private runtime dir); Zed/XFCE and the live sessions were not touched.
- **Fresh live host, real Manager page:**

| Machine | Session | Page (scripts) | CPU of one core | PSS / RSS | Wakeups/s | `wl_surface.commit` in 10 s |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| `table` box | headless compositor | 352,136 B | 38.18% / 39.98% (earlier run 36.86% / 37.38%) | 206.3–206.5 / 207.4–209.3 MB | 89.0 / 65.0 (earlier 147.6 / 160.6) | 0 / 0 (2 before the windows) |
| laptop `vivotop` | headless Sway | 169,538 B (16 scripts, 0 failures) | 56.96% / 51.10% (earlier 62.55% / 64.53%) | 655.5 / 631.1–658.5 MB | 175.1 / 227.0 (earlier 229.4 / 227.4) | 0 / 0 (2 before the windows) |

- **Box live desktop view already running on the compositor session (pid 4439, `--window-id jawnos-desktop --width 1366 --height 738`, ~27 h uptime, v0.1.8140):** two 10 s samples gave **96.58% and 96.78% of one core, PSS 1005.8 MB / RSS 1008.7 MB, 102.8–177.3 wakeups/s** (both targets unmet). Same Manager page (352,136 B); the difference from the fresh 1024x600 run (38–40% / 206 MB) is recorded as observed, not explained (window size, long-lived timers/companions or accumulated heap are candidates); frames were not counted on the running process.
- **Against the targets and the Qt baseline:** the <3% idle CPU target is **not met** for the visible live Manager page on any machine (38–54% dev box Xvfb, 51–65% laptop, 97% box long-lived view); the fresh hosts present **0 frames** in the idle sample windows (2 initial commits), so this is jawnjs/timer/companion work, not rendering. The <800 MB PSS target holds on the fresh views (206–656 MB) and fails on the box's 27-h desktop view (1005.8 MB). Baseline: Qt WebEngine box §1 renderer ~49% + app ~34% of one core idle; laptop 23–50% CPU / ~920 MB RSS (same-day Qt live tree 103.67% of one core / 875.9 MB PSS, 2026-12-26).
- **Phone:** the jawn-web host foreground baseline is now measured (2027-01-01, app versionCode 1625 / 0.118.627, laptop adb, SM-S721W: JawnNativeWebActivity idle app 8.61% / PSS 142,878 KB, active swipes 12.20%, HOME 6.75% / PSS 93,465 KB; WebView launcher idle app 9.09% + sandbox 3.16% / PSS 217,136 + 134,782 KB, active 13.41% + 5.76%; battery on-cable method caveat recorded). Entry: `docs/engine-a-compatibility.md` A8.4 2027-01-01 (job 00000323). The earlier live-host gap (app 1622, no adb transport, `web_engine = webview`) is superseded by the pilot app and this session.
- **Verify:** `perl scripts/run_tests.pl t/2105-jawn-web-engine.t t/2212-jawn-web-a11-live-measure.t` (docs-only record).
- **Perf P1/P2 re-measure (2026-12-30, jobs 00000947/00000948):** page JS on the `PageWorker` thread and paint/raster on the `jawn-web-raster` thread; the click during the screensaver rAF loop handled in 133 ms (layout 42 + dispatch 50 + prepaint 41 ms; `queued_us` was sampled after handling — corrected in 00000968); synthetic click-to-paint 12 ms and per-thread CPU ticks page 6 / raster 41 over 400 ms. Details in `docs/engine-a-compatibility.md` ("jawn-web perf P2").
- **Long-lived idle re-measure (2026-12-30, job 00000921):** live pid 4439 (27 h, old build) 99.56 % of one core, PSS 1006.1 MB / RSS 1009.0 MB, 8.2 wakeups/s, one thread; fresh new-build host 1024×600 on the same Manager page: 111.84 % CPU across page+raster threads, PSS 208.3 MB, 37.1 wakeups/s (918.4 before the UI wake-pipe fix); screensaver rAF 129–181 ms/frame at 1024×600 is the <3 % idle-CPU miss; restart deferred while the proxy returns 401 (00000966).

### A4.11 getUserMedia host grant landed 2026-12-30 (job 00000885)

- **Host grant seam:** `PermissionCaptureGrant` in `engine/crates/jawn-web-host/src/permissions.rs` makes the permission broker the per-origin capture grant (`getUserMedia` asks for `Microphone`/`Camera`, `getDisplayMedia` asks for `display-capture`, prompts queued through `request_with_prompt`); `Page::install_rtc_host_functions_for(url, runtime)` wires it in every page run path. The RTC shim in `engine/crates/jawn-web-leaf/src/rtc.rs` returns a MediaStream-shaped object (`getTracks`/`getVideoTracks`/`getAudioTracks`, track `kind`/`label`/`getSettings`/`getFrame`/`stop`) on a granted origin and rejects an untrusted origin with `NotAllowedError`.
- **Measured row:** `perl scripts/jawn_web_harness.pl --json` reports `a7_get_user_media` PASS on jawnjs (SHIM-NEEDED on none); `cargo test -p jawn-web --features jawnjs --test a7_compat_harness` and `a7_get_user_media_grant` (3/3) pass. Details in `docs/engine-a-compatibility.md` ("A4.11 getUserMedia host grant").


### A4.12 asynchronous IndexedDB storage-policy gate landed 2026-12-30 (job 00000887)

- **Policy seam:** `indexeddb::IndexedDbPolicy` in `engine/crates/jawn-web-leaf/src/indexeddb.rs` mirrors the house storage policy (`allow_local` as `allow_persistent`, `allowed_origins`); `Page::apply_policy` maps `StoragePolicy` onto it, and `IndexedDb` refuses a denied origin or an ephemeral/strict profile with `IndexedDbError::NotAllowed` on every origin-taking call (open, databases, delete_database, store/index create/delete/list, put/add/get/delete/clear/keys/entries/count, ranges, transaction begin/commit).
- **Async scope:** `INDEXEDDB_SHIM_JS` installs `globalThis.indexedDB` (`open`, `deleteDatabase`, `databases`) and `IDBRequest`/`IDBTransaction`/`IDBObjectStore`/`IDBIndex` callbacks (`onsuccess`/`onerror`/`onupgradeneeded`, transaction `oncomplete`/`onabort`) over the existing store; a policy refusal surfaces as a `SecurityError` request error (`onerror`), so a storage-refused origin keeps the policy refusal.
- **Tests:** `indexeddb_policy_refuses_origins_and_ephemeral_profiles` (leaf) and `engine/crates/jawn-web/tests/a4_12_async_indexeddb.rs` (open -> create object store -> put/get/delete in a transaction -> abort rollback; storage-refused origin refusal; allowlisted origin opens).

### jawn-web perf P0 click-stall profile landed 2026-12-30 (job 00000946)

- **Single-thread evidence:** the table's live `jawn-web host` (pid 4439, 27 h) shows one thread at 97.6 % of one core; a fresh authenticated Manager view on the table profiles the `pump_async_at` → `raf` phase as the named culprit: the idle screensaver (`public/js/screensaver.js:1423 function loop(now)`) paints at ~145–152 ms per frame plus 24–44 ms host paint, sustaining ~90–100 % of one core; a click waits behind a pump frame (290 ms fresh; 45 ms layout + 54 ms dispatch + 44 ms paint).
- **Instrumentation:** `PumpProfile`, `Page::pump_async_at_timed` / `pump_page_timed` and `Page::eval_with_dom` (`engine/crates/jawn-web-host/src/page.rs`, `dynamic_assets.rs`, re-exported by `lib.rs`), `TimerQueue::interval_ms` (`jawn-web-shims/src/timers.rs`), and env-gated host tracing (`JAWN_WEB_TRACE`, `JAWN_WEB_TRACE_SLOW_MS`, `JAWN_WEB_CLICK_AT`/`JAWN_WEB_CLICK_SELECTOR`/`JAWN_WEB_CLICK_MS`/`JAWN_WEB_CLICK_EVERY_MS`). Full measured record and follow-ups 00000966–00000968 in `docs/engine-a-compatibility.md` ("jawn-web perf P0").

### jawn-web perf P1 page worker landed 2026-12-30 (job 00000947)

- **Off-thread page JS:** `PageWorker` (`engine/crates/jawn-web-host/src/page_worker.rs`) owns the first-party `Page` + `JsRuntime` + scene/frame buffer on its own thread; `run_page_worker_host` in `engine/crates/jawn-web/src/bin/jawn_web.rs` keeps only window polling, input forwarding and frame presentation on the host thread (`JAWN_WEB_INPROCESS=1` keeps the old loop). Input/eval commands drain before pump work; `TimerQueue::take_due_limited` / `take_animation_frames_limited` and `Page::pump_page_sliced` fire at most `max_callbacks_per_slice` callbacks per slice so the pump yields between tasks.
- **Measured on the table:** the screensaver click that waited 290 ms in P0 handled in 133 ms through the worker (layout 42 ms, dispatch 49 ms, prepaint 42 ms; `queued_us` was sampled after handling, corrected in 00000968); details in `docs/engine-a-compatibility.md` ("jawn-web perf P1"). Tests: `a47_real_page` 9 passed (worker-thread execution + input priority, sliced pump budget); `t/2294-jawn-web-perf-p1-page-worker.t`.

### jawn-web perf P2 raster worker and click-latency budget landed 2026-12-30 (job 00000948)

- **Paint off the page thread:** `PreparedFrame` + `SceneCache::prepare_frame` (`engine/crates/jawn-web-host/src/page.rs`) hand a scene snapshot to a `jawn-web-raster` thread inside `PageWorker`, which paints `Full`/`Damage` frames into a persistent `FrameBuffer` and publishes them to the host; DOM/JS/style/layout stay on the page thread.
- **Budget gate:** `a47_real_page` `raster_worker_moves_paint_off_the_page_thread_and_keeps_click_latency_bounded` asserts click-to-paint ≤ 500 ms (12 ms measured) and per-thread CPU page 6 / raster 41 ticks over 400 ms; full suite 10 passed. Table validation: 18 scripts 0 failures, handling `layout_us=41932`, `dispatch_us=49585`, `prepaint_us=41422` (the 133 ms `queued_us` then summed handling, corrected in 00000968). A11.2 job 00000331 rows updated in both docs.

### jawn-web long-lived desktop view idle re-measure landed 2026-12-30 (job 00000921)

- **Live vs fresh:** live pid 4439 (27 h, v0.1.8140): one thread, 99.56 % of one core, PSS 1006.1 MB / RSS 1009.0 MB, 8.2 wakeups/s, anonymous heap growth (smaps_rollup). Fresh new-build host on the same Manager page (1024×600, fresh `login_session`, 18 scripts 0 failures): 111.84 % CPU summed across the page + raster threads, PSS 208.3 MB, 37.1 wakeups/s (918.4 before the UI wake-pipe fix in `run_page_worker_host`).
- **Idle-CPU miss:** the Manager screensaver rAF (`public/js/screensaver.js:1423 function loop(now)`, canvas 2D) runs 129–181 ms per frame at 1024×600 (145–152 ms at 1366×738), ~5–6 frames/s ≈ one core on the page worker, plus the 4.5 s boot timer and 5 s/600 ms interval timers. Live view restart deferred while the desktop proxy returns 401 (follow-up 00000966); follow-ups 00000967 (screensaver draw/throttle), 00000968 (input layout cache). Full numbers in `docs/engine-a-compatibility.md` ("long-lived desktop view idle cost").

### jawn-web click-to-paint P3 preemption and layout reuse landed 2026-12-30 (job 00000968)

- **rAF preemption:** input during a rAF callback sets the runtime interrupt, aborts the frame, and either re-arms the callback (it reschedules after painting) or drops the stale shim entry (`__jawn_raf_forget`) when the callback already scheduled its next frame; `Page::set_raf_active_flag` and `PageWorker::send_input` wire it. Click during the screensaver loop: `queued_us=44`, `layout_us=0`, `dispatch_us=6554` (was a 133 ms handling block plus a 147–263 ms frame in flight).
- **Input layout reuse:** `Page::input_snapshot` caches the DOM snapshot + boxes by revision/style/viewport; the scene rebuild records boxes in the same layout pass (`render_scene_and_boxes_with_filtered_stylesheet_and_style_cache`, `Page::adopt_input_layout`). Move/click input `layout_us` measured 0 on cache hits (was 40–44 ms).
- **Remaining gap:** first mousemove hide `dispatch_us=43195` + `prepaint_us=42114` (screensaver hide/Locked-page mousemove handlers + full scene rebuild), and a DOM-changing click still pays the ~42 ms rebuild + raster. Firefox reference on a light page (windowed, table session): click→double-rAF 1–14 ms. Details and tests (`a47_real_page` 13 passed, `t/2297`) in `docs/engine-a-compatibility.md` ("jawn-web click-to-paint P3").

### jawn-web P4 — DOM-change rebuild hot phase named and text measurement fast path landed 2026-12-30 (job 00000981)

- **Named the phase:** `Page::scene_build_breakdown` records `(preload, DOM snapshot, layout+scene)` microseconds and `StyleCache::miss_us` / `Page::style_cache_miss_us` the CSS cascade. On a 400-row Manager-shaped synthetic page after a `display:none` toggle (debug build): 117 ms layout+scene, 17 ms cascade, 0.4 ms snapshot; with text 84 ms vs 17 ms empty, so text measurement dominated.
- **Text fast path:** the live host installs no real font stack, so `UiTextEngine::width` now measures a whole line with one `jawn_ui::text_size` call instead of a `text_size` + `String` per glyph (84 → 61 ms for 400 text divs, debug); `glyph_advance` uses a stack buffer. `scene`, `frame`, `scene_with_canvas_slots` and `scene_with_canvas_slots_and_boxes` snapshot the DOM once and reuse it for the image preload. Tests: `a47_real_page` `scene_rebuild_breakdown_names_the_hot_phase_after_a_display_toggle`, `jawn-web-text` width test, `t/2298-jawn-web-perf-p4-mousemove-rebuild.t`.
- **Still open:** the layout walk on DOM-changing clicks (incremental rebuild / skipping an out-of-flow hidden layer) and the first-mousemove dispatch; the XHR pump stall implementation and live measurement are recorded below (job 00000983). Details in `docs/engine-a-compatibility.md` ("jawn-web P4").

### jawn-web async XHR and timer input preemption (2026-12-30, job 00000983)

- **Background XHR:** `XhrHub::pump_at` moves queued async fetches off the input thread and polls completed results; request headers are captured at `send_async` time. `Page::next_wakeup_ms` distinguishes immediate queued/streaming pumps from `ASYNC_POLL_MS` fetch waits.
- **Timer preemption:** input can interrupt a long timer callback; one-shot timers are rearmed, and the JS shim retains callbacks only until non-interrupted completion.
- **Verification:** `jawn-web-net` 163 passed, `jawn-web-shims` 20 passed, `a47_real_page` 15 passed. Live Manager `JAWN_WEB_TRACE=1` before/after measurements remain pending; see `docs/engine-a-compatibility.md`.

### jawn-web native jQuery: the real Manager bundle loads (global ajax events) on a 32 MiB page-thread stack (2027-01-01, job 00001165 partial)

- `engine/crates/jawn-web-host/src/jquery.rs` adds the six jQuery global ajax event shortcuts (`$(document).ajaxSuccess/ajaxComplete/ajaxError/ajaxSend/ajaxStart/ajaxStop`) and triggers `ajaxStart`/`ajaxSend`, `ajaxSuccess`/`ajaxError`, `ajaxComplete`/`ajaxStop` around `$.ajax` completion (the real Manager bundle registers `$(document).ajaxSuccess(...)` at load).
- `PageWorker` (`engine/crates/jawn-web-host/src/page_worker.rs`, re-exported by `lib.rs`) spawns the `jawn-web-page` thread with `PAGE_THREAD_STACK_BYTES = 32 MiB` (virtual reservation only): the real Manager bundle's load overflowed the 2 MiB default thread stack in a debug build while the JS call depth stayed under 64, and the budget covers the runtime's 256-call depth in debug and release.
- Tests in `engine/crates/jawn-web/tests/a48_native_jquery.rs`; the click dispatch split and the QA-box after-number live in `docs/engine-a-compatibility.md`.

### jawn-web native jQuery: the real Manager's jQuery UI runs without overflow, skip re-landed (2027-01-01, job 00001206)

- `engine/crates/jawn-web-host/src/jquery.rs`: `isPlainObjectValue` uses jQuery's exact plain-object predicate, so `window` and class instances are not plain and jQuery UI's `widget.extend` no longer recurses through `window.window` to overflow the 2 MB page thread; `jQuery.easing`, `jQuery.speed` and easing-aware `.animate()` were added for jQuery UI's effects code.
- The vendored `/js/jquery.js` skip is re-landed on the fixed core: `Page.native_jquery` in `page.rs`, `scripts::is_vendored_jquery` / `run_document_scripts` in `scripts.rs`, the dynamic pump in `dynamic_assets.rs`. Tests in `engine/crates/jawn-web/tests/a48_native_jquery.rs`; details in `docs/engine-a-compatibility.md`.

### A11.2 live-host measurement — QA box v0.1.8340 (2026-12-31 14:01 EST, job 00000331, corr web-a112; partial: box only)

- **Method:** the box's `jawn_web_shell.Shell` harness (proxy + injected Manager page, 160,209 bytes; `host_argv`: `--url http://127.0.0.1:<proxy>/manager --runtime jawnjs --first-party --route-bridge --window-id jawnos-desktop --title JawnOS --width 1024 --height 600`) against staged `perl/web/jawn-web` (VERSION 0.1.8340, binary mtime 2026-12-31 12:31 EST), under a private `jawnos-compositor --headless 1280x720` with `WAYLAND_DEBUG=1`, 18 s warm-up + two 10 s `sample_host` windows; live rows from the long-running 1366×738 desktop view host (started 00:43 EST, binary rebuilt at 12:31 afterwards). Full method and targets in `docs/engine-a-compatibility.md` ("A11.2 live-host measurement — QA box v0.1.8340").
- **Fresh live host:** `page scripts: 16 executed, 0 skipped, 0 failures`; sample A **62.45% of one core, PSS 445.4 MB, RSS 438.8 MB, 51.8 wakeups/s, 7 threads (page 53.5%, raster 1.0%), 4 ESTAB to proxy, 0 `wl_surface#6.commit` in 10 s**; sample B **30.83% CPU, PSS 447.2 MB, RSS 449.4 MB, 22.5 wakeups/s, 3 threads (page 47.5%, raster 0.8%, main 0.1%), 3 ESTAB, 0 commits**. One frame in the run: a 1280×720 `wl_shm` commit ~8 s into warm-up.
- **Live desktop view (1366×738, ~13.3 h uptime):** 3 threads (`jawn-web-page` 97.9%, `jawn-web-raster` 0.0%, main 0.0%), **81.49% / 83.93% of one core, PSS 900.9 / 890.9 MB, RSS 903.7 / 893.7 MB, 3.9 / 4.7 wakeups/s**; children `pw-cat --playback` and `engine_route_bridge.pl`. PSS ~105 MB below the 2026-12-30 27 h 1005.8 MB reading; both <3% CPU and <800 MB PSS targets unmet.
- **Live socket/bridge:** desktop proxy `127.0.0.1:46699` answers `GET /manager` **200** (156,458 bytes, 1.47 s) and `GET /manager/health` **200** (5,476 bytes) — the 2026-12-30 401 expiry is gone; the live host holds no established TCP socket in `ss -tnp` at idle, while the fresh host kept 3–4 ESTAB loopback connections to its proxy port.
- **Remainder:** laptop and phone rows are dated gaps; the post-18 s fresh steady state (screensaver rAF) and the Qt baseline are still to sample. Job 00000331 stays open (no `Jawn-Job` trailer).
- **Verify:** docs-only record; `perl scripts/tests_for.pl --staged --run`.

### Android VpnService native VPN client over j-vpn landed (2027-01-01, Spock, job 00001384, parent 00001361)

- `engine/crates/jawn-vpn-android` (`libjawn_vpn_android.so`, rlib + cdylib) is the native half of the Android VpnService client that replaces `libtailscale.aar`: `FdTun` takes the VpnService TUN fd (kept non-blocking), `VpnEngine` frames every IP packet through `jawnos_vpnd::proto::PeerSession` (j-vpn 60-byte data header, AEAD tag, 64-counter replay window, per-peer grants and exit-node default route) and sends it to the peer over direct UDP, and `VpnClient` runs the poll loop with stop. No cipher lives here: the AEAD is injected as a `VpnCryptoVtable` over the header AAD through the C ABI in `engine/crates/jawn-vpn-android/src/abi.rs` (`jawn_vpn_android_config_*`, `_set_crypto`, `_start(tun_fd)`, `_stop`, `_status` JSON naming `remote:"udp"`, `relay:"unavailable"` and the counters).
- **Android wiring:** `android/app/src/main/cpp/JawnVpnAndroidJni.cpp` is compiled into `libjawnaudio.so` (`CMakeLists.txt`), dlopen()s `libjawn_vpn_android.so` through the runtime-first loader (`JawnEngineLib.h`) and exports `Java_com_jawnos_app_JawnVpnNative_*`; `android/app/src/main/java/com/jawnos/app/JawnVpnNative.java` is the facade; `scripts/build_engine.pl --android` builds and stages `libjawn_vpn_android.so` beside `libjawn_web_android.so`. `libtailscale.aar` stays packaged until the parity gate in `docs/tailnet-parity.md`.
- **Host tests (no device):** `engine/crates/jawn-vpn-android/tests/android_vpn_client.rs` (6 passed: TUN<->UDP round trip, replayed packet refused without touching the TUN, ungranted destination refused and an exit node taking the default route, status record, client thread start/stop, C ABI start/status/stop with an injected crypto vtable); `t/2387-android-vpn-client.t` pins the crate, ABI, JNI shim, facade, CMake and build staging; NDK r30 `aarch64-linux-android26-clang++ -fsyntax-only` passes the shim. Details: `docs/home-vpn-engine.md` §10. Remainder: wire the house `CryptoSuite` vtable and the Tunnel relay channel (job 00001315); the app-side service swap follows the parity gate.

### A9: content-process accessibility IPC and host binary AT-SPI bus thread (2027-01-02 03:10 EST, Elodie, job 00001428 / parent 00000313)

- **a11y walker wire.** `engine/crates/jawn-web-a11y/src/accessibility.rs` adds `AtspiWalker::to_wire` / `from_wire` (one line per entry, nine tab-separated fields: handle, parent, children, role wire name, hex name, hex description, hex states, level, value; wire entries carry no DOM node ids), `AtspiWalker::from_entries`, and a unique `Role::wire_name` / `from_wire_name` (the AT-SPI role name is lossy across roles). Test `walker_wire_round_trips_entries_and_rejects_malformed_text` (`cargo test --offline -p jawn-web-a11y`: 20 passed).
- **IPC.** `engine/crates/jawn-web-host/src/ipc.rs` adds `IpcMessage::Accessibility { window_id }` (host asks for the window page's walker) and `IpcMessage::AccessibilityTree { window_id, entries }` (content reply, JSON types `accessibility` / `accessibilityTree`), with codec and `window_id()` mapping.
- **Content session + host.** `engine/crates/jawn-web-host/src/content_process.rs`: `ContentProcessSession::handle` answers `Accessibility` from the document page's accessibility walker (`build_accessibility_tree(&page.dom).atspi_walker().to_wire()`) and applies `Action { kind: "accessibility", target: "<handle>", value: "focus" | "activate" }` through `AtspiWalker::focus/activate` on the live DOM then re-renders the frame; `AccessibilityAction { Focus, Activate }`; `WindowContentHost::accessibility_walker()` and `send_accessibility_action(handle, action)` relay to the guest; `AccessibilityAction` is re-exported from `exports.rs`. Tests `content_process_session_answers_accessibility_walker_and_applies_actions` and `window_content_host_relays_accessibility_walker_and_actions`. Verification status at commit time: `cargo check` for `-p jawn-web-a11y`, `-p jawn-web-host --features jawnjs` and `-p jawn-web --bin jawn-web --features wayland,jawnjs,x11` passed; the verification pass ran `cargo test --offline -p jawn-web-a11y` (20 passed), `cargo test --offline -p jawn-web-host --lib --features jawnjs accessibility` (2 passed, 0.14 s: both new host tests) and `cargo test --offline -p jawn-web --test a9_atspi_bridge` (3 passed) — the host relay test's fake guest needed the hello/ready handshake before its `while read` loop (pickup by Freja III, 2027-01-02).
- **Host binary.** `engine/crates/jawn-web/src/bin/jawn_web.rs` wires `JAWN_WEB_ATSPI=1` (or `--atspi`) on the isolated content-process host (`run_isolated_host`): creates `AtspiHost` seeded from `host.accessibility_walker()`, spawns a thread that `connect_atspi_bus()`, calls `org.a11y.atspi.Socket.Embed` at `/org/a11y/atspi/accessible/root` with `(so)` bus name + object path, and runs `serve_host(&mut connection, &service, &bus_name, 0)`; the host loop refreshes the walker after a changed pump and drains `take_request()` into `send_accessibility_action` (capture/present on an accepted request).
- **Tests / pins.** `t/2211-jawn-web-a9-atspi-bridge.t` pins the new IPC messages/reply type name, the walker wire methods and role map, the content-process session/host methods and test names, and `--atspi` / `JAWN_WEB_ATSPI`.
- **Acceptance remainder.** The live session-bus check — with `JAWN_WEB_ATSPI=1` a running `jawn-web host --content-process` window listed in the registry (`GetChildren`), a gdbus/AT-SPI walk reading roles/names/states, and DoAction/GrabFocus reaching the page — is not yet exercised on a live accessibility bus; it stays open for the verification pass.
