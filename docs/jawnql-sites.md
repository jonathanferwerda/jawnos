# jawnql SQLite call-site inventory

**Status:** **generated inventory — jawnql slice 0** (parent roadmap `docs/jawnql.md`, job
`00000698`, slice job `00000699`). The counts and per-file tables below are the scan of the tree by
`scripts/jawnql_sites.pl`; `t/jawnql-sites.t` pins the doc blocks and `t/fixtures/jawnql-sites.json`
to the script, so the migration plan cannot drift from the code.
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
skipping tests (`t/`, `tests/`), binary assets and the scanner itself. It records:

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
| lib | 641 | 129 | 9 | 122 | 0 | 17 | 2 |
| scripts | 318 | 49 | 37 | 13 | 5 | 20 | 0 |
| desktop | 164 | 3 | 0 | 0 | 3 | 3 | 0 |
| **total** | **1219** | **185** | **46** | **139** | **8** | **40** | **2** |
<!-- jawnql-sites:summary:end -->

The 185 direct files break down as: 4 `perl/`, 129 `lib/`, 49 `scripts/` (44 `.pl` + 5 `.py`),
3 `desktop/`. Of the lib files, most only `use Mojo::SQLite` for types; the files that actually call
`Mojo::SQLite->new` outside `database_grabber` are the direct-connection cases to move first.

## Per-file details

<!-- jawnql-sites:details:start -->
### Direct SQLite files (per file)

The keyword inventory reproduces the roadmap baseline: 185 Perl/Python source files. A line marked with `(mention only)` carries the name in a comment.

| Area | File | Kinds | Code lines |
| --- | --- | --- | --- |
| perl | perl/President.pl | mojo_sqlite | (mention only) |
| perl | perl/subroutines.pl | mojo_sqlite | 46 |
| perl | perl/teletype.pl | mojo_sqlite | 10 |
| perl | perl/watch.pl | mojo_sqlite | 10 |
| lib | lib/JawnOS/Controller/Root_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/apps_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/box_office_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/crest_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/download_program_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/embedded_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/file_open_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/gate_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/i18n_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/js_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/mail_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/mail_ws.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_box_office.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_budget.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_budget2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_clock.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_configure.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_configure2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_configure3.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_configure4.pm | mojo_sqlite, sqlite3_mention | 43 |
| lib | lib/JawnOS/Controller/manager_configure5.pm | mojo_sqlite, mojo_sqlite_connect, sqlite3_cli, sqlite3_mention | 43, 100, 217 |
| lib | lib/JawnOS/Controller/manager_crypto.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_device.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_embedded.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_folders.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_folders2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_gallery.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_help.pm | mojo_sqlite | 47 |
| lib | lib/JawnOS/Controller/manager_mail.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_mail2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_market.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_market2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_misc.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_misc10.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_misc11.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_misc12.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_misc13.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_misc14.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_misc2.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_misc3.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_misc4.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_misc5.pm | mojo_sqlite | 45 |
| lib | lib/JawnOS/Controller/manager_misc6.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_misc7.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_misc8.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_misc9.pm | mojo_sqlite | 48 |
| lib | lib/JawnOS/Controller/manager_people.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_people2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_phone.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_relational.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_security.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_security2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_security3.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_store.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_store2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_transaction.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_transaction2.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_travel.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_ui.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/manager_watch.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manager_ws.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/manifest_json_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/mugshot_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/observer_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/passkey_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/pay_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/privacy_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/public_view_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/sesh_check.pm | mojo_sqlite, mojo_sqlite_connect | 43, 108, 121 |
| lib | lib/JawnOS/Controller/store_misc.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Controller/teletype_misc.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Controller/watch_misc.pm | mojo_sqlite | 44 |
| lib | lib/JawnOS/Database/Bootstrap.pm | dbi, sqlite3_mention | 152, 154, 179, 181 |
| lib | lib/JawnOS/Domain/AgentTools.pm | dbi | (mention only) |
| lib | lib/JawnOS/Domain/Backup.pm | mojo_sqlite, mojo_sqlite_connect, sqlite3_cli, sqlite3_mention | 29, 983, 1100 |
| lib | lib/JawnOS/Domain/Budget.pm | dbi | (mention only) |
| lib | lib/JawnOS/Domain/CodeIndex.pm | dbi, sqlite3_mention | 707, 708, 797, 798, 1434, 1442 |
| lib | lib/JawnOS/Domain/Doctor.pm | mojo_sqlite, mojo_sqlite_connect, sqlite3_cli, sqlite3_cli_check, sqlite3_mention | 32, 141, 427, 514, 553 |
| lib | lib/JawnOS/Domain/EvaluationIndex.pm | dbi | 48, 49 |
| lib | lib/JawnOS/Domain/Intelligence.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/Key.pm | mojo_sqlite, mojo_sqlite_connect, sqlite3_mention | 29, 753 |
| lib | lib/JawnOS/Domain/MediaVoice.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/MemoryIndex.pm | dbi | 438, 439 |
| lib | lib/JawnOS/Domain/Migrations.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/PowerLog.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/PrivacyFilter.pm | dbi | 671, 672, 824, 825 |
| lib | lib/JawnOS/Domain/Query.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/Recall.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Domain/Records2.pm | mojo_sqlite, mojo_sqlite_connect | 30, 70 |
| lib | lib/JawnOS/Domain/Semantic.pm | mojo_sqlite | (mention only) |
| lib | lib/JawnOS/Manager.pm | mojo_sqlite | 95 |
| lib | lib/JawnOS/Manager/Part01.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part02.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part03.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part04.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part05.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part06.pm | mojo_sqlite | 43 |
| lib | lib/JawnOS/Manager/Part07.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part08.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part09.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part10.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part11.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part12.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part13.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part14.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part15.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part16.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part17.pm | mojo_sqlite, mojo_sqlite_connect, sqlite3_cli | 41, 1055 |
| lib | lib/JawnOS/Manager/Part18.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part19.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part20.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part21.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part22.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part23.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part24.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part25.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part26.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part27.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part28.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part29.pm | dbi, mojo_sqlite | 43, 4681, 4682 |
| lib | lib/JawnOS/Manager/Part30.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part31.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part32.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part33.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part34.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part35.pm | mojo_sqlite | 42 |
| lib | lib/JawnOS/Manager/Part36.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Manager/Part37.pm | mojo_sqlite | 41 |
| lib | lib/JawnOS/Platform.pm | dbi, mojo_sqlite | 34, 37 |
| scripts | scripts/accessibility_linux.pl | dbi | 222, 224 |
| scripts | scripts/agent_timing_audit.pl | dbi | 32, 391, 620 |
| scripts | scripts/agent_write_mcp.pl | dbi | 4989, 4992, 5271, 5278, 7173, 7176, 7933, 7964 |
| scripts | scripts/alibaba_credits.py | python_sqlite, sqlite3_mention | 22, 127, 142 |
| scripts | scripts/app_displayer.pl | mojo_sqlite | 12 |
| scripts | scripts/appointments_time_repair.pl | mojo_sqlite, mojo_sqlite_connect, sqlite3_cli, sqlite3_mention | 156 |
| scripts | scripts/cache_clean.pl | dbi | 33, 68 |
| scripts | scripts/cards_spread_files.pl | dbi | 23, 48 |
| scripts | scripts/coding_tools_audit.pl | dbi | 19, 42 |
| scripts | scripts/coding_transcript_migrate.pl | dbi | 64, 148 |
| scripts | scripts/data_plan_audit.pl | mojo_sqlite, mojo_sqlite_connect | 40, 94 |
| scripts | scripts/data_questions_eval.pl | mojo_sqlite, mojo_sqlite_connect | 45, 112, 149 |
| scripts | scripts/db_integrity.pl | dbi, sqlite3_mention | 30, 110 |
| scripts | scripts/db_maintenance.pl | dbi, sqlite3_mention | 34, 99, 240 |
| scripts | scripts/factory_seed.pl | mojo_sqlite, mojo_sqlite_connect, sqlite3_mention | 20, 167 |
| scripts | scripts/find_fts_backfill.pl | dbi | 24, 65 |
| scripts | scripts/gallery/seed/demo_extra_seed.py | python_sqlite, sqlite3_mention | 12, 20 |
| scripts | scripts/gallery/seed/demo_seed.py | python_sqlite, sqlite3_mention | 22, 41 |
| scripts | scripts/gallery/seed/gallery_seed.py | python_sqlite, sqlite3_mention | 14 |
| scripts | scripts/gallery/seed/phone_seed.py | python_sqlite, sqlite3_mention | 24, 76 |
| scripts | scripts/guide_audit.pl | dbi | 1176, 1178, 1214, 1216, 1260, 1262, 1266 |
| scripts | scripts/guide_completion_audit.pl | dbi | 629, 634, 731 |
| scripts | scripts/guide_learn_bench.pl | dbi | 946, 949 |
| scripts | scripts/guide_legacy_audit.pl | mojo_sqlite, mojo_sqlite_connect | 31, 81 |
| scripts | scripts/house_ca.pl | dbi | 350, 351 |
| scripts | scripts/jawnos_deps.pl | dbi, mojo_sqlite, sqlite3_mention | 310 |
| scripts | scripts/jawnos_setup.pl | dbi, mojo_sqlite, mojo_sqlite_connect, sqlite3_mention | 40, 259, 365, 367 |
| scripts | scripts/ledger_retention.pl | dbi | 49, 240 |
| scripts | scripts/media_digest_backfill.pl | dbi, sqlite3_mention | 27, 65 |
| scripts | scripts/model_duplicates.pl | dbi | 39, 72 |
| scripts | scripts/notifications_dedupe.pl | dbi | 22, 36 |
| scripts | scripts/notifications_retention.pl | dbi, sqlite3_cli_check, sqlite3_mention | 57, 161, 204, 330 |
| scripts | scripts/offline_check.pl | dbi | 446, 448, 453 |
| scripts | scripts/persona_audit.pl | mojo_sqlite, mojo_sqlite_connect | 323, 336 |
| scripts | scripts/power_log_retention.pl | dbi | 22, 49 |
| scripts | scripts/privacy_filter.pl | dbi | 66, 67, 244, 245 |
| scripts | scripts/relational_sc_clean.pl | dbi | 28, 55 |
| scripts | scripts/remote_machine.pl | dbi | 57, 190 |
| scripts | scripts/settings_audit.pl | mojo_sqlite, mojo_sqlite_connect | 83 |
| scripts | scripts/settings_image_files.pl | dbi | 25, 54 |
| scripts | scripts/settings_orphans.pl | dbi | 23, 52 |
| scripts | scripts/settings_prune.pl | dbi, mojo_sqlite, mojo_sqlite_connect, sqlite3_cli_check, sqlite3_mention | 141, 142 |
| scripts | scripts/settings_time_repair.pl | mojo_sqlite, mojo_sqlite_connect | 113 |
| scripts | scripts/signatorial_audit.pl | dbi | 15, 34 |
| scripts | scripts/termux_ledger.pl | dbi, mojo_sqlite, sqlite3_mention | 119, 123, 151 |
| scripts | scripts/thumbs_hidden.pl | dbi, sqlite3_mention | 24, 139 |
| scripts | scripts/where.pl | dbi | 1724, 1725, 1894, 1895 |
| scripts | scripts/where_audit.pl | dbi | 25, 73 |
| scripts | scripts/worktree_seed.pl | dbi, sqlite3_mention | 116, 118, 121 |
| desktop | desktop/jawnos_desktop/core.py | python_sqlite, sqlite3_mention | 35, 425 |
| desktop | desktop/jawnos_desktop/qt_shell.py | python_sqlite, sqlite3_mention | 46, 552 |
| desktop | desktop/jawnos_desktop/widget.py | python_sqlite, sqlite3_mention | 31 |

### `sqlite3` CLI sites (per site)

| Area | File | Line | Kind | Command |
| --- | --- | ---: | --- | --- |
| desktop | desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-firstboot | 37 | sqlite3_cli | db_present "$1" && sqlite3 "$1" 'select count(*) from sync_jobs' >/dev/null 2>&1 |
| desktop | desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-install | 332 | sqlite3_cli | CURRENT=$(sqlite3 "$LIVE_DB" "select value from settings where app='misc' and setting='appearance_theme' and device='computer' limit 1;" 2>/dev/null \|\| true) |
| desktop | desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-theme | 185 | sqlite3_cli | sqlite3 "$DB" >/dev/null <<SQL |
| lib | lib/JawnOS/Controller/manager_configure5.pm | 95 | sqlite3_cli | my $schema_dump = 'sqlite3 ' . &subs::shell_quote($old_db) . q{ .schema \| grep -vE 'sqlite_stat\|sqlite_sequence' > } . &subs::shell_quote($schema_file); |
| lib | lib/JawnOS/Controller/manager_configure5.pm | 96 | sqlite3_cli | my $schema_load = 'sqlite3 ' . &subs::shell_quote($database) . ' < ' . &subs::shell_quote($schema_file); |
| lib | lib/JawnOS/Controller/manager_configure5.pm | 135 | sqlite3_cli | my $backup_command = 'sqlite3 ' . &subs::shell_quote($database) . ' ' . &subs::shell_quote(".backup '$database.1.db'"); |
| lib | lib/JawnOS/Controller/manager_configure5.pm | 204 | sqlite3_cli | my $check_command = 'sqlite3 ' . &subs::shell_quote($t_database) . ' ' . &subs::shell_quote('pragma integrity_check') . ' 2>&1'; |
| lib | lib/JawnOS/Domain/Backup.pm | 969 | sqlite3_cli | my $tables_command = 'sqlite3 ' . &subs::shell_quote($database) . ' .tables'; |
| lib | lib/JawnOS/Domain/Backup.pm | 976 | sqlite3_cli | my $schema_command = 'sqlite3 ' . &subs::shell_quote($database) . q{ .schema \| grep -vE 'sqlite_stat\|sqlite_sequence' > } . &subs::shell_quote($schema_file); |
| lib | lib/JawnOS/Domain/Backup.pm | 979 | sqlite3_cli | my $import_command = 'sqlite3 ' . &subs::shell_quote($temporary_path) . ' < ' . &subs::shell_quote($schema_file); |
| lib | lib/JawnOS/Domain/Backup.pm | 1098 | sqlite3_cli | my $backup_command = 'sqlite3 ' . &subs::shell_quote($database) . ' ' . &subs::shell_quote(".backup '$temporary_path'"); |
| lib | lib/JawnOS/Domain/Doctor.pm | 55 | sqlite3_cli_check | my $tool = `command -v sqlite3 2>/dev/null`; |
| lib | lib/JawnOS/Domain/Doctor.pm | 358 | sqlite3_cli | my $command = 'sqlite3 ' . &shell_quote($database) . ' ' . &shell_quote(".backup '" . $path . "'"); |
| lib | lib/JawnOS/Domain/Doctor.pm | 410 | sqlite3_cli | my $dump = 'sqlite3 ' . &shell_quote($database) |
| lib | lib/JawnOS/Domain/Doctor.pm | 420 | sqlite3_cli | my $import = 'sqlite3 ' . &shell_quote($newdb) . ' < ' . &shell_quote($schema_file); |
| lib | lib/JawnOS/Domain/Doctor.pm | 548 | sqlite3_cli | my $replace = 'sqlite3 ' . &shell_quote($newdb) |
| lib | lib/JawnOS/Domain/Name.pm | 563 | sqlite3_cli | my $tables_command = 'sqlite3 ' . &subs::shell_quote($database) . ' .tables'; |
| lib | lib/JawnOS/Domain/Records.pm | 648 | sqlite3_cli | my $backup_command = 'sqlite3 ' . &subs::shell_quote($database) . ' ' . &subs::shell_quote(".backup '$tmp'"); |
| lib | lib/JawnOS/Domain/Remote.pm | 2080 | sqlite3_cli | sqlite3 => [ 'sqlite3' ], |
| lib | lib/JawnOS/Manager/Part17.pm | 1078 | sqlite3_cli | my $tables = `sqlite3 $temporary_file .tables`; |
| scripts | scripts/app_migrate.pl | 80 | sqlite3_cli_path | my $SQLITE_REMOTE  = 'files/usr/bin/sqlite3'; |
| scripts | scripts/app_migrate.pl | 618 | sqlite3_cli | my $sqlite3 = host_sqlite3(); |
| scripts | scripts/app_migrate.pl | 873 | sqlite3_cli | my $sqlite3   = host_sqlite3(); |
| scripts | scripts/app_migrate.pl | 1033 | sqlite3_cli | my $sqlite3 = eval { host_sqlite3() }; |
| scripts | scripts/app_migrate.pl | 1055 | sqlite3_cli_helper | sub host_sqlite3 { |
| scripts | scripts/appointments_time_repair.pl | 477 | sqlite3_cli | return (undef, 'sqlite3 is not available') unless $pid; |
| scripts | scripts/appointments_time_repair.pl | 489 | sqlite3_cli | return (\@lines, $rc ? ('sqlite3 exited ' . $rc . (length $message ? ": $message" : '')) : undef); |
| scripts | scripts/gallery/run.sh | 222 | sqlite3_cli | echo "guest appointments: $(sqlite3 jawnos/database/jawnos.db 'select count(*) from appointments')" |
| scripts | scripts/gallery/run.sh | 223 | sqlite3_cli | echo "guest albums:       $(sqlite3 jawnos/database/jawnos.db "select count(distinct app) from appointments where app in ('t-watch','t-deck','studio','plein_air |
| scripts | scripts/notifications_retention.pl | 198 | sqlite3_cli_check | my $tool = `command -v sqlite3 2>/dev/null`; |
| scripts | scripts/settings_prune.pl | 68 | sqlite3_cli_check | my $tool = `command -v sqlite3 2>/dev/null`; |
| scripts | scripts/tools/db-state.sh | 14 | sqlite3_cli | command -v sqlite3 >/dev/null 2>&1 \|\| { echo "sqlite3 not found" >&2; exit 1; } |
| scripts | scripts/tools/heat-watch.sh | 56 | sqlite3_cli | job=$(sqlite3 -readonly "$DB" "select note from sync_jobs order by cast(updated as integer) desc limit 1;" 2>/dev/null) |
| scripts | scripts/tools/sync-watch.sh | 31 | sqlite3_cli | command -v sqlite3 >/dev/null 2>&1 \|\| { echo "sqlite3 not found" >&2; exit 1; } |
| scripts | scripts/tools/sync-watch.sh | 51 | sqlite3_cli | sqlite3 "$DBURI" "select direction,peer,state,phase,substr(note,1,40),cast(updated as integer) from sync_jobs order by cast(updated as integer) desc limit 8;" |
| scripts | scripts/tools/sync-watch.sh | 54 | sqlite3_cli | pulls=$(sqlite3 "$DBURI" "select 'done=' \|\| ifnull(sum(state='done'),0) \|\| ' failed=' \|\| ifnull(sum(state='failed'),0) \|\| ' skipped=' \|\| ifnull(sum(state='skipp |
| scripts | scripts/tools/sync-watch.sh | 55 | sqlite3_cli | latest=$(sqlite3 "$DBURI" "select peer \|\| ' ' \|\| state \|\| ' ' \|\| substr(note,1,28) from sync_jobs where direction='pull' order by cast(updated as integer) desc  |
| scripts | scripts/tools/sync-watch.sh | 56 | sqlite3_cli | setstep=$(sqlite3 "$DBURI" "select json_extract(value,'$.state') \|\| ' ' \|\| json_extract(value,'$.current') \|\| '/' \|\| json_extract(value,'$.total') from sync_job |
| scripts | scripts/tools/sync-watch.sh | 57 | sqlite3_cli | appts=$(sqlite3 "$DBURI" "select ifnull(max(cast(json_extract(value,'$.current') as integer)),0) from sync_jobs, json_each(steps) where direction='serve' and ca |
| scripts | scripts/tools/sync-watch.sh | 58 | sqlite3_cli | phone=$(sqlite3 "$DBURI" "select state \|\| ' ' \|\| substr(note,1,28) from sync_jobs where direction='pull' and peer like 'phone%' order by cast(updated as integer |

### Minion / queue databases

| Area | File | Line | Line text |
| --- | --- | ---: | --- |
| lib | lib/JawnOS/Domain/Archive.pm | 97 | $minion = Minion->new(SQLite => $dir . '/minion.db'); |
| lib | lib/JawnOS/Domain/Coding.pm | 49 | # The coding queue is its own SQLite file, not the tree's minion.db. The master |
| lib | lib/JawnOS/Domain/Coding.pm | 58 | $coding_minion = Minion->new(SQLite => $dir . '/coding-queue.db'); |
| lib | lib/JawnOS/Domain/Coding.pm | 3612 | # A run whose job row vanished (the master wipes ~/.president/minion.db on |
<!-- jawnql-sites:details:end -->

## Migration note (owner slices)

| Site class | Count | Owner | Plan |
| --- | ---: | --- | --- |
| `subs::database_grabber` seam (`lib/JawnOS/Domain/Key.pm:709`) | 1 helper | slice 9 (job 00000709) | Replace the `Mojo::SQLite` handle behind `db_query`/`db_update`/`db_insert`/`db_delete`/`db_raw`/`db_fresh` with `JawnOS::DB` (direct CRUD for insert/update/delete, prepared-statement plan cache for raw SQL); every `db_*` call site stays unchanged. |
| Direct `Mojo::SQLite->new` in lib | 7 files | slice 9 (job 00000709) | Move `manager_configure5`, `sesh_check`, `Backup`, `Doctor`, `Records2`, `Manager/Part17` and the helper off direct opens onto the `JawnOS::DB`/`jawnqld` client; the backup/doctor rekey paths move to `jawnql backup`/`check` (slice 1 CLI, job 00000701). |
| Direct Perl DBI / `DBD::SQLite` (lib + scripts) | 46 files | slice 9 (job 00000709) | Route through `DBD::JawnQL` / `JawnOS::DB`; scripts become thin clients of `jawnqld` or `jawnql` CLI. |
| Python `sqlite3` (desktop 3, scripts 5) | 8 files | slice 9 (job 00000709) | Replace `sqlite3.connect(..., mode=ro)` in `desktop/jawnos_desktop/{core,qt_shell,widget}.py` with the read-only jawnql client/CLI; update the gallery seed scripts and `alibaba_credits.py`. |
| `sqlite3` CLI invocations | 40 sites in 18 files | slice 9 (job 00000709) | `Backup`, `Doctor`, `Name`, `Records`, `Manager/Part17`, `manager_configure5` use `jawnql backup`/`dump`/`check`; `app_migrate.pl`, `appointments_time_repair.pl`, `notifications_retention.pl`, `settings_prune.pl` use the `jawnql` CLI; `desktop/mkosi` install/firstboot/theme and `scripts/tools/*.sh` call `jawnql`. |
| Minion / queue SQLite files (`minion.db`, `coding-queue.db`) | 2 files (4 lines) | slice 9 (job 00000709) | Move `Minion` storage in `lib/JawnOS/Domain/Archive.pm:97` and `lib/JawnOS/Domain/Coding.pm:58` onto jawnql (decision 10 keeps SQLite as fallback until cutover). |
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

`--check-doc` exits 1 when the generated blocks above differ from the live scan; `t/jawnql-sites.t`
also compares the live JSON with `t/fixtures/jawnql-sites.json`. After adding or removing a SQLite
call site, run `--update-doc docs/jawnql-sites.md --write-fixture t/fixtures/jawnql-sites.json` in
the same change.
