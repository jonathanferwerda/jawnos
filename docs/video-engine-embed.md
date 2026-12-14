# Embedding a QWebEngineView for video — finding, hook and build

> **Status:** detection and the native child are both built. The child is **off
> by default**: the operator opts in with `JAWN_VIDEO_EMBED=1`, and until then
> `canEmbed` is false and Music keeps its in-page `<video>`. No CPU win is
> claimed; §7 is how to measure one. The engine path, `perl/Music/*` and
> `lib/JawnOS/Video/Engine.pm` are unrelated to this flag.

---

## 1. The question, and the honest verdict

*Could a second `QWebEngineView` embedded in the video app make video use less
CPU?*

**No, not by itself.** A second view does not select a cheaper decoder. Qt
WebEngine runs one browser process and one GPU/compositor process for the
application; `QTWEBENGINE_CHROMIUM_FLAGS` is **process-global**. A second view
gets its own renderer process, but the same codec support, the same GPU process
and the same decode decision. Chromium already promotes an in-page `<video>` to
its own compositor layer, so the "offload compositing" intuition buys little.

What the shell does today (`desktop/jawnos_desktop/gpu.py`): it picks a VA-API
**driver** (`LIBVA_DRIVER_NAME`, `choose_vaapi_driver` around `:237`) and adds
`--ignore-gpu-blocklist` / `--enable-gpu-rasterization` (`:87`). It does **not**
add Chromium's VA-API decode feature switch
(`--enable-features=VaapiVideoDecoder`, plus the platform-specific zero-copy
companions). So hardware *video decode* is not proven on by the shell today;
the driver is named, but Chromium still has to be told to use it. Adding that
switch would apply to the ordinary in-page `<video>` too. A second view cannot
change any of it.

A second view helps only if one of these is true, and none is proven today:

1. **The shell enables a decode path the page does not currently have** — for
   example VA-API or DMABUF zero-copy. But those flags are global, so the
   ordinary in-page `<video>` in the same shell would benefit equally; the
   embed is not what unlocks it.
2. **Renderer isolation** keeps a long decode off the Manager SPA's main
   thread. That is a responsiveness (jank) win, not a decode-throughput win,
   and it costs another renderer's memory.
3. **A native overlay/sink** replaces Chromium's composition entirely. That is
   no longer a `QWebEngineView`; it is a platform video surface.

Where the CPU actually goes, and what the roadmap already says: the engine
decodes H.264 to fMP4 for the MSE overlay (`docs/video-engine.md` Phase 2,
`docs/music-video-engine-source.md`), and hardware decode is a per-machine seam
(`docs/video-engine.md` §3.2). **Those are the real CPU levers.** Embedding a
view is a positioning/isolation seam at best, so the build below exists to be
measured and is never the default.

---

## 2. How the shell hosts a view today

| Piece | Where |
| --- | --- |
| The main window is a `QWebEngineView` (`JawnView`) | `desktop/jawnos_desktop/qt_shell.py:1511`, created around `:1666` |
| One named, on-disk profile for the process | `qt_shell.py` (`QWebEngineProfile("jawnos", app)`) |
| Page scripts are injected at document creation, main world | `qt_shell.py` (`install_bridge`) |
| The app bridge is a QWebChannel object named `jawnos` | `qt_shell.py` (`install_bridge`, `handle_message`) |
| The desktop marker the page already keys app login off | `bridge.py` (`window.JawnDesktop`) |
| GPU raster flags and the VA-API driver name (not the decode switch) | `gpu.py:87`, `:237`, applied by `prepare_env` at `:261` |
| Browse has its own shim and **no** desktop marker | `browser.py`; it never calls `video_host_js` |

Because only `qt_shell.install_bridge` injects the marker, a Manager page in the
shell has it, Browse does not, and a plain browser injects nothing at all. That
absence is the fallback signal.

---

## 3. The detection hook

Injected by `qt_shell.install_bridge` via `bridge.video_host_js(True,
video_embed_enabled())`. On a page the shell hosts:

```js
window.jawnosVideoHost = "qwebengine";

window.JawnDesktop = window.JawnDesktop || {};
window.JawnDesktop.videoHost = {
  kind: "qwebengine",   // the engine hosting the page
  api: 1,               // shape version; bump only on a breaking change
  canEmbed: false,      // the effective capability: true only with JAWN_VIDEO_EMBED=1
  embedded: false       // reserved: the Music client tracks its own state
};
```

Contract:

- **Absent** on an external page. A plain browser, and Browse (which uses its
  own shim), never receive `jawnosVideoHost` or `JawnDesktop.videoHost`, so the
  web app falls back without sniffing the user agent.
- **Present with `canEmbed: false`** inside our shell until the operator opts
  in. This distinguishes "our shell, no embed" from "not our shell".
- `embedded` is reserved; the client knows when its own child is showing.
- `api` is the shape version.

The decision is a pure function so it can be exercised without Qt:
`bridge.video_host_flags(hostable, embed_supported)` returns the record or
`None`; `bridge.video_host_js(...)` returns the script or `""`.

### The switch

`VIDEO_EMBED_SUPPORTED = False` is the build floor. `video_embed_enabled()`
reads `JAWN_VIDEO_EMBED` **once at shell start**:

| value | effective |
| --- | --- |
| `1`, `true`, `yes`, `on` | on |
| `0`, `false`, `no`, `off` | off |
| absent | the floor (`False` here) |

The marker and the handler consult the same function, so `canEmbed` can never
disagree with what the shell will do.

---

## 4. The native child

### 4.1 The request contract

One allowlisted action, `video_embed`, handled beside the existing actions and
answered through `window.__jawnAppResult(id, result)` exactly like them. The
page sends JSON over the same `jawnos` channel:

```js
{action: "video_embed", op: "show", src: "/play?track=...",
 rect: {x, y, width, height}, dpr: 1.0, id?: "..."}

{action: "video_embed", op: "rect", rect: {x, y, width, height}, dpr: 1.0}

{action: "video_embed", op: "hide"}

{action: "video_embed", op: "control",
 play?: true|false, muted?: true|false, volume?: 0..1, currentTime?: seconds}
```

Every reply is `{ok: true}` or `{ok: false, error: "disabled" | "bad src" |
"bad rect" | "bad control" | "not showing" | "unavailable" | "bad op"}`.

Validation is pure (`desktop/jawnos_desktop/bridge.py`):

- `video_embed_src(src)` accepts only a same-origin absolute path that is
  `/play` (or `/file_open`) or a descendant. A scheme, `//host`, a backslash, a
  newline or an unrelated route returns `None`.
- `video_embed_rect(rect, dpr, bounds)` accepts finite numbers, refuses a
  non-dict, a nonsense/absent dpr (`dpr=None` means "not sent"), NaN/Infinity
  and a zero/negative size, clamps the edges to 16384, and clips to the main
  view. It returns `(x, y, width, height)`.
- `video_embed_control_js(message)` turns only booleans and finite numbers into
  script; volume clamps to `0..1` and the position to a day. An empty control
  is `None`.
- `video_embed_html(src)` is the child page: one `<video autoplay playsinline
  src="…">`, an HTML-escaped URL, no script, no Manager SPA, no bridge.

### 4.2 Create, position, teardown

- **Create** (`qt_shell.py`, `_video_embed_show`): a `QWebEngineView(view_obj)`
  child of that window's main view and a plain `QWebEnginePage(profile,
  child)` — the **same `jawnos` profile**, so the session cookie rides along.
  `PlaybackRequiresUserGesture` is turned off on the child page.
  `child_page.setHtml(video_embed_html(src), QUrl(manager_origin))` keeps
  relative `/play` same-origin without a new route. Only one child per window;
  a new `show` destroys the old one first.
- **Position** (`_video_embed_place`): `child.setGeometry(x, y, w, h)` in the
  main view's widget coordinates (the child is parented to it), then
  `child.raise_()`.
- **Hide/destroy** (`_video_embed_hide`): forget the state first, then
  `page.deleteLater()` and `child.deleteLater()` — page before view, the same
  ordering `_close_shell_pages` keeps. `hide` does this; so does a main-frame
  `loadStarted`, window teardown, and app quit (`video_embeds["teardowns"]` is
  drained at the top of `_close_shell_pages`, before any page or the profile is
  released). The child is a child widget, so the top-level sweep cannot see it;
  the registry is what makes the ordering explicit.

### 4.3 The positioning math

`getBoundingClientRect()` returns CSS pixels relative to the page viewport,
which is the main view's content area — exactly the coordinate space a child
widget's geometry uses. **CSS px == device-independent px at the view's zoom
factor**, so the rect maps 1:1 and `dpr` is validated but *not* multiplied.
Multiplying by `dpr` would double the child on a 2× screen; the plan's earlier
"× dpr" wording is wrong for Qt widget geometry, and the helper documents the
correction. A partly scrolled picture may have a negative origin; it is kept and
clipped, not shifted.

---

## 5. Client gating (Music only)

`public/js/music.js`, the `// ---- the native video embed (desktop shell)` block:

- `musicVideoEmbedWanted(host, primary, overlay, tag, type, src)` is the whole
  decision: `canEmbed` must be true, the element must be a `<video>` playing
  the `video` track, the src must be `/play` (or `/play?...`), and **no MSE
  overlay may be active or primary**. The MSE bytes live in this page and
  cannot be handed to another view.
- When true, `show` carries the element's rect and `dpr`; `rect` is re-sent on
  `resize`, capture-phase `scroll`, `fullscreenchange`/`webkitfullscreenchange`
  and the player's own one-second tick, throttled through
  `requestAnimationFrame`.
- The transport is mirrored from `#video`'s `play`/`pause`/`seeking`/`seeked`/
  `volumechange`/`ratechange` into `control`. The page's `#video` remains the
  clock (the seek bar reads it); the child follows it.
- `hide` on stop, a new track, the engine overlay taking over, page hide and
  unload. Any bridge error (no `postMessage`, an exception, a refused request)
  leaves the in-page `<video>` playing: no dialog, no reload, no visible
  failure.

When `canEmbed` is absent or false — external browser, Browse, or the flag off —
the block does nothing and Music behaves exactly as before.

---

## 6. Limitations, stated plainly

- **No CPU win is claimed.** The page's `#video` still loads and *plays* behind
  the child so it keeps the transport clock, so this build duplicates the
  decode. The child exists to measure whether renderer isolation changes
  anything; §7 decides. If it does not, leave the flag off.
- **No Web Audio graph.** The child is a separate renderer and does not join
  the page's `media` graph, so the equalizer and normalization do not apply
  while it carries the sound. The page's own element is silenced while the
  child shows (its local gain is zeroed too, in case it is graph-captured), and
  the child receives `volume`/`muted` from the transport. Remote outputs and a
  captured graph are not re-fed from the child; this is a known cost of the
  experiment.
- **Two clocks can drift.** The page drives; the child mirrors on events, not
  every frame. A seek re-anchors it; ordinary playback may drift by a frame.
- **The child is above the page.** A native widget cannot be composited under
  DOM controls, so Music controls drawn *over* the picture (fullscreen and the
  theatre overlay) are covered while the embed shows. Picture-only controls
  below the picture are unaffected.
- **Engine MSE path is not embedded.** The engine's fMP4 bytes live in the
  page; the client never asks for an embed while an overlay is active.
- The window keeps the one-profile rule (`t/185` pins it); the child adds a
  renderer and its memory, which is part of what measurement must weigh.

---

## 7. Enable and measure

1. Start the desktop shell with the opt-in, e.g.
   `JAWN_VIDEO_EMBED=1 ./jawnos-desktop` (the marker then advertises
   `canEmbed: true`).
2. In the **real desktop view** (`docs/AGENTS-web.md`), play a video whose
   picture is the browser `<video>` path — not an AVI/MPG or another file that
   takes the engine overlay. Confirm `window.JawnDesktop.videoHost.canEmbed`
   is true.
3. Compare CPU and memory of the **Manager + `QtWebEngineProcess`** processes
   for (a) the in-page `<video>` (flag off) and (b) the child view (flag on),
   with hardware decode off and, if the shell is later taught the VA-API
   switch, on. `top -p` / `ps -o %cpu,rss` over a minute of the same file is
   enough to see a real difference.
4. If there is no CPU win on a real card, leave `JAWN_VIDEO_EMBED` unset: the
   embed is then not worth the surface. The levers to pursue instead are the
   ones the video-engine docs name — hardware decode (VA-API / zero-copy) and
   the engine's H.264 fMP4 path.

The engine-stream variant of this experiment — a native GStreamer window over
the engine's own loopback StreamSink, with no WebEngine/MSE in the path — is
`scripts/video_overlay_spike.py`; its findings and limitations are
`docs/video-overlay-spike.md`. The Manager handshake it needs is in place: a
`start` with `native: true` on `/manager/music/video/mse` plans and starts the
same engine run and answers with `stream` plus `native: true` and `sink_port`,
without dialling or relaying the sink; the shell host dials that port.

---

## 8. Files in this change

- `desktop/jawnos_desktop/bridge.py` — `video_host_flags`, `video_host_js`,
  `video_embed_src`, `video_embed_rect`, `video_embed_html`,
  `video_embed_control_js`.
- `desktop/jawnos_desktop/qt_shell.py` — `VIDEO_EMBED_SUPPORTED`,
  `video_embed_enabled`, `video_embed_command`, the child create/place/hide
  helpers, the `video_embed` action and the teardown registry.
- `public/js/music.js` — the native video embed block and its transport hooks.
- `t/185-desktop-qt-shell.t` — the flag, the allowlist, validation, geometry.
- `t/563-video-embed.t` — the client decision and its static guards.
- `t/535-music-mse.t` — the stop path now forgets the native child too.
- This note.
