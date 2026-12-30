# Android app performance — slice 1 baseline (job 00000879)

**Measured:** 2026-12-30 14:50–15:03 EST on the USB SM-S721W, Android 17 (SDK 37),
WebView 159.0.8154.107, installed JawnOS app **versionCode 1583 / versionName
0.118.585** (the worktree source is 1596 / 0.118.598, `android/app/build.gradle:99-100`;
the handset is 13 codes behind at measure time). Read-only measurement: no
force-stop, reboot, settings change or screen-off; `KEYCODE_HOME` and one
`am start -W` were the only state touches, and the app was left foreground
(`.JawnUiLauncher` → `.app.JawnWebViewActivity`) as found.

Package: the installed applicationId is `com.jawnos`
(`android/app/build.gradle:96`). The job text called it `com.jawnos.app`;
`dumpsys package com.jawnos.app` answers `Unable to find package`, so every
command below uses the real applicationId.

## Device, processes and state at sample time

- Handset SM-S721W, Android 17 (SDK 37), serial `R5CXA36QAZR`, USB to the
  laptop adb host (`/usr/bin/adb`). All phone access through
  `perl scripts/remote_machine.pl ssh laptop -- /usr/bin/adb ...` from `~/jawnos`.
- Screen awake (`dumpsys power`: `mWakefulness=Awake`), USB powered, battery
  level 45, temperature 37.8 °C.
- App pid **505** (uid `u0_a369`), WebView sandbox pid **719**
  (`u0_i9071`, `com.google.android.webview:sandboxed_process0:org.chromium.content.app.SandboxedProcessService0:0`,
  parent `webview_zygote` 2188).
- Foreground `topResumedActivity=ActivityRecord{… u0 <pkg>/.JawnUiLauncher t117}`
  (the launcher alias targets `.app.JawnWebViewActivity`,
  `android/app/src/main/AndroidManifest.xml:744-754`).
- Five foreground services in pid 505 (`dumpsys activity services <pkg>`):
  `JawnBleService`, `SessionService`, `JawnLocationService`, `DeviceService`,
  `JawnTailnetService`.
- Two visible `APPLICATION_OVERLAY` windows owned by the app
  (`dumpsys window windows` Window #7 158x188, Window #8 33x33 alpha 0.8) — the
  companion overlay bubble and dot are shown.
- Accessibility service is **not** enabled (`settings get secure
  enabled_accessibility_services` → `null`, `accessibility_enabled` → `0`).
- The app's Perl/Termux tree is a separate process set (pid 1555 and children
  `libbin_perl.so`, `perl`, `guard`, `Coding.pl`, `President.pl`); its
  CPU is not attributed to pid 505 below but is listed in batterystats.

## Method and exact commands

CPU is read from `/proc/<pid>/stat` fields 14+15 (utime+stime) once per second;
on this kernel one tick is 10 ms (HZ=100), so a one-second delta in ticks equals
percent of one core (same per-core scale as `top -b -n 31 -d 1`, 100% = one
core). 21 one-second samples were taken per pid. The same loop works for any
pid pair:

```sh
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'for p in 505 719; do read pid comm state ppid pgrp sess tty tpgid flags minflt cminflt majflt cmajflt utime stime rest < /proc/\$p/stat; prev=\$((utime+stime)); n=0; while [ \$n -lt 21 ]; do sleep 1; read pid comm state ppid pgrp sess tty tpgid flags minflt cminflt majflt cmajflt utime stime rest < /proc/\$p/stat; cur=\$((utime+stime)); echo \"SAMPLE p=\$p n=\$n pct=\$((cur-prev))\"; prev=\$cur; n=\$((n+1)); done; done'"
```

Foreground sample was taken first with the app already foreground and idle
(`dumpsys activity activities` confirmed `.JawnUiLauncher`). The HOME sample:

```sh
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'input keyevent KEYCODE_HOME'"
# wait 5 s, verify focus com.sec.android.app.launcher/.activities.LauncherActivity,
# then run the same 21x1s loop; afterwards:
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'am start -W -n com.jawnos/.JawnUiLauncher'"
```

Other commands used:

```sh
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys meminfo 505; dumpsys meminfo 719'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'cat /proc/505/status; cat /proc/719/status'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys gfxinfo com.jawnos'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys gfxinfo 719'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys batterystats com.jawnos'"   # u0a369 section
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys alarm'"                               # SCHEDULED_WAKE rows
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys power'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys battery'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys window windows'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'dumpsys activity services com.jawnos'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'locksettings verify; locksettings get-disabled'"
perl scripts/remote_machine.pl ssh laptop -- "/usr/bin/adb shell 'settings get secure enabled_accessibility_services; settings get secure accessibility_enabled'"
```

## Baseline — foreground idle (21 × 1 s, JawnUiLauncher foreground, screen awake)

| Metric | App pid 505 | WebView sandbox pid 719 |
| --- | --- | --- |
| CPU avg / max / min (% of one core) | **17.6%** / 30% / 10% (369/21 samples) | **7.5%** / 31% / 2% (158/21 samples) |
| `dumpsys meminfo` TOTAL PSS | 268,068 kB | 193,361 kB |
| `dumpsys meminfo` TOTAL RSS | 318,581 kB | 219,892 kB |
| Swap PSS | 41,243 kB | 42,476 kB |
| `/proc/<pid>/status` VmRSS / VmHWM | 188,228 / 296,036 kB | 218,352 / 388,448 kB |
| Threads | 113 | 31 |

`meminfo` also shows `EGL mtrack` 95,181 kB + `GL mtrack` 24,872 kB in pid 505,
and `Unknown` 110,972 kB in pid 719.

The leader's independent 14:52 EST baseline on the same pids was app 18.7% avg
(max 32%), WebView 10.1% avg (max 39%), VmRSS 202,912 kB / VmHWM 296,036 /
109 threads — the same state repeats within run-to-run noise.

## Baseline — background HOME idle (21 × 1 s)

Focus moved to `com.sec.android.app.launcher/.activities.LauncherActivity`; the
app (505) and WebView sandbox (719) stayed cached.

| Metric | App pid 505 | WebView sandbox pid 719 |
| --- | --- | --- |
| CPU avg / max / min | **6.8%** / 13% / 2% (142/21) | **0.05%** / 1% / 0% (1/21) |
| TOTAL PSS / RSS | 172,140 / 221,720 kB | 185,713 / 210,992 kB |
| Swap PSS | 41,309 kB | 42,450 kB |
| VmRSS / VmHWM | 184,696 / 296,036 kB | 207,332 / 388,448 kB |
| Threads | 105 | 31 |

This agrees with the 2026-12-29 background HOME measurement in
`docs/engine-a-compatibility.md` (app ~7.5%, WebView ~0.2%): the renderer
suspends, the app process keeps ~7% for its foreground services and pollers.

## Screen-off baseline — BLOCKED (for job 00000565)

**Not sampled live.** The handset has a secure lock credential:
`locksettings verify` → `User has a lock credential, but old credential was not
provided` (rc=255), `locksettings get-disabled` → `false`,
`dumpsys window policy` → `deviceHasKeyguard=true`. Pressing POWER/SLEEP would
lock the owner's phone with no credential available to wake it, so per the
leader's direction (message 00002505, 2026-12-30) the handset was **not** locked
and this row is marked blocked rather than measured.

Available proxy evidence for job 00000565: leaving the activity for HOME already
exercises the same pause path — `JawnWebViewActivity.onPause` calls
`web.onPause()` and `web.pauseTimers()` while no track is playing
(`android/app/src/main/java/com/jawnos/app/JawnWebViewActivity.java:1492-1513`),
and the WebView sandbox falls from 7.5% to ~0.05% in the HOME baseline above;
`onResume` calls `web.resumeTimers()`, `web.onResume()` and re-arms the health
check (`JawnWebViewActivity.java:1467-1489`). The overlay's own WebView has a
`ScreenReceiver` that calls `web.onPause()` on `ACTION_SCREEN_OFF` and
`web.onResume()` on `ACTION_SCREEN_ON`/`ACTION_USER_PRESENT`
(`JawnCompanionOverlay.java:6688-6695`) but does not call
`pauseTimers()`/`resumeTimers()`; that is the remaining screen-off question to
measure when a screen-off window with the owner's credential (or a sanctioned
test handset) exists. Method when unblocked: same 21×1 s loop on 505 and 719
after `input keyevent KEYCODE_POWER`, then POWER/credential to wake, verify
`topResumedActivity`, and compare WebView sandbox CPU against the HOME row.

## Startup (warm; cold blocked)

- From HOME: `am start -W -n <pkg>/.JawnUiLauncher` → `Status: ok`,
  `LaunchState: HOT`, `Activity: <pkg>/.app.JawnWebViewActivity`,
  **TotalTime 98 ms, WaitTime 104 ms** (task brought to front; the process was
  already alive behind HOME).
- **Cold start not measured**: it needs `am force-stop`/`am kill` (outside the
  read-only scope), and the process is pinned by five foreground services so it
  does not die on its own. When a sanctioned window exists: `am force-stop
  <pkg>` (or a reboot), then `am start -W -n <pkg>/.JawnUiLauncher` and record
  `TotalTime`/`WaitTime`/`LaunchState: COLD`.

## batterystats / alarms / sensors (since stats reset; ~10h12m recorded)

`dumpsys batterystats <pkg>` — `u0a369` section:

- Wake locks: `jawnos:scheduled-wake` **3h 37m 49s 254ms partial (126 times)**
  max=231304 ms actual=13296229; `jawnos:device-bridge` 4m 55s 21ms partial
  (16 times) max=21473; `jawnos:clock-alarm` 26ms partial (2 times);
  `*alarm*` 2s 949ms partial (126 times); `NotificationManagerService:post:<pkg>`
  832ms (134 times); `WindowManager/displayId:0` 33s 914ms full (2 times).
  TOTAL wake: 33s 914ms full, 3h 42m 48s 82ms blamed partial, 3h 45m 43s 139ms
  actual partial.
- Wakeup alarms (Apk section): `CLOCK_UPCOMING` 1, `CLOCK_ALARM` 2,
  `SCHEDULED_WAKE` **126**.
- Sensors: `actualGPS` 8m 12s 116ms (55 times), GPS 8m 12s 421ms (55);
  Sensor 15 5s 453ms (105); Sensor 17 10h 12m 18s 769ms (42 times);
  Sensor 19 10h 12m 18s 994ms (1 time); Sensor 25 10h 12m 18s 973ms (10 times).
- Bluetooth: Scan blamed 7m 57s 623ms (116 times), actual 15m 55s 246ms
  (116 times), 446 results.
- Foreground activities 23m 4s 494ms (50 times); foreground services
  9h 49m 4s 628ms (45 times, running); total running 10h 12m 20s;
  total CPU time `u=3h11m19s987ms s=2h56m10s186ms`.
- Proc CPU: app 505 `20m54s450ms usr + 40m22s220ms krn` (10m52s60ms fg);
  WebView sandbox 719 `4m23s770ms usr + 1m34s590ms krn`; `libbin_perl.so`
  `1h0m13s230ms + 25m21s160ms`; `perl` 6m32s540ms + 2m56s210ms; `Coding.pl`
  3m30s450ms + 45s590ms; `guard` 1m2s770ms + 52s730ms; the tree's main script
  47m26s450ms + 27m46s590ms.

`dumpsys alarm`: `SCHEDULED_WAKE` is armed every ~4 minutes (history rows
14:49:41 → 14:53:41 → 14:57:41, RTC_WAKEUP, allow-while-idle), matching the
default 4-minute location pace; `CLOCK_ALARM` 09:00:55 and `CLOCK_UPCOMING`
08:31:00 are the next clock alarms.

## dumpsys gfxinfo (pid 505, cumulative since stats reset)

Total frames rendered 5162; janky 1142 (22.12%, legacy 2169/42.02%); p50 10ms,
p90 29ms, p95 36ms, p99 89ms; missed vsync 47; high input latency 3546; slow
UI thread 119; slow issue draw commands 1044; frame deadline missed 1142;
Pipeline Skia (Vulkan); GPU p50 2ms, p90 6ms, p95 8ms, p99 15ms; 3 contexts
(stopped=1). These are the app process's HWUI stats; `dumpsys gfxinfo 719`
shows no HWUI views/frames — the WebView renderer composites through Chromium,
not HWUI.

## Hotspots, prioritized (file:line)

P0 — biggest measured cost:

1. **Periodic scheduled wake, GPS fix and sensors** —
   `android/app/src/main/java/com/jawnos/app/JawnScheduledWakeReceiver.java:38,75-96,114-139`
   (45s partial lock, 20s fix deadline, 5 min hard cap, release-when-idle poll);
   `android/app/src/main/java/com/jawnos/app/JawnLocationService.java:93,101,105,107,266-289,477-524,920-946`
   (default 4 min pace, wake clamp 60s..30min, fresh fix on each wake).
   Evidence: `SCHEDULED_WAKE` every ~4 min, 126 alarms, the app's largest
   wakelock `jawnos:scheduled-wake` 3h37m49s (max 231s), GPS 8m12s over 55
   fixes, motion/step sensors registered for the full 10h recording. This is
   the dominant background CPU/battery cost and the first target for slice 2.
2. **Companion overlay WebView + polling** —
   `android/app/src/main/java/com/jawnos/app/JawnCompanionOverlay.java:875-972`
   (`show` creates the overlay WebView and attaches two overlay windows),
   `:3319-3357` (`startBubblePoll`), `JawnCompanionBubble.java:94-96`
   (`pollDelayMs`: 5s while the bubble is visible, 60s otherwise; HTTP
   `/manager/thejawn/bubble` with a 5s timeout), `:572-730` (`imePoll`, 800ms
   with a keyboard up / 2500ms idle), `:750-759` (`startImePoll`),
   `:6688-6695` (screen receiver pauses/resumes the overlay WebView only, no
   `pauseTimers`). Evidence: both overlay windows are visible now, so the
   bubble's 5s poll and the overlay WebView's own JS run while the manager
   activity is foreground; the 60s poll continues in background. A likely large
   share of the 17.6% app / 7.5% WebView foreground figure.
3. **WebView 30s update poll not paused with the activity** —
   `android/app/src/main/java/com/jawnos/app/JawnWebViewActivity.java:118-129`
   (`updatePoll` 30000ms; the comment notes the Handler is not paused by
   `onPause`), `:132-140` (`pokeManagerHealthCheck` evaluates JS),
   `:1484-1485` (onResume re-arms), `:1492-1513` (onPause pauses the WebView
   only when `!mediaPlaying`), `:1649` (only `onDestroy` removes it).
   Evidence: the app still burns 6.8% in background while the renderer is
   ~0.05%; this 30s handler keeps firing across HOME.

P1:

4. **DeviceService SMS observer + 5-minute catch-up** —
   `android/app/src/main/java/com/jawnos/app/DeviceService.java:161,196-197`
   (`MAX_CONNECTIONS` 32, `SMS_STORE_DEBOUNCE_MS` 1200,
   `SMS_CATCHUP_MS` 5 min), `:214` (accept loop thread), `:328-334`
   (ContentObservers), `:347-373` (`scheduleSmsStoreNotify`/`scheduleSmsCatchUp`),
   `:4416-4435` (`jawnos:device-bridge` partial wakelock). Evidence:
   `jawnos:device-bridge` 4m55s partial (16 times, max 21.5s), DeviceService
   foreground throughout.
5. **BLE reconnect backoff and scan** —
   `android/app/src/main/java/com/jawnos/app/JawnBleService.java:128-129`
   (3s → 30s backoff), `:272-275` (`HandlerThread`), `:282-298` (screen
   receiver promotes retries on screen-on), `:325-327` (1.5s autoConnectAll),
   `:692-695` (scan stop), `:1066-1084` (`reconnectNow`/`scheduleReconnect`).
   Evidence: Bluetooth scan 116 times / 15m55s actual over the recording;
   JawnBleService is a running foreground service.
6. **Tailnet retry ladder and 30s verify leash** —
   `android/app/src/main/java/com/jawnos/app/JawnTailnetService.java:77-92`
   (5s/15s/60s/5m/15m ladder, `START_VERIFY_MS` 30s, `NO_NETWORK_RETRY_MS`
   60s, `SLOW_RETRY_MS` 15m, `ALARM_FLOOR_MS` 15m), `:266-276` (leash),
   `:345-372` (`verifyStart` thread), `:434-448` (Handler + alarm),
   `:454-463` (`armRetryAlarm`). Conditional on tailnet enabled/autoconnect
   (`JawnApplication.java:72-74`); the service is currently foreground.

P2 — conditional or inactive in this baseline:

7. **JawnHomeActivity ticks** —
   `android/app/src/main/java/com/jawnos/app/JawnHomeActivity.java:131,186,193,214-228,368-369,436-438,1022-1054,1836`
   (`statusTick` 10s, `clockTick` next minute boundary, JawnOS apps refresh
   60s, NFC rearm 700ms). Only while `JawnHomeActivity` is the active HOME;
   this handset currently runs the Samsung launcher and `.JawnUiLauncher` →
   `JawnWebViewActivity`, so it is idle now.
8. **JawnLog trimmer** — `android/app/src/main/java/com/jawnos/app/JawnLog.java:20-22,53-65`
   (20 MB cap, keep 5 MB, check every 60s); scheduled only from
   `JawnDot.java:37` (one file-length check a minute).
9. **Accessibility debounce** —
   `android/app/src/main/java/com/jawnos/app/JawnAccessibilityService.java:75-77,154-186`
   (600ms default, 100..10000 clamp, `postDelayed` per event). The service is
   disabled on this handset (`enabled_accessibility_services=null`,
   `accessibility_enabled=0`), so zero cost here.
10. **Audio volume watch** —
    `android/app/src/main/java/com/jawnos/app/JawnAudioOboe.java:235-252`
    (250ms `ScheduledExecutorService` reading/setting `STREAM_MUSIC` and
    `nativeSetSystemVolume` while the Oboe monitor runs), `:254-258` stop. Only
    while the audio monitor is running (not during this idle baseline).
11. **JawnApplication startup work** —
    `android/app/src/main/java/com/jawnos/app/JawnApplication.java:15-75`
    (WebView data-dir suffix, debug flag, crash handler, silence attach,
    runtime-bins links, `JawnRuntime.syncInBackground`, start DeviceService,
    start BLE if enabled, tailnet supervise). Affects cold start only; the warm
    start above is 98 ms.

## Before/after measurements (after slices 2 and 3)

Measured 2026-12-30 20:53–20:58 EST on the same USB SM-S721W with the installed
release **versionCode 1605 / versionName 0.118.607** (the clean-room tree at
v0.1.8105, slices 2 and 3 landed: background/screen-off pause, update-poll
cancel, renderer/trim, startup off the main thread, daemon bridge threads).
Method was the same as the baseline: `/proc/<pid>/stat` tick deltas over
21 × 1 s (HZ=100, one tick/s = 1% of one core) after a 20 s settle in the
foreground and 8 s after HOME; `dumpsys meminfo`, `/proc/<pid>/status`,
`dumpsys alarm` and `dumpsys batterystats` for the rest. The first foreground
pass right after `am start` caught startup settling (app avg 38%, one 1.81 s
spike); the settled pass below is the comparable row.

| Metric | Baseline 2026-12-30 (1583 / 0.118.585) | After slices 2+3 (1605 / 0.118.607) |
| --- | --- | --- |
| Foreground idle app CPU avg / max | 17.6% / 30% | **8.7% / 15%** |
| Foreground idle WebView CPU avg / max | 7.5% / 31% | **6.2% / 26%** |
| Background HOME app CPU avg / max | 6.8% / 13% | **3.1–4.6% / 8–9%** (two passes) |
| Background HOME WebView CPU avg / max | 0.05% / 1% | **0.05% / 1%** |
| App PSS (foreground) | 268,068 kB | **244,804 kB** |
| WebView PSS (foreground) | 193,361 kB | **165,063 kB** |
| App PSS (background) | 172,140 kB | 180,924 kB |
| App RSS (foreground) | 318,581 kB | 345,037 kB |
| App threads | 113 | 108 (foreground) / 104 (background) |
| Warm start TotalTime (from HOME) | 98 ms (HOT) | 94 ms (HOT) |
| `jawnos:scheduled-wake` wakelock | 3h37m49s (126×) | still 3h37m49s (cumulative; P0 follow-up) |
| SCHEDULED_WAKE alarms | 126 | still armed every ~4 min (P0 follow-up) |
| Screen-off (job 00000565) | BLOCKED: secure lock credential | BLOCKED (same) |
| Cold start | BLOCKED: read-only, no force-stop | BLOCKED (same) |

Foreground app CPU roughly halved and background CPU dropped by ~30–55%; the
warm start is unchanged within noise. The largest remaining background cost is
the scheduled-wake/GPS path (hotspot 1) — a follow-up slice, not addressed
here; screen-off and cold start still need an owner-credentialed window or a
sanctioned test handset. The rendered WebUI/overlay pollers (hotspot 2) are the
next target for the remaining foreground CPU.

## Caveats

- CPU is per-process `/proc` tick deltas, not `top`'s smoothed window; the two
  agree with the leader's independent 14:52 sample within ~1–3 points (the
  WebView run-to-run spread is larger because its idle is spiky).
- The phone is shared: the Perl tree (`libbin_perl.so`, `perl`, the manager
  script) was active during the window and shows its own CPU in batterystats;
  its cycles do not enter the per-pid deltas for 505/719.
- The foreground sample includes the visible companion overlay WebView and its
  polls (hotspot 2); a measurement with the overlay hidden would split that
  cost out.
- `dumpsys gfxinfo` and batterystats numbers are cumulative since the last stats
  reset, not per-sample; the 10h12m recording window covers the previous
  screen-on and screen-off periods too.
