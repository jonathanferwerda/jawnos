# Guide learning benchmark: weighted memory vs perceptron vs logistic vs PDL

At v0.1.4411 the Guide's learned action hint is a bounded weighted word-overlap
memory (`guide_turn_action_hint`, `lib/JawnOS/Domain/Guide.pm:1338`). This page
answers whether a perceptron, a multinomial logistic regression — with plain or
richer features — or a PDL backend behind one would materially improve it at the
volume the house actually has, and records the PDL install attempt.

The benchmark is `scripts/guide_learn_bench.pl`. It is read-only: it reads the
ledger with a SQLite `mode=ro` handle and writes no row, setting or file. It
does not change `Guide.pm`; the baseline is a local, faithful copy of the
hint's scoring so a held-out turn can be excluded from its own memory.

## Method

- **Data.** `--live` reads `guide_turn` and keeps the turns the hint itself can
  learn from: an action is present and the turn worked (verdict `1` or outcome
  `confirmed`/`verified`, never verdict `0`, `failed` or `undone`) — the predicate in
  `guide_turn_recent` (`Guide.pm:1043`). The default run uses an embedded
  fixture instead, so the benchmark needs no database.
- **Baseline.** A local copy of the current memory: word overlap divided by
  `sqrt(|new| × |old|)`, `+0.35` for a matching topic, `+0.20` for a matching
  window app, and a prediction only when the winning score is `>= 0.40` and its
  margin `>= 0.05`. It abstains otherwise, as the live hint does.
- **Perceptron.** A multi-class linear perceptron over a hashed bag of words
  plus `topic:` and `app:` features. Features are hashed with FNV-1a (stable
  across processes), 4096 buckets, 8 epochs, a deterministic LCG shuffle seeded
  at 12345, so a rerun is identical.
- **Feature modes.** `--features plain` (the default) is the word bag plus the
  topic and app categoricals. `--features rich` adds boundary-marked character
  3-5 grams for every token (so `money`, `monies` and `monetary` share shards)
  and a `topic:app` interaction. Both modes are always scored and printed; the
  flag selects which variant the short `perceptron`/`logistic` result names.
- **Logistic regression.** A pure-Perl multinomial logistic regression
  (softmax cross-entropy) over the same hashed features. Each fold computes
  TF-IDF on its training rows only, L2-normalises each row vector, initialises
  observed buckets from the same seeded LCG, and descends the gradient with L2
  regularisation (`--logistic-epochs`, `--lr`, `--l2`, `--logistic-dim`), stopping
  when the loss flattens. It runs on both plain and rich features.
- **Matrix comparison.** The perceptron written as a dense
  `classes × 512` pure-Perl matrix: explicit dot products and row updates, the
  shape PDL would accelerate. It runs whether or not PDL is installed.
- **Splits.** Default is chronological (first 70% train, last 30% test), which
  mirrors predicting a future turn from past ones. `--loo` runs leave-one-out
  instead.
- **Metrics.** Accuracy (an abstention counts as a miss), the same accuracy for
  the baseline with its abstentions filled by the training majority (so it is
  comparable to an always-predicting model), coverage, macro-F1 over the
  held-out classes, average prediction latency, and model size.

Reproduce:

```
perl scripts/guide_learn_bench.pl                       # fixture, chronological
perl scripts/guide_learn_bench.pl --loo                 # fixture, leave-one-out
perl scripts/guide_learn_bench.pl --features rich       # plain and rich rows
perl scripts/guide_learn_bench.pl --live                # the house ledger
perl scripts/guide_learn_bench.pl --try-pdl             # the local PDL attempt
```

## Data volume

**The live ledger (12 Dec 2026).** `guide_turn` holds **998 turns, 993
acting, 57 labelled successes** under the success predicate. The labels are
concentrated in a few actions: `app` 23, `say` 10, `done` 10, `money` 5,
`create` 4, `recall` 2, `measure` 1, `play_music` 1, `page` 1. The chronological
run on those 57 (40 train / 17 test) scores weighted memory 18%, plain
perceptron 12% and plain logistic 29%, so on real turns the perceptron is not
yet a win; the volume is still small and the class mix is lopsided.

The earlier reading — 3 Dec 2026 — was **43 turns, all 43 acting, and 0
labelled successes**: 37 had no verdict and no outcome, 6 had outcome `ran`.
That reading predates the terminal-read labelling: a successful terminal read, a
fast server-side read and a cache hit now record `verified`, and outcomes no
longer downgrade, so proven reads accumulate without a thumbs-up.

**The fixture.** 60 hand-written labelled turns over ten actions the Guide
actually uses (`money`, `agenda`, `recall`, `measure`, `records`, `person`,
`find`, `weather`, `play_music`, `open_app`), six paraphrases each, with the
topic and window app a ledger row would carry. Some rows deliberately omit the
topic or app so a model cannot pass on categorical features alone. The
chronological split is 42 train / 18 test; leave-one-out is 59 train / 60 test
per fold. Per-action counts are 6 each.

## Numbers

Chronological split (fixture, 42 train / 18 test):

| model | accuracy | macro-F1 | coverage | latency | size |
|---|---|---|---|---|---|
| weighted memory | 61.1% | 0.656 | 61.1% | 179 µs | 42 turns |
| perceptron plain | 77.8% | 0.767 | 100% | **31 µs** | 116 weights (~0.9 KB) |
| perceptron rich | 72.2% | 0.700 | 100% | 211 µs | 2,104 weights (~16.4 KB) |
| logistic plain | **88.9%** | **0.880** | 100% | 46 µs | 1,040 weights (~8.1 KB) |
| logistic rich | 66.7% | 0.624 | 100% | 272 µs | 9,740 weights (~76.1 KB) |
| matrix (pure Perl) | 77.8% | 0.767 | 100% | 230 µs | 5,120 floats (~40 KB) |

Leave-one-out (fixture, one prediction per turn):

| model | accuracy | macro-F1 | coverage | latency | size |
|---|---|---|---|---|---|
| weighted memory | 43.3% | 0.486 | 63.3% | 291 µs | 59 turns |
| perceptron plain | 83.3% | 0.851 | 100% | **43 µs** | 152 weights (~1.2 KB) |
| perceptron rich | 50.0% | 0.520 | 100% | 193 µs | 2,921 weights (~22.8 KB) |
| logistic plain | **86.7%** | **0.874** | 100% | 53 µs | 1,320 weights (~10.3 KB) |
| logistic rich | 58.3% | 0.591 | 100% | 248 µs | 12,480 weights (~97.5 KB) |
| matrix (pure Perl) | 75.0% | 0.758 | 100% | 253 µs | 5,120 floats (~40 KB) |

The baseline's coverage is the important column: at 61–63% it simply declines
the turns it is unsure of, which is the safe behaviour a prompt hint wants. Its
accuracy *when it speaks* is 100% on the chronological split and ~68% under
LOO. The perceptron always answers, and on this fixture it answers correctly
more often; the matrix form matches it chronologically (78%) and trails under
LOO (75%), as expected when a dense model sees far less data per feature.

The plain logistic regression is the best scorer on both splits: +11 points
over the perceptron chronologically (89% vs 78%) and +3.4 under LOO (86.7% vs
83.3%), with a higher macro-F1 both times. That edge is small enough that it may
not survive real paraphrase diversity, but it costs little: ~30 epochs at this
size, about 10 KB of weights, and prediction latency between the sparse
perceptron and the dense matrix.

The rich feature set loses at this volume, and loses badly: 72% chronological
and 50% LOO for the rich perceptron, 67% and 58% for the rich logistic model.
Character 3-5 grams multiply the feature count (2,104–12,480 weights) while 42
or 59 training turns cannot supply enough evidence to weigh them, so they mainly
add collisions and overfit. Richer features are not the lever here; labelled
rows are.

## PDL

`perl -MPDL` fails here, and PDL is not in the QA/installer package set. The
recorded attempt was:

```
cpanm --local-lib-contained /tmp/jawnos-pdl-local PDL   # under timeout 180s
```

It **timed out (rc 124)** after installing only five small dependencies
(`Devel::CheckLib`, `File::Which`, `Module::Build`,
`Sub::Exporter::Progressive`, `File::Map`); PDL itself never finished building.
The local lib was 724 KB when the box was killed. Nothing was installed into the
system Perl. PDL needs a real C/Fortran build, and a longer box could finish it,
but this is the result in a bounded run.

Even if it installed, PDL would add **no accuracy**: it is a dense-matrix
backend for the same linear model, and the pure-Perl matrix already scores the
same as the perceptron. Its only possible gain is speed on the matrix-vector
product, and at this size the sparse pure-Perl perceptron is already the
fastest option (31–43 µs versus 230–253 µs for the dense matrix). PDL would
start to matter only when the weight matrix is orders of magnitude larger than
this ledger can justify.

## Verdict

1. **Does the perceptron beat the weighted memory at the current volume?** On
   the fixture, yes: +17 accuracy points chronologically (61% → 78%) and +40
   under leave-one-out (43% → 83%), with a higher macro-F1, full coverage and
   about 7× lower prediction latency. On the live ledger (57 labelled turns,
   12 Dec 2026) it does not: 12% versus the memory's 18%, while the plain
   logistic reaches 29%. The mechanism is promising; the real-turn volume and
   class balance are not there yet.
2. **Does a linear classifier over richer features beat the perceptron?** The
   plain logistic regression does, by a modest margin (+11 chronological, +3.4
   LOO accuracy). The *richer* features do not: character grams and the topic ×
   app interaction drop every model well below the plain perceptron (50–72%
   accuracy) because the feature count grows faster than the labelled rows.
   Richer features are the wrong lever at this volume.
3. **Does PDL add meaningful accuracy or speed over pure Perl?** No. Accuracy
   is identical because it is the same linear model. The pure-Perl sparse
   perceptron is already faster than the dense matrix, so PDL buys speed only
   at a scale this ledger does not reach. The logistic model is also pure Perl
   and needs no backend.
4. **Is PDL installable/viable here?** No, not in a bounded attempt: the local
   build timed out at 180 s without producing PDL, it is absent from the
   installer set, and it would add a heavy toolchain to every machine for a
   ledger whose labelled successes number in the dozens.
5. **Recommendation: keep the weighted memory now.** Do not adopt PDL or
   embeddings at this volume. When the real ledger accumulates enough labelled
   successes — the fixture's six paraphrases per action already show the
   perceptron's shape, but real paraphrase diversity is untested — add a
   **pure-Perl** learned hint behind the same interface as
   `guide_turn_action_hint`. On this fixture the plain logistic regression is
   the stronger candidate, but its edge over the perceptron (3.4 LOO points) is
   within what a hand-written fixture can flatter, so the real `guide_turn`
   rows should choose between the plain perceptron and plain logistic; do not
   switch on rich features. Both models are small (~1–10 KB) and fast (~30–55
   µs), so matrix math and PDL are not the next bottleneck; labelled data is.

The honest caveat: the fixture is hand-written, so every edge over the memory
is optimistic, and the rich-feature loss is at least as much a fact about 42
training rows as about the features themselves. The gate for acting on any of
this is real `guide_turn` rows that were rated good or confirmed, which
`perl scripts/guide_audit.pl` (no `--days`; it starts at the audit marker) already counts. The live reading on
12 Dec 2026 (57 labelled, 29% for the plain logistic) is the first real-turn
signal, and it does not yet beat the memory by enough to switch; the fixture
still cannot settle the choice between the plain perceptron and the plain
logistic model.

## Related

- The learned layer and its intended next steps: `docs/guide-learning.md`.
- The ledger report that names the volume/miss threshold:
  `scripts/guide_audit.pl`.
- The test that exercises this benchmark on fixtures and without PDL:
  `t/597-guide-learn-bench.t`.
- Synthetic paraphrases over the same fixture and vocabulary, and whether they
  help: `docs/guide-learn-distill.md`.
