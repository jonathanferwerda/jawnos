# Semantic retrieval (the local help index)

The Guide's lexical matcher (`lib/JawnOS/Domain/VoiceFunnel.pm`) is precise when
the person's words overlap a help topic and silent when they paraphrase. The
semantic index is the fallback: every help topic becomes a weighted bag of words,
hashed into a fixed-width vector, and a query is ranked by cosine.

The default backend is **classic vector-space retrieval** (a hashed, offline
bag of words), not a neural embedding: no model call and no network. A second
backend embeds each topic with a local Ollama model (`nomic-embed-text` by
default), still scored by cosine. Either way the index is derived from the same
help catalogue the lexical matcher reads, so it cannot hold a second copy of the
help prose, and it is machine-local (no sync).

For the hashed backend each topic is two normalized vectors: the **head**
(title, summary and aliases) and the **body** (body, steps and prompt). A hit
scores them 0.65 and 0.35, so a long page's passing mention does not outrank the
page whose title is that word, while a specific word deep in the body still finds
its page. The model backend embeds one text per topic; that text leads with the
title, summary and declared/taught aliases, repeated, so the head is not pushed
off the 4,000-character truncation by a long body. A help topic may declare its
own `aliases` (the words people use for it), which the funnel catalog merges into
the head for both backends. The index version is 2; a version 1 file is ignored
and rebuilt.

## Build and inspect

```sh
perl scripts/semantic_index.pl --build          # write run/semantic_index.json
perl scripts/semantic_index.pl --if-stale       # rebuild only when help text changed
perl scripts/semantic_index.pl --report         # count, width, source hash, staleness
perl scripts/semantic_index.pl --build --no-learned   # catalogue only, ignore the ledger
perl scripts/semantic_index.pl --query "i sold a tablet for 275 and paid no tax"
perl scripts/semantic_index.pl --query "..." --scope
```

The index is machine-local and gitignored. A missing index is not an error: the
Guide keeps its lexical answer until a build runs. `--if-stale` is the intended
hook for a slow-loop tick or a post-update step.

## The learned layer

Successful Guide turns are a second document source. One `guide_turn` row that
carried an action and worked (a good verdict, or a confirmed/verified outcome;
never a thumbs-down, a failure or an undone write) becomes a document whose text
is the person's own question and whose head is the action and its app. The row
contributes the question only - never `action_args`, an error or an answer - and
duplicates of the same question shape and action collapse to one. Learned
documents carry `kind => 'learned'` and a lower weight than a help page, so one
turn cannot outrank the topic it belongs to.

A learned hit has no help topic of its own. `semantic_scope` scopes it to the
topic that owns its app and attaches `learned => { action, app, score }`; the
shared `guide_turn_action_hint` then names that action for both the typed Guide
and the voice. The catalogue alone is still the default for a bare build or a
test, so test vectors never depend on the conversation history; the CLI and the
scheduled rebuild ask for the learned layer explicitly.



`voice_funnel_scope` falls back to `subs::semantic_scope` when the lexical match
is empty, below its confidence floor, or tied between different apps. The Guide
act path and the voice both call `voice_funnel_scope`, so both get the same
scope. The app-action selection is separate (`help::action_apps_for`): the
question's intent and the ledger-write shape (`help::ledger_write_intent`) add
the app whose action was asked for.

## Model embeddings

The default backend is `hashed` (deterministic, offline, free). A model
embedding is a second backend:

```sh
perl scripts/semantic_index.pl --build --index-backend ollama --model nomic-embed-text
```

It batches the help topics through the Ollama embedding endpoint with the same
`ollama_key` the chat providers use (`Configure → Plat → AI`). A missing key or a
failed call returns the error and leaves the previous index in place. The index
records `backend` and `model`, and a query embeds the person's words and scores
the stored vectors. `--report` prints both. The hashed backend stays the offline
fallback; `voice_funnel_scope` does not care which one produced the index.

A hosted key may authorize chat but not embeddings (the endpoint answers HTTP
401). A local Ollama is the simplest source for the embedding model, and it needs
no key:

```sh
ollama pull nomic-embed-text
JAWNOS_OLLAMA_EMBED_URL=http://localhost:11434/api/embed \
  perl scripts/semantic_index.pl --build --index-backend ollama --model nomic-embed-text
```

A slow machine can cold-load the model for longer than a query may wait. A build
has its own knobs: `--batch N` (texts per request; default 32) and
`--build-timeout N` (seconds one request may take; default 300). A tablet that
timed out at the default build succeeded with `--batch 8 --build-timeout 300`.
The timeout sets both the request and inactivity timers, because Mojo's default
inactivity timeout fires first.

The live server reads the machine setting `mail/ollama_embed_url` when the
environment variable is absent. Set it once to the local endpoint and the Guide
and the CLI agree without a shell export.

## PDL

The backend is PDL when it is installed and a pure-Perl loop otherwise. PDL does
the document matrix × query vector product; the fallback does the same
arithmetic. Install it with `cpanm PDL` into the `~/perl5` local::lib the
launcher already exports; `scripts/jawnos_deps.pl --freshness` reports it as a
capability (never fatal). The PDL matrices are built on the first query and
cached in the loaded index, so later queries reuse them.

**PDL does not change the ranking.** It swaps the cosine arithmetic, not the
vectors or the scope; a model embedding is what improves understanding. On the
dev box's 104-topic × 512-dimension hashed index, the pure loop measured about
11 ms/query and the cached PDL path about 1.3 ms/query. The win grows with the
catalogue and vector width; at the current size either is fast enough.

The index carries `version`, `dim`, `backend` and `source_hash`. Bump
`$SEMANTIC_VERSION` when the hashing or vector meaning changes; an old file is
then ignored rather than read with the wrong meaning.

## The scheduled rebuild

`lib/JawnOS/Domain/SemanticIndex.pm` runs on the slow loop
(`semantic_index_tick` once a minute) on **every** machine, because the index is
machine-local. The cadence defaults to daily and can be off/hourly/daily/
weekly/monthly; a failed build keeps the previous index and `at`, and the
attempt marker stops a broken build retrying every minute. The rebuild keeps the
kind it finds: a model index is rebuilt with the same backend and model, a
hashed index stays hashed. It folds the learned turns in every time, so a phrase
that worked becomes part of the next build.

Configure -> System has the card: Butler on, Run now, cadence, and the Batch and
Timeout knobs (the settings `__president/semantic_index_batch` and
`semantic_index_timeout`). The report is banked per machine in
`__president/semantic_index_report`, so the panel shows that machine's own
count, learned turns, backend/model, seconds and staleness.

## Measured: model size and the daily build

The model backend was measured on the Table (4 cores, 7.6 GB) and the dev box
(8 cores). The 24-question English set is a benchmark: each question names the
app whose help topic should be picked. It is a direction test, not a CI test
(the models need Ollama).

| Model | Params | Dim | Index | Build | 24-question score |
|---|---|---|---|---|---|
| `nomic-embed-text` | 137M | 768 | 1.5 MB | 87-133 s dev; **358 s** Table (scheduled) | 15/24 before the help fixes; **23/24** after |
| `mxbai-embed-large` | 334M | 1024 | 2.9 MB | **384 s** Table (fresh) | 11/24 (before the help fixes) |
| `all-minilm` | 23M | 384 | 770 KB | **8.4 s** dev | 16/24 |
| `snowflake-arctic-embed:33m` | 33M | 384 | 772 KB | **29.5 s** dev | 7/24 |
| `snowflake-arctic-embed:110m` | 110M | 768 | 1.5 MB | **80.6 s** dev | 11/24 |

The Table's daily nomic build is about six minutes; the dev box's is about 86
seconds. The large model is not a gain on this English catalogue, and the smaller
models lose too much accuracy. `nomic-embed-text` is the smallest model that
holds 23/24.

The limiting factor was the help text, not the model. The summaries now carry
the words people say ("calendar", "steps", "volume", "image", "run out",
"available balance"), a topic may declare `aliases`, and the model text leads
with the head twice. The scope margin is now 0.005 (was 0.01): a 0.007 lead is a
scope, a 0.004 lead is still ambiguous. The one remaining miss is "make an
image", which is the Guide's `generate` tool rather than an app topic.

## Current state

The hashed backend, the model backend, the learned layer and the scheduled
rebuild are shipped. `--if-stale` remains the manual hook; the Guide never builds
on a hot turn. The model comparison above says `nomic-embed-text` is the smallest
model that holds this catalogue's accuracy: a larger English model did not help
and the smaller ones lost too much. The next lever is the help text (summaries
and declared aliases) and the learned layer, not the model size; PDL only changes
the arithmetic.
