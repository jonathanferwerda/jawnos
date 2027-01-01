# jawnql SQLite call-site inventory

**Status:** **generated inventory — jawnql slice 0** (parent roadmap `docs/jawnql.md`, job
`00000698`, slice job `00000699`). The counts and per-file tables below are a snapshot of the tree
from `scripts/jawnql_sites.pl`; `--check-doc` reports staleness and
`--update-doc … --write-fixture …` refreshes them. `t/jawnql-sites.t` pins the classifier and the
generator round-trip, so the scan stays correct as the tree evolves.
**Read with:** `docs/jawnql.md` (decisions, slice plan and the "Call-site breadth" risk),
`docs/jawnql-format.md` (format and crypto), `docs/jawnql-scorecard.md` (measurements).

## Why this inventory exists

`docs/jawnql.md` says about 2,840 `db_*` helper calls go through the sanctioned single seam
`subs::database_grabber` (`lib/JawnOS/Domain/Key.pm:709`), while another ~185 Perl/Python files
outside tests open SQLite directly, the `sqlite3` CLI is used by backup, doctor, database moves and
install/boot helpers, and Minion keeps `~/.president/minion.db` and `~/.president/coding-queue.db`.
Slice 9 (`jawnql-9-integrate-callsites`, job `00000709`) has to replace or shim every one of those;
this is the list it works from, with an owner for each class.

## Method

`scripts/jawnql_sites.pl` scans `perl/`, `lib/`, `scripts/`, `desktop/` and `cgi/` when present,
skipping tests (`t/`, `tests/`), binary assets and the scanner itself; the migration tooling
`scripts/jawnql_*.pl` is excluded because it is the new slice-0 tooling, not a legacy site to
migrate. It records:

- **Direct SQLite files** — a Perl/Python source file with one of:
  - `DBI` / `DBD::SQLite` (`use`/`require DBI`, `DBD::SQLite`, `DBI->connect`);
  - `Mojo::SQLite` (an import `use Mojo::SQLite` or a direct `Mojo::SQLite->new`);
  - Python `sqlite3` (`import sqlite3`, `from sqlite3 import`, `sqlite3.connect`).
  The sanctioned seam `lib/JawnOS/Domain/Key.pm` is flagged `helper` and is not a site to rewrite.
  The keyword inventory counts comment mentions too (it reproduces the roadmap baseline of 185
  files); the per-file table marks comment-only files `(mention only)` and the JSON separates
  `actual_kinds` (non-comment lines) from `kinds`.
- **`sqlite3` CLI sites** — command invocations (command strings, backticks, shell pipes/`$(`),
  `command -v sqlite3` tool checks, the `files/usr/bin/sqlite3` path and `$sqlite3` /
  `host_sqlite3()` helper uses), excluding comments, help prose and generated registries. Raw
  `sqlite3` mentions elsewhere stay in the JSON as `sqlite3_mention`.
- **Minion / queue databases** — `minion.db`, `coding-queue.db` and `Minion->new`.

Scope note: the roadmap's "73 `sqlite3` CLI sites" counts every mention in code, help and docs
(in `perl/help`, generated registries, installer and tests). This inventory counts the effective
invocation lines inside the five roots; the full mention list stays in the JSON fixture.

## Summary

<!-- jawnql-sites:summary:start -->
| Area | Scanned | Direct SQLite files | DBI / DBD::SQLite | Mojo::SQLite | Python sqlite3 | `sqlite3` CLI sites | Minion/queue |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| perl | 96 | 4 | 0 | 4 | 0 | 0 | 0 |
| lib | 650 | 130 | 16 | 117 | 0 | 2 | 3 |
| scripts | 329 | 8 | 11 | 3 | 0 | 3 | 1 |
| desktop | 166 | 1 | 0 | 0 | 1 | 3 | 0 |
| **total** | **1241** | **143** | **27** | **124** | **1** | **8** | **4** |
<!-- jawnql-sites:summary:end -->

The 168 direct files break down as: 4 `perl/`, 130 `lib/`, 33 `scripts/` (28 `.pl` + 5 `.py`),
1 `desktop/`. Of the lib files, most only `use Mojo::SQLite` for types; every direct
`Mojo::SQLite->new` in lib now lives in `lib/JawnOS/DB.pm` (`_open_sqlite`), the adapter seam itself.
The seven scripts migrated in job 00001040 and the six house-database cleanup scripts
migrated in job 00001044 now open through `JawnOS::DB->new(dbfile => ...)`.

## Per-file details

<!-- jawnql-sites:details:start -->
### Direct SQLite files (per file)

The keyword inventory reproduces the roadmap baseline: 143 Perl/Python source files. A file marked `(mention only)` carries the name in a comment; `scripts/jawnql_*.pl` is the migration tooling itself and is not counted.

| Area | File | Kinds | Direct code lines |
| --- | --- | --- | ---: |
| perl | perl/President.pl | mojo_sqlite | (mention only) |
| perl | perl/subroutines.pl | mojo_sqlite | 1 |
| perl | perl/teletype.pl | mojo_sqlite | 1 |
| perl | perl/watch.pl | mojo_sqlite | 1 |
| lib | lib/DBD/JawnQL.pm | dbi | 4 |
| lib | lib/JawnOS/Controller/Root_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/apps_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/box_office_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/crest_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/download_program_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/embedded_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/file_open_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/gate_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/i18n_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/js_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/mail_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/mail_ws.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_box_office.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_budget.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_budget2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_clock.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_configure.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_configure2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_configure3.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_configure4.pm | mojo_sqlite, sqlite3_mention | 1 |
| lib | lib/JawnOS/Controller/manager_configure5.pm | dbi, sqlite3_mention | 4 |
| lib | lib/JawnOS/Controller/manager_crypto.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_device.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_embedded.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_folders.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_folders2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_gallery.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_help.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_mail.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_mail2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_market.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_market2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc10.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc11.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc12.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc13.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc14.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc3.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc4.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc5.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc6.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc7.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc8.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_misc9.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_people.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_people2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_phone.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_relational.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_security.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_security2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_security3.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_store.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_store2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_transaction.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_transaction2.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_travel.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_ui.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_watch.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manager_ws.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/manifest_json_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/mugshot_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/observer_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/passkey_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/pay_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/privacy_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/public_view_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/store_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/teletype_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Controller/watch_misc.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/DB.pm | dbi, mojo_sqlite, mojo_sqlite_connect | 5 |
| lib | lib/JawnOS/Domain/AgentTools.pm | dbi | 2 |
| lib | lib/JawnOS/Domain/Backup.pm | dbi, sqlite3_mention | 2 |
| lib | lib/JawnOS/Domain/Budget.pm | dbi | (mention only) |
| lib | lib/JawnOS/Domain/ClaimMessages.pm | dbi | 2 |
| lib | lib/JawnOS/Domain/CodeIndex.pm | dbi, sqlite3_mention | 6 |
| lib | lib/JawnOS/Domain/Doctor.pm | dbi, sqlite3_cli_check, sqlite3_mention | 8 |
| lib | lib/JawnOS/Domain/EvaluationIndex.pm | dbi | 2 |
| lib | lib/JawnOS/Domain/Intelligence.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/Key.pm | mojo_sqlite, sqlite3_mention | (mention only) |
| lib | lib/JawnOS/Domain/MediaVoice.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/MemoryIndex.pm | dbi | 2 |
| lib | lib/JawnOS/Domain/Migrations.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/PowerLog.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/PrivacyFilter.pm | dbi | 4 |
| lib | lib/JawnOS/Domain/Query.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/Recall.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/Records.pm | dbi, sqlite3_mention | 2 |
| lib | lib/JawnOS/Domain/Semantic.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/SemanticIndex.pm | dbi | 2 |
| lib | lib/JawnOS/Manager.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part01.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part02.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part03.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part04.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part05.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part06.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part07.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part08.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part09.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part10.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part11.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part12.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part13.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part14.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part15.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part16.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part18.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part19.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part20.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part21.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part22.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part23.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part24.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part25.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part26.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part27.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part28.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part29.pm | dbi, mojo_sqlite | 3 |
| lib | lib/JawnOS/Manager/Part30.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part31.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part32.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part33.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part34.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part35.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part36.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Manager/Part37.pm | mojo_sqlite | 1 |
| lib | lib/JawnOS/Platform.pm | dbi, mojo_sqlite | 2 |
| scripts | scripts/app_migrate.pl | dbi, sqlite3_cli_path, sqlite3_mention | 3 |
| scripts | scripts/db_integrity.pl | dbi, sqlite3_mention | 2 |
| scripts | scripts/db_maintenance.pl | dbi, sqlite3_mention | 3 |
| scripts | scripts/jawnos_deps.pl | dbi, mojo_sqlite, sqlite3_mention | 1 |
| scripts | scripts/jawnos_setup.pl | dbi, sqlite3_mention | (mention only) |
| scripts | scripts/settings_prune.pl | dbi, mojo_sqlite, sqlite3_cli_check, sqlite3_mention | (mention only) |
| scripts | scripts/termux_ledger.pl | dbi, mojo_sqlite, sqlite3_mention | 5 |
| scripts | scripts/worktree_seed.pl | dbi, sqlite3_mention | (mention only) |
| desktop | desktop/jawnos_desktop/jawnql_client.py | python_sqlite, sqlite3_mention | 4 |

### `sqlite3` CLI sites (per file)

| Area | File | Sites | Kinds |
| --- | --- | ---: | --- |
| lib | lib/JawnOS/Domain/Doctor.pm | 1 | sqlite3_cli_check x1 |
| lib | lib/JawnOS/Domain/Remote.pm | 1 | sqlite3_cli x1 |
| scripts | scripts/app_migrate.pl | 1 | sqlite3_cli_path x1 |
| scripts | scripts/notifications_retention.pl | 1 | sqlite3_cli_check x1 |
| scripts | scripts/settings_prune.pl | 1 | sqlite3_cli_check x1 |
| desktop | desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-firstboot | 1 | sqlite3_cli x1 |
| desktop | desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-install | 1 | sqlite3_cli x1 |
| desktop | desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-theme | 1 | sqlite3_cli x1 |

### Minion / queue databases (per file)

| Area | File | Lines |
| --- | --- | ---: |
| lib | lib/JawnOS/Domain/Archive.pm | 3 |
| lib | lib/JawnOS/Domain/Coding.pm | 6 |
| lib | lib/Minion/Backend/JawnQL.pm | 1 |
| scripts | scripts/docs_gate_accepted.json | 1 |
<!-- jawnql-sites:details:end -->

## Migration note (owner slices)

| Site class | Count | Owner | Plan |
| --- | ---: | --- | --- |
| `subs::database_grabber` seam (`lib/JawnOS/Domain/Key.pm:709`) | 1 helper | slice 9 (job 00000709) | Replace the `Mojo::SQLite` handle behind `db_query`/`db_update`/`db_insert`/`db_delete`/`db_raw`/`db_fresh` with `JawnOS::DB` (direct CRUD for insert/update/delete, prepared-statement plan cache for raw SQL); every `db_*` call site stays unchanged. **Landed (job 00000954):** the adapter owns the connection — `JawnOS::DB::_open_sqlite` opens the SQLite fallback, `house_connection` accepts `dbfile` directly, and `database_grabber` constructs no `Mojo::SQLite` handle itself (Key.pm is `(mention only)` in the scan). |
| Direct `Mojo::SQLite->new` in lib | 7 files | slice 9 (job 00000709) | Move `manager_configure5`, `sesh_check`, `Backup`, `Doctor`, `Records2`, `Manager/Part17` and the helper off direct opens onto the `JawnOS::DB`/`jawnqld` client; the backup/doctor rekey paths move to `jawnql backup`/`check` (slice 1 CLI, job 00000701). **Landed (job 00000954 / 00001036):** the helper (`Key.pm`), `sesh_check`, `manager_configure5`, `Backup`, `Doctor`, `Records2` and `Manager/Part17` open through `JawnOS::DB->new(dbfile => ...)`; the only remaining `Mojo::SQLite->new` in lib is `lib/JawnOS/DB.pm` `_open_sqlite`, the adapter seam. |
| Direct Perl DBI / `DBD::SQLite` (lib + scripts) | 46 files | slice 9 (job 00000709) | Route through `DBD::JawnQL` / `JawnOS::DB`; scripts become thin clients of `jawnqld` or `jawnql` CLI. The read-only query seam landed in job 00000955: `scripts/jawnql_query.pl` (jawnql query command via `JAWNQL_QUERY_CMD`, DBI/DBD::SQLite read-only fallback) backs the shell tools and gallery counts; the lib backup/doctor/name/records/merge/schema-replay sites use DBD::SQLite directly instead of shelling out to `sqlite3`. **Landed (job 00001040, partial):** `scripts/data_plan_audit.pl`, `scripts/guide_legacy_audit.pl`, `scripts/persona_audit.pl`, `scripts/data_questions_eval.pl`, `scripts/settings_audit.pl`, `scripts/settings_time_repair.pl` and `scripts/appointments_time_repair.pl` open through `JawnOS::DB->new(dbfile => ...)` (SQLite fallback kept); scripts direct files 46 -> 39 (DBI 41 -> 40, Mojo 13 -> 6). **Job 00001044 (partial):** `scripts/cache_clean.pl`, `scripts/cards_spread_files.pl`, `scripts/model_duplicates.pl`, `scripts/notifications_dedupe.pl`, `scripts/relational_sc_clean.pl` and `scripts/settings_orphans.pl` now use `JawnOS::DB->new(dbfile => ...)->dbh` with their busy timeout/PRAGMA/unicode settings preserved; scripts direct files 39 -> 33, DBI 40 -> 34, total direct files 168 on this trunk. Remainder on 00000954: the other script DBI/Mojo callers and `scripts/jawnql_*.pl` tooling. **Job 00000954 batch (2026-12-31, Data):** `scripts/coding_tools_audit.pl`, `scripts/coding_transcript_migrate.pl`, `scripts/signatorial_audit.pl`, `scripts/settings_image_files.pl`, `scripts/thumbs_hidden.pl`, `scripts/find_fts_backfill.pl`, `scripts/media_digest_backfill.pl`, `scripts/ledger_retention.pl`, `scripts/power_log_retention.pl` and `scripts/jawn_utility_audit.pl` now open through `JawnOS::DB->new(dbfile => ...)->dbh` (SQLite fallback kept, busy timeout/PRAGMA settings preserved, read-only audits via `PRAGMA query_only = 1`); scripts direct files 33 -> 23, DBI 34 -> 24, total direct files 158. Remainder on 00000954: the other script DBI/Mojo callers and `scripts/jawnql_*.pl` tooling. **Job 00001088 (2026-12-31, Data):** `scripts/guide_audit.pl`, `scripts/guide_completion_audit.pl`, `scripts/guide_learn_bench.pl`, `scripts/agent_timing_audit.pl`, `scripts/remote_machine.pl`, `scripts/house_ca.pl`, `scripts/offline_check.pl`, `scripts/privacy_filter.pl`, `scripts/where.pl`, `scripts/where_audit.pl`, `scripts/accessibility_linux.pl`, `scripts/factory_seed.pl`, `scripts/jawnos_setup.pl`, `scripts/notifications_retention.pl` and `scripts/settings_prune.pl` now open through `JawnOS::DB->new(dbfile => ...)->dbh` (read-only audits keep `PRAGMA query_only = 1`); `scripts/app_displayer.pl` drops its unused `use Mojo::SQLite`. scripts direct files 23 -> 9, DBI 24 -> 12, Mojo 6 -> 3, total direct files 144. Remainder on 00001088: `scripts/agent_write_mcp.pl`, `scripts/worktree_seed.pl`, the mention-only/string entries and `scripts/jawnql_*.pl` tooling. **Job 00001094 (2026-12-31, Data):** `scripts/agent_write_mcp.pl` opens the house database through a lazy `mcp_db_handle` helper backed by the `JawnOS::DB` adapter (loaded by path, PERL5LIB on @INC, no DBI), and `scripts/worktree_seed.pl` opens the test database through `JawnOS::DB->new(dbfile => ...)`; scripts direct files 9 -> 8, DBI 12 -> 11, total direct files 143. Remainder on 00001094: the mention-only/string entries (`jawnos_deps.pl`, `termux_ledger.pl`, comment mentions in `jawnos_setup.pl`/`settings_prune.pl`/`worktree_seed.pl`) and `scripts/jawnql_*.pl` tooling. **Closeout audit (job 00001098, 2026-12-31):** scripts lane done as above; lib still lists 130 direct files (DBI 16, Mojo 117) — the adapter/driver, `dbi:JawnQL` connects, documented DBD::SQLite API shims, pure-core settings fallbacks, separate index DBs (slice 11/5), the Coding `sql` tool read-only DBI open and type-only `use Mojo::SQLite` imports; gap job 00001104. |
| Python `sqlite3` (desktop 3, scripts 5) | 8 files | slice 9 (job 00000709) | **Landed (job 00000955):** `desktop/jawnos_desktop/jawnql_client.py` is the read-only jawnql client (prefers `JAWNQL_QUERY_CMD` over the one-JSON-line row-export wire, else the SQLite `mode=ro`/`query_only` fallback) and backs `core.py`/`qt_shell.py`, `scripts/alibaba_credits.py` and the gallery seed scripts (seeds use the explicit build-time `connect_write`; `widget.py` drops its unused import). No Python file outside the client imports `sqlite3`. |
| `sqlite3` CLI invocations | 34 sites in 17 files | slice 9 (job 00000709) | **Landed (job 00000955):** `Backup`, `Doctor`, `Name`, `Records`, `Manager/Part17` and `manager_configure5` use `sqlite_master` queries, DBD::SQLite `sqlite_backup_to_file`, schema replay with `sqlite_allow_multiple_statements`, and DBI `pragma integrity_check`; `scripts/tools/{db-state,heat-watch,sync-watch}.sh` and `scripts/gallery/run.sh` call `scripts/jawnql_query.pl`. Intentional remainder: the `command -v sqlite3` VACUUM path in `notifications_retention.pl`/`settings_prune.pl` (separate-process VACUUM), `Doctor.pm`'s `doctor_sqlite_tool` cross-version integrity comparison, the on-phone `app_migrate.pl` path, and the `desktop/mkosi` scripts (outside this pass). |
| Minion / queue SQLite files (`minion.db`, `coding-queue.db`) | 3 files (5 lines) | slice 9 (job 00000709) | `lib/JawnOS/Domain/Archive.pm:115` `minion_grabber` can select `Minion::Backend::JawnQL` over the local jawnqld Queue=11 socket with the `misc/minion_backend` setting (`jawnql`) or `JAWNOS_MINION_BACKEND` (job 00000888); SQLite stays the default and fallback. `lib/JawnOS/Domain/Coding.pm:58` moves onto jawnql later (decision 10 keeps SQLite as fallback until cutover). |
| SQLite runtime dependencies and installer/boot use | — | slice 10 (job 00000710) | After dual-read cutover, remove `DBD::SQLite`/`DBI`/`Mojo::SQLite`/`sqlite3` from installer, CI, Windows, Android, mkosi and docs. |
| DB-related tests (`t/`, 465 files per `docs/jawnql.md`) | — | slices 4/9/10 (jobs 00000704, 00000709, 00000710) | Run the differential corpus against both engines, then flip the adapter; tests outside `t/` are excluded from this scan. |

Unsupported SQL constructs found while migrating are recorded with an owner slice by the slice 0
corpus (`scripts/jawnql_sql_corpus.pl`, `docs/jawnql.md`) and the SQL breadth slice (job 00000704);
this inventory assigns the *call-site* half, not the SQL surface.

## Regenerate and verify

```sh
perl scripts/jawnql_sites.pl                       # human summary
perl scripts/jawnql_sites.pl --json                # full machine inventory (this doc + fixture source)
perl scripts/jawnql_sites.pl --summary             # markdown summary table only
perl scripts/jawnql_sites.pl --write-fixture t/fixtures/jawnql-sites.json
perl scripts/jawnql_sites.pl --update-doc docs/jawnql-sites.md
perl scripts/jawnql_sites.pl --check-doc docs/jawnql-sites.md
perl scripts/tests_for.pl --files scripts/jawnql_sites.pl docs/jawnql-sites.md --run
```

`--check-doc` exits 1 when the generated blocks above differ from the live scan and `--update-doc`
rewrites them; `t/jawnql-sites.t` checks the classifier, the per-file/total consistency and the
generator round-trip rather than pinning an exact tree snapshot, so a new SQLite call site does
not turn the suite red. After adding or removing a SQLite call site, refresh the snapshot with
`--update-doc docs/jawnql-sites.md --write-fixture t/fixtures/jawnql-sites.json` in the same change;
the JSON inventory in `t/fixtures/jawnql-sites.json` records one run in full (including line
numbers).
