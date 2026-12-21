# Guide distillation: synthetic paraphrases for the action router

The Guide learns an action from the turn ledger, and the benchmark that measures
that memory against a perceptron needs labelled turns — sixty in the fixture,
zero successful acting turns on the live ledger at the 3 Dec 2026 reading
(`docs/guide-learn-bench.md`). This page answers a narrower question than the
LoRA or embedding experiments: **can a model manufacture extra labelled
paraphrases from the questions the house already has, and does adding them
improve the routers that would use them?**

The pipeline is `scripts/guide_learn_distill.pl`. It is read-only: it never
writes the database, a setting or a Guide file, and it writes only the corpus
named by `--out`. Nothing is wired into the Guide.

## Modes

```
perl scripts/guide_learn_distill.pl --dry-run      # template expander, no network
perl scripts/guide_learn_distill.pl --self-test    # internal assertions, no network
perl scripts/guide_learn_distill.pl                # local Ollama model, else expander
perl scripts/guide_learn_distill.pl --live         # seed from guide_turn (mode=ro)
perl scripts/guide_learn_distill.pl --live --seed-calls --chrono \
    --model qwen2.5:1.5b-instruct --per-seed 2 --out corpus.json
```

- **Model mode** asks a local Ollama model at `http://127.0.0.1:11434` for
  paraphrases, one call per action. A URL that is not loopback is refused
  before any request, so there is no cloud or paid path, and the configured
  `help_assistant` cloud model is never consulted. Without `--model`, the first
  installed model whose capabilities include `completion` is used; the
  embedding-only models that serve the code index are skipped. If none is
  installed the run prints why, falls back to the expander and says the numbers
  are template-generated.
- **Template mode** (`--dry-run`, and the automatic fallback) is deterministic:
  lead-ins, tails and synonym swaps expand each seed into up to `--per-seed`
  variants. A test runs this mode.
- **`--live`** reads `guide_turn` through the benchmark's `mode=ro` loader and
  keeps only labelled successes, the same predicate the benchmark uses. Its
  own actions become the closed vocabulary, and an action with fewer than
  `--min-action-rows` labelled turns (default 5) is dropped so a class cannot
  be trained or scored on a handful of rows.
- **`--seed-calls`** asks the model once per seed, for `--per-seed`
  paraphrases (use 2 for a bounded run), instead of once per action. The run
  is capped at `--max-seeds` (default 120) and `--max-seconds` (default 1200).
  The prompt names the seed, so the model rephrases a real turn rather than
  inventing a class average.
- **`--chrono`** scores a chronological split instead of grouped folds: the
  oldest 70% of the seeds train and the newest 30% (`--holdout-frac`) are the
  held-out real turns. On a live ledger this is the only honest held-out
  slice; the grouped folds assume balanced hand-written classes.

## The pipeline

1. **Seeds.** The fixture's sixty hand-written labelled turns
   (`guide_learn_fixture_rows`), or `guide_turn` with `--live`. A seed is
   `{ question, topic, window_app, action }` plus a position that orders the
   split.
2. **Closed vocabulary.** The actions the seed rows name: the fixture's ten by
   default, or the ledger's own set under `--live`. `--min-action-rows`
   (default 5) drops a thin action from both the seeds and the vocabulary.
   Anything else is dropped, not relabelled.
3. **Generation.** In per-action model mode the prompt names the action, shows
   the seed questions for it, and asks for `--n` paraphrases. In `--seed-calls`
   mode it names one seed and asks for `--per-seed` paraphrases of it, bounded
   by `--max-seeds` and `--max-seconds`; replies are
   `{"paraphrases": ["..."]}`. In template mode
   `guide_distill_expand_question` picks a lead-in family by the seed's first
   word (a WH-question takes "can you tell me …", an imperative takes
   "can you …"), a tail, and a synonym swap (`show me` → `list`, `where is` →
   `where's`, `how much time did i spend` → `how long did i spend`, …). Guards
   stop "please … please" and a lead that repeats the seed's opening.
4. **Validation.** `guide_distill_rows_from_reply` unwraps a fenced block, a
   bare array, an array of objects or an object with a `paraphrases` array. A
   string takes the asked action; an object that names a *different* valid
   action is dropped rather than relabelled (the prompt asked for one action);
   a question must be 3–200 printable characters with at least one letter. The
   topic and window app default to the action's most common fixture pair.
5. **Dedupe.** Case, punctuation and spacing are folded for the comparison key,
   and a row is kept only once per action. A paraphrase that changes a comma is
   not a new example.
6. **Export.** JSON in the fixture's exact row shape
   (`question`, `topic`, `window_app`, `action`). The internal seed position is
   stripped on write.

In model mode every third generated row gets an empty topic and window app. A
synthetic row that always carries the action's majority pair would let a router
pass on the categorical features alone, which the hand-written fixture
deliberately avoids.

## The comparison

Seeds are split **grouped by seed**: four folds, each holding out a quarter of
the seeds. A held-out seed's paraphrases are tested but never trained on, so a
synthetic test row cannot leak its own seed. Predictions pool across folds, so
the hand-written number is over all sixty turns, not one fifteen-row slice.
A training paraphrase whose folded question equals a test question is removed.

Five conditions, three routers each:

| condition | trains on | tested on |
|---|---|---|
| seed-only | the remaining seeds | held-out hand-written turns |
| seed+synth | remaining seeds + their paraphrases | held-out hand-written turns |
| synth-only | paraphrases of the remaining seeds | held-out hand-written turns |
| seed-only | the remaining seeds | paraphrases of held-out seeds |
| seed+synth | remaining seeds + their paraphrases | paraphrases of held-out seeds |

The routers are the production weighted memory (`guide_turn_action_hint`, a
faithful local copy in the benchmark), the hashed perceptron (4096 buckets,
8 epochs, seed 12345) and the plain multinomial logistic regression (4096
buckets, 120 epochs) from `scripts/guide_learn_bench.pl`. Metrics are accuracy
and macro-F1 over the pooled predictions, plus the paired flip count on the
hand-written turns: the same questions, so "+4" means four questions fixed and
zero broken, which is the honest size of the effect at n=60.

## Numbers

`perl scripts/guide_learn_distill.pl --dry-run`, template expander, 240
synthetic rows, grouped 4-fold, 17 s:

| train | test | model | accuracy | macro-F1 | train/fold |
|---|---|---|---|---|---|
| seed-only | hand-written | memory | 42% | 0.51 | 45 |
| seed-only | hand-written | perceptron | 83% | 0.85 | 45 |
| seed-only | hand-written | logistic | 88% | 0.89 | 45 |
| seed+synth | hand-written | memory | **48%** | **0.55** | 225 |
| seed+synth | hand-written | perceptron | 83% | 0.85 | 225 |
| seed+synth | hand-written | logistic | **90%** | **0.91** | 225 |
| synth-only | hand-written | memory | 50% | 0.57 | 180 |
| synth-only | hand-written | perceptron | 88% | 0.89 | 180 |
| synth-only | hand-written | logistic | 90% | 0.91 | 180 |
| seed-only | synthetic | memory | 44% | 0.53 | 45 |
| seed-only | synthetic | perceptron | 83% | 0.85 | 45 |
| seed-only | synthetic | logistic | 88% | 0.89 | 45 |
| seed+synth | synthetic | memory | 53% | 0.59 | 225 |
| seed+synth | synthetic | perceptron | 82% | 0.84 | 225 |
| seed+synth | synthetic | logistic | 90% | 0.90 | 225 |

Hand-written turns, seed-only → seed+synthetic:

- weighted memory 42% → 48% (+0.07), macro-F1 0.51 → 0.55, **4 fixed, 0 broken**
- perceptron 83% → 83% (+0.00), macro-F1 0.85 → 0.85, **3 fixed, 3 broken**
- logistic 88% → 90% (+0.02), macro-F1 0.89 → 0.91, **1 fixed, 0 broken**

Perceptron fold accuracies with augmentation: 0.73, 0.93, 0.87, 0.80.

## The live ledger (read-only, 12 Dec 2026)

`perl scripts/guide_learn_distill.pl --live --db database/jawnos.db --dry-run`
reads `guide_turn` through a `mode=ro` handle: **998 turns, 993 acting, 57
labelled successes**. The labels are `app` 23, `say` 10, `done` 10, `money` 5,
`create` 4, `recall` 2, `page` 1, `play_music` 1, `measure` 1. With the default
minimum of five labelled rows the vocabulary is **`app`, `done`, `money`,
`say`**, and the five thin actions (`create`, `measure`, `page`, `play_music`,
`recall`) are named as dropped. That leaves **48 seeds**.

### The bounded model run

Installed and used **`qwen2.5:1.5b-instruct`** (986 MB, the only installed
model besides the embedding ones; the embedding models advertise no
`completion` capability). The run was loopback only and read the live ledger
through `mode=ro`:

```
perl scripts/guide_learn_distill.pl --live --db database/jawnos.db \
  --seed-calls --model qwen2.5:1.5b-instruct --per-seed 2 \
  --max-seeds 120 --max-seconds 1200 --chrono \
  --out /tmp/guide-distill-live-qwen.json
```

**47 calls in 446 s**, no truncation, **89 valid synthetic rows** (`app` 41,
`say` 20, `done` 18, `money` 10). One of the 48 seeds (`10%`, a `done` turn)
has no letter and is not a valid question, so it is a seed for scoring but not
a generation prompt. Two `app` replies were rejected, not relabelled: one
answered in Chinese (`奏乐`, `启动音乐`) and one was a truncated JSON array.
The corpus lives under `/tmp` and is not committed.

### Real held-out turns

The chronological split trains on the 34 oldest seeds and holds out the newest
14. Class mix: train `{app 16, done 9, say 6, money 3}`, test `{app 7, say 4,
money 2, done 1}`. One held-out row is 7.1 points, and the test has a single
`done` row, so read the deltas as a direction, not a measurement.

| train | model | accuracy | macro-F1 | fixed / broke |
|---|---|---|---|---|
| seed-only | memory | 36% | 0.34 | — |
| seed-only | perceptron | **57%** | 0.47 | — |
| seed-only | logistic | 57% | 0.47 | — |
| seed+synth | memory | **64%** | **0.67** | 4 / 0 |
| seed+synth | perceptron | 43% | 0.47 | 2 / 4 |
| seed+synth | logistic | **64%** | 0.55 | 1 / 0 |
| synth-only | memory | 43% | 0.44 | — |
| synth-only | perceptron | 50% | 0.53 | — |
| synth-only | logistic | 57% | 0.59 | — |

The production weighted memory gains four real questions and breaks none; the
logistic gains one and breaks none; the perceptron **loses** two and breaks
four. The synthetic-only row is not better than seed+synthetic anywhere except
the perceptron, so the model rows carry some signal but the augmentation is not
uniformly good.

On the generated slice (25 paraphrases of the held-out seeds) seed+synthetic
beats seed-only for memory (32% → 68%) and logistic (48% → 68%), but that slice
is built by the same model and is not the headline. The real-turn numbers are.

### The earlier fixture-vocabulary run

Before the live vocabulary changed, a `--dry-run` over the same ledger kept
only the four fixture actions (`money`, `recall`, `measure`, `play_music`): nine
seeds, 36 template rows, and no accuracy change on the 57 real turns. Those
synthetic-only rows (9–11%) were an artefact of the label mismatch — four of
nine live labels were outside the vocabulary — not a router judgement. That is
why the live mode now takes the ledger's own closed vocabulary.

## What the numbers mean

- **The fixture effect is small and mostly noise.** One hand-written fixture
  turn is 1.7 points. The memory's +4 and the logistic's +1 are a handful of
  questions; the perceptron's 3-for-3 is a wash. None of this is a reason to
  wire synthetic rows into training, and the spread across folds is larger than
  the deltas.
- **More paraphrases is not automatically more signal.** Template paraphrases
  share the seeds' vocabulary, so they teach the routers little that the seed
  set did not. The synthetic test slice is where that shows up: the perceptron
  trained on seed+synthetic scores *below* seed-only there (82% vs 83%) while
  synth-only reaches 88%, i.e. the extra near-duplicates alter the update
  dynamics without adding new phrasing. That is a warning about augmentation
  volume, not evidence it helps.
- **The synthetic slice flatters.** It is scored on paraphrases of held-out
  seeds, built by the same model or templates as the training rows, so a
  positive number there partly measures the generator against itself. The
  hand-written fixture slice and the real `guide_turn` turns are the only ones
  that speak to real phrasing.
- **The live model is not a free win either.** On 14 real held-out turns the
  production memory gained four questions and broke none, the logistic gained
  one and broke none, and the perceptron lost two and broke four. The corpus
  mirrors the ledger's noisy labels: under `done` the model wrote "I'm done."
  and "Please confirm.", and under `say` it wrote "You need to check your libro
  chequing account." The validator enforces the vocabulary and a question
  shape; it cannot tell that a paraphrase has drifted from the action. A
  +4/-0 on 14 rows is encouraging, not conclusive.
- **Thin classes and labels are the bottleneck, not generation.** Five of the
  nine live actions have fewer than five labelled turns, and one `done` seed
  (`10%`) is not even a question. The minimum-row filter is what keeps a
  macro-F1 from being computed over one or two rows; it also removes most of
  the ledger's classes, so the honest comparison is four classes and 14 held-out
  turns.

## Recommendation

**Parked for production; the pipeline is worth re-running when the ledger
grows.** The live model run is the first one that uses the ledger's own action
vocabulary and scores a chronological held-out slice of real turns: the
production memory clearly improves, but on 14 rows with one `done` test row,
and with the perceptron moving the other way. Do not wire synthetic rows into
the Guide and do not commit a generated corpus yet. Keep the model path and
`--live --seed-calls --chrono` as the repeatable experiment; re-run it when the
labelled successes are large enough for a held-out slice that covers every
action with more than a row or two, and judge the model only on real
`guide_turn` turns. The labelled-turn count remains the bottleneck, exactly as
the benchmark and the LoRA experiment concluded.

## Files

- `scripts/guide_learn_distill.pl` — the pipeline, expander, validator,
  per-seed model loop, chronological split, comparison and `--self-test`.
- `t/1253-guide-learn-distill.t` — runs `--self-test` and the offline dry run
  with no model, no network and no torch, exercises the per-seed loop with an
  injected chat, the chronological split and the thin-action filter, and pins
  the committed sample.
- `t/1254-guide-learn-distill-live.t` — builds a temporary SQLite ledger and
  checks the `mode=ro` live path: the success predicate, the ledger's own
  vocabulary, the minimum-row drop and the chronological held-out slice.
- `t/fixtures/guide-learn-distill-sample.json` — twenty expanded rows, the first
  twenty the expander produces; the test fails if it drifts.
- `docs/guide-learn-bench.md` — the fixture, the routers and the data volume.

## Related

- The learned layer and its next steps: `docs/guide-learning.md`.
- The fixture benchmark and its numbers: `docs/guide-learn-bench.md`.
- The router fine-tune that was shelved: `docs/guide-router-lora.md`.
- The ledger volume `--live` reads: `perl scripts/guide_audit.pl` (no `--days`;
  it starts at the audit marker).
