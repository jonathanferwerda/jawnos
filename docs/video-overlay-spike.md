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
```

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

## What is deliberately missing

- **No window tracking.** The spike takes one rect, not the live `#video` box.
  A production overlay needs the same `videoHost` rect handshake (and the
  `.wind` observer the MSE overlay now uses) so a drag or resize follows.
- **No clock bridge.** The picture is shown as frames arrive. A real Music
  overlay must either follow the browser's audio clock (video-only) or own both
  picture and sound and mirror the transport.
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
playback now uses the same path: after the probe, a browser-sound video asks
the engine to start native (`native: true`), and a `stream` reply carrying
`native` and `sink_port` hides the MSE overlay and shows the shell window with
`video_native`. A 250 ms / animation-frame rect reader follows `#video`
(thumbnail), the span between `#interface` and `.music_player_bar` (theatre), or
the whole viewport (fullscreen, where `body.music_native_behind` opens the
picture hole), hooked to window resize, capture-phase scroll, the `.wind`
observer and the fullscreen/theatre switches, so a drag moves the native window
without waiting for a poll. A refused `show`, an engine-primary run, a remote
view or a browser without the host keeps the MSE overlay. The shell starts a
test pattern when the request has no port, so the three modes can still be
measured on their own.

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
A native run that cannot discover a port answers with an `error` instead of
hanging, and a later `start` without `native` still uses the MSE relay.

With the page-side start and rect reader above, the full local path is wired:
the page names the rectangle on every move, and the host dials the sink,
decodes and places its window. What remains is measurement, not wiring: play
the same film on MSE, native software decode and native hardware decode, and
only then decide whether native should become the default. The composite window
was proven on the table: a native test pattern showed through a transparent
middle with the mock top and player bars painted above it.

The host picks its decoder before building the pipeline: `vah264dec`,
`vaapih264dec`, `qsvh264dec`, `nvh264dec`, then `avdec_h264`, each tested with
`Gst.ElementFactory.find`, so a machine with no hardware decoder still plays on
the software element. If the chosen hardware decoder fails at runtime (the
first bus ERROR, a refused PLAYING, or a failed handle attach), the host
rebuilds once per remaining candidate with the same port, rect and stacking,
ending at `avdec_h264`; the `show` reply and stderr name the decoder, and every
fallback is logged. The sink's X window is attached only after Qt has mapped
and exposed the top-level window (a deferred start that a hide or a new port
invalidates); leaving behind mode restores the page's own background instead of
flashing white.

