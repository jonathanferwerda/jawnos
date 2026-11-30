# Remote desktop wire protocol, v1

**Status:** draft, 2026-11-30. The endpoint is `remote/` (Rust, Windows first);
the viewer is the house's Network panel. This is the contract both sides
implement. It deliberately reuses the picture format and the input vocabulary
the house already speaks, so the viewer's decoder and the controller's queue do
not fork.

**Non-goals for v1:** audio, file transfer, remote shell, unattended access,
multi-monitor, and H.264. They are named so an implementation does not invent
them. The checkpoint carries Motion JPEG over a WebSocket; production may carry
the same messages over the switch's room transport, or a WebRTC data channel.

## 1. Roles and transport

- **Agent** (the controlled endpoint) is the client. It dials out; a customer
  PC never listens on a port.
- **Viewer** (the house) is the server in the checkpoint, or the switch relays
  in production.
- The channel is reliable and ordered. **Text frames are JSON; binary frames
  are a picture.** A WebSocket satisfies this; a reliable, ordered WebRTC data
  channel may carry the same bytes.
- Input MUST be reliable and ordered. A picture MAY be unreliable/unordered:
  every frame is independent and carries a sequence number, so the viewer
  decodes each one and drops stale or missing frames rather than waiting.
- Anything beyond loopback MUST use TLS (`wss://`). The credential is a bearer
  grant in the URL (`?grant=`), one use and short-lived — the switch's room
  pass in production (`jg_room_pass`, `perl/junderground.pl:291`) or a shared
  token in the checkpoint. The agent spends it at the viewer/switch; it never
  reaches the house's private API. The house's peer socket and its signed HTTP
  route are a different transport and stay as they are.
- v1 caps: input batch ≤ 64 KiB (6 MiB when the batch carries an image paste);
  picture ≤ 8 MiB; clipboard image ≤ 4 MiB decoded.

## 2. Handshake

The agent sends `hello` first. The viewer answers `welcome` or `error`. Nothing
else is accepted before `welcome`.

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
- v1 has no file transfer, no shell, no audio, and no unattended access.
- The agent MUST show a visible local indicator while a session is live and
  MUST have a local stop that works without the viewer. Consent (who accepted,
  and the House's accept/decline) is the session flow outside this wire
  protocol.
- The agent SHOULD stop injecting while the local person is using the pointer
  or keyboard, as the house's `local_input_at` rule already does; that is agent
  policy, not something the wire can enforce.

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

- The `--selftest` mode of the agent (a later slice) is the executable half of
  this section: capture N frames, print per-frame timing, and apply a scripted
  batch without a network peer.
