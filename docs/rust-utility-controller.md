# Rust utility controller core (`jawn-utility`)

**Status (2026-12-30, refreshed by F12):** the `jawn-utility` crate at
`engine/crates/jawn-utility/` (a workspace member of `engine/Cargo.toml`)
owns the utility schedule/control model, at parity with the Perl controller.
Landed slices (parent 00000908): **F1** (`scripts/build_jawn_utility.pl` builds
and stages `perl/jawn-utility/jawn-utility` with a `.update` sidecar, job
00000909), **F2** (opt-in cutover seam in `perl/utility_jobs.pl` behind
`misc/utility_rust_core` or `JAWNOS_UTILITY_RUST`, falling back to Perl on any
error; job 00000912), **F3** (caller-policy layer and `policy` CLI mode, job
00000910), **F5** + **F10** (read-only live parity audit
`scripts/jawn_utility_audit.pl` and its run on the real DB, jobs 00000913 and
00000930), **F6** (adoption/migration model and `adopt` CLI mode, job
00000920), **F7** (`jawn-utility bridge` persistent line mode, job 00000922),
**F8** (the Perl persistent bridge client, job 00000923), **F11** (fractional
0.5 s `websocket` interval parity on row `0c497c590ff91613af640ab9d6b5e78e`,
job 00000932) and **F9** (the Rust `adopt` mode wired into `utility_controller`,
job 00000927). All slices under 00000908 have landed. The Perl path
stays authoritative when the flag is off and on any Rust error. See "Cutover
runbook" at the end for build, verify, enable, observe and roll back.

## What it models

Parity with the Perl implementation, function by function:

| Rust | Perl |
|---|---|
| `batch_pools` / `batch_pool_of` / `batch_interval` | `lib/JawnOS/Domain/Render.pm` (incl. gb.pl's default pools: navigation 240s, fast 900s, slow 3600s, daily 86400s) |
| `pass_cap_value` | `subs::utility_pass_cap_value` (absent/zero/non-numeric = 2) |
| `anchor_ms` / `slot_due_ms` / `plan` | `perl/utility_jobs.pl` `utility_runner`: anchor is the newer of `last_run`/`last_attempt`; due is the next epoch-aligned slot `(int(anchor/period)+1)*period`, or now with no anchor; jobs visited in sorted name order, switched-on callable due jobs start up to the pass cap, the rest stay pending |
| `runtime_window` | `subs::utility_runtime_window`: last 10 attempts (failures count), average `int(sum/n + 0.5)` |
| `apply_run` | the runner's stamps: `last_attempt`, `last_runtime`/`last_cpu` with their windows and averages, `last_run` + whitespace-collapsed 200-char `last_effect` on success |
| `stable_controls` / `controls_fingerprint` / `encode_canonical` | `subs::utility_controller_fingerprint`: canonical JSON (sorted keys) with `__settings` and the volatile per-run stamps dropped |

The stored blob it parses is the `__president` `utility_controller`
setting: machine rows keyed by signatorial, each holding job rows plus
`__settings` and `__batch_groups` (a list of `{id, label, seconds}` or
the older `{id => seconds}` map). Job rows are read through
`serde_json::Value` with Perl-style numification, so a blob written by
either side reads the same on the other.

Deliberately not in the pure model (caller policy in Perl, to be layered
at cutover): the `git_sync` cadence override, the navigation pace, the
phone-saver stretch, gate-verdict slot refunds and peer nudges. `plan`
takes the callable set as an argument because the stored blob carries no
subroutines.

## CLI and tests

```sh
# request JSON on stdin, response JSON on stdout
engine/target/debug/jawn-utility plan        < request.json
engine/target/debug/jawn-utility fingerprint < controls.json
engine/target/debug/jawn-utility window      < window.json
engine/target/debug/jawn-utility apply-run   < run.json
engine/target/debug/jawn-utility encode      < blob.json
```

- `cargo test -p jawn-utility` (in `engine/`): unit tests plus the
  golden fixture under `engine/crates/jawn-utility/fixtures/golden.json`,
  generated from the Perl subs (`batch_pools`, `batch_interval`,
  `utility_runtime_window`, `utility_pass_cap_value`,
  `utility_controller_fingerprint`, and the runner's due/selection
  formula). The plan, fingerprint, windows and apply-run stamps are
  asserted against it byte for byte.
- `t/2312-jawn-utility.t`: re-derives the fixture's expectations with
  the live Perl subs, so drift on either side fails the Perl suite too.

## Cutover seam (F2)

`perl/utility_jobs.pl` consults this core behind an opt-in flag; the Perl
path stays authoritative and byte-identical when the flag is off.

- **Setting / env:** setting `misc/utility_rust_core` is truthy (read only
  when a database is available), or `$ENV{JAWNOS_UTILITY_RUST}` is `1`, `on`
  or `yes`.
- **Binary resolution:** `$ENV{JAWNOS_UTILITY_BIN}`, else
  `perl/jawn-utility/jawn-utility`, else `engine/target/release/jawn-utility`,
  else `engine/target/debug/jawn-utility`.
- **What runs (compact tick, F14):** the persistent bridge caches the machine
  row under a schedule key (`utility_rust_schedule_key`: pools, `last_change`,
  and every job's toggle/interval/group). The row is sent only when that key
  changes; each tick sends one small `due` line with `now`, `pass_cap`, the
  policy (`phone_saver`, sync cadence, navigation pace) and any anchor deltas
  (`[name, last_run, last_attempt]`), and the bridge answers only the
  effective/due deltas (`[name, ms]`). The runner takes those per-job values
  straight from the maps and skips its own Perl pool/policy/due planning when
  the core planned the tick (the navigation `gps_pace` export, the
  clock-step-back clamp and the `remote_machine_sync` nudge stay in Perl). The
  pass cap, sorted visit order and gate-verdict slot refund stay in Perl: the
  plan's `selected`/`pending` is capped without knowing a watcher returns its
  slot. After a job finishes, a compact `apply-run` (`key`, `name`, `run`)
  stamps the cached job in place and returns only the stamped fields, which
  are copied into the row. Without a bridge the full single-shot `plan`
  request is used; any failure falls back to the Perl loop.
- **Fallback:** with the flag off, or on a missing/non-zero binary, bad JSON
  or a `plan`/`apply-run` error, the runner logs once and runs the existing
  Perl loop unchanged without stopping a job.

`t/2314-utility-rust-cutover.t` pins the flag off/on paths with a stub binary
and the missing/bad-binary fallback.

## Next

The schedule cutover seam (F2/F8), the policy layer (F3), the bridge (F7) and
the adoption/migration model (F6) have landed. Remaining before a full switch:
**F9** (wire the Rust `adopt` mode into `utility_controller` so the row
migrations run in Rust behind the same flag) and **F11** (make the Rust pace
fractional so the 0.5 s `websocket` interval matches Perl's 500 ms grid). The
Perl path remains authoritative until each lands.

## Policy layer (F3)

`src/lib.rs` carries the caller-policy overrides `perl/utility_jobs.pl`
layers on a job's pace before selection, at parity with the runner:

| Rust | Perl |
|---|---|
| `policy_interval(job, base_interval, &Policy)` | `utility_runner`'s `git_sync` check cadence (`subs::sync_update_interval_get`), `navigation` pace floor (`subs::navigation_pace`) and phone-saver 4x stretch (300 s floor, never navigation) |
| `gate_verdict(job, line)` / `gate_hold_ms(job, line)` | `utility_gate_verdict` (`land_queue_watch`, `intelligence_claim_watch`): the pass-slot refund and the 60 s hold (`not in view` holds nothing) |
| `clamp_due_ms(due_ms, now_ms, period_ms)` | the runner's clock-step-back clamp (`due = now` when `due > now + period`) |
| `nudge_due_ms(job, now_ms, nudge_ms)` | `remote_machine_sync`'s peer-announce nudge (`nudge && now - nudge < 120000`) |
| `plan_with_policy(row, now, cap, callable, Some(&Policy))` | the runner's selection with those overrides applied; `Policy.remote_nudge_ms` carries the `remote_nudge` stamp |

`Policy::from_value` reads the JSON object the CLI takes. The
`jawn-utility policy` mode answers `policy_interval`, `gate_verdict`,
`gate_hold_ms`, `clamp_due_ms` and `nudge_due_ms`; `plan` accepts an
optional `policy` object and stays byte-identical without one. Golden
cases (`expected.policy`, `expected.gate`, `expected.clamp`,
`expected.nudge`, `expected.plan_policy`) are re-derived from the live
Perl logic in `t/2312-jawn-utility.t` and asserted by the crate tests.
F3 owns the crate's own refinements and F1 owns
`scripts/build_jawn_utility.pl`. Gate-verdict slot refunds and peer nudges
remain caller policy in Perl.

## Bridge mode (F7)

`jawn-utility bridge` (alias `--bridge`) keeps one process alive for a
long-running caller instead of execing the binary on every tick:

- **Protocol:** one JSON request per line on stdin, one flushed JSON
  response per line on stdout, until EOF. Each request is an object with
  `mode` (default `plan`) and the mode's usual request fields; a nested
  `request` value is also accepted (useful for `encode`).
- **Modes:** the same dispatcher as the single-shot CLI (`plan`,
  `fingerprint`, `encode`, `window`, `apply-run`, `policy`), so a valid
  answer is byte-identical to that mode's single-shot output.
- **Errors:** an empty or whitespace-only line is skipped; a malformed
  JSON line or an unknown mode answers `{"ok":false,"error":"..."}` and
  the session continues.
- **Code:** `src/bridge.rs` (`serve<R: BufRead, W: Write>(reader, writer)
  -> io::Result<usize>`) is called from `main.rs` when argv[1] is
  `bridge` or `--bridge`.

`t/2316-jawn-utility-bridge.t` pins the static wiring and, when a built
binary is present, runs a real two-line session.
## Live parity audit (F5)

`scripts/jawn_utility_audit.pl` is a read-only live parity check over the real
stored `__president` `utility_controller` blob (default `database/jawnos.db`,
`--db PATH` to point elsewhere). It opens the SQLite database read-only and never
writes the database, a setting or a file.

It resolves the binary like the cutover seam (`$ENV{JAWNOS_UTILITY_BIN}`,
`perl/jawn-utility/jawn-utility`, `engine/target/{release,debug}/jawn-utility`),
printing `skip:` and exiting 0 when none is present. For each machine row
(`--row SIG` to pick one) it compares:

- `subs::utility_controller_fingerprint` against `jawn-utility fingerprint`;
- `subs::batch_pools` against the crate's plan `pools`;
- each job's Perl pace and slot (`subs::batch_interval`, the
  `last_run`/`last_attempt` anchor, `(int(anchor/period)+1)*period` or now,
  clamped to now + period) against `jawn-utility plan`'s `interval_seconds`,
  `effective_seconds`, `anchor_ms` and `due_ms` for `--now` (default
  `subs::rightNow()`).

It prints one `row <sig>: ok|mismatch` line per row, naming the first differing
job/field, and a `totals:` line; `--json` prints
`{db, now, rows:[{row, ok, mismatches, jobs}], totals:{rows, ok, mismatch, jobs}}`.
It exits 0 when every audited row matches (or the binary is absent), 1 on a
mismatch so a cutover can gate on it, and 2 on a usage, load or read error.

`t/2315-jawn-utility-audit.t` drives it with a temp SQLite fixture and a stub
binary (and the real binary when it is built), covering ok/mismatch rows, the
`--row` filter, the exit code and the database staying byte-for-byte unchanged.

### Live audit run (F10, 2026-12-30 19:21 EST / 2026-12-31T00:21Z)

Ran the landed audit in a fresh worktree from `origin/working` (v0.1.8186) with
the crate built by `scripts/build_jawn_utility.pl --build` (staged
`perl/jawn-utility/jawn-utility`, update manifest version 0.1.8186, size 786776
bytes, sha256 `6d92028e791d...`) against the real house database
`~/jawnos/database/jawnos.db` (read-only). No code changed in F10.

- **Command:** `perl scripts/jawn_utility_audit.pl --db ~/jawnos/database/jawnos.db --json`
- **Exit code:** 1 (a mismatch was found)
- **Report:** `totals: rows=11 ok=10 mismatch=1 jobs=369`; 11 machine rows in the
  stored blob; `now=1798676500092`
- **Mismatch (verbatim):** row `0c497c590ff91613af640ab9d6b5e78e` (33 jobs), job
  `websocket`: field `interval_seconds` `perl=0.5 rust=0`, field
  `effective_seconds` `perl=0.5 rust=0` (2 mismatches). The Perl runner computes
  a 500 ms period for the 0.5 s interval while the Rust crate truncates it to 0
  (`perl_int` -> i64), so the job is never due in the Rust plan. Tracked as the
  follow-up bug job **00000932** (Slice F11); not fixed in F10.
- **`--row` check:** `--row 88b05db894ec0bd1804061a9d8a34c78` printed
  `row 88b05db894ec0bd1804061a9d8a34c78: ok (34 job(s))` and
  `totals: rows=1 ok=1 mismatch=0 jobs=34`, exit 0; `--row
  0c497c590ff91613af640ab9d6b5e78e` printed `row
  0c497c590ff91613af640ab9d6b5e78e: mismatch - first websocket.interval_seconds
  perl=0.5 rust=0 (2 mismatch(es))`, exit 1; `--row nosuchsig --json` printed an
  empty `rows: []` report with zero totals, exit 0.
- **Skip check:** `JAWNOS_UTILITY_BIN=/no/such/jawn-utility` printed `skip: no
  jawn-utility binary (set JAWNOS_UTILITY_BIN or build
  perl/jawn-utility/jawn-utility)`, exit 0.
- **Database unchanged:** size 373821440 bytes before and after, mtime unchanged,
  SHA-256 `75cfb039a61344dc715a94a371ff3cfb02fcdef0e8bc5d72b8f783fb01b5598e`
  before and after.

## Bridge client (F8)

`perl/utility_jobs.pl`'s cutover seam keeps one persistent bridge child so an
enabled runner does not exec `jawn-utility` on every tick:

- **One child:** `utility_rust_bridge()` starts `utility_rust_bin() bridge`
  once with a stdin/stdout pipe pair (stderr to a temp file) and stores the
  handles in `%utility_rust_bridge`; calls reuse the same pid.
- **One line each way:** `utility_rust_bridge_call()` writes
  `{mode => ..., ...request}` as one JSON line and reads one JSON line under a
  bounded wait (`$utility_rust_bridge_timeout`, 5 s).
- **Fallback:** on any error, timeout or EOF the child is closed and reaped,
  restarted once for a retry, and if that fails the bridge is marked
  unavailable for this process (`$utility_rust_bridge_off`), noted once, and
  the single-shot `utility_rust_call_single()` exec path is used. A bridge
  failure never stops a job.
- **Lifecycle:** an `END` block closes and reaps the child on process exit;
  a forked subprocessor only closes its inherited handles. With the flag off
  no child is spawned.

`t/2317-utility-bridge-client.t` pins the off/on paths with a stub bridge
script (same pid across plan + apply-run, mid-session death fallback, parsed
responses); `t/2314-utility-rust-cutover.t` stays green.

## Adoption and migration model (F6)

`src/lib.rs` carries the settings adoption and migration logic
`perl/utility_jobs.pl` (`utility_controller`) and
`lib/JawnOS/Domain/Render.pm` apply to a machine row, at parity with the
Perl:

| Rust | Perl |
|---|---|
| `relay_ungroup(row)` | `subs::utility_relay_ungroup`: an untouched headless-relay (`remote_relay`: `fast` pool, 60 s) or sync-pass (`remote_machine_sync`: `fast` pool, 120 s) default returns to the regular bin (`group` `""`) |
| `clothesline_retire(row)` | the controller's clothesline migration: an untouched `fast`/300 s default leaves the pool and takes 1800 s |
| `navigation_default_migration(row)` | the controller's navigation migration: `toggle` `off`/absent, 600 s and no truthy `__batch_groups` becomes 240 s |
| `merge_defaults(row, defaults)` | the controller's `$gb::utility_defaults` pass: add every default job the row lacks (cloned) |
| `is_pristine_row(row, defaults)` | the controller's pristine-row check: every default job's toggle (missing reads `off`) matches the default's toggle |
| `inherit_pristine(own_row, legacy_row, defaults)` | the device-type carry-over: when the own row was never edited (`__settings.last_change` falsy) and is pristine, copy each default job's defined `toggle`/`interval` from the legacy row (the caller stamps `last_change`; Perl's `__settings` autovivification is mirrored) |
| `prune_device_rows(controls, device_types, defaults)` | the device-type row prune: when any device-type key is truthy and no other lowercase 32-hex row is pristine, delete every truthy device-type key and return them sorted |
| `row_needs_adoption(adopted, row_lc, runtime_lc)` | `subs::utility_row_needs_adoption`: boot, or a stored `last_change` newer than the runtime's |
| `adopt_runtime(jobs, now_ms, process_start_ms)` | `subs::utility_adopt_runtime`: a `lasted_run` that is missing, non-digit or before this process started becomes `now_ms`; returns the count stamped |
| `status_for(now_ms, last_run_ms, effective_seconds)` | the controller's status dot: `bad` when `now - last_run > effective * 5 * 1000`, else `good` |
| `bare_jobs(row)` | `subs::utility_bare_jobs`: sorted non-`__` job rows whose `subroutine` is falsy |
| `runtime_stamped(runtime, stamp)` | `subs::utility_runtime_stamped`: record `__settings.last_change = stamp` (creating `__settings`) and return the stamp |

The CLI `jawn-utility adopt` takes a request object whose boolean fields
select the operations (`relay_ungroup`, `clothesline`, `navigation`,
`merge_defaults`, `pristine`, `inherit`, `prune`, `needs_adoption`,
`adopt_runtime`, `status`, `bare_jobs`, `runtime_stamped`) over the supplied
`row`, `legacy`, `defaults`, `controls`, `jobs` and `runtime`, returning
`{changed, ...}` plus each operation's answer and the mutated
row/controls/jobs/runtime. Golden cases under `expected.adopt` in
`fixtures/golden.json` are re-derived from the live Perl subs and the inline
controller expressions in `t/2312-jawn-utility.t` and asserted by the
crate's `golden_adopt_matches_perl` test.

## Cutover runbook

How to turn the Rust controller on for a machine, and back off again. The
Perl path is unchanged and stays authoritative whenever the flag is off or a
Rust call fails.

**Build and stage.** `perl scripts/build_jawn_utility.pl --if-stale` (or
`--build`) builds the crate, stages `perl/jawn-utility/jawn-utility` (0755) and
writes the `.update` sidecar (version, channel, sha256, artifact, size). With no
Rust toolchain it prints `skip:` and exits 0, leaving the Perl path in place.

**Verify parity before enabling.** Run the read-only audit:
`perl scripts/jawn_utility_audit.pl --db database/jawnos.db --json`
(`--row SIG` to narrow). It never writes the DB; it exits 0 when every row
matches, 1 on a mismatch (naming the row/job/field), 2 on a usage/load/read
error. The F10 run on the real house DB found 10/11 rows at parity and one
mismatch (row `0c497c590ff91613af640ab9d6b5e78e`, job `websocket`,
`interval_seconds` `perl=0.5 rust=0`), tracked as **F11**; do not enable on a
row with a mismatch until F11 lands.

**Enable.** Set `misc/utility_rust_core` to a truthy value (with a database) or
`JAWNOS_UTILITY_RUST=1` (also `on`/`yes`) in the environment. Binary resolution
order: `$ENV{JAWNOS_UTILITY_BIN}`, then `perl/jawn-utility/jawn-utility`, then
`engine/target/release/jawn-utility`, then `engine/target/debug/jawn-utility`.
When on, `utility_runner` starts one persistent `jawn-utility bridge` child
(`%utility_rust_bridge`, 5 s response wait) and sends `plan` and `apply-run`
lines over it; the child is reaped on exit, and a failed bridge falls back to
the single-shot exec for that call (and the rest of the process after a retry).

**Observe.** A failed or missing core logs once: `utility rust core: ... failed
or is missing; using the Perl schedule` (bridge: `... falling back to the
single-shot exec`). The Rust path is the `plan` per-tick selection and the
`apply-run` stamps on each finished job; with the bridge there is no per-tick
exec, only one child per runner process. The live audit JSON is the read-only
cross-check of interval/due parity.

**Roll back.** Unset `misc/utility_rust_core` and/or `JAWNOS_UTILITY_RUST`.
The Perl path is unchanged and takes over on the next tick; the bridge child
is closed and reaped on process exit; there is no database migration to undo
(the Rust modes only plan/stamp the existing row shape).

**Known gaps.** None from the F-slice list: F11 (fractional 0.5 s `websocket`
pace parity) and F9 (the Rust `adopt` adoption cutover in `utility_controller`)
are landed. The adopt `status` op still takes a whole `effective_seconds`, so a
fractional pace keeps the Perl status comparison; `bare_jobs`/`adopt_runtime`
and the job execution loop remain Perl by design.
## Fractional pace parity (F11)

The F5 live parity audit found a machine row whose `websocket` job carries a
`0.5` second interval: Perl's `utility_runner` computes `period = interval *
1000` (500 ms) and the due grid `(int(anchor/period)+1)*period`, while the
crate stored `interval_seconds`/`effective_seconds` through `perl_int`, so
`0.5` truncated to `0` and the job was never due.

- `pace_ms(v)` (`interval_ms`/`effective_ms` on `JobPlan`) rounds the numified
  pace to milliseconds; `slot_due_ms_at(period_ms, anchor, now)` and
  `policy_interval_ms(job, base_ms, policy)` run the slot math and caller
  policy (sync cadence, navigation pace, phone saver 4x with the 300 s floor)
  in ms. `interval_seconds`/`effective_seconds` stay whole seconds for
  whole-second paces; the CLI `plan` emits fractional seconds (e.g. `0.5`) and
  `interval_ms`/`effective_ms` when the pace is not whole. Pool `seconds` keep
  Perl's `int()` truncation (`batch_pools`), so a fractional pool pace resolves
  to the 900 s default.
- Golden `expected.plan_frac` (a `0.25` s job, a `0.5` s `websocket` job, a
  job in a `0.5` s pool and a whole-minute job) is re-derived from the Perl
  runner expression in `t/2312-jawn-utility.t` and asserted by
  `golden_plan_frac_matches_perl`; `fractional_pace_keeps_the_millisecond_grid`
  pins the 500 ms slot, the 250 ms grid, `last_attempt` anchoring and the ms
  policy rules.
- Audit: `perl scripts/jawn_utility_audit.pl --db ~/jawnos/database/jawnos.db
  --json` (read-only, from a seeded checkout with the built binary) is the
  parity check for the fractional row; the crate's 14 unit tests and
  `t/2312-jawn-utility.t` (175 assertions) pass.

## Adoption cutover (F9)

`utility_controller` asks the Rust core's `adopt` mode for the settings
migrations and each job's status when the flag is on (`misc/utility_rust_core`
/ `JAWNOS_UTILITY_RUST`):

- **One `adopt` row call per tick** (`utility_rust_adopt_row` in
  `perl/utility_jobs.pl`), skipped when its input signature (the row's
  schedule key + `last_change`, the defaults, the legacy row) is unchanged
  since the last successful call (F14: ~5 us on a steady tick). It carries the
  machine row, the built-in defaults and the
  matching device-type row (the legacy carry-over) and asks for `relay_ungroup`,
  `clothesline`, `navigation`, `merge_defaults` and (when a legacy row exists)
  `inherit`. `relay_ungroup` frees both the relay (60 s) and the sync pass
  (120 s) from the `fast` pool when neither was moved; the Perl side copies
  both jobs back from the response's row. The response's mutated job fields are copied into the live row in
  place, keeping the row's subroutine CODE refs and hash identity (so the
  aliased `%gb::timeouts` tree keeps working). The Perl order is preserved:
  a job added by `merge_defaults` takes its value from the defaults, and the
  pristine `inherit` is applied only when neither `relay_ungroup` nor
  `clothesline` fired in the same call (Perl checks `last_change` after those
  migrations have stamped it). `__settings.last_change` is stamped exactly when
  the Perl path stamps it (relay ungroup, clothesline, inherit), and `$dirty`
  is set when anything moved. The Perl migration block runs only when the core
  did not run.
- **Device-row prune** (`utility_rust_prune`) calls the adopt `prune` op with a
  JSON-safe copy of the controls tree and deletes the removed device-type rows
  from the live tree; the Perl prune runs only when the core did not run.
- **Per-job status** stays in Perl since F14: the good/bad status is the
  trivial `now - last_run > effective * 5 * 1000` comparison in the
  controller loop and asking the core per job cost one round trip each.
  `utility_rust_status` (the adopt `status` op) remains as a helper (a
  fractional pace keeps the Perl comparison either way).
- **Fallback:** flag off spawns nothing and runs the Perl path unchanged; a
  missing or failing core logs once (`utility rust core: adopt failed or is
  missing; using the Perl schedule`) and the Perl migrations, prune and status
  run exactly as before. `bare_jobs`/`adopt_runtime` stay in Perl (they mutate
  the live tree in place; the crate's equivalents are covered by F6 tests).

Tests: `t/2318-utility-adopt-cutover.t` (stub `adopt` binary over the bridge and
single-shot: flag off does nothing and spawns no child; one row call migrates
remote_relay/clothesline/navigation and merges a new default job while keeping
the live CODE ref; pristine inherit with and without a legacy row; prune deletes
the device rows; status good/bad; a missing binary falls back and notes once;
source pins for the `utility_controller` call sites). Live parity check:
`perl scripts/jawn_utility_audit.pl --db database/jawnos.db --json` (read-only).

## Differential parity and measured cost (t/2319)

`t/2319-utility-controller-differential.t` drives the real staged binary and
compares the Rust cutover with the Perl controller for every utility job:

- the planner over all 34 default jobs plus the fractional `websocket` job under
  five policy variants (base, phone saver, sync cadence + navigation pace,
  peer nudge, all combined): every job's `interval_seconds`,
  `effective_seconds`, `anchor_ms`, `due_ms`, `due` and the `selected`/`pending`
  lists match Perl in order;
- the `adopt` migrations on a pristine row and on an edited row match the Perl
  migrations byte for byte (canonical JSON of the migrated row and stamp);
- twelve runner ticks over the full job set (gate-verdict watchers, a failing
  job, pass cap 2, phase-offset anchors) produce an identical tick history
  (started job list and every row stamp/window) and identical `%utility_slots`
  with the flag on as with it off;
- the fingerprint over the full row matches.

Measured on dev over the 34-job row (JSON bridge child, `perl` 5.38, dev box).
F14 replaced the per-tick full-row `plan`/`adopt`/per-status calls with the
compact cached-schedule protocol, the cached adopt signature and Perl-side
status arithmetic:

| piece | Perl in-process | Rust bridge | ratio |
|---|---|---|---|
| `due` tick (34 jobs) | ~0.30 ms | ~0.28 ms | ~0.9x |
| cached adopt check | — (Perl migrations) | ~0.005 ms | — |
| cutover per tick (`due` + adopt + statuses) | ~0.32 ms | ~0.43 ms wall / ~0.30 ms cpu | ~1.3x wall, ~1.0x cpu |
| full runner tick, two watcher jobs due every tick | ~0.55 ms | ~1.07 ms (one `due` + two compact `apply-run`) | ~1.9x |
| `plan` single-shot (audit/fallback shape) | ~0.30 ms | ~2.5 ms | ~8x |

The model work per tick now lands at the Perl in-process cost: the 0.28 ms
`due` round trip replaces the 0.30 ms Perl planning loop, the adopt check is a
cached signature, and the statuses never leave Perl. A tick that starts no job
costs one small line each way; each finished job adds one compact `apply-run`
line (~0.2 ms), so a tick that starts two watchers is ~1.9x the flag-off tick.
The flag stays opt-in; an in-process FFI binding (or folding `apply-run` into
an end-of-tick batch) is the remaining step if active ticks must drop below
the Perl loop.
