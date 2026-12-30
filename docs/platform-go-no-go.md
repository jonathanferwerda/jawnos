# P0 go/no-go — native Windows

**Decision: GO.** P0 asked one question (roadmap §8): can the tree boot, serve
and restart with no Prefork, no PTY, no `use threads` and no UNIX socket? On
Linux it can, end to end. Nothing P0 found blocks P1. The Windows rows in
Appendix B are open for one reason only — there is no Windows box — and each is
already a P1/P3 task listed below.

Measured at v0.1.2477 on a throwaway Debian 13 LXC (4 cores, 4 GB) with no other
checkout on it, `JAWNOS_PORTABLE=1 JAWNOS_TRANSPORT=tcp`, a temp `HOME` and a
fresh `database/jawnos.db` from `database/schema.sql`; the two-checkout case ran
on the house box; the Windows and Linux rows ran on the `platform-p0` workflow's
runners at v0.1.2482. Run detail: `docs/platform-p0.md`.

## What P0 proved

- **Boot and serve.** The panel answered 200 on the working port. `/manager/health`
  is an unauthenticated route (`lib/JawnOS/Routes/manager_misc13.pm:31`, action
  `lib/JawnOS/Controller/manager_misc13.pm:568`) and answers 200 on the house tree;
  the literal request was not repeated on the smoke box, which is the one check to
  repeat in P1's CI.
- **Process shape.** 24 `President.pl`, one per server purpose, no Prefork parent
  and no worker pool; the app's ports 46200-46205 and the shared ws port 46301.
- **Conduit.** The tree's fd0 and fd1 are both pipes. No PTY anywhere in the run.
- **Restart.** A warm restart through `scripts/restart.pl` was accepted and
  verified in 0.8s and the tree came back. The first (cold) verify guard took
  ~5 min, past the client's 150s default; the record still landed and the tree
  returned. Use `--timeout 600` once per checkout.
- **Private surfaces over TCP.** Control answered the status JSON with the
  transport token, the log client returned bytes with the token in its first
  line, and the process watch returned a 1451-byte Sereal frame with the token in
  the record. Same JSON lines as before; the watch frame is unchanged.
- **Two checkouts, one box.** Stopping a second checkout's master left the first
  checkout's 24 Presidents with identical pids and its panel at 200.
- **Suite.** `JAWNOS_PORTABLE=1 perl scripts/run_tests.pl --jobs 2` → 333 files,
  14,493 assertions, PASS.
- **Probe.** `JAWNOS_PORTABLE=1 JAWNOS_TRANSPORT=tcp perl scripts/platform_probe.pl
  --json --check` → `use_fork: 0`, `use_pty: 0`, `use_unix_socket: 0`,
  `transport: "tcp"`, `missing_required: []`.
- **Windows CI.** The `windows-latest` job runs the probe on Strawberry Perl:
  `os: MSWin32`, `mode: portable`, `use_fork: 0`, `use_pty: 0`,
  `use_unix_socket: 0`, `transport: "tcp"`, `missing_required: []`. Its first
  run exposed two probe bugs — an unconditional `getpwuid`, and a local::lib scan
  that missed Windows arch names — both fixed in v0.1.2482; before that the job
  died at compile time and reported nothing.
- **macOS is dropped (2026-12-25).** `macos-14` could not run on the current plan, and the
  macOS target is no longer part of the roadmap.

## Appendix B, answered

| # | Question | Answer | What closes it |
|---|---|---|---|
| 1 | Boot and serve `/manager/health` with `fork` disabled? | **Proven on Linux.** Panel 200 under portable mode; the route is unauthenticated and 200 on the house tree. | One curl on the next portable run, then a CI assertion. |
| 2 | Does one `Mojo::Server::Daemon` per purpose replace Prefork (main, websocket, alarm, teletype)? | **Yes, mechanically.** One Daemon per purpose served the panel, the ws port and the private surfaces. Throughput is not measured: one Daemon serializes a blocking handler, and P0 did not profile routes. | P1 profiles the routes that block before choosing N Daemons vs Minion. |
| 3 | Do background jobs (upgrades, coding, tunnels, sync) run through Minion or a managed worker? | **Proven on Linux.** Minion with the SQLite backend, the coding daemon outside the tree (`coding.pid`, `coding-queue.db`), and the utility runner (24 slots; remote sync, worktree gc, weather and an app release in the run log). | The spawner is still `fork()` — see the P1 condition on the process layer. |
| 4 | Does the master's output work without a PTY, or does ConPTY work on the minimum Windows version? | **Without a PTY.** fd0/fd1 are pipes; master output, the log view and control all worked. ConPTY is not needed for the master. | A pipe runner replacing `ReadWriteFork` is P1 work, not a ConPTY question. |
| 5 | Do control/log/watch work over loopback TCP with the existing token and the same JSON lines? | **Yes.** Control and log use the same JSON lines with the same token; watch stays a 4-byte length plus Sereal, whose record carries the token. All three round-tripped on the smoke box. | Nothing; pinned by `t/222` and `t/228`. |
| 6 | Does the parent guard survive a killed master (Job Object or watchdog)? | **Partial.** `parent_guard.pl` exists and ran (`jawn guard`), and a deliberate TERM runs `shut_down` correctly. A SIGKILL of the master was not exercised. Windows needs `TerminateProcess`/Job Objects — `lib/JawnOS/Platform/Process.pm:150`. | A kill -9 test on Linux; Job Object design in P1, acceptance in P3. |
| 7 | Does `manager_killer` find the right processes through `Win32::Process::Info`/`tasklist`? | **Linux:** yes, and now scoped to its own checkout (`t/78`, plus the two-checkout run). **Windows:** open — the script reads `/proc` directly and the `Platform::Process` Windows backend is not written. | The P1 backend; see the checkout-identity note below. |
| 8 | Do the XS modules build and load under the chosen Strawberry Perl? | **Proven.** The `windows-latest` runner builds and loads the set: CryptX 0.091, DBD::SQLite 1.78, Net::SSLeay 1.96, Sereal 7.001, Mojolicious 9.54, `missing_required: []`. The only modules absent are `ReadWriteFork` and `IO::Pty` — the two the P1 process layer replaces. | Nothing for P0; keep the job green as the regression guard. |
| 9 | Do the fixed and tunnel port ranges pass Windows Firewall on a private network? | **Open.** On Linux the app's Daemons bind `0.0.0.0` (46200-46205); the master's private surfaces bind `127.0.0.1` (46207-46209), so only the app range needs a rule. | An installer rule for the app range on private networks; an acceptance run on a real LAN. |
| 10 | Does the Qt shell's `--probe`, the app-key bridge and the plain loopback WS path all pass? | **Partial.** The shared ws port bound and the worker answered (ws round trips in `t/228`); the Qt shell and the app-key bridge ran on the house box but not against a portable tree — the smoke box had no display. | Run the desktop app against a portable tree on a Linux desktop or VM; then Windows. |

### VM200 evidence (2026-11-10)

Windows 11 x64, 4 cores/8 GB, on ks5; `.shots/AGENT-CHECKPOINT.md` v0.1.2536-2612:

- seven listeners on 3000 and 45545-45550, plus the master's loopback control/log/watch;
- `curl -k https://127.0.0.1:45545/manager` → 6,707 B `<title>Gate</title>`;
- a cold bootstrap DB of 524,288 B built from the seed, and an LF certificate/key;
- boot noise: 0 (the setup-tool noise is gone in v0.1.2602);
- **clean install (v0.1.2612):** delete the tree, extract, copy `config.json.example` to
  `config.json`, start — `/manager` and `/manager/health` 200 on the first attempt with no
  `sqlite3`, `tail` or `getpwuid` step;
- **still open:** restart. The master accepts the control connection (`CTRL ACCEPT`) but the
  accepted stream's read never fires (`CTRL READ` absent), so `restart.pl --status` times out and
  clients sit in `CLOSE_WAIT`.

## Conditions on the GO (P1 input)

1. **Process layer.** Replace `Mojo::IOLoop::ReadWriteFork` (`jawn:334`,
   `jawn:1695`, `lib/JawnOS/Manager.pm:96`, `lib/JawnOS/Domain/Ble2.pm:644`,
   `lib/JawnOS/Manager/Part25.pm:43`) and the nine raw `fork()` sites
   (`Domain/Process.pm:374`, `Domain/Coding.pm:640`, `Domain/House.pm:552`,
   `Domain/Network.pm:511`, `Manager/Part06.pm:200,256`, `President.pl:712`,
   `parent_guard.pl:44`, `President/prefork_autoscale.pl:32`) with one supervised
   spawn: `Win32::Process` plus a Job Object on Windows.
2. **Checkout identity without `/proc`.** The sweeps now keep to their own
   checkout by reading `/proc/<pid>/cwd` (`jawn` `pid_in_tree`,
   `scripts/manager_killer.pl --cwd`). Windows does not hand out another
   process's cwd cheaply, so the portable answer is to spawn children with the
   **absolute** checkout path (the command line then names the checkout) or pass
   `JAWNOS_TREE` in the child environment. Do not rebuild the Linux trick on
   Windows.
3. **`Platform::Process` backend.** Windows (`tasklist`/`Win32::Process`)
   replaces the `/proc` reads in the reaper, the guard and `manager_killer`.
4. **XS in CI.** The Windows job already proves the set builds and loads; keep
   it green and pinned.
5. **Qt and WS against a portable tree.** `--probe`, the app-key bridge and a ws
   round trip with no Prefork behind them.

## P1 status (2026-11-10)

**P1 is complete on Linux.** The seams (`Process`, `Net`, `Mdns`, `Audio`, `Serial`,
`Print`, `Shell`, `Paths`, `Ports`) and the process model (`Job`, `Server`, `TLS`,
`Runner`) exist, each keeps today's Linux behaviour, and the capability probe asks
them instead of reading a hand-written tool list (v0.1.2584). Per-module state and
the test numbers (`t/227`, `t/230`, `t/240`, `t/242`-`t/246`) are in
`docs/platform-roadmap.md` §8.

**Windows-side P1 conditions (VM200):**

- **Condition 1 — partly.** The runner seam and `Runner/Windows.pm` (v0.1.2508,
  `t/232`, `t/231`), no-fork servers (`Platform/Server.pm`, v0.1.2530), named jobs
  (`Platform/Job.pm`, v0.1.2532) and the Windows `Process` backend (including
  `taskkill /F` signals, v0.1.2589) landed. The Job Object for the parent guard is
  still open.
- **Condition 2 — open.** Spawns still use relative paths (`jawn:386-387`,
  `lib/JawnOS/Platform/Job.pm:33`); the absolute checkout path or `JAWNOS_TREE` is
  not passed yet.
- **Condition 3 — landed.** `Platform::Process` has a Windows backend
  (`tasklist` + `Get-CimInstance Win32_Process`, Linux-compatible units, v0.1.2589, `t/227`). It is
  fixture-tested on Linux; the live guard/killer path on VM200 is not yet asserted. The `Net`,
  `Mdns`, `Audio`, `Serial`, `Print` and `Shell` bodies remain.
- **Condition 4 — done.** The Windows XS job is green (`missing_required: []`).
- **Condition 5 — partly.** The panel is served on VM200 (`curl -k` returns
  6,707 B, `<title>Gate</title>`); the Qt shell has not run against the portable
  tree yet.

**Idle polling of the prefork autoscale supervisor (2026-12-30, job 00000895).**
The supervisor's `fork()` site named in condition 1 is unchanged (still a raw
fork for the Windows process layer to replace). Its 0.5 s loop now caches the
manager start time captured before fork (no `/proc/<parent>/stat` re-read per
tick), skips `/proc/<parent>/task/<parent>/children` when an idle pool cannot
grow or shrink, and skips `opendir` on an unchanged empty busy-marker folder;
the /proc-less fallback and the grow/shrink semantics are unchanged.

## What would stop it

One row is left as a stop condition: **Q6**, if the minimum Windows version
gives no Job Object equivalent for the guard. That would stop the native path
and take `docs/migration-roadmap.md` (roadmap §10). **Q8 is proven** on a real
Windows runner.

## Security hardening note

`lib/JawnOS/Manager/Part25.pm` (`mail_checker`): the `incoming_data` settings sync now applies only to house (resident/citizen) sessions; guest/visitor tickets cannot push mail settings through the `/mail/homepage_form` poll. This is an authorization tightening only - mail settings remain house configuration, the dedicated POST endpoints already required the citizen rung, and no route, API, schema or normal mail flow changes.
