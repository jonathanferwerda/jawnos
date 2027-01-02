# The local agents and the creative apps

Moved out of `AGENTS.md` (a per-task reference, not an every-request map).

## Token economy

The bill is generated text, not stored context. Four rules that move it:

- **Ask for the hunk.** "Return only the changed lines; do not restate code you did not change."
  Whole-file rewrites are the most expensive habit available.
- **Keep the prefix stable.** Automatic prefix caching only pays when the top of the context does not
  move; editing early messages, reordering files, or re-pasting the same file invalidates it.
- **Concurrency multiplies context.** Each parallel agent re-sends the same repo context and builds its
  own cache. One main thread plus narrow sub-agents returning `file:line` beats three broad agents.
- **Cap the loop.** Plan → approve → execute; paste the failing lines instead of re-running a suite;
  `sed -n` a range instead of reading the file.
- **Ask the locator, not the map.** `perl scripts/where.pl <name>` answers "where is this" in
  one line — a Manager helper, a domain sub, a route action or path, a help topic, a declaration in
  the engine Rust, the jw/jt/jp firmware or the Android app under `android/` (Java/Kotlin/C++), or a
  file (which reports the topics covering it); `--topics` lists the help registry and `--tech <name>`
  prints the tier-2 technical brief. Reading `Index.pm` or grepping nine parts costs ~20 KB for the
  same answer.

## Running the tests

`scripts/tools/test-suite.sh` is the crew's one way to run the right tests. It resolves the repo
root from its own path, so it works from any cwd:

- **Default** — a working tree that differs from HEAD (new files included) runs the picker,
  `perl scripts/tests_for.pl --run`; a clean tree runs the full non-nightly suite,
  `perl scripts/run_tests.pl`.
- **`--full`** — force the full non-nightly suite.
- **`--nightly`** — add the `# suite: nightly` tests (`perl scripts/run_tests.pl --nightly`).
  The nightly pass is `perl qa/run.pl --profile full`, which is where the Rust gates run.
- **`--files PATH...`** — ask the picker about explicit paths.
- **`--jobs N` / `--serial` / `--quiet`** — forwarded to the runner.
- **`--dry-run`** — print the command and run nothing.

It exits with the runner's status, so a red test is a non-zero tool exit. The picker's default is
working tree vs HEAD; the pre-push hook still runs the full suite.

**Agents (local, optional, and all on the same records).** Four, plus the generators Pen can call:

- **Guide** — `help.pl`, `POST /manager/help/ask`, `subs::evaluation_model_call`. Teaches the program
  and acts: opens apps, starts music, answers what happened, is happening, or will happen. Its memory
  is the Handbook: goals, plans and journals are records like everything else. The read-only speed and
  quality report over its turn ledger is `perl scripts/guide_audit.pl` with **no `--days`** (`--json`
  for the machine form): it starts at `guide_audit_marker`, so only turns since the last completed
  audit are reviewed. Never default to `--days 7`, which ignores the marker and re-reviews turns
  already audited and fixed. Its completion/loop audit (repeated failures, the six-step cap, a staged
  write re-staged on its confirmation, a staged write for an app with a no-confirmation rule) is folded
  into that report; run `perl scripts/guide_completion_audit.pl --since <marker>` only when you need it
  alone. The first says whether the lexical/fast path looks
  sufficient or semantic retrieval is due. The thumbs feed `guide_turn.verdict`;
  `guide_turn_action_hint` names the action that worked for a similar rated question, and
  `guide_turn_lessons` appends the successful answers. `docs/guide-learning.md` records the loop, the
  six-step cap and the PDL decision.
- **Coding** — `public/js/manager/coding.js`, `templates/apps/coding_chat.html.ep`. Edits the repo,
  compiles, bumps/commits/pushes, restarts. A conversation runs in its own worktree and lands
  through `scripts/land_enqueue.pl`; the Android app now lives in `android/` in
  this tree, and the sibling checkout `jawnos-website` is a built-in plain
  project, reachable from a run whose Folder is theirs or from an absolute path
  in one of its worktrees, with its primary checkout read-only like the jawnos one; a finished run records how many commits the worktree still
  holds, the panel offers **Queue the branch**, and `scripts/coding_land_audit.pl` reports any
  worktree left ahead of the trunk (read-only). A branch that conflicts with the trunk is refused
  by the enqueue preflight (`rebase`) before a ticket, so the agent rebases its own worktree with
  `scripts/coding_rebase.pl` (fetch, name the conflicted files, `--continue`/`--abort`) and enqueues
  again; `run` still refuses a raw `git rebase`. The `land` verb does the whole finish in
  one step: it commits any uncommitted touched work, runs `scripts/land_enqueue.pl --trunk
  working --wait`, and rebases with `scripts/coding_rebase.pl` when the preflight says the
  branch conflicts or carries merge commits (a conflict leaves the rebase in place and names
  the files to resolve and call `land` again). Its tool shells carry the thread's agent id
  `coding-agent/<privacy scope>` on the shared claim board, and recent unread
  board messages (last 12 h, newest five) ride on the run's next observation (`Domain/ClaimMessages.pm`). **Compact** (the bar's button or `/compact` in the
  composer) replaces a long thread's earlier turns with a handoff note and keeps its last two, and
  a thread past 24 turns (or 96k characters, at any turn count) is compacted on its own before the
  next run starts; the prompt also caps the thread head and each observation so one long run cannot
  send the whole transcript. Stop ends the run at once: the snapshot records the Minion job
  child's pid and start token, and `/manager/coding/cancel` signals that process tree (TERM
  then KILL) and settles the run, so the step in flight, its commands and any subagent stop
  with it while what was already written stays. Compact and forget are buttons in its bar, and Access is a
  dropdown. The instruction beside
  each turn names it (`Turn 37 of 250`), and past half the budget it tells the agent to write and
  finish rather than survey; **Guard** and **Off** let one `terminal` call chain a whole survey
  (`rg …; sed …; git log …`), which replaces several turns. The locator rules do not relax
  there: a bare-name `grep` still bounces once until `locate` answers that name, and the run's
  first `grep` waits for `locate` or `semantic` in every access mode; the prompt says not to
  route around it with terminal `rg`. The configured budget is capped at 300. A run also has a
  wall-clock budget (Configure → Plat → Coding → Minutes per run, 30 minutes by default, capped
  at 240): the instruction beside each turn names the time left and past half tells the agent
  to write and finish, every tool and model call is clipped to the remaining time (the `run`
  verb gets a 600-second timeout of its own), subagents inherit the deadline, waiting for a
  person's yes pauses the clock, and a run that spends its lifetime stops with `stop_reason`
  `wall clock` and says the worktree may hold a partial change. Running tests (`test`) and
  landing (`land`) are exempt from the turn and wall-clock budgets: their turn is free and
  their wall time is added back, so a long suite or a landing queue wait does not spend the
  budget or stop the run.
  **Progress parity with the MCP thread.** The cycle budget is Turns per run and Minutes per run,
  and a progress write — a changed tracked or new file, bump, commit or land — resets the cycle's
  turns and wall clock, folding the cycle's time into a lifetime total capped at four times the
  cycle (240 turns and 120 minutes by default, like the MCP thread's lifetime ceiling). Past a
  spent cycle (write tasks only) a look is refused and only a write/patch/cat write, bump,
  commit, land, `say`/`done`, `test` and a wait run; three refused looks in a row end the run. The
  run total (`Run total: N of M turns`, `Run total: Nm of Mm left`) rides every turn's instruction.
  A write task also has a **survey budget**: after the soft limit (40 percent of Turns per run, 24
  by default, like the MCP soft line) the instruction says to stop surveying; at Turns per run
  (60 by default, the MCP hard line) a read-only reply (including a shell survey) is refused. Only
  read-only turns advance it — checks (`run`/`test`, a build-shaped `terminal`) and refused turns leave it
  where it was, and two survey refusals in a row end the run. A changed write to a
  tracked or new file (including a new file in a worktree, alone or in a batch),
  bump or commit resets it; a scratch/checkpoint write (`.shots/`), a
  no-op, a refused or rolled-back write or a write-scope subagent does not. The soft/hard limits are per conversation (`coding_survey_soft_`/`coding_survey_hard_`,
  else the mail app's, else 40% of Turns per run / Turns per run). A subagent has the same budget (see `agent`), and
  its own turn and time budget: it defaults to the run's 60 turns (up to 300)
  and the `agent` child gets the read-only investigation verbs (`list`, `read`,
  `grep`, `git`, `tests_for`, `test`, `locate`, `help`, `semantic`, `run`). A
  child may start a nested subagent with the same `agent` verb while it is below
  the depth cap (two levels below the run's own child, `$coding_child_depth = 2`),
  and one tree of nested children shares `$coding_child_tree_max = 12` spawns; a
  read-scope child may not start a write-scope child, and a nested write-scope
  child's paths must sit inside its parent's allowed paths. Each turn also carries one line of its reasoning forward (`NOTE:`), and an
  incomplete run's answer ends with a handoff (reads, writes, why it stopped) so the next run resumes instead of
  re-surveying. The thinking level is per-turn adaptive: survey continuations run at `low`, while decision
  turns (the first turn, a turn at the soft survey limit, or a turn after a write or check) run at the
  configured level, and the `NOTE:` digest carries the plan forward so the cheaper continuation does not
  lose it. Terminal commands cap at 16384 characters, so a `cat > file <<'EOF'` heredoc edit fits in one
  command. A redirect to `/dev/null` is a quiet diagnostic, not a destructive
  system-path write, and does not stage in Guard. A resumed conversation's linked worktree seeds the
  run's touched set with its uncommitted files, so the verifier and the commit include work a
  previous run left behind; the primary checkout and a person's own repo are not swept in.
  per-call ledger records the cached share of the input (`ai_spend.tokens_cached`), so a run's cache
  hit rate is read from the same table. Its read phase is also the question-answering
  surface for every JawnOS topic: the stable prompt names the prose and map sources
  (`docs/*.md`, `docs/AGENTS-notes.md`, `docs/AGENTS-facts.md`, `perl/help/topics_*.pl`,
  `qa/coding_night/agent-index.md`, `database/schema.sql`) beside the code locators.
  Investigates with read-only tools — path-scoped `grep` (a bare identifier is refused once
  until `locate` answers it), `git` diff/show/blame/log, `where.pl`/`agent_help.pl`
  (`locate`/`help`; `help` also takes `schema`, `routes`, `list` and `index`), `semantic`
  when the code index is enabled, and `tests_for`/`test` —
  and, when the conversation's **Access** is Guard or Off, one `terminal` verb,
  `screen`, `webui`, and `sql`: one read-only SELECT/WITH against the live
  `./database/jawnos.db` (one statement, no writes/DDL/PRAGMA/ATTACH, capped at
  195 rows, secret-looking columns redacted and cell values filtered for
  personal data, profanity and anatomical terms; see `docs/privacy-filter.md`).
  Guard/Off also add `web_search`
  (enabled engines flattened into up to 8 deduplicated title/URL/snippet
  results) and `web_fetch` (one public http(s) page through the same
  public-http/redirect guard and article allowlist as the Search reader, with
  readable text and up to 20 links capped at 8000 bytes). Both mark their
  output as untrusted web content and neither follows instructions inside it.
  A web_search or web_fetch step shows Open result buttons under its frame in
  the Coding chat (`public/js/manager/coding/02_panels.js`, via
  `internetLaunch` with a safe new-tab fallback). Sandbox refuses all six and
  says so in the prompt.
  The Guide's `consult_coding` (and Pen's `@Coding` sense) uses this same read-phase
  prompt and read-only toolset in a bounded batched loop, refusing writes before any
  executor; see `docs/agent-tools.md`. The levels are
  **Sandbox** (the repo tools only), **Guard** (a shell on the machine the conversation runs on;
  a command that could destroy something is staged with its reason and runs only on the person's
  yes — the OpenCode/Zed kind) and **Off** (a shell with no guard). Guard and Off also add the
  read-only diagnostics: `screen` captures the display (local, or `"host"` naming a known peer)
  and answers a `question` about it through the Vision role plus tesseract OCR; `webui` reads
  browser JS fatals (`staged_fixes`, source `js`), Terminal browser error reports and recent
  error lines from `~/manager.log`/`~/pty.log` (`mode` errors, default), tails those logs
  (`mode` logs, with `lines`/`grep`), or loads the WebUI in headless Chromium with the local
  ticket (`mode` probe, `scripts/webui_probe.js`: title, DOM state, console errors/warnings/logs,
  exceptions, failed/bad requests, the request list with status/type/duration/bytes, performance
  timing and CDP metrics, localStorage/sessionStorage (secret-looking keys masked), IndexedDB
  databases/stores/counts/sample keys, Service Worker registrations, Cache Storage names, cookie
  names, screenshot described by Vision; the probe uses a fresh headless profile, not an existing
  desktop profile). `mode` live asks the real connected page(s) on that machine (via the
  `webuiDiag` console command and `public/js/universal/09_webui_diag.js`, answered at
  `POST /manager/webui_diag` and polled from `~/.president/webui_diag`) for a snapshot from
  their actual profile and current session: frame pacing over `seconds`, every `<video>` (buffer ahead, total/dropped/corrupted frames, media advance vs wall
  time, drift, stalls), console ring, resource timing, JS heap, real localStorage/sessionStorage,
  IndexedDB, Service Workers, Cache Storage and cookie names. Use it for "the show is jittery" to
  tell dropped video frames or buffer starvation apart from JS/render jank; the live snapshot also
  prints the page's surface, hardware, open windows/apps, live timers/callbacks and DOM nodes
  when the page sends them. `mode` dom sends the `webuiDom` console command
  (`public/js/universal/10_webui_dom.js`) for a fast DOM snapshot of the real page plus optional
  literal `selector` and visible-text `text` queries (no sample window, no JavaScript evaluation,
  no screenshot). `terminal`, `screen` and
  `webui` all accept `"host"` naming a known remote machine; a peer command forwards over the
  signed agent-host rail to `/manager/agent/host/{exec,screen,webui}`, carrying the same access
  mode and Guard confirmation, so the remote machine's own shell, database, logs and display are
  reached without moving the conversation. The choice is per conversation
  and deliberate; the run record names the level and the command (a secret is masked), and the
  prompt still sends the agent to the repo's repair scripts and app routes before raw `sqlite3`.
  The read-only `media` verb inspects any image, audio or video file, PDF/office document, archive or other
  binary file inside the repo in every access level: metadata, a Vision description and local OCR for images,
  a sampled-frame contact sheet described by Vision and an audio transcript for video, local transcription for
  audio, extracted text for documents and a hex/strings preview for other binaries. It never pulls raw bytes
  into the prompt and refuses an escaping path like `read`; `read` refuses a binary file and points at `media`.
  The tool list is gated by the task's phase as well: a read-only ask offers the investigation and check
  verbs only, a write task adds the write/ship set, and an unoffered verb gets one hard refusal that
  names the allowed verbs; the same verb twice ends the run with `stop_reason: refused twice: <verb>`
  instead of looping. The IDE's **Agent** mode
  (`templates/apps/ide_agent.html.ep`, `public/js/manager/ide_agent.js`) is the
  whole-window surface for the same run: a conversation rail and inline chat;
  the chat header carries the run number `#N` and, beside it, a running line
  tally (`+N −M` lines added and removed in the conversation worktree, from
  `coding_diff_tally`), so a run that has only read still shows `+0 −0`;
  its title shows the thread's agent name shortened to seven letters
  (`subs::shorthand_name($name, 7)`) then the thread title (`George: Fix
  the build`) through `coding_agent_title` (`lib/JawnOS/Domain/Coding.pm`,
  the names registry's `coding-agent/<scope>` entry) in both
  `/manager/agents/list` and `/manager/agents/thread`, so the chat header,
  the rail row and the Agents list agree; an unnamed thread keeps the bare
  title;
  the machine picker rides the IDE toolbar beside the Files/Agent/Claims/Land
  switch, so every pill shows it (and the rail's New conversation button is the
  theme icon set add icon); its **Defaults** panel (navbar, beside Detach; an overlay under the button, model
  grouped by provider) sets model/thinking/level/access/auto-approve for new conversations (a conversation's own choices win). If the host does not answer when a task is sent, the
  panel retries the same heal three times over about ten seconds (2s/3s/5s)
  with a step line each time, then gives up, shows the peer's message, and
  puts the prompt back in the input and its draft. A conversation names a host (`local` or a peer
  signatorial); `lib/JawnOS/Domain/AgentHost.pm` and the peer-gated
  `/manager/agent/host/*` routes forward the run over the signed rail.
  `docs/agentic-mode-roadmap.md` is the living plan. Doubles as the **error watch** (Configure → Plat →
  Self-healing): reads `~/pty.log`, `manager.log` and browser fatals, stages a proposed fix, and only
  writes on Apply (or auto-Apply). One watch per house; the first machine with a model takes each error.

**The vocabulary, and the outside agent.** The Coding agent's verbs are declared
once in `perl/gb/coding_tools.jawncode`, compiled to
`perl/gb/coding_tools_generated.pl` and loaded into `@gb::coding_tools`
(`perl/gb/03_engines_and_tools.pl`); the verbs execute in
`lib/JawnOS/Domain/Coding.pm` (`coding_execute` in `lib/JawnOS/Manager/Part29.pm`)
and the subagent loop and batch rollback live in `lib/JawnOS/Domain/Coding2.pm`;
registry and offer pins are `t/1259-jawncode-coding-tools-flip.t` and
`t/1363-coding-access.t`. Both prompts filter it by surface: a row
with no `surfaces` belongs to a conversation, and the error watch lists only the
rows that name `watch`. An agent working under `AGENTS.md` has a
different harness, so its equivalent is a command rather than a verb; this table
is how the two stay parallel, and a verb added to one side gets its row here in
the same change.

| Coding agent | Outside agent (`AGENTS.md`) |
|---|---|
| `list`, `read` (range or symbol) | `read`/`glob`, `perl scripts/where.pl --body` |
| `media` (image, audio, video, document, archive and binary inspection: metadata, Vision, OCR, transcription, extracted text) | `jawnos_media` MCP tool, or `magick`/`ffprobe`/`pdftotext` through the shell |
| `grep` | `grep` |
| `git` (diff/show/blame/log) | `git` through the shell |
| `tests_for`, `test` | `perl scripts/tests_for.pl`, `perl scripts/run_tests.pl` |
| `locate`, `help` (`schema`, `routes`, `list`, `index`) | `perl scripts/where.pl`, `perl scripts/agent_help.pl` |
| `semantic` | `perl scripts/code_index.pl --query` |
| `write`, `patch` | `write`, `edit` |
| `cat` (read mode reads; write/append in python/perl/sh/bash with a language check; read mode never counts as survey progress) | `cat`, heredoc, language syntax check |
| `sql` (read-only SELECT/WITH on the live db, Guard/Off; values privacy-filtered) | `sqlite3 -readonly`, or `perl scripts/privacy_filter.pl --sql "..."` |
| `web_search`, `web_fetch` (Guard/Off) | search engine / HTTP fetch through the shell (unrestricted) |
| `run` (closed whitelist) | the shell (unrestricted) |
| `terminal` (Guard: a destructive command is staged; Off: no guard; `"host"` runs on a known peer over `/manager/agent/host/exec`) | the shell (unrestricted), `ssh` for a one-off |
| `screen` (capture display + Vision/OCR, local or `"host"` peer) | `import -window root`/`grim` then view the image, or OCR |
| `webui` (errors/logs/live headless Chromium probe + screenshot, local or `"host"` peer) | `scripts/webui_probe.js`, `~/manager.log`, `~/pty.log`, `staged_fixes` |
| `agent` | `subagent` |
| `bump`, `commit` | edit `VERSION`, `git commit` |
| `land` | commit, `scripts/land_enqueue.pl --trunk working --wait`, `scripts/coding_rebase.pl` when needed; exempt from the turn and wall-clock budget |
| `learn` | edit `perl/gb/*.jawncode` and regenerate |
| `land_enqueue` through `run` | `perl scripts/land_enqueue.pl --trunk working --wait` |
| `push`, `restart` | not a verb: the queue, and `perl scripts/restart.pl` under the rules in `AGENTS.md` |
| `goodbye` (clean thread sign-off: release claims, goodbye to leaders, leave teams/peasantry) | `jawnos_goodbye` MCP tool / `perl scripts/agent_goodbye.pl` |

Not shared on purpose: web fetch/search, image and video generation, scheduling
and the person's Search app. Those belong to the harness, Pen and the Guide; the
Coding agent is a code surface, and widening it there would widen the blast
radius of the one agent that writes and ships code. Read-only media inspection
(`media` / `jawnos_media`) is shared: both surfaces inspect images, audio,
video, documents and other binary files without generating or changing them.

**Default host and the shared rail.** A coding conversation runs on the machine it
names, and a new one defaults to the house's nightly coding box
(`__president/qa_nightly_device`, a device `all` setting) — `subs::agent_host_default()`
returns that peer, or `local` when the setting is empty, `none`, this machine, or a
name with no dialable `remote_machines` row. `/manager/agents/list` carries
`default_host`, marks the matching `hosts[]` row, and merges the default host's own
conversation registry (one bounded signed call) so a thread started there by another
device appears in every device's rail. Thread, run, cancel, approve, reject and forget
carry `host` from the panel, so a conversation picked up on the tablet reaches the host;
sleeping the laptop does not stop a run on the host.
- **Evaluation** — server-rendered rather than a client app: `templates/apps/evaluation*.ep` (the
  report block at an appointment's foot and in Configure → Misc), with `subs::evaluation_report_for`
  (`Domain/EvaluationHistory.pm`) and `subs::evaluation_model_call*` (`Domain/Ai2.pm`). Reads measures and
  the relationships between events, reports correlations and predictions; every successful report is
  sealed in `evaluation_history`, correlations require evidence to persist across reports, and the
  read-only `scripts/evaluation_correlation_audit.pl` shows what would link or prune. `docs/evaluation-history.md`
  is the schema, sealing and retention reference; `qa/evaluation-index/bench.pl` and
  `docs/evaluation-index-embedders.md` are the report-retrieval embedder benchmark, and
  `docs/evaluation-index.md` with `scripts/evaluation_index.pl` is the machine-local
  vector-only index behind the optional `analogues` block.
  It also feeds ghost appointments.
- **Pen** — `public/js/manager/pen.js` and `subs::pen_message` (`Domain/Sent.pm`); there is **no
  `pen.pl`**. General chat with memory that routes to audio, video and image generation
  (`ai_extract_generation_action`), then files the output into Studio, Marker or Music. It is the
  mailbox's assistant section as an app of its own: `pen.js` fetches `# GET /manager/pen`
  (`Controller/manager_misc10.pm`), which renders the mailbox scoped to the pen section.
  Its room senses (`pen_room_sense_answer`) read the semantic and code indexes
  through the retrieval seam (`docs/memory-index.md`, job 00000889).

**A tool the Guide needs.** The Guide may *request* a tool; the Coding agent builds a patch and a person reviews it in Configure → Plat → QA. A proposal lives in the synced `agent_tools` table; a Guide-requested binding or compiled no-code definition is validated and activated automatically, while a patch (and anything a person writes) is applied through `staged_fixes` (`source=agent_tool`) only after a person approves and merges it. A **plan** is the data path: a phrase -> typed read/action rule over known tables, columns and the read-only money action, proposed with `request_tool kind=plan`, approved then merged into `__president/data_plan_rules`, and read by `DataPlanRegistry` before the hard-coded phrases — no deploy, no model retraining. A new primitive, table, column or write still takes a binding, definition or patch. The domain is `lib/JawnOS/Domain/AgentTools.pm` (plans: `lib/JawnOS/Domain/DataPlanRegistry.pm`), the routes `lib/JawnOS/Routes/manager_agent_tools.pm` and `lib/JawnOS/Controller/manager_agent_tools.pm`, the panel `templates/configure/agent_tools.html.ep` and `public/js/manager/configure/15_agent_tools.js`, and the contract with its guards and v1 limits is `docs/agent-tools.md`. Evidence and the read-only audit are `scripts/data_questions_eval.pl` and `scripts/data_plan_audit.pl`.

**Creative apps.** Studio (`public/js/manager/studio.js`, `templates/studio`) is multitrack,
multi-input recording. Marker (`public/js/manager/marker.js`) is multilayer paint with snapshots and
playback, exports image/video, and can be dragged over a video or image as an overlay. Music
(`Music.pl`, `templates/apps/music`) plays audio and video with subtitles and streams single audio
channels, or the video, to remote machines.

**New apps.** There is no app generator. The start menu is built from the app registry (`help.pl` notes
that adding an app cannot drop it from the sheet), so the Coding agent adds one the way a person would:
a template, a route, a registry entry. Prompt it with the behaviour you want — "a new app in the start
menu that finds Bluetooth devices and adds them to Embedded so I can bind their controls to start and
stop" — and it writes, checks, bumps, and ships the code.
