# Purging published personal data from git history

The current-tree scrub is a separate change. This is the plan for the history already on GitHub:
every past commit still contains the values the current tree no longer does. It is destructive,
changes every commit id after the first edit, and **the owner runs it**. Agents do not force-push,
rewrite history, or land across a rewritten base. The literal values live only in a local expressions
file — **never write one into this document, a test, a commit message, or any tracked file**.

## 1. Preconditions

1. **Back up the old history.** Full mirror clone outside the tree, plus a second copy on another disk or host:

   ```sh
   git clone --mirror https://github.com/OWNER/REPO.git /backup/REPO-pre-scrub.git
   ```

2. **Freeze every writer.** Stop the other agents; pause the landing queue and its timers; let in-flight tickets finish or cancel them. No pushes, landings, or worktree creation until the force-push is done — one stale push puts the old objects straight back.
3. **Make the expressions file.** Keep it outside the worktree or in the git common dir (in a linked worktree `.git` is a file, not a directory):

   ```sh
   gitdir=$(git rev-parse --git-common-dir)   # e.g. /path/to/primary/.git
   # create $gitdir/filter-repo-sensitive.txt; never add, never commit; chmod 600
   ```

   One rule per line, `literal==>replacement`. Source the literals from the current-tree scrub diff and the private notes. Cover spacing, punctuation, URL-encoded variants, and the whole value, not a prefix. A bare literal with no `==>` becomes `***REMOVED***`; an empty right side deletes it.
4. **Install the tool and work in a mirror clone.** `git-filter-repo` is not installed on this box: `apt install git-filter-repo` (or `pip install git-filter-repo`). The live checkout has ~30 linked worktrees sharing one object store, so rewriting in place strands all of them.

## 2. Enumerate before rewriting

For each literal, count commits that ever contained it and find the files:

```sh
git log -S'<value>' --all --oneline | wc -l   # drop | wc -l to list them
git rev-list --all | xargs -n 100 git grep -n -I -e '<value>'
```

Use `-G'<regex>'` instead of `-S` when the value has variants. `--replace-text` does not rewrite binary blobs; check seed paths with `git log --all --oneline -- <path>` and remove them by path if needed. Record every literal and its hit count — that list is the acceptance test in §6. Confirm the current tree is clean; a dirty tree gets rewritten into the new history:

```sh
git grep -n -I -e '<value>' HEAD        # expect no output
git status --short                      # expect no uncommitted sensitive values
```

## 3. The rewrite

`--replace-text` rewrites blob contents and keeps the tree shape:

```sh
git clone --mirror https://github.com/OWNER/REPO.git /tmp/REPO-rewrite.git
cd /tmp/REPO-rewrite.git
git filter-repo --force --replace-text /path/to/filter-repo-sensitive.txt
```

`--force` is required because a mirror clone is not "fresh" in filter-repo's sense. filter-repo removes `origin` when it finishes; re-add it before pushing.

If a whole file or directory must disappear, run a second pass (or add `--invert-paths` to the first):

```sh
git filter-repo --force --invert-paths --path <path-to-drop> --path <another-path-to-drop>
```

After each pass, repeat the §2 greps; `git log -S` must return nothing.

Commit author and committer identity is personal data in every commit. Decide whether to keep it (§8); if not, pass a mailmap in the same pass:

```sh
git filter-repo --force --mailmap /path/to/private.mailmap --replace-text /path/to/filter-repo-sensitive.txt
```

## 4. Scope of the rewrite

- filter-repo rewrites every ref by default — all local branches and tags; do not narrow it with `--refs`. This repo has 18 tags (`nightly-pre-*`, `releases`); tags are refs and change too.
- Remote-tracking refs, notes, and stashes are separate. Drop stashes instead of rewriting them; carry no `refs/original` or `refs/replace` into the new history.
- Worktrees and other clones keep the old objects. A linked worktree's `HEAD` keeps its commit alive after the primary repo is cleaned; remove and recreate every worktree.
- The backup mirror and any QA/CI cache keep the old history by design. Treat them as private and plan their destruction.

## 5. Force-push coordination

Only after the mirror passes §2 and the owner has the backup:

```sh
cd /tmp/REPO-rewrite.git
git remote add origin https://github.com/OWNER/REPO.git
git push --force --mirror origin
```

`--mirror` updates `main`, `testing`, `working`, every `agent/*` branch, and every tag, and **deletes remote refs the mirror does not have**. Confirm the mirror holds every ref you intend to keep. If branch protection blocks force-pushes, lift it for this push and restore it immediately.

The pre-push hook (`.githooks/pre-push`, enabled with `core.hooksPath .githooks`) blocks `refs/heads/main` and `refs/heads/testing` unless `JAWNOS_LAND_PROMOTE=1` or `JAWNOS_OWNER_HAND_LAND=1` is set, and also runs the parse guard, help audit, and full suite. A mirror clone has no hooks installed; a push from a normal clone needs the owner flag or `--no-verify`. For this one push `--no-verify` is acceptable: the content is the already-tested tree minus the redactions — say so in the handoff.

`land_promote.pl` fast-forwards `testing` to `working` and `main` to `testing`, and `agent_land.pl` rebases and bumps `VERSION` on the current tip. After a rewrite both see a different history: pause the queue, empty in-flight tickets, recreate `testing` from the new `main`, and rebase or recreate every agent branch onto the new `working` before landing resumes. Never enqueue a branch that still contains the old base. The owner performs the force-push; agents must not run these commands by hand.

## 6. After the rewrite

Every clone — this machine and every worktree — must discard the old objects:

```sh
git fetch --prune --all
git reset --hard origin/working          # or origin/main on a stable checkout
git stash clear
git worktree prune                        # after removing each old worktree
git reflog expire --expire=now --all
git gc --prune=now --aggressive
```

Verify on a **fresh clone** and on this machine:

```sh
git log -S'<value>' --all --oneline                            # expect nothing
git rev-list --all | xargs -n 100 git grep -n -I -e '<value>'  # expect nothing
```

Old objects survive in reflogs until the expire and gc; deleting a branch or worktree alone is not enough. Recreate worktrees from the new `working`, not the old checkout, and rerun the scoped tests.

## 7. Residual risk

A force-push does not erase GitHub's cached views of the old commits. Permalinks, the commit API, `raw.githubusercontent.com`, GitHub search, and third-party caches can keep serving old content. File a GitHub Support request to purge cached views and stale commit pages, including the old commit ids from the backup. Forks are outside your control — there are none today, but treat any future fork as a copy of the old history. Search-engine and archive caches lag or ignore `robots.txt`; request removal where possible and expect some copies to remain. CI logs, package registries, release assets, and downloaded tarballs may also hold old content.

**Assume the phone numbers are permanently public.** Changing them or warning the people who own them is more reliable than any history rewrite. The same applies to any value that was on the public internet for a meaningful period.

## 8. What this change fixed, and what still needs a decision

Already handled by the current-tree scrub (categories only):

- Personal phone numbers in test fixtures and demo data (for example, the `t/310-*` cases).
- The home city and coordinates in the demo seeds.
- A real LAN scanner address in test fixtures.
- Third-party names in fixtures and documentation.
- The device name in fixtures.
- Confirmed never tracked: `.secrets/`, `.shots/`, `config.json`, `database/*.db`, logs, and `docs/AGENTS-notes.md`. Only `database/initial.enc` was ever tracked, and it is a non-personal factory seed.

Still needs the owner's decision:

- **Author identity.** The author's own name and email are in `LICENSE`, packaging metadata, and the author/committer fields of every commit. Keep them (the name is already public) or rewrite them with `--mailmap`. This is separate from the phone/name scrub but changes every commit id either way.
- **The default map view.** The functional default OSM bbox still points at the home region. Change the default (and its tests) or keep it as a generic default.
- **Tags, releases, and assets.** Whether the historical `nightly-pre-*` tags and release assets are kept, rewritten, or dropped. They are refs; decide before the force-push. Check uploaded assets too — history rewriting does not touch them.
- **Notification and rotation.** Whether to tell the affected people, change the phone numbers, and how long to keep the pre-scrub mirror before destroying it.
