# AGENTS.md — the JawnOS Android app (`android/` in the jawnos monorepo)

This tree (`android/` in the jawnos monorepo) is the Android app that hosts
and supervises jawnos on a phone/tablet. `JAWNOS.md` lists every fork delta.
Read this first.

## Worktree per task

Every source write — edit, new file, delete — happens in a worktree; the
primary checkout is read-only for agents, even a lone one (AI-1). Before the
first edit:

    git -C ~/jawnos worktree add .worktrees/<task> -b agent/<task> origin/working

Work in `.worktrees/<task>/android`, commit on `agent/<task>`, then land
through the house queue (`perl scripts/land_enqueue.pl --trunk working --wait`)
from the worktree. `app_build.pl` builds `$root/android` of the checkout it
runs in, so a worktree build is the one to publish. In the monorepo the house code
index (`~/jawnos/run/code_index.db`, `perl scripts/code_index.pl`) covers `android/`
including its tests and follows the landed trunk; `app_build.pl` skips the old app
index refresh in a linked worktree or whenever the house index is present, so a
worktree build no longer launches a detached per-worktree embed that outlives the
worktree. A standalone checkout keeps the app's own `scripts/code_index.pl --build
--if-due` refresh (one canonical `android/run/code_index.db` shared by worktrees;
log `android/run/code_index.log`), and `perl scripts/app_build.pl --index-only` runs
that one in the foreground. The old sibling forks (`termux-api`, `termux-am-library`)
are archived.

## Look it up — do not grep for it

The Android counterpart of `~/jawnos/scripts/where.pl` + `code_index.pl`
(two screws AI-1, AI-2):

- `perl scripts/where.pl <name>` — one `repo/path:line` for a Java/Kotlin/C++
  type (`JawnTailnetService`), method (`nextDelay`), fully-qualified name
  (`com.jawnos.app.JawnTailnetService`), manifest component, file path or bare
  filename, across all three forks under `~/jawnos-app`. `--outline FILE`,
  `--repos`, `--terse`, `--context N`, `--body`, `--no-log`. A miss prints
  `near` lines and, when none is conclusive, asks the semantic index itself and
  prints its top matches, so one lookup answers "what is this thing called"
  (`--no-semantic` keeps the old command hint). Lookups are logged to the house
  `where_calls` ledger (`~/jawnos/database/jawnos.db`), with semantic hits
  recorded under their own mode.
- `perl scripts/code_index.pl --query "<words>"` — ranks symbols by meaning
  with the same local model the house index uses (`granite-embedding:278m`
  via Ollama). One canonical index at `android/run/code_index.db` in the
  monorepo (or `run/code_index.db` beside a standalone checkout), shared by every
  worktree (machine-local, gitignored, never commit it):
  `--build` (incremental, re-embeds only changed chunks), `--if-due` (rebuild
  only when the indexed source changed; a version bump in `app/build.gradle`
  or a docs edit does not count), `--report`, `--json`. A chunk's text names
  the file, kind and symbol but carries no line numbers, so a line inserted
  above a symbol does not re-embed it (or anything below it).
  `app_build.pl` skips this refresh in the monorepo (the house index covers
  `android/`); a standalone build runs it in the background after staging; run
  it by hand (or `app_build.pl --index-only`) after a script/docs-only change or
  a by-hand gradle build. A query against a stale index warns on stderr.
  `--fake-embed` builds deterministic offline vectors for tests
  (`scripts/t/app-locators.t`) — never query a fake index as if semantic.
  Tests stay in the coding index (unit and instrumentation sources are not
  filtered out): their helpers are searchable by meaning too, and `where.pl`
  still finds them by name. `perl scripts/code_index_bench.pl` ranks a gold set
  of task-shaped asks and reports the symbol rank and the file rank (it fails
  below `--min-file-top5`, default 70%), so "is the index giving good data" is
  measured rather than assumed.

Docs-only changes (`scripts/`, this file, `JAWNOS.md`) are **not** APK
changes: no version bump, no build/stage/publish (Rule 1 below applies only
to what enters the APK).

## Rule 1 — every change to the APK is a version change

Any change that goes into the APK — Java, `res/`, `AndroidManifest.xml`,
`app/build.gradle` — MUST, in the same change:

1. **Bump `versionCode`** (integer, +1) **and the `versionName` patch** in
   `app/build.gradle`, and
2. **build, stage and publish** it.

Why: the whole update path compares an APK's `versionCode` against the installed
one — the in-app updater (the dashboard's "Update app"), the peer/GitHub sync
(`subs::app_release_sync`), and the published manifest (`scripts/app_publish.pl`).
A rebuild that reuses a `versionCode` reads as **"up to date"** and **no device
will take it** (this is exactly why a build once sat uninstalled while the app
kept saying it was current). Never reuse or re-ship a number; always step above
the last release (1406 / 0.118.408).

A change that never enters the APK — this file, `JAWNOS.md`, `README.md` — is not
a version change.

## The one-step way (preferred)

From the jawnos repo (`~/jawnos`):

    perl scripts/app_build.pl      # bumps versionCode + versionName, builds the RELEASE-signed APK, stages it
    perl scripts/app_publish.pl    # publishes the newest staged APK + manifest to GitHub

`app_build.pl` builds the **release** variant whenever `keystore.properties` is
present, and refuses to stage an APK whose certificate is not that keystore's.
`--debug` builds the dev variant, which no phone running a release build will
install over - use it only to develop against the app.

Then commit and land through the house queue (app_build.pl leaves the bump
dirty on purpose — it only builds and stages, so the bump is yours to commit):

    git -C ~/jawnos worktree add .worktrees/<task> -b agent/<task> origin/working
    git -C ~/jawnos/.worktrees/<task> add android/app/build.gradle
    git -C ~/jawnos/.worktrees/<task> commit -m "v<versionName> - <summary>"
    perl ~/jawnos/scripts/land_enqueue.pl --trunk working --wait

Skipping the publish leaves peers and GitHub still advertising the previous
versionCode, so devices will not see the new build.

## Building by hand

If you build with gradlew directly, **bump `versionCode`/`versionName` in
`app/build.gradle` yourself first**, then stage and publish:

    JAVA_HOME=/home/jawn/jdk/jdk-11.0.32.1+1 \
    ANDROID_SDK_ROOT=/home/jawn/android-sdk \
    TERMUX_SPLIT_APKS_FOR_DEBUG_BUILDS=0 \
      ./gradlew -p . :app:assembleDebug --no-daemon --max-workers=4

    perl ~/jawnos/scripts/app_release.pl <the-universal-apk>
    perl ~/jawnos/scripts/app_publish.pl

## Tests

From `android/` in a worktree:

    perl scripts/t/app-locators.t     # the locator scripts (where.pl, code_index.pl)
    perl scripts/t/sensors.t          # Java unit tests: javac + JUnitCore, no Gradle
    ./gradlew :app:testDebugUnitTest  # the same Java tests through the build

Java tests live in `app/src/test/java/com/jawnos/app/`. They run on a plain
JVM, so they may use the android `public static final` constants (compile-time
values, inlined) but must never call a platform method - the stub jar throws.
Keep the logic to be tested behind a pure helper, or in a small pure class, as
`JawnSensors.displayAxes`/`wrapHeading` and `JawnSensorSpecs` are. Robolectric
is on the test classpath but nothing depends on it; do not add a test that
needs a device or an emulator.

`scripts/t/sensors.t` compiles the sensor classes and their tests with `javac`
against the SDK's `android.jar` (from `local.properties` `sdk.dir`) and the
JUnit jars in the Gradle cache, then runs `JUnitCore`: a few seconds, offline,
no daemon. Its source and class lists are explicit - add a line for a new
class it should cover. It skips with its reason when the JDK, the SDK or the jars are
missing, so a machine that never built the app still gets a clean run. A test
source is not APK content - it needs no version bump; the class it tests does.

## Conventions
- Cap Gradle at 4 workers (`--max-workers=4`) — this laptop is shared.
- Build arm64-v8a only; keep the fork's deltas minimal and log each one in
  `JAWNOS.md`.
- `scripts/app_build.pl` auto-detects the SDK (`~/android-sdk`) and a JDK
  (`~/jdk/jdk-*`); `scripts/app_publish.pl` needs an authenticated `gh`.

## The tailnet: the key is the gate

The app embeds libtailscale (there is no `tailscale` CLI on Android), so the
house tailnet is controlled here, not by the Tailscale app.

- **Never ship a key.** No preauth key belongs in the APK, in `res/`, or in a
  tracked file. A key is provisioned per device, once.
- **Mint a key on the cloud** (Headscale lives there): `sudo headscale
  preauthkeys create -u 1 --expiration 1h -o json`. Keep it **single-use** (no
  `--reusable`) and short-lived. `headscale preauthkeys list` shows the unused
  ones; `headscale preauthkeys expire -i <id>` kills one.
  Three long-lived reusable keys (2026-10-20) sat unused until 2026-11-02; they
  were expired because anyone holding one could join the tailnet.
- **Provision a device over adb** (the receiver accepts only the shell UID):
  `adb shell am broadcast -a com.jawnos.app.JAWN_TAILNET -n
  com.jawnos/com.jawnos.app.JawnWakeReceiver --es control_url <url> --es auth_key <key>`.
  Without adb, tap *Join / connect* in the dashboard and paste it (blank means
  browser approval). The server itself is the **Tailnet server** field in the
  same card: it stores an `https://` URL, and without one the node reports
  `needs_server` and does not start.
- **Revoke**: `headscale nodes delete -i <id>` (or `headscale nodes expire`).
- **Self-healing**: the node state lives in `files/tailnet/`, so a joined device
  reconnects with no key; only a lost state needs a new one, and the dashboard
  then says `needs_key`. After a reboot the tunnel returns on the **first
  unlock**, not before: `BOOT_COMPLETED` is delivered then, and jawn itself is in
  credential-encrypted storage. Making it earlier would need a
  `LOCKED_BOOT_COMPLETED` receiver plus device-protected prefs and state - a
  security downgrade for a device that has nothing to serve before unlock, so it
  is deliberately not done. A device that lost its state registers as a NEW node
  (`tablet` becomes `tablet-1`): delete the stale node and rename the new one
  (`headscale nodes delete -i <old>`, `headscale nodes rename -i <new> <name>`). `JawnTailnetService` retries on its own (5s/15s/60s/5m,
  then 15m, via an allow-while-idle alarm), and `files/tailnet/status.json` is
  what the house manager reads to show the real state.
- **Its own client**: do not route this through the Tailscale app or a CLI; the
  `vpn()`/`tailnetStatus` bridge is the only source of truth on Android.
