# Record-memory index benchmark

A read-only, side-by-side retrieval benchmark for
`lib/JawnOS/Domain/MemoryIndex.pm`, the index over the person's own Notes rows
and appointment notes. It runs the shipped path:

```
subs::memory_index_build  ->  subs::memory_index_query
```

The corpus is a synthetic fixture, never the live house database. The script
builds a temporary SQLite index under `/tmp` from `fixture.json`, scores every
query against its expected record uuid, and reports top-1, top-3, top-5 and
MRR, overall and per query shape.

## Why `all-minilm`

Record memory defaults to **`all-minilm`**. The code index keeps
**`granite-embedding:278m`** as its default, but the two corpora differ in
shape: source chunks are long and comparatively few, while record memory is
short and grows one note at a time. At build time the record index pays the
embedding cost for every note and every appointment note, and at query time it
embeds a person's short question before the UI can answer. Speed matters more
there than the last point of rank.

`all-minilm` is therefore the speed choice for record memory. The benchmark
exists to make the quality side of that tradeoff visible on a fixed fixture:
run both models and read the table. The fixture is not tuned to favor either
model. When the two tie on rank, the build and query milliseconds are the
deciding evidence; when they differ, the per-shape rows show where the extra
cost buys an answer. If a machine's notes show `granite-embedding:278m` clearly
ahead on the shapes that matter, the setting `memory_index_model` can be
changed without touching the code.

## What it reads and writes

- **Reads** the synthetic `fixture.json` beside this README.
- **Writes** only `/tmp/bench-memory-*.db` (plus SQLite `-wal`/`-shm`
  sidecars). It never writes `run/memory_index.db` and never touches
  `database/jawnos.db`.
- A fixture has no live row for the query to fetch back. The benchmark uses the
  API's `allow_index_text => 1` seam so the query reads the indexed excerpt.
  A real build never sets that option; the live row is always re-read through
  the normal visibility rules.
- The benchmark stubs `subs::database_grabber` to return no handle. That keeps
  the query's live-record lookup empty and guarantees no accidental read of the
  live database. It also neutralizes `settings_grabber` and `log_writer`, so a
  missing database cannot mint a settings row or recurse through the logger.
  This is a benchmark harness, not a code path the app runs.

Ollama is reached at the local daemon by default
(`http://127.0.0.1:11434/api/embed`). Set `JAWNOS_OLLAMA_EMBED_URL` to point at
another endpoint. If the endpoint is unavailable, each model is reported as
skipped with an error object; the benchmark still exits 0. `--self-test` never
calls Ollama.

## Usage

```sh
perl qa/memory-index/bench.pl --self-test
perl qa/memory-index/bench.pl
perl qa/memory-index/bench.pl --models all-minilm
perl qa/memory-index/bench.pl --json
perl qa/memory-index/bench.pl --backend lexical
```

Options:

| Option | Meaning |
| --- | --- |
| `--root DIR` | Checkout to run against (default: this script's repo root). |
| `--fixture FILE` | Synthetic document/query file (default: `fixture.json` beside the script). |
| `--models a,b,c` | Ollama embedding models to compare (default: `all-minilm,granite-embedding:278m`). |
| `--backend NAME` | `lexical` (words only, no embedder) or `ollama` (default). |
| `--limit N` | Matches per query, 5–20 (default 5, the minimum that can measure top-5). |
| `--json` | Print one JSON object instead of the table. |
| `--self-test` | Build a lexical index, assert a known top-1 answer, print `self-test ok`. |
| `--help` | Usage text. |

The lexical backend builds a words-only index with no embedder. It is the
self-test path and also a useful floor: a model should beat it on paraphrase
and person shapes.

## Fixture shape

`fixture.json` holds 19 synthetic personal records and 26 queries. Records are
Notes and appointment notes only; names, places and dates are invented.

```json
{
  "documents": [
    {
      "source": "note",
      "uuid": "n01",
      "app": "notes",
      "ts": 1741046400000,
      "text": "...",
      "title": "optional"
    }
  ],
  "queries": [
    { "q": "a natural phrase", "expect": "n01", "group": "direct" }
  ]
}
```

Query shapes:

- `direct` — words from the record.
- `paraphrase` — the same fact in different words.
- `date` — a date, weekday or cadence.
- `person` — a named person or role.
- `topic` — a subject or task.

Each query names exactly one expected uuid. A record the corpus did not return
in the top `--limit` is reported as rank 0 and counts as a miss; it is never
silently skipped.

## Output

The readable table has one row per model: dimension, chunk count, build
seconds, average query milliseconds, top-1/3/5 and MRR. A second section repeats
top-1/3/5 and MRR for each query shape. `--json` emits the same data as one
object, including per-group scores and every non-top-1 miss with the uuids that
did rank.

## Self-test

```sh
perl -Ilib qa/memory-index/bench.pl --self-test
# self-test ok
```

The self-test builds a lexical index from the fixture (no Ollama), runs a known
query whose terms occur only in record `n11`, and asserts that record ranks
first. It exits non-zero with a diagnostic if the build or the ranking fails.
