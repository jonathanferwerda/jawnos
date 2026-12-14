# Native video overlay spike

> Status: experiment. `scripts/video_overlay_spike.py` is an opt-in tool; it is
> not the Music window's picture path.

The Music window currently receives the video engine's H.264 fMP4 stream over
the Manager WebSocket and decodes it in Qt WebEngine with MSE
(`/manager/music/video/mse`, `#music_video_mse`). This spike asks the other
question: can the **engine's own loopback StreamSink** be decoded by a native
GStreamer pipeline and painted in a borderless window placed over the Music
window, with no WebEngine/MSE in the transport?

## What it proves

- The engine's `stream` sink is a plain loopback TCP source. A native client can
  dial `127.0.0.1:<port>` and decode the same H.264 fMP4 bytes the browser
  receives.
- `qtdemux ! h264parse ! avdec_h264 ! videoconvert ! xvimagesink` is enough to
  show the picture; audio, when the Music plan muxes it, is simply left
  unlinked.
- A borderless, always-on-top GTK window can be placed on an arbitrary
  rectangle and the GStreamer sink embedded in it with
  `GstVideo.VideoOverlay.set_window_handle`.

Measured on the table (1280x720 test pattern, 24 fps, software
`avdec_h264`): about **4–14% of one CPU** and **83–116 MB RSS** for the Python +
GStreamer process. This is a feasibility number, not a comparison: the browser
MSE path, hardware decode and the Music page's own CPU were not measured in the
same run.

## Run it

Prerequisites on the target machine:

- the staged engine (`perl/video/jawn-video`) with the `serve` feature;
- GStreamer: `tcpclientsrc`, `qtdemux`, `h264parse`, `avdec_h264`,
  `videoconvert`, `xvimagesink`;
- GTK 3 Python bindings (`python3-gi`);
- an X11 display (the sink is `xvimagesink`; Wayland needs a different sink).

The engine control socket is the same owner-only Unix socket the Manager uses.
`--test-pattern` **replaces the engine's current plan**; the Music page starts
its own plan again the next time a video is played.

```sh
# start a video-only test pattern and show it at a Music-window rectangle
python3 scripts/video_overlay_spike.py \
    --test-pattern --rect 220,120,450,500 --seconds 20

# follow a stream the engine already publishes
python3 scripts/video_overlay_spike.py \
    --port 40443 --rect 220,120,450,500 --seconds 20

# play a local file directly: no engine process, no relay, one GStreamer decode
python3 scripts/video_overlay_spike.py \
    --file /home/jawn/Videos/film.mp4 --rect 220,120,450,500 --seconds 20
```

`--file` opens the path with `uridecodebin` capped at raw video, so
`decodebin` picks the highest-ranked decoder (VA-API before software) and the
chosen decoder is logged. Unlike the stream mode the sink syncs to the file's
own clock, because a local file is its own transport.

Over SSH on the table, set the display and the X authority, and keep GTK off
the accessibility bus (otherwise `Gtk.Window()` can wait on a bus that is not
there):

```sh
DISPLAY=:0.0 XAUTHORITY=/home/jawn/.Xauthority GTK_A11Y=none \
    python3 scripts/video_overlay_spike.py --test-pattern --seconds 20
```

Stop the test pattern when finished:

```sh
perl -Ilib -MJawnOS::Video::Engine -MJSON::PP -e \
  'print encode_json(JawnOS::Video::Engine::video_engine_command({cmd=>"video",action=>"stop"})),"\n"'
```

## Measuring an A/B

`scripts/native_overlay_bench.py` samples the native process set for a fixed
window and prints a stable table, so the same measurement can be taken for the
MSE path and the native overlay path:

```sh
# MSE: play a Music video in the normal window for the whole sample window
python3 scripts/native_overlay_bench.py --label mse --seconds 20

# native: start the spike, play the same video, then sample
python3 scripts/native_overlay_bench.py --label native --seconds 20
```

The tool is read-only (it reads `/proc` only) and never starts, stops or
signals a process. CPU is a percentage of one core, so a multi-threaded
decoder can print above 100%; RSS is resident MiB from `statm`. The header
states `nproc` and the load average, rows are sorted by CPU, and `--json`
prints the same data for a scripted comparison. `--pattern` replaces the
default set: `jawnos-desktop`, `QtWebEngineProcess`, `jawn-video`,
`jawn-audio`, `ffmpeg`, `video_overlay_spike`, `Xorg`.

### Direct local file vs the engine

Measured on the laptop (iGPU, `vah264dec`, load ~1.7) with the same 1080p
H.264/AAC clip used for the engine A/B. The direct run is the spike alone;
the idle desktop, renderer and audio engine are not playing, so only the
picture path is compared:

| Path | Decode/paint | Xorg | Picture path total |
|---|---:|---:|---:|
| Engine stream, native GStreamer | 43.1% + engine 343.1% | 24.8% | ~411% |
| Engine stream, MSE | 38.9% + engine 402.8% | 12.8% | ~455% |
| **Direct local file** | **21.7%** | **24.1%** | **~45.8%** |

The direct path also uses ~194 MB RSS (129.6 MB GStreamer + 63.9 MB Xorg);
the engine alone was ~275 MB plus its shell decode. The engine's ffmpeg
source decode and re-encode are what disappear: the direct file decodes the
1080p picture once, in hardware, and paints it. A production version keeps
the browser or jawn-audio as the sound and clock, so the browser element's
cost remains; the engine's 343–403% does not.

This is a standalone measurement, not a live Music-window run. It is enough
to justify wiring a route-owned `file` capability into the native host; it
does not yet prove A/V sync or drift under a Music seek, which the live A/B
must measure.

## What is deliberately missing

- **No window tracking.** The spike takes one rect, not the live `#video` box.
  A production overlay needs the same `videoHost` rect handshake (and the
  `.wind` observer the MSE overlay now uses) so a drag or resize follows.
- **No clock bridge inside the host.** The picture is shown as frames arrive.
  The Manager publishes the jawn-audio master position in the native `state`
  reply for the engine-primary path, and `public/js/music.js` now consumes it
  (seek, readout, play glyph, reconnect hello) instead of reading the parked
  `#video`. The reply also marks that clock `audio_live`, so a lost engine is
  visible instead of silently freezing the readout. The shell host still only
  places the window and mirrors the transport it is given; it does not derive
  its own clock.
- **One viewer.** The engine's `StreamSink` is one browser; a second client
  replaces the first. A production path must arbitrate the single client (or
  relay/fan out in the Manager).
- **No click-through/stacking policy.** The GTK window is always-on-top; a
  shell child widget can be clipped and raised with the Music window instead.
- **Software decode in this pipeline.** `avdec_h264` is the portable fallback;
  the production choice should try VA-API/QSV/NVENC first.

## Next step

Put the same pipeline behind the desktop shell's existing `JAWN_VIDEO_EMBED=1`
child: play the engine StreamSink (or a Manager-relayed local endpoint) in a
native video widget, position it with the existing rect contract, and hide the
page's `#video`/MSE while the child shows. Measure the same file with:

1. the current MSE path;
2. the native child, software decode;
3. the native child with the hardware decoder.

If the native child wins on CPU without losing A/V sync, make it the engine
path and keep MSE as the fallback. If it does not, leave `JAWN_VIDEO_EMBED`
unset and pursue a shared-memory/DMA-BUF sink inside the engine instead.

## Shell host (`JAWN_VIDEO_NATIVE=1`)

`desktop/jawnos_desktop/video_native.py` is the shell-side half of that next
step. It is a top-level GStreamer window, not a child widget, so it can be
stacked:

- **above** the page for the thumbnail and the theatre (the chrome does not
  overlap the picture there), and
- **behind** the page for a fullscreen, where the page leaves the picture area
  transparent and the top bar and player bar stay opaque in front of it.

`public/js/music.js` exposes `window.musicNativeVideoTest(mode)` (and
`musicNativeVideoExit()`) for the manual experiment, and ordinary local
playback now uses the same path. Two local runs may ask the engine for the
shell's native picture; the native host is **video-only**, so in both the sound
must live somewhere the page can reach.

- **Browser sound.** After the probe, a browser-sound video (the browser plays
  the file whole, or demuxes it with playable audio) asks the engine to start
  native (`native: true`), and a `stream` reply carrying `native` and
  `sink_port` hides the MSE overlay and shows the shell window with
  `video_native`. The browser keeps `#video`'s own clock, which is the run's
  transport and readout.
- **Engine primary plus Audio engine.** When the page asked for
  `local_audio = engine` and the probe confirms it (`audio_engine: 1`), a
  native run is also allowed for a file the browser cannot play whole. jawn-audio
  is the master, the engine stream is video-only, and the native `state` reply
  carries the master `time`, `paused` and `rate: 1`; the page uses that master
  second for seek, readout, the play glyph and a reconnect hello, never the
  parked `#video` or the hidden MSE overlay.

The **Audio engine requirement is explicit, not forced**. `local_audio =
engine` alone is not enough: the probe must confirm the Manager took the audio
engine (the engine is available and no Studio transport owns it). If it answers
`audio_engine: 0`, or the probe was for a browser-sound run, the page keeps the
MSE overlay — the muxed stream still has sound that the video-only native host
would drop. The page does not force the audio engine just because a native host
exists. It also falls back to the relay if a native stream still carries an
`audio_codec`: that means the Manager's plan fell back to the muxed stream after
the probe, and a native picture would be silent.

A 250 ms / animation-frame rect reader follows `#video` (thumbnail), the span
between `#interface` and `.music_player_bar` (theatre), or the whole viewport
(fullscreen, where `body.music_native_behind` opens the picture hole), hooked
to window resize, capture-phase scroll, the `.wind` observer and the
fullscreen/theatre switches, so a drag moves the native window without waiting
for a poll. A fresh `stream` id or sink port rebuilds the host window. A
refused `show`, an engine-primary run whose probe did not confirm the audio
engine, a remote view, a stream that still muxes audio, or a browser without
the host keeps the MSE overlay. A request with no port and no test flag is
refused, so the three modes can still be measured on their own without a live
playback quietly putting a pattern on screen. A `test: true` request is a
debug-only path: the shell starts the pattern only when it was launched with
`JAWNOS_VIDEO_NATIVE_TEST=1` (or `true`/`yes`/`on`), and the exact-origin gate
still runs first. It is not an authentication bypass for real playback.

The Manager half of real playback now exists. A `start` control on
`/manager/music/video/mse` may carry `native: true` (a `hello` may carry it
too): the route still plans, seeks and starts the engine run, then answers with
the ordinary `stream` frame plus `native: true` and `sink_port`, and does not
dial the loopback StreamSink or relay its bytes. An in-place seek or a changed
sink port re-announces the stream with a fresh id and the current port. A
native `state` reply keeps the ordinary fields and adds `native: true` and
`sink_port`, the engine's live port (`0` while a rebound sink has not bound);
a non-native reply has neither field. When a native `state` poll sees a port
that differs from the route's remembered one, it re-announces a fresh `stream`
frame and names the new id and port in that state reply, still without a dial.
When the engine has stopped under a native route, the next `state` reply says
`started: false`, `running: false`, `sink_port: 0` and `stream_sink: 0` while
still naming `native` and the last `stream` id; the route also releases its
claim, so a later start rebuilds instead of being ignored as a second start.
On the engine-primary path (the hello asks for `audio_engine` and its
jawn-audio transport has started) the same reply's `time` is the audio
transport's position in seconds and `paused` follows that transport, not the
parked browser element or the video worker; `rate` is `1`, because the audio
transport has no playback-rate control. The reply also carries `audio_live`:
`1` while the transport is playing or the route paused it, and `0` when the
engine is unavailable, externally stopped, errored, or its status can no
longer be read. A route-intended pause is a stopped transport with a valid
position, so it stays live; any other stopped session does not. When the
status read fails, `time` keeps the last position the route read from the
master (or the last requested second before any read), so the display does not
jump, but `audio_live` says the clock is no longer trustworthy. The plan then
asks for `mux_audio: false`, so the engine stream is video-only and the shell's
native host can draw it without dropping sound; a plan that does not echo
`mux_audio: false` falls back to the muxed stream, and the page keeps MSE when
that stream still carries an `audio_codec`. Non-native replies and native
video-only replies keep their old shape.

A native failure before any sink port exists (a plan, start or port-poll
failure) sends `{"type":"error","native":true,"error":"..."}` and stops and
closes the run. The page reads the `native` marker, sets its native-denied flag
and reconnects without `native`; it must not spend the relay's twelve-attempt
reconnect budget on a run that never had a port. A later `start` without
`native` is also accepted on the same WebSocket: the route stops the native run
(and cancels its pending port poll), rebuilds the engine run and takes the
ordinary MSE relay, byte for byte. Every other second start while a run is up
is still ignored.

The Manager can see a same-port new stream only when it causes one itself (an
in-place seek, which emits a fresh id with the unchanged `sink_port`). Its
`state` poll re-announces on a port change, not on an engine-internal rebind it
cannot observe. A consumer must therefore treat a new `stream` id on the same
port as a rebuild signal and force its host to rebuild from that id; the page
already resets its source on an id change and owns the native host lifecycle.

With the page-side start and rect reader above, the full local path is wired:
the page names the rectangle on every move, and the host dials the sink,
decodes and places its window. What remains is measurement, not wiring: play
the same film on MSE, native software decode and native hardware decode, and
only then decide whether native should become the default. The composite window
was proven on the table: a native test pattern showed through a transparent
middle with the mock top and player bars painted above it.

## Route-owned native capability

The page is not allowed to choose the port a native window dials. The Music
route owns that decision and records it as a short-lived capability:

- On every native `stream` announcement (first start, seek, rebind) the route
  mints a fresh `native_token` (`^[A-Za-z0-9_-]{32,64}$`) and writes
  `~/.president/music_native/<token>.json` with
  `{"v":1,"port":<sink port>,"stream":"<stream id>","exp":<epoch seconds>,"route":"/manager/music/video/mse"}`.
  The directory is `0700` and the record `0600`; a symlinked directory or file
  is never used. `exp` is about two minutes out. A live `state` heartbeat
  extends the same record's expiry; it never recreates a removed record.
- The native `stream` and `state` replies carry `native_token` beside
  `native`/`sink_port`. A non-native reply carries none of those fields.
- A new stream id or sink port writes a new token and removes the old record.
  Stop, socket finish, a native-off rebuild, an engine stop seen by `state`, a
  native failure and any replacement run remove the record immediately.
- The page stores the token with the port and stream, sends it on every
  `video_native` `show`/`rect`/`behind`/`hide`, and clears it on reset,
  fallback, a denied/failed show or a native start error. A legacy stream with
  no token is still posted with an empty token; the shell refuses it and the
  page falls back to MSE.

The shell is the enforcement point. After the exact-origin and `native_local`
gate, `video_native_command` asks `video_native.authorize_native_request` before
it obtains a host. That reader uses the **shell user's** home, validates the
token syntax (including explicit path-traversal checks), opens the record with
`O_NOFOLLOW`, requires a regular file and regular directory, checks version 1,
the exact Music route, a valid port/stream and a future `exp`. For `show`, the
page's requested port and stream must match the record, and the shell then
dials the **record's** port, never the page's. A successful show pins
token/port/stream for that view; `rect`, `behind` and `hide` require the same
token and re-read the record, so removal or expiry revokes further updates. A
missing, malformed, expired, symlinked, unpinned or mismatched token is answered
with `{"ok":false,"error":"not authorized"}` before any host, window or dial.
A new token or stream on the same engine port forces a host rebuild rather than
restacking the old pipeline.

This fails closed when the Manager and shell run as different users (or with
different homes): the `0600` record is in the Manager user's home and is
unreadable from the shell user's home, so the shell refuses and the page keeps
the MSE relay. It also fails closed if the Manager's record directory is
unavailable or unwritable: the stream reply has no token, so no window opens.
The exact-origin rule is unchanged and independent of the token: only the local
primary Manager's exact origin (scheme + host + port) with `native_local` true
may reach `video_native`; a peer/remote window, another loopback spelling or a
public page is refused even with an otherwise valid token.

The host picks its decoder before building the pipeline: `vah264dec`,
`vaapih264dec`, `qsvh264dec`, `nvh264dec`, then `avdec_h264`, each tested with
`Gst.ElementFactory.find`, so a machine with no hardware decoder still plays on
the software element. If the chosen hardware decoder fails at runtime (the
first bus ERROR or a refused PLAYING), the host rebuilds once per remaining
candidate with the same port, rect and stacking, ending at `avdec_h264`; the
`show` reply and stderr name the decoder, and every fallback is logged. The
sink's X window is attached only after Qt has mapped and exposed the top-level
window (a deferred start that a hide or a new port invalidates); leaving behind
mode restores the page's own background instead of flashing white (or opaque
black when that background could not be read).

The picture sink is a separate compatibility chain: `xvimagesink`, then
`glimagesink`, then an `appsink` painted into the same QWidget as RGBA
`QImage` frames. A refused window handle rotates to the next sink instead of
consuming a decoder or notifying the page, so a sink/driver mismatch cannot
send the page back to MSE. `set_window_handle` is checked carefully:
PyGObject does not expose the C gboolean, so the call returns `None` even on
success; only an explicit `False`/0 is a refusal. The reply names the chosen
sink, and handle diagnostics (`sink`, handle, winId, exposure, platform,
return value) are written only under `JAWNOS_VIDEO_NATIVE_DEBUG` or
`JAWNOS_QT_DEBUG`.

`show` waits for that deferred starter through a bounded nested event loop and
answers with the real result, so a page never believes a black window is live.
GStreamer's ASYNC return from `set_state(PLAYING)` is not success: the host
polls `get_state` until PLAYING is actually reported, and the same 2 s deadline
turns a start that never gets there into a failure. An unrecoverable bus error
or an exhausted sink/decoder fallback stops and hides the pipeline, puts the
page ground back, and calls
`window.musicNativeVideoFailed({ok: false, error: <reason>, id: <show id>})`
only after the decoder chain is exhausted. The reply and the failure carry the
same show id, so the page can ignore a stale callback that arrives after a
reload. A hide or newer show during the wait supersedes the old start quietly:
it never hides the new window, restores translucency under it, or notifies the
page. A visible caption follows a sink rotation and is restored on the new
sink. A renderer death
closes the native host before the reload is scheduled, not only when the next
navigation reports `loadStarted`, and a destroyed page removes its own teardown
closure instead of holding every window until shell exit. Page rects are scaled
by the view's zoom factor before placement, so a zoomed WebEngine does not
offset or oversize the window. `behind` only changes page translucency for a
live port-bearing show, and the `window.JawnDesktop.videoHost.native` flag is
injected only into the local primary Manager, never a peer/remote window.

The `caption` op carries the same pinned route token as `rect`/`behind`: a
missing or wrong token is `not authorized`, and a tokenless test pattern cannot
carry captions. Its rect is viewport CSS pixels and is mapped through the same
zoom/bounds rule plus the view origin. The shell draws the text in a separate
top-level window: frameless, always-on-top, unfocused, translucent and
click-through, with bold white text and a black outline wrapped to the supplied
rect. That keeps it above both the page and the native picture in above-page
(theatre/thumbnail) and behind-page (fullscreen) modes without covering the
player bar outside the rect. Empty text hides it; hide, a new token/stream, a
pipeline stop or host teardown also drops it. When the native capability is
available the page marker carries `videoHost.captions = true` alongside
`videoHost.native`; an older shell without that flag stays on the fallback path.

