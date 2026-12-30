# Stage — the house's AV console, scenes and shows

> **Entry point:** `docs/roadmap.md`. **Status:** under way, 2026-12-10. The Stage page,
> `run_scene` capability, table-backed scene/mode/run and device stores with delete/tombstone,
> IR, Sound, HTTP network, Yamaha YXC and Denon/Marantz drivers, the receiver preset adapter, the pin/relay/light
> digital driver, the opt-in engine DSP mapping with per-machine next-transport arming and live
> patch recall, the native patchbay master rack, scene alias index and step runner are in the tree;
> PWM/light cues, the lighting engine, other vendor adapters, console decks and show cues are still
> open.
>
> **2026-12-10 — mixer connected, meters real.** The audio engine now measures per-source,
> per-route, per-bus, per-sink and output peaks in its block loop and reports them in `status`
> (`levels`); Stage's Mixer pill lights its patch strips from those live peaks while it is open
> (the house-channel/app/stream strips keep set-level LEDs, as no signal is reported for them),
> Sound's Patchbay gained the matching plan graph with live bars and a poll that never overwrites
> unsaved edits, scenes gained a `mixer` step (patch source/route, house channel or app level,
> through Sound's own routes, engine refusals reported as named skips) with editor fields and a
> Run-from-Mixer picker, and the Remote handset gained hold-to-repeat on its continuous keys, a
> climate LCD that echoes accepted presses, and a drawn-but-disabled face when no emitter is
> attached. The page's "first slice" footer is gone.
>
> **2026-12-10 (later) — capture.** The Mixer toolbar's Capture mixer snapshots the standing mix
> (patch source gains and reported mutes, unmuted route gains/pans, house channel volumes/mutes,
> non-passive app levels) into the picker-selected scene as `mixer` steps, replacing that scene's
> earlier mixer steps and keeping its other steps in place.
> This started as a roadmap and now has a working first slice. It reuses the audio patchbay, the
> video engine, Music's remote routes, the embedded IR/GPIO framework and Studio's console; it
> adds the missing centre: **scenes**, a **device registry**, and a **lighting path**.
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
| House audio routing | `lib/JawnOS/Audio/Plan.pm` (sources, buses, sinks, routes, gain/pan/mute, the master rack, peer latency, per-node `machine`); `lib/JawnOS/Domain/Audio.pm` stores one plan for the house; `engine/src/patchbay.rs` runs it, including the program master rack; Sound's Patchbay (`templates/apps/sound.html.ep:103-157`, `public/js/manager/sound/01_patchbay.js`) and Studio's House patch (`public/js/manager/studio/15_house_patch.js`) edit it. | A full scene-level audio recall (the mode DSP now applies live); groups/solo in the model; a desk-shaped view. |
| Production audio | Studio's channel strips, faders, mute/solo, master rack (`templates/studio/markup.html.ep:312-380`, `public/js/manager/studio/13_strip.js`); the native engine's transport, inserts, bus takes. | A shared “audio deck” component Stage can mount; scene/cue recall of a mix. |
| Music | Target-aware remote routes: `/music/transport`, `/music/remote_output`, `/music/remote_device`, `/music/remote_setting`, `/music/remote_effect` (`perl/Music/09_remote_control.pl:717-907`); the signed peer relay (`:425-450`); the library/archive resolver (`perl/Music/05_library_and_queue.pl:400-412`). | **Landed:** the voice-facing transport and `play_music` both take a `machine` and relay to the named peer (see §11.1), and the Stage runner's `music` step uses that path. |
| Video | `JawnOS::Video::Engine` and a plan with `preview`, `broadcast` and `peer` sinks (`docs/video-engine.md` §4.2; `lib/JawnOS/Video/Engine.pm:143-223`); Music's per-screen `mvo` map and quality caps (`perl/Music/03_remote_video.pl:21-62`); the Audio drawer's TV/L/R matrix (`templates/apps/music/audio.html.ep:90-135`); Studio's switcher and broadcast. | One program fans out to screens; independent per-screen programs are not there. A Stage video deck that reads these stores rather than adding a fourth. |
| IR | Board-learned raw sequences: `lib/JawnOS/Domain/Remotes.pm:139-252`; `/manager/embedded/remotes`, `remote_learn`, `remote_save`, `remote_send` (`lib/JawnOS/Controller/manager_embedded.pm:817-848`); the panel (`public/js/manager/embedded/03_remotes.js`, `templates/embedded/body.html.ep:350-365`); tests `t/218`, `t/220`. | **Landed:** `JawnOS::Stage::Driver::stage_apply_step` maps a declared capability to a learned remote; Setup still teaches the raw names. |
| Board GPIO / relays | Board pins and `toggle` routes (`/manager/embedded/board_pins`, `/manager/embedded/toggle`), the pin reader (`public/js/manager/embedded/02_board_pins.js`), and proxy layouts bound to a place (`lib/JawnOS/Controller/manager_proxy.pm:58`, `public/js/manager/embedded/05_proxies.js`). | **Landed:** the `pin`/`relay`/`light` digital driver sends a declared capability to a board pin through `subs::embedded_toggle`. A room/zone model and the PWM/cue/fade layer remain open. |
| Lighting | **Nothing for DMX, Art-Net or sACN.** `where.pl dmx` and `where.pl artnet` find no code. | The whole lighting engine/bridge, fixture model, looks, cues, blackout and watchdog. |
| Scenes | `JawnOS::Stage::Store` keeps `stage_scene`/`stage_mode`/`stage_run` in real tables; `JawnOS::Stage::Devices` keeps `stage_device` in a real table; both have a delete/tombstone path; `JawnOS::Stage::Runner` executes the first steps. | The lighting engine, PWM cues and a room/zone model. |
| Voice | Room/device names resolve through `Manager::remote_machine_by_words` (`lib/JawnOS/Manager/Part28.pm:1090`); the media funnel reads outputs/rooms (`lib/JawnOS/Domain/MediaVoice.pm:650-665`). | “Run the living-room TV scene”; the Stage runner's `music` step carries the query/target. The scene alias index is in; room and device aliases still need the inventory. |
| Stage app | `GET /manager/stage`, `POST /manager/stage/run`, `GET /manager/stage/scenes`, `POST /manager/stage/scene`, the device read/save/command routes, the shows and `GET /manager/stage/state` and `/manager/stage/runs` reads; `stage/run_scene`, `stage/show_go`, `stage/show_back`; `JawnOS::Stage::Mode`, `Facts`, `Store`, `Devices`, `Driver`, `Dsp`, `Alias`, `Runner`, `Show`, `Decks`; help topic and start-menu entry; the pill bar (Mixer, Scenes, Devices, Remote) with the page GUI (Run/Edit/Delete, scene editor, device editor). | PWM/light and lighting-engine cues, the console deck UI, the show UI, scheduled scenes. |

### 2.1 Position against the existing apps

| App | Owns | Stage's relationship |
|---|---|---|
| **Sound** | devices and IO, house level, per-app mixer, the patchbay control surface | Stage's Audio deck reads and recalls the plan; Sound remains the low-level mixer. |
| **Studio** | production audio: takes, channel strips, master rack, video switcher | Stage can mount Studio's console and switcher as the Show decks; Studio remains the DAW. |
| **Music** | playback, the library/queue, remote players, the picture on a screen | Stage calls Music's routes for play/output/library; Music remains the player. |
| **Video** | the native picture path and its plan | Stage reads the video engine and `mvo`; it does not add a second video engine. |
| **Embedded** | boards, pins, IR remotes, proxy layouts | Stage's `ir`/`pin` drivers use the existing embedded routes; Embedded remains the hardware panel. |
| **Stage** | rooms, devices, scenes, shows, cue running | the new nexus; no engine of its own. |

### 2.2 The seams that should land before Stage code

These are not features. They are the decisions that become expensive once drivers, scenes and the
Guide all depend on them. Each is expanded in §4.9, §5.4, §8.1, §10.4–§10.6 and §11.

| Seam | Decision to make first | Why it is first |
|---|---|---|
| **Store ownership and scope** | Which app owns each routing store; whether it is house-wide or per-machine; which route writes it. | Music settings are per-machine (`@gb::machine_setting_apps` is `music` and `music_folder_toggle`), while the audio plan and sound levels are house-wide. A Stage step that writes the wrong row is a silent house-wide bug. |
| **Execution locality** | Definitions are house-wide; live state is per-host; the runner is on the manager; each step runs where the device is. | IR, pins and LAN credentials live on a board or a machine. The server cannot reach them, and the phone must not run them. |
| **Policy gate** | Scenes are requests; house level, Silence, a call, an alarm, the padlock and Security can veto or defer. | A scene that unmutes during a call, unlocks a door or blacks out during an alarm is a safety defect, not a UI bug. |
| **Versioning** | Scenes reference plan/look versions; shows pin them; `stage_run` records the resolved payload. | Copying plans into every scene makes stale snapshots and merge conflicts. |
| **Video source of truth** | `mvo` is the per-screen intent; the video engine plan is the live run; a `screen` step writes one, a `program` step sends the other. | The engine has no saved programme state; a show file must persist it or a reload loses the picture. |
| **Generated registries** | `run_scene`/`scene_list` in the app-action and capability registries; `stage` in the access and voice-group maps. | The Guide cannot call what is not registered, and the access audit refuses an unclassified `/manager` surface. |
| **Vocabulary** | Stage (app), staged (a Guide write waiting for yes), scene (saved state), `kind` (Home/Show), `mode` (movie/action/night), cue (timed show action), look (lighting state). | “Stage” already means “hold this write” in the Guide. Overloading it makes the model choose the wrong action. |
| **Lighting lifecycle** | `jawn-light` or an ESP32 Art-Net node, and who supervises/builds/stages it. | An unsupervised light process is a show-stopper, not a deferred detail. |

#### No fourth routing model

The house already has domain graphs: `audio_plan` for samples, Music's `mao` for stream outputs,
`mvo` for picture per screen, the video engine's live plan for frames, and the embedded pin/IR paths
for hardware. A Stage graph that duplicates them would be a fifth store to keep in sync.

What Stage adds is an **orchestration model**, not another media graph: a scene or cue names a
device capability, a mode, and, where it needs a plan, a plan/look **reference and version**. The
domain graphs stay authoritative; Stage reads and writes them only through the owning app's route.

A unified venue graph is only worth considering if the engines consume it directly (typed audio,
video and DMX ports). Until then it is a fourth/fifth source of truth and a guaranteed stale-copy
bug. The seam is the capability/driver contract and the store map, not a new graph.

### 2.3 Device inventory (started 2026-12-08)

The store now has the first two rows — `polaroid_tv` and `toshiba_tv` — and a `watch_tv` scene. They are data written through the Stage routes, not source constants. The two TVs and the watch are the only standalone devices; every other endpoint attaches to one of the six peers in `remote_machines`.

| Device | Where it lives | Control path today | Reports state? | Next |
|---|---|---|---|---|
| T-Watch S3 (LilyGo) | Standalone wearable remote | IR send landed in the `jw` firmware: GPIO 2, NEC or learned raw over BLE (`v0.1.4925`) and HTTP `/relay` on port 3000 (`v0.1.4934`); the Stage IR backend (`v0.1.4935`) can reach it once the device row names a `chip_id`/address and learned remotes, and the Remote pill saves a pasted raw sequence or a NEC address/command as a named remote. The Remote pill's code store now searches or pastes any brand/type and fills those remotes, and a `relay_host` (`Phone`) carries the same `ir` message over the phone's BLE bridge when the watch is not on the LAN | Unknown | The row is configured and 45 Toshiba codes are imported; connect the watch to a named BLE bridge (or give its current LAN address) and flash/stage the `/relay` image, then confirm a Power send. |
| Polaroid TV | Connected to the `Table` machine | Row `polaroid_tv`: `kind => 'screen'`, `driver => 'video'`, capability `screen`; the video driver is not implemented | Unknown | Build the `video` driver; add power/input through IR as a separate device only if the set needs it. |
| Toshiba TV | Standalone, house | Row `toshiba_tv`: `kind => 'tv'`, `driver => 'ir'`, `host => 'T-Watch S3'`, capabilities `power`/`input`/`volume`; the Stage IR backend and Remote UI are in the tree, but the row has no `chip_id`/address/port/remotes | Unknown | Add the learned remotes and watch chip id/address; then the Stage send path reaches the watch. |
| Everything else | Attached to a peer in `remote_machines` | The peer's existing Music/Sound/Video routes, relayed by machine | Per host | Name the host on every `music`, `video` and `sound` step; do not add a manager-local device for hardware that lives on a peer. |

Read the table this way: the watch is a remote deck, and its IR blaster is the intended endpoint for
the TVs; the firmware and the Stage IR backend can now send, but the watch row still needs its
address/chip id and learned remotes. The TVs are the first real IR/video devices and the `watch_tv`
scene is stored; the rest is not a device to invent but a host to name. That is why execution
locality (§5.4) and the per-machine write rule (§10.4) stay ahead of the console.

**Still to inventory:** each device's address (IR blob/chip id or LAN host), its capability
set, and whether it can report its own state. The room/device aliases in §3.1 and the room
matcher in §16 need this before “watch TV” can resolve to a stored scene. Device rows are
written through `POST /manager/stage/device`, not by a direct table write.

---

## 3. The model

Five nouns. Everything else is a driver or a view; a **mode** is a named overlay on a scene.

### 3.1 Room / Zone

A room is a **place** with devices and a default audio zone. It is where a scene happens.
“Living room”, “kitchen”, “stage”, “garage”.

- Reuse the house's place identity where it helps (the embedded proxy already binds a control
  layout to a home-plate/place). A Stage room record is likely cleaner than stretching a proxy
  layout, but the place id can be shared.
- A room owns: a display (TV/projector/screens), an audio path (house speakers, receiver, Music
  target), lights, and optional sources.

**Landed 2026-12-24.** A room is a `stage_room` record: a name, its `aliases` (other things a
person says, such as `lounge` for `living_room`), an optional `default_scene` and `audio_zone`,
stored house-wide (`stage_room_list/get/save/delete`, `GET /manager/stage/rooms`,
`POST /manager/stage/room`, delete kind `room`). `stage_room_match` is the one matcher the scene
alias index and the device lookup both call, so a room alias reaches the stored scene and the
device in that room; a device may carry its own `aliases` too (`stage_device_get` and
`stage_device_delete`). Since 2026-12-25 the matcher also accepts a room or alias one slip from
the query (`subs::guide_name_near_score`, 0.75 or better: "living rom", "lounje"), and two
different rooms never merge. The embedded place identity is still not reused; that stays open.

### 3.2 Device

One controllable thing, with a **driver** and **capabilities**, not a protocol in a scene.

```
{ uuid, name, room, kind, driver, host, address, credentials_ref, capabilities, aliases, state, position }
```

`host` is the machine or board that executes the driver — the laptop with the IR blaster, the
board with the relay, the server with the network receiver. The definition syncs; the live `state`
does not. `kind` is a label (`receiver`, `tv`, `screen`, `amp`, `lights`, `player`, `ir-blaster`, `relay`,
`dmx-node`). `driver` says how to talk to it. `capabilities` is the closed vocabulary a scene may
use; a scene that names an unknown capability is refused, not guessed.

A scene never names a protocol or a store. It names a device and a capability; the driver resolves
the protocol and calls the owning app's route.

### 3.3 Capability

A small, named operation with a value shape. Examples:

| Capability | Value | Notes |
|---|---|---|
| `power` | `on`, `off`, `status` | Prefer discrete on/off over toggle. |
| `input` | `hdmi1`, `hdmi2`, `optical`, `stream`, … | Driver maps the name to IR or network. |
| `volume` | 0–100, `up`, `down`, `mute`, `unmute` | The named device's own level; relative steps are allowed for voice. |
| `house_level` | `sound`, `quiet`, `mute`, `silence` | Sound's policy, not a device volume; the policy gate wins. |
| `mode` | `movie`, `music`, `action`, `dialogue`, `night`, `party`, … | A named profile the resolver or driver expands; never a raw number. |
| `play` | `{ query, library, shuffle, add }` | Delegates to the Music resolver. |
| `output` | a Music output key / room | Delegates to `/music/remote_output`. |
| `screen` | a video screen key + `on`/`off` + quality cap | Delegates to `mvo` / the video engine. |
| `look` | a named light look, or fixture/group values | Lighting backend decides how. |
| `ir` | a named learned remote | Escape hatch; scenes should prefer capabilities. |
| `pin` | pin + `on`/`off`/`pwm` | Board GPIO/relay. |
| `fade` | target + milliseconds | Applied by the driver or the lighting engine. |

`volume` is a **device's own level** — the receiver, the TV, the Music player. A house level
(`sound`, `quiet`, `mute`, `silence`) is a separate `house_level` capability that goes through
`sound_house_level_write` and the policy gate; it is never written as a device volume. A scene that
says “volume 35” means the named device's level, not the house's.

### 3.4 Scene

A **desired state**, not a script of toggles. A scene has a name, a `kind` (`home`, `show`), a
default `mode` (`movie`, `music`, `party`, `goodnight`), a room, optional parameters, and an
ordered list of steps. Steps may run in parallel groups, wait, fade, and carry a critical flag.

```json
{
  "name": "Watch TV in the living room",
  "kind": "home",
  "mode": "movie",
  "modes": ["action", "dialogue", "night"],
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
  "kind": "home",
  "mode": "music",
  "modes": ["background", "dinner", "party"],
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

`kind` is Home or Show; `mode` is the default audio/picture profile and `modes` are the named
overrides a person can ask for. “Watch a movie in the living room, give me action audio” runs the
`watch_movie` scene with `mode: action`; the scene does not need a second copy for each mode.

“Play Elliott Smith in the kitchen” runs that scene with `music_query = "Elliott Smith"`. The
player step uses the kitchen machine's own library setting, so a remote library or archive is found
the way the Music app already finds it. The mode definitions live in one house table (or a setting)
and are referenced, not copied into every scene; §3.6 resolves them.

### 3.5 Show and Cue

A show is an ordered cue list, each cue a scene plus timing. A cue can be recalled manually
(GO/Back/Jump), follow the audio transport at a bar/beat, or run on a wall-clock/timecode later.

**Landed 2026-12-24.** The show cue list backend is in the tree: `stage_show` holds a named cue
list (each cue a scene plus its runner options and `critical`, default true);
`JawnOS::Stage::Show::stage_show_go` runs GO/Back/Jump/Hold and Follow through the scene runner
with a per-machine cue position in the `stage` setting `show_position`, so a reload or restart
resumes at the same cue; a cue carries an optional `follow` marker (`at` seconds, or a 1-based
`bar`/`beat` with `bpm` and `beats_per_bar`) that the Follow action checks against the audio
transport; `GET /manager/stage/shows`, `POST /manager/stage/show`,
`POST /manager/stage/show/go`, `POST /manager/stage/show/back` and `GET /manager/stage/state` are
live (`docs/stage-shows.md`); the Guide has confirmed `show_go`/`show_back` capabilities and
`stage_query` reads shows. A failed critical cue stops the show where it stands; a non-critical
failure is reported and the show moves on. The cue UI remains
open.

**Wall-clock/timecode cues landed 2026-12-27.** A cue may carry `time` (wall clock
`HH:MM[:SS]` in the house zone) or `timecode` (`HH:MM:SS[:FF]` with `fps`, default 25)
instead of a manual GO or the audio transport; the store validates and normalizes both and
refuses both on one cue. The show runner's `tick` action waits before the marker (`due_at`,
`due_text`) and runs the cue when the fixed `time`/`timecode` or the wall time of `now` in
the house zone reaches it, naming `timed`/`timed_at`; `stage_show_tick` ticks one show or
every show with a timed next cue and `perl/Alarm.pl` calls it on the schedule tick beside
`stage_schedule_tick`; pinned by `t/stage-show-clock.t`
(`docs/stage-shows.md`).

**Show files landed 2026-12-27.** `JawnOS::Stage::Show::stage_show_export` builds a portable
show file (`format => 'jawnos-stage-show'`, `format_version => 1`): the show's cue list plus
the stored definition and version of every scene its cues name, with a scene the store does
not hold named in `missing_scenes` rather than invented; a `path` also writes the JSON
file. `stage_show_import` reads a file, JSON string or bundle into this house: absent scenes
are saved (an existing scene is kept unless `replace => 1`), an existing show name is refused
unless `replace => 1`, and the answer names `imported_scenes`, `kept_scenes`,
`refused_scenes`, `resolved_scenes` and `unresolved_scenes`; the round trip is pinned by
`t/stage-show-files.t` (`docs/stage-shows.md`).

- A **look** is the lighting half of a cue: fixture/group values with a fade time.
- A **show file** is the whole bundle: cue list, scenes, fixtures, audio plan reference, video
  plan reference, room/venue. It is versioned and can be exported.
- A show cue is **critical by default** for sound and lights; a failed critical step stops the
  cue and raises the console's attention. A home scene continues and reports.

### 3.6 Modes and level resolution

A mode is a **named overlay**, not a second scene. It changes the level, tone, dynamic range and
later the picture/lights, while the scene's devices, inputs and routes stay the same. This is how
“watch a movie in the living room” can have `action`, `dialogue` and `night` without three copies of
the scene.

- `kind` is Home or Show; `mode` is the default profile; `modes` lists the overrides.
- A mode has a `layer` (`room`, `content`, `context`, `picture`), a `priority`, the capabilities it
  sets, and optional constraints. A mode definition is house data, versioned and referenced.
- Precedence, highest first: **safety/policy** (Silence, a call, an alarm, the padlock, the house
  level) > **context** (`night`, `guests`) > **content** (`action`, `dialogue`) > **room**
  (`movie`, `music`, `party`) > the scene's base values.
- A mode may ask for a value, but a higher layer can cap or veto it. `action` may add +8; `night`
  may cap at 25; Silence may veto playback entirely. The effective value is the resolved one, not
  the requested one.

The volume example:

| Layer | Value | Result |
|---|---|---|
| scene base (`movie`) | receiver 30 | 30 |
| content (`action`) | +8 | 38 |
| context (`night`) | cap 25 | **25** |
| house policy (`Silence`) | veto | no playback |

“Watching a movie in the living room, give me action audio” resolves to the `watch_movie` scene,
`mode: action`, and a target. If it is late, `night` caps it; if a call is active, the scene is
`deferred` or `blocked`. The step result and `stage_run` carry the chain: “base 30 + action 8 = 38;
capped at 25 by night.” That is the answer to “why is it 25?” for the person and the Guide.

A mode can be:

- a JawnOS audio-engine master-rack mapping (EQ, compressor, limiter, loudness) when a Sound device
  opts in with `dsp => 'engine'`; a recall applies it live on a take, listen or running patch and
  stores a per-machine plan that the next Music/Studio transport arms. The patchbay's own rack is
  the plan's `master` array (`docs/stage-dsp.md`);
- a device's own DSP preset (`Movie/Action`, `Night`, `Dialogue`), applied through the receiver
  driver — a per-device adapter for when that receiver is present;
- a video preset (`cinema`, `sports`, `game`) when the picture is JawnOS;
- later, a lighting look.

The Guide picks a **named** mode; it never invents a volume number. The resolver expands the mode
and the policy into the device values, and the driver applies them. That keeps the model's job small
and the result explainable.

Modes are not free-form prompts. A new mode is data in the house mode table, with tests and a
version; a scene references it. The first modes should be `movie`, `music`, `action`, `night` and
`dialogue`; `party` and picture modes follow with the lighting/picture decks.

The landed first cut is `JawnOS::Stage::Mode`: a hand-written table with
`stage_mode_definitions()` and `stage_mode_resolve()`. The resolver also accepts the stored
`stage_mode` catalogue as `definitions` (the runner passes `Store::stage_mode_list()`), so a valid
saved mode overrides its compiled names. An entry with an unknown layer, an unknown key or a
non-numeric value is ignored and named in `definition_errors`, never applied in part. The live facts
from `JawnOS::Stage::Facts` feed the same gate (§4.9), and the result carries `values`, `reasons`,
`trace` and the `facts` it saw.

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
9. **Media readiness is a step result.** A media step starts the player and waits for its own
   `playing`/ready answer before the next step switches an input; a timeout is `timeout`, not a
   silent success.
10. **One active scene per room.** A new recall supersedes the previous room run; a show cue owns
    the stage, while another room can run in parallel. A superseded run reports `cancelled`.

### 4.9 The policy gate

A scene is a request, not an authority. Before a step runs and again after it, the runner asks the
owning policy:

- `silence_active()` is absolute; a scene may not unmute or play into a silenced house.
- `sound_muted_for(kind, app)` and `sound_level_for(app)` (`lib/JawnOS/Domain/Silence.pm`) decide
  whether a volume or media step is heard. A scene that sets 35% during a call or a Mute level is
  `blocked`, not silently applied.
- A mode may ask for a higher level (`action`), but a `night` cap, the house level, Silence and a
  call win. The resolved value and its reason are part of the step result.
- `padlock_locked_now()` and the Security app's armed state veto a door/lock step; the scene calls
  the Security route, never the table.
- A call in progress can defer a room scene until the call ends; the result says `deferred`.
- A scene may not power off the manager/server, disable a safety system, or open the house. It can
  ask the owning app, with that app's own confirmation.

Every step returns the policy answer (`blocked`, `deferred`, `ok`) with a sentence. A scene has a
`safety` level — `guest`, `home`, `trusted` — and a blackout, power-off or lock step requires the
level the owning app demands. `run_scene` checks the scene's safety, not just the generic confirm.
**Landed 2026-12-24:** the scene record stores `safety` (default `home`); the runner refuses a
`power off` or `look`/`light` blackout step below `home` and any `lock`/`padlock` step below
`trusted`, marks the step `safety_blocked` with `required_safety`, and never hands it to the driver;
an unknown word on a passed scene fails closed to `guest` (`t/stage-safety.t`).

**Which facts are live in the first cut.** `JawnOS::Stage::Facts::stage_facts` reads Silence
(`silence_active`), the house level (`sound_house_level`), the padlock
(`Manager::padlock_global_locked`) and the clock's local ring file (`clock_rings_read`) for a
ringing alarm. Silence, the Mute level and an alarm block; a call defers; the padlock is carried as
a fact and a reason but does not stop a play or a level by itself (it vetoes door/lock steps in the
driver). There is no safe in-request call probe: `JawnOS::Sco::Mixer::call_active` forks `pactl`, so
a caller may pass `call_active`, and otherwise the fact is `undef` and listed in `unknown` rather
than guessed. `sco_status_live` asks the gateway's own socket or the configured remote gateway
over TCP (`JawnOS::Sco::Client`) when the local status file is missing or stale, with a bounded
dial and a short failure memory (`docs/reception.md`); a live answer supplies the same `active`
fact, while a refused or malformed answer stays unknown.

---

## 5. Drivers

A driver is a small adapter behind the manager. The browser never speaks a protocol; it speaks
capabilities. The manager owns the registry and the credentials.

| Driver | Backend | State | First use |
|---|---|---|---|
| `ir` | A board's learned sequence via `subs::remote_send` (`lib/JawnOS/Domain/Remotes.pm:139`). | One-way; `assumed`. | TV, receiver, fan, legacy amp. |
| `pin` / `relay` / `pwm` | Board GPIO via `/manager/embedded/toggle`, board pins. | Digital send and the PWM level (0..100) are one-way (`assumed`). | Relays, dumb lights, dimmable lights, projector trigger, screen mask. |
| `network` | HTTP/TCP/UDP: Yamaha YXC/ISCP, Pioneer ISCP, Denon/Marantz, Sonos, smart TVs. | Two-way where the device answers. | Receiver input/volume/state; TV input/power. |
| `music` | `/music/transport`, `/music/remote_output`, `/music/remote_device`, the library resolver. | Read from the player cache; two-way enough. | Kitchen/living-room playback, zones. |
| `video` | `mvo`, the video engine's plan, Studio's switcher. | Engine status per screen. | Programme to screens, per-screen cap. |
| `light` | Embedded digital pin now; DMX/Art-Net/sACN later. | Digital send is one-way; the lighting engine is later. | Lights, cues, blackout. |
| `cec` | HDMI-CEC through a board or host. | Best-effort. | TV power/input without an IR blaster. |

The first real drivers are in the tree: `JawnOS::Stage::Driver::stage_apply_step` implements the `ir`
row (a declared capability mapped to a learned remote), the `sound` row (device volume/mute through
Sound, plus the opt-in `dsp => 'engine'` mode mapping, live patch recall and next-transport arming
through `JawnOS::Stage::Dsp`), the `network` row (a per-device HTTP command map, plus the Yamaha YXC
adapter and the Denon/Marantz IP control adapter (`docs/stage-denon.md`), each with a status
readback and a receiver's own `dsp => 'receiver'` preset map), and the
`pin`/`relay`/`light` rows (a digital output through `subs::embedded_toggle`) plus the PWM
light cue layer (a `pwm` device or a light device declaring `pwm` sends a level 0..100 as
the numeric board state, one-way `assumed`; a scene `light` step reaches the driver and a
level 0 blackout needs the home safety; `t/stage-light-cue.t`). The music, video, DMX and
CEC rows remain drivers to add behind the same contract, and other vendor adapters remain
open.

Rules:

- **Credentials never live in a scene.** A receiver's password or a DMX node's address belongs in
  `credentials`/`.secrets`, referenced by the device record. A scene is portable data; a secret is
  not.
- **No arbitrary code in a driver.** A driver is a closed module with a contract: `describe`,
  `read`, `write`, `verify`, `capabilities`. A scene names capabilities, not shell commands.
- **A network driver is opt-in per device.** IR is the compatibility path; network control is the
  quality path because it can read state and set an input by name.
- **A network driver has a Setup pairing step.** SSDP/mDNS or a manual address, stored with a
  `credentials_ref`; discovery is not a scene action and never runs on recall.

### 5.4 Execution locality

A scene definition is house-wide; its **state** and its **drivers** are not.

- The scene runner lives on the manager that receives the request (usually the server). It resolves
  the scene, checks policy, and dispatches each step to the device's `host`.
- A step whose device is reachable from the server runs there; a step on another machine or board
  is sent to a small Stage agent on that host over the signed peer rail. The agent runs the local
  driver and returns the step result. A host that is offline makes its steps `unreachable`.
- Do not use `remote_control` for step dispatch: it is model-mediated, Trusted, and has a narrow
  verb set. Use a structured `stage_execute` request (scene/step id, capability, value) with a
  closed verb set and the same per-host credentials.
- Credentials stay on the host that owns the device; the scene carries a `credentials_ref`, never
  a secret. A host resolves its own reference.
- The phone or tablet is a client. It never runs a driver and never holds a credential.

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

A firmware change for a board (an Art-Net node, a relay map) is staged with
`scripts/stage_firmware.pl --build --bump ... --target <board>` in the same change; an unstaged
build sends the previous firmware.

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

### 8.1 Video source of truth

- `mvo` is the **intent**: which screens receive the programme, and each screen's quality cap.
- The video engine plan is the **live run**: source, effects, size and sinks. It is not stored.
- A `screen` step writes `mvo` (through Music's setting route). A `program` step sends a video plan
  to the engine or Studio's switcher. A show file persists both, or a reload loses the picture.
- A `program` step names a source from a registry — a file, a camera, a test pattern, a Studio
  take — and a preset. The registry may point at Studio's switcher for cameras; Stage does not
  duplicate camera handling.
- A **JawnOS screen** (the engine's programme) is not the same as an **external display input**
  (the TV's HDMI1, the receiver's HDMI2). A “watch TV” scene may only set external inputs; a
  “play a movie” scene starts Music/Video, waits for readiness, then switches the input.
- Multiple screens with different programmes is not in v1. One programme, many screens with
  per-screen caps is the honest model.

---

## 9. Audio constraints

- **Sound is the audio device/mixer surface; Studio is the production mixer.** Stage's Audio deck
  orchestrates them. It should not grow a third fader implementation.
- The engine, zones and the `manage` switch are owned by `docs/studio-audio-roadmap.md` (§9, P5–P6).
  Stage never opens a device; it recalls the plan and levels through Sound's routes.
- The house plan is **one document for the house** (`lib/JawnOS/Domain/Audio.pm:30-38`), applied by
  the engine on the machine that owns the interface. A scene that changes the plan repatches the
  engine; a live fader uses the `param` path and does not repatch. Keep that distinction in the
  UI: a scene recall may be a structural change; a fader is live.
- The engine's monitor path, inserts, bus takes and master rack are the live-sound base. A Stage
  cue can recall a plan and a set of levels; it should not try to be a second mixer.
- The voice fix in §11.1 has landed: a scene that says “play in the kitchen” now uses a
  target-aware music action and a library resolver, not a local-only transport.

---

## 10. Storage and routes

### 10.1 Records

Scenes are named records with order, history and references. Propose tables, not one giant
setting:

- `stage_device` — uuid, name, room, kind, driver, host, address, credentials reference,
  capabilities JSON, state JSON, state_scope (host/house), position.
- `stage_scene` — uuid, name, kind, mode, room, payload JSON, position, updated, version.
- `stage_mode` — uuid, name, layer, priority, values JSON, constraints JSON, version.
- `stage_show` — uuid, name, payload JSON (cue list, fixture patch, plan references), version.
- `stage_run` — uuid, scene/show, started, finished, resolved payload, effective values and
  reasons, result JSON. This is the answer to “what did I just do?” and the basis for undo.

Phase 0 may decide to ship the first cut as a setting (like `audio_plan`) and migrate once the
shape is stable. The important part is that the **scene payload is data** and the **runner is the
only writer**; a browser must not keep the authoritative scene in memory. The stores have since migrated to real tables: `JawnOS::Stage::Store` reads and writes
`stage_scene`, `stage_mode` and `stage_run`, and `JawnOS::Stage::Devices` reads and writes
`stage_device`, with the old settings rows read once as a backfill and never deleted
(`docs/stage-tables.md`). Definitions stay house-wide, runs stay per signatorial, and the API is
named for the records, so no caller changed. The alias index reads the scene list rather than
keeping a second copy. A save may carry the `version` it read; a mismatched version is refused,
while an omitted one keeps the older last-writer-wins behavior.

### 10.2 Routes and capabilities

| Route | Method | Purpose |
|---|---|---|
| `/manager/stage` | GET | the app page |
| `/manager/stage/state` | GET | rooms, devices, scenes, shows, runs and the Audio/Video/Lights/cue decks |
| `/manager/stage/scene` | POST | create/update a scene |
| `/manager/stage/run` | POST | run a scene (`scene`, `room`, `force`, runtime params) |
| `/manager/stage/device` | POST | create/update a device and its credentials reference |
| `/manager/stage/device/command` | POST | one capability write, for Setup and the console |
| `/manager/stage/delete` | POST | delete one record (`kind`, `name` or `uuid`, optional `room`) |
| `/manager/stage/show` | POST | create/update a show and its cue list |
| `/manager/stage/show/go` | POST | GO / Back / Jump / Hold / Follow |
| `/manager/stage/show/back` | POST | the previous cue (Back without spelling the action) |
| `/manager/stage/runs` | GET | the cross-machine run view (all machines, optional `machine`/`limit`) |
| `/manager/stage/light` | POST | a live look or fixture/group write |

In the tree today: `/manager/stage`, `/manager/stage/state`, `/manager/stage/run`, `/manager/stage/scenes`,
`/manager/stage/scene`, `/manager/stage/devices`, `/manager/stage/device`,
`/manager/stage/device/command`, `/manager/stage/rooms`, `/manager/stage/room`,
`/manager/stage/shows`, `/manager/stage/show`, `/manager/stage/show/go`,
`/manager/stage/show/back`, `/manager/stage/runs` and `/manager/stage/delete`. The light row is
still planned.

The Guide gets a small capability set: `run_scene` (write, confirm for the loud ones),
`scene_state`/`stage_query` (read), `devices` (read), and `show_go`/`show_back` (write, confirmed;
landed 2026-12-24 as `stage/show_go` and `stage/show_back`). It should never assemble raw IR
sequences or pin writes; it picks a scene/room and, for “play X in the kitchen”, passes the query
as a scene parameter.

`run_scene` is asynchronous: it starts the run and returns a run id and the first step results;
completion arrives through `stage_run` and a notification/voice card. It must not hold a voice turn
for a ten-second IR/fade sequence. `show_go` is the same shape.

### 10.3 Help and app wiring

A new app page needs the usual wiring: a help topic with `app => 'stage'` (`t/11`), route rows
(`t/58`), a Manager helper map entry if new helpers appear (`t/54`), a domain-sub entry in
`lib/JawnOS/Domain/Loader.pm` (`t/91`), a lazy app entry and toggle (`t/63`), a start-menu
icon/entry, and a test that claims the new source files (`t/99`). New core labels go in
`language.pl` for all sixteen languages; help text lives in the help topic. A new app icon follows
the icon-set build/WebP mirror rule. The help topic is written in the on-screen words, not the
implementation's.

### 10.4 Store ownership and scope

A Stage step must call the owning app's route. It must not write a setting, table or engine socket
directly; that is how the house keeps one writer per store and the Guide's confirmation gate in
force.

| Store | Owner | Scope | Stage writes through | Notes |
|---|---|---|---|---|
| `sound/audio_plan` | Sound / `Domain::Audio` | house (`device => 'all'`) | `POST /manager/sound/plan`, live `POST /manager/sound/param` | The plan is one house document; the engine device and card profile are per-machine (`sound/audio_engine_device`, `sound/audio_engine_profile` in `@gb::machine_setting_pairs`, keyed by signatorial). |
| `sound/audio_manage` | Sound | house today; per-machine is still owed (audio roadmap P5) | `POST /manager/sound/manage` | Do not pretend a room scene can own only one machine's engine yet. |
| `sound/sound_level`, `sound/sound_profile` | Sound / `Domain::Silence` | house (`device => 'all'`) | `POST /manager/sound/level`, `POST /manager/sound/profile` | Read through `sound_house_level`/`sound_level_for`; the policy gate wins. |
| `music/mao` | Music | per-machine (`signatorial`) | `POST /music/remote_output`, `/music/remote_device` | A scene must name the machine whose stream output it changes. |
| `music/mvo` | Music | per-machine (`signatorial`) | Music setting route / `/music/remote_setting` | A screen step names the machine that owns the screen. |
| `music/remote_target`, `widget_target` | Music | per-machine | `POST /music/remote_target` | Control targets, not routing; a scene should pass its target per call. |
| `music/library` | Music | per-machine | `POST /music/remote_setting` | The kitchen player resolves its own library/archive. |
| Video engine plan | Video / `JawnOS::Video::Engine` | live, per-run | `video_engine_plan` / Studio switcher | No stored row; a show file must persist the plan it used. |
| Embedded remotes/pins/proxies | Embedded | per board/chip | `/manager/embedded/remote_send`, `toggle`, `proxy/*` | The device record names `host` and the board/chip. |
| `credentials` | Security | per host | credentials route | A `credentials_ref` only; never a secret in a scene. |
| `stage_device`, `stage_scene`, `stage_mode`, `stage_show`, `stage_run` | Stage | definitions house-wide; state/run per host | Stage routes | One new orchestration model, not a new media graph. |

Add a guard test that a Stage driver declares the owner route it uses and cannot write a settings
row directly. That test is cheaper than finding a second writer in a live show.

### 10.5 Versioning: reference, not snapshot

- A scene step names a plan/look by id and version, or a small overlay it owns. It does not copy
  the whole audio plan, `mvo` or a fixture patch.
- A show file pins the audio plan, video plan, fixture patch and look versions it was built with.
  `stage_run` records the resolved payload and versions, so a replay is exact and “what did I just
  do?” has an answer.
- Scenes and shows carry `version`/`updated`; a stale save is refused or merged with a note, the
  same optimistic-concurrency rule the rest of the house's records use.
- Undo restores the previous plan/look version or the captured two-way state; for IR it says
  “best effort”.

### 10.6 Generated registries and access gates

A Stage action is not reachable just because a route exists. The model reads generated tables, and
the access audit refuses an unclassified `/manager` surface:

- App actions live in `@gb::app_actions`; the executor reads `perl/gb/app_actions_generated.pl`.
  Add `run_scene`/`scene_list` in the source part and regenerate, or the Guide cannot see them.
- Capabilities live in `%CAPABILITY_POLICY` (`perl/help.pl`); `scripts/jawncode_emit_registry.pl`
  writes `perl/gb/capability_policy_generated.pl`. `t/640` compares the two; regenerate in the same
  change.
- The peer verb set is pinned by `t/641`/`t/643`. If a `music_control` or `stage_execute` verb is
  added for the peer rail, it belongs there too.
- `lib/JawnOS/Domain/Access.pm` must classify every `/manager/stage/...` path under a `stage`
  permission; `t/309` and `t/312` fail an unclassified route. A Stage scene that powers off or
  locks is `trusted`; a guest party scene is not.
- Voice groups are in `lib/JawnOS/Domain/Ai.pm` (`$VOICE_ACTION_GROUP`, `voice_type_*`). A new
  `stage` app defaults to `records`, which is wrong for lights and power. Map Stage to `house` (or
  per-step groups), and let a scene step carry its own group so a media step is `media` while a
  blackout is `house`/`system`.
- The voice machine resolver and the IR paths are pinned by `t/587`, `t/218` and `t/220`; the
  Stage target/machine steps must keep them green.
- The help topic (`t/11`), route rows (`t/58`), Manager helper map (`t/54`), domain-sub loader
  (`t/91`), lazy app maps (`t/63`) and `t/99` are the same gates as any new app.
- A scene is data. A new driver or capability is code and follows the agent-tools proposal path
  (`docs/agent-tools.md`); the Guide cannot add one by writing a scene.
- The nightly agent index `qa/coding_night/agent-index.md` is pinned by `t/97`; a new app appears
  there when the index is regenerated.
- Add a scene catalogue/alias index (name, room, aliases) so “watch TV” matches the scene before
  the Music/Video app does.

### 10.7 Declarative resolution: where Prolog fits

> **Canonical decision:** `docs/affect-roadmap.md` §"The Prolog / logic question — the resolver,
> first slice built" owns the house's answer. This section applies it to Stage's mode/level
> resolution and does not reopen the parser-versus-resolver or runtime question.

The mode/level problem is a logic and constraint problem: facts (devices, modes, policies), rules
(base + offset, but not above a cap), unification (room/scene/mode names), backtracking
(alternative inputs or rooms), and an explanation (“why 25?”). That is exactly Prolog's shape.

It is useful in two places, and not a third:

- **As a design and specification tool.** Write the mode, precedence and policy rules as Prolog or
  Datalog facts/rules, run the examples, and use the proof tree to check the precedence. This is
  how to find the `action` + `night` + `Silence` conflicts before they ship.
- **As a compiled decision layer.** Once the rules are settled, compile them to a small Perl
  resolver or a decision table with tests, and return a resolved step list plus provenance. The
  runner executes the list; the resolver does not run per sample, per frame or per DMX packet.
- **Not as a runtime dependency in the hot path.** The runtime and packaging decision is settled in
  `docs/affect-roadmap.md`; do not put SWI-Prolog in the manager, an engine or the light loop.

A sketch to check the rules, not code to ship:

```prolog
device(living_room, receiver, [power, input, volume, mode]).
scene(watch_movie, living_room, movie).
mode(action, [volume_offset(8), bass(2), drc(wide)]).
mode(night, [max_volume(25), drc(compressed)]).
policy(silence, [veto(playback)]).

target(Scene, Room, Mode, V, Why) :-
    scene(Scene, Room, BaseMode),
    mode(BaseMode, Base),
    mode(Mode, Override),
    apply(Base, Override, V0),
    cap(Room, Mode, Cap),
    V is min(V0, Cap),
    Why = why(V0, Cap, V).
```

The useful part is the shape: facts for devices/scenes/modes/policies, rules for precedence, a
proof tree for “why 25?”. One caution: negation as failure (`\+ call_active`) is only as good as
the fact's freshness. The policy gate must read the live call/Silence/padlock state, not a cached
Prolog fact.

The house already has this pattern: `lib/JawnOS/Domain/CapabilityLang.pm` is a typed rule language,
`DataPlanRegistry.pm` is a read/action rule registry, and `Domain/Silence.pm` is a precedence
resolver over levels. They are declarative, compiled, audited and tested, not ad-hoc branching. A
Stage mode resolver should follow that shape.

If the rule set later outgrows a hand-written table, use the bounded Datalog shape named in
`docs/affect-roadmap.md` (stratified negation, no cut, a step budget, fail closed). That shape now
exists as `lib/JawnOS/Domain/Datalog.pm`, with the Health derivation as its first caller. **The Stage
specification now uses that same engine**: `scripts/stage_logic.pl` writes the mode/precedence rules
in the reader's `(fact ...)`/`(rule ...)` form and calls `datalog_read`, `datalog_eval` and
`datalog_explain`. The runtime resolution is unchanged: `JawnOS::Stage::Mode` remains the compiled
table and nothing loads the spec in a request. The split is deliberate — the shared evaluator proves
the rules, the compiled table ships them. Do not add a Prolog runtime to the manager, an engine or
the light loop; that decision is settled there.

The evaluator has no arithmetic beyond `within`, so the spec follows `HealthLogic.pm`: the base +
offset sum, the night cap and the device ceiling are computed in Perl and injected as ground facts,
while the rules relate them and encode the layer precedence. The mode vocabulary is generated from
`JawnOS::Stage::Mode::stage_mode_definitions` and its declared role map, not restated in the script.
That closes the vocabulary risk this section used to carry: adding a tone key is one edit in
`%MODE_KEY_ROLES`, and a role the spec cannot model fails closed instead of being silently dropped.
`--check` still proves the eleven golden cases against `stage_mode_resolve`.

The valuable part for scenes is the discipline, not the language: state the facts, make the
precedence explicit, let the resolver explain itself, and keep the model's job to naming a scene,
room and mode.

The specification harness for these rules is development-only and in the tree:
`docs/stage-logic.md` and `scripts/stage_logic.pl` hold the spec that checks the mode and precedence
examples on the shared bounded Datalog engine. It is not loaded by the manager, an engine or the light
loop; the shipping resolver is the hand-written table in `JawnOS::Stage::Mode`.

The adjacent Stage surfaces have landed in the same wave: the table-backed scene/mode/run store in
`docs/stage-tables.md`, the device registry, IR and Sound drivers in `docs/stage-devices.md`, and the
cached call fact read from the screened-call gateway's status file (`docs/reception.md`).

---

## 11. What must land first

### 11.1 The voice target fix

The voice history that started this is the evidence: “pause on laptop” ran
`app=music do=transport` locally because the voice-facing transport action had no machine.
The transport and named-play halves have landed: the action declares `machine`/`target`
(`perl/gb/10_voice_actions_comms.pl:324`, `perl/gb/app_actions.jawncode:1263-1272`), the
controller resolves the name with `Manager::remote_machine_by_words` and relays through
`/music/transport` (`lib/JawnOS/Controller/voice_music_extra.pm:41-96`), a remote `seek_delta`
is refused rather than acted on here, and the fast play parser returns the cleaned query with
the resolved machine (`lib/JawnOS/Domain/Guide.pm:2371-2405`). The `play_music` tool now
declares `machine` (`perl/gb/03_engines_and_tools.pl:112-113`), and `remote_command_execute`
relays a named play to the peer's `/music/play_search` (`lib/JawnOS/Manager/Part28.pm:807-848`),
where the peer searches its own library/archive and starts the match
(`perl/Music/09_remote_control.pl:511-559`). No peer model is involved. The Guide window's
fast play and model path run a targeted play server-side rather than handing it to this
browser (`lib/JawnOS/Controller/manager_help.pm:773-783,1200-1212`).

The scene's `music_query` and target are wired through the same relay, so “play <track> in the
kitchen” is one scene step. That slice has landed. The first Stage page and `run_scene` capability
(`v0.1.4839`) mounted the mode resolver; the structured-result slice (`v0.1.4841`) made a refused
named play a failed step, and the store/runner slice (`v0.1.4846`) added the settings-backed store
and the first runner.
`JawnOS::Stage::Store` keeps the scenes, modes and runs in `stage_scene`/`stage_mode`/`stage_run`,
with the old settings rows as a one-time backfill (`docs/stage-tables.md`), and seeds Watch Movie,
Music In The Kitchen and Party. `JawnOS::Stage::Runner` resolves the mode, executes the music step
through the structured relay, handles delay/noop, names an unsupported step, and writes the run
newest-first (capped at 20). The page reads the stored list and the last run;
`GET /manager/stage/scenes` and `POST /manager/stage/scene` are the small read/save routes.

The live-facts slice adds `JawnOS::Stage::Facts`: `stage_facts($c)` reads Silence, the house level,
the padlock, a ringing alarm from the clock's local ring file, and the gateway's cached call state
(`~/.president/sco.json` through `JawnOS::Sco::Status`); a stale or missing probe is `unknown`
instead of a guess. The runner passes those facts into the policy gate, loads
`stage_mode_list()` and passes the stored catalogue as `definitions`; a valid saved mode overrides
its compiled name, and an invalid entry is ignored and reported in `definition_errors`. Every step
carries a `resolved` record — its `{param}` placeholders filled from the runtime opts and the
resolved `{volume}`/`{mode}` applied — and the run record carries the resolved values, reasons,
trace and step list. A `device`, `ir` or `pin` step is handed to
`JawnOS::Stage::Driver::stage_apply_step`; the IR driver applies a declared capability through a
learned remote, the Sound driver applies a resolved `volume`/`mute` to a named Sound output, and
the network driver sends a configured HTTP command or drives the Yamaha YXC or Denon/Marantz adapter
with a status readback. Scene, mode and device deletes write a durable `single` tombstone before
removing the row. A Sound device with `dsp => 'engine'` maps the mode to the engine's master rack
through `JawnOS::Stage::Dsp`; a recall applies it live on a take, listen or running patch and
stores a per-machine plan that the next Music/Studio transport arms. A network device with
`dsp => 'receiver'` maps the same mode to its own `presets` entry and sends it through the network
or Yamaha adapter. The patchbay's own master rack came later: the plan's `master` array builds it,
`param target:"master"` reaches it while a patch runs, and a neutral mode resets the Stage-owned
bands and dynamics. A `pin`/`relay`/`light` device sends a digital output through the embedded
board. Still missing: the PWM/light cue layer, the lighting engine, show cues, the console's
writes, and a cross-machine call status. Run delete and per-machine retention landed on 2026-12-23 (§16 item 5): a finished run offers Delete run, `stage_run_delete` tombstones the row, and the `run_keep` setting bounds the history.

### 11.2 The seam checklist

Before the Stage page, land the decisions in §2.2:

- The store ownership map and the no-direct-writes guard (§10.4).
- The execution-locality contract: manager runner, per-host agent, structured `stage_execute`
  (§5.4).
- The policy gate and scene safety levels (§4.9).
- The reference/version rule and `stage_run` (§10.5).
- The video source-of-truth split (`mvo` intent vs engine plan) (§8.1).
- The generated-registry and access gates: the no-op `run_scene` now proves the app action, the
  `stage` permission and the `house` voice group (§10.6).
- The vocabulary rule: Stage ≠ staged, scene ≠ cue ≠ look.
- The mode/layer precedence and the resolver contract: a named mode resolves to values and a
  reason; the first cut is a decision table with tests, proved by a development-time Datalog
  specification on the shared bounded engine, never a runtime dependency (§3.6, §10.7).
- The Guide's focus/referent model (`lib/JawnOS/Domain/Memory.pm`, `t/694`–`t/702`) should treat a
  room/scene as a referent, so a follow-up (“make it warmer”) has a target. That is a prompt/memory
  change, not a scene field.

---

## 12. Phases

### Landed so far

| Version | Slice |
|---|---|
| **v0.1.4821** | Voice transport target: `pause on laptop` relays to the named peer. |
| **v0.1.4822** | `JawnOS::Stage::Mode`: room/content/context precedence, night cap, policy gate. |
| **v0.1.4826** | Named playback: `play <track> on <machine>` searches that machine's library. |
| **v0.1.4836** | Nested `program` steps carry the machine. |
| **v0.1.4839** | Stage page, `stage/run_scene`, access/voice/help/start-menu wiring. |
| **v0.1.4841** | Structured named-play result; a refused nested step now fails. |
| **v0.1.4846** | `JawnOS::Stage::Store` and `Runner`: settings-backed scenes/modes/runs and real first steps. |
| **v0.1.4913** | Stage page GUI: Run/Edit/Delete, a scene editor with ordered steps, and a device editor with driver fields. |
| **v0.1.4925** | Watch IR send: GPIO 2, NEC or learned raw over the BLE `ir` message. |
| **v0.1.4932** | Stage Mixer and Remote pill scripts: Sound console strips and IR endpoint cards (now mounted by the pill shell). |
| **v0.1.4934** | Watch HTTP IR relay: `/relay` on port 3000, raw sequence on GPIO 2. |
| **v0.1.4935** | Stage IR backend: `/manager/stage/ir` endpoints and learn/save/send/delete for the Pico and the watch. |
| **v0.1.4944** | Stage pill shell: Mixer, Scenes, Devices and Remote panes; the Mixer and Remote scripts mount and the result panel spans the page. |
| **v0.1.4966** | Mixer strips drawn as the Studio console channel (knob artwork, console fader, scale, LED meter); the IR driver passes a watch's address/port and defaults its `edt`. |
| **v0.1.4970** | Remote pill saves a NEC address/command (or a pasted raw sequence) as a named IR remote. |
| **v0.1.4992** | Search index names every start-menu app (Stage included) and the Mixer page fits its window (checklist 0b). |
| **v0.1.4999** | Remote pill: right-hand handset sending through the watch, online Toshiba/Polaroid code library, and the Pico learn capture flow (checklist 0c). |
| **v0.1.5011** | Remote code store: `stage_code_source`/`stage_remote_code` tables, brand lookup across LIRC/IRDB, pasted code files, and the phone-BLE `relay_host` fallback (checklist 0c/0d). |
| **v0.1.5020** | The watch relay runs: `remote_relay_send` no longer guards on lazy `defined &` subs (a fresh worker skipped every relay); live proof `Polaroid Power` -> `ir_result ok:1`. |
| **v0.1.5033** | Remote pill: the handset is drawn as a moulded physical television remote (crown, IR window, brand plate, bevelled keys, rocker housings and a round D-pad), with a skin descriptor ready for stereo and heat-pump faces. |
| **v0.1.5035** | Stage `video` driver, first slice: a declared `screen` on/off (and a declared quality cap) arms the named host's entry in Music's `mvo` map; power and input stay IR. |
| **v0.1.5038** | Stage video: the `mvo` entry is written under every alias the reader checks (uuid, fqdn/ip, ip, hostname), so a stale uuid cannot shadow a moved row. |
| **v0.1.5058** | Stage video: resolve the peer host from the domain lister's `Mojo::Collection` (a blessed arrayref), so a cross-machine `screen` step no longer refuses its host. |
| **v0.1.5059** | Remote pill: a "Remote for" device selector, `brand`/`skin` fields, a per-device `remotes` map (canonical key -> stored name), and TV, stereo and heat-pump faces; `heat-pump` joins the device kinds. |
| **v0.1.5071** | Remote pill: "Set up remote" on a code-source card (imports the probable buttons, sets the device brand/skin/remotes), the climate keys on the heat-pump face, and the probable-button preview. |
| **v0.1.5072** | Stage codes: one-press setup backend (canonical probable set, climate aliases for mode/fan/temp/humidity/swing/timer/turbo/eco/sleep, skin inference) and `POST /manager/stage/ir/codes/setup`. |
| **v0.1.5075** | Stage setup remotes are namespaced by brand (`Toshiba Power`), so two brands coexist on one emitter. |
| **v0.1.5085** | Stage codes: Sony SIRC (12/15/20) parses from the IRDB/LIRC trees and the watch sends it as a raw frame, so a Sony TV source is usable through the one-press setup. |
| **2026-12-25** | Stage next five slices (jobs 00000203, 00000204, 00000205, 00000207, 00000215): room cards with now-playing and the generated All off scene; two-way receiver read-back state with already-correct steps skipped and reported; Clock-scheduled scenes writing `stage_run` with levels and reasons; picture modes cinema, sports and game with picture/motion levels in the resolver and spec; RC5/RC6 frame builders and IRDB/LIRC parsers. |
| **v0.1.5093** | Live mixer: the engine reports per-source/route/bus/sink/output peaks in `status` (`levels`), the Mixer pill and Sound patchbay graph light from them, scenes gain a `mixer` step that patches and levels through Sound's own routes (engine refusals named as skips) with a Run-from-Mixer picker, and the Remote handset gains hold-to-repeat and a climate LCD. |
| **v0.1.5098** | Mixer toolbar Capture: snapshot the standing mix (patch source gains and reported mutes, unmuted route gains/pans, house channel volumes/mutes, non-passive app levels) into the picker-selected scene as `mixer` steps, replacing that scene's earlier mixer steps and keeping its other steps. |
| **v0.1.5447** | Remote send road: a watch send tries the direct address then the BLE `relay_host` bridge and reports `via => relay`; the response carries a read-only `preflight` of the address, last BLE sighting, bridge availability and named homebase so a failure names the stale road. |
| **v0.1.5460** | Blaster Learn search: the Remote pill steps common Power codes (matching library Power rows first, then built-in NEC addresses) through the emitter so the device's answer identifies the code to save; nothing is stored during the search. |
| **v0.1.5472** | Pico emitter verify: `/manager/stage/ir/verify` starts a receiver learn window, sends the stored remote through the blaster, compares the captured sequence to the sent one, and deletes the capture on finish — the "LED flashes but the set does not answer" check. |
| **v0.1.5475** | Stage keeps each window on its last pill (Mixer, Scenes, Devices or Remote), with its scroll place and open editor, in the per-`.wind` view state. |
| **v0.1.5476** | The Remote face keeps its chosen emitter, device and code search in the same per-window state, so the handset and blaster selection stay with the Stage window. |
| **v0.1.7036** | Run delete and retention (checklist 5): a finished run offers Delete run (`kind => 'run'`, uuid-only, this machine); `stage_run_delete` writes a durable `stage_run` tombstone, is idempotent and refuses another machine's run; `run_keep` bounds history (1–200, default 20), and a tombstoned run is not resurrected by the legacy settings backfill. |

### Phase 0 — Inventory and contract (1 week)

List the house's current AV devices and how each is controlled: TVs, receivers, amps, speakers,
boards, IR remotes, Music targets, screens, lights. Decide the scene storage (table vs setting) and
write the driver contract. Draw the three modes and the first five scenes on paper.

**Done when** every device is in a list with a driver and a capability set, and a sample scene
validates against the capability vocabulary — even if some steps are still manual.

The contract is this document and the sample scenes are in the store; the IR, Sound,
network/Yamaha, receiver-preset and pin/relay/light drivers are in the tree. The
inventory has started from the live store (§2.3): a T-Watch S3, a Polaroid TV and a Toshiba
TV are the standalone devices; every other endpoint attaches to a peer in
`remote_machines`. Still open: each device's control path, capability set and whether
it reports state.

### Phase 0.5 — Seams (1–2 weeks)

Write the store ownership map, the execution-locality contract, the policy gate and the
reference/version rule. Add `stage` to the access map and the voice groups, add a help-topic stub
and a no-op `run_scene` capability, and prove the Guide can stage and confirm it. Decide the scene
storage and the sync scope (definitions vs state) before writing a driver.

**Done when** `run_scene` exists end to end (access-classified, voice-grouped, capability-registered,
has a help topic, staged/confirmed) and the store map has no ambiguous writer. No real device is
required.

**Landed:** `run_scene` is access-classified as `stage`, grouped as `house`, declared as an app
action, documented and staged/confirmed; the store map is §10.4. The no-op path is now a real
first runner.

### Phase 1 — Scene core and home scenes (2 weeks)

The device/scene records, the runner, the IR/pin/Music drivers, and the voice `run_scene`
capability. The first two scenes: “Watch TV in the living room” and “Music in the kitchen”. Fix the
music target in §11.1.

**Done when** both scenes run from the Guide and a read-only Stage page, each step reports
`ok`/`skipped`/`failed`/`assumed`, IR steps are idempotent/force, and the kitchen track resolves
through the Music library (local, remote or archive). The first cut (`v0.1.4846`) is in the tree:
settings store, runner, page, last run and the music step. The real tables, the scene alias index
and the IR/pin/receiver/light drivers are in the tree; show cues remain open. The page is no longer
read-only: it has Run/Edit/Delete on each scene and device, a scene editor with ordered steps, and
a device editor with driver fields; the next first-slice work is the two TV device rows and the
T-Watch IR path.

### Phase 2 — Home console and rooms (2 weeks)

Room cards, now-playing, All off, and one two-way network receiver driver (so the house can read
the current input/volume and skip already-correct steps). The first modes (`movie`, `music`,
`action`, `night`) and the level resolver; `stage_run` records the effective value and its reasons.
Scheduled scenes through Clock.

**Done when** a room's state is read back, a recall skips correct steps, and a scheduled scene
fires and reports.

**Status:** under way 2026-12-25. Home room cards, now-playing and the All off scene landed (job 00000203); read-back room state and skipping already-correct steps landed (job 00000204); Clock-scheduled scenes landed (job 00000205). The two TV device rows and the peer-hosted endpoints named by host (§2.3) remain.

### Phase 3 — Stage console: audio and video decks (3 weeks)

One page with Audio and Video decks, and a cue row that spans both. Reuse the Studio console and
the existing video engine/`mvo` stores. Stage is a controller; the engines keep the outputs. Add
`dialogue` and picture modes (`cinema`, `sports`, `game`) as the video deck lands.

**Done when** a live set can run audio and multi-screen video from one page, and a cue advances
both decks together.

**Status:** the Mixer UI is live in the Stage pill shell (`v0.1.4932`/`v0.1.4944`): a horizontally
scrolling strip rack fed by `/manager/sound/apps` and `/manager/sound/plan`, mounted beside Scenes,
Devices and Remote, each strip drawn as the Studio console's channel (`v0.1.4966`). The page is a
fitted flex item of the window (2026-12-09), so the rack scrolls inside the frame instead of painting
past it. The Remote pill now draws a right-hand handset, shaped as a moulded television remote,
with a watch and forearm behind it; a "Remote for" selector gives it a TV, stereo or heat-pump
face and the device's `remotes` map, and a code
store that searches or pastes any brand/type (Toshiba and Polaroid seeded), and a Pico learn bench
(2026-12-09); a watch paired to the phone is reached through the phone's BLE bridge by the
`relay_host` path (2026-12-09). The full audio/video decks and cue row remain open; the picture
modes cinema, sports and game landed as picture-layer modes with picture and motion levels
(job 00000207).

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
| **One-way IR drift** | The house cannot know whether an IR power command landed. | Prefer discrete on/off; mark state `assumed`; offer Force; the network driver is the two-way path when the device can report state. |
| **Fragmenting the stores** | Audio plan, `mao`, `mvo`, the video plan and new stage scenes are separate. A console that edits one and shows another lies. | Stage reads/writes the existing stores; scenes reference them by id; no fourth routing model. |
| **A fifth routing model** | A Stage graph duplicates the audio/video/light graphs; two writers mean stale copies and a UI that disagrees with the engine. | Keep the domain graphs; Stage is an orchestration overlay; scenes reference plan/look versions; guard test against direct writes. |
| **Writing the wrong settings row** | Music settings are per-machine (`@gb::machine_setting_apps`); a scene without a target writes the server's row, not the kitchen's. | Require `host`/machine on every `music`/`video` step; the store map names the row; a test pins the target. |
| **Policy bypass** | A scene unmutes during Silence or a call, or opens a lock. | Policy gate before/after each step; scene safety levels; the owning app's confirmation. |
| **Mode precedence** | `action` +8 versus a `night` cap versus Silence; a wrong order is a comfort or safety bug. | One precedence table (safety > context > content > room > base), tests, and provenance in `stage_run`. |
| **Tombstone uuid mismatch** | A peer that materialized a seed under older code holds a different uuid; a tombstone keyed to the new uuid does not match it. | Keep the legacy settings rows and the name fallback until the old build is gone; document the upgrade window. |
| **Cross-version store split** | An older peer editing a scene the table already holds is ignored; a run it appends to settings after this machine's backfill is not imported. | Keep the legacy rows and the names-only merge until no peer carries the pre-table build (`docs/stage-tables.md`). |
| **DSP arms the next transport, not the patchbay** | A Stage recall stores the per-machine plan, and a running patch now hears it through the plan's master rack; a patch whose plan did not arm a slot still refuses that knob. | The result says `armed` not `applied` when the engine cannot take it; Sound's Master rack group arms the slots, and a knob for an unarmed slot is a named refusal. |
| **Local play failure in a program** | Only the named-machine path was structured; a local `found nothing` or failed resume inside a program could look successful. | Extend the structured failure shape to the local path. **Done 2026-12-23:** the local library miss and a resume that would not start (`still paused` / `nothing loaded to resume`) return the same structured `{ok=>0}` result under `remote_command_execute` structured mode, so a Stage program step fails instead of looking played; `t/739` pins the local miss hash and the unchanged bare-string path. |
| **Rule-engine overreach** | Prolog/Datalog in the request path or the audio/video/light loop. | Resolve to a step list; hand-written table or bounded Datalog; keep the engines imperative. |
| **Video plan not persisted** | A reload loses the programme because the engine plan is live-only. | A show file pins the video plan; `stage_run` records the resolved plan. |
| **Generated registry drift** | A capability exists but the prompt, executor or access audit does not see it. | Regenerate `app_actions_generated.pl` and `capability_policy_generated.pl`; run `t/309`, `t/312`, `t/640`, `t/641`, `t/643`. |
| **Stage vs staged** | The Guide already calls a pending write “staged”; a scene named Stage confuses the model. | Use `run_scene`/`scene_list`; help/prompt wording says “the <name> scene”; test the vocabulary. |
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

1. **Storage:** settled for the first cut: scenes, modes, runs and devices now live in
   `stage_scene`/`stage_mode`/`stage_run`/`stage_device` tables, with the old settings rows as a
   backfill. A supplied stale `version` is refused, and scene/mode/device deletes write a durable
   tombstone. Run deletion and per-machine retention (`run_keep`, 1–200, default 20) landed on 2026-12-23; the cross-machine run view landed on 2026-12-24 (`stage_run_view`, `GET /manager/stage/runs`), and tombstone purge lifetime (when a delete is forgotten after every peer confirms) remains open.
2. **Rooms:** settled for the first cut (2026-12-24): a new `stage_room` record (name, aliases,
   default scene, audio zone) is the room model; reusing the embedded proxy/home-plate place
   identity is still open.
3. **Receivers:** the generic HTTP command map, the Yamaha YXC adapter and the Denon/Marantz IP control
   adapter (2026-12-24) have landed; Pioneer ISCP and Sonos remain open, or IR only until the second
   house? Deferred: the current inventory (§2.3) has no receiver, so the two TVs are the first
   network/IR targets.
4. **Lighting:** native `jawn-light` first, an ESP32 Art-Net node first, or both behind one seam?
5. **Video:** one programme for v1, or aux buses earlier for “multiple screens playing different
   things”? The Polaroid and Toshiba TVs are the first two screens.
6. **Show control:** timecode, MIDI, OSC — which one is the first external input?
7. **Operators:** one console, or remote decks for sound/lights on separate tablets? The watch in
   §2.3 is a candidate for the smallest remote deck, if that is its role.
8. **Safety default:** on controller loss, hold the last look or black out? (Blackout is safer;
   hold is less startling. Decide per venue.)
9. **Scheduling:** Clock/appointments, or a Stage-specific schedule?
10. **Store/state scope:** settled for the first cut: definitions house-wide in tables, runs per
    signatorial. The stale-`version` refusal is landed for scene/mode/device saves (`docs/stage-tables.md`); the cross-machine run view is landed on 2026-12-24 (`GET /manager/stage/runs` lists every machine's synced runs with its `machine` and hides tombstoned rows), and run records are append-only history with no `version`.
11. **Voice group:** settled for the first cut: `stage => house`. Per-step groups (lights/power =
    house/system, playback = media) are open.
12. **Scene safety:** settled for the first cut (2026-12-24): a scene stores `safety` — `guest`,
    `home` or `trusted` (default `home`); the runner refuses a `power off` or `light`/`look: blackout`
    step below `home` and a `lock`/`padlock` step below `trusted`, marks the step `safety_blocked`
    with `required_safety`, and never hands it to the driver; an unknown word fails closed to
    `guest`. Per-room or per-step safety overrides and a guest-mode switch remain open.
13. **Versioning:** do scenes reference a plan id, a version, or a named overlay, and who bumps it?
14. **Video persistence:** does a show file pin `mvo` plus the engine plan, or a new stored
    programme record?
15. **Step transport:** a dedicated signed `stage_execute` RPC or a per-host Stage agent, and where
    each host's credentials live?
16. **Mode precedence:** is safety > context > content > room > base fixed, and can a mode lock a
    lower layer? The fixed chain is now the specification's golden proof; a lower-layer lock remains
    open and unmodelled.
17. **Mode storage:** the compiled `JawnOS::Stage::Mode` table plus the real `stage_mode` catalogue.
    The runner passes the catalogue to the resolver as `definitions`; a valid stored mode overrides
    its compiled names, and an invalid entry is ignored and listed in `definition_errors`.
    Per-room/per-device modes and user-defined modes remain open.
18. **Resolver:** settled for the first cut: the hand-written `JawnOS::Stage::Mode` table with tests.
    It takes live facts (`silence`, house level, padlock, a ringing alarm) and the stored catalogue.
    The specification harness now runs on the shared `JawnOS::Domain::Datalog` engine and generates
    its vocabulary from the resolver's role map, so the old vocabulary risk is closed: a new tone
    key is one edit, an unmodelled role fails closed. The engine proves the rules; it does not run
    them. Per-room modes and a runtime logic layer remain open, and Prolog is still not a runtime
    dependency (`docs/stage-logic.md`, `scripts/stage_logic.pl`).
19. **DSP ownership:** settled: a Sound device with `dsp => 'engine'` opts the JawnOS engine's
    master rack in; a network device with `dsp => 'receiver'` maps the mode to its own `presets`
    entry; a device with `none` or no `dsp` records the mode only. A recall applies the engine plan
    live on a take, listen or running patch, resets a neutral mode, and stores it for the next
    Music/Studio transport. The patchbay's own rack is in the plan's `master` array; the receiver
    adapter sends through the generic network map or the Yamaha DSP program.
20. **Live call fact:** settled (2026-12-24): Stage reads the gateway's cached status file
    (`~/.president/sco.json` via `JawnOS::Sco::Status`) and treats `in_call` or a pipe-mode
    `line_up` as active; a stale or missing file falls back to `sco_status_live`, which asks the
    gateway itself over its socket or the configured remote gateway (TCP via `JawnOS::Sco::Client`)
    with a bounded dial and failure memory. A refused or malformed answer stays unknown.

---

## 16. Next, concretely

The mode resolver, the stored catalogue, the live facts, the table-backed scene/mode/run/device
stores with delete/tombstone, the IR, Sound, HTTP network, Yamaha YXC and pin/relay/light drivers,
the receiver preset adapter, the opt-in engine DSP mapping with the native patchbay master rack, and
the scene alias index are in the tree. The Remote pill's NEC and pasted-raw saves are in the tree
too (`v0.1.4970`).

**Current focus:** the devices the house actually has (§2.3) — the Polaroid and Toshiba TVs, the
T-Watch, and everything hosted on a `remote_machines` peer. The pill shell, Mixer and Remote are in
the tree (`v0.1.4932`/`v0.1.4944`), the dock/start-menu search now names every app the start-menu
grid draws, Stage included (2026-12-09), the Remote pill's code store searches or pastes any
brand/type and its handset and Pico learn bench are in the tree (2026-12-09), and the phone-BLE
relay is in the tree and proven live (2026-12-10). The `toshiba_tv` row is configured with the
watch id/address and the `Phone, Laptop, Table` relay hosts, and the Toshiba code set (45 remotes)
is imported. The watch is paired to the Laptop; the direct LAN address is not routable from the
lab box, so the send takes the signed relay to the Laptop's BLE bridge, and `Polaroid Power`
reached the watch (`ir_result ok:1`, 34 symbols at 38 kHz). The first checks failed because the
Laptop's peer roster was crash-damaged (the `dev` and `Phone` rows held a sync payload's bytes)
and its bridge refused the signed envelope; the database was rebuilt with `.recover` and the rows
repaired. The sender also guarded on lazy `defined &` subs, which skipped every relay in a fresh
worker; it now calls the resolver and falls back to the peer list (`t/775`). The Polaroid's
`video` driver is in the tree (`v0.1.5035`/`v0.1.5038`): a `screen` step arms the `Table` host's
`mvo` entry, and the Remote pill's handset is drawn as a moulded television remote (`v0.1.5033`).
The per-device remote set and faces are now in the tree (`v0.1.5059`): the Remote pill has a
"Remote for" selector, `brand`/`skin` fields, and a `remotes` map (canonical key -> stored name),
so the Polaroid's `Polaroid Power` lights the `Power` key; the TV, stereo and heat-pump faces are
descriptors over the same keys. The live `watch_polaroid` scene runs (`v0.1.5058` fixed the peer
lookup): the IR step sends `Polaroid Power` (`assumed`) and the video step arms the Table's
`mvo` entry (`armed`). One press now sets a source up for a device (`v0.1.5071`/`5072`/`5075`):
the library's "Set up remote" imports the source's probable (canonical) buttons, namespaces them
by brand (`Toshiba Power`) so two brands share one emitter, and saves the device's `brand`,
`skin` and `remotes` map. The climate vocabulary (mode/fan/temp/humidity/swing/timer/turbo/
eco/sleep) feeds the heat-pump/AC/dehumidifier face. Sony SIRC is in (`v0.1.5085`): the
parser builds its raw frame and the watch sends it. Samsung32 is in (2026-12-24): the IRDB/LIRC parsers, the import and the save route build its
4500/4500 raw frame; RC5 and RC6 are in (2026-12-25, job 00000215): the same parsers read RC5/RC6 rows and the save route builds Manchester frames; AC and other non-NEC sets still need the Pico learn bench or another
protocol slice. Receivers, lighting
and other vendor adapters wait until a scene changes one of those real outputs.

The remaining work, in order (check an item when it lands):

- [x] **0. Stage page GUI.** Run/Edit/Delete on scenes and devices, the scene editor with its
  ordered steps, the device editor with driver fields, and the run/command result panel.
- [x] **0a. Stage pill shell.** Mixer, Scenes, Devices and Remote panes in a horizontal pill bar
  (`v0.1.4944`); the Mixer and Remote scripts mount and the result panel spans the page.
- [x] **0b. Start-menu search and Mixer fit (2026-12-09).** The dock/start-menu index names every
  app the start-menu grid draws (Stage, Office, Clock, Sound, ...), so a new app is searchable
  before it has a settings row; the Mixer page is a fitted flex item, so its strip rack scrolls
  inside the Stage window instead of painting past the frame.
- [x] **0c. Remote code store, handset and learn bench (2026-12-09).** `JawnOS::Stage::Codes` keeps a
  `stage_code_source`/`stage_remote_code` catalogue: a curated Toshiba TV (IRDB) and Polaroid
  DVP-1000 (LIRC) seed it, a brand lookup records every model the public trees carry (heat pumps,
  ACs and projectors included), and a pasted LIRC XML/IRDB CSV file covers a set no tree has. The
  Remote pill draws a right-hand handset whose keys send through the chosen emitter, and a Pico
  receiver's learn window is named and saved without a code chart.
- [x] **0d. Phone-BLE relay (2026-12-09).** A watch paired to the phone instead of the LAN is reached
  by posting the same signed BLE relay envelope to the named `relay_host` (`Phone`); the sender
  tries the direct address first and reports a relayed send as `via => relay`.
  Live proof (2026-12-10): `Polaroid Power` relayed to the Laptop's bridge and the watch answered
  `ir_result ok:1`; the earlier refusals were the Laptop's crash-damaged peer rows and a lazy
  `defined &` guard in `remote_relay_send`.
- [ ] **1. Device inventory and records.** The first two rows and the `watch_tv` scene are in the
  live store; the control data is not.
  - [x] Characterise the watch: a T-Watch S3 remote deck; its IR blaster is the intended TV endpoint.
  - [x] Add IR send to the `jw` watch firmware (`v0.1.4925`): GPIO 2, NEC or learned raw over the
        BLE `ir` message, plus the HTTP `/relay` on port 3000 (`v0.1.4934`).
  - [x] Wire the watch into the Stage/remote path: the Stage IR backend (`v0.1.4935`) exposes
        `/manager/stage/ir` endpoints and learn/save/send/delete for the Pico and the watch. The
        Remote pill saves a pasted raw sequence or a NEC address/command (built server-side as the
        firmware's frame) as an ordinary named remote.
  - [x] Configure the watch endpoint row: the chip id/LAN address, `port` 3000, `edt` watch, the
        `Phone, Laptop, Table` relay hosts, and the Toshiba code set (45 remotes) imported through the
        Stage routes.
  - [x] Connect the watch to its homebase and confirm a Power send reaches the set (2026-12-10).
        The watch is paired to the Laptop, not the phone; the direct address is not routable from
        the lab box, so the send uses the signed relay to the Laptop's bridge. `Polaroid Power`
        reached the watch (`ir_result ok:1`), so the `/relay` flash is not needed for this path.
  - [x] Add the first `stage_device` rows: `polaroid_tv` (`screen` on `Table`, `video`) and
        `toshiba_tv` (`power`/`input`/`volume`, `ir`, host `T-Watch S3`), through
        `POST /manager/stage/device`.
  - [x] Add the Mixer and Remote pill scripts (`v0.1.4932`): the Sound strip rack and the IR
        endpoint cards.
  - [x] Implement the Polaroid's `video` driver (`v0.1.5035`/`v0.1.5038`): a `screen` on/off (with a
        declared quality cap) arms the `Table` host's `mvo` entry; power and input stay IR.
  - [x] Complete the control data (`v0.1.5059`): a per-device `remotes` map (`brand`/`skin` plus
        canonical key -> stored name) lights the Polaroid's `Polaroid Power` from the `Power` key,
        and the Remote pill has a "Remote for" selector and TV, stereo and heat-pump faces.
  - [x] Wire the live Polaroid scene (`watch_polaroid`, 2026-12-10): `polaroid_ir` power on
        (`assumed`, `Polaroid Power`) then `polaroid_tv` screen on (`armed`); the Table's `mvo`
        aliases turn on and the watch acks `ir_result ok:1`.
  - [x] One-press source setup and the climate vocabulary (`v0.1.5071`/`5072`/`5075`): the
        library's "Set up remote" imports the probable buttons namespaced by brand, saves the
        device's brand/skin/remotes, and the climate face covers heat pumps, ACs and
        dehumidifiers. Sony SIRC is in (`v0.1.5085`); Samsung32 is in
        (2026-12-24) with the IRDB/LIRC parsers and the save frame builder; AC, RC5/RC6 and other
        non-NEC sets remain a protocol/learn follow-up.
  - [x] Record each device's address (IR blob/chip id or LAN host), capability set and whether
        it reports state.
  - [x] Name every peer-hosted endpoint by its host in `remote_machines`; do not create a
        manager-local device for hardware that lives on a peer.
  - Record audit (2026-12-23, read-only store/code): every `stage_device` row carries its
    address or chip id, capabilities and `state_scope`; the IR blasters are one-way with
    host-scoped state and the video screen state arms through the mvo driver (send proof:
    the 2026-12-10 entry above). The watch rows name their `relay_host` as active
    `remote_machines` peers, and the general `devices` registry holds only the dev server,
    so no manager-local device stands in for peer hardware. This audit performed no live
    send and no store write.
- [x] **2. Lighting and vendor adapters.** PWM/light cue layer landed 2026-12-27: a `pwm`
  device (or a light device declaring `pwm`) sets a board level 0..100 through
  `subs::embedded_toggle` and reports applied + assumed, and a scene `light` step runs
  through the runner (`t/stage-light-cue.t`). The lighting engine (DMX/Art-Net/sACN) and
  the remaining vendor adapters stay open. The next vendor network adapter landed
  (2026-12-24): Denon/Marantz IP control
  (`docs/stage-denon.md`); Pioneer ISCP and Sonos remain.
- [x] **3. Room matcher (2026-12-24).** The `stage_room` record carries a room's aliases; the
  shared `stage_room_match` lets a room alias reach the stored scene and device, and a device's
  own `aliases` names it (`GET /manager/stage/rooms`, `POST /manager/stage/room`, delete kind
  `room`). The alias index still matches a scene's own words as before.
- [x] **4. Cross-machine call fact (2026-12-24).** `JawnOS::Sco::Status::sco_status_live` asks
  the gateway itself through `JawnOS::Sco::Client` (local socket or the configured remote
  gateway's TCP port) when the local status file is missing or stale; Stage's `call_active` fact
  uses that live answer, bounded and remembered on failure, and an explicit `call_active` or
  `live_status => 0` still wins. The alarm comes from the clock ring file and the padlock from the
  security row.
- [x] **5. Run delete/retention (2026-12-23).** A finished run offers Delete run
  (`kind => 'run'` on `/manager/stage/delete`); `JawnOS::Stage::Store::stage_run_delete`
  writes a durable `single` tombstone for `stage_run` before removing the row, keeps a
  second delete idempotent and refuses a run belonging to another machine. Retention is
  the `stage` setting `run_keep` (1–200, default 20; `stage_run_keep`/`stage_run_keep_set`),
  and a tombstoned run is not resurrected by the legacy settings backfill.
- [ ] **6. Audio/Video console decks and the show cue list.** The show cue list backend
  landed (2026-12-24): `stage_show` holds a named cue list, `JawnOS::Stage::Show` runs
  GO/Back/Jump/Hold and Follow through the scene runner with a per-machine position, and
  `/manager/stage/shows`, `/manager/stage/show`, `/manager/stage/show/go`,
  `/manager/stage/show/back` and `/manager/stage/state` are live (`docs/stage-shows.md`).
  Follow-the-transport cues (a cue's `follow` marker is checked against the audio transport by
  the Follow action), the Guide `show_go`/`show_back` capabilities and `stage_query` shows,
  and the stored console deck read model (`JawnOS::Stage::Decks` through `/manager/stage/state`,
  covering the Audio plan/Music transport, Video screen map and Lights device list) also landed
  on 2026-12-24, the portable show file export/import and wall-clock/timecode cues on
  2026-12-27 (`t/stage-show-files.t`, `t/stage-show-clock.t`). The console UI and deck UI
  remain open.
- [ ] **7. Retire the legacy Stage settings rows** once no peer carries the pre-table build; the
  cross-version window is in `docs/stage-tables.md`.
- [x] **8. Scene safety levels (2026-12-24).** A scene stores `safety` (`guest`, `home`, `trusted`;
  default `home`); the runner refuses a power-off or blackout look below `home` and a lock step below
  `trusted`, naming `required_safety`, and fails closed to `guest` on an unknown word.

The mode specification now runs on the shared `JawnOS::Domain::Datalog` engine, with its vocabulary
and role map generated from `JawnOS::Stage::Mode`; that is landed work described in
§10.7 and `docs/stage-logic.md`, not remaining work.

**Done when** the Polaroid or Toshiba TV turns on and switches input from a scene, and the
kitchen music scene plays on its named peer — real device state, not placeholders.

---

## 17. File map (as it stands today)

| Concern | File |
|---|---|
| House audio plan | `lib/JawnOS/Audio/Plan.pm` (sources, buses, sinks, routes and the `master` rack), `lib/JawnOS/Domain/Audio.pm`, `engine/src/patchbay.rs` (route strips, source inserts, the program master rack) |
| Sound patchbay / remote | `templates/apps/sound.html.ep`, `public/js/manager/sound/01_patchbay.js`, `perl/Music/09_remote_control.pl` |
| Studio console / house patch | `templates/studio/markup.html.ep`, `public/js/manager/studio/13_strip.js`, `public/js/manager/studio/15_house_patch.js` |
| Music library/queue | `perl/Music/05_library_and_queue.pl`, `perl/Music/09_remote_control.pl` |
| Video engine | `lib/JawnOS/Video/Engine.pm`, `docs/video-engine.md`, `perl/Music/03_remote_video.pl` |
| IR remotes | `lib/JawnOS/Domain/Remotes.pm`, `lib/JawnOS/Controller/manager_embedded.pm`, `public/js/manager/embedded/03_remotes.js` |
| Board pins/proxies | `lib/JawnOS/Controller/manager_proxy.pm`, `public/js/manager/embedded/02_board_pins.js`, `05_proxies.js` |
| Voice target | `lib/JawnOS/Manager/Part28.pm` (`remote_machine_by_words`), `lib/JawnOS/Domain/MediaVoice.pm`, `lib/JawnOS/Domain/Guide.pm` |
| Settings scope | `lib/JawnOS/Domain/Name.pm` (`setting_app_is_machine`), `perl/gb/01_state_and_defaults.pl` (`@machine_setting_apps`) |
| House level policy | `lib/JawnOS/Domain/Silence.pm` (`silence_active`, `sound_level_for`, `sound_muted_for`) |
| Rule/resolution precedents | `lib/JawnOS/Domain/CapabilityLang.pm` (typed rule language), `lib/JawnOS/Domain/DataPlanRegistry.pm` (read/action rules), `lib/JawnOS/Domain/Silence.pm` (level precedence) |
| Access and voice groups | `lib/JawnOS/Domain/Access.pm`, `lib/JawnOS/Domain/Ai.pm` (`$VOICE_ACTION_GROUP`, `voice_type_*`), `t/309`, `t/312` |
| App actions / capabilities | `lib/JawnOS/Manager/Part29.pm` (`app_action_execute`), `perl/gb/app_actions_generated.pl`, `perl/help.pl` (`%CAPABILITY_POLICY`), `perl/gb/capability_policy_generated.pl`, `t/640`, `t/641`, `t/643` |
| Help | `perl/help/topics_apps.pl` (`stage` topic) |
| Start-menu app catalogue | `lib/JawnOS/Controller/manager_misc7.pm` (`action_26091`, the built-in fallback), `lib/JawnOS/Controller/apps_misc.pm` (`/apps/start`), `public/js/manager/manager/04_search.js` (the opener), `t/773-start-menu-search.t` |
| Stage mode resolver | `lib/JawnOS/Stage/Mode.pm` (`stage_mode_resolve`, `stage_mode_definitions`, `stage_mode_keys`/`stage_mode_key_role`/`stage_mode_key_roles` role map, stored `definitions` validation) |
| Stage live facts | `lib/JawnOS/Stage/Facts.pm` (`stage_facts`: silence, house level, padlock, ringing alarm, cached or live call state), `lib/JawnOS/Sco/Status.pm` (`sco_status_read`, `sco_status_live`), `lib/JawnOS/Sco/Client.pm` (the gateway socket/TCP status line) |
| Stage store and runner | `lib/JawnOS/Stage/Store.pm` (`stage_show_list/get/save/delete`, `stage_room_list/get/save/delete`, `stage_room_match`, `stage_scene_list/get/save/delete`, `stage_all_off_scene`, `stage_room_home`, `stage_mode_list/save/delete`, `stage_run_list/save/delete`, `stage_run_view`, `stage_run_keep`/`stage_run_keep_set`, table-backed), `lib/JawnOS/Stage/Devices.pm` (`stage_device_list/get/save/delete`, table-backed), `lib/JawnOS/Stage/Runner.pm` (`stage_run_scene`, `stage_scene_schedule`/`stage_schedule_tick`/`stage_schedule_next_time`, read-back skip, resolved step list and run record), `lib/JawnOS/Stage/Show.pm` (`stage_show_go`, GO/Back/Jump/Hold/Follow and per-machine cue state), `lib/JawnOS/Stage/Decks.pm` (`stage_deck_read`, `stage_receiver_states`), `database/schema.sql`, `docs/stage-tables.md`, `docs/stage-shows.md` |
| Stage devices/driver/alias | `lib/JawnOS/Stage/Devices.pm` (`stage_device_list/get/save/delete`, `dsp`/`presets`/`pin`/`component`/`aliases` validation), `lib/JawnOS/Stage/Driver.pm` (`stage_apply_step`: IR, Sound volume/mute and opt-in engine DSP, generic network, Yamaha YXC and Denon/Marantz IP control with a receiver preset adapter, pin/relay/light; `stage_device_state`/`stage_state_matches` for read-back), `lib/JawnOS/Stage/Dsp.pm` (mode → master-rack plan), `lib/JawnOS/Stage/Alias.pm`, `docs/stage-devices.md`, `docs/stage-dsp.md`, `docs/stage-network-driver.md`, `docs/stage-yamaha.md`, `docs/stage-denon.md` |
| Stage code library | `lib/JawnOS/Stage/Codes.pm` (IRDB CSV and LIRC XML parsers, NEC, Samsung32, Sony SIRC, RC5 and RC6 mapping, canonical/climate vocabulary, `stage_code_source`/`stage_remote_code` store, brand lookup, paste and the one-press `stage_code_setup`), `GET /manager/stage/ir/codes`, `POST /manager/stage/ir/codes/{import,refresh,paste,setup}`, `t/774-stage-codes.t` |
| Phone-BLE relay | `lib/JawnOS/Domain/Remotes.pm` (`remote_relay_send`, the `relay_host` fallback), `lib/JawnOS/Stage/Remote.pm`/`Driver.pm` (the watch endpoint and step carry it), `t/775-stage-relay.t` |
| Stage specification harness (development only) | `scripts/stage_logic.pl` (shared `JawnOS::Domain::Datalog` engine, vocabulary generated from the `JawnOS::Stage::Mode` role map), `docs/stage-logic.md` |
| Stage page and scene run | `lib/JawnOS/Routes/manager_stage.pm`, `lib/JawnOS/Controller/manager_stage.pm`, `templates/apps/stage.html.ep`, `public/js/manager/stage.js` (index; the page parts are `public/js/manager/stage/01_results.js`, `02_scene_editor.js`, `03_device_editor.js`, `04_wiring.js`), `public/js/manager/stage_mixer.js`, `public/js/manager/stage_remote.js` |
| Stage tests | `t/736-music-target.t`, `t/737-stage-modes.t`, `t/738-play-target.t`, `t/739-program-play-target.t`, `t/740-stage-app.t`, `t/741-stage-store.t`, `t/742-stage-policy.t`, `t/743-stage-logic.t`, `t/744-stage-devices.t`, `t/745-stage-alias.t`, `t/746-sco-call-state.t`, `t/747-stage-engine-driver.t`, `t/748-stage-tables.t`, `t/749-stage-network-driver.t`, `t/750-stage-yamaha.t`, `t/751-stage-dsp.t`, `t/752-stage-dsp-arming.t`, `t/754-stage-pin-driver.t`, `t/755-stage-receiver-dsp.t`, `t/763-stage-mixer.t`, `t/764-stage-remote.t`, `t/765-stage-ir.t`, `t/774-stage-codes.t`, `t/775-stage-relay.t`, `t/776-stage-video-driver.t`, `t/stage-denon.t`, `t/stage-rooms.t`, `t/stage-safety.t`, `t/stage-samsung32.t`, `t/stage-show.t`, `t/stage-decks.t`, `t/stage-run-delete.t` |

**Related:** `docs/studio-audio-roadmap.md` (the audio engine and house patchbay),
`docs/affect-roadmap.md` (the canonical Prolog/logic decision), `docs/video-engine.md` (the picture path),
`docs/reception.md` (the screened-call gateway the lights/sound should not duplicate),
`docs/AGENTS-firmware.md` (boards, IR and OTA).

**Adjacent slices:** `docs/stage-tables.md` (the scene/mode/run/device tables, delete/tombstone and
backfill), `docs/stage-devices.md` (the device registry and IR/Sound drivers), `docs/stage-dsp.md`
(the opt-in engine DSP mapping), `docs/stage-network-driver.md` (the HTTP network driver),
`docs/stage-yamaha.md` (the YXC adapter), `docs/stage-denon.md` (the Denon/Marantz IP control
adapter), `docs/stage-shows.md` (the show cue list backend), `docs/stage-samsung32.md` (the Samsung32 IR
frame), and `docs/reception.md` (the screened-call status file
Stage reads for `call_active`).
