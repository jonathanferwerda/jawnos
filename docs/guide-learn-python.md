# Guide learning: Python ML vs the pure-Perl predictor

At v0.1.4418 the Guide's learned action hint is still a bounded weighted
word-overlap memory, and `scripts/guide_learn_bench.pl` (report:
`docs/guide-learn-bench.md`) shows that a small pure-Perl perceptron beats it on
the benchmark fixture. This page asks the next question: **do standard Python ML
tools beat the pure-Perl models on the same data and splits?** The benchmark is
`qa/guide_learn_python_bench.py`.

It is read-only. It reads the fixture JSON (never the live ledger), fits models
in memory and writes nothing unless `--json` names a path.

## Data

- **The fixture.** 60 hand-written labelled turns over ten actions the Guide
  actually uses (`money`, `agenda`, `recall`, `measure`, `records`, `person`,
  `find`, `weather`, `play_music`, `open_app`), six paraphrases each, in
  round-robin order, with the topic and window app a ledger row would carry.
  Some rows deliberately omit the topic or app so a model cannot pass on the
  categorical features alone. It is dumped at `/tmp/guide_learn_fixture.json`.
- **The live ledger (3 Dec 2026).** `guide_turn` holds 43 turns but **0 labelled
  successes** under the success predicate (37 have no verdict and no outcome,
  6 have outcome `ran`, unconfirmed). `guide_turn_action_hint` is silent on this
  machine, and no model — Perl or Python — can be trained on zero labels. The
  fixture is therefore the only labelled data, and every number below is
  fixture-only.

Regenerate the fixture from the Perl benchmark (identical data for both runs):

```
perl -MJSON::PP -e 'do "./scripts/guide_learn_bench.pl" or die $@; \
  print JSON::PP->new->canonical->encode(guide_learn_fixture_rows());' \
  > /tmp/guide_learn_fixture.json
```

## Method

The Python benchmark mirrors `scripts/guide_learn_bench.pl`:

- **Features.** The question's words plus one `topic_<x>` token and one
  `app_<x>` token when present — the same information the Perl perceptron's
  hashed feature set carries. TF-IDF (`stop_words="english"`, sublinear TF).
- **Splits.** Chronological: first 42 train / last 18 test
  (`int(n*(1-0.7)+0.5)`, exactly the Perl formula). Leave-one-out: 60 folds of
  59 train / 1 test.
- **Metrics.** Accuracy (an abstention counts as a miss), macro-F1 over the
  classes present in the held-out truth (an undefined prediction is a miss and
  never a prediction — a line-for-line port of `guide_learn_macro_f1`),
  coverage, average per-prediction latency (each test row predicted on its own,
  as Perl does), and model size (pickle bytes; for embeddings the classifier
  only, with the embedder weights called out separately).

Models compared: TF-IDF + logistic regression; TF-IDF + linear SVC; TF-IDF + kNN
(cosine, k = 1/3/5); TF-IDF → TruncatedSVD (LSA, 20 components) + logistic
regression; TF-IDF → a small MLP (one 64-unit hidden layer); and, because the
optional stack did install, `all-MiniLM-L6-v2` embeddings + logistic regression
and kNN. A majority baseline anchors the scale.

## Install (local venv only — never system Python)

```
python3 -m venv /tmp/jawnos-py-venv
/tmp/jawnos-py-venv/bin/pip install numpy scikit-learn
# optional, large:
/tmp/jawnos-py-venv/bin/pip install sentence-transformers
```

Run:

```
python3 qa/guide_learn_python_bench.py --self-test        # stdlib only
/tmp/jawnos-py-venv/bin/python qa/guide_learn_python_bench.py \
    --fixture /tmp/guide_learn_fixture.json --json /tmp/guide-learn-python.json
```

The **sentence-transformers attempt succeeded** within the ~10-minute box:
`torch 2.15.0+cu132` came with it, the venv grew to **5.8 GB**, and the
`all-MiniLM-L6-v2` weights (~88 MB on disk) downloaded and loaded. It is heavy
but it is not required; the script skips embeddings cleanly when the import
fails.

## Numbers

Chronological split (fixture, 42 train / 18 test):

| model | accuracy | macro-F1 | coverage | latency | size |
|---|---|---|---|---|---|
| weighted memory (Perl) | 61.1% | 0.656 | 61.1% | 167 µs | 42 turns |
| perceptron (Perl) | 77.8% | 0.767 | 100% | **24 µs** | ~0.9 KB |
| matrix (pure Perl) | 77.8% | 0.767 | 100% | 236 µs | ~40 KB |
| TF-IDF + LogReg | **94.4%** | 0.933 | 100% | 790 µs | 11 KB |
| TF-IDF + LinearSVC | **94.4%** | **0.947** | 100% | 786 µs | 11 KB |
| TF-IDF → LSA(20) + LogReg | **94.4%** | **0.947** | 100% | 975 µs | 21 KB |
| TF-IDF → MLP(64) | **94.4%** | 0.933 | 100% | 764 µs | 229 KB |
| TF-IDF + kNN(k=1) | 88.9% | 0.880 | 100% | 2.6 ms | 6 KB |
| TF-IDF + kNN(k=5) | 88.9% | 0.883 | 100% | 2.4 ms | 6 KB |
| MiniLM + LogReg | 83.3% | 0.813 | 100% | 11.8 ms | 16 KB (+88 MB weights) |
| MiniLM + kNN(k=3) | 83.3% | 0.813 | 100% | 9.3 ms | 64 KB (+88 MB weights) |
| majority baseline | 5.6% | 0.011 | 100% | 0.4 µs | 6 B |

Leave-one-out (fixture, one prediction per turn):

| model | accuracy | macro-F1 | coverage | latency | size |
|---|---|---|---|---|---|
| weighted memory (Perl) | 43.3% | 0.486 | 63.3% | 286 µs | 59 turns |
| perceptron (Perl) | 83.3% | 0.851 | 100% | **36 µs** | ~1.2 KB |
| matrix (pure Perl) | 75.0% | 0.758 | 100% | 312 µs | ~40 KB |
| TF-IDF + LogReg | 85.0% | 0.862 | 100% | 1.3 ms | 14 KB |
| TF-IDF + LinearSVC | 85.0% | 0.862 | 100% | 1.2 ms | 14 KB |
| TF-IDF + kNN(k=5) | 85.0% | 0.867 | 100% | 3.6 ms | 8 KB |
| TF-IDF → LSA(20) + LogReg | 85.0% | 0.855 | 100% | 1.5 ms | 26 KB |
| TF-IDF → MLP(64) | 85.0% | 0.862 | 100% | 1.1 ms | 285 KB |
| MiniLM + kNN(k=3) | **88.3%** | **0.874** | 100% | 21.9 ms | 90 KB (+88 MB weights) |
| MiniLM + LogReg | 81.7% | 0.808 | 100% | 83.2 ms | 16 KB (+88 MB weights) |
| TF-IDF + kNN(k=1) | 78.3% | 0.795 | 100% | 3.8 ms | 8 KB |

Per-prediction latency for every Python model is **20–900× the Perl
perceptron's 24–36 µs**; even the smallest TF-IDF pipeline costs ~0.8–1.5 ms,
because it pays per-call Python/scipy overhead the Perl hash lookup does not.

## Verdict

1. **Does any Python model beat the pure-Perl perceptron enough to justify a
   sidecar?** On accuracy/F1, no — not when the honest split is used. The
   chronological split shows 94.4% vs 77.8%, but that is 17/18 vs 14/18 on an
   18-row held-out tail. Under leave-one-out the best TF-IDF model reaches 85.0%
   vs the perceptron's 83.3% — a one-turn difference on 60 rows — and the
   MiniLM kNN's 88.3% is three turns with a 22 ms per-call cost. The gain is
   within fixture noise, while latency is one to three orders of magnitude
   worse and the deployment surface is far larger. **No sidecar is justified
   today.**

2. **Is the gain real or an artifact of the hand-written fixture?** It is an
   artifact of the fixture. The chronological advantage is exactly the weakness
   the Perl report already flags: six paraphrases per action share vocabulary,
   the round-robin order interleaves actions, and the last 18 rows are
   near-duplicates of earlier rows, so a regularised linear classifier that
   weights the whole vocabulary generalises "better" than an 8-epoch hashed
   perceptron. Leave-one-out — the stricter view — collapses the edge to one
   turn. Real paraphrase diversity is untested. **Deploy cost:** a Python
   runtime plus a ~1 GB (CPU-only torch) to 5.8 GB (CUDA torch) environment,
   scikit-learn/model files of 10–285 KB (or ~88 MB for MiniLM), process
   startup measured in seconds, and 0.8–22 ms per prediction versus 24–36 µs in
   Perl. That is a large, always-on dependency for a prompt hint.

3. **Does a neural model (MLP or sentence-transformer embeddings) change the
   answer at this volume?** No. The MLP ties the linear models (94.4%
   chronological, 85.0% LOO) while shipping a 229–285 KB model. MiniLM
   embeddings are competitive under LOO (88.3% kNN) but worse chronologically
   (83.3%) and cost ~90 MB of weights plus 9–83 ms per call. At 60 rows the
   neural and embedding models neither reliably beat TF-IDF linear models nor
   come close to the Perl model's cost. They would only matter with far more
   labelled turns and a much larger, more varied vocabulary.

4. **Recommendation: keep the Perl path.** Keep the weighted memory now and,
   when the ledger accumulates labelled successes, add the **pure-Perl
   perceptron** behind `guide_turn_action_hint` as `docs/guide-learn-bench.md`
   already recommends. Do not adopt a Python sidecar at this volume: the LOO
   difference is one to three turns on a hand-written fixture, the latency is
   20–900× worse, and the runtime cost is a multi-hundred-MB to multi-GB
   dependency per machine. **Revisit a sidecar only when real labelled
   successes accumulate** — the gate stays the same as the Perl report's: real
   `guide_turn` rows rated good or confirmed (`perl scripts/guide_audit.pl
   --days 7`), enough of them that a held-out difference larger than a couple of
   turns survives leave-one-out.

The honest caveat is unchanged: the fixture is hand-written, so every number
here is optimistic for both toolchains, and with zero labelled successes in the
live ledger the question "does Python help the house" cannot yet be answered
with real data.

## Related

- The pure-Perl benchmark and its report: `scripts/guide_learn_bench.pl`,
  `docs/guide-learn-bench.md`.
- The learned layer and its next steps: `docs/guide-learning.md`.
- The test that pins this benchmark's self-test: `t/599-guide-learn-python.t`.
