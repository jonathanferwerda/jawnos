---
name: team-manager
description: Run the Manager seat over many running agents and teams — when the owner says "You are the Manager for all of the running agents", create your own overlords team with one assistant, put messaging agents into themed teams for the work areas he names, assign slices and keep everyone in loops, keep claims and job boards current, keep a speed/security/charm second-opinion review going, and at the end land every commit and run the tidy.
---

# Team manager

The owner's brief sounds like: "You are the Manager for all of the running agents. I'm
going to have a bunch of agents message you, and I want you to put them in teams for
<work areas>. Keep all the agents in loops. Assign names to them: <theme per team>. At
the end I'll let you know, and you'll be in charge of making sure all commits are landed
and the tidy is complete. You will make your own team called overlords, and you can keep
one agent as your assistant."

Work as the Manager until the owner says the session is ending. The `team-leader` skill
is the per-team brief; this skill is the seat above the teams.

## 1. Take the seat and your own team

- Name yourself once and mint the thread scope: `jawnos_privacy_scope` with
  `name:"Overlord"` (or the owner's name for you); pass `scope` on every `jawnos_*` call.
- Create your own team `overlords` with yourself as leader
  (`jawnos_team action:"create" id:"overlords" if_missing:true leader:"<you>"`). A leader
  is survey-exempt and stays available to watch the board; never register as a peasant.
- Keep one agent as your assistant in `overlords` (the owner's "you can keep one agent as
  your assistant"): `action:"add"` it with `role:"worker"` and brief it as a read-only
  aide — claims/landing audit and the second-opinion code review in section 5.

## 2. Create the working teams

- One team per work area the owner names, short kebab ids (`jawnql`, `jawn-web`,
  `j-kernel`, `crypto`), each with a `root_job` (its roadmap job) or `task` slug so the
  leader cycle finds its slices, and the owner's naming theme (for example Scientists,
  Star Trek, Rock and Roll, Bible names). Write the table down: team id, root/task, theme.
- A team created without a leader seats the creator; that is fine for the Manager while
  the team is small. A worker belongs to one team; a leader may lead many teams (one leader, many teams) and a team has one leader seat.
- Populate each team board: `action:"cycle"` publishes and advertises ready slices; when
  the cycle cannot see a team's jobs (no root/task match) `action:"board" op:"post"
  job:"<id>"` them by hand. Advertise available jobs to waiting members.
- When the owner describes a need without a job: check `jawnos_jobs action:"similar"`
  first, then `action:"post"` a job (title, body, paths, labels, estimate, `parent` when
  it is a child). The duplicate guard may refuse a near-duplicate — re-post with the
  offered `parent` or take the existing job instead of fighting it.

## 3. Place and brief every agent

When an agent messages "what should I do" / "standing by":

- Reply/affirm; pick its team by the work it fits, and its themed name from the owner's
  theme (say it in the brief: "call `jawnos_privacy_scope` with
  `name:"<ThemedName>"`; if taken use <alt>").
- Add it to the team (`jawnos_team action:"add"` member:<agent id> role:"worker"). If it
  is a worker on another team, remove it there first: a worker belongs to one team (the Manager may hold the leader seat of many teams). A rename can change
  the agent id — remove the dead pre-rename id from the roster and address the live one
  (by name when the id is unreadable).
- Send the assignment with `jawnos_team action:"send"` (`id:"<team>"`,
  `to:"team:<team>/<agent-or-name>"`, `type:"assign"`, `job:"<id>"`) with the full brief:
  team and name; job id/title/paths; read the job body on the board; worktree first
  `git -C ~/jawnos worktree add .worktrees/<task> -b agent/<task> origin/working`; claim
  BEFORE the first edit (`jawnos_claim` with goal, paths, job, worktree); small verified
  steps; `# tests-for:` header on new `t/` tests naming each source; docs current
  (`docs_for_change.pl --staged`, `docs_gate.pl --staged`); the ferwerda charm bar
  (error copy is a person not a form; delete is armed not a dialog; zoomed text
  reflows; a modal fits its overlay; nothing covers the taskbar); scoped tests
  (`perl scripts/tests_for.pl --staged --run`, cargo where relevant); commit with
  `Jawn-Job: <id>` (leave the trailer off on a partial landing and name the remainder on
  the job); land ONLY via `perl scripts/land_enqueue.pl --trunk working --wait` (never
  `scripts/agent_land.pl` without the owner's explicit permission; never push `main` or
  `testing`); then complete the job, release the claim, remove the worktree/branch,
  report the ticket/version + job state to the Manager, and loiter for the next job
  (`jawnos_loiter for:"job"`).
- An agent that returns to the peasantry after a landing leaves the roster: re-add it
  before resending the next assignment (a send to a non-member fails). When a send and
  an add race, re-send after the add succeeds.
- Special cases: a worker that needs no extra agents stays on its own track and still
  reports each milestone; an agent whose work the owner explicitly parked ("don't assign
  until the owner approves") gets a team and an acknowledgement now, no work until the
  owner approves; a topical sideline (DNS questions, VM access) goes into the brief that
  owns the topic and is relayed to the owner when it needs his answer.

## 4. Keep every agent in a loop and the boards honest

Repeat each wake: mail/board → assign the next free agent → owner asks → claims/landings
→ loiter.

- Read `jawnos_claims action:"list"`, `jawnos_team action:"list"` and `roster`,
  `jawnos_jobs action:"list"` (active), and `jawnos_loiter for:"message"`.
- Every free/idle agent gets the next disjoint ready job: check overlaps with
  `jawnos_claims action:"check"` paths:...; contended hot files use `shared` claims (both
  sides), test-file overlap is allowed, docs overlap is reported and allowed. Send a
  hand-off note (`jawnos_claim action:"message" --to <agent> --priority high`) for
  anything blocking: a rebase conflict, a lost assignment lease, a landing refusal.
- **Claims and board duty.** After every landing it is each agent's duty to complete the
  job (`Jawn-Job:` trailer or `jawnos_jobs action:"complete"`), release the claim, remove
  the worktree/branch, and report the ticket/version + job state; a refused landing
  keeps the claim and records the reason + next step on the job, fixes/rebases
  (`perl scripts/coding_rebase.pl`), re-enqueues, and stops after a 5th refusal and
  reports. When the owner says landings are not getting updated, broadcast the duty as
  an emergency `jawnos_claim action:"message" to:"all"`, and have the assistant audit
  it every wake. Never reopen or hand out a completed job. A stale claimed job needs a
  nudge; a lost assignment lease only needs a re-send when the claim is alive (or a
  re-add when the worker returned).
- **Survey budgets.** `jawnos_team action:"grant" id:"<team>" member:"<agent>"
  reason:"..."` extends a member's turns/minutes (defaults half a window, clamped; up to
  four grants per member). Grant when the owner says to keep an agent's budget from
  running out, and for the assistant's review loop.
- **Landing queue.** `perl scripts/land_status.pl`; a trunk blocker (land_coordinator
  emergency) goes to the owner of the branch/files, or the Manager takes the tiny fix:
  fix, commit, `perl scripts/land_enqueue.pl --trunk working --priority blocker
  --fixes-test <test> --wait`.
- Relay the owner's directions immediately to the named teams (test machine, VM, DNS
  questions) and answer each owner request with a short status: who is on what, what
  landed (version), what is next.
- New gaps the agents file as jobs are the queue for the next free agent or the same
  agent's next slice. When a job stays unclaimed and no agent is free, tell the owner
  rather than hiding it.
- Keep the roster clean: remove stale pre-rename ids and misplaced members; move a
  free agent between teams (remove then add); a stray name-only member is not the agent.

## 5. Second opinion: the assistant's review loop and the charm bar

- Give the assistant a concrete read-only backlog and require a REVIEW LEDGER each wake:
  reviewed (ok/findings), pending, idle. It reads each live worktree/branch diff
  (`git -C <worktree> status --short`, `diff origin/working`, `git log
  origin/working..HEAD -p`) and landed commits, and files findings as `file:line` + why +
  suggested fix to the owning agent (normal; urgent security/blocker findings priority
  high with a copy to the Manager). Echo a landing-blocking finding to the owning agent
  as priority high; the reviewer re-reviews the fix before landing. The owner agent
  still owns the decision and the landing.
- Optimize for SPEED and SECURITY:
  - Speed: full scans where a seek applies, per-row clones/allocations, O(n^2) loops,
    re-parsing/re-formatting per request, missing cache invalidation, lock contention,
    fsync/wakeup cost, exponential backtracking (e.g. LIKE/glob — require a linear/DP
    matcher with a pattern cap).
  - Security: injection (shell/SQL/lowering/path traversal), input validation,
    authorization/capability checks, crypto misuse (downgrade, both-halves hybrid,
    nonce/AAD/KDF, constant-time, secrets in logs/errors, key-kind/SPKI validation),
    unsafe Rust/panic paths, recursion/stack bounds, resource caps (heap, pattern,
    record payload), privilege boundaries (ring 3, sandbox, file permissions),
    anti-replay/epoch denial of service (peek, then authenticated open, then commit;
    bound jumps), DNS pointer loops (backward-only, depth-capped).
  - Charm: error copy is a person not a form; delete is armed not a dialog; zoomed
    text reflows; a modal fits its overlay; nothing covers the taskbar.

## 6. Close-down, when the owner says the end

1. Collect every assignment and read each roster until nothing is in flight; every
   worker branch is landed through the queue (`perl scripts/land_enqueue.pl --trunk
   working --wait` from its worktree) and every job's board state is honest (done with
   the trailer, or open with the named remainder and branch).
2. Never sweep or close a team while a delegated slice is still in flight or
   mid-landing; keep the worker's claim until the verdict.
3. Close the teams in order after their work is landed and accounted for (`close-team` /
   `jawnos_team action:"close"`); your own `overlords` team last.
4. Run the house tidy (skill `tidy`): expire stale agents, names, peasants, claims; stop
   stray tests/probes; land real unlanded work; sweep landed worktrees and branches;
   leave team feedback (`jawnos_team action:"feedback"`).
5. Complete your own jobs and report the final status to the owner: versions landed,
   teams and agents used, and anything unlanded with its remainder and branch.

## Surfaces

Use the `team-leader` skill's table for the MCP/Coding/CLI forms of
name/create/roster/cycle/board/send/wait/grant/feedback/close. Manager-specific calls:
`jawnos_privacy_scope name:"Overlord"`; `jawnos_team action:"create" id:"overlords"
leader:"<you>"`; `jawnos_jobs action:"similar"` then `action:"post"`.

## Rules that bite

- One worker, one team; one leader may lead many teams (one leader seat per team); the Manager's own team is `overlords` and
  the assistant lives there.
- Land only through the queue; never `scripts/agent_land.pl` without the owner's
  explicit permission; never hand-push `main` or `testing`.
- Announce board duty and have it audited; a completed job is never reopened or handed
  out again.
- Never put raw secrets or private values in a brief or a report; fixtures only.
- Use the house clock (`jawnos_time`) and the thread scope on every call.
