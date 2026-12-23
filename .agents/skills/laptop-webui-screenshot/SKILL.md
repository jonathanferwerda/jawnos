---
name: laptop-webui-screenshot
description: Capture the JawnOS desktop WebUI on the laptop over ssh with the Qt DevTools probe or the X display, bring the screenshot back, and show it without reopening app views.
---

# Laptop WebUI screenshot

Use when the person asks for a screenshot of the JawnOS WebUI on the laptop (or another
remote X11 desktop). The agent shell is usually headless (`XDG_SESSION_TYPE=tty`, no
`DISPLAY`), so the display environment comes from the running desktop process. Reach the
laptop through the `remote-machine` skill (`perl scripts/remote_machine.pl ssh laptop ...`),
which resolves its current address from `remote_machines` by signatorial.

## Steps

1. Find the desktop process and its display (the ssh shell has no `DISPLAY`).
   ```sh
   perl scripts/remote_machine.pl ssh laptop 'PID=$(pgrep -f "python3.*jawnos-desktop" | head -1); echo "$PID"; tr "\0" "\n" < /proc/$PID/environ | grep -E "^(DISPLAY|XAUTHORITY|XDG_RUNTIME_DIR|XDG_SESSION_TYPE)="'
   ```
   On the laptop (`vivotop`): `XDG_SESSION_TYPE=x11`, `DISPLAY=:0.0`,
   `XAUTHORITY=/home/jawn/.Xauthority`. The resolver picks the current address (user
   `jawn`, port 8022, key auth). Never assume a login shell has the display.
2. Prefer the real Qt WebEngine page over the X display. Check the DevTools port:
   ```sh
   perl scripts/remote_machine.pl ssh laptop 'cat ~/.config/jawnos/qt.env 2>/dev/null; ss -ltn | grep 9222; curl -s --max-time 3 http://127.0.0.1:9222/json/list'
   ```
   The desktop shell copies every key in `~/.config/jawnos/qt.env` into the environment
   before Qt WebEngine initialises; `QTWEBENGINE_REMOTE_DEBUGGING=9222` there (then
   restart `jawnos-desktop`, not `./jawn`) exposes the live page. If you add the line,
   remove it or restart without it when the task ends so a debug port is not left open.
   The probe works read-only against `http://127.0.0.1:9222/json/list`.
3. Capture the page read-only with the Qt probe (the real page, not headless Chromium):
   ```sh
   perl scripts/remote_machine.pl ssh laptop 'node ~/jawnos/scripts/desktop_webui_probe.js 9222 --screenshot /tmp/jawnos-webui-page.png'
   ```
   `--screenshot` is opt-in; without it the probe prints title/URL/nodes/visible text,
   the console ring, storage and videos. Node needs a global `WebSocket` (Node 22+, or
   `~/.local/opt/node/bin/node`). The PNG is the page viewport in CSS pixels (for
   example 1920x1015).
   For a display capture when DevTools is unavailable or the frame matters:
   ```sh
   perl scripts/remote_machine.pl ssh laptop 'DISPLAY=:0.0 XAUTHORITY=/home/jawn/.Xauthority import -window root /tmp/jawnos-xscreen.png'
   ```
   `import` is ImageMagick's X capture. A whole-display shot can show the editor
   instead of the WebUI, so name which picture is which.
4. Copy the image back and make a viewable copy. `.shots/` is gitignored; screenshots
   are artifacts, not source writes:
   ```sh
   TARGET=$(perl scripts/remote_machine.pl resolve laptop --print target)
   PORT=$(perl scripts/remote_machine.pl resolve laptop --print port)
   scp -q -P "$PORT" "$TARGET:/tmp/jawnos-webui-page.png" .shots/laptop-webui-page.png
   convert .shots/laptop-webui-page.png -resize '1024x1024>' -quality 82 .shots/laptop-webui-page.webp
   ```
   Show it with markdown image syntax using the workspace path, for example
   `![webui](.shots/laptop-webui-page.webp)` or its absolute path.
5. Read-only rules: never click through the page or open an appointment/centre view to
   take a picture; attach, evaluate read-only expressions, and capture. Do not start
   `./jawn`, restart the manager, or leave a detached process.

## Pitfalls

- The page changes under you: a window can close between two probes. Capture the
  screenshot and any DOM query in the same probe call, and re-check the page text/nodes
  before quoting it.
- A non-login ssh shell on the laptop reports no `DISPLAY`; always read it from the
  desktop process's `/proc/<pid>/environ`.
- If a JS expression has to cross ssh, base64 it for `--expr` (see
  `webui-asset-border-diagnostics`) instead of fighting backslashes and quotes.
