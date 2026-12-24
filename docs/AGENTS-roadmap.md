# Deferred operational items

> **Entry point:** `docs/roadmap.md` — direction, this season's three steps, and the measured
> targets. This file is only the deferred operational list.

Moved out of `AGENTS.md` (a per-task reference, not an every-request map).

## Next up (deferred)

> **Triage 2026-12-23:** the three items below were re-checked against the live claim board and remain open with no active claim or worktree. The board is the live authority — run `perl scripts/agent_claim.pl list` before starting; this is a point-in-time review, not a claim reservation.

- **House key — operational finish (no code left)**: Phase 2 shipped in v0.1.940–v0.1.959. The
  password is login-only (a bootstrap session never resolves the data key), `K_house` is wrapped to
  each device's key, and recovery is the paper code or 3-of-5 Shamir shares — there is no
  password-sealed copy of the key in the database. Two operational items remain (`docs/house-key-phase2.md`,
  "What remains"): run the lost-key drill on a physical spare machine with three shares the person
  actually holds, and resolve the two keyless Desktop window rows (bridge them or remove them).
- **Dev box offload — in progress; the VPS is retained**: the `dev` LXC carries the suite and the
  build tools, and the exit node moved with them. **Headscale moved too** (2026-11-02) and, since
  2026-11-13, is served at `headscale.jonferwerda.com`, a separate apex, not a bare IP (Tailscale
  validates the control certificate). **The VPS stays**: it hosts the junderground switch
  (`junderground.service`, v0.1.13; the LiveKit SFU adapter is v0.1.15) and owns `thejunderground.com`; it is no longer retired. The
  KS-5 runs `headscale`, `house` and `dev` as containers, with off-box, rehearsed backups as the
  house's insurance. The **64 GB** KS-5 is in place (installed 2026-11-02; the only size offered
  in Beauharnois); the SYS-1 was costed and rejected (more expensive at equal memory, and the
  extra cores buy seconds). The P5 cutover is **done** (2026-11-02; the control URL moved on
  2026-11-13) with `/var/lib/headscale/` copied and every node re-pointed while devices were in
  reach. What remains is P6's outside-the-house check; P7's rate limiting shipped 2026-12-24 (edge UFW `limit 443/tcp` plus the app-layer per-IP plug, junderground `92dffcc`). Two constraints:
  the embedded devices are hardwired to a **LAN** manager (`198.51.100.3` in the Pico 2 W,
  `192.0.2.3:45547` on the ESP32s), so firmware is **compiled on the KS-5 and staged/uploaded on
  the laptop** (USB flashing may also happen from the table); and the wildcard renews on the
  `house` container (`jawnos-tls.timer`, expires 2027-02-01). The VPS's mail stack is not a mail
  server — IMAP/SMTP go straight to Gmail; rspamd and valkey are unreferenced. The switch's coturn
  relay, LiveKit SFU and nightly off-box backups are live; rate limiting shipped 2026-12-24 (junderground `92dffcc`: UFW edge limit + app-layer plug). Its runbook is
  `docs/junderground-vps.md`. Phases, measured baseline and open questions:
  `docs/infrastructure-roadmap.md`.
- **Web UI CSP hardening — phase 3 left**: the policy is a real one, not a placeholder
  (`lib/JawnOS.pm` `content_security_policy`). Phase 1 moved the templates' inline `on*=`
  handlers into `public/js/manager/handlers.js` (one delegated click/change/input/keydown, a
  capture-phase `error`); phase 2 extended that to markup built outside `templates/` — the
  server's window icon (`main_icon_maker`, now `data-jw-action` instead of `onclick`), the
  store's customer name, and the selectors that used to look for `[onclick]`. The same change
  strips `data-jw-*` from cloned icons (a taskbar tile must not toggle its window twice) and
  from rendered Word documents (untrusted markup must not drive a delegated action).
  `t/2022-inline-handlers.t` fails on a new inline handler in a template, a JS string or a
  Perl helper, and `t/127` pins the icon's action. Phase 3 is **enforced**: `perl/hooks.pl`
  keeps one nonce per session in `subs::csp_nonce` (a fragment is its own response and its
  scripts run under the page that inserts it, so a fresh value per response could never
  match), all 79 executable inline `<script>` blocks and the window maker's own script name
  it, and `JawnOS::content_security_policy` returns `script-src 'self' 'nonce-…'
  'unsafe-eval' blob:` with no `'unsafe-inline'`. The report-only header is gone; the policy
  ran report-only first and was quiet on the desk (Music window restored), the gate, the
  store and twelve app windows on 2026-12-17. `'strict-dynamic'` is deliberately not used:
  `'self'` still admits the same-origin external scripts and the blob worker, only inline
  script needs the nonce, and a route that renders untrusted HTML cannot inherit a nonce it
  did not ask for. The phone Qt pass and the overlay/worker templates are the
  remaining verification. Out of
  scope: `style-src 'unsafe-inline'` (2,124 `style=` attributes, 111 `<style>` blocks) and
  `'unsafe-eval'` (Cesium).
