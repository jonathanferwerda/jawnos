---
name: small-steps
description: How to execute any multi-step build or fix request in this repo — turn it into a short checklist, make one small change, run the tests that observe it, report file:line + test result, and keep going without asking. Use whenever the person asks you to implement or fix something.
---

# Working a build request in small steps

A big spec typed in one message is the wrong unit of work for a fast model: it loses the tail, edits
too much at once, and reports without proving. Work the same request as a short checklist of small
steps, one at a time:

1. **Turn the ask into a checklist** (3-7 items), each with a file or symbol you can name. If a
   needed name or app fact is unknown, ask the locator first (`jawnos_where` / `jawnos_semantic` /
   `jawnos_help` through the MCP server; Coding agent `locate` / `semantic` / `help`; otherwise
   `where.pl` / `code_index.pl --query`) before planning; never design around a guess.
2. **Do one step**: read the narrow range (`jawnos_focus` for a large file when the MCP server is
   available, else `jawnos_read` or `read_file` with start/end, `jawnos_where --body` /
   `where.pl --body`, an outline), make the smallest edit, and keep unrelated cleanup out.
3. **Verify it before moving on**: ask `jawnos_tests` (MCP) with the changed paths, `cwd` for the
   worktree and `run:true`, or `perl scripts/tests_for.pl --files <changed> --run` /
   `perl scripts/run_tests.pl --jobs 2 <tests>`, or `perl -c` for a pure syntax check. A
   behaviour change adds or updates its `# tests-for:` test in the same step.
4. **Report compactly**: what changed by area with `file:line`, the test command → result, and the
   next step. Quote only failing lines or the decision hunk — never a whole file or a diff dump.
5. **Keep going on your own** through the checklist until it is done. Stop only for real ambiguity,
   a risky or irreversible action, or 3 failed lookups (RULE 1). Do not ask permission for each step
   the person already asked for.

Don't re-read files you just wrote, batch a multi-part spec into one giant rewrite, or claim a step
works without running its test. Work in the task's worktree; claim the task before the first edit
(`jawnos_claim` with `worktree` or `cwd`, or `perl scripts/agent_claim.pl claim --goal "..." --paths a,b`),
read the board with `jawnos_claims` / `list` when another agent may be on the same files, release
the claim when the work lands, and land once through the queue when done (`AGENTS.md`, "Many agents
at once"; `docs/AGENTS-concurrency.md`).

## Example shape

Ask: "add a Reset row to the right-click menu and make it clear the filter".

- Menu row in the JS index/parts → its test.
- Handler/route → its test.
- Translation key(s) and help topic if the UI words change → `t/11`/label test.
- Run the scoped tests, report `file:line` + pass line, then land.
