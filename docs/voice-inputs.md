# Voice inputs beyond the watch (desktop, phone, Pico)

The watch is live (see `docs/voice-wake-words.md`). The **T-Deck is next**: it has
fallen behind and must be brought to the watch's feature set before this file's other
input sources matter — the checklist lives in `docs/voice-wake-words.md` under
"T-Deck parity". The deck's typed **Pen page** now reaches both the Guide and Pen (see
"T-Deck parity" below); the other sources here are still a design, and the decision
points are still open.

## Desktop listener (landed)

The Linux desktop now has the piece this file designed: `desktop/jawnos-voice-daemon`
(turned on with `jawnosctl voice enable`). It captures 16 kHz mono from
PipeWire/PulseAudio/ALSA, gates on the **same** `hey_jawn` microWakeWord model and
`micro_features` front-end the watch uses (`desktop/wakeword/` compiles them for the
host from `~/jawnos-fw`), endpoints the question on the room's own floor, sends the clip
to `/manager/help/listen`, runs the turn through the spoken brain
(`/manager/sound/wake/ask`, which can act), falls back to the Guide's plain question
route (`/manager/help/ask`) for a question the brain does not claim, and speaks the
answer with the house Piper voice. The wake phrase is stripped before the Guide sees it;
a follow-up window mirrors the Help window's Converse mode. With **Only answer when it's me**
on in Sound's Voice row, the listener asks `/manager/help/listen?gate_only=1` before the
spoken brain runs: a clip whose diarized clusters do not match the owner's enrolled voice
is ignored, without a reply or a turn.

While the question is still being recorded the daemon sends rolling provisional reads to
the same listen route (marked provisional, so they file no prosody), and the floating
Jawn's bubble shows the words as they arrive instead of staying silent until the clip
ends. The last read, taken as the pause begins, holds every word: when it lands, the turn
runs from it and no second full decode is paid, and the clip still goes back once for the
prosody reading alone, off the critical path. A final read that comes back as a lone
letter or one of whisper's stock silence lines ("Q", "Thank you.") never replaces a
sentence the person actually said, and a failed final read falls back to the rolling
words. The pre-roll is a little over a second, so the gate's half-second average does not
cut the opening words (or the phrase itself, which whisper once read as "Q"); a bare
"John, …" or "Jawn. …" left by a dropped "Hey" is stripped too, as is the sentence form
whisper sometimes returns for the phrase ("You're John. …"), without touching a name
followed by a word or a possessive. Every read is the same whisper model on the clip that
was just captured, so there is no separate streaming model to drift from it. Endpointing
measures the sample-to-sample (high-pass) level over a short smoothed window and tracks a
slow room floor, so a laptop's steady microphone hum or ducked media no longer keeps the
capture open to the twelve-second maximum.

With **Ignore sound playing on this machine** on (the `filter_machine` setting), the
daemon first loads PipeWire/PulseAudio's WebRTC echo-cancel module with a private source
and sink, moves the playback streams on the machine's default sink into that sink (it
forwards them to the real sink, so nothing is silenced), and captures the cancelled
source. It asks the canceller for WebRTC's mobile AEC: full AEC3 pins a core at
~47% after any playback has gone through the module on the laptop, while the
mobile canceller holds ~6% and cancels the built-in speakers at least as well.
The show or song is cancelled at any volume while the person's voice passes
through, and a new playback stream is moved into the canceller within a few seconds; on
stop or a route change the streams are moved back and the module is unloaded. While the
canceller runs, the microphone source volume is held at 30% (restored on stop) so a loud
speaker cannot clip the captured echo, and a small level gate hides the canceller's quiet
residue from the wake gate while near-end speech still passes. A marker
file lets the next start undo the routing after a crash (the module keeps forwarding
audio meanwhile). Where the sound server has no echo-cancel module, the daemon falls
back to capturing the monitor source and comparing short-time level envelopes with the
microphone every 100 ms; machine-only frames are fed to the wake gate and pre-roll as
silence while the person speaking over it passes through. The fallback is a few thousand
arithmetic ops a tick in pure Python, with no FFT and no second model.

When the audio engine owns the machine and the plan declares a local `voice` source,
the listener captures the engine's published `jawn_voice_aec.monitor`: the engine
subtracts its own output block from the microphone with a pure-Rust echo canceller,
plays the cleaned voice into a private null sink, and reports the source as
`voice_source` in its status. The listener then runs the PipeWire `module-echo-cancel`
WebRTC stage over that cleaned source as a residual suppressor, using the machine's
default sink as its reference, so speech from a song or from JawnOS itself cannot
wake the gate; `input: engine` follows it until the engine or plan goes away, then
falls back to the module path, and an empty (system default) setting follows it too
because an ALSA duplex plan hides the card's PipeWire capture node. While it runs the
listener holds the engine's microphone source at 30% and restores it on stop, the
same protection against clipping the captured echo; on an ALSA card, where there is
no PipeWire source volume, it lowers the card's own `Capture` control by the same
10.5 dB and restores it, floored at index 47 so a card whose microphone already
runs at that level (the laptop's built-in mic) is never driven lower and the
wake gate stays audible; the residual WebRTC stage does not lower the cleaned
source a second time.
Because an engine restart or backend change unloads and recreates that private sink,
the daemon confirms every few seconds that its capture stream is still on the node it
opened (`pactl list source-outputs`): PulseAudio/PipeWire move an orphaned stream to
the default source (silent `jawn_system.monitor`) instead of ending it, so an arming
listener would stay armed and deaf; it reopens the mic on the expected node instead.

The gate is off by default and is an explicit opt-in (`jawnosctl voice enable`), which is
the privacy default this file asked for. A wake claims the room through the house arbiter
(`docs/voice-wake-words.md`, "Multi-device arbitration"): the desktop starts its capture
and listening ring at once, runs the claim behind it, and cancels the capture (restoring
the room's volume and listening notice) if another listener wins. The ring turns light
blue the instant the wake starts a capture, green once he understands the words, and red
for a few seconds when he heard nothing or hit an error; the native widget watches the
state file so the change lands at once instead of on its next poll. It plays no listening
chime: a tone through the laptop speakers lands in the open microphone and masks the
command. The web page's clip listener likewise claims on a deliberate listen without a
chime. The phone's companion claims on its double-tap listen and plays no listening chime.
The phone also listens for the wake word itself now: `JawnWakeService` is a
`microphone` foreground service running the same microWakeWord model and
`micro_features` front-end through a native library and the TFLite runtime, with the
phone's Sound -> Voice controls (`mode`, `Start listening`, `Stop listening` and the
per-device `Preference`) driving it through the app's `JAWN_WAKE_WORD` broadcast and
the same `voice-state.json` the desktop listener writes. On a detection it releases the
microphone, makes a passive claim with the model probability and hands the turn to the
companion overlay's recognizer; the gate stays paused through the listening
conversation and re-arms when it ends. When it is on, the desktop app owns its lifetime:
`jawnos-desktop` starts it with the session and stops it on quit; a crash is caught by the
desktop-pid marker the daemon watches, so the microphone does not outlive the window. A
`jawnosctl voice enable` on a machine with no app is a standalone run. Mic selection is the `input` setting in
`~/.config/jawnos/voice.json` (`jawnosctl voice enable --input NAME`), also exposed by
the Sound app's **Voice** pill and the taskbar's Sound panel. The setting may name
`engine`, which follows the `jawnos-audio` patchbay's bound input node (`plan.inputs`)
and reopens the mic when the plan changes. While the gate is armed the draggable Jawn
on the desktop wears a listening ring; his speech bubble carries the transcript
and the answer and every status line, and hides after ten seconds without
interaction. The menu's Stop listening row stops the listener. The
whole Jawn steps off the glass while a video is fullscreen.
He is event-driven, not a poll. The eyes are fed by an X RECORD listener
(`desktop/jawnos_desktop/pointer.py`): the X server reports motion only when the
pointer actually moves, so a still desk costs nothing, and the eyes land on the
sample the web companion sees. Where RECORD is not available (a Wayland
session, no `DISPLAY`) he falls back to a slow two-second poll. Every XRecord symbol
is bound by name, so a `libXtst` that ships `XRecordFreeContext` and
`XRecordFreeData` but not the older bare `XRecordFree` still starts the listener
instead of dying on an undefined symbol, and the motion range is described
at its C width with the all-clients spec, so the server accepts the record
context instead of answering `BadMatch`. The page's
layout report already carries the obstacles, the spots and the front window; it
now carries the `character` too, so a character swap and a step off an app
window happen on the frame the page writes that layout instead of on the next
heartbeat, and the page writes it when the front window changes, not on a
timer. The `XRecordInterceptProc` callback takes the closure first and the
`XRecordInterceptData` second; that ordering is what keeps the GTK eyes moving.
The Android overlay's partner page is served `no-store` and its state reading
carries the jawnos version, so after an update the floating phone face reloads
and picks up the current (canvas) rig instead of an old cached page.
The default output is ducked to 10% while the question is recorded, then restored before the
reply — a film or song on the speakers is not sent to whisper — with a durable volume
marker and startup recovery. The turn runs through the spoken `voice_brain` the watch
uses, so it can act (play/pause, appointments, notes) and ask its own confirmation.
A fresh **Hey Jawn** while the Guide is thinking or a reply is playing interrupts the
turn: the old reply is dropped (playback is stopped through a cancel event, and the
superseded turn touches no state), and the new command is recorded at once. Spoken
replies carry a response kind — answer, action, question or error — and the Guide
associate's Configure menu has a Response types dropdown of checkboxes shared with the
desktop listener. Answers, questions and errors speak by default; action confirmations
(music, window and screen changes, app writes) stay silent unless Actions is ticked.
The voice card and the speech bubble (and its native desktop widget) each carry
Mute next to Hide: pressing it stops the reply that is speaking now - a server
`say_it` child, browser speech, or the listener's own Piper playback - without
changing the next answer's speech. A wake word while a reply is playing
interrupts it the same way, including a reply the server or page is speaking. Those
Mute controls stop one utterance only; the spoken commands "Please don't say
anything" and "Mute yourself ongoing" set the global `assistant_speech_muted`
switch (synced, checked before every reply on the panel, desktop listener, watch
and local `say_it` path), and "Speak your replies again" clears it. Say
"stop the wake word" to keep the listener on without requiring "Hey Jawn" (the
any-speech mode), and "start the wake word" or "resume the wake word" to
require the phrase again; "stop listening" turns the listener off.
On an X11 desktop the floating Jawn is the native widget the desktop app owns:
`jawnos-desktop` starts it with its pid and stops it when the app quits, so
closing the app does not leave him running. It is an always-on-top, draggable
GTK face with a listening dot and pulsing ring and the same speech bubble as
the WebUI companion (240px panel, tail, open/close controls, chat pair,
composer and action pills); the Android overlay draws the same bubble and
listening view natively, which hides the page companion on that machine while
it runs and steps off the glass during a fullscreen video. Its right-click menu is the same spec
the page companion renders (`/manager/sound/wake/menu`): status, number 1
position, outfit, listening, open and quit live on both surfaces. A bare pause
is taken as the Music transport, so "pause Star Trek" does not become a search.
The page reports its in-app windows and the companion's ranked spots, so the
floating Jawn steps to a clear usual spot instead of covering the Music player.
Only "Hey Jawn" fires: `jawn_do` is still the same model bytes. A turn whose action
needs the browser (pressing a window control) is refused rather than run blind.

**One microphone, two listeners.** The ultrasonic chirp mesh
(`lib/JawnOS/Domain/ChirpAudio.pm`) follows the same `input: engine` rule: its
capture broker opens the engine's bound input node when the engine is serving a
plan and the system default when it is off, and it keeps that one capture open
across slots instead of opening per slot, so the desktop's capture indicator does
not blink. A stream whose name begins with `jawn-voice` (this listener) or
`jawn-audio` (the engine) is a house stream the chirp may share; any other
capture — a call, a track — makes the chirp yield the microphone and close the
broker for the pause. A recorder that dies on open instead (no microphone
device, a bogus default source) is not reopened in a tight loop: the slot
wait stops at the dead read, and the listener backs off between tries (5 s,
growing to 60 s, logged at most every five minutes) until a healthy stream
window resets it. The trade: while `chirp_mesh` is on the capture stays open,
so the indicator is steady rather than absent; turning `chirp_mesh` off holds no
device. The Network app's P2P tab, under the map, carries **Ultrasonic chirp
mesh** for this machine, with **Listen for and send chirps**
(`__president/chirp_mesh`, unset reads as on) and **Send the chirp beacon**
(`__president/chirp_send`). The Guide and the voice can turn the mesh on or off
with the jawncode capabilities `configure/chirp_enable` ("enable the ultrasonic
chirp mesh") and `configure/chirp_disable` ("disable the ultrasonic chirp
mesh"), and the beacon with `configure/chirp_beacon_enable` ("enable the chirp
beacon") and `configure/chirp_beacon_disable` ("disable the chirp beacon"); each
writes its setting on this machine's device row and verifies it through
`configure/setting_read`.

**The chirp carries the place type.** A presence frame's first byte is the
sender's place rating: 1 private, 2 public, 3 dangerous. The beacon derives it
from `visibility_site_rating()` (so a phone holding a GPS place inside the
house's private plate sends 1), the listener writes it as a local place lease,
and `chirp_place_apply` lends that private or dangerous place to a machine that
only had a lost/public reading - a dotted border marks the chirp place. On
Android the host has no PulseAudio: `chirp_audio_tools()` hands capture and
playback to the app's `JawnChirpService` over `JAWN_CHIRP` WAV files and a JSON
status, and the listener wakes 200 ms early for the service's ADC settling
warmup so the slot window still lands where the peer scans. The Network app's
P2P tab maps this mesh: devices around this machine with solid green ultrasonic
links when nearby, dashed amber when relayed, dotted blue for BLE sightings,
ESP-NOW links drawn when a board reports a direct radio peer over its
/device_query (the T-Deck and T-Watch exchange broadcast ESP-NOW pings), solid
cyan for LAN links and dashed violet for VPN links; clicking a transport in the legend hides or shows its layer. Go, the remote relays and remote sync use the same quickest-first house route list with fallbacks for every machine, reordered by latency and throughput measured at most once every ten minutes while pinging; when no direct route answers, another house machine relays the request. Guide remote commands, such as "on the phone, play Elliott Smith", use the same route plan and relay fallback. A GPS fix from a phone or a T-Deck is lent to
a machine that shares its place with the source - the same physical LAN, or a
direct ultrasonic, ESP-NOW or Bluetooth sighting - and is not echoed on by a
machine that only borrowed it. Where two transports reach the same device
their links run beside each other, and every sent or heard ping sends a pulse
along its line; the ultrasonic beacon speaks once every half minute per device
so the microphone and speaker stay quiet between slots. New verified chirps and
Bluetooth sightings make a
temporary blip on the map with a callout and a Recent pings line describing what
was heard; Bluetooth sightings carry their RSSI and an estimated distance in
metres when the reading is fresh. Clicking a dot pins its details in a panel under the map - transports,
reporting zone, signal and recent pings - while the map refreshes. The host's
own outgoing beacon blips the centre node, and a T-Deck or a watch on its USB
console appears as its own device and blips when the host drives its frame; the
watch console can chirp too, send-only. A Chromium/JawnOS UI playback stream is treated as house audio so a long-lived webview stream does not starve the speaker beacon.

## T-Deck parity

The deck's spoken checklist is kept in `docs/voice-wake-words.md` ("T-Deck parity").
One piece of the deck's own page has landed ahead of the wake word: its **Pen page**
now sends typed text to a chosen target.

- **Target: Guide** — the text goes to `/teletype/guide` as a voice turn. The route
  runs `voice_brain`, so a line inside the speaker's five-minute conversation window
  continues it and a line outside starts a fresh one; the answer comes back in the
  HTTP body (`reply_sink`) instead of only over BLE/WiFi.
- **Target: Pen** — the text goes to `/teletype/pen` as an ordinary Pen conversation.
  The room picker lists the Pen conversations from the `now_me`
  `__specs.pen.room_names` / `room_uuids` payload and sends the chosen
  `conversation_uuid`; with none, the house's default conversation takes the turn.

The rest of the checklist has since landed: the microWakeWord listener, automatic
capture, clip compaction and ship, acks and the capture ring live in `jt_15`,
`jt_16` and `jt_14`. The Clk room now carries the watch's row: hold Rec for a memo in Notes, hold Com for a command, and Play replays the
last memo, with the same teal/orange ring. The chat/Pen text box is text-only. The remaining gap is the watch's serial tool names
(`voicedbg`, `vtrig`, `voice`); the deck exposes `JAWNVOICE`.

## Always-on listening on the desktop app and the Termux fork

**Native, in the app, handled behind the scenes** — not the browser:

- **Desktop app (Linux):** no OS restriction on a background mic; a "voice listener"
  service fits beside the existing BT-bridge daemon. Straightforward. *Built:* see
  "Desktop listener (landed)" above.
- **Termux fork (Android):** needs a real **foreground service** (persistent
  notification + `RECORD_AUDIO`, and the `microphone` FGS type on Android 14+). Termux
  alone gets killed in the background — which is why `termux-tts` / `termux-dialog
  speech` feel like they "stop" and give no unending listening. The fork can host it.

**Model choice — do NOT run whisper continuously.** Even tiny, whisper is orders of
magnitude heavier than the wake-word model, so 24/7 it would spin CPU and battery for an
almost-always-empty result. Instead, the same shape as the watch:

- **Gate** on the portable microWakeWord tflite (`~/jawnos-fw/models/{vad,hey_jawn,jawn_do}.tflite`)
  — cheap, always-on. VAD mode swaps the gate to `vad.tflite`.
- **whisper only on the captured utterance.**
- **tinyasr is an optional second engine for the same captured clip.** Once
  `scripts/jawnos_deps.pl` (optional applications → tinyasr) or
  `perl scripts/tinyasr_build.pl --install [--languages en,fr]` stages it, each
  transcription role offers `local:tinyasr` beside whisper.cpp. It is free,
  offline, CPU-only (~33 MB English pack) and runs one-shot on the captured
  clip like whisper; whisper.cpp stays the default and last-resort fallback.
- **Live partials can use tinyasr streaming.** When a screened call's role is
  `local:tinyasr`, the gateway runs `scripts/tinyasr_stream.py` over the call
  FIFO with tinyasr's session API (whisper stays the live fallback); the
  desktop listener feeds its captured frames to the same helper when an
  installed English tinyasr tree is present and falls back to the rolling HTTP
  provisional reads otherwise.

The models are identical across watch/deck/laptop/phone/Pico, so the wake words are the
same everywhere.

**Mic selection:** a native daemon needs the **host's** device list (`pactl list short
sources` / `arecord -l` on Linux; Android's inputs in the fork), stored as a **per-device
setting**, surfaced in the **Plat** panel of Configure. (Not the browser `.media_picker`,
which only knows the browser's devices — that is the browser-based variant below.)

## The browser-based variant (and its trap)

A `getUserMedia` listener in the page (reusing `.media_picker` + `jawnosDevicePick*` from
`jp.js`/`keyboard.js`) works on **laptop, tablet and phone**, and bypasses Termux's speech
APIs. **But** mobile browsers/WebViews **suspend mic capture the moment the tab is
backgrounded or the screen locks** — that is an OS rule, so a browser listener is only
"always-on" while **foregrounded with the screen on**. Genuinely unending on a phone needs
the native foreground service above. So: browser is fine for desktop/tablet and
phone-while-open; the phone's true always-on is a native piece.

## Phone dictation on the device (tinyasr, landed 2027-01-01)

The Android app carries a second on-device recogniser beside the system speech service
(`android:oem`): a transcription row set to `android:tinyasr` makes the page speak to
`window.JawnTinyAsr`, the app's JNI bridge to tinyasr (github.com/dkaraush/tinyasr,
Apache-2.0, INT4 Zipformer, `scripts/tinyasr_jni.c` linked into `libjawn_tinyasr.so` by
`scripts/tinyasr_build.pl --android`). Audio is 16 kHz mono PCM16 from AudioRecord
pushed into one tinyasr session per utterance; interim words fill the field and one final
arrives at tinyasr's end-of-turn (p > 0.5) or on stop, through the same
`window.jawnSpeechState` / `window.jawnSpeechResult` callbacks `android:oem` uses, so the
soft keyboard dock, the Guide composer and the floating overlay all work unchanged (the
overlay prefers tinyasr when a pack is installed).

The packs never ship in the APK. The dashboard's **Dictation** card lists the languages
tinyasr's `models.json` resolves for the bundled library version, asks before downloading,
then fetches the pack and the silero VAD helper (about 33 MiB + 2 MiB; the English pack
`en-ru-uk` also carries Russian and Ukrainian) from huggingface.co into the app's private
`files/tinyasr/models`, writing `packs.json` with the same shape the manager's installer
writes. Nothing is recognised off the phone: no audio or text leaves the app for a speech
service. The manager treats `android:tinyasr` as a client-only service like `android:oem`
(`transcription_service_is_client`), so a clip that still reaches the server uses the
role's fallback or whisper; a phone with no pack installed, or any error from the bridge,
keeps the phone's own recogniser and the record-and-POST recorder chain. See
`docs/transcription-roadmap.md` for the slice's history and tests.

## Privacy defaults (the phone especially)

"Phone always listening isn't really ideal" — design for that:

- a **visible indicator** whenever it is listening (the watch's orange ring; on
  phone/desktop the FGS notification does double duty);
- **foreground/screen-on only**, or an explicit **toggle** — not literally 24/7 by default;
- maybe **desktop-mostly** (plugged in, no battery worry) and leave mobile to the watch.

## Pico 2 W as a room node (RP2350)

**Compute is a non-issue:** the RP2350 runs the same microfrontend + TFLite-Micro + the
same `.tflite` files; the port is SDK-side (Pico SDK), as `docs/voice-wake-words.md` notes.

**"Across the room" (~20 ft) is an acoustics problem, not a compute one.** The wall is the
room's **critical distance** (~1–2 m):

- Level: a normal voice is ~60 dB SPL at 1 m; at 6 m the *direct* sound is ~44 dB SPL. A
  good MEMS mic's floor is ~30 dB SPL, so direct SNR is ~10–14 dB — workable **in a quiet
  room**.
- Past the critical distance the **reverberant field dominates** (the mic mostly hears
  reflections), and that collapsed direct-to-reverberant ratio — not raw level — is what
  wrecks far-field recognition. It is a wall, not a slope.
- A normal room's noise (HVAC, fridge, traffic: 35–45 dB SPL) can drop SNR to ~0 dB and it
  simply will not fire. ("Quiet room" is doing a lot of work.)
- For reference, commercial far-field (Alexa-class) uses a **mic array + beamforming +
  AEC + a far-field-trained model** and still tops out ~10–20 ft in quiet.

**Levers, in order:** (1) **retrain the wake word with far-field augmentation** (reverb +
noise + gain/distance) — biggest single win, doable in the existing notebook; (2) a good
low-noise I2S mic (INMP441/ICS-43434 class) with well-set gain; (3) a small **mic array +
delay-and-sum beamforming**; (4) a lower cutoff (recall over precision). And remember
**whisper must hear the command** at that distance too — the gate firing is necessary, not
sufficient.

**Reframe:** distance is the enemy, so **several cheap near nodes beat one far node.** Put
a Pico (or a watch) *near* where you are — a 1–2 m pickup is trivially reliable with a
decent mic, versus fighting 20 ft of reverb.

## Capture rates today (the watch's live stream and its file)

The **live BLE stream stays 8 kHz.** The **whole-clip file** records **16 kHz when WiFi is up
at capture start** and 8 kHz otherwise — it is uploaded over HTTP, not notified, so it can
afford the rate that the link cannot.

Why the stream was assumed unable to follow: at **MTU 23** a notify carries **12 payload bytes**
(`jw/jw_02_ble.ino:115`), so an 8 kHz stream would run roughly **11x slower than realtime**
and the sender abandons it rather than truncate the clip (`jw/jw_08_voice.ino:319-331`).

**Measured 2026-11-27: the watch/phone link negotiates MTU 512, not 23.** The Android bridge
requests 512 and the watch grants it (`scripts/jawn-bt status` on the phone reports
`"mtu":512` while connected), so a notify carries 509 bytes and the 4 KB stream parts fit in
about 11 notifies each. The display contention that made 512 an opt-in was an Android request
time issue, not a reason to stay at 23; the watch's fragmentation already follows
`getPeerMTU()`. The desktop bridge has no MTU API of its own, so it now reads BlueZ's
`GattCharacteristic1.MTU` after subscribing and reports the negotiated value instead of the
number it asked for (`desktop/jawnos_desktop/ble.py`). If a link really has settled at 23,
that is now visible instead of hidden behind a reported 512.

The **WiFi route returns at once.** `/watch/voice` sends the same `voice_recv` receipt the BLE
whole-clip path sends, and runs whisper + the Guide in a child; previously it did both inline,
the watch's 4 s POST timed out, and the watch re-shipped the clip over BLE for up to 45 s.

**Open decision:** whether the live stream or the whole-clip file is the **authoritative
transcript**. *File-is-truth* was built: a memo waits for the file; a command takes whichever
copy arrives first (`lib/JawnOS/Domain/Ai.pm`, `docs/transcription-roadmap.md`).

## Parked items (pick up any)

1. **Pico mic + gain spec, and the SDK port** (same models).
2. **Far-field augmentation** for the wake-word training notebook.
3. **Phone always-on listener** — the desktop half is built (above); the Android
   foreground service and the Pico port remain. The desktop daemon's clip and
   endpoint code is the reference. `jawn_do` still needs its own trained model.
4. **ES7210 mic-gain** on the watch (helps the close/whisper case actually used today).
5. **WiFi-join verification** on the watch (creds are in the DB; just needs the join).
6. **A spoken reply on a machine with no piper.** The Android app runtime runs no glibc
   binary and ships no python, so `scripts/jawnos_deps.pl` deliberately skips piper there and
   the watch's phone homebase was answering in text only. The reply paths now fall back to the
   OpenAI-compatible `/audio/speech` endpoint the `text_to_audio_assistant` role names
   (`groq:playai-tts` by default), transcribed to 8 kHz mono with ffmpeg. Before the cloud,
   the reply paths ask the Crew for a peer with piper (`say.render`, gated on the `piper`
   tool) and stream the 8 kHz PCM it returns, so the house voice stays the house voice. Piper
   stays first wherever it can run, so a desktop's own voice does not change. Groq retired the PlayAI model,
   so that setting is mapped to `canopylabs/orpheus-v1-english` (voice `hannah`) and the log
   names the model that actually spoke. Note the privacy trade: a reply spoken through the
   cloud sends that sentence to the provider.

   **A repeat reply no longer reloads the model.** A peer render used to be ~3.1–3.5 s for a
   short sentence, almost all of it piper loading its voice model on each invocation. A
   demand-started resident daemon keeps the model and returns 8 kHz PCM from `POST /render`;
   `reply_pcm_8k` tries it first (`piper-warm`) and falls back to the one-shot (`piper`).
   Two servers share that loopback contract: `scripts/piper_server.py` (the pip wheel's
   `PiperVoice` API) is preferred where the venv can import piper, because the wheel's CLI
   exits after one stdin line and buffers its output path on stderr; `scripts/piper_server.pl`
   (the CLI daemon) remains for a native piper. A voice clip touches
   `~/.president/piper-want`, and the Crew job `say.warm` warms a peer while whisper and the
   Guide are thinking; the peer's `say.render` then uses the warm process. The daemon stops
   after four quiet hours and at a hard maximum age, and a `say_voice` change reloads it, and
   never starts on a machine without piper. Measured: the one-shot cold render is 0.86–1.10 s
   on the dev box and ~2–3 s on the ARM Table; the warm daemon is 0.31–0.32 s on the dev box
   and 0.27 s / 0.21 s (first / repeat) on the ARM Table — warm removes the model load.

   **The phone's own voice first, then piper.** App 0.118.377 (versionCode 1375) added
   `speech.synth`, which writes a WAV inside the app's `getFilesDir()`. The phone prefers its
   own piper bundle when installed (run through the APK's glibc loader, `libbin_ld_linux.so`,
   with `usr/libexec/glibc` and the new CLI's `usr/libexec/piper` on `--library-path`); the
   APK carries the piper1-gpl 1.9.2 CLI, so newer voice configs including `vowel_clusters`
   and `en_US-jonathan-medium` load too. Where no bundle is present, `reply_pcm_8k` asks the
   bridge and transcodes that file to 8 kHz (`device:tts`) before asking a peer or the cloud.
   The sentence stays on the device, and the house voice is still preferred wherever piper
   can run.

The spoken-input brain those all feed is the guide's; see `docs/voice-brain-handoff.md`.
