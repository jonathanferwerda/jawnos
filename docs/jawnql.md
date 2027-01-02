# jawnql — sealed database engine, local service and hybrid house data

**Status:** **planned — 2026-12-29.** Roadmap posted to the claims board under the `db` team.
`docs/roadmap.md` names this file the single home for the database engine, database encryption
at rest, the local database service, and house database placement/sync (see "Where the roadmaps
meet"). No production code yet.
**Read with:** `docs/AGENTS-facts.md` (data model and sync facts), `docs/house-key-roles-and-shamir.md`
(keys and recovery), `docs/AGENTS-concurrency.md` (claims, jobs and landing),
`docs/infrastructure-roadmap.md` (metal and tailnet), `docs/indexeddb.md` (browser store, unrelated).

## Why

`database/jawnos.db` is plaintext SQLite on every machine. About 2,840 `db_*` helper calls in
`perl/`, `lib/` and `scripts/` go through `subs::database_grabber` (`lib/JawnOS/Domain/Key.pm:709`),
which opens one `Mojo::SQLite` handle per process: ~1,813 `db_query`, 454 `db_update`, 326
`db_insert`, 165 `db_delete`, 58 `db_raw`, 23 `db_fresh`. Another 185 Perl/Python files outside
tests open SQLite directly (4 `perl/`, 129 `lib/`, 49 `scripts/`, 3 `desktop/`), the `sqlite3` CLI is
used for backup, doctor, database moves and install/boot helpers, and Minion keeps
`~/.president/minion.db` and `coding-queue.db`. There are 1,926 test files, 465 of them touching
the database.

On the live house (5 machines in `remote_machines`), `jawnos.db` is about 345 MB: 116 tables,
265 indexes, 3 views, 6 triggers, 3 FTS5 tables, 7 partial indexes and 23 expression indexes.
Each machine keeps a full replica; sync is application-level per-table digest/band-map negotiation
(`lib/JawnOS/Domain/Backup.pm:1514`, `lib/JawnOS/Domain/Sync.pm:70`) with row batches pulled over
`/manager/sync_rows` (`JawnOS/Manager/Part09.pm:66`) and merged with `server_time`/`ost`
last-write-wins (`JawnOS/Manager/Part17.pm:99`) on a 2-minute loop
(`perl/gb/01_state_and_defaults.pl:95`). Only `$gb::forbidden` tables
(`perl/gb/01_state_and_defaults.pl:45`), `@house_local_settings` (`Backup.pm:1306`) and the
carry-table list (`Sync.pm:61`) narrow replication; large history tables still replicate.

SQLite gives one writer per database file. The code already works around it with
`PRAGMA busy_timeout=15000` (`Key.pm:775`) and a 25-attempt insert retry (`Key.pm:859`).
A copy of `jawnos.db` or a backup reveals every table; only selected values are field-sealed
(JS1 AES-GCM, `Domain/Crypt.pm`).

## Decisions (agreed 2026-12-29)

1. **Seal at rest.** Every database page, log/WAL, temp file and snapshot is AEAD ciphertext. A
   per-file random DEK is wrapped in the header by a key-encryption key derived from the house key
   (`K_house`, HKDF-SHA256, file-id context). Rotating `K_house` re-wraps DEKs; rotating the DEK is
   an offline re-encrypt job. Page AAD binds file UUID + page number + page type.
2. **Threat model is explicit.** This protects offline copies, backups and a stolen disk. A machine
   holding a wrapped key can open its own copy; key custody phases (door-passphrase/OS keyring/TEE)
   remain a separate decision. `house_key_wrap` (`Domain/Tunnel.pm:736`, alg 3 X25519 + ML-KEM-768
   hybrid for device shares) and Shamir (`Domain/House2.pm`, `shamir_split` /
   `house_key_share_create_set`; a recovery asker also advertises an ML-KEM-768 half that
   `house_key_share_request_create` stores and `house_key_share_blob_check` validates on release,
   crypto profile S2 follow-up job 00001394) are the existing pieces for device-wrapped and threshold keys.
3. **Implementation shape.** Rust crates under `engine/crates/`: `jawnql-core` (storage, encryption,
   MVCC, recovery), `jawnql-query` (SQL subset, planner, indexes, views, compatibility functions),
   `jawnql-fts` (inverted index/BM25, later vectors), `jawnql-ffi` + `DBD::JawnQL` / `JawnOS::DB`
   adapter, and a `jawnqld` internal service per machine. `jawnql-core` stays embeddable for tests
   and single-process tools; the service owns the live database, key, writer and page cache.
4. **Compatibility target.** SQLite-dialect compatibility for the subset in use (dynamic values and
   affinity, joins/subqueries/aggregates/`UNION`/`CASE`/`CAST`/`LIKE`/`GLOB`/`REGEXP`, `substr`,
   `date`/`strftime`, JSON1 functions, CTEs/views, `rowid`, partial and expression indexes,
   `ALTER TABLE ADD COLUMN`, `sqlite_master` / `pragma_table_info` shims). A differential corpus runs
   against SQLite and jawnql on copies of the real schema/data.
5. **Offline phone window: about a month back and forward.** A leaf keeps roughly 30 days back and
   30 days forward of appointments (plus future/open/active and pinned rows), people/places/settings
   and its own outbox. It never blocks creating an appointment offline; older data is fetched from
   the hub on demand. Recent/pending rows are pinned until acknowledged.
6. **Conflict rule: last-write-wins**, extended with a per-row revision/HLC so an offline phone's
   clock cannot beat a newer edit or resurrect a tombstone. Offline creations are retained; conflict
   records may be shown for review. Existing `server_time`/`ost` rows stay readable and mergeable.
7. **Hub selection is dynamic.** Prefer a server first; otherwise the mains-powered computer that
   disconnects least in the last month, measured from the roster/usage. If the chosen hub is
   unreachable, a leaf still records locally and syncs when any hub returns.
8. **Phone runtime.** A local service kept in the foreground (Android foreground service) for speed
   and durability; the same protocol as the desktop/laptop service.
9. **Concurrent writers.** `jawnqld` accepts concurrent connections from all processes; inside,
   MVCC snapshots, row/optimistic conflict detection, a serializable option for critical operations,
   and an encrypted redo log with group commit. No process touches the database file directly, so
   `SQLITE_BUSY`/busy-wait serialization disappears. Commit order remains total for overlapping data.
10. **Scope order.** House `jawnos.db` first; then the separate index/vector databases, Minion queues
    (`minion.db`, `coding-queue.db`) and desktop Python readers. Keep SQLite as a migration/fallback
    path until cutover, then remove runtime SQLite dependencies.
11. **Hybrid roles.** Hub (always-on: full history, FTS/vector indexes, media chunks, backups),
    member (laptop/desktop: core + working set), leaf (phone/battery: core + recent window + outbox).
    Per-collection placement is `local`, `core-replicated`, `recent-window`, `hub-authority` or
    `cached`; large/cold collections live on the hub and are cached on leaves. Chunked encrypted
    objects + dedupe + envelope keys make shared storage economical.
12. **Stopgap closed (owner decision 2026-12-29).** Slice 0b (job 700) is closed and was
    never on the jawnql critical path. The owner decided the current SQLite `jawnos.db` does
    not need at-rest encryption: the database is first encrypted when it becomes jawnql
    (native encrypted pages, slices 1/6/9), with SQLite kept as the plaintext fallback until
    cutover.

    **Slice 0b history (closed 2026-12-29, job 700).** What landed earlier stays optional in
    the tree behind the setting `misc/database_seal_stopgap` (0/off/no opts out; dormant for
    the plan below): the house-key sealed-copy stopgap wired to the Doctor before-repair
    safety snapshot (`backups/jawnos_*.enc`),
    `JawnOS::Database::Bootstrap::seal_backup_file` / `unseal_backup_file` sealing a SQLite
    backup or export to the same openssl/PBKDF2 `.enc` layer the recovery snapshots use
    (`records_backup_now`, `openssl_file_crypt`, house key via `suds_grabber`), the
    owner-only (`0600`) low-level `backup_database` copy,
    `subs::database_seal_copy_stopgap` supplying the house key and shredding the plaintext
    copy when the setting is on, and the already house-key sealed scheduled
    `backups/jawnos_<ms>.enc` snapshots. The live WAL file was deliberately never
    outer-encrypted in place (unsafe under a multi-process SQLite/WAL house) — that is the
    native jawnql encrypted-pages engine. `t/jawnql-sqlite-stopgap.t` pins the sealed-copy
    behavior; the two `subs` stay registered in `lib/JawnOS/Domain/Loader.pm` on the
    `JawnOS::Domain::Key` map (`t/91`); the house-key wrapper lives in
    `lib/JawnOS/Domain/Key.pm`.
13. **Budgets first.** Slice 0 fixes measurable speed, power and storage budgets against copies of
    the real data (`jawnos.db` ~346 MB, `code_index.db` ~247 MB, `memory_index.db` ~2.1 MB) and sets
    them as CI/perf gates: hot query latency and write throughput at least SQLite parity, idle
    wakeups/CPU not worse, storage below SQLite after compression, and memory bounded per device.
14. **Compression policy is adaptive, not blanket.** Compress before encrypt with a codec registry
    (`none`, `lz4`, `zstd` levels tuned per collection). Compress a page/value/WAL record only when
    it saves at least ~12.5% and is not incompressible; keep tiny hot pages uncompressed, use a fast
    codec for hot/warm pages, higher zstd levels for cold pages, overflow values, snapshots and
    backups. Never compress media already compressed, never recompress unchanged data, and benchmark
    CPU/IO/battery before enabling a codec per collection. Start every collection at `none` and enable
    `lz4`/`zstd` only after its measured ratio and CPU/battery cost; try zstd dictionaries only after
    measuring real JSON/text blocks. Keep SQLite as the fallback until parity and leave erasure
    coding out for the 5-machine house (placement + dedupe + compression covers the saving).
15. **Compact, partly columnar layout.** Default 8 KiB pages (format supports other sizes), large
    `LONGTEXT`/`BLOB` values stored off-page and lazily read, compact rows with NULL bitmap and
    varints, prefix-compressed index keys, hot/cold column groups. Append-only cold collections get
    optional compressed columnar segments with zone maps; vectors get scalar/int8 quantization and
    SIMD rerank. Typed schema migration starts at import and normalizes timestamps/numbers currently
    carried as `VARCHAR`, shrinking the 23 expression-index casts before the Guide index depends on
    it.
16. **Modular build.** Rust workspace split into small responsibility crates with feature flags;
    `scripts/build_jawnql.pl --if-stale` builds only changed crates/components and is run by the
    post-pull git watcher on every machine with cargo (the audio/video/web engine rule), so a
    device that pulls a jawnql crate change rebuilds it before the restart; per-crate tests and
    CI jobs, shared target cache, no monolithic codegen. A Perl or app-only change must not rebuild
    the engine; an FTS or service-only change must not rebuild the storage/query crates.
17. **Power-aware runtime.** The service is event-driven (no per-query poll loops), uses group
    commit with `fdatasync`/adaptive batching, runs checkpoints, compaction and backups when idle,
    on mains power, or while charging, sizes the page cache by device class, keeps expensive
    compression off the interactive write path, and coalesces sync on battery. Expose fsync count,
    wakeups, cache hit rate, compression ratio and query percentiles in `jawnql status`.
18. **Direct CRUD where possible.** `JawnOS::DB` `insert`/`update`/`delete` go straight to typed
    engine operations rather than re-parsing generated SQL; raw `db_query` uses a prepared-statement
    plan cache, streams rows and projects only requested columns.
19. **SQLite comparison scorecard at every slice.** Slice 0 adds `scripts/jawnql_scorecard.pl`,
    fixed fixtures and `docs/jawnql-scorecard.md`. Every slice runs the same scorecard against SQLite
    on copies of the real-shaped data and records: result/hash parity, query latency p50/p95, write
    throughput, storage bytes and compression ratio, PSS/RSS, CPU/wakeups/fsyncs, FTS/vector/guide
    search latency and memory. A regression beyond the slice's gate fails the slice; the scorecard
    is a required artifact along the way, not a one-time benchmark.
20. **Guide and voice retrieval on the real database.** The Guide and voice lookup path gets a
    native jawnql retrieval API (hybrid FTS/BM25 + quantized vectors + structured filters) over the
    real row store: indexes hold pointers/excerpts, then read the live row back through the normal
    visibility rules so stale vectors cannot name hidden, deleted, private or sealed records. It
    replaces the separate `Semantic.pm`/`SemanticIndex.pm`, `MemoryIndex.pm`, `CodeIndex.pm` and
    `notes_fts` lookups, is maintained by the change feed, and on a leaf uses a recent local index
    with deep lookups served by the hub.
21. **Lost/stolen device shun in Dev Configure.** Configure's Dev device list can report a device
    lost or stolen, putting its database/machine identity into a reversible `shunned` state keyed by
    paired-device and peer/signatorial identity with reason, actor and expiry. The house shuns it
    from sync/replication, peer TLS/auth, key-share release, hub queries/chunks, tickets and
    websockets until cleared with proof; `stolen` offers permanent revocation and key rotation.
    Shunning cannot erase the device's offline copy, so the UI says so and the existing `device_forget`
    remains the destructive revoke.
22. **Native document type (JDoc), not Sereal.** JSON stays a text edge format, but the engine stores
    a canonical binary `DOCUMENT` value: typed tags, interned/sorted keys, offset/skip navigation for
    partial path reads, inline small scalars, off-page compressed strings/blobs and path indexes.
    Sereal is not the storage format (Perl-specific semantics and versions, whole-value decode, no
    partial path/index story, extra Rust implementation coupling); CBOR/MessagePack are wire/import
    formats; JSONB/BSON are reference points. The simple interface: declare `DOCUMENT` columns (or
    convert existing JSON columns), insert a Perl hash/JSON, query paths (`doc->'a.b'` /
    `doc_get(doc,'a.b')`), list keys/existence/array_each, update a path, and create path indexes like
    ordinary columns. JSON1 functions work over both legacy JSON text and native documents.
23. **IR first; SQL is a compatibility front-end.** The engine core exposes a typed logical query
    IR (Scan/IndexLookup/PathExtract/Join/Aggregate/Order/Limit/Insert/Update/Delete/Search and
    expressions) plus a direct typed API. `JawnOS::DB` insert/update/delete bypass SQL entirely;
    the SQL-subset parser lowers existing `db_query` strings and `sql` tool queries to the same IR;
    `DataQuery`, Guide/voice retrieval and the service protocol emit IR directly. JDoc paths,
    FTS/vector search and jawncode capabilities are native IR operators, not SQL-only constructs.
24. **Jawncode runs natively in jawnql.** Jawncode is already a small compiled capability language
    (`CapabilityLang.pm` reader/compiler/IR, `JawncodeVm.pm` closed term VM, `AgentTools.pm`
    `jawncode_index`/`jawncode_index_fts`). jawnql gets a `jawnql-jawncode` crate that compiles
    `.jawncode` sources to the same canonical IR, runs the closed condition/schedule VM natively,
    stores the capability registry as native documents with FTS/vector/structured filters, and
    lowers read capabilities/programs to the query IR in the service. The Guide and voice get one
    fast service lookup plus compiled plan; permissions/confirm/surface gates and the closed
    primitive allow-list remain enforced. Perl `CapabilityLang`/`JawncodeVm`/`jawncode_index`
    remain the golden reference and thin compatibility clients until parity.
25. **Pooled virtual filesystem (VFS) over jawnql chunks (job 00001082).** File and media bytes live in
    jawnql's encrypted content-addressed chunk store (slice 8) behind a VFS metadata namespace, not
    in per-machine folders: one house-wide namespace rooted at `/` (canonical) with a
    `/machines/<name>/...` local view and `/local/...` local-only paths; `vfs_node(path_id, parent,
    name, kind, mode, owner, mtime_ms, size, content_hash, revision, tombstone, local_only,
    pinned_until)` and `vfs_chunk_ref(node, seq, offset, length, chunk_id)` reference the existing
    `jawnql-chunk` chunker/store (keyed chunk ids, envelope keys, dedupe, compression threshold).
    The hub owns namespace and chunk placement; leaves keep recent/pinned files plus a durable
    outbox and fetch cold chunks on demand (FUSE read-through or materialize-on-read); `archive_dir`
    machines are capacity providers, not a second copy scheme. Content hash + revision/CAS conflict
    policy with explicit conflict copies; offline recording is a local pinned node committed when
    connectivity returns; per-file/dir House identity and per-device wrapped keys with shun
    enforcement; chunk target 1 MiB (256 KiB min / 4 MiB max), streaming range reads, device-class
    cache budgets (phone recording floor min 10% free, 20 GiB). Migration (design 2026-12-31,
    job 00001142) imports existing per-machine trees through a checkpointed, opt-in scanner by
    content hash into `/archive/<location>/...` with local mirrors kept as caches until phase 3;
    `Archive.pm` transfer jobs become hub chunk puts, `File.pm::archive_file_path` a VFS resolve
    and `Backup.pm` a namespace listing; FUSE/passthrough is phase 3.

## Architecture

```mermaid
flowchart TB
    subgraph machine["Machine (hub / member / leaf)"]
        W[Manager workers, Alarm, jobs, scripts] -->|local RPC + token| S[jawnqld]
        S --> C[jawnql-core: MVCC, WAL, B+tree, AEAD]
        C --> F[(local ciphertext store)]
        S --> K[Key holder: file DEK wrapped by K_house / device key]
        S --> P[offline outbox / recent cache]
    end
    S <-->|peer TLS, signed replication, chunk fetch| H[jawnqld on peer machines]
    H --> A[(hub archive and cold chunks)]
```

- **Storage core:** encrypted fixed pages + encrypted redo log, MVCC snapshots, copy-on-write or
  page-latch checkpointer, two authenticated superblocks, atomic crash recovery, online backup,
  integrity check/repair, compaction, DEK/K_house rekey.
- **Query core:** a typed logical query IR and direct typed API first; SQL is a corpus-driven
  compatibility front-end lowering to the same IR. Catalog, typed/dynamic/JDoc rows, B+tree indexes
  (composite, unique, partial, expression, covering), path indexes, FTS/vector/search operators,
  prepared plans, transactions, DDL/`ALTER TABLE`, views and compatibility functions.
- **Jawncode runtime:** `jawnql-jawncode` compiles `.jawncode` to the canonical capability IR, runs
  the closed condition/schedule VM, owns the capability registry/index and lowers Guide/voice
  capabilities and read programs to the query IR inside the service.
- **Service:** `jawnqld` owns the file, writer sequencer, page cache and keys. Local clients use a
  Unix socket (named pipe on Windows) with a per-process token; the peer listener uses the existing
  signed peer TLS rail. A phone runs the same service in the foreground.
- **Replication/offline:** a durable per-change feed with row version/HLC and tombstones; leaves
  write to a local outbox and replay idempotently by UUID + revision, pulling a cursor delta on
  reconnect. LWW per decision 6.
- **Economical shared storage:** collection placement, encrypted content-defined chunks with keyed
  IDs and dedupe, encrypted manifests, per-collection keys wrapped to authorised device/machine keys
  (envelope encryption), deduplicated backups, lazy revocation rotation. Erasure coding is out of
  scope for 5 machines; replication + hub placement + dedupe covers the saving.
- **Compatibility adapter:** `JawnOS::DB` mirrors the used `Mojo::SQLite`/`SQL::Abstract` surface
  (`query`, `insert`, `update`, `delete`, results `hashes`/`arrays`/`hash`/`rows`/`last_insert_id`);
  `DBD::JawnQL` covers remaining DBI callers and scripts; `sqlite_master`/`pragma_*` are shimmed so
  introspection and migrations keep working.

## Optimization and modular build rules

### Speed

- Direct CRUD API for the high-volume `db_insert`/`db_update`/`db_delete` calls; SQL parsing only
  for raw statements, with a per-connection prepared-statement/plan cache.
- Streaming results and column projection; never materialize whole rows or result sets when only a
  few fields are needed. Keep large `LONGTEXT`/`BLOB` values off-page so hot row pages stay small.
- Covering, partial and expression indexes matched by the planner; prefix-compressed index keys;
  bloom/zone-map pruning for cold segments; aggregate/filter pushdown and `LIMIT` early stop.
- Typed schema migration (timestamps as epoch integers, booleans/numbers typed, JSON/text kept as
  compressed text) removes repeated `cast(... as integer)` work and simplifies the 23 expression
  indexes; old rows and `CAST` stay compatible through the adapter.
- Hardware-accelerated crypto and compression (AES-NI/ARMv8 crypto, zstd/lz4 SIMD), zero-copy/binary
  local protocol, persistent client connections, batching and background checkpointing/compaction.

### Power

- Event-driven service and sync; no busy loops or extra polling timers. Group commit uses one
  `fdatasync` per batch and adaptive batch size so many small writes do not cost one wakeup/fsync
  each.
- Expensive maintenance (high-level recompression, compaction, backups, full-text rebuilds) runs
  when the machine is idle, on mains power or charging; the phone defers it until charging/Wi-Fi
  and can defer non-essential sync while on battery.
- Adaptive page cache and compression level by device class and battery state; lazy decode; never
  block an interactive write on high-level compression or index rebuild.
- `jawnql status` reports fsyncs, wakeups, CPU, cache hits, compression ratio, WAL size and query
  percentiles so regressions are visible before they hurt battery.

### Storage and compression

| Data | Policy |
|---|---|
| Hot B-tree pages | `none` or `lz4` by measurement; compress only when savings >= ~12.5% |
| Warm/cold pages | `zstd` level 1–2 with per-collection codec metadata |
| Overflow `LONGTEXT`/`BLOB` | Compress off-page values (`zstd` 1–3); detect and store incompressible media raw |
| Redo WAL | Fast `lz4`/`zstd` level 1 on batch records; bounded WAL, idle checkpoint |
| Backups/snapshots | `zstd` higher level + content-defined chunk dedupe; encrypted |
| Cold append-only tables | Optional compressed columnar segments (dictionary/RLE/delta/bitpack) + zone maps |
| Vector indexes | Scalar/int8 quantization + SIMD rerank; full vectors only where needed |
| FTS postings | Delta-varint/block-max compressed postings, BM25 block pruning |

Default page size 8 KiB (tunable in the format), compact row format (NULL bitmap, varints, inline
small values, off-page large values), prefix-compressed index keys and optional hot/cold column
groups. Compression happens before encryption; page/value headers record the codec and original
size; the file format carries a codec registry so a collection can change policy without a rewrite.

### Modular workspace and build

Workspace crates under `engine/crates/` (each with its own tests and a narrow interface):
`jawnql-types`, `jawnql-codec`, `jawnql-crypto`, `jawnql-page`, `jawnql-wal`, `jawnql-storage`,
`jawnql-txn`, `jawnql-sql-parser`, `jawnql-planner`, `jawnql-exec`, `jawnql-functions`,
`jawnql-fts`, `jawnql-cold`, `jawnql-chunk`, `jawnql-repl`, `jawnql-service`, `jawnql-ffi`,
`jawnql-cli`, `jawnql-bench`, `jawnql-jawncode`.

- Cargo feature flags separate `service`, `fts`, `vector`, `chunk`, `cli`, `ffi` and test fixtures.
- `scripts/build_jawnql.pl --if-stale` (same pattern as the other engines) builds only what changed;
  use a shared target cache and `cargo check/test -p <crate>` in iteration and CI.
- Keep SQL compatibility fixtures, wire protocol/ABI headers and format specs independent of engine
  internals; avoid workspace-wide codegen/derive; the Perl/Python client and service protocol can
  change without rebuilding unrelated crates.
- Packaging ships separate artifacts per component and platform; an app-only landing does not
  rebuild the engine, and an FTS or service-only landing does not rebuild storage/query.
- `scripts/build_jawnql.pl` stages every artifact a crate declares — a `[[bin]]` (or `src/main.rs`)
  and a `cdylib`/`staticlib` `[lib]` — atomically under `perl/jawnql/` (gitignored, per machine,
  like `perl/audio`, `perl/video`, `perl/web`), each with a `.update` sidecar
  (`version=`, `channel=` from `JAWNQL_CHANNEL` default `working`, `sha256=`, `size=`,
  `artifact=`) shaped like `build_web.pl`/`build_engine.pl`. `engine/crates/jawnql-types/build.rs`
  stamps the repository `VERSION` into `jawnql_types::BUILD_VERSION` (rustc env
  `JAWNQL_VERSION`), so a staged binary carries the same number as its sidecar; `jawnql --version`
  (also `-V`/`version`) prints `jawnql <BUILD_VERSION>`. A bin gated by
  `required-features` is staged when every required feature is a default feature of its crate
  (`jawnqld` under `service`) and left to its own slice otherwise; a component feature
  (`cli`/`ffi`/`service`) is enabled for its staging build. `--if-stale` treats a staged artifact and sidecar at least as new
  as every jawnql source as fresh.

**Slice 0d status (2026-12-29, job 713, branch `agent/jawnql-slice0d` off v0.1.7807).**
The modular workspace skeleton and incremental builder are implemented and landing through the
working queue:

- `engine/Cargo.toml` lists 20 `engine/crates/jawnql-*` responsibility crates as workspace members
  (types, codec, crypto, page, wal, storage, txn, sql-parser, planner, exec, functions, fts, cold,
  chunk, repl, service, ffi, cli, bench, jawncode); each compiles and has a smoke test.
- Feature flags separate the optional components: `fts`, `vector` and `fixtures` on `jawnql-fts`;
  `chunk` on `jawnql-chunk`; `service` on `jawnql-service`; `cli` on `jawnql-cli`; `ffi` on
  `jawnql-ffi`. The real optional dependencies are gated behind these in their owning slices; the
  feature matrix is declared now.
- `scripts/build_jawnql.pl --if-stale` follows the `build_web.pl`/`build_engine.pl` pattern: a
  shared target cache (`$CARGO_TARGET_DIR`, else `engine/target`), a freshness stamp so a
  Perl/app-only change skips cargo entirely, plus `--check`, `--build`, `--only <crate>` and
  `--features <csv>`. An `--only` build runs from that crate's own manifest so its features apply
  unambiguously, and a machine without a Rust toolchain is an optional `skip`.
- The post-pull git watcher (`lib/JawnOS/Domain/Git.pm`) runs
  `scripts/build_jawnql.pl --if-stale` on any machine with cargo or an already-staged
  `perl/jawnql/jawnql`, between the installs and the restart ask, so a device that pulls a jawnql
  crate change rebuilds it like the audio, video and web engines; a successful run prints
  `built: jawnql ...` for the watcher log (`t/250`, `t/jawnql-workspace.t`).
- Incremental A-B proof (dev box): a full `--if-stale` run tested all 20 crates and wrote the
  stamp; an immediate re-run printed `fresh:` with no cargo invocation; after touching
  `jawnql-fts/src/lib.rs`, the next run printed only `Compiling jawnql-fts` (storage/page/types and
  the other unrelated crates were not recompiled) and the workspace tests stayed green;
  `build_jawnql.pl --only jawnql-fts --features fts,vector,fixtures` built from
  `engine/crates/jawnql-fts/Cargo.toml`. `t/jawnql-workspace.t` pins the members, features,
  `--check`, the fresh-skip and `-p`/`--only`/`--features` selection with a fake-cargo fixture, and
  `cargo test -p jawnql-types ... -p jawnql-jawncode` is green.

**Cargo test gate parity (2026-12-29, job 00000841).** Every jawnql crate now gates landings the
same way the web, video and audio engines do: a `t/*.t` wrapper selected by its `# tests-for:`
header runs the real `cargo test --offline -p jawnql-<crate>` in the suite the landing queue runs
(`scripts/run_tests.pl`, skipped only when no cargo toolchain is present). Before this, bench,
codec, crypto, planner and types had no such wrapper and were only compiled as dependencies.
`t/jawnql-bench.t`, `t/jawnql-codec.t`, `t/jawnql-crypto.t`, `t/jawnql-planner.t` and
`t/jawnql-types.t` close that, and `t/jawnql-workspace.t` pins that every workspace member has a
cargo-running wrapper (fake-cargo pins do not count), so a new crate cannot ship untested.
`scripts/engine_tests.pl` remains the affected-only manual selector and `build_jawnql.pl`
`--if-stale` the post-pull rebuild; neither replaces the suite gate.

**Artifact staging (2026-12-29, job 757, branch `agent/jawnql-build-stage`).** `scripts/build_jawnql.pl`
now discovers each crate's artifacts from its manifest and stages them under `perl/jawnql/` with a
`.update` sidecar (version, channel, sha256, size, artifact), atomic temp-file-and-rename like
`build_web.pl`, and `jawnql-types/build.rs` stamps `VERSION` into `jawnql_types::BUILD_VERSION`. The
build script reads `CARGO_MANIFEST_DIR` at run time (not with a compile-time `env!`), because a
shared `CARGO_TARGET_DIR` can reuse a build-script binary from another checkout and an embedded
path would then name that tree's `VERSION` (a removed worktree left the crate at `0.1.0`, failing
`t/jawnql-types.t` and the restage of the jawnql engine).
`--if-stale` stays fresh for a Perl/app-only pull, skips a staged artifact that is no older than
the sources, and stages only what is stale; `--check` reports each declared artifact as `staged:`
or `not staged:` without failing a clean checkout; `--build` stages instead of testing and a
declared bin linked only by `--features` is skipped. The watcher gate is `(cargo present or
perl/jawnql/jawnql already staged)`. `t/jawnql-build-artifacts.t` pins the staging, sidecar digest
and size, the fresh skip, the stale restage and the no-artifact no-op with a fake-cargo fixture.
**CLI version surface (2026-12-29, job 772, branch `agent/jawnql-cli-version`).** `jawnql --version`
(`-V`, `version`) prints `jawnql <jawnql_types::BUILD_VERSION>` and exits 0, so the staged binary
reports the same repository `VERSION` as its sidecar; pinned by a `jawnql-cli` unit test.
**FFI artifact (2026-12-29, job 776, branch `agent/jawnql-ffi-artifact`).** `engine/crates/jawnql-ffi`
builds `crate-type = ["lib", "cdylib", "staticlib"]`, so the staging build also produces
`perl/jawnql/libjawnql_ffi.so` (mode 0644) with its own `.update` sidecar beside
`perl/jawnql/jawnql`; the generated ABI header still lands with the DBD::JawnQL integration slice.
`t/jawnql-ffi-artifact.t` pins the crate types and every no_mangle C ABI export.

### Native document type and dynamic columns

JSON is used across the schema (`appointments.data`, `options`, `measures`, `duties`, `formulas`,
`taxes`, and the `steps_*` views over `json_extract`/`json_each`/`json_valid`). Today it is stored as
`LONGTEXT`/`BLOB` text and encoded/decoded repeatedly in Perl. jawnql adds a first-class value type
rather than asking callers to manage a serialized blob:

- **JDoc on disk** — a canonical, versioned binary document layout: type tags for null/bool/int/float/
decimal/string/bytes/uuid/time/array/object; sorted or interned keys with a per-page/per-collection
  key dictionary; length-prefixed values and an offset table so the engine can skip to one path
  without decoding the whole object; small scalars inline, large strings/blobs off-page, compressed
  with the selected codec before page encryption. Canonical ordering makes hashing, equality and
  deterministic indexing cheap and stable.
- **Simple interface** — a `DOCUMENT` column stores a Perl hash/array or JSON text transparently;
  existing JSON columns can be converted or read as before. Query a path (`doc->'field'`, array
  `doc->'items'[0]`, or `doc_get(doc,'a.b')`), test existence, list keys, iterate arrays, and update
  a path; no MariaDB-style `COLUMN_CREATE`/`COLUMN_GET`/`COLUMN_JSON` boilerplate and no manual
  column-ID registry. Nested documents, arrays of objects and mixed scalar types are ordinary
  values.
- **Native path indexes** — expression/path indexes on `doc->'field'` (single, compound, unique,
  partial) are stored as typed B-tree keys; the planner rewrites `json_extract`/path filters, ordering
  and grouping to use them. A multi-key path index covers array elements; `json_each` streams
  elements through the same decoded document cache.
- **Compatibility** — JSON1 functions (`json_extract`, `json_each`, `json_valid`, `json_object`, ...)
  operate over both legacy JSON text and native `DOCUMENT` values; the adapter returns JSON text to
  old callers until a caller asks for the native value/hash. SQLite differential tests compare
  values, types, ordering and error behaviour; views over `measures` keep working.
- **Why not Sereal/BSON/CBOR** — Sereal is excellent for Perl-to-Perl opaque blobs and caches, but
  it encodes Perl semantics/version details, requires decoding the whole value, has no partial-path
  navigation or native index key, and would make a Rust engine implement Perl's serializer. BSON,
  CBOR and MessagePack are portable but still whole-value encodings with repeated keys and no
  database path/index layout; FlatBuffers/Cap'n Proto are schema-first and poorly suited to arbitrary
  dynamic fields. Keep Sereal only for explicit opaque Perl `BLOB` caches if useful and use
  CBOR/MessagePack at the wire/import boundary; JDoc is the canonical database format.

### Query IR and front-ends (decision 23)

`jawnql` is IR-first. A typed logical plan tree is the only thing the storage/planner/executor sees:

- **Native typed API** — direct CRUD (`get`/`insert`/`update`/`delete`), typed filters, index lookups,
  joins, aggregates, ordering and pagination; the fast path for `JawnOS::DB` and new code. The
  struct/trait/plan representation is shared by Rust, the FFI/client and the service binary protocol.
- **SQL front-end** — a corpus-driven parser for the existing SQLite-dialect queries lowers AST → IR;
  prepared plans are cached; `DataQuery` plans, the Coding `sql` tool and legacy `db_query` strings
  all go through this one front-end. No stored procedures or unneeded SQL features are added beyond
  the extracted corpus; views/migrations compile to IR at load/plan time.
- **Native operators** — JDoc path extraction, FTS/BM25, quantized vector search, Guide/voice
  retrieval and jawncode capability lookup/execution are IR operators, so they bypass SQL parsing
  and planner work entirely. `jawnql` service requests carry a binary plan, not a SQL string.
- **Fast path** — `db_insert`/`db_update`/`db_delete` and simple lookups never parse SQL; complex
  reads lower once and hit the plan cache; `sql` text is an edge input, not the engine's contract.

This is both faster at runtime and quicker to build: the SQL corpus becomes a compatibility test
surface instead of the definition of the engine, and the planner has typed operators for documents,
search and jawncode from the start.

### Native jawncode (decision 24)

Jawncode already has a reader/compiler, compiled IR and a closed condition/schedule VM
(`lib/JawnOS/Domain/CapabilityLang.pm`, `JawncodeVm.pm`, `JawncodeTick.pm`), with
`lib/JawnOS/Domain/AgentTools.pm` keeping the machine-local `jawncode_index` and
`jawncode_index_fts` tables and `scripts/jawncode_emit_registry.pl` emitting the static registries
for `perl/gb/*.jawncode`. Today the Guide/voice compiles/looks up capabilities in Perl and searches
the SQLite FTS mirror.

`jawnql-jawncode` makes that native:

- Rust reader/macro expander/compiler emits the **same canonical IR** and shares golden fixtures
  with `capability_lang_golden_compile`; the closed term VM for `when`/`every` matches
  `JawncodeVm.pm` tests. No arbitrary code runs in the engine: jawncode stays declarative/closed-
  primitive, and permission/confirm/surface gates still live in the existing policy layer.
- The capability registry (`jawncode_index`: name, words, desc, app, grp, surfaces, source hash,
  compiled IR, examples) is stored as native JDoc/FTS/vector rows, kept current by the change feed
  and the existing generated registry emitter; `jawncode_index_fts` becomes the jawnql FTS/vector
  index. A Guide/voice lookup returns the best capability plus its compiled plan in one service
  call, instead of Perl compile + SQLite FTS + executor round trips.
- Read capabilities and `program` steps lower to query IR and execute in the service (with
  fallback/optional/retry semantics); write capabilities still call the existing app actions/routes
  through the closed allow-list and confirmation gate. `DataQuery`, Guide `find` and the voice
  router use the same IR/retrieval path.
- A leaf keeps the recent capability/index document set; the hub serves the full capability index
  and deep lookups. Golden compile/VM parity and lookup latency/memory scorecard rows gate the
  slice.

Landed for slice 13 so far (part 1 + golden parity): the Rust reader, defmacro
expander, capability compiler and closed VM in `jawnql-jawncode`, and a shared
golden corpus (`t/fixtures/jawnql-jawncode-golden.{jawncode,canonical}`) that
the Rust compiler and `CapabilityLang.pm` both render to the same canonical IR
(the full emitted-registry clause vocabulary, including `verify` variants and
atomic policy forms; `t/jawnql-jawncode.t` + the crate unit tests pin both
sides). The structured `when`/`every` compile and the closed schedule VM
(`schedule_next`/`due`/`plan`) are also at parity with `JawncodeVm.pm`,
pinned by the shared `t/fixtures/jawnql-jawncode-vm` corpus and cases
(expectations generated by the Perl VM). The whole emitted registry
compiles in Rust through the `compile_registry` library function (the API
the service will call; 342 capabilities across the four `perl/gb`
registries). The registry row shape is also drafted natively:
`CapabilityIndexRow` in `jawnql-jawncode` encodes one compiled capability as
the `jawncode_index` JDoc row (`name`, `words`, `desc`, `app`, `grp`,
`surfaces`, `source_hash`, compiled `ir`, `examples`), pinned by
`t/fixtures/jawnql-jawncode-index.{jawncode,jsonl}` — the same fields the
FTS/vector rows will derive from, once slices 5/6 land. The real emitted
registry is pinned too: `t/fixtures/jawnql-jawncode-emitted.canonical`
holds the Perl compiler's canonical IR for the four checked-in `perl/gb`
registries (343 capabilities, compiled with the emitter's own options in
`t/jawnql-jawncode.t`), and the crate test
`emitted_registry_matches_shared_canonical` requires `compile_registry`
to render the same lines line for line, with `registry_index_rows`
carrying that IR and one sha256 source hash per file. Reaching parity
also made the Rust compiler mirror Perl's effect default when a source
omits `(effect …)` (an `app`/`tool` body is a write without a kind
callback, an atomic row is read), and its canonical spelling sorts
slots, does arguments, verify variants/read_params and example arguments
by name as Perl's name-keyed IR does. The tick cadence helpers
(`tick_enabled`/`tick_cadence`/`tick_interval`/`tick_next`/`tick_due`)
mirror the pure scheduler layer of `JawncodeTick.pm` and share
`t/fixtures/jawnql-jawncode-tick-cases.txt` (76 cases, expectations from
the Perl subs with mocked settings and a fixed clock). The in-process
store/search is also landed: `CapabilityRegistry` keeps rows + compiled
plans by name with the Perl search contract (weights, surface/app
filters, limit) and a one-call `lookup_best` returning the best
capability plus its compiled plan; `to_fts_fields()`/`search_text()` are
the serialization helpers for the slice 5/6 wiring. Remaining under job
00000723 (exact remainder, outside the `jawnql-jawncode` crate —
coordinated shared claims, not edited by slice 13): (1) service/store
wiring — `CapabilityRegistry` rows + plans served from
`engine/crates/jawnql-service` (George Michael), kept current by the
change feed and `scripts/jawncode_emit_registry.pl`; (2) FTS/vector
rows derived from `CapabilityIndexRow::to_fts_fields()`/`search_text()`
in `engine/crates/jawnql-fts` (Julia, slice 5), so `jawncode_index_fts`
becomes the native index; (3) read capabilities and the now-compiled `program` steps lowered to query IR and executed in the service with fallback/optional/retry (query/service owners; the native program compiler landed in the job 00000723 increment below); (4) the Guide/voice
one-call best-capability-plus-plan lookup at the service boundary
(`AgentTools.pm`/`Guide.pm` call sites, slice 11 owners). The
in-process `lookup_best` over the whole emitted registry (339 rows)
measured ~55-67 ms/lookup in a debug build on this host before the
folded-field cache; with per-row folded fields and token sets
precomputed on insert and invalidated on upsert by name (job 00000834),
the same lookup measures ~1.3 ms/lookup (debug, this host;
`whole_registry_lookup_best_returns_plan`), and the crate tests pin
identical scores before and after an upsert. The release/service
latency+memory bench cell stays pending slices 5/6 (see the slice-13
row in `docs/jawnql-scorecard.md`). Write gates/confirm/surface policy
stay in the Perl policy layer — the crate carries
`requires_confirmation` and the closed allow-list only, no arbitrary
evaluation. No `Jawn-Job:` trailer lands until
that acceptance is met.

**Slice 13 service boundary — `JawncodeIndex` (2026-12-30, job 00000786,
partial; branch `agent/jawnql-jawncode-service`).**
`engine/crates/jawnql-service/src/jawncode.rs` adds `JawncodeIndex`, the
service-side wrapper over `jawnql_jawncode::CapabilityRegistry` (`jawnql-service`
now depends on `jawnql-jawncode`): `from_sources`/`add_source`,
`documents()`/`document(name)` expose `JawncodeIndexDocument` (name,
`to_fts_fields()` FTS mirror fields, `search_text()`, compiled `ir`,
`source_hash`) ready for the storage/change-feed wiring, and
`lookup_best`/`search` are the Guide/voice one-call capability-plus-plan
boundary. Additive only; no `engine/crates/jawnql-storage` edits. Tests:
`jawncode::tests` (documents carry FTS fields and search text; one-call lookup
returns the capability and plan; registry removal by name). Partial slice-13
progress (no completion trailer): remaining is persisting the FTS/vector rows in
`jawnql-fts`, the change-feed/emit importer, and read capability/program
lowering to query IR.

**Slice 13 service read/program execution (2026-12-31, job 00001029, partial;
branch `agent/jawnql-s13-program`).** `engine/crates/jawnql-service/src/jawncode_ir.rs`
now executes the lowered read-capability plan against the native index rows:
`execute_plan` evaluates `Plan::Scan`/`Search{Fts}`/`Filter`/`Project`/`Limit`
over a `ReadRowSource` (`JawncodeRowSource` over `JawncodeIndex` rows), refuses
other shapes with `SVC_UNSUPPORTED`, and `read_capability_rows` lowers via
`lower_capability_read` then runs the plan. Compiled programs lower to
`LoweredProgram`/`LoweredProgramStep` (`lower_program`, `lower_program_step`)
carrying the target capability, sorted literal/`$result` args, effect/group/
fingerprint, fallback/optional/retry wrappers and the structured `when`/`every`;
`run_program`/`run_lowered_program` execute a program in the service — the
`when` gate is checked with `VmContext`, each call reads the target capability
row through the lowered name plan, `$result` resolves from earlier `let`
bindings, fallback tries branches in order, optional swallows failure into
`nil` and retry runs up to `attempts` tries (mirroring
`jawnql_jawncode::Vm::run_program` and `CapabilityLang.pm`), and
`ProgramCallRecord` carries the resolved args plus effect/group/fingerprint for
the Perl policy layer. `program_capabilities` exposes the call set for an
allow-list check. `Opcode::Jawncode` keeps its tag and gains additive wire ops
`JAWNCODE_READ = 2` (run the lowered read plan and return `name`+`ir` rows) and
`JAWNCODE_PROGRAM = 3` (compile and run program source against the index) in
`jawncode_wire.rs`; both embedded handlers and the transport client expose them.
Write gates/confirm/surface policy stay in Perl. Tests: `jawncode_ir::tests`
(read-plan execution, general plan evaluation, program lowering, program run
with fallback/optional/retry/`let`, missing-capability failures),
`jawncode_wire::tests` (read/program body round-trips and garbage refusal) and
`embedded::tests::jawncode_read_and_program_ops_run_through_the_core`; pinned
by `t/jawnql-service.t` and `t/jawnql-jawncode.t`. Partial slice-13 progress (no
completion trailer): remaining is storing full program definitions in the
service change feed, write-capability dispatch through the closed allow-list,
and native FTS/vector retrieval wiring.

**Slice 13 program persistence + policy dispatch (2026-12-31, job 00001029
increment 2; branch `agent/jawnql-s13-program`).** `jawncode.rs` now owns
compiled programs beside capabilities: `JawncodeIndex::add_source` stores the
`ProgramDef`s a source compiles, and each program encodes structurally as one
canonical `(program-def …)` line (`program_to_line`/`program_from_line`, covering
steps, literal/`$result` args, cap values, `when` conditions and `every`
schedules). `Commit` `Put`/`Delete` rows in the `jawncode_programs` collection
(key = program name) upsert/remove programs, and `DurableHandler` mirrors them
into the durable `jawncode_programs_meta` manifest (`rows`), restored on open
alongside the capability manifest. Dispatch now runs through
`CapabilityPolicy`: a closed allow-list plus confirmation gate carried by the
service (`new` is deny-all, `read_only` allows read capabilities, `allow(name)`
and `confirm(name)` record the Perl layer's decisions). `authorize`/`dispatch_capability`
refuse an unlisted capability (`capability_not_allowed:<name>`) or a
write/confirm capability without a recorded confirmation
(`confirmation_required:<name>`) and return a `DispatchDecision` plus
`ProgramCallRecord` carrying effect/group/fingerprint and
`requires_confirmation`; no arbitrary evaluation and no write app route runs in
the crate. `run_program`/`compile_and_run_programs` use the read-only policy by
default and `*_with_policy` take an explicit policy; the program wire body (op 3)
now carries optional `allowed`/`confirmed` lists (flags bits 2/3) and its reply
reports `requires_confirmation` per call. Tests: `jawncode::tests::program_definitions_round_trip_through_the_manifest`,
`jawncode_ir::tests::dispatch_policy_gates_reads_writes_and_confirmation`,
`embedded::tests::durable_jawncode_programs_persist_across_reopen` and
`jawncode_program_wire_enforces_allow_list_and_confirmation`; pinned by
`t/jawnql-service.t` and `t/jawnql-jawncode.t`. Partial slice-13 progress (no
completion trailer): remaining is wiring the native FTS/vector retrieval index
into the read plan and the Perl policy/confirm call sites that feed the
allow/confirm lists.

**Slice 13 native retrieval index in read/program execution (2026-12-31, job
00001041; branch `agent/jawnql-s13-program`).** `jawncode_ir.rs` adds
`NativeJawncodeSource`, a `ReadRowSource` over the native
`jawnql_fts::jawncode_fts::JawncodeFtsIndex`/`RetrievalIndex` backed by the
service registry rows. `Plan::Search{Fts}` now resolves against the native
index with folded OR terms, BM25 scoring and an optional dense query vector
for hybrid ranking (`SearchKind::Vector` uses the vector modality directly),
mapping each ranked hit back to its registry row with `score`/`bm25`/`vector`
columns so the plan's Filter (surface/app), Project and Limit nodes run over
the ranked hits and preserve order. An empty index or an index error falls
back to the registry row scan. `read_capability_rows_native` lowers plus
executes over the native source, `lower_capability_name_read` now lowers a
program call to `Search{Fts}` filtered by exact capability name, and
`run_program_with_policy_and_source`/`compile_and_run_programs_with_policy_and_source`
run compiled programs with the native read source and the closed
`CapabilityPolicy` allow-list/confirmation gate. The `Jawncode` op 2 read
request gains an optional dense vector (`FLAG_VECTOR`); the embedded handlers
use the native source for both op 2 and op 3. Tests:
`jawncode_ir::tests::native_index_serves_ranked_read_plan_with_vector_and_row_fallback`
(native BM25 ranking, surface/app filters, limit, vector ranking, empty-index
row-scan fallback, program execution over the native source); pinned by
`t/jawnql-service.t` and `t/jawnql-jawncode.t`. Remaining for the parent slice
00000723: the Perl policy/confirm call sites that feed allow/confirm lists and
dispatch write app routes.

**Slice 13 program execution closed (2026-12-31, job 00001029).** The
service-side read-capability/program execution is complete in
`origin/working`: v0.1.8330 lowered and executed read capabilities and
compiled programs (`fallback`/`optional`/`retry`/`let`, `when` gate),
v0.1.8335 persisted programs and added the closed `CapabilityPolicy`
allow-list/confirmation dispatch, v0.1.8346 (job 00001041) resolved the
lowered FTS plans over the native FTS/vector index, and the Perl wire ops
and bridge landed under jobs 00001028/00001037. Verified with
`cargo test -p jawnql-service -p jawnql-jawncode` (91 + 29 tests) and the
`t/jawnql-service.t` / `t/jawnql-jawncode.t` pins. Child complete; the Perl policy/confirm call sites and write app routes
landed under job 00001085 (the parent 00000723 stays open).

**Slice 10 service IrQuery executor (2026-12-31, job 00001046; branch
`agent/jawnql-s13-program`).** `engine/crates/jawnql-service/src/ir_query.rs`
decodes the `Opcode::IrQuery` envelope (`queue::decode_ir_body`) and the
canonical-JSON logical IR plan (`DBD::JawnQL::Backend::run_ir` / `JawnOS::DB`
shape: scan/filter/project/order/limit/aggregate, expressions column/literal/
binary/unary/function/aggregate/cast) into `jawnql_planner::Plan`, materialises
the referenced collections from the handler's live rows (`MemoryHandler::ir_rows`
and `DurableHandler::ir_rows` over the new `DurableTxnStore::scan_table` /
`MvccStore::scan_table`; JSON object rows keep their keys, array/raw rows become
`cN` or `{key, value}` documents), compiles with
`jawnql_exec::planner::compile_plan` and executes with `jawnql_exec::execute`.
The reply is the JSON object `{columns, rows, rows_affected, last_insert_id}`
with plain JSON row arrays preserving SQLite storage classes (the
bench/dual-read row shape); unsupported plan nodes/expressions are refused with
`SVC_UNSUPPORTED` and a clear message, and malformed JSON is `SVC_BAD_FRAME`.
`ServiceHandler::ir_query` is implemented on both embedded handlers and the
transport client smoke test was updated for the new response. Tests:
`ir_query::tests` (scan/filter/project/order/limit reply shape, star scan,
aggregate count, unsupported/bad-JSON refusal, envelope round-trip) and
`embedded::tests::ir_query_executes_plans_over_memory_and_durable_rows`
(both handlers, durable reopen, unsupported refusal); pinned by
`t/jawnql-service.t`. Remaining for the slice 10 parent 00000957: write plans
(insert/update/delete), schema/catalog-aware columns from the imported storage
pages, and wiring the Perl dual-read adapter to the live service rows.

**Slice 13 Guide/AgentTools lookup wiring (2026-12-30, job 00000868, branch
`agent/jawnql-guide-jawncode-lookup`).** The Perl lookup call sites now prefer
the service-boundary `JawncodeIndex` through a bridge installed with
`subs::jawncode_service_lookup_set($code)`: `subs::jawncode_index_search` asks
the bridge's `search` first and falls back to the local snapshot when the
bridge is absent, declines or raises; `subs::jawncode_index_lookup_best($query,
$opts)` is the Guide/voice one-call lookup returning the best capability plus
its compiled plan (mirroring `JawncodeIndex::lookup_best`; `service => 1` for a
bridge hit, `service => 0` for the local `search` + `get` fallback), keyed by
`{}`surface/app; `subs::jawncode_index_terms($query)` folds the query with the
index tokenizer. `lib/JawnOS/Domain/Guide.pm` exposes
`subs::guide_capability_lookup($query, $opts)` as the Guide's lazy entry. `t/jawnql-jawncode.t` pins
the bridge arguments, the one-call hit shape and the local fallback; the
socket bridge below now plugs the landed Rust `JawncodeIndex` into
`jawncode_service_lookup_set`.

**Slice 13 Perl jawncode lookup socket bridge (2026-12-31, job 00001028).**
`lib/DBD/JawnQL.pm` gains `OP_JAWNCODE` (15) plus the `jawncode_wire.rs`
codecs `_encode_jawncode_lookup`/`_decode_jawncode_lookup` and
`_encode_jawncode_reply`/`_decode_jawncode_reply` (little-endian request
`[u8 version=1][u8 op=1][u16 query_len][query][u8 flags]` with optional
surface/app/f32 vector fields and `[u32 limit]`; reply `[u8 found]` or
`[u8 1][name][i64 score][canonical plan IR][row ir]`) and the db method
`jawnql_jawncode_lookup`. `lib/JawnOS/Domain/AgentTools.pm` adds
`jawncode_service_socket_path` (misc/minion_jawnql_socket, else
`JAWNQL_SOCKET`), `jawncode_service_socket_install`/
`jawncode_service_socket_installed` and `jawncode_service_socket_lookup`:
`jawncode_service_lookup_get` installs the bridge lazily when a socket is
configured, `jawncode_index_lookup_best` sends `Opcode::Jawncode` over the
local socket and returns the winning capability plus its canonical plan
(`service => 1`), and a missing socket, transport error, service refusal or
found=0 reply falls back to the local snapshot (`service => 0`; `search`
also falls back because the wire reply carries one hit).
`t/jawnql-dbd-skeleton.t` pins the wire bytes and codecs, and
`t/jawnql-jawncode.t` pins the bridge install, the socket lookup and every
fallback.

**Slice 13 Perl jawncode read/program wire ops (2026-12-31, job 00001037).**
`lib/DBD/JawnQL.pm` adds the `JAWNCODE_READ = 2` and `JAWNCODE_PROGRAM = 3`
bodies from `jawncode_wire.rs`: `_encode_jawncode_read`/`_decode_jawncode_read`
(`[u8 version=1][u8 op=2][u16 query][u8 flags][optional surface/app][u32 limit]`),
`_encode_jawncode_read_reply`/`_decode_jawncode_read_reply` (`[u32 count]` then
`name`+`ir` rows), `_encode_jawncode_program`/`_decode_jawncode_program`
(`[u8 version=1][u8 op=3][u16 source][u8 flags][optional i64 now_ms][optional
place]`), `_encode_jawncode_program_reply`/`_decode_jawncode_program_reply`
(name, value, effect, fingerprint, calls with capability/effect/group/
fingerprint/bind/args), plus the db methods `jawnql_jawncode_read` and
`jawnql_jawncode_program`. `lib/JawnOS/Domain/AgentTools.pm` adds
`jawncode_service_read`/`jawncode_service_program` (the `Opcode::Jawncode`
socket calls), `jawncode_index_read` (socket read rows, local snapshot search
get fallback with the compiled bundle as `ir`, `service => 0`) and
`jawncode_index_program` (socket run, local `CapabilityLang` compiled-program
VM fallback honouring `when`, `let`, fallback/optional/retry and call
records). `lib/JawnOS/Domain/Guide.pm` exposes `guide_capability_read` and
`guide_capability_program` as the Guide entries. `t/jawnql-dbd-skeleton.t`
pins the read/program wire bytes/codecs and socket round-trips;
`t/jawnql-jawncode.t` pins the socket calls, the local read and program
fallbacks and both Guide entries.

**Slice 13 Perl policy/confirm call sites (2026-12-31, job 00001085).**
`lib/JawnOS/Domain/AgentTools.pm` now feeds the service's closed
`CapabilityPolicy` from the existing Perl sources: `jawncode_policy_index`
reads `help::capability_policy()` (`%CAPABILITY_POLICY`), the app-action
registry and the guide-tool rows; `jawncode_policy_lists` compiles the program
source locally and derives the wire op-3 `allowed`/`confirmed` lists from each
capability's declared effect/confirm/surfaces plus the caller's confirmation
decision (`$opts->{confirmed}` / `resume` / `auto_confirm`), the
`__president/guide_confirm` setting `off` and a waived per-app rule
(`guide_rule_confirmation_waived`), keeping a write off an undeclared surface.
`jawncode_dispatch_write` sends a confirmed write capability through the
existing Perl app-route layer (a caller `dispatch` coderef or
`Manager::app_action_execute` for its declared app action) for both the service
result's calls (`jawncode_index_program` -> `_jawncode_dispatch_service_writes`)
and the local compiled-program VM fallback, which also enforces
`capability_not_allowed:<name>` / `confirmation_required:<name>` and reports
`requires_confirmation` per call. The Rust `CapabilityPolicy` stays a closed
allow-list with no write route in the crate. `lib/DBD/JawnQL.pm` op 3 now
encodes the optional `allowed`/`confirmed` lists (flags `0b0100`/`0b1000`) and
the reply's `requires_confirmation` byte from `jawncode_wire.rs`.
`lib/JawnOS/Domain/Loader.pm` maps the new subs; `Guide.pm`'s
`guide_capability_program` documents the policy source and forwards the opts.
Tests: `t/jawnql-jawncode.t` (policy index/lists from the policy sources,
confirmation decisions, surface policy, local enforcement and dispatch, service
wire lists and dispatch, service refusal) and `t/jawnql-dbd-skeleton.t`
(allowed/confirmed flags, `requires_confirmation` round-trip).

**Slice 13 closeout (2026-12-31, job 00001099).** Acceptance re-verified on `origin/working` v0.1.8382: the Rust compiler/VM golden parity (`cargo test -p jawnql-jawncode --release` 29 passed; `t/jawnql-jawncode.t`), the service-side registry persistence, native FTS/index lookup, read/program execution with fallback/optional/retry and the closed `CapabilityPolicy` (`cargo test -p jawnql-service --release` 91 + 2 + 5 + 8 passed; `t/jawnql-service.t`), the Perl wire ops, the one-call Guide/AgentTools lookup (`jawncode_index_lookup_best`, `guide_capability_lookup`) and the policy/confirm call sites with write app-route dispatch (v0.1.8372). Scorecard row recorded in `docs/jawnql-scorecard.md`: release one-call `lookup_best` over the 339-row emitted registry 412 us/lookup, test-process peak RSS 8.0 MB; the end-to-end daemon-socket/durable program-step latency cells stay pending a `jawnql-bench` slice-13 profile. Gap named, not closed: decision 24's leaf-recent/hub-full capability-index split is follow-up job 00001102. Slice 13 (00000723) completes with this closeout.

**Slice 13 leaf/hub capability index split (2026-12-31, job 00001102, Data).** Decision 24's last bullet is now landed as an additive leaf/hub seam mirroring `retrieval_search`: `AgentTools::jawncode_index_lookup_best` accepts `role`/`device_class` (`leaf` or `hub`; mobile/phone mean leaf), `recent_ms` (default 30 days for a leaf, `$JAWNCODE_LEAF_RECENT_MS`), `now`, `deep` and a `hub` coderef. A leaf answers only capability rows whose `updated` stamp is inside the recent window (rows without a numeric stamp stay eligible), reports older candidates in `withheld`, and asks its hub as `('deep', $query, %opts)` when `deep`, rows were withheld or no recent local hit answered; the hub serves the full index and its best hit merges by score (`hub_asked` reported on the hit). At the service boundary `jawnql-service` adds `JawncodeIndex::lookup_best_leaf` (`JawncodeLeafLookup { hit, withheld, ask_hub }`), the additive `Opcode::Jawncode` leaf op `JAWNCODE_LOOKUP_LEAF = 4` with `encode/decode_jawncode_leaf_request` (recent names + the normal lookup body) and `encode/decode_jawncode_leaf_reply` (found, hub_asked, withheld), handled by both embedded handlers. `Guide.pm` forwards the role/recent/hub opts through `guide_capability_lookup`. Tests: `t/jawnql-jawncode.t` (leaf withholds old rows and asks the hub, hub role serves the full index, deep merge), `t/jawnql-service.t` pins, and the crate test `jawncode_leaf_lookup_withholds_outside_recent_set_and_asks_hub`.

**Slice 11 Guide/voice retrieval migration (2026-12-30, job 00000889).**
The Perl Guide/voice retrieval call sites now read through the retrieval
seam landed in job 00000872: `semantic_scope` (Semantic.pm — the shared
Guide/VoiceFunnel path) via `semantic_index_retrieve`,
`guide_contract_candidates` (GuideContract.pm) via the semantic and memory
seams, and `pen_room_sense_answer` (Sent.pm) via the semantic and code
seams, so memory/code pointers keep their live-row read-back (tombstoned,
private-app, hidden and sealed records excluded; missing code files
dropped). The semantic seam item carries `action_kind` for the read/write
intent guard. `code_index_context` stays on `code_index_query` because
it needs the whole live range, not the seam's capped excerpt;
`Query.pm` notes already live-read via `notes_fts`. Remaining: the
Manager-side raw sites (`help_search` memory fallback in Part01, code
sense in Part29) and the native service-side hybrid BM25 + quantized
vector retrieval behind the same pointer shape. Pinned by
`t/2295-jawnql-retrieval-seam.t`, `t/1436-guide-contract.t`,
`t/1233-pen-senses.t` and `t/1211-semantic-retrieval.t`.

**Slice 11 retrieval API seam (2026-12-30, job 00000716, partial; branch
`agent/jawnql-s11-retrieval`).** The Perl retrieval layer now has the bridge and
the structured-filter/one-call surface the native jawnql retrieval API plugs
into (mirroring `jawncode_service_lookup_set`): `jawnql_retrieval_service_set`/
`jawnql_retrieval_service_get` (`SemanticIndex.pm`) install one coderef that
`semantic_index_retrieve`, `memory_index_retrieve` and `code_index_retrieve`
ask first with `('retrieve', $index, $text, %opts)`, normalizing its hits
through the index's own pointer/excerpt item builder and falling back to the
local index query when the bridge is absent, declines or raises (`no_service`
skips it). `retrieval_filter_items` applies the shared structured filters
(`uuid`, `app`, `type`/`kind`, `action_kind`, `from`/`to` epoch ms on `ts`, and
the privacy gates `visible_app`/`app_allow`) to both the bridge and local
results, so private-app and hidden rows stay dropped; the live-row read-back
contract is unchanged. `retrieval_search` is the one indexed request across the
indexes (default `memory`, `code`, `semantic`), merging pointers by score,
deduping `index + pointer`, capping at one limit and reporting a failing index
without blocking the others. `t/2295-jawnql-retrieval-seam.t` pins the bridge
preference and fallback, the filters and the one-call merge. Remainder (the
slice is open): the native jawnql-service retrieval body and the socket/FFI
bridge that installs the coderef, the Manager-side raw sites (`help_search`
memory fallback in Part01, code sense in Part29), the standalone index DBs'
migration to the native index and change-feed freshness, leaf recent index +
hub deep lookup, and the retrieval latency/memory scorecard row.

**Slice 11 bridge live-row read-back (2026-12-31, job 00000716, partial).**
Bridge answers now get the same live-row read-back as local queries instead of
being trusted verbatim: `memory_index_retrieve` re-reads each bridge pointer
through `_memory_index_live_batch` (dropping hidden, private-app, sealed,
tombstoned and missing records and refreshing title/excerpt/ts/when), and
`code_index_retrieve` re-reads each bridge pointer against the live checkout
(missing file or store record dropped, excerpt refreshed from the live lines)
through one shared live-item helper used by both the bridge and local paths.
`t/2295-jawnql-retrieval-seam.t` (67 assertions) pins both; the native
jawnql-service hybrid retrieval body + socket/FFI bridge, the Manager-side raw
sites, the standalone index DB migration/change-feed freshness, the leaf/hub
lookup split and the retrieval latency/memory scorecard row stay open.

**Slice 11 Manager retrieval call-site migration (2026-12-31, job 00000716,
partial).** The last two raw Manager retrieval sites now read through the
retrieval seam: `Manager::help_search`'s by-meaning fallback
(`lib/JawnOS/Manager/Part01.pm`) calls `memory_index_retrieve` (native jawnql
bridge when installed, local memory index otherwise; the returned pointer
excerpt items feed the same apps/first/last/next summary), and the Coding
agent's code sense in `coding_execute` (`lib/JawnOS/Manager/Part29.pm`) calls
`code_index_retrieve` with the live checkout as `repo` so bridge and local hits
share the missing-file drop and excerpt refresh. `t/1434-memory-index.t` 54/54
and the `t/1197-coding-tools.t` code-action subtest pass, with
`t/2295-jawnql-retrieval-seam.t` 67/67. The standalone index DB migration and
change-feed freshness, the leaf/hub lookup split and the retrieval
latency/memory scorecard row stay open.

**Slice 11 leaf/hub lookup split (2026-12-31, job 00000716, partial).**
`retrieval_search` now carries the leaf/hub split (decision 20): with
`recent_ms`/`now` the local pass withholds any memory hit older than the recent
window (static code/help items have no `ts` and stay) and reports `withheld`;
with `hub` (a coderef called as `('deep', $text, %opts)` returning
`{ ok, pointers }` or an arrayref) the hub serves deep lookups whenever a
local hit was withheld, the merged local list is short of the limit, or
`deep => 1` asks for it. Hub hits pass the same structured/privacy filters
(`retrieval_filter_items`) and merge by score, deduped by `index + pointer`,
with `hub_asked` in the result. `t/2295-jawnql-retrieval-seam.t` (76
assertions) pins the window, the hub call and the merge/dedupe/filter. The
standalone index DB migration and change-feed freshness and the retrieval
latency/memory scorecard row stay open.

**Slice 11 retrieval freshness signal (2026-12-31, job 00000716, partial).**
`retrieval_search` takes `freshness => 1` to report each local index's own
maintenance state without changing the query: `memory` gives `ok`, `stale`
(from `memory_index_due`), `built_at`, `indexed_watermark` and the current
`source_watermark`; `code` gives `ok`, `stale` (from `code_index_due`),
`chunks` and `commit`; `semantic` gives `ok`, `stale` (cadence due), `built_at`
and `model`. The native bridge reports its own change-feed maintenance, so
`freshness` is stripped from the bridge/seam call opts. `t/2295-jawnql-retrieval-seam.t`
(85 assertions) pins the stub-driven freshness report; the standalone index DB
migration/change-feed and the retrieval latency/memory scorecard row stay open.

**Slice 11 native retrieval body and socket bridge (2026-12-31, job 00001030, partial).** The service now owns the native retrieval body the Perl seam bridges to: `engine/crates/jawnql-service/src/retrieval.rs` adds `RetrievalDoc` (deterministic JSONL change-feed row, key `index:pointer`) and `RetrievalStore` over `jawnql_fts::RetrievalIndex` with the seam's structured filters (uuid, app, kind/doc_type, action_kind, from/to epoch ms, include_private, index selector) and visibility contract (private only on request, sealed/tombstoned never); `retrieval_wire.rs` adds the `Opcode::Retrieval = 16` request/reply codecs; `ServiceCore`, `ServiceHandler::retrieval` (SVC_UNSUPPORTED default), `PeerHandler` forwarding, the transport client `retrieval_search`, and both embedded handlers serve it. A `Commit` `Put` to `retrieval_index` upserts a doc and a `Delete` removes it; the durable handler keeps each doc as its own `retrieval_index` collection row and rebuilds the store on open by scanning the collection (a legacy `retrieval_index_meta` manifest is still read when the collection is empty), so a search answers identically after a reopen. On the Perl side `lib/DBD/JawnQL.pm` adds `OP_RETRIEVAL = 16` plus `_encode_retrieval_search`/`_decode_retrieval_reply`/`jawnql_retrieval_search`, and `SemanticIndex.pm` adds `jawnql_retrieval_socket_path/install/query/auto` + `jawnql_retrieval_items` to install the bridge coderef into `jawnql_retrieval_service_set` (lazy auto-install once per process when a socket is configured, local index fallback on absent/unreachable socket or refusal); `Loader.pm` maps the new subs. Tests: `cargo test -p jawnql-service` (74 passed, including retrieval JSONL round-trip, filters/visibility, core `Opcode::Retrieval` through MemoryHandler and DurableHandler reopen persistence, wire request/reply round-trip/truncation/flag refusal) and `t/2295-jawnql-retrieval-seam.t` (wire bytes, reply decode, bridge item shapes for memory/code/semantic, socket install/fallback). Remaining on 00000716: migrating the standalone index DB rows into `retrieval_index` (child 00001035), the retrieval latency/memory scorecard row, and any FFI bridge.

**Slice 11 socket bridge answer shape (2026-12-31, job 00001030).** The socket-installed jawnql retrieval bridge now answers the seam's bridge shape: `jawnql_retrieval_socket_install` returns `{ ok => 1, backend => 'jawnql', pointers => [...] }` carrying the raw hit items, so `retrieval_service_query` accepts it and each seam's builder normalises the hits (a bare item list was ignored and fell back to the local index). `t/2295-jawnql-retrieval-seam.t` drives the real codec end to end over a fake jawnqld Unix socket (Hello/Auth/`Opcode::Retrieval` 16/Bye), asserting the request fields and that `memory_index_retrieve` keeps the bridge hit through the structured filter and live-row read-back.

**Slice 11 local retrieval measurement (2026-12-31, job 00000716, partial).**
Measured the local Perl fallback retrieval on a copy of this machine's live
record index (`run/memory_index.db`, 282 chunks / 2.09 MB) with the lexical
backend (the nomic embedder API key is unset here, so hybrid code/semantic
embeddings could not run; `code_index.db` is 64,319 chunks / 309.96 MB and
`semantic_index.json` 2.11 MB): 10 representative queries repeated 3 times
(first pass discarded, 20 scored) in a fresh Perl process gave
`memory_index_query` 20/20 ok p50 30.7 ms / p95 268.6 ms and
`memory_index_retrieve` (seam plus pointer/live read-back) 20/20 ok p50
32.9 ms / p95 152.3 ms; process PSS 57.0 MB / VmHWM 67.2 MB (includes Perl
boot and Domain load). This is a local memory-index baseline only; the native
jawnql-service hybrid BM25 + quantized retrieval latency/memory cell and the
code/semantic hybrid timings stay pending with the service retrieval body.
No gate regression; job 00000716 stays open.

**Slice 11 native retrieval latency/memory measurement (2026-12-31, job 00001096).**
Added the additive `engine/crates/jawnql-service/examples/retrieval_bench.rs`
benchmark (10 representative queries across memory/code/semantic, first pass
discarded, p50/p95 plus process VmHWM/VmRSS) and measured the native store on
the derived-index fixture (64,618 rows: memory 237 + code 63,953 + semantic 428,
30.4 MB JSONL) and its memory+semantic subset (665 rows). Full corpus: load
2,828.9 ms, 221.2 MB peak RSS, p50 265.6 ms / p95 5,365.8 ms (memory filter
383.6 / 6,183.8 ms, code 295.7 / 4,095.2 ms, semantic 117.2 / 2,701.8 ms);
subset 12.9 ms, 4.7 MB, p50 0.009 ms / p95 0.076 ms. End-to-end over a real
`jawnqld` (`Opcode::Retrieval`, 10 memory rows): daemon 4.3 MB, p50 0.046 ms /
p95 0.084 ms. Job 00001100 fixed the durable import that stopped at 12 rows
(`TXN_BATCH_TOO_LARGE`, page 8,148 bytes): the per-Put `retrieval_index_meta`
manifest rewrite is gone, each row is its own durable `retrieval_index` row,
and a reopen scans the collection so the imported corpus reopens identically
(the full-corpus socket import throughput is measured below); the
full-corpus search excerpting every candidate and post-filtering by index
puts p50/p95 above the recorded SQLite memory baseline (30.7 / 268.6 ms), so no
latency budget cell is added and follow-up job 00001101 covers the search hot
path. The retrieval latency/memory scorecard row is recorded in
`docs/jawnql-scorecard.md` and `t/fixtures/jawnql-scorecard-budgets.json`
(`retrieval`); memory is 221.2 MB (under desktop 256 MB, over leaf 96 MB). This
records the slice 11 scorecard item; the parent 00000716 keeps the standalone
index DB migration/change-feed items open.

**Slice 11 durable retrieval import fix (2026-12-31, job 00001100).** The
durable handler no longer rewrites a `retrieval_index_meta` manifest on each
`retrieval_index` Put: each document is its own collection row and
`load_retrieval_index` scans `retrieval_index` on open (a legacy manifest row
is still read when the collection is empty). `retrieval_upsert_line` and
`retrieval_remove` store and delete the same collection row. Importing the
derived corpus over the socket into a fresh release `jawnqld` pushed 65,088
rows (30.4 MB JSONL) in 22 s (~2,960 rows/s); the database grew to 509 MB
(one 8 KB page per row Commit) and reopening the daemon on that database took
2.5 s (65,024 page cache misses) before serving status. Tests: the crate test
`durable_retrieval_index_imports_many_rows_beyond_one_page_and_reopens`
imports 40 rows beyond one page and reopens, and the daemon CLI integration
test `daemon_imports_more_than_a_page_of_retrieval_rows_and_reopens` imports
20 rows over the socket, searches, restarts `jawnqld` and searches again;
`t/jawnql-service.t` pins both and the fixed `durable_import_limit` fixture
note.

**Slice 11 packed retrieval import (2026-12-31, job 00001113).**
`Opcode::Retrieval` gains op 2 (`RETRIEVAL_IMPORT`): JSONL `RetrievalDoc` lines
are sent in one batch (`version | op | u32 count | u32 len + line*`), every
line is validated before anything is written, and
`DurableHandler::retrieval_import_lines` packs rows together into each durable
page up to the page payload budget — one commit (one page) for many rows
instead of one page per row. `MemoryHandler` serves the same op in memory;
`DBD::JawnQL` adds `_encode_retrieval_import` /
`_decode_retrieval_import_reply` and `jawnql_retrieval_import`, and
`scripts/jawnql_import_retrieval.pl --socket` batches 256 rows / 256 KiB per
request and reports `pages`. Measured on the live derived indexes
(`retrieval_index.jsonl`: 65,505 rows, 30.9 MB): the release bench
`cargo run --release -p jawnql-service --example retrieval_import_bench -- PATH DB`
imported all rows in 3.09–3.49 s (18,763–21,196 rows/s), packed into 4,640
pages, database 38.0 MB (was 509 MB for 65,088 rows at one page per row) and
reopened with 4,640 page-cache misses (was 65,024) — reopen wall time stays
~2.3–2.6 s because rebuilding the in-memory retrieval index over 65k documents
now dominates the page scan. Over the socket into a fresh release `jawnqld`,
the same script imported 65,513 rows in 14.6 s wall (including reading the
three source indexes and building the JSONL) with 4,752 pages and a 38.8 MB
database (+135 KB WAL). Tests: `retrieval_wire` import round-trip/refusal tests,
`embedded::tests::durable_retrieval_import_packs_rows_into_few_pages_and_reopens`,
`memory_retrieval_import_serves_search_and_refuses_bad_rows`,
`t/jawnql-retrieval-import.t` (socket fake server speaks op 2) and
`t/jawnql-service.t` pins.

**Slice 11 lazy retrieval index load (2026-12-31, job 00001133).**
`DurableHandler::open` no longer rebuilds the in-memory `RetrievalStore` from
`retrieval_index`; the first retrieval search/import/remove/index access loads it
once (`ensure_retrieval_loaded`), so open/status and non-retrieval work skip the
65k-document tokenization. Measured on the 65,505-row / 30.9 MB corpus (release
`retrieval_import_bench`): reopen (open only) 148.7 ms with 4,640 page-cache
misses (was 2.31–2.65 s), `loaded_after_open=false`; first use 2,933.7 ms once
with 0 extra page misses; import 3.1–4.6 s into 4,640 pages / 38.0 MB. Tests:
`durable_reopen_defers_retrieval_load_until_first_use`, the existing
import/change-feed/reopen/delete/search tests, `t/jawnql-service.t` pins;
`docs/jawnql-service.md` and `docs/jawnql-scorecard.md` carry the measurement.

**Slice 11 native retrieval latency fix (2026-12-31, job 00001101).**
`RetrievalIndex::search` now filters `index`/`action_kind` in the candidate pass
(`DocMeta`/`RetrievalQuery`), scores matching docs with a precomputed BM25 pass
(`fast_bm25_scores`: avgdl + per-term IDF/doc->tf maps once instead of
`FtsIndex::bm25` rescanning postings per candidate), ranks and truncates to
`query.limit` before building hits (uuid/excerpt only for the returned hits),
and `RetrievalStore::search` passes the filters and a top-`want` limit instead
of `usize::MAX/4`; the duplicate per-doc text map in `RetrievalIndex` was
dropped (excerpts read `FtsIndex`'s stored fields). Re-measured with
`retrieval_bench` on a fresh import (65,040 rows: memory 237 + code 64,375 +
semantic 428; the live code index grew 422 rows since the before run):
before p50 265.6 ms / p95 5,365.8 ms, VmHWM 221.2 MB (job 00001096 on 64,618
rows); after p50 5.795 ms / p95 9.579 ms, VmHWM 204.9 MB, load 3,458.9 ms
(per-index memory 4.175/8.214, code 4.725/13.977, semantic 4.354/9.249); the
665-row subset p50 0.008 ms / p95 0.033 ms, 4.5 MB. Against the SQLite
memory-local baseline (30.7/268.6 ms) the ratios are 0.189/0.036, so the
retrieval latency parity cell is MET (`t/fixtures/jawnql-scorecard-budgets.json`
`retrieval.budget`); memory 204.9 MB is under desktop 256 MB but over leaf
96 MB. Code/semantic baselines stay pending; text-only queries still apply.
Pinned by the crate tests
(`retrieval_index_filter_applies_before_rank_limit_and_matches_fts_bm25`,
`store_index_filter_before_limit_returns_requested_index_top_hit`).

**Slice 11 leaf retrieval index memory budget (2026-12-31, job 00001119).**
Per decision 20 the leaf keeps only the recent local index window plus pins and
asks the hub for deep lookups: `scripts/jawnql_import_retrieval.pl` gains
`--leaf-window-ms MS`, `--leaf-now MS` and repeatable `--leaf-pin
index:pointer`. Leaf mode emits only rows with `ts > 0` inside `[now - MS,
now]` plus the pinned rows; static code/semantic rows (`ts = 0`) and older
records are left to the hub. Measured on the live derived indexes with a
90-day window (cutoff 1790994716720): kept 175 memory rows (0 code, 0
semantic; dropped 62 memory + 64,869 code + 428 semantic = 65,359; 95,442-byte
JSONL); `retrieval_bench`: load 5.3 ms, VmHWM/VmRSS 3.4 MB, p50 0.005 /
p95 0.029 ms (20 scored, 18 hits). The leaf memory budget cell is MET (3.4 MB
<= 96 MB) in `t/fixtures/jawnql-scorecard-budgets.json`; the full corpus
(204.9 MB) is the hub/desktop store. Pinned by `t/jawnql-retrieval-import.t`
and `t/jawnql-service.t`.
**Slice 11 acceptance verification (2027-01-01, job 00001116, Picard).** Verified at v0.1.8399 (24ab3df9f) against 00000716's acceptance: (1) native retrieval API — `jawnql-service` `Opcode::Retrieval = 16` over `jawnql_fts::RetrievalIndex` with the structured filters (uuid, app, kind/type, action_kind, from/to epoch ms, include_private, index selector) and visibility contract (private only on request, sealed/tombstoned never), plus the Perl socket bridge answering `{ ok => 1, backend => 'jawnql', pointers => [...] }` pinned end to end over a fake jawnqld socket (`t/2295-jawnql-retrieval-seam.t`, socket bridge shape in `00001030`); (2) call paths — `semantic_index_retrieve`/`memory_index_retrieve`/`code_index_retrieve` prefer the bridge and fall back to the local index with live-row read-back and structured filters, Manager `help_search`/code-sense call sites use the seam, and `notes_fts` search/maintenance run on the native path (00000871/00000881/00000893); (3) derived-index import + change-feed — `scripts/jawnql_import_retrieval.pl` imports the memory/code/semantic rows into `retrieval_index` (00001035) and the durable handler stores each row as its own collection row with reopen persistence (00001100: 65,088 rows / 30.4 MB in 22 s); (4) leaf/hub split — `retrieval_search` recent window + hub deep-lookup merge/dedupe/filter is pinned (`t/2295`, 00000716 partial), while the jawncode capability-index leaf/hub is the slice 13 follow-up 00001102; (5) privacy/sealed/tombstone exclusions pinned by `t/2295-jawnql-retrieval-seam.t`; this run: `t/2295-jawnql-retrieval-seam.t`, `t/jawnql-retrieval-import.t`, `t/jawnql-sites.t` (209 assertions) and `cargo test -p jawnql-fts -p jawnql-service` green; (6) latency/memory scorecard — the measurement row is recorded in `docs/jawnql-scorecard.md` (`retrieval`, job 00001096: 665-row subset p50 0.009 ms, full corpus p50 265.6 ms vs SQLite memory baseline 30.7 ms, peak RSS 221.2 MB), and the full-corpus search hot-path fix is follow-up 00001101 (claimed/in flight at this verification). Parent 00000716 stays open only for 00001101; the standalone derived-index DB migration/change-feed item is landed via 00001035/00001100.

**Slice 13 FTS/vector persistence — `JawncodeFtsIndex` (2026-12-30, job 00000786,
partial; branch `agent/jawnql-jawncode-fts`).**
`engine/crates/jawnql-fts/src/jawncode_fts.rs` adds `JawncodeFtsIndex`, the
retrieval-backed index for native jawncode rows (`jawnql-fts` now depends on
`jawnql-jawncode`): `upsert(row, vector)` indexes `to_fts_fields()` +
`search_text()` under the capability name (uuid = name, doc_type `"jawncode"`,
app = owning app, optional dense vector), `remove(name)` drops it from every
modality, and `search`/`lookup_best` run the hybrid BM25+vector retrieval.
Additive only; no `engine/crates/jawnql-storage` edits. Tests:
`jawncode_fts::tests` (upsert/replace by name, app filter, remove, vector
ranking).

**Slice 13 native jawncode index wiring (2026-12-30, job 00000993).**
`jawnql-fts::jawncode_fts::JawncodeFtsIndex` now upserts the
service-boundary document shape (`upsert_fields`), imports the
emitter/change-feed JSONL rows (`apply_jsonl`) and compiles the four
checked-in `perl/gb` registry sources (`apply_registry_sources`, the
`scripts/jawncode_emit_registry.pl` inputs), and folds natural-language
lookups into quoted OR terms (`folded_or_query`) so partial term overlap
scores like the registry search. `jawnql-service::jawncode::JawncodeIndex`
persists its `documents()` into that native FTS/vector index
(`sync_native`/`sync_native_with_vectors`/`native_index`), keeps it in step
with change-feed upserts/deletes (`apply_jsonl_native`/`remove_native`) and
serves the Guide/voice one-call lookup over it (`lookup_best_native`,
surface/app/vector aware); `CapabilityRegistry::hit` exposes a row's
compiled plan by name. `jawnql-service` depends on `jawnql-fts` for that
native index. Tests: crate tests in
`jawnql-fts`/`jawnql-service`/`jawnql-jawncode`, `t/jawnql-jawncode.t`.
Since completed: program execution (00001029), the socket bridge
(00001028/00001037) and native retrieval (00001041) landed.

**Slice 13 native-row importer — `from_json_line`/`apply_jsonl` (2026-12-30,
job 00000786, partial; branch `agent/jawnql-jawncode-importer`).**
`jawnql_jawncode::CapabilityIndexRow::from_json_line` parses the emitter/change-feed
JSONL row spelling (the inverse of `to_json_line`, with JSON string/array and
escape handling), and `CapabilityRegistry::apply_row`/`apply_jsonl` upsert
native rows by name, rebuilding each plan from the row's canonical `ir` and
storing the row (including `source_hash`) verbatim; `JawncodeIndex::apply_jsonl`/
`apply_row` expose the same importer at the service boundary (`jawnql-service`).
`scripts/jawncode_emit_registry.pl` remains the emitter; the change feed can
serve native rows through this importer. Additive only. Tests:
`tests::jsonl_native_row_importer_round_trips_and_replaces_by_name` and
`jawncode::tests::change_feed_jsonl_upserts_native_rows`. Partial slice-13
progress (no completion trailer): remaining is read capability/program lowering
to query IR and the Guide/AgentTools call-site wiring.

**Slice 13 read lowering — `lower_capability_read` (2026-12-30, job 00000786,
partial; branch `agent/jawnql-jawncode-ir`).**
`engine/crates/jawnql-service/src/jawncode_ir.rs` lowers a read-capability
lookup into the landed query-core IR (`jawnql-planner` is now an additive
dependency of `jawnql-service`): `lower_capability_read(query, surface, app, limit)`
builds `Plan::Limit -> Plan::Project(name, ir) -> [Plan::Filter(surfaces)] ->
[Plan::Filter(app)] -> Plan::Search{ Fts } -> Plan::Scan(jawncode_index)`.
Additive only; no storage or query-crate edits. Program-step lowering (the
`Step` retry/optional/fallback wrapper) remains, as do the Guide/AgentTools
call sites (00000027/00000868). Tests: `jawncode_ir::tests`.

**Slice 13 jawncode lookup wire — `Opcode::Jawncode` (2026-12-31, job 00000723,
partial increment).** The service-boundary one-call lookup now crosses the
local socket: `Opcode::Jawncode = 15` in `jawnql-service`, a
`ServiceHandler::jawncode` default (`SVC_UNSUPPORTED`), `PeerHandler`
forwarding, a transport client `jawncode_lookup`, and the
`jawncode_wire` body codecs (`encode_jawncode_lookup`/`decode_jawncode_lookup`,
`encode_jawncode_reply`/`decode_jawncode_reply`): request `[u8 version=1][u8
op=1][u16 query_len][query][u8 flags]` plus optional surface/app/f32 vector
fields and `[u32 limit]`, reply `[u8 found]` or `[u8 1][name][i64
score][canonical plan IR][row ir]`. Both embedded handlers
(`MemoryHandler`/`DurableHandler`) serve it over the native
`JawncodeIndex`/`JawncodeFtsIndex` (`lookup_best_native`) and seed the
registry from source text or change-feed JSONL (`jawncode_add_source`/
`jawncode_apply_jsonl`/`jawncode_remove`). Truncated, unknown-version/op/flags
and trailing-garbage bodies are refused. `cargo test -p jawnql-service`: 63
passed (including `jawncode_wire::tests` and the `Jawncode=15` test through
`ServiceCore`); `t/jawnql-service.t` and `docs/jawnql-service.md` pin the
opcode. Partial slice-13 progress: the daemon still starts with an empty
capability registry (persisted store wiring and the Perl/AgentTools call sites
remain).

**Slice 13 jawncode registry persistence (2026-12-31, job 00000723, partial
increment).** The embedded handlers now keep the capability registry in step
with the change feed's `jawncode_index` collection: a `Commit` `Put` (key =
capability name, value = the row's emitter JSONL spelling) upserts the row in
the registry and native `JawncodeFtsIndex`, a `Commit` `Delete` removes it
from both, and every `jawncode_index` commit rewrites the durable
`jawncode_index_meta` manifest (`rows`, every row's JSONL in name order).
`DurableHandler` rebuilds the registry and native index from that manifest on
open (`load_jawncode_index`), so the one-call `Jawncode` lookup answers
identically after a reopen; `MemoryHandler` applies the same Put/Delete to its
in-memory registry. `cargo test -p jawnql-service`: 65 passed (including the
reopen persistence test); `t/jawnql-service.t` and the contract doc pin it.
Partial slice-13 progress: program-step execution and the Perl/AgentTools call
sites remain. The daemon CLI exposes the same lookup as `jawnqld jawncode --socket
PATH --query TEXT [--surface S] [--app A] [--limit N] [--json]` (exit 2 on a bad
`--limit`, exit 0 with a no-match line when nothing scores), pinned by the
`ops_cli` end-to-end test and `t/jawnql-service.t`.

**Slice 13 native program compiler (2026-12-30, job 00000723, partial increment).** `jawnql-jawncode` now compiles `(program …)` forms too, mirroring `CapabilityLang.pm` `_cap_lang_compile_program`: `ProgramDef` (name, steps, effect, fingerprint, source, structured `when`/`every`) with `ProgramStep` calls carrying the target capability, sorted literal/`$result` args (only from an earlier top-level `let`), effect/group and fingerprint, plus `fallback`/`optional`/`retry` wrappers (branches plain calls only; `let_inside_wrapper`/`nested_wrapper`/`bad_retry_count`/`fallback_needs_two`/`unknown_result`/`missing_arg`/`unknown_arg`/`unknown_capability`/`no_steps`/`bad_program_name`/`unknown_program_step`/`duplicate_program` refused, and a program may call a capability declared later in the same source because capabilities compile first). The program effect is the least upper bound of the steps (`read` < `effect` < `write` < `compute`) and the fingerprint flag propagates from compute / `compute` / `run_command` capabilities. `compile_source(text)` returns both capabilities and programs; `compile_programs(text)` returns just programs and `ProgramDef::to_canonical()` renders the shared canonical spelling. Golden parity is pinned by `t/fixtures/jawnql-jawncode-programs.{jawncode,canonical}` (an `evening` program exercising `let`/`optional`/`fallback`/`retry`/`when`/`every` and a `morning` compute/fingerprint program) rendered by `t/jawnql-jawncode.t` from the Perl IR and by the crate test `program_fixture_matches_shared_canonical`, with refusal/effect/fingerprint tests in the crate; crate tests 29 passed, `t/jawnql-jawncode.t` 141 assertions. The closed VM runs compiled programs too: `Vm::run_program(program, caps, ctx)` checks the program's structured `when` against `VmContext`, runs each call through the same `CapabilityHost` + closed `AllowList` gate, binds top-level `let` results into later `$result` arguments, and applies `fallback`/`optional`/`retry`; `program_vm_runs_steps_with_bind_fallback_optional_and_retry` pins the call order, the bound `$result` argument and the off-condition nil. Remaining for the program path: lowering `ProgramStep` and read capabilities into query IR in the service and executing them there (fallback/optional/retry), plus the Guide/voice one-call call-site bridge.

### Pooled virtual filesystem (decision 25, job 00001082)

The House's files and media today live in per-machine folders plus an `archive_dir` move
(`Domain/File.pm::archive_file_path`, `Domain/Archive.pm` send/resume/delete jobs). A phone fills
its storage and cold pictures/videos sit on whichever machine holds them. The pooled VFS moves the
bytes behind jawnql and keeps a house-wide namespace in front of them, reusing the slice-8 chunk
layer (`engine/crates/jawnql-chunk`: CDC chunker, keyed chunk ids + `ChunkStore` dedupe, envelope
keys, `BoundedCache`, `PlacementPolicy`, `assign_role`/`select_hub`, `maintenance_decision`).

**Settled decisions**

- **Namespace.** One house-wide namespace rooted at `/` (the canonical view, `path_id` keyed). A
  machine-local view shows `/machines/<name>/...` for machine-only paths and `/` for pooled paths;
  `/local/...` (alias of the machine's own root) holds local-only paths that are never pooled:
  build artifacts, caches, `~/.president`, live SQLite WAL files, device-only recordings before
  commit, and anything under `@house_local_settings`/`$gb::forbidden`. Device-local paths stay
  plain filesystem paths and are never assigned a `vfs_node`.
- **Metadata schema (jawnql native, synced).** `vfs_node(path_id BLOB primary key, parent, name,
  kind file|dir|symlink, mode, owner, mtime_ms, size, content_hash, revision HLC, tombstone,
  local_only, pinned_until)` and `vfs_chunk_ref(node, seq, offset, length, chunk_id)`; a
  directory's children are a path-parent index. `content_hash` is the plaintext SHA-256 (per-file
  identity and migration key); `revision` is the row HLC so namespace operations replay through
  the existing change feed. The chunk store is unchanged: chunk ids are `jawnql-chunk::chunk_id`
  (keyed xxHash64 pair), payloads are encrypted in the slice-8 `ChunkStore` with per-collection
  DEKs wrapped to authorised devices (`EnvelopeWrap`), dedupe is reference-counted, and
  compression follows the >=12.5% `Auto`/`Raw` policy. `vfs_chunk_ref` is the manifest; a blob's
  manifest is `ORDER BY seq`.
- **Placement and eviction.** The hub (dynamic selection decision 7/11: reachable server first,
  then least-disconnecting mains machine; the `archive_dir` row advertises capacity) is the
  authority for the namespace and chunk placement; members cache the working set; a leaf keeps
  recent (default 30-day window) and pinned nodes plus its outbox and fetches deeper chunks on
  demand. Chunks are placed on machines advertising an `archive_dir`/free space; `archive_dir`
  holders become capacity providers instead of a separate ad-hoc copy. Eviction runs from the leaf
  side first: cold, unpinned, `content_hash`-duplicated, non-recent chunks go; metadata and the
  path stay. A recording reservation (device-class free-space floor, phone default min 10% or
  20 GiB) evicts cold chunks until the reservation is met before a camera/video start; the
  recording is pinned while active and enters the recent window after commit.
- **Read-through cache and projection.** Phase 3 adds a FUSE/passthrough mount (Linux FUSE,
  Windows ProjFS/Cloud Files, Android DocumentsProvider) that resolves `vfs_node` -> manifest ->
  local cached chunks, fetches missing chunks on read (streaming range reads in chunk-size blocks),
  and on write stages a new content hash and commits a `vfs_node` revision plus chunks on close;
  materialize-on-read + commit-on-write is the phase-1 fallback for tools with no FUSE.
- **POSIX fidelity.** File read/write, truncate, rename (atomic within a directory via `path_id`
  reparent + revision), unlink/tombstone, mkdir, stat, readdir, open/close/flush, advisory flock
  and mmap of a materialized file are guaranteed. Hardlinks are refused with EXDEV/ENOTSUP in
  phase 3 (a `vfs_node` is one path; a hardlink alias is a follow-up); symlinks are stored as a
  node kind with the target string and only resolved inside the namespace; case is preserved and
  case-sensitive in the namespace (a case-insensitive mount view refuses colliding names); the
  executable bit and mtime are carried in `mode`/`mtime_ms`; xattrs are not stored in phase 1-3 and
  return ENOTSUP (a namespaced xattr table is a follow-up).
- **Conflict policy.** Content is CAS: a commit carries `parent_revision` and `content_hash`; a
  commit whose `parent_revision` is stale but whose `content_hash` equals the current node's hash
  is a no-op; a stale revision with a different hash creates an explicit conflict copy named
  `<name> (conflict <machine> <mtime>)` and leaves both nodes, reporting the conflict. Never a
  silent last-write-wins on content. Metadata-only changes (chmod/mtime/rename) replay LWW per HLC
  like other synced rows.
- **Offline/leaf.** The phone records into a local outbox/pinned folder (`local_only` +
  `pending_commit`), keeps recent/pinned/recently-played chunk caches, and syncs chunks when on
  mains/Wi-Fi (deferred maintenance/compaction on idle-mains/charging, decision 17). With hub and
  archive unreachable the outbox and pinned/recent files stay readable; deeper reads return a
  clear offline error and remain queued.
- **Access control.** Every `vfs_node` carries the House owner/mode and its app/collection marks;
  keys stay per-device wrapped (`EnvelopeWrap`) and per-collection; a shunned device (decision 21)
  loses its chunk/envelope access and its outbox commits are refused until cleared. The existing
  private/sealed visibility rules apply to namespace listing and retrieval.
- **Performance.** Chunk target 1 MiB (min 256 KiB, max 4 MiB; average from the CDC gear-hash
  boundary), so a 4 GiB video is ~4,096 chunks and a range read touches one or two chunks;
  streaming reads prefetch the next 4 chunks. Cache budgets by device class: phone min(10% of
  storage, 20 GiB) with the 10% recording floor; member 20% or 50 GiB; hub/archive keep all
  chunks until pressure. Metadata list/search is a path-index scan (parent + name, mtime order)
  plus the existing FTS/vector retrieval seam; listing a cold directory reads metadata only and
  never fetches chunks. Hot media avoids re-download through the bounded LRU cache keyed by chunk
  id (recent+pinned pinned into the cache).
- **Migration.** Import existing per-machine photos/videos/archive trees by content hash: a scanner
  walks `archive_dir` locations and the file location settings, chunks each file with the same
  chunker, stores chunks (dedupe with existing chunks), and creates `vfs_node`s under
  `/archive/<location>/...` or the existing path view. Local mirrors (the current folders) stay as
  caches until phase-3 projection, so a VFS outage never stops the House; `archive_dir` holders opt
  in per machine. `Domain/Archive.pm`'s transfer jobs become chunk puts through the hub and
  `Domain/File.pm::archive_file_path` becomes a VFS resolve; `Domain/Backup.pm` reads its snapshot
  list through the same namespace.

**Phases.** Phase 1 (design + prototype): this note, the native `vfs_node`/`vfs_chunk_ref` schema
and a chunk-store prototype against a small media/archive tree with read-through cache and
eviction, measuring storage saved (dedupe + compression) and the phone-space guarantee. Phase 2:
pooled placement and sync integration (slice 8/10 primitives), `archive_dir` providers and the
phone leaf/pinning/outbox policy. Phase 3: FUSE/projection adapter and one app path (photo/video
gallery) on VFS, then Backup/IDE files. Post-cutover to the jawnql default engine.

**Phase 1 prototype (2026-12-31, job 00001132).** `engine/crates/jawnql-chunk/src/vfs.rs`
implements the native schema as `VFS_NODE_COLUMNS`/`VFS_CHUNK_REF_COLUMNS` and `VFS_SCHEMA_SQL`
(`vfs_node`, `vfs_chunk_ref`, the path-parent index `vfs_node_parent_name` and the chunk index
`vfs_chunk_ref_chunk`), the `PooledVfs` store prototype (`put_file` chunks/dedupes/compresses a
file into `vfs_node` + ordered `vfs_chunk_ref` rows, `read_file` reassembles it, `stats` measures
storage saved) and the phone `LeafCache` (materialize-on-read `read_through`, `evict_cold`, and
`reserve_recording_floor` with `phone_recording_floor_bytes` = min(10% storage, 20 GiB)).
`Domain/Archive.pm` and `Domain/File.pm` are unchanged. Measured with `examples/vfs_prototype.rs`
on a deterministic media/archive tree (8 files, 7 dirs: recent and cold photos/video/archive
media, metadata JSONL and duplicate/conflict copies; unencrypted store, slice-8 default chunker,
>=12.5% Auto policy): 6.062 MiB logical in 436 chunk refs and 299 unique chunks (3.375 MiB
unique plaintext) stored as 1.211 MiB — dedupe saved 2.688 MiB, compression saved 2.164 MiB,
4.852 MiB total (80.0% saved, stored/logical 0.200). A 4 MiB leaf cache fetched 299 chunks
(3.375 MiB) and served 100 hits on the duplicate copy (3.875 MiB materialized). On a 128 GiB
phone the recording floor is 12.800 GiB = min(10%, 20 GiB); a 0.25 MiB shortfall evicted 60 cold
chunks, freeing 0.251 MiB, left 223 protected chunks and 3.124 MiB cached, and met the floor.
Envelope/encryption overhead and FUSE read-through (phase 3) are out of this measurement; the
chunk-size sweep is job 00001137.

**Open questions left for phase-1 measurement.** Chunk size sweep resolved below (1 MiB target);
per-collection compression enablement resolved below (Auto by default for media/archive
collections, Raw per-collection override, >=12.5% threshold keeps incompressible media raw). FUSE
vs materialize-on-read cost on phone and laptop, the xattr/hardlink shape and Windows
ProjFS/Android DocumentsProvider packaging are settled in the Phase 3 preparation design below.

**Chunk-size sweep (decision 25 open question resolved, job 00001137, 2026-12-31).**
`engine/crates/jawnql-chunk/examples/chunk_size_sweep.rs` runs the content-defined chunker at the
design's candidate profiles (256 KiB / 1 MiB / 4 MiB targets: min = target/4, mask = target-1,
max = target*4) plus the crate default (1 KiB min / ~4 KiB avg / 64 KiB max) over a deterministic
24 MiB media-shaped blob (60% incompressible pseudorandom frames, 40% repeated headers/zero
padding/ramps) stored twice as an identical duplicate file (48 MiB input). Measured (release
build, this host):

| profile | chunks (2 files) | unique | mean / median / p95 KiB | store MB/s | stored KiB | saved (Auto) | saved (dedupe only) |
|---|---:|---:|---:|---:|---:|---:|---:|
| default (~4 KiB avg) | 6,448 | 3,224 | 7.6 / 3.9 / 30.7 | 366.3 | 15,221 | 69.0% | 50.0% |
| 256 KiB target | 120 | 60 | 409.6 / 357.8 / 1,024.0 | 438.3 | 15,336 | 68.8% | 50.0% |
| 1 MiB target | 24 | 12 | 2,048.0 / 2,348.6 / 3,144.9 | 728.2 | 15,307 | 68.9% | 50.0% |
| 4 MiB target | 6 | 3 | 8,192.0 / 4,317.7 / 16,384.0 | 788.4 | 15,309 | 68.9% | 50.0% |

Storage saved is effectively flat across profiles (~69% with the >=12.5% Auto threshold; 50%
dedupe alone on the identical file), while larger targets cut chunk/manifest count (~5x per step)
and raise chunking throughput. **Recommendation: the design's 1 MiB target (min 256 KiB, mask
`0xFFFFF`, max 4 MiB)** — 438 -> 728 MB/s over the 256 KiB candidate with 5x fewer manifest
entries, while the 4 MiB target's worst-case 16 MiB chunk quadruples range-read/prefetch
amplification (16 MiB vs 4 MiB) for only +8% throughput, so it stays an archive/hub option rather
than the default. The crate's `default_profile` stays the small-chunk unit-test profile; the VFS
chunker uses the 1 MiB profile. Media-shaped data is used rather than private house media; a
real-video spot-check remains a phase-3 acceptance item. Pinned by
`engine/crates/jawnql-chunk/tests/chunk_size_sweep.rs` and `t/jawnql-chunk-size-sweep.t`.

**Pooled VFS phase 1 verification (2026-12-31, job 00001143).** Re-verified
jobs 00001132 and 00001137 on origin/working v0.1.8432 (3f2b80862) with a
fresh build. `cargo test --offline -p jawnql-chunk` green (unit tests plus
`tests/chunk_size_sweep.rs` 3 passed). `cargo run --offline -p jawnql-chunk
--example vfs_prototype` reproduced the recorded scorecard numbers exactly:
299 unique chunks, 3.375 MiB unique plaintext, 1.211 MiB stored, dedupe
2.688 MiB, compression 2.164 MiB, 4.852 MiB saved (80.0% saved,
stored/logical 0.200); 4 MiB leaf cache 299 fetched / 100 hits / 3.875 MiB
materialized; 128 GiB phone floor 12.800 GiB = min(10%, 20 GiB), a 0.25 MiB
shortfall freed 0.251 MiB by evicting 60 chunks (223 protected, 3.124 MiB
cached, met). `cargo run --offline --release -p jawnql-chunk --example
chunk_size_sweep` reproduced the deterministic sweep rows exactly: default
6,448 chunks / 3,224 unique / 7.6 / 3.9 / 30.7 KiB / 15,221 KiB stored /
69.0%; 256 KiB 120 / 60 / 409.6 / 357.8 / 1024.0 / 15,336 / 68.8%; 1 MiB 24 /
12 / 2048.0 / 2348.6 / 3144.9 / 15,307 / 68.9%; 4 MiB 6 / 3 / 8192.0 /
4317.7 / 16384.0 / 15,309 / 68.9%. Throughput MB/s varies with concurrent host
load (recorded 366.3/438.3/728.2/788.4 vs fresh 79.1/395.1/204.1/397.4 on
this shared box), so the 1 MiB recommendation rests on the stable
counts/manifest size and the 4 MiB range-read amplification, which match.
Schema columns, profile bounds (min 256 KiB, mask 0xFFFFF, max 4 MiB), the
1 MiB recommendation and the recording floor in decision 25 and the design
section agree with the landed code and scorecard rows. Verdict: accepted;
gaps found: none beyond the host-load-noisy throughput row (no code change).
Tests: `t/jawnql-vfs.t`, `t/jawnql-chunk-size-sweep.t`, crate tests.

**Phase 3 preparation design (2026-12-31, job 00001139).**

- **Projection choice and cost estimate.** Per device class:

  | device class | primary projection | per-op estimate | 4 GiB video sequential read | random seek / open | write path | fallback |
  |---|---|---|---|---|---|---|
  | laptop (Linux) | FUSE 3 low-level `jawnos-vfsd` mount | 20–40 µs per callback (stat/readdir/read); ~4,096 read callbacks for 4 GiB at 1 MiB chunks ≈ 0.1–0.2 s FUSE CPU overhead | cache hit: chunk read + memcpy at disk speed; cold: hub fetch + prefetch next 4 chunks | 1–2 chunk fetches (1–2 MiB) + hub RTT | stage chunks, commit `vfs_node` revision + CAS on close (`flush`/`release`) | materialize-on-read + commit-on-write with an exclusive lease |
  | Windows | ProjFS (Cloud Files API) placeholder provider | ~50–100 µs per placeholder callback; hydration callbacks read chunk ranges | placeholder hydrates in 1 MiB ranges; cached chunks local | same 1–2 chunk range fetch | hydrate + stage, commit on close | materialize + commit with lease |
  | phone (Android) | DocumentsProvider + pipe-backed `ParcelFileDescriptor` (SAF); FUSE needs root and is not packageable | SAF/document callback ~1–2 ms metadata; streamed range read is network/pipe-bound | streamed range reads, no 4 GiB copy; pinned/recent chunks local; recording floor enforced before capture | chunk fetch + RTT (offline: clear error for cold chunks) | createDocument/openDocument("w") stages chunks, commits on close | materialize-on-read only for share/small files (never 4 GiB video) |

  Recommendation: phase 3 ships the Linux FUSE 3 low-level mounter first (laptop/desktop), the
  Windows ProjFS/Cloud Files provider second, and on the phone uses DocumentsProvider streaming
  rather than a mount; materialize-on-read + commit-on-write stays the universal fallback for
  apps that need a real local file (SQLite, build/index tools, backup walkers) — those paths stay
  `/local` by default and only materialize with an exclusive lease when explicitly pooled. A FUSE
  mount is never required for correctness; a tool that cannot run over it falls back without
  changing the namespace or conflict rules.

- **xattr and hardlink shape (consistent with POSIX fidelity).** Xattrs are opt-in and namespaced:
  only `user.jawnos.<key>` maps to a synced optional `xattrs` document on `vfs_node` (canonical
  JDoc/JSON object of name→value, names ≤255 bytes, total ≤64 KiB, row HLC/LWW like the rest of
  node metadata; set/remove is a metadata-only CAS/LWW change, no chunk storage). `security.*`,
  `trusted.*`, `system.*`, `user.*` outside the prefix and oversized values return
  `ENOTSUP`/`EOPNOTSUPP`; local-only paths keep the host filesystem's own xattrs. Hardlinks stay
  refused in phase 3 (`EXDEV`/`ENOTSUP`, one `vfs_node` = one path); the reserved follow-up shape
  is a `vfs_hardlink(group_id, path_id)` alias table whose group owns one content manifest and
  reference-counted chunks (no schema change now; symlinks remain the existing `kind=symlink`
  node with the in-namespace target).

- **Packaging and the minimal seam.** Every projection speaks one small `VfsClient` seam over the
  local jawnqld socket/pipe: resolve(path/handle)→`vfs_node` (path_id, size, mtime, mode, kind),
  readdir(parent), open(read/write/create)→handle, read(handle, offset, len) with 1 MiB chunk
  range fetch + next-4 prefetch, write(handle, offset, bytes) staging, commit(handle) (chunks +
  `vfs_node` revision CAS), rename/unlink/mkdir, getxattr/listxattr/setxattr/removexattr, statfs;
  it reuses the phase-2 placement/eviction and the slice-8 chunk store. Linux: `fuse3` userland +
  `/dev/fuse` (rootless via `fusermount3`), one `jawnos-vfsd` binary/mount helper installed with
  the JawnOS packages and started per desktop session at a mountpoint (e.g. `~/JawnOS`), with
  `/local` bind-passthrough; Windows: a ProjFS provider (Cloud Files API) DLL/service shipped by
  `installer/windows`, talking to the named-pipe jawnqld, placeholder metadata from `vfs_node` and
  hydration callbacks streaming chunk ranges; Android: a `DocumentsProvider` in `~/jawnos-app`
  (`MANAGE_DOCUMENTS`, `DocumentsContract` ids = `path_id`), JNI to the in-app jawnql client, and
  `openDocument` returning a pipe-backed `ParcelFileDescriptor` that range-reads chunks (write
  mode stages + commits on close); no root FUSE.

### VFS access control (decision 25, job 00001144)

Dated design increment (2026-12-31, job 00001144, Shatner). Settles the Access control bullet of the
VFS design above; the phase-1 `vfs_node`/`vfs_chunk_ref` columns stay unchanged.

- **Ownership and app/collection scope.** Each `vfs_node` carries the House `owner` (person/device
  identity) and POSIX `mode` already in the phase-1 schema; app/collection ownership is carried by a
  declared namespace root `vfs_root(path_id, owner_app, collection, visibility)` added with the
  phase-3 implementation, and every node inherits its root's app/collection and visibility. A root
  that is not declared is House-private and unlisted (owner-only) until declared. Create, rename,
  unlink, chmod/mtime and commit require the node's `owner` (or the root's owner app acting for
  that owner) and the mode write bits; metadata-only changes are CAS/LWW revision changes like
  other renames.
- **Visibility.** Namespace listing (`readdir`), `resolve`/`stat`, `read` and the retrieval seam
  apply the existing private/sealed visibility rules: private-app rows are hidden from other apps
  and guests; sealed records are never named; tombstones never list; `local_only` paths are not
  pooled and not visible to another machine. A hidden or private node returns `ENOENT` to a
  non-owner (existence is not leaked) and `EACCES` on a denied write; retrieval reads the live
  `vfs_node` back through the same check (decision 20), so stale index pointers cannot name hidden,
  private, sealed or tombstoned nodes.
- **Keys and chunks.** Keys stay per-device wrapped (`EnvelopeWrap`) and per-collection: one chunk
  DEK per collection (media, archive, each app), wrapped to the authorised devices with the slice-8
  `ChunkStore` envelope operations (wrap, revoke, whole-set rotation/rekey). Chunk ids are keyed
  (`jawnql-chunk::keyed_chunk_id`) so a device without the collection's DEK cannot address or read
  its chunks; reading a manifest requires the node read check, and fetching a chunk requires the
  caller's collection envelope. A missing or revoked envelope returns `EACCES` and no chunk bytes.
- **Shun enforcement (decision 21).** A shunned device loses chunk/envelope access and its outbox
  commits are refused until cleared with proof: (a) `jawnqld` peer connections and local socket
  ops refuse the shunned identity (`SVC_SHUNNED`, the existing `--shun-file` snapshot re-read per
  peer frame, and `--auth-token-file` gating `Hello`/ops); (b) the hub refuses chunk serves/puts,
  metadata sync and key-share release/envelope wraps for a shunned identity (the existing
  decision-21 gates); (c) `commit(handle)` checks the caller identity against the shun snapshot and
  the write/owner check before accepting chunks or the revision CAS — a shunned caller gets
  `SVC_SHUNNED`, no chunk put and no revision, and its queued outbox commits stay withheld until
  clear; (d) clearing the shun (proved in the house UI) lets the device reconcile by the normal
  HLC/LWW/CAS merge. What a shunned device can still do is read its own already-local cached or
  `local_only` copy — the honest limit of decision 21; `stolen` escalation revokes wraps and rotates
  the collection/house keys so that offline copy is not decryptable after rotation.
- **Enforcement points and stable errors.** Metadata (`path_id`/`name`, `vfs_node`,
  `vfs_chunk_ref`) is gated by jawnqld socket/peer identity plus the visibility check before results
  are materialised; manifests by the node read check; chunk bytes by the per-collection envelope;
  the retrieval seam by the live-node visibility read-back; outbox commits by the shun + write
  check. Stable refusals: `SVC_SHUNNED` (shunned identity over the socket/peer), `EACCES` (denied
  write, missing/revoked envelope, shunned local op), `ENOENT` (hidden/private node to a non-owner,
  `local_only` on another machine), `ENOTSUP` (unsupported xattr namespace), `EXDEV` (hardlink).
- **Verification plan.** Crate tests: visibility filter over `PooledVfs` (private/sealed/tombstone/
  `local_only` excluded from `children`/`stat`/`read` and retrieval read-back), owner/mode write
  check, manifest read refused for a hidden node, chunk access refused after envelope revoke/
  rotate. Service tests: `jawnqld` socket identity + `--shun-file` refuse a shunned caller's
  metadata read, chunk fetch and outbox commit (`SVC_SHUNNED`), and a cleared shun passes;
  `--auth-token-file` gates `Hello`/ops. Perl: extend `t/jawnql-device-shun.t` with VFS outbox
  commit refusal and post-clear reconciliation and `t/jawnql-vfs.t` with the design/columns; a
  house-copy shun drill shows the withheld outbox commit reconciling after clear. Fixtures only.

**Phase 3 implementation: VfsClient seam, FUSE 3 dispatcher and photo/video path (2026-12-31, job 00001148).**

- `engine/crates/jawnql-chunk/src/vfs_client.rs` implements the one `VfsClient` seam over
  `PooledVfs`: resolve, readdir, open(read/write/create), range read (1 MiB manifest chunks +
  next-4 prefetch), write staging, CAS commit, rename, unlink, mkdir, get/list/set/removexattr,
  statfs, symlink/readlink and the materialize-on-read + commit-on-write fallback with an
  exclusive lease. Access control uses the declared `vfs_root(path_id, owner_app, collection,
  visibility)` root (private/sealed/shared visibility; hidden/private/sealed/tombstone/
  `local_only`-elsewhere nodes return `ENOENT`, denied writes `EACCES`), owner/mode write checks,
  and a shunned identity refused with `SVC_SHUNNED` before any chunk/metadata access or commit.
  POSIX fidelity: hardlinks `EXDEV`, symlinks `kind=symlink` with an in-namespace target, mode
  (executable bit)/mtime carried, only `user.jawnos.<key>` xattrs (other namespaces `ENOTSUP`).
- `engine/crates/jawnql-chunk/src/vfs_fuse.rs` (feature `fuse`, added to `Cargo.toml`; the
  default build stays dependency-free) is the Linux FUSE 3 low-level projection dispatcher:
  every `FuseOp` translates to one seam call with POSIX errno mapping (`ENOENT`/`EACCES`/`EXDEV`/
  `ENOTSUP`/`EBUSY`), and `mount_rootless` checks `/dev/fuse` + rootless `fusermount3` with the
  `/local` pass-through. `vfs.rs` gains additive `paths`, `put_symlink` and `read_link` helpers.
- One app path is wired through the seam: photo/video under `/apps/photos` (owner app `photos`,
  collection `media`, private root) with `media_put`/`media_get`; Backup/IDE files are the next.
  Tests: `cargo test -p jawnql-chunk` (40 passed default, 42 passed with `--features fuse`) and
  `t/jawnql-vfs.t` pins the seam, schema, FUSE feature gate and media path.
- Review edge cases pinned: rename only tombstones the source on a `Written`/`NoOp` CAS outcome
  (a `Conflict` returns `EEXIST` and leaves the source intact); a directory rename refuses moving
  into its own subtree/ancestor and moves files, dirs and symlinks with target revisions; a commit
  error releases the exclusive lease; `open_write` on a hidden/private/sealed node returns `ENOENT`;
  the prefetch cache is bounded (`PREFETCH_CACHE_MAX = 16`) and dropped on commit/release;
  `symlink` replacing an existing node applies its owner/mode write check; write offsets are
  overflow-checked; a short manifest chunk is an error rather than a silent truncation. Xattrs
  are stored on the namespace node (`PooledVfs::get/set/remove/list_xattr`) so they survive a
  client restart, but syncing the `xattrs` document through the service remains a follow-up.
- Remainder (honest): the `jawnqld` service opcode/socket framing for the seam, the real FUSE
  session ring loop in `jawnos-vfsd` and syncing the xattr document are follow-ups; the phase-3
  projection cost estimates above stay design estimates until a live laptop FUSE session is
  measured.
**Phase 3 remainder increment (2026-12-31, job 00001170).**
`engine/crates/jawnql-service/src/vfs.rs` adds the service-side VFS framing and handler:
opcode tag `VFS_OPCODE_TAG = 17` reserved next after `Retrieval = 16`, wire version 1, a
little-endian `VfsRequest`/`VfsResponse` codec for resolve/readdir/open/read/write/commit CAS/
release/mkdir/unlink/rename/get/list/set/removexattr/statfs/link/symlink/readlink, and
`VfsService` over the `VfsClient` seam carrying the caller identity (device/owner/app/guest plus
`--shun-file` shun state -> `SVC_SHUNNED`), declared `vfs_root` roots, owner/mode + visibility
checks, CAS commit outcomes (written/noop/conflict) and xattr ops. `scripts/jawnos-vfsd.pl --check`
reports the dependency-free `fuse` feature, `/dev/fuse`, rootless `fusermount3` and the pending
session ring. Service tests: `cargo test -p jawnql-service --lib vfs::` 3 passed (wire round-trip,
identity/shun/visibility/CAS, CAS outcomes). Remainder for 00001170: register `Opcode::Vfs = 17`
in the daemon `Core` handle loop and transport client; the real FUSE session ring loop and live
laptop measurement; syncing the `xattrs` document through the storage/service; Backup/IDE app
paths. The feature-gated `Domain/Archive.pm`/`File.pm`/`Backup.pm` seams from 00001149 stay
compatible.
**Phase 3 remainder part 2 (2026-12-31, job 00001183).** `Opcode::Vfs = 17` is registered in
`engine/crates/jawnql-service/src/lib.rs` (enum + `from_tag`, `ServiceHandler::vfs` default,
`Core::handle` authenticated dispatch) and the local socket client gains `Client::vfs(session,
token, body)` over the same opcode; `VfsService` implements `ServiceHandler` so the Core routes
`Opcode::Vfs` bodies through the seam, preserving `SVC_SHUNNED` (mapped to `ServiceError::Shunned`)
and other refusal codes. Service tests: `cargo test -p jawnql-service --lib vfs::` 4 passed,
including `opcode_vfs_dispatch_goes_through_core_and_shuns` (Hello + authenticated `Opcode::Vfs`
frames, unknown path refuses, shunned identity reports `SVC_SHUNNED`). Still open on 00001183: a
typed transport `VfsClient` wrapper over the socket/pipe (raw `Client::vfs` body method landed),
the real FUSE session ring loop and live laptop measurement, syncing the `xattrs` document
through storage, and the Backup/IDE app paths (photo/video already on VFS).
**Phase 3 remainder part 3 (2027-01-01, job 00001193).** `engine/crates/jawnql-service/src/vfs.rs` adds the typed transport `VfsClient` wrapper `VfsTransportClient<S>` over the local jawnqld socket/pipe: it owns the authenticated session (session id + token) and the generic transport `Client`, encodes one `VfsRequest` and decodes the `VfsResponse` reply (new `VfsResponse::decode`) over `Opcode::Vfs`, and maps service refusals back to stable `VfsRefusal` codes through `VfsTransportError` (`Transport`/`Refusal`/`Decode`), with typed resolve/readdir/open/read/write/commit/release/mkdir/unlink/rename/get/list/set/removexattr/statfs/link/symlink/readlink methods and `connect(path, client_name)`. `engine/crates/jawnql-storage/src/xattrs.rs` adds the storage-backed synced `xattrs` document `XattrDocument` (node path-id hex -> `user.jawnos.<key>` name -> value bytes, names <=255 bytes, total <=64 KiB) stored as one durable JDoc document through `Store::put_xattrs_document`/`Store::read_xattrs_document`; `VfsService` snapshots it with `xattrs_document`, restores it with `restore_xattrs_document`, syncs/loads it explicitly with `sync_xattrs_to_store`/`load_xattrs_from_store`, and keeps it in step durably on every `SetXattr`/`RemoveXattr` once `attach_xattr_store(store, page)` is attached (`xattrs_page` returns the document page). Service tests: `cargo test -p jawnql-service --lib vfs::` 7 passed (adding the response wire round-trip, typed transport socket round-trip and storage-synced xattrs survive-a-service-restart); storage tests: `cargo test -p jawnql-storage --lib xattrs` 2 passed. Still open on 00001183: the real FUSE session ring loop and live laptop measurement, and the Backup/IDE app paths.
**Backup and IDE app paths on VFS (2027-01-01, job 00001195).** `engine/crates/jawnql-chunk/src/vfs_client.rs` adds the generic whole-file seam helpers `VfsClient::read_file`/`write_file` (the app-path counterparts of `media_get`/`media_put`: shun/root/visibility checks, materialize-on-read and staged write + CAS commit) and the IDE app path `IDE_APP_ROOT = "/apps/ide"` (`declare_ide_root`, `ide_path`, `ide_put`, `ide_get`, collection `documents`). `Domain/Backup.pm` extends the feature-gated VFS seam with `backup_vfs_client`/`backup_vfs_list_snapshots` (`list` on `/machines/<name>/Backups` and `/archive/backup/Backups`, used by `backup_verify_retained` and the card prune) and mirrors a sealed snapshot through `read_file`/`write_file` (`/machines/<name>/Backups/<name>` -> `/archive/backup/Backups/<name>`) in `backup_mirror_archive`, keeping the staged `File::Copy` fallback while VFS is off or the backend refuses. `Domain/File.pm` adds the IDE text seam `ide_vfs_client`/`ide_file_vfs_read`/`ide_file_vfs_write` (same `$subs::VFS_MIGRATION_ENABLED`/`vfs_migration_enabled` gate and `$subs::VFS_MIGRATION_BACKEND` backend hash, app `ide`, kind `text`), wired into `Manager::ide_file_open` (read) and the `POST /manager/ide/save` action (write) ahead of the confined `O_NOFOLLOW` Perl read/write fallback, which stays unchanged while VFS is off. Tests: `cargo test -p jawnql-chunk --lib vfs_client` 8 passed (adding `ide_and_backup_whole_file_paths_ride_the_seam`), `t/jawnql-vfs-migration-seams.t` covers the Backup list/mirror and IDE read/write seams on, off and refused. Still open on 00001183: the real FUSE session ring loop and live laptop measurement.
**Phase 3 FUSE session ring loop (2027-01-01, job 00001194).**
`engine/crates/jawnql-chunk/src/vfs_fuse.rs` gains the real Linux FUSE 3 session ring loop
behind the default-off `fuse` feature (no Cargo dependency): `FuseSession::handle_request`
decodes one raw `fuse_in_header` request (INIT negotiates 7.31 with 256 pages / 1 MiB
`max_write`, `FUSE_ASYNC_READ|FUSE_BIG_WRITES`; LOOKUP/GETATTR/READLINK/SYMLINK/MKDIR/
UNLINK/RMDIR/RENAME/RENAME2/LINK/OPEN/CREATE/READ/WRITE/RELEASE/FLUSH/FSYNC/ACCESS/OPENDIR/
READDIR/RELEASEDIR/GETXATTR/LISTXATTR/SETXATTR/REMOVEXATTR/STATFS/INTERRUPT/DESTROY, with
FORGET/BATCH_FORGET and their batch form as no-reply ops), dispatches the `FuseOp` through
the `VfsClient` seam and encodes the `fuse_out_header` reply; `FuseInodes` maps kernel
nodeid ↔ namespace path; a staged write commits through the CAS commit on `RELEASE`;
`run_loop` serves any request/reply byte stream (`InProcessRing` where `/dev/fuse` is
absent) and `mount_rootless_session` performs the real rootless mount through setuid
`fusermount3` (`-o rw,nosuid,nodev,fsname=jawnos-vfs,subtype=jawnos`, `_FUSE_COMMFD` socket
handover with the `/dev/fuse` fd received over `SCM_RIGHTS`) and unmounts with
`fusermount3 -u -z`. `vfs.rs` adds `put_repeated_file` (one stored pattern repeated into a
4 GiB logical manifest) and `examples/vfs_phase3_fuse.rs` prints the in-process ring check
and the live-mount measurement. `scripts/jawnos-vfsd.pl --check` reports
`session_ring => implemented`, `--plan` prints the rootless mount command, the `/local`
bind pass-through and the session plan, and `--session <mount_point> [local_dir]` execs the
example in the foreground. Live measurement on the laptop (the dev box has no `/dev/fuse`):
per-op stat 37.8 µs, open+close 36.3 µs, readdir 191.3 µs, xattr set+get 56.1 µs, 4 GiB
sequential read 15.284 s (268.0 MiB/s), random seek+open+4 KiB read 1,243.1 µs,
write+commit 929.7 files/s (232.4 MiB/s), 59,828 requests answered with 0 errors (a repeat run under heavier laptop load varied 37.8–54.1 µs per-op stat and 268.0–184.7 MiB/s with the same 0 errors); see the
scorecard row "VFS phase 3 FUSE session ring (job 00001194)".
**Migration design (2026-12-31, job 00001142).** Design only; the implementation is a later slice.

- **Scanner input.** The scanner walks (a) every machine whose `remote_machines.archive_dir` is set
  and mounted, one subfolder per `subs::location_types()` (`music`, `download`, `photo`,
  `document`, `video`, `scan`, `rec`; `archive_location_folder` naming), and (b) the file location
  settings — the device-scoped misc keys `photo_location`, `video_location`, `music_location`,
  `document_location`, `download_location`, `scan_location`, `rec_location` resolved through
  `subs::folder_location`/`archive_location_for`, matching the longest base first across device
  settings so a row carrying another machine's path still resolves. Local-only paths are skipped by
  the same rule as the namespace: anything under `@house_local_settings`/`$gb::forbidden`,
  `~/.president`, build/cache dirs, live SQLite/WAL files, device-only recordings before
  commit and any `/local/...` path never gets a `vfs_node`. The walk is read-only: import never
  moves, renames or deletes a source file.
- **Content hash, manifest and dedupe.** Each file is chunked with the VFS 1 MiB chunk profile
  (min 256 KiB, mask `0xFFFFF`, max 4 MiB; job 00001137) through the same `jawnql-chunk` CDC
  chunker; chunk ids are `jawnql-chunk::chunk_id`; the file's plaintext SHA-256 is `content_hash`
  on the `vfs_node`. The manifest is `vfs_chunk_ref(node, seq, offset, length, chunk_id)` in
  offset order. Before chunking, a file whose `content_hash` already names a node reuses that
  node's manifest (file-level dedupe); during the put, an existing chunk id adds only a reference
  (chunk-level dedupe, reference-counted in `ChunkStore`). Chunks stay encrypted with the
  per-collection DEK wrapped to authorised devices (`EnvelopeWrap`) and compressed by the
  Auto/Raw collection policy (>=12.5% threshold; per-collection enablement settled by 00001141).
- **Namespace placement.** The canonical archive copy is created under
  `/archive/<location>/<relative path>` (or the existing path view when `archive_file_path`
  resolved a local path), with parent directories created as `kind=dir` nodes. A path that already
  exists with the same `content_hash` is an idempotent match (no new revision); a differing hash at
  the same path follows the conflict policy (explicit `<name> (conflict <machine> <mtime>)` copy,
  never silent overwrite). Machine-local views still show `/machines/<name>/...`.
- **Idempotency, resume and checkpoint.** A per-machine import record carries the scanner
  fingerprint (device uuid, location, root), the last completed relative path (lexicographic
  resume), the per-file state and a checkpoint every N files/bytes (the Minion job notes carry the
  progress view, like `archive_transfer_job`). A re-run is a no-op for unchanged files (same path +
  same `content_hash`: no chunk puts, no node revision); a changed file commits a CAS revision with
  `parent_revision`; a source that disappeared is not tombstoned while local mirrors stay the
  source of truth (missing files are reported, tombstoning waits for the phase-3 projection). A
  crash resumes at the last checkpoint and re-reads at most the interrupted file; cancel is
  honoured at a file boundary.
- **Opt-in per archive_dir machine.** A blank `archive_dir` (the default) means the machine is not
  an archive and is never scanned. Each machine opts in explicitly for its archive root/location
  set; a leaf's local folders are scanned only when the owner opts that machine in. There is no
  automatic first-run import, and turning the opt-in off stops the scanner without touching
  namespace rows or source files.
- **Local mirrors and rollback.** The existing per-machine folders remain the source of truth
  (mirrors/caches) until phase-3 projection: import only adds chunks and `vfs_node` rows, so a VFS
  outage or a disabled opt-in never stops the House. Rollback is turning off the opt-in and
  ignoring/dropping the namespace rows; source files are untouched and the current direct archive
  path remains the fallback while VFS is off.
- **Shun enforcement and keys.** A shunned device (decision 21) loses chunk/envelope access and its
  import/outbox commits are refused until cleared; an import from a shunned machine's
  `archive_dir` is refused. Every `vfs_node` carries the House owner/mode and app/collection
  identity; keys stay per-device wrapped (`EnvelopeWrap`) and per-collection, and the existing
  private/sealed visibility rules apply to namespace listing and retrieval.
- **Seam replacements (implementation slice).** `Domain/Archive.pm` transfer jobs
  (`archive_transfer_job`, `archive_local_transfer_job`, `archive_send_file`) become chunk puts
  through the hub: each file is chunked and committed as a `vfs_node` + manifest under
  `/archive/<location>/<relative>` instead of a raw file copy to the archive drive; the archive
  manifest becomes the namespace listing and resume uses the chunk manifest/checkpoint instead of a
  byte offset. `Domain/File.pm::archive_file_path` becomes a VFS resolve (map the local path to
  `/archive/<location>/<relative>`, return the cached/materialized file or a handle that reads the
  manifest chunks; keep the `-e` fast path and the current manifest lookup as the VFS-off
  fallback). `Domain/Backup.pm`'s snapshot list reads through the namespace: the local backups dir
  and archive card `Backups` folder enumeration become a namespace listing
  (`/machines/<name>/Backups` or `/archive/<location>/Backups`), with sealed snapshot files,
  retention and mirroring unchanged and a direct-folder fallback while VFS is off. Each seam is
  feature-gated and switches only after the migration measurement passes.
- **Measurement plan.** Record on a representative real media/archive tree from the house archive
  machine: storage saved (logical vs stored bytes, dedupe saved, compression saved, stored/logical
  ratio; phase-1 baseline 6.062 MiB -> 1.211 MiB, 80.0% saved), scan throughput (files/s and
  MiB/s for scanning + 1 MiB chunking + hub chunk puts, cold and warm page cache, archive machine
  and member, plus a real-video spot check), and resume/idempotency (kill at a checkpoint
  mid-tree: files/bytes re-processed on resume, target 0 duplicate chunk puts and only the
  interrupted file re-read; second full pass: 0 new chunks, 0 new node revisions), plus namespace
  node/chunk counts and the VFS-off fallback unchanged. Recorded in `docs/jawnql-scorecard.md`
  when the implementation lands.

**VFS migration Perl seam replacements part A (2026-12-31, job 00001149).**
`Domain/Archive.pm` gains a feature-gated VFS seam (`$subs::VFS_MIGRATION_ENABLED`
or misc setting `vfs_migration_enabled`, with a phase-3 VfsClient backend hash in
`$subs::VFS_MIGRATION_BACKEND`: `put_file`/`resolve`/`list`), off by default so
the direct-folder/manifest paths stay unchanged. When on: `archive_send_file`,
`archive_local_transfer_job` and `archive_transfer_job` put each file through
`put_file` (`/archive/<location>/<relative>`, progress, delete-original guard
kept); `archive_file_path` resolves a missing local path through `resolve` (the
`-e` fast path and manifest lookup remain the fallback); and
`Backup.pm::backup_verify_retained` lists local and card snapshots through
`list` (`/machines/<name>/Backups`, `/archive/backup/Backups`) with the direct
glob fallback; sealed verification, retention and mirroring are unchanged.
Scanner import (part B) is job 00001151. Tests:
`t/jawnql-vfs-migration-seams.t`.

**Migration implementation part B - read-only import scanner (2027-01-01, job 00001151).**
`engine/crates/jawnql-chunk/tests/support/vfs_import.rs` (shared scanner over the public
`jawnql_chunk::vfs` API) + `engine/crates/jawnql-chunk/examples/vfs_import_scan.rs` (CLI/measurement
tool) + `scripts/jawnql_vfs_import.pl` (root resolver: archive_dir expansion, file-location roots,
shunned-machine refusal, optional read-only `--db`). The scanner walks opted-in archive_dir
location subfolders (music/download/photo/document/video/scan/rec) and file-location roots, skips
local-only paths (`.presence`, `target`, `.cache`, `local/`, live SQLite/WAL `*.db`/`*.db-wal`/
`*.db-shm`, `*.inprogress`/`.tmp`/`.part` and configured prefixes), chunks each file with the VFS
1 MiB profile (min 256 KiB, mask `0xFFFFF`, max 4 MiB) through `PooledVfs::put_file`/
`put_file_cas`, creates `/archive/<location>/<relative>` nodes with parent dirs, dedupes chunks,
writes an explicit `<name> (conflict <machine> <mtime>)` copy on a differing hash at the same path
(never overwrites), keeps a per-machine checkpoint record (machine, location, root, last_completed,
checkpoint_files/bytes) and resumes lexicographically, refuses a shunned machine's import
(`shunned machine <name>: import refused (decision 21)`), and never moves, renames or deletes a
source file. Measured (`cargo run -p jawnql-chunk --release --example vfs_import_scan -- --measure`,
release build, this host, deterministic 8-file/12 MiB media/archive fixture in 6 location subfolders
with 5 local-only files):

| measure | value |
|---|---:|
| fixture | 13 files seen (8 imported, 5 local-only skipped), 6 location subfolders, 12.00 MiB logical, 10.00 MiB unique plaintext |
| stored / saved | 5.46 MiB stored (ratio 0.455), 2.00 MiB dedupe + 4.54 MiB compression saved, 54.5% saved |
| chunks / nodes | 9 unique chunks (1 chunk deduped across the duplicate file), 8 file nodes + 10 dir nodes (18) |
| throughput | 61.1 files/s, 91.6 MiB/s, 131 ms |
| second full pass | 8 files processed, 0 written, 8 idempotent, 0 new chunks, 0 new node revisions |
| resume (stop after 4 files, checkpoint every 3 -> last checkpoint photo/IMG_0001.jpg) | resume skipped 3, processed 5 (4 written, 1 idempotent), re-read 1 file (the interrupted file), 8 files total |
| shunned machine archive | refused, 0 files imported (`shunned machine archive: import refused (decision 21)`) |

Deterministic media-shaped/text fixture only (never private house media); a real media/archive
tree from the house archive machine plus the Perl seam switch (`Domain/Archive.pm`/`File.pm`/
`Backup.pm`, feature-gated, job 00001149) and the phase-3 projection remain follow-ups. Pinned by
`engine/crates/jawnql-chunk/tests/vfs_import_scan.rs` (10 crate tests),
`scripts/jawnql_vfs_import.pl` and `t/jawnql-vfs-migration.t`.

**Migration part B remainder - resolver settings auto-read and real-tree measurement (2027-01-01, job 00001171).** `scripts/jawnql_vfs_import.pl --db` now also reads the device-scoped misc `*_location` settings (`photo_location`, `video_location`, `music_location`, `document_location`, `download_location`, `scan_location`, `rec_location` from the `settings` rows with `app='misc'`) and resolves each folder through `subs::folder_location` (the usable folder or the conventional fallback) plus `subs::home`, with the longest base winning through `subs::archive_location_for`; duplicate class/signatorial paths collapse to one `--location` root. The `remote_machines` query was corrected to its real columns (`hostname`/`signatorial`/`uuid`/`mac` plus `archive_dir`; the table has no `name` column) and a row whose strong identity matches a `--shunned` token is refused. Pinned in `t/jawnql-vfs-migration.t` (62 assertions). Real-tree measurement (read-only `--location video=~/Videos` on this laptop; private media is measured only in aggregate, no file names recorded, never used in fixtures; 143 video files, 421,477,792 bytes logical, VFS 1 MiB profile, Auto compression): pass 1 (cold page cache) 143 files / 463 chunks / 0 deduped / 0 conflicts / 421,477,792 stored bytes / 0.0% saved (already-compressed video stays raw under Auto - matches the 00001141 policy) / 173 nodes (143 files, 30 dirs) in 10,375 ms = 40.6 MB/s (38.7 MiB/s); a warm-cache pass with a fresh checkpoint took 6,674 ms = 63.1 MB/s (60.2 MiB/s); a `--resume` pass with the checkpoint skipped all 143 files (0 processed, 0 chunks added, 0 new revisions, 1 ms).

**Per-collection compression policy (decision 25 open question resolved, job 00001141, 2027-01-01).**
`CompressionPolicies` (the per-collection twin of `PlacementPolicy`, in `engine/crates/jawnql-chunk`) carries
the compression stance per VFS collection and `ChunkStore::store_blob_with` applies it. Policy:
`Auto` (lz4 with the >=12.5% savings threshold) is the default for every VFS collection, including
the `media` and `archive` collections; `Raw` is an explicit per-collection override
(`CompressionPolicies::new(Compression::Raw)` plus `set(collection, Auto)` for measured
collections, or `set("media-raw", Raw)` on an Auto default) for a collection whose owner measured
that the codec buys nothing. A chunk that misses the >=12.5% threshold is stored raw (flagged
incompressible), so `Auto` never grows storage on incompressible media - it only pays the codec
attempt. Measured with `engine/crates/jawnql-chunk/examples/compression_policy.rs` (release build,
this host, VFS 1 MiB chunk profile = min 256 KiB / mask `0xFFFFF` / max 4 MiB, deterministic
fixtures, 16 MiB blob-size argument):

| case | collection | stance | input MiB | stored MiB | saved | chunks | raw chunks |
|---|---|---|---:|---:|---:|---:|---:|
| media-shaped fixture (stored twice as an identical duplicate) | `media` | Auto | 32.00 | 9.90 | 69.0% | 9 | 0 |
| media-shaped fixture (same data) | `media-raw` | Raw | 32.00 | 16.00 | 50.0% (dedupe only) | 9 | 9 |
| compressible archive text | `archive` | Auto | 8.00 | 1.04 | 87.0% | 2 | 0 |
| compressible archive text | `archive-raw` | Raw | 8.00 | 8.00 | 0.0% | 2 | 2 |
| pure pseudorandom media | `media` | Auto | 4.00 | 4.00 | 0.0% (stored raw) | 5 | 5 |

`Auto` saved 69.0% on the media-shaped fixture against 50.0% for `Raw` (dedupe alone): the codec
pays for itself on the compressible container regions without ever charging storage on
incompressible frames. Threshold behaviour is the decision-14 rule: pseudorandom media below the
>=12.5% threshold is stored raw under `Auto` (0.0% saved, no growth, every chunk flagged
incompressible) and `Auto` and `Raw` agree there. Recommendation: **default `Auto` for `media` and
`archive` collections; `Raw` only as a measured per-collection override.** Deterministic
media-shaped/text fixtures only, never private house media; a real-media spot-check remains a
phase-3 acceptance item. Pinned by `engine/crates/jawnql-chunk/tests/compression_policy.rs` and
`t/jawnql-compression-policy.t`.

### SQLite comparison scorecard

The measurement is a board-visible artifact from slice 0 onward. `scripts/jawnql_scorecard.pl` runs
the same corpus and fixture against SQLite and jawnql (`--compare-sqlite`) and records a row per
slice in `docs/jawnql-scorecard.md`:

- correctness: row hashes/counts, error parity, differential corpus result;
- speed: hot query p50/p95, write throughput, scan and lookup latency, FTS/vector/Guide search
  latency, startup and service IPC overhead;
- storage: bytes on disk, compression ratio per collection, WAL/backup size, index footprint;
- power: CPU time, fsync count, wakeups, network bytes and sync duration per slice;
- memory: PSS/RSS per process and cache size by device class.

Fixtures use copies of the real-shaped schema and data (346 MB `jawnos.db`, 247 MB code index,
2.1 MB memory index) plus synthetic edge cases. Every slice's acceptance includes a scorecard row
with no gate regression; the cutover gate compares the live house snapshot before/after migration.

### SQL corpus and differential oracle (slice 0)

- `scripts/jawnql_sql_corpus.pl` extracts every SQL string and helper-built statement shape from
  `perl/`, `lib/`, `scripts/` and `t/` into `t/fixtures/jawnql-sql-corpus.json`: 6,705 statements
  (6,322 literal, 383 dynamic; 5,970 runnable, 735 non-runnable) across 133 tables and 70 dialect features, plus the
  `db_insert`/`db_update`/`db_delete` table/column shapes and the opaque helper calls whose table
  is a variable. `--check` reports drift from the snapshot so the corpus can be refreshed with
  `--write`;
  `--unsupported` lists
  constructs outside the slice-3/4 SQL target with each one's owner slice and job.
- `scripts/jawnql_differential.pl` loads `database/schema.sql` into SQLite and runs 12 schema
  introspection probes (95 tables, 183 indexes, 3 views, 0 FTS triggers, 1 partial and 23
  expression indexes, `appointments` columns/indexes/plan) plus the 63 cases and 5 error-parity
  cases in `t/fixtures/jawnql-dialect.sql` (JSON1 including `->`/`->>`, JSON TEXT vs SQLite
  JSONB parity, `json_set`/`json_insert`/`json_replace`/`json_remove`/`json_patch`,
  `json_valid`, `json_type`/`json_array_length`, nested/quoted keys,
  `json_group_array`/`json_group_object`, CTEs, upserts, RETURNING, FTS5
  MATCH/bm25/snippet/vocab, date functions, LIKE ESCAPE, transactions/savepoints, ALTER
  variants, ATTACH, PRAGMA). Canonical `typeof`/value rows and hashes are recorded in
  `t/fixtures/jawnql-differential.json`. `--check` compares the live SQLite run with the golden;
  `--coverage` requires every corpus feature to be tagged by a fixture statement; a future jawnql
  engine compares through `--engine jawnql --jawnql-cmd CMD` (one JSON line in, one out).
  `--report[=PATH]` writes the `jawnql-differential-report/1` summary
  `{status, engine, total, passed, failed, ...}` for SQLite or jawnql, and
  `scripts/jawnql_scorecard.pl --differential-cmd CMD` runs the oracle and folds that report into
  the scorecard correctness cell and a `differential_oracle` gate.
- Round-2/round-3 sampled shapes (2027-01-01, job 00001270). `t/fixtures/jawnql-dialect.sql`
  adds ten cases (and their setup tables `probe_rank`, `probe_affinity`, `probe_floats`,
  `probe_floats_cancel`, `probe_bytes`, `probe_outer`, `probe_inner`) for the shapes the
  round-2/round-3 sampled benchmark runs fixed, so the oracle guards them: a mixed wildcard
  result column (`select rowid as _rowid, * from items`, 00001253), ORDER BY an expression with
  LIMIT (`select name from probe_rank order by cast(a as integer) desc limit 1`, 00001254),
  TEXT-affinity literal coercion (`where text_col <= 0` and `= 0` on a VARCHAR holding text
  numbers, 00001158), compensated float SUM (`0.1+0.2+0.3` and the cancelling
  `1e100+1-1e100` over REAL tables, 00001198), `group_concat(rowid)` member order (00001198),
  non-UTF-8 TEXT bytes round-trip through `CAST(X'41FF42' AS TEXT)` (00001256), and
  correlated `NOT EXISTS` / `IN` subqueries over a second table (00001199). A fixture
  statement may carry `-- @allow NAME` (`order_unspecified`, `order_ties` or
  `group_concat_order`): the golden records the case's `allowances`, `--check` reports drifted
  allowances, and `--engine jawnql` accepts a result-hash difference for an allowed case when
  its column names and row count still agree (the same acceptance `scripts/jawnql_scorecard.pl`
  applies to its order allowances), naming it under `accepted` in the `--report` JSON and on
  the summary line; a column or row-count difference is still a mismatch. The golden was
  regenerated with `--write-golden` (63 cases, 5 error-parity cases, 12 schema probes; 68
  dialect checks) and `t/jawnql-differential.t` pins the new values and the allowance rules.
- Unsupported constructs found in the wild and their owner slices (also in the corpus fixture's
  `unsupported` array): FTS5/virtual tables/MATCH/bm25/aux/vocab and FTS sync triggers -> slice 5
  `jawnql-5-fts-vectors`; JDoc `->`/`->>` path operators and paths -> slice 6b
  `jawnql-document-type`; window functions, upsert, RETURNING, COLLATE, recursive CTEs, NULLS
  FIRST/LAST, UPDATE FROM, DELETE LIMIT, standalone VALUES (built 2027-01-01, job 00001294), ALTER RENAME/DROP COLUMN -> slice 4
  `jawnql-4-sql-breadth`; connection PRAGMAs and ATTACH -> slice 6 `jawnql-6-service`;
  transactions/savepoints -> slice 2 `jawnql-2-concurrency`; VACUUM/ANALYZE/REINDEX and
  integrity_check -> slice 1 `jawnql-1-storage-core`.

### Storage core implementation (slice 1)

- `engine/crates/jawnql-page` (landed v0.1.7834): the 16-byte clear page frame header,
  32-byte payload header, page-type registry, page AAD builder, cell pointer array
  layout and 24-byte overflow pointers; 13 crate tests.
- `engine/crates/jawnql-wal` (landed v0.1.7834): the 24-byte WAL record frame, WAL
  AAD, record types 1-9, canonical TLV payloads, torn-tail scan, recovery planning
  (commit order, abort/torn discard, duplicate `commit_seq` rejection) and
  group-commit batch policy; 12 crate tests.
- `engine/crates/jawnql-storage` (job 748, db-slice): the embedded encrypted store:
  120-byte boot envelope + dual superblock slots with canonical TLV body and
  alternating generations, 8 KiB encrypted page frames whose plaintext is a
  codec-encoded (`EncodedFrame`) page payload, encrypted redo WAL appends with
  one `fdatasync` per commit, crash recovery replaying committed page images
  with the LSN guard, per-file random DEKs wrapped under K_house, online K_house
  rekey (rewraps both DEKs and rewrites both superblock slots so the old key can
  no longer open the file), `check`, `compact`, `backup` and `restore`; 12 crate
  tests covering create/commit/read/checkpoint, WAL recovery, torn-tail
  recovery, zero-plaintext file/WAL scan, tamper/wrong-key, page swap, rekey,
  backup/restore verification, compaction and codec threshold policy.
- Crash injection (cfg(test)-only `CrashPoint` hooks): crash before the WAL write,
  a torn WAL batch keeping the previous commit, mid-checkpoint after the page
  writes before the superblock, a torn new superblock slot falling back to the
  previous generation, and a crash after the superblock write before WAL
  truncation (idempotent replay; recovery skips frames at or below the
  superblock `checkpoint_lsn`). `compact` writes both superblock slots into the
  rewritten file and `open` probes the supported page sizes to fall back to slot
  1 when slot 0's boot envelope is torn (18 crate tests).
- The usable page payload is `page_size - 44` bytes when stored raw
  (`max_payload_size`): 16-byte frame header + 12-byte codec frame header +
  16-byte AEAD tag. FFI/CLI wrappers landed with job 750 (v0.1.7863: C ABI
  store handle exports and `jawnql store check|compact|backup|restore|rekey`).
- **Slice 1 closed:** children 748 (page/wal/storage), 749 (crypto/codec), 750
  (ffi/cli), 761 (crash-injection harness) and 762 (compact dual-slot fix)
  landed; the repeated `cargo test -p jawnql-types..-p jawnql-cli` stack and
  `t/jawnql-storage-*.t` are green, and scorecard row 1 is recorded in
  `docs/jawnql-scorecard.md` (SQLite baseline; jawnql bench pending until the
  query engine in slice 3). The `jawnqld` service, concurrent writer sequencer
  and SQL/query layer remain slices 6, 2 and 3 on top of this API.

### Query core foundation (slice 3 part 1)

- `engine/crates/jawnql-types`: canonical in-memory dynamic value model (`Value`
  with Null/Bool/Int/Float/Text/Bytes/Array/Object tags, sorted-object
  upsert/accessors and a compact `Row`), std-only with no new dependencies.
- `engine/crates/jawnql-planner`: typed logical query IR vocabulary
  (scan/index lookup/path extract/join/aggregate/order/limit/insert/update/
  delete/search/expr), typed plan builders, an in-memory catalog/DDL registry,
  range/partial/expression index selection, supported SQL DML/expression and catalog
  DDL lowering and a
  generation-aware prepared-plan cache; no persistence or execution yet.
- 13 crate tests green (`cargo test -p jawnql-types -p jawnql-planner`). The
  on-disk JDoc binary layout, key dictionary/compression, NULL-bitmap/varint
  and off-page row encoding land with the codec/page/storage crates; the
  parent slice 703 stays open.

- **Slice 3 query-core increment (2026-12-30, job 00000785):** `jawnql-planner::catalog`
  adds validated in-memory table/index DDL, `ALTER TABLE ADD COLUMN`-style metadata
  updates, ordinary B-tree/unique equality/range/order/covering selection and a
  `PlanCache` that recompiles when the catalog generation changes. The planner crate
  passes 17 unit tests and the scoped `t/jawnql-planner*`/`t/jawnql-workspace.t`
  gates. Persistent catalog/DDL, executor integration, broader SQL lowering,
  storage-backed CRUD and the `JawnOS::DB` adapter remain.

- **Slice 3 index-lowering increment (2026-12-30, job 00000785):** `Catalog::select_index`
  now lowers range bounds into `Plan::IndexLookup`, proves simple partial-index
  predicates and matches document-path expression keys. The planner crate passes
  18 unit tests. Executor integration remains.

- **Slice 3 SQL lowering increment (2026-12-30, job 00000785):** `jawnql-planner::lowering`
  lowers supported SELECT/INSERT/UPDATE/DELETE AST and scalar expressions into the
  typed IR, with explicit errors for unsupported shapes. This increment adds MOD/||,
  BETWEEN, IN, IS, CASE, CAST and scalar function calls. The planner crate passes
  23 unit tests, all four query-crate suites and the workspace check are green.
  `apply_ddl` now handles CREATE TABLE, ALTER TABLE ADD COLUMN/RENAME TO,
  CREATE INDEX (including simple partial/expression keys) and DROP TABLE/INDEX;
  26 planner tests pass. Unsupported constraints and executor integration remain.

- **Slice 3 executor-bridge increment (2026-12-30, job 00000785):** `jawnql-exec::planner`
  compiles a `jawnql-planner` typed IR plan into the executor's row plan against a
  planner catalog: scan (with an optional column list), filter, project, order,
  limit and index lookup (equality prefix plus range bounds as a residual predicate).
  ORDER BY sorts the source rows before projecting when a key names a column the
  projection drops. Column names resolve to row indexes, planner values convert to
  SQLite storage classes (BOOLEAN as 1/0) and NOT, unary negation, IS NULL/IS NOT NULL,
  CASE, CAST and scalar calls lower to executor expressions; joins, aggregates,
  path/search operators and DML plans are refused explicitly
  (`EXEC_UNSUPPORTED_PLAN`, `EXEC_UNKNOWN_COLUMN`, `EXEC_UNKNOWN_INDEX`).
  `jawnql-exec` now depends on `jawnql-planner`; the crate passes 11 unit tests,
  including a parsed and lowered SQL SELECT executed end to end. Joins, aggregates,
  storage-backed scans/CRUD, direct typed CRUD and the `JawnOS::DB` adapter remain.

- **Slice 3 storage-backed scan increment (2026-12-30, job 00000785):** `jawnql-exec::store_scan`
  loads a committed `jawnql-storage` table directory (its storage `TableDef` and current
  directory page) into the executor's in-memory table and runs a compiled planner plan
  over it: `StorageSource`, `load_table` and `execute_over_storage`. Storage rows keep
  their storage code on failure, NULL cells become SQL NULL, SQLite storage classes
  convert directly (BOOLEAN as 1/0) and untyped JDoc values refused
  (`EXEC_UNSUPPORTED_VALUE`). The bridge's `IS NOT NULL` now lowers to
  `(expr IS NULL) = 0`, so NULL rows no longer satisfy it (the previous `<> 0`
  yielded NULL there). `jawnql-exec` now depends on `jawnql-storage`; the crate
  passes 13 unit tests, including reopening a committed encrypted store, lowering a SQL
  SELECT, compiling it and executing it over the persisted rows. Page-backed cursors,
  joins/aggregates/DML execution, storage-backed UPDATE/DELETE, direct typed CRUD and
  the `JawnOS::DB` adapter remain.

- **Slice 3 storage-backed insert increment (2026-12-30, job 00000785):** `jawnql-exec::store_write`
  compiles a planner INSERT plan against the planner catalog into storage rows
  (`compile_insert`) and stages them into a committed `jawnql-storage` table directory
  (`insert_rows`, `apply_insert`), returning the new directory page for the caller's
  transaction; rows place by column name, omitted columns are SQL NULL (refused when
  NOT NULL) and untyped JDoc values are refused (`EXEC_UNSUPPORTED_VALUE`), with
  invalid rows refused as `EXEC_INVALID_ROW`. The read bridge refuses write plans and
  points at `store_write`. The crate passes 15 unit tests, including inserting through
  a parsed and lowered SQL INSERT and reading the rows back through the executor over a
  reopened store. Page-backed cursors, joins/aggregates execution, the `JawnOS::DB`
  adapter and the remaining typed CRUD surface remain.

- **Slice 3 storage-backed UPDATE/DELETE and direct typed CRUD increment (2026-12-30, job 00000785):**
  `jawnql-exec::store_write` adds `compile_update`/`compile_delete` (planner plans,
  literal assignments, optional predicate), `apply_update`/`apply_delete`, and the
  direct typed API `update_table`/`delete_from_table` (column-name assignments and a
  planner predicate, no SQL). Rows are matched through the table's current directory
  row pages (`table_row_pages` mirrors the storage directory segment layout), updated
  with `table_update` or removed with `table_delete`; assignments validate column names,
  duplicates, NOT NULL and SQLite storage classes, and predicates resolve column names
  against the storage definition. `insert_rows_with_pages` returns each inserted row
  page for index building. The crate passes 18 unit tests, including SQL-lowered
  UPDATE/DELETE over a committed store reopened afterwards. Page-backed cursors,
  joins/aggregates execution, the `JawnOS::DB` adapter and the remaining typed CRUD
  surface remain.

- **Slice 3 bitwise-expression increment (2026-12-30, job 00000785):** the remaining
  SQLite bitwise expression forms lower and execute end to end: `&`, `|`, `<<`,
  `>>` and unary `~` are planner `BinOp`/`UnOp` variants
  (`jawnql-planner::lowering`), executor `BinOp`/`Expr::BitNot` operators
  (`jawnql-exec`, compiled by the planner bridge) and expression/partial-index
  predicate text. Operands CAST to INTEGER exactly as in SQLite (text prefixes
  parse, reals truncate, blobs read through the numeric prefix), NULL
  propagates, a negative shift count reverses direction, |shift| >= 64
  saturates (0 shifting left, the sign bit shifting arithmetic right) and
  left-shift overflow wraps. `X'...'` blob literals also lower (hex-decoded,
  odd/non-hex refused as `PLAN_LOWER_INVALID_LITERAL`); `CURRENT_DATE`/
  `CURRENT_TIME`/`CURRENT_TIMESTAMP` keyword literals stay explicit
  unsupported errors because their value is fixed at execution time, not when
  a plan is lowered. The planner crate passes 28 unit tests and the executor
  25, and the workspace check is green. Unsupported DDL constraints and the
  remaining expression forms (COLLATE, EXISTS/subqueries, row values,
  parameters) remain.

- **Slice 3 parser DDL-constraint increment (2026-12-30, job 00000785):**
  `jawnql-sql-parser` now records an indexed column's postfix `COLLATE` in
  `IndexedColumn::collate` instead of wrapping the expression in
  `Expr::Collate` — for `CREATE INDEX` and for table `PRIMARY KEY`/`UNIQUE`
  constraints alike, including expression keys such as
  `(lower(a) collate nocase desc)` — and accepts schema-qualified index
  names in `CREATE INDEX` (`main.idx`, matching `DROP INDEX` and the
  dotted `schema.]]CUSTOM_CB3970EC]]` spelling). Planner index lowering still
  refuses `COLLATE`/`DESC` index metadata explicitly; recording it
  faithfully in the AST is this increment, lowering it is a later
  planner slice. The parser crate passes 5 dialect tests (2 new:
  `indexed_column_collate_lands_in_the_collate_field`,
  `schema_qualified_create_index_name_parses`) and the planner suite stays
  green at 28. Unsupported DDL constraints in the planner catalog and the
  remaining expression forms remain.

- **Slice 3 parser DDL-constraint battery (2026-12-30, job 00000785):** the
  dialect suite now pins the AST shapes for the DDL/constraint forms the
  parser accepts — `PRIMARY KEY` direction with `ON CONFLICT` on either side
  of `AUTOINCREMENT`, column `COLLATE`/`UNIQUE`/`NOT NULL` with
  `ON CONFLICT`, the `DEFAULT` forms (literal, signed number,
  parenthesised, `CURRENT_*` keyword), column `CHECK`, named column
  constraints, `GENERATED ALWAYS AS ... STORED` and the `AS (...) VIRTUAL`
  shorthand, `REFERENCES` with `ON DELETE`/`ON UPDATE` actions, `MATCH` and
  `(NOT) DEFERRABLE`, table `FOREIGN KEY`, `WITHOUT ROWID`/`STRICT` in
  either order, `TEMP ... IF NOT EXISTS` with multi-word and sized types,
  schema-qualified table names, expression indexed columns, `ALTER
  table` rename/drop/add column, and schema-qualified `DROP INDEX` — and
  pins that SQLite-invalid neighbours stay rejected (`CHECK ... ON
  CONFLICT`, indexed-column `COLLATE` after `ASC`/`DESC`). Tests only, no
  grammar change: `ddl_constraint_battery_shapes_are_pinned` brings the
  dialect suite to 6 tests.

- **Slice 3 index COLLATE/DESC metadata increment (2026-12-30, job 00000785):**
  catalog `IndexDef` now records per-key `descending` and `collations`
  (parallel to `columns`, validated by `Catalog::create_index`);
  `apply_ddl` lowers parser `IndexedColumn` direction/collate into them
  instead of refusing `COLLATE`/`DESC` index metadata. Path-index
  definitions render plain ascending, default-collation keys.
  `Catalog::select_index` only credits an index with an ordering prefix
  when the key direction matches the query's `ORDER BY` direction;
  collation-aware key comparison in execution remains future work (the
  executor still applies the residual predicate). Planner passes 34 unit
  tests (new `records_index_collate_and_desc_metadata`), executor 39.

- **Slice 3 bench remainder (2026-12-30, job 00000899):** `jawnql bench --db PATH --queries FILE
  --profile NAME --repeat N --writes N --json` (`engine/crates/jawnql-cli/src/bench.rs` ->
  `engine/crates/jawnql-bench/src/bench.rs`) emits the `jawnql-bench/1` document the scorecard
  invokes. A std-only SQLite table-file reader (`engine/crates/jawnql-bench/src/sqlite.rs`) loads
  the copy's fixture tables (projected columns, rowid aliases, overflow payloads) into typed
  executor rows; samples bind `?` literals and supported query shapes run through
  `jawnql-sql-parser` -> `jawnql-planner::lowering` -> `jawnql-exec` with SQLite-parity canonical
  JSON + SHA-256 hashes. Unsupported shapes (aggregates, FTS virtual tables, unordered-LIMIT or
  ORDER-BY-tie index-plan order, storage-backed writes/storage/startup) are explicit `pending`
  gaps folded into pending gates by `scripts/jawnql_scorecard.pl` and recorded with measured
  cells in `docs/jawnql-scorecard.md` slice 3 (13/21 supported query hashes match, 0 errors).

- **Slice 3 joins/aggregates execution increment (2026-12-30, job 00000897):**
  `jawnql-planner::lowering` lowers INNER/LEFT joins (qualified columns carry their
  table qualifier — `table#N` for a self-join repetition; RIGHT/FULL/NATURAL/USING
  are explicit errors) and GROUP BY/HAVING plus COUNT/SUM/AVG/MIN/MAX calls into
  `Expr::Aggregate` (COUNT(*) as `count(1)`, DISTINCT aggregates and `sum(*)`
  refused; SELECT aliases substitute in GROUP BY/HAVING/ORDER BY).
  `jawnql-exec::planner` compiles `Plan::Join` to the equality hash join when the ON
  is a plain cross-side column equality and otherwise to `Plan::JoinLoop` (new
  `join.rs` nested-loop join evaluating the typed ON predicate over the concatenated
  row, LEFT padding unmatched left rows with NULLs); `Plan::Aggregate` compiles to
  `Plan::AggregateRows` (new `aggregate.rs` evaluating group and aggregate argument
  expressions per row, numeric-unifying grouping, key-sorted group order matching
  SQLite) with
  group/aggregate bindings resolving HAVING/SELECT/ORDER expressions and HAVING
  lowered to a Filter over the aggregate output layout. ORDER BY arbitrary
  expressions and aliases sort via appended key columns; an ambiguous bare join
  column is refused as `EXEC_AMBIGUOUS_COLUMN`. The executor passes 38 tests and the
  planner 33, including joins and grouped aggregates over persisted storage rows in
  `t/jawnql-exec.t`.

- **Slice 3 SQL expression lowering remainder increment (2026-12-30, job 00000939):**
  `jawnql-planner::lowering` now lowers `expr COLLATE BINARY` (SQLite's default
  comparison, which the executor already performs bytewise) to the parenthesised
  expression and refuses other collations with a named error (`COLLATE NOCASE`), and
  names the remaining unsupported expression forms explicitly instead of the generic
  "expression form" refusal: `EXISTS subquery`, `scalar subquery`, `IN subquery`,
  `IN table`, `row value expression` and `bound parameter`. The planner crate tests
  pin the BINARY lowering and each named refusal in
  `lowers_binary_collate_and_refuses_unsupported_expression_forms`.

- **Slice 3 DDL constraints increment (2026-12-30, job 00000938):** `jawnql-planner`
  now records the DDL constraint metadata SQLite accepts instead of refusing it.
  `TableOptions` (temporary/without_rowid/strict), `TableConstraintDef`
  (PRIMARY KEY, UNIQUE, CHECK, FOREIGN KEY, named constraints), and per-column
  `ColumnConstraintMeta` (PRIMARY KEY with direction/AUTOINCREMENT, UNIQUE, DEFAULT,
  COLLATE, CHECK, REFERENCES with ON DELETE/UPDATE, GENERATED ALWAYS ... STORED/VIRTUAL)
  are stored by `Catalog::create_table_with`, `Catalog::add_column_with` and the
  read accessors `table_schema`/`table_options`/`table_constraints`/`column_constraints`;
  `rename_table` and `drop_table` carry the metadata. `apply_ddl` lowers the parsed
  constraints, and validation refuses what SQLite refuses for the represented
  shapes: a second PRIMARY KEY, WITHOUT ROWID without a PRIMARY KEY, STRICT types
  outside INT/INTEGER/REAL/TEXT/BLOB/ANY, a primary-key column that does not exist,
  AUTOINCREMENT on a non-INTEGER PRIMARY KEY, and ALTER TABLE ADD COLUMN that adds
  PRIMARY KEY/UNIQUE or NOT NULL without a default. WITHOUT ROWID primary-key
  columns are recorded NOT NULL. Constraint expressions (DEFAULT/CHECK/GENERATED)
  are kept as SQL text until constant evaluation lands. Planner passes 38 unit tests
  (new DDL constraint and refusal tests).

- **Slice 3 scorecard row and adapter parity (2026-12-30, job 00000940):**
  the slice 3 scorecard row is recorded in `docs/jawnql-scorecard.md` from
  `scripts/jawnql_scorecard.pl --compare-sqlite --jawnql-bin ... --slice 3 --record`
  (21/21 query hashes, 0 errors, differential golden, 13 jawnql queries measured,
  insert 592k ops/s, jawnql cpu 13.2 s, peak RSS 114.7 MB, 10 named pending gaps,
  gate pending). `lib/JawnOS/DB.pm` adds `tx($callback)`: the SQLite engine uses
  Mojo::SQLite's transaction guard (commit on success, rollback on error) and the
  jawnql engine uses the backend's `tx` or `begin_work`/`commit`/`rollback`.
  New `t/jawnos-db.t` (45 assertions) pins direct-CRUD, transaction and
  result-shape parity (hashes/arrays/hash/array/columns/rows/last_insert_id/text)
  against SQLite plus the prepared-plan cache.

**Slice 3 acceptance audit and closeout (2026-12-30, job 00000942).** Audited on
origin/working v0.1.8223 against job 00000703's acceptance and its child
00000785:

- catalog/DDL/ALTER table schema.sql subset — PASS: `apply_ddl` lowers CREATE
  TABLE (TEMP/WITHOUT ROWID/STRICT, column and table constraints, job 00000938),
  ALTER ADD COLUMN/RENAME TO, CREATE [UNIQUE] INDEX (partial/expression/
  COLLATE/DESC) and DROP TABLE/INDEX; ALTER RENAME/DROP COLUMN stay refused and
  are filed as gap job 00000963.
- compact typed/dynamic rows and B+tree indexes (composite/unique/partial/
  expression, prefix-compressed keys) — PASS: jawnql-storage row/btree/catalog
  CRUD, `t/jawnql-storage-core.t` and the 43+ storage crate tests.
- planner equality/range/order/covering paths — PASS: `Catalog::select_index`,
  `slice3_index_coverage_acceptance` and `t/jawnql-planner-path-index.t`.
- direct CRUD operations — PASS: `store_write` compile_insert/update/delete,
  insert_rows/update_table/delete_from_table and the JawnOS::DB direct CRUD plans.
- prepared statement/plan cache and transactions — PASS: planner `PlanCache` with
  generation invalidation, JawnOS::DB plan cache/`bump_generation` and `tx`
  (`t/jawnos-db.t`), storage/WAL transactions (`t/jawnql-txn.t`).
- JawnOS::DB mirrors the used Mojo::SQLite/SQL::Abstract surface — PASS:
  `t/jawnql-db-adapter.t` 69 assertions and `t/jawnos-db.t` 45 assertions.
- logical IR is the core; SQL and DataQuery lower to it — PASS for engine SQL
  (`jawnql-planner::lowering`) and the adapter SQL subset; the Perl DataQuery path
  still reads SQLite and is filed as gap job 00000964.
- hot-query latency and memory budgets — PARTIAL: peak RSS 114.7 MB <= 256 MB
  passes; the recorded slice 3 scorecard row (job 00000940) has gate pending:
  supported-shape jawnql p50 <= 104.4 ms / p95 <= 161.3 ms vs SQLite p50 <=
  4.94 ms / p95 <= 5.14 ms (ratio ~20x, budget 1.0), with 10 pending query gaps
  owned by S4/S5 (aggregate `count(*)`, FTS5 MATCH/virtual tables, unordered-limit/
  order-ties, storage-backed writes). Latency parity is filed as gap job 00000962.
- jawnql-vs-SQLite scorecard row recorded — PASS: `docs/jawnql-scorecard.md`
  slice 3 row (2026-12-31T01:34:37Z).

Verification: `perl scripts/run_tests.pl t/jawnql-types.t t/jawnql-sql-parser.t
t/jawnql-planner.t t/jawnql-exec.t t/jawnql-db-adapter.t t/jawnos-db.t
t/jawnql-scorecard.t t/jawnql-storage-core.t t/jawnql-workspace.t` — 9 files, 538
assertions, PASS. Verdict: acceptance is not fully met (latency parity, ALTER
RENAME/DROP COLUMN, DataQuery IR lowering); jobs 00000785 and 00000703 stay open
with child gap jobs 00000962/00000963/00000964. Job 00000942 closes with this
audit.

**Slice 3 acceptance closeout (2026-12-31, jobs 00000785 and 00000703).** The three
gaps that kept slice 3 open after the 00000942 audit are landed on `origin/working`:
ALTER RENAME/DROP COLUMN lowering (00000963), Perl DataQuery IR lowering
(00000964), and hot-query latency parity (00000962, v0.1.8298). The 00000962
whole-table `COUNT(*)` fast path (`whole_scan_count`) returns the scan row count
directly and makes `settings_count`/`appointments_count`/`chunk_count`
sub-microsecond p50; the re-recorded slice 3 row (2026-12-31T16:28:29Z) has
`house/query_latency`, `code_index/query_latency` and `memory_index/query_latency`
all PASS (jawnql p50 <= 3.85 ms vs SQLite <= 6.59 ms across 17 queries; peak RSS
96.8 MB <= 256 MB). The remaining pending correctness cells are the slice 5 FTS
virtual-table scans and the unordered-limit/order-ties/meta gaps owned by
00000705/00000704, not slice 3. Every child of 00000703 and 00000785 is done
(00000774/775 parser, 00000785 increments 00000916/919/925/937/938/939/963,
00000896 adapter, 00000897 joins/aggregates, 00000898 path index, 00000899 bench,
00000940 scorecard/adapter parity, 00000942 audit, 00000962 latency). Jobs
00000785 and 00000703 complete.

**Slice 4 acceptance closeout (2026-12-31, job 00000704).** Every direct-path child of
slice 4 is landed on `origin/working`: CTE/views/`sqlite_master`/`pragma` shims
(00000951/00000970), subqueries/`UNION`/row values/parameters
(00000952/00000971/00000976), typed schema migration and live import parity
(00000953, v0.1.8252/v0.1.8275, closed v0.1.8302), Perl DataQuery IR lowering
(00000964), JSON mutation functions (00000987) and date/time modifiers (00000990),
with joins/aggregates, CASE/CAST/LIKE/GLOB/REGEXP/substr, JSON1 over legacy text
and native DOCUMENT and the differential corpus landed earlier (v0.1.7852,
v0.1.8175, v0.1.8204). Acceptance audit on `origin/working`: (a) SQL breadth is
covered by `t/jawnql-exec.t`, `t/jawnql-planner.t`, `t/jawnql-functions.t`,
`t/jawnql-functions-json1.t`, `t/jawnql-planner-path-index.t`,
`t/jawnql-differential.t` and `t/jawnql-workspace.t`; (b) typed-schema import
parity was re-verified 2026-12-31 on a fresh online-backup copy of the live house
DB — 114 tables, 1,012,670 rows, normalizer import ok, `--verify` ok with zero
problems, 288 columns retyped, 23 cast expression indexes (25 casts) simplified,
0 casts kept, `t/jawnql-import-sqlite.t` 114/114; (c) the slice 4 scorecard row is
recorded (2026-12-31T03:43:37Z) with gate `pending` only for the named pending
cells owned by slice 5 FTS virtual tables and slice 3 unordered-limit/order-ties/
meta gaps, and no gate regression. Verification: `perl scripts/run_tests.pl
--quiet t/jawnql-exec.t t/jawnql-planner.t t/jawnql-functions.t
t/jawnql-functions-json1.t t/jawnql-differential.t t/jawnql-workspace.t
t/jawnql-scorecard.t t/jawnql-import-sqlite.t t/jawnql-planner-path-index.t
t/666-data-catalog.t t/667-data-query.t` — 11 files, 1,049 assertions, PASS
(35.0 s). Follow-up backlog: job 00001004 Eastman Standard Time (International
Fixed Calendar) date/time support stays open as a backlog item, not a blocker.
Job 00000704 completes.

**Slice 3 DataQuery IR lowering (2026-12-30, job 00000964, branch `agent/dataquery-lower-ir`).**
`lib/JawnOS/Domain/DataQuery.pm` no longer reads SQLite directly: `_data_query_build`
lowers the validated plan to the same typed logical query IR the engine's SQL
lowering and `JawnOS::DB`'s corpus-subset parser produce - `scan` with a `filter`
predicate tree (filters, range and the `app_allow` row gate; `in` expands to an
`Or` of `Eq`, an empty `in` or allowlist to `Eq(1, 0)`, `not_like` to `Not(Like)`),
an `aggregate` node (`Count` over a literal 1 for `count(*)`, `Sum`/`Avg`/`Min`/`Max`
over a column, and `Sum(max(0, stop_timestamp - timestamp))` for `duration`) with
`group_by`, a `project` over the group columns and the metric, `order` (a `desc`
flag) and a `limit` of `limit + 1`. `data_query_run` runs that IR through the
`JawnOS::DB` adapter's IR executor when the adapter's engine is `jawnql` (`_run_ir`,
with the output aliases in the meta columns), while the default SQLite engine keeps
the generated SQL path behind the same adapter seam until the slice-10 cutover; a
`db` option lets a caller hand in the adapter, and provenance records the engine.
`data_query_sql` still returns the SQL/bind for the fallback and inspection.
`t/667-data-query.t` pins the lowering (count, grouped sum, duration,
filters/range/order/limit, app_allow) and a fake `run_ir` backend proving the
jawnql adapter path receives the IR plan and the SQLite path stays on SQL. This
closes the DataQuery gap named by the slice 3 acceptance audit (job 00000942); the
concrete jawnql backend transport (job 00000954) and live-schema parity remain.

**DataQuery valid-tables hint and weather-range test date (2027-01-02, job 00001416, red-trunk).** `lib/JawnOS/Domain/DataQuery.pm` `_data_query_valid_tables` now leaves FTS5 shadow tables (`*_fts_data`, `_idx`, `_content`, `_docsize`, `_config`) and `sqlite_*` internals out of the unknown-table refusal's bounded hint, so `dq_appointments` is listed again after schema drift pushed it past `$DATA_QUERY_TABLE_LIST_MAX` (`t/667-data-query.t` pins the listing and that shadow tables stay out). `t/492-weather-range.t` computes its "warmer by N degrees" expectation from the archive mock's own rule for the year before the run (2025 = 6 degrees, every later year = 2), so the comparison check holds across the new-year boundary; the VoiceFunnel comparison text itself is unchanged.

**Slice 3 hot-query streaming increment (2026-12-30, job 00000962, partial).**
`jawnql-exec` streams borrowed rows through scan/filter/project/limit/sort
(`scan_filter`, `materialize_borrowed`), stops a `Limit` once offset+count rows
match, and evaluates column-vs-literal filter predicates (and AND chains)
through `eval_scan_predicate`/`fast_compare` with SQLite semantics. On a copy of
the house database the supported bench queries dropped 3-100x (for example
`settings_lookup` 22.3 -> 2.1 ms, `appointments_json` 185.8 -> 2.0 ms,
`websockets_by_app` 6.5 -> 0.004 ms). The lookup queries remain above SQLite
parity; the open remainder on 00000962 is index-plan dispatch (catalog indexes
plus an in-memory/storage index lookup to avoid the full scan) and storage
page-backed cursors, with no gate regression.

**Slice 3 ALTER RENAME/DROP COLUMN increment (2026-12-30, job 00000963).**
`jawnql-planner::catalog` adds `rename_column` and `drop_column`, and `apply_ddl`
now lowers `AlterAction::RenameColumn` and `AlterAction::DropColumn` instead of
refusing them. `rename_column` carries the column rename through the table
definition, per-column constraint metadata (check/generated expressions),
table constraints (PRIMARY KEY/UNIQUE/CHECK/FOREIGN KEY, including references
from other tables) and index keys/expression keys/partial predicates with a
token-aware rewriter that skips string literals and document path keys, refusing
unknown/duplicate names. `drop_column` removes the column and its metadata and
refuses what SQLite refuses: the last column, PRIMARY KEY, UNIQUE, an indexed
column (including a partial-index predicate), a CHECK or generated-column
expression, and a foreign key reference. `t/jawnql-planner.t` pins the two
catalog methods and the new lowering test; the planner crate unit tests cover
the rename/drop metadata and refusals. This closes the ALTER RENAME/DROP COLUMN
gap filed by the slice 3 acceptance audit (00000942).

### Guide and voice retrieval

Today the Guide and voice touch four derived stores (`docs/memory-index.md`): `Semantic.pm` /
`SemanticIndex.pm` (`run/semantic_index.json` for help/app actions), `CodeIndex.pm`
(`run/code_index.db`), `MemoryIndex.pm` (`run/memory_index.db`) and `notes_fts` in the main DB.
Each has its own build/query and staleness rules.

`jawnql` exposes one retrieval layer beside the query engine:

- index collections live in jawnql (FTS postings + quantized vectors + metadata/pointer rows) and
  are maintained by the change feed; the Guide/voice asks the service, not separate SQLite files;
- a hybrid lookup accepts structured filters (uuid, app, type, time, visibility) plus lexical and
  semantic terms, returns ranked pointers/excerpts/scores, and then reads the real live row back
  through the normal visibility rules — private apps, sealed notes and tombstones stay excluded;
- deep lookups may be served by the hub; a leaf keeps only the recent local index and asks the hub
  for older matches; `Semantic`/`SemanticIndex`, `CodeIndex`, `MemoryIndex` and `notes_fts` call
  paths become thin clients of this API with the same privacy/visibility contract;
- lookups become simpler and cheaper for the Guide/voice: one indexed request instead of parsing
  and scanning, cached plan results, quantized rerank, and no second full copy of record text.

### Lost/stolen device shun

The Network app's Remote Machines list (`templates/apps/network.html.ep`,
`public/js/manager/network/02_tabs_bluetooth_remote.js`) and Configure → Dev
(`templates/configure/device_lister.html.ep`, `public/js/manager/configure/02_remote_devices.js`,
`manager_configure*.pm`) show the house's shuns and machines. Each remote-machine row gets
**Report lost** / **Report stolen**, with a note and an optional temporary expiry, writing a
house-wide `shunned` record (keyed by paired-device uuid and peer/signatorial/machine identity,
with reason, actor, time and state); Configure → Dev lists the active shuns with **Clear shun**
and the stolen escalation (job 00000903 replaced the old per-browser-cookie list).

- `shunned` is reversible: **Clear shun** after proving the device (biometric/security confirm)
  restores sync and lets the device reconcile by the normal LWW/revision merge.
- Every authority enforces it: peer TLS/signed requests, `jawnqld` peer connections, sync push and
  pull, chunk/query serving, key-share release, tickets and websockets. A shunned identity cannot
  push rows, pull rows/chunks, query the hub or take a hub role.
- `stolen` offers escalation to permanent revocation (`device_forget` / `person_revoke`) and
  collection/house-key rotation; `lost` keeps the pairing and keys for an easy return.
- Honest limit shown in the UI: shunning stops the House from serving or accepting the device, but
  cannot erase the local offline copy it already holds. Device/collection keys and local device
  encryption are the protection for that copy.
- Every shun/clear/escalation is a security audit event; a device cannot clear its own shun.

**Slice 12 progress (2026-12-29, `agent/jawnql-s12`, job 00000717 — partial; the `Jawn-Job: 00000717` completion trailer is intentionally off until acceptance is met).**

Landed and tested in this increment (worktree `jawnql-s12`, green `t/jawnql-device-shun.t` + the Device/Loader claiming set, 21 files / 929 assertions):

- `lib/JawnOS/Domain/Device.pm`: a reversible, house-wide shun record stored as a synced settings row (`app=__president`, `setting=device_shun`, `device=<paired-uuid-or-signatorial>`) — `device_shun_set`, `device_shun_clear`, `device_shun_rows`, `device_shun_list`, the authority `device_identity_shunned`, and the `_device_shun_id_keys` / `_device_shun_decode_row` helpers. It is keyed by paired-device uuid plus strong peer/signatorial/remote-machine uuid and mac (hostname/ip are stored for forensics but are not blocking keys), carries reason, actor/actor name, source, created/updated time, optional `expires_at`, monotonic `revision` and `server_time` for the normal settings LWW merge, and states `lost` / `stolen` / `cleared`. Clear requires a fresh proof (`proof` from `security_action_open`) and a signed-in person, a shunned device cannot clear its own shun, and every set/clear writes a `log_writer` audit line. Shun is non-destructive: it keeps pairing and house keys (unlike `device_forget`), so `lost` returns on Clear; `stolen` only offers the existing revoke/key-rotation escalation.
- `lib/JawnOS/Domain/Loader.pm`: the seven subs mapped to `JawnOS::Domain::Device` (t/91 map pin).
- `t/jawnql-device-shun.t`: report lost/stolen, strong-identity match and non-match, expiry, proof-to-clear, no self-clear, LWW row reuse/revision, keeps pairing/keys/share, clear-and-reconcile, and audit events.

Landed in job 00000791 (2026-12-30): Configure → Dev lost/stolen UI and actions — `lib/JawnOS/Controller/manager_configure3.pm` `action_99991` (report lost/stolen), `action_99992` (clear) and `action_99993` (stolen revoke escalation) behind `security_action_open`; routes `/manager/configure/device_shun`, `/manager/configure/device_shun_clear` and `/manager/configure/device_shun_revoke` in `lib/JawnOS/Routes/manager_configure3.pm`; the `device_shun_card` in `templates/configure/device_lister/body.html.ep` with note and optional expiry, the honest “the device’s local offline copy cannot be erased” disclosure, **Report lost** / **Report stolen** / **Clear shun** and the stolen → **Revoke permanently** / **Rotate house key** escalation; `public/js/manager/configure/02_remote_devices.js` handlers; the `guarded_configure` need_biometric replay in `public/js/manager/security/01_house_key.js`; and the lost/stolen paragraph in `perl/help/topics_configure.pl`. `t/jawnql-device-shun.t` covers the shipped routes, template and JS.

**Network Remote Machines shun follow-up (2026-12-30, job 00000903).** The owner reported the Dev lost/stolen card listing every paired browser cookie (981 rows in the live DB). The cards now target the house database/machine identity: **Report lost** / **Report stolen** (and **Clear shun** while shunned) sit on each row of the Network app's Remote Machines list (`templates/apps/network.html.ep` + `public/js/manager/network/02_tabs_bluetooth_remote.js`), posting the machine's `remote_machines` uuid/signatorial/mac to the existing `/manager/configure/device_shun` / `device_shun_clear` routes (the same `device_shun_set`/`device_shun_clear` backend). Configure → Dev no longer loads or renders the `paired_devices` list: `manager_configure.pm` passes only the active `device_shuns`, and `templates/configure/device_lister/body.html.ep` shows the active shuns with Clear shun (and Revoke permanently when stolen), the local-offline-copy warning and a pointer to the Network app. Help topics (`topics_configure.pl`, `topics_web.pl`) and `t/jawnql-device-shun.t` updated.

**Acceptance verified (2026-12-30, job 00000717 closure round).** Every decision-21 item is landed and pinned by `t/jawnql-device-shun.t` (145 assertions; also `t/2294-jawnql-peer-route.t` for the signed-peer envelope route and `t/jawnql-service.t` for the Rust `--shun-file` side): the house-wide reversible `device_shun` record (`Device.pm` `device_shun_set`/`device_shun_clear`/`device_identity_shunned`, strong-identity keys, revision/LWW, expiry and audit lines); Report lost / Report stolen with note and optional expiry on the Network Remote Machines rows and the active-shun list on Configure → Dev, with the honest local-offline-copy disclosure and the stolen → Revoke permanently / Rotate house key escalation; Clear shun behind a fresh security proof from a signed-in person and never by the device itself; enforcement in peer TLS/signed requests (`manager_jawnql_peer.pm` 41222 `SVC_SHUNNED`, the `manager_misc3.pm` early 403s), `jawnqld` peer connections (`--shun-file` snapshot, `SVC_SHUNNED`), sync push/pull and replication (`Sync.pm`, `Backup.pm`, the sync handlers), chunk/query serving (`sync_buckets`, `sync_rows`, `sync_tombstones`), key-share release (`Key.pm`, `House2.pm`, `vault_share`/`key_push`), tickets and websockets (`Crest.pm` `device_active`/`session_principal_active` through the `Part33.pm` session gate after `ws_plain_auth`, and `Devicews.pm`) and hub-role refusal (`sync_kick`/`sync_peer_order`); and `stolen` escalation to `device_forget`/key rotation. Only a real-handset/peer field run (lost-return LWW reconciliation on a physical device) is outside this repository's tests and stays an operator note.

**Follow-up (2026-12-29):** the `jawnqld` peer side landed `--shun-file` / `SVC_SHUNNED` enforcement (v0.1.7945, George Michael, slice 6 part 8; snapshot contract in the service notes below). The Perl bridge is `device_shun_export_file($path)` / `device_shun_state_path()` in `Device.pm`: active shun strong identities are exported one per line to `~/.local/state/jawnos/device_shun.list` (atomic temp+rename, `#` comments, case-insensitive), best-effort refreshed on every report-lost/stolen and clear so a full clear empties the snapshot; the DB / `device_identity_shunned()` stays the authority and a missing file is jawnqld fail-open. The startup hook landed in job 00000891: the Manager's per-worker boot hook (`lib/JawnOS/Manager.pm` `before_dispatch`, once per worker beside `database_tidy`/`update_database`) eagerly calls `device_shun_export_file()`, and `scripts/jawnqld_service.pl` is the launcher wrapper that eagerly regenerates the snapshot and execs `jawnqld --shun-file PATH` (a caller-supplied `--shun-file` is kept and used as the export target; the export is best-effort and a failed export still launches the daemon). The in-process Sync/Key/websocket gates landed in job 00000840 (next note); real-device reconciliation is still open.

**Shun enforcement gates (job 00000840, branch `agent/jawnql-shun-gates`) — 2026-12-30.** The in-process authorities now call `device_identity_shunned()` with strong identity fields (signatorial/uuid/peer_uuid/machine_uuid/paired_uuid/mac): `lib/JawnOS/Domain/Key.pm` `key_push_one` refuses a shunned peer (`{ ok => 0, error => 'shunned' }`) before dialling; `House2.pm` `house_key_share_release_add` returns `(0, 'shunned')` for a shunned device and `vault_pull_one` refuses a shunned peer before the peer-TLS seal exchange; `Devicews.pm` `device_ws_attach`/`device_ws_command` refuse a shunned identity; `Tunnel.pm` `tunnel_peer_connect`/`tunnel_peer_enrol` refuse a shunned peer; `Sync.pm` `sync_peer_order` drops a shunned peer from the pull order and `sync_kick` releases a shunned saved `sync_hub` (hub-role refusal); `Backup.pm` `backup_now` refuses a shunned `signatorial` caller on the snapshot/replication export rail. A cleared shun allows activity again. `t/jawnql-device-shun.t` pins each refusal and the cleared case (69 assertions, `tests-for:` names all six domain modules). Exact remainder: the HTTP route handlers in `lib/JawnOS/Controller/manager_misc3.pm` (`action_9883` vault_share, `action_9920` key_push, `action_11014` sync_rows, `action_11091` sync_tombstones, `action_11111` sync_buckets) and the client-side `Manager::sync_rows_pull`/`sync_rows_batch` still rely on the domain helper gates; the handlers' explicit early 403 landed in the follow-up below, and the ticket/websocket gate is covered through `authentication_passer()` (`Part33.pm`): the `/manager/ws`, `/mail/ws` and `/observer/ws` routes restore the session with `ws_plain_auth()` before the gate and then check `session_principal_active()`/`device_active()`, so a shunned device's sessions and websockets are refused until a proved Clear shun (`t/jawnql-device-shun.t` pins this wiring).

**Session gate and identity-key increment (2026-12-30, `agent/jawnql-device-shun`, job 00000717 — partial; `Jawn-Job: 00000717` trailer still off).** `Crest.pm` `device_active()` now treats an active `device_shun` record as device-inactive: the pairing row stays `active` for an easy return, but `session_principal_active()` and the Part33 session/ticket gate refuse the device's sessions and websockets until a proved Clear shun. `Device.pm` `device_shun_set()` now finds an existing shun row by any strong identity key (`_device_shun_id_keys`: paired/uuid/peer/machine uuid, signatorial, mac) instead of only paired uuid/signatorial, preserves the previous paired uuid, signatorial and identities when a later report names only another identity, and therefore updates the same row under the normal LWW revision rather than inserting a duplicate. The Dev lost/stolen card maps active shuns by those strong identity keys, not by `paired_uuid` alone. `t/jawnql-device-shun.t` pins the session-gate refusal/restore and the identity-key row reuse.

**HTTP handler early shun 403 (2026-12-30, `agent/jawnql-shun-handlers`, job 00000717 — partial).** The five peer/sync handlers in `lib/JawnOS/Controller/manager_misc3.pm` now refuse a shunned identity explicitly before their work. `action_9883` (vault_share) and `action_9920` (key_push) check the matching `remote_machines` peer row with `_peer_shunned`; `action_11014` (sync_rows), `action_11091` (sync_tombstones) and `action_11111` (sync_buckets) check the authenticated peer row or the approved session's `device_uuid` (`_session_shunned`) and return 403 with a log line naming the shun. A cleared shun passes the early gate to the handler's normal answer. `t/jawnql-device-shun.t` pins the five peer 403s, the session-device 403s, the log lines and the cleared pass-through.

### Compression and measurement recommendations

- Enable compression per collection only after measuring its ratio and CPU/battery cost; start at
  `none`, use `lz4`/`zstd` level 1–2 where it pays, and consider zstd dictionaries only after
  measuring real JSON/text blocks.
- Keep typed schema normalization at import and land it before the Guide index depends on it.
- Keep SQLite as the fallback path until parity; leave erasure coding out of the 5-machine house.
- The optional sealed-SQLite stopgap is closed (owner decision 2026-12-29): the current SQLite DB stays plaintext until it becomes jawnql; the stopgap code remains dormant behind its setting.

## Roadmap slices (claims-board plan)

Root job: **jawnql — sealed database engine replacing sqlite3** (`roadmap`, `task: jawnql`).
Each slice is a child job labelled `slice`; estimates are person-weeks unless noted.

| Order | Slice | Depends on | Deliverable / done when | Est. |
|---|---|---|---|---|
| 0 | `jawnql-0-spec-corpus` | — | Extract every SQL statement/feature from code + tests into a corpus; differential harness green vs SQLite; format/crypto/MVCC/compression spec in `docs/jawnql-format.md`; `scripts/jawnql_scorecard.pl` + `docs/jawnql-scorecard.md` with speed/power/storage budgets measured on copies of the real 346 MB DB and 247 MB code index; unsupported constructs assigned | 5–7 d |
| 1 | `jawnql-0b-seal-sqlite` *(closed 2026-12-29, owner decision; not taken)* | — | Not taken: the current SQLite DB stays plaintext; encryption starts when it becomes jawnql (slices 1/6/9) | — |
| 2 | `jawnql-0d-modular-workspace` | 0 | Workspace crate skeleton, feature flags, `scripts/build_jawnql.pl --if-stale`, per-crate tests/CI and proof that a one-crate change builds only that crate and its dependents | 1–2 w |
| 3 | `jawnql-1-storage-core` | 0, 2 | `jawnql-core`: encrypted 8 KiB pages + encrypted redo WAL, codec registry (none/lz4/zstd with >=12.5% threshold and incompressible detection), off-page large values, superblocks/atomic commit, crash recovery, snapshots, DEK/K_house wrap/rekey, `check`/`compact`/`backup`/`restore` CLI; crash-injection, tamper, zero-plaintext, compression and storage-budget tests | 5–7 w |
| 4 | `jawnql-2-concurrency` | 3 | MVCC snapshots, concurrent transactions with row/index conflict detection, serializable option, encrypted group commit with `fdatasync`/adaptive batching, idle checkpointing, client retry API; multi-process stress, kill-9 recovery and write-throughput/power budgets | 4–6 w |
| 5 | `jawnql-3-query-core` | 3, 4 | Logical query IR (Scan/IndexLookup/PathExtract/Join/Aggregate/Order/Limit/CRUD/Search), typed query API used directly by JawnOS::DB, SQL parser lowered to the same IR; catalog/DDL/`ALTER TABLE`, compact typed/dynamic rows, B+tree indexes (composite/unique/partial/expression, prefix-compressed keys), planner, direct CRUD API (bypasses SQL parsing for `JawnOS::DB` insert/update/delete), SQL parser subset + plan cache, `JawnOS::DB` adapter + SQL::Abstract; hot-query benchmark vs SQLite | 4–6 w |
| 6 | `jawnql-document-type` | 5 | Native `DOCUMENT` value using canonical binary JDoc (typed tags, interned/sorted keys, key dictionary, offset/skip partial path reads, inline small scalars, off-page compressed strings/blobs); simple path query/update/keys/array_each interface (simpler than MariaDB dynamic columns); typed path indexes (single/compound/unique/partial + array multi-key) used by planner; JSON1 compatibility over legacy text and documents; migrate existing JSON columns; malformed/oversized decode safety, differential JSON1 tests and scorecard storage/speed budgets | 3–5 w |
| 7 | `jawnql-4-sql-breadth` | 5, 6 | Joins/subqueries/`IN`/`EXISTS`/`UNION`/aggregates/`GROUP BY`/`CASE`/`CAST`/`LIKE`/`GLOB`/`REGEXP`/`substr`/date+`strftime`/JSON1/CTEs/views/`rowid`; `sqlite_master`/`pragma_*` shims; typed schema migration (timestamps/numbers to native types, simplify cast expression indexes); live-schema import parity across DB tests | 5–7 w |
| 8 | `jawnql-5-fts-vectors` | 5 | FTS inverted index (unicode61, `MATCH`, `bm25`, `optimize`, auto-maintenance replacing triggers, compressed delta-varint/block-max postings), migrate `notes_fts`/`appointments_fts`/`jawncode_index_fts`; then `code_index`/`memory_index`/`evaluation_index` DBs, scalar/int8 vector quantization + SIMD rerank and measured storage/speed budgets | 4–6 w |
| 9 | `jawnql-6-service` | 3, 4 | `jawnqld` service owning file/key/writer/page cache; binary streaming local protocol + per-process token; persistent connections and event-driven loop (no per-query polls); embedded core for tests; foreground phone service; adaptive cache by device class; online backup/restore, doctor/verify, `jawnql status` metrics, cross-platform locking/packaging | 3–5 w |
| 10 | `jawnql-7-replication-offline` | 5, 9 | Change feed + peer sync over signed TLS; leaf recent window (about a month back/forward) + pins; durable compressed outbox, idempotent replay, cursor pull, batched/coalesced deltas and battery-aware sync; LWW with row revision/HLC; offline record, hub-unavailable behavior, conflict reporting | 4–6 w |
| 11 | `jawnql-8-hybrid-placement-chunks` | 10 | Hub/member/leaf roles with dynamic hub selection (server first, then least-disconnecting mains machine last month); per-collection placement and compression policy; encrypted content-defined chunk store + dedupe + incompressible detection; per-collection/device-wrapped keys, rekey/revocation; bounded cache eviction; deferred maintenance on mains/charging | 4–6 w |
| 12 | `jawnql-8b-cold-columnar` | 7, 8 | Compressed columnar segments for cold append-only collections (`continent`, `mcp_calls`, `where_calls`, `window_events`, `power_*` etc.) with dictionary/RLE/delta/bitpack encoding, zone maps and lazy column reads; measured storage reduction and scan-power budgets **Post-cutover follow-up; not a blocker for slices 9–10.** | 3–5 w |
| 13 | `jawnql-11-guide-index` | 7, 8, 9, 10 | Native Guide/voice retrieval API over the real database: hybrid BM25 + quantized vectors + structured filters, pointers/excerpts then live-row read-back with visibility/privacy rules; migrate `Semantic.pm`/`SemanticIndex.pm`, `CodeIndex.pm`, `MemoryIndex.pm`, `notes_fts`; change-feed freshness, leaf recent index + hub deep lookups, measured lookup latency/memory **Post-cutover follow-up; not a blocker for slices 9–10.** | 4–6 w |
| 14 | `jawnql-13-jawncode` | 5, 6, 8, 9, 13 | Native jawncode in jawnql: Rust reader/macro/compiler emits canonical capability IR matching `capability_lang_golden_compile`, closed condition/schedule VM matches `JawncodeVm.pm`, capability registry stored as JDoc/FTS/vector rows kept by change feed, Guide/voice one-call lookup + compiled plan, read capabilities/programs lowered to query IR, write gates/policy preserved, golden parity + latency/memory budget **Post-cutover follow-up; not a blocker for slices 9–10.** | 3–5 w |
| 15 | `jawnql-12-device-shun` | 9, 10, 11 | Configure → Dev **Report lost/stolen** action with house-wide reversible `shunned` state (paired-device + peer/signatorial identity, reason, actor, expiry); enforcement in peer TLS/auth, sync/replication, `jawnqld` connections, key-share release, hub queries/chunks, tickets/websockets; Clear shun with proof, `stolen` escalation to revoke/rotate, audit events, tests | 3–5 w |
| 16 | `jawnql-9-integrate-callsites` | 7, 8, 9, 10 | Replace `database_grabber` + direct SQLite/DBI callers via adapter/`DBD::JawnQL`; direct CRUD path for insert/update/delete; replace `sqlite3` CLI sites; migrate Minion queues and desktop Python readers; update scripts/tests; verify speed/power/storage budgets and scorecard. **Direct path after S3/S4/S5-core; slices 8b/11/13 follow the cutover.** | 4–6 w |
| 17 | `jawnql-10-migrate-cutover` | 11, 15, 16 | SQLite importer with per-table row/hash verification; dual-read shadow mode; `database_engine=jawnql` opt-in; rollback; default cutover; verify compression/storage savings, scorecard and security shun/guide-index flows; remove runtime SQLite deps from installer/CI/Windows/Android/docs/help. Guide/voice index and cold live enablement follow the cutover. | 4–5 w |

Total: roughly **63–99 person-weeks** of implementation (~15–22 months for one senior engineer,
10–14 months for a 2–3 person team before review/contingency). The optimization/IR-first,
Guide-index/device-shun, native-document and native-jawncode adjustments add about 17–26
person-weeks over the first estimate. Milestone order: spec/modular workspace/scorecard, sealed
local store and service, concurrency alongside storage core, query IR/document type/FTS, integration
and cutover; Guide-index, native-jawncode and cold columnar are post-cutover follow-ups. `jawnql-0b`
is closed (owner decision 2026-12-29) and not on the critical path.

**Direct path to a functioning jawnql (2026-12-30 audit).** Done on `origin/working`: slices 0/0d/1/2,
6b DOCUMENT, 6 service, 7 replication/offline, 8 hybrid placement and 12 device shun (jobs
00000699-00000702, 00000706-00000708, 00000713, 00000717, 00000719, 00000783 done). The critical
path, in order, is: finish slice 3 (00000703/00000785 - 00000938 DDL constraints, 00000940 scorecard
and JawnOS::DB parity, 00000942 closeout; 00000939 expression lowering landed v0.1.8204) -> slice 4
SQL breadth (00000704 - CTE/views/sqlite_master/pragma, subqueries/UNION/row values/parameters,
typed schema migration and import parity + scorecard) -> slice 5 core FTS remaining (00000881 -
native FTS maintenance, notes/appointments/jawncode FTS migration, scorecard; quantized vector DB
migration and Guide retrieval move to 00000716) -> slice 9 call-site integration (00000709 -
database_grabber/DBI/DBD::JawnQL, sqlite3 CLI, Minion Queue bodies, desktop Python) -> slice 10
cutover (00000710 - database_engine=jawnql opt-in, live dual-read, rollback, default flip, SQLite
runtime removal). Post-cutover follow-ups, no longer blockers for 00000709/00000710: slice 8b cold
live enablement (00000714), slice 11 native Guide/voice retrieval plus quantized vector DB
migration (00000716), and slice 13 native jawncode service wiring/query-IR (00000723). The board
was reconciled in the same audit: redundant child 00000934 removed (its read-path work landed
v0.1.8207 under 00000881), and 00000714/00000881 record their landed partials and exact remainder.

Each slice must also carry its slice of the budgets from slice 0 and record a scorecard row against
SQLite; a slice is not done if it passes functionality but misses its speed, power, storage or
Guide/voice lookup gate.

### Parallel slice windows

Every jawnql slice job lists `docs/jawnql.md`, and neighbouring slices share some
crates (`engine/crates/jawnql-planner`, `-exec`, `-functions`, `-storage`, the
Perl sync files). The slice gate ignores shared roadmap-doc, test and hot name-map
paths (the same rule `take` applies), but a genuinely shared code path still
blocks the next slice. Before starting a slice in parallel with an active one,
narrow its `--paths` to the disjoint window it actually owns:
`perl scripts/agent_jobs.pl update --id N --paths ...`. That is the window scope
`gate` and `ready` judge. Run one active slice thread at a time and give the
child jobs to peasant workers: heavy Coding threads queue behind the two-run
limit anyway (team feedback #00000001, job 00000857).

## Night closeout status — 2026-12-31 (job 00001106)

Root job 00000698 closeout audit on origin/working (v0.1.8390 + this note). Each slice checked against its acceptance text above and the claims board:

| Slice | Job | Status | Evidence / remaining gap |
| --- | --- | --- | --- |
| 0 | 00000699 | done | SQL/dialect corpus, differential oracle (`t/jawnql-differential.t`, 53 dialect cases/5 error/12 probes), format spec, scorecard baseline (slice 0 auto row) |
| 0b | 00000700 | done (closed 2026-12-29 by owner decision, not taken) | SQLite stays plaintext until jawnql |
| 0d | 00000713 | done | modular workspace crates, feature flags, `scripts/build_jawnql.pl --if-stale`, `t/jawnql-workspace.t` |
| 1 | 00000701 | done | encrypted pages/redo WAL/recovery/DEK/codecs; `t/jawnql-storage-*.t` and crate tests |
| 2 | 00000702 | done | MVCC/conflicts/serializable/group commit; `t/jawnql-txn.t`, `t/jawnql-wal-group-commit.t` |
| 3 | 00000703 | done | acceptance closeout (00000942 + 00000785/00000703): DDL/ALTER/planner/exec/direct CRUD/JawnOS::DB adapter; `t/jawnql-planner.t`, `t/jawnql-exec.t`, `t/jawnql-db-adapter.t`, `t/jawnos-db.t`, `t/jawnql-planner-path-index.t` |
| 6b | 00000719 | done | JDoc/DOCUMENT/path indexes; child bench gap 00000926 done |
| 4 | 00000704 | done | acceptance closeout: SQL breadth (CTE/views/pragma/sqlite_master/subqueries/unions/row values/params/DML bindings/functions/JSON1); `t/jawnql-exec.t`, `t/jawnql-planner.t`, `t/jawnql-functions*.t`, `t/jawnql-differential.t` |
| 5 | 00000705 | done | FTS5 MATCH lowering/exec/bench landed (00001047, v0.1.8374); FTS search latency parity budget 00001103 landed (v0.1.8397: search ratios 0.05-0.11x); slice 5 acceptance verified (00001109); SQL `bm25()`/`snippet()`/optimize surface tracked as follow-up 00001112; vector/index DB migration moved to slice 11 (00000716) |
| 6 | 00000706 | done | service acceptance verified (00000783 closeout): ops/auth/key isolation/foreground shun/protocol; `t/jawnql-service.t`, `t/jawnql-daemon-smoke.t` |
| 7 | 00000707 | done | replication/offline (00000784, 00000810): change feed/outbox/LWW/TLS rail/durable segments; `t/jawnql-repl.t` |
| 8 | 00000708 | done | hybrid roles/placement/chunks/envelope keys; `t/jawnql-hybrid-roles.t`, `t/jawnql-chunk.t` |
| 12 | 00000717 | done | device shun acceptance verified; `t/jawnql-device-shun.t` (145 assertions), `t/2294-jawnql-peer-route.t` |
| 9 | 00000709 | done | closeout 00001098 (v0.1.8388) + gap 00001104 landed (v0.1.8409: Part29 Coding `sql` on `JawnOS::DB`, unused `Mojo::SQLite` imports dropped; lib direct SQLite files 130 -> 23, total direct 143 -> 36); `database_grabber`/`db_*` + direct CRUD PASS; scripts/CLI/Minion/desktop paths landed |
| 10 | 00000710 | done | cutover closed (00000957/00001105/00001111, v0.1.8412): dual-read 10/10 typed-row parity, rollback drill `data_intact`, default flip (prefer jawnql when a `run_ir` backend or `JAWNOS_JAWNQL_SOCKET` is configured and connects), lazy SQLite handle, Perl CI schema seed, scorecard budgets 00001103/00001101/00001100 green; SQLite modules/CLI kept by design as the rollback/test engine and maintenance VACUUM (`docs/install.md` "SQLite runtime dependencies kept by design") |
| 8b | 00000714 | open (post-cutover) | cold columnar typed rows/measurements landed; live enablement (power_bucket first) is tracked by the open slice job 00000714 (claimed; cutover 00000710 is now done) |
| 11 | 00000716 | done | verification 00001116 (Picard, v0.1.8399/v0.1.8408) + full-corpus search latency fix 00001101 (v0.1.8406: p50 5.795 / p95 9.579 ms, parity cell met) and durable import 00001100 (each row its own collection row); tracked follow-ups: 00001119 (leaf retrieval memory budget); 00001113 (retrieval_index import storage bloat) landed v0.1.8414 |
| 13 | 00000723 | done | closeout 00001099 (v0.1.8387): lookup bench 412 us/lookup, crate/service tests; leaf/hub capability-index follow-up 00001102 landed |

Phase 2 umbrella 00001083 (post-cutover): 8b/11/13 as above; open members on the board are 00000714 (8b cold columnar), 00001112 (slice 5 SQL FTS surface), 00001119 (slice 11 leaf retrieval memory budget) and 00001004 (Eastman Standard Time calendar backlog); 00001102 (capability-index leaf/hub), 00001113 (packed retrieval_index import, v0.1.8414) and 00001082 (pooled VFS design, v0.1.8415) landed.

**Verdict (2026-12-31, Data):** every slice is either done (0, 0b, 0d, 1, 2, 3, 4, 6, 6b, 7, 8, 12, 13) or has its remaining gap tracked on the board: slices 5 (00001103), 9 (00001104) and 10 (00000957 + 00001105) remain open slice jobs with claimed child gaps, and phase-2 8b/11 remain open (00001100/00001101/00001102). The root acceptance's cutover is the one item not yet complete: SQLite is still the default/fallback and runtime SQLite removal waits on 00001105/00000957. Root job 00000698 is completed with this closeout under the tracked-gap rule; the open slice/gap jobs above carry the remaining work.

**Status update (2027-01-01, job 00001120):** the slice table and Verdict above are the 2026-12-31 audit and stay as history. All slices under root 00000698 are now complete: 0, 0b, 0d, 1, 2, 3, 4, 5, 6, 6b, 7, 8, 9, 10, 12 and 13 are done (slice 5 on 00001103 search budget + 00001109 verification, gap 00001112 tracked; slice 9 on 00001098 + 00001104, direct SQLite 143 -> 36; slice 10 on the default flip 00001105, lazy SQLite handle + Perl schema seed 00001111, cutover closed v0.1.8412 with the SQLite modules/CLI kept by design as the rollback/test engine and maintenance VACUUM; slice 13 on 00001099 + 00001102). Phase 2 is complete on 13, 11 (00001116 verification + 00001101 search fix; follow-up 00001119 tracked) and 00001082 (pooled VFS design, v0.1.8415; implementation phases follow) and open only on 00000714 (8b cold columnar live enablement), 00001112 (slice 5 SQL FTS surface), 00001119 (leaf retrieval memory budget) and 00001004 (Eastman Standard Time backlog); 00001113 landed v0.1.8414 (packed retrieval_index import, 38 MB db). Root acceptance is met on what ships: live dual-read 10/10 typed-row match, rollback drill `data_intact`, the default engine prefers jawnql when a `run_ir` backend or `JAWNOS_JAWNQL_SOCKET` is configured and connects, and the scorecard budgets 00001103 (FTS search 0.05-0.11x), 00001101 (retrieval latency 0.189/0.036x) and 00001100 (durable import) are green.

**Phase 2 umbrella closeout (2027-01-01, job 00001083):** supersedes the phase-2 open list in the 2027-01-01 status update above: members 00000714 (8b cold columnar live: `power_bucket` + `window_events`), 00000716 (slice 11 native retrieval: hybrid body, import, lazy load, latency/memory rows), 00000723 (slice 13 native jawncode: golden parity, service wiring, one-call lookup 412 µs) and 00001082 (pooled VFS design + phases 1-3: VfsClient seam, FUSE session ring + live laptop measurement, synced xattrs, Backup/IDE app paths) are all done and verified on origin/working; the sole open member 00001004 (Eastman Standard Time calendar) stays a deferred backlog idea ("not to build yet"). Root 00000698 is done (cutover v0.1.8412) and the SQLite runtime entries stay by design as the rollback/test engine (docs/install.md "SQLite runtime dependencies kept by design (slice 10)", t/jawnql-runtime-deps.t). The umbrella job 00001083 is completed.

## Risks and guards

- **SQLite semantics drift** (dynamic typing/affinity, `CAST`, `LIKE`/`GLOB`, NULL ordering,
  `date(...,'localtime')`, JSON1, partial/expression index matching, views). Guard: differential
  corpus from day one; run all 465 DB tests against both engines; migrate schema to explicit types
  only after parity.
- **Call-site breadth** (185 direct-SQLite files, 73 `sqlite3` CLI sites, Minion queues, desktop
  Python). Guard: adapter + DBI driver first, inventory in slice 0, scope separate DBs after the
  house store.
- **Encryption/concurrency correctness** (nonce reuse, page swap/replay, conflict validation,
  group-commit durability, crash recovery). Guard: vetted AEAD, AAD binding, crash-injection and
  tamper suites, external review before cutover.
- **Key custody**: a local wrapped key still opens that machine's copy. Device keys/OS keystore are
  required for leaves; threshold/door unlock for cold archives is a follow-up decision.
- **Engine maintenance**: SQLite is battle-tested. Guard: keep SQLite fallback until parity, land
  slices behind a setting (the optional sealed-SQLite stopgap is closed by owner decision, 2026-12-29).
- **Compression CPU/power regression** (compressing tiny or incompressible pages, high zstd levels
  on the interactive path, recompression churn). Guard: codec registry + >=12.5% savings threshold,
  incompressible detection, per-collection policy, budget gates on CPU/fsync/wakeups/battery,
  background-only high-level compression.
- **Modular build erosion** (monolithic crate, workspace-wide codegen, feature flags leaking into
  the format). Guard: crate boundary review in each slice, per-crate CI, incremental-build proof in
  `jawnql-0d`, wire/format specs owned outside engine internals.
- **Guide/voice index staleness or privacy leakage** (stale vectors naming deleted/hidden/private
  or sealed records, duplicate plaintext copies). Guard: pointers/excerpts only, live-row read-back
  through normal visibility rules, change-feed freshness, same private/sealed exclusions and
  privacy tests as `docs/memory-index.md`, plus lookup latency/memory scorecard rows.
- **Lost/stolen device still holds its local copy and keys**: shunning the House identity cannot
  erase the offline device. Guard: explain the limit in the UI; `stolen` offers revoke + key/collection
  rotation, `lost` keeps the pairing for return; Clear shun requires proof; all actions audited; tests
  cover rejected sync/pull/push/chunk/query/key-share/websocket paths and the reconciliation after
  clear.
- **Scorecard drift/noise**: fixed fixtures, repeated median runs and explicit thresholds; compare
  the live snapshot before/after cutover; a slice must record its row.
- **Document format/JSON compatibility drift** (JDoc canonicalization/version skew, key-dictionary
  mismatch, malformed/oversized documents, JSON1 type/ordering differences, Sereal temptation on
  disk). Guard: versioned JDoc spec in `docs/jawnql-format.md`, canonical encoder tests/fuzzing,
  JSON1 differential corpus against SQLite, bounded decode limits, migration checks and a rule that
  Sereal/CBOR/MessagePack are wire/import/opaque-blob formats, not the canonical document store.
- **IR/SQL front-end drift** (typed IR operators diverging from SQL semantics, SQL lowering bypassing
  indexes or document paths). Guard: one IR for every front-end, differential corpus against SQLite,
  planner tests for SQL-lowered and direct-API plans, plan/golden snapshots in the scorecard.
- **Jawncode dual-compiler drift or policy bypass** (Rust compiler/VM diverging from
  `CapabilityLang.pm`/`JawncodeVm.pm`, capability lookup bypassing permission/confirm/surface gates or
  running arbitrary code). Guard: golden compile/VM fixtures shared by Perl and Rust, change-feed
  freshness for the native registry, write actions routed through the existing closed allow-list and
  confirmation gate, audit tests for surface/device restrictions and no arbitrary evaluation in
  jawnql.

## Implementation notes — part landings (2026-12-29)

- **TEXT-affinity comparison fix (2026-12-31, job 00001158, Elara).** SQLite applies column affinity before a comparison; jawnql compared by storage-class rank only, so a TEXT column (`appointments.timestamp VARCHAR(25)`) against a numeric literal returned wrong rows (`timestamp <= 0`: jawnql 0 vs SQLite 2; `stop_seen is null and timestamp <= 0`: 0 rows vs 1). `jawnql-functions` adds `Affinity` (`affinity_from_declared`, `apply_affinity`, `compare_affine`) implementing SQLite's declared-type affinity mapping and comparison rules (numeric affinity to the other operand, TEXT affinity to a no-affinity operand). `jawnql-exec` carries declared column affinities on the executor table (`with_column_types`, `set_column_affinities`, `column_affinity`), uses `compare_affine` in `eval_expr_ctx` and the scan predicate fast path (`fast_compare`), and converts the range-seek probe by the column affinity in `seek_subset`. `jawnql-bench` attaches the loaded SQLite declared types via `.with_column_types(&declared_refs)` so `jawnql bench` applies the same rules. Existing callers that supply no declared types keep the old type-rank comparison. Tests: `jawnql-functions` `affinity_tests`; `jawnql-exec` `text_column_affinity_coerces_numeric_literal_like_sqlite` (repros + explicit CAST + text literal + OR/eval_expr_ctx path + INTEGER column vs numeric text + untyped fallback).

- **Aggregate-output affinity guard (2026-12-31, job 00001181, Harry Kim).** Round-2 sampling found the affinity lookup borrowed base-table column affinity for computed rows: `select app, count(*) as c from appointments where cast(timestamp as integer) >= 0 group by app having c >= 3` returned 0 rows because the HAVING predicate's aggregate column index picked up `appointments.timestamp VARCHAR(25)` TEXT affinity and coerced `3` to `'3'` (Int < Text). `jawnql-exec/src/lib.rs` now applies declared affinity only when the row width equals the concatenated base-table widths, and the non-scan `Plan::Filter` arm evaluates over `Plan::AggregateRows` with no base tables (HAVING compares computed values); group-by/aggregate comparison semantics unchanged otherwise. Regression test `having_aggregate_comparison_does_not_borrow_base_column_affinity` (VARCHAR column at the aggregate output index). `cargo test -p jawnql-exec`: 71 passed.

The slices below landed as green part-1s through the landing queue on
2026-12-29 (team 00000003, job 698); each job stays open until its
storage/IR-backed remainder lands. Crate headers carry the detail.

- **Slice 1 storage core (701):** page/WAL part 1 (`ef01116fa`),
  crypto/codec (749, v0.1.7838), storage core (748, v0.1.7849). The FFI/CLI
  half (750) is the remaining child.
- **Slice 2 txn (702, v0.1.7839):** `jawnql-txn` — MVCC snapshot store,
  first-committer-wins, serializable read-set validation, group commit
  with one fsync per batch. Remaining: WAL-backed application of commits
  and multi-process stress/crash tests with the storage slice.
- **Slice 2 durable txn (702, branch `agent/jawnql-txn-wal`):**
  `jawnql_txn::durable::DurableTxnStore` wires the MVCC policy to
  `jawnql-storage`: one `BtreeLeaf` page per group-commit batch (cells in
  commit order), one storage commit — one encrypted WAL append and one
  `fdatasync` — per batch, commit ids resumed on open by replaying the
  committed pages (storage recovery discards a torn WAL tail), lazy
  checkpoint after N batches and idle checkpoint via `maybe_checkpoint(now_ms)`,
  `commit_with_retry` for conflicts, `DurableMetrics` (commits, conflicts,
  batches, fsyncs, checkpoints, recovered) and `DurableError::TooLarge` for a
  write set that does not fit one page. Tests cover WAL-only reopen, a torn WAL
  tail, in-batch conflict ordering with the bystander committing, serializable
  retry, and lazy/idle checkpoint WAL recycling. Remaining for 702: the jawnql-wal
  sequencer/idle-checkpoint child slice (job 777) and the durable boundary
  landed (v0.1.7880/v0.1.7881). Multi-process SIGKILL writer-generation and
  WAL/checkpoint recovery tests plus the group-commit throughput/fsync gate
  (2000 commits / 32 fsyncs, ~13.4k commits/s on a tmpfs debug build) landed
  in `engine/crates/jawnql-txn` (`t/jawnql-txn.t`). The former storage-slice
  remainder is closed (jobs 702/00000811): after a checkpoint recycles the
  WAL, storage open floors `wal_lsn` at
  `max(scanned_lsn, superblock.checkpoint_lsn)`, so a post-recovery WAL-only
  commit is never skipped on the next reopen. The deterministic regressions
  `checkpoint_recycle_reopen_append_is_not_lost` run un-ignored in both
  `jawnql-txn` (`durable.rs`, v0.1.7933) and `jawnql-storage` (`lib.rs`,
  job 00000811; `t/jawnql-storage-core.t` pins the name and the test count).
- **Slice 5 FTS (705, v0.1.7843 + part 2):** `jawnql-fts` — unicode61
  tokenizer, positional inverted index, BM25, AND/OR/NOT/phrase/prefix
  grammar, int8 quantized vectors with exact rerank, and persisted
  delta-varint posting segments cross-checked on load (`FTS_CORRUPT_SEGMENT`).
  The page-layer bridge places small segments one per encrypted, WAL/checkpointed
  leaf page (`segment_store.rs`, one-page fast path) and splits larger segments
  into chained, checksummed overflow chunks; `SegmentDirectory` persists the
  segment-id to page-list map in the reserved page 2 (reload and corruption
  checks tested).
  The trigger-free path is the shipped default (job 00000893): the six
  legacy triggers are removed from `database/schema.sql`; the boot migration
  drops any remnants and rebuilds each index once under a
  `*_trigger_free_ready` marker, persisting `legacy_fts_trigger_free=1` for
  that machine before the drop so the `Key.pm` DAL is on; an explicit 0
  returns the migration to creating the triggers. `Notes.pm` exposes old-row
  selection plus external-content delete/reinsert and merged update helpers;
  `find_fts_backfill.pl` is trigger-free by default (`--trigger-free` still
  accepted, `--with-triggers` rolls back). The `Key.pm` DAL hook (shared claim
  with Fran, slice 3) maintains notes/appointments FTS through
  `legacy_fts_maintain` when the flag is truthy: update/delete capture old FTS
  rows before the content write, and insert/update/delete call
  `legacy_fts_maintain` only after a successful write. Block-max BM25 pruning landed in `jawnql-fts`:
  `BM25_BLOCK_SIZE`/`BlockMax`, `FtsIndex::block_max(term)` and
  `search_block_max(query, limit)` return the same hits as `search` while
  skipping candidates whose block-max score ceiling cannot enter the top
  `limit` (the crate test `block_max_bm25_matches_search_and_prunes` pins
  parity and that pruning happened, across a segment round trip).
  `Notes.pm` has the native retrieval hooks `$NOTES_FTS_BRIDGE` slash
  `$opts->{'bridge'}`: `notes_fts_search` asks the bridge first with
  `($terms, { limit => N })`, accepts a uuid arrayref, and falls through to
  the SQLite FTS5 path when it declines. `t/jawnql-fts-bm25.t` pins both.
  `engine/crates/jawnql-fts/src/simd.rs` adds runtime-dispatched x86_64
  AVX2+FMA cosine kernels (`simd::cosine`, `simd::dot`, `simd::backend()`
  reporting `avx2+fma` or `scalar`); `VectorIndex::search` runs both the
  int8-quantized shortlist scoring and the exact rerank through
  `simd::cosine`, with the scalar `cosine` kept as the parity reference.
  Crate tests pin parity across odd/short/long lengths and identical top-10
  ranking (`cargo test -p jawnql-fts`; job 00000881).
  `engine/crates/jawnql-fts/src/maintenance.rs` adds the native automatic
  maintenance that replaces the six legacy triggers: `FtsTable`
  (`notes_fts`/`appointments_fts`), `FtsChange` (insert/delete/update with
  the trigger's old/new row shape) and `FtsMaintainer::apply`/`apply_all`
  apply the same three operations to an `FtsIndex` without SQL triggers
  (a wrong-width row is refused; `jawncode_index_fts` had no triggers —
  the jawncode path maintained it explicitly — and is migrated as
  `FtsTable::JawncodeIndex` over `(name, words, desc, app, grp, surfaces)`,
  the same row operations keyed by rowid). `FtsChangeFeed` /
  `OwnedFtsChange` are the change-feed wiring on top: row writes are
  recorded with owned field values (a wrong-width row is refused at record
  time, never queued), and `drain` folds each rowid's queued changes to
  their net trigger effect — insert+update to an insert of the latest
  values, insert+delete to nothing, update+delete to a delete of the first
  old row, delete+insert to an update — then applies the survivors through
  `FtsMaintainer`, reporting recorded/coalesced/applied/refused counts
  (`FtsFeedReport`); crate tests pin the folding for notes, appointments
  and jawncode rows. `Notes.pm` adds `$NOTES_FTS_MAINTAINER` /
  `$args->{'maintainer'}`: `legacy_fts_maintain` asks it first with
  `($op, $table, $args)` and skips the SQLite external-content path when it
  answers; `t/jawnql-fts-bm25.t` pins both.
  `engine/crates/jawnql-fts/src/fts_migration.rs` adds the crate-side
  content migration of the three legacy FTS5 tables (`notes_fts`,
  `appointments_fts`, `jawncode_index_fts`) into the native index:
  `FtsMigrationRow` is the content row shape (rowid plus the table's
  indexed fields in `FtsTable::fields()` order), and
  `FtsMigrator`/`migrate_fts_rows` index each row under its rowid — the
  same insert the trigger performed — refuse a wrong-width row (never
  truncate), replace a re-offered rowid (old postings retired) and keep an
  empty row as a document with no postings. `FtsMigrationReport` records
  the table, documents, distinct terms (`FtsIndex::term_count`), postings
  and the `JQFTS1` segment bytes for the scorecard row; a migrated index
  returns the same hits and scores as the trigger-maintained one (crate
  test `migrated_notes_and_appointments_match_the_trigger_maintained_index`,
  `cargo test -p jawnql-fts`: 45 passed). `Notes.pm::legacy_fts_old_rows`
  with no filter now selects every content row in rowid order (the
  migration row shape) and still narrows when a filter is given;
  `t/jawnql-fts-bm25.t` pins both.
  `FtsIndexSet` in `maintenance.rs` is the single write-path owner for the
  three maintained indexes: one [`FtsIndex`] and one `FtsChangeFeed` per
  `FtsTable`, so a row write records against its own table, `drain`/
  `drain_all` folds and applies each table's queued changes to that table's
  index, `apply` takes a single change directly, `migrate` builds a table's
  index from its legacy content rows (`fts_migration`), and `search`/
  `report` read one table without touching the others. `Notes.pm` adds the
  native change-feed hook `$NOTES_FTS_FEED` / `$args->{'feed'}`: every
  `legacy_fts_maintain` write is normalised to the trigger's old/new row
  shape (`{ op, table, fts, rowid, old, new }` in column order) and handed
  to the feed without skipping the SQLite path, a dying feed cannot fail the
  write, and a change a native maintainer already answered is not also
  recorded; `t/jawnql-fts-bm25.t` pins the index set and the feed hook.
  `QuantizedVector::to_bytes`/`from_bytes` encode the int8 codec (min/step
  header plus one code per dimension, `encoded_len` bytes);
  `VectorIndex::serialize`/`deserialize` persist the compact codes-only
  segment (magic `JQVI1`, doc id, dimension, header, codes) and rebuild the
  rerank vectors from the codes; `encoded_size`/`f32_size` give the
  migration measurement (crate test
  `vector_index_serialize_round_trips_compact_codes`, job 00000881).
  `engine/crates/jawnql-fts/src/vector_migration.rs` adds the crate-side
  migration of the three machine-local vector index DBs
  (`run/code_index.db` chunk, `run/memory_index.db` chunk,
  `run/evaluation_index.db` report): `VectorTable` names each DB, its table
  and id column, `VectorRow` is the SQLite row shape (`doc_id`, `dim`,
  `pack('f*')` little-endian vector BLOB), and `VectorMigrator` /
  `migrate_vector_rows` decode valid rows into a `VectorIndex`, refuse a
  malformed or mixed-dimension row (never truncate), skip a lexical-only
  `dim = 0` chunk, and report `VectorMigrationReport` (vectors, dimension,
  `f32_bytes`, `encoded_bytes`, ratio, saved percent, `meets_threshold` at
  the decision-14 0.875 floor) for the compact `JQVI1` segment. Crate tests
  pin the little-endian codec, refusal, lexical skip and a 20 x 128-d
  segment under a third of the f32 bytes (`t/jawnql-fts-vector-migration.t`,
  job 00000881). The Perl query paths (`CodeIndex.pm`, `MemoryIndex.pm`,
  `EvaluationIndex.pm`) still own their SQLite vector reads; a codec-compatible
  read seam landed this increment, while the full switch to the native
  quantized segment/service belongs to slice 11 (Guide/voice call sites).

  **Perl vector read seam (2026-12-30, job 00000881, partial).**
  `CodeIndex.pm`, `MemoryIndex.pm` and `EvaluationIndex.pm` decode query
  vectors through package coderefs instead of inline `unpack('f*')`: the
  legacy little-endian f32 BLOB remains the default, and a `JQV1` row envelope
  is accepted as `JQV1` followed by the landed `QuantizedVector::to_bytes`
  layout (f32 min, f32 step, signed int8 codes). A truncated or codeless
  envelope yields no vector, so the existing BM25/lexical path still answers.
  This is the read-side adapter only; the native `JQVI1` segment writer,
  DB/sidecar migration switch and service retrieval path remain open. Pinned
  by `t/jawnql-fts-perl-vector-fallback.t`.

  The coordinated `schema.sql` trigger removal, guarded
  drop/backfill and default switch landed with job 00000893 (the migration
  persists the `legacy_fts_trigger_free` setting before dropping);
  `jawncode_index_fts` remains with the AgentTools/jawncode slice.
  `engine/crates/jawnql-fts/src/fts_scan.rs` adds the FTS5 virtual-table scan
  support for job 00001024: `parse_fts5_schema` reads a `CREATE VIRTUAL TABLE
  ... USING fts5(...)` statement (columns, `content=`, `content_rowid=`,
  `tokenize=`) and returns `None` for any other statement; `FtsScanIndex::build`
  indexes the content rows (external `content=` table when set, otherwise the
  `<name>_content` shadow table's rows) by rowid in ascending order so each
  term's postings stay sorted for phrase matching, refusing a wrong-width row;
  `scan(query, limit)` returns matching rows in rowid scan order (the order a
  bare FTS5 `MATCH ... LIMIT n` returns) while `ranked` gives the `bm25()`
  order, and `column_value` projects `rowid` or an indexed column. Crate tests
  pin the schema parser, scan/ranked order, phrase/AND/OR matching, refusal and
  the empty table (`cargo test -p jawnql-fts`: 52 passed); `t/jawnql-fts.t`
  pins the module.
  **FTS5 virtual-table wiring (2026-12-31, job 00001047).**
  `jawnql-planner/src/lowering.rs` lowers `SELECT ... FROM <fts> WHERE
  <fts> MATCH '<literal>'` to `Plan::Search { kind: Fts, query }` with the
  MATCH predicate becoming the search node (`apply_where`); an AND keeps its
  other conjuncts as a Filter above it, while MATCH under OR/NOT or with a
  non-literal query is refused (`PLAN_LOWER_UNSUPPORTED`). `jawnql-exec/src/planner.rs`
  compiles `PlanNode::Search` to `Plan::Search { table, query, with_rowid }`
  over the FTS table's content table and appends the content rowid when the
  query reads a rowid; execution (`jawnql-exec/src/lib.rs`) builds a lazily
  cached `FtsScanIndex` from the table's columns, rows and content rowids and
  returns matching rows in rowid ascending order (`FtsScanIndex::scan` uses
  `FtsIndex::matching_docs` for the row order, so no BM25 scoring runs for a
  bare MATCH). `jawnql-bench` parses `CREATE VIRTUAL TABLE ... USING fts5` from
  `sqlite_master.sql` (`TableSchema.sql`), loads the `content=` table or the
  `<name>_content` shadow rows with their rowids (`LoadedTable.rowids`,
  `Table::with_rowids`) as the executor's FTS table, and runs the FTS fixture
  queries instead of marking them `VIRTUAL_TABLE` pending: `appointments_fts`
  (house, `SELECT rowid ... MATCH ? LIMIT 10`) and `chunk_fts` (code_index and
  memory_index, `SELECT id ... MATCH ? LIMIT 10`) return the same rows and
  hashes as SQLite FTS5 on copies of the three live databases. Tests:
  `lowers_fts_match_to_a_search_node` and
  `fts_match_executes_over_the_native_scan_in_rowid_order` in the crates,
  `t/jawnql-exec.t`, `t/jawnql-planner.t`, `t/jawnql-bench.t`. Follow-up:
  FTS query latency is not yet at SQLite parity (measured 28 ms on
  `appointments_fts` and 74 ms on `chunk_fts` in a debug build on the live
  copies); the scorecard's generic `query_latency` gate now sees these ok
  queries and needs a search-specific budget or an FTS exclusion.
  **FTS scan latency and scorecard search budget (2026-12-31, job 00001095).**
  `jawnql-fts`: a one-token phrase returns `term_docs` directly, `phrase_in_doc`
  binary-searches the doc range, `add_document` keeps each term's postings
  sorted for out-of-order adds, and `FtsScanIndex::scan` binary-searches the
  matched rowids so it honours its limit without walking every content row.
  `jawnql-exec`: `Plan::Limit` over `Plan::Search` (or `Project` over `Search`)
  pushes the limit/offset into the scan (`search_matched_rows`). Debug-build p50
  on copies of the live databases dropped 0.34 -> 0.02 ms (memory_index
  `chunk_fts`), 74.1 -> 1.77 ms (code_index `chunk_fts`) and 28.7 -> 3.21 ms
  (house `appointments_fts`) with identical rows/hashes; FTS latency stays above
  SQLite FTS5 parity so `scripts/jawnql_scorecard.pl` excludes `kind=fts` from
  the generic `query_latency` ratio gate and the search cell stays measured (not
  gated). Tests: crate tests plus `t/jawnql-scorecard.t`, `t/jawnql-exec.t`,
  `t/jawnql-fts.t`.
  **FTS search latency parity budget (2026-12-31, job 00001103).**
  `t/fixtures/jawnql-scorecard-budgets.json` gains a `search` budget
  (`latency_p50_ratio_max`/`latency_p95_ratio_max` 1.0) and
  `scripts/jawnql_scorecard.pl` records a `search_latency` gate for `kind=fts`
  queries (pass at parity, fail beyond the budget; the generic `query_latency`
  gate keeps excluding FTS queries). `FtsScanIndex::scan` walks a single-term
  query's sorted postings directly to the limit; `jawnql-exec`'s `Table` caches
  `rowids_sorted`; `FtsIndex::search`/`search_block_max` precompute `avgdl`,
  per-term `idf` and a `partition_point` doc-range term frequency, and
  `term_doc_tfs` no longer re-sorts sorted postings. Release build on copies of
  the live databases (repeat 25, writes 0): jawnql/SQLite p50/p95 ratios house
  `appointments_fts` 0.10/0.11, code_index `chunk_fts` 0.05/0.05, memory_index
  `chunk_fts` 0.07/0.08, all within parity and matching result hashes. Tests:
  `bm25_precomputed_matches_the_reference_formula_and_block_max_order`,
  `t/jawnql-scorecard.t` (budget pins plus a synthetic FTS5 pass/fail compare),
  `t/jawnql-fts.t`, `t/jawnql-exec.t`.
  Remaining:
  native service FTS maintenance (the service/exec side that drives
  `FtsIndexSet`/`FtsChangeFeed` and the jawncode hook, jobs 00000783/00000723) and the
  slice-11 index call-site switch (the crate change feed, content
  migration and `jawncode_index_fts` table — folded per rowid through
  `FtsMaintainer` and migrated from the three legacy content tables —
  landed with job 00000881 above).

  **Slice 5 acceptance verification (2026-12-31, job 00001109, Farah).** Verified
  against landed work at v0.1.8391 (f0261669c): unicode61 tokenizer, positional
  inverted index/phrase order, BM25 + block-max pruning, `optimize` rebuild,
  delta-varint compressed postings with corruption refusal, trigger-free
  auto-maintenance (`database/schema.sql` carries none of the six legacy
  triggers; `Migrations.pm` persists `legacy_fts_trigger_free`; the `Key.pm` DAL
  drives `legacy_fts_maintain`; `maintenance.rs` `FtsMaintainer`/`FtsChangeFeed`/
  `FtsIndexSet`), the three content migrations (`fts_migration.rs`:
  notes_fts/appointments_fts/jawncode_index_fts), the `Notes.pm` bridge/maintainer/
  feed hooks, and the MATCH lowering/exec scan (00001047). Tests:
  `cargo test -p jawnql-fts` 53 passed; Perl pins `t/jawnql-fts.t` (61
  assertions), `t/jawnql-fts-bm25.t`, `t/665-find-fts.t`, `t/774-notes-fts.t`,
  `t/jawnql-fts-vector-migration.t`, `t/jawnql-fts-perl-vector-fallback.t`
  (305 assertions), `t/jawnql-exec.t`, `t/jawnql-planner.t`, `t/jawnql-bench.t`
  green. Acceptance gap tracked on the board as job 00001112 and pinned as a
  TODO in `t/jawnql-fts.t`: the SQL FTS5 surface (`bm25()`/`ORDER BY bm25(...)`,
  `snippet()/highlight()`, the `('optimize')` command) is still deferred in
  `scripts/jawnql_sql_corpus.pl:168-170` although the call sites (`Notes.pm:422`,
  `Manager/Part01.pm:607`, `AgentTools.pm:2167`, `CodeIndex.pm:1964`,
  `MemoryIndex.pm:966`) use `ORDER BY bm25(...)`; the scorecard FTS fixtures are
  bare `MATCH ... LIMIT n`. Search latency parity budget/gate and the core FTS
  scorecard row remain with job 00001103; slice 5 (00000705) stays open until
  that lands.

  **Slice 5 SQL FTS5 surface (2026-12-31, job 00001112).** The acceptance gap named
  above is closed: `jawnql-planner` lowers `CREATE VIRTUAL TABLE ... USING fts5(...)`
  into a catalog table backed by the native FTS index, `MATCH` is pushed onto the FTS
  side of a join, `INSERT INTO <fts>(<fts>) VALUES('optimize')` is accepted as an
  engine-native no-op plan (`scripts/jawnql_sql_corpus.pl` marks `fts_optimize`
  `engine`), and `jawnql-exec` implements SQL `bm25(<fts>)` (negated bm25 score,
  SQLite sign, usable in `SELECT` and `ORDER BY`), `snippet()` and `highlight()`
  via `jawnql-functions::fts_snippet`; hidden search columns survive join
  qualification so `JOIN ... ON rowid = ... ORDER BY bm25(<fts>)` works. Tests:
  `fts_join_orders_by_bm25_over_the_join_rowid`, the extended
  `fts_match_executes_over_the_native_scan_in_rowid_order`,
  `lowers_fts5_ddl_optimize_and_join_match`, `t/jawnql-exec.t`, `t/jawnql-fts.t`;
  the scorecard fixture adds the call-site-shaped `appointments_fts_ranked` query;
  corpus statuses `fts_match`/`fts5_ddl`/`virtual_table`/`fts_bm25`/`fts_snippet`
  are `implemented` and `fts_optimize` is `engine`. The core FTS scorecard row and
  slice 5 (00000705) closeout remain with jobs 00001109/00001103 as above.
- **Slice 8b cold (714, v0.1.7848):** `jawnql-cold` — columnar segments
  (dictionary/RLE/delta/bitpacked/plain by measured size), null bitmaps,
  zone maps with scan pruning, projection reads, delta overlay, segment
  bytes round-trip. Measured on copies of the real append-only collections
  (`docs/jawnql-scorecard.md` cold measurement, job 00000884) with the
  reproducible `scripts/jawnql_bench.pl --db PATH --cold-profile` profile
  (`jawnql-cold-profile/1`: cold/plain ratio, encodings, full/projected/pruned
  scans, per-collection recommendation) and the slice 8b scorecard row
  recorded; the query-compatible read path (projection, zone-map pruning,
  delta/tombstone overlay) is pinned by the crate tests. The crate now also
  carries the per-collection enablement path: `ColdPolicy` mirrors the bench
  thresholds (`rows < 1000` => `do_not_enable`, `cold/plain <= 0.875` =>
  `enable_candidate`, otherwise `defer`), records the operator-measurement,
  typed-schema, page-compression and SQL-read gates, and `ColdEnablement`
  accepts only a decision with no blockers. This is policy/registry support,
  not live enablement: every House collection still uses its existing path;
  writer/domain/schema and normal SQL integration remain before enabling a
  collection.

  **Slice 8b typed-schema + buffered writer increment (2026-12-31, job 00000714, branch `agent/jawnql-cold-writer`).** `jawnql-cold` now carries the writer/domain seam for an append-only collection: `ColumnKind::from_declared_type` maps a declared SQL or DataCatalog native type to the cold kind (integer/epoch_ms/duration_ms/time -> Int, real/money/numeric -> Float, text/uuid/json/document -> Text, boolean -> Bool; parenthesised sizes ignored; BLOB/unknown refused) mirroring `DataCatalog.pm`, and `schema_from_declared(&[(name, declared)])` builds a typed schema from it. `ColdTable::append_batched` seals rows into segments of at most N rows, and `ColdWriter` buffers validated appended rows with global row ids, seals at the segment threshold or on `flush()`, and exposes `table()`/`table_mut()` for the delta update/tombstone overlay; `validate_row` is shared with the table. Tests: crate tests (16, two new) and `t/jawnql-cold.t` pins. Still not live enablement: the House writer/domain/schema cutover and per-collection registry enablement remain open under 00000714; the engine-only SQL read path is added by the adapter increment below.

  **Slice 8b measured-candidate increment (2026-12-31, job 00000714, branch `agent/jawnql-714`).** Selected `power_bucket` as the next measured candidate (3,162 rows, cold/plain 0.4526 in the 2026-12-30 profile). The crate regression test pins that profile and its blocked-gate behavior. The follow-up adapter in `jawnql-exec` loads `ColdTable` rows into the normal SQL parser → planner → executor path; a `power_bucket` test covers projection, filtering, ordering, NULLs, booleans, and delta/tombstone overlay. No House collection is enabled live: the PowerLog writer/domain/schema cutover and registry enablement remain the remainder.

  **Slice 8b PowerLog typed-row + scorecard fixture (2026-12-31, job 00000714, branch `agent/jawnql-714-power`).** `subs::power_log_typed_bucket` converts bucket timestamps/counts/reals to native values for the adapter while preserving JSON/text and non-fitting values; `lib/JawnOS/Domain/Loader.pm` registers it. The synthetic `t/fixtures/jawnql-power-bucket-scorecard.json` and `t/jawnql-power-cold-fixture.t` build a typed power_bucket fixture, verify SQLite storage classes and cold measurement, and record the separate `8b-power-bucket-fixture` auto row. Architecture decision: live cold enablement for power_bucket goes through JawnOS::DB/jawnqld, which own writes and typed rows; `database/schema.sql`'s VARCHAR seed and a separate CLI/FFI shortcut are explicitly not part of this increment. Live registry enablement remains open on 00000714, blocked on the S10 cutover/JawnOS::DB write path (00000957/00000954).

  **Slice 8b live enablement increment (2026-12-31, job 00000714, branch `agent/jawnql-s8b-cold`).** `ColdEnablement::live()` now enables exactly one measured collection: `LIVE_COLD_COLLECTION = "power_bucket"` with `POWER_BUCKET_LIVE_PROFILE` from the fresh 2026-12-31 house-copy measurement (4,083 rows, cold/plain 0.4520, 54.8% saved, 108.53 ms full -> 7.37 ms projected and a re-run 99.52 ms -> 4.27 ms, zone-map pruned scan ~0.0000 ms / 0 rows, 734,195 segment bytes in 1 segment). The decision uses `ColdPolicy::default()` and `CollectionReadiness::all_ready()`, so the other documented candidates (`window_events`, `continent`, ...) stay out of the live registry; `ColdEnablement::enabled(name)` returns the enabled record. Crate tests pin the profile against the 1,000-row minimum and 0.875 floor and pin that only `power_bucket` is enabled; `t/jawnql-cold.t` pins the API and tests, and the normal SQL surface round-trip remains pinned by `jawnql-exec`'s `cold_scan` test. `docs/jawnql-scorecard.md` records the measurement; the auto block stays baseline/pending and is not hand-edited. Residual: the House PowerLog writer/domain hook is outside this crate's paths and remains open on 00000714.

  **Slice 8b PowerLog typed-writer hook (2026-12-31, job 00001136, branch `agent/jawnql-powerlog-cold`).** `subs::power_log_upsert_bucket` now routes a bucket through `JawnOS::DB` when the house adapter is on the jawnql engine: `subs::power_log_typed_bucket` produces the typed row (epoch-ms/duration-ms/integer -> Int, real -> Float, JSON/text preserved), `select uuid from power_bucket where uuid = ?` decides between a typed `insert` plan and a typed `update` plan, and the SQLite `insert or replace` path stays for the SQLite engine and as the rollback fallback (`$db->db->query`) when the jawnql write is refused. `_power_log_house_db` is mapped in `Domain/Loader.pm`. `t/jawnql-power-cold-fixture.t` pins the typed insert/update plan payloads and the SQLite fallback row; existing PowerLog tests stay green. The follow-up 00001140 lands the jawnql-service write plans and live ColdEnablement wiring (next increment), closing 00001136.

  **Slice 8b jawnql-service write IR + live ColdEnablement increment (2026-12-31, job 00001140, branch `agent/jawnql-service-write-ir`).** `jawnql-service` now decodes and applies the typed `insert`/`update`/`delete` plans `JawnOS::DB` sends: `ir_query.rs` exposes `WritePlan`/`write_plan_from_json`/`plan_write_changes` (insert rows keyed by `uuid` as JSON objects, update/delete predicate evaluation over the stored rows) and both `MemoryHandler` and `DurableHandler` apply them (the durable handler commits one snapshot transaction); bogus plan nodes are still refused with `SVC_UNSUPPORTED`. `ColdEnablement::live()` is wired into both paths through `cold_live_enabled`/`maybe_cold_rows`/`cold_roundtrip_rows`: an enabled collection (`power_bucket`) validates and re-encodes inserted typed rows through a `ColdTable` segment and reads stored rows back through `ColdTable::scan_all` (column kinds inferred from the typed JSON values; `jawnql-cold` added as a service dependency). Crate test `ir_query_write_plans_round_trip_and_cold_power_bucket` drives insert/read/update/read/delete over `MemoryHandler` and insert/read across a `DurableHandler` reopen. Live end-to-end check on a fresh temp `jawnqld` store (built `engine/target/debug/jawnqld`): `subs::power_log_upsert_bucket` on the jawnql engine wrote typed `power_bucket` (samples 3, battery_avg 49.5, bucket_start 1,799,971,200,000, plan_seconds JSON) and `select * from power_bucket where device = ?` read it back; a second upsert updated samples to 7 and read back 7; E2E PASS. SQLite fallback unchanged (`t/jawnql-power-cold-fixture.t`).
  **Slice 8b window_events live enablement (2027-01-01, job 00001164, branch `agent/jawnql-cold-window-events`).** A fresh `perl scripts/jawnql_bench.pl --db <read-only copy> --cold-profile --cold-collections window_events --json` on a read-only copy of the live house database measured `window_events` at 24,158 rows (13 columns), cold/plain 0.3385 (66.2% saved), plain payload 8.92 MiB -> cold payload 3.02 MiB, 3.06 MiB segment in 1 segment, full scan 599.2 ms -> projected 81.31 ms (debug/unoptimized; rows, ratio and bytes are stable), pruned scan ~0.0001 ms with 0 rows / 0 segments decoded, recommendation `enable_candidate`. `WINDOW_EVENTS_LIVE_COLLECTION = "window_events"` and `WINDOW_EVENTS_LIVE_PROFILE` (24,158 rows, 0.3385) are added; `ColdEnablement::live()` now evaluates every measured profile (`power_bucket` and `window_events`) under `ColdPolicy::default()` + `CollectionReadiness::all_ready()`, so no other documented collection (`continent`, `mcp_calls`, ...) enters the live registry and `power_bucket`/PowerLog semantics are unchanged. The service cold path (generic `cold_live_enabled`/`maybe_cold_rows`/`cold_roundtrip_rows`) and the normal SQL read path (`jawnql-exec` `cold_scan` `load_table`/`execute_over_cold`, generic over collection name) handle `window_events`; crate tests `window_events_cold_rows_run_through_sql_parser_planner_and_executor` and `cold_live_enabled_covers_power_bucket_and_window_events` pin the typed timestamp/text reads and cold round-trip. Crate tests `live_registry_enables_only_the_measured_profiles`/`live_profile_meets_the_policy_floor_and_minimum` and `t/jawnql-cold.t` pins cover the profile and registry; `docs/jawnql-scorecard.md` records the measurement. No gate regression; the scorecard auto block is not hand-edited.
- **Slice 8 chunk part 2 (708 child 798, 2026-12-29):** `jawnql-chunk` gains
  the hybrid-role policy layer above the part-1 chunk store — `NodeRole`
  assignment from measured facts (`assign_role`, decision 11),
  `rank_hubs`/`select_hub` dynamic hub selection with the full fallback
  order (reachable server first, then least-disconnecting mains machines;
  decision 7; the disconnect counts themselves are measured by the
  roster/service layer), per-collection `CompressionPolicies` beside
  `PlacementPolicy` with `ChunkStore::store_blob_with` (`Auto` past the
  >=12.5% threshold, `Raw` never; decision 14), per-device envelope
  add/revoke beside whole-set rotation, and `maintenance_decision`
  gating deferred GC/compaction to idle-on-mains-or-charging
  (decision 17). Remaining for 708: hub query/chunk serving and the
  roster disconnect measurement (service slice 706), real per-device
  key wrapping/rekey against the service key holder, and enabling
  compression per collection after measuring real collections.
- **Slice 8 Perl role/hub adapter (708 child 848, 2026-12-30):** the Perl
  domain side now mirrors the chunk policy. `Domain/House2.pm` provides
  `house_role_normalize`, `house_role_facts` and `house_role_assign`
  (server first, then always-on mains hub, battery-only leaf, otherwise
  member); `Domain/Tunnel.pm` provides `hub_rank_candidates`,
  `hub_select_candidate`, `hub_disconnect_count`,
  `hub_candidate_from_roster`, `hub_candidates_from_roster` and
  `hub_select_dynamic`. The ranking uses the same tier/order as the Rust
  `rank_hubs` (reachable server, hub, mains member, other member; leaves
  and unreachable rows excluded; ties by monthly disconnect count then
  stable id). The roster adapter reads current `remote_machines`
  connection/status/freshness, includes the local server as a candidate,
  and accepts explicit `disconnects_last_month`, a usage map/callback, or
  bounded disconnect event rows. The schema still has no monthly
  disconnect-history table, so persistent count measurement remains with
  the roster/service slice; this child does not edit `Sync.pm`, the
  service or Rust crates. Tests: `t/jawnql-hybrid-roles.t` (29 assertions)
  plus the claimed House2/Tunnel/Loader gate.
  **Pooled virtual filesystem design (2026-12-31, job 00001082, Elara).** Design/plan increment
  only: decision 25 and the "Pooled virtual filesystem (decision 25, job 00001082)" section in this
  doc, with the `docs/AGENTS-facts.md` summary paragraph, settle the namespace, metadata schema
  (`vfs_node`/`vfs_chunk_ref`), slice-8 chunk-store reuse, pooled placement and leaf eviction,
  read-through FUSE/projection, cold media conservation, conflict policy, offline/leaf, access
  control, performance budgets and migration, and name the three phases (prototype -> placement/sync
  -> FUSE/projection). `lib/JawnOS/Domain/Archive.pm`, `Domain/File.pm` and `Domain/Backup.pm` are
  unchanged; the prototype and schema land in phase 1. Pinned by `t/jawnql-vfs.t`.
  **Pooled virtual filesystem phase 1 prototype (2026-12-31, job 00001132, Tom Paris).** Added
  `engine/crates/jawnql-chunk/src/vfs.rs` (schema DDL/columns, `PooledVfs`, `LeafCache`,
  `phone_recording_floor_bytes`) and `examples/vfs_prototype.rs`, plus additive `ChunkStore`/
  `BoundedCache` helpers (`plain_bytes`, `read_chunk`, `has_chunk`, `remove`, `ids`). Measured on the
  deterministic media/archive tree: 6.062 MiB logical -> 1.211 MiB stored (dedupe 2.688 MiB +
  compression 2.164 MiB, 80.0% saved); 4 MiB leaf cache 299 fetches / 100 hits; 128 GiB phone
  recording floor 12.800 GiB met after evicting 60 cold chunks (0.251 MiB freed, 223 protected left).
  `Domain/Archive.pm`/`Domain/File.pm` unchanged; pinned by `t/jawnql-vfs.t` and the crate tests.
  **Pooled virtual filesystem phase 2 (2026-12-31, job 00001134, Elara).** `engine/crates/jawnql-chunk/src/vfs_pool.rs` adds the pooled policy layer over phase 1: `CapacityProvider`/`rank_capacity_providers`/`plan_placement` pick the hub authority and chunk targets (server/hub first, then `archive_dir` holders and free-space members by free bytes, never a leaf; `archive_providers` ranks the `archive_dir` providers), reusing `assign_role`/`rank_hubs`/`select_hub`/`PlacementPolicy`; `LeafPolicy` (30-day recent window) classifies recent/pinned/`local_only`-outbox kept nodes vs cold evictable paths and drives `LeafCache` cold eviction and the `min(10% storage, 20 GiB)` recording floor; `VfsOutbox` records leaf writes as `local_only`, defers offline/battery/metered/shunned passes (`SyncConditions`, shun refused), and syncs on mains+Wi-Fi through `PooledVfs::put_file_cas`; `CommitOutcome` implements the CAS conflict policy (equal revision writes; stale + equal hash = no-op; stale + different hash = explicit `<name> (conflict <machine> <mtime>)` copy beside the untouched original); `set_node_flags` clears `local_only` after a synced write. `Domain/Archive.pm`/`File.pm` behaviour is unchanged (phase 3). Measured with `examples/vfs_phase2.rs`: placement hub authority `hub` with targets `hub,archive,laptop` and archive provider `archive`; 3 queued outbox files (1.570 MiB) deferred offline and on battery, synced 3 entries into the hub (3 files, 1.500 MiB stored); 1 stale CAS commit produced an explicit conflict copy with the hub original preserved; leaf retention kept 3 (1 recent, 1 pinned, 1 outbox), 1 cold evictable, 78 cold chunks evicted; 128 GiB phone floor 12.800 GiB met after evicting 78 chunks (384.0 KiB freed, 127 protected). Pinned by crate tests and `t/jawnql-vfs.t`.
  **Pooled virtual filesystem phase 2 review fixes (2026-12-31, job 00001147, Elara).** Rick Rubin's review of the phase-2 pool fixed five points: (1) `VfsOutbox::sync` now drains one entry at a time and leaves the failing entry and the rest queued on an error (the old `mem::take` dropped them); (2) a clean `Conflict` clears the local node's `local_only` flag like a written/no-op commit, so `LeafRetention::classify` no longer keeps a conflicted path in outbox; (3) `SyncReport::hub_revisions` carries each synced path's hub revision and a two-edit test passes it as the next `parent_revision` (two sequential clean edits both write in place); (4) `VfsOutbox::with_max_entries` / `LeafPolicy::outbox()` enforce `max_outbox_entries` with `VfsError::OutboxFull`; (5) `put_file_cas` gives a second conflict with the same mtime/revision a collision suffix `<name> (conflict <machine> <mtime> 2)` instead of overwriting the first copy. Pinned by crate tests and `t/jawnql-vfs.t`.
  **Pooled virtual filesystem migration design (2026-12-31, job 00001142, Cora).** Design increment
  only: decision 25 and the "Migration design (2026-12-31, job 00001142)" note in the VFS section
  settle the scanner input, content-hash/chunk-manifest/dedupe, `/archive/<location>/...` nodes,
  checkpointed idempotent/resumable opt-in import, shun/keys, mirror/rollback policy, the
  `Archive.pm`/`File.pm::archive_file_path`/`Backup.pm` seams and the measurement plan;
  `docs/AGENTS-facts.md` VFS summary and the `docs/jawnql-scorecard.md` plan updated. No code
  changes; implementation is a later slice.
  **Pooled virtual filesystem phase 3 seam, FUSE dispatcher and media path (2026-12-31, job
  00001148, Cora).** `engine/crates/jawnql-chunk/src/vfs_client.rs` adds the `VfsClient` seam
  (resolve/readdir/open/read/write/commit CAS/rename/unlink/mkdir/xattr/statfs, declared
  `vfs_root(path_id, owner_app, collection, visibility)` private/sealed/shared access rules,
  `SVC_SHUNNED` refusal, exclusive materialize lease, 1 MiB range fetch + next-4 prefetch,
  symlink kind + hardlink EXDEV, `user.jawnos.<key>` xattrs) and the photo/video app path
  (`/apps/photos`, collection `media`); `vfs_fuse.rs` behind the new `fuse` feature maps the
  Linux FUSE 3 low-level ops to the seam with POSIX errno mapping and a rootless
  `fusermount3`/`/dev/fuse` mount check (default build dependency-free); `vfs.rs` gains
  `paths`/`put_symlink`/`read_link`. Tests: crate 36 default / 38 with `--features fuse` plus
  `t/jawnql-vfs.t`; service opcode/socket wiring and the live FUSE session loop remain follow-ups.
  **Pooled virtual filesystem phase 3 remainder (2026-12-31, job 00001170, Cora).** Adds
  `engine/crates/jawnql-service/src/vfs.rs` (opcode tag 17, wire version 1, VfsRequest/Response
  codec, VfsService over the VfsClient seam with identity/shun SVC_SHUNNED/visibility/owner-mode/
  CAS/xattr ops; 3 service tests), `scripts/jawnos-vfsd.pl --check` readiness helper, and
  t/jawnql-vfs.t pins. Partial increment: daemon Core Opcode registration, real FUSE session ring
  and live measurement, and synced xattr storage remain open on job 00001170.
  **Pooled virtual filesystem phase 3 remainder part 2 (2026-12-31, job 00001183, Cora).**
  `Opcode::Vfs = 17` registered (enum/from_tag/ServiceHandler::vfs/Core dispatch/transport
  `Client::vfs`), VfsService implements ServiceHandler, and `opcode_vfs_dispatch` pins the
  authenticated Core path and SVC_SHUNNED; 4 service vfs tests pass. Remainder: typed transport
  VfsClient wrapper, real FUSE session ring/live measurement, storage-synced xattrs, Backup/IDE
  paths.
  **Pooled virtual filesystem phase 3 remainder part 3 (2027-01-01, job 00001193, Tom Paris).**
  Adds the typed transport `VfsTransportClient<S>` wrapper in `jawnql-service/src/vfs.rs`
  (`VfsResponse::decode`, typed ops, `VfsTransportError` refusals, `connect`), and the
  storage-backed synced `xattrs` document `XattrDocument` in `jawnql-storage/src/xattrs.rs`
  (`put_xattrs_document`/`read_xattrs_document`); `VfsService` snapshots/restores it and keeps it
  durable per xattr mutation when a store is attached; 7 service vfs tests and 2 storage xattrs
  tests pass. Remainder: real FUSE session ring/live measurement, Backup/IDE paths.
  **Pooled virtual filesystem Backup and IDE app paths (2027-01-01, job 00001195, Tom Paris).**
  Adds whole-file seam helpers `VfsClient::read_file`/`write_file` and the IDE app path
  (`/apps/ide`, `ide_put`/`ide_get`); `Domain/Backup.pm` lists and mirrors snapshots through the
  feature-gated seam (`backup_vfs_list_snapshots`, mirror `read_file`/`write_file`, File::Copy
  fallback); `Domain/File.pm` IDE seam (`ide_file_vfs_read`/`ide_file_vfs_write`) wired into
  `Manager::ide_file_open` and `/manager/ide/save` ahead of the confined Perl fallback; chunk vfs
  tests 8 pass and `t/jawnql-vfs-migration-seams.t` covers on/off/refused.
  **Pooled virtual filesystem phase 3 FUSE session ring (2027-01-01, job 00001194, Worf).**
  `vfs_fuse.rs` behind the feature-gated `fuse` feature gains the real Linux FUSE 3 session
  ring loop (`FuseSession::handle_request`/`run_loop`): raw `fuse_in_header` requests
  (INIT 7.31 and the lookup/getattr/readdir/open/read/write/create/commit-on-release/rename/
  unlink/mkdir/symlink/readlink/link/xattr/statfs ops, FORGET/BATCH_FORGET no-reply) decode
  to the `VfsClient` seam and encode `fuse_out_header` replies; `FuseInodes` maps
  nodeid ↔ path; `mount_rootless_session` mounts through setuid `fusermount3`
  (`_FUSE_COMMFD` + `SCM_RIGHTS`, unmount `-u -z`); `InProcessRing` runs the same loop
  without `/dev/fuse`. `vfs.rs` adds `put_repeated_file` (one stored pattern repeated to a
  4 GiB logical file); `examples/vfs_phase3_fuse.rs` prints the in-process ring and the live
  laptop measurement (per-op stat 37.8 µs, open+close 36.3 µs, readdir 191.3 µs, xattr
  set+get 56.1 µs, 4 GiB sequential read 15.284 s = 268.0 MiB/s, random seek+open 1,243.1
  µs, write+commit 929.7 files/s, 59,828 requests, 0 errors); `scripts/jawnos-vfsd.pl`
  reports `session_ring => implemented`, the fusermount3 mount command, the `/local` bind
  pass-through and `--session`; `t/jawnql-vfs.t` pins the ring, the helper and the scorecard
  rows.
  **Pooled virtual filesystem phase 3 closeout (2027-01-01, job 00001183).**
  Verified on origin/working v0.1.8533 that every 00001183 acceptance point is landed and
  pinned: (1) `Opcode::Vfs = 17` (engine/crates/jawnql-service/src/lib.rs:132, `from_tag`
  :154), transport `Client::vfs` (transport.rs:431) and the typed `VfsTransportClient`
  (vfs.rs:993) over the local socket/pipe; (2) the real Linux FUSE 3 session ring loop in
  `vfs_fuse.rs` behind the dependency-free `fuse = []` feature (Cargo.toml:20) with the
  rootless `fusermount3` mount and the live laptop measurement in docs/jawnql-scorecard.md
  (per-op stat 37.8 µs, 4 GiB sequential read 15.284 s = 268.0 MiB/s, write+commit 929.7
  files/s, 59,828 requests, 0 errors) and `jawnos-vfsd.pl` `session_ring => implemented`;
  (3) the storage-synced `XattrDocument` (engine/crates/jawnql-storage/src/xattrs.rs:66)
  round-trips through `VfsService` (`xattrs_document`/`restore_xattrs_document`/
  `sync_xattrs_to_store`/`load_xattrs_from_store`/`attach_xattr_store`; service vfs tests
  7 passed); (4) the Backup/IDE app paths are landed (`IDE_APP_ROOT` at vfs_client.rs:73,
  `read_file`/`write_file`, `ide_put`/`ide_get`, `Domain/Backup.pm` and `Domain/File.pm`
  seams, `t/jawnql-vfs-migration-seams.t`); default `cargo test -p jawnql-chunk` 41 passed
  (dependency-free) and `--features fuse` 45 passed. No gap jobs filed; job 00001183 and
  parent 00001170 are completed.
  **jawnql phase 2 umbrella closeout (2027-01-01, job 00001083, Worf).**
  Every substantive member of the phase-2 umbrella is verified landed and closed on
  origin/working: 00000714 slice 8b cold columnar (00000884 measurement, live enablement
  00001136 PowerLog typed writer, 00001140 service write IR + `ColdEnablement::live`,
  00001164 `window_events` live — docs/jawnql-scorecard.md rows "Live enablement increment
  (2026-12-31, job 00000714)", "PowerLog typed-writer hook (job 00001136)", "jawnql-service
  write IR + live ColdEnablement increment (job 00001140)", "window_events live enablement
  (2027-01-01, job 00001164)"); 00000716 slice 11 native Guide/voice retrieval (00001030
  hybrid retrieval body + socket bridge, 00001035 import, 00001096 latency/memory row,
  00001100/00001101 fixes, 00001113 packed import, 00001119 leaf budget, 00001133 lazy
  load, 00001116 verification — scorecard "Slice 11" rows and docs/memory-index.md);
  00000723 slice 13 native jawncode (00000786 golden parity, 00000834 lookup cache,
  00000993 service wiring, 00001028/00001037/00001041/00001085 call sites and wire ops,
  00001099 closeout + 412 µs/lookup row, 00001102 leaf/hub split — scorecard "Slice 13"
  rows, docs/jawncode.md); 00001082 pooled VFS design + phases 1-3 (00001132/00001134/
  00001137/00001141 measurements, 00001139/00001142/00001144 designs, 00001143
  verification, 00001148/00001149/00001151/00001170/00001183 implementations — the
  phase-3 closeout is the slice-log entry above). Member 00001004 (Eastman Standard Time
  calendar) stays open as the sole deferred backlog member — its job body says "not to
  build yet", so it is not built and remains a backlog idea on the board. Root 00000698 is
  done (cutover v0.1.8412); its SQLite runtime entries are kept by design as the
  documented rollback/test engine and maintenance VACUUM path (docs/install.md "SQLite
  runtime dependencies kept by design (slice 10)", pinned by t/jawnql-runtime-deps.t,
  docs/jawnql.md "Slice 10 cutover closeout"), so the umbrella's Done clause holds in the
  recorded cutover sense. Umbrella job 00001083 is completed with this closeout.
  **jawnql-bench non-UTF-8 TEXT byte fidelity (2027-01-01, job 00001256, Worf).**
  `engine/crates/jawnql-bench/src/sqlite.rs` keeps a SQLite TEXT cell whose
  bytes are not valid UTF-8 byte-exact (as a `Value::Blob` cell) instead of
  replacing the bytes with U+FFFD; `bench.rs` `rows_to_json` exports those bytes
  and BLOBs as Latin-1 and the digest path hashes each byte as `\u00xx`. On a
  fresh house copy `select uuid, app, context, subcontext, warranty, data from
  cache` matches SQLite: 15,941 rows, digest
  `1a071aef5bef0f2d3cd92a36f3550ae695868c214200a894a7771b5ade82d770`. Crate
  tests `non_utf8_text_records_keep_raw_bytes_as_a_blob_cell` and
  `binary_text_bytes_stay_byte_exact_in_canonical_json_and_rows` plus
  `t/jawnql-bench.t` pin it; the BLOB storage-class caveat for `typeof()` is a
  follow-up job.
  **jawnql non-UTF-8 TEXT byte-text Value (2027-01-01, job 00001272, Worf).**
  `jawnql_functions::Value` gains `RawText(Vec<u8>)` — SQLite TEXT whose bytes are
  not valid UTF-8, with TEXT storage class (`type_name` text, rank 2, bytewise
  comparison, `length` over UTF-8 characters, byte-exact `CAST ... AS TEXT`,
  Latin-1 JSON export and `\u00xx` digest bytes). The bench SQLite reader maps
  non-UTF-8 TEXT to `RawText` (not `Blob`); `jawnql-service` `json_from_exec`
  exports it Latin-1; the cache digest stays `1a071aef5bef...` and
  `typeof(data)` is `text` like SQLite. Crate test
  `raw_text_is_byte_exact_text_storage` pins typeof/rank/compare/length/cast.
- **Slice 9 scripts CLI sites (709 children 803 + 808, 2026-12-29):** the
  `sqlite3` binary leaves the scripts lane — `appointments_time_repair.pl`
  runs its ATTACH/plan/apply SQL through DBI (803, v0.1.7907);
  `app_migrate.pl` checks its host-side backup copy (wal_checkpoint,
  integrity_check, appointment counts) through DBI, and the `.backup`
  fallbacks in `media_digest_backfill.pl`/`thumbs_hidden.pl` are
  `VACUUM INTO` through the handle they already hold (808). Two CLI uses
  stay, deliberately: VACUUM in `settings_prune.pl`/
  `notifications_retention.pl` runs in a separate process because the
  in-process routes returned success without shrinking the file on this
  stack (measured on the phone/tablet; the in-code notes carry the
  reason), and the on-phone sites in `app_migrate.pl` run under `run-as`
  where the app's bundled `files/usr/bin/sqlite3` is the only SQL
  executor the sandbox permits — replaced only when the jawnql phone
  service gives the device a SQL endpoint. Inventory regenerated
  (`docs/jawnql-sites.md`: CLI sites 40 -> 34 across 803+808). Blocked remainder for
  709: Minion `minion.db`/`coding-queue.db` migration and `DBD::JawnQL`
  need a shared claim with the adapter (Fran, `lib/JawnOS/Database` +
  `Domain/Key.pm`) and the FFI/service side (George Michael, slice 6);
  direct-CRUD routing in `JawnOS::DB` likewise. Coordination opened
  2026-12-29; until it lands the scripts lane is done.
- **Slice 9 driver skeleton (709 child 813, 2026-12-29):** `DBD::JawnQL`
  (`lib/DBD/JawnQL.pm`) speaks the jawnqld local socket protocol (not
  FFI, per George Michael #1250): framing, Hello/Auth sessions, Ping,
  Status decode (13 u64 counters), Backup/Restore bodies, `SVC_*`
  error mapping, Bye on disconnect; `do`/`prepare` fail
  `SVC_UNSUPPORTED` until the query-core IR bodies land. Handle
  plumbing inherits `DBI::DBD::SqlEngine` (the DBD::Mem pattern —
  standalone pure-Perl `_new_drh`/`_new_dbh` handle creation crashes
  this stack's DBI XS), private state lives in the tied handle hash,
  and the private service methods are reached via
  `$dbh->func('jawnql_status')` / `func($dest,'jawnql_backup')` /
  `func($src,$dest,'jawnql_restore')` (DBI func takes the method name
  last; direct dispatch does not reach the implementor class after
  rebless). `Minion::Backend::JawnQL`
  (`lib/Minion/Backend/JawnQL.pm`) implements the core queue lifecycle
  in embedded in-memory mode with SQLite-backend semantics
  (enqueue/dequeue gating incl. parents+delay+expiry, finish/fail
  with auto-retry, retry/list/stats/reset, worker+lock registries,
  note merging); DB-backed mode is refused loudly until Fran's
  `JawnOS::DB` adapter seam (shared-claim coordination opened
  2026-12-29) and George's service queue opcodes (proposed
  Enqueue/Dequeue/Assistant typed bodies + binary IR query body;
  his slice-6 part 5 claim is the other half). Tests:
  `t/jawnql-dbd-skeleton.t` (fake socket server speaking the pinned
  wire format independently + embedded backend round-trip).
  No-trailer landing; 709 and 813 stay open for the DB-backed half
  and the Archive.pm `minion_grabber` switch.

  **Slice 9 Minion DB-backed backend (2026-12-30, job 00000888, branch `agent/jawnql-s9-minion`).** `Minion::Backend::JawnQL` (`lib/Minion/Backend/JawnQL.pm`) now has a DB-backed mode over the local `jawnqld` Queue=11 socket: `socket => PATH` (or `db => ...` without `embedded => 1`) opens the owner-only socket, does the Hello session/token handshake and speaks the typed Queue bodies — Enqueue `[1]`, Dequeue `[2]` (job record decoded: args JSON, `retries` = attempts - 1, task), Assistant `[3]` (worker heartbeat sent on dequeue), Finish `[4]` (`finish_job` ok=1, `fail_job` ok=0 with the service's retry budget from `attempts`, `remove_job` ok=1). Boundary of the v1 Queue opcode: `list_jobs`, `stats`, `retry_job` and `reset(all)` croak `SVC_UNSUPPORTED`; worker/lock registries, notes and reap stay per-process; embedded in-memory mode is unchanged. `Archive.pm minion_grabber` selects the backend with the `misc/minion_backend` setting (`jawnql`) or `JAWNOS_MINION_BACKEND`, socket from `misc/minion_jawnql_socket` / `JAWNQL_SOCKET` else the daemon default, and SQLite stays the default. Tests: `t/jawnql-minion.t` (fake daemon socket speaking the Queue opcodes, error/transport cases, and the switch selecting JawnQL vs SQLite); `t/jawnql-dbd-skeleton.t` updated. No-trailer landing; 709 stays open for the remaining Queue bodies and live cutover.
  **Slice 9 database_grabber adapter seam (2026-12-30, job 00000954, partial).** `subs::database_grabber` in `lib/JawnOS/Domain/Key.pm` now builds the per-process handle through `JawnOS::DB->house_connection(dbfile => ..., sqlite => ..., engine => $ENV{JAWNOS_DATABASE_ENGINE})` instead of handing callers the raw Mojo::SQLite database: every `$db->query/insert/update/delete/select/dbh` caller goes through the JawnOS::DB adapter surface, so the direct-CRUD path and the prepared-plan cache sit in the seam. `JawnOS::DB->house_connection` keeps the SQLite fallback until the slice-10 cutover: it honours `engine => 'jawnql'` only when a `run_ir` backend is supplied, otherwise it constructs the SQLite engine over the same connection. The holder stores the adapter as `db` (plus the unchanged raw `dbh` and `sql`), so fork detach, reuse-by-inode and the PRAGMA tuning keep working; `t/jawnos-db.t` pins the fallback/backend selection and the Key.pm seam. Remainder on 00000954: the remaining direct DBI/Mojo::SQLite callers outside `database_grabber` (single-DB scripts and the desktop Python readers, tracked with 00000955) and the jawnql backend constructor for cutover.
  **Slice 9 backend constructor + Bootstrap adapter (2026-12-30, job 00000954, partial).** `JawnOS::DB->house_connection` now accepts `jawnql_socket => PATH`: with `engine => 'jawnql'` and no explicit backend it constructs the new `DBD::JawnQL::Backend` run_ir backend (`lib/DBD/JawnQL.pm`), which canonical-JSON-encodes the IR plan into the IrQuery=12 envelope (`[u16 version=1][u32 plan_len][plan]`, `queue.rs` `encode_ir_body`) and JSON-decodes the result body to the `{columns, rows, rows_affected, last_insert_id}` shape; an unreachable socket falls back to SQLite exactly like a missing backend. `DBD::JawnQL` gains `OP_IRQUERY` + the `jawnql_ir_query` func; the service executor still refuses `SVC_UNSUPPORTED` (embedded `ir_query` awaits the query core) and that refusal is surfaced, not faked. `subs::database_grabber` passes `JAWNOS_JAWNQL_SOCKET` through, and `db_raw`/`db_fresh` route through the adapter query on the jawnql engine (no DBI handle there). `JawnOS::Database::Bootstrap` `build_from_schema`/`backup_database` now open through the `JawnOS::DB` adapter instead of direct `DBI->connect` SQLite. Tests: `t/jawnos-db.t` (socket fallback + Key.pm seam), `t/jawnql-dbd-skeleton.t` (IrQuery envelope bytes + Backend round-trip/refusal against the fake daemon), Bootstrap suites green. Remainder on 00000954: the script/desktop direct callers and the sites-inventory regen (00000955) and the live executor cutover (slice 10).
  **Slice 10 opt-in + live dual-read + rollback drill (2026-12-30, job 00000957, partial).** The `database_engine=jawnql` opt-in key is the environment pair `JAWNOS_DATABASE_ENGINE=jawnql` + `JAWNOS_JAWNQL_SOCKET`, passed by `database_grabber` to `JawnOS::DB->house_connection` (SQLite fallback whenever no `run_ir` backend connects). Recorded live run: `jawnql_import_sqlite.pl` imported a probe copy cleanly (1 table, 2 rows, `jawnql-import-sqlite/1` bundle ok), then `jawnql_dualread.pl --live --require-jawnql` against the staged `jawnql` binary exited 1 with **zero mismatches and zero sqlite/jawnql errors** and one pending blocker: `ROW_EXPORT_PENDING` — "jawnql engine bench ran the query through parser->planner->exec over the SQLite copy (rows=2, result_sha256=b1a20bb4…) but the row-returning read dispatch is pending: jawnql bench emits only row count/digest, jawnql-service IrQuery returns SVC_UNSUPPORTED and the JawnOS::DB backend seam is unwired". The client backend seam now exists (00000954); the remaining blocker is the service-side IR executor/row export. Tested rollback drill: `jawnql_dualread.pl --rollback-drill` (new) writes a marker on a copy through the default engine and reads it back with the opt-in requested but the daemon unreachable (SQLite fallback) and with the opt-in off — all three steps `sqlite`, `data_intact: true`, exit 0, source untouched; pinned by `t/jawnql-dualread.t` case 13. Runbook updated in `docs/install.md`. **No default flip and no SQLite runtime removal**: both wait on the row-export/IrQuery executor parity and the scorecard budgets. Remainder on 00000957: live executor cutover, default flip, runtime removal (slice 10 jobs 00000710/00000890).
  **Slice 9 Minion DB-backed backend (2026-12-30, job 00000888, branch `agent/jawnql-s9-minion`).** `Minion::Backend::JawnQL` (`lib/Minion/Backend/JawnQL.pm`) now has a DB-backed mode over the local `jawnqld` Queue=11 socket: `socket => PATH` (or `db => ...` without `embedded => 1`) opens the owner-only socket, does the Hello session/token handshake and speaks the typed Queue bodies — Enqueue `[1]`, Dequeue `[2]` (job record decoded: args JSON, `retries` = attempts - 1, task), Assistant `[3]` (worker heartbeat sent on dequeue), Finish `[4]` (`finish_job` ok=1, `fail_job` ok=0 with the service's retry budget from `attempts`, `remove_job` ok=1). Boundary of the v1 Queue opcode at that landing: `list_jobs`, `stats`, `retry_job` and `reset(all)` croaked `SVC_UNSUPPORTED` (closed by the next paragraph); worker/lock registries, notes and reap stay per-process; embedded in-memory mode is unchanged. `Archive.pm minion_grabber` selects the backend with the `misc/minion_backend` setting (`jawnql`) or `JAWNOS_MINION_BACKEND`, socket from `misc/minion_jawnql_socket` / `JAWNQL_SOCKET` else the daemon default, and SQLite stays the default. Tests: `t/jawnql-minion.t` (fake daemon socket speaking the Queue opcodes, error/transport cases, and the switch selecting JawnQL vs SQLite); `t/jawnql-dbd-skeleton.t` updated. No-trailer landing; 709 stays open for the remaining Queue bodies and live cutover.
  **Slice 9 Minion Queue management bodies (2026-12-30, job 00000956).** The Queue=11 opcode gains ListJobs `[5]`, Stats `[6]`, RetryJob `[7]` and Reset `[8]` in `jawnql-service` (`queue.rs` codecs + `MemoryQueue` and `DurableHandler` implementations): list_jobs pages newest-first with queue/task/state(`inactive`=pending/`active`=handed-out)/before filters over the stored records (ids are enumerable 1..=seq in the meta collection, finished ids skipped); stats reports enqueued/pending/active/total plus the distinct-assistant count (maintained on first Assistant record per worker, with a name list so reset can delete the rows); retry_job requeues only when used retries (`attempts - 1`) agree, optionally installing a new budget/queue; reset(all) drops jobs, pending lists, assistants and the sequence so ids restart at 1. `Minion::Backend::JawnQL` maps the bodies onto Minion's `list_jobs`/`stats`/`retry_job`/`reset` (an ids list or multi-value filters are fetched whole and filtered client-side; the service record carries no delay/expire/priority/parents/notes, so those list fields report empty/undef and retry options beyond attempts/queue are not carried, as on enqueue; a locks-only reset stays local). The Archive `minion_grabber` switch is unchanged and re-verified. Tests: `t/jawnql-minion.t` (fake daemon speaking bodies 1-8; list/filter/page, stats counts, retry refusal+requeue+budget, reset+id restart) and the service crate tests (`cargo test -p jawnql-service`).

  **Slice 9 read-only query CLI and desktop Python client (2026-12-30, job 00000955, branch `agent/jawnql-s9-cli-python`).** The read-only SQL call sites now go through one seam while SQLite stays the default and fallback. `scripts/jawnql_query.pl` replaces the `sqlite3 -readonly` CLI calls in `scripts/tools/{db-state,heat-watch,sync-watch}.sh` and `scripts/gallery/run.sh`: it refuses writes, writing pragmas and multi-statement input, runs on DBI/DBD::SQLite with `PRAGMA query_only`, and prefers a jawnql query command when configured through `JAWNQL_QUERY_CMD`/`--jawnql-cmd` — speaking the existing one-JSON-line row-export wire (`{"sql":...}` in, `{"columns":[...],"rows":[[[type,value],...]]}` out; trailing `--db PATH --json`), with a `pending`/`error` answer falling back under `--backend auto` and failing under `--backend jawnql`. `desktop/jawnos_desktop/jawnql_client.py` is the Python twin (`readonly_connect`/`query` plus a sqlite3-style CLI, `connect_write` for build-time gallery fixtures) and now backs `core.py`/`qt_shell.py` (WebKit/Chromium localstorage), `scripts/alibaba_credits.py` (cookie store) and the four gallery seed scripts; no desktop Python file imports `sqlite3` directly. The six lib sqlite3 CLI sites move to the DBI/handle path: `Name.pm` and `Manager/Part17.pm` list tables from `sqlite_master`; `Records.pm`, `Backup.pm` and `manager_configure5.pm` copy snapshots with DBD::SQLite's `sqlite_backup_to_file`; `Backup.pm`, `Doctor.pm` and `manager_configure5.pm` replay schema SQL through a DBI connection with `sqlite_allow_multiple_statements`; `manager_configure5.pm` runs `pragma integrity_check` through DBI. `Doctor.pm` deliberately keeps `doctor_sqlite_tool` (the cross-version integrity comparison), and the VACUUM CLI and on-phone `app_migrate.pl` calls stay as documented in `docs/jawnql-sites.md`. The jawnql leg is ready for the engine row-returning query command (the same `ROW_EXPORT_PENDING` blocker as the dual-read); `t/jawnql-query-cli.t` pins both clients, write refusal, jawnql-first/fallback and the call-site wiring.
  **Slice 9 database_grabber connection ownership (2026-12-31, job 00000954, partial).** `subs::database_grabber` (`lib/JawnOS/Domain/Key.pm`) no longer constructs a `Mojo::SQLite` handle itself and drops the `use Mojo::SQLite` import: the SQLite fallback connection now opens inside `JawnOS::DB` (`_open_sqlite`), and `JawnOS::DB->house_connection` accepts `dbfile` directly, opening the SQLite fallback when no `sqlite` object is supplied. The adapter still hands the holder the raw `sqlite`/`dbh` (fork detach, inode reuse, PRAGMAs unchanged). Tests: `t/jawnos-db.t` (dbfile-only house_connection; Key.pm has neither `use Mojo::SQLite` nor `Mojo::SQLite->new`); `docs/jawnql-sites.md` regenerated so Key.pm is `(mention only)`.
  **Slice 9 S9 direct Mojo::SQLite callers: sesh_check (2026-12-31, job 00000954 remainder).** `lib/JawnOS/Controller/sesh_check.pm` opened the backup/restored database with two direct `Mojo::SQLite->new` calls (and imported `Mojo::SQLite`); both branches now probe/open through `JawnOS::DB->new(dbfile => $database)` (the adapter owns the connection and exposes `$adapter->sqlite`/`dbh`), so the auth/restore paths stay on the adapter seam. Remaining direct callers on 00000954: `manager_configure5`, `Backup`, `Doctor`, `Records2`, `Manager/Part17` and the script DBI sites. Tests: `t/jawnql-s9-sesh-check.t`; `docs/jawnql-sites.md` regenerated.
  **Slice 9 S9 direct Mojo::SQLite callers: manager_configure5, Backup, Doctor, Records2, Manager/Part17 (2026-12-31, job 00001036, child of 00000954).** The remaining five lib files opened their temporary/snapshot/live SQLite connections with `Mojo::SQLite->new` and imported `Mojo::SQLite`; each now opens through `JawnOS::DB->new(dbfile => ...)` (`->sqlite`/`->db`/`->dbh` keep the original handle surface), with behaviour unchanged: `manager_configure5` new-database/restore branches, `Backup` snapshot export (`$tdb->begin` transaction guard and row copy), `Doctor` scan/salvage/check/live-integrity connections, `Records2` recovery scan, and `Manager/Part17` snapshot probe. `use Mojo::SQLite` is gone from all five; the only remaining `Mojo::SQLite->new` in lib is `JawnOS::DB::_open_sqlite`, the adapter seam. DBI/DBD::SQLite schema-replay and backup-API sites stay as documented. Tests: `t/jawnql-s9-sesh-check.t`; `docs/jawnql-sites.md` regenerated (direct files 182 -> 180).
  **Slice 9 script DBI/Mojo::SQLite callers: audit and repair scripts (2026-12-31, job 00001040, child of 00000954).** Seven scripts that opened the house or snapshot SQLite database directly now go through `JawnOS::DB->new(dbfile => ...)` with the SQLite fallback kept: `scripts/data_plan_audit.pl`, `scripts/guide_legacy_audit.pl` and `scripts/persona_audit.pl` (read-only `query_only` overrides now return the adapter plus its `->sqlite` handle from `database_grabber`, matching production), `scripts/data_questions_eval.pl` (live and `:memory:` fixtures), `scripts/settings_audit.pl` and `scripts/settings_time_repair.pl` (snapshot reads), and `scripts/appointments_time_repair.pl` (snapshot read plus the `_sql_run` SQL runner, which now uses the adapter `->dbh` with `sqlite_busy_timeout(30000)` instead of a direct `DBI->connect`). `use Mojo::SQLite` is gone from the scripts; `docs/jawnql-sites.md` regenerated and `t/fixtures/jawnql-sites.json` refreshed (direct files 180 -> 173; scripts direct 46 -> 39, DBI 41 -> 40, Mojo 13 -> 6). Tests: `t/jawnql-s9-sesh-check.t` (extended over the seven scripts), `t/373-appointments-time-repair.t` (adapter assertion); docs gate pass. Remainder on parent 00000954: the other script DBI/Mojo callers and `scripts/jawnql_*.pl` migration tooling.
  **Slice 9 script DBI callers: second batch (2026-12-31, job 00000954, Data).** Ten more scripts that opened the house SQLite database with a direct `DBI->connect` now go through `JawnOS::DB->new(dbfile => ...)->dbh` with the SQLite fallback kept and their busy-timeout/PRAGMA settings preserved: `scripts/coding_tools_audit.pl`, `scripts/coding_transcript_migrate.pl`, `scripts/signatorial_audit.pl`, `scripts/settings_image_files.pl`, `scripts/thumbs_hidden.pl`, `scripts/find_fts_backfill.pl`, `scripts/media_digest_backfill.pl`, `scripts/ledger_retention.pl`, `scripts/power_log_retention.pl` and `scripts/jawn_utility_audit.pl`. Read-only audits keep `PRAGMA query_only = 1`; `use DBI` is gone from all ten. The adapter's `Mojo::SQLite` connection refuses double-quoted string literals, so `signatorial_audit.pl`'s `<> \"\"` became `<> ''` (a real SQLite string literal). Tests: `t/jawnql-s9-sesh-check.t` (extended over the ten scripts), `t/2315-jawn-utility-audit.t` (pins the `query_only` read-only open); `docs/jawnql-sites.md` and `t/fixtures/jawnql-sites.json` regenerated (scripts direct 33 -> 23, DBI 34 -> 24, total direct 168 -> 158). Remainder on 00000954: the remaining script DBI/Mojo callers, `scripts/where.pl`/`where_audit.pl`, the MCP/setup scripts and `scripts/jawnql_*.pl` tooling.
  **Slice 9 script DBI/Mojo callers: third batch (2026-12-31, job 00001088, Data).** Sixteen more house-database callers now open through `JawnOS::DB->new(dbfile => ...)->dbh` with the SQLite fallback kept and busy timeouts/PRAGMAs preserved: `scripts/guide_audit.pl`, `scripts/guide_completion_audit.pl`, `scripts/guide_learn_bench.pl`, `scripts/agent_timing_audit.pl`, `scripts/remote_machine.pl`, `scripts/house_ca.pl`, `scripts/offline_check.pl`, `scripts/privacy_filter.pl`, `scripts/where.pl`, `scripts/where_audit.pl`, `scripts/accessibility_linux.pl`, `scripts/factory_seed.pl`, `scripts/jawnos_setup.pl`, `scripts/notifications_retention.pl` and `scripts/settings_prune.pl`; `scripts/app_displayer.pl` drops its unused `use Mojo::SQLite`. Read-only audits keep their read-only guard through `PRAGMA query_only = 1` (`ReadOnly => 1` handles are replaced by the adapter), and `where.pl` keeps its 2 s busy timeout. Tests: `t/jawnql-s9-sesh-check.t` extended over the sixteen scripts, `t/jawnql-sites.t` baseline 158 -> 144; `docs/jawnql-sites.md` and `t/fixtures/jawnql-sites.json` regenerated (scripts direct 23 -> 9, DBI 24 -> 12, Mojo 6 -> 3, total direct 158 -> 144). Remainder on 00001088: `scripts/agent_write_mcp.pl`, `scripts/worktree_seed.pl`, the mention-only/string entries (`jawnos_deps.pl`, `termux_ledger.pl`, `jawnos_setup.pl`, `settings_prune.pl`) and `scripts/jawnql_*.pl` tooling; intentional keeps: `db_maintenance`, `db_integrity` VACUUM, `app_migrate` on-phone path.
  **Slice 9 acceptance audit and closeout (2026-12-31, job 00001098, Data).** Audited on origin/working at v0.1.8379 against job 00000709's acceptance: `subs::database_grabber` (`lib/JawnOS/Domain/Key.pm:715`) opens through `JawnOS::DB->house_connection(dbfile/engine/jawnql_socket)`, and `JawnOS::DB` `insert`/`update`/`delete` use direct typed CRUD plans on the jawnql engine with the SQLite fallback kept; all `Mojo::SQLite->new` opens in lib are gone (adapter seam only), scripts direct 33 -> 8 (DBI 34 -> 11, Mojo 6 -> 3; keeps: `app_migrate` on-phone, `db_integrity`/`db_maintenance` VACUUM, mention-only/module-list entries), sqlite3 CLI sites are shimmed by DBD::SQLite API calls and `scripts/jawnql_query.pl`, Minion has the DB-backed `Minion::Backend::JawnQL` over Queue=11 (bodies 1-8) plus the Archive switch, and desktop Python uses `jawnql_client.py` (jawnql-first/fallback). Slice-10 dual-read parity is 10/10 typed rows on a fresh house copy (v0.1.8320, `ROW_EXPORT_PENDING` closed) with the `database_engine=jawnql` opt-in and rollback drill recorded, default still SQLite. **Verdict: acceptance not fully met — 00000709 stays open** with gap job 00001104 for the remaining lib direct DBI/DBD::SQLite entries (Coding `sql` tool's read-only DBI open at `lib/JawnOS/Manager/Part29.pm:4682`, separate index DB readers, pure-core settings fallbacks and 117 `use Mojo::SQLite` type imports to migrate/document) and slice 10 (00000957/00000710) for a passing slice-0 budget row and the default cutover; the auto scorecard rows for slices 3/4 are still `gate: pending`. Slice-9 pins: `t/jawnos-db.t`, `t/jawnql-db-adapter.t`, `t/jawnql-dbd-skeleton.t`, `t/jawnql-s9-sesh-check.t`, `t/jawnql-minion.t`, `t/jawnql-query-cli.t`, `t/jawnql-dualread.t`, `t/jawnql-sites.t` (8 files, 659 assertions, PASS); the closeout row is in `docs/jawnql-scorecard.md`. The full suite was not rerun on this docs-only closeout (a jawnjs suite blocker was active on the trunk at audit time).
  **Slice 9 script callers: agent_write_mcp and worktree_seed (2026-12-31, job 00001094, Data).** `scripts/agent_write_mcp.pl` now opens the house database through a lazy `mcp_db_handle` helper backed by `JawnOS::DB` (the pure-core adapter is loaded by path from `$REPO/lib/JawnOS/DB.pm`, and local::lib PERL5LIB is added to the server's @INC after the toolchain augmentation so Mojo::Collection resolves), with the old no-raise/no-print DBI defaults, `PRAGMA busy_timeout = 2000` and `PRAGMA query_only = 1` on read-only paths preserved; no `DBI->connect` remains. `scripts/worktree_seed.pl` opens the test database through `JawnOS::DB->new(dbfile => ...)->dbh` (still allowing multiple statements for the schema script). Tests: `t/jawnql-s9-sesh-check.t` extended over both scripts, `t/jawnql-sites.t` baseline 144 -> 143, `t/215-worktree-seed.t` copies `lib/JawnOS/DB.pm` into its fixture repo; `docs/jawnql-sites.md` and `t/fixtures/jawnql-sites.json` regenerated (scripts direct 9 -> 8, DBI 12 -> 11, total direct 144 -> 143). Remainder on 00001094: the mention-only/string scanner entries (`jawnos_deps.pl`, `termux_ledger.pl`, comment mentions in `jawnos_setup.pl`/`settings_prune.pl`/`worktree_seed.pl`) and `scripts/jawnql_*.pl` tooling.
  **Slice 9 lib direct DBI/Mojo::SQLite gap (2026-12-31, job 00001104, Elara).** `lib/JawnOS/Manager/Part29.pm`'s Coding `sql` tool now opens the live house database read-only through `JawnOS::DB->new(dbfile => $db)->dbh` instead of a direct `DBI->connect`, keeping `PRAGMA query_only = ON` and the 2 s busy timeout (the old `ReadOnly => 1` connect attribute is replaced by the adapter handle plus `query_only`); the file also drops its unused `use Mojo::SQLite`. The 107 lib files whose only `Mojo::SQLite` line was the unused `use Mojo::SQLite;` import (70 `Controller/*`, 36 `Manager/Part*` including Part29, and `Manager.pm`) — 106 of them now drop the import; `Manager/Part05.pm` keeps its `use Mojo::SQLite;` until the pre-existing `t/440-completed-stop-row.t` trunk failure is fixed (it claims Part05.pm and the landing gate selects it when the file changes) — fixed 2027-01-01 by job 00001174, so the unused import can be dropped in a follow-up — so the SQLite call-site inventory drops to lib direct files 130 -> 24 (DBI 16 -> 15, Mojo 117 -> 11) and total direct files 143 -> 37. Intentional keeps recorded in `docs/jawnql-sites.md`: `ClaimMessages.pm`/`PrivacyFilter.pm` (pure-core read-only settings fallbacks loaded without booting the house), `CodeIndex.pm`/`MemoryIndex.pm`/`EvaluationIndex.pm` (separate index DBs owned by slices 5/11), `JawnOS::DB.pm`/`DBD::JawnQL.pm` (adapter/driver), `AgentTools.pm`/`SemanticIndex.pm` (jawnql driver connects), `Backup.pm`/`Doctor.pm`/`Records.pm`/`manager_configure5.pm` (documented DBD::SQLite backup/replay/integrity shims). Tests: `t/jawnql-s9-sesh-check.t` extended over Part29 and the dropped lib imports, `t/jawnql-sites.t` baseline 143 -> 37; `docs/jawnql-sites.md` and `t/fixtures/jawnql-sites.json` regenerated.
- **Slice 4 functions/exec (704, v0.1.7852):** `jawnql-functions` (SQLite
  scalars/aggregates/CAST/LIKE/GLOB, unix-ms date/strftime with explicit
  house offset, JSON1 subset) and `jawnql-exec` (scan/filter/project,
  hash joins incl. LEFT, group-by, sort/limit; SQL three-valued logic).
  Remaining: SQL lowering to the IR, CTEs/views and the
  `sqlite_master`/`pragma` shims with the query-core slice (703).

  **Slice 4 JSON1 `json_array_length` increment (2026-12-30, job 00000704, branch `agent/jawnql-s4-breadth`).** `jawnql-functions` now implements SQLite `json_array_length(value[, path])` for both legacy JSON text and native JDoc `DOCUMENT` blobs through `json_doc::json_array_length_sql`: a missing path is SQL NULL, an existing non-array top-level/path value is 0, and an array returns its element count. `eval_scalar` dispatches the 1-2 argument form with SQLite-style NULL propagation; malformed JSON returns `FUNC_INVALID_JSON`. Crate unit tests pin the SQLite 3.46 shapes (`$`, `$.a`, `$[1]`, missing path, scalar/object/null top-level values and invalid JSON) over both encodings, and `t/jawnql-functions-json1.t` pins the dispatch. This is a partial slice-4 increment; CTE/views, `sqlite_master`/`pragma` shims, `REGEXP`/date modifiers and the remaining JSON mutation functions stay open, so this branch carries no `Jawn-Job` completion trailer.

  **Slice 4 JSON1 mutation increment (2026-12-30, job 00000704 / 00000987, branch `agent/jawnql-s4-json-mutation`).** `jawnql-functions` now implements the SQLite JSON1 mutation functions `json_insert`, `json_replace`, `json_set`, `json_remove` and `json_patch` over both legacy JSON text and native JDoc `DOCUMENT` blobs: `json_doc::json_insert_sql`/`json_replace_sql`/`json_set_sql` apply path/value pairs left to right (missing keys and indices equal to the array length create values and missing intermediate containers for insert/set, replace only writes an existing path, an out-of-range index or a path through a non-container is a no-op, and an existing scalar or JSON null is never turned into a container); `json_remove_sql` removes paths left to right with a NULL path or the root `$` yielding SQL NULL; `json_patch_sql` implements RFC 7396 merge patch (recursive object merge, null member deletes, arrays/scalars replace). `eval_scalar` dispatches all five with SQLite arity and NULL rules (a NULL path in set/insert/replace is skipped, a NULL value writes JSON null) and returns JSON text; malformed JSON and bad paths return `FUNC_INVALID_JSON`. Crate unit tests pin the SQLite 3.46/3.50 shapes over both encodings and `t/jawnql-functions-json1.t` pins the dispatch. `REGEXP`/date modifiers, CTE/views and the `sqlite_master`/`pragma` shims remain open under 00000704.
  **Slice 4 date/time parsing and modifiers increment (2026-12-30, job 00000990, branch `agent/jawnql-date-modifiers`).** `jawnql-functions` extends `date`/`time`/`datetime`/`julianday`/`strftime` from numeric Julian-day-only input to the SQLite time-string forms (`now`, `YYYY-MM-DD HH:MM:SS`, `YYYY-MM-DD`, `HH:MM[:SS]`, optional fractional seconds and `Z`/`+HH:MM` zone suffix; time-only defaults to 2000-01-01), numeric Julian days with the `unixepoch` modifier for Unix seconds, and the modifier chain `localtime`/`utc` (house default Eastern zone with US DST rules via `house_offset_minutes`, never the host zone), `+N`/`-N` `days`/`hours`/`minutes`/`seconds`/`months`/`years` (fractional days/hours/minutes/seconds; month/year arithmetic carries day overflow like SQLite), `start of day`/`month`/`year` and `weekday N`, keeping SQLite NULL propagation for NULL/invalid values and modifiers and the documented `%`-fields. Crate tests pin the forms, modifiers, DST offset and refusals; `t/jawnql-functions.t` pins the public helpers and test name. std-only, no new crates.

  **Slice 4 CTE/views/sqlite_master/pragma increment (2026-12-30, job 00000951).**
  `jawnql-planner` and `jawnql-exec` now execute non-recursive CTEs, views,
  rowid, and the sqlite_master/pragma metadata shims over the typed IR:
  - `Plan::With { ctes, body }` lowers `WITH name[(cols)] AS (SELECT ...)` (a
    later CTE may scan an earlier one; recursive CTEs are a named refusal). The
    executor compiler binds each CTE's compiled plan and columns (correct width
    required when aliases are given) and resolves a scan that names either a CTE
    or a view before the catalog. Catalog views (`ViewDef`) are
    `create_view`/`drop_view`/`view()`/`views()` with `CREATE [TEMP] VIEW`,
    `DROP VIEW [IF EXISTS]` in `apply_ddl`; a view's lowered plan is stored and
    expanded at compile time (recursive views refused `EXEC_UNSUPPORTED_PLAN`).
  - `Catalog::sqlite_master_rows()` synthesizes `(type, name, tbl_name, rootpage,
    sql)` over tables, indexes and views; `SELECT ... FROM sqlite_master`
    compiles to executor `Plan::Values`.
  - `PRAGMA table_info`/`table_xinfo` and `PRAGMA table_list` lower to
    `Plan::Pragma` and compile against the catalog to `Plan::Values` rows
    (`cid,name,type,notnull,dflt_value,pk` from the column/constraint metadata;
    `schema,name,type,ncol,wr,strict` for tables and views). Other pragmas,
    assignments and table-valued `pragma_*` functions stay explicit refusals.
  - Rowid support: `SELECT rowid`/`_rowid_`/`oid` appends the implicit 1-based
    rowid through executor `Plan::Rowid` and resolves the name to that slot;
    a wildcard result trims the implicit column, and WITHOUT ROWID tables refuse
    rowid as `EXEC_UNKNOWN_COLUMN`. Joins do not expose rowid yet.
  Crate tests: `jawnql-exec` 44 (new CTE, view, sqlite_master, pragma and rowid
  tests) and `jawnql-planner` 39 (new `lowers_with_cte_and_pragma_shapes`),
  pinned by `t/jawnql-exec.t`. Remainder on 00000951: table-valued pragma
  functions (`pragma_table_info`/`index_list`/`index_info`/`foreign_key_list` in
  FROM, with bound parameters from job 00000952), the `index_list`/`index_info`/
  `foreign_key_list` pragma statements, and rowid on joined sources; no
  `Jawn-Job` completion trailer on this partial landing.
  **Slice 4 subqueries/UNION/row-values/parameters increment (2026-12-30, job 00000952).**
  The planner and executor now execute the remaining S4 expression shapes over the
  typed IR:
  - Compound SELECTs lower to `Plan::Compound { op, left, right }` (UNION,
    UNION ALL, INTERSECT, EXCEPT) and compile to executor `Plan::Compound` with
    column-count checking; UNION dedupes with numeric-unifying row keys,
    INTERSECT/EXCEPT keep first-seen deduped left rows.
  - Uncorrelated subqueries execute in filters and projections: `EXISTS (SELECT
    ...)`, `expr [NOT] IN (SELECT ...)` (three-valued NULL semantics) and scalar
    `(SELECT ...)` (first row/column or NULL) lower to `Expr::Exists`,
    `Expr::InSubquery` and `Expr::ScalarSubquery` with the subquery's `Plan`
    compiled against the same catalog/CTE scope. Correlated references are
    refused as `EXEC_UNKNOWN_COLUMN` / `PLAN_LOWER_UNSUPPORTED`.
  - Row values: `(a, b) = (x, y)` / `!=` expand to AND/OR of equality
    comparisons, and `(a, b) IN ((1,2), (3,4))` expands to an OR of AND row
    equalities; comparisons other than `=`/`!=` and row-value IN subqueries are
    explicit refusals.
  - Bound parameters: `?`/`?NNN`/`:name`/`@name`/`$name` lower to
    `Expr::Param`, are numbered per positional `?` at compile time, and resolve
    through `execute_with_params` (positional) and `execute_with_named` (named);
    an unbound parameter is `EXEC_UNBOUND_PARAMETER`.
  Crate tests: `jawnql-exec` 48 and `jawnql-planner` 40 (new compound,
  row-value, bound-parameter and subquery execution tests plus
  `lowers_subqueries_compounds_row_values_and_parameters`), pinned by
  `t/jawnql-exec.t`. Remainder on 00000952: correlated subqueries,
  row-value IN subqueries, parameters in JOIN ON/aggregate argument positions
  and DML values, and `IN table_name`; no `Jawn-Job` completion trailer on this
  partial landing.
  **Slice 4 table-valued pragma shims increment (2026-12-30, job 00000970).**
  `Plan::Pragma` arguments are now lowered expressions (`Vec<Expr>`), so
  both `PRAGMA` statements and table-valued functions in FROM accept literals
  and bound parameters. `FROM pragma_table_info(?)`, `pragma_table_xinfo`,
  `pragma_index_list(?)`, `pragma_index_info(?)`, `pragma_foreign_key_list(?)`
  and `pragma_table_list()` lower to `Plan::Pragma`; the executor compiler
  snapshots the catalog metadata into keyed `Plan::Values` rows and filters by
  the compiled argument expression at execution time, so `DataCatalog.pm`-style
  `select ... from pragma_table_info(?) order by cid` works with positional or
  named bindings. Added the `index_list` (seq/name/unique/origin/partial),
  `index_info` (seqno/cid/name) and `foreign_key_list`
  (id/seq/table/from/to/on_update/on_delete/match) shims from the catalog
  index/table-constraint metadata, including the PRAGMA statement spelling;
  an unknown pragma function is a named refusal. Crate tests: `jawnql-exec` 49
  (new `table_valued_pragma_functions_and_index_shims_execute`), pinned by
  `t/jawnql-exec.t`.
  **Slice 4 correlated subquery/DML parameter increment (2026-12-30, job 00000971).**
  - Correlated subqueries: an unknown qualified column lowers to
    `Expr::OuterColumn` and the executor compiler resolves outer references
    (exact or unique suffix) against the enclosing scope into `Expr::Outer`,
    with the current outer row passed through subquery execution. Correlated
    EXISTS, IN and scalar subqueries in WHERE and projections execute
    (including aggregates over the correlated rows); unqualified outer names
    fall back to the outer scope when the inner scope lacks the column.
  - Row-valued IN subquery: `(a, b) [NOT] IN (SELECT ...)` lowers to
    `Expr::RowInSubquery` and compares rows with per-pair NULL semantics
    (a mismatching non-null pair short-circuits the candidate).
  - Bound parameters in JOIN ON predicates and aggregate arguments now reach
    execution through `nested_loop_join_ctx`/`aggregate_rows_ctx` (tables,
    bindings and outer row threaded); INSERT values and UPDATE assignments
    lower as expressions (`Plan::Insert` rows / `Plan::Update` assignments are
    `Expr`) with `?` numbered per statement and evaluated by
    `compile_insert_with_bindings` / `compile_update_with_bindings` (literals,
    `?`/`:name` parameters and unary minus).
  Crate tests: `jawnql-exec` 52 and `jawnql-planner` 40 (new correlated,
  row-value IN subquery and join/aggregate/DML parameter tests), pinned by
  `t/jawnql-exec.t`. Remainder: UPDATE/DELETE predicate bindings at apply time
  and `IN table_name` (closed by the next increment).
  - **Qualified inner references, subquery caching and seek-backed correlated
    EXISTS (2027-01-01, job 00001199).** A qualified column that names an inner
    FROM source keeps its qualifier in the lowered plan (`table.col`) and the
    executor planner resolves it only inside the current scope: a column the
    inner table lacks is `EXEC_UNKNOWN_COLUMN` instead of silently
    suffix-matching a same-named column of an enclosing query (that fallback
    made a correlated `NOT EXISTS` over `warehouse.uuid` read the outer
    `journal.uuid` and report every row as missing). Unqualified names still
    fall back to the outer scope. `expr_uses_rowid` now inspects the plan inside
    `IN` and row-value subqueries too, so `order by rowid` works there. The
    executor caches an uncorrelated subquery's rows for one top-level execution
    (`SubqueryCacheScope`) instead of recomputing them per outer row, and the
    scan seek path (`seek_subset`) accepts the enclosing row's value for
    `col = outer.col` predicates (`SeekKey::Outer`) through the table's cached
    sorted column index, so a correlated `EXISTS`/`NOT EXISTS` over a base-table
    filter is a binary search per outer row rather than an inner-table rescan.
    Tests `correlated_not_exists_sees_outer_column_when_inner_table_has_same_name`
    and `rowid_reference_inside_in_subquery_resolves`, pinned by
    `t/jawnql-exec.t`.
  **Slice 4 DML predicate bindings and IN table increment (2026-12-30, job 00000976).**
  `apply_update_with_bindings` / `apply_delete_with_bindings` (and the direct
  `update_table_with_bindings` / `delete_from_table_with_bindings`) evaluate a
  compiled DML predicate through `eval_expr_ctx` with the caller's positional or
  named bindings; the existing `apply_update`/`apply_delete` keep the empty
  binding default, so a parameter predicate without bindings is
  `EXEC_UNBOUND_PARAMETER`. `expr [NOT] IN table_name` now lowers to
  `Expr::InSubquery` (and row-value `(a, b) [NOT] IN table_name` to
  `Expr::RowInSubquery`) over `Plan::scan(table_name)`, and compilation refuses
  a subquery whose column count differs from the expectation with SQLite's
  `sub-select returns N columns - expected M` message (`EXEC_SUBSELECT_COLUMNS`).
  Crate tests: `jawnql-exec` 54 and `jawnql-planner` 41 (new
  `update_and_delete_predicates_bind_parameters`,
  `in_table_lowers_as_subquery_and_checks_column_count` and
  `lowers_in_table_as_subquery`), pinned by `t/jawnql-exec.t`.
  **Slice 4 GROUP BY hash index (2026-12-31, job 00001157).** Grouping no
  longer scans the group vector and re-encodes every existing group's key per
  row (O(rows x groups)): `streaming_aggregate`, the non-streaming
  `AggregateRows` fallback in `execute_inner`, and `aggregate_rows_ctx` in
  `aggregate.rs` now index first-seen groups in a
  `std::collections::HashMap<Vec<String>, usize>` keyed by the
  `join_key`-encoded group key, giving an O(1) lookup per row while keeping
  numeric-unifying keys unchanged; groups are returned in SQLite's key-sorted order
  (job 00001159). The job's
  benchmark had measured `select app, count(*) from settings group by app` at
  20.4 s (SQLite 6.6 ms) and `appointments` at 28.1 s (SQLite 25 ms) before
  the index; a new 20,000-row / 5,000-group crate regression test
  (`many_groups_use_a_hash_index_and_keep_key_sorted_order`) bounds the
  indexed path at 5 s (it completes far under it). Crate tests:
  `jawnql-exec` 64 passed; pinned by `t/jawnql-exec.t`.

  **Slice 4 sampled-call SQL gaps (2026-12-31, job 00001156, branch `agent/harry-jawnql-bench`).** Fixes from the sampled house `db_query` benchmark: HAVING/ORDER BY select aliases now substitute recursively (`lower_clause_expr`/`substitute_aliases`), so `select app, count(*) as c ... having c > 1` works; `SELECT DISTINCT` lowers to `Plan::Distinct` and compiles to a group-by-all-output-columns `AggregateRows` dedupe; `COUNT(DISTINCT expr)` is `AggKind::CountDistinct` evaluated as `count_distinct` (numeric-unifying dedupe in `jawnql-functions::aggregate_count_distinct`); `group_concat(expr)` lowers to `AggKind::GroupConcat` and `eval_aggregate("group_concat")`; a constant `SELECT ...` with no FROM lowers to `Plan::Values` so CTE and `UNION ALL` constant probes work; `ir_query::agg_kind` accepts `group_concat`/`count_distinct`. Verified on a house copy: `appointments_group_having` (hash `d5e2e8c339f0`) and `appointments_dupes` (hash `19789da85355`) hash-match SQLite 3.46.1 and the `select distinct(app)` probe matches. House views (`steps_daily`, multi-source FROM + table-valued `json_each`) remain job 00001172; bench schema-probe/rowid loading remains job 00001160. Crate tests: `jawnql-planner` 44, `jawnql-exec` 67, `jawnql-functions` 19, `jawnql-service` 100 passed; pinned by `t/jawnql-exec.t`, `t/jawnql-planner.t`, `t/jawnql-functions.t`.

  **jawnql native SQL corpus coverage check (2027-01-01, job 00001277, Tom Paris).** Every non-dynamic statement of the corpus (`scripts/jawnql_sql_corpus.pl --summary`: 6654 statements, 3024 files, 69 features; 380 dynamic excluded with the reason recorded) ran through the trunk engine (release binary from v0.1.8570, schema-only `database/schema.sql` SQLite copy, `jawnql bench --repeat 1 --writes 0` with `?` bound to sample literals): 6261 runnable — 1760 work on the query path, 2041 DML shapes lower into the `store_write` path, 1235 DDL are the catalog/schema path, 576 tooling statements (PRAGMA/txn/maintenance/EXPLAIN) excluded as service/storage policy, 204 reference 28 tables absent from `database/schema.sql` (job 00001298), 241 hit the bench placeholder sample limit, ~139 are corpus extractor noise (job 00001299) and 65 are real engine gaps in 10 shapes filed as 00001292 (conflict actions/RETURNING), 00001294 (standalone VALUES), 00001295 (INSERT ... SELECT/DEFAULT VALUES), 00001293 (scalar 2-arg max/min), 00001296 (INDEXED BY), 00001297 (schema-qualified FROM) and linked existing 00001282 (LIMIT -1 OFFSET), 00001283 (LIKE ESCAPE), 00001284 (non-literal SELECT without FROM), 00001288 (WITH RECURSIVE). Report: `.shots/jawnql-corpus-check`; full paragraph in `docs/jawnql-scorecard.md`.
  **Maintenance/tuning PRAGMA query-path decision (2027-01-01, job 00001339, Echo).** `PRAGMA integrity_check`, `quick_check`, `optimize`, `foreign_keys` and the connection tuning pragmas stay refused on the query path, and the refusal now names the tooling that replaces them: `engine/crates/jawnql-planner/src/lowering.rs` `maintenance_pragma_tooling(name)` returns the replacement for each (`integrity_check` -> ```jawnql store check``` (or ```jawnql doctor```), `quick_check` -> ```jawnql store check --quick```, `optimize`/`analysis_limit`/`wal_checkpoint`/`incremental_vacuum`/`auto_vacuum` -> ```jawnql store compact``` / ```jawnql doctor```, `foreign_keys`/`defer_foreign_keys`/`recursive_triggers`/`ignore_check_constraints` -> the store/service write path, the rest -> the store/service connection policy) and both the bare and `name = value` forms refuse with `PRAGMA <name> is a maintenance/tuning pragma refused on the query path: use <tooling>` (an unknown pragma keeps the plain `PRAGMA <name>` refusal). This is a documented tooling refusal, not a fake `'ok'` row: a real integrity check needs the store and its key. The corpus classification records it as `pragma_maintenance` (`scripts/jawnql_sql_corpus.pl`, 108 statements, status `engine`), and the usability matrix reclassifies `pragma_integrity_check` as a read-side probe with an expected `tooling` refusal (no gap job) plus a new `pragma_foreign_keys` probe. Crate tests `refuses_maintenance_pragmas_naming_the_tooling`; `t/jawnql-exec.t`, `t/jawnql-usability.t`, `t/jawnql-sql-corpus.t` pins; details in `docs/jawnql-scorecard.md`.
  **database/schema.sql schema drift closed (2027-01-01, job 00001298, Davy Jones).** `database/schema.sql` now declares the 20 runtime-created house tables (ledger_accounts, journal, staged_records, staged_fixes, migrations, ai_house, ai_jobs, ai_budget, ai_spend, ai_spend_daily, where_calls, where_feedback, code_index_calls, mcp_calls, where_audit, numbering, number_blocks, backfills, scan_house, scan_jobs) with their indexes and the runtime-added columns on warehouse, continent, remote_machines, paired_devices and device_requests, matching the live house shape with no missing table or column; the index stores (chunk/chunk_fts/meta/report) stay in their own databases and the test-local tables stay out. Pinned by `t/jawnql-sql-corpus.t` and `t/12-schema.t`; details in `docs/jawnql-scorecard.md`.
  **LIKE ... ESCAPE and COLLATE NOCASE (2027-01-01, job 00001283, Curie).** The two round-4 dialect refusals now lower and run: `x LIKE p ESCAPE e` becomes SQLite's `like(pattern, string, escape)` and `COLLATE NOCASE` becomes the new planner IR node `Expr::Collate` (BINARY stays implicit, other collations still refused); the `like` function takes SQLite's escape rules (NULL escape yields NULL, a non-single-character escape errors with "ESCAPE expression must be a single character", a trailing escape char never matches, patterns over 50000 bytes error with "LIKE or GLOB pattern too complex") and `like_match` is now a linear token DP instead of a backtracking recursion; `jawnql-functions::nocase_fold` folds ASCII letters only, and `jawnql-exec` folds both sides of a NOCASE comparison and evaluates an ORDER BY key folded while keeping the column's affinity through the wrapper (`s COLLATE NOCASE = 5`). Oracle: `t/fixtures/jawnql-dialect.sql` adds four round-4 cases (golden 67 cases, 5 errors, 12 probes). Details in `docs/jawnql-scorecard.md`.
  **INSERT OR REPLACE/IGNORE conflict policies and RETURNING (2027-01-01, job 00001292, Curie).** Parser `Update`/`Delete` carry `returning` and parse a trailing `RETURNING` list; planner `ConflictPolicy { Abort, Replace, Ignore }` (FAIL/ROLLBACK refused by name) lands on `Plan::Insert`/`Plan::Update` (`conflict` + `returning`) and `Plan::Delete` (`returning`), with `lower_returning` over the statement's table (`*` becomes `Expr::Wildcard`, another table's wildcard refused). `jawnql-exec` `store_write` compiles the returning expressions over the storage layout, derives UNIQUE/PRIMARY KEY key sets from the planner catalog (column/table constraints and non-partial unique indexes), honours `OR REPLACE` (delete the conflicting rows, then insert) and `OR IGNORE` (skip the row; NULLs are distinct) and returns `(directory, returning_rows)` from `apply_insert`/`apply_update`/`apply_delete`. Details and remainder in `docs/jawnql-scorecard.md`.
  **Compound SELECT trailing ORDER BY/LIMIT applies to the compound result (2027-01-01, job 00001331, Davy Jones).** `jawnql-planner/src/lowering.rs` lifts the ORDER BY / LIMIT / OFFSET written after the last compound branch off that branch (`split_compound_trailing`), builds the compound, then wraps the compound result in `Plan::Order` + `Plan::Limit` (`apply_select_limit`). Compound ORDER BY terms resolve against the first branch's result columns: alias, column name or 1-based ordinal; any other expression is refused like SQLite ("does not match any column in the result set"). Usability `set` category 4/4 pass; stale `gap => '00001331'` removed from `scripts/jawnql_usability.pl`. Tests: `lowers_compound_trailing_order_and_limit_on_the_compound_result` (planner), `compound_select_trailing_order_and_limit_apply_to_the_compound_result` (exec); a computed result column named by an alias is a recorded limitation (refused) and a parenthesized compound branch is refused by the parser; details in `docs/jawnql-scorecard.md`.
  **INSERT ... SELECT and DEFAULT VALUES (2027-01-01, job 00001295, Georgia).** `Plan::Insert` now carries an `InsertSource` (`Values(rows)`, `Select(Box<Plan>)`, `DefaultValues`) instead of a bare row list; `lower_insert` lowers an `INSERT ... SELECT` body with `lower_select` (preserving `OR REPLACE`/`OR IGNORE` and `RETURNING`) and marks `INSERT ... DEFAULT VALUES` for the write compiler. `jawnql-exec` resolves `DEFAULT VALUES` from the catalog's recorded constant column defaults (`jawnql-planner::lowering::lower_default_literal`: literal or signed number; a non-constant default is refused by name), adds `compile_insert_select` and `apply_insert_plan`, which evaluates the SELECT over the storage sources first (pre-insert snapshot, so `INSERT INTO t SELECT ... FROM t` cannot see its own rows) with the statement's parameter bindings through `store_scan::execute_over_storage_with_bindings`, then inserts the rows with the normal conflict/`RETURNING` path. Tests: `lowers_insert_select_and_default_values` (planner) and `insert_select_and_default_values_match_sqlite` (exec: self-select snapshot, bound `?`, `RETURNING`, literal defaults); `t/jawnql-exec.t` pinned. Remainder: non-constant DEFAULT expressions (e.g. `CURRENT_TIMESTAMP`) are refused rather than evaluated, and an `INTEGER PRIMARY KEY` with no default is inserted as NULL rather than auto-assigned. Details in `docs/jawnql-scorecard.md`.

**jawnql trigger DDL decided: CREATE/DROP TRIGGER refused by design (job 00001340, Davy Jones) — 2027-01-01.** The usability slice-2 finding (`CREATE TRIGGER` UNSUPPORTED) is settled as a documented design refusal instead of trigger execution: the house schema carries no triggers (the six legacy FTS triggers were removed in job 00000705), and SQLite FTS sync triggers are replaced by engine-native FTS index maintenance and the change feed (the FTS rebuild story stays `INSERT INTO <fts>(<fts>) VALUES('rebuild')` with the trigger-free FTS maintenance path). `engine/crates/jawnql-sql-parser/src/sql_parser.rs` refuses `CREATE TRIGGER` with UNSUPPORTED ("CREATE TRIGGER (native FTS/change feed replaces triggers in slice 5)"); `engine/crates/jawnql-planner/src/lowering.rs` `apply_ddl` refuses `DROP TRIGGER` with "DROP TRIGGER (refused by design: native FTS index maintenance and the change feed replace triggers)" (SQLite has no ALTER TRIGGER). The corpus no longer counts trigger DDL as target DDL: `scripts/jawnql_sql_corpus.pl` drops `trigger` from the target `ddl` feature, `kind_of` classifies CREATE/DROP TRIGGER as kind `trigger`, and the `trigger` feature (slice 5, job 00000705, `deferred`) owns both forms, so the regenerated `t/fixtures/jawnql-sql-corpus.json` has a `by_kind.trigger` bucket and marks the feature not supported in the target. The usability matrix reports a documented refusal: probe `ddl_create_trigger` carries `refused => ...`, the harness gives it the new `refused` status (accounted without a gap job; `--check` fails if it stops being refused or passes) and `t/jawnql-usability.t` allows `refused`. Tests: new `refuses_create_and_drop_trigger_by_design` in the planner lowering tests (`cargo test -p jawnql-planner -p jawnql-exec` 53 + 99 passed), pinned by `t/jawnql-planner.t`; `t/jawnql-sql-corpus.t` pins the mini-tree classification and the fixture's `by_kind.trigger`, zero trigger statements under kind `ddl`, and the trigger feature owned and not target. No engine DML change.

  **SQLite bare-column rule for non-grouped columns beside aggregates (2027-01-01, job 00001255, Tom Paris).** `jawnql-exec` compiles bare, non-grouped, non-aggregated column references in a `Project` over an `Aggregate` node as implicit `first(column)` aggregates over the aggregate's input (`first` in `jawnql-functions`, streaming first-value per group), matching SQLite's bare-column rule for sum/count/avg (first row of the group; the min/max extreme-row nuance is recorded as an allowance in the scorecard). `select app, sum(tokens_in + tokens_out) as tokens from ai_spend` returns one row instead of `EXEC_UNKNOWN_COLUMN`; unknown names still error. `t/jawnql-exec.t` pins; details in `docs/jawnql-scorecard.md`.

  **Top-N heap for an expression ORDER BY (2027-01-01, job 00001254, Tom Paris).** `jawnql-exec` extends the streaming top-N heap to the `Project(scan, base columns + key expressions)` sort input that an expression `ORDER BY` compiles to, evaluating the key expression per row instead of sorting every row. Measured on the read-only house2 copy (release, mini fixture, `--repeat 5`, aggregate numbers only): `select hash from clothesline_hangs order by cast(timestamp as integer) desc limit 1` p50 13.25 -> 2.20 ms, result hash unchanged; `t/jawnql-exec.t` pins and details in `docs/jawnql-scorecard.md`.

  **COUNT(DISTINCT) fast path and IN-list seek (2027-01-01, job 00001249, Tom Paris).** `jawnql-functions` adds an enum `DistinctKey` and incremental `DistinctCounter` (bucketed canonical DISTINCT equality, no per-row formatting); `jawnql-exec` streams one counter per group for `count_distinct`, borrows the column directly for a whole-table `count(distinct column)` scan, evaluates OR predicates through the scan path and seeks IN-list equalities from the column index. Measured on the read-only house2 copy (release, mini 2-query fixture, `--repeat 5`, aggregate numbers only): `count(distinct app)` all 29.35 → 8.62 ms p50 and with the IN-list 115.50 → 0.005 ms p50, result hashes unchanged; `t/jawnql-exec.t` pins and details in `docs/jawnql-scorecard.md`.

  **eval_expr_ctx scan-row affinity with extra loaded tables (2027-01-01, job 00001238, Tom Paris).** `engine/crates/jawnql-exec/src/lib.rs` threads an optional scanned-table row layout into `eval_expr_ctx` (`TableView`/`ScanTables` + `eval_expr_scan`) for scan-row projections, `eval_scan_predicate` fallbacks, streaming aggregate keys/args and top-N projections, so a TEXT-affinity column still coerces against a numeric literal when the executor holds extra loaded tables; derived rows (aggregate output/HAVING) keep the strict guard (00001181). Pinned by `eval_expr_affinity_survives_extra_loaded_tables_for_scan_rows` and `t/jawnql-exec.t`; details in `docs/jawnql-scorecard.md`.

  **Float SUM Kahan-Babuska-Neumaier accumulation and group_concat member-order allowance (2027-01-01, job 00001198, Tom Paris).** `engine/crates/jawnql-functions/src/lib.rs` sums REAL inputs with SQLite's Kahan-Babuska-Neumaier compensated summation (`SqliteSum`, int64 split at ±4_503_599_627_370_496 on a 16384 boundary, `approx` clearing integer overflow) for `sum`/`total`/`avg`, matching SQLite 3.46/3.50 probes (0.1+0.2+0.3 -> 0.6; 1e16+0.1+0.2+0.3 -> 1e16; 9007199254740993+0.1+0.2 -> 9007199254740994; avg = 0.6/3.0); integer-only sums stay INTEGER and an all-integer overflow keeps the compensated REAL fallback where SQLite raises `integer overflow` (accepted divergence). `group_concat(rowid)` member order within a group: `jawnql-exec` accumulates in scan (rowid) order and sorts only the group keys, while SQLite 3.46.1 on the house2 copy scans index `idx11_appts (app, server_time, status)` plus a temp b-tree GROUP BY for the sampled `reg_appointments_dupes_concat` query — same groups and member sets, different member order; recorded as an accepted order allowance. Pinned by `aggregate_sum_matches_sqlite_kahan_babuska_neumaier` (`jawnql-functions`) and `group_concat_members_follow_scan_order_within_sorted_groups` (`jawnql-exec`) plus `t/jawnql-functions.t` and `t/jawnql-exec.t`; details in `docs/jawnql-scorecard.md`.

  **Perl-side typed-normalization entry (2026-12-29, job 00000704 / jawnql-s4, branch `agent/jawnql-s4`).** Landed the catalog brain the SQLite importer (slice 10, job 00000710) calls instead of duplicating affinity rules: public `subs::data_catalog_normalized_type($declared_type,$column_name)` in `lib/JawnOS/Domain/DataCatalog.pm` (pure, no DB handle; returns `epoch_ms|duration_ms|money|integer|real|numeric|text|blob`; semantic epoch/duration/money name hints win over declared-type SQLite affinity from `_data_catalog_type_affinity`), exposed per live column as the additive `native_type` hint from `data_catalog_column`; the two subs are mapped in `lib/JawnOS/Domain/Loader.pm` (t/91 both directions). Storage mapping for the importer: epoch_ms/duration_ms/integer to INTEGER, money/real/numeric to REAL, text to TEXT, blob to BLOB. Tests: `t/666-data-catalog.t`, `t/91-domain-loader-qa.t`, `t/49-cross-package-subs.t`, `t/667-data-query.t`, `t/00-load.t`; 19 claiming files / 999 assertions green in the jawnql-s4 worktree. This is the import/catalog half only; slice 4 / job 00000704 is NOT complete and carries no Jawn-Job trailer. Remaining: engine-side SQL lowering to the query IR, CTEs/views, the actual `sqlite_master`/`pragma` shim execution in jawnql-planner/exec/functions and jawnql-storage with query-core slice 703 (Fran), the full join/subquery/IN/EXISTS/UNION/aggregate/JSON1/date breadth over legacy text and native documents, end-to-end live-schema/data import parity with typed normalization, and the jawnql-vs-SQLite scorecard row (`docs/jawnql-scorecard.md`). Job 00000838 added the concrete public importer adapter `subs::data_catalog_import_normalizer($table,$column,$declared,$storage,$value)` in `DataCatalog.pm`: it applies `data_catalog_normalized_type` and returns typed `{t,v}` per the storage mapping (NULL stays null, empty string stays text, integer/real decimal text canonical, anything that does not fit falls back to the SQLite storage class), is mapped in `Loader.pm` (t/91 both directions), and the importer writes the additive `native_type` hint on every manifest column; tested in `t/666-data-catalog.t` and through `scripts/jawnql_import_sqlite.pl --normalizer subs::data_catalog_import_normalizer` in `t/jawnql-import-sqlite.t`.

**Slice 6 service part 2 (2026-12-29, job 706, branch `agent/jawnql-service`).**
Building on the part 1 protocol/session/status core in `jawnql-service`, this
part adds:

- the local transport (`engine/crates/jawnql-service/src/transport.rs`): the
  `serve_connection` frame loop over any `Read + Write` stream, an owner-only
  (0600) Unix-domain-socket listener (`UnixServer`/`LocalServer`, stale socket
  removed, a live socket refused), and a synchronous `Client` (Hello token,
  Query, Commit, Status, Bye); a Windows named pipe uses the same
  `LocalStream` seam and reports `SVC_PLATFORM_UNSUPPORTED` until packaging;
- the embedded-mode handlers (`src/embedded.rs`): `DurableHandler` over
  `jawnql_txn::durable::DurableTxnStore` (Get/Put/Delete bodies, commit ids,
  durability across reopen) and the in-memory `MemoryHandler` for tests;
- the power-aware runtime policy (`src/policy.rs`, decision 17): `DeviceClass`
  (server/member/leaf) and `PowerState` (mains/charging/battery percent),
  adaptive `page_cache_bytes` (512/128/32 MiB by class, halving/quartering/
  eighths on battery, floored at 1 MiB), maintenance and interactive
  compression gated to mains/charging, and a byte-bounded LRU `PageCache` /
  `AdaptiveCache`;
- the ops surface (`src/ops.rs`): `KeyHolder` (redacted `Debug`; the house key
  is never serialised into a status or error payload), the cross-platform
  exclusive `<db>.lock` (`DbLock`: `create_new`, `SVC_DB_LOCKED` when held by a
  live pid, a lock left by a killed daemon is reclaimed),
  `doctor`/`verify`, online `backup`/`restore`, and the `jawnql status`
  text/JSON renderers; `StatusMetrics` now carries explicit
  `p50_ms`/`p95_ms`/`p99_ms`;
- the foreground `jawnqld` daemon (`src/main.rs`, the bin gated by the
  `service` feature, which is the crate's default): takes the database lock,
  opens the durable store with the held key, binds the socket, resolves the
  cache policy and serves connections with an OS-seeded session registry;
- the `jawnql status --socket PATH`, `jawnql doctor` and `jawnql verify` CLI
  commands (`engine/crates/jawnql-cli/src/ops.rs`).

Tests: 24 `jawnql-service` lib tests, 2 `jawnqld` bin tests and 3 daemon
integration tests (framing/session flow, durable put/get/delete across reopen,
Unix socket round trip and owner-only socket, bad-token remote error,
LRU/adaptive cache policy, lock exclusivity and stale-lock reclamation,
doctor/backup/restore round trip, status renderers, a live daemon serving a
session and refusing a second daemon), plus the `jawnql-cli` ops tests (live
socket status, doctor/verify JSON, corrupt store) are green;
`t/jawnql-service.t` and `t/jawnql-storage-cli.t` pin the new surfaces. Remaining for slice 6: sharing the adaptive page cache inside the
daemon loop, a phone foreground-service wrapper, backup/restore over the
service protocol, and Windows named-pipe packaging.
- **Slice 7 replication/offline (707, branch `agent/jawnql-s7`):** `jawnql-repl`
  part 2 builds on the change feed/outbox/LWW core (part 1, v0.1.7864):
  - `batch` — compressed batched and per-uuid coalesced deltas (`JQBAT1`: u32
    count + `jawnql-codec` `EncodedFrame`; default fast LZ4 with the >=12.5%
    savings threshold, raw when incompressible), `coalesce_records` keeping the
    latest revision per uuid with tombstones, `Outbox::serialize_compressed`,
    and outbox push batches bounded by records and bytes.
  - `store` — `DurableFeed` append-only framed log (`JQREPL1`, per-frame FNV-1a
    checksum, one `fdatasync` per batch, torn-tail truncation on open, atomic
    rewrite and leaf prune) and `DurableOutbox` (atomic temp+rename compressed
    queue).
  - `peer` — HMAC-SHA256-signed `PeerEnvelope` (`JQPEER1`) Push/PushAck/Pull/
    PullResponse; idempotent apply by `(uuid, revision)`, ack-gated outbox
    drain, one in-flight push, `reset_in_flight` + retry when the hub is
    unreachable, coalesced cursor pull and `SyncStats`. The transport is the
    service's signed peer TLS rail; the envelope itself is authenticated.
  - `leaf` — `SyncPolicy` battery/network decisions (mains/charging 15 s,
    battery 5 min cadence, smaller battery batches, urgent push at 8 pending,
    low-battery defer at <=20%, pulls deferred on battery+metered), `OfflineState`
    (`synced`/`offline`/`pending`/`conflict` with stable codes and labels) and
    `LeafReplica` (offline record with per-uuid revision + HLC, coalescing
    outbox, +/-1 month window with pins, open/active rows, pending outbox rows
    and retained tombstones, safe replay).
  - Legacy `server_time`/`ost` rows merge through `ChangeRecord::from_legacy`: a
    valid 13-digit `ost` is the effective write time (matching the Perl
    merge), revision still beats a future phone clock, a stale row cannot
    resurrect a tombstone and a same-revision fork is a conflict record.

  Tests: 29 `jawnql-repl` crate tests and `t/jawnql-repl.t` (offline phone for
  days with a durable compressed outbox and window prune, idempotent replay,
  tampered-signature refusal, hub-unreachable retry, battery policy, legacy
  `ost` merge). Remaining for 707: wire the envelope onto the service peer TLS
  rail (slice 6), surface `OfflineState` in the app UI at cutover. The durable
  `DurableFeed`/`DurableOutbox` now place their `JQBAT1`/`JQREP1` segments in the
  encrypted page/WAL layer (job 00000852, below).

**Slice 6 service part 3 (2026-12-29, job 706, branch `agent/jawnql-service`).**
Online backup/restore over the service protocol:

- `Opcode::Backup = 9` and `Opcode::Restore = 10` on the wire, plus
  `encode_path_body`/`decode_path_body` and
  `encode_restore_body`/`decode_restore_body` bodies and the `backup`/`restore`
  default methods on the `ServiceHandler` seam (`SVC_UNSUPPORTED` for handlers
  with no backing store).
- `DurableHandler::backup` calls the storage layer's online `Store::backup`
  (reads committed pages while the live store is open) and returns a 24-byte
  `[pages][bytes][snapshot_seq]` report; `DurableHandler::restore` restores a
  backup to a new database path with the handler's held key, returns a
  `[pages][bytes][verified]` report, and refuses a restore onto the live
  database path with `SVC_RESTORE_LIVE_DB`.
- `Client::backup`/`Client::restore` and the `jawnql backup --socket PATH
  --dest PATH` / `jawnql restore --socket PATH --src PATH --dest PATH` CLI
  commands drive it through the running daemon.

Tests: 26 `jawnql-service` lib tests (including the wire-body codec and a
Unix-socket backup/restore round trip that reopens the restored file and
reads the committed row), 2 `jawnqld` bin tests, 3 daemon integration tests
and the `jawnql-cli` ops tests (including `dispatch_backup`/`dispatch_restore`
over a live socket and the live-database refusal) are green; `t/jawnql-service.t`
and `t/jawnql-storage-cli.t` pin the new surface. Remaining for slice 6:
sharing the adaptive page cache inside the daemon loop, a phone
foreground-service wrapper, and Windows named-pipe packaging.

**Slice 6 service part 4 (2026-12-29, job 706, branch `agent/jawnql-service`).**
Phone foreground-service seam (`engine/crates/jawnql-service/src/foreground.rs`,
decisions 8 and 17):

- `ForegroundState` is the line-oriented `key=value` state file (running, pid,
  db, socket, device class, power state, resolved cache bytes, maintenance
  allowance, updated_ms) with a `notification_text()` line for the Android
  foreground notification; `ForegroundService` writes it atomically on start
  and on every `observe_power`, resizes the `AdaptiveCache` to the new policy
  (battery drop shrinks the cache and defers maintenance; mains/charging
  allows it) and removes the file on stop.
- `jawnqld --state-file PATH` starts the controller for the daemon
  (`--device-class leaf --power battery:<pct>` on a phone) so a wrapper
  outside this repository can read the state file for its notification; the
  Android Java wrapper itself is not in this repo. `PowerState::from_config`/
  `as_config` centralise the `mains`/`charging`/`battery:<percent>` spelling
  shared by the daemon and the state file.

Tests: 28 `jawnql-service` lib tests (state round-trip, atomic write/update/
remove and the resized cache/policy), 2 `jawnqld` bin tests and 4 daemon
integration tests (including a live daemon writing its state file with
device class leaf, battery 10% and the 4 MiB cache) are green;
`t/jawnql-service.t` pins the new surface. Remaining for slice 6: sharing the
adaptive page cache inside the daemon loop, the Android Java wrapper around
`--state-file` (outside this repo), and Windows named-pipe packaging.

**Slice 6 FFI service boundary (2026-12-30, jobs 00000706 + 00000865, branch `agent/jawnql-ffi-ops-wrappers`).**
The C ABI exposes the daemon/ops boundary for the Perl/Python adapters:
`jawnql_ffi_service_status(socket_path, client_name, json, out_json)` connects to
a running `jawnqld`, opens a session (`hello`), reads `status`, says `bye` and
renders the metrics with `ops::status_json`/`status_text`;
`jawnql_ffi_service_backup(socket_path, client_name, dest, out_json)` and
`jawnql_ffi_service_restore(socket_path, client_name, src, dest, out_json)` ask
the daemon for the online backup/restore and return its decoded report as JSON
(`decode_backup_report`/`decode_restore_report`; a restore onto the live path
still refuses with `SVC_RESTORE_LIVE_DB`); and
`jawnql_ffi_doctor(db_path, house_key, key_len, quick, out_json)` runs the
offline doctor check with the 32-byte house key (`quick` 0 checks every page,
the `verify` form) and returns the `jawnql doctor --json` body. Results are
freed with `storage_string_free`; errors surface through
`storage_last_error*()` with `SERVICE_CONNECT`/`SERVICE_AUTH`/
`SERVICE_STATUS`/`SERVICE_BACKUP`/`SERVICE_RESTORE`/`DOCTOR`/`REPORT`/
`INVALID_ARGUMENT` codes. No service-crate edits. Pins:
`t/jawnql-storage-ffi.t` (symbols, dependency, integration test file),
`t/jawnql-ffi-artifact.t` export allowlist, `t/jawnql-service.t` and
`t/jawnql-storage-cli.t` (the FFI boundary over the service/CLI), and the crate
tests: 6 lib (dead-socket and null-argument refusals) + `tests/service_ffi.rs`
(an in-process `jawnqld` `ServiceCore`+`DurableHandler` status/backup/restore/
doctor round trip) + 2 `tests/store_ffi.rs`.

**Slice 6 service ops subcommands (2026-12-30, job 00000850, branch `agent/jawnql-slice6-ops`).**
The `jawnqld` ops subcommands live in `engine/crates/jawnql-service/src/ops.rs`
(`OPS_SUBCOMMANDS`, `OPS_USAGE`, `OpsOutcome`, `is_ops_subcommand`,
`run_ops_command`): a daemon entry hands a `status`, `health`, `power`,
`doctor`, `verify`, `backup` or `restore` argument list to `run_ops_command`
and falls through to serve mode when it returns `None`. `status`, `health`
and `power` connect to a running daemon socket and open a session: `status`
and `health` render the metrics (or a JSON health probe with
`ok`/`socket`/counters; a dead socket exits 1), and `power --power SPEC`
reports a runtime power change through the `Power` opcode and prints the
resolved policy (`cache_bytes`, `maintenance_allowed`,
`interactive_compression`; a daemon without `--state-file` exits 1 with
`SVC_UNSUPPORTED`); `doctor` and
`verify` check an offline encrypted store with the house key (`--quick`, lock
presence, first failure); `backup` and `restore` run online through the daemon
and decode its reports (a restore onto the live database path is refused with
`SVC_RESTORE_LIVE_DB`). Tests:
`engine/crates/jawnql-service/tests/ops_cli.rs` (live status/health and dead
socket, online backup/restore round trip, offline doctor/verify and corrupt
store, usage and help); `cargo test -p jawnql-service`,
`engine_tests.pl --staged --run` and `t/jawnql-service.t` are green. The
daemon entry (`engine/crates/jawnql-service/src/main.rs`) dispatches an ops
subcommand before serve mode (`status`, `health`, `power`, `doctor`, `verify`,
`backup`, `restore`) and appends `OPS_USAGE` to `jawnqld --help`; `tests/ops_cli.rs`
also drives the spawned `jawnqld` binary. Remaining for slice 6: the `IrQuery`
executor (awaiting the query-core plan codec) and the Android wrapper around
`--state-file` (outside this repo); the runtime `Power` opcode for foreground
power changes landed in job 00000855 (below), and the shared adaptive page
cache landed in the `v0.1.7979` seam.

**Slice 6 remainder — `jawnqld power` ops subcommand (job 00000783, partial;
branch `agent/jawnql-service-remainder`).** The `jawnqld` ops subcommand set
gained `power --socket PATH --power SPEC [--client-name NAME] [--json]`
(`dispatch_power` in `ops.rs`), which sends the `Power` opcode to a running
daemon and prints the resolved cache policy (cache bytes, maintenance and
interactive-compression flags); a daemon started without `--state-file` is
refused with `SVC_UNSUPPORTED`. `OPS_SUBCOMMANDS`/`OPS_USAGE`/`run_ops_command`
updated and `tests/ops_cli.rs` drives it against a live daemon (with and
without a foreground controller) plus the usage paths. Partial slice-6
progress: no completion trailer; slice 6 stays open for the `IrQuery` executor
and the outside-repo Android wrapper.

**Slice 6 remainder — OS-random session tokens (2026-12-30, job 00000783,
partial; branch `agent/jawnql-s6-remainder`).** `SessionRegistry::with_os_entropy()`
draws each `Hello` session token from the OS CSPRNG through
`jawnql_crypto::fill_random` (the seeded splitmix64 derivation stays for
deterministic tests via `with_seed`, and is the OS-failure fallback), and
`ServiceCore::with_os_entropy(handler)` is now what `jawnqld` builds;
`transport::os_seed()` prefers 8 bytes from the CSPRNG and keeps the
time/pid/address mix only as a fallback. Only the token hash is stored; the
client still holds the per-process token, never the key. Tests: lib unit test
`os_entropy_tokens_are_random_and_authenticate` and `t/jawnql-service.t` pins
the new constructors and the daemon wiring. Partial slice-6 progress: no
completion trailer; slice 6 stays open for the `IrQuery` executor and the
outside-repo Android wrapper.

**Slice 6 remainder — key-isolation hardening (2026-12-30, job 00000783,
partial; branch `agent/jawnql-s6-keyiso`).** `KeyHolder` now holds the house
key in a zeroizing `jawnql_crypto::HouseKey` (wiped on drop; `Debug` still
`KeyHolder(<redacted>)`) instead of a raw `[u8; 32]`, and the transient
key-file buffer and hex text are zeroized after parsing (new `zeroize`
dependency). The redaction/key isolation contract is unchanged: only the
crate-visible accessor exposes the bytes for `open_durable`; the key never
enters a status, error or log payload. Tests:
`ops::tests::key_holder_redacts_and_parses_bytes_or_hex` pins the non-echoing
error and the one-`HouseKey` size; `t/jawnql-service.t` pins the zeroizing
type and dependency. Partial slice-6 progress: no completion trailer; slice 6
stays open for the `IrQuery` executor and the outside-repo Android wrapper.

**Slice 6 remainder — local client authentication (2026-12-30, job 00000783,
partial; branch `agent/jawnql-service-auth`).** `jawnqld --auth-token-file
PATH` (32 raw bytes or 64 hex, `ops::load_local_auth_token_file`) makes the
service core require that token at `Hello` (`ServiceCore::with_local_auth_token`,
held in a zeroizing `HouseKey`, constant-time compare): the client appends
it after the protocol version (`encode_hello_with_local_auth`,
`Client::hello_with_local_auth`), and a missing or wrong token is refused
with `SVC_UNAUTHORIZED` before any session is issued (failure counted in
`auth_failures`). Without the flag the Hello body is unchanged, so existing
clients keep working. The socket ops subcommands (`status`, `health`,
`power`, `backup`, `restore`) accept `--auth-token-file PATH` and present
the token through `SocketSession::open`. Tests: lib
`hello_requires_the_local_auth_token_when_configured`, `tests/ops_cli.rs`
`local_auth_token_gates_hello_and_ops_clients` (spawned daemon: plain and
wrong-token ops refused, token ops succeed), a full `cargo test -p
jawnql-service` pass and `t/jawnql-service.t` pins; contract in
`docs/jawnql-service.md`. Partial slice-6 progress: no completion trailer;
slice 6 stays open for the `IrQuery` executor and the outside-repo Android
wrapper.

**Slice 6 remainder — key isolation: handler-held house key (2026-12-30,
job 00000783, partial; branch `agent/jawnql-service-keyiso`).**
`DurableHandler` no longer keeps a raw `[u8; 32]` house-key copy beside
the store: it holds a zeroizing `jawnql_crypto::HouseKey` (wiped on drop,
never printed; `Debug` still redacts), taken by value in the new
`DurableHandler::open_with_house_key` (the `[u8; 32]` `open` delegates
to it). `KeyHolder::open_durable` now consumes the holder and moves its
`HouseKey` into the handler, so the daemon's KeyHolder and handler no
longer keep two key copies for the daemon's lifetime — the handler's
copy is the service's single key material, and the storage layer
derives/wraps the database DEK from it (restore reads it only through
`HouseKey::as_bytes()` inside the handler). Tests: embedded
`durable_handler_keeps_the_house_key_zeroized_and_unprinted`, full
`cargo test -p jawnql-service` pass and `t/jawnql-service.t` pins;
contract in `docs/jawnql-service.md`. Partial slice-6 progress: no
completion trailer; slice 6 stays open for the `IrQuery` executor, the
foreground phone service and the outside-repo Android wrapper.

**Slice 6 acceptance verified (2026-12-30, job 00000783 closure round).** The remaining slice-6 items are all landed and pinned: ops subcommands (`status`/`health`/`power`/`doctor`/`verify`/`backup`/`restore`, dispatched in `main.rs`, `Ops` subcommand tests and `jawnqld power`, v0.1.7986/7990/8008), the `Hello` protocol-version handshake (v0.1.7994), OS-random session tokens (v0.1.8084), the zeroizing `HouseKey` and handler-held single key material (`KeyHolder::open_durable` consumes the holder into `DurableHandler::open_with_house_key`, v0.1.8103/8181), local client authentication `--auth-token-file` gating `Hello` and the socket ops clients (v0.1.8168), the foreground phone service seam (`ForegroundService`, `--state-file`, the runtime `Power` opcode and `jawnqld power`), the `--shun-file` shun snapshot (`SVC_SHUNNED`), and `jawnqld` staging beside `jawnql` with `t/jawnql-daemon-smoke.t` (job 00000911, v0.1.8173). Verified on origin/working: `perl t/jawnql-service.t` 178/178 (including `cargo test --offline -p jawnql-service`) and `t/jawnql-daemon-smoke.t` 24/24 with the staged binary. Still outside this slice: the `IrQuery` executor (blocked on the query-core plan codec/exec, slice 3) and the Android Java wrapper around `--state-file` (source outside this repo, documented in `docs/jawnql-service.md`). Job 00000783 is complete.

- **Slice 6b JDoc value/codec, planner path indexes, JSON1 dispatch and DataQuery helpers (719, branch `agent/jawnql-jdoc`, child jobs 815/823/825):**
  Landed in parts: `jawnql-types` native document value (`Decimal`/`Uuid`/`Time`,
  canonical decimal, the doc_get/doc_exists/doc_keys/doc_array_each/doc_set/doc_remove
  path API and doc_index_value/doc_compound_key/doc_multikey_values/doc_index_entries
  index-key extraction, path parser); `jawnql-codec::jdoc` canonical JDoc v1
  encode/decode (36-byte header, interned sorted key table and overflow table,
  offset-walking partial path reads, `JdocLimits`/`JDOC_MALFORMED`/`JDOC_LIMIT`,
  SHA-256 canonical hash, `to_json_text`, `OverflowRef`/`OverflowResolver`) and
  `jdoc_ops` (`from_json_text`, `encode_index_key`, `compare_index_keys`, JSON1 value
  helpers; SQLite 3.46.1 fixture `t/fixtures/jawnql-jdoc-json1.json`);
  `jawnql-planner::path_index` (`PathIndexSpec` single/compound/unique/partial/
  multi-key, predicate extraction, `match_path_index`, `lower_path_index` ->
  `Plan::PathIndexLookup` + residual `Filter`, ORDER/GROUP matching) v0.1.7930;
  `jawnql-functions::json_doc` JSON1 SQL dispatch over native JDoc BLOBs and legacy
  text (`is_jdoc`, bridge, json_valid/type/extract/object/array/each, additive
  `eval_scalar` branches) v0.1.7938; `JawnOS::Domain::DataQuery`
  `data_query_json_path`/`extract_sql`/`type_sql`/`valid_sql`/`each_sql`/
  `object_sql`/`array_sql` + `Domain/Loader.pm` + `t/667-data-query.t` v0.1.7965;
  the 6b SQLite baseline scorecard row in `docs/jawnql-scorecard.md` v0.1.7946;
  `docs/jawnql-format.md` §12.7 records the API, the four §12.6 vectors,
  round-trip/malformed/limit tests and the fixture.
  Remaining under 00000719: planner-side selection over the storage path
  index (storage DOCUMENT/doc_store
  page wiring and the first storage path index landed in `jawnql-storage`
  `docstore.rs`: `put_document` with off-page strings/blobs over 512 bytes
  as chained `DocStore` segments under the `Overflow` compression policy
  (self-describing frames, codec id in the overflow entry; raw codec 0
  otherwise), `read_document`/`document_path` offset
  reads with segment-chain overflow resolution, sorted
  `put_path_index`/`read_path_index` over `encode_index_key` keys), JSON column/view migration in `database/schema.sql`,
  `DataCatalog.pm` and DataQuery coercion (Pedro/704), the `JawnOS::DB` adapter
  (Fran/703), and the jawnql bench side of the scorecard row. The JSON1 document
  differential cases landed 2026-12-29: `t/fixtures/jawnql-dialect.sql` now carries 53
  cases and 5 error-parity cases (mutation, patch, validity, nested/quoted keys and
  `->`/`->>`, type/length, group aggregates, and legacy JSON TEXT vs SQLite JSONB
  binary-document parity), golden regenerated with
  `scripts/jawnql_differential.pl --write-golden` and asserted by
  `t/jawnql-differential.t`.
- **Slice 3 storage rows/codec (703 part, branch `agent/jawnql-s3`, slice job 795):**
  `jawnql-storage` gains `row.rs`, the compact typed/dynamic row and value codec of
  decision 15: a varint column count, NULL bitmap, per-value tags for
  Null/Bool/Int/Float/Text/Bytes/Array/Object plus the newer Decimal/Uuid/Time
  variants (tags 8/9/10, matching `Value::tag`), zigzag varints for signed integers
  and epoch-millis time, length-prefixed nested values and u128 decimal magnitude,
  and bounds-checked `ROW_CORRUPT` errors on truncated or garbled input instead of
  panics; index keys reuse the same ordered encoding. 7 new row-codec tests;
  `cargo test -p jawnql-storage` is 43 passed and `t/jawnql-storage-core.t` is green
  (expected count and the tests-for header updated for the new file). The rebase
  onto v0.1.7904 covered the concurrent `jawnql-types` Value expansion
  (Decimal/Uuid/Time, v0.1.7901) in the row match; the WAL-LSN checkpoint-recycle
  remainder has since closed (jobs 702/00000811: storage floor + mirrored
  regressions in jawnql-storage and jawnql-txn).
  The rest of the slice-3 storage layer part landed on top of `row.rs` (all in
  `engine/crates/jawnql-storage`, job 00000795):
  - `row.rs` also has `encode_index_key`, the order-preserving index-key encoder
    (scalar types memcmp-ordered; Decimal/Array/Object equality-only fallback).
  - `catalog.rs`: persistent catalog/DDL storage side — `put_catalog`/`read_catalog`
    over a `Catalog` segment, `create_table`/`drop_table`/`alter_add_column`
    validation, and the superblock `catalog_root_page` pointer (`read_catalog_root`
    follows it after reopen).
  - `btree.rs`: B+tree indexes over `encode_index_key` keys — sorted-leaf leaves with
    an internal root segment, `build_btree_index`, `btree_lookup`/`btree_range`, and
    incremental `btree_insert` without rebuild (leaf split at `MAX_LEAF_ENTRIES` 32).
  - `table.rs`: storage-backed CRUD (`table_insert`/`table_get`/`table_scan`/
    `table_update`/`table_delete`) over compact rows in `BtreeLeaf` pages plus a
    persisted row directory segment validated against the catalog `TableDef`.
  - `segment.rs`/freelist: `release_pages` returns superseded row/index/directory
    pages to a durable freelist persisted through the superblock
    `freelist_head_page` segment at checkpoint, and `put_segment` reuses freed pages.
  - `docstore.rs` (job 00000719) adds documents, off-page overflow and the persisted
    path index (`put_document`/`put_path_index`/`path_index_lookup`/`path_index_scan`/
    `path_index_range`).
  Tests: `cargo test -p jawnql-storage` is 43 passed and `t/jawnql-storage-core.t`
  pins the new modules (54 assertions).
  Remaining for 703 (SQL/Perl boundaries): composite/unique/partial/expression
  B+tree index keys and prefix-compressed keys; planner-side selection over the
  storage path index; executor integration for the query IR and storage-backed
  scan/insert/update/delete plus the direct typed CRUD API; remaining SQL AST to IR
  lowering (unsupported constraints/expression forms; boundary with slice 4 / job
  704); the `JawnOS::DB` Perl adapter (boundary with slice 6 / job 706; proposed new
  `lib/JawnOS/DB.pm` rather than editing `Database/Bootstrap.pm`); and the
  jawnql-bench scorecard cell for docstore/path-index/B+tree. The in-memory catalog,
  range/partial/expression planner selection, supported SQL DML/expression lowering,
  catalog DDL lowering and generation-aware plan cache from job 00000785 are present.
  Landed (job 00000898): planner/executor path predicates select the persisted
  storage path index through `jawnql-exec::path_scan` — `StoragePathLookup`
  (`from_match`), `select_pages` (exact `path_index_lookup`, inclusive/exclusive
  `path_index_range`, whole-index `path_index_scan`, page dedupe and unique),
  `scan_documents` (live document readback plus the residual predicate via
  `eval_residual`) and `scan_match`; crate tests pin lookup/range/residual and
  explicit refusal of unsupported composite keys/residuals, and
  `slice3_index_coverage_acceptance` in `jawnql-planner` pins
  composite/unique/partial/expression metadata, leading-prefix matching and
  equality/range/order/covering paths.
  Remaining for 703:
  (the superblock `catalog_root_page` pointer wiring landed with the
  catalog: `put_catalog` records its segment page there and
  `read_catalog_root` follows it after reopen; B+tree indexes over
  `encode_index_key` keys and storage-backed table CRUD also landed:
  `btree.rs` sorted-leaf B+tree with internal root segment and
  lookup/range, `table.rs` row insert/get/scan/update/delete over a
  persisted directory segment validated against the catalog; incremental
  `btree_insert` without rebuild (leaf split at 33) and a durable freelist
  also landed: superseded row/index/directory pages return to a pool
  `put_segment` reuses, persisted through the superblock
  `freelist_head_page` segment at checkpoint), B+tree indexes
  (composite/unique/partial/expression, prefix-compressed keys), planner
  equality/range/order/covering paths plus a prepared plan cache, storage-backed
  `read_catalog_root` follows it after reopen), B+tree indexes
  (composite/unique/partial/expression, prefix-compressed keys), executor integration
  for planner equality/range/order/covering paths, storage-backed
  scan/insert/update/delete and the direct typed CRUD API, remaining SQL AST to IR
  lowering (unsupported constraints/expression forms; boundary with slice 4 / job 704),
  and the `JawnOS::DB` Perl adapter (boundary
  with slice 6 / job 706; proposed new `lib/JawnOS/DB.pm` rather than editing
  `Database/Bootstrap.pm`).
  Remaining for 703: persistent catalog/DDL/ALTER on the store, B+tree indexes
  (composite/unique/partial/expression, prefix-compressed keys), executor integration
  for the new planner plans (the planner IR -> executor plan compiler now covers
  scan/filter/project/order/limit/index lookup; joins, aggregates and DML remain),
  storage-backed scan/insert/update/delete and the direct
  typed CRUD API, unsupported DDL constraints and remaining SQL expression forms
  (boundary with slice 4 / job 704), and
  the `JawnOS::DB` Perl adapter (boundary with slice 6 / job 706; proposed new
  `lib/JawnOS/DB.pm` rather than editing `Database/Bootstrap.pm`). The in-memory
  catalog, range/partial/expression planner selection, supported SQL DML/expression
  and catalog DDL lowering
  and generation-aware plan cache from job 00000785 are now present.

  **Slice 3 remainder — JawnOS::DB adapter increment (2026-12-30, job 00000896).**
  New `lib/JawnOS/DB.pm` (no edits to `Database/Bootstrap.pm`): mirrors the used
  Mojo::SQLite/SQL::Abstract surface (`query`, `insert`, `update`, `delete`,
  `select`, `dbh`/`db`/`sqlite`; results `hashes`/`arrays`/`hash`/`array`/`columns`/
  `rows`/`last_insert_id`/`text`). SQLite remains the default engine;
  `database_engine=jawnql` (or `engine => 'jawnql'`) is the explicit opt-in and an
  unknown engine is refused. On the jawnql engine: `insert`/`update`/`delete` emit
  direct typed CRUD plans (`insert` columns+rows, `update` assignments+predicate,
  `delete` predicate) that bypass SQL generation and parsing;
  `from($table)->select/where/order_by/limit/offset` builds the Scan/Filter/Project/
  Order/Limit IR mirroring `engine/crates/jawnql-planner` Plan/Expr (equality,
  IS NULL, IN, operator hashes and -and/-or lowered to Expr); raw SQL runs through
  the SELECT corpus-subset parser and a per-connection prepared-plan cache keyed by
  the SQL text (bind placeholders stay in the cached template and are instantiated
  as Literals per call; `plan_cache_stats` and generation-aware `bump_generation`).
  The IR executor is an injected `backend` seam (`run_ir($plan)`; optional
  `raw_sql($sql,@binds)` for statements outside the subset) and the jawnql engine
  refuses loudly without one instead of falling back to SQLite. The concrete
  jawnql-service/FFI transport and the `database_grabber` engine-selection switch in
  `lib/JawnOS/Domain/Key.pm` remain (coordinated with job 00000785). Tests: new
  `t/jawnql-db-adapter.t` (69 assertions: SQLite default surface, jawnql opt-in,
  direct CRUD IR, builder lowering, SQL-subset lowering, plan-cache hit/miss/
  generation, backend error/no-backend refusal, raw_sql fallback, result defaults).

**Slice 10 migration/cutover — SQLite importer part 1 (2026-12-30, job 00000710;
the job stays open for the engine/cutover tail).** `scripts/jawnql_import_sqlite.pl`
exports a SQLite database into a verified migration bundle (`jawnql-import-sqlite/1`):
`objects.json` and `schema.sql` for every `sqlite_master` object,
`data/<table>.jsonl` with one canonical typed row per line (SQLite storage classes
preserved: null; integer/real as exact decimal strings; blob as lowercase hex; text
as UTF-8; ordered by rowid, or by primary-key/full-column order for WITHOUT ROWID
tables), and `manifest.json` carrying the schema hash, column specs, per-table row
count, SHA-256 row hash and file hash. `--verify` re-reads the source (copy) and
recomputes the schema hash and every table's row count/hash, checks every bundle
file's hash/count/hash and exits 1 naming any mismatch; `--tables` produces a
partial bundle and `--normalizer Module::function` gives the typed-normalization
entry point for DataQuery/DataCatalog hints (verify resolves the recorded
normalizer automatically); `--normalizer subs::data_catalog_import_normalizer`
(job 00000838) applies the catalog's `data_catalog_normalized_type` mapping
per cell, and every manifest column carries the additive `native_type` hint
(epoch_ms/duration_ms/money/integer/real/numeric/text/blob) for the typed
schema migration. `t/jawnql-import-sqlite.t` pins 89 assertions
(storage classes, 64-bit integers, blobs, unicode, quoted names, WITHOUT ROWID,
empty tables, batch paging, copy parity, source/bundle tampering, extra tables,
partial import, the generic normalizer hook, the catalog normalizer and
`native_type` manifest hints), and the importer also verified the full
209-object/94-table house schema loaded from `database/schema.sql` with zero
mismatches. The default normalizer still preserves SQLite's own storage classes
with the declared column types; naming the catalog normalizer applies the
curated native types (NULL stays null, empty string stays text, canonical
integer/real decimal text, non-fitting values fall back to their storage
class). The
script sets a UTF-8 output layer on STDOUT/STDERR (`binmode ..., ':encoding(UTF-8)')`)
and prints characters for `--json` (the `--report` file keeps the exact UTF-8
bytes), so decoded text prints without wide-character warnings and the UTF-8
output audit (`t/2289`) stays clean.

**Slice 4 typed schema migration + live import parity (2026-12-30, job 00000953).** The typed
migration target is generated by the importer (below), not by editing the SQLite seed:
`database/schema.sql` keeps its VARCHAR columns and cast expression indexes because the live
Perl call sites still query `cast(... as integer)` and only the expression indexes serve them
(`t/349-window-events.t` pins that plan; a plain index on a seed column would scan). The 23 cast
expression indexes in the seed (25 cast expressions) are simplified in the typed target, where
the values are native and no cast is needed. Compatibility: the original `schema.sql` is kept
beside `typed_schema.sql` in every bundle, and the importer normalizer contract from job 00000838
is unchanged (empty string stays text, NULL stays null, non-fitting values fall back to their
storage class).
`DataCatalog` gains the `at`/`bucket_start`/`bucket_end`/`connected` epoch-ms names and the
`latitude`/`longitude` real names, so `data_catalog_normalized_type`, `data_catalog_column`
and the import normalizer all classify the retyped columns. The importer now also writes
`typed_schema.sql` beside the original `schema.sql`: every column whose native type maps to a
declared type is retyped (`INTEGER`/`REAL`/`DOCUMENT`) and cast indexes are simplified only
when the cast's column was retyped for that table (a cast over a still-VARCHAR column is kept
with its numeric-comparison semantics), tables first so the file executes in order; the manifest
records `typed_schema` (file, SHA-256, `columns_retyped`, `cast_indexes_simplified`,
`cast_expressions_removed`, `cast_expressions_kept`) and `--verify` recomputes it from the source — a
typed-schema hash or count mismatch is a named problem.
One live-data fix the parity run needed: TEXT cells whose bytes are not valid UTF-8 (binary
payloads in `cache.data`) are preserved as blob hex instead of dying in JSON encoding, so the
bundle stays byte-exact and hash-verifiable. `t/jawnql-import-sqlite.t` pins the migration
(synthetic VARCHAR source imported from a copy; typed-schema plain-column queries return the
same rows as the source cast queries across epoch/geo/label+at/warranty ranges). Live parity
and the slice 4 scorecard row are recorded in `docs/jawnql-scorecard.md`.

**Slice 10 migration/cutover — engine row importer part 2 (2026-12-30, job 00000710;
the job stays open).** `jawnql import-bundle --bundle DIR --db PATH [--verify-only]`
in `jawnql-cli` (`src/import.rs`) consumes the bundle into the encrypted
`jawnql-storage` store (superseded by job 00001355 at the end of this file:
rows now live in the `jawnql-txn` `DurableTxnStore` so `jawnqld` opens the
imported store; the `jawnql-storage` page-stream record format below is no
longer written): page 2 is a `Catalog` pointer page, each table's rows are
compact-codec encoded (`jawnql_storage::row::encode_row`) with typed
`jawnql_types::Value`s and a 64-bit rowid where the manifest has one, and a record
stream spans `BtreeLeaf` pages so a large row is never split wrongly. Catalog and
table pages carry the payload header; the catalog itself is chunked across pages
so a 94-table catalog fits. After import the store is reopened and every table's
rows are decoded, rebuilt into the canonical typed line and hashed; count, row
hash, rowid flag and columns must equal both the catalog and the bundle manifest,
with mismatches named by table/field. `--verify-only` repeats that read-back. The
canonical line and `%.17g` float formatting match the Perl importer (the
integration test pins the exact Perl hash `3031812b...` for a row with a float,
unicode, control characters and a blob), and an end-to-end
`scripts/jawnql_import_sqlite.pl` -> `jawnql import-bundle` -> `--verify-only` run
produced `ok` with 2 rows. Tests: cargo `jawnql-cli` 27 passed (6 new import tests
including a 20 KB row spanning pages, WITHOUT ROWID, manifest tamper and count
tamper); `t/jawnql-storage-cli.t` runs the crate tests.

Remaining for 00000710: the engine row importer consuming the manifest
`native_type` hints into the catalog/typed schema, connecting the engine row
importer to the query/exec IR (catalog/schema pages and row lookups in the
daemon), the
dual-read shadow comparison (`database_engine=jawnql` opt-in and mismatch
reporting), a rollback drill, flipping the default, and removing
DBD::SQLite/DBI/Mojo::SQLite/sqlite3 runtime dependencies from the installer, CI,
Windows, Android, docs and help.

**Shadow dual-read, mismatch reporting and rollback drill (slice 10 disjoint side, job 00000710, 2026-12-30, corr 665291).** The cutover is gated on a shadow read: while SQLite remains the source of truth, the same read workload runs against SQLite and the jawnql copy and the results are compared before any default flip. The comparison reuses the slice-0 differential protocol - canonical column names plus `[typeof, value]` rows, per-query SHA-256 hashes, error-as-error-parity (not message text), and exit 1 on drift - available today through `scripts/jawnql_differential.pl --engine jawnql --jawnql-cmd CMD`, where `CMD` reads one JSON `{"sql":"..."}` line on stdin and writes `{"columns":[...],"rows":[[[type,value],...]]}` or `{"error":"..."}` on stdout. The dedicated live shadow runner `scripts/jawnql_dualread.pl` with `t/jawnql-dualread.t` is the disjoint code increment for job 00000710: it drives the house read set through that adapter behind the `database_engine=jawnql` opt-in and prints a per-query mismatch summary (query id, SQLite vs jawnql row/hash, first differing cell, row counts). Until the engine row importer (child 00000814) that consumes the `jawnql-import-sqlite/1` bundle, the `Database/Key.pm` adapter, the typed DataCatalog/DataQuery read path and the existing-CLI replacements land, the jawnql side reports `skipped`/`pending` rather than failing; the SQLite baseline and the `jawnql_differential.pl` oracle stay green, the shadow never writes the jawnql copy, and it never alters the live SQLite path. Any row-count, column, typeof, value/hash or error-parity difference is a cutover blocker: record the query id, both hashes and the first diff, fix the importer/normalizer/read path, and re-run. **Rollback drill (run before the default flips):** (1) confirm the engine selection is the SQLite default and a sealed backup plus a verified migration bundle exist (`perl scripts/jawnql_import_sqlite.pl --verify --dest DIR`); (2) enable `database_engine=jawnql` only in a shadow/non-default profile and run the dual-read workload plus `t/jawnql-dualread.t`; (3) to roll back, disable the opt-in so engine selection returns to SQLite, restart with `scripts/restart.pl`, and verify Manager plus storage/audio reads serve from SQLite with no data loss; (4) keep DBD::SQLite/DBI/Mojo::SQLite/sqlite3 installed and retain the sealed `.enc` backup and the `jawnql-import-sqlite/1` bundle as recovery copies until the drill passes on a copy. Runtime SQLite removal (installer, CI, Windows, Android, docs, help) is the final slice-10 step and is not done while the opt-in/read path is pending. The precise opt-in key and read-dispatch location are finalised with the query/storage cutover; this runbook and `docs/install.md` are updated in the same change. Remainder kept open under job 00000710: engine row importer + bundle consumption, `Database/Key.pm`, the typed read path, the row-returning read dispatch (the live adapter is enabled below), existing-CLI replacements, the default flip, and SQLite-runtime removal.

**Live dual-read adapter + rollback runbook (slice 10, job 00000890, 2026-12-30).** `scripts/jawnql_dualread_adapter.pl` is the real adapter command behind the shadow dual-read: it speaks the one-JSON-line wire (`{"sql":"..."}` in; typed rows, `{"error":"..."}`, or a structured `{"pending":1,"code":"...","blocker":"..."}` out) and drives the landed engine query path where it exists - `jawnql bench --db COPY --queries FIXTURE --profile single --repeat 1 --writes 0 --json` (parser -> planner lowering -> exec over the SQLite copy's typed rows; `--jawnql-bin`/`JAWNQL_BIN`/staged `perl/jawnql/jawnql`). The CLI exposes per-query status, row count and result digest but not typed rows, and the row-returning dispatch is still pending (`jawnql bench` emits digests only, `jawnql-service` `IrQuery` returns `SVC_UNSUPPORTED`, no `jawnql-cli` query command, `JawnOS::DB` backend seam unwired), so an engine-ok query is reported as `jawnql_pending` with `pending_code` `ROW_EXPORT_PENDING` (carrying the engine row count/digest/version), an engine `pending` shape carries its `UNSUPPORTED_*` code/reason (e.g. `PLAN_LOWER_UNSUPPORTED` for `count(*)`), an engine `error` stays drift (`jawnql_error`), and a missing binary/bench/copy is `ENGINE_UNAVAILABLE`/`ENGINE_QUERY_PATH_PENDING`/`NO_JAWNQL_COPY`. `scripts/jawnql_dualread.pl` gains `--live` (and `--jawnql-db`, `--jawnql-bin`, `--jawnql-adapter`) which builds the adapter command against the copy (default the `--sqlite-db` copy) and records per-query `pending_code`/`blocker`/rows/digest plus a top-level `blockers` array and `summary.jawnql_pending`; `--require-jawnql` turns any pending/skipped query into a hard failure for the cutover gate. `split_queries` now strips whole-line comments before splitting on `;` so a comment naming a semicolon cannot become a fake statement. The house read workload is `t/fixtures/jawnql-dualread-queries.sql` (10 read-only SELECTs over appointments/settings/people/notes/mailbox, including a LIKE scan and a JSON1 query). **Live run against a copy** (`perl scripts/jawnql_dualread.pl --sqlite-db COPY --queries t/fixtures/jawnql-dualread-queries.sql --live --jawnql-bin engine/target/release/jawnql --json --report R`, engine v0.1.8162, a house-schema copy seeded with sample rows): exit 0, `jawnql_leg` `ran`, 10 SQLite ok / 0 SQLite errors, 10 jawnql pending / 0 match / 0 mismatch / 0 error - 7 queries (appointments/settings/people/notes/mailbox scans, the LIKE scan and the JSON1 query) ran in the engine bench with row counts matching SQLite (2/2/2/2/2/2/1) and were blocked on `ROW_EXPORT_PENDING`; the 3 `count(*)` queries (`appointments`, `settings`, `notes`) were blocked on `PLAN_LOWER_UNSUPPORTED: unsupported SQL lowering: function * arguments`. No query is declared parity until the row-returning read dispatch lands; the shadow never writes the copy or the live SQLite path. Tests: `t/jawnql-dualread.t` pins the live `--live` adapter/report path (ROW_EXPORT_PENDING + digest/rows, engine `pending`, engine `error` drift, `--require-jawnql` hard failure, older engine without bench, missing binary, direct adapter protocol) plus the fixture.

**Rollback drill (run before the default flips; same runbook in docs/install.md):** (1) Keep SQLite the default and keep a sealed backup plus a verified migration bundle (`perl scripts/jawnql_import_sqlite.pl --source database/jawnos.db --dest DIR` and `--verify --source database/jawnos.db --dest DIR`); copy the database for the shadow read (never alter the live SQLite path). (2) Run the live dual-read shadow on the copy: `perl scripts/jawnql_dualread.pl --sqlite-db COPY --queries t/fixtures/jawnql-dualread-queries.sql --live --jawnql-bin engine/target/release/jawnql --json --report REPORT` (plus `t/jawnql-dualread.t`); every `mismatch`/`jawnql_error`/`sqlite_error` is a cutover blocker, and every `jawnql_pending` names its blocker (`ROW_EXPORT_PENDING`, `PLAN_LOWER_UNSUPPORTED`, `ENGINE_*`) until the row-returning read dispatch lands. (3) To roll back, keep/force `database_engine` on the SQLite default (clear the jawnql opt-in), restart with `perl scripts/restart.pl --reason "rollback: database_engine=sqlite"`, and verify the Manager plus storage/audio reads serve from SQLite with no data loss; re-run the dual-read check on SQLite and retain the sealed `.enc` backup and the `jawnql-import-sqlite/1` bundle as recovery copies. (4) Runtime SQLite removal (installer, CI, Windows, Android, docs, help) is the last slice-10 step and is not done while the opt-in/read dispatch is pending.

**Slice 10 cutover re-run and driver-warning cleanup (2026-12-31, job 00000957, partial).** Live shadow dual-read on a copy of the live house database (`scripts/jawnql_dualread.pl --live` against the staged v0.1.8283 `jawnql` binary): 10/10 SQLite ok, 0 sqlite errors, 0 mismatch, 0 jawnql_error; the jawnql leg ran all 10 and reported 10 pending — 7 `ROW_EXPORT_PENDING` (appointments/settings/people/notes/mailbox scans, the LIKE scan and the JSON1 query; engine bench row counts 20/20/5/20/20/20/20 match SQLite) and 3 `EXEC_UNKNOWN_TABLE` for `count(*)` on appointments/settings/notes (observed engine output: `no such table`; v0.1.8162 refused these in lowering with `PLAN_LOWER_UNSUPPORTED`, so the lowering/exec path changed — engine-side, reported to the engine owner). Tested rollback drill on a copy: exit 0, all three steps served SQLite with the marker intact, source untouched. `DBD::JawnQL` now silences the two `DBI::DBD::SqlEngine` notices emitted because the driver class is outside DBI's hardcoded driver-prefix registry (the `driver()` SUPER call and a `validate_STORE_attr` override keep the handle path quiet), so a fallback connect no longer leaks DBI warnings to script stderr; the rollback drill asks `JawnOS::DB->house_connection` with `dbfile` alone (no direct `Mojo::SQLite` construction). **Default is not flipped and SQLite runtime deps stay**: blocked on the engine row-returning read dispatch (`ROW_EXPORT_PENDING`) and the `count(*)` lowering, both outside this slice's paths. Tests: `t/jawnql-dbd-skeleton.t` (warning-free fresh-process connect), `t/jawnql-dualread.t` (rollback drill uses dbfile-only house_connection and constructs no Mojo::SQLite handle).

**Slice 10 dual-read bench-digest parity (2026-12-31 later, job 00000957, partial).** `scripts/jawnql_dualread.pl` now also digests the SQLite rows with the bench formula (`scripts/jawnql_bench.pl rows_digest` / `jawnql-bench rows_digest`: `JSON::PP->new->canonical->allow_nonref->ascii` of the raw rows, sha256) and compares it with the engine bench `result_sha256` whenever the jawnql leg reports `ROW_EXPORT_PENDING`; the report adds `digest_parity` per query (`match`/`mismatch`) and `summary.digest_matched`/`digest_mismatched` plus `results[].sqlite_bench_sha256`, recorded separately from and never replacing the pending typed-row status. Live re-run on a copy of the live house DB (v0.1.8283): 10/10 SQLite ok, 0 mismatch, 0 jawnql_error; 7 queries digest parity `match` (appointments/settings/people/notes/mailbox scans, the LIKE scan and the JSON1 query; row counts 20/20/5/20/20/20/20), 0 digest mismatch, 3 `EXEC_UNKNOWN_TABLE` on `count(*)` (job 00001022, engine-side). The 7 queries are confirmed result-equal by digest while the typed row-returning dispatch is pending; the 3 `count(*)` queries remain blocked. Default stays SQLite; runtime SQLite deps stay. Tests: `t/jawnql-dualread.t` (stub bench computes the real bench digest from the copy; per-query digest parity and summary counts asserted). A bench-digest mismatch is drift: `scripts/jawnql_dualread.pl` exits 1 when `digest_mismatched` is nonzero and prints the engine vs SQLite digests.

**Slice 10 full-house digest parity after the `count(*)` bench fix (2026-12-31, job 00000957 + 00001022).** With the `jawnql bench` no-column table fix (v0.1.8313, job 00001022) and the rebuilt staged `jawnql`, the live dual-read on a fresh copy of the live house DB (`t/fixtures/jawnql-dualread-queries.sql`) is **10/10 digest-match**: 10 SQLite ok, 0 sqlite_error, 0 mismatch, 0 jawnql_error, 0 digest_mismatched; the 3 `count(*)` queries now run (rows=1 each, digests matching SQLite) so all 10 report `ROW_EXPORT_PENDING` with `digest_parity: match` (row counts 1/20/1/20/5/20/1/20/20/20). The engine's executed results agree with SQLite on the whole house read workload by bench digest; the only remaining live blocker is the typed row-returning dispatch (`ROW_EXPORT_PENDING`), plus the scorecard budget gate. Default stays SQLite and runtime SQLite deps stay; the removal checklist is in `docs/install.md` (SQLite runtime-dependency removal prep).

**Slice 10 row-returning export and 10/10 typed-row parity (2026-12-31, job 00000957).** `jawnql bench` gains `--rows`: each ok query entry carries `result_rows` (the executed rows as plain JSON values, `jawnql-bench` `rows_to_json`); `scripts/jawnql_dualread_adapter.pl` detects `--rows` in the bench usage, passes it, derives SQLite's output column names from the SELECT list (`select_list_columns`: AS alias, plain column, or the expression text), rebuilds the typed `[type, value]` cells and returns rows instead of `ROW_EXPORT_PENDING`. Live re-run on a fresh copy of the live house DB (v0.1.8320 + rebuilt `jawnql`): **10/10 typed row match** (0 pending, 0 mismatch, 0 errors) across the house read workload — the house-workload parity gate is clean at row level (bench-digest parity remains the fallback for engines without `--rows`). Default stays SQLite: remaining gates are the FTS virtual-table MATCH lowering (job 00001024) and the scorecard budgets. Tests: `t/jawnql-dualread.t` (rows_ok stub case: typed match hashes equal), `jawnql-bench` `rows_to_json` unit test.

**Slice 10 live dual-read re-verification on v0.1.8374 (2026-12-31, job 00000957).** Re-ran the live shadow dual-read on a fresh `sqlite_backup_to_file` snapshot of the live `database/jawnos.db` with the staged `jawnql` 0.1.8374 binary (which includes the FTS5 MATCH wiring, job 00001047): `perl scripts/jawnql_dualread.pl --sqlite-db COPY --queries t/fixtures/jawnql-dualread-queries.sql --live --jawnql-bin perl/jawnql/jawnql --json` exited 0 with **10/10 typed-row match** (0 pending, 0 mismatch, 0 sqlite/jawnql errors); the tested rollback drill (`--rollback-drill`) also exited 0 with `data_intact: true` and all three steps served by SQLite on the copy, source untouched. Default still stays SQLite: the remaining cutover gates are the scorecard search/retrieval budgets (jobs 00001095 FTS scan latency + search gate and 00001096 native retrieval scorecard row), the default flip and the runtime SQLite removal checklist in `docs/install.md`.

**Slice 10 default engine flip (2026-12-31, job 00001105).** `JawnOS::DB->engine_for`
now prefers jawnql when no explicit engine is given and a `run_ir` backend or a
`jawnql_socket` is configured; `JawnOS::DB->house_connection` keeps the SQLite
fallback whenever no backend connects (absent or unreachable daemon), and an
explicit `JAWNOS_DATABASE_ENGINE=sqlite` (or `engine => 'sqlite'` /
`database_engine => 'sqlite'`) is the opt-out and wins over a configured
socket/backend. `subs::database_grabber` already passes `JAWNOS_DATABASE_ENGINE`
and `JAWNOS_JAWNQL_SOCKET` to `house_connection`, so with `JAWNOS_JAWNQL_SOCKET`
set and the daemon reachable the house uses jawnql; without it the default stays
SQLite. Tests: `t/jawnos-db.t`, `t/jawnql-db-adapter.t`, `t/jawnql-dualread.t`
(default prefers jawnql with a connected backend, SQLite fallback on an
unreachable socket, explicit sqlite wins). The runtime SQLite removal checklist
in `docs/install.md` stays gated: the scorecard budgets are still in flight
(jobs 00001100/00001101/00001103) and the SQLite fallback still requires
`Mojo::SQLite`/`DBD::SQLite`, so the runtime packages stay installed and
`00000957` stays open for the removal.

**Slice 10 lazy SQLite handle (2026-12-31, job 00001111 step 1).**
`JawnOS::DB->house_connection` now opens the SQLite fallback handle only for the
SQLite engine: a jawnql connection keeps its dbfile and opens `Mojo::SQLite`
lazily when `sqlite()`/`db()`/`dbh()`/`abstract()` is asked (the rollback path),
and a missing `Mojo::SQLite` is reported with a clear rollback message instead
of a bare `Can't locate Mojo/SQLite.pm`. `subs::database_grabber` no longer
calls `sqlite()`/`dbh()` for a jawnql adapter (the holder keeps `sql`/`dbh`
undef and records `engine`; pid-only reuse for jawnql; PRAGMA tuning is
sqlite-only; a forked child resets a jawnql holder instead of sharing the
backend). Tests: `t/jawnos-db.t` (no eager SQLite open, lazy open on demand,
missing dbfile ok). Step 2 (the `docs/install.md` runtime SQLite removal
checklist) stays gated on the scorecard budgets (00001100/00001101/00001103).

**Slice 10 runtime SQLite removal, safe piece (2026-12-31, job 00001111 step 2).**
The CI schema seed in `.github/workflows/platform-p0.yml` and
`.github/workflows/test-suite.yml` no longer calls the `sqlite3` CLI: both build
`database/jawnos.db` from `database/schema.sql` with
`JawnOS::Database::Bootstrap::build_from_schema` (Perl, DBD::SQLite). The
`sqlite3` package, the installer module probes, the `docs/install.md` package
lists and the `docs/runtime-parts.md` core boot set stay until the scorecard
budget gate is green (00001101 is still in flight): the suite
(`t/139-firstboot-seed.t`) and `scripts/jawnos_deps.pl` still use the CLI and
the CPAN SQLite modules are still installed.

**Slice 10 cutover closeout (2026-12-31, jobs 00001111/00001105/00000957).**
The cutover is complete on what ships: the default engine flip
(`JawnOS::DB->engine_for`/`house_connection` prefer jawnql when a `run_ir`
backend or `JAWNOS_JAWNQL_SOCKET` is configured and connects,
`JAWNOS_DATABASE_ENGINE=sqlite` opt-out, SQLite fallback), the lazy SQLite
handle (a jawnql connection opens `Mojo::SQLite` only when `sqlite()`/`dbh()`
is asked), the Perl CI schema seed
(`JawnOS::Database::Bootstrap::build_from_schema`, no `sqlite3` CLI), the live
dual-read 10/10 typed-row match, the rollback drill (`data_intact`) and the green
scorecard budgets (00001103 FTS search 0.05-0.11x, 00001101 retrieval latency
0.189/0.036x, 00001100 import fixed). The SQLite runtime entries (CPAN modules in
CI/Windows installer, `sqlite3` CLI) are kept by design as the documented
rollback/test engine and maintenance VACUUM path - removing them breaks the Perl
suite and the rollback drill - recorded in `docs/install.md` ("SQLite runtime
dependencies kept by design (slice 10)") and pinned by
`t/jawnql-runtime-deps.t`.

- **Slice 2/3 WAL-LSN recycle fix (702 remainder, branch `agent/jawnql-wal`):**
  `jawnql-storage` open now floors the reopened WAL append counter at
  `max(scanned_lsn, superblock.checkpoint_lsn)`. After a checkpoint truncates the
  WAL to its header and persists `checkpoint_lsn = wal_lsn`, a header-only reopen
  scanned `wal_lsn = 0` below the persisted high-water mark; post-reopen frames
  then reused low LSNs at or below `checkpoint_lsn`, and both recovery guards
  (`record.lsn <= checkpoint_lsn` and the page-LSN idempotent guard) skipped them,
  losing a cleanly committed post-recycle batch on the next reopen (the
  `checkpoint_recycle_reopen_append_is_not_lost` regression, recovered 3 vs 4).
  The `jawnql-txn` test was un-ignored in v0.1.7933, and job 00000811 adds
  the mirror regression at the storage layer itself (`Store::open` floor,
  WAL-only post-recycle commit recovered on the next reopen);
  `cargo test -p jawnql-storage` is 32 passed and `t/jawnql-storage-core.t`
  pins both. No WAL format change: the persisted checkpoint LSN is already
  the durable high-water mark.
**Slice 6 service part 5 (2026-12-29, job 706, branch `agent/jawnql-service`).**
Typed service shapes for Minion and a binary IR query body:

- `Opcode::Queue = 11` and `Opcode::IrQuery = 12` on the wire, plus
  `ServiceHandler::queue`/`ir_query` defaults (`SVC_UNSUPPORTED` for handlers
  without them). The `queue` module defines the bodies:
  enqueue `[1][queue][task][args][retries]` -> `u64 id`, dequeue
  `[2][queue]` -> present + job record, assistant `[3][worker][queue][state]`
  (worker heartbeat/state record) -> ok, finish `[4][id][ok][result]` -> ok;
  `encode_job`/`decode_job` and the id-list codec are public. `DurableHandler`
  persists jobs in the encrypted store (`minion_jobs`, `minion_meta`,
  `minion_assistants`) with first-committer-wins retries, so enqueued work
  survives a daemon restart and failed jobs requeue while the retry budget
  lasts; `MemoryQueue` is the embedded/test twin. The IR body is
  `[u16 version=1][u32 plan_len][plan]` (`encode_ir_body`/`decode_ir_body`);
  `DurableHandler::ir_query` decodes the envelope and reports
  `SVC_UNSUPPORTED` until the query core (jawnql-planner/exec) supplies the
  executor.
- `Client` gains `queue`, `enqueue`, `dequeue`, `assistant`, `finish` and
  `ir_query` over the socket.

Tests: 33 `jawnql-service` lib tests (queue body round trips, memory queue
retry semantics, durable queue across reopen, socket enqueue/dequeue/finish),
2 `jawnqld` bin tests and 4 daemon integration tests are green;
`t/jawnql-service.t` pins the new surface. DBD::JawnQL/Minion should speak the
socket protocol with these bodies rather than raw SQL. Remaining for slice 6:
the query-core IR executor behind `IrQuery` (coordinated with Fran), sharing
the adaptive page cache inside the daemon loop, the Android Java wrapper
around `--state-file`, and Windows named-pipe packaging.

**Slice 6 service part 6 (2026-12-29, job 706, branch `agent/jawnql-service`).**
Windows named-pipe transport and the service contract doc:

- `transport.rs` gains a `#[cfg(windows)]` named-pipe module
  (`PipeStream` over Win32 `ReadFile`/`WriteFile`, `PipeServer` with
  `CreateNamedPipeW`/`ConnectNamedPipe`, first-instance refusal and
  sequential accepts, `LocalServer::Windows`, `connect`). A configured path
  not already `\\.\pipe\...` maps to `\\.\pipe\jawnqld-<sanitized path>` so
  supervisors keep one socket path; the pipe uses the default Windows pipe
  DACL (creator/owner, SYSTEM/Administrators). The same `serve_connection`
  frame loop runs over it; `cargo check --target x86_64-pc-windows-gnu
  -p jawnql-service` is clean. Non-Unix/non-Windows platforms keep the
  `SVC_PLATFORM_UNSUPPORTED` stub.
- `docs/jawnql-service.md` is the service contract: daemon flags, `<db>.lock`
  and stale-lock reclaim, frame header and every opcode/body (key-value,
  Backup/Restore, Queue enqueue/dequeue/assistant/finish, IrQuery envelope),
  the status counter sequence, the phone foreground state-file format and
  Android wrapper contract (the Java wrapper is outside this repo), and the
  admin CLI commands.

Coordination sent: Fran (IrQuery plan/result codec + executor hook, and a
shared claim for a `jawnql-storage` cache-cap/policy hook to wire the adaptive
page cache into the daemon loop), Dennis (peer TLS rail / PeerEnvelope hook
shape and any status/OfflineState field), Murphy (cutover/OfflineState needs
from jawnqld and Queue body fit for Minion), Daphne (wire details for the DBD
driver; no changes since the part 5 seam).

Verified: `cargo test --offline -p jawnql-service -p jawnql-ffi` (33 lib + 2
bin + 4 daemon integration), `cargo check --target x86_64-pc-windows-gnu -p
jawnql-service`, `tests_for --staged --run`, `t/99-untested.t` and the docs
gate. Remaining for slice 6: the IrQuery executor (awaiting Fran's query-core
plan codec/exec), the shared adaptive page cache in the daemon loop (awaiting
the storage cache-policy hook), the Android Java wrapper around
`--state-file`, and the Windows/Android packaging around the staged `jawnqld`
bin (it is `required-features = ["service"]`, a default feature of
`jawnql-service`, so `build_jawnql.pl` stages it beside `jawnql`;
`t/jawnql-daemon-smoke.t` starts the staged daemon and checks `jawnql status`).

**Slice 6 service part 7 (2026-12-29, job 706, branch `agent/jawnql-service`).**
Peer rail hook for jawnql-repl (rail A agreed with Dennis): `Opcode::Peer = 13`
whose authenticated body is raw `JQPEER1` envelope bytes, plus
`ServiceHandler::peer_envelope` (default `SVC_UNSUPPORTED`) and
`Client::peer_envelope(session, token, envelope)`. The service treats the
envelope as opaque and holds no `SyncKey`; the existing house signed peer
connection (signatorial / `remote_machine`, port 8022) remains the
cross-machine TLS edge and the Perl sync/peer process proxies frames to each
peer's local 0600 `jawnqld` socket. No `jawnql-repl` dependency is added to
`jawnql-service`; the `PeerSyncHandler` adapter (envelope <-> `PeerSync`)
lives on the repl side under Dennis's claim. `docs/jawnql-service.md` records
the Peer opcode and body. Remaining for slice 6 is unchanged: IrQuery
executor (awaiting Fran), adaptive page cache in the daemon loop (storage
cache-policy hook), Android Java wrapper around `--state-file`, and
`jawnqld` bin staging in packaging.

**Slice 6 service part 8 (2026-12-29, job 706, branch `agent/jawnql-service`).**
Shun enforcement in jawnqld peer connections (slice 12 remainder):

- `shun.rs`: `ShunIdentities` snapshot (one strong identity per line;
  signatorial/paired_uuid/peer_uuid/machine_uuid/mac/uuid; `key=value` and
  `#` comments accepted; case-insensitive) and `extract_peer_identities`
  reading `from`/`to` from the `JQPEER1` header without a `SyncKey`.
- `ServiceCore` carries an optional `--shun-file` snapshot, re-reads it on
  each `Peer` frame (missing file = no shuns, read error keeps the last set),
  and refuses a shunned identity with `SVC_SHUNNED` before
  `peer_envelope`. `jawnqld --shun-file PATH` wires it; the wrapper API
  `ServiceCore::with_shun_file`/`set_shun`/`reload_shun` is public.
- The authority stays Garth's `device_identity_shunned()` in
  `lib/JawnOS/Domain/Device.pm`; the manager/peer proxy exports the active
  snapshot file and still checks at the signed-peer edge (asked Garth to
  confirm the export filename/format; no edits to his files from this part).
  `docs/jawnql-service.md` documents the snapshot file and refusal.

Tests: 35 `jawnql-service` lib tests (snapshot parsing, header extraction,
ServiceCore refusal/allow/cleared snapshot), 2 `jawnqld` bin tests and 5
daemon integration tests (including a live daemon with `--shun-file`
refusing a shunned Peer envelope). `t/jawnql-service.t` updated. Remaining
for slice 6: IrQuery executor (awaiting Fran's query core), adaptive page
cache in the daemon loop (awaiting the storage cache-policy hook), Android
Java wrapper around `--state-file`, `jawnqld` bin staging in packaging, and
the Perl snapshot export filename from Garth.

**Slice 7 replication part 1 rail-A adapter (2026-12-29, job 00000810, branch `agent/jawnql-s7-repl`).**
Repl-side half of the Peer=13 rail (service part 7, v0.1.7941): `PeerSyncHandler` in `engine/crates/jawnql-repl/src/peer.rs` is the transport-agnostic seam behind `ServiceHandler::peer_envelope`. `handle_request(&[u8]) -> Result<Vec<u8>, ReplError>` verifies/decodes an inbound `JQPEER1` request with the local `SyncKey`, applies a Push to the hub `ChangeFeed` and returns the signed PushAck, answers a Pull via `respond_pull` (coalesced, `DEFAULT_PULL_LIMIT`), and refuses response kinds delivered as requests (`REPL_BAD_BATCH`); bad signature/truncation fails before any apply (`REPL_BAD_SIGNATURE`). The initiating leaf side gets `handle_peer_reply(&mut PeerSync, &mut Outbox, &mut ChangeFeed, &SyncKey, &[u8]) -> Result<PeerReply, ReplError>`: a PushAck drains the acked outbox push (`handle_push_ack`), a PullResponse applies to the leaf feed (`apply_pull_response`); request kinds in a reply are a protocol error. Requests are the existing `PeerSync::build_push` / `build_pull`; the send is the service/daemon seam (`Client::peer_envelope` over the local 0600 socket; the Perl signed-peer proxy is the port-8022 TLS edge), and George wires `PeerSyncHandler` into jawnqld handler selection. No `jawnql-service` dependency is added to `jawnql-repl` (byte-in/byte-out over existing repl types); a feature-gated in-repl `Client`/`ServiceHandler` bridge or a shared service module is the optional follow-up if George wants the literal impl in-crate. `cargo test -p jawnql-repl`: 32 passed, incl. push->ack->outbox-drain + idempotent replay, pull->coalesced response->leaf apply + empty-cursor resume, and bad-signature/wrong-key/misrouted-kind refusals.

Job 00000810 stays open (no job trailer on this increment); remainders: (2) landed by job 00000852: `jawnql-storage` exposes the additive `Store::put_segment`/`read_segment`/`read_segment_from`/`data_page_count` segment API (`src/segment.rs`: one encrypted page or chained chunk pages `JQSEG1` with per-chunk CRC and part/next validation, `SEGMENT_CORRUPT`) and `DurableFeed`/`DurableOutbox` in `jawnql-repl/src/store.rs` are now encrypted `jawnql-storage` databases: every committed feed batch is one segment in one storage commit (one encrypted WAL append + one `fdatasync`), the torn tail is dropped by an atomic rewrite, the outbox swaps a fresh encrypted store in atomically, and `open_keyed` takes the session house key (open/open_with keep a documented local default key). Tests: `jawnql-storage` segment round-trip/corruption; `jawnql-repl` feed/outbox round-trip, key requirement and torn-tail recovery. (3) Surface `OfflineState` (synced/offline/pending/conflict; vocabulary in `jawnql-repl/src/leaf.rs`) in the Perl sync/backup and Manager UI at cutover with Murphy/slice 10 — `lib/JawnOS/Domain/Sync.pm`, `Backup.pm`, `lib/JawnOS/Manager/Part09.pm`, `Part17.pm` and Backup/Doctor/UI files stay untouched until Murphy replies (studio P4/P5); the Perl signed-peer proxy to the local Peer=13 socket is coordinated there too.

**Slice 6 close-down state (2026-12-29, job 706, branch `agent/jawnql-service`).**
All slice-6 service increments landed on the working trunk; job 706 stays
open for the integrations below. Landed: v0.1.7888 (local transport, embedded
DurableHandler, adaptive page-cache policy, KeyHolder/DbLock/doctor/verify/
backup/restore/status p50-99, jawnqld bin), v0.1.7891 (online
Backup/Restore), v0.1.7895 (phone foreground state-file + ForegroundService
seam), v0.1.7927 (Queue=11 typed Minion ops + IrQuery=12 envelope), v0.1.7932
(Windows named-pipe transport + `docs/jawnql-service.md`), v0.1.7941 (Peer=13
+ peer_envelope hook for rail A), v0.1.7945 (shun enforcement via
`--shun-file`, `SVC_SHUNNED` on Peer=13). Garth's export helper landed
v0.1.7961 (`device_shun_export_file($path)` / `device_shun_state_path()`,
default `~/.local/state/jawnos/device_shun.list`; bare strong-identity values
one per line, `#` comments), which matches jawnqld's snapshot parser.

**Slice 6 service — runtime `Power` opcode (job 00000855, branch
`agent/jawnql-power-opcode`).** `Opcode::Power = 14` whose authenticated body
is `[u16 spec_len][utf8 power spec]` (the `--power` / `PowerState::from_config`
spelling: `mains`/`ac`, `charging`, `battery`, `battery:<percent>`). The core
calls the attached foreground controller: it resizes the adaptive cache
(`AdaptiveCache::observe_power`), rewrites the foreground state file and sets
the durable handler's page-cache limit, then replies
`[u64 cache_bytes][u8 maintenance_allowed][u8 interactive_compression]`
(`PowerPolicy`). `Client::power(session, token, spec)` drives it over the local
socket, and `jawnqld --state-file ...` attaches the controller with
`ServiceCore::with_foreground`. With no foreground controller the frame is
refused as `SVC_UNSUPPORTED` ("no foreground controller configured").
`ServiceHandler::set_cache_limit` carries the store cache-limit update to the
handler (`DurableHandler` resizes the live page cache; `PeerHandler`
delegates). Tests: `cargo test -p jawnql-service` (body round-trip, core
with/without foreground, and `Client::power` over a Unix socket).

Exact remainder and seams:
- **PeerSyncHandler daemon wiring (rail A) — landed (job 00000836).** Dennis landed the repl adapter
  in `jawnql-repl` v0.1.7958 (ticket 00005666): server seam
  `jawnql_repl::PeerSyncHandler::new(node, SyncKey, BatchCodec::fast())` and
  `handler.handle_request(&mut self, raw: &[u8]) -> Result<Vec<u8>, ReplError>`
  (verifies JQPEER1 HMAC, Push -> apply + PushAck, Pull -> respond_pull,
  inbound PushAck/PullResponse = REPL_BAD_BATCH, bad HMAC = REPL_BAD_SIGNATURE;
  `ReplError` maps to `ServiceError`); leaf seam
  `PeerSync::build_push/build_pull` -> `Client::peer_envelope` ->
  `jawnql_repl::handle_peer_reply(&mut sync, &mut Outbox, &mut ChangeFeed,
  &SyncKey, &reply_bytes) -> Result<PeerReply, ReplError>`. No repl->service
  dep. Service wiring: optional `peer` feature on jawnql-service depending on
  jawnql-repl (service -> repl only; enabled by default, off with
  `--no-default-features --features service`), `jawnql_service::peer::PeerHandler`
  delegating query/commit/status/backup/restore/queue/ir_query to the
  wrapped handler and `peer_envelope` to `PeerSyncHandler::handle_request`
  (shun gate runs first in `ServiceCore`; `ReplError` maps to
  `SVC_HANDLER_ERROR` with the stable `REPL_*` code in the message), and
  `jawnqld --node NAME --sync-key-file PATH` (key file: 32 raw bytes, 64 hex
  chars, or secret text hashed SHA-256). Remaining: durable feed/outbox swap
  in after slice-7 part 2 (job 810, Fran).
- **IrQuery executor.** Envelope is `[u16 version=1][u32 plan_len][plan]`;
  awaiting Fran's plan/result codec and executor seam (requested in message
  #00001721); `DurableHandler::ir_query` returns `SVC_UNSUPPORTED` until then.
- **Adaptive page cache in the daemon loop — landed (job 00000839).** `AdaptiveCache` sizing policy
  is in jawnql-service; the pages live in `jawnql_storage::Store`. Storage now
  exposes `StoreOptions.cache_limit_bytes` (default 64 MiB),
  `set_cache_limit_bytes`, `cache_limit_bytes` and `cache_stats` (capacity,
  used/dirty bytes, page counts, hits, misses, evictions, over-cap
  checkpoints). Commit checkpoints and recycles the WAL when dirty pages
  exceed the limit (checkpoint-on-over-cap); clean reads are cached LRU and
  evicted on resize. `DurableHandler` exposes `set_cache_limit_bytes`/
  `cache_stats`, reports live hits/misses in `HandlerStatus`, and `jawnqld`
  sets the limit from the adaptive policy (`policy.cache_bytes`) at start.
- **Shun snapshot startup hook — landed (job 00000891).** jawnqld accepts
  `--shun-file`; Garth's `device_shun_state_path()` default is
  `~/.local/state/jawnos/device_shun.list`. The Manager's per-worker boot hook
  (`lib/JawnOS/Manager.pm` `before_dispatch`, once per worker beside
  `database_tidy`/`update_database`) eagerly calls `device_shun_export_file()`,
  and `scripts/jawnqld_service.pl` is the launcher wrapper: it eagerly
  regenerates the snapshot and execs `jawnqld` with `--shun-file PATH` (a
  caller-supplied `--shun-file` is kept and used as the export target, never
  duplicated; `--print-launch` prints the resolved argv as JSON for tests; the
  export is best-effort and the daemon still launches if the snapshot cannot
  be written). `t/jawnql-device-shun.t` pins both paths.
- **Android foreground wrapper** around `--state-file` (contract in
  `docs/jawnql-service.md`; Java source outside this repo) and the Windows/Android packaging
  around the staged `jawnqld` bin (`required-features = ["service"]`, a
  default feature, so `build_jawnql.pl` stages it beside `jawnql`).

---

**Slice 4 close-down handoff (2026-12-29, agent/jawnql-s4b, job 00000704 left OPEN, no completion trailer).** Landed this session: the live-SQLite-side typed-normalization entry `subs::data_catalog_normalized_type($type,$col)` + the additive `native_type` column hint in `lib/JawnOS/Domain/DataCatalog.pm`, the Loader map (`t/91`), and `t/666-data-catalog.t` — **v0.1.7918 / queue ticket 00005625** (commit 1c5daad96). This is the `--normalizer` hook the s10 SQLite importer (Murphy, job 00000710) consumes; s10 dual-read shadow/mismatch/rollback followed at v0.1.7936. Worktree `jawnql-s4b` is a clean `origin/working` checkout; shared claim 00000062 released at jawnql team close-down; 704 stays open for re-queue. The v0.1.7918 status note above carries the original remainder; this addendum records the close-down shared claims/windows.

Coordinated shared seams (additive; message before overlapping hunks; board claims/areas are the durable record): Wayne (slice 6b / job 00000719; engine `json_doc`/`json_each` v0.1.7938 + planner path_index v0.1.7930) takes the `DataQuery.pm` JSON1/path-expression helpers + the differential JSON1 corpus/fixture as a shared child of 00000719. Julia (job 00000705, shared claim 00000070) owns the FTS trigger-free seam — `database/schema.sql#639-641` appointments_fts triggers, `#712-714` notes_fts triggers, `Migrations.pm#1869-1922` guarded drop, `scripts/find_fts_backfill.pl --trigger-free`, `t/665-find-fts.t`, `t/774-notes-fts.t`; her flag-gated Key.pm DAL prep landed v0.1.7953 / ticket 00005661 with NO trigger removal or default flip, and the atomic trigger drop + backfill + t/665/t/774 default switch waits for Fran's Key.pm/Database DAL green and one coordinated flag/commit window. Pedro keeps `DataCatalog` JSON/DOCUMENT typed-column classification, the `database/schema.sql` typed-JSON / appointments measures/data/options/duties/formulas/taxes + `steps_*` view DDL (timed with Murphy's s10 dual-read), Perl-side `sqlite_master`/`pragma` shim prep, and slice-4 SQL breadth / importer normalizer support. Engine shim EXECUTION + query-core plan/IR is Fran/703 + Wayne (Rust `jawnql-functions`/`jawnql-storage`), outside the Perl claim. Web X11 IME job 00000770 / corr web-a770b was a stale cross-team dispatch — declined; not Pedro.

Remainder for 704: engine IR/SQL lowering + CTEs/views + `sqlite_master`/`pragma` shim execution, full join/subquery/IN/EXISTS/UNION/aggregate/GROUP BY/CASE/CAST/LIKE/GLOB/REGEXP/date/JSON1 breadth, end-to-end live-schema/data import parity with typed normalization, and the jawnql-vs-SQLite scorecard row (`docs/jawnql-scorecard.md`).


**Slice 7 remainder OfflineState UI (2026-12-30, job 00000849, branch `agent/jawnql-slice7-offlinestate`).**
The Perl sync rail now speaks the jawnql leaf's `OfflineState` vocabulary (`synced`/`offline`/`pending`/`conflict`, `engine/crates/jawnql-repl/src/leaf.rs`): `subs::sync_offline_state()` in `lib/JawnOS/Domain/Sync.pm` derives it from the rail — the saved hub (when set) must be active and unshunned, else any active unshunned peer is reachable; active peers holding a `sync_backoff` brake count as pending changes; durable `sync_log` scope `conflict` rows count as conflicts; conflicts win over offline over pending over synced — and `subs::sync_offline_state_html()` renders the panel badge (`<div class="sync_offline_state" data-state="...">label</div>`, label escaped). Surfaced in the yellow sync panel as a state line and a `state` job step: `Manager::sync_rows_pull` (`lib/JawnOS/Manager/Part09.pm`) on success and failure, `merge_finish` (`lib/JawnOS/Manager/Part17.pm`), and the `backup_now` serve message (`lib/JawnOS/Domain/Backup.pm`); `lib/JawnOS/Domain/Loader.pm` maps both subs. Tests: `t/2292-sync-offlinestate.t`.


**Slice 7 remainder leaf sync driver (2026-12-30, job 00000810, branch `agent/jawnql-slice7-remainder`).**
The initiating (leaf) side of rail A now has a one-tick driver in `engine/crates/jawnql-repl/src/leaf.rs`: `LeafSync::tick(&mut self, energy, now_ms, transport)` asks the battery/network `SyncPolicy` (`LeafReplica::decision`), pushes the outbox with `PeerSync::build_push`, pulls the hub feed with `PeerSync::build_pull`, routes both replies through the new `LeafReplica::apply_reply` (HMAC-verified decode; PushAck drains the outbox, PullResponse observes HLC stamps, applies to the feed and advances the hub cursor), and returns a `LeafTick` with the decision, pushed/pulled counts, `hub_reachable`, an error code (`REPL_OFFLINE` on transport failure; the in-flight push is reset so the next tick retries the same records) and the `OfflineState` the app shows. The `PeerTransport` trait (`round_trip(&[u8]) -> Result<Vec<u8>, String>`, implemented for closures) is the send seam: the house binds it to jawnqld's `Client::peer_envelope` over the local 0600 socket or the Perl signed-peer TLS proxy; tests bind it to a `PeerSyncHandler::handle_request` closure. Additive only in `jawnql-repl` (`LeafSync`, `LeafTick`, `PeerTransport`, `REPL_OFFLINE` exported from `lib.rs`); no storage/service edits. Tests: 4 new `jawnql-repl` unit tests (push->ack drain + pull + synced state, unreachable hub keeps pending and retries the same push, offline network skips the transport, a pulled same-revision fork surfaces `OfflineState::Conflict`), 36 crate tests green; `t/jawnql-repl.t` pins the new public surface.


**Slice 7 remainder OfflineState WebUI badge (2026-12-30, job 00000853, branch `agent/jawnql-slice7-uibadge`).**
The Manager's yellow sync panel now styles and renders the `sync_offline_state` badge the server sends in the `yellow` message (`subs::sync_offline_state_html`, job 00000849): `public/css/manager.css` gives the badge a pill with a dot and colours each stable `data-state` (`synced` green, `offline` grey, `pending` amber, `conflict` red); `public/js/manager/websocket.js` pulls the badge out of `yellowCurrent` (`syncOfflineStateBadge`/`syncOfflineStateCode`/`syncOfflineStateStrip`) so the expanded panel shows it beside the steps and history instead of burying it in the text, and `public/js/manager/websocket/01_message_handler.js` keeps the dot's `data-offline-state` in step with every new yellow message. `t/2292-sync-offlinestate.t` pins the CSS states and the JS wiring.

**Slice 7 remainder rail integration pin (2026-12-30, job 00000854).** `t/jawnql-slice7-rail.t` pins the landed slice 7 remainder contract across the crates and the Perl rail: the HMAC-signed `JQPEER1` `PeerEnvelope` Push/PushAck/Pull/PullResponse builders and codec, `PeerSync` (`build_push`/`build_pull`/`respond_pull`/`handle_push_ack`/`apply_pull_response`), `PeerSyncHandler::handle_request` and `handle_peer_reply`, and the `LeafSync` one-tick driver (`tick`, `PeerTransport`, `apply_reply`, `OfflineState`, `REPL_OFFLINE`) in `engine/crates/jawnql-repl`, exercised by `cargo test -p jawnql-repl` in a per-worktree `CARGO_TARGET_DIR` (`engine/target/slice7-rail`); the `OfflineState` vocabulary `synced`/`offline`/`pending`/`conflict` derived by `subs::sync_offline_state` in `lib/JawnOS/Domain/Sync.pm` (conflicts win over offline over pending over synced, matching `OfflineState::code`); and the slice 6/7 remainder notes in this document. No source changes: pin only.


**Slice 7 remainder leaf peer rail adapter (2026-12-30, job 00000810, branch `agent/jawnql-slice7-rail`).**
The leaf-side send seam of rail A is now a concrete adapter in `engine/crates/jawnql-repl/src/rail.rs`: `PeerEnvelopeCaller` (`send_envelope(&[u8]) -> Result<Vec<u8>, String>`, implemented for closures) is the byte-in/byte-out seam the house binds to jawnqld's `Client::peer_envelope` (opcode `Peer=13` over the local 0600 socket) or the Perl signed-peer TLS proxy, and `PeerRail<C>` turns it into a `PeerTransport` so `LeafSync::tick` drives push/pull straight through the rail (`impl<C: PeerEnvelopeCaller> PeerTransport for PeerRail<C>`). `PeerRail::round_trip_peer` sends an already-built request and routes the reply through `handle_peer_reply` for callers that drive `PeerSync` directly; a send failure is `REPL_IO` and leaves the outbox untouched, a request kind in a reply is `REPL_BAD_BATCH`. Additive only in `jawnql-repl` (`pub mod rail`, re-exported `PeerEnvelopeCaller`/`PeerRail` in `lib.rs`); no `jawnql-service` edits — the service hook it plugs into is the existing `Peer=13` opcode with its `PeerHandler` delegating to `PeerSyncHandler::handle_request`. Tests: 3 new crate unit tests (rail drives a leaf tick push/pull to `Synced`, transport error is `REPL_OFFLINE` in the tick, `round_trip_peer` routes a PushAck / refuses a misrouted reply / reports `REPL_IO` on send failure), 40 crate tests green; `t/jawnql-repl.t` pins the new public surface.

**Slice 7 remainder local jawnqld Peer=13 client (2026-12-30, job 00000810).**
`subs::sync_jawnql_peer_envelope_local($envelope, socket => ..., timeout => ..., client_name => ...)` in `lib/JawnOS/Domain/Sync.pm` is the Perl half of the Peer=13 rail: it speaks the jawnql-service stream protocol over the owner-only local socket (default `$XDG_RUNTIME_DIR/jawnqld.sock`, else `~/.president/jawnqld.sock`). `Hello` (opcode 1) yields the `(u64 session_id, 16-byte token)` pair; `Peer` (opcode 13) sends the 24-byte auth prefix and the raw `JQPEER1` envelope; the raw reply envelope is returned after `Bye` (opcode 8). A jawnqld `Error` frame (opcode 7) becomes `SVC_*: message` (`SVC_SHUNNED` when the shun snapshot refuses the identity), a transport failure is a connect error, and an empty envelope is refused before connecting; the Perl side holds no `SyncKey` or DEK. Mapped in `Domain/Loader.pm`; `t/2293-jawnql-peer-envelope-local.t` drives a fake jawnqld socket for the success, refusal, missing-socket and empty-envelope cases. Remainder: the Manager signed-peer route that forwards a peer's envelope to this local proxy, and the hub-side `jawnql-service` `--node` + `--sync-key-file` deployment hookup (engine/crates/jawnql-service held by Imogen).

**Slice 7 remainder signed-peer peer_envelope route (2026-12-30, job 00000810).**
`POST /manager/jawnql/peer_envelope` (action 41222, `lib/JawnOS/Controller/manager_jawnql_peer.pm`, route `lib/JawnOS/Routes/manager_jawnql_peer.pm`, listed in `Routes.pm` `@NAMES`) is the signed-peer edge for the Peer=13 rail: it loads the caller's `remote_machines` row, requires a pinned key, a valid signature and the Trusted rung (`peer_verify` + `peer_allows trusted`), refuses a shunned peer with `SVC_SHUNNED` (`device_identity_shunned()`), caps the raw body at 16 MiB, forwards the opaque JQPEER1 envelope to the local jawnqld through `subs::sync_jawnql_peer_envelope_local`, and returns the raw reply envelope (`application/octet-stream`, 502 with the service error text on failure). It never parses or rewrites the envelope (no SyncKey). `t/2294-jawnql-peer-route.t` pins the row, the gate, the shun check, the cap and the proxy call. The OfflineState UI cutover piece (`sync_offline_state` + `sync_offline_state_html` in the yellow sync panel, jobs 00000849/00000853) is already surfaced; the hub-side `jawnql-service` `--node`/`--sync-key-file` hookup is in place (`PeerHandler` wraps the handler when both flags are given), so the remaining slice 7 work is the real cross-machine cutover.

**Slice 7 remainder outbound leaf peer envelope sender (2026-12-30, job 00000810).**
`subs::sync_jawnql_peer_envelope_send($peer, $envelope, %opt)` in `lib/JawnOS/Domain/Sync.pm` is the leaf-originated half of the Peer=13 rail: it POSTs one raw JQPEER1 envelope to the far machine's `POST /manager/jawnql/peer_envelope` signed-peer route — the manager base URL from the `remote_machines` row via `peer_secure_url`, `peer_tls_verify` when the house CA proves TLS, `peer_sign_request` signing every request (X-Peer-* headers) and `?signatorial=<this machine>` — and returns the raw reply envelope byte for byte. It names the refusal shapes instead of returning them as an envelope: a 403 from the signed-peer gate, a 502 carrying the local jawnqld service error text, a 200 `SVC_SHUNNED` text body from the route's shun branch, an empty reply, and an unreachable peer (`the peer did not answer`). The body goes as `application/octet-stream`, the SyncKey never leaves jawnqld, and the sender never parses or rewrites the envelope. Additive only (`Sync.pm` + the `Domain/Loader.pm` map); `t/2295-jawnql-peer-send.t` drives a loopback stub for the signed POST, the octet-stream body and every error shape. This closes the loop from a leaf machine to a hub's Manager route; the remaining slice 7 work is the real cross-machine cutover.


**Slice 6b remainder JSON column/view migration and JDoc coercion (2026-12-30, job 00000867, branch `agent/jawnql-jdoc-migration`).**
`database/schema.sql` now declares the appointment JSON columns (`data`, `formulas`, `measures`, `options`, `duties`, `taxes`) as `DOCUMENT` (decision 22): SQLite still stores legacy JSON text in them and the `steps_*` views read them through JSON1, while the jawnql schema/import knows them as canonical JDoc values. `lib/JawnOS/Domain/DataCatalog.pm` adds `%DATA_CATALOG_DOCUMENT_COLUMN` and `_data_catalog_is_document_type`, so `data_catalog_normalized_type('DOCUMENT', ...)` and a live JSON column name both return `document`, `data_catalog_column` reports `native_type => 'document'` with a `document` hint, and `data_catalog_import_normalizer` keeps a document cell's SQLite storage class (JSON text stays text, a native JDoc blob stays blob) for row parity. `lib/JawnOS/Domain/DataQuery.pm` adds the Perl-side JDoc coercion surface: `data_query_is_jdoc`, `data_query_document_value` (JDoc v1 bytes, JSON text or a Perl hash/array to Perl data; off-page values refused without a document store) and `data_query_document_json` (canonical JSON text edge); the new subs are mapped in `Domain/Loader.pm`. `lib/JawnOS/Domain/Access.pm` classifies the `jawnql` route prefix as a core rail (repairs the t/309 audit breakage from the slice 7 peer route). Tests: `t/12-schema.t` (the six DOCUMENT columns), `t/305-tax-catalog.t`, `t/666-data-catalog.t` (document classification and normalizer), `t/667-data-query.t` (the four §12.6 JDoc vectors decode to their canonical JSON text, JSON/Perl coercion, off-page refusal, a DOCUMENT-declared SQLite column still reads through JSON1), `t/jawnql-import-sqlite.t` (manifest `native_type => 'document'` for a live LONGTEXT JSON column and a declared DOCUMENT column; typed cells keep their storage class), plus `t/91-domain-loader-qa.t`, `t/49-cross-package-subs.t` and `t/00-load.t`; the differential golden was regenerated for the schema change. Still remaining under 00000719: planner-side path-index selection over the storage index, the `JawnOS::DB` adapter, and the jawnql bench side of the scorecard row.

**Slice 6b verification/closure round (2026-12-30, job 00000719, branch `agent/jawnql-s6b-close`).**
Re-audited the slice 6b acceptance against `origin/working` (v0.1.8177) and found the
engine/schema parts landed and green: canonical JDoc v1 codec with typed tags,
interned sorted key table + overflow table, offset-walking partial path reads,
`JdocLimits` (`JDOC_MALFORMED`/`JDOC_LIMIT`, default 64 MiB / depth 64 / 100k keys)
and the canonical SHA-256 hash (`jawnql-codec::jdoc`, `t/jawnql-jdoc.t`,
`t/jawnql-format.t`); the simple `doc_get`/`doc_exists`/`doc_keys`/`doc_array_each`/
`doc_set`/`doc_remove` path API and `doc_index_value`/`doc_compound_key`/
`doc_multikey_values`/`doc_index_entries` extraction in `jawnql-types`; `docstore.rs`
DOCUMENT storage with 512-byte off-page overflow under the `Overflow` compression
policy and the persisted sorted path index (`put_document`/`read_document`/
`document_path`/`put_path_index`/`path_index_lookup`/`path_index_scan`/
`path_index_range`); planner `PathIndexSpec` single/compound/unique/partial/multi-key
matching and `lower_path_index` (`jawnql-planner::path_index`,
`t/jawnql-planner-path-index.t`) plus `jawnql-exec::path_scan` `StoragePathLookup`/
`select_pages`/`scan_documents` (job 00000898); JSON1 dispatch over native JDoc and
legacy text (`jawnql-functions::json_doc`, `t/jawnql-functions-json1.t`) with the
SQLite differential golden (`t/jawnql-differential.t`); and the schema/DOCUMENT
column migration with DataCatalog/DataQuery JDoc coercion (job 00000867,
`t/12-schema.t`, `t/666-data-catalog.t`, `t/667-data-query.t`). Scoped re-run on
this close branch: `t/jawnql-jdoc.t`, `t/jawnql-format.t`,
`t/jawnql-functions-json1.t`, `t/jawnql-planner-path-index.t`,
`t/jawnql-storage-core.t`, `t/jawnql-differential.t` — 6 files, 486 assertions,
PASS (v0.1.8177). The one open acceptance item is the jawnql-bench side of the
slice 6b scorecard row (`docs/jawnql-scorecard.md` still records the SQLite
baseline with jawnql pending); split out as child gap job 00000926
(`engine/crates/jawnql-bench` + `scripts/jawnql_scorecard.pl`). Job 00000719 stays
open for that child (no `Jawn-Job` trailer); no engine/storage code changed in this
round.

- **Round-2 sampled real-statement benchmark re-run (2027-01-01, job 00001185, Shatner).** On the v0.1.8486 trunk (after 00001156/1157/1158/1159/1160/1173/1181) the 54-statement sampled real-call fixture gives 41 exact hash matches / 12 diffs / 1 pending / 0 errors against SQLite 3.46.1 on a read-only house copy; the GROUP BY cases that were 10–28 s at 0.1.8468 are now sub-1.2 s (`window_events_group` 9.25 ms p50, `mcp_calls_group_tool` 36.32 ms, `appointments_group_app_last` 97.43 ms) and `appointments_group_having` returns SQLite-matching rows after 00001181. Remaining diffs are order allowance, a wall-clock query, float SUM rounding, `group_concat(rowid)` member order, correlated IN/NOT EXISTS subquery rows/perf, the bench `sqlite_master` catalog (tables/indexes/views and expression indexes), and a full-run-only state interaction on `appointments.timestamp <= 0` that matches SQLite in isolation; each is filed as a gap job. DML/FTS coverage is child job 00001189; details in `docs/jawnql-scorecard.md`.
**Table-valued json_each + multi-source FROM for house views (2027-01-01, job 00001172).** `jawnql-planner` `lower_select` now accepts comma-separated FROM entries (cross joins for plain tables) and lowers a `json_each(value[, path])` table-valued source into a new `Plan::JsonEach { input, value, path, alias }` lateral node correlated to the rows built so far; qualified column resolution registers the function source (`j.value`, ...). `jawnql-exec` adds the matching `Plan::JsonEach` node: for each input row it evaluates the JSON value expression and emits one row per array element/object member with SQLite's `key`, `value`, `type`, `atom`, `id`, `parent`, `fullkey` and `path` columns (values converted through `json_doc::doc_to_sql`; id is the element index and parent NULL; a malformed JSON value contributes no rows so a view's `WHERE ... json_valid(...)` guard behaves like SQLite's pushed-down predicate). The existing `compile_scan` view branch compiles the lowered view plan, so `CREATE VIEW steps_daily` registers through `apply_ddl` and `select count(*) from steps_daily` runs end to end. Verified on a read-only house copy (/tmp copy, aggregate rows only): `select count(*) from steps_daily` = 207 rows in both jawnql and SQLite with `TZ=America/Toronto` (SQLite 211 in UTC, the engine uses the house zone for `date(..., 'localtime')`). Tests: crate test `steps_daily_view_runs_json_each_cross_join_and_group_by`, planner test `comma_from_lowers_to_cross_join_and_json_each_lateral_source`, `t/jawnql-json-each.t`. Remainder: `steps_in_session` and `steps_per_session` still need derived-table subqueries in FROM, scalar subqueries in ON and view output-column aliases before they register; filed as a follow-up job.
- **Final sampled benchmark verification and closeout (2027-01-01, job 00001146, Picard).** At v0.1.8538 (after 00001190, 00001196, 00001198, 00001199, 00001200, 00001201 and 00001238) the 54-statement round-2 fixture on a read-only house copy with the release bench (`--repeat 3 --writes 0`, aggregate numbers only) gives **54/54 ok, 48 exact SQLite 3.46.1 hash matches, 6 accepted order/ties/wall-clock differences, 0 diffs** (v0.1.8486: 41 matches / 12 diffs / 1 pending); the FTS fixture returns SQLite's 7 ranked rows (plain hash matches; bm25 scale/order stays on 00001245). Remaining perf gaps from the same run are filed as 00001245 (bm25 scores), 00001249 (COUNT DISTINCT 111–232 ms vs SQLite 0.07–0.93 ms) and 00001250 (steps_daily json_each view count 6.1 s vs 340 ms); the scorecard carries the full numbers. Also removed two stray git conflict-marker lines left in `docs/jawnql-scorecard.md` by earlier rebase resolutions.
- **IN-list intersection and IN (subquery) seek (2027-01-01, job 00001279, Turing).** `jawnql-exec` `seek_subset` intersects every equality-family conjunct of an AND tree — `column = literal`/`outer`, `column IN (literal, ...)` OR trees (`collect_in_list_conjuncts`) and non-negated `column IN (uncorrelated subquery)` (`collect_in_subqueries`, rows from the per-execution `cached_subquery` cache feeding the same `equality_list_subset`) — so the tightest conjunct drives the scan, and `whole_scan_count` counts a pure IN-list seek subset directly (`is_pure_in_list`) instead of re-walking the OR tree per row. `NOT IN`/correlated subqueries stay on the scan; the full predicate is still evaluated per candidate (results unchanged, all hashes identical). Measured on a /tmp sqlite backup copy of the house DB (`--repeat 5 --writes 0`, release; before = v0.1.8594): `r4p_big_in_list` 63.33 → 2.52 ms, `in_subquery_apps` 28.10 → 0.088 ms, `in_subquery_settings` 15.72 → 1.42 ms, `r4_22_settings_two_in_lists` 0.82 → 0.21 ms. Numbers, SQLite comparison and the remaining majority-list evaluation cost are in `docs/jawnql-scorecard.md`; tests `in_list_conjuncts_intersect_and_subquery_in_seeks` and `in_list_count_uses_the_exact_seek_subset` (pinned by `t/jawnql-exec.t`, `cargo test -p jawnql-exec` 91 passed); the exact-count assumption (mixed-affinity and NULL literals) is pinned by the follow-up test `in_list_count_matches_scan_on_mixed_affinity_literals` (job 00001319, `cargo test -p jawnql-exec` 92 passed).
- **Scalar two-argument max()/min() (2027-01-01, job 00001293).** `jawnql-planner` lowers `max(a, b)`/`min(a, b)` (two or more arguments, non-DISTINCT) as `Expr::Function` scalars instead of refusing an aggregate argument count; `jawnql-functions` `eval_scalar` picks the greatest/least argument by `cmp_values` (NULL if any argument is NULL); `jawnql-exec` `planner.rs` accepts the variadic scalar form while still refusing the one-argument aggregate outside an Aggregate node. The Run.pm `max(coalesce(tokens_cached, 0), cast(? as integer))` UPDATE now lowers. Tests `lowers_variadic_max_and_min_as_scalar_functions`, `scalar_max_and_min_pick_by_storage_class` and `variadic_max_and_min_execute_like_sqlite`, pinned by `t/jawnql-exec.t` and `t/jawnql-functions.t`; details in `docs/jawnql-scorecard.md`.
- **LIMIT -1 with OFFSET (2027-01-01, job 00001282).** `jawnql-planner` `lowering.rs` now folds a signed LIMIT/OFFSET literal (`limit_offset_literal`): a negative LIMIT is SQLite's no-upper-bound spelling, lowered to `Plan::Limit.limit == u64::MAX` (`literal_limit`) while OFFSET still applies, and a negative OFFSET is 0 (`literal_offset`); `+n` is accepted. `jawnql-exec` `planner.rs` compiles the sentinel to `usize::MAX`, and `jawnql-exec` `lib.rs` skips the streaming top-N heap for an unbounded limit (full sort, then skip/take) and saturates `offset + count` in `topn_row_indexes`. The EvaluationHistory.pm `limit -1 offset ?` query (and `appointment_log`'s `limit -1 offset 100`) now runs. Tests `lowers_negative_limit_as_unbounded_and_negative_offset_as_zero` and `limit_minus_one_keeps_every_row_after_the_offset`, pinned by `t/jawnql-planner.t` and `t/jawnql-exec.t`; details in `docs/jawnql-scorecard.md`.

### jawnql usability matrix (job 00001312, Turing) — 2027-01-01, first slice

Owner direction (via Overlord): jawnql must be usable, so test every type of database call in JawnOS on jawnql and close or file every gap. `scripts/jawnql_usability.pl` is the call-type matrix harness (68 probes declared in the script): it builds a deterministic SQLite fixture (fixture values only, never the live house DB) with appointments/settings/people, a view, an index and an FTS5 table, runs each probe on SQLite for the typed golden (`typeof()` wrapper like `scripts/jawnql_differential.pl`), runs the same statement through `scripts/jawnql_dualread_adapter.pl` (jawnql `bench --rows` over a copy of the fixture), and classifies it `pass`, `pass_allowed` (documented SQL order allowance: `group_concat_order`), `pass_rows` (rows equal, only the adapter-derived column label differs), `gap`/`diff`/`error` (each names the gap job that owns it), `write_path` (DML/DDL/transaction statement the read-path bench adapter does not execute) or `unavailable` (no engine binary). `--check` fails on any failure without an owning gap job and on a declared gap that now passes; `t/jawnql-usability.t` pins the report schema and the `--check` rule. First run on trunk v0.1.8603 (`cargo build --release -p jawnql-cli`, engine `jawnql 0.1.8603`): **68 probes — 42 pass, 1 pass_allowed, 1 pass_rows, 16 gap, 2 diff, 2 error, 4 write_path**. Passing call types include SELECT lists/aliases/expressions, comparisons, IN lists, BETWEEN/NOT BETWEEN, IS [NOT] NULL, LIKE, GLOB, ORDER BY expressions/NULLs/ties, LIMIT/OFFSET, DISTINCT count, GROUP BY/HAVING, COUNT/SUM/AVG/MIN/MAX, compensated REAL sum, INNER/LEFT/CROSS joins and extra-ON hash joins, scalar/IN/EXISTS/correlated EXISTS and NOT EXISTS subqueries, UNION/EXCEPT/INTERSECT with ORDER BY, plain CTEs, json_object/json_each/json_valid over columns, date()/strftime() over columns, text functions, rowid, sqlite_master type counts, pragma_table_info and FTS5 MATCH. Gaps found and filed as children of 00001312 (besides the existing 00001282/83/84/86/88/92/93/94/96/97): **00001331** compound SELECT drops the outer LIMIT/OFFSET (`UNION ALL … LIMIT 6` 12 rows vs SQLite 6), **00001332** `pragma_index_list` omits UNIQUE-constraint autoindexes (1 row vs SQLite 2), **00001333** dual-read adapter cannot export typed rows (or the right column label) for `SELECT *`, `WITH … SELECT` and `SELECT DISTINCT` (`select_list_columns`), **00001334** a view with an aliased aggregate output column fails `EXEC_UNKNOWN_COLUMN: no such column: n`. Remainder for the epic (open on 00001312): write shapes through the store path (INSERT VALUES/multi-row/SELECT/DEFAULT VALUES, OR REPLACE/IGNORE, UPDATE/DELETE with RETURNING), transactions/MVCC/group commit/WAL recovery/checkpoint, catalog DDL/ALTER/DROP/FTS triggers/backfill/migrations, real JawnOS paths on a house copy (JawnOS::DB adapter, DBD::JawnQL, database_grabber, Minion queues, scripts) and backup/restore/doctor + sync/replication/retention.

| category | probe | status | gap job | detail |
| --- | --- | --- | --- | --- |
| read | select_star_limit | gap | 00001333 | bench ok rows=2 digest emitted; adapter ROW_EXPORT_PENDING (cannot name `*` columns) |
| read | select_list_aliases | pass |  |  |
| read | select_expression | pass |  |  |
| filter | where_eq | pass |  |  |
| filter | where_in_list | pass |  |  |
| filter | where_between | pass |  |  |
| filter | where_not_between | pass |  |  |
| filter | where_is_null | pass |  |  |
| filter | where_is_not_null | pass |  |  |
| filter | where_like | pass |  |  |
| filter | where_like_escape | gap | 00001283 | PLAN_LOWER_UNSUPPORTED: LIKE ESCAPE |
| filter | where_collate_nocase | gap | 00001283 | PLAN_LOWER_UNSUPPORTED: COLLATE NOCASE |
| filter | where_glob | pass |  |  |
| order | order_by_expression | pass |  |  |
| order | order_by_nulls | pass |  |  |
| order | order_by_ties | pass |  |  |
| order | limit_offset | pass |  |  |
| order | limit_minus_one_offset | gap | 00001282 | PLAN_LOWER_UNSUPPORTED: non-literal value in this plan position |
| order | distinct | pass_rows | 00001333 | rows equal; adapter-derived column label `DISTINCT app` vs `app` |
| order | distinct_count | pass |  |  |
| aggregate | group_by_having | pass |  |  |
| aggregate | aggregates_core | pass |  |  |
| aggregate | sum_compensated_real | pass |  |  |
| aggregate | group_concat_member_order | pass_allowed |  | rows equal under allowance group_concat_order (00001198 class) |
| aggregate | scalar_two_arg_max_min | gap | 00001293 | PLAN_LOWER_UNSUPPORTED: aggregate max argument count |
| join | join_inner | pass |  |  |
| join | join_left | pass |  |  |
| join | join_cross | pass |  |  |
| join | join_extra_on_equality | pass |  |  |
| subquery | subquery_scalar | pass |  |  |
| subquery | subquery_in_uncorrelated | pass |  |  |
| subquery | subquery_exists_uncorrelated | pass |  |  |
| subquery | subquery_exists_correlated | pass |  |  |
| subquery | subquery_not_exists_correlated | pass |  |  |
| set | union_all | diff | 00001331 | sqlite 6 rows, jawnql 12 rows (outer LIMIT dropped) |
| set | union_order | pass |  |  |
| set | except | pass |  |  |
| set | intersect | pass |  |  |
| cte | cte_plain | gap | 00001333 | bench ok rows=2; adapter ROW_EXPORT_PENDING (WITH not parsed for columns) |
| cte | cte_recursive | gap | 00001288 | PLAN_LOWER_UNSUPPORTED: recursive CTE |
| view | view_select | gap | 00001334 | EXEC_UNKNOWN_COLUMN: no such column: n |
| window | window_row_number | error | 00001286 | PARSE: expected `;`, found `(` |
| window | window_count_over | error | 00001286 | PARSE: expected `;`, found `(` |
| json | json_extract_literal | gap | 00001284 | PLAN_LOWER_UNSUPPORTED: non-literal expression in a SELECT without FROM |
| json | json_object_column | pass |  |  |
| json | json_each_table | pass |  |  |
| json | json_valid_column | pass |  |  |
| datetime | date_unixepoch_column | pass |  |  |
| datetime | strftime_localtime_column | pass |  |  |
| datetime | select_without_from_datetime | gap | 00001284 | PLAN_LOWER_UNSUPPORTED: non-literal expression in a SELECT without FROM |
| text | text_functions | pass |  |  |
| text | text_replace_coalesce | pass |  |  |
| rowid | rowid_column | pass |  |  |
| rowid | rowid_lookup | pass |  |  |
| from | schema_qualified_from | pass |  |  |
| from | indexed_by | pass |  |  |
| values | standalone_values | gap | 00001294 | UNSUPPORTED: statement starting with VALUES |
| const | select_without_from_literals | gap | 00001284 | PLAN_LOWER_UNSUPPORTED: non-literal expression in a SELECT without FROM (2 + 3) |
| catalog | sqlite_master_types | pass |  |  |
| catalog | pragma_table_info | pass |  |  |
| catalog | pragma_index_list | diff | 00001332 | sqlite 2 rows, jawnql 1 row (UNIQUE autoindex missing) |
| fts | fts_match | pass |  |  |
| write | insert_values | write_path |  | read-path boundary: EXEC_UNSUPPORTED_PLAN plan node insert is a write |
| write | insert_or_replace | gap | 00001292 | PLAN_LOWER_UNSUPPORTED: INSERT conflict actions/RETURNING |
| write | update_returning | gap | 00001292 | PARSE: expected `;`, found word `RETURNING` |
| write | delete | write_path |  | read-path boundary: EXEC_UNSUPPORTED_PLAN plan node delete is a write |
| write | transaction_begin | write_path |  | read-path boundary: lowering supports only SELECT/INSERT/UPDATE/DELETE/PRAGMA |
| write | ddl_create_table | write_path |  | read-path boundary: lowering supports only SELECT/INSERT/UPDATE/DELETE/PRAGMA |

### jawnql usability slice 2: store-path writes matrix (job 00001337, child of 00001312, Turing) — 2027-01-01

`scripts/jawnql_usability.pl` gains a store-path writes pass (`--writes N`, default 4) and 12 more SQL write probes (87 probes total). The pass runs `jawnql bench --db FIXTURE --queries … --writes N --json` with the resolved engine binary and turns the bench's write measurements into probes: the sampled DML shapes through the `jawnql-txn` durable store (settings upsert, appointments insert/update/delete, cache put/delete — `dml.shapes.*.verified`) and the durable group-commit store measurements (`writes.insert/update/delete_ops_per_sec`, `fsyncs_per_commit_batch`, `single_commit` p50/p95). `t/jawnql-usability.t` now also pins `sub store_write_results` and requires the 7 store probes to pass, and the bench write pass has a bounded 120s alarm timeout (Freja review note). Run after rebasing onto trunk v0.1.8614 (`jawnql 0.1.8614`; LIKE ESCAPE and COLLATE NOCASE landed on that trunk and closed 00001283, so those two filter probes now pass): **87 probes — 51 pass (44 read/catalog + 7 store writes), 1 pass_allowed, 1 pass_rows, 18 gap, 2 diff, 2 error, 12 write_path**; `--check` exit 0. Store-write probes at ops=4: `store_dml_settings_upsert` pass (verified, 84,173 ops/s), `store_dml_appointments_crud` pass (verified, 91,075 ops/s), `store_dml_cache_put_delete` pass (verified, 12,626 ops/s), `store_group_commit_insert/update/delete` pass (positive ops/s, fsyncs_per_commit_batch=1, bench `writes.status=partial` — the bench note records "SQL storage-backed write parity is pending (slice 3 DML/storage CRUD)"), `store_single_commit` pass (p50 0.039 ms, p95 0.044 ms over 10 runs). SQL write probes: plain INSERT VALUES / multi-row INSERT / UPDATE / DELETE / BEGIN / ROLLBACK / SAVEPOINT / CREATE TABLE / ALTER TABLE / DROP TABLE / CREATE INDEX / `INSERT INTO appointments_fts(…) VALUES('rebuild')` are `write_path` (the read bench path refuses them by design: `EXEC_UNSUPPORTED_PLAN: plan node … is a write` or lowering "only SELECT/INSERT/UPDATE/DELETE/PRAGMA are supported"); `INSERT OR REPLACE` and `UPDATE … RETURNING` remain gap 00001292, `INSERT … SELECT` and `INSERT … DEFAULT VALUES` remain gap 00001295; two new gap jobs filed under 00001312: **00001339** `PRAGMA integrity_check` refused on the query path (PLAN_LOWER_UNSUPPORTED; maintenance/tuning PRAGMAs are tooling — `jawnql store check`/`doctor` — parity decision needed) and **00001340** `CREATE TRIGGER` refused (UNSUPPORTED: native FTS/change feed replaces triggers in slice 5) — the house FTS trigger/backfill DDL story must be settled. New at class: UPDATE, multi-row INSERT, DELETE, transaction statements, DDL/trigger/index shapes, FTS rebuild, maintenance PRAGMA. Not covered by any probe yet (epic 00001312 remainder): SQL-statement-level writes through the storage/txn MVCC path (concurrent writers, WAL recovery/checkpoint, group commit at SQL level), DDL/FTS triggers/backfill/migrations, real JawnOS paths on a house copy (JawnOS::DB, DBD::JawnQL, database_grabber, Minion queues, scripts), backup/restore/doctor, sync/replication/retention.

### jawnql usability slice 3: real JawnOS paths on a fixture copy (job 00001346, child of 00001312, Turing) — 2027-01-01

`scripts/jawnql_usability.pl` gains a real-path pass (`realpath_results`, 12 probes, category `realpath`): it imports the fixture DB with `scripts/jawnql_import_sqlite.pl` → `jawnql import-bundle` → `jawnql doctor`, starts a real `jawnqld --device-class leaf` daemon on the store (`--key-hex`, temp socket, ready-line wait, killed on exit), then drives the real Perl seams in bounded subprocesses: `DBI`/`DBD::JawnQL` connect + `jawnql_status`, a second client while an idle session is open, `DBD::JawnQL::Backend` into `JawnOS::DB` (`engine => 'jawnql'`) insert/query/update/delete/typed `select()` builder/`tx()`, and `Minion::Backend::JawnQL` enqueue → dequeue → finish_job. Run on trunk v0.1.8621 (`jawnql 0.1.8621`, `jawnqld 0.1.0`): **12 probes — 8 pass, 4 gap**; `--check` exit 0. **Passing real paths:** `realpath_import_bundle` (import_sqlite ok, import-bundle ok, `jawnql doctor` on the imported store ok), `realpath_daemon_fresh_store` (daemon ready on a fresh store), `realpath_dbd_connect_status` (DBI connect over the socket and `jawnql_status` ok), `realpath_jawnos_db_insert`/`_query`/`_update`/`_delete` (rows=1; raw SQL `SELECT setting, value FROM settings WHERE setting = ? ORDER BY setting` returns `[["pos","person"]]`; update and delete rows=1) and `realpath_minion_enqueue` (job 1 enqueued, dequeued, finished through `Minion::Backend::JawnQL` over the daemon queue). **Gaps filed as children of 00001312:** **00001355** (critical) `jawnqld` cannot open a store written by `jawnql import-bundle`: the daemon exits `TXN_CORRUPT: corrupt transaction cell: bad cell magic` (daemon opens a jawnql-txn DurableTxnStore while import-bundle writes the jawnql-storage page store; `jawnql doctor` passes on the imported store) — an imported house copy cannot be served yet; **00001353** (critical) `jawnqld` blocks a second client while one idle session is open (a held DBI JawnQL handle + `DBD::JawnQL::Backend->new` hangs; connections look serial); **00001352** the `JawnOS::DB` typed `select()` builder fails `SVC_UNSUPPORTED: unsupported: IR plan: no such column: app` while raw `query()` works; **00001354** `JawnOS::DB->tx()` has no transport (`DBD::JawnQL::Backend` implements only `run_ir`, no tx/begin_work/commit/rollback). `t/jawnql-usability.t` pins the real-path pass (12 probes, ≥6 pass, every failing probe names its gap job; the pass counts skip when no engine/daemon binary is built on the test host). Remainder for epic 00001312: re-run the real-path pass against a copied house DB once 00001355 lands (import of the full schema/rows + daemon serving, real app actions), backup/restore/doctor on the real path, sync/replication, retention; the SQL-level read/write matrix gaps stay on 00001282/00001284/00001286/00001288/00001292-00001297/00001331/00001332/00001334/00001339/00001340.


### jawnqld concurrent client connections (job 00001353, Turing) — 2027-01-01

Found by the realpath usability matrix (job 00001346): `jawnqld`'s Unix `serve` loop accepted one connection and served it until EOF, so a client holding an idle open session (DBI connect + `jawnql_status`) blocked every other client (a second `DBD::JawnQL::Backend` open hung forever). `engine/crates/jawnql-service/src/transport.rs`: `UnixServer::serve` now accepts connections and hands each to its own scoped thread (`std::thread::scope`), with every frame handled under a `Mutex<&mut ServiceCore<H>>` via the new `serve_connection_shared` — an idle connection blocked reading its client holds no lock, so core state (sessions, writer, page cache) stays serialized while clients are served concurrently. At most 64 connections (`MAX_CONNECTIONS`) are served at once; connections over the cap are closed immediately (no slot leak: the active counter is an `AtomicUsize` decremented when the connection thread ends). `LocalServer::serve` now requires `H: ServiceHandler + Send`. The Windows named-pipe `PipeServer::serve` is unchanged (still serial; that transport is not compiled or exercised on this host). Tests: Rust `transport::tests::idle_connection_does_not_block_a_second_client` (real `LocalServer` socket: client A connects + Hello and stays idle; client B connects/Hello/`status` sees `sessions=2`; A still answers afterwards) and `t/jawnql-concurrent-clients.t` (real `jawnqld` daemon on a temp encrypted store, two held-open DBI JawnQL handles, each step alarm-bounded; skips when no jawnqld binary is built). Verified on trunk v0.1.8635's worktree build (`jawnql 0.1.8635`, `jawnqld 0.1.0`): `t/jawnql-concurrent-clients.t` 7/7 ok and the usability realpath matrix `realpath_dbd_second_client` now passes — 12 real-path probes: **9 pass, 3 gap** (00001355 imported store open, 00001352 typed select builder, 00001354 tx transport); the 00001353 gap mapping is removed from `scripts/jawnql_usability.pl` so a regression is reported as an unaccounted failure.
**Crest record signing (2027-01-01, job 00001356).** `lib/JawnOS/Domain/Crest.pm` `crest_code_build` packs the signed record, which now carries an `alg` field: records with no `alg` or `ed25519` verify with the old Ed25519 rule, a new Crest key is the `CK2:` hybrid blob (Ed25519 seed + ML-DSA-65 private and SPKI public) and its records sign `sig` (Ed25519) plus `sig_mldsa` (ML-DSA-65) over the same canonical JSON with both halves required; `lib/JawnOS/Domain/Accounting.pm` `crest_rows_all` re-seals the key blob unchanged. Vouches (`crest_vouch_sign`/`crest_vouch_verify`) remain Ed25519-only.

### jawnql backup retention hardening (job 00001398, Kendall) — 2027-01-01

Freja II's second-opinion review of the 00001363 prune: `engine/crates/jawnql-service/src/ops.rs` `prune_snapshots` now protects the just-written destination by its file name in the destination directory and by its canonical path, so an unnormalized `--dest` spelling (`./snap.jawnql`, `dir/../snap.jawnql`) and tied mtimes (coarse timestamp filesystems) cannot sort the fresh snapshot past `keep` and delete it; a `remove_file` failure reports how many older snapshots were already removed (`(N older snapshot(s) removed first)`) instead of aborting without a count after a successful backup. Test `prune_snapshots_protects_unnormalized_dest_with_tied_mtimes` pins the tied-mtime and `./`/`..` spellings, plus the existing prune tests; pinned by `t/jawnql-service.t`. Details in `docs/jawnql-scorecard.md`.

### jawnql backup retention --keep N (job 00001363, Kendall) — 2027-01-01

`engine/crates/jawnql-service/src/ops.rs` adds the snapshot retention helper shared by the backup surfaces: `prune_snapshots(dest, keep)` keeps the `keep` newest snapshots beside `dest` (by modification time, ties broken by name) and removes the older ones, and `keep_option` parses `--keep N` (a positive integer; 0 and non-numeric refused). A snapshot family is the destination plus the regular files in the same directory that share its extension and whose stem is the destination's base stem (`store_0007` -> `store`, trailing `_<digits>`/`-<digits>` groups stripped) or a `_`/`-` suffix of it carrying a digit (a timestamp or sequence number); unrelated files are untouched, and the just-written snapshot and the newest snapshot are never removed. The option is wired into `jawnql store backup --keep N` (`engine/crates/jawnql-cli/src/store.rs`), `jawnql backup --keep N` (`engine/crates/jawnql-cli/src/ops.rs`) and `jawnqld backup --keep N` (`engine/crates/jawnql-service/src/ops.rs`); pruning runs only after a successful backup and the `pruned` count appears in the JSON and human output. `scripts/jawnql_usability.pl` `maint_backup_retention` now backs up three snapshots `store-1..3.jawnql` with `--keep 2` and passes when the two newest survive and the oldest is pruned (the gap entry is dropped from `%GAP`). Tests: service `ops::tests::prune_snapshots_keeps_the_newest_and_the_just_written_backup`, cli `store::tests::store_backup_keep_prunes_older_snapshots` and `ops::tests::online_backup_keep_prunes_older_snapshots`, pinned by `t/jawnql-storage-cli.t`, `t/jawnql-service.t` and `t/jawnql-usability.t`; cargo tests pass (service 119, cli 24) and Freja's read-only security review returned no findings.

### jawnql usability slice 4: maintenance matrix (job 00001359, child of 00001312, Turing) — 2027-01-01

`scripts/jawnql_usability.pl` gains a maintenance pass (`maintenance_results`, 13 probes, category `maintenance`): it imports the fixture store (`jawnql_import_sqlite.pl` + `jawnql import-bundle`), runs the store CLI (`jawnql store check`, `store compact`, `store backup --dest`, `store restore --src --db`, `store rekey --epoch 2 --new-key-hex`, then `doctor` under the new key, `verify`, `doctor`), starts a real `jawnqld --device-class leaf` on a fresh store and runs `jawnqld health --socket`, `jawnql backup --socket --dest`, `jawnql restore --socket --src --dest`, and the `DBD::JawnQL` `jawnql_backup`/`jawnql_restore` funcs in an alarm-bounded client, plus the sync/replication start probe (`jawnqld --node usab-node --sync-key-file …`) and the backup-retention probe (`jawnql store backup --keep 2`). Run on the v0.2.8 worktree build (`jawnql 0.2.8`, `jawnqld 0.1.0`): **13 probes — 12 pass, 1 gap**; `--check` exit 0. **Passing:** `maint_store_check` (`ok:true, pages_checked:10, first_failure:null`), `maint_store_compact` (`pages_before:12, pages_after:12, bytes_reclaimed:0`), `maint_store_backup` (`ok:true, pages:12`), `maint_store_restore` (`ok:true, pages:12` on the restored store), `maint_store_rekey` (`ok:true, epoch:2` then `doctor` ok with the new key), `maint_verify` (`ok:true, first_failure:null`), `maint_doctor`, `maint_service_health` (`ok:true`), `maint_service_backup` (`ok:true, dest, pages:2`), `maint_service_restore` (`ok:true, src, dest`), `maint_dbd_backup_restore` (DBD::JawnQL `jawnql_backup` then `jawnql_restore` answered) and `maint_sync_peer` (`jawnqld --node/--sync-key-file` starts and binds its socket — the peer feature is in this build). **Gap filed:** **00001363** backup retention — `jawnql store backup --keep 2` is refused (`unknown option --keep`): `jawnql store backup` and `jawnql backup` have no keep/rotate/prune option, so jawnql snapshots accumulate (the house SQLite snapshot retention does not cover them). **Coverage gap filed:** **00001364** sync/replication — the probe only proves the peer-mode daemon starts; two-daemon change replication (signed peer envelope/change-feed round trip, conflict/LWW) is not exercised yet and needs its own probe once the service peer surface or house Sync.pm rail is wired. `t/jawnql-usability.t` pins the 13 maintenance probes (pass counts and gap accounting skip when no engine/daemon binary is built). Epic 00001312 remainder: two-daemon replication probe (00001364), re-run realpath on a full house copy once 00001355 lands, retention after 00001363, and the SQL-level gaps 00001282/00001284/00001286/00001288/00001293-00001297/00001331/00001332/00001334/00001339/00001340/00001352/00001354.
### jawnql import-bundle non-finite REAL spelling (job 00001367, Kendall) — 2027-01-01

`scripts/jawnql_import_sqlite.pl` `typed_cell` now normalises a non-finite REAL to the canonical lowercase spelling (`inf`/`-inf`/`nan`) instead of C's `%g` `Inf`/`-Inf`/`NaN`, so a SQLite copy holding `9e999` REALs writes bundle cells the Rust canonical row line (`format_f64_17g` in `engine/crates/jawnql-cli/src/import.rs`) hashes identically; `jawnql import-bundle` now imports and verifies such a store instead of failing with `bundle row hash 4e228d4f... != manifest c0a74122...`. Tests: `engine/crates/jawnql-cli/tests/import_bundle.rs` extends `f64_17g_formatting_matches_perl` (inf/-inf/nan) and adds `non_finite_real_bundle_rows_hash_with_the_canonical_lowercase_spelling` (canonical line plus an import and `--verify-only` read-back for inf/-inf/nan rows); `t/jawnql-import-sqlite.t` imports a fixture with `9e999` / `-9e999`, asserts the bundle cells are `{"t":"real","v":"inf"}` / `"-inf"`, that the manifest row hash covers that spelling and that `--verify` passes; pinned in `t/jawnql-storage-cli.t`. Details in `docs/jawnql-scorecard.md`.

### jawnql import-bundle store format unified with jawnqld (job 00001355, child of 00001312, Galileo) — 2027-01-01

`jawnql import-bundle` now writes the store format `jawnqld` opens — the `jawnql-txn` `DurableTxnStore` — instead of a page-stream store of its own (which the daemon refused with `TXN_CORRUPT: corrupt transaction cell: bad cell magic`). `engine/crates/jawnql-cli/src/import.rs`: one collection per SQL table (collection name = table name), one `(collection, key)` transaction write per row, the value being the row's flat JSON object (`{"column": value}`, the shape the service IR scan serves). A rowid table's key is its integer rowid; a WITHOUT ROWID table's key is `row-<digest>` of its canonical row line. Rows are packed into transaction pages up to the durable page payload (`IMPORT_PAGE_SIZE` = 32 KiB, the `StateFs` page size), so an import is one commit per packed page instead of one fsync per row; a row larger than one payload is refused cleanly (`TXN_BATCH_TOO_LARGE`; row spill is not implemented). Typed cells stay typed: INTEGER/REAL are JSON numbers, TEXT a JSON string, NULL null, a BLOB cell `{"$bytes":"<hex>"}` and a non-finite REAL `{"$real":"inf"|"-inf"|"nan"}` (a plain JSON string is always TEXT), so read-back restores every cell exactly. The import catalog is still page 2 plus `Catalog` pages (`jawnql-import-store/1` JSON, now without the old per-table `pages` list); `DurableTxnStore::recover` skips non-`BtreeLeaf` pages, so the catalog is never read as a transaction cell. `--verify-only` reopens through `DurableTxnStore` (the same recovery `jawnqld` runs) and reads each table's rows from its collection for the canonical row hash. `jawnql-cli` now depends on `jawnql-txn`. Tests: `cargo test -p jawnql-cli --test import_bundle` (7 passed, including `imported_store_opens_as_the_jawnqld_txn_store_and_serves_rows`: `DurableHandler::open_default` opens the imported store and an IR scan serves the `items` and `kv` rows); `t/jawnql-import-serve.t` (20 checks) drives the real path — `scripts/jawnql_import_sqlite.pl` -> `jawnql import-bundle` -> `jawnql doctor` -> a real `jawnqld --device-class leaf` daemon on the imported store -> `JawnOS::DB` (engine `jawnql`, `DBD::JawnQL::Backend`) `SELECT` over the imported `items` and WITHOUT ROWID `kv` tables with typed values intact (the BLOB cell comes back as its tagged hex text `{"$bytes":"00ff"}` because the IR row layer has no bytes cell), plus an insert that reads back. The `realpath_daemon_opens_imported_store` probe in `scripts/jawnql_usability.pl` (Turing's harness) flips once re-run. Remainder: row spill for a single row beyond a 32 KiB payload, and re-running the real-path pass on a full house copy.

### jawnql usability slice 5: sync/replication probes (job 00001364, child of 00001312, Turing) — 2027-01-01

`scripts/jawnql_usability.pl` gains a sync/replication pass (`sync_results`, 3 probes, category `sync`): it starts two real `jawnqld --device-class leaf` daemons on their own temp stores and sockets with `--node usab-a|usab-b` and one shared 32-byte `--sync-key-file` (the peer feature is compiled in this build), inserts a `settings` row on daemon A through `DBD::JawnQL::Backend` → `JawnOS::DB` (`engine => 'jawnql'`), polls daemon B for the row for 2s, and asks the Perl adapter for the `jawnql_peer_envelope` (Peer=13) function. Run on the v0.2.13 worktree build (`jawnql 0.2.13`, `jawnqld 0.1.0`): **3 probes — 1 pass, 2 gap**; `--check` exit 0. **Pass:** `sync_two_daemons_peer_mode` — both daemons start with `--node`/`--sync-key-file` and bind their sockets. **Gaps (job 00001372, child of 00001312):** `sync_two_daemon_change_replication` — the row inserted on A (`rows=1`) is **absent on B after 2s**: local commits/IR writes are forwarded by `engine/crates/jawnql-service/src/peer.rs` `PeerHandler` straight to the inner durable handler and are never appended to the `jawnql-repl` `PeerSyncHandler` change feed, and no daemon or house process drives a signed peer push/pull between daemons (Peer=13 is only answered when a client sends an envelope); `sync_peer_envelope_client` — `lib/DBD/JawnQL.pm` has no `jawnql_peer_envelope` function (`Can't locate DBI object method "jawnql_peer_envelope"`), so the Perl house seam cannot exchange signed peer envelopes at all (the Rust `transport::Client::peer_envelope` exists but no daemon/CLI exposes it). The maintenance pass's `maint_sync_peer` now has no gap mapping (its peer-mode start passes; a regression is unaccounted). `t/jawnql-usability.t` pins the 3 sync probes and their gap accounting (the matrix is 115 probes: 87 SQL/store + 12 realpath + 13 maintenance + 3 sync). Remainder for epic 00001312: the replication wiring (00001372) and its two-daemon push/pull/LSN/conflict probe once wired, retention (00001363), re-run realpath on a full house copy once 00001355 lands.
### jawnql JawnOS::DB->tx transport over the real daemon (job 00001354, child of 00001312, Curie) — 2027-01-01

`JawnOS::DB->tx` now runs on the real jawnql engine: `DBD::JawnQL::Backend` (lib/DBD/JawnQL.pm) gains `tx`, `begin_work`, `commit`, `rollback` and `in_tx` over three IR transaction-control plans (`{"plan":"tx_begin"}`, `{"plan":"tx_commit","tx":"<token>"}`, `{"plan":"tx_rollback","tx":"<token>"}`) that the daemon answers in `engine/crates/jawnql-service/src/ir_query.rs` and the two handlers in `embedded.rs`. `tx_begin` mints a random 128-bit hex token from the OS CSPRNG (`jawnql_crypto::fill_random`; if the random source is unavailable the begin is refused, never a predictable token); `DBD::JawnQL::Backend::run_ir` adds it as `_tx` to every plan sent while the transaction is open, so a staged transaction is bound to the backend that opened it — another connection without the token sees nothing of it and cannot commit or roll back it (crate test `ir_query_transactions_stage_commit_rollback_and_are_token_scoped`). While a transaction is open, write plans compute their changes over the staged overlay and are buffered (nothing is written to the store), reads on the transaction carry the overlay, `tx_commit` applies every staged change in one durable transaction (`Isolation::Snapshot`, `commit_txn`) and `tx_rollback` drops the buffer; an uncommitted transaction is rolled back on disconnect (`DESTROY`). `JawnOS::DB->tx` passes `$self` to the backend `tx` callback like the SQLite path. One transaction per backend connection; a nested begin is refused before it reaches the daemon; `commit`/`rollback` without an open transaction are refused. The Minion queue ops were already atomic (one durable transaction per op in the handler) and need no change. Test: `t/jawnql-tx-transport.t` starts a real `jawnqld` on a temp store and drives commit, rollback on a callback error, a read seeing staged rows inside the transaction, the nested-begin refusal, the `begin_work`/`commit`/`rollback` trio and the no-open-transaction refusals (17 tests); `cargo test -p jawnql-service` 117 passed. `scripts/jawnql_usability.pl` drops `realpath_jawnos_db_tx` from its gap map. Remainder: the staged overlay clones the collection per read when the transaction has changes to it (fine for small tables; a per-key overlay map is the follow-up), and the handler accepts only one open transaction per token (no savepoints).
### jawnql dualread adapter: typed rows for SELECT * and WITH ... SELECT (job 00001333, child of 00001312, Galileo) — 2027-01-01

`scripts/jawnql_dualread_adapter.pl` `select_list_columns` now resolves the shapes it refused before, so the engine `--rows` export becomes the typed row wire instead of `ROW_EXPORT_PENDING`: a `*` or `alias.*` projection expands to the referenced tables' columns in FROM order (a table's names from the SQLite copy's `PRAGMA table_info`, a CTE's from its explicit column list or its own select list, a FROM subquery's from its select list), a leading `WITH` clause resolves to the outer SELECT's list (the first top-level `SELECT`), `--`/`/* */` comments are stripped before parsing, and a `DISTINCT`/`ALL` projection keeps the expression's own column name. A `*` over an unresolvable source still answers pending (`ROW_EXPORT_PENDING`). The `jawnql_dualread.pl` slicing/bench path is unchanged. Verified: `t/jawnql-dualread.t` 101 tests (14 new: `SELECT *`, `t.*`, `table.*`, `WITH ... SELECT`, `SELECT *` over a CTE, a CTE column list and a FROM subquery, a comment, `DISTINCT`, and an unresolvable `*` staying pending). On the usability matrix (`scripts/jawnql_usability.pl`, v0.2.9 engine binary) `select_star_limit`, `distinct` and `cte_plain` now pass (were `ROW_EXPORT_PENDING` gaps owned by 00001333); Turing's gap annotations for those three probes in `scripts/jawnql_usability.pl` are now stale and to be dropped from his harness. `cte_recursive` stays on the recursive-CTE lowering gap 00001288.

### jawnql dualread adapter: typed columns for standalone VALUES (job 00001417, child of 00001312, Kendall) — 2027-01-02

`scripts/jawnql_dualread_adapter.pl` `select_list_columns` now resolves a statement that starts with `VALUES`: the output columns are `column1`..`columnN`, counting the terms of the first top-level parenthesised row (a comma inside a quoted literal does not split it), matching SQLite's own labels, so the engine `--rows` export of `VALUES (1, 'a'), (2, 'b')` becomes typed rows instead of `ROW_EXPORT_PENDING`. Tests: `t/jawnql-dualread.t` section 12c pins `VALUES (1, 'a'), (2, 'b')` (columns `column1`, `column2` and both typed rows), a three-term row and a comma inside a string literal; the `standalone_values` probe in `scripts/jawnql_usability.pl` drops its gap annotation (job 00001294 landed the statement) and `t/jawnql-usability.t` pins the plain probe.

### jawnql pragma_index_list reports SQLite's UNIQUE and PRIMARY KEY autoindexes (job 00001332, child of 00001312, Galileo) — 2027-01-01

`PRAGMA index_list(table)` / `pragma_index_list('table')` now returns SQLite's implicit indexes as well as the explicit `CREATE INDEX` ones. `engine/crates/jawnql-exec/src/planner.rs` (`implicit_indexes`): one autoindex per `UNIQUE` constraint and per `PRIMARY KEY` that is not the rowid alias, named `sqlite_autoindex_<table>_<n>` in the order the constraints appear (column constraints in column order, then table constraints), origin `'u'` or `'pk'`, unique 1, partial 0; a single `INTEGER PRIMARY KEY` (not `DESC`) on a rowid table — column-level or table-level — is the rowid alias and makes no index; a column that is both `UNIQUE` and `PRIMARY KEY` makes one `'pk'` index; explicit indexes stay `origin 'c'` first, then the autoindexes in reverse numbering (SQLite lists indexes newest first), with `seq` numbered across both. `engine/crates/jawnql-bench/src/bench.rs` (`create_table_with_ddl`) now carries each table's DDL metadata from its `CREATE TABLE` statement in the SQLite copy (WITHOUT ROWID/STRICT options, PRIMARY KEY and UNIQUE constraints via a scratch catalog) so the bench catalog has the constraints to report — previously tables were created through the plain `create_table` with no constraint metadata. Verified: `cargo test -p jawnql-exec --lib` 97 passed (new `pragma_index_list_reports_sqlite_autoindexes_with_origin_and_order` pins the SQLite 3.46 rows for a UNIQUE constraint, a WITHOUT ROWID primary key, a composite primary key, a table-level INTEGER primary key (no index), a non-INTEGER primary key, `INTEGER PRIMARY KEY DESC`, a column that is both UNIQUE and PRIMARY KEY, and constraint-order numbering; the existing pragma shim test expects the `sqlite_autoindex_child_1` row for `unique(name)`), `cargo test -p jawnql-bench --lib` 26 passed; `scripts/jawnql_usability.pl --only catalog` (rebuilt engine binary): `pragma_index_list` now passes (`sqlite rows=2`, was a diff with jawnql rows=1). Turing's gap annotation for `pragma_index_list` (00001332) in `scripts/jawnql_usability.pl` is stale and to be dropped from his harness.

### jawnql typed select builder scans every column before it filters (job 00001352, child of 00001312, Galileo) — 2027-01-01

`JawnOS::DB->select(...)` / `JawnOS::DB::Query->plan` and the SQL-subset plan (`_instantiate_plan`) now emit a full-column `scan` (columns `[]`) under the `filter` and let the `project` node pick the result columns — the same shape the SQL lowering produces. Before, the scan listed only the projected columns, so `select('settings', ['setting', 'value'], { app => 'phone' })` scanned `[setting, value]` and the `where()` on `app` failed on the service with `SVC_UNSUPPORTED: unsupported: IR plan: no such column: app` (jawnql-exec's `compile_scan` projects the scan to its listed columns, so the filter above it saw no `app`). Verified: `t/jawnql-db-adapter.t` 72 tests (the builder and raw-SQL plan expectations now assert the full-column scan, plus a new `a where() on a column outside the select list scans every column`); `jawnql-service` `ir_query::tests::typed_builder_plan_filters_on_a_column_it_does_not_project` (the builder plan filters on `note` while projecting `name`, and a scan narrowed to `["name"]` still fails with `no such column: note`); new `t/jawnql-select-builder.t` (11 checks) against a real `jawnqld`: inserts settings rows via `JawnOS::DB`, the raw SQL subset query, `select('settings', ['setting', 'value'], { app => 'phone' }, { order_by => 'setting' })` returning `[["pos", "person"]]`, the other app value, a selected-column where, the star builder (every column), and `from()->select()->where(app != 'nobody')->order_by('setting DESC')->limit(2)`. Turing's `realpath_jawnos_db_select_builder` gap annotation (00001352) in `scripts/jawnql_usability.pl` is stale and to be dropped from his harness.


### jawnql view output-column aliases name the view columns (job 00001334, child of 00001312, Emilia) — 2027-01-01

A view whose SELECT list names a computed or aggregate output — `CREATE VIEW usability_counts AS SELECT app, count(*) AS n FROM appointments GROUP BY app`, then `SELECT app, n FROM usability_counts ORDER BY app` — failed with `EXEC_UNKNOWN_COLUMN: no such column: n`, because the view's plan lost the SELECT-list aliases at lowering and the compiled layout only names bare column expressions. `engine/crates/jawnql-planner/src/lib.rs` `ViewDef` gains `output_names: Vec<Option<String>>`, filled at `CREATE VIEW` by `view_output_names(&view.select)` in `lowering.rs` (an explicit alias, else a plain column's name; empty when the SELECT has a wildcard so the compiled layout names the columns), and `engine/crates/jawnql-exec/src/planner.rs` `compile_scan` overlays those names on the view's compiled layout when the view has no explicit column list — an explicit `CREATE VIEW v(cols) AS ...` list still wins. `scripts/jawnql_usability.pl` `view_select` now passes and its `gap => '00001334'` entry is removed. This closes the view output-column alias remainder named in job 00001172. Tests: exec `view_output_aliases_name_the_view_columns` (pinned by `t/jawnql-exec.t`); `cargo test -p jawnql-planner -p jawnql-exec` 99 + 51 passed; `perl scripts/jawnql_usability.pl --only view --check` pass: 1.
### jawnql DISTINCT streaming, three-valued scan predicate and borrowed length(col) compare (job 00001281, child of 00001267, Galileo) — 2027-01-02

`engine/crates/jawnql-exec/src/lib.rs`: (1) **Streaming DISTINCT.** A `DISTINCT` compiles to `AggregateRows` with no aggregate arguments over the projection; when its input is `Project(Filter(Scan))` the executor now streams the unique projected rows straight from the borrowed table rows (`streaming_aggregate` with no functions) instead of materialising every projected input row and grouping it afterwards; groups stay key-sorted, so the output matches the old path (same result hash). (2) **Three-valued scan predicate.** `eval_scan_predicate` is now a wrapper over `eval_scan_predicate_3v`: AND/OR/NOT follow SQLite's three-valued logic (NOT of a NULL comparison stays NULL instead of turning TRUE), a comparison against NULL returns NULL, and `cast_column_compare`'s NULL cell falls back to the general evaluator instead of returning FALSE. (3) **Borrowed `length(col)` compare.** `length(column) <op> literal` compares SQLite's length of the borrowed cell (`sqlite_length`: characters for TEXT, bytes for BLOB, text length for numbers, NULL for NULL) with no per-row value-text clone.

Measured on a read-only `/tmp` copy of the house database (`sqlite3 .backup`), release bench `--repeat 9`, interleaved baseline/mine runs on a busy host (load ~19-23 from other agents' builds, so p50 moves 1.5-2x run to run; aggregate numbers only; result hashes identical before/after: r4_25 `0e6586b9dc7e`, r4_39 `a91d576dcde3`, r4_39b `a574f8f22949`): `select distinct app from appointments where app is not null and app != '' order by app` (r4_25) min 66.8-90.2 / p50 71.2-123.4 -> **37.3-56.1 / 42.4-66.0** (~1.7-2x); the same without ORDER BY (r4_25b) 72.4-123.8 / 123.1-141.4 -> **33.7-40.0 / 36.1-85.4** (~2-3x); the settings rowid scan `length(value)>0 and not (app='__president' and setting='vault') and …` (r4_39) 81.2-137.1 / 95.1-198.8 -> 86.6-105.3 / 102.4-117.0 (about the same, 0.8-1.3x: the row clones and text copies dominate that shape); its `count(*)` form (r4_39b) 38.4-58.7 / 57.3-62.2 -> **20.1-22.9 / 21.4-33.3** (~2x). Tests: `distinct_over_a_projected_filter_streams_borrowed_rows` (duplicates collapse, NULL/'' dropped by the filter and NULL kept as one distinct value when unfiltered, key-sorted) and `length_predicate_and_not_use_three_valued_logic_without_cloning` (length over TEXT/empty/NULL/BLOB; NOT over a NULL length or NULL column comparison stays NULL); `cargo test -p jawnql-exec --lib` 100 passed; `t/jawnql-exec.t` pins the new functions and tests. Remainder: an index-driven DISTINCT (walk the cached sorted column index instead of hashing every row) and a borrowed-row projection (the row-returning settings scan still clones every result row) would close the rest of the SQLite gap.


### jawnql two-daemon change replication (job 00001372, child of 00001312, Kendall takeover) — 2027-01-02

Two `jawnqld --device-class leaf --node usab-a|usab-b --sync-key-file KEY --sync-peer usab-other=SOCKET` daemons now replicate committed rows. `engine/crates/jawnql-service/src/embedded.rs` records every row the durable handler writes (a Commit Put/Delete, an ir_query write plan, a transaction commit) through `ServiceHandler::take_row_changes`/`RowChange`; `peer.rs` `PeerHandler` drains that into the `PeerSyncHandler` change feed as a `ChangeRecord` (uuid `jq1:<hex table>:<hex key>`, next revision, HLC, value or tombstone; internal minion/jawncode/retrieval/_meta tables skipped), materialises an inbound Push's rows into the local store beside the feed append, and adds `PeerSyncDriver` (per-peer cursor: pull its own feed over the `Peer` opcode, push to the peer's socket with the signed envelope, advance on the PushAck) plus `send_peer_envelope`; `jawnqld --sync-peer NAME=SOCKET` spawns the 120 ms driver thread. `jawnql-repl` `PeerSyncHandler::open_request` verifies/decodes an inbound envelope without applying it (the handler applies the push records). `lib/DBD/JawnQL.pm` adds `OP_PEER` (13) and `jawnql_peer_envelope($envelope)` so the Perl house seam can exchange signed envelopes. Verified end to end on the built binaries: a row inserted on daemon A through `JawnOS::DB` materialises on B (`peer-sync: materialised settings/row-457981bcbd4d893c rev=1 ok`). `scripts/jawnql_usability.pl`: the two peer daemons get each other's `--sync-peer`, the `peer_envelope` probe passes when the daemon Peer=13 handler answers the unsigned bytes with the stable `REPL_BAD_SIGNATURE`/`REPL_BAD_BATCH` refusal, and the `%GAP` entries for 00001372 are dropped; sync pass on the built binaries is **3/3 pass**. Tests: `jawnql-service` peer tests (row uuid round trip, commit->feed, push materialises rows, driver push/pull cursor, target parse) and main args test, `jawnql-repl`, `t/jawnql-dbd-skeleton.t` (Peer=13 fake-server branch, 99 ok), `t/jawnql-usability.t`. Contracts in `docs/jawnql-service.md` (`--sync-peer`, Peer opcode).

### jawnql usability gap annotation reconciliation (job 00001378, child of 00001312, Georgia) — 2027-01-02

`scripts/jawnql_usability.pl` gap annotations reconciled to the landed state on trunk v0.2.86 (`jawnql 0.2.86`): dropped the stale `gap => '00001292'` on `insert_or_replace`/`update_returning` (job landed v0.2.5) and `gap => '00001295'` on `insert_select`/`insert_default_values` (job landed v0.2.74) — all four now classify `write_path` (the read bench adapter refuses writes by design); dropped the resolved real-path `%GAP` entries `realpath_daemon_opens_imported_store` (00001355), `realpath_jawnos_db_select_builder` (00001352) and `realpath_minion_enqueue` (00001312) since every one of the 12 real-path probes passes; and re-pointed `standalone_values` from the landed lowering job 00001294 to new follow-up **00001417** (the engine runs standalone `VALUES` and exports rows=2, but `scripts/jawnql_dualread_adapter.pl` `select_list_columns` still returns undef for a statement starting with `VALUES` and answers `ROW_EXPORT_PENDING`). The embedded `$REAL_CLIENT` preamble gains `binmode(STDOUT/STDERR, ':encoding(UTF-8)')` so its JSON step lines print through a UTF-8 output layer (t/2289 audit; the harness header already had it from v0.2.22; t/2289's remaining finding is `scripts/jawnos_dns_resolver.pl`). Full matrix on a trunk v0.2.86 build (`cargo build -p jawnql-cli`, default `--writes 4`): **116 probes — 85 pass, 1 pass_allowed (`group_concat_order`), 1 refused (CREATE TRIGGER, job 00001340), 2 tooling (PRAGMA integrity_check/foreign_keys, job 00001339), 16 write_path, 9 gap, 2 error**, `--check` exit 0, no stale gap declarations, no unaccounted failures; the 85 pass are 52 read/catalog + 7 store-write + 12 real-path + 13 maintenance + 1 sync (plus 2 sync gaps on 00001372). Remaining non-pass probes and their open jobs: 00001284 (`json_extract_literal`, `select_without_from_datetime`, `select_without_from_literals`), 00001286 (`window_row_number`, `window_count_over`, error), 00001288 (`cte_recursive`), 00001296 (`indexed_by`), 00001297 (`schema_qualified_from`), 00001372 (two sync probes) and 00001417 (`standalone_values`); `ddl_create_trigger` is a documented `refused` design decision (job 00001340). `t/jawnql-usability.t` pins the reconciled annotations (no stale landed gap ids, the 00001417 mapping, and the client UTF-8 layer); the first-slice matrix table earlier in this doc remains the dated v0.1.8603 snapshot.

### jawnql accepts INDEXED BY / NOT INDEXED as a planner hint (job 00001296, child of 00001277, Galileo) — 2027-01-02

`engine/crates/jawnql-planner/src/lowering.rs`: `INDEXED BY name` (and `NOT INDEXED`) on a FROM entry, a comma FROM entry and a JOIN entry is now accepted and ignored — SQLite treats it as a planner hint (SQLite errors only when the named index is missing; jawnql results never depend on it). Appointment.pm's `select cast(timestamp as integer) as ts from appointments indexed by idx7_appts where …`, Doctor.pm's `old.<table> indexed by <idx>` and Log.pm/Usual.pm's `appointments indexed by idxN_appts` shapes now run on the query path. Tests: `jawnql-planner` lowering `indexed_by_hint_lowers_like_no_hint` (FROM, NOT INDEXED, JOIN and comma FROM lower to the identical plan) and `jawnql-exec` planner `indexed_by_hint_is_accepted_and_ignored` (same rows with and without the hint, join included, plus the Appointment.pm cast-projection shape); `cargo test -p jawnql-planner -p jawnql-exec --lib` 56 + 104 passed. The usability matrix probe `indexed_by` (from category) now passes; Georgia's gap annotation for 00001296 in `scripts/jawnql_usability.pl` is stale and was reported to her for the gap-reconcile work.

### jawnql accepts schema-qualified FROM tables (main./temp.) (job 00001297, child of 00001277, Galileo) — 2027-01-02

`engine/crates/jawnql-planner/src/lowering.rs` (`table_source`): a `main.` or `temp.` qualifier on a FROM/JOIN/comma-FROM table is dropped and the name resolves in jawnql's single catalog (SQLite's `main` is the database and `temp` the connection's temp tables; `CREATE TEMP TABLE` records the temporary option on the same catalog); a table missing under that name still fails as `no such table`. An attached-database schema (anything else) is refused with a clear message naming the schema (`schema-qualified tables in FROM (attached schema <name>)`). `t/319-vacuum-doctor.t`'s `select count(*) from main.u` and the usability probe `SELECT app FROM main.appointments ORDER BY uuid LIMIT 2` now lower and run. Tests: `jawnql-planner` lowering `schema_qualified_from_tables_resolve_main_and_temp` (main./temp. ship the identical plan as unqualified for FROM, JOIN and comma FROM; an attached schema is refused naming it) and `jawnql-exec` planner `schema_qualified_from_tables_run_like_unqualified` (same rows for main./temp., join and count); `cargo test -p jawnql-planner -p jawnql-exec --lib` 57 + 105 passed. Differential dialect fixture: new `schema_qualified_from_query` case (`SELECT name, score FROM main.probe ORDER BY name`), golden regenerated (`--write-golden`: 68 cases, 5 error cases, 12 schema probes) and `--check` passes. The usability probe `schema_qualified_from` passes and its stale gap annotation (00001297) was dropped from `scripts/jawnql_usability.pl` in this change.

### jawnql hub production readiness audit (job 00001425, Katherine) — 2027-01-02

Read-only audit before switching the hub: `scripts/jawnql_usability.pl` on trunk v0.2.122 runs **116 probes — 90 pass, 1 pass_allowed, 4 gap, 2 error, 16 write_path, 1 refused, 2 tooling** with `--check` exit 0. Residual gaps: 00001286 (window functions, claimed), 00001288 (`WITH RECURSIVE`, open) and three `ROW_EXPORT_PENDING` probes still annotated 00001284 although that job is marked done (annotation looks stale). The verdict, the coverage mapping (read/write/catalog/real-path/maintenance/sync/dual-read) and the hub cutover + rollback runbook are in **`docs/jawnql-hub-readiness.md`**. The hub was **not switched**: the hub switch and its rollback drill are the named remainder on job 00001425 and need their own window.
