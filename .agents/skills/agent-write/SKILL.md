---
name: agent-write
description: Writing or patching a file in a JawnOS worktree through scripts/agent_write.pl when the editor's edit_file says "path not found" or write_file says "parent directory doesn't exist", or after any source write to get the tests, help topic and follow-ups that must change with it.
---

# Writing a worktree file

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
unless the hunk sets `"all": true`; empty `new` deletes the matched text):

```sh
perl scripts/agent_write.pl --patch jawnos/.worktrees/<task>/lib/JawnOS/Domain/Thing.pm <<'JSON'
[{"old":"old text","new":"new text"}]
JSON
```

A heredoc is one terminal command. If the content is large, write it in parts:
create the file with the first part, then append with `--patch` hunks or a small
generator script. `--no-check` skips the syntax check; `--no-hints` skips the
post-write lookups.

## What it does

- Resolves the path inside the repo or any registered worktree, strips a
  `jawnos/` or `.worktrees/` prefix the way the editor names files, and refuses
  paths that climb out or hit protected files (`.git`, `.secrets`, `config.json`,
  `database/jawnos.db`, `.shots/ticket.txt`).
- Refuses a tracked source write in the primary checkout (worktrees only;
  `.shots/` and gitignored files are exempt) and names the worktree command.
- Writes atomically (temp file + rename), preserves the file mode, refuses a
  symlink destination, and creates missing parent directories.
- Checks `.pm`/`.pl`/`.t` with `perl -Ilib -c` and `.json` with a JSON parse;
  a broken write is restored (or removed if new) and exits non-zero.
- Prints `tests:` from `scripts/tests_for.pl --list-for`, `help:` from
  `scripts/where.pl <path>`, and path-specific `hint:` lines (name maps, help
  topic, jawncode, language, icons, firmware, new-file test claim).

## After the write

- Add or update the test and the app's help topic in the **same commit** as the
  behaviour change (`AGENTS.md`, Tests/Help rules). Run the returned tests with
  `perl scripts/run_tests.pl --jobs 2 <tests>` before the commit, then
  `perl scripts/land_enqueue.pl --trunk working --wait` from the worktree.
- Do not edit the indexes (`run/code_index.db`, `run/semantic_index.json`): the
  code index follows the landed trunk (`code_index_due`) and the semantic index
  follows live help on its slow-loop tick. Use `read` by symbol, `semantic` and
  `where.pl` for live lookups while the worktree is unlanded.
