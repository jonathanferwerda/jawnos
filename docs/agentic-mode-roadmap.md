# Agentic mode — roadmap

A living plan for the IDE's agentic mode: an agent-first work surface where a
coding conversation replaces the file tree, the agents keep working while the
WebUI reloads, and the person chooses which machine the agent runs on.

Status: `[ ]` not started · `[~]` in progress · `[x]` done · `[!]` blocked

## The deployment this is built for

The person is usually on the **laptop, phone or tablet**, looking at the
**localhost WebUI on that device**. The repo and the heavy work live on the
**dev machine**. So the common shape is *local UI, remote agent host*: the
device's Manager is the authenticated gateway; the dev machine's agent host owns
the repo, the worktree, the model calls and the run.

The rare thin-client case — opening the dev machine's own WebUI — must keep
working with no proxy in the path.

## Decisions

1. **Do not rewrite the agent runtime.** `perl/Coding.pl` is already a daemon
   outside the tree, with its own Minion queue and a restart exemption. Evolve
   it; do not add a second framework.
2. **The host is explicit.** A conversation names a host (`local` or a
   `remote_machines.signatorial`). The Manager proxies over the signed peer rail.
3. **Append-only live state.** The run snapshot stays small; live thinking and
   child events go to an append-only stream so several writers never clobber one
   JSON blob.
4. **Worktrees before concurrency.** One checkout cannot host two writing
   agents. Parallel conversations require a worktree each; until then, one
   active run per host is an honest limit.
5. **The UI reuses the existing renderers.** `codingChatStepsShow`,
   `codingChatThoughtShow`, `codingChatSubagentShow`, `codingChatNow` and
   `codingChatLive` already render steps, thinking and subagents. The mode is a
   new surface for them, not a new chat implementation.
6. **No arbitrary shell by default.** The tool allowlist stays; new tools
   (`grep`/`rg`, read-only git, the locator) are added deliberately. A shell is
   a per-conversation opt-in (`Access: Off`), and a command that could destroy
   something still stages for the person's yes.

## Phases

### Phase 1 — the mode shell `[x]`

The visible product, using today's run API.

- `[x]` `ide.mode` setting (`files` | `agent` | `claims`; a legacy `land` migrates to `claims` on the Land
  subpill) and a mode switch in the IDE navbar (Files | Agent | Claims). The remote machine picker rides
  that navbar beside the switch, so every pill shows it, and the Agent rail's New conversation button is
  the theme icon set add icon. The IDE stamps its current pill as `data-workspace-section` (synced on
  every mode switch), so the claim board relay reaches a machine with the IDE Claims pane open, and
  the Claims Land subpill stamps `land` so the landing queue authority pushes its summary to one with
  that subpill open; each target stores the pushed state and its local websocket nudge refreshes the
  pane at once.
- `[x]` The Claims pane's Land subpill shows the developer landing queue in the IDE (`#ide_land` inside
  the Claims pane, `public/js/manager/ide_land.js`), moved out of Configure -> Plat -> QA; the card
  (Live, Last finished, History with From/To and a 1,000-ticket splice) is the same summary route,
  scoped to the IDE window. The QA authority's watcher (five-second local check, remote fallback
  throttled to 25s) relays a changed summary to target machines over
  `POST /manager/agent_tools/landing_queue_peer` and nudges their tabs. A legacy `land` is accepted
  by `POST /manager/ide/mode` and maps to `claims`, and `templates/configure/landing_queue.html.ep`
  plus `public/js/manager/configure/16_landing_queue.js` are gone. The panel covers itself with the
  same loading spinner until its first summary lands (`landQueueLoadingShow`). While a wave is in its suite, the card
  reads Tests done/total from the coordinator's progress sidecar; the watcher pushes only that counter as a
  `land_queue_progress` websocket frame and the row updates in place, and the updated age is a live `.time` span.
- `[x]` Claims mode (the shared claim board) is the IDE's third mode beside Files and Agent;
  the board was removed from the Intelligence app and the relay push nudges an open IDE Claims
  pane (`ideClaimsPushed`); the roster target check now watches both Intelligence on `agents` and
  the IDE on `claims`. Switching pills paints a loading pane with a spinner at once
  (`ideModeLoadingPaint`); the Claims first paint on a machine without the checkout takes the last
  relayed board (`prefer_cache`) and its poll brings the live board. Its job board is a **Progress**
  report: one card per project (a root job with children, or a roadmap root) with its slice tree
  rolled up into done, in progress and open counts and a bar. Agents post discovered work automatically: the Coding
  agent's `job` verb and the `jawnos_jobs` MCP tool post, phase and complete jobs. The Claims
  pane's pills split Progress, Claims and Teams; each project, slice and claim has thumbs up/down and a double-click
  trash can (`vote`/`delete`). Pressing a project or slice opens its job and slice tree in a detail
  drawer beside the polled board (`GET /manager/intelligence/claims/job`, action `92015`);
  sub-slices nest inside their parent's progress row. **Break into
  slices** in the drawer asks the coding-assistant role for child slices, shows a ticked
  preview and posts only the accepted slices. **Make prompt** builds an editable deterministic
  prompt and **Start thread** queues it on the coding agent, links the slice job and opens the
  conversation in Agent mode; **View Agent** returns to an existing one and replaces **Send to
  Agent** / **Prompt to Agent** once a slice has a thread. **Start ready slices**
  lists the child slices whose dependencies are done and whose paths do not overlap a running
  slice, with an editable prompt each and the blocked reasons; **Start selected threads** starts
  the ticked ones and re-checks the gate for each. The design is in `docs/roadmap-slices.md`. A
  right-click (or long-press) menu on Roadmap cards, Graph nodes/slices, Audit rows and drawer
  slices offers **Send to Agent** (start the slice thread now) and **Prompt to Agent** (stage the
  deterministic prompt in a fresh Agent conversation; Enter sends it through the cacheable coding
  chat run and links the slice to that conversation); the same two actions sit in the drawer, and
  a threaded slice shows **View Agent** instead in both the drawer and the menu.
- `[x]` `templates/apps/ide_agent.html.ep`: conversation rail + inline chat.
- `[x]` `public/js/manager/ide_agent.js`: list, select, hydrate, reattach,
  mode toggle; reuse the `codingChat*` renderers.
- `[x]` The chat header names the run number `#N` and, beside it, the
  conversation worktree's lines added and removed (`+N −M`; `+0 −0` before
  any write), from `coding_run_view`'s `diff` (`coding_diff_tally`) and the
  push frame's `coding_diff`.
- `[x]` The chat header title shows the thread's agent name shortened to
  seven letters (`subs::shorthand_name($name, 7)`) then the thread title
  (`George: Fix the build`) when the thread's agent has taken a name
  (`coding_agent_title`, `lib/JawnOS/Domain/Coding.pm`, from the names
  registry's `coding-agent/<scope>` entry), in `/manager/agents/list` and
  `/manager/agents/thread`; an unnamed thread keeps the bare title.
- `[x]` In agent mode, do not mount the floating `apps/coding_chat`; keep the
  floating panel for other apps (terminal) for now.
- `[x]` Help topic (`perl/help/topics_apps.pl`, `ide`) updated in the same
  change.
- Touch: `templates/ide.html.ep`, new `templates/apps/ide_agent.html.ep`, new
  `public/js/manager/ide_agent.js`, `lib/JawnOS/Manager/Part24.pm`,
  `lib/JawnOS/Controller/manager_misc9.pm`, `lib/JawnOS/Routes/manager_misc9.pm`,
  `lib/JawnOS/Manager/Core1_tables_hooks.pm` (now also `/js/manager/ide_land.js`), new `t/` test.

### Phase 2 — live subagents `[x]`

- `[x]` A child streams its reasoning and current step while it runs, not only
  its finished summary.
- `[x]` The parent merges child events into `current.subagents.children[]`
  without rewriting the parent snapshot from the child.
- `[x]` The rail/chat renders a live child tree; thinking is capped and
  throttled.
- `[x]` Inline guard: `codingChatArmAll` skips `.coding_chat[inline]` so the
  IDE panel is never floated.
- Touch: `lib/JawnOS/Domain/Coding.pm`, `public/js/manager/coding/02_panels.js`,
  `t/103-coding-subagent.t`. The subagent harness also isolates the shared claim
  board (`claim_message_common_dir`), so a test run never reads another thread's
  messages.

### Phase 3 — choose the host `[x]`

- `[x]` Host registry: local + peers, with `{ signatorial, hostname, repo,
  alive, version, queue }`.
- `[x]` A conversation stores `agent_host_<conversation>`.
- `[x]` Signed peer routes: `/manager/agent/host/{heal,run,cancel,approve,
  reject,forget,thread,agents,hosts}`, gated by `peer_verify` +
  `peer_allows('trusted')` like `POST /manager/crew/job`.
- `[x]` The browser routes accept `host`; local/absent behaves as today,
  remote forwards and returns the host's JSON unchanged.
- `[x]` Remote conversations appear in the rail; their thread and state are
  proxied. A remote heal also writes a local registry row so the row survives
  a reload; a conversation created on the host by another client is not merged
  yet.
- `[x]` The toolbar's machine picker (on every pill: Files, Agent and
  Claims) lists This machine and the peers; the choice rides the next task and is
  remembered with the thread.
- `[x]` A remote host does not require a model on the local device; the host
  enforces its own.
- `[x]` v1 live updates are polling.
- `[ ]` Follow-up: relay `coding_run` pushes from a remote host to the local
  pages, and merge the host's full registry (threads started on the host).
- Touch: new `lib/JawnOS/Domain/AgentHost.pm`, new
  `lib/JawnOS/Routes/manager_agent_host.pm`, new
  `lib/JawnOS/Controller/manager_agent_host.pm`,
  `lib/JawnOS/Controller/manager_misc11.pm`,
  `lib/JawnOS/Routes/manager_misc11.pm`, `lib/JawnOS/Domain/Loader.pm`,
  `perl/crew.pl` (host ability), new `t/` test.

### Phase 4 — concurrent conversations and continuity `[x]`

The always-on host is the point. The nightly coding box
(`__president/qa_nightly_device`) is the default host; a conversation started
there keeps running when the laptop sleeps. Every device's rail lists that
host's conversations, so the person can move from laptop to tablet to phone and
pick the same threads back up.

Worktrees and concurrency:

- `[x]` A conversation runs in its own worktree: `~/jawnos/.worktrees/coding-<name>`
  on `agent/coding-<name>` from `origin/working` (the coding night's pattern).
- `[x]` `coding_repo()` honours a per-run override set at job start, so
  `coding_path`, the tools, review and commit all resolve in that worktree.
- `[x]` A second ask for a conversation that already has a run in flight is
  refused with a clear message (one writer per conversation).
- `[x]` `perl/Coding.pl` consumes the `coding` queue with a small pool
  (`coding_workers` in config, clamped 1..4, default 2); worktrees keep the
  writers apart and a small lock serialises `git worktree add`.
- `[x]` `commit` commits in the worktree; `push` and `restart` refuse a worktree
  and point at `land_enqueue.pl --trunk working --wait`.
- `[x]` A settled run records whether its branch reached the queue: it counts
  the commits ahead of `origin/working`, the panel offers **Queue the branch**
  (`POST /manager/coding/land`, forwarded to the host that owns the run), and
  `scripts/coding_land_audit.pl` reports every worktree still ahead of the trunk
  without touching it.
- `[ ]` Follow-up: refresh a conversation's worktree branch when its last branch
  already landed, instead of reusing the old branch as-is.
- Touch: `lib/JawnOS/Domain/Coding.pm`, `lib/JawnOS/Domain/Misc.pm`,
  `perl/Coding.pl`, `t/100`, `t/103`, `t/1195`.

Host default and continuity:

- `[x]` `agent_host_default()` reads `qa_nightly_device`; local when it is
  empty, `none`, or this machine, otherwise that peer.
- `[x]` `agent_host_rows()` marks the default; `/manager/agents/list` returns
  `default_host`, and the toolbar's machine picker preselects it for a new conversation.
- `[x]` The host's `/manager/agent/host/agents` returns shaped rows with state
  and host; the local list merges the default host's conversations, deduped.
- `[x]` Thread/run/cancel/approve/reject/forget carry `host` from the panel on
  every device, so a conversation picked up on the tablet reaches the host.
- `[x]` The floating Coding agent panels (terminal and IDE) follow the same
  machine picker: `codingChatHost` reads `ide_host_chosen` and the house
  `default_host`, so their heal/run/stop/config/compact/forget calls forward to
  the chosen host and the IDE picker updates every open coding panel. The
  idle-wake tick forwards a remote thread's team-assign wake to the host's
  `POST /manager/agent/host/wake` (action 41220).
- `[x]` Help and the roadmap say the agents run on the chosen host; sleeping a
  laptop does not stop them.
- `[x]` Follow-up: merge every host's registry (not only the default) and cache
  the merge so a slow peer cannot delay the rail.
- Touch: `lib/JawnOS/Domain/AgentHost.pm`,
  `lib/JawnOS/Controller/manager_misc11.pm`,
  `lib/JawnOS/Controller/manager_agent_host.pm`,
  `lib/JawnOS/Domain/Loader.pm`, `public/js/manager/ide_agent.js`,
  `public/js/manager/coding.js`, `public/js/manager/coding/02_panels.js`,
  `perl/help/topics_apps.pl`, `t/1193`, `t/1194`.

### Phase 5 — durable store and tools `[x]`

Store:

- `[x]` New main-DB tables `agent_conversation`, `agent_turn`, `agent_run`,
  `agent_step`, each carrying `ost` and `server_time`; added to
  `database/schema.sql` and `lib/JawnOS/Domain/Migrations.pm`.
- `[x]` Migrate the `coding_conversation_*`, `guide_conversation_*` and
  `agent_conversations` settings on first use; keep a settings fallback for an
  unmigrated host.
- `[x]` Lift the 20-turn cap: store up to 200 turns per conversation; the model
  context keeps the last 40.
- `[x]` Dual-write the live run snapshot into `agent_run`/`agent_step` so the
  history survives, while the panel keeps the settings snapshot for now.
- `[x]` Move the raw steps out of the database: each run's steps append whole
  to `database/coding-runs/<run_id>.jsonl` (`agent_store_transcript_*`), the
  `agent_step` rows keep only a slim digest (≤240-char observation/reasoning,
  deep-slimmed action/subagent JSON), the settings snapshot carries no step
  list and is deleted when a run finishes, and loads rebuild steps from the
  transcript first. `scripts/coding_transcript_migrate.pl` (dry-run default)
  backfills transcripts from existing rows, strips legacy step lists from
  `agent_run.state_json`, slims `agent_step`, deletes finished snapshots,
  and optionally VACUUMs. Completed IO (task + final answer) stays in
  `agent_turn`.
- `[x]` Keep the Guide's per-turn warranty in `agent_turn`, so expiry still
  filters a stored thread.
- Touch: `lib/JawnOS/Domain/AgentStore.pm`, `Coding.pm`, `Part29.pm`
  (conversation/registry functions only), `Loader.pm`, `database/schema.sql`,
  `Migrations.pm`, `t/100`, `t/1196`.

Tools:

- `[x]` `grep` (rg/grep, path-scoped, capped), `git` (read-only
  diff/show/blame/log), `test` and `tests_for` (scoped runner), `locate` and
  `help` (where.pl / agent_help.pl).
- `[x]` Describe them in `@gb::coding_tools` and the coding prompt; keep the
  error-watch propose prompt read-only.
- `[x]` One table, filtered by surface: a row with no `surfaces` belongs to a
  conversation, `watch` marks the error watch's rows, and both prompts filter
  that table instead of keeping their own lists. `push` and `restart` are gone
  from the list: a conversation's worktree lands through the queue, so the rows
  only spent a turn being refused.
- `[x]` The declaration itself is jawncode: `perl/gb/coding_tools.jawncode`
  carries the `:coding`/`:watch` surfaces and each verb's description, the
  emitter writes `perl/gb/coding_tools_generated.pl`, and the fallback keeps
  the JSON example (the language's example form is a grounded utterance).
  `--coding-out`/`--coding-check` and `--coding-module-check` pin the chain;
  `t/1259` proves the source bootstraps byte-for-byte and the runtime matches it.
- `[x]` A search has a next move. A name-shaped grep bounces per name to
  `locate` (in a batch too, where `[locate X, grep X]` is the intended pair),
  a missed grep names semantic for a phrase and locate for a name, `semantic`
  cannot share a batch with `grep`, and `read` with `"outline":true` maps a
  file in one step. `scripts/coding_tools_audit.pl` prices identifier greps,
  empty greps and reads per patch so the next probe measures it.
- `[x]` The ledger records what caching bought: `ai_spend.tokens_cached` (and
  the cache write where a provider reports it) is parsed from Anthropic,
  OpenAI/DeepSeek and Gemini usage, the run view carries the rate and the panel
  shows it on the input count, and `scripts/coding_tools_audit.pl` prices the
  cached share per mode. A long thread can be compacted from the panel or with
  `/compact`: the handoff note and its last two turns replace the transcript,
  and a thread past 24 turns (or 96k characters, at any turn count) is compacted
  on its own before the next run. Stop, compact and forget are buttons. Each turn's instruction
  names the turn and the budget (capped at 300), and past half it tells the
  agent to write and finish instead of surveying; the run also has a wall-clock budget
  (Configure → Plat → Coding → Minutes per run, 30 minutes by default, capped at 240) whose
  time left rides the same instruction, with tools and model calls clipped to it, subagents
  inheriting the deadline and a wait for the person's yes pausing the clock; with Guard or Off one
  `terminal` call may chain a whole survey, so several reads cost one turn. A progress write
  (a changed tracked or new file, bump, commit or land) resets the cycle's turns and wall clock,
  with a lifetime cap four times the cycle (240 turns / 120 minutes): the MCP thread's cycle
  rule, so a long job that keeps writing is not cut off mid-work. A write task also has a survey
  budget: 40 percent of Turns per run earns a warning (24 by default) and Turns per run
  refuses a read-only reply (60 by default; the same 40%/hard numbers as the MCP thread), and
  past a spent cycle a look is refused while a write resets it; a changed write to a
  tracked or new file (a worktree new file included), bump or commit resets it (a scratch/checkpoint write, a no-op, a
  refused write or a write-scope subagent does not), and a write of identical
  content reports `no change` and does not reset it; the MCP thread follows the same
  Turns per run and Minutes per run limits (hard at those values, soft at 40%,
  lifetime cap four times hard);
  the thinking level is per-turn adaptive (survey continuations at `low`, decision turns at the configured
  level, the `NOTE:` digest carrying the plan), and terminal commands cap at 16384 characters so heredoc edits fit.
  Only read-only turns advance it (checks and refused turns do not; a
  build-shaped `terminal` is a check, a survey-shaped one a look), two
  refusals in a row end the run, and the limits are configurable per
  conversation or house-wide. A subagent has the same guardrails, not a
  smaller set: its default turn budget is the run's 60 (up to 300, Configure
  → Plat → Coding → Turns per subagent), it gets a research survey budget of
  its own on the MCP side, and its `agent` toolset is the read-only
  investigation verbs (`list`, `read`, `grep`, `git`, `tests_for`, `test`,
  `locate`, `help`, `semantic`, `run`), with a write-scope child adding
  `write`/`patch` inside its allowed paths and a survey budget like a write
  run. A child may nest a subagent of its own with the same `agent` verb while
  it is below the depth cap (two levels below the run's own child), up to
  twelve spawns in one nested tree; a read-scope child may not start a
  write-scope one, and nested write paths stay inside the parent's allowed
  paths. Each turn's reasoning leaves one `NOTE:` line
  for the next turn, and an incomplete run's final answer carries a handoff
  (reads/writes/why it stopped) into the next run.
  A redirect to `/dev/null` is not staged as a system-path write. A resumed
  conversation's linked worktree seeds the run's touched set with its
  uncommitted files, so the commit includes the prior run's work instead of
  stranding it.
- `[x]` Read-only `sql` tool (Guard/Off only) against the conversation host's
  live `./database/jawnos.db`: one SELECT or WITH ... SELECT, no writes, DDL,
  PRAGMA or ATTACH, capped at 195 rows, secret-looking columns redacted; Sandbox
  refuses it and the prompt says so. The Coding agent's prompt also names the
  prose/schema/repository-map sources and routes live-data questions to `sql`,
  `webui`, `screen` or an app's read route/audit script.
- `[x]` `web_search` and `web_fetch` (Guard/Off only) run server-side on the
  conversation host, never through the browser: search flattens the enabled
  engines into capped deduplicated title/URL/snippet results; fetch reads one
  public http(s) page through `search_read_page` and the public-http guard
  (redirects re-checked, loopback/LAN/metadata refused, HTML/plain text only,
  2 MB body cap) and returns readable text plus links capped at 8000 bytes.
  Both mark output as untrusted web content and the prompt forbids following
  instructions inside it. Their step frames carry Open result buttons that open
  the address in the browser (internetLaunch, or a safe new tab).
- `[x]` A refused rebase has a sanctioned path: `scripts/coding_rebase.pl`
  fetches `origin/working` and rebases the conversation worktree, stops on a
  conflict naming the files, stages a resolved file on `--continue` (refusing
  leftover markers) and restores the branch on `--abort`. The coding prompt
  names it and the coordinator's refusal points at it, since `run` still
  refuses a raw `git rebase`.
- Touch: `perl/gb/03_engines_and_tools.pl`, `perl/gb/coding_tools.jawncode`,
  `perl/help.pl`, `lib/JawnOS/Manager/Part29.pm` (coding_execute), `t/1197`,
  `t/1232`, `t/1259`, `scripts/coding_rebase.pl`.

Follow-ups: refresh a landed conversation's worktree branch; an optional ACP
adapter. (`agent_step` as an append-only stream landed as the JSONL transcript
above, with `agent_step` itself reduced to the digest index.)
`rg` 14.1.1 is installed and declared as a dependency
(`scripts/jawnos_deps.pl`, `docs/install.md`, `docs/THIRD-PARTY.md`).

### Phase 6 — a source-code index for the agent `[ ]`

The agent finds code by name with `locate`/`help`/`grep`; it still spends many
`read` turns understanding a vague request. The Guide's semantic index
(`Semantic.pm`, `scripts/semantic_index.pl`) ranks **help topics**, not source,
so it cannot answer "where is the home spot chosen". A provisional `semantic`
coding tool over that index (v0.1.5344) returned taskbar/dock for a companion
question and correlated with this model falling into tool-call XML; it stays
opt-in until this phase. This phase builds a **separate code index** and a
coding-only tool.

**Why separate.** The help index is a synced, house-wide catalogue of ~147
topics. The code index is a large, machine-local, rapidly changing view of the
tree. They differ in corpus, size, refresh cadence and consumer; do not fold
them together. The shared embed hub (`docs/embed-hub.md`, `ks5`/`hub`) is the
compute. The semantic effort (hub, incremental re-embed, accuracy tests) owns
that interface; this phase consumes it and does not change it.

**Hosting (decided 2026-12-11).** Separate indexes; do not merge them.

| Piece | Where | Embeddings | Storage |
|---|---|---|---|
| Guide index | each device | the **hub** (`ollama_embed_url`) | `run/semantic_index.json` (unchanged) |
| Code index | **`dev` only** | `dev`'s local Ollama for the bulk build; the hub only for small increments | `run/code_index.db` (SQLite) |
| Jobs | separate | `semantic_index_run` vs a new `code_index_run` | separate report/status |

Why: the hub is a serial pipe (`OLLAMA_NUM_PARALLEL: "1"`, one loaded model,
batch 32). A full code build (10–15k chunks, hours) would queue every Guide
embedding behind it, and a second code model would force the Guide's model to
unload/reload (`OLLAMA_MAX_LOADED_MODELS: "1"`). The repo and the coding worker
are on `dev`, so its index is local and its bulk build uses its own daemon; the
Guide's small per-device index keeps the hub.


**Design.**

1. **Corpus:** tracked source — `lib/` (467 files), `perl/` (91),
   `public/js/` (331), `templates/` (349), `scripts/` (233); `t/` (1,328)
   optional. Skip generated/vendored (`.pio/`, `build/`, `node_modules/`,
   `.worktrees/`, `releases/`, `database/`).
2. **Chunk at the symbol, not the file or a line window:** one chunk per Perl
   `sub`, JS `function`/method, template section, with its doc comment and a
   header `path kind name` (the line range lives in the row's columns and never
   in the embedded text, or a shift above a symbol would re-embed it). Cap the
   body to the embedder's window:
   the shipped default `granite-embedding:278m` has a 512-token context, so the
   cap is **1,600 chars** (a larger cap is silently truncated by the model). A
   chunk also carries a deterministic **words line** (path + symbol + doc words
   and the body's string literals) for the lexical half of the score. ~10–15k
   chunks here.
3. **Embed** through the hub (`nomic-embed-text`, 768-d) via `_semantic_embed`.
4. **Store in SQLite**, not the monolithic JSON: `code_chunk` (`id`, `path`,
   `start`, `end`, `kind`, `symbol`, `text_hash`, `vector BLOB` float32,
   `indexed_commit`). ~3 KB/chunk → ~40 MB. PDL cosine is milliseconds; pure
   Perl over 10–15k×768 is ~0.1–1 s.
5. **Maintain incrementally:** stable id `path#symbol`; on each landed wave,
   diff `origin/working`, re-chunk changed files, upsert changed chunks, delete
   removed. `semantic_build` already reuses a vector by `id` + `text_hash`
   (`Semantic.pm:491`); the work is the delta, not the tree. **Built
   2026-12-12:** the landing coordinator refreshes from the train worktree
   after a wave (`refresh_code_index`), so the index is on the tip the coding
   agents branch from; the slow loop (`code_index_tick`, under
   `run/code_index.lock`) is the safety net for a missed landing or a restart.
   The default checkout tracks `origin/working`, not its own `HEAD` (main);
   another repository follows its `HEAD`. A model mismatch never starts a full
   re-embed. A **source fingerprint** records the indexed files at the committed
   tree, so `code_index_due` ignores docs-only landings and app version bumps;
   on a clean commit tree `git diff --name-only base..target` re-chunks only
   changed files and keeps the rest, so a same-commit job/message tick re-chunks
   no code. Tests stay in the surface. The old Android app index is skipped by
   `app_build.pl` in the monorepo and in linked worktrees.
6. **Query and tool:** `{"action":"semantic","query":…}` returns
   `path:start-end  symbol  kind  score` plus the first line, top 6–8; the
   agent then `read`s that range. Best result is hybrid: `locate`/lexical/
   `tests_for` to narrow, the embedding to rerank.
7. **Index the trunk**, return repo-relative paths; the agent's worktree is a
   copy, so the same paths resolve.

**Estimates (measured on `dev`, 2026-12-11).**

- 16 chunks × ~1.4 KB cold: **14 s** (~1–2 chunks/s, includes model load).
- The same set again with the previous index: **`embedded=0`, 0 s**.
- Full symbol-level build: ~2–4 h on CPU (less on GPU); file-level ~45–75 min.
- Incremental per landed wave: a handful of chunks, **seconds**.
- Hundreds of commits/day is feasible **only** with the incremental path +
  SQLite. Re-embedding all files per commit, or rewriting a 60–90 MB JSON per
  commit, is not.

**Experiments (done 2026-12-11).** Full results, the gold set and the misses:
`docs/code-index-embedders.md`; harness `qa/code-index/bench.pl`.

- `[x]` Symbol-chunk the coding surface and compare five embedders on build
  speed and retrieval (210 chunks, 19 queries): granite-278m **2.66 chunks/s,
  top-1 15/19, top-3 17/19, 768-d**; all-minilm 4.38/s but 11/19; nomic 1.02/s
  and 10/19; mxbai 0.59/s, 15/19; qwen3 0.30/s, 15/19.
- `[x]` Guide index alone vs merged with the code docs: **71 s / 1.58 MB alone,
  188 s / 4.76 MB merged, 1–2 s unchanged**. Adding code roughly triples the
  Guide's build and size, so the indexes stay separate.
- `[x]` A `dev`-local bulk build, not the hub (the hub is `NUM_PARALLEL: "1"`);
  the hub only for small increments.

**Built (2026-12-12, worktree `agent/code-index-core`).** The A/B regression
fixed the consumer, not the corpus:

- **Two switches.** `mail/coding_semantic` enables the explicit `semantic` tool;
  `mail/coding_semantic_prompt` (default off) enables the automatic prompt
  block. Before, one setting gated both, so the block forced the tool on and the
  tool was still never called.
- **The hint is for a vague first ask.** `coding_semantic_hint_wanted` skips it
  when the task already names a path or a symbol, or when there is a prior
  thread. The injected header now says "this is the code as it stands" rather
  than telling the agent to re-read, which contradicted the prompt's no-re-read
  rule.
- **Query shaping and hybrid rerank.** The embedding query is the substantive
  prose (meta sentences like "add a test" / "do not commit" are dropped, capped
  at 400 chars). Results combine **0.75·cosine + 0.25·lexical** over the chunk's
  words, path and name; the prompt block asks for a 0.55 floor and at most four
  chunks per path (a file can hold the edit site and its neighbours). The tool's
  result shape is unchanged.
- **Chunk window and words.** Chunks cap at **1,600 chars** (granite's 512-token
  context) and carry an 80-word line: the body's filtered string literals first,
  then the symbol, the path, and either the adjacent doc or — only for a long
  (≥400-char) function with no adjacent doc — the comment text in the preceding
  ~80 lines, so a doc comment 60 lines away still counts but a 3-line wrapper
  cannot borrow it. A stored vector is reused only for the same `meta.model`, so
  a model swap re-embeds rather than leaving rows the query silently drops. The
  prompt block reads up to 10,000 chars (so a matched function arrives whole;
  the token cost is per vague first ask) and keeps the last ~300 when a range is
  still trimmed.

Still open: a windowed split for functions longer than one chunk (they are
currently truncated at 1,600 chars), and choosing the shipped embedder (granite
won the first bake-off; the A/B verdict is below). Phase 6 stays `[ ]`.

**A/B verdict (2026-12-12).** Four post-fix rounds plus the four original pairs
(31 runs). The original "semantic is 2x worse" was one pair, not the feature:
three of four original pairs were cheaper with semantic (ab 8.5M→4.3M, ab2
3.5M→0.2M, ab3 0.90M→0.59M); only ab5, the first pair with the automatic
block, regressed (756k→2.13M, 33→79 calls). The tool itself never caused it.

After the fixes and the prompt rewrite ("my first move is semantic, not grep"),
the 5-trial rounds give:

| arm | tokens | calls | wall | greps | semantic/run | failures |
|---|---|---|---|---|---|---|
| tool | 406–437k | 25 | 30–57s | 3.8–4.2 | 1.2 | 0 |
| block | 375–425k | 22–23 | 33–41s | 3.6–5.2 | 0 | 0 |
| off | 400–459k | 26 | 38–41s | 7.2–8.4 | 0 | 0 in r2/r3 (a give-up in r0, an error in r1) |
| both | 744k | 33 | 40s | 5.6 | 0.8 | 0, but 2 of 5 runs at 55–56 calls / 1.2–1.6M |

The embedding model is **not a token or time saver**: tool and block sit at
parity with off, and cloud latency moves the round-to-round winner. Its durable
effect is **search behaviour and reliability** — about half the greps of off and
no hard failures in the post-fix rounds. The block delivers that without asking
the model to choose; the tool is cheaper on prompt tokens and, after the rewrite,
fires every run. Both together is not additive (the model keeps confirming and
over-patches), so it stays off. Ship **tool on, block off**; **block only** is the
close, stable alternative. Phase 6 stays `[ ]` for the windowed split and the
embedder choice.

**Superseded in part (2026-12-12, later).** Post-batch A/B rounds on the edit
task (4 interleaved trials per arm) put block-only at roughly half the tool arm's
tokens and calls at equal reliability (121-128: block 3/4 clean, median 641k
tokens vs tool 4/4, 1508k; final windowed round 129-140: both 3/4 at 1417k
median, block 2/4, tool 1/4 - confounded by concurrent landings, n=4). The
shipped default on this machine is now **block only** (`coding_semantic` off,
`coding_semantic_prompt` on). The windowed split shipped (v0.1.5530: `name~N`
window chunks past the 1600-char cap; index 11,487 -> 16,822 chunks). Every run
now snapshots its mode and tool mix (`semantic_mode` in run state, panel summary
line), priced over time by `scripts/coding_tools_audit.pl`. Phase 6 stays `[ ]`
for the embedder choice.


**Saving tokens and time (2026-12-12, discussion).** The A/B says the semantic
layer is not the cost: the normal runs are ~25 calls / ~5 patches, and the
expensive ones are 55–56 calls / 12–19 patches — rework, not search. A better
embedder would not have touched those. The leverage is turns and patches:

- **Context bundle.** Make `semantic` return the top hit's code plus the
  `tests_for` paths for its source and the app's help topic, not just
  `path:start-end`. That removes the follow-up read, the `tests_for` call and the
  help search — 2–4 turns on the "add a test / update the help topic" class —
  and reuses `scripts/tests_for.pl` and `scripts/agent_help.pl`.
- **Post-patch syntax gate.** Run `perl -c` and `node --check` (and a template
  compile) after a patch and refuse a broken file. The 2M-token runs were patch
  collisions and a damaged JS file; stopping after the first bad patch is the
  largest available saving.
- **Hybrid FTS5/BM25 + vector (built 2026-12-12).** `path`, `name` and `words`
  are mirrored into an FTS5 `chunk_fts` table in the build transaction; the
  query combines **0.6·cosine + 0.2·lexical + 0.2·BM25** (BM25 normalised
  0..1 across the candidates) and keeps **0.75/0.25 cosine + lexical** as the
  fallback when FTS5 is absent or no term survives. Next lever: the sharper top
  2 lets the block carry two functions instead of four. The FTS5 pattern is the
  one in `AgentTools.pm` (`jawncode_index_fts`).
- **Call/reference graph.** From the top hit, include callers/callees and the
  state it writes (the menu case still grepped for
  `thejawnCompanionManualSpot`), so the edit site's dependencies arrive with it.
- **Repo map.** A compact symbol map for the top file (names + ranges) instead
  of four full functions cuts the block from ~6.8k chars to ~1–2k, at the cost
  of a read turn; aider-style and task-dependent.
- **Code-specific embedder / longer window.** The bake-off's next lever, but
  retrieval already ranks the A/B task #1; marginal unless recall fails.
- **Exact-name short-circuit and query cache.** If the query names a symbol, run
  `where.pl` first and skip the embed; key the embed by task hash + commit.

What will not help: a bigger embedder alone; enabling both switches (measured
744k, 33 calls, 8.6 patches, two 55–56-call runaways); indexing more of the tree
without a map; a second LLM reranker.

Try first: the context bundle and the post-patch syntax gate, then FTS5 if the
bundle still carries neighbours. Score the next A/B on calls and patches
(25 → ~18–20, 5 → 3–4, and no 2M tail), not on grep count.

**Open questions.**

- **Embedder:** `nomic-embed-text` is general; a code embedder
  (`nomic-embed-code`, `jina-code`, `Qwen3-Embedding`) may rank better. Compare
  in the semantic accuracy tests.
- **Scope:** include `t/`? (the agent reads tests often) — likely yes.
- **Chunk bodies:** signature + doc comment only, or the body capped? The body
  improves recall but costs vectors.
- **Where it runs:** the landing coordinator refreshes the delta from the train
  tip on each wave; the slow loop (`code_index_tick`, next to
  `semantic_index_tick`) catches a missed landing or a restart.
  `indexed_commit` makes a lag visible. A model mismatch is left to an explicit
  build, never the loop.
- **Storage:** SQLite `BLOB` now; a vector extension or ANN only if it grows.

**Risks.**

- **Code embedding quality:** meaning in code is harder than prose; hybrid
  lexical + embedding limits the damage.
- **Churn:** the tree changes hundreds of times a day; a full rebuild per
  commit is infeasible, so the delta is the design.
- **Model stability:** a tool's presence correlated with this model emitting
  tool-call XML; keep the tool opt-in per model until the accuracy tests say it
  helps.
- **Duplication:** share `_semantic_embed`, the hub and the reuse rule; keep the
  code index and its tests separate from the help index.

**Touch (when built):** a `CodeIndex` domain (or an extension of
`SemanticIndex`), a schema migration, the `semantic` branch in `coding_execute`
(pointed at the code index), the `semantic` tool row, the prompt line, and a
`t/` test with a fixture corpus.

## Contracts

These are the shapes the UI and the backend agree on. Keep them in step.

### `/manager/agents/list` row

```json
{
  "kind": "coding",
  "name": "ide",
  "title": "Fix the parser",
  "preview": "…",
  "updated": 1730000000000,
  "state": "active",
  "host": "local"
}
```

`state` is the latest run's state: `queued`, `active`, `thinking`,
`subagents`, `awaiting_approval`, `finished`, `failed`, `stale`, or `none`.
`host` is `local` or a peer signatorial. The list response also carries
`default_host` (the nightly coding box, or `local`) and each `hosts[]` row may
carry `default => 1`.

### `host` parameter

`local` (default) or a `remote_machines.signatorial`. The browser routes accept
it on heal/run/cancel/approve/reject/forget/thread; the peer routes receive the
caller's signatorial in the query string and verify the signature.

### Live child event

```json
{ "at": 1730000000000, "kind": "thinking|acting|done", "slot": 0,
  "task": "…", "reasoning": "…", "step": "Read lib/…", "said": "…" }
```

Children write their own stream; the parent merges. Never write the parent
snapshot from a child.

## Risks

- **Worktree reuse**: a conversation's worktree branch is reused as-is; if it
  already landed it may be behind the trunk until the lander rebases it.
- **Multi-writer state**: children must not rewrite `coding_run_<id>`.
- **Cross-host push**: `Websocket::send` reaches pages held by the sending
  Manager; a remote run cannot push to a local page. Polling is the reliable
  path until a relay exists.
- **Default-host merge**: the rail makes one bounded call to the default host
  per refresh; a slow peer can delay the list, and the in-flight guard is what
  stops requests stacking.
- **Security**: peer-signed agent routes execute code. Gate with
  `peer_allows('trusted')` and keep the tool allowlist.
- **Docs/help drift**: update the `ide` help topic and `AGENTS-agents.md` with
  the UI change.

## Verification still owed (real WebUI)

The automated gate is green, but the desktop view is Qt WebEngine and has not
been exercised. Before this is called done, in the real JawnOS WebUI:

1. Open the IDE and switch Files → Agent; the rail and inline chat replace the
   tree without a reload losing the selection.
2. Start a conversation on This machine; send a task that reads a file, and
   watch the steps, the thinking toggle, and a subagent's live rows.
3. Pick the dev machine in the machine picker, start a conversation, and send a
   task. Confirm the dev host queues and runs it, the rail shows the state, and
   a reload reattaches to the run.
4. Repeat 1–3 from the phone and the tablet. A remote host must not require a
   model on the device.
5. Stop and Forget a run; confirm the review buttons still answer on the host.
6. Start two conversations on the nightly box; confirm both run at once, each in
   its own worktree, and the rail shows two active states.
7. Sleep the laptop, open the tablet or phone, and confirm the rail lists the
   same conversations and a run continues; send a follow-up from there.
8. Confirm a new conversation starts on the nightly box and This machine still
   works when picked by hand.
9. In a worktree conversation, ask it to commit and restart; confirm it points
   at `land_enqueue.pl --trunk working --wait` instead of restarting the house.

## Log

- 2026-12-09 — Review complete. Worktree `agent/agentic-mode`. Phases 1–3
  started; 4–5 planned. Deployment confirmed: local UI on laptop/phone/tablet,
  remote dev host is the normal case.
- 2026-12-09 — Phases 1–3 landed in the worktree. Mode shell + inline chat;
  live subagent thinking; explicit host with signed peer proxy and a rail
  machine picker; remote heals write a local rail row. Scoped gate green:
  t/1193, t/1194, t/103, t/58, t/91, t/63, t/99, t/11, t/309. A literal
  `cursor:default` in the new template was caught by t/217 and replaced with
  the cursor variable; three parallel-run flakes (t/279, t/29, t/290) passed
  serially. Remaining: cross-host push relay and host-registry merge (Phase 3
  follow-up), then Phase 4 worktrees/concurrency and Phase 5 durable
  store/tools.
- 2026-12-09 — Phase 4 implemented in `agent/agentic-phase4`: per-conversation
  worktrees on `origin/working` with a repo override, one-writer enqueue guard,
  a `coding_workers` pool (default 2), worktree-aware commit/push/restart, the
  nightly box as the default host, the rail picker preselecting it, the host's
  shaped registry merged into the local list, and `host` on reattach/poll/review
  from every device. Added an in-flight guard to the rail refresh and a lock
  around `git worktree add`. Gate green: t/100, t/103, t/1193, t/1194, t/1195,
  t/11, t/63, t/58, t/91, t/99, t/54. Two parallel-run flakes (t/26-ai-balance,
  t/279-note-reseal) passed serially. Follow-ups: merge every host's registry,
  cache the default-host merge, refresh a landed conversation's worktree.
- 2026-12-09 — Phase 5 implemented in `agent/agentic-phase5`: `AgentStore.pm`
  with `agent_conversation`/`agent_turn`/`agent_run`/`agent_step`, a one-way
  settings migration, 200 stored turns, a 40-turn prompt context, and a
  dual-written run history (the Guide warranty is preserved). The coding tool
  surface gained `grep`, read-only `git`, `tests_for`/`test`, `locate` and
  `help`, all list-form and capped. The all-host rail merge and its 5s cache
  landed too. Installed ripgrep 14.1.1 and declared it a dependency
  (`scripts/jawnos_deps.pl`, `docs/install.md`, `docs/THIRD-PARTY.md`).
  Gate green: the targeted Phase 5 set and the full
  picker (385 files, 34,178 assertions).

- 2026-12-11 — Plan recorded for Phase 6, a source-code index (worktree
  `agent/code-index-roadmap`). The provisional `semantic` coding tool
  (v0.1.5344) reads the help-topic index and is not this; it stays opt-in.
  Measured on dev: 16 chunks cold in 14 s, a re-run `embedded=0` in 0 s — the
  delta is cheap, the full build is hours. A separate index + SQLite + the hub
  is the shape; the semantic effort owns the embed. Not built.

- 2026-12-11 — Phase 6 experiment run (worktree `agent/code-index-bench`). Five
  embedders on 210 symbol chunks: granite-278m 2.66 chunks/s, top-1 15/19,
  top-3 17/19 at 768-d; all-minilm 4.38/s but 11/19; nomic 1.02/s and 10/19;
  mxbai 0.59/s, 15/19; qwen3 0.30/s, 15/19. Merging the code docs into the
  Guide index takes it from 71 s / 1.58 MB to 188 s / 4.76 MB (unchanged 1–2 s),
  so the indexes stay separate: Guide on the hub, code on `dev` local. Results
  and the gold set: `docs/code-index-embedders.md`. Phase 6 still `[ ]`.

- 2026-12-12 — Phase 6 consumer fix (worktree `agent/code-index-core`). The A/B
  semantic arm ran 2x longer/2x tokens and never called the `semantic` tool: the
  automatic block was the cost. Split the switches
  (`coding_semantic` tool, `coding_semantic_prompt` block, default off), gate the
  block to a vague first ask, shape the query and add a 0.75/0.25
  cosine/lexical rerank, cap chunks at 1,600 chars with a words line, and reuse
  a vector only for the same model. Phase 6 stays `[ ]`; the follow-ups are a
  windowed split and a fresh A/B.

- 2026-12-12 — Phase 6 consumer fix, validation follow-up (worktree
  `agent/code-index-core-fix`). The first words line let path/symbol/HTML noise
  fill its 50-word cap before the menu labels, so the exact A/B task put the
  edit site 2nd. The line now harvests regional comments (the preceding ~80
  lines, not just the contiguous block), filters DOM/code literal noise, orders
  literals → symbol → path → regional comments, and caps at 80. A one-file probe
  over `thejawn_companion.js` now ranks `thejawnCompanionMenuShow` **#2**
  (combined 0.684; #1 is its near-twin `thejawnCompanionMenuClose` at 0.688).
  The per-path cap is 4, chunk reads are 3,000 chars with a 300-char tail, and a
  bare `on/off` no longer counts as a path. Phase 6 stays `[ ]`.

- 2026-12-12 — Phase 6 consumer fix, tuning (worktree
  `agent/code-index-core-tune`). Regional comments now feed the words line only
  for a long (≥400-char) function with no adjacent doc, so the 3-line
  `thejawnCompanionMenuClose`/`MenuLabel` wrappers no longer outrank the menu
  builder. The same probe now puts `thejawnCompanionMenuShow` **#1** (0.684);
  they fall out of the top 10. The prompt block reads 3,000 chars — the menu
  range is 2,944, so 2,600 still trimmed its tail — and renders the pin-row
  label whole. Phase 6 stays `[ ]`.

- 2026-12-12 — Phase 6 incremental refresh (worktree
  `agent/code-index-refresh`). The prompt block now reads up to 10,000 chars, so
  a matched function arrives whole (the menu builder's 2,944 no longer trims);
  the tradeoff is token cost, paid once per vague first ask rather than per
  turn. On the slow loop, `code_index_due` fires when `indexed_commit` lags
  `git rev-parse HEAD` (a model mismatch never starts a full re-embed) and
  `code_index_tick` builds under a non-blocking `run/code_index.lock`, so a
  landed wave refreshes the index without a hand build and a running full build
  is left alone. The Guide index now also rebuilds on the next tick when its
  help catalogue hash is stale (a help-topic change), behind the 5-minute
  failure backoff. Phase 6 stays `[ ]`.

- 2026-12-30 — Phase 6 build cost (worktree `agent/code-index-perf`). The
  64,449-row index re-chunked all 61,933 code chunks on every tick (~13 s
  user, 313 MB); job/message churn (225 messages/hour in a team session) and
  every working landing triggered it. A source fingerprint now skips
  docs/version-only commits, a git-diff delta re-chunks only changed files
  (same-commit delta build 4.3 s, 144 MB), bodyless Perl forward declarations
  (841) and LVGL config headers (871) are skipped, and `app_build.pl` skips the
  old Android app index in linked worktrees/monorepo so it cannot burn the local
  daemon after its worktree is gone. Tests stay indexed. Covered by `t/1229`,
  `t/1231`, `t/2205` and `android/scripts/t/app-locators.t`.

- 2026-12-12 — Phase 6 A/B verdict (worktree `agent/code-index-verdict`). Four
  post-fix rounds plus the four original pairs. The original 2x was the pre-fix
  block (ab5); the tool was cheaper in 3 of 4 original pairs. Post-fix tool
  406–437k, block 375–425k, off 400–459k, both 744k with a runaway tail. The
  embedding model is a search-behaviour/reliability win (half the greps, no
  failures), not a token/time saving. Ship tool on, block off; block only is the
  fallback; never both. Phase 6 stays `[ ]`.

- 2026-12-12 — Phase 6 next levers (worktree `agent/code-index-next`). The
  semantic layer is at token/time parity; the cost is turns and rework. Recorded
  the context-bundle, post-patch syntax-gate, FTS5/BM25, call-graph and repo-map
  ideas, with the bundle and syntax gate first; the next A/B scores calls and
  patches, not greps. Phase 6 stays `[ ]`.

- 2026-12-12 — Phase 6 FTS5/BM25 hybrid (worktree `agent/code-index-fts`).
  `CodeIndex.pm` now builds an FTS5 `chunk_fts` mirror over `(id, path, name,
  words)` inside the build transaction and scores a query **0.6·cosine +
  0.2·lexical + 0.2·BM25** (BM25 normalised 0..1 across candidates), falling
  back to 0.75/0.25 when FTS5 is absent or the match string is empty. A missing
  mirror on an index that has rows makes `code_index_due` fire, so the next
  tick fills it from the reused vectors (`embedded=0`); a build on an engine
  without FTS5 records `fts=0` and is not retriggered. `t/1229` covers the
  mirror, the exact-name rank, the fallback after a drop, and the due check.
  Phase 6 stays `[ ]`.

- 2026-12-13 — Access mode (worktree `agent/coding-access-mode`). A
  conversation now carries `coding_access` (`sandbox` by default, or `off`), set
  from the IDE's Agent bar or the floating panel's bar, read by the run, and
  passed into the prompt and tool list: sandbox is exactly today's verbs, while
  off adds `terminal` (`perl/gb/coding_tools.jawncode`, 19 rows). A command that
  could destroy something (`rm`, `mv`, `dd`, `sudo`, `chmod`/`chown`, a pipe into
  a shell, `git reset --hard`, SQL drop/delete/truncate, a redirect into a system
  path) is staged in the review panel with its reason and runs only on the
  person's yes; a benign one runs at once through the terminal path
  (`subs::run_command('terminal', ..., { capture => 1 })`). The run record keeps
  the mode and each terminal command with secrets masked, the host picker stays
  the way to another machine (an `ssh` command is the fallback), and a subagent
  never gets a shell.

- 2026-12-15 — Live page diagnostics (actual profile). `webui` mode `live` asks
  the real pages connected to the manager (desktop app or browser tab) for a
  snapshot through the new `webuiDiag` console command; the page-side collector
  (`public/js/universal/09_webui_diag.js`) posts it to `POST /manager/webui_diag`
  (marked `X-Requested-With: XMLHttpRequest` for the CSRF guard, answer files under `~/.president/webui_diag`) and the agent
  polls it. The snapshot covers frame pacing over `seconds`, every `<video>` (play state, buffer ahead, total/dropped/
  corrupted frames, media advance vs wall time, drift, stall events), a
  console ring, resource timing, JS heap and the real browser profile's
  localStorage/sessionStorage/IndexedDB/Service Workers/Cache Storage/cookies.
  This is what makes "the show I'm watching on the laptop is jittery, how come?"
  answerable: mode `probe` still uses a fresh headless profile, while `live`
  measures the page that is actually playing (local or a remote `host`).

- 2026-12-15 — WebUI probe depth. `webui` mode `probe` now also reports the full
  request list (method, status, type, duration, bytes), performance timing and
  CDP metrics (heap, nodes, layout, script/task time, slowest resources),
  localStorage/sessionStorage items (values under secret-looking keys masked and
  truncated), IndexedDB databases/stores/counts/sample keys, Service Worker
  registrations, Cache Storage names and cookie names (via CDP, no values). The
  probe uses a fresh headless profile, so its storage is what the page creates
  in that run, not an existing desktop app profile; the same limits apply on a
  remote host over `/manager/agent/host/webui`.

- 2026-12-15 — Diagnostics and remote console. The Coding agent gains two
  read-only verbs in Guard/Off: `screen` (capture the local display or a named
  peer's, shrink to WebP, answer a question through the Vision role
  `visual_assistant` plus tesseract OCR) and `webui` (`errors` reads browser JS
  fatals in `staged_fixes`, Terminal browser error reports and error-like lines
  from `manager.log`/`pty.log`; `logs` tails both logs with `lines`/`grep`;
  `probe` loads the WebUI in headless Chromium via `scripts/webui_probe.js`
  with the local ticket, reporting title, DOM state, visible text, console
  errors/warnings, exceptions, failed/bad requests, and a described
  screenshot). `terminal`'s `"host"` no longer refuses a peer: a known
  remote_machines signatorial runs the command on that machine's own shell over
  the signed agent-host rail (`/manager/agent/host/exec`), carrying the same
  access mode and Guard confirmation, with `/manager/agent/host/screen` and
  `/manager/agent/host/webui` backing the other two (`@gb::coding_tools` now
  has 21 rows; routes 41217–41219). Sandbox still refuses all three; a
  destructive remote command in Guard is staged on the caller before anything
  is forwarded; a peer failure is named rather than hidden (`t/1364`).

  The tool list is also gated by the task's **phase**: a read-only ask (and the
  first half of the prompt) offers the investigation and check verbs only, while
  a write task adds `write`, `patch`, `agent`, `bump`, `commit` and `learn`. The
  prompt names no tool the run cannot use, and an unoffered verb (or a `run`
  command that misses its whitelist) gets one hard refusal that names the allowed
  verbs; the same verb refused twice ends the run with a `done`-style answer and
  `stop_reason: refused twice: <verb>` on the run instead of looping. The two
  context savings this slice left open followed in v0.1.5703: the protocols
  block is sent in full on the first call and as a digest after it
  (`coding_protocols_call`), and old observations are elided from the model
  window while the run record keeps them (`coding_model_window`).

- 2026-12-13 — The window follows the role's context (worktree
  `agent/coding-window-budget`). The fixed 60,000-character cap became a budget
  sized from the model's own window: `coding_window_budget` is the pure
  arithmetic, `(num_ctx − system-prompt tokens − output budget) × 3` characters,
  with the system prompt's characters converted at the same conservative ratio
  (three to a token, so the window under-fills rather than overruns) and the
  output budget read from `ai_ollama_predict_budget`. `coding_window_cap_for`
  resolves the role's `num_ctx` through `ai_ollama_num_ctx` for a local daemon
  model and keeps the 60,000-character fallback for a cloud, remote or
  non-Ollama model, whose window this house cannot size (superseded 2026-12-13:
  see the model-context entry below, which resolves a cloud and peer model's
  window too); a context with no room
  left gets a 4,000-character floor so the task and the newest tail still fit.
  The subagent's window is sized the same way. Each trimmed turn is counted once
  on the run (`window_trim`: `trims`, `chars_elided`, `tokens_saved` at four
  characters to a token, the house prompt estimator's ratio);
  `coding_run_view` exposes the three, and the panel's run summary prints
  `Window: N trims, … chars elided (~… tok); the run record keeps every step`
  only when a trim happened. `t/1364` covers the arithmetic, the fallback, the
  counters, the view and the line.

- 2026-12-13 — The window comes from the model, sized where the call is made
  (worktree `agent/model-context-window`). `ai_model_context_window` is the one
  resolver: a local Ollama model is read from the daemon's
  `POST /api/show` (`model_info.<arch>.context_length`, or a `num_ctx` pinned in
  the model's parameters), once per model with a bounded 64-model memory and a
  fail-safe miss; a hosted model is its family's published window from a curated
  table (OpenAI, Anthropic, Google, DeepSeek, xAI, Alibaba, Mistral, Cohere, Groq,
  Cloudflare, and the Ollama cloud window of 1M), matched after the vendor prefix
  so a gateway id (`openrouter:openai/gpt-4o`) answers too; an id in no family is
  unknown and gets the caller's own fallback rather than an invented number.
  `ai_model_context_budget` narrows the model's window to this machine's memory
  ceiling only where the model is held here, so a cloud or peer model keeps its
  window. `ai_ollama_num_ctx` now starts from the model's window; a caller's opt
  or a role's stored setting still wins, and `%ai_ollama_role_defaults` is the
  fallback only when the window is unknown. `ai_ollama_options` no longer seeds
  num_ctx from the role profile. `ai_ollama_remote_payload` sends the window the
  caller resolved for the selected model, not a figure derived from the peer, and
  `coding_window_cap_for` sizes every provider the same way — local, cloud or a
  peer's `@device/model` — keeping the pure `coding_window_budget` and the fixed
  60,000-character fallback only for an unknown model. `t/1368` covers the family
  table, the daemon read and its fallback with the cache bound, the model window
  over the role profile, an override, the coding budget for cloud/local/unknown,
  and a peer body carrying the caller's window.

- 2026-12-14 — The window has a cost ceiling (worktree `agent/context-budget`). The thread/task
  head is capped at 60,000 characters even when the model's window is larger, each verbatim turn's
  observation is capped at 12,000 characters with its head and tail kept, and the recent verbatim
  band is six turns. The compaction size gate (96,000 characters) now applies at any turn count,
  so a two-turn thread carrying a large log compacts before its next run instead of being re-sent
  whole. `t/1364` and `t/1369` pin the caps and the gate.

- 2026-12-14 — The model window's elision boundary is sticky, and a known
  window carries the whole run (worktree `coding-cache-stable-window`). The
  six-turn verbatim band slid every turn, so the prompt stopped being
  append-only at turn seven and the provider's prefix cache ended at the first
  summarised turn; a real run measured 17–54% cached after the early turns.
  `coding_model_window` now takes and returns `keep_from` (the first turn still
  sent whole): the run carries it across calls and sends every turn verbatim
  until the model's own budget, the way OpenCode and Zed send a conversation.
  Only a real overflow compacts, and then a batch of the oldest turns is
  summarised at once down to a low-water mark (`coding_window_compact_ratio`,
  70%), so every call between compactions is a strict prefix of the next. The
  thread/task head follows the same budget (half the window) instead of a fixed
  60,000-character ceiling; the fallback still bounds an unknown model. `t/1364`
  covers the carried boundary, the byte-for-byte prefix across a turn, the roomy
  case that elides nothing, and the head sizing.

- 2026-12-14 — IDE Agent send retries an unreachable host (worktree
  `agent/coding-json-retry`): a peer/transport failure on
  `POST /manager/coding/heal` is retried three times after 2s/3s/5s with a
  step line, Stop or a thread switch cancels the pending retry, and the
  final give-up restores the prompt to the input and draft (`t/1194`).

- 2026-12-14 — The system prompt no longer swaps to a protocols digest
  (worktree `coding-stable-protocols`). The full protocols now ride every model
  call of a run, including subagents. The old full→digest swap at the second
  call changed the head of the prompt and made the provider re-read the cached
  prefix; the digest saved ~4.4k tokens per later call on paper but cost the
  whole prefix once. A stable head is byte-identical from call one, so the
  prompt is append-only and the cache reaches it immediately after the first
  call. `protocols => 'digest'` is still accepted and ignored so an old caller
  cannot reintroduce the swap; `coding_protocols_call` and the digest constant
  are gone. `t/1364` and `t/1203` pin the stable head.

- 2026-12-14 — Two Coding record fixes measured against a live run (worktree
  `coding-cache-output-floor`). First, a thinking turn's reasoning and its JSON
  action share one Ollama `num_predict`, and the flat 8,192 floor let a `high`
  rung spend the whole ask on thought: five of run 227's twenty-one calls ended
  at exactly 8,192 tokens with no action and each paid a thinking-off retry
  (the 26–85-token rows, and the two low-cache rows in the dashboard).
  `%ai_ollama_role_think_floor` now gives `coding_assistant` 16,384 on the rungs
  above `low`; Guide, non-thinking calls and `low` turns keep what they had
  (`t/1264`). Second, `coding_run_state_load` hands a caller the run's steps as
  history, but `agent_store_run_save` appended whatever list it was given, so
  the manager answering a stop or a steer wrote the same 17 steps again as
  step 18–34 and appended 17 extra transcript lines (run 226), and a loaded list
  shorter than the table would have deleted the run's real steps through the
  shrink branch. A loaded state now carries `steps_loaded`: the save updates the
  run row and appends nothing, and the marker never reaches `state_json`
  (`t/1196`, `t/100`). The duplicate was two processes on one machine — the
  manager and the worker — not the laptop's IDE client; `agent_run.host` was
  `local` and every call carried one machine hash.

- 2026-12-14 — A pass hands its window to the next pass (worktree
  `coding-cache-pass`). A run rebuilt its prompt from the USER/AGENT thread
  alone, so a follow-up run dropped the `ACTION:`/`OBSERVATION:` stream where
  the files it had read lived: the next run started at the system prompt
  (~6.8k cached tokens, 84%) and surveyed `Part14.pm`, `Part21.pm` and
  `music.js` again (runs 230→231, 231→232). `coding_thread_lines` now seeds a
  run from the window the previous run ended with — the last request's history
  text, kept by `AgentStore` under `database/coding-runs/windows/<conversation>.json`
  with the thread count it already carries — and appends only the turns saved
  since, so the request extends the last one and the provider's prefix cache
  reaches the prior pass. A compacted or forgotten thread (shorter than the
  cursor) and a window more than 40 turns behind fall back to the recent
  thread, so compaction stays the only shrinker; the final answer is still
  appended to the thread and is not duplicated in the carried text.
  `t/1364` covers the byte-for-byte second pass, the stale-window fallbacks and
  the store round-trip; `t/100` runs two passes and proves the second still
  sees the first's observation.

- 2026-12-14 — The boundary call keeps the previous pass's cache slot (worktree
  `coding-cache-boundary-slot`). Carrying the window fixed the context reset
  (run 235 opened at 106,580 input instead of ~7k), but its first request was
  still billed at full price — 1% cached, $0.02 — while the next call hit 96%.
  A new pass opened on the configured thinking rung, and Ollama Cloud keys its
  prefix cache by that slot (0% on every flip, measured earlier). The window
  now stores the level the call that produced it ran at
  (`agent_store_window_save`'s `thinking`), and `coding_thinking_for_turn` takes
  it from `state->{'first'}` for the first call and consumes it, so the second
  turn adapts and latches as before. An empty slot (a retry that ran without
  thinking) and an unknown value fall back to the configured rung, and a
  disabled switch still sends nothing. The run logs the slot it continues once,
  so a boundary that still misses can be told from an eviction. `t/1364` covers
  the slot take, its consumption, and the fallbacks; `t/100` pins the saved slot.

- 2026-12-15 — The carried window keeps its elided block out of the thread head
  (worktree `coding-cache-window`). A saved window's `STEP (elided)` lines had
  no boundary, so re-reading the text put them in the head and spent the summary
  budget again beside them; on a small window the next pass filled the cap and
  fell back to `window trimmed to fit`, rewriting the prefix and dropping the
  head/task context on every follow-up turn. The block is now marked
  (`===JAWNOS-ELIDED-PREFIX===` / `===JAWNOS-END-ELIDED-PREFIX===`, with legacy
  unmarked windows lifted into it once), the head and elided block share half the
  window cap, and the carried block stays frozen at the front of the prefix.
  `AgentStore` also saves the same window as logical records (`lines`), so an
  observation holding a line that starts with `ACTION: ` no longer becomes a
  fake step when re-read; old text-only windows still split the text. Three
  smaller audit fixes ride along: `ai_wire_cache_mark` marks the latest stable
  message rather than the largest earlier one (the cumulative prefix must clear
  the cacheable floor), and a subagent now receives the parent run's phase in
  `coding_system_prompt` so read-only tasks do not build the write-phase prompt.
  Scaled A/B on the default model `ollama_cloud:deepseek-v4.1-flash:1214`
  (3 trials per arm, 5 follow-up calls, 4,000-char cap, hidden code in a
  summarised step; `.shots/cache_window_ab.pl`): old arm averaged 90.3% cached
  input and hit the hard cap on all 3 final windows; new arm averaged 96.0%,
  hit no hard cap, and both arms answered the hidden code 3/3. `t/1364`,
  `t/104` and `t/1203` cover the markers, shared budget, logical-record
  round-trip, legacy fallback, latest-message breakpoint and subagent phase.

- 2026-12-15 — A follow-up run keeps the carried pass's system hint
  (worktree `cache-hint-carry`). The automatic semantic hint is only generated
  for a vague first ask, so a follow-up dropped it from the system prompt while
  it carried the previous pass's window; the request changed at the head and
  missed the prefix cache the carried window was meant to extend. The window
  file now stores the `system_hint` the pass appended, and a run reuses it when
  it carries that window, making the follow-up's first call extend the prior
  request byte for byte. Old text-only windows and windows without a hint still
  load unchanged. `t/1364` covers the store round-trip and legacy read, and
  `t/100` pins the byte-identical system prompt and carried history.

- 2026-12-18 — A quiet coding run keeps its model context warm (worktree
  `coding-kv-ping`). A long terminal/run/test command, a review wait, or a tool
  that runs another model (subagent, `screen`/`webui` vision, `semantic`
  embedding) left the provider's KV/prefix cache cold or evicted before the next
  turn, which then re-read the whole conversation. While a tool waits, its wait
  loop now ticks a throttled `coding_model_ping` (every 120 s): the run replays
  the stable prefix it last sent (system + history) with a tiny trailing message
  and a one-token output cap (`ping => 1` keeps the output budget at 1 even on a
  thinking rung, and Ollama keeps the same thinking slot). After a
  cache-evicting tool returns, the run pings once to restore its prefix. Pings
  are best effort, silent, and never become steps. `t/1264`, `t/1364`, `t/120`
  and `t/1363` cover the ping budget, prefix, tick callback and wiring.

- 2026-12-18 — Provider pacing and concurrency are per-provider settings
  (worktrees `provider-ping-concurrency`, `provider-concurrency-unlimited`). Each
  provider card under Configure → Plat → Provider access carries Ping interval (s)
  (`ai_<provider>_ping_seconds`, default 120, 0 turns pings off) and Model
  concurrency (`ai_<provider>_concurrency`, 0 means no limit and is the default
  for every provider until set). Ollama cloud has its own row beside local
  Ollama. The coding run reads its model's provider interval through
  `ai_model_ping_seconds`; a ping's call also asks for only a short slot wait so a
  busy provider cannot hold a tool's wait loop. Model calls through `ai_chat_raw`
  — the Guide, Coding and Evaluation paths all ride it — take one slot per
  provider from flock-ed files under `~/.president/ai-slots/<provider>/`, so the
  cap holds across forked subagents, coding workers and web workers when set; a
  dead process releases its slot with the handle. A call past the cap waits for a
  slot (pings give up quickly). `t/1264` covers the helpers, clamping, unlimited
  defaults and slot release; `t/1364` and `t/100` cover the coding wiring and the
  0-off path; `t/126` covers the Plat and help text.

- 2026-12-19 — Desktop WebUI diagnostics without screenshots. The new
  `desktop-webui-diagnostics` skill orders the access paths for the running
  jawnos-desktop (Qt WebEngine) page: `webui` mode `live` (the existing
  `webuiDiag` snapshot), then a Qt WebEngine DevTools port over CDP via
  `scripts/desktop_webui_probe.js` (enabled with
  `QTWEBENGINE_REMOTE_DEBUGGING=<port>` in `~/.config/jawnos/qt.env`;
  `gpu.prepare_env` copies every key), then `qa/ui/webkit_probe.py`, then the
  headless Chromium probe, with `screen`/Vision as the last resort. The probe
  attaches read-only, takes no screenshot unless `--screenshot FILE` is passed,
  reports the page's structured facts (title/URL/nodes/start menu/Qt engine,
  console ring, storage, videos) and evaluates `--expr` in the page. Verified
  end-to-end against a real PySide6 Qt WebEngine page under Xvfb (`t/2062`).

- 2026-12-19 — `webui` mode `dom` and webui-audit integration. The Coding agent's `webui` tool
  gains a fast DOM mode: `mode: "dom"` sends the new `webuiDom` console command
  (`public/js/universal/10_webui_dom.js`, routed in `public/js/chunks/console_router.js`) and
  posts a snapshot to the existing `POST /manager/webui_diag` route; the answer reports the
  real page's surface, readyState, viewport, landmarks (start menu, taskbar, desktop app,
  bridge), open windows and apps, element counts, DOM nodes, recent console errors/warnings and
  visible text, plus an optional literal CSS `selector` query and visible-text `text` search.
  It does not evaluate JavaScript, sample a window or take a screenshot. The existing `live`
  report now prints the `surface`, `hardware`, `windows`, `timers` and `domNodes` fields the
  landed webui-audit snapshot adds, so both diagnostics read the same page numbers. `selector`
  and `text` ride through `/manager/agent/host/webui` for remote pages. `t/1364` covers the
  mode, the page collector and the shared snapshot fields.

- 2026-12-24 — Phase 6 read-path hardening (worktree `agent/code-index-recover`).
  A killed index build can leave a hot rollback journal; the query and report
  handles open `run/code_index.db` read-only, so SQLite could not replay it and
  every read silently failed. The old code mapped the empty result to "the code
  index is empty", and `code_index_report` warned on an undef count with
  chunks:0. `code_index_query` and `code_index_report` now classify the DBI
  error (recovery, locked, corrupt) into an actionable message, do one
  read-write open to let SQLite replay a stale journal before retrying, and
  never create a missing index or delete the journal by hand; a healthy 0-chunk
  index still says "the code index is empty". `t/1229` covers the classifier, a
  corrupt DB, the healthy-empty case and the recovery helper;
  `docs/code-index-embedders.md` records the behavior. Phase 6 stays `[ ]`.

## Large-file splits (2026-12-26)

The coding background and guide prompt code moved out of single 7k-line files: `lib/JawnOS/Domain/Coding.pm` is the index plus `Coding2.pm`, `perl/help.pl` is the index plus `perl/help/code_*.pl`, and `public/js/manager/thejawn_companion.js` is the index plus `thejawn_companion/NN_*.js`; source-grep tests read the split through `module_source()`/`help_source()`/`js_source()`. `t/97-agent-help.t` carries the 20 KiB index budget.

- 2026-12-27 — Agent conversations and turns sync, so deleting a thread now
  tombstones every `agent_conversation` and `agent_turn` row it removes
  (`deletion_registration_many`, `scope => 'single'`); without the tombstone the
  hub handed the deleted rows back on the next pull and the thread reappeared in
  the IDE rail. A turn rewrite (the 200-turn cap, compaction) tombstones only the
  uuids it dropped. The conversation uuid stays the shared deterministic one so
  the gateway's row and the host's row match the same tombstone, and the
  desktop agents list drops host rows whose uuid is tombstoned locally so a
  just-deleted thread does not flash back from a host before the tombstone
  reaches it. The tombstone rows pass the record's `table` key (not `tbl`), so
  `sync_log.tbl` names the table and peers apply them by uuid. A peer that applies a single-row uuid deletion writes its own durable tombstone (only when the row was still there), so the deletion is transitive and a stale third machine cannot hand the row back. `t/164`. `t/1196`,
  `t/1193`.

- 2026-12-27 — IDE Stop is a hard stop, not a wait for the step in flight
  (worktree `agent/coding-hard-stop`). `coding_run_job` records the Minion job
  child's pid and `/proc` start token in the run snapshot; `/manager/coding/cancel`
  sends TERM then KILL to that process tree (`JawnOS::Platform::Process::kill_tree`,
  children first, so a command or forked subagent dies with it) and settles the
  snapshot as finished here — the worker's own loop would never reach its
  finish. A recycled pid fails the start-token check and falls back to the
  cooperative flag. The floating chat and IDE stop hints read Stop now, and the
  `ide` and `ide_agent` help topics say it ends the run at once. `t/1262`.
