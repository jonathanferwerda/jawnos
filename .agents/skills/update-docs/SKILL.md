---
name: update-docs
description: Use whenever you read a doc while working, or change code, an app, a route, the engine, firmware, settings, a test or a release that a document in docs/, AGENTS.md, README.md, a help topic or docs/app-release-notes.md describes. That doc is part of the change and must be updated in the same commit before landing.
---

# Keep the docs current

A document is part of the feature it describes. If you read a doc to find your way and then change
the behaviour it describes, leaving the doc behind is an incomplete change; the next agent will read
the stale version and make a wrong plan. Do these steps in the same worktree and the same commit as
the code.

1. **Note every doc you read** for the task (design note, roadmap, handoff, app guide, skill). Those
   are the first candidates to update, even if the change is small.
2. **Find the docs that mention the change mechanically:**
   - `perl scripts/docs_for_change.pl --staged` (or pass paths; `--worktree` for unstaged files)
     prints every `docs/*.md`, `AGENTS.md` and `README.md` line that names a changed path, its
     basename or a CamelCase/underscore symbol stem.
   - **The gate:** `perl scripts/docs_gate.pl --staged` (or `--worktree`, `--range A..B`) enforces
     it on tighter keys: a changed source path named by a tracked doc fails unless one of those
     docs changed in the same change set. If a doc mention is a locator/inventory rather than a
     behaviour contract, record a one-line reason in `scripts/docs_gate_accepted.json`
     (`"path": "why"`). `land_enqueue.pl`, `land_coordinator.pl` and `agent_land.pl` run the same
     gate on the branch's commit range; a refusal names the changed path and the docs that mention it.
   - Search the feature words/symbols too (`jawnos_grep` / `where.pl` / `rg` for literal phrases):
     a doc often describes a screen or route by name and never repeats the filename.
   - `docs/roadmap.md` §"Where the roadmaps meet" names the **single home** for each area; update
     that document, not a second copy of the decision.
3. **Update in the same commit**, at the exact place the old fact lives:
   - `**Updated:**`/`**Status:**` date and the measured/verified facts with dates and machines;
   - `file:line` anchors and `tests:` names that moved;
   - "Next"/open items: remove what landed, add what is actually next;
   - a stale claim anywhere the change contradicts it (fix drift beyond the task or name it in the
     commit).
4. **The companion docs have their own rules:**
   - UI words/controls: update the app's help topic (`perl/help/topics_*.pl`, `t/11-help.t`) in the
     same commit (`docs/help-workflow.md`).
   - An APK release: add a dated section at the top of `docs/app-release-notes.md` for the build;
     the engine/feature doc records the build number too.
   - A design/handoff doc with a `Next` list: update the status line and the next list, not only the
     paragraph you touched.
   - New core labels or renamed controls: `docs/AGENTS-translation.md` and `perl/language/*.pl`.
5. **Guard the docs you changed.** If a test or test header pins the doc (`# tests-for:` /
   `like($doc, ...)` — e.g. `t/2101-jawn-ui-engine.t`), update that assertion in the same commit.
   Run the scoped tests: `perl scripts/tests_for.pl --staged --run` (or `jawnos_tests` in the
   worktree).
6. **Docs-only landing** still goes through a worktree, commit and
   `perl scripts/land_enqueue.pl --trunk working --wait`; it skips the suite. Never edit a doc in
   the primary checkout.

If you cannot find the doc that owns a behaviour after checking the single-home table, the change is
not finished: ask the locator (`jawnos_semantic` / `where.pl`) or name the gap in the commit.
