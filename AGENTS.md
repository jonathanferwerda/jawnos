# AGENTS.md — JawnOS map

A low-token index of where things live. Read this before searching, then search narrowly. Keep it short.

> **Start here — look it up, do not grep for it.** A named symbol, route, help topic or file:
> outside agents with the MCP server: `jawnos_where` (else `perl scripts/where.pl <name>`; Coding agent: `locate`).
> A change described in plain words: `jawnos_semantic` (else `perl scripts/code_index.pl --query "<words>"`; Coding agent: `semantic`).
> An app's facts: `perl scripts/agent_help.pl <app>` (Coding agent: `help`). `grep` is only for literals and comments.
> **Never grep a bare identifier** (CamelCase or snake_case): ask the locator first. A
> bare-name grep is refused once until the locator answers it (and a shell `rg`/`grep` of a
> bare name inside `jawnos_run` bounces the same way), and the Coding agent's first grep
> waits for locate or semantic in every access mode (Sandbox, Guard, Off). Prefer the dedicated
> tools over shelling out: they run the same indexes, filter output and record the caller;
> search files with `jawnos_grep`, not shell grep.
> Before your first edit, make a worktree (next section).

> Deep reference (data model, store/mail flows, firmware, history): `docs/AGENTS-notes.md`.
> The notes are **gitignored, never tracked** (fixtures and a login token). This map is tracked and
> published; it names files, never credentials.

---

## Worktree per task

Every source write — edit, new file, delete — happens in a worktree; the primary checkout is
read-only for agents, even a lone one. before the first edit:
`git -C ~/jawnos worktree add .worktrees/<task> -b agent/<task> origin/working`, then claim the task
(`jawnos_claim` MCP, or `perl scripts/agent_claim.pl claim --goal "<task>" --paths a,b`) and work in it.
If the editor's `edit_file`/`write_file` says `path not found` or `parent directory doesn't exist`
under `.worktrees/`, do not fall back to `cat >`: use the `agent-write` skill / `perl
scripts/agent_write.pl` (resolves the path, checks the write, prints tests/help follow-ups).

## Look it up — do not grep for it

The locators read the tree's test-checked indexes; a third ranks code by meaning. **Reach for them
before `grep`** — a grep answers "this string appears here", not "this is where that lives".
Agents with the MCP server should use `jawnos_where` and `jawnos_semantic` rather than shelling out to
the scripts; the Coding agent uses `locate` and `semantic`. A bare identifier is never a grep: both
surfaces refuse a name grep once until the locator has answered that name, in every access mode,
`jawnos_run` refuses a shell grep/rg of a bare name once too, and the Coding agent's first grep of
a run waits for locate or semantic. Search files with `jawnos_grep`, not shell grep. An agent that
must run a script through a plain shell sets `JAWNOS_AGENT=<agent-name>` so the ledger can tell an
agent from a person.

- `perl scripts/where.pl <name>` — one `file:line` for a Manager helper, domain sub, route action
  (`action_7408`), route path (`/manager/pen`, service-registered too), help topic,
  JS/Rust/firmware/Perl declaration, or file. `--body`, `--outline FILE`, `--tech <app>` (`--routes`
  expands), `--topics`/`--tools`. A miss prints mentions and up to three `near` names; a
  `--topics`/`--tools` miss exits 1. Record with `--report <name> right --at path:line`,
  `wrong --at path:line --found path:line`, `miss --found path:line` (a report must say what
  worked). `perl scripts/where_audit.pl` turns the ledger into a maintenance brief.
- `perl scripts/agent_help.pl <app>` — sources, routes, tables, settings, tests and comments;
  `--schema[=table]` gives columns, types, indexes and users.
- `perl scripts/code_index.pl --query "<words>"` — ranks symbols by meaning with the local index
  (`granite-embedding:278m`), printing `path:start-end kind name`; use it when you cannot name the
  symbol. `--report` shows chunks, model and indexed commit. The index rebuilds itself after a
  landing. The Coding agent's `semantic` tool reads the same index — use `semantic` for a
  plain-words change and `locate` for a name you already have.
- `grep` is only for what the indexes cannot know: free text, a literal, a comment, a value that is
  not a name. If the locator misses something, improve it in the same change; keep its `file:line`
  output and `t/96`/`t/93` green.

Pins: `t/54` helpers, `t/58` routes, `t/91` domain subs, `t/11` help, `t/99` untested files,
`t/1229`/`t/1231` code index. A stale index fails the push.

---

## Credentials

To reach another machine, resolve it by **signatorial** from the house roster — skill `remote-machine`:
`perl scripts/remote_machine.pl ssh <machine> ...` (or `resolve <machine>`). It finds the current
address (`fqdn`/`tailnet_ip`/`ip`) in `remote_machines`, so a changed IP does not strand the agent.
`.secrets/ssh.txt` (gitignored, `chmod 600`) is a legacy host/user/password list, not an address
source. Key auth works on port **8022**, not 22. Prefer the key; never copy credentials into a
commit, log or tracked file.

---

## Privacy scope (agent threads)

Every agent thread has its own **scope id** — a unique identifier used only by that thread.

- **MCP (Zed agent):** call `jawnos_privacy_scope` first with a unique id for this thread (or omit
  `id` and the server mints one). Pass that `scope` on every `jawnos_read`, `jawnos_grep`,
  `jawnos_where`, `jawnos_semantic`, `jawnos_run`, `jawnos_write` and `jawnos_patch` call, and
  include the scope id in every subagent brief so the child inherits this thread's map. Never
  reuse another thread's id. Its answer also returns the house time and zone (or call `jawnos_time`); use it, not the model host's.
- **Coding agent:** each conversation derives its own stable scope automatically
  (`coding_privacy_scope`); the system prompt names it. Subagents inherit it through the run
  options, so placeholders resolve across the parent, children and tools.
- **What it holds:** in a scoped thread a value gets a stable HMAC token such as
  `[[EMAIL_3FA9C1D2]]` (unscoped calls keep numbered tokens). The token→value map lives in a
  sealed, temporary vault under `$XDG_STATE_HOME/jawnos/privacy-vault/` (else
  `~/.local/state/jawnos/privacy-vault/`), encrypted with `~/.house.key` and bound to the scope id.
  It is **outside `~/.president`**, which `./jawn` wipes at boot. The vault drops after 4h idle
  (`vault.ttl`, under 5h), slides its expiry forward on activity (refreshed at most every 30 min,
  `vault.refresh`), and is never synced or backed up. Secrets and profanity stay fixed labels and
  are never stored.
- **Handoffs:** a subagent inherits the parent's scope id; do not give a child a new id when it
  must resolve the parent's placeholders. Never put a raw hidden value in a brief or a tool
  argument — pass the placeholder and let the tool restore it. The scope id is a locator, not a
  secret; the house key is the secret.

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
- **Tests:** `perl scripts/tests_for.pl --staged --run` while iterating
  (`scripts/tools/test-suite.sh`; `--full`, `--nightly`); cargo:
  `scripts/engine_tests.pl --staged --run`. `perl scripts/run_tests.pl` is the
  landing/release gate: it runs `scripts/guide_test.pl --strict` (missing script or
  `--dry-run` skips it), so an app write without a verify clause/accepted reason fails first;
  it skips `# suite: nightly` (name a file to run it), which
  `perl qa/run.pl --profile full` runs with `$HOME/.cargo/bin` on PATH. Never bare `prove -l t`.
  `docs/`, `.md`, `LICENSE` observe nothing (a test's `tests-for:` header can still claim one).
- Engines and staged builds, master plumbing, verify manifest, restart record, sockets,
  installers: `docs/AGENTS-restart.md`, `docs/install-updates.md`. Engine builds:
  `scripts/build_engine.pl --if-stale`, `scripts/build_video.pl --if-stale`, the optional grep
  helper `scripts/build_grep.pl --if-stale` (`scripts/jawnos_grep/` → `perl/grep/jawnos-grep`),
  the web/UI hosts `scripts/build_web.pl --if-stale`, the SCO helper `scripts/build_sco.pl
  --if-stale`, the compositor's `build.sh --if-stale` / `build-lock.sh --if-stale`, and the
  external `scripts/whisper_build.pl --if-stale`.

## Many agents at once

- **Claim before you edit.** MCP: `jawnos_claim` (claim / release / message, pass `worktree` or `cwd`) and
  `jawnos_claims` (list / check / prune / inbox); Coding `claim` verb; otherwise `perl scripts/agent_claim.pl claim --goal "<task>" --paths a,b`.
  It links/creates a job slice; writes need a live linked slice.
  Claims live in `<git-common-dir>/agent-claims/` (shared by every worktree); a non-hot, non-prose overlap with
  another agent's live claim is refused unless both claims pass `--shared` (recognized shared co-editing);
  overlap on only hot files or docs (`docs/`, `*.md`, `AGENTS.md`, `.agents/`, `LICENSE`) is reported and allowed unless a claim passes `--exclusive` (refused even then);
  use `message --to <claim-id|task|agent> --text "..."` (`priority: high` appends it once to the
  recipient's next tool result; `emergency` broadcasts it to every other agent) and `inbox` to tell
  another agent what you are changing. Release when the work lands — the coordinator,
  lander and `worktree_gc` release a landed claim automatically. Doc: `docs/AGENTS-concurrency.md`.
- **Job board:** `jawnos_jobs` `post`; a `Jawn-Job: 42` commit trailer completes it on landing.
- Branch from `origin/working`; queue with `scripts/land_enqueue.pl --trunk working --wait`, sole
  agent or not. Agents never land on `main` or `testing`.
- **Never run `scripts/agent_land.pl`** — it pushes `main` directly and starves the queue — unless
  the human owner has explicitly expressed permission for that specific landing, then only with
  `--owner-permission` (refused otherwise; `--dry-run` excepted). Sole agent? The worktree rule still holds: the owner's word, not your judgement. Land through the queue with `scripts/land_enqueue.pl --trunk working --wait` from the worktree; the
  primary checkout's copy is `perl ~/jawnos/scripts/land_enqueue.pl`. `agent_land.pl` is the direct
  `main` pusher, not the queue lander.
- Promoter `scripts/land_promote.pl`: `working` → `testing` daily, `testing` → `main` on release. A
  test machine can follow `testing` in Dev → Update branch. The pre-push hook refuses a
  `main`/`testing` push neither tool marked. Never push or restart by hand.
  Doc: `docs/AGENTS-concurrency.md`.

## Crash-resilient agent work

One thread = one task; checkpoint in `.shots/AGENT-CHECKPOINT.md`. Rules: `docs/AGENTS-agent-work.md`.

## Skills (task-specific procedures)

Task-specific procedures live in `.agents/skills/<name>/SKILL.md` (tracked in the repo). Read the
matching one before you start that kind of work — Zed loads it with the `skill` tool, the Coding
agent reads the file.

- `firmware-ota` — building, bumping and staging firmware/OTA before commit (`docs/AGENTS-firmware.md`).
- `app-releases` — building and publishing the Android APK store (`docs/AGENTS-app-releases.md`).
- `web-interface` — UI checks in the real Qt WebEngine, ticket login, labels (`docs/AGENTS-web.md`).
- `login-ticket` — mint, rotate and apply the login ticket on this machine or the laptop (`--apply`, Zed ssh, terminal `host`).
- `desktop-webui-diagnostics` — structured diagnostics of the running jawnos-desktop page, no screenshots (`docs/AGENTS-web.md`).
- `laptop-webui-screenshot` — capture the laptop's live Qt WebEngine WebUI over ssh and show it (`docs/AGENTS-web.md`).
- `remote-machine` — resolve a JawnOS peer by signatorial and ssh to its current address (`scripts/remote_machine.pl list|resolve|ssh`), instead of reading `.secrets/ssh.txt` or trusting an IP.
- `webui-asset-border-diagnostics` — diagnose unexpected borders, white frames and colours on the live WebUI: computed styles, color-less `border: solid`, and the WebP icon-mirror cache.
- `phone-reception` — screened calls: setup, limits and code (`docs/reception.md`).
- `update-docs` — keep every doc the change touches current in the same commit (`scripts/docs_for_change.pl`, `docs/roadmap.md` single-home table, release notes).
- `agent-write` — writing or patching a worktree file through `scripts/agent_write.pl` when the editor's edit_file/write_file cannot find the path, with tests/help follow-ups.
- `small-steps` — how to execute a multi-step build request: one verified step at a time, keep going.
- `subagent-brief` — the self-contained brief a subagent needs (paths, constraints, output format).
- `claim-board` — read roadmaps, slices and jobs from the claim board via MCP `jawnos_jobs` or Coding `job` (`docs/roadmap-slices.md`).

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

- **Docs stay current (skill `update-docs`).** Change the roadmap/audit/handoff/design doc (or ship behaviour it describes)
  in the same commit; fix drift beyond your change or name it in the commit. Before a commit run
  `perl scripts/docs_for_change.pl --staged` and update every doc it names plus any doc whose
  behaviour you changed; a behaviour change with its owning doc left behind is not done. The docs
  gate enforces it: `perl scripts/docs_gate.pl --staged` (also run by `land_enqueue.pl`,
  `land_coordinator.pl` and `agent_land.pl` on the branch's commit range) fails when a changed source
  path is named by a tracked doc and none of those docs changed in the same set, unless the path
  carries a one-line accepted reason in `scripts/docs_gate_accepted.json`.
- **Reply budget.** Let a reviewer understand the change without opening every file: what/why by
  area with `file:line`; verification (command → result); any behaviour, migration or follow-up; one
  risk; next step as a question. Quote only failing lines or a small decision hunk — never a whole
  file, diff dump, tool narration or request restatement.
- **Locator ledger.** Before editing `scripts/where.pl` or its maps, run
  `perl scripts/where_audit.pl --prompt`, fix misses/wrong/map drift, add a test per new shape, and
  report hits you acted on.
- **Look it up before grepping.** `jawnos_where` (`perl scripts/where.pl <name>`; Coding agent
  `locate`) for a symbol, route, help topic or file; `perl scripts/agent_help.pl <app>` (`help`) for
  an app's facts; `jawnos_semantic` (`perl scripts/code_index.pl --query "<words>"`; Coding agent
  `semantic`, the semantic `granite-embedding:278m` index) when you cannot name the symbol or the
  task is described in plain words. **Never grep a bare identifier** — a name grep is refused once
  until locate answers it (in Sandbox, Guard and Off alike), and the first grep of a Coding run
  waits for locate or semantic; do not route around it with terminal `rg` or a shell grep in
  `jawnos_run` (a bare-name shell grep there bounces once too, and `jawnos_grep` is the search
  tool). Prefer the MCP/harness tools over shelling out; an agent running a script directly sets `JAWNOS_AGENT` so the lookup
  ledger records agent rather than human. `grep` is only for free text, literals and comments.
- **Remote machines by signatorial.** SSH to a peer through `perl scripts/remote_machine.pl ssh <machine> ...`
  (skill `remote-machine`); never read `.secrets/ssh.txt` for an address or trust a hardcoded IP.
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
  `clothesline_audit.pl --days 7` (learned day), `guide_audit.pl` with **no `--days`** (it starts at
  `guide_audit_marker` and folds in the completion/loop audit, so only turns since the last completed
  audit are reviewed — never default to `--days 7`, which re-reviews turns already audited and fixed),
  `guide_timing.pl --days 1` (where a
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
- **Land once, then repair or stop.** Rebase first when it conflicts (`rebase`).
  Commit, `scripts/land_enqueue.pl --trunk working --wait`, read the verdict. `scripts/agent_land.pl`
  only with the owner's explicit `--owner-permission` (else refused; `--dry-run` excepted).
  Repair a refused `rebase`/`suite`/`commit`, re-enqueue; a 5th stops. Docs-only skips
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
  `database/` · `desktop/` · `docs/` · `jp/ jt/ jw/` firmware · `.shots/` · `releases/` ·
  `.agents/skills/` task-specific skills (`SKILL.md`, loaded on demand).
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

Data model, journal, maps, chat: `docs/AGENTS-facts.md`. Outbound privacy/profanity/anatomy filter (AI wire, Coding `sql`, Zed CLI, MCP read/grep/where/semantic/run, `where.pl`, semantic indexes): `docs/privacy-filter.md`. Record memory (the Guide's Notes/appointment-note index): `docs/memory-index.md`. Guide contract (six verbs, candidate resolver, replay): `docs/guide-contract.md`. Schema: `database/schema.sql`. Time: stored rows are Unix epoch milliseconds/UTC; the house zone is `clock_timezone` (default `America/New_York`); agents use `subs::clock_agent_time_line()` / `subs::clock_zone_house()`, never the box/LLM host/browser zone.

## Token economy

Work in small verified steps and keep going without asking (skills `small-steps`, `subagent-brief`):
one change → its scoped test → `file:line` + result → next. **A subagent cannot see this thread** —
give it exact paths, constraints and the output format. Ask for the hunk, keep the prefix stable,
ask the locator: `docs/AGENTS-agent-work.md`. The four local
agents (Guide, Coding, Evaluation, Pen) and adding an app: `docs/AGENTS-agents.md`. A Guide tool
request (propose, build, QA, merge): `docs/agent-tools.md`.
