# jawnql scorecard — SQLite vs jawnql

**Status:** **slice 0 baseline — 2026-12-29.** The recurring measurement required by
decision 19 of `docs/jawnql.md`. Slice 0 fixes the fixtures, budgets and the SQLite
baseline on copies of the real databases; the jawnql side starts in slice 1 (storage
core) and every slice records its row here with no gate regression.
**Read with:** `docs/jawnql.md` (decisions 13–15, 19), `docs/jawnql-format.md` (format,
codec policy and JDoc), `scripts/jawnql_scorecard.pl`, `scripts/jawnql_bench.pl`.

## How it runs

```sh
# SQLite baseline on the real database copies (the default paths)
perl scripts/jawnql_scorecard.pl

# SQLite vs jawnql; a jawnql CLI is found at engine/target/{release,debug}/jawnql,
# --jawnql-bin, or $JAWNQL_BIN. With no engine yet the jawnql side is pending.
perl scripts/jawnql_scorecard.pl --compare-sqlite

# machine-readable report, or the markdown row for this slice
perl scripts/jawnql_scorecard.pl --compare-sqlite --json
perl scripts/jawnql_scorecard.pl --compare-sqlite --slice 1 --record

# gate the dialect differential against a jawnql adapter command
perl scripts/jawnql_scorecard.pl --compare-sqlite --differential-cmd CMD --json
```

`scripts/jawnql_scorecard.pl` measures each profile in
`t/fixtures/jawnql-scorecard-queries.json` on a **fresh copy** of the database made with
SQLite's online backup API (the live file and its `-wal`/`-shm` sidecars are only read).
`scripts/jawnql_bench.pl --db PATH --profile house --json` is the single-database
measurement engine and can be run alone. `--db kind=path` overrides a profile database
for measurement outside the repo root.

When `--compare-sqlite` finds a jawnql CLI it invokes

```sh
<jawnql-bin> bench --db PATH --queries FILE --profile NAME --repeat N --writes N --json
```

which must print the `jawnql-bench/1` JSON document; the harness then compares result
hashes/counts, errors, p50/p95 latency, write throughput, single-commit latency,
startup, storage, CPU, memory and fsync/wakeup bounds against SQLite. A gate regression
exits 1. `--strict` (or `--require-jawnql`) makes a pending jawnql side a failure for
slices whose engine must exist.

`--differential-cmd CMD` runs the dialect differential oracle against a jawnql
adapter command (with `--differential-json FILE` for the golden and `--dialect
FILE`, default `t/fixtures/jawnql-dialect.sql`): the scorecard invokes
`scripts/jawnql_differential.pl --engine jawnql --jawnql-cmd CMD --report FILE`,
folds the `{total, passed, failed}` report into the correctness cell as
`differential oracle (N/M passed)` and records a `differential_oracle` gate that
fails on any case, error-parity or setup mismatch (exit 1). Without that flag the
golden is reported statically.

The SQL corpus and differential oracle belong to the slice 0 corpus work
(`scripts/jawnql_sql_corpus.pl`, `scripts/jawnql_differential.pl`,
`t/fixtures/jawnql-sql-corpus.json`, `t/fixtures/jawnql-differential.json`). The
scorecard reads `t/fixtures/jawnql-sql-corpus.json` by default (or `--corpus FILE`):
it counts the `statements` entries and the `assignments`/`unsupported` lists so the
correctness cell reads `corpus available (<N> statements, <M> unsupported assigned)`.
It reads the differential golden `t/fixtures/jawnql-differential.json` by default (or
`--differential-json FILE`), counting `dialect.cases`, `schema_probes` and `coverage`
features and reporting `differential golden (...)`; a `{total, passed, failed}`
comparison report (written by `scripts/jawnql_differential.pl --report[=PATH]`, or
produced by `--differential-cmd`) is folded into the correctness gate too. Missing
fixtures keep the cell `pending`.

## What is measured

| Area | Metrics |
|---|---|
| correctness | per-query result row count + canonical-JSON SHA-256 hash, error parity, corpus/differential summary |
| speed | per-query p50/p95/p99 (nearest-rank over N timed runs after one warm-up), startup (connect + first catalog query), insert/update/delete ops/s, single-row commit p50/p95 |
| storage | checkpointed database bytes, source DB/WAL/SHM bytes, page size, page count, freelist, schema object counts (tables/indexes/views/triggers), compression ratio once jawnql compresses |
| power | CPU user/system/process ms, wall ms, context switches, disk write bytes and write calls from `/proc/self/io`; fsyncs per commit batch and idle wakeups (reported as null with a note when the host is not instrumented; jawnql must report them via `jawnql status`) |
| memory | peak RSS (`VmHWM`) and end RSS for the measuring process; jawnql device-class cache/RSS budgets |
| search | FTS query latency (`appointments_fts`, `chunk_fts`), gated by `search_latency` against the `search` budget (p50/p95 <= 1.0 of SQLite FTS5); vector/Guide lookup rows are added by slices 5 and 11 |

Fixture queries bind sampled values from the database at run time (`sample` in the JSON)
so no live row data is stored in `t/fixtures/jawnql-scorecard-queries.json`. An
`optional_table` query (for example an FTS5 table absent from a fresh synthetic
database) is listed as `skipped_missing_table` instead of failing.

## Fixtures

- `t/fixtures/jawnql-scorecard-queries.json` — `house`, `code_index` and `memory_index`
  profiles and their query sets.
- `t/fixtures/jawnql-scorecard-budgets.json` — thresholds (ratios/absolute limits) and
  the recorded SQLite baseline summary.
- Real database copies used for the baseline: `database/jawnos.db` (346 MiB), the code
  index (`run/code_index.db`, 247 MiB) and the memory index (`run/memory_index.db`,
  2.1 MiB); tests use a small synthetic SQLite database so the suite stays fast.

## Budgets (decision 13, 14, 19)

Gates compare jawnql to the SQLite baseline measured on the same query fixture and the
same database copy. Ratios are jawnql / SQLite; `1.0` is parity. The gates live in
`t/fixtures/jawnql-scorecard-budgets.json` and are enforced by
`scripts/jawnql_scorecard.pl --compare-sqlite`.

| Gate | Budget | Why |
|---|---|---|
| correctness parity | 100% of queries match result rows + SHA-256; error counts match | differential corpus and parity guards |
| query latency | p50 and p95 ratio <= 1.0 per query | hot query latency at least SQLite parity |
| write throughput | insert/update/delete ops/s ratio >= 1.0 | concurrent writers must not be slower than SQLite |
| single commit | p50 ratio <= 1.0 | group commit must not add commit latency |
| startup | ratio <= 1.0 | service/embedded open must not regress |
| storage | checkpointed bytes ratio <= 0.875 (saves >= 12.5%) | storage below SQLite after compression (decision 13/14) |
| compression threshold | min savings 12.5% per page/value/WAL record | codec policy floor (decision 14) |
| CPU | ratio <= 1.0 | no power regression on hot paths |
| fsync / wakeups | <= 1 `fdatasync` per commit batch; 0 idle wakeups; 0 idle network bytes | event-driven group commit (decision 17) |
| memory | peak RSS <= 256 MB desktop/member, <= 96 MB leaf/phone; page cache 64/16 MB default | memory bounded per device (decision 13) |

A slice is refused if functionality passes but its speed, power, storage, memory or
lookup gate regresses. All collections start at codec `none`; enabling `lz4`/`zstd` is
only accepted with the measured ratio and CPU/battery row in this document.

## SQLite baseline — measured 2026-12-29

Representative run: 20 timed runs per query after one warm-up, 500 synthetic probe rows
for writes, working copies in the system temp dir (a tmpfs on this host, so
`disk_write_bytes` reads 0 and commit latency reflects tmpfs rather than disk fsync; the
ratios are still apples-to-apples because both engines run on the same copy location).
Re-run `perl scripts/jawnql_scorecard.pl --compare-sqlite --json` on the target hardware
to recalibrate.

### Correctness

All fixture queries ran with zero errors: **11/11** house, **6/6** code index, **4/4**
memory index. SQLite 3.46.1. Per-query result hashes are in the JSON report (the
scorecard carries `result_sha256` per query; the hash is over canonical JSON of the
result rows, including types and order).

### Speed (ms, p50 / p95)

| house query | kind | rows | p50 | p95 |
|---|---|---:|---:|---:|
| `settings_lookup` | lookup | 1 | 0.011 | 0.017 |
| `settings_by_app` | lookup | 20 | 0.020 | 0.062 |
| `settings_count` | aggregate | 1 | 0.009 | 0.012 |
| `settings_like_scan` | scan | 5 | 4.797 | 6.646 |
| `appointments_by_app` | lookup | 1 | 0.007 | 0.012 |
| `appointments_recent` | range | 50 | 0.056 | 0.135 |
| `appointments_count` | aggregate | 1 | 1.023 | 1.084 |
| `appointments_json` | json | 20 | 2.071 | 2.446 |
| `appointments_fts` | fts | 7 | 0.027 | 0.081 |
| `websockets_by_app` | lookup | 10 | 0.013 | 0.018 |
| `cache_lookup` | lookup | 1 | 0.007 | 0.033 |

| code_index query | kind | rows | p50 | p95 |
|---|---|---:|---:|---:|
| `chunk_lookup` | lookup | 1 | 0.013 | 0.020 |
| `chunk_by_path` | range | 6 | 0.018 | 0.052 |
| `chunk_count` | aggregate | 1 | 0.031 | 0.059 |
| `chunk_scan` | scan | 50 | 0.039 | 0.056 |
| `meta_count` | aggregate | 1 | 0.011 | 0.015 |
| `chunk_fts` | fts | 10 | 0.039 | 0.067 |

| memory_index query | kind | rows | p50 | p95 |
|---|---|---:|---:|---:|
| `chunk_by_app` | lookup | 12 | 0.058 | 0.101 |
| `chunk_count` | aggregate | 1 | 0.011 | 0.024 |
| `chunk_scan` | scan | 50 | 0.041 | 0.084 |
| `chunk_fts` | fts | 10 | 0.036 | 0.085 |

Startup (connect + first catalog query): house 1.8 ms, code index 0.13 ms, memory index
0.13 ms.

### Writes (500-row synthetic probe, one transaction per op class)

| profile | insert ops/s | update ops/s | delete ops/s | single commit p50 | p95 |
|---|---:|---:|---:|---:|---:|
| house copy | 471,270 | 652,708 | 848,706 | 0.032 ms | 0.054 ms |
| code_index copy | 592,416 | 655,360 | 734,297 | 0.082 ms | 0.101 ms |
| memory_index copy | 454,126 | 653,726 | 737,395 | 0.097 ms | 0.137 ms |

### Storage

| profile | checkpointed bytes | source total (db+wal+shm) | page size | pages | freelist | schema |
|---|---:|---:|---:|---:|---:|---|
| house | 362,582,016 (345.8 MiB) | 367,464,448 | 4096 | 88,521 | 77 | 116 tables, 265 indexes, 3 views, 6 triggers |
| code_index | 258,342,912 (246.4 MiB) | 258,342,912 | 4096 | 63,072 | 1,509 | 8 tables incl. FTS5 shadow tables, 4 indexes |
| memory_index | 2,187,264 (2.1 MiB) | 2,187,264 | 4096 | 534 | 128 | 8 tables incl. FTS5 shadow tables, 5 indexes |

The house DB is in WAL mode with a 4 MiB WAL at rest; the index DBs are in rollback
journal mode. jawnql's default page size is 8 KiB (format spec) and its storage gate is
<= 0.875 of these checkpointed sizes after compression.

### Power and memory

| profile | CPU (user+sys) | wall | context switches | disk write calls | peak RSS |
|---|---:|---:|---:|---:|---:|
| house | 180 ms | 188 ms | 0 | 147 | 20.3 MB |
| code_index | 10 ms | 12 ms | 0 | 274 | 19.9 MB |
| memory_index | 10 ms | 12 ms | 0 (2 nonvoluntary) | 274 | 20.3 MB |

fsyncs and idle wakeups are not instrumented in the slice 0 harness (no strace
dependency; the harness starts no idle loop); they are reported as `null` with a note.
jawnql's slice 2/6 must report `fsyncs_per_commit_batch`, `idle_wakeups` and
`idle_network_bytes` for the same gates (budget: <= 1 fsync per batch, 0 idle wakeups,
0 idle network bytes).

## Compression policy measurements (decision 14)

`scripts/jawnql_scorecard.pl --compression` (and `scripts/jawnql_bench.pl
--compress-profile`) measures compressibility on copies of the same databases before any
codec is enabled for a collection. Method: SQLite `dbstat` groups pages by collection;
up to 32 pages per collection are sampled evenly and compressed as one block with
`zstd -1` and `zstd -3` (zstd 1.5.7 CLI); up to 60 values of 256+ bytes per
`LONGTEXT`/`BLOB` column are sampled for the overflow policy; a 96-page whole-database
sample gives the overall ratio. A collection recommends a codec only when it saves >=
12.5% (ratio <= 0.875), matching the format threshold; otherwise `none`. FTS5 shadow
tables are excluded (postings policy, slice 5). The recorded baseline is
`t/fixtures/jawnql-compression-policy.json`; every collection still starts at `none`.

### Measured baseline — 2026-12-29

| profile | database sample zstd1 / zstd3 | collections meeting >=12.5% | recommendations | overflow columns meeting |
|---|---:|---:|---|---:|
| house | 0.374 / 0.369 | 12/12 | zstd:1 (hot/warm), zstd:3 (cold) | 8/8 (all zstd:1) |
| code_index | 0.651 / 0.634 | 9/9 | zstd:1 (5), fts postings (4, slice 5) | 0/1 (`chunk.vector` 0.925 -> none) |
| memory_index | 0.527 / 0.513 | 6/6 | zstd:1 (4), fts postings (2) | 0/1 (`chunk.vector` 0.925 -> none) |

House collections (MB are SQLite page bytes before compression):

| collection | class | MB | zstd1 | zstd3 | threshold | recommended |
|---|---|---:|---:|---:|---|---|
| `appointments` | hot | 60.12 | 0.349 | 0.342 | met | `zstd:1` |
| `mcp_calls` | cold | 29.02 | 0.195 | 0.197 | met | `zstd:3` |
| `continent` | cold | 28.29 | 0.318 | 0.320 | met | `zstd:3` |
| `warehouse` | cold | 15.27 | 0.339 | 0.344 | met | `zstd:3` |
| `idx2_continent` | cold | 14.22 | 0.364 | 0.363 | met | `zstd:3` |
| `cache` | hot | 11.39 | 0.363 | 0.344 | met | `zstd:1` |
| `settings` | hot | 9.21 | 0.517 | 0.513 | met | `zstd:1` |
| `sqlite_autoindex_continent_1` | cold | 9.11 | 0.553 | 0.552 | met | `zstd:3` |
| `sqlite_autoindex_appointments_1` | hot | 8.72 | 0.688 | 0.685 | met | `zstd:1` |
| `window_events` | cold | 8.45 | 0.144 | 0.144 | met | `zstd:3` |
| `agent_step` | cold | 8.05 | 0.313 | 0.295 | met | `zstd:3` |
| `where_calls` | cold | 7.68 | 0.150 | 0.146 | met | `zstd:3` |

Overflow values (`LONGTEXT`/`BLOB` columns, 256+ bytes):

| profile | column | values | sample KiB | zstd1 | zstd3 | threshold | recommended |
|---|---|---:|---:|---:|---:|---|---|
| house | `appointments.data` | 60 | 113.9 | 0.265 | 0.275 | met | `zstd:1` |
| house | `appointments.notes` | 39 | 287.1 | 0.753 | 0.753 | met | `zstd:1` |
| house | `appointments.start_notes` | 60 | 94.8 | 0.756 | 0.756 | met | `zstd:1` |
| house | `appointments.end_notes` | 38 | 31.6 | 0.759 | 0.758 | met | `zstd:1` |
| house | `appointments.file` | 60 | 53.2 | 0.246 | 0.247 | met | `zstd:1` |
| house | `appointments.measures` | 60 | 19.4 | 0.230 | 0.236 | met | `zstd:1` |
| house | `appointments.options` | 60 | 17.6 | 0.152 | 0.152 | met | `zstd:1` |
| house | `cache.data` | 12 | 723.8 | 0.470 | 0.456 | met | `zstd:1` |
| code_index | `chunk.vector` | 60 | 180.2 | 0.925 | 0.925 | **not met** | `none` |
| memory_index | `chunk.vector` | 60 | 180.2 | 0.925 | 0.925 | **not met** | `none` |

Notes:

- `lz4` is not installed on this host and is unmeasured; hot/warm pages therefore
  recommend `zstd:1` until lz4 is measured. Every collection still starts at `none`;
  enabling a codec requires this ratio plus the scorecard CPU/battery row (decision 14).
- Vectors (`chunk.vector`) are effectively incompressible at the threshold (0.925); they
  get `none` here and scalar/int8 quantization in slice 5, not blind compression.
- Run `perl scripts/jawnql_bench.pl --db <copy> --compress-profile --json` for detail
  (including per-block `ms` and `mb_per_s`), or
  `perl scripts/jawnql_scorecard.pl --compression --compare-sqlite` to fold the probe
  into the report and the `compression_probe` gate.

## Cold columnar segment measurement (slice 8b, job 714) — 2026-12-29

Operator measurement before any per-collection enablement, on a **read-only online backup** of the live house database (`database/jawnos.db`, 345 MiB, SQLite 3.46.1; the live file and its `-wal`/`-shm` sidecars were only read). Rows were exported with DBD::SQLite to a length-prefixed temp format and encoded by the dependency-free `engine/crates/jawnql-cold/examples/measure.rs` (`cargo run -p jawnql-cold --example measure`, cargo 1.99.1, debug/unoptimized build, `/tmp` tmpfs). Scan figures are the median of 30 timed runs after 5 warm-ups; absolute debug-build milliseconds are conservative — the robust signals are lazy column projection and zone-map pruning. No row values are recorded; per-column encoding detail excludes house identity/credential columns (privacy-redacted), while aggregate bytes include every column.

Each sealed column picks the smallest of dictionary/RLE/delta/bitpacked/plain, with null bitmaps, zone maps and projection scans (`docs/jawnql.md` decision 15, slice 8b). `cold/plain` is encoded payload bytes over the real plain payload (non-null values; the null bitmap is common overhead). The decision-14 codec floor is ratio `<= 0.875` (save `>= 12.5%`); every collection still starts at codec `none`, and **nothing is enabled live by this measurement**.

| collection | rows | cold/plain payload | saved | full scan ms | projected scan ms | pruned scan | segments decoded full/proj/pruned | recommendation (measure only; enable deferred) |
|---|---:|---:|---:|---:|---:|---|---|---|
| `window_events` | 23,359 | 0.3385 | 66.2% | 213.8982 | 79.6309 | ~0.0002 ms, 0 rows | 1 / 1 / 0 | Strong candidate: dictionary/RLE on repetitive `app`/`event`/`hostname`/`user_agent`/`device_id`; enable after page-layer zstd and the typed migration. |
| `webui_latency` | 72 | 0.3866 | 61.3% | 0.4757 | 0.1124 | ~0.0001 ms, 0 rows | 1 / 1 / 0 | **Do not enable**: tiny hot/recent table (72 rows; 7,655-byte segment); cold/delta overlay cost outweighs the saving; keep local/hot. |
| `power_bucket` | 2,625 | 0.4519 | 54.8% | 67.7397 | 3.4984 | ~0.0002 ms, 0 rows | 1 / 1 / 0 | Repetitive rollup/telemetry columns compress well; many nulls plus LONGTEXT JSON; enable structured columns after typed storage + page compression. |
| `power_sample` | 4,333 | 0.4624 | 53.8% | 72.6019 | 7.4091 | ~0.0001 ms, 0 rows | 1 / 1 / 0 | Same as `power_bucket`; numeric telemetry is stored as TEXT so delta/bitpack await the slice-4 typed migration; RLE/dictionary on status/device now. |
| `continent` | 144,625 | 0.5823 | 41.8% | 1491.2927 | 250.6117 | ~0.0001 ms, 0 rows | 1 / 1 / 0 | Good candidate on repetitive geo/operator/type dictionary/RLE; sparse null bitmaps; enable after typed/page work; the identity column is excluded from the per-column report. |
| `agent_step` | 15,307 | 0.7836 | 21.6% | 65.4749 | 18.7652 | ~0.0001 ms, 0 rows | 1 / 1 / 0 | Modest: `run_id`/`seq`/timestamps and some JSON dict/RLE, but large unique `action_json`/`observation`/`reasoning`/`subagent_json` and `uuid` stay Plain; needs overflow/page zstd before enable. |
| `mcp_calls` | 106,153 | 0.8123 | 18.8% | 512.6782 | 160.1902 | ~0.0001 ms, 0 rows | 1 / 1 / 0 | `ok` BitPacked, `out_bytes`/`ms` Delta, `tool`/`machine` dict/RLE; free-text `context` is Plain and needs page zstd; whole-table cold deferred. |
| `where_calls` | 16,380 | 0.8774 | 12.3% | 72.3008 | 30.1388 | ~0.0001 ms, 0 rows | 1 / 1 / 0 | **Borderline/defer**: 12.3% is just under the 12.5% / 0.875 floor on columnar codecs alone (`hit`/`hits` BitPacked, `name`/`context` dict); revisit with page zstd; stays `none`. |

Zone-map pruning is the CPU result: a predicate outside a segment's zone (`Gt(MAX)` on an integer column, or `IS NULL` on a zero-null column) returns no rows with **0 segments decoded** at ~0.0001 ms, versus a full/projection scan that decodes one segment; lazy projection of three columns materially cuts decode time (e.g. `agent_step` 65.5→18.8 ms, `power_sample` 72.6→7.4 ms, `where_calls` 72.3→30.1 ms).

**Per-collection policy and remainder.** This round records measurement and recommendations only; every collection keeps codec `none` and no live cold segment is enabled. Enabling a collection turns on the writer/domain and schema paths (`lib/JawnOS/Domain/CodeIndex.pm`, `lib/JawnOS/Domain/PowerLog.pm`, `database/schema.sql`), which are deferred to the slice-4 claim this round — message Bea before any enablement. Numeric telemetry in `power_*`, `webui_latency` and `window_events` is stored as TEXT (VARCHAR), so the Int/Float delta/bitpack encodings unlock after the slice-4 typed-schema migration; the large unique free-text/JSON columns (`agent_step` reasoning/observation/subagent/action, `mcp_calls.context`, `power_bucket.plan_seconds`/`latency_kinds`) need the page-layer zstd/overflow compression that page placement (job 701) adds — the segment format is built for that layer (`docs/jawnql.md` decisions 14–15). The harness auto per-slice row (`scripts/jawnql_scorecard.pl --slice 8b --record`) and the `jawnql bench` cold profile are now wired: the slice `8b` auto row is recorded (2026-12-30T20:23:47Z; SQLite baseline with the jawnql side pending), and `perl scripts/jawnql_bench.pl --db PATH --cold-profile [--cold-collections A,B] [--cold-rows N] [--json]` exports the append-only collections from a read-only SQLite backup in the `JQCOLDEXP1` container, runs `jawnql-cold`'s `measure` example and returns a `jawnql-cold-profile/1` document (rows, cold/plain ratio, saved %, per-column encodings with house identity/credential column names redacted as `[redacted]`, full/projected/pruned scan ms and segments decoded, and a per-collection `enable_candidate|defer|do_not_enable` recommendation). The `<!-- jawnql-scorecard:auto -->` 8b row stays pending for live enablement; this section is the operator measurement on copies. Live enablement of any collection is still deferred (every collection keeps codec `none`; writer/domain/schema paths untouched), so full slice 8b acceptance (live enablement) is not yet met.

**Cold profile re-measure (2026-12-30, job 00000884).** `perl scripts/jawnql_bench.pl --db database/jawnos.db --cold-profile --json` on a read-only copy of the live house database (8 collections measured, 7 meet the >=12.5% floor, 6 `enable_candidate`, none enabled): `window_events` 23,589 rows cold/plain 0.3383 (66.2% saved, full 255.66 ms -> projected 56.68 ms), `continent` 144,798 rows 0.5822 (41.8%, 2126 -> 313 ms), `power_bucket` 3,162 rows 0.4526 (54.7%, 140 -> 9.2 ms), `power_sample` 5,149 rows 0.4621 (53.8%, 127 -> 15.1 ms), `agent_step` 15,490 rows 0.7852 (21.5%, 152 -> 30.6 ms), `mcp_calls` 117,242 rows 0.8122 (18.8%, 697 -> 350 ms), `where_calls` 16,635 rows 0.8760 (12.4%, `defer` — under the floor), `webui_latency` 72 rows 0.3866 (61.3%, `do_not_enable` — tiny hot table). Every zone-map pruned scan returned 0 rows with 0 segments decoded at ~0.0001 ms. The numbers match the earlier operator measurement (row growth since 2026-12-29 moves the counts only) and the encoding policy stays decision 14 (`none` default, `zstd` for cold after measurement, lz4 off). The Jawn-Job trailer is left off for this landing; full slice 8b acceptance (live enablement) is not yet met.

**Enablement-policy increment (2026-12-30, job 00000714).** `jawnql-cold` now exposes `ColdPolicy`, `CollectionProfile`, `CollectionReadiness`, `EnablementDecision` and `ColdEnablement`. The recommendation thresholds intentionally match `scripts/jawnql_bench.pl`: fewer than 1,000 rows is `do_not_enable`; otherwise `cold_over_plain <= 0.875` is `enable_candidate`; larger ratios are `defer`. A candidate still cannot enter the registry until operator measurement, typed schema, page compression and the normal SQL read path are all ready; `ColdEnablement::enable` returns the blocked decision otherwise. This lands the per-collection policy path and stable blocker/gate codes with crate tests and `t/jawnql-cold.t` pins, but changes no live writer, schema, SQL planner/exec, service or collection codec. The measured recommendations above therefore remain unchanged: six candidates, one defer, one do-not-enable, and zero live cold segments.

**Measured-candidate increment (2026-12-31, job 00000714).** Selected `power_bucket` as the next measured candidate (3,162 rows, cold/plain 0.4526 in the 2026-12-30 profile). The crate test pins that profile and its blocked-gate behavior. The `jawnql-exec` `cold_scan` adapter now runs `power_bucket` through the normal SQL parser/planner/executor path, including projection, filtering, ordering, NULL/boolean conversion, and delta/tombstone overlay. No House collection is enabled live. The separate synthetic `8b-power-bucket-fixture` auto row records the PowerLog typed-row/cold-profile fixture; the live `8b` row above remains the house measurement. Live registry enablement remains open on the JawnOS::DB/jawnqld write path (00000957/00000954).

**Live enablement increment (2026-12-31, job 00000714).** A fresh `perl scripts/jawnql_bench.pl --db database/jawnos.db --cold-profile --cold-collections power_bucket --json` on a read-only copy of the live house database measured `power_bucket` at 4,083 rows, cold/plain 0.4520 (54.8% saved), full scan 108.53 ms -> projected 7.37 ms and a re-run 99.52 ms -> 4.27 ms (debug-build timing varies; rows, ratio and bytes are stable), pruned scan ~0.0000 ms with 0 segments decoded (0 rows), 734,195 segment bytes in 1 segment, recommendation `enable_candidate`. `ColdEnablement::live()` now evaluates `POWER_BUCKET_LIVE_PROFILE` (4,083 rows, 0.4520) with `CollectionReadiness::all_ready()` and the default policy, and enables exactly `LIVE_COLD_COLLECTION = "power_bucket"`; `ColdEnablement::enabled("power_bucket")` returns the enabled record and no other documented collection (`window_events`, `continent`, ...) enters the live registry. Crate tests pin the profile against the 1,000-row minimum and 0.875 floor and pin the live registry contents; `t/jawnql-cold.t` pins the API. The normal SQL surface round-trip stays pinned by `jawnql-exec`'s `cold_scan` `power_bucket` test (projection, filtering, ordering, NULL/boolean conversion, delta/tombstone overlay) with no change to `cold_scan.rs`. No gate regression: the scorecard's auto block (live `8b` row and the synthetic `8b-power-bucket-fixture` row) is not hand-edited and stays baseline/pending. Residual: the House `PowerLog` writer/domain hook is outside this crate's paths and remains open on 00000714.

**window_events live enablement (2027-01-01, job 00001164).** A fresh `perl scripts/jawnql_bench.pl --db <read-only copy> --cold-profile --cold-collections window_events --json` on a read-only copy of the live house database measured `window_events` at 24,158 rows, 13 columns, cold/plain 0.3385 (66.2% saved), plain payload 8.92 MiB -> cold payload 3.02 MiB (3.06 MiB segment, 1 segment), full scan 599.2 ms -> projected 81.31 ms (debug/unoptimized; rows, ratio and bytes are stable), pruned scan ~0.0001 ms with 0 rows / 0 segments decoded, recommendation `enable_candidate`. `WINDOW_EVENTS_LIVE_PROFILE` (24,158 rows, 0.3385) joins `POWER_BUCKET_LIVE_PROFILE` in `ColdEnablement::live()`; `power_bucket` stays enabled and no other documented collection enters. Crate + service tests and `t/jawnql-cold.t` pins; no budget cell change, no gate regression.

## Pooled VFS phase-1 measurement (decision 25, job 00001132) — 2026-12-31

Prototype measurement with `engine/crates/jawnql-chunk/src/vfs.rs` and
`cargo run --offline --manifest-path engine/Cargo.toml -p jawnql-chunk --example vfs_prototype`
(debug build, this host). Deterministic media/archive tree: 8 files / 7 directories with recent and
cold photos, video-like frames, archive photos, metadata JSONL and duplicate/conflict copies; the
store is unencrypted so the measurement isolates dedupe and compression (slice-8 default chunker,
>=12.5% `Auto` policy).

| measure | value |
|---|---:|
| logical bytes (8 files, 436 chunk refs) | 6.062 MiB |
| unique chunks | 299 |
| unique plaintext bytes | 3.375 MiB |
| stored bytes | 1.211 MiB |
| dedupe saved | 2.688 MiB |
| compression saved | 2.164 MiB |
| total saved | 4.852 MiB (80.0% saved; stored/logical 0.200) |
| leaf cache 4 MiB: fetched / hits / materialized | 299 chunks / 3.375 MiB, 100 hits, 3.875 MiB |
| phone storage / recording floor | 128.000 GiB / 12.800 GiB = min(10%, 20 GiB) |
| reservation: shortfall -> freed / evicted / protected / cached | 0.25 MiB -> 0.251 MiB / 60 chunks / 223 chunks / 3.124 MiB, met |

The phone-space guarantee is the `min(10% storage, 20 GiB)` recording floor: a shortfall is covered by
evicting cold, unpinned, non-recent chunks while recent/pinned/local-only chunks stay cached and
readable offline. `lib/JawnOS/Domain/Archive.pm` and `File.pm` are unchanged (phase 2/3); envelope
encryption overhead and FUSE projection are outside this phase-1 measurement, and the chunk-size
sweep (`256 KiB`/`1 MiB`/`4 MiB`) is job 00001137. Pins: `t/jawnql-vfs.t` and `cargo test -p jawnql-chunk`.

**VFS migration measurement plan (design, job 00001142) — 2026-12-31.** No measurement yet: this is the plan for the migration implementation slice. Record on a representative real media/archive tree from the house archive machine: (1) storage saved — logical bytes vs stored bytes, dedupe saved, compression saved, stored/logical ratio (phase-1 prototype baseline 6.062 MiB -> 1.211 MiB, 80.0% saved; chunk-size sweep ~69% Auto / 50% dedupe-only); (2) scan throughput — files/s and MiB/s for the scanner + 1 MiB-profile chunking + hub chunk puts on a cold tree (cold and warm page cache), archive machine and member, plus a real-video spot check; (3) resume/idempotency — kill the import at a checkpoint mid-tree, measure files/bytes re-processed on resume (target: 0 duplicate chunk puts, only the interrupted file re-read) and a second full pass (target: 0 new chunks, 0 new node revisions); plus namespace node/chunk counts and the VFS-off fallback unchanged. Fill this section and the VFS phase-2/3 cells when the implementation lands.
**PowerLog typed-writer hook (2026-12-31, job 00001136).** `subs::power_log_upsert_bucket` now writes through `JawnOS::DB` on the default jawnql engine: it builds the typed row with `subs::power_log_typed_bucket` (epoch_ms/duration_ms/integer -> integers, reals -> reals, JSON/text preserved), reads the bucket by `uuid`, sends a typed `insert` plan for a new bucket or a typed `update` plan for an existing one, and keeps the SQLite `insert or replace` path when the engine is SQLite or when the jawnql write is refused (the lazy SQLite rollback handle on the same adapter). `t/jawnql-power-cold-fixture.t` pins the typed insert/update plans (bucket_start 1,799,971,200,000 integer, samples 3 integer, battery_avg 49.5 real, plan_seconds JSON text) and the SQLite fallback row. The house-copy measurement stays the 2026-12-31 profile (4,083 rows, cold/plain 0.4520, 54.8% saved, 734,195 segment bytes, 0 pruned rows, `enable_candidate`). Residual: the running jawnqld service still refuses `insert`/`update` IR plans (`SVC_UNSUPPORTED` in `jawnql-service` `ir_query`), so a live daemon-backed end-to-end write falls back to SQLite until the service write opcode and `ColdEnablement::live()` wiring land; the auto block is not hand-edited.
**PowerLog typed-writer hook (2026-12-31, job 00001136).** `subs::power_log_upsert_bucket` now writes through `JawnOS::DB` on the default jawnql engine: it builds the typed row with `subs::power_log_typed_bucket` (epoch_ms/duration_ms/integer -> integers, reals -> reals, JSON/text preserved), reads the bucket by `uuid`, sends a typed `insert` plan for a new bucket or a typed `update` plan for an existing one, and keeps the SQLite `insert or replace` path when the engine is SQLite or when the jawnql write is refused (the lazy SQLite rollback handle on the same adapter). `t/jawnql-power-cold-fixture.t` pins the typed insert/update plans (bucket_start 1,799,971,200,000 integer, samples 3 integer, battery_avg 49.5 real, plan_seconds JSON text) and the SQLite fallback row. The house-copy measurement stays the 2026-12-31 profile (4,083 rows, cold/plain 0.4520, 54.8% saved, 734,195 segment bytes, 0 pruned rows, `enable_candidate`). Follow-up 00001140 lands the service write IR and live ColdEnablement wiring.

**jawnql-service write IR + live ColdEnablement increment (2026-12-31, job 00001140).** `jawnql-service` now accepts `JawnOS::DB` typed `insert`/`update`/`delete` IR plans instead of refusing them with `SVC_UNSUPPORTED`: `ir_query.rs` exposes `WritePlan`, `write_plan_from_json` and `plan_write_changes`, and both embedded handlers apply the row changes (durable handler commits one snapshot transaction). `ColdEnablement::live()` drives `cold_live_enabled`/`maybe_cold_rows`/`cold_roundtrip_rows`, so enabled `power_bucket` rows are validated and re-encoded through a `ColdTable` segment on write and read back through `ColdTable::scan_all`. Tests: `t/jawnql-service.t` pins and crate test `ir_query_write_plans_round_trip_and_cold_power_bucket` (cargo test -p jawnql-service: 100 passed). Live end-to-end on a fresh temp `jawnqld` store: `subs::power_log_upsert_bucket` wrote typed `power_bucket` (samples 3, battery_avg 49.5, bucket_start 1,799,971,200,000), `select * from power_bucket where device = ?` read it back, and a second upsert updated samples to 7 and read back 7 — E2E PASS; SQLite fallback unchanged. The auto block is not hand-edited.

## Pooled VFS phase-2 measurement (decision 25, job 00001134) — 2026-12-31

Phase-2 policy measurement with `engine/crates/jawnql-chunk/src/vfs_pool.rs` and
`cargo run --offline --manifest-path engine/Cargo.toml -p jawnql-chunk --example vfs_phase2`
(debug build, this host; deterministic scenario, unencrypted store).

| measure | value |
|---|---:|
| placement (leaf, `LeafCache` policy, media) | hub authority `hub`; fallback `hub,laptop`; chunk targets `hub,archive,laptop`; archive provider `archive`; recent window 30 days |
| outbox queued | 3 entries, 1.570 MiB (photo 0.500 MiB, video 1.000 MiB, notes 0.070 MiB) |
| offline / battery deferral | 3 deferred; 0 hub files; local outbox readable |
| mains + Wi-Fi sync | 3 synced, 0 conflicts; hub 3 files, 1.500 MiB stored |
| CAS stale conflict | 1 conflict copy `/media/2026-12/IMG_0001.jpg (conflict phone <mtime>)`; hub original preserved |
| leaf retention (recent 30d) | keep 3 (recent 1, pinned 1, outbox 1); evictable 1 (`/archive/cold.jpg`) |
| leaf cold eviction | 78 chunks evicted; recent/outbox readable offline, cold read offline error |
| phone recording floor | 128.000 GiB -> 12.800 GiB = min(10%, 20 GiB); 78 chunks evicted, 384.0 KiB freed, 127 protected, met |

The phone-space guarantee is the same `min(10% storage, 20 GiB)` floor now enforced through `LeafPolicy`
(recent/pinned/outbox protected; cold unpinned, duplicated, non-recent chunks evicted, metadata stays).
`lib/JawnOS/Domain/Archive.pm` and `File.pm` are unchanged; FUSE projection stays phase 3.
Pins: `t/jawnql-vfs.t` and `cargo test -p jawnql-chunk`.

Review fixes (job 00001147): `VfsOutbox::sync` keeps the failing entry and the rest queued on error;
a clean CAS conflict clears the leaf's `local_only` flag (`LeafRetention::classify` no longer keeps it
as outbox); `SyncReport::hub_revisions` carries each synced path's hub revision for the next edit;
`VfsOutbox::with_max_entries` enforces `LeafPolicy::max_outbox_entries` with `VFS_OUTBOX_FULL`; a
second conflict with the same mtime/revision gets a `<name> (conflict <machine> <mtime> 2)` copy
instead of overwriting the first. No measured numbers changed.

## Per-slice scorecard rows

Every slice adds a row with `--slice <n> --record` (the harness replaces the row with the
same slice label). The slice 0 row is the SQLite baseline with the jawnql side pending
(engine starts in slice 1). Slices 1–10 and 0d/6b/8b/11–13 record the same columns from
the same fixtures on copies of the same databases.

The slice 1 row records the SQLite baseline on the same copies: the jawnql
benchmark side needs the `jawnql bench` subcommand, which lands with the query
engine (slice 3; the slice-1 CLI exposes only `store check|compact|backup|
restore|rekey`), so its jawnql cell now records the jawnql bench side below with explicit pending gaps. Slice-1 storage
core measurements (>= 12.5% codec threshold, zero-plaintext, crash/tamper/page
swap recovery, repair/rekey, compact/backup/restore) are pinned by the crate
tests and `t/jawnql-storage-core.t`.

**Slice 3 bench remainder (job 00000899) — 2026-12-30.** `jawnql bench --db PATH --queries FILE --profile NAME --repeat N --writes N --json` now exists (`engine/crates/jawnql-cli/src/bench.rs` dispatching to `engine/crates/jawnql-bench/src/bench.rs`) and emits the `jawnql-bench/1` document `scripts/jawnql_scorecard.pl --compare-sqlite` accepts. `engine/crates/jawnql-bench/src/sqlite.rs` is a std-only read-only SQLite table-file reader (table b-tree leaves/interiors, overflow payload chains, rowid aliases; UTF-8 rowid tables) so the bench loads the database copy's fixture tables, projected to the referenced columns, into typed executor tables. Sample values are resolved in rowid order and `?` placeholders bound as literals; the engine path exercised is `jawnql-sql-parser` parse -> `jawnql-planner::lowering` -> `jawnql-exec::planner::compile_plan` -> `jawnql_exec::execute` over in-memory scan/filter/project/order/limit. Result rows are hashed with the same canonical JSON (`JSON::PP->ascii` byte escaping) and SHA-256 as `scripts/jawnql_bench.pl`, so supported queries match the SQLite hashes byte-for-byte. Metrics carry per-query p50/p95/p99 latency, startup, a durable group-commit write measurement (`DurableTxnStore`; insert/update/delete ops/s, single-commit p50/p95, one fsync per batch), power from `/proc` (CPU/wall/context/disk) and peak RSS. Unsupported shapes are reported as explicit `pending` entries with a `pending_code`/`pending_reason` instead of crashing; `scripts/jawnql_scorecard.pl` folds them into `jawnql_pending_queries`/`*_pending` gates and a pending (not fail) gate status, and the markdown row names the pending gaps and the measured jawnql cells.

Measured on copies of the live databases (2026-12-30, `--repeat 3 --writes 20`, debug build, this host); the auto row above is recorded as slice `3`:

| profile | jawnql query hashes vs SQLite | jawnql max p50 / p95 (SQLite) | startup | peak RSS | CPU / wall | writes insert / update / delete (single-commit p50) |
|---|---|---|---:|---:|---:|---|
| house (372.7 MB copy) | 8 ok / 3 pending, 0 errors: settings_lookup, settings_by_app, settings_like_scan, appointments_by_app, appointments_recent, appointments_json, cache_lookup, websockets_by_app; pending settings_count, appointments_count (aggregates) and appointments_fts (FTS virtual table); websockets_by_app hash differs by unordered LIMIT index-plan order (pending gap) | 750.969 / 808.531 ms (17.189 / 17.581) | 25.05 ms | 117.3 MB | 5,990 / 7,451 ms | 4,792 / 4,804 / 5,251 ops/s (3.279 ms) |
| code_index (258.3 MB copy) | 3 ok / 3 pending, 0 errors: chunk_lookup, chunk_by_path, chunk_scan; pending chunk_count, meta_count (aggregates) and chunk_fts (FTS) | 90.926 / 94.402 ms (0.083 / 1.863) | 0.28 ms | 56.2 MB | 2,770 / 3,259 ms | 6,307 / 6,253 / 6,286 ops/s (3.016 ms) |
| memory_index (2.1 MB copy) | 1 ok / 2 pending, 0 errors: chunk_by_app; pending chunk_count (aggregate), chunk_fts (FTS), and chunk_scan (ORDER BY ts ties follow SQLite's index scan order) | 0.263 / 4.279 ms (0.387 / 4.951) | 0.24 ms | 6.5 MB | 50 / 121 ms | 3,330 / 2,804 / 1,883 ops/s (5.853 ms) |

Pending gaps recorded, not hidden: aggregate functions (`count(*)` lowering refuses `*` arguments), FTS5 MATCH/virtual tables, planner index selection and storage-backed page cursors (the bench table-scans; SQLite uses covering indexes for `websockets_by_app` and `idx_memory_chunk_ts`, so unordered `LIMIT` subsets and ORDER BY ties can differ and are marked `order_unspecified`/`order_ties` as pending gaps), storage-backed UPDATE/DELETE/write parity (the writes metric is the engine's durable group-commit path, marked `partial`), a built jawnql store size comparison (storage marked `pending`; the bench measures the SQLite copy into in-memory tables), and service/store startup (startup measured against the SQLite copy open, marked pending when gaps exist). Correctness is 13/21 fixture query hashes matched with 0 errors and no hash mismatch on a supported ordered query; the gate status is `pending`, never `fail`, for these explicit gaps. `t/jawnql-bench.t` covers the crate tests (SQLite reader, canonical digest, placeholder/sample binding, latency stats); `t/jawnql-scorecard.t` covers the pending-gap gates and real/partial CLI compare flow.

**Slice 3 scorecard row and adapter parity (job 00000940) — 2026-12-30.** The slice 3 row is recorded from `perl scripts/jawnql_scorecard.pl --compare-sqlite --jawnql-bin engine/target/release/jawnql --db house=... --db code_index=... --db memory_index=... --slice 3 --record` against copies of the live house, code_index and memory_index databases: 21/21 query hashes with 0 errors, differential golden (53 dialect cases, 12 probes), jawnql bench 13 measured queries (p50 <= 104.4 ms, p95 <= 161.3 ms), insert 592k ops/s (SQLite 601k), jawnql cpu 13.2 s, peak RSS 114.7 MB, storage pending, gate `pending` for the 10 named gaps (aggregate `count(*)` lowering, FTS5 MATCH/virtual tables, index-plan ordering and storage-backed writes). `lib/JawnOS/DB.pm` gained `tx($callback)` (Mojo::SQLite transaction guard on SQLite, backend `tx` or `begin_work`/`commit`/`rollback` on jawnql) and `t/jawnos-db.t` pins direct-CRUD, transaction and result-shape parity (hashes/arrays/hash/array/columns/rows/last_insert_id/text) against SQLite, including the prepared-plan cache. The slice 3 acceptance audit (job 00000942) records the gate as pending: memory passes (114.7 MB <= 256 MB), while the supported-shape latency ratio (~20x SQLite) is filed as gap job 00000962 and the 10 pending query gaps belong to S4/S5.

**Slice 3 hot-query streaming increment (2026-12-30, job 00000962) — partial.** `jawnql-exec` now executes scan/filter/project/limit/sort chains without materializing and cloning every scanned row: `scan_filter` and `materialize_borrowed` stream borrowed table rows, `Plan::Limit` over `Scan`/`Filter(Scan)`/`Project(Filter(Scan))` stops once offset+count rows are collected, and `eval_scan_predicate` evaluates column-vs-literal comparisons (and AND chains) with SQLite comparison semantics before falling back to `eval_expr_ctx`. Measured on a copy of the live house database (`jawnql bench --profile house --repeat 2 --writes 0`, release build, this host) before -> after p50: `settings_lookup` 22.3 -> 2.1 ms, `settings_by_app` 22.3 -> 2.1 ms, `appointments_by_app` 76.5 -> 7.4 ms, `appointments_recent` 72.0 -> 10.4 ms, `appointments_json` 185.8 -> 2.0 ms, `cache_lookup` 10.2 -> 0.55 ms, `websockets_by_app` 6.5 -> 0.004 ms, `settings_like_scan` 38.7 -> 21.0 ms. The lookup queries are still above SQLite parity (SQLite p50 <= 0.056 ms): the remaining work on 00000962 is index-plan dispatch (catalog indexes and an in-memory/storage index lookup so equality/range lookups avoid the full scan) plus storage-backed page cursors; job 00000962 stays open and no gate regression is recorded.
**Slice 3 streaming aggregate/top-N/LIKE increment (2026-12-30, job 00000962) — partial.** `jawnql-exec` no longer materializes input rows for the aggregate and sort-limit hot paths: `AggregateRows`/`Aggregate` over a scan/filter streams borrowed rows (`streaming_aggregate`), grouping by evaluated keys and keeping only per-group argument values, with `count(<non-null literal>)` (the compiled `count(*)`) counted without per-row argument values; `LIMIT` over `SORT` over a scan/filter (`topn_row_indexes`) compares borrowed sort keys against a retained heap and clones/projects only winning rows, keeping the stable sort's scan-order tie-break; and the scan-predicate evaluator rejects `LIKE`/`GLOB` column-vs-literal rows on the literal prefix before falling back to the general matcher. Measured on copies of the live house/code_index/memory_index databases (`jawnql_scorecard.pl --compare-sqlite`, trunk binary before -> this build after, p50) : `appointments_count` 61.6 -> 3.6 ms, `settings_count` 21.9 -> 0.6 ms, `chunk_count` (code_index) 23.4 -> 0.9 ms, `chunk_count` (memory_index) 0.105 -> 0.008 ms, `settings_like_scan` 28.4 -> 2.1 ms, `chunk_scan` (memory_index) 0.193 -> 0.044 ms, with within-run SQLite/jawnql result hashes matching on a static copy (the one `settings_count` hash drift seen between separate live copies in a later run is copy drift, not a mismatch on the same copy). The equality/range/order lookups that SQLite serves from indexes (`appointments_by_app` ~8.4 ms, `appointments_recent` ~9.7-10.7 ms, `chunk_by_path`/`chunk_lookup` ~3 ms, `settings_lookup`/`settings_by_app` ~1-5 ms) are scan-bound over the in-memory tables and are unchanged within run-to-run noise: closing that remaining gap still needs index-plan dispatch/persistent indexes (and storage-backed page cursors), so parity (ratio_max 1.0) is not yet met and job 00000962 stays open with the scorecard gate `pending` for the same named gaps; no gate regression is recorded.

**Slice 3 index-seek increment (2026-12-30, job 00000962) — partial.** `jawnql-exec` now dispatches scan predicates through a lazily built, per-table sorted single-column index (`seek_subset`/`column_seek_index`): equality seeks (and, for order-insensitive consumers such as the top-N heap and whole-table aggregates, range seeks) binary-search the cached `(key, row)` entries — built once per table+column, NULL keys excluded, bounds by the same `cmp_values` ordering the comparisons use — and the full predicate is still evaluated per candidate, so results (including scan-order restoration for ordered consumers) are unchanged. This serves both direct SQL filters and planner `IndexLookup` plans, which `compile_index_lookup` lowers to seekable equality/range predicates. Measured on copies of the live house/code_index/memory_index databases (`jawnql_scorecard.pl --compare-sqlite --repeat 9`, previous build -> this build, p50; within-run result hashes match except the pre-existing unordered-limit/order-ties pending gaps): `settings_lookup` 1.24 -> 0.001 ms, `appointments_by_app` 8.46 -> 0.001 ms, `cache_lookup` 0.89 -> 0.002 ms, `settings_by_app` 4.56 -> 0.023 ms, `appointments_recent` 10.65 -> 0.087 ms, `chunk_lookup` 3.10 -> 0.001 ms, `chunk_by_path` 3.35 -> 0.006 ms, `chunk_by_app` (memory_index) 0.016 -> 0.005 ms — the seek queries now at or below the SQLite p50 on the same copies. Non-seek paths are unchanged in shape (`appointments_count` 3.6 -> 5.0 ms, `settings_count` 0.6 -> 1.4 ms, `settings_like_scan` 2.1 -> 3.4 ms across repeat-9 runs, still 6-14x better than the trunk baseline recorded above; run-to-run host load moves these by ~2x). Remaining gap to parity: aggregate counts without a seekable predicate still scan (e.g. `appointments_count` ~5.0 ms vs SQLite ~1.7 ms, `settings_count` ~1.4 ms vs ~0.01 ms from its index), `meta_count`/`chunk_fts`/`appointments_fts` stay pending, and a storage-backed persistent index (rather than this in-memory-table cache) is still owed for the service path; job 00000962 stays open and the gate stays `pending` for the same named gaps, with no regression recorded. The same ordered equality seek also serves the sort-without-limit materialization path (`materialize_borrowed`).

**Slice 3 whole-table count fast path (2026-12-31, job 00000962) — latency parity gate passes.** A whole-table `COUNT(*)` aggregate over a bare or filtered scan (every aggregate is `COUNT(*)`, no `GROUP BY`) no longer visits rows for grouping: `whole_scan_count` returns the scan's row count directly when there is no predicate, and counts seekable candidates against the predicate otherwise. Measured on copies of the live house/code_index/memory_index databases (`jawnql_scorecard.pl --compare-sqlite --repeat 5 --slice 3 --record`, release build, this host): `settings_count` 0.70 -> 0.0002 ms (SQLite 0.015), `appointments_count` 2.33 -> 0.0006 ms (SQLite 1.55), `chunk_count` (code_index) 1.09 -> 0.0004 ms (SQLite 0.85), `chunk_count` (memory_index) 0.005 -> 0.0002 ms. Every supported fixture query is now within p50/p95 <= 1x SQLite (`house/query_latency`, `code_index/query_latency`, `memory_index/query_latency` all PASS; jawnql p50 <= 3.85 ms vs SQLite <= 6.59 ms across 17 queries, peak RSS 96.8 MB <= 256 MB). The remaining pending correctness cells are the FTS virtual-table scans (slice 5) and unordered-limit/order-ties/meta gaps, not latency; job 00000962's latency parity acceptance is met and the slice 3 row above is re-recorded.

**Slice 3 count(*) bench table-loading fix (2026-12-31, job 00001022).** `jawnql-bench` no longer skips loading a table whose fixture query references no column (`COUNT(*)`, literal-only filters): `wanted_columns_for` projects one cheap column (the rowid alias or the first schema column) so the table exists in the executor and planner catalog, and a `SELECT *` loads every schema column. This fixes `SELECT count(*) FROM <table>` reporting `EXEC_UNKNOWN_TABLE` through the single-query dual-read adapter fixture and closes the `meta_count` pending gap in the code_index profile; the counted result hash matches the multi-query house profile (132,932 appointments).

**Slice 3 order semantics decision (2026-12-31, job 00001023).** SQL does not define row order for a query without `ORDER BY`, nor among rows tied on its ordering keys, so a hash difference on the `websockets_by_app` (unordered LIMIT) and `chunk_scan` (ORDER BY ts ties) fixtures is not a correctness failure. The engine keeps its deterministic scan/rowid order; the scorecard's `correctness_parity` gate now accepts a hash difference when the row counts agree and the bench flags the query `order_unspecified` or `order_ties` (recorded as `accepted order-unspecified` in the gate detail instead of a pending gap), while a row-count difference remains a failure. Tests: t/jawnql-scorecard.t pins the accepted difference and the row-count failure.

**Slice 10 built-store size measurement (2026-12-31, job 00001026).** `scripts/jawnql_scorecard.pl --jawnql-store [--store-timeout SEC]` measures a built jawnql store per profile: it snapshots the profile database with SQLite's online backup, runs `scripts/jawnql_import_sqlite.pl --normalizer subs::data_catalog_import_normalizer` and `jawnql import-bundle` into a temporary store, and records the store's db + jwal bytes as the jawnql storage cell so `storage_total_bytes` gates against the 0.875 budget (a timed-out or failed step keeps `storage_pending` with the reason in its note). Measured on a copy of the memory_index database: store ratio 0.804 vs SQLite (19.6% saved), `storage_total_bytes` PASS. The 383 MB house copy's Perl importer exceeded a 250 s probe, so house/code_index stay `storage_pending` under the default 120 s timeout until `--store-timeout` is raised or the importer is sped up (a cached or sampled store measurement is the follow-up). Tests: t/jawnql-scorecard.t pins the measured pass and the timeout pending note.

**Slice 4 typed schema migration + live import parity (job 00000953) — 2026-12-30.** The typed migration target is the importer's `typed_schema.sql` (the SQLite seed keeps its VARCHAR columns and cast indexes, because live Perl call sites still query `cast(... as integer)` and only the expression indexes serve them). On an online-backup **copy** of the live house database (114 tables), `perl scripts/jawnql_import_sqlite.pl --source COPY --dest BUNDLE --normalizer subs::data_catalog_import_normalizer` imported 1,001,163 rows (726,607,911 bundle bytes) and `--verify` against the same copy reported `ok` with zero problems across all 114 tables; the generated typed schema retyped 288 columns to native `INTEGER`/`REAL`/`DOCUMENT` and simplified all 23 cast expression indexes (25 cast expressions) to plain columns. Equivalent-results parity for the cast-index shapes is pinned in `t/jawnql-import-sqlite.t` (plain-column queries on a database built from the typed schema return the same rows as the source cast queries), and binary payloads stored as TEXT on the live DB (`cache.data`) are preserved as blob hex so the bundle verifies byte-for-byte. The slice 4 auto row below is recorded from `perl scripts/jawnql_scorecard.pl --compare-sqlite --slice 4 --record` on copies of the same databases; it carries no new jawnql-vs-SQLite speed claim for this Perl/data slice. Follow-up hardening (2026-12-31): `typed_schema_sql` is two-pass (tables first, because sqlite_master orders an index before its table) and simplifies `cast(col as integer|real)` only when `col` was retyped for that table; a cast over a still-VARCHAR column is kept and counted as `cast_expressions_kept`, recorded in the manifest and recomputed by `--verify` (synthetic fixture: `cast(raw_count AS integer)` stays). Seed `database/schema.sql` deliberately stays VARCHAR for compatibility (live Perl queries still `cast()`, only the expression indexes serve them); the typed target stays the importer's `typed_schema.sql`. `t/jawnql-import-sqlite.t` passes (114 assertions). Re-verified on a fresh online-backup copy of the live house database on 2026-12-31 (114 tables, 1,012,670 rows, 734,186,584 bundle bytes): the normalizer import reported `ok` and `--verify` against the same copy reported `ok` with zero problems; the generated typed schema retyped 288 columns and simplified 23 cast expression indexes (25 cast expressions) with 0 casts kept (schema hash `46ff0ff5115867b680b191a8d34c29945deffefb75078581ba38f7874b3cea55`).

**Slice 2 (concurrent writers, job 00000702) — 2026-12-29.** MVCC snapshots, first-committer-wins, serializable validation and group commit (one encrypted WAL append + one `fdatasync` per batch) are landed in `jawnql-txn`/`jawnql-wal` and gated by the crate tests plus `t/jawnql-txn.t` and `t/jawnql-wal-group-commit.t`. Multi-process SIGKILL writer-generation and WAL/checkpoint recovery tests cross the real process boundary; the in-crate group-commit measurement on this host (tmpfs, debug) amortized 2000 commits into 32 fsyncs (~13.4k commits/s), and the one-fsync-per-batch and event-driven zero-idle-wakeup gates are asserted by the tests. The jawnql bench comparison cell stays pending until the slice-3 query engine lands (`jawnql bench`), as for slice 1. One storage-slice crash remainder is now closed (jobs 702/00000811): after a checkpoint recycles the WAL, storage open floors `wal_lsn` at `max(scanned, checkpoint_lsn)`, so a post-recovery WAL-only commit is recovered on the next reopen; the `checkpoint_recycle_reopen_append_is_not_lost` regressions run un-ignored in both `jawnql-txn` and `jawnql-storage` (`t/jawnql-storage-core.t`). The WAL-only and checkpoint-recovery kill tests and the fsync/throughput gate are green with no scorecard regression. Slice-3 storage update (job 00000795): `row.rs` gains the order-preserving `encode_index_key` (scalar types memcmp-ordered; Decimal/Array/Object equality-only fallback) with the storage suite at 32 tests; persistent catalog/DDL/ALTER on the store remains for 703. Slice-6b storage update (job 00000719): `docstore.rs` overflow placement now applies the store compression policy (`Overflow` class, self-describing frames with codec id in the JDoc overflow entry; raw codec 0 otherwise) — storage suite at 42 tests; planner-side index selection remains. Path-index query API (job 00000719): `path_index_lookup`/`path_index_scan`/`path_index_range` over persisted indexes plus `document_keys`/`document_field`/`document_has_field` dynamic-field helpers — storage suite at 43 tests, with lookup→document round-trip verification asserts; the jawnql-bench scorecard cell for docstore/path-index/B+tree remains pending (not buildable in the close-down window).

**Slice 2 write-throughput and power-budget measurement (job 00000847) — 2026-12-30.** `engine/crates/jawnql-bench` now carries the slice 2 measurement (`src/slice2.rs`; `cargo run -p jawnql-bench --bin slice2` prints a `jawnql-bench/1` fragment and exits 1 on a failed budget). On this host (debug build, temp database in `/tmp` tmpfs, 400 commits of 64-byte values, batch 16) the durable group-commit path (`DurableTxnStore`) made 400 commits in 25 batches = 25 fsyncs (1.00 fsync per commit batch), 54.3 ms -> 7,361 commits/s, 16 records / 1,024 payload bytes per average batch, 50 ms process CPU (125 us/commit), 0 context switches. The pure WAL sequencer at the default policy (64 records / 1 MiB) planned 400 records into 7 batches with one sync hook per batch (1.00/batch; planning only, no I/O). A 200 ms idle window spent 0.0 ms CPU, 0 idle wakeups, 0 idle network bytes and one context switch (the sleep entry); `CheckpointPolicy::next_wakeup_ms` is `None` with nothing pending, so the engine arms no idle timer. All slice 2 power gates in `t/fixtures/jawnql-scorecard-budgets.json` pass: fsyncs/batch 1.00 <= 1, idle wakeups 0 <= 0, idle network bytes 0 <= 0, idle CPU 0 ms <= 25 ms; `cargo test -p jawnql-bench` runs the measurements and the gate checks (`slice2::tests::*`). **jawnql-vs-SQLite:** the harness row above is the SQLite baseline on the same fixtures (`insert 624,152 ops/s`, measured as 500 synthetic rows in one transaction with no per-row commit/fsync on tmpfs), which is a different write contract from the jawnql number (one committed transaction per write, group-committed 16 per batch with one encrypted WAL append and one `fdatasync` per batch, debug build); the write-throughput ratio gate (parity on the same 500-row fixture, budget `write_ops_per_sec_ratio_min` 1.0) stays pending the slice 3 `jawnql bench` subcommand, as the row shows (`jawnql pending`). The slice 2 fsync, idle-wakeup and idle-CPU gates are green with no gate regression.

**Slice 5 FTS/BM25 remainder (job 00000705) — 2026-12-29.** Landed the page-layer segment bridge (`engine/crates/jawnql-fts/src/segment_store.rs`, v0.1.7894) and the trigger-free legacy FTS maintenance scaffold (v0.1.7920): `Notes.pm` selects old external-content rows, deletes/reinserts FTS entries and merges updated values; `JAWNOS_FTS_TRIGGER_FREE` / `legacy_fts_trigger_free` gates the default-off trigger drops; `scripts/find_fts_backfill.pl --trigger-free` rebuilds appointments and drops its triggers; `t/jawnql-s5-fts-maintenance.t` covers the helper and backfill. The six live SQLite triggers remain the default until the coordinated `Key.pm` db_insert/db_update/db_delete seam (Fran) and `database/schema.sql` trigger removal (Pedro) land together; exact line-level hunks were sent in board messages #00001668 and #00001669. The native jawnql change-feed/service FTS path, multi-page segment overflow and segment-id/page map, and the Code/Memory/Evaluation index-DB migration remain open; Ted owns the slice-11 Guide/voice call-site boundary. The jawnql bench comparison cell and measured slice-5 scorecard row stay pending: the query/service engine and native FTS cutover are not landed, so no latency, storage or memory number is recorded here. Jawn-Job 00000705 remains open; partial landings leave the job trailer off.

**Slice 5 FTS/BM25 block-max and Notes.pm bridge (job 00000871) — 2026-12-30.** The `jawnql-fts` crate adds `BM25_BLOCK_SIZE`, per-term `BlockMax` summaries, `FtsIndex::block_max(term)` and `search_block_max(query, limit)`, which returns the same hits as `search` while skipping candidates whose block-max score ceiling cannot enter the top `limit`; the crate test `block_max_bm25_matches_search_and_prunes` pins parity, pruning and a segment round trip. `lib/JawnOS/Domain/Notes.pm` adds the native retrieval hooks `$NOTES_FTS_BRIDGE` / `$opts->{'bridge'}` that `notes_fts_search` asks first with `($terms, { limit => N })`, accepting a uuid arrayref and falling through to the SQLite FTS5 path (and its availability check) when it declines. Pinned by `t/jawnql-fts-bm25.t` (15/15, including `cargo test -p jawnql-fts`); landed in d123f6e91 (v0.1.8037). The jawnql-vs-SQLite speed/storage/memory cell for this increment stays pending the slice 3/6 query+service engine and the native FTS cutover, as for slices 1/2/5, so no benchmark number is recorded here; no gate regression.

**Slice 5 SIMD vector rerank (job 00000881) — 2026-12-30.** `engine/crates/jawnql-fts/src/simd.rs` adds runtime-dispatched x86_64 AVX2+FMA kernels for the vector index: `simd::cosine`/`simd::dot` and `simd::backend()` (`avx2+fma` when the host CPU has both features, else the portable scalar path). `VectorIndex::search` runs both the int8-quantized shortlist scoring and the exact rerank through `simd::cosine`, keeping the scalar `cosine` as the parity reference. Crate tests pin scalar parity across odd/short/long lengths and identical top-10 ranking (`cargo test -p jawnql-fts`: 26 passed; `t/jawnql-fts.t` pins the API). On this host `simd::backend()` is `avx2+fma`. The jawnql-vs-SQLite vector search latency/memory cell stays pending the slice 6 service/bench wiring, so no benchmark number is recorded here; no gate regression.

**Slice 5 native FTS maintenance (job 00000881) — 2026-12-30.** `engine/crates/jawnql-fts/src/maintenance.rs` mirrors the six legacy SQLite triggers (`notes_fts_ai/ad/au`, `appointments_fts_ai/ad/au`) on the native `FtsIndex`: `FtsTable`, `FtsChange` (insert/delete/update with the trigger's old/new row shape) and `FtsMaintainer::apply`/`apply_all`; a wrong-width row is refused and `jawncode_index_fts` (no triggers) is not in `FtsTable`. `lib/JawnOS/Domain/Notes.pm` adds `$NOTES_FTS_MAINTAINER` / `$args->{'maintainer'}`: `legacy_fts_maintain` asks it first with `($op, $table, $args)` and skips the SQLite external-content path when it answers. Crate tests pin insert/update/delete parity for notes and appointments and refusal; `t/jawnql-fts-bm25.t` pins both. Still open on 00000881: the atomic schema/default/backfill switch and the Code/Memory/Evaluation index-DB migration; no gate regression.

**Slice 5 quantized vector codec (job 00000881) — 2026-12-30.** `QuantizedVector::to_bytes`/`from_bytes` give the int8 codec (min/step header + one code per dimension; `encoded_len`), and `VectorIndex::serialize`/`deserialize` persist the compact codes-only segment (magic JQVI1, doc id, dimension, header, codes; the rerank vectors are reconstructed from the codes). `VectorIndex::encoded_size`/`f32_size` measure the migration saving: the crate test `vector_index_serialize_round_trips_compact_codes` builds 20 x 128-d vectors and asserts the encoded segment is under a third of the f32 bytes, with codes round-tripping and the top hit preserved. `cargo test -p jawnql-fts`: 32 passed; `t/jawnql-fts.t` pins the API. The jawnql-vs-SQLite latency/memory cell stays pending the slice 6 service/bench wiring; no gate regression.

**Slice 5 vector-index DB migration (job 00000881) — 2026-12-30.** `engine/crates/jawnql-fts/src/vector_migration.rs` adds the crate-side migration of the three machine-local vector index DBs (`run/code_index.db` chunk, `run/memory_index.db` chunk, `run/evaluation_index.db` report): `VectorTable` names each database, table and id column; `VectorRow` carries the SQLite row shape (`doc_id`, `dim`, `pack('f*')` little-endian f32 BLOB); `VectorMigrator`/`migrate_vector_rows` decode valid rows into a `VectorIndex`, refuse a malformed or mixed-dimension row (never truncate), skip a lexical-only `dim = 0` chunk, and report `VectorMigrationReport` (`f32_bytes`, `encoded_bytes`, ratio, saved percent, `meets_threshold` at the decision-14 0.875 floor) for the compact `JQVI1` segment. Crate tests pin the codec, refusal, lexical skip and a 20 x 128-d segment at 2,972 bytes against 10,240 f32 bytes (ratio 0.290, 71.0% saved, under a third); `cargo test -p jawnql-fts` is 37 passed and `t/jawnql-fts-vector-migration.t` pins the API. The Perl query paths (`CodeIndex.pm`, `MemoryIndex.pm`, `EvaluationIndex.pm`) keep reading their SQLite vectors; their call-site switch belongs to slice 11 (Guide/voice call sites, job 00000889), and the trigger-free default/backfill landed with job 00000893. The jawnql-vs-SQLite latency/storage/memory cell stays pending the slice 6 service/bench wiring, so no benchmark number is recorded here; no gate regression.

**Slice 5 Perl vector read seam (job 00000881, partial) — 2026-12-30.** `CodeIndex.pm`, `MemoryIndex.pm` and `EvaluationIndex.pm` now route query-vector decoding through package coderefs. The legacy `pack('f*')` BLOB is unchanged and remains the default; the new `JQV1` row envelope carries the landed `QuantizedVector::to_bytes` layout (f32 min/step + signed int8 codes), with malformed/truncated/codeless envelopes skipped so BM25/lexical fallback continues. `t/jawnql-fts-perl-vector-fallback.t` pins legacy decode, envelope reconstruction, malformed input and all three call sites (39 assertions); `t/91-domain-loader-qa.t` stays green because the seam uses package coderefs rather than new loader-mapped subs. The jawnql-vs-SQLite latency/storage cell is unchanged: no native writer, DB/sidecar switch or service path is enabled yet, so the existing f32 baseline and pending native vector scorecard cell remain; no gate regression was observed in the scoped Perl tests.

**Slice 5 native FTS change feed and jawncode migration (job 00000881) — 2026-12-30.** `engine/crates/jawnql-fts/src/maintenance.rs` adds `FtsChangeFeed`/`OwnedFtsChange` change-feed wiring on top of `FtsMaintainer`: row writes are recorded with owned field values (a wrong-width row is refused at record time and never queued), and `drain` folds each rowid's queued changes to their net trigger effect (insert+update to an insert of the latest values, insert+delete to nothing, update+delete to a delete of the first old row, delete+insert to an update, in first-touch rowid order) and applies the survivors, reporting `FtsFeedReport` recorded/coalesced/applied/refused counts. `FtsTable::JawncodeIndex` migrates `jawncode_index_fts` — which had no triggers and was maintained explicitly by the jawncode path — as the same row operations over `(name, words, desc, app, grp, surfaces)` keyed by rowid, completing the `notes_fts`/`appointments_fts`/`jawncode_index_fts` maintainer set at crate level; the Perl `AgentTools.pm` call sites and the slice-11 index call-site switch (job 00000716) are unchanged. Crate tests pin insert/update/delete cancellation, latest-value folding, delete+insert replacement, wrong-width refusal, and notes/appointments/jawncode feed parity; `cargo test -p jawnql-fts`: 41 passed (37 before this increment); `t/jawnql-fts-bm25.t` pins the feed, report and jawncode table. The jawnql-vs-SQLite core FTS latency/storage/memory cell stays pending the slice 6 service/bench wiring, as for the earlier slice-5 rows, so no benchmark number is recorded here; no gate regression.

**Slice 5 native FTS content migration (job 00000881) — 2026-12-31.** `engine/crates/jawnql-fts/src/fts_migration.rs` migrates the three legacy FTS5 tables' content rows (`notes_fts` `(text, app)`, `appointments_fts` `(app, file, notes)`, `jawncode_index_fts` `(name, words, desc, app, grp, surfaces)`) into the native `FtsIndex`: `FtsMigrationRow`, `FtsMigrator`/`migrate_fts_rows` index each content row under its rowid, refuse a wrong-width row, replace a re-offered rowid and report `FtsMigrationReport` (table, documents, distinct terms via `FtsIndex::term_count`, postings, `JQFTS1` segment bytes); a migrated index returns the same hits and scores as the trigger-maintained one (`cargo test -p jawnql-fts`: 45 passed). `Notes.pm::legacy_fts_old_rows` with no filter now selects every content row in rowid order for that migration. The jawnql-vs-SQLite core FTS latency/storage cell remains pending the slice 6 service/bench wiring (the slice-3 bench table above still lists `appointments_fts`/`chunk_fts` as pending query gaps), so no benchmark number is recorded here; no gate regression.

**Slice 5 native FTS maintenance index set and change-feed hook (job 00000881) — 2026-12-31.** `engine/crates/jawnql-fts/src/maintenance.rs` adds `FtsIndexSet`: one `FtsIndex` and one `FtsChangeFeed` per `FtsTable`, the single write-path owner the service/exec seam drives — `record`/`record_owned` queue a row change against its table (wrong width refused, never queued), `drain`/`drain_all` fold and apply each table's changes to that table's own index, `apply` takes a single change directly, `migrate` builds a table's index from its legacy content rows through `fts_migration`, and `search`/`report`/`document_count` read one table without touching the others. `lib/JawnOS/Domain/Notes.pm` adds the native change-feed hook `$NOTES_FTS_FEED` / `$args->{'feed'}`: every `legacy_fts_maintain` insert/update/delete is normalised to the trigger's old/new row shape (`{ op, table, fts, rowid, old, new }` in column order) and handed to the feed without skipping the SQLite path; a dying feed cannot fail the write, and a change a native maintainer already answered is not also recorded. Crate tests pin per-table draining, folded updates, migration and direct single changes (`cargo test -p jawnql-fts`: 49 passed); `t/jawnql-fts-bm25.t` pins the index set and the feed hook. The jawnql-vs-SQLite core FTS latency/storage cell remains pending the slice 6 service/bench wiring, so no benchmark number is recorded here; no gate regression.

**Slice 5 FTS5 virtual-table scan support (job 00001024) — 2026-12-31.** `engine/crates/jawnql-fts/src/fts_scan.rs` adds the data layer for lowering `SELECT ... FROM <fts> WHERE <fts> MATCH ?` to the native index: `parse_fts5_schema` reads a `CREATE VIRTUAL TABLE ... USING fts5(...)` statement (columns, `content=`, `content_rowid=`, `tokenize=`) and returns `None` for any non-fts5 statement; `FtsScanIndex::build` indexes content rows by rowid ascending (postings stay sorted for phrase matching) and refuses a wrong-width row (`FTS_SCAN_FIELD_COUNT`); `scan(query, limit)` returns matching rows in rowid scan order — the order a bare FTS5 `MATCH ... LIMIT n` returns — `ranked` gives the BM25 order, and `column_value` projects `rowid` or an indexed column; an unparseable MATCH query is reported as `FTS_SCAN_QUERY`, never silently empty. Crate tests pin the schema parser (`notes_fts`, `chunk_fts`, preread quoted/UNINDEXED columns, non-fts5 refusal), scan/ranked order, phrase/AND/OR matching, refusal and the empty table (`cargo test -p jawnql-fts`: 52 passed); `t/jawnql-fts.t` pins the module. Partial slice-5 gap progress: the SQL lowering into the plan and the bench's shadow-table content loading (the `appointments_fts`/`chunk_fts` scorecard cells stay pending) are the next increment; no benchmark number is recorded here; no gate regression.

**Slice 5 FTS5 virtual-table wiring (job 00001047) — 2026-12-31.** `jawnql-planner/src/lowering.rs` now lowers `MATCH` to `Plan::Search { kind: Fts, query }` (`apply_where`); `jawnql-exec` compiles and executes `PlanNode::Search` over a lazily cached `FtsScanIndex` built from the FTS table's content rows and content rowids (rowid ascending order for a bare `MATCH ... LIMIT n`, with the content rowid projected when the query reads `rowid`), and `jawnql-bench` parses the FTS5 schema from `sqlite_master.sql`, loads the `content=` table or `<name>_content` shadow rows with their rowids (`TableSchema.sql`, `LoadedTable.rowids`, `Table::with_rowids`) and runs the FTS fixture queries instead of marking them `VIRTUAL_TABLE` pending. On copies of the live databases the three FTS fixture queries return the same rows/hashes as SQLite FTS5: `appointments_fts` (house, 7 rowids) and `chunk_fts` (code_index and memory_index, 10 ids each). Debug-build latency is still above the SQLite FTS baseline (`appointments_fts` 28 ms, `chunk_fts` 74 ms), so the FTS correctness cells are closed while the search latency row and the generic `query_latency` gate handling for ok FTS queries stay a follow-up; crate tests `lowers_fts_match_to_a_search_node` and `fts_match_executes_over_the_native_scan_in_rowid_order` plus `t/jawnql-exec.t`, `t/jawnql-planner.t`, `t/jawnql-bench.t` pin it; no gate regression in the test suite.

**Slice 5 FTS scan latency and scorecard search budget (job 00001095) — 2026-12-31.** The FTS scan path is faster and its ok `kind=fts` queries no longer trip the generic `query_latency` gate. `jawnql-fts`: a one-token phrase returns `term_docs` directly, multi-token phrase position lookup binary-searches the doc range in `phrase_in_doc`, `add_document` keeps each term's postings sorted for out-of-order adds, and `FtsScanIndex::scan` walks the sorted matched docids with a rowid binary search (honouring its `limit`). `jawnql-exec`: `Plan::Search` execution shares `search_matched_rows`, and `Plan::Limit` over `Search` (or `Project` over `Search`) pushes the limit/offset into the scan so only the needed rows are materialised. `scripts/jawnql_scorecard.pl` excludes `kind=fts` queries from `query_latency` (they are recorded on the search row above). Measured debug-build p50 on copies of the live databases (same rows/hashes): memory_index `chunk_fts` 0.34 -> 0.02 ms, code_index `chunk_fts` 74.1 -> 1.77 ms, house `appointments_fts` 28.7 -> 3.21 ms. FTS latency is still above SQLite FTS5 parity, so the search cell remains measured (not gated) until a parity budget lands; tests: `out_of_order_adds_keep_postings_sorted_and_single_term_phrases_match`, the exec `fts_match_executes_over_the_native_scan_in_rowid_order` limit/offset case, `t/jawnql-scorecard.t`, `t/jawnql-exec.t`, `t/jawnql-fts.t`; no gate regression.

**Slice 5 FTS search latency parity budget (job 00001103) — 2026-12-31.** The slice-5 "budgets met" item for FTS is closed: `t/fixtures/jawnql-scorecard-budgets.json` gains a `search` budget (`latency_p50_ratio_max` and `latency_p95_ratio_max` 1.0), `scripts/jawnql_scorecard.pl` records a `search_latency` gate for `kind=fts` queries (pass when both ratios <= the budget, fail otherwise; absent when no FTS query ran), and the generic `query_latency` gate keeps excluding FTS queries. `FtsScanIndex::scan` walks a single-term query's sorted postings directly (stopping at the limit) instead of collecting every matching doc; `jawnql-exec`'s `Table` caches `rowids_sorted` at build time (no per-query sortedness scan over content rowids); `FtsIndex::search`/`search_block_max` precompute `avgdl`, per-term `idf` and a doc-range term frequency via `partition_point` on the sorted postings (replacing the per-candidate full-posting filter), and `term_doc_tfs` no longer re-sorts the already-sorted postings. Release build (`cargo build --release -p jawnql-cli`, v0.1.8385+, dev host) on copies of the live databases, repeat 25, writes 0: jawnql/SQLite p50 and p95 ratios `appointments_fts` (house) 0.10/0.11 (0.0040/0.0051 ms vs 0.0379/0.046), `chunk_fts` (code_index) 0.05/0.05 (0.0028/0.0049 ms vs 0.061/0.0939), `chunk_fts` (memory_index) 0.07/0.08 (0.0054/0.0086 ms vs 0.0761/0.114) — all within parity with matching result hashes. Tests: `bm25_precomputed_matches_the_reference_formula_and_block_max_order`, `t/jawnql-scorecard.t` (search budget pins plus a synthetic FTS5 pass/fail compare), `t/jawnql-fts.t`, `t/jawnql-exec.t`; no gate regression.

**Slice 5 SQL FTS5 auxiliary surface (job 00001112) — 2026-12-31.** `jawnql-planner`/`jawnql-exec`/`jawnql-functions` now serve the SQL FTS5 surface the call sites use: `bm25(<fts>)` returns the negated BM25 score (SQLite sign; `ORDER BY bm25(<fts>)` ascending ranks best first), `snippet(<fts>, col, before, after, ellipsis, tokens)` and `highlight(<fts>, col, before, after)` highlight the matched terms from the MATCH query, `MATCH` is pushed onto the FTS side of a `JOIN ... ON rowid = ...` (the `notes_fts`/`appointments_fts` call-site shape), `CREATE VIRTUAL TABLE ... USING fts5(...)` becomes a catalog table, and `INSERT INTO <fts>(<fts>) VALUES('optimize')` is accepted as an engine-native no-op (the native index is maintained on change). `t/fixtures/jawnql-scorecard-queries.json` gains the call-site-shaped `appointments_fts_ranked` FTS query (`JOIN ... ORDER BY bm25(appointments_fts) LIMIT 80`); `scripts/jawnql_sql_corpus.pl` reclassifies `fts_match`/`fts5_ddl`/`virtual_table`/`fts_bm25`/`fts_snippet` as `implemented` and `fts_optimize` as `engine`. Execution tests: `fts_join_orders_by_bm25_over_the_join_rowid` and the extended `fts_match_executes_over_the_native_scan_in_rowid_order`; lowering test `lowers_fts5_ddl_optimize_and_join_match`. No latency budget change (job 00001103's search budget stands).

**Slice 11 Guide/voice retrieval call-sites (job 00000716) — 2026-12-29.** The derived-store retrieval paths are `MemoryIndex.pm::memory_index_query` (with `_memory_index_live_batch`, `_memory_index_embed_cached`, `_memory_index_schema`), `CodeIndex.pm::code_index_query`, and `Notes.pm::notes_fts_search` (the FTS maintenance path owned by slice 5); `Semantic.pm`, `SemanticIndex.pm`, `Guide.pm` and `Query.pm` are the remaining Guide/voice call paths. The target is thin jawnql retrieval clients over the native hybrid API (BM25 + quantized vectors + structured filters) keeping private/sealed/tombstone visibility exclusions, pointers/excerpts then live-row read-back, change-feed freshness and no second full copy. No call-site code landed this increment: the Perl-callable retrieval path is still in flight — the jawnql-service IR query envelope/transport (slice 6, v0.1.7927/v0.1.7932) awaits the query-core executor, and the `DBD::JawnQL`/Minion socket driver (slice 9) is a skeleton; the jawnql-fts hybrid query exposure and the `Notes.pm` trigger/FTS seam stay with Julia (slice 5) and the service/query owners (coordination #00001452/#00001690). Next once the client is callable: an adapter behind the existing index interface, the first thin call-site migration with `t/jawnql-*.t` coverage, and the retrieval scorecard row. Job 00000716 stays open without the Jawn-Job trailer; remainder named per the slice workflow.

**Slice 11 Perl retrieval bridge and structured filters (job 00000716) — 2026-12-30.** `SemanticIndex.pm` adds the Perl retrieval API seam: `jawnql_retrieval_service_set`/`_get` (one injectable coderef, mirroring `jawncode_service_lookup_set`), `retrieval_filter_items` (shared structured filters `uuid`/`app`/`type`/`action_kind`/`from`+`to`/`app_allow`/`visible_app`), `retrieval_service_query` (bridge call with per-index pointer/excerpt normalization and fallback) and one-call `retrieval_search` (merge by score, dedupe `index + pointer`, one limit). All three `*_index_retrieve` seams prefer the bridge and fall back to the local index query on decline or raise, keeping the live-row read-back and privacy exclusions; `t/2295-jawnql-retrieval-seam.t` pins the bridge, filters and merge. The native jawnql-service hybrid retrieval body + socket/FFI bridge, the Manager-side raw sites, the standalone index DB migration and change-feed freshness, the leaf/hub lookup split and the retrieval latency/memory scorecard row stay open; no jawnql-vs-SQLite retrieval latency cell is measured yet, so no benchmark number is recorded here and job 00000716 stays open without the Jawn-Job trailer.

**Slice 11 bridge live-row read-back (job 00000716) — 2026-12-31.** Bridge answers in the retrieval seam now get the same live-row read-back as local queries: `memory_index_retrieve` re-reads each bridge pointer through `_memory_index_live_batch` (hidden, private-app, sealed, tombstoned and missing records dropped; title/excerpt/ts/when refreshed from the live row), and `code_index_retrieve` re-reads each bridge pointer against the live checkout through one shared live-item helper (missing file dropped, excerpt refreshed from the live lines; job/message record missing dropped). `t/2295-jawnql-retrieval-seam.t` is 67/67, including a live-note refresh/drop case and a temporary checkout code case. No jawnql-vs-SQLite retrieval latency cell is measured yet, so no benchmark number is recorded and job 00000716 stays open (native service hybrid body + socket bridge, Manager raw sites, standalone index DB migration/change-feed, leaf/hub lookup and scorecard row remain).

**Slice 11 Manager retrieval call-site migration (job 00000716) — 2026-12-31.** The remaining raw Manager retrieval sites read through the retrieval seam: `Manager::help_search`'s by-meaning fallback (`lib/JawnOS/Manager/Part01.pm`) calls `memory_index_retrieve` instead of `memory_index_query` (native jawnql bridge when installed, local memory index otherwise, same apps/first/last/next summary from the pointer items), and the Coding agent's code sense in `coding_execute` (`lib/JawnOS/Manager/Part29.pm`) calls `code_index_retrieve` with `repo => coding_repo()` so bridge and local hits share the missing-file drop and excerpt refresh. `t/1434-memory-index.t` 54/54, the `t/1197-coding-tools.t` code-action subtest passes, and `t/2295-jawnql-retrieval-seam.t` stays 67/67. No jawnql-vs-SQLite retrieval latency cell yet; job 00000716 stays open (standalone index DB migration + change-feed freshness, leaf/hub lookup split, retrieval latency/memory scorecard row, native service hybrid body).

**Slice 11 leaf/hub lookup split (job 00000716) — 2026-12-31.** `retrieval_search` carries the leaf/hub split: `recent_ms`/`now` withholds memory hits older than the recent local window (static code/help items without `ts` stay) and reports `withheld`; a `hub` coderef is called as `('deep', $text, %opts)` when a hit was withheld, the list is short of the limit, or `deep => 1` asks for it, and hub hits pass `retrieval_filter_items` then merge by score/dedupe by `index + pointer` with `hub_asked` reported. `t/2295-jawnql-retrieval-seam.t` is 76/76 (window, hub call, merge/dedupe/filter, deep => 1). No retrieval latency/memory cell measured yet; job 00000716 stays open (standalone index DB migration + change-feed freshness, retrieval latency/memory scorecard row, native service hybrid body).

**Slice 11 retrieval freshness signal (job 00000716) — 2026-12-31.** `retrieval_search` with `freshness => 1` reports each local index's maintenance state without changing the query: `memory` (`ok`, `stale` from `memory_index_due`, `built_at`, `indexed_watermark`, `source_watermark`), `code` (`ok`, `stale` from `code_index_due`, `chunks`, `commit`) and `semantic` (`ok`, cadence `stale`, `built_at`, `model`); the option is stripped from seam/bridge opts since the native bridge owns change-feed maintenance. `t/2295-jawnql-retrieval-seam.t` is 85/85. No retrieval latency/memory cell measured yet; job 00000716 stays open (standalone index DB migration/change-feed, retrieval latency/memory scorecard row, native service hybrid body).

**Slice 11 local retrieval measurement (job 00000716) — 2026-12-31.** Local Perl fallback retrieval measured on a copy of the live record index (`run/memory_index.db`, 282 chunks / 2.09 MB, lexical backend because the nomic embedder API key is unset here; `code_index.db` 64,319 chunks / 309.96 MB, `semantic_index.json` 2.11 MB): 10 representative queries x 3 passes (first discarded, 20 scored) in a fresh Perl process gave `memory_index_query` 20/20 ok p50 30.7 ms / p95 268.6 ms and `memory_index_retrieve` (seam + pointer/live read-back) 20/20 ok p50 32.9 ms / p95 152.3 ms; process PSS 57.0 MB / VmHWM 67.2 MB including Perl boot and Domain load. Local memory-index baseline only: the native jawnql-service hybrid BM25 + quantized retrieval cell and code/semantic hybrid timings stay pending the service retrieval body; no gate regression and job 00000716 stays open.

**Slice 11 native retrieval latency/memory measurement (job 00001096) — 2026-12-31.** The native retrieval path was measured on the derived-index fixture imported from the live local indexes (`scripts/jawnql_import_retrieval.pl --root ~/jawnos --write`: 64,618 `retrieval_index` rows = memory 237 + code 63,953 + semantic 428, 30.4 MB JSONL; `--dry-run` and write rows match) and on its memory+semantic subset (665 rows). Text-only queries (the local embedder credential is unset here, so no dense query vector is sent and the vector modality is not exercised). Method: `cargo run --release -p jawnql-service --example retrieval_bench -- PATH.jsonl 10 3` (10 representative queries across memory/code/semantic x 3 passes, first discarded, 20 scored; process VmHWM/VmRSS after load). In-process `RetrievalStore` (the service store behind `Opcode::Retrieval`) on the full derived corpus: load 2,828.9 ms, VmHWM/VmRSS 221.2 MB, overall p50 265.6 ms / p95 5,365.8 ms (0 errors, 172 hits); per `index` filter memory p50 383.6 / p95 6,183.8 ms, code 295.7 / 4,095.2 ms, semantic 117.2 / 2,701.8 ms. On the 665-row memory+semantic subset: load 12.9 ms, 4.7 MB, p50 0.009 ms / p95 0.076 ms. End-to-end `Opcode::Retrieval` over a real `jawnqld` (release binary, `--device-class desktop`) on 10 memory rows: daemon VmRSS/VmHWM 4.3 MB, socket p50 0.046 ms / p95 0.084 ms (20 scored, 4 hits). The daemon push stopped at 12 rows: every `Commit` `Put` to `retrieval_index` rewrites the whole `retrieval_index_meta` manifest in one transaction and the 13th row exceeds the durable page (`TXN_BATCH_TOO_LARGE: transaction writes need 8462 bytes, page holds 8148` at 7,611 bytes of row JSONL), so the derived corpus could not be imported end-to-end through the socket then (fixed by job 00001100 below). SQLite baseline: the recorded local memory-index baseline is p50 30.7 ms / p95 268.6 ms (`memory_index_query`) and p50 32.9 / p95 152.3 ms (`memory_index_retrieve`); code and semantic local baselines are not measured (pending). The full-corpus native search is slower than the memory baseline because `RetrievalStore::search` asks the index for every candidate (`usize::MAX/4`), `RetrievalIndex::search` excerpts every candidate before sorting, and the `index`/`action_kind` filters apply after the ranked scan. Latency parity is NOT met, so no latency budget cell is added; a follow-up job covers excerpting only the top candidates and applying the index filter before the scan. Memory: 221.2 MB peak is under the 256 MB desktop budget but over the 96 MB leaf budget; the 10-row daemon was 4.3 MB. No gate regression; the slice 11 retrieval latency/memory scorecard row is recorded (budget status in `t/fixtures/jawnql-scorecard-budgets.json` `retrieval`), and the parent 00000716 keeps the standalone index DB migration/change-feed items open.

**Slice 11 durable retrieval import fix (job 00001100) — 2026-12-31.** Removed the per-Put `retrieval_index_meta` manifest rewrite that refused at row 12 with `TXN_BATCH_TOO_LARGE`: each `retrieval_index` Put is its own collection row and `load_retrieval_index` scans `retrieval_index` on open (a legacy manifest row is still read when the collection is empty). Importing the derived corpus over the socket into a fresh release `jawnqld` pushed 65,088 rows (30.4 MB JSONL) in 22 s (~2,960 rows/s), database 509 MB (one 8 KB page per row Commit), and reopening took 2.5 s (65,024 page cache misses) before serving status. `daemon_cli.rs` integration test `daemon_imports_more_than_a_page_of_retrieval_rows_and_reopens` and crate test `durable_retrieval_index_imports_many_rows_beyond_one_page_and_reopens` pin the import/reopen; `t/fixtures/jawnql-scorecard-budgets.json` `durable_import_limit` note updated. No budget cell changed; follow-up 00001101 remains for search latency.

**Slice 11 native retrieval latency fix (job 00001101) — 2026-12-31.** Fixed the hot path measured by job 00001096: `RetrievalIndex::search` now applies `index`/`action_kind` in the candidate filter (`DocMeta` and `RetrievalQuery` carry them), scores matching docs with a per-query precomputed BM25 pass (`fast_bm25_scores`: corpus avgdl plus per-term IDF and doc->tf maps once instead of `FtsIndex::bm25` rebuilding `term_docs`/rescanning postings per candidate), ranks and truncates to `query.limit` before building hits (uuid clone + excerpt only for the returned hits), and `RetrievalStore::search` passes the filters and a top-`want` limit instead of `usize::MAX/4`; the duplicate per-doc text map in `RetrievalIndex` was dropped (excerpts read `FtsIndex`'s stored fields). Re-measured with the same `retrieval_bench` example on a fresh import of the derived indexes (65,040 rows: memory 237 + code 64,375 + semantic 428; the live code index grew 422 rows since the before run on 64,618 rows): before (job 00001096) p50 265.6 ms / p95 5,365.8 ms, VmHWM 221.2 MB; after p50 5.795 ms / p95 9.579 ms, VmHWM 204.9 MB, load 3,458.9 ms (20 scored, 0 errors, 172 hits; per-index memory p50 4.175 / p95 8.214 ms, code 4.725 / 13.977 ms, semantic 4.354 / 9.249 ms). The 665-row memory+semantic subset: p50 0.008 ms / p95 0.033 ms, 4.5 MB. Against the recorded SQLite memory-local baseline (p50 30.7 / p95 268.6 ms) the full-corpus ratios are p50 0.189 and p95 0.036, so the retrieval latency parity cell is MET and recorded in `t/fixtures/jawnql-scorecard-budgets.json` (`retrieval.budget`); memory 204.9 MB is under the 256 MB desktop budget but still over the 96 MB leaf budget. Code/semantic SQLite local baselines remain pending (not measured); text-only queries (no query vector) and the durable import limit (follow-up 00001100) still apply. The separate `FtsIndex::bm25/search` precompute is Riker's job 00001103; the retrieval path no longer depends on it.
**Slice 11 packed retrieval import measurement (job 00001113) — 2026-12-31.** `Opcode::Retrieval` op 2 (`RETRIEVAL_IMPORT`) sends a batch of JSONL lines; `DurableHandler::retrieval_import_lines` validates every line first, then packs rows together into each durable page up to the page payload budget (one commit/page for many rows instead of one page per row). `scripts/jawnql_import_retrieval.pl --socket` batches 256 rows / 256 KiB per request, and `DBD::JawnQL` adds `jawnql_retrieval_import`. Measured on the live derived indexes (`retrieval_index.jsonl`: 65,505 rows, 30.9 MB, this host, release build): `retrieval_import_bench PATH DB` imported 65,505 rows in 3.09–3.49 s (18,763–21,196 rows/s) into 4,640 packed pages, database **38.0 MB** (was 509 MB for 65,088 rows at one page per row — ~13.4x smaller) and reopened with **4,640 page-cache misses** (was 65,024); reopen wall time is ~2.31–2.65 s because the in-memory retrieval-index rebuild over 65k documents now dominates the page scan. Over the socket into a fresh release `jawnqld`, the script imported 65,513 rows in 14.6 s wall (including reading the three source indexes and building the JSONL) with 4,752 pages and a **38.8 MB database + 135 KB WAL**. Tests: `retrieval_wire::tests::import_*`, `embedded::tests::durable_retrieval_import_packs_rows_into_few_pages_and_reopens`, `memory_retrieval_import_serves_search_and_refuses_bad_rows`, `t/jawnql-retrieval-import.t`, `t/jawnql-service.t`. No latency/storage budget cell changed (the retrieval latency/memory rows stay as recorded by 00001101/00001096); follow-up for a lazy or persisted in-memory index on reopen is noted in the docs/jawnql.md entry.

**Slice 11 leaf retrieval index memory budget (job 00001119) — 2026-12-31.** Following decision 20, a leaf keeps only the recent local index window plus pins and asks the hub for deep lookups. `scripts/jawnql_import_retrieval.pl` gains `--leaf-window-ms MS`, `--leaf-now MS` and `--leaf-pin index:pointer` (repeatable): leaf mode emits only rows with a record time (`ts > 0`) inside `[now - MS, now]` plus the pinned rows, leaving static code/semantic rows (`ts = 0`) and older records to the hub. Measured on the live derived indexes with a 90-day window (cutoff 1790994716720): kept 175 memory rows (0 code, 0 semantic; dropped 62 memory + 64,869 code + 428 semantic = 65,359 rows; 95,442-byte JSONL); `retrieval_bench` after the job 00001101 fix: load 5.3 ms, VmHWM/VmRSS 3.4 MB, p50 0.005 ms / p95 0.029 ms (20 scored, 0 errors, 18 hits). The leaf memory cell is MET (3.4 MB <= 96 MB) in `t/fixtures/jawnql-scorecard-budgets.json` (`retrieval.budget.memory_leaf`, with the full measurement in `retrieval.leaf_window_measurement`); the full 65,040-row corpus (204.9 MB) stays the hub/desktop store (desktop 256 MB pass). Pinned by `t/jawnql-retrieval-import.t` (recent row + pins kept, static code/semantic dropped) and `t/jawnql-service.t` pins.
**Slice 11 lazy retrieval index load (job 00001133) — 2026-12-31.** Follow-up to 00001113: `DurableHandler::open` no longer rebuilds the in-memory `RetrievalStore` from the durable `retrieval_index` collection; the first retrieval search/import/remove/index access loads it once (`ensure_retrieval_loaded`; `retrieval_loaded` exposes the state), so open/status and non-retrieval work do not pay the 65k-document tokenization. Measured on the same 65,505-row / 30.9 MB corpus with the release `retrieval_import_bench`: import 4,629 ms (14,150 rows/s), 4,640 packed pages, database 38.0 MB; reopen (open only) **148.7 ms** with 4,640 page-cache misses (was 2.31–2.65 s), `loaded_after_open=false`; first use (index build) **2,933.7 ms** once with 0 additional page misses, then search works. The cold-reopen trade is now explicit: open/status is bounded, and the first retrieval request pays the one-time rebuild. Tests: `embedded::tests::durable_reopen_defers_retrieval_load_until_first_use`, the existing import/change-feed/reopen/delete/search tests, `t/jawnql-service.t` pins. No budget cell changed.

**Slice 13 native jawncode close-out (job 00000723) — 2026-12-29.** The in-crate acceptance is verified on trunk: capability compile golden parity (`golden_fixture_matches_shared_canonical` vs `CapabilityLang.pm`), closed VM and structured `when`/`every`/schedule parity (shared `vm_*` cases vs `JawncodeVm.pm`), whole emitted-registry compile and JDoc rows (`compile_registry`/`registry_index_rows` over the four `perl/gb` registries; 339 unique registry rows by name), in-process store/search plus the one-call `lookup_best` (`CapabilityRegistry` with the Perl scoring weights, `to_fts_fields()`/`search_text()` serialisation helpers), and write-gate/allow-list closure (`write_capability_requires_confirmation`, `JC_NOT_ALLOWED`; no arbitrary evaluation). Gates: `cargo test -p jawnql-jawncode` 20/20 including the new `whole_registry_lookup_best_returns_plan`, and `t/jawnql-jawncode.t` through the test gate. Lookup latency measured in-crate: ~55-67 ms/lookup over the 339-row registry (debug build, this host) before the folded-field cache, and ~1.3 ms/lookup (1333 us, debug build, 339 rows) after caching each row's folded fields and token sets on insert with invalidation on upsert by name (job 00000834; `folded_scorer_cache_matches_refolding_and_survives_upsert` pins exact score parity and identical results before/after an upsert); the release/service latency and memory bench cell stays pending the slice 5/6 service+FTS wiring, as for slices 1/2/5/11, so no bench comparison is recorded here. Emitted-registry golden parity (job 00000787): `t/fixtures/jawnql-jawncode-emitted.canonical` pins the Perl compiler's canonical IR for the four checked-in `perl/gb` registries (343 capabilities) and the crate test `emitted_registry_matches_shared_canonical` requires `compile_registry` to render the same lines, with `registry_index_rows` carrying that IR and one sha256 source hash per file; the crate's `cargo test -p jawnql-jawncode` is 22/22 with it. Tick cadence parity landed with it (job 00000786): `tick_enabled`/`tick_cadence`/`tick_interval`/`tick_next`/`tick_due` mirror `JawncodeTick.pm`'s pure scheduler helpers, pinned by 76 shared cases in `t/fixtures/jawnql-jawncode-tick-cases.txt`; `cargo test -p jawnql-jawncode` is 23/23. The exact remainder outside the crate (service/store wiring in `jawnql-service`, FTS/vector rows in `jawnql-fts`, read/program lowering to query IR, Guide/voice one-call lookup at the service boundary) is named in `docs/jawnql.md` decision 24; Jawn-Job 00000723 remains open without the trailer.

**Slice 13 native program compiler (job 00000723) - 2026-12-30.** `jawnql-jawncode` compiles `(program …)` forms at parity with `CapabilityLang.pm` (`ProgramDef`/`ProgramStep`/`ProgramArg`, `compile_source`/`compile_programs`, effect least-upper-bound and fingerprint propagation) with golden parity in `t/fixtures/jawnql-jawncode-programs.{jawncode,canonical}`; the closed VM runs compiled programs through `Vm::run_program` (when gate, host/allow-list, `let`/`$result` bindings, fallback/optional/retry); `cargo test -p jawnql-jawncode` 29 passed and `t/jawnql-jawncode.t` 141 assertions. No gate regression; the in-crate one-call lookup latency number stays the job 00000834 figure (~1.3 ms/lookup debug after the folded-field cache) and the service-side program-step execution/latency cell remains pending slices 5/6.

**Slice 13 jawncode lookup wire — `Opcode::Jawncode` (job 00000723) — 2026-12-31.** `engine/crates/jawnql-service/src/jawncode_wire.rs` adds the wire bodies for the Guide/voice one-call lookup on `Opcode::Jawncode = 15`: request `[u8 version=1][u8 op=1][u16 query_len][query][u8 flags][optional surface][optional app][optional f32 vector][u32 limit]`, reply `[u8 found]` or `[u8 1][name][i64 score][canonical plan IR][row ir]`; `encode_/decode_jawncode_lookup` and `encode_/decode_jawncode_reply` refuse truncated, unknown-version, unknown-op, unknown-flags and trailing-garbage bodies (`SVC_BAD_FRAME` / `SVC_UNSUPPORTED`). `jawnql-service` adds the opcode, the `ServiceHandler::jawncode` default (`SVC_UNSUPPORTED`), `PeerHandler` forwarding, the transport client `jawncode_lookup`, and `MemoryHandler`/`DurableHandler` support over `JawncodeIndex::lookup_best_native` with registry seeding from source text or change-feed JSONL (`jawncode_add_source`/`jawncode_apply_jsonl`/`jawncode_remove`). `cargo test -p jawnql-service`: 63 passed (including `jawncode_wire::tests` and the `Jawncode=15` test through `ServiceCore`); `t/jawnql-service.t` pins the opcode, codec, transport method and contract doc (`docs/jawnql-service.md`). Partial slice-13 progress: the daemon starts with an empty capability registry (persisted store wiring, program-step execution and the Perl/AgentTools call sites remain); the service-side lookup latency/memory cell stays pending that wiring, so no benchmark number is recorded here; no gate regression.

**Slice 13 jawncode registry persistence (job 00000723) — 2026-12-31.** `jawnql-service` embedded handlers now wire the change feed into the capability registry: a `Commit` `Put` to `jawncode_index` (key = capability name, value = the emitter JSONL row) upserts the registry and native `JawncodeFtsIndex`, a `Commit` `Delete` removes the capability from both, and every `jawncode_index` commit rewrites the durable `jawncode_index_meta` manifest (`rows`, every row's JSONL in name order). `DurableHandler` rebuilds the registry and native index from that manifest on open (`load_jawncode_index`), so the one-call `Jawncode` lookup answers identically after a reopen; `MemoryHandler` applies the same Put/Delete in memory. `cargo test -p jawnql-service`: 65 passed (including the durable reopen persistence test); `t/jawnql-service.t` pins the handler tests. Partial slice-13 progress: program-step execution and the Perl/AgentTools call sites remain; the `jawnqld jawncode --socket PATH --query TEXT` ops subcommand exposes the same lookup to a shell wrapper (end-to-end `ops_cli` test); no service-side lookup latency/memory benchmark is recorded yet; no gate regression.

**Slice 13 closeout — native jawncode lookup latency/memory row (job 00001099) — 2026-12-31.** Verified against `docs/jawnql.md` decision 24 and job 00000723 on `origin/working` v0.1.8382: `cargo test -p jawnql-jawncode -p jawnql-service --release` green (jawnql-jawncode 29, jawnql-service 91 unit + 2 jawnqld + 5 daemon_cli + 8 ops_cli), `t/jawnql-jawncode.t` and `t/jawnql-service.t` green. Measured on this host, release build: the one-call `lookup_best` over the whole emitted registry's 339 rows takes **412 us/lookup** (50 warm repetitions, `whole_registry_lookup_best_returns_plan`; the test's print hard-codes the word `debug`, the binary was built with `--release`) and the test process peak RSS is **8.0 MB** (`/usr/bin/time -v`, including the test harness); the earlier debug figure was ~1.3 ms. Both sit well inside the global memory budget (256 MB desktop / 96 MB leaf) and there is no separate lookup budget in `t/fixtures/jawnql-scorecard-budgets.json`. Pending cells, recorded honestly: there is no `jawnql-bench` slice-13 profile, so the end-to-end daemon-socket (`jawnqld jawncode`) lookup latency, the durable-store program-step latency and their peak RSS are not measured here; correctness for those paths is pinned by the `ops_cli` `jawncode_subcommand_serves_the_one_call_lookup` and the service handler tests. The leaf-recent / hub-full capability-index split named in decision 24 is not landed and is follow-up job 00001102. No gate regression.
**Slice 9 call-site integration closeout audit (job 00001098, Data) — 2026-12-31.** Audited on origin/working at v0.1.8379 against job 00000709's acceptance: `database_grabber`/`db_*` helpers and direct CRUD — PASS (`lib/JawnOS/Domain/Key.pm:715` opens through `JawnOS::DB->house_connection(dbfile/engine/jawnql_socket)`; `JawnOS::DB` `insert`/`update`/`delete` lower to direct typed CRUD plans on the jawnql engine at `lib/JawnOS/DB.pm:171-207` and delegate to SQLite on the default fallback; prepared-plan cache in the adapter). Direct callers — PARTIAL: scripts direct 33 -> 8 (DBI 34 -> 11, Mojo 6 -> 3; the 8 are documented keeps: `app_migrate` on-phone, `db_integrity`/`db_maintenance` VACUUM, mention-only/module-list entries), sqlite3 CLI sites shimmed by DBD::SQLite API calls and `scripts/jawnql_query.pl` (VACUUM CLI, Doctor cross-version compare, on-phone `app_migrate`, mkosi kept), Minion has the DB-backed `Minion::Backend::JawnQL` over Queue=11 (bodies 1-8) plus the Archive `minion_grabber` switch, desktop Python uses `jawnql_client.py` (jawnql-first/fallback). `docs/jawnql-sites.md` now: scripts 8 direct (DBI 11, Mojo 3), lib 130 (DBI 16, Mojo 117), perl 4, desktop 1, total 143; CLI sites 8; Minion/queue 4. lib entries: adapter/driver (`DB.pm`, `DBD/JawnQL.pm`), `dbi:JawnQL` connects (`AgentTools`, `SemanticIndex`), documented DBD::SQLite API shims (`Backup`, `Doctor`, `Records`, `manager_configure5`), pure-core read-only settings fallbacks (`ClaimMessages`, `PrivacyFilter`), separate index DBs (`CodeIndex`, `MemoryIndex`, `EvaluationIndex` — slice 11/5), the Coding `sql` tool's read-only DBI open (`Manager/Part29.pm:4682`), and 117 files that only `use Mojo::SQLite` for types. Dual-read/parity (slice 10): 10/10 typed-row parity on a fresh house copy (`jawnql bench --rows`, job 00000957 v0.1.8320), `ROW_EXPORT_PENDING` closed; `database_engine=jawnql` opt-in (`JAWNOS_DATABASE_ENGINE=jawnql` + `JAWNOS_JAWNQL_SOCKET`) with SQLite fallback and rollback drill in `docs/install.md`; default still SQLite; default flip and SQLite runtime removal remain slice 10 (00000957/00000710). Budgets — PENDING: the auto rows for slices 3/4 (2026-12-31) are jawnql-vs-SQLite with pending gaps and `gate: pending`; jawnql storage pending; slice-4 jawnql p50 37.9 ms vs SQLite 8.5 ms. No passing slice-0 speed/power/storage row exists yet, so the acceptance budget gate cannot be certified here. Tests: `t/jawnos-db.t`, `t/jawnql-db-adapter.t`, `t/jawnql-dbd-skeleton.t`, `t/jawnql-s9-sesh-check.t`, `t/jawnql-minion.t`, `t/jawnql-query-cli.t`, `t/jawnql-dualread.t`, `t/jawnql-sites.t` — 8 files, 659 assertions, PASS; full suite not rerun for this docs-only closeout (a jawnjs suite blocker was active on the trunk during the audit). **Verdict: acceptance NOT fully met — 00000709 stays open.** Gaps: remaining lib direct DBI/DBD::SQLite callers (Coding `sql` tool, index DBs, pure-core/shims to document or migrate) tracked by gap job 00001104; slice-0 budgets and default cutover by slice 10 (00000957/00000710).

<!-- jawnql-scorecard:auto:start -->








| Slice | Date | Engine | Correctness | Speed | Writes | Storage | Power | Memory | Gate |
|---|---|---|---|---|---|---|---|---|---|
| 0 | 2026-12-29T20:43:29Z | sqlite baseline (jawnql pending) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (46 dialect cases, 12 probes) | p50<=4.842 ms, p95<=6.236 ms | insert 613561 ops/s | code_index 246.4 MB, house 346.2 MB, memory_index 2.1 MB, compression 27/27 >=12.5% | cpu 230 ms, ctx 0, disk 0.0 MB | peak RSS 38.0 MB | pending |
| 1 | 2026-12-29T22:30:44Z | sqlite baseline (jawnql pending) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (46 dialect cases, 12 probes) | p50<=6.596 ms, p95<=10.057 ms | insert 568951 ops/s | code_index 246.4 MB, house 348.3 MB, memory_index 2.1 MB | cpu 310 ms, ctx 0, disk 0.0 MB | peak RSS 20.7 MB | baseline |
| 7 | 2026-12-30T00:16:50Z | sqlite baseline (jawnql pending) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (46 dialect cases, 12 probes) | p50<=14.508 ms, p95<=21.196 ms | insert 308088 ops/s | code_index 246.4 MB, house 344.2 MB, memory_index 2.1 MB | cpu 430 ms, ctx 0, disk 0.0 MB | peak RSS 20.9 MB | pending |
| 6b | 2026-12-30T03:01:25Z | sqlite baseline (jawnql pending) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (46 dialect cases, 12 probes) | p50<=5.617 ms, p95<=9.763 ms | insert 572055 ops/s | code_index 246.4 MB, house 347.1 MB, memory_index 2.1 MB | cpu 290 ms, ctx 0, disk 0.0 MB | peak RSS 20.7 MB | baseline |
| 2 | 2026-12-30T15:54:26Z | sqlite baseline (jawnql pending) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (53 dialect cases, 12 probes) | p50<=6.036 ms, p95<=8.584 ms | insert 624152 ops/s | code_index 246.4 MB, house 351.8 MB, memory_index 2.1 MB | cpu 310 ms, ctx 0, disk 0.0 MB | peak RSS 20.8 MB | pending |
| 8b | 2026-12-30T20:23:47Z | sqlite baseline (jawnql pending) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (53 dialect cases, 12 probes) | p50<=13.742 ms, p95<=26.646 ms | insert 536493 ops/s | code_index 246.4 MB, house 355.1 MB, memory_index 2.1 MB | cpu 490 ms, ctx 0, disk 0.0 MB | peak RSS 20.9 MB | baseline |
| 3 | 2026-12-31T17:10:52Z | jawnql vs sqlite (pending gaps) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (53 dialect cases, 12 probes); pending gaps (3): chunk_fts(jawnql=pending), appointments_fts(jawnql=pending), chunk_fts(jawnql=pending) | p50<=9.352 ms, p95<=13.784 ms; jawnql p50<=4.043 ms, p95<=6.383 ms (18 queries) | insert 303979 ops/s; jawnql insert 311492 ops/s | code_index 310.0 MB, house 365.1 MB, memory_index 2.1 MB, jawnql storage pending | cpu 130 ms, ctx 0, disk 0.0 MB; jawnql cpu 3160 ms, ctx 0, disk 0.0 MB | peak RSS 20.9 MB; jawnql peak RSS 96.8 MB | pending |
| 4 | 2026-12-31T03:43:37Z | jawnql vs sqlite (pending gaps) | 21/21 query hashes, errors 0, corpus available (6530 statements, 24 unsupported assigned); differential golden (53 dialect cases, 12 probes); pending gaps (6): chunk_fts(jawnql=pending), meta_count(jawnql=pending), appointments_fts(jawnql=pending), websockets_by_app(unordered-limit), chunk_fts(jawnql=pending), chunk_scan(order-ties) | p50<=8.541 ms, p95<=8.700 ms; jawnql p50<=37.919 ms, p95<=39.650 ms (17 queries) | insert 142906 ops/s; jawnql insert 304146 ops/s | code_index 309.6 MB, house 356.1 MB, memory_index 2.1 MB, jawnql storage pending | cpu 90 ms, ctx 0, disk 0.0 MB; jawnql cpu 3820 ms, ctx 0, disk 0.0 MB | peak RSS 21.1 MB; jawnql peak RSS 120.5 MB | pending |
| 8b-power-bucket-fixture | 2026-12-31T17:33:10Z | sqlite baseline (jawnql pending) | 3/3 query hashes, errors 0, corpus pending | p50<=0.944 ms, p95<=0.944 ms | insert 42367 ops/s | house 0.2 MB | cpu 0 ms, ctx 0, disk 0.0 MB | peak RSS 16.9 MB | baseline |
<!-- jawnql-scorecard:auto:end -->

## Gate policy and maintenance

- Run the scorecard as part of every slice's verification (`scripts/jawnql_scorecard.pl
  --compare-sqlite --json`); a regression beyond the budget fails the slice. Add new
  fixture queries (FTS/vector/Guide, cold segments) to the profiles rather than creating
  a second benchmark, and update the budget fixture when the owner agrees a new budget.
- Fixed fixtures, warmed runs and nearest-rank percentiles keep noise visible; record the
  median of the report, not a best-of run, and re-measure the live snapshot before/after
  migration (slice 10).
- Correctness is the first gate: a speed win with a hash mismatch is a failure. Error
  parity matters even for statements expected to fail.
- This document, `docs/jawnql-format.md` and the fixtures are the single home for the
  measurement contract; slices link here instead of restating numbers.

**Slice 6 service/FFI ops boundary (job 00000706 + 00000865) — 2026-12-30.** The
C ABI now carries the daemon/ops boundary for the Perl/Python adapters:
`jawnql_ffi_service_status` (status metrics over the socket),
`jawnql_ffi_service_backup`/`jawnql_ffi_service_restore` (online daemon
backup/restore with the decoded report JSON; a restore onto the live database
path is still refused with `SVC_RESTORE_LIVE_DB`) and `jawnql_ffi_doctor`
(offline integrity check with the 32-byte house key; `quick` 0 is the verify
form). No service-crate edits; `engine/crates/jawnql-ffi` depends on
`jawnql-service`. Pins: `t/jawnql-storage-ffi.t`, `t/jawnql-ffi-artifact.t`,
`t/jawnql-service.t`, `t/jawnql-storage-cli.t`, and the crate tests (6 lib,
`tests/service_ffi.rs` in-process `jawnqld` status/backup/restore/doctor round
trip, 2 `tests/store_ffi.rs`). No new perf row: the FFI boundary is an adapter
over the measured service/storage paths; the release/service lookup bench cell
remains pending as elsewhere.


**Slice 6b JSON column migration and JDoc coercion (job 00000867) — 2026-12-30.** The
appointment JSON columns (`data`, `formulas`, `measures`, `options`, `duties`, `taxes`)
are declared `DOCUMENT` in `database/schema.sql`; `DataCatalog` classifies those names
and a declared `DOCUMENT` type as `native_type => 'document'` (the import normalizer
keeps the SQLite storage class so row parity holds), and `DataQuery` gains
`data_query_is_jdoc`/`data_query_document_value`/`data_query_document_json` to coerce
JDoc bytes, JSON text and Perl values. Pins: `t/12-schema.t`, `t/666-data-catalog.t`,
`t/667-data-query.t`, `t/jawnql-import-sqlite.t`. No new measured jawnql row: the
jawnql bench side of the slice 6b scorecard cell remains pending, as elsewhere.
**Closure audit (job 00000719, 2026-12-30, v0.1.8177):** the engine/schema part of
slice 6b re-verified green (`t/jawnql-jdoc.t`, `t/jawnql-format.t`,
`t/jawnql-functions-json1.t`, `t/jawnql-planner-path-index.t`,
`t/jawnql-storage-core.t`, `t/jawnql-differential.t`); the remaining measured jawnql
cell for docstore/path-index/B+tree is child gap job 00000926 (slice 6b row above
stays SQLite baseline until it lands).

**Slice 6b jawnql-bench measurement (2026-12-30, job 00000926, branch `agent/jawnql-s6b-bench`).**
`engine/crates/jawnql-bench/src/slice6b.rs` (`run_slice6b`/`check_slice6b`) and
`src/bin/slice6b.rs` measure canonical JDoc encode/decode, docstore put/read/path
reads with off-page overflow, the persisted storage path index and the B+tree index
over encoded keys, emitting a `jawnql-bench/1` document with a `slice6b` section
(real timings/bytes/peak RSS; `JAWNQL_SLICE6B_DOCS` default 64, `JAWNQL_SLICE6B_PAYLOAD`
default 4096). Measured on this host (debug build, tmpfs, 64 docs x 4096-byte
compressible payload): JDoc encode 0.017 ms/doc and decode 0.0053 ms/doc
(round-trip verified), 271084 raw JDoc bytes into a 16384-byte committed store
file (compression ratio 16.55), docstore put 1.66 ms/doc, full read 1.21 ms/doc,
path read 0.032 ms/doc, path index 64 entries (build 0.038 ms/doc, exact lookup
318 us, prefix scan 349 us, range 376 us), B+tree 64 entries (build 0.0065
ms/entry, lookup 142 us, hit verified), peak RSS recorded in the document's
`power.peak_rss_bytes`. Hard checks: `check_slice6b` / the bin exit 1 on any
round-trip/lookup failure; pinned by the `jawnql-bench` crate test and
`t/jawnql-scorecard.t`. The slice 6b table row above stays the SQLite baseline
cell; the automated `--compare-sqlite --slice 6b --record` pass over a live DB
copy remains for the scorecard harness.

**Testability check (2026-12-30 ~19:38 EST, job 00000785 final slice, trunk
`bdc22d750`): PASS.** Run on current trunk for tonight's increments
(785 parser/planner/exec, 783 service auth):

- `cargo test -p jawnql-sql-parser -p jawnql-planner -p jawnql-exec -p jawnql-service`
  — all suites green (exec 39, planner 34, service 55+7+7+5+2 across its
  test binaries, parser 7 unit + 6 dialect; 0 failures).
- `perl scripts/jawnql_differential.pl --check` — ok: SQLite baseline
  matches `t/fixtures/jawnql-differential.json` (53 cases, 5 error cases,
  12 schema probes).
- `perl scripts/run_tests.pl t/jawnql-scorecard.t t/jawnql-differential.t`
  — PASS, 2 files / 240 assertions.

Gap recorded honestly: no new measured jawnql scorecard row was recorded
in this check — the `--compare-sqlite --record` bench pass over a live DB
copy (repeat/writes sampling against the release CLI) was not rerun
tonight; the last measured slice 3 cell remains the bench remainder row
above (13/21 supported query hashes match, 0 errors). The testability
verdict above covers correctness/differential evidence for tonight's
increments, not fresh speed/power/storage measurements.

**Slice 9 lib direct DBI/Mojo::SQLite gap (job 00001104) — 2026-12-31.** The Coding `sql` tool (`lib/JawnOS/Manager/Part29.pm`) now opens the live house database read-only through `JawnOS::DB->new(dbfile => $db)->dbh` with `PRAGMA query_only = ON` and the 2 s busy timeout instead of a direct `DBI->connect`, and 106 lib files drop the unused `use Mojo::SQLite;` type import (70 `Controller/*`, 35 `Manager/Part*` including Part29, `Manager.pm`; `Manager/Part05.pm` keeps it until the pre-existing `t/440-completed-stop-row.t` trunk failure is fixed). `docs/jawnql-sites.md` regenerated from `scripts/jawnql_sites.pl`: lib direct SQLite files 130 -> 24 (DBI 16 -> 15, Mojo::SQLite 117 -> 11), total direct files 143 -> 37; the remaining lib sites are documented intentional keeps (adapter/driver, separate index DBs, pure-core read-only fallbacks, DBD::SQLite backup/replay shims). No speed/power/storage benchmark cell changes; the inventory and adapter pin tests (`t/jawnql-s9-sesh-check.t`, `t/jawnql-sites.t`, `t/1197-coding-tools.t`, `t/54-manager-split.t`) pass with no gate regression.


**Pooled VFS chunk-size sweep (job 00001137) — 2026-12-31.** `engine/crates/jawnql-chunk/examples/chunk_size_sweep.rs` (release build, this host) chunked a deterministic 24 MiB media-shaped blob (60% incompressible pseudorandom frames, 40% repeated headers/zero padding/ramps) stored twice as an identical duplicate file (48 MiB input) at the VFS design's candidate profiles plus the crate default:

| profile | chunks (2 files) | unique | mean / median / p95 KiB | store MB/s | stored KiB | saved (Auto) | saved (dedupe only) |
|---|---:|---:|---:|---:|---:|---:|---:|
| default (~4 KiB avg) | 6,448 | 3,224 | 7.6 / 3.9 / 30.7 | 366.3 | 15,221 | 69.0% | 50.0% |
| 256 KiB target | 120 | 60 | 409.6 / 357.8 / 1,024.0 | 438.3 | 15,336 | 68.8% | 50.0% |
| 1 MiB target | 24 | 12 | 2,048.0 / 2,348.6 / 3,144.9 | 728.2 | 15,307 | 68.9% | 50.0% |
| 4 MiB target | 6 | 3 | 8,192.0 / 4,317.7 / 16,384.0 | 788.4 | 15,309 | 68.9% | 50.0% |

Storage saved is flat across profiles (~69% Auto with the >=12.5% threshold; 50% dedupe alone on the identical duplicate) while chunk/manifest count falls ~5x per target step and throughput rises. Recommended VFS chunk profile: **1 MiB target (min 256 KiB, mask `0xFFFFF`, max 4 MiB)** — 728 MB/s vs 438 MB/s for 256 KiB with 5x fewer manifest entries; the 4 MiB target's 16 MiB max quadruples range-read/prefetch amplification for +8% throughput, so it stays an archive/hub option. Pinned by `engine/crates/jawnql-chunk/tests/chunk_size_sweep.rs` and `t/jawnql-chunk-size-sweep.t`; chunking/storage measurement only, no latency budget cell change, no gate regression.

**Pooled VFS phase-1 verification (job 00001143) — 2026-12-31.** Fresh re-run on origin/working v0.1.8432 (3f2b80862): `cargo test --offline -p jawnql-chunk` green; the `vfs_prototype` and release `chunk_size_sweep` examples reproduced every deterministic row above exactly (299 unique chunks / 1.211 MiB stored / 4.852 MiB saved 80.0%; leaf 299 fetched / 100 hits / 3.875 MiB; floor 12.800 GiB with 60 evicted / 223 protected / 3.124 MiB cached; sweep counts, size distributions and stored KiB identical for all four profiles). Only throughput MB/s moved with concurrent host load (79.1/395.1/204.1/397.4 vs recorded 366.3/438.3/728.2/788.4), so the 1 MiB recommendation stands on the stable counts/manifest and 4 MiB amplification rows. Verdict: accepted, no gap; see docs/jawnql.md Pooled VFS phase 1 verification.

**VFS phase 3 remainder (job 00001170) — 2026-12-31.** Partial implementation increment, no new performance measurement: `engine/crates/jawnql-service/src/vfs.rs` adds the service-side VFS framing (`VFS_OPCODE_TAG = 17`, wire version 1, `VfsRequest`/`VfsResponse` codec) and `VfsService` over `VfsClient` with caller identity, shun refusal `SVC_SHUNNED`, `vfs_root` visibility/owner-mode checks, CAS commit outcomes and xattr ops; 3 service tests pass (`cargo test -p jawnql-service --lib vfs::`). `scripts/jawnos-vfsd.pl --check` reports the dependency-free `fuse` feature, `/dev/fuse`, rootless `fusermount3` and the pending session ring. Remainder: `Opcode::Vfs` registration in the daemon Core/transport, the real FUSE session ring and live laptop per-op/4 GiB/seek/write-commit measurement, synced xattr document storage, Backup/IDE app paths. The VFS phase-3 row above stays the implementation baseline.
**VFS phase 3 seam, FUSE dispatcher and media path (job 00001148) — 2026-12-31.** Implementation increment, no host FUSE performance measurement yet: `engine/crates/jawnql-chunk/src/vfs_client.rs` adds the `VfsClient` seam over `PooledVfs` (resolve/readdir/open/read/write/commit CAS/rename/unlink/mkdir/xattr/statfs, `vfs_root(path_id, owner_app, collection, visibility)` visibility/owner/mode checks, `SVC_SHUNNED` refusal, exclusive materialize lease, 1 MiB range fetch + next-4 prefetch, symlinks/hardlink `EXDEV`, `user.jawnos.<key>` xattrs) and the photo/video app path (`/apps/photos`, collection `media`); `vfs_fuse.rs` behind the new `fuse` feature maps the low-level FUSE 3 ops to the seam with POSIX errno mapping (`ENOENT`/`EACCES`/`EXDEV`/`ENOTSUP`/`EBUSY`) and a rootless `fusermount3`/`/dev/fuse` mount check (default build stays dependency-free). Tests: `cargo test -p jawnql-chunk` 40 passed (default) and 42 passed with `--features fuse`; `t/jawnql-vfs.t` pins the seam, schema, FUSE feature gate and media path. The phase-3 projection estimates above stay design estimates; a live laptop FUSE session measurement is the remaining acceptance item.
**VFS phase 3 projection cost estimate (design, job 00001139) — 2026-12-31.** Phase-3 prep estimates (no projection prototype measured in this increment; the chunk-size sweep is job 00001137, resolved 1 MiB target): Linux FUSE 3 low-level mount ~20–40 µs per callback (~0.1–0.2 s FUSE CPU overhead for a 4 GiB sequential read at 1 MiB chunks; cold reads hub-fetch dominated + next-4 prefetch; random seek 1–2 chunk fetches); Windows ProjFS placeholder ~50–100 µs per callback with hydration range reads; Android DocumentsProvider pipe-backed streaming ~1–2 ms metadata plus network/pipe-bound range reads (no 4 GiB materialization; FUSE unavailable without root). Recommendation: FUSE 3 first on laptop/desktop, ProjFS second on Windows, DocumentsProvider streaming on phone; materialize-on-read + commit-on-write with an exclusive lease is the fallback for POSIX-sensitive tools (those paths stay `/local` by default). xattr/hardlink shape: only `user.jawnos.<key>` xattrs on a synced optional `xattrs` node document (≤255-byte names / ≤64 KiB total), other namespaces ENOTSUP; hardlinks refused EXDEV/ENOTSUP with a `vfs_hardlink` alias table as the reserved follow-up. Details in docs/jawnql.md decision 25 Phase 3 preparation design; pinned by t/jawnql-vfs.t. No budget gate changed.

**Pooled VFS per-collection compression policy (job 00001141) — 2027-01-01.** `engine/crates/jawnql-chunk/examples/compression_policy.rs` (release build, this host, VFS 1 MiB chunk profile, deterministic fixtures, 16 MiB blob-size argument) measured the per-collection `Auto` (lz4, >=12.5% threshold) vs `Raw` stance through `CompressionPolicies`/`store_blob_with`:

| case | collection | stance | input MiB | stored MiB | saved | chunks | raw chunks |
|---|---|---|---:|---:|---:|---:|---:|
| media-shaped fixture (duplicate pair) | `media` | Auto | 32.00 | 9.90 | 69.0% | 9 | 0 |
| media-shaped fixture (duplicate pair) | `media-raw` | Raw | 32.00 | 16.00 | 50.0% (dedupe only) | 9 | 9 |
| compressible archive text | `archive` | Auto | 8.00 | 1.04 | 87.0% | 2 | 0 |
| compressible archive text | `archive-raw` | Raw | 8.00 | 8.00 | 0.0% | 2 | 2 |
| pure pseudorandom media | `media` | Auto | 4.00 | 4.00 | 0.0% (stored raw) | 5 | 5 |

Policy recorded: default `Auto` for every VFS collection (including `media` and `archive`), `Raw` only as a measured per-collection override; incompressible chunks miss the >=12.5% threshold and stay raw (no storage growth). Deterministic media-shaped/text fixtures only; a real-media spot-check remains a phase-3 acceptance item. Pinned by `engine/crates/jawnql-chunk/tests/compression_policy.rs` and `t/jawnql-compression-policy.t`; no latency budget cell change, no gate regression.


**VFS migration Perl seams part A (job 00001149) — 2026-12-31.** Feature-gated (`vfs_migration_enabled` / `$subs::VFS_MIGRATION_BACKEND` put_file/resolve/list) Archive.pm and Backup.pm seams; off by default so the direct-folder/archive paths are unchanged. Archive transfer jobs and `archive_send_file` put via `/archive/<location>/<relative>`, `archive_file_path` resolves through VFS with the `-e` fast path and manifest fallback kept, and `backup_verify_retained` lists snapshots through `/machines/<name>/Backups` and `/archive/backup/Backups` with glob fallback. No measurement row until the part B scanner import (job 00001151) lands; docs/jawnql.md migration design section updated; pinned by `t/jawnql-vfs-migration-seams.t`.

**Pooled VFS migration import scanner (job 00001151) — 2027-01-01.** `engine/crates/jawnql-chunk/examples/vfs_import_scan.rs` (release build, this host, deterministic 8-file / 12.00 MiB media/archive fixture in 6 location subfolders, 5 local-only files skipped, VFS 1 MiB chunk profile, Auto compression) measured the read-only content-hash scanner:

| measure | value |
|---|---:|
| fixture | 13 files seen, 8 imported, 5 local-only skipped, 6 location subfolders |
| logical / stored | 12.00 MiB logical, 10.00 MiB unique plaintext, 5.46 MiB stored (ratio 0.455) |
| saved | 2.00 MiB dedupe + 4.54 MiB compression = 54.5% saved |
| chunks / nodes | 9 unique chunks, 1 chunk deduped, 8 file + 10 dir nodes |
| throughput | 61.1 files/s, 91.6 MiB/s, 131 ms |
| second full pass | 8 processed, 0 written, 8 idempotent, 0 new chunks, 0 new node revisions |
| resume | stop after 4 files (checkpoint every 3, last photo/IMG_0001.jpg): skipped 3, processed 5, re-read 1 file |
| shunned machine archive | refused, 0 files (`shunned machine archive: import refused (decision 21)`) |

Deterministic fixture only (no private house media); a real media/archive tree measurement and the Perl seam switch (job 00001149) stay follow-ups. Pinned by `engine/crates/jawnql-chunk/tests/vfs_import_scan.rs` and `t/jawnql-vfs-migration.t`; no latency budget cell change, no gate regression.

**jawnql-bench schema probes and real rowids (job 00001160) — 2027-01-01.** `engine/crates/jawnql-bench/src/bench.rs` `build_catalog` now adds every real `sqlite_master` table from the SQLite copy (not only the tables the fixture references) to the planner `Catalog`, so the schema-probe shims (`sqlite_master`, `pragma_table_info`, `pragma_index_list`, `pragma_table_list`) see the full schema instead of synthesising 0 rows; referenced tables keep their projected columns and virtual tables stay out (their columns come from the module arguments). Verified with the built `jawnql bench` on a synthetic database: `select count(*) from sqlite_master`, `select name from pragma_table_info('appointments') order by cid` (3 columns) and `select 1 from pragma_table_info('remote_machines') where name='backup_quota'` (1 row) all return `ok` (the pragma probes previously returned 0 rows). Loaded non-virtual tables now use `Table::with_rowids(..., loaded.rowids)` instead of `Table::new` so `rowid` and `group_concat(rowid)` see the real SQLite rowids rather than the 1..N row index. Crate test `catalog_includes_unreferenced_tables_for_schema_probes` and source pins in `t/jawnql-bench.t`; no budget cell change. Remainder: the SQLite reader still reads only `type='table'` from `sqlite_master`, so views (`steps_daily`, `steps_in_session`, `steps_per_session`) and indexes are not yet in the bench schema map and `sqlite_master` lists only tables (not SQLite's full table+index+view count); a follow-up job covers reading and registering views/indexes.

**GROUP BY output order and order-allowance (2026-12-31, job 00001159, Tom Paris).** Without an ORDER BY, SQLite returns GROUP BY groups sorted by the group key (its grouping b-tree). `jawnql-exec` now sorts group output with `cmp_values` in both `streaming_aggregate` (`engine/crates/jawnql-exec/src/lib.rs`) and `aggregate_rows_ctx` (`engine/crates/jawnql-exec/src/aggregate.rs`), so queries such as `... group by ... limit 50` match SQLite's group order and subset (warehouse group movement, continent group type). ORDER BY ties and queries without ORDER BY keep the scorecard's `order_unspecified`/`order_ties` allowance: hash differences are accepted when row counts agree, while a row-count mismatch fails (`scripts/jawnql_scorecard.pl`, pinned by `t/jawnql-scorecard.t` for both flags). The crate tests pin key-sorted GROUP BY output with NULL-first ordering and the hash-indexed many-group path.
Deterministic fixture plus a real-tree measurement (job 00001171, read-only on this laptop's Videos tree, aggregate numbers only): 143 video files, 421,477,792 bytes logical -> 463 chunks, 421,477,792 stored (0.0% saved - already-compressed video stays raw under Auto), 173 nodes (143 files, 30 dirs); cold pass 10,375 ms = 40.6 MB/s (38.7 MiB/s), warm pass 6,674 ms = 63.1 MB/s (60.2 MiB/s); a `--resume` pass skipped all 143 files with 0 new chunks and 0 new revisions (1 ms). The Perl seam switch (job 00001149) landed; phase-3 projection remainders track on 00001170. Pinned by `engine/crates/jawnql-chunk/tests/vfs_import_scan.rs` and `t/jawnql-vfs-migration.t`; no latency budget cell change, no gate regression.
