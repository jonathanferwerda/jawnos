# JawnOS on Windows

A per-user install of the JawnOS Perl tree and its web interface, for a clean
Windows 11 x64 box with **no Perl, Python, WSL or Docker**. The bundle carries a
prepared Strawberry Perl runtime. Two entry points install the same bundle:

- **`Setup.exe`** (Inno Setup 6, `jawnos.iss`) is the release path. It installs
  under `%LOCALAPPDATA%\JawnOS`, owns the files, the shortcuts and the
  uninstall, seeds `config.json` and the database through `install.ps1`, and
  offers the firewall rule as an optional administrator step.
- **`Install.bat`** is the script fallback inside the bundle. It runs the same
  `install.ps1`, which then owns the shortcuts, the rule and the folder.

## What works today

- The manager, the web interface (`https://127.0.0.1:<working_port>/manager`),
  the database, and the verified restart path (the web UI's Restart button is a
  kill and a start).
- A Start menu shortcut and an optional desktop icon that open the WebView2
  window and its tray (or the web interface when the WebView2 runtime is
  absent). The launcher starts the house first when it is not listening, so
  a second click while it runs only shows the window. Autostart with Windows
  by default (`-NoAutostart` turns it off) uses a separate service-only
  launcher, so a logon does not pop a browser. All three shortcuts carry the
  JawnOS mark (`jawnos.ico`), the same logo as the Linux `.desktop` and the
  Android launcher. A program-scoped firewall rule covers the bundled
  `perl.exe` on the private profile.
- First-run seeding without `sqlite3`, `tail` or a browser: `install.ps1`
  writes `config.json`, runs `scripts\jawnos_setup.pl --seed`, and saves a
  six-digit unlock code to `unlock-code.txt`.
- The house settings are asked in Setup (name, email, domain, language) and
  written to `config.json` during the install. The person is not sent to the
  web setup wizard, and a silent install uses the computer name and defaults.
- The per-user split: the app writes its config, database and `master.log` in
  the install folder, so the install never needs administrator rights. Only the
  optional private-profile firewall rule does, and `firewall.ps1` raises UAC
  for that one step.
- The house's voice and audio tool. `runtime\tools\piper` is Piper 1.2.0 with
  its own espeak-ng, and `runtime\tools\sox` is SoX 14.4.2; both are on the
  app's PATH and carry their source and licence offers. The public-domain
  default voice (LJSpeech) ships in `app\voices`, so a lone machine can speak
  before `voice_sync` reaches a peer; the other voices arrive from one. SoX's
  Windows build has no MP3 decoder, so the house's MP3 chimes and the spoken
  reply are played by the open page (`docs/platform-roadmap.md`), not by SoX.

Not here yet: the Qt desktop shell (P3; it needs `-PythonDir`). The Windows
surface is the WebView2 window `webview\JawnOSShell.exe` (built from
`JawnOSShell.cs` by `prepare-webview.ps1`) with the same tray as Linux; a
machine without the Evergreen WebView2 runtime falls back to the browser.

## Remote screen agent

`remote-agent.exe` (built from `remote/agent`) is not part of this Windows
bundle. It ships in its own agent-only installer (`installer/remote/`,
`agent.iss`), which installs only the agent and its launcher and adds the
inbound rule below; `docs/remote-agent-installer.md` is the full runbook (the
invite flow, the build and the signing steps). This section records only why the
agent needs the rule and how `firewall.ps1` can add it.

The agent dials out, but the viewer reaches its WebRTC ICE socket, so Windows
must allow inbound traffic for the program; without a rule the packets are
dropped and the viewer never connects. The agent runs unprivileged and cannot
add the rule itself.

`firewall.ps1` owns the rule, and so does the uninstall. The agent-only
installer adds the same rule itself; when the agent is staged into this bundle
instead, put it at `runtime\tools\remote-agent.exe` (or the install root) or
pass `-AgentExe <path>` to `firewall.ps1`; the elevated step then adds:

```powershell
netsh advfirewall firewall add rule name="JawnOS Remote Agent" dir=in `
    action=allow program="<path>\remote-agent.exe" enable=yes profile=any protocol=udp
```

UDP only: the agent's ICE candidates are UDP. Every profile, because a laptop
may be on a public network when the House connects. To add it by hand on a
machine whose agent was copied in, run the same command once from an elevated
prompt; the agent prints it at startup when the rule is missing. Uninstall
removes it by name whether or not the executable is still present.

## Build

From the repo root, with a prepared Strawberry Perl tree (the one you ran
`cpanm` into):

```powershell
powershell -ExecutionPolicy Bypass -File installer\windows\build-portable.ps1 `
    -RuntimeDir C:\path\to\strawberry-perl
```

`-RuntimeDir` is mandatory. Defaults: `-TreeDir` is the repo root (two levels
above this folder); `-OutDir` is `<TreeDir>\dist`. The staged payload is
`dist\JawnOS-<version>\` and the zip is `dist\JawnOS-<version>.zip`; pass
`-NoZip` to skip the archive. The script prints the version, the payload size
and the zip size.

The audio tools are fetched during the build into `runtime\tools`: Piper's
Windows archive and the official SoX Windows archive, each checked against a
pinned SHA-256. Pass `-ToolsDir C:\downloads` to use pre-downloaded copies
(named `piper_windows_amd64.zip` and `sox-14.4.2-win32.zip`) instead of the
network, and `-NoTools` to build without them. The default voice is copied
from `-VoiceDir` (default `<TreeDir>\voices`); without it the build warns and
the install starts silent until `voice_sync` pulls a voice from a peer. Piper
links the Visual C++ 2015-2022 x64 runtime; the build copies its three DLLs
beside `piper.exe`, so install the VC++ redistributable on the build machine
(or the build warns and a clean install cannot start Piper).

`app\` comes from `git archive HEAD` - tracked files only, no `.git`, no local
`config.json`, no database, no untracked state. `runtime\` is copied from
`-RuntimeDir` with robocopy.

Then compile the wrapper into one per-user `Setup.exe`:

```powershell
set JAWNOS_VERSION=0.1.2707
iscc installer\windows\jawnos.iss
```

`JAWNOS_VERSION` must match the staged folder: `jawnos.iss` reads
`dist\JawnOS-<version>\`. The output is
`dist\JawnOS-<version>-Setup.exe`; sign that file and keep it in `releases/`
(gitignored), not the repository root. The root is tracked, and
`build-portable.ps1` excludes `releases/` from the payload so a Setup.exe kept
there can never be bundled back into the next build. Inno Setup 6 (`iscc`) is a
build-machine tool; it is not part of the shipped bundle.

## MSI

`build-msi.ps1` builds a native per-user MSI from the same staged payload:

```powershell
powershell -ExecutionPolicy Bypass -File installer\windows\build-msi.ps1 `
    -PayloadDir dist -WixDir C:\path\to\wix314-binaries -OutDir releases
```

It needs only WiX 3.14's portable binaries (`heat.exe`, `candle.exe`,
`light.exe`) - no .NET SDK, Visual Studio or Inno Setup. The package installs
under `%LOCALAPPDATA%\JawnOS`, owns the Start menu shortcut and uninstall, and
runs the same `install.ps1`/`uninstall.ps1` as the Setup. `RUNINSTALL=0`
installs the files without seeding the house. The custom actions use
`%SystemRoot%\System32` so the 64-bit PowerShell runs the 64-bit Perl runtime;
a 32-bit PowerShell cannot seed the payload.

Verified on VM200 (2026-12-02): `0.1.4187` built as a 448,316,396-byte MSI;
administrative extraction and a file-only install/uninstall matched the staged
payload (35,031 files, 1,253,916,491 bytes). The live seed/ticket action passed
on VM200 (2026-12-02): the MSI seeded config.json and the database and minted
the desktop ticket, and started no house.
It is published in the `v0.1.4187` release and the fixed `releases` feed.

The reproducible build path is deliberately deferred: download the portable
Strawberry Perl archive and `cpanm` the pinned module set, the way
`.github/workflows/platform-p0.yml` does on a runner, instead of accepting a
prepared tree. That is the next slice.

## Install and test

With the Setup.exe:

1. On a clean Windows 11 x64 VM, run `JawnOS-<version>-Setup.exe`.
2. Name the house on the "House settings" page; email, domain and language are
   optional. Those values go into `config.json`, so no web setup wizard follows.
   The install root is fixed at `%LOCALAPPDATA%\JawnOS`.
3. Leave "Allow other devices on this network" selected if the house should
   answer on the LAN. That is the one UAC prompt; declining leaves it working
   locally.
4. Accept the SmartScreen prompt if it appears (the build is unsigned).
5. Confirm the unlock code, the web interface, the Start menu shortcut and the
   autostart choice; run the uninstaller and confirm the folder, shortcuts and
   rule are gone; then reinstall and upgrade over the running install.

With the script bundle (fallback):

1. Extract the zip (or copy `dist\JawnOS-<version>\`).
2. Double-click `Install.bat`. It invokes `install.ps1` with
   `-ExecutionPolicy Bypass`, then pauses so a double-click can read the output.
3. Accept the SmartScreen prompt if it appears (the bundle is unsigned).
4. Confirm the web interface answers, the unlock code opens it, the Restart
   button works, and the Start menu shortcut starts the app.
5. Run `uninstall.ps1` and confirm the folder, shortcuts and firewall rule are
   gone; add `-PurgeData` to remove `%USERPROFILE%\.president` as well.

Useful switches: `-InstallDir <path>`, `-Quiet` (no completion dialog),
`-NoLaunch`, `-NoBrowser`, `-NoAutostart`, `-Desktop`, and the ownership
switches `-SkipShortcuts`, `-SkipFirewall`, `-KeepFolder` (uninstall).

## The bundled-PATH finding

The runtime needs **both** `runtime\c\bin` and `runtime\perl\bin` on `PATH`,
with `c\bin` first. `perl.exe` and the pure-Perl modules live in `perl\bin`;
`Net::SSLeay` loads `libcrypto` and `libssl` from `c\bin`. With only `perl\bin`
the module probe in `install.ps1` fails. The installer sets and `launch.bat`
reproduces:

```text
%LOCALAPPDATA%\JawnOS\runtime\c\bin;%LOCALAPPDATA%\JawnOS\runtime\perl\bin;%PATH%
```

The tree is relocatable: a copied Strawberry install works and `@INC` points at
the copy, which is what makes the bundle possible.

## Basemaps and OpenStreetMap

The Windows install does not build its own basemap. `tilemaker` and `osmium`
have no reliable native Windows builds, and the house reads the `.pmtiles`
archive the Unix box builds with `scripts/osm_basemap.pl` and serves at
`/manager/travel/basemap` (or the newest staged archive). No basemap tool is
staged in the payload, and none is a dependency of the bundle.

## Deferred / follow-ups

- **Signing.** `Setup.exe` currently carries a **self-signed test signature**
  (`CN=JawnOS Test Signing`, timestamped by DigiCert), so Windows reports an
  untrusted publisher. A CA-issued OV/EV certificate (or Azure Trusted Signing)
  is still required for SmartScreen trust; re-sign the same file with it. The
  test certificate is `C:\winxfer\JawnOS-test-signing.cer` on VM200.
- **Seed `verify-manifest` at install time.** The first restart pays the cold
  `verify_change.pl --all` sweep (minutes, per `docs/platform-roadmap.md`);
  writing the manifest during install makes that first restart fast. Not part
  of this change.
- **Compile and exercise the wrapper on VM200 — done 2026-11-11.** Install under
  `%LOCALAPPDATA%` as a standard user, `/manager/health` 200, and uninstall while
  the house runs removes the folder, shortcuts and rule. The payload was the
  0.1.2679 app tree; rebuild from the trunk for a release, and confirm the
  interactive House settings page on a logged-in desktop.
- **Stale files on upgrade.** Inno overwrites the payload but does not remove
  files the new version deleted. A clean reinstall is the current answer;
  `[InstallDelete]` must be narrow enough to leave `config.json`, the database
  and `unlock-code.txt` alone.

## Files

- `build-portable.ps1` - stage `app\`, `runtime\`, the installer scripts and
  `README.txt`; zip them.
- `install.ps1` - first-run seed, launch files, launch and readiness probe;
  creates the shortcuts and the rule when run on its own.
- `firewall.ps1` - the shared rule script; adds and removes the perl rule and
  the optional remote-agent rule, and elevates itself once for both with
  `-Elevate`.
- `uninstall.ps1` - stop the master, remove the rule and shortcuts, delete the
  folder (`-PurgeData` for `%USERPROFILE%\.president`).
- `Install.bat` - the double-click entry point for the script bundle.
- `jawnos.iss` - the per-user Inno Setup 6 wrapper that owns files, shortcuts
  and uninstall.
