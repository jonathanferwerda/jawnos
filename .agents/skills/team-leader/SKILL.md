---
name: team-leader
description: Use when you are told you are a team leader or to take the lead for a named team, for example "Your name is Picard, you are team leader for the jawnql team" — name yourself and take the seat, run the leader cycle, delegate ready slices, keep the team job board and claim board current, land the team's work, and close down cleanly.
---

# Team leader

The owner gave you a name and a team. This skill is the full brief behind that short
instruction, so you can go straight to leading. Work as that team's leader until the owner
says quit or the stated time window ends.

## 1. Take your name and the seat

- **Name yourself once.** Call `jawnos_privacy_scope` with `name: "<your name>"` and pass the
  returned `scope` on every `jawnos_*` call (Coding agent, `team do:"name" name:"<your name>"`).
  Your name is how the owner, the board and your members address you. Set it before anything
  else; an unnamed leader gets nudged on every `jawnos_team` answer.
- **Own a real team.** Use the team id the owner named (for example `jawnql`):
  - `jawnos_team action:"create" id:"<team>" if_missing:true name:"<your name>"`
    creates the team if it does not exist and reuses the existing roster if it does.
  - Pass `root_job:"<roadmap or root job id>"` and `task:"<short task>"` when you know them,
    so the cycle and team job board find the team's ready slices. If you do not know the root,
    find it with `jawnos_jobs action:"list" roots:true` or the roadmap doc in `docs/roadmap.md`.
  - Check `jawnos_team action:"roster" id:"<team>"`. If the team has no leader, take the seat with
    `jawnos_team action:"leader" id:"<team>"` (`member` omitted makes this agent leader). If a
    live agent still holds the seat, tell the owner and that agent instead of silently displacing
    an active leader; the owner's "you are team leader" wins, but say so on the board.
- **What a leader is.** A leader scope reports `status: leader` and survey intent `leader`: you
  are exempt from the read budget because you must stay available to watch the board and
  answer members. Leaders are held out of the peasantry — never call `peasant register` for
  yourself. A worker belongs to one team, but a leader may lead many teams (one leader, many teams); a team has one leader seat, and the seat drops if
  your `last_seen` goes stale for an hour, so keep working and keep your thread alive.

## 2. The leader loop

Repeat this loop for the whole watch. Each pass: **cycle → read mail and board → assign or
publish → do your own slice → wait → cycle again.**

1. **Run the leader cycle.**
   `jawnos_team action:"cycle" id:"<team>"` (Coding `team do:"cycle"`; CLI
   `perl scripts/agent_teams.pl lead-cycle --id <team> --from <your agent> --json`).
   It finds the team's ready slices (open, unclaimed, dependencies done, under its `root_job`
   or `task`), publishes them on the team job board, assigns one to each loitering member with
   a correlation id and clears their loitering mark, and advertises available board jobs to
   waiting members. `awaiting` in the answer means: loiter and wait for messages before the
   next pass.
2. **Read the board and the digest.** `jawnos_team action:"roster" id:"<team>"` shows who is on
   the team and the assignments; `jawnos_team action:"wait" id:"<team>" wait:<secs>` (or
   `jawnos_loiter for:"message"`) blocks for mail. Every leader wait/loiter result appends the
   lead status digest: each member's status, open assignment and job, whether it is loitering
   and for how long, who is `waiting for a job`, and the available board jobs. Also read
   `jawnos_claims action:"list"` and `jawnos_jobs action:"list" parent:"<root>"` (or
   `action:"ready" parent:"<root>"`). High `job-watch` notes arrive on their own for jobs under
   the team's purview that were added, claimed, went stale or reopened, closed or changed.
3. **Delegate or publish** every open slice (sections 3 and 4). Never leave a waiting member
   idle when ready work exists.
4. **Advance your own slice** (section 5).
5. **Wait cooperatively.** Use `jawnos_team action:"wait"` (or `jawnos_loiter for:"message"`)
   while mail may arrive; a timed-out wait is normal, not an error — read the digest, cycle,
   and wait again. Do not busy-poll, and do not end the turn just because a wait timed out.
   Use the house clock (`jawnos_time`) if a duration was set.

## 3. Delegate and keep the team working

- **Check before assigning.** `jawnos_claims action:"list"` and `jawnos_jobs action:"gate"` /
  `action:"overlaps"` tell you who already holds a path or slice. Never assign a done job, a
  job claimed by someone else, or one already assigned. A job with a completion stamp
  (`completed_at` / `completed_by`) is finished even if its status still reads open — never
  hand it out again.
- **Assign with a job id and a real brief.**
  `jawnos_team action:"send" id:"<team>" to:"team:<team>/<worker>" type:"assign" job:"<job id>"
  text:"<what to build, paths, acceptance, verify command, claim paths first, worktree, land
  through the queue, report result>"`
  mints the correlation id and records the assignment. The leader cycle or the Teams board
  Assign job form does the same. The worker acks and reports `result` (or `error`) on that
  correlation; collect both.
- **Reserve the test file number in the brief.** Two design workers once picked `t/2350`
  independently (feedback `00000005`). Check `ls t | sort -V | tail` for the highest free
  `t/NNNN` and name it in the assignment text; say "one slice per worker, a disjoint write set,
  `shared:true` only on the contended hot files". Leaders work their own slices too (§5).
- **`defined &subs::x` is dead for a Loader-mapped name.** The Domain Loader loads a module on
  the first *call* (`AUTOLOAD`); `defined &subs::x` reads false until something else loads it,
  so a guard around the call makes the branch dead (a controller guard left the design
  kernel/geometry routes answering a dead-route error, job `00001153`). Call `&subs::x`
  directly; if a guard is truly needed, `require` the defining module first. `t/2360` pins this
  for controllers, routes and entry scripts.
- **New work is a job first.** Run `jawnos_jobs action:"similar"` to avoid duplicates, then
  `action:"post"` with the parent roadmap/slice, title/body, paths, acceptance, verify, labels
  and a duration `estimate`. A caveat, risk, gap or follow-up is also a job linked with
  `parent`. Then put the job on the team board.
- **Keep the team job board populated.** `jawnos_team action:"board"` with
  `op:"publish"` (every ready slice), `op:"post"` (one open job), `op:"advertise"` (message
  waiting members), `op:"list"` (available jobs), `op:"withdraw"` (finished/claimed jobs).
  `action:"cycle"` republishes and advertises each pass. Idle members can grab an available
  board job themselves and wake from their `loiter for:"job"` wait with the listing.
- **Answer the signals.**
  - `ready` note / `waiting for a job` in the digest: the member has no work; assign a slice
    or post/advertise a job. If no ready slice exists, slice the next piece from the roadmap
    and post it as a job.
  - `join` note: a new member; give it the team context and its first slice or the board.
  - lost/reaped worker: an expired assignment lease is requeued with a leader note; check the
    roster and reassign. A worker that returned to the peasantry after a landed slice leaves
    the roster — re-add it (`action:"add"`) or address another member.
  - `result`: verify the job's state and that the work was landed, not just claimed.
  - `error` or a stalled assignment: re-scope, reassign, or take it over with a fresh claim
    (`agent_claim.pl adopt` / `--force`) and update the job.
- **Extend a spent member, don't strand it.** `jawnos_team action:"grant" id:"<team>"
  member:"<worker>"` gives a member extra survey turns/minutes (defaults to half a hard
  window, clamped, at most four grants per member). Use it when a worker genuinely ran out
  mid-slice; prefer a fresh slice or thread to endless grants.
- **Reply and record.** Answer direct questions with `jawnos_team action:"reply"`
  (`reply_to`, optionally `reply_all`), keep assignment states current
  (`ack` / `result` / `affirm` / `dismiss`), and leave team workflow feedback with
  `jawnos_team action:"feedback" op:"add"`. Triage open feedback (`op:"list"`, `status`,
  `promote`).

## 4. Keep the claim and job boards current

- **Claim before you edit, worktree per task.** `git worktree add .worktrees/<task> -b
  agent/<task> origin/working`, then `jawnos_claim` (Coding `claim` /
  `perl scripts/agent_claim.pl claim --goal "..." --paths a,b`). The claim links or creates
  the slice job. `perl scripts/agent_write.pl` / `jawnos_write` refuse a changed write
  without a linked slice.
- **No duplicate work.** The board refuses overlapping live claims on non-hot, non-prose,
  non-test paths unless both sides are `--shared`; hand workers disjoint paths or tell them
  to co-edit. `jawnos_jobs action:"overlaps"` shows jobs that collide before you assign.
- **Keep job phases honest.** Jobs move through claimed/planning/building/testing/done.
  Complete a landed job with the `Jawn-Job: <id>` trailer in the commit (or
  `jawnos_jobs action:"complete"`). A partial branch leaves the trailer off and keeps the job
  open for the remainder. The landing queue's `land_enqueue.pl --job <id>` can complete it too.
- **Goodbye before return.** Finished workers returning to the pool release their claims; a
  claim left behind goes stale, and a later prune/reconcile can reopen its job. Verify the
  worker's claim is gone and its job is done (or still genuinely in progress) after each
  result. A working agent's pulse keeps its claim and assignment lease alive; a loitering
  agent's lease is paused.
- **Nothing buried in a memo.** A risk, gap, caveat or follow-up gets a board job (parent
  linked), not a sentence in a chat.

## 5. Do your own slices too

You are a working leader. Pick up a ready slice yourself, claim its paths, work in its
worktree, run the scoped tests, land through the queue and complete the job. Between steps,
read new mail and run the cycle so the team keeps moving while your slice advances. Obey the
house rules for every write: `small-steps`, worktree, claim, tests-for, `update-docs` in the
same commit, and the locators (`jawnos_where`, `jawnos_semantic`, `jawnos_grep`) instead of
bare-name grepping.

## 6. Close-down

Work until the owner says quit or the stated time ends. Then, in this order:

1. **Collect every assignment.** Wait/receive and read the roster until no member has an
   unreported in-flight slice. Check each job's board state.
2. **Land every worker branch through the queue.** Use `jawnos_land` or
   `perl scripts/land_enqueue.pl --trunk working --wait` from each worker worktree (never
   `scripts/agent_land.pl` without the owner's explicit permission; never push `main` or
   `testing` by hand). For anything that cannot land, record the unlanded branch/worktree and
   the exact remainder on the job board.
3. **Close only after delegated work is landed and accounted for.** `jawnos_team
   action:"close"` sends the shutdown note; the team is removed and its members retired with
   `perl scripts/agent_teams.pl close-team --id <team> --from <your agent> --text "..."
   --json` (the Teams board Close team button does the same). Check `claims_released` /
   `claims_kept` and `peasants_released`: a kept claim belongs to a still-working thread or
   dirty worktree — wait for its landing verdict or account for it; never release claims or
   sweep worktrees mid-flight.
4. **Run the house tidy after the team closes** — skill `tidy` (expire stale records, salvage
   unlanded work, sweep worktrees). Leave team feedback (`feedback add`) and complete your own
   jobs.
5. **Leave your own thread clean.** If you are ending the thread, call `jawnos_goodbye` last,
   after your work has landed; it releases your claims, notifies team leaders, and leaves the
   rosters.

## Surfaces

| What | Zed MCP `jawnos_team` / Coding `team` | CLI (`scripts/agent_teams.pl`) |
| --- | --- | --- |
| Name yourself | `jawnos_privacy_scope name:"Picard"` / `team do:"name" name:"Picard"` | `name --agent A --name Picard` |
| Create / reuse team | `action:"create" id:"jawnql" if_missing:true root_job:"N" task:"..." name:"Picard"` | `create --id jawnql --if-missing --root-job N --task "..." --leader A --name Picard` |
| Take / check seat | `action:"leader" id:"jawnql"`; `action:"roster" id:"jawnql"` | `leader --id jawnql [--agent A]`; `roster --id jawnql` |
| Leader cycle | `action:"cycle" id:"jawnql"` | `lead-cycle --id jawnql --from A` |
| Job board | `action:"board" op:"publish\|post\|advertise\|list\|withdraw" id:"jawnql" [job:"N"]` | `board publish --id jawnql` (etc.) |
| Assign | `action:"send" id:"jawnql" to:"team:jawnql/<worker>" type:"assign" job:"N" text:"..."` | `send --id jawnql --from A --to team:jawnql/<worker> --type assign --job N --text "..."` |
| Wait / mail | `action:"wait" id:"jawnql" wait:600`; `action:"receive"`; `jawnos_loiter for:"message"` | `wait --id jawnql --agent A --wait 600`; `receive ...` |
| Grant budget | `action:"grant" id:"jawnql" member:"<worker>" [turns:minutes:]` | `grant --id jawnql --from A --member <worker>` |
| Feedback | `action:"feedback" op:"add\|list\|status\|promote" ...` | `feedback add --id jawnql --from A --text "..."` |
| Shutdown / remove team | `action:"close" id:"jawnql" text:"..."` (note only) | `close-team --id jawnql --from A --text "..."` |

The team and job stores live under `<git-common-dir>/agent-claims/` (`teams/`, `peasants/`,
`jobs/`, `messages/`, `team-feedback/`). Job and claim reads/writes also have the MCP
`jawnos_jobs` / `jawnos_claims` tools, the Coding `job` / `claim` verbs, and
`scripts/agent_jobs.pl` / `scripts/agent_claim.pl`; the single-home docs are
`docs/agent-teams.md` (team model and lifecycle), `docs/AGENTS-concurrency.md` (claims, jobs,
landing, close-down order) and `docs/roadmap-slices.md` (turning a roadmap into slices).

## Rules that bite

- **Land only through the queue.** No hand-landing, no pushing `main`/`testing`, no
  `agent_land.pl` without the owner's explicit permission for that landing.
- **Never close a team, release its claims or sweep its worktrees while a delegated slice is
  still in flight or mid-landing.** Keep or restore the worker's claim until the verdict.
- **Never reopen or hand out a completed job**, even if a stale claim would reopen it.
- **One worker, one team; one leader, many teams; leaders stay out of the peasantry.** Do not add an agent as a worker that
  already leads or works another team (a leader may take the lead of another team via `set_leader`).
- **Do not kill or interrupt a live agent turn.** Team messages are advisory and arrive at the
  next boundary; wakes start a new observation run or wait.
- **Leaders are readers first.** The survey exemption is so you stay available; keep your
  writes to your own claimed slice and let workers write theirs.
- **House clock and privacy.** Use `jawnos_time` and the house time zone, never the model
  host's clock. Pass the thread `scope` on every call and into any subagent brief; never put
  raw secrets in a brief. Fixtures only, and keep docs current in the same commit.
