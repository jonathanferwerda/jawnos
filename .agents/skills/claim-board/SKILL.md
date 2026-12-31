---
name: claim-board
description: Use when a task starts from the roadmaps, slices or jobs on the shared claim board — read the roadmap docs and the board through the MCP jawnos_jobs tool, the Coding job and claim verbs or the agent_jobs.pl CLI, then work the ready slices and record new work as jobs.
---

# Reading the roadmaps, slices and jobs from the claim board

The board is the live state of the work; the roadmap doc is the plan. Read them in this order so
you do not plan from a stale paragraph or mistake a done slice for open work.

1. **Direction first — `docs/roadmap.md`.** "This season", the decisions and the single-home table
   ("Where the roadmaps meet") name the owning doc for each area. Open that doc's section for the
   slice's detail; do not restate or revise a decision in a second doc.
2. **Board live state — the read surfaces.** A roadmap root is a job labelled `roadmap` whose body
   carries `Source: docs/...`; a **slice** is a child job (`parent_id`) labelled `slice` with
   `order`, `estimate` (planned duration), `acceptance`, `verify`, `paths`, `depends_on` and `source_ref`. The board status wins
   over a doc paragraph; a slice already claimed, planned, building or done is not open work.
3. **What can start now.** `ready` lists a parent's child slices with their blockers, and `gate`
   checks one job's `depends_on` and path overlaps. Use them instead of guessing from status.

## Read it on the surface you have

| You want | MCP `jawnos_jobs` | Coding `job` verb | CLI (`jawnos_run` / shell) |
| --- | --- | --- | --- |
| The roadmaps / open jobs | `action:"list"`, `roots:true`, `status:"all"` | `"do":"list"`, `"roots":true`, `"all":true` | `perl scripts/agent_jobs.pl list --roots --all --json` |
| Jobs under one roadmap | `action:"list"`, `parent:"N"` | `"do":"list"`, `"parent":"N"` | `perl scripts/agent_jobs.pl list --parent N --json` |
| A roadmap's slice tree | `action:"tree"`, `id:"N"`, optional `depth` | `"do":"tree"`, `"id":"N"`, optional `"depth"` | `perl scripts/agent_jobs.pl tree --id N --depth D --json` |
| Direct slices | `action:"children"`, `id:"N"` | `"do":"children"`, `"id":"N"` | `perl scripts/agent_jobs.pl children --id N --json` |
| Ready and blocked slices | `action:"ready"`, `parent:"N"` | `"do":"ready"`, `"parent":"N"` | `perl scripts/agent_jobs.pl ready --parent N --json` |
| One slice's blockers | `action:"gate"`, `id:"N"` | `"do":"gate"`, `"id":"N"` | `perl scripts/agent_jobs.pl gate --id N --json` |
| ETAs and calibration | `action:"eta"`, optional `id` for one job/roadmap | `"do":"eta"`, optional `"id"` | `perl scripts/agent_jobs.pl eta [--id N] --json` |
| Duplicate check before a post | `action:"similar"` | `"do":"similar"` | `perl scripts/agent_jobs.pl similar ...` |

`list` defaults to active jobs; pass `all` / `status:"all"` to include done jobs. `label` narrows
by label and `id` selects one job. The CLI also prints human output without `--json`.

## Estimating and calibration

`post`/`update` take `--estimate` (MCP/Coding `estimate`): a duration like `2d`, `1w2d` or
`5-7d`. Completing a job records `actual_s` (claimed to completed). `eta` gives the learned
median actual/estimate factor (overall and per label) and each job's suggested ETA; a
roadmap's `eta_remaining_s` sums its open slices. Read `eta` before estimating new work so
numbers improve as done jobs accumulate. `repair-encoding` on both board scripts rewrites
files stored with mojibake text (reads repair in memory regardless).

## Working a slice

- **Claiming links or creates the slice.** When the checkout has `scripts/agent_jobs.pl`,
  `agent_claim.pl claim` (and the MCP `jawnos_claim` tool or the Coding `claim` verb) runs `agent_jobs.pl guard` first: a
  matching slice job already `done` or active for another agent/worktree/claim refuses the claim
  (exit 1, names the job and holder; `--force` overrides), a matching open or own slice is linked,
  and when none matches a slice job is created and linked. Pass `--job N` to link an explicit
  slice, or `--no-job` to skip the guard. `agent_write.pl` refuses a changed write until the
  worktree claim carries a live slice (`agent_claim.pl write-guard`).
- **Claims are not jobs.** Claim the paths first (`jawnos_claim` / Coding `claim` verb / `agent_claim.pl claim`), then
  `take` the job (`action:"take"` / `"do":"take"`) so it links to this worktree's claim.
- **Only `scripts/agent_jobs.pl` writes the board** (`<git-common-dir>/agent-claims/jobs/`); the
  MCP tool and the Coding verb call it. Never edit the job JSON directly.
- **Before posting**, run `similar`; on `post`, link a caveat, risk, gap or child with `parent`.
- **When the work lands**, `complete` the job, or put `Jawn-Job: 00000042` in the commit message
  (trailer block, or a trailing inline marker at the end of the subject or a one-line message)
  (or `land_enqueue.pl --job 42`) so the landing completes it. A partial branch leaves the trailer
  off and keeps the job open for the rest.
- **Re-slicing** a doc or seeding roadmaps uses `perl scripts/roadmap_slices.pl --job N --dry-run`
  and `perl scripts/roadmap_jobs_seed.pl`; both are idempotent.

Single homes: `docs/roadmap.md` (direction and the single-home table), `docs/roadmap-slices.md`
(slice fields, the detail tree, prompts and threads), `docs/AGENTS-concurrency.md` (the claim and
job board rules, phases and landing). Keep those current instead of copying them into another doc.
