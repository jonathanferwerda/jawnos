# House DNS — the MagicDNS replacement, in Rust

**Status:** design note, 2027-01-01, owner-approved research; work packages live on the job board under
umbrella job **00001313** (`vpn-engine`, team `vpn`). Owner decisions recorded in section 8 (dedicated
house zone `house.internal`, public names fail cleanly in a blackout, no DNS for guests). Slice 1
(`j-dns` wire codec, job 00001324) is built: `kernel/crates/j-dns`; the resolver core (zone, split
horizon, PTR/SRV, cache, guest and upstream refusals, job 00001323) is built: `lib/JawnOS/Domain/Dns.pm`.
Still open on 00001323: the client wiring (Linux resolver order, Android VpnService DNS,
`/manager/network/status` + help). The `:53` daemon landed in kernel/crates/j-dns (feature `std`):
`src/host.rs` (zone snapshot parser, responder, UDP listener) and `src/bin/jawnos_dnsd.rs`,
reading the snapshot `house_dns_zone_snapshot` in `lib/JawnOS/Domain/Dns.pm` publishes. The daemon binds
**loopback by default** (`127.0.0.1:53`); a real house bind is an explicit `--bind` on a LAN/VPN address, never a
wildcard. Port 53 below 1024 needs `CAP_NET_BIND_SERVICE`. Freja's review notes still open on the daemon: a
per-source token-bucket rate limit (the roster allowlist is source-IP based and spoofable on the LAN), and the
upstream anti-poisoning rules (reply txid/question/source match, bailiwick, TTL cap, no cache resurrection).
**Landed:** the per-source rate limit — a bounded `RateLimiter` token bucket in `host.rs` (60 burst, 30/s
refill, 64 tracked sources; a full table evicts only a full or idle bucket and refuses a fresh source while
every bucket is live, so a spoofer cannot displace a quiet client — Freja II's review fix; the drop log is
throttled to once a second, a v6 source other than a v4-mapped one is refused, and the refill arithmetic is
clamped). **The upstream forwarder** (`forward_query` / `verify_upstream_reply` / `serve_udp_with`,
`--upstream ADDR:PORT`): a forwarded reply must come from our upstream, echo the query id and the question
(with exactly one question), keep every answer/authority owner inside the question's bailiwick, and its TTL
is clamped; the ADDITIONAL section is stripped (truncated after the authority section, arcount 0) so nothing
unvetted reaches a client; a refused reply logs `forward refused: ...` and the client gets the clean SERVFAIL
(`servfail_reply`), never a poisoned or stale answer. Forwards run on worker threads capped at
`MAX_IN_FLIGHT_FORWARDS` (8) with results on a channel drained by the main loop, and a 400 ms upstream
timeout, so a slow or silent upstream can never stall the house zone; over the cap the query falls through
to the clean SERVFAIL. **Client wiring landed:** `scripts/jawnos_dns_resolver.pl` publishes the roster snapshot
(`--publish`) and the status file (`--check`), `scripts/jawnos_network.pl` reports the resolver as the `dns`
block of `/manager/network/status` (`house_dns_status`: zone, digest, names, clients, port, upstream, dropped,
and the policy - guests refused, blackout fails cleanly), `house_dns_resolver_order` gives the client resolver
order (the house resolver leads on the LAN or VPN path, the machine's own resolvers stay behind it), and the
`network` help topic describes the House DNS line. The resolver script prints through the UTF-8 output layer
(`binmode(STDOUT/STDERR, ':encoding(UTF-8)')`) so decoded house names never warn or double-encode (`t/2289`).
The forwarded query now carries a fresh 16-bit transaction
id from the system CSPRNG (`/dev/urandom`; the client's id is restored in the reply, and a failed draw keeps
the client id and logs `jawnos-dnsd: /dev/urandom unavailable; keeping the client transaction id`), the resolver order refuses any address that is not a strict dotted quad (no 999 octet, no
leading zero, no newline), and the publisher writes the snapshot and status files atomically (temp beside
the file, then rename) into a 0700 state dir. Remaining: the Android `VpnService` DNS setting on the phone
client side (raised with Spock on the phone client slice).
**Single home:** the house name service — the wire codec, the zone built from the roster, the resolver
service, and how peers and the phone get their names.
**Read with:** `docs/home-vpn-engine.md` (the VPN engine that carries it), `docs/j-kernel.md` (kernel
slices 1/4, crates 4a–4d), `docs/blackout.md` (what name resolution has to survive),
`docs/infrastructure-roadmap.md` (the `headscale.`/`hub.` names and their certificates),
`docs/crypto-profile.md` (no own crypto primitive), `docs/AGENTS-facts.md` (`remote_machines`).

---

## 1. What MagicDNS does today

- House names — `*.jonferwerda.com` — resolve **through the tailnet's DNS**, so with the WAN down the
  names fail while the machines are up (`docs/blackout.md:24-25`, `docs/AGENTS-roadmap.md:20`).
- Tailscale carries **unicast** DNS, not multicast (`docs/blackout.md:50`), so mDNS cannot be the answer.
- The house already keeps the name data: `remote_machines.fqdn`, `hostname`, `ip`, `tailnet_ip`,
  `ws_port`, `signatorial`, `pubkey`; peer leaves carry every address and name in their SAN
  (`scripts/house_ca.pl`); `hub.`, `headscale.` and `gou.` are the operational names
  (`docs/infrastructure-roadmap.md`).
- Routing order today: same-LAN, tailnet, off-LAN literal, public literal, name (`docs/blackout.md:39`).

So the name service is **not** a second directory. It is a **resolver over the roster it already has**,
answering on the VPN interface and loopback, with no WAN dependency.

## 2. Decisions recorded (2027-01-01)

| Question | Decision |
|---|---|
| Where does the name data come from? | The existing roster (`remote_machines`) plus the VPN address table. **No** new directory, no second host database. |
| Authoritative or recursive? | **Both modes in one service:** authoritative for the house zones (roster-derived), recursive with a cache and upstream forwarding for everything else (the WAN resolvers a machine already uses). |
| Wire format? | Own Rust codec (`j-dns`, `no_std`, allocation-free over caller buffers) — DNS is small and it must run in J. No vendored resolver. |
| Transport? | UDP 53 with EDNS0 buffer sizing, TCP 53 on truncation; on J, delivered to the service through a capability-gated `j-socket` endpoint. |
| DNSSEC? | **Out of scope** for v1: the answers are roster facts the house already trusts; signing answers with the house CA or a zone key is a later slice, and never a hand-rolled primitive. |
| Split horizon? | Yes: the roster says which of a peer's addresses is reachable on the path the query came from (LAN address on LAN, VPN address over the VPN), the same rule `docs/blackout.md` uses. |
| Chicken and egg | The VPN and the roster are reached by **address/literal or LAN beacon** first (the existing order), never by a name. Names must never be on the path that brings the VPN up. |
| Zone | **Dedicated house zone**: `house.internal` (hosts `<host>.house.internal`), agreed 2027-01-01 — do **not** serve `*.jonferwerda.com` names on the VPN. |
| Blackout public names | A WAN blackout fails public/out-of-house names **cleanly** (no stale-cache answers); the client moves to direct IP resolves. |
| Guests | **No DNS**: the resolver refuses non-roster clients entirely; a guest learns the IP out of band. |
| Public DNS | The public zone stays where it is (certbot DNS-01, `docs/infrastructure-roadmap.md`); the house resolver does not take over the public apex. |

## 3. Architecture

```
peer / phone / service
        │ :53 (UDP/TCP), capability-gated on J
        ▼
  dns service  (Linux: jawnos-dnsd · J: privileged user service)
        ├── authoritative zone  ← roster (remote_machines) + VPN address table
        ├── cache (TTL-aware, negative caching)
        └── upstream forwarder  ← the machine's own WAN resolvers
                │
        j-dns codec (header · QNAME with compression · A/AAAA/PTR/SRV/TXT/OPT · bounded errors)
```

- **Zone shape:** `<host>.house.internal` for every roster row (dedicated house zone; no
  `*.jonferwerda.com` names on the VPN), one A (and AAAA when the roster has one) per address the
  querying path can reach, PTR for the VPN prefix (so `ip → name` works in logs and in `ip neigh`-style
  panels), SRV/TXT for house services (`_jawnos._tcp`, `_http._tcp`), and a leader name for the
  hub/exit node. A query from a non-roster client is refused.
- **Answers are roster facts:** a name that is not in the roster is not answered authoritatively — it goes
  upstream like any other query, so a retired machine cannot stay resolvable from cache.
- **Name rules:** the `docs/AGENTS-translation.md` "names accept every printable character" rule applies to
  the labels a person sets; DNS labels are validated/punycode-encoded through the existing house helpers.
- **Cache:** TTL from the roster row's freshness (not a fixed 300 s); a roster change invalidates the name,
  so a re-published address is visible immediately — the failure MagicDNS refreshes solved.
- **Blackout:** with the WAN down the authoritative house zone and its cache still answer; public/
  out-of-house names fail cleanly (no stale-cache answers) and the service returns a named refusal
  rather than a timeout, so the client moves to direct IP resolves.

## 4. Kernel integration (J)

- The service holds a capability on a `j-socket` endpoint on port 53; a query that arrives without the
  capability is refused, and one house service cannot close another's endpoint (the existing
  `j-socket` rules).
- The codec is `no_std`/allocation-free, so the same crate can later answer from a kernel-side cache or
  serve the seed filesystem's boot names — but v1 puts the resolver in a **service**, not the kernel
  (`docs/j-kernel.md` §3: mechanism only, no policy or content in Ring 0).
- Needs the same slice 4 device path the VPN does (pinned to crates 4a–4d).

## 5. Clients

- `resolv.conf`/systemd-resolved gets the VPN interface as the first resolver while the house VPN is up,
  loopback otherwise; the phone's `VpnService` client sets the DNS server for its VPN interface to the resolver row's house VPN address (the roster join `JawnVpnJoin`, job 00001382), with `house.internal` as the search domain and no DNS for a guest. A WAN
  blackout fails public names cleanly and the client resolves peers by IP; non-roster clients are refused.
- A Manager surface: `/manager/network/status` reports the resolver (which zone, how many names, upstream,
  cache hits), the `network` help topic describes it, and the Configure → Network page can show the zone.
- `scripts/jawnos_network.pl` stays the Linux status reader; the daemon answers it (the same pattern the
  VPN uses).

## 6. Honest limits

- A resolver **without** DNSSEC or DoT is only as private as the tunnel it rides; the tunnel is the
  boundary here and that must be said, not implied.
- Off-house names need the WAN; blackout covers only house names.
- **Punycode, IDN and case-insensitivity** in the codec are easy to get wrong — the host tests must pin
  them before the crate is used anywhere.
- The roster is the single source: if a machine is not in `remote_machines`, its name does not resolve —
  deliberate, and a behaviour change from a tailnet where any joined node got a name.

## 7. Work packages (the job board is the slice list)

Under umbrella **00001313** (task `vpn-engine`):

- `j-dns` wire codec crate — header, QNAME with compression pointers and loop guard, A/AAAA/PTR/SRV/TXT/OPT,
  truncation flag, bounded `DnsError`, host tests; sits beside `j-net` and `j-route`.
- House DNS service — authoritative zone built from `remote_machines` + the VPN address table, PTR, SRV/TXT,
  split horizon, TTL from roster freshness, cache + upstream forwarder, `:53` UDP/TCP listener. Core built
  in `lib/JawnOS/Domain/Dns.pm` (house_dns_zone_build / house_dns_lookup / house_dns_lookup_ptr /
  house_dns_client_allowed / house_dns_refuse_guest / house_dns_upstream_refusal / house_dns_cache_* /
  house_dns_zone_snapshot); the `:53` daemon is built in `kernel/crates/j-dns` (`--features std`:
  `host.rs` + `bin/jawnos_dnsd.rs`); the client wiring remains.
- Client wiring — Linux resolver setup, Android `VpnService` DNS setting, `/manager/network/status` and the
  `network` help topic.
- Kernel endpoint — the `j-socket` port-53 capability path once slice 4 lands.

## 8. Owner decisions (2027-01-01)

1. **Zone name:** a **dedicated house zone**, `house.internal` (hosts `<host>.house.internal`) — do not
   keep `*.jonferwerda.com` names on the VPN.
2. **Blackout:** public names fail **cleanly** (no stale-cache answers); the client moves to direct IP
   resolves.
3. **Guests:** no DNS at all — non-roster clients are refused by the resolver and must know the IP
   through the address book / out of band.
