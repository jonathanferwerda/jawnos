# Record memory: the Guide's index over Notes and appointment notes

**Status:** built 2026-12-18, first slice. Notes and appointment notes only;
mail, chat and transcripts are deliberately out of scope until this slice is
measured on the house's own questions.

The Guide's `find` tool already searches names and the words that appear in a
record. It is silent when the person paraphrases: "what did we decide about the
backsplash?" finds nothing unless "backsplash" survived in the text. This index
is the missing fallback: a local embedding index over the person's own notes,
queried only when the exact words find nothing.

It is the third index, beside:

| Index | Corpus | File | Read by |
|---|---|---|---|
| `Semantic.pm` | help topics and app-action documents | `run/semantic_index.json` | the Guide and the voice router |
| `CodeIndex.pm` | source code and the claim-board jobs | `run/code_index.db` | the Coding agent |
| `MemoryIndex.pm` | Notes and appointment notes | `run/memory_index.db` | `find` and the CLI |

## What is indexed

- `notes.text` rows, newest first, skipping:
  - drafts (`uuid` starts with `appdraft_`),
  - tombstoned rows (`ost = 'deleting'`),
  - sealed notes (a base64 container with no whitespace and a `:::---:::` marker),
  - rows filed under a private app, and rows hidden by the current visibility
    rule.
- `appointments.notes`, `start_notes` and `end_notes`, newest first, with the
  same private and tombstone rules. A record with no note text is not indexed.

A chunk is one record, or one bounded part of a long record: paragraphs are
kept whole when they fit, a long paragraph is cut on sentence boundaries, and
the chunks overlap by about 120 characters. Each chunk carries a header with
the source, app and date, so a fragment is self-describing. The lexical half
stores every word of a bounded chunk, so a long, dense list keeps the phrase at
its end for the words-only query and the FTS mirror; only a query is held to
80 words.

The index stores a **pointer and a short excerpt**, never a second full copy of
the record. At query time the live row is read again through the same
visibility rules the rest of the house uses; a record deleted or hidden after
the build cannot be named by a stale vector.

Private apps are excluded at build time even while a fingerprint grant is live.
A plaintext index on disk is not a private place. A private note therefore does
not answer a memory query; that is the correct trade, not an oversight.

## Build and query

```sh
# incremental build; unchanged chunks keep their vectors
perl scripts/memory_index.pl --build

# build only when a record is newer than the index
perl scripts/memory_index.pl --if-due

# inspect
perl scripts/memory_index.pl --report

# ask by meaning
perl scripts/memory_index.pl --query "what tile did we pick for the kitchen"

# a machine with no embedder, or a test
perl scripts/memory_index.pl --build --backend lexical
```

The default model is `granite-embedding:278m` (768-d), the model the house's
embed hub already serves for the code index. It tied `all-minilm` on the record
fixture, and keeping one model warm is cheaper than loading a second. The
setting `mail/memory_index_model` overrides it per house; on a machine with a
local CPU, `all-minilm` builds and queries several times faster. The code index
keeps the same granite model, so the hub loads one embedder for both.

The query score is the hybrid shape the code index uses, now with IDF weights
and rank fusion: cosine, an IDF-weighted lexical score over the chunk's words
plus a lighter title-words match, and BM25 when SQLite has FTS5, are ranked
separately and fused by reciprocal rank fusion (k=60, 0.40 vector / 0.30
lexical / 0.30 BM25; without FTS5 0.60 / 0.40). The lexical half compares the
stored words as one haystack instead of rebuilding a hash per row, and query
embeddings are cached by model and text. A model outage degrades to the
lexical half and sets `degraded => 1`; it does not fail the turn.

A query fetches only metadata first, narrows a large index to the lexical and
BM25 leaders, then fetches and unpacks vectors for the candidate set (PDL is
used when installed). Top matches are read live in batched `uuid in (...)`
queries per source instead of one query per match, and `memory_index_when` uses
one zone lookup per build/query.

The build is incremental in the DNA sense: it reads each row's metadata with
its vector, upserts only changed rows (including title/line metadata), deletes
removed ids, keeps the FTS mirror in step with the delta, and stores the record
and chunk counts in `meta`. A model build keeps each completed embedding batch
in a sidecar beside the index, so a killed build resumes instead of starting
over; the old index stays readable until the new one is committed. Version 4
adds `title_words` and upgrades an existing index in place while reusing its
vectors.

## How the Guide uses it

`Manager::help_search` (`lib/JawnOS/Manager/Part01.pm`) is the read behind the
Guide's `find` action. After the exact search and the measure search, if the
visible count is zero, it asks `subs::memory_index_query` for up to five
matches. It adds their apps and dates to the same result and appends a
`by meaning:` block to `help_search_summary`, the one-line report the model
reads.

This is deliberately a fallback. A lexical hit keeps its old answer, so the
new index cannot change a search that already worked. A missing, stale or
unreadable index is silent.

Example:

```text
find: backsplash colour
nothing found; by meaning: notes December 01, 2026 the green tile from the sample board
```

## Side-by-side benchmark

`qa/memory-index/bench.pl` runs the shipped
`memory_index_build -> memory_index_query` path over a synthetic fixture
(`qa/memory-index/fixture.json`), builds a temporary index under `/tmp`, and
reports top-1, top-3, top-5 and MRR per query shape. It compares the lexical
baseline with `all-minilm` and `granite-embedding:278m`. It never reads or
writes the live database or `run/memory_index.db`.

```sh
perl -Ilib qa/memory-index/bench.pl --self-test
perl -Ilib qa/memory-index/bench.pl
perl -Ilib qa/memory-index/bench.pl --models all-minilm,granite-embedding:278m --json
```

The self-test uses the lexical backend and needs no Ollama. On the committed
fixture (27 queries), the `all-minilm` run after the IDF/RRF/title-words change
ranked 27/27 at top-1 with MRR 1.000; the lexical self-test still passes. The
`dense-list` query puts its phrase past the old 80-word lexical ceiling; the
lexical half indexes the whole bounded chunk and answers it. `all-minilm`
built and queried faster on a local CPU. The house default is granite because
its embed hub already serves that model for code; the setting moves a machine
to `all-minilm` when build speed matters more than keeping one model warm.

## The help index, separately

The help index (`Semantic.pm`) still defaults to `nomic-embed-text`. The new
`qa/help-semantic/bench.pl` compares `all-minilm`, `nomic-embed-text` and
`granite-embedding:278m` over a synthetic help catalogue. On its 39-query
fixture, `nomic-embed-text` ranked 36/39 at top-1, while `all-minilm` and
`granite-embedding:278m` each ranked 34/39. That agrees with the older measured
set in `docs/semantic-retrieval.md`, which rejected `all-minilm` at 16/24. The
default is therefore left at `nomic-embed-text` until the house's own
paraphrases say otherwise; the benchmark exists to make a change measurable
rather than anecdotal.

## Native retrieval import (jawnql slice 11)

`scripts/jawnql_import_retrieval.pl` copies the derived rows of the three local
indexes (`run/memory_index.db`, `run/code_index.db`, `run/semantic_index.json`)
into the native jawnql-service `retrieval_index` collection without altering the
source index files or the live house database (SQLite is opened read-only with
`PRAGMA query_only = ON`):

- memory chunks are grouped per record (`note:<uuid>` / `appointment:<uuid>`
  pointer, app, kind, ts, title and the excerpt/words text);
- code chunks become `path:start-end` pointers (or `job:<id>` / `message:<id>`
  for the claim-board jobs and messages) with kind `source`/`job`/`message` and
the words line as text;
- semantic documents carry their id as pointer plus kind, action_kind, app,
title, text and their dense vector when the row has one.

Each row is one deterministic `retrieval_index` JSONL line (keys `action_kind`,
`app`, `index`, `kind`, `pointer`, `text`, `title`, `ts`, `uuid`, optional
`vector`, `visibility`; storage key `index:pointer`). Watermarks are recorded
in `retrieval_manifest.json` (memory `built_at`/`source_watermark`, code
`indexed_commit`/`built_at`, semantic `built_at`/`source_hash`, source file
sizes/mtimes and per-index row sha256) so a later run can prove freshness:

```sh
# inspect the counts only
perl scripts/jawnql_import_retrieval.pl --dry-run --json

# write the rows + manifest under run/retrieval-import
perl scripts/jawnql_import_retrieval.pl --write

# prove the written rows still match the local indexes (exit 1 on drift)
perl scripts/jawnql_import_retrieval.pl --verify --json

# push every row to a running jawnqld via Commit retrieval_index
perl scripts/jawnql_import_retrieval.pl --socket "$XDG_RUNTIME_DIR/jawnqld.sock"
```

The service answers `Opcode::Retrieval = 16` searches over those rows
(`docs/jawnql.md`, slice 11); `t/jawnql-retrieval-import.t` pins the fixture
rows, canonical JSONL key order, manifest watermarks, stale/tamper detection and
the fake-socket `Commit` path. Remainder on slice 11: an automatic freshness
tick that re-pushes changed rows, and the retrieval latency/memory scorecard
row.

## Tests

- `t/1434-memory-index.t` — the pure helpers, a lexical build and query, an
  incremental model build with a deterministic stand-in embedder, the report,
  and the `find` fallback summary.
- `t/1435-qa-semantic-bench.t` — both fixtures are valid, every expected id is
  in its corpus, and both benchmarks pass `--self-test` without Ollama.
- `t/91-domain-loader-qa.t` — every new `memory_index_*` helper is mapped in
  `lib/JawnOS/Domain/Loader.pm`.
- `t/jawnql-retrieval-import.t` — the native `retrieval_index` importer over
  memory/code/semantic fixtures, its manifest watermarks, verify drift and the
  fake jawnqld Commit push.

## Next

- The slow loop calls `memory_index_tick` (`perl/jobs.pl`, beside the semantic
  and code ticks). It builds on a server or computer only; `mail/memory_index_enabled`
  overrides that. A phone or tablet leaves the build to the house.
- Measure the fallback on the house's own misses from `guide_audit.pl` (no
  `--days`; it starts at the audit marker) before adding mail or chat to the corpus.
- A `recall`-shaped prompt block that cites the record by app and date, once
  the model path is ready to choose between `find`, `records` and memory.

## Retrieval seam (jawnql slice 11, job 00000872)

The Guide/voice retrieval migration seam is one pointer/excerpt item shape across
the three indexes, each with a live-readback wrapper:

- `memory_index_retrieve($text, %opts)` (MemoryIndex.pm) wraps `memory_index_query`,
  which re-reads each matched record live through `memory_index_record_text`, so
  tombstoned, private-app, hidden and sealed/unreadable rows are excluded; each
  item is `{ index => 'memory', pointer => 'note:<uuid>' | 'appointment:<uuid>',
  title, excerpt, when, score }`.
- `code_index_retrieve($text, %opts)` (CodeIndex.pm) wraps `code_index_query`:
  a source chunk points at `path:start-end` and its lines are read back from the
  live checkout (a missing file is dropped); a job/message chunk keeps its store
  id `job#<id>` / `message#<id>` and is dropped when its record file is gone.
- `semantic_index_retrieve($text, %opts)` (SemanticIndex.pm) wraps
  `semantic_query` (Semantic.pm) over the help/app-action corpus.

The pure item mappers (`*_retrieval_item`) are pinned by `t/2295-jawnql-retrieval-seam.t`;
the native jawnql retrieval API replaces the queries behind the same pointers.

Migrated Guide/voice call sites (slice 11 remainder, job 00000889):
`semantic_scope` (Semantic.pm, used by the Guide and VoiceFunnel) reads
`semantic_index_retrieve`; `guide_contract_candidates` (GuideContract.pm)
reads the semantic and memory seams; `pen_room_sense_answer` (Sent.pm) reads
the semantic and code seams, so a code chunk whose file is gone is dropped
instead of named. The semantic seam item therefore also carries
`action_kind` (the read/write intent guard) and falls back to the app as
its topic when a match has no document id. Two readers deliberately stay
off the seam: `code_index_context` needs the whole live range through
`coding_read_range` (the seam excerpt is capped at 400 chars), and
`Query.pm` `_records_note` already re-reads live rows through
`notes_fts_search` plus its SQL tombstone/visibility filters; the Guide's
semantic re-rank likewise embeds live ledger rows, not an index. The two
Manager raw sites now read through the retrieval seam too: `Manager::help_search`
by-meaning fallback (`lib/JawnOS/Manager/Part01.pm`) calls `memory_index_retrieve`
and the Coding agent's code sense (`lib/JawnOS/Manager/Part29.pm`) calls
`code_index_retrieve` with the live checkout as `repo`. The remaining
service-side work
is the native hybrid (BM25 + quantized vector) retrieval API behind
these wrappers in `docs/jawnql.md` slice 11/13; the Perl pointers and
their live read-back do not change when it lands.

## Retrieval API seam (jawnql slice 11, job 00000716)

The Guide/voice index reads share one seam (`semantic_index_retrieve`,
`memory_index_retrieve`, `code_index_retrieve`), and slice 11 gives that seam
an injectable jawnql retrieval bridge (`jawnql_retrieval_service_set`) plus
structured filters and one-call `retrieval_search`. When the native jawnql
retrieval API is wired (hybrid BM25 + quantized vector rerank over the real
database) its bridge coderef is installed once; each seam asks it first and
falls back to the local index query when it is absent, declines or raises. The
shared filters are `uuid`, `app`, `type`/`kind`, `action_kind`, `from`/`to`
(epoch ms on a memory match's `ts`) and the privacy gates `visible_app` /
`app_allow`; pointers keep their live-row read-back and private/sealed/
tombstone exclusions. The socket-installed bridge
(`jawnql_retrieval_socket_install` from `JAWNQL_SOCKET`/
`misc/minion_jawnql_socket`) speaks `Opcode::Retrieval` over the jawnqld local
socket and answers the bridge `{ ok, pointers }` shape; `t/2295-jawnql-retrieval-seam.t`
pins the install, the request fields and the live read-back over a fake
jawnqld socket. `retrieval_search` runs one indexed request across the
requested indexes and returns one ranked, deduped pointer list.
Leaf/hub split (decision 20): `retrieval_search` accepts `recent_ms`/`now`
to withhold a memory hit older than the recent local window and `hub` as a
coderef called `('deep', $text, %opts)` when a hit was withheld, the list is
short of the limit, or `deep => 1`; hub hits pass the same structured/privacy
filters and merge by score, deduped, with `withheld`/`hub_asked` reported.
`freshness => 1` adds a per-index freshness report (`memory` stale/watermarks,
`code` stale/chunks/commit, `semantic` stale/built_at/model) for the local
fallback; the native bridge keeps its own change-feed maintenance.
Bridge answers are re-read live exactly like local hits:
`memory_index_retrieve` re-reads each bridge pointer through
`_memory_index_live_batch` (dropping hidden, private-app, sealed,
tombstoned and missing rows and refreshing title/excerpt/ts), and
`code_index_retrieve` re-reads each bridge pointer against the live checkout
(missing file or store record dropped, excerpt refreshed from the live lines).
Pinned by `t/2295-jawnql-retrieval-seam.t`.
