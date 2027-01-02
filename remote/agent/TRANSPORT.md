# The switch room transport for `remote-agent`

**Read from:** the deployed switch at `/opt/junderground` (git HEAD
`0139433 v0.1.16`, `master`), read-only. Nothing on the VPS was changed.
**Scope:** how this endpoint joins a room and what the room relay can and cannot
carry. The desktop contract itself is `docs/remote-desktop-protocol.md`.

The switch is the rendezvous, never a viewer. It registers a room, mints a
one-use bearer pass, hands out grants, and relays signaling. The House renders.

---

## 1. The room rendezvous

### 1.1 The House side (today's documented flow)

These four calls are **house-signed** (`Junderground.Auth.verify/2`): every write
carries `X-JG-Handle/Timestamp/Nonce/Signature` (and `X-JG-Signature-MLDSA` for a hybrid crest key) over the raw body
(`lib/junderground/auth.ex:26-43`, `docs/API.md:553-580`).

| step | call | source |
| --- | --- | --- |
| register | `POST /v1/rooms` (signed room record) | `lib/junderground/router.ex:358-385`; House wrapper `perl/junderground.pl:254-285` |
| mint a pass | `POST /v1/rooms/<h>/<r>/passes` → `{"ticket":"JG1…"}` | `router.ex:560-574`; `rooms.ex:279-361`; House `jg_room_pass` `perl/junderground.pl:291-306` |
| redeem | `POST /v1/rooms/<h>/<r>/token` `{"ticket":"JG1…","caps":[…]}` → `{"grant":"JG1…", …}` | `router.ex:411-424`; `rooms.ex:181-250`; House `jg_join` `perl/junderground.pl:330-348` |
| presence | `POST /v1/rooms/<h>/<r>/presence` `{"grant":"JG1…"}` → `{presence_id, roster, …}` | `router.ex:625-659`; `presence.ex:20-22,34-54`; House `jg_join` `perl/junderground.pl:341-347` |
| socket | `GET /v1/rooms/<h>/<r>/ws?grant=<grant>` (WebSocket upgrade) | `router.ex:598-623`; `docs/API.md:515-533` |

A grant or pass minted by a hybrid switch is `JG2.<body>.<ed25519 sig>.<ML-DSA sig>`; an Ed25519-only switch still mints `JG1.<body>.<ed25519 sig>` (`docs/crypto.md` in the switch repo). A pass minted by `jg_room_pass` is a **ticket**: `kind:"ticket"`, `bind:"bearer"`,
`uses:1`, `caps:["join","publish_audio","publish_video"]`, one room, one expiry
(`rooms.ex:296-325`; `perl/junderground.pl:291-306`). The token exchange spends
one use (`rooms.ex:843-868,892-899`) and mints a grant whose `sub` is the
**requesting house** (`rooms.ex:218-240`). Presence then requires
`grant.sub == requester.handle` (`router.ex:628-631`, `render.ex` helpers
`router.ex:1183-1187`), so it is the House's own heartbeat, not the agent's.

### 1.2 The agent side (what this binary does)

`POST …/token` and `POST …/presence` cannot be called by a customer PC: they
need the House's Ed25519 key, and the agent has no house identity. The endpoint
therefore does **not** attempt them.

The room socket does not need a house signature, and its verifier does not check
the token's `kind`:

- `GET …/ws?grant=` verifies the token, then checks only *room*, *join cap* and
  expiry/revocation/epoch/door (`router.ex:602-605`; helpers
  `router.ex:1173-1185`; `rooms.ex:650-672,750-772`).
- `verify_grant_token/1` never inspects `payload["kind"]`
  (`rooms.ex:650-672`), and a ticket carries `room`, `caps` (including `join`),
  `role` and `epoch` (`rooms.ex:307-325`).

So the **pass itself is accepted as the socket grant**:

```
wss://<switch>/v1/rooms/<handle>/<room>/ws?grant=<JG1… pass>
```

This is the whole agent rendezvous. Two consequences are worth stating because
they are not the documented one-use semantics:

1. **The pass is not spent at the socket.** Only `POST …/token` decrements
   `uses_left` (`rooms.ex:860-863`). The House mints the pass with the
   operator's chosen expiry and revokes it (`jg_room_revoke`, `POST …/revoke`,
   `router.ex:426-440`) as soon as the agent's contract `hello` arrives, or when
   the viewer stops. The switch then closes this socket; while a data channel is
   live the agent treats that close as non-fatal (see §5).
2. **Presence is the House's.** A socket is not a roster entry
   (`docs/API.md:595-596`); an agent that must appear in `GET …/presence` needs
   the House to heartbeat for it, or a switch change that accepts a bearer grant
   at `/presence`.

---

## 2. The room envelope

After the upgrade the switch sends this first (`signaling/socket.ex:32-44`):

```json
{"type":"hello","jti":"q2Z0…","room":"alpha/lobby","subject":"alpha",
 "role":"citizen","caps":["join","publish_audio","subscribe"],"peers":2,
 "ice_servers":[],"media":{"mode":"mesh","reason":"below_threshold"}}
```

- `jti` is this socket's address; `to` uses it
  (`docs/API.md:584-587`). A bearer pass has `subject: null`.
- `peers` is only a **count** (`Signaling.count/1`, `signaling.ex:27-28`). The
  socket does not send the other peers' jtis (`socket.ex:32-42`); a newcomer
  learns a peer only when that peer sends an envelope (`from_jti`) or a later
  `join` arrives.
- `media.mode` is `mesh` or `sfu` (`sfu.ex`, `docs/API.md:589-593`).
- The socket re-checks the grant every 15 s and closes silently on
  revocation/suspension (`socket.ex:14,70-79`). The server idle timeout is 120 s
  (`router.ex:618`).

A relayed frame is exactly:

```json
{"type":"offer"|"answer"|"ice"|"bye"|"video"|"broadcast",
 "from":"<grant subject>","from_jti":"<sender jti>","at":1760000000,
 "to":"<peer jti, optional>", …only the fields the kind needs…}
```

`from` is always the verified subject, never the client's claim
(`signaling.ex:180-193`; `docs/API.md:570-575`). With `to`, only that jti
receives it; an unknown id answers `{"type":"error","error":"no such peer"}`
(`socket.ex:100-113`). Without `to`, every *other* socket in the room receives
it. `join` and `leave` are broadcast by the switch (`socket.ex:22-28,88-98`).

---

## 3. What the relay carries — and what it does not

**Carries:**

- Text JSON whose `type` is one of **six** kinds:
  `offer`, `answer`, `ice`, `bye`, `video`, `broadcast`
  (`signaling.ex:71`; `docs/API.md:538-561`).
- `offer`/`answer` with an `sdp` string ≤ 24 576 bytes; `ice` with a `candidate`
  object ≤ 4 096 bytes; `video` with `want` on/off; `broadcast` with up to 12
  `{id,label,kind}` stream labels (`signaling.ex:100-178`).
- `bye`, addressed or broadcast.

**Does not carry:**

- Any other JSON `type`: refused with `{"type":"error","error":"unknown type"}`
  (`signaling.ex:96-98`), so the contract's `hello`, `welcome`, `input`,
  `ack`, `ping`, `stop`, `geometry`, `stats`, `clipboard` frames are all
  rejected.
- **Binary frames at all**: `{"type":"error","error":"binary frames are not
  used"}` (`socket.ex:61-63`; `signaling.ex:90`). The Motion JPEG picture
  (`docs/remote-desktop-protocol.md` §3) cannot cross the switch.
- Arbitrary fields: only `sdp`, `candidate`, `to`, and the broadcast stream
  metadata are copied; everything else is dropped
  (`signaling.ex:100-178`; `docs/API.md:570-575`).
- A frame over **32 768 bytes** (`signaling.ex:70,79-80,188-189`; `API.md:575`).
  The contract's picture cap is 8 MiB, 256× larger.
- Media. "Media never reaches the switch" (`docs/API.md:595`; the socket module
  doc says so too, `signaling.ex:1-10`).
- A data path through the SFU: every LiveKit role gets
  `"canPublishData": false` (`sfu/token.ex:16,58,96`; `docs/API.md:639`), and
  `canPublishData` is not a grant capability. SFU is media only.

**Conclusion:** the switch relay can establish a peer-to-peer WebRTC session;
it cannot itself carry the desktop contract's JSON or its pictures. The agent
proves the room join and, when a data path exists, runs the contract over it.

---

## 4. Minimal paths for the House viewer

### A. WebRTC data channel (no switch change) — recommended

The relay already carries `offer`/`answer`/`ice` in mesh mode
(`hello.media.mode == "mesh"`). Both sides open an `RTCDataChannel` with
`ordered: true` (the contract requires a reliable, ordered channel:
`docs/remote-desktop-protocol.md` §1), and the contract's text JSON / binary
pictures go there, peer to peer, never through the switch.

- House viewer: already a browser; `RTCPeerConnection` and the existing
  `jgOffer`/`jgAnswer`/`jgAddIce` path (`public/js/manager/junderground/01_junderground_iife.js:270-321`)
  give the channel directly. No switch change, no new credential.
- Agent: needs a Rust WebRTC stack (ICE/DTLS/SCTP) — a real dependency, not a
  small patch. This is the cost of path A.
- On `join`, the existing participant offers to the newcomer
  (`docs/API.md:584-587`); the agent answers. The `from_jti` on the offer names
  the viewer, which is the `to` for the agent's later frames.

### B. A relayed `data` kind (small switch change) — the mock models this

Add `"data"` to `@kinds` (`signaling.ex:71`) and a branch in `envelope/2` beside
`bye` that copies `to`, `encoding` and `payload`. `relay/2` already forwards any
envelope unchanged (`socket.ex:100-113`), so nothing else moves. The switch must
also advertise it, e.g. `"data": true` in the room `hello` (`socket.ex:32-42`),
so a client can tell whether the room can carry it. Constraints to solve:

- the 32 KiB frame cap (`signaling.ex:70`) versus an 8 MiB picture — chunk
  (`{"encoding":"hex","part":n,"of":m}`, ≤ 16 KiB per part) or raise the cap for
  `data` and accept the memory;
- `join`/`leave` already show how to stamp `from`/`from_jti`/`at`;
- a text `data` frame can carry the contract JSON verbatim as `payload`;
  a picture needs base64/hex or a binary variant, which the relay does not have
  today (`socket.ex:61-63`).

This is the path `remote/agent/tests/room_loop.rs` models: its mock switch sends
`"data": true` and relays `{"type":"data"}` envelopes. **The deployed switch does
not do this**, and the agent only sends contract bytes when a room advertises it.

**Recommendation:** path A. It needs no switch deployment, keeps the one-use
pass semantics (the signaling grant can stay short-lived), and maps the contract
to a data channel exactly. Path B is the fallback if the agent must stay free of
a WebRTC dependency.

---

## 5. What this endpoint implements now

- `--room <wss-origin-or-full-ws-url> --pass <ticket>` (or `--url` plus
  `--pass`); `--handle`/`--room-name` when `--room` is only an origin
  (`src/transport.rs`, `room_ws_url`; `src/main.rs`, `run`).
- Connects to `…/v1/rooms/<h>/<r>/ws?grant=<pass>`, prints the room `hello`,
  follows `join`/`leave`, and leaves with `bye` (`src/room.rs`).
- Answers a viewer `offer` with `str0m` (`src/webrtc.rs`), sends the `answer`
  and trickles ICE on the room, and accepts the reliable, ordered
  `jawnos-remote` data channel. `hello` is its first logical message; `input`,
  `ack`, `ping`/`pong`, `stop`, `geometry` and `stats` run over the channel.
  JSON rides kind 0 and pictures kind 1 in the `JRC1` envelope (`src/chunk.rs`).
  The agent never offers and ignores a second offer while a session is live.
- **Clipboard is text-only in this build (§5).** The agent advertises
  `clipboard` and answers `clipboard_get` with `{"kind":"text","text":…}` from
  the Windows clipboard; `clipboard_set` writes it and `paste` writes it, waits
  60 ms, then sends Ctrl+V. An image clipboard answers `image clipboard is not
  available in this build` and images are never advertised. Text over 1 MiB is
  refused with `too_large`; off Windows the stub reports the clipboard
  unavailable. Replies ride the transport that carried the input — a plain text
  frame on `--serve`, `JRC1` kind 0 on the data channel (`src/clipboard.rs`).
- **Local-input yield (§7).** While the person at this machine is using the
  pointer or keyboard the agent stops injecting: `GetLastInputInfo` is polled at
  most every 250 ms and local input newer than 500 ms counts as active.
  `move`, `move_rel`, `button`, `wheel`, `key` and `type` are dropped, not
  queued, and `paste` skips only its Ctrl+V. `release`, `clipboard_get`,
  `clipboard_set`, `stop`, `ping`/`pong`, `ack`, `stats` and `geometry` still
  run (`src/local_input.rs`).
- **A revoked pass closes the signaling socket, not the session.** Once the
  House revokes the pass, the switch closes the agent's room socket. While a
  WebRTC data channel is live the agent records the close (`room_closed` in
  `src/room.rs`), stops the signaling keepalive, and keeps applying the
  contract on the channel; only the data channel's own idle deadline ends it.
- ICE servers are the room `hello`'s `ice_servers` when non-empty plus each
  repeatable `--stun <host:port>` (`stun:stun.l.google.com:19302` by default).
  When the hello carries a relay URL with long-term credentials the agent
  allocates a relay itself (`src/turn.rs`) and adds the `typ relay` candidate to
  str0m, so a symmetric NAT on this side has a fallback: str0m's transmits for
  the relayed candidate are wrapped as ChannelData/Send indications and peer
  traffic is unwrapped back into `handle_receive`. The client-server path follows
  the URL — plain `turn:` over UDP, `turn:…?transport=tcp` over TCP, `turns:`
  over TLS (port 5349) — while the relay to peers stays UDP
  (`REQUESTED-TRANSPORT` 17). Stream frames use the STUN header length and the
  explicit ChannelData length plus padding (RFC 8656 §3.1, §12.5). URLs are
  tried UDP, then TCP, then TLS, and a failed allocation falls through; the last
  failure leaves host/STUN and names the skipped URLs once on stderr. `turns:`
  verifies the certificate and hostname against the platform store;
  `--turn-insecure` disables that for a lab switch. Allocation, permissions and
  channels are refreshed on a timer. Cert pinning and live coturn validation are
  still pending.
- After `welcome`, the agent starts live capture when `--jpeg` was not given:
  Windows Graphics Capture on the primary monitor, raw BGRA handed to a
  dedicated encoder thread (JPEG at the viewer's quality), paced to its `fps`.
  A one-shot GDI `BitBlt` is queued before WGC so an idle desktop still gets a
  first picture (GDI omits the cursor; WGC frames include it). Frames ride
  whichever transport delivered the `welcome`: §3 binary frames on `--serve`,
  `JRC1` kind 1 on the data channel. `geometry` precedes a changed size,
  `stats` follows every 5 s, `ack` bounds two frames in flight, and
  `pause`/`resume` stop and restart pictures. The frame queue is two deep and
  waits for the newest frame, so an ack never releases a stale backlog. Live
  capture needs an interactive desktop session; session 0 cannot use WGC, and
  the start error says so.
- `--jpeg <path>` is still the static fallback: one framed picture, then input;
  no capture thread starts. On a non-Windows host `--serve` without `--jpeg`
  exits non-zero with that explanation.
- A room that advertises the proposed `data` relay still gets the contract
  `hello`, one framed picture (`--jpeg`), `input`, and `stop` over that relay.
  That relay caps a frame at 32 KiB and hex doubles it, so live frames do not
  ride it; the agent says so when no `--jpeg` was given.
- If neither an offer nor a `data` path arrives within 15 s, the endpoint says
  why on stderr and exits non-zero.
- **Customer consent and local stop (§7).** Before dialing, the Windows
  endpoint asks the local person, in a native message box: *Allow "<house>" to
  view and control this screen?* The name is the room URL's `<handle>`/`<room>`
  and is never the pass. **Deny** exits cleanly without connecting or sharing
  anything. **Allow** joins the room, and once the switch's `hello` arrives the
  verified `subject` upgrades the name in a small always-on-top indicator with a
  **Stop** button and a connecting/connected line.
  - **Stop** is the customer's own end: the loop breaks with `stop from the
    local person` and the ordinary cleanup runs — `{"type":"stop"}` on the data
    channel, the WebRTC channel closed, held input released, capture stopped,
    `bye` on the room and close `1000`. It needs nothing from the viewer.
    Closing the indicator (title-bar X) is the same stop.
  - The indicator runs on its own thread with its own message pump, so the
    async loop never waits on a window; it selects on the Stop channel like any
    other input.
  - `--consent prompt|none` chooses the behaviour (default: `prompt` on a
    Windows build, `none` elsewhere); `--headless` is `--consent=none`. Headless
    logs that the question was skipped. An explicit `--consent=prompt` on a host
    without a Windows desktop is refused before dialing: *the consent prompt
    needs a Windows desktop; pass --consent=none*. Tests and automation pass
    `--consent=none`.
- `--serve` takes the same consent and Stop, naming the viewer's host instead
  of a switch room.
- `--serve` with `--jpeg` keeps its one-shot checkpoint behaviour.

Verification: `cargo test -j 4` runs the unit tests and the live tests
(`tests/serve_loop.rs`, `tests/room_loop.rs`, `tests/room_offer.rs`,
`tests/webrtc_loop.rs`).

---

## 6. Citation index

Switch (`/opt/junderground`, HEAD `0139433 v0.1.16`):

| claim | file:line |
| --- | --- |
| signed-request headers and message | `lib/junderground/auth.ex:26-43` |
| six relayed kinds, 32 KiB cap | `lib/junderground/signaling.ex:70-71` |
| binary refused, unknown type refused | `signaling.ex:90,96-98` |
| only sdp/candidate/to copied | `signaling.ex:100-146,180-199` |
| join/leave broadcast | `signaling/socket.ex:22-28,88-98` |
| hello payload and peers count | `signaling/socket.ex:32-44` |
| `to` routes, unknown peer error | `signaling/socket.ex:100-113` |
| 15 s grant re-check | `signaling/socket.ex:14,70-79` |
| room token is house-signed | `lib/junderground/router.ex:411-424` |
| pass is house-signed | `router.ex:560-574` |
| presence is house-signed and subject-bound | `router.ex:625-631,1183-1187` |
| ws verifies token, room, join cap only | `router.ex:598-620,1173-1185` |
| grant payload (sub = requester) | `lib/junderground/rooms.ex:181-250` |
| ticket payload (kind, bind, caps, room) | `rooms.ex:279-361` |
| ticket spend decrements uses | `rooms.ex:843-868,892-899` |
| verifier ignores kind | `rooms.ex:650-672` |
| door checks ticket-ness | `rooms.ex:750-772` |
| presence entry TTL/roster | `lib/junderground/presence.ex:20-54,80-95` |
| SFU canPublishData false | `lib/junderground/sfu/token.ex:16,58,96` |
| relay limits, hello, join/leave | `docs/API.md:515-595` |
| SFU has no data | `docs/API.md:639` |

House (this tree):

| claim | file:line |
| --- | --- |
| room register, pass, join | `perl/junderground.pl:254-348` |
| room socket, offer/answer/ice | `public/js/manager/junderground/01_junderground_iife.js:31-73,270-354` |
| deploy and versions | `docs/junderground-vps.md:120-218` |
