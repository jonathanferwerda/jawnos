# Web interface (moved from AGENTS.md)

Read this when a change is visible in the WebUI.

- **Test the WebUI in the real desktop view.** The desktop launcher resolves the
  view engine: **Jawnternet** (display name; technical id `jawn-web`, see the
  engine-name note below) by default when its staged
  `perl/web/jawn-web` host answers `--capabilities`, else **Qt WebEngine
  (Chromium)** then WebKitGTK; a saved `qt`/`webkit` or `--engine qt` is the
  rollback. Whatever the launcher picked, the manager, Browse and the session
  bar use that engine. Headless Chromium is for
  **automated checks only** (DOM smoke tests, route/JS error capture) — it is a different build
  with different flags from the Qt view, so it does not prove the real one. When a change is
  WebUI-visible, exercise it in the real JawnOS WebUI. A feature that depends on an engine detail
  (CSS `filter: url(#…)`, `canvas.toBlob`, `createImageBitmap`, WebCodecs, WebRTC) is not proven
  by headless Chromium alone — say so and check the real engine.
- **Engine name (job 649, 2026-12-28).** The own engine's display name is
  **Jawnternet**. `jawn-web` remains the technical id: the crate
  (`engine/crates/jawn-web`), the staged host (`perl/web/jawn-web`), the saved
  `engine`/`content_view_engine` setting values, the `--engine` flag, the
  `JAWNOS_DESKTOP_ENGINE`/`JAWNOS_CONTENT_VIEW_ENGINE` spellings, and the
  capability records (`kind: "jawn-web"`). `jawnternet` is accepted as an alias
  spelling everywhere an engine name is normalized (launcher, both panels,
  content views) and stored canonically as `jawn-web`, so no saved setting
  changes meaning. A full crate/binary/path rename was evaluated and deferred
  (~3000 files mention `jawn-web`, and paths/settings are persisted); it is a
  separate change if ever wanted. The Android activity label
  (`@string/jawn_native_web_label`) and the app dashboard dropdown label
  read **Jawnternet** since build 1573 / 0.118.575 (job 653, in the external
  `jawnos-app` tree); the stored `web_engine` pref value stays `jawn-web`,
  with `jawnternet` accepted as an alias there too.
- **Idle repaint pause.** The appointment poll and canvas printers pause while the
  JawnOS window is unfocused (`universal.js` `jawn_painting_resting`) and resume on
  focus or visibility (`jawn_rest_change`, which also runs the backdrop watchdog).
  `backgroundprinter.js`'s watchdog now samples pixels every 30 s and skips a hidden
  page. When measuring client CPU, focus the window before judging renderer cost: an
  unfocused Manager is meant to be near-idle now.
- **Window move recorder scroll scan.** The `mousewheel touchmove click keyup change`
  `.wind` handler in `public/js/manager/windows/03_stack.js` records scroll positions
  for the window's `overflow: scroll` elements. It no longer reads the computed
  overflow of every `div,span` on every event (thousands of style reads on the Claims
  board, pegging a renderer core while scrolling or typing): the scrollable elements
  are cached per window, a MutationObserver marks the cache stale when its content
  changes, and a 500 ms floor bounds rescans. The dead `.transaction_autocomplete`
  `:visible` check is gone too. Pinned by `t/1613-window-visual-pause.t`.
- **Covered-window sweep and paused Music timers.** `jawnosWindowActuallyVisible` answers a
  plainly visible window from one centre sample before the edge walk, so the 1 Hz sweep no longer
  probes dozens of points for the front window. The Music display tick skips its heavy DOM walk
  while no Music window is playing (`MUSIC_DISPLAY_PAUSED_MS = 4000`; the first paused tick still
  runs and resuming resets the cadence), and the paused native state poll keeps its route state
  heartbeat without forcing the behind/rect geometry walk once its rect landed (the window
  MutationObserver still follows moves). Pinned by `t/1613-window-visual-pause.t` and
  `t/2343-music-paused-timers.t`.
- **Companion obstacle roots.** `thejawnCompanionObstacles`
  (`public/js/manager/thejawn_companion/02_speech_bubble.js`) collects DOM roots outside
  `.wind`/`.assistant_view`/`#start_menu`/its own bubble and queries only those, with a
  1.5 s cache; the old whole-document query matched every node inside the Claims board
  only to skip it. The once-a-second avoidance tick returns early while the page is
  hidden. Pinned by `t/777-thejawn-companion.t`.
- **Message modal poll and chat.** `public/js/manager/ide_agent.js` refreshes an open Message modal
  on the websocket `agent_message` push (`ideClaimMessagePushed`) with a 15 s fallback
  poll, skips the chat log repaint when `last_id`/`last_incoming_id`/count/unread/name are
  unchanged, and drops the duplicate `input` auto-grow binding (the shared
  `textarea, .text-editor` handler grows the field; `ideClaimMessageAutoGrow` keeps the
  overflow-safe math). The modal is a small chat: a left rail lists conversations behind a
  Conversations dropdown (All conversations, All, Individual, Team, Team leader), which also picks the target kind
  (All conversations and All reveal neither list, Individual the Agent list, Team or Team leader the Team list), then
  Priority, then New message and the list; the right three quarters shows the chosen conversation oldest first and
  the Message box, a narrow window folds the list behind the `☰` toggle, and a message
  notification press (`data-notice-conversation` / `conversation=` on `/manager?app=ide`) opens
  the modal on that conversation (`ideClaimMessageNotice`). Enter sends the message from the Message
  box and from an inline Reply box, and Shift+Enter adds a new line; Ctrl, Alt or Meta with Enter
  and an IME composition are left to the browser, and the Send button's disabled guard stops a
  double send while one is in flight. The card is bounded to its overlay
  (`max-width:100%; max-height:100%`, the Ferwerda charm modal rule) so a zoomed IDE never cuts
  it off. The Message button sits in the IDE toolbar in Claims mode (the Files icons' slot;
  the sidebar, New file and Save icons are Files mode only), and a conversation notice opens the
  IDE app window (`appWindowOpener`, not the appointment wrapper) before the modal. The Ferwerda
  Charm zoom reflow rule keeps the conversation rows `flex:0 0 auto` so a zoomed thread pill
  never shrinks its words out the bottom; `scripts/charm_gate.pl` blocks new pixel `line-height`
  values and fixed-height text controls, and `docs/ferwerda-charm-roadmap.md` states it (pinned
  by `t/2371-zoom-reflow-charm.t`). The IDE overlays inset to `--taskbar_top_h` /
  `--taskbar_bottom_h` so the taskbar stays uncovered (Ferwerda charm taskbar rule, stated in
  `docs/ferwerda-charm-roadmap.md`). Pinned by `t/2248-person-messages.t`.
- Log in with a ticket URL: `https://127.0.0.1:3000/box_office/<uuid>?s=<token>`. The live token is in
  `.shots/ticket.txt` (gitignored, a real credential).
- It mints the `president` session cookie and redirects to
  `https://127.0.0.1:<working_port>/manager` (`working_port` from `config.json`; ticket served on `port`).
- curl: `https://127.0.0.1:3000 -k`. Headless: `/usr/bin/chromium --headless=new --no-sandbox
  --disable-gpu --ignore-certificate-errors --remote-debugging-port=<p> --user-data-dir=/tmp/<p>`, over CDP.
- Minting, rotating and applying a ticket on this machine or the laptop (`app_ticket.pl --apply`,
  Zed ssh through `remote-machine`, or the Coding agent's `terminal` with `host`): skill `login-ticket`.
- **Coding-agent diagnostics.** In Guard/Off access the Coding agent has `webui` and `screen`
  (`perl/gb/coding_tools.jawncode`): `webui` mode `errors` reads browser JS fatals in `staged_fixes`
  (`source='js'`), Terminal browser error reports and recent error lines from `~/manager.log`/`~/pty.log`;
  mode `logs` tails those logs; mode `probe` runs `scripts/webui_probe.js` (headless Chromium over CDP
  with `.shots/ticket.txt`, prints title/DOM/console errors and logs/failed and bad requests, the
  request list with status/type/duration/bytes, performance timing and CDP metrics,
  localStorage/sessionStorage with secret-looking keys masked, IndexedDB databases/stores/counts/
  sample keys, Service Worker registrations, Cache Storage names, cookie names and a screenshot grab)
  and the Vision role describes the picture. The probe is a fresh headless profile: its browser
  storage is what the page creates in that run, not the running desktop app's existing profile.
  For the **actual open page's** state, `webui` mode `live` sends the `webuiDiag` console command
  to connected pages; `public/js/universal/09_webui_diag.js` samples frame pacing over the
  requested window (no background frame monitor), every `<video>` (dropped/corrupted frames, buffer ahead, stalls, drift),
  console ring, resources, JS heap and the real profile's storage/IndexedDB/Service Workers, then
  POSTs to `/manager/webui_diag` (marked `X-Requested-With: XMLHttpRequest` for the CSRF guard; answer files in `~/.president/webui_diag`). Use it
  for playback jitter on a machine (local or `"host"`): it separates video decoder/network stalls
  from page-render jank. For a performance picture without the agent, `perl scripts/webui_audit.pl`
  asks the same connected pages (jawnos-desktop, jawnos-app, browser tabs) for the page's real
  numbers — client surface, open windows and their apps, live/pending intervals, timeouts and rAFs
  plus the callbacks run in the sample window, frame pacing, long tasks, JS heap, DOM nodes,
  resources and console errors — and prints them beside `scripts/power_audit.pl`'s Manager-tree CPU,
  wakeups, memory and log context (`--json` for the machine form, `--seconds` for the window,
  `--no-power` to skip the server context, `--root` to point a worktree run at the live house).
  It also finds the local JawnOS client process trees in `/proc` (jawnos-desktop / jawnos-qt /
  jawnos-browse, taking only the ancestor when the launcher starts the Qt shell) and samples each
  with `power_audit.pl --pid --no-log`, so a Qt WebEngine renderer burning CPU is visible beside
  the server tree (`--no-clients` to skip, `--client-pid N` to sample a named pid).
  The snapshot's `windows`, `timers`, `domNodes` and `surface` fields are the page's own counts;
  a page that did not answer is reported, not treated as zero, and `webui` mode `live` prints
  them too. `webui` mode `dom` sends the `webuiDom` console command
  (`public/js/universal/10_webui_dom.js`) for a fast DOM snapshot of the real page — title,
  URL, readyState, surface, landmarks (start menu, taskbar, desktop app, bridge), open windows
  and apps, element counts, DOM nodes, recent console errors/warnings and visible text — with
  an optional literal CSS `selector` query (count and first matches' tag/id/class/text/
  visibility/rect/aria-label/title/placeholder/alt/role/type/name/href/disabled/checked) and a
  visible-text `text` search; no sample window, no JavaScript evaluation, no screenshot. Both
  modes post to `/manager/webui_diag` and take `"host"`. `screen` captures the desktop display (`import`/`scrot`/`grim`,
  WebP ≤1024px) and asks the Vision role. Both take `"host"` to run on a known remote machine over the
  signed agent-host rail (`/manager/agent/host/screen`, `/webui`); `terminal` takes `"host"` too
  (`/exec`). Guard still stages a destructive remote command for the person's yes; Sandbox refuses all
  three.
- **Real desktop page, no screenshot.** For structured facts from the running Qt WebEngine page
  itself (not a fresh profile, not headless Chromium), Qt exposes DevTools when
  `QTWEBENGINE_REMOTE_DEBUGGING=<port>` is in the environment; the desktop shell copies every key
  from `~/.config/jawnos/qt.env` before Qt WebEngine starts (`desktop/jawnos_desktop/gpu.py`), so
  `QTWEBENGINE_REMOTE_DEBUGGING=9222` there (then restart the desktop app) makes
  `http://127.0.0.1:9222/json/list` list the live Manager page. `scripts/desktop_webui_probe.js
  <port>` attaches read-only over CDP and prints the page's title/URL/readyState, node count,
  start menu, `window.JawnDesktop`/bridge markers, visible text, the page's `webuiDiag` console
  ring, storage summary and videos (`--expr` for one JS question, `--screenshot FILE` opt-in);
  no picture is taken unless asked. The `desktop-webui-diagnostics` skill orders the access
  paths: `webui` mode `dom`/`live` snapshot, Qt DevTools port, the Qt probe
  (`qa/ui/webkit_probe.py`), headless Chromium probe, and `screen` as the last resort. The QA UI probes share one judge
  (`qa/lib/Oracle.pm`, jawn-oracle), and the jawn-web probe
  (`engine/crates/jawn-web/examples/oracle_probe.rs`) emits the same report;
  `qa/ui/NOTES.md` lists the keys. Cross-engine parity is
  `qa/ui/oracle_parity.pl` (the same fixture in jawn-web, Chromium and Qt
  WebEngine, one verdict). `Oracle::judge` also turns optional `help`/`palette`
  facts (emitted by the Chromium, Qt and jawn-web probes) into
  `copy_help_bloat`, `visual_flat_palette`, `low_contrast` and
  `focus_not_visible`; the `charm` fixture covers them and all three engines
  agree. `qa/ui/oracle_baselines.pl --engine chromium|qtwebengine` records and
  checks per-engine baselines (`qa/ui/baselines/*.json`), with `--url` for a
  live page; `--notify-url`/`--notify-cookie` (or `JAWNOS_ORACLE_NOTIFY_URL`)
  opt a run into pushing findings to the charm review dialog.
- **Engine build time.** `engine/Cargo.toml` sets `[profile.release] incremental = true`, so one-file edit to `jawn-web` recompiles its own codegen (a few seconds, not the whole crate). The dependency-free base (runtime seam, hardening, pins/digest, watchdog, containment, rejections) is its own small crate `engine/crates/jawn-web-core`, re-exported by `jawn-web/src/lib.rs`; the text layer is `engine/crates/jawn-web-text`, the network/storage/policy layer is `engine/crates/jawn-web-net` and the independent browser-feature leaves (WebAudio, media, WebRTC, clipboard, IndexedDB) are `engine/crates/jawn-web-leaf`, the DOM/style/layout/paint layer is `engine/crates/jawn-web-dom`, the accessibility tree and AT-SPI bridge are `engine/crates/jawn-web-a11y`, the timer/frame queue with the WebGL shim are `engine/crates/jawn-web-shims`, and the Page host spine (the live `Page`, DOM/jQuery wiring, scripts/modules/dynamic assets, permissions, route bridge, backend selection and content-process sandbox) is `engine/crates/jawn-web-host`, all re-exported at `jawn-web/src/lib.rs`. `jawn-web` is the public facade crate and keeps the host binaries, examples and integration tests.
- **Engine crates and versions.** The video and audio engines are split the same way: `engine/crates/jawn-video-core` holds the dependency-free frame graph (frames, effects, context, geometry, timeline, sources/sinks, camera, publishing, hardware encode, tool-backed codecs) and `jawn-video` re-exports it at its crate root while keeping the opt-in `gst`/`remote`/`serve`/`vision` layers; `engine/crates/jawn-audio-core` holds the protocol/auth/session/device/WAV/backend base and `engine/crates/jawn-audio-dsp` the graph/effects/mixer/plan/reverb layer, both re-exported by `jawn-audio`. Each engine carries its build's version number: `build_engine.pl`/`build_video.pl` watch the new crates for `--if-stale`, the build scripts stamp the repository `VERSION` into `ENGINE_VERSION`, and `jawn-audio --version` / `jawn-video --version` print it. Each staged binary also gets a `.update` sidecar beside it (the web host's manifest shape: `version=`, `channel=`, `sha256=`, `artifact=` and `size=`, channel from `JAWN_AUDIO_CHANNEL`/`JAWN_VIDEO_CHANNEL`, default `working`).
