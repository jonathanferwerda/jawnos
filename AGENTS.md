# AGENTS.md — JawnOS map

A low-token index of where things live. Read this before searching, then search narrowly. Keep it short.

> Deep reference (data model, store/mail flows, firmware, history) lives in `docs/AGENTS-notes.md`.
> The notes are **gitignored — never commit them** (they carry fixtures and a login token). This map
> is tracked and published; it names files, never credentials.

---

## Worktree per task

Every source write — edit, new file, delete — happens in a worktree; the primary checkout is
read-only for agents, even a lone one. Make one before the first edit —
`git -C ~/jawnos worktree add .worktrees/<task> -b agent/<task> origin/working` — then work in it.

## Look it up — do not grep for it

Two commands read the tree's test-checked indexes, and a third ranks code by meaning. **Reach for
them before `grep`** — a grep answers
"this string appears here", not "this is where that lives".

- `perl scripts/where.pl <name>` — one line, `file:line`: a Manager helper, a domain sub, a route
action (`action_7408`), a route path (`/manager/pen`, including one a service registers), a help topic
by name, a JavaScript, firmware, or a Perl declaration anywhere in `lib/`, `perl/` or `scripts/`, or a
file (its topics). A miss prints its mention lines with their text, and up to three `near` names. A
`--topics`/`--tools` pattern that matches nothing says so and exits 1. A JS/firmware declaration comes with its body
(`--body`); `--outline FILE`
lists declarations as `line<TAB>kind name`.
`--topics`/`--tools` list the help registry/probe shelf (PATTERN narrows), `--tech <app>` prints the technical brief
(routes compressed as `/a{b,c}`; `--routes` expands them). After you act on a hit,
report it: `where.pl --report <name> right --at path:line`; if it was wrong,
`wrong --at path:line --found path:line`; if it missed, `miss --found path:line` (a report must say
what did work). `perl scripts/where_audit.pl` turns those rows and misses into a maintenance brief;
Configure → System runs it on a cadence or on demand (Butler on pauses the schedule, not the ledger).
- `perl scripts/agent_help.pl <app>` — what an app is made of: sources, the routes that reach it,
the tables and settings it touches, the tests that claim its files, and its own comments. `--schema`
or `--schema=<table>` gives every column, its type, the indexes and the apps that use the table.
- `perl scripts/code_index.pl --query "<words>"` — rank source symbols by meaning with the local
code index (`granite-embedding:278m`), printing `path:start-end kind name`; use it when you cannot
name the symbol. `--report` shows the chunk count, model and indexed commit. The index rebuilds
itself after a landing; the Coding agent's `semantic` tool (Plat → QA) reads the same index.
- **`grep` is for what the indexes cannot know**: free text, a string literal, a comment, a value that
  is not a name. Everything else has a faster, correct answer above. If the locator is not helpful for
  something you needed, make it better in the same change — every agent reads it, so keep its
  `file:line` output and `t/96`/`t/93` green.

The indexes are pinned by `t/54` (helpers), `t/58` (routes), `t/91` (domain subs), `t/11` (help),
`t/99` (untested files), and the code index by `t/1229`/`t/1231`: a stale index fails the push.

---

## Credentials

SSH host/user/password pairs live in `.secrets/ssh.txt` (gitignored, `chmod 600`). Key auth
(`~/.ssh/id_ed25519`) works on all four hosts on port **8022**, not 22. Prefer the key; passwords are
fallback only. Never copy credentials into a commit, a log, or a tracked file.

---

## RULE 1 — Stop and ask after 3 attempts

If you cannot find a file (or the right place for one) after **3 attempts** (searches, globs, path
guesses), **STOP**. Do not keep grepping, globbing, or invent paths. Report what you tried and ask the
user for the exact file/folder/name. A wrong guess costs far more tokens than a question.

---

## Run & restart

- **Entry:** `./jawn` → `President.pl` in a PTY → workers keyed by `$ENV{PURPOSE}` (`manager`,
  `websocket`, …) running `Manager.pl`, `Websocket.pl`.
- **Log:** `~/manager.log`. **DB:** `./database/jawnos.db` (SQLite, WAL) — the live house DB; query that
  one, never another file that looks like a database.
- **Restart:** `perl scripts/restart.pl --reason "v<version> - <summary>"` — it asks the master over
  `~/.president/control` and waits for the verdict: 0 accepted, 1 refused (report names the file),
  2 no master / no answer, 3 no verdict. `--status` shows what the master is doing; `--verify` runs the
  guard and changes nothing. Never start `./jawn` yourself; never leave a detached process.
- **Restart needed?** `.ep` **no** (mtime checked per request) · `.pl` **yes**
  (`perl -c perl/Manager.pl` first) · `public/js/*.js` **no** (static assets revalidate; the bundle
  rebuilds from mtimes).
- **Engines:** a source change does not rebuild the staged `perl/audio/jawn-audio` or
  `perl/video/jawn-video`. `scripts/build_engine.pl --if-stale` and `scripts/build_video.pl --if-stale`
  run after a pull (the git watcher, before its restart) and before each supervisor spawns a child;
  President starts the audio supervisor on a Linux machine with a sound card and a Rust toolchain, and
  the video supervisor on a machine with a Rust toolchain (no sound card), even before the first build.
  A no-cargo machine keeps the old binary; both engines stay optional.
- **Docker:** `docker compose up -d --build` runs this same tree from `Dockerfile`; the entry point
  seeds `config.json` and the database on first boot. Ports, volumes and what is deliberately absent
  (desktop app, firmware, SSH, hardware passthrough): `docs/docker.md`. The nightly smoke
  (`qa/docker/smoke.sh`, `jawnos-qa-docker.timer` at 04:30) builds HEAD, runs it loopback-only and
  removes its volumes: testing only, and a missing Docker is a skip.
- **Packages:** `qa/installers/run.sh` (`jawnos-qa-installers.timer`, 03:45) checks CPAN, Debian, Arch
  and the Android SDK index still offer what we install, and fetches a newer build-tools/NDK.
  `missing` fails; `STRICT=1` also fails `outdated`.
- **Install updates:** `perl scripts/install_update.pl --check|--plan|--build --yes` covers
  android, windows (dispatches the `windows-release` workflow), linux, mkosi, gou and docker;
  the pins and commands are `installer/targets.json`, the runbook is `docs/install-updates.md`.
- **Tests:** the scoped picker is the gate while iterating **and** before a commit —
  `perl scripts/tests_for.pl --staged --run` (or `scripts/tools/test-suite.sh`, which runs the picker;
  `--full` for the full non-nightly suite, `--nightly` to add hardware tests). The full suite,
  `perl scripts/run_tests.pl`, is the landing/release gate; it skips `# suite: nightly` tests
  (name one file to run it anyway), which the nightly `perl qa/run.pl --profile full` runs with
  `$HOME/.cargo/bin` on PATH. Never bare `prove -l t`. Next to that, `tests_for.pl <paths>` answers
  "which tests observe this?" — **`docs/`, a `.md` and `LICENSE` observe nothing**, so a docs or
  roadmap change runs no test at all (it prints "no test needs to run for this change").
- Master plumbing, verify manifest, restart record, socket rules: `docs/AGENTS-restart.md`.

## Many agents at once

Branch from `origin/working` and queue it with `scripts/land_enqueue.pl --trunk working --wait`
— sole agent or not: agents never land on `main` or `testing`. The promoter
(`scripts/land_promote.pl`) moves `working` to `testing` daily and `testing` to `main` on a release;
a test machine can follow `testing` in Dev → Update branch. **Never run `scripts/agent_land.pl`** — it pushes `main` directly,
bypassing the queue and the coordinator, and holding the shared landing lock starves every
queued ticket — **unless the human owner has explicitly expressed permission for that specific
landing**, and then only with `--owner-permission` (the script refuses without the flag; a
`--dry-run` plan is the one exception, as it changes nothing). Sole agent? The worktree rule still holds —
and the queue does too: queueing works for a sole agent, the coordinator drains
even when the box looks quiet, and `agent_land` needs the owner's express word
(`perl ~/jawnos/scripts/agent_land.pl --owner-permission`, only when the owner has explicitly
expressed permission for that landing), not your judgement that the coast is clear. No expressed
permission, no `agent_land`, however lone you believe you are. The pre-push hook refuses a `main` or
`testing` push neither tool marked. The primary-checkout recipe is the human owner's. Never push or restart
by hand. Doc: `docs/AGENTS-concurrency.md`.

## Crash-resilient agent work

One thread = one task; checkpoint in `.shots/AGENT-CHECKPOINT.md`. Rules: `docs/AGENTS-agent-work.md`.

## Web interface

- **Test the WebUI in the real desktop view.** Desktop is **Qt WebEngine (Chromium)**; Browse and the
  session bar are Qt too. Headless Chromium does not prove it. See `docs/AGENTS-web.md`.
- Log in with a ticket URL: `https://127.0.0.1:3000/box_office/<uuid>?s=<token>` (`.shots/ticket.txt`);
  it mints the `president` cookie and redirects to `/manager` on `working_port` (`config.json`).
- curl: `https://127.0.0.1:3000 -k`. Headless command and CDP notes: `docs/AGENTS-web.md`.
- **Lost on a page?** Press **Alt+Shift+L** (or Help's **Labels** button) to name every control on the
  front window and the desktop around it. A label takes a press: clicking one opens that control's
  Help topic, while the page works underneath everywhere else, and the labels follow the window in
  front. Code: `public/js/manager/help/05_labels.js`.

## App releases (the APK store)

Built APKs are staged in `releases/` (gitignored). `perl scripts/app_build.pl` bumps the app repo's
versionCode/versionName and stages the next one; `perl scripts/app_publish.pl` uploads the newest staged
APK **and** a matching `app_release.json` — **a staged build never reaches GitHub** — so build **and**
publish. Bump `versionCode` per release in `~/jawnos-app/termux-app/AGENTS.md`.
Staging names, the `GET /manager/app_release` bytes and the sync: `docs/AGENTS-app-releases.md`.

## Firmware / OTA (stage every build)

The manager serves firmware from **hardwired paths**, not `.pio/build/` — an unstaged build means an OTA
sends the previous firmware. For a firmware change, do it once:
`perl scripts/stage_firmware.pl --build --bump --target <board> --from origin/working`, run before you commit. `--bump` takes
the board's patch bump before the build and the lander keeps that number, so the image is built at the
version that lands; `--target` keeps a watch change from rebuilding or restaging the deck and the Pico.
ESP32 boards take the `.bin` picked from `.pio/build/<env>/`. Paths, the LittleFS split, `@targets`
and LoRaWAN: `docs/AGENTS-firmware.md`.

## Phone reception (screened calls)

A screened call is answered by the app and carried over Bluetooth to a gateway
machine that plays the house's prompts and records the caller's name. Working audio setup (PipeWire's
virtual handset, settings, limits): `docs/reception.md`; code: `lib/JawnOS/Sco/`, `perl/Sco.pl`,
`perl/Reception.pl`, `perl/sco/sco_helper.c`.

## Languages and translation

JawnOS ships English plus fifteen interface languages (listed in `language.pl`); core labels have
hand-written translations for all sixteen, everything else is translated **on demand**. Make text
translatable in the same change:

- Perl/templates: `subs::lang('key')` for a core label, `subs::ui('English text')` for a sentence; JS:
  `jawnosT('English text')`. A **new core label** gets a key in `language.pl` in **all sixteen**
  languages; help text goes in the help topic (translated on demand).
- **Names accept every printable character.** Use `subs::path_name()` for a filesystem component,
  `subs::html_name()`/`http_name()` for a DOM id/class or URL — never concatenate `$app` into a path
  without it.
- A button/hint rename updates the help topic; `translate.js` only swaps exact text and the
  `hint`/`placeholder`/`title`/`alt`/`aria-label` attributes, so dynamic labels need `jawnosT`/`subs::ui`.
- The 107-language engine, bulk catalogs and `translate_page`: `docs/AGENTS-translation.md`.

## Rules


- **A roadmap or doc you work on stays current.** If you change a roadmap, audit, handoff or design
  doc — or ship behaviour one describes — update it in the same commit. A roadmap that still says
  "next", "not built" or "planned" after the work landed is a defect of that change, not a separate
  task. If the doc has drifted beyond your change, fix what you can and name the rest in the commit
  message.
- **Maintain the locator from its ledger.** Before changing `scripts/where.pl` or its maps, run
  `perl scripts/where_audit.pl --prompt` and fix what it names: misses, wrong reports, map drift.
  Confirm each case in the source, add a test for each new shape, and report a hit you acted on.
- **Look it up before grepping.** `perl scripts/where.pl <name>` for a symbol, a route, a help topic
  or a file; `perl scripts/agent_help.pl <app>` for an app's facts. `grep` is for free text, literals
  and comments only.
- **Reply budget.** A final message must let a reviewer understand the change without opening every file: what changed and why, grouped by area, with the paths (`file:line`); how it was verified (command → result); any behaviour, migration or follow-up the person must know; one realistic risk; and the obvious next step as a question. Quote only failing lines or a small hunk that carries a decision — never a whole file or a diff dump, never a tool-by-tool narration, and never a restatement of the request. The commit message carries the rationale; the chat carries the explanation, not just the pointer.
- **Test fixtures only:** `email_test`, `email_tester`, `testing`, `testings`, `testingser`, plus the one
  sanctioned phone/email in `docs/AGENTS-notes.md`. Every other number/address is prohibited; only the
  sanctioned email may receive mail.
- **Never open an appointment or centre view just to look** — it fans out to every tab and pops windows
  on the user's screen. Verify UI behaviour by asking, not by curling a route.
- **Writes go through the app's routes**; standalone writes to `appointments` can be overwritten — re-read.
- **The database is per device — never restore one machine's `jawnos.db` onto another.** Restore only
  onto the same machine; after a cross-machine restore, repair the identity before trusting the panel
  (its own `devices` row, direct `remote_machines` peers, no source rows). The incident and the exact
  repair: `docs/AGENTS-records.md`.
- **The learned day can be read.** `perl scripts/clothesline_audit.pl --days 7` prints each learned day's
  rest, close, waves and profile, then the head and the selected profile — read-only, and the same model the
  rail runs. Reach for it when the anticipatory line looks wrong, before changing the model.
- **The Guide's turn ledger can be read.** `perl scripts/guide_audit.pl --days 7` reports volume, speed
  and misses; `perl scripts/guide_completion_audit.pl --days 7` is the completion/loop audit — repeated
  failed actions, the six-step cap, a staged write re-staged on its confirmation, and a staged action
  whose app has a remembered no-confirmation rule. Both are read-only (`--json` for the machine form).
  Configure → System runs both on the same cadence (the nightly tick is `guide_audit_tick`); the Sys
  panel shows the speed/quality report and the completion summary and newest findings.
- **The persona's audit can be read.** `perl scripts/persona_audit.pl --days 7` reports the House
  character's turn volume and quality by surface, its version history with who wrote and promoted
  each, the active helper/guardian grants, a drift line, a report-only scan for dependency
  phrases in its own answers, and the handoff count — read-only (`--json` for the machine form). `lib/JawnOS/Domain/PersonaAudit.pm` schedules it: a daily cadence (weekly/monthly/off) on the
  slow loop (`persona_audit_tick`), one run on the house dispatcher, banked in this machine's
  `__president/persona_audit_report`. Configure → System has the card for the cadence, a Run
  audit now button and the banked report.
- **The refresh rate can be read.** `perl scripts/refresh_rate.pl --count 1000` replays the last
  1,000 landings and reports how many needed a page refresh that a restart did not already require,
  the rate and the shell files still responsible — read-only (`--json` for the machine form).
  `lib/JawnOS/Domain/RefreshRate.pm` schedules it: weekly by default (daily/monthly/off) on the slow
  loop (`refresh_rate_tick`), one run on the house dispatcher, banked in this machine's
  `__president/refresh_rate_report`. Configure → System has the card, a Run report now button and
  the banked report.
- **Changing the icon set refreshes its WebP mirror.** `public/icons/sets/build.js` (and any
  `icon_set` change) rewrites PNGs under `public/icons`; in the same change run
  `perl scripts/optimize_images.pl --paths public/icons public/images --webp-cache ~/.president/asset_webp --webp-cache-only --min-bytes 0`.
  The set SVGs are part of that pass: each is rendered to a display/2x WebP, and `lib/JawnOS.pm`
  serves that WebP for the `.svg` reference, so the browser decodes a bitmap instead of building an
  SVG document (Window, StyleEngine and 512-square surface) per icon. Until it runs the SVG itself
  is served: correct, just much larger in the renderer.
- **Appointments that do not match what the person remembers** (still open from hours ago, far longer
  than usual, or cut short) are checked before anything is edited: `perl scripts/records_audit.pl`
  (dry run; `--all` for full history). Repair rules and `records_recover.pl`: `docs/AGENTS-records.md`.
- **Every behaviour change ships with a test.** Add or update the matching `t/` file when you change a
  function, route, template, prompt or shared setting. Give it a `# tests-for:` header naming the source.
  Run the scoped picker — `perl scripts/tests_for.pl --staged --run` (or `scripts/tools/test-suite.sh`) —
  while iterating and before the commit; its `--run` is gate-scoped by default (`--no-gate` for the
  full claiming selection); `perl scripts/run_tests.pl` is the landing/release gate (never
  bare `prove -l t`). A defect you do not fix gets a `TODO` test naming the file and line — never a test
  asserting the broken behaviour. The pre-push hook runs the full suite without `# suite: nightly` tests.
  **Prose is not a behaviour change:** a change that only touches `docs/`, a `.md` file or `LICENSE`
  ships no test, and a landing whose changed paths are all prose skips the suite (`agent_land.pl` and
  the queue both ask `tests_for.pl`). Any path the picker cannot map still runs the full suite (the
  landing's fail-safe) - except the queue's working gate, which asks with `--gate` (registry pins,
  sibling fallback, audits deferred to promotion, unmapped pinned to `t/00-load.t`): promotion to
  `main` and `agent_land.pl` run the release tier (audits and claimed nightly tests included) regardless.
- **A capability is declared in jawncode.** A new or changed app action, guide tool or Coding-agent
  verb edits `perl/gb/app_actions.jawncode`, `perl/gb/guide_tools.jawncode` or
  `perl/gb/coding_tools.jawncode`; a cross-cutting policy capability edits `%CAPABILITY_POLICY` in
  `perl/help.pl`, and the emitter writes its `perl/gb/capability_policy.jawncode`. Keep the matching
  hand-written fallback row (`@gb::app_actions_fallback`, `@gb::guide_tools_fallback`,
  `@gb::coding_tools_fallback`) in step. Regenerate in the same change:
  `perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json --module-out
  --tools-module-out --coding-module-out --policy-out --policy-module-out`, prove it with `--guard`,
  and update the counts `t/628`, `t/631`, `t/639` and `t/1259` pin. `docs/jawncode.md` has the full
  form.
- **A file no test claims is debt.** `t/99-untested.t` lists every tracked source file no `tests-for:`
  claims; a new one fails the push. Its `%owed` list may shrink — remove an entry when its test lands.
- **A new Manager helper goes in the map in the same change** — its name in
  `lib/JawnOS/Manager/Index.pm` (`%SUB`, name → part) and a forward declaration in
  `lib/JawnOS/Manager/Declarations.pm`. `AUTOLOAD` reads the map, not the part file; `t/54` checks both
  directions and the pre-push hook blocks the drift.
- **The name indexes are checked, not just trusted.** A new domain sub needs its `qw(...)` in
  `lib/JawnOS/Domain/Loader.pm` (`t/91`), a route action its row in `lib/JawnOS/Routes/` (`t/58`), and
  a new app page a help topic with `app => <name>` (`t/11`).
- **Cap parallel jobs on this shared box:** `pio run -j 4`, `gradle --max-workers=4`, `make -j4`.
- **Land once, wait, then repair or stop.** Commit in the worktree, queue it with
  `scripts/land_enqueue.pl --trunk working --wait`, read the verdict. Never substitute
  `scripts/agent_land.pl` (a direct `main` land) unless the owner has explicitly expressed
  permission for it — `--owner-permission`, and the script refuses without it. Repair a refused `rebase`,
  `suite` or `commit` once, re-enqueue; report. Second refusal stops `--keep` for work that
  continues or a handoff. A docs/roadmap-only landing skips the suite, so prose costs no test time.
  The commit identity: `docs/AGENTS-concurrency.md`.

---

## Layout

- `perl/` — the service layer (`President.pl`, the `Manager.pl` launcher, `Websocket.pl`, `Alarm.pl`,
  `Music.pl`, `watch.pl`, `teletype.pl`, `subroutines.pl`, `gb.pl`, `hooks.pl`, `help.pl`,
  `language.pl`). Every `require` is cwd-relative: run from the root.
- `lib/` — `JawnOS.pm` (the app), `Manager.pm` + lazy `Manager/Part*.pm` (`AUTOLOAD`; `Declarations.pm`
  forward-declares), `Controller/*` (one `sub action_<line>` per route), `Routes*`, `Domain/*`
  (package `subs`, lazy via `Domain/Loader.pm`).
- `templates/` Mojo `.ep` (pages at top level, partials in feature folders; a page over ~300 lines
  includes its own folder's partials) · `public/` assets (`js/` are `foo.js` indexes + `foo/` parts) ·
  `scripts/` · `database/` · `desktop/` · `docs/` · `jp/ jt/ jw/` firmware · `.shots/` · `releases/`.
- The folder table, the eager/lazy part notes and the Lite history: `docs/AGENTS-layout.md`.
  Never read or edit generated `.pio/`/`build/`.

**Searching:** start in the most specific folder above; after 3 misses, invoke RULE 1.

---

## Help system (keep it accurate)

The in-app guide is served by the `help` app (`templates/apps/help.html.ep`,
`public/js/manager/help.js`, routes `/manager/help`, `/manager/help/body`, `/manager/help/ask`).

- **Tier 1 — the user** is hand-written: `perl/help/topics_*.pl`, audited by `t/11-help.t` and
  `scripts/help_audit.pl`. **When you change an app's UI, update its topic in the same commit**, in the
  on-screen words.
- **Tier 2 — the agent** is generated: `perl scripts/agent_help.pl <app>` (sources, routes, tables, tests,
  notes; `--schema[=table]`, `--routes`). `qa/coding_night/agent-index.md` is the nightly index
  (`--write-index`; `t/97` pins it).
- **Never hand-write a tier-2 fact and never translate it.** Rationale stays in source comments. Binding
  lists and audit checks: `docs/help-workflow.md`.

---

## Splitting a file (index + parts)

A manager script over ~550 lines, a firmware sketch and a big template page take the same shape: an
index keeping the first contiguous segment and naming the parts, the rest in `NN_<slug>` files.
**Read `docs/AGENTS-splitting.md` before splitting anything** — JS boundary rules, the
`js_parts_check.pl` gate, the three lazy-app maps and the PlatformIO sketch rules. Two facts that matter
on a normal task:

- A split JS file needs **no** `@manager_bundle_files` edit; a new lazy app does need its files, entry
  functions and toggle id/class in the three maps in `lib/JawnOS/Manager/Core1_tables_hooks.pm` (`t/63`).
- `lib/JawnOS/Manager/Index.pm` and `lib/JawnOS/Domain/Loader.pm` are name → file maps. **Do not read
  them to find one function** — `perl scripts/where.pl <name>` prints `file:line`.

## Facts that save a search

Data model, journal, maps, chat: `docs/AGENTS-facts.md`. Schema: `database/schema.sql`. Person reads Eastern; box/DB UTC.

## Token economy

Ask for the hunk, keep the prefix stable, ask the locator: `docs/AGENTS-agent-work.md`. The four local
agents (Guide, Coding, Evaluation, Pen) and adding an app: `docs/AGENTS-agents.md`.

A Guide tool request (propose, build, QA, merge): `docs/agent-tools.md`.
