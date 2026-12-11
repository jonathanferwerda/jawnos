# Refresh roadmap — fewer shipped updates need a page refresh

> **Entry point:** `docs/roadmap.md`. This is the client half of the no-restart update work:
> `docs/AGENTS-restart.md` owns *when* a landing restarts the tree and how a connected page follows
> it; this file owns *how few landings still make a page refresh*, and how that number is kept down.

**Status:** opened 2026-12-10 · **Stages 0–3 and the protection gate landed** at v0.1.5278 · next: Stage 4.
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

## Current replay (v0.1.5279)

Last 1,000 non-merge commits on `origin/working`, each landing classified through **today's**
file→bucket map (`@manager_bundle_files`, `%manager_app_scripts`, `@manager_layout_files`,
and the shell list below). Re-run `perl scripts/refresh_rate.pl --count 1000` for the current tip.

| Measure | Count | Share |
|---|---:|---:|
| Product landings | 845 | — |
| …touch any JS or the shell (would reload today) | 395 | 46.7% |
| …asset-only landings | 116 | 13.7% |
| **…of those, shell-attributable (the floor)** | **15** | **1.78% of product, 12.9% of asset-only** |

The rolling window still carries commits the moves make obsolete. The replay classifies a changed
path through today's map, so the old assistant/companion commits still read as shell, and the four
Stage 3 display/printer/console commits now have unowned old paths (`other_js`, which is still
marginal). Two shell-refactor landings (`v0.1.5242`, `v0.1.5273`) are in the window as well. They age
out; the **forward floor after Stage 3 is 4 (0.47%)**. The opening baseline at v0.1.5230 was
843 / 104 / 13 (1.54%); the replay has since added `chunks`, excluded non-runtime
`public/icons/sets/build.js`, and absorbed the Stage 2/3 landings, so the windows are not directly
comparable. Re-run the script rather than quoting a stale window.

## What remains of the floor

At the opening baseline the floor was 13. Stage 2 removed five app-logic commits (three assistant,
two companion). Stage 3 removed four (two `backgroundprinter`, one `printer_common`, one console).
The remaining four are:

| Group | Commits | Evidence |
|---|---:|---|
| `universal/04_padlock_prompts_approvals.js` — locked-page poll | 1 | `b9c0dd414` |
| `windows/02_fit.js` + `00_store.js` — stored-shell drag, pile snap | 2 | `ec23efce3`, `9b8846433` |
| `windows/06_emerge.js` + `07_prefetch.js` — prefetch header offset | 1 | `2cdaaaac4` |

One is the locked page; the other three are genuine window-manager behaviour. Stage 4 takes the
padlock; Stage 5 the window-manager three.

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

## Stages

Each stage is its own landing with its own gate. The floor column replays the same 1,000 non-merge
commits with that stage present.

| Stage | Change | Key paths | Floor | Rate |
|---|---|---|---:|---:|
| **0** | **Measure** — **done**: `scripts/refresh_rate.pl` (replay, `--json`), wired like the other audits; baseline pinned by `t/1217-refresh-rate.t` | new script + `t/` | 13 | 1.54% |
| **1** | **Widget/chunk contract** — **done**: `public/js/manager/widget_host.js` and the `widgets` revision part separate from `js`, so a widget edit swaps instead of reloading | `public/js/manager/widget_host.js`, `lib/JawnOS/Domain/Generate.pm` (`%ASSET_PART`) | 13 | 1.55% |
| **2** | **Done** — classic chunk swap (`jawnosChunkRegister`/`jawnosChunkMount`, the `chunks` part), the companion hooks out of `taskbar.js`/`windows/03_stack.js`, and the assistant conversation in `public/js/chunks/assistant.js` | `public/js/chunks/assistant.js`, `public/js/manager/widget_host.js`, `taskbar.js`, `windows/03_stack.js`, `thejawn_companion.js`, `lib/JawnOS/Manager/Core1_tables_hooks.pm` | 8 | 0.95% |
| **3** | **Done** — `backgroundprinter`/`printer_common` moved into the `displaypaint` swappable chunk (the two boot values stay in `printer_state.js`), and the console router moved to `public/js/chunks/console_router.js`, loaded on the first command | `public/js/chunks/backgroundprinter.js`, `public/js/chunks/printer_common.js`, `public/js/manager/printer_state.js`, `public/js/chunks/console_router.js`, `websocket/01_message_handler.js` | 4 | 0.48% |
| **4** | Padlock poll to a locked-page module | `universal/04_padlock_prompts_approvals.js` | 3 | **0.36%** |
| **5** | Window-manager tuning: emerge/prefetch header offset and pile-snap geometry to CSS/config; the stored-shell drag rebuild becomes a swappable module or a data rule | `windows/02_fit.js`, `00_store.js`, `06_emerge.js`, `07_prefetch.js` | **0** | **0%** |
| **6** | **Gate done** — shell-purity test `t/1220-shell-purity.t` (shell files may not reference app symbols outside `%ALLOWED`); the rate report on a Configure → System cadence remains | new `t/`, Configure → System card | 0 stays 0 | — |
| **7** | Backstop: state-preserving shell reload — serialize desk, windows, scroll and focus, reload, restore — so a change that genuinely must touch the shell reads as a repaint, not a lost session | `public/js/manager/windows/*` | — | — |

**The target is reached at Stage 5**: replay floor 0, i.e. `<0.1%` literally (zero events per 1,000).
Stage 6 is what keeps it there; Stage 7 is the safety net for a change that cannot be avoided.

Stage 2 landed in v0.1.5241 (chunk swap), v0.1.5242 (companion hooks) and v0.1.5258 (assistant
chunk); the replay corrections landed in v0.1.5244 and v0.1.5259. The safety work landed in
v0.1.5269 (assistant clip teardown), v0.1.5270/v0.1.5272 (shell-purity gate), v0.1.5273 (console
chunk) and v0.1.5278 (display paint chunk).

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
  fixed and not allowlisted. Tightening the grouped allowances to exact symbols is a later, optional
  maintenance step.
- **Rate report.** `scripts/refresh_rate.pl` prints the rolling rate and names the landings that
  counted, `--json` for the machine form, so Configure → System can show it beside the other audits.
  A report, not a hard gate: history cannot be re-litigated, and a flaky gate is worse than no gate.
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
  windows, and never accept a single landing as proof.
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

## Open questions

1. Does `<0.1%` count restart-required landings? If it does, the target needs a server hot-swap and
   this roadmap cannot deliver it. (Assumed: no, per the metric above.)
2. Does the Stage 7 state-preserving shell reload count as a refresh? It is a `location.reload()` under
   the hood. (Assumed: yes it counts, so Stage 7 is a backstop, not a way to hit the target.)
3. Should `/js/music.js` be split as part of this roadmap or as its own work? It is the largest churn
   source (83 landings/1,000) but it is core and boot-critical, so it never appears in the floor.
