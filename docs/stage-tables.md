# Stage tables

Stage's scenes, modes, runs, devices, rooms and shows live in six real tables, and the
remote-code catalogue in two more. This replaced the first cut, which kept each
collection as one JSON value on the `settings` table (`docs/stage-roadmap.md`
§10.1 allowed that cut and named the migration). The public API is unchanged, so
no caller moved:

| Function | Meaning |
|---|---|
| `stage_scene_seed` | the three sample scenes |
| `stage_scene_list` / `get` / `save` / `delete` | scene catalogue, lookup, create/update, delete |
| `stage_mode_list` / `get` / `save` / `delete` | stored mode catalogue |
| `stage_run_list` / `save` / `delete` | this machine's run history, its durable delete and the cross-machine read view (`stage_run_view`, `GET /manager/stage/runs`) |
| `stage_run_keep` / `stage_run_keep_set` | read/set the bounded per-machine retention (`run_keep`, 1–200, default 20) |
| `stage_device_list` / `get` / `save` / `delete` | device registry, lookup, create/update, delete |
| `stage_room_list` / `get` / `save` / `delete` | room records, lookup by name or alias, create/update, delete |
| `stage_room_match` / `stage_room_keys` | the shared room matcher and the keys a room is known by |
| `stage_show_list` / `get` / `save` / `delete` | show cue lists, lookup, create/update, delete |
| `stage_store_machine` | the signatorial a run belongs to |

Scene, mode, run, room and show functions live in `lib/JawnOS/Stage/Store.pm`, except the
device registry, which is `lib/JawnOS/Stage/Devices.pm`; that module owns the
`stage_device` table and creates it lazily the same way.

A scene, mode or device is still the same hash it always was. The JSON columns
are the authority for the parts with no column (a scene's `modes`/`params`/`steps`
and any later field; a mode's flat definition; a device's capability map and
driver-specific fields), and the scalar columns carry the indexed keys and the
`version`/`updated` pair. `uuid`, `server_time`, `ost`, `position` and `priority`
are storage, not API.

## Shapes

```
stage_scene(uuid, name, kind, room, mode, payload, position,
            version, updated, server_time, ost)
stage_mode (uuid, name, layer, priority, values, constraints,
            version, updated, server_time, ost)
stage_run  (uuid, scene, room, mode, requested, started, finished, ok,
            resolved, steps, result, machine, server_time, ost)
stage_device(uuid, name, room, kind, driver, payload, position,
            version, updated, server_time, ost)
stage_room  (uuid, name, payload, position, version, updated,
            server_time, ost)
stage_show  (uuid, name, payload, position, version, updated,
            server_time, ost)
stage_code_source(uuid, id, source, brand, kind, model, url, note,
                  updated, server_time, ost)
stage_remote_code(uuid, source_uuid, source, brand, kind, model,
                  button, label, protocol, address, subaddress, command,
                  bits, repeats, seq, updated, server_time, ost)
```

- `uuid` is unique. `server_time` and `ost` are on every row.
- `stage_scene.payload` is the scene hash minus the columns above. A scene's `safety` (`guest`,
  `home`, `trusted`, default `home`) is a payload field, not a column; the store validates the closed
  set and a partial save keeps the stored level.
- `stage_mode.values` is the mode definition as one flat JSON object. `values` is
  a SQLite keyword, so the column is quoted in every `CREATE TABLE`.
  `stage_mode.constraints` is reserved for a later split of the constraint
  vocabulary and is only restored when a caller set it.
- `stage_run.result` is the whole run hash, so a read returns exactly what was
  saved (the runner adds `mode`, `resolved`, `steps`, `facts`, `music`).
  `resolved`/`steps` are duplicated as typed JSON for a future query view.
- `stage_device.payload` is the device hash minus the columns above (except
  `uuid`, which stays in the payload when a caller supplied it). It keeps every
  field this slice does not know, so `remotes`, `edt`, `chip_id`, `relay_host`,
  `sound_kind` and the network driver's `protocol`/`commands`/`headers` survive a
  save and a read untouched. The row's own uuid is storage identity.
- `stage_room.payload` is the room hash minus the columns above: `aliases` (house-spelling
  keys, the room name itself dropped), `default_scene`, `audio_zone` and any later field.
- `stage_show.payload` is the show hash minus the columns above: `room` and the `cues`
  list (each cue's scene, runtime options and `critical` flag). The cue position and
  held flag are per-machine state in the `stage` setting `show_position`, not on this row.
- `stage_code_source` is one online catalogue row: a brand/kind/model and the
  public file's `url` (empty for a pasted set). `stage_remote_code` is its
  parsed NEC buttons, keyed by `source_uuid`; the `seq` is the frame the watch
  sends. Both are house-wide and carry `server_time`, so the sync rail finds
  them.

Indexes: `idx1_stage_scene (name, room)`, `idx1_stage_mode (name)`,
`idx1_stage_run (machine, started)`, `idx1_stage_device (name, room)`,
`idx2_stage_device (name)`, `idx1_stage_room (name)`, `idx1_stage_show (name)`, `idx1_stage_code_source (brand, kind, model)`,
`idx2_stage_code_source (id)`, `idx1_stage_remote_code (brand, kind, model)` and
`idx2_stage_remote_code (source_uuid)`.

## Scope

Definitions are house-wide; a run is per machine. `stage_run_list` filters
`machine = stage_store_machine()`, orders newest first
(`coalesce(cast(started as integer), 0) desc, rowid desc`), and `stage_run_save`
trims that machine's history to the newest 20, deleting older rows. Devices,
rooms and shows are house-wide and ordered by `position, rowid`.
`stage_run_view` is the cross-machine read: it lists every synced `stage_run` row
(including a peer machine's rows) newest first, hides a tombstoned row, carries
the row's `machine` on each returned run, reports the per-machine `counts` and
`machines` (this machine first), takes an optional `machine` filter and a
bounded `limit` (default 50, capped at 200). `GET /manager/stage/runs` passes
`machine` and `limit` through. It changes no row and leaves retention per
signatorial, so `stage_run_save`'s trim still touches only this machine's
history.

## Sync

The tables were added to `database/schema.sql` and to the idempotent command list
in `lib/JawnOS/Domain/Migrations.pm`. They carry `server_time`, which is the only
predicate `sync_table_list` uses, so the ordinary sync rail discovers them
automatically. There is no separate sync list to edit, and no entry in
`$gb::forbidden`. `t/748-stage-tables.t` pins the columns, the indexes and the
sync discovery for all six tables.

`JawnOS::Stage::Store` and `JawnOS::Stage::Devices` also create their tables
lazily (`CREATE TABLE IF NOT EXISTS`, same statements) so a script or a test that
runs before the boot migration still works.

## Seed and save rules

- An empty scene table reads as the three seeded scenes; an empty mode table reads
  as the compiled `JawnOS::Stage::Mode` catalogue. **A read does not write the
  seed.**
- The first save writes the seed list plus the new row, so the samples survive a
  save. A delete materializes the surviving seed first (below).
- A save may carry the whole record or only the fields it changes. Omitted
  `steps`/`modes`/`params` are kept, `version` moves on and `updated` is stamped.
- A save that names a `version` the stored row has left is refused without
  writing: `{ ok => 0, stale => 1, error, version, scene|mode|device }`. A save
  that omits `version` keeps the old last-writer-wins behaviour. A new row starts
  at version 1. This applies to scenes, modes, devices, rooms and shows.

## Delete and tombstones

Each delete sits behind the same table-backed API: `stage_scene_delete`,
`stage_mode_delete`, `stage_run_delete`, `stage_room_delete` and `stage_show_delete` in `lib/JawnOS/Stage/Store.pm`, and `stage_device_delete` in
`lib/JawnOS/Stage/Devices.pm`, reached through
`POST /manager/stage/delete` (`kind` = `scene`/`mode`/`device`/`run`/`room`/`show`, plus `name` or
`uuid`, and an optional `room`). A run is deleted by `uuid` on this machine only. The page itself is unchanged.

- The target is found by `uuid`, or by name; a room narrows a scene or device by the shared room
  matcher, so a room alias matches; a device also answers to its own `aliases`.
- The delete writes a durable `single` tombstone into `sync_log`
  (`tbl` = the Stage table, `app` = `stage`, `uuid`, `scope` = `single`, and the
  stored name in `additional`) **before** removing the row. The merge in
  `Manager::Part17` drops any incoming row whose uuid a `single` tombstone names,
  which is what stops a peer handing the record back; a local-only delete would
  not survive the next pull. The tombstone also reaches peers through
  `/manager/sync_tombstones`.
- The result is `{ ok => 1, deleted => 1, table, uuid, name, count }`. A second
  delete finds no row but a matching tombstone and answers
  `{ ok => 1, deleted => 0, already => 1, ... }`; it is not an error and writes no
  second tombstone. An unknown record with no tombstone is an error.
- A read honours the tombstone as well: a stored row whose uuid is tombstoned is
  skipped, and a legacy settings row or seed whose name is tombstoned is skipped.

Runs are history, and their delete is narrower: `stage_run_delete` takes a run `uuid`, refuses a run owned by another machine, writes the same durable `sync_log` tombstone (`tbl` = `stage_run`) before removing the row, and answers an idempotent second delete with `already => 1`. Retention is the `stage` setting `run_keep` (1–200, default 20): `stage_run_save` trims this machine's history to the newest count, and `stage_run_keep`/`stage_run_keep_set` read and validate it. The legacy run backfill is skipped once any `stage_run` tombstone exists, so deleting the last run does not re-import the old settings list (`docs/stage-roadmap.md` §16 item 5).

### The seeded scene

`stage_scene_list` returns the three seeded scenes when the table is empty, so a
seed has no row to delete by name. `stage_scene_delete` first materializes the
surviving seed as rows with stable uuids (`stage_scene_seed_<name>`, the same on
every machine), then tombstones and removes the named one. The other samples stay
rows, and the empty-table fallback drops every tombstoned seed name/uuid, so a
deleted seed does not reappear on the next read. A later save under a deleted
seed's name creates a new row with a new uuid, not the tombstoned identity.

### The compiled mode

The compiled catalogue in `JawnOS::Stage::Mode` is code. A compiled mode with no
stored row has nothing to tombstone, so `stage_mode_delete` refuses it:
`{ ok => 0, compiled => 1, error => "the compiled mode '<name>' cannot be deleted;
save an override first" }`. Save an override to change it. Once a stored row
exists (the first mode save writes the compiled catalogue plus the saved row),
deleting that row removes the entry from the catalogue, because the compiled
fallback only answers an empty table; a house with other stored modes does not
see the compiled definition return. Hiding a compiled mode outright would need a
suppression row, which is not built.

### Tombstones and older peers

The tombstone uuid matches a peer's copy only when both machines gave the record
the same uuid. Seed scenes use a stable uuid only once a machine runs this code;
a peer that saved a seed under the older code has a different uuid, so the name
in `additional` is what holds back its legacy settings row, while a stored table
row from that peer is matched by uuid alone. A deliberately re-added record is a
new uuid and is never blocked by the old tombstone.

Tombstones are kept until every known remote machine has confirmed reading past
them (`tombstone_purge`); with no remote machines the log clears wholesale. Until
then they are the durable record of the delete.

## Backfill and the cross-version caveat

The old settings rows are read, never deleted:

```
app => 'stage', setting => 'stage_scene',  device => 'all'
app => 'stage', setting => 'stage_mode',   device => 'all'
app => 'stage', setting => 'stage_run',    device => <signatorial>
app => 'stage', setting => 'stage_device', device => 'all'
```

When a table is empty and the matching old row exists, a read copies it into the
table once (the run backfill is per machine). The copy is idempotent: it only runs
while the table has no rows, so a second read does not duplicate anything. The
backfill skips a name a tombstone holds, so a deleted record in an old settings
row is not imported back.

While a legacy row still exists, a scene or mode read also adds any **name** the
table does not already hold. The table wins for every name it contains. This keeps
a peer on the previous build able to contribute a new mode or scene. A tombstoned
name is skipped here too. The device read is table-only: its backfill is the one
import.

**Caveat.** A peer on the older build that edits a row the table already holds is
not seen: its settings write is ignored because the table is authoritative for
that name. This includes a device edited on a peer after this machine has
backfilled its registry, and a run an old peer appends to its settings row after
this machine has backfilled its own (the run backfill only fires while this machine
has no run rows). Both are expected during the transition and need no action until
the settings rows can be retired; removing them then is the follow-up.

## What remains settings-backed

The four legacy Stage settings rows themselves remain in the database as the
compatibility source described above. No Stage collection reads or writes a
settings row except that one-time backfill.

## Tests

- `t/741-stage-store.t` — seed read, scene save/merge/version and stale refusal,
  mode save/version and stale refusal, run order/cap/machine filter, the
  one-time backfill from an old settings row, and the delete/tombstone path: a
  deleted seed does not reappear, a second delete is idempotent, one `single`
  tombstone per uuid, a compiled mode is refused, and a stored override deletes.
- `t/744-stage-devices.t` — the table-backed device registry, validation and
  normalization, partial save, version and stale refusal, the drivers, the
  page/routes, and device delete by name/uuid with an idempotent second call.
- `t/748-stage-tables.t` — schema shape, columns, indexes and sync discovery.
- `t/stage-run-delete.t` — run delete by uuid with a durable `stage_run` tombstone, an idempotent second delete, refusal of another machine's run, the bounded `run_keep` retention setting (1–200, default 20), and the page's Delete run control, route and help topic.
