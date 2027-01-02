# `t/` — the regression suite

JawnOS is a single-tree Perl application, so this suite is plain `Test::More`
plus a small harness (`t/lib/JawnOSTest.pm`). It runs without the app, without
the live database, and without mail or network access. Most files are
regressions named for the defect that prompted them; the number is a label, not
an index.

## Run it

```sh
perl scripts/run_tests.pl                   # everything, in parallel (fork engine)
perl scripts/run_tests.pl -v t/01-names.t   # one file, verbose
perl scripts/run_tests.pl --jobs 4          # cap the workers (never above the cores)
perl scripts/run_tests.pl --serial          # one file at a time
perl scripts/run_tests.pl --dry-run         # print the command, run nothing
perl scripts/run_tests.pl --prove           # the old prove path

perl scripts/tests_for.pl --staged          # only the tests a change touches
perl scripts/tests_for.pl --staged --run    # the same, run in parallel
perl scripts/tests_for.pl --list-for PATH   # which tests claim this path
```

Never iterate with bare `prove -l t`: every file starts a fresh Perl and
re-loads the app. `scripts/run_tests.pl` boots the app once and forks, and
`tests_for.pl` narrows even that. While iterating, `tests_for.pl` is the fast
path: it maps the paths in a diff (working tree, `--staged`, `--range`, or
`--files a b`) to the tests that claim them and runs just those. The
`--list-for PATH` form prints that mapping for one path, `--json` prints one
machine-readable line, and `--strict` exits 2 instead of falling back. Anything
no test claims selects the full suite, so a missing header costs time, never
coverage. `# suite: nightly` tests are left out unless `--nightly` is given: the
working landing gate is non-nightly, and the nightly/promotion run opts them in.
The pre-push hook still runs everything.

`make test` works after `perl Makefile.PL` (`TESTS => 't/*.t'`), but it runs
prove serially and is not the house path. `scripts/verify_change.pl` owns the
"does every file compile" gate on `git push`; this suite covers behaviour that
a syntax check cannot.

A checkout whose modules live in a local::lib needs that path on `@INC` before
anything will boot: `PERL5LIB=~/perl5/lib/perl5 perl scripts/run_tests.pl`. Without
it the harness dies on the first module it cannot find (`Can't locate Minion.pm`)
and no test runs at all - that is a provisioning gap, not a failure.

## The runner

`scripts/run_tests.pl` first runs `scripts/guide_test.pl --strict` against its own tree
(an uncovered write action fails the landing gate before any test; a missing script is
tolerated, and `--help`/`--dry-run` skip it), then uses `scripts/run_tests_fork.pl`, which boots
`subroutines.pl` **once** and forks one child per test file. Both runners seed
the dev toolchain (`lib/JawnOS/Platform/Toolchain.pm`: cargo, java and the
Android SDK/NDK, node, go, cmake, ninja, `~/.local/bin`, `~/perl5`) into
`PATH`/`PERL5LIB`, so a landing unit or pre-push hook with a minimal PATH still
finds the tools its tests call. Under `prove`,
every file starts a fresh Perl and re-loads the app (~0.5 s, ~50 s of CPU
across the suite); the fork engine pays that once and the child inherits the
loaded code copy-on-write. A test still gets its own process, temp sandbox and
`$0`/`$FindBin::Bin`, so `use lib "$FindBin::Bin/lib"` in a test is unchanged.

Jobs default to the box's test capacity from `scripts/test_budget.pl` - the
core count minus a slice the house keeps, `clamp(int(cores / 4), 1, 4)` - and
`--jobs N` is honoured up to that capacity; `--serial` is `--jobs 1`. The engine
starts the tests that took longest last run first (a scratch cache in `/tmp`, not
repo state), so the 10-second QA tests do not set the wall time from the end of
the queue. A prove switch the engine does not know (`--timer`, `--failures`, ...)
falls back to prove automatically, as does `--prove`. The runner is what
`.githooks/pre-push` calls, with a `prove -l t` fallback when it is absent.

A test whose first 40 lines carry `# suite: fresh-perl` cannot run in the fork engine's copy-on-write, app-preloaded child (inherited Loader/AUTOLOAD and flock/app state); `is_fresh_perl` in `scripts/run_tests_fork.pl` detects the marker and `start_test` execs a clean `$^X -Ilib` interpreter for that file, reusing the same process group, timeout, slot accounting and TAP capture. Prefer making a test fork-safe; `fresh-perl` is the supported escape hatch for a lease/flock lifecycle test that is correct under prove/perl but not in the inherited child (`t/2124-agent-teams-wake.t` is the first user).

Concurrent files are safe because every one of them gets a private temp
sandbox (below) and the socket tests bind ephemeral ports. Nothing in `t/`
writes to the live database, the repo, or a fixed port; a test that needs a git
repository builds one in its temp directory. Each test child also resets the
runner's INT/TERM/HUP handlers before it starts: the runner's handler closes over
the sibling pids alive when the child was forked, so a test that forks a helper
and kills it with TERM would otherwise broadcast TERM to every sibling. The
harness's own scratch-cleanup handler is installed instead.

On the 12-core house box the fork engine finishes the suite in ~12-20 s,
`prove -l -j8 t` in ~15 s idle, and `prove -l t` serial in ~46 s. Timings drift
with load; the engine's advantage is the single boot, not parallelism alone.

## What the harness does

`use JawnOSTest;` loads `subroutines.pl` **once**, from a throwaway temp
directory containing symlinks to the real source and a minimal `config.json`.
`subroutines.pl` reads `./config.json` and requires `gb.pl`, `Websocket.pl` and
`language.pl` by relative path at boot, so it has to be loaded from a directory
shaped like the repo. The sandbox keeps a clean checkout runnable (the live
`config.json` is gitignored and install-local) and keeps `~/manager.log`,
`~/.president/` and `database/jawnos.db` out of the tests.

After loading, the process is back in the repo root and `TZ` is pinned to UTC, so
calendar assertions are civil dates rather than local-time accidents.

Exports: `root()`, `sandbox()`, `ts(year, month, day[, hour, minute, second])`
(epoch milliseconds), `ymd(ms)` (`YYYY-MM-DD`).

Two more fixtures sit beside it. `t/lib/RepoSource.pm` concatenates the files
`Manager.pl` was split into — the launcher, `lib/JawnOS.pm`, `lib/JawnOS/Manager.pm`
with its helper parts, the route table and its manifests, and the route actions —
so a test that pins a helper keeps reading all of it; it also exports the
template, JS, language, help and music sources. `t/lib/*.js` are `node`
harnesses that evaluate one browser function from `public/js/` (the behavioural
checks are skipped with a diagnostic when `node` is absent), and
`t/fixtures/packages/` holds captured package-manager metadata for the
installers' tests.

## The map — where a test lives

A test is found by what it claims, not by a central list. Every `t/*.t` carries
a `# tests-for:` header, usually with a `# covers:` sentence beside it:

```perl
# tests-for: perl/subroutines.pl lib/JawnOS/Domain/*.pm
# covers:    name formatting and path safety
```

`tests-for:` is required. It lists repo-relative globs (`*` within one path
segment, `**` across segments, a trailing `/` for a whole directory).
`scripts/tests_for.pl` resolves those globs through a reverse index (exact paths,
directory prefixes and the few wildcard globs), and also selects a test whose
body spells the changed path out: one `git grep` per path for a normal change,
or one pass over the test bodies for a bulk change. A name with no `/` (the
launcher `jawn`, a root file) matches only as a whole word there, so a test
that merely spells the project name `jawnos` is not selected for it. `covers:`
is the human sentence shown by `--list-for PATH` and `--json`; a few older
files have only `tests-for:`, so do not rely on `covers:` being present.

A markdown file still selects the header tests that name it, but not a test
whose header also claims an engine source (`engine/...`) or an engine build
script (`scripts/build_engine.pl`, `scripts/build_video.pl`,
`scripts/build_web.pl`): a docs edit never triggers an audio, video or web/UI
cargo rebuild, while the engine source path itself still selects the test.

A vendored or asset-class file (`@NOT_TESTED_LATE` in `scripts/tests_for.pl` -
`public/js/jquery-ui.js`, the vendored JS under `public/js/vendor/`, sounds,
cursor sets, images, firmware data) is claimed only by a test that **names the
file itself**: an exact path or a wildcard glob in the header, or a body
mention. A directory claim over the tree it lives in (`public/js/`,
`public/js/manager/`) is not a claim on the file, so the tests that scan that
folder are not selected for a vendored library script. A file inside such a tree
that a header does name directly (the studio pedal art, `t/74`'s logo) still
selects its claimant. `t/93-test-map.t` pins both halves.

`t/93-test-map.t` fails when a tracked test has no `tests-for:` header or a glob
matches nothing; that is what keeps the map from rotting as files move.
`scripts/tests_for.pl --gate` (the landing gate) narrows a registry or preload
fan-out file (`Domain/Loader.pm`, the Manager maps, the route rows, the
language/help registries, `perl/gb/03_engines_and_tools.pl`,
`Manager/Part29.pm`) to its pin tests instead of the hundreds of dependents;
`t/93-test-map.t` checks that mapping too; the nightly full suite still runs the
dependents.
`t/99-untested.t` is the other half: every tracked source under `lib/`, `perl/`,
`templates/`, `public/js/` and `scripts/` must be claimed by some test or named
in its `%owed` debt list, with shell, Python and vendored files exempt. A new
source file with no claiming test fails the push. Remove an `%owed` entry when
its test lands.

Two commands find a test from the code side:

- `perl scripts/tests_for.pl --list-for PATH` — the tests that claim one path.
- `perl scripts/agent_help.pl <app>` — an app's files, routes, tables and the
  tests that claim them.

Most of the suite is a foundation or a feature regression. Watch the file
header or ask the locator; a repeated prefix (`t/98-*`, `t/133-*`) is normal,
because the number orders the directory, it does not classify it.

### Foundations

| File | Covers |
| --- | --- |
| `00-load.t` | the suite's own smoke test: the core module loads, the pieces the other tests call exist, the install examples are well-formed |
| `01-names.t` | names accept every printable character: `format_name`, `unformat_name`, `path_name`, `html_name`, `http_name` |
| `02-formatters.t` | prices, percentages, numbers, number words, durations, `time_abbrev_translator` |
| `03-calendar.t` | leap years, month lengths, `calendar_shift`, nth weekday, Easter, `day_key` |
| `04-schedule.t` | `interval_parse`, `schedule_parse`/`schedule_next`, the `time_span` vocabulary |
| `05-network.t` | `ip_is_private`, `same_net_test`, `subnet_cidr` |
| `10-language.t` | the core interface catalog: every label resolves in every shipped language, placeholders survive |
| `11-help.t` | every help topic is well-formed, its `related` links and `templates` resolve |
| `12-schema.t` | `database/schema.sql` executes in SQLite; core tables, `ost`/`server_time` |
| `13-travel.t` | which device was with the person |
| `14-warranty.t` | a warranty is one value for the house, not one per device; a renewal re-anchors every record |
| `15-tier.t` | the privilege tiers behind `hooks.pl`'s `before_dispatch`, anchoring, the unknown privilege |
| `16-sync-lock.t` | the pull marker: claim vs live pid bounds, dead and legacy markers, idle values |
| `17-utility-runtime.t` | utility adoption: `lasted_run` is process state, the tunnels stall bound, and the controller fingerprint that ignores per-run stamps |
| `18-serving-probe.t` | `probe.pl` answers the master's liveness question for `./jawn`'s watchdog |
| `19-ai-limits.t` | a rate limit is not "out of credit": it clears in seconds, or at a clock time the provider states |
| `22-peer-address.t` | peer manager candidates: a stale LAN/loopback manager falls back to the fqdn, tunnel rows keep theirs |

### The pins

These are the tests that keep the tree's own indexes honest, so they are worth
knowing by name when a change moves one:

| Test | Keeps honest |
| --- | --- |
| `43-test-runner.t` | `scripts/run_tests.pl`: the fork engine, its job cap, its test-progress file, the suite-timeout cap and the prove fallback |
| `54-manager-split.t` | the Manager split: `lib/JawnOS*`, `Routes*`, `Controller/*` and the `Index.pm`/`Declarations.pm` name maps |
| `58-route-contract.t` | every route path has one action, and the table is registered in a fixed order |
| `63-js-parts.t` | a split browser script keeps its index and parts, and a lazy app's files, entry functions and toggle are mapped |
| `91-domain-loader-qa.t` | `lib/JawnOS/Domain/Loader.pm` maps every domain sub |
| `93-test-map.t` | every test declares its surface, every glob resolves, and the gate pins its registry/preload files |
| `96-where.t` | the locator: helper, domain, route, JavaScript, firmware and Android app resolution, and its map-drift report |
| `97-agent-help.t` | the generated technical brief (`agent_help.pl`) and the nightly agent index |
| `98-js-parts-check.t` | `scripts/js_parts_check.pl` reconstructs a split script byte-identically |
| `99-untested.t` | every tracked source file is claimed by a test, or named as debt |

## Rules for a new test

- Open the file with a `# tests-for:` line naming the source it pins (and a
  `# covers:` sentence). Globs that match nothing fail `t/93-test-map.t`; a new
  tracked source file no test claims fails `t/99-untested.t`.
- Pure functions first. Call a helper through its real door (`subs::…`,
  `language::…`, `help::…`) rather than reimplementing it.
- No writes to the live database, no `./jawn`, no mail, no outbound network.
  Fixture records go through the app's routes, never straight into a table.
- Pin time: pass an explicit timestamp (`ts(...)`) to anything that accepts one;
  never assert against `right_now`.
- If a test finds a real defect, pin it as a `TODO` test naming the file and
  line, rather than asserting the broken behaviour. Add it to the file that
  covers the area, and remove the `TODO` when the fix lands. A file you cannot
  cover yet goes in `%owed` in `t/99-untested.t`, and comes out when its test
  lands.
- While iterating run `perl scripts/tests_for.pl --staged --run`; before the
  commit run `perl scripts/run_tests.pl`. The pre-push hook runs the suite once
  more.
- The probes used to establish expected values live in `.shots/` (gitignored).

## Fixed from the first probe run

`time_abbrev_translator` (`subroutines.pl`) used to read a unit only when it was
written as a no-space shorthand. `2d` was two days, but `2 days` read as two
minutes, `2days` as two seconds, and `1 hour 30 minutes` as thirty-one minutes.
The reader now splits compact, joined and spaced forms into number/unit tokens,
and `t/02-formatters.t` covers each spelling. `interval_parse` was already
correct and is unchanged.

## Open - flakes under parallel load

Runs on 2026-11-15 kept failing one file at a time: `t/57-control-socket.t` twice
(both on a landing), then `t/177-refresh-probe.t` and `t/277-note-legacy-outer.t`
- a different file every time, never the code that had just changed.

**Measured** (this box, 8 cores, other work running throughout; a worktree pinned
at v0.1.3029 so the tree could not move under the suite):

| pass | jobs | load in → out | result |
|---|---|---|---|
| 1 | 2 | 18 → 31 | `t/249-peer-manager-refresh` (13, 14) |
| 2 | 2 | 5 → 9 | `t/75-store-register` |
| 3 | 2 | 6 → 18 | `t/227-platform-process` (102), `t/57-control-socket` (61) |
| 4 | 2 | 14 → 37 | clean |
| 5 | 1 | 32 → 22 | clean |
| 6 | 1 | 20 → 13 | clean |

Every file named above passes alone (0 failures each). The failures follow
`--jobs 2`, not load: pass 3 failed starting at load 6, while pass 4 passed
ending at 37. So this is contention between test children, not a slow or broken
test.

Three of them assert a wall-clock window, and now wait for the condition instead
of racing a deadline (2026-11-15):

- `t/227` gave a reaped grandchild 5s; it gets 20s, because a loaded box is slow
  to reparent it to init and reap it.
- `t/57` had two timing assumptions. The stand-in master closed its socket right
  after reading the request, so the close could beat the client's timeout and
  read as a closed socket; it now holds the line until the caller gives up. And
  the test wrote the record before calling `send`, so on a loaded box its stamp
  could fall outside the client's one-second grace; the stand-in master now
  writes the record after reading the request, as the real one does.
- `t/177` appended one line after a blind 1s sleep; it now appends for as long as
  the collector runs, so a line always follows the collector's open, whichever
  moment that is.

Every run also says which commit it tested - the summary line ends `(HEAD
<short>)` - and a run whose HEAD moved prints a warning naming both trees, so a
suite that spans an auto-update can no longer be credited to the wrong commit.

`t/249` was not a race at all: the probe it exercises calls `peer_secure_url`,
which reads a house CA off the filesystem and dials the candidate's TLS port for
real. On a checkout that has `server/house-ca.pem`, with a live peer on the
tailnet, it verified a certificate and returned the TLS port - the two failures
the ledger recorded. The file stubs it now, and `t/187-house-ca.t` owns the
certificate side against a listener it starts itself. Its roster block copies
`lib/JawnOS/DB.pm` into the temp tree with `scripts/house_ca.pl`, because the
script opens `remote_machines` through the JawnOS::DB adapter.

`t/187-house-ca.t` also pins crypto profile S4 (docs/crypto-profile.md): the house CA and every peer
leaf key are ECDSA P-384 (`secp384r1`) signed with SHA-384, the fresh-install placeholder in
`lib/JawnOS/Platform/TLS.pm` is ECDSA P-384 rather than RSA-2048, `house_ca.pl init --force` rotates
the CA, keeps the outgoing certificate at `house-ca-previous.pem` and writes the trust bundle
`house-ca-bundle.pem` that `subs::peer_ca_file` prefers during the dual-trust window, `verify`
trusts a pre-rotation leaf against the previous CA, and `retire-previous` drops the previous CA and
rewrites the bundle to the current CA only. Step 2 (job `00001347`,
`t/2382-crypto-s4b-mldsa.t`) adds the ML-DSA-65 CA (`house-ca-mldsa.{key,pem}`): `issue --pq` /
`peer --pq` write ML-DSA-65 leaves (`peer-pq-*`), `verify` accepts P-384, ML-DSA-65 and pre-rotation
leaves of either kind, and the trust bundle carries both current CAs plus both previous CAs during
the window. Slice 7 (`t/2384-crypto-s7-margin.t`) adds the ML-DSA-87 root CA
(`house-ca-root.{key,pem}`) that signs the ML-DSA-65 CA, so the bundle holds three current CAs
(root, P-384, ML-DSA-65) and six during the rotation window (the previous root, P-384 and
ML-DSA-65 CAs) - which is why the counts in `t/187-house-ca.t` and `t/2382-crypto-s4b-mldsa.t`
read 3, 6 and 3 now.

`t/75` cannot fail by assertion (it ends in `done_testing`), so a run with no
`not ok` had a child that stopped before its plan - and the fork engine lost the
reason, because TAP went to a block-buffered STDOUT. That is fixed: the child's
STDOUT is autoflushed, and a failure with no output names the exit and signal
(`(no output; the child exited 3 before printing TAP)`). Its relative reads are
anchored to `root()` as well. The trigger is still unknown; the next occurrence
will say which kind of death it was.

Until then: a lone failure is a flake only after that file passes alone. Re-run
the gate deliberately rather than editing a test that is not broken (the landing
rule allows one deliberate re-run; `--jobs 1` is the softer setting).

Every suite now draws its children from one per-user pool of slots
(`scripts/run_tests_fork.pl`), so agents iterating at the same time share the
box's test capacity instead of each starting that many. `scripts/test_budget.pl`
sizes it: capacity is the core count minus a headroom of `clamp(int(cores / 4),
1, 4)` - 6 on 8 cores, 12 on 16, with no eight-core cap - and the reserve is a
third of that. `--slots N` sizes it, `--no-pool` turns it off, and a suite
started from inside a test bypasses it automatically. The pool is role-aware:
`JAWNOS_TEST_ROLE=iterate` (the default) may lock `capacity - reserve` slots,
while `land` may lock any, so the lander's reserved slots survive a busy agent.
`JAWNOS_TEST_RESERVE` defaults to a third of the capacity, clamped to
`capacity - 1`. A landing wave writes a gate lease beside the pool; while it is
live an iterate suite starts no new child beyond `capacity - jobs`, and a
running child finishes rather than being killed. The lease belongs to the
process that wrote it: `gate_write` keeps a live foreign lease and `gate_clear`
clears only its own, so a fixture or promotion cannot erase a running wave's
lease. Before its `# suite: exclusive` phase the land runner raises the lease to
the whole `capacity` (`TestBudget::gate_claim_all()`), so an iterating suite's
share drops to zero, its running children drain, and the exclusive test gets
every slot instead of waiting until the suite timeout (job 632). A red wave's
suite is retried
once, on only the files the first run named as failed. Children run at nice
10 by default (`--nice 0` disables), and the
lander passes `--nice 0` so the gate wins over the agents it serializes. A test
that spawns a compiler or a process tree asks for several slots with
`# suite: slots N` instead of serialising the whole suite. A test whose process
tree the pool cannot account for (the crate build and its four test targets)
still needs `# suite: exclusive`, which runs it after the parallel phase and
gives it the whole pool for that role. With no absolute override, a test's
timeout is `clamp(10 x its last recorded
duration, 120, 1800)` seconds, or 600 s when the hints do not know it, so a slow
test under load is no longer killed at the same limit as a 1 s test. The whole
run also has a wall-clock cap: `--suite-timeout N` (or `JAWNOS_SUITE_TIMEOUT`)
defaults to 600 s for the land role and is off for iterate; at the cap the
runner kills its children and fails with `Result: FAIL (suite timeout)`, which
also bounds an `# suite: exclusive` test waiting for the whole pool. Prefer the
fix at the race. The pool bounds contention; it does not excuse a race - a test
that still fails alone is still a defect.

`t/332-engine-build.t` was the exception: it failed in every parallel suite and
passed alone. It runs the crate's own `cargo test`, and two of those tests
assumed an unloaded box. A noisy first clock probe could map a take before the
master's zero; the stamp was clamped but the take still advanced, so the frames
before zero were silently dropped. The take now raises its intercept and starts
at zero, keeping every frame. And one socket test stopped a take before the
engine had clocked a block; it now waits for `frames > 0`, as its siblings do.
Both are fixed where they raced, not by serialising the suite.

`table` is not a lab for this: six of its seven failures reproduce alone, because
it is not provisioned like a dev checkout - no `.githooks` installed (`t/136`),
and the tools `t/172`, `t/190`, `t/239`, `t/249` and `t/298` need are absent.
Only `t/93-test-map.t` failed under load there and passed alone.
