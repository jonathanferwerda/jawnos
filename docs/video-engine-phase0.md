# Video engine — Phase 0 measurements

> **Status:** measured 2026-11-29 on the house box. This is the evidence behind
> the backend choice in `docs/video-engine.md`; it does not add a decoder to
> the tree. The frame/effect core under `engine/crates/jawn-video` is unchanged
> except for the `effect_bench` example used here.
>
> **Bottom line:** the pure-Rust effect gate passes (three effects at 720p in
> **4.09 ms/frame**, p95 4.41 ms; 30-minute RSS flat at **13.3 MB**). GStreamer's
> LGPL libav/vpx path is the better first decode/encode seam on this box: lower
> RSS and lower first-frame latency than an ffmpeg subprocess. VP9 cannot encode
> 720p30/1080p30 in real time here; H.264 (x264 veryfast) can at 1080p30, so
> live broadcast starts on H.264, not VP9. Hardware decode/encode is absent on
> this machine and must stay a seam, not a gate.

---

## 1. Environment

| Item | Value |
| --- | --- |
| CPU | Intel Xeon E3-1270 v6 @ 3.80 GHz, 4 cores / 8 threads |
| RAM | 40 GiB |
| OS | Debian 13 (trixie), kernel-provided ffmpeg 7.1.5 |
| ffmpeg | 7.1.5, `--enable-gpl --enable-libx264 --enable-libvpx --enable-libdav1d --enable-libopus --enable-shared` |
| GStreamer | 1.26.2; `libav` (LGPL), `vpx` (LGPL), `openh264` (BSD), `videoconvert` (LGPL); `x264enc` absent |
| Browser engine | PySide6 Qt WebEngine (the desktop app's engine), offscreen and under Xvfb |
| Hardware video | **unavailable**: no `/dev/dri`; the GStreamer `va` plugin exposes 0 features; ffmpeg `-hwaccel vaapi` and `-hwaccel qsv` both fail to create a device |

Two small packages were installed to measure the candidates: `gstreamer1.0-tools`
(the runtime and plugins were already present) and `time` (for `/usr/bin/time -v`).

### Test clips

Generated with `ffmpeg` from `testsrc2` (moving pattern) plus a 440 Hz sine,
10 seconds at 30 fps. These are deliberately noisy; the library's real films will
compress better, so the bitrates below are an upper bound.

| Clip | Codec | Size | Bitrate |
| --- | --- | ---: | ---: |
| 720p H.264/AAC | libx264 veryfast, CRF 23 | 3.4 MB | 2.72 Mbit/s |
| 1080p H.264/AAC | libx264 veryfast, CRF 23 | 6.6 MB | 5.28 Mbit/s |
| 720p VP9/Opus | libvpx-vp9 good, cpu-used 2, CRF 32 | 4.2 MB | 3.36 Mbit/s |
| 1080p VP9/Opus | libvpx-vp9 good, cpu-used 2, CRF 32 | 8.6 MB | 6.88 Mbit/s |

Commands:

```text
ffmpeg -f lavfi -i testsrc2=size=1280x720:rate=30:duration=10 \
       -f lavfi -i sine=frequency=440:sample_rate=48000:duration=10 \
       -c:v libx264 -preset veryfast -crf 23 -pix_fmt yuv420p -threads 4 \
       -c:a aac -b:a 128k -shortest 720p-h264.mp4
ffmpeg -f lavfi -i testsrc2=size=1920x1080:rate=30:duration=10 \
       -f lavfi -i sine=frequency=440:sample_rate=48000:duration=10 \
       -c:v libx264 -preset veryfast -crf 23 -pix_fmt yuv420p -threads 4 \
       -c:a aac -b:a 128k -shortest 1080p-h264.mp4
ffmpeg -f lavfi -i testsrc2=size=1280x720:rate=30:duration=10 \
       -f lavfi -i sine=frequency=440:sample_rate=48000:duration=10 \
       -c:v libvpx-vp9 -deadline good -cpu-used 2 -row-mt 1 -threads 4 \
       -crf 32 -b:v 0 -c:a libopus -b:a 96k -shortest 720p-vp9.webm
# 1080p VP9 is the same command with size=1920x1080.
```

---

## 2. Decode

Each clip is 300 frames. `wall/frame` is elapsed time divided by 300; `CPU/frame`
is user + system time divided by 300. The RGBA rows include YUV→RGBA conversion,
which is the shape the frame graph needs. Three runs each; the table shows the
median.

### 2.1 ffmpeg subprocess

| Clip | Decode-only wall/frame | Decode-only CPU/frame | Decode-only peak RSS | Decode+RGBA wall/frame | Decode+RGBA CPU/frame | Decode+RGBA peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 720p H.264 | 0.9 ms | 3.3 ms | 88 MB | 1.83 ms | 6.6 ms | 200 MB |
| 1080p H.264 | 1.9 ms | 7.0 ms | 132 MB | 3.4 ms | 14.9 ms | 400 MB |
| 720p VP9 | 2.4 ms | 3.7 ms | 61 MB | 2.2 ms | 6.5 ms | 130 MB |
| 1080p VP9 | 3.1 ms | 6.9 ms | 84 MB | 3.8 ms | 14.8 ms | 250 MB |

### 2.2 GStreamer (`gst-launch-1.0`, LGPL libav/vpx)

| Clip | Decode+RGBA wall/frame | Decode+RGBA CPU/frame | Peak RSS |
| --- | ---: | ---: | ---: |
| 720p H.264 | 1.6 ms | 4.5 ms | 101 MB |
| 1080p H.264 | 3.0 ms | 8.5 ms | 164 MB |
| 720p VP9 | 2.3 ms | 4.3 ms | 27 MB |
| 1080p VP9 | 5.0 ms | 9.5 ms | 46 MB |

GStreamer uses less CPU and far less memory than ffmpeg's RGBA path, especially
for VP9 (46 MB vs 250 MB at 1080p). Its 1080p VP9 wall time is a little higher
because ffmpeg spends more CPU to decode in parallel; the CPU and RSS margin is
the better trade for a long-lived engine.

### 2.3 First frame and process startup

| Path | 720p H.264 | 1080p H.264 | 720p VP9 | 1080p VP9 |
| --- | ---: | ---: | ---: | ---: |
| ffmpeg, first frame | 100–140 ms | 330–360 ms | 160–200 ms | 250–350 ms |
| GStreamer, first frame | 110–140 ms | 210–280 ms | 50–70 ms | 60–80 ms |

Process startup alone: ffmpeg **60 ms** and 36 MB; `gst-launch-1.0` **10 ms** and
7.7 MB. An in-process `gstreamer-rs` engine pays the 10 ms once, not per file.

---

## 3. Encode

### 3.1 Current Music remote pump (MJPEG)

The command is the one in `perl/Music/03_remote_video.pl:232-248`: 30 fps,
`scale=-2:<height>`, `-q:v 6` at 720p and `-q:v 5` at 1080p.

| Output | Frames | Bytes | Bytes/frame | Wire rate | Encode wall/frame | Encode CPU/frame | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 720p MJPEG q6 | 300 | 12,325,547 | 41,085 | **9.86 Mbit/s** | 6.3–6.9 ms | 9.5 ms | 139 MB |
| 1080p MJPEG q5 | 300 | 22,108,137 | 73,694 | **17.69 Mbit/s** | 10.5–12.7 ms | 19.3 ms | 242 MB |

Time to the first JPEG with `-re` (the pump's live setting): **103 ms** at 720p,
**133–147 ms** at 1080p. That is before any network hop.

MJPEG is 3.6× the 720p file bitrate and 2.6× the 1080p bitrate, because it has no
inter-frame compression. It is simple and robust, but it is the wrong wire for a
multi-peer engine.

### 3.2 Inter-frame codecs (one pass, includes decode)

| Encoder | Wall/frame | CPU/frame | Peak RSS | Real-time at 30 fps? |
| --- | ---: | ---: | ---: | --- |
| x264 veryfast CRF 23, 720p | 5.6–5.9 ms | 16 ms | 216 MB | yes (5.7 ms) |
| x264 veryfast CRF 23, 1080p | 11.7–11.9 ms | 32.6 ms | 416 MB | yes, but only ~2.8× headroom |
| libvpx-vp9 good cpu-used 2, 720p | 34.5–37.8 ms | 98–108 ms | 246 MB | **no** (34.5 ms > 33.3 ms) |
| libvpx-vp9 good cpu-used 2, 1080p | 66–70 ms | 197–205 ms | 430 MB | **no** (2× the frame time) |

VP9 is an offline/file codec on this CPU. A live broadcast needs H.264 (or
hardware encode); openh264 (BSD) is the license-safe encoder to measure next.
x264 makes the *system* ffmpeg GPL; a vendored ffmpeg must be built without
`--enable-gpl`, which also removes libx264.

---

## 4. Browser (Qt WebEngine, the desktop engine)

The harness loads each clip, seeks to twelve points, paints it to a canvas,
reads an 8×8 corner back, and measures. Values are milliseconds.

| Clip | Seek p50 | Seek p95 | `drawImage` p50 | `drawImage` p95 | `getImageData` p50 | Non-blank |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 720p H.264 | 203 | 380 | 9.0 | 44.8 | 0.1 | 12/12 |
| 1080p H.264 | 290 | 546 | 12.1 | 26.8 | 0.1 | 12/12 |
| 720p VP9 | 113 | 173 | 8.8 | 30.6 | 0.0–0.1 | 12/12 |
| 1080p VP9 | 216 | 385 | 11.5 | 40.7 | 0.1 | 12/12 |

The API surface is present: `MediaSource`, `VideoDecoder` (WebCodecs),
`requestVideoFrameCallback` and `OffscreenCanvas` all report true. Canvas readback
is not blank under Qt WebEngine, unlike the WebKitGTK note in the Music pump
comment (`perl/Music/03_remote_video.pl:185-197`).

**Not measured here:** playback cadence. `requestVideoFrameCallback` fired zero
times in offscreen and Xvfb Qt WebEngine, so the page's own playback loop cannot
be timed headless. This is the one browser number that must come from the real
desktop view (`docs/AGENTS-web.md`), not a virtual display.

Seek cost dominates paint cost because each sample is a scrub (seek + decode);
normal playback reuses decoded frames and is much cheaper. These numbers bound
the scrub/preview path, not steady-state playback.

---

## 5. Pure-Rust effects

The example `engine/crates/jawn-video/examples/effect_bench.rs` runs one effect
and the three-effect chain (`grayscale → mirror → brightness`) on 720p and 1080p
frames. Release build, one core.

| Run | ms/frame | p50 | p95 | FPS |
| --- | ---: | ---: | ---: | ---: |
| 720p grayscale | 1.06 | 1.04 | 1.20 | 940 |
| 720p mirror | 1.64 | 1.61 | 1.81 | 608 |
| 720p brightness | 1.46 | 1.45 | 1.62 | 683 |
| **720p three-effect chain** | **4.09** | **4.06** | **4.41** | **244** |
| 1080p grayscale | 2.40 | 2.37 | 2.57 | 417 |
| 1080p mirror | 3.83 | 3.79 | 4.22 | 261 |
| 1080p brightness | 3.38 | 3.34 | 3.65 | 296 |
| **1080p three-effect chain** | **10.34** | **9.74** | **16.28** | **97** |

**Gate:** three effects at 720p under 8 ms — **pass** (4.09 ms, p95 4.41 ms).
At 1080p the same chain uses 10.34 ms, about 31% of a 30 fps frame budget.

### 30-minute memory run

54,000 frames at 720p30 through the three-effect chain:

| Measure | Value |
| --- | ---: |
| Wall time | 234 s |
| ms/frame | 4.33 |
| p95 | 5.47 ms |
| RSS before long run | 13,352 KB |
| RSS after long run | 13,352 KB |
| Peak RSS of the benchmark process | 13.3 MB |

The pipeline allocates nothing per frame; RSS is flat to the kilobyte. (The
`/usr/bin/time` peak of 105 MB belongs to the `cargo run` wrapper, not the
benchmark binary.)

Decoder memory over a 30-minute loop (`-stream_loop 179`):

| Path | 1 pass peak RSS | 30-minute loop peak RSS |
| --- | ---: | ---: |
| ffmpeg H.264 720p | 88–91 MB | 100 MB |
| ffmpeg VP9 720p | 59–62 MB | 65 MB |
| GStreamer H.264 720p | 101 MB | 101 MB |
| GStreamer VP9 720p | 27–28 MB | 27 MB |

The ffmpeg path is bounded, not a leak: the small rise is thread cache and
steady state. GStreamer is flat to the megabyte over the same 30 minutes, and
its VP9 path is the smallest resident set of all.

---

## 6. Decision

1. **Keep the pure-Rust frame graph.** It passes both Phase 0 gates: 4.09 ms for
   three 720p effects and flat 13.3 MB over 30 minutes. Effects do not need a
   decoder to be useful; they can be tested and shipped behind a seam.
2. **Use GStreamer as the first codec seam, not the system ffmpeg.** On this box
   its LGPL `libav`/`vpx` path uses less CPU and much less RSS, and its VP9
   first frame is 2–4× faster (50–80 ms vs 160–350 ms). The runtime and plugins
   are already installed; `gstreamer-rs` removes the 10 ms `gst-launch` startup.
   It also held 27 MB (VP9) and 101 MB (H.264) flat over a 30-minute decode.
   Keep the ffmpeg subprocess as the fallback and as the current MJPEG debug path.
3. **H.264 is the live/broadcast codec; VP9 is the file/offline codec.** VP9
   encode is 34–70 ms/frame here, so it cannot hold 30 fps. x264 veryfast holds
   1080p30 (11.8 ms/frame) but makes the ffmpeg binary GPL. Measure openh264
   (BSD) before deciding what ships in the default build.
4. **Replace MJPEG on the engine path with fMP4/WebM over the signed WSS.** MJPEG
   is 9.9/17.7 Mbit/s with no inter-frame compression; the same clips are
   2.7–5.3 Mbit/s in H.264. Qt WebEngine already exposes MSE and WebCodecs.
5. **Treat hardware decode/encode as a seam, not a requirement.** This machine
   has no `/dev/dri` and no VA-API/QSV device. A CPU-only path must remain
   correct and measurable; acceleration is a later, per-machine improvement.
6. **Do not claim glass-to-glass latency yet.** The current MJPEG first frame is
   103/142 ms before the network, but camera capture, compositor, network and
   receiver draw are unmeasured. That requires the real desktop view and a
   camera.

### What Phase 0 did not measure

- Glass-to-glass latency and audio/video drift (no camera, no receiver).
- Qt WebEngine playback cadence (RVFC did not fire offscreen/Xvfb).
- Hardware VA-API/QSV/NVENC (no device on this box).
- `openh264enc` throughput and license behaviour.
- `getUserMedia` camera formats and multi-peer fan-out.
- A real library film (the test pattern is deliberately noisy).

These belong to Phase 1/2, where the engine can be run against the real desktop
view and a second machine.

---

## 7. Reproduce

```text
# Decode, the numbers in §2
ffmpeg -nostdin -hide_banner -loglevel error -an -i 720p-h264.mp4 -f null -
ffmpeg -nostdin -hide_banner -loglevel error -an -i 720p-h264.mp4 \
  -f rawvideo -pix_fmt rgba -y /dev/null
gst-launch-1.0 -q filesrc location=720p-h264.mp4 ! decodebin ! videoconvert \
  ! video/x-raw,format=RGBA ! fakesink sync=false

# Encode, the numbers in §3
ffmpeg -nostdin -hide_banner -loglevel error -i 720p-h264.mp4 -an -threads 4 \
  -vf scale=-2:720 -r 30 -f image2pipe -vcodec mjpeg -q:v 6 pipe:1 > pump.mjpeg

# Effects, the numbers in §5
cd engine && cargo run --release -p jawn-video --example effect_bench
```

The browser harness is a throwaway under `.shots/phase0/`: a Qt WebEngine page
that seeks, paints and reads back each clip. It is not committed because it
needs a display and a local clip set; the measurements are the record.
