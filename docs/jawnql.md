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
   remain a separate decision. `house_key_wrap` (`Domain/Tunnel.pm:610`) and Shamir
   (`Domain/House2.pm:110`) are the existing pieces for device-wrapped and threshold keys.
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
12. **Stopgap is optional.** A sealed-SQLite slice is listed but does not start without explicit
    owner go-ahead; it is not part of the jawnql critical path.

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
- **Query core:** catalog, typed/dynamic rows, B+tree indexes (composite, unique, partial,
  expression, covering), planner, prepared statements, transactions and DDL/`ALTER TABLE`, views
  and compatibility functions.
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

## Roadmap slices (claims-board plan)

Root job: **jawnql — sealed database engine replacing sqlite3** (`roadmap`, `task: jawnql`).
Each slice is a child job labelled `slice`; estimates are person-weeks unless noted.

| Order | Slice | Depends on | Deliverable / done when | Est. |
|---|---|---|---|---|
| 0 | `jawnql-0-spec-corpus` | — | Extract every SQL statement/feature from code + tests into a corpus; differential harness green vs SQLite; format/crypto/MVCC spec in `docs/jawnql-format.md`; unsupported constructs assigned | 3–5 d |
| 1 | `jawnql-0b-seal-sqlite` *(optional, needs owner go-ahead)* | — | Sealed-at-rest for the current SQLite DB as an interim protective measure | 3–5 d |
| 2 | `jawnql-1-storage-core` | 0 | `jawnql-core`: encrypted pages + redo WAL, superblocks/atomic commit, crash recovery, snapshots, DEK/K_house wrap/rekey, `check`/`compact`/`backup`/`restore` CLI; crash-injection, tamper and zero-plaintext tests | 4–6 w |
| 3 | `jawnql-2-concurrency` | 1 | MVCC snapshots, concurrent transactions with row/index conflict detection, serializable option, encrypted group commit, client retry API; multi-process stress and kill-9 recovery | 4–6 w |
| 4 | `jawnql-3-query-core` | 1, 2 | Catalog/DDL/`ALTER TABLE`, rows, B+tree indexes (composite/unique/partial/expression), planner, CRUD, SQL parser subset, `JawnOS::DB` adapter + SQL::Abstract; hot-query benchmark vs SQLite | 4–6 w |
| 5 | `jawnql-4-sql-breadth` | 3 | Joins/subqueries/`IN`/`EXISTS`/`UNION`/aggregates/`GROUP BY`/`CASE`/`CAST`/`LIKE`/`GLOB`/`REGEXP`/`substr`/date+`strftime`/JSON1/CTEs/views/`rowid`; `sqlite_master`/`pragma_*` shims; live-schema import parity across DB tests | 4–6 w |
| 6 | `jawnql-5-fts-vectors` | 3 | FTS inverted index (unicode61, `MATCH`, `bm25`, `optimize`, auto-maintenance replacing triggers), migrate `notes_fts`/`appointments_fts`/`jawncode_index_fts`; then `code_index`/`memory_index`/`evaluation_index` DBs and optional vector index | 3–5 w |
| 7 | `jawnql-6-service` | 1, 2 | `jawnqld` service owning file/key/writer/page cache; local socket protocol + per-process token; embedded core for tests; foreground phone service; online backup/restore, doctor/verify, cross-platform locking and packaging | 3–5 w |
| 8 | `jawnql-7-replication-offline` | 3, 7 | Change feed + peer sync over signed TLS; leaf recent window (about a month back/forward) + pins; durable outbox, idempotent replay, cursor pull; LWW with row revision/HLC; offline record, hub-unavailable behavior, conflict reporting | 4–6 w |
| 9 | `jawnql-8-hybrid-placement-chunks` | 8 | Hub/member/leaf roles with dynamic hub selection (server first, then least-disconnecting mains machine last month); per-collection placement; encrypted chunked object store + dedupe; per-collection/device-wrapped keys, rekey/revocation; cache eviction | 4–6 w |
| 10 | `jawnql-9-integrate-callsites` | 4, 5, 6, 7 | Replace `database_grabber` + direct SQLite/DBI callers via adapter/`DBD::JawnQL`; replace `sqlite3` CLI sites; migrate Minion queues and desktop Python readers; update scripts and tests | 4–6 w |
| 11 | `jawnql-10-migrate-cutover` | 10 | SQLite importer with per-table row/hash verification; dual-read shadow mode; `database_engine=jawnql` opt-in; rollback; default cutover; remove runtime SQLite deps from installer/CI/Windows/Android/docs/help | 3–4 w |

Total: roughly **44–69 person-weeks** of implementation (~10–15 months for one senior engineer,
7–10 months for a 2–3 person team before review/contingency). Milestone order: sealed local store
and service first, concurrency alongside storage core, then query/FTS, then offline/hybrid, then
integration and cutover. `jawnql-0b` is not on the critical path.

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
  slices behind a setting, and keep the optional stopgap available.
