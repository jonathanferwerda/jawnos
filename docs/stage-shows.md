# Stage shows and the cue runner

This note records the first show slice: a named cue list and the GO/Back/Jump/Hold
runner over stored scenes. It is the companion to `docs/stage-roadmap.md` §3.5,
§10.1–10.2 and §16 item 6, and to `docs/stage-tables.md` (the `stage_show` table).

## What landed

- `lib/JawnOS/Stage/Store.pm` — the `stage_show` table, `stage_show_list`,
  `stage_show_get`, `stage_show_save` and `stage_show_delete`, with the same
  version/tombstone rules as scenes and rooms.
- `lib/JawnOS/Stage/Show.pm` — `stage_show_go`, GO/Back/Jump/Hold over a show's
  cues, each cue an ordinary `JawnOS::Stage::Runner::stage_run_scene` call with
  its cue options.
- `lib/JawnOS/Routes/manager_stage.pm`, `lib/JawnOS/Controller/manager_stage.pm` —
  `GET /manager/stage/shows`, `POST /manager/stage/show`,
  `POST /manager/stage/show/go`, and `POST /manager/stage/delete` with
  `kind => 'show'`.
- `t/stage-show.t` — the store, the runner and the routes.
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

A save may carry the whole show or just the fields it changes; omitted `cues`
are kept, `version` moves on and `updated` is stamped. A supplied stale
`version` is refused (`ok => 0, stale => 1`). A cue that is not an object is
refused, and a cue with no `scene` is refused naming its number. A delete writes
a durable `single` tombstone for `stage_show` before removing the row; a second
delete is idempotent.

## Running the cues

`stage_show_go($c, $spec)` takes `show`, `action` (`go` by default; `back`,
`jump`, `hold`), `index` or `cue` for `jump`, and `release` for a hold. The stored
definition is house-wide; the cue position and the held flag are this machine's
own state in the `stage` setting `show_position` (keyed by show name, per
signatorial), so a browser reload or a manager restart resumes at the same cue.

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

## What remains open

- The Audio/Video console decks and the show UI; the Guide's `show_go` and
  `show_back` capabilities (registered in `app_actions.jawncode` and
  `%CAPABILITY_POLICY`) and the staged confirmation for a loud cue.
- Follow-the-transport (bar/beat) cues, wall-clock/timecode cues, show files
  pinning audio/video plan versions, and a cross-machine show view.
- Per-cue `delay_ms` waits; a cue currently runs its scene immediately and the
  scene's own `delay` steps are the only timing.
