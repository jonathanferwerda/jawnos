# Roadmap slices, prompts and coding threads

**Status:** complete — all six phases landed 2026-12-24 (job slice fields, the
IDE Roadmap detail modal, the deterministic doc slicer, model decomposition
with preview/accept, the prompt builder / coding thread start and dependency /
path-overlap scheduling).
**Single home:** the IDE Claims → Progress report, the slice detail modal, its slice records and the path
from a slice to a coding thread.

## The goal

From the IDE's Claims → Progress report, click a roadmap item, read it, break it
into slices, break a slice into further slices, turn a slice into a reviewable
prompt and start a coding-agent thread for it. The job board already carries
roadmap items seeded from `docs/roadmap.md` by `scripts/roadmap_jobs_seed.pl`
and the Coding agent already has a `job` tool for the same board. This design
keeps one store and one writer rather than adding a second planning system.

## Shape

A **slice is a child job** (`parent_id`), optionally labelled `slice`. The job
script remains the only writer of `<git-common-dir>/agent-claims/jobs/`; routes
and the domain call it with `--json`, as the vote and delete actions already do
(`lib/JawnOS/Domain/Intelligence.pm`, `intelligence_claim_job_vote` /
`intelligence_claim_job_delete`).

The IDE Claims → Progress report shows one card per project (a root job with
children, or a root labelled `roadmap`), rolls its slice tree up into done, in
progress and open counts with a bar, and nests sub-slices inside expandable
rows. Every project and slice has a menu button (or right-click) for Send to
Agent, Prompt to Agent and Assign to team, and opens its detail modal. The
Claims pill keeps live agent claims and the Teams pill keeps the peasantry
commons; the former Roadmap, Graph and Audit pills were condensed into
Progress. A saved legacy pill choice lands on Progress.

### Slice fields (optional, backward-compatible)

| Field | Meaning |
| --- | --- |
| `acceptance` | "Done when" text |
| `verify` | array of commands or checks |
| `source_ref` | document section, e.g. `docs/compositor-backed-engine.md#slice-4` |
| `order` | sibling sort order (lower first) |
| `depends_on` | array of job ids that must finish first |
| `generated_by` | `doc-import` or the model/decomposer name |
| `source_hash` | digest used for idempotent re-slicing |
| `prompt` | the built prompt, editable and cached |
| `thread`, `host`, `thread_started_at` | linked coding conversation |
| `estimate_s` | planned effort in seconds (`--estimate 2d`, `1w2d`, `5-7d` on post/update) |
| `actual_s` | claimed-to-completed seconds, recorded on complete |

Estimates calibrate themselves: `eta` reports the median actual/estimate ratio over
done jobs that have both (overall and per label), each estimated job's suggested ETA
(estimate × its best-covered cohort's factor), and a roadmap's remaining ETA summed
over its open leaf slices. The doc slicer forwards a slice section's `Estimate:` line
as the child's `--estimate`.

Old job files keep reading; the board view carries the fields (bounded) and the
detail route carries full bodies, prompts and the nested tree.

### Job script commands

`scripts/agent_jobs.pl` gained:

- `post` accepts the slice fields; `--depends-on` validates that each job
  exists and the new job cannot depend on itself.
- `update --id N` changes title/body, `--task` (renames the slug; empty is refused and a duplicate slug is refused), `--paths` and the slice fields; an empty `--verify` or
  `--depends-on` clears that list.
- `children --id N` and `tree --id N [--depth D]` read direct children and the
  nested tree (with ancestors) for the modal.
- `link --id N --thread NAME [--host H]` records the coding thread link.
- `list --parent ID` / `--roots` filter the board read.
- `complete` now walks auto-close children recursively (with a cycle guard), so
  completing a root can close a flagged slice tree.
- `eta [--id N]` reads the calibration and suggested ETAs; `list --json` and `tree --json`
  carry them per job (`eta_suggested_s`, `eta_remaining_s`, `actual_s`).
- `repair-encoding` rewrites job files stored with mojibake text; reads repair in memory.
- The MCP `jawnos_jobs` tool and the Coding `job` verb expose the read commands
  (`list` with `parent`/`roots`, `tree` with optional `depth`, `children`,
  `ready` and `gate`) alongside `similar` and `overlaps`; the CLI stays the
  fallback.

Job ids remain eight-digit strings; thread names are limited to letters, digits,
`_` and `-`.

`post` refuses a duplicate job when another job has the same parent and
normalized title, or when an explicit `--task` already exists under the same
parent; pass `--allow-duplicate` to post anyway.

## The Roadmap detail modal (Phase 2)

- Clicking a Roadmap card asks `GET /manager/intelligence/claims/job?id=N`
  (`action_92015`, `lib/JawnOS/Controller/manager_intelligence.pm`), which calls
  `intelligence_claim_job` (`lib/JawnOS/Domain/Intelligence.pm`) and renders
  `templates/apps/intelligence/claim_job.html.ep` plus the self-recursive
  `claim_job_node.html.ep`.
- The modal lives beside `#ide_claims` in `templates/ide.html.ep`, not inside
  the 3-second board poll target (`public/js/manager/ide_agent.js`,
  `ideClaimsRefresh`), so a board swap never wipes an open job or its slice tree.
  While open, `ideClaimDetailOpen` portals the overlay to `<body>` (carrying
  `--ide-accent`), so a zoomed or clipped window contents cannot scale or crop
  the card past the screen.
- Switching pills paints a loading pane with a spinner at once
  (`ideModeLoadingPaint` in `public/js/manager/ide_agent.js`, styled in
  `templates/ide.html.ep`) while the window redraws. On a machine without the
  checkout the Claims first paint uses the last relayed board (`prefer_cache`
  in `intelligence_claim_board`), so the pane appears at once and the poll
  brings the live board a moment later.
- The IDE stamps its current pill as `data-workspace-section` (synced on every mode
  switch and subpill change), so the claim board relay (`intelligence_claim_board_targets`) reaches a
  machine with the IDE Claims pane open as well as Intelligence → Agents; the claims Land subpill
  stamps `land` so the landing queue authority pushes to it the same way. Coverage: the target
  scan in `t/464-intelligence-app.t` and the template wiring in
  `t/1194-ide-agent-mode.t`.
- A node shows its ancestors and full body, with the **Slices column** rendering the slices banded by phase — In progress, Not started, Done — in slice order with their order badge, status chip and ETA, and the **Details column** listing the brief, Done when, Verify, Paths, order, dependencies, source, estimate/actual, thread and who claimed or completed it. Any child or ancestor opens its own detail; Close clears the modal. The card is a fixed-height overlay (only the body scrolls, with the action bar pinned to the foot), the same fit the Messaging overlay gets, so the modal never runs past the screen; the body's own children keep their natural height so the whole slice tree scrolls inside the card, and on a narrow window it stacks. Above the phase bands a filter row switches the slices between All, In progress (claimed, planning, building, testing), Open and Done, keeping a parent visible when a matching sub-slice is shown. The modal stays people-first: the slice tree is beside the facts, not buried behind an expander.
- The modal layout: two columns (Slices | Details) inside `claim_job.html.ep`, phase bands and order badges in `claim_job_node.html.ep`, and bounded-card/sticky-action styles in `templates/ide.html.ep`; coverage in `t/2144-roadmap-slices.t` and `t/464-intelligence-app.t`.
- The board payload stays bounded: `intelligence_claim_board` returns at most
  800 characters of body and no prompt text; the detail route is the only place
  that returns full text and a depth-bounded tree.
- The modal is people-first: the lead is the first ~220 characters of the
  body, shown in the Details column above the fact list, with the rest of the
  description behind a native `<details>` expander. Action buttons and their
  proposal/ready/thread panels stay in the main flow (a pinned action bar), so
  the modal JS handlers are unchanged. Templates `claim_job.html.ep` /
  `claim_job_node.html.ep`; coverage in `t/2144-roadmap-slices.t`.
- A failed read shows the reason, not one generic line: the modal AJAX error
  handler (`ideClaimDetailOpen` in `public/js/manager/ide_agent.js`) displays
  `responseJSON.error`, the domain or `agent_jobs.pl` message, and appends the
  HTTP status when the body is not JSON. A manager started before a new GET
  route lands still serves the old router and returns 404 for the new path until
  it restarts; the status suffix makes that stale-process state obvious instead
  of looking like a missing job. Regression assertions:
  `t/1194-ide-agent-mode.t`.

## The Progress report panel

Claims → Progress is the single project report that replaced the Roadmap,
Graph and Audit pills (`templates/apps/intelligence/claim_board.html.ep`,
`claim_progress_node.html.ep`, styles in `templates/ide.html.ep`). It draws
from the same board payload the other pills use, so no new route or domain
read is added and the 3-second poll swap keeps it current.

- A **project** is a root job (its `parent_id` is empty or names no job in the
  board payload) that has children or carries the `roadmap` label; a root job
  with no children is listed under the collapsed **other jobs** section.
- Each project card shows a done / total count and percentage for its whole
  subtree, a progress bar, and done, in progress and open counts. The domain
  rolls each job's full subtree up before trimming the done tail from the live
  payload (the newest 40 done jobs stay on the board), so the card and the
  overall summary count every slice, not only the kept done tail; the rollup is
  carried as each job's `progress` and the overall `job_progress`. A project
  whose subtree is all done reads Complete and sorts after the active ones;
  progress never depends on the root job's own status, so a roadmap root that
  stays open still shows completion.
- Its direct slices render beneath it, ordered by `order` then id. A slice with
  children shows its own done / total and bar and keeps its sub-slices in an
  expandable `<details>` list; depth is bounded at 6 with a seen-set cycle
  guard.
- Each project card is compact: a `Root` badge marks it as a root job, its
  done/total bar and counts, its percentage, its job id, a last-worked-on time
  and its ⋯ menu, votes and trash can sit on one line, the bar beside the done,
  in progress and open counts on the next, and no slice tree is rendered
  inline — the slices live in the detail modal. On a narrow screen (620px and
  under) the card header wraps to two lines: the badge, job id, status, priority
  and title above the last-worked-on time, done/total, percentage and action
  buttons, so the card stays inside the pane. The card is sorted most
  recently worked on first by default (the `data-updated` time the browser
  sorts by, with `data-sort-id` as the final tie-break), with Priority, Job #
  and Newest/Oldest as alternatives.
- Clicking the row or any slice opens the job in the **detail modal**
  (`ideClaimDetailOpen`) — full-screen, centered, over the polled board, the
  same modal design the Teams and Messaging overlays use, with a backdrop
  click or Escape to close. The nearest card answers, so a nested slice opens
  itself. The modal is outside the polled board, so a poll never replaces it.
- The visible `⋯` menu button on a project card or slice opens the same job
  menu the right-click (long-press) context menu shows: **Send to Agent**,
  **Prompt to Agent** (or **View Agent** once a slice has a thread) and
  **Assign to team** with the team submenu. Thumbs up/down and the delete
  button stay on each row; the delete button asks once, then removes the job
  with its slices (each tombstoned under `jobs/.tombstones/`) and drops them
  from the report at once. It posts `/manager/ide/claims/delete`
  (`action_30893`, `lib/JawnOS/Controller/manager_misc9.pm`), which runs
  `agent_jobs.pl delete` and returns every `removed` id so the pane drops the
  project and its slice rows before the next poll.
- Each project card has its own progress bar and done / total count, and a
  last-worked-on time. The done projects (all slices done) are hidden by
  default — the Status row narrows to **Not done** (the default, in progress
  or not started together), In progress, Not started, Done or All — so the
  list stays focused on work still open. A project never moves place because of a
  vote, priority label or date change: the default order is the most recent
  `updated_at`, and only the explicit sort chips or the browser re-sort it.
- The Report button at the right of the pill row opens a report overlay (Type
  Bug or Feature, Title, Details, Priority and an optional Team) outside the
  polled board, like the detail modal. It posts
  `/manager/intelligence/claims/report` (action `92041`,
  `intelligence_claim_job_report`), which adds an ordinary job through
  `scripts/agent_jobs.pl post` labelled `bug` or `feature` plus
  `priority-<key>` (`critical`, `high`, `normal` or `low`) and, when a team is
  chosen, adds it to that team's job queue through the same Assign to team path.
  A duplicate title or unknown team is refused before posting; a refused queue
  leaves the posted job and returns `team_error`. On success the pane switches
  to Progress, refreshes and opens the new job's detail modal.
- The search box matches every part of a project or slice (its `data-search`
  includes the whole subtree for a project), Status narrows to Not done (the
  default — in progress or not started), In progress, Not started, Done or
  All, the Priority filter narrows by priority (`data-priority-level`: Critical,
  High, Normal or Low; a project shows when it or any slice matches), and Sort
  orders the project cards by Recent (the default, most recently worked on),
  Job #, Priority (an explicit priority first, then thumbs up, undecided or
  down), or by date, Newest or Oldest. A filter keeps the ancestor path of any
  matching slice. A done project shows only when the explicit Done or All chips
  are active.
- The overall summary at the top totals every job in the workboard (`job_progress`,
  computed before the done tail is trimmed; done / total, percentage, root jobs,
  in progress, open).
## Similar-job search (duplicate guard)

`scripts/agent_jobs.pl similar --title/--body/--paths/--label/--task [--all]
[--exclude ID] [--limit N] [--json]` ranks existing jobs against a probe by
shared paths, title words, task slug and labels, and each hit names why. `post`
runs the same check on its own probe and prints a `similar jobs already on the
board` warning (JSON carries it under `similar`); `--no-similar` skips it. The same check runs on the MCP `jawnos_jobs` `similar` action and the Coding `job` verb.

## Slice guard before writing

`scripts/agent_jobs.pl guard --job ID | --title/--goal TEXT [--paths a,b] [--task slug]
[--agent ID] [--worktree PATH] [--claim ID] [--force] [--json]` checks a proposed slice against
the board: a matching job that is `done` or is active for another agent/worktree/claim refuses
(exit 1, names the job and holder; `--force` overrides), a matching open or own job returns
`use`, and no match returns `post`.

`agent_claim.pl claim` runs that guard before writing a claim when the checkout has
`scripts/agent_jobs.pl`: it links an existing open/own slice, creates a slice job when none
matches (`generated_by: claim`, label `job`), refuses a duplicate active/done slice, and takes
the linked slice for the claim. `--job N` links an explicit slice; `--no-job` skips the guard.
`agent_claim.pl write-guard` is what `agent_write.pl`, `jawnos_write` and `jawnos_patch` run
before changing a file: the writing worktree must hold an active claim linked to a slice that
is not done and not held by another agent (`.shots/` and gitignored files are exempt). `guard`,
`take` and the claim-time matcher narrow a sibling job with a live holder claim to the holder
claim paths the job itself declares (an unrelated linked claim falls back to the job's board
paths), not the board's broad path globs; a refusal whose blocker is a holder job broader than
its live holder claim appends the narrow hint naming `perl scripts/agent_jobs.pl update --id N
--narrow-to-claim`, which narrows the job's paths to the live holder claim paths scoped within
it (refused without a live holder claim or a narrower scope, and mutually exclusive with
`--paths`). `take`
refuses another agent's active job unless `--force` is passed, and refuses a job whose code paths
another live claim or another agent's in-progress job already covers (`kind: covered`; hot, prose and test
paths ignored, a stale claim with a gone worktree or expired pulse lease does not block, a shared
co-edit claim does not cover when the taker's own claim is `--shared`, and a job whose recorded
holder claim is gone or stale no longer covers) so the agent
learns before working instead of after; `--force` names the displaced holders and messages each
displaced claim. A stale claim's unfinished linked job returns to open unless it has landed
(status done), both when the job board reconciles and when `agent_claim.pl prune` removes the stale
claim. Coverage: `t/2202-slice-claim-guard.t`.

## Overlap report

`scripts/agent_jobs.pl overlaps --file FILE` (or the MCP `overlaps` action and the Coding
`job` verb) lists every pair of jobs that collide: shared code paths, a direct `depends_on`
edge, or the same explicit task slug. Doc-only matches need `--docs`; ancestor/descendant
pairs are skipped. Coverage: `t/2120-agent-jobs-board.t`, `t/2121-mcp-jobs.t`,
`t/1197-coding-tools.t`.
Claims and Progress each carry a search box, a Status button row and a Sort row
(`Priority`, `Newest`, `Oldest`). Progress also carries a Priority filter row
(All, Critical, High, Normal, Low). Every card row emits `data-search`,
`data-status-group`, `data-priority-level`, `data-date` and `data-priority`, so
one comparator and one matcher in `ide_agent.js` (`idePanelMatch`,
`idePanelSortCmp`, `idePanelApplyClaims`, `idePanelApplyProgress`) serve both.
Filter state lives in `idePanelFilter`, survives the poll swap, and Progress
keeps the ancestor path of a matching slice visible.

## The rest of the system

### Phase 3 — Doc slicer (landed)

`scripts/roadmap_slices.pl --job JOB_ID [--root DIR] [--doc FILE] [--agent ID]
[--no-update] [--dry-run] [--json]` reads the roadmap job from
`scripts/agent_jobs.pl`, takes the source doc from its `Source: docs/...` body
line (or `--doc`), and parses `### Slice N — title` sections:

- each section becomes a child job under the roadmap job, labelled `slice`,
  with `task` `<parent-task>-slice-N`, `order` N, `source_ref`
  `docs/...#slice-N`, `generated_by` `doc-slicer` and `source_hash` from the
  section text;
- bullets marked **landed**/**started**/**staged** are summarised as landed;
  the remaining bullets and the `Exit:` line become the open-work body and
  `acceptance`;
- re-running is idempotent: a child with the same task or `source_ref` is
  skipped, and an unclaimed open child is updated only when its source hash
  changed; a claimed, in-progress or done child is never replaced;
- `--dry-run` prints the plan and writes nothing.

The compositor roadmap (`docs/compositor-backed-engine.md` §4) is the first real
tree: Slice 0–6 become children of job `00000005`. Because the doc mixes landed
evidence with future plans, the slicer produces the skeleton and hands the open
slices to Phase 4.

### Phase 4 — Model decomposition (landed)

A bounded `ai_chat_role('coding_assistant', ...)` call reads the parent job, its
ancestor chain, its existing children (so they are not repeated) and the source
document section. It returns strict JSON slices (`key`, `title`, `goal`,
`paths`, `acceptance`, `verify`, `depends_on`), bounded to 6 by default (10 max).
`intelligence_claim_job_decompose` returns a preview only; nothing is written.

The IDE's Roadmap detail modal has **Break into slices**: it calls
`POST /manager/intelligence/claims/decompose` (action `92016`), renders
`templates/apps/intelligence/claim_job_proposal.html.ep` with every proposed
slice ticked, and **Add selected slices** posts only the ticked slices through
`POST /manager/intelligence/claims/decompose/accept` (action `92017`).
`intelligence_claim_slices_post` re-validates, skips existing children by task
slug or title, resolves `depends_on` keys in topological order and writes only
through `scripts/agent_jobs.pl` (with `generated_by` `model-decompose`). Unsafe
paths are refused; unknown dependencies are dropped; model text is never
executed. "Break further" is the same button on any child node.

### Phase 5 — Prompt builder and thread start (landed)

- `intelligence_claim_prompt` builds a deterministic prompt from the slice: job
  id and title, roadmap path, goal/body, acceptance, paths, verify commands and
  source reference, plus the repo rules (worktree, tests in the same commit,
  docs gate, queue the landing not a hand push, compact changed hunks) and the
  job-board take/complete loop. `POST /manager/intelligence/claims/prompt`
  (action `92018`) returns it for review; no model is involved and nothing is
  written.
- The IDE detail modal has **Make prompt**, which shows the editable textarea,
  and **Start thread**. `POST /manager/intelligence/claims/thread` (action
  `92019`) calls `intelligence_claim_thread_start`: it validates the job, reuses
  the existing heal path (`agent_host_resolve`, source-conversation config copy,
  `agent_host_forward` or `coding_run_enqueue`, registry note) under the
  conversation name `slice-<jobid>`, links the job (`thread`, `host`), stores the
  edited prompt and moves the job to `planning`, owned by the slice thread's coding agent id
  (`coding-agent/<privacy scope>`), so the thread's own `claim` and `job take` accept it. It broadcasts
  `agent_claims changed` and returns the conversation and host; the IDE opens
  Agent mode on that conversation. One live thread per slice: an existing job
  thread returns without queueing another run, and **View Agent** jumps to it.
  The Coding agent takes and completes the job with its own `job` tool.
- The Roadmap card, Graph card/slice, Audit row and modal slice also carry a
  right-click (and long-press) menu with **Send to Agent** and **Prompt to
  Agent**; the same two buttons sit in the modal action row. **Send to Agent**
  starts the slice thread immediately through `POST
  /manager/intelligence/claims/thread` (same gate, link and heal path as **Start
  thread**). **Prompt to Agent** builds the prompt with no model call, opens a
  fresh `ide_agent_<ms>` conversation in Agent mode and stages the text in its
  input as a draft, so pressing Enter sends it through the normal coding chat
  path (`POST /manager/coding/heal`). On that send the IDE links the slice to
  the new conversation through `POST /manager/intelligence/claims/link` (action
  `92028`, `intelligence_claim_thread_link`), which records the thread and host,
  stores the prompt and moves the slice to `planning` without queueing another run, owned by the
  conversation's coding agent id (`coding-agent/<privacy scope>`); a thread already linked to an
  older job still marked `prompt-to-agent` claims it with `--thread`. When **Make prompt** is open, both use the
  edited textarea. Once a slice has a thread, **View Agent** replaces **Send to
  Agent** and **Prompt to Agent** in both the modal and the card/slice menu
  (the job rows carry `data-thread` and `data-host`). Both entry points reuse the
  cacheable coding run (stable system prompt, carried window, provider
  `prompt_cache_key`), and the slice prompt stays deterministic for prompt
  caching (`t/2144`).
- The parent line on a Roadmap card and an Audit row names the parent job's
  title from the board payload (the numeric id stays in the span's `title`
  hint, and is the fallback when the parent is not on the board). The
  delegated contextmenu selector (`ide_claim_menu_sel`) must be assigned before
  the `$(document).on('contextmenu', ...)` binding: a later `var` assignment
  would bind the handler to `document` itself and the menu would never open
  (`t/1194`).
- A machine without the claim job files (a laptop whose board is relayed from
  the coding host) relays job-scoped claim actions to the host that owns them:
  `intelligence_claim_remote_host` picks the coding host, the domain posts the
  operation to the peer's `POST /manager/agent/host/claims` (action `41221`;
  route in `lib/JawnOS/Routes/manager_agent_host.pm`, action in
  `lib/JawnOS/Controller/manager_agent_host.pm`), and the peer runs it against
  its own board with `no_relay` and `store_host`
  so a slice thread records that host's signatorial. The prompt, job detail,
  ready slices, thread start, thread link, ready start, the thumb vote and the
  trash delete all travel this way, and a padded job id (0000000001) is
  normalized to the board's 8-digit id before it relays; the IDE's Send to
  Agent, Prompt to Agent, vote and Remove work from the laptop with the dev box
  selected (`t/2214`).
- Teams-board actions travel the same signed relay rail: when the local checkout
  has no claim board, `_claims_team_forward` in
  `lib/JawnOS/Controller/manager_intelligence.pm` posts the action with its form
  fields, operation name (`team_create`, `peasant_register`, `team_assign`,
  `team_return`, `team_move`, `team_leader`, `team_delete`, `team_close`,
  `team_close_check`, `team_assign_job`, `team_assignment`, `teams_list`,
  `team_queue`, `team_play`, `team_stop`, `team_prompt`, `claim_report`,
  `feedback_job`, `feedback_status`) and `no_relay` to the coding host's
  `POST /manager/agent/host/claims`; action `41221` dispatches to the matching
  controller action through `Manager->can`, so Add team, Add worker, drag/move,
  leader, delete/close, assign, Play/Stop, prompt, report and feedback land on
  the machine that owns the board instead of writing a local team the relayed
  board never shows (`t/2253`).

### Phase 6 — Scheduling (landed)

- `scripts/agent_jobs.pl` owns the gate: `gate --id N` reports whether the job's
  `depends_on` are all done and no other active job (claimed/planning/building/
  testing, or with a thread/claimant) shares a path; `ready --parent N` lists
  direct children with `ready` and `blockers` (dependency, path, status).
  Ancestors are skipped so a roadmap container never blocks its own slice.
  Shared bookkeeping paths (roadmap docs, tests and hot name maps — the same rule
  `take` applies) never block the gate, so parallel slices that all list the same
  roadmap doc still start; genuinely shared code paths still block. Before
  starting parallel slices, narrow each job's `--paths` to its disjoint window
  scope (`update --id N --paths ...`), and run one active heavy slice thread with
  peasant workers on child jobs because heavy Coding threads queue behind the
  two-run limit.
- `intelligence_claim_thread_start` checks `gate` before queueing and refuses a
  blocked slice with the reasons; an existing thread still opens without a new
  run. `intelligence_claim_slice_gate`, `intelligence_claim_ready_slices` and
  `intelligence_claim_ready_start` wrap the script for the modal.
  `POST /manager/intelligence/claims/ready` (action `92020`) returns the ready
  child slices with an editable prompt each plus the blocked ones and reasons;
  `POST /manager/intelligence/claims/ready/start` (action `92021`) starts the
  ticked slices after review, re-checking the gate for each one so dependencies
  or path overlaps created by an earlier slice in the same batch still block the
  next. `templates/apps/intelligence/claim_job_ready.html.ep` renders the list;
  the detail modal's **Start ready slices** opens it and **Start selected
  threads** posts the chosen set. Completion in a run still marks the slice done,
  and the parent's slice count reflects the tree.
- A slice thread can join an agent team: `intelligence_claim_thread_start` takes
  `team => <id>` (passed by `POST /manager/intelligence/claims/thread` and
  `/ready/start` as the `team` form field), adds the thread's Coding worker
  (`coding-agent/<scope>`, the same identity its tool shells carry) to the team
  roster as a worker with its thread and host, and posts the high join note to
  the leader so the leader can assign through `team:<id>/<agent>`; an existing
  thread is linked without a second note. The Coding `team` verb `do:"start"`
  with `id` (team) and `job` (slice) calls the same path. Details in
  `docs/agent-teams.md`.

## First example

`00000005` (`Roadmap: compositor-backed-engine (active)`) is the first roadmap
used in IDE → Claims → Progress, sliced by `scripts/roadmap_slices.pl` into its
Slice 0–6 children (Slice 4 covers `jawn-web`, Slice 1 the `jawn-ui` spine).
The roadmap-slices work itself is also a slice tree under job `00000014`
(`Roadmap: roadmap-slices (active)`): all six phases landed, with a nested level
under Phase 3 and Phase 4.

## Verification

- Job script fields, tree/children/gate/ready, update/link and recursive
  auto-close: `t/2120-agent-jobs-board.t`.
- Board view fields, detail routes, ready panel, templates and modal wiring:
  `t/464-intelligence-app.t`, `t/1194-ide-agent-mode.t`.
- Doc slicer, detail reader, model decomposition/preview/accept, prompt builder,
  thread start and ready-slice gating: `t/2144-roadmap-slices.t` (temp-repo
  fixture covering parsing, Exit acceptance, idempotence, claimed protection,
  dry-run, strict JSON validation, the model seam, idempotent accept posting,
  prompt text, local/remote thread start and blocked/ready batch starts).
- Help topic: `perl/help/topics_apps.pl` (topic `ide`), `t/11-help.t`.
