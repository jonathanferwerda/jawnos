---
name: desktop-webui-diagnostics
description: Diagnose the running jawnos-desktop Manager page (Qt WebEngine) with structured page facts — the webui live snapshot, a Qt WebEngine DevTools port, or the Qt probe — instead of screenshots and Vision.
---

# Desktop WebUI diagnostics (no screenshots)

Use this when the question is why the **jawnos-desktop** WebUI (Qt WebEngine: the manager,
Browse and the session bar) is doing something. Get facts from the real page first; a
screenshot and Vision are the last resort.

## 1. Real live page, structured facts (no setup)

- Coding agent, Guard/Off: `webui` with `"mode":"dom"` sends the `webuiDom` console command to
  the connected pages (`public/js/universal/10_webui_dom.js`); it answers fast with the page's
  shape (title, URL, readyState, surface, landmarks, open windows/apps, element counts, DOM
  nodes, console errors, visible text) plus optional one literal CSS `"selector"` query and
  one visible-text `"text"` search. No sample window, no JavaScript evaluation, no screenshot.
- `webui` with `"mode":"live"` sends the `webuiDiag` console command to the connected pages
  (`public/js/universal/09_webui_diag.js`); the answer is read from
  `~/.president/webui_diag`.
- Live returns data from the person's actual profile and current session: surface, hardware,
  open windows and their apps, live/pending timers and callbacks, frame pacing (window and
  rolling 3-minute history), every `<video>` (buffer ahead, dropped/corrupted frames, drift,
  stalls), console ring, resources, JS heap, DOM nodes, localStorage/sessionStorage, IndexedDB,
  Service Workers, Cache Storage, cookie names and storage estimate.
- Use `dom` for "is X on the page / which window is open / what does it say / does it contain
  Y"; use `live` for jitter/playback, frame pacing, timer and storage symptoms. Neither
  evaluates arbitrary JavaScript; the DevTools path below is for that.
- Limits: needs a connected page (desktop app or browser tab); Guard/Off only.
- Reference: `docs/AGENTS-web.md` ("Coding-agent diagnostics").

## 2. Real live page, arbitrary DOM/console/JS: Qt WebEngine DevTools (CDP)

Qt WebEngine exposes Chromium DevTools on a port when `QTWEBENGINE_REMOTE_DEBUGGING=<port>`
is in the environment. The desktop shell copies every key from `~/.config/jawnos/qt.env`
into the environment before Qt WebEngine initialises (`desktop/jawnos_desktop/gpu.py`,
`prepare_env`), so a line in that file is enough:

```sh
# once, on the machine showing the desktop app:
printf '%s\n' 'QTWEBENGINE_REMOTE_DEBUGGING=9222' >> ~/.config/jawnos/qt.env
# then restart jawnos-desktop (not ./jawn)
curl -s http://127.0.0.1:9222/json/list
```

- Probe the live page read-only:
  `node scripts/desktop_webui_probe.js 9222` (`--json` for machine output).
  The node needs a global WebSocket (Node 22+; Node 20 with
  `--experimental-websocket`; the local `~/.local/opt/node/bin/node` works).
  It prints title/URL/readyState, node count, `#start_menu_toggle`, `window.JawnDesktop` and the
  page bridge marker, visibility, visible text, the page's `webuiDiag` console ring, the last
  frame-history bucket, storage/IndexedDB/Service Worker/cache summary, `<video>` elements,
  and any console/network events seen during attach.
- Ask one JS question with `--expr`, e.g.
  `node scripts/desktop_webui_probe.js 9222 --expr "document.querySelectorAll('.window').length"`.
  The script never takes a picture unless `--screenshot FILE` is passed.
- Remove the `qt.env` line (or restart the app without it) when the diagnosis is done, so the
  debug port is not left open.
- Read-only diagnostics: do not use the port to write app state or click through flows; writes
  go through the app's own routes. Never open an appointment or centre view just to look.

## 3. Real Qt engine, no running app (fresh profile)

- `qa/ui/webkit_probe.py` loads a URL in Qt WebEngine (PySide6) under Xvfb and returns JSON:
  title, url, `hasMenu`, nodes, unlabeled controls, overflow, the budget-light click test and
  errors (`qa/ui/NOTES.md`). Same engine as the desktop, fresh profile — not the person's
  current page or storage.
- `qa/ui/frames.py` measures real Qt WebEngine frame pacing (`--url`, `--scenario`).
- The ticket URL for opening the manager is in `.shots/ticket.txt`; it mints `president` and
  redirects to `/manager` on `working_port` (`config.json`), curl `-k`.

## 4. Headless Chromium (automated checks only)

- `webui` mode `probe` / `scripts/webui_probe.js` runs headless Chromium: useful for DOM,
  route and console errors, but it is a different build and flags from Qt WebEngine and does
  not prove the desktop engine (`docs/AGENTS-web.md`). Its screenshot is unnecessary when the
  structured fields answer.

## 5. Screenshots are the fallback

- `screen` (import/scrot/grim → WebP → Vision + OCR) is for visual-only problems: blank or
  broken paint, overlap/clipping, a dialog, a wrong image. Ask the DOM/console/probe first;
  use Vision only for what the structured fields cannot show.

## Check the access paths on this machine

- `python3 -c 'import PySide6.QtWebEngineWidgets'` and `command -v xvfb-run` for the Qt probe.
- `curl -s http://127.0.0.1:9222/json/list` for a desktop launched with the debug port.
- `node scripts/desktop_webui_probe.js --selftest` checks the probe's argument parsing, target
  selection and report formatting without a live app.
