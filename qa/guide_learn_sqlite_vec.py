#!/usr/bin/env python3
"""Guide learned-action routing: sqlite-vec nearest-neighbour benchmark.

Mirrors the split and metrics of ``scripts/guide_learn_bench.pl`` so a
retrieval model can be compared with the weighted memory and perceptron on the
same fixture:

  * chronological split (first 70% train, last 30% test),
  * leave-one-out (59 train / one held-out turn per fold),
  * accuracy, macro-F1, coverage, average prediction latency, vector/index size.

Two feature spaces are available:

  * default: TF-IDF (word 1-2 grams) -> TruncatedSVD (``--svd-dim``, default 128)
    -> row-normalised vectors, then stored in a sqlite-vec ``vec0`` table.
  * ``--st``: sentence-transformers ``all-MiniLM-L6-v2`` embeddings (optional;
    skipped with a clear message when the package or model is unavailable).

The script imports only the standard library at module load time. numpy,
scikit-learn and sqlite-vec are imported lazily inside full mode so
``--self-test`` runs on a bare Python 3 interpreter.

Regenerate the default fixture from the Perl benchmark:

  perl -MJSON::PP -e 'do "./scripts/guide_learn_bench.pl" or die $@; \
    print JSON::PP->new->canonical->encode(guide_learn_fixture_rows());' \
    > /tmp/guide_learn_fixture.json

Usage:

  python3 qa/guide_learn_sqlite_vec.py                # both splits, TF-IDF
  python3 qa/guide_learn_sqlite_vec.py --st           # sentence-transformers
  python3 qa/guide_learn_sqlite_vec.py --json         # one JSON object
  python3 qa/guide_learn_sqlite_vec.py --self-test    # stdlib only
"""

import argparse
import json
import math
import sys
import time

DEFAULT_FIXTURE = "/tmp/guide_learn_fixture.json"
DEFAULT_K = (1, 3, 5)
DEFAULT_SPLIT = 0.7
DEFAULT_SVD_DIM = 128
DEFAULT_ST_MODEL = "all-MiniLM-L6-v2"


# --------------------------------------------------------------- pure helpers
# Everything below is standard library only and is exercised by --self-test.

def chronological_split(n, frac=DEFAULT_SPLIT):
    """Return (train_indices, test_indices) matching the Perl split.

    The Perl code computes ntest = int(n*(1-frac)+0.5), clamps it to [1, n-1],
    and trains on the first ntrain rows. Mirrored exactly.
    """
    if n < 2:
        raise ValueError("need at least two rows to split")
    ntest = int(n * (1.0 - frac) + 0.5)
    ntest = max(1, ntest)
    ntest = min(ntest, n - 1)
    ntrain = n - ntest
    return list(range(ntrain)), list(range(ntrain, n))


def loo_folds(n):
    """Return [(train_indices, [held_out_index]) ...], one fold per row."""
    if n < 2:
        raise ValueError("need at least two rows to fold")
    return [
        ([j for j in range(n) if j != i], [i])
        for i in range(n)
    ]


def accuracy(truth, pred):
    """Accuracy; an undef/None prediction is a miss (as in the Perl code)."""
    if not truth:
        return 0.0
    hit = sum(1 for t, p in zip(truth, pred) if p is not None and p == t)
    return hit / len(truth)


def macro_f1(truth, pred):
    """Macro-F1 over the classes present in the held-out truth.

    An undef prediction is a miss for the true class and never a prediction,
    which matches guide_learn_macro_f1 in scripts/guide_learn_bench.pl.
    """
    if not truth:
        return 0.0
    support, tp, fp, fn = {}, {}, {}, {}
    for t in truth:
        support[t] = support.get(t, 0) + 1
    for t, p in zip(truth, pred):
        if p is not None and p == t:
            tp[t] = tp.get(t, 0) + 1
        else:
            fn[t] = fn.get(t, 0) + 1
            if p is not None:
                fp[p] = fp.get(p, 0) + 1
    classes = sorted(support)
    if not classes:
        return 0.0
    total = 0.0
    for c in classes:
        a = tp.get(c, 0)
        b = fp.get(c, 0)
        d = fn.get(c, 0)
        if a + b + d:
            total += (2.0 * a) / (2.0 * a + b + d)
    return total / len(classes)


def majority_vote(labels):
    """Most common label; ties break to the lexicographically smallest.

    This mirrors Perl's ``sort { $count{$b} <=> $count{$a} || $a cmp $b }``.
    Returns None for an empty list (abstain).
    """
    if not labels:
        return None
    counts = {}
    for label in labels:
        counts[label] = counts.get(label, 0) + 1
    return sorted(counts, key=lambda label: (-counts[label], label))[0]


def vote_from_neighbors(neighbor_labels, k):
    """Majority vote over the first ``k`` neighbours (1-based k)."""
    if not neighbor_labels:
        return None
    k = max(1, min(int(k), len(neighbor_labels)))
    return majority_vote(neighbor_labels[:k])


def coverage(pred):
    if not pred:
        return 0.0
    return sum(1 for p in pred if p is not None) / len(pred)


def _bruteforce_neighbors(query, vectors, labels):
    """Nearest neighbours by L2 distance, nearest first (stdlib only)."""
    scored = []
    for vec, label in zip(vectors, labels):
        dist = math.sqrt(sum((a - b) ** 2 for a, b in zip(query, vec)))
        scored.append((dist, label))
    scored.sort(key=lambda pair: pair[0])
    return [label for _dist, label in scored]


# --------------------------------------------------------------- data loading

def load_fixture(path):
    with open(path, "r", encoding="utf-8") as fh:
        rows = json.load(fh)
    if not isinstance(rows, list) or not rows:
        raise ValueError("fixture must be a non-empty JSON array")
    for i, row in enumerate(rows):
        if not isinstance(row, dict) or "question" not in row or "action" not in row:
            raise ValueError("fixture row %d lacks question/action" % i)
    return rows


# -------------------------------------------------------------- full mode core

def _encode_tfidf_svd(train_questions, query_questions, svd_dim):
    """Fit TF-IDF + TruncatedSVD on the training fold and encode both sides."""
    import numpy as np
    from sklearn.feature_extraction.text import TfidfVectorizer
    from sklearn.decomposition import TruncatedSVD
    from sklearn.preprocessing import normalize

    vectorizer = TfidfVectorizer(ngram_range=(1, 2))
    train_matrix = vectorizer.fit_transform(train_questions)
    n_features = train_matrix.shape[1]
    n_components = max(1, min(int(svd_dim), n_features))
    svd = TruncatedSVD(n_components=n_components, random_state=1)
    train_vecs = svd.fit_transform(train_matrix)
    query_vecs = svd.transform(vectorizer.transform(query_questions))
    train_vecs = normalize(train_vecs)
    query_vecs = normalize(query_vecs)
    # The effective width is capped by the training rows as well as features.
    width = train_vecs.shape[1]
    return train_vecs, query_vecs, width


def _encode_sentence_transformers(train_questions, query_questions, embeds):
    import numpy as np
    from sklearn.preprocessing import normalize

    train_vecs = normalize(np.asarray([embeds[q] for q in train_questions]))
    query_vecs = normalize(np.asarray([embeds[q] for q in query_questions]))
    return train_vecs, query_vecs, train_vecs.shape[1]


class _VecIndex:
    """A tiny sqlite-vec vec0 table built once per fold."""

    def __init__(self, vectors, labels):
        import sqlite3
        import sqlite_vec

        self.conn = sqlite3.connect(":memory:")
        self.conn.enable_load_extension(True)
        sqlite_vec.load(self.conn)
        self.conn.enable_load_extension(False)
        width = len(vectors[0])
        self.conn.execute(
            "CREATE VIRTUAL TABLE items USING vec0(action text, embedding float[%d])"
            % width
        )
        self.conn.executemany(
            "INSERT INTO items(action, embedding) VALUES (?, ?)",
            [
                (label, sqlite_vec.serialize_float32([float(x) for x in vec]))
                for vec, label in zip(vectors, labels)
            ],
        )
        self.max_k = len(labels)
        self._serialize = sqlite_vec.serialize_float32

    def neighbors(self, query, k):
        limit = max(1, min(int(k), self.max_k))
        rows = self.conn.execute(
            "SELECT action, distance FROM items "
            "WHERE embedding MATCH ? ORDER BY distance LIMIT ?",
            (self._serialize([float(x) for x in query]), limit),
        ).fetchall()
        return [row[0] for row in rows]

    def close(self):
        self.conn.close()


def _score_predictions(truth, preds_by_k, latencies_us):
    results = {}
    n = len(truth)
    for k, pred in preds_by_k.items():
        results[str(k)] = {
            "accuracy": accuracy(truth, pred),
            "macro_f1": macro_f1(truth, pred),
            "coverage": coverage(pred),
            "latency_us": (sum(latencies_us) / n) if n else 0.0,
            "predictions": n,
        }
    return results


def evaluate(rows, mode, encode, ks, index_builder=_VecIndex):
    """Run one split and return metrics per k.

    ``encode(train_questions, query_questions)`` returns (train_vecs,
    query_vecs, width). ``mode`` is ``chronological`` or ``loo``.
    """
    n = len(rows)
    questions = [row["question"] for row in rows]
    labels = [row["action"] for row in rows]

    if mode == "loo":
        folds = loo_folds(n)
        train_size, test_size = n - 1, n
    else:
        train_idx, test_idx = chronological_split(n)
        folds = [(train_idx, test_idx)]
        train_size, test_size = len(train_idx), len(test_idx)

    truth = []
    preds_by_k = {k: [] for k in ks}
    latencies_us = []
    width = 0
    build_s = 0.0

    for train_idx, test_idx in folds:
        train_q = [questions[i] for i in train_idx]
        train_y = [labels[i] for i in train_idx]
        test_q = [questions[i] for i in test_idx]

        train_vecs, query_vecs, width = encode(train_q, test_q)

        t_build = time.perf_counter()
        index = index_builder(train_vecs, train_y)
        build_s += time.perf_counter() - t_build

        for row_index, query in zip(test_idx, query_vecs):
            truth.append(labels[row_index])
            t0 = time.perf_counter()
            neighbors = index.neighbors(query, max(ks))
            latencies_us.append((time.perf_counter() - t0) * 1e6)
            for k in ks:
                preds_by_k[k].append(vote_from_neighbors(neighbors, k))
        index.close()

    result = {
        "mode": "leave-one-out" if mode == "loo" else "chronological",
        "split": None if mode == "loo" else DEFAULT_SPLIT,
        "rows": n,
        "train_size": train_size,
        "test_size": test_size,
        "predictions": len(truth),
        "embed_dim": width,
        "vector_bytes": width * 4,
        "index_bytes": train_size * width * 4,
        "index_build_s": build_s,
        "results": _score_predictions(truth, preds_by_k, latencies_us),
    }
    return result


def run_full(args):
    rows = load_fixture(args.fixture)
    ks = tuple(args.k)

    embeds = None
    if args.st:
        try:
            from sentence_transformers import SentenceTransformer
        except Exception as exc:  # pragma: no cover - depends on install
            raise SystemExit(
                "sentence-transformers is not available (%s); "
                "run without --st or install it into a venv" % exc
            )
        model = SentenceTransformer(args.st_model)
        unique = list(dict.fromkeys(row["question"] for row in rows))
        encoded = model.encode(unique, normalize_embeddings=True)
        embeds = {q: vec for q, vec in zip(unique, encoded)}

        def encode(train_q, query_q):
            return _encode_sentence_transformers(train_q, query_q, embeds)

        method = "sentence-transformers/%s" % args.st_model
    else:
        def encode(train_q, query_q):
            return _encode_tfidf_svd(train_q, query_q, args.svd_dim)

        method = "tfidf-svd"

    modes = ["chronological", "loo"] if args.splits == "both" else [args.splits]
    report = {
        "source": "fixture",
        "fixture": args.fixture,
        "method": method,
        "svd_dim": None if args.st else args.svd_dim,
        "k": list(ks),
        "evaluations": {},
    }
    for mode in modes:
        report["evaluations"][mode] = evaluate(rows, mode, encode, ks)

    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print(_format_report(report))
    return 0


def _pct(x):
    return "%.1f%%" % (100.0 * x)


def _format_report(report):
    out = [
        "== data ==",
        "source: fixture (%s)" % report["fixture"],
        "method: %s" % report["method"],
        "turns: %d, k = %s"
        % (
            sum(ev["rows"] for ev in report["evaluations"].values()) // max(1, len(report["evaluations"])),
            ", ".join(str(k) for k in report["k"]),
        ),
    ]
    for mode, ev in report["evaluations"].items():
        out.append("")
        out.append("== %s (%d train / %d test, %d predictions) ==" %
                   (ev["mode"], ev["train_size"], ev["test_size"], ev["predictions"]))
        out.append("embedding: %d float32 per vector, ~%.1f KB index"
                   % (ev["embed_dim"], ev["index_bytes"] / 1024.0))
        out.append("%4s %9s %9s %9s %11s" %
                   ("k", "accuracy", "macro-F1", "coverage", "latency"))
        for k in report["k"]:
            r = ev["results"][str(k)]
            out.append("%4d %9s %9.3f %9s %8.0f us" %
                       (k, _pct(r["accuracy"]), r["macro_f1"],
                        _pct(r["coverage"]), r["latency_us"]))
    return "\n".join(out)


# ------------------------------------------------------------------- self-test

def _self_test():
    """Validate split, metrics and vote logic without third-party imports."""
    # Splits mirror the Perl benchmark on the 60-row fixture.
    train_idx, test_idx = chronological_split(60, 0.7)
    assert len(train_idx) == 42 and len(test_idx) == 18, (len(train_idx), len(test_idx))
    assert train_idx[0] == 0 and test_idx[-1] == 59
    assert chronological_split(2, 0.7) == ([0], [1])

    folds = loo_folds(60)
    assert len(folds) == 60
    assert all(len(train) == 59 and len(test) == 1 for train, test in folds)
    assert folds[0][1] == [0] and folds[-1][1] == [59]

    # Accuracy: an abstention is a miss.
    assert accuracy(["a", "b", "c"], ["a", "b", None]) == 2 / 3
    assert accuracy([], []) == 0.0

    # Macro-F1 matches the Perl definition on a hand-computed case.
    truth = ["a", "a", "b", "b"]
    pred = ["a", "b", "b", None]
    # a: tp=1, fp=0, fn=1 -> 2/3 ; b: tp=1, fn=1, fp=1 -> 2/4 = 0.5
    assert abs(macro_f1(truth, pred) - (2.0 / 3.0 + 0.5) / 2.0) < 1e-12, macro_f1(truth, pred)
    assert macro_f1(["x", "x"], ["x", "x"]) == 1.0
    assert macro_f1(["x"], [None]) == 0.0

    # Majority vote: count first, lexical tie-break second (Perl parity).
    assert majority_vote(["a", "a", "b"]) == "a"
    assert majority_vote(["b", "a"]) == "a"
    assert majority_vote([]) is None
    assert vote_from_neighbors(["a", "b", "a", "c"], 3) == "a"
    assert vote_from_neighbors(["a", "b"], 5) == "a"  # clamped to available

    # End-to-end vote on a tiny inline fixture (2-D, brute-force neighbours).
    vectors = [[1.0, 0.0], [0.9, 0.1], [0.0, 1.0], [0.1, 0.9], [1.0, 0.1]]
    labels = ["money", "money", "agenda", "agenda", "money"]
    assert _bruteforce_neighbors([1.0, 0.0], vectors, labels)[:3] == ["money", "money", "money"]
    assert vote_from_neighbors(_bruteforce_neighbors([0.0, 1.0], vectors, labels), 1) == "agenda"
    assert vote_from_neighbors(_bruteforce_neighbors([0.0, 1.0], vectors, labels), 5) == "money"
    assert coverage(["a", None]) == 0.5

    print("self-test ok: split, metrics and vote logic validated")
    return 0


# ------------------------------------------------------------------------ CLI

def _parse_ks(text):
    ks = tuple(int(part) for part in text.split(",") if part.strip())
    if not ks or any(k < 1 for k in ks):
        raise argparse.ArgumentTypeError("--k needs positive integers, e.g. 1,3,5")
    return ks


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="sqlite-vec nearest-neighbour benchmark for Guide action routing."
    )
    parser.add_argument("--fixture", default=DEFAULT_FIXTURE,
                        help="JSON fixture of {question,action,...} rows")
    parser.add_argument("--svd-dim", type=int, default=DEFAULT_SVD_DIM,
                        help="TF-IDF -> TruncatedSVD dimensions (default 128)")
    parser.add_argument("--k", type=_parse_ks, default=DEFAULT_K,
                        help="neighbour counts to vote over, e.g. 1,3,5")
    parser.add_argument("--st", action="store_true",
                        help="use sentence-transformers all-MiniLM-L6-v2 instead of TF-IDF/SVD")
    parser.add_argument("--st-model", default=DEFAULT_ST_MODEL,
                        help="sentence-transformers model name")
    parser.add_argument("--splits", choices=("both", "chronological", "loo"),
                        default="both", help="which split(s) to evaluate")
    parser.add_argument("--json", action="store_true", help="print one JSON object")
    parser.add_argument("--self-test", action="store_true",
                        help="validate split/metric/vote logic with the standard library only")
    args = parser.parse_args(argv)

    if args.self_test:
        return _self_test()

    return run_full(args)


if __name__ == "__main__":
    sys.exit(main())
