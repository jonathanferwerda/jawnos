# JawnOS on Sway — the desktop environment

**Status:** under way (decided 2026-12-21). The table migrates first; the laptop
stays on XFCE until the Sway session feels solid. The setup guide for the
existing files is `desktop/wayland/README.md`; this document owns the decisions,
the session shape and the order of work.

## The decision

JawnOS stops being an app that runs inside XFCE. It owns the desktop **session**
on top of **Sway**, the same way the OS image already does (the image's session
was built and booted on VM103, `docs/roadmap.md` step 3).

- The **table** is the test box for everything here.
- The **laptop** stays on Manjaro/XFCE until the table's Sway session is solid,
  then moves the same way. XFCE stays installed as the fallback session on both.
- **Sway is the compositor and window manager.** JawnOS owns the session, the
  bar, the launcher/start menu, the notification surface and the wallpaper —
  not the surface stacking itself.
- **Why Sway, not X11:** under one compositor the JawnOS page, JawnOS's own
  native windows (the floating Jawn/voice widget, future native surfaces) and
  external native apps are all peer top-level surfaces. They tile, tab, float
  and stack interchangeably. On X11 the page had to be one X window either
  above or below every native window as a whole; that is the limitation this
  removes.
- **The page is a window, not the wallpaper.** Sway owns the stack, so
  `swaybg` paints the wallpaper and `jawnos-shell` (layer-shell `top` with an
  exclusive zone) is the persistent bar. JawnOS's page is a normal
  fullscreen/tiled window; the HTML taskbar and start menu travel with it.

## Decisions taken with the owner (2026-12-21)

1. **Tray lives in JawnOS.** The dock/taskbar inside JawnOS already does what
   the XFCE panel's plugins were doing (sound, network, power, notifications,
   clock, desktop, workspaces). No external SNI/XEmbed tray host: do not start
   `nm-applet`, `blueman-applet`, `pamac-tray`, `xfce4-clipman` or
   `xfce4-power-manager` in the Sway session. Use the JawnOS apps (Network,
   Sound, Power, Notifications) and open `blueman-manager`/`pamac-manager` by
   hand when a native tool is needed.
   On Wayland the desktop app's own tray is a self-hosted layer-shell status
   dot (`jawnos-tray` at the top-right) whose right-click menu is its own
   layer surface over a fullscreen backdrop; `Gtk.StatusIcon`/`AppIndicator3`
   and `QSystemTrayIcon` are kept only for X11.
2. **Native JawnOS notifications.** No `mako` and no `xfce4-notifyd`: JawnOS
   shows its own notification cards in the upper-right corner, as a native
   surface so they are visible over native apps. The source of truth is the
   same `notification_sender` → `/manager/notifications/status` data the page's
   `jawnos_notice` stack already reads.
3. **JawnOS manages power.** The Power app, the leave dialog and the house's
   own readings cover suspend, shutdown, restart and battery. No
   `xfce4-power-manager`; logind handles the lid switch. Any compositor-level
   idle/lock hook stays optional and is wired to JawnOS where needed.
4. **The floating Jawn/voice widget migrates cleanly** — no X11-only
   positioning, type hints or global-pointer assumptions left on Sway.
5. **Guide's desktop read/control ports to Sway** — window identity, OCR and
   window actions must work with native Wayland windows, not only XWayland.
6. **Table first.** Laptop unchanged until tested.
7. **Super opens the JawnOS start menu.** A Super tap is bound to the JawnOS
   start menu (the XFCE Whisker menu and `xcape Super_L=Alt_L|F1` are not used
   under Sway). `Super_L` alone toggles; Super+key combos still work.
8. **Wallpaper follows JawnOS Display, including frequent changes.** `shuffle`
   and a changed pick (and the theme) update the Sway wallpaper without
   restarting the session, the way the page's backdrop changes today.

## Session shape on Sway

```
Sway (WLROOT; XWayland for X11-only apps)
├── jawn (server/workers, systemd --user jawnos-watch)
├── jawnos-desktop --webview     Qt WebEngine page, tiled/fullscreen (app_id jawnos)
├── jawnos-shell                  Qt layer-shell bar: launcher, focused app,
│                                 native window list, app time, clock  (30px exclusive zone)
├── jawnos-wallpaper              keeps swaybg on the device's Display pick
├── jawnos-usage                  Sway focus watcher -> usage_sessions (app time)
├── jawnos-voice(+widget)         wake listener + floating Jawn (native Wayland window)
├── native apps                   foot, fuzzel, Zed, Chromium, ... (tiled/floating)
└── polkit-gnome-agent            privilege prompts (the only XDG agent needed)
```

Not started in the Sway session: `xfce4-session`, `xfwm4`, `xfce4-panel`,
`xfdesktop`, `xfsettingsd`, `xfce4-power-manager`, `xfce4-notifyd`,
`xfce4-screensaver`, `xfce4-clipman`, `nm-applet`, `blueman-applet`,
`pamac-tray`, `xcape`, `xfce-panel-workaround`.

## What already exists

| Piece | Where | State |
|---|---|---|
| Qt desktop window on Wayland | `desktop/jawnos_desktop/qt_shell.py` (`prepare_wayland_env`), `--webview` | ready; runs on VM103 |
| Session bar | `desktop/jawnos_shell` / `desktop/jawnos_desktop/shell.py` | layer-shell top bar, launcher (fuzzel), focused app, native window list, today's app time, now playing, clock; JawnOS desks are the workspaces (no Sway workspace buttons) |
| Session launcher | `desktop/wayland/jawnos-session`, `jawnos-audio` | starts audio, jawn, waits for the Manager's health page (`jawnosctl status --json` `jawn_up`) and opens the view; read for the image's session |
| Sway config | `desktop/wayland/sway.conf`, image config `desktop/mkosi/mkosi.extra/opt/jawnos/home-skel/.config/sway/config` | installed session; pinned by `t/209` |
| App time | `desktop/jawnos_desktop/usage.py` (Sway focus source) | `swaymsg -t subscribe` + tree; systemd unit passes `WAYLAND_DISPLAY`/`SWAYSOCK` |
| Floating Jawn obstacles | `desktop/jawnos_desktop/desktop_obstacles.py` (`sway_windows`) | Sway tree reader exists; X11 reader used when on X11 |
| Clipboard | `lib/JawnOS/Platform/Shell.pm` | already tries `xclip`/`xsel`, then `wl-paste`/`wl-copy` |
| Input injection | `perl/remote_input.pl` via `JawnOS::Platform::Shell` | `wtype`/`ydotool`/`dotool` backends exist; `ydotool`/`wtype` are in the Manjaro repos |
| Screen geometry | `perl/remote_input.pl` | `swaymsg -t get_outputs` path exists |
| Display modes | `desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-display` | `swaymsg output … mode` on Sway, `jawnos-compositor-ctl output <name> mode <WxH>` over the compositor socket, `xrandr` on X11; copy/install on the two boxes |
| Guide native window control | `scripts/desktop_x11.pl` (X11 + Sway + JawnOS compositor auto-detected), `lib/JawnOS/Domain/GuideDevice.pm` | Sway and compositor backends built with the same JSON shape; `--read` snapshots the focused native or page row |
| Voice widget | `desktop/jawnos_desktop/widget.py`, `pointer.py` | Wayland layer-shell overlay built (margins, local pointer drag/gaze, on-demand keyboard replaced by exclusive-while-typing); X11 path kept for XFCE |

## Built so far (2026-12-21, first slice)

- **Docs:** this file, linked from `desktop/wayland/README.md` and `docs/roadmap.md`.
- **Super → start menu:** `jawnosctl start-menu` → `POST /manager/start_menu/toggle`
  (`manager_misc4.pm` `action_48606`) → `startMenu` console command →
  `startMenuToggle()`; `desktop/wayland/sway.conf` binds
  `bindsym --release Super_L exec $jawnos/desktop/jawnosctl start-menu`.
  Tests: `t/2087-sway-desktop-controls.t`.
- **Wallpaper:** `GET /manager/display/pick` (`manager_display_app.pm`
  `action_99903`), `desktop/jawnos-wallpaper` + `desktop/jawnos_desktop/wallpaper.py`,
  `ManagerClient.get_bytes`/`get_json`, the `install.sh` link and the
  `sway.conf` start line. Tests: `t/2088-sway-wallpaper.t`,
  `desktop/tests/test_wallpaper.py`.
- **Native notifications:** `jawnos-shell`'s `ToastWindow` (layer-shell `top`,
  anchored top+right, zone 0) and its 3 s `/manager/notifications/status` poll;
  the first batch seeds history and only new notices show, up to four. Tests:
  `t/2089-sway-native-notifications.t`, `desktop/tests/test_shell_notices.py`.
- **Sway window list in the bar:** `sway_windows()` (pure helper in
  `shell.py`) lists visible Sway windows and `Shell.apply_windows` draws one
  taskbar button each (icon, elided app name, focused state); a press runs
  `native_windows.action(id, "focus")` over Sway or the compositor IPC. On the
  JawnOS compositor the bar lists `compositor_ipc.windows()` through
  `bar_windows()` and reads the focused app with
  `usage.focused_detail_from_compositor()`. The bar itself, the floating voice
  widget, scratchpad and hidden windows are skipped. Tests:
  `t/2090-sway-window-list.t`, `desktop/tests/test_shell_windows.py`.
- **Native apps in the start menu:** `desktop/jawnos_desktop/native_apps.py`
  scans XDG `.desktop` entries, filters NoDisplay/Hidden/TryExec/OnlyShowIn,
  maps freedesktop categories to the JawnOS shelves and launches by catalogue
  id (never a raw command from the page; `Terminal=true` runs `foot -e`).
  `qt_shell` exposes `native_apps` (rendering theme icons through Qt) and
  `native_launch` on the bridge; `gtk_shell` exposes the same actions and
  renders catalogue icons through the GTK icon theme with the same lookup
  order. The HTML start menu fetches the
  catalogue once, adds the rows with favourites/recent, and launches on press.
  Tests: `t/2091-sway-native-apps.t`, `desktop/tests/test_native_apps.py`.
- **Native windows as JawnOS windows:** `desktop/jawnos_desktop/native_windows.py`
  holds the one Sway window list and the whitelisted actions (focus, close,
  fullscreen, floating), plus minimize/restore on the JawnOS compositor. The
  desktop bridge exposes `sway_windows` and `sway_window_action` on both
  engines; the page polls them and `public/js/manager/taskbar/02_native_windows.js`
  adds each native window to the in-page taskbar and the dock as an ordinary
  tile, with a right-click menu (Focus, Minimize or Restore, Fullscreen, Float,
  Close). `jawnos-shell`'s own window buttons get the
  same right-click menu. On Wayland the bar's window menu is its own
  `jawn_menu` overlay layer surface (a Qt menu widget placed by layer margins
  at the pointer) over a fullscreen transparent backdrop that closes it on an
  outside press; a `QMenu` from a layer-shell window would be an `xdg_popup`
  with no `xdg_surface` parent. `sway.conf` now keeps the JawnOS page as the one tiled
  window and floats native apps over it, and sets the pointer profile
  (flat/1:1) and the `breeze-cursors-snow` cursor (seat + env). Tests:
  `t/2092-sway-native-windows.t`, `desktop/tests/test_native_windows.py`.
- **Idle/lock policy on Sway:** `desktop/jawnos-idle` + `desktop/jawnos_desktop/idle.py`
  keep one `swayidle` running from the policy file
  (`~/.local/state/jawnos/idle.json`) that `scripts/jawnos_power.pl` writes when
  Power's Screen off after or Suspend + Lock changes: after that many idle
  minutes `swaylock -f` locks the compositor and `swaymsg output '*' dpms off`
  turns the display off (resume turns it back on); Suspend + Lock adds
  `before-sleep swaylock -f`. `Power.pm` reports the `swayidle` screen method on
  Sway; `sway.conf` starts the helper, the live image's Sway config starts it
  too, and `mkosi.conf` packages `swayidle` and `swaylock`. Tests:
  `t/2095-sway-idle.t`, `t/209-live-sway-config.t`, `desktop/tests/test_idle.py`.
- **Idle saver and the X11 screen timer:** `Power.pm`'s idle saver uses
  `scripts/jawnos_power.pl idle` on an X11 session; it reads the display's idle
  time and DPMS state with `scripts/jawnos_idle_x11.py` (XScreenSaver +
  libXext DPMS) and the XFCE session writes `Screen off after` to
  `xfce4-power-manager`'s `dpms-on-ac-off`/`dpms-on-battery-off` xfconf keys
  instead of GNOME's gsettings key. The idle saver stays off while an idle
  inhibitor is held (audio or video playing) or the phone reports
  `media_playing`. Tests: `t/2230-power-idle.t`.

## Building blocks to add

### 1. Session and session services for the Manjaro boxes

- Packages (all in the Manjaro repos, none installed yet on laptop/table):
  `sway`, `swaybg`, `swayidle`, `swaylock`, `foot`, `fuzzel`, `mako` (optional
  fallback, not used), `wl-clipboard`, `grim`, `slurp`, `layer-shell-qt`,
  `xdg-desktop-portal-wlr`, `xorg-xwayland`, `wtype`, `ydotool`,
  `brightnessctl`, `playerctl`. Already installed: `pyside6`, `qt6-webengine`,
  `qt6-wayland`, `gtk-layer-shell`, PipeWire/Pulse/WirePlumber,
  `xdg-desktop-portal` + `-gtk`, `networkmanager`, `blueman`, `polkit-gnome`.
- LightDM session entry `/usr/share/wayland-sessions/jawnos.desktop` (LightDM
  already reads that directory; `xfce-wayland.desktop` is there) with a small
  wrapper that exports the session environment and execs
  `sway -c ~/.config/sway/config`. Keep `xfce.desktop` selectable as rollback.
- Systemd user env: import `WAYLAND_DISPLAY`, `SWAYSOCK`,
  `XDG_CURRENT_DESKTOP` and `DISPLAY` (XWayland) in the session
  (`dbus-update-activation-environment --systemd …` or
  `systemctl --user import-environment …`) so user units (`jawnos-voice`,
  `jawnos-usage` when the session starts them) see the session.
- The session starts: `jawnos-session` (audio/jawn/desktop), `jawnos-wallpaper`,
  `jawnos-shell`, `jawnos-usage`, `polkit-gnome-authentication-agent-1`, and
  XDG autostart is not processed by Sway (no `xfce-*` entries leak in).
  `t/2092-sway-native-windows.t` pins that the Sway config and session scripts
  start none of the XFCE session/tray entries and start the replacements
  (audio, wallpaper, native notifications, app time, swaylock idle,
  `jawnos-display`, `wl-clipboard`).
- Where XFCE services had a job, the replacement is: network → JawnOS Network
  app (and `nm-applet` only on demand), sound → JawnOS Sound/taskbar,
  power/battery → JawnOS Power, notifications → JawnOS native notifications,
  screen lock → `swaylock` on Sway and `jawnos-lock` (the padlock
  ext-session-lock-v1 screen) on the JawnOS compositor, plus JawnOS's own
  in-page lock, clipboard history → `cliphist` (optional; `wl-clipboard`
  alone covers copy/paste), display modes → `jawnos-display`.

### 2. Super → JawnOS start menu

- `jawnosctl start-menu` POSTs `/manager/start_menu/toggle`; the route sends the
  `startMenu` console command to the page; `console_router.js` calls
  `startMenuToggle()`. The toggle closes the menu if it is open.
- `sway.conf`: `bindsym --release Super_L exec $jawnos/desktop/jawnosctl start-menu`.
  A Super tap toggles; Super+arrow/Q/Shift shortcuts in the page keep working
  when the page has focus. (`xcape`/Whisker menu are XFCE-only.)
- **Built:** CLI command, route/console command, sway binding, help topic line
  and `t/2087-sway-desktop-controls.t`.

### 3. Wallpaper sync (`jawnos-wallpaper`)

- `GET /manager/display/pick` returns `{ ok, wallpaper: <wallpaper_pick>, background_colour }`
  for this machine — the same pick the page's `__specs.wallpaper` carries.
- `desktop/jawnos-wallpaper` (`desktop/jawnos_desktop/wallpaper.py`) polls the
  route (every ~20 s). On Sway it keeps one `swaybg` alive: a landscape/house
  picture is downloaded with the desktop's ticket to
  `$XDG_STATE_HOME/jawnos/wallpaper.<ext>` and given to `swaybg -i … -m fill`;
  `plain`/`theme`-no-picture gives `swaybg -c <background_colour>`. On the
  JawnOS compositor it feeds the compositor IPC instead: the picture is
  converted to an 8-bit PPM (or the plain colour is sent) and drawn by the
  compositor's background scene layer, with a missing converter falling back to
  the colour. A changed
  pick (including shuffle's timeout window and a theme switch) updates the
  background; an unchanged pick does nothing. Opacity below 1 is blended with
  ImageMagick when it is installed.
- `sway.conf` starts `jawnos-wallpaper` instead of a fixed `swaybg` line and
  sets `swaybg_command -` so Sway 1.12 does not spawn its own default swaybg
  beside it.
- **Built:** route, helper, installer link, sway start line and tests
  (`t/2088-sway-wallpaper.t`, `desktop/tests/test_wallpaper.py`).

### 4. Native JawnOS notifications

- A native top-right notification surface (layer-shell `top`, anchored
  top+right, no exclusive zone, keyboard none), owned by `jawnos-shell`
  (`ToastWindow`), polls `/manager/notifications/status` every 3 s and draws
  cards for new notices. The first response seeds the baseline so a restart
  never replays history; a card dismisses itself and the newest four stand.
- **Built:** `ToastWindow`, the worker poll, `apply_notices`, and tests
  (`t/2089-sway-native-notifications.t`, `desktop/tests/test_shell_notices.py`).
  A press on a card asks the Manager to broadcast `notificationOpen`
  (`POST /manager/notifications/open`), and the page opens the app the notice
  names through `jawnosNotificationOpener`, the same window an in-page notice
  opens.
- The page's own `jawnos_notice` stack (`notifications_toast.js`) stays for
  in-page notices; server notifications are shown natively on the Sway desktop
  rather than through `mako`/`xfce4-notifyd`. A notice that names a conversation
  (`data-notice-conversation`, or the `conversation` attribute on a stored
  notification row) opens it after the app window: `jawnosNotificationConversationOpen`
  offers `jawnos:open_conversation` on the document and the IDE chunk answers
  (`ideClaimMessageNotice` for a `msg-` personal-message conversation,
  `ideAgentOpenConversation` for a coding thread), so the shell names no app
  symbols.

### 5. Native apps as JawnOS apps (Sway IPC)

- **Window data:** `swaymsg -t get_tree` / `swaymsg -t subscribe '["window"]'`
  (already used by `usage.py` and `desktop_obstacles.py`): `con_id`, `app_id`,
  `name`, focused/floating/fullscreen/scratchpad state. Wayland `app_id` is
  usually the desktop-entry id; XWayland windows carry
  `window_properties.class` (mapped by `usage.container_app_key`).
- **Actions:** `swaymsg [con_id=N] focus` / `kill` / `fullscreen toggle` /
  `floating toggle` / `move scratchpad` / `scratchpad show`. No extra Wayland
  client library is needed for v1; a foreign-toplevel client is optional if
  push events are wanted independent of `swaymsg`.
- **Catalogue:** `native_apps.py` scans XDG desktop entries
  (`/usr/share/applications`, `~/.local/share/applications`, flatpak/snap
  exports), filters hidden/no-display/TryExec/OnlyShowIn, maps shelf
  categories, and launches `Exec` directly (field codes expanded; `foot -e`
  for terminal apps). The Qt bridge renders the icons; the HTML start menu adds
  the rows. The bundled `desktop/applications/fuzzel.desktop` override gives
  the bar's own `fuzzel` launcher its own catalogue row and icon, and the GTK
  engine renders catalogue icons through `native_apps.icon_lookup_kind` and
  the GTK icon theme.
- **Taskbar:** `jawnos-shell` renders the Sway window list alongside the bar
  (buttons focus the window; right-click opens Focus, Fullscreen, Float and
  Close). The in-page taskbar and dock render the same windows through the
  desktop bridge (`sway_windows` / `sway_window_action`), so a native app is
  listed like any JawnOS window and its tile can focus, fullscreen, float or
  close it. Dock/taskbar remains JawnOS's own — the replacement for the XFCE
  panel's tasklist.
- **Workspaces:** JawnOS's in-page desks are the workspaces. Each desk owns an
  internal Sway workspace (`jawnos-<desk id>`): the desktop bridge action
  `sway_desk` (`native_windows.switch_desk`) renames the first focused Sway
  workspace to the active desk and on later switches moves the JawnOS page to
  the target desk workspace and focuses it, while native windows stay on the
  desk workspace they were opened on. The session bar no longer shows Sway
  workspace buttons; the page's desk switcher is the only workspace UI.
- **Stackability:** all of the above are ordinary Sway surfaces, so the page,
  floating Jawn/voice widget and native apps tile/tab/float together.

### 6. Voice widget / floating Jawn on Wayland

- Remove the X11 assumptions: `Gdk.Window.set_type_hint(NOTIFICATION)`,
  `set_keep_above`, `window.stick()`, `window.move()` and global pointer
  queries. Use `gtk-layer-shell` (already installed) for a layer surface, or
  Sway floating rules + `swaymsg` positioning.
- `grim` capture already exists; `desktop_obstacles.sway_windows` already
  supplies avoidance; pointer gaze becomes local pointer events on the widget
  surface (Wayland has no global pointer for clients).
- The widget's systemd unit needs the session environment (or the desktop app
  starts it inside the session as it already does with `--desktop-pid`).
- **Built:** on Wayland the face is a `gtk-layer-shell` overlay surface
  (`jawnos-voice`, overlay layer, no exclusive zone, keyboard `EXCLUSIVE` only
  while the Ask entry wants typing, released when the pointer leaves or the
  bubble hides) positioned by layer margins instead of
  `window.move()`; dragging follows local pointer deltas, gaze reads the local
  motion events (no X11 RECORD/poll), the circle overlay is its own
  full-output layer surface, and the right-click companion menu is its own
  `jawnos-voice-menu` overlay layer surface (`Gtk.Box` rows in a scrolling
  window, keyboard `EXCLUSIVE` while open, over a fullscreen transparent
  backdrop that closes it on an outside press) rather than a `Gtk.Menu` popup: a
  GTK menu popup from a layer-shell window is an `xdg_popup` with no
  `xdg_surface` parent. The X11 path stays for the XFCE fallback session.
  `sway.conf`'s `no_focus` now matches only the face title (`^Jawn$`) so the
  Guide panel (`Jawn — Guide`) can still take the keyboard. Tests:
  `t/2093-sway-voice-widget.t`.

### 7. Guide desktop read/control on Sway

- `scripts/desktop_x11.pl` and `GuideDevice.pm` are X11-only (`xprop`/`xdotool`/
  `import`). Add a Sway backend: active window and tree from
  `swaymsg -t get_tree`, capture with `grim`, OCR via tesseract, window actions
  via `swaymsg` (focus/kill/scratchpad/fullscreen/floating) — same JSON shape
  so the Guide and Vision keep working. `usage.py` and `desktop_obstacles.py`
  already have the Sway tree helpers to reuse.
- Input injection: `remote_input.pl` already has `wtype` (keyboard, wlroots),
  `ydotool` (pointer+keyboard through uinput) and `dotool` (AUR) backends.
  Install `wtype`/`ydotool`, provide `ydotoold` + `/dev/uinput` access (udev
  rule/group, similar to `desktop/install.sh --input-access`), and let
  auto-detection pick the backend.
- **Built:** `scripts/desktop_x11.pl` auto-detects Sway (a live `sway-ipc.*.sock`
  plus `swaymsg`) and offers the same JSON shape: `--window`/`--windows` read
  `swaymsg -t get_tree` and `get_outputs` (the floating Jawn widget is skipped,
  scratchpad/other-workspace windows are listed minimized), `--read` captures
  the active window region with `grim -g` and OCRs it with tesseract (full-output
  fallback), and `--act` maps to swaymsg criteria commands (`focus`, `kill`,
  `move scratchpad`, `scratchpad show`, `fullscreen enable|disable`; maximize is
  fullscreen on Sway). `perl/remote_input.pl` discovers the `wayland-*` and
  `sway-ipc.*.sock` sockets from `XDG_RUNTIME_DIR`, so a Manager worker with no
  session environment uses ydotool/wtype and reads the output size through
  `swaymsg`. Tests: `t/2094-guide-sway.t`. On the JawnOS compositor `--read`
  snapshots the focused native or page row and adds the snapshot's returned
  `x`/`y` origin to every OCR box (the same JSON shape as Sway);
  `t/2094-guide-sway.t` pins that origin mapping for both row kinds against a
  fake compositor socket.

## Migrating the table (then the laptop)

1. Preflight (table only): install the package set, create
   `/usr/share/wayland-sessions/jawnos.desktop`, write `~/.config/sway/config`
   from `desktop/wayland/sway.conf` with `$jawnos` pointing at the checkout.
   Validate with `WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 sway -C -c
   ~/.config/sway/config` (Sway's `-C` still wants a backend, so give it a
   headless one). Keep the XFCE session selectable.
2. Verify: Sway starts, `jawnos-desktop` renders (Qt WebEngine, Wayland or
   XWayland), layer-shell bar claims its exclusive zone, `jawnos-usage` records
   focus, `jawnos-wallpaper` applies the Display pick, audio/Fn keys, network,
   clipboard, `grim`/portal capture, suspend/lid.
3. Port the pieces the table needs in order: notifications surface, taskbar
   window list + native app catalogue, voice widget, Guide Sway backend.
4. Only when the table is solid: repeat on the laptop (Iris Xe), then keep
   XFCE as the fallback session until the next month.

### Switching the session (LightDM)

`desktop/wayland/jawnos-session-select <jawnos-compositor|sway|xfce>` writes the
three LightDM selection places (`/etc/lightdm/lightdm.conf` `user-session=`, the
AccountsService `/var/lib/AccountsService/users/<user>` `XSession=` — and the
test box's `lightdm.conf.d/60-jawnos-test.conf` drop-in when it already carries
`user-session` — and `~/.dmrc` `Session=`), refreshes `accounts-daemon` and
restarts LightDM (`--no-restart`/`--dry-run` skip the system commands).
`bootstrap.sh` installs it at `/usr/local/bin/jawnos-session-select` and
`desktop/install.sh` links it into `~/.local/bin` (alongside the fuzzel
desktop-entry override it copies into `~/.local/share/applications`). Session
names: `jawnos-compositor` (the compositor entry), `sway` (`jawnos`, the Sway
fallback) and `xfce`. It refuses a target whose `<id>.desktop` entry is
missing from both `/usr/share/wayland-sessions` and `/usr/share/xsessions`
(XFCE's `xfce.desktop` lives in xsessions) unless `--force` is passed. System files it cannot write itself are written through `sudo`; the
desktop user's `~/.dmrc` stays owned by that user. Tests:
`t/jawnos-compositor-session.t`.

### Table setup notes (2026-12-21)

- **LightDM selects the session in three places.** `/etc/lightdm/lightdm.conf`
  carries `user-session=jawnos` (a drop-in does not override that key), and the
  per-user choice is in AccountsService (`/var/lib/AccountsService/users/jawn`
  `XSession=jawnos`) and `~/.dmrc` (`Session=jawnos`); without those the greeter
  still runs `startxfce4`. Switching the AccountsService file back from the
  compositor also needs its cached value refreshed (restart `accounts-daemon`
  or set `XSession` over D-Bus) before restarting LightDM; copying the file
  alone can leave LightDM relaunching the compositor.
- **Autologin needs the `autologin` group.** `/etc/pam.d/lightdm-autologin`
  requires the user in group `autologin` (`pam_succeed_if.so user ingroup
  autologin`); the table had no such group. `jawn` is now in `autologin` and
  `input` (the latter for ydotool/uinput).
- **LightDM's `display-setup-script` must exit 0 for a Wayland session.**
  The table's `/usr/local/bin/display-tv-mode.sh` is X11-only (xrandr); on a
  Wayland seat there is no `/tmp/.X11-unix/X0`, the script failed, and LightDM
  treats a non-zero setup script as a fatal seat error. It now logs and exits 0
  when no X socket is present. The pre-change copy is
  `display-tv-mode.sh.pre-jawnos`.
- **Per-machine output mode lives in `~/.config/sway/config.d/`.** The table's
  TV (DP-3, EDID vendor TAL) does not sync at its preferred 1920×1080; it runs
  `1366x768` in `~/.config/sway/config.d/10-output.conf`. `sway.conf` includes
  `~/.config/sway/config.d/*`.
- **Sway 1.12's default swaybg is disabled** with `swaybg_command -` in
  `sway.conf`; otherwise Sway spawns a bare second `swaybg` beside
  `jawnos-wallpaper`'s picture.
- **The table auto-logs into `jawnos`** through
  `/etc/lightdm/lightdm.conf.d/60-jawnos-test.conf` (`autologin-user=jawn`),
  with backups `*.pre-jawnos` for `lightdm.conf`, the AccountsService file and
  `display-tv-mode.sh`. Put `Session=xfce` in `~/.dmrc` to pick XFCE at login.
- **Pointer and cursor under Sway.** `sway.conf` sets `input "type:pointer"`
  to `accel_profile flat` / `pointer_accel 0`, gives `seat seat0` the
  `breeze-cursors-snow` cursor at size 31, and passes the same
  `XCURSOR_THEME`/`XCURSOR_SIZE` to `jawnos-session` and `jawnos-shell` so
  native apps inherit it. `no_focus` on the floating Jawn widget keeps its
  Wayland re-map from taking focus from the app in front.

## Compositor obstacles for the floating Guide

On the JawnOS compositor the floating Guide's OS obstacle reader reads the
compositor `list` socket (`desktop_obstacles.compositor_windows`): native
toplevels and visible, mapped, unoccluded page-window content surfaces on the
active desk are obstacles, while layer-shell helpers (`jawnos-voice-widget`,
`jawnos-voice`, `jawnos-session`) and unbound page rows are skipped. This
gives the native GTK overlay the same window avoidance the Sway tree reader
provides on Sway.

## Testing

- Pure pieces have `desktop/tests/test_*.py` unit tests (unittest), wired
  through a `t/` script that runs them (like the other desktop tests).
- Session config changes add/update a `t/` test that reads `sway.conf`/the
  session files and asserts the bindings and processes they pin.
- On the table: the session is exercised for real; anything that touches the
  Manager (wallpaper route, start-menu route, notification route) is checked
  against the live Manager there.

## Decisions after the first slice (2026-12-22)

- **JawnOS desks are the workspaces; Sway workspaces are internal per-desk
  containers.** The page's desk switcher is the only workspace UI (the session
  bar's Sway workspace buttons are hidden). Each desk owns one internal Sway
  workspace (`jawnos-<desk id>`): on the first sync the focused Sway workspace is
  renamed to that desk, and a desk switch moves the JawnOS page to the target
  desk's workspace and focuses it while native windows stay on the desk
  workspace they were opened on. The desktop bridge action is `sway_desk`
  (`native_windows.switch_desk`).
- **Notification press opens the app.** A native notification card press asks
  the Manager to broadcast `notificationOpen` (`POST /manager/notifications/open`),
  and the page opens the app the notice names with `jawnosNotificationOpener`,
  the same window an in-page notice opens.
- **Lock/idle on Sway is swayidle + swaylock + DPMS, driven by Power.** The
  compositor lock (`swaylock`) covers native windows as well as the JawnOS page;
  `swayidle` owns the idle DPMS and lock timeouts and the before-sleep lock. On
  the JawnOS compositor the same idle policy uses `jawnos-lock`, the padlock
  lock screen (ext-session-lock-v1) that locks this screen by default (`--scope
  all` locks the whole house) and that a paired phone or laptop's fingerprint
  opens from another device, and `jawnos-compositor-ctl dpms off|on`. The
  JawnOS page lock/padlock stays for its own screen/house use, not as the idle
  lock; the XFCE fallback keeps gsettings/xfconf.

## JawnOS compositor (started 2026-12-22)

The end state is **a JawnOS-owned Wayland compositor**, not Sway or Treeland.
JawnOS needs one scene graph for true stacking between JawnOS windows and
native apps, window-level effects/animations, and per-window Guide readback
(an occluded surface's buffer) and input — all compositor capabilities that
Sway deliberately does not provide. Sway stays the table's interim session
and XFCE/`xfce.desktop` remains the fallback until the JawnOS compositor runs
the table.

- **Base:** wlroots 0.20 (the table has `wlroots-0.20` and the Wayland/XKB
dev headers). The board owns the shell/window manager and later the
render/effect layer; it is not a Sway fork.
- **First slice:** `desktop/compositor/` — pure window-manager model (`wm.c`,
  `wm.h`, unit-tested in `wm_test.c`), wlroots glue (`main.c`: one seat,
  outputs, xdg-shell, wlr-layer-shell for `jawnos-shell`, clipboard, cursor,
  headless `--headless WxH` smoke mode), `build.sh`, and the vendored
  `wlr-layer-shell-unstable-v1.xml` generated by `wayland-scanner`.
  Tests: `t/jawnos-compositor.t`.
- **Verified on the table:** `build.sh` builds against wlroots 0.20; a
  headless compositor maps `foot` as a 70% centred floating window
  (`window 1 mapped app=foot ... 896x504`) and accepts `jawnos-shell` as a
  layer surface.
- **Session:** `desktop/wayland/jawnos-compositor-session` builds or rebuilds (with
  `--if-stale`) and starts the
  compositor and hands `--startup` to
  `desktop/wayland/jawnos-compositor-session-services`, which starts the same
  services the Sway session used (audio/jawn/desktop, wallpaper, shell,
  usage, idle, polkit) and supervises `jawnos-session`: when the desktop view
  exits or crashes it logs the restart and runs the session script again after
  `JAWNOS_SESSION_RESTART_DELAY` (default 2s); the TERM/INT/HUP trap tears the
  session down. `jawnos-session` stays engine-agnostic and preserves the
  `jawnos-desktop` exit status instead of naming a Qt-only install hint.
  `desktop/wayland/jawnos-compositor.desktop.in` is the
  LightDM entry template; the table has it installed as a selectable session
  while the default remains Sway. Tests: `t/jawnos-compositor-session.t`.
- **Window IPC / Guide API:** the compositor serves a user-only Unix socket
  (`$JAWNOS_COMPOSITOR_SOCKET`, else `$XDG_RUNTIME_DIR/jawnos-compositor.sock`,
  mode 0600) with `list`/`status`, `focus`, `close`, `fullscreen`, `floating`,
  `minimize`, `move`, `desk`, `cycle`, `snapshot`, `screenshot` and `dpms`;
  replies are one JSON line. `desktop/jawnos_desktop/compositor_ipc.py` is the
  shared client; `native_windows.py` prefers it over `swaymsg` when the socket
  exists, and `scripts/desktop_x11.pl` has a `jawnos` backend for
  `--status`/`--windows`/`--window`/`--act`/`--read`; `--status` includes the
  active desk, usable area, window/page counts and `page_surfaces`.
  `compositor_ipc.available()` requires a real Unix socket; `cycle()` validates
  its direction; `compositor-ctl pages` surfaces list errors; the Guide keeps
  JSON `ok:false` replies as errors; page-window reporting stops on a failed
  desk switch. Tests: `t/jawnos-compositor-ipc.t`,
  `desktop/tests/test_compositor_ipc.py`.
- **Per-window and output capture:** the IPC `snapshot <id> <path> [scale]`
  command composites the toplevel's scene subtree (subsurfaces and popups
  included), honours transform, source box, destination size and opacity, and
  writes a PPM P6; `screenshot <path> [output]` captures the whole composited
  output. Both refuse while the session is locked. `scripts/desktop_x11.pl
  --read` snapshots the focused window, maps OCR node boxes with the returned
  layout origin, and returns the same JSON shape as the Sway backend. Tests:
  `t/jawnos-compositor-ipc.t`, `desktop/tests/test_compositor_ipc.py`.
- **Session lock and the padlock screen:** the compositor implements
  `ext-session-lock-v1` (content hidden, black backdrop, lock surfaces on top,
  input to the lock surface, window actions and capture refused).
  `desktop/compositor/lock_ui.c` (`build-lock.sh` -> `jawnos-lock-ui`) draws
  the padlock screen with Cairo and drops a lock surface with its `wl_output`
  when an output is removed; `desktop/jawnos-lock` drives it through the
  manager's `/manager/lock_session` and `/manager/security/padlock_phone_show`,
  then unlocks when `/manager/security/padlock_state` says the house is open
  (a paired phone or laptop fingerprint, recovery code, or another device's
  approval). If the lock surface exits before the session unlocks, the driver
  starts a replacement lock surface (bounded relaunches) and keeps waiting,
  because the compositor keeps the session locked and black. `jawnos-idle` picks
  the compositor commands when its socket exists and `jawnos-compositor-ctl`
  turns outputs off/on; Power reports the `compositor` method. Tests:
  `t/jawnos-lock.t`, `t/2095-sway-idle.t`.
- **Scene layers and the compositor background:** the compositor has named
  scene trees (`background_tree` < `windows_tree` < `chrome_tree` <
  `overlay_tree`). The IPC serves `background plain <#RRGGBB>` and `background
  image <ppm> [<#RRGGBB>]`; `jawnos-wallpaper` feeds it on the compositor
  session (Sway keeps `swaybg`), and the main page gets the
  `JawnDesktop.hostBackdrop` marker, a transparent Qt WebEngine surface and an
  empty `#background` canvas while keeping the tone/ink logic. Tests:
  `t/jawnos-compositor.t`, `t/jawnos-compositor-ipc.t`, `t/2088-sway-wallpaper.t`,
  `t/736-background-repaint.t`, `t/185-desktop-qt-shell.t`.
- **Window chrome, title bars and animation:** native and page toplevels wear
  a JawnOS accent frame (2px focused, 1px unfocused) and a compositor-drawn
  22px title bar above the content (5x7 bitmap font, focus-aware palette,
  excluded from snapshots) on the compositor timer, with a 200ms open slide,
  160ms move/resize/pile animation and a 160ms closing ghost that outlives the
  client's immediate unmap (`JAWNOS_COMPOSITOR_ANIMATIONS=0` disables motion;
  title bars remain). Native and page title bars draw minimize/fullscreen/close
  buttons: a left press focuses the window, hits a button (native close,
  minimize and fullscreen via the `wm.c` model; page hits queue the action for
  the page's `page-actions` drain) or drags a native window by the bar. The
  compositor advertises `zxdg_decoration_manager_v1` and forces server-side
  decoration so clients leave decoration to that frame/title bar. On the
  compositor session `JawnDesktop.hostWindows` makes
  the page report its
  `.wind`/`.assistant_view` rows via the `page_windows` bridge action; the
  compositor stores them in `wm.c` and `list` returns interleaved
  `kind:page`/`kind:native` rows by stack. A per-window content surface (xdg
  app_id or title prefix `jawnos-window:<page id>`) binds to its page row: the
  compositor places/sizes it at the row rect, stacks it with native windows,
  focuses it (`page-focus`), captures it (`page-snapshot`), cycles focus across
  bound page surfaces and native windows by stack, refocuses the top merged row
  on close/minimize/desk switch and marks it
  `occluded` when a higher visible row covers it. A focused page row survives a
  page `page-windows clear`/re-report, `page-focus` follows the row to its desk,
  and a focused row reported hidden or gone gives focus to the top visible row. The Qt shell opens one solo
  Manager view per page window (`/manager?solo=1&app=...&timestamp=...`), taking
  the timestamp from a `window_<ts>` id or the row's reported `stamp` field for
  a custom DOM id, binds it by that title, hides the coordinator `.wind`, and
  hides (unmaps) a view when the compositor says the row is hidden or occluded. Tests:
  `t/jawnos-compositor.t`, `t/jawnos-compositor-ipc.t`,
  `t/2102-compositor-content-views.t`, `desktop/tests/test_compositor_ipc.py`,
  `desktop/tests/test_content_views.py`. Guide `--windows`/`--act`/`--read`
  include page rows (`page-focus`, `page-snapshot`, and `page-action` for
  close/minimize/full-screen; page rows report `fullscreen`, so maximize and
  unmaximize are idempotent like native rows).
- **Output config and display modes:** the compositor reads `output NAME mode
  WxH`, `output NAME position X Y`, `output NAME scale S`, `output NAME
  transform <normal|90|180|270|flipped|flipped-90|flipped-180|flipped-270>` and
  `output NAME enable|disable` (with `output * ...` wildcard rules) from
  `$JAWNOS_COMPOSITOR_CONFIG_DIR` else `~/.config/jawnos-compositor` (`config`
  then sorted `config.d/*.conf`, later lines win), applying the fixed-or-custom
  mode, the scale, the transform, the layout position and the enable rule when the output
  hotplugs. The output
  containing origin 0,0 is primary and supplies the WM usable area (others
  still get layers, background, lock surfaces and per-output `screenshot`);
  removing an output drops its scene output and layout entry and re-arranges,
  and an output state request re-arranges too. A disabled output is not
  enabled or placed and appears in `outputs` with `enabled:false`. The IPC
  serves `outputs` (layout box, current mode, scale, transform, offered modes)
  and `output <name> mode <WxH>` / `output <name> scale <S>` /
  `output <name> transform <T>` /
  `output <name> enable|disable` (runtime switches that re-lay out layers, the usable area and the background);
  `compositor_ipc.outputs`/`output_mode`/`output_scale`/`output_transform`/`output_enable` and
  `jawnos-compositor-ctl outputs [--json]`/`output <name> mode <WxH>`/`output
  <name> scale <S>`/`output <name> transform <T>`/`output <name> enable|disable` wrap them.
  `jawnos-display` detects the compositor socket and uses `--once`/`--list`/
  `--cycle`/`--watch`, `--scale S`, `--transform T` and `--output NAME` at session start and
  from the key binding (Sway keeps `swaymsg`, X11 keeps `xrandr`); `--list`
  prints scale and transform. `jawnos-compositor-ctl outputs` text rows print
  each output's name, mode, layout box, scale and transform; `--json` keeps the
  full rows. `jawnos-compositor-ctl`
  also drives windows (`window <id> focus|close|fullscreen|floating|minimize|restore`),
  `desk <n>`, `cycle [1|-1]`, `snapshot <id> <path> [scale]`,
  `screenshot <path> [output]`, `pages [--json]` and
  `page <id> close|minimize|fullscreen` over the same socket. Tests:
  `t/jawnos-compositor.t`, `t/2118-compositor-headless.t`,
  `t/jawnos-compositor-ipc.t`,
  `desktop/tests/test_compositor_ipc.py`, `desktop/tests/test_jawnos_display.py`.
- **Coordinator WebEngine page retired on the native-bar session (2026-12-25, job 00000124; destroyed on retirement 2026-12-26, job 00000387):**
  solo content views self-report their page-window rows (`content_views.self_report_js`,
  `JawnDesktop.hostSoloView`, `03_page_windows.js`); `content_views.merge_rows`/`rows_covered`
  merge those reports, and `native_coordinator.page_retirable` gates retirement of the
  coordinator Manager document only when the native bar, content views and full row coverage are
  present (hidden rows with no solo query do not block it). Retirement destroys the coordinator
  page/view/profile on the GUI thread so no `QtWebEngineProcess` remains, and exited/closed
  jawn-web content views are reaped from the merged rows; `page-actions <id>` drains only that
  page row's action. `content_views.saved_window_rows` reads the tab's saved `window_storage` JSON
  so views can be seeded without the coordinator DOM; the legacy coordinator page stays the
  default.
  Tests: `desktop/tests/test_native_coordinator.py`, `desktop/tests/test_content_views.py`,
  `t/2102-compositor-content-views.t`.
- **Next slices:** input/
  desktop conventions (screen capture protocols, xdg-output and
  `jawnos-portals.conf` portal routing are in for portal screenshot/screencast;
  per-output enable rules and hotplug are in; xdg-decoration server-side
  decoration, keyboard layouts and pointer/touchpad settings including
  click/scroll methods come from the
  Sway config, touch, touch title-bar drag, tablet-as-pointer, tablet-v2 pen and
  pads and XWayland are in). See
  `docs/jawnos-compositor-handoff.md` for the full handoff, contracts and table
  test procedure.
  The compositor-backed engine design and its slices are in
  `docs/compositor-backed-engine.md`.
