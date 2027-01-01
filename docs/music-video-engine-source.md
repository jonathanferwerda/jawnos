# Music video — the engine as the decoder for files the browser cannot open

When the browser cannot decode a Music file, the video engine decodes it and feeds the picture and, when it must,
the sound into the WebUI's `#video` / `#music_video_mse`. Slice 1 (video-only engine source) and slice 2 (the engine
carries audio) are implemented; slice 3 (sealed `.enc`) is open. This note began as the design for the engine-only
source and now records what landed and what remains.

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

The wall was the first element: the design assumed `#video` can open the file, even if only for audio, so when the
browser could not open the container or decode the codec it had no metadata, duration, audio or clock, and the
overlay had nothing to follow. Slice 2 removed it for AVI, general MKV and MPG: the engine's muxed stream is the
primary element, so the browser needs neither the container nor its codec. A browser-demuxable HEVC file still keeps
its browser audio and the muted overlay (slice 1).

The engine now carries both halves. `StreamAudio` (`engine/crates/jawn-video-core/src/sink.rs:1167-1180`) muxes the
source's first audio stream beside the pictures (AAC in fMP4, Opus in WebM), and the Music route announces the
matching `mp4a.40.2` codec in its `stream` reply (`perl/Music/04_music_websockets.pl:456-489`). A silent source
still gets a video-only stream. The engine still cannot read sealed bytes (slice 3).

---

## 2. The capability gate

Two checks must agree: what the browser decodes, and what the file is. Browser side, `MediaSource.isTypeSupported`
(`musicVideoMseSupported`, `public/js/music.js:7127-7132`) and `canPlayType` against the real container/codec MIME;
`isTypeSupported` cannot see inside the file and must get the full MIME (a bare `avc1.42C01F` was refused where the
full `video/mp4; codecs="…"` was accepted, `docs/video-engine.md:830-834`). Server side, an `ffprobe` reporting
both streams (container, video codec, audio codec); today `FfmpegSource::probe` reads only `v:0`
(`engine/crates/jawn-video-core/src/ffmpeg.rs:113-143`), enough to decode video and not to decide audio, so the gate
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

**3a. Engine video, browser audio (codec-unsupported, container-supported).** The final gate has three outcomes,
in this order (`public/js/music.js:7691-7713`):

- **`video_ok`** — `MediaSource.isTypeSupported` accepts the exact `video_mime` — the browser draws the picture and
  plays the sound; the engine does not run and no overlay is inserted. This is the common case and the fallback.
- **`!video_ok && container_ok && audio_ok`** — the browser can demux the container and play its audio but not the
  video — a muted engine overlay draws the picture while `#video` keeps the sound. The engine start is deferred
  until `#video` has metadata (`readyState>=1` or `duration>0`) with a 5 s give-up (`musicVideoMseMaybeStart`,
  `:7566-7582`).
- **audio-only, or no container/audio support** — no engine; the browser path remains. AVI, general MKV and MPG
  take the engine-audio path in 3b (slice 2), and are listed only where `music_video_engine_ready` is true (§6).

The overlay therefore applies only to engine-only files: `video_ok` never starts the engine.

**The exact H.264 string decides `video_ok` — a capability answer, not a policy.** The probe builds the H.264
codec from the stream's `profile_idc` and `level_idc` — Baseline `42`/`42E0`, Main `4D`, High `64`, High 10 `6E`,
High 4:2:2 `7A`, High 4:4:4 `F4`, level as `level_idc` hex — not a fixed `avc1.42E01E` (`_music_video_probe_facts`,
`perl/Music/04_music_websockets.pl:1061-1121`), and the gate asks `MediaSource.isTypeSupported` with exactly that
string. The answer is per build: on the laptop, QtWebEngine 6.11.2 (Chromium 153) returns `'probably'` for
`video/mp4; codecs="avc1.6E0028"` (High 10) with `isTypeSupported` true, and the High 10 MP4 decodes fully
(`readyState 4`, `videoWidth 640x360`, `duration 1.5`, `error null`, `currentTime 1.5`, `videoDecodedBytes 310541`);
High 8-bit (`avc1.640028`) also decodes. So the browser path takes High 10 on this laptop. A build whose
`isTypeSupported` returns false for the profile falls to the engine overlay instead. Decode *throughput* at 1080p
High 10 was not measured — codec support is, performance is not.

**Measured, case (b).** PySide6 6.11.2's QtWebEngine (Chromium 140) under Xvfb on vivotop, and Chromium 153
headless, play an HEVC MP4 (`hvc1` and `hev1`) to `readyState 4` with `videoWidth 0x0`, `duration 1.5`, `error
null`, `currentTime 1.5`, `webkitAudioDecodedByteCount 18430`, `webkitVideoDecodedByteCount 0` — demux and AAC
audio, no picture — while an H.264 640x360 control decodes video bytes and an AAC-only `.m4a` plays. `canPlayType`
is `''` for `hvc1`/`hev1` (MSE false for both) but `'probably'` (MSE true) for `video/mp4; codecs="mp4a.40.2"` and
`avc1.42C01F,mp4a.40.2`; the engine's ffmpeg decodes HEVC (`-map 0:v -f null -` rc=0). Slice 1's video-only engine
source is viable for HEVC, and slice 2 is not required for it, so the engine overlay now applies only to
engine-only files.

**3b. Engine video and audio (container-unsupported).** For AVI, general MKV and MPG there is no browser audio to
keep, so the engine stream must carry the sound. Two ways were considered; slice 2 chose the first:

- **Mux audio into the stream.** The engine decodes the audio, encodes it (AAC into fMP4, Opus into WebM) and
  interleaves it with the video in one fragmented container; the browser plays the whole film from one `MediaSource`
  and `#video` is silenced. Advantage: one element, one timeline, and the two-element drift
  (`docs/video-engine.md:348-380`) disappears by construction. Cost: audio decode/encode in the engine;
  `sink.rs:1160-1255` changed from `-an` to a real audio map (`StreamAudio`).
- **The audio engine decodes the sound.** `jawn-audio` decodes the file and shares its `master_sample`
  (`docs/video-engine.md:110-135`); the video graph already follows it (`FrameContext.master_sample`, L304-308).
  Advantage: reuses the measured audio pipeline. Cost: a second transport, a cross-engine clock coupling, and a
  second element is silenced either way.

The tradeoff: muxing keeps one clock and one element but puts audio encode in the video engine; the audio-engine
route keeps audio in its own component but couples two processes on the clock. Slice 2 chose muxing for the one
clock and one element; the audio-engine route remains the alternative if the muxed path's measured cost is too high.

**3c. The overlay model inverts here.** In §3a the muted overlay works because `#video` is still the master. In
§3b it cannot: `#video` cannot open the file, so it reports no duration, `currentTime` or play state to follow. The
overlay must become the primary element — sound, transport and clock — and `#video` must be parked or hidden.
That was not small: the seek bar, chapter seek, rate control and `musicVideoMseSync` all read `#video` before slice 2
(`public/js/music.js:7377-7402`, `musicVideoMseSeek` L7664-7690), and the anchor paused `#video` to align the pair
(L7446-7468). They now read and drive the overlay when it is primary (`musicVideoClockEl`).

---

## 4. Sealed files

A `.mp4.enc` is ciphertext with a 16-byte header. The engine cannot decode it and the key must never leave the
server. The design is a local plaintext source: a loopback HTTP endpoint serving **plaintext ranges**, so no
whole-file temp and the key stays server-side.

The pieces exist. The sealing layer opens a range and streams it: `sealed_file_open` takes a `$range`, and
`stream_sealed_file` / `sealed_file_to_path` decrypt a chunk at a time (`lib/JawnOS/Manager/Part04.pm:380-418`;
`stream_sealed_file` at `Part02.pm:718-766`), and `/play` already plans a bounded plaintext range (`play_range`,
`Part04.pm:409-424`; the `ahead=1`/`clone=1` tap is the exception and keeps the whole file because its reader
decodes the response as the entire track). A loopback endpoint can reuse that machinery and answer `Range` like `/play`, so `ffmpeg`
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

**Pause idles the engine (this change).** A browser pause used to leave the worker decoding and encoding at full
rate. `{"cmd":"video","action":"pause"}` now stops `next_frame` and every sink write while keeping the decoder,
encoder, relay, sinks and the browser's MediaSource; the browser keeps the paused frame. `resume` continues from that
frame and restarts wall-clock pacing, and a seek while paused presents exactly one frame. Music sends both from the
overlay's own `play`/`pause` (primary) and from `#video`'s in the muted-picture path, guarded so the anchor's initial
park cannot pause the engine. A person's pause is marked before the element pauses and passes that guard: it reaches a run
that is still rebuilding or has not anchored, so the engine stops streaming instead of filling the MSE buffer to its 60 s
reconnect; the matching resume always reaches such a run. The engine reports `status.paused`.

**The pause still (this change).** Idling alone did not keep the picture: a long pause could lose the element's
frame (a reset, a run released while paused), and the native path hid its shell window outright, exposing the blank
parked `#video`. A pause now replaces the stream with a still of the frame on screen. On the MSE relay the transport
captures that frame (`musicVideoMseCaptureFrame`, the freeze curtain's own grab) into a `#music_video_still` `<img>`
wearing the overlay's dress over `#video`; it survives the overlay's teardown (tagged by file/song, cleared on a new
track) and is removed on a resume that is not rebuilding, or when a fresh frame is revealed
(`musicVideoMsePauseStillShow`/`Clear`, `public/js/music.js`). On the native path there is no DOM frame to capture, so
the shell holds instead: a `pause`/`resume` `video_native` op sets the GStreamer pipeline to PAUSED/PLAYING in place
(`NativeVideoHost.set_paused`, `desktop/jawnos_desktop/video_native.py`) and the window stays mapped, so the sink's
last frame is the still; a hidden run still shows/hides as before.

**A paused reload shows its frame too.** A restore that loads paused used to come back black: the anchor's own pause
arrived while the run was still `awaiting`, so the transport guard dropped it before the still was ever attempted;
a capture at anchor time can also grab a not-yet-presented (all-black) frame, and the reveal then cleared any still.
The transport now arms the still before the guard, the capture refuses an all-black grab, and the still retries every
300 ms while the pause lasts (30 tries, then the server's own frame at that second via
`/file_open?file=…&thumb=ya&position=…`), and a reveal while paused (re)shows instead of clearing. A native paused
restore, whose shell window is hidden and whose page has no frame to capture, shows that same server thumb in the
still element until the resume clears it (`musicVideoMsePauseStillThumb`, `public/js/music.js`).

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

A file listed but unplayable is worse than one not listed. `%playable_suffix` (`perl/Music.pl:80-84`) lists the
browser set (`mp3 m4a wav flac mp4 m4v mov webm weba wmv` and the other audio suffixes) everywhere, and adds the
engine's containers — `avi mpg mpeg mkv` plus `ts m2ts mts 3gp 3g2 ogv flv asf qt m2v vob` — only where
`music_video_engine_ready` is true: the staged `perl/video/jawn-video`, `ffmpeg` and `ffprobe` on `PATH`
(`perl/Music.pl:54-84`). `playable_name` reads the real extension, so a two-character `.ts` matches.

The rule is per machine:

- `m4v`, `mp4`, `webm`, `mov` and the audio suffixes are listed wherever the browser path works; they are not
  engine-dependent.
- `avi`, `mpg`, `mpeg`, `mkv` and the extended container list are engine-only. They are listed only when this
  machine serves the engine audio path; the client then takes the primary engine path for them (§10).
- A machine without the staged engine keeps the browser set and hides those rows.

Sealed video is refused by `studio_video_source_file` (§4), and an audio-only `.webm`/`.ogg`/`.opus` is typed by
probe, not by extension (§8).

---

## 7. Phasing and gates

Three slices, each shippable alone, each gated before the next.

**Slice 1 — capability probe and video-only engine source (implemented, measured).** The server side is
`music_video_probe` (`perl/Music/04_music_websockets.pl:1003`): one bounded `ffprobe -show_streams -show_format`
(alarm 5 s, `:1019-1057`), memoised by path/size/mtime, returning `container_mime`/`video_mime`/`audio_mime` from
an extension-first container map (`:1130-1154`: `.webm`→`video/webm`, `.mkv`→`video/x-matroska`, `.mp4/.m4v/.mov`
→`video/mp4`, `.avi`→`video/x-msvideo`, `.mpg/.mpeg`→`video/mpeg`) and the exact codec strings (`:1077-1093`),
including H.264 from `profile_idc`/`level_idc` (§3a). The MSE hello replies `{type:'probe',…}` and starts nothing
(`:623-639`); a control `start` runs the engine status check and plan/seek/start (`:650-673`). The client gate
(`public/js/music.js:7691-7713`) takes the browser path with no overlay when `video_ok` (`isTypeSupported(video_mime)`);
starts the muted overlay when `!video_ok && container_ok && audio_ok`, deferring until `#video` has metadata with a
5 s give-up (`musicVideoMseMaybeStart`, `:7566-7582`, `MUSIC_MSE_START_LIMIT_MS=5000` at `:7113`); runs the
primary engine path for AVI/MKV/MPG (slice 2); and runs no engine for audio-only or no support. `musicVideoStart` opens
the MSE socket before the `videoWidth` gate (`:7871-7887`); remote picture stays behind it. Measured on the HEVC MP4
above (§3a): viable.

**Slice 2 — the engine carries picture and sound (landed 2026-11-30).** The stream muxes AAC into fMP4 (Opus into
WebM) through `StreamAudio`, so AVI, general MKV and MPG play with sound. The overlay is the primary element for
those containers (§3c): transport, clock and seek bar read it, `#video` is parked. The four gate numbers are
measured on that muxed stream in `docs/video-engine.md` §8; the client and library plan is §10.

The Music Audio drawer has a **Local Video Engine** selector, stored as `local_engine` in the `music`
`video` setting: **Browser** never starts the engine (the browser `<video>` keeps picture and sound),
**Compatibility** is the default and the slice 1 gate (the engine only when the browser cannot decode the picture
but can demux the container and play its audio), and **Engine** always routes the picture through the engine (with
this slice's audio, the sound too). The choice is read when a video starts, so changing it restarts the picture like
Remote picture does; the core label and its option labels are in all sixteen languages and its help topic
describes the three choices.

**Slice 3 — sealed `.enc`.** The name check is fixed (§8); add the loopback plaintext endpoint with `Range` and let
the engine read it (§4). Gate: a sealed CTR MP4 seeks within the gate; a sealed CBC file seeks by restart and is
honest about it.

**The gates** (`docs/video-engine.md:804-805`): first frame under 500 ms; seek resumes under 500 ms; A/V drift under
40 ms; under 6 Mbit/s at 720p30; the browser path still works with the engine stopped (the route refuses cleanly and
removes the overlay, `docs/video-engine.md:795`), and the library gate (§6) hides engine-only suffixes when the
engine is not running.

Slice 1 reuses the muted-overlay architecture unchanged. Slice 2 inverted it, rather than adding audio to the same
overlay.

---

## 8. Status of the blockers

Fixed in this change:

1. **Slice 1 capability probe and three-way gate.** `music_video_probe`
   (`perl/Music/04_music_websockets.pl:1003`) reports container/video/audio MIMEs with the exact H.264
   `profile_idc`/`level_idc` string (`_music_video_probe_facts`, `:1061-1121`); the client gate
   (`public/js/music.js:7691-7713`) takes the browser path with no overlay for `video_ok`, the muted overlay for a
   browser-demuxable-but-undecodable video, and the primary engine path for AVI / MKV / MPG once slice 2 is served.
   `m4v` is listed everywhere and `mkv` is gated by `music_video_engine_ready` (`perl/Music.pl:54-84`) (§6).

2. **`.enc` name check.** `studio_video_source_video_name` (`perl/Music/04_music_websockets.pl:949-956`) strips one
   trailing `.enc` before the extension test; the engine still cannot read sealed bytes, so
   `studio_video_source_file` refuses with a precise sentence (`:978`, "the video is sealed; the engine cannot read
   it yet").

3. **`.webm`/`.ogg`/`.opus` typed as audio.** `music_probe_effective_type`
   (`perl/Music/07_song_maker.pl:132-143`) reclassifies a path-typed video that has no video stream but a duration
   as audio, and `music_now_playing_type` (`:149-162`) lets the now-playing appointment override the guess.

4. **The `run_thumb_command` request hold.** It takes a caller bound (`lib/JawnOS/Manager/Part03.pm:158-172`) and a
   video frame - a poster or a chapter's own frame - runs off the request path
   (`lib/JawnOS/Manager/Part04.pm:73-113`) with a 3 s sealed budget (`:556`). A chapter frame is no longer decoded
   inline: a chapter strip asks for several at once, and holding request workers for each starved `/play` and the
   health poll. Its autogenerated title is sanitized into the `.thumbs` cache name and the chapter's start is part of
   the name, so two chapters that open on the same spoken line never overwrite each other.

5. **The frozen-clock hold.** The route clears the clock (`perl/Music/04_music_websockets.pl:533`, `:575`, burst at
   `:477`) and the 5 s browser watchdog (`public/js/music.js:7467-7474`, `MUSIC_MSE_HOLD_LIMIT_MS` at L7106)
   releases a held stream and falls back to the original element.

Remaining engine work:

- **Sealed plaintext range endpoint (slice 3).** The `.enc` name and refusal are correct, but the engine still needs
  a loopback endpoint that decrypts ranges to plaintext (§4).
- **Wall-clock seek flag.** The engine needs `seek` with `clock:false` so a seek never pins the audio master; today
  the route works around it with clears, and this is the Rust change not made here.

---

## 9. Open questions to measure

- **HEVC answered (§3a).** The house Qt WebEngine (6.11.2, Chromium 140) and Chromium 153 headless both demux an
  HEVC MP4, play its AAC audio, and refuse the picture; slice 1's video-only engine source is viable.
- **H.264 High 10 is a capability answer, not a policy.** The gate asks `isTypeSupported` with the exact
  `profile_idc`/`level_idc` string (§3a); this laptop's build plays High 10 (`avc1.6E0028` → `'probably'`,
  `isTypeSupported` true, full decode), so the browser path takes it. A build that returns false falls to the engine
  overlay — the t/535 High 10 case simulates that 8-bit-only build. 1080p High 10 decode throughput remains
  unmeasured (codec support is, performance is not).
- **General MKV is served by slice 2** where the engine audio path is ready (§6); a machine without the staged
  engine keeps it hidden.
- Slice 2 chose the muxed stream (`StreamAudio`) rather than driving the sound from the audio engine (§3b). The
  sealed CBC seek cost against the 500 ms gate is still open (slice 3), as is the engine's wall-clock seek flag
  (§8).

---

## 10. Slice 2 client and library (landed)

The engine's stream carries the sound as well as the picture (`StreamAudio`,
`engine/crates/jawn-video-core/src/sink.rs:1167-1180`). The overlay is the primary element for the engine-audio path;
the plan below is retained as the record of what landed.

### 10.1 Overlay primary (engine-audio path)

When the engine carries the sound, `#music_video_mse` becomes the element that plays it: clear the `muted`/
`defaultMuted` set at creation (`public/js/music.js:7298-7300`), connect it into the Music volume/equalizer graph
(`musicVolumeApply`, `:85-121`; `musicGraphWanted`, `:250-255`) or hand it to the audio engine, and park `#video`
(muted, hidden, paused). Transport then reads and drives the overlay instead of `tree.sound`: the seek-bar commit
(`:5748-5760`), play/pause (`musicPlayToggleLocal`, `:5483`), rate (`musicVideoMseRate`, `:7518`), the timeupdate
cursor (`:4773-4803`) and `currentTime`. Theatre/fullscreen keep following `#video`'s box through
`musicVideoMseLayout` (`:7179`). The browser path (selector `Browser`, or Compatibility when the browser can decode)
is unchanged: `video_ok` stays on `#video` for picture and sound.

The engine keeps a **picture-only** case — a demuxable container whose audio the browser can play (HEVC; §10.6).
There the overlay stays muted and `#video` keeps the sound, as in slice 1; only the engine-audio containers
(AVI / general MKV / MPG) take the overlay-primary path.

### 10.2 Clock and A/V

In one muxed stream the overlay's `currentTime` is the clock and the video and audio PTS share the container
timeline, so intra-stream A/V drift is an encoder question, not a two-element correction. Anchor once at the buffered
start (`musicVideoMseAnchor`, `:7487`), keep `musicVideoMseSync` (`:7397`) as jitter only, and drive seeks through
the route's in-place `seek`/`stream`/`start` (`perl/Music/04_music_websockets.pl:521-576`). Measure the 40 ms gate by
comparing the overlay's presented frame PTS with its audio clock over 30 minutes (and, for a remote, with the
receiver's lead); one element makes the two-element drift vanish by construction. The `master_sample` clear (`:533`,
`:575`) still matters for the picture-only browser-audio case, whose master is `#video`.

One element already has sample-accurate A/V sync, so the default local picture is **not** captured: the overlay
keeps the element's own sound and picture together. Taking its sound into Web Audio is exactly what decouples the
two, so the local primary overlay is never captured for the equalizer or normalization — those are applied through
the muxed stream (an ffmpeg audio filter), so the browser keeps one native element. The Audio effects rack runs in the
browser's audio graph on the Browser path (the Studio insert builders) and in
the engine on the Audio engine path. The overlay is captured only for a one-sided Me output
or a remote output that taps it (`musicOverlayCaptureWanted`). Turning one of those on mid-track captures
the overlay then. Once captured, the picture-lag watcher follows whichever element is on screen
(`musicPictureElement`) instead of the parked `#video`, and the Me delay is the presented-frame lag less the
graph's output buffer, as for the browser element. The trim depends on `requestVideoFrameCallback`; Qt WebEngine
can expose it without ever firing it, so the manual Me delay remains the person's trim when no frame callback
arrives. The overlay's own clock still owns the timeline, so this is presentation trim, not drift correction.

### 10.3 Remote

With the overlay primary, the audio tap for `musicStream`/`musicAhead` (`:134-138`, `:1364`) reads the overlay (or
the audio engine), not `tree.sound`; the remote picture (`musicVideoOpen`, `:7908`; pump or engine broadcast) still
starts only when enabled outputs exist, and `#video` stays parked. The left/right output split and a manual Me delay
are the exceptions that force the main element into the graph (`musicNativeVideoWanted`, `:238-246`); with the
overlay primary those read the overlay. The WebKit main-element capture penalty does not apply to the overlay, whose
clock the engine owns; when the overlay is captured for an effect, the ordinary picture-lag trim above applies,
because capturing the sound into the graph is what separates it from the element's picture presentation.

### 10.4 Subtitles and chapters

The browser `<track>` (`#video_subtitles`, `:4470-4489`, loaded `:4593-4595`) is parsed from a container the browser
decodes; for AVI/general MKV/MPG it cannot. Slice 2 needs either an engine/ffmpeg extraction served as WebVTT to a
`<track>` on the overlay, or the theatre leaves them out and says so. Chapters and tiles read the probe's `duration`
(`music_video_probe`, `perl/Music/04_music_websockets.pl:1003`) and keep working; only the text track is at risk.
The engine-drawn line sits at the picture's foot like a browser cue: it clears the player bar while the bar is up
and sinks to the bottom once the theatre's chrome slides away.

A file with no chapters of its own gets them from its subtitles. The chapter pass
(`lib/JawnOS/Domain/Chapter.pm`) runs inside the intro/credits scan, reads the
file's WebVTT sidecar (or extracts the first text subtitle stream beside the
file), and starts a chapter wherever the dialogue falls quiet long enough to be
a scene turn. Near each candidate it decodes only a short window of picture (a
few seconds either side, one thread) and moves the cut to a fade to black when
there is one, so the chapter opens on a scene turn rather than a line; a window
with no dark frame keeps the quiet-line cut. Boundaries aim at one every five
minutes and are never shorter than two, and never begin inside a spoken line. Each is
named after the first real line spoken in it, cut to a label. The result is
stored under the same portable per-file keys as an intro window, so a copy on
another machine or an archive finds it; a file whose probe already names chapters
is left alone. `chapter_detect` (`off` in the Music Detection settings) turns the
pass off, and a file with no text subtitle stream at all is skipped rather than
transcribed, so whisper stays the person's own choice. A season whose windows were learned before chapters existed gets a chapters-only run the first time one of its videos without chapters plays, so the pass catches up without re-reading the introductions or credits.

A chapter's card asks `/file_open?thumb=ya&chapter=ya` for its own frame. That frame is not decoded in the request:
like a poster it answers a placeholder and a single-flight child writes `.thumbs/<name> <title> <start>.png` (with the
spoken title run through `subs::path_name`, so a slash in it cannot escape the path). A later view reads the cache.

### 10.5 Library gate

Re-add `avi`, `mpg`, `mpeg`, `mkv` to `%playable_suffix` (`perl/Music.pl:63`) only when this machine serves the
engine audio path — `jawn-video` present, `ffmpeg`/`ffprobe` on `PATH`, MSE (`musicVideoMseSupported`,
`public/js/music.js:7147`), and the Local Video Engine selector is not `Browser`. The walk is per device, so a remote
archive row (`archive_host`) whose machine cannot be checked stays hidden; when the engine is stopped the suffixes
drop out again, matching §6's rule that a listed unplayable file is worse.

### 10.6 Local Video Engine selector

`Browser` / `Compatibility` (default) / `Engine`, stored as `local_engine` in the `music` `video` setting (§7).
`Browser` never starts the engine; `Compatibility` is the slice 1 gate; `Engine` always draws the picture and has two
sub-cases — a demuxable container the browser can play keeps browser audio with a muted overlay, and an undemuxable
container (AVI/MKV/MPG) takes the overlay-primary engine-audio path. The choice is read when a video starts; changing
it restarts the picture like Remote picture.

### 10.7 Gates and tests

Prove: first frame under 500 ms, seek under 500 ms, A/V drift under 40 ms over 30 minutes, under 6 Mbit/s at 720p30,
and the browser fallback with the engine stopped (`docs/video-engine.md:804-805`). Tests: the JS node harness
(t/534, t/535) for the gate and overlay-primary wiring, Perl for the probe/selector/library (t/553, t/554), Rust for
the sink's audio mux and stream args. Live: the Qt WebEngine desktop view and Chromium headless, timing frame-vs-
audio PTS and seek. This slice proves AVI/MKV/MPG with sound, overlay-primary and the selector; sealed `.enc`
(slice 3) stays open — it needs the plaintext endpoint (§4) before it can play at all.

### 10.8 The audio engine as the master clock

The Music Audio drawer's **Local audio path** has two values. **Browser** (the default) muxes the source's audio
into the stream: one element gives native, sample-accurate A/V sync. **Audio engine** asks the stream sink for a
video-only program (`mux_audio` false in the plan) and plays the sound through jawnos-audio. Its transport position
is the master clock the video supervisor already feeds to the worker (`perl/Video.pl` `feed_clock`,
`lib/JawnOS/Video/Clock.pm`), so the picture is paced to the sound and audio effects can live in the engine without
decoupling the two.

The route streams the source's first audio stream through an engine-spawned `ffmpeg` rather than extracting a WAV.
A stream clip (`engine/src/stream_clip.rs`) carries `{stream: {file, start, channel}}`: the engine runs one decoder
per side at the requested second, reads `s16le` at the device rate into a bounded ring, and the render thread pops
a block per period. A 45-minute film therefore costs a two-second ring, not a gigabyte, and there is no extraction
to wait for. The browser builds its SourceBuffer from the announced `avc1` string, so that string follows the
encoder's profile — Baseline for the software encoder, High for the hardware encoders — while the height ladder
picks only the level; a stream whose SPS disagrees with the announced profile is refused as a black picture. The two clips are panned hard left/right, which reconstructs the stereo pair from the engine's mono
strips. A stream clip is **live**, not placed on the timeline: its samples are "now", in order, and the transport
position stays the master clock. `start` carries the playhead; a `seek` restarts both decoders at the new second
(the transport restarts at the same position, so the clock follows); `pause`/`stop` silence the transport and a
resume starts a fresh decoder. A rack change restarts the stream at the current second so the picture and the new
decoders stay together. If the engine has no `ffmpeg`, or cannot decode the file, it refuses the stream and the route
falls back to the older extracted-WAV path (the source is split into a left and right mono WAV with `channelsplit`
and cached by path, size and mtime under `~/.president/music_audio`), which is kept only as that fallback.

An abandoned extraction must not leak. The child leads its own process group (`setpgid`) and installs
TERM/INT/HUP handlers that unlink both temp WAVs and its `…wav.extracting` marker; the route signals the
whole group, so the `timeout`/`ffmpeg` grandchild dies with the wrapper instead of finishing the episode
into a temp nobody renames. `timeout --foreground` is part of that: plain GNU `timeout` calls `setpgid`
itself, moving the decoder out of the wrapper's group, so the group signal left it running while the
wrapper and its cleanup died. The marker's liveness asks the whole group, so an orphan keeps the key
claimed rather than letting the next reconnect start another decode. Before a new extraction, temps older than the 300 s decode bound are swept, and
a marker naming a dead pid (or one older than the bound) is reclaimed. The marker also makes the extraction
one per cache key: a reconnect or a second Music window joins the in-flight decode (or, when it cannot
wait, keeps the muxed sound for that run) instead of forking a second full-length one. A refused stream
start is logged with the engine's own sentence, so a fallback that never recovers is diagnosable.

The engine's transport `gain` is the metronome (click) trim, not the music level, so the transport always starts with `gain` 0 and the player's
level moves the clips' Studio channel 1 through the transport's `param` command — the same route a live volume or
mute change takes, so Music is click-free at any level. Music's equalizer and normalization become the engine's
master rack (`master_eq`'s ten bands, plus a bass shelf on 64 Hz, and `master_maximizer`), and the Audio drawer's
**Audio effects** rack offers every Studio audio pedal: the route arms the clips (streamed or extracted) with those
inserts on Studio channel 1 and sets every control through the transport's `param` command. A Studio transport that
is already playing is never taken over, and an engine staged without `mux_audio` falls back to the muxed stream.

The audio transport now has the same owner token as the video engine. Switching
the Local audio path closes the old socket before the new one says hello; the old
route's finish is fenced out, and a new hello may take over a transport the old
Music route still owned. A start that has not actually begun (an extraction in
flight, a refused takeover) leaves the stream muxing its own sound, so the
picture is never silent and the browser element keeps the audio until the next
start takes the engine path.

## 11. Follow-ups landed after the primary slice

- **The default local picture keeps native A/V sync.** The overlay used to be captured into Web Audio on every
  engine-primary run, which decouples its sound from the element's picture timing even when nothing asked for
  effects. The local primary overlay now stays on the element; the equalizer and normalization ride the muxed
  stream as an ffmpeg audio filter, so the browser keeps one native element. The Audio effects rack runs in the
  browser's audio graph on the Browser path (the Studio insert builders) and in the engine on the Audio engine path. The overlay is captured only for a one-sided Me
  output or a remote output (`musicOverlayCaptureWanted`), and a settings change mid-track captures it then. The
  common local case is one muxed element playing picture and sound together, so there is no offset to trim. A
  playable file keeps the browser picture when only the enhancement preset or Sharpness is on (the CSS/SVG chain
  applies there); a video pedal or an engine-only container starts the engine for its fuller insert chain.

- **A track change keeps the title and the clock right.** In the engine-primary path `#video` is parked with no
  source, so its `playing` event never fires — and that handler was what moved the playing row (the player bar's
  title), restarted the seek readout and filled the chapters. Advancing from a browser-played film to an AVI/MPG left
  the previous title on the bar and its clock on screen. The overlay's own `play` now runs the same per-track handler
  (`oh.play` → `tree.sound.onplaying`). The bar's total also reads `musicVideoDuration` (the probe's length) instead of
  the live stream's `duration`, which MSE reports as `Infinity` — formatting that produced `Infinity:NaN:NaN`.

- **More containers.** `%playable_suffix` now also lists common audio (`ogg oga opus aac aiff aif m4b wma mp2 mka
  spx`) and, only on a machine with the engine, `ts m2ts mts 3gp 3g2 ogv flv asf qt m2v vob`; `playable_name`
  reads the real extension (so a 2-char `.ts` can match). The probe's container map, the `/play` MIME map, the
  cheap row typing and the stem/title lists know the same names (`perl/Music.pl`, `perl/Music/04_music_websockets.pl`,
  `lib/JawnOS/Manager/Core1_tables_hooks.pm`, `perl/Music/07_song_maker.pl`, `perl/Music/06_track_naming.pl`).
- **The play button follows the overlay.** Its `play`/`pause` set the pause/play glyph; `#video` is parked and fires
  neither, so the button used to take two presses to catch up (`musicVideoPlayGlyph`).
- **Seek and the hover preview read the overlay.** The bar, its clock, the wheel scrub and the transport use
  `musicVideoClockEl()` when the overlay is primary, and take the film's length from `musicVideoDuration()`
  (the live MSE duration is `Infinity`); `musicTransportRun` hands the engine the intended film second, and the
  player cache/controller state report that same length. The preview keeps the `/play` URL on the parked element
  (`preview_src`) and falls back to the server's ffmpeg frame (both `/play` and `/file_open` answer `&thumb=ya`),
  skipping the hidden browser copy for a container it cannot decode (`templates/apps/video/script.html.ep`).
- **The bar maps the press from the pointer.** A range input the engine leaves at its old value, or fires no input/change for, made a click a no-op. The press maps the pointer's own x (`SeekFraction`) and writes the value, captures the pointer through a drag past the bar, and holds the tick while the engine re-anchors (`t/1214`).
- **The overlay's sound is in the Web Audio chain.** A second `MediaElementSource` on the overlay joins the same
  compressor, so the equalizer, normalization and Me level apply, and the remote tap (`remoteGain`) hears the
  overlay too — this closes the two follow-ups named in v0.1.4214. The source is released when the run stops.
- **The Studio video pedalboard applies to Music.** The `video` setting's `fx` rack (crop/scale/rotate and
  freeze/crossfade/wipe) is sent as `geometry`/`timeline` on the MSE hello and start; the route stores the shapes
  and merges them into the plan, and the engine validates them. A rack change and Apply re-plans this machine's
  picture.
- **The picture click and the enhancement reach the engine.** A tap on the picture toggles the overlay through the
  play button's path (`musicPlayToggleLocal`), not the parked `#video`. The enhancement presets and Sharpness are
  turned into colour inserts (sharpen→`amount ≈ 450·k`, contrast/saturation→percent amounts, brightness→additive
  level) and ride the same plan, so the engine draws them; a preset or Sharpness change re-plans the picture. The
  pedalboard now sits in the Video section beside the enhancement it belongs to.
- **Remote engine screens get it too.** The broadcast sink shares the MSE plan, so the engine renders the inserts,
  geometry and timeline into the frames it relays. The peer is told `engine` and the receiver skips its own CSS
  filter for those frames, so the enhancement is applied once, by the engine. The compatible pump still carries
  the raw frames and its receiver still filters them; the only gap is the pump fallback when `remote_engine` is on
  but the engine is not running, where that fallback's frames go unfiltered on the peer.
- **Engine-only rows start, pedals re-sync, and pause idles.** Compatibility now sends every engine-drawn row
  through the deferred start path and treats the blank parked `#video` of an AVI/MPG as ready, so a pedal is no
  longer what makes the picture appear; a per-route token stops a stale socket's finish killing a newer run. A
  live replan re-syncs the muted overlay (on `replanned` and on the first rebuilt fragment) and carries the live
  playhead so a rebind resumes there. The hello's quality and frame rate now reach the engine as `max_height` and
  `max_fps`; both only lower the probed source. Quality is `720p`/`1080p`/`4K (2160p)`/`8K (4320p)` → `max_height`
  720/1080/2160/4320; 4K and 8K require a hardware H.264 encoder, so the software path and the compatible MJPEG pump
  stay at 1080 (the engine reports why it fell back). The stream announces the matching H.264 level: 3.1 up to 720p,
  4.0 up to 1080p, 5.0 above 1080p/at 1440p, 5.1 above 1440p/at 2160p30 and 6.0 above 2160p/at 4320p30, with software
  caps of 5/8/20/30/80 Mbit/s. Pause/resume idle and wake the worker without touching the MSE
  buffer (`public/js/music.js`, `perl/Music/04_music_websockets.pl`, `lib/JawnOS/Video/Engine.pm`,
  `engine/crates/jawn-video/src/serve.rs`).

- **The audio-path switch keeps the playhead.** Changing Local audio path restarts
  the picture (the stream carries different sound), but the fresh hello now
  carries the overlay's present second, so both paths resume where the person
  was rather than at zero. The muxed path also starts its sound at the first
  frame the sink actually encodes, not the plan's older seek target, so a relay
  that attaches late no longer runs the sound ahead of the picture.

- **A reset keeps the cache's place, and a released run resumes on play.** The
  primary overlay's clock is parked at zero while a reconnect or seek rebuilds
  the source, and the player cache used to read that zero (falling back only to
  the start requested at the last open, which could itself be zero), so a
  version bump's reload could write 0 and the next reload began the film again.
  `music_video_mse.playhead` now records the last second the overlay presented
  (anchor, `timeupdate`, the stall poll and every seek) and the saver uses it
  while the clock is parked; a reconnect prefers it when a second close follows
  `ResetSource`. A socket close while paused still releases the overlay, but a
  play now starts the engine again at the paused second instead of leaving the
  blank parked `#video` as the only media. (`public/js/music.js`)

- **A restore picks the episode that was playing, not the list's first row.** A
  version-bump reload can rebuild the list as the default one, without the saved
  episode; `mediaMaker` loads `tree.songs[0]`, so the restore started the first
  episode (Season 1 Episode 1) instead. `musicRestoreEntry` now inserts the saved
  key/file row at the head of the queue, described from the cache's own labels,
  when the rebuilt list does not hold it. `playerCacheFile` names the engine run's
  file while `#video` is parked blank, so a list rebuilt under the playing picture
  cannot overwrite the cache with its first row. A cache with no saved state is
  restored paused, and a pause writes the cache at once instead of waiting for the
  five-second beat; the browser also keeps the same stamped save locally and the
  restore takes it only when it is newer than the server's. (`public/js/music.js`)

- **A reload during the manager's restart restores from the browser's own save.**
  The served window keeps `#music_player_data` empty on purpose (it is runtime
  state), so the restore depends on the live `/manager/cache_get` answer. A
  version-bump reload lands while the manager is still coming up, the read fails,
  and the window then primed the first row of the default list at 0:00; that save
  replaced the good cache, so the *next* reload restored Episode 1. The local
  `music_play_backup` is now the cache when the server has none (it already won
  when newer), and a window with no track at all writes nothing - neither an
  uninitialised restored window nor an engine run that never anchored. The
  laptop case is `~/manager.log` 2026-12-17 22:42:22 (restart) / 22:42:26 (page
  back), then a `/music/search` init with no `cache_get`, and 23:24:50 restoring
  the Episode 1 row that save had written. (`public/js/music.js`, `t/386`)

- **A long pause keeps the chrome's clock and cannot stay black on play.** The
  elapsed/total readout in the Music chrome used to be painted only by the
  interval armed in the element's `playing` event, so a version-bump reload that
  restored a paused film left the two spans empty while the seek bar already
  showed the saved second; both ticks now call `musicProgressReadoutPaint`.
  A play also reaches an engine run that has not anchored (a paused restore),
  and a run that is anchored but has no frame or buffer (a relay that died while
  paused) is rebuilt at the paused second instead of letting the element's clock
  run over a black cover under advancing subtitles. (`public/js/music.js`,
  `templates/apps/video/script.html.ep`)

- **The engine claim is written before `start`, and a parked replan keeps its
  playhead.** A stale music socket's finish can arrive as a new one is starting;
  the route now claims `music_video_engine_owner` before it sends `start` (and
  releases the claim if the start fails), so the old finish can never stop the
  run the new route just began. A rebind replan carries the live second, but a
  reset parks the overlay at zero; the route now ignores a zero live time and
  keeps the stored playhead, so rebuilding the stream cannot rewind the film.
  (`perl/Music/04_music_websockets.pl`, `t/534`)

- **A short start is trimmed, never input-seeked.** The picture can begin a
  frame or two into the file (0.04 s at 25 fps), and the sink used to pass that
  as an audio input `-ss`. An AVI's demuxer lands a small seek on the next
  keyframe (measured 0.48 s into these rips), so the sound started ~0.4 s late
  and only a manual seek cured it. A start below 1 s now leaves the input alone
  and skips the exact head with `atrim`; a real seek keeps its input `-ss`.
  This replaces the 350 ms pause/play prime, which the transport could not
  survive.

- **The muxed sound carries the browser's normalization boost.** The browser
  path applies the whole-track baseline gain and the leveller's makeup in its
  Web Audio graph; the muxed path only compressed, so an AVI played ~12 dB
  quieter than the same MP4 on the browser element. The client now sends
  `norm_gain` with the start, hello and audio-effects messages, and the route
  puts that linear boost after the compressor and before the same -1 dB / 20:1
  peak limiter the graph uses. A cold track's start waits up to 1.5 s for the
  first whole-track measurement; a prefetched or cached next episode does not
  wait. When the overlay is captured into the client graph for a one-sided Me
  output or a remote tap, the client says so (`client_audio_fx`) and the stream
  stays raw, so the effects are not applied twice.

- **A deep picture queue is dropped, not grown.** The MSE overlay's pending fragment queue is bounded
  (`MUSIC_MSE_QUEUE_MAX`); if appends fall that far behind the real-time stream, the run is dropped and
  restarted at the sound instead of letting the renderer's memory climb until it is killed (a black
  window). The montage poll also backs off to 3 s and pauses while the page is hidden, so a season
  sheet building in the background no longer competes with the rest of the UI for the browser's
  per-host connections.

- **A paused Music window stops paying the 1 s display tick and the 3 s geometry walk.**
  The 1 s Music display interval skips its DOM walk while no Music window is playing
  (`MUSIC_DISPLAY_PAUSED_MS = 4000`; the first paused tick still runs and resume resets the
  cadence). The 3 s native state heartbeat (`musicNativeVideoPoll`) still sends the route state,
  but skips the forced behind/rect posts when the run is paused and its rect already landed;
  the window MutationObserver, resize and scroll paths still repost a move. Pinned by
  `t/2343-music-paused-timers.t` and `t/1606-music-native-page.t`.

- **The window is bounded in bytes and the night is logged.** The queue now stops at 30 fragments
  or 48 MB (`MUSIC_MSE_QUEUE_BYTES`), the played tail at 20 s (`MUSIC_MSE_KEEP`) and the buffered
  span at 60 s (`MUSIC_MSE_BUFFER_MAX`). A reset, a bound/drop and a stream change are logged, and a
  live run writes a `jawnos-mse:` line every 10 s to `~/.local/state/jawnos/mse.log` with the file,
  stream, buffered span, queue length/bytes and reset/drop counts; the Qt shell routes the prefix
  from the page console (`desktop/jawnos_desktop/qt_shell.py`). A night that ends in a black window
  leaves the last window on disk.

- **A source reset cannot disable the buffer prune.** The MSE overlay prunes its played tail on each
  append, but a seek or a reconnect can replace the SourceBuffer while a prune's `remove()` is in
  flight; its `updateend` never arrives, so the in-flight flag used to stay set and pruning was
  disabled for the rest of the session. The buffer then grew to the browser's media quota and the
  Qt WebEngine renderer trapped with `int3` (SIGTRAP) - the black window after a 20-30 minute watch.
  `musicVideoMseResetSource` now clears the flag with the source, the idle edge of
  `musicVideoMseFlush` prunes even when the append queue never empties, and
  `MUSIC_MSE_BUFFER_MAX` reconnects at the picture's second if the buffered span still passes its
  ceiling. A fragment the browser refuses reconnects too, instead of removing the overlay.
  The primary (AVI/MPG) path is polled on a wall clock because the overlay is its only clock: a frozen
  element fires no `timeupdate`, so `musicVideoMseStallWatch` samples it and reconnects at the
  presented second after `MUSIC_MSE_STALL_MS` of no movement (the reconnect captures that second before
  `ResetSource` resets the element).

- **A reset that is not the end of the show keeps the picture.** A reconnect (a worker
  recycle, a relay error, a stalled element) and a seek both replace the MSE while a frame is on
  screen. `musicVideoMseResetSource` now captures that frame to the overlay's `poster` (a same-origin
  canvas draw) and leaves the overlay visible until the fresh stream decodes, so the parked blank
  `#video` never shows through - the brief black flashes the buffer bound removed the crash for but
  did not hide. The poster is cleared on the first revealed frame, and a teardown never captures one,
  so a new film cannot inherit the last one. The reset is still a reset: no encoded bytes survive it,
  which is why it cannot stand in for read-ahead. The engine paces every frame to the wall clock, so a
  larger `MUSIC_MSE_KEEP` or `MUSIC_MSE_BUFFER_MAX` holds more *played* picture (memory) but creates no
  future headroom to ride out an upstream stall.

- **The stream runs a few seconds ahead, and a live effect change flushes it.** A browser-audio
  Music plan sets `readahead_ms` (5000), so the engine's wall-clock deadline starts that far in the
  past and the viewer buffers the lead; a stall upstream then drains the buffer instead of the
  picture. A live effect change (`replan`) applies the new chain in place and immediately seeks in
  place at the live second, dropping the encoder so the old effect cannot play out the lead. The
  fresh `stream` carries `flush`; the browser treats it as a seek (no sound hold) and resets its
  MSE, with the held-frame poster keeping the picture. An audio-engine run keeps `readahead_ms` at
  0, because its master clock is the sound. The lead is capped (`MAX_READAHEAD_MS`, 12 s) and is
  not re-offset on pause/resume, so the buffer cannot accumulate. A worker that reaches the end
  of the file runs the lead ahead of the browser, so it closes the loopback a few seconds early;
  the engine publishes `end_reason: "eof"` for a natural source end (and `"error"` for a fault),
  cleared by a new plan or start, and a clean finish also clears any stale `last_error` left by a
  recovered decoder restart. The route polls status over a short grace (10 ticks of 50 ms) for
  `eof`, or for a stopped run with no error as the fallback an older engine still needs, and sends
  `end`; the browser ends its source so the buffered tail plays out and the ordinary end advances
  the queue instead of reconnecting there. A relay that closes while the run still lives is still
  a fault and reconnects. A reconnect never carries the old episode's clock (2026-12-18): if the
  queue has advanced while the overlay still shows the old file (a window that was not front skipped
  its own Stop/Start), it tears the old run down and starts the new row at its own requested second
  instead of starting the new file at the old file's last second, which used to produce a 0.1 s
  fragment and skip the episode.

- **An episode can be handed to a queued program at its end.** The video engine's
  `switch` accepts `"when":"end"`, which holds the next source and cuts to it when the current program
  ends, continuing the output timeline (the browser's MSE never restarts). The muxed sound is bound at
  encoder spawn, so a truly seamless handoff uses the video-only engine-audio path; the route can place
  the next episode's extracted clips at the current episode's duration on the same jawnos-audio
  transport, so the Studio mixer plays the pair gaplessly. The client wiring for that pair (send the
  next row, advance the queue at the cut) is wired behind the opt-in Gapless episodes control: with the
  setting on and the audio engine the master, the route places A's extracted clips at 0 and B's at A's
  duration on one transport, queues `switch when:"end"`, and watches `program_generation`; the browser
  advances its queue at the cut and reads file time as the clock minus the episode start, so the MSE
  never resets. A pair that is not both extracted yet keeps the ordinary change.

## 12. The Music pedalboard, reworked

- **Geometry that resizes the picture now streams.** The fMP4 stream sink used to be bound at the *source* size,
  so any plan whose geometry changed the output size (scale, a 90/270 rotate, a size-changing crop) made
  `StreamSink::write` drop the browser client on the size change — the picture froze. `run_worker` now binds the
  sinks at `geometry.output_dimensions(source)`, mirroring the record sink (`serve.rs` `sink_dimensions` /
  `build_sinks`, with a unit test). Crop, Scale and Rotate therefore all work; a *live* plan change that alters the
  size still rebinds through Music's Apply, which restarts the run.
- **Rotate is quarter turns.** The client used to take a typed value `% 4`, so 90 became 2 turns (180°) and 45
  became 1 turn (a resize, hence the old freeze). It is now a 0/90/180/270 select that clamps to turns 0..3.
- **The timeline ops are gone from Music.** Freeze, Crossfade and Wipe are single-stream blends that need a second
  picture or a live trigger; on one Music source they degenerate (crossfade/wipe dissolve the opening frame into
  itself, freeze stutters at start). They remain Studio's, where the switcher provides two pictures.
- **New colour pedals.** The pedalboard keeps Crop/Scale/Rotate and adds Green screen, Cartoonify, Brightness and
  Contrast. Green screen and Cartoonify are new engine effects (`chroma_key` and `cartoon`, plan.rs/lib.rs): chroma
  key keys a green/blue hue to a fill colour (a single source has no second picture to composite, so the fill is a
  solid colour, not a background image); cartoon posterizes each channel and darkens Sobel edges. Brightness and
  Contrast reuse the existing effects.
- **The enhancement is a real remaster.** The presets build an ordered insert chain — `color_balance` (shadows/
  mids/highlights), `contrast`, `saturation`, `sharpen`, then `grain` and `vignette` for HD/Cinema — instead of a
  single sharpen, and the old `min(1, k*450)` cap that sent a sharpen amount of 1 is gone. The engine still cannot
  invent resolution, but it now shapes tone and detail the way a remaster does.
- **More colour pedals: Sepia, Black and white, Colourize.** Sepia (`sepia`, control `mix` 0..100) lerps toward the
  classic sepia matrix. Black and white reuses the existing `grayscale` (no new effect). Colourize (`colourize`,
  control `strength` 0..100) is a heuristic: it reads luma and tints shadows cool and highlights warm, preserving
  luma — it suggests colour on a black-and-white picture, it does not recover the original colours (that would
  need a model). They run grayscale → sepia → colourize, after the remaster and the other colour pedals. Both
  pedalboards (Music and Studio) offer them; Studio sends them as inserts in its plan.
- **The pump fallback keeps the enhancement.** When Remote picture is Engine but the engine is not running, the
  compatible pump is the fallback and the peer receiver (told `engine`) skips its CSS filter. The pump now bakes
  the client's enhancement into its own `ffmpeg` chain (`eq` contrast/saturation/brightness plus `unsharp`),
  gated on `music_video_engine_remote()` so the normal pump path (receiver filters) is unchanged.
- **Stomp-box polish.** The always-on Enhance and Wipe-edge pedals light their LED, and the fields read as compact
  pedal controls, in both racks.
- **Cartoonify is cheap enough for realtime (2026-12-02).** The effect builds one luma plane instead of eight luma
  reads per pixel and dropped its float `sqrt`, about 8× faster; Music also decodes at the `max_height` of its
  chosen quality tier when the rack has no geometry, so the effects and the RGBA pipe run at the stream size. The engine's `status.hwaccel` says which
  encoder was chosen. `docs/video-engine.md` §8 has the numbers.
- **A pedal change no longer gaps the picture (2026-12-01).** The rack and the enhancement preset ride a `replan`
  control instead of a stop/start, so the engine rebuilds the filter chain on the same decoder and encoder. The
  client always names `inserts` and `geometry`, so turning everything off clears the old chain. A change that resizes
  the output still takes the full restart, because the stream sink is bound once at its size. Engine hardware
  decode/encode and the seek-target fix are in `docs/video-engine.md` §3.2 and §8.
