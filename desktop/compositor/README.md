# jawnos-compositor

The JawnOS Wayland compositor: JawnOS owns the session, the window manager and
the scene, instead of running as a client under Sway.

This is the first slice:

- `wm.c` / `wm.h` — the pure window-manager model: the JawnOS page fills the
  usable area, native windows float by default, desks, focus/stack order,
  hit testing, fullscreen/floating restore and the usable area left by the
  session bar.
- `main.c` — wlroots 0.20 glue: one seat, outputs, xdg-shell toplevels,
  layer-shell (the `jawnos-shell` bar), clipboard/data-device, cursor and
  keyboard bindings, scene graph rendering.
- `wm_test.c` — unit tests for the policy model, compiled without wlroots.
- `build.sh` — compiles `main.c` + `wm.c` into `build/jawnos-compositor`.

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
Super+1..9 switches desk, Super+Shift+E exits.

## Next slices

- Start the session from `jawnos-session`: launch `jawnos-desktop`,
  `jawnos-shell`, `jawnos-usage` and the native app catalogue under this
  compositor.
- Add the window IPC/Guide API (list, focus, move, stack, per-window snapshot).
- Window chrome and animations from the JawnOS theme; per-window surfaces or
  compositor quads so native apps interleave with the page windows.
