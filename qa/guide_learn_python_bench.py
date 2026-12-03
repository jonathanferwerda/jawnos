#!/usr/bin/env python3
"""Guide action-learning benchmark: standard Python ML vs the pure-Perl models.

This mirrors ``scripts/guide_learn_bench.pl`` on the same data and splits and
reports the same accuracy / macro-F1 / coverage / latency / model-size metrics,
so the Perl numbers in ``docs/guide-learn-bench.md`` can be compared directly
with what numpy + scikit-learn (and, optionally, a sentence-transformer) do.

The benchmark is read-only: it reads the fixture JSON (or the live ledger is
never read here) and writes nothing unless ``--json`` names a path.

Regenerate the fixture from the Perl benchmark::

    perl -MJSON::PP -e 'do "./scripts/guide_learn_bench.pl" or die $@; \
        print JSON::PP->new->canonical->encode(guide_learn_fixture_rows());' \
        > /tmp/guide_learn_fixture.json

Self-test (pure Python standard library; no numpy or sklearn needed)::

    python3 qa/guide_learn_python_bench.py --self-test

Full benchmark (requires numpy + scikit-learn in a local venv)::

    python3 -m venv /tmp/jawnos-py-venv
    /tmp/jawnos-py-venv/bin/pip install numpy scikit-learn
    /tmp/jawnos-py-venv/bin/python qa/guide_learn_python_bench.py \
        --fixture /tmp/guide_learn_fixture.json --json /tmp/guide-learn-python.json

Optional sentence-transformer comparison (large; not required)::

    /tmp/jawnos-py-venv/bin/pip install sentence-transformers
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time

DEFAULT_FIXTURE = "/tmp/guide_learn_fixture.json"
DEFAULT_SPLIT = 0.7
DEFAULT_SEED = 0
ST_MODEL_NAME = "sentence-transformers/all-MiniLM-L6-v2"

# --------------------------------------------------------------------------
# Shared, standard-library-only logic: splits, metrics, majority baseline.
# These are imported by --self-test and reused by the full run, so the split
# and metric definitions stay identical in both modes.
# --------------------------------------------------------------------------


def load_fixture(path):
    with open(path, "r", encoding="utf-8") as fh:
        rows = json.load(fh)
    if not isinstance(rows, list):
        raise ValueError("fixture must be a JSON array of rows")
    clean = []
    for i, row in enumerate(rows):
        if not isinstance(row, dict):
            raise ValueError("fixture row %d is not an object" % i)
        action = row.get("action")
        if not isinstance(action, str) or not action:
            raise ValueError("fixture row %d has no action" % i)
        clean.append(row)
    return clean


def feature_text(row):
    """Word bag plus topic and app as categorical tokens.

    This is the information the Perl perceptron sees (``guide_learn_features``):
    the question's words, plus one ``topic:`` feature and one ``app:`` feature
    when present. TF-IDF tokenises the combined string.
    """
    parts = [(row.get("question") or "").strip()]
    topic = re.sub(r"[^a-z0-9]+", "", (row.get("topic") or "").lower())
    app = re.sub(r"[^a-z0-9]+", "", (row.get("window_app") or "").lower())
    if topic:
        parts.append("topic_" + topic)
    if app:
        parts.append("app_" + app)
    return " ".join(p for p in parts if p)


def chronological_split(rows, frac=DEFAULT_SPLIT):
    """Mirror guide_learn_evaluate: first 70% train, remainder test.

    ``ntest = int(n * (1 - frac) + 0.5)`` clamped to ``[1, n-1]``, exactly as
    the Perl benchmark computes it.
    """
    n = len(rows)
    if n < 2:
        raise ValueError("need at least two labelled turns")
    ntest = int(n * (1 - frac) + 0.5)
    if ntest < 1:
        ntest = 1
    if ntest >= n:
        ntest = n - 1
    ntrain = n - ntest
    train = list(range(ntrain))
    test = list(range(ntrain, n))
    return train, test


def loo_folds(rows):
    """One fold per row: train on every other row, test on the held-out one."""
    n = len(rows)
    if n < 2:
        raise ValueError("need at least two labelled turns")
    folds = []
    for i in range(n):
        train = [j for j in range(n) if j != i]
        folds.append((train, [i]))
    return folds


def majority(rows):
    """Most common action; ties break by ascending name, like the Perl sort."""
    counts = {}
    for row in rows:
        counts[row["action"]] = counts.get(row["action"], 0) + 1
    if not counts:
        return None
    return sorted(counts, key=lambda a: (-counts[a], a))[0]


def accuracy(truth, pred):
    if not truth:
        return 0.0
    ok = sum(1 for t, p in zip(truth, pred) if p is not None and p == t)
    return ok / len(truth)


def macro_f1(truth, pred):
    """Macro-F1 over the classes present in ``truth``.

    Mirrors ``guide_learn_macro_f1`` exactly: an undefined prediction is a miss
    for the true class and never counts as a prediction for any class.
    """
    if not truth:
        return 0.0
    support = {}
    tp = {}
    fp = {}
    fn = {}
    for t in truth:
        support[t] = support.get(t, 0) + 1
    for t, p in zip(truth, pred):
        if p is not None and p == t:
            tp[t] = tp.get(t, 0) + 1
        else:
            fn[t] = fn.get(t, 0) + 1
            if p is not None:
                fp[p] = fp.get(p, 0) + 1
    classes = sorted(c for c in support if support[c])
    if not classes:
        return 0.0
    total = 0.0
    for c in classes:
        a = tp.get(c, 0)
        b = fp.get(c, 0)
        d = fn.get(c, 0)
        denom = 2 * a + b + d
        if denom:
            total += (2 * a) / denom
    return total / len(classes)


def coverage(pred):
    if not pred:
        return 0.0
    return sum(1 for p in pred if p is not None) / len(pred)


# --------------------------------------------------------------------------
# Full-mode model adapters. numpy/sklearn are imported lazily inside these
# factories so --self-test never needs them.
# --------------------------------------------------------------------------


class _SkTextModel:
    """Thin fit/predict/size wrapper over a scikit-learn estimator."""

    def __init__(self, name, factory):
        self.name = name
        self._factory = factory
        self._est = None

    def fit(self, docs, y):
        self._est = self._factory()
        self._est.fit(docs, y)
        return self

    def predict(self, docs):
        return list(self._est.predict(docs))

    def size_bytes(self):
        import pickle

        return len(pickle.dumps(self._est))


class _EmbeddingModel:
    """Sentence-transformer embeddings + a sklearn classifier."""

    def __init__(self, name, embedder, factory):
        self.name = name
        self._embedder = embedder
        self._factory = factory
        self._clf = None

    def _encode(self, docs):
        import numpy as np

        return np.asarray(
            self._embedder.encode(list(docs), normalize_embeddings=True)
        )

    def fit(self, docs, y):
        self._clf = self._factory()
        self._clf.fit(self._encode(docs), y)
        return self

    def predict(self, docs):
        return list(self._clf.predict(self._encode(docs)))

    def size_bytes(self):
        import pickle

        return len(pickle.dumps(self._clf))


class _MajorityModel:
    """Always predict the training majority; a stdlib reference point."""

    def __init__(self, name="majority baseline"):
        self.name = name
        self._label = None

    def fit(self, docs, y):
        counts = {}
        for label in y:
            counts[label] = counts.get(label, 0) + 1
        self._label = sorted(counts, key=lambda a: (-counts[a], a))[0]
        return self

    def predict(self, docs):
        return [self._label for _ in docs]

    def size_bytes(self):
        return len(self._label.encode("utf-8")) if self._label else 0


def _sklearn_factories(seed):
    from sklearn.decomposition import TruncatedSVD
    from sklearn.feature_extraction.text import TfidfVectorizer
    from sklearn.linear_model import LogisticRegression
    from sklearn.neighbors import KNeighborsClassifier
    from sklearn.neural_network import MLPClassifier
    from sklearn.pipeline import Pipeline
    from sklearn.svm import LinearSVC

    def tfidf():
        return TfidfVectorizer(stop_words="english", sublinear_tf=True)

    specs = [
        (
            "TF-IDF + LogReg",
            lambda: Pipeline(
                [
                    ("tfidf", tfidf()),
                    (
                        "clf",
                        LogisticRegression(
                            max_iter=1000, random_state=seed, C=10.0
                        ),
                    ),
                ]
            ),
        ),
        (
            "TF-IDF + LinearSVC",
            lambda: Pipeline(
                [
                    ("tfidf", tfidf()),
                    ("clf", LinearSVC(max_iter=5000, random_state=seed)),
                ]
            ),
        ),
    ]
    for k in (1, 3, 5):
        specs.append(
            (
                "TF-IDF + kNN(k=%d, cosine)" % k,
                lambda k=k: Pipeline(
                    [
                        ("tfidf", tfidf()),
                        (
                            "clf",
                            KNeighborsClassifier(
                                n_neighbors=k, metric="cosine"
                            ),
                        ),
                    ]
                ),
            )
        )
    specs.append(
        (
            "TF-IDF -> LSA(20) + LogReg",
            lambda: Pipeline(
                [
                    ("tfidf", tfidf()),
                    ("svd", TruncatedSVD(n_components=20, random_state=seed)),
                    (
                        "clf",
                        LogisticRegression(
                            max_iter=1000, random_state=seed, C=10.0
                        ),
                    ),
                ]
            ),
        )
    )
    specs.append(
        (
            "TF-IDF -> MLP(64)",
            lambda: Pipeline(
                [
                    ("tfidf", tfidf()),
                    (
                        "clf",
                        MLPClassifier(
                            hidden_layer_sizes=(64,),
                            max_iter=2000,
                            alpha=1e-4,
                            random_state=seed,
                        ),
                    ),
                ]
            ),
        )
    )
    return [(_SkTextModel(name, factory)) for name, factory in specs]


def _sentence_transformer_models(seed, verbose=True):
    """Return embedding models, or [] if the optional stack is unavailable."""
    try:
        from sentence_transformers import SentenceTransformer
    except Exception as exc:  # ImportError or a broken install
        if verbose:
            print(
                "sentence-transformers unavailable (%s); skipping embeddings"
                % exc,
                file=sys.stderr,
            )
        return []
    try:
        embedder = SentenceTransformer(ST_MODEL_NAME)
    except Exception as exc:
        if verbose:
            print(
                "could not load %s (%s); skipping embeddings"
                % (ST_MODEL_NAME, exc),
                file=sys.stderr,
            )
        return []

    from sklearn.linear_model import LogisticRegression
    from sklearn.neighbors import KNeighborsClassifier

    print(
        "loaded %s (embedding dimension %d)"
        % (ST_MODEL_NAME, embedder.get_sentence_embedding_dimension()),
        file=sys.stderr,
    )
    return [
        _EmbeddingModel(
            "MiniLM + LogReg",
            embedder,
            lambda: LogisticRegression(
                max_iter=1000, random_state=seed, C=10.0
            ),
        ),
        _EmbeddingModel(
            "MiniLM + kNN(k=3, cosine)",
            embedder,
            lambda: KNeighborsClassifier(n_neighbors=3, metric="cosine"),
        ),
    ]


def evaluate(rows, folds, models, feature_fn=feature_text):
    """Score every model over the folds and return per-model metrics."""
    state = {}
    for model in models:
        state[model.name] = {
            "truth": [],
            "pred": [],
            "latency_us": 0.0,
            "train_s": 0.0,
            "size_bytes": 0,
        }

    for train_idx, test_idx in folds:
        train_rows = [rows[i] for i in train_idx]
        test_rows = [rows[i] for i in test_idx]
        docs_train = [feature_fn(r) for r in train_rows]
        docs_test = [feature_fn(r) for r in test_rows]
        y_train = [r["action"] for r in train_rows]

        for model in models:
            st = state[model.name]
            t0 = time.perf_counter()
            model.fit(docs_train, y_train)
            st["train_s"] += time.perf_counter() - t0
            st["size_bytes"] = model.size_bytes()
            for doc, row in zip(docs_test, test_rows):
                t1 = time.perf_counter()
                pred = model.predict([doc])[0]
                st["latency_us"] += (time.perf_counter() - t1) * 1e6
                st["truth"].append(row["action"])
                st["pred"].append(pred)

    results = {}
    for model in models:
        st = state[model.name]
        n_pred = len(st["truth"])
        results[model.name] = {
            "accuracy": accuracy(st["truth"], st["pred"]),
            "macro_f1": macro_f1(st["truth"], st["pred"]),
            "coverage": coverage(st["pred"]),
            "latency_us": (st["latency_us"] / n_pred) if n_pred else 0.0,
            "train_s": st["train_s"],
            "size_bytes": st["size_bytes"],
            "size_human": _size_human(st["size_bytes"]),
        }
    return results


def _size_human(nbytes):
    if nbytes >= 1024 * 1024:
        return "%.1f MB" % (nbytes / (1024 * 1024))
    if nbytes >= 1024:
        return "%.1f KB" % (nbytes / 1024)
    return "%d B" % nbytes


# --------------------------------------------------------------------------
# Full run
# --------------------------------------------------------------------------


def run_full(fixture, split, seed, json_path, verbose=True, embeddings=True):
    import warnings

    warnings.filterwarnings("ignore")

    # Fail clearly if the environment is wrong.
    import numpy  # noqa: F401
    import sklearn  # noqa: F401

    rows = load_fixture(fixture)
    n = len(rows)
    train_idx, test_idx = chronological_split(rows, split)

    models = _sklearn_factories(seed)
    if embeddings:
        models.extend(_sentence_transformer_models(seed, verbose=verbose))
    models.append(_MajorityModel())

    report = {
        "fixture": fixture,
        "rows": n,
        "classes": sorted({r["action"] for r in rows}),
        "split_fraction": split,
        "seed": seed,
        "environment": {
            "python": sys.version.split()[0],
            "numpy": numpy.__version__,
            "sklearn": sklearn.__version__,
        },
        "splits": {},
    }

    chronological = [
        (
            "chronological",
            [(train_idx, test_idx)],
            len(train_idx),
            len(test_idx),
        ),
        ("leave-one-out", loo_folds(rows), n - 1, n),
    ]
    for mode, folds, ntrain, ntest in chronological:
        results = evaluate(rows, folds, models)
        report["splits"][mode] = {
            "train_size": ntrain,
            "test_size": ntest,
            "models": results,
        }

    if verbose:
        _print_report(report)

    if json_path:
        text = json.dumps(report, indent=2, sort_keys=True)
        if json_path == "-":
            sys.stdout.write(text + "\n")
        else:
            with open(json_path, "w", encoding="utf-8") as fh:
                fh.write(text + "\n")
    return report


def _print_report(report):
    out = []
    out.append(
        "Guide learn Python benchmark: %d rows, %d actions"
        % (report["rows"], len(report["classes"]))
    )
    out.append(
        "environment: python %s, numpy %s, scikit-learn %s"
        % (
            report["environment"]["python"],
            report["environment"]["numpy"],
            report["environment"]["sklearn"],
        )
    )
    for mode, data in report["splits"].items():
        out.append("")
        out.append(
            "%s split (%d train / %d test per fold)"
            % (mode, data["train_size"], data["test_size"])
        )
        out.append(
            "%-32s %8s %9s %9s %10s %10s"
            % ("model", "acc", "macro-F1", "coverage", "latency", "size")
        )
        # Sort by accuracy descending for readability.
        for name, m in sorted(
            data["models"].items(), key=lambda kv: -kv[1]["accuracy"]
        ):
            out.append(
                "%-32s %7.1f%% %9.3f %8.1f%% %8.1f us %10s"
                % (
                    name,
                    m["accuracy"] * 100,
                    m["macro_f1"],
                    m["coverage"] * 100,
                    m["latency_us"],
                    m["size_human"],
                )
            )
    sys.stdout.write("\n".join(out) + "\n")


# --------------------------------------------------------------------------
# Self-test (standard library only)
# --------------------------------------------------------------------------


def self_test():
    checks = []

    def check(cond, label):
        checks.append((bool(cond), label))

    # --- chronological split mirrors the Perl ntest formula ---------------
    train, test = chronological_split(list(range(60)))
    check(train == list(range(42)), "60 rows split 42 train")
    check(test == list(range(42, 60)), "60 rows split 18 test")
    train, test = chronological_split(list(range(6)))
    check(len(train) == 4 and len(test) == 2, "6 rows split 4/2")
    train, test = chronological_split(list(range(10)))
    check(len(train) == 7 and len(test) == 3, "10 rows split 7/3")
    check(
        set(train).isdisjoint(test) and (len(train) + len(test)) == 10,
        "chronological split covers every row once",
    )

    # --- leave-one-out -----------------------------------------------------
    rows = [{"action": "a"}, {"action": "b"}, {"action": "a"}, {"action": "c"}]
    folds = loo_folds(rows)
    check(len(folds) == 4, "LOO makes one fold per row")
    check(
        all(len(te) == 1 and len(tr) == 3 for tr, te in folds),
        "each LOO fold holds one row out of three",
    )
    check(
        [te[0] for _, te in folds] == [0, 1, 2, 3],
        "LOO tests every row exactly once",
    )

    # --- accuracy ----------------------------------------------------------
    check(
        accuracy(["a", "b", "c"], ["a", "x", "c"]) == 2 / 3,
        "accuracy counts matches",
    )
    check(accuracy(["a"], [None]) == 0.0, "an abstention counts as a miss")
    check(accuracy([], []) == 0.0, "empty truth scores zero")

    # --- macro-F1 matches the hand-computed Perl formula ------------------
    truth = ["a", "a", "b", "c"]
    pred = ["a", "b", "b", None]
    # a: 2*1/(2+0+1)=2/3; b: 2*1/(2+1+0)=2/3; c: 0 -> macro 4/9
    check(abs(macro_f1(truth, pred) - 4.0 / 9.0) < 1e-9, "macro-F1 = 4/9")
    check(macro_f1(["a", "a"], ["a", "a"]) == 1.0, "perfect macro-F1 is 1")
    check(macro_f1(["a", "a"], ["b", "b"]) == 0.0, "all-wrong macro-F1 is 0")
    # A class predicted but absent from truth must not add a class.
    check(
        abs(macro_f1(["a"], ["b"]) - 0.0) < 1e-9,
        "macro-F1 ignores classes absent from truth",
    )

    # --- coverage ----------------------------------------------------------
    check(coverage(["a", None, "b"]) == 2 / 3, "coverage counts non-abstentions")
    check(coverage([]) == 0.0, "empty coverage is zero")

    # --- majority baseline on an inline fixture ---------------------------
    inline = [
        {"question": "play jazz", "action": "play_music"},
        {"question": "play rock", "action": "play_music"},
        {"question": "is it raining", "action": "weather"},
        {"question": "play blues", "action": "play_music"},
        {"question": "weather today", "action": "weather"},
    ]
    check(majority(inline) == "play_music", "majority picks the common action")
    check(
        majority(
            [
                {"action": "b"},
                {"action": "a"},
            ]
        )
        == "a",
        "majority breaks ties by ascending name",
    )
    # A trivial majority predictor over the chronological split.
    model = _MajorityModel().fit([], [r["action"] for r in inline[:4]])
    pred = model.predict(["", "", "", "", ""])
    check(pred == ["play_music"] * 5, "majority predictor always answers its label")
    check(
        abs(accuracy([r["action"] for r in inline], pred) - 3 / 5) < 1e-9,
        "majority baseline gets 3/5 on the inline fixture",
    )

    # --- feature text mirrors the Perl feature set ------------------------
    text = feature_text(
        {
            "question": "How much MONEY do I have?",
            "topic": "Budget",
            "window_app": "accounting",
        }
    )
    check("How much MONEY do I have?" in text, "feature text keeps the question")
    check("topic_budget" in text, "feature text carries the topic token")
    check("app_accounting" in text, "feature text carries the app token")
    bare = feature_text({"question": "play jazz", "topic": "", "window_app": ""})
    check(
        "topic_" not in bare and "app_" not in bare,
        "empty topic/app contribute no token",
    )

    failed = [label for ok, label in checks if not ok]
    for ok, label in checks:
        print(("ok   " if ok else "FAIL ") + label)
    if failed:
        print("\n%d/%d self-test checks failed" % (len(failed), len(checks)))
        return 1
    print("\nall %d self-test checks passed" % len(checks))
    return 0


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Compare Python ML models with the pure-Perl Guide action "
        "predictor on the same fixture and splits."
    )
    parser.add_argument(
        "--fixture",
        default=DEFAULT_FIXTURE,
        help="fixture JSON (default: %(default)s)",
    )
    parser.add_argument(
        "--split",
        type=float,
        default=DEFAULT_SPLIT,
        help="chronological train fraction (default: %(default)s)",
    )
    parser.add_argument(
        "--seed", type=int, default=DEFAULT_SEED, help="model seed (default: 0)"
    )
    parser.add_argument(
        "--json",
        metavar="PATH",
        default=None,
        help="write the JSON report to PATH; '-' prints it to stdout",
    )
    parser.add_argument(
        "--no-embeddings",
        action="store_true",
        help="skip the optional sentence-transformer models even if installed",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="run the standard-library self-test and exit",
    )
    args = parser.parse_args(argv)

    if args.self_test:
        return self_test()

    if not os.path.exists(args.fixture):
        print(
            "fixture not found: %s\nRegenerate it with the Perl one-liner in "
            "this file's docstring." % args.fixture,
            file=sys.stderr,
        )
        return 2

    try:
        import numpy  # noqa: F401
        import sklearn  # noqa: F401
    except Exception as exc:
        print(
            "numpy and scikit-learn are required for the full benchmark (%s)."
            " Create a venv as documented in this file's docstring; "
            "--self-test needs neither." % exc,
            file=sys.stderr,
        )
        return 2

    run_full(
        args.fixture,
        args.split,
        args.seed,
        args.json,
        embeddings=not args.no_embeddings,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
