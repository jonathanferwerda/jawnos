---
name: web-interface
description: Verify JawnOS web UI changes in the real desktop view (Qt WebEngine), log in through the ticket URL, and use the Alt+Shift+L label overlay and Help topics when checking a page.
---

# Web interface

- Test in the real desktop view: **Qt WebEngine (Chromium)**; headless Chromium is for automated
  checks only and does not prove it. `docs/AGENTS-web.md`.
- Ticket login `https://127.0.0.1:3000/box_office/<uuid>?s=<token>` (`.shots/ticket.txt`) mints
  `president` and redirects to `/manager` on `working_port` (`config.json`). curl `-k`.
- **Alt+Shift+L** (Help → Labels) names every control; a label opens its Help topic while the page
  works underneath. `docs/KEYBOARD-SHORTCUTS.md`.
- Diagnosing the running desktop page with structured facts (webui live snapshot, Qt WebEngine
  DevTools port, Qt probe) instead of screenshots: `desktop-webui-diagnostics`.
