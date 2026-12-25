# Agent teams — dynamic leader/worker coordination

**Status:** Slices 1–2, Slice 3a, the Slice 3b Coding verb + Zed `jawnos_team` MCP wrapper, Slice 3 runtime integration (ready-slice threads as team workers), Slice 4's end-to-end test and IDE Teams view, and the mixed Zed-MCP + Coding-thread runtime are implemented (jobs `00000032`, `00000033`, `00000034`, `00000035`, `00000258`). Still open: the runtime wake/tee-fold (`00000258`). Design seed 2026-12-24 · **Board job:** `00000031` (`agent-teams`)

**Single home:** this doc owns the agent-team model, live agent messaging and worker lifecycle (including the peasantry idle pool). `docs/AGENTS-concurrency.md` owns claims, one-way messages, the job board and landing; `docs/roadmap-slices.md` owns turning a roadmap item into slices and starting a coding thread. This doc extends those systems; it does not replace them.

## Implementation status

**Slice 1 (roster, addressing, durable mailboxes) — implemented 2026-12-24, board job `00000032`.**

- `lib/JawnOS/Domain/AgentTeams.pm` (`package subs`; board root injected so tests run against a temp common dir): team roster store under `<git-common-dir>/agent-claims/teams/<id>.json` behind the claims board lock; `team:<id>`, `team:<id>/<agent>`, `leader`, `all` and direct addressing; typed team messages (`join assign ack result ready error heartbeat shutdown`) with `correlation_id` / `reply_to`, resolved `to_agents`, and an assignment state machine (`queued → acked → replied/error`); atomic JSON writes. Team messages reuse the existing `messages/` store and high/emergency piggyback rules; wake and blocking receive are Slice 2.
- `scripts/agent_teams.pl`: thin CLI over the domain module — `create`, `add`, `remove`, `leader`, `status`, `roster`, `list`, `send`, `receive`, `ack`, `result`, `close` (`--json`, `--agent`, `--id`, `--to`, `--from`, `--text`, `--type`, `--priority`, `--corr`, `--reply-to`, `--root-job`, `--task`, `--role`, `--thread`, `--host`, `--status`, `--since-id`).
- `lib/JawnOS/Domain/Loader.pm`: `agent_team_*` mapped to `JawnOS::Domain::AgentTeams` for lazy domain load and the `t/91` pin.
- `t/2123-agent-teams.t`: 57 assertions — roster, team/member/leader addressing, correlated assign/ack/result, leader-removal transfer, persistence, and compatibility with `ClaimMessages` matching/piggyback.
- Deferred: the Zed MCP team-tool wrapper and the Coding-agent `team` verb / jawncode capability are Slice 3 (runtime/thread integration); websocket idle wake, long-poll receive and worker lifecycle/requeue are Slice 2. Slice 1 ships the board CLI, domain store and tests only, so `docs/AGENTS-concurrency.md` message behavior is unchanged until Slices 2–3 wire delivery.

**Slice 2 (wake, blocking receive, worker lifecycle) — implemented 2026-12-24, board job `00000033`.**

- `AgentTeams.pm`: `agent_team_wait_mail` / `agent_team_scan_mail` lock-free bounded long-poll (sleeps between dir scans, holds no board flock while blocked; returns as soon as mail matches or the timeout elapses); `agent_team_heartbeat` (member last-seen/status + active-assignment lease extension); `agent_team_reap_expired` lost-worker recovery — an expired lease with no heartbeat marks the worker `lost`, requeues the slice (`attempts+1`, `last_worker`, cleared active lease) and posts one high/piggyback leader note; idempotent via the cleared lease and the terminal `replied`/`error` states. Assigns carry `lease_until` / `lease_ttl` (300 s).
- `t/2124-agent-teams-wake.t`: 38 assertions — long-poll pending/timeout, heartbeat lease, idempotent reap/requeue/leader notify. Marked `# suite: fresh-perl`: the lease/flock lifecycle does not run correctly in `run_tests_fork.pl`'s copy-on-write app-preloaded child (the supervised child returned no reaped assignments while a clean interpreter is green), so the runner execs a fresh `$^X` for it. Confirmed root cause is a known defect in that fork preload, NOT a test flake: unbounded mutual recursion `subs::settings_grabber -> setting_setter -> log_writer` (`lib/JawnOS/Domain/Name.pm` around lines 679/1656; `Deep recursion on subroutine subs::settings_grabber` in the captured `/tmp/jawnos-tap-*` TAP, e.g. `t/186-browse-qt.t`), and the same cycle grows supervised fork children to 13-16 GB on the dev box; a clean perl/prove run is unaffected (`t/181-ivr-backend.t` 74/74 in about 1 s standalone). Do not blanket-add this marker to unrelated failing tests: the durable fix is the fork-child preload/recursion, with a per-child memory cap or a fresh-perl default for tests that load `Name.pm` tracked by the runner/affected-selection work (job `00000093`, claim `00000029`); `is_fresh_perl` stays the targeted per-file opt-in until that lands.
- `scripts/run_tests_fork.pl`: `is_fresh_perl` marker parser (`# suite: fresh-perl` in the first 40 lines) and a fresh-interpreter `exec` branch in `start_test`, reusing the existing process group, timeout, slot and TAP-capture supervision; runner tests `t/43-test-runner.t`, `t/242-test-scratch-cleanup.t`, `t/2029-guide-gate-preflight.t` green.
- Deferred: operator CLI wrappers for `receive --wait` / `heartbeat` / `reap` on `scripts/agent_teams.pl` (the domain API is ready; the Slice 1 CLI is unchanged), and the websocket/thread-run idle push plus the MCP tee/fork mid-call fold — Slice 3 runtime integration (board note `00000081`).

**Slice 3a (dynamic-join leader note + operator CLI) — implemented 2026-12-25, board job `00000034`.**

- `scripts/agent_teams.pl`: `add --leader A --notify` is the dynamic "you're on the team" action. It adds the worker, promotes/confirms `A` as leader when no leader is designated yet (an existing different leader is not demoted; transfer stays an explicit `leader` command), and posts one high-priority `join` note to the current leader — team/root job, the new worker's thread/host, and the assign/`wait` commands — through the existing `agent_team_send` + ClaimMessages piggyback/delivered path, so it reaches the active leader at the next tool result with no mid-turn injection.
- Operator wrappers for the Slice 2 domain API: `wait` (long-poll receive, `--wait`/`--timeout`, 30 s default), `heartbeat` and `reap`; `receive --wait N` also long-polls. No new domain sub and no `Loader.pm` change — the note composes `agent_team_add_member`/`set_leader`/`send`, and the wrappers call `agent_team_wait_mail`/`heartbeat`/`reap_expired`.
- Test seam: `AGENT_TEAMS_COMMON` redirects the board root so the real CLI runs end-to-end against an isolated temp board without touching the shared claim board.
- `t/2125-agent-teams-cli.t` (`# suite: fresh-perl`): 42 assertions — create, `add --notify --leader` piggyback content/addressing, leader-only delivery, `wait` immediate/timeout, heartbeat, reap, and promotion from a leaderless team. `t/2123` (57) and `t/2124` (38) stay green under a clean `perl -Ilib`. The fork runner's preload recursion (`run_tests_fork.pl` COW child, `subs::settings_grabber → setting_setter → log_writer`, job `00000093`/claim `00000029`) is why these run standalone rather than under the fork pool; do not blanket-add the fresh-perl marker.
**Slice 3b Coding verb (the Coding-agent `team` tool) — implemented 2026-12-25, parent job `00000031`.**

- `perl/gb/03_engines_and_tools.pl`: a `team` row in `@coding_tools_fallback` (JSON example, description, `:coding` surface), mirroring `job`; `scripts/jawncode_emit_registry.pl --coding-out --coding-module-out` (with the usual `--out/--module-out/--tools-module-out/--policy-out/--policy-module-out`) regenerated `perl/gb/coding_tools.jawncode` and `perl/gb/coding_tools_generated.pl` from that fallback. No `%CAPABILITY_POLICY` change: `team` is a board/CLI verb like `job`, not an app route/function capability, so `capability_policy*`, the guide module and the app-action fixture are byte-unchanged.
- `lib/JawnOS/Manager/Part29.pm` `coding_execute`: an `if ($a eq 'team')` branch validates `do` against the `agent_teams.pl` subcommand whitelist, resolves the Coding identity with `coding_claim_agent($claim_scope)` and tags the child `JAWNOS_AGENT`; it passes `--from` for send/ack/result/close/reap and the add-actor, `--agent` for receive/wait/heartbeat/create-self, and the target `member` as `--agent` for add/remove/leader/status; a blocking `wait` or `receive --wait` is bounded to 25 s under the 30 s runner timeout; it runs `scripts/agent_teams.pl --json` and trims output like `job`.
- Offer and gate: `lib/JawnOS/Domain/Coding.pm` registers `team` in `@CODING_VERB_ORDER` and `@CODING_READ_VERBS` beside `job`, so `coding_tool_offers` and `coding_tool_gate` allow the verb in both read and write phases and every access mode instead of refusing it as unoffered. Team traffic is advisory board coordination over the whitelisted CLI, not a repo-tree mutation, matching how `job` and claim messages are treated; the sandbox-write offer set and the registry total (26 tools) are pinned in `t/1363-coding-access.t`.
- Tests: `t/1197-coding-tools.t` gained a hermetic `team` subtest (stub `agent_teams.pl`; asserts create/add/send/wait/ack argv, `--from`/`--agent` identity, `--notify`, correlation id and the unknown-`do` / missing-`member` refusals); the pinned registry count in `t/1259-jawncode-coding-tools-flip.t` moved 25 to 26. `t/1197`, `t/1259` (210 assertions), `t/628`, `t/631` and `t/639` are green.

**Slice 3b MCP wrapper (the Zed `jawnos_team` tool) — implemented 2026-12-25, follow-up job `00000258`.**

- `scripts/agent_write_mcp.pl`: new `jawnos_team` MCP tool — schema plus `team_script_path`/`team_run` (resolve and run `scripts/agent_teams.pl --json` with the same `$root`/`$REPO`/`$PRIMARY_REAL` fallback as the jobs and claim tools), `call_team_tool` (the Coding verb's `--from`/`--agent`/target-member identity and 25 s bounded long-poll mapping, with the MCP thread identity as self), dispatch and call-summary wiring. High join notes still arrive through the shared `claim_piggyback_result` path at the next tool result; there is no mid-turn inject. Profile enable, the `mcp:jawnos-write:jawnos_team` permission and a tool bullet in `docs/agent-write-mcp.md`; hermetic JSON-RPC test `t/2122-mcp-team.t` (tools/list plus create/roster/add/list against a temp worktree board). Mixed Zed-plus-Coding runtime end-to-end, the idle push/tee-fold and ready-slice thread-start stay open under `00000258`.

**Slice 4 end-to-end test - added 2026-12-25, job `00000035`.**

- `t/2149-agent-teams-e2e.t` (`# suite: fresh-perl`): 89 assertions over the real `scripts/agent_teams.pl` against a temp board (`AGENT_TEAMS_COMMON`) - an active leader, a dynamically added worker with the high-priority join piggyback (ClaimMessages matches the leader only), a correlated `assign -> ack -> result` exchange collected by the leader (assignment queued -> acked -> replied), a second worker whose expired lease is reaped (worker marked lost, slice requeued with `attempts >= 2` and a single piggyback leader notification, idempotent on a second reap), and a graceful `close` shutdown. Every actor action goes through the CLI; the lease-expiry seam is the same direct roster edit `t/2124` uses.

**Slice 4 IDE Teams view - implemented 2026-12-25, job `00000035`.**

- `lib/JawnOS/Domain/Intelligence.pm`: the claim board reads `<git-common-dir>/agent-claims/teams/*.json` and the team messages once per cached board (`$_teams_token` in the signature, `$_teams_run` grouping messages by `team_id`); `$_claim_view` shapes `teams[]` (id, leader, root_job, task, epoch, created/updated times, shaped `members[]`, `assignments[]` with corr/state/worker/attempts/lease_until, and `mailbox[]` with id/from/to/type/priority/correlation_id/to_agents/text) sorted by `updated_at`, adds `counts->{teams}` and pins the teams in the signature hash. The 3-second poll contract and the open detail drawer are unchanged.
- `templates/apps/intelligence/claim_board.html.ep`: a **Teams** pill after Audit and its `data-claim-panel="teams"` panel beside the claim board, showing each team's leader/root job/task/age, `claim_team_members` roster (agent, role, status, thread, host, last seen), `claim_team_assign` in-flight assignments (corr, state, worker, attempts, lease) and the `claim_team_message` mailbox. `public/js/manager/ide_agent.js` adds `teams: 1` to `ideClaimsPanelNames`; `templates/ide.html.ep` adds the `#ide_claims .claim_team*` styles; `perl/help/topics_apps.pl` lists the Teams pill and describes the view.
- Tests: `t/1194-ide-agent-mode.t` (pill/panel/class names, help topic controls and wording) and `t/464-intelligence-app.t` (the shaped `teams` payload: roster, assignments, mailbox, counts and signature).

**Mixed runtime (Zed MCP + Coding thread) - implemented 2026-12-25, follow-up job `00000258`.**

- One durable team can hold a Zed MCP member and a house Coding-thread member. Identities: the MCP thread is `claim_default_agent($scope)` = `mcp:<client>/<scope>` (client from `clientInfo.name` or the detected environment); the Coding thread is `subs::coding_claim_agent($scope)` = `coding-agent/<scope>` (or the inherited `JAWNOS_AGENT`). Both runtimes pass self as `--from`/`--agent` the same way (the MCP `jawnos_team` tool and the Coding `team` verb both map add/remove/leader/status to the target member), so the roster, correlated mailboxes and delivered set are shared with no per-runtime transport.
- `lib/JawnOS/Domain/AgentTeams.pm` `agent_team_recipients`: the `leader` address names the leader even when the leader is the sender, so the dynamic-join high note an active leader creates when it adds a helper (`add --leader <self> --notify`) resolves to that leader (`to_agents: [leader]`) instead of vanishing into the sender exclusion; the MCP leader's add result carries the join piggyback immediately. Regression assertion in `t/2123-agent-teams.t`.
- Wake postures: an active MCP turn receives high/emergency team notes appended once to its next `jawnos_*` tool result (no mid-turn inject); the Coding thread gets the same suffix at its next observation or through the bounded `receive --wait` / `wait`; editor `spawn_agent` subagents are bounded request/response and cannot be messaged after they return, so a durable idle worker is a house Coding thread, not an MCP idle pool.
- `t/2182-agent-teams-mixed-runtime.t` (`# suite: fresh-perl`, 77 assertions): the real `scripts/agent_write_mcp.pl` over JSON-RPC (initialised as `zed`) creates the team as `mcp:zed/<scope>` and adds a Coding worker (`coding-agent/<scope>`) with the join piggyback delivered once, assigns a correlated slice, the Coding runtime receives/acks/results through `Manager::coding_execute`, the MCP leader collects ack+result, a second Coding worker is reaped by a Coding thread after lease expiry (requeued with one leader piggyback), and the finished worker closes gracefully; no message is dropped or double-delivered.

**Slice 3 runtime integration (ready-slice threads as team workers) - implemented 2026-12-25, job `00000034`.**

- `lib/JawnOS/Domain/Intelligence.pm`: `intelligence_claim_thread_start` takes `team => <id>`. After (or for an existing thread, beside) the normal gate/thread-start path, the slice's Coding worker - `coding_claim_agent(coding_privacy_scope('slice-<job>'))`, the same identity its tool shells carry - is added to the team roster as a `worker` with its `thread` and `host` via `agent_team_add_member`, and `agent_team_send` posts one high-priority `join` note to the `leader` address with the slice job, the worker's assign address (`team:<id>/<agent>`) and the wait command. An existing member is updated without a second note; a missing team warns on the answer instead of failing the thread start; the answer carries `team` (`ok`, `agent`, `added`/`already`, `notified`/`notice`). `intelligence_claim_ready_start` forwards `team` and each `started` entry carries its `team` answer.
- Routes: `POST /manager/intelligence/claims/thread` (action `92019`) and `/ready/start` (action `92021`) read a `team` form field (letters, digits, `_`, `-`) into the same option; `92019` returns `team` in its JSON answer.
- Coding `team` verb: `do:"start"` with `id` (team) and `job` (slice) calls `intelligence_claim_thread_start(job, team => id, actor => <Coding agent>)` and returns its JSON answer, so a leader grows the team from ready slices with disjoint paths; a missing job or team id is refused. `perl/gb/03_engines_and_tools.pl`'s `team` row names `start` and the jawncode registry (`perl/gb/coding_tools.jawncode`, `perl/gb/coding_tools_generated.pl`) was regenerated.
- Tests: `t/2144-roadmap-slices.t` (team start adds the worker with its thread/host, leader join note and assign address, existing thread keeps one note, missing team warns, batch start forwards the team) and `t/1197-coding-tools.t` (the `start` verb passes job/team/actor and refuses missing inputs). `t/628`, `t/631`, `t/639`, `t/1259`, `t/1363`, `t/464`, `t/54` and `t/00-load.t` stay green.

- Still open for the Slice 3b runtime remainder: websocket/thread-run idle push and the tee/fork mid-call fold (deliver only at tool-result/await boundaries; design note `00000081`). The Coding `team` verb (with `start`), the Zed `jawnos_team` MCP wrapper, the mixed-runtime e2e, ready-slice team thread-start, the IDE Teams view, the end-to-end test and the `docs/AGENTS-concurrency.md` teams section landed 2026-12-25.

**Peasantry Slice 1 (idle-worker pool + CLI) — implemented 2026-12-25, board job `00000277` (epic `00000276`).**

- `lib/JawnOS/Domain/Peasantry.pm`: idle-worker pool under `<git-common-dir>/agent-claims/peasants/` sharing the claims/teams board lock; a record joins agent (agent/thread/host) to character and model binding, with status `idle`/`reserved`/`busy`, `parked_at`, `lease_ttl`/`lease_until` capped at 1800 s (30 min; at the cap the worker is off lease and closes the turn), and `last_seen`. `agent_peasant_register/heartbeat/list/take/return/remove/reap_expired`: register parks an idle worker (refuses reserved/busy or an agent already on a team); take reserves the record, adds the member to the team roster, sends the existing high-priority `join` note to the leader and marks it `busy`; return removes the team member and parks the record idle again (preserving character/model); reap removes expired idle leases and reconciles stale reservations against the team.
- `scripts/agent_teams.pl`: `peasant register|list|take|return|heartbeat|reap|remove` (plus aliases), with `--character`, `--model`, `--thread`, `--host`, `--ttl`, `--note` and `--no-notify`; `peasant take` notifies the leader by default. `notify` is now negatable without changing existing `add` behaviour.
- `lib/JawnOS/Domain/Loader.pm`: `agent_peasant_*` (and the module's private helpers, for the `t/91` pin) mapped to `JawnOS::Domain::Peasantry`.
- `t/2181-peasantry-pool.t`: 84 assertions — lease cap, register/list filters, conscript + leader join note, busy/team conflicts, return preserving character/model, silent take, leaderless team notice, heartbeat ceiling, reap idempotence, remove. `t/2123`, `t/2124`, `t/2125`, `t/2149`, `t/91` and `t/1197` stay green.
- The remaining peasantry roadmap lives on the claim board (epic `00000276`, slices `00000278`–`00000282`), not a roadmap doc. The owner's layout is the peasantry at the centre of the Teams pill (peasantry merged into the Teams pill; there is no separate Peasants pill) with teams around the perimeter; drag reassignments change the task immediately.

**Peasantry Slice 4 (merged Teams pill with peasantry) — implemented 2026-12-25, board job `00000280` (epic `00000276`).**

- `lib/JawnOS/Domain/Intelligence.pm`: `$_peasants_token` joins the board cache token, `$_peasants_run` reads `<git-common-dir>/agent-claims/peasants/*.json`, and `$_claim_view` shapes `peasants[]` (agent, thread, host, character, model, model_reason, status, team_id, parked/lease/last-seen/updated timestamps, note, caps) sorted by status and agent, adds `counts->{peasants}` and pins the pool in the signature. The 3-second poll and the open-detail-drawer guard are unchanged.
- `templates/apps/intelligence/claim_board.html.ep`: the existing **Teams** pill and `data-claim-panel="teams"` absorb the peasantry (no separate Peasants pill). The panel draws the idle-worker commons in the centre (`claim_peasantry_commons`, `claim_peasantry_pool`, `claim_peasant_token` with character avatar, status, agent/thread/host, lease and model chip) and places the team cards around its perimeter (`claim_peasantry_team_slot_l`/`_r`), keeping the roster, assignment and mailbox tables. `templates/ide.html.ep` adds the merged-board, commons, token, chip and responsive perimeter styles; `public/js/manager/ide_agent.js` records the merge and keeps `teams: 1` in `ideClaimsPanelNames`; `perl/help/topics_apps.pl` describes Teams as peasantry plus teams.
- Tests: `t/2184-peasantry-pill.t` (merged pill, centre commons, perimeter slots, payload wiring and help wording), `t/1194-ide-agent-mode.t` and `t/464-intelligence-app.t` (peasantry payload shaping, counts and signature).

**Peasantry Slice 5 (drag/drop conscription, reassignment and return) — implemented 2026-12-25, board job `00000282` (epic `00000276`).**

- `lib/JawnOS/Domain/Peasantry.pm`: `agent_peasant_move($common, $agent, $to_team, %a)` moves a worker in one step — peasantry → team delegates to `agent_peasant_take`, team → peasantry to `agent_peasant_return`, and team → team leaves the old roster, joins the new one, reassigns the pool record `busy`/`team_id`, and posts one high-priority `join` note to the new leader. Both rosters are checked before any change and an add failure rolls the membership back, so a refusal leaves the worker on its old team. Pinned in `Loader.pm` for `t/91`.
- `scripts/agent_teams.pl`: `peasant move --agent A --id TEAM|peasantry [--from ACTOR] [--leader L] [--no-notify]`.
- `lib/JawnOS/Controller/manager_intelligence.pm` + `lib/JawnOS/Routes/manager_intelligence.pm`: `POST /manager/intelligence/claims/team/assign|return|move|leader` (actions 92024–92027) call the pool/roster domain and nudge the board's `agent_claims changed` websocket; the routes stay under the existing `intelligence` permission (`docs/AGENTS-concurrency.md`).
- `public/js/manager/ide_agent.js`: delegated HTML5 drag/drop on the merged Teams pill — drag a `.claim_peasant_token` or `.claim_team_member` to a `.claim_team` (team → team / peasantry → team) or the `.claim_peasantry_commons` (→ peasantry). The move is optimistic (`is_pending`, token status `moving…`) with a rollback and an error notice on refusal; the poll swap is deferred while a drag or POST is in flight. Keyboard/touch fallback: an injected → `.claim_team_sendto` button prompts for a destination team id or `peasantry`. Help topic `perl/help/topics_apps.pl` describes the drag and the Send to fallback.
- `t/2185-peasantry-drag.t` (`# suite: fresh-perl`): 64 assertions over the CLI against a temp board — assign, reassign (leaving A, joining B, new leader note), refusals unchanged (same team, unknown worker), return to the pool, plus route/controller/JS/help pins. `t/2181`, `t/2184`, `t/2123`, `t/58`, `t/91`, `t/1194` stay green.

## Claim lease on the team rail

A claim is a lease (docs/AGENTS-concurrency.md; `lib/JawnOS/Domain/ClaimPulse.pm`): every
MCP tool call carrying the thread's privacy scope and every Coding-agent turn refresh the claim's
`pulse`, so a crashed or disconnected agent goes stale at its lease (600 s working, 3600 s landing)
instead of the 12 h hard TTL. `agent_claim.pl pulse --phase landing` is the slow lease a queued
landing uses; `land_enqueue.pl` moves the worktree's claim to it, the coordinator pulses queued and
running tickets, and `land_status.pl --wait` pulses while it watches. The Coding agent pulses from
`coding_run_job` (each turn and each long tool wait via `Manager::coding_execute`'s ping tick).

The live claim-board relay frame (`intelligence_claim_watch_tick` → `agent_claims changed`) also
carries `claim_leases`: id, agent, task, phase, pulse_age, lease_ttl and lease_remaining for every
active claim, so a team or websocket surface can see a claim whose pulse stopped without a second
board fetch; the slow landing lease is the same lease the team's worker lifecycle reaps on.

## Why

The likely real workflow is not a pool of idle agents waiting for work. An agent is already doing a slice — it holds the context, the claim and the worktree — and then a person adds help: "you're part of the web team now", assigning a second agent to the same effort. The running first agent should learn that a helper arrived, assume team leadership, and hand off a disjoint piece without the person relaying every message.

The claim board already has one-way heads-up messages, and the job/thread system has persistent work, dependencies and coding threads. What is missing is the team layer: dynamic membership, a leader/worker protocol, correlated request/reply, and a wake path that does not forcibly interrupt a running agent.

## Realtime without stopping or steering the turn

The constraint that shapes the design: an agent turn is a stream of model tokens followed by tool calls. There is no safe, useful way to inject a message into the middle of a live generation, and cancelling a turn risks a half-finished atomic write or a released claim. "Realtime" for an agent loop therefore means **deliver at the next await boundary and make boundaries happen promptly**, not preempt the flow.

Three delivery postures, all non-preemptive:

1. **Agent is running (leader or worker).** Team messages are queued and appended to the next tool result through the existing high/emergency piggyback path (`scripts/agent_write_mcp.pl`, `claim_piggyback_result` / `claim_scan_high`; delivered ids under `agent-claims/delivered/`). The current atomic step finishes; the agent then reads the note and decides. This is cooperative, additive and attributed — it steers by information at a boundary, never by yanking control. The "a worker joined; you are the leader" note is exactly such a piggyback.
2. **Agent is idle or between turns (a house Coding thread).** The `agent_claims changed` websocket broadcast (`public/js/manager/intelligence.js`, `public/js/manager/websocket/01_message_handler.js`) or a thread-run enqueue starts a **new observation/turn** that reads the team mailbox. It does not suspend or rewrite an in-flight turn. Where a parked-thread wake does not exist yet, the no-new-daemon fallback is a bounded long-poll / blocking receive (`agent_claim.pl receive --wait N`, a file watch on the messages/teams dir), re-armed under the existing run cap; it returns as soon as mail lands instead of spinning.
3. **Agent has ended or is lost.** It cannot be woken. Leases and heartbeats detect the loss; the leader (or the board) requeues the in-flight slice and notifies. The delivered-id set keeps piggyback injection at-most-once, and assignments are lease-tracked so a dead worker does not hold a slice forever.

**Communication vs control.** Team traffic — join, assign, ack, result, heartbeat, ready — is advisory observation, like claim messages today. A separate, explicit **control** class (graceful shutdown/cancel) may ask an agent to finish its atomic write, release its claim and exit, reusing the control/restart philosophy (`~/.president/control`, `scripts/restart.pl` verdict codes) rather than killing a process mid-turn. Emergency broadcast stays "next tool result to every other agent"; it is not a process kill.

## Dynamic team formation (target flow)

1. **A is active** on a job/slice with a claim, worktree and coding thread (for example a `jawn-web` slice under job `00000005`).
2. **A helper is added.** The owner or leader runs a team action (`team add --leader A --worker B [--job/--slice]`) or sends the equivalent message. The roster is persisted; B is either a freshly started ready-slice thread (via the existing prompt/thread-start and gate) or an existing agent added to the team.
3. **The leader is promoted in context.** A's next tool result carries a high-priority piggyback: team id, that B joined, that A is leader if no leader was designated, B's address/capabilities, and the team commands. A assumes leadership because it already holds the work context — no restart, no new leader thread.
4. **Work is delegated and correlated.** A carves a disjoint slice/path set and posts an `assign` to B's mailbox with a `correlation_id`, the job/slice ref, acceptance and verify. B is woken (push or long-poll) or is already running; it acks, works in its own worktree/claim, and posts `result`/`error` with the same correlation id. A collects replies through its inbox/receive loop.
5. **Finish and succession.** Results integrate and land through the normal queue; roster status moves joined → ready → busy → done/lost. If A completes or dies, leadership transfers to a designated member or the board reopens the leader role; closing the team releases workers' claims/threads.

Claims still arbitrate edits — workers take disjoint `--paths` or co-edit with `--shared`; jobs carry acceptance/verify and dependencies; thread start and ready-gating come from `docs/roadmap-slices.md`. The team layer coordinates; it does not bypass arbitration, privacy or landing.

## What exists today (reuse, do not rebuild)

- **One-way messages:** `scripts/agent_claim.pl` `message` / `inbox` (`cmd_message`, `cmd_inbox`, `inbox_matches`), store `<git-common-dir>/agent-claims/messages/`, priorities normal/high/emergency, emergency defaults to `to=all`; addressing is by claim-id/task/agent only. Shared rules live in `lib/JawnOS/Domain/ClaimMessages.pm`.
- **Pull injection:** high/emergency notes are appended once to the next MCP/Coding tool result; normal notes wait for an explicit `inbox`; the delivered set lives under `agent-claims/delivered/`. There is no team/roster, correlation/reply-to, ack/lease, blocking receive or wake of an ended run.
- **Jobs and threads:** `scripts/agent_jobs.pl` stores one JSON per job under `agent-claims/jobs/` with parent/child slices, `depends_on`, `gate`/`ready`, status and thread/host links; `scripts/roadmap_slices.pl` slices a doc into child jobs; the prompt builder and Start thread (`intelligence_claim_thread_start`, action `92019`) launch a Coding thread and the Coding agent takes and completes the job with its `job` tool. See `docs/roadmap-slices.md` (all six phases landed 2026-12-24, job `00000014`).
- **Runtime limit:** the editor `spawn_agent` tool runs bounded request/response subagents that may start nested subagents up to three levels deep (at most twelve spawns in one tree) and cannot be messaged after their run returns. The durable home for idle workers, wake and leader/worker teams is the house Coding-thread / manager / websocket runtime, not an editor-spawned idle pool.

## Proposed data model and protocol

- **Roster** `agent-claims/teams/<team-id>.json`: id, leader, root job/slice, members `{agent, thread, host, role, status, last_seen}`, created/updated, epoch. Uses the same board lock as claims/jobs.
- **Mailbox fields added to messages:** `team_id`, `conversation_id`, `reply_to`/`correlation_id`, `type` (join/assign/ack/result/ready/error/heartbeat/shutdown), lease/ack state and attempts. Reuse `messages/` and the delivered set; do not run a second transport.
- **Addressing:** `team:<id>`, `team:<id>/<agent>`, and `leader`; emergency remains global `all`.
- **Commands (proposed):** a `team` surface — `create`, `add`, `remove`, `roster`, `send`, `receive`/`wait`, `ack`, `result`, `heartbeat`, `close` — on `scripts/agent_claim.pl` or a small `scripts/agent_teams.pl`, plus MCP actions and later a board/IDE view.
- **Protocol:** `join`/roster, `assign(corr, job/slice, paths, acceptance, verify, lease)`, `ack`, `result(corr)`/`error`, `heartbeat`, `ready`, `shutdown`; timeouts requeue and notify; replies match by correlation id.
- **Capabilities:** a new Coding guide/tool verb edits `perl/gb/coding_tools.jawncode` (and `guide_tools`/`app_actions` if exposed there); a policy capability edits `%CAPABILITY_POLICY` in `perl/help.pl`; regenerate with `scripts/jawncode_emit_registry.pl` and keep `t/628`, `t/631`, `t/639`, `t/1259` green.

## Safety, privacy and lifecycle

Teams are advisory like claims; path arbitration still goes through claims and the job gate. Privacy scope/placeholders pass through tool calls; tokens never resolve across scopes, so board state must hold no raw secrets and no cross-scope placeholders. Teams and mailboxes get TTL/prune. Cross-machine identity keeps the house rule: own `devices`/`remote_machines` peers, never restore one machine's `jawnos.db` onto another. Every behaviour change ships tests and its owning doc in the same commit; `docs/AGENTS-concurrency.md` is updated when messaging/teams behaviour actually lands (this design doc precedes the implementation).

## Build slices

The `### Slice` sections below are parsed by `scripts/roadmap_slices.pl` into child jobs under board job `00000031`. They are proposed open work; nothing here is built yet.

### Slice 1 — Team roster, addressing and durable mailboxes

- **Roster store:** add `agent-claims/teams/` with the shared board lock; create team, add/remove members, designate leader, persist roster, member status and last-seen, root job/slice and epoch.
- **Mailbox model:** extend message records with `team_id`, `conversation_id`, `reply_to`/`correlation_id`, `type`, lease/ack state and attempts; add team addressing (`team:<id>`, `team:<id>/<agent>`, `leader`) while keeping emergency global `all`.
- **Surface:** add the CLI/domain/MCP actions for `team create/add/remove/roster/send/receive/ack/result`; receive is an explicit inbox/long-poll read with no wake yet; reuse `lib/JawnOS/Domain/ClaimMessages.pm` matching, suffix and delivered tracking.
- **Tests:** extend `t/2118-claim-messages.t`, `t/2111-agent-claim.t`, `t/2112-mcp-claim.t` and `t/2116-agent-write-claim-warn.t` with roster, correlation and team-addressing cases; run `perl scripts/tests_for.pl --staged --run`.

Exit: a leader can create a named team, add members, post correlated team messages and read a team mailbox; team addressing reaches exactly its members, replies correlate by id, and the existing claim/message/inbox tests stay green.

### Slice 2 — Wake, blocking receive and worker lifecycle

- **Blocking receive:** add bounded long-poll `receive --wait` over the messages/teams directory (file watch, re-armed under the run cap) so an idle worker waits cooperatively instead of busy-polling.
- **Idle wake:** wake an idle house Coding thread on assign through the existing `agent_claims changed` websocket push or thread-run enqueue, starting a new observation rather than interrupting a live turn; document the no-parked-wake fallback.
- **Lifecycle:** add heartbeat, lease timeout, lost-worker detection, in-flight slice requeue and leader notification; keep delivered/ack/result state so a worker restart neither double-delivers nor silently drops an assignment.
- **Tests:** cover wake/long-poll latency, at-most-once delivery, lease expiry/requeue, lost-worker notification and the no-busy-wait path; extend the message/MCP tests and add lifecycle coverage.

Exit: an idle worker is woken or returns from long-poll when assigned, a lost worker's slice is requeued and the leader is notified, no message is silently dropped or double-delivered, and no busy-poll loop is required.

### Slice 3 — Leader/worker protocol, team verb and thread/gate integration

- **Protocol:** implement join/assign/ack/result/heartbeat/ready/shutdown with correlation and leader collection; piggyback the "worker joined, you are leader" note to the active first agent and support dynamic add around a running job.
- **Runtime integration:** start workers through the existing gate, ready-slices and prompt/thread-start path (`intelligence_claim_thread_start`, action `92019`; the Coding `job` tool) so a leader grows the team from ready slices with disjoint paths.
- **Capability:** add the Coding team tool/verb and, if it is a new capability, the jawncode/capability registries (`perl/gb/coding_tools.jawncode`, `%CAPABILITY_POLICY` in `perl/help.pl`, `scripts/jawncode_emit_registry.pl`); keep `t/628`, `t/631`, `t/639`, `t/1259` green.
- **Tests:** end-to-end leader assign/collect, dynamic-join piggyback, gate/path overlap and thread start; update `t/2144-roadmap-slices.t` if slicing or thread-start changes.

Exit: from one running agent a helper can be added, the leader is promoted by piggyback, work is delegated and collected with correlation, workers start through the existing gate/thread flow, and the jawncode/capability guard passes.

### Slice 4 — Board/IDE view, docs and end-to-end multi-thread test

- **Board view:** add a team and mailbox view (roster, leader, member status, in-flight assignments, correlation/ack state) beside the claim board, without changing the 3-second poll contract or wiping an open detail drawer.
- **Docs:** update `docs/AGENTS-concurrency.md` messages/teams section and any help topic in the same commit; keep the `docs/roadmap.md` single-home row and the docs gate green; record measured wake/latency and idle facts with date and machine.
- **End-to-end test:** active leader plus dynamically added worker, piggyback leadership, assign/result, worker loss/requeue and graceful shutdown; run the landing gate with `scripts/run_tests.pl`.

Exit: the team and mailbox are visible in the IDE, docs match the shipped behaviour, the end-to-end multi-thread test passes, and the change lands through the queue with the docs gate and release tier green.
