# The jawncode index: the table as source, a marker, and a local compact index

Stage 3A makes the merged `agent_tools` row the single source of truth for an
active definition. The synced `__president/agent_definitions` setting is now only
a small version marker, and each machine keeps a compact, machine-local
`jawncode_index` derived from the table. The read API is unchanged: it still
serves compact rows for the prompt and search, and fetches the full bundle only
on the cold execution path.

## The table is the source

A merged `definition` row in `agent_tools` holds the durable record:

- `spec` = `{ source, compiled }`, the full jawncode source and its canonical
  compiled bundle. Only this row carries them.
- `spec_hash`, the reviewer's pin and the drift check.
- `name`, `words`, `desc`, `app`, and `updated_at`, which a merge or a disable
  moves.
- a disabled definition keeps its row with a `note` containing
  `disabled <epoch-ms>`; it stays out of the active set.

`agent_tools` already indexes `name` and `(kind, status)`, and it syncs. A peer's
merged row therefore reaches this machine with the table, whether or not the
settings pull has carried the setting.

## The manifest is only a marker

`__president/agent_definitions` (device `all`) is still synced, but a merge and a
disable now write only:

```json
{ "version": "1765220000000", "updated": 1765220000000, "schema": 2 }
```

- `version` is the epoch-ms string stamped by the write that produced it. It is
  the cache key, not a semantic version.
- `schema` is `2`. A reader that sees no `rows` treats it as a marker.
- **No rows, no source, no compiled.** The write is O(1); the old shape rewrote
  every compact row on every merge (`O(N)`), and before Stage 1 it rewrote every
  bundle.

An unupgraded machine can still hold either older shape, and both read:

```json
// Stage 1: a compact row list, no bundles
{ "version": "...", "updated": ..., "rows": [ { "name": "...", ... } ] }

// older still: an array of full bundles
[ { "name": "...", "source": "...", "compiled": { ... },
    "spec_hash": "...", "words": "...", "desc": "..." } ]
```

`_agent_tool_manifest_doc` normalizes all three into `{ version, updated, schema,
rows }`. A marker has an empty `rows`. The first merge or disable rewrites the
setting as a marker, so the upgrade needs no separate step.

## The local index

`jawncode_index`, `jawncode_index_meta` and the optional `jawncode_index_fts`
are created by `database/schema.sql` and the boot migration. All are
**machine-local**: they are named in `$gb::forbidden->{tables}`, so
`sync_table_list` never offers them, the backup export drops them, and no peer
ever sees them. Each machine derives its own copy from its own synchronized
`agent_tools` table.

`jawncode_index` (one compact row per active definition):

| column | meaning |
| --- | --- |
| `name` (PK) | the capability name |
| `uuid` | the `agent_tools` row uuid |
| `kind` | `definition` |
| `surfaces`, `slots` | JSON text, derived from the compiled bundle |
| `app`, `grp` | the compiled app and group (`grp` avoids the reserved word) |
| `words`, `desc` | the approved prompt line |
| `source_hash`, `spec_hash` | source SHA-256 and the reviewer's pin |
| `updated`, `indexed_at` | the source stamp and when this row was copied |

`jawncode_index_meta` holds one row: `schema_version`, `watermark` (the newest
source `updated_at` the index has seen), `built_at`, `count`, and `build_ms`.

### The FTS5 mirror

`jawncode_index_fts` is an optional FTS5 table over the same searchable text
(`name`, `words`, `"desc"`, `app`, `grp`, and the declared `surfaces`). It is
contentful, so it stores its own copy and a delete by name is exact. The
`unicode61` tokenizer folds diacritics, and the term map and scorer fold text the
same way (lowercase, NFD, combining marks stripped, split on anything that is not
a letter or number), so `café` and `cafe` index and query as the same token. The
table and every shadow table it creates (`jawncode_index_fts_data`, `_idx`,
`_content`, `_docsize`, `_config`) are named in `$gb::forbidden`, so the sync and
backup rail never sees them.

`database/schema.sql` creates it; the boot migration does the same behind an
eval, fills a fresh mirror from an index that already has rows, and logs a miss
instead of failing the schema pass. An engine without FTS5 therefore simply has
no mirror.

The index code keeps it in step **explicitly**, not with triggers:

- `_jawncode_index_row_put` copies the compact row into the mirror after the
  index write,
- `_jawncode_index_row_delete` removes the name,
- `_jawncode_index_clear` empties the whole mirror, and
- a full `jawncode_index_refresh(full => 1)` is that clear, the active rows, and
  a best-effort `INSERT INTO ... VALUES('optimize')` so the next `MATCH` reads
  merged segments.

Availability is cached per process (the cache is keyed by the database path and
`PRAGMA schema_version`, so a dropped or created mirror is re-probed; the
`$JAWNCODE_INDEX_FTS` hook bypasses the cache). A missing or broken mirror is a
no-op on every write, never an error. A mirror write that does fail is counted
and logged once per process, and the next cold read heals it rather than losing
the row forever.

`jawncode_index_search` unions the two candidate sources. Each term is quoted
and OR'd into one `MATCH`; the mirror's names are ordered by
`bm25(jawncode_index_fts)` (best first) and capped at 500, so a broad term keeps
its best rows. Those names map back to the snapshot's compact rows, and the
term-map hits for the same terms are added to the same set (deduped by name).
The mirror therefore narrows candidates but never subtracts a row the map can
still find: a partially stale mirror is harmless. An absent or broken mirror
contributes nothing and the map (or the full scan) answers; an empty term list
still returns every filtered row. The surface/app filters, score and limit run
unchanged. `jawncode_index_fts_available` reports the path;
`$JAWNCODE_INDEX_FTS` (a test hook) forces it on or off.

The mirror narrows candidates; it never changes the compact row shape or the
ranking. `jawncode_index_status` reports `fts_present`, `fts_rows` and
`fts_in_sync`, and `scripts/jawncode_index_status.pl` prints them. `fts_in_sync`
compares content, not just counts: every `jawncode_index` row must have an
identical FTS row on all mirrored columns (name, words, `"desc"`, app, grp,
surfaces) and the mirror must hold no extra name, so a same-count content drift
is out of sync. A cold `jawncode_index_snapshot` read heals an out-of-sync
mirror with one `jawncode_index_refresh(full => 1)` (guarded so a permanently
broken mirror is not rebuilt on every call). The term map is still the fallback,
so a few hundred compact rows need no index at all. Benchmark note: the mirror's
win is a narrowed candidate set from one `MATCH` that survives a restart, not a
change to the prompt budget; `scripts/jawncode_bench.pl` still measures the
prompt paths, and t/761 remains the line/char contract.

### `jawncode_index_refresh(%opts)`

```perl
my $r = subs::jawncode_index_refresh();          # incremental
my $f = subs::jawncode_index_refresh(full => 1); # clear and rebuild
# { ok, schema_version, scanned, changed, removed, count, watermark, ms }
```

- Reads the merged definition rows once and decodes/upserts only rows whose
  `updated_at` is newer than the watermark (all rows when `full` is set, or when
  the meta row is missing or its `schema_version` does not match).
- Skips a row whose note marks it disabled.
- Removes an index name that is no longer in the active set, so a disabled or
  withdrawn definition leaves the index.
- Records the new watermark, build time and count in the meta row. A first run
  with no definitions still writes the meta, so the next read is not a rebuild.
- After a full rebuild it optimizes the mirror (best effort) and re-arms the
  read-heal guard, so a later read can heal drift at the same source watermark
  again.

### Reconciliation between machines

A peer's merged row can appear in the table before the setting moves. The
snapshot compares the meta watermark with `max(updated_at)` over the merged
rows and refreshes when the table is ahead; the index therefore includes a row
that no manifest ever named. A disabled row makes the next refresh remove the
name. The snapshot cache key contains the index schema, watermark, build time,
count, and the manifest version, so a table-only change is a cache miss.
`agent_tool_active_definitions` keys its own cache on the setting plus the
table's count and newest `updated_at` for the same reason.

## The read API

All of these live in `lib/JawnOS/Domain/AgentTools.pm` (package `subs`) and are in
`%DOMAIN_MODULE` in `lib/JawnOS/Domain/Loader.pm` (`t/91` pins both directions).

### `jawncode_index_snapshot()`

```perl
my $snap = subs::jawncode_index_snapshot();
# {
#   version => 'index:1765220000000:1765220001234',
#   rows    => [ compact row, ... ],
#   by_name => { name => compact row },
#   by_term => { term => [ row index, ... ] },   # internal, may change
# }
```

Returns the compact rows with no `source` and no `compiled`. It prefers the
local index; if the index is empty, behind the table, or from another schema, it
refreshes once and retries. On a cold read it also heals the FTS mirror when the
mirror is present and out of sync (one guarded full rebuild, then the snapshot
is rebuilt). If the index tables are unavailable (an old install, a test
double), it falls back to compact rows built from the merged table rows, plus
any legacy manifest rows the table does not have. `by_term` is an inverted term
map over name, words, desc, app, group and the declared surfaces, folded the same
way the mirror tokenizes.

### `jawncode_index_search($terms, $opts)`

```perl
my $hits = subs::jawncode_index_search(['mail', 'folder'],
    { surface => 'voice', app => 'email', limit => 10 });
```

- `$terms` is an arrayref of lowercase words. `$opts` is
  `{ surface, app, limit }`, all optional. Terms are folded (lowercase, NFD,
  combining marks stripped) before matching, so `cafe` and `café` agree.
- `surface` keeps only rows whose `surfaces` include it; `app` keeps only rows
  whose `app` matches exactly.
- Ranking weights an exact `name` match highest, then a name token, the words,
  the description, the app and the group. A row matching more terms ranks higher;
  ties sort by name.
- Returns an arrayref of compact rows, best first, at most `limit` (default 20,
  capped at 50). An empty term list returns the filtered rows in name order.
- It never decodes a compiled bundle. The candidate names are the union of the
  FTS5 mirror's matches and the inverted term map's matches, so a partially
  stale mirror narrows without hiding a row; a mirror that is absent or broken
  contributes nothing, and a term the map cannot find falls back to a linear
  scan.

### `jawncode_index_get($name)`

```perl
my $full = subs::jawncode_index_get('mail_count');
# { name, uuid, source, compiled, spec_hash, words, desc, slots, ... }
```

The cold path for execution. It resolves the name through the snapshot, then
reads one `agent_tools` row with `agent_tool_get($uuid)` (falling back to a name
lookup when the index row predates `uuid`) and returns the full `source` and
`compiled` bundle. Returns `undef` for an unknown name.

### `jawncode_index_status(%opts)`

```perl
my $s = subs::jawncode_index_status();
my $t = subs::jawncode_index_status({ refresh => 1 });
# { ok, schema_version, manifest_rows, table_rows, indexed_rows, stale,
#   fts_present, fts_rows, fts_in_sync,
#   watermark, table_watermark, built_at, build_ms }
```

`manifest_rows` counts the setting's rows (zero for a marker), `table_rows` the
active merged definitions, `indexed_rows` the local index. `stale` is true when
the meta is missing, from another schema, behind the table's watermark, or the
indexed count differs from the table's. `fts_present` is true when the optional
mirror exists, `fts_rows` its row count, and `fts_in_sync` when every index row
has an identical mirror row and the mirror has no extra name (a content check,
not just a count). `scripts/jawncode_index_status.pl` prints it (`--json`,
`--refresh`); it exits 1 when the index is stale.

### `agent_tool_active_definitions()`

Still returns `{ name, source, compiled, spec_hash, words, desc }` per active
definition, now built from the merged table rows (one query) with legacy
manifest rows folded in for names the table does not have. A disabled row and a
legacy row superseded by a merged row stay out. The Stage 0 cache remains; its
key includes the table's count and newest `updated_at`.
