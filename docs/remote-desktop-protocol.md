# Remote desktop wire protocol, v1

**Status:** v1, 2026-12-03 (Windows). The endpoint is `remote/` (Rust, Windows
first); the viewer is the house's Network panel. This is the contract both sides
implement. The one outstanding v1 validation is live `?transport=tcp` and
`turns:` against the switch's coturn and a symmetric-NAT agent (§10.1); the wire
contract itself is implemented. The customer-initiated help flow (§11.4) is
implemented (v0.1.4310; consent/hello ordering v0.1.4343/4347) and verified in a
real Qt WebEngine Browse window on 2026-12-03; the main `jawnos-desktop` shell
re-run is pending, and the switch's 120 s idle room close remains a known limit
for long help sessions. The v1 additions of 2026-12-03 add optional House
branding in `welcome` (§2.1), two-way audio (§4.2) and webcams (§4.3) behind
caps, and the viewer's full-screen/maximize picture. It deliberately reuses the
picture format and the input vocabulary the house already speaks, so the
viewer's decoder and the controller's queue do not fork.

**Non-goals for v1:** file transfer, remote shell, unattended access,
multi-monitor, H.264, and audio/video m-lines. They are named so an
implementation does not invent them. Sound and webcams travel as data-channel
messages (§4.2, §4.3), not as WebRTC tracks; the switch still carries no media.
The checkpoint carries Motion JPEG over a WebSocket; production carries the
same messages over a WebRTC data channel, bound by section 10, with the
switch as the rendezvous only.

**2026-12-12 addendum:** the viewer role has a second implementation. Where
the page's engine has no `RTCPeerConnection` (WebKitGTK on Debian/Ladybird),
the video engine (`jawn-video`, `remote` feature) terminates the data
channel itself: it creates the offer, the page relays offer/answer/ICE over
the room socket unchanged, and JRC1 JSON + Motion JPEG pictures cross
`remote_poll` on the engine control socket. The wire contract above is
unchanged; only the endpoint process differs. Screening and house mesh
calls still need a page peer connection (or the Qt sidecar).

## 1. Roles and transport

- **Agent** (the controlled endpoint) is the client. It dials out; a customer
  PC never listens on a port.
- **Viewer** (the house) is the server in the checkpoint, or the switch relays
  in production.
- The channel is reliable and ordered. **Text frames are JSON; binary frames
  are a picture.** A WebSocket satisfies this directly.
  The WebRTC data channel carries the same logical messages in the chunk
  envelope of §10.
- Input MUST be reliable and ordered. A picture MAY be unreliable/unordered:
  every frame is independent and carries a sequence number, so the viewer
  decodes each one and drops stale or missing frames rather than waiting.
- Anything beyond loopback MUST use TLS (`wss://`). The credential is a bearer
  grant in the URL (`?grant=`), short-lived — the switch's room pass in
  production (`jg_room_pass`, `perl/junderground.pl:296`) or a shared token in
  the checkpoint. It is handed out once: by the House on `GET /invite/<code>`
  for the launcher, or by the switch on `GET /v1/remote/session` for a
  per-token agent (§11). The House revokes it once the agent's contract `hello`
  arrives or the operator presses Stop (§10.1). The agent presents it at the
  viewer/switch; it never reaches the house's private API. The house's peer
  socket and its signed HTTP route are a different transport and stay as they
  are.
- v1 caps: input batch ≤ 64 KiB (6 MiB when the batch carries an image paste);
  picture ≤ 8 MiB; clipboard image ≤ 4 MiB decoded.

## 2. Handshake

The agent sends `hello` first. The viewer answers `welcome` or `error`. Nothing
else is accepted before `welcome`.

A customer-initiated help session is the one exception to "`hello` first":
when its data path opens, before the customer has answered Allow, the agent
sends a consent notice, and `hello` follows only after Allow:

```json
{"type":"consent","state":"pending"}
```

The viewer shows *Waiting for the customer to allow…* on this notice. It is not
a session start: no picture, input, `geometry`, `stats` or Live status may
precede the `hello`. A token/invite session never sends `consent`.

```json
{"type":"hello","version":1,
 "agent":{"id":"a7f3…","name":"Dorinda-PC","os":"windows","arch":"x86_64"},
 "screen":{"w":1920,"h":1080,"scale":1.0,"dpi":96,"monitor":0},
 "caps":["jpeg","input","clipboard","cursor"],
 "fps":15}
```

```json
{"type":"welcome","version":1,"session":"s-…",
 "fps":15,"quality":75,"clipboard":true}
```

- `screen` is the captured monitor in **physical pixels**; `scale` and `dpi`
  are informational. `monitor` is `0` (primary) in v1.
- `caps` is advisory; unknown caps are ignored.
- `fps` is a ceiling, not a promise. `quality` is the JPEG quality, 1–95.
- A version mismatch is `{"type":"error","code":"version",…}` then close 1008.

### 2.1 Branding and media flags in welcome

The viewer may send the House's mark and the Manager's active theme so the
customer-facing panel wears the House it is sharing with. Every field is
optional; an older viewer omits `brand` and the agent keeps its neutral panel.

```json
{"type":"welcome","version":1,"session":"s-…","fps":15,"quality":75,
 "clipboard":true,"audio":true,"camera":true,
 "brand":{"name":"The House",
  "logo":{"w":64,"h":48,"rgba":"<base64 RGBA>"},
  "theme":{"ink":"#111417","panel":"#ffffff","line":"#d7d9de",
           "accent":"#3b7ddd","corner":12}}}
```

- `logo.rgba` is tightly packed, top-down RGBA of `w * h * 4` bytes, already
  scaled by the viewer (the House sends at most 96 px on the long edge). The
  agent draws it directly; it needs no image decoder.
- `theme` is the computed Manager theme as plain colours, plus `corner` in px.
  An empty or unknown colour means "keep the default".
- `audio` and `camera` are what the viewer can service: it plays agent
  microphone audio and shows agent camera pictures. The agent MUST NOT start a
  microphone or camera the viewer did not name. The agent's own `caps` names
  `audio` and `camera` only when the host really has the device.
- The customer's indicator shows the mark, the House name and the theme. It has
  a **Hide** control that minimizes the panel without ending the session (the
  taskbar restores it); Stop and the title-bar close remain the local stop of
  §7.

## 3. Picture

A binary frame is the house's existing Motion JPEG frame, byte for byte
(`perl/Music/03_remote_video.pl:274`; the receiver at `public/js/music.js:7330`):

| offset | size | type | field |
| --- | --- | --- | --- |
| 0 | 4 | u32 LE | magic `0x4D564944`; on the wire `44 49 56 4D` (`D I V M`) |
| 4 | 8 | f64 LE | media time, seconds |
| 12 | 4 | u32 LE | `seq`, strictly increasing per session |
| 16 | n | bytes | a complete JPEG (starts `FF D8 FF`) |

This is **not** raw JVID (the engine's 32-byte big-endian header + RGBA). An
agent MUST send Motion JPEG frames; raw JVID is out of scope here.

- One frame is one full picture. The agent composites the cursor; there is no
  separate cursor event.
- `seq` MUST increase. The viewer drops any frame with `seq <=` the last drawn.
  Missing frames are expected and need no recovery.
- The agent SHOULD skip a frame when nothing changed and MUST NOT queue more
  than two unacknowledged frames.
- The viewer sends `{"type":"ack","seq":n}` at least once per second. If the
  agent sees no ack for 2 s, it reduces its rate.
- When the screen changes size, the agent sends `geometry` before the next
  frame. The next frame's JPEG dimensions MUST match it.
- `{"type":"geometry","screen":{…}}` uses the same fields as `hello.screen`.

## 4. Input

```json
{"type":"input","events":[ … ]}
```

Events are the house's existing vocabulary (`remote_input_apply`,
`lib/JawnOS/Manager/Part28.pm:656-772`), in order:

| `t` | fields | meaning |
| --- | --- | --- |
| `move` | `x`, `y` | absolute pointer, fractions `0..1` of `screen` |
| `move_rel` | `dx`, `dy` | relative move, physical pixels of `screen` |
| `button` | `b` (`left`/`middle`/`right`), `d` (`1`/`0`) | mouse button |
| `wheel` | `dy`, `dx` | scroll; positive `dy` is down, positive `dx` is right |
| `key` | `k` (key spec), `d` (`1`/`0`, optional) | key or combination; no `d` means press and release |
| `type` | `s` | UTF-8 text, ≤ 4096 bytes per event |
| `release` | — | release exactly the keys/buttons this session holds |
| `clipboard_get` | — | ask the agent for its clipboard |
| `clipboard_set` | `kind` (`text`/`image`), `s` or `data`+`mime` | put it on the agent's clipboard |
| `paste` | same as `clipboard_set` | set it, then send Ctrl+V |

Rules:

- The sender coalesces (`pushEvent`): consecutive `move` keeps the last,
  consecutive `move_rel` sums (clamped ±2000 per axis), consecutive `type`
  concatenates (bounded to the last 2000 bytes), and the queue is capped at 300
  events. A receiver MUST still accept an uncoalesced batch.
- The agent MUST clamp again, because a buggy or hostile sender is not bound by
  the controller's rules: `x`,`y` into `0..1`; `dx`,`dy` into ±2000; `k` must
  match `^[A-Za-z0-9_+]{1,40}$`; `s` ≤ 4096 bytes; ≤ 300 events.
- Events in a batch apply in order. Batches are ordered by the transport.
- `release` is the one event that must go through even when the panel is
  switched off; the controller already arranges that.

### 4.1 Key specs

`k` is a name or a combination, never a sentence:

- **Names:** `Escape`, `Return`, `Tab`, `BackSpace`, `Delete`, `Insert`,
  `Home`, `End`, `Prior`, `Next`, `Up`, `Down`, `Left`, `Right`, `space`,
  `Caps_Lock`, `Menu`, `Print`, `Scroll_Lock`, `Pause`, `Num_Lock`, `minus`,
  `equal`, `bracketleft`, `bracketright`, `backslash`, `semicolon`,
  `apostrophe`, `grave`, `comma`, `period`, `slash`, `KP_Enter`, `KP_Add`,
  `KP_Subtract`, `KP_Multiply`, `KP_Divide`, `KP_Decimal`, `KP_0`…`KP_9`,
  `F1`…`F12`, `a`…`z`, `0`…`9`.
- **Modifier keys**, sent with `d`: `Shift_L`, `Shift_R`, `Control_L`,
  `Control_R`, `Alt_L`, `Alt_R`, `Super_L`, `Super_R`.
- **Combinations:** `ctrl`, `alt`, `shift`, `super` joined by `+` with one
  name, e.g. `ctrl+alt+t`, `ctrl+v`, `super+e`. `super` is the Windows key.
- Unknown names are ignored, never executed.

The agent maps `type` to Unicode injection (`KEYEVENTF_UNICODE`) so text
respects the target layout and accents, and `key`/combinations to
**scancodes** (`KEYEVENTF_SCANCODE`) so the physical key matches what the
controller pressed. `release` releases only the session's held keys and
buttons, never the local user's.

### 4.2 Audio

Audio is optional and gated by the `audio` cap on both sides. It rides the same
reliable, ordered data channel as input and pictures; the switch never sees it.
The format is **16 kHz mono signed-16-bit little-endian PCM**, sent as base64 in
JSON. One chunk is at most 50 ms (1 600 bytes of PCM).

| direction | message |
| --- | --- |
| either starts a direction | `{"type":"audio","channel":"to-agent"\|"from-agent","action":"start"}` |
| either stops it | `{"type":"audio","channel":…,"action":"stop"}` |
| a chunk | `{"type":"audio","channel":…,"rate":16000,"channels":1,"format":"s16le","pcm":"<base64>"}` |

- `to-agent` is the viewer's microphone played on the agent's speaker;
  `from-agent` is the agent's microphone played on the viewer. They are
  independent.
- The agent MUST NOT open a microphone or speaker before Allow (§7), and MUST
  answer `unsupported` when the viewer asked for a direction the host lacks.
- The agent validates the base64, the length (even, non-empty, at most one
  chunk) and the format before playing. A malformed chunk is dropped, not fatal.
- Playback is best-effort: a full queue drops a chunk rather than delaying the
  screen or the input backlog.

### 4.3 Webcams

A camera picture is one logical `JRC1` message of **kind 2** (§10.3). Its payload
is a 13-byte header then one independent JPEG:

| offset | size | type | field |
| --- | --- | --- | --- |
| 0 | 4 | bytes | magic ASCII `JCAM` (`4A 43 41 4D`) |
| 4 | 1 | u8 | source: `0` agent camera, `1` viewer camera |
| 5 | 4 | u32 LE | `seq`, increasing per source and direction |
| 9 | 2 | u16 LE | width |
| 11 | 2 | u16 LE | height |
| 13 | n | bytes | a complete JPEG (starts `FF D8 FF`) |

Control is JSON, gated by the `camera` cap:

```json
{"type":"camera","channel":"from-agent","action":"start"}
{"type":"camera","channel":"to-agent","action":"start"}
```

- `from-agent` asks the agent to run its webcam and send kind-2 source `0`
  pictures; `to-agent` tells the agent the viewer is sending its own camera as
  source `1`, which the customer's indicator previews. `stop` ends each.
- The agent selects the default camera, prefers a JPEG output, and falls back to
  RGB32 and JPEG encoding. At most two frames wait; a full queue drops the
  newest rather than delaying input.
- The customer's panel shows the viewer camera only while `to-agent` is on, and
  clears it on stop or session end.
- A missing camera answers `unsupported`; the viewer keeps the button off and
  says so.

## 5. Clipboard

Explicit events only; there is no automatic sync. An agent that does not
implement the clipboard MUST omit the `clipboard` cap, answer clipboard events
with `unsupported`, and a viewer MUST NOT send them without the cap. The 6 MiB
image-paste batch allowance applies only to a viewer that saw the cap.

- `clipboard_get` → the agent answers once:

```json
{"type":"clipboard","kind":"text","text":"…"}
{"type":"clipboard","kind":"image","mime":"image/png","data":"<base64>"}
{"type":"clipboard","kind":"error","error":"that image is too large to bring over"}
```

- `clipboard_set` and `paste` carry `kind`, `s` (text) or `data`+`mime`
  (image). The agent MUST reject an image over 4 MiB decoded.
- `paste` writes the clipboard, waits 50–80 ms for the selection owner, then
  sends Ctrl+V. If it cannot write, it answers `error`.

The Windows agent implements the **text** half in v1 and advertises
`clipboard`; it does not advertise or carry images. On an image clipboard its
`clipboard_get` answers the `kind:"error"` frame naming the build:

```json
{"type":"clipboard","kind":"error","error":"image clipboard is not available in this build"}
```

and `clipboard_set`/`paste` with `kind:"image"` answer the ordinary error
frame with the same words:

```json
{"type":"error","code":"unsupported","message":"image clipboard is not available in this build"}
```

Text is preserved byte for byte (no CRLF rewriting) and an agent refuses text
over **1 MiB** with `too_large`; the 64 KiB input-batch cap (§4) binds earlier
for inbound text. A build without a clipboard (the non-Windows test harness)
answers `clipboard_get` with a `kind:"error"` frame and refuses writes, rather
than advertising a clipboard it cannot service. `paste` is still
set-then-Ctrl+V, and it lifts any key it left held even if the injection fails.

## 6. Control, errors and liveness

| type | direction | meaning |
| --- | --- | --- |
| `ack` | viewer → agent | `{"seq":n}`; bounds in-flight frames |
| `ping` / `pong` | either | `{"at":ms}`; every 10 s, close after 30 s silent |
| `pause` / `resume` | viewer → agent | stop/resume pictures; input still applies |
| `stop` | either | end the session, then close 1000 |
| `geometry` | agent → viewer | the screen size changed |
| `stats` | agent → viewer | every 5 s: `fps`, `kbps`, `capture_ms`, `encode_ms`, `queue`, `seq` |
| `error` | either | `{"code":…,"message":…}`; codes: `auth`, `version`, `unsupported`, `too_large`, `internal` |

Close codes: `1000` normal, `1008` auth/version/policy, `1011` internal.

## 7. Security and consent

- The agent validates every field and ignores unknown message types and event
  types. It rejects an oversized batch, an out-of-range key spec, or an image
  over the cap rather than guessing.
- v1 has no file transfer, no shell, and no unattended access. Sound and
  webcams are capability-gated data-channel media (§4.2, §4.3), not new
  transports; a host without either still gives a complete screen session.
- The agent MUST show a visible local indicator while a session is live and
  MUST have a local stop that works without the viewer. Consent (who accepted,
  and the House's accept/decline) is the session flow outside this wire
  protocol.
- The Windows endpoint implements that customer side (`remote/agent/src/consent.rs`,
  `remote/agent/src/ui.rs`): before the room is dialled, a native message box
  asks "Allow <house> to view and control this screen?" (Allow/Deny), naming the
  House from the room URL's handle and the room from the URL path. Deny exits
  cleanly without connecting, answering an offer, or capturing. Allow joins, and
  the switch `hello`'s verified `subject` upgrades the name in a small
  always-on-top indicator with a Stop button;
  Stop tells the viewer `{"type":"stop"}`, closes the data channel and the room
  with `bye` and close `1000`, releases any held input, stops capture and exits.
  Closing the indicator is the same stop. The room pass is never shown and
  never named in a window. `--consent=none` (`--headless`) joins without asking,
  for tests and automation; the prompt is refused off Windows rather than
  skipped silently.

- **Customer-initiated help has a second, stricter gate.** The installed app's
  **JawnOS Remote Help** (`remote-agent --help`, or a plain no-argument Windows
  launch) asks the public switch for a one-use code, shows the code large, and
  joins the waiting room without asking the local person first — the customer
  already started the flow. The question moves to **Allow remote control from
  <House name>?** when the House joins, with a literal **Allow remote control**
  button and **Deny**; the name comes from the switch room `join`/`hello` frame
  (`name`, then `subject`/`handle`). Capture and input MUST NOT start before
  Allow, and the agent MUST NOT send the contract `hello` before Allow either:
  the House viewer goes **Live** and starts its `test` desktop row on that
  `hello`, so it waits for consent. When the data channel (or the older data
  relay) opens, the agent sends `{"type":"consent","state":"pending"}` and
  holds the `hello`; the House viewer shows *Waiting for the customer to
  allow…* until the `hello` arrives. The channel stays responsive and carries no
  contract bytes other than that notice. A `welcome` that arrives
  first only records the requested capture configuration, and an `input` batch
  is ignored. Allow sends the held `hello`, then the viewer's `welcome` starts
  capture/input and the indicator with Stop; Deny, Stop, Cancel or a closed
  code window sends `{"type":"stop"}` where a channel exists, then `bye`, and
  exits sharing nothing. The code and the agent grant are one-use and live five
  minutes; a room socket that drops before the data channel is reported as
  "open the app again", never retried. Nothing is persisted between launches.
  See §11.4.
- The agent SHOULD stop injecting while the local person is using the pointer
  or keyboard, as the house's `local_input_at` rule already does; that is agent
  policy, not something the wire can enforce. The Windows agent does this: it
  reads `GetLastInputInfo` (polled at most every 250 ms) and treats local input
  newer than 500 ms as active. It records the tick of its own injected batch
  and ignores that tick: `SendInput` updates the same clock, so without this the
  agent would mistake its own keystroke for the customer typing and drop the
  next half second of a fast word. A genuinely later local event still yields. While active it skips `move`, `move_rel`,
  `button`, `wheel`, `key` and `type`, and skips the Ctrl+V half of `paste`; it
  still applies `release`, still reads/writes the clipboard (`clipboard_get`,
  `clipboard_set`, and the write half of `paste` are not injection), and the
  loop keeps handling `stop`, `ping`/`pong`, `ack`, `stats` and `geometry`. The
  skipped events are dropped, not queued, so the person's own input wins and no
  backlog fires when they stop.

## 8. Mapping to what the house already does

| House today | This contract |
| --- | --- |
| socket envelope `{app:"server", type:"remote_input", remote_uuid, events}` | `{"type":"input","events":…}`; the session replaces `remote_uuid` |
| HTTP fallback `POST /manager/remote_input/send` | unchanged for peers; the agent transport replaces the peer socket only |
| `remote_input_apply` clamps and coalescing | the reference for §4; the agent repeats the clamps |
| Motion JPEG frame (`03_remote_video.pl:274`) | byte-identical §3, so the existing receiver draws it |
| clipboard reply `{kind,text}` / `{kind,image,mime,data}` | §5, same fields |

The controller's sender is a one-line change: `socketSend` builds
`{type:"input", events}` for the agent socket instead of the peer envelope.
`browser_tab_id`, `remote_uuid`, `probe`/trace are house-side details and do
not appear on the agent wire in v1.

## 9. Versioning and conformance

- `version` is an integer. Unknown message types, event `t` values and caps are
  ignored, so a newer sender does not break an older receiver. A breaking
  change increments the version; a v1 viewer MAY refuse anything else.
- Conformance vectors (both sides should have a test with these):

Header for `media = 12.5`, `seq = 2`, before the JPEG bytes:

```
44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00
```

One input batch:

```json
{"type":"input","events":[
  {"t":"move","x":0.5,"y":0.25},
  {"t":"button","b":"left","d":1},
  {"t":"button","b":"left","d":0},
  {"t":"type","s":"hello"},
  {"t":"key","k":"ctrl+v"}
]}
```

- **`remote-agent --selftest [--frames N] [--json]`** is the executable half of
  this section: the checks run with no network, no injection and no socket. On
  any host it checks the §9 frame-header vector, the sample input batch (the
  five events above), and both §10.4 chunk vectors (a single-chunk JSON `msg` 7
  that reassembles to `{"type":"welcome",…}`; a §3 picture split across two
  `msg` 8 chunks that reassembles to one `DIVM` frame).
  It prints one `ok <name>` line per check and a final `selftest: N checks ok`,
  and exits 0 (1 on a conformance failure); `--json` prints one JSON object.
  On Windows it also captures N frames (default 60) from the primary monitor
  and reports capture/encode timings; elsewhere it prints
  `capture skipped: needs a Windows host` and still exits 0.

## 10. Transport binding: WebRTC data channel (v1 production)

The switch is the rendezvous, never a viewer (`remote/agent/TRANSPORT.md`): its
room socket relays only `offer`, `answer`, `ice`, `bye`, `video` and `broadcast`,
each at most 32 768 bytes, and refuses every other type and all binary. So the
desktop itself rides a WebRTC data channel that the switch helps two peers
establish. The checkpoint transports (`--serve`, the House-local relay) are
unchanged; this section is how §2–§6 travel in production.

### 10.1 Signaling over the room socket

| step | kind | body |
| --- | --- | --- |
| viewer offers | `offer` | `{"type":"offer","sdp":"<SDP>"}`, `to` optional |
| agent answers | `answer` | `{"type":"answer","to":"<viewer jti>","sdp":"<SDP>"}` |
| either sends ICE | `ice` | `{"type":"ice","to":"<peer jti>","candidate":{…}}` |
| viewer ends | `bye` | `{"type":"bye","to":"<agent jti>"}` |

- A newcomer is told no other peer's jti until that peer speaks, and `join` is
  broadcast only for a peer that arrives later. So the viewer broadcasts its
  offer (`to` omitted, so every other socket in the room receives it) and need
  not know the agent's jti first. The agent learns the viewer's jti from the
  offer's `from_jti` and addresses its answer and ICE with `to`. A viewer that
  already knows the agent's jti MAY address the offer instead.
- ICE candidates MAY be broadcast or addressed. A receiver ignores an
  envelope from a jti it is not in session with.
- **The viewer is always the offerer and creates the data channel.** The agent
  never offers. It answers the first offer it receives and ignores another while
  a session is live.
- `candidate` is the browser's `RTCIceCandidate.toJSON()` object, for example
  `{"candidate":"candidate:…","sdpMid":"0","sdpMLineIndex":0}`. An empty
  `candidate.candidate` means end-of-candidates. A sender without an `sdpMid`
  sends `null`; a receiver treats a missing or null `sdpMid` as `"0"`.
- The SDP MUST describe one `application` m-line that supports
  `webrtc-datachannel`. No audio or video m-line is offered in v1.
- ICE servers come from the room `hello`'s `ice_servers` when it is not empty;
  otherwise from the viewer's configured list. A public STUN server is the
  default. When the hello supplies a relay URL with a username and credential,
  the agent allocates a relay of its own (`remote/agent/src/turn.rs`): Allocate
  with `REQUESTED-TRANSPORT` UDP, the 401 realm/nonce challenge, MESSAGE-INTEGRITY
  (HMAC-SHA1 over the long-term key), then CreatePermission, ChannelBind,
  Refresh, and Send/Data/ChannelData framing. The resulting `typ relay`
  candidate is added to str0m and advertised in the SDP answer; str0m's
  transmits for that candidate are wrapped for the TURN server and peer traffic
  is unwrapped back into its receive path with the relay as the destination. The
  host and STUN paths are unchanged and a TURN failure is not fatal: the agent
  falls back to them and names the skipped relay URL once on stderr. Credentials,
  the realm, the nonce and the derived key are never logged.
- **The relay client-server path follows the URL.** Plain `turn:` is UDP, or TCP
  with `?transport=tcp`; `turns:` is TLS over TCP (port 5349 by default). The
  relay to peers is UDP in every case: `REQUESTED-TRANSPORT` stays 17, so the
  advertised `typ relay` candidate is unchanged. Over a stream, STUN messages
  are framed by their header length and ChannelData by its explicit length plus
  4-byte padding (RFC 8656 §3.1, §12.5). Every relay URL with credentials is
  tried in preference order — UDP, then TCP, then TLS — and a failed allocation
  falls through to the next, then to host/STUN.
- TLS verifies the server certificate and hostname against the platform trust
  store (schannel on Windows, OpenSSL elsewhere); `--turn-insecure` skips both
  for a lab switch and is never needed for a public CA. A private CA can be
  supplied as an extra PEM anchor in code (`TurnOptions::roots`), but there is no
  CLI flag for it yet.
- **`--turn-pin <hex-sha256>`** pins the TURN server's leaf certificate: the
  expected SHA-256 of the leaf certificate DER, checked after the `turns:` TLS
  handshake. The platform chain and hostname checks above still run
  first; a mismatch fails that relay and falls through to the next URL, then to
  host/STUN. `--turn-insecure` ignores the pin and says so once on stderr. The
  pin and the credentials are never logged.
- What remains for the relay: live validation of `?transport=tcp` and `turns:`
  against the switch's coturn and a symmetric-NAT agent (it needs the live
  switch). The allocation, permissions and channels are refreshed on a timer.
- The room socket is signaling only: once the data channel opens neither side
  sends relayed JSON. The switch closes an idle socket after 120 s
  (`remote/agent/TRANSPORT.md` §2), so both sides keep it alive. The agent sends
  a WebSocket `Ping` every 30 s; the switch's `Pong` is ordinary traffic and
  does not change the 120 s idle rule. A browser cannot send a protocol `Ping`,
  so the viewer sends `{"type":"video","want":"off"}` every 30 s instead —
  `video` is a relayed kind, `want` names no media action, the switch accepts on/off, and the agent ignores
  it. `to` names the agent's jti when known, so the no-op reaches only it.

- **The pass is revoked after the handshake.** Once the agent's contract `hello`
  arrives over the data channel, the viewer calls the House's revoke route; the
  House revokes the pass `jti` at the switch. The switch then closes the agent's
  signaling socket. The agent treats that close as non-fatal while the data
  channel is live (`room_closed` in `remote/agent/src/room.rs`), and the viewer
  drops its idle room socket; the desktop continues peer to peer.

### 10.2 The channel

- Label `jawnos-remote`. The viewer creates it with `ordered: true` and neither
  `maxRetransmits` nor `maxPacketLifeTime`: reliable and ordered. The agent
  accepts the first channel with that label and closes any other.
- One channel carries both JSON and pictures in v1. The picture `seq` (§3) still
  lets the viewer drop stale frames. A separate unordered picture channel is a
  later optimisation and MUST NOT be assumed.
- When the channel opens the agent sends `hello` (§2) as its first logical
  message; the viewer answers `welcome`. Nothing else is accepted before
  `welcome`. A help session instead sends `{"type":"consent","state":"pending"}`
  first and holds the `hello` until Allow, so the viewer's Live starts on the
  `hello`, not on the channel opening.
- A peer connection that has not opened its channel within 15 s is reported in
  the viewer's status line and abandoned. The viewer re-offers only on an
  explicit Start.

### 10.3 Chunk envelope

An SCTP message size is implementation-defined, and browsers cap it far below
the 8 MiB picture cap, so every logical message — JSON or picture — is sent as
one or more binary chunks carrying at most 16 384 bytes of payload.

| offset | size | type | field |
| --- | --- | --- | --- |
| 0 | 4 | bytes | magic ASCII `JRC1` (`4A 52 43 31`) |
| 4 | 1 | u8 | `kind`: `0` JSON text, `1` picture frame, `2` webcam frame |
| 5 | 4 | u32 LE | `msg`: per sender, strictly increasing, wraps at 2^32 |
| 9 | 2 | u16 LE | `part`: 0-based index |
| 11 | 2 | u16 LE | `parts`: total, `1..1024` |
| 13 | n | bytes | payload, `1..16384` |

- `msg` numbers logical messages per sender across both kinds, so two messages
  in flight never share an id. It need not start at 1.
- A sender does not interleave two logical messages of the same `kind`: it
  finishes `msg` n before starting n + 1. It MAY interleave a picture with a
  JSON message, so the viewer keeps drawing while a large paste is in flight.
- A receiver reassembles by (`kind`, `msg`) and delivers a logical message only
  when every part in `[0, parts)` has arrived. It drops the whole message on a
  `parts` that disagrees with the first chunk, a `part >= parts`, a payload over
  16 384 bytes, or a gap at the end. A newer `msg` of the same kind abandons an
  incomplete older one.
- A completed `kind 1` message is exactly one §3 frame (its 16-byte header and
  the JPEG), possibly split across chunks. A completed `kind 2` message is one
  §4.3 `JCAM` message (13-byte header and JPEG). A completed `kind 0` message is
  UTF-8 JSON, one §2–§6 message, at most 6 MiB (the image-paste batch).
- v1 sends no bare text data-channel messages: a chunked JSON message is the
  only form. The `--serve` WebSocket transport keeps its plain text and binary
  frames.

### 10.4 Conformance vectors

A single-chunk JSON message (`msg` 7) whose payload starts `{"type":"welcome"`:

```
4A 52 43 31 00 07 00 00 00 00 00 01 00 7B 22 74 79 70 65 22 3A 22 77 65 6C …
magic       kind msg      part  parts  payload
```

A picture frame split in two (`msg` 8, `part` 0), whose payload starts with the
§3 frame:

```
4A 52 43 31 01 08 00 00 00 00 00 02 00 44 49 56 4D …
magic       kind msg      part  parts  §3 frame bytes
```

The two headers are 13 bytes. The vector is order-checked the same way as §9:
a decoder that reassembles the first into `{"type":"welcome",…}` and the second
into a frame with the `DIVM` magic passes.

## 11. Front door: House address, code and session

The customer never types a switch room URL or a pass. They type the **House
address** and a short **invite code**, and the launcher builds the invite URL
(§11.1). The customer site may instead hand them a per-token agent build that
fetches its own session (§11.3). The switch is still the rendezvous; §10 is
unchanged.

### 11.1 The House address (v0.1.4220)

- The customer types the House address, not the switch room URL. The House
  derives it once with `remote_house_origin`
  (`lib/JawnOS/Controller/manager_misc2.pm:1653`): the crest origin (the
  configured domain, else this machine's LAN address on the working port),
  falling back to the request base only when it has neither.
- `action_9302` returns it as `house_address`
  (`lib/JawnOS/Controller/manager_misc2.pm:1182`), and `remote_invite_create`
  builds `<address>/invite/<code>` from it
  (`lib/JawnOS/Controller/manager_misc2.pm:1677`).
- The launcher accepts only that address and the code: it builds
  `https://<address>/invite/<code>` and upgrades a plain `http://` except for a
  loopback House (`remote/launcher/src/lib.rs`). It never accepts a switch
  `wss://` room URL or a pass.
- The operator card labels the field **"Give the customer this address"** with a
  **Copy** button; the direct-agent block below it is separately labelled
  ("Give the agent this address", "Copy agent address") so the two addresses
  cannot be confused (`templates/apps/remote.html.ep:55`).
- It fixes a failure: the desktop shell opens the page at a loopback base, so
  the old card built `https://wss:/invite/<code>` and the fetch failed.
- `t/551` pins the helper, the start reply, the invite origin, the card fields
  and the viewer wiring.

### 11.2 Operator generate / pending / confirm (v0.1.4223)

The House half is a **Remote access** control in the appointment Connect group;
the three routes are in `lib/JawnOS/Controller/manager_misc2.pm`.

| step | route | what it does |
| --- | --- | --- |
| generate | `POST /manager/remote_access/generate` (`action_9307`) | mints a room and one-use pass, registers an eight-character CSPRNG code with the switch, keeps only where the code belongs |
| pending | `GET /manager/remote_access/pending` (`action_9308`) | merges the House's own `remote_access` rows with the switch's waiting list |
| confirm | `POST /manager/remote_access/confirm` (`action_9309`) | joins the room the agent already sits in and returns the viewer's grant |

- The panel shows the code with **Copy** and **Read aloud**, beside a **Waiting**
  list.
- **Confirm** joins the room the agent already sits in and opens the existing
  Remote screen viewer pre-filled, so there is one viewer to maintain.
- **Pending** merges the House's own rows with the switch's list and falls back
  to the local rows when the switch cannot answer. **Confirm** stays disabled
  until the switch reports the code redeemed, so the operator cannot join an
  empty room.
- No pass is stored or returned by the House: the switch holds it for the
  one-time download. The revoke id lives in the `remote_access` row, so Confirm
  does not scan revoke rows.
- `t/520` covers the three routes, the code, the panel and its Confirm guard.

### 11.3 The session token (v0.1.4225)

- The switch answers `GET /v1/remote/session?t=<token>` with the room and
  one-use pass it holds for a spent code.
- The agent reads the token from its own filename
  (`JawnOS-Remote-Agent-<token>.exe`) or `--session`; a plain `remote-agent.exe`
  never fetches. An explicit `--room`/`--pass` wins.
- The fetch is a small blocking HTTPS `GET` before the tokio runtime, reusing
  native-tls; the token is short-lived and bound to the address that spent the
  code, and the pass is never logged (`remote/agent/src/session.rs`).
- The agent then joins the room exactly as before (§10.1).
- Its eight unit tests live in `remote/agent/src/session.rs`.

### 11.4 Customer-initiated help (v0.1.4310; consent ordering v0.1.4343/4347)

A customer with no House of their own asks the **switch** for help, without a
House address and without a per-token download:

```http
POST /v1/remote/help HTTP/1.1
Host: thejunderground.com
Content-Type: application/json

{}
```

```json
{"ok":true,"code":"ABCD1234","room":"help/help-<hex>",
 "agent_ws":"wss://thejunderground.com/v1/rooms/help/help-<hex>/ws?grant=<pass>",
 "agent_pass":"<pass>","expires":1700000000,"handle":"help"}
```

- The mint is anonymous and rate-limited; the code is eight characters, lives
  five minutes, and works once. The agent grant is one-use too.
- The app shows the code large with the warning *Read this code to the person
  helping you. Only give it to someone you called.* (`remote/agent/src/help.rs`,
  `remote/agent/src/ui.rs`).
- It dials the exact `agent_ws` with `agent_pass` (the minted URL keeps its
  own grant and query; a second grant is never stacked), exactly as §10.1
  describes. It does **not** set a 60 s offer deadline: the customer may take
  minutes to read the code out, so the room is kept alive until the House
  joins.
- The room socket can answer **404** while the room is not joinable, and
  **410** after the code's life. The app opens the code window before the first
  dial, retries 404 (and a transient network failure) every two seconds until
  the mint's expiry, keeps Cancel responsive during the wait, and treats 410 as
  final. A `bye`/close is sent if Cancel lands after the socket opened. (The
  live switch's help join was fixed on 2026-12-03; the two-second retry remains
  for a transient 404 or network failure.)
- The operator enters the code in the `test` appointment's **Connect →
  Remote access → Connect to a customer** (or the Remote screen's field); the
  House signs `POST /v1/remote/help/redeem` (`POST /manager/remote/help` on the
  House) and joins as the viewer. The switch's `join`/`hello` frame carries the
  House `name`, so a customer can compare it with the person they called. The
  app asks
  **Allow remote control from <House name>?** with a literal **Allow remote
  control** button and **Deny**.
- **Nothing is captured, injected or announced before Allow.** The agent opens
  the data channel and answers signaling, sends
  `{"type":"consent","state":"pending"}` when it opens, and does not send the
  contract `hello` until the customer answers Allow. The House viewer shows
  *Waiting for the customer to allow…* on the consent notice, and goes Live and
  starts its `test` desktop row only on the `hello`, so a viewer that opens the
  channel early waits at its consent/Live boundary. A `welcome` that
  arrives first (only possible from a misbehaving viewer) stores the capture
  configuration (or waits to send a `--jpeg` picture); an `input` batch is
  dropped. Allow sends the held `hello`; the viewer's `welcome` then starts the
  capture, the input path and the visible Stop indicator.
- Deny, Stop, Cancel or closing either window sends `stop` (when a data path
  exists), closes with `bye` and normal close `1000`, and exits. Nothing is
  persisted; each launch mints a new code.
- If the room socket drops before the data channel, the app exits with the
  one-use message (*Open the app again for a new code*), not a retry.
- The app calls only the switch. No House address is accepted or stored, and
  the code, pass and granted URL are never printed.
- The mode is `--help`; `--usage` prints the flag list. A no-argument Windows
  launch of a plain (untokened) `remote-agent.exe` defaults to help, which is
  what the Start-menu shortcut starts. The per-token build keeps its filename
  and its `--session`/filename fetch from §11.3.
- **Known limit (2026-12-03):** the switch closes an idle room socket after
  120 s. The data channel can outlive the signaling socket, but the e2e saw one
  help run end at that boundary, and the viewer's keepalive did not prevent it
  in one run. Long help sessions need the room/keepalive fix.
- **Verification (2026-12-03):** the flow passed in a real Qt WebEngine Browse
  window (PySide6 6.11.2): before Allow the viewer showed *Waiting for the
  customer to allow…* with no picture and no `test` start row; Allow produced
  Live/frames/input, and the `test` row started only after Allow; the stale
  *The agent stopped answering.* cleared on resume; Stop closed the row; a
  second launch used a new code and the spent code returned `not_found`. The
  main `jawnos-desktop` shell was not navigated (it restarted when pointed at
  the dev House), so a main-shell re-run remains.
