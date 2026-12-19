---
name: app-releases
description: Build and publish the JawnOS Android APK (stable or working channel) to the APK store on GitHub when cutting or testing an app release, including versionCode/versionName bumps and app_release.json.
---

# App releases (the APK store)

APKs stage in `releases/` (gitignored). `perl scripts/app_build.pl` bumps versionCode/versionName and
stages; `perl scripts/app_publish.pl` uploads the newest staged APK **and** `app_release.json` — **a
staged build never reaches GitHub**, so build **and** publish. A second channel, `--channel working`
(`jawnos-working-*`, `app_release-working.json`, `:app:assembleWorking`, same key), publishes a build
without replacing the stable APK. Bump `versionCode` per release in
`~/jawnos-app/termux-app/AGENTS.md`. Detail: `docs/AGENTS-app-releases.md`.
