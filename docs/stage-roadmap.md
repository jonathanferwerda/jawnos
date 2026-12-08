# Stage — the house's AV console, scenes and shows

> **Entry point:** `docs/roadmap.md`. **Status:** proposed 2026-12-07; no Stage app yet.
> This is a roadmap, not a claim that the app exists. It reuses the audio patchbay, the video
> engine, Music's remote routes, the embedded IR/GPIO framework and Studio's console; it adds
> the missing centre: **scenes**, a **device registry**, and a **lighting path**.
> **Not this season's critical path.** The season plan stays `docs/roadmap.md`.

Stage is one app with three faces — **Home**, **Show** and **Party** — over one model. It is the
central AV nexus for the house: the place where “watch TV in the living room”, “play Elliott Smith
in the kitchen”, a band's live set, and a party's lights all become named, repeatable states.

This revises the first read: **Stage, not Sound, is the cross-media console.** Sound stays the
audio device/IO and house-mixer surface; Studio stays the production audio app; Music stays the
player. Stage is the place where their routes are orchestrated into scenes and cues.

It is deliberately **not** a second audio engine, video engine, media player or DAW. The engines
own the samples, frames and DMX; Stage owns the *intent* — what should be on, where, at what level,
with what look — and asks the existing apps and drivers to make it so.

---

## 1. Charter

Give the house one place to say what should happen across sound, picture and light, and make it
repeatable:

1. **Home.** “I'm going to watch TV in the living room.” A scene turns on the receiver, sets its
   input, turns on the TV, sets its input, sets the room's audio zone, and dims the lights.
2. **Live production.** Sound for a band, multiple screens behind them, and lights — from one
   console, on one clock, with cues that advance together.
3. **Parties and hanging out.** The same scenes, with a lighter control surface and optional
   music-driven looks.

The test of the model is that a scene is **data**, not a recording of taps: it can be edited,
versioned, recalled from voice, scheduled, and run from a phone or a laptop.

---

## 2. What exists today

| Area | What is already in the tree | What is missing for Stage |
|---|---|---|
| House audio routing | `lib/JawnOS/Audio/Plan.pm` (sources, buses, sinks, routes, gain/pan/mute, peer latency, per-node `machine`); `lib/JawnOS/Domain/Audio.pm` stores one plan for the house; `engine/src/patchbay.rs` runs it; Sound's Patchbay (`templates/apps/sound.html.ep:103-157`, `public/js/manager/sound/01_patchbay.js`) and Studio's House patch (`public/js/manager/studio/15_house_patch.js`) edit it. | A scene-level audio recall; groups/solo in the model; a desk-shaped view. |
| Production audio | Studio's channel strips, faders, mute/solo, master rack (`templates/studio/markup.html.ep:312-380`, `public/js/manager/studio/13_strip.js`); the native engine's transport, inserts, bus takes. | A shared “audio deck” component Stage can mount; scene/cue recall of a mix. |
| Music | Target-aware remote routes: `/music/transport`, `/music/remote_output`, `/music/remote_device`, `/music/remote_setting`, `/music/remote_effect` (`perl/Music/09_remote_control.pl:459-834`); the signed peer relay (`:432-437`); the library/archive resolver (`perl/Music/05_library_and_queue.pl:400-412`). | The voice-facing transport action has no `machine` (see §11); `play_music` is local-only. |
| Video | `JawnOS::Video::Engine` and a plan with `preview`, `broadcast` and `peer` sinks (`docs/video-engine.md` §4.2; `lib/JawnOS/Video/Engine.pm:143-223`); Music's per-screen `mvo` map and quality caps (`perl/Music/03_remote_video.pl:21-62`); the Audio drawer's TV/L/R matrix (`templates/apps/music/audio.html.ep:90-135`); Studio's switcher and broadcast. | One program fans out to screens; independent per-screen programs are not there. A Stage video deck that reads these stores rather than adding a fourth. |
| IR | Board-learned raw sequences: `lib/JawnOS/Domain/Remotes.pm:139-252`; `/manager/embedded/remotes`, `remote_learn`, `remote_save`, `remote_send` (`lib/JawnOS/Controller/manager_embedded.pm:817-848`); the panel (`public/js/manager/embedded/03_remotes.js`, `templates/embedded/body.html.ep:350-365`); tests `t/218`, `t/220`. | A device capability layer: “receiver power on”, “receiver input HDMI2”, not raw sequence names in a scene. |
| Board GPIO / relays | Board pins and `toggle` routes (`/manager/embedded/board_pins`, `/manager/embedded/toggle`), the pin reader (`public/js/manager/embedded/02_board_pins.js`), and proxy layouts bound to a place (`lib/JawnOS/Controller/manager_proxy.pm:58`, `public/js/manager/embedded/05_proxies.js`). | A `light`/`relay` capability and a room/zone model; a cue/fade layer for PWM. |
| Lighting | **Nothing for DMX, Art-Net or sACN.** `where.pl dmx` and `where.pl artnet` find no code. | The whole lighting engine/bridge, fixture model, looks, cues, blackout and watchdog. |
| Scenes | **No scene model.** The closest stores are the audio plan, Music's `mao`/`mvo` maps, and embedded proxy layouts. | The central `stage_scene` record and its runner. |
| Voice | Room/device names resolve through `Manager::remote_machine_by_words` (`lib/JawnOS/Manager/Part28.pm:1005-1020`); the media funnel reads outputs/rooms (`lib/JawnOS/Domain/MediaVoice.pm:650-665`). | “Run the living-room TV scene”; “play <track> in the kitchen” as a scene with a runtime query. |

### 2.1 Position against the existing apps

| App | Owns | Stage's relationship |
|---|---|---|
| **Sound** | devices and IO, house level, per-app mixer, the patchbay control surface | Stage's Audio deck reads and recalls the plan; Sound remains the low-level mixer. |
| **Studio** | production audio: takes, channel strips, master rack, video switcher | Stage can mount Studio's console and switcher as the Show decks; Studio remains the DAW. |
| **Music** | playback, the library/queue, remote players, the picture on a screen | Stage calls Music's routes for play/output/library; Music remains the player. |
| **Video** | the native picture path and its plan | Stage reads the video engine and `mvo`; it does not add a second video engine. |
| **Embedded** | boards, pins, IR remotes, proxy layouts | Stage's `ir`/`pin` drivers use the existing embedded routes; Embedded remains the hardware panel. |
| **Stage** | rooms, devices, scenes, shows, cue running | the new nexus; no engine of its own. |

---

## 3. The model

Five nouns. Everything else is a driver or a view.

### 3.1 Room / Zone

A room is a **place** with devices and a default audio zone. It is where a scene happens.
“Living room”, “kitchen”, “stage”, “garage”.

- Reuse the house's place identity where it helps (the embedded proxy already binds a control
  layout to a home-plate/place). A Stage room record is likely cleaner than stretching a proxy
  layout, but the place id can be shared.
- A room owns: a display (TV/projector/screens), an audio path (house speakers, receiver, Music
  target), lights, and optional sources.

### 3.2 Device

One controllable thing, with a **driver** and **capabilities**, not a protocol in a scene.

```
{ uuid, name, room, kind, driver, address, credentials_ref, capabilities, state, position }
```

`kind` is a label (`receiver`, `tv`, `screen`, `amp`, `lights`, `player`, `ir-blaster`, `relay`,
`dmx-node`). `driver` says how to talk to it. `capabilities` is the closed vocabulary a scene may
use; a scene that names an unknown capability is refused, not guessed.

### 3.3 Capability

A small, named operation with a value shape. Examples:

| Capability | Value | Notes |
|---|---|---|
| `power` | `on`, `off`, `status` | Prefer discrete on/off over toggle. |
| `input` | `hdmi1`, `hdmi2`, `optical`, `stream`, … | Driver maps the name to IR or network. |
| `volume` | 0–100, `up`, `down`, `mute`, `unmute` | Relative steps are allowed for voice. |
| `play` | `{ query, library, shuffle, add }` | Delegates to the Music resolver. |
| `output` | a Music output key / room | Delegates to `/music/remote_output`. |
| `screen` | a video screen key + `on`/`off` + quality cap | Delegates to `mvo` / the video engine. |
| `look` | a named light look, or fixture/group values | Lighting backend decides how. |
| `ir` | a named learned remote | Escape hatch; scenes should prefer capabilities. |
| `pin` | pin + `on`/`off`/`pwm` | Board GPIO/relay. |
| `fade` | target + milliseconds | Applied by the driver or the lighting engine. |

### 3.4 Scene

A **desired state**, not a script of toggles. A scene has a name, a mode (`home`, `show`), a room,
optional parameters, and an ordered list of steps. Steps may run in parallel groups, wait, fade,
and carry a critical flag.

```json
{
  "name": "Watch TV in the living room",
  "mode": "home",
  "room": "living room",
  "params": ["volume"],
  "steps": [
    { "device": "living-room-receiver",
      "set": { "power": "on", "input": "hdmi2", "volume": "{volume|35}" } },
    { "device": "living-room-tv",
      "set": { "power": "on", "input": "hdmi1" },
      "delay_ms": 600 },
    { "device": "living-room-lights",
      "set": { "look": "movie" },
      "fade_ms": 2000 },
    { "device": "living-room-music",
      "set": { "stop": true } }
  ]
}
```

And the kitchen case, where the scene is a wrapper around a runtime query:

```json
{
  "name": "Music in the kitchen",
  "mode": "home",
  "room": "kitchen",
  "params": { "music_query": "" },
  "steps": [
    { "device": "kitchen-amp", "set": { "power": "on", "input": "stream" } },
    { "device": "kitchen-player",
      "set": { "output": "kitchen", "play": { "query": "{music_query}" } } },
    { "device": "kitchen-lights", "set": { "look": "warm" }, "fade_ms": 1500 }
  ]
}
```

“Play Elliott Smith in the kitchen” runs that scene with `music_query = "Elliott Smith"`. The
player step uses the kitchen machine's own library setting, so a remote library or archive is found
the way the Music app already finds it.

### 3.5 Show and Cue

A show is an ordered cue list, each cue a scene plus timing. A cue can be recalled manually
(GO/Back/Jump), follow the audio transport at a bar/beat, or run on a wall-clock/timecode later.

- A **look** is the lighting half of a cue: fixture/group values with a fade time.
- A **show file** is the whole bundle: cue list, scenes, fixtures, audio plan reference, video
  plan reference, room/venue. It is versioned and can be exported.
- A show cue is **critical by default** for sound and lights; a failed critical step stops the
  cue and raises the console's attention. A home scene continues and reports.

---

## 4. Scene semantics

These rules are what make scenes trustworthy.

1. **Desired state, not toggles.** `power on`, `input hdmi2`, `volume 35` — never “press power”.
   IR remotes often expose only a toggle; the driver should learn discrete on/off where the remote
   has them, and a scene that cannot know state is marked `assumed`.
2. **Idempotent by default.** For two-way drivers, read the current state and skip steps already
   correct. For one-way drivers (IR, most relays), send the step anyway; the run reports
   `assumed`. A **Force** option sends every step.
3. **Per-step result.** Every step returns `ok`, `skipped`, `failed`, `timeout` or `assumed`,
   with a sentence. The console and the Guide speak the same result.
4. **Parallel groups and waits.** “Power on the TV and receiver together, wait 600 ms, then set
   inputs” is a first-class shape, not a pile of timers in the browser.
5. **Failure policy.** `continue` for home (turn on what can be turned on), `stop` for a show cue
   with a critical step. A failed step never silently becomes “done”.
6. **Undo where it is honest.** Two-way drivers snapshot the previous state and can restore it.
   IR is one-way; undo is best-effort and says so. A scene run writes a `stage_run` row so “what
   did I just do?” has an answer.
7. **Confirmation for the loud ones.** A scene that blacks out lights, powers off the house, locks
   doors or stops a show asks first. A scene that selects an input does not. This reuses the
   Guide's existing confirm/staged pattern.
8. **Scheduling is a later layer.** A scene can be scheduled through Clock/appointments once the
   runner is solid. Do not couple the scene record to the calendar on day one.

---

## 5. Drivers

A driver is a small adapter behind the manager. The browser never speaks a protocol; it speaks
capabilities. The manager owns the registry and the credentials.

| Driver | Backend | State | First use |
|---|---|---|---|
| `ir` | A board's learned sequence via `subs::remote_send` (`lib/JawnOS/Domain/Remotes.pm:139`). | One-way; `assumed`. | TV, receiver, fan, legacy amp. |
| `pin` / `relay` / `pwm` | Board GPIO via `/manager/embedded/toggle`, board pins. | One-way unless the board reports a pin read. | Relays, dumb lights, projector trigger, screen mask. |
| `network` | HTTP/TCP/UDP: Yamaha YXC/ISCP, Pioneer ISCP, Denon/Marantz, Sonos, smart TVs. | Two-way where the device answers. | Receiver input/volume/state; TV input/power. |
| `music` | `/music/transport`, `/music/remote_output`, `/music/remote_device`, the library resolver. | Read from the player cache; two-way enough. | Kitchen/living-room playback, zones. |
| `video` | `mvo`, the video engine's plan, Studio's switcher. | Engine status per screen. | Programme to screens, per-screen cap. |
| `light` | Embedded pin/PWM first; DMX/Art-Net/sACN later. | Engine/universe state. | Looks, cues, blackout. |
| `cec` | HDMI-CEC through a board or host. | Best-effort. | TV power/input without an IR blaster. |

Rules:

- **Credentials never live in a scene.** A receiver's password or a DMX node's address belongs in
  `credentials`/`.secrets`, referenced by the device record. A scene is portable data; a secret is
  not.
- **No arbitrary code in a driver.** A driver is a closed module with a contract: `describe`,
  `read`, `write`, `verify`, `capabilities`. A scene names capabilities, not shell commands.
- **A network driver is opt-in per device.** IR is the compatibility path; network control is the
  quality path because it can read state and set an input by name.

---

## 6. The console

One app, three modes. The same scene/show records drive all of them; the mode changes the layout,
not the data.

### Home

Phone-first. Room cards, scene buttons, now-playing, and an **All off** scene. A room card shows
what is on, what is playing, and the last scene's result. “Watch TV”, “Music”, “Lights off”,
“Goodnight”.

### Show

Laptop-first, tablet-remote later. Three decks side by side:

- **Audio** — the Studio console's strips/buses/master, or a Stage-specific strip set over the
  house plan; live faders use `/manager/sound/param`, structural changes use the plan route.
- **Video** — programme/preview, sources, screens and quality caps; reads `mvo` and the video
  engine's plan; reuses Studio's switcher surface where it fits.
- **Lights** — fixture/group faders, looks, cue list, blackout, master.
- A **cue row** spans all three: GO, Back, Hold, Jump, and a per-deck result. A cue is one
  operator action across sound, picture and light.

### Party

A reduced Show: scene chains, energy/beat looks, guest-safe controls, and an obvious “stop
everything”. It can reuse Show's cue runner with a different UI.

### Setup

Rooms, devices, drivers, credentials references, scenes, shows, fixture patches. The only place
raw IR names, pins, network addresses and DMX universes appear. Setup is where a person teaches the
house what “the receiver”, “the TV” and “the kitchen lights” mean.

---

## 7. Lighting

Lighting is the one capability with no engine today. Build it in layers, and keep the scene model
identical whether the output is a board's relay or a DMX rig.

### 7.1 Model

- **Universe** — 512 channels; Art-Net supports many universes.
- **Fixture** — universe, start address, channel count, personality (dimmer, RGB, RGBW, moving
  head), optional group and room.
- **Group** — a named set of fixtures (all pars, stage left, kitchen).
- **Look** — fixture/group values (intensity, colour, position) and a fade time.
- **Cue** — a look plus timing, linked to the show cue that also moves audio and video.
- **Blackout / master** — a global intensity and a panic that takes everything black.

### 7.2 Backends

| Backend | Path | When |
|---|---|---|
| Embedded pin/relay/PWM | Existing board GPIO and `/manager/embedded/toggle`; IR for fixtures that only have a remote. | Phase 1–4; dumb lights, relays, triggers, a first “look”. |
| DMX USB | A USB DMX interface (Enttec DMX USB Pro or a generic FTDI) from a laptop. | Phase 4; a small rig on a machine with the dongle. |
| Art-Net | UDP 6454 to a node or a board that speaks Art-Net. | Phase 4; the house/venue network; multiple universes later. |
| sACN (E1.31) | UDP 5568 multicast/unicast. | Later; when a venue already uses it. |

No protocol is promised in a scene. A scene says `look: warm`, and the light driver chooses the
backend.

### 7.3 The engine

Follow the audio/video precedent: a small native `jawn-light` process with a JSON control socket,
a plan of universes/fixtures/looks, a 40 Hz output loop, fade interpolation, blackout and a
watchdog. `perl/Light.pl` supervises it the way `perl/Video.pl` supervises the video engine; the
manager stays a router. The engine is optional: the embedded board path remains the fallback, and
a machine without a light binary still runs scenes that only use IR/relays.

The alternative is an ESP32 Art-Net/DMX node in `jw/`/`jp/` firmware. Both are valid; the roadmap
keeps the seam open. A house with an Art-Net node can run with no laptop; a laptop with a USB dongle
can run a show without new firmware.

### 7.4 Safety and timing

- **Watchdog blackout.** If the controller disappears, the engine blacks out after a short timeout
  (sACN's network-data-loss rule is the model; implement the same for Art-Net). A show should not
  freeze in a dangerous state.
- **Blackout and master are one press.** They must be reachable on the phone, the laptop and a
  hardware button.
- **No surprise strobe.** A scene that changes intensity by more than a set amount, or enters a
  strobe/blackout look, asks first unless the show is running and the cue is explicitly a strobe.
- **Limit output.** A ceiling on intensity and a per-universe max protect eyes and fixtures.
- **Wired output for shows.** Wi-Fi is acceptable for control; DMX/Art-Net output should be wired
  where the venue allows it.
- **Cue clock.** Audio is the master clock. A light cue can follow the audio transport's position
  (bar/beat) or a wall clock; timecode/MIDI/OSC is a later input, not a Phase 1 dependency.

---

## 8. Video constraints

Today's video engine is **one programme, many screens**: one encoder, a broadcast sink, and a
per-screen on/off + quality cap in `mvo` (`perl/Music/03_remote_video.pl:21-62`). That is enough
for a band's IMAG/background screens and a living-room TV. It is not independent per-screen
programmes.

- Stage's Video deck should show the truth: one programme, the screens it reaches, each screen's
  cap and status (`ready`, `waiting`, `failed`, `closed`).
- Independent per-screen sources are a later phase: either multiple engine programmes or an aux
  bus model. Do not imply it in the first console.
- Audio is the master clock; video follows. The video engine already consumes the audio master
  sample and has a wall-clock fallback (`docs/video-engine.md` §4.3). Stage does not invent a
  second clock.
- A cue that changes video should be able to say “programme = camera 2, screens = living room +
  stage” and let the existing engine/switcher apply it.

---

## 9. Audio constraints

- **Sound is the audio device/mixer surface; Studio is the production mixer.** Stage's Audio deck
  orchestrates them. It should not grow a third fader implementation.
- The house plan is **one document for the house** (`lib/JawnOS/Domain/Audio.pm:30-38`), applied by
  the engine on the machine that owns the interface. A scene that changes the plan repatches the
  engine; a live fader uses the `param` path and does not repatch. Keep that distinction in the
  UI: a scene recall may be a structural change; a fader is live.
- The engine's monitor path, inserts, bus takes and master rack are the live-sound base. A Stage
  cue can recall a plan and a set of levels; it should not try to be a second mixer.
- The voice fix in §11 is a prerequisite: a scene that says “play in the kitchen” needs a
  target-aware music action and a library resolver, not a local-only transport.

---

## 10. Storage and routes

### 10.1 Records

Scenes are named records with order, history and references. Propose tables, not one giant
setting:

- `stage_device` — uuid, name, room, kind, driver, address, credentials reference, capabilities
  JSON, state JSON, position.
- `stage_scene` — uuid, name, mode, room, payload JSON, position, updated.
- `stage_show` — uuid, name, payload JSON (cue list, fixture patch, plan references), version.
- `stage_run` — uuid, scene/show, started, finished, result JSON. This is the answer to “what did
  I just do?” and the basis for undo.

Phase 0 may decide to ship the first cut as a setting (like `audio_plan`) and migrate once the
shape is stable. The important part is that the **scene payload is data** and the **runner is the
only writer**; a browser must not keep the authoritative scene in memory.

### 10.2 Routes and capabilities

| Route | Method | Purpose |
|---|---|---|
| `/manager/stage` | GET | the app page |
| `/manager/stage/state` | GET | rooms, devices, scenes, current state |
| `/manager/stage/scene` | POST | create/update a scene |
| `/manager/stage/run` | POST | run a scene (`scene`, `room`, `force`, runtime params) |
| `/manager/stage/device` | POST | create/update a device and its credentials reference |
| `/manager/stage/device/command` | POST | one capability write, for Setup and the console |
| `/manager/stage/show` | POST | create/update a show and its cue list |
| `/manager/stage/show/go` | POST | GO / Back / Jump / Hold |
| `/manager/stage/light` | POST | a live look or fixture/group write |

The Guide gets a small capability set: `run_scene` (write, confirm for the loud ones),
`scene_state` (read), `devices` (read), `show_go`/`show_back` (write, confirm). It should never
assemble raw IR sequences or pin writes; it picks a scene/room and, for “play X in the kitchen”,
passes the query as a scene parameter.

### 10.3 Help and app wiring

A new app page needs the usual wiring: a help topic with `app => 'stage'` (`t/11`), route rows
(`t/58`), a Manager helper map entry if new helpers appear (`t/54`), a lazy app entry and toggle
(`t/63`), and a test that claims the new source files (`t/99`). The help topic is written in the
on-screen words, not the implementation's.

---

## 11. The first fix is not Stage UI

The voice history that started this is the evidence: “pause on laptop” ran
`app=music do=transport` locally because the voice-facing transport action has no machine
(`perl/gb/10_voice_actions_comms.pl:323-332`, `lib/JawnOS/Controller/voice_music_extra.pm:41-114`).
The target-aware route already exists at `/music/transport` (`perl/Music/09_remote_control.pl:459-489`).
The fast play parser also keeps “on the laptop” in the query (`lib/JawnOS/Domain/Guide.pm:2338-2380`).
Stage's kitchen scene depends on fixing that:

1. Add `machine`/`target` to the music transport capability and route; resolve with
   `Manager::remote_machine_by_words`; relay through `/music/transport`.
2. Strip the room/machine phrase out of a play query, and pass it as the scene's `music_query`.
3. Add a deterministic remote play-by-name path (a `music_control` peer verb or a music relay
   route) rather than relying on the peer's model to reinterpret “pause”.

That is a small, testable slice and it makes the first home scenes real. It should land before the
Stage page exists.

---

## 12. Phases

### Phase 0 — Inventory and contract (1 week)

List the house's current AV devices and how each is controlled: TVs, receivers, amps, speakers,
boards, IR remotes, Music targets, screens, lights. Decide the scene storage (table vs setting) and
write the driver contract. Draw the three modes and the first five scenes on paper.

**Done when** every device is in a list with a driver and a capability set, and a sample scene
validates against the capability vocabulary — even if some steps are still manual.

### Phase 1 — Scene core and home scenes (2 weeks)

The device/scene records, the runner, the IR/pin/Music drivers, and the voice `run_scene`
capability. The first two scenes: “Watch TV in the living room” and “Music in the kitchen”. Fix the
music target in §11.

**Done when** both scenes run from the Guide and a read-only Stage page, each step reports
`ok`/`skipped`/`failed`/`assumed`, IR steps are idempotent/force, and the kitchen track resolves
through the Music library (local, remote or archive).

### Phase 2 — Home console and rooms (2 weeks)

Room cards, now-playing, All off, and one two-way network receiver driver (so the house can read
the current input/volume and skip already-correct steps). Scheduled scenes through Clock.

**Done when** a room's state is read back, a recall skips correct steps, and a scheduled scene
fires and reports.

### Phase 3 — Stage console: audio and video decks (3 weeks)

One page with Audio and Video decks, and a cue row that spans both. Reuse the Studio console and
the existing video engine/`mvo` stores. Stage is a controller; the engines keep the outputs.

**Done when** a live set can run audio and multi-screen video from one page, and a cue advances
both decks together.

### Phase 4 — Lighting bridge (2–3 weeks)

A single universe first: Art-Net and/or a USB DMX dongle, fixtures, groups, looks, fades, blackout
and watchdog. The embedded relay/PWM/IR path remains the fallback. Add a light deck to the console.

**Done when** one cue fades a DMX rig and an embedded relay/IR fixture in the same show, and a
controller loss blacks out safely.

### Phase 5 — Show mode (3–4 weeks)

Cue list, GO/Back/Jump/Hold, critical steps, follow-the-transport cues, show files, and a tablet
controller. A show survives a browser reload and a manager restart with its cue position intact.

**Done when** a full band set runs sound, screens and lights from Stage, and a reload resumes the
show at the right cue.

### Phase 6 — Party and automation (open)

Scene chains, music-driven looks, presence/schedule, guest-safe controls, and a visible stop.

**Done when** a party sequence runs unattended and any guest can stop it.

### Phase 7 — Professional polish (open)

Multi-universe, a fixture library, moving heads, backup/redundancy, multi-operator remote decks,
timecode/MIDI/OSC, and show archival. This is where Stage becomes a credible small-venue console
rather than a house remote.

---

## 13. Risks

| Risk | Why it matters | Mitigation |
|---|---|---|
| **One-way IR drift** | The house cannot know whether an IR power command landed. | Prefer discrete on/off; mark state `assumed`; offer Force; add a network driver for the receiver when possible. |
| **Fragmenting the stores** | Audio plan, `mao`, `mvo`, the video plan and new stage scenes are separate. A console that edits one and shows another lies. | Stage reads/writes the existing stores; scenes reference them by id; no fourth routing model. |
| **Over-scoping the lighting engine** | A full DMX engine is a project of its own and can delay the day-to-day value. | Ship scenes + IR/Music first; lighting in Phase 4; embedded path before native engine. |
| **Live reliability** | A browser reload, a manager restart or a network drop during a show is unacceptable. | Cues server-side; engines own outputs; show position persisted; watchdog blackout; test reload/restart. |
| **Credentials in scene data** | A scene is portable; a password is not. | Credentials reference only; secrets in `credentials`/`.secrets`; never log them. |
| **Video promises** | One programme is not independent per-screen content. | Show the real model; add aux/independent programmes in a later phase. |
| **Audio engine ownership** | A scene that repatches the engine during a show can glitch. | Distinguish structural recall from live faders; prefer `param` while running; schedule structural changes at safe points. |

---

## 14. Non-goals

- Not a DAW; Studio remains the DAW.
- Not a media player; Music remains the player.
- Not a replacement for a large touring lighting desk; Stage is a house/small-venue console that
  speaks DMX/Art-Net, not a grandMA.
- No cloud dependency; the house LAN and the signed peer rail are the control paths.
- No arbitrary plugin runtime or shell command in a scene.
- No independent per-screen video programmes in the first console.

---

## 15. Open questions

1. **Storage:** `stage_scene` tables now, or a setting first and migrate?
2. **Rooms:** reuse the embedded proxy/home-plate place identity, or a new Stage room record?
3. **Receivers:** which network protocol first — Yamaha YXC, Pioneer ISCP, Denon/Marantz — or IR
   only until the second house?
4. **Lighting:** native `jawn-light` first, an ESP32 Art-Net node first, or both behind one seam?
5. **Video:** one programme for v1, or aux buses earlier for “multiple screens playing different
   things”?
6. **Show control:** timecode, MIDI, OSC — which one is the first external input?
7. **Operators:** one console, or remote decks for sound/lights on separate tablets?
8. **Safety default:** on controller loss, hold the last look or black out? (Blackout is safer;
   hold is less startling. Decide per venue.)
9. **Scheduling:** Clock/appointments, or a Stage-specific schedule?

---

## 16. First week, concretely

1. Walk the house and list every AV device, its room, its current control path (IR name, pin,
   network address, Music target, screen), and whether it can report state.
2. Write the driver contract and the capability vocabulary; refuse a scene that names an unknown
   capability.
3. Write the sample scenes on paper: living-room TV, kitchen music, all off, movie night, stage
   sound check.
4. Fix the music target in §11 and add the first `run_scene` capability.
5. Build the read-only Stage page: rooms, devices, scenes, last run. No writes yet.
6. Run the scene data against the IR and Music paths in a dry run; record which steps are
   `assumed`.

**Done when** the living-room TV scene and the kitchen music scene are data the house can validate,
and the only missing pieces are the drivers/UI — not the model.

---

## 17. File map (as it stands today)

| Concern | File |
|---|---|
| House audio plan | `lib/JawnOS/Audio/Plan.pm`, `lib/JawnOS/Domain/Audio.pm`, `engine/src/patchbay.rs` |
| Sound patchbay / remote | `templates/apps/sound.html.ep`, `public/js/manager/sound/01_patchbay.js`, `perl/Music/09_remote_control.pl` |
| Studio console / house patch | `templates/studio/markup.html.ep`, `public/js/manager/studio/13_strip.js`, `public/js/manager/studio/15_house_patch.js` |
| Music library/queue | `perl/Music/05_library_and_queue.pl`, `perl/Music/09_remote_control.pl` |
| Video engine | `lib/JawnOS/Video/Engine.pm`, `docs/video-engine.md`, `perl/Music/03_remote_video.pl` |
| IR remotes | `lib/JawnOS/Domain/Remotes.pm`, `lib/JawnOS/Controller/manager_embedded.pm`, `public/js/manager/embedded/03_remotes.js` |
| Board pins/proxies | `lib/JawnOS/Controller/manager_proxy.pm`, `public/js/manager/embedded/02_board_pins.js`, `05_proxies.js` |
| Voice target | `lib/JawnOS/Manager/Part28.pm` (`remote_machine_by_words`), `lib/JawnOS/Domain/MediaVoice.pm`, `lib/JawnOS/Domain/Guide.pm` |
| Help | `perl/help/topics_apps.pl` (new `stage` topic when the app lands) |

**Related:** `docs/studio-audio-roadmap.md` (the audio engine and house patchbay),
`docs/video-engine.md` (the picture path), `docs/reception.md` (the screened-call gateway the
lights/sound should not duplicate), `docs/AGENTS-firmware.md` (boards, IR and OTA).
