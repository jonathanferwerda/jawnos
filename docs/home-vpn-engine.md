# House VPN engine — replacing Tailscale with our own protocol, relay, kernel interface and DNS

**Status:** design note, 2027-01-01, owner-approved research; work packages live on the job board under
umbrella job **00001313** (`vpn-engine`, team `vpn`). The `j-vpn` protocol framing crate (job
00001316) is built: `kernel/crates/j-vpn` — data and handshake headers, replay window, capability grants
and the crypto trait seams; no cipher implemented yet.
**Single home:** the house VPN engine — its protocol, its transport over the Tunnel system, the J kernel
interface, the Linux/Android clients, and the migration off Tailscale.
**Read with:** `docs/j-kernel.md` (kernel slices 1/4 and the padding crates 4a–4d), `docs/crypto-profile.md`
(standard primitives, algorithm ids, hybrid migration), `docs/house-dns.md` (the MagicDNS replacement),
`docs/tailnet-parity.md` (the parity matrix: every consumer of tailnet names, addresses and DERP, with
cutover and risk), `docs/infrastructure-roadmap.md` (Headscale CT 102, exit node, DERP), `docs/blackout.md`
(what has to work with the WAN down), `perl/tunnel.pl` and `lib/JawnOS/Domain/Tunnel.pm` (the existing
tunnel system).

---

## 1. The question

The owner asked to look into **replacing Tailscale with a house-built VPN engine**, more integrated with
the **existing tunnel system** and with the **kernel**. Research is approved; implementation waits for
the owner's go-ahead and agent allocation. The house also needs its **own MagicDNS replacement**, built
in Rust (`docs/house-dns.md`).

The answer this note records: **Tailscale is not one component here, it is a network fabric** — a control
plane, a data plane, a name service and a mobile client. So "replace Tailscale" is four pieces, not one:

| Piece | Today | Replacement |
|---|---|---|
| Control plane | Headscale v0.29.5, CT 102 on ks5, `https://headscale.jonferwerda.com` | the house roster (`remote_machines`) + the Tunnel hub; no separate coordination server |
| Data plane | WireGuard over UDP, DERP relay when NAT blocks, exit node on ks5 | house VPN protocol (`j-vpn`) over the Tunnel signed websocket relay, with direct UDP hole punching and relay fallback |
| Name service | MagicDNS (`*.jonferwerda.com` resolves through the tailnet) | own Rust resolver + dedicated house zone (`house.internal` proposed; `docs/house-dns.md`) |
| Client | `tailscaled` + pinned Tailscale 1.106.6 in the image; Android `libtailscale.aar` (64 MB) | Linux TUN daemon + Android `VpnService` client sharing the `j-vpn` protocol core |

## 2. What Tailscale does today (the bar it must clear)

Every consumer is a row the replacement must answer. The parity matrix is `docs/tailnet-parity.md`
(job **00001314**); this section is the short reading that produced it.

| Consumer | How it uses the tailnet | Source |
|---|---|---|
| House names | `*.jonathanferwerda.com` resolves through the tailnet's DNS (MagicDNS); names fail when the WAN is down | `docs/blackout.md:24-25`, `docs/AGENTS-roadmap.md:20` |
| Peer SSH | key-only on port **8022**, tailnet address first, then fqdn/LAN | `scripts/remote_machine.pl`, `docs/remote-machine` skill |
| Peer HTTP | house-CA leaf listener on **main port + 6**; a row's `port` is the manager base, `peer_port_for` adds +6 | `docs/AGENTS-facts.md:107-124`, `scripts/house_ca.pl` |
| Sync | tailnet first, LAN fallback | `docs/CHANGELOG.md` v0.1.3390/3388, `docs/sync-transport.md` |
| Remote control | races LAN and tailnet; the tailnet is the dial's next address | `docs/CHANGELOG.md` v0.1.4081/4078 |
| Exit node | pin a device's default route through a peer (ks5), off-LAN use | `docs/infrastructure-roadmap.md` P4, `public/js/manager/network.js` |
| Relay | public DERP regions behind a Crew toggle when no direct path exists | `scripts/jawnos_network.pl` (`derp_public_relay`, `derp_public_regions`) |
| Phone | embedded tailnet (`libtailscale.aar`), `JawnTailnetService`/`Controller`/`Network`/`Builder`/`Parcel`, `JawnVpnBridge.status()`/`setExitNode()` | `android/app/src/main/java/com/jawnos/app/`, `docs/android-perf.md:31` |
| Manager surface | `/manager/network/status`, `/manager/network/vpn` (tailscale/wg/openvpn entries), taskbar panel | `scripts/jawnos_network.pl:2536-2600`, `public/js/manager/network.js`, `taskbar_network.js`, `perl/help/topics_web.pl:82,101` |
| Stored state | `remote_machines.tailnet_ip` (and the whole 43-column roster: `fqdn`, `pubkey`, `ws_port`, …) | `database/schema.sql`, `docs/AGENTS-facts.md:124` |

**The bar:** names resolve (LAN and off-LAN), SSH and the peer HTTP listener reach a peer, sync and remote
control work, the phone has a tunnel, an exit node exists, and a peer behind NAT is reachable — with the WAN
control plane down, as `docs/blackout.md` requires.

## 3. What the house already owns

The hard trust pieces are already here, so the VPN engine is a **protocol + transport + IP interface**, not a
new identity system:

- **Peer identity:** `~/.peer.key` with `peer_sign_request`/`peer_verify` (Ed25519, migrating to a hybrid per
  `docs/crypto-profile.md`) — `lib/JawnOS/Domain/Crypt.pm:1033`, `lib/JawnOS/Domain/People.pm:197`.
- **House CA:** peer leaves minted per `remote_machines` row with every IP/name in the SAN — `scripts/house_ca.pl`.
- **Roster pinning:** `remote_machines.pubkey` pins the first key it sees and refuses a change.
- **House key wrap:** `JHKY1` blob, ephemeral X25519 (alg 1) or P-256 (alg 2), registry-driven —
  `lib/JawnOS/Domain/Tunnel.pm:604-691`.
- **The Tunnel system:** a signed websocket hub/peer data plane — `perl/tunnel.pl` `hub_session`/`peer_session`:
  `peer_sign_request` handshake, JSON control frames + binary frames with a 4-byte channel id, `$HOME/.tunnel_alive_*`
  heartbeats, the `tunnels` table, `tunnel_checker` for dead holders. It carries **forwarded TCP channels only** —
  there is no IP layer in it yet.
- **Kernel packet layer** (`kernel/crates/`, all `no_std`, no dependencies, allocation-free, host-tested):
  `j-net` (Ethernet/IPv4/UDP codec), `j-route` (ARP + `RouteTable`), `j-socket` (capability-gated endpoints),
  `j-virtio-net` (header/control protocol), `j-drivers` + `j-grant` (HAL, ring-3 driver service, `DRIVER_GRANT`),
  and `j-remote` (`JREMOTE1` envelope with the `TransportAuth` signed-transport trait).

## 4. Decisions recorded (2027-01-01)

| Question | Decision |
|---|---|
| Own cipher? | **No.** Standard primitives only, named by algorithm id on every wire object, hybrid-by-default during migration (`docs/crypto-profile.md`). |
| Handshake | Hybrid key agreement **X25519 + ML-KEM-768** (the direction `docs/crypto-profile.md` already picks), authenticated by the peer's roster key; the VPN handshake registers in `@crypto_profile` like every other use. |
| Identity | The **existing** peer key, signatorial and `remote_machines.pubkey` pinning. No new key kind, no new account, no node keys in a second database. |
| Control plane | The house roster + the Tunnel hub. **No** coordination server of our own (Headscale is not reimplemented). |
| Data plane transport | The **signed Tunnel websocket relay** for NAT'd peers, **direct UDP hole punching** when both can reach, **relay fallback** otherwise. No DERP reimplementation. |
| Kernel boundary | Kernel owns mechanism: encapsulation, route lookup, nonce window, capability-gated delivery. **Key agreement lives in a service** and installs keys through a capability — no "kernel reads everything", no codec or policy in Ring 0. |
| Kernel interface | A capability-gated **L3 VPN interface** registered in `j-route`: one interface, a prefix per peer, an optional default route through the exit peer. |
| Working client before J boots | A Linux **TUN daemon** (Rust, shared protocol core) and an **Android `VpnService` client** replacing `libtailscale.aar` behind the same `JawnVpnBridge` surface. |
| Names | Own Rust resolver and zone (`docs/house-dns.md`), served over the VPN interface and loopback, unicast DNS as today. **Owner decisions (2027-01-01):** a dedicated house zone (`house.internal` proposed, recorded in `docs/house-dns.md`) — no `*.jonferwerda.com` names on the VPN; in a WAN blackout public names fail cleanly (no stale-cache answers) and the client moves to direct IP resolves; guests get no DNS — non-roster clients are refused and use an out-of-band IP. |
| Migration | Tailscale stays installed and the Network UI entry stays until the parity table (00001314) is green. `tailnet_ip` stays as a legacy address column; no rewrite until parity is proven. Rollback is re-enabling Tailscale. |

## 5. Architecture

```
            user apps / services            Manager, sync, remote control, phone app
                    │                                        │
        ┌───────────▼────────────────────────────────────────▼───────────┐
        │  house VPN interface  (Linux /dev/net/tun  ·  J: j-vif endpoint)│
        └───────────┬────────────────────────────────────────┬───────────┘
                    │ IP packets, capability-gated           │ DNS queries :53
        ┌───────────▼───────────┐                   ┌────────▼───────────┐
        │  j-vpn  (protocol)    │                   │  j-dns  (resolver) │
        │  handshake · schedule │                   │  zone from roster  │
        │  AEAD frames · window │                   │  cache · upstream  │
        └───────────┬───────────┘                   └────────┬───────────┘
                    │  frames                                  │ names/addresses
        ┌───────────▼────────────────────────────────────────▼───────────┐
        │  transport: Tunnel signed websocket relay  →  direct UDP      │
        │             (hub_session/peer_session)        (hole punch)     │
        └───────────┬────────────────────────────────────────────────────┘
                    │
        ┌───────────▼───────────┐        ┌───────────────────────────────┐
        │ Tunnel hub (already)  │◀──────▶│ roster: remote_machines        │
        │ signed, one ws port   │        │ fqdn · pubkey · ws_port · …    │
        └───────────────────────┘        └───────────────────────────────┘
```

## 6. The protocol (`j-vpn`)

A `no_std`, dependency-free, allocation-free crate over caller buffers — the same shape as `j-net`: a fixed
header, a bounded error enum, no panic on malformed input.

- **Packet header:** magic + version, **algorithm id**, key epoch / handshake key id, peer id, 64-bit
  counter, payload length, header checksum, AAD binding (version, peer, epoch, counter). AEAD
  (AES-256-GCM or ChaCha20-Poly1305 — cipher suite id in the header, per the crypto profile), 96-bit nonce
  from the counter and epoch, never reused under a key.
- **Handshake:** 1-RTT hybrid key agreement (X25519 + ML-KEM-768), transcript bound to both peer identities
  and the roster names, authenticated by the peer key; replay refusal, deadline/expiry, a cheap cookie step
  against an unauthenticated flood, rekey before the counter wraps.
- **Caps and routing:** per-peer grants from the roster — which prefixes a peer may route, whether it may be
  an exit node, which house service a peer may reach. Checked locally; a packet outside the grant is dropped
  with a counted refusal, never silently.
- **Bounded:** max payload sized for a 1500-byte MTU plus the header; oversize, truncated, bad checksum,
  bad algorithm id, stale epoch and replay are named errors, not panics.
- **Two-phase replay:** the window takes a non-mutating `peek` before the AEAD open and a `commit` only
  after it authenticates, so a forged frame moves nothing; a newer key epoch is accepted only one step
  ahead (`EpochJump`) and a counter jump is bounded, and the header (algorithm id included) is the AEAD
  AAD, so a header field flip fails the tag check.
- **Handshake size:** ML-KEM-768 adds ~1.1 KB to a handshake message — handshake framing must be sized for
  it; data packets stay AEAD-only over symmetric keys.

## 7. Transport: the Tunnel system carries it

The Tunnel system is already the right relay — signed, password-less, NAT-friendly, single worker on the ws
port — and it is ours. The VPN does not replace it; it becomes a second kind of channel on it.

- **Relay frames:** a new datagram channel kind beside the TCP channel kind (peer id + datagram payload) on
  the same signed websocket, keeping `open`/`close`/TCP forwarding untouched.
- **Direct path:** relay-peer offer/answer to exchange UDP candidates (LAN + reflexive addresses), hole
  punch, verify with a ping, then switch the path; fall back to the relay on loss without dropping the
  session. This is the DERP job, done over our own relay and our own roster.
- **Coordination:** the hub and the roster (`remote_machines`: `signatorial`, `fqdn`, `ws_port`, addresses)
  are the control plane. A peer that redials retires its old session (the existing hub rule); `tunnel_checker`
  keeps reaping dead holders.
- **Exit node:** a peer may be granted the default route; frames for it ride the same transport.
- **Liveness:** the existing heartbeat (`$HOME/.tunnel_alive_*`) and a VPN data-path ping, so a "connected"
  that is hollow is detected the way `tunnel_checker` already detects a hollow tunnel.

**Status:** built 2027-01-01 (job 00001315) — the VPN channel kind rides the signed Tunnel websocket relay in `perl/tunnel.pl`: binary frames on a reserved channel-id space (`VPN_CHANNEL_BASE` 0xF0000000, sub channels 1-8) carry one opaque `j-vpn` packet each (bounded to `VPN_MAX_FRAME_BYTES` 1660 = `j_vpn::MAX_DATA_PACKET_LEN`, which covers the 1506-byte handshake packet), and `vpn_*` JSON control frames (`vpn_open`/`vpn_close`/`vpn_offer`/`vpn_answer`/`vpn_ping`/`vpn_pong`) are signed with HMAC-SHA256 (`VPN_FRAME_ALG` = `hmac-sha256`) over a length-prefixed canonical frame (version 1 required) — a standard primitive named by algorithm id, never an own cipher. VPN frames are accepted only on an authenticated roster session (`authenticated` + `roster` set by the caller after the signed handshake / `peer_verify`); an unauthenticated or guest/non-roster session is refused (`vpn_refused`, counted in `refused`), with bounded channels, a token-bucket rate limit (`VPN_RATE_PER_SEC`/`VPN_RATE_BURST`) and liveness from the existing `$HOME/.tunnel_alive_*` heartbeat. Raw TCP forwarding (channel ids 1.., JSON `open`/`ready`/`close`/`ping`/`pong`) is unchanged. The direct UDP path is the `Tunnel::vpn_path_*` state machine: offer/answer candidate exchange (bounded to `VPN_MAX_CANDIDATES`), hole-punch probe while sending on the relay, switch to direct on a direct pong, fall back to the relay after `VPN_DIRECT_TIMEOUT_MS` without dropping the session, and re-probe while on the relay (`VPN_REPROBE_MS`); symmetric/carrier NAT and missing candidates stay on the relay. Relay hub targets come from the roster (`subs::vpn_hub_targets` in `lib/JawnOS/Domain/Tunnel.pm`: `fqdn` + `ws_port` → `wss://...`, `tailnet_ip` kept last as `legacy_tailnet`; a non-roster row gets no target) — no Headscale. Guests get no relay and no DNS relayed at all (owner decision). `scripts/jawnos_network.pl` answers the plan with the `vpn_engine` command (`house_vpn_plan`), keeping `vpn_status`'s three sources (tailscale/wireguard/openvpn) unchanged. Tests: `t/2377-vpn-tunnel-relay.t` (datagram and control frame round trip, signed-handshake/session refusals, hole-punch/relay decision with mock sockets, roster targets, raw TCP frame unchanged).

## 8. Kernel integration (J)

What exists today (`docs/j-kernel.md`): `j-net` Ethernet/IPv4/UDP codec, `j-route` ARP + `RouteTable`,
`j-socket` capability-gated endpoints, `j-virtio-net` header/control, `j-drivers` + `j-grant` HAL and the
ring-3 driver service, `j-remote`'s `TransportAuth` seam. Slice 4 (virtio-net driver service + minimal
stack behind a socket endpoint) is **not built** — the parallel crates 4a–4d are; the kernel L3 VPN
interface below is built and pins to them.

What the VPN adds (built 2027-01-01, job 00001317, `kernel/crates/j-vpn-l3`, `t/2377-j-kernel-vpn-l3.t`):

- **An L3 VPN interface:** a bounded interface in the kernel's route table, one prefix per peer, an
  optional default route through the exit peer, MTU accounted in `j-route` (`PeerRoute`,
  `add_peer_route`, `set_exit_node`, `clear_exit_node`, `lookup_peer`; `lookup` competes peer prefixes
  with interface routes).
- **A capability-gated endpoint:** services reach the VPN interface only with the right capability
  (`open`/`attenuate` over `OP_TUN_READ`, `OP_TUN_WRITE`, `OP_KEY_INSTALL`, `OP_PEER_CONFIG`,
  `OP_TRANSPORT`); the kernel delivers decrypted packets to the endpoint that owns the matching
  capability and never inspects payloads beyond the inner IPv4 header.
- **Mechanism only:** the kernel owns the key *slots* (installed through `OP_KEY_INSTALL` by the service
  that ran the handshake), the nonce window (two-phase `peek` → AEAD open → `commit`, bounded
  `MAX_COUNTER_JUMP`), the header check, route lookup and delivery. Key agreement stays in the service
  — the AEAD is the `PacketCrypto` seam `j-vpn` implements, the same split as `docs/j-kernel.md` §3.)
- **Boundary rules:** peer prefix grants, `NatRule::SnatExit` for exit-node traffic, `Dnat { protocol,
  port }` and `LanInbound { peer }` for inbound, every refusal counted.
- **Buffers:** `j-socket`'s VPN transport endpoint is sized for the path: `VPN_MAX_DATAGRAMS` 8 ×
  `VPN_MAX_PAYLOAD` 2100 (frame with a 1420-byte inner packet, 36-byte VPN header and AEAD tag), beside
  the 4 × 256 B default endpoints.
- **Transport wrapping:** `j-net` builds and parses the outer Ethernet/IPv4/UDP frame on transport port
  41820; the `j-drivers`/`j-grant` driver service keeps the net device grant while the VPN TUN endpoint
  capability lives on `j-vpn-l3`.
- **Tests:** host tests in `j-vpn-l3`, `j-route` and `j-socket`; the `J: selftest vpn_l3 ok` QEMU
  selftest; `t/2377-j-kernel-vpn-l3.t`. The kernel workspace is mapped in `scripts/engine_tests.pl`
  (a change under `kernel/crates/<crate>` runs that crate's cargo tests offline from
  `kernel/Cargo.toml`), and `t/2383-j-kernel-test-parity.t` pins that every kernel crate with host
  tests — `j-vpn`, `j-dns`, `j-vpn-l3` included — has a `t/` wrapper running
  `cargo test --offline -p <crate>`.
- **Build and stage on pull:** `scripts/build_engine.pl --kernel-vpn` builds the `j-boot` EFI image
  (`perl/kernel/jawn-kernel.efi`) and the landed VPN crates (`j-vpn`, `j-dns`, `j-vpn-l3`) as host
  rlibs under `perl/vpn/`, each with a `.update` sidecar; `scripts/restage_engines.pl` runs it on
  every pull path (git watcher, boot self-update, Update now, peer deploy) so a device that pulls a
  VPN or kernel change restages them (docs/AGENTS-restart.md, job 00001350).

Dependency: the interface is exercised through the parallel crates 4a–4d (`j-net`, `j-route`,
`j-socket`); wiring the virtio-net driver service (slice 4) to it is remaining work, and the slice
says so in its body (job 00001317).

**Built (jobs 00001317 + 00001351, 2027-01-01):** the L3 interface (`kernel/crates/j-vpn-l3`) is wired to the
virtio-net driver service (`kernel/crates/j-core/src/net_service.rs`: `receive_frame_with_crypto` routes a
frame on the VPN transport port to `j_vpn_l3::tun_deliver`, `vpn_nic_frame` seals an inner packet into a NIC
frame) and its `PacketCrypto` seam is bridged to `j_vpn::CryptoSuite` (`j_vpn_l3::bridge`: `SeamSuite` /
`SuiteCrypto` with the 60-byte `JVPN0001` header as reference and AAD, two-phase `peek`/`commit` and
`MAX_COUNTER_JUMP` kept, algorithm ids checked against the crypto profile registry, no cipher in the
kernel). `j-remote::TransportAuth` for the relay/direct-UDP path remains a later wiring.

## 9. Clients and UI

- **Linux (`jawnos-vpnd`, job 00001318):** the user-space daemon crate is `engine/crates/jawnos-vpnd`
  (std, no external deps; path-depends on the no_std `j-vpn` framing crate). Landed: TUN config and
  Linux `/dev/net/tun` open, the roster-derived peer table and route plan (`ip link/addr/route`
  commands), j-vpn data framing with the two-phase replay window behind the `CryptoSuite` seam, a
  direct-UDP transport seam plus the pending Tunnel-relay seam (job 00001315), and the atomic status
  file that `scripts/jawnos_network.pl` `vpn_status` reports as `house` (the Network app's House VPN
  card). `jawnos-vpnd --dry-run` prints the plan and status; `run --control-only` brings the TUN and
  routes up and reports prepared, never running. Remaining for this package: the hybrid
  X25519 + ML-KEM-768 suite (handshake + AEAD) on the `j-vpn` seams, the Tunnel relay channel, the
  Android `VpnService` client behind `JawnVpnBridge` (app-side job posted), and taskbar exit-node
  delegation (the remote-control/taskbar exit button still reads the tailnet status until the
  daemon's exit grant is wired). Device key from the existing peer key.
- **Android:** a `VpnService` client replacing `libtailscale.aar`; `JawnTailnetService`/`Controller`/`Network`/
  `Builder`/`Parcel` become the house VPN classes and `JawnVpnBridge` keeps its `status()`/`setExitNode()`
  surface so the page does not change shape. Key in the Android Keystore where it fits.
- **Help and i18n:** the `network` help topic and the new labels go through `language.pl` in all sixteen.

## 10. Migration, fallback and docs

1. Protocol crate + host tests (`j-vpn`).
2. Tunnel relay channel + direct UDP path.
3. Linux daemon on dev, then hub/ks5/laptop.
4. Phone client.
5. Kernel interface when slice 4 lands.
6. DNS replacement (`docs/house-dns.md`): dedicated house zone (`house.internal` proposed), public names fail cleanly in a blackout, guests refused.
7. Retire the Tailscale pin and Headscale only when the parity table is green (the gate table in
   `docs/tailnet-parity.md`).

Along the way these docs move with the code: `docs/infrastructure-roadmap.md` P4/P5 (Headscale, DERP, exit
node), `docs/blackout.md` (the name and route order), `docs/android-perf.md` (the tailnet retry ladder),
`docs/app-release-notes.md` (the app's Tailnet card), `perl/help/topics_web.pl` (the VPN section),
`docs/AGENTS-facts.md` (`tailnet_ip`).

**Status (2027-01-01, job 00001318 Linux half):** `engine/crates/jawnos-vpnd` carries the TUN config,
route plan, j-vpn framing/replay, direct-UDP seam and status file; `scripts/jawnos_network.pl`
`vpn_status` reports `house` and `public/js/manager/network.js` draws the House VPN card. The hybrid
crypto suite, the Tunnel relay channel, the taskbar exit-node read and the Android `VpnService`
client are the remaining work (app-side job posted); the parity gate stays red until they land.

## 11. Honest limits

- **NAT traversal is the hard part.** Symmetric NAT and carrier NAT on the phone will push peers to the
  relay; the relay must always work, and Tailscale/DERP has years of tuning we do not.
- **The phone client will start weaker** than a 64 MB tuned Go library; keeping Tailscale installed as the
  fallback is the plan, not a nicety.
- **The kernel interface is unproven** — it waits on slice 4; nothing here should be read as slice 4 being
  done.
- **Names are half the value** and are a separate build (`docs/house-dns.md`); a VPN without the resolver
  does not clear the parity table.
- **PQC is not free:** a hybrid handshake is ~1.1 KB larger per handshake; data packets stay AEAD-only.

## 12. Work packages (the job board is the slice list)

Umbrella **00001313** (task `vpn-engine`, team `vpn`, leader Overlord), children:

- **00001314** — gap: tailnet parity inventory, one row per consumer with file:line evidence and the
  replacement path.
- **00001316** — `j-vpn` protocol crate: handshake, key schedule, packet format beside the crypto profile.
- **00001315** — Tunnel relay channel + direct UDP hole punching with relay fallback.
- **00001317** — kernel L3 VPN interface: capability-gated TUN endpoint, `j-route` peer routes, exit-node
  routing (pins to crates 4a–4d).
- **00001318** — Linux TUN daemon + Android `VpnService` client replacing `libtailscale`, wired to
  `/manager/network`.
- **00001320** — this design note and the docs that follow it.
- DNS packages are listed in `docs/house-dns.md`.

## 10. Android VpnService native client (job 00001384, parent 00001361)

The Android client that replaces `libtailscale.aar` shares the `j-vpn` core
with the Linux daemon: `engine/crates/jawn-vpn-android` builds
`libjawn_vpn_android.so` (rlib + cdylib). Java establishes the tunnel with
`VpnService.Builder.establish()` and detaches the parcel fd to native; the
client wraps every IP packet read from the TUN fd in a `j-vpn` data packet
(60-byte header, AEAD tag, 64-counter replay window, per-peer capability
grants and exit-node default route) through the same
`jawnos_vpnd::proto::PeerSession` seam the Linux daemon uses
(`engine/crates/jawnos-vpnd`), and sends it to the peer over **direct UDP**
first. The Tunnel relay channel stays `"unavailable"` exactly as in
`jawnos-vpnd` until job 00001315 lands.

No cipher lives in the client: the AEAD and hybrid handshake sit behind
`j-vpn`'s `CryptoSuite`, injected as a `VpnCryptoVtable` (alg id + seal/open
function pointers over the header AAD + opaque user pointer) through
`jawn_vpn_android_set_crypto`; `jawn_vpn_android_start` refuses until a suite
is injected.

- **C ABI (resolved by the JNI shim):** `jawn_vpn_android_config_reset`,
  `_config_listen`, `_config_peer(hex_id, "ip:port", epoch, allow_exit) -> index`,
  `_config_prefix(index, "a.b.c.d/len")`, `_set_crypto(vtable)`,
  `_start(tun_fd) -> 1/0`, `_stop() -> 1`, `_status() -> JSON` (thread-local
  buffer). The status record uses the daemon's field names (`running`,
  `remote` `"udp"`, `relay` `"unavailable"`, `proto` `"jvpn"`, `crypto_alg`,
  `local_addr`, `peers`, `packets_in/out`, `bytes_in/out`, `refused`,
  `replay_refused`, `grant_refused`).
- **Android wiring:** `android/app/src/main/cpp/JawnVpnAndroidJni.cpp` is
  compiled into `libjawnaudio.so` (CMakeLists.txt) and dlopen()s
  `libjawn_vpn_android.so` through the runtime-first loader
  (`JawnEngineLib.h`), exporting `Java_com_jawnos_app_JawnVpnNative_*`;
  `android/app/src/main/java/com/jawnos/app/JawnVpnNative.java` is the facade
  (`configReset/Listen/Peer/Prefix`, `setCrypto`, `start(fd)`, `stop`,
  `status`, `error`). `scripts/build_engine.pl --android` cross-builds and
  stages `libjawn_vpn_android.so` beside `libjawn_web_android.so` in the
  `jniLibs` arm64-v8a directory. `libtailscale.aar` stays packaged until the
  parity gate in `docs/tailnet-parity.md` decides when Tailscale is retired.
- **Host tests (no device):** `engine/crates/jawn-vpn-android/tests/android_vpn_client.rs`
  drives the client over a `UnixDatagram` TUN-fd seam and a loopback UDP peer:
  TUN -> sealed datagram -> peer open -> reply -> TUN, replay refused without
  touching the TUN, an ungranted destination refused and an exit node taking
  the default route, the status record, the polling client thread, and the C
  ABI start/status/stop with an injected crypto vtable. Verify:
  `cargo test --offline -p jawn-vpn-android`.
- **Remainder:** wire the house `CryptoSuite` vtable (AEAD + hybrid handshake,
  job 00001315 / crypto-profile) and replace `JawnTailnetService` on the app
  side once the parity gate passes; the Tunnel relay channel is job 00001315.
  This slice is the device-free-testable first child (00001384) of 00001361.

## 13. Android house VPN client classes behind JawnVpnBridge (job 00001381, parent 00001361, 2027-01-01)

The app-side VpnService half of the client, beside the Tailscale classes (which stay installed until the parity gate in `docs/tailnet-parity.md` is green):

- **`JawnVpnService extends VpnService`** (`android/app/src/main/java/com/jawnos/app/`): the supervisor, the same rules as `JawnTailnetService` — chase only while enabled and autoconnect are on, leash a start for 30 s, ladder 5 s / 15 s / 60 s / 5 m / 15 m reset on connected, a Handler for the short rungs with an allow-while-idle `AlarmManager` floor at 15 m, 15 m retry for a state a person has to fix, 60 s for no network, its own prefs `jawn_vpn_supervisor`. `startTunnel()` builds the TUN with `JawnVpnBuilder` (house VPN address, house route prefix, dedicated house resolver, `allowFamily(AF_INET)`) and hands the detached parcel fd to `JawnVpnNative.start(fd)`; a start that does not reach the native client ends as `error` with the 15 m retry. The house `CryptoSuite` vtable is still unwired, so the native client currently declines with `"no crypto suite injected"` until that seam lands.
- **`JawnVpnController`**: state in the `jawn_vpn` prefs (enabled, autoconnect, key, status, attempts, next_retry_at, exit, the peers plan, address, route, dns, guest) — no status file beside the tailnet one. Same status vocabulary (`off, starting, connected, disconnected, needs_approval, needs_key, needs_server, no_network, error`) and the same status JSON keys as `JawnTailnetController.statusJson` (`state, online, has_key, attempts, at, backend, next_retry_at, available, exit, peers, haveNodeKey`, plus `native` for the native record), so the Network card and the remote_control VPN button keep working through `JawnVpnBridge`; the peer list is published with the `ip/name/online/exit` rows the chooser filters (`exit && online`). While the house VPN is off and Tailscale is on, `statusJson` still answers from `JawnTailnetController.statusJson`, so a phone on the tailnet is unchanged. `setExitNode(ip)` validates against the plan's `exit` flag, stores the choice and answers `{ok, exit[, error]}`; a changed exit on a live tunnel asks the service to re-plan.
- **`JawnVpnNetwork`**, **`JawnVpnBuilder`**, **`JawnVpnParcel`**: the underlying physical network picker, the `VpnService.Builder` wrapper (address, house route, MTU 1280, IPv4 family, search domain `house.internal`; **guests get no DNS** because the house resolver refuses non-roster clients) and the parcel fd wrapper (`detachFd()`; the native client takes the fd only on a successful start, a refused one closes it).
- **The bridge:** `JawnVpnBridge.status()`/`setExitNode()` call `JawnVpnController`; the `JawnVpnBridge -> JawnVPN` mapping in `JawnWebBridgeHost` is unchanged, and `libtailscale.aar`, the `JawnTailnet*` classes and the manifest service stay (job 00001383 retires them after the gate).
- **Tests:** `t/2388-android-vpn-service.t` pins the classes, the supervisor literals, the status keys and the bridge rewire; the native side is `t/2387-android-vpn-client.t` (`cargo test --offline -p jawn-vpn-android`).
- **Remainder:** wire the house `CryptoSuite` vtable and the roster join (address plan, peers, DNS; job 00001382), the Tunnel relay (job 00001315), then retire `libtailscale.aar` (job 00001383). Two rules for that wiring (Freja II's review of 00001381): the seal/open callbacks are invoked on the Rust polling thread, so the crypto holder must be native code (or a cached JavaVM with `AttachCurrentThread`) and `setCrypto` must get real non-null pointers before `start`; and a refused native start closes the TUN fd only when the client actually took it (`the tun fd was taken and closed`), the service reads that text from the native status record before closing.

## 14. Android roster join: peer key, exit grant and resolver DNS (job 00001382, parent 00001361, 2027-01-02)

The phone joins the house VPN from the roster the app already carries (`remote_machines` in the device's `database/jawnos.db`, read-only) instead of a Headscale preauth key:

- **`JawnVpnRoster`** (pure, no Android import, JVM-tested by `JawnVpnRosterTest` through `android/scripts/t/sensors.t`): a row's j-vpn identity is its pinned `pubkey` — the 32-byte Ed25519 key of the SPKI PEM, 64 lowercase hex chars (`peerIdHex`; an RSA or hybrid blob never becomes an identity). The house VPN address is `vpn_ip` when the roster carries it, else the legacy `tailnet_ip` (the VPN path `docs/house-dns.md` reads); the UDP endpoint is the row's LAN `ip` else the VPN address on port **41820** (`VPN_TRANSPORT_PORT`, `j-vpn-l3`); the key epoch starts at 1; every peer grant carries its own `/32`. The device's own row (matched by `signatorial`) is not a peer and supplies its own address (`/24` route, `network24`). The resolver row (`hub`) supplies the DNS address — the hub/ks5 house VPN address, never the phone's TUN address; a device with no roster row of its own is a guest and gets no DNS. The exit-node grant goes to the chosen exit when the roster has it, else the resolver/hub row (the always-on exit).
- **`JawnVpnJoin`** (Android-only): opens `database/jawnos.db` `OPEN_READONLY`, selects the roster columns `hostname, signatorial, pubkey, vpn_ip, tailnet_ip, ip, connection`, reads the device `signatorial` from `config.json` and stores the peer plan / address / DNS / route / guest flag through `JawnVpnController.setPlan`/`setAddress`/`setExitNode`. `JawnVpnService.attempt()` runs the join before every start, so a roster change is picked up on the next attempt; the status JSON keys are unchanged.
- **Verify:** `perl android/scripts/t/sensors.t` (JVM: `JawnVpnRosterTest`), `perl t/2389-android-vpn-join.t`.
- **Remainder:** the house `CryptoSuite` vtable (the native start still refuses with "no crypto suite injected"), the Tunnel relay (00001315), and an in-app switch that enables the house VPN beside Tailscale; retirement of `libtailscale.aar` is 00001383 after the parity gate.
