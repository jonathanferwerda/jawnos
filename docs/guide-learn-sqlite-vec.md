# Guide learning benchmark: sqlite-vec retrieval vs weighted memory and perceptron

At v0.1.4418 the Guide's learned action hint is a bounded weighted word-overlap
memory, and the measured alternatives are a pure-Perl perceptron and a pure-Perl
dense matrix (`scripts/guide_learn_bench.pl`, `docs/guide-learn-bench.md`). This
page records a fourth candidate: **nearest-neighbour retrieval through
sqlite-vec**, with a majority vote over the `k` nearest training turns as the
classifier. The question is whether a vector index adds anything over the
existing models at the volume the house actually has.

The benchmark is `qa/guide_learn_sqlite_vec.py`. It is read-only, needs no
database, and reuses the same 60-row fixture, the same chronological and
leave-one-out splits, and the same metrics as the Perl benchmark.

Regenerate the fixture from the Perl source:

```
perl -MJSON::PP -e 'do "./scripts/guide_learn_bench.pl" or die $@; \
  print JSON::PP->new->canonical->encode(guide_learn_fixture_rows());' \
  > /tmp/guide_learn_fixture.json
```

Reproduce:

```
python3 qa/guide_learn_sqlite_vec.py                    # self-test (stdlib only)
/tmp/jawnos-vec-venv/bin/python qa/guide_learn_sqlite_vec.py        # TF-IDF/SVD
/tmp/jawnos-vec-venv/bin/python qa/guide_learn_sqlite_vec.py --st   # sentence-transformers
/tmp/jawnos-vec-venv/bin/python qa/guide_learn_sqlite_vec.py --json # one JSON object
```

## Method

- **Data.** The default fixture is `/tmp/guide_learn_fixture.json`
  (`--fixture PATH`): 60 hand-written labelled turns over ten actions, six
  paraphrases each, round-robin. It is the only labelled data available — see
  *Data* below.
- **Splits.** Identical to the Perl benchmark. Chronological is the first 70%
  train, last 30% test (`ntest = int(n*(1-frac)+0.5)`, clamped), giving 42 train
  / 18 test. Leave-one-out holds out each turn once (59 train / 60 predictions).
  The split functions are pure standard library and pinned by `--self-test`.
- **Embedding (default).** TF-IDF with word 1–2 grams, then `TruncatedSVD` to
  `--svd-dim` (default 128), then row-normalised. TF-IDF and SVD are **fit on
  each fold's training turns only**, so a held-out question never shapes the
  vocabulary, the IDF weights or the projection. With so few training rows the
  effective width is capped by the sample count: 42 dimensions chronologically,
  59 under leave-one-out, even though 128 is requested.
- **Embedding (`--st`).** `sentence-transformers` with
  `all-MiniLM-L6-v2` (384 dimensions, normalised). The model is pretrained and
  data-independent, so it is encoded once and sliced per fold.
- **Index.** A `vec0` virtual table holds the fold's training vectors plus the
  action as metadata. Each held-out question is matched once for
  `k = max(k)`, ordered by L2 distance; because the vectors are normalised this
  ranks the same as cosine similarity. Votes for `k = 1, 3, 5` are taken from
  that one neighbour list.
- **Vote.** Majority label among the first `k` neighbours, ties broken by the
  lexicographically smallest label — the same `count desc, label asc` rule as
  Perl's `guide_learn_majority`.
- **Metrics.** Accuracy (a missing prediction is a miss), macro-F1 over the
  held-out classes, coverage, average latency for one match-plus-vote in
  microseconds, and per-vector / index byte size. `--self-test` validates the
  split, metric and vote logic on a tiny inline fixture.

## Install

A local venv, never the system Python:

```
python3 -m venv /tmp/jawnos-vec-venv
/tmp/jawnos-vec-venv/bin/pip install sqlite-vec numpy scikit-learn
# optional, sentence-transformers:
/tmp/jawnos-vec-venv/bin/pip install sentence-transformers
```

Measured on this box (Python 3.13.5): `sqlite-vec 0.1.9`, `numpy 2.5.5`,
`scikit-learn 1.9.1`. The optional `sentence-transformers` install **succeeded**
(`sentence-transformers 6.3.0`), and `all-MiniLM-L6-v2` downloaded and encoded
without trouble (the ~90 MB model is fetched into the HuggingFace cache on first
use). Nothing was installed into system Perl or system Python.

## Data

**The live ledger (3 Dec 2026).** `guide_turn` holds 43 turns, all 43 acting,
but **0 labelled successes** under the success predicate (37 have no verdict and
no outcome; 6 have outcome `ran`). No model can be trained on it, and the live
hint is silent. The fixture is therefore the only labelled data, and the numbers
below are fixture numbers, not house numbers.

**The fixture.** 60 turns, ten actions, six paraphrases each, the topic and
window app a ledger row would carry, some rows deliberately missing the
categorical fields. See `docs/guide-learn-bench.md` for the full description.

## Numbers

Chronological split (42 train / 18 test), retrieval rows from this benchmark:

| method | k | accuracy | macro-F1 | coverage | latency | vector size |
|---|---|---|---|---|---|---|
| TF-IDF/SVD (42-dim) | 1 | 72.2% | 0.647 | 100% | ~106 µs | 168 B |
| TF-IDF/SVD (42-dim) | 3 | 50.0% | 0.469 | 100% | ~106 µs | 168 B |
| TF-IDF/SVD (42-dim) | 5 | 55.6% | 0.557 | 100% | ~106 µs | 168 B |
| MiniLM (384-dim) | 1 | 72.2% | 0.653 | 100% | ~249 µs | 1,536 B |
| MiniLM (384-dim) | 3 | 61.1% | 0.583 | 100% | ~249 µs | 1,536 B |
| MiniLM (384-dim) | 5 | 66.7% | 0.627 | 100% | ~249 µs | 1,536 B |

Leave-one-out (59 train / 60 predictions):

| method | k | accuracy | macro-F1 | coverage | latency | vector size |
|---|---|---|---|---|---|---|
| TF-IDF/SVD (59-dim) | 1 | 55.0% | 0.551 | 100% | ~434 µs | 236 B |
| TF-IDF/SVD (59-dim) | 3 | 48.3% | 0.501 | 100% | ~434 µs | 236 B |
| TF-IDF/SVD (59-dim) | 5 | 53.3% | 0.541 | 100% | ~434 µs | 236 B |
| MiniLM (384-dim) | 1 | 63.3% | 0.640 | 100% | ~410 µs | 1,536 B |
| MiniLM (384-dim) | 3 | 66.7% | 0.646 | 100% | ~410 µs | 1,536 B |
| MiniLM (384-dim) | 5 | 66.7% | 0.651 | 100% | ~410 µs | 1,536 B |

Index size is the training vectors only: ~6.9 KB (TF-IDF/SVD, chronological),
~13.6 KB (LOO), ~63 KB and ~88.5 KB (MiniLM). Latency is noisy on this shared
box (the TF-IDF LOO figure ranged ~430–970 µs across runs); the ordering against
pure Perl does not change.

Next to the existing benchmark (best row per model):

| model | chrono accuracy | chrono macro-F1 | LOO accuracy | LOO macro-F1 | size |
|---|---|---|---|---|---|
| weighted memory | 61.1% | 0.656 | 43.3% | 0.486 | 42–59 turns |
| perceptron (pure Perl) | **77.8%** | **0.767** | **83.3%** | **0.851** | ~1 KB |
| matrix (pure Perl) | 77.8% | 0.767 | 75.0% | 0.758 | ~40 KB |
| sqlite-vec, TF-IDF/SVD | 72.2% | 0.647 | 55.0% | 0.551 | 7–14 KB |
| sqlite-vec, MiniLM | 72.2% | 0.653 | 66.7% | 0.651 | 63–89 KB |

## Verdict

1. **Is sqlite-vec a classifier, and does it add anything over the perceptron
   or weighted memory at this size?** sqlite-vec is *retrieval*: it answers
   "which labelled turns are nearest", not "which action is this". The vote over
   `k` neighbours is the actual classifier, and at 60 rows it lands between the
   two existing baselines. It beats the weighted memory under leave-one-out
   (55–67% vs 43%) and roughly matches or edges it chronologically, but it
   **loses to the tiny pure-Perl perceptron on both splits** (72% vs 78%
   chronological; 55–67% vs 83% LOO). So no: at this volume the vector index
   adds no accuracy over the perceptron, which is also far smaller and faster.
2. **TF-IDF/LSA through `vec0` vs a sentence-transformer embedding.** The
   TF-IDF/SVD path is cheap (168–236 B per vector, no model download) but weak
   under LOO, where it collapses to the number of training rows and cannot
   generalise across paraphrases (48–55%). MiniLM's pretrained semantics
   generalise better (63–67% LOO) at 6.5–7× the bytes and the cost of PyTorch
   plus a 90 MB model. Neither reaches the perceptron. In both cases `vec0`
   itself is incidental — it is a fast, small L2 index; the accuracy comes from
   the embedding, and the embedding is not better than the learned linear model.
3. **Dependency/runtime cost of shipping.** High relative to the win. The
   minimum set is a Python 3 runtime plus `numpy`, `scikit-learn` and the
   `sqlite-vec` native extension; sentence-transformers adds PyTorch,
   `transformers`, `tokenizers`, `huggingface-hub` and a model download to every
   machine, with hundreds of MB resident. Query latency here is 106–434 µs
   against 24–36 µs for the pure-Perl perceptron, and JawnOS would gain a Python
   sidecar to supervise and a model-distribution path it does not have today.
   The perceptron it would replace is ~1 KB of weights and no new runtime.
4. **Recommendation: keep the Perl path.** Do not adopt a Python/sqlite-vec
   sidecar now. The measured retrieval model does not beat the pure-Perl
   perceptron, the only labelled data is a hand-written 60-row fixture, and the
   live ledger still has zero labelled successes. Revisit later only if the
   ledger grows enough that a fixed-feature perceptron saturates, or if
   near-duplicate/semantic recall of past turns becomes valuable in its own
   right — and then prefer a native/pure-Perl embedding path over a Python
   sidecar. `vec0` is the cheap part; the Python + embedding stack is the cost.

The honest caveat is the same as the Perl page: the fixture is hand-written, so
every model's margin is optimistic. The gate for acting on any of this is real
`guide_turn` rows rated good or confirmed, which `perl scripts/guide_audit.pl
--days 7` already counts.

## Related

- The weighted-memory, perceptron and PDL benchmark:
  `scripts/guide_learn_bench.pl`, `docs/guide-learn-bench.md`.
- The learned layer and its intended next steps: `docs/guide-learning.md`.
- The test: `t/598-guide-learn-vec.t` (self-test always; full benchmark only
  when the system python3 has numpy, sqlite-vec and scikit-learn).
