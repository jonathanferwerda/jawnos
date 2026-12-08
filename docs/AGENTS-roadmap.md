# Deferred operational items

> **Entry point:** `docs/roadmap.md` — direction, this season's three steps, and the measured
> targets. This file is only the deferred operational list.

Moved out of `AGENTS.md` (a per-task reference, not an every-request map).

## Next up (deferred)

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
  reach. What remains is P6's outside-the-house check and P7's rate limiting. Two constraints:
  the embedded devices are hardwired to a **LAN** manager (`198.51.100.3` in the Pico 2 W,
  `192.0.2.3:45547` on the ESP32s), so firmware is **compiled on the KS-5 and staged/uploaded on
  the laptop** (USB flashing may also happen from the table); and the wildcard renews on the
  `house` container (`jawnos-tls.timer`, expires 2027-02-01). The VPS's mail stack is not a mail
  server — IMAP/SMTP go straight to Gmail; rspamd and valkey are unreferenced. The switch's coturn
  relay, LiveKit SFU and nightly off-box backups are live; rate limiting remains. Its runbook is
  `docs/junderground-vps.md`. Phases, measured baseline and open questions:
  `docs/infrastructure-roadmap.md`.
