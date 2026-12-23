# Install updates — one surface for every install method

JawnOS is installed six ways: the **Android** app plus its runtime, the
**Windows** Setup.exe, the **Linux** `.deb`/AUR package, the **mkosi** desktop
live image, the **ODROID Go Ultra** eMMC image, and **Docker Compose**. Each
has its own builder and its own feed. `scripts/install_update.pl` is the map,
the freshness check and the runner over all of them; the pins and commands are
in `installer/targets.json`.

The system does not replace a builder. Every step calls the script that already
owns the artifact (`runtime_build.pl`, `app_build.pl`, `app_publish.pl`,
`build_deb.sh`, `mkosi_build.pl`, `gou_image_build.sh`, the Windows workflow).
It answers three questions: what is behind, what would run, and run it.

## Check what is behind

```sh
perl scripts/install_update.pl --check
perl scripts/install_update.pl --check --json --report-file /tmp/installs.json
perl scripts/install_update.pl --check --no-network          # staged/local pins only
perl scripts/install_update.pl --check --target windows,android
```

Each check is one of:

| status | meaning |
| --- | --- |
| `current` | the pin/feed equals `VERSION` (or the other side of the check) |
| `outdated` | the pin/feed is older |
| `missing` | the artifact/pin is not staged yet |
| `built` | a staged image/archive is present (`glob-exists`) |
| `ok` / `failed` | a read-only command check (e.g. `packaging/render_deps.pl --check`) |
| `unknown` | it needs the network or the other tree (app repo) is absent |

Exit 1 when any row is `outdated`, `missing` or `failed`; `--no-fail` reports
without failing. `--no-network` skips GitHub/Termux/Docker probes and reads the
staged copies instead.

What the checks compare today:

- **android** — the published app (`server/downloads.json`) against
  `app/build.gradle`; arm64 and x86_64 runtime versions against each other; the
  libtailscale tag in `tools/build_tailscale_aar.sh` against the latest
  Tailscale release; the runtime's `built` epoch against the newest
  `termux/termux-packages` bootstrap date.
- **windows** — `windows_release.json` from the fixed `releases` feed (or the
  staged copy offline) against `VERSION`.
- **linux** — the newest `packaging/out/jawnos_*.deb`, the AUR `pkgver`, and
  `render_deps.pl --check`.
- **mkosi** — `desktop_release.json` against `VERSION`, plus a staged raw image.
- **gou** — the `TAILSCALE_VERSION` pin in `scripts/gou_image_build.sh` against
  the latest Tailscale release, plus a staged image.
- **docker** — `jawnos_deps.pl --freshness` (network) and the base-image note.

## See the runbook

```sh
perl scripts/install_update.pl --plan
perl scripts/install_update.pl --plan --target android
perl scripts/install_update.pl --plan --json
```

The plan prints every build and publish step with its command and marks each
`ready`, `skipped: platform <host>`, `skipped: missing <command>`, or
`skipped: needs <input>`. Nothing runs.

## Run it

`--build` runs the build steps; `--publish` runs the publish steps. Without
`--yes` both print the plan and change nothing.

```sh
# Android runtime + APK (needs a staged Termux prefix; see below)
perl scripts/install_update.pl --build --target android --yes \
    --runtime-prefix /tmp/rtp/prefix --core-prefix /tmp/rtp/coreprefix \
    --x86-prefix /tmp/rtp/x86prefix
# ... commit and push the app repo, then:
perl scripts/install_update.pl --publish --target android --yes

# Windows: dispatch windows-release (builds the Setup.exe, remote agent
# installer and feed on windows-latest)
perl scripts/install_update.pl --build --target windows --yes --watch
# --no-windows-draft makes v<version> a real release instead of a draft

# Linux
perl scripts/install_update.pl --build --target linux --yes
perl scripts/install_update.pl --publish --target linux --yes

# mkosi / gou
perl scripts/install_update.pl --build --target mkosi --yes
perl scripts/install_update.pl --publish --target mkosi --yes
perl scripts/install_update.pl --build --target gou --yes --gou-input /path/dump.img

# Docker (local image; no feed)
perl scripts/install_update.pl --build --target docker --yes
```

A step is skipped, not forced, when the host is the wrong platform, a required
command is absent, or a `{{placeholder}}` has no value. `--root` and
`--app-repo` point the runner at another tree/checkout (the test uses them);
`--report-file` writes the JSON report.

### The Android runtime prefix

The runtime builder packs a built Termux prefix; it does not fetch packages.
Stage the aarch64 and x86_64 prefixes from the Termux stable index as described
in [runtime-parts.md](runtime-parts.md), keeping the core's Perl 5.42 modules
(the XS ABI), then pass the aarch64 stages as `--runtime-prefix` and
`--core-prefix`, and the x86_64 stage as `--x86-prefix`. The two architectures
cannot share a prefix, so the x86_64 core step is skipped, not mis-packed, when
`--x86-prefix` is absent. The runner builds the core, the three parts, the full
archives, the native bins and
finally the app, and updates `assets/jawnrt.json` from the new archives. Commit
and push the app repo before `--publish`; `app_publish.pl` records
`sourceDirty` if you do not.

## The targets

| target | artifacts | build | publish |
| --- | --- | --- | --- |
| `android` | APK, arm64 core/parts, x86_64 core, native bins, AAR | `runtime_build.pl`, `runtime_native_bins.pl`, `app_build.pl` (runs `build_engine.pl --android` for the APK's engine libs) | `app_publish.pl` |
| `windows` | Setup.exe, remote agent installer + agent, SHA256SUMS, `windows_release.json` | `windows-release.yml` on `windows-latest` (runs `installer/remote/build.ps1`, which builds the agent and launcher) | the workflow uploads to the `releases` feed |
| `linux` | `.deb`, AUR package | `packaging/build_deb.sh`, `updpkgsums`/`makepkg` | `gh release upload`, AUR push |
| `mkosi` | compressed live image + `desktop_release.json` | `scripts/mkosi_build.pl` | `scripts/mkosi_publish.pl --r2` |
| `gou` | eMMC `.img.zst` | `scripts/gou_image_build.sh build` | `gh release upload` |
| `docker` | local Compose image | `docker compose build` | none (the tree is the source) |

The Windows VM200 runbook in [windows-release.md](windows-release.md) remains
the offline path; the workflow is the default and needs no Windows host.

## Adding another install method

Add one object to `installer/targets.json`:

```json
{
  "name": "newtarget",
  "label": "What it installs",
  "platforms": ["linux"],
  "requires": ["perl"],
  "notes": "Where the runbook docs live.",
  "checks": [ { "kind": "feed-json", "label": "...", "url": "...", "pointer": "version", "against": "VERSION" } ],
  "build": [ { "label": "...", "run": ["perl", "scripts/whatever.pl"], "requires": ["perl"] } ],
  "publish": [ { "label": "...", "run": ["gh", "release", "upload", "..."] } ]
}
```

Check kinds: `json-version`, `file-version`, `staged-glob`, `glob-exists`,
`github-release`, `feed-json`, `termux-runtime`, `command`, `note`.
Step kinds: a plain `run` array, a `workflow` dispatch, or `runtime-pin`.
Placeholders: `{{root}}`, `{{app_repo}}`, `{{version}}`, `{{runtime_version}}`,
`{{branch}}`, `{{releases}}`, `{{dist}}`, `{{runtime_prefix}}`,
`{{core_prefix}}`, `{{x86_prefix}}`, `{{gou_input}}`, `{{wix}}`, `{{windows_runtime}}`,
`{{windows_draft}}`.

`t/560-install-update.t` pins the six targets, the plan dispatch and the offline
report, so a new method must arrive with its registry row and a test update.
