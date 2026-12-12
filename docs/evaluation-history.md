# Evaluation history

Evaluation used to keep only its latest report: one plain JSON setting, a
machine-local cache copy, and a rolling list of headlines. The next run could
not tell whether a relationship had been seen before, so a link was filed or
pruned from a single window. This page records the sealed history and the
persistence rule built on it.

## What is stored

`evaluation_history` keeps one row per successful report and one per migrated
headline:

| column | meaning |
|---|---|
| `uuid` | row id |
| `app` | the scope, or `__president` for the whole house |
| `kind` | `report` or `headline` (a migrated old headline) |
| `timestamp` | report time, epoch ms |
| `server_time`, `ost` | the ordinary sync stamps |
| `device`, `model`, `depth` | what produced the report |
| `run` | the `eval_...` run id; a migrated row uses `legacy:<timestamp>` |
| `tokens_in`, `tokens_out` | the ledger's counts for that run |
| `body` | the report JSON, sealed with the house key (`JS1:...`) |
| `body_hash` | SHA-256 of the plaintext JSON, for incremental work later |
| `schema_version` | the body shape |

The body holds the report text, headline, mentions, linked/autolinked/pruned
names, and the `evidence` block the run used:

```json
{
  "schema": 1,
  "text": "...",
  "headline": "...",
  "mentions": ["..."],
  "evidence": {
    "related": [ ... ],
    "around": [ ... ],
    "conditions": [ ... ],
    "different": [ ... ]
  }
}
```

The **snapshot** is not in the history. Only the next run needs it for
`since_last`, so it stays one sealed setting per scope, `evaluation_snapshot`,
overwritten each run. That keeps a year of reports affordable.

The metadata (`app`, time, model, device, tokens) stays readable so the table
can be listed and pruned without opening every report. The report body is the
part that can contain names, projects and narrative, and it is always sealed.
A machine with no house key does not store a report at all: it returns the
report for the live answer and records the store error, but never writes
plaintext.

## Reads and writes

`lib/JawnOS/Domain/EvaluationHistory.pm` owns the path:

- `evaluation_report_store($app, $report)` seals and inserts a successful
  report, writes the latest snapshot, and prunes the scope.
- `evaluation_report_for($app)` returns the latest report and its snapshot. It
  falls back to a sealed or plain legacy setting and, last, the old cache, so a
  machine that has not migrated still shows its report.
- `evaluation_headline_list($app, $limit)` reads the report and migrated
  headline rows.
- `evaluation_history_reports`, `evaluation_history_evidence` and
  `evaluation_history_standing` open recent reports for the agent.
- `evaluation_history_prune($app, $keep_days, $keep_max)` keeps 365 days and
  1,000 rows per scope by default.
- `evaluation_history_migrate($app)` is the backfill half.

Retention is bounded on purpose: a daily scope writes about 365 rows a year, a
weekly scope about 52, and a long hourly scope stops at 1,000 rows.

## Migration

`evaluation_history_v1` in `Accounting.pm` runs once. It:

1. Inserts each legacy report and headline as a sealed history row.
2. Seals the legacy `evaluation_report` and `evaluation_headlines` settings
   **in place** rather than deleting them. A peer may sync a settings deletion
   before it receives the new history row; a sealed fallback costs one row per
   scope and can be removed in a later cleanup.
3. Writes the sealed snapshot setting and deletes the plaintext cache copy.
4. Returns `0` when there is no house key, so the pass retries on the next
   login. It never writes plaintext.

Concurrent workers could run the legacy migration before any of them recorded
the backfill; the same report or headline then landed once per worker. The
migration now keeps one row per `app`, `kind`, `timestamp` and `body_hash`, and
`idx4_evaluation_history_unique` enforces that for every later write. Legacy
run ids are stable by scope, time and content, so a retry skips a row it
already wrote.

## Correlations require persistence

The event/condition read now uses `evaluation_evidence_days` (default 180,
clamped to 30..365) instead of a fixed 60. The daily Pearson stays at 30 days.

Each report's evidence block is read again on the next run. The standing list
counts, per `kind/app/measure`:

- `seen` - how many recent reports named the pair
- `of` - how many reports were read
- `first_seen`, `last_seen`

`seen` is persistence, not a count of independent observations: the report
windows overlap.

The rules:

- **Autolink** (`evaluation_context_scan`): keep the current `lift >= 3` and
  `hits >= 5`, and require `seen >= 2` with the first sighting at least seven
  days old.
- **Condition autolink**: keep the current `z/ratio/n` bar and require the same
  persistence.
- **The model's `Link:` line**: require the pair in the stored history for at
  least two reports and seven days.
- **Prune**: a linked pair is not removed on one quiet window. It stays while
  the history has named it within `max(2 x cadence, 45 days)`.

The briefing carries the bounded `standing` list, and the system prompt tells
the model that a pair found in one report is a watch item, not a relationship.

## Reading it before trusting it

`perl scripts/evaluation_correlation_audit.pl [--app NAME] [--days N] [--json]`
is read-only. It prints each current neighbour and condition with its
`seen/of` history, flags what would be linked now, and lists linked apps that
would be pruned. `--help` names the options. Run it on a scope before expecting
a link to appear; an app that is not on a cadence has no reports to persist.

## Embeddings

With a sealed history there is finally a corpus. `EvaluationIndex.pm` keeps a
machine-local, vector-only index in `run/evaluation_index.db`: one row per
report with its uuid, scope, time, text hash and vector, and no report prose.
A query opens only the winning sealed reports for a headline and excerpt.

The embedder comparison is `docs/evaluation-index-embedders.md`: 15 synthetic
reports and exactly 60 queries, scored at top-1/3/5 and MRR. `nomic-embed-text`
won on top-1 and MRR and is shared with the Guide; the index stays separate.
The benchmark is `qa/evaluation-index/bench.pl` and the corpus is
`qa/evaluation-index/fixture.json`. The index is off until
`mail/evaluation_semantic` is on; `scripts/evaluation_index.pl --build` fills it,
and the architecture, settings and privacy are `docs/evaluation-index.md`.

## Tests

`t/1244-evaluation-history.t` covers sealing, the latest read, the no-key path,
migration, standing and pruning. `t/1245-evaluation-correlations.t` covers the
link/autolink/prune persistence gates, the evidence window and the audit.
`t/235-database-bootstrap.t` pins the rebuilt factory seed.
