---
name: tidy
description: Put the House back in clean standing — expire stale agents, teams, peasants, claims and names; stop stray tests and probes on this dev box and every other House machine in remote_machine.pl list (hub, goujawn, laptop, table, phone, ...); land real unlanded work; and sweep landed worktrees and branches.
---

# House tidy

Use when the House needs a cleanup: stale agents/teams/peasants/claims lingering on the
claim board, an orphaned long-running test/probe, unlanded work in worktrees, or a pile
of finished worktrees.

**Order matters:** stop stray work → expire board records → salvage real work → sweep
worktrees → verify. Work in a worktree for any source write; claim the paths first.

**Before the tidy: land all delegated work.** When a team leader calls close-down, every
delegated assignment must be landed and accounted for before the team closes or the tidy
runs: collect each worker's result/ack, check each job's board state, land every worker
branch through the queue (`land_enqueue.pl --trunk working --wait`), and for anything
that cannot land record the unlanded branch/worktree and the exact remainder on the job
board. Close the team only after its delegated work is landed and accounted for, and
run the tidy after that. Never close a team, release its in-flight claims or sweep its
worktrees while a delegated slice is still working or mid-landing; if a worker is still
in flight at close-down, keep or restore its claim and wait for the landing verdict.

## 1. Scope and time

- Call the privacy-scope tool once for this thread (`jawnos_privacy_scope`, or the Coding
  agent's scope) and pass its `scope` on every call; include it in subagent briefs.
- Read the house clock (`jawnos_time`), never the model host's zone.

## 2. Stop stray tests and probes on every House machine

**This box (dev)** — list processes for tests/probes/orphaned generators (not every Perl worker):

```sh
ps -eo pid,ppid,etime,cmd | grep -E 'prove|run_tests|tests_for|test-suite|jawnql_sql_corpus|_audit\.pl|_probe|probe\.pl|engine_tests|pio run|cargo test'
```

Kill only the stray process you identified (SIGTERM, then SIGKILL if it ignores that), never
the house daemons (`President.pl`, `./jawn`, `jawnos-desktop`, audio/compositor services).
Check the process's `cwd` and parent when unsure (`ls -l /proc/PID/cwd`, `ps -o ppid= -p PID`).

**Every other House machine** — the machine roster is the source of truth:
`perl scripts/remote_machine.pl list` lists every SSH-reachable House machine (currently
including `hub`, `goujawn`, `laptop`, `table` and `phone`, plus any future
peer). Check **all** of them, never a fixed subset; resolve each by signatorial, never a
hardcoded IP or `.secrets/ssh.txt`:

```sh
# dev is this box (checked above); the roster adds every other House machine.
for m in $(perl scripts/remote_machine.pl list | awk -F'\t' '{print $2}'); do
  echo "===== $m"
  timeout 45 perl scripts/remote_machine.pl ssh "$m" \
    'hostname; id -un; ps -eo pid,ppid,user,etime,args | grep -E "prove|run_tests|tests_for|test-suite|jawnql_sql_corpus|_audit\.pl|probe|pio |cargo test|gradle|engine_tests" | grep -vE "grep|kprobe|auditd|jawnos-|President.pl|Coding.pl|\./jawn|libbin_perl|dbus" | head -20' \
    || echo "$m unreachable or timed out (retry / report)"
done
```

A peer that cannot be reached or times out is reported and retried, not silently skipped;
continue the tidy and name it in the report. The phone's SSH user is usually `u0_a369`
(the resolver falls back to it only when the roster/config names it; otherwise pass
`--user u0_a369`). Its normal house tree (`./jawn`, `President.pl`, `Coding.pl`,
`jawn-bt`) is expected — only stop stray tests/probes. Repeat the check until no test/probe
is running on this box or on any House machine.

## 3. Expire agents, teams, peasants, claims and names

Board state lives in `<git-common-dir>/agent-claims/`; the CLI works from the repo root.
Useful reads:

```sh
perl scripts/agent_claim.pl list --verbose
perl scripts/agent_teams.pl list --json
perl scripts/agent_teams.pl peasant list --json
perl scripts/agent_teams.pl name --json
```

Known timeouts (why stale records linger): a claim's pulse lease is **1 h** (hard TTL 12 h),
team members go stale after **1 h**, a peasant lease is capped at **30 min**, and a name is
active for **1 h** or while its agent has live board presence (unexpired peasant lease,
non-stale team member, or claim pulse inside its lease). Abandoned team rosters otherwise
wait for the 30-day prune; the tidy sweep closes them now.

1. **Close every abandoned team** (removes the roster, retires members, releases their
   claims, returns tied peasants to the pool):

   ```sh
   for t in $(perl scripts/agent_teams.pl list --json | perl -MJSON::PP -0777 -ne '$j=decode_json($_); print "$_->{id}\n" for @{$j->{teams}}'); do
     perl scripts/agent_teams.pl close-team --id "$t" --from <your-agent-name> --text "house tidy: expiring stale team" --json
   done
   ```

   Check the `claims_released` and `peasants_released` lists: a claim whose work you still
   need to land should be **adopted** first (`agent_claim.pl adopt --id N --force`) or left
   alive until you finish it.

2. **Reap expired peasants, then remove the rest** except the agent doing this tidy:

   ```sh
   perl scripts/agent_teams.pl peasant reap --from <your-agent-name> --json
   perl scripts/agent_teams.pl peasant remove --agent <agent-id> --json
   ```

   `peasant list --json` shows each `agent` id; remove all stale entries (close-team parks
   them with a fresh lease, so reap alone will not clear them).

3. **Release EVERY stale claim on the board, then prune names with no live board presence:**

   ```sh
   perl scripts/agent_claim.pl prune --json
   perl scripts/agent_claim.pl list --verbose
   ```

   `prune` removes every claim past its TTL, pulse lease or with a gone
   worktree (reopening its unfinished linked job, and marking a
   completion-stamped job done instead of reopening it). That is not the
   end of the tidy: a claim can still read stale in `list --verbose`
   (pulse expired, worktree gone, or holder returned without a goodbye)
   while a raced pulse/lease keeps it off prune's first pass. Release
   each remaining stale claim by id and re-run until both are clean:

   ```sh
   # for each stale claim id the verbose list shows:
   perl scripts/agent_claim.pl release --id <claim-id> --force --json
   perl scripts/agent_claim.pl prune --json    # loop until it prints nothing stale
   perl scripts/agent_claim.pl list --verbose  # loop until no stale section remains
   perl scripts/agent_teams.pl name prune --force --json
   ```

   The tidy is not done while any stale claim remains on the board: a
   lingering claim is what a later prune/reconcile reopens a job against,
   and a leader then hands that job out again. Goodbye runs before an
   agent returns in code (`agent_peasant_return`/`agent_peasant_remove`
   release the agent's claims before parking/dropping it, and a team
   close does not park a peasant whose claim was kept), so a return in
   this sweep must never leave a claim behind either - check
   `claims_released`/`claims_kept` in the close-team and peasant-return
   answers above and release/adopt any kept claim whose work is landed
   or superseded before moving on. `name prune --force` keeps only
   names whose agent still has live board presence (a live peasant, live
   team member, or fresh claim), so it clears every other agent from the
   registry; omit `--force` to keep names inside the one-hour grace window.

4. **Verify:** `agent_teams.pl list` has no stale teams; `peasant list` has only the current
   agent (or none); `agent_claim.pl list` shows only claims you intend to keep, and
   `agent_claim.pl list --verbose` shows no stale claims at all (every stale claim was
   released in step 3 - re-run its loop if any remain); `name --json`
   lists only live names.

## 4. Find real unlanded work

Start from the worktree sweep report (it judges merged/landed work by ancestry *and* the
subject a rebase/metadata rewrite preserves, so unrebased branches whose work landed are
still recognised):

```sh
perl scripts/worktree_gc.pl --trunk working
```

- `would remove` — its work is on `origin/working`, it is clean, no process has its cwd
  inside, and it is idle. Safe to sweep in step 6.
- `wip` — inspect before touching. A `wip` line means one of: uncommitted work, its work is
  **not** on `origin/working`, or a process has its cwd inside. For each:

```sh
d=.worktrees/<task>
git -C "$d" status --short
git -C "$d" log --oneline origin/working..HEAD
git -C "$d" diff --stat
```

Decide **real work** vs **superseded**:

- **Real work to land.** Commit it in its worktree, run the gates, and land through the
  queue (never `agent_land.pl` without explicit owner permission):

  ```sh
  cd "$d"
  perl scripts/docs_for_change.pl --staged
  perl scripts/docs_gate.pl --staged
  perl scripts/engine_tests.pl --staged --run     # when engine/ changed
  perl scripts/tests_for.pl --staged --run
  perl scripts/land_enqueue.pl --trunk working --wait
  ```

  If the worktree is on an old base or its branch conflicts, either rebase it (`perl
  scripts/coding_rebase.pl`) or salvage the diff into a fresh worktree off `origin/working`,
  adapting moved files (crate splits move paths) and re-running the tests. Update the docs
  the change touches in the same commit (skill `update-docs`). A partial branch leaves the
  slice open and omits the `Jawn-Job:` completion trailer when work remains.

- **Superseded / already landed.** Verify the functionality or doc text already exists on
  `origin/working` (search for the symbols/strings and `git log origin/working --grep`), or
  that a later release supersedes it (for `publish/downloads-*`, compare
  `server/downloads.json`'s release version). If superseded, note why and let the sweep
  remove it; do not land a duplicate.

Temporary **warden** worktrees under `~/jawnos-qa/warden/` are landing trains, not agent
worktrees: a stuck one may show `interactive rebase in progress` with unmerged paths. Confirm
whether its commit subject already landed on `origin/working`; if so, remove it with
`git worktree remove --force <path>`, then `git worktree prune`.

Publish branches: `publish/downloads-<stamp>` whose APK/version is older than
`server/downloads.json` is superseded; delete the local branch (and the origin branch if it
was pushed) once confirmed.

## 5. Clean up worktrees and branches

After landing/removing real work (or discarding superseded work), sweep:

```sh
perl scripts/worktree_gc.pl --trunk working --apply
```

It removes only worktrees that are not the primary/current one, whose work is on the trunk,
with no stash/open checkpoint, clean status, no process inside, and idle; it prunes dead
registrations and releases removed worktrees' claims. For a fresh worktree you want kept,
pass `--older-than`. Remove any remaining temp/warden worktree with
`git worktree remove --force <path>` and then `git worktree prune`.

After a branch lands, the lander releases its claim; remove the worktree and delete the
local branch (`git branch -D agent/<task>`) when it is fully landed.

## 6. Verify and report

- No stray tests/probes on this box or any other House machine from `remote_machine.pl list` (including hub, goujawn, laptop, table, phone; report any unreachable peer).
- Claim board: only intentional live claims; no stale teams; peasantry clean; names pruned.
- Worktrees: `worktree_gc.pl --trunk working` reports no `wip` except intentional work;
  no abandoned warden/old worktrees; landed branches merged on `origin/working`.
- Land verdict recorded for every branch you landed.
- `git status --porcelain` clean in the primary checkout and in any worktree you keep.
- Report what you stopped, expired, landed (branch + version), discarded as superseded, and
  removed, with `file:line` for any code/doc change and the gates/tests run.
