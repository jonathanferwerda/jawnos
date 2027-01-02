---
name: team-member
description: Use when you are told to join a team, for example "you are to join the jawnql team" — join the roster, name yourself, pick up a queued or advertised slice, ack and work it in its claim and worktree, land through the queue, report the result, and loiter for the next job.
---

# Team member

The owner told you to join a team. This skill is the whole worker brief: join, name
yourself, take the queued or advertised slice, work and land it, report the result, and
loiter for the next job. Repeat until the owner says quit, the leader sends shutdown, or
your context is full.

## 1. Name yourself and join

- **Set your name and scope first.** Call `jawnos_privacy_scope` once at thread start and
  pass the returned `scope` on every `jawnos_*` call (Coding agent, `team do:"name"
  name:"<name>"`). If the owner gave you a name, use it; otherwise take one of the two free
  recommendations in the privacy-scope answer (or `jawnos_team action:"name"` lists active
  names and two free suggestions). Names are unique among active agents.
- **Join the team by its id.** `jawnos_team action:"join" id:"<team>"` (Coding `team
  do:"join" id:"<team>"`; CLI `perl scripts/agent_teams.pl join --id <team> --agent <you>
  --json`). Joining adds you to the roster and sends the leader a high `join` note. Read
  the answer: if the team had a queued job, join picks it up for you and returns `picked`,
  `job`, `corr` and `assignment`; `already: 1` means you were already a member.
- **Read the roster and board.** `jawnos_team action:"roster" id:"<team>"` shows the
  leader, members, assignments and the team's `root_job`/`task`;
  `jawnos_team action:"board" op:"list" id:"<team>"` shows available advertised jobs.
- **If the team does not exist:** join refuses with `no team <id>`. Tell the owner. If you
  are meant to be a member rather than the leader, create a leaderless lane with
  `perl scripts/agent_teams.pl create --id <team> --if-missing --json` (no leader) and then
  join; do not use the MCP `create` to take the leader seat when you were only told to join
  (that is the `team-leader` skill).
- **A worker belongs to one team; a leader may lead many teams.** If you already lead or work another team, join and
  worker-add writes refuse (an agent that already leads teams may take another leader seat); tell the owner; an owner-directed move is
  `perl scripts/agent_teams.pl peasant move --agent <you> --id <new-team> --from <you>
  --json` (leaves the old roster, joins the new, notifies its leader). Never sit silently on
  two teams.
- A member may have a peasantry/pool record (from your claim or your name); the team holds
  it busy. That is normal. Leaders are kept out of the peasantry, members are not.

## 2. Find work

Work comes in this order:

1. **An assignment.** Join may return a picked job (`job`, `corr`), and the leader or the
   leader cycle sends an `assign` team note with a `job` id and a `correlation_id`. That is
   your slice; acknowledge it and start.
2. **The team job board.** `jawnos_team action:"board" op:"list" id:"<team>"` lists
   available jobs; grab one with `jawnos_team action:"board" op:"grab" id:"<team>"
   job:"<job id>"` (CLI `board grab --id <team> --job <job> --agent <you>`). A grab reserves
   the entry under the board lock, joins you if you are a pool peasant, sends the assign
   and clears your loitering mark.
3. **Ask the leader if both are empty.** A ready slice under the team's `root_job` may not
   be advertised yet; the leader cycle publishes ready slices each pass. Do not grab or
   claim a done job, a job another agent holds, a job already assigned/threaded, or a job
   with a completion stamp (`completed_at`/`completed_by`) — it is finished even if its
   status reads open.

**Idle wait.** When you have no job, wait instead of spin-polling:

- `jawnos_loiter for:"job"` is the normal member wait. It returns on an assignment, a board
  job listing (`woken: board`), or any team message to you; it marks you loitering and
  pauses your assignment leases. A timeout is normal, not an error: check mail/board and
  wait again.
- `jawnos_team action:"wait" id:"<team>" wait:<secs>` is the bounded team-mailbox wait.
- If you are parked in the peasantry pool (for example after a completed result returned
  you there), use `jawnos_team action:"peasant" op:"await"` or `op:"loiter"` (CLI
  `peasant await --agent <you> [--wait <secs>]`, `peasant loiter --agent <you>`). An
  available board job wakes the await with the listing (`woken: board`) so you can grab it.
- A member with no job reminds its leader with a `ready` note when its loiter ends; you can
  also send the leader a note naming your status.

**Context gate.** Check with `jawnos_team action:"peasant" op:"context"` (CLI `peasant
context --agent <you>`). At or over 70% context the loop stops (`stop: true`): finish and
land what you hold, call `jawnos_goodbye`, and reply to the leader that a fresh thread is
needed. Never start a new slice past the gate.

## 3. Work the slice

1. **Acknowledge.** `jawnos_team action:"ack" id:"<team>" correlation_id:"<corr>"` (CLI
   `ack --id <team> --from <you> --corr <corr>`). This marks the assignment acked for the
   leader.
2. **Read the job.** `jawnos_jobs action:"list" id:"<job>"` (and `tree`/`children`/`gate`
   for its slice context). Read its body, acceptance, verify commands, paths,
   dependencies and `source_ref`. Use the locators (`jawnos_where`, `jawnos_semantic`,
   `jawnos_grep`), not bare-name grep. Read the skills that apply (`small-steps`,
   `claim-board`, `agent-write`, `update-docs`).
3. **Claim and make a worktree.** From the primary checkout:
   `git -C ~/jawnos worktree add .worktrees/<task> -b agent/<task> origin/working`.
   Then claim the paths and link the job:
   `jawnos_claim action:"claim" goal:"<job title>" paths:[...] job:"<job>"
   worktree:"<task>"` (Coding `claim`; CLI `perl scripts/agent_claim.pl claim --goal
   "..." --paths ... --job <job>`). The claim refuses a closed slice or an overlap on
   non-hot paths with another live claim; check `jawnos_claims action:"check"`, narrow the
   paths, coordinate by message, or use `--shared` only when both agents agree to co-edit.
   Write only inside your worktree, never the primary checkout.
4. **Do the work.** One verified step at a time: tests for the behaviour (`# tests-for:`
   header naming the source), `perl scripts/tests_for.pl --staged --run` while iterating,
   `perl scripts/engine_tests.pl --staged --run` when `engine/` changed, and update every
   doc the change touches in the same commit (`update-docs`,
   `perl scripts/docs_for_change.pl --staged`). Move the job's phase honestly
   (claimed/planning/building/testing) and never claim or hand out a completed job.
5. **Commit and land through the queue.** Commit in the worktree with a `Jawn-Job:
   <job>` trailer (the landing completes the job), then `perl scripts/land_enqueue.pl
   --trunk working --wait` (or `jawnos_land` from the worktree). Never use
   `scripts/agent_land.pl` without the owner's explicit permission, never push `main` or
   `testing` by hand. If a rebase is needed, `perl scripts/coding_rebase.pl` fetches and
   rebases; resolve the named files and continue. If the queue refuses, fix the failing
   gate/test and re-enqueue. A partial branch leaves the trailer off and keeps the job
   open.
6. **Report the result.** `jawnos_team action:"result" id:"<team>"
   correlation_id:"<corr>" text:"<what landed, version, tests, remainder>"` (CLI `result
   --id <team> --from <you> --corr <corr> --text "..."`). Say exactly what is done and
   what remains; do not call a partial slice complete. A result on a completed job answers
   `job_complete: 1` and may return you to the peasantry (`peasant_returned: 1`), where
   you loiter for the next job. If the job is genuinely finished, `jawnos_jobs
   action:"complete"` or the trailer marks it done.
7. **Clean up.** A landed ticket's claim is released by the landing coordinator; otherwise
   release your own with `perl scripts/agent_claim.pl release` (owner-checked) and remove
   the landed worktree (`git worktree remove <path>`). `jawnos_goodbye` releases every
   claim at thread end.

## 4. Messages, stalls and shutdown

- **Mail arrives at boundaries.** High and emergency notes piggyback on your next tool
  result; normal notes wait in `jawnos_claims action:"inbox"` or `jawnos_team
  action:"receive" id:"<team>"`. Reply to the leader with `jawnos_team action:"reply"`
  (`reply_to`, optionally `reply_all`, `status`), keeping the correlation id.
- **Blocked or wrong job.** Send the leader a note with the exact blocker (missing
  dependency, path overlap, unclear acceptance, duplicate/done slice) and post a board job
  if the follow-up is real work. Do not sit silently or edit outside your claim. A leader
  dismissal (`dismiss` status on the assignment) ends that slice: stop it and release its
  claim.
- **Leases.** A working agent's tool pulse extends its claim and assignment lease; loiter
  pauses the assignment lease. A long silent gap can make the reaper mark you lost and
  requeue your slice; use `jawnos_team action:"heartbeat" id:"<team>"` if you need a
  heartbeat without a tool pulse. After a loss/requeue, check the roster and wait for the
  leader to reassign.
- **Survey budget.** Members are not survey-exempt. A changed tracked write resets your
  read cycle; a long reading task can spend it. If you genuinely run out mid-slice, ask the
  leader for a grant with a message; the leader's `grant` extends your turns/minutes and
  the grant note lands on your next tool call. Prefer finishing with tests writes over
  endless looking.
- **Shutdown.** A `shutdown` team note means finish the atomic step, land or account for
  the slice, call `jawnos_goodbye`, and stop. Never abandon a half-written file or release
  a claim mid-landing.
- **Leave clean.** When the thread ends (owner quit, context gate, shutdown, or told to
  stop), call `jawnos_goodbye` as the last action: it releases every live claim, sends
  goodbye to your team leader, and leaves the roster/peasantry. Goodbye never completes
  jobs — held slices are named for the leader to reassign.

## Surfaces

| What | Zed MCP `jawnos_team` / Coding `team` | CLI (`scripts/agent_teams.pl`) |
| --- | --- | --- |
| Name yourself | `jawnos_privacy_scope name:"<name>"` / `team do:"name" name:"<name>"` | `name --agent A --name <name>` |
| Join | `action:"join" id:"<team>"` / `team do:"join" id:"<team>"` | `join --id <team> --agent A` |
| Roster / team board | `action:"roster" id:"<team>"`; `action:"board" op:"list\|grab" id:"<team>" [job:"N"]` | `roster --id <team>`; `board list --id <team>`; `board grab --id <team> --job N --agent A` |
| Wait / loiter | `jawnos_loiter for:"job"`; `action:"wait" id:"<team>"`; `action:"peasant" op:"loiter\|await\|context"` | `wait --id <team> --agent A`; `peasant await --agent A`; `peasant loiter --agent A`; `peasant context --agent A` |
| Ack / result | `action:"ack" id:"<team>" correlation_id:"C"`; `action:"result" id:"<team>" correlation_id:"C" text:"..."` | `ack --id <team> --from A --corr C`; `result --id <team> --from A --corr C --text "..."` |
| Heartbeat | `action:"heartbeat" id:"<team>"` | `heartbeat --id <team> --agent A` |
| Leave / goodbye | `jawnos_goodbye` | `scripts/agent_goodbye.pl` |

Claims, jobs and landing use `jawnos_claims` / `jawnos_jobs` (Coding `claim` / `job`; CLI
`scripts/agent_claim.pl` / `scripts/agent_jobs.pl`). Team storage lives under
`<git-common-dir>/agent-claims/`. Single-home docs: `docs/agent-teams.md` (team model and
lifecycle), `docs/AGENTS-concurrency.md` (claims, jobs, landing), `docs/roadmap-slices.md`
(roadmaps and slices). The counterpart skill is `team-leader`.

## Rules that bite

- **Only work what is assigned or grabbed**, one slice at a time unless the leader gives
  more; paths disjoint or `--shared` agreed; never touch another claim's paths.
- **Land only through the queue.** No `agent_land.pl` without explicit owner permission,
  no direct pushes to `main`/`testing`.
- **Never take or reopen a completed job**, even one whose status still reads open. A
  stale claim left behind can reopen work, so verify your claim is released.
- **Do not close the team or change the leader seat** — that is the leader's role. Do not
  return other workers or run the leader cycle.
- **Keep the claim and job board current.** Honest job phases and completion, no duplicate
  work, no buried follow-ups (post a job instead).
- **House rules apply to every write:** worktree per task, claim before edit, tests and
  docs in the same commit, locators instead of bare-name grep, house clock (`jawnos_time`),
  thread `scope` on every call and in any subagent brief, fixtures only, no secrets in
  notes or briefs.
