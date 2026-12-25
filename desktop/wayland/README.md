# JawnOS as a Sway shell

A starting point for the kiosk-style setup: **Sway** owns the windows, **JawnOS is
the session** (its embedded view is an ordinary tiled window, with `jawnos-shell`
as the top bar), and the bar names the app in front. Zed included. Read
`desktop/README.md` first; this builds on it.

> The VM103 image session (`desktop/mkosi`) boots this Sway session; the table
> and laptop migrate next, table first (`docs/desktop-wayland.md`). The app ids
> in `sway.conf` (`jawnos-desktop`, `zed`, `foot`) come from the programs' own
> names — check yours with `swaymsg -t get_tree` and adjust. The Qt shell pins
> its Wayland app id to `jawnos` (the desktop entry) so a launch through
> `python3` does not present as `python3`; accept both spellings in a window
> rule.

## Why Sway, and what it does and does not give you

The browser gives you windows, a taskbar and a top navbar — but only for things
*inside the page*. A native app like Zed is a **separate Wayland surface**, and
only the **compositor** can position, layer or drag a surface. So the fastest
route is to let a real compositor be the window manager, keep JawnOS's view as a
normal window, and give the session its own bar:

| You wanted | How it is met here |
|---|---|
| Zed named in the bar | `jawnos-shell` reads Sway's focused container and shows its icon and name |
| a top navbar **over** Zed's window | `jawnos-shell` sits in the layer-shell `top` layer, above normal windows, with an exclusive zone |
| drag Zed around the desktop | `for_window … floating enable` — Sway drags floating windows |

That is **JawnOS's own bar**. It is a small Qt app
(`desktop/jawnos_desktop/shell.py`), not a change to the web UI.

The owned decisions and the migration plan for the laptop and table are in
`docs/desktop-wayland.md`; this file is the setup guide for the files in this
directory.

## The machine: HP ProDesk/EliteDesk G3, i5-6500T

Skylake, Intel **HD Graphics 530** (Gen9) — fully supported:

- **Vulkan**: `mesa` + `vulkan-intel` (the ANV driver). Zed's GPU renderer uses it.
- **VA-API** (hardware video): `intel-media-driver` (iHD) + `libva-utils` for `vainfo`.
- Sway/wlroots: fine. Zed: fine for editing (it is a 2D text UI, not a game).

Notes for that box: install `intel-media-driver`, not `libva-intel-driver` (iHD is
the modern one for Gen9). It is a 35 W T-series, so skip `ollama` on it — no
usable GPU for inference. If it is the Mini, confirm UEFI boot and that Secure
Boot is off (or sign the kernel) before installing.

## Packages (minimal Arch)

```sh
# graphics
sudo pacman -S mesa vulkan-intel intel-media-driver libva-utils

# the session
sudo pacman -S sway swaybg swayidle swaylock layer-shell-qt \
  foot fuzzel mako wl-clipboard grim slurp \
  xdg-desktop-portal-wlr polkit-gnome wireplumber pipewire pipewire-pulse
# `pipewire-pulse` is the Pulse server Chromium needs for the view's audio;
# `pipewire` alone does not provide it. `jawnos-audio` starts both at login.
# optional: now-playing in the bar
sudo pacman -S playerctl

# JawnOS's own deps (server + the Qt desktop view)
sudo pacman -S python-gobject python-dbus pyside6 qt6-webengine qt6-wayland \
  bluez bluez-utils
# then:  perl scripts/jawnos_deps.pl --desktop

# the editor
sudo pacman -S zed
```

## The files here

| File | Goes to | What it does |
|---|---|---|
| `sway.conf` | `~/.config/sway/config` | floats Zed/foot/Nautilus, leaves the manager an ordinary tiled window, maps a Super tap to the JawnOS start menu, keybinds, starts the session, wallpaper helper and bar |
| `jawnos-session` | run from `sway.conf`'s `exec` | starts the sound server, then jawn (and the BLE bridge), waits for the port, and opens the view |
| `jawnos-audio` | run by `jawnos-session` | starts PipeWire, pipewire-pulse and WirePlumber when the session has not, and says so plainly when the view would have no audio |
| `../jawnos-shell` | run from `sway.conf`'s `exec` | the JawnOS session bar (launcher, focused app, native window list, today's app time, clock, optional now-playing, native notification cards) |
| `../jawnos_desktop/shell.py` | imported by `jawnos-shell` | the bar and notification-card implementation |
| `../jawnos-wallpaper` | run from `sway.conf`'s `exec` | keeps swaybg on Sway, and feeds the JawnOS compositor's background layer, on the JawnOS Display pick (including shuffle and theme changes) |
| `../jawnos_desktop/wallpaper.py` | imported by `jawnos-wallpaper` | the wallpaper helper's implementation |
| `../jawnos-idle` | run from `sway.conf`'s `exec` (and the compositor services) | keeps swayidle in step with Power's idle policy: on Sway with swaylock and swaymsg, on the JawnOS compositor with jawnos-lock and jawnos-compositor-ctl |
| `../jawnos-lock` | run by `jawnos-idle` / before-sleep | the padlock session lock screen for the JawnOS compositor; locks this screen by default (`--scope all` locks the whole house) and unlocks when a paired phone or laptop confirms its fingerprint |
| `../jawnos-compositor-ctl` | run by `jawnos-idle` | turns the compositor outputs off/on (`dpms off|on`) for the idle policy |
| `../mkosi/mkosi.extra/usr/local/bin/jawnos-display` | `/usr/local/bin/jawnos-display` | brings up monitors with no working mode per session (`--once`/`--list`/`--cycle`/`--watch`) and sets the focused compositor output's scale with `--scale S`; `--output NAME` targets a named output for `--scale` or `--cycle` |
| `jawnos-portals.conf` | `/usr/share/xdg-desktop-portal/jawnos-portals.conf` | routes xdg-desktop-portal ScreenCast and Screenshot to `xdg-desktop-portal-wlr` on the JawnOS compositor (the compositor exposes wlr-screencopy and export-dmabuf) |

Adjust the `~/jawnos` paths in `sway.conf` to wherever the tree lives on the box.

The JawnOS compositor session uses the same helpers with its own lock surface
(`desktop/compositor/lock_ui.c`, built by `desktop/compositor/build-lock.sh`
into `jawnos-lock-ui`). The session wrapper exports one
`JAWNOS_COMPOSITOR_SOCKET` (default `$XDG_RUNTIME_DIR/jawnos-compositor.sock`)
and the services script passes it to systemd --user, so every helper and unit
uses the same compositor socket. See `docs/jawnos-compositor-handoff.md` for the build,
IPC and session-lock contracts.

## The session bar (`jawnos-shell`)

`sway.conf` starts the bar. It is a Qt panel in the
wlr-layer-shell `top` layer with an exclusive zone, so tiled windows stop at its
lower edge instead of sliding under it. Left to right:

- **Jawn** — runs `fuzzel`; if fuzzel is not installed it opens a Qt command
  entry instead.
- **No Sway workspace buttons** — JawnOS's own desks are the workspaces. The
  page's desk switcher is the only workspace UI; each JawnOS desk keeps an
  internal Sway workspace so native windows stay on the desk they were opened
  on.
- **Focused app** — icon and name from Sway's tree (`app_id`, else the X11
  class), refreshed on Sway window and workspace events.
- **Today's app time** — the manager's `/manager/usage/summary` total for today,
  refreshed every 60 s and shown with `usage.format_duration` (`Today 1h 05m`).
  It shows `Today —` when the manager is not answering.
- **Now playing** — `playerctl` metadata while a track is playing; the line is
  absent when playerctl or a player is missing.
- **Clock and date**.

All slow work (the Sway event subscription, the periodic Sway read, the manager
request and playerctl) runs on daemon threads and hands results to Qt through
queued signals, so the bar never blocks its main loop and never busy-waits.
`swaymsg`, `playerctl` and the manager are each optional: a missing tool
removes its widget or leaves it empty, and the bar keeps running. `swayidle` is
not used by the bar itself; it is the optional session idle/lock timer.

If the `libLayerShellQtInterface` library is absent the bar falls back to an
undecorated window (a dock on X11) and logs the reason. On Wayland that fallback
cannot reserve screen space, so Sway will simply tile it; the fix is the
`layer-shell-qt` package, not a config change:

```sh
sudo pacman -S layer-shell-qt
```

The mkosi image's package list (`desktop/mkosi/mkosi.conf`) already carries
**`layer-shell-qt`**. Add **`playerctl`** there if now-playing is wanted;
`swayidle` and `swaylock` are installed by `bootstrap.sh` and the mkosi image
and owned by `jawnos-idle` (see above), which keeps swayidle in step with
Power's idle policy from the `sway.conf` exec line.

**The manager is no longer fullscreen.** `sway.conf` used to carry
`for_window [app_id="^(jawnos|jawnos-desktop)$"] fullscreen enable`, which made the
manager pretend to be the whole desktop. It is now an ordinary tiled window;
the bar owns the screen edge. A floating resize rule is documented in
`sway.conf` but commented out, because tiled is the intended default.

One caveat: the desktop app also remembers its own fullscreen/maximized state in
`~/.config/jawnos/desktop.json`. If `fullscreen` is `true` there (F11 was used),
the app will still request fullscreen on launch; press F11 to leave it. Removing
the Sway rule only stops the compositor forcing fullscreen.

Log in and start Sway:

```sh
sway -c ~/.config/sway/config
# or from a TTY:  exec sway   (with ~/.config/sway/config in place)
```

For a true kiosk (no TTY, auto-login into Sway), add `greetd` with an
auto-login `sway` session — but get the session working first.

## Getting it onto the box (bootable USB)

Two routes; both use everything above.

### A. Install to disk, then bootstrap (recommended)

JawnOS keeps state — a `config.json` and an encrypted SQLite database — so a
read-only live system forgets it all on reboot. For a real test box, install:

1. Write the **stock Arch ISO** to a USB and boot it (UEFI; Secure Boot off):

   ```sh
   sudo dd if=archlinux-*.iso of=/dev/sdX bs=4M status=progress oflag=sync
   ```

2. Install Arch to the disk (`archinstall`, or the manual guide). No desktop
   profile needed — this repo provides the session.
3. Reboot, log in, get this repo onto the box, then:

   ```sh
   ./desktop/wayland/bootstrap.sh
   ```

4. `./jawn` once to create the config + database (the first-run wizard), then
   `exec sway`.

`bootstrap.sh` installs the graphics/session packages, the app's and server's
deps, Zed, the app itself, and the sway config. It touches nothing about
the disk layout, the bootloader, or auto-login.

### B. A custom live ISO (archiso)

To boot straight from the flash drive, build an archiso profile. Do **not**
write one from scratch — start from the releng profile archiso ships and add to
it:

```sh
sudo pacman -S archiso
cp -r /usr/share/archiso/configs/releng ~/jawnos-iso
# 1. append the packages listed under "Packages" above to packages.x86_64
# 2. copy an overlay into airootfs/: this repo's sway config and the
#    session script, plus a ~/.bash_profile that execs sway on tty1
# 3. autologin: airootfs/etc/systemd/system/getty@tty1.service.d/autologin.conf
sudo mkarchiso -v -w ~/jawnos-work -o ~/out ~/jawnos-iso
```

Caveats specific to JawnOS:

- The live root is a **read-only squashfs with a RAM overlay**, so jawn's
  database is lost on reboot. Add a partition labelled **`persistent`** on the
  USB for a surviving overlay, or bake a `config.json` + database into
  `airootfs/`.
- With no baked-in config, the first run still needs the setup wizard — so a
  live ISO is best for a **demo of the shell**, not a daily driver.
- Size: Qt WebEngine + Zed put it around **2–4 GB**.

### Either way

- **Secure Boot off** (or sign the kernel), UEFI boot, and confirm the NIC works
  before relying on a network install.
- Write the USB with `dd` (above) or balenaEtcher.
- On that HP, install `intel-media-driver` (iHD), not `libva-intel-driver`.

## What is still open

1. **JawnOS's own bar** is now `desktop/jawnos-shell` (see above): a Qt
   layer-shell panel with the launcher, focused app, native window list, today's
   app time and clock. It is native chrome, not the DOM; the window list has
   also been brought into the HTML taskbar through the desktop bridge.
2. **JawnOS's DOM taskbar for native apps.** A small helper subscribes to
   `zwlr_foreign_toplevel_management` (the client list, titles, activation) and
   relays it to JawnOS over a websocket, so the HTML taskbar can render Zed and
   activate it. This is the piece that turns "JawnOS + a window manager" into
   "JawnOS as the desktop environment".
3. **Input injection** (the teletype): the deck's control channel is wss; on
   Wayland install `dotool` (AUR) for the full pointer + keyboard path, or
   `ydotool` (with `ydotoold`) for pointer + typing, or `wtype` for typing and
   keys only. The manager logs the chosen backend and screen size at startup;
   force one with the `teletype: input_backend` setting or
   `JAWNOS_INPUT_BACKEND`, and set `teletype: screen_size` ("1920x1080") when no
   compositor query answers.

Two protocols to remember: `wlr-layer-shell` and `zwlr-foreign-toplevel-management`
are **wlroots** extensions — Sway, Hyprland and labwc expose them; **GNOME and
KDE do not**. Picking Sway commits you to that family, which is exactly what
makes this approach work.
