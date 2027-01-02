# Agent-write and privacy-read MCP server

Zed's native `edit_file` and `write_file` tools resolve through the project
snapshot, which excludes gitignored trees, and Zed has no pre-write hook that
could reroute them through `scripts/agent_write.pl`. The read tools have the
same problem: native `read_file`, `grep` and `terminal` would hand source code
to the model unfiltered. The closest deterministic setup is a small stdio MCP
server that exposes the worktree-aware write path plus filtered read tools, and
an agent profile that disables the native file and terminal tools.

## What the server offers

`scripts/agent_write_mcp.pl` is a standalone, line-delimited JSON-RPC 2.0
server over stdin/stdout (UTF-8). It needs only core Perl modules for the write/read/locator paths;
`jawnos_fetch` additionally requires `Mojo::UserAgent`/`Mojo::DOM` lazily
and fails with a plain message where they are absent; `jawnos_time` reads
the live DB setting through DBI when available and otherwise falls back to the
house's Eastern default. It runs
`scripts/agent_write.pl` next to itself with `IPC::Open3` (list form, no
shell), always passing `--json` and cwd = the repo root above `scripts/`. `spawn_agent` tool runs `scripts/agent_subagent.pl --serve` as a persistent
model bridge per subagent, so the house boots once for the whole subagent
rather than once per turn; finished bridges stay in a small idle pool and are
reused by the next subagent (idle ones age out after two minutes).
`jawnos_semantic` and `jawnos_focus` share one lazily started
`scripts/code_index.pl --serve` worker on a unix socket, so a query does not
pay the JawnOS boot either, and the worker answers a repeated query from a
short (30 s) TTL cache. `jawnos_where`, symbolic `jawnos_read` and
`jawnos_help` use persistent `scripts/where.pl --serve` and
`scripts/agent_help.pl --serve` workers on the same socket protocol; the help
worker loads the tree's schema, routes, test headers and topics once and
compiles its `tests-for:` globs once, and the locator worker keeps its walked
file lists and parsed help topics in a per-checkout Storable cache under
`<git-common-dir>/jawnos-cache/where-<sha1(root)>.sto`, validating each source
list against its directories' mtime:size signatures per request (a file added,
removed or renamed is seen; the list holds paths only, so a content edit does
not change it, and the help-topic cache is keyed by each topic file's
mtime:size so its line numbers stay current) and caches slurped files by mtime.
A locator miss prefilters candidate files with
`git grep --untracked --exclude-standard -l -z -F` over the scanned trees
(`lib`, `perl`, `scripts`, `t`, `public/js`, `templates`, the firmware, engine,
`src`, `app` and `android` trees) when the tree is a checkout, so ignored build
output and worktrees are never searched, and falls back to the full scan when
git cannot answer. `tests_for.pl` reads only the 40-line test headers for globs
and resolves body mentions with git grep for a small change or one pass over the
test bodies for a bulk change; its parsed header index is cached in
`<git-common-dir>/jawnos-cache/tests-for-<sha1(root)>.sto`, keyed by each
`t/*.t` file's stat signature and by a SHA-1 of the script's own source, so a
changed or new test rebuilds it and any edit to the parser invalidates it (a
tree without git reads the headers as before). Both caches are keyed to their
script's source and their retrieved data is checked to be plain (hashes,
arrays and scalars only) before use; the
code index reads chunk metadata before fetching vectors only for the ranked
candidates. A script
that does not bind a socket (a fixture stub or a missing file) falls back to
the one-shot subprocess for the rest of the session. After `initialize` the
server starts these workers in the background so the first call does not pay
their boot.

Use the dedicated lookup tools rather than shelling out: `jawnos_where` before grepping for a
name, route, help topic or file, and `jawnos_semantic` first for a change described in plain
words. They run the same `scripts/where.pl` and `scripts/code_index.pl` indexes, filter the
output and record the agent caller in the lookup ledgers. Use `jawnos_grep` for file searches
(including literals and comments) instead of rg or grep inside `jawnos_run`, and do not call
`scripts/where.pl` or `scripts/code_index.pl` through `jawnos_run`.
A `jawnos_grep` pattern that is a bare identifier (an uppercase or underscore name, CamelCase
or snake_case) is refused once, unexecuted, until `jawnos_where` has answered that name; a resend
then runs, so a true literal costs one bounce and is never blocked for long. A shell grep or rg
of a bare identifier inside `jawnos_run` bounces the same way, with its own once-flag so a bounced
`jawnos_grep` does not unlock the shell route. A zero-match grep names the next tool in its
answer (the locator for a name, `jawnos_semantic` for a phrase). The
server keeps the answered names per process, so the rule holds across calls without changing the
cached `tools/list` schema.
The server's `initialize` response carries the same instruction, and it sets
`JAWNOS_AGENT=mcp:<env>` on child processes (or `mcp:<env>/<scope>` for a `jawnos_run`
command that carries the thread's privacy scope) so `where_calls` and `code_index_calls` record
the agent rather than a person. `<env>` is the canonical environment hosting the MCP session:
`zed`, `opencode`, `command-code`, `coding-agent`, or a lowercased client name (for example
`mcp:zed`, `mcp:opencode`, `mcp:command-code`, `mcp:coding-agent`, `mcp:zed-test`). The
`initialize` `clientInfo.name` wins, folding known aliases (`Zed`/`zed`, `OpenCode`,
`CommandCode`/`command-code`, `coding-agent`) to one spelling; when the client sends none, the
server reads its process ancestry and host markers (`OPENCODE_*`, `COMMANDCODE_*`/`COMMAND_CODE_*`,
a `coding-agent` `JAWNOS_AGENT`, `ZED_*`), then falls back to `mcp`. An inherited `JAWNOS_AGENT`
from the launching shell never overrides the session's own label, so a nested tool or test cannot
look like the outer agent. The server also returns `origin` (`agent`, `human`, `system`, `other`)
in each ledger row's context; a direct script run from a shell still inherits `JAWNOS_AGENT` when
the wrapper sets it.

Tools:

- `jawnos_write` — arguments `path` (required), `content` (required), optional
  `lang` (`python`, `perl`, `sh`, `bash`), `test`, `dry_run`, `expect_sha256`,
  `no_warn`. Writes a whole file exactly like `agent_write.pl PATH` with content
  on stdin. `lang` adds that language's shebang to a new or replaced file and
  syntax-checks it with the language's own checker. The result carries `warnings`
  when the claim board shows another worktree on the file (naming its claim id)
  or when the worktree is already landed or the file changed on the trunk since
  its base; `no_warn: true` skips them.
- `jawnos_patch` — arguments `path` (required), plus exactly one of `edits`
  (non-empty array of `{old, new, all?}`) or `diff` (non-empty unified diff
  string), plus optional `lang`, `test`, `dry_run`, `expect_sha256`, `no_warn`.
  Patches an existing file like `--patch` / `--diff`; it carries the same
  `warnings` as `jawnos_write`.
- `jawnos_cat` — arguments `path` (required), optional `content`, `mode`
  (`read` reads the whole file or an `offset`/`limit`/`max_bytes` range like
  `jawnos_read` and is a survey read that never counts as write progress; `write`
  replaces the file; `append` adds content to its end like `cat >>`; the default
  is `append` when `content` is given and `read` otherwise), `lang` (`python`,
  `perl`, `sh`, `bash`; inferred from a `.py`/`.pl`/`.sh`/`.bash` path when
  omitted for write/append), `test`, `dry_run`, `expect_sha256`, `no_warn`. For
  write/append it runs `agent_write.pl --append --lang LANG`: `lang` adds the
  language shebang to a new, empty or replaced file and syntax-checks the whole
  result (`python3` `ast.parse`, `perl -c`, `sh -n`, `bash -n`). It carries the
  same `warnings` as `jawnos_write`, and a changed or newly created tracked file
  counts as write progress for the survey budget exactly like
  `jawnos_write`/`jawnos_patch`; `mode: "read"` is counted and refused as a
  survey read, not a write, so a cat look never resets the budget.
- `jawnos_read` — arguments `path` or `symbol` (at least one), optional
  `offset` (1-based line), `limit` (line count), `max_bytes`, `scope`. Reads the
  file or range through `PrivacyFilter`; secret/personal/anatomy/profanity/sensitive
  terms and hidden path/filename text become fixed or placeholder tokens, never the
  raw value. Each returned line is
  prefixed with its 1-based line number and a tab. With `symbol`, the file's
  declaration outline from `where.pl --outline` anchors the start line and the
  line before the next declaration (or the end of the file) ends it; `symbol`
  without `path` resolves a single `where.pl <symbol> --terse` file:line and
  errors if several files match.
- `jawnos_media` — arguments `path` (required), optional `describe`, `ocr`,
  `transcribe` (booleans), `frames` (1..16, default 9), `question`, `language`
  (default `en`), `max_text`, `max_bytes`, `base64`, `audio_block`, `scope`.
  Inspects an image, audio or video file, PDF or office document, archive or
  other binary file inside the repo or a worktree (read-only) without pulling
  raw bytes into context: metadata (type, size, dimensions, duration, streams,
  sha256), a Vision description and local tesseract OCR for images, a sampled
  frame contact sheet described by Vision plus an audio transcript for video,
  local transcription for audio, extracted text for PDF/office/HTML/text/archives,
  or a hex and strings preview for other binaries. All text goes through the
  privacy filter. Images and video contact sheets also come back as an MCP
  `image` content block (small WebP, metadata stripped); `audio_block` adds an
  MCP `audio` content block for an audio file up to 4 MB, and `base64` includes
  the raw bytes in the text when under `max_bytes`. Vision and transcription run
  through the house-side bridge `scripts/media_agent.pl` (boots the house in a
  child process; skipped with a note when unavailable). `jawnos_read`, symbolic
  reads and `jawnos_focus` refuse a binary file and point here.
- `jawnos_grep` — arguments `pattern` (required, Perl regex), optional `path` or `paths`
  (one or more files, folders, checkout roots or the checkout's repo name; without either,
  the calling checkout is searched — `git_top(getcwd())`, so a server started in a worktree
  greps that worktree instead of the primary checkout), `include`
  (filename or path glob such as `*.pm` or `lib/**/*.pm`), `exclude` (one glob) or `excludes`
  (an array of globs) to drop matching paths, `context` (0..20 lines before and after each
  match; matched lines are `path:line: text`, context lines are `path-line- text`),
  `max_matches`
  (default 50, max 200), `case_sensitive`. Multiple paths are scanned in order
  and duplicate `path:line` hits are kept once. Uses the optional native helper
  `perl/grep/jawnos-grep` (in the checkout or the primary checkout for a
  worktree; source `scripts/jawnos_grep/`, built with `perl scripts/build_grep.pl`),
  which scans git's file list in parallel and
  streams lines matching a conservative superset condition derived from the
  Perl pattern (a required literal/alternation or byte class). Perl then makes
  the final regex decision and applies the privacy filter. The helper handles
  lookarounds, backreferences, Unicode literals/classes, POSIX and `\p`
  property classes, named groups, conditionals, `/x`, and patterns with no
  required character. Non-ASCII lines always stay candidates for
  case-insensitive/class conditions (Perl's `/k/i` matches the Kelvin sign, for
  example), and only patterns with no safe structural rewrite yet (executable
  `(?{...})` assertions, named `\N{...}` characters, ambiguous octal/backref
  escapes) use the exact Perl scanner, so no other regex engine can drop a
  match. The cap stops the scan early instead of truncating its list.
  Its refusal, hint and invalid-pattern messages are filtered too. A bare
  identifier pattern is refused once until `jawnos_where` answers that name; a
  literal is never blocked beyond that one bounce. The tool's description and the
  server's `initialize` instructions say to prefer `jawnos_grep` over rg or grep
  inside `jawnos_run`.
- `jawnos_where` — arguments `name` or `outline` (file path), optional `body`,
  `context`, `terse`. Runs `scripts/where.pl` and returns its filtered answer; prefer
  this over grepping or shelling out.
- `jawnos_semantic` — arguments `query` (required), `limit` (1..20), optional
  `path` (one repo file or folder) and `paths` (array of repo paths). Queries
  the code semantic index through the persistent worker and returns filtered
  symbol lines (paths and names included), and its path errors are filtered;
  use it first for plain-words changes, before grepping or reading broadly. A
  `path` or `paths` filter narrows the query to chunks under those
  paths and lifts the four-chunks-per-file cap.
- `jawnos_focus` — arguments `path` (required), `query` (required), `limit`
  (1..20, default 8), `max_bytes`. Reads only the sections of that one file
  related to the query: runs the semantic index for the file, merges nearby
  ranges and returns them with 1-based line numbers and a tab, under a header
  naming the ranges and how many lines were omitted (for example
  `lib/Foo.pm: lines 10-15, 40-42 of 60 (51 lines omitted)`). Output and the
  no-match, file and index-error messages go through `PrivacyFilter` and are
  clipped at `max_bytes`; use `jawnos_read` for exact ranges or the whole file.
- `jawnos_help` — arguments `app` (required unless `schema` or `routes` is
  given), optional `schema` (a table name, or `all` for every table and the
  apps that use it), `routes` (boolean; full route rows for `app`). Runs
  `scripts/agent_help.pl` and returns its generated technical brief (sources,
  routes, tables, settings, tests and header comments), filtered and capped;
  the brief is tier 2/3 fact, never hand-written.
- `jawnos_tests` — arguments `paths` (optional, non-empty array of repo paths;
  a worktree prefix is dropped), `cwd` (repo folder or worktree root), `run`
  (boolean; run the selected tests), `staged` (boolean), `range` (commit
  range), `scope`. Maps the paths or the change (working tree vs HEAD plus
  untracked by default) with the checkout's own `scripts/tests_for.pl --json
  --gate`, and reports the checkout root, the test files, any unmapped path
  (the gate runs its `t/00-load.t` pin; promotion runs the full suite) and
  any audit deferred to promotion. With `run`, it then runs
  `scripts/run_tests.pl --quiet` through the shared test pool and returns the
  pass/fail summary and failing excerpts. `cwd` or a `.worktrees/<task>/`
  path picks the worktree; without either it uses the server's checkout. The
  worktree list is refreshed from git on demand, so a worktree created after
  the server started is picked up; a `.worktrees/<task>` cwd that is not a
  registered worktree is refused rather than falling back to the primary
  checkout. A
  long run yields with a job id; wait with `jawnos_run` and `{"job":"<id>"}`.
- `jawnos_land` — arguments `message` (optional commit message), `cwd` or
  `worktree` (a `.worktrees/<task>` name), `rebase` (boolean, default true),
  `timeout` seconds for the verdict (5..900, default 300), `scope`. Commits any
  uncommitted changes in the named worktree and queues its branch on the shared
  working trunk (`scripts/land_enqueue.pl --trunk working --wait`), then waits
  for the verdict. When the preflight refuses because the branch needs a rebase
  (a conflict or merge commits) it fetches and rebases onto `origin/working`
  with `scripts/coding_rebase.pl` and enqueues again; a conflict leaves the
  rebase in place and names the conflicted files so they can be resolved and
  `jawnos_land` called again to continue and land. A paused rebase is continued
  first. Refuses the primary checkout (pass the worktree). Exempt from the
  survey budget and its clock (landing is not surveying).
- `jawnos_claim` — arguments `action` (`claim`, the default; `adopt`; `release`; `message`),
  `goal` (required for a new claim), `paths` (array of repo paths, directories
  or `*` globs, relative to the worktree; worktree-prefixed paths such as
  `.worktrees/<task>/lib/Foo.pm` are accepted and stripped), `task`, `next`,
  `note`, `job` (explicit slice job id to link), `shared` (mark the paths for opt-in shared co-editing), `exclusive`
  (keep these paths exclusive: overlap refused even where hot/doc/test would be allowed,
  and even when both sides pass `shared`), `areas` (array of `path#symbol` or
  `path#start-end` narrowing a claim inside one big file: when both claims declare
  areas for the same file and every pair is provably disjoint, the overlap is
  allowed and reported instead of refused; a missing area keeps the whole-file
  rule), `agent`
  (default: this MCP label and the thread privacy scope, so two threads on the
  box do not read as one agent), `id`, `force`, `ttl` (seconds; default 12h),
  `worktree` (a `.worktrees/<task>` name) or `cwd` (a repo folder or worktree
  root). `action: message` takes `to` (claim id, task, agent, or `me` / the person's name in
  Configure → Me → My name to message the person; optional for
  `emergency`, defaulting to `all`), `text` (the change being made) and
  `priority` (`normal`, the default; `high` appends the unread note once to the
  recipient's next jawnos tool result; `emergency` broadcasts it to every other
  agent the same way) and writes a note for the other agent's inbox. A message
  may also carry `reply_to` (the id it answers), `reply_all` (address every
  participant of the parent note except the sender) and `status` (`ack`,
  `affirm` or `dismiss`). `action: reply` requires `reply_to` (or `id`) and
  `text` and answers that message (default target: its sender; `reply_all` for
  everyone; optional `status`/`priority`/`to`). Every written note broadcasts
  a realtime `agent_message` websocket frame beside `agent_claims: changed`,
  so an open Claims pane refreshes at once. Wraps
  `scripts/agent_claim.pl`; a claim is keyed to the worktree, so pass
  `worktree`, `cwd` or worktree-prefixed paths when working in a worktree, or
  it lands on the primary checkout. A non-hot, non-prose, non-test path overlap with another live
  claim is refused (error result) and names the holder unless both claims pass
  `shared` (recognized as a shared co-edit and allowed); a hot-file, test-file (`t/`)
  or doc/prose overlap is reported and allowed unless either claim is `exclusive`; disjoint
  declared `areas` on the same file are reported and allowed the same way. Re-running
  `claim` in the same worktree refreshes it. When the checkout has `scripts/agent_jobs.pl`, a claim also
guards the slice on the job board: it links or creates a slice job, refuses a slice already done or
claimed by another agent/worktree/claim (error result, names the holder; `force` overrides), and
takes the linked slice. `release` removes only the calling thread's own claim on the worktree
(a worktree holding several prefers its own; another agent's claim needs `force`, and the refusal
suggests `agent`), and passes the thread's scoped agent automatically. To take over an abandoned or foreign claim without deleting and re-creating it, `adopt` atomically transfers it to the caller: the claim id, paths, goal, linked job, worktree and branch are preserved, the agent and lease/pulse transfer, an adoption history record (from/to/reason/force plus stale, lease-expired and worktree-missing evidence) is appended, the previous holder is notified, and the job slice is relinked with `agent_jobs.pl take --force --claim`; like `release`, a foreign or live claim needs `force`, while an already-owned claim just refreshes. The MCP `adopt` action wraps `agent_claim.pl adopt`.
`agent_write.pl` / `jawnos_write` / `jawnos_patch` / `jawnos_cat` refuse a changed write
until the worktree claim links a live slice (`.shots/` and gitignored files exempt).
- `jawnos_claims` — arguments `action` (`list`, the default; `check`; `prune`;
  `inbox`), `paths` (array; filters `list` to live claims sharing a path, and
  for check, and worktree-prefixed paths pick the worktree), `task`, `topic`
  (free-text filter over id, task, goal, next, note, agent, path, worktree and
  branch), `within` (for list, a duration window such as `30m`, `12h` or `2d`;
  keeps claims updated inside it independent of the TTL and lists matching stale
  claims compactly), `shared` (for check, ask as a shared co-editor), `all`
  (for inbox, show every message), `verbose` (for list, print the full board),
  `limit` (for list, cap the rows; default 25; for inbox, cap the messages;
  default 10; 0 means no cap), `ttl` (seconds),
  `worktree` or `cwd`. `list` is compact: only live/current claims, one line
  each with id, task, agent, age, goal and paths, narrowed by `topic`, `task`,
  `paths` or `within` (which also shows matching stale claims inside the
  window); `verbose` (alias `--full`) prints the full board (claim details,
  stale claims, every worktree with its claim or `(no active claim)`, and the
  overlaps, including `SHARED`), and `--json` gives the same shape (stale,
  worktrees and overlaps are empty unless verbose); `check`
  is the read-only question before touching a file and returns an error result
  when a live claim overlaps a non-hot, non-prose, non-test path (unless both sides are
  shared); hot-file, test-file and doc/prose overlaps are reported and allowed;
  `prune` removes stale claims; `inbox` prints messages addressed to this agent
  or this worktree's claims, newest first and at most 10 by default, and a recent unread message is
  also appended once to this agent's next jawnos tool result. Wraps
  `scripts/agent_claim.pl` and the output is privacy filtered. The Coding
  agent's `claim` verb wraps the same CLI with `do` one of claim, release,
  message, list, check, prune or inbox (always `--json`, with the same
  `topic`/`paths`/`task`/`within`/`verbose`/`limit` list filters), acting as its
  `coding-agent/<scope>` identity.

  Claim pulse: every jawnos tool call carrying the thread's privacy scope
  refreshes the claim whose agent id is that scope's thread identity; a call
  naming a worktree, cwd or path also refreshes a bare-label claim (`mcp:zed`)
  in that checkout and upgrades its agent id to the scoped one, so a claim
  written without the scope cannot expire at its lease while its thread works.
  The lease is 3600 s in every phase, so a crashed or disconnected agent's claim
  goes stale after an hour instead of holding paths for the 12 h hard TTL
  (JAWNOS_CLAIM_PULSE_SECONDS sets the 20 s throttle; 0 pulses each call).
  A wait for a yielded job (jawnos_run with a job id, or jawnos_tests run) pulses
  the job's own scope and worktree when the wait carries neither, so a long suite
  keeps the claim's lease alive. The same pulse also renews the active team assignment leases
  held by that agent (and its roster member last_seen) through `agent_team_extend_agent_leases`,
  so a working agent is not reaped as a lost worker while its 300 s assignment lease counts down
  mid-job. Each scoped tool call also writes an in-flight running-command marker (`<board>/running/<sha1>.json`, with pid and heartbeat) and clears it when the call returns, so an IDE (mcp) agent running a long command is not retired as stale while an idle thread with no marker is retired after seven minutes; a walked-away agent keeps its name record and agent id. `agent_claim.pl pulse --phase landing` keeps the same one-hour lease a queued landing uses, and a stale claim's unfinished linked job returns to open unless it has landed; stale_reason says `no pulse for N over lease M`.

  Priority-independent delivery: after a tool result is built, the server
  appends at most one compact suffix (`[claim board] ...`, privacy filtered) for
  each unread message addressed to the calling agent id (the MCP
  label and thread privacy scope, matching `to` or the `to_agents` resolved when
  the message was sent) and for each emergency note, which every agent except
  its sender receives; then it records the id in
  `<git-common-dir>/agent-claims/delivered/<sha1(agent)>.json` so a restarted
  server does not repeat it. Only current notes are rendered: the suffix keeps
  notes from the last 12 h and at most the newest five (env
  `JAWNOS_CLAIM_MESSAGE_MAX_AGE` and `JAWNOS_CLAIM_MESSAGE_MAX_SHOWN` override;
  0 disables a cap), and names how many older unread notes were left for
  `inbox`; older notes are still recorded delivered and remain readable in
  `inbox`. An `inbox` call marks the delivered notes
  it prints delivered without adding the suffix. Normal messages use the same delivery path. The matching, suffix and delivered-state helpers live in
  `lib/JawnOS/Domain/ClaimMessages.pm`, shared with the Coding agent. The check
  stays a cheap `stat` plus the in-memory cache on every tool result and every
  long-call await poll; the messages directory is re-read only when its signature
  changes or its mtime is inside the same-second add window (~2 s). That window is
  anchored to the directory mtime, which `readdir` does not update, so a fast
  wait-loop poller cannot slide it forward and rescan the board at poll rate.
  Message files are parsed once per process, already-delivered notes are skipped
  before matching, and nothing is written or appended unless a note is unread;
  each message's recipient-match fields (priority, sender, targets, claim ids)
  are cached alongside its raw JSON so neither a tool result nor a wait-loop
  poll decodes JSON again, claim-owner lookups are cached against the claim
  file's mtime and size, and the await poll's per-agent answer is reused for
  2 s (or until the messages dir or delivered set changes). The long waits
  themselves (`job_wait_slice`, shared by the keep-warm slice and the job
  collect) sleep until the next 0.5 s claim recheck or the slice deadline
  instead of polling every 20 ms — job completion is noticed within that
  cadence, invisible against a 120 s slice — `mcp_agent_label` is memoized
  per client name (its %ENV/ancestry walk used to run on every poll pass
  for a client with no canonical name), and the ledger writer idles in a
  0.5 s sleep between queue checks (a Thread::Shared `cond_timedwait`
  returns at once on this Perl, measured, so it cannot be the sleep).
  Measured with five concurrent waiters and an unnamed client: ~22% of one
  core before, ~0.7% after. The Coding agent's board scans share the
  caching rules through `ClaimMessages.pm` (`claim_message_read_cached`,
  decoded entries in `claim_message_unread`, memoized claim owners), and
  the team mailbox scan keeps its own local copy (`agent_team_read_cached`)
  so the `agent_teams.pl` CLI stays standalone.
  The Coding agent shares the same rules and sees the note on its next
  observation (its run identity is `coding-agent/<thread privacy scope>`).
- `jawnos_jobs` — persistent agent job/issues whiteboard. Actions: `guard` (checks a proposed slice with `id`/`goal`/`title`, `body`, `paths`, `task`, `claim` and `force`: a matching done or other-holder job refuses, an open or own job returns `use`, no match answers `post`), `similar` (find duplicate jobs for `title`, `body`, `paths`, `labels` or `task` before posting; optional `status`, `all`, and `id` to exclude a job), `overlaps` (list every pair of jobs that shares code paths, a `depends_on` edge or an explicit `task` slug; optional `status`, `all`, `file` to narrow to one file and `docs` to include doc-only matches), `tree` (`id` required; the job and its nested slice tree, optional `depth` 0..8), `children` (`id` required; direct child slices), `ready` (`parent` required; child slices with ready/blocked state and blockers), `gate` (`id` required; checks `depends_on` and path overlaps), `list` (the default; active jobs — open and the in-progress phases — with `all`, `status`, `labels`, `id`, `parent` and `roots` filters), `post` (`title` required; optional `body`, `labels` array, `paths`, `task`, `parent` job id, `auto_close` boolean and `estimate` duration such as `2d`, `1w2d` or `5-7d`; the answer carries any similar jobs already on the board), `take` (`id`; links the job to this worktree's active claim or an explicit `claim` id; optional `status` planning, building or testing starts it in that phase; refuses another agent's active job unless `force`), `status` (`id` and `status` open, claimed, planning, building or testing; moves a job through its phases, and `open` reopens a done job), and `complete` (`id`; marks the job done and auto-closes explicit auto-close children), `eta` (the learned estimate calibration — median actual/estimate over done jobs, overall and per label — and each estimated job's suggested ETA; optional `id` for one job or roadmap). Run `guard` or `similar` before posting when the work may already be on the board, and check the `post` answer, so a duplicate is linked, taken or outweighed rather than posted twice. Post a job for any work you find or defer that needs completing — a bug, gap, caveat, risk, follow-up or feature, even one outside this task — with `parent` when it belongs to an existing job. `worktree`, `cwd`, `agent` and `scope` behave like the claim tools. Wraps `scripts/agent_jobs.pl`; job records live in `<git-common-dir>/agent-claims/jobs/`, persist after claim release, and output is privacy filtered.
- `jawnos_team` - durable leader/worker agent teams on the shared claim/job board (`scripts/agent_teams.pl`): `create` (optional `id`, `if_missing` reuses an existing team, optional `leader`; without a leader the team starts leaderless; without an id the team takes a task-relevant name from a 200-name pool, reuses an existing team that fits the work, and the response carries a few shuffled `alternatives`), `join` (any runtime adds itself and notifies the leader), `add` (with `leader` and `notify` for the dynamic join piggyback; optional `name` registers a human name for the worker), `name` (with `name` gives the acting agent a unique human-readable name; without `name` lists the active names and two recommended free names, one female and one male), `grant` (the team leader extends a member's survey budget: `member` required, optional `turns`/`minutes` default to half a hard survey window and are clamped to one hard window per grant, optional `reason`; bounded per member thread by `leader_grants_max`), `send`, `reply` (`reply_to` and `text`; `reply_all` answers every participant of the parent message, `status` `ack`/`affirm`/`dismiss` sets the reply status and moves a correlated assignment to acked/affirmed/dismissed), `receive`, `wait` (long-poll up to 600 s, returning as soon as mail lands; exempt from the survey budget and yields after the keep-warm slice, so a yielded wait is collected with `jawnos_run` `{"job":"..."}`; `joins` waits until that many other agents have joined), `ack`, `result`, `heartbeat`, `reap`, `feedback` (`op` `add` with `text`, optional `kind` `suggestion`/`bug`/`praise`/`workflow` and team `id` records a recommendation about the team system; `op` `list` reads them newest first, with optional `kind`, `status` and `limit`; `op` `status` sets `open`/`addressed`/`dismissed` for `feedback_id` with optional `job` link; `op` `promote` posts an ordinary board job labelled `team-feedback` for `feedback_id` and marks it addressed, with `queue` true also queueing the job on the feedback team), plus `roster`, `status`, `leader`, `remove` and `close`. A team does not need a leader to be created; `leader` with no `member` makes the acting agent the leader (adding it to the roster if absent), and a leader who goes stale loses the seat like any other membership. `send` defaults to type `note` (only `type: assign` creates a correlated assignment; pass `job` with an assign to carry the job-board slice id) and `to: team:<other>` sends into another team's mailbox. Zed MCP and house Coding-thread agents address one roster via agent/thread/host; join notes and replies at every priority arrive at the next tool result, never mid-turn; a new team message addressed to a loitering worker (a leader note, reply or assign with or without a job) also wakes its `jawnos_loiter for:"job"` and its `agent_peasant_await`. `cycle` runs `agent_teams.pl lead-cycle --id TEAM` (find the team's ready slices, assign one to each loitering member, clear their loitering mark, publish and advertise the team job board and report awaiting; optional `limit`), `board` is the team job board (`op` `list`/`post`/`publish`/`advertise`/`grab`/`withdraw`, team id in `id`, job in `job`; a leader posts and advertises ready slices, an idle loitering agent lists them and grabs an available one itself with `op: grab`, joining the team if needed, and a leader can still assign manually), and `peasant` accepts `op: loiter` and `op: context` (plus `context` for the 70% context gate) alongside `await`. A team lead's blocking wait return or timeout appends the team status digest (`agent_team_lead_status`: what each agent is doing, who is loitering and for how long, who is waiting for a job); an idle team member with no job sends its leader a waiting reminder (`agent_team_waiting_reminder`). `worktree`, `cwd`, `agent` and `scope` behave like the claim/jobs tools.
- `jawnos_loiter` — hang around checking messages until a condition happens
  instead of ending the turn: arguments `for` (required: `message`, `landing`,
  `file`, `time` or `job`), `timeout` seconds (1..3600, default 1800), `scope`,
  `worktree` or `cwd` (the target checkout), `agent` (default this thread's
  claim agent). For `message`: wait for a new claim/team note addressed to this
  agent, optional `from` (sender) and `since_id` (only ids newer than this;
  default is after the call starts); a message that arrives during
  the wait also interrupts any other loiter condition early and rides the
  normal one-time piggyback (a note already pending before the wait began is
  left to the normal piggyback and does not end the wait). For
  `job`: with `id`, wait for that job-board job to reach `status` (default
  `done`); without `id`, wait for a job assigned to this agent — a new team
  `assign` message carrying a `job` id (as `jawnos_team send` with `type:
  assign` and `job` sends), a board job whose `claimed_by` matches the agent
  (default status `assigned`: claimed, planning, building or testing), an available job advertised on a team's job board (returned as a board listing with `jawnos_team action:"board" op:"grab"`; see the team job board section), or any
  other new team/claim message addressed to the agent: a leader `note`, a
  `reply` or an `assign` without a job id ends the job-loiter too and returns
  the message (sender, team, type, correlation id, text), so a worker never
  loiters past an instruction. A job the agent already owned when the wait
  began is ignored: `loiter for job` never returns the job the agent is already
  on at 0s, it waits the full timeout for a new assignment or message. The job
  wake returns the job id, title, status, paths, task/worktree and, for a team
  assignment, the sender, team, correlation id and note so the agent can take
  and ack it. `status` narrows both forms (`open`,
  `claimed`, `planning`, `building`, `testing`, `done`, or aliases `active`,
  `assigned`, `in_progress`, `any`). For
  `landing`: wait for the terminal verdict (`landed`, `refused`, `blocked` or
  `superseded`) of a ticket named by `branch` (default the target worktree's
  current branch) or `id`; the answer names the ticket, state, version and any
  refusal reason/excerpt. For `file`: `path` (required, inside the repo or a
  worktree; `worktree`/`cwd` picks one) and `mode` `changed` (default: appeared,
  removed or state/size/mtime changed since the call), `exists`, or `finish`
  (exists and unchanged for `quiet` seconds, default 5). For `time`: one of
  `seconds`, `duration` (`90s`, `5m`, `1h30m`) or `at` (epoch seconds/ms, ISO
  8601 with Z/offset, or house-local `YYYY-MM-DD HH:MM`/`HH:MM`). A long loiter
  yields with a job id like any long call and is collected with `jawnos_run`
  `{"job":"..."}`; it is exempt from the survey budget and its clock (waiting is
  not surveying). The wait pauses the survey clock as it runs (including the
  yielded job-poll slices), so loitering never counts against the survey
  budget's clock or timeout, and it pauses the agent's active team assignment
  leases for the same span (`agent_team_lease_pause`/`agent_team_lease_resume`),
  preserving their remaining time so the reaper does not requeue a worker
  mid-loiter. The loiter also marks the agent's peasant record (and team
  roster row) loitering for the duration — cleared when the wait ends — so
  a busy-status peasant or leader still reads as loitering on the board
  (the peasant list `loitering` bit and the roster `loitering=` list);
  agents with no peasant record are unaffected. A team lead's loiter result appends the team status digest on every return or timeout (what each agent is doing, who is loitering and for how long, who is waiting for a job); a team member with no job reminds its team leader it is waiting for a job (a cooldown-limited `ready` note) when its loiter ends. The result reports the elapsed seconds and the condition's
  detail; a timeout returns `loiter: ... after Ns` without an error so the agent
  can decide to wait again or stop. Never returns while a condition is
  pending — use it instead of ending the turn to wait.

**Team job board for idle loitering agents (2026-12-30, job `00000928`).** Idle
  loitering agents see the team leader's advertised job slices and grab one
themselves, so they no longer sit waiting for a manual assignment. A leader
  keeps the board populated while the team runs: the leader cycle
  (`jawnos_team action:"cycle"` / `team do:"cycle"`) publishes every ready
  slice onto the team roster's `board[]` and advertises the available jobs to
  the team's waiting members with a normal `board` team note, and a leader can
  also `jawnos_team action:"board"` `op: post` one open job, `op: publish` all
  ready slices, `op: advertise` the waiting members, `op: list` the board
  (available by default, `all` includes unavailable with a reason), `op: grab`
  an available job itself (job and team optional; a pool peasant joins the
  team) and `op: withdraw` a job. An available advertised job also wakes the
  `jawnos_loiter for:"job"` wait and the `peasant await` with the board
  listing (`woken: board`), leaving the worker loitering until it grabs one;
  a grab reserves the entry under the shared board lock so two agents cannot
  take one job, and a manual assignment (`type: assign` or the leader cycle)
  still works and marks the posted job taken. The lead status digest names the
  available board jobs and tells a leader with waiting members to publish or
  post; the CLI is `agent_teams.pl board ...`.
- `jawnos_goodbye` — close this agent thread out cleanly at sign-off, wrapping
  `scripts/agent_goodbye.pl` (the same engine the Coding agent's `goodbye` verb
  calls): release every live claim held by this agent, send a goodbye note to
  each team leader it sits under and to any `to` recipients (agent id, human
  name or claim id, comma-separated), leave every team roster and the
  peasantry, and answer a JSON summary of what was done. Optional `message`,
  `name`, `dry_run` (report the plan, write nothing), `worktree`/`cwd` and
  `agent` override. Jobs are never completed by a goodbye — held slices are
  named in the summary for the leader to reassign. Survey-neutral like
  `jawnos_claim`. Call it as the last action of a thread, after landing work
  (landing auto-releases landed claims).
- `jawnos_run` — arguments `command` (required unless `job` is given), optional
  `cwd` (repo folder), `timeout` seconds (1..300, default 60), `job`, `scope`.
  Runs one shell command on the
  conversation host and returns its combined, capped output through
  `PrivacyFilter`, so commands like `perl scripts/guide_audit.pl` (no `--days`
  by default; it starts at the audit marker) or `perl scripts/tests_for.pl ...`
  work without exposing raw private or
  censor-triggering text. Exit status is reported. Placeholders in the command are restored through the scope before it runs.
  The server puts the dev toolchain on `PATH` for its children (cargo, java and
  the Android SDK/NDK, node, go, cmake, ninja, `~/.local/bin`) and the user's
  local::lib on `PERL5LIB` (`lib/JawnOS/Platform/Toolchain.pm`), so a command
  run from an SSH-launched editor or a service unit finds the same tools as a
  login shell.
  A command that invokes `git commit` is a progress candidate for the survey budget:
  a successful commit (exit 0, git not reporting nothing to commit) resets it
  like a changed write, while a `--dry-run`, `--help`, failed or
  nothing-to-commit commit counts as a read turn.
  A grep-like command (`rg`, `ripgrep`, `grep`, `egrep`, `fgrep`, `ag`, `ack` or `git grep`,
  including `-e`/`--regexp` or first-positional patterns) whose pattern is
  a bare identifier is refused once per name until `jawnos_where` answers it, with its own
  once-flag separate from `jawnos_grep`; phrase and regex literals are never bounced, and the
  refusal points at `jawnos_grep` as the search tool. Detection lexes the shell command into
  simple-command word lists (respecting quotes, backslash escapes, redirections, comments and
  operators) and recurses through `sh -c`/`bash -c`-style shells, `eval`, `busybox`,
  `$(...)` and backticks, subshell parentheses, `xargs`/`find -exec`/`timeout`/`env`/`sudo`
  wrappers and quoted command strings, so a routed-around name grep still bounces once; a
  printing command such as `echo`/`printf` that merely mentions grep is not treated as an
  invocation. The description and `initialize`
  instructions tell agents to use `jawnos_grep` rather than shell grep for file searches.
  A long `jawnos_run`, `jawnos_tests` run, `jawnos_team` wait (`wait`, `receive` with
  `wait`, or `peasant await`), `jawnos_loiter`, `spawn_agent` or tested
  `jawnos_write`/`jawnos_patch`/`jawnos_cat` yields after about two minutes with a job id
  (`still running ... job <id>`);
  call `jawnos_run` with only `{"job":"<id>"}` to keep waiting, repeating
  until the result arrives. Each wait returns within the slice, so the agent
  takes a model turn and the provider's prompt-cache prefix stays warm. The
  slice is `JAWNOS_MCP_KEEP_WARM_SECONDS` (default 120; 0 turns yielding off).
  A job wait cannot be combined with `command`, `cwd` or `timeout`.
- `jawnos_fetch` — arguments `url` (required http(s) address), optional
  `max_chars` (default 8000, min 200, max 20000), `scope`. Fetches one public
  page on the server host and returns readable text, the title and up to 20
  resolved links, headed `UNTRUSTED WEB CONTENT`. The address and every
  redirect pass `subs::url_public_http_ok` (required directly from
  `lib/JawnOS/Domain/UrlPublic.pm`, core-only, so no house boot is paid):
  loopback, LAN, link-local, reserved and userinfo addresses are refused,
  a resolver that fails is refused, and a URL carrying private data is
  refused by the privacy filter before anything is sent. Non-HTML/plain
  content types and pages over 2 MB are refused; output goes through the
  privacy filter like every read-side tool. The fetch runs in a child process
  (the hidden `--fetch-json` mode: one request JSON on stdin, one answer JSON
  on stdout), so `Mojo::UserAgent` and its process-global IOLoop never live in
  the server and concurrent fetches do not serialize; output is the same
  public-page shape as the Coding agent's `web_fetch` verb.
- `spawn_agent` — arguments `task` (required, self-contained), `scope` (`read`
  default, or `write`), `paths` (repo paths it may write within; required for
  `write`), `max_turns` (1..300, default 60 — the Coding agent's own default turn
  budget), `timeout` seconds (5..3600, default 1800), `model` (optional model id `provider:model` or catalogue display name;
  pass the calling agent's own model unless the user asked for another, and the
  house catalogue resolves the name — omitted uses the Coding agent's configured
  model), `privacy_scope` (the thread's privacy scope id; defaults to the active
  scope). Path errors, the task, working folder, allowed paths and each
  observation are filtered before the prompt reaches the model bridge. Runs a
  subagent loop in the calling worker thread with `jawnos_read`,
  `jawnos_grep`, `jawnos_where`, `jawnos_semantic`, `jawnos_focus`, `jawnos_help`,
  `jawnos_tests`, `jawnos_claims`, `jawnos_time`, `jawnos_fetch`, `jawnos_media` and `jawnos_run` (shipping
  and restarting commands refused), plus `jawnos_write`, `jawnos_patch` and `jawnos_cat`
  inside `paths` when `scope` is `write`. Tools run in process, so the subagent
  inherits the thread's privacy scope and placeholder vault, and the same tokens
  resolve across parent and child. The
  model comes from `model` when given (`ai_model_resolve_name` maps a display
  name or bare name to its provider id), else the Coding agent's configured
  model, via `scripts/agent_subagent.pl --serve` (each bridge boots
  `perl/Manager.pl` once; each turn is a job line on a FIFO and a
  result file, so a turn does not pay the boot again, and a finished bridge is
  released to the idle pool for the next subagent). When the named model cannot
  be reached and the request gave no fallback, the bridge retries the call on
  the Coding agent's configured model. A
  subagent cannot see this thread, commit, push or
  restart; up to six at once per server process (the bridge retries a 429). A
  subagent may start a nested subagent with the `spawn` action (up to three
  levels below the calling agent, at most twelve spawns in one nested tree
  shared across siblings); a read-scope subagent may not start a write-scope
  one, and a nested write-scope child's paths must sit inside its parent's
  allowed paths. A
  subagent has its own survey budget, like an agent thread: a read-scope child is
  declared a research thread (counted, never refused a read) and a write-scope
  child is a build thread (a changed write to a tracked or new file resets its turns); the budget is keyed apart
  from the parent scope and dropped when the child finishes, so its reads neither
  spend nor trip the parent thread's budget. One model call may take up to 600s
  (the Coding agent's own request timeout); the bridge uses the Coding agent's
  configured thinking level. A turn may batch up to 6
  independent read-only actions as `{"actions":[...]}` (`read`, `grep`, `where`,
  `semantic`, `focus`, `help`, `fetch`, `time`, `claims` (list or check), and `tests`
  without `run`), whose
  observations come back together; write, patch, run, tests with run and done
  stay one per turn. One observation is capped at 36,000 characters, a batch at
  36,000, and the history at 420,000. A model call that answers "Too Many
  Requests" (HTTP 429) is retried up to three times after 5, 15 and 30 seconds
  (`JAWNOS_SUBAGENT_RETRY_SECONDS` overrides the wait for tests). `JAWNOS_SUBAGENT_HOME` names
  the house checkout the bridge boots when it is not the script's parent (the
  worktree case); `JAWNOS_SUBAGENT_MODEL` points at a substitute model script
  (tests use a fake one). `jawnos_run` in read scope is still a shell: shipping,
  restart and git-mutation commands are refused, but it is not a filesystem
  sandbox, so use a write scope with `paths` when edits are intended.
- `jawnos_time` — no required arguments (optional `scope`). Returns the authoritative
  JawnOS house time and zone: `house_time`, `zone`, `utc_offset`, `epoch_ms`, `utc`
  and the full `line` the JawnOS prompts use. It reads the live database's
  `misc/clock_timezone` cascade (this machine, its class, then `all`; `local` and
  invalid values fall back to `America/New_York`) through DBI when available, formats
  in a child process so the threaded server never mutates its own TZ, and states that
  stored timestamps are epoch milliseconds/UTC rather than the model host's zone. Call
  it at thread start or whenever a date/time matters. `jawnos_privacy_scope` also
  appends the same line to its answer, so a thread that starts with that call already
  has the house time.
- `jawnos_privacy_scope` — arguments `id` (optional; omit to mint a random one), `intent` (optional; `build` by default or `research`) and `name` (optional; a human-readable name for this agent thread, unique among active agents).
  Sets the active scope for this MCP process and returns the id, vault state,
  expiry and the survey budget line. Call it once at the start of each agent
  thread with a unique id, then pass that `scope` on every tool call and in every
  subagent brief. A thread whose agent holds the leader seat of a team roster
  answers `status: leader (team lead - exempt from the survey budget; reads stay
  open without a write)`: team leads do not write, so they stay available to the
  writers. The answer also carries the authoritative house time context
  (`jawnos_time`'s line), so the thread starts with the current house clock and
  zone. It also carries the agent id, the thread's name and the active names. Calling it
  without `name` gives a new thread a name automatically: the first free suggested name
  (the same female/male pool, shuffled per agent) is stored at once and the answer says
  `agent name: <Name> (given; choose another with jawnos_privacy_scope name: "...")`.
  The agent may then call again with `name` to choose one of the active-name-aware
  suggestions or any other valid name, which frees the given name. Naming an agent not on a team registers it in the peasantry at once,
  so it appears on the Teams board without waiting for a claim. A name held by another
  active agent is refused with an error result that lists the active names; the
  same thread may rename itself, and an inactive name is taken over. The name is
  stored on the shared claim board (`agent-claims/names.json`, `Domain/AgentNames.pm`),
  shows in the peasantry and team rosters and lets other agents address team
  and claim messages to it.
- `jawnos_survey` — arguments `scope` (required), `reason` (3-500 characters)
  and `paths` (optional array; defaults to this scope's live claim paths). When
  a build thread has spent its current read allowance it may ask for a bounded
  allowance: the server validates the paths, sizes the recommendation from the
  file count and code_index chunks (`McpSurvey::mcp_survey_allowance_recommend`:
  turns = 6 + 2*files + chunks/25, minutes = 5 + files + chunks/60, each capped at
  half the hard window), and `McpSurvey::mcp_survey_agent_grant` adds it to the
  current read cycle only when the current effective allowance is spent, at most
  twice per thread (`agent_grants_max`, `JAWNOS_MCP_SURVEY_AGENT_GRANTS`, default
  2). Grants never extend the lifetime cap and clamp to its remaining turns and
  minutes; a research thread, a lifetime-spent thread, a request before the
  current allowance is spent, or a request past the cap is refused. The call is
  neutral (not a read turn) so a spent thread can ask it, and its `mcp_calls`
  ledger row records `reason_bytes` and the path count (never the reason text).

All read-side output comes from a `PrivacyFilter` state keyed by the thread's
`scope` (the active one set by `jawnos_privacy_scope`, or the `scope` argument
on the call), so repeated reads use the same placeholders and a restarted
server or a subagent given the same scope keeps them. Without a scope the
server keeps one process-wide state with numbered placeholders and no vault.
A scope with the vault enabled gives values stable HMAC tokens and stores the
token→value map in a sealed, temporary vault under
`$XDG_STATE_HOME/jawnos/privacy-vault/` (else
`~/.local/state/jawnos/privacy-vault/`), encrypted with `~/.house.key` and
bound to the scope id. The expiry slides on activity (default 4h idle, refreshed
at most every 30 min); the vault never enters `~/.president`, the database,
sync or backups. The server handles requests
concurrently: each `tools/call` runs in a worker thread while the main loop keeps
reading stdin, so a long `jawnos_run` or test run does not block another agent's read or
write. Responses are serialized under a mutex and matched by JSON-RPC `id` (they
may arrive out of order), and the shared `PrivacyFilter` state and its apply /
restore calls are mutex-protected so placeholders stay consistent. Those locks
are striped by scope (sixteen stripes), so two agent threads filtering
different scopes do not wait on each other; one scope stays serialized.
Subprocesses
are launched with a `cd` wrapper instead of process-global `chdir`, so concurrent
calls with different `cwd` values do not race. Writes and patches to the same
canonical file serialize across MCP processes and direct CLI calls with a
cross-process `flock` under `<git-common-dir>/jawnos-agent-write-locks/`; batch
calls lock all their targets in sorted path order. Path arguments on the read
and write tools (`path`, `paths`, `outline`, `cwd`) and a subagent action's
path fields restore placeholders before resolving, so a placeholder copied from
an observation still names a real file. `jawnos_write`, `jawnos_patch` and `jawnos_cat`
restore those placeholders back to the original terms before invoking
`agent_write.pl`, and the write/patch result text is filtered on the way back to
the agent, so an edit never writes a placeholder and the agent never sees the
raw term. The same restore runs on a `jawnos_run` command before it executes.

Write and patch results are the tool's JSON object (or stderr on a crash):
`ok`, `dry_run`, `files` (with `path`, `display`, `rel`, `changed`, `ignored`,
`sha256`, `hunks`), `tests`,
`help`, `hints`, `warnings`, `test`, `diff`; the read-side tools return plain filtered text. `hints` skips the `where.pl` lookup for a prose write (`docs/`, `*.md`, a skill file) and skips both `where.pl` and `tests_for.pl` for a `.shots/` scratch write. Before a
changed write, `agent_write.pl` runs `agent_claim.pl write-guard`: the writing worktree must have
an active claim linked to a live slice job (not done, not held by another agent/worktree/claim),
otherwise the write is refused (`ok:false` / exit 1) and nothing is written; `.shots/` and
gitignored files are exempt. A batch write to several files in one worktree runs the guard once
(the result is per worktree and linked slice, not per file). The guard's slice check narrows a sibling job with a live holder
claim to the holder claim paths the job itself declares, rather than the board's broader path
globs, so a wholesale board job whose holder works one file does not refuse a disjoint sibling
write. `warnings` is the same list`warnings` is the same list `agent_write.pl` prints as `warning:` lines: the
claim board's `warn` answer for every other worktree's active claim on the
written file (its claim id, agent, task and goal, with the `jawnos_claim
message --to <id>` command), ignoring the writing worktree's own claim; and
an old-worktree notice when the branch tip's subject is already on
`origin/working` (it warns the worktree is landed) or when the file changed on
the trunk since the worktree base (listing the commits and the
`git diff HEAD..origin/working -- <file>` command). Warnings never refuse the
write; `scripts/agent_claim.pl warn --paths a,b [--worktree PATH] [--json]` is
the same read-only check on its own. `scripts/worktree_delta.pl [PATH ...]
[--worktree DIR] [--diff] [--json]` is the trunk delta that produces the
old-worktree warnings, without editing: worktree, branch, HEAD, base and trunk,
landed state, the commits that changed each path (or every changed file and
trunk commit with no path) and an optional unified diff. `--no-warn` on
`agent_write.pl` or `no_warn: true` on `jawnos_write` / `jawnos_patch` / `jawnos_cat` skips
the claim-board and trunk-delta warnings.

## Survey budget

A thread that only reads can survey for an hour without writing. Every
read/run tool call on a scope advances a survey budget (`lib/JawnOS/Domain/McpSurvey.pm`,
the pure rules the server requires like `Domain/PrivacyFilter.pm`), tracked as
two axes:

- **turns** — read calls; a call within `JAWNOS_MCP_SURVEY_TURN_GAP` seconds
  (default 5) of the previous one is the same turn, so one parallel batch is
  one turn;
- **minutes** — wall time since the first read after the last write.

Every read/run answer ends with the line `Survey: N turns and M min left before
a write is required (a changed write to a tracked or new file resets it; scratch writes
do not).`; at the soft limit (default 12 turns or 10 min) it becomes `Survey low:
… write with what you have now (or say what is still missing)`. At the hard limit
(default 30 turns or 25 min) read-only and run tools (`jawnos_read`, `jawnos_media`, `jawnos_grep`,
`jawnos_where`, `jawnos_semantic`, `jawnos_focus`, `jawnos_help`, `jawnos_fetch`,
`jawnos_tests`, `jawnos_run`, `jawnos_claims`, a `jawnos_cat` in `mode: "read"`, and a `spawn_agent` of either scope)
are refused with `refused: survey budget spent (N turns and M min without a
write)` until a changed write to a tracked or new file resets the budget.
`jawnos_land`, a `jawnos_tests` run (`run: true`), a `jawnos_team` wait
(`wait`, `receive` with `wait`, or `peasant await`/`park_and_wait`) and a
`jawnos_loiter` wait (`mcp_survey_loiter_wait`)
are exempt from the turns and time budget: they are never refused, do not
advance a survey turn, and the server pauses the survey clock for their wall
time (`mcp_survey_pause`), so a long suite, a landing queue wait, a leader
sitting for its team's messages or an agent loitering for a message, landing,
file or time does not spend the budget; the job-poll slices
(`jawnos_run` with `{"job":"..."}`) of such a yielded wait are exempt too, and
the wait is not repeat-tracked. The exemption is only the blocking wait: a
`jawnos_team` `receive` without `wait`, `list`, `inbox` or any other action
still reads the mailbox and counts like any read. A `jawnos_tests`
list (`run` absent or false) is still an ordinary read. A write is
decided after its result: only a `jawnos_write`/`jawnos_patch`/`jawnos_cat` write or append that reported `ok`,
`changed` (or a newly created file) and a path that is not gitignored scratch,
or a `jawnos_run` whose command invokes `git commit` and exited 0 without
reporting nothing to commit, counts as progress - a
checkpoint in `.shots/`, a no-op rewrite, a `--dry-run`, a refused or failed
write, a failed or nothing-to-commit `git commit`, a `jawnos_claim` (neutral bookkeeping), `jawnos_land` or a test run
(exempt) and a `spawn_agent` (a survey turn in either scope) do not reset it. The pure rule reports a write, patch or cat write/append as the
legacy `progress` kind so a server script started before an update still resets
as before, while the current server accepts both `progress` and `write` and
decides from the result; a `jawnos_cat` in `read` mode is a survey `read` kind
that is counted, repeat-tracked and refused like any other read and never counts
as progress; a script and library from different versions therefore
cannot deadlock on an unknown kind. A lifetime ceiling (four times the hard
limits by default: 120 turns or 100 min read across writes for one scope)
refuses reads even after a write, so alternating a trivial tracked write with
reads cannot survey without bound; an explicit new owner message extends it by
one hard window, up to four top-ups per thread (`JAWNOS_MCP_SURVEY_OWNER_TOPUPS`
overrides the count), after which the refusal says to finish or start a fresh
thread. The
refusal is a plain tool result (not a protocol error) and is instant, so looping
stops paying. A thread declared `intent: "research"` on `jawnos_privacy_scope`
is told `Survey (research): N turns and M min surveyed; no write is required`
and is never refused, so a question-only thread keeps its budget from blocking
it; the refusal names that declaration. A **team lead** is exempt from the survey
budget as well: when the thread's agent holds the leader seat of any team roster
(`mcp_team_leader_scope`), the survey state carries intent `leader`, the scope
answer reports `status: leader`, and the scope line reads `survey: team leader
(status: leader) - exempt from the survey budget`. A leader is never refused a
read - not past the limits and not for repeating a request - and needs no
`jawnos_survey` allowance; its turns and minutes are still reported for the
record. A lead writes nothing and keeps watching the peasantry, the job board
and its team mailbox while the writers work; leaving the leader seat reverts the
scope to the normal budget. `jawnos_privacy_scope` and `jawnos_time`
are neutral (neither counted nor resetting). A read/run call with no `scope` is
not counted and never refused either: the budget is per thread scope, and one
process-wide unscoped bucket would let every thread in the server process share
it (a new thread hit an exhausted budget before it declared its own scope). The
answer says the call carried no scope and asks for `jawnos_privacy_scope`.

**Agent name on every answer (2026-12-29, job `00000833`).** Zed builds an MCP tool-call header itself from the tool name (plus a single-string-argument preview); a server cannot change that header per thread, because one server process serves every thread and the tool `title` is not used for it. So `mcp_survey_annotate` fronts every read/run answer from a named thread with the acting agent's chosen name: `Name: …` at the start of the first line of a plain-text answer, or `Name: Survey…` fronting the survey footer of a JSON answer (a leader thread, whose footer is its `Survey (leader)` line, gets the same stamp). Write/patch/cat-write answers stay the exact JSON `agent_write.pl` printed, and an unnamed thread's answers are unchanged — except a team leader who has not given itself a name, whose `jawnos_team` answers carry a `team leader name: none yet` nudge to choose one with `jawnos_privacy_scope`. `jawnos_privacy_scope` now gives a scope a name automatically (the first free suggested name, parked in the peasantry) when it has none, and a later call with `name` chooses another, so a thread that calls it starts named; a thread that has not called it stays unnamed. The owner therefore sees which named agent ran each command in the Zed tool block.

An interactive owner turn or a single long build, publish or run also reopens the cycle window: when at least the owner-turn idle gap (default 600 s) has elapsed since the previous tool call, `McpSurvey::mcp_survey_owner_turn_reset` folds the cycle's elapsed minutes into spent and clears the per-cycle turns and clock before the hard-refusal gate, so an owner go/continue message after a blocked or long-op thread is not kept locked. This is a time and idle boundary, not a write-progress reset: the lifetime total turns and spent minutes carry over (the overall runaway ceiling still holds), research and fresh/post-progress cycles are untouched, and a tight automated loop never idles this long, so scratch, claim or spawn activity cannot invoke it.

An explicit owner message reopens the cycle immediately, without waiting for the idle gap. When the owner sends a new message (a go-ahead or continue, or a new request while the cycle is open), the agent relays that owner turn by calling `jawnos_privacy_scope` with the same `id` (scope id) and `owner_continue: true`; `McpSurvey::mcp_survey_owner_grant` clears the per-cycle turns and clock at once. The passive idle reset needs 600 s of silence, which a prompt owner reply after a block does not wait out, so without this relay a quick continue stayed refused. It is a bounded top-up: `mcp_survey_owner_grant` folds the cycle's elapsed minutes into spent, clears the per-cycle turns and clock, keeps the cumulative total turns and spent minutes, and adds one hard window (Turns per run / Minutes per run) to the overall allowance - up to four top-ups per thread (`owner_topups_max`, `JAWNOS_MCP_SURVEY_OWNER_TOPUPS`). A long conversation therefore continues across messages without an endless lifetime; once the base cap and every top-up are spent, the owner starts a fresh thread (a new scope). The unattended-runaway backstop still holds within a single unsupervised run (a changed write and the 600 s idle reset keep lifetime totals; a new owner message tops up the cycle and extends the overall cap once per top-up). Research and fresh/post-progress cycles are unchanged, and the grant is an explicit, logged owner-turn signal rather than a scratch, claim or spawn self-reset; the cycle refusal names the relay, and the lifetime refusal names the extension while top-ups remain and the fresh thread when they are used.

**Agent survey allowance.** A build thread that has spent its current read allowance can ask for
a bounded allowance with `jawnos_survey` (a reason and its claimed paths). `McpSurvey::mcp_survey_agent_grant`
checks that the current effective hard limit is spent, that fewer than `agent_grants_max` (default 2,
`JAWNOS_MCP_SURVEY_AGENT_GRANTS`) requests have been made, and that the lifetime cap still has turns or
minutes left. `mcp_survey_allowance_recommend` sizes the grant from the file count and code_index
chunks, capped at half a hard window; the grant is added as `grant_turns`/`grant_minutes` to the current
cycle's soft and hard limits. A progress write, an idle owner reset or an owner top-up clears the
cycle grant while keeping the thread's request count; lifetime totals and caps are unchanged and a
grant is clamped to what remains of the lifetime cap. A research thread needs none, and the cycle
refusal names the allowance while requests remain. The scope answer names
`self-allowance: N bounded jawnos_survey request(s) (never extends this cap)`.

**Team-leader survey extension.** A team leader can give a member an extended survey budget with `jawnos_team` `action: "grant"` (`scripts/agent_teams.pl grant --id TEAM --from LEADER --member MEMBER [--turns N] [--minutes N] [--reason TEXT]`). `agent_team_survey_grant` in `AgentTeams.pm` checks that `--from` holds the team's leader seat, resolves the target member (agent id or human name), refuses the leader itself and non-members, bounds each grant to one hard window, and stores a shared grant record under `<git-common-dir>/agent-claims/survey-grants/` (at most `leader_grants_max`, default 4, per member agent id), then sends the member a high-priority note. The member's MCP server consumes pending grants on its next scoped tool call (`mcp_survey_ingest_leader_grants` -> `agent_team_survey_grant_take`), applies `McpSurvey::mcp_survey_leader_grant` (adding `leader_turns`/`leader_minutes`/`leader_grants` to the survey state), and the answer names the applied grant and the `team-leader extension` on the scope line. Unlike the self-requested allowance, a team-leader grant raises both the current read cycle's soft/hard limits and the thread's overall lifetime cap by the granted turns and minutes, and the field survives a progress write; it never applies to a research or leader thread. `JAWNOS_MCP_SURVEY_LEADER_GRANTS` overrides the per-thread grant count. `docs/agent-teams.md` records the team-side rule, CLI and CLI exit codes.

**Task timing at landing.** The first `jawnos_privacy_scope` call on a scope is its
original time; `jawnos_land` passes the scope id, that original epoch, and the
thread's survey summary (`McpSurvey::mcp_survey_summary`: lifetime turns and
minutes, owner top-ups, declared intent) to `scripts/land_enqueue.pl`
(`--task-scope`, `--task-original`, `--task-survey-*`, `--task-intent`). A team leader's
survey intent is `leader` (survey-exempt); `jawnos_land` passes `build` because
`land_enqueue.pl` accepts only build or research. The enqueue
snapshots the worktree's claim (id, start, task, paths, pulse count) into the ticket's
optional `task` record. Callers that know the model speed pass `--task-model`,
`--task-provider`, `--task-tokens-in`, `--task-tokens-out`, `--task-tokens-cached` and
`--task-model-ms` — the Coding agent's `land` verb fills them from its run state and
spend ledger — and `LandQueue::task_speed_record` turns the output tokens against the
model's own generation time into `speed.tokens_per_second` (the same ratio the Coding
panel shows). On landing `mark_landed` finishes the record with `enqueued_at`,
`land_started_at`, `landed_at`, `wait_s`, `land_s`, `wall_s` (from `original_at` when
known, else `claim_started`) and `claim_wall_s`; the landed ticket, `.shots/LANDED.json`
and the `landed` event in `land.jsonl` all carry it, so the timing survives the claim
release. A caller with no model statistics (the Zed main thread's own model calls happen
in the client) leaves `speed` absent. The house's own model calls record their wall
milliseconds in `ai_spend.ms` beside the provider and model, so output tokens per second
is also readable per provider and model from the spend ledger. The read-only baseline over
both is `perl scripts/agent_timing_audit.pl [--days N] [--json]` (per-path-class, size and
model-speed distributions; never writes).

A read the scope already answered twice is refused too, whatever the budget:
`refused: this is the same request this thread already answered N times (tool);
the answer will not change - write with what you have, change the request, or
stop and say what is still missing.` The fingerprint is the tool name and its
arguments without `scope` (canonical JSON), kept per scope for the last 60
distinct requests and cleared by a changed write to a tracked or new file; a first repeat is
still answered (the file may have changed outside), the third is refused. A
`jawnos_run` job wait (`{"job":"..."}`) and a `jawnos_team` wait (exempt, and
it repeats by design) are not tracked. A research thread's repeat refusal drops the write instruction.

Limits follow the Coding agent's own Configure → Plat → Coding **Turns per run**
(`mail/coding_turns`, default 60, 8–300) and **Minutes per run**
(`mail/coding_run_minutes`, default 30, 1–240): the hard limits are those two
values, the soft warning is 40 percent of each (24 turns and 12 minutes by
default), and the lifetime ceiling across writes is four times the hard limits
(240 turns and 120 minutes by default, `turns_total_hard`/`minutes_total_hard`,
always kept above the hard limits). A new owner message tops the read cycle
up to the hard limits and extends the overall cap by one hard window, up to
four top-ups per thread (`JAWNOS_MCP_SURVEY_OWNER_TOPUPS` overrides the count);
after those the thread is spent and a fresh thread (a new scope) gets a new
base budget. The scope answer names the lifetime cap as
`thread cap: N turns / M min across writes`. The server reads the two settings
from the live database through DBI (this machine's row, then `all`, then any
row), cached for 15 seconds, so a save applies without a restart;
`JAWNOS_MCP_SURVEY_TURNS_SOFT`, `_TURNS_HARD`, `_TURNS_TOTAL`,
`JAWNOS_MCP_SURVEY_MINUTES_SOFT`, `_MINUTES_HARD` and `_MINUTES_TOTAL` still
override them for tests or a machine. A bad value falls back to the default
and the ends are clamped (soft turns 1–120, hard turns 2–300, total turns
2–2000, soft minutes 1–120, hard minutes 2–240, total minutes 2–1200; hard is
always above soft and total above hard). The separate MCP survey rows were
removed from Configure; one pair of settings now drives both agents. The
state is per scope in the server process and clears when the server restarts.
A subagent gets a budget of its own, not the parent thread's: its survey key is
namespaced apart from the scope (`<scope>#spawn-N`) and dropped when the child
finishes, a read-scope child is declared a research thread (counted, never
refused a read) and a write-scope child is a build thread (a changed tracked
write resets its turns). The child shares the parent's privacy scope and placeholder vault, but
not its reads or its repeat fingerprints.
The `test` option and the returned `tests` use the gate-tier picker
(`scripts/tests_for.pl --json --gate --files`), the same selection as
`jawnos_tests`.
A refusal or non-zero exit from `agent_write.pl` is returned as a tool result
with `isError: true` and JSON `{"ok":false,"error":"..."}` on stdout; it is not
a JSON-RPC error. Bad
arguments and an unknown tool are JSON-RPC `-32602`. There is no
authentication: the server is local stdio only, never executes a
model-supplied command, and treats path and content as data.

Each tool call also writes one row to the `mcp_calls` table in the house
database (`<primary checkout>/database/jawnos.db`, or `JAWNOS_WHERE_DB` when
set): `uuid`, `machine`, `minute`, `tool`, `ok`, `out_bytes`, `ms`,
`context`, `ost`, `server_time`. The row is built on the tool worker thread and
queued to one writer thread, which keeps one SQLite connection and drains the
queue at shutdown (after the stdin loop), so a busy database never lengthens a
tool response. The `context` JSON carries `cwd`, `origin`,
`agent`, `client` and a sanitized argument summary - paths, ranges, counts and
byte sizes for each tool; for `jawnos_run` it records `command_bytes`, `cwd`
and `timeout`, never the command text, and for `jawnos_fetch` it records
`url_bytes`, the URL's host and `max_chars`, never the URL — and it never stores a query, pattern
or file body. On a tool error the row carries a short `args.error` reason: the
first 160 characters of the tool's own message; `jawnos_run` records only
`exit N`, `timed out` or `command failed` and `jawnos_grep` only a fixed reason,
so command output, patterns and file bodies never enter the ledger. The table is guarded end to end: a missing database or failed
insert never fails the tool call, `JAWNOS_MCP_LOG_OFF` disables it, and
`ai_spend_prune` ages rows out after 40 days like the locator ledgers it
rides with.

Every response is encoded with canonical JSON key order, so `tools/list` is
byte-identical across server processes. The tool schema is part of the
provider's cached prompt prefix, and a stable schema keeps that hit alive when
the MCP server restarts or the Zed profile switches.

A long `jawnos_run`, `jawnos_tests` run, `spawn_agent` or tested write can outlast the provider's
prompt-cache TTL. The model runs in the agent client (Zed on the laptop or
table), so this server cannot replay the conversation prefix itself; instead a
long tool yields with a job id before that TTL, and the client's next model
turn (the `jawnos_run` job wait) refreshes the cache. The yielded call's
`mcp_calls` row is written when the work finishes, with its real duration.
The yielding job's inner thread is detached rather than joined after the
reply, and every `threads->create` / `join` passes one mutex: Perl's `threads`
module deadlocks when a join overlaps a create from another thread.

## Zed configuration

Point the context server at the absolute path of this repo's script (replace
the placeholder; it must be the real checkout path, not a template). Add to
`~/.config/zed/settings.json`:

```json
{
  "context_servers": {
    "jawnos-write": {
      "command": "perl",
      "args": ["/absolute/path/to/jawnos/scripts/agent_write_mcp.pl"]
    }
  }
}
```

Then define a profile that disables the native file editors and enables only
the MCP tools (name the built-in tools exactly as your Zed version lists them;
`edit_file` and `write_file` are the ones to turn off):

```json
{
  "agent": {
    "profiles": {
      "jawnos-write": {
        "name": "JawnOS Write",
        "tools": {
          "edit_file": false,
          "write_file": false,
          "read_file": false,
          "grep": false,
          "find_path": true,
          "list_directory": true,
          "diagnostics": true,
          "skill": true,
          "terminal": false
        },
        "enable_all_context_servers": false,
        "context_servers": {
          "jawnos-write": {
            "tools": {
              "jawnos_write": true,
              "jawnos_patch": true,
              "jawnos_cat": true,
              "jawnos_read": true,
              "jawnos_media": true,
              "jawnos_grep": true,
              "jawnos_where": true,
              "jawnos_semantic": true,
              "jawnos_focus": true,
              "jawnos_help": true,
              "jawnos_tests": true,
              "jawnos_land": true,
              "jawnos_claim": true,
              "jawnos_claims": true,
              "jawnos_jobs": true,
              "jawnos_team": true,
              "jawnos_loiter": true,
              "jawnos_goodbye": true,
              "jawnos_run": true,
              "jawnos_fetch": true,
              "spawn_agent": true,
              "jawnos_time": true,
              "jawnos_privacy_scope": true,
              "jawnos_survey": true
            }
          }
        }
      }
    },
    "default_profile": "jawnos-write"
  }
}
```

Optionally allow the MCP tools explicitly through tool permissions:

```json
{
  "agent": {
    "tool_permissions": {
      "tools": {
        "mcp:jawnos-write:jawnos_write": { "default": "allow" },
        "mcp:jawnos-write:jawnos_patch": { "default": "allow" },
        "mcp:jawnos-write:jawnos_cat": { "default": "allow" },
        "mcp:jawnos-write:jawnos_read": { "default": "allow" },
        "mcp:jawnos-write:jawnos_media": { "default": "allow" },
        "mcp:jawnos-write:jawnos_grep": { "default": "allow" },
        "mcp:jawnos-write:jawnos_where": { "default": "allow" },
        "mcp:jawnos-write:jawnos_semantic": { "default": "allow" },
        "mcp:jawnos-write:jawnos_focus": { "default": "allow" },
        "mcp:jawnos-write:jawnos_help": { "default": "allow" },
        "mcp:jawnos-write:jawnos_tests": { "default": "allow" },
        "mcp:jawnos-write:jawnos_land": { "default": "allow" },
        "mcp:jawnos-write:jawnos_claim": { "default": "allow" },
        "mcp:jawnos-write:jawnos_claims": { "default": "allow" },
        "mcp:jawnos-write:jawnos_jobs": { "default": "allow" },
        "mcp:jawnos-write:jawnos_team": { "default": "allow" },
        "mcp:jawnos-write:jawnos_loiter": { "default": "allow" },
        "mcp:jawnos-write:jawnos_goodbye": { "default": "allow" },
        "mcp:jawnos-write:jawnos_run": { "default": "allow" },
        "mcp:jawnos-write:jawnos_fetch": { "default": "allow" },
        "mcp:jawnos-write:spawn_agent": { "default": "allow" },
        "mcp:jawnos-write:jawnos_time": { "default": "allow" },
        "mcp:jawnos-write:jawnos_privacy_scope": { "default": "allow" },
        "mcp:jawnos-write:jawnos_survey": { "default": "allow" }
      }
    }
  }
}
```

Allow the write, patch and cat tools here, not only in the profile: with the default
`confirm` policy every edit waits for a click, and a pause longer than the
provider's prefix-cache lifetime makes the next model call a full cache miss.
The server's own payload is the same deterministic JSON on every call; the
result is appended as new text, so it never invalidates the cached prefix
itself.

### Check a device's profile

`enable_all_context_servers: false` hides any MCP tool the profile's
`context_servers.jawnos-write.tools` map does not enable, and a declared
`agent.tool_permissions.tools` block leaves an unlisted `mcp:jawnos-write:*`
tool on the confirm policy. After the server advertises a new tool, run on each
Zed device (or against its settings file):

```sh
perl scripts/mcp_profile_check.pl
perl scripts/mcp_profile_check.pl --settings /path/to/settings.json
perl scripts/mcp_profile_check.pl --fix
```

It asks a fresh `scripts/agent_write_mcp.pl` for `tools/list` and reports
missing, disabled, stale and permission-less tools (exit 1 on drift, 2 on an
unreadable settings file or server). `--fix` inserts the missing map and
permission entries in place, keeping comments, after a
`settings.json.bak-mcp-profile-check-*` backup.

## Caveats

- **Where the server runs matters.** The script resolves its repo root from
  its own location (`scripts/..`). Zed launches stdio context servers on the
  **client** even for an SSH remote project, so a local `perl` command reads
  the client checkout, not the remote one. For a remote workspace run the
  server over SSH from the client settings, for example:

  ```json
  "jawnos-write": {
    "command": "ssh",
    "args": ["-T", "-o", "BatchMode=yes", "jawnos-dev", "perl",
             "/home/jawn/jawnos/scripts/agent_write_mcp.pl"],
    "env": {}
  }
  ```

  Use the client's SSH host alias (`jawnos-dev` on the laptop, `dev` on the
  table) and make sure key auth works with `BatchMode=yes`.
- **Profile gating is policy, not interception.** A profile that leaves
  `terminal` or native `read_file`/`grep` enabled can still bypass the privacy
  filter and the write tool. Keep `read_file`, `grep` and `terminal` false for a
  strict read-and-write path; the MCP read tools are the only way source reaches
the model. `find_path`, `list_directory` and `diagnostics` carry paths and
messages, not file bodies.
- **No pre-write interception exists** in Zed for the native file tools. The
  `agent-write` skill and `scripts/agent_write.pl` remain the fallback when
  MCP tools are unavailable.


## Sibling checkouts and extra write roots

The worktree-aware writer and the MCP read/grep resolver serve the jawnos
primary and its `.worktrees/`, plus the sibling checkout the house also works
in: the website (`../jawnos-website`). The Android app now lives at `android/`
in this tree. Each sibling's own `git worktree list` roots are accepted, so an
absolute path under one of those checkouts resolves instead of being refused as
"outside the repo and its worktrees".

Set `JAWNOS_EXTRA_ROOTS` to a colon-separated list of additional repo
primaries to allow more checkouts; the website sibling is added automatically
when present. The same traversal (`..`), real-path/symlink, forbidden-path and
primary-checkout checks apply to every root, and the jawnos primary stays
read-only for agents. A sibling's primary checkout is read-only too (writes
belong in its worktrees); its worktrees are writable like any jawnos worktree.
Reads and greps use the same root list after the MCP server reconnects;
write/patch calls go through the per-call writer subprocess.

A sibling worktree carries no `scripts/agent_claim.pl` or `agent_jobs.pl` of its
own: `agent_claim.pl` falls back to the house `agent_jobs.pl` beside it, so a
claim in a website worktree links a slice on that checkout's own board and the
write guard passes. The Coding agent reaches the same sibling roots
(`coding_sibling_roots`, `coding_root_for`: built-in `jawnos-website` project
and its worktrees); its write/patch/cat guards, claim guard and touched-file
keys use the resolved checkout root, and a sibling file is not run through the
house verifier.
