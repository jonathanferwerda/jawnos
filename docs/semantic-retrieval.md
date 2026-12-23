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
the head for both backends. The index version is 4; an older file is ignored
and rebuilt. Each document row also stores the hash of the text that produced
its vector, so a model rebuild can reuse it (see *Incremental rebuilds*).

Vectors are stored on disk as packed base64 float32 (`vector_f32`, `head_f32`,
`body_f32`) rather than JSON number arrays, and `semantic_load` accepts either
shape, so an index written by an older build still loads. A hashed index
records `hash_version`; version 2 uses signed feature hashing (an independent
sign hash per word), so colliding words cancel instead of always reinforcing,
while an older unsigned index keeps answering with its own version until its
next rebuild. A nomic model index records `prefix` and embeds documents with
`search_document:` and queries with `search_query:`; an older prefixless nomic
index is treated as stale and rebuilt once. The catalogue documents and token
sets are memoised per process. A hashed index also stores its `vocab` (expanded
words of length 3..40): a query word absent from it gets at most two fuzzy
candidates (one or two edits, weight 0.6) before hashing, alongside the shared
VoiceFunnel synonym map, and the head/body dot product uses one cached combined
vector `0.65*head + 0.35*body`.

A model index stores each row's expanded `head_words` and `body_words`. Its
query ranks cosine and IDF-weighted lexical evidence separately (head words
first) and fuses them by reciprocal rank fusion (k=60, 0.50 vector / 0.50
lexical, cosines within 0.01 sharing a rank); a model row without words is
treated as stale and rebuilt once, reusing its vector by text hash.

A model build persists each completed embedding batch in a sidecar beside the
index (`<index>.partial.json`) so a killed build resumes, and `<index>` keeps
its previous rows until the new index is written; on success the sidecar is
removed. `ai_embedding_texts` applies the privacy filter to batches in order and
sends hosted-endpoint batches with bounded concurrency (default 2 for a remote
endpoint, 1 for a local Ollama, overridable via `concurrency`).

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

## The recall re-rank (opt-in)

`guide_turn_lessons` builds the prompt's "earlier answers that worked" block
from a bounded lexical read of `guide_turn` (topic, keywords, window app and
conversation, at most 40 candidates). `guide_memory_recall` builds the RECALLED
block from a bounded lexical read of the same ledger (an explicit recall phrase
or a named entity, at most the recall limit, never the working window).
`semantic_rerank_rows` can reorder either candidate list by meaning: it embeds
the person's question and each candidate's question and answer (the same clipped
text the block shows — `memory_recall_candidate_text` for the recalled turns),
scores them by cosine, and returns the caller's own rows in the new order. The
block shape, caps, limit and private-data rules are unchanged, and the ledger is
never embedded wholesale.

The switch is **`guide_semantic_recall`** (`__president`), **off by default**,
with a checkbox in Configure → Sys → Semantic index ("Re-rank earlier answers
by meaning"). Off means the lexical path runs byte-for-byte as before and makes
no embedding call. On means one embedding request per block that has a question
and at least two candidates, with a short 2s connect / 4s request leash. Every
failure — no embedder or key, a timeout, a missing or wrong-width vector — is
`ok => 0` at the `semantic_rerank_rows` boundary, and the caller keeps exactly
the lexical order. The re-rank is a preference for a paraphrase, never a
dependency of the turn. It embeds directly; it does not need a built index, so
it works on a machine that has an embedder but no `run/semantic_index.json`.

## The read shadow (evidence only)

`lib/JawnOS/Domain/GuideContract.pm` has one caller that runs an indexed read
without showing it: `guide_semantic_shadow`. It takes the top contract candidate
that is a catalogue read action with no required slot, checks the app's padlock,
privacy and machine rules, and runs it through the existing app executor with
no confirmation and no resume. It writes a separate `guide_turn` row with
`path=semantic_shadow` carrying the app, do, score, latency, success and the
would-be answer. The row is evidence only: `guide_turn_recent`, the conversation
archive, the learned layer, `guide_audit`, the completion and persona audits and
`qa/guide-replay/bench.pl` all exclude that path. The normal reply is never
changed, and any miss (a write, a required slot, a write-shaped question, a
locked app, another surface, an executor error) is silent.

The switch is `__president/guide_semantic_shadow`, on by default for the `guide`
and `voice` surfaces. The shadow's candidate query uses the same semantic index
as the prompt, so a model-backed index embeds the question; that is retrieval,
not a generative model call.

On the 2026-12-18 live ledger (7 days, 83 successful turns, `nomic-embed-text`),
the shadow had a runnable read on **54/83 (65%)** of successful turns; its app
matched the app the turn actually used on **10/54 (19%)**. The bench prints this
as `Read shadow: first read action ... app agrees ...` in `--ledger` mode. The
low agreement is why this stays a shadow.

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

A local **llama.cpp** server is the second local option. It serves an
OpenAI-compatible `/v1/embeddings` endpoint; `Ai2.pm` accepts
`data[].embedding` as well as Ollama's `embeddings`, so the setting can point
straight at it with no proxy:

```sh
JAWNOS_OLLAMA_EMBED_URL=http://127.0.0.1:11435/v1/embeddings \
  perl scripts/semantic_index.pl --build --index-backend ollama --model nomic-embed-text
```

On a machine with `~/llama/llama-server` and `~/llama/nomic.gguf`, President
starts `perl/Embed.pl` when the embedding URL is a loopback `/v1/embeddings`
endpoint. The supervisor owns the one server, writes
`~/.president/embed.json`, and `perl perl/Embed.pl --check` reports whether it
is alive. A missing binary or model is not fatal: the configured hub or Ollama
endpoint stays the fallback.

On Android the server must be packaged in the APK's native-library directory,
not merely copied into app data: the app process cannot execute a binary from
its writable home (the same W^X rule that makes `files/usr/bin/bash` a link to
`libbin_bash.so`). The phone packages it as `libbin_llama.so` and the runtime
manager links `files/usr/bin/llama-server` to it.

A local endpoint is a preference, not a single point of failure. If it cannot
be reached, `ai_embedding_texts` retries the house `all` row (the hub) with the
house key. The device setting stays local; only that call moves.

A slow machine can cold-load the model for longer than a query may wait. A build
has its own knobs: `--batch N` (texts per request; default 32) and
`--build-timeout N` (seconds one request may take; default 300). A tablet that
timed out at the default build succeeded with `--batch 8 --build-timeout 300`.
The timeout sets both the request and inactivity timers, because Mojo's default
inactivity timeout fires first.

The live server reads the machine setting `mail/ollama_embed_url` when the
environment variable is absent. Set it once to the local endpoint and the Guide
and the CLI agree without a shell export.

### Incremental rebuilds

The embeddings are the cost, so a model rebuild is incremental. Each document
row stores `text_hash`, the SHA-256 of the exact text that was embedded, beside
its vector. A rebuild reuses a row's vector when its text hash matches and the
index's backend, model and width are unchanged; only the new or changed
documents are sent to the model. A second build with no changes makes **no**
embedding call at all. Changing the backend or the model embeds every document
again; a cached vector whose width disagrees with a fresh embedding is treated
the same way. An index built before the per-document hashes existed (the shipped
version 2, without `text_hash`) embeds every document once and gains them.

The scheduled rebuild and the CLI share the cache. `semantic_index_run` passes
the current index to `semantic_build`; the CLI reads the index beside `--path`.
The learned layer is not exempt: a learned turn whose question text changed is
re-embedded, while the unchanged catalogue vectors are reused.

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

The index carries `version`, `dim`, `backend`, `model`, `source_hash`, `built_at`
and `embedded` (how many documents that build sent to the model), plus
`hash_version` on a hashed index and `prefix` on a nomic model index; each
document carries `text_hash` and its packed vector fields. Bump
`$SEMANTIC_VERSION` when the hashing or vector meaning changes; an old file is
then ignored rather than read with the wrong meaning. A hashless older file
simply refills the hashes on its next build.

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
(8 cores). Two English benchmark sets: 24 simple questions, and a 56-question
hard set (24 simple, 12 slang, 12 typos, 8 multi-intent). Each question names
the app whose help topic should be picked. These are direction tests, not CI
tests (the models need Ollama).

| Model | Params | Dim | Build (dev, full body) | Simple | Hard set |
|---|---|---|---|---|---|
| `nomic-embed-text` | 137M | 768 | **93.6 s** (358 s Table, scheduled) | **23/24** | 32/56 |
| `granite-embedding:278m` | 278M | 768 | **47.5 s** | 17/24 | **33/56** |
| `mxbai-embed-large` | 334M | 1024 | 185.8 s | 16/24 | 27/56 |

On the **phone** (arm64, 4 threads, llama.cpp with the nomic f16 GGUF), the
first local build of the same 147-document index took **801.6 s (13m22s)**.
The next build, with one changed document, took **12.57 s**, and an unchanged
build took **0.68 s**. A local embedding call averaged **0.20 s**; the cold CLI
query averaged **0.62 s**. The same phone against the hub took **159.4 s** for
the first build, **3.47 s** for one changed document, **0.99 s** unchanged,
**1.13 s** per embedding call and **1.89 s** per cold CLI query. The local model
is about five times faster per query and removes the network dependency; the
trade is the one-time 13-minute build.

`nomic-embed-text` is the best on the simple set; `granite-embedding:278m`
builds in half the time and is slightly better on the hard set, mostly by
picking a different one of two intents in a multi-intent sentence. The larger
`mxbai` is slower and worse. Rejected: `all-minilm` (16/24), the
`snowflake-arctic-embed` 33M/110M pair (7/24, 11/24), `granite-embedding:30m`,
and `qwen3-embedding:0.6b` (not built; too slow to be practical here).

**The body is worth the build time.** A head-only build (title + summary +
aliases, 8.8 s) scored 19/24, not 23/24: the body carries "calendar", "note",
"photos" and "Casey". Keep the full body. Head-only is the speed experiment to
revisit only alongside an incremental build, not on its own.

**The daily rebuild is incremental.** The 93.6 s (dev) and 358 s (Table) numbers
above are first-build costs over the full catalogue. Once a machine holds a
model index, a rebuild only embeds the topics or learned turns whose text
changed; an unchanged catalogue costs no model compute at all. A model or
backend change (or a legacy hashless index) pays the full cost once, then the
hashes make the next rebuild cheap again.

**The hard set is a direction test.** The 12 slang and 12 typo questions are
weak for every model; the multi column is the first app the scope picks, not
whether both tasks run. Multi-intent is the Guide's `program` action, which
needs the model, not the semantic scope. The next accuracy levers are house
slang in the aliases ("damage", "brass", "skint", "lowdown", "box"), a
typo/fuzzy lexical layer, and a separate program test for the multi statements.

The limiting factor was the help text, not the model. The summaries now carry
the words people say, a topic may declare `aliases`, and the model text leads
with the head twice before the body. The scope margin is 0.005 (was 0.01): a
0.007 lead is a scope, a 0.004 lead is still ambiguous. The one simple miss is
"make an image", which is the Guide's `generate` tool rather than an app topic.

## Query memo and learned hint

`semantic_query` keeps a short per-process memo of the full ranking, keyed by
the index path, its mtime, the backend, the model and the query text. The
caller's `limit` slices that ranking, every caller gets fresh row hashes (the
scope adjusts scores in place), and writing the index clears the memo. A second
per-text vector cache (model + SHA-256 of the text) is shared by the model
query and `semantic_rerank_rows`, so the scope, the rerank and a learned hint in
one turn reuse the question vector and unchanged candidates instead of asking
the embedder again; an injected embedder bypasses it. Both caches clear when
the index is written. The embedding transport keeps one `Mojo::UserAgent` per
process and re-applies its timeouts per call. The scheduled rebuild's stale
probe is cached for 5 minutes (in `semantic_index_due` as well as
`semantic_index_tick`), so the catalogue source hash and learned-turn query do
not run every minute. The learned perceptron hint in
`Guide.pm` is reused while the successful ledger rows it trained on are
unchanged, so a voice turn that asks for the hint twice trains once.

## Current state

The hashed backend, the model backend, the learned layer and the scheduled
rebuild are shipped. `--if-stale` remains the manual hook; the Guide never builds
on a hot turn. The comparison says `nomic-embed-text` is the default: it is the
best on the simple set, and the body is worth its build time.
`granite-embedding:278m` is the only faster alternative worth a second look,
mostly for multi-intent turns; the larger and smaller models did not pay. The
incremental build already keeps the daily model cost to whatever text actually
changed. The next levers are slang aliases, a typo/fuzzy layer and a proper
program test; PDL only changes the arithmetic.

## Side-by-side benchmark and the record index

`qa/help-semantic/bench.pl` compares `all-minilm`, `nomic-embed-text` and
`granite-embedding:278m` on a synthetic 22-topic, 39-query help fixture, using
the shipped `semantic_build`/`semantic_query` path. On that fixture after the
vocabulary/fuzzy and model lexical-fusion changes the hashed backend ranks
26/39 at top-1 (37/39 top-5), `all-minilm` 35/39 (39/39 top-5) and
`nomic-embed-text` 35/39 (39/39 top-5). The default stays `nomic-embed-text`:
it remains the strongest measured model on the older set below, and the model
fusion lifted both models to 39/39 on the fixture. The scheduled rebuild reads
`__president/semantic_index_model`
when the current index names no model, so a house that prefers the faster
`all-minilm` can set it without a code change. Run
`perl -Ilib qa/help-semantic/bench.pl --self-test` for
the offline hashed baseline; the model comparison needs Ollama.

The Guide's records have their own index now: `docs/memory-index.md` and
`lib/JawnOS/Domain/MemoryIndex.pm` cover `notes` and appointment notes, with
`qa/memory-index/bench.pl` for the `all-minilm` vs
`granite-embedding:278m` comparison. `find` asks it only when the exact words
find nothing.
