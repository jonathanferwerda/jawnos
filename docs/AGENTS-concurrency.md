# Concurrent agents

More than one agent works this tree at a time. The map holds the pointer and the on-ramp, not the
why — its budget is spent on what an agent needs on the way to an edit — so the protocol lives here:
the edges the short pointer in `AGENTS.md` cannot carry.

## The three things that are global

A worktree isolates the *working tree*: its own index, its own `HEAD`, its own `.shots/` (so
checkpoints stop colliding) and no `database/` of its own. It does **not** isolate the three things
every landing touches:

- **`VERSION`** is one counter. Two unlocked read-modify-writes read the same number and write the
  same next one: a lost update, two commits claiming one version. `scripts/version_bump.pl` takes a
  lock in the git common dir for exactly this reason, and `agent_land.pl` re-bumps on the rebased tip
  so the number belongs to the push, not to the branch.
- **The suite** is this box's cores. `scripts/test_budget.pl` owns the arithmetic: capacity is the
  core count minus a headroom of `clamp(int(cores / 4), 1, 4)`, the reserve is a third of capacity and
  the lander's share is two thirds of it — 8 cores is 6/2/4, 16 is 12/4/8, and a bigger box is not
  capped at eight. `scripts/run_tests.pl` draws its default jobs and slots from that module, and the
  pool is role-aware: an `iterate` run may lock only `capacity - reserve` slots while a `land` run may
  lock any, so the reserved slots stay available to the lander even when agents hold every iterate
  slot. The lander holds its own lock across the suite, so only one lands at a time, and its suite runs
  at the lander's share (four jobs on 8 cores, eight on 16) at nice 0 so the gate is not slower than
  the agents it serializes.
- **The master** is one process on one checkout. `scripts/restart.pl` is a global mutex with a
  150-second wait for a verdict; ten agents asking at once queue, time out and report failures for
  work that was fine. Only the lander restarts.

## The claim board (before the edit)

A worktree isolates files, not intent. Two agents can make a worktree each and still pick the same
feature, the same doc, or the same file. The shared claim board answers "who is working on what"
before the first edit, where the land queue only sees work after it is committed and
`.shots/AGENT-CHECKPOINT.md` stays inside one worktree.

The board is shown in the IDE as the third Files | Agent | Claims mode; it was removed from the
Intelligence app, which no longer embeds it (its controller still hosts the shared live read
route and the relay). A relayed board nudges an open IDE Claims pane (`ideClaimsPushed`). Choosing
another IDE pill paints a loading pane with a spinner at once (`ideModeLoadingPaint`) while the
window redraws; on a machine without the checkout the first paint takes the last relayed board
(`prefer_cache`) so the pane appears at once, and its poll brings the live board.

Claims live in `<git-common-dir>/agent-claims/` — untracked, never committed, shared by the primary
checkout and every linked worktree on the box, beside `land-queue/`. One JSON file per claim. The
script is `scripts/agent_claim.pl`; Zed agents use the MCP tools `jawnos_claim` (claim / release /
message) and `jawnos_claims` (list / check / prune / inbox), which wrap the same script and pass the
worktree and paths the way `jawnos_write` names them:

- **Every agent calls the board.** Zed agents call `jawnos_claims` (list, or check --paths a,b) and
  claim through `jawnos_claim` with `worktree` or `cwd`; the Coding agent and a plain shell run
  `perl scripts/agent_claim.pl`. A claim that is never made is a collision the board cannot see.
- **Writes warn automatically.** `jawnos_write`, `jawnos_patch`, `jawnos_cat` and `agent_write.pl` ask the board
  (`agent_claim.pl warn --paths <file> --worktree <root>`) before reporting a write and print a
  `warning:` line (and a `warnings` entry in `--json`) naming the claim id, agent, task and goal of
  every other worktree's active claim on that file, with the `jawnos_claim message --to <id>` /
  `agent_claim.pl message --to <id>` command. The writing worktree's own claim is ignored, stale
  claims are ignored, and the warning never refuses the write; an unclaimed overlap is caught as
  soon as the edit starts. `--no-warn` (MCP: `no_warn: true`) skips the claim-board and trunk-delta
  warnings. `agent_claim.pl warn --paths a,b [--worktree PATH] [--json]` is the same read-only
  check on its own.
- **Claim before you edit.** After `git worktree add`, run
  `perl scripts/agent_claim.pl claim --goal "camera shutter" --paths public/js/manager/camera.js,lib/Foo.pm`
  (or `jawnos_claim` with the same goal and paths). Add `--next "the step you are on"` and `--note`
  when they help another agent; `--paths` takes files, directories or `*` globs. The claim records
  the goal, paths, worktree, branch and `--agent` (MCP: the server label and the thread privacy
  scope, so two threads are not one agent; CLI: `JAWNOS_AGENT`, else `user@host`), and prints its
  id. Re-running `claim` in the same worktree refreshes that claim and updates the fields passed.
- **Claiming guards the slice on the job board.** When the worktree has `scripts/agent_jobs.pl`
  (sibling checkouts with no scripts of their own — `jawnos-website`, `junderground` and
  `thejunderground.com`, roots or their `*-worktrees` — borrow the house `agent_jobs.pl` beside
  `agent_claim.pl` and keep the slice board in their own repo; the Android app now lives at
  `android/` in this tree),
  `claim` runs `agent_jobs.pl guard` first: a matching slice job that is done or already claimed by
  another agent/worktree/claim refuses the claim (exit 1, names the slice and holder; `--force`
  overrides), a matching open or own slice is linked, and when none matches claim creates a slice
  job (title from `--goal`, paths, task, label `job`, `generated_by: claim`) and links it. `--job N`
  links an explicit slice (refused when done or held by someone else) and deletes a slice this claim
  auto-posted earlier when it is still open and held only by this claim, so a re-claim leaves no
  stray duplicate on the board; `--no-job` skips the slice
  guard. A job linked to a Coding conversation (`thread`) belongs to that thread: `guard` and
  `take` accept `--thread NAME` and treat a job whose `thread` matches as the caller's own, and
  the Coding agent's `claim` and `job` verbs pass their conversation's thread. Linking or
  starting a slice records the coding thread's agent id (`coding-agent/<privacy scope>`) as the
  planning owner, so the thread's own claim is not refused as someone else's job. After the
  claim is written, the linked slice is taken (`agent_jobs.pl take --claim`). A stale `thread` never
  holds the gate: `reconcile_stale_jobs` clears `thread`/`host` when a linked run's claim is gone
  or stale (reopening the job) and unlinks an open job whose thread has no live claim, so a failed
  Coding run cannot keep its paths blocked (job 00000859).
- **Writes require a claimed slice.** `agent_write.pl`, `jawnos_write`, `jawnos_patch` and `jawnos_cat` run
  `agent_claim.pl write-guard` before changing a file: the writing worktree must hold an active
  claim whose linked slice is not done and not held by another agent/worktree/claim, otherwise the
  write is refused (exit 1) before anything is written. The slice check narrows a sibling job
  with a live holder claim to the holder claim paths the job itself declares, rather than its
  broader board path globs, so a wholesale board job whose holder works one file does not
  refuse a disjoint sibling write. The Coding agent's own `write` and `patch`
  verbs run the same guard (`lib/JawnOS/Manager/Part29.pm`); its `job` verb `take` first calls
  `agent_claim.pl claim --job N`, which runs the job guard (refusing a done job or one active for
  another agent/worktree/claim) and creates or refreshes the worktree claim with the job linked
  before taking it. A write or patch without a linked job is stopped with the instruction to
  create a job and claim it. `.shots/` and gitignored files are exempt, and a fixture checkout
  without `scripts/agent_claim.pl` keeps the warning-only behaviour. The claim-board `warn` lines
  below remain advisory for other agents' claims on the file.
- **A conflict refuses.** `claim` refuses (exit 1, nothing written) when a live claim of another
  agent overlaps a non-hot, non-prose, non-test path or claims the same task name. It names the other claim, its agent,
  goal and worktree. Coordinate through the board, narrow `--paths`, use `--shared` when both
  agents are co-editing (below), leave the holder a `message`, or use `--force` — which claims
  anyway and records `override` with the ids it overrode. One claim per worktree: another agent
  naming your worktree is refused.
- **Hot files are shared.** An overlap on only the hot files (the list under "Hot files" below:
  the Manager maps, `lib/JawnOS/Domain/Loader.pm`, `lib/JawnOS/Routes/`, `perl/language.pl`,
  `perl/help/topics_*` and the `t/54`, `t/58`, `t/91`, `t/11`, `t/99` pins) is reported as
  `shares hot path` and allowed: nearly every task touches them, and the wave rule already
  serializes them.
- **Test files are shared too.** An overlap on only test paths (`t/`) is reported as `shares hot path`
  and allowed, never refused: agents changing code update the tests beside it, and a test-file rebase
  is cheap. `--exclusive` still refuses.
- **Docs are shared too.** An overlap on only doc/prose paths (`docs/`, `*.md`, `AGENTS.md`,
  `.agents/`, `LICENSE`) is reported as `shares doc path` and allowed, never refused: the docs
  gate makes many agents update the same tracked doc in one commit, and prose rebases cheaply.
  `list --verbose` shows it as `DOC`. A claim that also overlaps a code path still refuses on that path.
  Docs-only slices appending to one doc otherwise collide on the same last lines: use
  `perl scripts/doc_append.pl <doc> --section "Heading" --text "..." [--json]` to append
  inside the slice's own section (idempotent; a missing section is created at the end), so
  each slice changes its own hunk and the lander merges them without a rebase conflict.
- **Exclusive when a rewrite must not share.** `claim --exclusive` marks the claim's paths
  exclusive: an overlap with them is refused like a code conflict even where hot, doc or test paths
  would be allowed, and even when both sides pass `--shared`. `list --verbose` shows `exclusive: yes`,
  `check`/`warn` name the holder, and `--no-exclusive` turns it off on a refresh.
- **Shared co-editing is opt-in.** A claim with `--shared` marks its paths for concurrent work;
  another claim may overlap only when both sides carry `--shared` (the second claim passes it too); a new claim passes its --shared through the slice guard, links the shared holder's slice instead of posting a second one (take keeps the holder's ownership), and is not refused before its record reaches disk.
  `list --verbose` reports that overlap as `SHARED`, `check --shared` exits 0 with `shares shared path`, and
  one-sided `--shared` still refuses (the refusal points at `--shared`). `--no-shared` turns the
  opt-in off on a refresh. The overlap is still printed with the other claim, so each agent sees
  who else is changing the file.
- **Areas narrow a big file.** `claim --areas path#symbol` (or `path#start-end` for a 1-based
  inclusive line range on the shared base) declares the area of one file the claim will edit,
  instead of the whole file. When **both** claims declare areas for the exact same concrete file
  and every pair is provably disjoint — different symbol names, or non-overlapping ranges — the
  overlap is reported as `shares disjoint area` (`AREA` in `list --verbose`, `area` in JSON) and
  allowed, never refused: `exclusive` reads on the declared area, so it does not block a disjoint
  area either. Anything unprovable falls back to the whole-file rules above: a missing area on
  either side (legacy claims have none and read as whole-file claims), a symbol against a range,
  an overlapping pair, or a glob/directory path. `check --areas` and `warn --areas` ask as an area
  (and inherit this worktree claim's areas when none is passed, so `agent_write` warnings stay
  quiet for a disjoint neighbour); a refresh without `--areas` keeps them, `--areas ''` clears
  them, and changing the area form past a neighbour needs coordination or the owner's `--force`
  refresh. The slice guard and `take` cover apply the same disjoint test, so a second agent on a
  disjoint area claims and takes its own slice instead of waiting for a release. Areas coordinate
  intent, they do not prove the merge: edits that drift outside the declared area, or shared
  imports/headers both sides touch, still surface as a rebase conflict in the land queue, which
  remains the serializer.
- **Messages between agents.** `perl scripts/agent_claim.pl message --to <claim-id|task|agent>
  --text "what is changing" [--priority normal|high|emergency]` writes a note to
  `<git-common-dir>/agent-claims/messages/`; `inbox` prints notes addressed to this agent or this
  worktree's claims, newest first and at most 10 by default (`--limit N` caps them, 0 means no
  cap, `--all` shows every message, `--json` for machine form with `total` before the cap). A message may answer
  another (`--reply-to <id>`, optional `--reply-all`) and carry a reply status (`--status
  ack|affirm|dismiss`; accept/approve/yes normalise to affirm, decline/reject/no to dismiss).
  `reply --id <msg-id> --text "..."` answers a note: it goes to the parent's sender unless `--to`
  names another target, and `--all` (reply-all) addresses every participant of the parent note
  except the replying agent. A reply records `reply_to` and the chain's root `thread` and has
  `type: reply`; inbox prints `[ack]`/`[affirm]`/`[dismiss]` and `(reply to #<id>)`.
  Matching: an unscoped runtime id (`mcp:zed`, `coding-agent`) matches its scoped threads
  (`mcp:zed/<scope>`, `coding-agent/<scope>`) and vice versa, and a note addressed by claim id
  also reaches the claim's owning agent even when the claim was stale at send time.
  Every written message is pushed to the house's live pages: the websocket frame
  `{ agent_message => {...}, agent_claims => 'changed' }` reaches open tabs through the
  websocket worker (`claim_message_push`, best-effort; silent with no worker; `JAWNOS_WS_SOCKET` forces the socket path over `Websocket::send` for a test or a separate host), so an open Claims
  pane refreshes at once; delivery to agents stays the one-time piggyback/inbox below.
  `--to me` (or `owner`, `you`, or the Me → My name spelling) addresses the person: the note
  is stamped `person: 1`, shows in the Teams board Message modal's Messages chat log, raises the
  red badge on its Message button, and the board host's utility tick turns each new one into a
  house notification (`intelligence_person_message_tick`; seen and notified marks live in
  `<git-common-dir>/agent-claims/person-state.json`).
  MCP: `jawnos_claim`
  action `message` with `to`/`text`/`priority` (plus `reply_to`/`reply_all`/`status`), action
  `reply` with `reply_to` (or `id`) and `text`, and `jawnos_claims` action `inbox` with optional
  `all` or `limit` (default 10 messages, newest first; `limit` 0 means no cap). A message at any priority is appended once to the recipient's next tool
  result — an MCP tool result (any jawnos_* call) or the Coding agent's next observation — with its
  id, sender, age and text; `--priority emergency` does the same for every other agent (the sender
  is not echoed, and `--to` is optional, defaulting to `all`). Only current notes ride along: the
  suffix renders notes from the last 12 h, at most the newest five (`JAWNOS_CLAIM_MESSAGE_MAX_AGE`
  and `JAWNOS_CLAIM_MESSAGE_MAX_SHOWN` override; 0 disables a cap), and says how many older unread
  notes are left for `inbox`; older notes stay readable in `inbox` and are recorded delivered.
  Delivered ids are recorded in
  `<git-common-dir>/agent-claims/delivered/<sha1(agent)>.json`; normal notes use the same delivery path, and
  an inbox read marks its delivered notes without adding the suffix. The shared
  rules live in `lib/JawnOS/Domain/ClaimMessages.pm`; the MCP server's per-call cost is one `stat`
  of the messages dir, files are parsed once per process, and the Coding agent caches per run.
  Messages are advisory like claims (never committed), for heads-up about edits on shared
  files. A new message carries `warranty` (epoch seconds, default 14 days; `--warranty SECONDS`
  or `--no-warranty`, env `JAWNOS_CLAIM_MESSAGE_WARRANTY`). The daily prune removes messages
  past their warranty, older than `messages_days`, or targeted non-emergency notes whose
  resolved recipients are all dead (no live claim or live team member) after one hour; it also
  clears delivered ids whose message is gone. Messages are indexed by meaning as virtual
  `msg:<id>` chunks beside the claim-board jobs; `show --id ID` prints one stored
  message by id (including a `msg:<id>` hit from the semantic index).
- **Teams and team mailboxes.** A team is a roster under `<git-common-dir>/agent-claims/teams/<id>.json`
  with a leader, root job and members, managed by `scripts/agent_teams.pl` (the Coding `team` verb
  and the Zed MCP `jawnos_team` tool wrap it) over `lib/JawnOS/Domain/AgentTeams.pm`; team messages
  reuse the messages store with `team_id`, `correlation_id` and typed `join/assign/ack/result/ready/error/heartbeat/shutdown/note/reply`
  records, and the same priority-independent piggyback delivery. `send` defaults to type `note`; an
  unknown type is refused (only an explicit `--type assign` creates a correlated assignment).
  `reply --id T --from A --reply-to MSGID --text ... [--all] [--status ack|affirm|dismiss]` answers a
  team message; `--all` addresses every participant of the parent message except the sender.
  `--status` on a correlated reply moves the assignment: ack → acked, affirm → affirmed,
  dismiss → dismissed; affirmed and dismissed are terminal and are not reaped or requeued.
  Team-to-team coordination: `send --id TEAM_A --to team:OTHER[/member|leader]` lands in the OTHER
  team's mailbox (`team_id` = OTHER, `from_team` = TEAM_A, resolved against OTHER's roster, and
  `team:<id>/leader` names that team's leader). Each team message also broadcasts the realtime
  `agent_message` websocket frame. A Zed MCP thread
  (`mcp:<client>/<scope>`) and a house Coding thread (`coding-agent/<scope>`) are two
  identities on the same roster and mailbox; any other runtime (opencode, a third-party
  IDE) joins with `agent_teams.pl join --id <team>` and its own agent id (`--agent` or
  `JAWNOS_AGENT`). A team can be named (`create --id web [--if-missing]`); a team created without an id takes a task-relevant name from the 200-name pool instead of a number and returns a few shuffled alternative names, and an existing team that fits the work (same job chain, task or meaningful name words) is reused by default (`docs/agent-teams.md`). A team can start leaderless: an agent takes the lead with `leader` and the seat drops when it goes stale. A leader waits for helpers with `wait --joins N` (other live members excluding itself, bounded
  like the mailbox wait). A leader grows the team from ready slices:
  the Coding `team` verb's `do:"start"` (or the `team` option on thread-start / routes
  92019 and 92021) starts the slice thread through the gate, adds its Coding worker to
  the roster and posts the join note to the leader. The claim board and the IDE Claims
  pane's Teams pill show the rosters, assignments and mailbox beside the claims, and list the
  team-system feedback records (`agent-claims/team-feedback/`; `agent_teams.pl feedback add|list|status|promote`,
  the Coding `team` verb and Zed `jawnos_team` `feedback` action) open first then newest, each with
  status open/addressed/dismissed and an optional linked job; the Teams pill's Make job button
  (`POST /manager/intelligence/claims/feedback/job`, action 92042) posts an ordinary board job
  labelled team-feedback and marks the record addressed, and `/claims/feedback/status` (92043) sets
  the triage status (the Queue on team option or `feedback promote --queue` also queues the new job on the
  feedback team through `agent_team_queue_job`); the join note and the Close team shutdown note remind
  members to leave one. The model and
  lifecycle live in `docs/agent-teams.md`. The merged Teams pill's drag/drop is served by
  `POST /manager/intelligence/claims/team/{assign,return,move,leader}` (actions 92024–92027,
  `lib/JawnOS/Controller/manager_intelligence.pm`) over the same pool/roster domain; a drop changes
  the worker's team at once and a refusal leaves it unchanged. A machine without the claim
  files (a laptop whose board is relayed from its coding host) forwards every Teams-board
  action — Add team, Add worker, move, leader, delete, close, assign, Play/Stop, prompt,
  queue, teams list, report and feedback — with its form fields and `no_relay` to that
  host's signed `POST /manager/agent/host/claims`, and the host dispatches the operation to
  the same controller action, so the board and its writes live on the machine that owns
  the board. The peasantry idle pool, park/await
  protocol, character-to-model resolver and end-to-end test live in `docs/agent-teams.md`. Agent names
  (MCP `jawnos_privacy_scope name` / `jawnos_team name`, Coding `team` `name`, the peasantry/team rosters
  and addressing, and claim messages `--to <name>`) also live in `docs/agent-teams.md`. An idle
  Coding thread addressed by a team assign is woken by the utility watcher
  (`coding_team_wake_tick`), which queues a new observation run instead of interrupting a live turn.
  A house Coding thread addressed by a plain (non-assign) claim or team message is
  woken the same way by `coding_message_wake_tick`, which maps `coding-agent/<scope>` back to its
  conversation through the conversation registry and queues one observation per message.
  The wake follows the conversation's coding host (the IDE machine dropdown, else the house default
  coding box such as dev): a local host queues here, a remote peer receives the wake forwarded to
  its `/manager/agent/host/wake`, an unknown host is skipped.
- **See the board.** Intelligence → Agents draws the same board as a live chart: one bar per live
  claim filled toward its TTL, overlaps called out above it, stale claims listed apart, and the
  chart refreshing in place while the pill is open. A claim's declared `--areas` ride its row
  (an `Areas` line under its paths, in the pane search text) and a disjoint-area pair is called
  out as `Disjoint areas`, not as an overlap or a hot share. A screen on another machine (a laptop or phone) is kept live too:
  the machine with the claim files relays each change to machines whose workspace roster shows Intelligence → Agents
  or the IDE Claims pill open, and that machine stores the board and nudges its own open pages. The landing queue's
  authority does the same for the IDE Claims pane's Land subpill (`POST /manager/agent_tools/landing_queue_peer`): its five-second
  watcher relays the summary to those targets and nudges their tabs, while the remote fallback read is throttled to
  25 seconds. While a wave is in its suite, `run_tests_fork.pl` writes its finished/total counter to the coordinator's
  progress file, the coordinator mirrors it to `<git-common-dir>/land-queue.progress`, and the watcher overlays it on the
  running ticket; when only that counter moved it pushes `land_queue_progress` over the websocket and the Land panel
  updates the row's Tests done/total in place without fetching the summary. A machine whose coding host is another machine (its `agent_host_default` or saved conversation host, the dev box for a laptop) prefers the relayed snapshot the watcher pushed (accepted while up to 120 s old) and otherwise asks that host
  directly over the signed host
  rail at `GET /manager/intelligence/claims_source`; that board wins even when the local checkout holds claims of its own: the coding host owns the claim files, so a laptop pane follows dev instead of freezing on a stale local board. The relayed snapshot, then the local board, are only fallbacks when the host does not answer. The claims poll (`GET /manager/intelligence/claims`) is a 15 s fallback beside the websocket push and sends the `sig` it already holds: a matching signature answers `changed: 0` with no HTML and no template render, a changed board renders once per signature (and house language) per worker, and the live read prefers the relayed snapshot. The board build memoises the person-message rows by a digest of the message, names and state files, the decoded relayed snapshot by path/inode, and the job listing by the job files' stat token, so a claim or message edit does not re-parse 900+ job files; the claim, job and team tokens include the file inode so a same-second atomic rewrite is still seen. `agent_jobs.pl list` reads the job files once under the board lock and reconciles stale jobs on that same decoded list (was two full parses: ~1.9 s to ~1.25 s on 950 files). The board reader and relay are in
   `lib/JawnOS/Domain/Intelligence.pm`; the routes are `lib/JawnOS/Controller/manager_intelligence.pm` and
   `lib/JawnOS/Routes/manager_intelligence.pm`; the watcher is the `intelligence_claim_watch` slot in
   `perl/gb/01_state_and_defaults.pl` (which also carries the `land_queue_watch` five-second landing slot) attached by
   `perl/utility_jobs.pl`; the two watcher ticks return a gate verdict (not a computer or server, not the coding box,
   not in view) without taking a pass slot and hold their next check a minute out, so they cannot starve
   `remote_machine_sync`; the browser poll and push handling
   are `public/js/manager/intelligence.js` and `public/js/manager/websocket/01_message_handler.js`; the
   Agents help topic is `perl/help/topics_apps.pl`; the permission map in `lib/JawnOS/Domain/Access.pm` keeps the
   claims routes under intelligence and the shared UI protocol rails under core. `perl scripts/agent_claim.pl list` is compact by default: only live claims, one
  line each (id, task, agent, age, goal, paths), narrowed by `--topic`, `--task` or `--paths`
  and capped by `--limit` (default 25). The agent slot shows the agent's human-readable
  name when it has taken one (the raw id stays on the `--json` row, and `--topic` matches
  the name too); the web Claims pane shows the name likewise, with the raw id as a tooltip. `--within DURATION` (`30m`, `12h`, `2d` or seconds)
  keeps claims updated inside that window independently of the TTL and lists matching
  stale claims compactly beside the live rows. `--verbose` (alias `--full`) prints the full board —
  claim details, stale claims, every worktree with its claim or `(no active claim)`, and the
  overlaps between live claims. `--json` gives the same shape (stale, worktrees and overlaps
  are empty unless verbose). `check --paths a,b` (or `--task slug`) is the read-only question
  before touching a file; it exits 1 when a live claim overlaps a non-hot, non-prose, non-test path, and
  reports a hot, test or doc share without refusing.
- **A claim goes stale** once its `updated` time is older than the TTL (`--ttl`, `JAWNOS_CLAIM_TTL`,
  default 12h), its worktree no longer exists (a landed worktree removed by the lander makes it
  stale at once), or its **pulse** stops for longer than its lease (`lib/JawnOS/Domain/ClaimPulse.pm`).
  A claim is a lease: `claim` sets `phase: working` (3600 s lease) and a `pulse`; every MCP tool call
  carrying the thread's privacy scope and every Coding-agent turn (and long tool wait) refreshes that
  pulse, so a crashed or disconnected agent goes stale at the lease instead of holding paths for 12h.
  A MCP call also names the checkout it touches (`worktree`/`cwd`/`path`), so it refreshes a claim
  written without the thread's scope (agent `mcp:zed`, no `/scope`) in that worktree and upgrades its
  agent id to the scoped one; a scope-less call refreshes the same-client claim there without
  upgrading it.
  `perl scripts/agent_claim.pl pulse [--phase working|landing|blocked|review] [--lease SECONDS]`
  refreshes a claim by worktree, id or agent (a same-phase pulse does not bump `updated`, so the board
  signature and relay stay quiet); every phase uses the same 3600 s lease (`landing` included) —
  `land_enqueue.pl` moves the worktree's claim to it, the coordinator pulses queued/running tickets, and
  `land_status.pl --wait` pulses while it watches. A claim nobody touches for over an hour goes stale;
  stale claims never block a claim or a `check`, are listed apart (`stale_reason` says no pulse for N
  over lease M, `pulse_stale: 1`), and `prune` removes them (a 20 s throttle is
  `JAWNOS_CLAIM_PULSE_SECONDS`). When a stale claim is pruned or swept, or the job board sees a stale or
  missing linked claim, its unfinished linked job (claimed, planning, building or testing) goes back
  to open unless it has landed (status done) or carries completion stamps (`completed_at`/`completed_by`/`completed_claim_id` — finished work whose status never flipped is marked done, never reopened), clearing the holder fields. A claim written before the lease
  existed (no `pulse`, no `lease_ttl`) keeps the TTL-only rule and shows no phase or lease on the
  board (not a working lease or 0 left). The live claim-board relay frame also
  carries `claim_leases` (id, agent, task, phase, pulse_age, lease_ttl, lease_remaining) so a team or
  websocket listener can see a claim whose pulse stopped without a second board fetch.
- **Landing releases or removes it.** The land coordinator releases a landed ticket's claim through
  `LandQueue::release_worktree_claim` (a same-box ticket carries its worktree path; a remote ticket
  carries none and the worker releases its own); a ticket with `nothing` left to land (already on
  the trunk) releases it too, while a real refusal keeps it for the fix. The lander
  (`agent_land.pl`) and `worktree_gc.pl` release a removed worktree's claim automatically through
  `release --worktree PATH`; a kept worktree (an open checkpoint, `--keep`) keeps its claim. A
  continuing thread that still needs the board re-claims from the same worktree. `land_status`
  prints `perl scripts/agent_claim.pl release` as the first safe cleanup step on a landed verdict
  (before `git worktree remove`), so an agent with a remote/authority landing releases it manually.
  Any other selection removes only the caller's own claim on the worktree (a scoped agent also owns
  a bare-label claim of its client) and prefers that own claim when a worktree holds several; another
  agent's claim needs `--force`, and the refusal names the holder and suggests `--agent <owner>`. The
  MCP `release` action
  passes the thread's scoped agent, and a `jawnos_run` child carries that scoped `JAWNOS_AGENT`, so
  the cleanup command knows its owner. To take over stale or foreign work without losing continuity, `perl scripts/agent_claim.pl adopt --id N|--task S|--worktree P [--force] [--note reason] [--job J]` (MCP: `jawnos_claim` action `adopt`) transfers a claim atomically instead of release plus re-claim: it keeps the claim id, paths, goal, `job_id`, worktree and branch, reassigns the agent and resets pulse/lease/phase, records an adoption history entry (from, to, at, reason, force and stale/lease/worktree-missing evidence), notifies the previous holder, and best-effort relinks the linked job slice (`agent_jobs.pl take --force --claim`). The same owner/`--force` guard as release applies: a foreign or live claim requires `--force` (the override is recorded), and adopting an already-owned claim is a no-op refresh. This is the supported path for the abandoned `claimed` job and expired-lease family whose worktrees and pulses are gone but whose board entries still block the slice guard. A stale claim's unfinished linked job also returns to open automatically when the claim is pruned, swept, or seen by the job board as stale or missing.

The board is advisory state for agents, not a gate: the pre-commit hook, the landing queue and the
`VERSION` lock still enforce the rules they own. A thread that crashes leaves a claim that goes
stale on its lease; nothing depends on a clean release.

**House tidy.** A cleanup sweep (skill `tidy`) closes abandoned teams
(`agent_teams.pl close-team`), reaps/removes expired peasants, releases **every** stale claim
on the board (`agent_claim.pl prune`, then `release --id N --force` for each claim
`list --verbose` still shows stale, looped until prune reports nothing stale and the verbose
list has no stale section — a claim left behind is what a later prune/reconcile reopens a
job against) and inactive names (`agent_teams.pl name prune --force`; the name active
window is one hour, `agent_name_active_secs()`, and live board presence means an unexpired peasant
lease, a non-stale team member or a claim pulse inside its lease), stops stray tests/probes on
this box and every House machine in `remote_machine.pl list` (hub, goujawn, laptop, table, phone,
...; report any unreachable peer) over `remote_machine.pl ssh`, salvages real unlanded work
through the landing queue, and sweeps landed worktrees with `worktree_gc.pl --trunk working --apply`.
Goodbye always runs before an agent returns: `agent_peasant_return` and `agent_peasant_remove`
release the agent's live claims (`_peasant_release_agent_claims`, reported as `claims_released`)
before parking it idle or dropping its pool record, and a team close does not park a peasant
whose claim was kept — so no return path (CLI result, assignment update, move to the pool, board
return) can leave a claim to go stale and reopen its finished job.

**Close-down order.** A team leader lands every delegated assignment of its workers before
closing the team and before the tidy runs: collect each result/ack, verify each job's
board state, land each worker branch through the queue (or record the unlanded
branch/worktree and exact remainder on the job board), and account for every assignment;
close the team only after its delegated work is landed and accounted for, then run the
tidy. Never release claims or sweep worktrees while delegated work is still in flight or
mid-landing; a worker still working at close-down keeps or regains its claim until the
landing verdict.

### Persistent jobs: the agent whiteboard

Claims are ephemeral and disappear when released; the job board keeps the backlog, caveats, risks,
gaps and finished work. `perl scripts/agent_jobs.pl` stores one JSON file per job under
`<git-common-dir>/agent-claims/jobs/`, beside claims and messages, using the same board lock, agent
id, worktree and branch identity. Every command reads the whole board, so `agent_jobs.pl` (jobs)
and `agent_claim.pl` (messages) keep each file's decoded record in
`<git-common-dir>/agent-claims/.cache/jobs.sto` and `.cache/messages.sto` (Storable, plain data
only, keyed by the content hash of each file and by a SHA-1 of the script's own source so any edit
to the script invalidates the cache); a changed, new or removed file is decoded again, and a
corrupt, foreign or object-carrying cache file is refused and rebuilt. `job_overlaps` indexes
candidate pairs (shared/nested/glob path, depends_on, explicit task) instead of comparing every
pair of active jobs. Roadmaps stay the source of truth for planned product work; jobs
are the shared playbook for what agents should build, fix, verify or watch for.

- **Every agent posts discovered work.** When you find or defer something that needs completing —
  a bug, gap, caveat, risk, follow-up or feature, even one outside the current task — post a job
  instead of leaving it in a message, a commit note or your final words; link it with `--parent`
  when it belongs to an existing job. `perl scripts/roadmap_jobs_seed.pl` seeds one job per open
  season step and per active or under-way roadmap doc in `docs/roadmap.md` (idempotent: an existing
  task slug is skipped).
- **Post work or a finding:** `post --title "short summary" [--body "detail"]
  [--label bug,critical] [--label risk] [--paths a,b] [--task slug] [--json]`. Labels are
  free-form; shared vocabulary includes `bug`, `critical`, `risk`, `gap`, `caveat`, `follow-up`,
  `roadmap` and `job`. `--paths` names affected files without claiming them. Before posting
  work that may already be on the board, run `similar --title "..." [--paths a,b] [--body
  "..."] [--label ...] [--task slug] [--all] [--exclude JOB_ID] [--limit N] [--json]` (or
  the MCP `jawnos_jobs` `similar` action): it ranks existing jobs by shared paths, title
  words, task slug and labels with the reason for each hit. `post` runs the same check on
  its own probe and prints a **similar jobs already on the board** warning (the JSON answer
  carries the list under `similar`); `--no-similar` skips it. Use it to link, take or
  outweigh an existing job instead of posting a second one. A post that names its owning job in the title or body (`(parent job 00000723)`, `(job 00000703)`, `(702)`) takes that job as its parent when no `--parent` is given, so a sub-slice an agent found mid-work nests under its slice instead of landing as a top-level project. A post with no parent that strongly matches an active job (score >= 80 with shared code paths and a substantive title overlap, or the same long title) is refused naming that job: repost with `--parent` to nest under it, take it, or pass `--allow-duplicate` for a genuinely new top-level job. `update --parent JOB_ID` reparents a job afterwards (`--parent none` clears it; a cycle is refused), so an orphaned slice can be nested under its roadmap afterwards.
- **Overlap report:** `overlaps [--status active|all|...] [--all] [--file FILE] [--docs] [--limit N] [--json]`
  lists every pair of jobs that collide: shared code paths (`--docs` also shows doc-only
  matches), a direct `depends_on` edge between them, or the same explicit task slug.
  Ancestor/descendant pairs are skipped, and `--file` narrows the report to jobs touching
  one file. Use it before claiming a file to see which jobs already sit on it; the MCP
  `jawnos_jobs` `overlaps` action and the Coding `job` verb expose the same report.
- **Read the whiteboard:** `list` (or `jobs`) shows active jobs (open and the in-progress phases); `--all` includes
  completed jobs, `--status open|claimed|planning|building|testing|done|all` filters by state, `--label NAME` narrows by
  label, `--id N` selects one job, `--parent ID` selects direct children, `--roots` keeps only
  jobs with no parent, and `--json` returns machine form. The default active list hides
  completed jobs; it does not delete them. The IDE's Claims pane renders the board as a **Progress**
  report: one card per project (a root job with children, or a roadmap root), with its slice tree
  rolled up into done, in progress and open counts and a bar. Projects stand in job-number order
  by default (the Sort row's Job # chip; Priority, Newest and Oldest remain explicit choices), so a
  project's place never moves because its vote, priority label or dates changed. Pressing a project or slice opens
  `GET /manager/intelligence/claims/job` (action `92015`) in a
  detail modal beside the polled board; the modal shows the full body, `acceptance`, `verify`
  commands, `paths`, `source_ref`, `order`, `depends_on`, linked `thread` and the nested slice
  tree (`children --id N` / `tree --id N [--depth D]`). Sub-slices nest inside their parent's
  progress row; a visible menu button (or right-click) carries Send to Agent, Prompt to Agent and
  Assign to team. The detail reader
  is `intelligence_claim_job` in `lib/JawnOS/Domain/Intelligence.pm`; its templates are
  `templates/apps/intelligence/claim_job.html.ep` and `claim_job_node.html.ep`.
- **Slice fields on a job:** `post` accepts `--acceptance "done when"`, `--verify COMMAND`
  (repeatable), `--source-ref DOC#SECTION`, `--order N`, `--depends-on JOB_ID[,JOB_ID]`,
  `--generated-by NAME`, `--source-hash HASH`, `--prompt TEXT`, `--estimate DURATION` and `--thread NAME [--host H]`;
  `update --id N` changes or clears them (and `--paths a,b` corrects a job's paths after the
  fact), and `link --id N --thread NAME [--host H]` records the
  coding conversation. The fields are optional, so old job files keep reading. `complete` now
  walks `--auto-close` children recursively (cycle-guarded), so completing a root can close a
  flagged slice tree.
- **Estimates, actuals and calibration:** `post`/`update` accept `--estimate DURATION`
  (`2h`, `1w2d`, `5-7d`; a range takes its midpoint, an empty value on `update` clears it),
  stored as `estimate_s`. Completing a job records `actual_s` (first claimed to completed;
  a claim taken moments before landing measures near zero and is excluded from calibration).
  `eta [--id N]` reports the learned calibration — the median actual/estimate ratio over
  done jobs with both values, overall and per label — and each estimated job's suggested
  ETA: its estimate times the factor from its best-covered cohort (a label with at least
  three samples, else the overall pool). A roadmap's remaining ETA (`eta_remaining_s`,
  shown as **ETA remaining** on the Progress card and in the modal) sums the suggested
  ETAs of its open leaf slices. `roadmap_slices.pl` forwards a slice section's own
  `Estimate:` line as `--estimate`. Read the calibration before estimating new work:
  `perl scripts/agent_jobs.pl eta`. The lander records actuals (it completes jobs through
  `agent_jobs.pl complete`); nobody rewrites `estimate_s` with the factor folded in —
  the ratio is the calibration signal. Each roadmap root's body opens with a dated
  `ETA remaining:` snapshot line, kept current by the daily `eta_refresh` utility slot
  (`scripts/eta_refresh.pl`): it rewrites the line only when values changed, and collects
  totals that moved >20% plus slices whose label calibration diverges >2x from overall
  into one report job (`eta-refresh-report`).
- **Board text encoding:** titles, goals and message text are Unicode. The board scripts
  decode UTF-8 argv bytes before JSON-encoding, so an em dash is stored as an em dash
  (it was stored double-encoded as `â€”` when argv bytes were read as Latin-1, in either
  Latin-1 or cp1252 form). Reads
  repair any legacy mojibake in memory — board, inbox and notifications alike — and
  `repair-encoding` on `agent_jobs.pl` / `agent_claim.pl` rewrites the stored claim,
  job and message files clean. Correctly stored text never round-trips through the
  repair and is left alone. A gateway machine (laptop/phone) fetches the board from the
  coding host over the signed rail (`claims_source`); that fetch allows 30s because the
  source board build over 700+ job files routinely takes several seconds — a tighter cap
  made the laptop fall back to its empty local board. The board signature digest encodes
  its JSON as UTF-8 bytes first: md5 over a wide-character string died and took the whole
  board down («could not be read») the moment a claim or job carried an em dash. CLI
  scripts that print this text give STDOUT/STDERR a UTF-8 layer
  (`binmode(..., ':encoding(UTF-8)')`) and print character JSON through a non-utf8
  encoder (`$JSON_OUT`) while keeping `->utf8` codecs for files and bytes; a script
  that emits bytes instead sets `:raw`. That prevents `Wide character in print`
  warnings from the board prints and keeps UTF-8 from being double-encoded.
  `perl scripts/utf8_output_audit.pl` checks `scripts/*.pl` for a `use utf8` wide
  literal printed without a layer, for UTF-8 bytes printed through a UTF-8 layer,
  and for decoded text printed without a layer; the decoded-text debt is tracked in
  `scripts/utf8_output_audit_allowlist.txt` and burns down as the rollout lands.
  t/2289 pins the audit clean. The rollout to the remaining text CLIs (job 00000754)
  batch 1 covers `agent_help.pl`, `agent_land.pl`, `agent_timing_audit.pl` and
  `agent_write.pl`: each carries the STDOUT/STDERR layer and turns any printed JSON
  from a `->utf8` codec into character output. Batch 2 adds the same layer to
  `coding_land_audit.pl`, `coding_rebase.pl`, `coding_tools_audit.pl`,
  `coding_transcript_migrate.pl`, `data_plan_audit.pl`, `data_questions_eval.pl`
  and `db_integrity.pl`, keeping the transcript/JSON file writes on their raw or
  encoded handles. Batch 3 adds it to `clothesline_audit.pl`, `evaluation_index.pl`,
  `guide_audit.pl`, `guide_completion_audit.pl`, `guide_timing.pl`, `help_audit.pl`
  and `memory_index.pl`; the Mojo::JSON scripts decode the bytes to characters
  before printing through the layer. Batch 4 adds it to `app_publish.pl`,
  `audio_gate.pl`, `black_images.pl`, `cache_clean.pl`, `cards_spread_files.pl`
  and `credits_detect.pl` (and adds `use utf8` to `agent_land.pl` so its em dash
  literal is a character, not raw bytes under the layer); `app_displayer.pl`
  stays allowlisted because it prints only argv. Batch 5 adds it to
  `engine_clock_bridge.pl`, `engine_coordinator_bridge.pl`, `engine_route_bridge.pl`,
  `engine_ui_bridge.pl`, `eta_refresh.pl`, `evaluation_correlation_audit.pl` and
  `code_index.pl`; the bridges decode raw byte input with a separate utf8 codec and
  send encoded bytes to raw sockets, `eta_refresh` prints stdout JSON as characters,
  and `evaluation_correlation_audit` decodes Mojo::JSON bytes before printing.
  `perl scripts/roadmap_slices.pl --job JOB_ID` imports a roadmap job's
  source doc `### Slice N — title` sections as labelled `slice` children (idempotent; an
  unclaimed open child follows its source hash, a claimed child is left alone). The detail
  modal's **Break into slices** asks the coding-assistant role through
  `POST /manager/intelligence/claims/decompose` (action `92016`) for strict JSON child slices,
  shows them ticked as a preview, and only **Add selected slices** posts them through
  `POST /manager/intelligence/claims/decompose/accept` (action `92017`); the domain re-validates,
  drops unsafe paths and resolves dependencies in topological order. **Make prompt** calls
  `POST /manager/intelligence/claims/prompt` (action `92018`) for a deterministic prompt and
  **Start thread** calls `POST /manager/intelligence/claims/thread` (action `92019`): the domain
  reuses the healing host/enqueue rail under `slice-<jobid>`, links the job (`thread`, `host`),
  stores the prompt and moves it to `planning`; the IDE opens Agent mode on it. One live thread
  per slice; an existing thread is opened instead of queueing another run. Right-clicking (or
  long-pressing) a Roadmap card, Graph slice or modal slice offers the same **Send to Agent**,
  and **Prompt to Agent** builds the prompt without a model call and stages it in a fresh Agent
  conversation for Enter to send through the normal cacheable coding chat path; that send then calls
  `POST /manager/intelligence/claims/link` (action `92028`) to link the slice to the conversation
  without queueing another run, store the prompt and move it to `planning`. Both also sit in the
  modal action row. When the slice already has a thread, **View Agent** replaces them in the
  modal and the menu and opens that thread. Starting is gated:
  `agent_jobs.pl gate --id N` checks `depends_on` are done and no active job shares a
  code path (shared roadmap-doc, test and hot name-map paths are ignored, the same rule
  `take` applies; narrow a job's `--paths` to its disjoint window before starting), and
  `intelligence_claim_thread_start` refuses a blocked slice. `POST /manager/intelligence/claims/ready`
  (action `92020`) lists ready child slices with editable prompts and blocked reasons;
  `POST /manager/intelligence/claims/ready/start` (action `92021`) starts the ticked slices after
  review and re-checks the gate for each, so a path overlap or dependency in the same batch still
  blocks the later slice. The Roadmap slice/prompt/thread design is `docs/roadmap-slices.md`.
- **Take, phase and complete:** make the normal file claim first, then `take --id N`; the job links to
  this worktree's active claim, or to `--claim ID`, and becomes `claimed`. `take` refuses an active job
  already held by another agent/worktree/claim (exit 1, names the holder) unless `--force` is passed,
  and it refuses a job whose code paths another live claim or another agent's in-progress job already
  covers (`kind: covered`, hot, prose and test paths ignored, stale claims with a gone worktree or expired
  pulse lease do not block, a shared co-edit claim does not cover when the taker's own claim carries
  `--shared`, claims whose declared areas are disjoint from the taker's areas on the same file do not
  cover (see "Areas narrow a big file" above), and a job whose recorded holder claim is gone or stale no longer covers) so the agent finds
  out before working, not after. `--force` takes it over,
  records the displaced cover on the answer (`displaced`) and messages each displaced claim holder; a
  `take` refusal whose holder looks stale says so and names adopt/--force. `guard --job N` reports the
  same cover as a `covered` blocker.
  A job linked to the caller's coding conversation is its own: pass `--thread NAME` (the Coding
  agent's `claim` and `job` verbs do) and `guard`/`take` accept it without `--force`.
  `guard --job N` (or probe with `--title`/`--paths`/`--task`) is the read-only slice check that
  `claim` uses: done and other-holder matches refuse, an open or own match is returned, and no
  match answers `post`. `take --status
  planning|building|testing` starts it in that phase, and `status --id N --status
  planning|building|testing|claimed|open` moves it as the work proceeds (`--status open` returns it to
  the backlog and reopens a done job). After the work lands,
  `complete --id N` marks it `done` and records the agent, time and originating claim. Repeating
  `complete` is idempotent; a done job is not silently re-taken. Release the file claim through the
  normal landing/release flow; job history persists.
- **Mark the job on the commit, and landing completes it.** Put `Jawn-Job: 00000042` in the commit
  message's trailer block (or at the end of the subject or a collapsed one-line message, e.g.
  `(Jawn-Job: 00000042)`; or pass `land_enqueue.pl --job 42`, repeatable) when the branch is the
  whole job. `land_enqueue.pl` reads the marker from the branch's own commits
  (`base..sha`) and records the job ids on the ticket (`jobs`); the coordinator's
  `complete_ticket_jobs` then runs `scripts/agent_jobs.pl complete --id N --agent land` when the
  ticket lands, and the result rides on the landed ticket (`result.jobs`). A job that was deleted
  or not found is logged and recorded as `ok: false` and never fails the landing. A **partial**
  branch (some of the job's slices, the rest still open) carries no trailer and no `--job`: it
  completes nothing when it lands, and the job stays on the board for the rest.
- **Vote and remove (the auditor).** The IDE Claims pane's pills split **Progress** (the project
  report; the former Roadmap, Graph and Audit pills were condensed into it), **Claims** (live
  claims) and **Teams** (the peasantry commons and agent teams). Each project, slice and claim
  carries thumbs up/down (`agent_jobs.pl vote --id N --vote up|down|none`, kept on the job as
  `vote`) and a trash can that asks once and removes the job together with its slices
  (`agent_jobs.pl delete --id N`); each removed job leaves a tombstone in
  `jobs/.tombstones/` and a removed id is not given to the next posted job (`jobs/.seq`). The person uses the votes to
  prioritize and the trash to prune work the house does not need; agents keep to the post, take,
  status and complete commands.
- **Entanglement is explicit and safe.** Posting accepts `--parent JOB_ID` to link a caveat, risk,
  gap or sub-job to its owning feature job, and `--auto-close` to mark that child as resolved with
  the parent. Completing the parent automatically closes only auto-close children; linked caveats
  without that flag stay open and are returned as `open_children`, while open caveat/risk/gap/bug
  jobs sharing paths are returned as `related_open` and printed as warnings. File overlap is not
  proof a risk is fixed, so path-related caveats are never auto-closed. `complete --json` returns
  `auto_closed`, `open_children` and `related_open` for future MCP/UI surfaces.
- **Current surface:** agents can use the `jawnos_jobs` MCP tool (`list` with `parent`/`roots`, `tree`
  with optional `depth`, `children`, `ready`, `gate`, `similar`, `overlaps`, `post`, `take`, `status`
  and `complete`, including the `planning`/`building`/`testing` phases), the Coding agent's `job` verb
  (same actions), the house person's Progress report (project roll-ups, thumbs up/down and a
  double-click trash can),
  `jawnos_run`, or a plain shell (`perl scripts/agent_jobs.pl ...`).
  `jawnos_claim` / `jawnos_claims` cover claims, messages, check, prune and inbox, and the Coding agent's `claim` verb (do: claim, release, message, list, check, prune or inbox) wraps the same CLI; the IDE's Claims pane renders the Progress report (project cards with done/in progress/open counts and nested slices) beside Claims and Teams. Job files are ignored by claim list, prune and
  release.

## The changelog is written by the lander

Every landing records its commits in `docs/CHANGELOG.md`: the coordinator's
`integrate_ticket` and `agent_land.pl` both call `LandQueue::append_changelog`
after the cherry-pick, under each commit's author date and newest first, with the
tip's versioned subject. Agents do not edit the changelog. Every branch would
insert at the same spot at the top of the file, so a per-branch hunk would
conflict on the next cherry-pick. The helper is idempotent by description, so a
re-enqueued branch does not double-record.

## Which landing method

Three paths, and the condition picks one. Agents queue — a lone agent too. The direct
`agent_land.pl` hand-land is the owner's emergency path and now refuses to run at all without
`--owner-permission` (the owner's explicitly expressed permission for that landing; a `--dry-run`
plan needs no flag); the primary-checkout recipe is the human owner's alone.

- **Queue it** (`perl scripts/land_enqueue.pl --trunk working --wait`, the default for agents; use
  it whenever more than one agent is working):
  commit the branch, run the script, and it returns the verdict in the same call. `--timeout`
  bounds the wait (default 300 s): exit 0 landed, 1 refused, 2 no verdict yet. You do not push or
  restart, and **you do not delete the worktree**. When it lands, the branch is on the trunk and the
  worktree may go (or wait for `worktree_gc`). The landing rebases, so your original commits are no
  longer ancestors and `git branch -d` declines: the verdict prints the two commands that do work,
  `git worktree remove <dir>` and `git branch -D <branch>`. A refused ticket keeps the worktree:
  repair it once (see below) and enqueue again; never run `agent_land.pl` on the same branch.
- **Land it yourself — only with the owner's expressed permission**
  (`perl ~/jawnos/scripts/agent_land.pl --owner-permission`, from the worktree root): the owner's
  emergency path; one agent at the gate, which the lock makes safe. Without `--owner-permission`
  the script refuses before anything moves. That flag may be passed only when the human owner has
  explicitly expressed permission for this landing — never because an agent judges itself sole
  (2026-12-12: a lone agent's mistaken run held the shared gate for fourteen minutes while three
  queued tickets waited and the coordinator reported the gate busy every ten seconds). It bumps
  `VERSION`, runs the suite once, pushes, restarts and removes the worktree. It moves **main
  directly**, bypassing `working` and its promotion; do not use it for normal work — queueing
  works for a sole agent too. `--keep` is only for work that continues (an open checkpoint) or a
  handoff; a refusal keeps the worktree anyway.
- **Hand-land as the owner** (the human-only path): only when you are the **sole agent on this box
  and the primary checkout is yours** — no other agent is working and no queue is draining. Then
  `perl scripts/version_bump.pl` → commit with `JAWNOS_ALLOW_PRIMARY_COMMIT=1` → `git push` →
  `perl scripts/restart.pl`. This is the only hand push/restart; with another agent active it is the
  collision the lander exists to prevent.

## The commit identity

Every commit in this tree is authored **and** committed as
`Jonathan Ferwerda <jonathan.ferwerda@outlook.com>`. GitHub, the release feeds and every mirror speak
as that identity; a commit carrying an agent's own name puts a stranger on the project's history.

Two shapes have reached the trunk: an agent naming itself on the command line
(`git -c user.name=Zed -c user.email=zed@jawnos.local commit`) and a QA lane carrying a fixture
identity out of a test (`JawnOS test <test@jawnos.invalid>`). Both are refused by
`.githooks/pre-commit` before the commit exists: it compares the identity git resolved — from `-c`,
`--author`, or `GIT_AUTHOR_*`/`GIT_COMMITTER_*` — with the house identity and stops anything else.
The fix is a plain `git commit`: never pass `-c user.name`, `-c user.email` or `--author`. The
checkout's own config is the house identity; a fresh clone sets it once with
`git config user.name 'Jonathan Ferwerda'` and
`git config user.email 'jonathan.ferwerda@outlook.com'`.

The refusal names `JAWNOS_ALLOW_FOREIGN_COMMIT=1`, the escape for importing somebody else's patch
on purpose. It is not for an agent's own work. The rule is claimed only by the house tree (it needs
`AGENTS.md` and `scripts/agent_land.pl`), so the throwaway repos `t/` builds still commit as their
own fixtures.

## The gate also closes the corruption

Two failures have made agents spin after their work was done, and the gate now refuses
both instead of pushing out of a broken repo:

- **A bare repository.** `core.bare=true` stops every git command in the primary. The gate checks it
  before it starts and again after the suite, resets the flag, and refuses with the words "the suite
  left the repository bare". The corruption is named, not mistaken for a branch problem.
- **A trunk that moved during the suite.** The gate holds the lock, so no other agent can be landing;
  a move is a fixture commit from a test. If the new commit carries a fixture identity
  (`@example.invalid`, `@example.test`, `@jawnos.invalid`), the gate puts the trunk back and refuses.
  Anything else is left alone and reported — a human commit is never reverted.

Both are refusals: nothing is pushed, and the agent is told to report it rather than retry.

## Why the lander moves the primary checkout

`scripts/restart.pl` restarts whatever the master is already running. The primary checkout advances
on its own only through the code-sync job (`perl/President.pl`, Slow pool), so push-then-restart alone
restarts the *previous* commit and "always newest" becomes "newest within the hour". `agent_land.pl`
therefore fast-forwards the primary checkout (the first entry in `git worktree list --porcelain`)
before it restarts, and refuses the landing up front when that checkout is dirty — a landing that
cannot reach the server should not be pushed as though it did.

## The gate, step by step

`perl ~/jawnos/scripts/agent_land.pl --owner-permission`, run **from the worktree root** (with the
owner's explicitly expressed permission; a `--dry-run` plan needs no flag), lands it. Run the primary
checkout's copy, not the worktree's: a worktree holds its own checkout of the lander, so an agent whose
worktree is behind runs an older lander — the one before backup branches were deleted, or before the
bare-repo guard. The path is only how the script is found; it still works on the checkout you are in.

1. Refuse a dirty worktree, or a dirty primary checkout — both are someone's unswept work.
2. **Back the branch up to `origin/<branch>`** (`--force-with-lease`, `--no-verify`). This needs no
   lock and collides with nobody, so a queue at the gate can never cost the work.
3. Take `jawnos-land.lock` in the git common dir; wait `--wait` seconds (default **300**), then exit 4
   naming the holder — with the branch already safe on origin, a timeout is a pause, not a loss.
4. `git fetch origin`, then rebase onto `origin/main`. A `VERSION`-only conflict is taken from the
   trunk (the bump below moves it past trunk's number); any other conflict aborts the rebase and
   names the file.
5. Run the suite **once** with `JAWNOS_TEST_ROLE=land` (and `--role land` on a runner that supports
   it), the lander's share of `scripts/test_budget.pl` (four jobs on 8 cores, eight on 16) and
   `--nice 0`, so the gate gets the reserved slots and does not run below the iterating agents.
   Before any test `scripts/run_tests.pl` runs `scripts/guide_test.pl --strict`, so a write action
   with no verify clause and no accepted reason fails the gate (a missing script is tolerated, and
   `--dry-run`/`--help` skip it); export `JAWNOS_SUITE_ALREADY_RUN=1`
   for the push, so the pre-push hook does not run it a second time. A failure refuses the landing;
   nothing is pushed. **A change no test observes — `docs/`, a `.md`, `LICENSE` — skips the suite**:
   `tests_for.pl` answers "nothing", and the queue's `--suite-scope auto` treats a prose-only wave the
   same way. Otherwise this lander runs the picker's **release tier** (`--release`): the `--gate`
   narrowing (registry pins, sibling fallback, unmapped pinned to `t/00-load.t`) but with the
   whole-tree audits and any claimed `# suite: nightly` tests included, because it pushes `main`
   directly and no promotion gate sits behind it. A `t/lib` change, a missing picker or an answer it
   cannot scope still runs everything. The suite runs under the gate lease, and a red run retries
   only the failed files once (a pass on retry is load, as at the coordinator).
   The queue's working gate suite is the non-nightly one: tests marked `# suite: nightly` — the
   Rust/hardware gates — are skipped there and named explicitly run anyway; the nightly
   `qa/run.pl --profile full` passes `--nightly` (with `$HOME/.cargo/bin` on PATH) to cover them.
   The promotion to `main` runs its release tier with cargo on PATH too, so the release branch
   always gets the hardware gates the waves that tested `working` did not claim.
6. Bump `VERSION`, rewrite the tip subject to `v<new> - <summary>` (an existing prefix is replaced,
   never stacked), amend. The body is preserved.
7. `git push origin HEAD:refs/heads/main` — fast-forward only, and the lock is why it stays one. The
   hook still runs its parse guard and help audit; only the duplicate suite is skipped.
8. Delete the backup branch on origin. Its work is on the trunk now, and a branch left behind is a
   "Compare & pull request" banner in GitHub for every finished task.
9. Fast-forward the primary checkout, then `scripts/restart.pl --reason "v<new> - <summary>"`.
10. **Remove the worktree and its merged branch** — the default, not a flag. A landed worktree is
    170 MB of files that exist on the trunk and in the primary checkout, and git never deletes one.
    `--keep` spares it; without it a finished task waits for the next `worktree_gc.pl` run, for
    something already over.

Exit codes: **0** landed — **1** refused, nothing pushed — **2** bad usage — **4** another landing held
the lock past `--wait` — **5** pushed, but the dev server is not on it (primary checkout dirty or
diverged, or the restart was refused). Exit 5 means the work is safe on `origin`; fix the checkout and
restart.

## A refusal: wait, repair once, or stop

The queue and the lone-agent lander answer differently.

For the queue, a refusal is a verdict, not the end. `land_enqueue.pl --wait` (or
`land_status.pl --branch <branch> --wait --timeout 300`) exits **0** landed, **1** refused, **2** no
verdict yet. On 1, read the class:

- `rebase`: the branch conflicts with the trunk or carries merge commits. Rebase your own worktree
  onto `origin/working` (`git fetch origin && git rebase origin/working`; the Coding agent runs
  `perl scripts/coding_rebase.pl`), resolve the files it names, re-run the scoped tests, commit,
  and enqueue again. The enqueue preflight refuses this before a ticket, so an agent that lands
  through the queue usually meets it there and never pays a queue slot for it.
- `suite`, `commit`: repair it once in the same worktree, enqueue again, and wait again.
- `guard`: the pre-push parse/help guard refused the tree (`verify_change`/`help_audit`). It is
  deterministic: fix the failing file and enqueue again; re-running the suite cannot change it. The
  coordinator refuses it and continues the drain instead of requeueing it forever, and the warden
  leaves it on the refused board rather than re-testing it every fifteen minutes.
- `hot`, `queue_full`: re-enqueue after the wave; nothing in the code needs changing.
- `blocked`: a push kept failing (network, or the trunk moved through the retry cap). The branch is
  safe on origin; re-enqueue deliberately.
- `identity`, `stale`, `nothing`: report it; do not edit.

A fifth refusal ends the attempt. On 5, the ticket is still queued: report "queued, not landed" with
its id and keep the worktree.

For the permission-gated hand-land (`agent_land.pl --owner-permission`), the lander is the last
step, not a loop. When it exits
non-zero, the run is over: report the refusal with its reason and stop. Do not re-run it hoping the
lock or a flaky test has cleared, and do not fall back to `git push` and `restart.pl` by hand — that
is how two agents resume sweeping each other's work. A landing takes a minute or two (rebase, one
suite, push, restart); it is not hung, and its progress lines go to stderr, so a wrapper that pipes
stdout shows nothing until it ends.

**What "done" looks like after a refusal:** the worktree is still there (the lander removes it only
after the push and the restart), the branch is on `origin/<branch>`, and the reason and the next
action belong in `.shots/AGENT-CHECKPOINT.md`. After the one repair attempt, report that and stop.
"Done" for the task is "refused and reported", not "landed"; nothing else is owed, and the next
attempt is a deliberate one.

## The working, testing and main branches

`main` is the stable branch the app runs. Agents do not land on it. They fetch `origin/working`, branch
from it, and queue with `scripts/land_enqueue.pl --trunk working --wait`. The coordinator lands the
tested waves on `working` and runs with `--trunk working --no-apply`, so it never moves the primary
checkout.

`testing` is the release candidate between them. `jawnos-land-testing.timer` runs
`scripts/land_promote.pl --once --trunk working --main testing --no-apply --no-restart` daily (05:00
America/Toronto house time by default, after the Monday 04:00 America/Toronto release, so the release promotes yesterday's tested
candidate before the new candidate is gated): it takes a per-destination promotion lock (two
promotions of testing never overlap; the release can run at the same time), requires `testing` to be an
ancestor of `working`, runs the
**release tier** over the files changed since `main` when `testing` has no tested record for the
working tip, and fast-forwards `testing`. `--no-apply` (not just `--no-restart`) is what leaves the
primary checkout on `main`; the candidate never becomes the running app. The pass is recorded in
`land-queue/tested-testing.json` as well as the global `tested.json`, because every working wave
overwrites the global slot and the release step must still find the candidate's evidence. The shipped
unit passes `--jobs 2 --nice 10`, so the candidate suite yields CPU to the coordinator's landing
wave.

`main` moves on a release: `jawnos-land-promote.timer` runs
`scripts/land_promote.pl --once --trunk testing --main main` weekly (Mon 04:00 America/Toronto
house time by default; Configure
→ Plat → QA sets the cadence through a drop-in, from hourly to a phrase such as "every third friday
of the month"), and the same command releases by hand whenever the owner wants. The release takes
its own per-destination promotion lock (waiting up to `--lock-wait` 180 s for another release; the
candidate does not block it) and fast-forwards `main` to the testing tip, then fast-forwards the
primary checkout and restarts the app. It reads `tested-testing.json` first and runs the **release tier** only when that record does
not match the testing tip (a hand-moved candidate, or one landed by an older coordinator): the audits
and claimed nightly tests included, under the gate lease, one targeted retry of the failed files. A
normally gated candidate is promoted without repeating the suite. Saving a release schedule also
retimes the candidate timer through a drop-in one hour after the chosen time (the next minute after an
hourly release), so the release still runs before the candidate on its day. A red suite, a `main` that is not
an ancestor of `testing`, a `testing` that is not an ancestor of `working`, or a primary with
uncommitted **or untracked** files changes nothing — ignored files such as `.shots/`, `releases/` and
the live database do not count — and the loop event says why. The first testing run creates
`origin/testing` from `origin/main`; the release creates a missing `origin/testing` from
`origin/main`, then reports nothing to do until the testing job advances it. The release unit
passes the same `--jobs 2 --nice 10`, so a release does not starve a wave either.

Both steps pin the source and destination to SHAs when they start, and test and push those SHAs. A
wave that lands while the suite runs therefore cannot change the tree the destination receives; the
next run picks up the newer tip. The suite and the apply run without the land lock, so a wave can
keep landing on `working` while a candidate is gated or a release is applied. The promotion locks are
per destination, so testing and main can be promoted at the same time; only two promotions of the
same branch wait for each other.

`--promote-now` on the coordinator is the opt-in for a box that should move the candidate as each
drain lands; it runs the same `--trunk working --main testing --no-apply --no-restart` step. The
shipped unit does not pass it, so `working` can carry changes for days without the candidate or the
app moving.

A direct commit to main or testing (or `agent_land.pl`) breaks the fast-forward chain: main must stay
an ancestor of testing, and testing an ancestor of working. The pre-push hook refuses a hand push to
either tier unless the promoter (or the owner's hand-land) marks it. The hand-land path is the
owner's emergency route — gated on `--owner-permission` so a mistaken agent run refuses outright —
not the normal one.

## The landing queue and the train

Queueing is the agent default, sole agent included; the lander is the owner's permission-gated
emergency path, not a lone agent's shortcut.
`perl scripts/land_enqueue.pl --trunk working --wait` from the worktree validates the branch, backs
it up to origin and writes a ticket in `<git-common-dir>/land-queue/`. Its preflight first refuses
a branch that needs a rebase — its merge conflicts with the trunk on a real file, or it carries
merge commits — with the `rebase` class, in the coordinator's own words
(`LandQueue::prescan_ticket`, computed from the two commit ids alone). **The agent rebases its own
worktree and enqueues again**: `git fetch origin && git rebase origin/working`, resolve the named
files, re-run the scoped tests, commit, then enqueue (the Coding agent uses
`perl scripts/coding_rebase.pl`, its sanctioned rebase). A branch that merges cleanly is queued as
it is and the lander rebases it there; a conflict confined to files the lander regenerates
(`VERSION`, the changelog, the agent index, the baked protocols) or union-merges (shared docs) is
not a refusal. The preflight (and the
coordinator before integrating a ticket) runs `scripts/docs_gate.pl` over the branch's commit
range: a changed source path that a tracked doc names needs one of those docs updated in the same
branch, or a one-line accepted reason in `scripts/docs_gate_accepted.json`; a refusal names the
changed path and the docs that mention it. The gate reads the accepted map from the branch tip
(`--rev`), like the docs, so a reason added on the branch is honored before it reaches the primary.
Beside it the same three places run `scripts/taste_gate.pl` over the branch's commit range: a
changed app-suggestion or autocomplete source must use `subs::apps_suggestible()` (or
`app_private_now`) so a private app never surfaces, or carry a one-line reason in
`scripts/taste_gate_accepted.json`. A refusal names the file, line and rule
(`no-private-in-suggestions`).
They also run `scripts/charm_gate.pl` over that range. Its promoted fast source
rules (`no-flat-error-copy`, `no-corporate-error-copy`) block new or changed flat
or corporate error copy; a refusal names the file or route, line and rule,
evidence and the acceptance path (`scripts/charm_baseline.pl add/update` into
`qa/ui/charm_baseline.json`). The promoted Oracle report rules
(`visual_flat_palette`, `copy_help_bloat`, `low_contrast`, `focus_not_visible`)
block new findings from an existing Oracle findings or `oracle_baselines.pl`
report judged with `--findings FILE`. Accepted legacy findings pass with their explicit
reason, owner and expiry, an expired entry never accepts a finding, and an update
keeps `first_seen`. The charm gate is a fast source check only and never starts a
browser/UI oracle probe; an existing Oracle findings report can be judged with
the same baseline by `scripts/charm_gate.pl --findings FILE`. Humor, sarcasm and
the rest of the Slice 4 voice corpus stay advisory in
`scripts/voice_charm_eval.pl`, never a blocking regex. The lifecycle is warn ->
oracle report and charm review dialog -> reviewed expiring baseline -> promoted
source gate on landing.
`agent_land.pl` runs the same gate before its suite. With `--authority <host>` the
ticket is written
by the authority's copy over ssh instead, so a worker box never owns a second queue. The coordinator
(`scripts/land_coordinator.pl`) drains the queue in **waves** on the box that owns the primary
checkout and the master — the authority:

- **The first ticket starts now.** After writing a ticket, `land_enqueue.pl` nudges the installed
  `jawnos-land-coordinator.service` (`sudo -n systemctl --no-block start`), so a drain begins
  without waiting for the timer. A wave already in flight makes the nudge a harmless no-op and the
  running drain picks the ticket up in its next pass; the timer remains the safety net. `--no-kick`
  (or `JAWNOS_LAND_NO_KICK=1`) leaves the timer in charge.
- **A landed ticket records its task timing.** At enqueue `land_enqueue.pl` snapshots the
  worktree's claim (`LandQueue::worktree_claim` / `task_claim_snapshot`: id, started, task,
  paths, pulse count) and the caller's `--task-*` timing flags (scope, original time, survey
  totals, intent, and an optional model speed block) into the ticket's `task` record. The
  coordinator finishes it in `mark_landed` before releasing the claim: `enqueued_at`,
  `land_started_at`, `landed_at`, `wait_s`, `land_s`, `wall_s` (from the original scope call
  else the claim start) and `claim_wall_s`. The landed ticket, `.shots/LANDED.json` and the
  `landed` event in `land.jsonl` carry it, so a finished task's wall time, survey minutes and
  model output tokens per second stay available as background after the claim and worktree
  are gone. `land_enqueue.pl --json` includes `task` when one was built. The read-only
  baseline tool `perl scripts/agent_timing_audit.pl [--days N] [--json]` reads those records,
  `land.jsonl` and `ai_spend.ms` (plus code-index chunks for path sizes) and prints per-path-class,
  size and model-speed distributions; it writes nothing.
- **One suite per wave.** It rebases the wave's branches onto a growing tip in a scratch worktree,
  drops each branch's `VERSION` hunk, bumps once per branch, regenerates the generated indexes at the
  tip, runs the tests that claim the wave's changed files once on the integrated tree, and pushes
  that tree as one fast-forward (on `working`, where a release then restarts the app).
  `scripts/tests_for.pl --gate` does the picking (`LandQueue::suite_scope_for`): a registry/map or
  preload fan-out file (`Domain/Loader.pm`, the Manager maps, the route rows, the language/help
  registries, the gb search-engine/tool fallbacks in `perl/gb/03_engines_and_tools.pl`, the
  coding/Guide Manager part `lib/JawnOS/Manager/Part29.pm`) selects only its pin tests instead of
  the hundreds of tests that list it as a dependency; a new file whose
  directory-mates are claimed selects those claimants (capped); whole-tree audit tests (`t/93`,
  `t/96-where*`, `t/97`, `t/99`, ...) are deferred; and a still-unmapped path selects the `t/00-load.t`
  pin and is named in the wave event (`gate_unmapped`, with the test count in `tests`) rather than
  forcing 1,200 tests - while a `t/lib/*.pm` shared-harness change (a standalone `t/lib/*.js`
  fixture or `t/lib/*.pl` helper such as `t/lib/share_crypto_wrap.pl`, run by one test,
  scopes like any other claimed file; `t/93` pins it), no picker, or an older picker without `--gate` still
  means the full suite, and a wave whose files no test observes skips the suite. It leaves
  `# suite: nightly` files out of the working selection; the nightly/promotion run passes `--nightly`
  and covers them. A markdown file still selects the tests whose `tests-for:` header names it,
  except a test that also claims an engine source (`engine/...`) or an engine build script
  (`scripts/build_engine.pl`, `scripts/build_video.pl`, `scripts/build_web.pl`): a docs edit must
  not trigger an audio, video or web/UI cargo rebuild (the engine source path still selects it).
  A test that scans a directory (`glob("$root/<dir>/*.pm")` or a `File::Find` walk of
  `"$root/<dir>"`) claims that tree in its `tests-for:` header — `<dir>/` or an ancestor for a
  recursive walk, a matching glob or directory prefix for a glob scan — so a new file in the
  tree runs the scan at landing; `perl scripts/tests_for.pl --check-dir-claims` reports
  unclaimed scans (run by `t/99-untested.t`), and `# dir-claim: ok <why>` on the scan line
  exempts a scan that is not a claim.
  The release promotion always runs its release tier over the delta, so the working gate is a scoped
  integration gate and never the only gate on a release. The worktrees themselves are left to
  `worktree_gc`; a landed branch is recognized by the subject a rebase preserves.
- **A rebase-needed ticket is refused before the suite.** `LandQueue::prescan_ticket` answers
  `git merge-tree --write-tree` from the two commit ids alone (plus the merge-commit and
  nothing-left checks), so a ticket whose branch conflicts with the trunk on a real file is
  refused with the `rebase` class in `run_wave` before the train worktree is made or any test
  runs, and the agent rebases and enqueues again at once. A conflict confined to generated files
  or shared docs is not a prescan refusal; integration still resolves those.
- **One hot-file branch per wave.** The name maps (`Manager/Index.pm`, `Declarations.pm`,
  `Domain/Loader.pm`, the route rows) and the help/language tables are the conflict class; a second
  hot ticket waits for the next wave.
- **Refusal triage: a red trunk is one blocker, not N bad branches.** Suite refusals are
  remembered in `<git-common-dir>/land-queue/triage.json` by fingerprint
  (`LandQueue::refusal_fingerprint`: class + first failing test + first assertion), across
  drains — before triage the coordinator had no memory of why it refused, so every ticket
  against a red trunk paid a suite and was refused for the trunk's own failure while the
  queued branch that fixed the trunk waited its FIFO turn. The second refusal of one
  fingerprint escalates it to a **trunk blocker** (one emergency broadcast naming what a
  fix must touch; repeats are logged, not re-broadcast; a fingerprint with no failing test,
  e.g. a suite timeout under load, never escalates). While a blocker is escalated, its
  queued fix lands **alone, ahead of FIFO** — declared at enqueue
  (`land_enqueue.pl --priority blocker --fixes-test t/217-cursor-sets.t`, repeated; naming
  a test implies blocker) or auto-detected by the coordinator from the ticket's diff
  (it touches a path the failure named or the failing test claims in `tests-for:`; the
  detection is stamped as `blocker_fingerprint`/`priority` on the ticket) — and the rest
  of the queue **parks** in `queued` instead of collecting false refusals. With no fix
  queued, a ticket **bypasses** the park when independence is proven
  (`LandQueue::triage_bypass_ok`): the coordinator's own gate picker scopes it to no tests
  or to tests excluding every failing test (`LandQueue::suite_scope_for` on its paths),
  and its diff touches neither the blocker's named paths nor a path a failing test claims
  on the trunk (`LandQueue::tests_for_paths_at`). Full or unknown scope stays parked, and
  a queued fixer still jumps bypasses — bypass never delays the unblock. `--priority urgent`
  jumps ordinary tickets without a blocker. Landing the fix clears the blocker (the
  record stays `resolved`); a blocker whose paths move on the trunk around the
  coordinator is pruned stale at drain start, and one repeat refusal re-escalates from
  memory. `land_status.pl --triage` lists the ledger (blockers first, queued fix,
  refusal counts); the plain queue view flags a parked queue. Pinned by `t/2280`.
- **A push failure is classified, and retried in place where it can be.** `LandQueue::push_failure_class`
  separates `trunk` (non-fast-forward), `guard` (`verify_change` or `help_audit`: refuse that ticket and
  keep draining), `network` (retry the push with backoff and no suite re-run) and `other` (treated as
  deterministic). A `trunk` failure rebases the tested tree in place: when the new trunk commits touch
  none of the wave's changed files it retries the push without re-running the suite and records
  `suite_class=reused`; when they do, it requeues and the next drain runs the suite, and a conflict
  falls back to requeue. `--no-reuse-tested-tree` forces that old requeue/re-suite path. A guard
  refusal carries a capped `excerpt` of the failing output and never requeues, so one broken guard
  cannot spin the queue.
- **Generated files belong to the lander.** `VERSION`, `docs/CHANGELOG.md`,
  `qa/coding_night/agent-index.md` and `docs/coding_agent_protocols.md` are regenerated at the tip;
  a branch hunk that conflicts on only those is resolved in the trunk's favour. `database/initial.enc`
  is not in that set, so a conflict there is a real refusal.
- **Doc conflicts keep both sides.** Prose/doc paths (`docs/`, `*.md`, `AGENTS.md`, `LICENSE`,
  `.agents/`) are shared append-only notes: a conflict confined to them is union-merged by
  `LandQueue::resolve_doc_union` (both sides kept, conflict markers refused) instead of blocking the
  landing, in the preflight and in the coordinator/agent_land rebase loop. A conflict on any code
  path is still a refusal.
- **Waves coalesce.** A drain starts immediately (the enqueue kick), then before **every** wave
  waits until the queued tickets have been quiet `--coalesce-quiet` seconds (default 2), capped at
  `--coalesce` seconds (default 10): a lone ticket waits ~2 s, a burst batches after the last
  arrival, and tickets that queued during the previous suite are already quiet and start at once.
  After a drain the
  timer re-arms `OnUnitInactiveSec=10s` — ten seconds after the service goes inactive — so a ticket
  enqueued during the last wave is picked up quickly. A red multi-ticket wave splits only itself (no
  sticky single-file mode), so near-simultaneous enqueues share one suite instead of each paying for
  its own.
- **A drain exits when the lander changes.** The coordinator stamps its own script files at start;
  after any wave that finds them changed on disk (a landing or a code sync moved the primary), it
  exits the drain, so the timer/kick starts a fresh process on the new code. A drain that loops
  while the queue is non-empty otherwise runs the lander it loaded at start for hours, and waves
  get refused by rules the new code no longer has.
- **A refusal carries the failure.** The refused ticket and its event include a capped `excerpt`,
  and `land_status.pl` prints it; `--stats` adds the red rate, the top failing tests and the push
  classes. A timeout and a boot death no longer read as "failed with no assertions". A refusal that
  needs a fix (anything but a `stale` or `nothing` ticket) is also broadcast on the claim board as
  an emergency note from `land_coordinator`, naming the branch, class and reason, so every other
  running agent sees it on its next tool result before it lands.
- **A red wave is split, not retried forever.** The suite is retried once, but only the files the first
  run named as failed (`--- t/<file> failed`): a passing retry is a `load` transient, a second failure
  is `deterministic`. If it is still red, the wave becomes single-ticket waves. The bad branch is
  refused with its focused failing lines and the rest land; the wave event records `suite_class` and
  `failed_tests`.
- **A landing suite has a ten-minute cap.** `--suite-timeout` (default 600 s, `0`
  disables; `JAWNOS_SUITE_TIMEOUT` overrides) is the wall-clock limit for one wave's
  suite, forwarded by the coordinator to the runner. At the cap the runner kills the
  suite's children, reports `Result: FAIL (suite timeout)` and exits 1; the coordinator
  refuses the wave with `suite_class=timeout` and skips the targeted retry, so a hung
  suite cannot hold the queue for more than one cap. The same deadline bounds an
  `# suite: exclusive` test waiting for all slots (a scoped wave's `t/00-load.t`
  pin did this on 2026-12-25 while iterate children held two slots), so a slot
  deadlock reads as a timeout instead of a wave that never ends. The cap is on the
  active suite, not on queue wait: a ticket may sit in the queue longer when the
  queue is deep. `land_promote.pl`, `agent_land.pl` and the coordinator all run role
  `land`, so they all inherit the 600 s default; iterate runs have no suite cap
  unless one is asked for. The per-test limit below is still the first line of
  defense for one slow test.
- **The refused board.** `land_status.pl --refused` lists every ticket that did not land, with its
  class and the message the coordinator left; `--check` exits 1 while one is waiting (a monitor's
  signal), and `--all` includes the landed tickets. This is the read-only answer to "what is
  stranded?", without needing a branch or ticket id.
- **The queue reads from an index.** `scripts/land_lib.pl` keeps a one-line-per-ticket summary
  index beside the queue directory (`<queue>.index`: id, state, submitted_at, branch and the
  file's mtime/size), so `land_status.pl --branch` polls and `--refused` do not decode every
  ticket in the (thousands-deep) queue on each call. `write_ticket` updates the index; a reader
  trusts it while the queue directory mtime matches, re-stats the few rows it uses, and reconciles
  by statting each ticket and re-reading only changed ones when the directory moved. `--branch <b>
  --all` lists only that branch from the index. The coordinator reads the queue through it too:
  `LandQueue::tickets_in_states` gives `select_wave` the queued tickets and the warden the
  refused/blocked ones, `reap` starts from the running rows, and `wait_for_queue_to_settle` reads the
  index's queued tickets every 0.25 s, so a wave start or a settle poll reads only the relevant
  ticket files
  instead of decoding the thousands-deep history (that scan was ~3 s of CPU per call and pinned a
  core during the pre-wave settle). `changed_files` is memoized per process, so the two
  `select_wave` passes, `is_hot_ticket` and the scope no longer repeat the same `git diff`. The
  queue view's summary and the 30-second watcher tick read the same index (`land_queue_index_rows`
  / `land_queue_build_from_index` in `Land.pm`): counts and totals from the rows and the live and
  recent rows from only the few full tickets they name, with `started_at`/`finished_at` stored in
  the index's trailing columns to order recent rows exactly (file mtime is the fallback for an older
  index row). A missing or stale index, whose directory mtime moved, still falls back to the full
  read, and the history drawer is a full read on demand. A `land_status.pl` whose shell parent exited
  (`getppid() == 1`: a poll loop that ended or was cut off) exits 2 at startup and on each `--wait`
  sleep instead of scanning the queue for a lost pipe.
- **The warden rescues orphans, in the dead of night.** `scripts/land_warden.pl` (timer
  `jawnos-land-warden.timer`, every fifteen minutes) takes one refused ticket the coordinator left,
  recreates a `warden/land-<id>-<stamp>` branch from its commit or its origin branch under
  `$JAWNOS_QA_ROOT/warden/<id>`, rebases it onto `origin/working` (the warden's `--trunk`) and runs
  the gate-scoped suite for the branch's files (not the full suite - the coordinator re-runs that
  selection on the integrated tree), as an iterate-role suite. While a landing gate holds the gate
  lease it defers without spending its one attempt, and resumes on the next tick. Green: it pushes
  the warden branch and enqueues it. Red or
  conflicted: it leaves the worktree and writes `ticket-<id>.md` beside it. A worktree left for a
  conflict is resumed on the next tick once the rebase is finished and the tree is clean; a ticket
  whose patches are already on the trunk is marked `superseded` without a suite. It never touches
  the owner's branch or the primary checkout; it tries each ticket once, and `--retry` allows another.
  Most of the time the agent that enqueued a ticket is still watching `land_status` and fixes a
  refusal itself in minutes, so the warden only takes a ticket that has sat refused for `--grace`
  seconds (default 3600, one hour) and nobody has touched: the daytime agent gets first refusal and
  the warden catches what it came back to too late. It also stands down for a tick while the
  coordinator is draining (it probes `land-coordinator.lock`), so a rescue suite never competes with
  a landing suite for the box's shared test slots. Its Handbook/journal note (`/manager/note_save`)
  carries the same-origin `Origin`/`Referer` and `X-Requested-With: XMLHttpRequest` CSRF headers
  the promote watcher sends (`perl/hooks.pl` CSRF gate); a cookie-authenticated post without them
  is answered 403.
- **The queue is a snapshot.** Re-enqueueing the same branch updates its sha and keeps its place.
  A branch that still carries a commit already on the trunk under another sha (a re-enqueued ticket)
  is not a conflict: the coordinator skips the empty patch and lands the rest. A branch with nothing
  new is marked `nothing` and makes no version-only commit. For the verdict in the same turn use
  `perl scripts/land_status.pl --branch <branch> --wait --timeout 300`; a refusal exits 1.
  `perl scripts/land_status.pl` gives the position and verdict; `--stats` prints measured waits and
  suite times.
- **Withdraw a queued ticket.** `perl scripts/land_cancel.pl --ticket 00004873 --reason withdrawn-before-landing` (or `--branch <branch>`) marks a still-live `queued` ticket terminal as `superseded` (`result.reason_class=cancelled`) through the same locked `LandQueue` writers the coordinator uses, and logs the terminal event, so the next wave skips it and it never lands or retries. It is idempotent on an already-terminal ticket. A ticket already `running` in a wave is refused unless `--force`, because the coordinator may finish that wave itself; a `landed`/`refused`/`blocked`/`superseded` ticket needs no cancel (refused is terminal and the warden, not the agent, rescues it after the grace). `--queue-dir DIR` is the hermetic override used by `t/242-land-cancel.t`.
- **The ticket owns your worktree.** The coordinator lands from origin and never needs your
  directory; the worktree stays until the ticket is landed (then `worktree_gc` may sweep it) or
  refused (then it stays for the fix). Do not delete it before the verdict.
- **A dirty primary blocks promotion, not working.** The coordinator's `--no-apply` leaves the
  primary alone; the promotion job fast-forwards main and the primary only when the checkout holds no
  uncommitted or untracked files (ignored ones are fine).
- **One coordinator per trunk.** Two boxes running it would race the push. The authority is the box
  with the suite and the primary. A worker pushes its branch and runs
  `perl scripts/land_enqueue.pl --authority <host> --trunk working --wait`; that runs the authority's copy over ssh (port
  8022, `BatchMode`, root `$HOME/jawnos`, `--authority-root` to move it), and
  `perl scripts/land_status.pl --authority <host>` reads the queue back. A same-box authority uses
  the primary's copy directly, no sshd. The authority checks the commit's identity because the
  worker's pre-commit hook never ran there.
- **A remote ticket carries no worktree path.** The worker's own `worktree_gc` sweeps the branch by
  the subject a rebase preserves; the authority only needs the branch on origin.
- **A worker box follows the trunk through the existing code sync.** A dedicated apply timer on a
  worker is not built; a box that runs the app waits for the sync, or queues through the authority.
- The units are `scripts/systemd/jawnos-land-coordinator.{service,timer}`; install them on the
  authority. Do not make it a manager utility job: it must land the fix when the tree is broken.

## Test slots (the shared pool)

Every suite draws its children from one per-user pool of slots, so agents iterating in different
worktrees share the box instead of each starting a full suite's worth. A slot is held for one test,
not for a whole suite, so a scoped run still interleaves with a full suite as that suite's children
finish. `scripts/test_budget.pl` owns the size: capacity is the core count minus a headroom of
`clamp(int(cores / 4), 1, 4)` — 6 on 8 cores, 12 on 16, 28 on 32, with no eight-core cap — and the
reserve is `clamp(int(capacity / 3), 1, capacity - 1)`. `flock` releases a slot when its holder dies,
so a killed runner cannot leak one.

- **The pool is role-aware.** `JAWNOS_TEST_ROLE` (or `--role`) is `land` or `iterate`; the default is
  `iterate`. `JAWNOS_TEST_RESERVE` (default a third of capacity, clamped to `capacity - 1`) is the
  number of top slots only `land` may lock. `iterate` may lock `0..capacity-reserve-1`; `land` may lock
  any. An agent holding every iterate slot therefore still leaves the reserved slots for a landing
  wave, and the lander runs its suite at nice 0 so the gate is not the lowest-priority work on the box.
- **A test can ask for more than one slot.** `# suite: slots N` in its first 40 lines makes the
  child acquire N distinct slots atomically; the request is clamped to the role's allowed slots.
  Use it for a test that spawns a few extra processes but can share the box. A test whose process
  tree the pool cannot account for - the crate build and its four test targets - runs `exclusive`
  instead, after the parallel phase.
- **`# suite: exclusive`** means "the whole pool": the test runs after the parallel phase, one at a
  time, and a `land` run really owns every slot. It is still the last resort for a timing test that
  cannot be made deterministic; most broad source-scan tests use `slots 2` instead.
- **A test child resets the runner's signal handlers.** The runner's INT/TERM handler closes over
  the sibling pids alive when a child was forked; if a test forked a helper and killed it with TERM,
  that inherited handler would broadcast TERM to every sibling. The child installs the harness's
  scratch-cleanup handler instead, which only removes this pid's scratch dirs.
- **The per-test timeout is duration-aware.** With no `--test-timeout`/`JAWNOS_TEST_TIMEOUT`
  override, a test gets `clamp(10 x its last recorded duration, 120, 1800)` seconds, or 600 s when
  the hints do not know it. A 60 s test under load is no longer killed at the same limit as a 1 s
  test, and a real hang still fails fast. A landing run's 600 s `--suite-timeout` is the tighter
  maximum timeframe for the whole suite even when one test's own limit is larger.
- `perl scripts/run_tests.pl --slots N` sets the pool's capacity (also `JAWNOS_TEST_SLOTS`).
- `--no-pool` runs without it; a suite started from inside a test (`JAWNOS_IN_SUITE`) bypasses it
  automatically, so the nested run `t/43` makes cannot deadlock on the outer suite's slots.
- `--nice N` (default 10, `0` disables) runs test children below the house. The lander passes
  `--nice 0`: the gate must beat the agents it is serializing, not lose to them.
- `scripts/tests_for.pl --run` forwards `--jobs`, `--serial`, `--slots`, `--no-pool`, `--nice` and
  `--quiet` to the runner, and defaults to the `--gate` tier (`--no-gate` restores the full claiming
  selection): the iterate run an agent makes before enqueueing selects the same tier the landing
  gate will run, so the box does not pay for the registry flood twice. It runs as `iterate`, so it
  leaves the lander's reserve alone.
- The slots live in `$JAWNOS_TEST_SLOTS_DIR`, else `~/.president/jawnos-test-slots-<uid>`, else
  `$XDG_RUNTIME_DIR/jawnos-test-slots-<uid>`, else the system temp dir. They are empty files; deleting
  the directory is harmless.

### Engine test selection (`scripts/engine_tests.pl`)

The Rust engine's cargo tests get the same staged/affected-only treatment as the Perl suite: a
change outside `engine/` selects no cargo test at all, and a change inside it selects only the
package and the narrowest test unit it touches, instead of every `t/21xx` pin rebuilding and running
the whole crate.

- `perl scripts/engine_tests.pl --staged --run` (also `--range A..B`, `--files a b`, `--all`,
  `--dry-run`, `--json`) maps the change to units: `crates/<pkg>/tests/<t>.rs` runs
  `-p <pkg> --test <t>`; `crates/<pkg>/src/<mod>.rs` (or `engine/src/<mod>.rs` for the audio engine)
  runs `-p <pkg> --lib <mod::path>`; a manifest, library root, binary, example, helper or deleted
  file runs the whole crate. Six or more units in one crate collapse into one whole-crate run.
- Packages are read from `engine/Cargo.toml` and the workspace members, and reverse path
dependencies are followed *narrowed*: a manifest change runs the dependent whole, while a `src`
module change runs only the dependent's files that name one of that module's public symbols through
the dependency's path (`jawn_ui::text_size`, `use jawn_ui::{...}`) or through a crate-root
re-export table (`pub use jawn_web_dom::{dom, canvas}` aliases `crate::dom`/`crate::canvas`, its item
re-exports like `pub use dom::{Dom, NodeId}`, and a facade's `pub use jawn_web_host::*` so
`jawn_web::Dom` resolves back to `jawn_web_dom::dom`). The re-export table itself is not counted as
a dependent use, and binary/main files are not test units. A `jawn-ui` text-metrics change runs
`jawn-web-dom`'s `canvas`/`layout`/`layout_api`/`style` and `jawn-web-text`'s `text`; a
`jawn-web-dom` canvas change runs the dom module, `jawn-web-host`'s `page`, `jawn-web-shims`'s
`webgl` and the `jawn-web` tests that name canvas - not `jawn-web-host` whole; a `jawn-web-net`
`content_encoding` change drags no dependent in. A module with no public items (`layout_api`) drags
nothing in, and symbols that half the dependent's files name fall back to the dependent whole
unless the crate has two files, where the naming module wins. The audio engine is `jawn-audio`
(`engine/src`, `engine/tests`) with `jawn-synth` and `jawn-drums`; the video engine is
`jawn-video`.
- `--run` reuses one shared `CARGO_TARGET_DIR` (`$JAWNOS_CARGO_TARGET_CACHE`, else
  `$XDG_CACHE_HOME/jawnos-cargo/engine`), caps `CARGO_BUILD_JOBS` (default 4, `--cargo-jobs`) and
  runs at nice 10 (`--nice 0` disables), so parallel engine agents do not each build a cold crate.
- No Rust toolchain is a skip, not a failure, exactly like `scripts/build_engine.pl` and
  `scripts/build_video.pl`. `--strict` exits 2 for an unmapped path instead of ignoring it.

### Gate lease

A landing wave writes `gate.lease` in the same slot directory before its suite and clears it after
(including when the suite dies). An `iterate` suite outside `JAWNOS_IN_SUITE` reads it and starts no
new child beyond `capacity - jobs` while it is live: children already running finish, only new starts
yield, so the gate begins on a box it controls. A lease older than `JAWNOS_GATE_LEASE_MAX` (default
3600 s) or whose pid is dead is ignored, so a killed coordinator cannot wedge iterate work forever.
The lease belongs to the process that wrote it: `gate_write` keeps an existing live
lease instead of taking it over, and `gate_clear` only removes the caller's own lease
(or a stale one), so a second land process (a promotion beside a landing, or an
agent clearance) cannot delete a running wave's lease and let iterate suites refill
the slots the wave is waiting for.
The land suite's `# suite: exclusive` phase needs the whole pool, so before it starts the
runner raises the lease to `capacity` with `TestBudget::gate_claim_all()` (job 632): tied
to the lander's pid when the live lease is an ancestor's, so the lander still clears it;
with no lease the runner writes its own and clears it after the phase. With `jobs = capacity`
an iterate runner's allowed share drops to zero, so it starts no new children, the running
ones drain, and the exclusive test gets every slot instead of timing out the suite.
The slot directory prefers `~/.president` over `XDG_RUNTIME_DIR` so the systemd lander's lease and the
agents' pool always meet in one place.

This is the machine-wide answer to the contention measured in `t/README.md` - the flakes tracked job
count, not load - so the individual races are still fixed where they race. The pool bounds the
damage when several agents are running at once.

## Hot files

These are edited by nearly every task, so a landing that touches one should be small and land first —
rebase immediately before running the gate:

- `lib/JawnOS/Manager/Index.pm`, `lib/JawnOS/Manager/Declarations.pm`
- `lib/JawnOS/Domain/Loader.pm`, `lib/JawnOS/Routes/`
- `perl/language.pl`, `perl/help/topics_*`
- shared `.ep` partials, the `t/54` / `t/58` / `t/91` / `t/11` / `t/99` pins, and test files under `t/`

Test files (`t/`) are shared like hot files: an overlap on only a test path is reported as
`shares hot path` and allowed, unless the claim is `--exclusive`.

Doc and prose paths (`docs/`, `*.md`, `AGENTS.md`, `.agents/`, `LICENSE`) are shared without
being listed here: an overlap on only prose is reported as `shares doc path` and allowed.

## In a worktree

- `git worktree add .worktrees/<task> -b agent/<task> origin/working` **before your first edit**, then
  claim the task (`jawnos_claim` / `agent_claim.pl claim`), and work only there. The primary
  checkout is read-only for agents: a source write left in it makes
  `agent_land.pl` refuse every landing, not just yours. Generated artifacts that scripts stage in
  place — `releases/`, firmware `build/`, `.shots/` — are gitignored and are not source writes.
- An audit that pins a count moves when the tree does: `t/97` pins the Configure route count, and
  a route landing increments it. A branch made before that landing can show the old count as a
  red while `origin/working` is green; rebase on `origin/working` before running the audit. The
  queue rebases before its gate, so its verdict is the truthful one.
- A worktree is a **checkout, not a clone**: it shares the one object store (`.git` stays one copy)
  and adds a full checkout of the tracked files — about 170 MB here, with the firmware fonts and
  images. History is never duplicated.
- **An old worktree is told what landed.** A write through `agent_write.pl`, `jawnos_write`,
  `jawnos_patch` or `jawnos_cat` compares the worktree with `origin/working` (falling back to `origin/main`,
  `origin/testing`, `working`, `main`, `testing`). When the branch tip's subject is already on the
  trunk (a landing preserves the subject past its rebase and `v<version> - ` prefix), it prints
  `warning: worktree [branch] is already landed on origin/working`; when the written file changed
  on the trunk since the worktree base, it lists those commits (`<sha> <subject>`, capped at five)
  with the base and `git diff HEAD..origin/working -- <file>`. A warning is advisory; `git fetch
  origin` then `git rebase origin/working` brings the worktree current, and `worktree_gc.pl` sweeps
  a landed one. `perl scripts/worktree_delta.pl [PATH ...] [--worktree DIR] [--diff] [--json]` is
  the same trunk delta on its own, without editing: it reports the worktree, branch, HEAD, base and
  trunk, whether the tip is already landed, the commits that changed each path (or every changed
  file and trunk commit when no path is given), and with `--diff` the unified diff. `--no-warn` on
  `agent_write.pl` / `no_warn` on `jawnos_write`, `jawnos_patch` and `jawnos_cat` skips both warning kinds.
- **A landed worktree is deleted by the lander.** Removal is the default: the branch's work is on the
  trunk and on origin, and nothing else ever deletes the directory. `--keep` spares it and prints
  the command that would drop it. **An open `.shots/AGENT-CHECKPOINT.md` spares it too** — that file
  is the repo's own "this task is not over" marker, and a thread can land a first piece and go on
  from the same worktree, so the lander keeps the worktree and its `.shots/` (shots, probes, notes)
  while it is open; delete it when the task is done, or pass `--remove` to force the removal.
  Everything else in `.shots/` is scratch by design — a probe you want after the landing belongs in
  `scripts/tools/`. Nothing archives it either: a screenshot of the pre-landing code is stale the
  moment the trunk moves, so a thread that carries on retakes what it needs, and the primary's
  `.shots/` stays a place agents curate rather than a dump of every finished task's scratch.
  (The lander removes it from the primary checkout, so it works even while your shell sits inside.)
  A **refused** landing keeps the worktree too: removal happens only after the push and the restart,
  so the files and the checkpoint are still there to look at and fix.
  `scripts/worktree_gc.pl` is the sweep for worktrees whose agent died: report-only by default,
  `--apply` to act, and it removes a worktree only when its branch is an ancestor of `origin/working`,
  its tree is clean, and no process has its cwd in it. `--older-than H` asks for a buffer; a manual
  run with no buffer takes a landed one at the first sweep that sees it. It is the
  `worktree_gc` utility job (daily pool, on by default, with a one-hour idle buffer), so a machine
  sweeps itself; run it by hand with `perl scripts/worktree_gc.pl --apply --older-than 1`. It
  reports anything unfinished as `wip` and keeps it:
  an unmerged branch or detached commit, a dirty tree, a stash made on this branch (refs/stash is
  shared, so the reflog subject's branch decides whose stash it is), an open
  `.shots/AGENT-CHECKPOINT.md`, or a process standing in the worktree. A warden worktree left mid-rebase
  by a conflict is reclaimed once its commit is on the trunk: the unmerged conflict entries are
  residue, not work. The land coordinator **stamps a landed worktree**: when a ticket's work reaches
  the trunk it writes `.shots/LANDED.json` (gitignored, so the tree stays clean) naming the version,
  the branch head it landed, the landed tip on the trunk, the trunk and the moment. The sweep reads
  that stamp as proof the task is finished, even when the rebased commit's subject no longer matches,
  and counts the landing moment as the newest fact about the worktree's age. A stamp for an older
  branch head does not hide a newer commit: the branch is ahead of what landed and stays `wip`. That is what makes it safe to
  run while someone is mid-task. It also deletes `origin/agent/*` backup branches whose work is on the
  trunk, plus the matching local `publish/*` ref and the `origin/publish/*` downloads-publish refs (`--remote-only` for just the origin side), which is what keeps GitHub's branch list clean. Its own ref-deletion pushes run `git push --no-verify origin --delete <branch>` in those namespaces (also when removing a landed worktree's branch): deleting a ref ships no code, and the pre-push hook's full suite would stall the sweep per branch. A worktree
  whose directory is gone is reclaimed with `git worktree prune` (the sweep does that too).
- **Leaked helpers are reaped hourly.** A runner or launcher that dies without cleaning up leaves
  its child reparented to init: a fake-cargo shell at 70% CPU, a fake_model server, a test binary in a
  temp checkout. `scripts/process_ledger.pl` is the ledger — `run_tests_fork.pl` records each test
  child's pid, start time and command line (owner `$$`) and forgets it when the child finishes.
  `scripts/orphan_reaper.pl` reaps (a) a recorded child whose owner pid is gone, after checking the
  pid's start time and command line still match, or (b) an orphan (`ppid 1`) matching a known leak
  shape (fake-cargo, fake_model, `http.server` in `/tmp`, an MCP server or scratch whose cwd is a
  deleted temp directory), never younger than `--min-age` (600 s). The house and the machinery that
  survives a dead parent (`jawn`, `Manager.pl`, `Coding.pl`, `land_coordinator.pl`, ssh, systemd, the
  desktop, QtWebEngine) are never signalled, and a process with a live launcher is left alone. It
  is the `orphan_reaper` utility job (hourly, on by default) and safe beside live work; the sweep is
  safe by hand too (`--dry-run`, `--json`), and `--ledger-dir`/`--proc-root` are the hermetic
  overrides for `t/2251-orphan-reaper.t`.
- `config.json` is **not tracked** (it is gitignored) and `database/jawnos.db` is not in git, so a
  worktree starts with neither. You do not copy or build them by hand: `scripts/worktree_seed.pl`
  writes `config.json` from the tracked `config.json.example` and builds `database/jawnos.db` from
  `database/schema.sql`, and `scripts/run_tests.pl` runs it before every suite — so iterating and
  landing both have the files, and a step an agent forgot can no longer read as "the suite failed".
  Run it yourself (`perl scripts/worktree_seed.pl`) when something other than the suite boots the
  app. It writes only inside a linked worktree — never the primary's live config or database —
  replaces nothing already there, and writes nothing tracked, so the checkout cannot go dirty. The
  ports stay fixed (3000/3001/3001). Do not run a server from a worktree, and do not run
  server-binding tests in parallel with another agent.
- `perl/` and `lib/` are reached by cwd-relative `require`, so run commands from the worktree root.
- Land from here only with the owner's expressed permission, with
  `perl ~/jawnos/scripts/agent_land.pl --owner-permission`, the **primary checkout's** copy (agents
  otherwise queue with `land_enqueue.pl`): a
  worktree's own copy can be behind. The gate refuses while the primary checkout has tracked changes,
  so keep that checkout clean. A successful landing deletes this worktree; `--keep` leaves it
  standing (a refused landing always keeps it).
- Enable the shared hooks once per clone: `git config core.hooksPath .githooks`. The pre-commit
  hook refuses a commit in the primary checkout — even when no linked worktree exists — and refuses
  a commit in a worktree while the primary has uncommitted tracked changes — listing the files, so
  the write is caught where it can still be moved instead of at somebody else's landing. Untracked
  files are not that write. It moves no files by itself; the deliberate escapes are
  `JAWNOS_ALLOW_PRIMARY_COMMIT=1` (a lone checkout, on purpose) and `JAWNOS_ALLOW_DIRTY_PRIMARY=1`.
- `.worktrees/` is gitignored, so a worktree never shows in the primary checkout's `git status`.
