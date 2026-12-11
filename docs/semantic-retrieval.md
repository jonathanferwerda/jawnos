# Semantic retrieval (the local help index)

The Guide's lexical matcher (`lib/JawnOS/Domain/VoiceFunnel.pm`) is precise when
the person's words overlap a help topic and silent when they paraphrase. The
semantic index is the fallback: every help topic becomes a weighted bag of words,
hashed into a fixed-width vector, and a query is ranked by cosine.

It is **classic vector-space retrieval, not a neural embedding**. There is no
model call, no network and no sync: the index is derived from the same help
catalogue the lexical matcher reads, so it cannot hold a second copy of the help
prose.

Each topic is two normalized vectors: the **head** (title, summary and taught
aliases) and the **body** (body, steps and prompt). A hit scores them 0.65 and
0.35, so a long page's passing mention does not outrank the page whose title is
that word, while a specific word deep in the body still finds its page. The
index version is 2; a version 1 file is ignored and rebuilt.

## Build and inspect

```sh
perl scripts/semantic_index.pl --build          # write run/semantic_index.json
perl scripts/semantic_index.pl --if-stale       # rebuild only when help text changed
perl scripts/semantic_index.pl --report         # count, width, source hash, staleness
perl scripts/semantic_index.pl --query "i sold a tablet for 275 and paid no tax"
perl scripts/semantic_index.pl --query "..." --scope
```

The index is machine-local and gitignored. A missing index is not an error: the
Guide keeps its lexical answer until a build runs. `--if-stale` is the intended
hook for a slow-loop tick or a post-update step.

## Where it is used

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

## Current state and next step

The hashed backend and the model backend are both shipped. `--if-stale` is the
build a slow-loop tick or a post-update step should run; the Guide never builds
on a hot turn. The next step is to schedule that tick and, if the person wants
it, expose the backend/model choice in Configure rather than only on the command
line.
