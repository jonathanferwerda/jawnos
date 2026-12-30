# Native Windows Roadmap

**Status:** 2026-11-10. P0 is **done** — the go/no-go is GO and the portable suite is green
(333 files, 14,493 assertions at v0.1.2477, `docs/platform-go-no-go.md:35-36`). P1 is **done on
Linux**: every seam exists and the probe asks it (v0.1.2584). Windows now comes first (D10): the
Windows runner, no-fork servers and named jobs, the `Process` backend, cold-start DB/cert bootstrap
and a trivially easy clean install have landed and been exercised on VM200; restart from the app
and the CLI is verified (four consecutive restarts, v0.1.2676), and the Windows installer bundle is
built and verified on VM200 (v0.1.2695). P3 remains in progress for the single signed Setup.exe
(an MSI is built, live-install verified and published; see P3), the reproducible runtime build, the Qt shell/tray and
the remaining platform bodies. macOS is dropped (2026-12-25); this roadmap covers Windows only.
Runbook and acceptance checklist: `docs/platform-p0.md`.
**Related:** `desktop/README.md` (the Qt shell and today's supervisor),
`docs/migration-roadmap.md` (the Go path, the alternative endgame),
`docs/infrastructure-roadmap.md` (where containers still belong).

**Supersedes:** the 2026-10-18 port-readiness and hosting findings in `docs/roadmap-handoff.md`.
That document keeps the multi-user identity/tenancy plan and the iOS question; it does not carry a
second native-port plan.

## 1. Charter

Ship JawnOS as a **native, installable program** on Windows: the same house, the same
`device=computer` capabilities as the Linux desktop, the Perl tree running on the **same loopback
and the same filesystem** as the Qt shell, with no Docker, no WSL, and no external Perl/Python
requirement.

Three intents, in priority order:

1. **A full house machine.** These are not thin clients. BLE, watch/teletype, audio and music, TTS,
   reception, serial/firmware, printing, LAN discovery, Tailscale and the file manager must work the
   way they work on Linux today.
2. **Local by construction.** The supervisor, server and platform helpers all run on one machine.
   Every deliberate `127.0.0.1`, UNIX socket and loopback health check stays true. This is why the
   container is not the desktop artifact.
3. **A normal install.** Double-click, first run, tray/menu bar, autostart, auto-update, uninstall.
   No terminal, no `perl`, no `python` for the person using it.

Qt already supplies the UI engine on Linux and Windows. The work here is the server's
**process/socket/platform layer** and the **host hardware lane** — not another UI port.

## 2. Decisions

Accepted 2026-11-08, unless marked otherwise.

| # | Decision | State | Note |
|---|---|---|---|
| D1 | Windows is a **full house machine** (`device=computer`) | **accepted** | Feature parity with the Linux desktop, not a remote client. |
| D2 | The server is **local** to the shell, on the same loopback | **accepted** | No remote server and no container/VM boundary in the desktop build. |
| D3 | macOS is **dropped** (2026-12-25) | **dropped** | This roadmap covers Windows native only; macOS is not a target. |
| D4 | Windows is **pure native**: a signed per-user `Setup.exe` (Inno Setup 6) over a bundled Perl runtime | **accepted 2026-11-11** | No WSL and no Docker dependency. Direct distribution (D9) does not need MSI. An MSI is built from the same payload (`installer/windows/jawnos.wxs`, `build-msi.ps1`; v0.1.4187, 448 MB): administrative extraction and a file-only install/uninstall match the payload, and the live seed/ticket action passed on VM200 (2026-12-02). The MSI is published alongside the v0.1.4187 Setup in the `releases` feed; the signed Setup remains the release path. MSIX is rejected because package identity fights the in-tree update and the LAN/firewall model. This is the largest risk; see §6.1 and §10. |
| D5 | Ports are a **bounded range**: fixed base plus offsets, plus a configured tunnel range | **accepted** | Replaces the random `50000–65000` tunnel pool. |
| D6 | Docker is not a deployment target | **accepted 2026-12-25** | The headless server runs directly from a checkout (`./jawn`); not the desktop. |
| D7 | Qt WebEngine stays the default UI engine; WebKitGTK is an opt-in second engine behind the host seam | **amended 2026-12-27** | `docs/webengine-interface.md` §6 as taken: `engine.py` capability registry, probed RTC with a Qt sidecar where a build has none; Ladybird deferred (not embeddable, not packaged). The long-term A-engine direction with B as the current checkpoint is `docs/compositor-backed-engine.md`. **A11.3 flip (2026-12-27):** on Linux the desktop launcher's `auto` default is now the own **jawn-web** engine when its staged `perl/web/jawn-web` host answers `--capabilities`, falling back to Qt WebEngine then WebKitGTK; Windows keeps Qt (the jawn-web host is Linux; it opens a Wayland toplevel or an X11 window) and a saved `qt`/`webkit` choice or `--engine qt` rolls the flip back. Rollback and the dev-box measured result are in `docs/compositor-backed-engine.md`. |
| D8 | Keep Perl for this roadmap | **accepted for now** | The Go migration is the alternative if the Windows process model proves too expensive. |
| D9 | Direct distribution first, not the Microsoft Store | **accepted 2026-11-11** | The Windows artifact is the project's signed `Setup.exe`, not a Store package. |
| D10 | **Windows only; macOS dropped** | **accepted 2026-12-25** | The roadmap covers the Windows native install; macOS is no longer a target. |

## 3. Resolved questions (2026-11-08)

The original Q1–Q10 are answered here. The reasoning and the runbook are in
`docs/platform-p0.md`; the answers that need a real machine are proposals for the
P3/P4 exits, not measurements.

| # | Question | Answer |
|---|---|---|
| Q1 | Windows Perl runtime | **Bundle Perl 5.40.** Portable Strawberry Perl for the P0 spike; a relocatable threaded build for release. The tree needs roughly a dozen XS modules (`DBD::SQLite`, `Net::SSLeay`, `Sereal`, `CryptX`, `Clone`, `HTML::Strip`, `Data::UUID`, `Compress::Zlib`), pinned as in `packaging/deps.json`. `use threads` only opened a browser and is now gone; it does not make Strawberry's emulated `fork` safe, so Windows stays no-fork. |
| Q2 | Prefork on a desktop | **No prefork; one `Mojo::Server::Daemon` per purpose.** Target 3 concurrent request slots (today's desktop resting count). One Daemon grows in concurrent connections, not in blocking parallel work; if the measured blocking surface is too large, the portable fallback is N Daemons behind a small loopback dispatcher (P3), or the work moves to Minion. |
| Q3 | subprocessor fork model | **Split, do not convert.** Resident loops and servers become supervised processes; durable one-shots become Minion jobs; request-scoped work stays a fork. Windows runs one Daemon per server, one consolidated loops process, one Minion worker, and the BLE helper. |
| Q4 | ConPTY or pipe | **Plain pipe.** The master never writes to the tree; a pipe only needs the tree's stdout autoflushed. No PTY use exists outside the master runner. |
| Q5 | Control/log/watch transport | **Loopback TCP plus a per-boot token on Windows; AF_UNIX on Linux.** Protocols stay one JSON line (control/log) and length-prefixed Sereal (watch); only the socket constructor and token check change. Implemented in `lib/JawnOS/Transport.pm` (slice 2), and extended to the worker surfaces (alarm, memory, ws, mailws) in slice 4. |
| Q6 | Always-on | **Tray/menu bar plus a login item, not a service.** The desktop house needs the user session for audio, camera and the GUI; the headless server keeps systemd. When no user is logged in, the desktop house is down. |
| Q8 | Reception and hardware wallet | **Later, both.** Reception is a BlueZ/SCO/PipeWire project with a native helper; the wallet is opt-in vendor drivers. Ship "not on this platform" stubs, not implementations. |
| Q9 | Minimum OS/CPU | **Propose Windows 10 21H2+/11 x64.** Verify the PySide6 wheel minima in CI. No Windows ARM64 in v1. A pipe removes ConPTY's 1809 floor as a constraint. |
| Q10 | Hardware test plan | **One Windows 11 x64 mini-PC, a Pico 2 W, a watch, a deck, a USB BT dongle, an IPP printer and a USB serial board.** CI probes; the hardware acceptance run is recorded per version. |

## 4. What Qt already solved

- One engine for the Manager, the native Browse window and the session bar:
  `desktop/jawnos_desktop/qt_shell.py`, `browser.py`, `shell.py`.
- The toolkit-neutral page bridge in `desktop/jawnos_desktop/bridge.py`; the Qt shell installs the
  legacy `window.webkit.messageHandlers` shim (`qt_shell.py:360-385`), so app signing, peer Manager
  windows, Browse and media keep-awake are already portable.
- The Linux-only paths degrade cleanly: `prepare_wayland_env()` returns without
  `WAYLAND_DISPLAY` (`qt_shell.py:182-199`), and the permission code handles Qt 6.8 and older
  spellings (`qt_shell.py:750-760`).
- `--probe` and `t/185-desktop-qt-shell.t` are the per-machine regression check; they skip when
  PySide6 is absent.

The seed of this plan was the old Windows note in `desktop/README.md` (`core_win` plus a WinRT BLE
backend). It is not enough: the server process model, paths, secrets, ports and the hardware
lane all need a home.

## 5. Target shape

```mermaid
flowchart TB
  subgraph App["JawnOS.app / JawnOS.exe"]
    Shell["Qt WebEngine shell · tray · menu bar · updater"]
    Server["jawn master + Perl tree · native Perl · SQLite"]
    Helpers["Platform helpers · BLE · audio · serial · mDNS · print"]
  end

  Shell <-->|"loopback: control · log · health · wss"| Server
  Server <-->|"loopback: 45999 / native API"| Helpers
  Shell -->|"camera · mic · display"| OS["Windows"]
  Helpers -->|"WinRT · WASAPI · spooler"| OS
```

The shell stays the supervisor it already is (`desktop/jawnos_desktop/core.py`): it starts the
server, watches it, reads the log, opens the ticket URL and keeps the tray badge. The difference is
that the platform layer supplies spawn/kill/paths/secrets instead of Linux `/proc`, `ip`, `kill`
and XDG paths.

## 6. The portability surfaces

### 6.1 Process and supervision — the Windows blocker

This is the part that decides whether native Windows is a packaging job or a rewrite.

Current Linux/POSIX dependencies:

- `President.pl` does `use threads` and `fork` (`President.pl:35-39`); the prefork pool is
  `Mojo::Server::Prefork` (`President.pl:690-700`).
- `fork` is used for subprocessors, tunnels, coding, upgrades and the parent guard
  (`President.pl:609-620`, `parent_guard.pl:22-58`).
- The master runs the tree through a **PTY** (`jawn:1530-1613`,
  `Mojo::IOLoop::ReadWriteFork` with `type => 'pty'`).
- `~/.president/control`, `~/.president/log` and the watch socket are UNIX sockets
  (`jawn:1315-1527`, `perl/control.pl:26-40`).
- Process identity and state come from `/proc` through `lib/JawnOS/Platform/Process.pm`
  (`parent_guard.pl`, `Domain/Process.pm`, `Ble/Guard.pm`); `jawn:866-900`, `manager_misc.pm:472-546`,
  `crew.pl:151-161` and `scripts/manager_killer.pl:65-100` still read it directly.
- `kill`, `waitpid` and signals are assumed throughout; `parent_guard` already has a
  `PR_SET_PDEATHSIG` fast path guarded by `$^O eq 'linux'` with a heartbeat fallback
  (`parent_guard.pl:142-146`).

Strawberry Perl emulates `fork`, and that emulation does not mix safely with `use threads` — which
is exactly the combination at the top of the tree. `Mojo::Server::Prefork` requires `fork`.

Candidate design (confirmed or rejected by the P0 spike):

- A platform flag (`can_fork`, `can_pty`, `can_unix_socket`) and a **no-fork mode**.
- On Windows, run one `Mojo::Server::Daemon` process per server instead of Prefork. A desktop house
  does not need prefork's throughput; the websocket worker and the main worker can be separate
  processes started with `Win32::Process`, or the same process if the load allows.
- Background work (`subprocessor`, upgrades, coding, tunnel holders) becomes Minion jobs or a small
  managed worker process, not `fork`.
- The parent guard becomes a Job Object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, or a watchdog
  process, instead of `PR_SET_PDEATHSIG`.
- The master's PTY becomes ConPTY (Windows 10 1809+) or a plain pipe; the tree's output is
  line-oriented, so a pipe may be enough.
- Control/log/watch move to loopback TCP plus a token on Windows; UNIX sockets stay on
  Linux. The protocol is already one JSON line in, one JSON line out
  (`perl/control.pl:223-233`), so the transport is the only change.
- Process listing uses `Win32::Process::Info`/`Proc::ProcessTable`/`tasklist` on Windows,
  behind one interface.

**P0 must prove this on Linux before a Windows box exists**: implement the no-fork, no-PTY,
TCP-control "portable mode" on Linux and run a smoke house plus the suite. If the tree cannot boot
and serve without `fork`/PTY/UNIX sockets, native Windows is a rewrite, and the Go path in
`docs/migration-roadmap.md` is the honest alternative.

### 6.2 Filesystem and paths

- The tree is cwd-relative: `require './perl/...'` and the factory seed/schema in `database/`. An
  app bundle is not a writable working directory, so the writable half is one root.
- **The store (landed 2026-11-10):** `JawnOS::Platform::Paths::store_dir` answers `config.json`,
  `database/`, `run/`, `server/`, `voices/` and `releases/`. `JAWNOS_STORE_DIR` moves them
  together while `database/initial.enc` and `database/schema.sql` stay with the read-only code. A
  checkout defaults to the tree; a package sets `/var/lib/jawnos` (system) or
  `~/.local/share/jawnos` (per-user). `subs::store_dir` and the domain wrappers keep tests and
  symlinked checkouts on the same answer (`t/245`).
- Copy the tree into the platform data directory on first run, the way `desktop/install.sh` copies
  to `~/.local/share/jawnos/desktop`, and run from there. Mutable state lives beside the copy; code
  updates replace the copy.
- Platform paths: `%LOCALAPPDATA%\JawnOS` and `%APPDATA%\JawnOS` on Windows. Add explicit env
  overrides (`JAWNOS_DIR`, `JAWNOS_DATA_DIR`) instead of relying on `$HOME`.
- Name rules: Windows reserved names (`CON`, `NUL`, `COM1`, …), the characters `<>:"/\|?*`, long
  paths, and case-insensitive NTFS. `subs::path_name`, `html_name` and `http_name` are the
  existing sanitizers; add a platform-specific component check.
- `JAWNOS_FOLDERS` uses `:` as a separator; on Windows a host path such as `C:\Music` contains a
  colon. Keep the list to container/data-dir paths, or move it to a JSON list.
- Line endings, executable bits, symlinks and `chmod 0600` all differ. The ticket store
  (`desktop/jawnos_desktop/secrets.py:7-10`) needs Credential Manager/DPAPI on Windows; the
  Fernet file remains the fallback.

### 6.3 Network and discovery

- Interface parsing and neighbours live in `lib/JawnOS/Platform/Net.pm` (Linux backend) and are
  called by `Device.pm`, `Edt.pm` and `manager_configure2.pm`; the module keeps the ifconfig/ip
  shapes and exposes parsers for fixtures. Windows has `ipconfig`/`Get-Net*` and `netstat -ano`
  (its backend is P3).
- mDNS: `avahi-browse`/`avahi-publish-service` live in `lib/JawnOS/Platform/Mdns.pm`, called by
  `Edt.pm` and `Network.pm`; Windows uses the DNS-SD/WinRT API in P3. The audio zone wire (P6,
  `docs/studio-audio-roadmap.md`) uses the same module: `audio_record` and `$AUDIO_SERVICE`
  (`_jawn._tcp`) recognise an amp (F) or the watch (E) TXT record for `Domain/Audio.pm`'s
  `audio_zone_discover` and `audio_zone_publish_argv`.
- Tailscale: the Windows service replaces the Linux `tailscale` binary; the
  interface filters need `Tailscale`. The in-app VPN controls
  (`Warehouse.pm:756+`, `scripts/jawnos_network.pl`) must call the platform CLI.
- LAN scanning and presence run on the host, so they see the real LAN. There is no port publish and
  no NAT.
- The Network app's `iwctl`/`ip`/`tailscale`/`systemctl` helper (`Core1_tables_hooks.pm:759-763`)
  needs a platform backend; the Android app already proves the `device_call`-style bridge pattern.

### 6.4 Hardware lane

- **BLE**: `ble.py` is BlueZ/D-Bus (`ble.py:64-68`) and binds `127.0.0.1:45999`
  (`ble.py:1485-1495`). Port it to WinRT (Windows) behind the same JSON
  protocol and port. The server and the bridge are on the same loopback, so no host-agent boundary
  is needed.
- **Audio, TTS, music**: `pactl`/`pacat` (`perl/Music/01_remote_audio_receiver.pl:177-187`,
  `02_remote_audio_stream.pl:70-80`) and `wpctl`/`amixer` (`Pay2.pm:614-626`) become WASAPI on
  Windows. Bundle Piper/espeak/sox. Decide
  whether real-time remote audio is in the first release or later parity.
- **Reception**: `lib/JawnOS/Sco/`, `perl/sco/sco_helper.c` and PipeWire are Linux-specific. A
  native Windows (Bluetooth/WASAPI) implementation is a separate
  project; mark it `later` unless it is required for the first release.
- **Serial/firmware**: `/dev/ttyACM*` and `/dev/ttyUSB*` (`Part34.pm:382-437`,
  `manager_embedded.pm:343-353`) become `COM*`. Bundle PlatformIO; OTA is
  unchanged.
- **Printing**: Windows needs a spooler backend instead of
  `lpstat`/`lp`/`lpadmin` (`Printer2.pm:58-68`).
- **Clipboard, notifications and open-with**: `xclip`, `notify-send` and `xdg-open` become the
  Win32 clipboard / toast / `ShellExecute` on Windows.
- **Camera, microphone, screen capture**: Qt WebEngine grants these to the house origins
  (`qt_shell.py:717-732`); the OS privacy settings and entitlements are part of packaging.
- **Hardware wallet**: vendor drivers on each platform; opt-in as on Linux.

### 6.5 Ports and loopback

The app's deliberate loopback assumptions are an asset on a native install and a liability in a
container. Keep them:

- Fixed base: `working_port` (45545 default), `+1` wss, `+2` watch/arm, `+3` bestow, `+4` coms,
  `+5` alarm, `+6` peer, plus `+101` plain WS on loopback (`President.pl:174-202`). The private
  worker transport adds `+7` control, `+8` log, `+9` watch, `+10` alarm, `+11` memory, `+12` ws and
  `+13` mailws; one ws port carries every app because the payload names it.
- The tunnel hub currently reserves **random ports in 50000–65000**, seven per peer
  (`manager_configure2.pm:666-699`, `gb.pl:31`). Replace that with a configured range
  (`tunnel_port_min`/`tunnel_port_max`, e.g. 50000–50127 for 18 peers) and a clear exhaustion error.
  The hub listeners bind `127.0.0.1` (`perl/tunnel.pl:151-163`), which is correct on a native
  install.
- The plain WS shortcut in `ws_url_for` (`Part35.pm:532-540`) keeps working because the page and the
  server are on the same loopback. No certificate or publish workaround is needed.
- Add installer firewall rules for the fixed range and the tunnel range on private networks.
- Keep IPv4 for the first release; IPv6 is a later decision.

## 7. Capability matrix

`Must` = first native release; `Should` = next; `Later` = parity after the core works.

| Capability | Linux today | Windows target | Priority |
|---|---|---|---|
| Qt app shell, tray/menu bar, autostart | yes | native `Setup.exe` + MSI | Must |
| Web UI, app-key bridge, peer windows, Browse | yes | Qt | Must |
| BLE bridge (watches/boards) | BlueZ | WinRT | Must |
| Watch/teletype HTTP+WS | yes | direct | Must |
| Chat / WebRTC / mic / camera / screen | Qt | Qt + OS permissions | Must |
| Music remote audio | PipeWire | browser (WebAudio) | Must |
| TTS / voice | Piper/espeak/sox | browser (WebAudio) | Must |
| LAN discovery, presence, mDNS | ifconfig/avahi | native DNS-SD | Must |
| Tailscale / tailnet controls | CLI | service/CLI | Must |
| Notifications, clipboard, open-with | xclip/notify-send | native | Must |
| File manager / Folders | yes | native paths | Must |
| Backup / restore | yes | port | Must |
| Auto-update | Linux shell | custom updater | Must |
| First-run + unlock code in the app | Linux shell | new | Must |
| Serial / USB firmware | `/dev/tty*` | `COM*` | Must |
| Printing | CUPS | spooler | Should |
| Scanners / ZBar | bundled | bundled | Should |
| Reception (screened calls) | BlueZ/SCO/PipeWire | native rewrite | Later |
| Hardware wallet | opt-in | vendor | Later |

## 8. Phases

**Order.** P0 → P1 → P3, then P4 and P5. P0 and P1 are done; P3 is the Windows native install and
the active lane. P2 (macOS) is dropped (2026-12-25). P4 and P5 stay last.

### P0 — decisions and spikes — DONE 2026-11-09

- Answer Q1–Q10, especially Q1 (Perl runtime), Q2 (prefork), Q3 (fork/threads) and Q5 (sockets).
- Implement **portable mode on Linux**: a capability flag turns off `fork`, Prefork, PTY and UNIX
  sockets; control/log/watch move to loopback TCP. Run a smoke house and the suite in that mode.
- Put `/proc` and network parsing behind a module and test the parsers against recorded
  fixtures on Linux.
- Stand up a CI compile job for Strawberry Perl; add a `scripts/platform_probe.pl`
  that reports fork/PTY/socket/BLE/audio/serial capabilities.
- Write the hardware acceptance checklist and choose the machines (or the rental).

**Progress (2026-11-08, slice 1):**

- [x] Q1–Q10 answered (above)
- [x] `lib/JawnOS/Platform.pm` — the capability/mode flags, no server required
- [x] `scripts/platform_probe.pl` — what a box can do, human and JSON, `--check` for CI
- [x] Portable servers: `Mojo::Server::Daemon` instead of Prefork, a pipe instead of a PTY, and `use threads` removed
- [x] `lib/JawnOS/Transport.pm`: control/log/watch over loopback TCP with a per-boot token, while native keeps AF_UNIX
- [x] Runbook and hardware acceptance checklist: `docs/platform-p0.md`
- [x] CI probe jobs for Linux and Windows (Windows report-only until hardware)
- [x] Process identity, state, CPU ticks and the process-group scan behind `lib/JawnOS/Platform/Process.pm` (Linux backend; Windows to follow)
- [x] The websocket worker, mailws, alarm and memory sockets off `IO::Socket::UNIX` at compile time (the worker tail rides TCP in portable mode)
- [x] Network parsing (interfaces, routes, neighbours) and mDNS browse/publish behind `lib/JawnOS/Platform/Net.pm` and `Mdns.pm` (Linux backends; Windows to follow)
- [x] Portable smoke house and suite green on a spare checkout — 333 files, 14,493 assertions at v0.1.2477 (`docs/platform-go-no-go.md:35-36`)

The portable path is behind `JAWNOS_PORTABLE`; native Linux behaviour is
unchanged, so this is a spike, not a migration.

**Exit:** a written go/no-go on the Windows process model, and a Linux house running in portable
mode with the suite green. If the spike fails, stop and take the Go path.

### P1 — platform abstraction — DONE (Linux) 2026-11-10

The abstraction is real: every platform question is asked of a seam, each seam keeps today's Linux
behaviour, and a platform that cannot answer gets an empty result rather than a crash. `Process`,
`Net` and `Mdns` landed in P0; P1 added `Audio`, `Serial`, `Print`, `Shell`, `Paths` and `Ports` and
folded the remaining call sites onto the seams that already existed. Most of the platform-specific
bodies are deliberately the P3 work in the last column; the Windows runner and no-fork process
model have already landed (P3, below).

| Module | State on Linux | Platform branch |
|---|---|---|
| `Platform::Process` | `/proc` identity, state, CPU ticks and the group scan; P1 folded the request-side readers, the master and `manager_killer` onto it | `Win32::Process`/`tasklist` (P3) |
| `Platform::Net` | `ip`/`ifconfig`/`route`/`arp` parsers; P1 moved hostname and own-address reads here | `ipconfig`/`Get-Net*` (P3) |
| `Platform::Mdns` | Avahi browse and publish | the DNS-SD API (P3) |
| `Platform::Audio` | pactl, then wpctl, then amixer; devices, volume, default, player/recorder argv | Windows hears sound in the browser, not through this seam |
| `Platform::Serial` | `/dev/ttyACM*` and `/dev/ttyUSB*`, stty, the shared console protocol | `COM*` (P3) |
| `Platform::Print` | the CUPS client, ipptool ink, scanimage | the spooler (P3) |
| `Platform::Shell` | clipboard, opener, notification, terminal list | `clip`/`ShellExecute`/toasts (P3) |
| `Platform::Paths` | XDG install roots, `tool_path`, a temp that can fall back | `LOCALAPPDATA`/`%TEMP%` (P3) |
| `Platform::Ports` | base-relative duty and transport tables, the configured tunnel range | none: the numbers are shared |
| `Platform::Job`, `Server`, `TLS`, `Runner` | one job/server launcher, the local certificate, the runner seam (`ReadWriteFork` on Unix); the Windows runner (`Runner/Windows.pm`, v0.1.2508, `t/231`/`t/232`), no-fork servers (`Server.pm`, v0.1.2530) and named jobs (`Job.pm`, v0.1.2532) landed on VM200 | the Job Object guard remains; the Windows `Process` backend landed (v0.1.2589, `t/227`) |

- [x] `Process`, `Net`, `Mdns`, `Audio`, `Serial`, `Print`, `Shell`, `Paths` and `Ports` exist, and
  each Linux implementation preserves today's behaviour: `t/227` (Process), `t/230` (Net), `t/240`
  (Ports), `t/242` (Audio), `t/243` (Print), `t/244` (Paths), `t/245` (Shell), `t/246` (Serial).
- [x] `desktop/jawnos_desktop/core.py` split into `core_paths`, `core_process`, `core_secrets`,
  `core_autostart` and `core_shell`; their Windows branches are P3.
- [x] Every new domain sub is in `lib/JawnOS/Domain/Loader.pm` (`t/91`), every new Manager helper in
  `lib/JawnOS/Manager/Index.pm` + `Declarations.pm` (`t/54`), and every new test has a
  `# tests-for:` header (`t/99`).
- [x] The tunnel range config landed with `Platform::Ports` (`t/240`).
- [x] `scripts/platform_probe.pl` asks the seams for the audio backend, print availability, the
  terminal list and the mDNS roles, and reports the tools each seam owns (v0.1.2584; `t/219`, `t/220`).
- [x] Windows runner and no-fork path on VM200: the runner seam (`Platform/Runner.pm`) and
  `Runner/Windows.pm` (v0.1.2508, `t/232`, `t/231`), graceful tree stop over the tree transport
  (v0.1.2512), one `Mojo::Server::Daemon` per purpose (`Platform/Server.pm`, v0.1.2530) and named
  jobs (`Platform/Job.pm`, `perl/subprocessor_worker.pl`, `perl/jobs.pl`, v0.1.2532; the utility
  job split out in v0.1.2536).
- [x] Cold start is self-sufficient on Windows: `subs::database_bootstrap` builds the database from
  the seed (`Domain/Key.pm`, v0.1.2539, `t/235`) and `Platform/TLS.pm` issues the self-signed
  certificate (v0.1.2540).
- [x] Desktop certificate trust digest-pins the PEMs (`t/239`, v0.1.2544); the cold-boot tool-probe
  noise is gone (`Domain/Say.pm`, v0.1.2547) and the TLS PEM pair is normalized to LF (v0.1.2551).

**Exit:** Linux suite green, no behaviour change, and the platform interface is small enough to port.
Met on Linux. The Windows bodies other than the runner/server/job path are P3.

### P3 — Windows native — IN PROGRESS on VM200

**Landed on VM200** (win11-p0, Windows 11 x64, 4 cores/8 GB, on ks5; `.shots/AGENT-CHECKPOINT.md`
v0.1.2508-2695):

- the runner seam and `Runner/Windows.pm` (v0.1.2508; `t/232`, `t/231`), and a graceful tree stop
  over the tree transport (v0.1.2512);
- one `Mojo::Server::Daemon` per purpose (`Platform/Server.pm`, v0.1.2530) and named jobs
  (`Platform/Job.pm`, `perl/subprocessor_worker.pl`, `perl/jobs.pl`, v0.1.2532; the utility job
  split out in v0.1.2536);
- a cold start with no hand-made state: `subs::database_bootstrap` builds `database/jawnos.db`
  from the seed (`Domain/Key.pm`, v0.1.2539, `t/235`) and `Platform/TLS.pm` issues the self-signed
  certificate (v0.1.2540);
- desktop certificate trust (`t/239`, v0.1.2544), the cold-boot tool-probe noise removed
  (`Domain/Say.pm`, v0.1.2547), and the TLS PEM pair normalized to LF (v0.1.2551);
- the `Platform::Process` Windows backend (`tasklist` + `Get-CimInstance Win32_Process` with
  Linux-compatible units, `taskkill /F` for signals) — v0.1.2589, `t/227`;
- the master survives and keeps ticking: the Coding daemon uses the runner instead of the
  Strawberry pseudo-fork (v0.1.2601), `F_SETFD` is skipped on Windows, `restart.pl` resolves
  `USERPROFILE`, and the tree no longer inherits the master's log handle; the runner socket is
  non-blocking (v0.1.2606) and registered as a Mojo stream (v0.1.2612);
- setup builds the database without `sqlite3` or `tail` — one implementation in
  `lib/JawnOS/Database/Bootstrap.pm`, DBD::SQLite for the schema and backup (v0.1.2602, `t/248`);
- the Windows installer (`installer/windows/`, v0.1.2695): `build-portable.ps1` assembles the tree
  plus a prepared Strawberry runtime (with a non-git fallback), `install.ps1`/`Install.bat` install
  per user, seed the config and database with a 6-digit unlock code, create the Start
  Menu/Desktop/autostart shortcuts and a program-scoped private firewall rule, launch hidden and
  probe the port, and `uninstall.ps1` removes the tree, rule and all three shortcuts; `t/255` pins
  it.

**Clean install verified on VM200** (v0.1.2612): delete the tree, extract the archive, copy
`config.json.example` to `config.json`, start — `/manager` and `/manager/health` answer 200 on the
first attempt, the database is 524,288 B from the seed, and the certificate/key are issued LF. No
`sqlite3`, `tail` or `getpwuid` step remains. The loop was run with `open_browser: no` so the first
hit was the test's, not the boot browser's.

**Windows installer verified on VM200** (v0.1.2695): with `C:\Strawberry` renamed away, the bundle
installed to `%LOCALAPPDATA%\JawnOS`, seeded the database, wrote `unlock-code.txt`, served
`/manager` and `/manager/health` 200, ran the master and every worker from the bundled
`runtime\perl\bin\perl.exe`, created the Start Menu/Desktop/Startup shortcuts, and added a
program-scoped private firewall rule for the bundled perl. Uninstall removed the folder, rule and
all three shortcuts; a reinstall was clean. The desktop shell and tray now have their Windows
lane wired: `webview\JawnOSShell.exe` is a C# WebView2 window with the Linux tray's controls,
built by `prepare-webview.ps1` and started by `launch.ps1` when the machine has the Evergreen
WebView2 runtime. The Qt shell is the fallback when the payload carries `runtime\python`.

**The Linux OS image is the separate one-command install** (2026-12-02, VM103 `jawn-image`): the
JawnOS image is written to disk — `lsblk` shows `sda1` vfat `JAWNOS-ESP`, `sda2` ext4
`jawnos-root`, and `sda3` ext4 `jawnos-state-img` at `/home/jawn` — `/etc/os-release` is
`PRETTY_NAME="JawnOS"`, and the tree is `/home/jawn/jawnos` at VERSION 0.1.1941 with
`./perl/President.pl` workers running from it. There is no `~/.local/share/jawnos/desktop`, so this
proves the **live-image / install-to-disk** path, not a distro plus `desktop/install.sh`. That script
still warns that `python3-gi`, `python3-dbus` and `bluez` are missing (`desktop/install.sh:58-68`).
Do not read VM103 as evidence for the Windows installer.

**Windows sound is the browser's — no engine.** The audio engine (`perl/audio/jawn-audio`, the
WASAPI/ASIO device seam) is not built or run on Windows: `scripts/build_engine.pl` says so and
stages nothing. A machine with no SoX `play` hands the notification chime (`type => 'sound'`) and
piper's voice (`type => 'speech'`, the WAV base64 in the frame) to the open page over the socket it
already holds; the desktop shells disable the autoplay gesture requirement, so an alarm still rings
with no one at the screen. Music, calls and screening already play in the browser
(`perl/Music/04_music_websockets.pl`'s browser role). Linux keeps its local voice and its engine.
The gate is `JawnOS::Platform::Audio::player_available()`; the client half lives in
`public/js/manager/websocket/01_message_handler.js`. The one cost: with no page open, a Windows box
has no chime and no voice.

The tools travel in the bundle, not in the tree: `build-portable.ps1` fetches Piper 1.2.0 (with its
own espeak-ng) and SoX 14.4.2 into `runtime\tools`, checks them against pinned SHA-256s, and copies
the public-domain default voice into `app\voices`; `install.ps1` and `launch.bat` put both tool
directories on PATH. SoX's Windows build has no MP3 decoder, so bundling it does not turn the MP3
chimes into local playback — the browser stays the player, and SoX is there for the synth and any
WAV work. Piper also links the Visual C++ 2015-2022 x64 runtime; the build copies its three DLLs
beside `piper.exe`, so a clean Windows install needs no redistributable. The house's own Jonathan
voice needs the newer Piper and stays a Linux/phone install.

**Measured on VM200** (2026-11-26): `build-portable.ps1` staged the tools and the LJSpeech
voice; `sox.exe --version` answered `SoX v14.4.2`, and the installed `piper.exe` rendered a
97,440-byte WAV from one sentence. The install itself completed as the user. Two defects were
found and fixed in the same work: the SoX Windows build has no MP3 decoder (so the chimes stay
in the browser), and Piper needs the VC++ 2015-2022 x64 runtime, whose three DLLs now travel
beside `piper.exe`. The house did not stay up after that install (the test started it under a
QEMU task whose process tree ended), so the audible chime/voice check through the WebView2
shell is still to do.

**Next:**

- **MSI acceptance.** The per-user MSI is built at 0.1.4187
  (`installer/windows/jawnos.wxs`, WiX 3.14); administrative extraction and a
  file-only install/uninstall matched the payload (35,031 files,
  1,253,916,491 bytes), and the live `install.ps1` seed/ticket action passed
  on VM200 (2026-12-02; unlock code, database and desktop ticket written, no
  house started). The 0.1.4187 MSI is published alongside the Setup in `v0.1.4187`
  and the `releases` feed (448,316,396 bytes); `Setup.exe` remains the release
  path.
- The restart verdict is written **before** the tree swap, so control is briefly unavailable during
  the restart itself (up to ~2 minutes on the first, cold guard; later ones are ~4 s). The installer now seeds `verify-manifest` at install time: `install.ps1` runs
  `verify_change.pl --all --quiet --manifest ~/.president/verify-manifest` with the bundled Perl from
  the app tree (best effort, with the full sweep as the fallback), and `build-portable.ps1` checks the
  verifier is present in the portable payload. A fresh install's first restart then re-checks only
  changed bytes instead of paying the full `verify_change.pl --all` sweep (minutes); the guard stays
  asynchronous, so the master keeps running while it verifies.
- Finish the no-fork mode: a Job Object or watchdog for the parent guard, and an absolute checkout
  path or `JAWNOS_TREE` in the spawns (`jawn:386-387`, `lib/JawnOS/Platform/Job.pm:33`, both
  relative).
- The `Platform::Process` Windows backend (v0.1.2589) is exercised on VM200 by the master's
  liveness checks and `manager_killer.pl`, including the OpenProcess liveness path (v0.1.2629).
- Windows platform modules: `ipconfig`/`Get-Net*`/`netstat -ano`, DNS-SD, `COM*`, the spooler,
  WinRT BLE, clipboard/toasts/`ShellExecute`.
- `lib/JawnOS/Platform/Paths.pm` (`Platform::Paths`) Windows per-user roots landed (2026-12-27): `config_dir` and `state_dir` answer `%LOCALAPPDATA%\jawnos` (`%APPDATA%` as the older roaming fallback) and `tmp_dir` defaults to `%TEMP%`/`%TMP%` on a Windows root; the env-injected `t/244-platform-paths.t` covers them without a Windows box, and the XDG/POSIX and `/tmp` fallback paths are unchanged.
- Wrap the tested bundle in one signed per-user `Setup.exe`: `installer/windows/jawnos.iss`
  (Inno Setup 6) installs under `%LOCALAPPDATA%`, owns the files, the shortcuts and the uninstall,
  asks for the house settings (name, email, domain, language) and writes `config.json` from them so
  no web setup wizard follows, and runs `install.ps1` only for the seed and launch; `firewall.ps1`
  is the one rule and elevates itself for the optional LAN step. `[UninstallDelete]` removes the
  config, database, certificates and generated launchers that Inno did not install. Compile and
  exercise it on VM200 (install, upgrade over a running house, uninstall, reinstall), then sign it
  (Authenticode). The built MSI (0.1.4187) is the P4/P5 managed-deployment option; MSIX is out of scope (D4).
  Also make the runtime build reproducible (download the portable Strawberry and `cpanm` the pinned
  set from `.github/workflows/platform-p0.yml`) instead of trusting a prepared runtime.
- The desktop is wired on Windows in two lanes: `webview\JawnOSShell.exe` (C# WebView2, the
  default where the Evergreen runtime exists — it renders on a VM without a 3D GPU) and the Qt
  shell (`core_paths`, `core_process`, `core_secrets` with DPAPI, `core_shell`, `core_autostart`,
  `gpu`, `bridge`) when `runtime\python` is bundled. `install.ps1` mints the desktop ticket and
  prefers the WebView2 shell; both keep the tray and stop a running shell on upgrade and
  uninstall. Still to do: bundle the Python/PySide6 runtime through `-PythonDir` in the release
  build, and repeat the clean install on a fresh Windows VM with no Perl, Python or WSL.
- Acceptance: a `device=computer` house on a real Windows box with no WSL, Perl or Python
  installed by the user.

**Exit:** the Windows app passes the same `Must` rows on real hardware.

### P4 — parity and hardening

- Reception, hardware wallet, tailnet controls, sleep/wake, crash recovery, backup/restore,
  migrations, performance/memory, and a security review of every loopback/TCP control surface.
- The MSI (built, live-tested and published at 0.1.4187; unsigned); `Setup.exe`
  remains the release artifact.
- Auto-update, signing renewal, clean uninstall, and data-directory migration.

### P5 — release and QA

- A two-platform CI matrix (Linux, Windows), installer tests, offscreen Qt tests, and the
  hardware acceptance run recorded against a version.
- Help topics and the first-run wizard: the unlock code, ports, BLE, audio and the family of
  platform permissions belong in the app, not in a terminal or a container log.
- A support matrix (OS versions, CPU architectures, known hardware limits).

#### Windows support matrix (2026-12-27)

| Area | Verified / supported | Minimum or in progress | Not in v1 / not yet |
|---|---|---|---|
| Operating system | Windows 11 x64, exercised on VM200 (`win11-p0`, 4 cores/8 GB) through installer v0.1.2695 and MSI v0.1.4187; VM retired 2026-12-25 and can be recreated for the next run | Windows 10 21H2+ x64 is the proposed minimum (Q9); CI wheel minima still to verify; the pipe fallback removes the ConPTY 1809 floor | Windows 10 pre-21H2 is below the proposed minimum |
| CPU architecture | x64 (x86_64) | - | Windows ARM64 and 32-bit x86 (Q9: no ARM64 in v1) |
| Install and runtime | Per-user `Setup.exe` (Inno Setup 6) and an MSI for managed deployment; bundled Strawberry Perl plus local speech (Piper) and the VC++ 2015-2022 x64 runtime; no WSL or Docker | Authenticode signing via SignPath when the certificate/token is set; reproducible Strawberry runtime build (P3) | MSIX is rejected (D4); no system-wide installer |
| House ports and network | Default house port 45545 plus the wss, watch/arm, bestow and coms companions; program-scoped private firewall rule; LAN, tailnet and loopback | Third-party firewall prompts allowed on private networks | Exposing the house port to the public internet |
| Devices and radio | IPP printers, USB serial boards and the BLE bridge architecture; acceptance rig: Windows 11 x64 mini PC, BLE 5 adapter, NUS watch/board, USB serial board, printer and audio device | Native WinRT BLE central backend and the remaining P4 platform backends (spooler, notifications, serial, DNS-SD); until WinRT BLE lands, the bridge runs on a phone or Linux peer | Windows PC as the BLE central for watch, deck or Pico before the WinRT backend ships |
| Audio and voice | Default Windows playback device; bundled TTS (Piper) and VC++ 2015-2022 x64 runtime; microphone for the Guide and voice commands | Microphone and Bluetooth permissions in Windows Settings | Pro-audio/ASIO is the separate studio-audio lane, not part of first-run |

The matrix records what was actually exercised rather than a blanket guarantee: the VM200 install, upgrade, uninstall and seed/ticket checks are dated in P3, and the hardware-lane row is the acceptance rig for the next real-machine run. Headless coverage is the Windows CI runner (`perl -c`, platform unit tests, offscreen Qt) and `scripts/platform_probe.pl --probe`; a real Qt WebEngine view and the hardware lane remain the UI and device acceptance.

## 9. Test and hardware strategy (2026-12-25)

The Windows test box was **VM200** (`win11-p0`, Windows 11 x64, 4 cores/8 GB, on ks5); it was
retired on 2026-12-25 and can be recreated when the Windows lane needs it. The hardware lane
below stands as the acceptance rig.

- **CI first.** Use a Windows runner for `perl -c`, the platform unit tests and
  `QT_QPA_PLATFORM=offscreen`. The UI acceptance still needs a real Qt WebEngine desktop view; a
  headless browser does not prove it (`docs/AGENTS-web.md`).
- **Portable mode on Linux** is the Windows proxy: run the suite with `fork`, PTY and UNIX sockets
  disabled. This catches POSIX assumptions before a Windows machine exists.
- **Hardware lane.** The acceptance rig: a Windows 11 x64 mini PC, a BLE 5
  adapter with a NUS watch/board, a USB serial board, a printer and an audio device. Borrow or rent
  until the project owns one of each.
- **Probe.** `scripts/platform_probe.pl` (and the shell's `--probe`) reports what the machine can do;
  a support ticket starts with its output.
- **No server from a worktree**, no binding tests in parallel with another agent: the usual
  concurrency rules (`docs/AGENTS-concurrency.md`).

## 10. Risks

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| Windows `fork`/`threads`/Prefork/PTY cannot be removed without a rewrite | High | High | P0 portable-mode spike; if it fails, stop and take `docs/migration-roadmap.md` (Go). |
| XS modules (CryptX, Sereal, DBD::SQLite) do not build reproducibly on Windows | Medium | High | Q1; pin versions; build in CI; ship a prebuilt runtime. |
| PTY semantics: the master relies on terminal buffering or TTY detection | Medium | Medium | ConPTY first, pipe fallback; test the master's output parsing. |
| mDNS/firewall/LAN discovery differs or is blocked | Medium | High | Native DNS-SD, installer firewall rules, acceptance on a real LAN. |
| Audio/reception parity is much more than a backend swap | High | Medium | `Must`/`Should`/`Later` matrix; defer reception. |
| Two platform implementations drift | Medium | High | Thin interface, shared fixtures, one probe; no copy-pasted probes. |
| Scope creep from "full house" | High | Medium | The capability matrix is the contract; `Later` is allowed. |
| Signing/auto-update/installer friction | Medium | Medium | Choose the update mechanism early; test upgrade and uninstall. |
| The Go migration makes this work obsolete | Medium | Medium | Keep the platform seam thin; the Go path can reuse the interfaces. |

## 11. Definition of done

- A person installs a signed app on a clean Windows machine, double-clicks it,
  completes first run, and the house is up as `device=computer`.
- Every `Must` row in §7 passes on real hardware; `Should` and `Later` are recorded, not silently
  missing.
- No WSL, Perl, Python or terminal is required by the user.
- Linux behavior is unchanged, and the suite is green on both platforms.
- Backup/restore, auto-update and uninstall work; the database stays per device.

## 12. Not in this roadmap

- **Docker or WSL as the desktop runtime.** The headless server runs directly (`./jawn`);
  WSL is explicitly rejected for the desktop.
- **macOS.** Dropped 2026-12-25; this roadmap covers Windows native only.
- **The Go rewrite.** It remains the alternative if P0 fails, and the strategic endgame in
  `docs/migration-roadmap.md`.
- **App Store or Microsoft Store distribution.** Direct, signed distribution first; sandboxing is a
  later decision.
- **Mobile and firmware changes.**
- **A hosted or cloud service.** The house is local.

## Appendix A — platform modules and the files they replace

| Module | Replaces |
|---|---|
| `JawnOS::Platform::Process` | `/proc` in `jawn`, `parent_guard.pl`, `manager_killer.pl`, `Ble/Guard.pm`, `manager_misc.pm`, `crew.pl`; `kill`/`waitpid`/signals; the parent guard; process spawn in `desktop/jawnos_desktop/core.py` |
| `JawnOS::Platform::Net` | `ifconfig`/`ip route`/`netstat`/`arp` parsing in `Device.pm`, `Edt.pm`, `Network.pm`, `manager_configure2.pm` |
| `JawnOS::Platform::Mdns` | `avahi-browse`/`avahi-publish-service` in `Edt.pm` and `Network.pm` |
| `JawnOS::Platform::Audio` | `pactl`/`pacat`/`wpctl`/`amixer` in `perl/Music/*`, `Pay2.pm`, `Say.pm` |
| `JawnOS::Platform::Serial` | `/dev/ttyACM*`/`ttyUSB*` in `Part34.pm`, `manager_embedded.pm` |
| `JawnOS::Platform::Print` | CUPS commands in `Printer2.pm` |
| `JawnOS::Platform::Shell` | `xclip`, `notify-send`, `xdg-open`, terminal lists and XDG autostart in `core.py` |
| `JawnOS::Platform::Paths` | XDG paths and `$HOME` assumptions in `core.py`, `secrets.py`, `jawn` |
| `JawnOS::Platform::Ports` | `working_port`/offset validation and the tunnel range |

## Appendix B — Windows process-model checklist

Before P3 is declared feasible, the P0 spike must answer:

1. Does the tree boot and serve `/manager/health` with `fork` disabled?
2. Does `Mojo::Server::Daemon` replace Prefork (main, websocket, alarm, teletype) acceptably?
3. Do background jobs (upgrades, coding, tunnels, sync) run through Minion or a managed worker?
4. Does the master's output work without a PTY, or does ConPTY work on the minimum Windows version?
5. Do control/log/watch work over loopback TCP with the existing token and the same JSON lines?
6. Does the parent guard survive a killed master (Job Object or watchdog)?
7. Does `manager_killer` find the right processes through `Win32::Process::Info`/`tasklist`?
8. Do the XS modules build and load under the chosen Strawberry Perl?
9. Do the fixed and tunnel port ranges pass Windows Firewall on a private network?
10. Does the Qt shell's `--probe`, the app-key bridge and the plain loopback WS path all pass?

Answered for v0.1.2477 in `docs/platform-go-no-go.md` — decision: GO, with the
open rows and the two that could still stop it named there.
