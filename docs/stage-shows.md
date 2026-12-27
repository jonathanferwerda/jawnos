# Stage shows and the cue runner

This note records the first show slice: a named cue list and the GO/Back/Jump/Hold
runner over stored scenes. It is the companion to `docs/stage-roadmap.md` §3.5,
§10.1–10.2 and §16 item 6, and to `docs/stage-tables.md` (the `stage_show` table).

## What landed

- `lib/JawnOS/Stage/Store.pm` — the `stage_show` table, `stage_show_list`,
  `stage_show_get`, `stage_show_save` and `stage_show_delete`, with the same
  version/tombstone rules as scenes and rooms.
- `lib/JawnOS/Stage/Show.pm` — `stage_show_go`, GO/Back/Jump/Hold and
  Follow over a show's cues, each cue an ordinary
  `JawnOS::Stage::Runner::stage_run_scene` call with its cue options.
- `lib/JawnOS/Stage/Decks.pm` — the console deck read model (`stage_deck_read`):
  the Audio deck reads the house plan/switch/uplink, Music routing map and
  player cache transport; the Video deck reads Music's per-screen `mvo` map and
  video producer choice; the Lights deck lists the pin/relay/pwm/light devices;
  the cue deck reads the stored shows and this machine's positions.
- `lib/JawnOS/Routes/manager_stage.pm`, `lib/JawnOS/Controller/manager_stage.pm` —
  `GET /manager/stage/shows`, `POST /manager/stage/show`,
  `POST /manager/stage/show/go`, `POST /manager/stage/show/back`,
  `GET /manager/stage/state`, and `POST /manager/stage/delete` with
  `kind => 'show'`.
- `perl/gb/app_actions.jawncode`, `perl/gb/13_voice_actions_media.pl` — the
  Guide's staged `stage/show_go` and `stage/show_back` actions, both asking for
  confirmation; `lib/JawnOS/Domain/GuideStage.pm` reads show cue lists through
  `stage_query` modes `shows` and `show`, and a room filter accepts a misspelled
  room or alias through `subs::guide_name_near_score`.
- `t/stage-show.t`, `t/stage-decks.t`, `t/1414-stage-query.t` — the store, the
  runner, the follow markers, the routes, the decks and the Guide answers.
- `database/schema.sql`, `lib/JawnOS/Domain/Migrations.pm` — the `stage_show`
  table and its name index, idempotently created; `t/748-stage-tables.t` pins
  the columns, the index and the sync discovery.

## The show record

```perl
{
  name  => 'band_set',
  room  => 'stage',                  # optional; the show's room
  cues  => [
    { name => 'open', scene => 'watch_movie', room => 'living_room', mode => 'movie' },
    { name => 'music', scene => 'music_in_the_kitchen',
      room => 'kitchen', music_query => 'Elliott Smith', machine => 'Kitchen',
      late_night => 1 },
    { name => 'close', scene => 'party', critical => 0 },
  ],
  version => 1,
  updated => ...,
}
```

A cue names a `scene` (stored in the house spelling; the scene may be absent from
the store, in which case the cue's run fails with the runner's missing-scene
answer). The optional runtime fields are the ones the runner accepts: `room`,
`mode`, `requested`, `music_query`, `machine`, `late_night` and `force`.
`name` is an optional cue label. `critical` defaults to `1`; a spelling such as
`0`/`false`/`off`/`no` makes the cue non-critical. `music_query` and `machine`
keep the person's words; the other keys are normalized by the same house
spelling as a scene.

A cue may also carry a `follow` marker for the audio transport: a bare number
means seconds from the track start, or an object with `at` (alias `seconds`),
or a 1-based `bar` and/or `beat` with `bpm` (default 120) and `beats_per_bar`
(default 4). The store validates the numbers, refuses a marker with none of
`at`/`seconds`/`beat`/`bar`, refuses a zero `bpm`/`beats_per_bar` and a bar or
beat below 1, and normalizes a bare number to `{ at => ... }`. The runner turns
bar/beat into seconds: bar `N`, beat `M` (1-based within the bar) is
`((N-1)*beats_per_bar + (M-1)) * 60 / bpm`; a beat alone is
`(M-1) * 60 / bpm`.

A save may carry the whole show or just the fields it changes; omitted `cues`
are kept, `version` moves on and `updated` is stamped. A supplied stale
`version` is refused (`ok => 0, stale => 1`). A cue that is not an object is
refused, and a cue with no `scene` is refused naming its number. A delete writes
a durable `single` tombstone for `stage_show` before removing the row; a second
delete is idempotent.

## Running the cues

`stage_show_go($c, $spec)` takes `show`, `action` (`go` by default; `back`,
`jump`, `hold`, `follow`), `index` or `cue` for `jump`, `release` for a hold,
and `position` for a follow (seconds; when omitted the machine's Music player
cache supplies `currentTime` and whether it is playing). The stored definition
is house-wide; the cue position and the held flag are this machine's own state
in the `stage` setting `show_position` (keyed by show name, per signatorial), so
a browser reload or a manager restart resumes at the same cue.

- **GO** runs the next cue (`last + 1`) through the scene runner: the cue's
  `scene` and its runtime options, with the cue's own options passed as the
  runner opts. On success `last` moves to that cue. At the end it answers
  `ok => 1, done => 1, at_end => 1` and runs nothing.
- **Back** runs the previous cue (`last - 1`). At the start it answers
  `ok => 1, at_start => 1` and runs nothing.
- **Jump** runs a cue by 0-based `index` or by a cue's `name` (or its `scene`
  key when no cue name matches). An index outside the cue list, an unknown cue
  name, or a jump with neither is refused with a named error.
- **Hold** sets the held flag; another `Hold` with `release => 1` clears it.
  While held, GO/Back/Jump answer `ok => 1, held => 1, skipped => 1` without
  running a cue. Another action spelling is refused.
- **Follow** advances only the next cue (`last + 1`) when that cue has a
  `follow` marker and the audio transport has reached it. The transport is the
  request's `position` when given, otherwise this machine's Music player cache
  (`currentTime` and its playing state); a non-numeric position is refused.
  Before the marker, or while the cached transport is paused with no explicit
  position, it answers `ok => 1, waiting => 1` with `due_at` and `position`
  (and `playing => 0` for a paused transport). If the next cue has no `follow`
  marker it answers `ok => 1, waiting => 1, manual => 1, next_index` and runs
  nothing, so a manual cue is left to GO. A due cue runs like GO and also
  carries `followed => 1` and `follow_at` (the marker in seconds); its speech
  says it followed the transport. At the end it answers `done => 1, at_end => 1`.
  While held it is skipped like GO/Back/Jump.
- **Tick**: advances the next cue (`last + 1`) when that cue carries a `time`
  (wall clock `HH:MM[:SS]` in the house zone) or `timecode` (`HH:MM:SS[:FF]`,
  `fps` default 25) timing marker and the clock or the supplied timecode has
  reached it. The tick position is the request's `time` (`HH:MM[:SS]`) or
  `timecode` (text or seconds), otherwise the wall time of `now` (epoch ms,
  default this moment) in the house zone; a timecode cue with no timecode
  position answers `ok => 1, waiting => 1`. Before the marker it answers
  `waiting => 1` with `kind`, `due_at`, `due_text` and `position`; a due cue runs
  like GO and carries `timed => 'wall' | 'timecode'` and `timed_at` (the marker
  text). A next cue without a timing marker answers `manual => 1, next_index` and
  runs nothing. `stage_show_tick({ show => ..., now => ..., time => ...,
  timecode => ... })` ticks one show or every stored show whose next cue is
  timed, and returns the fired cues; `perl/Alarm.pl` calls it on the same tick as
  the scheduled scenes (`stage_schedule_tick`).
- **Critical cue failure**: a failed cue still returns its runner result under
  `result` and `ok => 0`. If the cue is critical (the default), the show stops
  where it stands (`stopped => 1`, `advanced => 0`, `last` unchanged); a
  non-critical failure reports `advanced => 1` and moves `last` on so the show
  can continue.
- A show whose name is unknown (or tombstoned) is refused with
  `no show named '<name>'`.

The answer carries `show`, `action`, `total`, `cue_index`, `last`, the cue hash,
`critical`, `advanced`, the runner `result`, the new `state` and a speech
sentence. A failed critical cue does not invent a run; the cue's own runner call
still wrote its `stage_run` row.

## Guide and the console read model

The Guide carries two confirmed Stage write capabilities: `stage/show_go`
(`POST /manager/stage/show/go`, the next cue) and `stage/show_back`
(`POST /manager/stage/show/back`, the previous cue). Both take the show name,
are proposed with a confirmation sentence, and return the show runner's speech.
The read-only `stage_query` tool answers `shows` (the stored cue lists with room
and cue count) and `show` (one named show with each cue's scene, room, mode,
follow marker and non-critical flag); `counts` and `status` include the show
count, and the voice parser claims "what shows are there" / "what is the band
set show" / "what cues are in the band set show".

`GET /manager/stage/state` is the console's stored read model: `rooms`,
`devices`, `scenes`, `modes`, `shows`, the cross-machine `runs` view and
`decks` (`audio`, `video`, `lights`, `cue`). The decks never probe an engine,
board or speaker: the Audio deck carries the house plan, manage switch, uplink,
Music `mao` and player-cache transport; the Video deck carries the `mvo` screen
map with each quality cap, the `video` producer choice and its screens; the
Lights deck lists the pin/relay/pwm/light devices and says `engine => 0`; the
cue deck lists the shows and this machine's last cue and held flag per show.

## Show files

`stage_show_export($spec)` (in `JawnOS::Stage::Show`) turns a stored show into a portable
show file. `$spec` names the show (`name`, or a bare name) and an optional `path` to write
the JSON to. The file is:

```json
{
  "format": "jawnos-stage-show",
  "format_version": 1,
  "show": { "name": "band_set", "room": "stage", "cues": [ ... ], "version": 4 },
  "scenes": [ { "name": "party", "version": 2, "steps": [ ... ], ... } ],
  "missing_scenes": [ "a_scene_the_store_does_not_hold" ]
}
```

Every scene a cue names is carried as its stored definition and version; a scene the store
does not hold is named in `missing_scenes`, never invented. The answer carries `file`, `json`
and, when `path` was given, `path` and `bytes`.

`stage_show_import($spec)` reads a show file back: `path` (a file), `file` (a decoded
bundle) or `json` (the text), with an optional `replace => 1`. A wrong format, an unknown
`format_version`, a missing show name or invalid JSON is refused with a named error. An
existing show of the same name is refused (`exists => 1`) unless `replace` is set. The
file's scenes are saved when absent; a scene the house already holds is kept (listed in
`kept_scenes`) unless `replace` is set. The saved show is answered with `cue_count`, the
scenes `imported_scenes`, `kept_scenes` and any `refused_scenes`, and every cue scene
reference checked afterwards: `resolved_scenes` (the scene now exists here) and
`unresolved_scenes` (the file named it but no scene is stored).

## What remains open

- The show UI and the Audio/Video console deck UI; the staged confirmation for a
  loud cue is not split from the general show confirmation yet.
- Show files pinning the audio/video plan versions (the export carries the show
  and its scene snapshots; the audio/video plan references remain to be added),
  and a cross-machine show view.
- Per-cue `delay_ms` waits; a cue currently runs its scene immediately and the
  scene's own `delay` steps are the only timing.
- The lighting engine, PWM cues, and the Pioneer ISCP and Sonos adapters remain
  open (`docs/stage-roadmap.md` §16 item 2).

## Large-file splits (2026-12-26)

The stage mode catalogue now tracks the 9 compiled Stage modes in `t/1414-stage-query.t`.
