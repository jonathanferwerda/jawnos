# Code index — embedder comparison

Measured on `dev` (2026-12-11) for Phase 6 of `docs/agentic-mode-roadmap.md`.
Two questions: which embedder to use for a symbol-level **source-code** index,
and whether putting that index in the Guide's index slows the Guide's build.

The harness is `qa/code-index/bench.pl`. It now runs the **shipped** code-index
path, not a copy of it: `subs::code_index_chunks` → `subs::code_index_build` →
`subs::code_index_query`, the same chunker, SQLite schema and cosine the Coding
agent uses (`lib/JawnOS/Domain/CodeIndex.pm`). It builds into
`/tmp/bench-<slug>.db` and writes only `/tmp/bench-*.json`; it never touches
`run/code_index.db`. It reads the live settings (`ollama_embed_url`; on `dev`
that is the local daemon, and `JAWNOS_OLLAMA_EMBED_URL` overrides it), warms the
model, builds an index, and scores a gold set.

## Setup

- **Host:** `dev`, local Ollama, CPU (no GPU).
- **Corpus:** the coding surface from `@CODE_INDEX_DEFAULT` — `lib/`, `perl/`,
  `scripts/`, `engine/` (Rust; the web, video, audio and jawnql crates),
  `public/js/`, the firmware trees `jw/`, `jt/` and `jp/` (Arduino C++) and the
  Android app `android/` (Java/Kotlin/C++, tests included), vendor/build pruned — plus
  one `job` chunk per claim-board job
  (`<git-common-dir>/agent-claims/jobs/*.json`, virtual path `job:<id>`,
  kind `job`), so a plain-words ask can surface an existing job instead of a
  duplicate, and one `message` chunk per claim-board message
  (`<git-common-dir>/agent-claims/messages/*.json`, virtual path `msg:<id>`,
  kind `message`, read back with `agent_claim.pl show --id <id>`). A
  JSON-decoded job or message body is a character string; the chunk text hash
  UTF-8-encodes a wide string so a non-ASCII note does not stop a build.
  `--paths`
  samples a subtree or file list and leaves the job and message chunks out, and
  `--limit N` caps by whole files, keeping any file that holds a gold
  target; `--report` carries the current chunk count.
- **Chunk text:** the shipped `code_index_chunk_file` (chunker 7) — one per
  top-level Perl `sub`, JS `function` (including `export`/arrow functions and
  class methods), Rust `fn`/`struct`/`enum`/`trait`/`type`/`mod`,
  Java/Kotlin class/interface/enum/object/record and method (`fun`), a
  C/C++/Arduino `#define`/class/struct/namespace/function, and Perl
  `my $x = sub`; a type's body is still scanned so its member methods are
  their own chunks; the end line follows brace depth with quoted strings and
  comments stripped, so a nested block does not cut a chunk. A
  header (`path kind name`; the line range lives in the row's
  columns, never in the embedded text, so a shift above a symbol does not
  re-embed it), a **words** line, the doc comment, then the body. The words line
  is the filtered body string
  literals, then the symbol words, then the path words, then comments — the
  adjacent doc, or, for a long (~400+ char) function with no adjacent doc, the
  regional comments from the preceding ~80 lines, so a short wrapper cannot
  rank on borrowed words. Capped at **80 words**. A Perl forward declaration
  (`sub name;`) has no chunk, and `lv_conf.h`/`sdkconfig.h` config headers are
  pruned (the Manager declarations map was 841 empty chunks and the two LVGL
  configs 871 macro chunks). Tests stay indexed (src/test, androidTest, engine
  tests): their helpers are searchable by meaning too.
- **Embedding cap:** 1,600 chars (`$CODE_INDEX_MAX_CHARS`), below the embedder's
  **512-token** window. The prompt block reads up to **10,000 chars** of the
  matched range (a longer range keeps a ~300-char tail), so a matched function
  arrives whole; the companion menu's ~2,944-char range has no trim marker. The
  tradeoff is token cost: a default 10,000 reads every matched function in full,
  paid once per vague first ask (`coding_semantic_prompt`), not per turn. The
  embedding cap is unrelated and stays 1,600.
- **Query:** hybrid over three signals. When the SQLite build has FTS5, the
  chunk's `path`, `name` and `words` are mirrored into `chunk_fts`; the query
  runs a quoted, OR-joined FTS5 match. Cosine, IDF-weighted lexical and BM25
  (FTS5) are ranked separately (cosines within 0.01 share a rank, and equal
  ranks share one) and fused by reciprocal rank fusion with k=60, weights
  0.40 vector / 0.30 lexical / 0.30 BM25 (without FTS5 or terms: 0.60 vector /
  0.40 lexical). The fused score is normalised to 0..1 so `min_score` keeps its
  meaning, and an exact symbol-name query gets a direct-hit lift. The lexical
  component weights each query term by its IDF over the query's row set, and
  gives a term in the symbol name or path a small lift over one only in the
  body. The query reads chunk metadata first (no vectors), filters paths in SQL
  (`path = ? or path like ? escape`), caches schema/FTS flags per db file shape
  and the path/name word split per query, narrows a corpus over 512 rows to the
  union of the lexical and BM25 leaders, and fetches vector blobs only for
  those candidates. The cosine uses PDL
  when available. Query embeddings are cached per model and text, the ledger
  connection is reused and a duplicate query in the same minute is not logged
  twice. It keeps at most four chunks per path.
- **Gold set:** short natural-language phrases **and** long imperative task
  prose of the shape the production prompt sends; one expected symbol each.
  Short and long are scored separately.
- **Score:** the expected symbol ranked in the top-1 / top-3 / top-5. The
  shipped query caps its own limit and keeps four chunks per path, so a miss is
  "not in the top 5" (four, in a one-file sample).

## Results (210 chunks, 19 queries)

This table was measured with the earlier 210-chunk sample and the 4,000-char
cap. The harness now defaults to the full 4,812-chunk surface; use `--limit` to
match the sample.

| model | dim | build s | chunks/s | top-1 | top-3 | top-5 | index MB |
|---|---|---|---|---|---|---|---|
| all-minilm | 384 | 48 | 4.38 | 11/19 | 14/19 | 15/19 | 1.5 |
| granite-embedding:278m | 768 | 79 | 2.66 | 15/19 | 17/19 | 17/19 | 3.0 |
| nomic-embed-text | 768 | 205 | 1.02 | 10/19 | 13/19 | 17/19 | 3.1 |
| mxbai-embed-large | 1024 | 354 | 0.59 | 15/19 | 16/19 | 17/19 | 4.1 |
| qwen3-embedding:0.6b | 1024 | 695 | 0.30 | 15/19 | 16/19 | 18/19 | 4.1 |

Cold-load is removed by a warmup; times are wall-clock for the build of the
210 chunks (embedding plus index write).

## Incremental writes

A build loads chunk metadata only, computes the delta by id and text hash (plus
the metadata columns, so a line shift updates `start`/`end` without
re-embedding), fetches vectors only for changed rows reusing a hash, persists
each embedding batch as it lands, and upserts only the changed rows, deleting
ids that disappeared. The `chunk_fts` mirror follows the same delta (or is
filled from all current rows when it was created empty beside existing chunks).
`chunk(name)` and `chunk(path, start)` carry indexes for by-name lookup and path
filtering.

A build also records a source fingerprint over the indexed files at the
committed tree (`git ls-tree` blobs plus dirty/untracked source when the
checkout itself is read). `code_index_due` compares it, so a docs-only landing,
an app version bump or any file no chunk holds does not trigger a rebuild
(older indexes without the fingerprint fall back to the commit). On a clean
commit tree the build runs `git diff --name-only --no-renames base..target` and
re-chunks only those files; unchanged rows stay in SQLite, so a same-commit
job/message tick re-chunks no code and only embeds the changed job/message
chunks. Measured 2026-12-30 on the 64,449-row live index: re-walking and
hashing the 61,933 code chunks took 12.5 s user / 13.6 s wall and 313 MB RSS;
a same-commit delta build took 4.3 s wall / 3.8 s user / 144 MB. The old
Android app index (`android/scripts/code_index.pl`) is retired from the
monorepo build: `app_build.pl` skips it in a linked worktree or when the house
index is present, so a detached build cannot outlive its worktree and burn the
local daemon.

## Ranking measurement (IDF + RRF)

On a bounded 949-chunk sample (`Coding.pm`, `Ai2.pm`, `Semantic.pm`,
`AgentHost.pm`, `perl/crew.pl`, `thejawn_companion.js`), `all-minilm`, 27 gold
queries (16 short, 11 long) with the shipped query path:

| ranking | top-1 | top-3 | top-5 | short top-1/3/5 | long top-1/3/5 |
|---|---|---|---|---|---|
| fixed weights, no IDF | 13/27 | 18/27 | 18/27 | 9/12/12 | 4/6/6 |
| IDF + RRF (shipped) | 16/27 | 18/27 | 18/27 | 10/12/12 | 6/6/6 |

With the embedder stubbed, query latency on that index was about 45 ms/query
both before and after (median 44.2 vs 44.9 ms over 216 queries); the 512-row
candidate cap keeps the full measured quality (a 200-row cap loses one top-1).
The build time is unchanged (176 s for 949 chunks). The Guide's offline hashed
benchmark (`qa/help-semantic/bench.pl --backend hashed`) measured 2.84 ms/query,
23/39 top-1, 35/39 top-5 on its 22-topic fixture.

## Live query shape

The 19 short phrases above do not predict what the production prompt does. The
Coding prompt sends **long imperative task prose**, not a phrase. This is the
regression the short-only gold set missed: before the fix, on the live house
index the full task prose ranked `thejawnCompanionMenuShow` **67/611**, while a
distilled query put it at **2** and a bare words line at **1** (reported live
A/B, not measured by this harness).

The bench scores both shapes. Same one-file sample, before and after the
words/query fix:

### Post-fix (v0.1.5416, shipped)

```
JAWNOS_OLLAMA_EMBED_URL=http://127.0.0.1:11434/api/embed \
  perl qa/code-index/bench.pl --root ~/jawnos \
  --paths public/js/manager/thejawn_companion.js --limit 140 \
  granite-embedding:278m
```

- **Sample:** 127 chunks (one file, `thejawn_companion.js`), of 4,812 on the
  full surface; 39 s build, 3.26 chunks/s, 768-d, 0.53 MB.
- **The A/B task**, verbatim ("Add a Reset number 1 position row to the desktop
  Jawn's right-click menu … Do not commit or land …"), ranked **#1**; the
  distilled version also **#1**. The probe that shipped the fix reports the
  combined score **0.684** and a rendered prompt block containing "Set as number
  1 position" with no `[trimmed]` marker.
- **Short queries** (2 whose target is in the sample): top-1 1/2, top-3 2/2,
  top-5 2/2.
- **Long queries** (4 whose target is in the sample): top-1 **3/4**, top-3 3/4,
  top-5 3/4.
- **All live queries** (6): top-1 4/6, top-3 5/6, top-5 5/6.

### Baseline (v0.1.5413, before the words/query fix)

- **Sample:** 127 chunks, 27 s build, 4.70 chunks/s, 768-d, 0.53 MB.
- **The A/B task** ranked **0** (not top-5); the distilled version **0** too.
- **Short:** top-1 2/2, top-3 2/2, top-5 2/2.
- **Long:** top-1 1/4, top-3 1/4, top-5 2/4.
- `thejawnCompanionRestore` ranked 1 and `thejawnCompanionHomeTarget` 5 under
  long prose.

The long-task shape is what moved: top-1 **1/4 → 3/4** and the A/B task from
not-top-5 to **#1**. One short phrase ("the companion home spot") slipped from
rank 1 to rank 2, so short top-1 is 1/2 here vs 2/2 before — the words line is
tuned for task prose, not the phrase.

**Caveat:** this is a one-file sample of the surface, not a full re-measure; the
full-surface run is still pending. The shipped query keeps at most four chunks
per path, so a one-file sample returns four matches per query and "top-5" is
effectively "top-4"; a rank of 0 there means "not among the four returned".

## What the misses say

The same few queries miss on every model:

- **"which machine a coding conversation runs on"** → `agent_host_resolve`
  (rank 0 on all five; the models pick `coding_run_current`).
- **"the chat call that forwards to a peer Ollama"** → `ai_chat_raw`
  (rank 0 for granite and all-minilm; mxbai rank 5; `ai_ollama_remote_payload`
  wins).
- **"how many turns a child subagent may take"** → `coding_child_max_setting`
  (granite rank 3, qwen 2, mxbai 0).
- **"handle one coding agent action"** → `coding_execute`
  (granite rank 2, qwen 4, mxbai 3; `coding_action_tasks` wins).

That is a **chunk-text** problem as much as a model one: the doc comment rarely
names the concept in the person's words. The words line added in v0.1.5416 is
that fix; the model table above predates it.

The rest of the ranking:

- **all-minilm** is the fastest and the weakest — a cheap fallback, not the
  code index.
- **nomic-embed-text** (the old default) is slower than granite and five
  top-1 hits weaker.
- **granite-embedding:278m** is the best balance: the fastest of the strong
  models, the best top-3, and a 768-d vector (a smaller, faster scan than the
  1024-d models).
- **mxbai-embed-large** matches granite's top-1 but is 4.5× slower.
- **qwen3-embedding:0.6b** has the best top-5 but is 9× slower than granite; it
  pays for long contexts the code chunks do not need.

## Merged vs separate (granite-embedding:278m)

| build | docs | time | index |
|---|---|---|---|
| Guide alone | 104 | 71 s | 1.58 MB |
| Guide + 210 code chunks | 314 | 188 s | 4.76 MB |
| unchanged re-run (reuse) | 314 | 1–2 s | — |

Adding the code docs roughly **triples** the Guide index and its cold build.
An unchanged re-run is cheap because `semantic_build` reuses a vector by
`id` + `text_hash` (`Semantic.pm:491`), but a version/backend/model mismatch
re-embeds all 314 docs. That is the argument for separate indexes: the Guide's
build stays 71 s / 1.58 MB, and only the embed service is shared.

## Recommendation

- **Code index:** `granite-embedding:278m`, symbol chunks, SQLite, built on
  `dev`'s local Ollama. On the hub a full build would queue the Guide behind it
  (`OLLAMA_NUM_PARALLEL: "1"`).
- **Guide index:** unchanged — per device, embeddings from the hub.
- Keep the two indexes and their jobs separate (Phase 6, "Hosting").
- Improve the chunk text — and the query shape — before changing the model.

## Caveats

- The model table is a 210-chunk sample, not the full surface; the live-shape
  section is a one-file smoke run. The full-surface re-measure is still pending.
- One CPU box. The hub's latency and a GPU change the absolute times, not the
  ranking.
- Chunks were capped at 4,000 chars when the model table was measured; the
  shipped cap is 1,600 chars, below the embedder's 512-token window.
- `code_index_query` caps its limit (20) and keeps at most four chunks per path,
  so a one-file sample returns four matches and reports top-4 membership, not an
  exact rank beyond 4.

## Read-path errors and stale-journal recovery

A read of `run/code_index.db` is opened read-only, so it cannot replay a stale
rollback journal left by a killed build. `code_index_query` and
`code_index_report` now classify the DBI error (recovery, locked, corrupt) and
return an actionable message instead of the old false `the code index is empty`
or `chunks: 0`; on a recovery-class error they do one read-write open to let
SQLite replay the journal and retry, and `code_index_report` answers `ok => 0`
with the error rather than reading an uninitialized count. A genuinely 0-chunk
healthy index still reports `the code index is empty`. Covered by `t/1229`.

## Reproduce

```
# one file, short + long gold, local Ollama
JAWNOS_OLLAMA_EMBED_URL=http://127.0.0.1:11434/api/embed \
  perl qa/code-index/bench.pl --root ~/jawnos \
  --paths public/js/manager/thejawn_companion.js --limit 140 \
  granite-embedding:278m

# a sampled full surface
perl qa/code-index/bench.pl --root ~/jawnos --limit 200 granite-embedding:278m

# merged vs separate
perl qa/code-index/bench.pl --root ~/jawnos --merged --limit 200 granite-embedding:278m
```
