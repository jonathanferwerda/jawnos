# Guide action-router experiment: a LoRA fine-tune vs the perceptron

**Status:** an experiment, run December 2026 and shelved. It is not wired into
the Guide: nothing in `lib/` or `perl/` calls a fine-tuned model. The harness
stays as a measurement tool for a future GPU and a larger ledger.

The Guide's conversation-flow failures are mostly **routing** failures: which
action to take next, and with which slots. The production router is a pure-Perl
hashed perceptron (`guide_turn_action_hint`, `guide_turn_action_fast`,
`lib/JawnOS/Domain/Guide.pm`), benchmarked by `scripts/guide_learn_bench.pl`.
This page describes an experiment harness that asks whether a small open model,
LoRA-tuned on the house's own labelled turns, routes better than that perceptron.

The harness is `qa/guide_router_lora_bench.py`. It is read-only. It is a
**prototype and a measurement tool**, not a change to the Guide: nothing in
`lib/` or `perl/` calls a fine-tuned model, and the closed vocabulary and the
verified read-back remain the guards on anything the router proposes.

## Why a fine-tune, and why not a custom LLM

The earlier benchmarks (`docs/guide-learn-bench.md`,
`docs/guide-learn-python.md`) compared the perceptron with TF-IDF, LSA, an MLP
and MiniLM embeddings. At the fixture's volume the classical models reached the
mid-90s and MiniLM did not beat them; the live ledger had zero labelled
successes, so none of it could train on house data.

A fine-tune is the next step on the **same axis** — a better classifier for the
single JSON action — not a different model of conversation. Pretraining a model
from scratch is not the lever: discourse competence comes from pretraining
scale, and the Guide already rents a capable base model. The router is the one
place where a small, house-specific model can plausibly win, because the task
is narrow, the output is a closed vocabulary, and the label is cheap.

## What the harness does

- **Data.** The 60-row fixture (six paraphrases over ten actions), or a copy of
  `guide_turn` read with the production success predicate: `verdict = 1` or
  `outcome in ('confirmed','verified')`, never `failed`/`undone`. The ledger path
  is what makes the experiment meaningful once ratings accumulate; the fixture
  is the only labelled data today.
- **Prompt.** A minimal system line carrying the closed vocabulary, then the
  question and the window's topic/app. The target is one compact object,
  `{"action":"<name>"}`. The router does not write the answer; the big model
  keeps doing that.
- **Baseline.** A line-for-line port of the production perceptron: the same
  tokeniser, FNV-1a hashing, LCG shuffle, class order and +1/-1 updates. On the
  fixture it reproduces the Perl report exactly — **77.8% accuracy, macro-F1
  0.767, 100% coverage, 42 train / 18 test** (chronological).
- **Candidate.** A LoRA adapter on a small open instruct model
  (`Qwen/Qwen2.5-1.5B-Instruct` by default; `HuggingFaceTB/SmolLM2-360M-Instruct`
  for a CPU smoke test). Greedy decoding, the reply parsed with the same
  JSON reader the Guide uses, a missing or invalid object counted as a miss.
- **Splits.** Chronological 70/30 is the headline number. Leave-one-out is
  impractical for a fine-tune (60 trainings); `--folds 5` gives a variance
  estimate instead.
- **Metrics.** Accuracy, macro-F1 over the held-out truth classes, coverage and
  per-prediction latency — the same columns as the Perl and Python benchmarks.

## Running it

Self-test (stdlib only; no torch) and the baseline:

```sh
python3 qa/guide_router_lora_bench.py --self-test
python3 qa/guide_router_lora_bench.py --plan
perl -MJSON::PP -e 'do "./scripts/guide_learn_bench.pl" or die $@; \
  print JSON::PP->new->canonical->encode(guide_learn_fixture_rows());' \
  > /tmp/guide_learn_fixture.json
python3 qa/guide_router_lora_bench.py --fixture /tmp/guide_learn_fixture.json
```

The LoRA run (Colab or a rented GPU):

```sh
python3 -m venv /tmp/jawnos-lora
/tmp/jawnos-lora/bin/pip install torch transformers peft accelerate
/tmp/jawnos-lora/bin/python qa/guide_router_lora_bench.py \
    --fixture /tmp/guide_learn_fixture.json \
    --lora --model Qwen/Qwen2.5-1.5B-Instruct \
    --epochs 3 --lr 2e-4 --batch 4 --folds 5 \
    --json /tmp/guide-router-lora.json
```

On the live ledger, point it at a **copy** (the harness opens `mode=ro`, but keep
the live database out of a long experiment):

```sh
cp database/jawnos.db /tmp/guide-router.db
python3 qa/guide_router_lora_bench.py --ledger /tmp/guide-router.db --lora ...
```

`--ledger` with fewer than ten labelled rows refuses to run: the perceptron has
nothing to learn from, and neither does a fine-tune.

## The laptop test (December 2026)

The best GPU in the house is the laptop's Intel Iris Xe iGPU. It is not a
PyTorch XPU: the XPU backend targets Arc-class Intel GPUs, and
`torch.xpu.is_available()` is false on the laptop. The test therefore ran on
that machine's CPU (i5-1235U, 12 threads, 15 GB RAM), which is fast enough for
a bounded run — the iGPU buys nothing here.

Setup: a Python 3.14 venv with `torch 2.15.0+cpu`, `transformers 5.27.1`,
`peft 0.22.0`, under `~/.cache/guide-router-lora` on the laptop.
`HuggingFaceTB/SmolLM2-360M-Instruct`, chronological 42/18, batch 1, max length
256.

| model | epochs | accuracy | macro-F1 | per-decision latency | wall clock |
|---|---|---|---|---|---|
| perceptron (port) | — | 77.8% | 0.767 | 2 ms (train + 18 predictions) | <1 s |
| LoRA | 1 | 72.2% | 0.797 | — | ~1 min train, 5:46 incl. download |
| LoRA | 3 | 77.8% | 0.780 | 1,080 ms | 3:39 total (195 s train) |

At three epochs the small model ties the perceptron on accuracy and edges it by
0.013 macro-F1 over 18 rows, while taking about a thousand times longer for each
routing decision. It also emitted `shuffle`, an action outside the closed
vocabulary, which the guard would reject and fall back from.

**Decision: shelve the fine-tune.** A tie on a hand-written fixture is not a
reason to add a torch sidecar to a self-hosted desktop. Revisit only with a real
GPU *and* a few thousand real labelled `guide_turn` rows; the harness stays as
the measurement tool for that day. Do not compare against the fixture's
optimism: the fixture is hand-written, so a fine-tune that wins on it may still
lose on real paraphrases.

## What to accept

Only a router that beats the perceptron on a **held-out slice of real
`guide_turn` rows** by a real margin, with the same closed vocabulary and the
same verified read-back. A fine-tuned router can be confidently wrong; the
guard, not the model, is what makes that safe. Keep the prose answer with the
big model; use the router for the action only.

The realistic win, if there is one, is not just accuracy: a quantised local
adapter runs with no per-token cost and keeps house turns at home. That is a
privacy and availability argument, and it is independent of whether the router
beats the perceptron.

## Tests

`t/1234-guide-router-lora.t` runs `--self-test` and the stdlib baseline:
fixture validation, the 42/18 split, prompt and target shape, JSON parsing,
accuracy/macro-F1/coverage, the majority baseline, the perceptron port and the
ledger success predicate.
