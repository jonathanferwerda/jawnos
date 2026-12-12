# Guide learning benchmark: weighted memory vs perceptron vs PDL

At v0.1.4411 the Guide's learned action hint is a bounded weighted word-overlap
memory (`guide_turn_action_hint`, `lib/JawnOS/Domain/Guide.pm:1338`). This page
answers whether a perceptron — or a PDL backend behind one — would materially
improve it at the volume the house actually has, and records the PDL install
attempt.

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
- **Matrix comparison.** The same linear model written as a dense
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
perl scripts/guide_learn_bench.pl                # fixture, chronological
perl scripts/guide_learn_bench.pl --loo          # fixture, leave-one-out
perl scripts/guide_learn_bench.pl --live         # the house ledger
perl scripts/guide_learn_bench.pl --try-pdl      # the local PDL attempt
```

## Data volume

**The live ledger (3 Dec 2026).** `guide_turn` holds **43 turns, all 43
acting**, but **0 labelled successes** under the success predicate: 37 have no
verdict and no outcome, and 6 have outcome `ran` (the action executed but was
never confirmed or rated). `guide_turn_action_hint` is therefore silent on this
machine today, and a perceptron has nothing to train on. The `--live` run
reports this rather than inventing examples.

That count predates the terminal-read labelling: a successful terminal read, a
fast server-side read and a cache hit now record `verified`, and outcomes no
longer downgrade, so proven reads accumulate without a thumbs-up. Re-run
`--live` on a ledger written after that change before reading the zero as
current.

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
| weighted memory | 61.1% | 0.656 | 61.1% | 167 µs | 42 turns |
| perceptron | **77.8%** | **0.767** | 100% | **24 µs** | 116 weights (~0.9 KB) |
| matrix (pure Perl) | 77.8% | 0.767 | 100% | 236 µs | 5,120 floats (~40 KB) |

Leave-one-out (fixture, one prediction per turn):

| model | accuracy | macro-F1 | coverage | latency | size |
|---|---|---|---|---|---|
| weighted memory | 43.3% | 0.486 | 63.3% | 286 µs | 59 turns |
| perceptron | **83.3%** | **0.851** | 100% | **36 µs** | 152 weights (~1.2 KB) |
| matrix (pure Perl) | 75.0% | 0.758 | 100% | 312 µs | 5,120 floats (~40 KB) |

The baseline's coverage is the important column: at 61–63% it simply declines
the turns it is unsure of, which is the safe behaviour a prompt hint wants. Its
accuracy *when it speaks* is 100% on the chronological split and ~68% under
LOO. The perceptron always answers, and on this fixture it answers correctly
more often; the matrix form matches it chronologically (78%) and trails under
LOO (75%), as expected when a dense model sees far less data per feature.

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
fastest option (24–36 µs versus 236–312 µs for the dense matrix). PDL would
start to matter only when the weight matrix is orders of magnitude larger than
this ledger can justify.

## Verdict

1. **Does the perceptron beat the weighted memory at the current volume?** On
   the fixture, yes: +17 accuracy points chronologically (61% → 78%) and +40
   under leave-one-out (43% → 83%), with a higher macro-F1, full coverage and
   about 7× lower prediction latency. On the house's real ledger, the question
   cannot be answered: there are zero labelled successes, so neither the memory
   nor a perceptron can be trained. The mechanism is promising; the data is not
   there yet.
2. **Does PDL add meaningful accuracy or speed over pure Perl?** No. Accuracy
   is identical because it is the same linear model. The pure-Perl sparse
   perceptron is already faster than the dense matrix, so PDL buys speed only
   at a scale this ledger does not reach.
3. **Is PDL installable/viable here?** No, not in a bounded attempt: the local
   build timed out at 180 s without producing PDL, it is absent from the
   installer set, and it would add a heavy toolchain to every machine for a
   43-row ledger.
4. **Recommendation: keep the weighted memory now.** Do not adopt PDL or
   embeddings at this volume. When the real ledger accumulates enough labelled
   successes — the fixture's six paraphrases per action already show the
   perceptron's shape, but real paraphrase diversity is untested — add the
   perceptron in **pure Perl** behind the same interface as
   `guide_turn_action_hint`. The measured model is small (~1 KB, 116–152
   weights) and fast (~30 µs), so matrix math and PDL are not the next
   bottleneck; labelled data is.

The honest caveat: the fixture is hand-written, so the perceptron's edge over
the memory is optimistic. The gate for acting on it is real `guide_turn` rows
that were rated good or confirmed, which `perl scripts/guide_audit.pl --days 7`
already counts.

## Related

- The learned layer and its intended next steps: `docs/guide-learning.md`.
- The ledger report that names the volume/miss threshold:
  `scripts/guide_audit.pl`.
- The test that exercises this benchmark on fixtures and without PDL:
  `t/597-guide-learn-bench.t`.
