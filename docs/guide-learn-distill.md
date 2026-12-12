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
perl scripts/guide_learn_distill.pl --out corpus.json --out-limit 20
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
  keeps only labelled successes, the same predicate the benchmark uses.

## The pipeline

1. **Seeds.** The fixture's sixty hand-written labelled turns
   (`guide_learn_fixture_rows`), or `guide_turn` with `--live`. A seed is
   `{ question, topic, window_app, action }` plus a position that orders the
   split.
2. **Closed vocabulary.** Exactly the fixture's ten actions: `money`, `agenda`,
   `recall`, `measure`, `records`, `person`, `find`, `weather`, `play_music`,
   `open_app`. Anything else is dropped, not relabelled.
3. **Generation.** In model mode the prompt names the action, shows the seed
   questions for it, and asks for `--n` new paraphrases as
   `{"paraphrases": ["..."]}`. In template mode `guide_distill_expand_question`
   picks a lead-in family by the seed's first word (a WH-question takes
   "can you tell me …", an imperative takes "can you …"), a tail, and a synonym
   swap (`show me` → `list`, `where is` → `where's`, `how much time did i spend`
   → `how long did i spend`, …). Guards stop "please … please" and a lead that
   repeats the seed's opening.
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
labelled successes**. Two facts matter before reading its numbers:

- **The fixture vocabulary covers only nine of the 57 turns.** The live labels
  are `app` 23, `say` 10, `done` 10, `money` 5, `create` 4, `recall` 2,
  `measure` 1, `play_music` 1, `page` 1; only `money`, `recall`, `measure` and
  `play_music` are fixture actions. Nine live seeds (the turns in those four
  actions) expand into 36 rows, and a model trained on those can only answer
  four of the nine live labels, so the
  synthetic-only rows (9–11% on the live turns) are an artefact of the label
  mismatch, not a router judgement. A real run over the ledger needs the
  ledger's action set as its vocabulary; this experiment keeps the fixture's
  ten to stay comparable with the benchmark.
- **On the real turns, augmentation changes nothing.** Seed-only versus
  seed+synthetic: weighted memory 58% → 58% (0 fixed, 0 broken), perceptron
  56% → 56% (2 fixed, 2 broken), logistic 67% → 67% (1 fixed, 1 broken) over
  all 57 turns. The fixture's small template lift does not reproduce on real
  phrasing.

## What the numbers mean

- **The effect is small and mostly noise.** One hand-written turn is 1.7
  points. The memory's +4 and the logistic's +1 are a handful of questions; the
  perceptron's 3-for-3 is a wash. None of this is a reason to wire synthetic
  rows into training, and the spread across folds is larger than the deltas.
- **More paraphrases is not automatically more signal.** Template paraphrases
  share the seeds' vocabulary, so they teach the routers little that the seed
  set did not. The synthetic test slice is where that shows up: the perceptron
  trained on seed+synthetic scores *below* seed-only there (82% vs 83%) while
  synth-only reaches 88%, i.e. the extra near-duplicates alter the update
  dynamics without adding new phrasing. That is a warning about augmentation
  volume, not evidence it helps.
- **The synthetic slice flatters.** It is scored on paraphrases of held-out
  seeds, built by the same templates as the training rows, so a positive number
  there partly measures the expander against itself. The hand-written slice is
  the only one that speaks to real turns, and it is sixty rows.
- **Model-generated paraphrases are untested.** Only embedding models were
  installed when this ran (`mxbai-embed-large`, `all-minilm`,
  `qwen3-embedding:0.6b`, `granite-embedding:278m`, `nomic-embed-text`; the
  embedding ones report no `completion` capability), so the model path was
  exercised only by its unit assertions. A generative model may produce more
  varied phrases than the templates, or drift outside the action; the validator
  drops the drift, and the hand-written slice would judge the rest.

## Recommendation

**Do not run distillation into production yet, and do not commit a generated
corpus.** On the fixture the template expander is a wash for the two linear
routers and a four-question lift for the production memory — too small to act
on at this sample size, and the pipeline's own synthetic slice shows how easily
augmentation can flatter itself. On the real ledger (57 labelled turns) the
seed+synthetic training changed no router's accuracy at all, and the fixture
vocabulary covered just nine of those turns. Distillation is worth running on
the **real ledger** only when three things are true: the ledger has enough
labelled successes to split honestly (the benchmark's gate, eight over two
actions, is the floor), the run uses the ledger's own action vocabulary rather
than the fixture's ten, and a local generative model is installed so the
paraphrases are not templates. Even then, the model's contribution must be
judged on real `guide_turn` turns, not on its own generated held-out set. Until
then, the labelled-turn count remains the bottleneck, exactly as the benchmark
and the LoRA experiment concluded.

## Files

- `scripts/guide_learn_distill.pl` — the pipeline, expander, validator,
  comparison and `--self-test`.
- `t/1253-guide-learn-distill.t` — runs `--self-test` and the offline dry run
  with no model, no network and no torch, and pins the committed sample.
- `t/fixtures/guide-learn-distill-sample.json` — twenty expanded rows, the first
  twenty the expander produces; the test fails if it drifts.
- `docs/guide-learn-bench.md` — the fixture, the routers and the data volume.

## Related

- The learned layer and its next steps: `docs/guide-learning.md`.
- The fixture benchmark and its numbers: `docs/guide-learn-bench.md`.
- The router fine-tune that was shelved: `docs/guide-router-lora.md`.
- The ledger volume `--live` reads: `perl scripts/guide_audit.pl --days 7`.
