# jawnql production readiness for the hub — audit (2027-01-02, job 00001425)

Scope of this pass (owner's 4:00am wrap-up): the **read-only readiness audit**
only — every JawnOS database call and the conceivable calls, the usability
matrix result on the current trunk, the residual gaps with owners, and the
hub cutover/rollback runbook. **The hub was NOT switched tonight**; the hub
switch (and its rollback drill on the hub) is the named remainder on job
00001425 and needs its own maintenance window (a live hub DB cutover must not
ride a wrap-up).

Run on trunk v0.2.122 (`jawnql` binary `engine/target/release/jawnql`,
engine auto):

    perl scripts/jawnql_usability.pl --report /tmp/jawnql-readiness-report.md
    perl scripts/jawnql_usability.pl --check      # exit 0

## Verdict

**Ready with residual gaps; switch after the two open SQL gaps are closed or
accepted.** The 116-probe usability matrix is clean on every class except 4
gap + 2 error probes (below), `--check` exits 0 (every non-pass probe names a
gap job or an accepted class), the real JawnOS path pass and the dual-read /
rollback drill have landed, and the default engine flip is in place with a
SQLite fallback and an explicit opt-out. Nothing else in the house DB surface
is silently untested: the matrix is the gate and it fails on an unaccounted
failure or a stale gap job.

## Coverage — the matrix on v0.2.122

`perl scripts/jawnql_usability.pl` — **116 probes**: 90 pass, 1 pass_allowed,
**4 gap**, **2 error**, 16 write_path, 1 refused, 2 tooling.

| class | probes | how it is covered |
| --- | --- | --- |
| read: SELECT/aliases/expressions, filters (eq, IN, BETWEEN, NOT BETWEEN, IS NULL, LIKE, LIKE ESCAPE, COLLATE NOCASE, GLOB), ORDER BY (expressions, NULLs, ties), LIMIT/OFFSET + `LIMIT -1 OFFSET`, DISTINCT (rows/count), GROUP BY/HAVING, aggregates (COUNT, COUNT DISTINCT, SUM compensated, AVG, MIN, MAX, scalar 2-arg max/min, group_concat order), joins (INNER/LEFT/CROSS/extra ON), subqueries (scalar, IN, EXISTS/NOT EXISTS, correlated), compound SELECT + outer ORDER/LIMIT, CTE (plain), views, JSON (extract/set/insert/replace/remove/each/group_*, literal), date/time, text functions, rowid, schema-qualified FROM, INDEXED BY, standalone VALUES, SELECT without FROM constants | 90 pass + 1 pass_allowed | usability matrix (jobs 00001312, 00001267 round-4, 00001277 corpus, 00001346 real path) |
| window functions | 2 error | **gap 00001286** (claimed; `row_number() over (...)` and `count(*) over (...)` fail at parse) |
| CTE RECURSIVE | 1 gap | **gap 00001288** (open; `WITH RECURSIVE` is `PLAN_LOWER_UNSUPPORTED`) |
| JSON literal / SELECT-without-FROM datetime / constants | 3 gap | annotated **00001284** — that job is marked done but these still report `ROW_EXPORT_PENDING`; the annotation looks stale (the literals/datetime shapes are in the 00001417 `VALUES`/adapter family) — owner to re-check (Georgia's 00001378 annotation reconciliation) |
| SQL write probes (INSERT VALUES/multi-row/INSERT…SELECT/DEFAULT VALUES, INSERT OR REPLACE, UPDATE/RETURNING, DELETE, BEGIN/COMMIT/ROLLBACK, SAVEPOINT, DDL CREATE/ALTER/DROP, CREATE INDEX, FTS `rebuild`) | 16 write_path | exercised through the store/txn path: `jawnql bench --writes` store pass (settings upsert, appointments CRUD, cache put/delete verified; group commit), the SQL corpus (00001277/00001312) and the engine crate tests; the read bench adapter refuses writes by design |
| `CREATE TRIGGER` | 1 refused | accepted design refusal (00001340 closed): the house FTS uses the native FTS/change-feed path, not SQLite triggers |
| maintenance/tuning PRAGMA (`integrity_check`, `foreign_keys`) | 2 tooling | accepted: replaced by `jawnql store check` / `doctor` (slice 4, job 00001359) |

### Beyond the matrix (the "conceivable" calls)

- **Real JawnOS paths** (slice 3, 00001346 + follow-ups): import-bundle →
  `jawnqld` → `doctor`, DBI/`DBD::JawnQL` connect + `jawnql_status`, second
  client while idle, `JawnOS::DB` (`engine => 'jawnql'`) insert/query/update/
  delete/typed `select()`/`tx()`, `Minion::Backend::JawnQL` enqueue → dequeue →
  finish. All four gaps found there landed on 2027-01-01/02:
  00001355 (import-bundle store format), 00001353 (serial client),
  00001352 (typed select), 00001354 (tx transport).
- **Store-path writes** (slice 2, 00001337/00001339/00001340): durable
  group-commit, per-op verification, PRAGMA/CREATE TRIGGER policy.
- **Maintenance** (slice 4, 00001359): backup/restore/doctor/check/compact/
  rekey + retention (`--keep`, 00001363/00001398).
- **Sync/replication** (slice 5, 00001364 + 00001372): two `jawnqld` daemons
  with signed peer envelopes; a row inserted on A materialises on B; the
  `peer_envelope` probe passes.
- **Auth/rails** (00000840, done): shun enforcement gates (sync, key-share,
  ticket, hub role).
- **Dual-read + rollback drill** (slice 10): 10/10 typed-row match on a house
  copy; rollback drill `data_intact`; `JAWNOS_DATABASE_ENGINE=sqlite` wins over
  a configured socket.
- **Minion queue backend** (slice 9, 00000888/00001098): `jawnql` selectable
  via `misc/minion_backend` (SQLite default); Queue bodies 1-8 over the
  `jawnqld` socket.
- **Documented non-matrix keeps**: remaining direct DBI/DBD::SQLite entries in
  `lib/` and scripts (job 00000709 / 00001104: Coding `sql` read-only open,
  separate index DB readers, pure-core settings fallbacks, `use Mojo::SQLite`
  type mentions), SQLite runtime packages (kept by design while the SQLite
  fallback is the rollback), Android app local DB (same `JawnOS::DB`/SQLite
  stack on-device, not part of the hub switch), desktop `jawnql_client.py`
  (jawnql-first/fallback, its own tests).

## Residual gaps and owners (2027-01-02)

| job | state | what |
| --- | --- | --- |
| 00001286 | **claimed** (jawnql-crew) | window functions `row_number() over (...)`, `count(*) over (...)` — 2 matrix error probes |
| 00001288 | **open** | `WITH RECURSIVE` CTE — 1 matrix gap probe |
| 00001284 | marked done, **3 probes still `ROW_EXPORT_PENDING`** | `json_extract_literal`, `select_without_from_datetime`, `select_without_from_literals`: annotation looks stale — re-check against the adapter path before the switch |
| 00001312 | open (epic) | usability matrix parent; closes when the above are resolved and the stale annotations are reconciled |
| 00001425 | open (this audit) | the **hub switch + rollback** (named remainder) |
| 00000709 / 00001104 | open | remaining lib direct DBI/DBD::SQLite keeps (non-blocking for the hub: they are documented keeps of the SQLite fallback) |

## Hub switch + rollback — the named remainder (job 00001425)

Run on the **hub only**, in its own window, after 00001286 and 00001288 are
closed or accepted and the 00001284 annotations are reconciled:

1. **Back up** the hub's own `~/jawnos/database/jawnos.db` with
   `sqlite3 .backup` (per-device DB: never copy another machine's DB onto the
   hub, never restore the hub's DB onto another machine).
2. **Import** the backup with `perl scripts/jawnql_import_sqlite.pl` →
   `jawnql import-bundle` → `jawnql doctor` on the hub.
3. **Serve** it: start `jawnqld --device-class server` on the hub store (its
   owner-only socket), then point the hub's manager at it with
   `JAWNOS_JAWNQL_SOCKET` (the `JawnOS::DB->engine_for` default then prefers
   jawnql when the backend connects; `subs::database_grabber` passes it).
4. **Verify** on the hub: `/manager` and `/manager/health`, the house DB
   routes (settings, appointments, cache, Minion queues), the agent rails
   (claims/jobs/handoff) and one replay of `scripts/jawnql_usability.pl
   --check`; record the measured result.
5. **Rollback** (tested on a copy, re-run on the hub before the switch): set
   `JAWNOS_DATABASE_ENGINE=sqlite` (explicit wins over the socket/backend) or
   unset `JAWNOS_JAWNQL_SOCKET`, restart the hub manager; the SQLite fallback
   opens the original file untouched (rollback drill `data_intact`). Keep the
   backup until the hub has run clean for a day; re-run the dual-read on the
   hub copy first (`scripts/jawnql_dualread.pl --live --require-jawnql`).

## Method / evidence

- `perl scripts/jawnql_usability.pl --report /tmp/jawnql-readiness-report.md`
  — 116 probes: 90 pass, 1 pass_allowed, 4 gap, 2 error, 16 write_path,
  1 refused, 2 tooling; `--check` exit 0 (no unaccounted failure, no stale
  gap job).
- `docs/jawnql.md` usability sections (slices 1-5, dual-read/rollback, default
  engine flip) and `docs/jawnql-scorecard.md` rows are the landed record this
  audit reads.
- Fixtures only: the matrix builds a deterministic SQLite fixture DB; no
  private values were read or echoed.
