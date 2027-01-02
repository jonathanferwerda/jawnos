# Engine A compatibility — slice 0

**Status:** slice 0 inventory and first own-engine slice, 2026-12-23. **A
destination:** the JawnOS-owned `jawn-web` engine that must render arbitrary
HTML/CSS/JS on table, laptop and phone. **B checkpoint:** the native engine spine in
`docs/compositor-backed-engine.md`; this file is the A compatibility matrix and
acceptance plan and does not change B's slices.

Related: `docs/compositor-backed-engine.md` (A destination, B checkpoint, slice
0 and slice 4), `docs/webengine-interface.md` (capability record and degradation
rules), `docs/roadmap.md`.

`scripts/webui_api_inventory.pl` scans `public/js`, `templates` and the desktop
bridge JS for the browser APIs below. Run it with `--json` for the machine
form. The counts include vendored code (`public/js/dos`, `public/js/office/vendor`,
jQuery, ...) and tests/fixtures; read them as evidence of "the current WebUI
uses this and here is where", not as a size budget.

## 1. Baselines

| Machine | Session / engine | Measurement | State |
| --- | --- | --- | --- |
| table | Sway/Wayland, i5-6500T, Skylake HD 530 (`0x1912`), Qt WebEngine 6.14 | renderer ~49% + app ~34% of one core while idle; Skylake is sent to the software path (`--disable-gpu --disable-gpu-compositing --use-angle=swiftshader`) | measured in `docs/compositor-backed-engine.md` §1 |
| laptop | XFCE/X11, i5-1235U, Iris Xe (`0x46a8`), Qt WebEngine 6.14 | renderer 23–50% CPU, ~920 MB RSS; 3 s trace = 2.1 s idle main thread, ~40 ms JS, ~9 commits/s | measured in `docs/compositor-backed-engine.md` §1 |
| phone | Android 17, SM-S721W, WebView 159.0.8154.107, JawnOS app 0.118.543 foreground | **measured 2026-12-23, foreground idle 30 s:** app process ~14.0% avg CPU (max 29%), WebView sandboxed process ~10.8% avg (max 41%) of one core; TOTAL PSS 323–327 MB app + 187 MB WebView sandbox; screen awake, USB powered | measured below; background/active and the jawn-web Android host baseline measured 2027-01-01 (app 1625); battery on-cable delta method recorded |

Phone baseline commands (run on the phone/adb host; replace `<pkg>` with the
applicationId from `android/app/build.gradle`):

```sh
adb shell dumpsys meminfo <pkg>
adb shell top -b -n 30 -d 1 | grep <pkg>
adb shell dumpsys gfxinfo <pkg> framestats
```

### Phone baseline — measured 2026-12-23

Device/app facts: SM-S721W, Android 17, WebView `com.google.android.webview`
159.0.8154.107, JawnOS app version 0.118.543 (versionCode 1541), USB powered,
screen awake; the foreground activity was the JawnOS launcher/WebView.

Method: resolved the app package from `adb shell dumpsys window` (current
focus) and its pid; ran `adb shell top -b -n 31 -d 1` (30 one-second samples)
and averaged the `%CPU` column for the app pid and its WebView sandboxed
process; read `adb shell dumpsys meminfo <pkg>` twice. `top` values are on the
per-core scale (100% = one core; Android's total line uses 1000% across the
phone's cores).

| Reading | Result |
| --- | --- |
| App process CPU | **14.03% avg** of one core (min 0, max 29) over 30 samples |
| WebView sandboxed process CPU | **10.84% avg** of one core (min 0, max 41) over 30 samples |
| Combined WebView cost | ~**25% of one core** average while the app is foreground and idle |
| App `TOTAL PSS` | **323,035–326,986 KB** (~315–319 MiB) across two reads; `TOTAL RSS` 378,325–398,085 KB |
| WebView sandbox `TOTAL PSS` | **186,839 KB** (~182 MiB), `TOTAL RSS` 250,184 KB |
| App `WebViews` | 2; graphics `EGL mtrack` 83,873 KB + `GL mtrack` 35,360 KB |

Still **TO MEASURE**: active interaction, home/background, and screen-off
battery cost. The app was left foreground after the sample.

### Phone A8.4 transport, jawn-web preload and first read-only snapshot — 2026-12-29 (job 00000323)

A8.4 records background/home and active CPU, PSS and a battery delta for the WebView app and the jawn-web Android host. The controlled multi-state deltas are **still TO MEASURE** (pending the coordinated device window below); this entry records the verified transport, the jawn-web host run and a non-disruptive read-only snapshot so the clean run is reproducible.

**adb host / transport.** The dev box has `~/android-sdk/platform-tools/adb` 1.0.41 but `adb devices -l` is empty there (login shell too) and `adb connect <phone>:5555` is `Connection refused` (no USB/network-adb transport from that box). The handset is otherwise the Termux SSH peer `phone` (port 8022, app UID `u0_a369`, `u:r:untrusted_app_34`, SM-S721W, Android 17); it has no Termux `adb`, and that SSH shell cannot read battery sysfs (`/sys/class/power_supply/battery/*` unreadable), `dumpsys meminfo`/`window` (`Can't find service: meminfo`, empty focus) or the full app+WebView process set, and cannot inject `input`/`am` the way the `adb shell` (uid 2000) method above does. The phone is USB-connected to the **laptop**, which is the adb host: `/usr/bin/adb devices` lists the SM-S721W (`device usb:...`). Run the documented phone/adb commands through the laptop, e.g. `perl scripts/remote_machine.pl ssh laptop -- 'adb devices'`, `... 'adb shell dumpsys meminfo <pkg>'`, `... 'adb shell top -b -n 31 -d 1'`, `... 'adb shell dumpsys battery'`.

**jawn-web Android host run.** `perl scripts/jawn_web_measure.pl --peer phone` (Android LD_PRELOAD runner: cross-builds/copies `libjawn_web_measure.so`, then runs the measure constructor over SSH) returned one record:

```json
{"machine":"android","mode":"base","runtime":"jawnjs","backend":"jawnjs","startup_ms":0.525,"frame_ms":0.157,"active_ms":4.703,"fps":6379.215,"frames":30,"cpu_ms":0.000,"idle_cpu_ms":0.000,"rss_kb":17960,"pss_kb":15658,"idle_wakeup_ms":null,"animation_frames":false,"jquery_enabled":true,"scripts_run":1,"script_failures":0,"failure_sample":"","runner":"android-preload"}
```

Caveats: this is the ephemeral headless `android-preload` micro-benchmark (`mode base`, one bundled script, uncapped/offscreen fps); `cpu_ms`/`idle_cpu_ms` are `0.000` on this runner and the ~15–18 MB PSS/RSS is the measure process itself, **not** the persistent jawn-web host rendering the Manager (the comparable real-host phone figure stays the A4.7 ~108,634 kB PSS / 38 ticks per 10 s). It has no background/home or battery mode, so it is not the A8.4 host resource baseline.

**Read-only current-state snapshot (laptop adb; no `input`/`am`/state change).** At sample time the foreground was the JawnOS `JawnUiLauncher` activity with an active `com.google.android.webview:sandboxed_process0` renderer (the WebView Manager UI), plus the Perl/Termux backend (`President.pl`, `guard`, `perl ./jawn`). Battery: level **78**, USB powered `true`, AC `false`, status 2 (charging), voltage 4061 mV, temperature 36.6 °C; because adb-over-USB powers the handset, an on-cable battery-level **drain delta is masked** (the level holds/charges) — a real discharge number needs `dumpsys batterystats`/the power-profile model or an unplugged/wireless-adb method. The one 1 s `top` total line was ~917% idle across cores, with the main app pid at ~13.3% (a single noisy sample; the comparable figure is the 30-sample average, 14.03% app / 10.84% WebView on 2026-12-23). Main-process `dumpsys meminfo` (pid 13722): TOTAL Pss **268,449 KB**, Rss 305,992 KB, EGL mtrack 79,204 + GL mtrack 28,844; the WebView sandbox is a separate isolated uid/pid (~243 MB RES), and the combined app+WebView PSS comparable to the 2026-12-23 323+187 MB needs the full per-process `dumpsys meminfo` in the controlled window.

**Coordination / remaining.** A8.3 on-device touch/IME/lifecycle and the persistent jawn-web-android host are active on the same handset (Harriet, claim `00000010`, job `00000322`, corr `web-a83`). The controlled WebView background/home vs active 30-sample CPU/PSS and a battery delta, and the matching persistent jawn-web HOST baseline, wait for a shared quiet device window (and the battery method above); they are not recorded as measured here. This is a docs-only measurement entry — no engine/source was edited, only the existing measure script was executed; the job gate is `perl scripts/run_tests.pl t/2105-jawn-web-engine.t`.

**Update — background/home WebView measured 2026-12-29 (shared window job 00000797; the device was yielded by A8.3 and was idle on laptop adb):** via `perl scripts/remote_machine.pl ssh laptop -- /usr/bin/adb ...` on the USB SM-S721W, `input keyevent KEYCODE_HOME` moved focus to `com.sec.android.app.launcher/.activities.LauncherActivity`; the JawnOS app (pid 13722) and the WebView sandboxed renderer (pid 13814) stayed cached. From 31 one-second `top -b -n 31 -d 1` samples (per-core scale, 100% = one core; averages read from the returned rows): the **app process averaged ~7.5% CPU** (min 1, max 20, with a late-window rise to 12–20% — background services/JS are not fully suspended in the WebView app) and the **WebView sandbox averaged ~0.2%** (mostly 0, max 3), versus the 2026-12-23 foreground-idle 14.03% app / 10.84% WebView: the renderer suspends in background while the app/backend keeps roughly 7%. `dumpsys meminfo` after HOME: app **TOTAL PSS 191,793 KB** / RSS 238,899 KB, WebView sandbox **TOTAL PSS 173,798 KB** / RSS 217,620 KB (the renderer is retained cached, not killed). Foreground comparisons already recorded: 2026-12-23 app 323,035–326,986 KB + WebView 186,839 KB; the 2026-12-29 read-only preflight put the foreground app at 268,449 KB PSS (single read; WebView sandbox ~243 MB RES). Battery: `dumpsys battery` reports USB/adb `powered:true`, status 2, but max charge current 0 (a data link with negligible input); level drifted 78→75 over the adb session (76 at preflight → 75 after the background window). Integer-% reads and the redacted charge counter do not isolate a per-state mAh delta over short on-cable windows — a clean discharge number needs `dumpsys batterystats`/the power-profile model or an unplugged/wireless-adb run (filed gap, dated 2026-12-29). Commands: `adb shell input keyevent KEYCODE_HOME`, `adb shell dumpsys window`, `adb shell top -b -n 31 -d 1`, `adb shell dumpsys meminfo <pid>`, `adb shell dumpsys battery`.

**Still open for A8.4 (filed gaps, not estimated):** (1) a scripted active-use foreground interaction/scroll 30-sample CPU/PSS point — the foreground-idle comparison exists (2026-12-23 plus the 2026-12-29 read-only snapshot), but controlled taps/swipes were not driven blind on the real handset; that belongs in the shared A8.3/A8.4/A9.2 window (job 00000797) where the input harness/test screen and Harriet/Laura timing are coordinated. (2) The persistent jawn-web-android HOST background/active/battery baseline: the `--peer phone` preload record above is an ephemeral headless micro-benchmark (no background/battery mode, `cpu_ms` 0, ~15 MB measure process, uncapped fps), and the persistent host/lifecycle is A8.3/Harriet's slice (claim 00000010, job 00000322, corr web-a83; window job 00000797, A9.2 Laura/web-a92). The WebView background/home half and the jawn-web preload run are recorded with commands and dates; the two gaps above are dated 2026-12-29 rather than guessed.

**A8.4 phone baseline measured 2027-01-01 01:21–01:26 EST (job 00000323; device yielded by Chakotay/A8.1 at a stopping point; laptop adb route `perl scripts/remote_machine.pl ssh Laptop -- /usr/bin/adb ...`; SM-S721W `R5CXA36QAZR`, Android 17, app versionCode 1625 / 0.118.627, USB powered, screen awake).** Method: 31 one-second `top -b -n 31 -d 1` samples per state, per-core scale (100% = one core), averages read from the returned rows; app pid from `pidof <pkg>`, WebView sandbox pid from `ps -A -o PID,NAME`; PSS from `dumpsys meminfo <pid>`.

- **jawn-web Android host foreground (`JawnNativeWebActivity`, app pid 13867; WebView sandbox pid 13958 dormant):** idle app **8.61% avg** (min 1, max 44.8; max is the first sample after launch), sandbox **0.00%**; PSS app **142,878 KB** (RSS 205,073, swap PSS 18,124) / sandbox 5,047 KB. Active use (15 `input swipe 540 1700 540 900 200` at ~1 s cadence over 31 s): app **12.20% avg** (min 4, max 39.2), sandbox 0.00%. HOME/background (`mCurrentFocus` = `com.sec.android.app.launcher/.activities.LauncherActivity`, app cached): app **6.75% avg** (min 2, max 18), sandbox 0.00%; PSS app **93,465 KB** / sandbox 9,863 KB.
- **WebView launcher foreground (`com.jawnos.JawnUiLauncher`, app pid 23076, WebView sandbox pid 23154):** idle app **9.09% avg** (min 0, max 35.7), WebView sandbox **3.16% avg** (min 0, max 23.0); PSS app **217,136 KB** (RSS 303,987, swap PSS 13,884) / sandbox **134,782 KB**. Active swipes: app **13.41% avg** (min 6, max 23.0), sandbox **5.76% avg** (min 1, max 22.0); PSS app 198,200 KB / sandbox 135,034 KB. (WebView HOME/background was already recorded 2026-12-29: app ~7.5% / sandbox ~0.2%, PSS 191,793 KB / 173,798 KB; this session's first WebView launch attempt failed with a transient adb disconnect and is not used.)
- **Battery method (honest limit):** `dumpsys battery` reports `USB powered: true`, `status: 2` (charging) for the whole window. Charge counter: host idle **752,875 → 757,625 µAh (+4,750 over 31 s)**, host HOME 776,625 → 781,375 (+4,750), WebView idle 836,000 → 836,000 (0), WebView active **836,000 → 838,375 µAh (+2,375 over 31 s)**; level 31 → 35 across the session, temperature 33.6–36.1 °C. Because adb-over-USB charges the handset, an on-cable discharge delta is masked and these net counter changes are not per-state battery cost. `dumpsys batterystats` reports cumulative capacity 4,700 / rated 4,565 / computed drain 2,605 mAh (cpu 3,622 mAh over 16 h 07 m); no per-state reset window was taken. A true per-state discharge delta needs an unplugged/wireless-adb or batterystats-reset window — recorded as the method gap, not estimated here.
- **Comparison (same build 1625):** the jawn-web Android host foreground idle is below the WebView launcher foreground idle (app 8.61% / PSS 142,878 KB vs app 9.09% + WebView sandbox 3.16% / PSS 217,136 + 134,782 KB); active swipes are lower too (12.20% with no renderer process vs 13.41% + 5.76%); background/home host 6.75% vs the 2026-12-29 WebView 7.5% app / 0.2% sandbox. Caveats: one 31-sample run per state, native host's sandbox pid 13958 was dormant (0.00%, 5 MB PSS), and other phone processes (system_server, Termux/Perl backend, messaging/YouTube) add noise. Commands: `adb shell pidof <pkg>`, `adb shell ps -A -o PID,NAME`, `adb shell top -b -n 31 -d 1`, `adb shell dumpsys meminfo <pid>`, `adb shell dumpsys window | grep mCurrentFocus`, `adb shell input swipe ...`, `adb shell input keyevent KEYCODE_HOME`, `adb shell dumpsys battery`, `adb shell dumpsys batterystats`; jawn-web host via `adb shell am start -n <pkg>/.JawnUiLauncher` for the WebView comparison. Verification: `perl scripts/run_tests.pl t/2105-jawn-web-engine.t` (docs-only measurement entry; no engine/source changed).

**A8.1 / web-a81 re-verification 2026-12-29 (job 00000320, parent 00000312; laptop-adb route `perl scripts/remote_machine.pl ssh laptop -- /usr/bin/adb`, SM-S721W/R5CXA36QAZR):** after the web-a81 requeue (Bea→Bill), the connected stable package **1579 / 0.118.581** (versionCode 1579, targetSdk 36) does not expose the persistent jawn-web Android host: `cmd package resolve-activity --brief <pkg>/com.jawnos.JawnNativeWebActivity` → No activity found, the package component/manifest grep shows only `.JawnUiLauncher`, and after the A8.4 `KEYCODE_HOME` the foreground was `com.sec.android.app.launcher/.activities.LauncherActivity`. Nuance vs 'native stack absent': the APK `lib/arm64` **does** ship `libjawn_web_android.so` and `libjawn_web_host.so` (plus `libjawn_ui.so`/`libjawn_audio.so`); it is the SurfaceView **Activity entry/manifest from the 1576 / 0.118.578 native-web pilot** that the stable channel (1579 / 0.118.581) pulled/replaced. A separate dev/flavor applicationId was not ruled out (Harriet); the final per-flavor enumeration was inconclusive because the handset then dropped off the laptop adb transport (`adb devices` empty after `/usr/bin/adb start-server`; shared USB device/window 00000797) — re-attach/re-authorize or the app-side pilot/dev packaging is the open action, not an engine change. Historical context so this is not read as 'A8.1 never worked': the real Manager page **did** boot under `JawnNativeWebActivity` on pilot builds 1554–1576 / 0.118.556–0.118.578 with `loopback_manager: true`, `working_port: 45545`, ticket/cookie remint after a 401, and live WebSocket/XHR + house bridge (`native web: loadHtml=1`; job 00000368; this doc and the v1-cutover note 'A8.1 cleared'). The earlier remote/goujawn `:45545` `ConnectException`/RST + app gojni tailnet serve/VPN/paired-endpoint failure is the detailed done child blocker of 00000320 (2026-12-26 logcat `JawnNativeWebActivity.fetchPage`, okhttp; app/network layer, not the Rust engine) and was worked around by the loopback Manager config. Current unblock is external and already filed: (1) native-web pilot/dev/flavor APK with the launchable `JawnNativeWebActivity` + release channel in `~/jawnos-app` (open shared device/host gap 00000797; Laura web-a92 'app-side native-host packaging + AccessibilityNodeProvider' remainder, claim 00000030; web-a83/web-a92 landed v0.1.7912/v0.1.7915); (2) the Manager `:45545` serve / app-VPN / paired-endpoint follow-ups from the done 00000320 child if a remote endpoint is used instead of loopback. The android-preload/`--ime` SSH/LD_PRELOAD runner is not a persistent-host/input/HOME/audio injector; engine FFI/content lib and the 23 android host tests + `engine_tests --all` are green (web-a83). No boot/bridge/live-socket was claimed on stable 1579/0.118.581. Docs-only record for web-a81; the on-device `engine_tests.pl --all --run` plus the am-start/logcat loopback repro remain for when the pilot host APK and attached device are available; corr web-a81.

**A8.1 device-window re-check 2026-12-30 (job 00000320, corr web-a81; phone reachable by signatorial, no adb transport):** the phone answers over SSH (`remote_machine.pl ssh phone`) and its Manager answers `https://127.0.0.1:45545/manager/` 200 on loopback. It now runs the clean-room monorepo app **versionCode 1622 / 0.118.624** (`cmd package list packages --show-versioncode`), whose `android/app/src/main/AndroidManifest.xml` declares the exported `.app.JawnNativeWebActivity` (present in source, unlike the 1579 / 0.118.581 re-verification), and its `shared_prefs/jawnos.xml` stores `web_engine = webview` (the default). A boot still could not be run in this window: no adb transport exists on any house host (`/usr/bin/adb devices -l` is empty on the laptop and dev, no adb on the hub, no Samsung device on the laptop `lsusb`, `adb connect phone.jonathanferwerda.com:5555` refused, the phone's `service.adb.tcp.port`/`persist.adb.tcp.port` are empty), and the app's own app-UID SSH (`u0_a369`, `untrusted_app_34`) cannot launch the activity: `am start -n com.jawnos.app/.JawnNativeWebActivity` is refused (`package=com.android.shell does not belong to uid=10369`) with or without `--user 0`; `cmd package resolve-activity` is refused (needs INTERACT_ACROSS_USERS); `monkey` is `Operation not permitted`; `settings` is refused (no QUERY_USERS). The app's DeviceService bridge on `127.0.0.1:46000` (token `~/.jawn/device.token`) answers `ping` (app `com.jawnos.app`, sdk 37, pid 23621), but `accessibility.status` reports `service_connected:false, service_enabled:false`, so `accessibility.action`/`pointer.*` cannot inject a tap, and no bridge method starts `JawnNativeWebActivity` (only fixed `accessibility.open_settings`/`health.open_settings`/permissions/companion/browser `open.url` intents and notification PendingIntents). The engine choice has one launch path: set `web_engine = jawn-web` (dashboard Open card → `JawnWebEnginePref`/`JawnLauncher.setWebEngine`, or the prefs file with a fresh app process) and a bare `JawnWebViewActivity` launch (`JawnUiLauncher` / "JawnOS UI") forwards to `JawnNativeWebActivity`; editing `jawnos.xml` under the live app process is not enough (SharedPreferences cached) and the standing changes need the system accessibility service or adb. Follow-up filed as a job for a scriptable launch (exported wake-receiver/DeviceService `ui.open` that starts `JawnNativeWebActivity` or sets the engine pref); re-attaching the USB/adb device is the immediate unblock. No boot/bridge/live-socket claimed; verify unchanged (`perl scripts/engine_tests.pl --all --run`). The app-side scriptable launch landed as build 1623 / 0.118.625 (job 00000918): `DeviceService` `ui.open` (bridge token gate; `engine` defaults to `jawn-web` through `JawnWebEnginePref.forOpen`) persists the `web_engine` pref like the dashboard Open card and starts `JawnNativeWebActivity` for jawn-web or `JawnWebViewActivity` for the WebView, so the next device window can boot the host through the bridge without adb or the system accessibility service; `JawnWebEnginePrefTest` pins the engine choice under `android/scripts/t/sensors.t` (3 ok).

**A8.1 build-1623 retry 2026-12-30 19:37 EST (job 00000320, corr web-a81; phone reachable, still blocked on the install tap):** the published build 1623 / 0.118.625 is already staged on the phone: the Manager replicated it into `~/jawnos/releases/jawnos-app-1623-0.118.625.apk` (mtime 2026-12-30 19:08), so `JawnUpdater.updateAvailable` (installed 1622) sees it. But the installed app is still **1622 / 0.118.624** (`cmd package list packages --show-versioncode` -> 1622) and the running bridge has no `ui.open` method (`{"ok":false,"error":"unknown method"}` via 127.0.0.1:46000), so the host cannot be launched until 1623 is installed. Installing is the one-tap system installer prompt (`JawnUpdater.install` -> `Intent.ACTION_VIEW` on the APK through FileProvider, "one tap"); there is no adb transport and the system accessibility service is off, and the app's device-owner bridge has no APK-install method (`device.owner_status`/`lock_task`/`grant`/`revoke`/`install_ca`/`reboot`/`remove` only), so no scripted install exists. Unblock: on the phone tap Dashboard -> Update app (or re-attach USB/adb), which installs 1623; then call `ui.open` on 127.0.0.1:46000 (engine absent or `jawn-web`) and the Manager page should load in `JawnNativeWebActivity` over loopback. No boot claimed; A8.1 stays open.

**jawn-web host DOM-shim wrapper/listener retention: permanent-removal cleanup verified, detach identity preserved 2026-12-29 (job 00000764, corr web-a764; parent incident 00000740):** the p2p-panel re-render leak behind the jawn-web host heap-cap stall / Wayland disconnect (`[wayland] Data too big for buffer (4088 + 20 > 4096)`, `Connection reset by peer`, ~85% CPU, 2,000,000-object / ~169 MB cap) was the retained `wrappers`/`listeners` caches. Permanent discard/replacement paths drop the subtree via `forgetSubtree`/`forgetChildren` (`remove()`, `replaceChildren()`, `replaceWith()`, `innerHTML`/`textContent`, `replaceChild`-old) and jQuery `.remove()/.empty()/.html()/.replaceWith()` call `cleanNodeEvents`/`cleanNodeData` + `__jawn_dom_forget_node` (`eventStore`/`dataStore`). Decision A (coordinator, 2026-12-29): native `removeChild` is the jQuery `.detach()`/move primitive and stays NON-forgetting so detach/re-attach keeps wrapper identity + JS listeners + jQuery data; the experimental `removeChild -> forgetSubtree` wiring was reverted. The heap regression `removed_dom_nodes_drop_cached_wrappers_and_listeners` now drives a permanent discard (`d.remove()`, the shim `remove()` path) and its post-load evals hold the in-process `DomBindingGuard` + `page.run_scripts` (the turn-scoped `run_page` guard otherwise clears the slot with 'DOM binding scope ended'); new `remove_child_detach_retains_wrapper_identity_and_listeners` locks detach identity/listener/reattach. `cargo test -p jawn-web-host --features jawnjs remove`: 3 passed. Adaptive turn-boundary GC (job 00000397) already throttles full mark/sweep; explicit mid-long-pump Wayland servicing, native host crash/restart, route-bridge IPC arity, BLE token-gate and start-menu freeze remain on parent 00000740 / engine-desktop job 00000500 (Gideon); pilot APK + `:45545` serve/VPN on 00000797 / the done 00000320 child. See compositor-backed-engine.md 'Resolved 2026-12-29 (00000740/00000764)'.

### Box GPU and WebKitGTK/Wayland probe - measured 2026-12-26 (job 00000406)

Live read-only probe over `remote_machine` ssh to the compositor box (uid 1000,
`XDG_RUNTIME_DIR=/run/user/1000`, `WAYLAND_DISPLAY=wayland-0`; no `wayland-1`/Sway
socket was present at probe time; X11 sockets `X0`/`X1`). No box code or
configuration was changed. Live-session hardware/software:

- GPU render nodes `/dev/dri/card1` and `/dev/dri/renderD128` (Intel HD 530);
  WebKitGTK **2.54.2** via `webkit2gtk-4.1` (`webkit2gtk-4.0` absent); system Qt
  `qmake6` **6.12.0**. The historical Qt WebEngine 6.14 / Skylake software-GL
  baseline is the table above and `docs/compositor-backed-engine.md` §1.
- `desktop/jawnos-desktop --probe` now reports the **jawn-web** engine (the
  default after the A11.3 engine flip, batch job 00000372): host
  `perl/web/jawn-web`, jawnjs runtime, bridge/profiles/downloads/webauthn/
  console/threads capabilities, `wayland:true`. A `JAWNOS_GPU=1` run produced
  the same jawn-web JSON with no GL or capability delta: the current cheap
  probe does not initialize Qt WebEngine GL, so the old Qt GPU experiment is
  not observable through it and there is **no stable new GPU result to promote
  into `desktop/jawnos_desktop/gpu.py`** (left unchanged). The documented Skylake
  Qt WebEngine software-GL fallback (`--disable-gpu-compositing` /
  `--use-angle=swiftshader`) remains the Qt verdict; a fresh native Qt WebEngine
  GL log would need an explicit interactive Qt-engine (`--engine qt`) run and is
  not re-measured here.
- WebKitGTK native Wayland: `GDK_BACKEND=wayland ... jawnos-desktop --engine
  webkit --probe` initialized under `WAYLAND_DISPLAY=wayland-0` and returned
  `media/display/serviceWorkers/secure` available, `mse:function`, with no
  Wayland-backend or connection error and no forced X11 fallback at probe level.
  Caveats: WebKitGTK's UA always carries the fixed `X11; Linux x86_64` platform
  token, so the UA is not backend evidence; and `--probe` is a capability/init
  check, not a visible-window/compositor integration sign-off. The explicit
  X11/XWayland Skylake fallback in `desktop/jawnos_desktop/gtk_shell.py` stays
  as the legacy path.

Phone scope: this is a box-only Slice 0 probe. The phone background/home/active
and screen-off battery baseline is **A8.4 job 00000323** (Android host parity),
coordinated with the active Android notification-filter claim `00000039`; the
foreground-idle result is the 2026-12-23 table above, and no adb was run from
this box probe.

### jawn-web real Manager on the laptop — measured 2026-12-25 (job 00000249)

Machine: laptop (vivotop), XFCE/X11 (`DISPLAY=:0.0`, `XDG_SESSION_TYPE=x11`,
no Wayland compositor installed: only `xfce-wayland.desktop`; no
sway/weston/cage/labwc/kwin/mutter on PATH). Host built there with
`perl scripts/build_web.pl` (release, `wayland,jawnjs`; `--capabilities`
reports `none`/`jawnjs`, auto `jawnjs`). Path used: the engine's
render/offscreen path through `desktop/jawnos_desktop/jawn_web_shell.py`,
because the host is Wayland-only; the live host loop (idle frames, WebSocket
pump, async bridge) is filed as job 00000272.

- **Login session:** `login_session` minted one session cookie from the
  laptop's ticket; the Manager page fetched through the loopback proxy is
  164,072 bytes, title `Laptop` (the real Manager, not the Gate).
- **House bridge (real desktop key):** `app_pubkey` ok (ed25519, 113-byte
  PEM), `app_sign` ok (88-byte signature), `media_state` ok; the
  authenticated proxy `GET /manager` returns the same 164 KB page.
- **WebSocket tunnel:** the page's `ws_url` is
  `ws://127.0.0.1:45646/manager/ws?ws_token=…`; rewritten through the
  proxy's `/__jawn_ws/` tunnel it answers **101 Switching Protocols** with
  the page's tail (`timestamp`, `app=server`, `browser_tab_id`,
  `browser_tab`, `user_agent`); without the tab params the ws worker answers
  200 (manager behaviour, not a proxy fault).
- **Render/offscreen load (1280×800, jawnjs):** 0.99 s wall, 0.54 s CPU
  (utime+stime), max PSS ~147–151 MB, max RSS ~152–153 MB; report: 14 scripts
  executed, 0 skipped, **2 failures** — `[eval] /js/jquery-ui.js: method call
  'toLowerCase' on a non-object` (job 00000270) and `[watchdog]
  /js/manager/bundle.js: script interrupted by the watchdog` (job 00000271).
  The Manager app therefore does not finish booting under `jawnjs` yet; the
  render numbers are the page-load attempt, not a booted app.
- **Blocking fixes landed in the same change:** the host binary now installs
  a network transport (`TcpTransport`, or `NativeTlsTransport` under the
  feature) after `Page::parse` — it previously left the library default
  `OfflineTransport`, so every external script/CSS fetch failed with
  `no network transport installed`; the adapter rewrites the absolute
  `ws_url` through the proxy tunnel and merges the page's tail query.
- **Qt comparison (live, same day, `webui_audit.pl --seconds 4 --json
  --no-power`):** client tree 6 processes, 103.67% of one core (jawnos-desktop
  37.33% + QtWebEngineProcess 65.33%), PSS 875.9 MB, RSS 1117.5 MB, 753.7
  wakeups/s; page 13,026 DOM nodes, 41.2 fps, 29.4 MB JS heap, 0 console
  errors. This sits inside the recorded laptop baseline (renderer 23–50% of
  one core, ~920 MB RSS). The one-shot render load uses ~147 MB PSS and
  0.54 s CPU; idle/PSS of a live jawn-web host view on the laptop awaits job
  00000272.

Desktop baseline commands remain the house audit tools:
`scripts/webui_audit.pl --seconds 30` (with `--json` and the client-tree
options) beside `scripts/power_audit.pl`; focus the window before judging the
focus-gated path. The roadmap targets stay < 3% idle CPU and < 800 MB PSS for
the whole tree (`docs/roadmap.md`).

## 2. Browser-API inventory

From `perl scripts/webui_api_inventory.pl` (709 files scanned; vendored
`public/js/vendor` and `public/js/office/vendor` trees and `.wasm` binaries are
skipped; counts are regex matches / files containing at least one match):

| Feature | Key | Matches / files | Evidence samples | House impact / A requirement |
| --- | --- | --- | --- | --- |
| DOM / jQuery | `dom_jquery` | 14997 / 317 | `public/js/chunks/backgroundprinter.js`, `public/js/manager/windows.js` | The whole page DOM, events, jQuery selectors. **Locked 2026-12-23:** the house UI protocol replaces this path for the Manager's own screens (`jawn-ui/src/protocol.rs`); the DOM grows only for arbitrary page scripts in web content. **Proposed 2026-12-24 (A4.8):** `jawnjs` exposes `$`/`jQuery` as a built-in, policy-gated surface (pinned 3.6.1 or a native compatible core); see `docs/compositor-backed-engine.md` §4 A4.8. |
| Canvas 2D | `canvas_2d` | 145 / 65 | `backgroundprinter.js`, `timelineprinter.js`, `public/js/chunks/clockfac*.js` | Backdrop, timeline, clock, calendar, games, charts. Must be hardware/CPU-tested in the A engine. |
| WebGL / WebGL2 | `webgl` | 8 / 4 | `public/js/dos/js-dos.js`, `public/js/manager/guide_feedback.js`, `public/js/manager/travel/03_near3d.js` | DOS is leaving the web UI (locked 2026-12-23); the non-DOS 3D preview uses are probed separately for a shim or legacy view. |
| RTCPeerConnection | `rtc_peer_connection` | 14 / 5 | `public/js/manager/jp/01_watcher_webrtc.js`, `junderground/01_junderground_iife.js`, `remote/02_webrtc.js` | Screening, calls, remote screen. **Locked 2026-12-23:** `jawn-video`/`jawn-audio` handle it behind the seam with JS shims; no native `jawn-web` RTC stack. |
| RTC data channel | `rtc_data_channel` | 1 / 1 | `public/js/manager/remote/02_webrtc.js` | Remote desktop data channel. |
| getUserMedia | `get_user_media` | 42 / 14 | `public/js/manager/camera.js`, `face_tracking.js`, `jp.js` | Camera, gestures, scanning, calls. Camera permission and capture ride the `jawn-video`/`jawn-audio` seam through the host permission broker; the host grant is wired per origin and `a7_get_user_media` is PASS on jawnjs (locked 2026-12-23; host grant 2026-12-30, job 00000885). |
| getDisplayMedia | `get_display_media` | 28 / 6 | `public/js/manager/jp.js`, `junderground/01_junderground_iife.js`, `screen_sources.js` | Screen share / remote; rides the `jawn-video` seam and compositor capture (locked 2026-12-23). |
| MediaSource / MSE | `media_source_mse` | 18 / 1 | `public/js/music.js` | Music playback. **Locked 2026-12-23:** `jawn-video`/`jawn-audio` handle all multimedia with a JS shim; no browser MSE stack. |
| WebAudio | `web_audio` | 105 / 21 | `public/js/manager/junderground/01_junderground_iife.js`, `public/js/dos/js-dos.js` | Calls, music, synthetic audio; **locked 2026-12-23:** `jawn-audio` handles it behind the seam. |
| Audio / video elements | `audio_video_elements` | 92 / 41 | `public/js/images.js`, `public/js/manager/camera.js`, `public/js/manager/editor.js` | Media playback and native video embed contract; `jawn-video`/`jawn-audio` behind the seam (locked 2026-12-23). |
| WebSocket | `websocket` | 35 / 16 | `public/js/manager/websocket.js`, `mailbox.js` | The Manager live socket and per-window streams; A must carry WebSocket (or a native equivalent). |
| fetch / XHR | `fetch`, `xmlhttp_request` | 90 / 39, 34 / 14 | `public/js/dos/emulators/*`, manager routes | Almost every app; standard HTTP(S) with the ticket cookie and CSRF guard. |
| Service worker | `service_worker` | 5 / 2 | `public/js/manager/manager.js`, `public/js/universal/09_webui_diag.js` | Registration is already guarded; verify `navigator.serviceWorker` parity or a no-op path. |
| IndexedDB | `indexed_db` | 20 / 8 | `public/js/device.js`, `public/js/manager/idb.js` | Offline/per-device state. |
| localStorage / sessionStorage | `local_storage`, `session_storage` | 725 / 143, 133 / 42 | `backgroundprinter.js`, `padlock.js`, `homepage.js` | App state, window layout, theme. Must share the same origin/profile across A's views. |
| WebAuthn / credentials | `webauthn` | 42 / 8 | `public/js/manager/security/01_house_key.js`, `public/js/store/register.js` | Passkeys and security; `engine.py` already has a `webauthn` capability slot. |
| File / Blob API | `file_api` | 83 / 48 | `public/js/dos/emulators/*.wasm`, `public/js/dos/js-dos.js` | File pickers, uploads, Office/PDF/preview; needs a host file dialog on desktop and Android. |
| Notification API | `notification_api` | 0 / 0 | — | The page uses its own notices and the native bridge; do not require browser `Notification`. |
| JawnDesktop bridge | `jawn_desktop_bridge` | 31 / 9 | `public/js/manager/eye_tracking.js`, `public/js/manager/manager/11_lock_session.js`, `public/js/manager/packages.js` | The app key, peer windows, media, permissions and lock; A must inject the same contract. |
| `webkit.messageHandlers` | `webkit_message_handlers` | 31 / 11 | `public/js/manager/eye_tracking.js`, `public/js/manager/junderground/01_junderground_iife.js`, `public/js/manager/keyboard.js` | Both shells install this shim; A's host must provide it. |
| JawnBrowse | `jawn_browse` | 3 / 1 | `public/js/manager/internet.js` | External Browse launcher; host-side action, not engine. |
| Web Worker | `workers` | 1 / 1 | `public/js/dos/emulators/emulators.js`, `public/js/manager/office/02_previews.js`, `public/js/office/document_parse_worker.js` | House threads are A4.9: a shared-heap `jawnjs` runtime (concurrent callbacks, `jawnos.spawn(fn)`), first-party only. A4.9.0–A4.9.4 landed 2026-12-25 (jobs 00000264–00000268): shared value model, `SharedRuntime`/`ThreadContext`, `jawnos.spawn` with handle/promise and thread cap, host-boundary tagging with `SecurityError` refusals and main-thread-only `DomSlot`/`jawnos_route`, GC safepoints, per-thread budgets/watchdog interrupts, panic containment and idle-thread teardown. `Worker` as a thin shim over spawn and the Office parse thread are job 00000269. A4.9.5 landed 2026-12-25 (jobs 00000284–00000288): origin-bound admission via `PagePolicy::allows_threads_for` (untrusted and off-origin pages have no `jawnos.spawn`, `jawnos.threads` or `Worker`), the `threads` capability reported only on a `jawnjs` build, `Worker` as a thin first-party shim over `jawnos.spawn`, and the Office parse off the page loop on `jawnos.spawn` (`officeParseOnHeap`) with the `{fallback: true}` worker fallback. Section 5 records the A4.9.5 per-machine thread measurements (box, laptop, phone): both spawned callbacks settle with the expected results, idle CPU 0 and no idle timer/frame. A4.9.6 is deferred (2026-12-25, job 00000274): `SharedArrayBuffer`/`Atomics` and `jawnos.parallel` remain unavailable and the roadmap stays concurrent-callbacks-only. Outside websites stay default-deny. DOS leaves the web UI (locked 2026-12-23), so DOS Workers are not a required v1 row. |
| WebAssembly | `web_assembly` | 17 / 3 | `public/js/dos/emulators/*.js` | DOS emulators; DOS leaves the web UI (locked 2026-12-23), so WebAssembly is not a required v1 row. |
| EventSource | `event_source` | 0 / 0 | — | Not used. |
| Clipboard | `clipboard` | 65 / 13 | `public/js/manager/chat/01_lorawan.js`, `public/js/manager/configure/06_watch_pay.js` | Copy/paste from tools; needs a host clipboard permission on desktop and Android. |
| Fullscreen | `fullscreen` | 41 / 11 | `public/js/manager/gaze_tracking.js`, `public/js/manager/keyboard/03_editor_switcher.js` | Fullscreen video/pads; compositor and Android window flags. |
| Drag and drop | `drag_drop` | 341 / 107 | `public/js/chunks/assistant.js`, `backgroundprinter.js` | In-page window dragging and file drop; pointer/touch mapping. |
| contenteditable / IME | `ime_contenteditable` | 101 / 41 | `public/js/manager/chat/03_photos.js`, `public/js/manager/clock.js` | Text entry and IME. **Recorded 2026-12-25 (job 00000231):** the Android host IME probe runs on the phone through the Android preload runner: composition begin/update/commit (`ka` -> `か`), JS `compositionstart`/`compositionupdate`/`compositionend`/`input` delivered once each, no preedit left after commit. |
| Android native bridges | — (`android/`) | TO INVENTORY | `android/` Java bridges: SMS, contacts, camera, location, audio, notifications | **Locked 2026-12-23:** reuse the existing Java JNI bridge classes through JNI/`ANativeWindow`, extending them only for new capabilities; do not rewrite them in the engine. |

**Form control layout, focus and IME (A4.13, job 00000886, 2026-12-30):**
`jawn-web-dom` lays out the default UA box sizes (`input` text/checkbox/radio/
range/color/file, `textarea`, `select`, `button` in `style.rs`
`apply_form_control_ua`), paints a muted `placeholder` in an empty text-like
`input` or `textarea`, bakes the live active element/caret into the layout
snapshot so `:focus`/`:focus-visible`/`:focus-within` resolve, draws a 2px
#1a73e8 UA focus ring and a 1px caret in the focused control, and pins
Tab/Shift+Tab focus order plus `compositionstart`/`compositionupdate`/
`compositionend` IME routing to the focused control in `forms.rs` tests.
The host preedit/commit path end to end is pinned by
`preedit_and_commit_reach_the_focused_control_end_to_end` (content-process
pointer focus -> preedit -> commit reaches the focused control, value `日本`).

**Reading of the matrix:** DOM/events, canvas 2D, WebSockets/fetch, storage and
the house bridge are the non-negotiable core. Multimedia (RTC, capture, MSE,
WebAudio, media elements) rides `jawn-video`/`jawn-audio` behind the seam. DOS
leaves the web UI for an OS-level app, dropping its WebAssembly/WebGL/Workers
rows from the required v1 matrix; Office vendor code remains the legacy-view
candidate and the non-DOS 3D/guide previews are probed separately. First-party
house threads are A4.9 (shared-heap `jawnjs` runtime, first-party only,
`docs/compositor-backed-engine.md`); on a first-party `jawnjs` page the Office
parse (`public/js/manager/office/02_previews.js`, `officeParseOnHeap`) runs on
`jawnos.spawn` over the shared heap and other engines use the Office parse
worker, and outside
websites never receive threads, spawn or shared memory.

## A4.8 native jQuery-compatible core: target matrix and first slice (2026-12-24)

**Decision:** Option B from `docs/compositor-backed-engine.md` A4.8 — a native
jQuery-compatible core in `jawn-web`, not embedded upstream source. The tree's
vendored jQuery 3.6.1 (`public/js/jquery.js`, MIT, `docs/THIRD-PARTY.md` 2.9)
stays the compatibility oracle in tests; nothing is fetched at build or run
time.

`perl scripts/jquery_api_inventory.pl --json` scanned 713 files (public/js and
templates; vendored libraries skipped) and found 14,485 `$()`/`jQuery()`
selector calls in 308 files. Method rows below are the highest-count regex
hits; `implemented` is read from `JQUERY_SUPPORTED_API` in
`engine/crates/jawn-web-host/src/jquery.rs` (103 used rows implemented, 0 needed).

| Row | Matches / files | Status |
| --- | --- | --- |
| `.attr` | 6,939 / 261 | implemented |
| `.text` | 3,588 / 237 | implemented |
| `.on` | 3,281 / 261 | implemented |
| `.find` | 3,192 / 216 | implemented |
| `.val` | 2,585 / 212 | implemented |
| `.append` | 2,518 / 180 | implemented |
| `.each` | 1,684 / 211 | implemented |
| `.closest` | 1,262 / 202 | implemented |
| `.css` | 1,221 / 168 | implemented |
| `.ajax` | 1,117 / 199 | implemented |
| `.prop` | 1,000 / 141 | implemented |
| `.data` | 702 / 72 | implemented |
| `.addClass` | 678 / 139 | implemented |
| `.slice` | 639 / 141 | implemented |
| `.then` | 618 / 97 | implemented (Deferred/Promise) |
| `.isArray` | 604 / 67 | implemented (static) |
| `.hide` | 603 / 143 | implemented (non-animated) |
| `.is` | 586 / 166 | implemented |
| `.first` | 585 / 116 | implemented |
| `.html` | 549 / 120 | implemented |
| `.show` | 486 / 140 | implemented (non-animated) |
| `.appendTo` | 452 / 78 | implemented |
| `.removeClass` | 420 / 117 | implemented |
| `.empty` | 418 / 135 | implemented |
| `.trim` | 410 / 125 | implemented (static) |
| `.remove` | 400 / 133 | implemented |
| `.fail` | 316 / 73 | implemented (Deferred/Ajax) |
| `.post` | 294 / 71 | implemented (Ajax) |
| `.trigger` | 289 / 104 | implemented |
| `.stop` | 99 / 33 | implemented |

Static `$.` rows: `$.ajax` 1,117 / 199 implemented, `$.each` 939 / 125
implemented, `$.post` 281 / 69 implemented, `$.trim` 253 / 72 implemented,
`$.get` 121 / 26 implemented, `$.isArray` 96 / 24 implemented, `$.extend` 71 / 38
implemented, `$.getJSON` 59 / 27 implemented, `$.grep` 55 / 31 implemented,
`$.map` 26 / 16 implemented, `$.contains` 11 / 8 implemented, `$.Deferred` 4 / 4
implemented, `$.when` 2 / 1 implemented, `$.parseHTML` 1 / 1 implemented.

**First native slice landed 2026-12-24:** `engine/crates/jawn-web-host/src/jquery.rs`
adds native `__jawn_jquery_select`, `filter`, `matches_any`, `closest`,
`children`, `parents` and `contains` host functions over `Dom`, and
`JQUERY_SHIM_JS` exposes `$`/`jQuery` (version `jawnos-native-1`): selection,
traversal, attributes/properties/classes/text/value/html, insertion/removal/
clone, CSS/width/height/offset/scrollTop, events (`on`/`off`/`one`/`delegate`/
`trigger` and shorthand names), data cache, `ready` and the core `$.` helpers.
`dom_bindings` installs it after `DOM_SHIM_JS`. Tests:
`engine/crates/jawn-web/tests/a48_native_jquery.rs`, harness row
`jquery_native` in `scripts/jawn_web_harness.pl`, and
`t/2146-jawn-web-a48-jquery.t`. **A4.8.3 Ajax/Deferred landed
2026-12-24:** `$.Deferred` (resolve/reject/notify, With variants, then/pipe/
catch/done/fail/always/progress/state/promise) and `$.when`; `$.ajax` over
`XMLHttpRequest` (`$.ajaxSetup`, `$.ajaxPrefilter`, `$.param`, method/data/
headers/contentType/dataType/beforeSend/dataFilter/success/error/complete/
statusCode/timeout/withCredentials/context, jqXHR abort/headers/status fields)
and `$.get`/`$.post`/`$.getJSON`/`$.getScript`. Tests:
`jawnjs_runs_native_jquery_deferred_and_ajax` (fake XHR, no network).
**A4.8.3b effects/wrapping/queue/load landed 2026-12-24:** `animate`
(property interpolation, duration/easing/complete, timer-backed, `stop`/
`finish`), `fadeIn`/`fadeOut`/`fadeToggle`/`fadeTo`, `slideDown`/`slideUp`/
`slideToggle`, `delay`, `queue`/`dequeue`, `wrap`/`unwrap`, and Ajax `.load`
(url/data/callback or event shorthand). Tests:
`jawnjs_runs_native_jquery_effects_wrapping_queue_and_load`. All 103 used
matrix rows are now implemented.

**A4.8.4 origin policy and capability report landed 2026-12-24:**
`JQueryPolicy` (`enabled`, `allowed_origins`, `max_animations`, `max_queue`)
on `PagePolicy.jquery`; the DOM binder installs `$`/`jQuery` only when
`policy.jquery.allows_origin(url)` holds. `JQUERY_VERSION`, the capability
report (`Page::jquery_capability_report(url)`) and `Page::jquery_enabled(url)`
expose the surface status; `__jawn_jquery_limits` bounds active animations and
per-element queue length. Tests:
`jquery_policy_gates_install_by_origin_and_reports_capability` and
`jawnjs_honors_jquery_policy_caps`. **A4.8.5 measurements landed 2026-12-24:**
`measure_jquery` native/external/gated numbers on box, laptop and phone are
in `docs/compositor-backed-engine.md` §5; native runs the page script with no
idle timers/frames, no network fetch and `jquery_enabled: true`; external
jQuery 3.6.1 parses but stops at `Math.random`.

**A4.8.5 next five native jQuery slices landed 2026-12-24:** selector
 extensions (`:visible`/`:hidden`, `:first`/`:last`/`:eq`/`:even`/`:odd`/`:gt`/
`:lt`, `:contains`, `:header`, form pseudo-classes, `:selected`/`:parent`/
`:animated`/`:focus`, `:not(<extension>)`, `:scope`, comma lists), event parity
(namespaces, `event.data`/`delegateTarget`/`namespace`, `on(map)`, `one`,
`trigger` extra args and namespace filtering, `triggerHandler`, cleanup on
`remove`/`empty`), utility/plugin breadth (`$.extend(true, ...)`,
`$.fn.extend`, `$.isNumeric`, `$.type`, `$.makeArray`, `$.inArray`,
`$.merge`, `$.unique`, `$.camelCase`, `$.nodeName`, `$.escapeSelector`,
`$.parseJSON`, `$.hasData`, `$.Event`, nested/`traditional` `$.param`),
 traversal/manipulation (`nextAll`/`prevAll`, `nextUntil`/`prevUntil`/
`parentsUntil`, `contents`, `detach`, `wrapAll`, `wrapInner`, `replaceAll`,
`clone(true)`, `remove(selector)`, `map` flattening, negative `slice`, `has`,
select/checkbox `val`), and data/dimensions (`$.expando` cache, `.data()`
merging `data-*` via `__jawn_jquery_data_attrs`, unitless CSS numbers,
padding/border-aware dimensions, `offset` setter, document/window
`scrollTop`). Tests: the five `jawnjs_runs_jquery_*` cases in
`engine/crates/jawn-web/tests/a48_native_jquery.rs`. A4.8.5 measurements
landed 2026-12-24 (see `docs/compositor-backed-engine.md` §5); remaining:
A4.8.2 external jQuery 3.6.1 runtime (job slice 00000076, landed 2026-12-25
below) and the durable phone measurement runner (00000078, landed 2026-12-24).

**A4.8.2 external jQuery 3.6.1 runtime landed 2026-12-25:** vendored
`public/js/jquery.js` 3.6.1 loads and runs the A4.8 page matrix under `jawnjs`
in `measure_jquery --mode external` with 0 script failures (`scripts_run: 2`,
`measured: 3,one,true,1`, `jquery_enabled: false`); native remains policy-gated.
The closing slices: RegExp lookahead `(?=...)`/`(?!...)`, `\xHH`/`\uHHHH`/`\f`/
`\v`/`\b` escapes and escaped class ranges (`engine/crates/jawnjs/src/regex.rs`);
assignment target evaluation before the RHS, named function expression
self-binding, `String.prototype.concat` and generic array-like
`Array.prototype.push` (`engine/crates/jawnjs/src/runtime.rs`);
`document.implementation.createHTMLDocument` in the DOM shim
(`engine/crates/jawn-web-host/src/dom_bindings.rs`); and `measured` in
`measure_jquery`. Tests:
`lookahead_assertions_and_escaped_classes`,
`assignment_evaluates_target_before_right_hand_side`,
`named_function_expression_binds_its_own_name`,
`string_concat_joins_arguments`, `array_push_is_generic_over_array_like_objects`,
`jawnjs_runs_vendored_jquery_361_as_an_external_script` and
`t/2167-jawn-web-a48-external-jquery.t`.

**A4.8 follow-up slices landed 2026-12-25 (jobs 00000252–00000256):** the
native core now exposes `jQuery.support`, `jQuery.cssHooks`, `jQuery.cssNumber`,
`jQuery.propHooks`, `jQuery.fx` and `jQuery.expr`, honors `cssHooks`/`cssNumber`/
`propHooks` and `fx.off`/`fx.speeds`, adds `pushStack`/`prevObject`/collection
`.promise()` and `Deferred.promise(target)`, and `holdReady`/`readyException`.
The A4.8 exit checks are pinned as tests (no idle timers/frames, route bridge
unchanged, no network request) and the per-machine external jQuery 3.6.1 rows
(dev, Laptop, phone) are recorded in `docs/compositor-backed-engine.md` §5.
Tests: `jawnjs_runs_native_jquery_plugin_hooks_and_support`,
`jawnjs_runs_native_jquery_push_stack_and_promise`,
`jawnjs_runs_native_jquery_hold_ready_and_ready_exception`,
`jquery_pages_have_no_idle_timers_or_frames`,
`jquery_keeps_the_route_bridge_and_leaves_the_network_offline` and
`t/2168-jawn-web-a48-next-five.t`.

## A4.6 jawnjs house JavaScript compatibility report (2026-12-25)

Tools: `engine/crates/jawnjs/examples/parse_corpus.rs` (also wrapped by
`scripts/jawnjs_corpus_report.pl`) parses every `.js` under a root;
`engine/crates/jawnjs/examples/runtime_probe.rs` runs 106 fresh-runtime
probes with expected values. The report was re-taken at `v0.1.7295` after the
A4 next five slices 10 (async/await, Symbol/WeakMap/BigInt, harness).

**Parse (`public/js`, 364 files): 353 parse, 11 fail.** Hand-written WebUI
code (`manager/`, `universal/`, `chunks/` and top-level house files, excluding
`vendor/`, `office/vendor/`, `dos/`, `*.min.js`, `jquery-ui.js` and
`three.min.js`): **347 files, 347 parse, 0 fail**; vendor/bundled: 17 files,
6 parse, 11 fail (the DOS emulator files, minified office/vendor bundles
over the explicit caps, mediapipe wasm and three.min.js). `public/js/jquery.js`
(unminified 3.6.1) parses.

House parse failures by cause: **none remaining**. The earlier slices cleared
numeric literals (**00000069**), expression/operator syntax (**00000070**),
async/await and class/fields/private/generator syntax (**00000071**), and
parse budgets (**00000075**); the remaining files are vendored or DOS bundles
excluded from the house set on purpose.

**Runtime probe: 106 of 106 pass.** `Math.random` (**00000072**), `[] instanceof
Array` and the built-in method breadth (**00000073**), and `Symbol`,
`WeakMap`/`WeakSet`, `BigInt`/`10n` and generator/label syntax (**00000074**,
**00000071**, **00000052**) all pass; the async/generator suspension,
`yield*`/async-generator and for-await/async-iterator slices (**00000236**,
**00000261**, **00000263**) add generator `next`/`return`/`throw`,
synchronous-to-first-`await`, `yield*`, `for await` and async-iterator hook
probes; the probe is pinned by `t/2163-jawnjs-house-js.t`.

**Verdict:** the hand-written JawnOS WebUI JavaScript parses in `jawnjs`
(347/347 house files) and the 102-probe runtime matrix is green; the smoke
run of the Clock helpers and manager boot index under the `jawn-web` DOM/jQuery
shims passes (`engine/crates/jawn-web/tests/a4_house_smoke.rs`). The A4.8.2
external jQuery 3.6.1 slice (00000076) and the durable phone measurement
runner (00000078) remain open; follow-up slices are posted under `00000050`:
00000069 numeric literals, 00000070 expression/operator syntax, 00000071
await/class syntax, 00000072 Math breadth, 00000073 built-in
methods/instanceof, 00000074 Symbol/WeakMap/BigInt, 00000075 parse budgets,
00000076 A4.8.2 external jQuery 3.6.1 on jawnjs, 00000077 house WebUI
parse/run harness, 00000078 durable phone measurement runner.

**Update 2026-12-25:** after slices 00000069–00000075 and the A4.8.2 runtime
slices, the external jQuery 3.6.1 no longer stops at `Math.random`
(`random is not a function` was the 2026-12-24 state); it loads and runs the
A4.8 page matrix under `jawnjs` with 0 script failures (see A4.8.2 above).

**Update 2026-12-25 (job 00000238):** with the vendor/dos parse follow-ups the
corpus parses 361 of 364 files under explicit house/vendor budgets (347/347
house; 14/17 vendor/bundled with `ParseOptions::vendor_bundle()` 600,000
tokens); three bundles are documented exclusions reported by `parse_corpus`:
`office/vendor/pdf.min.js` (destructuring assignment expression),
`office/vendor/pdf.worker.min.js` and `three.min.js` (computed class member
names).

**Update 2026-12-30 (job 00000892):** destructuring assignment expressions
(`[a, b] = ...`, `({ a } = ...)`, elided targets `[, a]`), computed class member
names (`[expr]() {}`, `get [expr]()`, static and instance fields) and the
`**`/multiplicative precedence fix are in the jawnjs parser, with runtime
execution for destructuring assignment targets. `parse_corpus` now reports
**376 of 376 files parse, 0 failed, 0 excluded**: all house files and every
vendor bundle including `pdf.min.js`, `pdf.worker.min.js` and `three.min.js`
parse under `ParseOptions::vendor_bundle()`; the tree had 364 files at the
2026-12-25 sample.

## 3. A engine build and acceptance plan

A is JawnOS's own `jawn-web` engine (`engine/crates/jawn-web`), built in Rust on
the B spine. The reference engines — Servo, WPE WebKit, WebKitGTK, Qt WebEngine
and Android WebView — remain measured oracles and the fallback until the matrix
is green; their builds are comparisons, not the base.

1. **First slice (landed 2026-12-23).** `engine/crates/jawn-web` is a workspace
   member depending only on `jawn-ui`: `src/html.rs` (tokenizer/tree builder),
   `src/css.rs` (rules/selectors/specificity/declarations), `src/style.rs`
   (UA defaults, cascade, inline style, inheritance, colours/lengths),
   **HTML RCDATA parsing landed 2026-12-23:** `src/html.rs` parses `<textarea>`
   and `<title>` as RCDATA (literal tags, decoded entities) and closes raw/RCDATA
   elements only on a real tag boundary.
   `src/layout.rs` (block/inline layout, wrapping, alignment, painting into the
   retained scene), `examples/render.rs` (PPM), and the staged `jawn-web` host
   (`src/bin/jawn_web.rs`: `render` to PPM or `host` in a Wayland toplevel,
   built and staged by `scripts/build_web.pl`). `Page::parse`, `Page::scene`,
   `Page::frame`, `render_html`. No networking, images or form-control layout yet.
   **CSS/layout breadth started 2026-12-23:** `width` (pixels or percent),
   `min-width`/`max-width`, horizontal `margin: auto` centring and `border`
   (shorthand, sides, width and colour with currentcolor default) resolve in
   `src/style.rs`; `src/layout.rs` resolves percentages against the containing
   block, clamps by the min/max widths, centres a declared width between auto
   margins, sizes/paints the border box, paints inline element
   background/border/padding boxes around each line run and lays out a
   `display: inline-block` element as an atomic box on the line. Percentage
   margin and padding resolve against the containing block's content width.
   **Text-stack seam started 2026-12-23:** `src/text.rs` (`TextEngine` trait,
   `UiTextEngine` default) measures and splits text for layout, with breaks at
   whitespace, after `-` and between CJK ideographs; fonts/shaping/bidi plug in
   behind the trait.
   **A3 text line-break and whitespace classes landed 2026-12-23:**
   CSS-collapsible whitespace stays distinct from NBSP, ZWSP/word-joiner and
   soft hyphen are zero-width break points, and break classes keep closing
   punctuation with the preceding run and opening punctuation with the next
   (soft hyphens display a `-` when split).
   **A3 text Latin-1 glyph coverage landed 2026-12-23:** `jawn-ui` text
   composes accented Latin-1 letters from ASCII bases with diacritics and
   shapes the Latin-1 ligatures/symbols; unknown characters still fall back to
   `?`.
   **A3 text bidi seam started 2026-12-23:** `src/bidi.rs` detects the
   paragraph direction and resolves explicit embeddings, numbers and neutrals
   into levels, then returns visual runs flagged reversed for odd levels.
   **A3 text punctuation and currency glyphs landed 2026-12-23:** dashes,
   curly quotes, the ellipsis, bullets, daggers, primes, guillemets and the
   euro have their own 5x7 glyphs in `jawn-ui` text.
   **A3 text Latin Extended-A glyph coverage landed 2026-12-23:**
   `jawn-ui` composes Latin Extended-A letters (macron, breve, dot above,
   double acute, caron, ogonek/cedilla, strokes) and shapes the dotless i,
   ligatures and other Extended-A letters directly.
   **A3 text Greek glyph coverage landed 2026-12-23:** `jawn-ui` text shapes
   the Greek alphabet (shared-shape letters reuse the Latin glyphs, the rest
   have their own rows).
   **A3 text Cyrillic glyph coverage landed 2026-12-23:** `jawn-ui` text
   shapes the Russian/Ukrainian Cyrillic alphabet (shared-shape letters reuse
   Latin glyphs, `Ё ё ї` compose a diaeresis).
   **A3 text wrapping helper landed 2026-12-23:** `jawn-ui` `wrap_text`
   collapses whitespace and wraps at spaces, hyphens and CJK boundaries with a
   handled `\n` paragraph break.
   **A3 text ellipsize helper landed 2026-12-23:** `jawn-ui` `ellipsize` fits
   one line to a width and appends an ellipsis when it overflows.
   **A3 text line-height support landed 2026-12-23:** `TextStyle::line_height`
   and `with_line_height` control the scaled line step for measurement and
   drawing.
   **A3 text arrows and math glyphs landed 2026-12-23:** arrows (`← → ↑ ↓ ↔ ⇒`)
   and common math operators (`∀ ∃ ∈ ∑ ∞ ≤ ≥ ⊂ ⊆ ⊕`) have their own glyphs.
   **A3 text accented Greek glyphs landed 2026-12-23:** accent composition
   works on any base glyph and composes tonic/diaeresis Greek vowels (`ά έ ή ί
   ό ύ ώ ϊ ϋ ΐ ΰ`).
   **A3 text underline styling landed 2026-12-23:** `TextStyle::underline`
   and `with_underline` paint an underline under each shaped line.
   **A3 text wrapped block measurement landed 2026-12-23:** `jawn-ui`
   `wrap_text_size` returns the width and line-stepped height of text wrapped
   to a width.
   **A3 text wrapped drawing helper landed 2026-12-23:** `jawn-ui`
   `draw_text_wrapped` wraps text to the bounds width and paints each line.
   **A3 text strikethrough and overline styling landed 2026-12-23:**
   `TextStyle::strikethrough`/`overline` draw rules through and above each
   shaped line.
   **Single-line flexbox landed 2026-12-23:** `display: flex`/`inline-flex`,
   direction, `flex-wrap` (wrap/wrap-reverse), justify-content, align-items,
   gap, grow/shrink/basis and the `flex` shorthand resolve in `src/style.rs`;
   `src/layout.rs` lays out row/column flex and wraps row items onto stacked
   flex lines.
   **Grid layout landed 2026-12-23:** `display: grid`/`inline-grid`,
   `grid-template-columns`/`grid-template-rows` (px, percent, `fr`, `auto`,
   `repeat(N, track)`), implicit row-major placement, `column-gap`/`row-gap`,
   `justify-content` and `align-items` resolve in `src/style.rs` and lay out in
   `src/layout.rs` (`layout_grid_children`).
   **DOM/events/forms basics started 2026-12-23:** `src/dom.rs` is a live
   arena DOM (mutation, id/tag/selector queries, style/layout invalidation,
   snapshot back to the layout tree), `src/events.rs` dispatches
   capture/target/bubble listeners, and `src/forms.rs` stores value/checked
   state, collects `form_data`, validates required/email and dispatches
   cancelable submit/reset. `Page` holds the live `Dom`.
   **A2 DOM follow-up started 2026-12-23:** `src/dom.rs` adds HTML
   serialization/fragment insertion, cloning, queries and a mutation-record
   log; `src/events.rs` adds `stop_immediate_propagation`, the dispatch path
   and removal/re-entrant-safe listener storage; `src/forms.rs` adds
   focus/blur with `active_element`, labels, disabled fieldsets,
   `novalidate`/submitter overrides and length/number validation; `SceneCache`
   re-renders only on a revision or viewport change.
   **A2 selectors and observers started 2026-12-23:** `src/css.rs` adds
   attribute selectors and `>`, `+`, `~` combinators; `src/dom.rs` adds the
   `MutationObserver` registry with batched `flush_mutation_observers` and
   element-sibling helpers.
   **A2 pseudo-classes and form-control painting started 2026-12-23:**
   `:checked`, `:disabled`, `:first-child`, `:last-child`, `:empty`, `:focus`
   and `:not(<compound>)` resolve through `SelectorTarget` (live DOM state
   included); `Dom::to_document` bakes form state for layout, and default
   control boxes, labels, selected options and check marks paint in
   `src/style.rs`/`src/layout.rs`.
   **A2 cascade and form extras started 2026-12-23:** `Selector::matches_tree`
   resolves sibling combinators and sibling pseudo-classes for the stylesheet
   cascade; forms add `pattern` validation, `<select multiple>` values and
   multi-pair `form_data`; multi-select labels join in layout and radio marks
   paint as inset dots.
   **A2 validity and focus navigation started 2026-12-23:** `:valid`/`:invalid`
   evaluate constraint validation in the parsed tree and the live DOM;
   `tab_order`/`focus_next`/`focus_previous` follow positive `tabindex` and
   natural order while skipping disabled and hidden inputs.
   **A2 input events and file inputs started 2026-12-23:** user edits dispatch
   bubbling `input` with `change` on commit/blur (selects and checkbox/radio
   clicks fire both immediately; programmatic `set_value` stays silent);
   `<input type="file">` stores host-chosen `files`/`set_files`, validates
   `required`, contributes multi-file `form_data` and paints `Choose File` or
   the chosen names.
   **A2 IME composition and text editing started 2026-12-23:** `src/forms.rs`
   adds `Selection` and a per-control caret/selection with an IME preedit
   buffer: `selection`/`set_selection`/`select_all`, `insert_text`,
   `delete_backward`/`delete_forward` (cancelable `beforeinput`, then value
   update and `input` with the caret moved), and `composition_start`/
   `composition_update`/`composition_commit`/`composition_cancel`/
   `composition_text` dispatching bubbled `compositionstart`/
   `compositionupdate`/`compositionend` events.
   **A2 focus events and relatedTarget started 2026-12-23:** `Event` gains
   `related_target`/`cancel_bubble` (`with_related_target`/`cancel_bubble`),
   and `focus`/`blur` dispatch non-bubbling `focus`/`blur` then bubbling
   `focusin`/`focusout` with `relatedTarget`.
   **A2 keyboard events and editing defaults started 2026-12-23:**
   `Event` gains `key`/`modifiers` (`Modifiers`, `with_key`/`with_modifiers`),
   `key_down` applies caret/editing/focus/commit defaults after a cancelable
   `keydown`, and `key_up` dispatches `keyup`.
   **A2 validity state and invalid events started 2026-12-23:**
   `ValidityState`/`validity` report per-control flags (url, multiple email,
   range and step checks), `set_custom_validity` stores a custom error, and
   `check_validity`/`report_validity` dispatch non-bubbling `invalid` events.
   **A2 submission encoding and submitter data started 2026-12-23:**
   `FormSubmission` carries `enctype`/`target` and encodes urlencoded,
   text/plain and multipart bodies; `submit_form_with` includes the submitter
   name/value and attribute overrides.
   **A2 input event payloads started 2026-12-23:** `Event` gains
   `input_type`/`data`; `beforeinput`/`input` carry `inputType` and data.
   **A2 FormData object started 2026-12-23:** `FormData` and
   `form_data_object`/`form_data_with` model ordered form entries with
   mutation and urlencoded encoding.
   **A2 disabled legend, optgroup and select index started 2026-12-23:**
   the first legend of a disabled fieldset stays enabled, disabled optgroups
   disable options, and single selects expose `selected_index`/
   `set_selected_index` and explicit clearing.
   **A2 form reset breadth started 2026-12-23:** `reset_form` clears all
   live state of form-owned controls, including `form="..."` controls
   outside the form.
   **A2 submission request builder started 2026-12-23:**
   `FormSubmission::to_request` builds method/url/content-type/body for GET
   queries and POST bodies.
   **A2 form state pseudo-classes started 2026-12-23:** `:required`,
   `:optional`, `:read-only`, `:read-write`, `:enabled`, `:in-range` and
   `:out-of-range` resolve through `SelectorTarget` in the parsed tree and the
   live DOM.
   **A2 click_at mouse dispatch started 2026-12-23:** `Dom::click_at` dispatches
   `click` with `client_x`/`client_y`, `button` and a buttons bitmask,
   forwards the pointer fields through label activation and applies the same
   default actions and `preventDefault` handling as `click`.
   **A2 SubmitEvent submitter and image coordinates started 2026-12-23:**
   `Event.submitter` carries the submit button, `submit_form_at` adds image
   `name.x`/`name.y` entries and `click_at` on an image uses the click point.
   **A2 mouse move and dblclick dispatch started 2026-12-23:**
   `mouse_over`/`mouse_out`/`mouse_enter`/`mouse_leave` dispatch pointer
   events with `related_target` and coordinates, and `double_click`
   dispatches `dblclick`.
   **A2 implicit form submission on Enter started 2026-12-23:**
   `default_submit_button`/`implicit_submit` click the default submit button
   or submit a single-input form from Enter on a text input.
   **A2 keyboard activation started 2026-12-23:** `key_down` activates
   buttons/inputs with Enter and Space through `click` (checkbox/radio on
   Space), keeping Space as text input in editable controls.
   **A2 radio group required validation started 2026-12-23:** a required
   radio is valid when any radio in its name/form-owner group is checked.
   **A2 maxlength enforcement started 2026-12-23:** `insert_text` clamps
   inserted text to `maxlength` and trims the input event data.
   **A2 select event and set_range_text started 2026-12-23:** `select`
   selects the whole value with a bubbling `select` event and
   `set_range_text` replaces a character range silently.
   **Runtime seam landed 2026-12-23:** `src/runtime.rs` defines the
   object-safe `JsRuntime` trait, values/errors/host callbacks and the
   dependency-free `NullRuntime`; `Page::run_scripts` evaluates `<script>`
   elements through it (runtime/script tests in `t/2105-jawn-web-engine.t`).
   **A5 origin storage landed 2026-12-23:** `src/storage.rs` parses origins,
   keeps a `CookieJar` (domain/host-only, path, Secure, HttpOnly, SameSite,
   Max-Age, expiry/pruning and deletion) and per-origin `Storage` for
   localStorage/sessionStorage with a 5 MiB default quota; `Page` owns both and
   `run_scripts_for_url` installs the `__jawn_storage_*`/`__jawn_cookie_*` host
   functions plus the `localStorage`/`sessionStorage` shim before page script.
   **A5 fetch core landed 2026-12-23:** `src/net.rs` resolves URLs, speaks
   HTTP/1.1 (`HttpRequest::to_http1`, `HttpResponse::parse_http1`,
   Content-Length/chunked), runs `Network::fetch` over a `Transport` seam
   (cookies, credentials, CORS, redirects, 20-hop cap) with a plain-HTTP
   `TcpTransport`, and exposes `__jawn_fetch*`/`FETCH_SHIM_JS`; `Page` owns
   `network`.
   **A5 WebSocket and XHR landed 2026-12-23:** `src/websocket.rs` carries the
   RFC 6455 handshake keys, frame codec, fragmentation, ping/pong/close and a
   `WebSocket` client over a `WebSocketStream` seam (plain `ws://`
   `connect_tcp`); `src/xhr.rs` is the `XmlHttpRequest` state machine and
   `XhrHub` with `__jawn_xhr_*`/`XHR_SHIM_JS`; `Page` owns `xhr`.
   **A5 request Cache-Control landed 2026-12-23:** request `no-store`,
   `no-cache` and `max-age` gate `HttpCache::lookup`/`store_response`.
   **A5 cache, async XHR and TLS landed 2026-12-23:** `src/cache.rs` caches
   GET responses (`Vary`, `Cache-Control`, `Expires`, validators and `304`
   revalidation) behind `Network::fetch`; `XhrHub::pump` streams async XHR
   chunks with events; the optional `native-tls` feature adds
   `NativeTlsTransport` (HTTPS) and `connect_tls` (`wss://`).
   **A5 WebSocket event loop, host loop and persistent cache landed
   2026-12-23:** `WebSocketHub` + `WEBSOCKET_SHIM_JS` poll sockets and deliver
   WebSocket events through `Page::pump_async` (XHR chunks, WebSocket events,
   promise jobs); `HttpCache::save_to_path`/`load_from_path` persist entries
   atomically.
   **A5 XHR responseType landed 2026-12-23:** `responseType` is validated and
   stored on `XmlHttpRequest`/`XhrHub`, the host functions expose it, and the
   shim computes `response` as text or parsed JSON.
   **A5 XHR binary response types landed 2026-12-23:** `arraybuffer` and
   `blob` responses are built from the base64 body bytes host function.
   **A5 WebSocket Origin and cookies landed 2026-12-23:** `WebSocketHub`
   shares the page `CookieJar` and configured page origin, sending the page
   `Origin` and matching `Cookie` header (HttpOnly included; `wss://` matches
   Secure cookies) on every handshake; extra headers allow only `Origin` and
   `Cookie` so page values cannot replace the handshake fields.
   **A5 WebSocket subprotocols and close reason landed 2026-12-23:** the page
   `Sec-WebSocket-Protocol` list is token-validated and offered on the
   handshake, the server's choice is validated and exposed as `ws.protocol`,
   and Close-frame reasons reach `CloseEvent.reason`.
   **A5 WebSocket binary messages landed 2026-12-23:** `send()` accepts
   `ArrayBuffer`/typed arrays as base64 binary frames, `ws.binaryType`
   (`blob`/`arraybuffer`) selects the message payload type, and incoming binary
   frames are delivered through a `binary` handler event.
   **A5 WebSocket permessage-deflate framing and Blob sends landed
   2026-12-28 (job 00000598):** the negotiated extension is wired into the
   frame path in `src/websocket.rs`: outgoing Text/Binary frames compress and
   set RSV1 (`send_frame`), incoming RSV1 frames are validated against the
   negotiated extension (RSV1 on a control frame or without a negotiated
   extension is a protocol error), the `MessageAssembler` decompresses complete
   and fragmented messages before UTF-8/binary delivery, and the embedded
   `WEBSOCKET_SHIM_JS` `WebSocket.send` reads a `Blob` via `arrayBuffer()` or
   `FileReader` instead of stringifying it to `[object Blob]`; a `MemoryStream`
   test feeds a compressed RSV1 server frame through a fully negotiated
   handshake and round-trips an outgoing compressed frame. The hub still
   offers permessage-deflate only from an explicit `extra`
   `Sec-WebSocket-Extensions` header; the desktop ws-proxy default offer and
   untrusted-page `wss://` support remain the documented follow-up.
   **A5 WebSocket default permessage-deflate offer and wss refusal landed
   2026-12-28 (job 00000639):** `handshake_extra_headers` now offers
   `Sec-WebSocket-Extensions: permessage-deflate` on every hub page socket; a
   server that declines omits the response extension and the socket stays
   uncompressed. The desktop ws tunnel already forwards the extension header
   and splices the raw socket (`jawn_web_shell.py`), so first-party compression
   passes through the local proxy with no shell change. Direct `wss://` without
   the optional `native-tls` feature is a clear, tested engine refusal
   (`wss:// needs the native-tls feature`). Enabling native-tls in the
   X11/Qt desktop build (`scripts/build_web.pl`, `src/bin/jawn_web.rs`), the
   `docs/webengine-interface.md` tunnel/wss note and desktop-host proxy
   verification remain with the desktop engine effort (job 00000537) and
   deployment.
   **A5 trust policy landed 2026-12-23:** `src/trust.rs` records HSTS and
   upgrades HTTP targets, blocks mixed content from a secure context and
   answers secure-context checks; `Network` applies it to `fetch`.
   **A5 CORS preflight landed 2026-12-23:** `Network::fetch` preflights
   cross-origin non-simple requests with `OPTIONS` and enforces the CORS allow
   headers before sending the request.
   **A5 Content Security Policy landed 2026-12-23:** `src/csp.rs` parses
   directives and host sources, `connect-src` guards `Network::fetch` and
   inline scripts need `'unsafe-inline'` under a page meta policy.
   **SpiderMonkey backend removed 2026-12-25:** the opt-in feature, runtime
   module, C shim and `build.rs` were deleted; `jawnjs` is the runtime.
   **Typed route bridge landed 2026-12-23:** `src/routes.rs`/
   `src/routes_generated.rs` (generated by `scripts/engine_route_catalog.pl`)
   catalogue the 196 `app.do` routes; `src/route_bridge.rs` installs
   `jawnos_route` and `jawnos.route(name, params)` on the runtime seam,
   `RouteBridge::install` hands it to any `JsRuntime` backend, `Page::run_scripts_with_routes` installs
   storage, cookies, fetch plus routes, and `scripts/engine_route_bridge.pl`
   resolves/dispatches through `JawnOS::Routes` (`t/2109-engine-route-bridge.t`).
   **Review hardening 2026-12-23:** the A5 storage/fetch and route-bridge code was reviewed against malicious web content. The `__jawn_cookie_header` host function (the page-JS cookie read path) no longer returns `HttpOnly` cookies; they are still attached to network requests by `CookieJar::header_for`, and the non-HTTP `__jawn_cookie_set` write path cannot overwrite or delete an existing `HttpOnly` cookie (RFC 6265). Set-Cookie/Set-Cookie2 are forbidden response-header names: the fetch and XHR header APIs (`__jawn_fetch_header`, `getResponseHeader`, `getAllResponseHeaders`) return nothing for them even though the jar still stores and sends the cookies, so HttpOnly session tokens cannot be read back from a response. A single-label `Domain` attribute (a TLD such as `com`) is refused as a minimal public-suffix/supercookie backstop until a full Public Suffix List ships. `HttpRequest::to_http1` rejects CR/LF and other control characters in the method, request target and header names/values, closing request/header injection through page-controlled `fetch` arguments, and the plain-HTTP transport caps a buffered response at 64 MiB. The typed route bridge is documented and commented as a trusted-first-party-only surface: `Page::run_scripts_for_url` deliberately does not install `jawnos_route`, so arbitrary web content cannot reach the 196 Manager routes.
   **JS DOM bindings landed 2026-12-23:** `src/dom_bindings.rs` exposes the live
   DOM through `__jawn_dom_*` host functions and `DOM_SHIM_JS` (`document`,
   element/node wrappers, mutation, selectors, `window.location`,
   `Event`/`CustomEvent` and listeners); `Page::run_scripts_for_url_with_dom`
   and `run_scripts_with_dom` (trusted first-party, with the route bridge) run
   page scripts with the bindings. The `route_page` example was removed with
   the SpiderMonkey backend on 2026-12-25 (see
   `docs/compositor-backed-engine.md`).
   **A3 floats and clear landed 2026-12-23:** `float`/`clear` resolve in
   `src/style.rs`; `src/layout.rs` places shrink-to-fit floats at the container
   edge, wraps inline lines beside them and clears boxes below them.
   **A5 durable profile store landed 2026-12-23:** `src/storage.rs` adds
   `Profile` with atomic save/load of persistent cookies and per-origin
   localStorage (session state dropped); malformed files are refused.
   **A2 JS form state and focus bindings landed 2026-12-23:**
   `src/dom_bindings.rs` adds `value`/`checked`/`disabled`/`name`/`type`/
   `form`/`elements` properties, `focus()`/`blur()`, `document.activeElement`
   and the `__jawn_dom_*` host functions behind them.
   **A2 DOM classList, dataset, style and closest landed 2026-12-23:**
   `src/dom_bindings.rs` adds the class-list host functions,
   `__jawn_dom_closest` and `__jawn_dom_attr_names`; the shim builds element
   `classList`, `dataset` (camelCase `data-*`), `style` (`cssText` and
   `getPropertyValue`/`setProperty`/`removeProperty`) and `closest()`.
   **A2 DOM insertion APIs and fragments landed 2026-12-23:**
   `Dom::insert_adjacent_html` and the shim's `before`/`after`/`replaceWith`,
   `prepend`/`append`/`replaceChildren`, `insertAdjacentHTML`/`Text`/`Element`
   and `document.createDocumentFragment()` insert parsed fragments and expand
   fragments on insert.
   **A5 XHR timeout and withCredentials landed 2026-12-23:** `src/xhr.rs` adds
   async `timeout` (fired before connect or mid-stream via `send_async_at`/
   `pump_at`) and `withCredentials` mapped to `Credentials::Include`.
   **A3 replaced elements landed 2026-12-23:** `img`/`canvas`/`video`/
   `iframe`/`embed`/`object`/`svg` get inline-block boxes from their
   `width`/`height` attributes (CSS overrides) with placeholder fills and
   `img` `alt` text.
   **A3 vertical-align length and percentage offsets landed 2026-12-25:**
   `vertical-align` accepts pixel lengths and percentages of the line box; an
   inline-block is shifted up for a positive offset and down for a negative one
   without changing line height.
   **A3 positioning landed 2026-12-23:** `position: relative` offsets a block
   visually and `absolute`/`fixed` boxes leave flow at top/left/right/bottom
   insets against the parent content box.
   **A5 profile page wiring landed 2026-12-23:** `lib.rs` exports `Profile`,
   `save_profile` and `load_profile`, and `Page::save_profile`/`load_profile`
   capture/apply persistent cookies and local storage at the current time.
   **A2 selector breadth landed 2026-12-23:** `src/css.rs` adds `AnPlusB` and
   the `:nth-child`/`:nth-last-child`/`:nth-of-type`/`:nth-last-of-type`,
   `:first-of-type`/`:last-of-type`/`:only-of-type`, `:only-child`, `:root`
   and `:is()`/`:where()` pseudo-classes with specificity; parsed-tree and live
   DOM targets resolve child/type positions.
   **A2 selector :lang and attribute flags landed 2026-12-23:** attribute
   selectors accept the `i` (case-insensitive) and `s` flags, and `:lang()`
   resolves the nearest `lang` attribute on both selector targets.
   **A9 accessibility tree landed 2026-12-23:** `src/accessibility.rs` derives
   roles, accessible names, states and focus from the live DOM
   (`build_accessibility_tree`, `Page::accessibility_tree`), omitting hidden
   subtrees and unwrapping presentation roles; the AT-SPI and Android
   accessibility bridges consume it.
   **A9 accessibility ARIA breadth landed 2026-12-23:** adds `pressed`,
   `invalid`, `current`, `live`, `multiselectable` states, `aria-checked`/
   `aria-selected` handling and slider/progressbar/switch/rowheader/tab/
   menuitem roles.
   **A9 accessibility descriptions and landmark roles landed 2026-12-23:**
   `aria-describedby` descriptions, implicit `alert`/`status` live defaults and
   alert/status/article/complementary/search/menu/tablist/tree/rowgroup roles.
   **A5 downloads landed 2026-12-23:** `src/download.rs` records completed
   responses in a `DownloadManager` (`Content-Disposition` attachment
   detection, `filename`/`filename*` parsing, sanitized filenames and safe
   `save_to_dir`); `Page` owns `downloads` with
   `record_download`/`download_url`.
   **A5 IndexedDB core landed 2026-12-23:** `src/indexeddb.rs` adds an
   origin-scoped `IndexedDb` (databases, object stores,
   `put`/`add`/`get`/`delete`/`clear`/`keys`/`entries`/`count`, auto-increment
   keys), the `__jawn_idb_*` host functions with `INDEXEDDB_SHIM_JS`
   (`jawnosIDB`) and `Page::indexeddb`/`install_indexeddb_host_functions`.
   **HTML optional end tags landed 2026-12-23:** `src/html.rs` auto-closes
   `p`, `li`, `dt`/`dd`, `option`/`optgroup` and table cells/rows when the
   next opening tag starts.
   **HTML named entity breadth landed 2026-12-23:** `src/html.rs` decodes
   common named references (typography, currency, math, accents, Greek) in
   text, RCDATA and attribute values.
   **HTML rawtext elements landed 2026-12-23:** `xmp`/`iframe`/`noembed`/
   `noframes` content is raw text and `plaintext` consumes the rest of the
   document.
   **A3 box-sizing and height limits landed 2026-12-23:** `box-sizing:
   border-box` includes padding/border in declared widths and `min-height`/
   `max-height` clamp content heights.
   **A3 text-transform landed 2026-12-23:** `text-transform` is parsed and
   inherited and applied to block, inline, flex and grid text.
   **A3 overflow hidden clipping landed 2026-12-23:** `overflow: hidden` (and
   scroll/auto) clips child content to the box.
   **A3 border-radius landed 2026-12-23:** `border-radius` paints a rounded
   background and (with a set background) a rounded border colour.
   **A3 border-style landed 2026-12-23:** `border-style` parses
   `solid`/`dashed`/`dotted`/`none` and dashed/dotted strips paint.
   **A3 text-decoration landed 2026-12-23:** `text-decoration` underline,
   line-through and overline rules paint with collected text.
   **A3 text-decoration styles landed 2026-12-25:** `text-decoration-color` and
   `text-decoration-style` (solid/double/dotted/dashed) colour and pattern the
   decoration rules, and the shorthand accepts them.
   **A3 white-space nowrap landed 2026-12-23:** `white-space: nowrap` keeps a
   text run on one line.
   **A3 text-indent landed 2026-12-23:** `text-indent` shifts the first line
   of a block inline context.
   **A3 vertical-align landed 2026-12-23:** `vertical-align`
   `baseline`/`top`/`middle`/`bottom` positions inline blocks on the line.
   **A3 UA typography defaults landed 2026-12-23:** headings, `hr`, lists and
   blockquotes get UA sizes, margins and indentation that CSS can override.
   **A3 vertical margin collapsing landed 2026-12-23:** adjacent block
   siblings collapse their vertical margins to the larger.
   **A3 white-space pre modes landed 2026-12-23:** `pre`, `pre-wrap` and
   `pre-line` preserve spaces and line feeds, wrapping only `pre-wrap`.
   **A3 line-height landed 2026-12-23:** `line-height` (normal, multiplier or
   px) sets the line box height lines advance by.
   **A3 list markers landed 2026-12-23:** `<ul>` bullets and `<ol>` decimal
   markers paint before `<li>` content; `list-style` can switch or hide them.
   **A3 overflow scrollbars landed 2026-12-23:** `overflow: auto`/`scroll`
   clamps to the box and paints a vertical scrollbar track and thumb.
   **A3 opacity landed 2026-12-23:** `opacity` scales the alpha of a block's
   painted box and descendants, compounding when nested.
   **A5 cache heuristic freshness landed 2026-12-23:** a response without
   explicit freshness gets 10% of its `Last-Modified` age (capped at one day)
   as a heuristic lifetime; explicit headers still override it.
   **A4 slices 0–4 landed 2026-12-23:** `src/runtime.rs` adds runtime
   capabilities and the shared conformance corpus; `src/scripts.rs` loads
   inline/external/module scripts under `ScriptPolicy` with defer/async order
   and contained failures; `src/timers.rs` owns clamped, capped timers and
   animation frames that suspend while hidden and expose `Page::next_wakeup_ms`;
   `src/policy.rs` + `src/storage.rs` add `PagePolicy`/`ScriptPolicy`/
   `CookiePolicy`/`StoragePolicy` presets and the house user stylesheet;
   `src/dom_bindings.rs` adds selection/IME/composition/files/validity and the
   native↔JS event bridge. `Page::run_page` runs a page under policy. Remaining:
   module loader, script watchdog, unhandled rejections, layout-visible APIs,
   hardening measurements.
   **A5 XHR upload and MIME override landed 2026-12-23:** `src/xhr.rs` adds
   the `upload` event object, `overrideMimeType`/`response_mime_type` and the
   MIME host functions.
   **A2 mouse and pointer event fields landed 2026-12-23:** `src/events.rs`
   carries button/buttons, client/screen coordinates, wheel deltas and pointer
   id/type/primary state on `Event`.
   **A5 cache directives breadth landed 2026-12-23:** `src/cache.rs` honours
   `Age`, `immutable`, `must-revalidate`, request `max-stale`/`min-fresh` and
   `Pragma: no-cache`.
   **A5 Cache Storage core landed 2026-12-23:** `src/cache_storage.rs` adds
   origin-scoped named caches of request-URL/response pairs (`put`,
   `match_response`, `match_ignore_search`, `delete`, `keys`, `clear`), the
   `__jawn_caches_*` host functions + `jawnosCaches` shim and
   `Page::cache_storage`/`install_cache_storage_host_functions`.
   **A7 canvas 2D core landed 2026-12-23:** `src/canvas.rs` adds an RGBA
   `Canvas` rasterizer (rects, lines, polygons, source-over blending) and a
   `Canvas2D` state with CSS colour styles and paths.
   **A4.1 ES module loader and inline handlers landed 2026-12-23:**
   `src/modules.rs` lowers top-level static `import`/`export` into
   `globalThis.__jawn_modules`, fetches dependencies under `ScriptPolicy` with
   cycle/depth/size limits and contained failures, and `src/scripts.rs` routes
   module scripts through it; `src/dom_bindings.rs` adds policy-gated `on*`
   inline handlers (`__jawn_dom_inline_handler(s)`, invokeInline hook). Dynamic
   `import()` and live bindings landed 2026-12-24; full export syntax remains.
   **A5 service-worker guard landed 2026-12-23:** `src/service_worker.rs` adds
   a default-deny `ServiceWorkerGuard` (origin allowlist, same-origin script and
   scope, scope capped to the script directory, attempt log) with the
   `__jawn_sw_*` host functions and `navigator.serviceWorker` shim, wired into
   `Page::service_workers` and `run_scripts_for_url*`.
   **A5 IndexedDB persistence landed 2026-12-23:** `IndexedDb::save_to_path`/
   `load_from_path` persist origins, stores, options and records atomically and
   refuse malformed files; `Page::save_indexeddb`/`load_indexeddb` expose it.
   **A5 public-suffix cookie protection landed 2026-12-23:** `is_public_suffix`
   rejects single-label TLDs and common multi-label public suffixes as cookie
   `Domain` attributes (`co.uk`, `github.io`, ...).
   **A5 cookie name prefixes landed 2026-12-23:** `__Secure-` cookies require
   `Secure`, and `__Host-` cookies require `Secure`, `Path=/` and no `Domain`
   attribute.
   **A5 cookie Expires and SameSite=None landed 2026-12-23:** `Expires`
   dates parse to a unix expiry (when no `Max-Age`) and `SameSite=None`
   requires `Secure`.
   **A5 download history persistence landed 2026-12-23:**
   `DownloadManager::save_to_path`/`load_from_path` persist download history
   atomically and refuse malformed files; `Page::save_downloads`/`load_downloads`
   expose it.
   **A5 asynchronous IndexedDB API landed 2026-12-23:** `INDEXEDDB_SHIM_JS`
   installs `globalThis.indexedDB` (open/deleteDatabase/databases,
   createObjectStore/transaction, request callbacks and transaction oncomplete)
   with open-database/create-store/databases/stores host functions; JSON values
   round-trip in the async layer.
   **A4.12 IndexedDB storage-policy gate landed 2026-12-30 (job 00000887):**
   `indexeddb::IndexedDbPolicy` mirrors the house storage policy
   (`allow_local` as `allow_persistent`, `allowed_origins`);
   `Page::apply_policy` maps `StoragePolicy` onto it and `IndexedDb` refuses a
   denied origin or an ephemeral/strict profile with `IndexedDbError::NotAllowed`
   on every origin-taking call (including transaction begin/commit). The
   asynchronous shim reports the refusal as a `SecurityError` request error
   (`onerror`), so a storage-refused origin keeps the policy refusal.
   **A4.2 microtasks and rejection reporting landed 2026-12-23:**
   `TIMER_SHIM_JS` adds `queueMicrotask`; `src/rejections.rs` adds
   `RejectionLog`/`Rejection` (dedupe, counts, caps), `__jawn_promise_reject`
   and `Page.rejections`/`install_rejection_host_functions`/`take_rejections`.
   Automatic VM rejection tracking remains.
   **A4 performance.now and timeOrigin landed 2026-12-23:** the timer shim adds
   `performance.now()` (monotonic elapsed ms) and `performance.timeOrigin`.
   **A3 CSS media queries landed 2026-12-23:** `@media` rules parse into
   `MediaQuery` guards (`min-width`/`max-width`/`width`, media types, `not`,
   lists) and `StyleSheet::for_viewport` selects them for the layout viewport.
   **A5 WebAuthn core landed 2026-12-23:** `src/webauthn.rs` stores origin-
   scoped credentials after secure-context, effective-domain rp_id and
   base64url challenge checks and increments a signature counter on assertions.
   **A5 WebAuthn navigator.credentials shim landed 2026-12-23:**
   `NAVIGATOR_CREDENTIALS_SHIM_JS` installs `navigator.credentials.create/get`,
   `PublicKeyCredential` and the response shape over `jawnosWebAuthn`.
   **A6 site isolation and permission broker landed 2026-12-23:** `src/process.rs`
   adds site/profile isolation, sandbox profiles and bounded crash restarts;
   `src/permissions.rs` adds the permission policy presets and per-origin
   decision broker. OS process spawn/IPC and platform dialogs remain.
   **A7 media element core landed 2026-12-23:** `src/media.rs` models audio/
   video playback state and events with `MediaHub` host functions
   (`jawnosMedia`).
   **A7 WebAudio graph core landed 2026-12-23:** `src/audio.rs` adds a mono
   oscillator/gain/destination graph with `render` and host functions
   (`jawnosWebAudio`).
   **A7 JS canvas shim landed 2026-12-23:** `CanvasHub` exposes the 2D canvas
   through `__jawn_canvas_*` host functions and the `jawnosCanvas` shim with
   `Page::canvases`.
   **A5 async Cache Storage API shim landed 2026-12-24:**
   `JAWNOS_CACHES_SHIM_JS` installs `globalThis.caches` (Promise-returning
   `open`/`match`/`has`/`delete`/`keys` and async `Cache`
   `put`/`match`/`matchAll`/`keys`/`delete`/`clear`) over the existing
   `__jawn_caches_*` host functions alongside the synchronous `jawnosCaches`
   helper.
   **A7 jawn-video/jawn-audio JS shims and device sink landed 2026-12-24:**
   `JAWNOS_MEDIA_SHIM_JS` adds `jawnosVideo.create()`/`jawnosAudio.create()`
   over the media element shim, and `MediaHub::present_to_sink`/
   `present_playing` hand `SinkFrame`s to the `MediaSink` device seam
   (`RecordingSink` fake and `__jawn_media_present` host function).
   **A7 canvas scene presentation landed 2026-12-24:** `Canvas::image_data`,
   `Canvas::scene_node` and `CanvasHub::present` paint a canvas's RGBA pixels
   as a `jawn-ui` `Paint::Image` node scaled into its bounds.
   **A4.2 unhandled-rejection console landed 2026-12-24:** `RejectionLog::console_lines`
   and `Page::rejection_console_lines` format pending rejections; the shim
   dispatches `unhandledrejection` to `onunhandledrejection` and window
   listeners (`preventDefault()` suppresses reporting) and prints the first
   occurrence through `console.error`.
   **A7 RTC and capture core landed 2026-12-24:** `src/rtc.rs` models
   `RTCPeerConnection` signalling/ICE/connection state, SDP, ICE candidates
   and data channels plus a host-granted capture seam (`getUserMedia`/
   `getDisplayMedia` fake tracks) behind `__jawn_rtc_*` host functions and
   `JAWNOS_RTC_SHIM_JS`; `Page` owns `rtc` with `install_rtc_host_functions`.
   **A4.2 History API landed 2026-12-24:** `src/history.rs` adds the session
   history stack (same-origin push/replace, relative resolution, forward
   truncation, cap, back/forward/go) and `JAWNOS_HISTORY_SHIM_JS` installs
   `history` and `popstate`.
   **A5 Clipboard API landed 2026-12-24:** `src/clipboard.rs` adds a text
   clipboard with host-granted read/write permissions and
   `JAWNOS_CLIPBOARD_SHIM_JS` (`navigator.clipboard.readText`/`writeText`).
   **A4.1 URL and URLSearchParams landed 2026-12-24:** `src/url_api.rs` adds
   URL parsing/resolution and `UrlSearchParams` with `JAWNOS_URL_SHIM_JS`
   installing the `URL`/`URLSearchParams` globals.
   **A7 WebAudio stereo and device sink landed 2026-12-24:** `AudioContext`
   adds stereo rendering, `AudioSink`/`RecordingAudioSink` and
   `render_to_sink`/`present` with `__jawn_audio_*` stereo/sink host
   functions.
   **A7 Canvas 2D curves, arc and state stack landed 2026-12-24:** `Canvas2D`
   adds quadratic/cubic curves, `arc`, `rect` and `save`/`restore`.
2. **Next own slices.** House UI protocol screens for the Manager's own apps
   (**started 2026-12-23:** the generic Manager `UiState` stream route and line
   transport landed with Clock as the first protocol screen, the
   widget/role set (input/IME, list/scroll, image, focus) plus the Widgets demo
   screen and Wayland screen example landed, the per-window solo/coordinator switch landed
   (ScreenMode/WindowProfile, page-window app_id binding, unified runner), and
   Music, Weather and Store are ported to protocol screens;
   Activity is ported to a protocol screen (`UiActivity.pm`) and Notes is
   ported to a protocol screen (`UiNotes.pm`); Engine, Power, Vacation, Climate
   and Network are ported to protocol screens (`UiEngines.pm`, `UiPower.pm`,
   `UiVacation.pm`, `UiClimate.pm`, `UiNetwork.pm`); Packages, Clothesline,
   Notifications, People and Tasks are ported to protocol screens
   (`UiPackages.pm`, `UiClothesline.pm`, `UiNotifications.pm`, `UiPeople.pm`,
   `UiTasks.pm`); Stage, Help, Games, Phone and Search are ported to protocol
   screens (`UiStage.pm`, `UiHelp.pm`, `UiGames.pm`, `UiPhone.pm`,
   `UiSearch.pm`); Office, Display, Sound, Email and Camera are ported to
   protocol screens (`UiOffice.pm`, `UiDisplay.pm`, `UiSound.pm`,
   `UiEmail.pm`, `UiCamera.pm`); Health, Reminders, Embedded, Crypto and Process Monitor are ported to protocol screens (`UiHealth.pm`, `UiReminders.pm`, `UiEmbedded.pm`, `UiCrypto.pm`, `UiProcesses.pm`); Market, Warehouse, Accounting, Cards and Scan are ported to protocol screens (`UiMarket.pm`, `UiWarehouse.pm`, `UiBudget.pm`, `UiCards.pm`, `UiScan.pm`); Travel, Inventory, Folders, Chat and Measures are ported to protocol screens (`UiTravel.pm`, `UiInventory.pm`, `UiFolders.pm`, `UiChat.pm`, `UiMeasures.pm`); Appointments, Remote, Security, Studio and Synth are ported to protocol screens (`UiAppointments.pm`, `UiRemote.pm`, `UiSecurity.pm`, `UiStudio.pm`, `UiSynth.pm`); Evaluation headlines, Evaluation reports, Handbook journal, Appointment activity and Tracked apps are ported to protocol screens (`UiEvalHeadlines.pm`, `UiEvalReports.pm`, `UiHandbookJournal.pm`, `UiApptRollup.pm`, `UiApptNames.pm`); Mailbox messages, People relationships, People duplicates, Appointment stats and Video sources are ported to protocol screens (`UiMailbox.pm`, `UiPeopleRels.pm`, `UiPeopleDupes.pm`, `UiApptStats.pm`, `UiVideo.pm`); Intelligence is ported to a protocol screen (`UiIntelligence.pm`, over `intelligence_summary`, `t/2197-jawn-web-ui-a10-screens3.t`); Folders can open a child folder, Inventory cycles an app's measures and Travel selects a trip window with route detail; see
   `docs/compositor-backed-engine.md` slice 4);
   finishing `jawnjs`; the remaining A4 items
   (layout-visible APIs, per-machine measurements); CSS
   breadth,
   form control layout/focus/IME (range/color/progress/meter/textarea painting
   and contenteditable editing landed 2026-12-24; the phone soft-keyboard IME
   run recorded 2026-12-25);
   native certificate pin transport checks (the pin set and TLS check landed
   2026-12-24); native RTC/capture transport; Android host and
   bridges.
3. **Reference oracle builds.** Keep a Servo/WPE WebKit/WebKitGTK/Qt WebEngine/
   WebView build to compare matrix rows and as fallback; record commit, build
   time, OS packages and binary size.
4. **Load the real Manager.** Open the ticket URL, confirm cookie/redirect/live
   WebSocket and console errors; measure startup, idle/active CPU/PSS and frame
   pacing with `scripts/webui_audit.pl` when the probe can reach an A view.
5. **Compatibility harness.** One test page per matrix row: canvas 2D/WebGL,
   RTCPeerConnection/data channel, getUserMedia/getDisplayMedia, MSE/WebAudio,
   WebSocket/fetch, service worker/IndexedDB/localStorage, WebAuthn,
   file picker/download, clipboard/fullscreen, contenteditable/IME, Workers and
   WebAssembly. Mark PASS / FAIL / SHIM-NEEDED per engine and build.
6. **Android.** Cross-compile for the app's ABI/NDK (app uses NDK r30), render
   into `SurfaceView`/`ANativeWindow`, wire the existing Java JNI bridges, run
   touch/IME/lifecycle.
7. **Measure and decide.** Compare `jawn-web` against Qt WebEngine, WebKitGTK,
   WebView and the reference engines at the 3-month gate; keep the legacy
   fallback until the matrix is green.

**Gate criteria:** the real Manager loads and logs in through `jawn-web` or a
documented reference fallback; the house bridge works; the non-negotiable matrix
rows pass (or have a concrete shim plan using `jawn-video`/`jawn-audio`);
Android is viable; idle CPU/PSS are at or below today's figures or have a
credible path; the security/process model is designed before untrusted content.

**License and contribution policy:** `jawn-web` is JawnOS's own code. When a
reference engine (Servo, WPE WebKit, etc.) is used as a library, oracle or fork,
its licence and policy still apply: Servo is MPL-2.0 with a no-AI upstream
policy that forbids AI-generated code, prose, issues and PRs; keep any upstream
patch human-authored and human-verified.

## 4. Open questions and next measurements

- Phone background/active and battery cost (TO MEASURE) — foreground idle is
  measured above; the next sample should cover background/home and active use.
- Office vendor code only: confirm whether it stays on a legacy content view or
  moves to an OS-level app like DOS; the DOS, WebAssembly, WebGL and Workers
  rows are settled (DOS leaves the web UI, locked 2026-12-23).
- Multimedia is settled (**locked 2026-12-23**): `jawn-video`/`jawn-audio`
  handle RTC/capture/MSE/WebAudio/media behind the seam with JS shims; the
  compatibility harness measures the shims, not a browser media stack.
- JS runtime (`jawnjs` own Rust runtime; the embedded V8/SpiderMonkey VM was
  removed 2026-12-25), DOM path, engine-owned platform work, multiprocess
  security, Rust text stack, Android JNI reuse, legacy engines
  (Qt/WebKit/WebView), accessibility and the engine-seam entry are settled in
  `docs/compositor-backed-engine.md` §3 (locked 2026-12-23).
- jQuery as a first-class `jawnjs` surface is **proposed** (2026-12-24, A4.8 in
  `docs/compositor-backed-engine.md`): `$`/`jQuery` built in with no page fetch,
  either a pinned vendored 3.6.1 or a native compatible subset, after the ES5
  and DOM/event/XHR gaps close; the house protocol still owns the Manager's own
  screens.
- Android NDK/JNI build: cross-compile the engine and call the existing Java
  bridge classes first; do not assume a documented NDK version matches the app.
- The runtime matrix harness (one page per row) and the phone measurement
  runbook belong in the same slice; `scripts/webui_api_inventory.pl` is the
  static half.

## 5. A4 tail slices landed 2026-12-24

The remaining A4 tail work landed in the `jawn-web-a4-tail` worktree (claim
00000063), in parallel with the A4.0–A4.4 runtime/lifecycle/event-loop/
bindings/policy slices:

- **A4.5 hardening:** `engine/crates/jawn-web-core/src/hardening.rs` adds the shared
  host-boundary validators (`HostArguments`, `BoundaryError`,
  `validate_host_name`/`validate_host_string`), the re-entrancy guard and the
  frozen-global integrity script; `engine/crates/jawn-web/tests/a4_hardening.rs`
  is the external fuzz/soak plus boundary integration test. Unit and
  integration test names are listed in `docs/compositor-backed-engine.md` §8.
  The independent browser-feature leaves (WebAudio, media, WebRTC, clipboard,
  IndexedDB) live in `engine/crates/jawn-web-leaf`, re-exported at the
  `jawn-web` crate root after the crate split. The timer/animation-frame queue
  and the WebGL core shim live in `engine/crates/jawn-web-shims`, the permission
  queue, route bridge and backend selection in `engine/crates/jawn-web-host`,
  and the accessibility tree and AT-SPI bridge in `engine/crates/jawn-web-a11y`,
  likewise re-exported at the `jawn-web` crate root.
- **A4.6 `jawnjs`:** new dependency-free `engine/crates/jawnjs` crate with the
  lexer/AST/parser/interpreter, host ABI, Promise microtasks, instruction
  budgets and the shared conformance corpus (`cargo test -p jawnjs`, 7 tests).
  It is not yet wired into `jawn-web`; the adapter and measurements are the
  A4.6/A4.7 gate.
- **A4.7 harness:** `scripts/jawn_web_harness.pl` reports the A4 matrix
  (`--list`/`--json`/`--run`); `t/2117-jawn-web-a4-tail.t` pins the slice.

Remaining A4 exit items: the `jawn-web` `JsRuntime` adapter for `jawnjs`,
backend selection/capability reporting through the host binaries and
`engine.py`, the real first-party/trusted vs untrusted page check, per-machine
startup/idle/RSS measurements, and the leftover A4.1–A4.3 items (module
loader and inline-handler execution follow-ups, and layout-visible
`getBoundingClientRect`/`getComputedStyle`).

**A4.7 wiring landed 2026-12-24:** `jawn-web` now selects and reports its JS
backend. `src/backend.rs` provides `select_runtime`, `available_runtime_names`,
`runtime_capabilities_json` and honest `jawnjs`/`v8`/`none`
degradation; `src/jawnjs_backend.rs` implements the `JsRuntime` seam for the
own runtime behind the `jawnjs` Cargo feature; the `jawn-web` host binary takes
`--runtime` and `--capabilities`; and `desktop/jawnos_desktop/engine.py` adds
the pure `js_runtime_status`/`jawn_web_capabilities` seam, tested by
`desktop/tests/test_jawn_web_runtime.py`. `t/2118-jawn-web-a47-wiring.t` and
`engine/crates/jawn-web/tests/a47_jawnjs_wiring.rs` pin the adapter, selection,
degradation and conformance. The real first-party/trusted vs untrusted page
pump through the Wayland host and per-machine CPU/PSS measurements remain the
`jawnjs` is opt-in (`--features jawnjs`), not yet the default.

**jawn-oracle probe landed 2026-12-24:**
`engine/crates/jawn-web/examples/oracle_probe.rs` renders an HTML page (or reads
a protocol `UiState` line) and prints the same report shape the QA UI probes
use (`title`, `url`, `hasMenu`, `buttons`, `unlabeled`, `inputs`,
`unlabeledInputs`, `imgsNoAlt`, `smallTargets`, `overflow`, `nodes`), plus the
laid-out boxes, the accessibility role/name summary and an optional PPM frame.
`qa/lib/Oracle.pm` is the shared judge over that report; `qa/run.pl` l3 uses it
for the Chromium and Qt WebEngine reports. The cross-engine parity corpus and
per-page baselines remain the next oracle step. Tests: `t/2154-jawn-oracle.t`
and `t/64-qa-layers.t`.

**jawn-oracle charm facts landed 2026-12-25:** the Chromium and Qt WebEngine
probes emit optional `help` and `palette` facts and `Oracle::judge` adds the
warn-level `copy_help_bloat` and `visual_flat_palette` findings with
remediation and evidence; missing facts are no finding, and
`qa/ui/oracle_parity.pl --fixture charm` checks them on the fact-emitting
engines. Tests: `t/2154-jawn-oracle.t` and `t/2156-jawn-oracle-parity.t`.

## 6. A4.1 script watchdog landed 2026-12-24

`engine/crates/jawn-web-core/src/watchdog.rs` adds `ScriptWatchdog`,
`WatchdogBudget`, `WatchdogLimits` and `WatchdogStop`; `ScriptPolicy` carries
`max_script_steps`/`max_script_time_ms`/`max_turn_time_ms`; the
`JsRuntime::set_watchdog` seam hook passes the per-script budget to the
backend; `scripts.rs` reports a killed script under the `watchdog` phase,
clears the budget and continues, and skips remaining scripts when the turn
budget is spent; the `jawnjs` adapter forwards the step cap and wall-clock
budget to the interpreter.
`eval`/`call_global`/`drain_jobs` via `JS_AddInterruptCallback`, and the
`jawnjs` adapter forwards the step cap to the interpreter budget. Tests: the
crate's `watchdog`/`scripts` unit tests, `tests/a4_watchdog.rs` and
`t/2105-jawn-web-engine.t`.

**A4.7 host pump landed 2026-12-24:** the `jawn-web` Wayland/PPM host runs page
scripts behind `--runtime` under `PagePolicy`: untrusted house policy by
default, `--first-party` for the trusted Manager surface, `--route-bridge`
(first-party only) for the typed route bridge. The event loop pumps timers,
XHR/WebSocket and microtasks with an idle sleep to `next_wakeup_ms` and
damage redraw; `host_page_policy` is the tested trust mapping and
`t/2119-jawn-web-host-pump.t` pins the bin flags and library entry points.
The real first-party/untrusted page login and per-machine `webui_audit.pl`
measurement remain the manual A4.7/A4.5 box step.

## 7. A4.1/A4.3 dynamic first-party scripts and stylesheets landed 2026-12-24

`engine/crates/jawn-web-host/src/dynamic_assets.rs` adds `DynamicAssetState`,
`DynamicAssetReport`, `AssetFailure`, `MAX_DYNAMIC_PASSES` and
`MAX_DYNAMIC_STYLE_BYTES`. `Page::pump_dynamic_assets` (also run by
`Page::run_page` and `Page::pump_page`) scans the live DOM for `<script>`,
`<link rel="stylesheet">` and `<style>` elements, fetches new/changed assets
through `Network`, and runs scripts through the script watchdog; stylesheet
links merge into `Page::refresh_styles`, so a page can add, switch or remove
its own JavaScript and CSS with no reload. `ScriptPolicy::allows_dynamic_asset`
limits dynamic assets to the page's own origin (JawnOS) or an explicitly
allowed origin, refusing outsider websites. `dom_bindings.rs` keeps a
persistent DOM slot for later-turn linking and exposes `src`/`href`/`rel`/
`text`/`async`/`defer`/`onload`/`onerror` on element wrappers. Tests: the
crate's `dynamic_assets`/`policy` tests, `tests/a4_dynamic_assets.rs` and
`t/2105-jawn-web-engine.t`.

**A4.6 jawnjs house-shim built-ins landed 2026-12-24:** motivated by the table
Wayland host test (host pump, untrusted bridge refusal and error containment
verified; the jawnjs page run stopped at `Object.defineProperty`), the own
runtime adds `JSON`, `Object.defineProperty`/`create`/`keys`/
`getOwnPropertyNames`/`getOwnPropertyDescriptor`/`freeze`, accessor descriptors
with getter reads, and `Array.map`/`filter`/`forEach`/`indexOf`
(`engine/crates/jawnjs`, `t/2120-jawnjs-builtins.t`). Accessor setters and the
prototype/`new` chain remain before the complete DOM shim runs on jawnjs;
`jawnjs` is the opt-in real-page backend.

## 8. A4.4 policy caps landed 2026-12-24

`engine/crates/jawn-web-net/src/console_log.rs` adds `ConsoleLog`, `ConsoleEntry`,
`ConsoleLevel`, `PrivacyFilter` and `privacy_filter_text`: page `console.*`
and captured script failures pass through the privacy filter (default scrubs
secret key/values, bearer tokens and long tokens; the host can replace it),
dedupe with counts and obey entry/message/rate caps. `Network` gains a shared
`max_response_bytes` cap (`PagePolicy::max_response_bytes`: first-party
16 MiB, untrusted 2 MiB). `StylePolicy` and `StyleSheet::parse_limited` cap
stylesheet bytes, rules and declarations; `HOUSE_STYLESHEET` hides 1px
tracking images and sets a 12px body floor. `Page` owns `console`
(`take_console`, `set_console_privacy_filter`, policy limits applied in
`apply_policy`). Tests: the crate's `console_log`/`policy`/`css` tests,
`tests/a4_policy_caps.rs` and `t/2105-jawn-web-engine.t`.

## 9. A4.5 crash containment and measurement helpers landed 2026-12-24

`engine/crates/jawn-web-core/src/containment.rs` adds `CrashLog`, `CrashReport`,
`contain` and `contain_js`: script eval, module evaluation, timer/rAF, XHR,
WebSocket and job-drain pumps and DOM event dispatch are wrapped in
`catch_unwind`; a panic is recorded with its phase (`script`, `timer`, `raf`,
`xhr`, `websocket`, `jobs`, `dispatch`) and reported as a `crash` script
failure without unwinding through the host. `Page` owns `crashes` with
`take_crashes`/`clear_crashes` and `needs_reload()` so a host can reload the
crashed view while keeping the session alive. `src/measure.rs` adds
`sample_process()` (Linux `/proc` RSS and CPU milliseconds) and
`measure_page(page, width, height, frames)` returning `Measurement` with
`startup_ms`, `frame_ms`, `active_ms`, `frames`, `cpu_ms`, `rss_kb` and a JSON
record for the box/laptop/phone runs. Tests: the crate's `containment`/
`measure` unit tests, `tests/a4_containment.rs` and
`t/2105-jawn-web-engine.t`.

**A4.6 jawnjs prototype/new chain and accessor setters landed 2026-12-24:** member
writes invoke accessor setters, `Object.create`/`new F()` link the prototype
chain, functions get a lazy default `prototype`, and method calls resolve through
it (`engine/crates/jawnjs`, `t/2121-jawnjs-proto.t`). The remaining blocker to the
complete DOM shim on jawnjs is lexer support for the regex/template literals the
shims contain; `jawnjs` is the opt-in real-page backend.

## 10. A4.3 layout-visible API landed 2026-12-24

`engine/crates/jawn-web-dom/src/layout.rs` adds `BoxRecorder` and
`layout_element_boxes` (the border box placed for each element, keyed by its
element-index path, covering block, flex/grid, positioned/floated and
inline-block boxes with relative-offset scoping). `engine/crates/jawn-web-dom/src/layout_api.rs`
maps live DOM nodes to those paths and answers `getBoundingClientRect()`,
`getClientRects()`, `clientWidth`/`clientHeight`, `window.innerWidth`/
`innerHeight` and `getComputedStyle()` (the house CSS subset, viewport media
filter and user stylesheet). `Page` tracks the viewport
(`set_viewport`/`viewport`, updated by `scene`/`frame`/`height`) and shares a
stylesheet snapshot refreshed with the cascade; `dom_bindings.rs` registers the
`__jawn_dom_bounding_rect`/`__jawn_dom_client_metrics`/`__jawn_dom_computed_style`/
`__jawn_dom_viewport` host functions and shim properties. Tests:
`tests/a4_layout_api.rs` and `t/2105-jawn-web-engine.t`.

## 11. A4.6 jawnjs shim-parity increments landed 2026-12-24

Five A4.6 `jawnjs` slices advance the own runtime from stopping at
`Object.defineProperty` to parsing every house shim (`cargo test -p jawnjs`, 21
tests, and the feature-gated `a47_jawnjs_wiring` shim-parse test):

- **Template literals:** lexer/parser/runtime `` `...${expr}...` `` with nested
  template and brace handling (`t/2122-jawnjs-template.t`).
- **Regex literals and RegExp:** `/pattern/flags` lexing with division
  disambiguation, dependency-free `engine/crates/jawnjs/src/regex.rs` matcher,
  `ObjKind::RegExp`, the `RegExp` constructor, `.test`/`.exec`, and
  `String.replace` (string/regexp, `$&`/`$n`, callbacks)
  (`t/2123-jawnjs-regex.t`).
- **Object-literal accessors/methods and `this`:** `get`/`set` accessors, method
  shorthand, receiver-bound `this` (`t/2124-jawnjs-accessors.t`).
- **Shim built-ins and operators:** `String`/`Number`/`Math`/`isFinite`/
  `isNaN`, `Function.prototype.call`/`apply`, `Array.prototype`,
  `Array.isArray`, Array `slice`/`splice`/`shift`/`unshift`, String
  `split`/`trim`, `arguments`, `in`/`instanceof`, bitwise/shift operators and
  `typeof` for functions (`t/2125-jawnjs-builtins.t`).
- **Map/Set:** constructors, `size`, `set`/`get`/`has`/`delete`/`clear`,
  `keys`/`values`/`entries`/`forEach` for Map and `add`/`has`/`delete`/`clear`/
  `values`/`forEach` for Set (`t/2126-jawnjs-map-set.t`).

`engine/crates/jawn-web/tests/a47_jawnjs_wiring.rs` now asserts that all 23
house shim scripts parse through `jawnjs`. `jawnjs` is the opt-in real-page backend;
real-page backend; `jawnjs` remains opt-in and the next A4.6 work is running
(rather than merely parsing) the shim set under the host pump.

## 12. A5/A4/A7 five slices landed 2026-12-24

- **A5 SameSite and third-party cookie policy landed 2026-12-24:**
  `CookiePolicy` gains `block_third_party` (`house()`/`strict()` on,
  `permissive()` off) with `with_third_party_blocking`;
  `CookieJar::cookies_for_request`/`header_for_request` enforce schemeful
  same-site `Strict`/`Lax`/`None` rules (`Lax` rides a cross-site top-level
  safe `GET`/`HEAD` navigation) and drop third-party cookies under the house
  policy. `Network::fetch` and `WebSocket` handshakes pass the page context.
  Tests: the crate's `storage`/`net`/`websocket` tests and
  `t/2128-jawn-web-five-slices.t`.
- **A4.3/A5 fetch `Headers` and request headers landed 2026-12-24:**
  `FETCH_SHIM_JS` installs `globalThis.Headers`
  (`get`/`set`/`append`/`delete`/`has`/`forEach`/`entries`/`keys`/`values`),
  a `Response`-shaped object with `statusText`/`type`/`clone`/`bodyUsed` and
  iterable headers, and applies `options.headers` through
  `__jawn_fetch_set_header` (forbidden framing/cookie/origin headers refused at
  the boundary); `__jawn_fetch_header_lines`/`__jawn_fetch_status_text` feed
  the shim while `Set-Cookie` stays hidden. Tests: crate `net` tests and
  `t/2128-jawn-web-five-slices.t`.
- **A7 Canvas 2D affine transforms landed 2026-12-24:** `Canvas2D` carries a
  `[a,b,c,d,e,f]` affine matrix with `translate`/`scale`/`rotate`/`transform`/
  `set_transform`/`reset_transform`/`current_transform`, applied to rects,
  paths, curves and arcs and saved/restored with the state stack, exposed
  through `__jawn_canvas_*` host functions and the shim (`translate`, `scale`,
  `rotate`, `transform`, `setTransform`, `resetTransform`, `getTransform`).
  Tests: crate `canvas` tests and `t/2128-jawn-web-five-slices.t`.
- **A4.1 dynamic `import()` landed 2026-12-24:** `modules.rs` lowers
  `import("literal")` to `__jawn_import("literal")`, adds the specifier to the
  graph dependencies and maps it to its resolved URL in the module prelude; a
  runtime specifier is lowered and returns a rejected promise. Tests: crate
  `modules` tests and `t/2128-jawn-web-five-slices.t`.
- **A5 certificate pins landed 2026-12-24:** `src/pins.rs` adds dependency-free
  SHA-256, `CertificatePin` (DER certificate or SPKI base64/hex),
  `CertificatePins` (exact hosts plus `*.example.com` wildcards, pin-file
  loader/writer) and `PinError`; `TrustPolicy` holds the pin set
  (`add_certificate_pin`/`set_certificate_pins`/`load_certificate_pins`/
  `verify_certificate`), and the `native-tls` `NativeTlsTransport::with_pins` /
  `Network::with_native_tls_pins` verify the peer certificate after the chain
  check. A custom root store landed 2026-12-24 below. Tests: crate `pins`/`trust` tests and
  `t/2128-jawn-web-five-slices.t`.
## 13. A4.7/A4.5 exit checks landed 2026-12-24

- **Per-backend harness rows:** `scripts/jawn_web_harness.pl` lists the A4
  matrix rows with a status per backend (`jawnjs`/`none`) and
  machine (`--machine`); `--run` executes the jawnjs conformance suite, the
  all-shim parse test and the real-page test and reports PASS/FAIL while
  SHIM-NEEDED rows stay recorded decisions.
- **Real-page check:** `engine/crates/jawn-web/tests/a47_real_page.rs` runs a
  first-party Manager page (DOM write, trusted `jawnos.route` bridge, idle
  `next_wakeup_ms`) and an untrusted page (bridge install refused, route call
  contained as a script failure, DOM write applied, renders, no host crash)
  on `jawnjs`.
- **Per-machine measurement:** `examples/measure_page.rs` and
  `scripts/jawn_web_measure.pl` record the `Measurement` JSON locally or on a
  peer. Box `dev` (debug, 480x160, 30 frames): `jawnjs` startup 4.3-6.8 ms,
  frame 4.8-5.1 ms, active 143-153 ms, CPU 140-150 ms, RSS 8.7 MB; `none`
  startup 4.8 ms, frame 5.07 ms, CPU 140 ms, RSS 5.3 MB. Laptop and phone
  runs (same command through `--peer`).

## 14. A3 CSS/layout slices landed 2026-12-24

**A3 grid track spans and explicit placement landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/style.rs` parses `grid-column`/`grid-row`
shorthands and their `-start`/`-end` longhands (1-based lines, negative lines,
`span N` and `auto`) into `GridItemPlacement`; `src/layout.rs`
(`place_grid_items`) places items from explicit lines and spans, auto-places
the rest row-major around occupied cells, sizes `auto` columns from items
spanning them and grows implicit rows for row spans. Tests: the crate's
`parses_grid_item_placement_and_spans`,
`grid_item_spans_and_explicit_placement`,
`grid_auto_span_and_row_span_expand_tracks` and `t/2105-jawn-web-engine.t`.

**A3 flex and grid align-self and order landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/style.rs` parses `align-self` (`auto`/`stretch`/
start/end/center) and `order` (clamped integer; neither inherited);
`src/layout.rs` sorts flex and grid items by `order` (stable) and resolves each
item's cross-axis alignment from `align-self` over `align-items` in flex rows,
flex columns and grid cells. Tests: the crate's
`parses_align_self_and_order_without_inheriting`,
`flex_order_and_align_self_override_container_alignment`,
`grid_order_and_align_self_override_container_alignment` and
`t/2105-jawn-web-engine.t`.

**A3 text-align justify landed 2026-12-24:** `jawn-ui` `TextAlign` adds
`Justify`; `engine/crates/jawn-web-dom/src/style.rs` parses `text-align: justify`,
`src/layout_api.rs` reports it and `src/layout.rs` distributes a wrapped line's
free space across its collapsed spaces, leaving the final line left-aligned.
Tests: `jawn-ui`'s `alignment_offsets_each_line_inside_bounds`, the crate's
`parses_text_align_justify`,
`text_align_justify_spreads_words_on_wrapped_lines` and
`t/2105-jawn-web-engine.t`.

**A3 word-break and overflow-wrap landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/style.rs` parses `word-break` and
`overflow-wrap`/`word-wrap` into the inherited `WordBreak` mode;
`src/layout.rs` (`emit_broken_word`) hard-breaks overflowing `break-all` words
and overlong `break-word` words while normal words wrap whole. Tests: the
crate's `parses_word_break_and_overflow_wrap_and_inherits`,
`word_break_break_all_wraps_inside_words`,
`overflow_wrap_break_word_breaks_only_overlong_words` and
`t/2105-jawn-web-engine.t`.

**A3 visibility hidden landed 2026-12-24:** `engine/crates/jawn-web-dom/src/style.rs`
parses `visibility` (`visible`/`hidden`/`collapse`, inherited) and
`src/layout.rs` keeps hidden boxes and text in layout while skipping their
painting; a descendant with `visibility: visible` paints normally. Tests: the
crate's `parses_visibility_and_inherits_with_override`,
`visibility_hidden_keeps_layout_space_but_paints_nothing`,
`visibility_hidden_child_can_override_to_visible` and
`t/2105-jawn-web-engine.t`.

**A3 `!important` cascade landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/css.rs` keeps `Declaration.important` when a value
ends with `!important`; `src/style.rs` applies author and inline normal
declarations before every `!important` one, with inline `!important` last.
Tests: the crate's `parses_inline_declarations_and_important`,
`important_rule_beats_higher_specificity_and_inline_normal`,
`inline_important_beats_author_important` and
`t/2131-jawn-web-a3-five-slices.t`.

**A3 outline landed 2026-12-24:** `engine/crates/jawn-web-dom/src/style.rs` parses
`outline`, `outline-width`, `outline-style`, `outline-color` and
`outline-offset` (medium 2px default); `src/layout.rs` paints the outline
around the border box at its offset. Tests: the crate's
`parses_outline_shorthand_and_longhands`,
`outline_paints_outside_the_border_box_at_its_offset` and
`t/2131-jawn-web-a3-five-slices.t`.

**A3 aspect-ratio landed 2026-12-24:** `engine/crates/jawn-web-dom/src/style.rs`
parses `aspect-ratio` (`auto`, a positive number or `w / h`); `src/layout.rs`
derives an auto height from the used width (the border box under
`border-box`). Tests: the crate's `parses_aspect_ratio_and_auto`,
`aspect_ratio_derives_height_from_width` and
`t/2131-jawn-web-a3-five-slices.t`.

**A3 grid justify-items and justify-self landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/style.rs` parses `justify-items`, `justify-self`
and the `place-items`/`place-self` shorthands; `src/layout.rs` aligns grid
items horizontally inside their cell (`stretch` fills, `start`/`center`/`end`
offset, `justify-self` overrides the container). Tests: the crate's
`parses_justify_items_self_and_place_shorthands`,
`grid_justify_items_and_justify_self_align_items_horizontally` and
`t/2131-jawn-web-a3-five-slices.t`.

**A3 relative font-size landed 2026-12-24:** `engine/crates/jawn-web-dom/src/style.rs`
resolves `font-size` `em`/`rem`, a percentage of the parent scale,
`larger`/`smaller`, the named sizes and `inherit`; pixels still divide by the
7px glyph height. Tests: the crate's
`font_size_relative_units_keywords_and_inherit` and
`t/2131-jawn-web-a3-five-slices.t`.

**A3 text-overflow ellipsis landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/style.rs` adds `TextOverflow` (`clip`/`ellipsis`);
`src/layout.rs` trims an overflowing line to a trailing `…` when the block
clips horizontally, keeping the truncated runs' style, and leaves `clip` (or
an unclipped block) with the full text. Tests: the crate's
`parses_text_overflow`,
`text_overflow_ellipsis_truncates_the_line_and_clip_keeps_it` and
`t/2132-jawn-web-a3-five-slices-2.t`.

**A3 per-corner border-radius landed 2026-12-24:**
`engine/crates/jawn-ui/src/shape.rs` (`rounded_rect_corners`) and
`src/scene.rs` (`Node::rounded_corners`) paint per-corner radii;
`engine/crates/jawn-web-dom/src/style.rs` stores `border_radius` as
`[top-left, top-right, bottom-right, bottom-left]`, parses the 1–4 value
shorthand and the four longhands; `src/layout.rs` paints border and background
with each corner's inner radius reduced by its adjacent border. Tests:
`jawn-ui`'s `rounded_rect_corners_round_each_corner_independently`, the crate's
`parses_border_radius`, `per_corner_border_radius_rounds_each_corner` and
`t/2132-jawn-web-a3-five-slices-2.t`.

**A3 separate overflow-x/overflow-y landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/style.rs` splits `overflow` into
`overflow_x`/`overflow_y` (the shorthand sets both, the longhands set one);
`src/layout.rs` clips per axis, keeps a declared height when the y axis clips,
paints a vertical scrollbar only for y and a horizontal scrollbar for x
(`scroll` always, `auto` when children overflow); `src/layout_api.rs` reports
the pair in `getComputedStyle`. Tests: the crate's `parses_overflow`,
`overflow_axes_clip_and_scroll_independently` and
`t/2132-jawn-web-a3-five-slices-2.t`.

**A3 scroll offsets and scroll metrics landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/dom.rs` stores per-element `(scrollLeft, scrollTop)`
(`scroll_offset`/`set_scroll_offset`, invalidating layout) and `to_document`
bakes it into the snapshot `Element`; `src/layout.rs` shifts a scroll
container's clipped children by the offset clamped to the scrollable extent,
shifts recorded child boxes with them, and records
`scrollWidth`/`scrollHeight` on `ElementBox`; `src/layout_api.rs` adds
`scroll_metrics_json` and `clamped_scroll`; the DOM shim adds `scrollLeft`,
`scrollTop`, `scrollWidth`, `scrollHeight`, `scrollTo` and `scrollBy`. Tests:
the crate's `scroll_offset_shifts_clipped_children_and_clamps`,
`scroll_offset_is_stored_and_baked_into_layout_snapshots`,
`scroll_metrics_and_clamping_follow_layout`,
`bounding_rect_follows_scroll_offset_and_overflow_names_clip`,
`scroll_host_functions_update_and_clamp_the_dom` and
`t/2133-jawn-web-a3-scroll.t`.

**A3 `overflow: clip` and two-value shorthand landed 2026-12-24:**
`engine/crates/jawn-web-dom/src/style.rs` adds `Overflow::Clip` (clips without
becoming a scroll container) distinct from `Hidden` (a scroll container with
no scrollbar) and parses `overflow: <x> <y>`; `src/layout.rs` clips `Clip`
axes, ignores scroll offsets there, still scrolls `Hidden` programmatically,
and `src/layout_api.rs` reports `clip`. Tests: the crate's `parses_overflow`,
`overflow_clip_clips_without_scrolling_and_hidden_scrolls` and
`t/2133-jawn-web-a3-scroll.t`.

## 15. A4/A5/A6 next five slices landed 2026-12-24

- **A4.3 DOM event fields cross the JS bridge landed 2026-12-24:** the DOM
  shim's `Event` carries `key`, modifier booleans, `inputType`/`data`, pointer
  coordinates/button/buttons, wheel deltas, `pointerId`/`pointerType`/
  `isPrimary`, `relatedTarget` and `submitter`; `dispatch_event_to_js` appends
  those fields to `__jawn_dom_dispatch_js` and
  `__jawn_dom_dispatch_native` parses them back into the Rust `Event`. Tests:
  crate `dom_bindings`/`lib` tests and `t/2129-jawn-web-five-slices-2.t`.
- **A5 CSP script nonces and SHA-256 hashes landed 2026-12-24:**
  `ContentSecurityPolicy::allows_inline_script_with(nonce, code)` accepts
  `'unsafe-inline'`, a matching `'nonce-...'` source or the body's
  `'sha256-...'` hash across every policy; `ScriptSpec` carries the element
  `nonce`, inline scripts are checked per element and external scripts honour
  `script-src` before fetching. Report-only policies remain. Tests: crate
  `csp`/`scripts` tests and `t/2129-jawn-web-five-slices-2.t`.
- **A6 content-process IPC line framing landed 2026-12-24:** `src/ipc.rs`
  defines `IpcMessage` (`hello`, `ready`, `surface`, `frame`, `input`,
  `action`, `crash`, `shutdown`, `ping`, `pong`), compact JSON-line
  `to_line`/`from_line` with escaping, a strict bounded parser
  (`MAX_IPC_LINE_BYTES`, depth cap) and typed `IpcError` values. OS process
  spawn and socket wiring remain. Tests: crate `ipc` tests and
  `t/2129-jawn-web-five-slices-2.t`.
- **A6 permission prompt queue landed 2026-12-24:** `PermissionBroker` gains
  `PermissionPrompt` records, `request_with_prompt` (deduped per origin and
  permission, `prompt_timeout_ms`), `answer_prompt` (stores allow/deny or
  refuses `Prompt`/expired/unknown ids) and `expire_prompts` (timeouts are
  denied for the request without a permanent decision). Tests: crate
  `permissions` tests and `t/2129-jawn-web-five-slices-2.t`.
- **A4.2 house clock and Date shim landed 2026-12-24:** `HouseClock` is
  host-controlled wall time (offset) or a fixed test time with clamping at
  the Unix epoch; `Page` owns one (`set_clock_fixed_ms`/`advance_clock_ms`/
  `clock_now_ms`), `__jawn_clock_now` feeds a `HouseDate` wrapper installed as
  `Date` (with `Date.now`/`parse`/`UTC` and the native prototype), and
  `performance.timeOrigin` uses the house clock. Tests: crate `timers`/`lib`
  tests and `t/2129-jawn-web-five-slices-2.t`.

## 16. A6 next five slices landed 2026-12-24

- **A6 URL site keys and view routing landed 2026-12-24:** `SiteKey::from_url`
  builds canonical origin/profile keys from page URLs (scheme/host lowercased,
  default ports dropped; opaque/malformed URLs refused with
  `ProcessError::InvalidUrl`); `ProcessTable` gains `acquire_url`,
  `bind_view`/`bind_view_url`, `view_process`, `release_view` and `views_for`,
  and releasing a process drops its window bindings. Tests: crate `process`
  tests and `t/2130-jawn-web-a6-slices.t`.
- **A6 content-process IPC line channel landed 2026-12-24:** `IpcChannel<S>`
  frames `IpcMessage` lines over any `Read + Write` stream (Unix socket pair
  or in-memory buffer), bounds reads, maps EOF/IO to typed `IpcError` values,
  and implements `hello`/`accept_handshake` (protocol-version and
  site/profile check) plus `ping`. Tests: crate `ipc` tests and
  `t/2130-jawn-web-a6-slices.t`.
- **A6 sandbox launch specification landed 2026-12-24:** `ProcessLaunch`
  encodes `CONTENT_PROCESS_FLAG`, `--ipc-stdio`, site/profile/sandbox args,
  read/write roots and devices, builds a cleared-environment `Command`, and
  `spawn` pipes stdin/stdout for the IPC channel. Tests: crate `process` tests
  and `t/2130-jawn-web-a6-slices.t`.
- **A6 restart backoff landed 2026-12-24:** `ProcessSupervisor::with_backoff`
  adds exponential restart cooldown capped at `max_backoff_ms`;
  `mark_crashed_at` returns the next allowed restart time, `restart_due`
  checks it, `recover_at` refuses with `ProcessError::RestartCooldown` until
  due, and `last_crash_ms`/`next_restart_ms` expose the timestamps. Tests:
  crate `process` tests and `t/2130-jawn-web-a6-slices.t`.
- **A6 permission host bridge landed 2026-12-24:** `PermissionBroker` shares
  state across clones, adds non-recording `check`, and
  `install_host_functions` registers `__jawn_permission_request`/`_query` plus
  `JAWNOS_PERMISSIONS_SHIM_JS` (`navigator.permissions.query` and
  `jawnosPermissions.request`); `Page` owns a broker, default untrusted policy,
  and `apply_policy` maps trust to the house permission policy. Tests: crate
  `permissions`/`lib` tests and `t/2130-jawn-web-a6-slices.t`.

## 17. A6 second five slices landed 2026-12-24

- **A6 content-process session loop landed 2026-12-24:**
  `src/content_process.rs` adds `ContentProcessSession` (`run` performs the
  `hello`/`ready` handshake then `serve` answers `ping` with `pong`, records
  inbound messages and stops on `shutdown`, `crash` or EOF as a
  `ContentProcessOutcome`). Tests: crate `content_process` tests and
  `t/2135-jawn-web-a6-slices-2.t`.
- **A6 IPC window ownership check landed 2026-12-24:** `IpcMessage::window_id`
  names the window of surface/frame/input/action messages and
  `ProcessTable::check_ipc_sender` refuses an unrouted window
  (`ProcessError::UnroutedWindow`) or one owned by another process
  (`ProcessError::WindowOwnership`), while process-scoped messages pass. Tests:
  crate `ipc`/`process` tests and `t/2135-jawn-web-a6-slices-2.t`.
- **A6 sandbox path policy landed 2026-12-24:** `SandboxProfile` gains
  `allows_read_path`/`allows_write_path` over lexically normalized absolute
  paths (no `.`/`..` escape or non-absolute path) and `validate` enforcing a
  non-empty name, normalized roots and root/device caps. Tests: crate
  `process` tests and `t/2135-jawn-web-a6-slices-2.t`.
- **A6 crash stability and reasons landed 2026-12-24:**
  `ProcessSupervisor::mark_running_at`/`recover_at` track `running_since_ms`,
  `mark_crashed_at_with_reason` stores `last_crash_reason`, and
  `observe_running_at` resets the crash count and backoff after the
  `with_stability` window. Tests: crate `process` tests and
  `t/2135-jawn-web-a6-slices-2.t`.
- **A6 update cadence and rollback landed 2026-12-24:** `src/update.rs` adds
  `EngineVersion`, `UpdateChannel`, `UpdatePolicy` (stable/working intervals
  and rollback budget), and `UpdateCadence` with failure backoff, staging,
  activation and quarantine rollback after repeated startup crashes. Tests:
  crate `update` tests and `t/2135-jawn-web-a6-slices-2.t`.

## 18. A4 five slices landed 2026-12-24

- **A4.1 Subresource Integrity landed 2026-12-24:** `src/scripts.rs` parses
  `integrity` (`ScriptSpec.integrity`) and verifies fetched bytes through
  `verify_subresource_integrity`/`parse_integrity_metadata` with dependency-free
  SHA-256/SHA-384/SHA-512 digests (standard or base64url, multiple tokens); a
  mismatch or an attribute with no supported digest is refused under the
  `integrity` phase. Tests: crate `scripts` tests and
  `t/2132-jawn-web-a4-five-slices.t`.
- **A4.2 frame pacer landed 2026-12-24:** `src/timers.rs` adds `FramePacer`
  (default 16 ms, clamped 1–1000 ms) behind `TimerQueue`: `requestAnimationFrame`
  callbacks coalesce to one presented frame, later frames wait the interval,
  hidden/idle views have no wakeup, and `next_deadline` includes the frame
  deadline; `Page` exposes `set_frame_interval_ms`/`frame_interval_ms`/
  `presented_frames`/`next_frame_ms`. Tests: crate `timers`/`lib` tests and
  `t/2132-jawn-web-a4-five-slices.t`.
- **A4.3 engine event bridge landed 2026-12-24:** `Dom` event tracing plus
  `dom_bindings::forward_event_to_js` and `Page::forward_dom_events_to_js`
  forward engine-side focus/blur, key and click events (and their default
  beforeinput/input/change events) to JS listeners exactly once and in order;
  `focus_node`/`blur_active`/`tab_focus_next`/`tab_focus_previous`/
  `key_down_to_js`/`key_up_to_js`/`click_to_js` are the host entry points. Tests:
  crate `dom_bindings` tests and `t/2132-jawn-web-a4-five-slices.t`.
- **A4.4 DOM node cap landed 2026-12-24:** `src/html.rs` adds
  `parse_with_limit`/`count_nodes`/`truncate_document` (default 100,000); `Dom`
  carries `max_nodes` with `parse_with_limit`/`set_max_nodes` and fallible
  creation, and `set_inner_html`/`insert_adjacent_html`/`clone_node` refuse
  over-cap growth; `PagePolicy.max_dom_nodes` (200,000 first party, 20,000
  untrusted) is applied by `Page::apply_policy`. Tests: crate `html`/`dom` tests
  and `t/2132-jawn-web-a4-five-slices.t`.
- **A4.6 jawnjs shim built-ins landed 2026-12-24:** `engine/crates/jawnjs` adds
  `Object.assign`, `String.fromCharCode`, `String.prototype.substring`/
  `charCodeAt`/`lastIndexOf` and `Array.prototype.sort`; every house shim
  executes on `jawnjs` (DOM shim through `Page::run_page`) and module star
  re-export works. Tests: crate `jawnjs` tests and
  `t/2132-jawn-web-a4-five-slices.t`.
- **jawnjs ES2022-24 built-ins landed 2026-12-28 (slice 00000601):**
  `engine/crates/jawnjs` adds `Object.hasOwn` (static own-property check,
  spec `TypeError` on null/undefined, null-proto/array/string aware),
  `Array.prototype.toReversed` (non-mutating reversed copy; registered on
  `array_proto` with a `call_array_method` fast-dispatch arm) and
  `Object.groupBy` (iterable-to-object grouping through `write_member`;
  callback errors propagate and a non-function callback throws
  `TypeError`). The WebUI-called ES2019-21 methods were already covered;
  these close the newer zero-engine-hit surface (vendored React already
  calls `Object.hasOwn` in `public/js/dos/js-dos.js`). Eval assertions in
  `builtin_methods_and_instanceof_breadth_work`; tests: `cargo test -p jawnjs`
  and `t/2120-jawnjs-builtins.t` / `t/2125-jawnjs-builtins.t`.

## 19. A8 Android host five slices landed 2026-12-24

- **A8 NDK r30 cross-build landed 2026-12-24:** `engine/crates/jawn-web-android`
  builds as `libjawn_web_android.so` for `aarch64-linux-android` (API 26) with
  the app's NDK r30 (`30.0.16248370`); `scripts/build_engine.pl --android`
  stages it beside `libjawn_ui.so`. Verified ELF AArch64 Android 26 with the 16
  `jawn_web_android_*` C ABI exports. Tests: `cargo test -p jawn-web-android`
  and `t/2133-jawn-web-a8-five-slices.t`.
- **A8 SurfaceView page host landed 2026-12-24:** `src/host.rs`
  `AndroidPageHost` binds each page to a content process (`ProcessTable`/`SiteKey`),
  presents damage-driven frames through a `FrameTarget` (the `AndroidSurface`
  `ANativeWindow` adapter on device) and reloads pages onto a new site/process.
  Tests: `surface_host_presents_only_when_dirty_and_binds_the_site` and
  `t/2133-jawn-web-a8-five-slices.t`.
- **A8 touch input landed 2026-12-24:** `src/input.rs` decodes Android
  `MotionEvent` action masks, hit-tests `layout_element_boxes` paths to DOM
  nodes, dispatches touch-typed pointer events, focuses editable controls for
  the soft keyboard and clicks form controls with their default actions.
  Tests: `touch_hits_laid_out_elements_focuses_inputs_and_clicks` and
  `t/2133-jawn-web-a8-five-slices.t`.
- **A8 IME, lifecycle and background audio landed 2026-12-24:** `src/ime.rs`
  maps Android composition/text/delete/selection/keys onto DOM editing;
  `src/lifecycle.rs` suspends timers and rendering on pause and pauses media
  unless background audio is enabled (`MediaHub::pause_all_playing`). Tests:
  `ime_composes_commits_edits_and_handles_keys`,
  `lifecycle_suspends_timers_and_background_audio_keeps_audio_running` and
  `t/2133-jawn-web-a8-five-slices.t`.
- **A3/A8 phone soft-keyboard IME run recorded 2026-12-25 (job 00000231):**
  `scripts/jawn_web_measure.pl --peer phone --ime` runs the Android preload
  IME probe (`engine/crates/jawn-web-measure`, `mode: ime`) on the phone
  (SM-S721W): `AndroidPageHost` focuses an input, `ImeBridge` runs
  `BeginComposing`, `UpdateComposing("ka")` and `Commit("か")`, and the record
  reads `ok: true`, `preedit: "ka"`, `value: "か"`,
  `composing_after_commit: false` and JS event counts
  `events: "1,1,1,1,insertCompositionText"`. The run exposed one fix: the
  Android bridge called the raw DOM composition/edit methods and dispatched
  JS events without linking the DOM slot, so JS listeners saw no
  composition/input events; it now uses the `Page::*_to_js` wrappers and the
  new `Page::forward_dispatched_event_to_js` links the slot for touch/form
  clicks and input notifications. Tests:
  `ime_composition_and_input_events_reach_js_listeners`,
  `ime_composes_commits_edits_and_handles_keys`, `ime_probe_passes_on_the_host`
  and `t/2133-jawn-web-a8-five-slices.t`.
- **A8 existing JNI bridges landed 2026-12-24:** `src/bridge.rs` declares the
  existing `com/jawnos/app/Jawn*` classes and forwards validated
  `jawnos.android.call(...)` calls over a `BridgeTransport` (first-party only;
  C callback installed by `jawn_web_android_set_bridge`). Tests:
  `jni_bridge_contract_validates_and_crosses_the_js_shim` and
  `t/2133-jawn-web-a8-five-slices.t`. The app-repo JNI shim matching
  `JawnNativeUiJni.cpp` landed 2026-12-24 (build 1549 / 0.118.551, rebuilt as
  1550 / 0.118.552): `JawnWebAndroidJni.cpp`, `JawnWebEngine`,
  `JawnNativeWebActivity`, `JawnWebBridgeHost`, `JawnWebNotifyHost` and
  `JawnWebBridges`, pinned by the app repo's `scripts/t/native-web.t` and
  `JawnWebIntentTest`.
- **A8.3 on-device touch / soft-keyboard IME / lifecycle / background-audio parity recorded 2026-12-29 (job 00000322, corr web-a83):** the four host models are green on worktree `agent/a8-3-android-touch-ime-lifecycle-parity` (origin/working `f969604e9`). Verify: `perl scripts/engine_tests.pl --all --run` (engine workspace gate, 0 failures) plus the android `--tests` suites — **23 passed / 0 failed**: `a8_android_five_slices` 8 (`touch_hits_laid_out_elements_focuses_inputs_and_clicks`, `ime_composes_commits_edits_and_handles_keys`, `ime_composition_and_input_events_reach_js_listeners`, `lifecycle_suspends_timers_and_background_audio_keeps_audio_running`, surface/dirty-frame, JNI bridge, load-error/ABI), `a8_android_parity` 5 (`back_hides_keyboard_pops_history_and_measures_the_display`, notifications, permissions, file chooser/downloads, accessibility snapshot/actions), `a8_android_multiprocess` 5 (surface/input forward, resize, crash relaunch, content launch), `a8_android_content_bin` 2, lib 3. Caveat: the raw `cargo test -p jawn-web-android` `--doc` doctest step hit a pre-existing rustdoc `E0463` cdylib dependency-link error on the clean tree (no source changed in this slice); the house `engine_tests.pl` gate runs the `--tests` suites and is green, and the doctest link is outside the A8.3 parity scope. Device access this session: this box has no local `adb`; the phone is up over Termux/ssh and the Laptop adb host sees it — `remote_machine.pl ssh Laptop 'adb devices -l'` -> `R5CXA36QAZR device usb:1-2 model:SM_S721W`, SM-S721W Android 17, `mCurrentFocus` the JawnOS launcher (`JawnUiLauncher`); the phone's own ssh app-UID cannot inject input or read secure settings. Claim 00000010 was narrowed off `accessibility.rs`/the a11y FFI to Laura (A9.2, job 00000325). Per area:
  - **IME composition/commit — PASS on the phone (recorded 2026-12-25, job 00000231):** `scripts/jawn_web_measure.pl --peer phone --ime` runs the android-preload IME mode on the SM-S721W: `AndroidPageHost` focuses an input, `BeginComposing`/`UpdateComposing("ka")`/`Commit("か")`, record `ok:true`, `preedit:"ka"`, `value:"か"`, `composing_after_commit:false`, JS `compositionstart`/`compositionupdate`/`compositionend`/`input` once each (`events:"1,1,1,1,insertCompositionText"`). Re-confirmed host-side by the green run above; no new phone load was taken while A8.4/A9.2 held the device.
  - **Touch (taps/drags) — model + app wiring green; live framework check FILED GAP (job 00000797):** `src/input.rs` decodes `MotionEvent` action masks, hit-tests laid-out elements, focuses editable controls for the soft keyboard, clicks form controls and suppresses click past the drag slop; the app forwards pointer/touch + content input to the engine (`JawnNativeWebActivity`, JNI/content ABI, build 1548 / 0.118.55x). A live tap/drag against a focused text field in the pilot activity was not run this session: the one phone was shared with the A8.4 background/active power baseline (job 00000323) and the A9.2 accessibility/uiautomator pass (job 00000325), and the pilot SurfaceView exposes no accessibility nodes (A9.2), so injection needs coordinate/`logcat` scripting or new preload-runner touch/lifecycle/audio modes.
  - **HOME/back pause-resume — model + app wiring green; live framework check FILED GAP (job 00000797):** `LifecycleController`/`AndroidPageHost` Pause -> Background (no frames, no timer wakeups, media pauses unless background audio is enabled), Resume -> Foreground, Destroy no-resume, and the Back order (hide keyboard -> page `windowFullViewportBack()` -> history `popstate` -> exit) are host-tested; the activity lifecycle and Hardware Back order ship in the app (JAWNOS.md build 1548). The real HOME/back pause->resume transition on the live activity was deferred to the same coordinated device window.
  - **Background audio — model + app wiring green; live framework check FILED GAP (job 00000797):** `SetBackgroundAudio(true)` + Pause enters `BackgroundAudio` with `audio_running` and keeps `MediaHub` playback alive (no frames/wakeups); the app has `JawnAudioEngineBridge` and the `AudioManager.isMusicActive` `media_playing` idle-saver guard (build 1562 / 0.118.564). Real audio continuing through HOME/screen-off was not measured live; it intersects A8.4's background/battery baseline, so it is tracked in job 00000797 for a clean window (laptop `adb shell input`/`am`/`dumpsys media_session|audio`/`logcat`, or preload-runner lifecycle/audio modes). The follow-up carries the exact unblock and method; no engine defect was found in the host models this session.
- **Live laptop-adb update 2026-12-29 (job 00000797 / web-a83):** the working adb path is the Laptop host (`perl scripts/remote_machine.pl ssh laptop -- /usr/bin/adb ...`, uid-2000 shell; the dev box has no adb transport and the phone's own Termux/ssh `u0_a369` is `untrusted_app_34`, blocked from `input`/`am`/`dumpsys meminfo|window`). The handset is USB `R5CXA36QAZR`, SM-S721W, Android 17, app **1579 / 0.118.581**, foreground `com.jawnos.JawnUiLauncher` + `com.google.android.webview:sandboxed_process0` with an `android.webkit.WebView` served view and `mInputShown=false` (the WebView host, A8.4's target). The persistent jawn-web-android pilot host `com.jawnos.JawnNativeWebActivity` is **not in the installed stable package**: `am start -n <pkg>/com.jawnos.JawnNativeWebActivity` returns `Error type 3 ... does not exist`, `cmd package resolve-activity` returns No activity found, and focus never leaves the launcher; the 1576 / 0.118.578 native-web pilot has been replaced by the stable channel (a separate dev/flavor applicationId was not ruled out). Live tap / HOME-resume / background-audio through the jawn-web SurfaceView host therefore could not run on 2026-12-29 and stays in job 00000797, now blocked on reinstalling the native-web dev/pilot build; the ephemeral SSH preload runner (`--ime`, job 00000231) is not an input/HOME/audio injector and needs no activity. The WebView HOME/background/active/battery baseline is A8.4 (job 00000323); the jawn-web persistent-host power/background gap is filed with today's date rather than guessed. Engine-side `jawn_web_android_accessibility_json`/`_action` FFI and snapshot/action tests are green; the app-shell accessibility provider is the unlanded A9.2/app-repo consumer (job 00000325).
- **A8.3 background input-suppression harness added 2026-12-30 (job 00000941, parent 00000322; Lt. Worf):** the box-run `a8_android_five_slices` suite now includes `a83_background_activity_blocks_touch_and_ime_until_resume`. It drives touch focus/keyboard and IME composition/commit in the foreground, then checks Pause and the BackgroundAudio state: hidden/background activities return default `TouchOutcome`/`ImeOutcome`, do not mutate the focused input, and Resume restores commit and touch targeting. Verification from `engine/`: `PATH="$HOME/.cargo/bin:$PATH" cargo test --offline -p jawn-web-android --test a8_android_five_slices` -> **9 passed; 0 failed** (the new test plus the prior 8). This is a host-model regression lock, not a new on-device tap/HOME/audio run. The 2026-12-29 entry above remains the latest live evidence summary: IME composition/commit PASS on the phone via the 2026-12-25 preload runner, while live touch/drag, persistent-host HOME/back resume and background-audio continuation remain in job 00000797; the 2026-12-30 A8.1 note records the current adb/launcher transport blocker and scriptable-launch follow-up.

## 20. A6 third five slices landed 2026-12-24

- **A6 content-process argument and sandbox parsing landed 2026-12-24:**
  `src/content_process.rs` adds `ContentProcessConfig` and
  `parse_content_process_args`, turning the launch flags
  (`--content-process`, `--ipc-stdio`, `--site`, `--profile`, `--sandbox`,
  `--no-network`, `--no-route-bridge`, `--read-root`, `--write-root`,
  `--device`) into a `SiteKey` and validated `SandboxProfile`. Tests: crate
  `content_process` tests and `t/2136-jawn-web-a6-slices-3.t`.
- **A6 content-process stdio binary entry landed 2026-12-24:**
  `StdioStream` and `run_content_process_stdio` connect
  `ContentProcessSession` to stdin/stdout, and `src/bin/jawn_web.rs` handles
  `--content-process` before host mode, running the handshake/serve loop and
  exiting cleanly on shutdown (or nonzero on crash/IPC error). Tests: crate
  `content_process` tests, `cargo check --features wayland --bin jawn-web` and
  `t/2136-jawn-web-a6-slices-3.t`.
- **A6 spawned child IPC channel landed 2026-12-24:** `ChildStdio` and
  `SpawnedContentProcess::spawn` wrap a `ProcessLaunch` child's piped
  stdin/stdout in an `IpcChannel` with `accept_handshake`, `send`, `recv`,
  `shutdown`, `try_wait`, `wait` and `kill`. Tests: crate `content_process`
  tests and `t/2136-jawn-web-a6-slices-3.t`.
- **A6 process host coordinator landed 2026-12-24:** `ProcessHost` combines
  `ProcessPolicy`, `ProcessTable` and `ProcessSupervisor` for `open_view`,
  `close_view`, `route_message`, `process_crashed`, `restart_due`,
  `observe_running` and `release_process`, releasing a process whose restart
  budget is spent. Tests: crate `process` tests and
  `t/2136-jawn-web-a6-slices-3.t`.
- **A6 permission prompt pump landed 2026-12-24:** `PermissionBroker::expire_prompts`
  records a denied request for each timed-out prompt without a permanent
  decision, and `Page::expire_permission_prompts` /
  `Page::answer_permission_prompt` run expiry and answers on the house clock.
  Tests: crate `permissions`/`lib` tests and `t/2136-jawn-web-a6-slices-3.t`.

## 21. A9/A7/A5/A4 next five slices landed 2026-12-24

- **A9 accessibility keyboard focus navigation landed 2026-12-24:**
  `engine/crates/jawn-web-a11y/src/accessibility.rs` adds `focusable`/`tab_index`
  to `AccessibilityNode`, `focusable_nodes()` in tab order (positive tabindex
  first, hidden/disabled/tabindex<0 excluded), `next_focusable(current,
  forward)` wrapping, `focused_node()`, and `focus_accessibility_node`/
  `activate_accessibility_node` (default `click` action, refused for disabled
  or unreachable nodes). Tests:
  `focus_navigation_follows_tab_order_and_skips_hidden_and_disabled`,
  `accessibility_activation_clicks_controls_and_refuses_disabled` and
  `t/2134-jawn-web-five-slices-3.t`.
- **A7 audio scheduled automation landed 2026-12-24:** `audio.rs` adds
  `AutomationEvent`/`Automation` and `AudioContext::set_value_at_time`,
  `linear_ramp_to_value_at_time`, `exponential_ramp_to_value_at_time`,
  `set_target_at_time`, `cancel_scheduled_values` and `parameter_value_at`
  over oscillator frequency and gain, evaluated per sample by `render`;
  `__jawn_audio_*` host functions and the `jawnosWebAudio` shim expose them.
  Tests: `scheduled_automation_ramps_targets_and_cancels`,
  `automation_host_functions_and_shim_cross_the_seam` and
  `t/2134-jawn-web-five-slices-3.t`.
- **A5 custom root store landed 2026-12-24:** `trust.rs` adds `RootStore` and
  `RootError` (PEM `CERTIFICATE` blocks or DER, `replace_system_roots` to drop
  platform roots) and `TrustPolicy` stores them;
  `NativeTlsTransport::with_root_store`/`with_root_pem` and
  `Network::with_native_tls_root_store`/`with_native_tls_root_pem` install them
  in the native-tls connector (`disable_built_in_roots` when replacing).
  Tests: `root_store_parses_pem_blocks_and_reports_errors`,
  `trust_policy_carries_root_store_entries`, the native-tls transport test and
  `t/2134-jawn-web-five-slices-3.t`.
- **A7 canvas gradients and clipping landed 2026-12-24:** `canvas.rs` adds
  `Gradient`/`GradientKind`/`GradientStop`, `set_fill_gradient`,
  `fill_rect_paint`/`fill_polygon_paint`, a rectangular `clip()`/`clip_rect`
  region saved and restored with the state stack, and
  `__jawn_canvas_*`/`jawnosCanvas` shim support for
  `createLinearGradient`/`createRadialGradient`/`addColorStop`/`clip`. Tests:
  `canvas_gradients_paint_stops_and_radial_rings`,
  `canvas_clip_bounds_paths_and_restores`,
  `canvas_gradient_and_clip_host_functions_cross_the_seam` and
  `t/2134-jawn-web-five-slices-3.t`.
- **A4.1 module live bindings landed 2026-12-24:** `modules.rs` turns exports
  into `Object.defineProperty` getters, rewrites imported bindings to registry
  reads (`__jawn_module(spec).name`, specifiers resolved through
  `__JAWN_DEPS__`), forwards `export *` live getters and keeps strings,
  comments, member access and object keys intact, so an exporting module's
  later reassignment is visible to importers. Tests:
  `exports_are_live_getters_and_imports_read_through_the_registry`,
  `imported_bindings_keep_strings_comments_and_member_access_intact`,
  `live_bindings_reflect_mutation_under_jawnjs` (feature `jawnjs`) and
  `t/2134-jawn-web-five-slices-3.t`.

## 22. A6 fourth five slices landed 2026-12-24

- **A6 sandbox limits and isolation model landed 2026-12-24:**
  `SandboxProfile` gains `SandboxLimits` (memory/open-files/CPU/file-size
  ceilings, `content_process()` defaults 512 MiB/256/60 s/64 MiB, non-zero
  validation) and `SandboxIsolation` (user/pid/mount namespaces and
  no-new-privs); `ProcessLaunch` emits `--limit-memory`,
  `--limit-open-files`, `--limit-cpu-ms`, `--limit-file-size`,
  `--unshare-user`, `--unshare-pid`, `--unshare-mount`, `--unshare-net` and
  `--no-new-privs`. Tests: crate `process` tests and
  `t/2137-jawn-web-a6-slices-4.t`.
- **A6 content-process sandbox argument round-trip landed 2026-12-24:**
  `parse_content_process_args` parses the limit and isolation flags into the
  config's `SandboxProfile` (session round-trips it from a `ProcessLaunch`),
  and `ContentProcessConfig::enforce_sandbox` validates and applies it before
  the session; the binary calls it in content-process mode. Tests: crate
  `content_process` tests and `t/2137-jawn-web-a6-slices-4.t`.
- **A6 OS resource limit and no-new-privs enforcement landed 2026-12-24:**
  `ProcessLaunch::spawn` applies `getrlimit`/`setrlimit` (RLIMIT_AS, NOFILE,
  CPU, FSIZE) and `prctl(PR_SET_NO_NEW_PRIVS)` in the child before exec on
  Unix, and `enforce_sandbox_in_process` is the guest-side path; `libc` is a
  Unix dependency of the crate. Tests: crate `process` tests (a Linux shell
  checks `ulimit` and `NoNewPrivs`) and `t/2137-jawn-web-a6-slices-4.t`.
- **A6 guest sandbox audit landed 2026-12-24:** `src/sandbox.rs` adds
  `SandboxAudit` with `allow_read`/`allow_write`/`allow_device`/
  `allow_network`/`allow_route_bridge` checks, typed `SandboxAction`/
  `SandboxViolation` records and a bounded violation log. Tests: crate
  `sandbox` tests and `t/2137-jawn-web-a6-slices-4.t`.
- **A6 process host launch and spawn landed 2026-12-24:**
  `ProcessHost::launch_plan` builds and validates the content-process launch
  for a process, and `ProcessHost::spawn_launch` checks the site matches,
  spawns through `SpawnedContentProcess`, completes the handshake and marks
  the process running; new `SandboxEnforcement`/`LaunchFailed` errors carry
  refusals. Tests: crate `process` tests and
  `t/2137-jawn-web-a6-slices-4.t`.

## 23. A6 fifth five slices landed 2026-12-24

- **A6 cross-site navigation and process switch landed 2026-12-24:**
  `ProcessTable::navigate_view` routes a window to a new site, releases a
  former process that loses its last view (freeing a slot at the process cap
  first), and reports `ViewNavigation` (`previous`, `process`, `switched`,
  `released`); `ProcessHost::navigate_view` starts and supervises the new
  process, terminates the released one and exposes `view_process`. Tests:
  crate `process` tests and `t/2138-jawn-web-a6-slices-5.t`.
- **A6 content-process surface and input frames landed 2026-12-24:**
  `ContentProcessSession` records host `surface` configurations as
  `SurfaceInfo`, counts `input`/`action` messages, and answers surface, input
  and action messages with per-window numbered `frame` replies
  (`surfaces`/`surface`/`inputs`/`actions`/`frame_sequence` accessors). Tests:
  crate `content_process` tests and `t/2138-jawn-web-a6-slices-5.t`.
- **A6 child health polling and exit crashes landed 2026-12-24:**
  `ProcessHost::check_child` polls a `SpawnedContentProcess`, advances the
  stability window while it runs, and records an exited child as a crash with
  the exit code/signal reason and next restart time (`ChildHealth`); wait
  failures surface as `ProcessError::WaitFailed`. Tests: crate `process` tests
  and `t/2138-jawn-web-a6-slices-5.t`.
- **A6 sandbox audit host bridge landed 2026-12-24:** `SandboxBridge` shares
  one `SandboxAudit` and violation log across clones, registers
  `__jawn_sandbox_*` host functions and `JAWNOS_SANDBOX_SHIM_JS`
  (`jawnosSandbox.canRead`/`canWrite`/`canUseDevice`/`canNetwork`/
  `canRouteBridge`), and `Page` owns a bridge (default untrusted, updated by
  `apply_policy`/`set_sandbox_profile`) with `sandbox_violations` and
  `take_sandbox_violations`. Tests: crate `sandbox`/`lib` tests and
  `t/2138-jawn-web-a6-slices-5.t`.
- **A6 update manifest staging and digest checks landed 2026-12-24:**
  `UpdateManifest` parses and validates the one-line feed record (`version`,
  `channel`, 64-hex `sha256`, `artifact`, optional positive `size`),
  `to_line` round-trips it and `verify_artifact` checks the digest/size;
  `UpdateCadence::record_manifest` stages only a matching-channel, newer,
  non-quarantined manifest and exposes it through `staged_manifest`/
  `take_staged_manifest`, clearing it on `activate`, rollback and bare stages.
  Tests: crate `update` tests and `t/2138-jawn-web-a6-slices-5.t`.

## 24. A4 next five slices landed 2026-12-24

- **A4.1 module namespace re-export landed 2026-12-24:** `src/modules.rs`
  lowers `export * as ns from "m"` to a live namespace getter while bare
  `export * from` still forwards non-default exports. Tests:
  `namespace_re_export_keeps_the_namespace_object_live` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.1 `<noscript>` raw text landed 2026-12-24:** `src/html.rs` parses
  `<noscript>` as raw text while scripting is enabled so markup and scripts
  inside it stay inert. Tests:
  `noscript_is_raw_text_when_scripting_is_enabled`,
  `noscript_markup_is_inert_raw_text` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.3 pointer, touch, wheel and IME event bridge landed 2026-12-24:**
  `src/events.rs` adds `pointer_event`/`pointer_down`/`pointer_move`/
  `pointer_up`/`pointer_cancel`, `touch_start`/`move`/`end`/`cancel` and
  `wheel`; `src/dom_bindings.rs` adds the matching `Page` `*_to_js` entry
  points plus composition/insert/delete IME entry points, all forwarding
  through `forward_dom_events_to_js`. Tests:
  `engine_pointer_touch_wheel_and_ime_events_reach_js_listeners` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.4 storage eviction landed 2026-12-24:** `StoragePolicy` gains
  `evict_on_quota` and `Storage` evicts least-recently-used entries in the
  same origin/area to admit a write, refusing an item larger than the whole
  quota. Tests:
  `storage_evicts_the_least_recently_used_entry_under_the_house_policy`,
  `house_storage_evicts_least_recently_used_and_can_refuse` and
  `t/2144-jawn-web-a4-five-slices-2.t`.
- **A4.5 DOM host re-entrancy guard landed 2026-12-24:** every `dom_host!`
  registration and the direct DOM/console host functions now enter
  `hardening::with_host_boundary`, capping nested host callbacks at
  `MAX_HOST_REENTRANCY_DEPTH`. Tests:
  `dom_host_functions_refuse_reentrant_calls_past_the_depth_cap`,
  `host_boundary_refuses_deep_reentrancy_and_recovers` and
  `t/2144-jawn-web-a4-five-slices-2.t`.

## 25. A3/A4/A5/A7 next five slices landed 2026-12-24

- **A4.6 jawnjs `switch` statement landed 2026-12-24:** the lexer tokenizes
  `switch`/`case`/`default`, `ast.rs` adds `SwitchCase` and `Stmt::Switch`,
  the parser builds case/default arms with fall-through statement lists and
  `runtime.rs` evaluates the discriminant with strict equality, starts at the
  first matching case or `default`, falls through until `break`, and leaves
  state unchanged when nothing matches. Tests:
  `switch_matches_cases_falls_through_and_runs_default` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A4.6 jawnjs `for...in`/`for...of` loops landed 2026-12-24:**
  `ForEachKind`, `Stmt::ForEach` and `try_parse_for_each` recognize
  `for (var k in obj)`, bare `for (k in obj)` and contextual `of`; the runtime
  walks own enumerable keys (`for_each_keys`) for `in` and array, string, Set
  and Map entries (`for_each_values`) for `of`, honouring `break`/`continue`.
  Tests: `for_in_and_for_of_iterate_keys_and_values` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A7 canvas 2D text (`fillText`/`measureText`) landed 2026-12-24:**
  `Canvas` implements the `jawn-ui` `RenderTarget` and `Canvas2D` gains
  `font`/`textAlign`/`textBaseline`, `measure_text` and `fill_text` over the
  house bitmap text (with `save`/`restore` carrying the text state);
  `__jawn_canvas_font`/`_text_align`/`_text_baseline`/`_fill_text`/
  `_measure_text` and the `jawnosCanvas` shim expose `fillText` and a
  `measureText()` width. Tests: `canvas_text_draws_glyphs_measures_and_aligns`,
  `canvas_text_host_functions_cross_the_seam` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A5 web encodings (`atob`/`btoa`, `TextEncoder`/`TextDecoder`) landed 2026-12-24:**
  `src/encoding.rs` adds a dependency-free base64 codec,
  binary-string `btoa`/`atob`, UTF-8 `text_encode` and label-aware
  `text_decode` (UTF-8 and Latin-1/ASCII), host functions and the
  `ENCODING_SHIM_JS` globals; `Page::install_encoding_host_functions` installs
  them on the full page and script paths. Tests:
  `base64_roundtrips_padding_and_whitespace`,
  `btoa_and_atob_carry_binary_strings`,
  `text_encoder_and_decoder_cover_utf8_and_latin1`,
  `encoding_host_functions_and_shim_cross_the_seam` and
  `t/2143-jawn-web-five-slices-4.t`.
- **A3 CSS `hsl()`/`hsla()` and full named colours landed 2026-12-24:**
  `style.rs` `parse_color` converts HSL/HSLA (degrees, `deg`/`turn`/`grad`/
  `rad`, percentages, alpha numbers/percent, slash separators) and resolves
  the complete CSS named colour table (including `rebeccapurple` and both
  gray/grey spellings). Tests: `parses_hsl_and_full_named_colors` and
  `t/2143-jawn-web-five-slices-4.t`.
## 26. A7 five slices landed 2026-12-24

- **A7 image decode landed 2026-12-24:** `image_decode.rs` decodes PNG
  (8-bit, non-interlaced, stored/fixed/dynamic Huffman inflate, five row
  filters, palette/tRNS, Adler-32) and uncompressed 24/32-bit BMP into
  `jawn-ui::ImageData`, including `data:image/...;base64,...` URLs, with
  dimension/pixel caps; `lib.rs` declares the module. Tests: crate
  `image_decode` tests and `t/2138-jawn-web-a7-five-slices.t`.
- **A7 createImageBitmap landed 2026-12-25 (job 00000222):** `image_decode.rs`
  installs `createImageBitmap` for data URLs, existing `Image` objects and Blob
  `arrayBuffer` sources, resolving to a bitmap usable by `ctx.drawImage`; PNG
  inflate and GIF LZW were already in and WebP decode stays a tracked follow-up.
  Tests: crate `image_decode` tests and `tests/raster_image.rs`.
- **A7 WebP VP8L decode landed 2026-12-25 (job 00000301):** `image_decode.rs`
  adds `ImageFormat::WebP` (RIFF/WEBP) and a dependency-free VP8L reader (RIFF
  chunk, header, simple/normal Huffman tables and literal pixels) into
  `jawn_ui::ImageData`; the ImageMagick-validated 4x4 lossless known vector
  decodes via `decode_image` and `decode_data_url`. VP8L transforms, color
  cache, meta Huffman, LZ77/cache codes and lossy VP8 return explicit
  unsupported errors. Tests: `image_decode` tests.
- **A7 canvas 2D breadth landed 2026-12-25 (job 00000217):** `canvas.rs` adds
  `CompositeOp` blend modes (`globalCompositeOperation` in `blend_pixel`),
  line cap/join/miterLimit, shadowBlur/shadowColor/shadowOffsetX/Y with painted
  shadows, `roundRect` and `createPattern` (source canvas snapshot, repeat/
  repeat-x/repeat-y/no-repeat), with host functions, JS shim properties and
  save/restore; gradient/pattern fills and clip stay. Tests: the canvas crate
  tests named in `docs/compositor-backed-engine.md` and
  `t/2190-jawn-web-canvas-breadth.t`.
- **A7 breadth closeout landed 2026-12-25 (job 00000234):** jobs
  00000217-00000223 are closed (218-221/223 in v0.1.7379; 222/217/301 on
  2026-12-25); no open A7 breadth remainder.
- **A7 WebGL shim core landed 2026-12-24:** `webgl.rs` adds
  `WebGlHub`/`WebGlContext` (shaders, programs, buffers, attributes,
  uniforms, clear/viewport, `readPixels`, software `drawArrays` rasterizing
  into `Canvas`, scene presentation), `__jawn_webgl_*` host functions and
  `JAWNOS_WEBGL_SHIM_JS` (`WebGLRenderingContext`); `Page.webgl` installs in
  the runners. Tests: crate `webgl` tests and
  `t/2138-jawn-web-a7-five-slices.t`.
- **A7 WebAudio filter and delay nodes landed 2026-12-24:** `audio.rs` adds
  biquad lowpass/highpass/bandpass filters and a bounded fractional delay
  node with host functions and `createBiquadFilter`/`createDelay` shim
  methods. Tests: crate `audio` tests and
  `t/2138-jawn-web-a7-five-slices.t`.
- **A7 media text tracks landed 2026-12-24:** `media.rs` adds
  `TextTrack`/`TextTrackCue`/`TextTrackKind`/`TextTrackMode`, cue add/remove,
  mode switching and time-window `active_cues`, host functions and
  `addTextTrack`/`activeTextCues` shim support. Tests: crate `media` tests and
  `t/2138-jawn-web-a7-five-slices.t`.
- **A7 RTC data-channel inbox and capture frames landed 2026-12-24:**
  `rtc.rs` adds receive queues, `take_data_channel_messages`,
  `buffered_amount`, channel state, deterministic RGBA `capture_frame` for
  video tracks and track enabled/muted setters, with host functions and shim
  `dispatchMessages`/`getFrame`. Tests: crate `rtc` tests and
  `t/2138-jawn-web-a7-five-slices.t`.

## 27. A6 sixth five slices landed 2026-12-24

- **A6 crash relaunch landed 2026-12-24:** `ProcessHost::relaunch_crashed`
  relaunches a crashed content process after its backoff cooldown, refuses
  before the cooldown (`RestartCooldown`) or once the budget is spent
  (`RestartLimitReached`) or when the process is not crashed, builds a fresh
  launch plan from the program and completes the handshake before marking it
  running. Tests: crate `process` tests and `t/2139-jawn-web-a6-slices-6.t`.
- **A6 isolated-origin process isolation landed 2026-12-24:**
  `ProcessPolicy::isolated_origins` lists origins that always get their own
  content process even in shared mode, with `isolate_origin`
  (case-insensitive dedupe) and `is_isolated_origin`; `ProcessTable::key_for`
  keeps a pinned origin's key separate from the shared `*` process. Tests:
  crate `process` tests and `t/2139-jawn-web-a6-slices-6.t`.
- **A6 content-process navigation and rendering landed 2026-12-24:**
  `IpcMessage::Navigate { window_id, url, html }` carries a document over the
  line protocol with escaping; `ContentProcessSession` parses it with `Page`,
  lays out and paints a frame at the window surface size (default 480x320),
  records the document URL, node count and non-white pixel count
  (`document_url`/`document_metrics`) and replies with a numbered frame.
  Tests: crate `ipc`/`content_process` tests and
  `t/2139-jawn-web-a6-slices-6.t`.
- **A6 permission decision persistence landed 2026-12-24:**
  `PermissionBroker::export_decisions` writes sorted `origin permission
  decision` lines and `import_decisions` parses them atomically (comments and
  blank lines ignored; malformed, unknown or `prompt` lines refuse with
  `PermissionError::InvalidStoredDecision` without changing state). Tests:
  crate `permissions` tests and `t/2139-jawn-web-a6-slices-6.t`.
- **A6 update state persistence landed 2026-12-24:** `UpdateCadence::to_record`
  and `from_record` round-trip the current, staged and previous versions, the
  staged manifest, the quarantine set, last check time, failure streak and
  startup crash count across restarts; `UpdateError::InvalidState` names bad
  records and mismatched staged manifests. Tests: crate `update` tests and
  `t/2139-jawn-web-a6-slices-6.t`.
## 28. A3/A9/A5/A2 next five slices landed 2026-12-24

- **A9 AT-SPI and Android accessibility bridge landed 2026-12-24:**
  `src/accessibility.rs` adds `Role::atspi_role_name`/`atspi_interfaces`/
  `android_class_name` and `AccessibilityNode::atspi_snapshot_json`/
  `android_snapshot_json` for the Linux AT-SPI and Android accessibility host
  shells. Tests: `atspi_roles_and_interfaces_cover_the_tree`,
  `atspi_snapshot_serializes_roles_states_and_children`,
  `android_snapshot_maps_widgets_and_properties` and
  `t/2145-jawn-web-next-five.t`.
- **A5 IndexedDB secondary indexes and key ranges landed 2026-12-24:**
  `src/indexeddb.rs` adds `IndexSpec`/`KeyRange`, index creation/query/delete,
  unique-index enforcement, JSON key-path extraction, JWIDB2 persistence and
  `IDBKeyRange`/`createIndex`/`index(name)` shim support. Tests:
  `indexeddb_secondary_indexes_query_and_enforce_uniqueness`,
  `indexeddb_indexes_persist_and_host_functions_cross_the_seam` and
  `t/2145-jawn-web-next-five.t`.
- **A5 WebAuthn attestation object and packed self-attestation landed
  2026-12-24:** `src/webauthn.rs` adds CBOR attestation-object and
  authenticator-data parsing, `verify_none`/`verify_packed_self`, DER/COSE
  parsing and a dependency-free ES256 verifier validated against the RFC 6979
  vector. Tests: `es256_verifies_the_rfc6979_vector_and_rejects_tampering`,
  `attestation_object_parses_auth_data_and_packed_statement`,
  `packed_self_attestation_verifies_the_signature_over_auth_data` and
  `t/2145-jawn-web-next-five.t`.
- **A3 nested positioned ancestors and inline relative offsets landed
  2026-12-24:** `src/layout.rs` resolves absolute descendants against the
  nearest positioned ancestor's content box and applies relative offsets to
  inline spans, their text/decorations, span boxes and inline atoms. Tests:
  `nested_positioned_ancestor_is_the_absolute_containing_block`,
  `inline_relative_offset_shifts_text_without_moving_the_line` and
  `t/2145-jawn-web-next-five.t`.
- **A2/A3 CSS :has(), :focus-within, :focus-visible and :placeholder-shown
  landed 2026-12-24:** `src/css.rs` parses the pseudo-classes (`:has()` with
  descendant and direct-child forms, specificity like `:is`) and matches them
  against the parsed tree and the live DOM (`src/dom.rs`). Tests:
  `parses_and_matches_has_focus_within_and_placeholder_shown`,
  `focus_within_and_has_follow_the_live_dom` and
  `t/2145-jawn-web-next-five.t`.

## 29. A6 seventh five slices landed 2026-12-24

- **A6 host IPC intake landed 2026-12-24:** `ProcessHost::ingest_message`
  enforces window ownership, answers `ping` with a `Pong` reply, validates and
  records `crash` notices (a mismatched claimed process id is
  `ProcessError::CrashSenderMismatch`) through the supervisor, and releases a
  cleanly shut-down process, returning `HostMessageOutcome`. Tests: crate
  `process` tests and `t/2152-jawn-web-a6-slices-7.t`.
- **A6 crash reports and due restarts landed 2026-12-24:**
  `ProcessHost::crash_reports` returns `ProcessCrashReport` records (site,
  sandbox, views, state, crashes, last crash time/reason, next restart and
  running-since) and `due_restarts` lists crashed processes whose backoff has
  elapsed. Tests: crate `process` tests and `t/2152-jawn-web-a6-slices-7.t`.
- **A6 trusted-origin sandbox profiles landed 2026-12-24:**
  `ProcessPolicy::trusted_origins` with `trust_origin`/`is_trusted_origin` and
  `sandbox_for_origin` give trusted origins the first-party sandbox and a
  dedicated process key even in shared mode, so house capabilities are never
  shared with untrusted pages. Tests: crate `process` tests and
  `t/2152-jawn-web-a6-slices-7.t`.
- **A6 idle process reaping landed 2026-12-24:**
  `ProcessHost::close_view_if_idle` closes a view and releases/terminates its
  process when that was its last view, and `reap_idle_processes` releases
  every unviewed process. Tests: crate `process` tests and
  `t/2152-jawn-web-a6-slices-7.t`.
- **A6 content-process document text and site guard landed 2026-12-24:**
  `ContentProcessSession` records collapsed document text (`document_text`)
  and refuses a cross-site `Navigate` URL with a `Crash` reply
  (`refused_navigations`) while same-site and relative URLs load. Tests: crate
  `content_process` tests and `t/2152-jawn-web-a6-slices-7.t`.
## 30. A4 error, rejection, caps, timer boundary and Promise slices landed 2026-12-24

- **A4.0 `JsError` name/stack landed 2026-12-24:** `runtime.rs` extends
  `JsError` with `name`/`stack` and typed constructors; `jawnjs` extracts
  `name`/`message`/`stack` from thrown error objects and `jawnjs_backend`
  preserves them. Tests: `js_error_constructors_carry_name_message_and_stack`,
  `thrown_errors_carry_name_message_and_stack` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.2 automatic unhandled-rejection tracking landed 2026-12-24:** `jawnjs`
  marks handled promises and collects unhandled rejections once per promise,
  and `JawnJsRuntime::drain_jobs` reports them through
  `__jawn_report_rejection`. Tests:
  `unhandled_rejections_are_tracked_once_and_handled_ones_are_not`,
  `jawnjs_reports_unhandled_rejections_and_maps_errors` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.4 WebSocket frame/message caps landed 2026-12-24:**
  `MAX_FRAME_PAYLOAD_BYTES` and `MAX_MESSAGE_BYTES` cap inbound frames and
  reassembled messages. Tests:
  `decode_frame_refuses_payloads_over_the_frame_cap`,
  `message_assembler_refuses_messages_over_its_limit` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.5 timer/clock host boundary landed 2026-12-24:** timer, rAF, clock and
  performance host functions enter `hardening::with_host_boundary`. Tests:
  `timer_host_functions_validate_arguments_and_reentrancy_at_the_boundary`,
  `timer_host_functions_enforce_the_boundary` and
  `t/2147-jawn-web-a4-five-slices-3.t`.
- **A4.6 jawnjs Promise constructor/chaining/combinators landed 2026-12-24:**
  `new Promise(executor)`, chained `then`/`catch`/`finally`, and
  `Promise.all`/`race`/`allSettled`. Tests:
  `promise_constructor_chains_and_combinators`,
  `jawnjs_promise_constructor_and_combinators_cross_the_seam` and
  `t/2147-jawn-web-a4-five-slices-3.t`.

## 31. A4/A7 next five slices landed 2026-12-24

- **A4.6 jawnjs arrow functions landed 2026-12-24:** `Expr::Arrow` with an
  expression or block body parses as `x => ...`, `(a, b) => ...` and
  `() => ...` (lookahead distinguishes arrow parameters from parenthesized
  expressions); `UserFn` carries `arrow` so arrows keep the defining
  environment's `this` and `arguments` bindings. Tests:
  `arrow_functions_parse_expressions_blocks_and_lexical_this` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A4.6 jawnjs destructuring landed 2026-12-24:** `Pattern` parses array and
  object binding patterns (nested, with `{ key: local }` aliases) for
  `var`/`let`/`const` declarations and `for...in`/`for...of` loop targets, and
  `bind_pattern` binds array elements, object properties and loop values
  recursively. Tests: `destructuring_binds_arrays_objects_and_loop_targets` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A4.6 jawnjs spread expansion landed 2026-12-24:** `Expr::Spread` and
  `ObjectEntry::Spread` expand iterable values in call arguments and array
  literals and copy own enumerable properties (invoking getters) in object
  literals. Tests: `spread_expands_call_args_arrays_and_objects` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A7 canvas image data (`getImageData`/`putImageData`) landed 2026-12-24:**
  `Canvas::image_region`/`put_image_region`, `Canvas2D::get_image_data`/
  `put_image_data` (regions outside the canvas are transparent; `put` ignores
  clip and transform) plus `__jawn_canvas_get_image_data`/
  `__jawn_canvas_put_image_data` host functions and shim `getImageData`/
  `putImageData`. Tests: `canvas_image_data_reads_and_replaces_regions`,
  `canvas_image_data_host_functions_cross_the_seam` and
  `t/2150-jawn-web-five-slices-5.t`.
- **A7 canvas text stroke and ellipse landed 2026-12-24:**
  `Canvas2D::stroke_text` outlines a glyph mask with the stroke style, and
  `Canvas2D::ellipse` appends a rotated elliptical arc to the current path,
  with `__jawn_canvas_stroke_text`/`__jawn_canvas_ellipse` host functions and
  shim `strokeText`/`ellipse`. Tests:
  `canvas_stroke_text_and_ellipse_draw_outlines_and_ovals`,
  `canvas_stroke_text_and_ellipse_host_functions_cross_the_seam` and
  `t/2150-jawn-web-five-slices-5.t`.
## 32. A7 second five slices landed 2026-12-24

- **A7 WebGL textures landed 2026-12-24:** `webgl.rs` adds texture objects,
  upload (RGBA bytes or data URLs via `image_decode`), filters/wrap,
  sampler units and UV-sampled triangles in the software rasterizer, with
  host functions and shim `createTexture`/`texImage2D`/`uniform1i`. Tests:
  crate `webgl` tests and `t/2151-jawn-web-a7-slices-2.t`.
- **A7 GIF first-frame decode landed 2026-12-24:** `image_decode.rs` adds
  GIF87a/89a first-frame decoding with palette tables, transparency, optional
  interlace and LZW, including `data:image/gif` URLs. Tests: crate
  `image_decode` tests and `t/2151-jawn-web-a7-slices-2.t`.
- **A7 WebAudio buffer source landed 2026-12-24:** `audio.rs` adds
  `AudioBuffer` and `AudioBufferSource` nodes (offset, loop, playback rate,
  interpolation) with host/shim `createBuffer`/`createBufferSource` and
  channel data writes. Tests: crate `audio` tests and
  `t/2151-jawn-web-a7-slices-2.t`.
- **A7 RTC ICE pairing and stats landed 2026-12-24:** `rtc.rs` adds local
  candidates, pair selection by protocol/component and priority,
  `restart_ice`, round-trip recording, message/byte counters and `RtcStats`,
  with host functions and shim `getStats`/`restartIce`. Tests: crate `rtc`
  tests and `t/2151-jawn-web-a7-slices-2.t`.
- **A7 media decode probe and video frames landed 2026-12-24:** `media.rs`
  adds the `MediaDecoder` seam, container/track probes and deterministic
  RGBA video frames with host/shim `probe()`/`getVideoFrame()`/
  `videoWidth`/`videoHeight`. Tests: crate `media` tests and
  `t/2151-jawn-web-a7-slices-2.t`.

## 33. A6 eighth five slices landed 2026-12-24

- **A6 idle eviction at the process cap landed 2026-12-24:**
  `ProcessHost::open_view` and `navigate_view` reap idle processes and retry
  when the process table is at `max_processes`, so closing views does not
  leave a full table unable to open a new site. Tests: crate `process` tests
  and `t/2153-jawn-web-a6-slices-8.t`.
- **A6 process policy validation landed 2026-12-24:**
  `ProcessPolicy::validate` requires a positive process cap, a valid sandbox
  and canonical isolation/trust origins (`ProcessError::InvalidPolicy`), and
  `ProcessTable::acquire` enforces it; `isolate_origin`/`trust_origin`
  canonicalize URL origins on entry. Tests: crate `process` tests and
  `t/2153-jawn-web-a6-slices-8.t`.
- **A6 content-process resize repaint landed 2026-12-24:**
  `ContentProcessSession` keeps the navigated HTML and repaints the document
  at a new `Surface` size (zero-size surfaces are ignored), updating the
  metrics/text and counting `redraws`. Tests: crate `content_process` tests
  and `t/2153-jawn-web-a6-slices-8.t`.
- **A6 permission origin canonicalization landed 2026-12-24:**
  `PermissionBroker` canonicalizes origins (parsed URL origin or trimmed
  lower-case) for decisions, requests, checks, prompts, forget/clear and
  imported decisions, so URL spelling variants share one decision. Tests:
  crate `permissions` tests and `t/2153-jawn-web-a6-slices-8.t`.
- **A6 due restart batch landed 2026-12-24:** `ProcessHost::relaunch_due`
  relaunches every crashed process whose backoff has elapsed using a
  `program(process)` mapping, returning the per-process outcome and leaving a
  failed launch crashed for the next pass. Tests: crate `process` tests and
  `t/2153-jawn-web-a6-slices-8.t`.

## 34. A8 Android parity five slices landed 2026-12-24

- **A8 notifications landed 2026-12-24:** `engine/crates/jawn-web-android/src/notify.rs`
  posts first-party `Notification`/`jawnosNotifications` notices through a
  transport using the `JawnNotify` channel/group/icon naming, keeps only
  `/manager` destinations and refuses untrusted content; the ABI adds
  `jawn_web_android_set_notify`. Tests:
  `notifications_follow_the_jawn_notify_contract_and_refuse_untrusted` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 runtime permissions landed 2026-12-24:** `src/permissions.rs`
  `AndroidPermissionBridge` maps an engine permission prompt to Android request
  codes 7301-7305 and manifest permissions, and answers the prompt from
  `onRequestPermissionsResult`; the ABI exports
  `jawn_web_android_permission_request`/`_ask`/`_result`. Tests:
  `permission_prompts_bridge_to_android_request_codes_and_results` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 file chooser and downloads landed 2026-12-24:** `src/chooser.rs`
  `FileChooserBridge` (request code 7310) applies the picker result through
  `Dom::set_files`; `DownloadBridge` records attachments, caps size and delivers
  a sanitized filename over a `DownloadTransport`; the ABI adds
  `jawn_web_android_file_chooser_open`/`_result`. Tests:
  `file_chooser_and_downloads_cross_the_activity_boundary` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 accessibility bridge landed 2026-12-24:** `src/accessibility.rs`
  flattens the engine tree into `AndroidAccessibilityNode`s with laid-out
  bounds and maps Android actions onto the DOM; the ABI exports
  `jawn_web_android_accessibility_json`/`_action`. Tests:
  `accessibility_snapshot_maps_roles_states_bounds_and_actions` and
  `t/2145-jawn-web-a8-parity.t`.
- **A8 Back, key codes and display metrics landed 2026-12-24:** `src/system.rs`
  `BackController` hides the keyboard, honours `windowFullViewportBack()`, pops
  session history with `popstate` and then exits; `DisplayMetrics` maps physical
  pixels to CSS with density, rotation and insets; the ABI exports
  `jawn_web_android_back` and `jawn_web_android_set_display`. Tests:
  `back_hides_keyboard_pops_history_and_measures_the_display` and
  `t/2145-jawn-web-a8-parity.t`.
## 35. A2/A3/A5/A9 next five slices landed 2026-12-24

- **A3 CSS `:has(+ …)` and `:has(~ …)` sibling relative selectors landed
  2026-12-24:** `src/css.rs` adds `HasCombinator` and matches next/subsequent
  siblings on the parsed tree and the live DOM (`src/dom.rs`). Tests:
  `has_relative_sibling_selectors_match_next_and_following_siblings` and
  `t/2147-jawn-web-next-five-2.t`.
- **A9 AT-SPI host walker landed 2026-12-24:** `src/accessibility.rs` adds
  `AtspiEntry`/`AtspiWalker` and `AccessibilityNode::atspi_walker` with
  handle resolution, parent/children/path walk, role/name lookup and
  `focus`/`activate` against the live DOM. Tests:
  `atspi_walker_resolves_handles_parents_children_and_actions` and
  `t/2147-jawn-web-next-five-2.t`.
- **A5 IndexedDB store key ranges and cursors landed 2026-12-24:**
  `src/indexeddb.rs` adds range queries on stores and index/store cursors
  (`openCursor`/`openKeyCursor`, `next`/`prev`/`unique`). Tests:
  `indexeddb_ranges_and_cursor_shim_surface` and
  `t/2147-jawn-web-next-five-2.t`.
- **A3 CSS `calc()` lengths landed 2026-12-24:** `src/style.rs` adds
  `Length::Calc` and a recursive `calc()` parser for widths, margins and
  padding; `src/layout.rs` resolves it against the containing block and
  `src/layout_api.rs` reports it. Tests:
  `parses_calc_lengths_widths_and_margins`,
  `calc_width_and_margin_resolve_against_the_containing_block`,
  `computed_style_reports_calc_widths` and
  `t/2147-jawn-web-next-five-2.t`.
- **A2 drag-and-drop `DataTransfer` and drag session landed 2026-12-24:**
  `src/events.rs` adds `DataTransfer`, `Event.data_transfer` and
  `DragSession` (`dragstart`/`dragenter`/`dragover`/`drop`/`dragend`). Tests:
  `drag_session_transfers_data_and_respects_acceptance` and
  `t/2147-jawn-web-next-five-2.t`.

## 36. A4 seam, budgets, built-ins, host boundary and privacy slices landed 2026-12-24

- **A4.0 seam global/property/receiver calls landed 2026-12-24:**
  `define_global`/`get_property`/`set_property`/`call_method` seam methods
  with clean defaults, implemented by `jawnjs` and its adapter. Tests:
  `seam_extension_defaults_degrade_cleanly`,
  `seam_global_property_and_receiver_calls_work` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.6 jawnjs heap/time budgets landed 2026-12-24:**
  `set_max_heap_objects`/`heap_objects` and `set_max_time_ms`; `tick()` stops
  runaway scripts and `set_watchdog` forwards the time budget. Tests:
  `heap_and_time_budgets_stop_runaway_scripts`,
  `jawnjs_builtins_and_budgets_through_the_seam` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.6 jawnjs built-in breadth landed 2026-12-24:** Array/String/Number/
  Math methods and global `parseInt`/`parseFloat`. Tests:
  `array_string_number_and_math_builtins_breadth` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.5 storage/cookie/WebSocket host boundary landed 2026-12-24:** those
  host functions now enter `hardening::with_host_boundary`. Tests:
  `storage_and_cookie_host_functions_validate_boundary_arguments`,
  `websocket_host_functions_validate_boundary_arguments`,
  `storage_cookie_and_websocket_host_functions_enforce_the_boundary` and
  `t/2153-jawn-web-a4-five-slices-4.t`.
- **A4.4 console privacy URL/query breadth landed 2026-12-24:**
  `privacy_filter_text` redacts URL userinfo and secret query tokens. Tests:
  `privacy_filter_redacts_url_credentials_and_query_secret_tokens`,
  `console_privacy_filter_redacts_url_and_query_credentials` and
  `t/2153-jawn-web-a4-five-slices-4.t`.

## 37. A6 ninth five slices landed 2026-12-24

- **A6 host window state landed 2026-12-24:** `ProcessHost` tracks per-window
  IPC state: configured surface (`window_surface`), frame count/sequence
  (`window_frames`) and input/action counts (`window_events`), dropping the
  state with the view or process. Tests: crate `process` tests and
  `t/2154-jawn-web-a6-slices-9.t`.
- **A6 launch failure crash recording landed 2026-12-24:**
  `ProcessHost::spawn_launch` records a spawn or handshake failure as a crash
  (`launch failed:`/`handshake failed:` reason) through `process_crashed` and
  still returns `LaunchFailed`. Tests: crate `process` tests and
  `t/2154-jawn-web-a6-slices-9.t`.
- **A6 http/https site keys landed 2026-12-24:** `SiteKey::from_url` accepts
  only `http`/`https` URLs; ftp, javascript, data, opaque and relative URLs
  have no isolation key (`None`). Tests: crate `process` tests and
  `t/2154-jawn-web-a6-slices-9.t`.
- **A6 permission file persistence landed 2026-12-24:**
  `PermissionBroker::save_to_file` writes `export_decisions` atomically via a
  sibling temp file and rename, `load_from_file` imports them, and I/O
  failures surface as `PermissionError::Io`. Tests: crate `permissions` tests
  and `t/2154-jawn-web-a6-slices-9.t`.
- **A6 verified update activation landed 2026-12-24:**
  `UpdateCadence::activate_verified` checks the staged artifact bytes against
  the staged manifest's digest and size before activating, refusing a
  mismatch with `UpdateError::ArtifactMismatch` and leaving the staged build
  in place. Tests: crate `update` tests and `t/2154-jawn-web-a6-slices-9.t`.

### A5 next five slices landed 2026-12-24

- **A5 HTTP content-encoding decoding landed 2026-12-24:**
  `jawn-web-net/src/net/content_encoding.rs` inflates gzip (CRC-32 + ISIZE) and deflate (zlib
  or raw, Adler-32) dependency-free; `Network::fetch` advertises
  `Accept-Encoding: gzip, deflate`, decodes the body before the cache, page or
  download manager see it, drops `Content-Encoding`/`Content-Length`, refuses
  a decoded body over the response cap and treats `accept-encoding` as a
  forbidden page request header. Tests: crate `net::content_encoding` tests,
  `gzip_responses_are_decoded_and_headers_dropped_before_the_page`, and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 fetch binary response bodies landed 2026-12-24:** `FETCH_SHIM_JS` adds
  `response.arrayBuffer()`/`response.blob()` over `__jawn_fetch_body_b64`.
  Tests: `fetch_binary_body_and_send_beacon_cross_the_seam` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 fetch request options and AbortController landed 2026-12-24:**
  `credentials`/`mode`/`redirect` map onto the `__jawn_fetch` arguments and
  `AbortController`/`AbortSignal` are installed, refusing an aborted signal
  before the request is sent. Tests:
  `fetch_host_function_maps_credentials_mode_and_redirect_options` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 `navigator.sendBeacon` landed 2026-12-24:** `__jawn_send_beacon` posts
  with credentials through the fetch policy and returns a boolean. Tests: the
  integration binary/beacon test and `t/2151-jawn-web-a5-five-slices.t`.
- **A5 Cache Storage persistence landed 2026-12-24:** `CacheStorage::save_to_path`/
  `load_from_path` round-trip origins, caches, status, headers and bodies
  (`JWCS1`), refusing a corrupt file without touching live state. Tests:
  `cache_storage_persists_to_disk_and_refuses_corrupt_files` and
  `t/2151-jawn-web-a5-five-slices.t`.
- **A5 windows-1252 and UTF-16 `TextDecoder` landed 2026-12-24:** the
  `windows-1252` C1 range and `utf-16`/`utf-16le`/`utf-16be` (BOM sniff,
  surrogate pairs, odd-length refusal) decode in `encoding.rs`. Tests:
  `windows_1252_decodes_the_c1_range_and_utf16_both_orders` and
  `t/2151-jawn-web-a5-five-slices.t`.

## 38. A4/A7/A3 next five slices landed 2026-12-24

- **A4.6 jawnjs default parameters landed 2026-12-24:** `Param::Default`
  parses `function f(a = 1)` and `(a = 1) => ...` (later defaults see earlier
  parameters) and binds the default only for a missing or `undefined`
  argument; the parenthesized arrow lookahead is now a speculative parse so
  default expressions and patterns work. Tests:
  `default_parameters_apply_for_missing_or_undefined_arguments` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A4.6 jawnjs rest parameters landed 2026-12-24:** `Param::Rest` parses a
  trailing `...name` in functions, methods and arrows and binds the remaining
  arguments as an array (empty when none remain). Tests:
  `rest_parameters_collect_remaining_arguments` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A4.6 jawnjs destructuring parameters landed 2026-12-24:**
  `Param::Pattern` accepts array/object patterns with an optional default in
  functions, methods and arrows (`function f({ name })`, `([a, b]) => ...`)
  and binds them through `bind_pattern`. Tests:
  `destructuring_parameters_bind_objects_and_arrays` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A7 canvas `drawImage` and `createImageData` landed 2026-12-24:**
  `Canvas2D::draw_canvas`/`CanvasHub::draw_canvas` scale a source canvas
  region into a destination rectangle (nearest neighbour, current clip,
  transform box and global alpha), `__jawn_canvas_draw_canvas` carries it
  through the shim `drawImage` (3/5/9-argument forms), and the shim adds
  `createImageData`. Tests: `canvas_draw_canvas_scales_and_applies_global_alpha`,
  `canvas_draw_image_and_create_image_data_cross_the_seam` and
  `t/2155-jawn-web-five-slices-6.t`.
- **A3 jawn-ui text word spacing landed 2026-12-24:** `TextStyle` gains
  `word_spacing` and `with_word_spacing`, and `jawn-ui` shaping/measurement
  adds the spacing after each space in mono and proportional families. Tests:
  `word_spacing_widens_spaces_in_measure_and_draw` and
  `t/2155-jawn-web-five-slices-6.t`.

## 39. A7 third five slices landed 2026-12-24

- **A7 WebGL depth blend and cull state landed 2026-12-24:** `webgl.rs` adds
  a per-pixel depth buffer with `GL_LESS`-style comparison functions,
  depth mask and clear depth, blend factors (`GL_SRC_ALPHA`,
  `GL_ONE_MINUS_SRC_ALPHA`, `GL_ONE`, `GL_ZERO`, destination alpha),
  cull face mode and front face winding, with host functions and shim
  `depthFunc`/`depthMask`/`clearDepth`/`blendFunc`/`cullFace`/`frontFace`.
  Tests: crate `webgl` tests and `t/2152-jawn-web-a7-slices-3.t`.
- **A7 WebAudio analyser and wave shaper landed 2026-12-24:** `audio.rs`
  adds `Analyser` (fft size, smoothing, time-domain ring, FFT frequency
  bins) and `WaveShaper` (interpolated curve) nodes with host/shim
  `createAnalyser`/`createWaveShaper`. Tests: crate `audio` tests and
  `t/2152-jawn-web-a7-slices-3.t`.
- **A7 JPEG baseline decode landed 2026-12-24:** `image_decode.rs` adds
  `ImageFormat::Jpeg` and a baseline sequential JPEG decoder (DQT/DHT/SOF0/
  SOS, Huffman DC/AC, zigzag, IDCT, YCbCr) rejecting progressive scans.
  Tests: crate `image_decode` tests and `t/2152-jawn-web-a7-slices-3.t`.
- **A7 MediaSource and SourceBuffer shim landed 2026-12-24:** `media.rs`
  adds `MediaSource`/`SourceBuffer`/`MediaSourceHub` with buffered range
  coalescing/subtraction, `appendBuffer`, `remove`, `abort`, `mode`,
  `endOfStream`, `duration`/`readyState`, host functions and a
  `jawnosMediaSource`/`MediaSource` shim. Tests: crate `media` tests and
  `t/2152-jawn-web-a7-slices-3.t`.
- **A7 RTC binary data channels landed 2026-12-24:** `rtc.rs` adds binary
  message queues, size caps, byte/message stats and channel state counts,
  host functions `__jawn_rtc_send_binary`/`__jawn_rtc_receive_binary`/
  `__jawn_rtc_take_binary_messages` and shim `binaryType`/binary `send`.
  Tests: crate `rtc` tests and `t/2152-jawn-web-a7-slices-3.t`.

## 40. A3/A5/A2 next five slices 3 landed 2026-12-24

- **A3 CSS `em`/`rem` length units landed 2026-12-24:** `src/style.rs` adds
  `Length::Em`/`Rem`/`CalcEm` and `LinearLength`, resolves `font-size` first
  and finalizes `em`/`rem` against the element and root scales; layout and
  getComputedStyle resolve/report them. Tests:
  `parses_em_rem_and_min_max_clamp_lengths`,
  `em_rem_and_min_max_clamp_resolve_in_layout` and
  `t/2148-jawn-web-next-five-3.t`.
- **A3 CSS `min()`, `max()` and `clamp()` length functions landed
  2026-12-24:** `src/style.rs` parses them into `Length::Min`/`Max`/`Clamp`,
  folds static px/percent edges and resolves against the containing block in
  `src/layout.rs`. Tests:
  `parses_em_rem_and_min_max_clamp_lengths`,
  `em_rem_and_min_max_clamp_resolve_in_layout` and
  `t/2148-jawn-web-next-five-3.t`.
- **A5 IndexedDB `getKey`, `cursor.update` and `IDBKeyRange` validation
  landed 2026-12-24:** `src/indexeddb.rs` adds `get_key`/`index_get_key`,
  shim `getKey`, cursor `update` and `IDBKeyRange.includes`/validation. Tests:
  `indexeddb_get_key_cursor_update_and_range_includes` and
  `t/2148-jawn-web-next-five-3.t`.
- **A2 drag-and-drop JS shim and `DragHub` landed 2026-12-24:** `src/events.rs`
  adds `DragHub`, `__jawn_drag_*` host functions and `DRAG_DROP_SHIM_JS`
  (`DataTransfer`, `DragEvent`, `jawnosDrag`). Tests:
  `drag_hub_host_functions_and_shim_cross_the_runtime_seam` and
  `t/2148-jawn-web-next-five-3.t`.
- **A3 named grid areas landed 2026-12-24:** `src/style.rs` parses
  `grid-template-areas` and `grid-area`; `src/layout.rs` pre-places items by
  their area bounds. Tests: `parses_grid_template_areas_and_area_names`,
  `named_grid_areas_place_items_in_their_cells` and
  `t/2148-jawn-web-next-five-3.t`.
## 41. A4 script locations, exports, form/CSP/window bindings landed 2026-12-24

- **A4.1 script error locations landed 2026-12-24:** `ScriptFailure` carries
  `line`/`column` from `parse_error_location` and `location()`; the console and
  the host print `source:line[:column]`. Tests:
  `error_locations_parse_from_backend_messages`,
  `script_failures_carry_parsed_line_and_column` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.1 module multi-name exports landed 2026-12-24:** `export const a = 1,
  b = 2` exports every bound name; a destructuring export is refused. Tests:
  `multi_name_and_mixed_declarators_export_every_binding`,
  `multi_name_module_exports_bind_every_name` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.3 form validation and submission JS bindings landed 2026-12-24:**
  `validation_message`/`script_submit_form` on `Dom`, the
  `__jawn_dom_*_validity`/`_form_*` host functions and the shim's
  `validity` flags, `validationMessage`, `reportValidity`, `setCustomValidity`,
  `submit`, `requestSubmit` and `reset`. Tests:
  `validation_message_and_script_submit_follow_constraints`,
  `form_validation_submission_and_document_window_host_functions` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.4 report-only CSP violations landed 2026-12-24:** report-only headers and
  meta never block and record `CspViolation` entries in `CspReportLog` for
  scripts/connects they would refuse. Tests:
  `report_only_policies_never_block_and_report_what_they_would_refuse`,
  `page_report_only_meta_records_violations_without_blocking_scripts`,
  `report_only_csp_never_blocks_and_records_violations` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
- **A4.3 document and window surface landed 2026-12-24:** `document.readyState`,
  `hidden`/`visibilityState`, `cookie`, `defaultView`, window listeners,
  `scrollX`/`scrollY`/`scrollTo`/`scrollBy`, `screen`, `devicePixelRatio`,
  `outerWidth`/`outerHeight`. Tests:
  `document_visibility_and_window_surface_reach_page_scripts` and
  `t/2155-jawn-web-a4-five-slices-5.t`.
### A5 next five slices (2) landed 2026-12-24

- **A5 Referrer-Policy and the `Referer` header landed 2026-12-24:**
  `ReferrerPolicy` (seven tokens, `parse`/`as_str`, `referer_for`) with
  `RequestInit.referrer`/`referrer_policy` send a policy-trimmed `Referer`
  (origin-only cross-origin, none on an https→http downgrade) and the fetch
  shim forwards `options.referrer`/`options.referrerPolicy`. Tests:
  `referrer_policy_trims_and_suppresses_the_referer_header` and
  `t/2158-jawn-web-a5-five-slices-2.t`.
- **A5 `Retry-After` cooldowns landed 2026-12-24:** `parse_retry_after` reads
  delay-seconds or an HTTP date; a 429/503 with `Retry-After` arms an origin
  cooldown and a later fetch is refused with `NetError::Throttled { origin,
  until }` without a transport call. Tests:
  `retry_after_parse_and_origin_cooldown` and
  `t/2158-jawn-web-a5-five-slices-2.t`.
- **A5 HTTP Range partial and resumable downloads landed 2026-12-24:**
  `range_header`/`parse_content_range`, `DownloadManager::resume_range` and
  `append` (a `206` whose `Content-Range` starts at the held bytes; a mismatch
  is refused) with `JWDL2` persistence that still reads `JWDL1`. Tests:
  `range_headers_and_partial_responses_resume_a_download` and
  `t/2158-jawn-web-a5-five-slices-2.t`.
- **A5 cache `stale-while-revalidate` and `stale-if-error` landed 2026-12-24:**
  `CacheLookup::Stale` inside the rebound window serves the stale copy when the
  refresh transport fails, and `HttpCache::stale_for_error` answers a failed
  refresh or a `5xx` inside its window. Tests: the crate `cache` tests and
  `stale_while_revalidate_and_stale_if_error_serve_stale_on_failure`.
- **A5 WebSocket send queue and `bufferedAmount` landed 2026-12-24:** a
  CONNECTING connection queues sends up to `MAX_QUEUED_SEND_BYTES`
  (`WebSocketError::QueueFull` past it), `pump` flushes at `open`, and
  `buffered_amount` backs `WebSocket.bufferedAmount`. Tests:
  `websocket_send_queues_while_connecting_and_reports_queue_full` and
  `t/2158-jawn-web-a5-five-slices-2.t`.

## 42. A4 jawnjs ES5 built-ins and control flow landed 2026-12-24

- **A4.6 jawnjs `delete` operator landed 2026-12-24:** `delete` evaluates its
  target instead of returning a fixed `true`: object properties and accessors
  are removed, array elements become `undefined` without changing `length`,
  declared bindings refuse deletion, and other values succeed. Tests:
  `delete_removes_object_properties_and_array_elements` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs `Function.prototype.bind` landed 2026-12-24:** `bind` returns a
  bound function with partial arguments and a fixed `this` (method-call
  receivers ignored), supports `new` on bound constructors and throws
  `TypeError` for non-functions. Tests:
  `function_bind_binds_this_and_partial_arguments` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs Error subclasses landed 2026-12-24:** `TypeError`,
  `RangeError`, `SyntaxError`, `ReferenceError`, `URIError` and `EvalError`
  constructors inherit from `Error.prototype` and pass `instanceof` for their
  subclass and `Error`; `error_value` links thrown errors to their prototype.
  Tests: `error_subclasses_construct_and_inherit` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs URI functions landed 2026-12-24:** `encodeURIComponent`,
  `decodeURIComponent`, `encodeURI` and `decodeURI` encode/decode UTF-8
  percent escapes, keep reserved characters for the whole-URI forms, and throw
  `URIError` on malformed escapes or invalid UTF-8. Tests:
  `uri_functions_encode_and_decode_with_uri_error` and
  `t/2159-jawn-web-a4-five-slices-6.t`.
- **A4.6 jawnjs `do...while` landed 2026-12-24:** the lexer, parser, AST and
  interpreter support `do { ... } while (test);`, running the body first and
  honouring `break`/`continue`. Tests:
  `do_while_runs_body_before_test_and_honors_break_continue` and
  `t/2159-jawn-web-a4-five-slices-6.t`.

### A3 text bidi wiring landed 2026-12-24

- **A3 text bidi wiring landed 2026-12-24:** `src/style.rs` parses `direction`
  (`ltr`/`rtl`, inherited) and `unicode-bidi` (`normal`/`embed`/`isolate`/
  `bidi-override`/`isolate-override`/`plaintext`, not inherited); `src/bidi.rs`
  adds `UnicodeBidi` and `visual_runs_with` (plaintext picks the base from the
  first strong character; the override modes force every character to the base
  direction); `src/layout.rs` (`reorder_bidi`) reorders each line's pieces into
  visual order, reverses odd-level runs and threads `direction`/`unicode-bidi`
  through `LineState`/`LineFlow` and every inline, flex and grid text path.
  Tests: the crate's `bidi` tests,
  `parses_direction_and_unicode_bidi_with_inheritance`,
  `bidi_rtl_override_reverses_text`,
  `bidi_rtl_paragraph_orders_runs_and_reverses_hebrew`,
  `bidi_plaintext_uses_first_strong_character` and `t/2105-jawn-web-engine.t`.

### A2 next five slices 4 landed 2026-12-24

- **A2 contenteditable editing landed 2026-12-24:** `contenteditable_host`/
  `is_contenteditable` (inherited, nearer `false` cancels) make the host
  text-editable so caret, selection, IME and `beforeinput`/`input`/`keydown`
  edit its content, `insert_line_break` handles Enter, `value`/`set_value`
  read and replace the text, and the host joins focus/tab order. Tests:
  `contenteditable_accepts_edits_ime_and_keyboard_input` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2 document Selection and Range points landed 2026-12-24:**
  `src/selection.rs` adds `SelectionPoint`/`DocumentSelection`, validated
  offsets, ordered points, cross-node text extraction, collapse/extend/
  select-all-children/select-all/clear and `selectionchange`; the DOM shim
  exposes `window.getSelection()`/`document.getSelection()`. Tests:
  `document_selection_validates_offsets_and_extracts_text`,
  `document_selection_host_functions_roundtrip` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2 MutationObserver, FormData and editor JS bindings landed 2026-12-24:**
  `MutationObserver` (observe/disconnect/takeRecords, microtask callbacks),
  `new FormData(form)` and element `setRangeText`/`contentEditable`/
  `isContentEditable`. Tests:
  `mutation_observer_form_data_and_editor_bindings_roundtrip` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2 pointer capture landed 2026-12-24:** `PointerCapture` with
  set/release/has/capture, pointer retargeting, `gotpointercapture`/
  `lostpointercapture` and implicit release on `pointerup`/`pointercancel`,
  plus the element methods. Tests:
  `pointer_capture_retargets_moves_and_releases`,
  `pointer_capture_host_functions_roundtrip` and
  `t/2159-jawn-web-next-five-4.t`.
- **A2/A3 form control painting breadth landed 2026-12-24:** UA defaults and
  painting for `range`, `color`, `progress`, `meter` and `textarea`
  `white-space: pre-wrap`. Tests:
  `range_color_progress_meter_and_textarea_paint` and
  `t/2159-jawn-web-next-five-4.t`.

## 43. A4 jawnjs Object/String/Array/Date breadth landed 2026-12-24

- **A4.6 jawnjs `Object.prototype` methods landed 2026-12-24:** `hasOwnProperty`,
  `isPrototypeOf`, `propertyIsEnumerable`, `toString` and `valueOf` sit on a
  shared `Object.prototype` linked into the object/array/function/error/date
  chains. Tests: `object_prototype_methods_check_own_properties_and_tags` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs `Object` static breadth landed 2026-12-24:** `values`,
  `entries`, `fromEntries`, `is`, `getPrototypeOf` and `setPrototypeOf`. Tests:
  `object_static_values_entries_from_entries_is_and_prototype` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs String `match`/`search`/`substr` landed 2026-12-24:** regex
  matching, search offsets and substring extraction. Tests:
  `string_match_search_and_substr_work` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs `Array.from`/`Array.of` landed 2026-12-24:** iterable and
  array-like construction with an optional mapper. Tests:
  `array_from_and_array_of_build_arrays` and
  `t/2160-jawn-web-a4-five-slices-7.t`.
- **A4.6 jawnjs `Date` and configurable clock landed 2026-12-24:**
  `Date.now`, millisecond `Date` objects, ISO parsing/formatting, `Date.parse`,
  `Date.UTC` and `set_clock_ms`/`clear_clock_ms`. Tests:
  `date_uses_the_configurable_clock_and_formats_iso` and
  `t/2160-jawn-web-a4-five-slices-7.t`.

## 44. A5 next five slices (3) landed 2026-12-24

- **A5 CSP report endpoints and delivery landed 2026-12-24:**
  `ContentSecurityPolicy` parses `report-uri`/`report-to`, `CspViolation`
  produces report JSON and `Page::deliver_csp_reports` POSTs pending violations
  to each endpoint with `register_report_endpoint` mapping `report-to` groups.
  Tests: `report_endpoints_and_report_json_build_from_policies`,
  `page_delivers_report_only_violations_to_report_uri_and_report_to` and
  `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 CSP `upgrade-insecure-requests` and `block-all-mixed-content` landed
  2026-12-24:** `Network::fetch` upgrades insecure subresource URLs under
  `upgrade-insecure-requests` and refuses mixed content under
  `block-all-mixed-content`. Tests:
  `csp_upgrade_insecure_requests_and_block_all_mixed_content_apply_to_fetch`
  and `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 IndexedDB store and index deletion and transaction abort landed
  2026-12-24:** `IndexedDb::delete_store`, `deleteObjectStore`/`deleteIndex`
  shim methods, index `delete` and transaction `abort` firing `onabort`. Tests:
  `indexeddb_delete_store_index_and_transaction_abort_shim` and
  `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 Cache Storage query options and `add`/`addAll` landed 2026-12-24:**
  `CacheQueryOptions`, `match_request`, host options flags and async
  `Cache.add`/`addAll` over `fetch`. Tests:
  `cache_storage_query_options_and_add_all_shim` and
  `t/2160-jawn-web-a5-five-slices-3.t`.
- **A5 fetch `Request`/`Response` constructors and `cache` option landed
  2026-12-24:** `Request`/`Response` globals, `Request` input merging and
  `RequestCache` mapping onto cache directives (`only-if-cached` errors on a
  miss). Tests: `fetch_cache_modes_drive_the_http_cache_and_headers`,
  `fetch_shim_installs_request_response_and_cache_option` and
  `t/2160-jawn-web-a5-five-slices-3.t`.

### A3 next five slices landed 2026-12-24

- **A3 replaced elements paint decoded img data URLs landed 2026-12-24:**
  `src/layout.rs` decodes an `img` element's `data:` URL `src` through
  `image_decode::decode_data_url` and paints it into the content box with
  `Node::image`; a missing or undecodable source keeps the attribute-sized box
  and alt text. Tests: `img_src_data_url_paints_the_decoded_image` and
  `t/2105-jawn-web-engine.t`.
- **A3 CSS custom properties and `var()` landed 2026-12-24:** `src/style.rs`
  adds a fixed-size `CustomProperties` map carried on `ComputedStyle` and
  inherited to descendants, collects `--name: value` declarations after the
  cascade, and resolves `var(--name[, fallback])` (nested fallbacks included)
  before applying a property; `font-size` sees resolved vars first. Tests:
  `custom_properties_resolve_var_and_inherit` and `t/2105-jawn-web-engine.t`.
- **A3 CSS box-shadow, linear-gradient backgrounds and sticky landed
  2026-12-24:** `src/style.rs` parses `box-shadow` (offsets, blur, spread,
  colour; `none` clears), `background`/`background-image:
  linear-gradient(...)` (to right/bottom or an angle, up to four stops) and
  `position: sticky`; `src/layout.rs` paints the shadow behind the border box,
  paints gradient bands inside the border box, and treats sticky like relative
  for static layout. Tests: `box_shadow_paints_behind_the_box`,
  `linear_gradient_background_paints_stops`,
  `sticky_position_offsets_like_relative` and `t/2105-jawn-web-engine.t`.
  Remaining: text-shadow, transforms and z-index paint order.
- **A3 CSS per-side borders, flex-flow and grid-template landed 2026-12-24:**
  `src/style.rs` parses `border-*-width/color/style` longhands (per-side colour
  and style arrays), `flex-flow` and `grid-template: rows / columns`;
  `src/layout.rs` (`paint_border_sides`) paints each edge with its own colour
  and style; `layout_api.rs` reports sticky position. Tests:
  `parses_per_side_borders_flex_flow_and_grid_template`,
  `per_side_border_colors_paint_each_edge` and `t/2105-jawn-web-engine.t`.
  Remaining: table display/layout and align-content.
- **A3 desktop host input and IME routing landed 2026-12-24:** `src/forms.rs`
  adds `Dom::element_at_path`/`element_at_point`/`handle_input`: pointer
  presses hit-test `layout_element_boxes`, focus the nearest focusable element
  and click it; keys (including Arrow/Space mapping) dispatch to the active
  element; text, preedit and commit route to the focused editable control's
  insert/composition APIs; `src/bin/jawn_web.rs` feeds `window.take_input()`
  through it and repaints on handled input. Tests:
  `host_input_clicks_focuses_types_and_composes` and
  `t/2105-jawn-web-engine.t`.
- **Desktop wheel/scroll input wired 2026-12-28:** `src/forms.rs`
  `Dom::handle_input` maps `InputEvent::PointerAxis` (the Wayland host decodes
  `wl_pointer` axis into it) to a hit-tested, bubbling cancelable `wheel` event
  via `Dom::wheel`; previously axis events fell through the `_ => false`
  wildcard, so mouse-wheel/trackpad scroll never reached page handlers
  (start-menu app list, timeline, taskbar wheel). `Page::handle_input_to_js`
  already forwards `dom.handle_input` events to JS through its wildcard arm,
  so the in-process first-party host needs no `bin/jawn_web.rs` or
  `content_process.rs` change. (Updated 2026-12-30, job `00000600`: both
  follow-ups above have since landed — the sandbox content-process IPC
  `pointer-axis` arm round-trips `InputEvent::PointerAxis`
  (`encode_input_event`/`decode_input_event`, `content_process.rs`), and host
  dblclick synthesis landed with job `00000660`'s press+release click:
  `Dom::handle_input`'s release arm fires `click_at`, then `double_click`
  within 500 ms on the same node, and `Page::handle_input_to_js` routes host
  pointer events through it.) Tests:
  `pointer_axis_dispatches_wheel_to_the_hit_element` and
  `t/2105-jawn-web-engine.t`.

## 45. A4 jawnjs classes, typed arrays, heap budgets, harness rows and module policy landed 2026-12-24

- **A4.6 jawnjs classes and inheritance landed 2026-12-24:** class declarations
  with constructor/methods/statics/getters/setters, `extends` and `super` calls
  plus a default subclass constructor. Tests:
  `classes_support_methods_statics_getters_inheritance_and_super` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.6 jawnjs typed arrays and DataView landed 2026-12-24:** `ArrayBuffer`,
  `Uint8Array`/`Int32Array`/`Float64Array` views and core `DataView` accessors
  with bounds checks. Tests:
  `typed_arrays_and_data_view_share_buffers_and_bounds` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.6 jawnjs heap budgets and mark/sweep landed 2026-12-24:** byte
  accounting, heap-byte budget refusal, a free list and conservative bounded
  mark/sweep reclamation. Tests:
  `heap_bytes_accounting_and_mark_sweep_reclaim_unreachable_objects` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.7 harness executes all jawnjs rows landed 2026-12-24:** `--run` covers
  every jawnjs matrix row with cargo tests while `--list` preserves recorded
  SHIM-NEEDED rows. Tests: `t/2162-jawn-web-a4-five-slices-8.t`.
- **A4.1 module policy edge landed 2026-12-24:** `allow_remote_modules` and
  same-origin module graph refusal; import maps recorded as not needed by the
  matrix. Tests: `deny_remote_modules_refuses_cross_origin_graphs`,
  `module_policy_can_deny_remote_graphs` and
  `t/2162-jawn-web-a4-five-slices-8.t`.
### A2 next five slices 5 landed 2026-12-24

- **A2 DOM Range and Selection range API landed 2026-12-24:** `range_text`/
  `range_collapsed` over validated points, `document.createRange()`, Range
  methods and `getSelection().getRangeAt/addRange/removeRange`. Tests:
  `range_text_orders_points_and_rejects_bad_offsets`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 contenteditable designMode and execCommand landed 2026-12-24:**
  `design_mode`/`set_design_mode`, body/element editing fallback,
  `exec_command` for insertText/delete/selectAll/insertLineBreak and the
  `document.designMode`/`execCommand` shim. Tests:
  `design_mode_and_exec_command_edit_the_document`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 form-control reflection, labels and stepUp/stepDown landed
  2026-12-24:** `labels`, `default_value`, `default_checked`,
  `step_up`/`step_down` and the control reflection shim properties. Tests:
  `form_control_reflection_labels_and_step_up`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 node identity and comparison landed 2026-12-24:** `node_value`,
  `is_equal_node`, `compare_document_position`, `normalize`, focus state and
  the shim node methods/constants. Tests:
  `node_identity_comparison_and_normalize_follow_dom_semantics`,
  `a2_next_five_host_functions_roundtrip` and
  `t/2160-jawn-web-next-five-5.t`.
- **A2 mouse-button events and Event metadata landed 2026-12-24:**
  `time_stamp`/`is_trusted` on Event, `contextmenu`/`auxclick` from
  `click_at`, and both fields carried across the JS dispatch seam. Tests:
  `right_and_middle_clicks_dispatch_contextmenu_and_auxclick`,
  `event_metadata_carries_time_stamp_and_trusted` and
  `t/2160-jawn-web-next-five-5.t`.

### A3 final four slices landed 2026-12-24

- **A3 CSS font properties and grid breadth landed 2026-12-24:** `src/style.rs`
  parses and inherits `font-family` (mono/proportional), `font-weight`,
  `font-style`, `letter-spacing`, `word-spacing` and `text-shadow`; adds
  `grid-auto-flow` (row/column/dense), `align-content`, `minmax()` tracks and
  `repeat(auto-fit|auto-fill, ...)`; `td`/`th` get flex grow/shrink so
  `tr`-as-flex rows lay out a table subset. Tests:
  `parses_font_properties_effects_and_grid_breadth`,
  `table_rows_lay_out_cells_side_by_side` and `t/2105-jawn-web-engine.t`.
  Real font loading/shaping/metrics landed 2026-12-25 (job 00000334).
- **A3 CSS effects tail landed 2026-12-24:** `transform: translate(...)` offsets
  a block and inline-block in `src/layout.rs`; `z-index` and `text-shadow` parse
  and inherit (`TextShadow`). Tests: `transform_translate_offsets_a_block`,
  `parses_font_properties_effects_and_grid_breadth` and
  `t/2105-jawn-web-engine.t`. Remaining: text-shadow glyph painting and z-index
  stacking order.
- **A3 CSS at-rules and pseudo-elements landed 2026-12-24:** `src/css.rs`
  evaluates simple `@supports` conditions (including `not`/`and`/`or` over the
  supported property list), keeps `@font-face`/`@keyframes`/`@import` as
  documented no-ops, and parses `::before`/`::after` selectors
  (`PseudoElement`); `src/style.rs` computes pseudo styles with fixed-size
  `ContentString` content; `src/layout.rs` injects generated text before/after
  a block's children. Tests: `pseudo_elements_generate_before_and_after_content`,
  `supports_rules_apply_only_supported_conditions` and
  `t/2105-jawn-web-engine.t`.

## 46. A5 next five slices (4) landed 2026-12-24

- **A5 service worker lifecycle landed 2026-12-24:** `ServiceWorkerGuard`
  `register_with_allowed` honours `Service-Worker-Allowed`; `run_lifecycle`
  fetches and evaluates the worker script, fires `install`/`activate`, and
  `dispatch_fetch` answers a `fetch` event from Cache Storage. Tests:
  `service_worker_allowed_header_lifecycle_and_cache_fetch` and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 CSP Reporting API landed 2026-12-24:** `parse_report_to` and
  `Network::report_to_*` parse/expire `Report-To` groups; enforcing connect and
  script violations are recorded and delivered alongside report-only violations
  with `report`/`enforce` dispositions. Tests:
  `parses_report_to_groups_and_enforcing_violations_are_reported` and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 profile aggregation and Partitioned cookies landed 2026-12-24:**
  CHIPS `Partitioned` cookies require `Secure` and isolate by top-level site
  (`store_set_cookie_partitioned`, profile v2); `Page::save_profile_bundle`/
  `load_profile_bundle` aggregate cookies, localStorage, IndexedDB, Cache
  Storage and downloads. Tests:
  `partitioned_cookies_require_secure_and_isolate_by_top_level_site`,
  `partitioned_cookies_and_profile_bundle_round_trip` and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 IndexedDB atomic transactions landed 2026-12-24:** staged
  `begin_transaction`/`transaction_*`/`commit_transaction`/`abort_transaction`
  with host functions and async `indexedDB.transaction` wiring; staged writes
  stay invisible until commit. Tests:
  `indexeddb_transactions_stage_commit_and_abort` and
  `t/2164-jawn-web-a5-five-slices-4.t`.
- **A5 download streaming, cancel and pause controls landed 2026-12-24:**
  `begin_stream`/`append_chunk`/`pause`/`resume`/`finish_stream`/`cancel`
  write a partial file, pause writes, resume and remove the partial file on
  cancel (`DownloadControlError`). Tests:
  `download_streaming_pause_resume_and_cancel_control_the_partial_file` and
  `t/2164-jawn-web-a5-five-slices-4.t`.


### A3 five more slices landed 2026-12-24

- **A3 background-image data URLs landed 2026-12-24:** `src/style.rs` parses
  `background-image: url(...)` into a `ContentString` (256-byte cap) and
  `src/layout.rs` decodes a `data:` URL through `image_decode::decode_data_url`
  and paints it into the border box with `Node::image`. Tests:
  `background_image_data_url_paints_the_box` and `t/2105-jawn-web-engine.t`.
- **A3 background repeat, position and size landed 2026-12-25:** `src/style.rs`
  parses `background-repeat` (`repeat`/`repeat-x`/`repeat-y`/`no-repeat`),
  `background-position` (keywords, px and % of the free space) and
  `background-size` (`auto` intrinsic, `cover`, `contain`, explicit
  length/percent pair) into `ComputedStyle`; `src/layout.rs`
  (`paint_background_image`) tiles the decoded `background-image: url(...)`
  inside the inner box clipped to it under the CSS default repeat/auto/0% 0%.
  Tests: `parses_background_repeat_position_and_size`,
  `background_image_repeat_position_and_size_paint` and
  `t/2105-jawn-web-engine.t`.
- **A3 text spacing, shadow and bold landed 2026-12-24:** `src/layout.rs` adds
  `LineTextStyle` (inherited from `ComputedStyle`) threaded into `LineState`:
  `word-spacing` widens space pieces, non-zero `letter-spacing` splits words into
  per-glyph pieces, `font-weight >= 600` paints a synthetic bold duplicate and
  `text-shadow` paints a shadow glyph behind the text. Tests:
  `letter_and_word_spacing_change_text_positions`,
  `text_shadow_and_bold_paint_extra_glyph_nodes` and
  `t/2105-jawn-web-engine.t`. Real font loading/shaping/metrics landed 2026-12-25
  (job 00000334).
- **A3 z-index stacking landed 2026-12-24:** absolute/fixed children are
  collected in `layout_children` and appended after in-flow content sorted by
  `z-index`. Tests: `z_index_orders_absolute_children` and
  `t/2105-jawn-web-engine.t`.
- **A3 flex align-content landed 2026-12-24:** wrapped flex lines distribute
  free container height with `align-content` (`justify_offsets`) in
  `layout_flex_row`. Tests: `flex_align_content_distributes_wrapped_lines` and
  `t/2105-jawn-web-engine.t`.
- **A3 input drag selection and blur landed 2026-12-24:** `Dom` keeps
  `drag_anchor`; `handle_input` sets the caret on press, extends the selection on
  `PointerMove`, clears the drag on release and blurs on `Focus { focused:
  false }`. Tests: `host_input_clicks_focuses_types_and_composes` and
  `t/2105-jawn-web-engine.t`.

### A3 closeout landed 2026-12-24

- **A3 text shaping metrics and glyph fallback landed 2026-12-24:**
  `engine/crates/jawn-ui/src/text.rs` adds `has_glyph` and paints a visible
  tofu box for unknown non-ASCII code points instead of `?`;
  `engine/crates/jawn-web-text/src/text.rs` adds `ShapedGlyph` and
  `TextEngine::shape`/`has_glyph`/`glyph_advance` (per-glyph advances and
  fallback flags) and drives `width` from the shaped metrics. Tests:
  `unknown_glyphs_report_fallback_and_keep_metrics`,
  `unknown_non_ascii_glyphs_use_a_visible_fallback_box` and
  `t/2105-jawn-web-engine.t`.
- **A3 grid-auto-flow and auto-fit landed 2026-12-24:** `src/layout.rs`
  `place_grid_items` takes the `GridAutoFlow` mode and lays out `column`/`dense`
  auto-placement column-major; `GridTrack::AutoFit` expands `repeat(auto-fit,
  <size>)` columns to the container width (`MAX_GRID_TRACKS` cap). Tests:
  `grid_auto_flow_column_places_items_down_columns`,
  `repeat_auto_fit_expands_to_fill_the_track_width` and
  `t/2105-jawn-web-engine.t`.
- **A3 docs dedupe and claim-board duplicate guard landed 2026-12-24:** the
  duplicated `A3 final four slices` roadmap section is removed from both docs;
  `scripts/agent_jobs.pl post` refuses a duplicate job with the same parent and
  normalized title (or an explicit `--task`) unless `--allow-duplicate` is
  passed, with tests in `t/2120-agent-jobs-board.t`.
- **A3 real font stack landed 2026-12-25 (job 00000334):** `engine/crates/jawn-web-text/src/font.rs`
  parses TrueType/sfnt in pure Rust (table directory, `head`/`hhea`/`maxp`/`hmtx`,
  `cmap` format 4 and 12, `loca`/`glyf`, composite glyphs and the `kern` format-0
  pair table) with no Cairo, Pango, HarfBuzz or FreeType. `glyf` quadratic
  outlines are flattened to polygons and rasterized with nonzero winding and 4x4
  supersampled antialiasing (`RasterGlyph` alpha coverage). `FontStack` is an
  ordered fallback chain: a character the primary face lacks (U+26A1 in
  Liberation Sans, CJK in Droid Sans Fallback) shapes and rasterizes from the
  next face. `text.rs` adds `FontTextEngine` (hmtx advances with kerning, scale
  mapped to pixels as `scale * 7`), process-wide `set_font_stack`/`font_stack`,
  and `text_node`, which paints real glyph images in layout when a stack is
  installed while keeping the bitmap metrics as the fallback.
  `engine/crates/jawn-web/tests/a3_font_stack.rs` compares engine and layout page
  widths against the Qt reference (`QFontMetricsF` on Liberation Sans at
  14px/28px, kerning on) and checks antialiased frame output. Tests:
  `font::tests::*`, `a3_font_stack` and `t/2105-jawn-web-engine.t`.
- **A3 native Misc configure fonts landed 2026-12-28:** `src/font.rs` reads each installed `.ttf`'s `name` table into a catalog (`resolve_family_paths`, with Arial/Helvetica→Liberation Sans, Times→Liberation Serif, Courier→Liberation Mono, the Windows families to DejaVu and the generic families) and `FontStack::for_family_list` builds a per-`font-family` stack with the broad system fallback chain. `src/style.rs` keeps the full inherited CSS `font-family` list (`ComputedStyle.font_family_css`, resolving `var(--jawnos-font)`), `src/text.rs` caches stacks per family (`stack_for_family`, `engine_for`, `text_node_for_family`), and `src/layout.rs` measures and paints each inline piece with its own family. All Misc configure choices (System, Noto Sans, Inter, Cantarell, Segoe UI, Helvetica, Arial, Verdana, Trebuchet, Georgia, Palatino, Times, JetBrains Mono, Courier, Comic Sans, Impact) now paint from installed real faces instead of the bitmap fallback. Tests: `font::tests::family_lists_resolve_distinct_installed_faces`, `name_table_reads_a_family_name`, `style::tests::font_family_var_keeps_the_whole_misc_stack`, `a3_font_stack::every_misc_configure_font_family_paints_native_text` and `t/2105-jawn-web-engine.t`.
- **A3 replaced-element attribute ratio and alt-text fitting landed 2026-12-25:**
  `src/style.rs` records a replaced element's `width`/`height` attribute ratio
  (`replaced_intrinsic_size`, cleared by CSS `height`/`aspect-ratio`);
  `src/layout.rs` scales the content height from it when CSS changes the used
  width and truncates an `img` `alt` label to the content box without an
  ellipsis. Tests:
  `replaced_elements_track_the_attribute_ratio_until_css_overrides_it`,
  `image_scales_height_from_its_attribute_aspect_ratio`,
  `image_css_height_wins_over_the_attribute_aspect_ratio`,
  `image_alt_text_is_truncated_to_the_content_box` and
  `t/2105-jawn-web-engine.t`.
## 47. A5 remaining two slices landed 2026-12-24

- **A5 WebAuthn attestation breadth landed 2026-12-24:** packed/`android-key`/
  `fido-u2f`/`tpm` statements parse and verify with x5c leaf key extraction,
  root-store trust, assertion signature verification and counter-rollback
  rejection (`authenticate_with_counter`). Tests:
  `x5c_formats_verify_signatures_and_trust_roots`,
  `fido_u2f_assertion_signature_and_counter_rollback_verify` and
  `t/2165-jawn-web-a5-remaining-2.t`.
- **A5 network breadth landed 2026-12-24:** streaming fetch (`fetch_stream`/
  `send_stream`), HTTP proxy absolute-form transport (`ProxyTransport`/
  `with_proxy`), HTTP/2 framing/settings (`http2.rs`) and WebSocket
  `permessage-deflate` negotiation/compression. Tests:
  `fetch_stream_delivers_transport_chunks_incrementally`,
  `proxy_transport_sends_absolute_form_requests`,
  `frames_round_trip_and_settings_update_limits` and
  `t/2165-jawn-web-a5-remaining-2.t`.
### A4 next five slices 9 landed 2026-12-24

- **A4.6 jawnjs numeric literals landed 2026-12-24:** `src/lexer.rs` lexes
  `0x`/`0X` hex, `0b`/`0B` binary and `0o`/`0O` octal literals through
  `from_str_radix`, accepts `_` digit separators in decimal/exponent literals,
  and rejects malformed digits or a misplaced separator with a clear lex error
  instead of reading `0x10` as `0` plus an identifier (job 00000069). Tests:
  `numeric_literals_parse_all_radices_and_separators` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
- **A4.6 jawnjs operator and expression syntax landed 2026-12-24:**
  `src/ast.rs`/`src/parser.rs`/`src/runtime.rs` add `**`/`**=` (right-associative
  exponentiation), the compound bitwise and shift assignments (`&= |= ^= <<=
  >>= >>>=`, with `>>>=` a new four-character lexeme), optional chaining
  (`?.` `?.[` `?.(`), computed object property names (`{ [k]: v }`), and rest
  plus defaults in destructuring (`[...a]`, `{ a, ...b }`, `{ a = 1 }`) (job
  00000070). Tests: `operator_and_expression_syntax_gaps_are_closed` and
  `t/2165-jawn-web-a4-five-slices-9.t`. Unsupported forms still fail with a
  clear error.
- **A4.6 jawnjs Math.random and Math breadth landed 2026-12-24:**
  `src/runtime.rs` adds `Math.random()` over an xorshift64* runtime state
  (seeded per runtime, deterministic for tests) plus `exp`, `log2`, `log10`,
  `asin`, `acos`, `atan`, `atan2`, `cbrt`, `hypot`, `imul`, `clz32`, `fround`
  and the standard constants (`E`, `LN2`, `LN10`, `LOG2E`, `LOG10E`, `SQRT2`,
  `SQRT1_2`) (job 00000072). Tests: `math_random_and_math_breadth_work` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
- **A4.6 jawnjs built-in methods and instanceof breadth landed 2026-12-24:**
  `src/runtime.rs` links arrays to a shared `Array.prototype` so
  `[] instanceof Array` is true; adds `Array.prototype.lastIndexOf`/`flat`/
  `flatMap`/`findLast`/`findLastIndex`/`values`, `String.prototype.codePointAt`/
  `replaceAll`/`matchAll`, `Number.isInteger`/`isSafeInteger`/`toFixed`/
  `toString(radix)`, real `Object.freeze`/`isFrozen`/`seal`/`isSealed`/
  `preventExtensions`/`isExtensible` flags, `Function.length`/`name`, an
  `Error.stack` string, and `JSON.stringify` replacer keys and `space`
  indentation (job 00000073). Tests:
  `builtin_methods_and_instanceof_breadth_work` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
- **A4.6 jawnjs parse budgets landed 2026-12-24:** `src/parser.rs` makes the
  source/token budget explicit per script: `ParseOptions::house()` raises the
  cap to 250,000 tokens and 4 MB so existing house bundles (`jquery-ui.js`
  102,856 tokens, `music.js` 151,761) parse, `ParseOptions::vendor()` stays
  tighter (150,000 tokens, 2 MB) for vendored bundles, and both budget errors
  name the limit and say to raise the script budget or split the bundle (job
  00000075). Tests:
  `parse_budgets_are_explicit_for_house_and_vendor_bundles` and
  `t/2165-jawn-web-a4-five-slices-9.t`.
### A7 fourth five slices landed 2026-12-24

- **A7 Canvas line dash pattern and offset state landed 2026-12-24:** `src/canvas.rs` adds `dash`/`dash_offset` state to `Canvas2D` and the saved state stack, with `set_line_dash` (rejects non-finite/negative segments, repeats an odd list once, empty clears), `line_dash`, `set_line_dash_offset`/`line_dash_offset`, the `__jawn_canvas_set_line_dash`/`__jawn_canvas_set_line_dash_offset` host functions and the `setLineDash`/`getLineDash`/`lineDashOffset` shim. Tests: `canvas_line_dash_validates_odd_repeats_clears_and_offset` and `t/2161-jawn-web-a7-slices-4.t`.
- **A7 WebAudio stereo panner node landed 2026-12-24:** `src/audio.rs` adds `NodeKind::StereoPanner` with equal-power `stereo_pan_gains` (clamped -1..=1), `create_stereo_panner`/`set_pan`/`pan`, the `__jawn_audio_create_stereo_panner`/`__jawn_audio_set_pan` hosts and the `createStereoPanner` shim with an AudioParam-like `pan`; the mono graph passes panner input through until a stereo-aware render applies the gains. Tests: `audio_stereo_panner_gains_clamp_and_node_round_trip` and `t/2161-jawn-web-a7-slices-4.t`.
- **A7 WebGL scissor box and color mask state landed 2026-12-24:** `src/webgl.rs` adds a scissor rectangle, scissor-test flag and RGBA color write mask with validating `set_scissor`/`scissor`/`set_scissor_test`/`set_color_mask`/`color_mask`, wires `GL_SCISSOR_TEST` into enable/disable, adds `__jawn_webgl_scissor`/`__jawn_webgl_color_mask` hosts and the `scissor`/`colorMask` shim methods. Tests: `webgl_scissor_and_color_mask_state_validate_and_round_trip` and `t/2161-jawn-web-a7-slices-4.t`.

### jawn-web desktop engine entry landed 2026-12-25

**jawn-web desktop engine entry landed 2026-12-25 (job 00000246):** the own
`jawn-web` engine joined the desktop registry (`ENGINES` in
`desktop/jawnos_desktop/engine.py`) beside `qt`/`webkit`, off by default and
never chosen by `auto`. Availability and the JS-backend record are probed from
the staged `perl/web/jawn-web` host (`--capabilities`; `JAWNOS_JAWN_WEB`
overrides the path), both panels offer the engine, and
`declared_capabilities("jawn-web")` declares the honest floor (no native
RTC/capture transport, guard-only service workers, bridge/profiles/downloads/
webauthn present) so the page applies the section 4 degradations. The launcher
accepts `--engine jawn-web` (and `jawnweb`/`jawn_web`) and dispatches to the
`jawn_web_shell` adapter (job 00000248). Tests:
`desktop/tests/test_jawn_web_runtime.py`, `t/187-desktop-engines.t`,
`t/2118-jawn-web-a47-wiring.t`. The real-Manager load on the laptop and the
compositor content-view work remain jobs 00000249–00000251.

### jawn-web desktop shell adapter landed 2026-12-25

**jawn-web desktop shell adapter landed 2026-12-25 (job 00000248):**
`desktop/jawnos_desktop/jawn_web_shell.py` hosts the jawn-web Manager view for
`jawnos-desktop --engine jawn-web`: it fetches the page through the desktop's
ticket session (`qt_shell.ticket_candidates`/`manager_url`), serves it to the
staged `perl/web/jawn-web host` process through a loopback HTTP+WebSocket
proxy carrying the session cookie and rewritten Origin/Referer, and injects
the marker, capability record, section 4 RTC/mediaDevices shim withdrawal
and the `window.webkit.messageHandlers` bridge shim. `BridgeActions` answers
the house bridge from `bridge.py`/`native_windows.py`/`native_apps.py`. The
embedding path was initially a Wayland toplevel only; the 2026-12-28 X11 host
and Qt control panel (`jawn_web_panel.py`) now also load it on the laptop's
XFCE/X11 and give it the same panel/tray as the Qt and GTK engines (see
`docs/webengine-interface.md`). Switching back to qt/webkit is a
settings/flag change. Tests:
`desktop/tests/test_jawn_web_shell.py`, `t/2175-jawn-web-desktop-shell.t`.

- **A7 media loop and default playback rate landed 2026-12-24:** `src/media.rs` adds `loop_playback`/`default_playback_rate` state on `MediaElement` with `set_loop`/`is_looping`/`set_default_playback_rate`/`default_playback_rate`, wraps playback at the duration instead of ending while looping (non-loop end behavior unchanged), adds `__jawn_media_set_loop`/`__jawn_media_set_default_rate` hosts and `loop`/`defaultPlaybackRate` shim properties. Tests: `media_loop_wraps_at_end_and_default_rate_is_stored` and `t/2161-jawn-web-a7-slices-4.t`.
- **A7 RTC data channel reliability configuration landed 2026-12-24:** `src/rtc.rs` adds `DataChannelReliability` (`ordered`/`from_ordered`/`default`, `max_retransmits`, `max_packet_life_time_ms`, `protocol`) with `validate()` enforcing the WebRTC mutual exclusion of retransmit and lifetime options via `RtcError::InvalidConfiguration`, and records the init fields on `RtcDataChannel`. Tests: `rtc_data_channel_reliability_validates_and_defaults` and `t/2161-jawn-web-a7-slices-4.t`.

### A4 next five slices 10 landed 2026-12-25

- **A4.6 jawnjs async/await runtime landed 2026-12-25:** `src/ast.rs` adds
  `Expr::Await`; `src/parser.rs` parses `await` operands inside async function
  and arrow bodies; `src/runtime.rs` marks `UserFn` async, returns a Promise
  from every async call, unwraps a settled awaited promise, propagates a
  rejection as a throw (catchable by `try`/`catch`), pumps queued jobs while a
  promise is pending, and keeps the instruction/time budgets running across
  the pumped turns (job 00000052). Tests:
  `async_functions_await_values_and_propagate_rejections` and
  `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.6 jawnjs await and class/async syntax breadth landed 2026-12-25:**
  `src/parser.rs`/`src/ast.rs`/`src/runtime.rs` add async function expressions
  and arrows, async object and class methods, class expressions, instance and
  static class fields (initializers evaluated per instance/static at class
  creation), private `#x` fields through the lexer, generator function/method
  declarations with `yield`, and labeled statements with `break`/`continue`
  labels (job 00000071). Tests:
  `class_async_fields_expressions_and_generator_syntax` and
  `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.6 jawnjs Symbol, WeakMap/WeakSet and BigInt landed 2026-12-25:**
  `Value` adds `Symbol(id, description)` and `BigInt(i128)`, `typeof` reports
  `symbol`/`bigint`, `Symbol`/`Symbol.for`/`Symbol.keyFor` and the well-known
  symbols install, `WeakMap`/`WeakSet` store object-keyed entries with
  `set`/`get`/`has`/`delete`/`add` and refuse non-object keys, `BigInt()`
  converts strings/numbers, BigInt literals (`10n`, radix forms and `_`
  separators) lex, `+`/`==`/`===` handle BigInt, and the jawn-web seam carries
  the textual form across (job 00000074). Tests:
  `symbol_weak_collections_and_bigint_work` and
  `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.6 jawnjs house WebUI parse/run harness landed 2026-12-25:** the corpus
  report is now 353/364 files (347/347 hand-written house files, 0 house
  failures) and the runtime probe 94/94; a new
  `engine/crates/jawn-web/tests/a4_house_smoke.rs` parses representative
  manager boot, Clock and form-helper scripts and loads the Clock helpers and
  manager boot index under the DOM/native-jQuery shims on jawnjs; the native
  jQuery shim gains `.ready` (job 00000077). Tests:
  `representative_house_scripts_parse_on_jawnjs`,
  `representative_house_scripts_load_under_the_jawn_web_shims`,
  `t/2163-jawnjs-house-js.t` and `t/2166-jawn-web-a4-five-slices-10.t`.
- **A4.5 host-boundary audit for newer host surfaces landed 2026-12-25:**
  `src/hardening.rs` adds `guard_host` (re-entrancy guard, bounded argument
  count, NUL/oversized string and non-finite number refusal) and every
  `__jawn_*` registration in XHR/fetch, canvas, media/audio/RTC, WebAuthn,
  URL/history/clipboard/encoding, IndexedDB/Cache Storage/Service Worker and
  trust now registers through it (264 registrations across 15 files). Tests:
  `every_audited_surface_registers_guarded_host_functions`,
  `guard_host_enforces_size_finite_arity_and_reentrancy` and
  `t/2166-jawn-web-a4-five-slices-10.t`.

### A4.6 jawnjs async suspension and generator runtime landed 2026-12-25

- **A4.6 jawnjs async suspension and generator runtime landed 2026-12-25:**
  `src/runtime_suspend.rs` adds a continuation/CPS execution layer for
  functions containing `await` or `yield`: an async function runs
  synchronously to its first `await`, returns a pending promise, attaches a
  promise reaction, and resumes on a later drain/host turn without pumping the
  job queue or throwing when the promise is not yet settled; rejections resume
  as catchable throws and instruction/time budgets keep ticking on every
  resumed slice. Generators return a generator object with
  `next`/`return`/`throw`, resume values into `yield`, and carry `try`/`finally`
  and loop control flow through the same continuations; template
  interpolation inherits the async/generator context; generator objects are
  counted in heap bytes and kept conservative in the mark/sweep GC.
  `examples/runtime_probe.rs` adds generator, resume-value, caught-throw and
  synchronous-await probes (90/90). Tests:
  `async_await_suspends_until_a_later_host_turn`,
  `async_await_in_loops_and_budgets_across_turns`,
  `generators_yield_next_return_and_throw_flow`,
  `generator_loop_budget_is_enforced_across_next_calls` and
  `t/2169-jawnjs-async-generator.t` (job 00000236). Async generators and
  `yield*` delegation are tracked as **00000261**.

### A4.6 jawnjs async generators and yield* delegation landed 2026-12-25

- **A4.6 jawnjs async generators and yield* delegation landed 2026-12-25:**
  `src/ast.rs`/`src/parser.rs` distinguish `yield*` as `Expr::YieldStar`.
  `src/runtime_suspend.rs` delegates `yield*` over generator/custom iterator
  objects (`next`/`return`/`throw` and resume values, awaiting a promise
  result from an async iterator) and over array/string/collection values;
  `GeneratorState` records `is_async`, and async generator
  `next`/`return`/`throw` return promises resolving `{value, done}` (awaiting
  yielded promises and internal `await`, rejecting on uncaught throw, running
  `finally` on return). Budgets keep ticking across resumed slices.
  `examples/runtime_probe.rs` adds `yield*` delegation/array and
  async-generator probes (94/94). Tests:
  `yield_star_delegates_values_return_and_throw`,
  `async_generators_await_yield_and_return_promises`,
  `async_generator_yield_star_delegation_and_budget` and
  `t/2174-jawnjs-async-yieldstar.t` (job 00000261). `for await...of` and
  `Symbol.asyncIterator` are tracked as **00000263**.

### A4.6 jawnjs for-await-of and async iterator protocol landed 2026-12-25

- **A4.6 jawnjs for-await-of and async iterator protocol landed 2026-12-25
  (job 00000263):** `for await (x of iterable)` parses only inside async
  functions (`for await` outside an async function and `for await (… in …)` are
  syntax errors via `ForEachKind::OfAwait`). The CPS loop awaits each `next()`
  result (promise or plain), awaits yielded/sync values, prefers
  `Symbol.asyncIterator` and falls back to `Symbol.iterator`, native
  arrays/strings/Sets/Maps and `for_each_values`; `break`/`return`/`throw` close
  the iterator with an awaited `return()`, and budgets tick each step. Sync
  generators expose `Symbol.iterator` and async generators expose
  `Symbol.asyncIterator`, each returning the generator itself. Tests:
  `for_await_iterates_async_generators_and_async_iterables`,
  `for_await_closes_iterator_on_break_throw_and_return`,
  `for_await_parses_only_in_async_and_honours_budgets`; probes:
  `for_await_syntax`, `async_iterator_hooks` (102/102).

### A4.6/A4.5 five slices landed 2026-12-25

- **A4.6 jawnjs ES modules landed 2026-12-25 (job 00000053):** parser and AST
  support static `import`/`export` (default, named, namespace, re-export,
  `export *`) and dynamic `import()`; `Runtime::set_module_loader` /
  `eval_module` evaluate a module graph through the `ModuleLoader` seam with
  live bindings, namespaces, cycles, error containment and the jawn-web module
  limits (64 modules, depth 16). Tests:
  `modules_import_export_live_bindings_and_namespaces` and
  `modules_reexports_cycles_dynamic_import_and_containment`.
- **A4.6 jawnjs class private fields and static semantics landed 2026-12-25
  (job 00000237):** per-class private brands isolate `#` fields/methods/getters;
  instance fields initialize at the start of a base constructor and after
  `super()` in a derived constructor; generator methods carry private brands.
  Tests: `class_private_fields_methods_and_getters_are_isolated_per_class`,
  `class_field_init_order_and_generators_use_private_brands`.
- **A4.6 jawnjs vendor and dos parse follow-ups landed 2026-12-25 (job 00000238):**
  computed object methods/accessors, mixed destructuring declarations, logical
  assignment operators and `ParseOptions::vendor_bundle()`; `parse_corpus`
  reports 361/364 parsed and three documented exclusions with reasons
  (`pdf.min.js` destructuring assignment; `pdf.worker.min.js` and
  `three.min.js` computed class member names).
- **A4.6 jawnjs house WebUI full-page smoke expansion landed 2026-12-25
  (job 00000239):** `a4_house_smoke.rs` parses 26 representative scripts and
  loads form helpers plus universal pages under the DOM/native-jQuery shims on
  `jawnjs` with 0 unexplained failures.
- **A4.5/A4.7 per-machine runtime measurements landed 2026-12-25 (job 00000058):**
  `measure_page`/preload report fps, idle CPU, PSS, idle wakeup and animation
  frames; the dev/Laptop/phone `jawnjs` and `none` rows are in
  `docs/compositor-backed-engine.md` §5.

### A4.10.0 jawnjs REPL support landed 2026-12-25

- **A4.10.0 jawnjs REPL support landed 2026-12-25 (claim 00000066):**
  `Runtime::inspect` / `inspect_with_limits` prints values with quoted strings,
  arrays, objects, Map/Set/Weak collections, Date/RegExp/Promise/functions,
  accessors, cycles, and depth/item/character caps. `ConsoleLevel` and
  `ConsoleLine` with `take_console_entries`/`take_console_lines`,
  `clear_console_lines`, `set_console_limits`, `console_dropped`, and
  `console.info`/`warn`/`error`/`debug` give a REPL a bounded, drainable
  console. `interrupt_handle`/`interrupt`/`clear_interrupt`/`is_interrupted`
  and a `tick` check stop the current eval with `script interrupted` while
  globals persist. `JsError` gains `line`, `column`, `incomplete`,
  `with_location`, `with_incomplete` and `is_incomplete`; the lexer adds
  `TokenSpan`/`tokenize_with_spans` with column tracking, the parser adds
  `new_with_spans`/`error_at_token` and marks end-of-input failures incomplete
  (a nested EOF statement is now an incomplete-input error).
  `examples/runtime_probe.rs` adds six rows (100/100). Tests:
  `inspect_formats_values_collections_cycles_and_caps`,
  `console_levels_drain_and_limits_hold`,
  `interrupt_stops_the_current_eval_and_keeps_globals`,
  `parse_errors_carry_location_and_incomplete_input` and
  `t/2182-jawnjs-console-repl.t`.
### A4.6/A4.4 real Manager page fixes landed 2026-12-25 (jobs 00000270, 00000271)

- **A4.6 jawnjs real Manager page fixes landed 2026-12-25 (job 00000270):**
  `src/runtime.rs` hoists `var` bindings to their function/module/global scope
  (`collect_var_names`, `var_scope`/`var_env`) so an assignment before a trailing
  `var` keeps its value and a `catch` block's `var` binds in the enclosing
  function; `src/lexer.rs` allows a regex literal after a `)` closing an
  `if`/`while`/`for` head; `src/dom_bindings.rs` builds `element.style` from a
  `styleProto` with camelCase accessors (jawnjs has no `Proxy`) and merges
  `userAgent`/`language`/`platform` into an existing `navigator` shim. The
  vendored `public/js/jquery.js` + `jquery-ui.js` load under jawnjs. Tests:
  `var_declarations_hoist_to_their_function_scope`,
  `regex_literal_may_start_a_statement_after_a_control_flow_head`,
  `slash_after_an_expression_is_division_not_a_regex`, `jquery_ui_loads_under_jawnjs`
  and `t/2177-jawnjs-real-manager-fixes.t`.
- **A4.6 house parse budget covers the real Manager bundle landed 2026-12-25
  (job 00000271):** `ParseOptions::house()` is 8 MB / 2,000,000 tokens (the real
  Manager bundle is ~3.4 MB / ~1.01M tokens); `Parser::err` names the token
  index and source line/column; `src/watchdog.rs` no longer classifies a parse-budget refusal as a
  watchdog stop and `src/scripts.rs` appends the real error to a watchdog
  failure. Tests: `house_parse_budget_covers_the_real_manager_bundle`,
  `parse_budget_errors_are_not_watchdog_stops`, `scripts/jawn_web_harness.pl`
  row `real_manager_js`.

### A4.4 Guide companion on jawn-web and the compositor landed 2026-12-25 (job 00000283)

- **A4.6 jawnjs real-page gaps fixed for the Guide companion:**
  `src/runtime.rs` treats computed string keys starting with `#`
  (`obj['#thejawn_companion']`) as ordinary properties (the private-name error
  now fires only for unrewritten `MemberProp::Named("#...")`), parses negative
  numbers in `JSON.parse` (the `getBoundingClientRect` JSON), implements
  `RegExp.prototype.exec`/`test` `lastIndex` advance for `g`/`y` regexes (the
  `persona_canvas.js` path-bbox loop), resets the step budget in
  `call_global`/`drain_jobs`, and makes `String.prototype.toString`/`valueOf`
  return the string; `src/regex.rs` parses the `y` flag.
- **A4.3/A4.6 jawn-web shims and limits for the real Manager page:**
  `src/dom_bindings.rs` exposes `getComputedStyle().getPropertyValue` (kebab
  and `--custom` names), `document.elementFromPoint`/`elementsFromPoint`
  (host hit test over `Dom::element_at_point`), and the `hidden` attribute as
  UA `display:none`; `src/style.rs`/`src/layout.rs` resolve `height: N%`
  against the containing block, keep a fixed height from growing to
  overflowing children, include `Position::Fixed` in positioned containing
  blocks and anchor fixed boxes to the viewport; `src/timers.rs` makes
  `clearTimeout(0/null/NaN)` and `cancelAnimationFrame(0)` no-ops;
  `src/runtime.rs`/`src/jawnjs_backend.rs` add
  `JsRuntime::collect_garbage`/`set_heap_objects` and `src/lib.rs`/
  `src/scripts.rs` collect garbage at script and pump turn boundaries;
  `src/policy.rs` raises first-party budgets (500M steps / 30 s per script /
  120 s per turn / 2,000,000 heap objects) for the real bundle. On the table
  the full Manager page runs with 0 script failures and the companion boots,
  attaches its 72x86 canvas and paints (`alpha=4936`). Tests:
  `global_regexp_exec_and_test_advance_last_index`,
  `each_top_level_turn_gets_a_fresh_step_budget`,
  `string_to_string_and_value_of_return_the_string`,
  `get_computed_style_offers_get_property_value_and_custom_properties`,
  `elements_from_point_returns_the_hit_stack`,
  `hidden_attribute_maps_to_display_none`,
  `percentage_and_fixed_heights_hold_the_companion_box`,
  `clearing_a_never_set_timer_is_a_noop`.
## A7 breadth and compatibility harness landed 2026-12-25 (jobs 00000218-00000221, 00000223)

- **A7 WebAudio compressor, convolver, channel merge/split and spatial panner
  landed 2026-12-25:** `src/audio.rs` adds `DynamicsCompressor` (threshold,
  knee, ratio, attack/release with an envelope follower), `Convolver`
  (impulse `AudioBuffer` with bounded history and normalisation),
  `ChannelMerger`/`ChannelSplitter` (1..=32 channels),
  `Panner` (spatial position, equal-power azimuth and distance attenuation),
  `render_stereo` is stereo-aware through gain/analyser/wave-shaper/panner and
  channel nodes so `StereoPannerNode` gains apply per channel, hosts
  `__jawn_audio_create_compressor` + parameter hosts,
  `__jawn_audio_create_convolver`/`_convolver_buffer`,
  `__jawn_audio_create_channel_merger`/`_splitter`,
  `__jawn_audio_create_panner`/`__jawn_audio_panner_position`, and shim
  `createDynamicsCompressor`/`createConvolver`/`createChannelMerger`/
  `createChannelSplitter`/`createPanner`; `OfflineAudioContext` is tracked.
  Tests: `audio_dynamics_compressor_attenuates_and_round_trips`,
  `audio_convolver_impulse_and_host_seam`,
  `audio_channel_merger_splitter_and_panner_nodes`,
  `audio_stereo_panner_applies_gains_in_stereo_render`,
  `audio_new_nodes_host_functions_and_shim_cross_the_seam`.
- **A7 media default-rate state JSON, cue rendering and remaining events
  landed 2026-12-25:** `src/media.rs` adds `LoadedData`, `DurationChange`,
  `CanPlayThrough`, `Waiting`, `Stalled`, `Suspend`, `Abort`, `Emptied` and
  `Progress` to `MediaEvent` (dispatch on load/seek/abort/suspend),
  `defaultPlaybackRate` and the seam `codec` in the state/frame JSON and
  `SinkFrame`, `MediaHub::active_cue_lines` for overlay cue rendering,
  `__jawn_media_active_cue_lines`/`__jawn_media_abort`/`__jawn_media_suspend`
  hosts and the shim's `activeCues`/event handlers. Tests:
  `media_remaining_events_dispatch_in_order`,
  `media_default_rate_cues_and_state_json`,
  `media_sink_frame_reports_codec_and_rate`,
  `media_cue_and_event_host_functions_cross_the_seam`.
- **A7 RTC reliability wiring, DTMF sender and transport seam landed
  2026-12-25:** `src/rtc.rs` adds
  `create_data_channel_with_reliability` and host
  `__jawn_rtc_create_data_channel_reliable` so the shim's `createDataChannel`
  forwards `maxRetransmits`/`maxPacketLifeTime`/`protocol` (invalid
  configurations refused), a DTMF sender (`DtmfSender`,
  `create_dtmf_sender`/`insert_dtmf`/`take_dtmf_tones`,
  `__jawn_rtc_create_dtmf_sender`/`__jawn_rtc_insert_dtmf`/
  `__jawn_rtc_take_dtmf_tones`, shim `createDTMFSender`), channel reliability
  in the channel state JSON, and the `RtcTransport` seam with
  `RecordingRtcTransport`. Tests:
  `rtc_reliability_reaches_create_data_channel_host_and_shim`,
  `rtc_dtmf_sender_validates_and_queues_tones`,
  `rtc_native_transport_seam_records_sends`,
  `rtc_stats_and_dtmf_host_functions_cross_the_seam`.
- **A7 WebGL stencil, polygon offset and line width landed 2026-12-25:**
  `src/webgl.rs` adds stencil state (`stencilFunc`/`stencilOp`/`stencilMask`/
  `clearStencil` and a per-pixel stencil buffer applied in the raster),
  `polygonOffset` (depth offset when `GL_POLYGON_OFFSET_FILL` is enabled) and
  `lineWidth`, with hosts `__jawn_webgl_stencil_func`/`_stencil_op`/
  `_stencil_mask`/`_clear_stencil`/`_polygon_offset`/`_line_width` and shim
  methods; the module doc records the WebGL2 entry points and the software
  raster seam. Tests:
  `webgl_stencil_func_ops_mask_and_clear_state`,
  `webgl_stencil_test_masks_pixels_in_raster`,
  `webgl_polygon_offset_and_line_width_state_validate`,
  `webgl_stencil_offset_line_width_hosts_and_shim_cross_the_seam`.
- **A7 compatibility harness runtime pages landed 2026-12-25:**
  `engine/crates/jawn-web/tests/a7_compat_harness.rs` boots one runtime page
  per A7 matrix row (canvas2d, webgl, rtc_datachannel, get_user_media, mse,
  webaudio) on `jawnjs`, reports PASS/FAIL/SHIM-NEEDED against the reference
  oracle table and records `get_user_media` as SHIM-NEEDED (host grant);
  `scripts/jawn_web_harness.pl` adds the six `a7_*` rows and the `a7_matrix`
  cargo run. Tests: `a7_compat_matrix_rows_report_pass_or_shim` and
  `t/2181-jawn-web-a7-testing-next5.t`.
- **A4.10.1 jawnjs REPL driver landed 2026-12-25 (job 00000289):**
  `engine/crates/jawnjs/src/repl.rs` adds `Repl` (a persistent runtime plus a
  pending-input buffer) and `ReplTurn`/`ReplError`: `evaluate` continues an
  incomplete line (`JsError::is_incomplete`), returns the inspected completion
  value and the console lines drained with their levels and dropped count,
  names parse errors with line/column (`ReplError::text`), caps input and
  console output, and exposes the shared interrupt handle for a runaway eval
  while globals persist. `examples/jawnjs_repl.rs` is the stdin prompt; the
  crate exports `Repl`/`ReplTurn`/`ReplError` from `lib.rs` and
  `examples/runtime_probe.rs` adds four rows (106/106). Tests:
  `repl_evaluates_lines_and_keeps_globals`, `repl_continues_incomplete_input`,
  `repl_drains_console_levels_and_reports_dropped`,
  `repl_interrupt_stops_runaway_eval_and_keeps_globals`,
  `repl_reports_located_syntax_errors_and_keeps_running`,
  `repl_caps_input_and_clears_pending` and `repl_inspect_limits_bound_output`;
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.2 jawn-web console seam landed 2026-12-25 (job 00000290):**
  `JsRuntime` gains `inspect`, `take_console_entries` (with
  `JsConsoleLine`/`JsConsoleLevel`) and `interrupt_handle`, and `JsError` gains
  `line`/`column`/`incomplete`; `JawnJsRuntime` maps them over
  `SharedRuntime`. `engine/crates/jawn-web-net/src/console.rs` drives a console
  over any runtime (`Console`, `ConsoleTurn`, `ConsoleError`),
  `Page::console_eval` + `PagePolicy::allows_console_for` gate it to a
  first-party page on its http(s) origin, and the `jawn-web-console` binary
  runs it on stdin. Tests: `engine/crates/jawn-web/tests/a410_console.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.3 Terminal JS console mode landed 2026-12-25 (job 00000291):**
  `jawnjs` admits a page console host (`__jawn_console_eval`,
  `__jawn_console_reset`) only for a first-party page (`Page::run_page` ->
  `set_console_admission`); the Manager Terminal adds a JS console view that
  evaluates lines through the host or a page-eval fallback and renders the
  inspected value, console output and located errors. Tests:
  `engine/crates/jawn-web/tests/a410_console.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.4 console policy and capability gate landed 2026-12-25 (job
  00000292):** `PagePolicy::{console_origins, allow_console_origin}` pin the
  origin(s) a first-party page may open the JS console on, and the
  `jawn-web --capabilities-json` record reports `"console"` true only on a
  `jawnjs` build (`console_capable`). The Terminal help topic covers the JS
  console view. Tests: `engine/crates/jawn-web/tests/a410_console.rs` and
  `t/2185-jawnjs-repl-terminal-console.t`.

- **A4.10.5 A4.10 exit tests, measurements and docs landed 2026-12-25 (job
  00000293):** the A4.10 exit is pinned as tests (first-party console with
  inspection, continuation, console drain and interrupt; untrusted/off-origin
  refusal; located errors) and console/page rows are recorded for box, laptop
  and phone in `docs/compositor-backed-engine.md` §5.

- **A4.10.6 pty-backed Terminal JS console session landed 2026-12-25 (job
  00000305):** `scripts/build_web.pl` stages `perl/web/jawn-web-console`;
  the Terminal starts it as a `kind => 'js'` pty session from the JawnJS
  console button in the settings panel (and reattaches it from the Open
  sessions list), with the `jawnjs>` prompt drawn in the Shell view.
  Tests: `t/2109-web-engine-build.t` and
  `t/2185-jawnjs-repl-terminal-console.t`.

## A3 CSS breadth landed 2026-12-25 (job 00000303)

- **A3 CSS breadth landed 2026-12-25 (job 00000303):** `src/style.rs` parses
  `object-fit` (fill/contain/cover/none/scale-down), `object-position`,
  `background-clip` (border-box/padding-box/content-box), `tab-size` (number
  or length) and `hyphens` (manual/none); `src/layout.rs` paints replaced
  elements through `object_fit_rect`, clips the background colour to the
  chosen box, and expands/strips text via `styled_inline_text`; `src/text.rs`
  adds `expand_tabs`. Tests:
  `parses_object_fit_object_position_background_clip_tab_size_and_hyphens`,
  `layout_places_replaced_elements_with_object_fit_and_position`,
  `layout_clips_background_to_the_selected_box`,
  `layout_expands_tabs_with_tab_size_in_measure_and_paint`,
  `layout_hyphens_none_disables_soft_hyphen_breaks` and
  `t/2186-jawn-web-a3-css-breadth.t`.
- **Thumb-scale engine parity landed 2026-12-28 (slice 00000599):** a live
  parity render of the fixed `*_thumb` scale on the table (32/40/50/200px
  boxes and 3/6/9/12px corners from `--jawnos-corner`) matched Qt WebEngine
  6.12 (PySide6) and WebKitGTK 2.54.2 once four gaps were closed: `style.rs`
  resolves a custom property whose value is another `var()`
  (`--jawnos-corner: var(--corner_radius, 12px)`), accepts `calc()` in
  `border-radius` (`parse_radius_token` through `parse_length_unit`) and
  splits a radius declaration on top-level whitespace so
  `calc(12px * .25)` stays one token; `css.rs` splits selector lists with
  `split_top_level` so commas inside `:where(...)` no longer leak
  `img[class*="thumb"]` as a two-class top-level selector; `layout.rs`
  centres an `object-fit: cover` crop when the drawn rectangle is larger than
  the box (negative spare) and passes the content's inner radii to
  `jawn-ui`'s new `Node::clip_radii`/`rounded_row_insets` rounded clip so the
  picture itself is masked inside the rounded border. Tests:
  `t/2263-jawn-web-thumb-parity.t` and crate tests
  `parses_border_radius`,
  `layout_places_replaced_elements_with_object_fit_and_position`,
  `selector_lists_keep_functional_pseudo_arguments_whole` and
  `rounded_clip_masks_an_image_corner`.
- **jawn-web live host dynamic chunks landed 2026-12-29 (slice 00000623):**
  the live `jawn-web host` loop (`engine/crates/jawn-web/src/bin/jawn_web.rs`)
  and the isolated content process's `pump_document`
  (`engine/crates/jawn-web-host/src/content_process.rs`) now call
  `Page::pump_page` each JS turn instead of only `pump_async_at`. `pump_page`
  pumps async work, then dynamic `<script>`/stylesheet assets, and loops again
  while those assets touched the page so a loaded script's `onload` promise
  (the lazy chunk mount and `console_router.js`) and its timers drain in the
  same turn. Before this, dynamically injected scripts were never fetched in
  the live host: the console router waited on an `onload` that never fired and
  every later console command (`webuiDiag`, `webuiDom`, `startMenu`) was
  dropped, so start menu toggles and live page diagnostics were silent on the
  Manager page. Tests: `pump_page_drains_async_work_started_by_a_dynamic_script`
  and `t/2267-jawn-web-host-dynamic-chunks.t`.
- **jawn-web DOM replaceChild for the start menu landed 2026-12-29 (slice 00000623):**
  the live check after the dynamic-chunk pump exposed the next start-menu
  blocker: `startMenuRender` calls jQuery's `replaceWith`, and external jQuery
  ends in `parent.replaceChild(e, this)`. `dom_bindings.rs` implemented
  `replaceWith` but not `replaceChild`, so the menu XHR callback threw
  `replaceChild is not a function` and never showed the panel. The DOM shim
  now implements `replaceChild(child, oldChild)` (expanding a DocumentFragment
  in order, inserting before the old child and removing it). Tests:
  `jawnjs_replace_child_swaps_in_a_fragment` and
  `t/2268-jawn-web-dom-replace-child.t`.
- **jawnjs Array.prototype.sort/splice properties and createElementNS landed 2026-12-29 (slice 00000623):**
  external jQuery's `uniqueSort` captures `Array.prototype.sort` and `splice`
  at load, and jawnjs only synthesized them in method-call position
  (`typeof [].sort` was undefined), so `startMenuSort` stopped on
  `sort is not a function`. Both are now real native functions generic over
  array-like objects. `document.createElementNS` is exposed beside
  `createElement` with a `namespaceURI` for the companion face SVG. Tests:
  `t/2269-jawnjs-array-proto-sort.t`.
## A9/A10/A11 exit and seam slices landed 2026-12-26 (jobs 00000326, 00000327, 00000329, 00000330, 00000333)

- **A9.3 accessibility exit checks landed (job 00000326):** the A9 exit is
  pinned as executable tests in
  `engine/crates/jawn-web/tests/a9_accessibility_exit.rs` — the tree from a
  live `Page` (document title, heading, link, search box, checkbox, disabled
  button), the AT-SPI snapshot JSON (role names `document web`/`push
  button`/`entry`/`link`, interfaces `component`/`action`/`text`,
  `editabletext`, `hyperlink`, states `required`/`showing`/`checked`, stable
  handles starting at 1), the handle-indexed walker (parent/children/path,
  `focus`/`activate` against the live DOM, disabled and unknown handles
  refused), the Android snapshot (`android.widget.EditText`/`Button`,
  clickable/editable/checkable/checked/enabled false) and keyboard focus
  navigation (`focusable_nodes`/`next_focusable` skipping the disabled
  button). `lib.rs` re-exports `focus_accessibility_node`,
  `activate_accessibility_node`, `AtspiEntry` and `AtspiWalker` for the host
  shells. Measured: box `cargo test -p jawn-web --test a9_accessibility_exit`
  4 passed; the laptop and phone rows and the live session D-Bus AT-SPI
  connection remain job 00000324/A9.1 and 00000325/A9.2 (not yet
  measured; the bridge is the model only).
- **A9.2 Android live-provider contract and on-device gap recorded 2026-12-26 (job 00000325, partial):** on the connected SM-S721W (Android 17) over laptop `adb`, build 1554 / 0.118.556 has `JawnNativeWebActivity` resumed, but a `uiautomator dump` of the SurfaceView host is ~1.5 KB with no page nodes: the Kotlin `AccessibilityNodeProvider` in the app shell (`~/jawnos-app`) is not yet consuming the bridge, so TalkBack sees no virtual tree (the live bridge stays model/contract only). The Rust FFI snapshot in `engine/crates/jawn-web-android` carries what that provider needs — Android widget `class`, current `value`/text, `description`, `children`, heading `level` and a `scrollable` flag — via `accessibility::snapshot_json`/`node_json` (`src/accessibility.rs`), and `jawn_web_android_accessibility_json` serves the rich snapshot (`src/abi.rs`); action constants decode Click/SetText/ScrollForward/ScrollBackward/Focus/ClearFocus. Tests: 3 new contract/escape/action unit tests plus the 11 existing `jawn-web-android` parity/five-slices integration tests pass (`cargo test -p jawn-web-android`). Remaining for job 00000325: the Kotlin `AccessibilityNodeProvider` + `performAction` wiring in `~/jawnos-app`, FFI/host rebase with the Android host-fixes effort, and TalkBack/IME verification.
- **A10.1 harness rows closed (job 00000327):** `scripts/jawn_web_harness.pl`
  no longer reports `UNKNOWN` on any row; the six rows that read `UNKNOWN` on
  `jawnjs` (`error_containment`, `jawnjs_runtime`, `shim_parse`,
  `real_page_check`, `jquery_native`, `real_manager_js`) now carry the
  recorded `PASS` from the `--run` result on the dev box (2026-12-25, all
  twelve jawnjs rows PASS; `a7_get_user_media` stays a recorded host-grant
  `SHIM-NEEDED`, `none` rows stay `SHIM-NEEDED` by design). The listing also
  had a `printf` argument mismatch (one `%-12s` too many for the row and the
  verify line) that printed `Missing argument in printf` — fixed in the same
  change.
- **A10.1 harness rows on the table hardware (2026-12-27):**
  `perl scripts/jawn_web_harness.pl --run` on the table (Manjaro, Wayland
  session, `~/jawnos` at v0.1.7592) reported the same verdicts as the dev box:
  21 of 22 `jawnjs` rows PASS (`a7_get_user_media` the only recorded host-grant
  `SHIM-NEEDED`), `runtime_seam`/`hardening`/`backend_wiring` PASS on `none`
  with the other `none` rows `SHIM-NEEDED` by design, no `UNKNOWN` rows and no
  failed rows.
- **A10.3 legacy fallback policy (job 00000329):** the per-row fallback
  selection is recorded in `docs/compositor-backed-engine.md` §6 (Risks and
  open questions) and in this document's matrix reading: Qt WebEngine stays
  the desktop fallback, WebKitGTK the second desktop fallback, Android WebView
  the phone fallback, `jawn-video`/`jawn-audio` behind the seam for media,
  the Office vendor code the remaining legacy content view; a row moves off
  its fallback only when its harness row is `PASS` on that machine.
- **A11.1 engine seam capability report (job 00000330):**
  `desktop/jawnos_desktop/engine.py` `jawn_web_capabilities` now carries the
  host's own `capabilities`/`reserved`/`console` fields through, and
  `jawn_web_feature_report` turns the parsed record into per-feature
  `{feature, available, reason}` rows (`host`, `js_runtime`, `console`,
  `threads`) with a named reason for a partial or missing build;
  `declared_capabilities("jawn-web", host_record)` raises the `console`/
  `threads` floor only where the staged host reports them, and
  `jawn_web_shell.probe_facts` reports the feature rows. Pure tests:
  `desktop/tests/test_jawn_web_runtime.py`
  (`test_feature_report_reads_the_hosts_own_record`,
  `test_declared_capabilities_raise_from_the_host_record_only`).
- **A11.4 re-baseline (job 00000333):** the A-slice estimate in
  `docs/compositor-backed-engine.md` (Remaining `jawn-web` build slices,
  written 2026-12-23) is re-baselined from the measured burn — 239 engine
  commits and 151k lines in ~55.5 h from v0.1.6918, 154 board jobs done —
  with ~35–45 agent-weeks remaining and a 3–6 week (8–12 if A6/A8 stalls)
  completion range instead of the original 10–13 months.
- **A11.5 seam capability/degradation report from the real staged host (job 00000315, 2027-01-02):**
  on dev the staged `perl/web/jawn-web` answers `--capabilities` with `jsBackends`
  `[none, jawnjs]`, `auto` `jawnjs`, `reserved` `[v8]`, `capabilities` `[threads]` and
  `console` true; `engine.probe_jawn_web` turns that into the `jawn_web_feature_report`
  rows (`host`, `js_runtime` selected `jawnjs`, `console`, `threads` — all available)
  and the `declared_capabilities('jawn-web', record)` floor: `bridge`, `console`,
  `downloads`, `profiles`, `threads`, `webauthn` true; `rtc`, `getUserMedia`,
  `displayCapture`, `serviceWorkers`, `virtualScreen` false. `degradation_report` on that
  floor: `display_capture` degraded -> `hide_screen_source` (no `getDisplayMedia`), `rtc`
  degraded -> `refuse_calls_and_screening` (Qt sidecar for calls), `bridge`, `downloads`,
  `webauthn`, `profiles` not degraded, `service_workers` available false and not degraded
  (guarded registration). Rollback verified: `flip_default({'engine':'auto'})` -> `jawn-web`,
  `rollback_default(...)` -> `qt`, `legacy_default_engine()` -> `qt`, `legacy_fallback_order()`
  `[qt, webkit]`, `default_engine()` `jawn-web` on this box; the launcher falls back to the
  legacy chain when a saved jawn-web host is unavailable (`t/2213`). Pinned by
  `t/2390-jawn-web-seam-report.t`. Still open for the cutover: flip the laptop/phone defaults
  once their harness rows are PASS and record the per-machine cutover.
- **A4.10.7 pty console Ctrl+C/Ctrl+D landed 2026-12-25 (job 00000338):**
  the pty console session interrupts a running eval on Ctrl+C (globals
  kept), clears a pending line on Ctrl+C at the prompt, and closes on Ctrl+D,
  pinned by an IO::Pty test in `t/2185-jawnjs-repl-terminal-console.t`.
- **A4.4 house CSS/display policy caps landed 2026-12-26 (job 00000357):**
  the house user stylesheet keeps `html, body` scrollable, sets a 14px body
  font and hides 1 px `img`/`iframe`/`embed`/`object` tracking pixels;
  `apply_house_caps` in `style.rs` clamps the font scale to
  `HOUSE_MIN_FONT_SCALE`, downgrades `position: fixed` to `static` and hides
  replaced elements resolved to 1 px, only while the house stylesheet is
  installed (untrusted pages); first-party pages keep author styles. Tests:
  `tests/a4_house_css_caps.rs` and `t/2204-jawn-web-a4-house-css.t`.
- **A4.4 policy refusal matrix landed 2026-12-26 (job 00000357):**
  `tests/a4_policy_refusals.rs` pins one refusal per house policy:
  third-party/script cookies, over-quota and disallowed storage, the untrusted
  route bridge, the timer cap and delay clamp, the DOM node cap, the network
  body cap, the privacy-filtered console and the stylesheet caps. Tests:
  `t/2205-jawn-web-a4-policy-refusals.t` and the crate test.
- **A4.5 fuzz/soak corpus landed 2026-12-26 (job 00000357):**
  `tests/a4_fuzz_soak.rs` mutates a seed HTML/script page deterministically
  (256 variants through parse/scene/frame/scripts with no panic), refuses
  hostile host-boundary arguments (NUL/oversize names and strings, re-entrancy
  past the cap) and soaks a long-running page with a one-shot timer to idle at
  rest (no wakeup, no animation frames, hidden view zero wakeups). Tests:
  `t/2206-jawn-web-a4-fuzz-soak.t`.
- **A4.5 jawn-oracle per-page baselines landed 2026-12-26 (job 00000357):**
  `qa/ui/oracle_baselines.pl` records (`--record`) and checks (`--check`) the
  jawn-web oracle probe's finding rules and counts per page in the tracked
  `qa/ui/baselines/jawn-web.json` for the clean/dirty/charm HTML fixtures and
  the `ui-clock` protocol UiState screen (`--sweep`, extra screens `--state
  FILE`). Follow-up 2026-12-27: `--engine chromium|qtwebengine` records and
  checks `qa/ui/baselines/chromium.json` and `qtwebengine.json`; `--url URL`
  judges a live page; `Oracle::judge` adds `low_contrast` and
  `focus_not_visible`, and jawn-web emits the optional `help`/`palette` facts.
  Tests: `t/2207-jawn-web-a4-oracle-baselines.t`.
- **A4.6 jawnjs first-turn cost landed 2026-12-26 (job 00000357):**
  `read_member`/`write_member` share one heap lock per prototype level for
  accessor, data and prototype lookup; `tests/a46_first_turn.rs` records a
  bundle-sized script's parse/eval time (27 KB, ~200 ms debug on dev) and
  covers accessor/prototype/array/map/function/inherited-setter resolution.
  Tests: `t/2208-jawnjs-a46-first-turn.t`.

## A4.7 real Manager page exit — live host loop landed 2026-12-26 (job 00000335)

The live host loop now keeps a real Manager page's async work alive:

- **Async wakeups:** `Page::next_wakeup_ms()` combines the timer deadline with
  pending XHR (`XhrHub::has_pending`) and WebSocket state
  (`WebSocketHub::needs_immediate_pump`/`has_open_socket`): an immediate turn
  while an XHR fetches/streams or a socket connects/closes, and an
  `ASYNC_POLL_MS` (50 ms) poll while a socket is open; a hidden page still
  sleeps until its next timer. Tests in `tests/a47_real_page.rs`:
  `pending_xhr_and_websocket_wake_the_live_host_loop` and
  `real_manager_live_host_loop_boots_with_route_bridge_socket_and_timer` drive
  a loopback HTTP + WebSocket server through `TcpTransport` and the pump loop.
- **Route bridge in the live host:** `jawn_web_shell.py` and
  `content_views.py` pass `--route-bridge` (first-party), so `jawnos.route`
  reaches `scripts/engine_route_bridge.pl` in the Manager view.
- **Harness:** `scripts/jawn_web_harness.pl` `real_page_check` (PASS on
  `jawnjs`, SHIM-NEEDED on `none`) runs `a47_real_page` with all five tests;
  dev-box measurement 2026-12-26: `startup_ms` 4.564, `frame_ms` 4.455,
  `active_ms` 22.276, `rss_kb` 63204; table device run 2026-12-26
  (`table`, JawnOS compositor `wayland-0`): `real_page_check` PASS,
  `a47_real_page` 5 passed, measurement `startup_ms` 4.357, `frame_ms` 4.138,
  `active_ms` 20.689, `rss_kb` 42388, and the real Manager page ran 16 scripts
  with 0 failures and no pump errors for the 20 s live host run. Laptop
  device run 2026-12-26 (`vivotop`, Sway 1.12 headless on `wayland-1`):
  `real_page_check` PASS, `a47_real_page` 5 passed, measurement `startup_ms`
  3.380, `frame_ms` 3.234, `active_ms` 16.168, `rss_kb` 84824, and the real
  Manager page ran 16 scripts with 0 failures for the 20 s live host run
  (host sample with the companion animation: 990 CPU ticks/10 s, PSS 864 MB,
  RSS 867 MB; job 00000294). Phone device run 2026-12-26 (SM-S721W, app 1554 /
  0.118.556): the real Manager page through `JawnNativeWebActivity` logged
  `native web: loadHtml=1` on successive 30 s refreshes (activity resumed,
  SurfaceView layer present); the durable phone runner row is `startup_ms`
  0.353, `frame_ms` 0.135, `active_ms` 4.062, `frames` 30, `rss_kb` 17852,
  `pss_kb` 15565, `script_failures` 0, `runner: android-preload`, and the live
  activity measured ~108,634 kB PSS / ~195,673 kB RSS and 38 CPU ticks/10 s
  (whole app process). Blockers posted as jobs 00000381 (stale WebView
  `jawnos_president` cookie on `127.0.0.1`; the run used a temporary
  `loopback_manager: false` and restored it) and 00000382 (Android host drops
  `ScriptReport.failures`). Tests:
  `t/2191-jawn-web-a47-live-host-loop.t`, `desktop/tests/test_jawn_web_shell.py`,
  `desktop/tests/test_content_views.py`.

## A7 WebP VP8L full decode landed 2026-12-26 (job 00000336)

- **VP8L transforms, LZ77, colour cache and meta Huffman landed 2026-12-26:**
  `src/image_decode.rs` decodes real libwebp lossless WebP files through the
  header, transform loop (predictor, cross-colour, subtract-green and
  colour-indexing with palette delta coding and pixel bundling), colour cache,
  meta Huffman groups and LZ77 backward copies (length/distance prefix codes
  and the 120-entry plane-distance map). The Huffman code-length reader now
  handles the optional symbol-count limit and the previous-non-zero repeat
  rule. Real encoder fixtures (gradient, palette, alpha, shape and fractal) in
  `engine/crates/jawn-web/tests/fixtures/webp/` are compared pixel-for-pixel
  against libwebp's RGBA output in `tests/a7_webp_decode.rs`. Lossy VP8 chunks
  remain open as the child job of 00000336.

## A7 WebP lossy VP8 decode landed 2026-12-26 (job 00000360)

- **VP8 keyframe decode landed 2026-12-26:** `src/image_decode/vp8.rs` and
  `src/image_decode/vp8_tables.rs` decode lossy `VP8 ` chunks for still
  keyframes: the partition arithmetic decoder, segment/filter/quant/token
  headers, 4x4/8x8/16x16 intra prediction, inverse DCT/WHT, the loop filter,
  libwebp's fancy chroma upsampling and fixed-point YUV-to-RGB. Real libwebp
  lossy fixtures (solid, split and shape) in `tests/fixtures/webp/` are
  compared pixel-for-pixel against libwebp's RGBA output in
  `tests/a7_webp_decode.rs` (max channel diff 0). Inter frames and extended
  VP8X/alpha lossy WebP remain unsupported.
## 48. A6 live isolation landed 2026-12-26

- **A6 guest Linux namespace isolation landed 2026-12-26 (job 00000311):**
  `enforce_sandbox_in_process` applies user/pid/mount namespaces (and net
  when `network` is false) on Linux, maps the caller uid/gid into the new
  user namespace via stack-buffer writes to `/proc/self/uid_map` and
  `gid_map`, makes the mount namespace private, and fails closed off Linux
  when namespaces are requested. Tests: crate `process` tests
  (`isolation_flags_follow_the_sandbox_profile`,
  `user_namespace_isolation_is_enforced_in_a_forked_child`) and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: seccomp, `pivot_root`
  confinement, and wiring `ProcessHost` into the live host.

## 49. A6 live confinement landed 2026-12-26

- **A6 seccomp and pivot_root confinement landed 2026-12-26 (job 00000311):**
  `enforce_sandbox_in_process` pivots the guest into a fresh tmpfs root
  (with read roots bound read-only and `/dev/null`) when `isolation.mount`
  is set and installs a seccomp-bpf allowlist after `no_new_privs` (denying
  unlisted syscalls, `fork`, `execve`, `ptrace`, `mount` and sockets on a
  no-network profile with EPERM); failures fail closed. Tests: crate
  `process` tests (`seccomp_filter_blocks_unlisted_syscalls_in_a_forked_child`,
  `mount_isolation_pivots_to_a_minimal_root_in_a_forked_child`) and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: live-host `ProcessHost`
  wiring and update-cadence hook.

## 50. A6 live host content-process wiring landed 2026-12-26

- **A6 live host content-process wiring landed 2026-12-26 (job 00000311):**
  new `Capture`/`Pixels` IPC messages carry base64 RGB24 frames;
  `WindowContentHost` in `content_process.rs` spawns the guest through
  `ProcessHost`, handshakes, sends `Surface`/`Navigate`, forwards input,
  captures rendered frames and restarts a crashed guest after the supervisor
  backoff; `bin/jawn_web.rs` `host` mode routes untrusted pages through it and
  presents the frames in the Wayland window. Tests: crate `content_process`
  tests (`capture_replies_with_rgb_pixels_for_a_navigated_window`,
  `window_content_host_captures_frames_and_restarts_after_a_crash`) and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: update-cadence hook and
  script execution in the content process.

## 51. A4.7 laptop live host loop on Sway landed 2026-12-26 (job 00000272)

- **Laptop live host view on Sway 1.12 landed 2026-12-26:** the laptop
  (`vivotop`) now has Sway 1.12; a headless Wayland session
  (`WLR_BACKENDS=headless WLR_RENDERER=pixman`, `wayland-1`) runs the real
  Manager page through `desktop/jawnos_desktop/jawn_web_shell.py --runtime
  jawnjs` and the staged `perl/web/jawn-web host`: 16 scripts executed, 0
  skipped, 0 failures; the page booted in ~6-8 s to script completion; the
  loopback proxy held ESTAB WebSocket/XHR sessions to the Manager on port
  45545 (live WebSocket pump and async house bridge); the host process
  measured RSS ~820 MB, PSS 818-854 MB, and ~98% of one core while the
  Manager companion animation ran on jawnjs (known cost, job 00000294);
  `real_page_check` is PASS on the laptop (`a47_real_page` 5 passed, startup
  3.380 ms / frame 3.234 ms / rss 84824 kB), so the idle-frame, socket and
  bridge tests pass there too. The Qt baseline is renderer 23-50% CPU,
  ~920 MB RSS. Tests: `t/2191-jawn-web-a47-live-host-loop.t`,
  `desktop/tests/test_jawn_web_shell.py`.
### Next five engine slices landed 2026-12-26 (job 00000372)

- **A6.4 update cadence landed 2026-12-26:** the staged-host update channel in
  `update.rs` (manifest sidecar read/write/verify, `apply_staged_host_update`
  with digest check and `<host>.previous` rollback), the
  `perl/web/jawn-web.update` sidecar written by `scripts/build_web.pl`, and
  the `jawn_web_update` CLI example. Tests: `tests/a6_update_cadence.rs`,
  `t/2210-jawn-web-a6-update-cadence.t`.

- **A9.1 live AT-SPI bridge landed 2026-12-26:** `src/atspi_bridge.rs` (D-Bus
  wire codec, EXTERNAL auth, `BusConnection`/`connect_atspi_bus`/`serve` and
  the `AtspiBridge` tree answering Accessible/Action/Component/Text/
  Properties). Tests: `tests/a9_atspi_bridge.rs`,
  `t/2211-jawn-web-a9-atspi-bridge.t`.

- **A10 harness recorded rows landed 2026-12-26:** the six executed jawnjs
  rows are recorded PASS in `scripts/jawn_web_harness.pl`; `t/2127` pins it.

- **A11.2 live-host measurement landed 2026-12-26:** `jawn_web_shell.py`
  `sample_host` + `--measure-pid` and `webui_audit.pl --jawn-web-pid`
  (`jawn_web_live` row against the <3% CPU / <800 MB PSS targets). Tests:
  `desktop/tests/test_jawn_web_shell.py`, `t/2212-jawn-web-a11-live-measure.t`.

- **A11.3 default flip landed 2026-12-26 and became the real default 2026-12-27:**
  `NOT_READY` emptied, `engine.py` flip/rollback helpers, launcher legacy
  fallback for an unavailable saved jawn-web host; rollback by saving
  qt/webkit. The default is now real: `default_engine()` returns `jawn-web`
  when its staged host answers `--capabilities`, `legacy_default_engine()`
  is the Qt then WebKitGTK fallback, `core.load_settings()` defaults `engine`
  to empty (no saved choice) so a fresh machine resolves the flip, and a
  saved `qt`/`webkit` or `--engine qt` keeps the legacy path. Rollback steps:
  save `engine` = `qt` (or `webkit`) in `~/.config/jawnos/desktop.json`, use
  the Configure panel's View engine selector, or launch
  `jawnos-desktop --engine qt`; `engine.rollback_default(settings)` returns
  that settings dict and an unavailable saved jawn-web host falls back to
  the legacy chain on its own. Measured on the dev box 2026-12-27 (staged
  host `engine/target/release/jawn-web`, `JAWNOS_JAWN_WEB` set, clean
  config): `default_engine()` = `jawn-web`, `engine_for_launch({})` =
  `jawn-web`, `desktop/jawnos-desktop --engine auto --probe` reports
  `engine: jawn-web`, `available: true`, runtime `jawnjs`, capabilities
  bridge/profiles/downloads/webauthn/console/threads; one-shot
  `jawn-web render` of a local page (1280x800, `--runtime jawnjs
  --settle-ms 1500`) = 1.52 s wall, 26,496 kB max RSS, exit 0. Rollback
  checks on the same box: saved `qt` -> launch `qt`; `--engine qt` selects
  the Qt shell (reaches Qt, which needs a display the headless agent shell
  lacks); no staged host with saved `jawn-web` -> `qt`
  (`legacy_default_engine()`); explicit `--engine qt` over a flipped
  setting -> `qt`. Tests: `desktop/tests/test_jawn_web_runtime.py`,
  `t/2213-jawn-web-a11-default-flip.t`, `t/187-desktop-engines.t`.

## 52. A4.7/A8 Android host cookie remint and script-failure reporting landed 2026-12-26

Jobs 00000381 and 00000382 closed the two phone blockers from the A4.7 device
run. `JawnPhoneBridge.presidentCookie(..., forceMint)` mints from the saved
ticket after a 401, stores the server cookie attributes, and
`JawnNativeWebActivity` clears with `Secure`/`HttpOnly` and logs
`JawnWebEngine.error()`; verified on SM-S721W build 1555 under
`loopback_manager: true` (`native web: attached 1080x2340`, `native web:
loadHtml=1` on successive refreshes). `AndroidPageHost::new`/`load_html`
summarize `ScriptReport.failures` into `last_error` and the C ABI publishes
that summary through `jawn_web_android_error()` on success (cleared on a clean
load), pinned by `load_html_surfaces_script_failures_in_last_error` and
`load_result_abi_reports_code_and_summary`. With the rebuilt arm64
`libjawn_web_android.so` staged in the phone's `$PREFIX/lib`, a fresh
`JawnNativeWebActivity` process logged `JawnWebAndroidJni: loaded
libjawn_web_android.so from .../files/usr/lib/libjawn_web_android.so`, `native
web: attached 1080x2340`, `native web: loadHtml=1`, and no `native web:
engine:` summary (0 script failures). `t/2133` (66 assertions) and app
`scripts/t/native-web.t` (39).
## 52. A6 content-process script execution landed 2026-12-26

- **A6 content-process script execution landed 2026-12-26 (job 00000311):**
  the content process selects a JS runtime from `--runtime NAME` (or auto),
  applies the untrusted/first-party page policy and runs `Page::run_page` on
  each `Navigate`, keeping the parsed `Page` per window so resize and
  `Capture` render the script-mutated DOM; `bin/jawn_web.rs` forwards the
  host runtime name to the isolated guest. Tests: crate `content_process`
  tests (`parse_content_process_args_reads_optional_runtime`,
  `content_process_session_defaults_to_an_untrusted_policy`,
  `content_process_runs_page_scripts_and_renders_the_mutated_dom` under the
  jawnjs feature) and `t/2209-jawn-web-a6-live-isolation.t`. Remaining:
  timers/async and input-to-JS in the guest, update cadence, desktop route.

## 53. A6 content-process timers and input landed 2026-12-26

- **A6 content-process timers and input landed 2026-12-26 (job 00000311):**
  `Pump`/`Pumped` IPC messages let the host drive due timers, animation
  frames and async jobs in the guest, which re-renders and returns `changed`
  plus `next_wakeup_ms`; input `kind`/`detail` events are decoded and
  dispatched to page scripts via `Page::handle_input_to_js`.
  `WindowContentHost::pump`/`send_input_event` and the host binary's isolated
  loop use them, sleeping to the guest deadline and presenting only changed
  frames. Tests: crate `content_process` tests
  (`input_events_round_trip_through_kind_and_detail`,
  `pump_runs_timers_and_reports_changes_in_the_session`,
  `input_events_reach_page_scripts_in_the_content_process` under jawnjs) and
  `t/2209-jawn-web-a6-live-isolation.t`. Remaining: update-cadence hook and
  the desktop shell's untrusted route.

### A9.1 live AT-SPI runner landed 2026-12-26 (job 00000389)

- **A9.1 live AT-SPI runner (job 00000389):**
  `examples/jawn_web_atspi.rs` runs the AT-SPI bridge over the session
  accessibility bus (`serve --embed` registers the page with
  `org.a11y.atspi.Socket.Embed` at `/org/a11y/atspi/accessible/root` and
  answers calls; `probe` walks roles,
  names and states and activates/focuses a control); `atspi_bridge.rs` adds
  `Component.GrabFocus` and `serve_with_actions`. Tests:
  `t/2211-jawn-web-a9-atspi-bridge.t`, `tests/a9_atspi_bridge.rs`.

### Hardware verification — live AT-SPI and idle live-host cost (2026-12-26, job 00000389)

**A9.1 live AT-SPI session bus (box and laptop, v0.1.7462).** On both machines
`examples/jawn_web_atspi.rs` connected through `DBUS_SESSION_BUS_ADDRESS` to
the accessibility bus (`unix:path=/run/user/1000/at-spi/bus_0`), embedded via
`org.a11y.atspi.Socket.Embed`, and was listed by the registry
(`GetChildren`): box `:1.1411` (3 → 4 apps), laptop `:1.3965` (25 apps incl.
itself). The probe walked the same 9 nodes on both (`document web`
"jawn-atspi" → landmark → heading "JawnOS AT-SPI" → text "Name" → `entry`
"Name" → `push button` "Go", entry/button state `0x02000900`),
`Component.GrabFocus` and `Action.DoAction(0)` returned true, the server
logged `focused handle=8 ok=true`, `activated handle=9 ok=true`, `focused
handle=9 ok=true`, and an external `gdbus call` on the a11y bus answered
`GetRoleName` = `'document web'` and `GetChildren` =
`/org/a11y/atspi/accessible/2`. The laptop run used D-Bus only (Zed/XFCE
untouched).

**A11.2 idle live-host cost (box and laptop, v0.1.7462).** Staged
`perl/web/jawn-web host` hosting a scriptless 800x300 page in a private
headless session (JawnOS compositor `--headless 1280x720` on the box, Sway
1.12 headless on the laptop), 5 s warm-up + 10 s sample with `WAYLAND_DEBUG`
frame counting: box 0.00% of one core, 28.8 MB RSS, 26.4 MB PSS, 0.0
wakeups/s, 0 frames in the window (2 initial commits); laptop 0.00% CPU,
30.4 MB RSS, 28.1 MB PSS, 0.0 wakeups/s, 0 frames in the window (2 initial
commits). Both meet the <3% idle CPU / <800 MB PSS targets; the Qt baseline
in §1 is 49% + 34% of one core on the box and 23–50% / ~920 MB on the laptop.
The real Manager live view numbers (box/laptop 16 scripts 0 failures; laptop
companion ~99% of one core and 864 MB PSS; phone Android host ~108,634 kB
PSS and 38 ticks / 10 s) stay recorded in the A4.7 section; the phone
idle/battery baseline remains A8.4 (job 00000323).

### A4.7 companion animation CPU cost cut 2026-12-26 (job 00000411)

Laptop `vivotop` (headless Sway, `jawn_web_shell --runtime jawnjs --seconds
22`, real Manager page, host built from the branch on git `ef512f937`
v0.1.7494): 16 scripts, 0 skipped, 0 failures; late 17-21 s sample **20.38%
CPU / 1,295 MB PSS / 31.3 wakeups/s** (early 9-13 s **66.26% / 1,282 MB**).
The same page and script with the staged v0.1.7490 host measured **99.15%
CPU / 825.8 MB PSS** late (98.03% early), so the interpreter and layout cost
is down about five times; the <3% CPU / <800 MB targets are still unmet, and
PSS rose because the faster build boots the page further than the slow one
reached.

Fixed by three profiling findings: `jawnjs` `UserFn` shares its AST
(`Arc<Vec<Param>>`/`Arc<Vec<Stmt>>`) so `Runtime::call_value` no longer
deep-clones the function body per call; `drain_jobs` no longer scans the
whole heap for unhandled rejections every turn (a `rejected_promises`
candidate list is filled at settlement); and `LayoutBindings` caches the
element boxes for `getBoundingClientRect`/client/scroll metrics keyed by
DOM revision + viewport + stylesheet generation instead of re-running
`layout_element_boxes` per call. The host's live loop uses
`SceneCache::paint_frame`: canvas-only frames replace the cached canvas
node's image and repaint only its damage rect, and `refresh_styles` reuses
the parsed stylesheet when its source is unchanged. Tests:
`t/2105-jawn-web-engine.t`, `cargo test -p jawnjs`,
`cargo test -p jawn-web --features jawnjs --lib`.

A second run against the landed v0.1.7495 staged host (rebuilt 20:09:48
EST) gave early 9-13 s 61.05% CPU / 1,282 MB PSS and late 17-21 s **83.21%
CPU / 1,292 MB PSS**, so the late CPU varies 20-83% across runs of the same
build. The targets remain unmet; **job 00000418** tracks the remaining
CPU/PSS profile and the pump errors the faster page now reaches.

Pump errors now carry the JS call frames `jawnjs` recorded: `Runtime` keeps
the user-function object ids on a call stack and writes their names into an
error's `stack`, and `jawn_web::Page::pump_async_at` (`pump_error_text`)
appends up to six frames to a contained timer/rAF/XHR/WebSocket/job
failure. On the laptop this names the `createDocumentFragment` error's
callers as `jawnosShellHandleEnsure` and `jawnosWorkspaceWidgetSync` through
jQuery's `He`/`xe` (`domManip`/`buildFragment`), with a null/undefined
`ownerDocument` on the target element wrapper; the xhr `value is not a
function` frames are anonymous jQuery callbacks. The root cause remains
open on job 00000418.

## 54. Real Manager page load fixes landed 2026-12-27 (job 00000447)

- **CSS bad-string recovery and the malformed `.disabled` rule:**
  `public/css/universal.css:716` had stray quotes (`pointer-events: 'none';
  opacity: '0.5'; filter: 'grayscale(1);`). The engine's CSS scanners let an
  unclosed quote run to EOF, so that rule swallowed every later rule and all
  eight linked stylesheets; the real Manager page rendered unstyled (the eight
  300x150 default canvases and theme bands only). `src/css.rs` now ends a
  string at a newline in the rule-header, rule-body, declaration, selector and
  parenthesis scanners (CSS Syntax 4.3.5 bad-string), and the `.disabled` rule
  is repaired; the combined parse of the real inline styles + 8 sheets went
  from 492 to 3376 rules. Test:
  `css::tests::unterminated_string_recovers_at_newline_and_keeps_later_rules`.
- **`jawnjs` `Object(x)` identity:** `engine/crates/jawnjs/src/runtime.rs`
  `object_constructor` ignored its argument and returned a fresh `{}`, so
  jQuery 3.6.1's `makeArray`/`isArrayLike(Object(e))` misclassified a jQuery
  collection and `$(collection)` double-wrapped the jQuery object;
  `jawnosShellHandleEnsure`/`jawnosWorkspaceWidgetSync` then threw
  `createDocumentFragment on a non-object` (jobs 00000418/00000420).
  `Object(obj)` now passes the object through; `Object()`/null/undefined still
  make a fresh object. Tests: `object_constructor_passes_objects_through` in
  `jawnjs` and `jquery_collection_double_wrap_and_prepend_work` in
  `tests/a49_real_manager_js.rs`.
- **Viewport before scripts:** the host (`render`/`host`) and the content
  process now call `page.set_viewport(width, height)` before `run_page`, so
  `innerWidth`/`innerHeight` and layout APIs see the real window (the Manager
  previously ran its scripts at the 480x320 default).
- **Canvas background propagation:** `layout.rs` fills the frame with `html`'s
  background, else `body`'s, else white, matching CSS canvas propagation; the
  dark theme body no longer leaves white around a short body box.
- **Fixed/absolute stretch:** `left:0; right:0` (and `top`/`bottom`) with auto
  width/height stretch the box to the containing block, so `#taskbar` is full
  width instead of hugging its content.
- **`render --settle-ms N`** pumps timers, animation frames, XHR/WebSocket and
  dynamic assets before the snapshot; the Manager sizes and paints its
  background canvases asynchronously after load.
- **`scripts/build_web.pl --if-stale`** now includes `engine/crates/jawnjs` in
  the staleness roots (a `jawnjs` change rebuilds the staged web host);
  `t/2109-web-engine-build.t` covers it.
- Result on the `table` (1280x800, `render --settle-ms 2000`, 16 scripts 0
  failures): dark-themed page, full-width taskbar with its icon/clock row,
  desk panels and companion visible. Still open for the next slice: the
  wallpaper/desk canvas 2D drawings, the `[xhr] value is not a function` pump
  error (job 00000418) and the CPU/PSS cost (14 s CPU / 1223 MB RSS for the 2 s
  settle on the table, job 00000418).

## 55. Manager desk canvas and xhr pump error landed 2026-12-27 (job 00000458)

- **`documentElement.clientHeight` is the viewport:** `layout_api.rs`
  `client_metrics_json` returns the viewport for the root element/document (the
  browser's scrolling element). jQuery's `$(window).height()` reads
  `documentElement.clientHeight`; it was returning the laid-out html box, so the
  Manager's `deskPrinter` sized `#desk` to 1280x72. `#desk` is now 1280x800 and
  fully painted (glow, vignette, dot grid); the other printer canvases are
  hidden by `deskShow` as in a browser.
- **Named function expressions in the immediate-call path:** `call_expr`'s IIFE
  branch (`function n(e){...}(arguments)`, jQuery `S.Callbacks.add`'s recursive
  helper) skipped the self-binding env and resolved `n` to an enclosing
  `var n` object, throwing `n is not a function` — the `jQuery.Deferred
  exception: value is not a function` / `[xhr] value is not a function` pump
  error (job 00000418). `call_user_fn` now binds the function's own name (a
  same-named parameter still shadows it) and a bare identifier call names the
  callee in the TypeError (`n is not a function`).
- **Transparent canvas default:** `apply_replaced_ua` no longer gives `<canvas>`
  a grey `#e0e0e0` placeholder; transparent canvas pixels (the companion face)
  show the desk instead of a grey box.
- Tests: `named_function_expression_binds_its_own_name` (IIFE + parameter
  shadow), `jquery_callbacks_named_recursive_helper_works`,
  `document_element_client_height_is_the_viewport`,
  `layout::tests::a_canvas_without_a_picture_shows_what_is_behind_it`; t/2105
  source pins.
- Live check (1280x800, `render --settle-ms` 2000/2500): 16 scripts, 0 failures,
  no pump or console errors; the desk canvas is 1280x800 and 4096/4096 sampled
  pixels are painted. Table 10.6 s CPU / 1227 MB RSS, laptop 7.7 s CPU / 1294 MB
  RSS for the settled snapshot (job 00000418 remains for the cost).

## 56. Full-bleed desk and printer canvases checked 2026-12-27 (job 00000468)

- **Whitespace-only inline runs:** `layout.rs` `layout_children` no longer
  finishes a line box for an inline run whose text collapses to whitespace
  (CSS block formatting). The Manager template's newlines between
  html/head/body/... had made ~8px empty lines that pushed html to y=8, body to
  y=16 and #desk to y=24.
- **Absolute containing block:** an absolutely positioned box with no
  positioned ancestor now uses the initial containing block (viewport at 0,0)
  instead of the parent's current offset, so `#desk { left:0; top:0 }` is
  1280x800@0,0.
- **DOM shim offsets:** `offsetWidth`/`offsetHeight`/`offsetLeft`/`offsetTop`
  are now exposed (from the bounding rect), which jQuery's dimension helpers
  read.
- **Printer canvases:** a probe inlined `printer_common.js` plus the
  leaderboard/clockface/calendar/narrator/timeline/continent printers into the
  real Manager page and called each with a synthetic `__specs` payload. All six
  ran with no console or pump errors and painted; calendar and continent
  painted at 1280x800 (800/5120 and 5120/5120 sampled pixels). The four
  printers that size from `$('#background').width()` still got a 1px canvas
  because that canvas is hidden/released in desk mode and jQuery's `.width()`
  returned 1; loading the page in that layout mode (so #background is visible)
  is the next check.
- **CPU/PSS (job 00000418):** not reduced by this slice. A teammate measured the
  live laptop view at 11.19% early CPU / 1299 MB RSS; the settle probe showed
  one `pump_async_at` turn spending ~24 s on the Manager's due timers, so the
  timer/rAF/GC and heap-bytes profile is the next slice.
- Tests: `layout::tests::whitespace_between_blocks_makes_no_line_box`,
  `layout::tests::absolute_without_positioned_ancestor_uses_the_viewport`;
  t/2105 source pins.

## 57. jawnjs shares function ASTs and reports heap stats 2026-12-27 (job 00000418 / 00000473)

- **Function/arrow AST sharing:** evaluating an `Expr::Function`, `Stmt::Function`
  or `Expr::Arrow` deep-cloned its params and body AST into the new `UserFn`
  (`params.clone()`, `body.clone()`). The DOM shim's `wrap()` evaluates ~100
  getter/method closures per node, so the real Manager page cloned hundreds of
  MB of AST during load and burned CPU on it. `ast.rs` now stores
  `params: Arc<Vec<Param>>`, `body: Arc<Vec<Stmt>>` and
  `ArrowBody::Block(Arc<Vec<Stmt>>)`, so evaluating clones only the `Arc`; the
  private-field rewrite uses `Arc::make_mut`. Test:
  `function_instances_share_the_ast_body`.
- **Heap stats seam:** `JsRuntime::heap_stats`/`heap_slots` (jawnjs implements
  them; the host prints a `JAWN_WEB_STATS=1` line after load and after
  `--settle-ms`) report heap objects, estimated bytes, slot length/capacity and
  RSS. A full GC now shrinks the slot Vec when capacity exceeds the live
  length by more than a third.
- **Measured on the table (1280x800, real Manager page, `render --settle-ms
  2000`, 16 scripts 0 failures):** load RSS 851,588 KB -> 334,276 KB; maxrss
  after settle 1236.8 MB -> 617.9 MB; CPU 14.9 s -> 9.8 s; wall 19.3 s ->
  10.8 s. Live laptop steady CPU/PSS still to re-measure (job 00000418).
- Tests: `function_instances_share_the_ast_body`; t/2105 pins.



## 57. A8.2 Android multiprocess content process landed 2026-12-27 (job 00000321)

- **Content-process host:** `engine/crates/jawn-web-android/src/content_process.rs`
  adds `AndroidContentHost`, a one-window host over `jawn_web::WindowContentHost`:
  it opens the page in a separate content process launched from a
  `ProcessLaunch`, captures the guest's RGB24 frame (`capture`), converts it to
  an opaque RGBA `FrameBuffer` (`rgb24_frame`) and posts it through the app's
  `FrameTarget` (the Android `SurfaceView` on device, `RecordingFrameTarget` on
  host tests). `android_content_launch(program, origin, first_party)` builds the
  `--content-process --ipc-stdio --site <origin> --profile android --sandbox
  first-party|untrusted --runtime jawnjs` launch with the house minimum
  environment, so a trusted Manager origin gets `SandboxProfile::first_party()`
  (route bridge allowed) and untrusted pages get the untrusted sandbox.
- **Crash recovery and reattach:** `step(now_ms)` polls the child through the
  supervisor (`ContentHostStep::Crashed` / `Restarted`), relaunching the guest
  after its backoff and re-navigating the window to its page; `attach`/`detach`
  rebind the SurfaceView target and `resize` reconfigures the guest's window
  surface plus the target geometry. Input events and `pump` forward to the
  guest's IPC channel.
- **Tests:** `tests/a8_android_multiprocess.rs` (4 passed, host run 2026-12-27):
  the first-party/untrusted launch shape, RGB24 to RGBA conversion and refusal
  of short/empty frames, a scripted guest whose frames bind to the SurfaceView
  target and whose exit 7 is recorded as a crash, relaunched after the backoff
  with the window re-navigated, and a resize + input-forwarding round trip.
  Existing crate tests stay green (a8_android_five_slices 8 passed,
  a8_android_parity 5 passed). `cargo test -p jawn-web-android`.
- **A8.1 blocker cleared 2026-12-29 (job 00000368):** on the connected
  SM-S721W (phone app 1576 / 0.118.578, `loopback_manager: true`,
  `working_port: 45545`), `JawnNativeWebActivity` attached its 1080x2340
  SurfaceView and loaded the real Manager page: after one transient first-launch
  `ConnectException`, the retry answered `401` and reminted the session, then
  logged `native web: loadHtml=1` on successive 30 s refreshes
  (`~/manager.log` lines 87302-87678; Manager logged GET /manager/ 200 from
  127.0.0.1). The paired-goujawn/domain fetch failure is gone with loopback
  Manager config; A8.1 is met. The separate-content-process device run is still
  open: this run used the in-process host fallback (no `content load` log), so
  A8.2 on-device verification remains the next step.

## 58. A8.2 Android content-process ABI wiring landed 2026-12-27 (job 00000321)

- **C ABI (`engine/crates/jawn-web-android/src/abi.rs`):** the content-process
  host is exported beside the in-process host: `jawn_web_android_content_attach`
  stashes the Java Surface/ANativeWindow for the next page,
  `jawn_web_android_content_load(program, url, html, first_party)` opens the guest
  with `AndroidContentHost::open_with_launch` and
  `android_content_launch_for_url` (the URL's canonical origin keys the sandbox
  and the IPC handshake; `first_party` picks the Manager sandbox),
  `jawn_web_android_content_resize`/`_present`/`_input`/`_pump` drive the window,
  `jawn_web_android_content_step(now_ms)` returns 0 healthy, 1 crashed (error()
  names the reason) or 2 restarted, `jawn_web_android_content_json()` reports
  attached/window/geometry/frames/restarts/processId/lastCrash, and
  `jawn_web_android_content_detach()` shuts the guest down and releases the
  Surface. Errors go through `jawn_web_android_error()`. The in-process
  `jawn_web_android_attach`/`load_html`/`present` surface is unchanged.
- **Guest binary:** `engine/crates/jawn-web-android/src/bin/jawn_web_content.rs`
  (`[[bin]] jawn-web-content`) parses the same `--content-process --ipc-stdio
  --site ORIGIN --profile android --sandbox NAME --runtime jawnjs` arguments the
  host's `ProcessLaunch` emits, applies `config.enforce_sandbox()` (exit 3 and
  fail closed when refused), then serves one page window over stdin/stdout with
  `run_content_process_stdio`. `scripts/build_engine.pl --android` builds it for
  `aarch64-linux-android` and stages it into the app's `jniLibs/arm64-v8a` as
  executable `libjawn_web_host.so`, the program path the app hands
  `content_load`.
- **Tests:** `tests/a8_android_multiprocess.rs` adds the url-derived launch
  (canonical origin, profile, sandbox, opaque-url refusal);
  `tests/a8_android_content_bin.rs` runs the real guest binary (2 passed):
  missing `--content-process` exits 2, and a full handshake -> surface ->
  navigate -> capture returns 2x1 `rgb24` pixels before a clean shutdown exit 0.
  `t/2215-jawn-web-a8-content-abi.t` pins the ABI symbols, crate bin, staging
  and docs. `cargo test -p jawn-web-android` stays green.
- **App-side wiring landed (app 0.118.561 / versionCode 1559, termux-app commit
  d3981173):** `JawnWebAndroidJni.cpp` dlsym()s the `jawn_web_android_content_*`
  ABI and `JawnWebEngine` exposes contentAvailable/contentAttach/contentLoad/
  contentResize/contentPresent/contentInput/contentPump/contentStep/
  contentDetach/contentJson; `JawnNativeWebActivity` uses the content process
  when the ABI is present and the staged `libjawn_web_host.so` sits in
  nativeLibraryDir (intent boolean `content_process` forces the choice),
  attaches the Surface, loads `origin + /manager/` first-party, forwards touch
  as pointer input, ticks pump/step/present and logs crash/restart JSON; the
  launch falls back to the A8.1 in-process host otherwise. `native-web.t` pins
  the symbols; the release APK 0.118.561 carries the guest binary from
  `build_engine.pl --android` and was published as `jawnos-app-1559-0.118.561.apk`
  with engine runtime part 0.1.7569. A8.1 cleared on the phone 2026-12-29
  (job 00000368: app 1576 / 0.118.578 loaded the Manager page via loopback);
  the content-process run on the phone is still open because this launch
  fell back to the in-process host.
## 58. jawn-web same-origin img icons landed 2026-12-27 (job 00000475)

- **`img` and CSS backgrounds load same-origin URLs:** `image_decode.rs` adds
  `load_image_source` (data URL decode or same-origin GET with
  `Accept: image/webp,image/png,...`), `IMAGE_ACCEPT` and a per-page
  `ImageCache` keyed by the raw `src`/`url(...)`; failures are remembered as
  `None` and one render preloads at most `MAX_PAGE_IMAGES` (256) distinct
  `<img src>` values. `layout.rs` adds `render_scene_with_images`,
  `render_scene_with_canvas_slots_and_images`, `render_frame_with_images` and
  `Layout::image_for_src`, so `<img src>` and `background-image: url(...)`
  paint from the cache (a data URL still decodes inline). `Page` owns
  `image_cache`, remembers its URL via `set_page_url` (`run_page`,
  `run_page_scripts`, `pump_dynamic_assets`, and the host's static `--url`
  render) and preloads in `scene`/`frame`/
  `scene_with_canvas_slots`. `style.rs` `apply_replaced_ua` no longer gives
  `<img>` (or inline `<svg>`) a grey `#e0e0e0` UA background, so a transparent
  icon shows the page behind it instead of a grey square.
- **Why the icons were blank:** Manager icon-set icons are
  `/icons/sets/<set>/<name>.svg`; layout previously only decoded `data:` URLs.
  `lib/JawnOS.pm` `negotiate_public_webp` answers an SVG with its lossless
  WebP sidecar when the client advertises `image/webp` (both the table and
  laptop have the `~/.president/asset_webp` cache), and the existing VP8L
  decoder paints it.
- **Clipped icon plates keep their alpha:** ImageMagick's internal SVG renderer
  ignores `clipPath` (and `mask`), so the psychedelic sets' rotated rings reached
  the rounded plate's corners and their WebP sidecars went opaque
  (`alpha_is_used=0`). `scripts/optimize_images.pl` now rasterizes an SVG whose
  bytes contain `clip-path` with `rsvg-convert` or `gdk-pixbuf-thumbnailer` when
  installed (ImageMagick then encodes the WebP from that PNG), falls back to
  ImageMagick otherwise, and keys a clipped SVG's cache signature to the chosen
  tool (`svg-raster-2-<tool>`) so installing one retires old sidecars. Regression:
  `t/519-optimize-images.t` clipPath case; the box (gdk-pixbuf-thumbnailer) and
  laptop (rsvg-convert) mirrors were refreshed clean. (job 00000732)
- Tests: `image_decode::tests::load_image_source_advertises_webp_and_decodes_the_sidecar`,
  `image_decode::tests::image_cache_preloads_distinct_img_sources_once`,
  `layout::tests::img_src_and_background_paint_from_the_image_cache`,
  `tests/icon_images.rs::page_frame_fetches_and_paints_a_same_origin_icon`,
  and `t/2180-jawn-web-images.t` source pins.
## 59. Window effect animations parity 2026-12-27 (job 00000476)

- **CSS keyframes and animation properties:** `css.rs` parses `@keyframes`
  (`StyleSheet.keyframes`: `Keyframes`/`Keyframe` stops in basis points,
  `from`/`to`/percentages, comma lists, `@-webkit-keyframes`) and keeps them
  through `for_viewport`. `style.rs` parses the `animation` shorthand and
  longhands into `ComputedStyle.animations`/`animation_count` (two fixed-point
  slots: name, duration, delay, timing function, iteration count, direction,
  fill, play-state), including `calc()` times over resolved custom properties
  (`calc(320ms * var(--je-time))`). Timing functions cover `linear`, `ease*`,
  `cubic-bezier()` and `steps()`.
- **Transforms:** `transform` parses the full function list (`translate`,
  `translateX/Y`, `scale`, `scaleX/Y`, `rotate`, `calc()` arguments) into a
  `Copy + Eq` `TransformList`; `transform-origin` parses keywords, lengths and
  percentages. `layout.rs` `apply_element_paint` applies opacity and the
  transform to an element subtree around its origin: translation shifts nodes,
  scale/rotation rasterize the subtree and resample it through the inverse
  affine matrix (size-capped, falling back to opacity).
- **Animation timeline:** `anim.rs` `CssAnimations::sync` finds active
  animations per DOM node, resolves keyframe stops against custom properties,
  restarts on class/spec change, tracks delay/iterations/direction/fill/play
  state, samples transform/opacity with the timing function and returns
  `animationstart`/`animationiteration`/`animationend`. `Page` syncs before
  layout (`lib.rs`), passes `AnimationOverrides` by `dom_node` id, bumps
  `style_generation` when overrides change (scene cache repaint), wakes the
  host every `ANIMATION_FRAME_MS` (16ms), and dispatches the events in
  `pump_async_at` to DOM and JS listeners.
- **Web Animations API:** the DOM shim in `dom_bindings.rs` provides
  `Element.animate` (`waapiAnimate`): keyframe offsets, transform/opacity
  interpolation, `duration`/`delay`/`easing`/`fill`, `playbackRate`,
  `cancel`/`finish`, `onfinish`/`oncancel`, `currentTime`, `playState`,
  `finished`, `effect.getTiming/getKeyframes/setKeyframes`, writing inline
  style on `requestAnimationFrame`.
- **Custom-property capacity:** the fixed `CustomProperties` table was 8 slots
  and the real Manager body defines more, evicting `--je-time`/`--je-bounce`
  so every window effect ran at 0ms; raised to 48 slots (`style.rs`).
- **Verified:** `cargo test -p jawn-web --lib --features jawnjs` (842 passed),
  `cargo test -p jawn-web --test window_animations` (real
  `public/css/manager.css`: 15 keyframes, every effect class at each Window
  Effects level, a real `.wind.jawnos_effect_in` bounce with `animationend`
  and class re-add restart) and `a47_real_page` (6 passed). Details and
  follow-ups: `docs/window-animations.md`. Remaining: a true rotated-subtree
  layer path (current scale/rotation rasterizes per frame), `animationstart`/
  `animationiteration` delivery to JS listeners during `Page::frame` turns
  (currently delivered on `pump_async_at`), and `prefers-reduced-motion`
  matching.

### A6 site-isolation process switch landed 2026-12-27 (job 00000318)

- **A6.3 site-isolation process switch (job 00000318):** `WindowContentHost::navigate(url, html,
  now_ms)` in `engine/crates/jawn-web-host/src/content_process.rs` routes a window through
  `ProcessHost::navigate_view`. A same-site document is sent to the live guest as a `Navigate`; a
  cross-site URL switches the window to a content process for the new site, shuts the old guest
  down, clears `last_pixels` (no rendered frame, DOM or JS state crosses the origin boundary),
  spawns a new guest for the new site (a caller-built launch is retargeted to the new site's
  `--site`/`--profile`), and counts `site_switches`. The answer is a `WindowNavigation { switched,
  process, previous, released, site }` (exported from `jawn_web`). The new process inherits crash
  relaunch from `step`/`spawn_now`, re-navigating the window's current site. Tests:
  `window_content_host_switches_process_on_cross_site_navigation` (two scripted guests: site A
  never receives site B's document, the new guest renders its own pixels, same-site navigation
  stays in the process) and `window_content_host_captures_frames_and_restarts_after_a_crash`;
  `t/2209-jawn-web-a6-live-isolation.t` pins the source. Remaining: the desktop shell's
  untrusted route.

### A6 isolated host row binding landed 2026-12-27 (job 00000316)

- **A6.1 isolated host row binding (job 00000316):** `run_isolated_host` accepts
  `--content-view` and `--app-id`; `isolated_host_row_bound` binds the untrusted toplevel to
  the compositor row (`open_with_app_id`), reads `PageRowState` from `list`, drains
  `page-actions <id>` (close/minimize/fullscreen) and freezes the guest JS pump, input and
  presentation while the row is hidden/occluded/minimized/off-desk, keeping the content
  process, health poll and page-actions poll alive at `content_refresh`. Tests:
  `isolated_host_binds_to_a_row_only_with_a_page_id` and
  `t/2209-jawn-web-a6-live-isolation.t`.

### A6 desktop shell untrusted route landed 2026-12-27 (job 00000311)

- **A6.1 desktop shell untrusted route:** `desktop/jawnos_desktop/jawn_web_shell.py` routes a
  non-Manager `--url` (or `--url --untrusted`) to the isolated sandboxed jawn-web host:
  `url_is_manager(url, manager_origin)` classifies the origin, `untrusted_host_argv` drops
  `--first-party` and `--route-bridge` (adding `--content-view --app-id` when `JAWNOS_PAGE_ID`
  names a row), `fetch_untrusted_page` fetches the HTML with plain urllib (no Manager session),
  and `run_untrusted_view` writes the temp page and runs the host. Manager-origin URLs keep the
  first-party `Shell` path. Tests: `desktop/tests/test_jawn_web_shell.py` (untrusted argv,
  row binding, origin classifier, run/fetch and the `main` external-URL routing).

### jawn-web getComputedStyle offsets and window mount (2026-12-27, job 00000488)

- `layout_api.rs` `computed_style_json` now reports `top`, `right`, `bottom`,
  `left` and `zIndex` (from the style's `Length`s and `z_index`). Manager
  `windowPlaceRestore` (`public/js/manager/windows/02_fit.js`) reads a pinned
  window's `top`/`left` through `win.css(...)`; with those absent it treated
  them as 0 and moved a pre-dimensioned window to the top-left corner (the
  Music window opened at 0,0 instead of its saved place).
- `windowResponseFragment` (`public/js/manager/windows.js`) falls back to
  `document.createDocumentFragment()` when `<template>.content` is absent, so
  the real app-window mount path works in jawn-web.
- Tests: `layout_api::tests::computed_style_reports_offsets_and_z_index`,
  `layout_api::tests::calc_height_resolves_against_the_containing_block` and
  `t/1226-window-refresh.t` (which now also pins the taskbar cheap-stamp native
  window/dialog guards).
- `style.rs`/`layout.rs` keep a `height: calc(<percent> +/- <px>)` instead of
  dropping it (only `percent == 0` was read before): `.window_contents` uses
  `height: calc(100% - var(--navbar_h, 36px) + 2px)`, so its height was auto
  and the Music window's 240x317 content spilled out of the 240x210 frame.
- `layout_block` also carries a static block's definite content height to its
  children (`parent_height`), so `height: percent` and `height: calc(...)`
  resolve against a plain fixed-height parent too, not only a positioned
  ancestor (job 00000495).
- `StyleSheet` builds a rightmost-compound rule index (`RuleIndex`: id, class,
  tag, universal buckets) and `compute_style_for` iterates only those candidate
  rules in source order instead of scanning every stylesheet rule per element
  (job 00000494: ~1,400 elements with the Manager sheet took >40 s).
- **Measured on the table (2026-12-27, release host at v0.1.7596, 1280×800,
  jawnjs, `jawn_web_shell --capture --app`; box load average ~20):** the
  Folders window with the 221-file home listing finished in 53.0 s wall /
  36.3 s CPU (68.5 % of a core; it hung past 240 s before the index); Music
  24.3 s wall / 13.8 s CPU (56.9 %, was 18–27 s CPU); Gallery 44.2 s wall /
  13.0 s CPU (29.5 %, was 15–16 s CPU); the 3-file demo folder 21.4 s wall /
  12.6 s CPU; RSS 706 MB (822 MB on the home listing), 19 scripts executed,
  0 failed, 0 pump errors. Remaining render-path gap seen in the DOM probe:
  every `<img>` in Gallery (16) and Folders (42) reports no loaded size
  (`naturalWidth` undefined), so icons/thumbnails stay blank in a capture.

### top_navbar title-bar children unrendered in jawn-web (2026-12-27)

- Capturing the Manager with `--app music` at 1280x800 through jawn-web and
  comparing it with the same page in headless Chromium showed the Music
  window's `.top_navbar` painted wrong: the left app icon and window controls
  were clipped/mis-sized and the title panel covered the bar. Five engine
  fixes, each with a unit test:
  - `style.rs` `background: none` now clears `background`, `background-image`
    and `background-url`, so `.top_navbar .appointment_name { background: none }`
    drops the panel fill and border from manager.css:472
    (`style::tests::background_none_clears_the_color_and_image`).
  - `layout.rs` `intrinsic_content_width` sums the items of a row flex
    container (`flex-direction: row`) instead of taking the widest child, so
    `.navbar_buttons` measures its three 30px controls (90px) rather than 30px
    and no longer overflows the bar
    (`layout::tests::flex_row_intrinsic_width_sums_its_items`).
  - `layout.rs` `inline_block_atomic` treats a border-box `width` as the border
    box, so `.top_navbar { width: 100%; box-sizing: border-box }` fills the
    240px window instead of 234px
    (`layout::tests::absolute_border_box_width_uses_the_containing_width`).
  - `layout.rs` `layout_block` subtracts padding and border from a border-box
    `height` (and `min/max-height`), so the bar is 36px instead of 38px
    (`layout::tests::border_box_height_includes_padding_and_border`).
  - `style.rs` `width: auto` clears the replaced-element UA default width and
    `layout.rs` `intrinsic_content_width` derives an auto width from a definite
    height and the intrinsic ratio, so the square app icon is 26x26 rather than
    16x26 (`layout::tests::auto_width_img_with_definite_height_uses_its_intrinsic_ratio`).
- The dark-theme tint (`body.dark_theme [data-appt-tint]` in universal.css) is
  restored too: the fixed-size `CustomProperties` store held 48 slots and the
  real Manager page inherits 47 custom properties, so when the bar added
  `--appt-dark` and `--appt-dark-ink` the second new property overwrote the
  same overflow slot as the first and `--appt-dark` vanished. The store is now
  64 slots and overflows round-robin (no new property evicts the one added
  just before it); the bar paints `--appt-dark` as Chromium does
  (`style::tests::custom_properties_keep_new_values_when_the_store_is_full`).

## 60. Window animation follow-ups 2026-12-27 (job 00000490)

- **Scene transforms instead of per-frame raster:** `jawn-ui` adds a
  fixed-point `Affine2D` and `Node.transform`; `Scene` damages a node's visual
  bounds, paints transformed nodes through a transform target (axis-aligned
  fills stay one fill; rotated shapes scan-convert per row) and hit-tests by
  the inverse transform. `layout.rs` attaches the element matrix to the real
  scene nodes (translation fast path shifts bounds), keeping clips/actions;
  `shift_node` conjugates a node's transform when layout moves its box.
- **Hit-testing and boxes:** `BoxRecorder` records each element matrix and
  accumulates ancestor transforms in `layout_element_boxes`;
  `layout_element_boxes_with_animations` plus `LayoutBindings` feed live
  animation overrides, so `getBoundingClientRect` and `elementsFromPoint`
  follow a scaling animation.
- **Animation events on frame turns:** `Page` queues events sampled during
  `frame`/`scene` turns and `pump_async_at` dispatches them (queued first, then
  the current sync) to DOM and JS listeners; `animationstart` is covered with
  `animationend`.
- **prefers-reduced-motion and matchMedia:** `css.rs` parses
  `prefers-reduced-motion`, `hover`, `pointer`/`any-pointer` and height media
  features; `StyleSheet.reduced_motion` and
  `Page::set_prefers_reduced_motion` filter the Manager's 1ms reduced-motion
  rules and the animation sync reads the filtered sheet. `window.matchMedia`
  is a DOM shim over `__jawn_match_media` (`layout_api::match_media_json`).
- Tests: `cargo test -p jawn-ui --lib` (106 passed), `cargo test -p jawn-web
  --lib --features jawnjs` (856 passed), `tests/window_animations.rs` (5
  passed incl. the 1ms reduced-motion rule and the dock transitions),
  `a47_real_page` (6) and
  `a49_real_manager_js` (5).
- Gallery app ported to a read-only protocol screen (`UiGallery`, t/2111): album home and album tile view over the existing GuideGallery tile reader, with Back/Refresh and scroll/key navigation.
- **WebAudio device output landed 2026-12-27 (job 00000513 fix 4):** `window.AudioContext`/`webkitAudioContext` now exist in the jawn-web page shim over `jawnosWebAudio`; `CommandAudioSink` pipes interleaved f32le PCM to `JAWN_AUDIO_SINK` or the first `pw-cat`/`pacat`/`aplay`, and the `jawn-web host` loop pumps 20 ms blocks while the page's context is running (`__jawn_audio_output_start`/`_stop`/`_available`). Tests: crate audio tests + `t/2105-jawn-web-engine.t`; details in `docs/compositor-backed-engine.md`.

## 61. HTMLImageElement size properties and computed visibility/opacity landed 2026-12-27 (job 00000519)

- The DOM element shim reports `HTMLImageElement` `width`/`height` (the content
  attribute parsed as a number, else the cached natural size, else 0),
  `naturalWidth`/`naturalHeight` and `complete` (true for an empty `src` or a
  source the Page's image cache has resolved, success or failure). A new
  `__jawn_dom_image_info` host function reads the cache through
  `layout_api::image_info_json`; `LayoutBindings` carries the Page's
  `ImageCache` (`with_images`). `canvas` keeps its own width/height properties.
- `getComputedStyle()` reports `visibility` (`visible`/`hidden`) and `opacity`
  (`1`, `0.5`, `0`) from `ComputedStyle.visibility`/`opacity` in
  `layout_api::computed_style_json`.
- Tests: `layout_api::tests::computed_style_reports_visibility_and_opacity`,
  `layout_api::tests::image_info_reports_cached_natural_size_and_complete`,
  `dom_bindings::tests::jawnjs_image_element_props_and_computed_visibility_opacity`;
  `cargo test -p jawn-web --lib --features jawnjs` (856 passed).
### jawn-web desktop shell window identity/geometry and video native picture landed 2026-12-27 (job 00000513 fixes 2-3)

- **Window identity and saved geometry:** the desktop jawn-web host opens with `--window-id
  jawnos-desktop` (an xdg app identity, no page-row binding); the compositor lists it as
  native app `jawnos-desktop` and `jawn_web_shell.place_desktop_window` restores the
  `desktop.json` geometry (x/y/w/h inside the usable area, fullscreen, maximised) through the
  compositor `move`/`fullscreen` IPC instead of the floating 956x516 default.
- **Video engine native picture on the compositor:** `JawnDesktop.videoHost` is injected with
  `kind: "jawn-web"` and `native: true` when `video_wayland.available()` finds GStreamer's
  `waylandsink` pipeline; `BridgeActions` answers Music's `video_native` ops with
  `video_wayland.WaylandVideoHost` (a `jawnos-video-picture` waylandsink xdg toplevel placed by
  the compositor `move` IPC at the page picture rect). Windowed/theatre play; fullscreen
  "behind" is refused with a named error; `video_embed` answers `unavailable`. Tests:
  `desktop/tests/test_video_wayland.py`, `desktop/tests/test_jawn_web_shell.py`, `t/185`, `t/2175`.

## 62. CSS transitions and the Manager dock on jawn-web 2026-12-27 (jobs 00000514/00000517)

- **CSS transitions:** `style.rs` parses the `transition` shorthand and
  longhands (`top`/`right`/`bottom`/`left`/`transform`/`opacity`/`all`, times,
  timing functions, custom properties, `none`) into `TransitionSpec` slots;
  `anim.rs` compares each transition-carrying element's base style between
  syncs and samples running transitions into the existing `AnimationOverride`
  (now also insets), bumping the style generation and waking the host while
  running. The Manager's `body.jawnos_shell_ready` dock rules therefore animate
  the home's `bottom`/`top` and each face's `transform`/`opacity`.
- **Signed insets:** `style::parse_offset_length` keeps a negative inset and
  `layout::resolve_offset_length` resolves it without the zero clamp, so the
  dock's `bottom: -77px` tuck actually moves the backing and a reveal animates
  back.
- **DOM siblings:** `dom_bindings.rs` exposes `nextSibling`/`previousSibling`,
  element-sibling helpers and `hasChildNodes`. Real jQuery 3.6.1's `.children()`
  returned empty without `nextSibling`, so `jawnosDockAppsRender`'s
  `bar.children('.draggable_icon.dock_taskbar_face').remove()` left the previous
  faces behind (ten dock icons wrapping to a second row). `LIFECYCLE_JS` also
  advances `document.readyState` to `interactive` then `complete`.
- **Verified:** `cargo test -p jawn-web --lib --features wayland,jawnjs` (856
  passed), `tests/window_animations.rs` (5 passed: real dock transition specs
  and a render halfway through a 240ms `bottom` transition), and laptop Manager
  captures at 1280x800 (`web1-dock-before-duplicate-icons.png`,
  `web1-dock-fixed-visible.png`, `web1-dock-fixed-tucked.png`,
  `web1-dock-fixed-mid-transition.png`). Details: `docs/window-animations.md`.

## 63. CSS/template headless audit fixes 2026-12-28 (job 00000554)

- **Headless audit:** `oracle_probe` rendered reduced pages built from `public/css` and template inline styles. Baseline boxes showed an absolutely positioned `inset: 0` overlay with no laid-out box, dropped `calc(25px + env(safe-area-inset-bottom, 0px))` padding, unsupported `color-mix(...)`, and a `display: contents` wrapper still generating a box.
- **Fixes:** `engine/crates/jawn-web-dom/src/style.rs` parses the `inset` shorthand (one to four sides, `auto`, lengths and percentages), substitutes known safe-area/titlebar/keyboard `env()` fallbacks before `var()`/`calc()` resolution, and parses srgb `color-mix()` with premultiplied alpha; `engine/crates/jawn-web-dom/src/layout.rs` treats normal-flow `display: contents` elements as transparent wrappers and recurses into their children; `engine/crates/jawn-web-dom/src/layout_api.rs` reports the computed `contents` display.
- **Verification:** `cargo test -p jawn-web parses_inset_env_and_color_mix`; headless `oracle_probe` before/after reports `#inset` at `0,0 120x120`, `#envpad` height 43 versus 28, mixed background `#e3edff`, and no `#wrap` box while `#child` remains at `0,120 40x20`.

## 64. pointer-events hit testing landed 2026-12-28 (job 00000563)

- **Why:** Manager CSS and templates use `pointer-events: none` on overlays, shims, rulers, close/effect layers and decorative SVG, with `auto`/`all` re-enabling interactive children. jawn-web parsed no property and hit testing could still choose a `none` box.
- **Fix:** `engine/crates/jawn-web-dom/src/style.rs` stores inherited `pointer_events`, parsing `none` versus `auto`, `all` and the SVG painted values; `engine/crates/jawn-web-dom/src/layout.rs` records the computed flag on each `ElementBox`; `engine/crates/jawn-web-dom/src/forms.rs` skips false boxes in `Dom::element_at_point`, so host pointer input and `elementsFromPoint` target the element below; `engine/crates/jawn-web-dom/src/layout_api.rs` keeps root fallback boxes hit-testable.
- **Tests:** `style::tests::pointer_events_parse_and_inherit` and `forms::host_input_tests::pointer_events_none_overlay_passes_through_hit_test`; `cargo test -p jawn-web pointer_events` (2 focused tests passed). Follow-up to the CSS/template audit in job 00000554.

## 65. CSS cursor property landed 2026-12-29 (job 00000747)

- **Why:** the desk's rules set `cursor` on every clickable control (buttons, selects, ARIA roles, `.hover`, `.hover_shown`, images) through the themed `--jawnos-cursor-*` variables; jawn-web parsed no `cursor` at all, so the own engine showed the plain arrow everywhere.
- **Style:** `engine/crates/jawn-web-dom/src/style.rs` adds inherited `ComputedStyle::cursor`, parsing keyword values and comma-separated `url()` lists with optional hotspots (the last keyword wins, so `url('/cursors/sets/outline/pointer.png') 12 7, pointer` resolves to `pointer`; a list with no keyword keeps the inherited cursor). `inherit`/`unset` take the parent's cursor and `initial` resets to `auto`. `engine/crates/jawn-web-dom/src/layout_api.rs` reports `cursor` in `getComputedStyle()` and adds `cursor_at_point(document, sheet, boxes, x, y)`, which picks the topmost `pointer-events` box and resolves its computed cursor.
- **Host:** `engine/crates/jawn-web-host/src/page.rs` exposes `Page::cursor_at` over the viewport-filtered sheet; `engine/crates/jawn-web/src/bin/jawn_web.rs` tracks the pointer in the main loop and changes the window cursor when the shape under it changes.
- **Window backends:** `engine/crates/jawn-ui/src/cursor.rs` defines the shared `Cursor` enum and drawn ARGB8888 cursor masks (arrow, hand, I-beam, crosshair, move, blocked); `wayland.rs` uploads the picture as a `wl_shm` cursor surface and calls `wl_pointer.set_cursor` with the enter serial; `x11.rs` maps the shape to an X cursor font glyph with `XCreateFontCursor`/`XDefineCursor`. Theme `url()` cursor images are not fetched yet; the keyword fallback paints.
- **Tests:** `engine/crates/jawn-ui/src/cursor.rs` (3 unit tests), `style::tests::cursor_property_parses_keywords_urls_and_inherits`, `layout_api::tests::computed_style_reports_cursor_and_cursor_at_point_picks_the_pointer_events_box`, `page::tests::cursor_at_picks_the_css_cursor_of_the_box_under_the_point`; `t/2264-jawn-web-cursor.t` pins the sources.
## 59. Real Manager page XHRs settle: isPlainObject, native toString, settle drain 2026-12-27 (job 00000483)

- **Why `$.getJSON` / `$.ajax` on the real Manager page never worked:** jQuery 3.6.1's `isPlainObject` checks `Object.prototype.hasOwnProperty('constructor') && proto.constructor` and compares `Function.prototype.toString.call(Ctor)` with `Function.prototype.toString.call(Object)`, and `Object.prototype.toString.call(obj) === '[object Object]'`. jawnjs had no `Function.prototype.toString` (functions inherited `[object Function]`), no own `constructor` on `Object.prototype`/`Array`/`String`/`Number`/`Function` prototypes, and reported `globalThis` as `[object Object]`. So `isPlainObject` was always false: `jQuery.ajaxSetup` replaced the Ajax converter table instead of merging (leaving only `text script`, every JSON reply became `parsererror: No conversion from text to json`), and jQuery UI's `widget.extend` recursed through `window.window` and DOM node properties. `engine/crates/jawnjs/src/runtime.rs` now installs `Function.prototype.toString` (`function Name() { [native code] }` for natives, `function Name() { [code] }` for user functions), own `constructor` on those prototypes, `[object Window]` for `ObjKind::Global`, and `new Foo()` reads `Foo.prototype` through `read_member` so the lazily created prototype (with its own `constructor`) is linked; `DOM_SHIM_JS` in `dom_bindings.rs` puts node wrappers on a `nodeProto` with `constructor = Node` so `isPlainObject(node)` is false. `jquery-ui.js` now runs cleanly (was `call stack budget exceeded`), and on the live Manager page `jQuery.isPlainObject({})` is true, `jQuery.ajaxSettings.converters` keeps all five converters, and `$.getJSON('/manager/appointment_viewer')` / `$.getJSON('/manager/shell/rooms')` resolve.
- **The `render --settle-ms` XHR non-completion was the settle loop, not `XhrHub`:** the first `pump_async_at` runs every timer that fell due while the page loaded; those timers queue ~22 XHRs (`/manager/debrief` 112 KB, `/manager/shell/rooms`, `/manager/window_retriever`, the bridge POSTs — the page's own `/manager/appointment_viewer` included), the synchronous fetches take seconds, and the loop then exited at the deadline before a second pump could deliver the readystatechange/load events. Two fixes: `bin/jawn_web.rs` after the deadline keeps pumping (65536-byte chunks) while `page.has_pending_async()` or a timer is due, bounded to 128 pumps (render is headless, so `next_wakeup_ms` drops the async immediate when hidden — `has_pending_async` covers it); and `XhrHub::pump_at` delivers every collected event even when an earlier handler throws (it returns the first error after the batch) instead of `?`-aborting and starving later requests' events in the same turn.
- **jQuery's content-type guess and the desk paint needed three more jawnjs/engine gaps:** regex `^`/`$` in multiline mode now treat every JS line terminator (CR/LF/LS/PS) and `.` excludes them all, so jQuery's `/^(.*?):[ \t]*([^\r\n]*)$/gm` response-header parser reads CRLF headers (`/manager/debrief` without `dataType` was arriving as a string and `jawnosStoreFold` threw `Object.keys called on non-object`); `String.prototype.localeCompare` (case-insensitive collation, then code order) is implemented for the desk's label sorting; and the canvas 2D shim plus `Path2D` gain `arcTo` (current-point tracking in `beginPath`/`moveTo`/`lineTo`/`rect`/`roundRect`/curves/`arc`/`ellipse`, tangent arc derived and drawn with `lineTo`+`arc`), which `roundRectPath` in `clickfx.js`/`clothesline.js` needs for every pill and rounded card. The desk canvas now paints the clothesline pill row on the live Manager page (laptop Desktop screenshot `jawn-web-page-load-20261227-1647.png`).
- **Settle drain bounds:** the drain uses 4 MiB XHR chunks (the 112 KB debrief lands in two pumps) and gives two pumps after the deadline while `Page::has_pending_xhr()` is true (a new getter that excludes an open WebSocket, so a live page's socket and re-arming timers cannot keep render pumping forever); cap 64 pumps.
- **Tests:** jawnjs lib 105 tests (incl. `runtime::tests::{function_prototype_to_string_and_prototype_constructors, global_object_is_window_and_the_plain_object_shape_holds, string_locale_compare_orders_case_insensitively}`, `regex::tests::multiline_anchors_accept_crlf_line_breaks`), `xhr::tests::xhr_pump_delivers_sibling_events_after_a_throwing_handler`, `tests/canvas_path2d.rs::arc_to_rounds_a_corner_on_the_context_and_path2d`. Verified on the laptop against the live Manager: 17 page scripts, 0 failures; `jq-appt-ok`, `jq-rooms-ok`, raw XHR 200, `deb=object:239`, `nodt=object`; `[object Window]`, own `constructor`, `function Object() { [native code] }` in the page.
- **Still open:** the desk printer canvases (`#leaderboard`, `#clockface`, `#calendar`, `#narrator`, `#timeline`, `#continent`) stay unpainted because the Manager's `calculator()` skips `/manager/appointment_viewer` in desk mode (`localStorage.layout == 'desk'`) and they size from the hidden `#background` (1×1); the desk canvas itself paints. A canvas pump currently takes seconds when `deskRender` repaints the pills (shadow passes), worth profiling next.





- **jawnjs GC reclaims closures and promises landed 2026-12-27 (job 00000513 fix 5):** every `Function`/`Promise` was a conservative root, leaking closures, bound functions, handlers, promise executors and await suspensions on a long-lived page. Native closures now record their captured heap ids (`native_captures`) and only opaque ones stay roots (`native_root`); module namespaces, private brands and the call stack are traced; await reactions release their root when the continuation is consumed. Test: `engine/crates/jawnjs/tests/gc_reclaims_closures_and_promises.rs`; details in `docs/compositor-backed-engine.md`.
- **jawn-web host `run_page` installs the browser host functions landed 2026-12-27 (job 00000529):** the host path was missing media/WebAudio (no `AudioContext` on the Manager page), IndexedDB, Cache Storage, service worker, WebAuthn, WebGL, RTC, trust, history, clipboard and URL; `run_page` now installs the same set as `run_scripts_for_url`. Test: `tests::run_page_installs_media_web_audio_and_the_rest_of_the_browser_host_functions`.
- **WebAudio `param.value` assignments landed 2026-12-27 (job 00000531):** `gain.gain.value = x` and friends now call the host setters (accessor `value` in `makeParam`), so a gain set by plain assignment scales the rendered oscillator; test `tests/a47_audio_param.rs`.

## A6 remainder live verification and v1 cutover results 2026-12-29 (job 00000500)

- **A6.2 privileged jail:** box (dev) and laptop (`vivotop`) passed all three forked-child enforcement tests without skipping — `user_namespace_isolation_is_enforced_in_a_forked_child` (user+pid namespaces), `seccomp_filter_blocks_unlisted_syscalls_in_a_forked_child` (fork and `AF_INET` denied by seccomp) and `mount_isolation_pivots_to_a_minimal_root_in_a_forked_child` (`/etc/passwd` and `/proc/self/uid_map` denied after `pivot_root`) — run as `cargo test -p jawn-web-host --lib <test> -- --nocapture`. On the phone (SM-S721W, Android 6.1.162) `unshare -Ur/-Urp/-Urm true` from the app uid shell returns `unshare: Invalid argument` and no `libjawn_web_host.so` guest binary is staged at `/data/data/<pkg>/files/usr/lib/`, so the jail is unavailable until the A8.2 guest binary is shipped.
- **A6.3 switch/crash:** box and laptop both passed `window_content_host_switches_process_on_cross_site_navigation` and `window_content_host_captures_frames_and_restarts_after_a_crash` (2 passed each). The live row-bound compositor run is not available on these machines (headless dev box with no `jawnos-compositor`; laptop is XFCE/X11 with no Wayland compositor) and remains for a compositor-session machine; `t/2209-jawn-web-a6-live-isolation.t` pins the row binding and switch/crash coverage.
- **A6.4 production update channel:** feeds decided at `https://dl.jawnos.ca/jawn-web/stable.txt` and `https://dl.jawnos.ca/jawn-web/working.txt` (same `dl.jawnos.ca` host as `desktop_release.json`). `scripts/build_web.pl` stamps `perl/web/jawn-web.update` (version, channel from `JAWN_WEB_CHANNEL`, sha256, size); publish the staged host + sidecar to the feed, apply with `jawn_web_update --host perl/web/jawn-web --apply ARTIFACT`, roll back with `--rollback` using `.previous`/`.update-state`; digest/size and crash-rollback tests are `a6_update_cadence.rs` and `t/2210`.
- **v1 cutover:** `t/2213-jawn-web-a11-default-flip.t` passes (15/15). Probes with `JAWNOS_JAWN_WEB` set on box and laptop (`--engine auto --probe`) both report `"engine": "jawn-web"`, `"available": true`, runtime `jawnjs`, features `host/js_runtime/console/threads`, capabilities `bridge/profiles/downloads/webauthn/console/threads` with `rtc`/`getUserMedia`/`displayCapture` false (declared floor). The phone now loads the Manager page in the jawn-web host over loopback (A8.1 cleared, job 00000368); the app's saved engine choice keeps WebView rollback available.

- **A9.2 on-device re-check: adb route and device confirmed; native host/provider gap blocks dump/focus; quiet window pending (2026-12-29, job 00000325):** the SM-S721W (Android 17, serial `R5CXA36QAZR`, USB transport 2) is adb-connected to the laptop and stable via the house route `perl scripts/remote_machine.pl ssh laptop -- /usr/bin/adb ...`; the dev box and the phone's own Termux/SSH shell (`u0_a369`, `untrusted_app_34`) have no adb transport and are blocked from `input`/`am`/`dumpsys` and from reading secure settings, so the laptop house-user adb server (absolute `/usr/bin/adb`; `/usr/bin/adb start-server` as the house user if a non-interactive SSH session first shows an empty device list) is the supported path; `mCurrentFocus` was the legacy WebView `JawnUiLauncher`. Interactive `uiautomator dump`, TalkBack traversal and focus-through-bridge were held off in this window because the single phone is shared with the A8.3 on-device parity slice and a concurrent A8.4 background/active power (CPU/PSS/battery) baseline — taps, screen-on, audio and accessibility queries skew that measurement; a short read-only adb slot is taken after the baseline. The binding on-device gap is the app host/provider, not adb: on the current stable 1579 / 0.118.581 the jawn-web pilot host `JawnNativeWebActivity` is not packaged (`am start` Error type 3 / resolve "No activity found"; the `JawnUiLauncher` WebView is foreground), so the empty Dec-26 (build 1554 / 0.118.556) dump (~1.5 KB, no page nodes) is expected to persist — there is no jawn-web SurfaceView host or virtual tree for TalkBack/uiautomator to see. The in-progress app-shell worktree `~/jawnos-app/worktrees/accessibility-expand` (`agent/accessibility-expand`, head `52a3e723`, builds through 1480 / app 0.118.481) adds `app/src/main/java/com/jawnos/app/JawnAccessibilityService.java`, `app/src/main/res/xml/jawn_accessibility.xml` and snapshot/context-action bridges with privacy gates and audit, but it is unlanded, trails stable, and whether it provides the jawn-web virtual `AccessibilityNodeProvider` for `JawnNativeWebActivity` (rather than the assistant screen-reader) is unverified; no page nodes are exposed until the native host plus that provider land, build and install. The Rust bridge (`accessibility::snapshot_json`/`node_json`, `perform_action`, the `jawn_web_android_accessibility_json`/`_action` FFI) remains model/FFI plus the contract and parity tests. Remaining for job 00000325: the short read-only post-baseline adb/uiautomator confirmation (expected: no jawn-web nodes until the host ships), the landed native host plus app `AccessibilityNodeProvider`/`performAction` consuming the FFI, then TalkBack/focus verification and the per-device pass record; the Linux AT-SPI side is already measured (A9.1).


### A11.2 live-host measurement (2026-12-29, job 00000331, corr web-a112; partial: harness + self-tests landed, persistent-host idle numbers pending)

- **What the loop measures / targets:** an idle live jawn-web host view against the roadmap targets **<3% idle CPU** and **<800 MB PSS** (`ROADMAP_TARGETS` in `desktop/jawnos_desktop/jawn_web_shell.py`). `sample_host(pid, seconds, proc_root, clock_ticks, sleep_fn, now_fn)` reads `/proc/<pid>/stat` (utime+stime ticks → CPU % of one core), `/proc/<pid>/status` (VmRSS + voluntary/nonvoluntary context-switch wakeups), `/proc/<pid>/smaps_rollup` (PSS; RSS fallback), computes `wakeups_per_s`, `rss_mb`, `pss_mb`, and a `meets_targets` map (`idle_cpu`, `pss`); a missing/dead pid returns `{ok:false,error}` instead of raising. The CLI `python3 -m jawnos_desktop.jawn_web_shell --measure-pid <pid> [--measure-seconds S]` prints one JSON line and exits before any GUI, ticket or display startup.
- **Audit integration:** `perl scripts/webui_audit.pl --jawn-web-pid <pid>` parses the flag into `$opt{jawn_web_pid}`, and `webui_audit_jawn_web_live` runs the python helper with `PYTHONPATH=$root/desktop`, decodes the sample, and the human/JSON report renders `live jawn-web host pid … (window): CPU …%, PSS … MB, RSS … MB, wakeups …/s | targets: idle CPU <3% …, PSS <800 MB …` beside the existing `power_audit.pl --pid` client-tree sample (jawnos-desktop / jawnos-qt WebEngine children) used as the Qt/WebEngine baseline. The connected page's `webuiDiag` answer supplies frame pacing, timers, JS heap and DOM counts; the first-party route bridge / ws tunnel is the live socket path the shell proxies.
- **Tests pinning it:** `desktop/tests/test_jawn_web_shell.py` `JawnWebLiveMeasurementTests` — `test_sample_host_reads_cpu_pss_rss_and_wakeups` (fake `/proc` tree: 20 ticks / 100 Hz over 2 s → 10.0% CPU, 20→32 ctxt switches → 10.0 wakeups/s, 2048 kB RSS = 2.0 MB, 1024 kB PSS = 1.0 MB, targets `{idle_cpu_pct:3.0,pss_mb:800.0}`, `meets_targets` idle_cpu False / pss True), `test_sample_host_reports_a_missing_process` (pid 999999 → `ok:false` + error), and `test_cli_measure_pid_prints_json` (`main(["--measure-pid", os.getpid(), "--measure-seconds", "0.1"])` → rc 0, stdout JSON `ok:true`, matching pid). `t/2212-jawn-web-a11-live-measure.t` greps the shell/audit/test/doc contract, runs `perl -Ilib -c scripts/webui_audit.pl` and `python3 -m unittest desktop.tests.test_jawn_web_shell`.
- **Reference one-shot numbers (startup+render, NOT an idle loop):** the existing `scripts/jawn_web_measure.pl` `measure_page` run on the laptop was about **0.99 s wall, 0.54 s CPU, ~147 MB PSS**, with **2 page scripts failing** in that render (a render-quality caveat from the capture/measure output, not a live idle-host sample). That runner exits after a fixed frame count; the Android `--preload` path is an ephemeral NDK `LD_PRELOAD` micro-benchmark (cpu_ms 0, ~15 MB measure process), not a persistent idle host.
- **Per-machine live idle status — dated gaps, not guessed:**
  - **Box/dev + laptop:** the persistent own-engine desktop view is `desktop/jawnos-desktop --engine jawn-web` → `jawn_web_shell.py` → the `jawn-web host` Wayland/X11 window with the ticket loopback proxy. In this headless agent session no persistent jawn-web host view was running/reachable to sample, so a live idle CPU/PSS/wakeups/frame number is **not recorded yet**; the sampler, CLI and audit path are landed and self-tested. Fill on a desktop session: start the jawn-web view, note the host pid, run `python3 -m jawnos_desktop.jawn_web_shell --measure-pid <pid> --measure-seconds 4` (or `perl scripts/webui_audit.pl --jawn-web-pid <pid> [--json]`), compare to the Qt WebEngine `power_audit.pl --pid` client baseline and the <3% / <800 MB targets, then append the measured row.
  - **Phone:** the persistent jawn-web-android host is blocked — stable 1579 / 0.118.581 lacks `JawnNativeWebActivity`, and the `AccessibilityNodeProvider` / native-host packaging is unlanded in `~/jawnos-app` (jobs 00000797, 00000812; parents 00000322 / 00000325). The only phone numbers are the ephemeral `jawn_web_measure.pl --peer phone` preload micro-benchmark and the legacy WebView HOME/background top/meminfo (A8.4, v0.1.7911) — neither is a jawn-web native idle host; the phone live jawn-web row stays a dated gap pending the dev/pilot host build and a coordinated device window (00000797).
- **Verify:** `perl -Ilib -c scripts/webui_audit.pl`; `python3 -m unittest desktop.tests.test_jawn_web_shell`; `perl scripts/run_tests.pl t/2212-jawn-web-a11-live-measure.t t/2105-jawn-web-engine.t`.


### A11.2 live-host measurement — dev box real Manager page (2026-12-30 18:39 EST, job 00000331, corr web-a112)

- **Setup:** `jawn_web_shell.Shell` (`start_proxy` + `injected_page` + `host_argv` = `host --url http://127.0.0.1:<proxy>/manager --runtime jawnjs --first-party --route-bridge --window-id … --width 1024 --height 600`, 160,872-byte injected page from the live login session) ran the staged `engine/target/release/jawn-web` host on a private Xvfb X11 display, 15 s warm-up then two `sample_host` 8 s windows.
- **Measured:** page scripts `16 executed, 0 skipped, 0 failures`; sample A **54.22% CPU of one core, PSS 574.6 MB, RSS 576.7 MB, 185.2 wakeups/s**; sample B **51.74% CPU, PSS 574.6 MB, RSS 576.8 MB, 466.4 wakeups/s**. The <800 MB PSS target holds; the <3% idle CPU target does **not** for the visible live Manager page (timers/companion work), like the laptop real-page 20–99% CPU / ~1.3 GB PSS in A4.7/A4.11.
- **Frames / gaps:** presented frames were not counted on the X11 path (no `WAYLAND_DEBUG` commit count; the 2026-12-26 headless Wayland zero-commit row stays the idle-frames number). The box and laptop rows are recorded in the next section; the phone persistent native host remains a dated gap (still blocked on the dev/pilot APK, jobs 00000797, 00000812).


### A11.2 live-host measurement — box and laptop, real Manager page (2026-12-30 18:40–18:46 EST, job 00000331, corr web-a112)

- **Method (same harness on each machine):** `jawn_web_shell.Shell` (`start_proxy` + `injected_page` + `host_argv`: `host --url http://127.0.0.1:<proxy>/manager --runtime jawnjs --first-party --route-bridge --window-id jawnos-desktop --title JawnOS --width 1024 --height 600 <view.html>`) against the machine's own live login session, 18 s warm-up then two 10 s `sample_host` windows; presented frames = `wl_surface#N.commit` lines in `WAYLAND_DEBUG=1` stderr between sample start and end. `table` (v0.1.8140, staged `perl/web/jawn-web` Dec 30 16:01) ran under a private `jawnos-compositor --headless 1280x720` (`XDG_RUNTIME_DIR=/tmp/jwrt-*`); laptop `vivotop` (v0.1.8144, staged host Dec 30 15:28) under headless Sway 1.12 (`WLR_BACKENDS=headless WLR_RENDERER=pixman`, private runtime dir); Zed/XFCE and the live sessions were not touched.
- **Fresh live host, real Manager page:**

| Machine | Session | Page (scripts) | CPU of one core | PSS / RSS | Wakeups/s | `wl_surface.commit` in 10 s |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| `table` box | headless compositor | 352,136 B | 38.18% / 39.98% (earlier run 36.86% / 37.38%) | 206.3–206.5 / 207.4–209.3 MB | 89.0 / 65.0 (earlier 147.6 / 160.6) | 0 / 0 (2 before the windows) |
| laptop `vivotop` | headless Sway | 169,538 B (16 scripts, 0 failures) | 56.96% / 51.10% (earlier 62.55% / 64.53%) | 655.5 / 631.1–658.5 MB | 175.1 / 227.0 (earlier 229.4 / 227.4) | 0 / 0 (2 before the windows) |

- **Box live desktop view already running on the compositor session (pid 4439, `--window-id jawnos-desktop --width 1366 --height 738`, ~27 h uptime, v0.1.8140):** two 10 s samples gave **96.58% and 96.78% of one core, PSS 1005.8 MB / RSS 1008.7 MB, 102.8–177.3 wakeups/s** (both targets unmet). Same Manager page (352,136 B); the difference from the fresh 1024x600 run (38–40% / 206 MB) is recorded as observed, not explained (window size, long-lived timers/companions or accumulated heap are candidates); frames were not counted on the running process.
- **Against the targets and the Qt baseline:** the <3% idle CPU target is **not met** for the visible live Manager page on any machine (38–54% dev box Xvfb, 51–65% laptop, 97% box long-lived view); the fresh hosts present **0 frames** in the idle sample windows (2 initial commits), so this is jawnjs/timer/companion work, not rendering. The <800 MB PSS target holds on the fresh views (206–656 MB) and fails on the box's 27-h desktop view (1005.8 MB). Baseline: Qt WebEngine box §1 renderer ~49% + app ~34% of one core idle; laptop 23–50% CPU / ~920 MB RSS (same-day Qt live tree 103.67% of one core / 875.9 MB PSS, 2026-12-26).
- **Phone:** live jawn-web host row remains a dated gap — the phone is reachable over SSH and runs app 1622 / 0.118.624 with `.app.JawnNativeWebActivity` in the manifest, but there is no adb transport or scriptable launch (app-uid `am`/`monkey`/`settings` refused; `DeviceService` accessibility off) and `web_engine = webview` (A8.1 re-check 2026-12-30, job 00000320; follow-up job 00000918); the A8.4 WebView baseline and `--peer phone` preload micro-benchmark are not this row.
- **Verify:** `perl scripts/run_tests.pl t/2105-jawn-web-engine.t t/2212-jawn-web-a11-live-measure.t` (docs-only record).
- **Perf P1/P2 re-measure (2026-12-30, jobs 00000947/00000948):** the live view now runs page JS on a `PageWorker` thread and paint/raster on a separate `jawn-web-raster` thread. On the table's fresh authenticated Locked page (1366×738, 18 scripts 0 failures) a click during the screensaver rAF loop handled in 133 ms (layout 42 ms + dispatch 50 ms + prepaint 41 ms; the trace's `queued_us` was measured at the end of handling, not as queue wait — corrected in 00000968 below). Synthetic budget test: click-to-paint 12 ms under a full-frame rAF style load, per-thread CPU ticks page 6 / raster 41 over 400 ms. The 27 h live view (pid 4439) was not restarted and remains at 97.6 % CPU / 1005.8 MB PSS. Details: `docs/engine-a-compatibility.md` ("jawn-web perf P2").
- **Long-lived idle re-measure (2026-12-30, job 00000921):** live pid 4439 (old build, 27 h) 99.56 % CPU of one core, PSS 1006.1 MB / RSS 1009.0 MB, 8.2 wakeups/s, one thread; fresh new-build host on the same Manager page at 1024×600: 111.84 % CPU summed across page+raster threads, PSS 208.3 MB, 37.1 wakeups/s (918.4 before the UI wake fix); screensaver rAF ~129–181 ms/frame is the <3 % idle-CPU miss; restart deferred while the desktop proxy returns 401 (00000966). Details: `docs/engine-a-compatibility.md` ("long-lived desktop view idle cost").

### A8.2 content mode load=0: the real engine error now surfaces (2027-01-02, job 00001427, child of 00000312)

- **Finding:** on app 0.118.632 `JawnNativeWebActivity` attaches the content Surface and calls `JawnWebEngine.contentLoad(...)`, which returned 0 and logged `native web: engine rejected page: ` with an empty reason. `JawnWebEngine.error()` reads `nativeError()` in `android/app/src/main/cpp/JawnWebAndroidJni.cpp`, which returned only `engine().error` - the dlopen/dlsym error of `libjawn_web_android.so` (empty when the library loaded). The Rust ABI's `jawn_web_android_error()` (`jawn_web-android/src/abi.rs` `set_error`, the LAST_ERROR thread-local carrying the actual refusal, e.g. "content load needs an attached Surface" or the guest launch/handshake `ProcessError`) was never read.
- **Fix (dev-box):** `nativeError` now falls back in order: the dlopen error; a named message when the library loaded but `jawn_web_android_content_load` is missing (an APK/runtime copy that predates A8.2); the Rust `error_text()` (dlsym `jawn_web_android_error`); and a last-resort sentence instead of an empty string. The activity's existing log lines therefore show the real refusal reason on the next device run.
- **Pinned:** `android/scripts/t/native-web.t` (three `nativeError` assertions).
- **Remainder (device):** the root cause of the content-load refusal on the phone (guest exec/launch or handshake) needs one device run now that the error text is surfaced; the phone was offline after the A8.3 window (USB unplugged). 00001427 and 00000312 stay open; no `Jawn-Job` trailer.

### A9 host-side AT-SPI service landed; A9.2 on-device row dated (2027-01-02, job 00000313)

- **Landed `engine/crates/jawn-web-a11y/src/atspi_host.rs`:** the shared state between a running jawn-web host loop and its session accessibility-bus thread. `AtspiHost::refresh(AtspiWalker)` publishes the page tree from the host loop, `serve_host(connection, &host, bus_name, max_messages)` answers AT-SPI calls from the latest snapshot (rebuilding `AtspiBridge` per call), and `Component.GrabFocus`/`Action.DoAction` become `HostA11yRequest`s (`take_request` for the host loop to apply to the live DOM; a stale handle answers false). Re-exported at `jawn_web::*` beside the bridge; `AtspiWalker` derives `Default`.
- **Tests:** `cargo test --offline -p jawn-web-a11y` 19 passed (3 new `atspi_host` tests); `cargo test --offline -p jawn-web --test a9_atspi_host` 1 passed (`host_service_answers_from_the_latest_snapshot_and_records_requests`, a scripted bus socket); pinned by `t/2211-jawn-web-a9-atspi-bridge.t`.
- **A9.2 on-device observation (cited from the A8.3 device window, app 0.118.632, in-process host attached 1080x2340):** `uiautomator dump` on `JawnNativeWebActivity` returns only `FrameLayout > LinearLayout > android.view.SurfaceView` (bounds [0,0][1080,2340]) with no page nodes - the Kotlin `AccessibilityNodeProvider` in the external `~/jawnos-app` repo is still the missing piece; the phone went offline (USB unplugged) before `jawn_web_measure.pl --peer phone --a11y` could run. Recorded as the dated A9.2 device row, not a pass.
- **Still open:** the content-process accessibility IPC and host binary wiring (`WindowContentHost`/`ContentProcessSession` have no accessibility request, so `jawn_web.rs` does not yet start the bus thread) is a follow-up job; the app-side Android provider and device row stay 00000325/00000812. Laptop stays the 2026-12-26 AT-SPI row.

### A9.2 app-side provider/packaging trace + JNI contract mapping (2026-12-29, job 00000812 / web-a812, parent 00000325; open remainder, no device pass)

- **Corrected branch premise.** The stale app worktree `~/jawnos-app/worktrees/accessibility-expand` (`agent/accessibility-expand`, head `52a3e723`, builds 1474-1481 / app 0.118.475-481) is **already merged into app `jawnos`**: in that worktree `git rev-list --left-right --count jawnos...agent/accessibility-expand` = `184 0` (jawnos-only 184, branch-only 0); the assistant accessibility commits (`6edf28f8` context/action bridge, `855822ed` v0.118.481, `52a3e723` circle-to-look, `b0f87fce` locator-fixes merge) are reachable from `jawnos`, and the worktree was 184 behind. Per leader #00001605 the continuation uses a **fresh** app worktree from latest `jawnos` (`~/jawnos-app/worktrees/a11y-host-provider`, `agent/a11y-host-provider`, based on `b6d9511c` v0.118.582), not the merged 184-behind tip.
- **What the merged accessibility service is (and is not).** `app/src/main/java/.../JawnAccessibilityService.java` (2020 lines on jawnos HEAD; 1518 on the stale branch) + `res/xml/jawn_accessibility.xml` + manifest service entry (lines ~1081-1086) are the **assistant / tracked-external-package** bridge: it observes real `AccessibilityNodeInfo`/`AccessibilityWindowInfo` trees for configured packages, keeps snapshot/context/action + privacy/audit rings, does circle-to-look region text, and its `performAction` references (~858, ~1003-1009) dispatch actions on the active external window. It does **not** populate a virtual DOM for the jawn-web native SurfaceView and has no `AccessibilityNodeProvider` / `AccessibilityDelegate` / `addVirtualView` / host virtual-id wiring. That in-host virtual tree is the open A9.2/00000812 component.
- **Packaging / native-host trace (root-cause direction).** On app `jawnos` HEAD 0.118.582 the jawn-web pilot host **is present in source and manifest**: `JawnNativeWebActivity.java` (406 lines; `native host …`), `JawnWebBridgeHost.java`, `JawnWebBridges.java`, `JawnWebEngine.java` (loadLibrary + the block of `native` lifecycle/touch/ime/bridge methods), `JawnWebViewActivity.java`, `JawnWebNotifyHost.java`, `JawnWebGuard.java`, `JawnWebIntent.java`, `JawnWebUrl.java`, `JawnWebEnginePref.java`, `app/src/main/cpp/JawnWebAndroidJni.cpp`, and the manifest declares `.JawnUiLauncher` (~745), `.JawnAccessibilityService` (~1081-1086 + `@xml/jawn_accessibility`), and `.JawnNativeWebActivity` (~1166). Yet the released stable phone build **1579 / 0.118.581** resolves no `JawnNativeWebActivity` (`cmd package resolve-activity` / manifest components show only `.JawnUiLauncher`) while packaging `lib/arm64/libjawn_web_android.so` + `libjawn_web_host.so` (web-a81 v0.1.7928 / ticket 00005636; corroborated by A8.3 v0.1.7912 / ticket 00005619, A8.4 v0.1.7911 / ticket 00005618, A9.2 v0.1.7915 / ticket 00005622; laptop house-user adb `R5CXA36QAZR` SM-S721W). Direction: a **release-channel / variant / publish + pilot-dev host** gap — the stable release APK is built/published from a variant/state that excludes the pilot Activity even though the engine prebuilt `.so`s ship in `jniLibs`; it is not a missing class or manifest line on jawnos HEAD. The pilot 1576 / 0.118.578 loopback Manager boot + bridge/live socket worked (job 00000368); the remote `:45545` ConnectException is the done child blocker of 00000320 (app/network fetchPage, not the Rust engine). Per leader #00001605, Rule-1 version bump / `app_build.pl` / `app_publish.pl` / release engineering are **not** done by the agent — release stays on the owner/pilot path; on-device dump/focus stays blocked and documented under 00000797 + 00000320.
- **JNI / FFI state.** The Rust C ABI already exports the two helpers (`engine/crates/jawn-web-android/src/abi.rs`): `jawn_web_android_accessibility_json() -> *const c_char` (thread-local flat JSON array via `accessibility::snapshot_json`/`node_json`) and `jawn_web_android_accessibility_action(id: i32, action: i32, text: *const c_char) -> i32` (1 handled / 0 refused; `accessibility::perform_action` decodes Click=16, SetText=32, ScrollForward=4096, ScrollBackward=8192, Focus=1, ClearFocus=2). `JawnWebAndroidJni.cpp` already names `jawn_web_android_accessibility_json` / `jawn_web_android_accessibility_action` and `AccessibilityJson` / `AccessibilityAction` (~155-158) alongside the `Java_com_jawnos_app_JawnWebEngine_native*` lifecycle/touch/ime/bridge/p permission exports (304-477, dynamic `JNINativeMethod` registration style). The open app work is the Java-side host virtual-view provider/delegate + the matching native method/RegisterNatives shim to those two symbols, and the host view attachment in `JawnNativeWebActivity`/its Surface host.
- **Contract mapping for the next implementer (Rust snapshot JSON → Android virtual tree + actions).** Flat node fields from `accessibility.rs` `AndroidAccessibilityNode` / `node_json`: `id,parent,role,class,android_class,name,description,value,level,left,top,right,bottom,focusable,focused,disabled,checkable,checked,clickable,editable,scrollable,visible,children[]`.
  - **Tree/identity:** bridge `id` (document root = 1) → virtual view id; `parent`/`children` → `AccessibilityNodeInfo.setParent(host, parentId)` + `host.addVirtualView(childId)` (or `AccessibilityNodeProvider.addVirtualChild`); serve `findAccessibilityNodeInfosByViewId` / `createVirtualAccessibilityNodeInfo`; root `HOST_ID` for the SurfaceView host; provider is an `AccessibilityNodeProvider` on the host view (or `AccessibilityDelegateCompat`), distinct from the assistant `JawnAccessibilityService`.
  - **Geometry/appearance:** `left/top/right/bottom` (host viewport/screen px from the engine layout) → `setBoundsInScreen(Rect)` (add the host view's on-screen offset if the bridge coords are viewport-relative; confirm at integration); `class` (`android.widget.*` from `Role::android_class_name`) → `setClassName`; `name`/`description`/`value` → `setText`/`setContentDescription`; `level` → heading / collection-item (API28+ `setHeading` where available); `visible=false` → omit or `setVisibleToUser(false)`.
  - **State/actions:** `checkable`+`checked` → `setCheckable`/`setChecked`; `clickable` → `setClickable(true)` + `addAction(ACTION_CLICK)`; `editable` → `setEditable(true)` + `ACTION_SET_TEXT` (text from `ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE`); `scrollable` → `setScrollable(true)` + `ACTION_SCROLL_FORWARD`/`ACTION_SCROLL_BACKWARD`; `focusable`/`focused` → `setFocusable`/`setFocused` + `ACTION_FOCUS`/`ACTION_CLEAR_FOCUS`; `disabled` → `setEnabled(false)`.
  - **performAction → FFI:** `performAction(virtualId, actionId, arguments)` maps Android constants to the Rust action ints and calls the JNI/native `jawn_web_android_accessibility_action(bridgeId, actionInt, text)`: `ACTION_FOCUS`=1→Focus, `ACTION_CLEAR_FOCUS`=2→ClearFocus, `ACTION_CLICK`=16→Click, `ACTION_SET_TEXT`=32→SetText (with the charsequence), `ACTION_SCROLL_FORWARD`=4096→ScrollForward, `ACTION_SCROLL_BACKWARD`=8192→ScrollBackward; the Rust side returns handled 1/0 and the host invalidates/refreshes the virtual tree after an action. Snapshot refresh: call `jawn_web_android_accessibility_json()` (copy the thread-local buffer before the next call), parse the flat array, and `notifyAccessibilityEvent` / invalidate virtual nodes on DOM/layout changes.
- **Verify when a pilot/dev host + device window exist:** Rust/android side `perl scripts/run_tests.pl t/2105-jawn-web-engine.t` + the jawn-web-android host tests / `engine_tests --all` (web-a83: 23 host tests green); app side build the pilot/dev APK that actually contains `JawnNativeWebActivity`, install on SM-S721W/R5CXA36QAZR (`R5CXA36QAZR`, laptop house-user route `remote_machine.pl ssh laptop -- /usr/bin/adb`), enable the accessibility service + host provider, then `uiautomator dump` lists jawn-web virtual nodes and TalkBack focus/click/setText/scroll work per job 00000325 acceptance. Until then the on-device dump/focus result is the documented blocked gap (00000797/00000320), not a pass. Jobs 00000812 (app provider/host remainder) and 00000325 (A9.2) remain open; no `Jawn-Job` auto-complete.


### A9.2 host-side accessibility bridge verified on box; device row gap dated (2026-12-30 19:34 EST, job 00000325)

- **Host-side verification on the box (origin/working 59a0f2c0b, v0.1.8190):** `cargo test --offline -p jawn-web-android --test a8_android_parity accessibility` -> 1 passed (`accessibility_snapshot_maps_roles_states_bounds_and_actions`: roles, states, bounds and children, actions Click(16)/SetText(32)/Focus(1)/ClearFocus(2)/ScrollForward(4096)/ScrollBackward(8192), unknown id and unknown action refused); `cargo test --offline -p jawn-web-android --lib accessibility` -> 3 passed (`snapshot_json_carries_android_provider_contract`, `action_constants_decode_and_name`, `json_escape_handles_quotes_newlines`). The C ABI exports (`abi.rs` `jawn_web_android_accessibility_json`/`_action`) wrap these model functions; a Kotlin-provider pre-attach/null-safety ABI test was prepared but not landed — the write guard refused `engine/crates/jawn-web-android/tests/a9_android_accessibility_ffi.rs` because job 00000322 (A8.3, claim 00000036) holds the crate. No source change landed.
- **Device row (dated gap, not a pass):** the phone is reachable over SSH and app 1622 / 0.118.624 declares `.app.JawnNativeWebActivity` in source, but no house host has adb transport and the app-uid SSH cannot launch it (`am`/`monkey`/`settings` refused), `DeviceService` accessibility is off and `web_engine = webview` (A8.1 re-check 2026-12-30, job 00000320; follow-up job 00000918). No TalkBack/uiautomator dump, focus or on-device action result is recorded; job 00000325 stays open (acceptance not met; no Jawn-Job trailer).
- **Follow-up when a pilot host + device window exist:** scriptable `JawnNativeWebActivity` launch or app accessibility service (job 00000918), `web_engine = jawn-web`, then `uiautomator dump` and TalkBack focus/click/set-text/scroll recorded per device against the host-side contract above.
- **Verify:** the two `cargo test --offline -p jawn-web-android ... accessibility` commands above (docs-only record).

### A9.2 Android accessibility dump/action harness + phone preload row (2027-01-01, Spock, job 00000325 partial; app-side provider stays open in job 00000812)

- **Host-testable bridge parts added.** `engine/crates/jawn-web-android/src/accessibility.rs` gains `dump_text()`: the flat bridge tree rendered as a uiautomator-style dump (indented `android.widget.*` class, bridge id, text/description/value, focusable/focused/clickable/editable/checked/scrollable/disabled/hidden states, bounds); `dump_text`, `snapshot_json` and `node_json` are exported from `jawn-web-android`. `engine/crates/jawn-web-measure` gains an `a11y` mode (`measure_a11y`): builds the `AndroidPageHost` accessibility page, prints the dump, drives Focus(1) -> SetText(32, "typed") -> Click(16, aria-expanded flips + JS click listener) -> ScrollForward(4096) -> ClearFocus(2) and re-reads the snapshot; `scripts/jawn_web_measure.pl --a11y` runs it through the Android LD_PRELOAD runner on a peer (or host).
- **Tests.** `engine/crates/jawn-web-android/tests/a9_android_accessibility_harness.rs` (2 tests: `provider_dump_lists_classes_states_bounds_and_consistent_ids`, `talkback_walk_focuses_clicks_sets_text_scrolls_and_clears_focus`), the `accessibility` unit tests (5 passed, incl. `dump_text_lists_classes_states_and_bounds`) and `jawn-web-measure` tests (2 passed, incl. `a11y_probe_passes_on_the_host`). Verify: `cargo test --offline -p jawn-web-android --test a9_android_accessibility_harness`, `cargo test --offline -p jawn-web-android --lib accessibility`, `cargo test --offline -p jawn-web-measure`.
- **Phone row (SM-S721W, Android 17, aarch64, Termux ssh u0_a369, android-preload runner, 2027-01-01):** `perl scripts/jawn_web_measure.pl --peer phone --a11y` -> `{"machine":"android","mode":"a11y","runtime":"jawnjs","runner":"android-preload","ok":true,"nodes":15,"focusable":3,"clickable":2,"editable":1,"scrollable":1,"focus_handled":true,"set_text":"typed","click_handled":true,"scroll_handled":true,"scroll_top":28,"expanded_true":true,"js":"1,1","dump":"android.webkit.WebView id=1 bounds=0,0-0,0\n  android.webkit.WebView id=2 bounds=0,0-320,78\n    android.view.View id=3 ... android.widget.Button id=5 text=\"Go\" [focusable clickable] ... android.widget.EditText id=6 text=\"Find\" [focusable editable] ... android.widget.CheckBox id=7 [focusable clickable checked] ... android.view.View id=8 [scrollable] ... android.widget.Button id=15 text=\"Off\" [disabled] ..."}` (full dump in the command output).
- **What this proves / what stays open.** The bridge model (snapshot + uiautomator-style dump + Focus/SetText/Click/Scroll/ClearFocus) runs on the phone and is recorded per device. The Android app's SurfaceView still exposes no virtual tree to TalkBack/uiautomator: the app-side `AccessibilityNodeProvider` consuming `jawn_web_android_accessibility_json` / `_action` is the open remainder in job 00000812 (parent 00000325), and no live TalkBack/uiautomator dump exists yet, so job 00000325 stays open (no Jawn-Job trailer).

### A9.2 Kotlin-provider ABI test landed; app-side provider stays open (2026-12-31, job 00000812, parent 00000325)

- **Landed monorepo remainder (`engine/crates/jawn-web-android/tests/a9_android_accessibility_ffi.rs`, 4 tests):** `src/abi.rs` is `#[cfg(target_os = "android")]` so the exports cannot be linked from a host test; the integration test pins the contract from the shipped source and exercises the pure API the FFI wraps: `#[no_mangle] pub extern "C" fn jawn_web_android_accessibility_json() -> *const c_char` and `jawn_web_android_accessibility_action(accessibility_id: i32, action: i32, text: *const c_char) -> i32`; pre-attach safety through `with_host` (`HOST.with(|cell| cell.borrow_mut().as_mut().map(f))` - json falls back to `[]`, action returns 0, never panics before `jawn_web_android_attach` or after `detach`); null-safe `c_text` on the nullable text pointer (non-empty only -> `Some(...)`); a thread-local NUL-terminated `CString` for the json pointer; the rich Kotlin-provider payload comes from `accessibility::snapshot_json` (`class/value/description/level/scrollable/children`), the legacy flat JSON only a fallback; and the host-side `jawn_web_android::snapshot` + `AndroidPageHost::accessibility_action` tree (Button/EditText class, value, editable; SetText(32)/Focus(1)/ClearFocus(2)/Click(16) handled; unknown id/action refused). Verify: `cd engine && PATH="$HOME/.cargo/bin:$PATH" cargo test --offline -p jawn-web-android --test a9_android_accessibility_ffi` -> 4 passed.
- **Still open on the external ~/jawnos-app repo (not this tree):** the Android shell must package `JawnNativeWebActivity` in the released APK (stable 1579 / 0.118.581 resolves none) and add an `AccessibilityNodeProvider`/`AccessibilityDelegate` consuming the two symbols over JNI (`JawnWebAndroidJni.cpp` already names them), wiring performAction Click/SetText/Scroll/Focus/ClearFocus and snapshot refresh; the merged `JawnAccessibilityService` is the assistant/tracked-external-package bridge, not a SurfaceView virtual tree. On-device TalkBack/uiautomator dump/focus remains a dated gap (no adb transport on the house hosts; only Aoife on the QA box; do not touch the laptop). No device pass recorded; job 00000812 evidence updated and 00000325 stays open.

### A9.1 live AT-SPI re-verified on box; Android device row stays blocked (2026-12-31 22:30 EST, job 00000313)

- **Box row re-verified at origin/working f02448025 (v0.1.8424):** built `engine/target/debug/examples/jawn_web_atspi` (`cargo build --offline -p jawn-web --example jawn_web_atspi`); `jawn_web_atspi serve --embed --seconds 12` connected through `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus` and `org.a11y.Bus.GetAddress` (`unix:path=/run/user/1000/at-spi/bus`), printed `ready bus=:1.39 embedded=true entries=9`; `jawn_web_atspi probe --app :1.39` reported `registry_apps=1`, `registry_contains_app=true`, walked 11 nodes (document web "jawn-atspi" -> filler -> landmark -> heading "JawnOS AT-SPI" -> text "Name" -> entry "Name" state 0x02000900 -> push button "Go" state 0x02000900 with `action` and `focus` true), `summary activated=1 focused=2`; the server logged `event focused handle=8 ok=true`, `event activated handle=9 ok=true`, `event focused handle=9 ok=true`.
- **Laptop row remains the 2026-12-26 live run** (v0.1.7462: registry listed `:1.3965`, 25 apps, same 9 nodes, `GrabFocus`/`DoAction` true, external `gdbus` `GetRoleName`/`GetChildren` checks) - not re-run this session.
- **Android device row (dated gap, not a pass):** the phone-side virtual tree still needs the app-side `AccessibilityNodeProvider` in the external `~/jawnos-app` repo and a device window (jobs 00000812, 00000325, 00000918); host-side snapshot/action contract is green (`cargo test --offline -p jawn-web-android --test a9_android_accessibility_ffi` 4 passed, `--test a8_android_parity accessibility` 1 passed).
- **Manager-page ARIA gap audit and coverage:** scanning `templates/`, `public/js` and `public/css` found 152 `aria-expanded`, 129 `aria-live`, 109 `aria-selected`, 54 `aria-controls`, 17 `aria-disabled`, 12 `aria-haspopup`, 12 `aria-checked`, 10 `aria-valuenow` and 6 `aria-busy` uses. The tree modeled `expanded` only for `true`, kept `aria-selected` only on `Role::Option` (dropping tab/row/cell/treeitem selection), had no `busy`/`haspopup` fields, and named neither `fieldset` legend nor `svg` title. Closed in `engine/crates/jawn-web-a11y/src/accessibility.rs` and `engine/crates/jawn-web-android/src/accessibility.rs`: `aria-selected` now applies to tabs, rows, cells and tree items; `aria-busy` and `aria-haspopup` are modeled; AT-SPI states add `selectable`/`expandable`/`collapsed`/`active`/`live`/`busy`/`has-popup`; Android snapshots and the Android flat node JSON add `selected`/`expandable`/`expanded`/`busy`/`live`/`haspopup`; name computation now reads a fieldset legend and an SVG `<title>`. Tests: `manager_aria_gaps_selected_expanded_busy_and_names_are_covered`, `manager_page_aria_states_selected_expanded_busy_and_names_reach_snapshots` (tests/a9_accessibility_exit.rs) and `snapshot_json_carries_selected_expanded_busy_and_live` (jawn-web-android).
- **Verify:** `cargo test --offline -p jawn-web-a11y` (16 passed), `cargo test --offline -p jawn-web --features jawnjs --test a9_atspi_bridge --test a9_accessibility_exit` (3 + 5 passed), `cargo test --offline -p jawn-web-android --lib` (4 passed), `perl scripts/run_tests.pl t/2211-jawn-web-a9-atspi-bridge.t`.

### A4.11 getUserMedia host grant (2026-12-30, job 00000885)

- **Host grant seam:** `PermissionCaptureGrant` (`engine/crates/jawn-web-host/src/permissions.rs`) makes the permission broker the per-origin capture grant: `getUserMedia` asks for `Microphone`/`Camera` for the requested audio/video and `getDisplayMedia` asks for `display-capture`; each decision is recorded through `PermissionBroker::request_with_prompt` (a `Prompt` queues the host dialog and refuses this attempt until answered). `Page::install_rtc_host_functions_for(url, runtime)` wires the grant into every page run path (`run_page`, `run_scripts_for_url`, `run_scripts_with_dom`, `run_scripts_with_routes`, `run_scripts_for_url_with_dom`); `install_rtc_host_functions` keeps the page-level `allow_capture` flag for standalone tests.
- **Shim shape:** `engine/crates/jawn-web-leaf/src/rtc.rs` exposes `navigator.mediaDevices.getUserMedia`/`getDisplayMedia` over the RTC capture seam: a granted origin resolves a MediaStream-shaped object (`getTracks`, `getAudioTracks`, `getVideoTracks`, `getTrackById`, `addTrack`, `removeTrack`) whose tracks carry the existing seam fields (`kind`, `label`, `enabled`, `muted`, `readyState`, `getSettings`, `getCapabilities`, `getFrame`, `stop`); an untrusted or denied origin rejects with `NotAllowedError`, and `{ video: true }` requests only video (`audio`/`video` default false when absent). The hub gained `CaptureGrant`, `set_capture_grant` and `install_host_functions_with_grant`.
- **Measured row:** `perl scripts/jawn_web_harness.pl --json` reports `a7_get_user_media` `PASS` on `jawnjs` (`SHIM-NEEDED` on `none` by design); `cargo test -p jawn-web --features jawnjs --test a7_compat_harness` passes with the row page resolving `1:1:video:fake-camera:640x480`; `cargo test -p jawn-web --features jawnjs --test a7_get_user_media_grant` (3/3) covers the untrusted `NotAllowedError`, a first-party prompt answered Allow returning the seam-backed stream, and display capture.
- **Tests:** `engine/crates/jawn-web/tests/a7_get_user_media_grant.rs`, `engine/crates/jawn-web/tests/a7_compat_harness.rs`, `t/2181-jawn-web-a7-testing-next5.t`, `t/2201-jawn-web-rebaseline.t`.

### jawn-web perf P0 — the 10–20 s click stall profiled to a named phase (2026-12-30, job 00000946)

- **Where it was measured.** The table, over `scripts/remote_machine.pl ssh table`: the live
  desktop view `jawn-web host --url http://127.0.0.1:33563/manager --runtime jawnjs --first-party
  --route-bridge --window-id jawnos-desktop --title JawnOS --width 1366 --height 738` (pid 4439,
  27 h uptime, real 160,758 B Manager page). `ps -L -p 4439` lists **one** thread in state `R`,
  97.6 % of one core, wchan 0; job 00000921 measured the same pid at 1005.8 MB PSS. The host is
  single-threaded: input dispatch, JS timers/rAF, layout, paint and present all run in one loop
  (`engine/crates/jawn-web/src/bin/jawn_web.rs`), so a click is serviced only between pump turns.
- **Instrumentation added (same change).** `PumpProfile` / `Page::pump_async_at_timed` /
  `Page::pump_page_timed` (`engine/crates/jawn-web-host/src/page.rs`, `dynamic_assets.rs`;
  `engine/crates/jawn-web-shims/src/timers.rs` `TimerQueue::interval_ms`) time each pump phase;
  `jawn-web host` logs a pump turn slower than `JAWN_WEB_TRACE_SLOW_MS` (default 20 ms) under
  `JAWN_WEB_TRACE=1` with `total/anim/xhr/ws/timers/raf/jobs/gc/dynamic`, the slowest timer
  id/interval and paint; each input logs
  `since_poll_ms/layout_us/dispatch_us/style_us/paint_us/present_us`; `JAWN_WEB_CLICK_AT=X,Y`
  (or `JAWN_WEB_CLICK_SELECTOR`, `JAWN_WEB_CLICK_MS`, `JAWN_WEB_CLICK_EVERY_MS`) injects synthetic
  clicks. The timer shim logs callbacks ≥25 ms with a scheduling stack to the page console,
  drained under trace.
- **Reproduce (fresh authenticated view on the table).** A `jawn_web_shell.Shell` built with
  `login_session()` and the traced host runs the real Manager for 18–60 s at 1366×738; the page
  runs 18 scripts, 0 failures. Sample:
  - **Boot pump (turn 1):** `total_ms=4268–4487`, `timers_ms=4211–4434` over 10 timers; the
    slowest is one-shot timer id 12 at 4189–5226 ms. That whole turn blocks input.
  - **Periodic timers:** id 5 (5000 ms interval) 58–98 ms; id 2 (600 ms) 5–50 ms; timer 20/21
    (500 ms / one-shot) 0.2–139 ms.
  - **Named culprit phase — `raf`.** After 15–25 s idle the Manager screensaver starts and
    `public/js/screensaver.js:1423 function loop(now)` reschedules `requestAnimationFrame` every
    frame (`paint` → canvas-2D `renderer.draw`). The shim's scheduling stack names `loop`; each
    frame measures `raf_ms=145–152` steady (first frame 412–678, some 220–350) plus host
    `paint_ms=24–44`, so the loop turns ~3–6 times/s = ~90–100 % of one core, continuously. PSS
    stayed 209 MB over a 60 s run. On the 27 h host the same phase is the 97.6 % single-core
    spin; the 10–20 s owner wait is a click queued behind a pump turn in that phase.
  - **Click-to-response (screensaver active, synthetic click at 20 s):**
    `since_poll_ms=290` (waited behind one rAF pump turn), `layout_us=45.3 ms`,
    `dispatch_us=53.6 ms`, `style_us=0.03 ms`, `paint_us=44.2 ms`, `present_us=3.9 ms`,
    `total_us=147.0 ms`. On an idle page (no screensaver, click at 4 s): `layout_us=44.4 ms`,
    `dispatch_us=6.4 ms`, `present_us=3.8 ms`, `total_us=54.7 ms`.
- **Verdict.** The stall is queueing on the single host thread behind the `pump_async_at` → `raf`
  phase (the screensaver canvas-2D `loop`), not a blocked socket or a timer-queue backlog. Two
  secondary costs on the same thread: every click recomputes `layout_element_boxes` (~44 ms at
  1366×738), and the 4.2–5.2 s boot timer blocks the loop at startup.
- **Follow-ups posted/linked (parent 00000946):** P1 00000947 (run page JS/long tasks off the
  input thread), P2 00000948 (parallelise profiled phases + click-latency regression budget),
  00000967 (screensaver rAF draw ~150 ms/frame and never idles), 00000968 (cache input
  `layout_element_boxes`), 00000966 (desktop proxy session expires on a long-lived view: the live
  proxy `127.0.0.1:33563` answered 401 on /manager and assets after 27 h; a fresh
  `login_session()` was `login_ok True`).
- **Tests:** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features
  jawnjs --test a47_real_page` (7 passed, including
  `pump_profile_reports_timer_and_raf_phases_and_timer_interval`);
  `t/2191-jawn-web-a47-live-host-loop.t`.

### jawn-web perf P1 — page JS off the input thread with an input-priority sliced pump (2026-12-30, job 00000947)

- **Architecture.** `engine/crates/jawn-web-host/src/page_worker.rs` adds `PageWorker` / `PageWorkerConfig`: a worker thread owns the live `Page`, `JsRuntime`, `SceneCache`, frame buffer and audio; the host/window thread in `run_page_worker_host` (`engine/crates/jawn-web/src/bin/jawn_web.rs`) only polls the window, forwards input/resize/visibility and presents frames. Input and diagnostic `eval` commands are a high-priority queue drained before any pump slice; the worker waits on a condvar to the next timer deadline (zero wakeups idle) and the host polls with a worker wake pipe (`wake_fd`, Wayland `poll_extra`) or a 16 ms cap on X11. `JAWN_WEB_INPROCESS=1` keeps the old in-thread loop.
- **Cooperative slicing.** `TimerQueue::take_due_limited` / `take_animation_frames_limited` (`engine/crates/jawn-web-shims/src/timers.rs`), `Page::pump_async_at_sliced` / `pump_page_sliced` fire at most `max_callbacks_per_slice` (default 1) due timer/rAF callbacks and leave the rest queued, so the pump cannot monopolise a core or starve input.
- **Measured on the table (fresh authenticated Locked page, 1366×738, 18 scripts 0 failures).** The P0 click during the screensaver waited `since_poll_ms=290`; through the worker the click's handling took 133 ms (`layout_us=41793`, `dispatch_us=49419`, `prepaint_us=42128`). The 133 ms `queued_us` printed then was sampled at the end of the input block, so it summed layout + dispatch + prepaint rather than queue wait; 00000968 fixed the metric and added preemption/layout reuse below. The 4.7 s boot timer and 69 ms 5 s timer still run on the worker while the host thread only polls and presents.
- **Tests:** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test a47_real_page` (9 passed): `sliced_pump_yields_after_one_callback_and_keeps_the_rest_queued` (3 due timers, one callback per slice, 2 queued then drained) and `page_worker_runs_js_on_its_own_thread_and_prioritizes_input` (12×40 ms due timers plus a click: worker thread id differs from the host thread, `send_input` < 50 ms, the click ran before the queue drained, a frame was painted).
- **Follow-ups:** P2 00000948 (parallelise off-threadable phases + click-latency regression budget), screensaver rAF 00000967, input `layout_element_boxes` cache 00000968.

### jawn-web perf P2 — paint/raster off the page thread and a click-latency budget (2026-12-30, job 00000948)

- **Parallelised phase.** `PreparedFrame` and `SceneCache::prepare_frame` (`engine/crates/jawn-web-host/src/page.rs`) separate the scene snapshot from rasterization; `PageWorker` spawns a `jawn-web-raster` thread that paints `PreparedFrame::Full` / `Damage` into a persistent `FrameBuffer` and publishes the frame to the host. DOM/JS/style/layout stay on the page thread (P1); the 24–44 ms paint/raster runs in parallel on the raster thread.
- **Regression gate (`engine/crates/jawn-web/tests/a47_real_page.rs`):** `raster_worker_moves_paint_off_the_page_thread_and_keeps_click_latency_bounded` runs a full-frame rAF style-load page and asserts click-to-paint ≤ 500 ms (measured **12 ms**), distinct page/raster OS tids, and per-thread CPU over 400 ms (**page 6 ticks, raster 41 ticks**), so a single-core spin cannot silently return; `page_worker_runs_js_on_its_own_thread_and_prioritizes_input` and `sliced_pump_yields_after_one_callback_and_keeps_the_rest_queued` pin the P1 worker/priority/slice behaviour (10 tests passed).
- **Measured on the table (fresh authenticated Locked page, 1366×738, 18 scripts 0 failures).** The click during the screensaver rAF loop handled in 133 ms (`layout_us=41932`, `dispatch_us=49585`, `prepaint_us=41422`; `queued_us` there summed handling, corrected in 00000968) and the frame is presented by the raster thread. Before/after: P0 (single thread) waited 290 ms behind a frame then 45 ms layout + 54 ms dispatch + 44 ms paint; P1/P2 moved page JS and raster off the host thread. The 27 h live desktop view pid 4439 was not restarted and stays at 97.6 % CPU / 1005.8 MB PSS (re-check after a restart).
- **A11.2 job 00000331 row updated** in `docs/compositor-backed-engine.md` and above with these P1/P2 click and per-thread numbers (laptop/phone not reachable for a fresh host run in this slice).

### jawn-web long-lived desktop view idle cost re-measured + UI wake spin fixed (2026-12-30, job 00000921)

- **Live view (unchanged, pid 4439, ~27 h, v0.1.8140):** one thread (`ps -L`: single LWP, state R), `sample_host(4439, 5)` = **99.56 % of one core, PSS 1006.1 MB / RSS 1009.0 MB, 8.2 wakeups/s**; `smaps_rollup` shows ~all of the PSS is anonymous heap. The desktop proxy on `127.0.0.1:33563` answers 401 for /manager and assets (stale session, follow-up 00000966), so the live view is not restarted here (a restart would load the 401 page). Both targets remain unmet on the live view.
- **Fresh re-measure (same Manager page via a fresh `login_session()`, 1024×600, new worker+raster build, 18 scripts 0 failures):** before the fix **115.28 % CPU (summed across page + raster threads), PSS 206.4 MB, 918.4 wakeups/s** — the host poll loop was waking every 1 ms because the worker's rAF deadline is always in the past. `run_page_worker_host` now waits on the worker wake pipe on Wayland (no worker-deadline timeout; X11 keeps a 16 ms active cap): after the fix **111.84 % CPU, PSS 208.3 MB, 37.1 wakeups/s**.
- **Timer/screensaver work behind the <3 % idle-CPU miss:** after ~15–25 s idle the Manager screensaver rAF (`public/js/screensaver.js:1423 function loop(now)`, canvas 2D) runs at **~129–181 ms per frame** (1024×600) / 145–152 ms (1366×738), ~5–6 frames/s = ~90–100 % of one core on the page worker plus raster work on the raster thread; secondary timers: 4.5 s boot one-shot, 5 s interval ~59–70 ms (up to 231 ms in one sample), 600 ms interval ~10–50 ms. The fresh A11.2 38–40 % row was taken at an 18 s settle (before the screensaver settles into its steady loop); the steady fresh miss and the 27 h 97 % / 1006 MB view are the same screensaver phase plus 27 h of anonymous heap growth (+~798 MB over the 208 MB fresh PSS).
- **Follow-ups:** 00000967 (screensaver rAF draw cost / throttle), 00000968 (input layout cache), 00000966 (proxy session refresh); re-measure pid 4439 after the new build is deployed and the view restarted once the proxy session is renewed.
- **Tests:** `a47_real_page` 10 passed; `t/2295`, `t/2296`.


### A4.12 asynchronous IndexedDB storage-policy gate (2026-12-30, job 00000887)

- **Policy seam:** `indexeddb::IndexedDbPolicy` (`engine/crates/jawn-web-leaf/src/indexeddb.rs`) mirrors the house storage policy (`allow_local` as `allow_persistent`, `allowed_origins`); `Page::apply_policy` (`engine/crates/jawn-web-host/src/page.rs`) maps `StoragePolicy` onto it. `IndexedDb` checks the policy on every origin-taking call (open, databases, delete_database, store/index create/delete/list, put/add/get/delete/clear/keys/entries/count, ranges, and transaction begin/commit) and returns `IndexedDbError::NotAllowed` for a denied origin or a session-only (ephemeral/strict) profile.
- **Async refusal:** `INDEXEDDB_SHIM_JS` reports a policy refusal as a `SecurityError` request error with the `indexeddb refused: <origin> storage is not allowed` message, so `indexedDB.open` on a storage-refused origin fires `onerror` (never `onsuccess`/`onupgradeneeded`) and creates no store.
- **Tests:** `cargo test -p jawn-web-leaf indexeddb` (`indexeddb_policy_refuses_origins_and_ephemeral_profiles`) and `cargo test -p jawn-web --features jawnjs --test a4_12_async_indexeddb` (open -> createObjectStore -> put/get/delete in a transaction -> abort rollback; storage-refused origin refusal; allowlisted origin opens).

### Click latency / single-core host (2026-12-30, owner report)

- Owner-reported on the live host: jawn-web is unusably slow; it spins on one core and clicks take 10-20 s to register. This is a correctness-of-use blocker, ahead of remaining A8 device rows.
- Board reset for next session (leader Geordi LaForge): landed-and-done rows verified against `origin/working` (886, 887, 918, 941, 783, 897, 911 done; 320/322/323/325/331 correctly open for device/phone gaps). Duplicate job 00000706 pruned as a duplicate of done 00000783 (slice 6 verified v0.1.8196).
- Next-session slices, in order: (1) profile click-to-response per phase on a live page and pin the 10-20 s stall to a phase; (2) move page JS/long tasks off the host/UI thread (the content process already exists; jawnjs threads exist) with input priority so a click is never queued behind a long task; (3) parallelise the off-threadable phases the profile implicates (decode/raster/network) and add a click-latency regression budget.
- **Audit result (2026-12-30, jawn-web-slices):** all three slices are landed and the follow-ups filed. (1) P0 job 00000946 → v0.1.8229 named the culprit: one host thread (table pid 4439, 27 h, 97.6 % of one core) services a click only between pump turns, and the Manager screensaver rAF (`public/js/screensaver.js:1423`) paints ~129–181 ms/frame (1024×600) / 145–152 ms (1366×738) on that thread; a click waited 290 ms behind a frame (see "jawn-web perf P0"). (2) P1 job 00000947 → v0.1.8232 moved page JS to a `PageWorker` thread with an input-priority queue and a sliced pump; the click's handling took 133 ms (layout 42 ms + dispatch 50 ms + prepaint 41 ms; the `queued_us` label was corrected in 00000968). (3) P2 job 00000948 → v0.1.8234 moved paint/raster to a `jawn-web-raster` thread and added the click-latency/per-thread-CPU budget test (click-to-paint 12 ms under rAF load; ticks page 6 / raster 41). Job 00000921 → v0.1.8237 re-measured the long-lived view (99.56 % CPU, PSS 1006.1 MB, 8.2 wakeups/s, one thread) against a fresh new-build host (111.84 % CPU summed, PSS 208.3 MB, 37.1 wakeups/s after the UI wake-pipe fix), and fixed the 1 ms UI poll spin. Follow-ups open: 00000966 (desktop proxy session expires → 401), 00000967 (screensaver rAF draw cost / throttle), 00000968 (cache input `layout_element_boxes`). The live 27 h view was left untouched because its proxy currently returns 401; re-measure pid 4439 after the new build is deployed and the view restarted.

### jawn-web click-to-paint P3 — rAF preemption + input layout reuse (2026-12-30, job 00000968)

- **Corrected metric.** The worker's `queued_us` was sampled after the input-handling block, so the 133 ms reported in P1/P2 was layout + dispatch + prepaint, not queue wait. The trace now samples `queued_us` before handling and logs `click-to-frame_ms` from the UI-thread `send_input` through the raster-published frame; synthetic clicks are injected from the host thread (with a preceding `PointerMove`, `JAWN_WEB_CLICK_MOVE_MS`, default 120 ms) through the same path as real input.
- **rAF preemption.** Input arriving while a rAF callback runs sets the runtime interrupt (`Page::set_raf_active_flag`, `PageWorker::send_input`); `pump_async_at_with_budget` treats `script interrupted` as a preemption, clears the interrupt, and either re-arms the same callback (it reschedules after painting, e.g. `healthCanvasLoop`) or drops the stale shim entry via `__jawn_raf_forget` when the callback already scheduled its next frame (the screensaver `loop`). Tests: `raf_preemption_serves_input_during_a_long_frame_and_rearms_a_loop_that_reschedules_after_painting` and `raf_preemption_keeps_a_loop_that_reschedules_before_painting_running` (click is served in < 500 ms during a 900 ms frame; the animation continues).
- **Input layout reuse.** `Page::input_snapshot` caches the DOM snapshot + hit-test boxes keyed by DOM revision / style generation / viewport; the scene rebuild records element boxes in the same layout pass (`render_scene_and_boxes_with_filtered_stylesheet_and_style_cache`, `SceneCache::rebuild` → `Page::adopt_input_layout`) so pointer input no longer pays a second 40 ms layout. `input_layout_cache_reuses_the_snapshot_until_dom_or_viewport_change` pins hits, viewport invalidation, DOM/style invalidation and scene-rebuild adoption.
- **Measured on the table (fresh authenticated Locked page, 1366×738, 18 scripts 0 failures).** `PointerMove` at 19.88 s: `preempted raf` (aborted 28.7 ms into a 147 ms frame), `queued_us=1277`, `layout_us=0` (cache hit), `dispatch_us=43195` (screensaver hide / Locked-page mousemove handlers), `prepaint_us=42114` (scene rebuild after hide). Click at 20 s: `queued_us=44`, `layout_us=0`, `dispatch_us=6554` (`event_us=[2045, 4508]`), `prepaint_us=0`. Before P3 the click paid a 133–136 ms handling block plus a 147–263 ms frame in flight; now the click handles in ~6.6 ms with the cache hit.
- **Firefox reference.** Windowed Firefox 162 in the table's Wayland session on a light page (62 nodes; the proxy's locked page did not render in Firefox, so this is the browser floor, not the same page): click→double-rAF 1–14 ms (median ~8 ms). Headless Firefox measured 0–1 ms (unthrottled rAF; not a paint baseline). Remaining gap to that floor: a DOM-changing click still pays the ~42 ms full scene rebuild + raster, and the first mousemove's hide costs ~43 ms dispatch + 42 ms rebuild (follow-up 00000981).
- **Tests:** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test a47_real_page` (13 passed); `t/2297-jawn-web-perf-p3-preempt-layout.t`.

### jawn-web canvas 2D draw path — direct blit + opaque source-over fast path (2026-12-30, job 00000967)

- **What changed.** `Canvas2D::draw_canvas` (`engine/crates/jawn-web-dom/src/canvas.rs`) now clips the destination box once and writes pixels straight into the buffer instead of calling `fill_rect(1, 1)` per pixel (which re-ran bounds, clip and closure checks for every pixel); `composite_pixel` returns an opaque `SourceOver` source unchanged, skipping the per-pixel f64 blend. The Manager screensaver's 3D view blits ~100 scaled sprites and full-screen fills every frame (`public/js/screensaver.js:1174 draw3D`), and its canvas-2D `renderer.draw` measured ~145–152 ms/frame (1366×738) on the page worker (jobs 00000946/00000967).
- **Scope.** Job 00000967 is narrowed to `engine/crates/jawn-web-dom/src/canvas.rs` in the leader split (00003195); the screensaver JS loop / host paint follow-ups sit with 00000981. The before/after frame time on the box is still to be re-measured after the new build.
- **Tests:** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web-dom --lib` (385 passed, incl. `composite_pixel_opaque_source_over_copies_without_blending` and `draw_canvas_respects_the_clip_and_leaves_outside_pixels_untouched`); `t/2299-jawn-web-perf-screensaver-draw.t`.
### jawn-web P4 — DOM-change rebuild hot phase named and text measurement fast path (2026-12-30, job 00000981)

- **Named the phase.** `Page::scene_with_canvas_slots_and_boxes` records `(preload, document snapshot, layout+scene)` microseconds (`Page::scene_build_breakdown`) and the computed-style cache records cascade microseconds (`StyleCache::miss_us`, `Page::style_cache_miss_us`). On a 400-row Manager-shaped synthetic page after a `display:none` toggle (debug build): total 257 ms, DOM snapshot 0.4 ms, layout+scene 117 ms, CSS cascade 17 ms — the layout walk, not the cascade, is the rebuild cost. Text measurement was the bulk of it: the same 400 divs laid out in 84 ms with text vs 17 ms empty.
- **Text fast path.** The live host installs no real font stack, so layout measures with `UiTextEngine`; its `width()` called `jawn_ui::text_size` once per character (plus a `String` allocation per glyph), then subtracted a scale. The bitmap mono metrics are linear in scale, so one `jawn_ui::text_size(line, scale)` call per line is the same width; `glyph_advance` encodes into a stack buffer instead of allocating. The same text-heavy layout fell 84 → 61 ms (debug, 400 divs). Pinned by `ui_engine_width_fast_path_matches_glyph_sum_across_scales_and_specials` in `jawn-web-text`.
- **One DOM snapshot per rebuild.** `scene`, `frame`, `scene_with_canvas_slots` and `scene_with_canvas_slots_and_boxes` snapshot the DOM once and pass it to `preload_page_images_for` instead of `preload_page_images` taking its own snapshot before layout.
- **Tests:** `a47_real_page` (`scene_rebuild_breakdown_names_the_hot_phase_after_a_display_toggle`), `cargo test -p jawn-web-text`, `t/2298-jawn-web-perf-p4-mousemove-rebuild.t`.
- **Still open:** the layout walk on DOM-changing clicks (incremental rebuild or skipping an out-of-flow hidden layer); the XHR pump stall implementation and live measurement are recorded below (job 00000983).

### jawn-web screensaver hide — canvas-only dismiss (2026-12-30, job 00000981)

- **Cause.** `public/js/screensaver.js` `hide()` set `layer.style.display = 'none'` and called `flushCanvas()` (which reassigns `canvas.width`/`canvas.height`). Every one of those writes went through `Dom::set_attribute` (`invalidate_all`, DOM revision++) — the canvas `width`/`height` property setters in `engine/crates/jawn-web-host/src/dom_bindings.rs` wrote the attribute unconditionally — so the first mousemove after idle bumped the DOM revision and `SceneCache` relayed out the whole page (`dispatch_us=43195`, `prepaint_us=42114` on the box).
- **Change.** The screensaver layer is shown once (`show()` moves it to `body` and sets `display:block` only on that first move) and then stays laid out; `hide()` clears the canvas (`clearCanvas()` → `ctx.clearRect`) and leaves the layer in place. `templates/padlock.html.ep` gives the shown layer (and its canvas) `pointer-events: none` and no background (`:not(.padlock_screensaver_preview)` keeps the click-to-close preview), and the renderers paint their own backdrop. The canvas property setters in `dom_bindings.rs` only write the `width`/`height` attribute when the value changes, so `flushCanvas()`'s same-size reassignment clears the backing store without a DOM revision. The host's existing canvas-only path (`SceneCache::prepare_frame` canvas-generation branch) replaces the canvas node in place and repaints only its damage rect.
- **Tests.** `engine/crates/jawn-web/tests/mousemove_hide_budget.rs` (`screensaver_hide_does_not_relayout_the_page`) pins that the mousemove hide and a same-size canvas flush leave `page.dom.revision()` and `SceneCache::rebuild_count()` unchanged and that the hide prepaint stays under a third of a full rebuild; `t/2300-jawn-web-screensaver-hide-budget.t`.
- **Measured (debug test build, dev box).** `screensaver_hide_does_not_relayout_the_page` passes: rebuilds stay at 1 for the hide and the flush, and the hide prepaint is < 1/3 of the full rebuild. Live release before/after on the QA box is still to be recorded (only the QA-box owner is testing there); the layout walk on DOM-changing clicks remains open.

### jawn-web async XHR and timer input preemption (2026-12-30, job 00000983)

- **Background XHR:** `XhrHub::pump_at` submits queued async fetches to background threads and polls completed results without holding the XHR state lock across `Network::fetch`. Request headers are captured at `send_async` time so later fetches cannot consume them. `needs_immediate_pump` / `needs_async_poll` let `Page::next_wakeup_ms` pump queued/streaming work immediately and poll outstanding fetches at `ASYNC_POLL_MS`.
- **Timer preemption:** timer callbacks use the existing runtime interrupt marker so input can preempt a long callback; interrupted one-shot timers are rearmed. The JS shim releases one-shot closures only after non-interrupted completion, preserving the existing leak fix.
- **Verification:** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web-net --lib` (163 passed), `-p jawn-web-shims --lib` (20 passed), and `-p jawn-web --features jawnjs --test a47_real_page` (15 passed, including slow-fetch and timer-preemption regressions).
- **Live measurement (before, v0.1.8256):** on the unlocked Manager page (trace18) pump turn 123 measured `total_ms=6243.9` with `xhr_ms=6051.2`; one-shot timer callbacks measured 869.7/1095.0/395.5/549.2 ms and a 3 s interval timer 413-425 ms, each blocking input.
- **Live measurement (after, v0.1.8327):** Manjaro QA box `table` at commit `70282a2ac` / v0.1.8327 (staged 2026-12-31 12:31 local), real Manager at 1366x738, `JAWN_WEB_TRACE=1`, `JAWN_WEB_CLICK_SELECTOR=#start_menu_toggle` (`JAWN_WEB_CLICK_MS=20000`), run 2026-12-31 13:25:56 -0500 (18:25:56 UTC), log `/tmp/trace-after.log` (140 pump turns; job 00000999, worktree `jawn-web-983-after`). The ~6 s XHR stall is gone: the worst pump turn was `turn=107 total_ms=617.0 xhr_ms=521.7` (before: `turn=123 total_ms=6243.9 xhr_ms=6051.2`), and no turn exceeded 617 ms in `xhr_ms`. Timer callbacks still block when no input arrives: one-shot `slow_timer_ms` 1345.4 (turn=23), 1144.1 (turn=64), 574.8 (turn=104) and 327.9 (turn=240, which also had `jobs_ms=2297.0`); the 3 s interval (`slow_timer=115 slow_timer_interval=3000`) measured 454.4-1345.7 ms (max turn=348 `timers_ms=1345.7`, plus 1261.4 and 1321.4). No preempted timer/raf trace line was emitted this run. Input: `injected move at 1346,22` logged `dispatch_us=32309`, and `injected click at 1346,22 (scheduled 20000ms)` logged `input events=2 ... dispatch_us=3569696 event_us=[1684657,1885037] ... prepaint_us=43215` with `click-to-frame_ms=3643.7`; that click dispatched `startMenuRender` which logged `jawn-web: pump: [xhr] value is not callable [at startMenuRender <- ...]` and then `jawn-web: pump: [jobs] heap budget exceeded; script stopped`, so the click sample is not a clean preemption measurement and the start-menu render error is a separate follow-up. Job 00000998 is the same remainder as this one (duplicate); both close with 00000983.


## Job 00000600 live-table interaction re-check (2026-12-30)

Code-side re-verification of the desktop pointer/wheel/double-click slice
(job `00000600`, claimed by Cyra from the jawn-web team board):

- **Click / dblclick:** `canvas_gets_mouse_events_scaled_offsets_and_release_click`
  passes through the real host path (`Page::handle_input_to_js`): press inside,
  drag outside, release outside fires mouseup but no click; two full
  press+release cycles inside 500 ms fire `click` then `dblclick`.
  `host_input_clicks_focuses_types_and_composes` passes at the DOM layer.
- **Wheel:** `pointer_axis_dispatches_wheel_to_the_hit_element` passes.
- **Sandbox IPC:** `input_events_round_trip_through_kind_and_detail` passes;
  the `pointer-axis` arm exists, so the 2026-12-28 follow-up note above is
  corrected in place.

Live remainder (tracked as a follow-up child of `00000600`): on-the-box
click/scroll/double-click against the start menu, app list and timeline plus
an idle CPU/mem sample still need a coordinated slot on the QA box (Aoife
holds the live-QA slot for job `00000989`; a read-only recon on 2026-12-30
showed the `jawn-web` host running a since-replaced build with concurrent
`rustc` builds, so idle numbers that night would be contaminated). No live
input was injected outside that slot.
**QA-box live QA baseline — 2026-12-30 (job 00000989, parent 00000740):** the Manjaro QA box reachable as `table` was at commit `369022bf26c21bb4d1abfb4d6b9bb32b17b6ba29` / `v0.1.8256` (2026-12-31 03:54:17 +0000), with `jawnos-desktop --webview` and `perl/web/jawn-web host --runtime jawnjs --first-party --route-bridge` running at 1366×738. Its `jawn-stdout.log` tail contained repeated `Too many arguments`, `Starting BLE bridge listener`, `jawn-bt: the BLE bridge refused the token`, `quitting now!`, and a `[error] Broken pipe`. `coredumpctl --no-pager list` showed no fresh jawn-web-host coredump; the newest listed entries were older compositor SIGSEGVs from 2026-12-25. Jim Morrison confirmed this QA box, not laptop `vivotop`, is the test target and that Aoife is the only tester on it. The P2P repro and traced Manager measurements are still in progress; no source was changed.

**QA-box live QA result — 2026-12-30 (job 00000989):** fresh authenticated Manager views on the Manjaro QA box ran 16 scripts with 0 failures under `JAWN_WEB_TRACE=1`. Representative captured lines were `pump turn=1542 total_ms=71.8 xhr_ms=69.5`, `pump turn=1592 total_ms=715.1 xhr_ms=433.6`, `pump turn=2210 total_ms=662.9 timers_ms=423.9`, and `pump turn=2754 total_ms=665.5 timers_ms=435.2`; the sampled lines did not include a ~6 s XHR stall. `JAWN_WEB_CLICK_SELECTOR` was present in the fresh host environment and in the staged binary, but this v0.1.8256 build emitted no `injected click` or `click selector` trace lines. Fresh second windows also did not appear on the root display. A live start-menu click at the top-right tile produced only the pre-existing `Too many arguments` and BLE token-refusal spam; it produced no new native panic/exit line and no fresh coredump. The network-widget -> Network app -> P2P-panel repro and a live click/XHR latency measurement therefore remain incomplete. A current-trunk host rebuild or a working input method is needed before claiming the crash is fixed. No engine source was changed; this entry is docs-only QA evidence.

**Table QA after pull — 2026-12-31 (job 00000989 remainder):** the Manjaro QA box (`table`) fast-forwarded from `d85c3ea09` / v0.1.8274 to `3306615c9` / v0.1.8281 with `git pull --ff-only origin working`; its pre-existing untracked files were left untouched. `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` built and staged `perl/web/jawn-web` and `perl/web/jawn-web.update` for v0.1.8281. The scoped command `perl scripts/run_tests.pl --quiet t/2300-jawn-web-screensaver-hide-budget.t t/2212-jawn-web-a11-live-measure.t t/98-jawnos-network.t t/chirp-p2p.t` passed: **4 files, 674 assertions, 23.2 s**. The live QA-box host was restarted with the new binary; `coredumpctl` still showed no fresh jawn-web-host coredump, while the log retained the existing BLE token-refusal, `Too many arguments`, prototype-mismatch and broken-pipe noise. Direct authenticated `/manager/network/p2p` fetches timed out at 5 s and 15 s, but a 30 s fetch returned **HTTP 200, 13,470 bytes**; a fresh host loaded that page with 1 script and 0 failures and ran for 30 s without a panic or fresh coredump before the test timeout terminated it. Coordinate-based synthetic input (`JAWN_WEB_CLICK_AT=100,100`) produced `injected move`/`injected click` lines, but selector-based injection and physical `ydotool` input did not provide a reliable full Manager click path. The full network-widget -> Network app -> P2P-panel interaction and the live click/XHR after-number therefore remain unmeasured; the direct-route result is recorded rather than claiming the crash is fixed.

### 740 warning audit and p2p-panel crash-path review (2026-12-31, Jackson, job 00001032 / parent 00000740)

- **Warnings on the current tree (audit).** `lib/JawnOS/Domain/Network.pm:112` already guards `sprintf '%03d'` with `/^\d+$/`, so an `unknown`/IPv6 CIDR key no longer warns (landed v0.1.7837, job 00000745; pinned by `t/33-device-lister.t`). `lib/JawnOS/Domain/Device.pm:1380` defaults `$n->{'purpose'} //= ''` before the type comparisons, and `neighbour_own_ip` (`Device.pm:1094-1101`) and `device_lister` (`Device.pm:1438`) guard a missing ip (v0.1.7837 / v0.1.8269, job 00000988). The BLE token-refusal restart loop now backs off 300s..1800s and logs the refusal once (`Ble2.pm` `ble_listener_retry_delay`, v0.1.8269; `t/ble-listener-backoff.t`). No first-party source for the bare `Too many arguments` line exists in `lib/`, `perl/`, `public/js/` (only the vendored `public/js/office/vendor/pdf.worker.min.js`) or `engine/**/*.rs`; it remains with the engine/desktop owners (job 00000500 / job 00000331).
- **Prototype-mismatch warnings fixed.** The remaining reachable warnings (`Prototype mismatch: sub subs::encode_json: ($) vs none` at `Feel.pm:12` and `VoiceFunnel.pm:27`) came from `JSON::PP` exporting `encode_json` with prototype `($)` into package `subs` while `Mojo::JSON` (the 320-site convention across `lib/JawnOS/Domain`) exports the same sub with no prototype. The six `use JSON::PP qw(...)` import sites (full paths `lib/JawnOS/Domain/GuideHealth.pm`, `lib/JawnOS/Domain/HealthSymptom.pm`, `lib/JawnOS/Domain/HealthLogic.pm`, `lib/JawnOS/Domain/Feel.pm`, `lib/JawnOS/Domain/HealthVocabulary.pm`, `lib/JawnOS/Domain/PrivacyFilter.pm`) now import from `Mojo::JSON`; `JSON::PP` itself stays available via the other modules. Pinned by `t/2322-json-prototype-clean.t` (source pins plus loading all six and `VoiceFunnel.pm` beside `Mojo::JSON` with no prototype warning; 15 assertions pass).
- **p2p-panel crash-path review (read-only).** `public/js/manager/network/03_p2p.js:98` draws the P2P map with `document.createElementNS('http://www.w3.org/2000/svg', ...)`. The QA box build that crashed (v0.1.7814, `f82545918`) predates v0.1.7883 (`93e78a7d6`), whose DOM shim added `document.createElementNS` and `replaceChild` (the same commit also added jawnjs `Array.prototype.sort`/`splice`); `git show f82545918:engine/crates/jawn-web-host/src/dom_bindings.rs | grep -c createElementNS` is 0, while current trunk has it. The crash build also predates the DOM wrapper/listener retention fix (job 00000764, 2026-12-29) and the async XHR/timer pump work (job 00000983, >= v0.1.8259). The panel JS state is bounded: `network_p2p_recent` keeps 12, `network_p2p_seen` prunes past 400 entries, blips/pulses self-remove, and the map rebuilds only when its signature changes. No native host panic/exit line has been captured yet (the BLE token spam flooded it); the live repro on the QA box with a current host build is still queued after Felicity in the box order Cyra -> Felicity -> Jackson -> worker X.

- **Live start-menu trace (Cyra's AFTER run, 2026-12-31, v0.1.8327, job 00000983 follow-up):** clicking `#start_menu_toggle` on the QA box dispatched `startMenuRender` and logged `jawn-web: pump: [xhr] value is not callable [at startMenuRender <- ...]` then `jawn-web: pump: [jobs] heap budget exceeded; script stopped` (click-to-frame_ms=3643.7). That is the same start-menu path as the earlier freeze symptom in 00000740; it is recorded as a follow-up under job 00000983 and is not changed by this slice.
### jawn-web DOM-change SceneCache: incremental hide of an out-of-flow layer (2026-12-31, job 00000981 / 00001001)

- **What changed.** `engine/crates/jawn-web-dom/src/layout.rs` records the scene paint block laid out for each out-of-flow positioned element (`position: absolute|fixed`) in `BoxRecorder::record_positioned_block`, keyed by the live DOM node id, and exposes `element_hidden_and_out_of_flow` (computed `display: none` + out-of-flow from the current snapshot). `render_scene_boxes_and_positioned_blocks_with_filtered_stylesheet_and_style_cache` returns those blocks alongside the scene and boxes. `engine/crates/jawn-web-host/src/page.rs` `SceneCache` resolves each block to its scene `NodeId`s on rebuild (`map_positioned_blocks`) and, when the DOM mutations since the last rebuild only touch an owned out-of-flow element that is now hidden, drops that layer's nodes from the retained scene and reuses the rest of the laid-out page instead of relaying out the whole document (`try_patch_hidden_layer`). Any other change (visible layer, in-flow change, stylesheet change, viewport resize, or an ambiguous block match) falls back to the full rebuild.
- **Measured (debug test build, dev box).** New regression `hiding_an_out_of_flow_layer_skips_the_full_layout_walk` in `engine/crates/jawn-web/tests/mousemove_hide_budget.rs`: a 400-row page plus a fixed layer takes a `163.8 ms` full rebuild against a `4.8 ms` hidden-layer patch, with `SceneCache::rebuild_count()` staying at 1 and the layer's paints gone from the retained scene. The existing `screensaver_hide_does_not_relayout_the_page` canvas-only budget stays green.
- **Tests.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test mousemove_hide_budget` (2 passed), `-p jawn-web-dom --lib` (385 passed), `-p jawn-web-host` (183 passed), `-p jawn-web --features jawnjs --test a47_real_page` (15 passed); `t/2300-jawn-web-screensaver-hide-budget.t`.
- **Still open.** Showing a hidden out-of-flow layer (`display: none -> block`) and in-flow DOM changes still take the full layout walk; the live after-number on the QA box is recorded when its slot is free.
## Job 00000996 — live QA-box click/scroll/dblclick + idle sample (2026-12-31)

Live remainder of job 00000600, one coordinated slot on the Manjaro QA box (box
order for this hour: Cyra 00000999, then Felicity 00000996, Jackson, then the
fourth). Slot held 2026-12-31 13:29–13:53 EST (18:29–18:53 UTC); runs 1–4. Box at commit
`70282a2ac` / v0.1.8327; staged `perl/web/jawn-web` built 12:31. No concurrent
`cargo`/`rustc`. The persistent desktop host (pid 1644, child of the long-lived
`jawnos-desktop --webview`) was left running untouched — 925,520 kB RSS /
922,692 kB PSS at 13:31 UTC-5.

### Run 1 — selector click on the toggle (18:29 UTC)

`DISPLAY=:0 JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20
JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle' JAWN_WEB_CLICK_MS=9000` host on
`http://127.0.0.1:46699/manager` with the live view HTML, 1366×738 X11 window on
Xwayland `:0` (X=0, Y=30; found by `xdotool search --name JawnOS`).

- **Before the click (5 s after map):** the screenshot OCR reads only the
  screensaver clock (`Thu 12-31-2026 1:30:00pm`); the fresh view shows the
  screensaver straight away (shared idle state).
- **Click:** the selector eval at 8.88 s timed out on the busy page worker
  (`click selector eval: page worker eval did not answer: timed out waiting on
  channel`, the 2 s eval timeout at `engine/crates/jawn-web/src/bin/jawn_web.rs:1063`),
  then the retry at 9 s resolved and injected the click at `1346,22` (the
  top-right tile). While it waited, `pump turn=92 total_ms=5272.8 ... ws_ms=5194.0`
  ran. The click line: `input events=2 queued_us=75318 layout_us=4721
  layout_recomputes=1 layout_doc_us=1174 layout_boxes_us=2776 ... cursor_us=543
  prepaint_us=75485`, followed by `click-to-frame_ms=4002.3`.
- **Result:** the 11 s screenshot shows the desktop (OCR: `Programming | Radio |
  shower | Tea` at y=43 are the timeline garments, desktop icons `Compute`,
  `Recycle`); `compare -metric AE` vs before = **54,823 pixels**. The click
  dismissed the screensaver, but the start menu did not open (run 4 confirms it;
  job `00001034` has the cause).
- **Latency:** the click itself handled in ~75 ms once taken, but the frame took
  **4.0 s** because the page worker was inside a 5.2 s WebSocket pump turn
  (`ws_ms=5194.0`); this is a fresh-view repeat of the job 00000983/00000948
  queueing stall, not a pointer/wheel gap.
- **Idle CPU/PSS of the fresh host (no input after the click):** 12–20 s after
  start **64.8 % CPU** (one core), RSS 682,744 kB, PSS 679,511 kB, 3 threads;
  32–42 s **85.7 % CPU**, RSS 991,080 kB, PSS 988,303 kB. The host is still
  climbing towards the screensaver rAF cost (00000967) and its PSS reaches ~1 GB
  within 42 s on a fresh host.

### Run 2 — physical xdotool input: click, wheel, double-click (18:35 UTC)

`JAWN_WEB_TRACE=1` host with no synthetic click; `xdotool` on the 1366×738 X11
window (X=0, Y=30; `xdotool search --name JawnOS`):

- move to `683,400` → `input events=1 ... dispatch_us=38484` (pointer move
  dispatched).
- click the start-menu toggle at `1346,22` → `input events=2 queued_us=174827 ...
  click-to-frame_ms=3837.3`; dispatched, and the **start menu did not appear**.
- six wheel notches at `1080,300` → `input events=13` (6 `PointerAxis` + 6 button-5
  releases) `dispatch_us=271607` (~4–38 ms per event), `click-to-frame_ms=2391.9`.
- click on the `#timeline` clothesline band at `400,62` (a garment) → `input
  events=3 ... event_us=[34946, 132505, ...]` (press 35 ms, release 133 ms),
  `click-to-frame_ms=2853.3`.
- four wheel notches at `400,62` → `input events=8 ... dispatch_us=173899`;
  **436,357 px changed** (43% of the window): the screen switched from the dark
  timeline layout to the light-blue desk wallpaper (mean 0.21 → 0.64, accent
  `#6EA8FE`). The X11 wheel buttons 4–7 → `PointerAxis` path works live.
- double-click on the timeline garment at `400,62` (`xdotool click --repeat 2
  --delay 80 1`) → `input events=4 queued_us=460473 ... event_us=[58878, ...,
  58193, ...]`, `click-to-frame_ms=2980.1`; **0 px changed** (the `dblclick`
  `nowResetter` did not visibly reset the time machine). Double-click on the
  desktop canvas at `683,400` → `input events=5 ... click-to-frame_ms=4649.2`,
  **0 px changed**.
- idle CPU/PSS after the interactions: **100.6 % CPU** (one core), RSS 995,900 kB,
  PSS 993,698 kB.

### Run 3 — xdotool toggle click, then a desktop-canvas click (18:40 UTC)

- move to `683,400` → `input events=1 ... dispatch_us=42859`.
- toggle click at `1346,22` → `input events=2 ... click-to-frame_ms=3651.3`; the
  screenshot 6 s later still showed no start menu (right-panel mean 0.2057 →
  0.2145; OCR: timeline garments at y=43, desktop icons `Compute`/`Recycle`).
- click at `850,100` (desktop canvas) → `input events=2 ... event_us=[117064, ...]
  click-to-frame_ms=1357.7`; **437,696 px changed** (screen mean 0.213 → 0.645):
  the screen switched to the same light-blue desk layout, so the click reached
  the page.
- no console error, exception or panic line in the trace log.

### Run 4 — the host's own `JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle'` every 3 s (18:42 UTC)

`JAWN_WEB_CLICK_MS=12000 JAWN_WEB_CLICK_EVERY_MS=3000`, screenshots 1.5 s after the
clicks at 12 s, 15 s and 18 s:

- each click: `injected move at 1346,22`, `injected click at 1346,22`, `input
  events=2 ... click-to-frame_ms=3680.4`.
- the right-panel mean stayed **0.214529** in every screenshot (OCR of the right
  panel: timeline garments `Programming`, `Radio`, `shower`, `Tea`, `water`) — the
  start menu never opened, and after the click no pump turn logged `xhr_ms > 0.3`
  (the `$.ajax('/manager/start_menu')` in `startMenuToggle`, at
  `public/js/manager/manager/05_start_menu.js:287`, did not complete).
- this matches job `00001034` (from Cyra's AFTER trace for 00000983): the click
  runs `startMenuRender`, which logs `jawn-web: pump: [xhr] value is not callable
  [at startMenuRender]` and then `jawn-web: pump: [jobs] heap budget exceeded;
  script stopped`. The stopped script also explains why the later double-clicks
  in run 2 produced no page-side effect.

### Verdict (2026-12-31)

- **Confirmed live working:** X11 pointer moves, clicks (press+release; the
  desktop-canvas click switched to the desk layout, the garment click dispatched
  its release handler in 133 ms) and wheel notches (buttons 4–7 → `PointerAxis`;
  the timeline wheel panned the time machine and repainted the layout). No pointer
  or wheel mapping gap in `engine/crates/jawn-ui` (`x11.rs:843-897`); no jawn-ui
  change made.
- **Not confirmed / blocked on job 00001034:** the start-menu toggle click is
  dispatched but the menu does not open, because the page script stops after the
  `[xhr] value is not callable at startMenuRender` and heap-budget-exceeded pump
  errors; the canvas double-click handlers that would reset the time machine then
  never run. Followed up in job 00001039 (parent 00000996) next to 00001034.
- **Measured cost:** a fresh host on the QA box is **100 % of one core, PSS ~0.99 GB**
  within ~45 s of start; click-to-frame **1.4–4.6 s** on the traced X11 host (the
  page worker inside 0.3–5.2 s pump turns, `queued_us` 16–460 ms). Logs and
  screenshots for runs 1–4 are `/tmp/qa996-*.log` and `/tmp/qa996-r{2,3,4}-*.png`
  on the QA box.

Prep commands for the slot:

- `perl scripts/remote_machine.pl ssh <qa-box>`; confirm no other agent is running
  (`pgrep -af 'jawn-web|jawnos-desktop'`), then `git -C ~/jawnos log -1` and
  `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` so `perl/web/jawn-web`
  is staged for the trunk build.
- Fresh authenticated Manager view at 1366×738 through the desktop shell
  (`jawn_web_shell.login_session()` + loopback proxy), `JAWN_WEB_TRACE=1
  JAWN_WEB_TRACE_SLOW_MS=20 DISPLAY=:0` on the X11 adapter, host run 30–60 s.
- Interactions: the X11 adapter maps buttons 1/3 and wheel 4–7 to
  `PointerButton`/`PointerAxis` (`engine/crates/jawn-ui/src/x11.rs:843-897`);
  dblclick is two press+release cycles within 500 ms at the DOM layer.
  Click `#start_menu_toggle`, a category chip and an app icon in the menu (app
  list); wheel over the start-menu app list and the `#timeline` canvas;
  double-click a timeline row/garment (`xdotool click --repeat 2 --delay 80 1`).
- Watch CPU/PSS of the `jawn-web` host during the interactions and for ≥30 s idle
  after the screensaver settles; record `pump turn=` trace lines and input lines
  (`since_poll_ms/layout_us/dispatch_us/style_us/paint_us/present_us`).
- Fix only a confirmed pointer/wheel/dblclick gap in `engine/crates/jawn-ui`
  (coordinate with Zsofia before any `engine/crates/jawn-web-host` edit).

**Live p2p-panel repro on the QA box — 2026-12-31 (Jackson, parent 00000740 / slice 00000989):** the Manjaro QA box (`table`) was at `b9ea8c1ea` / v0.1.8328 (staged `perl/web/jawn-web` 10,555,584 bytes, 2026-12-31 12:31 local) with the persistent desktop host left untouched and still running. Two fresh 1366×738 hosts were run from the pre-rendered Manager view (`~/.local/state/jawnos/jawn-web-view-n5i0oefk.html`) with `--runtime jawnjs --first-party --route-bridge` and `JAWN_WEB_TRACE=1`:
- **Run A (direct route + selector).** `--url http://127.0.0.1:46699/manager/network`, `JAWN_WEB_CLICK_SELECTOR=#network_tab_p2p`, `JAWN_WEB_CLICK_MS=8000`: `page scripts: 16 executed, 0 skipped, 0 failures`, 94 pump turns over 24 s, host alive at 24 s. No click was injected: the view HTML is the Manager desktop DOM, so the Network app's `#network_tab_p2p` is not present until a Network window is opened (the selector eval returned no rect and is silent).
- **Run B (Network window opened by script).** A copy of the view HTML with a script before `</body>` calling `appWindowOpener('network', Date.now(), {visible:'yes'})` at 7 s, then clicking `#network_tab_p2p` at 12 s and `#network_p2p_refresh` at 16 s: `page scripts: 17 executed, 0 skipped, 0 failures`, 121 pump turns over 28 s, host alive at 28 s, **no panic/abort, no `pump: [xhr] value is not callable`, no `heap budget exceeded` line, and no fresh jawn-web-host coredump** (`coredumpctl --no-pager list` unchanged; newest entries are the 2026-12-23/25 compositor SIGSEGV/SIGABRT). The page console is not forwarded to the host log, and the Wayland session gave no per-run window capture (`xdotool search --pid` for the fresh host found no window and `import -window root` failed; the persistent host shares the `JawnOS` title), so the p2p map's visual state and click markers were not photographed. The original crash did **not** reproduce on v0.1.8328 in these host runs; the native panic line from v0.1.7814 therefore remains unconfirmed, while the missing `createElementNS` in that build is a confirmed fixed defect.
- **Log noise around the runs.** `~/.local/state/jawnos/jawn-stdout.log` still had repeated `Too many arguments`, `jawn-bt: the BLE bridge refused the token (is $HOME/.jawn/ble.token readable?)`, and the `Prototype mismatch: sub subs::encode_json` warnings (this box was at v0.1.8328; the fix landed in v0.1.8332, job 00001032), plus a new warning not in the original job evidence: `Use of uninitialized value $first_line[7] in hash element at lib/JawnOS/Controller/sesh_check.pm line 285` (posted as follow-up job 00001042). The start-menu path was not retried here because Cyra's AFTER trace already shows `[xhr] value is not callable [at startMenuRender]` + `[jobs] heap budget exceeded; script stopped` on v0.1.8327 (follow-up under 00000983).

### jawn-web DOM-change SceneCache: incremental show and in-layer relayout (2026-12-31, job 00000981 / 00001038)

- **What changed.** `engine/crates/jawn-web-dom/src/layout.rs` adds `element_flow_info` (computed hidden / in-hidden-subtree / out-of-flow / fixed / z-index), `element_dom_node_chain`, and `relayout_fixed_subtree` (lays out only one `position: fixed` element's subtree against the viewport via `inline_block_atomic`, applying its left/right/top/bottom offsets). `BoxRecorder::record_positioned_block` now also records each out-of-flow element's `z-index`. `engine/crates/jawn-web-host/src/page.rs` `SceneCache` adds `try_patch_layer_change`: (a) showing a hidden fixed layer (`display: none -> block`) lays out only that layer and appends its paints when its z-index exceeds every owned layer (`show_fixed_layers`); (b) a mutation inside an owned visible fixed layer (e.g. a row added or moved inside an open menu) relayouts only that layer and replaces its paints in place, or splices the new block into the retained scene with id remapping when the node count changed (`relayout_owned_layer`). Any other change (in-flow edits outside a fixed layer, non-fixed or statically-positioned layers, ambiguous paint order, stylesheet/viewport change) still falls back to the full SceneCache rebuild.
- **Measured (debug test build, dev box).** New regressions in `engine/crates/jawn-web/tests/mousemove_hide_budget.rs` on a 400-row page:
  - `showing_a_hidden_out_of_flow_layer_skips_the_full_layout_walk`: full rebuild 225.3 ms vs show patch 46.9 ms, `rebuild_count` stays 1, the shown layer's paints are appended.
  - `adding_a_row_inside_an_open_fixed_layer_skips_the_full_layout_walk`: full rebuild 188.2 ms vs in-layer relayout 40.5 ms, `rebuild_count` stays 1, both rows painted.
  - the existing hide (`8.5 ms` vs `211.4 ms`) and screensaver canvas-only budget tests still pass.
- **Tests.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test mousemove_hide_budget` (4 passed), `-p jawn-web-dom --lib` (385 passed), `-p jawn-web-host --lib` (183 passed), `-p jawn-web --features jawnjs --test a47_real_page` (15 passed); `t/2300-jawn-web-screensaver-hide-budget.t`.
- **Still open.** In-flow DOM changes outside a fixed layer (e.g. adding a row in normal page flow) still take the full layout walk; `position: absolute` layers without a viewport containing block are not incrementally patched yet; the QA-box live after-number is pending a slot.
## Job 00001031 live Music parity check on the QA box (2026-12-31)

Live check of the Music app through the jawn-web host and the UiMusic protocol screen on the Manjaro QA box `table` (commit `b9ea8c1ea` / v0.1.8328, staged host 2026-12-31 12:31 local, run 13:49-13:56 EST; `perl scripts/build_web.pl --if-stale` answered fresh for the four hosts). QA-box slot shared with the other jawn-web workers: one capture, one bridge run and one live host view.

- **Music window render (PASS, with cost):** `PYTHONPATH=desktop python3 -m jawnos_desktop.jawn_web_shell --capture /tmp/music-qa.png --app music --json --width 1366 --height 738` (record `/tmp/music-capture.json`) returned ok, PNG 1366x738, 126,674 bytes, 3,413 colors, `apps=["music"]`, 19 scripts executed / 0 skipped / 0 failed, 0 pump errors (the record parser reads `jawn-web: pump:` lines only). Wall 33,765 ms, CPU 30,727 ms (91.0% of one core), maxrss 990.9 MB. Startup logged `jawn-web: audio output: pw-cat --playback --format f32 --rate 48000 --channels 2 -`. During the 8 s settle pump the first-party 2,000,000-object jawnjs cap stopped Music's jobs and repeated timers: `[jobs] heap budget exceeded; script stopped (heap_objects=2000000 max_heap_objects=2000000 heap_bytes=183706204)` and repeated `[timer id=N] heap budget exceeded; script stopped (heap_bytes≈179.5 MB)` lines — the window paints, but its background timers/jobs do not keep running.
- **UiMusic protocol screen (PASS):** `perl scripts/engine_ui_bridge.pl --app music --once` returned 10 items: `title` S07E01, `artist` "Star Trek - Testing", `status` Paused, `time` "0:00 / 43:08", `progress_track`, and buttons prev/play/next/refresh with actions `music.prev`/`music.toggle`/`music.next`/`music.refresh` (t/2111 pins the contract). Piping `music.refresh` and two `music.toggle` action lines re-emitted 4 forced states; the state stayed Paused. `music_protocol_transport` dispatches `Websocket` console commands to an open Music window, so with only the bridge there is no player to change state — live playback needs the Music page itself.
- **Live host view with Music open (mounts; does not idle):** injected Manager page + Music window, `DISPLAY=:0`, 1366x738, `JAWN_WEB_TRACE=1`, `#play` click at 15000 ms; 19 scripts, 0 failures; log `/tmp/music-live.log`. Idle sample 7 s after Music open (before the click): 95.2% of one core (6.68 s CPU / 7.02 s wall), PSS 932,139 kB, RSS 934,600 kB; the after-click window was still 81.5% of one core (4.92 s CPU / 6.04 s wall). Heavy pump turns: `turn=10 total_ms=9368.4 jobs_ms=5855.7 timers_ms=3064.8 dynamic_ms=175.1 prepaint_ms=675.6`, `turn=11 total_ms=1039.9 ws_ms=724.2`, `turn=13 total_ms=1080.6 xhr_ms=615.0`, `turn=15 total_ms=1404.4 xhr_ms=1138.4`. `injected move at 75,281` logged `input events=1 queued_us=6452 layout_us=73374 layout_doc_us=2686 layout_boxes_us=68788 dispatch_us=401069 event_us=[401069] prepaint_us=80065`; `injected click at 75,281 (scheduled 15000ms)` produced no completed input/click-to-frame line in the 6 s before the host was terminated. No preempted timer/raf line, and the live host logged no audio output.
- **Result / follow-up:** Music renders, mounts and speaks the UiMusic protocol on jawn-web, but playback was not confirmed (the live `#play` click did not complete; the protocol toggle needs an open Music window) and the host runs ~95% of one core / ~0.93 GB PSS with Music open, pushing the first-party 2,000,000-object cap during capture. Recorded as job 00001043 with the exact evidence; no engine source was changed in this check.
### jawn-web start-menu click: [xhr] value is not callable + heap budget exceeded (2026-12-31, job 00001034)

- **Trace evidence (QA box, commit 70282a2ac / v0.1.8327, real Manager 1366x738, `JAWN_WEB_TRACE=1`, click `#start_menu_toggle`, log `/tmp/trace-after.log`):** at pump turn ~325 (just after the click turn 325) the XHR pump logged `jawn-web: pump: [xhr] value is not callable [at startMenuRender <- at <anonymous> <- at <anonymous> <- at <anonymous> <- at <anonymous> <- at l]`; at pump turn ~334 the jobs pump logged `jawn-web: pump: [jobs] heap budget exceeded; script stopped (heap_objects=... max_heap_objects=... heap_bytes=174458874)`. The page ran 16 scripts with 0 failures and the start-menu panel never opened.
- **Narrowing:** the frame list makes `startMenuRender` the innermost user frame (so the failing callee is a value that is not a function, not a throw inside a nested user function). In `public/js/manager/manager/05_start_menu.js` the only unguarded cross-file helpers it calls are the lazy-app stub `assistantIconInitializer` (installed by `lazy.js` from `jawnos_app_entry`, real definition in the lazily loaded `/js/chunks/assistant.js`) and `taskbarDisplayer`; the other optional helpers in the same function are already `typeof`-guarded (`jawnosSearchPlace`, `mailDotPaint`, `ticketDotPaint`). The earlier start-menu blockers fixed in job 00000623 (dynamic chunk pump, `replaceChild`, `Array.prototype.sort`, `createElementNS`) are recorded above.
- **Defensive change:** `startMenuRender` now guards `assistantIconInitializer()` and `taskbarDisplayer()` with `typeof ... == 'function'`, matching the existing guards in the same function.
- **Remaining (job 00001034 stays open):** confirm on the QA table which helper is missing (or whether the 2M-object/174 MB heap cap in `jawnjs` tick stops the script before the menu renders) and add a regression test; related live follow-ups are 00001039 (dblclick/delegated click trace) and 00001043 (Music 2M heap cap on the QA box).
- **Status 2026-12-31 14:15 EST (Felicity, after Janeway's v0.1.8345 guards; job stays open):**
  - **QA-box proxy session lapsed (job 00000966):** from the box, `curl http://127.0.0.1:46699/manager`
    and `/js/manager/bundle.js` answer **HTTP 401 `{"error":"session lapsed"}`** (53 bytes) — the
    desktop's long-lived jawn-web proxy (pid 1538, started 00:43) holds an expired session, so a fresh
    traced host on the box now gets 401 for the page, the bundle and every XHR. No valid live
    start-menu trace is possible on the box until the desktop view is restarted (or its login
    renewed). The 13:29–13:43 runs above loaded and ran the page, so the lapse came later.
  - **Analysis of Cyra's `/tmp/trace-after.log`:** the `[xhr] value is not callable [at startMenuRender
    <- at <anonymous>x4 <- at l]` line is emitted in pump turn 325's XHR phase; the `[jobs] heap
    budget exceeded; script stopped (heap_objects=2,000,000 heap_bytes=174,458,874)` stop comes nine
    turns later (turn 334). `engine/crates/jawn-web-host/src/page.rs:78-88` prints `error.stack`
    lines in order, so the first frame is the error site: a **direct callee of `startMenuRender`**
    was not callable at that moment. Every same-file helper it calls is defined in the bundle,
    nothing shadows those names (`public/js/manager/manager/05_start_menu.js`), and `lazy.js:308-319`
    shows the `jawnos_app_entry` stubs are real functions; the only cross-file callees are
    `jawnosStartMenuPlace` (`taskbar.js`), `assistantIconInitializer` (chunk) and `taskbarDisplayer`
    (`windows.js`) — the last two are now guarded (v0.1.8345). A half-done render while the
    2M-object heap stop halts the script inside the XHR/click chain remains the best fit (job
    00001049: DOM wrapper methods per node in `dom_bindings.rs`).
  - **Follow-up to land (blocked today):** guard the last unguarded cross-file helper
    (`jawnosStartMenuPlace`) in `startMenuRender` and `startMenuShowShipped`, add `t/2325` pinning
    the guarded renders, then re-test on the box once worker X's `dom_bindings.rs` prototype fix
    lands and the desktop proxy session is renewed.

### A11.2 live-host measurement — QA box v0.1.8340 (2026-12-31 14:01 EST, job 00000331, corr web-a112; partial: box only)

- **Method:** `jawn_web_shell.Shell` (`start_proxy` + `injected_page` + `host_argv` = `host --url http://127.0.0.1:<proxy>/manager --runtime jawnjs --first-party --route-bridge --window-id jawnos-desktop --title JawnOS --width 1024 --height 600 <view.html>`, 160,209-byte injected page from the box's live login session) against the box's staged `perl/web/jawn-web` (VERSION 0.1.8340, binary mtime 2026-12-31 12:31 EST) under a private `jawnos-compositor --headless 1280x720` (private `XDG_RUNTIME_DIR`, `WAYLAND_DEBUG=1`), 18 s warm-up then two 10 s `sample_host` windows. Live rows = the long-running desktop view host (`--window-id jawnos-desktop --width 1366 --height 738`, started 00:43 EST; the binary was rebuilt at 12:31 so the process runs the earlier build), sampled twice for 10 s. Frames = `wl_surface#N.commit` lines in the Wayland debug log between sample start and end. Qt baseline not re-run. Harness: `.worktrees/jawn-web-331-measure/.shots/a112_box_measure.py` (gitignored scratch; box `/tmp` copy removed).
- **Fresh live host, real Manager page:** host log `page scripts: 16 executed, 0 skipped, 0 failures`. Sample A **62.45% of one core, PSS 445.4 MB, RSS 438.8 MB, 51.8 wakeups/s**, 7 threads (`jawn-web-page` 53.5%, `jawn-web-raster` 1.0%), 4 ESTAB loopback connections to the proxy, **0 `wl_surface#6.commit` in 10 s**; sample B **30.83% CPU, PSS 447.2 MB, RSS 449.4 MB, 22.5 wakeups/s**, 3 threads (page 47.5%, raster 0.8%, main 0.1%), 3 ESTAB to the proxy, **0 commits**. The one frame in the run was a 1280×720 `wl_shm` buffer committed ~8 s into the warm-up (`wl_surface#6.damage(0, 0, 1280, 720)` + `commit`). The PSS target holds; the <3% idle-CPU target does not.
- **Live desktop view (same process, 1366×738, started 00:43 EST, ~13.3 h uptime):** 3 threads (`jawn-web-page` 97.9%, `jawn-web-raster` 0.0%, main 0.0%), **81.49% / 83.93% of one core, PSS 900.9 / 890.9 MB, RSS 903.7 / 893.7 MB, 3.9 / 4.7 wakeups/s**; children `pw-cat --playback --format f32 --rate 48000 --channels 2 -` and `perl scripts/engine_route_bridge.pl`. Both targets unmet; PSS is ~105 MB lower than the 2026-12-30 1005.8 MB 27 h reading.
- **Live socket/bridge behaviour:** the desktop proxy on `127.0.0.1:46699` answers `GET /manager` **200** (156,458 bytes, 1.47 s) and `GET /manager/health` **200** (5,476 bytes) — the 2026-12-30 401 session expiry is gone. At idle the live host holds **no established TCP socket in `ss -tnp`** (no 46699/jawn-web/engine_route match); the fresh host kept 3–4 ESTAB loopback connections to its proxy port through both samples, and the live view's route bridge is its `engine_route_bridge.pl` child.
- **Remainder:** laptop and phone rows are not touched this hour; the fresh host's post-18 s steady state (screensaver rAF) and the Qt baseline are still to sample. Job 00000331 stays open.
- **Verify:** docs-only record; `perl scripts/docs_for_change.pl --staged`; `perl scripts/tests_for.pl --staged --run`.

### jawn-web DOM-change SceneCache: absolute layers and inert in-flow skip (2026-12-31, job 00000981 / 00001038)

- **What changed.** `engine/crates/jawn-web-dom/src/layout.rs` adds `PositionedRecord` (records each out-of-flow element's `z-index`, the containing block `(x, y, width, height)` it was laid out against, and its paints) and `FlowInfo.positioned_ancestor`; `relayout_positioned_subtree` now takes an explicit containing block and handles `position: absolute | fixed`. `engine/crates/jawn-web-host/src/page.rs` `SceneCache` stores each owned element's containing block (`owned_containing`): an in-layer change inside an owned visible `position: absolute` layer (e.g. a row added inside an open absolute menu under a `position: relative` host) relay outs only that layer against its recorded containing block; showing a hidden layer works for `fixed` and for `absolute` with no positioned ancestor (viewport containing block). `try_skip_inert_mutations` skips the rebuild entirely for child-list/character-data edits inside a `display: none` subtree and for adding only hidden nodes. Visible in-flow changes outside an out-of-flow layer still fall back to the full rebuild.
- **Measured (debug test build, dev box).** New regressions in `engine/crates/jawn-web/tests/mousemove_hide_budget.rs` on a 400-row page:
  - `adding_a_row_inside_an_open_absolute_layer_skips_the_full_layout_walk`: full rebuild 714.8 ms vs absolute in-layer relayout 34.2 ms, `rebuild_count` stays 1, both rows painted.
  - `in_flow_changes_inside_a_hidden_subtree_skip_the_rebuild`: editing a `display: none` in-flow subtree leaves `rebuild_count` at 1 with no frame change.
  - existing fixed show (`48.5 ms` vs `268.3 ms`), fixed in-layer row add (`37.5 ms` vs `854.3 ms`), hide (`7.3 ms` vs `818.2 ms`) and screensaver canvas-only budget tests stay green.
- **Tests.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test mousemove_hide_budget` (6 passed), `-p jawn-web-dom --lib` (385 passed), `-p jawn-web-host --lib` (183 passed), `-p jawn-web --features jawnjs --test a47_real_page` (15 passed); `t/2300-jawn-web-screensaver-hide-budget.t`.
- **Still open.** Visible in-flow DOM changes outside an out-of-flow layer (adding a visible row in normal page flow) still take the full layout walk; showing a hidden absolute layer whose containing block is a positioned ancestor falls back to the full rebuild; the QA-box live after-number is pending a slot.
## Job 00001043 Music heap-cap and play-click characterisation (2026-12-31)

Follow-up to 00001031 on the Manjaro QA box `table` (commit `b9ea8c1ea` / v0.1.8328, staged host 2026-12-31 12:31 local, run 14:08-14:12 EST): one 8000 ms settle capture each for the Manager baseline and `--app music` with `JAWN_WEB_STATS=1`, plus one live Music host view with the `#play` click at 12000 ms and a 12 s wait after it.

- **Baseline Manager capture (no app):** `music-stats-baseline` rc 0, 16 scripts / 0 failures, wall 22.25 s. `stats load` 169,160 objects / 14,862,200 bytes / 325,621 slots, rss 361,492 kB; `stats settle` 240,749 objects / 21,265,350 bytes / 984,587 slots, rss 620,072 kB; no heap-budget lines. (It also logs `audio output: pw-cat ...` at startup, so that line is not Music-specific.)
- **Music capture (`--app music`):** `music-stats-app` rc 0, 19 scripts / 0 failures, wall 34.58 s. `stats load` 169,734 objects / 15,494,114 bytes / 326,253 slots, rss 363,532 kB. The 8 s settle pump reached the first-party 2,000,000-object cap: `[jobs] heap budget exceeded; script stopped (heap_objects=2000000 max_heap_objects=2000000 heap_bytes=183,706,204)` and repeated timer stops at `heap_bytes≈179.6 MB`; `stats settle` after the stops/GC was `heap_bytes=88,301,362` (~84 MB). So the Music window adds ~1.76 M live objects over load and stops its jobs/timers at the cap; the baseline stays ~240k objects.
- **Play click confirmed (slow; blocked by the cap):** live host view with Music open, `#play` click at 12000 ms, 12 s after-click wait: 19 scripts / 0 failures; idle before the click 96.0% of one core (6.72 s CPU / 7.0 s wall), RSS 948,532 kB; after-click window 97.4% of one core (11.69 s CPU / 12.0 s wall). The click completed with `input events=2 queued_us=2347 layout_us=74727 layout_recomputes=2 layout_doc_us=3418 layout_boxes_us=70238 dispatch_us=6,504,146 event_us=[4,309,286, 2,194,859] cursor_us=776 prepaint_us=128,209` and `click-to-frame_ms=6732.1` (6.73 s). During that turn the pump logged `[xhr] heap budget exceeded; script stopped (heap_bytes=179,756,450); [websocket] heap budget exceeded ... (179,757,426); [timer id=1] heap budget exceeded ... (179,757,506)`. The UiMusic protocol screen after the run still read `S07E01 / Paused / 0:00 / 43:08`, and the live host logged no audio output/pw-cat — playback did not start because the play XHR/WebSocket/timer were stopped at the cap.
- **Result:** render, mount and UiMusic remain PASS, and the play click does complete (click-to-frame 6.73 s), but the 2M live-heap cap is the blocker: it stops the Music window's jobs/timers and the play request itself, and the host stays ~96-97% of one core / ~0.93 GB RSS with Music open. Root fix is tracked by job 00001049 (DOM wrapper cost: `wrap(id)` in `engine/crates/jawn-web-host/src/dom_bindings.rs` re-creates ~180 functions/accessors per node wrapper and keeps them alive via `wrappers[id]`; worker X hoisting them to a prototype); job 00001043 stays open until that fix lands and a short QA-box re-run confirms the cap stop is gone and the play click works.
### 00001039 canvas double-click: queued input time for dblclick synthesis (2026-12-31, Jackson)

- **Root cause.** `PageWorker::send_input` stamps every queued input with `Instant::now()` (`engine/crates/jawn-web-host/src/page_worker.rs:387`), but the worker's input-drain loop discarded it (`for (event, _queued) in &inputs`, `page_worker.rs:867`) and `Dom::handle_input` timed the two releases with `Instant::now()` (`engine/crates/jawn-web-dom/src/forms.rs` release arm). On the QA box a pump turn can sit between the first and second release of an 80 ms double-click (the same box measured 0.3-5.2 s pump turns), so the two clicked releases looked >500 ms apart and `Dom::double_click` was never synthesized — matching the 00001039 live result (events=4/5 dispatched, handlers ran, no reset). The DOM delivery path itself is sound: `dblclick` bubbles and is recorded in the event trace (`engine/crates/jawn-web-dom/src/events.rs:943`) and forwarded through `__jawn_dom_dispatch_js`, so the delegated `$(document).on('dblclick', '.background', printerBackgroundDblClick)` reaches `nowResetter()` once synthesis fires.
- **Fix.** `Dom` carries `input_time: Option<Instant>` (`engine/crates/jawn-web-dom/src/dom.rs:317`) with `set_input_time` (`forms.rs:2305-2312`); the release arm uses `self.input_time.unwrap_or_else(Instant::now)` for `last_click`, and the worker drain loop sets it from the queued stamp around `handle_input_to_js` and clears it after (`page_worker.rs:867, 875-879`). Synthetic clicks and direct test calls without a stamp keep the old wall-clock behaviour.
- **Tests.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test canvas_path2d` (9 passed, including `delegated_dblclick_uses_the_queued_input_time_across_a_slow_pump_turn`: an 80 ms queued pair fires `cv:cv:dblclick`; then a 620 ms wall-clock delay between the two releases with queued stamps 80 ms apart still fires it); `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web-dom --lib` (385 passed).
- **Remainder.** This is the code-side fix + regression test for the double-click part of job 00001039; a fresh QA-box host rebuilt after this lands should confirm the visible time-machine reset (box slot pending). The start-menu part of 00001039 is handled under job 00001034 by the leader.

### jawn-web DOM-change SceneCache: incremental in-flow relayout (2026-12-31, job 00000981 / 00001038)

- **What changed.** `engine/crates/jawn-web-dom/src/layout.rs` adds `ChildLayoutCache` / `CachedChildLayout`: each self-contained normal-flow block child's laid-out paints plus box/scroll/transform/pointer-events records are cached keyed by the child's live DOM node id. `render_scene_boxes_and_positioned_blocks_with_cache` takes the cache and a dirty DOM-node set: clean block children are reused (nodes shifted to the new position, boxes/scrolls/transforms re-recorded against the current snapshot elements) without re-running `layout_block`/text measurement; dirty children are laid out normally and re-cached. `engine/crates/jawn-web-host/src/page.rs` `SceneCache::try_incremental_inflow` computes the dirty set from the mutation log (targets + ancestors; descendants too for attribute mutations) and replaces the full rebuild on a mutation when the incremental pass reused at least one child. Children with positioned descendants, floats or canvases are never cached; when nothing is reusable the pass counts as a full rebuild. Scene and element boxes are identical to a full rebuild (`adopt_input_layout` uses the incremental snapshot/boxes).
- **Measured (debug test build, dev box).** New regressions in `engine/crates/jawn-web/tests/mousemove_hide_budget.rs` on a 400-row page:
  - `adding_a_visible_in_flow_row_reuses_clean_children`: full rebuild 232.7 ms vs incremental relayout 36.3 ms, `rebuild_count` stays 1, the new row is painted.
  - `incremental_in_flow_scene_and_boxes_match_a_full_rebuild`: the incremental scene matches a fresh full rebuild node for node and records the same element boxes.
  - the seven existing hide/show/absolute-layer/screensaver budget tests stay green.
- **Tests.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test mousemove_hide_budget` (8 passed), `-p jawn-web-dom --lib` (385 passed), `-p jawn-web-host --lib` (183 passed), `-p jawn-web --features jawnjs --test a47_real_page` (15 passed).
- **Still open.** The QA-box live after-number for the DOM-changing click is pending a slot (owner closing; proxy session renewal). In-flow changes to elements that carry floats/canvases/positioned descendants fall back to a full relayout of that child.
### 00001039 live re-test on QA box v0.1.8354 — dblclick reset works; start-menu still blocked by heap cap (2026-12-31, Jackson)

- **Box.** Manjaro QA box `table` pulled to `889d40808` / v0.1.8354 (fresh login_session proxy 39247, view `jawn-web-view-gzb7a7r0.html`); `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` staged `perl/web/jawn-web` (10,651,624 bytes, 2026-12-31 14:28:32 local). Fresh traced host 1366x738 (`--runtime jawnjs --first-party --route-bridge`, `JAWN_WEB_TRACE=1`) on DISPLAY=:0; new window found by before/after `xdotool search --name JawnOS`; the persistent desktop host was left untouched.
- **Double-click (`#timeline` at 400,62).** Four wheel notches (button 5, 120 ms apart) panned the time machine; screenshot `/tmp/j1039-t0.png`; then two xdotool clicks 80 ms apart (`--repeat 2 --delay 80 1`) at the same point, 4 s later screenshot `/tmp/j1039-t1.png`: `compare -metric AE` = **557,693 pixels (0.5532 of the frame)** changed — the double-click now visibly resets the view on the rebuilt host (00001039 part 2, landed v0.1.8353; before that the same 80 ms xdotool pair produced no visible change). Input trace: `input events=2 queued_us=44519 ... event_us=[...]`; `click-to-frame_ms=3139.0`, `6149.3`, `3405.1`; no panic/abort and `coredumpctl` unchanged (still the 2026-12-25 compositor entries).
- **Start-menu click (`#start_menu_toggle` at 1346,22).** One click, 4 s wait, screenshot `/tmp/j1039-t2.png`: `compare -metric AE` vs t1 = **0** (no visible change — the menu did not open). Host log: `page scripts: 16 executed, 0 skipped, 0 failures`, then `jawn-web: pump: [xhr] heap budget exceeded; script stopped (heap_objects=... max_heap_objects=... heap_bytes=180603834); [websocket] heap budget exceeded; script stopped`. The v0.1.8354 start-menu guards did not get past the 2M-object heap cap stop on this box; that remains with job 00001034 and worker X's 00001049 heap-cap fix. No `[xhr] value is not callable` line appeared before the cap stop in this run.
- **Files on the box:** `/tmp/j1039-host.log`, `/tmp/j1039-t0.png`, `/tmp/j1039-t1.png`, `/tmp/j1039-t2.png`.

### jawn-web DOM wrapper heap cap fixed — one shared nodeProto (2026-12-31, job 00001049)

- **Root cause.** `DOM_SHIM_JS` `wrap(id)` (`engine/crates/jawn-web-host/src/dom_bindings.rs`) built every node wrapper as an object literal carrying ~183 function-valued properties (80 getters, 37 setters, 118 `: function` methods, DOM constants), re-created on each wrapped node. `wrappers[id] = node` keeps each wrapper alive for the page's life (only permanently removed subtrees are forgotten, 00000764), so the Manager's ~13k DOM nodes cost ~2.4M jawnjs heap objects and tripped the first-party 2,000,000-object cap (`engine/crates/jawn-web-net/src/policy.rs`) with heap_bytes ≈ 174–184 MB: `[jobs] heap budget exceeded; script stopped (heap_objects=2,000,000 max_heap_objects=2,000,000 heap_bytes=183,706,204)` (Music capture, 00001043) and `heap_bytes=174,458,874` (start-menu click, 00001034).
- **Fix.** Every accessor, method and DOM constant now lives once on the shared `nodeProto`; each function reads its own node through `this._id` (`var id = this._id;` at the top of every getter/setter/method) instead of closing over the wrapper's `id`. `wrap(id)` creates `{ _id: id }` (canvas nodes keep their own `_canvasId`/`_ctx` and `width`/`height`/`getContext` override) and `Object.setPrototypeOf(node, nodeProto)`. `nodeProto.constructor = function Node() {}` keeps jQuery's `isPlainObject(node)` false (00000483). Wrapper identity, `removeChild` detach retention and forget-on-remove are unchanged.
- **Measured before/after (local jawnjs, `engine/crates/jawn-web/tests/heap_retention.rs`):** a page wrapping 400 div+span pairs (800 wrappers, every accessor path touched), after a full mark/sweep: **before 147,200 heap objects (184 per wrapper), after 800 (1 per wrapper)** — 184x fewer; 0-node control 2,287 / 2,103. Extrapolated at ~13k Manager nodes: ~2.4M → ~13k heap objects.
- **Tests.** `engine/crates/jawn-web/tests/heap_retention.rs` (`dom_node_wrappers_do_not_allocate_their_methods_per_node`, `dom_wrappers_share_one_prototype_and_read_their_own_node`), `dom_bindings::tests::wrapping_dom_nodes_allocates_constant_heap_objects_per_node`, plus the existing `removed_dom_nodes_drop_cached_wrappers_and_listeners` / `remove_child_detach_retains_wrapper_identity_and_listeners`; `cargo test --offline -p jawn-web-host --lib --features jawnjs` (201 passed) and `-p jawn-web --features jawnjs --test a47_real_page --test a48_native_jquery --test mousemove_hide_budget --test a49_real_manager_js` (15 / 19 / 4 / 5 passed).
- **QA-box live after-number:** pending a slot with a rebuilt host (the staged v0.1.834x binary predates this fix); the box's before evidence is the 2,000,000-object stop lines above. Job 00001049 stays open until the live after-number is recorded.

### jawn-web QA-box live after-number — nodeProto fix (v0.1.8364) cuts the baseline heap but the 2M-object cap still trips on Music and the start-menu click (2026-12-31, Janeway, job 00001034 / 00001049 / 00001043)

- **Box.** Manjaro QA box `table` (uuid `V0XVB5E9u51K9DG`), checkout `aa3fe9637` / v0.1.8364 (includes `b9c5f9807` nodeProto fix; `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` answered fresh for `jawn-web`/`jawn-ui-host`/`jawn-web-console`; `perl/web/jawn-web` 10,684,952 bytes, mtime 2026-12-31 15:31 local — after `dom_bindings.rs` 15:30, and the embedded DOM shim carries `nodeProto`/`setPrototypeOf`). Proxy 39247 answers `GET /manager` 200; view `jawn-web-view-gzb7a7r0.html`. The persistent desktop host was left untouched.
- **Baseline Manager capture (`jawn_web_shell --capture --json`, `JAWN_WEB_STATS=1`, 1366x738):** 16 scripts / 0 failures, 0 pump errors; wall 16,974 ms, CPU 9,381 ms (55.3%), maxrss 528 MB, PNG 145,774 bytes. `stats load` heap_objects=42,017 heap_bytes=4,370,271 heap_slots=198,767 rss_kb=317,028; `stats settle` heap_objects=33,421 heap_bytes=4,008,911 heap_slots=770,084 rss_kb=541,124; **no heap-budget stop**. Before the nodeProto fix (v0.1.8328, 00001043): load 169,160 objects / 14,862,200 bytes; settle 240,749 objects / 21,265,350 bytes; rss 620,072 kB. So the fix cuts baseline settle objects ~7.2x and settle heap bytes ~5.3x.
- **Music capture (`--app music`, same host / `JAWN_WEB_STATS=1`):** 19 scripts / 0 failures; wall 40,066 ms, CPU 34,016 ms (84.9%), maxrss 986.3 MB. `stats load` 42,042 objects / 4,956,876 bytes / 198,853 slots. The settle pump **still trips the first-party 2,000,000-object cap**: `settle pump: [jobs] heap budget exceeded; script stopped (heap_objects=2,000,001 max_heap_objects=2,000,000 heap_bytes=188,763,895)`; after the stops/GC `stats settle` heap_objects=43,806 heap_bytes=6,105,248 heap_slots=2,000,001 rss_kb=1,010,108 (~987 MB). Before (v0.1.8328): stop at heap_bytes=183,706,204, after stops heap_bytes=88,301,362. The nodeProto fix slashes the *retained* Music heap after GC (~88 MB → ~6 MB), but Music's transient settle-pump peak still reaches the 2M-object cap (188.8 MB) and stops its jobs/timers — playback is still blocked and the root cause stays open (job 00001049).
- **Live start-menu click (fresh traced host, 1366x738, `DISPLAY=:0`, `JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20`, `JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle' JAWN_WEB_CLICK_MS=12000 JAWN_WEB_CLICK_EVERY_MS=4000`, url `http://127.0.0.1:39247/manager`, log `/tmp/jan4-host.log`):** 16 scripts / 0 failures. Three injected clicks at `1346,22` (12/16/20 s) all dispatched (`input events=2`, `click-to-frame_ms=3883.1 / 1841.0 / 1835.2`); `~/manager.log` records `GET /manager/start_menu 200` slow requests (ms=432, ms=278) during the run, so the toggle handler and its XHR ran, and **no `[xhr] value is not callable` line** appeared. The page then hits the cap again: `pump: [xhr] heap budget exceeded; script stopped (heap_objects=2,000,000 max_heap_objects=2,000,000 heap_bytes=187,731,918); [websocket] ... (187,732,174); [timer id=1] ... (187,732,254)`, the page worker stalls (pump turn total_ms=7809.7 xhr_ms=7339.0; repeated `click selector eval: page worker eval did not answer: timed out waiting on channel`; a click queued 20,293,832 us ≈ 20.3 s; a second `[jobs] heap budget exceeded ... heap_bytes=182,688,280`). `grim` captures of the Wayland output were identical across the run (mean 0.086, diff ~3e-5) because the fresh host's X11 window was not the visible topmost surface, so the menu's on-screen state was not photographed; the cap stop is the live evidence that the start-menu click still does not render cleanly on v0.1.8364.
- **Fresh-host idle sample (v0.1.8364, no input, screensaver up, ~40 s after load then a 10 s window):** 98.96% of one core (991 ticks in 10.014 s), PSS 426,792 kB, RSS 430,040 kB, 3 threads, no heap-budget stop (before on v0.1.8340: fresh live host 62.45%/30.83% CPU, PSS 445.4 MB). The screensaver rAF still keeps a fresh host near one core (job 00000967 / 00000996).
- **Files on the box:** `/tmp/jan-baseline.json`, `/tmp/jan-music.json`, `/tmp/jan4-host.log`, `/tmp/jan4-s1..s5.png`. Fresh hosts killed; persistent desktop host untouched.
### jawn-web DOM-change SceneCache: absolute layer under a positioned ancestor + in-flow child carrying positioned descendants (2026-12-31, Indie, job 00001038 / 00000981 remainder 4)

- **What changed.** (a) `SceneCache` incremental show now handles a hidden `position: absolute` layer whose containing block is a positioned ancestor: the ancestor's content box comes from the cached input-layout border box (`layout::element_box_path`, `positioned_ancestor_dom_node`, `positioned_ancestor_containing_block`), the layer is laid out in isolation against it, and `owned_containing` records the block for later relayouts; it falls back to a full rebuild when the block cannot be derived (percentage padding, percent/calc/replaced/aspect height, missing input layout). (b) `ChildLayoutCache` caches a clean in-flow block child carrying out-of-flow positioned descendants whose containing block lives inside the child's subtree (`PositionedRecord` / `PositionedBlock.owner`); a reused child re-records its positioned blocks with shifted paints and containing block; a child whose containing block is outside the subtree (fixed/viewport or an ancestor above) stays uncached by design; floats and canvas-slot children stay uncached.
- **Measured (debug test build, dev box).** New regressions in `engine/crates/jawn-web/tests/mousemove_hide_budget.rs`: `showing_a_hidden_absolute_layer_under_a_positioned_ancestor_skips_the_full_layout_walk` full rebuild 214.6 ms vs patch 63.0 ms, `rebuild_count` stays 1 (menu text laid out at the relative host content x=20 + left:10); `in_flow_change_reuses_a_clean_child_carrying_a_positioned_descendant` full rebuild 42.7 ms vs patch 1.0 ms, `rebuild_count` stays 1, incremental scene == full rebuild.
- **Tests.** `mousemove_hide_budget` 10 passed, `jawn-web-dom --lib` 385 passed, `jawn-web-host --lib` 183 passed, `a47_real_page` 15 passed; `perl scripts/tests_for.pl --staged --run` 26 files / 1644 assertions PASS; docs_gate pass (accepted reasons in `scripts/docs_gate_accepted.json`).
- **Still open.** The QA-box live after-number for the DOM-changing click is still pending a slot (the start-menu click now hits the 2M-object heap cap, see the v0.1.8364 live section above); floats and canvas-slot in-flow children still fall back to a full relayout of that child.
### jawn-web transient ~2M-object heap peak root cause fixed — lazy arguments arrays and cached DOM helpers (2026-12-31, job 00001049)

- **Second root cause after the nodeProto wrapper fix.** Live QA on v0.1.8364 (nodeProto landed) showed retained heap dropped to 33,421 objects / 4 MB for the Manager baseline and 6.1 MB after Music GC, yet Music's settle pump and the start-menu click still stopped at the 2,000,000-object cap (`heap_bytes` 187.7–188.8 MB). The remaining peak was transient: every non-arrow JS function call allocated an `arguments` Array heap object even when the function nothing named `arguments`, and every `el.style` / `el.classList` / `el.dataset` read built fresh helper objects (plus ~9 classList closures) per access.
- **Fix A (jawnjs, `engine/crates/jawnjs/src/runtime.rs`, `runtime_suspend.rs`):** `UserFn` records `uses_arguments`, precomputed from its AST (`body_uses_arguments`, descending nested arrows/functions/classes/patterns); `call_user_fn` allocates the `arguments` Array only when the function actually reads it. A function that never names `arguments` allocates no arguments array per call; `arguments` and nested arrows reading it still work. Test: `functions_not_using_arguments_do_not_allocate_an_arguments_object` (1000 calls without `arguments` allocate ≤50 objects; `arguments.length`/index and nested arrow cases pass).
- **Fix B (DOM shim, `engine/crates/jawn-web-host/src/dom_bindings.rs`):** per-node helper objects are cached in `classLists`/`styles`/`datasets` maps and dropped by `forgetSubtree`; `classList`/`style` getters return the same object (stable identity). Style entries and class tokens are cached and invalidated on writes (`setAttribute`, `className`, `classList.add/remove/toggle`, `style.setProperty`, etc.); camel↔dash conversions use loops instead of per-call regex callbacks. Test: `dom_bindings::tests::style_classlist_dataset_helpers_are_cached_per_node` (stable identity, correct values, 500 repeated helper reads allocate ≤500 objects).
- **Tests / verify:** `cargo test --offline -p jawn-web-host --lib --features jawnjs style_classlist_dataset_helpers_are_cached_per_node`, `cargo test --offline -p jawnjs functions_not_using_arguments_do_not_allocate_an_arguments_object`, and `perl scripts/run_tests.pl t/2105-jawn-web-engine.t`; a live QA-box re-run is still needed for the after-number (Janeway's `qa-table-live` slot).

### jawn-web QA-box live after-number — heap-cap fix (v0.1.8386): start-menu click opens, Music settle under the cap; 00000981 first-mousemove dispatch 3.4 ms (2026-12-31, Janeway, job 00001049 / 00001034 / 00001043 / 00001038 / 00000981)

- **Box.** Manjaro QA box `table` (uuid `V0XVB5E9u51K9DG`), pulled to `d41f60797` / v0.1.8386 (Hazel's 00001049 fix `390c93a9a`: lazy arguments arrays in jawnjs + cached DOM style/classList/dataset helpers; `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` rebuilt `perl/web/jawn-web` 10,711,400 bytes, 2026-12-31 20:53:46 local). Proxy 39247 answers `GET /manager` 200; view `jawn-web-view-gzb7a7r0.html`; persistent desktop host untouched.
- **Baseline Manager capture (`jawn_web_shell --capture --json`, `JAWN_WEB_STATS=1`, 1366x738):** 16 scripts / 0 failures, 0 pump errors; wall 18,292 ms, CPU 8,540 ms (46.7%), maxrss 310.0 MB (v0.1.8364: 528 MB; v0.1.8328: 620 MB). `stats load` heap_objects=41,127 heap_bytes=4,280,813 heap_slots=98,032 rss_kb=285,400; `stats settle` heap_objects=32,676 heap_bytes=3,946,891 heap_slots=98,032 rss_kb=298,100; no heap-budget stop. (v0.1.8364: settle 33,421 objects / 4,008,911 bytes / 770,084 slots / rss 541,124.)
- **Music capture (`--app music`, `JAWN_WEB_STATS=1`):** 19 scripts / 0 failures; wall 36,592 ms, CPU 33,422 ms (91.3%), maxrss 358.8 MB (v0.1.8364: 986.3 MB). `stats load` 41,151 objects / 4,867,306 bytes / 98,071 slots; `stats settle` 90,647 objects / 11,862,432 bytes / 136,898 slots (rss 367,772 kB) — **no heap-budget stop** (v0.1.8364: `settle pump: [jobs] heap budget exceeded ... heap_objects=2,000,001 heap_bytes=188,763,895`; v0.1.8328: 183,706,204). Music still runs ~91% of one core.
- **Live start-menu click (fresh traced host, 1366x738, `DISPLAY=:0`, `JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20`, single `JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle' JAWN_WEB_CLICK_MS=12000`, log `/tmp/jan7-host.log`):** 16 scripts / 0 failures, **0 heap-budget stops, 0 `[xhr] value is not callable`, 0 eval timeouts**. `injected move at 1346,22`: `input events=1 queued_us=3885 layout_us=7001 layout_recomputes=1 layout_doc_us=1785 layout_boxes_us=4100 dispatch_us=36857 prepaint_us=9043`; `injected click at 1346,22` (scheduled 12000ms): `input events=2 queued_us=3922 layout_us=5328 layout_recomputes=2 layout_doc_us=1193 layout_boxes_us=3340 dispatch_us=3664041 event_us=[1678621, 1985418] prepaint_us=43105`; `click-to-frame_ms=3731.9`. `~/manager.log` records `GET /manager/start_menu 200` (slow request ms=397). Screenshot before/after the click (`/tmp/jan7-before.png` → `/tmp/jan7-after.png`, `compare -metric AE` = 0.0479 of the frame): the after OCR gains the start-menu categories (water, programming, …), the footer (Restart | Shutdown) and the moved-in "anything?" search — **the start menu opens** (the v0.1.8354/8364 runs showed no menu and a heap-cap stop). A 3-click repeat run (`JAWN_WEB_CLICK_EVERY_MS=4000`, `/tmp/jan6-host.log`) also had 0 heap stops, 0 pump errors and 3 dispatched clicks (click-to-frame 3713.7 / 1745.8 / 1787.7 ms, `GET /manager/start_menu 200` ms=397, 4 pump turns with xhr ≥300 ms), but the last 3 selector evals timed out after the menu opened (`page worker eval did not answer`) — the page worker is busy rendering the menu, not stopped by the cap.
- **First-mousemove after screensaver (Indie, local debug test build, job 00000981 remainder, landed v0.1.8390 `b900c3d5b`):** `Canvas::clear_rect` whole-canvas no-clip fast path (`pixels.fill(0)`) and `screensaver.js` onInput idle re-arm debounce (at most once per 250 ms): first-move dispatch 25.3 ms → 3.4 ms (clearRect 24.2 ms → 0.2 ms; a burst of 10 hidden moves 2.9 ms each). Tests: `mousemove_hide_budget` 11 passed, `jawn-web-dom --lib` 386 passed, `tests_for --staged --run` 20 files / 4064 assertions PASS. Remaining: Firefox like-for-like comparison; the Locked page's own mousemove handlers (`printerBackgroundMouseMove` in public/js/chunks/printer_common.js) still in dispatch; two timing-ratio budget tests can flake under heavy load.
- **Files on the box:** `/tmp/jan2-baseline.json`, `/tmp/jan2-music.json`, `/tmp/jan6-host.log`, `/tmp/jan7-host.log`, `/tmp/jan7-before.png`, `/tmp/jan7-after.png`. Fresh hosts killed; persistent desktop host untouched.
### jawn-web QA-box live after-number — first PointerMove after the screensaver hides on v0.1.8391 (2026-12-31, Janeway, job 00000981)

- **Box.** Manjaro QA box `table` (uuid `V0XVB5E9u51K9DG`), pulled to `f0261669c` / v0.1.8391 (includes Indie's 00000981 remainder `b900c3d5b`: `Canvas::clear_rect` whole-canvas fast path + `screensaver.js` idle re-arm debounce); staged `perl/web/jawn-web` rebuilt 21:00:59 local (`canvas.rs` 21:00:09). Fresh traced host 1366x738 on `DISPLAY=:0` (`JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20`, log `/tmp/jan9-host.log`), 16 scripts / 0 failures, 0 heap stops.
- **First physical mousemove after the screensaver (`xdotool mousemove 683,400`):** `input events=1 queued_us=468 layout_us=5392 layout_recomputes=1 layout_doc_us=1141 layout_boxes_us=3194 dispatch_us=12931 event_us=[12930] cursor_us=347 prepaint_us=8008`. A second move (`683,420`): `queued_us=18973 layout_us=4623 layout_recomputes=2 dispatch_us=9130 event_us=[9129] prepaint_us=7671`. The screensaver hide dispatches in **12.9 ms** (v0.1.8386 injected move on the same page: `dispatch_us=36857 prepaint_us=9043`; local debug test 25.3 ms → 3.4 ms).
- **Files on the box:** `/tmp/jan9-host.log`. Fresh host killed; persistent desktop host untouched.
### jawn-web Music-open pump breakdown (v0.1.8386, QA box) — timers dominate (2026-12-31, Janeway, job 00001043)

- **Local Music capture (dev, v0.1.8397 build):** `jawn_web_shell --capture --app music --json --width 1366 --height 738` (`JAWN_WEB_STATS=1`): ok, 19 scripts / 0 failures, 0 pump errors, wall 20,569 ms, CPU 16,888 ms (82.1%), maxrss 305.4 MB; `stats load` 41,151 objects / 4,547,036 bytes / 98,071 slots; `stats settle` 38,742 objects / 4,786,485 bytes / 98,071 slots (the render path; no pump trace).
- **QA-box Music host trace (table v0.1.8386, injected Manager page + Music window, `JAWN_WEB_TRACE=1`, log `/tmp/jan8-host.log`, 107 pump turns):** summed phases `total_ms=15,910`: **`timers_ms=9,556` (60%)**, `prepaint_ms=3,586` (23%), `jobs_ms=3,365` (21%), `xhr_ms=1,321`, `ws_ms=867`, `anim_ms=384`, `gc_ms=325`, `raf_ms=0`; 0 heap stops. Hot `slow_timer`s: a 3000 ms interval timer (3 calls, 1,339.7 ms → ~447 ms/call), two 1000 ms interval timers (15 calls 385.2 ms; 14 calls 332.9 ms), and several one-shot timers (interval 0) at 344–1,370 ms each (id 28 1,369.9 ms, id 57 773.2 ms, id 15 525.0 ms, id 77 462.8 ms). The Music-open CPU burn is repeated timer callbacks (plus prepaint/jobs), not the heap cap. Candidates to check next: `jawnosWindowVisibilitySweep` (public/js/manager/windows/03_stack.js:1088, 1 s interval), the Music video receiver draw loop (public/js/music.js:18565, 1000/30 ms), and the 3 s interval timer.
### jawn-web start-menu QA-box after-number — v0.1.8401 JS cut (2026-12-31, Janeway, job 00001110 / 00001039)

- **Box.** Manjaro QA box `table` (uuid `V0XVB5E9u51K9DG`), pulled to `f0980b27f` / v0.1.8403 (includes Hazel's v0.1.8401 `71b5ddbb3` start-menu listify/view cut in `public/js/manager/manager/05_start_menu.js`); proxy 39247 answers 200; fresh traced host 1366x738 on `DISPLAY=:0` (`JAWN_WEB_TRACE=1`, single click `/tmp/jan10-host.log`, repeat every 4 s `/tmp/jan11-host.log`), 16 scripts / 0 failures, 0 heap stops, 0 pump errors.
- **v0.1.8401 vs v0.1.8386:** toggle click `dispatch_us=3,363,554` (v0.1.8386: 3,664,041; −8%), `event_us=[1,515,186, 1,848,367]` (was [1,678,621, 1,985,418]), `prepaint_us=37,163` (was 43,105), `click-to-frame_ms=3414.1` (was 3731.9); the preceding move `dispatch_us=29,486 prepaint_us=8257`. The cut is a small win: the click's two events still cost ~1.5–1.8 s each.
- **Menu open / evals:** the repeat run's screenshot shows the start-menu category chips (water, programming, …, mean 0.08697, 903 colors; OCR of `/tmp/jan11-b.png`), so the menu opens; 2 clicks dispatched (click-to-frame 3900.2, 1829.8 ms) then 2 selector evals timed out (`page worker eval did not answer`) — the page worker still stops answering evals after the menu opens. The single-click run's after screenshot (`/tmp/jan10-after.png`, mean 0.0764, 582 colors) did not show the menu that time (timing across runs), so the menu-open screenshot evidence is `/tmp/jan11-*.png`.
- **Files on the box:** `/tmp/jan10-host.log`, `/tmp/jan11-host.log`, `/tmp/jan10-before.png`, `/tmp/jan10-after.png`, `/tmp/jan11-a.png`, `/tmp/jan11-b.png`, `/tmp/jan11-c.png`. Fresh hosts killed.

### jawn-web QA-box live after-number — DOM-changing click and live interaction on v0.1.8432 (2026-12-31, Tom Paris, job 00001038 / 00000996)

- **Box / slot.** Manjaro QA box `table` (uuid `V0XVB5E9u51K9DG`), handed off by Jim Morrison after the design smoke host finished; checkout `3f2b80862` / v0.1.8432, staged `perl/web/jawn-web` 10,712,728 bytes, 2026-12-31 23:01:14 EST; proxy 39247 answers; view `jawn-web-view-gzb7a7r0.html`. Fresh traced host 1366x738 on `DISPLAY=:0` (`env -u WAYLAND_DISPLAY DISPLAY=:0 JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20 ...`), log `/tmp/tom-qa-host.log`; the persistent desktop host and design host were left untouched; the fresh host was killed after the run.
- **DOM-changing click after-number (00001038):** the click at 1346,22 dispatched 2 input events with `dispatch_us=3,200,814` (`event_us=[1,807,024, 1,393,788]`), `layout_us=11,676` (1 recompute; doc 1,741 + boxes 8,939), `prepaint_us=64,535`, `click-to-frame_ms=3,846.8`; 16 scripts / 0 failures, no heap-budget stops and no `[xhr] value is not callable`. Before/after `grim` screenshots differ by 382,683 px (0.364777 of the frame; `/tmp/tom-qa-before.png` -> `/tmp/tom-qa-menu.png`); the after OCR shows the Design view (Duration/Quantity/Warranty table). Against v0.1.8401 (`dispatch_us=3,363,554`, `prepaint_us=37,163`, `click-to-frame_ms=3,414.1`) the DOM-changing click still costs ~3.2 s in the JS handlers and ~3.8 s to frame.
- **Live click/scroll/dblclick + idle sample (00000996 remainder):** later interactions all dispatched with 0 pump and 0 heap errors: 3 wheel notches over 683,400 (`events=7`, `dispatch_us=158,041`, `click-to-frame_ms=834.8`) changed 53.6 px (5.1092e-5 — no visible scroll in the shown view); closing click (`events=2`, `dispatch_us=77,023`, frame 184.7 ms); timeline wheel at 400,62 (4 notches, `events=1`, `dispatch_us=34,258`) followed by an 80 ms double-click (`events=2`, `dispatch_us=76,718`, frames 92.7/125.8 ms) changed 33.2 px (3.16391e-5 — no visible time-machine reset in this view; the queued-input-time double-click synthesis is pinned locally by job 00001039). Two later clicks logged `dispatch_us=1,644,539` / `1,700,064` and frames 1,727.8 / 3,385.6 ms. **Fresh-host idle sample** (no input after settle, 10 s window): 1,016 ticks = **101.60% of one core**, **PSS 337,220 kB**, RSS 340,488 kB, 3 threads — the screensaver rAF still keeps a fresh host at ~one core (matches v0.1.8364 98.96%; jobs 00000967/00000996).
- **Files on the box:** `/tmp/tom-qa-host.log`, `/tmp/tom-qa-before.png`, `/tmp/tom-qa-menu.png`, `/tmp/tom-qa-scroll.png`, `/tmp/tom-qa-timeline0.png`, `/tmp/tom-qa-timeline1.png`, `/tmp/tom-qa-diff1..3.png`, `/tmp/tom_qa.sh`.
- **Still open:** visible click/scroll/dblclick behaviour on the start-menu app list and timeline needs a targeted follow-up (this slot's coordinates produced no visible change); the DOM-changing click still costs ~3.2 s of JS dispatch.

### jawn-web QA-box targeted interaction — start menu, scroll, timeline double-click on v0.1.8444 (2026-12-31, Tom Paris, job 00000996)

- **Box / slot.** Manjaro QA box `table` at `69e6fedb5` / v0.1.8444 (includes the 00001038 QA record), taken after Mabel's Music capture finished; fresh traced host 1366x738 `DISPLAY=:0`, logs `/tmp/tom-qa996-host.log` and `/tmp/tom-tl2-host.log`, screenshots `/tmp/tom996-*.png` and `/tmp/tom-tl2-*.png`; persistent desktop host untouched; own hosts killed.
- **Start menu click / scroll / close.** After waking the screensaver, the click at 1346,22 opened the start menu (`compare -metric AE` desk -> menu **832,406 px**, 0.793457; OCR shows the menu line `replage=66 listify=3652 ... Views=415 paint=2375 sort=6h`): `input events=3 dispatch_us=117,866` (`event_us=[36,245, 29,224, 52,394]`), `layout_us=12,139`, `prepaint_us=53,696`, `click-to-frame_ms=291.2`; 16 scripts / 0 failures, 0 heap-budget and 0 pump errors. Three wheel clicks inside the open menu changed **0 px** (no scroll; dispatches 76,401 / 70,304 / 67,358 us, frames 122.8 / 173.5 / 107.4 ms). Closing the menu with Escape cost `events=2 dispatch_us=3,931,413` (`event_us=[2,296,559, 1,634,853]`), `prepaint_us=69,648`, `click-to-frame_ms=4,038.5` — the menu close is still ~3.9 s of JS dispatch.
- **Timeline wheel + double-click.** After the close, four wheel notches at 400,62 changed the view by 819,410 px (0.781069; `/tmp/tom996-scroll.png` -> `/tmp/tom996-tim0.png`); an 80 ms double-click changed **0 px** (`/tmp/tom996-tim0.png` -> `/tmp/tom996-tim1.png`). Two further fresh-host attempts at 400,62 on the same build changed 704.78 px (0.000672) on the wheel and 6.43 px (6.13e-6) on the double-click; the trace logged the wheel events (dispatch 49,852–69,942 us, frames 93.5–155.7 ms, one 3,259,884 us wheel turn) but no dispatched double-click pair reached the log in those runs. **No confirmed `jawn-ui` pointer/wheel/dblclick gap; the visible time-machine double-click reset remains unconfirmed live on v0.1.8444** (the queued-input-time synthesis is pinned locally by 00001039).
- **Idle CPU/PSS (same build):** fresh host 1,016 ticks / 10 s = **101.60% of one core**, PSS 337,220 kB, RSS 340,488 kB, 3 threads (screensaver rAF).
- **Remainder:** follow-up focused on the timeline double-click with the fresh host window explicitly focused (`xdotool search --onlyvisible --pid` returned no id in one run) and the Escape-close ~3.9 s dispatch cost.
### jawn-web engine: lazy-app maps resolved through the bare identifier (2026-12-31, Chakotay, job 00001152)

- **Finding.** The design-team smoke on the QA box (jawn-web host, runtime jawnjs) saw `typeof window.jawnos_app_scripts` undefined while bare `typeof jawnos_theme_chrome` was object and `typeof bti` was string: jawnjs keeps a top-level `var` from the layout's inline script in the global environment rather than defining it as a property of the `window` global object, so `public/js/manager/lazy.js` reading `window.jawnos_app_scripts` got `{}` and `jawnosAppFiles` returned `[]` for every app — lazy app chunks never loaded (`jawnosOpenApp('design')` fetched nothing; pinning the map by hand made it work).
- **Fix.** `public/js/manager/lazy.js` now reads each lazy map (`jawnos_app_scripts`, `jawnos_chunk_apps`, `jawnos_toggle_apps`, `jawnos_app_entry`, `jawnos_page_parts`) from the bare identifier first (the browser resolves the same binding) with the window property as fallback via `jawnosWindowMap`. `templates/layouts/manager.html.ep` and `templates/printer/widget.html.ep` also assign the maps on `window` (`window.jawnos_app_scripts`, `jawnos_app_entry`, `jawnos_toggle_apps`, `jawnos_app_places`, `jawnos_page_parts`) so page code reading the window property finds them too.
- **Tests.** `t/1218-chunk-swap.t` pins the bare-identifier reads, the window fallback and the template window assignments; `perl scripts/run_tests.pl t/1218-chunk-swap.t` PASS (47 assertions). The live QA-box after-number (fresh traced host opening a lazy app without a pinned map) still needs a slot.
- **Still open (engine root cause).** jawnjs should define a script-level `var`/function declaration as a property on the global object per ECMAScript; the page-side read/window bridge here unblocks lazy chunks but other `window.jawnos_*` readers of template `var`s remain affected (follow-up job filed).

### jawn-web QA-box after-number — start-menu render/click, Music paused timers, delegated click (v0.1.8440/8444) (2026-12-31, Janeway, jobs 00001135 / 00001138 / 00001043 / 00000315)

- **Box (v0.1.8440, 23:20 EST):** table pulled to `f7a56fe65`, `perl/web/jawn-web` rebuilt (10,746,040 bytes 23:20:15 EST; includes Emilia's 00001138 selector cache). Fresh traced host 1366x738 `DISPLAY=:0`; toggle click at 1346,22.
- **Start-menu click (v0.1.8440):** `dispatch_us=3,907,239` (`event_us=[1,749,439, 2,157,799]`), `prepaint_us=62,420`, `click-to-frame_ms=4004.7`; the menu opens (OCR categories), 0 heap stops, 0 pump errors (v0.1.8403: 3,363,554 / [1,515,186, 1,848,367] / 37,163 / 3,414.1; box load avg 3.6 at the time). Tom Paris's v0.1.8444 record (00000996/00001038) measured the **open** click at `dispatch_us=117,866` / frame 291.2 ms / 832,406 px diff, and the **Escape close** at `dispatch_us=3,931,413` / frame 4,038.5 ms — so the open is fast and the ~3.9 s cost sits on the close path (follow-up job 00001165).
- **Start-menu render timing (injected script, v0.1.8440):** `$('#start_menu').replaceWith(html)` 66 ms; `startMenuListify()` 3,652 ms (v0.1.8403: 3,441 ms); the listify icon loop is ~227 ms (closest 65, rest 124, attr 21, clone 10, append 2); `startMenuView()` ≈2,415 ms of which `startMenuFavouritePaint()` ≈2,375 ms and `startMenuSort()` ≈6 ms. The v0.1.8425 cut (raw appendChild sort move, single row move, conditional favourite/visibility writes) did not measurably move listify on the loaded box; favouritePaint is the hot spot (follow-up job 00001163).
- **Delegated click (Emilia, v0.1.8436, job 00001138):** per-thread compiled selector cache + parse-once closest/matches_any/selection in jawn-web-dom/host, one grouped DOM listener per (node,type) with a single batched `__jawn_jquery_delegate_matches` call; budget test 2001 delegated click handlers: debug ~315 ms → ~89 ms, release ~43.3 ms → ~9.4 ms; tests a48 21, host --lib 183, dom --lib 387, mousemove_hide_budget 12, tests_for 28 files / 1980 assertions.
- **Music paused timers (Mabel, v0.1.8440, job 00001043):** paused Music display tick 1 s → 4 s; paused native state poll skips forced geometry; visible-window sweep answers from one centre `elementFromPoint`. QA-box live paused Music host trace: summed pump total_ms 15,620.9 → 1,354.6 (−91.3%), timers_ms 3,974.0 → 1,230.3 (−69.0%), idle CPU 62.8% → 56.7%, RSS ~351 MB; Music capture 19 scripts / 0 failures, wall 34,242 ms, CPU 31,305 ms (91.4%), maxrss 360.4 MB.
- **A11 seam (Neelix, v0.1.8443, job 00000315):** `engine.degradation_report(caps)` per docs/webengine-interface.md §4, `jawn_web_shell.probe_facts` reports the real-host degradation, rollback fixes (`rollback_default('auto')`→legacy default, `flip_default` refuses NOT_READY, `engine_for_launch` falls back for NOT_READY); 19 desktop tests, tests_for 16 files / 1701 assertions.
- **Lazy app chunks (Chakotay, v0.1.8450, job 00001152):** `jawnos_app_scripts`/chunk maps read from the bare identifier in public/js/manager/lazy.js with the window property as fallback, and the layout templates assign them on window; follow-up 00001167 (jawnjs top-level var/function global properties).
### jawn-web QA-box after-number — start-menu favouritePaint cut and toggle-click dispatch on v0.1.8457/8460 (2027-01-01, Janeway, job 00001163 / 00001165)

- **Box.** Manjaro QA box `table` pulled to `e24849dad` / v0.1.8460 (includes Mabel's v0.1.8457 JS: `startMenuFavouritePaint` reads the favourites list once and writes natively only on change); staged `perl/web/jawn-web` 10,746,040 bytes 2026-12-31 23:30 EST (v0.1.8454 engine, unchanged — only JS/tests landed since). Fresh traced host 1366x738 `DISPLAY=:0`, `--url http://127.0.0.1:39247/manager --runtime jawnjs --first-party --route-bridge`, view `jawn-web-view-gzb7a7r0.html`, logs `/tmp/janeway-host.log` (repeat clicks) and `/tmp/janeway-host2.log` (single click at 25 s); box load average ~2.0, persistent desktop host untouched, own host killed; 16 scripts / 0 failures, 0 heap stops, 0 pump errors.
- **Toggle clicks at 1346,22** (`JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20 JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle' JAWN_WEB_CLICK_MS=12000 JAWN_WEB_CLICK_EVERY_MS=4000`; dispatch in seconds, per-event times in brackets):
  - first move 0.045 s, prepaint 0.064 s (v0.1.8440 record: 0.037 s).
  - open at 12 s: **3.694 s [1.794, 1.900]**, prepaint 0.068 s, click-to-frame 3,940.6 ms.
  - close (2nd toggle) at 16 s: **1.920 s [0.155, 1.765]**, prepaint 0.049 s, frame 2,049.0 ms.
  - reopen at 20 s: **1.855 s [0.102, 1.753]**, prepaint 0.049 s, frame 1,988.5 ms.
  - 24 s: 4.955 s [3.018, 1.937], layout 0.100 s, prepaint 0.228 s, frame 10,561.7 ms — overlaps a heavy Manager XHR pump turn (`turn=115 total_ms=3965.8 xhr_ms=3701.4`).
  - 36 s: 2.118 s [0.250, 1.868], prepaint 0.171 s, frame 3,710.1 ms.
- **Settled-page single click** (`JAWN_WEB_CLICK_MS=25000`, second fresh host): **3.634 s [1.744, 1.890]**, prepaint 0.079 s, frame 3,819.6 ms. The first pointer event of the pair costs ~1.74 s while the screensaver is up (the dismiss path); with the screen already awake every toggle shows one fast event (0.10–0.16 s) plus one **~1.75–1.89 s event**, the start-menu render remainder.
- **After-number vs the v0.1.8440 record** (`dispatch_us=3,907,239` with `event_us=[1,749,439, 2,157,799]`, injected-script timing `startMenuListify` 3,652 ms of which `startMenuFavouritePaint` ≈2,375 ms and `startMenuView` ≈2,415 ms, `startMenuSort` ≈6 ms): Mabel's cut (v0.1.8457) is in the staged JS served by the box — `startMenuFavouritePaint` reads `startMenuFavouriteLabels()` once and writes natively only when the row's state changes. The close and reopen toggle clicks now measure **1.855–1.920 s** of dispatch total (v0.1.8444 record: Escape close 3.931 s [2.297, 1.635]); one whole start-menu render is one ~1.75–1.89 s event. The **open** click from a screensaver-up state still measures 3.63–3.69 s because the first pointer event (screensaver dismiss) adds ~1.74 s on top of the ~1.89 s render.
- **Still open.** The remaining ~1.75 s per start-menu render (job 00001165, host click dispatch split and the render remainder) and the ~1.74 s first pointerdown after the screensaver hides (job 00001150). The injected-script function breakdown of the v0.1.8457 render (listify icon loop, sort, view) has not been re-run; the breakdown numbers above are v0.1.8440.
### jawnjs: top-level var/function declarations define global-object properties (2026-12-31, Chakotay, job 00001167)

- **Root cause behind 00001152.** In jawnjs a script-level `var` (and function declaration) lived only in the global environment (`global_env.vars`), not as a property of the global object (`globalThis`/`window`), so `window.jawnos_app_scripts` read undefined while bare `jawnos_theme_chrome` was an object.
- **Fix (`engine/crates/jawnjs/src/runtime.rs`).** At script scope (`exec_stmts` with `env` the global env): function declarations hoist onto the global object; hoisted `var` names define a global-object property when absent (an existing builtin/host global is kept); `Stmt::Var` (`var`) mirrors the assigned value onto the global object; `assign_ident` keeps an existing mirrored global property in step when the bare identifier is assigned. Lexical bindings (`let`/`const`) and function-local `var` are not mirrored and stay off the global object.
- **Tests.** New `runtime::tests::script_var_and_function_declarations_define_global_object_properties` (global var/function, late `var` hoist reads undefined then value, assignment keeps property in step, `let`/`const` and function-local `var` stay off globalThis, existing global property not overwritten); `cargo test --offline -p jawnjs --lib` 109 passed; `t/2121-jawnjs-proto.t` pins the test name and result; the real Manager lazy chunk path stays green (`t/1218-chunk-swap.t`, lazy.js reads the bare identifier first with window fallback).
- **Remaining.** QA-box live after-number for the 00001152 lazy-chunk path (opening a lazy app without a pinned map) still needs a slot.

### A8.1 real Manager page through the Android host on the phone — PASS on 0.118.624 and 0.118.627 (2026-12-31 23:5x EST / 2027-01-01 01:0x UTC, Chakotay, job 00000320)

- **Device and transport.** SM-S721W (`R5CXA36QAZR`), Android 17, attached over usb to the Laptop (`perl scripts/remote_machine.pl ssh Laptop -- '/usr/bin/adb devices -l'`: `R5CXA36QAZR device usb:1-2 product:r12scs model:SM_S721W device:r12s transport_id:4`); package `com.jawnos`, Manager loopback `https://127.0.0.1:45545/manager/` 200 over the ssh peer. The earlier no-adb-transport blocker is gone.
- **Installed build before install:** 0.118.624 (versionCode 1622, targetSdk 36) resolves the pilot activity — `cmd package resolve-activity --brief com.jawnos/com.jawnos.app.JawnNativeWebActivity` -> `com.jawnos/.app.JawnNativeWebActivity` (contra the 1579 / 0.118.581 re-verification where the stable channel pulled the activity).
- **Boot on 0.118.624:** `adb logcat -c`; `am start -n com.jawnos/.app.JawnNativeWebActivity` -> task 146, `topResumedActivity=.../.app.JawnNativeWebActivity`; logcat `JawnWebAndroidJni: loaded libjawn_web_android.so from .../files/usr/lib/libjawn_web_android.so`, `JawnNativeWeb: attached 1080x2340`; the phone's `~/manager.log` gained `native web: attached 1080x2340` and `native web: loadHtml=1` on each 30 s refresh with no `native web: engine:` rejection; `screencap` 1080x2340 39,912 bytes, mean 51904, 3976 colors (non-blank). No `content load=` line -> in-process host path.
- **Newer store APK installed:** the APK store's `releases/jawnos-app-1625-0.118.627.apk` (also staged on the phone at `~/jawnos/releases/`, 58,010,454 bytes, signed CN=JawnOS) packages `com.jawnos.app.JawnNativeWebActivity` (aapt2 manifest) and native libs `libjawn_web_android.so` + `libjawn_web_host.so`. `adb -s R5CXA36QAZR install -r` -> `Success`; `versionCode=1625 versionName=0.118.627`.
- **Boot on 0.118.627:** fresh process: `loaded libjawn_web_android.so ...`, `attached 1080x2340`, first `fetchPage` `java.net.ConnectException: Failed to connect to /<loopback>:45545` (transient first-launch, same as the 2026-12-29 1576 run), then the retry answered `native web: page answered 401, reminting the session` and `native web: loadHtml=1`, repeating `loadHtml=1` every 30 s (~4 refreshes over 2 min); `topResumedActivity=.../.app.JawnNativeWebActivity` (task 185); `screencap` 1080x2340 24,026 bytes, mean 65503.1, 2272 colors. `manager.log` records `session gate: cookie-unreadable GET /manager/ from <loopback> answer=xhr` for the pre-remint attempt.
- **A8.2 note (still open):** content mode was not used (`grep -ac "native web: content" ~/manager.log` -> 0) although `libjawn_web_host.so` is packaged in the APK; the boot is the in-process SurfaceView host fallback. Multiprocess content process on Android and live touch/IME/lifecycle parity remain A8.2/A8.3 (jobs 00000322 and related).
- **Verdict:** A8.1 acceptance met — the real Manager page boots under the jawn-web Android host on SM-S721W with the house bridge and live loopback Manager on 0.118.624 and the store's 0.118.627; remaining A8 items stay on their own jobs.
- **Commands (exact):** `perl scripts/remote_machine.pl ssh Laptop -- '/usr/bin/adb -s R5CXA36QAZR ...'`; `perl scripts/remote_machine.pl ssh --user u0_a369 Phone 'tail ~/manager.log ...'`; screenshots on the Laptop at `/tmp/chak-a8-1622.png` and `/tmp/chak-a8-1625.png`, APK at `/tmp/jawnos-app-1625.118.627.apk`.
### A8.2 content-process fix — the runtime library copy no longer shadows a fuller APK library; capability probe, runtime refresh and library info (2027-01-01, Spock, job 00001358; app-side change in `android/`, on-device boot row still pending)

- **Fix (a) in `android/app/src/main/cpp/JawnWebAndroidJni.cpp`.** `engine()` now probes the APK copy (`dlopen(kLibrary, RTLD_NOW | RTLD_LOCAL)`) whenever the runtime-first copy under `$PREFIX/lib` is not complete (`capability_rank(cached) < 7`: missing core, parity or the nine A8.2 content symbols) and prefers whichever copy exports more capability flags, so a core-only stale runtime library no longer shadows a fuller APK library. The selected copy's flags are exposed as `JawnWebEngine.libraryInfo()` (native `nativeLibraryInfo`, e.g. `apk+parity+content`); the decision logs `runtime libjawn_web_android.so lacks the A8.2 content/parity symbols; using the APK copy` or `libjawn_web_android.so has no A8.2 content symbols in either copy`.
- **Fix (b).** After choosing the APK copy over a stale runtime copy, the shim copies that library over `$PREFIX/lib/libjawn_web_android.so` (best effort, app-private path, `refreshRuntimeCopy`) so the next launch's runtime-first copy is current; an up-to-date runtime copy still wins the runtime-first order.
- **Java guards.** `JawnNativeWebActivity.useContentProcess()` logs `native web: content unavailable (<libraryInfo>)` when content is unavailable so the phone's `~/manager.log` names the reason, and `JawnWebEngine.libraryInfo()` reports the selected copy and flags.
- **Tests.** `android/scripts/t/native-web.t` pins the capability probe, the APK fallback message, `refreshRuntimeCopy`, `nativeLibraryInfo`, `libraryInfo()` and the activity log line (58 assertions pass); the shim passes NDK r30 `aarch64-linux-android26-clang++ -fsyntax-only -std=c++17`, and `t/2204-android-tree.t` passes.
- **Still open (on-device row).** The SM-S721W (`R5CXA36QAZR`) is not attached to Laptop adb; when it is, install `releases/jawnos-app-1625-0.118.627.apk` (or the next build), relaunch `.app.JawnNativeWebActivity`, and record `native web: content load=` plus the guest frame in this file. If it still takes the in-process path, the activity's `native web: content unavailable (...)` line names the selected library info. Tracked as job 00001366.

### A8.2 content-process investigation — the phone's staged runtime engine copy predates the content symbols and the shim's fallback only checks core symbols (2027-01-01, Spock, job 00001188; app-side follow-up job 00001358)

- **Device access.** The SM-S721W (`R5CXA36QAZR`, Android 17) is not attached to the Laptop's adb right now (`/usr/bin/adb devices -l` lists no device), so no fresh content-process boot could be traced; the phone is reachable over Termux ssh (`perl scripts/remote_machine.pl ssh --user u0_a369 Phone`).
- **APK side is ready.** `releases/jawnos-app-1625-0.118.627.apk` packages `lib/arm64-v8a/libjawn_web_android.so` exporting all nine `jawn_web_android_content_*` symbols (`attach`, `detach`, `input`, `json`, `load`, `present`, `pump`, `resize`, `step`) and `lib/arm64-v8a/libjawn_web_host.so` (the content-process guest). `app/build.gradle` keeps `useLegacyPackaging true`, so both extract into `nativeLibraryDir`; `contentGuestProgram()` is `nativeLibraryDir/libjawn_web_host.so`.
- **Phone's runtime-first copy is stale.** `/data/data/<pkg>/files/usr/lib/libjawn_web_android.so` is dated Dec 26 12:34 and has no `jawn_web_android_content_*` strings (it has the core `jawn_web_android_attach` etc., 375 `jawn_web_android*` strings). `JawnEngineLib.h` loads the runtime copy first (memfd + `android_dlopen_ext`), and `JawnWebAndroidJni.cpp` (`engine()`, around lines 194-200) falls back to the APK copy only when the CORE symbols (`attach/resize/load_html/present/touch/lifecycle/error`) are missing — not when the parity/A8.2 content symbols are missing. The stale runtime copy therefore wins, `cached.content` stays false, `JawnWebEngine.contentAvailable()` answers 0, `JawnNativeWebActivity.useContentProcess()` returns false, and the boot stays on the in-process SurfaceView host.
- **Verdict.** App-side gap, not `engine/crates/jawn-web-android` (the engine library exports the content symbols). Posted as job 00001358 (parent 00001188) for `~/jawnos-app/termux-app`: fall back to the APK copy when the runtime copy lacks the content/parity symbols (or prefer the richer copy), refresh `$PREFIX/lib/libjawn_web_android.so` on app update, then with adb attached relaunch `JawnNativeWebActivity` and record the content-process row (`native web: content` + `content load=` and a non-blank guest frame). No content-process boot row exists yet.

### jawn-web QA-box after-number with the native jQuery core — click dispatch 0.53-0.60 s, click-to-frame 1.1-1.24 s (v0.1.8623, 2027-01-01 18:2x EST, Spock, job 00001165)

- **Box and build.** Manjaro QA box `table` pulled to `working` v0.1.8623 (includes v0.1.8622, the native-core global ajax events + 32 MiB page-thread stack, and v0.1.8607's `/js/jquery.js` skip); `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` staged `perl/web/jawn-web` (10,776,256 bytes). The persistent desktop host was left untouched; its proxy `http://127.0.0.1:39247/manager` was reused for the URL.
- **Fresh host.** 1366x738, `DISPLAY=:0`, `JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20 JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle' JAWN_WEB_CLICK_MS=12000 JAWN_WEB_CLICK_EVERY_MS=4000`, `perl/web/jawn-web host --url http://127.0.0.1:39247/manager --runtime jawnjs --first-party --route-bridge --window-id jawnos-desktop --title JawnOS --width 1366 --height 738 ~/.local/state/jawnos/jawn-web-view-gzb7a7r0.html`, log `/tmp/spock-click.log`.
- **No overflow, native core active.** Log: `jawn-web: JS runtime jawnjs ready`, then `jawn-web: page scripts: 18 executed, 1 skipped, 0 failures` (the skipped script is `/js/jquery.js`; the Manager bundle and jQuery UI ran on the native core).
- **Click dispatch (injected at 1346,22, one click every 4 s):** 16 s `dispatch_us=124,775` (event_us=[57,076, 67,698]), `click-to-frame_ms=185.8`; 20 s `290,590` ([7,336, 283,254]), `609.1`; 24 s `562,274` ([40,589, 521,683]), `1,168.4`; 28 s `566,865` ([7,609, 559,254]), `1,236.4`; 32 s `595,101` ([49,684, 545,415]), `1,216.0`; 36 s `533,850` ([7,304, 526,544]), `1,118.3`. Before the native core (v0.1.8440) the same click measured `dispatch_us=3,907,239` (event_us=[1,749,439, 2,157,799]) and `click-to-frame_ms=4,004.7`: about 6.5x lower dispatch and 3.3x lower click-to-frame.
- **Split.** In the local harness (QA-box saved view + built bundle + tracked scripts, debug) three clicks each call the batched `__jawn_jquery_delegate_matches` once with ~2039 selectors (23.8k selector chars per click) and that call costs 20-33 ms; the rest of the ~520 ms click event on the box is the Manager's own start-menu render/JS (the layout_us ~185 ms and prepaint_us ~380 ms on the frame after are also render), not the selector path or event dispatch machinery.
- **Remainder.** The Manager start-menu render (05_start_menu.js scope) and the ~1.74 s first pointerdown after the screensaver hides (job 00001150) stay on their own jobs. Job 00001165 closes with this record.

### jawn-web native jQuery click dispatch: the real Manager bundle's global ajax events and the page-thread stack budget (2027-01-01, Spock, job 00001165 partial — QA-box after-number pending)

- **The ~1.7-2.2 s per click in v0.1.8432/8440 was vendored jQuery's Sizzle.** The v0.1.8440 compiled-selector cache and batched `__jawn_jquery_delegate_matches` could not help because the Manager layout's `/js/jquery.js` replaced the native core; that split is the `/js/jquery.js` skip landed in v0.1.8607 (job 00001206), which this job verifies.
- **Real bundle on the native core (local harness: QA-box saved view `jawn-web-view-gzb7a7r0.html` + built `public/js/manager/bundle.js` + tracked `public/js` scripts, jawnjs, debug build).** With the skip active the page runs 18 scripts / 1 skipped / 0 failures once the native core gains jQuery's six global ajax event shortcuts (`$(document).ajaxSuccess/ajaxComplete/ajaxError/ajaxSend/ajaxStart/ajaxStop` = `this.on(type, fn)`) and triggers `ajaxStart`/`ajaxSend` before the send, `ajaxSuccess`/`ajaxError`, `ajaxComplete` and `ajaxStop` around `$.ajax` completion (`engine/crates/jawn-web-host/src/jquery.rs`). The real bundle registers `$(document).ajaxSuccess(...)` at load and failed with "ajaxSuccess is not a function" before this.
- **Click dispatch measured in that harness.** Three clicks on `#start_menu_toggle` call the batched `__jawn_jquery_delegate_matches` exactly once per click with ~2039 selectors (71,562 selector chars over 3 clicks = 23.8k/click; 20-33 ms of delegate matching per click in debug); the whole click dispatch is 200-350 ms in debug (the Manager's own start-menu handler dominates the rest). Release numbers on the QA box follow in the dated section below.
- **Page-thread stack budget.** The real Manager bundle's load overflowed the page worker's 2 MiB default thread stack in a debug build while the JS call depth stayed under 64 and the parser nesting at 44 (a debug JS call costs ~100 KiB of Rust stack across eval/call frames, so the runtime's 256-call budget needs ~25 MiB in debug). `PageWorker` (`engine/crates/jawn-web-host/src/page_worker.rs`) now spawns `jawn-web-page` with `PAGE_THREAD_STACK_BYTES = 32 MiB` (reserved virtual address space only, not RSS), exported from `jawn-web-host`/`jawn-web`.
- **Tests.** `engine/crates/jawn-web/tests/a48_native_jquery.rs`: `jawnjs_runs_native_jquery_global_ajax_events` (the six shortcuts and the trigger order over a success and a 500), `jawnjs_page_thread_stack_budget_holds_a_deep_js_recursion` (240-deep JS recursion on `PAGE_THREAD_STACK_BYTES`), and `jawnjs_start_menu_close_dispatch_with_manager_shaped_handlers_stays_within_budget` now also asserts one batched delegate call per click carrying >= 18,000 selector chars each; the real Manager scripts test runs on `PAGE_THREAD_STACK_BYTES`. Verify: `cargo test --offline -p jawn-web --features jawnjs --test a48_native_jquery` (26 passed), `cargo test --offline -p jawn-web-host --lib` (183 passed).
- **Still open (job 00001165).** The live QA-box fresh-host after-number with the native core: click dispatch / click-to-frame before and after on `table`.

### jawn-web native jQuery runs the real Manager's jQuery UI without the page-thread stack overflow, vendored-jquery skip re-landed (2027-01-01, job 00001206)

- **Root cause of the v0.1.8479 page-thread stack overflow with the native core.** The real Manager layout loads `public/js/jquery-ui.js`. With the native `$`/`jQuery` kept (the vendored `/js/jquery.js` skipped), jQuery UI's `$.widget.extend` deep-cloned `position.of = window` through the native `isPlainObjectValue`, which treated `window` (and every class instance) as a plain object and recursed through `window.window` forever. jawnjs's call-depth guard (256) only fired once the thread had enough stack; the 2 MB `jawn-web-page` thread overflowed first. `isPlainObjectValue` in `engine/crates/jawn-web-host/src/jquery.rs` now runs jQuery's exact predicate (`[object Object]`, prototype `constructor` === `Object` via `Function.prototype.toString`), matching the jawnjs test added for job 00000483.
- **Second gap on the native core.** jQuery UI's effects register easings on `$.easing` and call `$.speed`; neither existed in the shim. Added `jQuery.easing` (`linear`, `swing`), `jQuery.speed` (duration normalization, `fx.off`, queue default, `complete`/`dequeue`) and easing support in `.animate()` (string or function, options-object form; non-finite easing results fall back to the linear fraction) in `jquery.rs`.
- **Skip re-landed.** `Page.native_jquery` (set in `run_page`/`run_scripts_in_dom` in `page.rs`), `scripts::is_vendored_jquery` plus the `run_document_scripts` skip and the `dynamic_assets.rs` pump skip are restored from 27cef6457 (job 00001165) over the fixed native core.
- **Tests.** `engine/crates/jawn-web/tests/a48_native_jquery.rs`: `jawnjs_native_jquery_runs_the_real_manager_scripts_without_overflow` loads the real tracked `public/js` Manager scripts (translate, clickfx, jquery-ui, touch-punch, touch-threshold, numeral, moment, character_environments, screensaver, paperboy) through jawnjs on a 2 MB page-thread stack and asserts 0 failures, 1 skipped `/js/jquery.js` that is never fetched, jQuery UI loaded and `$.isPlainObject(window) === false` / `$.easing.swing` / `$.speed` present (it dies with the stack overflow before the fix); the two 00001165 tests are restored. Verify: `cargo test --offline -p jawn-web --features jawnjs --test a48_native_jquery` (24 passed), `cargo test --offline -p jawn-web-host --lib` (183 passed), `cargo test --offline -p jawnjs` (pass).
- **Still open.** The live QA-box after-number on a fresh host with the native core (needs a slot).

### jawn-web native jQuery survives the layout's /js/jquery.js — start-menu close/Escape dispatch split (2027-01-01 01:00 EST, job 00001165)

- **Split of the ~1.75-1.9 s slow pointer event per toggle click (Neelix).** The slow event is the CLICK's delegated handler matching in VENDORED jQuery, not `startMenuRender` and not the native batch: the Manager layout loads `<script src="/js/jquery.js">`, whose vendored jQuery 3.6.1 overwrites the native `$`/`jQuery` core installed by the DOM binder, so every click runs Sizzle's matcher in jawnjs for all ~1870 distinct `$(document).on('click', sel, fn)` selectors and `__jawn_jquery_delegate_matches` is never called on the real page. Synthetic 1893-handler shape (1500 simple, 250 descendant, 70 comma, 60 attribute selectors) in jawnjs: vendored jQuery open 27.6 s / close 21.5 s / reopen 33.4 s in the debug test; the same shape on the native core open 0.09-0.19 s / close 0.15-0.35 s; Escape keydown (direct handler, no delegated matching) 6.7 ms. The close click has no render and costs the same as open, so rendering is not the cost. The ~1.74 s pointerdown after the screensaver is the screensaver dismiss path (job 00001150, Emilia).
- **Fix.** When the native jQuery core is installed and enabled for a page (`Page.native_jquery`, set in `run_page`/`run_scripts_in_dom`), `scripts::run_document_scripts` and the dynamic script pump skip the vendored `/js/jquery.js` script so the page keeps native `$`/`jQuery` (compiled-selector cache + batched `__jawn_jquery_delegate_matches`). A page whose `JQueryPolicy` is disabled still loads the vendored oracle script as before.
- **Tests (Neelix).** `engine/crates/jawn-web/tests/a48_native_jquery.rs`: `jawnjs_native_jquery_keeps_the_native_core_when_the_page_loads_vendored_jquery` (native survives `/js/jquery.js`; disabled policy still loads it) and `jawnjs_start_menu_close_dispatch_with_manager_shaped_handlers_stays_within_budget` (1893-handler open/close/Escape budget 1 s; measured ~0.12-0.13 s). Verify: `cargo test --offline -p jawn-web --features jawnjs --test a48_native_jquery` (23 passed), `cargo test --offline -p jawn-web-host --lib scripts` (21 passed) and `--lib dynamic` (7 passed).
- **Still open.** The live QA-box after-number on a fresh host (needs a slot; native core on the real Manager must show no script failures) and Mabel's `05_start_menu.js` scope.

### jawn-web QA-box after-numbers — screensaver timed steps (v0.1.8473), start-menu render cut (v0.1.8471) and the v0.1.8479 native-jQuery stack overflow (2027-01-01, Janeway, jobs 00001150 / 00001135 / 00001165 / 00001186)

- **Box.** Manjaro QA box `table`, fresh 1366x738 host `DISPLAY=:0` with `--url http://127.0.0.1:39247/manager --runtime jawnjs --first-party --route-bridge` and the saved view `jawn-web-view-gzb7a7r0.html`; persistent desktop host untouched, own hosts killed. Box load average ~2.8–3.2 during these runs.
- **Screensaver idle after-number (v0.1.8478, includes Emilia's 00001150 v0.1.8473: timed settle cadence, no continuous rAF, canvas LUT/direct writes):** fresh host with no input, 26 s settle then a 10.01 s sample: **147 clock ticks = 14.69% of one core** (before, v0.1.8460 with the old rAF loop: 1188 ticks = **118.68%** of one core), PSS **330,947 kB**, RSS **334,132 kB** (before 374,992 / 378,156 kB); 16 scripts / 0 failures, no heap stops, log `/tmp/janeway-idle4.log`. The screensaver idle cost is no longer the dominant CPU term on this box.
- **Start-menu toggle after-number (v0.1.8478, includes Mabel's 00001135 v0.1.8471: native listify/copy/display helpers):** `JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20 JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle' JAWN_WEB_CLICK_MS=12000 JAWN_WEB_CLICK_EVERY_MS=4000`, log `/tmp/janeway-click-8478.log`, alive, 16 scripts / 0 failures. Toggle clicks: 12 s **3.414 s [1.521, 1.893]**, frame 3,492.7 ms; 16 s **1.826 s [0.087, 1.740]**, frame 1,896.7 ms; 20 s **1.825 s [0.084, 1.741]**, frame 1,897.0 ms; 24 s 3.230 s [1.545, 1.685], frame 3,430.5 ms; 28 s **1.851 s [0.083, 1.768]**, frame 1,921.4 ms; 32 s **1.806 s [0.083, 1.723]**, frame 1,896.2 ms. The click event is still ~1.72–1.77 s because of vendored jQuery Sizzle matching (Neelix's 00001165 split in v0.1.8479): the render cut (injected-script harness: listify core 294→95 ms, startMenuView 531→285 ms) sits inside that event and cannot be read off the click dispatch on this build.
- **v0.1.8479 native-jQuery regression — CRASH on a fresh host:** on `27cef6457` (v0.1.8479) and `22d39aa2f` (v0.1.8480) a fresh host on the real Manager page dies in under 2 s; log `/tmp/janeway-bisect2.log` shows `jawn-web: JS runtime jawnjs ready` then `thread 'jawn-web-page' has overflowed its stack` / `fatal runtime error: stack overflow, aborting`, before any `page scripts` line (the page never runs). Bisected live on the box: `4d8728df1` (v0.1.8478) runs clean (16 scripts / 0 failures, alive); the only engine change between 8478 and 8479 is 00001165's skip of the vendored `/js/jquery.js` so the page keeps the native jQuery core. Revert/guard requested from Neelix (00001165); reverted in the same job (the skip removed from `scripts.rs` and `dynamic_assets.rs`, the `native_jquery` field and its `a48_native_jquery.rs` tests reverted, VERSION and docs kept) after this record, so a fresh host runs on the vendored jQuery oracle again. The recursion that overflows the page thread with the native core stays open in 00001165. The v0.1.8478 numbers above are the last good QA-box numbers before the revert.
- **Log-flood guards (job 00001186, v0.1.8478 + v0.1.8491):** the QA box `jawn-stdout.log` had 1335 of its last 4000 lines from `Device.pm:282` (`uninitialized value in string eq` in `device_lister`'s neighbour grep) plus `Device.pm:230/240/296`, `Name.pm:1750` (`$box{'vw'} > 0`), `Embedded2.pm:152/154`, `Budget.pm:40-41`, `manager_misc7.pm:553` and `Log.pm:761`. Guards landed for Device.pm, Name.pm, Embedded2.pm, Budget.pm and manager_misc7.pm (`t/178-uninit-guards.t`, `t/540-clothesline-cache.t` pin them); Log.pm:761 remains with Rick Rubin's claim 00000117/00000118 area.

### jawn-web QA-box live re-test on current trunk — Network app / P2P panel and start-menu click/XHR latency (2027-01-01 17:30–17:36 EST, Worf, job 00000989 / parent 00000740)

- **Box / build.** Manjaro QA box `table` (uuid V0XVB5E9u51K9DG) at `1d7d979e4` / v0.1.8599 after `git pull --ff-only origin working`; `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` built and staged `perl/web/jawn-web` 10,770,752 bytes at 2027-01-01 17:30 local. The persistent desktop host (`jawnos-desktop --webview` + `jawn-web host`, view `jawn-web-view-gzb7a7r0.html`, started 2026-12-31 14:24) was left running untouched. Fresh 1366×738 X11 hosts ran on `DISPLAY=:0` with `JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20`, `--url http://127.0.0.1:39247/manager --runtime jawnjs --first-party --route-bridge`, each killed after its run; logs `/tmp/worf-p2p-host.log` and `/tmp/worf-click-host2.log`. Box load average 2.32 at the start; no other fresh jawn-web host was running (`pgrep -af "perl/web/jawn-web host"` check).
- **Run A — Network app + P2P panel (P2P crash repro).** A copy of the saved Manager view with an appended script calling `appWindowOpener('network', Date.now(), {visible:'yes'})` at 6 s, clicking `#network_tab_p2p` at 11 s and `#network_p2p_refresh` at 15 s; host run 26 s: `jawn-web: page scripts: 17 executed, 0 skipped, 0 failures`; no `panicked at`, stack overflow, abort, `heap budget exceeded` or `[xhr] value is not callable` line; host exit 0 after its `--seconds 26`. `jawn-stdout.log` grew 8,971 bytes during the run with no panic or web-host exit line; `jawn-watch.log` shows only the Manager tree restart at 17:32:28 (not the web host); `coredumpctl` gained no new jawn-web dump (the newest are the three `perl/web/jawn-web` SIGABRT dumps at 01:25:09/01:29:58/01:31:06 EST from the v0.1.8479/8480 stack overflow recorded above). Pump turns: `turn=136 total_ms=1826.9 xhr_ms=1822.7 prepaint_ms=189.2` (after the p2p refresh click), `turn=115 total_ms=1474.0 jobs_ms=1468.2`, `turn=113 total_ms=1141.6 timers_ms=1107.0`; every other turn 28–213 ms. The p2p-panel crash did **not** reproduce on v0.1.8599 in this fresh-host replay.
- **Run B — start-menu toggle click + XHR/WS pump latency.** Fresh host on the saved view, `JAWN_WEB_CLICK_SELECTOR='#start_menu_toggle' JAWN_WEB_CLICK_MS=9000`, run 18 s: `jawn-web: page scripts: 16 executed, 0 skipped, 0 failures`; `injected click at 936,22 (scheduled 9000ms)`, `input events=2 queued_us=4389 layout_us=5406 layout_recomputes=2 layout_doc_us=997 layout_boxes_us=3610 ... cursor_us=485 prepaint_us=418`, `click-to-frame_ms=3442.7`. The click landed while one pump turn ran `turn=154 total_ms=3178.7 xhr_ms=2075.4 ws_ms=843.7 dynamic_ms=233.4 gc_ms=25.0`; other slow turns were `turn=132 total_ms=177.6 timers_ms=128.2` and `turn=123 total_ms=217.6 xhr_ms=78.3 ws_ms=40.6 gc_ms=96.9`. No ~6 s XHR stall (job 00000983) was observable: the largest single XHR term was 2.08 s and the click-to-frame 3.44 s.
- **Confound observed.** Run B's first attempt caught the Manager tree mid-restart (17:32:28): the loopback proxy returned `HTTP 502` for `/js/jquery.js`, `/js/manager/bundle.js` and the CSS requests, so that host logged `page scripts: 5 executed, 11 skipped, 19 failures` and `[timer id=2] value is not callable`; a rerun once the Manager answered was clean (16 scripts / 0 failures). The 502 flood is the restarted Manager, not an engine defect.
- **Verdict / remainder.** On v0.1.8599 the fresh-host p2p replay and start-menu click both run clean (no crash, no coredump, no heap error); the live click→frame cost is still ~3.4 s, dominated by a 2.08 s XHR pump turn plus 0.84 s WebSocket in the same turn. The persistent desktop host still runs its 2026-12-31 binary, and the real-desktop network-widget → Network app → P2P-panel click path was not driven (no input was injected into the persistent host). No source was changed; docs-only QA evidence.

### jawn-web QA-box live after-number — first mousemove hide and DOM-change click on current trunk (2027-01-01 18:42–18:44 EST, Worf, job 00000981; partial record)

- **Box / build.** Manjaro QA box `table` (uuid V0XVB5E9u51K9DG), pulled to `ac10a774d` (v0.1.8625+; latest working at 23:39 UTC); `CARGO_BUILD_JOBS=4 perl scripts/build_web.pl --if-stale` answered fresh for `perl/web/jawn-web` (10,776,256 bytes, 2027-01-01 18:27 local). Fresh traced host 1366×738 on `DISPLAY=:0` (`env -u WAYLAND_DISPLAY`, `JAWN_WEB_TRACE=1 JAWN_WEB_TRACE_SLOW_MS=20`, `--url http://127.0.0.1:39247/manager --runtime jawnjs --first-party --route-bridge`, saved view `jawn-web-view-gzb7a7r0.html`, log `/tmp/worf-move.log`, `--seconds 24`); the persistent desktop host was left untouched and the fresh host exited 0. Box load average 1.92.
- **Scripts.** `jawn-web: page scripts: 18 executed, 1 skipped, 0 failures` (the skipped one is the vendored `/js/jquery.js` under the native jQuery core re-landed for job 00001206).
- **Inputs (xdotool on Xwayland `:0`):** move 400,330 → move 700,430 → click → move 1346,52 → click, 5–10 s after map. One combined trace line: `input events=3 queued_us=… layout_us=5402 layout_recomputes=1 layout_doc_us=1445 layout_boxes_us=3261 dispatch_us=112835 event_us=[31030, 48582, 33220] cursor_us=288 prepaint_us=36327`, then `click-to-frame_ms=2981.4`.
- **Numbers vs the 2026-12-30 P4 baseline (00000968):** per-event dispatch is **31–49 ms** (was `dispatch_us=43195` for the first mousemove alone) and the prepaint is **36.3 ms** (was `prepaint_us=42114`); both include the screensaver hide (`screensaver.js` `hide()` clears the canvas rather than setting `display:none`) and the Locked page's `printerBackgroundMouseMove` (cursor style cached). The 2.98 s click→frame was a startup pump turn, not the click path: `pump turn=85 total_ms=4892.5 jobs_ms=3954.9 dynamic_ms=903.1`; other slow turns `turn=110 total_ms=302.5 ws_ms=300.1`, `turn=253 total_ms=132.4 timers_ms=130.3`.
- **Remainder (job 00000981 stays open).** The DOM-change click still pays the incremental-capable `SceneCache` prepaint (36.3 ms with `layout_recomputes=1`); the remaining win is making that small DOM/style change patchable (the `try_patch_hidden_layer`/`try_patch_layer_change`/`try_skip_inert_mutations` paths cover out-of-flow layers and already-hidden subtrees, not a visible in-flow change such as opening a menu). No source was changed in this pass; this is the dated QA-box record only.

### jawn-web DOM-change SceneCache: incremental visible in-flow change behind an ancestor class toggle (2027-01-01 21:05 EST, Elodie, job 00001357 / parent 00000981)

- **What changed.** `engine/crates/jawn-web-host/src/page.rs` `SceneCache::in_flow_dirty_nodes` no longer marks every descendant of an attribute mutation dirty: a visible in-flow change behind a class/attribute toggle on an ancestor (the Manager's "menu open" pattern, e.g. `body.menu-open #menu { display: block }`) now stays on the incremental in-flow path instead of forcing a full SceneCache prepaint of the 400-row page.
- **Reuse guard.** `engine/crates/jawn-web-dom/src/layout.rs` `CachedChildLayout` now stores `styles`, the computed style of every element and `::before`/`::after` in the cached child's subtree (sorted by `(dom_node, slot)`). Before a clean child's cached paints are reused, `subtree_styles_match` proves every one of those styles is still computed the same way, so an ancestor's class or attribute change that really restyles a descendant (inheritance, a descendant selector, or a pseudo-element rule) still lays that subtree out again and never reuses stale paints. `StyleCache` gains a `pseudo` map keyed by `(dom_node, slot)` and cleared with the style-cache key; pseudo styles are only recorded/checked when the stylesheet has any `::before`/`::after` rule (`IncrementalCtx.pseudo_rules`, `sheet_has_pseudo_rules`). The guard is `O(subtree styles)` in cascade time only, no layout/text walk.
- **Before / after (debug budget test, 400-row page, 1366×738).** Before: toggling `body.menu-open` to show a small visible in-flow menu forced the full SceneCache prepaint (`rebuilds` 1 → 2, the whole 400-row layout walk). After: `rebuilds=1`, `prepaint_us=59323` against `rebuild_us=321910` in the new `toggling_body_class_for_a_small_in_flow_menu_reuses_clean_children`; the existing `adding_a_visible_in_flow_row_reuses_clean_children` stays incremental (`prepaint_us=187398` vs `rebuild_us=678250`).
- **Correctness.** The new `ancestor_class_change_restyles_descendants_and_matches_a_full_rebuild` pins that a descendant-selector restyle (`body.menu-open .note { color: … }`) and a `::before` rule repaint, and that the incremental scene matches a full rebuild node for node.
- **Tests.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test mousemove_hide_budget` (16 passed; the two timing-ratio budget tests stay load-sensitive under parallel runs and pass alone), `-p jawn-web-dom --lib` (387 passed), `-p jawn-web-host --lib --features jawnjs` (202 passed); `t/2298-jawn-web-perf-p4-mousemove-rebuild.t`, `t/2300-jawn-web-screensaver-hide-budget.t` pin the guard and the new budget test.
- **Remainder.** QA-box live after-number for the DOM-change click is still owed (a fresh host on the box after this lands); a follow-up job records the per-entry subtree-style snapshot memory (nested cached children duplicate the same styles) and the whole-`StyleCache` clear on any attribute mutation, which is the remaining cascade cost on that click.

### jawn-web SceneCache follow-up: compact style digest, preallocated ancestor path and scoped style-cache clear (2027-01-01 22:37 EST, Elodie, job 00001393 / parent 00000981)

- **Compact digest.** `engine/crates/jawn-web-dom/src/layout.rs` `CachedChildLayout.styles` is now `Option<u128>` instead of a `Vec<(u64, u8, ComputedStyle)>`: `subtree_style_digest` / `hash_subtree_styles` hash each `(dom_node, slot, ComputedStyle)` in subtree order into a two-lane FNV-1a `StyleDigest` (a tree with no `::before`/`::after` rules skips the pseudo slots), and the reuse guard recomputes the digest and reuses only on an exact match. The cache keeps 16 bytes per child instead of a cloned `ComputedStyle` per descendant. `Hash` is derived across the `ComputedStyle` type graph (`style.rs` value types, `jawn_ui::Color` / `TextAlign`, `jawn_web_text::Direction` / `UnicodeBidi`), with hand-written hashes for `CustomProperties` (occupied slots only), `ContentString`, `CustomProperty` and `AnimationName` (used bytes only) so the digest never hashes the large empty fixed buffers.
- **Preallocated ancestor path.** `subtree_style_digest` allocates one `Vec<&Element>` per digest and `hash_subtree_styles` push/pops it, replacing the per-node `ancestors.to_vec()` copies Freja II flagged.
- **Scoped style-cache clear.** `engine/crates/jawn-web-host/src/page.rs` `prepare_style_cache` now calls `StyleCache::prepare_scoped`: when only the DOM style revision moved, every pending mutation since the last prepare is an inert attribute write (a `data-*` / `aria-*` attribute outside the engine's own `data-jawn*` hooks whose name never appears in the lowercased author stylesheet text), and no other revision bumps happened in the same window, the cached computed styles stay valid and only the key advances. Any other attribute, a child-list/character-data write, a stylesheet/viewport change or an unexplained revision bump still clears the map.
- **Tests.** New in `engine/crates/jawn-web/tests/mousemove_hide_budget.rs`: `text_only_change_keeps_the_computed_style_cache_and_reuses_clean_children` (nodeValue-style text write: 0 added cascade misses, `rebuilds=1`), `inert_data_attribute_write_keeps_the_style_cache_until_a_style_write` (`data-state` write: 0 added misses, 405 → 810 on the following `class` write, `rebuilds=1`) and `class_toggle_starting_a_transition_repaints_midway_and_matches_a_full_rebuild` (a class-toggled `top` transition paints halfway and at its end through the animation tick, matching a full rebuild node for node). The digest and scoped cache keep the job 00001357 tests (`toggling_body_class_for_a_small_in_flow_menu_reuses_clean_children` still `rebuilds=1`; the budget/rebuild ratios remain load-sensitive in debug). `t/2298-jawn-web-perf-p4-mousemove-rebuild.t` and `t/2300-jawn-web-screensaver-hide-budget.t` pin the new shapes and tests.
- **Verification.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web --features jawnjs --test mousemove_hide_budget` (full suite; the two timing-ratio tests stay load-sensitive in parallel), `-p jawn-web-dom --lib`, `-p jawn-web-host --lib --features jawnjs`; `perl scripts/tests_for.pl --staged --run`; `perl scripts/docs_gate.pl --staged`.
- **Remainder.** QA-box live after-number for the DOM-change click is still owed under job 00000981; the stylesheet's own `:has`/sibling-combinator scope and the manager's `class`-toggle cascade stay full-cache clears.

### jawn-web QA-box live after-number — DOM-change click on v0.2.67 (2027-01-01 23:12 EST, Elodie, job 00000981)

- **Box / build.** QA box `table` (uuid V0XVB5E9u51K9DG), pulled to `4df7a1337` / v0.2.67 (current working); staged `perl/web/jawn-web` 10,805,288 bytes (2027-01-01 23:02 local, `build_web.pl --if-stale` fresh), includes the SceneCache incremental in-flow reuse (v0.2.38, job 00001357) and the compact style digest + scoped style-cache (v0.2.62, job 00001393). Box load average 3.63-3.64 at the runs (Worf's baseline run was at 1.92). The persistent desktop host was left untouched; fresh traced 1366x738 hosts on `DISPLAY=:0` used the saved view `~/.local/state/jawnos/jawn-web-view-gzb7a7r0.html` (`--url http://127.0.0.1:39247/manager --runtime jawnjs --first-party --route-bridge --seconds 24..30`), logs `/tmp/elodie-qa-host.log`, `/tmp/elodie-qa-host2.log`, `/tmp/elodie-qa-host3.log`; each fresh host was killed after its run. `GET /manager` through the proxy answers HTTP 423 (Locked) as in the saved view.
- **Scripts.** `jawn-web: page scripts: 18 executed, 1 skipped, 0 failures` in all three runs; no panic, heap-budget or `[xhr] value is not callable` lines.
- **Run 1 (xdotool move/move/click/move/click 0.8 s apart, `/tmp/elodie-qa-host.log`).** `input events=1 queued_us=140462 layout_us=76448 layout_recomputes=1 layout_doc_us=1225 layout_boxes_us=74802 dispatch_us=65453 event_us=[65453] cursor_us=276 prepaint_us=11391`; `input events=2 queued_us=72613 layout_us=46527 layout_recomputes=2 layout_doc_us=1189 layout_boxes_us=44867 dispatch_us=190309 event_us=[156341, 33966] cursor_us=274 prepaint_us=40389`; `click-to-frame_ms=353.7`.
- **Run 2 (12 s settle, 1.2 s spacing, `/tmp/elodie-qa-host2.log`).** `input events=1 queued_us=16 layout_us=45106 layout_recomputes=1 layout_doc_us=1126 layout_boxes_us=43324 dispatch_us=88583 event_us=[88582] cursor_us=332 prepaint_us=16637`; `input events=2 queued_us=9648 layout_us=44767 layout_recomputes=2 layout_doc_us=1164 layout_boxes_us=42973 dispatch_us=196645 event_us=[162543, 34100] cursor_us=325 prepaint_us=45308`; `click-to-frame_ms=300.7`.
- **Run 3 (isolated clicks, 2 s spacing, `/tmp/elodie-qa-host3.log`).** Screensaver-hide move: `input events=1 queued_us=281 layout_us=69081 layout_recomputes=1 layout_doc_us=696 layout_boxes_us=67820 dispatch_us=178368 event_us=[178367] cursor_us=324 prepaint_us=43113`, `click-to-frame_ms=297.5`; isolated DOM-change click: `input events=1 queued_us=286182 layout_us=45669 layout_recomputes=2 layout_doc_us=975 layout_boxes_us=44156 dispatch_us=97856 event_us=[97856] cursor_us=278 prepaint_us=49432`, `click-to-frame_ms=483.5`; move over the next target: `input events=1 queued_us=20 layout_us=43913 layout_recomputes=3 layout_doc_us=965 layout_boxes_us=42515 dispatch_us=81968 event_us=[81968] cursor_us=306 prepaint_us=16649`; move+click merged: `input events=2 queued_us=59605 layout_us=50329 layout_recomputes=4 layout_doc_us=1080 layout_boxes_us=47938 dispatch_us=141280 event_us=[39153, 102126] cursor_us=289 prepaint_us=46212`, `click-to-frame_ms=303.0`.
- **Against the baselines.** P4 (2026-12-30, job 00000968): first-mousemove dispatch 43195 us, prepaint 42114 us. Worf's `ac10a774d` (v0.1.8625+) record: `dispatch_us=112835 event_us=[31030, 48582, 33220] prepaint_us=36327`, `click-to-frame_ms=2981.4` (a startup pump turn), box load 1.92. On v0.2.67 at load 3.6: the isolated DOM-change click's SceneCache prepaint is **49.4 ms** (repeat merged batch 46.2 ms), the click event dispatch **97.9-102.1 ms**, the post-DOM input snapshot `layout_us=45.7 ms` (`layout_boxes_us=44.2 ms`, `layout_recomputes` increments on every DOM revision), and `click-to-frame_ms` 300.7-483.5 ms with no 2.98 s startup turn. The prepaint is not like-for-like against 36.3 ms (load 3.6 vs 1.9, different click target); the SceneCache incremental in-flow/style-digest paths are in this build but the Locked page's click toggles a class/attribute whose cascade still clears the whole `StyleCache`.
- **Remainder / next slice (child job 00001410, parent 00000981).** (1) the ~98-102 ms click dispatch (Locked page click/mousemove JS handlers), (2) the ~44-50 ms post-DOM input snapshot layout (`Page::input_snapshot` recompute per DOM revision; the SceneCache incremental patch covers only the scene prepaint), (3) the ~46-49 ms class-toggle cascade prepaint (selector-scoped style invalidation for class toggles after the inert `data-*`/`aria-*` scoping of job 00001393), and (4) a low-load re-measure. This record is the QA-box observation part of job 00000981; no source changed in this pass.


### A8.3 live on-device run on the SM-S721W, 2027-01-02 00:53–01:03 EST (job 00000322, corr web-a83, Abigail; child gap 00000797 stays open)

- **Window / build.** SM-S721W (`R5CXA36QAZR`, Android 17), app **0.118.632 / versionCode 1630**, laptop adb route `perl scripts/remote_machine.pl ssh laptop -- /usr/bin/adb ...`. The phone screen was dozing with the keyguard up (`mWakefulness=Dozing`, `mCurrentFocus=NotificationShade`): `input keyevent KEYCODE_WAKEUP` + `wm dismiss-keyguard` then `am start -n <pkg>/.app.JawnNativeWebActivity` brought `Input { cmp=<pkg>/.app.JawnNativeWebActivity }` to the foreground (while asleep the surface never attached). `am force-stop <pkg>` also kills the in-app Manager (`native web: page fetch failed: java.net.ConnectException: Failed to connect to /<loopback>:45545`); starting `<pkg>/.JawnUiLauncher` brought the backend back (phone ssh `curl -sk https://127.0.0.1:45545/manager/health` 200).
- **In-process host PASS.** `am start -n <pkg>/.app.JawnNativeWebActivity --ez content_process false` → logcat `JawnNativeWeb: attached 1080x2340`; `~/manager.log` (phone ssh) `native web: attached 1080x2340`, `native web: page answered 401, reminting the session`, `native web: loadHtml=1` (repeating on the 30 s refresh). A screenshot 8 s after launch (before the remint finished) was a flat `(43,52,60)` page background, 1080x2340; the post-load screenshot could not be taken (see device loss).
- **Content mode load=0 (gap).** The default launch chose the A8.2 content process: `JawnNativeWeb: attached content 1080x2340`, then `native web: content load=0 null` and `native web: engine rejected page: ` (empty error), screen solid black. On 0.118.632 content mode attaches but does not load the page; the A8.1 pass was the in-process path. Filed as a gap job.
- **Real soft-keyboard IME could not reach the page (fix in this worktree).** `JawnNativeWebActivity.java` had no `onCreateInputConnection` and no Java caller of `JawnWebEngine.imeBegin/imeUpdate/imeCommit/imeCancel/imeDelete/imeSelection/imeKey`; its `SurfaceView` is not a text editor, so the active keyboard (`com.samsung.android.honeyboard/.service.HoneyBoardService`) was served a non-editable view and `dumpsys input_method` showed `mInputShown=false` after taps. Fixed in the worktree: a `PageSurface extends SurfaceView` reports `onCheckIsTextEditor` while the in-process host is attached and returns a `PageInputConnection extends BaseInputConnection` that forwards `commitText`/`setComposingText`/`finishComposingText`/`deleteSurroundingText`/`setSelection`/`sendKeyEvent` to the native IME bridge; `showSoftKeyboard` requests focus first. Content mode has no IME path yet (`onCheckIsTextEditor` false, no `contentInput` ime kind) — open while content load is broken.
- **Hardware Back had no override (fix in this worktree).** `applyBack()` had no caller in the app and the activity had no `onBackPressed`, so Back finished the activity instead of the hide-keyboard → page `windowFullViewportBack` → history popstate → exit order the host models. Fixed: `onBackPressed` calls `applyBack()` and only exits when it returns false.
- **Lifecycle evidence logging (in this worktree).** `onResume`/`onPause`/`onStop` now log `resume|pause|stop lifecycle=<bits>` for the next on-device run (the installed build logs no lifecycle line; HOME/pause-resume on device was not measured before the phone went away).
- **A9.2 data captured for Echo.** `adb shell uiautomator dump` on `JawnNativeWebActivity` returns only FrameLayout → LinearLayout → `android.view.SurfaceView` (bounds `[0,0][1080,2340]`, no text/clickable nodes): no page nodes, the expected app-side provider gap. The `--a11y` preload runner was not run (phone offline).
- **Device lost mid-window (honest remainder).** At ~01:03 EST the phone vanished from laptop `adb devices -l` (no Samsung in `lsusb`) and its SSH refused, so nothing further could be measured. Still unmeasured live: taps/drags on a focused text field, real soft-keyboard composition/commit and Back through the new `InputConnection`, HOME/back pause-resume, and background audio (HOME / screen-off). The fix needs an APK build/install to test on device; child gap 00000797 stays open.
- **Verification.** `javac` against `~/android-sdk/platforms/android-36/android.jar` with the app sourcepath: 0 errors in `JawnNativeWebActivity.java` (105 unrelated errors from missing androidx/R in other files); `t/2390-jawn-native-web-input.t` pins the InputConnection, Back override and lifecycle logs; `perl scripts/tests_for.pl --staged --run`; `perl scripts/docs_gate.pl --staged`.
### jawn-web StyleCache inert writes: parsed attribute-selector names and CSS escape decoding (2027-01-02 01:22 EST, Elodie, job 00001405 / parent 00001393)

- **What changed.** `engine/crates/jawn-web-dom/src/css.rs` now decodes CSS backslash escapes in attribute-selector names (`data\-mode` and `data-\6d ode` both parse to `data-mode`; the name scan consumes escapes and the optional trailing whitespace after a hex escape), so an escaped attribute selector actually matches its DOM attribute. `StyleSheet::attribute_selector_names` collects the lowercased attribute names named by attribute selectors in `rules` and `user_rules`, recursing into `:not()`, `:is()`, `:where()` and `:has()`.
- **Guard.** `engine/crates/jawn-web-host/src/page.rs` replaces the `style_source_lower` raw-CSS substring check with `style_attr_names: HashSet<String>`, populated from `StyleSheet::attribute_selector_names()` at parse (`Page::parse`) and on every `refresh_styles_inner` parse (house sheet included). `inert_style_attribute` keeps the `data-*` / `aria-*` / non-`data-jawn*` rule and now requires the lowercased name to be absent from the parsed selector names, closing Freja II's CSS-escaped-selector hole (an escaped `[data\-mode]` selector is no longer treated as inert).
- **Tests.** `css::tests::escaped_attribute_selector_names_are_decoded_and_collected` (backslash and hex escapes decode in the name set and in selector matching, `:not()`/`:has()` names collected); `mousemove_hide_budget.rs` `escaped_attribute_selector_write_is_not_inert_and_restyles` (write to `data-mode` with `[data\-mode="on"]` in the sheet: style cache misses 5 → 10 and the painted colour changes; `rebuilds=2`); the job 00001393 `inert_data_attribute_write_keeps_the_style_cache_until_a_style_write` still holds (`data-state` 405 → 405 misses; class write 405 → 810). `t/2298-jawn-web-perf-p4-mousemove-rebuild.t` pins `attribute_selector_names`, `decode_css_escapes` and `style_attr_names`; `t/2300-jawn-web-screensaver-hide-budget.t` pins the new budget test.
- **Verification.** `cargo test --offline --manifest-path engine/Cargo.toml -p jawn-web-dom --lib` (388 passed), `-p jawn-web-host --lib --features jawnjs` (202 passed), `-p jawn-web --features jawnjs --test mousemove_hide_budget` (19 passed); `perl scripts/tests_for.pl --staged --run`; `perl scripts/docs_gate.pl --staged`.
- **Second nit (not done).** The two FNV-1a digest lanes stay correlated (optional swap to a mixing hash if a false reuse is ever observed); no change in this pass.

- **jawn-web class-toggle style-cache scoping (2027-01-02, job 00001410 partial, Emilia).** `engine/crates/jawn-web-host/src/page.rs` `prepare_style_cache` now scopes a style-revision bump caused only by `class` attribute writes instead of clearing the whole `StyleCache`. `inert_class_write` keeps every cached computed style when none of the added/removed class tokens is named by the author sheet (as `.token`, with no `[class...]` attribute selector and no `:has()` in the sheet); otherwise the cache drops only the toggled elements' subtrees and the subtrees of their following siblings (`collect_class_toggle_scope`, and `StyleCache::retain_nodes` in `engine/crates/jawn-web-dom/src/layout.rs`) — the only elements a class change can restyle — with `:has(` or `counter(` in the sheet falling back to the full clear. On the 400-row in-flow page (`engine/crates/jawn-web/tests/mousemove_hide_budget.rs`), toggling `.open` on `row-397` re-cascades the toggled row and the rows after it only (delta 3 misses vs ~400 for a full clear: `class_toggle_on_a_row_scopes_style_invalidation_to_its_subtree_and_following_siblings`), and a class token the sheet never names adds no cascade at all (`class_write_the_sheet_never_names_keeps_the_style_cache`); (`inert_data_attribute_write_keeps_the_style_cache_until_a_style_write` still holds for a `body` class write) and the host's `text_only_dom_change_reuses_computed_styles_and_animation_discovery` now toggles the sheet-named `.spin` class instead of an unnamed one. Pinned by `t/2298` and `t/2300`. Still open on job 00001410: a `class` toggle on a root element whose class the sheet names (the Locked page's `body`-level toggle) still re-cascades the document because every cached element is inside the toggled element's subtree — the selector-scoped cut (drop only elements that match a rule naming a changed token, plus their descendants) is the remaining step, together with the ~98 ms click dispatch, the ~45 ms post-DOM input snapshot layout and the low-load QA-box re-measure. Note: `printer_background_mousemove_does_not_rewrite_the_cursor_style_per_move` is a load-sensitive timing-ratio test (fails at box load ~11, passes alone) and is unchanged by this edit.
### jawn-web placement baseline S1 — geometry diff vs Qt WebEngine on the saved Manager view (2027-01-02 01:40 EST, Abigail, job 00001420 / parent 00001419)

- **Harness landed in this change.** `scripts/jawn_web_placement.pl` now has both halves: run mode (`--html FILE` or `--url URL`, `--width`/`--height`, `--machine`, `--out`, `--work`, `--peer MACHINE [--peer-root DIR]`) runs the two probes on one page and diffs them, and the existing `--jawnweb-json/--qt-json/--diff` mode reads geometry files. The jawn-web probe is `cargo run --offline -p jawn-web --features jawnjs --example oracle_probe -- --html FILE --width W --height H --runtime jawnjs --geometry OUT --out REPORT` (new `--geometry FILE` and `--runtime NAME` options in `engine/crates/jawn-web/examples/oracle_probe.rs`: the same `layout_element_boxes` the oracle uses, after `page.run_page` with the host's jawnjs runtime). The Qt probe is `qa/ui/webkit_probe.py <url> <report.json> --geometry OUT --width W --height H` (new `GEOMETRY_JS` + `parse_cli` in `qa/ui/webkit_probe.py`: every element in `querySelectorAll('*')` order with `getBoundingClientRect` rounded to 0.1 px; the selector scheme matches oracle_probe's `tag#id` / `tag.firstclass` / `tag:nth-of-type(n)`). The diff matches rows by `i|tag|id|selector` with an `i|tag|id` fallback for JS-added classes, reports compared/within/over, max/mean drift (x/y/w/h max and centre distance) and the top N misplaced rows; exit 0 clean, 1 drift/mismatch, 2 usage/probe/bad JSON. Pinned by `t/2391-jawn-web-placement.t` (35 checks: functions, exit codes, JSON shape, probe options).
- **Page / method.** Saved Manager view from the QA box `~/.local/state/jawnos/jawn-web-view-gzb7a7r0.html` (161,496 bytes, 2027-01-01 22:11 EST, contains `start_menu_toggle`), viewport 1366x738. Qt WebEngine 6.12.1 (PySide6) ran on the **laptop** `vivotop` under `xvfb-run -a -s '-screen 0 1366x738x24'` (fresh profile under /tmp/place-qt); the jawn-web `oracle_probe` ran on dev in worktree `jawn-web-placement` (v0.2.88 base) on the same HTML file. Geometry files: 650 rows in both engines (QA rows on the box's checkout were copied for the diff; see the box caveat below).
- **Baseline (650 rows both engines; 0 rows only in one engine).** Within 2 px: **487 (74.9%)**; over tolerance: **163 (25.1%)**. Drift: **max 1316.9 px** (centre 1472.3 px), **mean 288.0 px** (centre 312.6 px). `oracle_probe --runtime jawnjs` changed 0 of the 650 rows on this saved view (its inline scripts do not re-layout the probe's DOM), while Qt's load adds `html.thejawn_canvas_ready` (matched by the loose key).
- **Top misplacement groups (all filed as gaps):**
  1. **112 SVG child rows have no box in jawn-web** (0,0,0,0) while Qt places them: `path` 43, `g` 31, `circle` 14, `ellipse` 13, `rect` 6, `use` 5 — the `thejawn` mascot cluster at x 1305-1317, y 575-658 (top rows up to 1316.9 px drift; e.g. `g#thejawn-arm-right` at 1314.8,643.2 7.5x14.0 in Qt vs 0 in jawn-web). Also `br` (0x18) and `span#pseudonym_bar` (0x18) have no box. `layout_element_boxes` does not box SVG children or those inline elements.
  2. **Document height / bottom-anchored elements:** `html` 1366x370 in jawn-web vs 1351x1305 in Qt (935 px; Qt's scrollbar takes 15 px), and `#start_menu_backlog`, `#bottom_left_buttons`, `#bottom_right_buttons`, `#temporary_workspace`, `#dialog_boxes`, `#red_dot` sit at y 370 (w 1366) in jawn-web vs y 1297 (w 1335) in Qt (927 px drift).
  3. **`canvas#leaderboard`:** 305,0 300x150 (canvas intrinsic default) in jawn-web vs 8,163 1476x738 (CSS-sized) in Qt — 1176 px drift; CSS box sizing of replaced/canvas elements.
  4. **Zero-size elements:** 10 `span.dot_info` / `span:nth-of-type(1)` rows are 0x0 at 0,0 in jawn-web vs 0x0 at 8,1297 in Qt (position differs 1297 px for empty spans).
  5. **`img:nth-of-type(1)`** 3,335 16x16 vs 16,1269 0x0 (hidden image), plus the remaining `div`/`input`/`button`/`svg` rows with 2-49 px drift.
- **Environment caveats (honest).** (1) The **QA box's** Qt probe is currently broken by a package mismatch: `pyside6 6.12.1-2` with `shiboken6 6.12.0-3`, so `import PySide6.QtWebEngineWidgets` fails with `libshiboken6.abi3.so.6.12: cannot open shared object file` (a /tmp symlink to the cpython-314 shiboken library then fails on `undefined symbol: PepStaticMethod_TypePtr`). The Qt geometry above therefore ran on the laptop (PySide6 6.12.1 works there), not on the QA box; file a box fix job. (2) The dev box has no PySide6 (`ModuleNotFoundError`), so the script's run mode needs a machine with working PySide6 Qt WebEngine (laptop) or a fixed QA box; its diff mode ran on dev. (3) `oracle_probe --runtime jawnjs` needs `--features jawnjs` (the run mode passes it). (4) The saved view is a post-JS snapshot: Qt re-runs its inline scripts (class `thejawn_canvas_ready`), jawn-web's probe runs them through jawnjs; the row comparison still anchored on 650 identical rows after the loose key.
- **Verification.** `perl scripts/jawn_web_placement.pl --diff jawn.geo.json qt.geo.json --tolerance 2 --top 20` on the two geometry files above; `perl t/2391-jawn-web-placement.t`; `perl scripts/tests_for.pl --staged --run`; `perl scripts/docs_gate.pl --staged`.

### Placement harness UTF-8 output layer (2027-01-02 03:58 EST, Captain, job 00001473)

- **Red-trunk fix.** `t/2289-utf8-output-audit.t` reported `scripts/jawn_web_placement.pl:86` as `decoded-text` (decoded JSON/page text printed without a UTF-8 output layer) on trunk after v0.2.113. The script now sets `binmode(STDOUT, ':encoding(UTF-8)')` and `binmode(STDERR, ':encoding(UTF-8)')` at the top like the other scripts. Verified in worktree `trunk-blockers`: t/2289 18/18, t/2391 38/38. The same blocker fix regenerated `engine/crates/jawn-web-net/src/routes_generated.rs` (`perl scripts/engine_route_catalog.pl`, 214 routes) so `t/2109-engine-route-bridge.t` passes again (36/36).

### jawn-web placement S1 fix: SVG child and inline element boxes (2027-01-02 02:45 EST, Abigail, job 00001449 / parent 00001419)

- **What was wrong.** `layout_element_boxes` recorded boxes only for block and atomic boxes, so 112 of the 650 rows on the saved Manager view — every rendered SVG child (`path` 43, `g` 31, `circle` 14, `ellipse` 13, `rect` 6, `use` 5) plus `br` and `span#pseudonym_bar` — came back 0,0,0,0 (`docs/engine-a-compatibility.md` S1 baseline 2027-01-02 01:40 EST). jawn-web had no SVG child geometry at all.
- **SVG child boxes (`engine/crates/jawn-web-dom/src/layout.rs` `mod svg_layout`).** When a block/element box is recorded for an `<svg>`, `record_svg_subtree_boxes` walks its subtree in user units: the root viewport mapping from `viewBox` + `preserveAspectRatio` (meet/slice/none, xMid/xMin/xMax/yMid/yMin/yMax), `transform` lists (`matrix`/`translate`/`scale`/`rotate`/`skewX`/`skewY`) on groups and shapes, shape attribute geometry (`rect`, `circle`, `ellipse`, `line`, `polyline`/`polygon`, `path` with exact cubic/quadratic curve extrema and sampled elliptical arcs, `image`, nested `svg`, `use` by `href`/`xlink:href` id with x/y), `g`/`a`/`switch` as the union of child boxes, and skips `defs`/`mask`/`clipPath`/gradients/`symbol`/`filter`/`title`/`desc`/`metadata`/`style`/`script` and elements whose computed style is `display:none` (the outfit variants). A box is recorded for every rendered SVG descendant, rounded to whole px and emitted through the normal `BoxRecorder` scope so the incremental cache keeps it.
- **Inline element boxes.** `InlineSpan` now carries the element's pointer key and line height; `LineState::finish` records each inline element's border box (union across its line fragments via `BoxRecorder::record_union`), `InlineItem::Break(key)` records a zero-width line-height box for `br`, and `InlineItem::Spacer(span)` records an empty/whitespace-only inline element as a zero-width line-height box at its caret (a whitespace-only run still creates no line box, so layout heights are unchanged). SVG descendants are excluded from inline recording (`key` 0) so only the SVG walk boxes them. New unit tests `svg_child_elements_get_viewbox_and_transform_boxes` and `inline_spans_and_br_get_their_own_boxes`.
- **Before / after on the same saved view (1366x738, oracle_probe --runtime jawnjs vs Qt WebEngine 6.12.1 laptop geometry, `scripts/jawn_web_placement.pl --tolerance 2`).** No-box rows **114 → 0**. All 113 placed SVG-family rows match Qt within **≤ 0.9 px relative to their `<svg>` parent** (max relative drift 0.9 px; the remaining 15,15 px offset is the `<svg>` element's own box — document height 370 vs 1305 and Qt's 15 px scrollbar, job 00001451). Mean drift **288.0 → 65.3 px**; max **1316.9 → 1297.0 px** (now the zero-size `span.dot_info` row's document-height offset, job 00001452); within 2 px 487, over 163 — the 163 are the parent-offset rows (SVG family, `svg#thejawn-face`), the document-height rows (21 divs, `html`/`body`, bottom bars), canvas/img/zero-size spans (job 00001452), and the `br`/empty-span line positions. `br` now records (227,300,0x16) vs Qt (241.6,1216,0x18) and `span#pseudonym_bar` (22,332,0x1) vs Qt (24,1256,0x18) — boxes exist; their position/line-height follow the document-height and inline line-height fixes.
- **Verification.** `cargo test --offline -p jawn-web-dom --lib` → 388 passed, 0 failed (including the two new tests); `cargo test --offline -p jawn-web --features jawnjs --test a4_layout_api` → 8 passed; `perl scripts/tests_for.pl --staged --run`; `perl scripts/docs_gate.pl --staged`.
### A9: content-process accessibility IPC and host binary AT-SPI bus thread (2027-01-02 03:10 EST, Elodie, job 00001428 / parent 00000313)

- **a11y walker wire.** `engine/crates/jawn-web-a11y/src/accessibility.rs` adds `AtspiWalker::to_wire` / `from_wire` (one line per entry, nine tab-separated fields: handle, parent, children, role wire name, hex name, hex description, hex states, level, value; wire entries carry no DOM node ids), `AtspiWalker::from_entries`, and a unique `Role::wire_name` / `from_wire_name` (the AT-SPI role name is lossy across roles). Test `walker_wire_round_trips_entries_and_rejects_malformed_text` (`cargo test --offline -p jawn-web-a11y`: 20 passed).
- **IPC.** `engine/crates/jawn-web-host/src/ipc.rs` adds `IpcMessage::Accessibility { window_id }` (host asks for the window page's walker) and `IpcMessage::AccessibilityTree { window_id, entries }` (content reply, JSON types `accessibility` / `accessibilityTree`), with codec and `window_id()` mapping.
- **Content session + host.** `engine/crates/jawn-web-host/src/content_process.rs`: `ContentProcessSession::handle` answers `Accessibility` from the document page's accessibility walker (`build_accessibility_tree(&page.dom).atspi_walker().to_wire()`) and applies `Action { kind: "accessibility", target: "<handle>", value: "focus" | "activate" }` through `AtspiWalker::focus/activate` on the live DOM then re-renders the frame; `AccessibilityAction { Focus, Activate }`; `WindowContentHost::accessibility_walker()` and `send_accessibility_action(handle, action)` relay to the guest; `AccessibilityAction` is re-exported from `exports.rs`. Tests `content_process_session_answers_accessibility_walker_and_applies_actions` and `window_content_host_relays_accessibility_walker_and_actions`. Verification status at commit time: `cargo check` for `-p jawn-web-a11y`, `-p jawn-web-host --features jawnjs` and `-p jawn-web --bin jawn-web --features wayland,jawnjs,x11` passed; the verification pass ran `cargo test --offline -p jawn-web-a11y` (20 passed), `cargo test --offline -p jawn-web-host --lib --features jawnjs accessibility` (2 passed, 0.14 s: both new host tests) and `cargo test --offline -p jawn-web --test a9_atspi_bridge` (3 passed) — the host relay test's fake guest needed the hello/ready handshake before its `while read` loop (pickup by Freja III, 2027-01-02).
- **Host binary.** `engine/crates/jawn-web/src/bin/jawn_web.rs` wires `JAWN_WEB_ATSPI=1` (or `--atspi`) on the isolated content-process host (`run_isolated_host`): creates `AtspiHost` seeded from `host.accessibility_walker()`, spawns a thread that `connect_atspi_bus()`, calls `org.a11y.atspi.Socket.Embed` at `/org/a11y/atspi/accessible/root` with `(so)` bus name + object path, and runs `serve_host(&mut connection, &service, &bus_name, 0)`; the host loop refreshes the walker after a changed pump and drains `take_request()` into `send_accessibility_action` (capture/present on an accepted request).
- **Tests / pins.** `t/2211-jawn-web-a9-atspi-bridge.t` pins the new IPC messages/reply type name, the walker wire methods and role map, the content-process session/host methods and test names, and `--atspi` / `JAWN_WEB_ATSPI`.
- **Acceptance remainder.** The live session-bus check — with `JAWN_WEB_ATSPI=1` a running `jawn-web host --content-process` window listed in the registry (`GetChildren`), a gdbus/AT-SPI walk reading roles/names/states, and DoAction/GrabFocus reaching the page — is not yet exercised on a live accessibility bus; it stays open for the verification pass.
