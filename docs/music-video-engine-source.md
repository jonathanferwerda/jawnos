# Music video — the engine as the decoder for files the browser cannot open

When the browser cannot decode a Music file, the video engine decodes it and feeds the picture (and, when it must,
the sound) into the WebUI's `#video`. This is a design note, not an implementation plan; it adds no code, tests or
routes. The starting point is the Phase 2 slice in `docs/video-engine.md` (first slice L783-802; measured gate
L823-834; drift/seek fixes L836-944): the engine decodes a file, encodes H.264 fMP4, and drives a muted MSE overlay,
but only for files the browser can also open. Missing is a file the browser cannot decode.

---

## 1. What plays today, and why the wall exists

A Music video is two elements. `#video` is the real `<video>`; `mediaMaker` sets `tree.sound.src =
'/play?track=…'` (`public/js/music.js:4582`), so it loads the file and holds the sound, and is the fallback
picture. `#music_video_mse` is a second, **muted** `<video>` inserted beside it (`public/js/music.js:7273-7294`;
`o.muted = true` L7278-7280) whose `MediaSource` is fed the engine's loopback fMP4 relayed by
`/manager/music/video/mse` (`perl/Music/04_music_websockets.pl:377-634`).

Picture and sound are already separate: the engine paints a muted overlay and `#video` keeps the audio
(`docs/video-engine.md:791-795`); the overlay follows the original's clock (`musicVideoMseSync`,
`public/js/music.js:7377-7402`) and is released with `#video` once the first fragment decodes
(`musicVideoMseAnchor`, L7446-7468).

The wall is the first element: the design assumes `#video` can open the file, even if only for audio, so when the
browser cannot open the container or decode the codec it has no metadata, duration, audio or clock, and the overlay
has nothing to follow.

The engine is ready for the decode half, not the audio half. `FfmpegSource` decodes any container ffmpeg opens (a
test does the same source in an AVI container, `engine/crates/jawn-video/src/ffmpeg.rs:633-662`), but the stream
sink is **video only**: `stream_arguments` passes `-an` (`engine/crates/jawn-video/src/sink.rs:1193`), raw RGBA in,
H.264/VP9 out (L1160-1255). No audio crosses it.

---

## 2. The capability gate

Two checks must agree: what the browser decodes, and what the file is. Browser side, `MediaSource.isTypeSupported`
(`musicVideoMseSupported`, `public/js/music.js:7127-7132`) and `canPlayType` against the real container/codec MIME;
`isTypeSupported` cannot see inside the file and must get the full MIME (a bare `avc1.42C01F` was refused where the
full `video/mp4; codecs="…"` was accepted, `docs/video-engine.md:830-834`). Server side, an `ffprobe` reporting
both streams (container, video codec, audio codec); today `FfmpegSource::probe` reads only `v:0`
(`engine/crates/jawn-video/src/ffmpeg.rs:113-143`), enough to decode video and not to decide audio, so the gate
needs `-show_streams` (or an `a:0` probe).

The rule: the browser owns the file only when it can open the container and decode the video codec; otherwise the
engine is the source. Rows marked "measure" are not yet proven on the house Qt WebEngine.

| File | Opens container? | Decodes video? | Can play audio? | Path |
| --- | --- | --- | --- | --- |
| MP4 / H.264 / AAC | yes | yes | yes | browser (today) |
| WebM / VP8·VP9 / Opus | yes (MSE) | yes (`docs/video-engine.md:797-799`) | yes | browser (today) |
| M4V / H.264 / AAC | yes (MP4) | yes | yes | browser, once listed (§6) |
| HEVC / x265 in MP4 | yes (demuxes) | **no** | likely (AAC) — measure | engine video, browser audio (§3a) |
| MKV (H.264/AAC) | **no** (general Matroska) | n/a | **no** | engine video+audio (§3b) |
| AVI (mpeg4/xvid + mp3/pcm) | **no** | n/a | **no** | engine video+audio (§3b) |
| MPG / MPEG (mpeg1/2 + mp2) | **no** | n/a | **no** | engine video+audio (§3b) |
| Sealed `.mp4.enc` etc. | no (ciphertext) | n/a | n/a | engine via decrypting endpoint (§4) |

Two rows bend the muted-overlay model. HEVC-in-MP4 lets the browser demux and play the AAC track while refusing the
video, so "engine video, browser audio" is possible; AVI/MKV/MPG cannot be demuxed at all, so the browser has no
audio to give and the engine must carry both.

That answers the question directly: the first slice **cannot** be video-only with browser audio when the *container*
is unsupported — the browser has nothing to play, sound included. Video-only-with-browser-audio is honest only for
the codec case (HEVC/x265 in a demuxable container), and even that must be measured: Chromium's behaviour on a
progressive HEVC MP4 (audio plays, black video, or the file is refused whole) is not guaranteed across versions.

---

## 3. Feeding `#video`

**3a. Engine video, browser audio (codec-unsupported, container-supported).** Closest to today. `#video` keeps
`/play` and its audio; the engine stream stays video-only (`-an`, `sink.rs:1193`); the muted overlay stays muted and
followed. Nothing about the audio path changes; the gate simply admits a file the browser cannot fully decode and
lets the engine supply the picture. The row is unproven and must be measured per Qt WebEngine version before its
suffix is listed (§6).

**3b. Engine video and audio (container-unsupported).** For AVI, general MKV and MPG there is no browser audio to
keep, so the engine stream must carry the sound. Two ways:

- **Mux audio into the stream.** The engine decodes the audio, encodes it (AAC into fMP4, Opus into WebM) and
  interleaves it with the video in one fragmented container; the browser plays the whole film from one `MediaSource`
  and `#video` is silenced. Advantage: one element, one timeline, and the two-element drift
  (`docs/video-engine.md:348-380`) disappears by construction. Cost: audio decode/encode in the engine and
  `sink.rs:1160-1255` changes from `-an` to a real audio map.
- **The audio engine decodes the sound.** `jawn-audio` decodes the file and shares its `master_sample`
  (`docs/video-engine.md:110-135`); the video graph already follows it (`FrameContext.master_sample`, L304-308).
  Advantage: reuses the measured audio pipeline. Cost: a second transport, a cross-engine clock coupling, and a
  second element is silenced either way.

The tradeoff: muxing keeps one clock and one element but puts audio encode in the video engine; the audio-engine
route keeps audio in its own component but couples two processes on the clock. For Music the measured clock is the
stronger argument; for a first slice muxing is the smaller change because it extends the existing sink. The choice
should follow the audio engine's measured session.

**3c. The overlay model inverts here.** In §3a the muted overlay works because `#video` is still the master. In
§3b it cannot: `#video` cannot open the file, so it reports no duration, `currentTime` or play state to follow. The
overlay must become the primary element — sound, transport and clock — and `#video` must be parked or hidden.
That is not small: the seek bar, chapter seek, rate control and `musicVideoMseSync` all read `#video` today
(`public/js/music.js:7377-7402`, `musicVideoMseSeek` L7664-7690), and the anchor pauses `#video` to align the pair
(L7446-7468). In the container-unsupported case those must read and drive the overlay instead.

---

## 4. Sealed files

A `.mp4.enc` is ciphertext with a 16-byte header. The engine cannot decode it and the key must never leave the
server. The design is a local plaintext source: a loopback HTTP endpoint serving **plaintext ranges**, so no
whole-file temp and the key stays server-side.

The pieces exist. The sealing layer opens a range and streams it: `sealed_file_open` takes a `$range`, and
`stream_sealed_file` / `sealed_file_to_path` decrypt a chunk at a time (`lib/JawnOS/Manager/Part04.pm:380-418`;
`stream_sealed_file` at `Part02.pm:718-766`), and `/play` already plans a bounded plaintext range (`play_range`,
`Part04.pm:300-310`). A loopback endpoint can reuse that machinery and answer `Range` like `/play`, so `ffmpeg`
reads a seekable URL instead of a sealed path.

Two constraints, both visible in the sealing code. **CTR allows random-access decrypt; CBC does not** —
`stream_sealed_file` starts a decrypt from the beginning (`Part02.pm:720-721`) and `sealed_thumb_prefix` aligns CBC
reads to the block size (`Part02.pm:775-778`), so a CTR file serves any range and the engine can input-seek with
`-ss`, while a CBC file decrypts only from the start (a seek restarts the pipe and drops frames — the decoder
restart `FfmpegSource::seek_to` already does, `ffmpeg.rs:262-279`). And **a pipe is not seekable**: a FIFO forces a
full re-read on every seek, which is why the loopback HTTP endpoint with `Range` is the better first shape.

**The current `.enc` name-check bug.** `studio_video_source_video_name`
(`perl/Music/04_music_websockets.pl:880-887`) reads the extension after the final dot (`\.([A-Za-z0-9]+)\z`, L885)
and tests it against `%studio_video_source_ext` (L878). For `Movie.mp4.enc` the extension is `enc`, not in the map,
so `studio_video_source_file` refuses it as "not a video file" (L900-901). `music_row_new`
(`perl/Music/07_song_maker.pl:143-144`) and `media_content_type` (`lib/JawnOS/Manager/Part02.pm:617`) already strip
`.enc`; this function is the odd one out. The fix is to strip a trailing `.enc` before the extension test —
necessary but not sufficient, since the engine still needs the plaintext endpoint.

---

## 5. Clock, seek, pause, resume, rate

The engine owns the timeline. The route sends `plan`, `seek` (before `start`) and `start` in the engine's order
(`perl/Music/04_music_websockets.pl:537-563`); an in-place seek keeps the decoder and relay and drops only the
encoder (`seek_in_place` L521-532); the vocabulary is the JSON-line shape in `docs/video-engine.md:404-436`. The
sound's master is the audio engine's `master_sample` (`FrameContext.master_sample`, L304-308), and the browser
anchors the picture to the stream start (`musicVideoMseAnchor`, `public/js/music.js:7446-7468`).

- **§3a (browser audio):** `#video` is the transport and the clock; the engine follows.
- **§3b (engine audio, muxed):** the container timeline is the clock and the overlay owns it. Pause/resume/rate
  become control messages; rate is browser-local today (`musicVideoMseRate`, L7476-7481) and the engine path does
  not carry speed (`docs/video-engine.md:817-819`), so rate here is new work.
- **§3b (audio engine decodes):** the audio engine's `master_sample` stays the master and the video graph follows
  it (§4.3); the browser element is silent.

Seek keeps the existing control shape: `{type:control, action:seek, time}` to the route, which calls
`video_engine_seek` and replies with a fresh `stream`/`start` the browser rebases on (`musicVideoMseSeek`
L7664-7690; route L606-613). A sealed CBC file additionally pays a decrypt restart (§4).

**Measured clock bug and fix (this change).** A laptop run (headless Chromium, two files) held `#video` for
15.02 s before the first fragment: `video_engine_seek` publishes a `master_sample`, the audio transport is idle
so it never advances, `feed_clock` (`perl/Video.pl:468-520`) clears the worker only once, and the worker then
holds every frame after the first; the 15 s release is Mojo's loopback inactivity timeout. A mid-run
`{"cmd":"video","action":"clock"}` clear brought the first fragment in 0.2-0.4 s. The worktree now: a fresh
start at time 0 sends no seek and stays on the wall clock (`perl/Music/04_music_websockets.pl:599-608`); the
route clears the clock once the relay opens (`:529-533`) and, after an in-place seek, every 0.2 s until the
relay reads the new fragment (`:457-481`, `:566-575`, stop at `:514-515`); the loopback stream timeout is 0
(`:507-509`); and a 5 s browser hold watchdog falls back to the original element (`public/js/music.js:7451-7464`,
`MUSIC_MSE_HOLD_LIMIT_MS` at L7106). The durable fix is a wall-clock seek flag in the engine — a `seek` with
`clock:false` so a seek never pins the master — which is a Rust change not made here.

---

## 6. Library gating

A file listed but unplayable is worse than one not listed. Today `%playable_suffix` (`perl/Music.pl:60`) lists `mp3
m4a wav flac mp4 mkv mov webm weba wmv`, and `playable_name` checks the last three or four characters (L63-68).
`avi`, `mpg`, `mpeg` and `m4v` are absent, so those files never reach the library. `%media_type_for_ext` already
knows their MIME types (`lib/JawnOS/Manager/Core1_tables_hooks.pm:48-59`); the gap is the playable list and the
typing.

The rule is per machine:

- `m4v` is MP4/H.264 the browser decodes, so it can be listed wherever the browser path works; it is not
  engine-dependent.
- `avi`, `mpg`, `mpeg` are engine-only. Add them to `%playable_suffix` **only when this machine can serve the engine
  path**: `jawn-video` is available (`docs/video-engine.md:245-286`), `ffmpeg`/`ffprobe` are on `PATH`, and the
  browser supports MSE (`musicVideoMseSupported`, `public/js/music.js:7127-7132`). Otherwise keep them out, because
  a listed AVI opens `#video`, fails silently, and leaves the person with no sound.
- `mkv` is already listed but is the same trap: a general Matroska file the browser cannot open fails today. Gate it
  like the new suffixes.

Two typing defects feed this gate and belong with it (§8): `music_row_new` types every non-`{mp3,m4a,wav,flac}`
file as video, so an audio-only `.webm`, `.ogg` or `.opus` takes the theatre path; and
`studio_video_source_video_name` refuses `.enc` sealed video (§4).

---

## 7. Phasing and gates

Three slices, each shippable alone, each gated before the next.

**Slice 1 — capability probe and video-only engine source.** Add the server `ffprobe` container/codec/audio check
and the browser `isTypeSupported`/`canPlayType` check, and let the gate choose browser or engine. Ship the codec
case first: HEVC/x265 in a demuxable container, with `#video` keeping the audio and the muted overlay carrying the
picture (§3a). Add `m4v`. Gate before listing anything engine-only: `#video` still produces sound for an HEVC MP4
on the house Qt WebEngine, and the overlay stays inside the drift gate. If the browser refuses the HEVC file whole,
the file waits for slice 2.

**Slice 2 — the engine carries picture and sound.** Mux AAC/Opus into the same fMP4/WebM (or decode in the audio
engine and share the clock) so AVI, general MKV and MPG play with sound. The overlay becomes the primary element
here (§3c): transport, clock and seek bar read it, `#video` is parked. Gate the four numbers below inside one muxed
stream, where the two-element drift should be near zero.

**Slice 3 — sealed `.enc`.** Fix the name check, add the loopback plaintext endpoint with `Range`, and let the
engine read it (§4). Gate: a sealed CTR MP4 seeks within the gate; a sealed CBC file seeks by restart and is honest
about it.

**The gates** (`docs/video-engine.md:804-805`): first frame under 500 ms; seek resumes under 500 ms; A/V drift under
40 ms; under 6 Mbit/s at 720p30; the browser path still works with the engine stopped (the route refuses cleanly and
removes the overlay, `docs/video-engine.md:795`), and the library gate (§6) hides engine-only suffixes when the
engine is not running.

Slice 1 reuses the muted-overlay architecture unchanged. Slice 2 is where it inverts and should be scoped as that,
not as "the same overlay with audio added".

---

## 8. Blockers found in this review

Fixed in this change:

1. **`.enc` name check.** `studio_video_source_video_name` (`perl/Music/04_music_websockets.pl:932-939`) now strips
   one trailing `.enc` before the extension test, so `x.webm.enc` is named as `x.webm`. The engine still cannot
   read sealed bytes, so `studio_video_source_file` refuses a sealed path with a precise sentence (`:961-962`,
   "the video is sealed; the engine cannot read it yet") instead of "not a video file".

2. **`.webm`/`.ogg`/`.opus` typed as audio.** `music_probe_effective_type`
   (`perl/Music/07_song_maker.pl:132-143`) reclassifies a path-typed video that has no video stream but a duration
   as audio, and `music_now_playing_type` (`:149-162`) lets the now-playing appointment override the guess for the
   track that is playing.

3. **The 20 s `run_thumb_command` request hold.** It now takes a caller bound
   (`lib/JawnOS/Manager/Part03.pm:154-157`), and a video poster runs off the request path
   (`lib/JawnOS/Manager/Part04.pm:62-98`) with a 3 s sealed budget (`:539`), so a slow decode no longer holds a
   request worker.

4. **The frozen-clock hold.** The route's clock clear (`perl/Music/04_music_websockets.pl:529-533`, `:566-575`) and
   the 5 s browser watchdog (`public/js/music.js:7451-7464`, `MUSIC_MSE_HOLD_LIMIT_MS` at L7106) release a held
   stream in under a second, and the watchdog falls back to the original element if the picture never anchors.

Remaining engine work:

- **Sealed plaintext range endpoint.** The `.enc` name and refusal are correct, but the engine still needs a
  loopback endpoint that decrypts ranges to plaintext (§4) before a sealed film can play.
- **Engine audio muxing, or an audio-engine clock.** AVI/MKV/MPG still need the sound carried with the picture
  (§3b), which also inverts the muted overlay (§3c); the stream must also announce its real codec — `avc1.42C01F`
  is fixed today (`perl/Music/04_music_websockets.pl:432`).
- **AVI/MPEG library gating.** `avi`, `mpg`, `mpeg` stay out of `%playable_suffix` until the engine path is
  available and probed per machine (§6).
- **Wall-clock seek flag.** The engine needs `seek` with `clock:false` so a seek never pins the audio master;
  today the route works around it with clears, and this is the Rust change not made here.

---

## 9. Open questions to measure

- Does the house Qt WebEngine play the AAC track of an HEVC MP4 while refusing the video? That decides whether slice
  1 is real or HEVC waits for slice 2. Measure on the desktop view, not headless (`docs/AGENTS-web.md`).
- Does the browser demux general MKV at all, even H.264/AAC? If not, MKV is a §3b file and the library gate treats
  it as engine-only.
- For §3b, mux into the video stream or decode in the audio engine? Decide from the audio engine's measured
  session; and what does a sealed CBC seek cost against the 500 ms gate (slice 3)?
