---
name: agent-write
description: Writing or patching a file in a JawnOS worktree through scripts/agent_write.pl when the editor's edit_file says "path not found" or write_file says "parent directory doesn't exist", or after any source write to get the tests, help topic and follow-ups that must change with it.
---

# Writing a worktree file

If the `jawnos_write` / `jawnos_patch` / `jawnos_cat` MCP tools are available (see
`docs/agent-write-mcp.md`), prefer them; otherwise use
`scripts/agent_write.pl` via terminal as documented below.

Before the first edit, claim the task and paths on the shared board (`jawnos_claim` with
`worktree` or `cwd`, or `perl scripts/agent_claim.pl claim --goal "..." --paths a,b`);
`jawnos_claims` / `perl scripts/agent_claim.pl list` shows who else is on what. When the checkout
has `scripts/agent_jobs.pl`, the claim links or creates a slice job and refuses a slice already
done or claimed by another agent; `agent_write.pl` refuses a changed write until this worktree's
claim is linked to a live slice (`.shots/` and gitignored files are exempt). Release the
claim when the work lands (`docs/AGENTS-concurrency.md`, "The claim board").

Zed's `edit_file` and `write_file` resolve through the project snapshot, which
excludes gitignored trees. A file under `.worktrees/<task>/` often answers
`Can't edit file: path not found` (or `Can't create file: parent directory
doesn't exist`), even though `read_file` works. Do not fall back to `cat > file`:
that bypasses the worktree guard and the syntax check. Use
`scripts/agent_write.pl` instead.

## Use it

Run it from the repo root or the worktree root. It accepts the path you already
used with `read_file` (`jawnos/.worktrees/<task>/...`), an absolute path, or a
path relative to the worktree it runs in. If the worktree predates the
script, invoke the primary checkout's copy (`perl ~/jawnos/scripts/agent_write.pl`);
it resolves the target from the repo, not from where the script lives.

Whole file (create or replace), content on stdin:

```sh
perl scripts/agent_write.pl jawnos/.worktrees/<task>/lib/JawnOS/Domain/Thing.pm <<'EOF'
package subs;
...
1;
EOF
```

Patch an existing file with a JSON list of hunks (`old` must match exactly once
unless the hunk sets `"all": true`; empty `new` deletes the matched text). After
a patch it prints each changed hunk with 3 lines of context and line numbers
(truncated to 60 lines / 4000 bytes), so you can see the result without opening
the file:

```sh
perl scripts/agent_write.pl --patch jawnos/.worktrees/<task>/lib/JawnOS/Domain/Thing.pm <<'JSON'
[{"old":"old text","new":"new text"}]
JSON
```

Append instead of replacing (cat-style), optionally in a programming language
(`python`, `perl`, `sh` or `bash`). `--lang` adds the language shebang to a new,
empty or replaced file and syntax-checks the whole result (`python3` ast.parse,
`perl -c`, `sh -n`, `bash -n`), and `--append` is refused together with
`--patch`, `--diff` and `--batch`:

```sh
perl scripts/agent_write.pl --append --lang python jawnos/.worktrees/<task>/scripts/foo.py <<'EOF'
print('more')
EOF
```

`--batch` entries accept `append` and `lang` too. On the MCP side,
`jawnos_cat mode:"read"` reads the file and is a survey read (never write
progress, never resets the survey budget); only a changed write/append resets it.

Several files in one all-or-nothing call with `--batch`: stdin is a JSON array
(or `{"files":[...]}`); each entry has `path` plus either `content` (whole
file) or `edits`/`patches` (hunk list). Every entry is resolved and computed
before anything is written; a bad entry writes nothing, and a syntax failure
restores every existing file and removes every new one. Output gives one result
line and bounded hunk context per file, deduped hints, and one union test run:

```sh
perl scripts/agent_write.pl --batch --test <<'JSON'
[
  {"path":"jawnos/.worktrees/<task>/lib/New.pm","content":"package New;\n1;\n"},
  {"path":"jawnos/.worktrees/<task>/lib/Thing.pm","edits":[{"old":"old","new":"new"}]}
]
JSON
```

Apply a standard unified diff (one hunk per `{old,new}`) to an existing file
with `--diff`; a bad or malformed hunk writes nothing:

```sh
perl scripts/agent_write.pl --diff jawnos/.worktrees/<task>/lib/Thing.pm <<'DIFF'
--- a/lib/Thing.pm
+++ b/lib/Thing.pm
@@ -10,3 +10,3 @@
 context
-old line
+new line
 context
DIFF
```

Add `--dry-run` to any single-file, `--patch`, `--batch` or `--diff` call to
validate and print a bounded unified diff per changed file without writing,
checking syntax or running tests:

```sh
perl scripts/agent_write.pl --dry-run --patch jawnos/.worktrees/<task>/lib/Thing.pm <<'JSON'
[{"old":"old text","new":"new text"}]
JSON
```

Guard against a stale write with `--expect-sha256 HEX`: when the target exists
its current sha256 must match HEX (case-insensitive) or nothing is written; a
missing file is refused. A guarded write prints `sha256: <new hex>` (unless
`--json`, where `files[].sha256` carries it) so a later call can chain on it.
Batch entries take `expect_sha256` with the same rule, and duplicate target
paths in one batch are refused:

```sh
perl scripts/agent_write.pl --expect-sha256 <hex> jawnos/.worktrees/<task>/lib/Thing.pm <<'EOF'
package Thing;
1;
EOF
perl scripts/agent_write.pl --batch <<'JSON'
[{"path":"jawnos/.worktrees/<task>/lib/Thing.pm","content":"...\n","expect_sha256":"<hex>"}]
JSON
```

`--test` runs the scoped tests after the write (the same gate-tier selection
listed in `tests:`, from `scripts/tests_for.pl --json --gate --files`; whole-tree
audits are deferred to promotion), printing `test: PASS (N file(s))`,
`test: FAIL (exit N)` with capped
failing lines, `test: none claimed (skipped)`, or `test: skipped (...)` when the
scripts are absent. A test failure exits non-zero but does **not** roll back the
file. `--no-check` skips the syntax check; `--no-hints` skips the post-write
lookups; `--no-warn` skips the claim-board and trunk-delta warnings. `--patch` and `--batch` are mutually exclusive.

`--json` prints exactly one JSON object to stdout and no human lines (stderr
stays quiet where practical, including refusals); `--quiet` drops hunk context
and the `tests:`/`help:`/`hint:` lines but keeps result lines, the `test:`
status line and the dry-run diff. `--json` overrides `--quiet`. A `--json
--test` failure exits non-zero with `ok:false`, `error:"scoped tests failed"`
and `test.status:"fail"`. A refusal is `{"ok":false,"error":"..."}` on stdout
with a non-zero exit; `diff` carries the dry-run diff text and is `null`
otherwise:

```json
{"ok":true,"files":[{"path":"lib/Thing.pm","display":"jawnos/.worktrees/task/lib/Thing.pm","rel":"lib/Thing.pm","new":false,"changed":true,"bytes":120,"sha256":"...","hunks":[{"start":10,"end":12}]}],"tests":["t/thing.t"],"help":["help::..."],"hints":[],"warnings":[],"test":null,"diff":null}
```

Every write, patch and dry run also reports `warning:` lines (and `warnings` in
JSON) before the write completes: another worktree's active claim board entry
on the file, with its claim id (`agent_claim.pl warn --paths <file>`), and an
old-worktree notice when the branch is already landed on `origin/working` or
the file changed on the trunk since the worktree base (listing the commits and
`git diff HEAD..origin/working -- <file>`). Warnings are advisory and do not
refuse the write; the writing worktree's own claim is ignored, as are stale
claims.

A heredoc is one terminal command. If the content is large, write it in parts:
create the file with the first part, then append with `--patch` hunks or a small
generator script.

## Preflight checks

Before any write (single, `--patch`, `--diff`, `--batch` and `--dry-run`,
all-or-nothing in a batch), the script refuses generated or protected targets
(jawncode `*_generated.pl` registries, `VERSION`, `docs/CHANGELOG.md`,
`.pio/` and `build/`) and high-confidence secret literals (private key headers,
AWS/Alibaba/GitHub/OpenAI-style tokens) in changed content; it names the secret
kind and line but never echoes the value. After a write it adds `hint:` lines
for new core labels missing from the `perl/language/*.pl` catalogs, for
non-fixture email or phone contacts added (`AGENTS.md` fixtures rule), and for
jawncode changes the exact `perl scripts/jawncode_emit_registry.pl ... --guard`
command.

## What it does

- Resolves the path inside the repo or any registered worktree, strips a
  `jawnos/` or `.worktrees/` prefix the way the editor names files, and refuses
  paths that climb out or hit protected files (`.git`, `.secrets`, `config.json`,
  `database/jawnos.db`, `.shots/ticket.txt`).
- Refuses a tracked source write in the primary checkout (worktrees only;
  `.shots/` and gitignored files are exempt) and names the worktree command.
- Locks every target file with a cross-process `flock` under
  `<git-common-dir>/jawnos-agent-write-locks/` before reading it and holds the
  lock through the write and syntax check, so concurrent edits to the same file
  serialize instead of racing. Batch calls lock all targets in sorted order.
- Writes atomically (temp file + rename), preserves the file mode, refuses a
  symlink destination, and creates missing parent directories.
- Checks `.pm`/`.pl`/`.t` with `perl -Ilib -c` and `.json` with a JSON parse;
  a broken write is restored (or removed if new) and exits non-zero.
- Prints `tests:` from `scripts/tests_for.pl --json --gate --files` (the gate
  tier; up to 20 shown), `help:` from
  `scripts/where.pl <path>`, and path-specific `hint:` lines (name maps, help
  topic, jawncode, language, icons, firmware, new-file test claim,
  unmapped/deferred selection notes). A prose write (`docs/`, `*.md`, a skill
  file) still asks `tests_for.pl` (tests do claim docs) but skips `where.pl`,
  since no help topic's template is prose; a `.shots/` scratch write asks
  neither.
- Runs `scripts/agent_claim.pl write-guard` once per worktree for a batch: the
  guard checks the worktree's claim and its linked slice job, not the file.
- Prints `warning:` lines (also `warnings` in `--json`) from the claim board
  (`scripts/agent_claim.pl warn --paths <file> --worktree <root>`): another
  worktree's active claim on the file, naming its claim id and the message
  command; the writing worktree's own claim and stale claims are ignored. It
  also warns when the worktree is already landed on `origin/working` or the
  file changed on the trunk since the worktree base, naming the commits and
  `git diff HEAD..origin/working -- <file>`. Warnings are advisory and the
  write still completes; `--no-hints` skips the post-write lookups, not these
  warnings. `--no-warn` (MCP: `no_warn: true`) skips both the claim warning and
  the trunk-delta warning. For the trunk delta without editing, run
  `perl scripts/worktree_delta.pl [PATH ...] [--worktree DIR] [--diff] [--json]`:
  it reports the worktree, branch, HEAD, base, trunk and landed state, the
  commits that changed each path (or every changed file and trunk commit with
  no path), and with `--diff` the unified diff.

## Delegating to a subagent

If the `spawn_agent` tool is available, hand one self-contained investigation
or scoped edit to a subagent instead of reading a wide tree in the main thread:
`{"task":"...","scope":"read"}` (the default) reads, searches and runs
checks; `{"scope":"write","paths":["jawnos/.worktrees/<task>/lib/..."]}` also
lets it write or patch inside those paths. Pass your own model as `model`
unless the user asked for another; omitting it uses the Coding agent's
configured model. A subagent starts with none of this
thread's history, so put exact paths, symbols, constraints and the output
format in `task`. It cannot spawn another agent, commit, push or restart. Run
independent tasks as parallel `spawn_agent` calls on disjoint paths, then
review and commit in the main thread.

## After the write

- Add or update the test and the app's help topic in the **same commit** as the
  behaviour change (`AGENTS.md`, Tests/Help rules). Run the returned tests with
  `perl scripts/run_tests.pl --jobs 2 <tests>` (or pass `--test`) before the
  commit, then release the claim and `perl scripts/land_enqueue.pl --trunk working --wait` from the
  worktree.
- Do not edit the indexes (`run/code_index.db`, `run/semantic_index.json`): the
  code index follows the landed trunk (`code_index_due`) and the semantic index
  follows live help on its slow-loop tick. Use `read` by symbol, `semantic` and
  `where.pl` for live lookups while the worktree is unlanded.
