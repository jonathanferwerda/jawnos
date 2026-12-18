# Guide help semantic index benchmark

A read-only, side-by-side comparison of the embedders behind the Guide's help
semantic index (`lib/JawnOS/Domain/Semantic.pm`). It builds the same synthetic
help catalogue with each candidate and scores retrieval quality, build time,
query time and index size.

`nomic-embed-text` is the current measured default: it is the model the
comparison in `docs/semantic-retrieval.md` picked (best on the simple set, and
its full body is worth the build time). `all-minilm` is the faster candidate
being considered for the help index; this harness exists to measure that
trade-off on one fixture rather than argue it from a single old number.

The fixture is **synthetic**: 22 short help topics (Accounting, Appointments,
Music, Notes, Health, Network, Backup, Photos, Mail, Calendar, Contacts, Tasks,
Budget, Weather, Recipes, Grocery list, Devices, Security, Updates, Printing,
Travel, Home) and 39 queries. Every query names one expected topic id and one
of four shapes: `direct`, `paraphrase`, `typo`, `multi-word`. It contains no
house data and no real personal details.

The harness never reads or writes the live house catalogue (`semantic_documents()`)
and never writes the live index. Only the synthetic fixture is indexed, into temp
files under `/tmp/bench-help-*.index.json`; each run overwrites its own file.

## Run

```sh
# Compare the three default candidates through the local Ollama
perl -Ilib qa/help-semantic/bench.pl

# Machine form
perl -Ilib qa/help-semantic/bench.pl --json

# The offline hashed baseline alone (no Ollama)
perl -Ilib qa/help-semantic/bench.pl --backend hashed

# One or two models
perl -Ilib qa/help-semantic/bench.pl --models all-minilm,nomic-embed-text

# Validate the fixture and the shipped hashed path, no network
perl -Ilib qa/help-semantic/bench.pl --self-test
```

Options:

| Option | Meaning |
|---|---|
| `--root DIR` | JawnOS checkout to load (default the worktree containing the script) |
| `--fixture FILE` | corpus and queries (default `fixture.json` beside the script) |
| `--backend NAME` | `ollama` (default) or `hashed` |
| `--models a,b,c` | Ollama embedding models; default `all-minilm,nomic-embed-text,granite-embedding:278m` |
| `--model NAME` | one model, repeatable |
| `--limit N` | matches to score, clamped to at least 5 (default 5) |
| `--dim N` | hashed index width (default 512) |
| `--json` | print one JSON object |
| `--self-test` | build the hashed baseline, assert a known paraphrase, no Ollama |
| `--help` | usage |

A `hashed` baseline is part of the comparison when `--backend hashed` is used;
`--self-test` exercises that baseline directly. The default model run compares
only the Ollama candidates.

## What is measured

One row per embedder:

- **top-1 / top-3 / top-5** — how often the expected topic lands in that
  window, overall and per query shape. Counts and percentages are both in the
  JSON.
- **MRR** — mean reciprocal rank; a miss is 0.
- **build s** — `subs::semantic_build` wall time, after a one-text warmup for a
  model so a cold model load is not charged to the build.
- **query ms** — mean wall time of `subs::semantic_query` across the fixture.
- **index KB** — the temp index file size, plus `dim`, `embedded` and its
  `path` in the JSON.

The table lists the misses and the top ids each query actually returned in the
JSON (`misses`), so a change can be inspected rather than guessed at.

## Ollama and skips

The model backend reads `JAWNOS_OLLAMA_EMBED_URL`, defaulting to
`http://127.0.0.1:11434/api/embed`. When the endpoint is down, the model is
missing, or no key is set, that model's row is a clean object:

```json
{ "backend": "ollama", "model": "all-minilm", "ok": 0, "skipped": 1,
  "error": "Connection refused" }
```

The other candidates still run, and the process exits 0 so a scheduled or CI
call can record the skip. `--self-test` makes no embedding call at all.

## Self-test

`--self-test` loads the shipped domain layer the way `t/1211` does, builds the
hashed index from `fixture.json`, runs every fixture query, and asserts that the
known paraphrase

> "keep a copy of everything in case the drive dies"

ranks its target `backup` in the top three. It prints `self-test ok` and exits
non-zero on any fixture, build, query or ranking failure. It needs no Ollama,
key or network.

## Reading the numbers

This is a direction test on a small synthetic corpus, not the live catalogue
and not a CI accuracy gate. The hashed baseline is lexical (with a small synonym
map and stemming), so the `typo` shape is expected to be its weak spot; the
paraphrase and multi-word shapes are where a neural embedder should separate.
Compare models on the same fixture and the same machine, and treat a small
difference as noise until it repeats. The measured history, the phone numbers
and the body-vs-head experiment live in `docs/semantic-retrieval.md`.
