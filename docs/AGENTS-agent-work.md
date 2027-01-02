# Agent work (moved from AGENTS.md)

Read this for a long or risky task: context size, payloads, delegation, checkpoints.

## Crash-resilient agent work

The Zed panel retains every byte it is shown and can grow the editor into the GBs; zram + earlyoom turn
that into a slow patch instead of a frozen machine. Protect the work, not the chat:

- **One thread = one task**, closed when done; fresh thread when the task changes or an approach fails —
  long history degrades answers as well as memory. Keep output small (`grep`/`sed -n`, `read_file`
  ranges, `--quiet`, `cmd > /tmp/x.log 2>&1; tail -40`), never a whole 1 MB file for a pointed question.
- **Split large files — a `413 payload too large` means the request was the problem, not the tool.**
  Never retry it unchanged. Read source/JSON/logs by line range or with `sed -n`; read a log by its
  tail. Never pull a raw screenshot, PDF, audio or video into context: downscale first
  (`magick in.png -resize 1024x1024\> -quality 82 /tmp/small.webp` — aim under ~150 KB), then look at the
  small one. The MCP `jawnos_media` tool and the Coding agent's `media` verb inspect images, audio,
  video, PDF/office documents, archives and other binary files directly (metadata, a downscaled WebP or
  video contact sheet, Vision, OCR, transcription, extracted text) and keep the raw bytes out of context;
  `jawnos_read`/`read` refuse binary files and point there. **Write screenshots as WebP, not PNG:** a WebP capture is typically 3–10× smaller than the
  same PNG and the image reader accepts it, so it is far less likely to hit the payload limit; prefer
  `.webp` for every `.shots` capture you create. A capture PNG is 0.2–2.7 MB and its base64 is larger
  still; that is what a 413 is made of. For a
  large write, generate it with a script (`write_file`/heredoc in sections), not by echoing the whole
  body through the model. If an HTTP upload answers 413, send one file per request or in parts. Compress,
  crop and thumbnail as its own step (see `scripts/gallery/`), then inspect the contact sheet.
- **Delegate** builds, test suites, `logcat` and repo-wide searches to a sub-agent returning finding +
  `file:line` + reproduce command, no raw logs. **A subagent starts with none of this thread's
  history** — a brief must carry the exact paths/symbols already known, the constraints and the
  required output format; "continue what we discussed" makes it re-search and costs more than it
  saves (skill `subagent-brief`). **A task with several independent parts may run as sub-agents in
  parallel** — one per part, each with a disjoint write set (or read-only), given the context it needs
  and returning what changed, `file:line` and how it was verified. Main thread keeps the plan, the
  review and the commit; sub-agent writes go through the task's worktree, and the edits stay in the
  main thread when the parts touch the same files.
- **Checkpoint** each step in `.shots/AGENT-CHECKPOINT.md` (goal, done + paths, next action, last commit)
  and **commit** it (`git add -p`, `v<version> - <summary>`). The cross-worktree equivalent is the
  claim board: claim the goal and paths before the first edit (`jawnos_claim` MCP with `worktree` or
  `cwd`, or `perl scripts/agent_claim.pl claim --goal "..." --paths a,b`), see who else is on what
  with `jawnos_claims` / `list`, and release it when the work lands (`docs/AGENTS-concurrency.md`;
  the lander and `worktree_gc` release a removed worktree automatically). After a crash start a *fresh* thread that
  reads it first; delete it when the task is done. While it is open the lander keeps your
  worktree and the `.shots/` beside it across a landing, so a task that lands a first piece and
  goes on does not lose its screenshots or probes. **A checkpoint write is gitignored scratch and
  resets neither the MCP nor the Coding survey budget** — only a changed write to a
  tracked or new file (a new file in a worktree counts) or a successful `git commit`
  run through `jawnos_run` does; use it to survive a crash, not to buy another survey turn. A thread also has a lifetime
  cap across writes (Configure → Plat → Coding's Turns per run and Minutes per run; four times the hard limit);
  past it a write no longer reopens reads, and a fresh thread is the answer.
- **The checkpoint file may be shared.** More than one agent can be writing `.shots/AGENT-CHECKPOINT.md`
  at the same time, so **identify yourself** — put an agent id/model and a timestamp on your section,
  re-read before you write, and only replace your own entry. Never overwrite another agent's section or
  delete the file while someone else's work is still in it; if you are unsure who owns a line, leave it.
- **Leave the tool, not the ticket.** A probe you had to build in `.shots/` and would want again belongs
  in `scripts/tools/`, with a row in its `README.md`. Make it argument-driven (a PID, host, port, MAC or
  file the call provides), keep the default read-only, and leave out anything that identifies the house:
  a ticket URL, token, cookie, phone number, MAC, signatorial, person's path, fixture row or timestamp.
  `.shots/` is gitignored scratch — the shelf is what another machine inherits. `perl scripts/where.pl
  --tools` lists it and `perl scripts/where.pl cpuspy` prints a tool's catalog row, so write the row for
  the next agent, not for yourself.

## Token economy

Work a multi-step request as a short checklist: one change → its scoped test → report `file:line` +
result → next, and keep going without asking permission for steps the person already asked for
(skill `small-steps`). The bill is generated text, not stored context. **Ask for the hunk**, and for the range
(`where.pl --outline`, `--body`) rather than the file; a change is a patch, not a whole-file rewrite.
**Keep the prefix stable**
(caching only pays when the top of the context does not move); **one thread plus narrow sub-agents**
returning `file:line`, never raw logs; **cap the loop** — plan → approve → execute, paste the failing
lines, `sed -n` a range instead of reading the file; before a commit run the scoped picker
(`perl scripts/tests_for.pl --staged --run`, or `scripts/tools/test-suite.sh`), not the full suite, and
paste the failing lines rather than re-running the suite. **Ask the locator, not the map:**
`jawnos_where` (`perl scripts/where.pl <name>`; Coding agent `locate`) for a known name,
`jawnos_semantic` (`perl scripts/code_index.pl --query "<words>"`; Coding agent `semantic`) when you
cannot name it; `--tech <app>` prints the technical brief; `--tools` lists the shareable probes.
A bare word that is the last segment of 2-5 packages prints the nearby-package
leads beside a non-Perl declaration (`struct Engine`) instead of answering with
that declaration alone; a qualified name or a unique package still gets the
declaration alone.
A bare-identifier grep (CamelCase or snake_case) bounces once until the locator answers that name,
in every access mode, and the Coding agent's first grep waits for locate or semantic; the Zed/MCP
`jawnos_grep` and a shell `rg`/`grep` of a bare name inside `jawnos_run` apply the same bounce.
Search files with `jawnos_grep` rather than shell grep. Prefer the MCP/harness tools over shelling out; when an agent runs a script directly, set
`JAWNOS_AGENT=<agent-name>` so the lookup ledger records agent rather than human. The four local agents
(Guide, Coding, Evaluation, Pen), the creative apps and how a new app is added: `docs/AGENTS-agents.md`.
