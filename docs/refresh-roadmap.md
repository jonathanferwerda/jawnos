# Refresh roadmap — fewer shipped updates need a page refresh

> **Entry point:** `docs/roadmap.md`. This is the client half of the no-restart update work:
> `docs/AGENTS-restart.md` owns *when* a landing restarts the tree and how a connected page follows
> it; this file owns *how few landings still make a page refresh*, and how that number is kept down.

**Status:** opened 2026-12-10 · **Stages 0–6 landed** · **target reached going forward; the rolling window is aging out.**
**One line:** fewer than **0.1%** of shipped product landings cause a page refresh that a restart
did not already require.

## The metric, agreed before the stages

- **Product landing** — a non-merge commit that touches runtime code (`.js`, `.css`, `.ep`, `.pl`,
  `.pm`, `jawn`). Docs/test-only commits are out.
- **Marginal refresh** — a product landing where an open page had to reload *because of client
  code*, and **no restart was required** (no `.pl`/`.pm`/`jawn` in the landing). A restart is not
  counted: it reloads the tab anyway, and `docs/AGENTS-restart.md` owns that path.
- **Rate** = marginal refreshes ÷ product landings, replayed over the rolling last **1,000** non-merge
  commits (with the product landings inside them), with the last **3,000** beside it. `--count N` is that
  commit window, not N product landings. The long window matters: one event in 1,000 commits is already
  0.12%, so `<0.1%` means **zero** in the short window and at most **two** in 3,000.
- If a restart were counted as a refresh, the floor would be **87%** (share of product landings that
  touch `.pl`/`.pm`), and no client refactor could move it. That is a server question, not this one.

### Two instruments, not one

| Instrument | Answers | Where |
|---|---|---|
| **Landing replay** | what the architecture *would allow* — classify each landing's changed paths and ask whether a refresh was unavoidable | `scripts/refresh_rate.pl` (**Stage 0, done**) |
| **Refresh probe** | what a device *actually did* — which page reloaded, and why, over days | `perl scripts/tools/refresh-probe.pl --report`, browser half `public/js/probe/refresh-probe.js` |

The probe already exists (v0.1.5230). The replay is the planning number used below; the probe is the
ground truth the stages must not contradict.

## Current replay (v0.1.5290)

Last 1,000 non-merge commits on `origin/working`, each landing classified through **today's**
file→bucket map (`@manager_bundle_files`, `%manager_app_scripts`, `@manager_layout_files`,
and the shell list below). Re-run `perl scripts/refresh_rate.pl --count 1000` for the current tip.

| Measure | Count | Share |
|---|---:|---:|
| Product landings | 847 | — |
| …touch any JS or the shell (would reload today) | 394 | 46.5% |
| …asset-only landings | 117 | 13.8% |
| **…of those, shell-attributable (the floor)** | **15** | **1.77% of product, 12.8% of asset-only** |

The rolling window still carries commits the moves make obsolete. The replay classifies a changed
path through today's map, so the old assistant/companion commits still read as shell, the four
Stage 3 display/printer/console commits now have unowned old paths (`other_js`, still marginal),
and the Stage 4/5 refactor landings themselves touch shell files. They age out. **The forward floor
after Stage 5 is 0.** The opening baseline at v0.1.5230 was 843 / 104 / 13 (1.54%); the replay has
since added `chunks`, excluded non-runtime `public/icons/sets/build.js`, and absorbed the Stage 2–5
landings, so the windows are not directly comparable. Re-run the script rather than quoting a stale
window.

## What remains of the floor

The forward floor is **zero**. Stage 4 moved the manager's padlock poll and prompt into
`public/js/chunks/padlock.js` (the shared confirm/sign helpers stay universal in
`06_biometric_unlock.js`; the locked page keeps its own single 5 s poll), so a padlock-poll edit
swaps. Stage 5 turned the window-manager floor tuning into data: `jawnosWindowTune` and
`jawnosWindowTuneText` read CSS custom properties from `public/css/manager.css`, the stored-shell
drag reads `data-stored-shell`, and the pile-snap mode is a data value. The three window files
remain shell, so a behaviour change there still reloads; a geometry, timing, offset or z-index
change is a stylesheet edit applied in place.

| Closed group | Stage | Resolution |
|---|---|---|
| Padlock poll/prompt | 4 | `public/js/chunks/padlock.js`; the locked page's single 5 s poll is unchanged |
| Stored-shell drag, pile snap | 5 | `data-stored-shell`; `--window_pile_snap`; CSS snap/click/drag timings |
| Emerge/prefetch header offset | 5 | `--window_emerge_header_gap`; CSS prefetch wait/retry |

## Mechanisms

1. **Widget/chunk contract** — `mount`/`destroy`/optional `getState`/`setState` plus a tracked `ctx`
   (`on`, `listen`, `interval`, `timeout`, `raf`, `observe`, `abort`, `dispose`). Without it, moving
   code from core to a chunk only delays the load: the chunk edit still forces a reload.
2. **Classic chunk swap** — a chunk under `public/js/chunks/` registers a factory with
   `jawnosChunkRegister`; `jawnosChunkMount` fetches and syntax-checks the new script, tears the old
   instance down, executes the new one, and mounts it. The `chunks` revision part is separate from
   `js`, so a chunk edit swaps instead of reloading (`public/js/manager/widget_host.js`,
   `public/js/manager/lazy.js`).
3. **Extraction** — app logic leaves core *and* leaves shell files. Core churn moves to swappable
   chunks; shell churn disappears into the owning feature.
4. **Shell extension points** — the registry pattern the tree already uses (`jawnosAppTeardown` in
   `public/js/manager/windows/03_stack.js:197`, plus the layer and search-capsule hooks added in
   Stage 2). The shell exposes a hook; the feature owns the code.
5. **Data-driven shell tuning** — geometry, offsets and thresholds move to CSS variables or settings,
   so a tuning change lands as CSS (already applied in place) instead of JS.
6. **The gate** — a test that fails when a shell file grows a reference to app logic, and a rate
   report that makes the number visible on a cadence.
7. **A pinned page** — the IDE's **Detach** holds the build the page loaded: a script or shell move
   waits as the press-to-update note even on a hidden tab, while CSS, templates, widgets and chunks
   still land. It changes no landing's classification, but it keeps a review session on `working`
   stable, so the probe sees a wait rather than a refresh.

## Stages

Each stage is its own landing with its own gate. The floor column replays the same 1,000 non-merge
commits with that stage present.

| Stage | Change | Key paths | Floor | Rate |
|---|---|---|---:|---:|
| **0** | **Measure** — **done**: `scripts/refresh_rate.pl` (replay, `--json`), wired like the other audits; baseline pinned by `t/1217-refresh-rate.t` | new script + `t/` | 13 | 1.54% |
| **1** | **Widget/chunk contract** — **done**: `public/js/manager/widget_host.js` and the `widgets` revision part separate from `js`, so a widget edit swaps instead of reloading | `public/js/manager/widget_host.js`, `lib/JawnOS/Domain/Generate.pm` (`%ASSET_PART`) | 13 | 1.55% |
| **2** | **Done** — classic chunk swap (`jawnosChunkRegister`/`jawnosChunkMount`, the `chunks` part), the companion hooks out of `taskbar.js`/`windows/03_stack.js`, and the assistant conversation in `public/js/chunks/assistant.js` | `public/js/chunks/assistant.js`, `public/js/manager/widget_host.js`, `taskbar.js`, `windows/03_stack.js`, `thejawn_companion.js`, `lib/JawnOS/Manager/Core1_tables_hooks.pm` | 8 | 0.95% |
| **3** | **Done** — `backgroundprinter`/`printer_common` moved into the `displaypaint` swappable chunk (the two boot values stay in `printer_state.js`), and the console router moved to `public/js/chunks/console_router.js`, loaded on the first command | `public/js/chunks/backgroundprinter.js`, `public/js/chunks/printer_common.js`, `public/js/manager/printer_state.js`, `public/js/chunks/console_router.js`, `websocket/01_message_handler.js` | 4 | 0.48% |
| **4** | **Done** — the manager padlock poll and prompt moved to `public/js/chunks/padlock.js`; the shared confirm/sign helpers stay universal in `06_biometric_unlock.js`; the locked page's single 5 s poll is unchanged | `public/js/chunks/padlock.js`, `public/js/universal/03_unlock_requests_media_locks.js`, `public/js/universal/06_biometric_unlock.js`, `public/js/manager/manager.js` | 3 | 0.36% |
| **5** | **Done** — `jawnosWindowTune`/`jawnosWindowTuneText` read CSS custom properties in `public/css/manager.css`; the stored-shell drag reads `data-stored-shell`; pile-snap mode is data; prefetch/emerge timing and offset are CSS. The window parts also carry the compositor page-window control helper (`jawnosPageWindowAction`), which is not a refresh concern | `public/css/manager.css`, `public/js/manager/windows.js`, `windows/02_fit.js`, `00_store.js`, `06_emerge.js`, `07_prefetch.js` | **0** | **0%** |
| **6** | **Done** — shell-purity test `t/1220-shell-purity.t`, and the rate report on a Configure → System cadence: Butler/cadence/off, Run report now, banked per machine (`lib/JawnOS/Domain/RefreshRate.pm`, `t/1224-refresh-rate-audit.t`) | `lib/JawnOS/Domain/RefreshRate.pm`, `templates/configure/system_setting_list.html.ep`, `public/js/manager/configure/14_guide_audit.js` | 0 stays 0 | — |
| **7** | Backstop: state-preserving shell reload — serialize desk, windows, scroll and focus, reload, restore — so a change that genuinely must touch the shell reads as a repaint, not a lost session | `public/js/manager/windows/*` | — | — |

**The target is reached from v0.1.5290**: the forward floor is 0, i.e. `<0.1%` literally (zero
events per 1,000). The rolling replay will show the drop as the obsolete Stage 2/3 commits and the
Stage 4/5 refactor landings age out. Stage 6 keeps it there; Stage 7 is the backstop for a change
that cannot be avoided.

Stage 2 landed in v0.1.5241 (chunk swap), v0.1.5242 (companion hooks) and v0.1.5258 (assistant
chunk); the replay corrections landed in v0.1.5244 and v0.1.5259. The safety work landed in
v0.1.5269 (assistant clip teardown), v0.1.5270/v0.1.5272 (shell-purity gate), v0.1.5273 (console
chunk) and v0.1.5278 (display paint chunk). Stages 4 and 5 landed in v0.1.5288 (padlock chunk) and
v0.1.5290 (window tuning); the final test-rename and roadmap landing is the one that carries this
sentence.

## The shell boundary

These entries are the floor. An asset-only landing touching one of them *is* a refresh, so app logic
must never be introduced into them again:

`/js/universal.js` (+ `universal/`) · `/js/manager/lazy.js` · `stored.js` · `screen_sources.js` ·
`game_session.js` · `keyboard.js` (+ `keyboard/01_side_dock.js`) · `remote_input.js` ·
`text_editor_variables.js` · `texture.js` · `dialog.js` · `manager.js` · `windows.js` (+ `windows/`) ·
`printer_state.js` · `taskbar*.js` · `notifications_toast.js` ·
`shell_layout.js` · `shell_workspaces.js` · `window_share_host.js` · `/js/pm.js` · `desk.js` ·
`websocket.js` (+ `websocket/`) · `clothesline.js` · `soft_keyboard.js` (+ `soft_keyboard/`) ·
`templates/layouts/manager.html.ep`

`public/js/widgets/` and `public/js/chunks/` are the swappable paths: their files are excluded from
the `js` part and a change there is not a refresh. Everything else in the core bundle is a candidate
for extraction — `/js/music.js` at 722 KB and 83 landings/1,000 is the largest single one — and every
app entry already has a home in `%manager_app_scripts` / `%manager_app_entry`
(`lib/JawnOS/Manager/Core1_tables_hooks.pm:255,303`).

## Prevention, in detail

- **Shell-purity test.** `t/1220-shell-purity.t` (landed v0.1.5270, renamed in v0.1.5272) scans
  the shell list for app-symbol identifiers and DOM selectors, with an explicit `%ALLOWED` map of
  existing shell responsibilities and a one-line reason each. It fails naming `file:line`; the two
  original offenders (`thejawnCompanion*` in `taskbar.js`, `.assistant_view` in `windowStacker`) are
  fixed and not allowlisted. The message-handler row also permits the guarded `ideClaimsPushed` pass-through now that the claim board lives in the IDE's Claims mode. Tightening the grouped allowances to exact symbols is a later, optional
  maintenance step.
- **Rate report.** `scripts/refresh_rate.pl` prints the rolling rate and names the landings that
  counted, `--json` for the machine form. Configure → System runs it on a cadence
  (`lib/JawnOS/Domain/RefreshRate.pm`), banks the report per machine and has a Run report now
  button. A report, not a hard gate: history cannot be re-litigated, and a flaky gate is worse than
  no gate.
- **Registry, not calls.** When shell code must reach into a feature, prefer a registered hook (the
  `jawnosAppTeardown` shape) so the next change to that feature never touches the shell.

## Not in scope

- **Server-side hot reload.** 87% of product landings touch Perl; the restart — and the reload it
  implies — is `docs/AGENTS-restart.md`'s territory.
- **Converting the classic bundle to ES modules.** `templates/layouts/manager.html.ep` renders inline
  handlers and `windowMaker`-style globals, and terser is deliberately run without mangling
  (`lib/JawnOS/Manager/Core1_tables_hooks.pm:393`). The widget/chunk contract applies to new and
  extracted code, not to the 68-entry core wholesale.
- **Hot-swapping the window cascade.** Stage 5 prefers data-driven tuning; making the stack/fit logic
  itself swappable is the risky fallback, not the plan.

## Risks

- The floor is small integers: one event moves the 1,000-window rate by 0.12%. Always report both
  windows, and never accept a single landing as proof. The forward floor is 0, but the rolling
  window will keep showing the obsolete Stage 2–5 commits until they age out.
- The padlock's shared confirm/sign helpers remain in `public/js/universal/06_biometric_unlock.js`;
  a change there is still a universal/shell reload. The manager poll and prompt are in the chunk.
- The three window files remain shell: a new *behaviour* change still reloads; only geometry, timing,
  offsets and z-index tuning is now a CSS/data edit.
- Extraction changes boot order. Every moved app needs its `%manager_app_entry` stub, an audit for
  inline `onclick` callers, and its tests run through `perl scripts/tests_for.pl <files> --run`.
- The replay is an upper bound on what the architecture allows, not what a device sees. The probe must
  agree; if it reports reloads the replay says are impossible, the bucket map is wrong, not the probe.
- The assistant clip teardown now stops an `.assistant_view`-owned clip from the chunk's `destroy`
  (v0.1.5269). A swap during a live turn discards that utterance by design (`discard=true`); the
  person keeps the thread but loses the sentence in flight.
- The display/paint chunk now loads before the layout printers run. A new standalone page that loads
  `/js/manager/bundle.js` must stamp `jawnos_app_scripts` (the manager layout and the printer widget
  do); the desk also pays one extra post-ready request for its wallpaper/rail fallback.
- The first console command after a page load costs one fetch/compile/inject; if that request fails,
  the command is logged and dropped rather than breaking the socket handler.
- The assistant chunk is mounted at ready because the manager layout always ships the hidden
  associate shell. It is out of core and swappable, but not strictly lazy; a core trigger for the
  `#assistant` button and the agents-list double-click would make it lazy.
- The replay recognises runtime JS by the hard-coded `public/js/` prefix. A runtime script served
  from another `public/` path would be treated as a non-runtime asset and under-counted.

- **Taskbar clock visibility is CSS/data, not a computed-style probe.** `jawnosClockInTaskbar()` reads the
  taskbar's `position="hidden"` attribute, inline `display: none` and the `host_native_coordinator` marker
  instead of `$('#taskbar').is(':visible')`, so the shared 1 Hz desk/taskbar tick no longer triggers
  `getComputedStyle` on jawn-web (t/167).

- **Empty-desk timer ticks use native DOM pre-checks.** `jawnosWindowVisibilitySweep` skips jQuery when
  `document.querySelector('.wind')` is absent, `jawnosLocalBiometricAuto` returns before its 600 ms tick
  when no `.padlock_frame`/`#locked_screen` exists, `jawnosDurationTick` exits when no duration readout
  exists, and `calculator()`'s desk branch only calls `deskShow()` when the desk is not already visible;
  `jawnosClockShow` skips the added-taskbar query when only the primary bar exists (t/167, t/1613,
  t/1222, t/1210). `windowBackgroundAdjuster` and `jawnosTaskbarCheapStamp` also guard
their jQuery loops with native `document.querySelectorAll`/`getElementsByClassName` (t/1226).

## Open questions

1. Does `<0.1%` count restart-required landings? If it does, the target needs a server hot-swap and
   this roadmap cannot deliver it. (Assumed: no, per the metric above.)
2. Does the Stage 7 state-preserving shell reload count as a refresh? It is a `location.reload()` under
   the hood. (Assumed: yes it counts, so Stage 7 is a backstop, not a way to hit the target.)
3. Should `/js/music.js` be split as part of this roadmap or as its own work? It is the largest churn
   source (83 landings/1,000) but it is core and boot-critical, so it never appears in the floor.
