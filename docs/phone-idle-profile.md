# Phone screen-off idle profile

How the phone's idle CPU was measured and what each slice removed (jobs 451, 464,
471, 472, 482, 492). Use `perl scripts/remote_machine.pl ssh phone` and read
`/proc/<pid>/io`, `/proc/<pid>/status` and `/proc/<pid>/stat` of the app's own
pids (the ssh user is the app uid). The phone has no strace/perf, so deltas over
a short window are the tool: `rchar`, `syscr`, `syscw`, `voluntary_ctxt_switches`
and the utime/stime ticks in field 14/15 of `stat`.

## What was fixed

- **464** — the claim-board watcher skips non-coding-box machines before the
  roster scan, and the utility slot returns on `claim board: not a computer or
  server` before the four sibling sweeps (`utility_jobs.pl`). Phone
  `intelligence_claim_watch` dropped to 0 rows / 0 ms.
- **Utility pass cap** — the pass cap is two started jobs per five-second tick,
  and a watcher tick that only returns its gate verdict (not a computer or
  server, not the coding box, not in view) now gives its slot back instead of
  counting as started. Without that, both 4–5s watchers filled the cap every
  tick on a laptop or phone that adopted the default intervals and
  `remote_machine_sync` never ran, so the house's ten-minute `ai_balance`
  reading stayed stale on those machines. A standing verdict also holds the
  watcher a minute out and a gate-only tick writes `utility_idle`, so the
  phone can release the CPU between wakes (`t/2232-watcher-gate-pass-cap.t`).
- **471** — baseline screen-off measurement on battery: 25.6% CPU of one core,
  ~3%/h drain, top workers peer, `./jawn`, utility, lan presence, slow loops.
- **472** — `subprocessor_heartbeat` throttled 1s → 10s (shortest lease is 2m),
  and the 9 KB `utility_controller` settings row is fingerprinted so it is only
  rewritten when it changes instead of every 5s.
- **Idle utility_controller tick (2026-12-30, job 882)** — the controller decoded,
  fingerprinted and (stale) re-encoded the whole synced `utility_controller` JSON
  on every 5s tick even when the stored string was byte-for-byte what it already
  held. On dev the 89,420-byte `__president` blob (11 machine rows × ~34 jobs)
  measured 36.3ms CPU for `Mojo::JSON::decode_json` and 15.5ms for the `JSON::PP`
  canonical `utility_controller_fingerprint` per tick (~52ms every 5s).
  `perl/utility_jobs.pl` now caches the decoded tree by its raw stored string and
  skips the fingerprint and encode on an unchanged idle tick; a copied runtime
  stamp, a migration, a decoded change or a job that ran gates the rest, so
  persisted bytes and write timing stay identical to the uncached path. Measured
  after: an unchanged idle tick does 0 decodes, 0 fingerprints, 0 encodes, 0
  writes. `t/2019-utility-run-cost.t` mocks the controller step by step and pins
  those call counts and the stored row; `t/17`, `t/183`, `t/2232` stay green.
  With the F9 adoption cutover (job 00000927) the same harness stubs the Rust
  `adopt` helpers (`utility_rust_adopt_row`, `utility_rust_status`,
  `utility_rust_prune`) as unavailable, so it measures the flag-off Perl path.
- **Cached controls stay JSON-safe (2026-12-31)** — adoption aliases the live
  `%gb::timeouts` row into the cached `utility_controller` tree and
  `utility_definer` puts job `subroutine` CODE refs on it. The cached tree kept
  those refs, so `utility_controller_fingerprint` (JSON::PP) and
  `encode_json $controls` died on every 5s tick with `encountered CODE(...), but
  JSON can only represent references to arrays or hashes`, while the cache kept
  returning the same polluted tree — `git_sync` never ran and the tree stopped
  auto-updating. The fingerprint now drops `subroutine`/CODE fields, and the
  stored blob is encoded through `utility_controller_json_safe`;
  `t/2019-utility-run-cost.t` drives an adoption tick with a live subroutine
  ref and pins the stored blob without it.
- **482** — appointments sync keeps the stored baseline even when it equals the
  peer summary and compares by total row count when no baseline exists, so the
  hub no longer reads the whole appointments table every cycle.
- **492** — `jawn` loads `Mojo::IOLoop::ReadWriteFork` under a local
  `WAIT_PID_INTERVAL=1`, so the tree child's exit is polled once a second
  instead of 20 times; `t/54-jawn-launcher.t` pins the setting and the module
  constant.

- **Slice B (job 00000883)** — `perl/jobs.pl`'s utility-functions job woke every 2 s for a heartbeat that is throttled to 10 s and a status-file fallback the master already settles at boot; the timer is 10 s now (30 callbacks/min -> 6, measured in an isolated Mojo::IOLoop harness: 5 callbacks/12 s at 2 s vs 1 at 10 s, CPU below 0.1 ms). The whisper-server loop no longer opens a loopback TCP probe every 30 s while neither a fresh demand nor its own server is present: the probe only decides those two branches (`$recent`/`$server_pid`), so an idle machine stops paying a failed connect 2/min. `t/234-background-rate.t` pins both; the resident-loop leases and heartbeats are unchanged.

## Master wake rate

Measured on the phone's `./jawn` master (per-second deltas, screen off, battery):

- Before 492: ~20–26 voluntary context switches/s in a ~50 ms cadence, 4–5
  reads/s (~31 B/s, the 1s tick's status/pid reads), ~0.02–0.04 s CPU per second
  (~2–4% of one core). `syscw` was 0.
- Cause: `Mojo::IOLoop::ReadWriteFork::SIGCHLD` waits for its child with
  `waitpid(WNOHANG)` on a recurring 0.05s timer (`WAIT_PID_INTERVAL`, read when
  the module loads). The master awaits its pty tree child that way for the
  whole session, so the event loop woke 20 times/s to reap a child that lives
  for hours.
- Fix (492): `jawn` loads `Mojo::IOLoop::ReadWriteFork` under a local
  `$ENV{WAIT_PID_INTERVAL} = 1` before any runner exists, so the master polls
  once a second and no worker inherits the slower poll. Reproduced on dev in
  isolation: default 38 switches/2s, `WAIT_PID_INTERVAL=1` 2 switches/2s.

The `ps` `%CPU` column is the lifetime average (5+ hours at last check), so it
lags a fix by hours; measure `stat`/`status` deltas over a short window instead,
and identify the process by its arguments: the `jawn` master is the parent of
`./perl/President.pl`, while a pid named `... guard` under `President.pl` is a
verify guard, not the master.

## Reading the numbers

`voluntary_ctxt_switches` counts blocking calls (the event loop's poll and any
blocking read); `syscr` counts read/open on files and sockets; `syscw` is writes.
A steady 20 switches/s with almost no reads on an idle master is a polling
timer, not I/O: sample the switch times at ~8 ms resolution to see the cadence
(a 50 ms interval points at a 0.05s recurring timer).

## Re-measure after landing

Once the phone runs the landed version and the app has restarted, find the
master by its arguments - the `jawn` process that is the parent of
`./perl/President.pl`, not a `... guard` under `President.pl`:

    perl scripts/remote_machine.pl ssh phone -- \
      'ps -eo pid,ppid,pcpu,etime,args | awk "/jawn|President/ && !/awk/ {print}"'

Read `voluntary_ctxt_switches` (status) and `rchar`/`syscr`/`syscw` (io) over a
10 s window: expect 1-3 switches/s instead of ~20/s, ~4-5 reads/s for the 1 s
tick, and the master's CPU share near its tick cost rather than 2-4% of a core.
On the hub, `~/sync.log` should show the appointments pull with `moved:0` (the
count-only bootstrap) and no whole-table read.
