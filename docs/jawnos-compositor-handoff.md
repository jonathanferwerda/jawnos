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
| Compositor binary | `desktop/compositor/main.c` + `wm.c`/`wm.h` | wlroots 0.20: backend/outputs, renderer/allocator, scene graph, xdg-shell toplevels/popups, wlr-layer-shell for `jawnos-shell` and interactive layers (keyboard focus for exclusive/on-demand surfaces such as fuzzel), seat/keyboard/pointer/cursor, interactive move/resize, data device/clipboard, keybindings, ext-idle-notify-v1 + idle-inhibit-v1 with activity on input |
| Window policy | `desktop/compositor/wm.c` / `wm.h` | pure C, no wlroots: page fills usable area, native windows float 70% centred, desks (page moves, native stays), stack order, focus/raise/cycle, hit test, floating/fullscreen/minimized restore |
| Output mode config | `desktop/compositor/config.c` / `config.h` | reads `output NAME mode WxH` from the per-machine config dir; fixed mode when offered, custom mode otherwise |
| Window IPC | `desktop/compositor/ipc.c` / `ipc.h` | user-only Unix socket, one text command per connection, one JSON line per response |
| Per-window capture | `desktop/compositor/main.c` (`ipc_snapshot_cb`, `write_ppm`) | `snapshot <id> <path>` writes a binary PPM P6 of the toplevel's main surface; independent of stacking/occlusion |
| Build | `desktop/compositor/build.sh` | `pkg-config wlroots-0.20` + `wayland-server` + `xkbcommon`; generates `wlr-layer-shell-unstable-v1-protocol.h` from the vendored XML with `wayland-scanner` |
| Session wrapper | `desktop/wayland/jawnos-compositor-session` | builds the binary if missing, exports cursor/desktop env, supports `--dry-run`, execs compositor with `--startup <services>` |
| Session services | `desktop/wayland/jawnos-compositor-session-services` | starts polkit agent, `jawnos-session` (audio/jawn/desktop), `jawnos-wallpaper`, `jawnos-shell`, `jawnos-usage` (retrying while an old session still holds its lock), `jawnos-idle`; waits for the desktop session and tears the rest down; trap exits on TERM/INT/HUP; exports WAYLAND_DISPLAY/XDG_CURRENT_DESKTOP/XDG_SESSION_TYPE/XDG_RUNTIME_DIR to systemd --user |
| LightDM entry | `desktop/wayland/jawnos-compositor.desktop.in` | `Name=JawnOS Compositor`, `Exec=@SESSION@`, `DesktopNames=jawnos`; installed on the table as `/usr/share/wayland-sessions/jawnos-compositor.desktop` |
| Python IPC client | `desktop/jawnos_desktop/compositor_ipc.py` | `socket_path`, `available`, `request`, `windows`, `action`, `snapshot`, `switch_desk`, `cycle`, `status` |
| Page/shell window list | `desktop/jawnos_desktop/native_windows.py` | prefers the compositor IPC when its socket exists; keeps explicit `runner=` and the Sway fallback intact |
| Guide desktop reader | `scripts/desktop_x11.pl` | `jawnos` backend for `--status`, `--windows`, `--window`, `--act`, and `--read` (snapshot + tesseract OCR, same JSON shape as Sway/X11) |
| App-time watcher | `desktop/jawnos_desktop/usage.py` | `--source compositor` (auto picks it when the socket exists): polls the compositor's focused window; Sway and X11 sources stay |
| Tests | `t/jawnos-compositor.t`, `t/jawnos-compositor-session.t`, `t/jawnos-compositor-ipc.t`, `desktop/tests/test_compositor_ipc.py`, `desktop/tests/test_usage_sites.py` | pure model/config unit tests + fake-socket IPC tests + source/build assertions; full compositor compile when `wlroots-0.20` is present (table) |

Landed slices: `v0.1.6811` first wlroots slice, `v0.1.6816` session wrapper
and entry, `v0.1.6818` IPC/Guide backend, `v0.1.6826` per-window snapshot,
`v0.1.6832` output-mode/teardown/usage fixes and this handoff, then layer-shell
keyboard focus, idle/inhibit notifications and service retry/env fixes.

## Build and run

```sh
cd /home/jawn/jawnos
sh desktop/compositor/build.sh            # -> desktop/compositor/build/jawnos-compositor

# Headless smoke test (no DRM device; creates an output with the given size):
./desktop/compositor/build/jawnos-compositor --headless 1280x720 \
  --startup 'foot -T probe -e sleep 2'

# Real session (from a TTY or a Wayland session entry):
JAWNOS_COMPOSITOR_SESSION_DRY_RUN=1 sh desktop/wayland/jawnos-compositor-session
sh desktop/wayland/jawnos-compositor-session
```

Headless mode forces `WLR_BACKENDS=headless` and `WLR_RENDERER=pixman` when
unset and sets `WLR_HEADLESS_OUTPUTS=0` so only the sized output is added.
The table has `wlroots-0.20` development files at `/usr/include/wlroots-0.20`;
dev (Debian) has no wlroots 0.20, so the full build check skips there and the
table is the compile target.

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

- `list` / `status` — `{"ok":true,"backend":"jawnos-compositor","active_desk":N,"usable":[x,y,w,h],"windows":[{...}]}` where each row has `id`, `app`, `name`, `title`, `x`, `y`, `w`, `h`, `floating`, `minimized`, `fullscreen`, `focused`, `mapped`, `desk`, `stack`. Includes the page window.
- `focus <id>`, `close <id>`, `fullscreen <id>`, `floating <id>` — act on one window; `{"ok":true,"id":N}`.
- `minimize <id> [0|1]` — minimize (default 1) or restore (`0`).
- `move <id> <x> <y> <w> <h>` — set floating geometry (non-page).
- `desk <n>` — switch JawnOS desk (page follows; native windows stay).
- `cycle <1|-1>` — cycle focus.
- `snapshot <id> <path>` — write the toplevel's main surface as binary PPM P6 to `path`; returns `{"ok":true,"id":N,"path":"...","width":W,"height":H}`. Paths containing whitespace are refused by the line protocol. Subsurfaces/popups and scaling are not captured yet; the surface's pixel dimensions can differ from the window geometry by a few pixels for decorated clients.

`compositor_ipc.py` wraps all of these. `native_windows.windows()` filters
`PAGE_APPS` and `TASKBAR_SKIP_APPS` as before; `action()` whitelist is
`focus`, `close`, `fullscreen`, `floating`; `switch_desk()` accepts numeric
desk ids only for the compositor.

### Output mode configuration

Per-machine config lives at:

- `$JAWNOS_COMPOSITOR_CONFIG_DIR` if set, else
- `$XDG_CONFIG_HOME/jawnos-compositor`, else
- `$HOME/.config/jawnos-compositor`

The compositor reads `<dir>/config` then every `.conf` file in
`<dir>/config.d/` (same syntax as the Sway output rule):

```conf
output DP-3 mode 1366x768
```

The matching fixed mode is selected when the output offers it; otherwise a
custom mode of that size is set, and the log names the choice. The table's
TV needs `1366x768` (create
`~/.config/jawnos-compositor/config.d/10-output.conf`); the old Sway rule in
`~/.config/sway/config.d/10-output.conf` remains for the Sway fallback.

### Session lifecycle

`jawnos-compositor-session` -> `jawnos-compositor --startup <services>`. The
compositor puts its startup child in its own process group (`setpgid`), records
the pid, and on normal exit (`SIGTERM`/`SIGINT` via `wl_event_loop_add_signal`)
sends TERM to the child and its process group, escalating to KILL. The services
script waits on the desktop session pid (`SESSION_PID`) and its TERM/INT/HUP
trap kills the rest and exits, so no orphaned wallpaper/shell/idle helpers are
left behind when the compositor ends. Do not remove the process-group/signal
handling without re-testing teardown.

### Guide read / capture

`scripts/desktop_x11.pl` detects the compositor socket (`JAWNOS_COMPOSITOR_SOCKET`
or `$XDG_RUNTIME_DIR/jawnos-compositor.sock`) and selects the `jawnos` backend
unless `JAWNOS_DESKTOP_BACKEND` forces another. `--windows` maps IPC rows to
the same window row shape; `--act` maps `minimize` -> `minimize id`,
`restore` -> `minimize id 0` when minimized else `focus id`, `activate` ->
`focus id`, `close_window` -> `close id`, `maximize`/`unmaximize` ->
`fullscreen id`. `--read` snapshots the focused window over IPC to a temporary
PPM and runs `tesseract ... --psm 11 tsv`, returning nodes with screen offsets
(the same shape as the Sway backend). PPM/PNM is accepted by the table's
tesseract/Leptonica; if a distribution's tesseract rejects it, convert to PNG
there and document the ImageMagick dependency.

### App time

`usage.py --source compositor` (auto-selected when the socket exists) polls
`list` every `COMPOSITOR_POLL_SECONDS` and records the focused active-desk
window as before (lock apps/private titles remain excluded). The watcher does
not need Sway. In the compositor session `jawnos-usage` is started by the
services script, which retries on `LOCKED_EXIT` (exit 3) for up to ~15 s while
a previous session releases the single-instance lock.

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
`journalctl` output before restoring.

Test run 2026-12-22: the compositor session started under LightDM with
compositor, services, polkit, wallpaper, shell, idle, desktop; layer-shell bar
claimed a 30px zone; IPC/Guide `--windows` and `--read` worked; a live `foot`
and page snapshot both produced valid PPMs. Found and fixed here: output mode
(now config-driven), orphaned services on exit (process-group teardown), and
`jawnos-usage` (compositor focus source). Table was restored to Sway; backups
from that run remain under `/tmp/jawnos-compositor-test-*`.

## Known gaps / next slices

1. **Capture:** subsurfaces/popups, scaling/transform, output/window screenshot
   for the Guide beyond main-surface PPM; expose a per-window readback API
   alongside the IPC socket.
2. **Window chrome/effects:** JawnOS top navbars/decoration, open/close/pile
   animations and per-window surfaces or compositor quads so native apps
   interleave with page windows. The wm policy already has the geometry/stack
   model to build on. Design and slices: `docs/compositor-backed-engine.md`.
3. **Input/desktop conventions:** touch/tablet, pointer/touchpad settings from
   the Sway config, XWayland; multi-output layout and config;
   xdg-decoration/CSD; portal/screencopy/screenshot; session-lock protocol and
   `swaylock`/power/DPMS integration (ext-idle-notify-v1 and idle-inhibit are
   implemented, so swayidle can drive idle timeouts; `swaylock` still needs
   session-lock support); `jawnos-display` support for the compositor.
4. **Session hardening:** verify portal/Qt app id (`jawnos-session` app info
   warning); verify `swayidle`'s lock path once session-lock lands; test the
   compositor session on the laptop and multi-monitor.
5. **Tests:** add a compositor capture unit test that exercises a real
   wlroots buffer on the table, and a session-switch/teardown integration test;
   keep `t/99-untested.t` happy when adding files (claim them in the
   `# tests-for:` header of the relevant `t/` file).

## Handoff checklist

- [ ] `sh desktop/compositor/build.sh` builds on the table.
- [ ] `perl scripts/run_tests.pl --jobs 2 t/jawnos-compositor.t t/jawnos-compositor-session.t t/jawnos-compositor-ipc.t t/2009-desktop-sites.t` passes.
- [ ] Headless: `--headless 1280x720 --startup 'foot -T probe -e sleep 2'` maps a 70% floating foot; `snapshot` writes a PPM; config `output HEADLESS-1 mode 800x600` changes `usable`.
- [ ] Table LightDM compositor session: processes, socket, `--status`, `--windows`, live `--read`, clean teardown; then restore Sway and verify.
- [ ] Do not make the compositor session the default until the gaps above are
  addressed; keep `jawnos` (Sway) and XFCE as rollback.
