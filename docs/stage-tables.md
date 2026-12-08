# Stage tables

Stage's scenes, modes and runs live in three real tables. This replaced the first
cut, which kept each collection as one JSON value on the `settings` table
(`docs/stage-roadmap.md` §10.1 allowed that cut and named the migration). The
public API in `lib/JawnOS/Stage/Store.pm` is unchanged, so no caller moved:

| Function | Meaning |
|---|---|
| `stage_scene_seed` | the three sample scenes |
| `stage_scene_list` / `get` / `save` | scene catalogue, lookup, create/update |
| `stage_mode_list` / `get` / `save` | stored mode catalogue |
| `stage_run_list` / `save` | this machine's run history |
| `stage_store_machine` | the signatorial a run belongs to |

A scene or mode is still the same hash it always was. The JSON columns are the
authority for the parts with no column (a scene's `modes`/`params`/`steps` and any
later field; a mode's flat definition), and the scalar columns carry the indexed
keys and the `version`/`updated` pair. `uuid`, `server_time`, `ost`, `position` and
`priority` are storage, not API.

## Shapes

```
stage_scene(uuid, name, kind, room, mode, payload, position,
            version, updated, server_time, ost)
stage_mode (uuid, name, layer, priority, values, constraints,
            version, updated, server_time, ost)
stage_run  (uuid, scene, room, mode, requested, started, finished, ok,
            resolved, steps, result, machine, server_time, ost)
```

- `uuid` is unique. `server_time` and `ost` are on every row.
- `stage_scene.payload` is the scene hash minus the columns above.
- `stage_mode.values` is the mode definition as one flat JSON object. `values` is
  a SQLite keyword, so the column is quoted in every `CREATE TABLE`.
  `stage_mode.constraints` is reserved for a later split of the constraint
  vocabulary and is only restored when a caller set it.
- `stage_run.result` is the whole run hash, so a read returns exactly what was
  saved (the runner adds `mode`, `resolved`, `steps`, `facts`, `music`).
  `resolved`/`steps` are duplicated as typed JSON for a future query view.

Indexes: `idx1_stage_scene (name, room)`, `idx1_stage_mode (name)`,
`idx1_stage_run (machine, started)`.

## Scope

Definitions are house-wide; a run is per machine. `stage_run_list` filters
`machine = stage_store_machine()`, orders newest first
(`coalesce(cast(started as integer), 0) desc, rowid desc`), and `stage_run_save`
trims that machine's history to the newest 20, deleting older rows.

## Sync

The tables were added to `database/schema.sql` and to the idempotent command list
in `lib/JawnOS/Domain/Migrations.pm`. They carry `server_time`, which is the only
predicate `sync_table_list` uses, so the ordinary sync rail discovers them
automatically. There is no separate sync list to edit, and no entry in
`$gb::forbidden`. `t/748-stage-tables.t` pins the columns, the indexes and the
sync discovery.

`JawnOS::Stage::Store` also creates its three tables lazily (`CREATE TABLE IF NOT
EXISTS`, same statements) so a script or a test that runs before the boot
migration still works.

## Seed and save rules

- An empty scene table reads as the three seeded scenes; an empty mode table reads
  as the compiled `JawnOS::Stage::Mode` catalogue. **A read does not write the
  seed.**
- The first save writes the seed list plus the new row, so the samples survive
  until a later delete/tombstone slice.
- A save may carry the whole record or only the fields it changes. Omitted
  `steps`/`modes`/`params` are kept, `version` moves on and `updated` is stamped.

## Backfill and the cross-version caveat

The old settings rows are read, never deleted:

```
app => 'stage', setting => 'stage_scene', device => 'all'
app => 'stage', setting => 'stage_mode',  device => 'all'
app => 'stage', setting => 'stage_run',   device => <signatorial>
```

When a table is empty and the matching old row exists, a read copies it into the
table once (the run backfill is per machine). The copy is idempotent: it only runs
while the table has no rows, so a second read does not duplicate anything.

While a legacy row still exists, a read also adds any **name** the table does not
already hold. The table wins for every name it contains. This keeps a peer on the
previous build able to contribute a new mode or scene.

**Caveat.** A peer on the older build that edits a row the table already holds is
not seen: its settings write is ignored because the table is authoritative for
that name. A run an old peer appends to its settings row after this machine has
backfilled its own runs is likewise not imported (the run backfill only fires
while this machine has no run rows). Both are expected during the transition and
need no action until the settings rows can be retired; removing them then is the
follow-up.

## What remains settings-backed

`stage_device` is still one JSON collection on `settings`
(`app => 'stage', setting => 'stage_device', device => 'all'`,
`lib/JawnOS/Stage/Devices.pm`). It was deliberately left out of this slice; the
device registry moves the same way later. The three legacy Stage settings rows
themselves also remain in the database as the compatibility source described
above.

## Tests

- `t/741-stage-store.t` — seed read, scene save/merge/version, mode save, run
  order/cap/machine filter, and the one-time backfill from an old settings row.
- `t/748-stage-tables.t` — schema shape, columns, indexes and sync discovery.
