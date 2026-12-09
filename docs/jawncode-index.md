# The jawncode index: a compact activation manifest and a read API

Stage 1 of the jawncode index stops the synced `__president/agent_definitions`
setting from carrying every compiled bundle, and exposes a small read API for the
prompt and the cold execution path. The durable record is the `agent_tools` table:
a merged `definition` row keeps its full `spec` (`{ source, compiled }`), and the
table already indexes `name` and `(kind, status)`. The setting is now a derived,
compact view of those rows.

## The manifest

`__president/agent_definitions` (device `all`) is one object:

```json
{
  "version": "1765220000000",
  "updated": 1765220000000,
  "rows": [
    {
      "name": "mail_count",
      "uuid": "3f0c...",
      "kind": "definition",
      "surfaces": ["guide", "voice"],
      "app": "email",
      "group": "comms",
      "words": "count a mail folder",
      "desc": "count the threads in a folder",
      "slots": { "folder": { "type": "string", "required": 1 } },
      "source_hash": "b4d1...",
      "spec_hash": "9a02...",
      "updated": "1765220000000"
    }
  ]
}
```

- `version` is the epoch-ms string stamped by the write that produced the
  manifest (`merge` or `disable`). It is the cache key, not a semantic version.
- `updated` is the same stamp at the top level.
- A row carries only what the prompt and search need. `source_hash` is
  `sha256_hex(source)`, so a changed source is visible without carrying it;
  `spec_hash` stays the reviewer's pin and the drift check.
- `surfaces`, `slots`, `app` and `group` are derived from the compiled bundle at
  merge time. `slots` is the argument schema: a capability's own slots, or a
  program's unbound slots. A row may omit `slots` (an older manifest); readers
  treat it as empty and `jawncode_index_get` supplies the full schema from the
  table.
- **No `source` and no `compiled`.** Those live only on the `agent_tools` row.
  The setting therefore grows with the number of definitions, not with the size
  of their bundles.

### Why the setting no longer carries bundles

Every merged definition used to be appended to the synced setting as
`{ name, source, compiled, spec_hash, words, desc }`. A house with many
definitions synced every bundle to every machine on every settings pull, and the
prompt's readers decoded them. The table was already the durable, indexed source
of truth, so the setting is now a derived index: small enough to sync, small
enough to scan, and rebuildable from the table.

The merge and disable paths still rewrite the whole row list. That is **O(N)
compact rows**, not **O(N × bundle bytes)**: the payload is a name and a handful
of short fields per definition. Making it O(1) would need a schema change (a
side table or a per-row setting), which is deliberately out of scope for Stage 1.

## The read API

All three live in `lib/JawnOS/Domain/AgentTools.pm` (package `subs`) and are in
`%DOMAIN_MODULE` in `lib/JawnOS/Domain/Loader.pm` (`t/91` pins both directions).

### `jawncode_index_snapshot()`

```perl
my $snap = subs::jawncode_index_snapshot();
# {
#   version => '1765220000000',
#   rows    => [ compact row, ... ],
#   by_name => { name => compact row },
#   by_term => { term => [ row index, ... ] },   # internal, may change
# }
```

Returns the compact rows with no `source` and no `compiled`. It reads the
manifest only; a bundle is decoded only when the setting is still the old shape.
`by_term` is an inverted term map used by search (name, words, desc, app, group,
and the declared surfaces, lowercased and tokenized).

### `jawncode_index_search($terms, $opts)`

```perl
my $hits = subs::jawncode_index_search(['mail', 'folder'],
    { surface => 'voice', app => 'email', limit => 10 });
```

- `$terms` is an arrayref of lowercase words. `$opts` is
  `{ surface, app, limit }`, all optional.
- `surface` keeps only rows whose `surfaces` include it; `app` keeps only rows
  whose `app` matches exactly.
- Ranking weights an exact `name` match highest, then a name token, the words,
  the description, the app and the group. A row matching more terms ranks higher;
  ties sort by name.
- Returns an arrayref of compact rows, best first, at most `limit` (default 20,
  capped at 50). An empty term list returns the filtered rows in name order.
- It never decodes a compiled bundle. The inverted map narrows the candidates;
  a term the map cannot find falls back to a linear scan so a partial word can
  still match a description.

### `jawncode_index_get($name)`

```perl
my $full = subs::jawncode_index_get('mail_count');
# { name, uuid, source, compiled, spec_hash, words, desc, slots, ... }
```

The cold path for execution. It resolves the name through `by_name`, then reads
one `agent_tools` row with `agent_tool_get($uuid)` (falling back to a name lookup
when the manifest predates `uuid`) and returns the full `source` and `compiled`
bundle. Returns `undef` for an unknown name.

## Old-shape read and migration

An unupgraded machine still holds the old setting, an array of full bundles:

```json
[ { "name": "...", "source": "...", "compiled": { ... },
    "spec_hash": "...", "words": "...", "desc": "..." } ]
```

- `agent_tool_active_definitions` reads it unchanged and keeps returning
  `{ name, source, compiled, spec_hash, words, desc }`.
- The snapshot folds each old bundle into a compact row (deriving `surfaces`,
  `slots`, `app` and `group`) and stamps the version `legacy:<hash of the raw
  setting>`.
- The first definition **merge** or **disable** rewrites the setting in the new
  manifest shape, so the upgrade happens on a normal write and needs no migration
  step. `agent_tool_active_definitions` keeps a merged-row fallback for a
  machine whose settings pull has not arrived: the table is read once and mapped
  by uuid and name, never once per definition.

## Cache and version rules

- The snapshot is cached in `%subs::jawncode_index_cache`, keyed by the manifest
  `version` and the row count. A new merge or disable stamps a new version, so
  the next read is a miss without an explicit invalidation.
- `agent_tool_active_cache_clear` clears both the active-list cache and the index
  cache. Every writer (`agent_tool_merge`, `agent_tool_disable`,
  `agent_tool_create`, `agent_tool_transition`) calls it.
- `perl/hooks.pl` clears `%subs::jawncode_index_cache` in the request-scoped
  memory reset before and after dispatch, alongside `%subs::setting_memo` and
  `%subs::agent_tool_active_cache`, so one request never sees another's view.
- The cache holds compact rows only. Building it never decodes a compiled bundle
  for a current-shape setting.
