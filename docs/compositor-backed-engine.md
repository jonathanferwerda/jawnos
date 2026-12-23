# Compositor-backed engine — design note

**Status:** design, 2026-12-22. The compositor owns the desktop scene; the web
engine becomes a per-window content provider behind a scene-engine seam. The
engine write is the scene/host layer, not a browser-engine rewrite. Slices 0–1
are cheap; slice 3 is the first large CPU win.

Related: `docs/jawnos-compositor-handoff.md` (the compositor and its contracts),
`docs/desktop-wayland.md` (the session), `docs/webengine-interface.md` (the
engine seam and capability record), `docs/workspace-per-window-apps.md` (window
identity and per-window state), `docs/roadmap.md`.

## 1. The measured problem

The page is idle in JavaScript; the cost is engine composition and full-surface
repaint, not app logic. Measured 2026-12-22 on the two working machines:

| Machine | Session / GPU | What was measured |
| --- | --- | --- |
| table | Sway/Wayland, i5-6500T, Skylake HD 530 (`0x1912`) | Qt WebEngine renderer ~49% + app ~34% of one core while idle. `gpu.py` deliberately sends weak integrated Intel to the software path: `_INTEL_WEAK_RANGES` covers Skylake (`desktop/jawnos_desktop/gpu.py:114-118`), and `prepare_env` picks `--disable-gpu --disable-gpu-compositing --use-angle=swiftshader` (`:389-396`, `:97-104`). Full-screen raster and compositing run on the CPU. |
| laptop | XFCE/X11, i5-1235U, Iris Xe (`0x46a8`) | Qt WebEngine renderer 23–50% CPU, ~920 MB RSS; a 3 s trace showed 2.1 s idle main thread, only ~40 ms JS, and ~9 commits/s. The GPU path is selected. |

The page itself is quiet: 958 DOM nodes, 33 MB JS heap, no `requestAnimationFrame`
loop and no CSS animation. The full-screen `JawnView` (`desktop/jawnos_desktop/qt_shell.py:1739`,
created around `:2047`) holds the backdrop canvas (`templates/manager.html.ep:27`,
`public/js/chunks/backgroundprinter.js:89-105`), the in-page window layer
(`.wind` elements, `public/js/manager/windows.js:796`) and every app view in one
surface. On mains, `desktop/jawnos-desktop:47-52` disables Chromium's background
and occlusion throttling so the page's sockets keep working behind another
window; that also lets the full-surface compositor keep committing.

The focus-gated JS pause landed as v0.1.6844 (`public/js/universal.js:53`,
``public/js/manager/manager/07_timeshift.js:466-467`; the backdrop watchdog is
now 30 s and skips hidden pages at `backgroundprinter.js:114-150`). That removes
page-side work out of focus, but it cannot make Chromium stop compositing the
whole surface, and it does nothing about a hidden native window covering the
page.

The compositor already has the pieces the engine needs: one wlroots scene graph
(`desktop/compositor/main.c:1524-1527`), damage-committed frames
(`main.c:932-943`), a pure window model (`desktop/compositor/wm.c`), per-window
capture (`main.c:480-531`), and a one-line JSON IPC (`desktop/compositor/ipc.h:20-32`,
`desktop/jawnos_desktop/compositor_ipc.py`). It sees the whole page as one
toplevel (`jw_is_page_app`, `wm.c:13-19`). In-page windows are DOM, so native
windows cannot interleave with them and the compositor cannot tell the engine
that one window is hidden or covered — the known gap in
`docs/jawnos-compositor-handoff.md` ("Known gaps / next slices").

## 2. What “compositor-backed engine” means

Not a new HTML/CSS/JS engine and not a Chromium fork. Two separate things:

1. **Scene engine (the engine write).** The compositor owns named scene layers
   and retained scene nodes — rects and cached textures for the background,
   session chrome and, later, pilot screens. It renders text/shapes through a
   small rasterizer (Cairo/Pango or a helper) into textures, updates only
   changed rectangles, and produces zero frames when nothing changed. This is a
   scene/host engine, small enough to own and test.
2. **Content engines (the existing engines).** Web content stays in a real web
   engine — Qt WebEngine, WebKitGTK, and possibly WPE WebKit later — but each
   app window is its own view/surface instead of sharing one full-screen page.
   The engine is told when a view is visible, focused or occluded, and only
   renders when it is visible and dirty.

```mermaid
flowchart TB
  subgraph Compositor["jawnos-compositor (wlroots scene)"]
    BG["background layer · wallpaper / colour · scene texture"]
    WIN["window layer · stack order from wm.c"]
    CHR["chrome layer · bar / clock / notifications"]
    OVL["overlays · launcher / lock / cursor"]
  end
  BG --> WIN --> CHR --> OVL
  subgraph Views["content engine hosts (one view per app window)"]
    V1["app window surface A"]
    V2["app window surface B"]
  end
  subgraph Native["native Wayland clients"]
    N1["xdg-shell toplevel"]
  end
  V1 --> WIN
  V2 --> WIN
  N1 --> WIN
```

### The seam

The content view contract has to give the compositor and the engine these facts,
in the house vocabulary `engine.py` already uses:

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
- **input:** pointer, keyboard, touch and IME from the compositor seat to the
  focused view;
- **capture:** the existing per-window `snapshot` path and Guide `--read` keep
  working, now per view as well as per native toplevel.

House APIs stay out of the engine: the app key, peer windows, Browse, media
keep-awake and video embed remain in `desktop/jawnos_desktop/bridge.py` and the
page. `wm.c` remains pure and unit-tested; IPC stays one line JSON; the Sway and
XFCE sessions remain fallbacks. The laptop stays on XFCE until the compositor
session is solid on the table (`docs/desktop-wayland.md`).

## 3. Options considered (CPU efficiency)

| Candidate | CPU / memory | Fit and gaps | Verdict |
| --- | --- | --- | --- |
| **Qt WebEngine** (current) | Heavy multi-process; full-surface software compositing on the table; acceptable on the laptop's GPU path | Complete house matrix (RTC, capture, bridge); the Qt shell already owns it | Keep as the rich-content backend behind the seam; run the cheap GPU/flag experiments before deciding its per-machine role |
| **WebKitGTK 4.1/2.54** | Smaller GTK host and web process; still has a Skylake-X11 software fallback (`gtk_shell.py:57-79`, `:89-117`) | Installed on table; RTC build-dependent, always probed; GTK widget surface | Strong candidate for standard app windows, A/B it on both machines |
| **WPE WebKit** | WebKit without GTK, embeddable EGL/dmabuf for a compositor | Same WebKit platform and RTC caveat; packaging must be checked on table/laptop | Preferred “another engine” candidate for per-window content; probe before committing |
| **Ladybird** | Unmeasured on the house page | Not embeddable, incomplete media/RTC, no distro package | Deferred, as `engine.py` already records |
| **Servo / Verso** | Small Rust engine, but not a complete web platform | Canvas/media/WebRTC/JS surface and embedding API are not there for the Manager | Not for the Manager; revisit only for a restricted screen |
| **CEF / Electron** | Same Chromium cost, larger bundle | No CPU advantage over Qt WebEngine | Not worth hosting |
| **Ultralight** | Lightweight HTML renderer | Commercial; partial web platform, no WebRTC/media stack | Only for simple panels, not the Manager |
| **Native scene renderer / Qt Widgets bar** | Cheapest for static chrome and simple screens | Hand-written UI, not web content | The scene-engine write; use for chrome and the native pilot screen |
| **Write a full browser engine** | Years of work and an unbounded compatibility tail | The house's contract is the whole WebUI (canvas, video, RTC, bridge) | Reject |

**Decision:** do not write a browser engine. Write the compositor scene engine
for the background/chrome/simple screens, and make existing web engines
per-window content providers behind one seam. The table/laptop engine A/B in
slice 0 may change which backend is default, but not the architecture.

## 4. Slices

Each slice lands on its own with its tests and help/docs update. Slice 0 has no
engine code; 1–2 are foundation; 3 is the main CPU win; 4 removes the baseline
web engine; 5 is a backend swap; 6 is the native pilot.

### Slice 0 — Measure and probe (cheap, no engine code)

- Record table and laptop baselines with `scripts/webui_audit.pl` and
  `scripts/power_audit.pl` (idle focused, idle unfocused, active) plus PSS and
  wakeups.
- Run `desktop/jawnos-desktop --probe` and `desktop/jawnos-desktop --engine webkit --probe`
  on both machines; keep the page's probed answers, never assume.
- Table: try `JAWNOS_GPU=1` in `~/.config/jawnos/qt.env` under Qt 6.14 on the
  Skylake HD 530. If the GPU path is stable, update `gpu.py`'s weak-Intel
  decision and its test; if not, record the failure mode.
- Run the WebKitGTK Wayland probe on the table; the X11 Skylake fallback is
  explicit in `gtk_shell.py`, so do not assume the Wayland result.

**Exit:** a baseline table in this note, a go/no-go on the table GPU path, and a
measured WebKitGTK verdict. This slice can land a `gpu.py` change if the
experiment supports it.

### Slice 1 — Compositor background and scene layers

- Give the compositor named scene trees: background, windows, chrome, overlays.
- Draw the background from a scene rect/texture: colour or the wallpaper image,
  loaded without a full-screen web surface. Extend the IPC with one background
  command (or read the resolved pick) and let `desktop/jawnos-wallpaper` feed
  the compositor on the compositor session; Sway keeps `swaybg`.
- Page side: when the host owns the backdrop, stop painting the full-screen
  `#background` canvas (`public/js/chunks/backgroundprinter.js`, template
  `templates/manager.html.ep:27`) and let the compositor show through. Preserve
  the wallpaper tone/ink logic so panel text still reads.
- Headless compositor test: a configured background renders and a static scene
  produces no further commits.

**Exit:** on the compositor session the compositor draws the background, the
page has no full-screen backdrop canvas, and idle output commits stop.

### Slice 2 — Page window registry in the window model

- Page reports its `.wind` windows (id, app, title, desk, rect, z/visible) over
  the bridge/IPC, reusing the identity rules in
  `docs/workspace-per-window-apps.md`.
- Extend `wm.c` with page-window rows: a kind, the page window identity, and
  stack ordering that interleaves page windows with native toplevels. Add unit
  cases in `wm_test.c` for interleaving, desk switches and focus.
- Extend `ipc.c`/`compositor_ipc.py` so `list` exposes page windows in the same
  row shape; keep `native_windows.py`, usage and `scripts/desktop_x11.pl` working.

**Exit:** `list`/wm model knows every page window and native windows can be
ordered between them in model tests. Rendering is still the one page surface.

### Slice 3 — Per-window content surfaces (the large CPU win)

- Page split: a single-window Manager route/mode (for example `?window=<app>`
  or an app route) that renders one app window and keeps its existing
  per-window state. The current full page remains the browser/fallback. The
  shared sockets can live in a small coordinator page, which is allowed to stay
  alive while app views are throttled/frozen — the current `_CHROMIUM_FLAGS`
  no-throttle rule is what makes a hidden full page expensive.
- Engine host: one view per app window, lazily started, each producing its own
  Wayland surface/buffer. Existing per-window wiring such as
  `manager_window`/`install_bridge` (`qt_shell.py:2117`) carries the app key,
  permissions and bridge into each view.
- Compositor: place each view surface as a scene node at the page window
  rectangle and stack order, interleaving with native toplevels. Send real
  visibility/focus/occlusion to the view; stop frames when hidden; keep
  per-window `snapshot` and Guide readback.
- Measure PSS per window as well as CPU: each view must not drag a full 33 MB
  JS heap plus engine processes if a thin route or a shared host process can
  avoid it.

**Exit:** two app windows and one native window stack and interleave; a hidden
or occluded app view produces no frames; closing all apps leaves no
`QtWebEngineProcess`; a compositor-only desktop stays near idle; taskbar, Guide,
usage and workspace rosters read the same rows.

### Slice 4 — Native chrome in the scene engine

- Move the session chrome (bar, clock/date, workspace/desk, notifications, and
  the in-page desktop chrome that is not an app) to compositor scene nodes with
  cached raster textures and per-rect damage. Start with the most static pieces
  (background, clock, bar) and leave the launcher/start menu as a small surface
  until its interaction needs are clear.
- Decide the rasterizer for the compositor (Cairo/Pango in C or a small helper
  process) after checking development headers on the table; cache text textures
  and repaint only when the displayed string/layout changes.
- Keep the existing `jawnos-shell` Qt bar on Sway/XFCE; retire it only on the
  compositor session.

**Exit:** a compositor-session desktop with no app windows runs no web engine;
a clock tick touches only its rectangle; native chrome stacks over native and
page windows; help topics match the visible wording.

### Slice 5 — Content backend selection (WPE / WebKitGTK / Qt)

- Put the view backend behind the seam: `qt` remains the compatibility backend;
  `webkit`/`wpe` are candidate default backends per machine and capability.
- Probe each build on table and laptop (RTC, media, capture, bridge) and apply
  the `webengine-interface.md` degradation rules; update the measured matrix in
  that note.
- Keep the panels' engine choice and the Qt RTC sidecar for no-RTC builds.

**Exit:** one app window runs on a second backend behind the same seam, with
measured CPU/PSS on both machines and no app-key/Browse/media regression. If
WPE packaging is missing, that packaging is its own measured slice.

### Slice 6 — Native pilot screen (later, roadmap pilot)

- Pick one hot, simple screen (Clock/time machine, Health, Power, Weather) and
  render it in the scene engine behind the existing Manager state/routes, with
  the page as fallback.
- This is the first native screen from the roadmap's native-UI later project;
  keep it one screen until it reaches parity.

**Exit:** the pilot screen reaches parity on table and laptop; when it is the
only thing open there is no web-engine process; help/docs updated.

## 5. Measurements and targets

Baseline to fill in during slice 0 (the 2026-12-22 values above are the starting
point):

| Metric | Current | Target |
| --- | --- | --- |
| Compositor session, no app window | web engine full-page baseline | compositor < 1% of one core; zero `QtWebEngineProcess`; no idle output commits |
| One app window, idle | renderer ~49% (table) / 23–50% (laptop) | renderer ~2–3% or less; hidden/occluded ~0% |
| Client PSS | laptop renderer ~920 MB RSS | lower than today; measured per view |
| Whole JawnOS tree idle | roadmap target < 3% of one core, < 800 MB PSS (`docs/roadmap.md`) | unchanged target |
| Active interaction | smooth input and video | no regression; frame pacing checked with `scripts/webui_audit.pl` / `webui` live |

Use the existing audit tools rather than ad-hoc sampling: `scripts/webui_audit.pl`
reports page timers/rAF/frame pacing beside `power_audit.pl`'s CPU/wakeups/PSS,
with options for the client tree and JSON output. Focus the window before
judging the focus-gated path.

## 6. Risks and open questions

- **Per-window memory.** Loading the full Manager bundle in every app view could
  trade CPU for PSS. Mitigate with a single-window route that loads only the
  needed app bundle, a shared host process/profile, and by measuring PSS.
- **Engine process model.** Qt WebEngine's process lifetime, Wayland surface
  creation and view suspension need a probe; WebKitGTK/WPE may share web
  processes differently. Decide from measured behavior, not assumptions.
- **Table graphics.** The Skylake HD 530 software decision in `gpu.py` was made
  for older Qt and a GL_OUT_OF_MEMORY failure; verify Qt 6.14 under the compositor
  before flipping it. wlroots generally renders the compositor through Mesa GL,
  but the browser's SwiftShader path is the measured CPU cost.
- **Wayland gaps.** CSD/decoration, session-lock, screencopy, XWayland, touch and
  multi-output remain on the compositor handoff; the engine slices must not
  claim them early. Keep Sway/XFCE rollback.
- **Page/bridge coupling.** The page assumes one document owns sockets and
  window state; splitting views must preserve the app key, peer windows, media
  keep-awake, video embed and workspace rosters. Keep `bridge.py` as the house
  contract.
- **Rasterizer dependencies.** The scene engine needs a text/shape rasterizer;
  confirm Cairo/Pango headers or choose a helper before slice 4.
- **Roadmap conflict.** `docs/roadmap.md` says native UI is a later project.
  This note is the compositor-facing foundation and cheap scene work; native
  pilot screens stay in slice 6 and do not replace the web UI until parity.

## 7. Next step

Run **slice 0** on the table and laptop: capture baselines and engine probes,
test `JAWNOS_GPU=1` on the table, and probe WebKitGTK on Wayland. Then take
**slice 1** (compositor background and page backdrop handoff), which is the
cheapest step that removes a full-screen page painting job.
