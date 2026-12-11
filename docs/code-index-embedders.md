# Code index — embedder comparison

Measured on `dev` (2026-12-11) for Phase 6 of `docs/agentic-mode-roadmap.md`.
Two questions: which embedder to use for a symbol-level **source-code** index,
and whether putting that index in the Guide's index slows the Guide's build.

The harness is `qa/code-index/bench.pl`. It reads the live settings
(`ollama_embed_url`; on `dev` that is the local daemon), warms the model, builds
an index, and scores a gold set. It writes only `/tmp/bench-*.json`.

## Setup

- **Host:** `dev`, local Ollama, CPU (no GPU).
- **Corpus:** 210 symbol chunks from the coding agent's own surface —
  `Coding.pm`, `AgentHost.pm`, `Ai2.pm`, `Device2.pm`, `Semantic.pm`,
  `Part29.pm`, `perl/crew.pl`, `perl/help.pl`, `thejawn_companion.js`,
  `coding.js`. The first 200 chunks plus every gold target.
- **Chunk:** one per top-level `sub`/`function`: a header
  (`path:start-end kind name`), the doc comment, and the body (capped 4,000
  chars).
- **Gold set:** 19 natural-language queries, one expected symbol each.
- **Score:** the expected symbol ranked in the top-1 / top-3 / top-5.

## Results (210 chunks, 19 queries)

| model | dim | build s | chunks/s | top-1 | top-3 | top-5 | index MB |
|---|---|---|---|---|---|---|---|
| all-minilm | 384 | 48 | 4.38 | 11/19 | 14/19 | 15/19 | 1.5 |
| granite-embedding:278m | 768 | 79 | 2.66 | 15/19 | 17/19 | 17/19 | 3.0 |
| nomic-embed-text | 768 | 205 | 1.02 | 10/19 | 13/19 | 17/19 | 3.1 |
| mxbai-embed-large | 1024 | 354 | 0.59 | 15/19 | 16/19 | 17/19 | 4.1 |
| qwen3-embedding:0.6b | 1024 | 695 | 0.30 | 15/19 | 16/19 | 18/19 | 4.1 |

Cold-load is removed by a warmup; times are wall-clock for the build of the
210 chunks (embedding plus index write).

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
- **nomic-embed-text** (the current default) is slower than granite and five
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
- Improve the chunk text before changing the model.

## Caveats

- 19 queries is a start, not an accuracy suite; extend the gold set in the
  semantic accuracy work.
- One CPU box, one corpus sample. The hub's latency and a GPU change the
  absolute times, not the ranking.
- Chunks are capped at 4,000 chars; a code-specific embedder with a longer
  window may do better on whole functions.

## Reproduce

```
perl qa/code-index/bench.pl --root ~/jawnos --limit 200 granite-embedding:278m
perl qa/code-index/bench.pl --root ~/jawnos --merged --limit 200 granite-embedding:278m
```
