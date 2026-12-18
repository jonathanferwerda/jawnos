# AGENTS.md — JawnOS map

A low-token index of where things live. Read this before searching, then search narrowly. Keep it short.

> Deep reference (data model, store/mail flows, firmware, history): `docs/AGENTS-notes.md`.
> The notes are **gitignored, never tracked** (fixtures and a login token). This map is tracked and
> published; it names files, never credentials.

---

## Worktree per task

Every source write — edit, new file, delete — happens in a worktree; the primary checkout is
read-only for agents, even a lone one. before the first edit:
`git -C ~/jawnos worktree add .worktrees/<task> -b agent/<task> origin/working`, then work in it.

## Look it up — do not grep for it

Two commands read the tree's test-checked indexes; a third ranks code by meaning. **Reach for them
before `grep`** — a grep answers "this string appears here", not "this is where that lives".

- `perl scripts/where.pl <name>` — one `file:line` for a Manager helper, domain sub, route action
  (`action_7408`), route path (`/manager/pen`, service-registered too), help topic,
  JS/firmware/Perl declaration, or file. `--body`, `--outline FILE`, `--tech <app>` (`--routes`
  expands), `--topics`/`--tools`. A miss prints mentions and up to three `near` names; a
  `--topics`/`--tools` miss exits 1. Record with `--report <name> right --at path:line`,
  `wrong --at path:line --found path:line`, `miss --found path:line` (a report must say what
  worked). `perl scripts/where_audit.pl` turns the ledger into a maintenance brief.
- `perl scripts/agent_help.pl <app>` — sources, routes, tables, settings, tests and comments;
  `--schema[=table]` gives columns, types, indexes and users.
- `perl scripts/code_index.pl --query "<words>"` — ranks symbols by meaning with the local index
  (`granite-embedding:278m`), printing `path:start-end kind name`; use it when you cannot name the
  symbol. `--report` shows chunks, model and indexed commit. The index rebuilds itself after a
  landing; the Coding agent's `semantic` tool reads the same index.
- `grep` is only for what the indexes cannot know: free text, a literal, a comment, a value that is
  not a name. If the locator misses something, improve it in the same change; keep its `file:line`
  output and `t/96`/`t/93` green.

Pins: `t/54` helpers, `t/58` routes, `t/91` domain subs, `t/11` help, `t/99` untested files,
`t/1229`/`t/1231` code index. A stale index fails the push.

---

## Credentials

SSH host/user/password pairs: `.secrets/ssh.txt` (gitignored, `chmod 600`). Key auth
(`~/.ssh/id_ed25519`) works on all four hosts on port **8022**, not 22. Prefer the key. Never copy
credentials into a commit, log or tracked file.

---

## RULE 1 — Stop and ask after 3 attempts

If you cannot find a file (or the right place for one) after **3 attempts** (searches, globs, path
guesses), **STOP**. Do not keep grepping, globbing or inventing paths. Report what you tried and ask
for the exact file/folder/name. A wrong guess costs far more tokens than a question.

---

## Run & restart

- **Entry:** `./jawn` → `President.pl` in a PTY → workers by `$ENV{PURPOSE}` (`manager`, `websocket`,
  …) running `Manager.pl`, `Websocket.pl`.
- **Log/DB:** `~/manager.log`; `./database/jawnos.db` (SQLite, WAL) — the live house DB. Query that
  one, never another file that looks like a database.
- **Restart:** `perl scripts/restart.pl --reason "v<version> - <summary>"` asks the master over
  `~/.president/control`: 0 accepted, 1 refused (report names the file), 2 no master/answer, 3 no
  verdict. `--status`; `--verify` runs the guard only. Never start `./jawn` yourself; never leave a
  detached process.
- **Restart needed?** `.ep` no (mtime per request) · `.pl` yes (`perl -c perl/Manager.pl` first) ·
  `public/js/*.js` no (revalidate; bundle rebuilds from mtimes).
- **Tests:** `perl scripts/tests_for.pl --staged --run` while iterating and before commit
  (`scripts/tools/test-suite.sh`; `--full`, `--nightly`). `perl scripts/run_tests.pl` is the
  landing/release gate: it first runs `scripts/guide_test.pl --strict` (a missing script or
  `--dry-run` skips it), so an app write with no verify clause and no accepted reason fails
  before tests; it skips `# suite: nightly` (name one file to run it anyway), which
  `perl qa/run.pl --profile full` runs with `$HOME/.cargo/bin` on PATH. Never bare `prove -l t`.
  `docs/`, `.md` and `LICENSE` observe nothing.
- Engines and staged builds, master plumbing, verify manifest, restart record, sockets, Docker,
  installers: `docs/AGENTS-restart.md`, `docs/docker.md`, `docs/install-updates.md`. Engine builds:
  `scripts/build_engine.pl --if-stale`, `scripts/build_video.pl --if-stale`.

## Many agents at once

- Branch from `origin/working`; queue with `scripts/land_enqueue.pl --trunk working --wait`, sole
  agent or not. Agents never land on `main` or `testing`.
- **Never run `scripts/agent_land.pl`** — it pushes `main` directly and starves the queue — unless
  the human owner has explicitly expressed permission for that specific landing, then only with
  `--owner-permission` (refused otherwise; `--dry-run` excepted). Sole agent? The worktree rule still holds: the owner's word, not your judgement. Use the primary checkout's lander:
  `perl ~/jawnos/scripts/agent_land.pl`.
- Promoter `scripts/land_promote.pl`: `working` → `testing` daily, `testing` → `main` on release. A
  test machine can follow `testing` in Dev → Update branch. The pre-push hook refuses a
  `main`/`testing` push neither tool marked. Never push or restart by hand.
  Doc: `docs/AGENTS-concurrency.md`.

## Crash-resilient agent work

One thread = one task; checkpoint in `.shots/AGENT-CHECKPOINT.md`. Rules: `docs/AGENTS-agent-work.md`.

## Web interface

- Test in the real desktop view: **Qt WebEngine (Chromium)**; headless Chromium is for automated
  checks only and does not prove it. `docs/AGENTS-web.md`.
- Ticket login `https://127.0.0.1:3000/box_office/<uuid>?s=<token>` (`.shots/ticket.txt`) mints
  `president` and redirects to `/manager` on `working_port` (`config.json`). curl `-k`.
- **Alt+Shift+L** (Help → Labels) names every control; a label opens its Help topic while the page
  works underneath. `docs/KEYBOARD-SHORTCUTS.md`.

## App releases (the APK store)

APKs stage in `releases/` (gitignored). `perl scripts/app_build.pl` bumps versionCode/versionName and
stages; `perl scripts/app_publish.pl` uploads the newest staged APK **and** `app_release.json` — **a
staged build never reaches GitHub**, so build **and** publish. A second channel, `--channel working`
(`jawnos-working-*`, `app_release-working.json`, `:app:assembleWorking`, same key), publishes a build
without replacing the stable APK. Bump `versionCode` per release in
`~/jawnos-app/termux-app/AGENTS.md`. Detail: `docs/AGENTS-app-releases.md`.

## Firmware / OTA (stage every build)

The manager serves firmware from **hardwired paths**, not `.pio/build/`; an unstaged build sends the
previous firmware. For a change, before commit:
`perl scripts/stage_firmware.pl --build --bump --target <board> --from origin/working`. `--bump`
takes the patch bump before the build and the lander keeps it; omit `--target` to do all; ESP32 takes
`.pio/build/<env>/*.bin`. Paths, LittleFS, LoRaWAN: `docs/AGENTS-firmware.md`.

## Phone reception (screened calls)

A screened call is answered by the app and carried over Bluetooth to a gateway that plays the house's
prompts and records the caller's name. Setup/limits: `docs/reception.md`; code: `lib/JawnOS/Sco/`,
`perl/Sco.pl`, `perl/Reception.pl`, `perl/sco/sco_helper.c`.

## Languages and translation

JawnOS ships English plus fifteen languages (`language.pl`); core labels are hand-written for all
sixteen, the rest translated **on demand**. Make text translatable in the same change:

- `subs::lang('key')` for a core label, `subs::ui('English text')` for a sentence; JS
  `jawnosT('English text')`. A **new core label** gets a key in `language.pl` in **all sixteen**;
  help text stays in the help topic.
- **Names accept every printable character.** `subs::path_name()` for a path component,
  `subs::html_name()`/`http_name()` for a DOM id/class or URL — never concatenate `$app`.
- A rename updates the help topic; `translate.js` swaps exact text plus
  `hint`/`placeholder`/`title`/`alt`/`aria-label`. Detail: `docs/AGENTS-translation.md`.

## Rules

- **Docs stay current.** Change the roadmap/audit/handoff/design doc (or ship behaviour it describes)
  in the same commit; fix drift beyond your change or name it in the commit.
- **Reply budget.** Let a reviewer understand the change without opening every file: what/why by
  area with `file:line`; verification (command → result); any behaviour, migration or follow-up; one
  risk; next step as a question. Quote only failing lines or a small decision hunk — never a whole
  file, diff dump, tool narration or request restatement.
- **Locator ledger.** Before editing `scripts/where.pl` or its maps, run
  `perl scripts/where_audit.pl --prompt`, fix misses/wrong/map drift, add a test per new shape, and
  report hits you acted on.
- **Look it up before grepping.** `perl scripts/where.pl <name>` for a symbol, route, help topic or
  file; `perl scripts/agent_help.pl <app>` for an app's facts; `perl scripts/code_index.pl --query
  "<words>"` (the semantic `granite-embedding:278m` index) when you cannot name the symbol. `grep` is
  only for free text, literals and comments.
- **Fixtures only:** `email_test`, `email_tester`, `testing`, `testings`, `testingser`, plus the
  sanctioned phone/email in `docs/AGENTS-notes.md`. Other numbers/addresses are prohibited; only the
  sanctioned email receives mail.
- **Never open an appointment or centre view just to look** — it fans out to every tab and pops
  windows. Ask, don't curl.
- **Writes go through the app's routes**; standalone `appointments` writes can be overwritten —
  re-read.
- **DB is per device — never restore one machine's `jawnos.db` onto another.** Restore only onto the same machine.
  After a cross-machine restore, repair identity (own `devices` row, direct `remote_machines` peers, no source rows).
  The incident and the exact repair: `docs/AGENTS-records.md`.
- **Audits are read-only** (`--json` for machine form); use before changing a model or loop:
  `clothesline_audit.pl --days 7` (learned day), `guide_audit.pl --days 7` +
  `guide_completion_audit.pl --days 7` (Guide turns/loops), `guide_timing.pl --days 1` (where a
  Guide request's milliseconds went: whisper, prompt, model, ledger), `persona_audit.pl --days 7` (House
  character), `refresh_rate.pl --count 1000` (refresh rate), `guide_test.pl` (verify coverage:
  which writes have a read-back spec or an accepted reason). Configure → System shows each cadence.
- **Appointment mismatches** (open for hours, far longer than usual, cut short) are checked before
  editing: `perl scripts/records_audit.pl` (dry run; `--all` full history). Repair:
  `records_recover.pl`, `docs/AGENTS-records.md`.
- **Icon set changes refresh the WebP mirror.** After `public/icons/sets/build.js` or any `icon_set`
  change, run `perl scripts/optimize_images.pl --paths public/icons public/images --webp-cache
  ~/.president/asset_webp --webp-cache-only --min-bytes 0` in the same change; `lib/JawnOS.pm` serves
  the WebP for each `.svg`.
- **Every behaviour change ships with a test.** Add/update `t/` with `# tests-for:` naming the source.
  Iterate and commit with `perl scripts/tests_for.pl --staged --run` (or
  `scripts/tools/test-suite.sh`; `--no-gate` for the full claiming selection);
  `perl scripts/run_tests.pl` is the landing/release gate; never bare `prove -l t`. Unfixed defect →
  `TODO` test naming file/line, never a test asserting broken behaviour. The pre-push hook runs the
  full suite without nightly tests. Prose-only (`docs/`, `.md`, `LICENSE`) runs no test. Unmapped
  paths run the full suite; the queue's `--gate` pins them to `t/00-load.t`; promotion and
  `agent_land.pl` run the release tier.
- **Capability → jawncode.** A new/changed app action, guide tool or Coding verb edits
  `perl/gb/app_actions.jawncode`, `perl/gb/guide_tools.jawncode` or
  `perl/gb/coding_tools.jawncode`; a policy capability edits `%CAPABILITY_POLICY` in `perl/help.pl`
  (the emitter writes `perl/gb/capability_policy.jawncode`). Keep
  `@gb::{app_actions,guide_tools,coding_tools}_fallback` in step; regenerate with
  `perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json --module-out
  --tools-module-out --coding-module-out --policy-out --policy-module-out`, prove `--guard`, update
  `t/628`, `t/631`, `t/639`, `t/1259`. Full form: `docs/jawncode.md`.
- **Keep the name maps in step.** A new tracked file no `tests-for:` claims fails
  `t/99-untested.t` (shrink `%owed` as tests land). New Manager helper →
  `lib/JawnOS/Manager/Index.pm` (`%SUB`) + `Declarations.pm` (`t/54`). New domain sub →
  `Domain/Loader.pm` `qw(...)` (`t/91`); route action → `lib/JawnOS/Routes/` row (`t/58`); new app
  page → help topic `app => <name>` (`t/11`).
- **Cap parallel jobs:** `pio run -j 4`, `gradle --max-workers=4`, `make -j4`.
- **Land once, then repair or stop.** Commit in the worktree,
  `scripts/land_enqueue.pl --trunk working --wait`, read the verdict. `scripts/agent_land.pl` only
  with the owner's explicit `--owner-permission` (refused otherwise; `--dry-run` excepted). Repair a
  refused `rebase`/`suite`/`commit` once, re-enqueue; a second refusal stops. Docs-only landing skips
  the suite. Commit identity: `docs/AGENTS-concurrency.md`.

---

## Layout

- `perl/` service layer (`President.pl`, `Manager.pl`, `Websocket.pl`, `Alarm.pl`, `Music.pl`,
  `subroutines.pl`, `gb.pl`, `hooks.pl`, `help.pl`, `language.pl`); every `require` is cwd-relative,
  run from the root.
- `lib/` — `JawnOS.pm`, `Manager.pm` + lazy `Manager/Part*.pm` (`AUTOLOAD`, `Declarations.pm`),
  `Controller/*` (`sub action_<line>` per route), `Routes*`, `Domain/*` (package `subs`, lazy via
  `Domain/Loader.pm`).
- `templates/` Mojo `.ep` · `public/` (`js/` are `foo.js` indexes + `foo/` parts) · `scripts/` ·
  `database/` · `desktop/` · `docs/` · `jp/ jt/ jw/` firmware · `.shots/` · `releases/`.
- Folder table, eager/lazy notes, Lite history: `docs/AGENTS-layout.md`. Never read or edit generated
  `.pio/`/`build/`. Start in the most specific folder; after 3 misses, invoke RULE 1.

---

## Help system (keep it accurate)

`help` app: `templates/apps/help.html.ep`, `public/js/manager/help.js`, routes `/manager/help`,
`/manager/help/body`, `/manager/help/ask`.

- **Tier 1 — user** is hand-written: `perl/help/topics_*.pl`, audited by `t/11-help.t` and
  `scripts/help_audit.pl`. **Change an app's UI → update its topic in the same commit**, in the
  on-screen words.
- **Tier 2 — agent** is generated: `perl scripts/agent_help.pl <app>` (`--schema[=table]`,
  `--routes`). `qa/coding_night/agent-index.md` is the nightly index (`--write-index`; `t/97` pins).
- **Never hand-write a tier-2 fact and never translate it.** Rationale stays in source comments.
  `docs/help-workflow.md`.

---

## Splitting a file (index + parts)

A manager script over ~550 lines, a firmware sketch and a big template page take the same shape: an
index keeping the first contiguous segment and naming the parts, the rest in `NN_<slug>` files.
**Read `docs/AGENTS-splitting.md` before splitting** — JS boundaries, `js_parts_check.pl`, the three
lazy-app maps, PlatformIO sketch rules. Two normal-task facts:

- A split JS file needs **no** `@manager_bundle_files` edit; a new lazy app needs its files, entry
  functions and toggle id/class in the three maps in `lib/JawnOS/Manager/Core1_tables_hooks.pm` (`t/63`).
- `Manager/Index.pm` and `Domain/Loader.pm` are name → file maps. **Do not read them to find one
  function** — `perl scripts/where.pl <name>` prints `file:line`.

## Facts that save a search

Data model, journal, maps, chat: `docs/AGENTS-facts.md`. Record memory (the Guide's Notes/appointment-note index): `docs/memory-index.md`. Guide contract (six verbs, candidate resolver, replay): `docs/guide-contract.md`. Schema: `database/schema.sql`. Person reads Eastern; box/DB UTC.
Eastern; box/DB UTC.

## Token economy

Ask for the hunk, keep the prefix stable, ask the locator: `docs/AGENTS-agent-work.md`. The four local
agents (Guide, Coding, Evaluation, Pen) and adding an app: `docs/AGENTS-agents.md`. A Guide tool
request (propose, build, QA, merge): `docs/agent-tools.md`.
