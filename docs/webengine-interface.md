# `jawnos-webengine` — the host seam under the desktop shell

> **Status:** implemented in its small slice, 2026-12-12 (design sketch 2026-12-06; option
> note 2026-12-12). `jawnos_desktop/engine.py` is the registry (availability + declared
> capabilities; shells probe and correct), Qt WebEngine remains the default, and WebKitGTK
> is an opt-in second engine with a Qt sidecar for calls its build cannot carry. The own
> `jawn-web` engine joined the registry as a third, opt-in engine (2026-12-25, job
> 00000246; off by default and never chosen by `auto`): the launcher offers it when the
> staged `perl/web/jawn-web` host answers `--capabilities`, and its declared floor takes
> the §4 degradations until the desktop shell adapter lands. Ladybird stays deferred.
> **D7 is amended accordingly** (`docs/platform-roadmap.md`): Qt default, WebKitGTK and
> jawn-web opt-in and capability-gated, no other engine promised.
>
> **Naming (2026-12-28, job 649):** the own engine's display name is
> **Jawnternet** (`engine.py` `DISPLAY_NAME`/`ENGINE_LABELS`, shown by both
> panels and the build hint). `jawn-web` stays the canonical stored id
> (`ENGINES`, saved settings, `--engine`, capability records, crate, staged
> host path); `jawnternet` is an alias spelling normalized to it. A full
> crate/binary/path rename was evaluated and deferred — see
> `docs/AGENTS-web.md`.

## 1. Purpose

`choose_engine` resolves a name (`auto`, `qt` or `webkit`) and refuses everything else
(`desktop/jawnos-desktop`); `ENGINES` in `jawnos_desktop/engine.py` is the one registry.
This note named the small house-owned interface the registry implements: engine facts in,
house policy out.

Why it is worth naming even while unused:

- **`choose_engine` becomes a real choice.** A second entry is an implementation of one interface,
  not a second shell.
- **The shell degrades honestly.** An engine that cannot capture the screen should not offer a
  Screen source that fails on click; one without the page bridge should present browser mode, not a
  broken app key.
- **House APIs stay in the page/bridge.** The app key, peer windows, Browse, video embed and media
  keep-awake are JawnOS contracts (`desktop/jawnos_desktop/bridge.py:1`), not engine features. An
  engine should never have to learn them.

The interface is deliberately smaller than the shell. It knows engines, views, profiles,
permissions, certificates and shutdown; it does not know Manager routes, the ticket login, the tray
or the supervisor.

## 2. Protocol sketch

```python
# desktop/jawnos_desktop/engine.py -- sketch only; no such file today.
from dataclasses import dataclass
from typing import Protocol

@dataclass(frozen=True)
class Capabilities:
    rtc: bool               # RTCPeerConnection works
    get_user_media: bool    # camera/microphone capture
    display_capture: bool   # getDisplayMedia returns a screen/window
    bridge: bool            # a page <-> host message channel exists
    profiles: bool          # isolated, persistent cookie stores
    webauthn: bool          # passkey UX can be hosted
    downloads: bool         # the host can accept a download
    service_workers: bool   # the Manager may register its worker
    send_video_codecs: tuple[str, ...] = ()
    recv_video_codecs: tuple[str, ...] = ()
    power: bool = True      # the host can inhibit the screensaver

class Engine(Protocol):
    name: str
    def capabilities(self) -> Capabilities: ...
    def create_view(self, parent=None): ...
    def profile(self, name: str): ...
    def permissions(self): ...      # house permission names + allowed hosts
    def certificate(self): ...      # the house trust policy
    def shutdown(self) -> None: ...
```

Mapping today's shell onto a `QtEngine`:

| `Engine` member | Qt WebEngine today |
| --- | --- |
| `name` | `"qt"`, resolved by `choose_engine` (`desktop/jawnos-desktop:69`) from `ENGINES` (`:18`) |
| `capabilities()` | The facts `_PROBE_JS` gathers (`qt_shell.py:702`), printed by `--probe` (`:805`), plus codec answers from a page probe |
| `create_view()` | `JawnView` + `JawnPage` on one profile (`qt_shell.py:1664`) |
| `profile(name)` | `QWebEngineProfile("jawnos", app)` (`qt_shell.py:1466`); Browse keeps its own `"jawnos-browse"` (`browser.py:418`) |
| `permissions()` | Qt's spelling lives in `_HOUSE_PERMISSIONS` (`qt_shell.py:856`); granted by `_feature_permission` (`:888`) and screen capture by `_allow_screen_capture` (`:947`). The seam would expose house names and let `QtEngine` translate. |
| `certificate()` | `trust.accept_certificate` (`trust.py:125`), attached at `qt_shell.py:1682` |
| `shutdown()` | `app.aboutToQuit` releases the inhibitor (`qt_shell.py:1727`) |

`main` (`qt_shell.py:1365`) stays the shell: it parses arguments, starts the supervisor and the
tray, and asks the engine for a view. A `QtEngine` would own the Qt imports and the calls above;
`main` would no longer import `QWebEngineView` itself.

Two modules stay outside the engine on purpose:

- `bridge.py` is the toolkit-neutral half of the page contract: the `jawnos` channel and the Browse
  launcher (`bridge.py:394`). It sits above the engine. An engine supplies transport
  (`install_bridge`, `qt_shell.py:1978`), not the app key (`bridge.py:338`).
- `gpu.py` is host setup, not engine API. `prepare_env` (`gpu.py:261`) runs before Qt initialises
  (`qt_shell.py:1389`) and writes environment variables. A future engine gets its own
  `gpu`-shaped preparation; the seam must not pretend these flags are portable.

## 3. Measured capabilities

Measured on this box (Debian 13, 2026-12): a standalone page probe asking the same questions as
`_PROBE_JS` (`qt_shell.py:702`) plus `MediaSource.isTypeSupported`, loaded in each engine's own
shell. None of these engines is a dependency of the tree; the numbers are evidence, not a support
claim.

| | Qt WebEngine 6.8.2 / Chromium 122 | Ladybird 2026.49.1 | WebKitGTK 4.1 (Debian 13) |
| --- | --- | --- | --- |
| `RTCPeerConnection` | yes | yes | **undefined** (no prefixed alias) |
| `getUserMedia` | yes | yes | API present |
| `getDisplayMedia` | yes | **no** | API present |
| send video | VP8, H.264, VP9, AV1 | **VP8 only** | — (no RTC) |
| recv video | VP8, H.264, VP9, AV1 | VP8, VP9, H.264 | — (no RTC) |
| host bridge | yes, `ping` answers | **no** | not probed (old GTK shell deleted) |
| service workers | yes¹ | hidden | yes |
| MSE H.264 / VP9 | — | not measured | yes / yes |

¹ The Qt run did not test the worker separately; the Manager registers it in Qt today
(`public/js/manager/manager.js:60`).

Reading it: Qt is the only engine that clears every row. Ladybird is a real browser with a useful
RTC stack, but it would lose screen share and the host bridge. WebKitGTK lacks
`RTCPeerConnection` entirely in this build; `getUserMedia` alone is not enough for the chat or
screening.

## 4. Degradation rules

Rules are read from `capabilities()` before a view loads; the page keeps feature-detecting as a
second line of defence.

- **No `display_capture` → hide the Screen source.** `jgSourceKinds()` already inserts `screen` only
  when `getDisplayMedia` exists (`public/js/manager/junderground/01_junderground_iife.js:558`), so
  the page's own detection and the engine's answer agree.
- **No `bridge` → browser mode.** The view loads the Manager as an ordinary page: no app key
  (`bridge.py:338`), no peer Manager windows (`qt_shell.py:1734`), no native video embed. Sign-in
  still works through the ticket cookie; only host-only actions disappear.
- **No `rtc` → disable calls and screening.** Hide or refuse the junderground call controls
  (`...01_junderground_iife.js:205`) and the screening's Connect me, rather than opening a peer
  connection that cannot exist. This is a refusal, not a fallback to another transport.
- **No `service_workers` → fine.** Registration is already guarded
  (`public/js/manager/manager.js:60`), and the app works without the worker; do not hide anything.
- The remaining flags are additive: a missing `downloads`, `webauthn`, `profiles` or `power` disables
  that host affordance only, never the page.

## 5. Non-goals

- **Engine A is JawnOS's own `jawn-web`.** It is a real, long-term engine built in
  `engine/crates/jawn-web` (HTML/CSS/layout first, then JS and the rest of the
  matrix). Until it clears the matrix, Qt WebEngine and WebKitGTK remain the
  reliability floor and fallback; the compositor scene spine (B) is a separate
  native layer.
- **Not forking Chromium.** A fork is an engine with an unbounded maintenance tail, and it would not
  make the seam smaller.
- **Not changing the default today.** Qt WebEngine remains the default
  (`docs/platform-roadmap.md:54`); `choose_engine` accepts `qt`, `webkit` and the opt-in
  `jawn-web` (2026-12-25, job 00000246), and `auto` still prefers Qt then WebKitGTK.
  §6 keeps the seam, not a second shell.
- **Not moving house APIs into the engine.** The app key, peer windows, Browse, media keep-awake and
  video embed stay in `bridge.py` and the page. An engine that learned them would become another
  JawnOS, not another engine.

## 6. The option taken (2026-12-12)

**Qt WebEngine is the default; WebKitGTK is an opt-in second engine** (D7 amended). The
narrower point is that the shell should be able to host a second engine without becoming a second
shell: a second engine is an implementation of the one seam, not a second shell. The
compositor-backed engine direction — B native spine, A web engine — is in
`docs/compositor-backed-engine.md`; the browser-engine floor below remains the current default until A
clears the matrix.

The 2026-12-11 renderer work is a reminder of why: a dead renderer is a host problem the shell now
recovers from (`desktop/jawnos_desktop/qt_shell.py`, `renderProcessTerminated`), not a reason to swap
engines. Portability is the real trigger — a machine where `qt6-webengine` cannot be installed, or a
measured engine that clears the house matrix below.

| Candidate | What it buys | What it still lacks | Verdict |
| --- | --- | --- | --- |
| **WebKitGTK 4.1** | A smaller GTK-native host, packaged by most distros | `RTCPeerConnection` absent in the measured (Debian) build; screening rides the Qt sidecar there, remote desktop now terminates in the video engine (`jawn-video` `remote` feature, no Chromium needed) | **Taken**, opt-in and capability-gated (`gtk_shell.py`, probed `rtc`). On builds that ship WebRTC it is a full engine. |
| **Ladybird** | An independent engine with a real RTC stack | VP8-only send, no `getDisplayMedia`, no host bridge; not embeddable (LibWebView is a C++ application framework) and not distro-packaged | **Deferred.** Revisit only with an embedding story; the seam reserves the name and the launcher refuses it. |
| **WebView2** | Already the Windows lane (`webview/JawnOSShell.exe`) | The Linux seam does not cover it yet | The next engine to put behind the seam, because it already ships. |
| **Servo** | Rust web engine, Linux/Android, WebGL/WebGPU, WebView API in progress | Needs a spike against the house matrix (RTC, capture, media, storage, Android bridges); JS runtime is SpiderMonkey (C++); upstream no-AI policy limits contributed patches | **Reference engine and prior candidate**; A is JawnOS's own `jawn-web` (`docs/compositor-backed-engine.md`) |
| **CEF / Electron** | Same Chromium cost, larger bundle | No CPU advantage over Qt WebEngine | Not worth hosting. |

A candidate is a full engine only when it clears the rows the house needs — `rtc`, `get_user_media`,
`display_capture`, `bridge`, `profiles`, `downloads` and the codecs in §3. Failing an optional row is
browser mode; the degradation rules in §4 hide that surface rather than opening a control that cannot
work. `choose_engine` refuses anything but `qt`/`webkit` (and `auto`).

What shipped (2026-12-12): `engine.py` registry (availability + declared capabilities,
corrected by each shell's page probe), the resurrected GTK shell behind the same panel
selector, and the Qt sidecar for calls on no-RTC builds. This page remains the yardstick
for the next candidate.

**jawn-web JS backend seam (2026-12-24; SpiderMonkey removed 2026-12-25):** the own `jawn-web` engine's JavaScript
runtime is a capability record separate from the desktop engine entry. The staged
`jawn-web --capabilities` host reports its compiled
`jawnjs`/`none` backends (`v8` is reserved and degrades to
`none`); `desktop/jawnos_desktop/engine.py` `jawn_web_capabilities` parses that
record and `js_runtime_status` applies the §4 honest-degradation rule (auto
prefers `jawnjs`, then `none`; an unavailable explicit
backend reports why and selects `none`). Pure tests:
`desktop/tests/test_jawn_web_runtime.py`; Rust adapter/selection tests:
`t/2118-jawn-web-a47-wiring.t`.

**jawn-web desktop engine entry (2026-12-25, job 00000246):** `jawn-web` is
registered in `ENGINES` beside `qt`/`webkit` and is offered in both panels'
View engine selector (off by default; `auto` still prefers Qt then WebKitGTK,
and `ladybird` stays deferred). `engine.jawn_web_host` looks for the staged
`perl/web/jawn-web` host (`JAWNOS_JAWN_WEB` overrides), `probe_jawn_web` runs
`jawn-web --capabilities` and parses its JS-backend record, and
`available("jawn-web")` is true only when that host answers (else
`JAWN_WEB_HINT` names `perl scripts/build_web.pl`). `declared_capabilities`
for `jawn-web` declares an honest floor — `rtc`, `getUserMedia` and
`displayCapture` false (no native RTC/capture transport yet), `serviceWorkers`
false (guard only), `bridge`/`profiles`/`downloads`/`webauthn` true — so a page
takes the §4 degradations (calls open the Qt sidecar, no Screen source).
`desktop/jawnos-desktop` accepts `--engine jawn-web` (and the `jawnweb`/
`jawn_web` spellings), normalizes aliases, and dispatches to `jawn_web_shell`,
which the desktop shell adapter job (00000248) provides; until then it reports
the missing adapter by name. Until the desktop adapter is verified on the
laptop, saving `jawn-web` from either control panel is refused with an alert
that says "not ready yet" and keeps the previously saved engine
(`engine.NOT_READY`/`revert_engine`). Tests:
`desktop/tests/test_jawn_web_runtime.py`, `t/187-desktop-engines.t`,
`t/2118-jawn-web-a47-wiring.t`.

**jawn-web desktop shell adapter (2026-12-25, job 00000248):**
`desktop/jawnos_desktop/jawn_web_shell.py` is the shell `jawnos-desktop
--engine jawn-web` dispatches to. A long-lived view whose session cookie
lapses is refreshed: the loopback proxy retries an upstream 401 once after
`Shell.refresh_session` re-mints the session from the stored ticket
(2026-12-30, job 00000966). It fetches the Manager page through the
desktop's own ticket session (`qt_shell.ticket_candidates`/`manager_url`, the
same login the Qt and WebKitGTK shells use), serves it to the staged
`perl/web/jawn-web host` process through a loopback HTTP proxy that adds the
session cookie, `Origin`, `Referer` and `X-Requested-With` upstream and
forwards the Manager's live WebSocket, and injects a document-start script
with the marker, the `declared_capabilities("jawn-web")` record and a
`window.webkit.messageHandlers` shim (`jawnos`, `jawnos_browse`) posting to
the proxy's token-gated `/__jawn_bridge/` endpoint. `BridgeActions` answers
the house bridge with `bridge.py`/`native_windows.py`/`native_apps.py`
(`app_pubkey`/`app_sign`, `browse`, `rtc_sidecar`, `media_state`, native
window/app actions, `page_windows`). The engine RTC/mediaDevices shims are
withdrawn where the declared floor is false, so section 4 applies (calls open
the Qt sidecar, the Screen source is hidden). Embedding path: a separate
window process: a Wayland toplevel when `WAYLAND_DISPLAY` is set, or an X11
window on an X11 session (the laptop's XFCE) when the staged host was built
with the optional `x11` feature (`jawn-ui` `X11Window`). The shell runs the
Qt control panel and tray (`jawn_web_panel.py`) around that view, like the Qt
and GTK engines, and answers the page's `admin_console` bridge action by
opening the panel; a headless session still exits 2 with a message naming the
missing display. Switching back to qt/webkit is the saved engine setting or
`--engine`, with no code change. The standalone host restores saved
`window_width`/`window_height` from `desktop.json` when explicit `--width` or
`--height` flags are absent; invalid or zero values fall back to the adapter
defaults, and the resolved size is what the Shell passes to the host. Tests:
`desktop/tests/test_jawn_web_shell.py` and `t/2175-jawn-web-desktop-shell.t`.

**jawn-web X11 host and control panel (2026-12-28):** `jawn-ui` adds an
optional `x11` feature (`X11Window`, plain libX11) and `jawn-web` uses it when
the session has no Wayland compositor, so `jawnos-desktop --engine jawn-web`
loads on the laptop's XFCE/X11 instead of exiting 2. The X11 adapter opens an
X Input Method (`XOpenIM`/`XCreateIC`, with `setlocale` before the display
and `XSetLocaleModifiers` loading `XMODIFIERS`), focuses the input context after
mapping, routes events through `XFilterEvent` (with a null window, so XIM
protocol messages reach the callbacks) and `Xutf8LookupString`, and turns preedit
start/draw/done callbacks into `InputEvent::Preedit` plus committed text into
`InputEvent::Text`; the DOM composition events carry the preedit/commit text in
`data` as well as `detail` (falling back to `XIMPreeditNothing` or plain X key lookup
when an input method is unavailable). `scripts/build_web.pl`
passes the `x11` feature to the jawn-web host when libX11 is available. `jawn_web_panel.py` gives the
engine the Qt control panel and tray (`ControlPanel`, show view/log, restart,
the engine selector and the admin/console bridge action); `--panel` opens the
panel beside the view, and `--capture`/`--measure-pid` are one-off launches
that do not forward to a running desktop. Tests: `t/2101-jawn-ui-engine.t`,
`t/2109-web-engine-build.t`, `desktop/tests/test_jawn_web_shell.py`.

**jawn-web progress capture (2026-12-27, jobs 00000470, 00000474):** `jawn_web_shell
--capture OUT` renders the authenticated Manager page once through the staged
host's `render` path (no Wayland session needed) and writes OUT as PNG when
ImageMagick is installed, else OUT.ppm. `--mode NAME` saves the Manager layout
and drives the page's own layout switch (`desk`, `leaderboard`, `clockface`,
`calendar`, `narrator`, `timeline`, `continent`); a canvas layout loads its
printers lazily, so a canvas mode gets a longer default settle (12000 ms) than
the desk (2500 ms). For a canvas mode the capture fetches the
`appointment_viewer` JSON through its loopback proxy and injects it as
`window.__jawnCapturePayload` for the page's own `graphicalize()` to paint (the
render path's XHR does not complete today), and the capture page holds
`clothesLineAtRest()` true and `jawn_painting_resting()` false. Because a top-level
`var` is not a `window` property under jawnjs, the mode script mirrors the
Manager's `jawnos_app_scripts`/`jawnos_app_entry`/`jawnos_chunk_apps`/
`jawnos_page_parts`/`jawnos_toggle_apps` onto `window` before the lazy switch
runs, so the `displaypaint` chunk (`headerPrinter` and the shared printer
state) loads ahead of the layout printers. The engine's canvas shim has no
`arcTo` yet, so the same script adds a `ctx.arcTo` polyfill (tangent points and
a `quadraticCurveTo` corner) to every context it can reach, which the Manager's
`roundRectPath` (texture rows and click effects) needs. The mode script
keeps retrying until the layout has drawn (no short settle stop; the host's
`--settle-ms` bounds it); `--settle-ms N` overrides the settle window and
`--json` prints the capture record (out/format/bytes, mode, size, `payload`/
`payload_bytes`, the page's script counts and pump errors). The
capture default size is 1280x800; `--width`/`--height` override it, and
`--runtime` picks the host's JS backend. A canvas mode whose layout the page
cannot draw in the current render path stays on the saved layout and the
record's `pump_errors`/`stderr_tail` names the page error. Tests:
`desktop/tests/test_jawn_web_shell.py`.

**House X11 session ensures ibus/XIM (2026-12-29, job 00000770):** the X11 adapter's XSetLocaleModifiers + XOpenIM sequence only reaches an input-method server when the graphical session exports `XMODIFIERS` and runs ibus; on the house XFCE/LightDM laptop (`vivotop`, X11 `:0`) ibus was installed (`ibus-daemon`, `/usr/lib/ibus/ibus-x11`, `ibus-libpinyin`) but not started and the jawnos-desktop environment had empty `XMODIFIERS`/`GTK_IM_MODULE`/`QT_IM_MODULE`, so the ibus XIM bridge never registered. The supported house launcher now guarantees the IM environment: `desktop/jawnos_desktop/ime_setup.py` sets those defaults with `os.environ.setdefault` on a graphical Linux session (existing per-variable values and `JAWNOS_NO_IBUS=1` win; `JAWNOS_IME_AUTOSTART=0` disables only the spawn), and the `desktop/jawnos-desktop` entry calls `ensure_linux_ime()`, which best-effort starts a detached `ibus-daemon -drxR` when ibus is present and not already running. `apply_ime_env` runs env-only at package import (no subprocess); the shell builds engine/perl child environments from `os.environ` (`core_process`), so the jawn-ui X11 host inherits the variables and `XOpenIM` finds the ibus bridge. Remote verification on 2026-12-29 sourced the desktop env and brought the stack up (`ibus-x11` + libpinyin, `xprop -root XIM_SERVERS` reports the ibus server on `:0`). Decisions and the injectable which/pgrep/spawn are covered by `desktop/tests/test_ime_setup.py` (16 cases). The X11 host also carries its own fallback for a session that exported no `XMODIFIERS` (a bare XFCE/LightDM session or a non-house launcher): `x11.rs` `open_ime` tries `@im=ibus` first when `XMODIFIERS` is unset or blank, and drops back to Xlib's built-in local XIM (`@im=local`, or the unset-env default) when the session value names a server that is not running, so a configured value still wins and typing never goes dead. Rust tests `open_ime_tries_ibus_when_session_exports_no_xmodifiers` and `open_ime_honors_a_session_xmodifiers_before_the_local_fallback` pin the order. The focused-field preedit/commit pass with an observable live session and the phone/real-compositor verification remain hands-on.

**jawn-web app capture (2026-12-27, job 00000488):** `--app NAME` (repeatable:
`music`, `gallery`, `folders`) opens the app's real Manager window in the
`--capture` frame. Because the render path's XHR does not complete, the capture
tool fetches `/manager/<app>?window_maker=yes` through its proxy (unwrapping a
JSON `window` envelope) and the page mounts the window with `windowMaker()` on a
fragment built by `document.createDocumentFragment()` — jawn-web has no
`<template>.content`, which `windowResponseFragment()` relies on — and runs
`musicInit()` after the Music window. The capture record also carries `apps`,
`wall_ms`, `cpu_ms`, `cpu_pct` and `maxrss_mb` (the render host's CPU/RSS over
the capture) so an app view's CPU cost is visible. `--folder PATH` sets the
directory the `folders` window lists (default: the Manager's saved folder).
`login_session` tries every ticket candidate and accepts one only when the
Manager answers `/manager` 200 to an XHR from its session — a rotated or
installed ticket still sets a cookie, and the HTML Gate page also answers 200,
so neither a cookie nor a plain GET is a login. Tests:
`desktop/tests/test_jawn_web_shell.py`.

**jawn-web laptop measurement (2026-12-25, job 00000249):** the real Manager
page was loaded on the laptop through the adapter's render/offscreen path
(XFCE/X11; no Wayland compositor there): ticket login and a 164 KB Manager
page, bridge app_pubkey/app_sign/media_state ok, proxy WebSocket tunnel 101,
and 0.99 s / 0.54 s CPU / ~147 MB PSS for the 1280×800 jawnjs load with two
script failures (jQuery UI `toLowerCase`; Manager bundle watchdog) filed as
jobs 00000270/00000271. The host binary now installs the wire transport after
`Page::parse` (it defaulted to `OfflineTransport`), and the adapter rewrites
the absolute `ws_url` through `/__jawn_ws/`. A live host loop on the laptop
awaits a Wayland session (job 00000272).

**jawn-web seam capability report (2026-12-26, job 00000330):** the seam's
per-feature answers come from the staged host's own `--capabilities` record,
not a hardcoded list. `engine.jawn_web_capabilities` carries the host's
`capabilities`/`reserved`/`console` fields through;
`engine.jawn_web_feature_report` turns them into `{feature, available, reason}`
rows (`host`, `js_runtime`, `console`, `threads`), each with a named reason
when a partial or missing build lacks the feature; and
`engine.declared_capabilities("jawn-web", host_record)` raises the `console`
and `threads` floor only where the staged host reports them (the RTC/capture
floor stays false). `jawn_web_shell.probe_facts` reports the feature rows.
Tests: `desktop/tests/test_jawn_web_runtime.py`, `t/2201-jawn-web-rebaseline.t`.

**jawn-web capability/degradation report and rollback checks (2026-12-31, job 00000315):**
`engine.degradation_report(caps)` turns the capability record into the
section 4 rows (`display_capture` -> `hide_screen_source`, `bridge` ->
`browser_mode`, `rtc` -> `refuse_calls_and_screening`, `service_workers`
always `degraded: false`/`action: none`, missing `downloads`/`webauthn`/
`profiles` -> `hide_<feature>_affordance`), and `jawn_web_shell.probe_facts`
reports it under `degradation` from the real staged host record (a missing
host lowers the host-affordance floor so bridge degrades to browser mode).
`rollback_default(settings, "auto")` now resolves to `legacy_default_engine()`
(never back to the flipped jawn-web), `flip_default` refuses a `NOT_READY`
engine, and `engine_for_launch` falls back to the legacy chain for a
`NOT_READY` saved or requested engine as well as an unavailable one. Tests:
`desktop/tests/test_jawn_web_runtime.py` (`test_degradation_report_follows_section4_rules`,
`test_probe_facts_reports_capabilities_and_degradation_from_the_host`,
`test_rollback_path_not_ready_gate_and_legacy_fallback`) and
`t/2213-jawn-web-a11-default-flip.t`.

**WebSocket page sockets and host override (2026-12-28):** the adapter rewrites
every page socket URL global (`ws_url`, `mail_ws_url`, `paperboy_url`), not only
the Manager's `ws_url`, through `/__jawn_ws/` — a Mailbox or paperboy socket
otherwise kept its absolute `wss://` URL, which the default build (no
`native-tls` feature) cannot dial. `engine.jawn_web_host` now lets an explicit
`JAWNOS_JAWN_WEB` path win (an absent override is unavailable, never a fallback
to another checkout's staged host). The Manager websocket script fixes its
uuid dedup ring (keyed by uuid, type and raw frame, never dropping a
`notification_update` that reuses its notification's uuid), its mail neighbour
typo/selector, full-stop heartbeat clearing and `browser_tab_id` fallback.
Tests: `t/2262-websocket-js-bugs.t`, `desktop/tests/test_jawn_web_shell.py`,
`t/187-desktop-engines.t`.
