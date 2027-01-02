# Run & restart (master plumbing)

Moved out of `AGENTS.md` (a per-task reference, not an every-request map).

## Run & restart

- **Entry:** `./jawn` (master) → `President.pl` in a PTY → workers keyed by `$ENV{PURPOSE}`
  (`manager`, `websocket`, …) running `Manager.pl`, `Websocket.pl`.
- **Boot browser open:** `open_browser: yes` on a `computer` device opens the house URL with
  `system(program, …)` — the program name is the first argument (`cmd.exe`, `open` or
  `sh -c chromium`). A stray `1` there made Perl exec `"1"` and log `Can't exec "1"` on
  every boot (fixed 2027-01-02, job 00001407; pinned by `t/2388-president-open-browser.t`).
- **Agent toolchain environment:** `./jawn`, `perl/President.pl`, the test runners
  (`scripts/run_tests.pl`, `scripts/run_tests_fork.pl`) and `scripts/agent_write_mcp.pl`
  apply `lib/JawnOS/Platform/Toolchain.pm` to `PATH` and `PERL5LIB` — cargo, java and the
  Android SDK/NDK, node, go, cmake, ninja, `~/.local/bin`, `~/perl5` — so a service unit,
  a desktop launch or an SSH-launched editor starts agents with the same tools as a login
  shell (the Coding agent's `run`/`terminal` verbs and the MCP `jawnos_run`).
- **Log:** `~/manager.log`. Every worker and the master append through `JawnOS::Log`
  (`lib/JawnOS/Log.pm`), not a bare `Mojo::Log`: its `append` takes the log file's flock
  non-blocking (`LOCK_EX|LOCK_NB`) and flushes each line, so one worker stuck in a write
  cannot wedge the others. `Mojo::Log`'s blocking `LOCK_EX` did exactly that on 2027-01-01:
  one stuck worker held the lock, every other worker and the master queued on it
  (`locks_lock_inode_wait`), dev's Manager :3001 backed up 2500 connections and the
  laptop's Claims panel timed out at 30s. Recovery, if `locks_lock_inode_wait` shows up
  again: find the holder in `/proc/locks` (the first pid on the `~/manager.log` inode) and
  `kill -9` that one worker; the master respawns it and the lock frees. **DB:**
  `./database/jawnos.db` (SQLite, WAL) — the live house DB; query that one, never another
  file that looks like a database.
- **Restart:** `perl scripts/restart.pl --reason "v<version> - <summary>"` — it asks the master over
  `~/.president/control` and **waits for the verdict**: exit 0 accepted (and verified), 1 refused with the
  report naming the file, 2 no master / no answer, 3 asked through the status file with no verdict.
  `--status` shows what the master is doing and why it last restarted; `--verify` runs the guard and
  changes nothing. Never restart blind: the old channel (`printf 'restart' > ~/.president/status`) still
  works and carries a reason (`restart: <reason>`), but it cannot tell you it was refused, and an agent
  that waits it out loses minutes on a tree that was never coming. Every restart writes

  `~/.president/restart.json` (the last one: reason, source, who asked, guard verdict, version) and
  appends to `~/.president/restart.log`; master-watchdog recoveries land there too, so "why did it
  restart at 3am" is a file read, not a guess. Don't start `./jawn` yourself; never leave a detached
  process.

  **A restart is two frames and then a record.** The master acknowledges the request the moment it
  reads it (`{"ack":1,"state":"verifying"}`) and sends the verdict when the guard lands, on the same
  connection. A cold guard is minutes, so a caller that gives up hears *accepted, still verifying*
  (exit 2) instead of silence. The record is written **before** the tree is swapped and before the
  verdict is sent, so it also answers when the reply itself is lost (a master re-exec, a stream that
  stopped being read): `control::send` returns the record with `from => 'record'`. If the control
  socket does not answer at all, `restart.pl` orders the restart through the status file — which the
  master's own tick reads every second and which needs no listener — then waits for the record (exit 0
  accepted / 1 refused by the guard / 3 ordered, no verdict yet). `--no-fallback` keeps the strict
  reading: a silent socket is an error, exit 2.

  **The master publishes the truth.** `~/.president/status` said `good` through a Windows afternoon in
  which only the master was left: the tree writes `good` for itself at boot and nothing took it back.
  The master now writes `good` only while the tree answers and `frozen: <why>` otherwise (the restart
  sequence, the watchdog's verdict, the boot watch's give-up). A boot that never comes up is retried
  three times (~9.5 min bound with the 180s grace), each attempt recorded as `refused: boot` with the reason in
  `restart.json`, and then the master stands down so a launcher starts a fresh one.

  **The liveness probe waits for a busy tree.** `perl/probe.pl` `watch_policy()` asks
  a port for `/manager/health` with a **5s** timeout (it was 2s), three misses 3s
  apart (~21s) calling the tree down. On a loaded box the health route queues behind
  the tree's other requests — the dev box under build/test load (load average ~25)
  queued it behind 3-14s board reads (`claims_source`, `landing_queue`,
  `agent/host/agents`) on the 2-5 worker pools — and three 2s probes restarted an
  answering tree every 2-3 minutes for four hours (2027-01-01, job 00001401), which
  then starved the boot until the 90s boot watch killed it too and left the box down
  for minutes while the laptop's in-app IDE relay got no answer. The probe's own
  alarm still bounds a stalled read, so the master cannot wedge on it.

  **An overloaded box still outruns the policy (measured 2027-01-02 04:20-04:31 UTC,
  dev, 8 cores, load average 23-28).** With the 5s probe and 180s grace live
  (v0.2.67), `/manager/health` still took 40-261s under the load - the main workers
  sat behind the land trains' test suites, cargo/qemu/gradle builds and Coding
  processes - so the watchdog still called the tree down at ~24s twice more
  (restart.json 04:28:24 and 04:31:18, v0.2.70/v0.2.71) and the laptop relay saw
  `refused the connection` while it restarted. A long-lived
  `scripts/agent_write_mcp.pl` child was also burning ~59% of one core and ~1.6 GB
  RSS after 6h44m (pid 318298 at 04:32 UTC - check for a leak/spin). The policy is
  the right shape for a busy tree; the remaining driver is the machine's load, so
  the next step is to cut the load (pause the trains' heavy suites) or raise
  strikes again only with a measurement in hand. Follow-up job 00001413.

  The master re-verifies the tree before it kills anything, and caches the verdict per file **content**
  in `~/.president/verify-manifest`: a restart with nothing new to judge is ~0.4s, a cold sweep (no
  manifest, new manifest version, `node` newly installed, or the last run failed) is ~2 min. Delete that
  file to force a full re-check; a failing run never updates it.

  The two sockets in `~/.president`/`~` are the master's: `control` (above) and the watch socket. Both are
  bound with `FD_CLOEXEC` and their `MOJO_REUSE` entry is dropped (`private_unix_listener` in `./jawn`) —
  Mojo otherwise expects a re-exec to inherit the fd, and with the fd closed but the entry kept, the next
  reload dies in `listen()` and the socket silently never comes back.

  **One master is a lock, not a query.** A launch takes a non-blocking exclusive `flock` on
  `~/.jawnos-master.lock` before the watch/pid checks and holds it for the master's lifetime; the kernel
  releases it on death, and it lives outside the `~/.president` wipe. A busy master — `restart_commit`
  blocks this loop for up to twenty seconds — therefore cannot be mistaken for a dead one. The fallback
  for a master that cannot answer the three-second watch query is `~/.president/master.pid`, which the
  master writes after the wipe and which must name this checkout's `./jawn` (command line plus cwd).
  `~/.president/pid` is the **tree's** boot stamp (`Generate::jawn_boot_stamp` reads it) and must keep
  changing per tree boot; it is not the master's identity.

  The tree's first utility tick names both ends: `master=<pid> tree=<pid>`. Two different master pids
  are two masters (the 2026-11-25 duplicate schedulers were exactly that); the same master pid is a
  replay or a leftover child.

- **A restart keeps the model server.** `ollama serve` is double-forked out of the tree and the
  named sweep is told `--keep-ollama`, so a restart leaves it running for Zed and the Guide; a
  deliberate Stop does not pass the flag and takes it down. The tree that comes back reuses the
  server that answers on 11434, waits out a dying one, and starts a detached one only when none is live.
  The intermediate setsid's before the second fork, so the job wrapper's group cleanup cannot take it while it is being born.
- Status values: `good` / `restart` / `frozen` (`frozen: <why>` when the master knows the reason).
- Restart needed? `.ep` **no** (mtime checked per request) · `.pl`/`.pm` **yes** (`perl -c perl/Manager.pl`
  first) · `public/js/*.js` **no restart** — static assets revalidate (`no-cache` + ETag/Last-Modified), and
  the manager's scripts come from `/js/manager/bundle.js`, which the app rebuilds from the files' mtimes and
  the browser revalidates by ETag.
- **An asset-only landing does not restart the tree.** When every path a landing touched is an asset
  (`public/`, `templates/`, or prose/tests/firmware), `agent_land.pl` and `land_coordinator.pl` fast-forward
  the primary and touch `~/.president/asset-revision` instead of calling `restart.pl`. The git watcher uses
  the same classifier (`LandQueue::landing_restart_plan`) on the paths a pull moved, so a JS/CSS/template
  pull also skips the boot. Running workers stat that marker: `subs::code_revision` re-hashes only the asset
  parts (js/css/views/shell) and leaves the frozen `server` part, commit and fingerprint alone, while
  `subs::jawn_version` forgets its cache so cached renders and the `?string=` buster follow the new `VERSION`.
  The websocket worker notices the parts moved on its next beat and sends them, so an open page follows a
  script change without a boot; a CSS/template change is applied in place. A page can also pin itself to
  the build it loaded (the IDE's Detach): a script change then waits as the press-to-update note, even on
  a hidden tab, while CSS, templates, widgets and chunks still land. A prose-only landing has no asset
  part to move, but its `VERSION` did, so it touches the marker too - that is what keeps `jawn_version` in
  step and stops the desktop supervisor from seeing a mismatch and restarting the tree. A `.pl`/`.pm`,
  `database/`, `jawn` or `config.json` change still restarts, as does any path the classifier does not
  recognize.
- **Tests:** while iterating run `perl scripts/tests_for.pl --staged --run` — it maps the change to the
  tests that claim it (a path no test claims runs the full suite). Before the commit run
  `perl scripts/run_tests.pl`: it boots `subroutines.pl` once and forks one child per test, which is
  faster than prove; `-v t/foo.t` shows one file's TAP and `--prove` is the old path. Never run bare
  `prove -l t` — it is serial and several times slower.

## What a pull restages

The engines and helpers are build artifacts, staged per machine and tracked only as output: a pull that
changes `engine/` must rebuild `perl/audio/jawn-audio` (with `jawn-asr`/`jawn-speaker` when the sherpa
libraries are staged beside it) and `perl/video/jawn-video`, or the restart boots the previous binary.
The web/UI engine hosts (`perl/web/jawn-web`, `perl/ui/jawn-ui-host`) follow the same rule.
The J kernel image and the VPN engine crates follow it too: `scripts/build_engine.pl --kernel-vpn`
builds the `j-boot` EFI image (`x86_64-unknown-uefi`, offline) as `perl/kernel/jawn-kernel.efi` and
each VPN crate that has landed in `kernel/crates` (`j-vpn`, `j-dns`, `j-vpn-l3`) as a host rlib under
`perl/vpn/`, each with a `.update` sidecar (version, channel, sha256, size, artifact) and a
`JAWN_KERNEL_CHANNEL`/`JAWN_VPN_CHANNEL` override; `--if-stale` compares those staged files against
`kernel/Cargo.toml`, `kernel/Cargo.lock`, `kernel/crates` and `services` (the net-service asm `j-core`
embeds), and a missing cargo or uefi target is an ordinary note.
The jawnql database engine stages each artifact its crates declare (a `[[bin]]`, a `cdylib` or a
`staticlib`) under `perl/jawnql/` with a `.update` sidecar (version, channel, sha256, size,
artifact) beside it, the same manifest shape as the web host; `VERSION` is stamped into
`jawnql_types::BUILD_VERSION`, so a staged binary carries the number its sidecar names.

- **One restager, every pull path.** `scripts/restage_engines.pl --if-stale` holds the program
  list and its gates and runs each program's own builder with `--if-stale`:
  `scripts/build_engine.pl`, `scripts/build_engine.pl --kernel-vpn` (the J kernel image and VPN
  crates, gated on cargo or a staged `perl/kernel/jawn-kernel.efi`/`perl/vpn` and `kernel/Cargo.toml`),
  `scripts/build_video.pl`, `scripts/build_jawnql.pl`,
  `scripts/build_jawn_utility.pl`, `scripts/build_grep.pl`, `scripts/build_web.pl`,
  `scripts/build_sco.pl`, the compositor's `build.sh` / `build-lock.sh`, and
  `scripts/whisper_build.pl` when this machine has a whisper Vulkan marker. The git watcher
  runs it after a pull and before its restart; the boot self-update (`scripts/jawnos_update.pl`,
  which pulls `origin/main` on a published `VERSION` bump), the Dev panel's Update now and a
  peer deploy run the same script after their own pull, so a device that pulled a version bump
  restages the changed programs instead of booting the previous binaries (the watcher would
  see `origin` already at `HEAD` and never restage). Each builder's `--if-stale` decides, so an
  unchanged program costs a file walk, not a compile. The restager's `android engine part`
  entry runs `scripts/runtime_engine_part_sync.pl`, so a phone installs the published Android
  engine runtime part (`libjawn_audio.so`/`libjawn_ui.so` from `jawnrt.json`, built on the
  builder box by `scripts/mobile_build.pl`) after a pull instead of waiting for an app restart.
  The engine and video builders take a per-program lock before their freshness check and cap
  cargo `-j` by the machine's memory (`JAWNOS_BUILD_JOBS` overrides), so a 1.8 GB board does
  not thrash two simultaneous cargo builds into the OOM killer. `JAWNOS_RESTAGE_TIMEOUT`
  bounds one build (default 1800s) and the watcher's whole restage pass at 7200s
  (`JAWNOS_GIT_RESTAGE_TIMEOUT`), so a slow ARM board's release build can finish.
  The grep helper has no hardware gate and builds when cargo is present (or a helper is already
  staged). The jawnql engine builds the same way on any machine with cargo or an already-staged
  `perl/jawnql/jawnql`; its build script stages the declared artifacts with their `.update`
  sidecars (`JAWNQL_CHANNEL` names the channel, default `working`), prints `built:`/`fresh:` for
  the watcher log, skips without a Rust toolchain and `--if-stale` leaves a Perl/app-only pull
  alone. The jawn-utility controller binary stages `perl/jawn-utility/jawn-utility` with a
  `.update` sidecar (version, channel, sha256, artifact, size; `JAWN_UTILITY_CHANNEL` names the
  channel, default `working`), prints `built:`/`fresh:` for the watcher log, skips without a
  Rust toolchain and builds on any machine with cargo or an already-staged binary. The SCO
  helper, the compositor pair and the web/UI hosts build only where a binary is
  already staged, so a machine without BlueZ, wlroots or a Wayland host pays nothing. The audio
  build adopts a staged sherpa runtime beside the engine (as the video build adopts a staged
  LiteRT), so a changed engine does not leave an old `jawn-asr` or `jawn-speaker`. `--if-stale` is
  a no-op when the source did not move, so a machine that never runs an engine pays nothing. The
  grep helper is optional; without it (or without cargo) `jawnos_grep` uses the exact Perl
  scanner.
- **Test map.** `scripts/engine_tests.pl` is the cargo counterpart of
  `scripts/tests_for.pl`: a staged, range or working-tree change under `engine/` **or** the J kernel
  workspace `kernel/` maps to the owning crate and its narrowest unit (a changed integration test,
  a `--lib module` filter, or the whole crate), runs offline (`cargo test --offline`) with `-j` capped,
  and a manifest change runs the workspace's crates whole. The engine crates build from
  `engine/Cargo.toml` and the J kernel / VPN crates (`j-vpn`, `j-dns`, `j-vpn-l3`, `j-core`, the
  kernel mechanisms) from `kernel/Cargo.toml`, each with its own shared target cache; a `services/`
  change (the net-service asm `j-core` embeds) maps to `j-core` and its dependents. Every kernel
  crate with host cargo tests has a `t/` wrapper that runs `cargo test --offline -p <crate>`
  (`t/2372` j-vpn, `t/2373` j-dns, `t/2377` j-vpn-l3, `t/2380` j-media-router/j-media, `t/2378`
  j-compositor, `t/2345` …); an engine crate that path-depends on a kernel crate (`jawnos-vpnd` on
  `j-vpn`) follows it as its own engine-manifest unit; `j-core` is `no_std` with its own panic handler, so its unit tests are
  the QEMU selftests pinned by `t/2345`/`t/2377`. `t/2383-j-kernel-test-parity.t` pins that map and
  the wrappers.

- **A pull is not instant.** The watcher also restages the stylesheet/script sidecars and the
  minified core bundle (`compress_assets.pl`, `prebuild_bundle.pl`) before its restart, and leaves
  `~/.president/git-updating` while it does. The desktop's version check honours that marker for
  three minutes, so its own restart cannot kill the bundle prebuild and leave the first page load
  to pay the terser build. The watcher clears the marker when it asks for the restart; a dead
  watcher's marker goes stale and the desktop proceeds.
- **Before the supervisor spawns,** `perl/Audio.pl` and `perl/Video.pl` run the same build script
  (`ensure_engine_fresh` / `ensure_video_fresh`), so the first run is the one that builds a missing
  binary. The build script leads its own process group and a timeout or a stop kills the whole
  group, so a wedged build cannot leave a cargo/rustc behind holding the build lock.
- **A fresh machine with cargo and the source but no staged binary** builds on first boot rather than
  waiting for a person: President starts the audio supervisor when a sound card, the source and a
  Rust toolchain are present, and the video supervisor when the source and a Rust toolchain are
  present. **Video needs no sound card.** A machine with no cargo, or no source, keeps the previous
  binary and the browser picture path; both engines stay optional.
