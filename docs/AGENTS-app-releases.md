# App releases (the APK store)

Moved out of `AGENTS.md` (a per-task reference, not an every-request map).

> **All install methods at once:** `scripts/install_update.pl` (registry
> `installer/targets.json`) checks and rebuilds android, windows, linux, mkosi and
> gou; its runbook is `docs/install-updates.md`.

## App releases (the APK store)

- Built JawnOS Android APKs live in **`releases/`** at the repo root (gitignored: a ~35 MB binary per
  version would bloat git history forever, so the file rides the mesh as a **blob, not through git**).
  Names: `releases/jawnos-<product>-<versionCode>-<versionName>.apk`, and the two products are two
  channels of the same app (same applicationId, same release keystore; only the build type differs):
  `app` is the stable build (`jawnos-app-*`, manifest `app_release.json`) and `working` is the
  debuggable build of the tree you are on (`jawnos-working-*`, manifest `app_release-working.json`).
  The retired API app (`api`) is not a product any more.
- **Stage a build:** `perl scripts/app_release.pl <apk>` reads its `versionCode`/`versionName` (via
  `aapt`) and copies it in, replacing older builds of the same product only — a working build never
  removes the stable APK. `--product working` (or `--channel working`) stages the working channel; the
  default is stable. It prints a note when a build does not out-number the staged one of its own
  product (devices would not see an update).
- **Build the next one:** `perl scripts/app_build.pl` bumps `android/app/build.gradle`'s versionCode and the
  versionName patch, rebuilds the Android engine libraries (`scripts/build_engine.pl --android`
  stages `libjawn_audio.so` and `libjawn_ui.so` into the app's `jniLibs`), packs them as the
  `engine` runtime part with `scripts/runtime_engine_part.pl`, builds the signed
  **release** APK and stages it — so the next release is always
  the current number + 1 (1294 staged; the next is 1295). The release variant is the default whenever
  the `android/` tree carries `keystore.properties` (which names `.secrets/jawnos-release.jks`); before
  staging, the script compares the APK's certificate with that keystore and refuses anything else. A
  debug-signed APK is a valid APK and still cannot install over a release-signed app, so `--debug` is
  only for developing against the app and says so. In a monorepo worktree, `app_build.pl` links
  the gitignored `keystore.properties`, `app/libs/libtailscale.aar` and `releases/native-bins`
  from the primary checkout before it decides on the release build. `--no-build` stops after the bump; `--no-engine`
  skips the Android engine rebuild for app-only iteration. `perl scripts/app_publish.pl
  --runtime-only` publishes the updated runtime manifest and engine part with no new APK, so an
  engine-only change reaches phones through the runtime part path. The `jawnos-mobile-build.timer`
  (`scripts/mobile_build.pl`) runs this on the builder box every five minutes: an engine change
  publishes the runtime part; a change under `android/` builds the signed APK from a worktree,
  lands the version bump through the queue and publishes the APK (the version bump itself does not
  retrigger a build: the app source hash ignores the versionCode/versionName lines, the generated
  `app/src/main/assets/jawnrt.json` engine pin, docs and app scripts). After staging,
  in a standalone app checkout the old app index (`android/scripts/code_index.pl`) used to
  refresh in the background. In the monorepo it is retired: the house code index
  (`scripts/code_index.pl`, `run/code_index.db`) covers `android/` including its tests and
  follows the landed trunk, so `app_build.pl` skips the app index refresh in a linked
  worktree or when the monorepo house index is present (`--index-only` prints the skip and
  succeeds). That stops a detached per-worktree build from outliving its worktree and
  burning the local daemon; the old script still works for a standalone checkout (its
  canonical index beside `android/run/code_index.db`, no per-worktree copy).
  `--no-index` skips the refresh; `--index-only` runs it in the foreground without bumping
  or building where the app index is still used. Before either, on a tree without the house
  index it probes the embed endpoint (`JAWNOS_OLLAMA_URL`, then `JAWNOS_OLLAMA_EMBED_URL`, else the
  local daemon): a loopback endpoint that is down is started with `sudo -n systemctl start ollama`,
  and a remote hub is left to whoever runs it. A daemon that cannot be started is a note and the
  refresh is skipped, never a failed release.
- **Build the working channel:** `perl scripts/app_build.pl --channel working` is the same release key
  and versionCode bump, built as `:app:assembleWorking` and staged as `jawnos-working-*` (product
  `working`). The signature and native-bin checks run exactly as for stable; it never stages a debug
  APK — `--debug` remains the dev escape and is not a channel. Publish it with
  `perl scripts/app_publish.pl --channel working`, which writes `app_release-working.json`; the stable
  manifest and assets are never touched.
- **On the handheld, build small.** The 1.8 GB handheld froze twice at `-j4`: use `-j2` (or
  `--max-workers=2`) and keep a memory watchdog running for the whole build. The table and laptop
  are not memory-bound; the shared box's `-j4`/`--max-workers=4` cap does not apply to the phone.
- **Publish it (don't skip this):** `perl scripts/app_publish.pl` (needs an authenticated `gh`) uploads
  the newest staged APK **and** a matching `app_release.json` manifest to the GitHub `releases`
  release, so a device can pull it from github.com as well as from a peer. `--channel working` does the
  same for `jawnos-working-*` + `app_release-working.json`, uploading and pruning only that channel's
  assets. **A build that is only
  staged never reaches GitHub** — peers carry it, but a device reading the GitHub manifest sees the old
  versionCode and stays "up to date". Always build **and** publish. The site's
  `server/downloads.json` is rewritten only when the build the trunk names
  changes. The publisher commits it on a branch from `origin/working` and
  queues that branch with `land_enqueue.pl`, so the primary stays clean and a
  publish can neither dirty the checkout nor block a landing or promotion;
  jawnos.ca sees the build once the queue lands it and the release promotion
  reaches `main`. A rerun for the same build makes no branch at all. If the
  queue cannot be reached (no `origin/working`, a refusal) the file is written
  in the checkout instead and you are told to commit it.
- **Runtime zips ride the same release.** `scripts/runtime_build.pl` assembles the Perl runtime the APK
  unpacks on first run (`jawnrt-<arch>-<version>.zip` for the core, `jawnrt-<arch>-<part>-<version>.zip`
  for the optional parts such as `video`, `media`, `ocr`), and `app_publish.pl` uploads one when the
  GitHub release is missing it (or all of them with `--runtime`; `--no-runtime` skips). `releases/`
  holds the APK, those zips, and `native-bins` (the executables the app supplies as jniLibs).
- **The app tree has its own guide:** `android/AGENTS.md` — every change to the APK
  bumps `versionCode` and is published. Keep this section and that file in step.
- **Who serves it:** every jawn serves `GET /manager/app_release` (JSON: versions + sha256 for both
  products) and `GET /manager/app_download?product=app` (the bytes; `product=working` serves the
  working APK, and each product only ever answers with its own prefix), `signatorial`-gated like
  `self_deploy`.
- **Who carries it:** `subs::app_release_sync()` (a 5-min loop in `President.pl`) reads local
  `releases/`, asks each reachable peer and then GitHub's two manifests, and pulls the newest build of
  each channel in (temp → sha256 → rename). Every device ends up holding the newest of both and can
  serve them.
- **Who installs it:** the Android app (`android/` in this tree) reads
  the staged APK and offers a one-tap "Update app". Bump `versionCode` in `android/app/build.gradle` per release.
  Its updater scans `jawnos-app-*` only, so a staged working APK never shows up as a stable update.
- The whole path is "whoever has the newest is the authority" — no fixed server. The desktop app has no
  such store: it is a copy of `desktop/`, so it follows the code sync.
- **table builds both artefacts itself** (2026-11-01): mkosi + a full jdk17-openjdk are installed there.
  `qa/nightly_build.sh` builds the QEMU image and then `assembleDebug`, unattended, under
  `jawnos-qa-build.timer` (Sun 03:00 — a cold image build is 20-40 min, so not nightly). Both are dev
  builds: no versionCode bump, nothing staged into `releases/`.
