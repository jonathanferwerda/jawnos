#!/usr/bin/env python3
"""Guide action-router experiment: a LoRA fine-tune vs the pure-Perl perceptron.

Status: an experiment, run December 2026 and shelved. Nothing in the Guide
calls it; it exists as a measurement tool for a future GPU and a larger ledger.

The Guide's flow errors are mostly routing errors: which action to take next,
and with which slots. The existing production router is the pure-Perl hashed
perceptron in ``lib/JawnOS/Domain/Guide.pm`` (``guide_turn_action_hint`` /
``guide_turn_action_fast``), benchmarked by ``scripts/guide_learn_bench.pl``.
This harness asks the next question: would a small open model, LoRA-tuned on the
house's own labelled turns, route better than that perceptron?

It is read-only. It reads a fixture JSON or a copy of ``guide_turn`` and writes
nothing unless ``--json`` names a path. The LoRA path needs torch + transformers
+ peft and is meant for Colab or a rented GPU; ``--self-test`` and the
perceptron baseline need only the Python standard library.

Generate the shared fixture from the Perl benchmark::

    perl -MJSON::PP -e 'do "./scripts/guide_learn_bench.pl" or die $@; \\
        print JSON::PP->new->canonical->encode(guide_learn_fixture_rows());' \\
        > /tmp/guide_learn_fixture.json

Self-test (stdlib only)::

    python3 qa/guide_router_lora_bench.py --self-test

Perceptron baseline on the fixture (stdlib only)::

    python3 qa/guide_router_lora_bench.py --fixture /tmp/guide_learn_fixture.json

LoRA experiment on a GPU (see docs/guide-router-lora.md)::

    python3 qa/guide_router_lora_bench.py \\
        --fixture /tmp/guide_learn_fixture.json \\
        --lora --model Qwen/Qwen2.5-1.5B-Instruct \\
        --epochs 3 --json /tmp/guide-router-lora.json

Print the GPU recipe without importing torch::

    python3 qa/guide_router_lora_bench.py --plan
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sqlite3
import sys
import time

DEFAULT_FIXTURE = "/tmp/guide_learn_fixture.json"
DEFAULT_SPLIT = 0.7
DEFAULT_SEED = 12345
DEFAULT_MODEL = "Qwen/Qwen2.5-1.5B-Instruct"
SMOKE_MODEL = "HuggingFaceTB/SmolLM2-360M-Instruct"

# The exact tokeniser shape the Perl benchmark uses (guide_learn_tokens): lower
# case, punctuation gone, one-character and stop words dropped.
STOP = {
    "the", "a", "an", "and", "or", "but", "if", "then", "than", "that",
    "this", "these", "those", "is", "are", "was", "were", "be", "been",
    "being", "am", "do", "does", "did", "doing", "have", "has", "had",
    "having", "i", "me", "my", "we", "our", "you", "your", "he", "she",
    "it", "its", "they", "them", "their", "to", "of", "in", "on", "at",
    "for", "with", "from", "by", "about", "into", "over", "after", "before",
    "under", "above", "as", "so", "such", "not", "no", "yes", "can", "could",
    "would", "should", "will", "shall", "may", "might", "must", "how", "what",
    "when", "where", "why", "who", "whom", "which", "please", "tell", "show",
    "give", "get", "want", "need", "like", "help",
}

# The Guide's closed action vocabulary in this fixture. A real run should pass
# the live vocabulary from ``help::live_verb_names``; the fixture names ten.
FIXTURE_ACTIONS = [
    "money", "agenda", "recall", "measure", "records",
    "person", "find", "weather", "play_music", "open_app",
]


# --------------------------------------------------------------------------
# Shared, standard-library-only logic. Imported by --self-test and reused by
# both the perceptron and the LoRA path, so the split and metrics are identical.
# --------------------------------------------------------------------------


def load_fixture(path):
    with open(path, "r", encoding="utf-8") as fh:
        rows = json.load(fh)
    return validate_fixture(rows)


def chronological_split(rows, fraction=DEFAULT_SPLIT):
    n = len(rows)
    test_n = int(n * (1 - fraction) + 0.5)
    cut = n - test_n
    return rows[:cut], rows[cut:]


def action_label(row):
    return row.get("action")


def router_system(actions):
    """The system line the router is trained and evaluated with.

    It is deliberately the smallest prompt that carries the closed vocabulary:
    the router's job is to pick one action, not to write the answer. The prose
    answer stays with the big model.
    """
    names = ", ".join(sorted(set(actions)))
    return (
        "You are the Guide inside JawnOS, a self-hosted personal desktop. "
        "Reply with exactly one JSON object and nothing else. The object has "
        "one key, \"action\", set to one of: " + names + "."
    )


def router_user(row):
    parts = ["Question: " + row.get("question", "").strip()]
    topic = (row.get("topic") or "").strip()
    app = (row.get("window_app") or "").strip()
    if topic:
        parts.append("Topic: " + topic)
    if app:
        parts.append("Window: " + app)
    return "\n".join(parts)


def target_text(row):
    return json.dumps({"action": action_label(row)}, separators=(",", ":"))


def parse_action(text):
    """Read the action out of a model reply.

    Accepts a bare JSON object, a fenced block, or the first balanced JSON
    object in prose. Returns None when nothing valid is there: an abstention is
    a miss, exactly as the Perl benchmark counts it.
    """
    if not isinstance(text, str):
        return None
    candidates = []
    stripped = text.strip()
    candidates.append(stripped)
    fence = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, re.S)
    if fence:
        candidates.append(fence.group(1))
    first = text.find("{")
    last = text.rfind("}")
    if first != -1 and last > first:
        candidates.append(text[first:last + 1])
    for candidate in candidates:
        try:
            obj = json.loads(candidate)
        except Exception:
            continue
        if isinstance(obj, dict) and isinstance(obj.get("action"), str) and obj["action"]:
            return obj["action"]
    return None


def accuracy(truth, pred):
    if not truth:
        return 0.0
    return sum(1 for t, p in zip(truth, pred) if t == p) / len(truth)


def macro_f1(truth, pred):
    """Macro-F1 over the classes present in the held-out truth.

    An undefined prediction is a miss and is never a prediction, the same
    convention as the Perl and Python benchmarks.
    """
    classes = sorted(set(truth))
    if not classes:
        return 0.0
    scores = []
    for c in classes:
        tp = sum(1 for t, p in zip(truth, pred) if t == c and p == c)
        fp = sum(1 for t, p in zip(truth, pred) if t != c and p == c)
        fn = sum(1 for t, p in zip(truth, pred) if t == c and p != c)
        if tp == 0 and (fp or fn):
            scores.append(0.0)
            continue
        precision = tp / (tp + fp) if (tp + fp) else 0.0
        recall = tp / (tp + fn) if (tp + fn) else 0.0
        f1 = (2 * precision * recall / (precision + recall)) if (precision + recall) else 0.0
        scores.append(f1)
    return sum(scores) / len(scores)


def coverage(pred):
    if not pred:
        return 0.0
    return sum(1 for p in pred if p is not None) / len(pred)


def majority(rows):
    counts = {}
    for row in rows:
        a = action_label(row)
        counts[a] = counts.get(a, 0) + 1
    if not counts:
        return None
    return sorted(counts, key=lambda a: (-counts[a], a))[0]


# --------------------------------------------------------------------------
# The production baseline, ported: a hashed multi-class perceptron over the
# question's words plus topic and app features (the shape in
# scripts/guide_learn_bench.pl and guide_turn_action_hint).
# --------------------------------------------------------------------------


def _fnv1a(text):
    h = 0x811C9DC5
    for byte in text.encode("utf-8"):
        h ^= byte
        h = (h * 0x01000193) & 0xFFFFFFFF
    return h


def _tokens(text):
    s = (text or "").lower()
    s = re.sub(r"[^a-z0-9\s]", "", s)
    return [t for t in s.split() if len(t) > 1 and t not in STOP]


def _features(row):
    feats = ["w:" + t for t in _tokens(row.get("question", ""))]
    topic = re.sub(r"[^a-z0-9]+", "", (row.get("topic") or "").lower())
    app = re.sub(r"[^a-z0-9]+", "", (row.get("window_app") or "").lower())
    if topic:
        feats.append("topic:" + topic)
    if app:
        feats.append("app:" + app)
    return feats


def _shuffle(arr, seed):
    """The Perl benchmark's LCG Fisher-Yates, reproduced exactly."""
    state = seed & 0x7FFFFFFF
    state = 1 if not state else state
    for i in range(len(arr) - 1, 0, -1):
        state = (1103515245 * state + 12345) & 0x7FFFFFFF
        j = state % (i + 1)
        arr[i], arr[j] = arr[j], arr[i]
    return arr


class PerceptronRouter:
    """The documented production baseline, ported to Python.

    Deterministic and matched to ``scripts/guide_learn_bench.pl``: the same
    tokeniser, FNV-1a features, LCG shaffle, class order and +1/-1 updates, so
    its numbers can be compared with the Perl report. It always predicts, so
    coverage is 100%.
    """

    def __init__(self, buckets=4096, epochs=8, seed=12345):
        self.buckets = buckets
        self.epochs = epochs
        self.seed = seed
        self.classes = []
        self.weights = {}

    def fit(self, rows):
        self.classes = sorted({action_label(r) for r in rows})
        self.weights = {c: {} for c in self.classes}
        feats = [
            [_fnv1a(f) % self.buckets for f in _features(row)] for row in rows
        ]
        order = list(range(len(rows)))
        for epoch in range(1, self.epochs + 1):
            _shuffle(order, self.seed + epoch)
            for i in order:
                row = rows[i]
                truth = action_label(row)
                best_score, best = -1e300, self.classes[0]
                for c in self.classes:
                    score = sum(self.weights[c].get(b, 0) for b in feats[i])
                    if score > best_score:
                        best_score, best = score, c
                if best == truth:
                    continue
                for b in feats[i]:
                    self.weights[truth][b] = self.weights[truth].get(b, 0) + 1
                    self.weights[best][b] = self.weights[best].get(b, 0) - 1
        return self

    def predict_one(self, row):
        buckets = [_fnv1a(f) % self.buckets for f in _features(row)]
        best_score, best = -1e300, self.classes[0]
        for c in self.classes:
            score = sum(self.weights[c].get(b, 0) for b in buckets)
            if score > best_score:
                best_score, best = score, c
        return best

    def predict(self, rows):
        return [self.predict_one(r) for r in rows]


# --------------------------------------------------------------------------
# Live ledger loading: read-only, and the same success predicate the Guide
# uses. This is what makes the experiment runnable once ratings accumulate.
# --------------------------------------------------------------------------


LEDGER_SQL = """
select question, topic, window_app, action
from guide_turn
where action is not null and length(action) > 0
  and question is not null and length(question) > 0
  and (verdict = 1 or outcome in ('confirmed', 'verified'))
  and (verdict is null or verdict <> 0)
  and (outcome is null or outcome not in ('failed', 'undone'))
order by timestamp asc
"""


def ledger_rows(path):
    if not os.path.exists(path):
        raise FileNotFoundError(path)
    conn = sqlite3.connect("file:%s?mode=ro" % path, uri=True)
    try:
        cur = conn.execute(LEDGER_SQL)
        names = [d[0] for d in cur.description]
        out = []
        for values in cur.fetchall():
            row = dict(zip(names, values))
            if row.get("action") and row.get("question"):
                out.append(row)
        return out
    finally:
        conn.close()


# --------------------------------------------------------------------------
# The LoRA path. Everything below imports torch/transformers/peft lazily, so
# --self-test, --plan and the perceptron baseline run with the stdlib only.
# --------------------------------------------------------------------------


def plan_text():
    return """\
Guide action-router LoRA experiment
===================================

What it trains
  A small open model to answer one JSON object, {"action": "<name>"}, for the
  Guide's question. It is a router, not the prose model: the big model keeps
  writing the answer.

Data
  The 60-row fixture, or a copy of guide_turn read with the production success
  predicate (verdict 1 or outcome confirmed/verified; never failed/undone).

Splits
  Chronological 70/30 (the fixture's 42/18) is the headline number. Leave-one-
  out is impractical for a fine-tune; use --folds 5 for a variance estimate.

Recipe (Colab or a rented GPU)
  python3 -m venv /tmp/jawnos-lora
  /tmp/jawnos-lora/bin/pip install torch transformers peft accelerate
  /tmp/jawnos-lora/bin/python qa/guide_router_lora_bench.py \\
      --fixture /tmp/guide_learn_fixture.json \\
      --lora --model Qwen/Qwen2.5-1.5B-Instruct \\
      --epochs 3 --lr 2e-4 --batch 4 --folds 5 \\
      --json /tmp/guide-router-lora.json

Smoke test on CPU
  --lora --model HuggingFaceTB/SmolLM2-360M-Instruct --epochs 1 --max-length 256

What to accept
  Only a router that beats the perceptron on a held-out slice of REAL turns by
  a real margin, with the same closed vocabulary and the same read-back guard.
  The fixture is hand-written, so its numbers are optimistic.

Guardrails
  Keep the closed action vocabulary and the verified read-back. A fine-tuned
  router can be confidently wrong; the guard, not the model, is what makes that
  safe. Never train on failed, undone or unrated turns.
"""


def _lora_run(rows, model_name, args):
    import torch
    from transformers import (
        AutoModelForCausalLM,
        AutoTokenizer,
        Trainer,
        TrainingArguments,
    )
    from peft import LoraConfig, TaskType, get_peft_model
    from torch.utils.data import Dataset

    actions = sorted({action_label(r) for r in rows})
    system = router_system(actions)

    class RouterDataset(Dataset):
        def __init__(self, items):
            self.items = items

        def __len__(self):
            return len(self.items)

        def __getitem__(self, idx):
            return self.items[idx]

    def encode(row, tok):
        prompt = system + "\n\n" + router_user(row) + "\n\nJSON:"
        target = target_text(row)
        p_ids = tok(prompt, add_special_tokens=False)["input_ids"]
        t_ids = tok(target + (tok.eos_token or ""), add_special_tokens=False)["input_ids"]
        ids = (p_ids + t_ids)[: args.max_length]
        labels = ([-100] * len(p_ids) + t_ids)[: args.max_length]
        return {"input_ids": ids, "labels": labels, "attention_mask": [1] * len(ids)}

    tok = AutoTokenizer.from_pretrained(model_name)
    if tok.pad_token is None:
        tok.pad_token = tok.eos_token

    base = AutoModelForCausalLM.from_pretrained(
        model_name, torch_dtype=torch.float16 if torch.cuda.is_available() else torch.float32
    )
    lora = LoraConfig(
        task_type=TaskType.CAUSAL_LM,
        r=args.rank,
        lora_alpha=args.rank * 2,
        lora_dropout=0.05,
        bias="none",
        target_modules=args.target_modules,
    )

    def build_model():
        # A fresh adapter over the same frozen base, so each fold trains from
        # scratch instead of carrying the previous fold's weights.
        return get_peft_model(base, lora)

    class Collator:
        def __call__(self, batch):
            width = max(len(b["input_ids"]) for b in batch)
            pad = tok.pad_token_id
            input_ids, labels, mask = [], [], []
            for b in batch:
                gap = width - len(b["input_ids"])
                input_ids.append(b["input_ids"] + [pad] * gap)
                labels.append(b["labels"] + [-100] * gap)
                mask.append(b["attention_mask"] + [0] * gap)
            return {
                "input_ids": torch.tensor(input_ids),
                "labels": torch.tensor(labels),
                "attention_mask": torch.tensor(mask),
            }

    def train_one(train_rows, test_rows, model):
        ds = RouterDataset([encode(r, tok) for r in train_rows])
        out = args.output or "/tmp/guide-router-lora-out"
        training = TrainingArguments(
            output_dir=out,
            num_train_epochs=args.epochs,
            learning_rate=args.lr,
            per_device_train_batch_size=args.batch,
            gradient_accumulation_steps=args.accumulate,
            logging_steps=10,
            save_strategy="no",
            report_to=[],
            seed=args.seed,
            fp16=torch.cuda.is_available(),
        )
        trainer = Trainer(model=model, args=training, train_dataset=ds, data_collator=Collator())
        trainer.train()
        model.eval()
        truth, pred, latencies = [], [], []
        for row in test_rows:
            prompt = system + "\n\n" + router_user(row) + "\n\nJSON:"
            inputs = tok(prompt, return_tensors="pt").to(model.device)
            started = time.perf_counter()
            with torch.no_grad():
                generated = model.generate(
                    **inputs,
                    max_new_tokens=32,
                    do_sample=False,
                    pad_token_id=tok.pad_token_id,
                )
            latencies.append((time.perf_counter() - started) * 1000.0)
            text = tok.decode(generated[0][inputs["input_ids"].shape[1]:], skip_special_tokens=True)
            truth.append(action_label(row))
            pred.append(parse_action(text))
        return truth, pred, latencies

    train_rows, test_rows = chronological_split(rows, args.split)
    if args.folds > 1:
        # Round-robin folds over the whole fixture; the report keeps every fold.
        folds = []
        for k in range(args.folds):
            test = rows[k::args.folds]
            train = [r for r in rows if r not in test]
            truth, pred, lat = train_one(train, test, build_model())
            folds.append(
                {
                    "fold": k,
                    "rows": len(test),
                    "accuracy": accuracy(truth, pred),
                    "macro_f1": macro_f1(truth, pred),
                    "coverage": coverage(pred),
                    "latency_ms": sum(lat) / len(lat) if lat else 0.0,
                }
            )
        return {"kind": "lora", "model": model_name, "folds": folds}

    truth, pred, lat = train_one(train_rows, test_rows, build_model())
    return {
        "kind": "lora",
        "model": model_name,
        "rows": len(rows),
        "train": len(train_rows),
        "test": len(test_rows),
        "accuracy": accuracy(truth, pred),
        "macro_f1": macro_f1(truth, pred),
        "coverage": coverage(pred),
        "latency_ms": sum(lat) / len(lat) if lat else 0.0,
        "predictions": [
            {"question": r.get("question"), "truth": t, "pred": p}
            for r, t, p in zip(test_rows, truth, pred)
        ],
    }


def run_full(rows, args):
    report = {}
    train_rows, test_rows = chronological_split(rows, args.split)
    truth = [action_label(r) for r in test_rows]

    started = time.perf_counter()
    perceptron = PerceptronRouter(seed=args.seed).fit(train_rows)
    pred = perceptron.predict(test_rows)
    elapsed_ms = (time.perf_counter() - started) * 1000.0

    report["perceptron"] = {
        "rows": len(rows),
        "train": len(train_rows),
        "test": len(test_rows),
        "accuracy": accuracy(truth, pred),
        "macro_f1": macro_f1(truth, pred),
        "coverage": coverage(pred),
        "train_and_predict_ms": elapsed_ms,
    }
    report["majority"] = {
        "accuracy": accuracy(truth, [majority(train_rows)] * len(test_rows)),
    }

    if args.lora:
        report["lora"] = _lora_run(rows, args.model, args)
    return report


# --------------------------------------------------------------------------
# Self-test: stdlib only.
# --------------------------------------------------------------------------


def self_test():
    checks = []

    def check(ok, label):
        checks.append((bool(ok), label))

    # --- fixture validation -------------------------------------------------
    good = [{"question": "play jazz", "action": "play_music"}]
    check(validate_fixture(good) == good, "fixture rows load")
    for bad in ([{"action": "money"}], [{"question": "x"}], {"not": "a list"}):
        try:
            validate_fixture(bad)
            check(False, "a malformed fixture is refused: %r" % (bad,))
        except ValueError:
            check(True, "a malformed fixture is refused: %r" % (bad,))

    # --- splits -------------------------------------------------------------
    rows = [{"question": "q%d" % i, "action": "money"} for i in range(60)]
    train, test = chronological_split(rows, 0.7)
    check(len(train) == 42 and len(test) == 18, "60 rows split 42 train / 18 test")

    # --- prompt and target --------------------------------------------------
    system = router_system(FIXTURE_ACTIONS)
    check("money" in system and "play_music" in system, "the system line carries the vocabulary")
    user = router_user({"question": "how much money", "topic": "Budget", "window_app": "accounting"})
    check("Question: how much money" in user, "the user line keeps the question")
    check("Topic: Budget" in user, "the user line carries the topic")
    check("Window: accounting" in user, "the user line carries the window")
    check(target_text({"action": "money"}) == '{"action":"money"}', "the target is a compact JSON action")

    # --- parsing ------------------------------------------------------------
    check(parse_action('{"action":"weather"}') == "weather", "a bare JSON object parses")
    check(parse_action('```json\n{"action":"agenda"}\n```') == "agenda", "a fenced JSON parses")
    check(parse_action('I would use {"action":"find"} here.') == "find", "JSON in prose parses")
    check(parse_action("no json at all") is None, "prose without JSON abstains")
    check(parse_action('{"action":""}') is None, "an empty action abstains")

    # --- metrics ------------------------------------------------------------
    t = ["a", "a", "b", "b"]
    p = ["a", "b", "b", None]
    check(abs(accuracy(t, p) - 0.5) < 1e-9, "accuracy counts a miss as wrong")
    check(abs(coverage(p) - 0.75) < 1e-9, "coverage counts the abstention")
    check(abs(macro_f1(["a", "b"], ["a", "b"]) - 1.0) < 1e-9, "macro-F1 scores perfect predictions 1.0")
    check(abs(macro_f1(["a", "a"], ["b", "b"])) < 1e-9, "macro-F1 scores a total miss 0.0")

    # --- majority -----------------------------------------------------------
    check(majority([{"action": "b"}, {"action": "a"}, {"action": "a"}]) == "a", "majority picks the common action")

    # --- fnv1a is deterministic --------------------------------------------
    check(_fnv1a("money") == _fnv1a("money"), "fnv1a is deterministic")
    check(_fnv1a("money") != _fnv1a("weather"), "different words hash apart")

    # --- the perceptron learns a separable set -----------------------------
    training = []
    for q in ("play jazz", "play rock", "play blues"):
        training.append({"question": q, "action": "play_music"})
    for q in ("is it raining", "weather today", "do i need an umbrella"):
        training.append({"question": q, "action": "weather"})
    router = PerceptronRouter(seed=12345).fit(training)
    check(router.predict(training) == [r["action"] for r in training], "the perceptron learns a separable set")

    # --- the ledger predicate ----------------------------------------------
    conn = sqlite3.connect(":memory:")
    try:
        conn.execute(
            "create table guide_turn (question text, topic text, window_app text, "
            "action text, verdict int, outcome text, timestamp int)"
        )
        conn.executemany(
            "insert into guide_turn values (?,?,?,?,?,?,?)",
            [
                ("how much money", "budget", "accounting", "money", 1, None, 1),
                ("is it raining", None, None, "weather", None, "verified", 2),
                ("play jazz", None, "music", "play_music", None, "confirmed", 3),
                ("play rock", None, "music", "play_music", 0, None, 4),
                ("play blues", None, "music", "play_music", None, "failed", 5),
                ("agenda today", None, None, "agenda", None, "ran", 6),
            ],
        )
        conn.commit()
        cur = conn.execute(LEDGER_SQL)
        got = [r[3] for r in cur.fetchall()]
        check(got == ["money", "weather", "play_music"], "the ledger query keeps only proven turns")
    finally:
        conn.close()

    failed = [label for ok, label in checks if not ok]
    for ok, label in checks:
        print(("ok   " if ok else "FAIL ") + label)
    if failed:
        print("\n%d/%d self-test checks failed" % (len(failed), len(checks)))
        return 1
    print("\nall %d self-test checks passed" % len(checks))
    return 0


# Helpers the self-test uses without touching the filesystem.
def validate_fixture(rows):
    if not isinstance(rows, list):
        raise ValueError("fixture must be a JSON array of rows")
    for i, row in enumerate(rows):
        if not isinstance(row, dict):
            raise ValueError("fixture row %d is not an object" % i)
        if not isinstance(row.get("action"), str) or not row.get("action"):
            raise ValueError("fixture row %d has no action" % i)
        if not isinstance(row.get("question"), str) or not row.get("question").strip():
            raise ValueError("fixture row %d has no question" % i)
    return rows


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="LoRA action-router experiment against the pure-Perl Guide "
        "perceptron baseline."
    )
    parser.add_argument("--fixture", default=DEFAULT_FIXTURE, help="fixture JSON (default: %(default)s)")
    parser.add_argument("--ledger", default=None, help="read guide_turn from this SQLite file (read-only)")
    parser.add_argument("--split", type=float, default=DEFAULT_SPLIT, help="chronological train fraction")
    parser.add_argument("--seed", type=int, default=DEFAULT_SEED, help="model seed")
    parser.add_argument("--lora", action="store_true", help="run the LoRA fine-tune (needs torch/transformers/peft)")
    parser.add_argument("--model", default=DEFAULT_MODEL, help="base model (default: %(default)s)")
    parser.add_argument("--epochs", type=int, default=3, help="LoRA epochs")
    parser.add_argument("--lr", type=float, default=2e-4, help="learning rate")
    parser.add_argument("--batch", type=int, default=4, help="per-device batch size")
    parser.add_argument("--accumulate", type=int, default=1, help="gradient accumulation steps")
    parser.add_argument("--max-length", type=int, default=384, help="token cap per example")
    parser.add_argument("--rank", type=int, default=8, help="LoRA rank")
    parser.add_argument(
        "--target-modules",
        default=["q_proj", "k_proj", "v_proj", "o_proj"],
        nargs="+",
        help="LoRA target modules",
    )
    parser.add_argument("--folds", type=int, default=1, help="round-robin folds for variance (default 1)")
    parser.add_argument("--output", default=None, help="LoRA Trainer output dir")
    parser.add_argument("--json", metavar="PATH", default=None, help="write the JSON report to PATH")
    parser.add_argument("--plan", action="store_true", help="print the GPU recipe and exit")
    parser.add_argument("--self-test", action="store_true", help="run the standard-library self-test and exit")
    args = parser.parse_args(argv)

    if args.self_test:
        return self_test()
    if args.plan:
        print(plan_text())
        return 0

    try:
        if args.ledger:
            rows = ledger_rows(args.ledger)
        else:
            if not os.path.exists(args.fixture):
                print(
                    "fixture not found: %s\nRegenerate it with the Perl one-liner "
                    "in this file's docstring." % args.fixture,
                    file=sys.stderr,
                )
                return 2
            rows = load_fixture(args.fixture)
    except (OSError, ValueError, sqlite3.Error) as exc:
        print("could not read the data: %s" % exc, file=sys.stderr)
        return 2

    if len(rows) < 10:
        print(
            "only %d labelled rows; the perceptron needs at least 10 to mean "
            "anything. Fill the ledger or use the fixture." % len(rows),
            file=sys.stderr,
        )
        return 2

    report = run_full(rows, args)
    table = report.get("perceptron", {})
    print("\nrows: %d  train: %d  test: %d" % (len(rows), table.get("train", 0), table.get("test", 0)))
    print("%-12s %8s %10s %9s" % ("model", "accuracy", "macro-F1", "coverage"))
    print("%-12s %7.1f%% %9.3f %8.1f%%" % (
        "perceptron",
        table.get("accuracy", 0) * 100,
        table.get("macro_f1", 0),
        table.get("coverage", 0) * 100,
    ))
    if "majority" in report:
        print("%-12s %7.1f%%" % ("majority", report["majority"]["accuracy"] * 100))
    if "lora" in report:
        lora = report["lora"]
        if "folds" in lora:
            for fold in lora["folds"]:
                print("%-12s %7.1f%% %9.3f %8.1f%% (fold %d)" % (
                    "lora", fold["accuracy"] * 100, fold["macro_f1"],
                    fold["coverage"] * 100, fold["fold"],
                ))
        else:
            print("%-12s %7.1f%% %9.3f %8.1f%%" % (
                "lora", lora["accuracy"] * 100, lora["macro_f1"], lora["coverage"] * 100,
            ))

    if args.json:
        payload = json.dumps(report, indent=2, sort_keys=True)
        if args.json == "-":
            print(payload)
        else:
            with open(args.json, "w", encoding="utf-8") as fh:
                fh.write(payload + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
