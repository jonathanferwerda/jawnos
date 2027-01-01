# Infrastructure roadmap — dev box, tailnet and the cloud server

> **Entry point:** `docs/roadmap.md`. This is the live record of the hub/dev-box/tailnet move; it
> is off the current season's critical path. Read it when that move is the task.

**Status:** in progress — the hub move is live on ks5, and the VPS stays: it hosts the junderground
switch and owns the `thejunderground.com` apex (P7). The switch's coturn relay, LiveKit SFU and
nightly off-box backups are live; what remains is rate limiting. The VPS was re-verified
2026-11-13.
**Started:** 2026-11-02 · **Baseline measured** 2026-11-02; the VPS re-checked 2026-11-13.
**Related:** `AGENTS.md` (run/restart, the database-is-per-device rule, the mesh rules),
`docs/AGENTS-restart.md`, `docs/AGENTS-firmware.md`, `t/README.md` (what the suite touches),
`docs/roadmap-handoff.md` (the multi-user/tenancy plan; this document is the metal)

The plan for taking the programming and test load off the laptop and onto a dedicated server, with
the tailnet control plane moving to that server too, and the VPS kept as the public host for the
junderground switch. Compare `docs/migration-roadmap.md`, which is about the stack, not the metal.

---

## 1. Charter

> Move the work that needs cores to a box with cores; move the public names with it; leave the
> house's data and the LAN devices where they are.

What this buys, in order:

1. **A test suite that does not make the laptop unusable.** Eight forked Perl children pin two
   P-cores and spill eight threads of work onto E-cores; the editor is scheduled around them.
2. **A cloud server with one job.** It used to run the tailnet control plane, the house's always-on
   JawnOS server, the public hub, DNS and a mail stack on 2 vCPU; those moved, and the switch is
   what remains.
3. **One place to run builds** (Gradle, PlatformIO, the suite) with 64 GB and NVMe.
4. **The VPS narrowed, not retired** — it hosts the junderground switch and owns the apex, rather
   than running the control plane, the house server and the hub.

---

## 2. Verified baseline — 2026-11-02 (VPS re-verified 2026-11-13)

Measured, not assumed. Re-measure before acting; this section goes stale.

### The house, as it is

| Host | What it is | What it runs |
|---|---|---|
| **laptop** | ASUS Vivobook X1504ZA, i5-1235U (2P+8E), 15.6 GB, Manjaro | the editor, the agents, its own JawnOS, **the LAN manager the devices talk to** |
| **table** | Manjaro, 4 cores, 7.6 GB, 239 GB root (74% used) | its own JawnOS, GTK desktop |
| **cloud** | OVH VPS, Debian 13, **2 vCPU, 3.7 GB, 40 GB** | the **junderground switch** and the public apex; its Headscale and its own JawnOS server are stopped (state kept for rollback) |
| **ks5** | Kimsufi, Proxmox VE 9.2.25, **4c/8t, 64 GB, 2×450 GB NVMe** | the host + `tailscaled`; `dev` (100), `house` (101, the JawnOS server + hub) and `headscale` (102) on `vmbr1` |
| **tablet** | Android | tailnet client only |
| **phone** | Android | tailnet client — registered 2026-11-02, `192.0.2.9` |

Headscale lists `table`, `cloud`, `laptop`, `tablet`, `phone` and (since 2026-11-02) `ks5`.

### The laptop (the client)

- 15.6 GB RAM. 8 GB soldered plus one SODIMM, already at 8+8 — 16 GB is ASUS's ceiling for this
  model. **There is no RAM upgrade path.**
- At rest with Zed and a few agents: load 2.9 (1 min) / 5.8 (15 min), ~16% of the machine.
  Zed + `perlnavigator` + `gitstatusd` ≈ 0.9 core / 2.7 GB; Chromium + WebKit ≈ 0.8 core / 3.0 GB;
  the JawnOS server (34 `President.pl` processes) ≈ 0.2 core / 4.1 GB.
- Thermals: 65–68 °C package, fan 4700 RPM, trip point 100 °C. **No throttling observed.**
  On HWP the Performance plan now keeps `governor = powersave`, sets
  `energy_performance_preference = performance` and enables intel_pstate's
  `hwp_dynamic_boost` for short bursts, with turbo on and PL1 39 W. The legacy
  `performance` governor was re-measured on 2026-12-06: it cut VAAPI decode from ~430 to
  ~85 fps, while `powersave` + EPP `performance` stayed at ~400 fps. The heat is a
  power-policy consequence, not a load one. A 2026-12-06 probe found the cap is the
  firmware's power/thermal tuning (45 W is the shipped adapter, so the charger is not it):
  `asus-armoury` exposes no power-limit attributes and the pack sits at ~2.2 GHz all-core.
  The RAPL package limit (PL1/PL2) is unlocked, though: raising it 39 -> 55 W measured ~18%
  faster single-thread (fixed work, best of 3), so the Power app has an opt-in per-source
  Raise the CPU power limit switch that restores the captured OEM pair when off. It is
  above ASUS's 39 W chassis tuning, so it is off by default. No thermal throttle:
  65–71 °C, fan 4700 RPM.
- The suite: 149 test files, ~12–20 s at 8 jobs. `t/README.md` is explicit that **nothing in `t/`
  writes to the live database, the repo, or a fixed port** — every test gets a temp sandbox.

### KS-5 — installed 2026-11-02 (reinstalled with ZFS root the same day)

Measured after the install and two reboot drills:

- Proxmox VE **9.2.25** (Debian 13, kernel 7.0.14-26-pve), hostname `ks5`.
- Intel Xeon E3-1270 v6: 4 cores / 8 threads; **64 GB** DDR4 ECC; 2 × 450 GB NVMe.
- Public **203.0.113.10** (gateway `.254`), tailnet **192.0.2.11**, SSH **8022**.
- **ZFS root**: `rpool` is a mirror of `nvme0n1p3` + `nvme1n1p3`, with `rpool/zd0` (80 GiB) on `/`
  and `root=ZFS=rpool/zd0`. A second mirror `data` uses the rest of both disks (~326 GiB) for
  `/var/lib/vz`. `/boot` (ext4) and `/boot/efi` (vfat) stay on md RAID1; swap is 2 × 1 GiB.
- ZFS ARC capped at **12 GB** (`/etc/modprobe.d/zfs.conf`); a baseline snapshot
  **`rpool/zd0@install-2026-11-02`** exists.
- The template created `data` with **`cachefile=none`**, so the first boot could not import it
  before `/var/lib/vz` mounted (systemd retried and succeeded ~12 s later). Fixed with
  `zpool set cachefile=/etc/zfs/zpool.cache data` and an initramfs rebuild; the mount now succeeds
  on the first try and `systemctl --failed` is clean.
- The `data` pool root also had **`mountpoint=none`**, so a container's ZFS subvol could not be
  mounted and `pct create` failed. `zfs set mountpoint=/data data` fixed it; `local-zfs` creates
  containers normally from there.
- The OVH template wrote **no `storage.cfg`**: `local` (dir on `/var/lib/vz`) was the only storage,
  so containers had no snapshot target. A **`local-zfs`** zfspool was added on `data` for
  `images,rootdir`; `local` keeps ISO/template/backup.
- Hardening in place: SSH is **`admin`** (UID 1000, `sudo` group, NOPASSWD) — keys only
  (`PasswordAuthentication no`), root login disabled, and **8022 restricted to the tailnet
  and the container bridge (`192.0.2.0/24`)**; unattended upgrades on, `console=ttyS0` in the cmdline,
  and **8006 accepts only `192.0.2.0/24`**. Details and the external port table: "External
  exposure" below.
- **Headscale (P5)** runs in CT **102** (`192.0.2.30`), v0.29.5, with the VPS's state. DNAT
  forwards **443/tcp** and **3478/udp** to it; an OUTPUT rule is needed too, because the host's own
  traffic to its public IP does not traverse PREROUTING.
- **Host snapshots work** (`zfs snapshot rpool/zd0@…`), but a rollback needs rescue or the
  initramfs because `/` is mounted. Guest snapshots come from `local-zfs`.
- Unmanaged: **no IPMI/KVM console**; **OVH rescue mode is the break-glass path** (hardware
  replacement otherwise).

### External exposure (verified 2026-11-11 from the VPS)

Re-measured from `cloud` against the ks5 public address.

- **Root login is disabled.** The drop-in `/etc/ssh/sshd_config.d/10-jawnos-hardening.conf` sets
  `PermitRootLogin no`, `AllowUsers admin`, `MaxAuthTries 3` and `LoginGraceTime 20`; the one login
  is `admin` (UID 1000, `sudo` group, NOPASSWD).
- **The PVE host firewall accepts 8022 only from the tailnet and the container bridge (`192.0.2.0/24`)** and DROPs
  the rest on both IPv4 and IPv6; 8022 was closed from the VPS on both.
- **fail2ban is installed and active:** the `[sshd]` jail watches port 8022 (systemd backend,
  `maxretry 3`, `findtime 10m`, `bantime 1h`) and ignores the tailnet and the container bridge.
- **Host input is default-deny since 2026-11-11.** A final `IN DROP` in
  `/etc/pve/nodes/ks5/host.fw` closes host input by default; explicit `IN ACCEPT` rules keep
  `udp/41641` (tailscale direct) and `icmp`/`ipv6-icmp` open. The datacenter policy stays
  `policy_in: ACCEPT`, so guest FORWARD traffic (the three containers) is unaffected. Verified
  after apply: tailnet SSH (`192.0.2.11:8022`) and LAN SSH (`192.0.2.1:8022`) still work, `dev`
  still egresses as `203.0.113.10`, tailscale still reaches ks5 directly on 41641, and
  443/45545/45546/45550 stay public while 8022/8006 stay closed; ICMP echo still answers.
- **Deliberate consequence:** PVE's management-set rules (the set is `203.0.113.0/24`) now sit
  after the catch-all and are unreachable; no service they covered is used (no VMs; sshd is on
  8022; 8006 is tailnet-only). Rollback: `/root/host.fw.bak-default-deny-20261111`, then
  `systemctl restart pve-firewall`.

What still answers on the public address:

| Port | State | Destination |
|---|---|---|
| 443/tcp | public | `192.0.2.30` — Headscale (CT 102) |
| 45545/tcp, 45546/tcp | public | `192.0.2.20` — the hub (CT 101) |
| 45550/tcp | public | `192.0.2.20` — the hub's bell/alarm listener |
| 45551/tcp | not forwarded | — |
| 8006/tcp | tailnet only | the PVE host |
| 25, 111, 3128 | dropped | — |
| 41641/udp | public | the host's own `tailscaled` (direct path) |

The hub at `hub.jonathanferwerda.com` is the public manager face: `app_access=enforce`, and
`/manager` returns the Gate page.

### The cloud server (`cloud`, `vps-7c120a57`)

Re-verified 2026-11-13. The VPS is **not retired** (D12): it is the public host for the switch and
owns the `thejunderground.com` apex. Deploy, data and backup detail: `docs/junderground-vps.md`.

- **The switch** runs as **`junderground.service`**, active (running) and last restarted
  **2026-11-13 16:02 UTC** when the admin drop-in was installed; its data was first written
  **2026-11-11 04:44 UTC**. Code is `/opt/junderground` at **master `c68a4b2`, v0.1.13**, with the
  prod release in `_build/prod/rel`. It listens on `127.0.0.1:4100`.
- **Data** is `/var/lib/junderground` (owner `svc`): the six DETS tables — `admission`, `houses`,
  `lexicon`, `peers`, `rentals`, `rooms` — plus `server.key` (`0600`). A nightly off-box backup
  is live (P7).
- **Admin access** was wired 2026-11-13 through
  `/etc/systemd/system/junderground.service.d/admin.conf` (`JG_ADMIN_KEYS` set to a dedicated admin
  key, not the house crest; the private half is not recorded here). The house crest is not an admin
  key, so the house no longer auto-approves its own registration (P7).
- **Public state** at the 2026-11-13 check, from `/v1/meta`: version `0.1.13`, `houses: 1`,
  `admins: 1`, `requires_approval: true`, and `turn.urls: []`. TURN and the SFU media plane
  landed after it (P7). The house **"Jawn's Homebase"** (`jawn_s_homebase`) is registered and
  approved.
- **Caddy** terminates `:443`: `path /v1/*` proxies to `127.0.0.1:4100`, everything else serves the
  static placeholder from `/var/www/thejunderground`; `www.thejunderground.com` redirects to the
  apex. The Let's Encrypt certificate is Caddy-managed, issued **2026-11-11 04:18 UTC** and
  expiring **2027-02-09 04:18 UTC**.
- **DNS**: `thejunderground.com` → **198.51.100.10** (Cloudflare, DNS-only). The apex is no longer
  the tailnet control URL.
- **Headscale moved to ks5 (P5); the VPS instance is stopped with its state intact for rollback.**
  The live control URL is **`https://headscale.jonferwerda.com`** (note the spelling), served from
  ks5 at `203.0.113.10` with its own certificate. The old apex config was
  `server_url: https://thejunderground.com` with `base_domain: jonathanferwerda.com`; the state
  (`db.sqlite`, noise and DERP keys, TLS pair) remains on the VPS for rollback only.
- **The always-on JawnOS house server** (`jawnos.service`) is **stopped** on the VPS; the house
  server and public hub run on ks5 (P6). `:45545` is what other houses dial.
- **The exit node moved to ks5 (P4).** `cloud` no longer advertises one.
- **dnsmasq on `:53`** is a local `addn-hosts` resolver for `jawnferroda.com`, **not** public DNS.
  Public DNS is Cloudflare. **A mail stack that is not a mail server** (§6) is still present; SSH is
  on 8022.
- **Load** is no longer the 2-vCPU saturation measured in the 2026-11-02 baseline: the Perl house
  server is stopped and the switch is small (about 116 MB resident, 21 tasks). Re-measure before
  sizing anything.

**Elixir is running here.** The switch is the Elixir app: `beam.smp` under `junderground.service`,
version `0.1.13`.

---

## 3. Decisions

| # | Decision | State |
|---|---|---|
| D1 | **Proxmox VE** on the Kimsufi host, for snapshots and rollback on a box with no console | decided |
| D2 | Containers, not VMs, for the JawnOS instances — near-zero overhead, shares the kernel | decided |
| D3 | Networking: **host-level `tailscaled` + an advertised subnet route** for the containers | proposed (§7 P3) |
| D4 | The **exit node moves to the KS-5** (500 Mbit unmetered, not the control-plane host) | decided |
| D5 | **Headscale moves to the KS-5.** Chosen by the person 2026-11-02, replacing the earlier | decided |
| | "control plane stays on the VPS" plan. See the coupling cost below and the P5 mitigations. | |
| D6 | The laptop keeps `performance`; the fan noise is accepted. On HWP the plan uses `powersave` + EPP `performance`, not the legacy governor | decided by the person, 2026-11-02; EPP corrected 2026-12-06 |
| D7 | Any dev container gets a **fresh database** and stays **off the mesh** | decided — a rule |
| D8 | The house's always-on JawnOS server runs in its **own container**, separate from `dev` | decided |
| D9 | **The control plane gets its own name under the house wildcard** — | superseded — §4 |
| | `headscale.jonathanferwerda.com` — not a bare IP and not the apex. The hub is `hub.` under | |
| | the same wildcard. | |
| D10 | **64 GB of RAM, because it is the only configuration offered in Beauharnois.** 32 GB was the | decided |
| | preference on the measurements; the forced 64 GB buys page cache and headroom, not waste. | |
| D11 | **The VPS is retired** once the migration proves out; off-box, rehearsed backups replace it | superseded 2026-11-13 |
| | as the insurance. Superseded by D12. | |
| D12 | **The VPS stays.** It hosts the junderground switch and owns the `thejunderground.com` apex. | decided 2026-11-13 |
| | The switch needs a public host, and the apex is its public URL; the rest of the load moved. | |

**The cost of D5, stated plainly:** the tailnet's control plane now lives on the box that gets
snapshotted, rebuilt and rebooting. Mitigations, all in P5:

- Headscale runs on the **host** or in its own dedicated container — never in `dev`.
- A `dev` restart is a container restart, not a host reboot. Host reboots are a scheduled event.
- Existing tunnels survive a coordination outage (WireGuard keys and DERP paths are established);
  what breaks is new node joins, route changes and DNS refreshes.
- **House VPN replacement (2027-01-01, `docs/home-vpn-engine.md` §7, job 00001315):** the
  house VPN carries `j-vpn` frames over the signed Tunnel websocket relay as a VPN channel
  kind with direct UDP hole punching and the Tunnel relay as fallback (no DERP
  reimplementation); the roster (`remote_machines`) is the control plane instead of
  Headscale, `tailnet_ip` stays a legacy address until parity, and guests get no relay/DNS.
- **Do not leave the laptop pinned to the KS-5 exit node by default.** If the KS-5 is down, a
  pinned laptop has no internet. Use the exit node deliberately; the VPS no longer offers one (P4).

D1 is not a performance argument. Proxmox costs about 0.5–1% of a core and ~1 GB RAM on the KS-5;
its value is the snapshot you take before a network change on a machine you cannot walk over to,
and the second container that D8 needs. The "Proxmox is a drain" reputation is ZFS's default ARC
(50% of RAM — 32 GB here) and oversubscribing small machines.

**On ks5 the D1 promise holds**: root is `rpool/zd0`, so `zfs snapshot rpool/zd0@before-change`
exists (a baseline is already taken). A rollback still needs rescue or the initramfs, because `/`
is mounted; guest snapshots live on `local-zfs` (`data`).

---

## 4. Target topology and naming

- **KS-5** — cores, RAM and bandwidth, and the tailnet's names:
  - the **host** — `tailscaled`, the exit node, Proxmox;
  - **Headscale** — own container at `headscale.jonferwerda.com`, `:443` and DERP on `3478/udp`;
  - **`house`** — the always-on JawnOS server and public hub at `hub.jonathanferwerda.com`
    (`3000`, `45545`–`45550`);
  - **`dev`** — Zed remote, the suite, PlatformIO and Gradle builds.
- **VPS (`cloud`)** — stays (D12): the **junderground switch** on `thejunderground.com`, Caddy on
  `:443` proxying `/v1/*` to `127.0.0.1:4100`, and the apex DNS. No JawnOS house server, no
  Headscale, no exit node. Deploy, data and backup detail: `docs/junderground-vps.md`.
- **laptop / table / tablet** — clients, *and* the **LAN manager for the embedded devices**
  (§5). This does not move.

### Names and certificates

Three certificates now exist:

| Cert | Covers | Renewed by | Expires |
|---|---|---|---|
| `*.jonathanferwerda.com` | any subdomain — the house manager and hub today | **`jawnos-tls.timer` on the `house` container** (`scripts/tls_issue.pl --renew`) | 2027-02-01 |
| `thejunderground.com` | apex + `www` (the switch) | **Caddy on the VPS** (ACME HTTP-01; Caddy-managed pair) | 2027-02-09 |
| `headscale.jonferwerda.com` | the tailnet control plane | **`headscale-tls-renew.timer` on ks5** (certbot lineage `headscale-cutover`) | 2027-02-09 |

So the tailnet does **not** need the apex. Headscale's control URL is
`https://headscale.jonferwerda.com`, served from ks5 and renewed there by its own certbot lineage;
the apex belongs to the switch, served by Caddy on the VPS (P7).

**Where the wildcard is renewed (answered 2026-11-02).** On the **laptop**, not on either server.
`certbot-renew.timer` with `authenticator = dns-godaddy` renews `*.jonathanferwerda.com` into
`/etc/letsencrypt/live/jonathanferwerda.com-0001/`. The pair each machine serves
(`server/fullchain.pem` + `server/privkey.pem`) is **deployed, not issued** — the VPS holds the same
file, but nothing there renews it. The app's own path is `scripts/tls_issue.pl`, and since 2026-11-02
it runs from a **weekly user timer on the laptop** (`jawnos-tls.timer`, §12).
So the KS-5 is not self-sufficient until one of these is true:

- it runs `perl scripts/tls_issue.pl --renew` on a **weekly timer** (it writes `server/` itself), or
- the laptop's renewal copies the pair across and restarts the listener.

The first is better: the DNS credentials live in the `dns` settings app, sealed with the house key,
so they **ride the mesh** to the `house` container — the off-mesh `dev` container never gets them.
Hard date: **2027-01-31** (the wildcard was reissued on 2026-11-02).

**Correction, 2026-11-06.** The wildcard now renews on the **`house` container** through its own
weekly system `jawnos-tls.timer` and a `tls_issue.pl` lineage under `~/.jawnos_tls` (reissued
2026-11-03, expires 2027-02-01). The laptop no longer holds it: both `/etc/letsencrypt` lineages were
deleted and `certbot-renew.timer` disabled. `dev` renews its **own** host certificate
(`dev.jonathanferwerda.com`, lineage `host-dev.jonathanferwerda.com`), and the laptop and table serve
a **house-CA leaf** (valid to 2029) instead of a copied public certificate. The wildcard private key
therefore exists on the `house` container only.

**D9 was not implementable as written (found during P5, 2026-11-02).** Headscale v0.29.5 refuses a
`server_url` that sits inside `base_domain` while MagicDNS is on — MagicDNS could shadow the
control plane. `base_domain` must stay `jonathanferwerda.com` because the house names
(`phone.`, `laptop.`, `table.jonathanferwerda.com`) are resolved by MagicDNS, so
`headscale.jonathanferwerda.com` cannot be the control URL. The name used instead is
**`headscale.jonferwerda.com`** — a separate apex, so it is outside `base_domain` — served from ks5
with its own certificate (issued 2026-11-11, expires 2027-02-09) and renewed by
`headscale-tls-renew.timer`. As of 2026-11-13 `tailscale debug prefs` reports that URL. The apex
therefore belongs to the switch, not the control plane; the earlier "keep
`https://thejunderground.com`" plan no longer holds.

### Why not the IP, and why not a nameserver

A bare IP is not an option. Tailscale clients validate the control URL's certificate against the
system roots and there is no insecure switch; Let's Encrypt issues certificates for **names** (a
wildcard by DNS-01, and only short-lived IP certificates at the very edge of what it offers).
`https://<ip>` would fail verification.

The good news: none of this needs a nameserver on the box, or port 80. **DNS-01 writes a TXT
record through the provider's API** — exactly what `tls_issue.pl` already does for the house
wildcard. So:

- The public zones are split: **`jonathanferwerda.com` is GoDaddy** (the wildcard's DNS-01
  credential) and **`thejunderground.com` is Cloudflare** (the apex record). Nothing is delegated
  to the KS-5.
- One A record per name (`headscale.jonferwerda.com`, `hub.jonathanferwerda.com`) → the KS-5's
  single IP; the apex stays on the VPS for the switch.
- No inbound 80; only **443/tcp**, **3478/udp** and **41641/udp**.
- No failover IPs and no virtual MACs: one name on one address.

**The cost, stated plainly: changing the control URL touches every node.** Each client runs
`tailscale up --login-server https://headscale.jonferwerda.com` and may need re-registering; that is
the move that was made. Keeping the apex would have avoided it, but the apex now belongs to the
switch.

---

## 5. Working with the embedded devices

The firmware is hardwired to a **LAN** manager, not to the public name:

- **alarmclock (Pico 2 W)** — `const char* host = "198.51.100.3";`
  (`jp/alarmclock/alarmclock_01_globals_clock_ble.ino:16`).
- **T-Deck (`jt`) and T-Watch (`jw`)** — probe the manager's LAN address on `:45547` at setup
  (`jt/jt_03_setup.ino`), and store the house's `{"ip":…,"arm":45547}` in their config.

So **a manager on the KS-5 cannot serve them**: they are on the house WiFi and cannot route to a
remote address. The LAN manager (today the laptop) stays where it is, and so does its address —
changing it means reflashing or BLE re-provisioning every device.

**USB flashing can happen from the table as well**, and that is fine: USB is a local act with no
manager involved. Two ways to do it, and the light one is usually right: install PlatformIO on the
table so `usb_upload` can build there, **or** flash the artifact that was copied over the tailnet
with `esptool`/`picotool` and skip the toolchain. Either way the device is plugged into the port,
not into the server.

Keep exactly **one** authoritative LAN manager for OTA (the address compiled into the firmware).
The table is a flashing host, not a second staging host — a second staging tree is how a device
gets yesterday's firmware from the other machine.

That decides the build workflow the person asked about: **compile on the KS-5, bring the artifact
back to the LAN, upload from there.** In order:

1. **Build on the KS-5** in `dev`: `pio run -j 4` in `jp/alarmclock`, `jt`, or `jw`. PlatformIO
   toolchains are heavy and bursty — exactly right for the server. Cache them in the container;
   the first build of each board pulls ~1–2 GB.
2. **Copy the artifact to the LAN machine the devices talk to** — `rsync` over the tailnet into the
   same repo path, not a scratch directory, because both OTA paths are repo-relative.
3. **Stage or upload on the LAN machine:**
   - **Pico 2 W (OTA)** — `perl scripts/stage_firmware.pl` on the laptop copies
     `.pio/build/pico2w/firmware.bin` to the hardwired
     `jp/alarmclock/build/rp2040.rp2040.rpipico2w/alarmclock.ino.bin`. An unstaged build means the
     OTA sends the **previous** firmware.
   - **ESP32 boards (T-Deck, T-Watch)** — the panel's `ota_uploader_wifi` hands over a `.bin` you
     pick, so put the copied build in that device's `.pio/build/<env>/` and pick it.
   - **USB** — must be local anyway; `usb_upload` builds over USB on the machine the device is
     plugged into (the laptop or the table, per the note above).
4. **Keep the build settings** with the source: the Pico 2 W's
   `board_build.filesystem_size = 2M` split is not optional (at 0 MB the image boots without
   `config.txt` and the device drops to its AP), and the LoRaWAN mode/credentials stay the
   `mail/lorawan_*` settings that Chat's LoRa section pushes.

A shortcut worth building once: a small `rsync` helper that pulls the three artifact directories
from `dev` into the laptop's tree, so "compile remotely, stage locally" is one command and never
half-copied.

---

## 6. The VPS mail stack is not a mail server

Verified, because it changes what P6 deletes:

- **No IMAP/SMTP server** listens there (no 143/993; 25 is loopback only). JawnOS speaks **IMAP
  and SMTP directly to the account's provider** (`Net::IMAP::Client`, OAuth2/XOAUTH2 for
  Gmail/Outlook) — the help text is explicit that Send goes over the account's own SMTP server.
- **exim4** is `dc_eximconfig_configtype='local'`, bound to `127.0.0.1`/`::1`, no relay, no
  smarthost: it delivers system mail (cron, service noise) and nothing else.
- **rspamd** and **valkey** have **no reference anywhere** in `perl/`, `lib/` or `scripts/`.
- **clamd** is the one real piece: the mail help says attachment scanning "follows to the machine
  that receives the mail, where clamd answers on demand and stops itself when idle" — which is
  exactly `clamd-idle-stop.service` on the VPS. The laptop has no clamav installed, so confirm
  which machine actually fetches the mail before removing it. If it is the house server, the
  on-demand clamd belongs in the `house` container.

So P6 deletes rspamd, valkey and (if nothing local-mails) exim4, keeps clamd **where the IMAP
fetch happens**, and returns roughly 0.5 GB plus some attack surface.

---

## 7. Phases

Nothing is deleted until its replacement answers. That ordering *is* the rollback plan.

### P0 — Power policy: EPP, not the legacy governor

- [x] Decided: keep `performance`, turbo on, PL1 39 W. The fan is accepted (D6).
- [x] Corrected 2026-12-06: on HWP the Performance plan keeps `powersave` and raises EPP to
      `performance`; the legacy `performance` governor was the sluggishness (VAAPI decode
      430 → 85 fps, back to 400 with EPP).
- [x] 2026-12-06: Performance also enables intel_pstate's `hwp_dynamic_boost` (short-burst
      turbo) and the other plans turn it off.
- [x] 2026-12-06: a per-source Raise the CPU power limit switch (off by default) writes the
      unlocked RAPL PL1/PL2 to the platform peak (capped at 55 W) and restores the captured
      OEM pair; measured ~18% faster fixed-work single-thread at 39 -> 55 W.
- [ ] Do not re-litigate the fan/PL1. Other sluggishness that remains is contention, and P3 is what fixes it.

### P1 — Install the host — DONE 2026-11-02

- [x] Installed **Proxmox VE 9.2.25** from the OVH template. The first pass left the root on
      ext4/md; reinstalled the same day with **ZFS root**: `rpool/zd0` (80 GiB) on `/`, a second
      mirror `data` (~326 GiB) for `/var/lib/vz`, with `/boot` and `/boot/efi` still ext4/vfat on
      md RAID1.
- [x] **ARC capped** at 12 GB in `/etc/modprobe.d/zfs.conf`, set at runtime too.
- [x] Firewall **8006 off the internet** (PVE firewall: accept from `192.0.2.0/24`, drop the rest).
      SSH keys only on 8022; unattended upgrades enabled.
- [x] `console=ttyS0,115200n8` already on the kernel cmdline.
- [x] **Two reboot drills passed**: both pools import, `/var/lib/vz` mounts, the ARC cap,
      `tailscaled` and the firewall all return.
- [x] Baseline snapshot **`rpool/zd0@install-2026-11-02`**.
- **Exit:** host up, ARC capped, 8006 unreachable from outside, host and guest snapshots available,
      reboots survived.

### P2 — Join the tailnet (as a client, before anything moves) — DONE 2026-11-02

- [x] `tailscale up --login-server https://thejunderground.com --authkey … --hostname ks5
      --accept-dns=false` on the host. Outbound only; `accept-dns=false` keeps the host's own
      resolver, which the containers need.
- [x] The reinstall invalidated the old node, so Headscale ID 10 was deleted before rejoining.
      `headscale nodes list` shows `ks5` at **192.0.2.11**, online.
- **Exit:** the new node is in the tailnet. P3 is next.

### P3 — The containers — DONE 2026-11-02

- [x] `dev`: privileged LXC **100**, Debian 13, **8 cores / 40 GB + 8 GB swap, 256 GB** on
      `local-zfs` (resized after P3; it was 4/8/40), `192.0.2.10` on `vmbr1`. Repo cloned as `admin`
      at `/home/admin/jawnos`; no `releases/`, no mesh, no tunnels. It joined the tailnet at P8.
- [x] **Fresh database** from `database/schema.sql` (38 tables). Never a copy of the live
      `jawnos.db` — that is the cross-machine restore `AGENTS.md` documents (D7).
- [x] `house`: unprivileged LXC **101**, 2 cores / 2 GB, 20 GB, `192.0.2.20`; the app moves in at P6.
- [x] Reachability chose **(a)**: `vmbr1` is `192.0.2.1/24` with NAT to `vmbr0`, the host advertises
      `192.0.2.0/24`, Headscale node 11 approved it, and the laptop runs
      `tailscale set --accept-routes`. Both containers answer on the tailnet route.
- [x] Both containers run `sshd` on **8022**, keys only, as `admin`. Debian 13 socket-activates SSH,
      so the port is moved in an `ssh.socket` drop-in — `Port` in `sshd_config` does nothing.
- [x] **Zed remote**: `ssh -p 8022 admin@192.0.2.10` works from the laptop; the remote tree is
      `/home/admin/jawnos`.
- [x] `perl scripts/run_tests.pl --jobs 6`: **162 files, green, 21.8 s** on the server.
- **Fresh-clone gaps found and fixed:** a fresh clone has no gitignored `config.json`, and the
      scripts the suite spawns read `./config.json` — `dev` got the minimal boot config the harness
      itself writes. `scripts/app_migrate.pl` used IPC::Open3's `['&', $fh]` form, which Debian 13's
      perl 5.40 rejects; `'>&HANDLE'` works on both (v0.1.1928). `t/89` asserted that the gitignored
      deep notes are truncated, so that assertion now skips on a clone without them (v0.1.1928).
- **Exit:** the suite is green on the server and the remote tree is reachable; confirming Zed itself
      edits it is the person's step.

### P8 — `dev` joins the tailnet, and key-only SSH everywhere — DONE 2026-11-03

`dev` was the one node that could not see the other devices: it sat behind the ks5 NAT with no
route into the house LAN, and it held none of the house SSH keys. Both are fixed.

- [x] **`/dev/net/tun` in CT 100.** The container had no TUN device, so `tailscaled` died with
      `CreateTUN("tailscale0") failed`. Added to `/etc/pve/lxc/100.conf`:
      `lxc.cgroup2.devices.allow: c 10:200 rwm` and
      `lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file 0 0`. Needs a container restart.
- [x] **Headscale reachable from `vmbr1`.** `headscale-dnat.service` only DNATs `-i vmbr0` (internet)
      plus a host-local `OUTPUT` rule, so a container's own traffic to `203.0.113.10:443` matched
      neither and got connection-refused. Added `-i vmbr1 -d 203.0.113.10` to the unit. **The `-d`
      matters:** the first cut omitted it and hijacked *every* container's outbound 443, so `dev`
      reached Headscale's certificate for every HTTPS host and could not reach the DERP relay.
- [x] **`--accept-routes=false` on `dev`.** With it on, `dev` learned `192.0.2.0/24 dev tailscale0`
      back from ks5 into table 52, which shadowed its own `eth0` route to its own bridge and made
      `192.0.2.10` unreachable. `dev` is **192.0.2.4**; use the tailnet address, not the bridge one.
- [x] **Key-only SSH on every host** — `table`, `cloud`, `laptop`, `ks5`, `dev`, `phone`, `tablet`.
      Installed as `/etc/ssh/sshd_config.d/99-no-password.conf` (Termux: the same file under
      `$PREFIX/etc/ssh/sshd_config.d/`). The `99-` prefix is load-bearing: `sshd_config`'s `Include`
      sits at line 12, so drop-ins apply *after* its own `PasswordAuthentication` line — on ks5,
      `50-cloud-init.conf` was silently re-enabling passwords.
- [x] **Two keys authorised everywhere:** `jawnos-agent` (the laptop) and `jawnos-dev`
      (`~/.ssh/id_ed25519_github` on `dev`). The laptop previously had **no** `authorized_keys` and
      could not log into itself.
- [x] **Android specifics.** Both boxes run Termux-adjacent `sshd` as **`u0_aXXX`**, not `admin`, and
      are started by hand (no pidfile, no systemd), so the invocation must be reproducible:
      `-o AuthorizedKeysFile=<app>/files/home/.ssh/authorized_keys -o StrictModes=no`
      `-o SetEnv=HOME=<app>/files/home`. A restart that expands `$PREFIX` wrongly makes sshd read
      `<app>/files/usr/home/...` and reject every key — that locked the phone out once.
      `StrictModes=no` is required because Android's `/data/data` is `0771 system:system`.
      The app's OpenSSH re-execs two helpers, the session and the authenticator; a binary
      built for the old Termux prefix looks for both under
      `/data/data/com.termux/files/usr/libexec/` (`sshd-session` and `sshd-auth`), so the
      builder adds `-o SshdSessionPath=<app>/files/usr/libexec/sshd-session` and
      `-o SshdAuthPath=<app>/files/usr/libexec/sshd-auth` when each helper exists in the app
      prefix (without them sshd exits at startup and 8022 never binds — the phone,
      2026-12-11). The same build embeds the old Termux login shell and home, which no option
      can override: Android's `untrusted_app` cannot execute a file in app data, so a patched
      copy cannot replace the runtime's symlink into the APK (an earlier runtime repair did
      exactly that and left sshd unable to start). `sshd_start` therefore restores those
      symlinks from the `perl` entry and writes `~/.ssh/environment`
      (`LD_LIBRARY_PATH`, `PREFIX`, `PATH`) read under `PermitUserEnvironment=yes`. The login
      shell itself needs the native `sshd` binary's prefix rewritten at build time — an APK
      rebuild, not a tree update.
- [x] **`.secrets/ssh.txt` checked on each host** — entries are current; nothing from it is recorded here.
      Agents no longer take an address from it: the `remote-machine` skill resolves a peer by signatorial
      through `scripts/remote_machine.pl` against `remote_machines` (`fqdn`/`tailnet_ip`/`ip`).
- **Known gap:** the **tablet is LAN-only.** It has no Tailscale client and no `tailscale0`
      interface, so its Headscale node 8 (`192.0.2.8`) is stale and `dev` cannot reach it — `dev`
      has no route into `198.51.100.0/24`. Reach the tablet from the laptop, or re-enrol it.
- **Known gap:** `dev` holds the gitignored `docs/AGENTS-notes.md` but none of the token files
      (`cloudflare.*`, `youtube.env`); only `jawnos-release.jks` was there already.
- **Exit:** the laptop and `dev` each key-login to every tailnet host plus `ks5`, and password auth
      is refused everywhere it was tested.

### P4 — Exit node — DONE 2026-11-02

- [x] ks5 advertises an exit node (`tailscale set --advertise-exit-node`) alongside `192.0.2.0/24`;
      Headscale approved `0.0.0.0/0`, `::/0` and the bridge on node 11.
- [x] Selected on the laptop deliberately: egress became **203.0.113.10** over a direct path to
      `ks5:41641`.
- [x] Un-pinned again (`tailscale set --exit-node=`) so a ks5 outage cannot cut the laptop's
      internet (D5/§9); the tailnet stayed direct.
- [x] The VPS no longer advertises (`AdvertiseRoutes: null`) and its approved routes are cleared, so
      `cloud` is not an exit node in Headscale either.
- **Exit:** ks5 offers the exit node and the bridge, the laptop uses neither by default, and the VPS
      is quiet.
- **Replacement pointer (2027-01-01):** the house VPN engine's parity inventory — every consumer of
  tailnet names, addresses and DERP, with its cutover step and risk — is `docs/tailnet-parity.md`
  (job 00001314). The exit node, Headscale and the tailnet stay in service until that parity gate is
  green.

### P5 — Move Headscale (the cutover) — DONE 2026-11-02

Headscale runs in **CT 102** (`192.0.2.30`) with the VPS's state, listening on 443 with the apex
certificate. **The control URL stays `https://thejunderground.com`** (§4: D9's name is rejected by
headscale while MagicDNS owns `jonathanferwerda.com`), so **no node was re-pointed** — the apex A
record moved instead.

**Corrected 2026-11-13.** The control plane later moved to **`https://headscale.jonferwerda.com`**
(a separate apex, outside `base_domain`) and every node was re-pointed. `thejunderground.com` is no
longer the control URL; it serves the switch. The items below record the 2026-11-02 cutover.

- [x] Headscale **v0.29.5** in an unprivileged container, onboot, using the copied
      `/var/lib/headscale/` (db.sqlite, noise and DERP keys, TLS) and the VPS config.
- [x] DNAT on ks5: **443/tcp** and **3478/udp** → `192.0.2.30`, persisted by
      `headscale-dnat.service`; 41641/udp is the host's own `tailscaled`. An **OUTPUT** DNAT was
      also required, or the host cannot reach its own control plane by name.
- [x] The VPS instance is **stopped** and left intact (`/tmp/headscale-state.tgz` is the rollback);
      never start both — same keys, diverging databases.
- [x] `thejunderground.com` A → **203.0.113.10**, DNS-only, in Cloudflare. Clients kept the same
      URL; Table, cloud, laptop, phone and ks5 are back online. **The tablet reconnects when it
      wakes** (it was asleep before the cutover; no config change is needed).
- [x] **Apex certificate reissued on ks5** the same day: certbot standalone on `:80`, with
      `/usr/local/sbin/headscale-deploy-cert.sh` as the renewal hook. Served cert now expires
      **2027-02-01**; `certbot.timer` renews and the hook pushes the pair into the container.
- [x] Rollback (2026-11-02): move the A record back and start the VPS instance; its `server_url` was
      unchanged. It no longer applies — the control URL is `headscale.jonferwerda.com`.
- **Exit:** every node returned on the same URL (at the time), the apex answered from ks5, and the
      VPS instance was disabled. Superseded by the 2026-11-13 control-URL move above.

### P6 — Move the house server off the VPS — IN PROGRESS 2026-11-02 (VPS retained 2026-11-13)

- [x] The always-on app moved to **`house`** (CT 101, 4 GB): the VPS's Perl/library set, config,
      `server/` state and a checkpointed `jawnos.db` (306 MB) were copied. The VPS `jawnos.service`
      is **stopped**. The manager answers on 3000 and the hub listeners on 45545/45546/45550. The
      `devices` row keeps its uuid and the `vps-7c120a57` hostname (the same logical server).
- [x] The hub answers publicly at **`hub.jonathanferwerda.com`** (GoDaddy A → ks5; DNAT
      45545/45546/45550 → `192.0.2.20`). MagicDNS shadows names under `base_domain`, so a headscale
      **`extra_records`** entry resolves the hub to 203.0.113.10 for tailnet clients too.
- [x] **Corrected 2026-11-03 — the exit node needs the same DNAT.** The laptop runs ks5 as its
      exit node (`RouteAll`, `ExitNodeID=11`), so its packets to the hub's public address arrive on
      `tailscale0`, not `vmbr0`; the vmbr0 rules never saw them and the house's Go window stayed
      white. `headscale-dnat.service` now installs the 443/45545/45546/45550 DNATs on `tailscale0`
      too (after `tailscaled`), and the manager answers from the laptop on the public name again.
      A peer whose manager still ships the image's `CN=localhost` certificate (the phone, dev) is a
      separate certificate problem; the desktop app now trusts it only in a peer Manager window.
- [x] `tunnel_hub = https://hub.jonathanferwerda.com:45545` on the laptop and the table, both apps
      restarted.
- [x] **Corrected 2026-11-03 — the config alone did not form a tunnel.** The house's `config.json`
      still named itself `cloud` (`name`, `public_host`), so every client that re-enrolled learned
      the old name; each client's `sync_hub` still pointed at the cloud signatorial, and
      `tunnels` / `remote_machine_sync` were switched **off** in its utility row. The laptop's
      `tunnel=yes` on the hub was a stale row, not a live data plane. Fixed: the house names itself
      `house` at `hub.jonathanferwerda.com`; a client re-enrolls the house, drops the cloud row,
      sets `sync_hub`, and switches the two utilities on. `tunnel_checker` now starts a tunnel for a
      configured `tunnel_hub` even when no NIC neighbour table lists the hub (it sits behind the
      subnet route), and the tunnel control rail is tier-exempt like its session gate, so a rostered
      peer carrying a resident cookie can reserve its ports. Tests: `t/124`, `t/15`.
- [x] **Wildcard renewal in the house works.** The moved GoDaddy credential was bad (`401`) and the
      laptop's credential is sealed with a different house key, so the working key was unsealed on
      the laptop and re-sealed under the house's own key in transit. The timer is enabled and the
      pair was reissued the same day: it now expires **2027-02-01**.
- [x] **Off-box backups started and drilled** (§11): ks5 stages nightly at 03:30; the laptop pulls
      at 04:15 by a user timer, the table at 04:15 by cron. Both databases pass `integrity_check`,
      and the certificate/key pair and the 115,378-row appointment table were verified from the
      copy. The restore steps are written in §11.
- [x] Re-pointed the laptop, table, and phone: each enrols the house, drops the cloud row, sets
      `sync_hub`, and switches `tunnels` / `remote_machine_sync` on. All three tunnels report seven
      listeners, and the hub lists every one as `tunnel=yes` with a loopback manager. The phone also
      gained `tunnel_hub`; it was never set there. The tablet is a tailnet client only and reconnects
      when it wakes.
- [ ] Verify from outside the house (phone on cellular). The VPS is **not** cancelled: it stays as
      the switch host and apex owner (D12). `cloud.jonathanferwerda.com` is MagicDNS's name for it
      (the JawnOS service there is stopped).
- **Exit:** the hub and the tailnet answer from ks5, the restore has been rehearsed once, and the
      VPS runs only the switch.

### P7 — Elixir runs on the VPS, not a KS-5 container — RUNNING 2026-11-11

- [x] The Elixir app is **junderground v0.1.13**, running on the VPS as `junderground.service`
      (code `c68a4b2`, prod release `_build/prod/rel`) and public at `https://thejunderground.com`.
      `/v1/meta` reports one house, one admin and `requires_approval: true`.
- [x] Admin access is a **dedicated admin key**, not the house crest (2026-11-13): the public
      half is in the systemd drop-in, the private half stays on the laptop, and the house no
      longer auto-approves its own registration.
- [x] **TURN:** coturn 4.6.1 is installed and wired (`/v1/meta` carries UDP and TCP TURN URLs);
      a UDP and TCP relay was proven with `turnutils_uclient`. TURN/TLS on 5349 is not set up.
- [x] **SFU:** LiveKit 1.13.11 runs under `livekit.service`, and junderground v0.1.15 implements
      the adapter (`junderground` repo, `SFU.md` §6): `/v1/meta.sfu` is available, the `/sfu` path is proxied by
      Caddy, and the health-down/up transition was proved live. The mesh still works over TURN.
- [x] **Backups:** `junderground-backup.timer` stages a tarball of `/var/lib/junderground`
      (six DETS tables plus `server.key`) at 03:20 UTC with 14-day retention; the laptop pulls it
      at 04:20. The off-box copy is that one laptop, so it is not yet two independent copies.
- [x] **Edge rate limit:** UFW `limit 443/tcp` applied on the VPS 2026-12-23 (>6 new TCP conns/30s per source); `8022` admin SSH (locked to the admin `/24`), `443/udp` QUIC and the TURN/SFU media ports untouched; runbook and rollback in `docs/junderground-vps.md`.
- [x] **App-layer rate limit + info logging:** shipped in junderground `92dffcc` and deployed 2026-12-24 — a fail-open per-client-IP fixed-window plug (`rate_limit_api`, after the loopback-trusted `forwarded_ip` real-IP rewrite; 240 req/60 s returns `429` + `Retry-After`; ETS table owned by `Junderground.Application`) complements the coarse UFW connection limit, and `Plug.Logger` moved from `:debug` to `:info`; verified `active`, local + external `/v1/meta` 200 and info-level journal after the `92dffcc` release. Runbook: `docs/junderground-vps.md`.
- **Exit:** the switch serves the apex, media runs over TURN or the SFU, the data is backed up and
      the endpoint is rate limited. Deploy, data and backup detail: `docs/junderground-vps.md`.

### Non-goals

- **Not moving the live `jawnos.db` between machines casually.** The database is per device; the
  house's own server moves once, deliberately, in P6, with the identity rules from `AGENTS.md`.
- **Not moving the LAN manager.** The embedded devices are hardwired to it (§5).
- **Not making the laptop a browser-only client** unless the Coding agent is meant to carry the
  whole loop. It can edit, compile, commit, push and restart, but it is one staged write with no
  LSP and no hand-editable diff; that is the wrong tool for multi-file refactors.

---

## 8. Open questions

1. **Which machine fetches IMAP today** — the laptop or the VPS's JawnOS? This places clamd (§6).
2. **Does the hub's public URL live in a setting on each house** (`tunnel_hub`), or is it learned
   from the handshake? This decides whether moving the hub is one change or one per house.
3. **Where is the switch's load ceiling?** BEAM wants cores, and it runs on the VPS now (P7). If
   it outgrows 2 vCPU, resize that host then — not before; there is no KS-5 container to move to.

---

## 9. Risk and rollback

- **`cloud` is now the switch host and apex owner** (D12), not the single point of failure it was:
  the control plane, house server and hub run on ks5. What remains there is one small public
  service, backed up nightly to one laptop (P7).
- **The one irreversible act** is a Headscale move done without a clean copy of
  `/var/lib/headscale/`. With it, a rollback is a DNS change and a service start; without it,
  every node re-registers.
- **The one easy own-goal** is a broken bridge or a closed 3478/udp on a host with no console.
  Snapshot first, keep the old SSH session open, and confirm the ports before repointing DNS.
- **The one dated risk** is the wildcard: it expires **2027-02-01**. The `house` container renews it
  itself through `jawnos-tls.timer` (in place since 2026-11-03); no other machine holds the key.
  **The apex pair is Caddy-managed on the VPS and expires 2027-02-09**; the older ks5 certbot
  lineage is not what the public apex serves. The control certificate
  (`headscale.jonferwerda.com`, expires 2027-02-09) renews on ks5 by `headscale-tls-renew.timer`.
- **Expiry watch.** `perl scripts/tls_issue.pl --check` is a read-only report of the days remaining
  for the three certificates named above and the timer that renews each: the house wildcard
  (`*.jonathanferwerda.com`, `jawnos-tls.timer` on the `house` container, read from the machine's
  installed `server/fullchain.pem` or `--out`), the VPS apex pair (`thejunderground.com`, Caddy on
  the VPS, read over TLS on 443) and the tailnet control certificate
  (`headscale.jonferwerda.com`, `headscale-tls-renew.timer` on ks5, read over TLS on 443). It never
  asks ACME, takes the issue lock or writes `tls_status.json`, and exits 1 when a certificate cannot
  be read or is within 14 days. Run from dev on 2026-12-30 (pointing `--out` at the dev tree's
  installed pair, which is dev's host certificate rather than the wildcard):
  `*.jonathanferwerda.com: expires Feb  4 18:25:48 2027 GMT, 35 day(s) remaining; renews via
  jawnos-tls.timer on the house container` · `thejunderground.com: expires Feb  9 04:18:12 2027 GMT,
  40 day(s) remaining; renews via Caddy on the VPS` · `headscale.jonferwerda.com: expires
  Feb  9 03:49:38 2027 GMT, 39 day(s) remaining; renews via headscale-tls-renew.timer on ks5`
  (exit 0). On the `house` container the first line reads the wildcard expiring 2027-02-01.
  Pinned by `t/98-tls-issue-hook.t`.
- **The open certificate risk** was the house's wildcard renewal: the moved GoDaddy credential
  returned `401` and the laptop's credential used a different house key. **Closed 2026-11-02** by
  re-sealing the working key under the house's key; the timer is enabled and the pair now expires
  **2027-02-01**.
- **The one thing that cannot be done** is pointing Tailscale at a bare IP: the client validates
  the control certificate and will not connect without a name.
- **The one rule that must not be bent** is D7. A copied database on a dev container looks like it
  works and then quietly poisons the mesh.
- **The one coupling to watch** is D5: reboot the host deliberately, and never leave the laptop
  pinned to an exit node that lives on it.

---

## 10. Cost

Chosen configuration: **KS-5 at 64 GB** (mandatory in this region) — **$38.58/month + $26.69
setup**, so year one is about **$490**. The VPS bill continues (D12); the figures here cover the
KS-5 only.

Rejected: the SYS-1 — at equal memory it is the dearer machine, and the extra cores buy seconds on
a 20-second test run rather than availability. Numbers in §11.

Update `scripts/sponsors_goal.pl`'s VPS default when the bill changes, so the sponsor goal keeps
telling the truth.

---

## 11. The purchase decision (2026-11-02)

### KS-5 vs SYS-1

Catalogue prices, 2026-11-02:

| | KS-5 | SYS-1 |
|---|---|---|
| CPU | Xeon E3-1270 v6, 4c/8t, 3.8–4.2 GHz | Xeon E-2136, 6c/12t, 3.3–4.5 GHz |
| Memory | 64 GB (only option in this region) | 32–128 GB |
| Storage | 2×450 GB NVMe | 2×512 GB NVMe |
| Public bandwidth | 300–500 Mbps | 500 Mbps–1 Gbps |
| Monthly / setup | **$38.58 / $26.69** at 64 GB | $44.39 / $44.39 at 32 GB; ≈$56 / $44 at 64 GB |

**Rejected.** Six cores instead of four is +50% threads, and on the measured suite (149 files,
12–20 s at 8 jobs) that is roughly five to ten seconds — not worth ~$17.70/month at equal 64 GB
memory plus a higher setup fee. The problem that started this was tests competing with the editor;
the first four cores fix it.

If the box is ever genuinely saturated — tests queueing, Gradle crawling, load above the thread
count — move up then. The data is small and the migration is a rebuild, so there is no lock-in now.

### Does it need 64 GB?

No. The working set, from the VPS and laptop measurements:

| Component | Peak |
|---|---|
| Proxmox host | ~1 GB |
| `headscale` container | <0.2 GB |
| `house` container (34 Perl processes — the measured VPS stack) | ~2.1 GB |
| `dev` container — suite (forked, copy-on-write) + Gradle + PlatformIO | ~5–6 GB |
| ZFS ARC (a cache, capped) | 8 GB |
| Later: `elixir` container | ~1 GB |

Ballpark **15–18 GB at a hard peak**, on a box that never runs the editor or a browser. 32 GB would
leave more headroom than the laptop has in total — but **Beauharnois only sells 64 GB**, so the
decision is made for you: the forced 64 GB becomes page cache and headroom, not waste. It is not a
reason to look elsewhere; every alternative costs more at equal memory (§13).

### What happens to the VPS

It stays (D12): it hosts the junderground switch and owns the apex. The control plane, the house
server and the hub moved to ks5; the switch is the one workload that belongs on a public host. Its
data is backed up nightly to one laptop (P7), not by the ks5 backup below. The real
insurance for the house remains a **restore that has been rehearsed**.

### The backup as built (2026-11-02)

- **ks5 stages** `/var/backups/jawnos/` nightly at 03:30 (`jawnos-backup.timer` +
  `jawnos-backup.sh`): headscale `db.sqlite` (SQLite `.backup`, no service stop), its
  `config.yaml`, the noise/DERP/TLS keys; the house `jawnos.db`, `config.json` and `server/`; and
  the old apex pair from `/etc/letsencrypt/live/thejunderground.com/` (no longer the served pair;
  the switch's Caddy certificate and `/var/lib/junderground` are not in this backup).
- **The laptop pulls** it at 04:15 into `~/jawnos-backups/ks5/` (`jawnos-backup-pull.timer`, a user
  unit). **The table pulls** it at 04:15 by cron into the same path.
- **Drill, run the same day:** both databases pass `pragma integrity_check`; the house certificate
  and private key produce the same public-key hash; the headscale keys tarball carries
  `noise_private.key`, `derp_server_private.key` and `tls/`; the house DB holds **115,378**
  appointments. A full boot from the copy was deliberately **not** done: a second instance with the
  same keys or identity is the one state that must not exist.
- **Restore:** stop the service. Headscale: copy `db.sqlite`, `keys.tgz` (noise, DERP, `tls/`) and
  `config.yaml` into `/var/lib/headscale`, chown `headscale`, start. House: copy `jawnos.db` into
  `database/`, extract `state.tgz` (`config.json` + `server/`) into the tree, chown `admin`,
  start. Apex pair: the served pair is Caddy-managed on the VPS and is not part of this backup;
  reissue it or copy it from Caddy's storage. The switch's `/var/lib/junderground` is not in this
  backup; its own timer covers it (P7). Verify with `curl https://thejunderground.com/health`,
  `headscale nodes list`, the house manager, and `tailscale status`.

---

## 12. Standalone task — the weekly certificate timer (do this today)

Does not wait for the hardware. §4 established that **nothing renews the certificate on the
machine that serves it**; this closes that hole, first on the laptop so it is proven before the
migration, then in the `house` container.

`scripts/tls_issue.pl --renew` is safe to schedule: it renews only when due, compares the installed
pair before and after, writes `server/fullchain.pem` + `privkey.pem` only if they changed, and
requests the restart through the app's own `~/.president/status` channel. No root is needed.

**On the laptop, as the user that owns the tree** (`admin`):

```
~/.config/systemd/user/jawnos-tls.service
[Unit]
Description=JawnOS house certificate renewal (DNS-01)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/perl %h/jawnos/scripts/tls_issue.pl --renew
```

```
~/.config/systemd/user/jawnos-tls.timer
[Unit]
Description=Weekly JawnOS certificate check

[Timer]
OnCalendar=weekly
Persistent=true
RandomizedDelaySec=1h

[Install]
WantedBy=timers.target
```

```
systemctl --user daemon-reload
systemctl --user enable --now jawnos-tls.timer
systemctl --user list-timers jawnos-tls.timer
```

**Prove it now, without waiting for a week:** `perl scripts/tls_issue.pl --renew` answers
*"certificate for *.jonathanferwerda.com is current (nothing to install)"* when the app's own certbot
lineage already exists. **Outcome of the first run (2026-11-02):** there was no lineage under
`~/.jawnos_tls`, so the proof did the stronger thing and issued: the hook wrote and cleaned up
`_acme-challenge.jonathanferwerda.com`, a fresh wildcard was installed (expires 2027-01-31), and the
house was asked to restart. That run also found a real defect, now fixed: certbot 5.x validates a
manual hook's first whitespace-separated token as a literal path, so `tls_issue.pl`'s quoted
`'/usr/bin/perl'` was reported as not found and the renewal died before ACME. `tls::certbot_hook()`
now emits bare paths (quoted only for a path with a space, with `--disable-hook-validation` then).
If the proof fails instead, the DNS credentials under Configure → Plat → DNS are the thing to fix,
and that is exactly what would have surfaced in December otherwise.

Notes:

- A **user** timer runs only while that user has a session. On a laptop that is fine; in the
  `house` container use a **system** timer (same two files under `/etc/systemd/system/`, with
  `User=admin` in the unit), or `loginctl enable-linger admin` if it must stay a user timer.
- Verify later with `systemctl --user list-timers` and
  `journalctl --user -u jawnos-tls.service`; a renewal logs either *"installed a new certificate
  … restart requested"* or *"is current (nothing to install)"*.
- **Retired 2026-11-06:** the laptop's `certbot-renew.timer` is disabled and its two
  `/etc/letsencrypt` lineages deleted; only the `house` container issues this name now.
- Hard date: **2027-02-01**.

---

## 13. Market check and the order (2026-11-02)

Confirmed at checkout: **KS-5 at 64 GB = $38.58/month + $26.69 setup**, year one ≈ **$490**.
Provisioning is about an hour on this account (seventh OVH dedicated server), so there is **no lead
time to wait out**.

| Offer | CPU | RAM | Disk | Network | $/month | Year 1 |
|---|---|---|---|---|---|---|
| **KS-5 (chosen)** | E3-1270 v6, 4c/8t | 64 GB ECC | 2×450 NVMe | 500 Mbps | **38.58** | **~490** |
| KS-GAME | i7-7700K, 4c/8t | 32–64 GB | 2×450 NVMe | 300 Mbps | 42.99 | ~559 |
| KS-A | i7-6700K, 4c/8t | 32 GB | 1×480 SATA | 100 Mbps | 81.99 | ~1,066 |
| SYS-1 | E-2136, 6c/12t | 32 GB | 2×512 NVMe | 0.5–1 Gbps | 44.39 | ~577 |
| Hetzner AX41 ≈ €40–45 | Ryzen 5 3600, 6c/12t | 64 GB | 2×512 NVMe | 1 Gbps | ~60–68 | ~720–816 |

Euro at ≈1.50 CAD, so Hetzner's monthly is **1.5–2× the KS-5** even with no setup fee. The earlier
“Hetzner is cheaper per core” note was a currency error and is withdrawn — per dollar the Kimsufi
wins. KS-A and KS-GAME are both rejects: one is slower network at 3× the price, the other is +$16
for ~7% single-thread and a lower RAM ceiling.

### Order now, or wait for the event — no codes exist

**There are no promo codes** (checked 2026-11-02). Kimsufi's own Black Friday page states the
discount "is applied automatically when you order, with no promo code", that it applies to **new**
server orders from existing accounts (not to renewals), and that stock is limited per datacentre.
The page is a placeholder until the event launches, so the size of the discount is unknown.
Third-party "Kimsufi coupon" sites are affiliate spam — one of them promises "free shipping" on a
dedicated server.

So the wait buys the **$26.69 setup fee and possibly a monthly discount** — which is worth more than
the fee if the event lands. Against that: three and a half weeks without the box, and no guarantee
the 64 GB KS-5 in Beauharnois stays in stock.

The decision, plainly: ask pre-sales for a waiver **now**, and if they grant one, order. If they
don't and the saving matters, wait for the event and watch stock; if the laptop being the bottleneck
is the real cost, pay the fee today. Ask about a multi-server discount on the monthly either way.

One thing to confirm either way: **whether $38.58 is ex-tax.** Kimsufi's catalogue prices are, so
the cart will add GST/HST/QST — budget roughly $43–44 as the real monthly.

If the box lands after **2026-12-02**, renew the VPS one more month (~$9) rather than compress the
cutover. The migration is the risky part; the VPS month is not.
