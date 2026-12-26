# jawnos-compositor

The JawnOS Wayland compositor: JawnOS owns the session, the window manager and
the scene, instead of running as a client under Sway.

This slice covers:

- `wm.c` / `wm.h` — the pure window-manager model: the JawnOS page fills the
  usable area, native windows float by default, desks, focus/stack order,
  hit testing, fullscreen/floating restore, the usable area left by the
  session bar (floating windows clamp inside it when it changes) and the
  floating resize-edge hit test (`jw_wm_resize_at`); the edge belongs to the
  topmost window under the pointer, so a higher floating window's interior
  occludes a lower edge and never starts a hidden resize. The native
  jawn-ui coordinator bar (`jawnos-coordinator`) is a full-width 32px strip at
  the bottom of the usable area (`jw_wm_coordinator_bar_rect`): never floated,
  dragged, resized, fullscreen or minimized, kept on the active desk, sorted
  top-most for restack and hit-testing, and omitted from the IPC list and
  focus cycle.
- `config.c` / `config.h` — the pure per-machine output config parser:
  `output NAME mode WxH`, `output NAME position X Y` and `output NAME scale S`
  from `$JAWNOS_COMPOSITOR_CONFIG_DIR` else `~/.config/jawnos-compositor`
  (`config` then sorted `config.d/*.conf`, later lines win). The output
  containing origin 0,0 is primary and supplies the WM usable area; output
  removal destroys its scene output and layout entry and re-arranges.
- `background.c` / `background.h` — the pure background helpers: `#RRGGBB`
  parsing, the PPM P6 or ASCII P3 loader into BGRA pixels (samples scale from
  any maxval 1..65535 to 8 bits), and the cover-fit source crop shared with
  `main.c`'s background layout.
- `input_config.c` / `input_config.h` — the pure parser and matcher for the
  Sway `input "<selector>" { ... }` blocks (keyboard `xkb_layout`/
  `xkb_variant`/`xkb_options`, pointer/touchpad `tap`, `natural_scroll`,
  `left_handed`, `dwt`, `middle_emulation`, `accel_profile`, `pointer_accel`,
  `click_method` and `scroll_method`, `tap_button_map`, `drag`, `drag_lock`
  and `scroll_button`), plus the top-level
  `repeat_rate`/`repeat_delay` keyboard commands; read from
  `$JAWNOS_SWAY_CONFIG` or `~/.config/sway/config` and its
  `config.d/` so the Sway fallback and the compositor share one per-machine
  input config.
- `titlebar.c` / `titlebar.h` — pure dependency-free title-bar rendering: a
  5x7 bitmap font, focus-aware palette, label composition/truncation, bar
  geometry and the minimize/fullscreen/close control buttons with their
  hit-test. Titles are decoded as UTF-8 code points, with one fallback '?'
  glyph for any non-ASCII character. The bar sits above the window content (22px high, outside the
  content rect) and is excluded from per-window capture; the model/list
  geometry still describes the content rect.
- `main.c` — wlroots 0.20 glue: one seat, outputs, named scene trees
  (`background_tree` < `windows_tree` < `chrome_tree` < `overlay_tree`),
  xdg-shell toplevels, layer-shell (the `jawnos-shell` bar), clipboard/data-
  device, cursor, keyboard bindings, ext-session-lock-v1, DPMS and scene graph
  rendering, plus a JawnOS frame around native toplevels and open/move
  animations on the compositor event loop (`JAWNOS_COMPOSITOR_ANIMATIONS=0`
  disables motion). Native and page surfaces wear the compositor-drawn title
  bar; native bars draw minimize/fullscreen/close buttons and page bars queue
  the same controls to the page over the `page-actions` IPC channel, and a
  title-bar press focuses the window, hits the button or starts a drag-move. Closing a
  window leaves a short fading ghost so the close is animated
  even though the client unmapped immediately, and page surfaces animate
  geometry/pile moves like native windows.
  The native coordinator bar (`jawnos-coordinator`) draws no frame/title bar or
  open animation.
- screen capture protocols: `main.c` exposes `wlr-screencopy-unstable-v1`
  (for grim and older portals), `ext-image-copy-capture-v1` with
  `ext-output-image-capture-source-v1` (modern portal capture), `export-dmabuf`
  and `zxdg_output_v1` (output names/geometry), so a portal backend can serve
  screenshot and screencast requests; `desktop/wayland/jawnos-portals.conf` routes
  ScreenCast and Screenshot to `xdg-desktop-portal-wlr`. The compositor's own
  IPC `snapshot`, `page-snapshot` and `screenshot` paths stay.
- xdg-decoration: `main.c` (`server_new_xdg_decoration`) advertises
  `zxdg_decoration_manager_v1` and forces `SERVER_SIDE` decoration (re-applied
  on `request_mode` and after the initial commit), so Wayland clients leave
  decoration to the compositor frame/title bar.
  `jawnos-compositor`, and at startup `main.c` loads the Sway input settings:
  keyboards take the configured xkb layout/options and pointer/touchpad
  devices apply the libinput settings (tap, natural scroll, left-handed, DWT,
  middle emulation, accel profile and speed).
- touch and tablet: `main.c` attaches touch devices to the cursor and forwards
  them to `wl_touch` through the seat (touch capability advertised while one
  is attached, title-bar buttons tap like a click, touch title-bar drag moves
  the window by the tracked touch id, lock surface target while locked); tablet
  tools attach to the cursor and are emulated as a left pointer
  (proximity/axis warp, tip = `BTN_LEFT`, side buttons forward) and also speak
  `tablet-v2`: surface-local proximity/motion, down/up with an implicit grab,
  pressure, distance, tilt, rotation, slider, wheel, tool buttons and the tool
  cursor surface, with pads paired by libinput device group for enter/leave,
  buttons, rings, strips and modes.
- XWayland: the compositor creates a lazy `wlr_xwayland`, exports `DISPLAY`
  and manages X11 windows beside Wayland toplevels in the same `wm.c` model
  (frame/title bar, focus, IPC actions, Guide capture); override-redirect
  windows are placed without a frame. Tested headless with an xcb client.
- page-window registry: the Manager page reports its `.wind` windows over the
  `page_windows` bridge action; `ipc.c` stores them in `wm.c` beside native
  windows and `list` returns `kind:page`/`kind:native` rows ordered by stack.
- page content surfaces: a toplevel whose xdg app_id or title starts with
  `jawnos-window:<page window id>` binds to that page-window row instead of
  entering the native window table; the compositor places and sizes it at the
  row rect, follows the row's desk/visibility, interleaves it with native
  windows by the merged stack (focus restacks by row order), focuses it
  (`page-focus`), captures it (`page-snapshot`), marks `occluded` rows,
  cycles focus across bound page surfaces and native windows by stack
  (Super+Tab) and refocuses the top merged row on close, minimize or desk
  switch. A focused page row survives the page's `page-windows clear` plus
  re-report, `page-focus` follows a row to its desk, and a focused row that
  is reported hidden or missing gives focus back to the top visible row.
  `list`/`status` carry `page_surfaces:true`; rows carry `surface`, `focused`,
  effective `visible` and `occluded`. A page-surface title bar's window controls
  queue `close`/`minimize`/`fullscreen` for that row; the page drains them
  through `page-actions` and applies them to its DOM windows (page-window
  reporting returns the queued actions to the page).
  `compositor_ipc.supports_page_surfaces` gates the Qt shell's solo content views.
- `wm_test.c` — unit tests for the policy and background helpers, compiled
  without wlroots.
- `build.sh` — compiles `main.c` + `wm.c` + `background.c` into
  `build/jawnos-compositor`.

## Build

```sh
./desktop/compositor/build.sh
```

Needs wlroots 0.20 dev headers (`wlroots0.20` on Arch; the target table has
them), `wayland-server`, `wayland-protocols` and `xkbcommon` development
packages.

## Run

```sh
# Headless smoke test (no DRM device; creates a 1280x720 headless output):
./desktop/compositor/build/jawnos-compositor --headless 1280x720 \
  --startup 'foot -T probe -e sleep 2'

# Real session (takes DRM/input through wlroots; run from a TTY or session):
./desktop/compositor/build/jawnos-compositor
```

Keyboard (Super = Logo): Super+Q closes the focused native window,
Super+Tab cycles, Super+F toggles fullscreen, Super+Space toggles floating,
Super+1..9 switches desk, Super+Shift+E exits. Layer-shell surfaces with
keyboard_interactivity exclusive/on_demand (fuzzel, the launcher) take and
restore keyboard focus. ext-idle-notify-v1 and idle-inhibit-v1 are exposed
and input resets idle.

## Popups

An `xdg_popup` with no parent (a GTK `Gtk.Menu` opened from a layer-shell
window sends one) is placed in the windows scene tree and still configured,
instead of passing NULL into `wlr_xdg_surface_try_from_wlr_surface()` and
taking the session down.

## Session and IPC

- `../wayland/jawnos-compositor-session` starts this binary with `--startup`
  running `../wayland/jawnos-compositor-session-services` (audio/jawn/desktop,
  wallpaper, shell, usage, idle, polkit).
- The window socket (see `ipc.h`) serves `list`/`status`, `focus`, `close`,
  `fullscreen`, `floating`, `minimize`, `move`, `desk`, `cycle`, `snapshot`,
  `screenshot`, `dpms`, `outputs`, `output <name> mode <WxH>`, `output <name> scale <S>`,
  `output <name> transform <T>`, `background`,
  `page-windows clear`, `page-window`, `page-window-fullscreen`, `page-focus`,
  `page-snapshot`, `page-action` and `page-actions` as one-line JSON.
  `desktop/jawnos_desktop/compositor_ipc.py` is the shared client;
  `native_windows.py` and the Guide's `scripts/desktop_x11.pl` use it when the
  socket is a live Unix socket. `available()` checks for a socket, `cycle`
  validates its direction, `pages` surfaces list errors, and compositor JSON
  `ok:false` replies remain errors in the Guide.
- Outputs: `output NAME mode WxH`, `output NAME position X Y`, `output NAME scale S`,
  `output NAME transform <normal|90|180|270|flipped|flipped-90|flipped-180|flipped-270>`
  and `output NAME enable|disable` (with `output * ...` wildcard rules, later
  lines win) configure each output when it hotplugs (fixed mode when offered,
  else custom; scale 0.5..4; `position` places the output in the layout, else
  auto; a disabled output is neither enabled nor placed and gives its usable
  area back). `outputs` lists the layout box, current mode, scale, transform
  and offered
  modes; `output <name> mode <WxH>` / `output <name> scale <S>` /
  `output <name> transform <normal|90|180|270|flipped|flipped-90|flipped-180|flipped-270>` /
  `output <name> enable|disable` change it at runtime and re-lay out layers,
  the usable area and the background. `jawnos-display` uses the mode/enable
  pair on the compositor session, plus `--scale S` and `--transform T` with
  `--output NAME`
  (`jawnos-compositor-ctl outputs [--json]` / `output <name> mode <WxH>` /
  `output <name> scale <S>` / `output <name> transform <T>` /
  `output <name> enable|disable`); `outputs` text rows print the name, mode,
  layout box, scale and transform, and `--json` prints the full rows.
- `background plain <#RRGGBB>` or `background image <ppm> [<#RRGGBB>]` sets
  the compositor's background layer; `jawnos-wallpaper` feeds it on the
  compositor session (Sway keeps `swaybg`). The main page sees
  `window.JawnDesktop.hostBackdrop`, uses a transparent Qt WebEngine surface
  and leaves its `#background` canvas empty while the tone/ink helpers still
  run.
- The compositor implements `ext-session-lock-v1`. `desktop/compositor/build-lock.sh`
  builds `jawnos-lock-ui`, the padlock lock surface; `desktop/jawnos-lock`
  drives it against the manager's padlock state, locking this screen by default
  (`--scope all` locks the whole house), so a paired phone or laptop's
  fingerprint (or the recovery code) opens a locked session from another
  device. While locked the content tree is hidden, a solid black backdrop and
  the lock surfaces are shown, window actions and capture are refused, and a
  new output gets its own lock surface. `dpms off|on` turns the outputs off and
  back on for the idle policy.

## Capture

- The IPC `snapshot <id> <path> [scale]` command composites the whole toplevel
  scene subtree (subsurfaces and popups included), honours buffer transform,
  source box, destination size and opacity, and writes a binary PPM P6. It
  returns the pixel `width`/`height` and the layout origin `x`/`y`; `scale`
  (1..4) multiplies the pixels. It is independent of stacking and occlusion.
- `screenshot <path> [output]` writes the composited output at its layout box
  (the current scene, including the bar and visible windows).
- `page-snapshot <id> <path> [scale]` composites the content surface bound to
  one page-window row, with the same PPM/scale/origin contract as `snapshot`.
- Both refuse while the session is locked (`{"ok":false,"error":"session is locked"}`).
- `scripts/desktop_x11.pl --read` snapshots the focused window, uses the
  returned origin for its OCR node boxes, and runs tesseract on the PPM.
- Wayland screen capture is exposed through `wlr-screencopy-unstable-v1`,
  `wlr-export-dmabuf-unstable-v1` and `xdg-output`, so `grim`/`slurp` and
  `xdg-desktop-portal-wlr` capture the compositor. `desktop/wayland/jawnos-portals.conf`
  (installed as `/usr/share/xdg-desktop-portal/jawnos-portals.conf`, shipped by
  `desktop/mkosi/mkosi.extra/`) routes the portal ScreenCast and Screenshot to
  the wlr backend. The IPC snapshot/screenshot commands still refuse while
  locked.

## Next slices

- Close/pile animations, JawnOS title bars and their window controls
  (minimize/fullscreen/close on native windows and page-surface rows, drag-move
  on the bar) are in; next is the coordinator retirement and input/desktop
  conventions.
- Input/desktop conventions: screen capture protocols and xdg-output are in
  (a portal backend serves screenshots/screencasts, routed by
  `jawnos-portals.conf`); keyboard layout and pointer/touchpad settings come
  from the Sway config; touch, touch title-bar drag, tablet-as-pointer and
  tablet-v2 pen and pads, XWayland, xdg-decoration and per-output
  enable/hotplug rules are in.
