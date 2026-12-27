# JawnOS compositor — handoff

**Status:** started 2026-12-22. The end state is a **JawnOS-owned Wayland
compositor** (wlroots 0.20), not Sway or Treeland. Sway remains the table's
interim session and XFCE remains the fallback until the compositor session is
solid on the table. This file is the handoff map: what exists, how to run and
test it, the contracts to keep, and what is next.

Related docs: `docs/desktop-wayland.md` (the wider Sway/desktop plan),
`docs/compositor-backed-engine.md` (the scene engine and per-window content
surfaces, with slices), `desktop/wayland/README.md` (the Sway setup guide),
`desktop/compositor/README.md` (the compositor's short README).

## What exists

| Piece | Where | State |
|---|---|---|
| Compositor binary | `desktop/compositor/main.c` + `wm.c`/`wm.h` + `background.c`/`background.h` | wlroots 0.20: backend/outputs, renderer/allocator, named scene trees (background, windows, chrome, overlays) with a compositor background rect/PPM image (binary P6 or ASCII P3), xdg-shell toplevels/popups (an unparented popup, such as a GTK menu opened from a layer-shell window, goes in the windows tree and still gets its configure instead of passing NULL to wlroots and crashing the session), wlr-layer-shell for `jawnos-shell` and interactive layers (keyboard focus for exclusive/on-demand surfaces such as fuzzel), seat/keyboard/pointer/cursor, interactive move/resize, data device/clipboard, keybindings, ext-idle-notify-v1 + idle-inhibit-v1 with activity on input, ext-session-lock-v1 with a hidden content tree and black backdrop, output DPMS |
| Window policy | `desktop/compositor/wm.c` / `wm.h` | pure C, no wlroots: page fills usable area, native windows float 70% centred, desks (page moves, native stays), stack order, focus/raise/cycle, hit test, floating/fullscreen/minimized restore, floating windows clamp inside the usable area when it changes and resize from their visible, unoccluded edges (`jw_wm_resize_at` returns only the topmost window edge, so a higher floating window interior never starts a hidden lower resize), page-window registry and merged native/page stack rows; the native jawn-ui coordinator bar (xdg app_id `jawnos-coordinator`, `jw_is_coordinator_app`) is a full-width strip at the bottom of the usable area (`jw_wm_coordinator_bar_rect`, 32px), never floated/dragged/resized/fullscreen/minimized, follows the active desk, sorts top-most for restack and hit-testing, and is left out of `list` and `cycle`; `main.c` draws no frame/title bar or open animation for it |
| Window chrome and animation | `desktop/compositor/titlebar.c` + `titlebar.h` + `main.c` (`frame_create`, `refresh_frames`, `anim_tick`, `ghost_add`, `titlebar_toplevel_at`, `titlebar_click`) | native and page toplevels wear a JawnOS accent frame (2px focused, 1px unfocused), a compositor-drawn 22px title bar above the content (5x7 bitmap font, focus-aware palette, UTF-8 titles decoded per code point with a '?' fallback; excluded from `snapshot`/`page-snapshot`), a 200ms open slide and 160ms move/resize/pile animation on the compositor timer; a closing window leaves a 160ms fading ghost that outlives the client's immediate unmap. Native and page title bars draw minimize/fullscreen/close buttons (`jw_titlebar_button_at`); a left press focuses the window, hits a button (native close sends xdg close, minimize/restore and fullscreen toggle use the `wm.c` model; page hits queue `close`/`minimize`/`fullscreen` in the wm page-action queue for the page's `page-actions` drain) or drags a native window by the bar. `JAWNOS_COMPOSITOR_ANIMATIONS=0` disables motion |
| XDG decorations | `desktop/compositor/main.c` (`server_new_xdg_decoration`, `decoration_set_server_side`, `xdg_decoration_*`) | advertises `zxdg_decoration_manager_v1` and forces `SERVER_SIDE` decoration, so Wayland clients leave decoration to the compositor frame/title bar; re-applied on `request_mode` and after the initial commit (wlroots asserts if scheduled before the xdg surface is initialized) |
| Screen capture protocols | `desktop/compositor/main.c` (`server.screencopy`, `server.image_copy_capture`, `server.image_capture_sources`, `server.xdg_output`, `server.export_dmabuf_mgr`) + `desktop/wayland/jawnos-portals.conf` | exposes `wlr-screencopy-unstable-v1` (grim and older portals), `ext-image-copy-capture-v1` with `ext-output-image-capture-source-v1` (modern portal backends), `export-dmabuf-unstable-v1` and `zxdg_output_v1` (output names/geometry); wlroots serves output capture from output commits, so the compositor just creates the managers. `jawnos-portals.conf` routes xdg-desktop-portal ScreenCast and Screenshot to `xdg-desktop-portal-wlr` and is shipped by `desktop/mkosi/mkosi.extra/usr/share/xdg-desktop-portal/`. Verified headless with `grim` and an ext-capture shm probe; the IPC `screenshot`/`snapshot`/`page-snapshot` paths stay separate |
| Page-window reporting | `public/js/manager/taskbar/03_page_windows.js` + `desktop/jawnos_desktop/native_windows.py` (`report_page_windows`) + `desktop/compositor/ipc.c` | the compositor session marks `JawnDesktop.hostWindows`; the page reports its `.wind`/`.assistant_view` rows (id, app, title, desk number, rect, z, visible, fullscreen) over the `page_windows` bridge action, which sends `page-windows clear`, `page-window ...` and `page-window-fullscreen <id> <0|1>` to the compositor |
| Page content surfaces | `desktop/compositor/main.c` (`toplevel_sync_role`, `restack_windows`) + `desktop/compositor/ipc.c` + `desktop/jawnos_desktop/compositor_ipc.py` | a toplevel with xdg app_id `jawnos-window:<page id>` (or a title starting with that prefix) binds to that page-window row instead of entering the native window table; the compositor places and sizes it at the row's rect, shows it only on the row's active desk and reported visibility, orders it with native toplevels by the merged stack (focus restacks by row order), marks rows `occluded` when a higher visible row covers them, gives it keyboard focus and a per-window capture (`page-focus`, `page-snapshot`), cycles focus across bound page surfaces and native windows by stack (`Super+Tab`/`cycle`), refocuses the top merged row on close/minimize/desk switch, keeps a focused page row across the page's `page-windows clear`/re-report (a focused row reported hidden or gone gives focus to the top visible row), follows a row to its desk on `page-focus`, and the `list` row reports `surface`/`focused`/`fullscreen`/effective `visible`/`occluded`; `list`/`status` advertise `page_surfaces:true`. Its title-bar controls queue `close`/`minimize`/`fullscreen` for the page (`page-actions` drains them; page-window reporting returns them to the page) |
| Per-window content views | `desktop/jawnos_desktop/content_views.py` + `desktop/jawnos_desktop/qt_shell.py` + `lib/JawnOS/Controller/manager_misc4.pm` + `templates/layouts/manager.html.ep` | on the compositor session the Qt shell opens one top-level Manager view per reported page window in solo mode (`/manager?solo=1&app=...&timestamp=...`); the view binds its surface by the `jawnos-window:` title prefix, the coordinator stops painting that `.wind` (`host_surface_window`), and hidden/occluded rows hide (unmap) the view, so they produce no frames |
| Output config | `desktop/compositor/config.c` / `config.h` | reads `output NAME mode WxH`, `output NAME position X Y`, `output NAME scale S`, `output NAME transform <normal|90|180|270|flipped|flipped-90|flipped-180|flipped-270>` and `output NAME enable|disable` (plus `output * ...` wildcard rules) from the per-machine config dir (`config` then `config.d/*.conf` sorted by name; later lines win); fixed mode when offered, custom mode otherwise; scale is applied at output enable and a configured position places the output in the layout instead of auto placement; a disabled output is not enabled or placed. The output whose layout box contains origin 0,0 is primary and supplies the WM usable area (other outputs still get layers, background, lock surfaces and per-output `screenshot`); removing an output destroys its scene output and layout entry and re-arranges. Runtime mode/enable changes and output state requests share `output_attach_layout_scene`/`output_detach_layout_scene` and re-arrange |
| Display modes | `desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-display` + `desktop/jawnos_desktop/compositor_ctl.py` | on the compositor session reads outputs over IPC (`outputs`), enables a disabled output and sets safe modes with `output <name> enable` / `output <name> mode <WxH>` for `--once`/`--list`/`--cycle`/`--watch`, sets the scale with `--scale S` and the rotation/flip with `--transform T`, and targets one output for `--scale`/`--transform`/`--cycle` with `--output NAME`; `--list` prints scale and transform; Sway keeps `swaymsg`, X11 keeps `xrandr` |
| Input settings | `desktop/compositor/input_config.c` / `input_config.h` + `main.c` (`server_new_keyboard`, `server_configure_pointer`) | reads the Sway `input "<selector>" { ... }` blocks from `$JAWNOS_SWAY_CONFIG` else `~/.config/sway/config` + `config.d/`: keyboard xkb layout/variant/options, the top-level `repeat_rate`/`repeat_delay` keyboard repeat settings, and pointer/touchpad tap, tap button map, drag, drag lock, scroll button, natural scroll, left-handed, DWT, middle emulation, click method, scroll method, accel profile and pointer speed via libinput. Rule order and selectors (`type:keyboard`, `type:pointer`, `type:touchpad`, `*`, device name) follow Sway; `type:pointer` also selects a touchpad |
| Touch and tablet | `desktop/compositor/main.c` (`server_new_input`, `server_new_touch`, `server_new_tablet`, `server_new_tablet_pad`, `server_cursor_touch_*`, `server_cursor_tablet_*`, `tablet_pad_*`, `titlebar_touch_press`, `titlebar_press`) | touch devices attach to the cursor and forward to `wl_touch` through `wlr_seat_touch_notify_down/motion/up/frame` (surface-local coords, lock surface target while locked, title-bar control buttons tap like a click); a non-button title-bar press starts a drag tracked by touch id (`process_cursor_move_at` moves the window in layout coords, up/cancel resets); the seat advertises `TOUCH` while a touch device is attached. Tablet tools attach to the cursor and are emulated as a left pointer (proximity/axis warp the cursor, tip maps to `BTN_LEFT`, side buttons forward as pointer buttons, title-bar buttons/drag work) and also speak `tablet-v2`: the compositor exposes `zwp_tablet_manager_v2`, registers each tablet/tool/pad, sends surface-local proximity/motion, down/up with an implicit grab, pressure, distance, tilt, rotation, slider, wheel and tool buttons to surfaces that bind tablet-v2 (pointer emulation otherwise), honors tool `set_cursor`, and pairs each pad with its sibling tablet by libinput device group for pad enter/leave, buttons, rings, strips and modes. Tablet pads and tablet-v2 (pressure/tilt/rotation/slider/wheel and pad controls) are in |
| XWayland | `desktop/compositor/main.c` (`server_new_xwayland_surface`, `x11_surface_*`, `xwayland_ready`) | `wlr_xwayland_create(..., lazy=true)` starts XWayland on demand and exports `DISPLAY`; X11 windows join the same `toplevels` list and `wm.c` model as native Wayland toplevels (floating, frame/title bar, focus, IPC `list`/`close`/`minimize`/`fullscreen`, Guide capture). Geometry is pushed back with `wlr_xwayland_surface_configure`; title/class, configure/move/resize/minimize/maximize/fullscreen/activate requests are handled; override-redirect windows are placed directly without a frame or model row. XWayland restarts lazily when its last client leaves (`Restarting Xwayland (lazy)`), so a connection/closing check should cover the session |
| Window IPC | `desktop/compositor/ipc.c` / `ipc.h` | user-only Unix socket, one text command per connection, one JSON line per response |
| Per-window capture | `desktop/compositor/main.c` (`capture_region_ppm`, `ipc_snapshot_cb`, `ipc_screenshot_cb`) | `snapshot <id> <path> [scale]` composites the toplevel's scene subtree (subsurfaces/popups, transform, source box, destination size, opacity) into a binary PPM P6 with returned `x`/`y` origin; `screenshot <path> [output]` captures the visible output; both refuse while locked |
| Build | `desktop/compositor/build.sh` + `build-lock.sh` | `build.sh`: `pkg-config wlroots-0.20` + `wayland-server` + `xkbcommon`, generates the layer-shell header; `build-lock.sh`: `wayland-client` + `cairo` + `wayland-scanner`, generates the vendored `ext-session-lock-v1` client header/code and builds `jawnos-lock-ui`. Both take `--if-stale` (answer `fresh:` when the binary is current), stage atomically, and print `built:` for the git watcher |
| Lock screen | `desktop/compositor/lock_ui.c` + `desktop/jawnos_desktop/lock.py` + `desktop/jawnos-lock` | `jawnos-lock-ui` takes `ext-session-lock-v1` and draws the Cairo padlock frame; an unplugged output's lock surface and `wl_output` are destroyed from the registry `global_remove` handler; `jawnos-lock` drives it: locks this screen by default (`--scope all` locks the whole house) through `/manager/lock_session` using this machine's paired device id, asks paired devices through `padlock_phone_show`, polls `padlock_state`, sends `unlock` when the screen opens |
| Compositor power control | `desktop/jawnos-compositor-ctl` + `desktop/jawnos_desktop/compositor_ctl.py` | `dpms on|off`, `background`, `status`, `outputs [--json]`, `output <name> mode <WxH>`, `output <name> scale <S>`, `output <name> transform <T>` and `output <name> enable|disable`, plus `window`, `desk`, `cycle`, `snapshot`, `screenshot`, `pages [--json]` and `page <id> close|minimize|fullscreen` over the IPC socket for `jawnos-idle`, `jawnos-display` and the Power idle policy; `outputs` text rows print name, mode, layout box, scale and transform (`--json` keeps the full rows); `pages` reports an unavailable or refusing compositor as an error instead of empty rows |
| Session wrapper | `desktop/wayland/jawnos-compositor-session` | builds the compositor and lock surface with `--if-stale`, so a missing binary is built and a stale one is rebuilt after a pull; exports cursor/desktop env, supports `--dry-run`, execs compositor with `--startup <services>` |
| Session services | `desktop/wayland/jawnos-compositor-session-services` | starts polkit agent, `jawnos-display --once` (found on PATH or in the checkout, run in the background), `jawnos-session` (audio/jawn/desktop), `jawnos-wallpaper`, `jawnos-shell`, `jawnos-usage` (retrying while an old session still holds its lock), `jawnos-idle`; supervises the desktop session and respawns it after JAWNOS_SESSION_RESTART_DELAY (default 2s) when the view exits; the TERM/INT/HUP trap tears the rest down; exports WAYLAND_DISPLAY/XDG_CURRENT_DESKTOP/XDG_SESSION_TYPE/XDG_RUNTIME_DIR to systemd --user. The native coordinator bar (`perl/ui/jawn-ui-coordinator`, streamed by `scripts/engine_coordinator_bridge.pl` from the compositor `list` socket) is an opt-in session service: it launches only with `JAWNOS_NATIVE_COORDINATOR=1` and a staged executable host, and is skipped otherwise, so the Qt shell withdraws its taskbar chrome under the same flag (native_coordinator.HOST_MARKER_JS) while the Qt coordinator stays the default until the handoff is verified on the compositor session machine |
| LightDM entry | `desktop/wayland/jawnos-compositor.desktop.in` | `Name=JawnOS Compositor`, `Exec=@SESSION@`, `DesktopNames=jawnos`; installed on the table as `/usr/share/wayland-sessions/jawnos-compositor.desktop` |
| Python IPC client | `desktop/jawnos_desktop/compositor_ipc.py` | `socket_path`, `available` (a real Unix socket), `request`, `windows` (native rows), `page_rows`/`page_rows_from_response`, `page_window_set`, `page_windows_clear`, `page_window_fullscreen`, `page_focus`, `page_snapshot`, `page_action`, `page_actions`, `action`, `snapshot(scale)`, `screenshot`, `dpms`, `outputs`, `output_rows`, `output_mode`, `output_scale`, `output_transform`, `background_colour`, `background_image`, `switch_desk`, `cycle` (validated direction), `status` |
| Page/shell window list | `desktop/jawnos_desktop/native_windows.py` | prefers the compositor IPC when its socket is a live Unix socket; keeps explicit `runner=` and the Sway fallback intact; page-window reporting stops on a failed desk switch |
| Guide desktop reader | `scripts/desktop_x11.pl` | `jawnos` backend for `--status`, `--windows`, `--window`, `--act`, and `--read` (window snapshot with returned origin + tesseract OCR, same JSON shape as Sway/X11); `--status` reports active desk, usable area, window/page counts and `page_surfaces`; page-window content surfaces are included (`kind => page`), activated with `page-focus`, actioned with `page-action` and captured with `page-snapshot`; compositor JSON `ok:false` replies stay errors rather than becoming empty window lists |
| Compositor wallpaper/backdrop | `desktop/jawnos_desktop/wallpaper.py` + `desktop/jawnos_desktop/qt_shell.py` + `public/js/chunks/backgroundprinter.js` | on the compositor `jawnos-wallpaper` sends the pick over IPC (PPM image or colour); the main page gets `JawnDesktop.hostBackdrop`, a transparent Qt surface and empty `#background` canvas while keeping the tone/ink helpers; Sway keeps `swaybg` |
| App-time watcher | `desktop/jawnos_desktop/usage.py` | `--source compositor` (auto picks it when the socket exists): polls the compositor's focused window, ignoring hidden, minimized, unmapped, occluded and unbound focused page rows; Sway and X11 sources stay |
| Idle/lock Power integration | `desktop/jawnos_desktop/idle.py`, `scripts/jawnos_power.pl`, `lib/JawnOS/Domain/Power.pm` | `jawnos-idle --source` auto picks compositor: swayidle + `jawnos-lock` + `jawnos-compositor-ctl`; a missing swayidle warns once rather than every poll; Power reports the `compositor` screen/lock method. The idle saver's X11 probe (`scripts/jawnos_power.pl idle` + `scripts/jawnos_idle_x11.py`) reads DPMS/idle for an XFCE/X11 session and restores the saved plan on wake; XFCE's screen timer is set through xfconf |
| Tests | `t/jawnos-compositor.t`, `t/jawnos-compositor-session.t`, `t/jawnos-compositor-ipc.t`, `t/jawnos-lock.t`, `desktop/tests/test_compositor_ipc.py`, `desktop/tests/test_jawnos_display.py`, `desktop/tests/test_lock.py`, `desktop/tests/test_idle.py`, `desktop/tests/test_usage_sites.py` | pure model/config unit tests + fake-socket IPC/lock/display tests + source/build assertions; full compiles when the development packages are present (table) |

Landed slices: `v0.1.6811` first wlroots slice, `v0.1.6816` session wrapper
and entry, `v0.1.6818` IPC/Guide backend, `v0.1.6826` per-window snapshot,
`v0.1.6832` output-mode/teardown/usage fixes and this handoff, `v0.1.6834`
layer-shell keyboard focus and idle/inhibit notifications, `v0.1.6848` the full
capture slice (subsurfaces/popups/transform/scale/screenshot), ext-session-lock-v1,
the padlock lock screen (`jawnos-lock`) and the compositor idle/DPMS Power
integration, then the scene layers and compositor background with the
`jawnos-wallpaper` feed and the page backdrop handoff, then the page-window
registry/stack interleaving, the first window chrome/animations slice, and the
page content-surface binding (app_id prefix, placement/stacking/focus and
per-window page capture), then output layout config (mode/position/scale), the
`outputs`/`output` IPC and `jawnos-display` on the compositor session, and the
clean-exit fixes (XWayland seat setter and the shutdown guard) and the X11
close crash fix (scene-tree guards and animation reset).

## Build and run

```sh
cd /home/jawn/jawnos
sh desktop/compositor/build.sh            # -> desktop/compositor/build/jawnos-compositor
sh desktop/compositor/build-lock.sh       # -> desktop/compositor/build/jawnos-lock-ui

# Headless smoke test (no DRM device; creates an output with the given size):
./desktop/compositor/build/jawnos-compositor --headless 1280x720 \
  --startup 'foot -T probe -e sleep 2'

# Lock the headless session and unlock it from the same shell:
WAYLAND_DISPLAY=wayland-0 ./desktop/compositor/build/jawnos-lock-ui

# Real session (from a TTY or a Wayland session entry):
JAWNOS_COMPOSITOR_SESSION_DRY_RUN=1 sh desktop/wayland/jawnos-compositor-session
sh desktop/wayland/jawnos-compositor-session
```

Rebuild both after pulling compositor changes: `jawnos-compositor-session` runs
both scripts with `--if-stale`, so a stale binary is rebuilt and a fresh one is kept;
the git watcher restages a staged pair after a pull as well.

The native coordinator bar is a Rust/jawn-ui host, not part of the C compositor: `scripts/build_web.pl` builds the wayland-gated `coordinator` example and stages it as `perl/ui/jawn-ui-coordinator` beside `perl/ui/jawn-ui-host` and `perl/web/jawn-web`. The pure default-off launch gate and argv seam is `desktop/jawnos_desktop/native_coordinator.py` (`desktop/tests/test_native_coordinator.py`); `desktop/wayland/jawnos-compositor-session-services` does the background launch over `scripts/engine_coordinator_bridge.pl` only when `JAWNOS_NATIVE_COORDINATOR=1` and that host file is executable, and `JAWNOS_COMPOSITOR_SESSION_DRY_RUN=1 JAWNOS_NATIVE_COORDINATOR=1 sh desktop/wayland/jawnos-compositor-session-services` prints the launch line. Staging and the fake-cargo example build are covered by `t/2109-web-engine-build.t`, and the flagged versus default-off session dry-run by `t/jawnos-compositor-session.t`. It stays default-off: the Qt-shell half of the chrome handoff (B1 step 3) is in `desktop/jawnos_desktop/qt_shell.py` — the session services export `JAWNOS_ROOT` (the installed desktop app's `native_coordinator.repo_root()` prefers it, finding the checkout's bridge and `perl/ui/jawn-ui-coordinator`), the main view calls `native_coordinator.evaluate()` and, when the gate is on, injects `native_coordinator.HOST_MARKER_JS` (a `hostNativeCoordinator` marker and `host_native_coordinator` class), and `public/css/universal.css` withdraws the HTML `#taskbar` so the native bar is the only coordinator chrome while the hidden page keeps the Manager socket, app key and `page_windows` reporting. Tests: `desktop/tests/test_native_coordinator.py`, `t/185-desktop-qt-shell.t`, `t/2102-compositor-content-views.t`; a headless smoke on the box mapped the coordinator toplevel over `engine_coordinator_bridge.pl`. **Verified live on the table (table) 2026-12-24, v0.1.7182:** with JAWNOS_NATIVE_COORDINATOR=1 the native coordinator bar mapped at 0,736 1366x32 (the bottom usable strip), the installed desktop app's env carried JAWNOS_ROOT and JAWNOS_NATIVE_COORDINATOR, `<html>`/`<body>` carried `host_native_coordinator` and `getComputedStyle(#taskbar).display` was `none`, and page surfaces plus the assistant page row were reported while the bar stayed out of `list`. Caveats: under the GLES2 compositor the screenshot/snapshot texture readback of the bar's wl_shm buffer is flat/black (a headless pixman smoke paints it correctly), and the box's DP-3 DRM logged repeated atomic-commit Device or resource busy, so the physical output may not update. The handoff stays default-off; the Slice 5/6 cutover that kills the hidden WebEngine page is still later. The jawnos compositor socket marker keeps it from starting under Sway/XFCE.

Headless mode forces `WLR_BACKENDS=headless` and `WLR_RENDERER=pixman` when
unset and sets `WLR_HEADLESS_OUTPUTS=0` so only the sized output is added.
The table has `wlroots-0.20` development files at `/usr/include/wlroots-0.20`;
dev (Debian) has no wlroots 0.20, so the full build check skips there and the
table is the compile target. Building the lock surface also needs
`wayland-client` and `cairo` development packages and `wayland-scanner` (all on
the table).

Keyboard bindings (Super = Logo): `Super+Q` close focused native window,
`Super+Tab` cycle (Shift reverses), `Super+F` fullscreen, `Super+Space`
floating, `Super+1..9` desk, `Super+Shift+E` exit.

## Contracts

### Window IPC

Socket path: `$JAWNOS_COMPOSITOR_SOCKET` if set, else
`$XDG_RUNTIME_DIR/jawnos-compositor.sock`, else
`/tmp/jawnos-compositor-$UID.sock`. Mode 0600; stale path removed on start and
on clean exit. One command line per connection, one JSON line response; any
malformed/unknown command returns `{"ok":false,"error":"..."}` and never stops
the compositor.

Commands (text lines):

- `list` / `status` — `{"ok":true,"backend":"jawnos-compositor","page_surfaces":true,"active_desk":N,"usable":[x,y,w,h],"windows":[{...}]}`. Rows are ordered bottom to top by `stack`; native rows have `"kind":"native"` and numeric `id`, page rows have `"kind":"page"`, string `id`, and `app`, `name`, `title`, `x`, `y`, `w`, `h`, `mapped`, `visible`, `focused`, `surface`, `occluded`, `desk`, `stack`. `visible` is effective visibility (reported visible on the active desk), `mapped` is the page-reported visibility, `surface` says a content surface is bound to the row, `occluded` says a higher visible row covers its rect whole, and `focused` mirrors page focus. Both carry the same geometry/state fields native consumers expect; `compositor_ipc.windows()` returns only native rows and `page_rows()` only page rows. `compositor_ipc.supports_page_surfaces()` reads the capability. The native coordinator bar (`jawnos-coordinator`) is compositor chrome, not a window: it is omitted from `list`/`status` and never cycled.
- `focus <id>`, `close <id>`, `fullscreen <id>`, `floating <id>` — act on one window; `{"ok":true,"id":N}`.
- `minimize <id> [0|1]` — minimize (default 1) or restore (`0`).
- `move <id> <x> <y> <w> <h>` — set floating geometry (non-page).
- `desk <n>` — switch JawnOS desk (page follows; native windows stay).
- `cycle <1|-1>` — cycle focus.
- `snapshot <id> <path> [scale]` — composite the toplevel's scene subtree
  (subsurfaces and popups included; buffer transform, source box, dest size and
  opacity honoured) to a binary PPM P6; returns
  `{"ok":true,"id":N,"path":"...","width":W,"height":H,"x":X,"y":Y,"scale":S}`
  where `x`/`y` is the layout origin and `W`/`H` are output pixels (`scale`
  1..4). Paths containing whitespace are refused. Refused while locked.
- `screenshot <path> [output]` — write the visible composited output at its
  layout box as a PPM P6; returns `{"ok":true,"path":"...","width":W,"height":H,"x":X,"y":Y}`.
  Refused while locked.
- `dpms <on|off>` — enable or disable every output (the idle policy's screen
  off/on); `{"ok":true,"dpms":"on|off"}`.
- `outputs` — list the compositor's outputs:
  `{"ok":true,"outputs":[{"name":"HEADLESS-1","x":0,"y":0,"w":1280,"h":720,"mode_width":1280,"mode_height":720,"scale":1.0,"transform":"normal","enabled":true,"modes":["1280x720"]}]}`.
  `x`/`y`/`w`/`h` is the layout box, `mode_width`/`mode_height` the current
  mode (custom modes fall back to the output size), `transform` the current
  rotation/flip and `modes` the offered fixed modes; `compositor_ipc.outputs()` normalizes these rows.
- `output <name> mode <WxH>` — switch one output's mode at runtime (the offered
  fixed mode, else a custom mode), then re-lay out layers, the usable area and
  the background; `{"ok":true,"name":"HDMI-1","mode":"1366x768"}`. A bad
  mode or unknown output is `{"ok":false,"error":"..."}`.
- `output <name> scale <S>` — set one output's scale factor (0.5..4) at
  runtime and re-lay out layers, the usable area and the background;
  `{"ok":true,"name":"HDMI-1","scale":1.50}`. A bad scale or unknown output
  is `{"ok":false,"error":"..."}`.
- `output <name> transform <normal|90|180|270|flipped|flipped-90|flipped-180|flipped-270>` —
  rotate or flip one output at runtime and re-lay out layers, the usable
  area and the background; `{"ok":true,"name":"HDMI-1","transform":"90"}`.
  A bad transform or unknown output is `{"ok":false,"error":"..."}`.
- `output <name> enable|disable` — enable or disable one output at runtime;
  enabling commits the output and attaches its scene output/layout entry
  (at the configured position when present), disabling detaches both and
  gives its usable area back; `{"ok":true,"name":"HDMI-1","enabled":true}`.
  Disabled outputs still appear in `outputs` with `enabled:false` and a zero
  layout box.
- `background plain <#RRGGBB>` (alias `colour`/`color`) — set the solid
  background colour (clears any picture); `{"ok":true,"background":"plain","colour":"#..."}`.
- `background image <path> [<#RRGGBB>]` — load a PPM picture (binary P6 or
  ASCII P3; samples scale from any maxval 1..65535 to 8 bits; the compositor
  scales/crops it cover-style to the output layout; the optional colour stays
  behind/for plain) and set it as the background;
  `{"ok":true,"background":"image","path":"...","width":W,"height":H}`.
  The picture is drawn from the `background_tree` scene layer, below every
  window and layer-shell surface, and is cleared by `background plain`.
- `page-windows clear` — drop every page-reported window row; `{"ok":true}`. The
  focused page row's id is remembered across the clear, so the snapshot's next
  `page-window` rows keep focus on the same row; a focused row that is reported
  hidden or missing gives focus to the top visible row when `page-actions`
  settles the report.
- `page-window <id> <app> <desk> <x> <y> <w> <h> <z> <visible> [title]` — add or
  replace one page-reported row (the title is the remaining text, spaces
  kept); the compositor translates `x`/`y` to the mapped JawnOS page origin and
  returns `{"ok":true,"page_window":"<id>"}`. The page bridge sends a
  snapshot as `desk <active>`, `page-windows clear`, then one `page-window` per
  row. The compositor still renders the page as one toplevel; this registry is
  the model seam, and a per-window content surface binds to a row by setting
  its xdg app_id to `jawnos-window:<page id>`, or (for a legacy view that
  cannot set a per-window app id) by starting its xdg title with that prefix.
- `page-actions [id]` — drain the queued page-window control actions (all, or only that page id's while leaving the rest queued);
  `{"ok":true,"actions":[{"id":"<id>","action":"close|minimize|fullscreen"}]}`.
- `page-action <id> <close|minimize|fullscreen>` — queue one control action for
  the page to apply to that DOM window; `{"ok":true,"id":"<id>","action":"..."}`.
- `page-focus <id>` — focus the page content surface bound to that row and
  mark it focused in `list` (clears native focus); following a row on another
  desk switches to that desk, as focusing a native window does;
  `{"ok":true,"page_window":"<id>"}`.
  Refused while locked or when no surface is bound.
- `page-snapshot <id> <path> [scale]` — composite the bound page surface's
  scene subtree into a binary PPM P6, with the same scale and `x`/`y` origin
  contract as `snapshot`; `{"ok":true,"page_window":"<id>",...}`. Refused
  while locked or when no surface is bound.

Scenes are layered `background_tree` < `windows_tree` < `chrome_tree` <
`overlay_tree`; the lock screen uses `overlay_tree` and hides both content
trees. `screenshot` includes the background rect.

`compositor_ipc.py` wraps all of these. `native_windows.windows()` filters
`PAGE_APPS` and `TASKBAR_SKIP_APPS` as before; `action()` whitelist is
`focus`, `close`, `fullscreen`, `floating`; `switch_desk()` accepts numeric
desk ids only for the compositor. `available()` requires a real Unix socket; `cycle()` rejects a non-numeric direction; `page_rows_from_response()` normalizes a checked `list` reply. `page_surface_app_id(window_id)` builds the
`jawnos-window:` app_id a content surface advertises; `outputs()`,
`output_mode(name, width, height)`, `output_scale(name, scale)` and
`output_transform(name, transform)` wrap the display-mode commands and
`jawnos-compositor-ctl` exposes the same set for scripts.

### Screen capture and portal

The compositor creates `wlr_screencopy_manager_v1`
(`zwlr_screencopy_manager_v1` v3), `wlr_ext_image_copy_capture_manager_v1`
with `wlr_ext_output_image_capture_source_manager_v1`,
`wlr_export_dmabuf_manager_v1` (`zwlr_export_dmabuf_manager_v1` v1) and
`wlr_xdg_output_manager_v1` (`zxdg_output_manager_v1`) so `grim`/`slurp` and
`xdg-desktop-portal-wlr` can enumerate and capture outputs over Wayland. The IPC `snapshot`/`screenshot`
commands stay as the compositor-native path and refuse while locked; protocol
capture follows the composited scene, so while locked it captures the lock
surface and the hidden content tree stays out of it.

`desktop/wayland/jawnos-portals.conf` (also shipped by
`desktop/mkosi/mkosi.extra/usr/share/xdg-desktop-portal/`) routes
`org.freedesktop.impl.portal.ScreenCast` and `.Screenshot` to `wlr`,
`default=gtk`, and leaves `Inhibit=none` (Wayland idle-inhibit handles that
case). On a box install it as
`/usr/share/xdg-desktop-portal/jawnos-portals.conf` (the session sets
`XDG_CURRENT_DESKTOP=jawnos`), e.g. `sudo install -Dm644
desktop/wayland/jawnos-portals.conf
/usr/share/xdg-desktop-portal/jawnos-portals.conf`. Then `grim` captures
directly and portal clients get ScreenCast/Screenshot through the wlr backend.

### Output mode and layout configuration

Per-machine config lives at:

- `$JAWNOS_COMPOSITOR_CONFIG_DIR` if set, else
- `$XDG_CONFIG_HOME/jawnos-compositor`, else
- `$HOME/.config/jawnos-compositor`

The compositor reads `<dir>/config` then every `.conf` file in
`<dir>/config.d/` in sorted name order (later lines win; same syntax as the
Sway output rule):

```conf
output DP-3 mode 1366x768
output DP-3 position 0 0
output HDMI-1 position 1366 0
output HDMI-1 scale 2
output HDMI-1 transform 90
```

The matching fixed mode is selected when the output offers it; otherwise a
custom mode of that size is set, and the log names the choice. `position X Y`
places the output in the wlroots layout at that coordinate (outputs without a
position keep auto placement); `scale S` (0.5..4) and `transform` are applied
when the output is enabled. `enable`/`disable` (and the `*` wildcard selector) decide whether a
hotplugged output is enabled at all; later lines win, so `output * enable` then
`output DP-2 disable` works. An output state request (hotplug/mode change) is
re-committed and re-arranges layers, usable area and background. The table's TV
needs `1366x768` (create
`~/.config/jawnos-compositor/config.d/10-output.conf`); the old Sway rule in
`~/.config/sway/config.d/10-output.conf` remains for the Sway fallback.

On the compositor session `jawnos-display` reads the outputs over IPC
(`jawnos-compositor-ctl outputs --json`), enables a disabled output and sets
safe modes with `output <name> enable` / `output <name> mode <WxH>` for
`--once`, `--list`, `--cycle` and `--watch`, and sets the scale or
rotation/flip with `--scale S` / `--transform T` (one output with
`--output NAME`);
the session services run `jawnos-display --once` at startup. Sway keeps
`swaymsg` and X11 keeps `xrandr`.

### Per-window content views

On the compositor session the Qt shell keeps the main Manager page as the
**coordinator** (sockets, taskbar, app key) and opens one top-level Manager
view per reported page-window row. Each view loads `/manager?solo=1&app=<app>
&timestamp=<stamp>` (plus `terminal_id`/`window_id` when the row carries them).
The stamp comes from a `window_<ts>` id or the row's reported `stamp`/`timestamp`
field, so a window with a custom DOM id still gets a solo view (the page
snapshot reports the element's `timestamp` attribute):
the solo layout hides the desk chrome, opens that one window through the
normal `appWindowOpener` path, skips window restore/roster/heartbeat layout
writes, and does not advertise `hostWindows`. `desktop/jawnos_desktop/
content_views.py` plans open/update/close from each `page_windows` snapshot and
builds the solo URL and title; `qt_shell.py` opens the view on the shared
profile, installs the bridge, sets its title to `jawnos-window:<id>` and hides
the coordinator's `.wind` (`host_surface_window`) while the surface is bound.
View visibility follows the compositor's `list` rows: hidden or `occluded`
rows hide the top-level view (unmapping its surface, so it produces no frames)
and show it again when visible. A removed row closes its view. The coordinator
page itself remains the desktop WebEngine page until the engine spine replaces
it; closing every app window closes every content view.

### Session lifecycle

`jawnos-compositor-session` -> `jawnos-compositor --startup <services>`. The
compositor puts its startup child in its own process group (`setpgid`), records
the pid, and on normal exit (`SIGTERM`/`SIGINT` via `wl_event_loop_add_signal`)
sends TERM to the child and its process group, escalating to KILL. The services
script waits on the desktop session pid (`SESSION_PID`) and its TERM/INT/HUP
trap kills the rest and exits, so no orphaned wallpaper/shell/idle helpers are
left behind when the compositor ends. `wl_display_run` returning sets
`shutting_down` so `output_destroy` skips the layout/backdrop refresh after the
scene is freed, and the seat is attached with `wlr_xwayland_set_seat` (not a
direct `xwayland->seat` write) so `wlr_xwayland_destroy` unlinks its listener
cleanly; both keep a `SIGTERM` exit at code 0 with the IPC socket path
unlinked. Do not remove the process-group/signal
handling without re-testing teardown.

### Guide read / capture

`scripts/desktop_x11.pl` detects the compositor socket (`JAWNOS_COMPOSITOR_SOCKET`
or `$XDG_RUNTIME_DIR/jawnos-compositor.sock`) and selects the `jawnos` backend
unless `JAWNOS_DESKTOP_BACKEND` forces another. `--windows` maps IPC rows to
the same window row shape, including page-window content surfaces (`kind =>
'page'`, string id); `--act` maps `minimize` -> `minimize id`,
`restore` -> `minimize id 0` when minimized else `focus id`, `activate` ->
`focus id` for native rows or `page-focus id` for a page surface,
`close_window` -> `close id`, `maximize`/`unmaximize` -> `fullscreen id`
only when the window's reported state needs to change (an already maximized or
unmaximized window is a no-op). On a page row, `close_window` and `minimize` send `page-action id close` or
`minimize` so the page's DOM window closes or toggles minimize; `maximize` and
`unmaximize` send `page-action id fullscreen` only when the row's reported
`fullscreen` state needs to change (an already full-screen or un-full-screen
row is a no-op); `restore` sends `page-action id minimize` when the row is
minimized. `--read` snapshots the focused window over IPC to a temporary
PPM (or `page-snapshot id` for a page surface) and runs
`tesseract ... --psm 11 tsv`, returning nodes with screen offsets
(the same shape as the Sway backend). PPM/PNM is accepted by the table's
tesseract/Leptonica; if a distribution's tesseract rejects it, convert to PNG
there and document the ImageMagick dependency.

### App time

`usage.py --source compositor` (auto-selected when the socket exists) polls
`list` every `COMPOSITOR_POLL_SECONDS` and records the focused active-desk
window as before (lock apps/private titles remain excluded); a hidden,
minimized, unmapped, occluded or unbound-surface focused page row is ignored.
The watcher does
not need Sway. In the compositor session `jawnos-usage` is started by the
services script, which retries on `LOCKED_EXIT` (exit 3) for up to ~15 s while
a previous session releases the single-instance lock.

### Background and host backdrop

On the JawnOS compositor `jawnos-wallpaper` detects the compositor socket and
feeds `background_colour`/`background_image` instead of spawning `swaybg`; a
picture is converted with ImageMagick to an 8-bit PPM P6 (`-depth 8`) and a
missing converter falls back to the colour (Sway is unchanged). The main view
in `qt_shell.py` marks the page with `window.JawnDesktop.hostBackdrop` and uses
a transparent Qt WebEngine surface (`transparent_page`), while
`backgroundprinter.js` leaves `#background` empty, keeps `backgroundToneApply`
/ the tone probe for readable panel ink, and the CSS `host_backdrop` class
removes the opaque body fill. The page's own canvas remains for Sway, XFCE and
plain browsers.

### Session lock and the padlock screen

The compositor exposes `ext-session-lock-v1` through wlroots. On a lock request
it disables the content scene tree, raises the lock tree (a solid black
backdrop plus the lock surfaces) above it, routes keyboard/pointer input to
the lock surface, refuses IPC window actions and capture, and sends `locked`
after every output has a mapped lock surface and a frame has been committed.
`unlock_and_destroy` restores the content tree. A lock destroyed before
`locked` is sent is released; a lock client dying while locked leaves the
black frame and keeps the session locked (a new lock client may take over).

`desktop/jawnos-lock` runs `jawnos-lock-ui` (Cairo padlock frame over
stdin/stdout: `locked`/`ask`/`finished` out, `unlock`/`status TEXT` in). The
driver locks **this screen** by default (`--scope all` locks the whole house),
sending this machine's paired device id from the desktop's localstorage store
(`core.local_device_uuid`) and `/manager/lock_session`, sends the fingerprint
prompt with `/manager/security/padlock_phone_show`, polls
`/manager/security/padlock_state`, and sends `unlock` once the state is open.
The manager still decides the unlock; the lock screen is only the surface.
The whole-house (`--scope all`) peer relay runs in a background subprocessor,
so an unreachable peer's timeout never holds up the lock reply or the driver's
prompt. `ManagerClient` drops a stale session that answers with HTML or an
unauthorized status (401/403/423) and retries once,
so a manager restart during a lock does not stall the unlock poll. JSON
replies are read up to 2 MB (`JSON_REPLY_LIMIT`), because the lock reply
carries the rendered locked screen (~350 KB with the padlock art). A local
`swaylock` also works with the protocol but has no house handshake.

`jawnos-idle --source auto` picks the compositor when its socket exists and
runs swayidle with `jawnos-lock` and `jawnos-compositor-ctl dpms off/on`;
`Power.pm`/`jawnos_power.pl` report the `compositor` screen and lock method.

## Testing on the table

Prerequisites: `ssh table`, passwordless sudo, checkout at
`/home/jawn/jawnos`, `wlroots-0.20` installed. Current default is Sway
(`jawnos`). The compositor entry is `/usr/share/wayland-sessions/jawnos-compositor.desktop`.

LightDM selects the session in three places (table notes in
`docs/desktop-wayland.md`):

1. `/etc/lightdm/lightdm.conf` and `/etc/lightdm/lightdm.conf.d/60-jawnos-test.conf` (`user-session=`)
2. `/var/lib/AccountsService/users/jawn` (`XSession=`)
3. `~/.dmrc` (`Session=`)

To test the compositor session:

```sh
# 1. Back up the three selection files (use a timestamped dir).
# 2. Set all three to jawnos-compositor.
# 3. Restart LightDM (--no-block), wait ~20 s, reconnect.
ssh table 'sudo systemctl restart --no-block lightdm'
# Verify: processes, /run/user/1000/jawnos-compositor.sock,
#   cd ~/jawnos && JAWNOS_DESKTOP_BACKEND=jawnos perl scripts/desktop_x11.pl --status
#   perl scripts/desktop_x11.pl --windows
#   launch foot with XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-0
#   perl scripts/desktop_x11.pl --read
# 4. Restore the three files from the backup, restart LightDM, verify Sway,
#    jawnos-wallpaper, jawnos-shell, jawnos-usage, jawnos-idle and
#    jawnos-desktop are back and no compositor socket/process remains.
```

Do **not** use `swaymsg`/`sway` in the compositor session; use the IPC socket
or `desktop_x11.pl`. If the session fails, capture process list and
`journalctl` output before restoring. When restoring the AccountsService
file, refresh its cached value (restart `accounts-daemon` or set `XSession`
over D-Bus) before restarting LightDM; copying the file alone can leave
LightDM relaunching the compositor.

Test run 2026-12-22: the compositor session started under LightDM with
compositor, services, polkit, wallpaper, shell, idle, desktop; layer-shell bar
claimed a 30px zone; IPC/Guide `--windows` and `--read` worked; a live `foot`
and page snapshot both produced valid PPMs. Found and fixed here: output mode
(now config-driven), orphaned services on exit (process-group teardown), and
`jawnos-usage` (compositor focus source). Table was restored to Sway; backups
from that run remain under `/tmp/jawnos-compositor-test-*`.

Headless verification of this slice (on the table): `snapshot` with scale and
`screenshot` return PPMs; `dpms off`/`on` commit; `jawnos-lock-ui` takes the
lock (`locked` event), capture is refused while locked, `status` redraws, and
`unlock` restores capture.

Headless verification 2026-12-23 (table, v0.1.6941 + the clean-exit fix):
`sh desktop/compositor/build.sh` compiles with `-Werror`. A config
`output HEADLESS-1 mode 800x600` + `position 100 50` produced `outputs`
`{"name":"HEADLESS-1","x":100,"y":50,"w":800,"h":600,"mode":"800x600"}`
and `usable [100,50,800,600]`; `scale 2` with mode `1024x768` gave the box
`0,0 512x384` and the same `usable`. `output HEADLESS-1 mode 1024x768` moved
the box and `usable` to 1024x768; a bad mode and an unknown output returned
rc 2 and rc 1. `jawnos-compositor-ctl outputs --json` and `status` printed the
rows; `jawnos-display --list`/`--once`/`--cycle` used the IPC pair (cycle
1024x768 -> 1360x768). `SIGTERM` exited 0 and removed /tmp/jw-verify2.sock.
Found and fixed here: clean exit segfaulted in `wlr_xwayland_destroy` (from a
direct `xwayland->seat` write) and in `output_destroy` after the scene was
freed; `jawnos-compositor-ctl status` printed nothing.

Headless verification 2026-12-23 (table, touch title-bar drag):
`sh desktop/compositor/build.sh` compiles with `-Werror`; the headless
compositor starts, `status` answers, and `SIGTERM` exits 0 removing its
socket. Touch drag is tracked by touch id and moves the window in layout
coordinates (`t/jawnos-compositor.t` source assertions); a real touch-device
drag on the table is still to be exercised.

Headless verification 2026-12-23 (table, tablet-v2 and pads):
`sh desktop/compositor/build.sh` compiles with `-Werror`; the headless
compositor starts and a `wl_registry` client sees `zwp_tablet_manager_v2 v1`;
`SIGTERM` exits 0 removing its socket. The source assertions in
`t/jawnos-compositor.t` cover tool proximity/motion/pressure/distance/tilt/
rotation/slider/wheel, down/up with the implicit grab, tool buttons,
`set_cursor` and pad enter/leave/button/ring/strip/mode; a real tablet device
check on the table is still to be exercised.

Headless verification 2026-12-23 (table, screencopy and portal globals):
`sh desktop/compositor/build.sh` compiles with `-Werror`; the headless
compositor's registry advertises `zwlr_export_dmabuf_manager_v1 v1`,
`zwlr_screencopy_manager_v1 v3`, `zxdg_output_manager_v1` and
`zwp_tablet_manager_v2 v1`; `grim` captured an 800x600 PNG whose pixel was the
configured `#102030` background; `SIGTERM` exits 0 removing its socket. With
`XDG_CURRENT_DESKTOP=jawnos` and a temporary `XDG_DATA_HOME` carrying
`jawnos-portals.conf`, `xdg-desktop-portal -v` logged `Preferred portals`
`ScreenCast: wlr` and `Screenshot: wlr` and `Using portal configuration file
... for desktop 'jawnos'`. The portal DBus ScreenCast/Screenshot flight on a
live session (with PipeWire) is still to be exercised.

Live compositor session 2026-12-23 (table, v0.1.6947, LightDM): the compositor,
services, polkit, wallpaper, shell, idle, usage and desktop started;
`/run/user/1000/jawnos-compositor.sock` appeared; output DP-3 ran at 1366x768
(configured) with `usable [0,30,1366,738]`; `jawnos-compositor-ctl status` /
`outputs` and `desktop_x11.pl --status`/`--windows` (`backend: jawnos`)
worked; a live `foot` mapped as focused native id 2. XWayland was lazy on
`:0`; a ctypes Xlib probe window (`xprobe`) mapped as focused native id 3.
Closing that X11 window segfaulted the compositor at `x11_surface_dissociate`
-> `apply_wm` -> `restack_windows` (NULL `scene_tree` after `x11_clear_scene`)
and orphaned the session's helpers; fixed here and verified headless (the X11
probe maps and closes, the compositor stays alive, `SIGTERM` exits 0 and
removes the socket). The selection files were then restored and LightDM
started Sway again, but restore needs the AccountsService value refreshed: a
bare file copy left `accounts-daemon` serving the old `XSession` and LightDM
relaunched the compositor. The first session's orphaned wallpaper/idle helpers
were killed by hand after the crash.

Test run 2026-12-22 (live compositor session under LightDM): after rebuilding
the stale compositor binary (`jawnos-compositor-session` builds only when the
binary is missing, not when its source is newer), the session started with
compositor, services, polkit, wallpaper, shell, usage, idle and desktop; the
page reported at `0,30 1366x738`; a live `foot` mapped floating 70% centred
with its frame; `desktop_x11.pl --status`/`--windows`/`--read` worked;
`snapshot`/`screenshot` wrote valid PPMs and the page-window rows reached the
registry. `jawnos-lock` locked the session, capture was refused with `session
is locked`, and the phone's fingerprint unlocked the house (`padlock: peer
unlock from Phone mode=locker house`); capture and `--read` worked again after
`unlock`. Then the three LightDM selection files were restored, LightDM
restarted, and Sway/wallpaper/shell/usage/idle/desktop verified with no
compositor process or socket (`wayland-0` was reused by Sway). Found and fixed
from this run: the websocket-injected lock overlay's inline script carried the
locking session's CSP nonce and was blocked on every other device, so the
phone had to close and reopen the app before its fingerprint prompt appeared;
`jawnPadlockKeyCheck` now serves only a page with a taskbar (so a manager page
wearing the injected overlay reloads to the standalone locked page, whose own
nonce runs its script) and the websocket HTML omits inline scripts. Also fixed:
`jawnos-lock` ignored a stale HTTP session after a manager restart (the driver
never sent `unlock` to the lock surface); `ManagerClient` now resets a session
that answers with HTML and retries once. `jawnos-lock` now locks this screen by
default (the table, not the whole house) using the local device id. Backups
from the run remain under `/tmp/jawnos-compositor-test-*`.

Follow-up live check 2026-12-22 (v0.1.6885): the whole-house `jawnos-lock
--scope all` path was re-tested with those fixes. The lock reply returned in
~1.5 s instead of waiting on the peer relay (~30 s before the relay moved to a
background subprocessor), the driver log stayed empty (no warning), the
phone's fingerprint unlocked the house and the lock surface exited cleanly,
capture came back, and the table was restored to Sway. The lock reply carries
the rendered locked screen (~350 KB with the padlock art), so `ManagerClient`
reads JSON replies up to 2 MB (`JSON_REPLY_LIMIT`), and a stale session
answering HTML or 401/403/423 resets and retries once.

Test commands:

```sh
cd ~/jawnos && sh desktop/compositor/build-lock.sh
perl scripts/run_tests.pl --jobs 2 t/jawnos-compositor.t t/jawnos-compositor-session.t t/jawnos-compositor-ipc.t t/jawnos-lock.t t/2095-sway-idle.t
# wlroots box only (these skip on a host without wlroots-0.20):
perl scripts/run_tests.pl --jobs 2 t/2118-compositor-headless.t t/2170-compositor-lock-headless.t
```

Headless verification 2026-12-24 (table, native coordinator bar): the staged `perl/ui/jawn-ui-coordinator` ran against an isolated headless compositor (`XDG_RUNTIME_DIR=/tmp/jw-coord-smoke`, `JAWNOS_COMPOSITOR_SOCKET`, no live session): `list` reported `page_surfaces:true` and the mapped, focused native `jawnos-coordinator` toplevel, `engine_coordinator_bridge.pl` streamed the compositor state, `screenshot` wrote a 1280x720 PPM, and the bar stderr was empty; the live Sway session stayed untouched.

Headless verification 2026-12-24 (table, `wlroots-0.20`, v0.1.7182 and the `outputs` text line): the compositor built with `-Werror` and an isolated headless 800x600 session (fresh `XDG_RUNTIME_DIR`, temp `JAWNOS_COMPOSITOR_SOCKET`) passed `output HEADLESS-1 transform 90` (`outputs` box 600x800, with `scale 2` 300x400 and a 300x400 screenshot), refused `transform sideways`, bound two `foot --app-id=jawnos-window:...` surfaces, kept `page-focus` and the surface flag across `page-windows clear` + re-report, lost focus when the row was reported hidden, followed `page-focus` to desk 2, and exited 0 on `SIGTERM` removing the socket. `jawnos-compositor-ctl outputs` text printed `HEADLESS-1 800x600 300x400 scale 2 transform 90`; `--json` carried `scale`/`transform`.

Headless verification 2026-12-25 (wlroots target box, isolated headless session): `t/2170-compositor-lock-headless.t` and `t/2118-compositor-headless.t` both pass on real wlroots-0.20/cairo after fixing a target-only `-Werror` build break in `lock_ui.c`: the output-list cleanup redeclared `struct lock_output *out` in the same function scope as the earlier output cursor, so the cleanup now declares only the `otmp` safe-list cursor and reuses the outer `out`. With the lock surface building, `t/2170` reports `T2170_RC=0`: the first `jawnos-lock-ui` reports `locked`, capture is refused while locked, the session stays locked and capture remains refused after the lock client is killed, a second lock client takes over and unlocks, and the compositor exits cleanly on SIGTERM; `t/2118` reports `T2118_RC=0` (29/29: outputs/scale/transform, page-window rows, background PPM pixel, socket removal). The run used a private `XDG_RUNTIME_DIR`/socket and a detached `/tmp` worktree; the live Sway session and LightDM were not touched. The physical two-monitor layout, the live xdg-desktop-portal ScreenCast/PipeWire flight and the LightDM/app-id session check remain manual (gaps below).

Headless verification 2026-12-25 (wlroots target box, grim screencopy): `t/2118-compositor-headless.t` passes 35/35 on the box (private runtime dir/socket, detached `/tmp` worktree, live Sway untouched): `grim -t ppm -o HEADLESS-1` captures over wlr-screencopy and writes a binary P6 whose pixel matches the configured `#102030` background and the IPC screenshot pixel; the grim check skips without `grim` or `wlroots-0.20`.

Live verification 2026-12-26 (the table compositor session, v0.1.7443, job 00000251): with the desktop shell on `--engine qt --webview`, `JAWNOS_NATIVE_COORDINATOR=1`, `JAWNOS_CONTENT_VIEW_ENGINE=jawn-web` and the staged `perl/web/jawn-web` host: two app windows (`clock`, `folders`) opened on the real Manager coordinator opened two jawn-web content views (`--content-view --app-id window_...`, 16 scripts each, 0 failures) that bound as `surface:true` page rows while a native `xfce4-terminal` window interleaved in `list` (stacks 47..104). `focus 3` (native) and `page-focus window_...` crossed kinds; `cycle 1` moved focus between page rows; `page-snapshot` wrote valid PPMs (480x640, 1366x571); `page-action ... fullscreen` queued and `page-actions` drained; Guide `--act activate --target window_...` ran `page-focus`, and `--read` returned the page capture (`kind:page`, `surface:1`, `capture:window`; the clock capture OCR'd 0 text nodes). Closing both app windows removed both content-view hosts and their rows (no jawn-web host remains); the coordinator Qt WebEngine renderer (`QtWebEngineProcess`) stayed because the coordinator page does not retire while the hidden `assistant_view` row has no solo view (`rows_covered` false; `window.jawnosCoordinatorRetired` undefined) - follow-up job 00000387. Hidden row reporting (`assistant_view` visible/mapped false) and occluded-row marking were checked headless: `t/2118-compositor-headless.t` now also covers overlapping page rows (lower occluded), `page-actions` queue/drain, and a bound foot `jawnos-window:` surface with `page-focus`/`page-snapshot` (57/57 on the box). The live session was restored to its single native terminal afterwards.

**Coordinator retirement fixed 2026-12-26 (job 00000387):** jawn-web solo
content views now inject `content_views.self_report_js()` and route
`page_windows` through a `BridgeActions` native adapter in `qt_shell`, so
`content_view_state["reports"]` covers each row; `rows_covered` ignores
hidden rows with no solo query (the coordinator's own hidden `assistant_view`)
while a visible uncoverable row still keeps the coordinator alive. Retirement
destroys the coordinator page/view and (when no other Qt WebEngine view or
legacy content view exists) its profile on the GUI thread, stopping
`QtWebEngineProcess` while the desktop process, native coordinator bar and
jawn-web content views stay up; the retired state guards navigation, tray,
reload and surface calls, `content_views_refresh` closes exited/closed jawn-web
views and republishes the merged rows, and `page-actions <id>` now drains only
that page row's queued action so concurrent content views cannot steal each
other's close/minimize/fullscreen actions (the jawn-web host sends the
filtered command). Verified on the box live (coordinator page gone,
`QtWebEngineProcess` 0, desktop app and both content views alive with 17
scripts/0 failures each) and headless: `t/2118-compositor-headless.t` 60/60
covers filtered actions, overlapping-row occlusion and foot surface binding;
`desktop/tests/test_content_views.py` covers hidden/uncoverable row handling;
the jawn-web binary tests cover filtering by page id.

## Known gaps / next slices

1. **Per-window surfaces and remaining chrome:** the frame/open/move chrome,
   compositor-drawn title bars, title-bar controls (minimize/fullscreen/close
   on native windows, drag-move on the bar), close/pile animations, the
   page-window registry/stack rows, the page content-surface binding and the
   legacy solo content views are in (app_id/title prefix,
   placement/sizing/stacking, focus, `page-snapshot`, occluded-view unmapping).
   Page-surface title-bar controls are now in through the `page-actions`
   channel (`page-action` queues one; page-window reporting returns actions).
   Coordinator WebEngine page retirement is wired (job 00000124) and destroys
   the coordinator page/view/profile on the GUI thread (job 00000387) so
   closing all apps leaves no `QtWebEngineProcess`: solo views self-report
   their rows (`content_views.self_report_js`, `JawnDesktop.hostSoloView`),
   `rows_covered` ignores hidden rows with no solo query, `qt_shell.py` merges
   the reports and `native_coordinator.page_retirable` gates retirement on the
   native bar, content views and full row coverage; the legacy coordinator page
   stays the default. `jawn-web` content surfaces bind
   with `--content-view --app-id` (job 00000247) and the content-view engine can
   select `jawn-web` (job 00000250). xdg-decoration is exposed and forced server-side.
   Design and slices: `docs/compositor-backed-engine.md`.
2. **Input/desktop conventions:** screen capture protocols (`wlr-screencopy`,
   `ext-image-copy-capture`, `export-dmabuf`, `xdg-output`) are exposed for
   portal backends, with `jawnos-portals.conf` routing ScreenCast/Screenshot to
   `xdg-desktop-portal-wlr`, so screenshot/screencast works through the system
   portal without compositor D-Bus code (keyboard layout and pointer/touchpad
   settings come from the Sway config; touch, touch title-bar drag,
   tablet-as-pointer, tablet-v2 pen and pads, XWayland, xdg-decoration
   server-side decoration and per-output enable/hotplug rules are in;
   `jawnos-display` configures the compositor too). The headless `grim`
   wlr-screencopy capture is automated in `t/2118-compositor-headless.t`: a PPM
   captured against a known background colour matches the IPC screenshot pixel,
   and the capture skips without `grim` or `wlroots-0.20`. Remaining: exercise
   a real `xdg-desktop-portal` ScreenCast/Screenshot request on the table
   (the portal config selection is verified; the D-Bus/PipeWire flight stays a
   documented manual live-session check).
   (`ext-session-lock-v1`, idle/inhibit, the padlock lock
   client and DPMS are in now; the live LightDM lock/unlock by another device's
   fingerprint is verified on the table.)
3. **Session hardening:** verify portal/Qt app id (`jawnos-session` app info
   warning); test the compositor session on the laptop and a real two-monitor
   layout (the config position/scale path is unit-tested and headless-ready
   but not yet exercised on two physical outputs); the lock-client
   crash/takeover is now covered headless by `t/2170-compositor-lock-headless.t`
   (kill the lock-ui client after locked: capture stays refused and a second
   client takes over and unlocks). The portal/Qt app-id warning, the live
   portal D-Bus/ScreenCast flight and two physical outputs remain manual
   live-session checks.
4. **Tests:** `t/2118-compositor-headless.t` builds and starts the headless
compositor against a real wlroots buffer (outputs/config transform, runtime
scale, page-window rows, background + IPC screenshot PPM, grim wlr-screencopy
capture agreeing on the background pixel, and a clean SIGTERM exit) when
`wlroots-0.20` is installed (the grim capture also needs `grim`); the lock/capture integration is now `t/2170-compositor-lock-headless.t` (builds compositor + lock-ui in a private runtime dir, locks over the lock-ui stdin/stdout protocol, asserts capture is refused while locked, kills the lock client and checks the session stays locked with a fresh client taking over and unlocking, then a clean SIGTERM; skips without wlroots-0.20/wayland-client/cairo and runs on the wlroots box).
Keep `t/99-untested.t` happy when adding
files (claim them in the `# tests-for:` header of the relevant `t/` file).

## Handoff checklist

- [x] `sh desktop/compositor/build.sh` and `sh desktop/compositor/build-lock.sh` build on the table.
- [ ] `perl scripts/run_tests.pl --jobs 2 t/jawnos-compositor.t t/jawnos-compositor-session.t t/jawnos-compositor-ipc.t t/jawnos-lock.t t/2095-sway-idle.t t/2009-desktop-sites.t` passes.
- [ ] Headless: `--headless 1280x720 --startup 'foot -T probe -e sleep 2'` maps a 70% floating foot with a JawnOS frame and open slide; `page-window`/`page-windows clear` rows appear in `list` interleaved by stack and `JAWNOS_COMPOSITOR_ANIMATIONS=0` disables motion; `snapshot` (with scale) and `screenshot` write PPMs; title-bar controls close/minimize/fullscreen a native window and the bar drags it; config `output HEADLESS-1 mode 800x600` (and `position X Y` / `scale S`) changes `usable` and the `outputs` row; `output HEADLESS-1 mode 1280x720` switches it back at runtime; `jawnos-display --list`/`--once` drive the headless output; `jawnos-lock-ui` locks, refuses capture while locked, and unlocks on `unlock`; `background plain`/`background image` render in the headless screenshot.
- [x] Table LightDM compositor session: processes, socket, `--status`, `--windows`, live `--read`, `jawnos-lock` locked and opened by another device's fingerprint, clean teardown; then restore Sway and verify. (Run 2026-12-22; see the test run above, including the two fixes made from it.)
- [ ] Do not make the compositor session the default until the gaps above are
  addressed; keep `jawnos` (Sway) and XFCE as rollback.
