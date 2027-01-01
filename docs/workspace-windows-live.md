# Per-window live view

A host page streams **one** Manager window's picture to a guest page on another
machine, and the guest's pointer, wheel and keys come back to that same window.
It is the smaller half of [Remote screen](remote-desktop-protocol.md): the
transport is the house's ordinary Manager websocket and an HTTP relay, not the
remote desktop's WebRTC data channel.

- Host: a normal Manager page calls `jawnosWindowShareHost(winId, shareId)`.
- Guest: `GET /manager/window_share?share=<share>` on the **host's** server.
  The page is a real Manager desk with the shared picture preloaded as a window.

## Roles and transport

| side | socket | registry |
| --- | --- | --- |
| host page | its ordinary Manager socket, app `server` | `$gb::ws->{'server'}->{tab}` |
| guest viewer | one socket, `app=<share>` and `remote=yes` | `$gb::remote_ws->{<share>}->{tab}` |

The guest page is marked remote by two layout globals, `ws_remote` and
`ws_remote_app` (`templates/layouts/manager.html.ep`). `public/js/manager/websocket.js`
appends `remote=yes` only when `ws_remote` is true and, when `ws_remote_app` is
set, opens that one app instead of the desk's `server`, `tab` and `music`
sockets. Both are empty on every ordinary page, so ordinary pages connect
exactly as before; the remote page never uses multiplex, because a mux socket
registers as `server`, not as the share.

Frames travel host → HTTP → **websocket worker** → guest:

```text
host page  --POST /manager/window_share/frame-->  manager worker
                                                    |
                                     Websocket::send(share, {...})
                                                    |
                                     websocket_sender: remote_only=yes
                                                    |
                                     $gb::remote_ws->{share}->{tab}
```

Input travels guest → HTTP → **websocket worker** → the host's own socket:

```text
guest page --POST /manager/window_share/input--> manager worker
                                                    |
                                     cache: share -> host tab
                                                    |
                                     Websocket::send('server', { destination => host tab })
                                                    |
                                     $gb::ws->{'server'}->{host tab}
```

The share → host record lives in the cache under
`app=__president, context=window_share, subcontext=<share>`. That context is
house-wide (`cache_context_shared`), because the announcement and the input POST
are separate requests and the guest may be a different device. The record is
written when the host announces `begin` and deleted on `end`; its warranty is
two hours.

## Routes

| method | path | action | purpose |
| --- | --- | --- | --- |
| GET | `/manager/window_share` | `action_48601` | the guest viewer page (citizen; `share` required) |
| POST | `/manager/window_share/frame` | `action_48602` | host posts one JPEG; relayed to the share's remote watchers |
| POST | `/manager/window_share/input` | `action_48603` | guest posts an input batch; relayed to the host tab |
| POST | `/manager/window_share/watch` | `action_48604` | host announces `begin`/`end`; viewer says `join`/`leave` |

All four are citizen-only, the same second lock Remote screen uses.

### HTTP payloads

`POST /manager/window_share/frame`

```text
share=<share>&host=<host tab id>&seq=<n>&w=<px>&h=<px>&jpeg=<base64 JPEG>
```

- `host` must equal the tab recorded by `begin`; a frame from any other tab is
  refused, so the share cannot be fed by a page that did not announce it.
- The base64 body is bounded at 2 900 000 characters and the decoded JPEG at
  **2 MiB**; it must start `FF D8 FF`. A frame under 50 ms after the last one is
  dropped (`too fast`), which caps the stream near 20 fps (the host asks for 8).

`POST /manager/window_share/input`

```text
share=<share>&events=<JSON array>
```

- At most **300 events**, at most 64 KiB of JSON. Non-hash entries are dropped.
- The batch is relayed in order; the host applies it.

`POST /manager/window_share/watch`

```text
host:   share=<share>&host=<tab>&state=begin|end&window=<id>&title=<text>&rect={"x":..,"y":..,"w":..,"h":..}
viewer: share=<share>&state=join|leave&viewer=<tab>
```

- `begin` records the share and broadcasts a `window_share_watch` begin to the
  share's remote watchers; a second `begin` from the same tab refreshes it, and
  a different tab is refused.
- `end` deletes the record and broadcasts `window_share_watch` end.
- `join`/`leave` push `window_share_watch` to the recorded host tab.

### Websocket messages

| type | direction | fields |
| --- | --- | --- |
| `window_share_frame` | server → guest | `share`, `seq`, `w`, `h`, `jpeg` |
| `window_share_watch` | server → guest or host | `share`, `state` (`begin`/`end` or `join`/`leave`), `window`, `title`, `rect`, `name`, `viewer` |
| `window_share_input` | server → host | `share`, `events` |

The frame message is relayed with `remote_only => 'yes'`, so `websocket_sender`
skips `$gb::ws` entirely and walks only `$gb::remote_ws->{<share>}`. The input
and viewer-watch messages carry `destination => <host tab>` and **no**
`remote_only`, so the normal send path reaches the host page's `$gb::ws` socket.

`public/js/manager/websocket/01_message_handler.js` hands any message whose type
starts `window_share_` to `jawnosWindowShareViewPushed` and/or
`jawnosWindowShareHostPushed` when those globals exist. An ordinary desk defines
neither and pays nothing.

## Host API (`public/js/manager/window_share_host.js`)

```js
// Capture one window and start streaming it.
var share = jawnosWindowShareHost(winId, shareId, {
    fps: 8, quality: 0.6, maxWidth: 1920,
    onError: function (message) { /* capture denied or failed */ }
});
// winId: an element, an element id, a data-window-id, or a selector.
// shareId may be omitted; a random [A-Za-z0-9_-]{8,64} one is minted.
// opts.host defaults to sessionStorage.browser_tab_id.

jawnosWindowShareStop(share);   // stop capture, release the track, tell every side

jawnosWindowShareInvite(share, { name: 'guest' }).then(function (url) {
    // url is the host's /box_office/<uuid>?s=...&next=/manager/window_share?share=...
    // Give it to the guest machine (QR, copy, message).
});
```

- Capture uses `navigator.mediaDevices.getDisplayMedia({ video, preferCurrentTab:
  true, selfBrowserSurface: 'include' })`.
- Only the element's `getBoundingClientRect()` is drawn to an offscreen canvas.
  For the current-tab surface the mapping is the viewport-to-video scale. If the
  person picks a whole screen in the browser's picker the picture still arrives,
  but the rectangle mapping is approximate; the call asks for the current tab.
- A visible `Sharing this window` bar carries a Stop button and the viewer count.
  The shared element also gets a red outline.
- `jawnosWindowShareHostPushed` applies input: fractions map through the current
  rectangle, `document.elementFromPoint` picks the target, and pointer/mouse/
  wheel/key events are dispatched. `type` inserts text into the focused field
  (or reaches page keyboard handlers when no field has focus); Backspace,
  Delete and Enter do the expected edit in a focused field. Synthetic key events
  do not trigger browser-level shortcuts.

The host script is in the core bundle (`/js/manager/window_share_host.js`), so the
window menu can offer **Share live** on any Manager page. Calling nothing costs nothing.

## Guest API (`public/js/manager/window_share_view.js`)

The viewer is plain: no API to call. It reads `data-window-share` from its own
markup, sends `join`, draws `window_share_frame` messages on its canvas (newest
`seq` wins), shows the host name and title from `window_share_watch`, and sends
coalesced input batches (≤300 events, flushed every 40 ms):

```text
{ t:'move', x, y }          fractions 0..1 of the picture
{ t:'button', b, d }        left/middle/right, down 1 / up 0
{ t:'wheel', dx, dy }
{ t:'type', s }             printable text
{ t:'key', key, code, d }   any other key, with KeyboardEvent fields
```

Leave sends `leave`; `pagehide` and a hidden tab do the same; a visible tab and a
20-second timer re-send `join` so a host that announces late is picked up.

## The ticket / `next` decision

The guest cannot authenticate to the host's `/manager/window_share`. It opens the
host's page with a **one-use citizen ticket** minted by the host:

1. The host asks `GET /manager/qrcode_generator?privilege=citizen&warranty=-2h&next=<local path>`.
   `qrcode_generator` appends `next=` to the ticket URL only when the value passes
   `window_share_next_ok`.
2. The guest opens `https://<host>:<port>/box_office/<uuid>?s=<secret>&next=<local path>`.
   `GET /box_office/:uuid` accepts the ticket, sets the citizen session and
   renders the redirect screen; for a citizen it sets `redirector` to
   `$base_url . $next` instead of `$base_url . '/manager'`. A request that
   already carried an approved session skips the redirect screen and gets a
   direct redirect to the same destination (the access log still records it).
3. `next` is checked **twice** — at the mint and again at the redirect — because
   the URL is the visitor's to edit.

`window_share_next_ok` (`lib/JawnOS/Manager/Part12.pm`) accepts only a local path:

```text
\A/manager/(?![/\\])[A-Za-z0-9._~%/?=&:@+\-]*\z    (≤ 2048 bytes)
```

It rejects a scheme, a host, a protocol-relative `//`, whitespace/control bytes
and backslashes. A crafted `next=https://evil.example` is dropped and the pass
lands on `/manager` as before. The redirect also prepends the ticket's own
`$base_url`, so even a path that looks like a URL stays on the host.

If the host cannot mint a ticket (a non-citizen session, a ticket desk that
refuses), the guest has no door: send the share link by hand only inside the
house, or fix the session. No anonymous path is opened for this page.

## Deliberate limits

- A share is a capability: the random `share` id is the secret. A guest with a
  citizen session and the link can watch and type; it cannot address another
  tab because input is resolved through the recorded host tab.
- Frames are JPEG stills on a JSON websocket frame, not a video codec. A very
  large window at 8 fps costs noticeable bandwidth; lower `quality`/`fps` or
  share a smaller window.
- The browser's picker is the consent. The host cannot capture without the
  person choosing a surface, and the browser shows its own sharing indicator.
- The server does not record the picture, the input, or the ticket secret.
