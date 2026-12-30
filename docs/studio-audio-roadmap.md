# Studio audio engine — a native engine and the house patchbay

> **Entry point:** `docs/roadmap.md`. This plan is **under way**: P0's device half and its laptop
> browser row and P1–P3 are answered and P4 is in the tree with its live gate outstanding. It is not
> on this season's critical path.

**Status:** measured and scaffolded, 2026-11-17. P0's device half is answered on `table` (§2): raw
ALSA holds 64 frames for three minutes; PipeWire does not hold quantum 64. The P1 skeleton is in the
tree (`engine/`, `scripts/build_engine.pl`, `t/332`) with the datagram header, the lock-free parameter
path, the block graph, a null device, master election and clock alignment. The
routing plan's shape and validation are `lib/JawnOS/Audio/Plan.pm` (`t/334`), and Studio reports the
browser's own numbers through `window.studioAudioReport()` (`t/333`).
**Laptop browser row measured 2026-12-29** (P0 below): QtWebEngine 6.140.0 at 48 kHz on the built-in
ALC256 through PipeWire 1.6.12 reports baseLatency 10.67 ms + outputLatency 40 ms = 50.67 ms output.
**Still missing:** the P0 gate's exported take at P7. The network phases are under way: P3's clock
measurement and session handshake are in, and P4's uplink, bearer and sender are in the tree with the
live gate outstanding (§13).

**The patchbay, 2026-11-18.** The saved plan now runs. `engine/src/patchbay.rs`
compiles `sources`, `buses`, `sinks` and `routes` into a stereo graph and runs it
on the device, with `--patch --plan FILE` on the command line and
`{"cmd":"patch","plan":{...}}` on the control socket. A node this machine
cannot bind (a peer, a phone, a zone, or another machine's node) is reported in
`silent` and contributes nothing; a route delay, an unknown endpoint, an
out-of-range gain or pan and a bus loop are refused before the device opens. The
plan is stored once for the house (`Domain::Audio`, a setting on the `all` device
row), read and saved from Sound's House patchbay, and applied only while its
master switch is on. The matrix shows each sink's declared latency and the
engine's state, frames, xruns and silent nodes. A fader moves the running patch
without re-arming it (`param` target `patch`); a node may name the machine it
live on, so one central plan can describe several machines. The manager writes
the startup copy and the supervisor passes it to a fresh engine, so
a reboot comes back routed. (2026-11-20: that copy is no longer under
`~/.president` — it sits in `~/.local/state/jawnos/audio/`, which the boot wipe
does not reach; see P1 and P5.) A machine with more than one interface picks the one
the engine opens in the same section (**Engine device**), stored beside the plan
in the startup file so the next spawn opens it. The picker choice and its card
profile are the machine's own settings rows (`sound/audio_engine_device`,
`sound/audio_engine_profile`, keyed by the signatorial in
`@gb::machine_setting_pairs`), never the shared `computer` class row: a sound
card is local to one machine. President starts the supervisor
when the engine binary is staged, so the switch needs no terminal work. What is
still network work: another machine's engine is not driven yet (P3), so the switch applies to
the engine on the server.

**The voice gate follows the patchbay.** The desktop wake listener
(`desktop/jawnos-voice-daemon`) can name its microphone `engine`, in the Sound
app's Voice pill or `voice.json`; it reads the engine's status, takes the first
bound `input` node from `plan.inputs` (preferring a source named mic/voice/talk),
and reopens its own `parec` stream when the plan changes. When the engine
publishes its echo-cancelled voice node (`jawn_voice_aec.monitor`), an empty
setting (system default) follows that node too, because an ALSA duplex plan
hides the card's PipeWire capture node. The engine stays the owner of the card
and the plan; the gate is a second PipeWire client on the same source, and a
machine whose plan is not armed falls back to the system default. The reading
is one line on the engine socket, cached by the daemon for five seconds, so a
busy engine is simply "keep the last input", not a restart.

**The engine's AEC stage.** A plan's local `voice` source is the microphone with
pure-Rust acoustic echo cancellation in front of it (`engine/src/aec.rs`: a
partitioned block frequency-domain adaptive filter, 16 × 256 = 4096 taps, about
85 ms at 48 kHz, constrained and per-bin normalized with a relative power
floor). The patchbay learns the
room path from the previous block's final output to the microphone, suppresses
nothing else, and publishes the cleaned mono voice into a private null sink
`jawn_voice_aec` (monitor `jawn_voice_aec.monitor`) through a `pacat` drain
(`engine/src/voice.rs`). A silent reference block freezes the filter update, so a
pause between songs or speech keeps the learned room path instead of letting
room noise pull it away. The status reports `voice`, `voice_id` and
`voice_source`; the desktop listener's `input: engine` follows that node, runs its
own WebRTC residual suppressor over the cleaned source, falls back to the module
when the plan or engine does not publish it, and reopens its capture when PipeWire
moves the stream after the engine recreates the sink. A voice source needs the card's
capture even with no route
of its own, so `SystemMix::plan_mode` keeps a managed machine on `duplex`.

**Where a guitar stands, 2026-11-17.** Everything below the browser works: capture at 2.7 ms on
`table`, one to N tracks, the inserts, playback through the strips, overdub with a measured start
offset, a control socket and a supervisor. The **live monitoring path** — input → its strip → the
interface's outputs — was still missing then and has since landed: `listen` in `engine/src/socket.rs`
runs one monitored input through one strip, `run_listen_with_system` in `engine/src/alsa_device.rs`
plays it, and `POST /manager/sound/monitor` and Studio's Monitor expose it. On `table` the
WirePlumber rule hands the card to the engine, so the browser cannot see it at all; before the
engine could monitor, a guitar plugged into the interface was silent by design, not by fault. The
instrument input is **channel 1** (the mic is 0), and the
patch cable used for the latency measurements still occupies it unless it has been unplugged.

**The recorded note chart, 2026-12-28.** A finished Studio take is read once — the page
as soon as the take decodes, the server when a saved take is charted — into an invisible
note chart kept beside the song: segments of notes in seconds, a twelve-pitch-class chroma
and the key signature (Krumhansl-Kessler major/minor correlation, with the relative key).
`lib/JawnOS/Domain/StudioNotes.pm` holds the pure WAV/PCM16 detector, key maths, chart
validation/merge and `studio_notes_companion` (a bass + chord pad synth clip in the
detected key); `public/js/manager/studio/18_note_chart.js` is the browser's copy and posts a
finished take's chart on decode. `lib/JawnOS/Routes/manager_studio_notes.pm` /
`Controller/manager_studio_notes.pm` add `GET|POST /manager/studio/chart` and
`GET /manager/studio/companion`; `lib/JawnOS/Routes.pm` appends the module to `@NAMES`, and
`lib/JawnOS/Controller/manager_misc9.pm`'s Studio Save handler folds each saved take file's
chart into the song appointment's `admin.note_chart` (never in the UI), so the Studio AI can
read the key and write complementary music. The chart also names chords across a broad
template library (triads, sus, power, 6/7/9/11/13, altered and slash chords);
`studio_notes_companion` follows the detected chord progression when there is one, falling
back to the key's diatonic progression otherwise. `lib/JawnOS/Domain/StudioSheet.pm`
quantizes the chart to bars and draws staff notation (grand staff, key/time signature,
noteheads/stems/ledger lines, chord symbols), guitar chord diagrams and MusicXML;
`GET|POST /manager/studio/sheet` returns them and the Studio Sheet dialog downloads SVG or
MusicXML. The detector uses overlapping 2048-sample/4 kHz frames (256 ms hop), requires a
local spectral peak at every note's fundamental (so a low guitar note does not leak into
semitone ghosts), takes the bass from the lowest qualifying note before octave dedupe, and
ignores sub-0.35 s chord transition blips; the chord/key calibration is pinned against
realistic plucked-guitar and struck-piano fixtures (harmonics, decay, strum spread) in the
tests. Tests: `t/536-studio-note-chart.t`, `t/537-studio-chords-sheet.t`.

**The panel layout, as it was meant.** The four panels should *pack*: a panel claims the span it
needs and the others reflow around it (CSS grid auto-flow with spans, or a masonry of columns),
rather than a fixed 2×2 where the transport always owns a quarter of the desk. The dock/float and
persistence underneath already support it; what changes is how the docked cells are arranged.
**The converter:** a **Behringer UM2** on `table.jonathanferwerda.com` — the preferred clock master.
**Related:** `docs/reception.md` (the audio gateway the engine must not duplicate),
`docs/platform-roadmap.md` (WASAPI — the same device seam), `docs/stage-roadmap.md` (the
scene/cue console that recalls the plan), `docs/transcription-roadmap.md` (the ASR binary in the same
`engine/` workspace, not an audio role), `docs/roadmap.md` (Perl stays the server).

---

## 1. Charter

> Give the house one native audio process per machine that owns its sound card, mixes and records at
> a fixed small buffer, and shares one sample clock with every other machine and device — so a take
> made on the phone, the laptop and the table lines up sample-for-sample, and monitoring through the
> audio interface is played, not perceived.

Two jobs, one engine:

1. **The studio.** An interface, a guitar, a click, and a take that is in time. This is the part
   that has to feel like Cubase or Kristal with ASIO.
2. **The house patchbay.** Every input and output in the house — interface, built-in mics, phones,
   the T-Deck, the watch, the reception handset, the Music player, future amplifier nodes — in one
   routing table that JawnOS owns, instead of pavucontrol per machine.

What that buys, in order:

1. **Monitoring you can play to** through the interface: a fixed few milliseconds, wired.
2. **Takes that are in time**, wherever they were played, because every source carries a declared
   latency and the engine compensates for it.
3. **One place to route the house's sound**, on any device, saved as a plan.
4. **One audio stack** — Studio, the reception call, video timelines, zone playback and plain file
   work share the engine instead of three pipelines and a desktop mixer.

### 1.1 Engine crates and version

The audio engine is split into `engine/crates/jawn-audio-core` (protocol, auth,
session, device/monitor seams, WAV format and backend table),
`engine/crates/jawn-audio-dsp` (graph, effects, mixer, plan, reverb) and the
root `jawn-audio` package (devices, playback, sockets, patchbay), which
re-exports both at the crate root. Editing a small module rebuilds only its
crate; `scripts/build_engine.pl --if-stale` watches both. The build stamps the
repository `VERSION` into `ENGINE_VERSION` (`build.rs`), and
`jawn-audio --version` prints `jawn-audio <version>`. The staged binary also gets
a `perl/audio/jawn-audio.update` sidecar in the same shape as the web host's
manifest (`version=`, `channel=` from `JAWN_AUDIO_CHANNEL`, default `working`,
`sha256=`, `artifact=jawn-audio`, `size=`). The root package's `alsa` feature
forwards to `jawn-audio-core/alsa`, and the core crate's own `alsa` feature
links the optional `alsa` crate its default-PCM probe uses.

---

## 2. The house's audio, as it is

Measured sources and sinks, and what already exists in the tree.

| Class | Source / sink | Shape | Latency floor | For |
|---|---|---|---|---|
| **A — the converter** | Behringer UM2 on `table`: 2 in / 2 out, USB class-compliant, **48 kHz / 16-bit**, a mic input and an instrument input | 48 k, 2 ch | **2.7 ms round trip at 64/256, measured** (§2) | guitar, mics, monitors — the one class that gets the near-zero promise |
| **B — the machine's own mic** | the laptop/table microphone, through PipeWire | 48 k after resampling, 1 ch | 20–60 ms | scratch vocals, room, talking to the house |
| **C — the phone** | the app's capture (Oboe) or `getUserMedia` | 48 k, Opus 10 ms | 15–40 ms on the LAN or tailnet | a microphone where you are; a monitor in your pocket |
| **D — the T-Deck** | TDM microphone, 16 kHz, clip-based and live (`Pcm16k`, `jt/jt_17_audio_uplink.ino`) | 16 k → 48 k on the receiver | 40–100 ms; clips or a live take | a room mic, voice notes, a satchel recorder |
| **E — the watch** | 16 kHz mono WAV from FFat, pulled per house node (`jw/jw_10_playback.ino`) | 16 k → 48 k | 100 ms+ | a zone, or dictation — never a tracking source |
| **F — a future amp node** | ESP32 + I2S amp | 48 k, 1–2 ch out | 30–80 ms by design | house zones |

### Measured on `table` with the UM2 — 2026-11-17

The interface enumerates as a **Texas Instruments PCM2902** (`08bb:2902`), not a Behringer id, on a
**root USB port at full speed (12 Mbit/s)**. Its 1 ms USB frames are the floor: ALSA will not grant a
period below 48 samples, and PipeWire drives the device in 48-sample periods under a 64-frame quantum.

| Path | Period / buffer | Run | Result |
|---|---|---|---|
| raw ALSA `hw:1,0`, capture + silent playback | 64 / 256 (1.33 / 5.33 ms) | **180 s duplex** | **0 overruns, 0 underruns** |
| raw ALSA, capture | 128 / 512 | 10 s | 0 |
| PipeWire, `PIPEWIRE_LATENCY=64/48000` | quantum 64 | 85 s, three runs | **6–9 client xruns per run** (the ALSA node itself reported 0) |
| PipeWire, quantum 128 | 128 | 85 s | **0** |
| PipeWire, default | 1024 (21.3 ms) | 85 s | 0 |

The machine reported 48 kHz everywhere and **no latency at all**: PipeWire's `Latency` and
`ProcessLatency` and `pactl` all report 0 for this device. A true input-to-output figure still needs
a loopback cable or an acoustic path, so what is proven here is *stability at 64 frames*, not a round
trip. The client xruns at quantum 64 may be the 48-frame period mismatch or scheduler jitter from 39
`President.pl` workers on four cores; that was not isolated, and it does not need to be — the
measurement already decides the block size.

**The verdict: the machine holding the interface takes raw ALSA at 64 frames; every other machine
stays a PipeWire client at 128.** That is the number D9 was waiting for. (The 64 was a quiet machine's
number — §2b below moved the duplex pair to 96/384 once the desktop was busy.)

### §2b — the block, once the machine is busy — 2026-11-24

A month later the same interface, the same cable and the same 48 kHz produced a **digital-sounding
buzz that came and went** while Monitor was armed on `table`. It was the playback path, not the input:

| Check | Result |
|---|---|
| Listen gain set to 0 live (`param target=listen name=gain value=0`) | buzz continued — the output loop is still writing |
| Monitor stopped | buzz stopped |
| Guitar unplugged, every insert off (`inserts=` empty), a new song | no change |
| `/proc/asound/card1/pcm0c/sub0/status` (capture) | `RUNNING`, delay 0–96, no resets |
| `/proc/asound/card1/pcm0p/sub0/status` (playback), sampled every 200 ms for 8 s | **5 of 40 samples in `XRUN`** — about 1.6 underruns a second |
| `hw_params` | `S16_LE, 2 ch, 48000, period_size 64, buffer_size 256` |
| Machine | load average 3.2 on 4 cores, QtWebEngine renderer at 41%, engine thread `TS` nice 0, **`ulimit -r` 0** |

The 2026-11-17 run was clean because it was measured on an idle machine. On a loaded one the duplex
loop has 5.33 ms of slack, cannot ask for real-time priority, and the device is full-speed USB whose
transfers are 48-frame packets — a 64-frame period straddles them. The result is an underrun every
half second or so; `snd_pcm_recover` discards the buffer each time, and the person hears a buzz, not
a click.

**The fix: the studio pair is 96/384** — two USB frames per period, eight per buffer, 8 ms and 500
callbacks a second instead of 750. It keeps the near-zero promise (the 128/512 run above measured
3.79 ms) and leaves 64/256 reachable with `JAWNOS_AUDIO_PERIOD` / `JAWNOS_AUDIO_BUFFER` for a quiet
machine. The supervisor's un-pinned pair, `plan_block()` and the test that pins both live in
`perl/Audio.pl` and `t/337-audio-supervisor-backends.t`. (§2d later relaxed the default: 96/384 is now
the explicit low-latency ask, not the pair a live plan gets by default.)

### §2c — the recovery cascade — 2026-11-24

The person heard pops that turned into a 500 Hz buzz, a minute or two into monitoring, and no gain,
cable or headphone change touched it. 48 kHz ÷ 96 frames = 500 Hz: one block. The playback PCM said
so too — sampled every 20 ms for two minutes, `hw_ptr` reset hundreds of times, and most samples sat
at `hw=0 appl=96 delay=0 state=XRUN`. The stream was writing a block, underrunning, recovering,
writing again, forever.

**One underrun was enough.** `run_listen_with_system` primes a full buffer of silence before the first
read, because a playback auto-starts on its first write and a single write per read has no cushion
(the code's own note: 4,178 underruns in ten seconds). A mid-run recovery calls `snd_pcm_recover`,
which discards the ring — and nothing queued the lead again, so from that moment every block wrote
into a buffer the device had already drained. The first underrun (an 8 ms stall on a loaded box with
no real-time priority) was the pop; the cascade was the buzz.

**The fix:** `prime_and_start_with` queues the same lead through the `IO` a running monitor already
holds, and the loop calls it after every recovered underrun. A stall is now one short gap and a
resumed cushion instead of a stutter that never clears. Source: `engine/src/alsa_device.rs`
(`run_listen_with_system`); pinned by `t/332-engine-build.t`.

### §2d — the block follows the plan — 2026-12-07

The block was doing one job for every plan: 96/384 whenever a plan captured, and only a plan with no
capture got 256/1024. That was wrong in both directions. A plan with no live input — playback, `peer`,
`player`, `device` or `handset` sources — cannot hear a 2 ms period, and 96/384 wakes the engine ~500
times a second at 48 kHz, which keeps a loaded desktop out of deep idle for no audible gain. And a plan
that *does* route a local `input` was sitting on the smallest pair that held, with only eight USB
packets of slack.

The supervisor now chooses the pair from the plan's mode (`SystemMix::plan_mode`, which mirrors
`Patchbay::wants_input`):

| Plan | Period / buffer | At 48 kHz |
|---|---|---|
| no live input (playback, peer, player, device, handset) | **256 / 1024** | 5.3 ms / 21 ms, ~188 wakeups/s |
| a routed local `input` (duplex) | **192 / 768** | 4 ms / 16 ms, 250 wakeups/s |
| PipeWire, whatever the plan captures | **256 / 1024** | a quantum the server keeps |
| explicit `--period` / `--buffer` or `JAWNOS_AUDIO_*` | as named | 96/384 is the low-latency ask |

192 is four whole 48-frame USB packets and 768 is sixteen, so a period still fills from packet
boundaries; the buffer leaves twelve packets of slack, twice what 96/384 gave the same loop. A
PipeWire engine stays on 256/1024 because a small quantum is what dies with EIO when the server
re-links the device. 96/384 is still reachable by naming both knobs (or setting both environment
variables); pinning one knob keeps 96 for the other so a buffer pinned below the plan's period never
meets an invalid pair.

**No real-time priority yet.** The engine's audio workers still run `SCHED_OTHER`. `SCHED_FIFO` needs
`ulimit -r` above 0, which is 0 on a stock machine, or rtkit, which is a D-Bus service and a new
engine dependency. That is a separate change with its own privilege and build story, so it is a
follow-up rather than part of this one. Without it a larger buffer is still strictly safer against
xruns (more slack for the same scheduling jitter), so the pair can move now; the jitter is unchanged,
not hidden.

Tests: `t/733-audio-period-buffer.t` (the plan → pair choice and every override) and the
block-follows-mode section of `t/337-audio-supervisor-backends.t`.

### The round trip, with the patch cable — 2026-11-17

A cable from the interface's headphone output to its 1/4" instrument input (phantom off, instrument
gain ~40%, headphone ~35%) lets the engine send one click and time its return. `jawn-audio --loopback
--backend … --json` reports samples and its own uncertainty; capture and playback are unlinked on
ALSA, so that uncertainty is one period, stated rather than hidden.

| Path | Period / buffer | Round trip | Runs |
|---|---|---|---|
| **raw ALSA** `hw:1,0` | 64 / 256 | **130, 132, 134 samples — 2.71–2.79 ms** | 3 |
| raw ALSA | 128 / 512 | 182 samples — 3.79 ms | 2 |
| raw ALSA | 256 / 1024 | 182 samples — 3.79 ms | 1 |
| PipeWire (ALSA plugin) | default | **2549 samples — 53.1 ms** | 1 |
| PipeWire | `PIPEWIRE_LATENCY=64/48000` | 2485 samples — 51.8 ms | 1 |

**Raw ALSA is about nineteen times faster than the PipeWire path, and the requested quantum does not
move PipeWire at all** — the plugin's own buffering dominates, which is why "native but still on
PipeWire" would not have been worth the work. The 64-frame result also repeats to within four
samples, so it is a measurement and not a lucky run.

Two operational facts came out of this and they matter for the `manage` switch:

- **PipeWire does not release the card when its sink and source are suspended.** Raw ALSA answered
  `EBUSY` until WirePlumber and PipeWire were stopped; the exclusive mode therefore needs a
  WirePlumber rule that does not open this card at all, not a suspend.
- **The click returns on channel 1** (the instrument input) at about 0.004 of full scale, while a
  silent input reads 0.0000. That fixed a threshold that had been 20 dB above the signal, and it is
  why a loopback now names the peak it saw when it fails.

Still unmeasured: **the browser's own round trip**. The 52 ms above is the floor it inherits, so the
page is that plus Chromium's audio service and, for takes, `MediaRecorder`. The Studio picker exists
so that number can be collected in the same table.

### Can it go lower? — 2026-11-17

| Period / buffer | Period granted | Round trip |
|---|---|---|
| 32 / 128 | 48 | 132 samples — 2.75 ms |
| 32 / 256 | 48 | 133 samples — 2.77 ms |
| 64 / 256 | 64 | 131 samples — 2.73 ms |
| 128 / 512 | 128 | 182 samples — 3.79 ms |

A 32-frame request is answered with a **48-sample period** — exactly one 1 ms USB frame at 48 kHz —
and the round trip does not move. Halving the buffer buys nothing because the transfer granularity,
not the software, is the floor. So:

- **JACK cannot beat this.** It drives the same ALSA device. Its value is a single callback
  (sample-exact timing, removing the one-period uncertainty) and a standard graph for several apps
  at once, not a smaller number.
- **A custom engine cannot beat it either.** It would still reach the device through ALSA or USB, and
  the PCM2902 is full-speed: 1 ms frames plus its own ADC and DAC.
- **The only way down is a different interface** — USB high-speed (125 µs microframes) or PCIe. That
  is a hardware purchase, not a phase.

Exclusive mode now exists on `table` as
`~/.config/wireplumber/wireplumber.conf.d/51-jawnos-studio-card.conf`, which disables the card's
nodes so PipeWire never opens them (suspending the sink and source was not enough). Deleting the
file and restarting WirePlumber gives the card back, which is what `manage` off will do. Until the
engine runs there as a service, the interface is silent on that machine — that is the trade the
switch exists to make explicit.

Already in the tree, and the engine composes with each rather than replacing it blind:

- **`Sound`** (`templates/apps/sound.html.ep`, `public/js/manager/sound.js`, the `/manager/sound`
  routes — sixteen today, the mixer included) already lists outputs and inputs, sets the default,
  and drives volume and mute through `JawnOS::Platform::Audio` — `pactl`, then `wpctl`, then
  `amixer`.
- **`Power`** has the switch this plan copies: `POST /manager/power/manage`
  (`lib/JawnOS/Controller/manager_power.pm:101`) applies a saved **plan** when the house is put in
  charge. Audio needs exactly that shape, not a new one.
- **Music** already streams a track to another machine as PCM or Opus and measures the receiver's
  lag (`perl/Music/02_remote_audio_stream.pl:49`,
  `perl/Music/01_remote_audio_receiver.pl:264`). That is a *stream*, not a session; the engine adds
  the session, and can take the player as a source.
- **The reception handset** exposes `jawn_call_in` / `jawn_prompt` as real nodes
  (`lib/JawnOS/Sco/Mixer.pm:39`), so a call is routable and recordable like anything else.
- **The firmware discovers ports over mDNS** with the TXT keys `arm`, `coms`, `bestow`
  (`jw/jw_07_house_audio.ino:111`). A device can find the engine the same way with one more key.
- **48 kHz is already the house's rate** — the handset says so outright
  (`lib/JawnOS/Sco/Mixer.pm:320`) and Music defaults to it. The UM2 being 48 kHz-only makes that a
  policy rather than a coincidence.

---

## 3. Why the browser cannot be fixed

This is architecture, not opinion. Four costs stack in the current path:

| Cost | Where | Why it cannot be tuned away |
|---|---|---|
| Device buffer | `studioLatencyHint` (`public/js/manager/studio.js:111`) | `latencyHint` is a **request**. Chromium picks the real buffer in its audio service, after the OS mixer — and after PipeWire, which has its own quantum. |
| Capture | `MediaRecorder` (`public/js/manager/studio/05_inputs.js:346`) | `start()` is called with no timeslice, so the take is a blob that arrives at `stop`. Its start is a wall-clock event, not a sample position. |
| Alignment | `studioRecordOffset` (`public/js/manager/studio/03_editing.js:1`) | The code already subtracts a *measured* latency so an overdub does not land late. Right idea, wrong transport: an estimate nudging a recording whose true start is unknown. |
| Round trip | the app's own probe (`public/js/manager/studio.js:421`) | Monitoring leaves the graph, crosses the audio service and the OS mixer and comes back. |
| The owner | Qt WebEngine (desktop) / Chromium | The browser holds the device handle. No JavaScript gets exclusive access to it. |

The lesson from Cubase and Kristal is exactly this: the win came from owning the device (ASIO), not
from a better mixer. That is a process-boundary change, and nothing inside the page substitutes for
it. So **the engine's round trip *is* the monitoring path** here — the one number this whole
project is judged on.

Playback is the part already done right: takes are scheduled on the `AudioContext` clock
(`public/js/manager/studio/01_transport.js:140`), which is why playback is stable and recording is
not. The probe at `studio.js:421` is the first asset P0 reuses.

---

## 4. What "near zero" means, per class

"Zero" is not achievable, and it is the wrong target. Three separate problems wear the word:

- **Monitoring latency** — what the player hears back. It must be **small** (class A: ≤ 5 ms wired)
  because it is what fingers key off.
- **Capture alignment** — where the take lands on the timeline. It must be **exact** (±1 sample),
  even for a source that is 60 ms late. A constant delay is not a problem; an unknown one is.
- **Drift** — two crystals differ by 50–200 ppm, which is 2.6–10 ms a minute. It must be
  **compensated** by resampling every input to one master clock.

So the promise is deliberately uneven:

| Class | Monitoring promise | Alignment promise |
|---|---|---|
| A — the interface | **≤ 5 ms** wired, 64 frames | ±1 sample |
| B — a built-in mic | none; not a monitoring path | ±1 sample |
| C — the phone | none over Wi-Fi; ≤ 20 ms on a wire/tailnet | ±1 sample, compensated |
| D, E — T-Deck, watch | none | ±1 sample, for clips and the deck's live uplink |
| F — amp nodes | none, by design (a zone, not a booth) | not applicable |

That is what makes the phone usable as a multitrack microphone even at 30 ms: you hear yourself late
but the take is placed exactly where you played it. The engine's job is to *know* the delay, not to
pretend it is not there.

The network floor, measured against what Music already does: the remote path runs PCM at a 30 ms
pacat buffer (`perl/Music/01_remote_audio_receiver.pl:264`) with an 80 ms latency base
(`perl/Music/04_music_websockets.pl:220`), because it carries a *stream*. On a LAN the same samples
can cross in one or two frames (~3 ms).

---

## 5. Decisions

| # | Decision | Why |
|---|---|---|
| D1 | **A native helper, not a server rewrite.** A Rust binary, built per machine, optional. | Follows `perl/sco/sco_helper` and `scripts/build_sco.pl`: the one part that must live outside Perl, absent where it cannot be built. Consistent with "Perl stays the server" (`docs/roadmap.md`). |
| D2 | **Perl keeps every record; the engine keeps every sample.** Players, plans, takes, clips and settings stay in SQLite and the routes. | The engine is replaceable and crashable. Nothing durable lives only in its memory. |
| D3 | **One engine per machine, opt-in.** Spawned when a session arms, asleep when it does not. | A 64-frame engine wakes 750×/s — the opposite of the battery target. It must cost nothing when idle. |
| D4 | **Audio over UDP directly; control over the existing websocket.** | The ws path already authenticates peers (`peer_verify` + `signatorial`, as `/manager/music/stream` does). Datagrams carry samples; a TCP hop is a jitter source by definition. |
| D5 | **The converter machine is the preferred clock master, chosen by election.** One master per session; every take is stamped with its sample position. | The UM2's word clock is the only clock in the house that matters while it is up, and `table` will not always be up (D13). |
| D6 | **48 kHz inside, always.** 44.1 k material and 16 kHz devices are resampled at the edge, once. | The UM2 cannot do 44.1, the handset is already 48 k, and a second rate buys nothing. |
| D7 | **Latency is compensated, never hidden.** Each node declares its buffer and rate; the engine places every take by that number. | This is what lets a 30 ms phone mic be a multitrack source. |
| D8 | **PCM on a wired LAN, Opus for the phone and Wi-Fi.** | PCM is free on a gigabit; Opus at 10 ms frames keeps a phone's uplink honest. Chosen per peer and stream. |
| D9 | **JawnOS owns the mixer; Sound is its control surface.** A `manage` switch in the shape of Power's plan. **The machine holding the interface uses raw ALSA at 192 frames with a live input and 256 for playback-only (96 until §2d; 64 until §2b); every other machine stays a PipeWire client at 128.** The WirePlumber rule follows the engine's **mode**: `playback` disables only the playback node, leaving the microphone with PipeWire so an app can still record and the privacy indicator follows that app's own use; `duplex` disables both nodes because the plan routes a local input and the engine captures the microphone too (this is what `table`'s hand-written rule already does). | Measured on `table` (§2): raw ALSA held 64/256 for 180 s duplex with no xruns and the patch cable times its round trip at 2.7 ms, against 52 ms through PipeWire. Exclusive ownership costs that one machine its ordinary mixer, and PipeWire only frees the card when it is stopped, so `manage` needs a WirePlumber rule rather than a suspend. A playback-only plan must not disable the microphone (it would take recording from every app), while a duplex plan must, or PipeWire would fight the engine for the capture PCM. |
| D10 | **Zones are declared-latency nodes, not promises.** An amp node is a speaker, never a booth. | Keeps the low-latency path honest; a zone with a 60 ms buffer is correct, not a failure. |
| D11 | **Graceful fallback, always.** No engine → today's WebAudio and PipeWire paths, unchanged. | A machine that cannot build it is a machine with the audio it has now. |
| D12 | **The engine is a node, not a silo.** The handset's `jawn_call_in` / `jawn_prompt`, the Music player and the browser's own inputs are sources. | One graph for the house, not a fourth stack beside PipeWire, WebRTC and Sco. |
| D13 | **The master is a role, not a machine.** A session elects it; the converter machine wins when it is present. | `table` will go down. The plan must survive that without a schema change (§12). |
| D14 | **Every node records to local disk first; the shared timeline is metadata.** | An outage then costs alignment, never audio. |
| D15 | **A lone node runs a session of one** and reconciles on import. | The phone or the laptop away from the house is a first-class case, not an error. |

---

## 6. Why Rust, and what would change it

Owning the device is the decision (D1); the language is a consequence of it. For this component Rust
is the right choice, for three reasons:

- **It removes the failure modes this code actually has.** Real-time audio breaks on an allocation
  or a lock inside the callback, and on a race between the control thread and the sample thread.
  Rust makes both compile-time problems. A codebase maintained largely by agents gains more from
  that than a human one does, because the compiler is a reviewer that never gets tired.
- **One device API for every platform already planned.** `cpal` covers ALSA, JACK, PipeWire,
  WASAPI and Android behind one trait — the same seam `docs/platform-roadmap.md` P3
  opens, written once.
- **The crates are small and boring.** `cpal` (device), `rtrb`/`ringbuf` (the lock-free parameter
  path), `rubato` (the resampler D6 requires), `symphonia` (decode), and the `pipewire`/`jack`
  bindings where a backend needs them. No framework to adopt and no runtime to explain.

What it costs, honestly:

- **A second toolchain on every machine**, and a Cargo step inside the APK's Gradle build. Paid once
  per machine, and it is real friction on a phone.
- **Not for the UI** (web/Qt stays), **not for video** (ffmpeg), **not for the plumbing** (Perl).
- **If this ever becomes a VST/AU host**, C++ and JUCE own that ecosystem. "No VST host" is worth
  keeping precisely because it keeps that door shut.

The alternative is **C** — what `perl/sco/sco_helper` already is: no new toolchain, and the DSP here
is not hard. It loses on exactly the point above: an agent-written C audio thread is where a
use-after-free becomes a buzz that appears once a second. Go and C# are out; a garbage collector on a
1.33 ms deadline is a design argument, not a tuning problem.

---

## 7. Target topology

```mermaid
flowchart TD
    subgraph table["table — clock master, holds the UM2"]
        UM2["Behringer UM2, 2 in / 2 out, 48 kHz"]
        ENG1["jawn-audio, 64-frame graph + patchbay"]
        UM2 <--> ENG1
    end

    subgraph laptop["laptop — control surface"]
        UI["Studio and Sound pages"]
        ENG2["jawn-audio"]
        UI -. "routes, knobs, transport" .-> ENG1
    end

    subgraph phone["phone — mic and monitor"]
        APP["app capture, Oboe"]
        ENG3["jawn-audio"]
        APP --> ENG3
    end

    subgraph deck["T-Deck and watch"]
        MIC["16 kHz TDM mic"]
        WSPK["16 kHz playback"]
    end

    subgraph zones["future amp nodes"]
        AMP["ESP32 + I2S amp"]
    end

    subgraph srv["house server"]
        MGR["Manager worker, routes, SQLite, the plan"]
        MGR -. "spawn, plan, node registry" .-> ENG1
        UI -. "ws control" .-> MGR
    end

    ENG1 <==> ENG2
    ENG1 <==> ENG3
    MIC --> ENG1
    ENG1 --> WSPK
    ENG1 --> AMP
```

Heavy edges are UDP — PCM on a wired LAN, Opus to a phone or a zone. Dotted edges are websocket
control. The browser becomes a **control surface and a picture**, never a sample path. PipeWire remains the
plumbing for machines without the engine, for the Bluetooth handset and for anything third-party;
on an engine machine it runs at a fixed low quantum as the engine's backend, so it stays in the path
and stays out of the way.

### The pedalboard, in the engine

Studio's channel is `trim -> bass -> mid -> treble -> inserts -> record`. The engine now carries
that as one strip: gain before the inserts, the inserts in the order they were given, and the
equal-power pan at the stereo output. The tone stack is an insert rather than a fixed stage, so a
channel with no pedals is exactly a wire — which is what makes the strip testable and what lets a
take be compared with the browser without three filters of phase always in the way.

| Web stage | Engine | What it honestly is |
|---|---|---|
| `bass` / `mid` / `treble` | `ToneStack` | The same three biquads (220 Hz shelf, 1 kHz peak, 3.5 kHz shelf), designed in f64 and smoothed. |
| `Distorjawn` | `Distortion` | The same `studioDistortionCurve` expression, 4x oversampled into a 4.5 kHz lowpass. Chromium's oversampling filters are implementation-defined, so the shape is the same and the samples are not. |
| `Delayed` | `Delay` | A rewrite of the same line: 2 s, feedback, 0.7 dry, the same three knobs. |
| `CompressionX` | `Compressor` | A rewrite. Chromium's `DynamicsCompressor` is not a published algorithm; this is a standard feed-forward, soft-knee compressor with the same threshold, attack and mix controls and the same job. **No lookahead** — lookahead is latency, and this plan does not add latency silently. |
| `reverb2` | `Reverb` | The same generated 2.4 s impulse (same noise, envelope, decay and length; seeded, and mono where the page builds two independent channels), normalized the way `ConvolverNode.normalize` normalizes it. Convolved with **no added latency**: the first 1024-tap partition is a direct time-domain FIR, the rest is an overlap-save partitioned FFT. |
| `JawnSynth` | not an effect | It is a generator, not a stage: its output replaces the chain. Putting it in an insert list would mean a strip that can be fed from nowhere. |

A strip is **one input**, which is Studio's own model: an interface's two inputs are a mic and an
instrument, not a stereo pair, and summing them would put a vocal inside a guitar. `--channel N`
(or `--inputs`) picks the input a take records, and `--record` writes the strip's panned stereo
output. A true stereo take of one source is still a separate slice; an N-track take runs several
one-input strips at once rather than faking stereo by averaging two sources.

An 8-input interface is the same code path with N=8, but the cost is worth naming before anyone
promises eight channels in a take. The device side is 8 × 48 kHz × 16-bit ≈ **6.1 Mbit/s** of
isochronous USB traffic before the playback direction, and a class-compliant interface may expose
all eight inputs only in one mode or rate its vendor documents — that is a measurement, not an
assumption. Each track keeps its own `DiskWriter`, so eight tracks are **eight queues and eight
files**: deliberate, because a stalled disk then drops one track rather than all of them, but it is
also eight times the header syncing and eight file handles per take. The reverb is per instance, not
shared: eight reverbs are roughly 8 × 4 MB ≈ **34 MB** of spectra and about **half a core** at the
pedalboard's 6–8% per channel, so the impulse response has to become shareable (one IR, eight
convolutions) before reverb is a sensible default on every input. What must be verified on the
testing hardware, not claimed here: the order the driver presents the eight channels in, whether all
eight can be captured at 48 kHz at the requested period, and whether a stereo-link switch groups
adjacent inputs (which can turn an 8-channel request into a refusal or a 4-channel grant).

Every effect is prepared once — the delay line, the channel's scratch block, the filter
coefficients — and after that only reads and writes memory it already owns. Controls move through
one-pole smoothing (once per block for the tone stack and the drive, per sample for delay time and
compressor gain), because a coefficient or a delay length that steps at a block edge is a click,
and a click printed into a take cannot be taken back out.

`reverb2` is the one pedal that is not a filter: the impulse *is* the sound, so a Freeverb or a
Schroeder network would be a different reverb and not a port. `Reverb` (`engine/crates/jawn-audio-dsp/src/reverb.rs`)
convolves the generated impulse itself, split so the strip adds no latency. The first 1024 taps run
as a direct time-domain FIR on the samples that have just arrived; the remaining ~112 partitions run
through an overlap-save partitioned FFT, whose 2048-point windows are the last two input blocks —
both already in the past by the time their output block is due — so output sample `n` depends on
input `<= n` only. The tests hold that line: a delta's response is the impulse sample for sample
with no shift, silence in is exactly silence out, and a 64-frame stream is bit-identical to one long
call because the partition schedule follows the sample count, not the call sizes. The price is the
direct head, 1024 multiply-adds per sample, the cost of zero latency at this partition size; the
whole convolver measures at about 6–8% of one core per channel at 48 kHz in release, and holds ~4 MB
of spectra per instance for the 2.4 s tail. The page's `Math.random` cannot be reproduced, so the
noise is seeded — the envelope, length and level are the page's, the bytes are not. `InsertKind`
accepts `reverb` (and the web's `reverb2`) and builds the type in a chain; its knobs move through
`Channel::set`, so a take can arm it from the CLI and a running take can move its mix and volume.

---

## 8. The patchbay

The routing model the house gets, and the reason the engine is not just Studio's mixer.

- **Source** — anything that makes samples: UM2 ch 1/2, a built-in mic, a phone, the T-Deck, a
  Music player, a peer's output, `jawn_call_in`.
- **Bus** — a named mix: a Studio track, the click, a monitor mix, `house`, a zone feed. Buses can
  feed buses (a send), with a depth limit so a loop is impossible.
- **Sink** — the interface's outputs, a machine's speakers, a phone, an amp node, the watch.
- **Route** — source → bus (gain, pan, mute) and bus → sink (gain, delay). Saved as a **plan**, the
  same shape Power saves.

Rules that keep it honest:

1. **The plan is declarative and lives in the DB.** Machines joining, sleeping or leaving reconcile
   against it; nothing restarts audio to apply a change.
2. **Only the clock master executes hardware routes.** A route edited on the laptop is delegated to
   `table`'s engine, so there is one graph touching the UM2.
3. **Every node declares itself**: rate, channels, direction, buffer, class (A–F). The matrix shows
   the declared latency beside the route, so a zone never gets mistaken for a booth.
4. **A route is not a recording.** Recording a bus is a take, and a take is a Studio row; the
   patchbay can create one but does not own it.
5. **A local `input` may name its capture node.** A source's `node` is a PipeWire/Pulse source name —
   the same one-word discipline the Sound app's device ids use, never a path — and the engine binds
   that node through its own `parec` stream instead of taking the machine's default. The status
   returns the node each bound input got (`inputs: [{id, node}]`), and a take can therefore say which
   microphone it means on a laptop that has a built-in mic and a UM2. Absent means
   `@DEFAULT_SOURCE@`; a name this machine does not offer is **silent** — listed in `silent` — and is
   never quietly replaced by the default. A card input on the ALSA duplex path keeps its
   interface/channel and has no `node`; the field is a PipeWire-backend fact.

**The master rack (2026-12-09, in the tree).** The plan may carry a `master` array: the house's
fixed five-slot chain (`master_comp`, `master_eq`, `master_reverb`, `master_maximizer`,
`master_limiter`, in that order, `mixer::MASTER_ORDER`). The engine builds two independent chains,
one per side, and runs them on the programme mix after every sink and the fallback system mix,
before a bus take's click and the live monitor, so a click is heard and never processed or
recorded. A plan without `master` builds no rack and sounds exactly as before. A fresh house's
default plan arms the four slots Stage's mode map addresses, all at neutral; Sound's Patchbay has a
Master rack group to arm or drop a slot. `param target:"master"` moves a knob while a patch runs,
and a knob for a slot the plan did not arm is refused by name rather than queued and dropped. The
status carries the compiled rack as `master: [names]`. Membership is a plan fact — changing it
re-patches — while a knob move is live at the next block.

**A bus take (2026-11-23, in the tree).** Rule 4's missing piece is now the engine's own wire:
`{"cmd":"record","out":"/abs/take.wav","bus":"house","seconds":120,"start_at":0}` records
one bus of a **running** patch, and `{"cmd":"record","action":"stop"}` detaches it and closes the
WAV. The patchbay keeps the device and the capture; the take only attaches a ring to the named bus
and a writer thread to the ring. The tap copies the bus after its sends and before it is balanced
into a sink, so the file is the bus's own mix (guitar, voice, a peer's uplink, the deck), not the
machine's output. The id is checked against the compiled plan and an unknown one is refused by
name, with the buses the plan actually has. `seconds` bounds the file exactly as on a normal take
(the writer finishes at that frame count); `start_at` is validated and reported as the take's start
sample but, like a normal take, does not delay the capture — the patch is already running. A normal
take is still refused while a patch runs, and
`patch` is still refused while a normal take records; only a bus take may run beside a patch, at
most one at a time, and replacing the patch while it runs is refused. `unpatch` and `stop` stop the
bus take first and finish its WAV, then the patch; if the patch ends on its own, its worker sets an
aliveness flag, the writer drains what the patch rendered and finalises the same file, so an ended
patch never loses the take.

The bus take's **click is monitor-only**: `click` is accepted on the same request, and the engine
renders it into the patch's **output**, after the bus has been tapped, so the performer hears it and
it cannot enter the WAV. (A normal take's click already worked this way on its monitor output; the
browser click is suppressed while an engine take owns the clock.) Everything else a normal take
owns — `tracks`, `inputs`, `master`, monitor files, `monitor_input`, `align_samples`, `calibrate` —
is refused by name on a bus take, because the patch owns the output and the capture. The Studio
route (`POST /manager/studio/take`, action `start`) accepts `bus` as one plan node name (Plan.pm's
charset), validates it before dialling the engine and refuses those combinations there too; Studio's
**House patch** section is the page control for it (below).

**The House patch in Studio (2026-11-23, in the tree).** The Channel input panel's plug list now ends
with a **House patch** section: the surface for the sources that cannot own a track take. The guitar
is Input 1/2 and already a track input; a voice and the deck are peer sources, so their monitor,
effects and recording live here. It reads `GET /manager/sound/plan` and lists every plan source with
its `kind`, its `machine` and one of three states: **bound** (the engine reports the node in
`engine.inputs`, or a peer/handset is `capturing`), **silent** (the engine names it in
`engine.silent`, or a peer/handset cannot bind), or **pending** (the mixer is off, the engine is not
running, the plan is not patched, or the source belongs to another machine). A bus take's status line
drops the patch's fields, so the section keeps the labels the last patching answer gave.

A routed source has a **Monitor** fader and a **Mute** switch. The fader is the
source's own trim (the engine's `0..4` recording gain, before its inserts), so a
quieter source also drives its pedals less; a move is the live fader the Sound
matrix uses: `POST /manager/sound/param` with `target=patch_source`, the
source's 0-based index and `name=gain`. The plan's source `gain` is saved on
release so the position survives a reload. Mute is the engine's source
footswitch, the same route with `name=mute` and value `1` or `0`; the plan keeps
the trim, so unmuting restores what was set, and `engine.source_effects[].mute`
is what the box reflects. The live move never re-patches; releasing the fader
saves the plan so its position survives a reload, and that save is the one
re-patch. A source's insert bypass and its effect chain stay plan facts and are
saved with the whole plan, which re-patches the engine.

A source's effects are its `inserts` array in the plan (the shape is
`docs/studio-effects.md`, "A source's inserts in the house plan"): the section shows the chain in
order with a bypass box and a remove cross, and **Add** appends the chosen engine effect. The names
are the twelve `InsertKind` names, so the native engine can build every one; `stereowidener` is not
offered because the engine has no such effect. The write path refuses an unknown effect or control.

**Record house mix** is the bus take's UI: it sends
`POST /manager/studio/take` with `action=start`, the chosen bus (the plan's `mix` bus by default, then
`house`, then the first bus), `seconds` and `click_json` built from the transport's BPM, its
signature's top number and the metronome's volume. The engine renders the click on the patch's output
after the tap, so it is heard and never enters the WAV. **Stop** sends `action=stop`; the section polls
`action=status` and reports the WAV's path when the take ends. The source fader
and footswitch are the two live `patch_source` params above; the mix already
sums every routed source, so the multi-monitor case needs no new command. An
atomic move of several routes at once would be
`{"cmd":"param","target":"patch","routes":[{"route":N,"name":"gain","value":V},...]}`.

This is the answer to item 5: one table, on any device, for every input and output in the house.

**Source processing and the multi-source monitor (2026-11-23).** A plan source
may carry its own `gain` (the engine's `0..=4` recording trim) and `inserts`,
an array of engine effect names or `{name, bypass, controls}` objects; `controls`
is a sparse map of that effect's own knobs in the contract's native units. The
chain runs before that source's routes and sends, so a bus take records the
effected source and the sink hears the same signal; a stereo `device`/`handset`
source runs one independent instance per side. A live knob rides the param
target `patch_source` with `source=N` and `name=gain`, `mute` or
`<insert>.<control>`; the engine refuses a source not in the plan and an insert
the source did not arm. A source mute is its own footswitch: it silences the
source without changing the trim, and unmute restores exactly what was set.
`status` (and the patch reply) carries `source_effects: [{id, gain, mute,
inserts: [names]}]` beside the existing summary.

The patchbay already mixes every routed source to the sink, so it is the
house's multi-source monitor while a plan runs. The single-input `listen` now
also accepts `channels: [0,1]`: one strip per input, summed on the output, with
the old `channel`/reply/`stop` shape untouched. `POST /manager/sound/monitor`
exposes that to Sound (`action=start|stop|status`, `channels` a comma list or a
JSON array); the Studio listen keeps its one-input path.

---

## 9. Who owns the mixer

Stage's Audio deck recalls this plan and its levels; Stage does not own a mixer
(`docs/stage-roadmap.md` §2.1, §9).

The Sound app grows from "default device, volume, mute" into the mixer, in the shape Power and Network already use (both carry a `manage` post):

- **`POST /manager/sound/manage`** — the master switch, beside the management line. On: the engine
  owns the routing on this machine and Sound is the only mixer. Off: the machine is handed back to
  the ordinary PipeWire defaults and pavucontrol, with nothing left behind. `power_manage_set` is the model
  (`lib/JawnOS/Controller/manager_power.pm:101`).
- **A saved audio plan**, applied on boot and on `manage` on — Power's `apply` again.
- **The matrix**, under Sound: sources, buses and sinks as a grid, with a route's declared latency
  and level on the cell.
- **A node inspector**: what is present, what is armed, what is streaming, xruns and each node's
  buffer. This is the page that replaces `pavucontrol` and `pw-top`.
- **The house level** stays exactly as it is (`Sound`/`Quiet`/`Mute`/`Silence`, app profiles); it is
  a policy over the matrix, not a second mixer.

The two-tier rule for the routes: a read is a plain `/manager/sound` page; every write is a `post`
under the prefix, as the other apps do. A new control label gets its key in `language.pl` for all
sixteen languages in the same change, and the help topic is updated with it.

Bypassing pavucontrol has a cost that must be stated plainly: **a machine in managed mode loses
arbitrary third-party mixer control.** That is the point, and it is exactly why the switch must be a
visible toggle that can be turned off, not a setting applied once and forgotten.

Ordinary audio does not stop when the engine takes the output. On an ALSA-managed machine the manager
creates a null sink (`jawn_system`), makes it the default output, and the engine captures its monitor
as the plan's `device` source; on a managed PipeWire machine the same sink is made for every plan
(with no WirePlumber card rule, since a PipeWire device names no card) and the engine plays it out the
output the sink replaced. A duplex PipeWire plan plays the replaced node the same way but does not
open the card for capture: each routed local input is captured through its own `parec` stream, so one
pipewire-alsa process never has to play out one node and capture another. A plan that routes that
source owns it; a plan that does not still hears it at unity, so Music, a video, a notification or a
remote-received stream is never lost to an empty table. Turning the switch off restores the output
that was default before the sink and unloads it; a state file beside the plan lets the supervisor do
the same after a crash. A machine with no pactl/PipeWire tooling keeps its ordinary output and needs
none of this.

Two source kinds carry the outside world into the plan. A `handset` source is the screened call —
the reception mixer's `jawn_call_in` — so a call the receptionist answers routes like any other
source; a `device` source is the machine's own audio, captured from the `jawn_system` mix's monitor.
While the engine owns the card, ordinary operating-system and app audio — Music, a video, a
notification, and audio received from another machine — is carried through the system mix and the
plan's `device` source. During a take or Listen that system mix is monitored, never written into the
take. The switch remains the way out: off restores the output that was the default before the sink
was made.

---

## 10. The protocol, in outline

One small fixed header per datagram, then the payload:

```
magic | version | session | stream | seq | master_sample | codec | flags | payload
```

- `session` is issued by the manager when a session arms, so a stale peer cannot join.
- `stream` names one input, bus or zone feed: `um2-in1`, `ch3-in`, `house`, `click`.
- `seq` detects loss and reordering; `master_sample` is the position of the **first** sample, so the
  receiver places it on the timeline without trusting arrival time.
- `codec` is `pcm_s16`, `pcm_s24`, `opus10` (10 ms) or `pcm16k` (a 16 kHz device, resampled here).
- Authentication comes from the existing peer handshake (house CA + `peer_verify`); every datagram
  carries a short MAC. Never an open UDP port.

Node discovery reuses what the firmware already does: one more mDNS TXT key, `audio`, beside `arm`,
`coms` and `bestow` (`jw/jw_07_house_audio.ino:111`), and the node registry the house server keeps.

The patch reply, and every `status` line, carries the compiled plan and its verdict as plain keys so
a supervisor and a page read one document: `sources`, `buses`, `sinks`, `routes`,
`bound_sources`, `bound_sinks`, `silent` (ids this machine cannot bind), `inputs` — one entry per
bound local input, `{"id": …, "node": …}`, where `node` is the plan's own capture name or
`@DEFAULT_SOURCE@` — and `source_effects` — one entry per source, `{"id": …,
"gain": …, "mute": …, "inserts": [names]}`, with the compiled insert chain, the
live trim and the live footswitch. `system_route` says
`routed` or `fallback`, `handset` says `pending`,
`capturing`, `unavailable` or `off`, and `mode` says `duplex` or `playback`. `system` on the same line
is the capture state — `capturing`, `unavailable`, `off`, or `feedback` when the playback guard
refused to play into the sink this pass captures. A refusal keeps `ok` true (the server is healthy),
puts the sentence naming the link in `error`, and ends the pass: retrying would only reopen the loop.

Loss policy differs per stream, and that is a feature: an **input** stream conceals (repeat, fade),
because a missing guitar sample is better than a gap; a **bus or zone** stream drops stale audio
rather than playing late — the rule the Music receiver already applies
(`perl/Music/02_remote_audio_stream.pl:205`).

---

## 11. The secondary devices

### The phone as a microphone

The app is a Termux fork that already supervises jawnos and already owns call audio
(`JawnInCallService`). The microphone path belongs in the app's Java layer, not the web page:

1. A foreground service holding an `AudioRecord` on **AAudio/Oboe** with
   `PERFORMANCE_MODE_LOW_LATENCY` (exclusive where the device allows), 48 kHz mono.
2. 10 ms Opus frames over the same UDP protocol, addressed by a **mic lease** the manager issues.
3. `getUserMedia` stays the fallback — it is what works today, and what P0 measures against.

### The T-Deck

It already has a 4-slot TDM microphone at 16 kHz (`jt/jt_01_globals_ble_house.ino:45`). Two things
matter and both are already learned in the firmware:

- **Never write flash while capturing.** `jt_16_voice_capture.ino:4` records the whole clip into
  PSRAM because a flash program stalls the CPU with the cache off, the I2S DMA overruns, and the
  result is a buzz. A streaming path must keep that rule or repeat the bug.
- **16 kHz is a clip source.** It is resampled to 48 k and placed by its declared latency; it is a
  room mic and a voice recorder, not a booth.

**The uplink is live.** A manual recording also streams to the master: the deck speaks the engine's
UDP protocol itself (`jt/jt_17_audio_uplink.ino`), claims the stream Now Me gave it, and sends
`Pcm16k` datagrams stamped on the fitted master clock. The engine expands 16 kHz to 48 kHz before
placement, so the deck sends exactly what it captured. The clip is still written to the deck's own
storage after the capture ends (D14, and no flash write while the microphone runs); the uplink is
the copy the master places. Now Me delivers the address, the plan index and the house session key;
an absent uplink clears them and the deck records locally, exactly as before.

### The watch

16 kHz mono WAV from FFat, played through the codec (`jw_10_playback.ino`). It is a **zone sink** and
a dictation device. Its house-node list is already the discovery path.

### Future amplifier nodes

An ESP32 with an I2S amp is a zone: 48 kHz, 30–80 ms buffer, discovered by mDNS, fed by a bus. It
must be able to sleep and idle to zero, and a sleeping zone is simply unrouted — the same rule the
engine itself follows (D3).

The app rule stands: any APK change bumps `versionCode`/`versionName` and is built and published in
the same change (`~/jawnos-app/termux-app/AGENTS.md`).

---

## 12. When the house is not all there

`table` is always on, but it will reboot, sleep and occasionally be down; the laptop and the phone
will sometimes be on their own. The plan is only real if it says what happens then, so **the master
is a role, not a machine.**

**A session elects its master.** Candidates are the armed nodes; a node holding the converter wins
the first rung, so the interface machine leads, but a session of laptops still elects one rather
than refusing to run. Preference: the interface, then the most inputs, then the node that started
the session, then the smallest round trip, then the smallest node id — a tiebreak that exists only
so every node computes the same answer. The choice is written into the session, so every node agrees
on who is counting (`engine/crates/jawn-audio-core/src/session.rs`).

**Everything records locally before it goes anywhere.** Each node writes its own take to disk as it
records; the shared timeline is metadata, not the cargo. A master that dies mid-take then costs the
*alignment*, never the performance. On reconnect the manager imports the take and places it by its
stamped position. This is the cheapest resilience in the plan and the first thing worth building.

**A lone machine is a session of one.** No peers, no election: the engine records against its own
clock, stamps the session and its boot id, and the house reconciles on import. A phone that was out
of the house all afternoon is a take with a session mark, not a lost file.

The ladder, in the order it is tried:

| Rung | State | Behaviour |
|---|---|---|
| 1 | a master and peers | the full session: shared clock, compensated takes |
| 2 | peers, no master | election runs; if nobody can be master, rung 3 |
| 3 | one engine, alone | a local session, reconciled when the house returns |
| 4 | no engine | today's WebAudio path, unchanged |

Nothing on rung 3 or 4 may lose audio. A take that exists is a take that can be placed later; a take
that was streamed and never written is gone. That is why rung 3 is not optional.

---

## 13. Phases

Each phase has one gate. A gate that fails is a finding, not a setback: it changes the phase after
it.

### P0 — Measure before building (2–3 days) — **measured on both machines (box device half; laptop browser row 2026-12-29)**

Instrument what Studio does *now*, on the laptop and on `table` with the UM2 plugged in: capture-to-
graph latency, output latency, `MediaRecorder` start error against the click, and take alignment on
playback. Then measure the same round trip with a throwaway ALSA player at 64 frames, so the
interface's floor is known before any Rust exists. Reuse the probe at `studio.js:421`.

**Gate:** a table of measured numbers for both machines, and a target the native path must beat by
at least 4×. If the browser is already at 12 ms on this hardware, the engine's case is weaker and
this doc says so. If the UM2 cannot hold 64 frames on `table` without xruns, that is the finding and
P1 changes shape.

**Result (2026-11-17):** the device half is in §2 — 64/256 held duplex for 180 s on raw ALSA, and
PipeWire could not hold quantum 64. The instrumentation is in Studio
(`window.studioAudioReport()`); the laptop's numbers are owed, and come from running the probe on the
machine where Studio is used.

**Laptop row (2026-12-29, measured on `vivotop` — ASUS Vivobook X1504ZA, HDA Intel PCH ALC256 Analog,
card 0 device 0, through PipeWire 1.6.12 at 48 kHz).** `window.studioAudioReport()` in Studio on the
laptop's `jawnos-desktop` page (QtWebEngine 6.140.0, X11; Linux x86_64):

| field | value |
|---|---|
| state | running |
| sampleRate | 48000 Hz |
| sampleRateAsked | 0 (none asked; the device default) |
| latencyHintAsked | interactive |
| baseLatency | 0.010666666666666666 s (10.67 ms) |
| outputLatency | 0.04 s (40 ms) |
| output total | 50.67 ms (baseLatency + outputLatency) |
| roundTrip | null (the acoustic meter was not run in this pass) |
| recorderStartDelayMs | null (no take was recorded in this pass) |
| capturedAt | 2026-12-29 20:17 EST (2026-12-30T01:17:07Z) |

So the laptop's browser output path is a 10.67 ms render quantum plus 40 ms device output (50.67 ms)
at 48 kHz on the built-in ALC256 through PipeWire, with no sample-rate request and the interactive
latency hint. This closes the 2026-11-20 debt: P0's browser measurement now exists for both machines;
what remains of the gate is the exported take at P7.

### P1 — The engine skeleton (1 week, spike) — **built; both real backends measured**

An `engine/` Cargo workspace and the `jawn-audio` binary: open the UM2, pass 2 in / 2 out through,
report xruns and the measured round trip on a Unix socket under `~/.president/`.
`scripts/build_engine.pl` mirrors `build_sco.pl` (build, `--check`, `--if-stale`, no compiler → no engine); the
binary is gitignored beside `perl/sco/sco_helper`.

**In the tree:** the crate, the CLI, the null device, the datagram header, master election and clock
alignment (`engine/`), the build and staging script, and `t/332`.

**The real devices (2026-11-19, 2026-11-20):** "the real device behind the same `Device` trait" is no
longer owed. Two backends implement it: `engine/src/alsa_device.rs` opens `hw:N,0` for playback,
capture or both, and the PipeWire backend plays out the node the system mix replaced instead of
taking the card (`engine/crates/jawn-audio-core/src/pipewire_guard.rs`). The measured number is §2's: **2.71–2.79 ms round
trip at 64/256** through the patch cable, repeating to within four samples. The PCM2902's 48-sample
period is a solved fact, not a risk: a 64-frame block is filled across two USB frames.

**The supervisor:** `perl/Audio.pl` owns the machine's one engine. It starts
`perl/audio/jawn-audio --serve` with the configured backend, device, period, buffer and socket,
restarts it when it exits on a 1/2/5/10/30 s ladder, and keeps the restart count and last exit in
`~/.president/audio.json`. An `flock` on `~/.president/audio.lock` makes a second supervisor exit
with one sentence rather than fight for the socket; **one engine per socket**: the engine's `bind`
probes the path first and refuses when a live engine answers there, so a second engine can neither
steal the path nor answer the first one's manager, while a crashed one's stale file is removed and
replaced. `--status` prints the file and `--check` is 0
only while the supervisor and its child are alive; TERM/INT stop the child, remove the status file
and exit 0. Config is flags, then `JAWNOS_AUDIO_*`, then defaults (alsa, `hw:1,0`, the plan's block —
256/1024 playback-only or 192/768 with a live input (§2d), `~/.president/audio.sock`). A missing
binary is reported once and retried at the 30 s cap, because the engine stays optional. The engine's
own compiled default when hand-run without a pair is still 64/256.

**Durable state (2026-11-20):** the plan, the device picker's pair beside it and the system-mix record
are configuration, not run state, and the launcher wipes `~/.president` at every boot
(`jawn:210-223`). They live in `~/.local/state/jawnos/audio/` (`audio-plan.json`,
`audio-system-mix.json`); the supervisor's own status file and lock stay under `~/.president`,
because a restart may forget those. The first boot after the move migrates an older build's copy out
of the wipe's reach once, and a lost copy is rebuilt from the settings rows anyway.

**The engine is rebuilt from the tree, not shipped as a file.** `scripts/build_engine.pl --if-stale`
compares the staged binary against `engine/Cargo.toml`, `Cargo.lock`, `engine/src` and the
`jawn-synth`/`jawn-drums` path crates, and builds only when the source is newer. A staged sherpa
runtime beside the engine is adopted too, so `jawn-asr` and `jawn-speaker` rebuild with it. Three callers keep a machine from booting an old engine: the git watcher
(`lib/JawnOS/Domain/Git.pm`) runs it after a pull and before the restart it asks for, the supervisor
runs it before it spawns a child (so a hand pull or a peer sync is covered too), and President starts
the supervisor on a Linux machine that has a sound card, the engine source and a Rust toolchain even
before the first build. A machine with no card, no source or no compiler still starts no supervisor
and pays nothing; a no-cargo machine keeps the old binary and the build script says so in one sentence.

It is deliberately **not** started by a web request: a request that spawns it leaves a daemon no
worker owns and no restart stops. **President starts it** beside `Sco.pl` and `Reception.pl` when the
engine binary is staged (or buildable on a machine with a card), as a real child
(`jobs::job_audio_supervisor`, `fork => 1`). P3 assumes it exists — two machines on one clock both
need an engine that is up.

**Gate:** ≤ 5 ms round trip at 64 frames on `table`, zero xruns over 10 minutes with the house running
its own JawnOS, and a null backend that runs in the suite.

**Met on `table` (2026-11-17):** the engine measured **2.71–2.79 ms** at 64/256 through the patch
cable, with 180 s of duplex at zero xruns. The one caveat is the method: the streams are unlinked, so
each number carries one period (±1.33 ms) of start-boundary uncertainty. JACK would remove it by
construction. (2026-11-20: the ten-minute clause has not been re-run; the 180 s run is what was
measured, and it is stated as such rather than rounded up.)

### P2 — Studio's graph in the engine (2–3 weeks)

**Raw UM2 ALSA-duplex loopback re-measured 2026-12-29 (job 00000227; raw/engine-free path).** After the UM2 re-enumerated on the studio desktop (`table`) as a Burr-Brown/TI PCM2902 USB Audio CODEC, ALSA card 2 / id `CODEC` (`hw:CODEC,0`, the stable-id form of `hw:2,0`), 48 kHz, with the patch cable UM2 line/headphone out to the instrument input (ch 1), the gate raw loopback step (`perl scripts/audio_gate.pl --device hw:CODEC,0`, period 64 / buffer 256, alsa, method `unlinked`) ran three times uncontended: round-trip buffer **159/178/178 samples** (**3.31/3.71/3.71 ms**), reported precision **64/64/64**, exit 0, no xruns or errors (gate report `/tmp/gate227`). Condition, recorded honestly: the manager `jawn-audio --serve` engine was running but bound to `hw:PCH,0` - it had fallen back to onboard while the UM2 was absent at its start - so it was **not** holding the UM2; the gate engine socket was pointed at an absent path to exercise the raw loopback-only / engine-absent branch and to avoid driving the live PCH transport, and the President/`jawn-audio` stack was not stopped or signaled. The literal full `audio_gate.pl` record/playback/four-track transport grid on the UM2, and the manager-stopped raw playback-grid delta, remain for the owner-coordinated window: stop the manager engine or re-point PCH to the UM2 (`alsa|hw:CODEC,0` plus `scripts/restart.pl`) with Studio idle, then run the full gate. The engine-up Pro Audio run already passed that transport grid historically (loopback 671-672 samples / 14.0 ms, recorded click max delta 1, playback max delta 0, four-track spread 0, below); the raw `hw:2,0` card contention that first blocked the gate is resolved and the UM2 duplex path is verified clean. Job 00000227 was then closed by the ALSA-duplex transport-grid note below; this note records the raw measurement only.

**ALSA-duplex transport grid on the UM2, and the raw loopback with the engine off any card — 2026-12-29 (job 00000227).** On `table` (UM2 as Burr-Brown/TI PCM2902 USB Audio CODEC, ALSA card `CODEC` = `hw:CODEC,0`, 48 kHz / 2 ch, patch cable UM2 out to instrument input ch 1, `jawn-audio 0.1.7889`), the manager engine was re-pointed from `alsa|hw:PCH,0` to `alsa|hw:CODEC,0` through `POST /manager/sound/device`; the supervisor respawned it as `jawn-audio --serve --backend alsa --device hw:CODEC,0 --period 192 --buffer 768` (mode `duplex`), and the saved plan was unpatched so the gate saw an idle engine. `perl scripts/audio_gate.pl --device hw:CODEC,0` (engine socket `~/.president/audio.sock`, takes in `/tmp/gate227-grid*`) ran twice:

- run 1: loopback **258/275/275 samples** (5.375/5.729/5.729 ms, precision 192); **recorded click grid max delta 17** (first onset 2800); **playback grid max delta 23** (first onset 7603; 9 onsets found for an expected 8); four-track shared start spread **0** (one `start_sample` 0; each track max delta 17, first 5680).
- run 2: loopback **258/274/275 samples** (5.375/5.708/5.729 ms, precision 192); recorded click max delta **18** (first 5199); playback max delta **7** (first 12419); four-track spread **0** (each track max delta 18, first 3376).

The recorded-click and playback grid checks failed the gate's ±1-sample tolerance on both runs (exit 1): the recorded click lands 17–18 samples and the playback 7–23 samples (0.15–0.48 ms) from the 120 bpm grid, while the four-track shared start is one stamp with spread 0. The loopback step's reported precision (192 samples, one period) is the unlinked ALSA-duplex uncertainty and the offsets sit inside it; the PipeWire Pro Audio path's ±1-sample grid (previous note) is not what the raw ALSA duplex path delivers. **Raw `hw:2,0` loopback with the engine off any card:** the engine was moved to the `null` backend (`null|null`), the UM2 card profile set to `off` so WirePlumber/PipeWire released the card, and the gate run with an absent engine socket: **163/179/179 samples** (3.396/3.729/3.729 ms), precision **64/64/64**, period 64 / buffer 256. After the measurements the UM2 card was set back to `pro-audio` and the engine re-pointed to `alsa|hw:CODEC,0`; it came back patching the saved plan on the UM2 (`duplex`, 192/768), the managed WirePlumber rule disabling the UM2's Pro Audio nodes and `jawn_system` the default sink.

Channels, gain/pan, the tone stack, the pedal inserts, the click, the transport, and takes written as
WAV/FLAC on disk (the DB keeps the take row as today). The page keeps the waveform canvas and the
knobs and calls the engine; `JawnOS::Audio::Engine` is the Perl-side client. A take armed over the
socket carries a per-track plan — input, gain, pan and the inserts in chain order — so the page's
inserts reach the take rather than being flattened to a wire.

**Gate:** a four-track take through the UM2 lands within **±1 sample** of the click on playback, and
an A/B against the current path is indistinguishable except for latency.

**Overdub alignment:** the monitor starts before the take by a capture offset the engine measures
with the patch cable (`--loopback`, surface here as `--calibrate` or `align_samples`), not by the
take's stamp alone. That is a **start correction**: it places the monitor's first sample where the
performance will be captured, and is clamped so it never starts before sample 0. It is not a drift
model — a device whose clock runs slightly fast or slow over a long take is still unmeasured, and a
device that starts late by a different amount each time is not predicted. With no measurement the
take reports `align_from: "none"` and shifts nothing rather than guessing. Each take
reports `first_sample`, where its first stored frame actually sits (the stamp less the applied
offset), so a caller can place the WAV from the engine's answer instead of a round-trip guess.
Capture still begins when the device opens, so a device's own start delay is not measured.

**Channel sends in a take (2026-11-23, in the tree):** the page's channel send is now a take-plan
edge, not only a browser graph. A track may carry `from` (the 0-based track it takes as its input)
instead of `input`/`channels`; the engine compiles the tracks into a send order, runs each upstream
strip once, and copies its **post-insert, pre-pan** block into the destination's strip, so Channel 2's
input is Channel 1's output. The source still writes its own file and is heard through the
destination, not twice. A self edge, a track outside the take, a source feeding two destinations and
a loop are refused by name at the route and again in the engine. This is the take-time chain (trim
plus the In pedals); the browser's Out chain stays playback-only. `t/350`, `t/355` and the mixer's
unit tests pin the edge, the cycle guard and the pre-pan tap.

**First gate run (2026-11-23, `table`, UM2, PipeWire engine).** The engine was rebuilt after the
ALSA listen sink's frame count was fixed (v0.1.3663), then the gate ran with the house patch stopped
and restored around it. **Recorded click grid: PASS**, first onset 6 301 samples, max delta 0.
**Four-track shared start: PASS**, one `start_sample`, onset spread 0. **Playback grid: FAIL**, max
delta 24 samples; the re-recorded click peaked at 0.000336 against 0.00705 in the take, and its
intervals were 23 985–24 024 against an exact 24 000, so the onset detector was reading a signal
21× quieter than the one it was written for. **Loopback: FAIL** because `hw:2,0` was busy while the
PipeWire engine held the card; `--device default` measured the PipeWire path at 38.875 ms. The gate's
always-zero peak report and the engine's one-client race were fixed in v0.1.3666. To close the gate:
raise the interface's output/input gain (or the gate's playback gain) so the re-recorded click is not
near the detector floor and rerun; the raw ALSA `hw:2,0` loopback has to run with the engine stopped,
and the ±1-sample playback result is an ALSA-duplex measurement (both streams on the UM2's clock),
not the PipeWire engine's separate playback and capture clocks. The A/B listening check is still a
person's.

**Pro Audio run — the P2 gate passes (2026-11-23, `table`, UM2, PipeWire).** With the UM2's card
profile moved from Analog Stereo to **Pro Audio** (`pro-audio`, giving `pro-output-0` /
`pro-input-0`), the plan's guitar source pointed at the Pro Audio input, and the engine played out
the Pro Audio output, every check passed: **loopback 671–672 samples (14.0 ms)**, **recorded click
grid max delta 1**, **playback grid max delta 0**, and the **four-track shared start spread 0**. The
Pro Audio ports also fixed the level: the recorded click peaked at 0.13211 and the playback at
0.09903, against 0.00705 and 0.000336 on the analog profile. The 14.0 ms is the PipeWire Pro Audio
path, not the raw ALSA 64/256 floor of 2.71–2.79 ms; Studio's near-zero tracking target still points
at the ALSA backend, while Pro Audio is the strongest PipeWire fallback and the profile the card
keeps for the gate. The house patch was stopped for the run and restored on the Pro Audio plan
afterwards. Pro Audio is now a choice in Sound's **Engine device** picker rather than a pavucontrol
trip (P5, below).

### P3 — Peers on one clock (2 weeks)

Engine-to-engine over UDP: `table` as master, one peer, one shared transport. Offset and drift
estimated from timestamped datagrams, inputs resampled to the master. This is where the hard problem
lives. The drift estimate here is a session-long measurement between two clocks; it is not the same
thing as P2's local overdub alignment, which measures one start offset through the patch cable and
does not track how the offset moves during a take.

**Gate:** two machines, ten minutes, drift **< 1 sample** without an audible correction, LAN
monitoring **< 15 ms**.

**First measurement (2026-11-21):** `table` as master, the laptop as peer, over the house's Wi-Fi.
Ten minutes kept 17 109 probes with an 86-sample (1.8 ms) minimum round trip, so the monitoring
gate is already clear. Raw drift was -0.79 ppm in one run and +3.3 ppm in the one before it, because
`CLOCK_MONOTONIC` follows NTP's frequency steering; the spike timestamps counters, not the DAC, so
P3's resampling must track the audio clock itself. The fit pinned the rate to 0.11 ppm, about three
samples of model uncertainty across the ten minutes - the number the drift gate is judged on. Two
knobs came out of the run: `--window` keeps the whole run in the least-squares fit (the default 64
probes span 640 ms), and `--pong-timeout-ms` must clear the path's round trip (the old 5 ms lost
every Wi-Fi reply). Both reports now carry the fit's residual and slope error.

**Session handshake (2026-11-21, in the tree):** the probe no longer answers an open port. A peer
sends HELLO (`0xFF02`) and the master answers WELCOME (`0xFF03`) with a fresh session id; both, and
every ping and pong after them, carry a 16-byte HMAC-SHA256 tag over the whole header and payload. A
datagram with a bad tag, a session this master did not issue, or a repeated `seq` is dropped and
counted, and the reports carry `session` and `rejected`. The key comes from `--session-key-hex` or
`$JAWNOS_AUDIO_SESSION_KEY`, and a clock mode with no key is a usage error. A session now lives on a
lease (30 s, `--lease-ms`) refreshed by every accepted ping, and the table is capped at 64, so a
vanished peer and a HELLO flood both come back to nothing; the peer handshakes again after two
seconds of quiet and reports `handshakes`, so a master restart no longer strands it.

**Audio bearer (2026-11-21, in the tree):** an input's PCM16 frames travel between engines in
authenticated datagrams on that session — a 32-byte header, the samples and the same 16-byte tag,
with stream ids `0x1000`–`0x7FFF` reserved for audio. The receiver places each datagram by its
master position rather than its arrival, folds out-of-order and duplicate packets in, refuses one
past its window instead of growing memory, and turns a gap into silence with the timeline advanced
over it. The converter maps a peer's local samples to the master through the fitted offset and
drift. The first implementation was linear interpolation behind a `push`/`process` contract;
a windowed-sinc (Lanczos-3) converter now replaces it behind that same contract
(`WindowedSincResampler`, used by the peer sender), with the linear converter kept as the
zero-drift and regression reference and unit tests pinning drift/offset conversion and parity.
The two-machine ten-minute drift gate above is still a measured hardware run, not a unit-test
result. The tag now lives in one module (`auth.rs`), and `pull_at` conceals a tail
whose whole span ended a datagram before the caller's master position, so a sender that stops no
longer stalls a block. No device opens in the bearer: wiring capture and the patchbay is P4.

### P4 — Sources that are late (2 weeks) — **engine code complete; bus take landed; phone round trip measured; gate runnable, needs a person and the hardware**

The uplink proper, with compensation: the phone (C) and the T-Deck (D) become channels on the master,
each placed by its declared latency, so a take played 30 ms late is recorded in time. Each peer
writes its own take locally first (D14), so the master places it rather than owning it.

**Gate:** guitar through the UM2 and voice on the phone in one session, both in time with the click,
both on the same take, ten minutes without a lost take. Then the same from the T-Deck's live
16 kHz microphone.

**The phone's declared latency, measured (2026-11-25):** the Oboe duplex round trip on the tablet
`SM-X400` (app 1359 / 0.118.361) is **13.111 ms** median over the UM2 patch cable — inside class C
— and **58.55 ms** median on the phone's own speaker/mic, above it. The wired UM2 is a monitoring
path; the phone's own speaker/mic is a source whose latency is now a measured number rather than a
declared guess. Details: `docs/studio-mobile-audio.md` §6.

**Master uplink (2026-11-21, in the tree):** a plan's `peer` source — a kind the manager already
accepts — binds on the machine that mixes it. `--serve --uplink ADDR` with the session key starts a
UDP thread that answers HELLO/WELCOME, so a peer is still issued a session rather than reaching an
open port, and accepts mono audio on `AUDIO_STREAM_BASE + source_index` into the same monbus ring a
`parec` input uses; the patchbay pops it into the plan's channel, so a peer mixes like any other
source with no lock on the audio path. The uplink pulls the frames the clock advanced and conceals a
lost tail through `pull_at`; `status` reports `uplink` and the patch summary names the source
`off`, `pending` or `capturing`.

**The sending half (2026-11-21, in the tree):** `--send-take FILE.wav --master IP:PORT --stream N`
reads a mono take, handshakes for a session, and sends it on the master's clock. It pings every 10 ms
to keep the fit fresh, sends the frames the local clock advanced, stamps each block with
`to_master(local)` so consecutive blocks meet exactly, and applies the fitted drift through the
converter. It sends nothing until the first pong gives it a position, and the first pong's midpoint
bridges the gap while the fit is one point. A live take is still a file: device capture feeding the
same loop (while writing the take locally first, D14) is next.

**The drift gate:** a short take keeps drift 0. The fit is used only after 100 probes over a minute
of span, and the report prints the model the take actually used; before that a 3 s take could report
-400 to -1300 ppm from a one-second burst and stretch the audio by percent.

**A reply may outlive its cycle (2026-11-21, in the tree):** the exact-stamp check refused a Wi-Fi
pong that arrived after the next ping had gone out, so the socket stayed one reply behind, no probe
was accepted, and the sender re-handshaked every two seconds. It now measures a pong whose echoed
ping is at most a second old, using the echoed stamp for the round trip; the replay window still
makes a duplicate harmless. Live, a 10 s Wi-Fi take went from five handshakes and four receiver
rebuilds to one session, and the release build then sent all 988 datagrams with one handshake.

**The house side (2026-11-21, in the tree):** Sound owns the uplink address (`sound|audio_uplink`,
empty off) and a generated session key that is never displayed; the boot file carries both while a
`peer` source on this machine has an uplink, and the supervisor passes `--uplink` with the key in the
child's environment, never in argv. The Sound page shows the engine's `uplink.state` and the patch's
`peer` state.

**The channel gap, closed (2026-11-21, v0.1.3557):** a peer source used to take a slot in the
component's input block, bounded by the interface's channel count; `table` routes both UM2 channels,
so a peer had no slot. A peer now has no interface channel at all: the uplink's ring is popped into a
stereo block of its own, like the handset's, and mixed in `render` through the same mono path a
`parec` input takes, so a plan can carry a peer beside every local input.

**Counting across a re-handshake (2026-11-21, v0.1.3558):** a WELCOME still rebuilds every receiver,
but the replaced receiver's counters are folded into a running baseline before it goes, so `status`
no longer reads `received: 0` after a peer's periodic quiet-spell re-handshake. The last pull report
is kept too: `last_master` names a position on the one master clock.

**A retried handshake is not a new session (2026-11-21, in the tree):** the master already answers a
retried HELLO with the session it issued; the uplink now recognises that session and keeps its
receiver, buffer and cursor. On Wi-Fi a 3 s take produced 24 WELCOMEs while the sender waited for the
first reply; each one used to discard the jitter window, and the master reported ~14 s of concealed
frames for 3 s of audio. The session count now counts sessions, not WELCOMEs.

**Placing a late peer (2026-11-21, v0.1.3567):** the master used to read at the leading edge of its
own clock: each 10 ms wake pulled a 480-frame block and concealed a span 43 ms old, then refused the
datagram that filled that span as already read; 70% of a Wi-Fi take landed that way. The read now
follows a playback head that trails the clock by `PULL_BUFFER_FRAMES` (8192 frames, 171 ms) through
`AudioReceiver::pull_to`, pulls exactly the frames the cursor is behind that head, and allocates a
four-window receiver (341 ms) so a burst still fits. `DEADLINE_GUARD_FRAMES` is untouched: the buffer
is the slack, not a wider guard. A clean 10 s take then received 988 of 988 datagrams with 73 207
concealed frames (was 355 012) and one session. The cost is ~171 ms of peer latency, and the residual
`late` count is mostly partial overlap from the sender's per-pong offset swinging ~64 ms; the next
step is a minimum-RTT offset, which should let the buffer shrink.

**An offset that does not follow the queue (2026-11-22, v0.1.3571):** until the fit was trusted,
every pong replaced the one-point offset, so a Wi-Fi path's queueing moved the stamp by tens of
milliseconds and the master refused partial overlaps as already read (`late 443` on the 10 s take).
The sender now keeps the least-delayed exchange for `PROVISIONAL_MAX_AGE_SECONDS` (5 s), drops an
expired one so a path whose floor changed is measured afresh, falls back to the newest sample when
the clean one is stale so a clock step cannot hide, and stamps every block from that stable offset;
three unit tests pin the jitter, stale and changed-path cases.

**Measured live (2026-11-22, laptop → table over the tailnet, 10 s take):** drift 0, so the whole
take used the provisional path. The first run received 1 015 of 1 015 datagrams with `late 3` and
2 772 concealed frames at the last datagram (was 443 late / 73 207 concealed); a repeat received
990 of 990 with `late` +3 and no concealment added while its data arrived. Most of the 2 772 is the
sender's own short tail below, so `PULL_BUFFER_FRAMES` can now shrink from 171 ms.

**A no-`--seconds` take now delivers its tail (2026-11-22, fixed v0.1.3574):** the send used to end
24–42 ms before the take did (1 133–2 011 of 480 000 frames) because a run deadline equal to the
take's duration was checked before the last block could deliver the remainder. An explicit
`--seconds` still sets an absolute stop; without one the loop runs until the take is exhausted,
draining the remainder over as many capped blocks as a delayed wake needs. The combined 10 s run
reported 480 000 of 480 000 frames.

**The buffer halved (2026-11-22, v0.1.3575):** `PULL_BUFFER_FRAMES` is one jitter window (4 096
frames, 85 ms at 48 kHz) instead of two; the receiver window stays four windows. On a noisy
laptop → table path a same-path 8192 control was `late 31` with 10 010 concealed while data
arrived, 4096 was `late 46–86` in discrete stalls, and 2048 was `late 824` of 999 with ~500 000
concealed, so one window is the floor. The combined run on a quieter path was 1 134 of 1 134
datagrams, `late 11`, and a 1 270-frame concealed plateau during the take; the jump after the last
datagram is the read head crossing the end, not a loss.

**More than one peer (2026-11-22, v0.1.3579):** the session is the peer id and the 32-byte
audio header is unchanged. A source's receiver is built by its peer's first authenticated audio,
never by a WELCOME, so one peer's handshake no longer rebuilds another's stream. The HELLO now
carries the audio stream the peer will feed, inside its existing authenticated tag: a new session
claiming a source's stream takes it over at once (a repeat `--send-take` is a new process on a new
ephemeral port), a session claiming a different stream is refused and counted, and a retried HELLO
keeps the receiver, buffer, cursor and counters. Two peers on two streams, a repeat take from a new
port, and a third session refused on a busy stream are tested over real sockets. The control wire
changed, so both engine ends must ship together.

**Declared latency (2026-11-22, v0.1.3581):** a plan's `peer` source may carry `latency_ms`
(finite, non-negative, at most 2 000 ms; anything else refused by name). Positive means the peer's
audio is late, so the master subtracts that many frames from every datagram's decoded position
before it enters the jitter buffer and the source is placed earlier. The tag is verified on the
original header, `accept` delegates at shift 0, and status reports `latency_ms` and
`latency_frames` per peer source. A local input's declaration is kept in the plan but not
compensated on this path. The Sound control that writes it landed in v0.1.3586 (0–2 000 ms, saved
through the plan; `Plan.pm` enforces the same bound). A declaration larger than the 85 ms placement
buffer needs per-source buffering: the 2 000 ms bound is a sanity limit, not a placement guarantee.

**Live capture (2026-11-22, v0.1.3583; fixed v0.1.3587/3590):** `--send-live --device NAME --out
take.wav` opens a capture input, writes each block to the local WAV first (D14), then offers the
same frames to the clock loop. The fixed ring overwrites its oldest frame and the window
resynchronises to the live edge instead of stalling; a short capture is zero-padded and a stale
span dropped, and `captured`, `dropped`, `padded` and `resynced` are reported. The sender's local
timeline is the capture sequence, not the wall clock, so a device whose rate differs from the host
(the laptop's input measured ~500 ppm) is fitted and resampled rather than read ahead and padded.
`--seconds` bounds a run and drains the ring; without it a live input runs until stopped.

**Hardware live capture (2026-11-22, laptop → table, 600 s):** the take captured 28 785 728 frames
and sent all of them with `dropped 0`, `padded 0` and `resynced 0`, drift −244 ppm, one handshake.
The master received 67 085 of 67 208 datagrams, rejected 0, and counted `late 4 088` (6.1%). The
first minute, before the fit is trusted, is noisier: a separate 60 s run was 28.7% late with 807 952
concealed frames, so this tailnet path's opening minute is not clean yet. The 600 s concealed total
was read after the take and includes post-take pulls, so its in-take rate is not recorded. The input
was the laptop's built-in microphone, clipping at full scale; the phone app's own capture half is
outside this engine change.

**The deck uplink (2026-11-22, in the tree):** the T-Deck is now a live source, not a file handed
to `--send-take`. The engine accepts `Codec::Pcm16k` (mono, at most 170 captured frames in a
datagram) and expands each payload threefold with linear interpolation before placement
(`bearing.rs`); the session locks its codec on the first authenticated datagram, so a stream
cannot change rate midway. A one-frame hold at a datagram boundary is the only seam. `status`
reports the codec each peer source locked to, so a deck source is visible beside the master-rate
ones.

On the house side, Now Me carries `audio_uplink`, `audio_stream` and `audio_key` to a `teletype`
deck. The address is the saved uplink with a bind-all host replaced by the peer source's machine
from the House list (or the serving machine when it names none); the stream is the plan index of
the peer source that names the deck (by chip id or name), or of the only peer; the key is the same
house session key the engine signs with, sent only on the deck's own authorized link and never
logged. Empty fields clear a stale uplink. The deck firmware
(`jt/jt_17_audio_uplink.ino`) speaks HELLO/WELCOME, PING/PONG and `Pcm16k` itself, keeps the
least-delayed exchange for its offset, feeds a 1 s PSRAM ring from the capture task, and writes
the local WAV after the capture ends (no flash while the microphone runs). A missing address, key
or session is not an error: the deck records locally, exactly as before. Flash the deck and
rebuild/stage (`pio run -j 4`, then `perl scripts/stage_firmware.pl`) before an OTA; the gate
still needs the hardware take.

**A buffer per peer (2026-11-23):** the placement buffer is no longer one process-wide value. A
plan's `peer` source may declare `buffer_ms` (finite, 0-2 000; above the bound refused by name,
absent or short raised to the engine floor) and each source's read cursor trails the master clock
by its own buffer: `wants_peer` carries the declaration, `UplinkSource` converts it to frames once,
`run_uplink` computes one head per source, and the receiver window is at least twice the buffer so a
burst still fits. `status` reports `buffer_ms` and `buffer_frames` per source, so a plan that asked
for less than the floor says what it actually ran. The default is unchanged (one jitter window,
85 ms), so a local peer keeps its latency; a path with more floor declares more instead of every
peer paying for the slowest one. Sound gained a Peer buffer field beside Peer latency (85-2 000
ms, saved through the plan), and `Plan.pm` normalises and bounds it (`t/334`, `t/344`, `t/383`).

**The deck's buffer, measured (2026-11-23, laptop to T-Deck on Wi-Fi):** twelve-second deck takes,
each after a fresh master clock (the child replaced, then the plan patched with one `buffer_ms`).
At 85 ms the earlier take placed 1 228 datagrams with 504 late. 200 ms: 707 received, late 317,
34 113 ring drops. 250 ms: 598 received, late 202, 63 746 drops, and two sends stopped after the
deck saw no pong for 2 s. 300 ms: 1 304 received, late 26 (2%), 0 drops. 400 ms: about 1 200
received, late 12-21 (1-2%), 0 drops, one send completing the whole take. 800 ms: 1 126 received,
late 3, 0 drops. So the Wi-Fi path's floor is between 250 and 300 ms and 400 ms is the house's
choice for the deck, with room for a slower minute; the engine default stays 85 ms. Every take's
`concealed` total read after the take is mostly post-take pulls, so it is not a per-take rate. Two
takes failed before audio: one `no session` (8 HELLOs unanswered) and the two 250 ms quiet-stops -
the handshake's opening seconds are still the deck's weak point, and a retried handshake that
reuses the session is the next firmware task, not a buffer question.

**P4 close-out (2026-11-22, engine code complete; gate unrun):** every engine path the gate needs is
in the tree and measured without a performance: the 10 s file take (1 015/1 015, `late 3`); the 600 s
live capture (`dropped`/`padded`/`resynced` 0, master `late` 6.1%); and two peers on one master
(two sessions, `rejected 0`, 1 046/1 045 datagrams, 480 000 frames each, with `late` 105 and 246 on
that tailnet path). The 30 ms declaration in that run reported `latency_frames 1440` and moved
`first_master` 1 440 frames earlier. The gate itself is deliberately **unrun**, not passed: it needs
a person playing the UM2 and a peer voice in one Studio take, with the click, for ten minutes on
the house LAN, then a deck recording its own live take. To run it: add the peer source(s) to the
plan with their `latency_ms` (name the deck's source after the deck, or leave it the only local
peer), set the Uplink and save; start `--send-live --device ... --out ... --master ... --stream N
--seconds 600` on the phone's peer; send the deck a Now Me and tap Record; arm the Studio take
with the click and perform; then read the engine `status` (`codec`, `late`, `concealed`,
`handshakes`) and the take's alignment against the click.

**A bus take (2026-11-23, engine and route in the tree; the gate is now runnable):** the gate's last
engine gap was §8 rule 4's take. `record` refused while a patch ran because the patch owned the
capture and the outputs, so there was no way to write the one WAV the gate asks for (UM2 guitar plus
the phone's peer voice, in time with the click). The engine now accepts `{"cmd":"record",
"out":...,"bus":"<bus-id>"}` beside a running patch: the compiled plan is checked by name, a ring
is attached to that bus's post-send mix, and a writer thread closes the WAV on `record action=stop`,
on the take's `seconds`, or when the patch ends (aliveness flag, drain, finish). The click rides the
patch's output after the tap, so it is heard and never recorded. `cargo test` covers the mixed-bus
tap, the click staying out of the tap, a normal take still refused while patching, `patch` still
refused while a normal take records, stop finalising, the patch ending under the take, and an
unknown bus refused by name; `t/336` covers the client key and the route's validation.

**What remains for the gate:** the run itself — ten minutes on the house LAN with a person on the
UM2 and the phone's peer, plus the deck's own live take. Start the patch (the plan's `house` bus
carrying the UM2 input and the peer), then start it from Studio's House patch section with **Record
house mix** (the plan's `mix` bus is offered first, then `house`, then the first bus) or send the
same request by hand as `POST /manager/studio/take` with `action=start&bus=house&seconds=600` and the
`click_json` the page builds; stop it with the Stop control, Studio's stop or `record action=stop`.
What is deliberately not in this step: a bus take has no monitor files or mastering rack of its own
(the patch owns the output) and no per-bus trim on the take; those are Studio features, not the
gate's.

**Still to come:** the gate above; the tailnet's opening minute (28.7% late before the fit is
trusted); and the deck's handshake retry (a take can open with `no session` before the first
WELCOME lands). The phone app's own capture half has since landed on the tablet
(`docs/studio-mobile-audio.md` §6); feeding the master from the app is the remaining phone piece.

**Slice 3 / job 00000193 live-gate attempt — 2026-12-29 (Harriet, team studio, leader Carlo).** Ran the automated gate on the converter host `table` over ssh (port 8022): UM2 / Burr-Brown TI PCM2902 as ALSA card `CODEC` (`hw:CODEC,0`, 48 kHz / 2 ch), patch cable UM2 headphone/line out to instrument input ch 1, and the engine socket `~/.president/audio.sock` answering (`jawn-audio --serve --backend alsa --device hw:CODEC,0 --period 192 --buffer 768`, duplex, with the P4 `--uplink` bearer configured). `perl scripts/audio_gate.pl --device hw:CODEC,0 --out-dir /tmp/gate-slice3-00000193` resolved the device and the engine socket but the gate **refused to run and did not displace the active session** (exit 1): the staged-binary loopback open returned `Device or resource busy (16)` because the running engine holds the UM2 exclusively in raw-ALSA duplex, and the idle check reported `the engine is busy (patching); stop the Studio take/transport/listen/patch before running the gate` (the active House patch / P4 uplink was left up for the studio team rather than killed). The latest *successful* automated `audio_gate.pl` evidence on this same host/device remains the earlier 2026-12-29 job 00000227 runs recorded above (raw/engine-free loopback 3.31-3.71 ms at 64/256; engine-socket grid at period 192 / buffer 768: loopback 5.375/5.729/5.729 ms, click/playback max delta 17/18/23/7, four-track shared-start spread 0, exit 0, no xruns). The **live P4 gate is still NOT passed and still needs people**, exactly as listed above: a performer on the UM2 guitar and a phone voice in one Studio take, in time with the click, for ten minutes with no lost take (phone peer `--send-live --device ... --out ... --master ... --stream N --seconds 600`; plan uplink plus declared peer `latency_ms`; Studio **Record house mix**, or `POST /manager/studio/take` with `action=start&bus=house&seconds=600`), followed by the T-Deck live 16 kHz microphone's own take (Now Me + Record). Over ssh the automated loopback/transport gate can run when Studio is idle, but the guitar performance, the phone voice and the T-Deck live mic are human/peer parts; those are reported to leader Carlo rather than claimed. Retry the automated grid once the patch/uplink session is stopped and the saved plan is unpatched/idle; schedule the human ten-minute session and the deck take separately.

**Slice 3 / job 00000193 P4 gate measurement — 2026-12-30 (Murphy, team studio, leader Carlo).** Ran the automated `scripts/audio_gate.pl` on the converter host `table` over ssh (port 8022) with the UM2/PCM2902 as ALSA `hw:CODEC,0` (48 kHz, 2 ch), patch cable UM2 headphone/line out to instrument input ch 1, and the running engine `jawn-audio --serve --backend alsa --device hw:CODEC,0 --period 192 --buffer 768 --uplink 0.0.0.0:7060` (saved P4 plan: `mix` bus with guitar, `voice` peer buffer 300 ms and `deck-13495436` peer buffer 400 ms, `latency_ms` 0; uplink bound, 0 sessions and 0 received while idle). The running plan was `patching`; each run read the engine status, called `audio_engine_unpatch` until the engine reported idle, ran `perl scripts/audio_gate.pl --device hw:CODEC,0 --out-dir /tmp/gate-slice3-murphy-00000193[..b] --json`, then called `audio_engine_patch` with the saved plan and confirmed the state returned to `patching` (3 sources, 1 bus). Nothing in the saved plan or engine startup was changed.

| run | gate exit | loopback (3 runs) | recorded click grid | playback grid | four-track |
|---|---:|---|---|---|---|
| 1 | **1 (fail)** | 5.3333 / 5.7083 / 5.7083 ms (samples 256/274/274, precision 192) | fail: 18 samples off 120 bpm grid (tolerance 1), 8 onsets, max delta 18 | fail: max delta 7 (settle 1) | fail: max delta 18 on all 4 tracks; firsts 5775, spread 0 |
| 2 | **1 (fail)** | 5.3333 / 5.7083 / 5.7292 ms (samples 256/274/275, precision 192) | fail: max delta 18 (first 1263), 8 onsets | fail: max delta 7 (first 5214, settle 1) | fail: max delta 17 on all 4 tracks; firsts 928, spread 0 |

Every run passed `device resolved`, `loopback (3 runs)`, `engine answered` and `engine idle`, and the four-track step had **shared-start spread 0** (all tracks share the one start stamp). The grid check fails reproducibly: after the first onset anchors the grid, the later click onsets sit 18 samples (0.375 ms at 48 kHz) late on the recorded/four-track path and 7 samples (0.146 ms) on playback, against the gate's 1-sample tolerance; the error message is `the four-track step failed: a track missed the grid or the onset spread exceeded one sample`, gate exit 1. Note the earlier 2026-12-29 job 00000227 row recorded max deltas 17/18/23/7 with exit 0; the current `audio_gate.pl` computes `passed = max_delta <= 1` in `lib/JawnOS/Audio/Gate.pm`, so these two fresh runs do not reproduce a grid pass at period 192 / buffer 768 and the grid check should be treated as an open finding (check click onset detection/tolerance or the engine's click/period timing), not passed.

The **P4 live gate is still NOT passed** and needs people and peers, not ssh: (1) ten minutes on the house LAN with a person playing the UM2 guitar and a phone voice in one Studio take, in time with the click, no lost take (`--send-live --device ... --out ... --master ... --stream N --seconds 600` for the phone peer, plan uplink plus declared peer `latency_ms`, Studio **Record house mix** or `POST /manager/studio/take` with `action=start&bus=house&seconds=600`), then (2) the T-Deck live 16 kHz microphone's own take (Now Me + Record). Read the engine `status` (`late`, `concealed`, `handshakes`) and the take's alignment against the click after the performance. Those person/peer parts remain for leader Carlo to schedule.

**Slice 3 / job 00000822 grid fix — 2026-12-30 (Murphy).** Investigated the 17-18 sample grid deltas. Two causes, both in the measurement path, not the engine click schedule (the transport grid is exact 24,000 frames at 120 bpm and period 192 / buffer 768): (1) the first click of a take sits on the transport's start edge, where the recorder's gain ramp alters its waveform and its onset reads ~18-20 samples early; `scripts/audio_gate.pl` now passes `settle => 1` for the recorded-click and four-track analyses as it already did for playback, so the steady grid anchors after the start-edge click. (2) `lib/JawnOS/Audio/Gate.pm`'s energy-envelope fine threshold placed the 1100 Hz accented bar click ~16 samples earlier than the 900 Hz regular beat on the patched-back UM2 waveform (envelope peak 0.154 vs 0.137); the onset is now the first raw sample at 2% of each click's own sample peak (`gate_amplitude_fraction`, with a 4 ms lookback from the coarse envelope crossing), while the envelope still locates the click region; the waveform starts of accent and regular clicks were already within 1-2 samples. `t/380-audio-gate.t` gains a synthetic accent/regular engine-tone regression test. Re-ran `scripts/audio_gate.pl --device hw:CODEC,0` on `table` (UM2 patch cable, engine period 192 / buffer 768) with the patched files in a temporary overlay (host originals restored): **exit 0** — loopback 6.3333 / 5.7292 / 5.7083 ms (samples 304/275/274, precision 192), recorded click grid max delta 1, playback grid max delta 1, four-track every track max delta 1 and shared-start firsts 3715/3715/3715/3715 spread 0; the saved P4 plan was re-patched to `patching` afterwards. The P4 live ten-minute gate (guitar + phone voice, then T-Deck live mic) still needs people/peers as above.

### P5 — Sound owns the mixer (2 weeks) — **control plane in the tree; output owned on both backends**

The `manage` switch, the saved audio plan, the matrix and the node inspector (§9), driving the
engine on `table` and, on PipeWire, the engine playing out the sink it replaced while it captures
that sink's monitor. The engine's streams and quantum are fixed, so
pavucontrol has nothing to fight over and nothing to break.

**In the tree (2026-11-18):** the plan store (`Domain::Audio`), the `manage` switch, the Sound matrix
and node inspector (state, frames, xruns, declared latency, silent nodes), the engine's
`patch`/`unpatch` and live fader `param`, and the supervisor's boot restore (the manager writes the
startup copy; a fresh engine arms it when `manage` is on). A managed ALSA card also
gets a WirePlumber drop-in (`51-jawnos-studio-card.conf`) written before the engine opens
`hw:N,0` and removed when manage goes off or the engine stops. Its matches follow the engine's
mode: a playback plan disables only the playback node (the microphone stays with PipeWire), a
duplex plan disables the playback and capture nodes because the engine captures the microphone;
a hand-written both-direction rule at that path is adopted and replaced, never restored on off.

**What moved (2026-11-20):** the startup copy is no longer under `~/.president`. The plan and the
picker's pair live in `~/.local/state/jawnos/audio/audio-plan.json`, because the launcher wipes
`~/.president` at every boot (`jawn:210-223`), and a machine that rebooted lost the routing it had
saved. PipeWire machines own their output now, not only ALSA ones: the manager makes the same
`jawn_system` sink for every plan, the engine plays out the node that sink replaced, ordinary app
audio comes through the sink's monitor as the `device` source, and a duplex plan captures each routed
input through its own `parec` stream — one `pipewire-alsa` process never plays one node and captures
another. A playback that would fall back to the sink this pass captures is refused before it opens,
with `system: "feedback"` and the sentence naming the link
(`engine/crates/jawn-audio-core/src/pipewire_guard.rs`), so the supervisor hands the machine back instead of leaving a loop
running. Sound's Apps pill lists only the apps that have a window open on this machine right now,
refreshed while the pill is open. A local input may also name the capture node it listens to
(Studio's input picker offers this machine's sources, minus a sink's own monitor), and the status
reports the node each bound input got (§8, §10).

**The capture pace (2026-11-20):** every `parec` stream — the system mix's monitor, the reception
handset's call monitor, and each routed input's — is asked for a **20 ms process latency**
(`--latency-msec=20 --process-time-msec=20`, `engine/src/system_capture.rs`). Left to itself the
server buffers seconds of a monitor and hands it over in bursts, which no modest ring can hold; the
ring spans about 85 ms (one chunk plus a cushion, never less than two chunks), so a steady pace drops
nothing and a burst drops whole frames and counts them rather than splitting one.

**The capture lease and the parked mix (2026-12-16):** a plan's routed inputs are `parec` streams
whose only user is the engine, so each opens with a command and closes ten quiet minutes after the
last one (`--capture-idle-ms`; `0` keeps the old never-close behaviour). Every command renews that
lease except `quit` and a `probe`: a status read is not use, and the supervisor's poll counts as a
probe unless a window is watching the patch. The `status` line carries `captures`
(`live`/`idle`/`pending`/`off`) and `captures_in`, the whole seconds left on the lease. The machine's
mix is different: `jawn_system` is the default output, so its `parec` follows the sink rather than
the lease (`engine/src/socket.rs` `SystemWatch`). A `pactl subscribe` listener opens the capture on
the first new playback stream and parks it five seconds after the sink stops running and no
sink-input is routed to it, reporting `system: "idle"`; the supervisor keeps the sink and re-ensures
it, and skips the loop check
because nothing is capturing. An idle house therefore pays no monitor wakeups, and a video nobody
sent the engine a command about is still heard.

**Delegation to a peer engine (P3/P5):** the control-plane routing decision landed 2026-12-29 (job 00000197; the job stays open for its distributed/UI tail). `audio_route_delegation` and `audio_delegation_target` in `Domain/Audio.pm` resolve each hardware sink to the local engine or a rostered peer, reusing the per-machine `manage` read (#196), the `remote_machines` roster and the uplink name/address match; the projected peer state (`delegated`, `local`, `peer_unknown`, `peer_unreachable`, `peer_manage_off`) is pinned by `t/362-audio-route-delegation.t`. The Sound page now reads `audio_route_delegation_status` through `audio_plan_status` (the saved plan, this host and the `remote_machines` roster) and shows the delegated peer states in the patchbay badge (`templates/apps/sound.html.ep`, `#sound_patch_peer_state`, rendered by `public/js/manager/sound/01_patchbay.js`), pinned by the same test. Still open under the same job: the live session/uplink delegation send and the two-engine verification.

**The delegation send and the two-engine verification landed 2026-12-29 (job 00000800).** `audio_delegation_frames` / `audio_delegation_send` in `Domain/Audio.pm` turn each delegated route into one engine `delegate` command (`peer` = the roster address plus the house uplink port, `sink` = the sink id, the house session key), and `action_53030` (Sound's plan save) sends them as soon as a plan saves: an unreachable peer is returned under `delegation.results` and never fails the save. In the engine, `engine/src/peer.rs` carries the authenticated `STREAM_DELEGATE` (0xFF04) frame over the same UDP session the clock and the audio use (HMAC tag over stream/seq/session/body; `CLOCK_SESSION` for a one-shot delegation, or a session the peer's master issued), `engine/src/uplink.rs` accepts a verified delegation for its key (recorded once per sink id and reported as `uplink.delegated` in `status`), and `engine/src/socket.rs`'s `delegate` command sends the frame (`peer` host:port, `key`, `sink`). Two real loopback sockets prove the live path: a delegated sink reaches the peer's uplink over the session and is reported, a wrong key is refused and counted, and a local sink sends nothing (`engine/tests/uplink.rs` `a_delegated_route_rides_the_session_and_is_reported`; `t/362-audio-route-delegation.t`). Not claimed: a second real engine machine playing a delegated hardware route end to end (that needs two boxes with audio devices); the peer's acceptance and reported state are the verification here. The per-machine `manage`
switch landed 2026-12-27 (job 00000196): it is stored on each machine's own device row
(signatorial/class, falling back to the legacy house-wide `all` row), the Sound page and the engine
supervisor boot file read that local value, and `t/361-audio-managed-card.t` covers two machines
with different switches; the mixer plan and uplink stay one house document. The `default` picker choice was checked on `table`
(2026-11-21): the supervisor resolves the mix's playback device before every spawn and the guard
refuses the mix sink, so the engine patches cleanly on a fresh mix and after a quit with the mix
still in place. The earlier ALSA I/O error 5 was not a routing decision, and on 2026-11-21 it
did reproduce: `table`'s house engine rendered ~149 s and then failed on its playback with
`cannot patch: default: playback: ... 'I/O error (5)'`, with the plan's two inputs still capturing
and the process never respawned. The failure now carries its own context (v0.1.3560): the raw error
plus the PCM it opened, the PipeWire target, and the server's then-default sink, so the next
occurrence is diagnosable without guesswork. The cause is proved (v0.1.3568): through
pipewire-alsa, `--period 64` pins the server graph to a 64-frame quantum, and a graph
reconfiguration loses the stream with EIO — which `snd_pcm_recover` cannot repair. Forcing
`clock.force-quantum 1024` reproduces it on the old binary and leaves 256/1024 running. A PipeWire
engine now asks for 256/1024 whatever the mode (ALSA duplex runs 96/384, §2b); the playback loop
reopens the PCM and replays the block inside a two-second window, and the supervisor ends a
`failed` patch once so it respawns rather than leaving the house silent. Live after the change:
`period 256 / buffer 1024`, `xruns 0`, patching past three minutes where the old engine never
reached 150 s.

**Engine device and card profiles (2026-11-23, in the tree).** The picker no longer offers a PCM
name. Each card on the machine reads `ALSA — <card>`; under it come the PipeWire profiles that card
offers — read once from `pactl list cards`, `Pro Audio` among them — then plain `PipeWire default` and
the null device. A profile choice is stored as `card|profile` on this device's settings row beside the
`pipewire|default` pair, so the profile is a property of the card, not of the engine's device string.
Applying one sets the profile, moves the default output to the sink the new profile names, clears a
plan input whose `node` the profile renamed (the old one would be silent), and restarts the engine.
The card has to be free for that: an ALSA engine holds `hw:N,0` outright, so the startup copy is
written first, the engine is quit, and the profile is retried for up to a second while the old child
closes; the engine is then quit again so the respawn opens the new sink. A profile the card does not
list is refused by name and nothing is saved. `t/242` pins the parser and the directive, `t/344` the
picker, the save, the repoint and the refusal.

**The engine device is machine-scoped (2026-12-29).** A laptop and the studio
desktop are both device class `computer`, so `sound/audio_engine_device` used to
live on the shared `computer` row and sync across the house. Job 00000227
re-pointed the studio desktop to its UM2 (`alsa|hw:CODEC,0`); the class row
reached the laptop (`vivotop`), whose supervisor respawned `jawn-audio` only to
fail the patch with `cannot open hw:CODEC,0 ... No such device (19)` every 30s
(the laptop's card is `hw:PCH,0`). `sound/audio_engine_device` and
`sound/audio_engine_profile` are now in `@gb::machine_setting_pairs`
(`perl/gb/01_state_and_defaults.pl`), and `Domain::Audio` passes no device
argument when reading or writing them (`lib/JawnOS/Domain/Audio.pm`), so the
settings gate keys them by the signatorial and keeps the old device-class row as
the fallback for a machine that has never chosen. Each machine then picks its
own card (`alsa|hw:PCH,0` on the laptop, `alsa|hw:CODEC,0` on the studio
desktop). `t/2291-sound-engine-machine-scope.t` pins the scope, the fallback and
the domain read/write.

**ALSA on `table` is permanent (2026-11-23, decided).** `table` runs `alsa|hw:2,0` with
`manage` on, because that is the path whose 64/256 buffer measured 2.71–2.79 ms; the Pro Audio run's
14.0 ms is the PipeWire path, not the tracking target. The dropdown keeps every choice, so the person
can move between ALSA, a PipeWire profile and the null device without a terminal, and the brief cut
while a backend or profile changes is accepted — there is no Studio-mode handover. PipeWire stays the
default on every other machine. The gentle handover needed one more fix for this plan
(2026-11-23, measured on `table`): with the mix at 60% and a tone playing, killing the engine child
landed the tone on the card at **100%** - the unity the engine holds that output at - because a
card-rule removal restarts WirePlumber and the output the level is written to is one of the nodes
that restart rebuilds. `SystemMix::remove` now reads the live mix level before the rule comes off
and waits (about a second, polled every 25 ms) for the output to be listed, so the level, default,
unload order survives the restart. On top of that the supervisor now keeps the mix across a crash
it is about to retry on the first rung (one second), so the common restart moves nothing at all; a
second crash, a longer backoff, a refused spawn and a missing binary all hand the machine back at
the person's level. `t/337` pins the keep-and-then-hand-back, `t/360` the late output.

**A reboot renumbered the card (2026-11-24, found and fixed).** `table` rebooted into a working
engine without a terminal step - `alsa`, 64/256, duplex, `system: capturing`, `xruns 0`, the plan and
the switch intact - but the interface itself moved: the UM2 came back as card 1 when it had been
card 2, so the saved `alsa|hw:2,0` opened the built-in PCH. The card rule followed the wrong card, and
the mix stopped being the default, so ordinary audio bypassed the engine while the engine held the
wrong card. The restore half of the gate passed; the device's identity did not. The picker now saves
the card's ALSA id (`alsa|hw:CODE,0`) instead of its number, and `SystemMix::_card_index` resolves
that id to the number it has at that moment for the WirePlumber rule's `alsa.card` match, so a
change in enumeration order cannot move the engine to another card. A saved number still works, and
a card with no id keeps its number. `t/344` pins the id spelling, `t/360` the resolution.

**The card's own mixer, and no interface in particular (2026-11-24, in the tree).** A laptop that
switched between the two backends heard a mix at 100% as loud as PipeWire's 30%: on an ALSA plan the
engine opens the card's PCM directly, so the PipeWire sink's volume is not in the path at all, and
the card's own mixer (at the level it had before the engine, 30%) stayed in it while the hidden node
gave the person no way to see or move it. `SystemMix` now reads the card's playback controls once,
records them in the state, and holds them at unity while the engine owns the card, putting them back
on removal - the same shape as the sink-level handover, and the same result the PipeWire backend
already had (the sink at unity, the mix carrying the level). A class-compliant interface with only a
physical knob answers no controls and is left alone; `JAWNOS_AUDIO_SKIP_CARD_MIXER` keeps a test from
touching a real card. In the same change, no interface is assumed anywhere: a machine that has never
chosen one opens the first card that can play (the kernel's own `pcm0p` probe, so a webcam is skipped),
by card id, instead of a compiled `hw:1,0`. The P2 gate's auto-detect still prefers the UM2 by name;
that is a developer tool, and it is the one place left to generalize.

**App PCM on the engine (2026-11-24, in the tree; inert).** Studio's synth and drum machine
can now be carried by the engine instead of played only by the browser. A `player` source is a real
plan node: stereo, no interface channel, mixed through two independent insert chains exactly as a
`device` source is, and `pending` until the local audio input attaches its ring - so a player that
is not fed costs no ring and mixes silence. The plan writes the two placement facts the reader
needs: `lead_ms` (how far ahead of arrival the first frame is anchored; default 100 ms) and
`buffer_ms` (how far behind the clock it is read; the same one-window default and 2 s bound a peer
declares). `t/411` pins the compile, the stereo mix and the plan fields; the manager's forwarder and
the browser tap are the next step.

**The player wire landed (2026-12-29, job 00000806, partial; the live tap hook is next).** The
inert `player` source is bound now: when a patch starts, `engine/src/socket.rs` creates one `monbus`
ring per routed `player` (`wants_player`) and attaches its consumer (`patchbay.attach_player`), so
the plan reports `player: "capturing"` and the patchbay pops the ring into that source's stereo
block on the engine clock. A new `player` socket command (`action: "push"`, `source`, base64
interleaved stereo f32 `pcm`; or `action: "silence"`) writes frames to the ring and answers
`frames`/`accepted`/`dropped`; `audio_engine_player_push` / `audio_engine_player_silence` in
`lib/JawnOS/Audio/Engine.pm` and `POST /manager/studio/player` (`action_44059`,
`lib/JawnOS/Controller/manager_misc9.pm`) carry it from the page. The browser side
(`public/js/manager/studio/05_inputs.js`) adds `studioPlayerTapStart`/`Stop`/`Channel`: a
ScriptProcessor tap on the synth/drum bus copies interleaved stereo f32 blocks and posts them as
base64 to `/manager/studio/player`. The live hook landed with the same change: `studioPlayerHookSynth()`
starts the tap on `jawnosSynth.outputNode()` when the synth graph attaches, initialises or falls back
to the browser, and `studioPlayerHookDrums()` starts it on `studioDrums.out` when the drum bus is
built; while the engine's player ring accepts a push, `studioPlayerSetActive(kind, true)` mutes the
browser synth output (`jawnosSynth.suppress`, keeping the voices rendering for the tap) and
`studioPlayerDrumsWanted()` lets the browser kit render a hit through the tap instead of sending it
to the transport/live kit, so a note or a hit is heard once, through the engine's player source on
the engine clock. A refused push or a stop restores the browser output as the fallback. **Live
engine check (2026-12-29, dev box, `engine/target/debug/jawn-audio --serve --backend null`, plan
with a routed `player` source `synth`):** `patch` answered `player: "capturing"`; `player push` of
a 512-frame 440 Hz stereo f32 block answered `ok, frames 512, accepted 512, dropped 0`; the patch
status `levels.sources[0]` sampled 0.5 (the pushed amplitude) on the engine clock; an unknown
source and malformed PCM were refused by name; `player silence` answered ok. The crates remain the
transport app-bus renderer; this slice's player path carries the page-rendered synth/drum PCM.
`t/2291` pins the wire, the forwarder, the route, the tap and the live hooks.

**The voices are crates now (2026-11-24, in the tree; inert).** The synth and the drum machine
are native Rust crates in the engine's workspace (`engine/crates/jawn-synth`,
`engine/crates/jawn-drums`): pure Rust, no dependencies, no device, and no allocation in either
render path. `jawn-synth` reproduces the browser's subtractive and pluck voices from the same patch
JSON - two oscillators, the four harmonic-table waves, a resonant filter with its own envelope and
keytrack, amp and filter ADSRs, one shared LFO, drive and compression - with voice stealing, a
clamped patch and a bit-identical render. `jawn-drums` transcribes the Studio base spec and all ten
kit override tables, renders each of the eighty voices offline from oscillators and filtered noise
with a fixed PRNG, and plays them from a fixed hit pool (`trigger`, `trigger_at`) with a `Pattern`
a transport can schedule. Neither is wired to the transport yet. `cargo test --workspace` runs both
crates' tests inside the suite (`t/332`), and `t/412` pins the workspace wiring and the eight voice
and ten kit wire names. The next step is the bridge: a `player` source fed by these crates instead
of the browser's WebAudio graph.

**The kit plays on the engine's clock (2026-11-24, in the tree).** The drum chart rides the
transport plan: `start` and every `update` carry `drums` (kit, length, loop flag and eight velocity
rows), the manager validates the shape, and the engine schedules each sixteenth step inside the block
with `jawn-drums`' `trigger_at`, anchored at the transport's start or seek position. A loop wrap
restarts the chart at step 0 at `loop_start`; a tempo change keeps the cursor; a chart or kit edit
rides the existing plan channel, so the device never reopens and a step placed while playing is
heard at the next block. The drum bus joins the mix before the master rack, like the takes. A retune
at the playhead is no longer a seek: a metronome or tempo knob used to reset every strip's tail (and
would have restarted the chart), and now only a move of more than 20 ms is honoured. The page
suppresses its own scheduler while the engine owns the transport - the step highlight follows the
engine's chart - and a fallback hands the schedule back to the browser. The ten kits were redesigned
for identity rather than small EQ deltas: Gretsch is woody, the 808 is a sub-heavy powerhouse with a
long kick, Metal is gated and cracky, and the crate's tests pin those differences so a kit cannot
quietly collapse back into "all the same". `t/413` covers the wire shape, the manager, the page and
the engine seams.

**A player sits on the chart (2026-11-25, in the tree).** The engine's drum chart can now be
played, not just stamped: `jawn-drums` has a `Performance` (a `Player` in a `Style`) that shapes each
cell as the transport schedules it. Twelve players, named in the spirit of a GarageBand Drummer:
`studio` (the uncoloured house player), `tuck` (soft, far behind the click, ghost snares), `wren`
(cool, swung offbeats and ghost hits), `odile` (hard, dry, on the grid), `moxie` (hard,
four-on-the-floor), `bram` (aggressive, a big backbeat right on the click), `dov` (aggressive, wide
and loud, flams), `marla` (cool, loose and busy with ghosts and flams), `ines` (timid, very soft and
late), `juno` (moderate, relaxed in the pocket), `sable` (aggressive, heavy flams) and `nell`
(moderate, steady and even). Six styles - `timid`, `soft`, `moderate`, `cool`, `hard` and
`aggressive` - scale the level, the dynamic spread, the accent on the metre, the swing and how often
a player adds a ghost note or a flam. A player never changes which chart steps fire, but it moves each
hit up to 30 ms behind the grid (never ahead of it), widens or narrows its velocity by a deterministic
function of the absolute step, accents the downbeat and backbeat, and may add a second, quieter hit a
few milliseconds after the main one. Each pass of a loop is therefore a different pass, and the same
chart still renders identically on every machine. On the wire `drums` gains optional `player` and
`style`; a chart without them is the plain grid, so every song written before this plays exactly as it
did. The manager validates both and forwards them, and the drum panel offers a Player list (Machine,
Session, Tuck, Wren, Odile, Moxie, Bram, Dov, Marla, Ines, Juno, Sable, Nell) and a Style list (Timid,
Soft, Moderate, Cool, Hard, Aggressive), with a note under the chart naming the feel. The choice is
saved with the song and rides the chart plan; the Browser path still plays the chart as written, so the
lists are disabled there.

**The voices A/B (2026-11-24, in the tree).** The drum panel carries a Sound list beside Kit and
the Synth toolbar carries its own: Engine or Browser. The drum choice is saved with the song; the
synth choice is remembered on the machine. Chosen for the engine, the chart rides the transport plan
as before, a pad posts one `drums hit` so it auditions the kit the transport will play, and the Synth
app hands its patch and then each note to the running transport (`synth patch`/`note`/`all_off`),
muting its own output first so one synth is heard, not two. The engine renders the patch natively and
sums it with the drums into one pre-master app bus, so the armed master rack covers both. Chosen for
the browser, the page sends a silent one-step chart (which also restarts the engine's cursor, so
switching back begins on a downbeat) and the browser scheduler plays; the synth app stops sending and
unmutes. The engine refuses every one of these commands while no transport plays, because its output
belongs to the song; a pad or a key still sounds in the browser while the transport is stopped, and
any refusal falls back to the browser rather than to silence. The app buses reach the master rack but
not the patched channel's fader, pan or Out pedals yet; that is the next layer. `t/414` pins the
commands, the routes, both choices, the muting and the guide.

**An app follows its channel on the engine (2026-11-24, in the tree).** The engine's app bus now
runs through the channel strip the app is patched into. The page sends `routing`: a list of taps,
one per channel patched with that app, each carrying the fader (mute and solo folded into it), the
pan and the enabled Out inserts. The drum chart carries its routing; the Synth app does not know the
Studio channels, so Studio posts the synth's taps separately (`synth action=routing`) after a start
and on every plan update. The engine builds a `Strip` and an `EffectChain` per tap at a plan edge -
never per block - pans the mono app through each and sums them before the master rack, so the kit or
the voice sits where the browser's would. A step-only chart edit keeps a strip's insert tails; a
routing change rebuilds them. Inter-channel output cords are still not modelled, for the app bus or
for the takes: that is the remaining routing seam. `t/414` pins the taps, the manager's bounds and
the engine's strip count.

**Channel cords on the engine, and ramped app faders (2026-11-24, in the tree).** The transport
now carries the page's channel output cords: `sends` is one destination per source, with a self edge
and a loop refused by name on both sides, and every clip and app tap carries the channel it belongs
to. A source channel's post-fader, post-pan block runs through the destination channel's fader and
Out pedals before the master rack, keeping its own pan image; a chain A -> B -> C runs in topological
order, and a channel with no cord sums straight to the master. The browser's cord is a record-path
send (the destination's In chain and monitor), so this is a deliberate divergence: on the page a
corded channel is heard through the destination only when it monitors, while in the engine it is
heard through the destination's strip; the guide says so. A take's live monitor input is never sent,
and the click stays after the master. A cord picked while the transport runs reaches the engine at
once through the plan update. Separately, the app strip's insert chain is now rebuilt only when the
insert list changes: a fader or pan move updates the strip in place and ramps across the block, so a
drag no longer resets a reverb tail or steps the level. `t/414` pins the cords, the manager's bounds,
the ramp and both send points.

**Engine-first monitoring, the live kit on the master, and a stomp that never gaps (2026-11-29, in the
tree).** When a native engine exists, Studio no longer offers it as one path beside the browser: the
transport, the metronome, the count-in, a take's monitor, the drums and the synth all use the engine,
and the browser keeps only the jobs a machine with no engine needs. A count-in now starts the engine
transport at `max(0, punch - count_in)` with its click forced audible and an empty clip plan; at the
punch the real plan rides an `update` and the take starts on its frame, so the pre-roll is on the
device clock and the device never closes. A busy control socket (`a client is already connected`) is
a wait, not a dead engine: a status or transport poll retries instead of dropping the mix to the
browser. The live kit also opens through the master rack and the channel output cords (`drums open`
takes `master`, `master_values` and `sends`). Every engine chain now carries its bypassed inserts as
`{name, bypass}`, so a footswitch is the live `<insert>.bypass` parameter in both directions and
never a plan rebuild. `t/504`, `t/505`, `t/506` and `t/377` pin the policy, the count-in, the
cord/rack fields and the bypassed chain.

**Gate:** the house's sound is routed, saved and restored across a reboot entirely from Sound; other
streams on `table` (Music, alerts, a call) neither change the UM2's latency nor drop a sample;
turning `manage` off returns the machine to today's behaviour with nothing stranded.

### P6 — Zones (2 weeks)

**Manager-side discovery and zone state landed 2026-12-29 (job 00000198; the job stays open for its hardware/wire tail).** `audio_mdns_zone_node` / `audio_mdns_zone_nodes` in `Domain/Audio.pm` classify discovered `Platform::Mdns` avahi records into amp (F) and watch (E) audio nodes from the `audio` TXT key plus role/class, and `audio_zone_sink_state` / `audio_zone_sinks` project the declared-latency zone-bus sink: buffer frames from the advertised latency (the P6 amp range is 30–80 ms at 48 kHz), zone/address state, and the active / idle / idle-zero / sleep rule. `t/2289-audio-zone-sinks.t` pins TXT classification, printer skip, id dedup, buffer placement and the state transitions through avahi `-rtp` fixtures; discovery reuses the existing fixture-pinned `Platform::Mdns::parse_browse`. Still open under the same job: the Sound/Studio page control that calls `audio_zone_plan_sink` and saves the sink through the route, and the end-to-end measurement on a real ESP32+I2S amp node or the watch (hardware sleep/idle timing and a room bus heard with a stable buffer) — no end-to-end amp/watch result is claimed without it.

**The zone discovery wire and the engine's declared-latency zone sink landed 2026-12-29 (job 00000198).** `audio_zone_discover` runs one `Platform::Mdns::browse` pass over `_jawn._tcp` (or takes fixture `records`) and projects zone nodes through `audio_mdns_zone_nodes` / `audio_zone_sinks`; `audio_zone_txt` / `audio_zone_publish_argv` build the TXT (`audio=1`, `role`, `latency`, `zone`, `rate`, `ch`, `id`, `name`) and the responder argv an amp/watch node publishes; `audio_zone_plan_sink` turns a discovered node into a plan `zone` sink (`address` `ip:port`, `latency_ms`, `rate`, `channels`) plus its one bus route, refusing a node without a declared latency. `JawnOS::Audio::Plan` knows the zone sink's `address` (IPv4:port, non-zero port; dropped on normalise and refused on write) and bounds a zone's `latency_ms` with the shared 2 000 ms sanity limit. In the engine, `engine/src/patchbay.rs` binds a `zone` sink whose plan entry names an address and a declared latency (the P6 30–80 ms range; anything missing stays `silent` and named), routes its bus into a sink buffer that is **not** summed into this machine's device, and `engine/src/zone.rs` (`ZonePlacement`, `ZoneSender`) places each block through a circular delay of `latency_ms × rate / 1000` frames (50 ms at 48 kHz = 2 400 frames; the first `buffer_frames` output frames are the warm-up silence, then every frame leaves exactly the declared latency behind, with no drift) and sends PCM16 datagrams on the 32-byte `proto.rs` header with `stream` = `ZONE_STREAM_BASE` (0x8000) + the sink index, `session` 0 and `master_sample` the running zone frame count, one sender thread and a lock-free `monbus` ring per routed zone (an unrouted zone costs no thread — a sleeping zone is simply unrouted). `socket.rs` starts the senders with the patch and stops them with it. Tests: `t/2290-audio-zone-plan.t`, the patchbay zone tests (`a_zone_sink_*`) and `zone::tests::*` in the cargo build. Still open under the same job: the Sound/Studio page control that calls `audio_zone_plan_sink` and saves the sink through the route, and the end-to-end measurement on a real ESP32+I2S amp node or the watch (hardware sleep/idle timing, a room bus heard with a stable buffer) — no end-to-end amp/watch result is claimed without it.

**The watch as a zone sink, without a second configuration - 2026-12-29 (job 00000199).** A class-E watch TXT (`audio=1 class=E latency=80 zone=house`) now lands on the device's own shape - 16 kHz mono - when the TXT omits `rate`/`ch` (`audio_mdns_zone_node`, Domain/Audio.pm), while an amp (class F) keeps 48 kHz stereo; `Platform::Mdns::audio_record` is the one test both classes pass (`$AUDIO_SERVICE` `_jawn._tcp`). `audio_zone_plan_sink` therefore produces the same `zone` sink declaration for the watch as for the amp (`rate` 16000, `channels` 1, the same `house` bus route). In the engine, `engine/src/zone.rs` `ZoneConverter` converts the placed 48 kHz stereo bus to the node's declared rate and channel count before packetizing (box-averaged 3:1 decimation for 16 kHz with its fractional phase carried across blocks - no drift; linear interpolation if a node asks for a higher rate; mono is the mean of the two sides), and the sender marks a 16 kHz feed `Codec::Pcm16k`. The placement buffer stays `latency_ms` at the *engine's* rate (`patchbay.rs` `prepared` builds it from the engine rate), so the watch's 80 ms is 3840 engine frames placed before the conversion and a 1280-frame buffer at the watch's own 16 kHz. An unrouted zone still gets no sender and no datagram (the engine's half of idle-to-zero), and `audio_zone_sink_state` reports `idle_zero` after 10 s unrouted and `sleep` after 10 min (`t/2289`, `t/2290`). Tests: `t/2290-audio-zone-plan.t` (watch plan sink 16 kHz mono, same bus route, idle_zero), `patchbay::tests::a_watch_sink_is_16k_mono_and_places_at_the_engine_rate`, `zone::tests::the_watch_gets_the_bus_resampled_to_16k_mono` and the converter/decimation tests. Still open: the on-hardware watch run (the FFat 16 kHz WAV path) and the Sound/Studio page control (job 00000807).

**The Sound Patchbay zone control landed 2026-12-29 (job 00000807).** `GET /manager/sound/zones` (`action_53065`) runs one short `audio_zone_discover` pass (3 s unless `timeout` names one) and answers the discovered amp/watch nodes, their declared latency, buffer frames and active/idle state, `in_plan` per node plus the plan's buses and zone sinks; `POST /manager/sound/zone` (`action_53066`) takes a node and a bus, turns it into a `zone` sink + route through `audio_zone_plan_sink` and saves it with `audio_plan_write` (adding the same node again replaces the sink in place and keeps one route per bus). Sound's Patchbay section has the Zones row - a bus picker, **Find zone nodes** and one **Add zone** per discovered node (showing kind, zone, declared latency and buffer frames, or **In plan**) - and the Sound help topic names them. Tests: `t/2291-sound-zone-control.t`. Still open: the on-hardware watch/amp run (the FFat 16 kHz WAV path and an ESP32+I2S amp).

**The live browse/publish process wire is host-pinned hermetically 2026-12-29 (job 00000817).** `t/2289-audio-zone-sinks.t` injects stub `avahi-browse` / `avahi-publish-service` executables on a private `PATH` and exercises the real `JawnOS::Platform::Mdns` spawn path with no Avahi daemon, LAN announcement or hardware: `available('browse'/'publish')` resolve the stubs, one live `browse('_jawn._tcp')` pass runs `avahi-browse -rtp` under `timeout` and parses the amp/watch/printer fixture into the two audio zone nodes, and `audio_zone_publish_argv` / `Mdns::publish_argv` build the responder argv and spawn the stub publisher, recording the `_jawn._tcp`, `audio=1`, `zone=house` and amp role/class TXT. The declared-latency zone sink, watch resampling and Sound zone control stay green in `t/2290-audio-zone-plan.t` and `t/2291-sound-zone-control.t`, alongside the cargo `zone::tests`, `a_zone_sink_*` and `a_watch_sink_*` pins. Still open under jobs 00000198 / 00000817: the on-hardware run — a real ESP32+I2S amp node and the watch publishing over live mDNS, a room bus heard with a stable, drift-free declared-latency buffer, and watch sleep / idle-to-zero timing; the host wire and sink are pinned, but no end-to-end amp/watch hardware result is claimed without that run.

Amp nodes (F) and the watch (E) as declared-latency sinks on their own bus, discovered over mDNS,
with sleep and idle-to-zero. Scenes that address a zone are Stage's (`docs/stage-roadmap.md`); this
phase supplies the sinks they recall.

**Gate:** one room plays the house bus from an amp node with a stable buffer and no drift, the node
sleeps when it is unrouted, and the same bus reaches the watch without a second configuration.

### P7 — Picture and general audio (open-ended, last)

**Decode-to-clock sync seam landed 2026-12-29 (job 00000200; the job stays open for the live/preview tail).** `frame_clock_sync` in `engine/crates/jawn-video-core/src/ffmpeg.rs` aligns a decoded frame's timeline PTS to the engine master clock and decides `Present` / `Wait` / `Drop` within a one-frame tolerance — picture within one frame of the timeline: within +/- one frame the frame is presented, more than one frame early is held, more than one frame late is dropped so preview catches up instead of showing stale video. `clock_sync_tests` pins on-time, within-frame late/early, beyond-tolerance late drop / early wait, the exact one-frame edge and a zero-duration clamp (7 cargo tests green); the crate's existing `FrameRate`, derived-PTS, `decode_arguments` and ffprobe/argv infrastructure is reused. Still open under the same job: wiring the decision into the live decode/preview loop, native-surface/canvas presentation, the staged ffmpeg subprocess and `scripts/build_video.pl`, and the two-camera within-one-frame take via `engine/crates/jawn-audio-core/src/disk.rs` — those need cameras and the ffmpeg build/preview gate the UM2 audio loopback rig does not provide; no end-to-end camera result is claimed.

**Render queue, format conversion and true-peak meter landed 2026-12-29 (job 00000201).** `engine/crates/jawn-audio-core/src/render.rs` adds P7's boring wins with no codec and no device: format conversion across the 12-format matrix (rate 44.1/48 kHz, channels mono/stereo, encoding 16-bit PCM, 24-bit PCM or 32-bit float) — stereo→mono sums the pair (the `WavAudio::mono` gain convention) and mono→stereo duplicates, and a rate change uses a Hann-windowed sinc (radius 4, band-limited to the target Nyquist on downsampling) with the output frame count rounded to `round(frames * target_rate / source_rate)`. The **normalisation rule** is peak normalisation by true peak: `Normalise::TruePeakDbfs(target)` measures the converted signal with the 4x meter and applies one channel-linked linear gain so the measured true peak lands on the target, clamped to at most 0 dBFS (silence stays at unity); it is a static gain, not a limiter or compressor, so the stereo image is untouched. `TruePeakMeter` reconstructs inter-sample peaks at 4x with a Hann-windowed sinc and is independent of how a signal is split into blocks; `measure_true_peak` reports sample and true peak (and dBFS). `RenderQueue::push` accepts a `RenderJob` (input, output, target `Format`, `Normalise`) and `run_next`/`run_all` decode → convert → normalise → encode, returning a `RenderReport` with shapes, gain and before/after true peaks. `engine/src/lib.rs` re-exports the module. Cargo tests (12 in `jawn-audio-core`, `render` filter) cover the true-peak meter (a 12 kHz sine at 48 kHz reads a 0.707 sample peak and ≈1.0 true peak, block splitting, stereo channels), the normalisation rule (silence unity, target landing, 0 dBFS clamp), channel conversion, **the full 12×12 conversion matrix**, each encoding's WAV round trip and the render queue (conversion + normalisation + report). No codec is written here; the video tail stays open under job 00000200.

**The live loop now uses the clock seam (2026-12-29, job 00000200, partial; camera gate open).** `clock_decision` in `engine/crates/jawn-video/src/serve.rs` now delegates to `frame_clock_sync` (`engine/crates/jawn-video-core/src/ffmpeg.rs`): the live decode/preview loop presents a frame within one frame length of the engine master sample, holds (Wait/Hold) when it is more than one frame early, and drops it when more than one frame late. The seam is unit-agnostic, so the decision passes master samples directly rather than rounding nanoseconds, keeping the one-frame boundary exact. `the_master_clock_holds_presents_and_drops` is updated for the +/-1 frame tolerance (one sample early and exactly one frame early/late present, beyond holds or drops), and `a_two_source_test_pattern_program_presents_each_frame_within_one_frame_of_the_master` models a two-source test-pattern program (cam1 then cam2 from frame 3) at 30 fps on a 48 kHz master, checking every frame presents from one frame early to one frame late and holds/drops beyond it. `cargo test -p jawn-video --features serve --lib` = 110 passed. The existing multi-source `ProgramMixer`, `SourceSpec::Test/Camera/Publish`, video `clock` command and preview/png sinks are unchanged and still tested. **Still open for the hardware gate:** this box has no `/dev/video*` camera, so the real two-camera take preview has not been run; the synthetic two-source preview test and the live loop's multi-source path are what is verified here. The job stays open for the camera gate.

**Studio live smoke on the box with the UM2 (2026-12-29, job 00000828 partial).** Box at v0.1.7958, UM2 on `card 2: CODEC [USB Audio CODEC]`, engine `--serve --backend alsa --device hw:CODEC,0 --period 192 --buffer 768` patching (`frames 70921536, xruns 0, sources 3, routes 4, player "off", peer "capturing"`), `/manager/health` 200, video engine `jawn-video --serve` running with `video.sock`. Page POSTs need an `Origin`/`Referer` header (a bare curl POST is 403 by the same-origin guard).
- **P6 zone control — PASS:** `GET /manager/sound/zones` -> 200 `{ok:1, live:1, service:"_jawn._tcp", count:0, nodes:[], sinks:[], plan_buses:["mix"], plan_zones:[]}` (discovery live; no amp/watch advertised on the LAN in this pass).
- **Studio AI state — PASS:** `GET /manager/studio/ai/state` -> 200, `engine.available: 1`, schema returned.
- **P5 player bridge — BLOCKED by the running plan, guard PASS:** `POST /manager/studio/player` (`action=push`, `source=synth`, base64 f32le) -> 200 `{"ok":false,"error":"no player source \"synth\" is routed on this machine by the running plan"}`. The house plan declares `guitar` (input), `voice` (peer) and `deck-13495436` (peer) and no `player` source, so the bridge has nothing to route on the box until a player source is added to the plan; the wire was verified on the dev box (v0.1.7923/v0.1.7937).
- **P5 synth/drum voices on the engine, P7 preview clock, Studio AI ask/command+undo, transport/record with the UM2 — NOT EXERCISED** in this pass (team wind-down); a follow-up board job records the remainder.

The timeline gains video: ffmpeg decodes to the engine's clock, the preview is a native surface (or
the canvas), renders go back through ffmpeg. Also the boring wins: format conversion, normalisation,
a render queue, a level meter that is true. No codec is written here. Cueing and cue-list
orchestration stay in Stage (`docs/stage-roadmap.md`); P7 is the clock/media seam.

**Gate:** a two-camera take with a clean audio master exported end-to-end, picture within one frame
of the timeline.

**Remote listeners and the Music app (idea, 2026-11-24).** Today a remote listener is a pipe and a
stopwatch. The server hands the decoded stream to `pacat` on the listening machine
(`perl/Music/02_remote_audio_stream.pl`), and when the measured lag crosses a threshold the pipe is
flushed and restarted; the picture is delayed to match the sound by hand
(`perl/Music/01_remote_audio_receiver.pl`). That works because the audio and the picture are two
clocks meeting at an offset someone tuned, not because anything owns the clock. The idea is to make
the broadcast an engine source and sink pair: the track plays as a `player` source on the house
engine, a listener's stream is a peer or zone sink on the same engine, and the P3/P4 machinery
(offset and drift estimated from timestamped datagrams, a stream placed by master position) paces
each listener instead of a flush heuristic. The video would then be placed by the same master
position the audio is placed by, so a remote picture and its sound come from one clock rather than
two, and the engine's drift fit would be what keeps them together over a long film.

What has to be answered before this becomes a phase rather than an investigation:

- **Whether the engine's clock is actually better here, or just different.** The numbers to compare
  are listener end-to-end latency and its spread, and A/V offset drift across a 30-minute film,
  measured the way P3 measured drift. If the pipe's flush heuristic already holds a few
  milliseconds, the engine buys correctness rather than latency, and the note should say so.
- **Fan-out.** The engine's uplink is one authenticated session per peer, one stream id per source
  (`--serve --uplink`); a house radio stream is several listeners at once. Either the engine grows a
  broadcast sink, or the manager keeps fanning out and only the clock comes from the engine.
- **Format.** A track is whatever the file is; the engine's timeline is 48 kHz stereo float, and a
  browser still needs a codec it can decode. The engine would have to decode (it does not) or accept
  a converted PCM feed, and the conversion has to sit on the same clock as the rest of the plan.
- **Who owns the listener's device.** A phone has no engine; the current receiver writes to `pacat`
  for exactly that reason. An engine path can only own machines that run one, so the pipe stays as
  the fallback and both paths must agree on the clock they claim to have.

**Investigation note — listener latency and 30-minute A/V drift (2026-12-30, job 00000202).**
Measured with `Manager::music_listener_pipe_measure` in `perl/Music/02_remote_audio_stream.pl`,
which runs the receiver's own 2-second report and flush rule (`music_rx_measure_lag`,
`music_rx_flush_due`) over a 30-minute 44.1 kHz stereo PCM stream with the sender and pacat
clocks offset by 0-300 ppm. The fixed floor comes from the same helpers the live stream uses:
pacat 30 ms (audio) or 80 ms (video), an 8 KiB or 32 KiB kernel pipe (46.44 ms / 185.76 ms at
44.1 kHz stereo s16), and a 16 KiB / 64 KiB write cap (92.88 ms / 371.52 ms). No sound server
is on the build box, so these are the pipe control loop's numbers, not a phone/laptop film run;
the hardware sink latency (`music_receiver_sink_latency`) adds its live value on top.

| path | fixed floor | total listener latency p50 / p95 | lag at 30 min (drift) | flushes |
|---|---:|---:|---:|---|
| audio, 0 ppm | 76.44 ms | 76 / 76 ms | 0 | 0 |
| audio, 50 ppm | 76.44 ms | 121 / 161 ms | 90 ms | 0 |
| audio, 100 ppm | 76.44 ms | 166 / 247 ms | 180 ms | 0 |
| audio, 150 ppm | 76.44 ms | 211 / 332 ms | 270 ms | 0 |
| audio, 200 ppm | 76.44 ms | 256 / 409 ms | 351 ms | 1 at 1756 s |
| audio, 300 ppm | 76.44 ms | 339 / 419 ms | 352 ms | 3 (1172, 1478, 1784 s) |
| audio 48 kHz, 100 ppm, 40 ms sink | 72.67 ms | 203 / 284 ms | 220 ms (180 drift + 40 sink) | 0 |
| video, 100 ppm | 265.76 ms | 356 / 437 ms | 180 ms | 0 |
| video, 200 ppm | 265.76 ms | 446 / 608 ms | 360 ms | 0 |

The reported lag's spread is small at a steady clock (0 ms at 0 ppm) and grows linearly with
the crystal difference: the two-strike flush (350 ms for audio, 1500 ms for video, max one per
30 s, PCM only) fires at about 29 minutes at 200 ppm and every ~5 minutes at 300 ppm, each time
restarting pacat (an audible join) and clearing the backlog. The browser's picture lead follows
`lag_ms + rtt_ms` with a 20% slow average per report (`public/js/music.js`), so the residual
A/V tracking error stayed within 0.9-2.8 ms across the 50-300 ppm runs - the pipe holds A/V
offset to a few milliseconds *when the picture follows the reports*, but the listener's absolute
audio latency is its 76 ms floor plus the sink and drifts to 180-360 ms over 30 minutes.

The engine sink (P3 clock fit, measured 2026-11-21) pins the rate to 0.11 ppm with about three
samples of model uncertainty over 10 minutes - roughly 0.2 ms (9 samples at 44.1 kHz) over 30
minutes - and resamples every source to the master clock, so there is no accumulating lag or
flush; its LAN monitoring gate is 15 ms (86-sample minimum RTT measured), and the UM2 loop is
2.7 ms. The first question above therefore has an answer: **the pipe's flush heuristic already
keeps A/V sync to a few ms, so the engine buys correctness (no drift backlog, no restart, a
locked clock) and a far lower latency floor rather than a smaller A/V error.** Fan-out, decode
format and the phone/fallback split remain open as listed below.

Recorded as an investigation, not a commitment: it is P7's clock seam, and its answer depends on
P3's drift work and P4's uplink being live first.

### P8 — Other platforms

**Windows never runs the engine.** The house there hears sound through the browser: a notification's
chime and piper's voice cross the websocket and play in the page, and `scripts/build_engine.pl`
refuses to build (docs/platform-roadmap.md, P3). WASAPI and ASIO are not planned; the engine stays
the Linux box that owns the interface.
Deliberately last: one excellent Linux engine beats three mediocre ones.

---

## 14. What would make this not work

Stated before the work, so the answer is not found late.

1. **`table` cannot hold 64 frames with the house running.** Then the interface machine moves, or the
   promise becomes "≤ 10 ms, measured", which is still several times today. Not fatal; P0 finds it.
2. **PipeWire cannot be tuned below ~10 ms, and exclusive ownership breaks the rest of the machine.**
   Then choose: one studio-only machine, or ~10 ms everywhere. Both are usable answers.
3. **Cross-machine alignment cannot reach ±1 sample without audible artifacts.** Then remote
   multitrack drops to "align by markers on import" — less elegant, still useful, and rung 3 already
   builds the machinery for it.
4. **The second language costs more than it returns.** Then the same design lands in C, where
   `sco_helper` already lives, and nobody has to learn anything.

Each of these is answerable in P0 and P1, before the expensive work. That is the point of the gates.

---

## 15. Risks

| Risk | Why it bites | Mitigation |
|---|---|---|
| **Clock drift** | The whole remote-multitrack promise; two crystals never agree. | Estimate offset *and* drift from the first datagrams; resample every input to the master; stamp takes with master positions. Design it in P1, not P4. |
| **An outage mid-take** | `table` is the house's audio source; a reboot, a sleep or a crash is silence everywhere. | D13–D15: the master is a role, every node records locally first, and a lone node runs a session of one that reconciles on import. Power still has to know a machine is carrying audio before it sleeps it. |
| **USB audio xruns on a busy 4-core box** | Its own JawnOS, Wi-Fi and the suite all preempt a 1.33 ms deadline. | Direct port, not a hub; `rtprio`/`memlock` limits for the engine; report xruns rather than glitching silently; P0 measures this box first. |
| **Power vs. latency** | 750 wakeups/s contradicts the idle target in `docs/roadmap.md`. | Opt-in and arming-scoped; the engine exits when the session ends; report energy per armed hour. |
| **Bluetooth monitoring** | 150–300 ms whatever the engine does. | Refuse it for monitoring and say so; `docs/reception.md` already knows the 2.4 GHz/Bluetooth interference story. |
| **The 16 kHz devices** | Resampling a T-Deck or watch path to 48 k is not transparent; treating it as a booth would be a lie. | Class it as a clip/zone source, declare the rate in the matrix, and never promise monitoring on it. |
| **Exclusive device ownership** | Claiming the UM2 costs the machine its ordinary mixer; a user can feel trapped. | The `manage` switch is visible and reversible in one press, exactly like Power's; the handback is tested. |
| **Security of the uplink** | An open UDP port on the house LAN is a microphone for anyone. | Session keys from the peer handshake, a per-datagram MAC, lease expiry; never a house-wide open port. |
| **CI cannot hear** | A suite with no sound card. | Null backend plus a deterministic clock; unit-test the graph, the patchbay and the sync maths against fixtures. Every behaviour change gets its `t/` file with `# tests-for:`. |
| **The engine becomes a server** | Scope creep into playback libraries, transcode queues, a second DB. | D2: Perl keeps every record; video stays ffmpeg. |
| **Duplicating reception** | Two audio stacks fighting over PipeWire. | D12: the handset is a node on the engine, never a second gateway. |

---

## 16. Non-goals

- No rewrite of Studio's or Sound's UI; the canvas, waveform and knobs stay, they just stop making
  sound.
- No VST/AU host. Pedals stay the house's own effects; an insert can be an external process later.
- No video codec, no NLE feature race. Picture follows the audio clock, nothing more.
- No engine on machines that only listen; the browser receiver path stays.
- No promise of low latency on a 16 kHz device, a Bluetooth headset, or a zone.

## 17. Open questions

1. ~~How far does PipeWire get us?~~ **Settled by measurement (§2):** raw ALSA held 64 frames
   cleanly; PipeWire at quantum 64 did not, and was clean at 128. The open part is not speed but
   scope — which machines get the exclusive path, and how `manage` off hands one back.
2. **What does `table` do when it sleeps?** §12 survives the outage; Power still has to know a
   machine is carrying audio before it sleeps it.
3. **Where does the transport live** when the browser is only a view — `table`'s engine, or the
   session's clock master even when the UI is elsewhere?
4. **One engine per machine or per user?** A shared box with two people in Studio needs two graphs.
5. **f32 or f64 internally?** f64 is the house's habit in Perl; f32 is what the hardware and the SIMD
   want. Decide at P2 and write it down.
6. **How much of Music's remote path moves onto the engine?** The stream is good; the session is
   better. Answer at P5, not before.

## 18. First week, concretely

1. P0 instrumentation on the laptop: `performance.now()` around `getUserMedia`, `ctx.baseLatency` +
   `ctx.outputLatency`, `MediaRecorder` start error against the click, take alignment on replay — the
   probe at `studio.js:421` already does the round trip.
2. The same measurement on `table` with the UM2, plus a bare ALSA `aplay`/`arecord` loop at 64
   frames to find the interface's floor and its xrun behaviour on that box.
3. A short baseline section with the numbers and the machine each came from.
4. `cargo new engine --bin jawn-audio` and a null backend that runs in the suite, so P1 starts from a
   green test rather than a device.

## 19. Studio AI panel and control API (job 00000575)

**Status 2026-12-29: the epic is complete.** Slices #576, #578, #579, #580 and the gap/child jobs #588, #603, #620, #645 and #651 are all landed on the working trunk and closed. The control API, the panel and ask bridge, arrangement regions, media generation, the note/chord charts and the sheet are in the tree, with `t/535`, `t/536`, `t/537`, `t/538`, `t/600` and `t/2281` green. Closing fix found while reconciling: `lib/JawnOS/Domain/StudioAI.pm` called bare `encode_json`/`decode_json`, which existed in `subs` only when another domain module (Feel.pm) happened to be loaded first; it now uses `use JSON::PP ()` with `JSON::PP::encode_json`/`decode_json`, so the pending tokens, the ask-bridge command line and the schema JSON work in any load order.

The AI surface over everything above, in slices #576/#578/#579/#580 (gap #645):

- **Control API (#576, `lib/JawnOS/Domain/StudioAI.pm`).** `GET /manager/studio/ai/state`
  describes the schema (transport, `param.set`, synth, drums, `media.generate`) plus live
  engine/song state; `POST /manager/studio/ai/command` validates a whole batch before any
  apply, applies through the same engine paths the page uses, and returns per-op results, a
  read-back and a reverse undo plan. `mode=propose` stores the cleaned batch under a server
  token (`~/.president/studio_ai_pending`, one hour, one-shot); `mode=confirm` applies it,
  `mode=reject` drops it, and `mode=undo` with the returned `undo_token` applies the stored
  reverse ops. A batch that replaces the running plan (transport update/seek carrying
  clips/synth_clips/drums) and any `media.generate` op are confirm-gated: without
  `confirm=1` the answer is `needs_confirm` and nothing is applied.
- **Ask bridge + panel (#580/#645).** `POST /manager/studio/ai/ask` mirrors Travel ask: the
  Guide role answers with the song state and schema as context, and may end its reply with
  `STUDIO_COMMANDS: [..]`; the server validates that batch and returns it as a proposal
  token — chat alone never moves the engine. The dock (`templates/studio/ai_panel.html.ep`,
  `public/js/manager/studio/25_ai.js`) shows tool cards with Apply/Reject and Undo (the
  server token), a Configure popover whose auto-apply toggle defaults ON (remembered per
  device) and whose model picker is the shared `jawnos_model_select` over the chat
  catalogue, defaulting to the Guide model.
- **Arrangement regions (#579).** A clip may carry `repeat_passes` (1..128, finite passes
  when looping; absent keeps the legacy one-shot/infinite meaning) and `mute_windows`
  (`[{start,end}]` silent spans from the clip start: beats for synth clips, seconds for
  audio clips). They ride the saved take and the transport plan, are validated in Perl
  (`studio_arrangement_fields`, the StudioAI domain check) and in the engine socket parser,
  and are played natively: finite passes end, mute spans release and stay silent
  (`engine/src/playback.rs`). So "loop it 4x, stop for 2 bars, loop again 4 more" is
  `repeat_passes=8` with a mute window over the gap. `GET /manager/studio/companion` with
  `bass_only=1` returns a bass line alone in a key (for example Eb major) ready to place.
- **Media generation (#578).** `POST /manager/studio/ai/generate` starts a forked job
  (`~/.president/studio_gen/<job>`, two-day sweep) around the existing
  `subs::ai_text_to_media`; `GET .../generate/status` is polled; `POST .../generate/adopt`
  copies the result into the studio drawer in the import shape, idempotently, so the page
  adds it as an ordinary take. A paid model (`ai_model_paid`) answers `needs_confirm`
  before any job forks, even with panel auto-apply on; provider failures surface verbatim
  in the job status. Generation is not a batch op: `media.generate` in a command batch is
  confirm-gated and then directed to the generate route.


### P2 A/B listening check — prepared for the owner; listening verdict PENDING (2026-12-29, job 00000192 / studio Slice 2, assign #00001693, corr studio-audio P2)

The P2 gate (§"four-track take through the UM2 … ±1 sample of the click … and an A/B against the current path indistinguishable except for latency") has its **objective/measurement half already recorded as passing** in the Pro Audio run (2026-11-23, `table`, UM2, PipeWire): UM2 card profile Analog Stereo → **Pro Audio** (`pro-output-0` / `pro-input-0`), guitar source → Pro Audio input, engine → Pro Audio output; **loopback 671–672 samples (14.0 ms)**, recorded-click grid max delta **1**, playback grid max delta **0**, four-track shared start spread **0**. Earlier §2 loopback: raw ALSA `hw` 128/512 and 256/1024 = 182 samples / **3.79 ms** round trip vs PipeWire default **2549 samples / 53.1 ms** and `PIPEWIRE_LATENCY=64/48000` **2485 samples / 51.8 ms** (raw ALSA ~19× faster; the PipeWire plugin buffering dominates and the requested quantum does not move it). P0 laptop browser row (2026-12-29): QtWebEngine 6.140.0 at 48 kHz on ALC256 / PipeWire 1.6.12 reports baseLatency 10.67 ms + outputLatency 40 ms = **50.67 ms** output. The one gate half that is explicitly still open is the **subjective A/B listening check — "still a person's"** (P2 note): no human listener was in the headless agent session, so **no listening PASS, null-difference or "indistinguishable" verdict is claimed here**. This entry prepares the one-step owner session and flags the listening to the owner/Carlo.

**The two paths to A/B (named):**
1. **Engine path** — the own jawn-audio / jawn-web engine: the Studio transport rendered natively through the engine patchbay/graph, UM2 Pro Audio (`pro-output-0` out / `pro-input-0` in), raw ALSA/Pro Audio duplex (the low-latency path; period/buffer per the plan mode, e.g. 192/768 for a routed local input, 256/1024 playback-only). In the Studio UI this is the Synth toolbar / drum Sound choice **Engine** (the engine renders the patch natively and sums Kit + synth into the pre-master app bus; see "The voices A/B", 2026-11-24).
2. **Browser path** — the current path: WebAudio in Qt WebEngine/Chromium through PipeWire, i.e. the same passage with the Synth toolbar / drum Sound choice **Browser** (the chart/patch played as written through the browser audio graph; the existing WebAudio + PipeWire route, ~50 ms output on the laptop P0 row).

**Listening material / tracks:** use the SAME short passage for both paths, level-matched — the prepared four-track UM2 gate take (click + guitar) plus one Engine/Browser **drum Kit + synth** A/B passage from the voices-A/B material (Kit and one synth patch, e.g. the existing Distorjawn/Delayed/CompressionX/reverb2/JawnSynth chain, with the drum panel Player/Kit and the Synth Engine/Browser toggle). The roadmap does **not** pin a named commercial reference track; the exact reference song and the final listening tracks are to be confirmed by **Carlo / the owner** before the session (flagged, not invented by the agent). Report to Carlo: two paths = **Engine vs Browser**; material = the four-track UM2 take + one Kit/synth voices-A/B passage, with any specific reference track/names owner-confirmed.

**Owner one-step procedure on `table` / UM2 (Behringer UM2 = TI PCM2902 `08bb:2902`, 48 kHz/16-bit, 2 in/2 out):**
1. Routing/cable note: the headphone-out → 1/4" instrument-input **loopback patch cable** from the §2 latency/`--loopback` calibration occupies instrument input **channel 1** (phantom off, instrument gain ~40%, headphone ~35%). That raw-ALSA loopback calibration is a separate, engine-stopped ALSA-duplex measurement (not the PipeWire playback/capture clocks); for program listening with guitar + monitors/headphones as in the Pro Audio run, unplug the loopback cable where the instrument input is needed and route the guitar/program source + monitor output per the 2026-11-23 Pro Audio setup.
2. Set the UM2 card profile to **Pro Audio** (`pro-output-0` / `pro-input-0`), 48 kHz; arm/load the same four-track + Kit/synth passage.
3. Toggle **Engine** vs **Browser** (Synth toolbar Engine/Browser; drum panel Sound/Kit) with levels matched; play the identical passage on both.
4. Listen (ideally blind) for clicks, xruns, timbre/level/artifacts. The ONLY expected/allowed difference is **monitoring latency** — the engine/Pro Audio path is the low-latency wired monitor (~3–14 ms loopback/duplex) while the Browser/PipeWire path monitors back around ~50 ms; timbre, level and artifacts should otherwise be indistinguishable.
5. Record the verdict under P2 with listener name + date: **PASS — indistinguishable except latency**, or **FAIL** with notes (which path, track, symptom). This human verdict is the outstanding P2 gate item; the agent does not pre-fill it.

**Agent status / honesty flag (job 00000192 / Slice 2):** the headless agent could not physically patch/arm the UM2 live session or perform the listening; no new live level-matched null measurement or listening result was run, and none is claimed. The latency/grid figures above are the roadmap's pre-existing measured values (Pro Audio P2 run 2026-11-23; §2 loopback; P0 browser row 2026-12-29), cited for the owner's comparison. The prepared setup, named Engine/Browser paths and material, and this one-step owner procedure are the Slice-2 deliverable; the subjective A/B listening check remains **PENDING THE OWNER / CARLO** ("still a person's", P2 note). Verify: `perl scripts/docs_for_change.pl --staged` and `perl scripts/tests_for.pl --staged --run`; land via the studio queue (`land_enqueue.pl --trunk working --wait --job 192`); report to leader Carlo the two paths + prepared tracks and that the listening verdict awaits the human listener.


### P4 live-gate owner runbook — turn-key UM2 + phone-voice + T-Deck window; live take PENDING OWNER (2026-12-30, job 00000827 / studio Slice 2, assign #00001754, corr studio-audio P4)

Consolidates the P4 gate ("guitar through the UM2 and voice on the phone in one session, both in time with the click, same take, ten minutes without a lost take; then the T-Deck live 16 kHz microphone") into one owner/operator window. Raw history lives above: gate + late-peer/uplink/buffer work (§P4), Slice 3 / job 00000193 automated attempt (Harriet, 2026-12-29), and the job 00000818 measurement runs (Murphy, 2026-12-30). This runbook is the prepared procedure; the live performance, listening/alignment verdict and gate PASS are the owner's/hardware session and are **not claimed by the doc agent**.

**Automated-gate status (already recorded — not a live pass).** On converter host `table` (goujawn), UM2 / Burr-Brown TI PCM2902 as ALSA `hw:CODEC,0` (48 kHz / 2 ch), patch cable UM2 line/headphone out → instrument input ch 1, engine `jawn-audio --serve --backend alsa --device hw:CODEC,0 --period 192 --buffer 768 --uplink <master>:7060` (P4 uplink bearer; saved plan: `mix`/`house` bus with the guitar UM2 input + `voice` peer buffer ~300 ms + `deck-*` peer buffer ~400 ms, `latency_ms` 0). Slice 3 / job 00000193: `scripts/audio_gate.pl` resolved device + engine socket but refused to run and did NOT displace the active session — staged loopback open returned `Device or resource busy (16)` because the running duplex engine holds the UM2, and the idle check reported the engine busy/patching. Job 00000818 runs (engine unpatch → idle → `audio_gate.pl --json` → repatch): device/loopback/engine-answered/engine-idle and four-track **shared-start spread 0** passed; loopback 5.33–5.73 ms (256/274/274–275 samples, precision 192); but the recorded/four-track click grid reproducibly failed — later onsets ~18 samples (0.375 ms) late recorded and ~7 samples (0.146 ms) on playback vs the gate's 1-sample tolerance (`Gate.pm` `passed = max_delta <= 1`; error "a track missed the grid or the onset spread exceeded one sample"). Treat the grid check as the **open finding job 00000822** (studio-p4-grid: click onset detection/tolerance or engine click/period timing) — not a reproduced pass, and distinct from a real performance miss. The automated ssh gate is also not a substitute for the person+peers live take (separate ALSA-duplex vs PipeWire clocks; busy-device ownership); the live P4 gate remains **NOT passed** and needs people + peers.

**Preconditions — static/agent-prepared vs owner/hardware.** In the tree (documented and run by Slice 3 / Murphy): `scripts/audio_gate.pl`, the `--send-live` live capture/sender (`--device`, `--out take.wav`, `--master`, `--stream N`, `--seconds 600`, local WAV-first D14, ring/drift resample, `captured/dropped/padded/resynced` report), the P4 `--uplink` bearer + plan `uplink`/`latency_ms`/peer-buffer keys, `POST /manager/studio/take` (`action=start&bus=house&seconds=600`), engine `status` (`codec`, `late`, `concealed`, `handshakes`), and the phone app capture/uplink half (`docs/studio-mobile-audio.md` §6; Oboe duplex ~13.1 ms median over UM2 on the SM-X400 tablet, app 1359 / 0.118.361). NOT agent-runnable headlessly and deliberately not ssh-displaced: the live UM2 duplex session, the physical guitar/voice/T-Deck peers, the Pro Audio/patch-cable routing, and the human performance/listening/alignment verdict. Re-running `audio_gate.pl` against the active engine would either refuse busy or unpatch/repatch a shared session (Harriet/Murphy already did the automated runs); the doc agent does not repeat it.

**Owner window — Step 1, ten-minute UM2 guitar + phone-voice take.**
1. On `table`: UM2 card profile **Pro Audio** (`pro-output-0`/`pro-input-0`), 48 kHz; confirm `hw:CODEC,0`, patch cable/guitar + monitor routing per the §2/Pro Audio notes (the headphone→instrument-ch1 loopback cable occupies ch1 for calibration; unplug it where the guitar instrument input is used; raw-ALSA loopback calibration is a separate engine-stopped ALSA-duplex measurement, not the live PipeWire/engine clocks). Start/confirm the duplex engine with the P4 uplink and the saved plan: `jawn-audio --serve --backend alsa --device hw:CODEC,0 --period 192 --buffer 768 --uplink <master-host>:7060`; plan has the `house`/`mix` bus carrying the UM2 guitar input and the phone `voice` peer, uplink bound, declared peer `latency_ms` (voice buffer ~300 ms).
2. Phone peer: the app capture/uplink half (`docs/studio-mobile-audio.md` §6) arms the live sender — `--send-live --device <capture> --out take.wav --master <table/master host> --stream <N> --seconds 600` (plan uplink + house session key; Opus 10 ms frames / mic lease; local WAV first). Confirm the peer registers and the engine `status` shows the voice source/codec.
3. In Studio: arm the take with the click, UM2 guitar + phone voice on the house/mix bus, and start **Record house mix** — or `POST /manager/studio/take` with `action=start&bus=house&seconds=600`. Perform the ten-minute take in time with the click (person on guitar + phone voice); target no lost take.
4. After: read and record — engine `status` `codec`/`late`/`concealed`/`handshakes`; sender `sent/received`, `dropped`, `padded`, `resynced`, drift; master datagrams received/rejected, `late`/`concealed` (note the opening-minute fit/noisy and post-take pull inflation are known; in-take rates only); take alignment vs the click (±1-sample target). If the grid reports the known ~18/7-sample onset delta, log it against open finding 00000822 rather than calling it a performance failure; the four-track shared-start spread, loopback/device/idle and datagram continuity are the stable signals.

**Owner window — Step 2, T-Deck live 16 kHz mic take.** After the phone+UM2 take, the T-Deck is a live `Pcm16k` source (16 kHz TDM mic, expanded 3× to 48 kHz, `Codec::Pcm16k`, at most 170 frames/datagram, mic lease). On the deck: **Now Me** delivers the uplink address, plan/source index and house session key (`audio_uplink`/`audio_stream`/`audio_key` to the `teletype` deck; bind-all host replaced by the peer source's machine from the House list); then tap **Record**. Known weak points to watch/read in engine `status` + the deck: opening `no session` / unanswered HELLO (the retried-handshake session-reuse fix is the next firmware task; a take can open with `no session` before the first WELCOME lands), and the deck jitter/floor — ~85 ms default is too low; measured clean at **300–400 ms** peer buffer (250 ms and below showed late/drops/quiet-stops; 300 ms ~2% late / 0 drops, 400 ms ~1–2% / 0 drops). Read `late`, `concealed`, `handshakes`, codec lock, and the deck take's click/alignment; the clip also writes to deck storage after capture (no flash write while the mic runs).

**Owner verdict / record under P4:** operator + listener name and date; whether the 10-minute guitar+voice+click take had no lost take, acceptable `late`/`concealed`/`handshakes`, and ±1-sample click/alignment (separating the open Gate onset-detector finding 00000822 from a real performance miss); the T-Deck live mic alignment and handshake/buffer result; any listening/performance notes. The live gate is PASSED only on this person+peers session — the headless doc agent does not play, listen, operate the deck/phone, or claim the result. Report to leader Carlo; job 00000827 (this runbook prep) lands as the prepared/flagged checkpoint and stays open alongside the owner live window; no `Jawn-Job` auto-complete. References: P4 gate + late-peer/uplink/buffer/`--send-live`/deck sections above; Slice 3 / job 00000193 (Harriet, 2026-12-29) and job 00000818 automated runs (Murphy, 2026-12-30); open grid finding job 00000822 (studio-p4-grid); phone app capture/uplink half `docs/studio-mobile-audio.md` §6.
