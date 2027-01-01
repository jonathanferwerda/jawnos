---
name: subagent-brief
description: How to brief a spawned subagent or a parallel batch — a subagent cannot see this thread, so give exact paths, constraints, a disjoint write set and the required output format. Use before calling spawn_agent.
---

# Briefing a subagent

A subagent starts with none of this thread's history. A prompt that says "continue what we
discussed" or "fix the thing" makes it re-search the codebase and spend the tokens the delegation
was meant to save. Every spawn prompt must be self-contained:

- **Goal** in one or two sentences, with the expected output format (for example "return findings
  as `path:line — why`", or "return the changed files, `file:line` and the test result").
- **Exact paths and symbols** already known: paste them. Name the locator (`jawnos_where` /
  `jawnos_semantic` for MCP agents, Coding agent `locate` / `semantic`, or `where.pl` /
  `code_index.pl` for a plain shell) for anything else instead of asking it to grep the tree.
- **Constraints**: the worktree path, read-only vs allowed writes, a disjoint write set (no two
  parallel tasks touch the same file), the tests to run, a free `t/NNNN` test-file number
  reserved for the work (two parallel tasks once picked the same one — feedback `00000005`),
  and what not to touch.
- **Verification**: the command it should run and what to report (the pass/fail line only, never
  raw logs).
- **Same model**: pass your own model's display name or `provider:model` id as `model`
  unless the user asked for a different one. The house catalogue resolves the display name;
  omitting it uses the Coding agent's configured model.
- **Bounded nesting**: a subagent may start a nested subagent (MCP `spawn` action or
al Coding agent `agent` verb) up to three levels below the calling agent and at
  most twelve spawns in one nested tree; a read-scope subagent may not start a
  write-scope one, and nested write paths stay inside the parent's allowed paths.
- **The parent owns the claim**: claim the task and paths before spawning (`jawnos_claim`, or
  `agent_claim.pl claim`), and give the subagent the claim id and its disjoint paths. A subagent
  does not claim or release; it may read the board with `jawnos_claims` (list or check). Release
  the claim when the parent's work lands.

When several tasks are independent, emit all `spawn_agent` calls in one message so they run in
parallel; keep dependent tasks sequential in the main thread. Do not delegate work you can finish in
one or two tool calls, and do not duplicate a subagent's read in the main thread. The main thread
keeps the plan, the review and the commit.
