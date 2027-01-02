# Video engine — a native picture path for Studio, Music and the house

> **Status:** Phase 0 measured, Phase 1 implemented, Phase 2 implemented, and
> Phase 3 broadcast v1 implemented. The engine (`engine/crates/jawn-video`)
> decodes through ffmpeg or optional GStreamer, applies one ordered effect,
> geometry and timeline chain, composites an overlay, records the program to a
> file, and streams a preview and program over loopback and the signed peer
> rail. The browser remains the fallback: it still owns the camera/screen take
> and approximates the colour and geometry rows with CSS when the engine is
> unavailable. Phase 2's live gate was re-measured on 2026-12-02: 720p30 held
> 5.15 Mbit/s and p95 A/V drift 38 ms over 5 minutes, but seek resumed in
> 1.35-2.27 s against the 500 ms target, and the 30-minute drift run was aborted
> by manager restarts. Phase 3's four-peer gate is not measured. Phase 0's
> numbers and backend decision are in `docs/video-engine-phase0.md`.
>
> **2026-12-01:** a live `replan` applies an effect-rack change without restarting
> the decoder or encoder (only an output-size change rebuilds the run), the live
> stream selects a real hardware encoder (VA-API / QSV / NVENC) behind a cached
> probe and decodes with `-hwaccel auto`, and Music's seek now names the intended
> second instead of reading back a clamped live-MSE clock. The QWebEngineView
> embed was investigated and is **not** a CPU win by itself; see
> `docs/video-engine-embed.md`. Details in §3.2, §4.5 and §8.
>
> **2026-12-02:** a measured performance pass. `cartoon` was recomputing luma up
> to eight times per pixel over the whole frame and taking a float `sqrt`; it now
> builds one luma plane and uses an integer edge test, about 8× faster (1080p
> ~86 ms/frame → ~8 ms, 720p ~38 ms → ~4 ms), which removes the periodic Music
> pause when Cartoonify is on. Music also asks the decoder for a `max_height`
> (720) so effects and the RGBA pipe run at the stream size instead of the source
> size, and `status` now reports the hardware encoder. See §8.
>
> **2026-12-02, live gate:** the live Music gate was re-run on this tree. At 720p30 the
> fMP4 stream held 5.15 Mbit/s and A/V drift held at p50 -30 ms and p95
> |drift| 38 ms (99.4% within ±40 ms, max 65 ms) over 5 minutes. Seek is still
> the miss: control-to-first-fragment was 1.35-2.27 s and click-to-playable
> 1.45-2.55 s against the 500 ms gate. A 30-minute drift run was started twice
> and both were aborted by a manager restart from the git watcher, so that
> gate stays open, as does Phase 3's four-peer gate. See §8.
>
> **Entry point:** this document is the design and the measurement plan. The
> audio engine it must follow is `docs/studio-audio-roadmap.md`; the effect
> contract it must mirror is `docs/studio-effects.md`; the separate-process
> precedent is `docs/engine-asr.md`.

The video engine is the picture analogue of `jawn-audio`: one optional native
process per machine that owns frames, applies an ordered effect chain, and
carries the result to a screen — this machine's Music window, Studio's monitor,
or another `remote_machines` row — on the same clock as the sound. It is not a
second media player. It is the frame graph the browser has been standing in
for.

---

## 1. Charter

Give JawnOS one native picture path that:

1. **Applies video effects** the way the audio engine applies inserts. One
   ordered chain, one plan, one live `param` path, one name both the browser
   and the engine accept.
2. **Renders for Music** and feeds frames back to the browser, so the player
   no longer depends on what Qt WebEngine can decode and paint.
3. **Broadcasts to `remote_machines`** through the existing signed peer rail,
   instead of the manager spawning one ffmpeg per peer.

Three boundaries keep it honest:

- **The browser remains the fallback.** No Rust engine, no camera, no codec or
  no working GPU means the current browser path still runs (§2, §8).
- **The audio engine is unaffected.** `jawn-video` is a separate crate and a
  future separate binary. It is never linked into `jawn-audio`, so a decoder
  fault cannot take a take with it.
- **The manager stays a router.** Perl selects a file, verifies a peer and
  passes a plan. It does not decode frames (§1 of the audio roadmap already
  makes the same promise for sound).

---

## 2. What exists today

### 2.0 Engine crates and version

The engine is split into `engine/crates/jawn-video-core` (the dependency-free
frame graph: frames, effects, context, geometry, timeline, sources/sinks,
camera, publishing, hardware encode and the tool-backed codecs) and
`engine/crates/jawn-video`, which re-exports it at the crate root and keeps the
opt-in `gst`, `remote`, `serve` and `vision` layers. Editing a core module
rebuilds only the small crate; `scripts/build_video.pl --if-stale` watches both
crates. The build stamps the repository `VERSION` into `ENGINE_VERSION`
(`build.rs`), and `jawn-video --version` prints `jawn-video <version>`. The staged binary also gets a
`perl/video/jawn-video.update` sidecar in the same shape as the web host's
manifest (`version=`, `channel=` from `JAWN_VIDEO_CHANNEL`, default `working`,
`sha256=`, `artifact=jawn-video`, `size=`).

### 2.1 Studio records video as a browser take

A Studio video take is not an engine take. The browser asks for the input,
wraps it in `MediaRecorder`, and stores the resulting `Blob` on the take:

| Step | Where |
| --- | --- |
| The Music player's `#video` element is captured with `captureStream()` | `public/js/manager/studio/05_inputs.js:626-639` |
| A camera or screen is opened with `getUserMedia`/`getDisplayMedia`; video is requested only for an `av` or `v` plug | `public/js/manager/studio/05_inputs.js:737-760` |
| The take is completed by a hidden `<video>` element | `public/js/manager/studio/05_inputs.js:1057-1061` |
| MIME and bitrate are chosen in the browser (`video/webm;codecs=vp9,opus`) | `public/js/manager/studio/05_inputs.js:1074-1086` |
| The recorder starts and its blob becomes the take's `src` | `public/js/manager/studio/05_inputs.js:1092-1118` |
| The engine's clip plan refuses a video take and tells the caller to keep the mix in the browser | `public/js/manager/studio/01_transport.js:565-570` |
| Video (and undecodable) takes ride a media element, not the audio clock | `public/js/manager/studio/01_transport.js:1663-1669` |
| The preview mirror uses the same element clock | `public/js/manager/studio/02_canvas.js:87-130` |
| The Studio page owns the monitor elements | `templates/studio/markup.html.ep:483-487` |

So Studio's *video* is a WebM blob with a browser-owned clock. The audio in it
can be processed by the browser's WebAudio graph, but the picture never enters
the Rust engine. This is the gap Phase 1 closed for the engine preview; the
browser take remains the fallback.

### 2.2 Music plays video through the browser's `<video>`

The Music window includes the video app's markup with `id => 'video'`:

- `templates/apps/music/music.html.ep:116-117`
- `templates/apps/video/markup.html.ep:2` — the one `<video id="…">`

The browser decodes and paints. The app adds enhancement as CSS/canvas state
(`public/js/music.js:151-161`, `musicVideoEnhanceApply` around
`public/js/music.js:6974`), a receiver overlay (`public/js/music.js:7211`), and
a heartbeat that reports position, rate and subtitles. It does **not** produce
frames for anyone else; it tells the manager where the element is.

The current Music remote path is therefore already a server-side frame pump:

- `perl/Music/03_remote_video.pl:195-278` starts ffmpeg on the file, scales to
  720 or 1080 height, picks 15/24/30 fps and emits MJPEG on stdout.
- `music_video_pump_emit` (`perl/Music/03_remote_video.pl:237-248`) prepends a
  16-byte header (`magic`, `f64` media time, `u32` sequence) to each JPEG.
- The manager broadcasts that binary frame to each peer's source socket
  (`perl/Music/04_music_websockets.pl:14-120`).
- The peer's browser receiver decodes the JPEG and draws it to a canvas
  (`public/js/music.js:7275-7330`), waiting for the audio receiver's measured
  delay before showing it.

Two important facts follow. First, the browser cannot be the frame source on
WebKitGTK: the code says both `drawImage` and `createImageBitmap` yield a blank
frame, so the manager uses ffmpeg (`perl/Music/03_remote_video.pl:195-201`;
`public/js/music.js:213-249`). Second, the current link is **one JPEG at a
time**, not a codec stream. The wire is simple and robust, but it is expensive
per frame and offers no inter-frame compression, keyframes or backpressure
beyond dropping writes.

### 2.3 The audio path the video engine must follow

The audio engine is the template for structure, not just tone:

| Piece | Where | What it fixes for video |
| --- | --- | --- |
| Binary entry and modes | `engine/src/main.rs:555` | A future `jawn-video` binary takes the same shape: `--serve`, `--file`, `--plan`. |
| One JSON line per control message | `engine/src/socket.rs:1757-1771` | New `video` command (`start`, `stop`, `status`, `param`) joins `record`, `play`, `patch`, `transport`, `monitor`. |
| One client at a time, one process-wide take slot | `engine/src/socket.rs:29-36`, `engine/crates/jawn-audio-core/src/control.rs:1-12` | A video process owns its one render/broadcast; no second controller races it. |
| Datagram header with a master sample position | `engine/crates/jawn-audio-core/src/proto.rs:12-18`, `engine/crates/jawn-audio-core/src/proto.rs:66-96` | Video frames need the same “place by timestamp, not arrival time” rule. |
| Session election and clock alignment | `engine/crates/jawn-audio-core/src/session.rs:1-120` | Video follows the elected audio master; it does not elect its own. |
| A plan of ordered inserts | `engine/crates/jawn-audio-dsp/src/plan.rs:43-115` | `VideoPlan` with `{ name, bypass, controls }` is the direct analogue. |
| Insert names, controls and builders | `engine/crates/jawn-audio-dsp/src/effect.rs:97-126`, `engine/crates/jawn-audio-dsp/src/effect.rs:1291-1360`, `engine/crates/jawn-audio-dsp/src/effect.rs:1627-1757` | The `Effect`/`Pipeline` contract in `jawn-video` mirrors this. |
| The house patchbay | `engine/src/patchbay.rs:319-530` | Video sources, buses and sinks become a smaller version of the same graph. |
| Live monitor over loopback TCP | `engine/src/socket.rs:1776-1815` | The future video preview can reuse the “bind port 0, answer the granted port” shape. |
| Build and staging are optional | `scripts/build_engine.pl:1-45` | Same rule: a machine with no Rust toolchain keeps the browser path. |
| Supervisor starts and watches the engine | `perl/Audio.pl:1-40`; `lib/JawnOS/Audio/Engine.pm:1-40` | A video supervisor, if needed, follows this, not a web request spawning a daemon. |

The network side already has a complete vocabulary: the 32-byte `JAWA` header
(`engine/crates/jawn-audio-core/src/proto.rs:12-18`, `engine/crates/jawn-audio-core/src/proto.rs:82-96`), the signed bearer
(`engine/crates/jawn-audio-core/src/bearing.rs:322`),
the take/live senders (`engine/src/sender.rs:385`, `engine/src/sender.rs:508`)
and the uplink (`engine/src/uplink.rs:747`). Video should not invent a second
security or session model; it should carry frames on the same session facts.

### 2.4 Remote monitoring and peer routing

`remote_machines` is the target list: `uuid`, `signatorial`, `pubkey`, `fqdn`,
`ip`, `ws_port`, `device`, `connection`, and the aliases a TV box may be keyed
by (`database/schema.sql:140`). The table names the machine; the manager decides
which one may receive a stream.

The two existing models:

- **Studio monitor** — `POST /manager/studio/monitor_stream`
  (`lib/JawnOS/Controller/manager_misc9.pm:4357`; route
  `lib/JawnOS/Routes/manager_misc9.pm:62`) asks the target's engine for a
  loopback PCM tap (`lib/JawnOS/Controller/manager_misc9.pm:4268-4305`) and
  forwards those blocks to the controller's Music receiver. A physical output
  uses `remote_device`; the stream uses `output=stream`, and the two are
  exclusive.
- **Music remote** — the browser's source websocket
  (`perl/Music/04_music_websockets.pl:25`) and per-peer source clients
  (`perl/Music/03_remote_video.pl:91-157`). A peer is opened with
  `peer=1&signatorial=…`, checked against `remote_machines.pubkey` and
  `peer_verify` (`perl/Music/04_music_websockets.pl:27-30`), and reached through
  `subs::peer_secure_url` (`perl/Music/03_remote_video.pl:66-75`).

`lib/JawnOS/Transport.pm:1-30` is the local worker transport: UNIX sockets or
loopback TCP, a per-boot token, no new public listener. The video engine should
use that for manager↔engine and reserve the signed peer rail for
machine↔machine.

---

## 3. Options and tradeoffs

### 3.1 The three shapes

| Shape | What it buys | What it costs | House fit |
| --- | --- | --- | --- |
| **GStreamer** (`gstreamer-rs`) | Mature demux/decode/encode, hardware elements (VA-API, VideoToolbox, MediaCodec), a pipeline model close to the frame graph, fast path to files and cameras | Large runtime and plugin surface; GObject/C; plugin availability differs per machine; packaging and license audit; a plugin crash can take the process | Strong for Phase 2/3, weak as a first dependency |
| **Pure Rust** (`symphonia` for audio, `dav1d`, `rav1e`, `wgpu`, `tiny-skia`) | Small, permissively licensed, no C ABI, easy cross-compile, memory-safe decoders where they exist | No production-grade H.264/HEVC **decoder** in pure Rust; AV1/VP9 coverage is the strong part; file/container edge cases are real work | Strong for the frame graph, effects and AV1/VP9; not enough alone for the MP4/MKV library |
| **Hybrid** | Rust frame graph and effects; the browser decodes via WebCodecs/MSE or a constrained ffmpeg/GStreamer subprocess decodes | Two clocks and two codec paths to keep honest; process boundary and IPC; browser support varies | The recommended first step: keep the engine's core pure, put codecs behind an optional backend |

**Recommendation (updated by Phase 0):** pure-Rust core now, plus a **codec
backend seam** with **GStreamer first** (LGPL libav/vpx), the ffmpeg subprocess
as the fallback and debugging path, and platform decoders as the per-machine
acceleration seam. On the house box GStreamer used less CPU and far less RSS
than the ffmpeg RGBA path and had a 2–4× faster VP9 first frame; the numbers are
in `docs/video-engine-phase0.md`. The crate in this change is the core. A codec
backend is an adapter that feeds `Frame` and does not leak libav/GStreamer types
into effects or plans. The audio engine already uses this pattern for ASR: the
default crate never links the C library (`docs/engine-asr.md:20-38`).

### 3.2 Hardware acceleration

| Platform | Decode | Encode | Notes |
| --- | --- | --- | --- |
| Linux | VA-API (Intel/AMD), NVDEC, V4L2 stateless on ARM | VA-API, NVENC | DMABUF zero-copy is the win; a CPU copy at 1080p30 costs ~250 MB/s |
| Android | MediaCodec | MediaCodec | The app already ships Oboe for audio; video is the same JNI/async shape |
| Windows | Media Foundation / D3D11VA | Media Foundation | The house hears sound through the browser on Windows (`scripts/build_engine.pl:40-42`); keep video in the same “browser is the fallback” rule |

Do not require acceleration. A machine with a CPU-only path must render
720p/24 effects and send a compressed frame; acceleration is a quality and
headroom improvement, not a gate.

**Implemented (2026-12-01).** The live stream asks a cached probe, never a guess
(`engine/crates/jawn-video-core/src/hwaccel.rs`): a hardware H.264 encoder is used
only when its device node exists, `ffmpeg -hwaccels` lists the API, and a
one-frame test encode succeeds. `auto` (the default) tries VA-API, then QSV,
then NVENC, and falls back to `libx264`; `JAWN_VIDEO_HWACCEL=none|vaapi|qsv|nvenc`
overrides it. VA-API uploads through `-vaapi_device /dev/dri/renderD128` and
`format=nv12,hwupload`, QSV uses `h264_qsv`, NVENC `h264_nvenc`; the GOP,
fragment cadence and fMP4 flags are shared, while `-profile:v
baseline` and the libx264-only `-keyint_min` / `-sc_threshold` stay on the
software path. The software level and bitrate cap follow the output height
(level 3.1/5 Mbit/s up to 720p, 4.0/8 Mbit/s at 1080p30, 5.0/20 Mbit/s at
1440p, 5.1/30 Mbit/s at 2160p30 and 6.0/80 Mbit/s at 4320p30). Above 1080p the
engine refuses the run without a hardware H.264 encoder; an uncapped Studio
plan keeps the stream's default 1080 ceiling, and a plan `max_height` may ask
for more only on that hardware path. The hardware encoders keep their own level
and bitrate. Hardware H.264 also runs with `-bf 0`: B-frames reorder the video,
and the muxer shifts its presentation timeline one frame later than the audio
streamed beside it (measured -40 ms at 25 fps and -41.7 ms at 23.976 fps on
Intel HD 530 / `h264_vaapi`), an offset the 40 ms A/V gate refuses; the software
`baseline`/`zerolatency` path already emits no B-frames, so every hardware path
disables them to keep the same first-frame contract. The decoder asks ffmpeg for
`-hwaccel auto` (a software fallback on a machine with no device), and the
stream skips a `scale` when the frame is already at or below the ceiling and
even, so a small preview is not upscaled for nothing; an odd or small frame
keeps its own height rather than being forced to the ceiling. WebM stays VP9, the
MJPEG broadcast is unchanged, and every failure degrades to software.

**Implemented (2026-12-14). Direct VA-API transcode.** The ordinary worker
decodes every frame to RGBA in system memory, runs the Rust graph and
re-encodes, and that download/convert/re-upload is the dominant cost: measured
on the laptop iGPU, `-hwaccel auto -pix_fmt rgba` at 1080p60 was 482% of one
core (539% with the 720p24 filter chain), while the same file decoded, scaled
and encoded on the GPU in one process was 92%. When a plan has **no CPU pixel
stage** — no effects, geometry, timeline, overlay, recording or playback speed
— with muxed sound, its first video stream is H.264, and the hardware encoder
probe chose VA-API, the worker runs one ffmpeg process instead of the frame
graph:

```text
ffmpeg -ss T -re -hwaccel vaapi -hwaccel_output_format vaapi -i FILE \
  -vf scale_vaapi=[w=W:h=H:]format=nv12 [-r RATE] -map 0:v:0 -map 0:a:0? \
  [-af EQ_NORMALIZATION] -c:a aac -b:a 128k \
  -vaapi_device /dev/dri/renderD128 \
  -c:v h264_vaapi -qp 23 -bf 0 -g GOP -maxrate M -bufsize B \
  -frag_duration 50000 -movflags frag_keyframe+empty_moov+default_base_moof \
  -f mp4 pipe:1
```

Music's equalizer and normalization filter rides the same `-af`, so a saved
EQ curve does not send the run back to the frame graph.

The filter chain always names the encoder's **nv12** surface, whether or not a
scale is needed: `h264_vaapi` takes only an nv12 surface, so an AVI that is not
8-bit 4:2:0 (DV, DivX, Xvid, a 4:2:2 camera file) would otherwise be refused at
once and the run would fail instead of playing. `scale_vaapi` with no width or
height is the identity scale, so one filter covers both cases and no frame is
ever uploaded from system memory.

The stream sink binds the same loopback port and forwards the fMP4 bytes, so
the Manager, browser and native shell keep their contract. `-re` paces the
file at its native rate; the direct path deliberately has no read-ahead burst.
The process is spawned before the listener (a failure falls back to the frame
graph), a client that goes away kills it, a seek restarts it with `-ss`, and
pause simply stops draining its stdout (the pipe backpressure freezes
production). A transcode that dies mid-run is handed back to the frame graph
instead of being published as an error, so a source this VA-API refuses still
plays (it costs more CPU, but it plays). An overlay, recording or program switch
that arrives after the run started is refused with a visible error instead of
being silently dropped. Plans this path cannot serve
stay on the frame graph: any pixel stage, a non-fMP4 stream, or a machine
whose probe chose QSV or NVENC. A master sound (the plan's `mux_audio: false`,
Music's Local audio path) takes the direct run too: the transcode then writes
pictures only (`-an`) and `-re` paces it at the source's native rate, the same
wall clock the audio engine starts from. A playback rate change is still a
frame-graph job, because only the worker's clock can drop frames to chase a
master it is told to follow. A **bypassed** insert is not a pixel stage: the plan
skips it, so Music's effects rack left switched off still takes the direct
transcode, and only a live effect sends the run back to the frame graph.

**A machine with no render node takes the same direct path, in software.** The
candidate also accepts `HwEncoder::Software`, and the one ffmpeg process then
decodes, scales and encodes with `libx264` to `yuv420p` inside ffmpeg. No frame
is downloaded to RGBA, touched in Rust and uploaded again, so an AVI on a laptop
with no `/dev/dri` plays from a single process instead of the frame graph; only
`libx264`'s own encode is left on the CPU. QSV and NVENC stay on the frame graph
until their upload path is proven. A software run also takes any source codec
ffmpeg can read, since the `h264` probe guards the hardware decoder, not
`libx264`: Music's MPEG-4 Part 2 AVI is one direct process on this laptop.

Live Music on the laptop, the same 1080p60 H.264/AAC file with the browser
keeping the sound: the engine's own ffmpeg fell from 321% decode + 81% encode
to 12% total (`source: ffmpeg-direct`), and the whole measured process set from
~496% to ~100% of one core. The MSE overlay was verified playing the direct
stream (`readyState 4`, 19.37 s, audio element 19.40 s). A single-process
transcode is still one decode and one encode; it removes the RGBA round trip,
not the codec work.

The stream's video timeline is the rawvideo frame count at the program rate. When
the audio engine is the master the worker drops frames to keep up with the
sound; the stream sink repeats the held frame for each dropped slot, so the
picture's timeline stays on the source clock instead of shortening into a
growing A/V offset. The repeat is capped at ten frames so a long stall cannot
dump a burst, and the count resets on a seek. The ffmpeg source derives each
frame's PTS from the rate the pipe actually carries (the plan's cap when one is
set), never the source's higher rate. When the sink muxes the source's audio,
the audio starts at the first frame the sink actually encodes, not at the
plan's seek target: the relay can attach after the worker has paced on, and
starting the sound at the older target would run it ahead of the picture by
that attach delay (measured 3 s late, then 2.95 s audio against a 3.0 s
picture after the fix). A start below one second is trimmed with `atrim`, not
an input `-ss`: an AVI lands a small input seek on the next keyframe, so a
0.04 s start began the sound ~0.4 s late and the picture led until a seek. A
real seek (>= 1 s) is accurate and stays an input seek.

### 3.3 Packaging, size and licensing

- **Keep it optional and staged.** The audio binary is staged under
  `perl/audio/jawn-audio` (`scripts/build_engine.pl:1-20`); a video binary
  follows the same rule. A tree with no Rust toolchain, no GPU and no codec
  builds exactly as it does today.
- **Prefer permissive decode.** `dav1d` (BSD-2, AV1), `rav1e` (BSD-2, AV1),
  `symphonia` (MPL-2.0, audio demux/decode), `wgpu` (MIT/Apache-2.0),
  `tiny-skia` (BSD-3-Clause). Avoid GPL codec plugins in the default build.
  FFmpeg built without `--enable-gpl` is LGPL-2.1+, but the H.264 encoder story
  is still the awkward one; do not assume x264 may ship.
- **H.264/HEVC** are the formats the library actually contains. A decode-only
  path (system decoder, VA-API, VideoToolbox, MediaCodec, OpenH264 for the
  baseline) is the realistic first move; an in-tree encoder is not required for
  playback or JPEG/fMP4 broadcast.
- **Plugin licensing is a per-machine audit.** A GStreamer “good/bad/ugly”
  split is not a license answer; record exactly which elements are installed.

### 3.4 CPU, GPU and bandwidth, in numbers

Uncompressed RGBA is the wrong wire and the right internal frame:

| Format | Bytes per frame | At 24 fps | At 30 fps |
| --- | ---: | ---: | ---: |
| 1280×720 RGBA | 3.69 MB | 708 Mbit/s | 885 Mbit/s |
| 1920×1080 RGBA | 8.29 MB | 1.59 Gbit/s | 1.99 Gbit/s |
| 1280×720 MJPEG, ~100 KB/frame | ~0.1 MB | ~19 Mbit/s | ~24 Mbit/s |
| 1280×720 VP9/H.264, ~2 Mbit/s | — | ~2 Mbit/s | ~2 Mbit/s |

The current pump is in the MJPEG row, with a quality-dependent size; the
estimates are a reminder to measure, not a benchmark. Consequences:

- **Inside the engine, RGBA is fine and simple.** A 720p frame is 3.7 MB; a
  pipeline of three effects touches it in place. Do not copy per effect.
- **Across the wire, compress.** Raw RGBA is only plausible on loopback and
  only for a short preview at a low frame rate.
- **Encode once, fan out many.** The current MJPEG pump already shares one
  ffmpeg across peers; the engine must do the same, not one encoder per
  `remote_machines` row.
- **CPU budget per frame.** At 30 fps the whole budget is 33.3 ms. A useful
  Phase 1 gate is “three effects at 720p in under 8 ms on the house CPU”,
  leaving decode, encode and transport their share.

---

## 4. Recommended architecture

### 4.1 Process boundary

```
             ┌──────────────────────────────┐
             │ Manager (Perl)               │
             │  - chooses file / target     │
             │  - verifies peer + sign      │
             │  - owns the plan and settings│
             └──────────────┬───────────────┘
                            │ JSON line control socket
                            │ (UNIX / loopback, owner-only)
             ┌──────────────▼───────────────┐
             │ jawn-video (Rust, optional)  │
             │  Source → Pipeline → Sink    │
             │  clock = audio master_sample │
             └───────┬───────────────┬──────┘
                     │               │
          loopback/browser      signed WSS to
          preview socket        remote_machines
                     │               │
             Music window /      peer browser
             Studio monitor      canvas / MSE
```

A separate binary, not a module in `jawn-audio`:

- A decoder fault, a GPU reset or a model/codec swap cannot take the sound
  card path with it. This is the exact argument for `jawn-asr`
  (`docs/engine-asr.md:24-38`).
- The default `jawn-audio` build and its dependency set stay unchanged; the
  workspace lock gains only the empty crate, and the audio suite does not
  observe it.
- The manager can say “no video engine” and keep the browser path, as it
  already does for audio (`lib/JawnOS/Audio/Engine.pm:15-20`).

The control socket is the existing JSON-line shape
(`engine/src/socket.rs:1757-1771`), with a sibling path such as
`$XDG_STATE_HOME/jawnos/video/video.sock` or a `JAWNOS_VIDEO_SOCKET` override.
The manager connects one client at a time, exactly as `JawnOS::Audio::Engine`
does (`lib/JawnOS/Audio/Engine.pm:1-36`).

### 4.2 The frame graph

The smallest graph that serves all three jobs:

```rust
// The crate in this change (engine/crates/jawn-video/src/lib.rs).
pub enum PixelFormat { Rgba8 }
pub struct Frame { /* width, height, stride, pts (ns), RGBA data */ }
pub trait Effect: Send {
    fn name(&self) -> &'static str;
    fn apply(&self, frame: &mut Frame);
}
pub struct Pipeline { /* ordered effects */ }
```

Phase 1 adds the nouns around it, without changing `Effect`:

```rust
pub struct FrameContext {
    pub master_sample: u64,   // the audio engine's count
    pub rate: u32,            // 48_000 on the house machines
    pub frame_index: u64,
}

pub trait Source {
    fn name(&self) -> &'static str;
    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError>;
    fn describe(&self) -> SourceInfo;
}

pub trait Sink {
    fn name(&self) -> &'static str;
    fn write(&mut self, frame: &Frame) -> Result<(), SinkError>;
    fn finish(&mut self) -> Result<(), SinkError>;
}
```

A `VideoPlan` mirrors `ChannelPlan` (`engine/crates/jawn-audio-dsp/src/plan.rs:72-115`):

```json
{
  "source": {"kind": "file", "path": "/abs/movie.mp4", "loop": false},
  "size": {"width": 1280, "height": 720},
  "fps": 24,
  "inserts": [
    {"name": "brightness", "controls": {"level": 58}},
    {"name": "sharpen", "controls": {"amount": 35}, "bypass": true}
  ],
  "sinks": [
    {"kind": "preview", "port": 0},
    {"kind": "broadcast", "port": 0},
    {"kind": "peer", "target": "livingroom", "fps": 24, "quality": "720p"}
  ],
  "max_height": 720,
  "max_fps": 24
}
```

`max_height` and `max_fps` are optional program caps for an ffmpeg file
source. Both never upscale or speed up: the source's own shape is probed first
and the cap only lowers it. `max_fps` drops frames at decode (ffmpeg's `fps`
filter), so it saves scale, RGBA and encode work rather than only retiming the
output. A plan with geometry, a timeline or a speed/retime stage ignores the
caps, because those stages own pixels or the timeline.

The plan is validated and repaired on read (`lib/JawnOS/Audio/Plan.pm:225-260`
is the audio precedent). An unknown effect is dropped whole, a control outside
its range is clamped or refused, and a sink this machine cannot bind is
reported `silent` rather than failing the whole plan (the patchbay's rule,
`engine/src/patchbay.rs:210-258`).

A plan may carry an optional top-level `max_height`: the source then decodes at
that height (aspect preserved, even dimensions, never upscaled), so effects and
the RGBA pipe run at the output size rather than the source's. Music maps its
Quality tier to it: `720p` 720, `1080p` 1080, `4K (2160p)` 2160 and
`8K (4320p)` 4320; a geometry plan ignores it, because crop coordinates are in
source pixels. The engine caps the decoded size at the source and never
upscales, and it refuses more than 1080 lines without a hardware H.264 encoder,
where the route's spawn/stream error is the fallback path. Studio sends no
`max_height` and keeps the source shape, so its stream keeps the default 1080
ceiling.

### 4.3 The clock model

Audio is the master. Video follows.

- The audio engine already carries the master's sample position in every
  datagram (`engine/crates/jawn-audio-core/src/proto.rs:66-79`) and estimates the offset between a
  local counter and the master (`engine/crates/jawn-audio-core/src/session.rs:86-123`).
- A video frame carries `pts` in nanoseconds. Convert to master samples with
  `pts * 48_000 / 1_000_000_000` (at 48 kHz, 1 ms = 48 samples).
- A sink presents frame *n* when `master_sample >= frame_pts(n)`. If the
  current master is later than the frame's end by more than one frame, drop it
  and advance; if the master is ahead by less than a frame, hold the previous
  frame. Never sleep for a frame duration without re-reading the master.
- A **backward jump** in the master is a seek. When the new sample is behind the
  previous one by more than `max(2 frames, 250 ms)`, the engine seeks the
  program source to the new `pts` and maps its `pts` straight through again, so
  the next frame is the one due at that position. A smaller backward step is
  measurement jitter and holds as above. Forward jumps keep the drop rule.
- The browser's current element clock is a **temporary** master for a browser
  take. In Phase 2 the audio engine's session becomes the master; until then,
  the engine follows the element's reported time (`state` messages,
  `public/js/music.js:7155-7170`) and the existing receiver delay
  (`delay_ms`, `perl/Music/03_remote_video.pl:138-149`).
- The per-peer lead is not a constant. The source keeps the audio receiver's answer
  per output (`public/js/music.js:505-512`), and the receiver's own buffer is
  `perl/Music/01_remote_audio_receiver.pl:264-276`; the picture waits the same
  amount (`public/js/music.js:7129-7135`). The video engine reads that same
  number rather than inventing a second lip-sync estimate.

The Music app's current workaround proves the need: on WebKitGTK, capturing the
main video element makes the picture present about a second behind its clock,
so it feeds a hidden audio-only element instead (`public/js/music.js:213-249`).
A native clock plus a video sink removes that whole class of workaround.

### 4.4 Wire choices

| Path | First choice | Why | Keep as fallback |
| --- | --- | --- | --- |
| Manager ↔ engine | JSON lines over UNIX socket / loopback TCP + token | Same as audio; owner-only; no public listener (`lib/JawnOS/Transport.pm:1-30`) | CLI flags, as `jawn-audio` already has |
| Engine → local browser preview | WebSocket binary: raw RGBA at low fps/size first, then fMP4/WebM | Loopback has the bandwidth, and raw frames avoid a codec in Phase 1 | Canvas/`<video>` element path |
| Engine → Music window | Fragmented MP4 or WebM over the existing WSS | MSE is broadly available in Qt WebEngine (Chromium); one stream, one clock, browser-side decode | WebCodecs for frame-level control where supported; `<video>` file playback otherwise |
| Engine → remote_machines | Fragmented MP4/WebM over the signed WSS rail | Reuses `remote_machines`, `peer_verify`, `peer_secure_url`, `ws_port`; no new listener; one encode fans out | Current MJPEG frame pump (`perl/Music/03_remote_video.pl:195-278`) |
| Many peers, sub-200 ms | WebRTC (later) | Congestion control, NACK/PLI, jitter buffer | Not now: WebRTC is not a transport in this tree (`docs/AGENTS-facts.md:27`), and it needs signaling, ICE/TURN and an SFU |

Why **not** raw RGBA beyond loopback: 720p30 is ~885 Mbit/s (§3.4). Why **not**
MSE as the only answer: it adds 1–3 s of buffer unless the fMP4 is built for low
latency, and a seek is expensive. Why **not** WebRTC now: the value is real but
the cost is a second transport and a second security model; the signed WSS rail
already exists and is measured by the audio path. Revisit only when a measured
WS latency misses the target.

Why **WebCodecs** is attractive but not the baseline: it gives frame-level
decode control and avoids MSE's buffer, but support and behavior in Qt
WebEngine must be measured on the house machines. It is an enhancement, not the
contract.

### 4.5 The control commands

Keep the existing vocabulary. A future engine answers:

```json
{"cmd":"video","action":"plan","plan":{...}}
{"cmd":"video","action":"replan","plan":{...}}
{"cmd":"video","action":"start"}
{"cmd":"video","action":"stop"}
{"cmd":"video","action":"pause"}
{"cmd":"video","action":"resume"}
{"cmd":"video","action":"status"}
{"cmd":"video","action":"record","on":true,"path":"/absolute/out.webm","crf":30}
{"cmd":"video","action":"record","on":false}
{"cmd":"param","target":"video","name":"brightness.level","value":0.58}
{"cmd":"param","target":"video","name":"sharpen.bypass","value":1}
```

`record` writes the final program frame — after geometry, the timeline and the
overlay — from the same `Frame` the sinks receive, as raw RGBA8 with the row
padding packed out. `path` must be absolute and end `.webm` (libvpx-vp9) or
`.mp4`/`.mov` (libx264); a zero-byte existing file is allowed because the
manager reserves the name, anything larger is refused, and `crf` is optional
(`0..51`, default `30`). With no run the request is armed for the next `start`
(`armed:true`); while running it is queued (`queued:true`) and the encoder
starts on the first output frame, taking its size from that frame and its rate
from the program. `on:false` closes stdin, waits for ffmpeg and clears the
recording; `stop` finalizes a live one before joining the worker. A spawn or
encode failure lands in `status.recording.error` and never stops the preview.
`status` carries `recording: {on, armed, path, frames, width, height, error}`;
`path` stays visible after a stop so the caller can find the file. It also
carries `hwaccel: {encoder, probed}` — `encoder` is `unprobed` until the stream
sink first selects one, then `software`/`vaapi`/`qsv`/`nvenc` — and
`max_height` when a cap is in force. Reading status never runs the encoder
probe; the one-time `jawn-video: hwaccel=…` stderr line lands in the supervisor
log.

`pause` idles the running worker in place: it stops asking the decoder for
frames and presents none, while the decoder, encoder, sinks, loopback relay and
the browser's MediaSource all stay. The browser keeps the last frame it
received. `resume` continues from that frame and restarts the wall-clock
pacing, so no held frames burst and no seek is needed. A seek that lands while
paused presents exactly one frame at the new position, then idles again. Both
commands are idempotent and never stop or rebuild the run; `status.paused` is
true only while a run is alive and paused. `status` also reports `max_height`,
`max_fps` and the effective `fps {numerator, denominator, value}`. `status` carries
`last_error` (the most recent source or sink failure) and `end_reason` — `"eof"` for
a natural source end, `"error"` for a fault, `null` while a run is alive. A clean
finish clears a stale `last_error`, so a recovered decoder restart cannot make the
finished episode look like a fault.

`param` is the same live path as the audio strip's inserts
(`engine/src/socket.rs:1830-1850`); bypass is a parameter, not a new plan. A
video plan that names a sink this machine cannot bind is reported `silent` and
contributes nothing, never an error for the whole graph.

`replan` is the live effect-rack edit, added 2026-12-01. It takes the same
`inserts` / `geometry` / `timeline` shape as `plan`, ignores `source` and
`sinks`, repairs and validates exactly as `plan` does, and never restarts the
decoder or encoder: it moves only the pipeline generation, so the worker rebuilds
the chain and keeps every sink and the running stream. A change that would alter
the output size (a crop/scale/rotate that resizes) cannot be applied in place
because the stream sink is bound once at its size; the reply is
`{"ok":1,"rebind":true}` and the caller restarts the run with `plan`/`start`.
An applied change answers `{"ok":1,"rebind":false, ...}`, and an engine that
does not know the action answers `ok:0`, which every caller treats as the old
fallback. Music uses it for the pedalboard and the enhancement preset, so a
colour change no longer gaps the picture.

---

## 5. Effects catalogue

### 5.1 Mapping the audio insert pattern

The audio contract is one list of names and controls, implemented twice
(`docs/studio-effects.md:1-25`; `engine/crates/jawn-audio-dsp/src/effect.rs:1291-1360`). Video keeps
the same shape:

- A wire name (`grayscale`, `brightness`, `mirror`, …).
- A control list, UI `0..100`, mapped by each side to natural units
  (`Brightness` maps `level` to `delta` already).
- A bypass flag carried in the plan, changeable live.
- A chain order, applied left to right.
- A browser implementation for the fallback and a native implementation for the
  engine.

An effect that cannot be mono (a stereo widener, in audio) is browser-only. A
video effect that needs alpha or a second frame (chroma key, crossfade) is
native-only until the browser implementation exists; the contract says which
side owns it rather than faking it.

### 5.2 The catalogue

| Name | Purpose | Controls (UI `0..100`) | First side |
| --- | --- | --- | --- |
| `grayscale` | Rec. 709 luma | `mix` | native (in this crate) |
| `brightness` | additive lift/cut | `level` | native (in this crate) |
| `mirror` | left/right flip | `axis` | native (in this crate) |
| `contrast` | pivot contrast | `amount`, `pivot` | native |
| `saturation` | luma-preserving saturation | `amount` | native |
| `hue` | hue rotation | `degrees` | native |
| `color_balance` | shadows/mids/highlights | `low`, `mid`, `high` | native |
| `sharpen` | unsharp mask | `amount`, `radius` | native |
| `blur` | separable box/gaussian | `radius` | native |
| `vignette` | edge darkening | `amount`, `radius` | native |
| `grain` | film grain | `amount`, `size` | native |
| `crop` | visible rectangle | `x`, `y`, `width`, `height` | native |
| `scale` | fit/fill/letterbox | `width`, `height`, `mode` | native |
| `rotate` | quarter turns | `turns` | native |
| `chroma_key` | key on a colour (single source: fill colour) | `hue`, `tolerance`, `softness`, `min_sat`, `fill_r`, `fill_g`, `fill_b` | native |
| `cartoon` | posterize + edge darkening | `levels`, `edge`, `threshold` | native |
| `sepia` | brown-tone matrix, mix with the original | `mix` | native |
| `colourize` | heuristic luma→tint (suggests colour; does not recover it) | `strength` | native |
| `luma_key` | key on brightness | `level`, `softness` | native |
| `overlay` | text or image | `x`, `y`, `opacity` | native |
| `subtitle` | the Music track's cue | (text, not a knob) | native |
| `crossfade` | two clips | `duration` | native (timeline stage) |
| `wipe` | directional transition | `direction`, `feather` | native (timeline stage) |
| `freeze` | hold a frame | `frames` | native (timeline stage) |
| `lut` | 3D LUT | `preset`, `amount`; optional `file` | native |
| `lift_gamma_gain` | lift/gamma/gain plus temperature and tint | `lift`, `gamma`, `gain`, `temperature`, `tint` | native |
| `duotone` | luminance mapped to a two-colour ramp | `shadow_r/g/b`, `highlight_r/g/b`, `mix` | native |
| `bloom` | thresholded bright pixels, blurred and added | `threshold`, `radius`, `amount`, `tint` | native |
| `lens_distortion` | barrel/pincushion UV warp | `amount` | native |
| `chromatic_aberration` | radial RGB split | `amount` | native |
| `gaussian_blur` | separable Gaussian | `radius` | native |
| `kawase_blur` | dual-filter Kawase | `radius` | native |
| `motion_blur` | directional blur | `angle`, `distance` | native |
| `zoom_blur` | radial blur from a focus point | `amount`, `cx`, `cy` | native |
| `unsharp` | unsharp mask with a radius | `amount`, `radius` | native |
| `film_grain` | animated procedural grain (pts-seeded) | `amount`, `size` | native |
| `glitch` | block displacement, scanlines, RGB split | `amount`, `block` | native |
| `crt` | curvature, scanlines, phosphor mask, jitter | `curvature`, `scanlines`, `mask`, `jitter` | native |
| `pixelate` | UV quantization | `size` | native |
| `halftone` | dot-matrix halftone | `size`, `mix` | native |
| `transform` | pan, zoom and rotate in place, around a chosen anchor | `x`, `y`, `zoom`, `rotate`, `anchor_x`, `anchor_y` | native |
| `perspective` | pin the four corners (a homography) | `tl_x/y`, `tr_x/y`, `bl_x/y`, `br_x/y` | native |
| `shape_mask` | feathered rectangle/ellipse alpha mask | `shape`, `x`, `y`, `width`, `height`, `feather`, `invert` | native |
| `trails` | bounded ring-buffer frame echoes | `count`, `decay`, `mix` | native |

**The speed stage is not an insert.** `{"time":{"speed":50,"mode":"blend"}}`
is a plan-level stage (`engine/crates/jawn-video-core/src/retime.rs`) that wraps a
**silent** source in `RetimedSource`: output frame *i* is read from source
position `i * speed / 100`, nearest or frame-blended, and re-stamped with an
output `pts`. A source with an audio path is never wrapped, because moving its
picture against its own sound is exactly the sync failure the contract forbids.
`replan` refuses a speed change with `rebind`, so the caller restarts the run
and the worker builds the new wrapper. Optical-flow interpolation is not
implemented; nearest and frame blend are.

**Blend modes are a two-source transition.** A switch's `transition` may name
`kind:"blend"` plus a `mode` (`normal`, `multiply`, `screen`, `overlay`, `add` or
`difference`); `mixer.rs` calls `timeline::blend_frames_mode`, the same integer
math as a crossfade, and the Studio switcher's Blend button selects it. The
browser fallback maps the modes onto the canvas compositor. A blend needs two
pictures, which is why it is a switch transition rather than a per-source
insert.

The first three are implemented in `engine/crates/jawn-video/src/lib.rs`. The extended families live in `engine/crates/jawn-video-core/src/effects/` (`color`, `optics`, `spatial`, `style`, `time`); `plan.rs` registers every name above. `chroma_key` also has a `spill` control, and its `softness` is the edge feather.
`crossfade`, `wipe` and `freeze` are **timeline** effects: they need two frames
or the previous one, so Phase 1 gives them a separate stage rather than
mutable state hidden inside the stateless `Effect` trait. The browser fallback
can implement the colour and geometry rows with canvas filters or WebGL; the
timeline rows stay native or are omitted, exactly as the audio side omits a
native-only insert from the browser.

### 5.3 The API, stated once

- `Frame` owns width, height, stride, `pts` (ns) and RGBA bytes. Padding is
  part of the invariant and effects preserve it.
- `Effect::apply(&self, &mut Frame)` is the stateless pixel contract. It must
  not change dimensions, stride or format.
- `Pipeline` is the ordered chain; `apply` runs each effect on the previous
  result. Empty is the identity.
- **Effects never re-time a frame.** Every effect in `lib.rs` and `effects/`
  leaves width, height, stride, format and `pts` untouched (the `trails`
  effect keeps its history in a mutex but restores the current `pts`, and
  resets on a backward seek). The worker compares a frame's `pts` to the audio
  `master_sample` to hold, drop or present it, so preserving `pts` is what
  keeps picture and sound lined up with any pedal chain, including a live
  bypass toggle. `plan.rs` has a catalogue-wide test for this invariant.
- **The clock follows the heard sound.** `JawnOS::Video::Clock::clock_sample`
  subtracts the audio output's queue from the transport position (the status's
  `buffer + period`, or an explicit `latency_frames`/`latency_ms`). An audio
  engine that later routes Music through its insert chain reports that chain's
  latency in the same field, so picture and sound stay together through audio
  pedals as well as video ones.
- **A `.cube`/`.3dl` file LUT** is named by an insert's optional `file` field;
  the engine reads it when the pipeline is rebuilt, never per frame, and a bad
  path falls back to the insert's preset look instead of failing the plan.
- A `Source`/`Sink` pair puts a decoder in front and a preview/broadcast sink
  behind; the first test-pattern source and PNG file sink are in this crate.
  `FrameContext` carries the master sample, rate and frame index for timeline
  stages.
- Codecs, GPU surfaces, YUV formats and network sinks are **not** in this
  crate. They are adapters around it.

---

## 6. Security, auth and multi-machine routing

Reuse the existing signatorial/remote model; do not invent a second one.

- **Local.** The control socket lives in the user's state directory with owner
  permissions (`lib/JawnOS/Audio/Engine.pm:38-60` shows the audio convention).
  A browser preview binds loopback only, and a port of `0` is answered with the
  granted port, like the audio monitor (`engine/src/socket.rs:1776-1815`).
- **Browser.** The Music video socket checks
  `$c->session('authentication') eq 'approved'`
  (`perl/Music/04_music_websockets.pl:96`); the source role checks the same
  (`:122`). Keep the session cookie as the browser's proof; no new token in
  a query string.
- **Peers.** A peer connection carries `peer=1&signatorial=…`, is matched
  against `remote_machines.pubkey`, and is verified with `subs::peer_verify`
  (`perl/Music/04_music_websockets.pl:27-30`). The URL goes through
  `subs::peer_secure_url`, and the request is signed
  (`perl/Music/03_remote_video.pl:66-75`; `subs::peer_sign_request`,
  `lib/JawnOS/Domain/Crypt.pm:465`). A relayed Studio request must also pass
  `studio_remote_peer_ok` (`lib/JawnOS/Controller/manager_misc9.pm:4373-4377`).
- **Target selection.** Only an active row, not the server, and not this
  machine's own stale loopback row, may be a video output
  (`perl/Music/03_remote_video.pl:20-56`). `mvo` is the per-machine on/off map;
  a missing entry is **off**, so a refresh cannot switch a peer on.
- **Consent.** The TV box is an explicit per-machine choice
  (`templates/apps/music/audio.html.ep:77-107`). Never default a new machine to
  receiving a picture.
- **Untrusted frames.** Cap dimensions and allocation before decoding; reject
  a stride that is too small or unaligned (the `Frame::from_rgba` rules);
  cap the receiver queue (the browser already does, `public/js/music.js:7291-7296`);
  never run a decoder in the manager's process. Treat subtitle text as text,
  not HTML (`public/js/music.js:7168-7185`).
- **No new public port.** The peer rail is the existing WSS on `ws_port`; the
  manager relay is in-process (`perl/Music/04_music_websockets.pl:14-22`).

---

## 7. Failure modes and fallbacks

| Failure | What happens | Fallback |
| --- | --- | --- |
| No Rust toolchain / no `jawn-video` | The manager does not start a video engine | Browser `<video>`, `MediaRecorder` and the current ffmpeg MJPEG pump (§2) |
| Engine crashes | The supervisor respawns it; receivers keep the last frame and show “stopped” | Browser path; the existing overlay already says “The picture stopped” (`public/js/music.js:7255-7265`) |
| Engine wedged (answers `status`, no frames) | The supervisor polls the stream, preview or broadcast run's `frames` and its bound port; a live run with none for 10 s, or a stream plan whose start never bound a port and recorded no error, is stopped and a fresh engine started (`perl/Video.pl`) | The viewer's relay closes and reconnects to the new run; a pause, a bound port, a named `last_error` or a clean `eof` is not a wedge and is left alone |
| Startup diagnostic cannot write stderr | The one-line hardware-probe announcement is a best-effort write; a failure is ignored, so a deleted pty cannot panic the probe's `OnceLock` | The probe answer is still cached and every later start runs normally (laptop, 2026-12-14) |
| Codec unsupported | The engine refuses the file by name, not a crash | Transcode/remux on request, or hand the file back to the browser |
| No GPU | CPU effects and CPU encode | Lower size/fps; MJPEG |
| Network loss / backpressure | Drop the oldest frame, keep audio, request a keyframe on recovery | Hold the last frame; do not grow an unbounded queue |
| Clock lost | Freeze on the last frame; the clock clear falls back to the wall deadline | Browser element clock until the session returns |
| Seek backward | Seek the program source to the new master sample and re-anchor its `pts`; a switch in flight is dropped | Hold the last frame if the source cannot seek |
| Decoder process dies | Rebuild the source up to three times, seeked to the last program `pts`; sinks and a running recording stay alive | End the preview with the error after the budget |
| Peer dies | Existing three-try reconnect (`perl/Music/03_remote_video.pl:78-90`) | Turn the output off after the backoff; do not broadcast into a dead room |
| Audio engine absent | Video still renders and previews | Mute/video-only; no shared clock promise |
| Manager restarts | The engine keeps its own state; the next status reports it | The controller reconnects and reads status, as audio does |

The rule is the same as the audio engine's: a missing optional dependency is an
answer, not a reason to start something detached
(`lib/JawnOS/Audio/Engine.pm:15-20`).

---

## 8. Phased plan

### Phase 0 — research, PoC and the measured decision (done, 2026-11-29)

**Result:** `docs/video-engine-phase0.md`. Three 720p effects run in 4.09 ms
(p95 4.41); the pipeline is flat at 13.3 MB over 54,000 frames. GStreamer is the
first backend; H.264 is the live codec, VP9 the file codec; hardware decode is
absent on the house box. The remaining unmeasured items are listed there.

- This crate: `Frame`, `PixelFormat`, `Effect`, `Pipeline`, `Grayscale`,
  `Mirror`, `Brightness`, unit tests. No decoder, no network, no link into
  `jawn-audio`.
- **Done:** measured the current paths before choosing a backend: ffmpeg MJPEG
  latency and bytes, Qt WebEngine decode/paint, and the browser's own canvas
  readback on the house box. `getUserMedia` formats still need a camera.
- **Done:** benchmarked GStreamer and the ffmpeg subprocess on 720p and 1080p
  H.264/VP9, recording CPU, memory, first-frame time and license surface. The
  system/hardware decoder was unavailable on the house box (no `/dev/dri`, the
  GStreamer `va` plugin exposes 0 features). Glass-to-glass latency still needs
  a camera and the real desktop view.
- **Gates met:** three effects at 720p in 4.09 ms (target under 8 ms); RSS flat
  at 13.3 MB over 54,000 frames (30 minutes at 30 fps); the codec/license
  decision is written in `docs/video-engine-phase0.md`.

### Phase 1 — frame graph and effects

**Implemented in the tree** (`engine/crates/jawn-video/**`; the default build still has no dependencies — `gst` and `serve` are opt-in features):

- `src/context.rs` — `FrameContext` (master sample, rate, frame index) plus
  `samples_to_pts_ns` / `pts_ns_to_samples`, exact on the 48 kHz millisecond
  boundary.
- `src/source.rs` — `Source`, `SourceInfo`, `FrameRate`, `TestPatternSource`
  (SMPTE-like bars over a moving grayscale ramp, or a solid colour; finite or
  open-ended). The GStreamer file source lives in `src/gst.rs`, implements
  `Source`, and sits behind an optional `gst` feature that is **not** in the
  default build, so this crate still compiles and tests on a machine with no
  GStreamer.
- `src/sink.rs` — `Sink`, `PngFileSink` and `encode_png`, a dependency-free PNG
  writer (stored-deflate IDAT with CRC-32 and Adler-32), verified by writing a
  frame and reading it back with `magick identify`. The same module now carries
  `PreviewSink`: a loopback `127.0.0.1` listener that sends one client a fixed
  32-byte `PreviewHeader` (magic `JVID`, version, width, height, stride,
  sequence, `pts`) followed by the frame's raw RGBA bytes. A missing, slow or
  dead client is dropped, never an error; the frame is best effort.
  `BroadcastSink` reuses that exact wire shape for many viewers: it binds
  `127.0.0.1` (port `0` allowed), accepts up to sixteen clients on a
  non-blocking listener each frame, and writes the same header and pixels to
  every one. A failed write drops only that viewer, and `finish` closes them
  all. It is loopback-only and the source for the manager's broadcast route.
  The sink can also send Motion JPEG instead of raw RGBA: the plan's broadcast
  sink takes `{"kind": "broadcast", "port": 0, "format": "mjpeg"}`, while
  `{"kind": "broadcast", "port": 0}` (or `"format": "jvid"`) means raw JVID.
  The status sink reports the chosen `format` beside its `port`, so the manager
  knows what to expect without guessing. MJPEG frames reuse the Music player's
  `MVID` framing: a 16-byte header (little-endian magic `0x4D564944`, a
  little-endian `f64` media time, a little-endian `u32` sequence) then one JPEG.
  Raw `JVID` is sharper and cheaper on the same-machine loopback; Motion JPEG is
  the compatible default for remote screens, because `public/js/music.js`
  already decodes it and its frames are far smaller over the peer rail.
- `src/lib.rs` — the pixel-preserving effect catalogue: `grayscale`, `mirror`,
  `brightness`, `contrast`, `saturation`, `hue`, `color_balance`, `sharpen`,
  `blur`, `vignette` and `grain`. All are deterministic integer paths; `hue`
  holds the SVG hue-rotate matrix in Q12 fixed point, and `grain` hashes the
  pixel and the frame `pts` rather than using a random source. Effects that
  change dimensions (`crop`, `scale`, `rotate`) or need two frames
  (`crossfade`, `wipe`, `freeze`) are deliberately absent: the `Effect`
  contract forbids the first group, and the second needs a separate stage.
- `src/plan.rs` — `VideoPlan`/`Insert` with `validate`/`repair` driven by one
  `CONTROL_RANGES` table. Unknown effect names are dropped, a known control is
  clamped to its natural range (for example `blur.radius` `0..=64`,
  `hue.degrees` `-180..=180`, `saturation.amount` `-100..=100`), bypass and
  chain order are preserved, and a control the table does not name is ignored
  so a newer pedal does not fail an older engine. `pipeline()` and `apply()`
  run the plan through the existing `Pipeline` in chain order.
- `src/ffmpeg.rs` — `FfmpegSource`: a runtime-optional `Source` over the
  `ffmpeg` subprocess (raw RGBA), with `probe` via `ffprobe`. It is the
  always-available decode path and the emergency fallback in §7; ffmpeg's own
  demuxers mean it handles any container the system ffmpeg does, including
  `.avi`.
- `src/gst.rs` — `GstSource`: the Phase 0 backend, `decodebin → videoconvert →
  appsink`, behind the non-default `gst` feature. The house box has the 1.26.2
  `*-dev` headers; a machine without them still builds and decodes through
  ffmpeg.
- `src/serve.rs` + `src/bin/jawn_video.rs` — the opt-in `serve` feature: the
  `jawn-video --serve` binary, one JSON object per line, `video
  plan/start/stop/status/clock` and `param`, a Unix socket in the state
  directory, and a worker that owns its source, sinks and pipeline. `plan`
  repairs and clamps; a `param` rebuilds the chain; a new plan rebuilds the
  sinks. The `clock` action accepts the audio engine's `master_sample` and
  `rate`; the worker presents, holds or drops a frame against it and falls back
  to its wall deadline when the clock is cleared. `scripts/build_video.pl`
  stages `perl/video/jawn-video` with `serve`, adding `gst` when `pkg-config`
  finds the headers, and the git watcher restages a staged binary after a pull.
- `lib/JawnOS/Video/Engine.pm`, `perl/Video.pl`, `perl/President.pl` — the Perl
  control plane: one JSON command per Unix-socket connection, and a supervisor
  that adopts, locks, backs off and is started by President when the staged
  binary is present. A missing binary is the ordinary optional-engine answer.
  Adoption checks that the process on the socket still runs the staged file
  (`/proc/net/unix` maps the socket to its owner; a replaced or deleted
  executable is stopped and the staged one started), so a pull's rebuilt engine
  is not held back by an old process surviving across restarts.
- `/manager/studio/video` in `perl/Music/04_music_websockets.pl` — the browser
  WebSocket: control JSON in, the engine's reply out as text, and each preview
  frame (the 32-byte `JVID` header plus RGBA) as one binary message. The
  manager relays the raw loopback preview; it never decodes or re-encodes. The
  route raises Mojo's incoming WebSocket message cap to the manager's publish
  frame cap, because a browser-published 720p camera frame is several megabytes
  and the default 256 KiB cap would close the socket with 1009.
- `/manager/studio/video/program` — the broadcast WebSocket, also authenticated:
  each viewer opens its own loopback connection to the engine's broadcast sink
  and the route relays the sink's frames (raw `JVID`, or `MVID` Motion JPEG when
  the plan asked for it) as binary messages. The frame's wire format is the
  engine's, not the viewer's, so the manager passes the status sink's `format`
  into the remote source hello rather than assuming JVID. The splitter accepts
  both shapes: a `JVID` frame ends at its 32-byte header's `stride * height`,
  while an `MVID` frame ends at its JPEG's EOI. No manager-side fan-out: the
  engine broadcasts, and every viewer is independent of the Studio preview.
  The last viewer leaving stops neither the engine nor the preview.
- `public/js/manager/studio/21_video_engine.js` — the Studio canvas: opens the
  socket, sends a source selection and `start`, parses `JVID`, and paints the
  RGBA rows. The camera preview steps aside while it runs.
- The Studio source selector and `studio_video_source_resolve`: `test` is the
  deterministic pattern; `path` is an absolute, readable video file inside the
  media roots (symlinks resolved); `take` accepts a server-backed take (a
  `take_file` is WAV-only, so a recorded audio take is refused; a `blob:` URL
  means the take must be saved or imported first); `music` reads the player
  cache and refuses a peer-owned track; `camera` is a native V4L2 capture node
  (`{kind:"camera", device:"/dev/videoN", width, height, fps}`) the engine
  opens itself through ffmpeg's `v4l2` input. The engine's `cameras` action
  lists the machine's `/dev/video*` nodes (path, name, index),
  `GET /manager/studio/cameras` exposes that list, and the Video panel adds
  those cameras to its source list. Choosing one takes the engine-native path;
  the browser `publish` camera path remains the fallback when the engine or a
  device is absent. A browser blob never reaches the engine.
- `src/camera.rs` — `CameraHub`: one native V4L2 capture per device (its mode
  must match), fanned out to `CameraSubscriber` sources. A Studio program
  source, a Studio channel camera and the vision worker subscribe to the same
  capture; the last subscriber leaving stops the ffmpeg child. A held device
  reports `camera /dev/videoN is busy (another application is using it)`
  instead of the raw ffmpeg error. The `cameras` action also reports `active`
  captures with their subscriber count.
- `src/camera_watch.rs` — `CameraWatch`: one hub subscriber per browser camera
  channel, streaming JVID frames on a free loopback port. The engine actions
  `camera_watch_start`, `camera_watch_stop` and `camera_watch_status` manage
  them; the manager's `/manager/studio/camera` websocket relays the frames to
  the page and stops the watch when the socket closes. A watch adopts the
  active capture's mode, so Studio and vision share one physical capture. An
  engine-backed channel that is the program with no preview camera reads this
  capture as a `camera` program source directly, so the preview needs no
  browser publish round trip; with a preview camera the publish sinks still
  carry both cameras for an in-place switch.
- **Cameras across machines:** the same camera watch and signed
  peer rail carry a camera from the machine that owns it to another. The
  provider's `/manager/studio/camera` also accepts a peer request
  (`peer=1&signatorial=…`, verified against `remote_machines.pubkey`) and
  starts one engine camera watch on the shared hub, so a local Studio or vision
  subscriber shares the same physical capture. `camera_watch_start` also takes
  a `format` (`jvid` default, or `mjpeg`): an MJPEG watch uses the broadcast
  sink's ffmpeg encoder (q 10, 720 height cap) and sends a 16-byte MVID header
  and one JPEG per frame, which the peer share asks for so a 640×480 camera is
  a few tens of KB per frame instead of 1.2 MB. The consumer's
  `/manager/studio/camera` accepts `target` (a peer uuid) beside the device and
  mode, dials the provider's signed websocket and relays the same JVID frames
  and refusal sentences (including the busy sentence) to the page. `GET
  /manager/studio/cameras?target=<uuid>` relays the provider's engine camera
  list, and the channel input picker lists every active peer's cameras beside
  the browser cameras; choosing one saves the peer and device on the plug. The
  page paints the frames into the same canvas MediaStream as a local engine
  camera. A remote camera has no direct local engine camera source, so when it
  is the program the existing publish sink carries it to the engine. A peer
  that is down or has no engine shows its sentence and never falls back to
  this machine's own camera.
- `src/vision.rs` — `VisionWorker`: the always-on vision subscriber on the
  camera hub. Its first stage is a 32×24 luma frame-difference gate, measured
  through `video` actions `vision_start` / `vision_stop` / `vision_status`
  (`frames`, `motion_frames`, `motion`); behind the gate, the hand pipeline
  (`src/vision_hands.rs`, `src/vision_hands_model.rs`) runs the MediaPipe hand
  detector, 21-point hand landmark model and gesture classifier at most ~10 Hz
  and reports `hands`, `gesture`, `gesture_score`, `models` and `model_error`.
  The face pipeline (`src/vision_face.rs`, `src/vision_face_model.rs`) runs the
  MediaPipe 128×128 face detector and 478-landmark mesh with iris at most 4 Hz
  continuously (eyes do not trip the luma gate) and reports `face`,
  `face_presence`, `face_features`, `face_gaze`, `face_models` and
  `face_error`. The optional `vision` feature links the LiteRT runtime through
  `LITERT_LIB_DIR` and carries an optional model directory
  (`docs/vision-engine.md`).
- `lib/JawnOS/Video/Clock.pm` and the supervisor's `feed_clock`: while the video
  engine is up, `perl/Video.pl` polls the audio transport status every 200 ms
  and forwards its `position` × `rate` as `master_sample`. A stopped or absent
  audio engine sends the clear form, so the worker falls back to its wall
  deadline. The audio engine is only read; never started, stopped or owned here.
- `src/geometry.rs` and `src/timeline.rs`: the video-effects geometry module
  (distinct from the UI scene's `engine/crates/jawn-ui/src/geometry.rs`, whose
  `Affine2D` is the retained-scene node transform); `crop`, `scale` (fit/fill/stretch)
  and `rotate` change dimensions in their own stage; `freeze`, `crossfade` and
  `wipe` blend the previous and current frames. The worker order is
  source → geometry → inserts → timeline → sinks. Timeline transitions are
  one-shot per run (a frame-to-frame blend, not a multi-clip timeline).
- The **Video panel** owns the program monitor; the transport keeps only the
  record-arm. Its switcher lists every video take by track and take, then Test
  pattern and Music, and Cut/Fade/Wipe switch the program. The engine's
  `switch` action performs the transition on two live sources, so the program
  and any engine sink see the cut/fade/wipe; the browser draws a transition
  only as a fallback when the engine is unavailable.
- A recorded video take is uploaded through
  `POST /manager/studio/take?action=upload` into the Studio take folder.
  `take_file` and `studio_engine_take_source_path` now accept
  `webm`/`mp4`/`mkv`/`mov`, so a fresh recording is server-backed and
  previewable without saving the song first. The engine's own `record` action
  writes the final program (after geometry, effects, timeline and overlay) to a
  reserved `studio-take-*.webm` in the same folder, so a take recorded from the
  Video panel is a server file from its first frame.
- The FX rack in `#studio_video_fx` builds the engine `geometry`/`timeline`
  plan from Crop/Scale/Rotate and Freeze/Crossfade/Wipe; Apply restarts the
  current source with the new plan. The overlay rack in
  `#studio_video_overlay` draws text, an icon or a saved Marker drawing; the
  manager converts that full-frame PNG to raw RGBA and the engine composites
  it, so the engine output carries it. A `spec` (text, icon, Marker and their
  positions) is rasterized by `lib/JawnOS/Video/Overlay.pm` instead, so an
  overlay can be set without the Studio page and a recording made headlessly.
  Marker's saved PNGs are served through `/file_open` by the gallery. The
  browser keeps a local overlay only when the engine is unavailable.
- `src/mixer.rs` and the `switch` action: the program holds one live source and
  one queued switch. A cut re-anchors the target at the next program pts; a
  fade/wipe blends the two over `duration_ms`. The program pts stays monotonic
  across a switch, so the clock rule does not jump. A failed target build keeps
  the current program and lands in `last_error`.
- `src/overlay.rs` and the `overlay` action: the manager rasterizes the
  browser's text/icon/Marker canvas to a PNG, converts it to tightly packed
  RGBA8, and sends the path/dimensions; the engine composites it after
  geometry/inserts/timeline and before the sinks. The overlay is in the engine
  output, not just the preview.

**Phase 1 is complete (2026-11-30):**

- The loopback **broadcast** sink and `/manager/studio/video/program` are in
  place for local multi-viewer program monitoring. The same program also
  reaches every remote machine enabled in Music's `mvo` remote video target
  map, over the existing signed `remote_machines` rail: the program route
  opens each enabled peer as a source on `/manager/music/video?peer=1`, and the
  peer's browser receiver draws the program's frames as they arrive, in either
  `JVID` or `MVID`. The manager forwards the engine's bytes unchanged, so there
  is no manager decode or re-encode and no new public port. Raw RGBA is larger
  than Motion JPEG, so the broadcast format list in the Video panel chooses
  between them, defaulting to Motion JPEG for remote screens and offering raw
  JVID for a sharper local picture; the choice is made when the preview starts.
  The Studio's older browser `MediaRecorder` path remains for a channel input.
- The overlay's two writers use a per-call temporary directory
  (`File::Temp::tempdir`, `lib/JawnOS/Video/Overlay.pm`), so they no longer
  assume one Studio writer at a time.
- **Browser fallback:** the colour and geometry rows become CSS filters,
  `clip-path`, `object-fit` and transforms on the camera/take previews; the
  timeline rows are omitted because they need two frames. The mapping lives in
  `public/js/manager/studio/23_video_fx.js` and is exercised by `t/520`.
- **Seek and re-anchor:** a backward master jump greater than
  `max(2 frames, 250 ms)` seeks the program source (`Source::seek_to`; ffmpeg
  input seek, GStreamer `FLUSH | KEY_UNIT`, test-pattern index) and clears the
  queued switch or transition. Forward jumps keep dropping frames.
- **Decoder restart:** a source failure rebuilds it up to three times, seeked to
  the last program `pts`; the sinks and a running recording stay alive. Budget
  exhaustion uses the ordinary error path.
- **Gate:** the plan validates and repairs like the audio plan; bypass and
  `param` move a live frame; the preview survives a decoder restart. The engine
  tests pin these; `t/517` pins the supervisor clock feed.

### Phase 2 — Music playback to the browser

- The engine decodes the Music file, applies the plan, and sends fMP4/WebM to
  the Music window over the existing WSS. The window feeds MSE (or WebCodecs
  where measured safe); the `<video>` element stays the fallback.
- Audio continues through the audio engine's session; video frames carry the
  master sample, and the receiver waits the audio receiver's measured lead.
- Seek, pause, resume and rate are control messages, not process signals.
- A **screen source** joins the same frame graph, not a second engine: the
  desktop portal/PipeWire or X11 capture on Linux, and the Windows Graphics
  Capture spike in `remote/spike/` on Windows. The capture produces frames; the
  plan, clock and sinks above carry them.

**First slice landed 2026-11-30.** The engine has a loopback `stream` sink
(`{"kind":"stream","port":0,"format":"fmp4"}`) that encodes the program as
H.264 baseline at a 720p cap with `-tune zerolatency` into fragmented MP4, and
reports `{"name":"stream","port":…,"format":"fmp4"}` in `status.sinks`. A new
`seek` action sets the program position before `start`, so the first frame is the
Music player's playhead. `/manager/music/video/mse` validates the Music file
through `studio_video_source_file`, refuses a Studio run (the engine is a
singleton), replaces a stale Music stream, plans/seek/start, polls the sink port,
and relays the loopback bytes unchanged. In the Music window a muted
`<video id="music_video_mse">` overlays `#video`, feeds a `MediaSource` with
`SourceBuffer.timestampOffset` set to the route's `start`, and follows the
original's clock (0.25 s drift correction). `#video` keeps the audio and stays
the fallback; a refused or closed stream removes the overlay without a dialog.
The plan's optional `mux_audio: false` keeps the source's audio out of the
stream: Music's Local audio path then plays the sound in jawnos-audio and paces
the pictures to that transport (`perl/Video.pl` `feed_clock`). The direct
transcode honours the same contract: with `mux_audio: false` it writes pictures
only (`-an`) and `-re` holds it to the source's native rate.

H.264 baseline fMP4 and VP9/WebM both play in the house's Qt WebEngine 6.8 MSE
(`MediaSource.isTypeSupported` true; a chunked baseline fMP4 reached
`readyState=4`), so H.264 remains the live codec per Phase 0. This slice caps
the stream at 720p, runs one Music stream at a time, and leaves pause/resume
browser-local and rate/enhancement mapping for the next slice. Its gate was
first measured on 2026-11-30; the entries below and the 2026-12-02 live re-run
record the result.

- Gate: A/V drift under 40 ms over 30 minutes; seek resumes in under 500 ms;
  720p30 under 6 Mbit/s; the browser path still works with the engine stopped.

**Engine-only local source (slice 1).** The Music local MSE overlay now runs only for a file whose picture the
browser cannot decode but whose container and audio it can. The server probes the file and the window asks
`MediaSource.isTypeSupported(video_mime)` and `canPlayType`; a browser-decodable file (`video_ok`) stays on `#video`
with its picture and its sound, and only `!video_ok && container_ok && audio_ok` starts the engine for a muted
picture while `#video` keeps the sound. Measured: an HEVC MP4 decodes audio-only in Qt WebEngine (`readyState 4`,
`videoWidth 0`, AAC audio, no error), so the engine draws it. AVI, general MKV and MPG take the engine-audio
path (slice 2), described below. The gate, the exact H.264 profile/level capability check, and the measurements are in
`docs/music-video-engine-source.md`.

**Slice 2 local source (landed).** The engine gives the sound as well as the picture: `StreamAudio`
(`engine/crates/jawn-video-core/src/sink.rs:1167-1180`) muxes the source's first audio stream beside the pictures (AAC in
fMP4, Opus in WebM), and the route announces the matching `mp4a.40.2` codec in its `stream` reply
(`perl/Music/04_music_websockets.pl:456-489`). The local MSE overlay is therefore the primary element for the
engine-audio containers (AVI/general MKV/MPG): it is unmuted and routed through the Music volume/equalizer graph,
`#video` is parked, and the transport (seek bar, play/pause, rate, currentTime) drives the overlay. A demuxable
container the browser can still play (HEVC) keeps its browser audio and the muted overlay. The library lists the
engine-only suffixes only where `music_video_engine_ready` is true (`perl/Music.pl:54-84`). The client and library
plan is `docs/music-video-engine-source.md` §10; the remaining engine work there is sealed `.enc` and the wall-clock
seek flag.

**Remote picture choice (2026-11-30).** Music's Audio drawer now has a Remote
picture selector, stored as `remote_engine` in the `music` `video` setting.
Compatible picture (the default) is the existing MJPEG pump. Engine picture
adds a `{kind: "broadcast", format: "mjpeg"}` sink to the Music MSE run beside
the local `stream` sink; the source socket dials that loopback broadcast port
instead of starting the pump and relays the same MVID frames to every enabled
`mvo` peer. One engine encode therefore serves all peers, and the peer receiver
is unchanged. The pump remains the fallback: if the engine is not running, or
its broadcast sink does not bind within the MSE route's poll window, the source
starts the pump exactly as before. Pause holds the last frame and a seek
discards and re-dials the new broadcast sink before falling back. Playback
speed is not carried on the engine path, because the engine owns its frame
clock. Engine picture needs the local MSE run to start the engine, so a browser
without MSE stays on Compatible picture. The choice is read when the source
socket connects, so changing it restarts the Music video.

**Phase 2 gate measured (2026-11-30, partial).** On the house box, Qt WebEngine
6.8.2 with a 1280x720 H.264/AAC source and the engine on the wall clock, a
controlled page applying the same 0.25 s follow as `music.js` measured the
fMP4 stream at 4.96 Mbit/s over 10 s (gate: under 6), the engine seeking to a
new frame in 287 ms, the route plus browser restart resuming in 553-603 ms
(gate: under 500), and the overlay running 0.9-1.3 s behind the audio element
(gate: 40 ms). The drift is the MSE buffer and encoder lead, which the 0.25 s
correction cannot close; the gate is not met. The run also found that
`addSourceBuffer` was given the bare `avc1.42C01F` instead of the full
`video/mp4; codecs="..."` MIME, so the real Qt engine refused the source buffer
and the overlay never opened; that is fixed here and pinned by t/535.
Multi-peer and 30-minute runs remain unmeasured.

**Phase 2 drift and seek fix (2026-11-30, unmeasured live).** The three measured
misses above are addressed at their cause, not by loosening a threshold. Live
A/V drift and seek latency are **not** re-measured here: the engine on the house
box belongs to a separate measurement, so the numbers below are construction and
cadence, not a gate verdict.

- *Fragment cadence.* A 1.0 s GOP meant `frag_keyframe` could only ever hand the
  browser a fragment once a second. `stream_rate` now targets a 250 ms GOP
  (`STREAM_GOP_MILLIS`), i.e. `-g`/`-keyint_min` = the nearest whole frame
  count; the bitrate cap (`-maxrate 5M -bufsize 10M`) is unchanged. Measured
  standalone (no engine): a 4 s 720p30 `testsrc2` encode with the sink's own
  argument list emitted keyframes on frames 9, 17, 25, ... - one every 8 frames,
  0.267 s - counted with `ffprobe -select_streams v -show_entries frame=key_frame`.
  The unit test pins the per-rate GOP table.
- *Anchor.* The overlay no longer chases the moving audio clock. When the route
  replies `stream`, the browser pauses `#video`, decodes the first fragment, and
  releases the sound and the picture together at the route's `start`
  (`musicVideoMseAnchor`). The engine owns the clock at that instant, so the
  constant encoder/fragment lead is removed by construction. The 4 Hz correction
  is now jitter only: inside the 40 ms gate it does nothing; up to 0.5 s it
  nudges the muted overlay's rate by 5% (no audio rate change, no pitch shift);
  only a known reset or a > 0.5 s desync rebases. The anchor's own seek of
  `#video` is guarded so it cannot ask for another engine seek.
- *Seek.* A `seek` control no longer stops the engine. When the run is up, the
  route stores `video_engine_seek` in place (the worker applies it before the
  next frame), drops and re-dials only this route's loopback, and replies with a
  fresh `stream`/`start`; the browser rebases a new source buffer on it. The
  decoder and the sink stay up. The full `stop`/plan/seek/start rebuild remains
  the fallback when the engine is not running or has no `stream` sink.

  The same measurement that produced the misses should run afterwards:
  "Reload `/manager/music/video/mse` on the house Qt WebEngine, compare
  `#music_video_mse.currentTime` to `#video.currentTime` over 30 minutes, and
time `musicVideoMseSeek()` from the control send to the first appended
  fragment." The gate stays open until that run reports. The 40 ms target is
plausible with the constant lead removed and the residual being two-element
clock jitter corrected at 4 Hz; if the run still shows a steady offset, the two
elements do not share a clock owner and the honest next step is a single-element
or WebCodecs path, not a tighter correction.

**Phase 2 live verification of v0.1.4156 (2026-11-30).** The live run found a
regression and a remaining miss in the first landed slice, both corrected here.

- *The anchor never ran at a nonzero start.* The overlay was only anchored from
  `updateend` when `overlay.readyState >= 2`, but with `timestampOffset = start`
  media time 0 has no data, so the overlay sat at `currentTime = 0`,
  `readyState = 1`, and the picture froze at every mid-song start and every seek.
  Only `start = 0` worked. The browser now parks the overlay on the first
  buffered range (`musicVideoMseStartTime` / `musicVideoMseSeekToBuffered`) at
  `sourceopen` and again on `updateend`, then anchors when a frame is decodable.
  The node harness now derives `readyState` from a real buffered range instead of
  setting it by hand, and carries a start-case table (`0`, `42`, `20`, `3600`);
  it failed on the pre-fix code for every nonzero start and passes now.
- *Seek measured 894 ms to the first new fragment,* 1177 ms to first playable and
  ~1.39 s click-to-playable (gate: under 500 ms). The route had polled engine
  status after the seek and only then re-dialled. It now remembers the bound
  stream port when the relay first opens, announces the new `stream`/`start`
  immediately (so the browser resets MSE while the engine works), and re-dials
  that exact port with no status poll; it still never stops, replans or re-probes
  the run. The remaining floor is the engine's own seek (`287 ms`, measured) plus
  the sink dropping the old client and spawning a fresh ffmpeg: the encoder's
  spawn-to-first-fragment is ~170-200 ms warm (350 ms cold) measured standalone
  on this box. That puts the unavoidable floor near 450-550 ms, so the poll is
  removed but the 500 ms gate may still be open. The live route must be
  re-measured after this change; the measurement is the same harness, timing the
  control send to the first appended fragment and to first playable, plus the
  30-minute drift comparison.

**In-place seek: keep the relay, respawn only the encoder (2026-11-30, unmeasured live).**
The v0.1.4157 live run met the drift gate (p50 26 ms, p95 36 ms, max 39 ms, 100%
within ±40 ms over 5 minutes) and the bitrate gate (5.02 Mbit/s), and fixed the
mid-song start, but the seek still missed: 798-1001 ms from the control send to
the first new fragment and 883-1157 ms click-to-playable (gate: under 500),
against a 2-7 ms route reply, a 287 ms engine seek alone, and a standalone ffmpeg
spawn-to-first-`moof` of 170-200 ms warm. The cause was structural:
`StreamSink::drop_client` dropped the encoder together with the loopback client,
so the seek's relay close made the next frame spawn a fresh ffmpeg and then wait
for the keyframe cadence.

- *Engine.* `Sink` gains a default no-op `discontinuity`; `StreamSink`
implements it as "keep the client and the bound listener, drop only the
encoder". Bytes queued from the old timeline are discarded, and the next `write`
spawns a fresh ffmpeg whose `ftyp`+`moov` starts a new media timeline at PTS 0
on the same loopback connection. The worker calls it when its `seek_request`
applies. A shape change, a slow client and an encoder fault still take
`drop_client` (client and encoder together); the MJPEG broadcast and a recording
keep the default no-op, because their frames do not share a container timeline.
- *Route.* An in-place seek keeps this route's relay: it sends the new
`stream`/`start` text frame first, then calls `video_engine_seek`, so the
browser has already reset its MSE when the new init segment arrives. An absent
relay still re-dials the remembered port, and a run this route did not start
still takes the full stop/plan/seek/start rebuild.
- *Browser.* Unchanged from v0.1.4157: the seek resets the source buffer, drops
bytes while `awaiting`, and the reply parks the pair on `buffered.start(0)`
before re-anchoring.
- *First fragment.* `frag_keyframe` alone waits for the next keyframe, a whole
250 ms GOP. `-frag_duration` bounds a fragment without weakening the keyframe
cadence; the bound was lowered from 150 ms to 50 ms on 2026-12-02. The original
standalone run measured 275 ms (GOP alone), 209 ms (200 ms bound) and 177 ms
(150 ms bound). A later encoder bench with the muxed audio measured ~155 ms to
the first `moof` at 50 ms against ~284 ms at 150 ms, and the capped bitrate
stayed under 6 Mbit/s.
- *Tests.* The Rust sink tests are a state table (`a_discontinuity_keeps_…`,
`a_shape_change_…`, `a_slow_stream_client_…`, `an_encoder_fault_…`,
`a_discontinuity_leaves_an_mjpeg_broadcast_untouched`); t/535 keeps the same
socket and re-anchors on the buffered start at each seek target; t/537 pins the
route's announce-before-seek and the absent-relay fallback. The live result is
in the 2026-12-02 gate below; on the engine alone the decoder seek was 319 ms
and the fMP4 stream reached `ftyp`/`moof` in ~344/439 ms at the old 150 ms
bound.

### Phase 2 — smoothness, seek and hardware (2026-12-01)

Three fixes to the live Music picture, all gated by tests.

- **A live effect change does not gap the picture.** The old client stopped and
  restarted the engine to carry a new rack. `video replan` (engine), the
  `replan` control on `/manager/music/video/mse`, and `musicVideoEngineReplan`
  now update the filter chain on the same decoder, encoder and SourceBuffer. The
  route answers `{"type":"replanned"}` and the browser leaves its media alone; a
  same-size geometry change applies too, and a resizing one falls back to the
  full `plan`/`seek`/`start` (whose fresh `stream` resets MSE). The client always
  names both stages, so turning every pedal off sends `inserts: []` and clears
  the old chain instead of leaving it on the picture. The worker also rebuilds
  its timeline stage on a pipeline change, not only on a sink or program change.
- **Seek names the intended second.** A live MSE overlay clamps an unbuffered
  `currentTime` to the nearest buffered position, so reading it back after a seek
  named the old spot and the dedup dropped the seek. `musicVideoMseSeek(target)`
  now takes the intended second from the seek bar, the progress bar, the wheel
  scrub, the transport (voice, Guide and a peer controller) and the picture
  gestures; the element write only feeds the immediate UI, and a single engine
  `seek` is sent. The gesture path also stopped driving the parked `#video` and
  now resolves `musicVideoClockEl()`. Those paths, and the player cache and
  controller state, take the length from `musicVideoDuration()`: the live MSE
  element's own duration is `Infinity`, and a raw read of it made every
  engine-primary film look unseekable (`t/1213`).
- **The bar maps the press from the pointer.** A range input the engine leaves at its old value, or fires no input/change for, made a click a no-op. The press now maps the pointer's own x (`SeekFraction`) and writes the value, captures the pointer through a drag past the bar, and holds the tick while the engine re-anchors (`t/1214`).
- **A wheel over a Music panel scrolls the panel.** `vidGestureAllowed` excludes
  `#music_audio_panel`, `#music_remote_panel` and every `.music_cfg_drawer`, and,
  more generally, any ancestor (below the gesture root) whose computed
  `overflow-y` is `auto`/`scroll` and which can actually scroll. A wheel or finger
  there belongs to the scroller, never to the volume or the scrub.

The CPU side is §3.2: hardware decode/encode behind a probe, and no redundant
upscale. The QWebEngineView question is answered in
`docs/video-engine-embed.md`: a second view changes neither codec nor GPU process,
so the shell now only exposes a capability hook and the embed stays off.

### Phase 2 — performance (2026-12-02)

A measured pass on the two things the laptop showed: high engine CPU and a
periodic pause with Cartoonify.

- **`cartoon` was the pause.** It cloned the whole frame and recomputed Rec.709
  luma up to eight times per pixel in the Sobel window, then took an `f64`
  `sqrt` per pixel. Measured with the effect alone (release): 1080p mean
  85.6 ms/frame (p95 118 ms) and 720p mean 38.1 ms, against a 33.3 ms budget at
  30 fps. It now builds one luma plane, uses an integer squared-gradient edge
  test and a posterize LUT, and writes in place: ~8 ms at 1080p and ~4 ms at
  720p, pinned by a reference test that reproduces the old float result exactly.
  `Blur` lost a redundant full-frame clone on the same pass; `Sharpen` still
  copies (it needs the untouched neighbourhood) and is the next candidate.
- **The work now runs at the stream size.** Music sends `max_height` from its
  quality setting (720p, 1080p, 4K or 8K) on a geometry-free plan, so ffmpeg
  decodes at that height (aspect preserved, even dims, never upscaled) and the
  effects and the RGBA pipe run at the output size. The stream sink's own
  `scale` is then skipped. A geometry plan keeps the source shape; Studio is
  unchanged.
- **The encoder level follows the output height.** The live MSE stream no
  longer forces level 3.1 and a 5 Mbit/s cap on a 1080p picture. The software
  H.264 encoder keeps baseline level 3.1 at `-maxrate 5M -bufsize 10M` up to
  720p, level 4.0 with an 8 Mbit/s cap up to 1080p, level 5.0 with 20 Mbit/s at
  1440p, level 5.1 with 30 Mbit/s at 2160p30 and level 6.0 with 80 Mbit/s at
  4320p30. `veryfast`/`zerolatency`, the GOP and the pixel format are unchanged,
  and hardware encoders still choose their own level. Above 1080p the engine
  requires a hardware H.264 encoder and otherwise falls back with a reported
  reason; the compatible MJPEG pump stays at 1080. The route announces the
  matching `avc1.42C03C` (6.0), `avc1.42C033` (5.1), `avc1.42C032` (5.0),
  `avc1.42C028` (4.0) or `avc1.42C01F` (3.1) codec string in the `stream`
  reply, following the source/quality ceiling rather than a size a geometry
  plan may still change.
- **The stream sink's default outer ceiling is now 1080, not 720.** The plan's own
  `max_height` already shapes the frame, so the sink no longer scales a 1080p
  plan back to 720; an uncapped 4K source still comes down to 1080, a plan that
  asks for 2160/4320 rises above it only on hardware, and an odd or small
  frame keeps its own height instead of being forced to the ceiling.
- **The frame rate is capped at the source and the person's choice.** Music
  also sends `max_fps` from its frame-rate setting (15/24/30). The engine caps
  it at the source's own `r_frame_rate` and drops frames at decode with ffmpeg's
  `fps` filter, so a 60 fps file played at 24 runs the scale/RGBA/encode path at
  24. Measured on a 10 s 1080p60 fixture: decode+RGBA+x264 fell from 17.8 s to
  11.1 s of user CPU (−38%%); x264 alone fell 12.8 s to 8.15 s (−36%%). H.264
  decode itself does not drop, so the win is the post-decode path. The cap yields
  to geometry, a timeline or a speed/retime stage.
- **Hardware is visible.** `status.hwaccel` and the one-time
  `jawn-video: hwaccel=…` log line let a person confirm whether VA-API/QSV/NVENC
  engaged on a given machine (a box with no `/dev/dri` reports `software`). The
  probe now runs the live option list, and a runtime failure latches software
  for the rest of the process.

The remaining CPU levers are hardware decode (per-machine) and a lighter
`sharpen`; the cap and the effect fix are the ones measured here.

### Phase 2 — pause, source-rate cap and Music start (2026-12-02)

- **A pause idles the engine.** `video pause` stops `next_frame` and every sink
  write while keeping the run, the relay and the browser's MSE buffer, so the
  paused frame stays on screen and CPU falls to the 25 ms idle poll. `video
  resume` continues at the same frame and restarts pacing. A seek while paused
  presents one frame. Music sends both from the overlay's own play/pause.
- **Music starts engine-only files in Compatibility.** The probe now treats the
  blank parked `#video` of an AVI/MPG as ready and always takes the deferred
  start path; a pedal no longer demotes an engine-only row to a muted overlay
  over an element that has no source. A route token makes a stale socket's
  finish unable to stop a newer Music run.
- **A live replan re-syncs the picture.** The `replanned` reply plus the first
  rebuilt fragment rebase the muted overlay onto the browser's sound clock, and
  the replan carries the live playhead so a size-changing rebind resumes there
  instead of at the run's start.
- **Music's quality and frame rate reach the plan.** The hello's `quality` and
  `fps` set `max_height` and `max_fps`; both only lower the source.

### Phase 2 — gate re-measured (2026-12-02, live)

The live Music MSE path on this tree, through Qt WebEngine under Xvfb on the
house box: a 1280×720 H.264/AAC 6-minute fixture, the engine on the wall clock,
and the same controlled page as the earlier gate runs (its client logic is
v0.1.4162's, with the current probe/start handshake and muxed MIME brought
forward). It sampled A/V drift for 300 s and then sought to 30, 45 and 60 s.

- **Bitrate met.** 5.15 Mbit/s over the 60 s window (gate: under 6).
- **Drift nearly met.** 1,192 samples over 299.4 s: p50 -30.0 ms, p95 |drift|
  38.0 ms, max 65.0 ms, mean |drift| 24.6 ms, 99.4% within ±40 ms. The p95
  passes the 40 ms gate; the max and the 0.6% outside it do not, and the signed
  median is a steady 30 ms lag rather than two-element jitter alone.
- **Seek still misses.** From the control send to the first new fragment:
  1,345 ms at 30 s, 2,272 ms at 45 s and 1,354 ms at 60 s; click-to-playable was
  1,469 / 2,550 / 1,446 ms (gate: under 500). The route's `stream` reply arrived
  in 39-60 ms, so the time is in the engine seek, the encoder respawn and the
  first fragment, not in the route. Every seek landed on its target, advanced,
  and had no stale chunks, media errors or append errors.
- **The engine alone is much closer.** A separate engine-only run on the same
  fixture measured the decoder seek at 319 ms to the first new frame, and the
  fMP4 stream reached `ftyp`/`moof` in ~344/439 ms at the old 150 ms bound. The
  live path's extra 1-2 s is browser and manager load; the harness also plays
  the original `<video>`, so the box decodes the picture twice.
- **The encoder's first fragment is shorter now.** The sink's fragment bound is
  50 ms instead of 150 ms. A controlled encoder bench (one raw frame, the same
  muxed audio input, 720p30) measured the first `moof` at ~155 ms against ~284 ms
  at 150 ms, and a 20 s engine-only read held 5.34 Mbit/s (gate: under 6). The
  live A/B on this loaded box was inconclusive — three alternating
  runs gave a 150 ms median of 538 ms and a 50 ms median of 651 ms — so this is
  an engine-level improvement, not a live-gate claim.
- **Start misses too.** A separate clean 8 s start on the same fixture put the
  start control at 297 ms to the route's `stream` and 2,344 ms to the first
  anchored picture, so the 500 ms first-frame target is also not met on this
  harness. The initial fragment's own timestamp was not recorded separately.
- **The run was clean otherwise.** One engine port, one daemon pid, 9,365
  engine frames with no regressions, and no restart across the run.
- **The 30-minute gate is still open.** Two attempts with the 31-minute fixture
  were aborted by a manager restart from the git watcher (one at startup, one
  at ~3 minutes), so there is no 30-minute drift number. Phase 3's four-peer
  gate also remains unmeasured; it needs other machines.

The raw run is `.shots/phase3-raw/phase2-2026-12-02.json` (gitignored). The
controlled page is a harness, not the live `musicVideoMseStart` path; a run
through the current client is the stronger check before calling the 40 ms gate
closed.

### Phase 2 — long-watch buffer bound (2026-12-07)

A long watch could still take the Qt WebEngine renderer down with an `int3`
(SIGTRAP) after 20-30 minutes of engine-primary AVI/MSE playback. The prune was
present, but `musicVideoMseResetSource` (a seek, a relay error, or a manager
restart) replaced the SourceBuffer while a prune's `remove()` was in flight; the
old buffer's `updateend` never ran, so the in-flight flag stayed set and pruning
was disabled for the rest of the session. The buffer then grew to the browser's
media quota and the renderer trapped (a black window that only an app restart
cleared). The reset now clears the flag, the idle edge of `musicVideoMseFlush`
prunes even when the append queue never empties, `MUSIC_MSE_BUFFER_MAX`
reconnects at the picture's second if the buffered span still passes 180 s, and
a refused append reconnects instead of tearing the overlay down. The
engine-primary (AVI/MPG) path also gets a wall-clock stall poll: the overlay is
its only clock, so a frozen element fires no `timeupdate`; after
`MUSIC_MSE_STALL_MS` without movement the run reconnects at the presented
second, and the reconnect captures that second before `ResetSource` clears it.

**The black flash is the reset, not the buffer (2026-12-07).** The engine paces
every frame to the wall clock (`sleep_until` in the serve loop), so the browser's MSE holds only the
small encoder/fragment lead, not a buffer it could grow. A larger `MUSIC_MSE_KEEP` or
`MUSIC_MSE_BUFFER_MAX` retains more *played* picture (memory) and adds no future headroom, so it
cannot absorb an upstream stall. The two black flashes of a 40-minute watch were the stall watchdog's
reconnect: it replaced the SourceBuffer and revealed the parked blank `#video` until the fresh stream
decoded. `musicVideoMseResetSource` now captures the presented frame to the overlay's `poster` and
keeps the overlay visible across a reconnect, a seek or an in-place rebind, so the gap holds the last
frame instead of black; the first revealed frame clears the poster. Real read-ahead remains an engine
change: it would delay a live effect change by the depth of the buffer, which is why the client bound
was not enlarged.

### Phase 2 — wall-clock read-ahead (2026-12-07)

A browser-audio Music plan now carries `readahead_ms` (5000), and the worker starts its wall-clock
deadline that far in the past: it bursts until the viewer holds the lead and then paces normally. The
deadline is re-offset when a master-clock run returns to the wall clock, which is exactly after a
seek, so the fresh source refills the lead. A stall upstream then drains the browser's buffer instead
of its picture, which is what the 40-minute watch needed.

A live effect change cannot leave the old effect playing out that lead, so the route applies the new
chain in place and then seeks in place at the live second (`$seek_in_place` with `flush`): the sink
drops its encoder and re-encodes from there. The announced `stream` carries `flush`, the browser
treats it as a seek (no sound hold) and resets its MSE, and the held-frame poster keeps the picture
across the reset. An audio-engine run keeps `readahead_ms` at zero because its picture follows the
sound; an engine-audio plan cannot run ahead of its master.

Bounds: `MAX_READAHEAD_MS` (12 s) caps the plan, the sink's pending buffer and the route's socket
backlog bound the burst, and pause/resume does not re-offset the deadline — a paused viewer keeps the
buffer it already had, so a burst on every resume would grow it without bound.

The worker therefore reaches the end of the file a few seconds before the browser's buffered tail
does. A finished run's loopback close is an `end`, not a lost relay: the engine publishes
`end_reason: "eof"` for a natural source end (and `"error"` for a fault), cleared by a new plan or
start, and a clean finish also clears a stale `last_error` left by a recovered decoder restart. The
route polls status over a short grace (10 ticks of 50 ms) for `eof`, or for a stopped run with no
error as the fallback an older engine without the field still needs, then tells the browser, which
calls `endOfStream` and plays the tail out, so an episode advances from its real end instead of
reconnecting there. The relay must also have carried at least one fragment: a started run whose sink
closes without a byte is a failed start, not the end of the film (a wedged engine on the laptop,
2026-12-13, answered status and start but closed its sink at once, and the `end` made the player skip
to the next episode). A relay that closes while the run still lives, or before it carried a fragment,
keeps the error-and-reconnect path.

**A reconnect never carries the old episode's clock (2026-12-18).** A queue advance can skip its
own MSE Stop/Start when the Music window is not the front window, leaving the old episode's overlay
(and its last second) up while `tree.songs[0]` already names the next episode. A socket close or
stall then reconnected with the new file but the old clock: the hello started episode B at episode
A's end, B produced one 0.1 s fragment and a clean `eof`, and the player advanced again, skipping B.
A reconnect that finds a different file at the head now tears the old run down and starts the new
row the ordinary way, at its own requested second. Start also reads a live clock only when it
belongs to the same file, a stalled tail does not race the armed end fallback, and a run that starts
at the head and never presents a frame is rebuilt instead of advancing the queue.

### Phase 2 — a queued next program (2026-12-07)

`{"cmd":"video","action":"switch","when":"end","source":{...}}` builds the next source and holds it on
the mixer. When the current program's own `next_frame` returns `None`, the queued program becomes the
program and continues the output timeline one frame after the last presented frame; a manual cut, a
fade or wipe, or a seek supersedes it. The output stream never restarts, so a viewer's MSE keeps its
buffer. This is the episode-handoff primitive.

The muxed stream's audio is bound to the source file when the encoder spawns, so this primitive is
silent-seamless only on the video-only (audio-engine) path. The Music orchestration that pairs it with
the audio engine's placed-clip timeline — B's clips placed at A's duration on the same transport, so
the Studio mixer plays the pair gaplessly — is wired behind the opt-in **Gapless episodes** control in the
Music Audio drawer. When it is on and the audio engine is the master, the route places A's extracted clips
at 0 and B's at A's duration on one transport, sends the queued `switch when:"end"`, and watches
`status.program_generation`: when the cut lands it tells the browser, which advances its queue and reads
file time as the stream clock minus the episode's start. The browser's MSE is never reset. A pair that is
not both extracted yet keeps the ordinary change (and warms B's extraction for next time).

### Phase 3 — remote broadcast to `remote_machines`

**Implemented in the tree (v1); the four-peer gate below is not measured.**

- One encode, many signed sinks. The engine reuses `remote_machines`,
  `peer_verify`, `peer_secure_url`, `ws_port`, and the existing per-peer delay
  map.
- The peer receiver is the existing canvas/MSE overlay; it does not need the
  Music window.
- Keep the current MJPEG pump as the no-engine fallback and as a debugging
  path.
- Consider WebRTC only if Phase 2/3 measurements miss the latency target; if
  added, it is a third sink, not a replacement for the signed rail.
- Gate: four peers at 720p30 on the LAN/tailnet, CPU headroom on the sender,
  no per-peer ffmpeg, and a clean reconnect after a peer reboot.

#### Phase 3 quality ladder and per-peer cap (v1)

One shared MJPEG encoder serves every peer, so quality is a shared ladder, not
a per-peer stream. The broadcast sink carries a profile: ffmpeg's `-q:v` and an
output-height cap (`scale=-2:H`, even width, never upscaling). Today's
behaviour is `q 5`, height 720, and a plan without a profile keeps it.

| Tier | `-q:v` | Height cap | Measured on `.shots/source720.mp4` (8 s, 25 fps, `-threads 4`) |
| --- | --- | --- | --- |
| `high` | 5 | 720 | 1.22 MB/s, 9.7 Mbit/s |
| `medium` | 10 | 720 | 0.83 MB/s, 6.6 Mbit/s |
| `low` | 12 | 480 | 0.41 MB/s, 3.3 Mbit/s |
| `lowest` | 15 | 360 | 0.22 MB/s, 1.8 Mbit/s |

The field run that motivated this ladder measured one `high` stream on the live
program at 2.27–2.31 MB/s (18.2–18.5 Mbit/s), so this clip understates motion;
the ratios between tiers, not the absolute numbers, are what the ladder uses.

The plan's `broadcast` sink accepts `quality` and `height`, or one `profile`
tier name, defaulting to today's values. A running engine takes

    {"cmd":"video","action":"broadcast_quality","q":12,"height":480}

or `"profile":"low"`. The command drops and respawns only the MJPEG encoder:
the listener, the bound port and the attached peers stay, and neither the
decoder nor the program is replanned. `status` reports the live profile on the
broadcast sink as `{ "q": 12, "height": 480, "name": "low" }`.

The manager measures each peer every 2 s: frames produced, frames handed to it,
frames replaced in its one-slot queue, and its current `{write}` depth. A peer
is behind when it replaced frames or held a non-empty queue in 2 of the last 3
windows. Any behind peer steps the shared tier down one, at most once per
10 s; only after every enabled peer has been clean for 30 s does it step one
back up, and never above the worst manual cap among the enabled peers. The
tier is sent only when it changes and is remembered, so a seek or a re-plan
starts at the current tier. Each enabled machine stores a cap in
`music_video.mvo`: the legacy `'on'`/`'off'` strings still mean Auto, and a cap
is the object `{ "on": 1, "cap": "low" }`.

Honest limits: this trades picture quality — and at `low` and `lowest`,
resolution — for a usable peer count. It cannot carry a link slower than the
lowest tier (still ~1.8 Mbit/s on this clip): such a peer keeps falling behind.
And because there is one encoder, a single constrained peer lowers the picture
for every peer on that sender; the cap only forbids going below what each
machine offered to accept.

---

## 9. Open questions and what to measure

### Questions for the main thread

1. **Which decode backend is acceptable?** A system decoder (VA-API,
   VideoToolbox, MediaCodec), an ffmpeg subprocess built without GPL, or
   GStreamer. The answer decides packaging, licenses and crash isolation.
2. **Who owns the clock when Music plays through the engine?** The audio
   engine's `master_sample` is the intended answer, but the Music window still
   has an element clock and a hidden lead element. Need a clock API and a
   migration rule.
3. **Does the engine take the camera, or keep `getUserMedia`?** A native V4L2
   path needs the device away from the browser, and the audio host already
   takes the sound card via WirePlumber. Video devices have no equivalent rule
   yet.
4. **Which codecs must ship in the default build?** H.264/HEVC decode is the
   library reality; AV1/VP9 encode is the permissive path. State the minimum.
5. **What is the target latency and peer count?** 720p30 to one screen on the
   LAN is a different design from 1080p to four remote machines.
6. **Is a separate process mandatory for every codec?** The ASR precedent says
   yes for a C library; a pure-Rust frame core could stay in-process if the
   decoder is the only risky part.

### What to measure

| Measurement | Method | Target (first guess) |
| --- | --- | --- |
| Glass-to-glass latency | camera/screen timestamp into frame, receiver draw timestamp out | < 150 ms LAN, < 400 ms tailnet |
| Frame interval p50/p95, drops | sender and receiver counters over 5–30 minutes | p95 < 1.5× frame time; drops < 0.5% |
| CPU per effect | 720p and 1080p, one effect at a time, wall clock | 3 effects < 8 ms/frame at 720p |
| CPU decode/encode | same clips, system decoder vs ffmpeg vs GStreamer | leaves headroom on 4 cores |
| GPU use and copies | VA-API/VideoToolbox counters, DMABUF path | no full-frame CPU copy on the hot path |
| Wire bytes | MJPEG vs fMP4 VP9/H.264/AV1, 720p/1080p, static and motion | < 6 Mbit/s at 720p30 |
| A/V sync | audio receiver's measured delay vs frame presentation | absolute offset < 40 ms |
| Multi-peer | 1/2/4 receivers, one sender | linear network, sub-linear CPU |
| Recovery | kill decoder, kill engine, unplug network, reboot peer | reconnect < 3 s; last frame held |
| Browser support | Qt WebEngine: MSE, WebCodecs, `requestVideoFrameCallback`, canvas readback | documented per machine |

---

## 10. Files in this change

- `docs/video-engine.md` — this design.
- `engine/crates/jawn-video/Cargo.toml` — the optional crate, no dependencies.
- `engine/crates/jawn-video/src/lib.rs` — `Frame`, `PixelFormat`, `Effect`,
  `Pipeline`, `Grayscale`, `Mirror`, `Brightness`, and the unit tests.
- `engine/Cargo.toml` — the crate is a workspace member only; `jawn-audio`
  does not depend on it.
- `engine/Cargo.lock` — the generated workspace entry.

Proof:

```sh
cd engine
cargo test -p jawn-video
```

The default `jawn-audio` build is unchanged. Phase 0's measurement is complete
(`docs/video-engine-phase0.md`); the live gate and the remaining work are in §8
and §9.

**jawn-web + jawnos-compositor native picture (2026-12-27, job 00000513):** the Qt shell's
`video_native` host was unavailable on Wayland (xvimagesink is X11). The jawn-web desktop
shell now advertises `JawnDesktop.videoHost.native` when GStreamer's `waylandsink` pipeline is
available and answers Music's `video_native` contract with `desktop/jawnos_desktop/video_wayland.py`:
a `jawnos-video-picture` helper decodes the engine's loopback stream onto waylandsink and the
shell places that toplevel at the page's picture rect with the jawnos-compositor `move` IPC.
Windowed and theatre modes play; fullscreen "behind" and captions are refused with named
reasons (the jawn-web surface is opaque, the compositor has no lower-than-page video row, and
the waylandsink shell draws no caption overlay), so those runs keep the page fallback.

**Media service pipeline descriptor (j-kernel slice 6 engine port, job 00001369):** `engine/crates/jawn-video/src/media_service.rs` (exported from `engine/crates/jawn-video/src/lib.rs` as `pub mod media_service`) describes the video service's pipeline as bounded data: `decode -> scale -> render` stages over the RGBA8 format tag (`FORMAT_VIDEO_RGBA8` 0x0201, frame bound 32768 bytes), the `camera` capture device and `capture_required` (false for a plain render pipeline), with a host test pinning the stage chain, formats and bounds. The kernel's privileged video service mirrors this descriptor when it registers its pipeline on the media router (`kernel/crates/j-media-router` `register_pipeline`, gated by `PermissionGate`, `CaptureDenied` for an ungranted camera), pinned by `t/2381-j-media-services.t`.
