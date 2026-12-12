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
- **Corpus:** the coding surface from `@CODE_INDEX_DEFAULT` — `Domain/*.pm`,
  `Part29.pm`, `perl/crew.pl`, `perl/help.pl`, `thejawn_companion.js`,
  `coding.js`. The full surface is **4,812 chunks** by the shipped chunker;
  `--paths` samples a subtree or file list and `--limit N` caps by whole files,
  keeping any file that holds a gold target.
- **Chunk:** the shipped `code_index_chunk_file` — one per top-level
  `sub`/`function`: a header (`path:start-end kind name`), the doc comment, and
  the body, capped.
- **Chunk window:** `granite-embedding:278m` has a **512-token** context. The
  chunk-text change in `CodeIndex.pm` caps a chunk at **1,600 chars** (it was
  4,000 when the model table below was measured) and adds a plain-words line.
- **Gold set:** short natural-language phrases **and** long imperative task
  prose of the shape the production prompt sends; one expected symbol each.
  Short and long are scored separately.
- **Score:** the expected symbol ranked in the top-1 / top-3 / top-5. The
  shipped query caps its own limit, so a miss is reported as "not in the top 5",
  not as an exact out-of-five rank.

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

## Live query shape

The 19 short phrases above do not predict what the production prompt does. The
Coding prompt sends **long imperative task prose**, not a phrase. This is the
regression the short-only gold set missed: on the live house index the full task
prose ranked `thejawnCompanionMenuShow` **67/611**, while a distilled query put
it at **2** and a bare words line at **1** (reported live A/B, not measured by
this harness).

The bench now scores both shapes. Smoke run on the current tree, one file:

```
JAWNOS_OLLAMA_EMBED_URL=http://127.0.0.1:11434/api/embed \
  perl qa/code-index/bench.pl --root ~/jawnos \
  --paths public/js/manager/thejawn_companion.js --limit 140 \
  granite-embedding:278m
```

- **Sample:** 127 chunks (one file, `thejawn_companion.js`), of 4,812 on the
  full surface; 27 s build, 4.70 chunks/s, 768-d, 0.53 MB.
- **Short queries** (2 whose target is in the sample): top-1 **2/2**, top-3
  **2/2**, top-5 **2/2**.
- **Long queries** (4 whose target is in the sample): top-1 **1/4**, top-3
  **1/4**, top-5 **2/4**.
- **The A/B task**, verbatim ("Add a Reset number 1 position row to the desktop
  Jawn's right-click menu … Do not commit or land …"), scored **rank 0** (not
  top-5); the distilled version scored **rank 0** too. `thejawnCompanionRestore`
  ranked **1** and `thejawnCompanionHomeTarget` **5** under long prose.

**Caveat:** this is a one-file sample of the surface, not a full re-measure. It
reproduces the *shape* of the problem — a long task buries the right symbol that
a short phrase reaches — but the absolute ranks, and the effect of the
`words`-line and 1,600-char changes, need the full-surface run (see the
follow-up). The full-surface re-measure is intentionally a separate step.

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
names the concept in the person's words. Putting the path, the symbol and a
plain-words line at the top of the chunk will move these more than a bigger
embedder.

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
  section is a one-file smoke run. Extend the samples in the full re-measure.
- One CPU box. The hub's latency and a GPU change the absolute times, not the
  ranking.
- Chunks were capped at 4,000 chars when the model table was measured; the
  shipped cap is 1,600 chars, below the embedder's 512-token window.
- `code_index_query` caps its limit, so the bench reports top-5 membership, not
  an exact rank beyond 5.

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
