# Evaluation report index

The Evaluation agent can retrieve a few past reports that look like the current
one and put them in the briefing as `analogues`. The index is machine-local,
vector-only, and separate from the Guide's help index and the Coding agent's
code index. The embed service is shared; the file is not.

## Why a separate index

- `evaluation_history` is sealed personal prose; the Guide's index is the public
  help catalogue. Mixing them would put private reports in the Guide's build and
  grow its cold build and file.
- Evaluation reports are append-only and low-volume; the help catalogue changes
  on a different cadence.
- The benchmark (`docs/evaluation-index-embedders.md`) picked
  `nomic-embed-text`, the Guide's model, so the hub still loads one model. The
  index is separate; the model is shared.

## What is stored

`run/evaluation_index.db` (SQLite, never syncs):

| table | columns |
|---|---|
| `report` | `uuid`, `app`, `timestamp`, `body_hash`, `model`, `dim`, `vector` |
| `meta` | `model`, `dim`, `count`, `max_timestamp`, `built_at` |

The index holds **no report text**. `uuid` names the sealed
`evaluation_history` row; a query opens only the winners for the headline and a
500-character excerpt. `body_hash` is the SHA-256 of the embedded text, so an
unchanged report keeps its vector.

## Settings

| setting | default | meaning |
|---|---|---|
| `mail/evaluation_semantic` | off | turn the index on for the Evaluation agent |
| `mail/evaluation_index_model` | blank | blank uses the Guide index's model, then `nomic-embed-text` |

The index is off until the setting is on. Building it with the CLI does not
turn it on.

## Commands

```sh
# status (read-only)
perl scripts/evaluation_index.pl --report
perl scripts/evaluation_index.pl --report --json

# build the sealed history; incremental by text hash
perl scripts/evaluation_index.pl --build

# only when the history or chosen model moved
perl scripts/evaluation_index.pl --build --if-stale

# nearest reports for a question; no scope searches every report
perl scripts/evaluation_index.pl --query "why did my afternoon rest rise"
perl scripts/evaluation_index.pl --query "what changed" --app coffee --limit 3

# tests and a one-off build without the live settings
perl scripts/evaluation_index.pl --build --path /tmp/evaluation_index.db --model nomic-embed-text
```

The build writes only the index. `--report` and `--query` write nothing.

## How the agent uses it

Before the model call, `evaluation_agent` builds a query from the previous
report for the scope, or from the current constructs, tasks, related apps and
conditions when this is the first report. When the index is on it asks for three
analogues for the same app. The briefing gains:

```json
"analogues": [
  { "at": "...", "app": "coffee", "headline": "...", "excerpt": "...", "score": "0.81" }
]
```

The system prompt says these are precedent, not a template or a prediction. A
failed lookup is no analogues, never a failed evaluation run.

After a successful report is sealed, `evaluation_index_add` embeds just that
report. A model change is a rebuild request, not a silent mix of vectors.

## Privacy

- The index is machine-local and derived; it never rides the peer sync.
- The index stores no prose. A copy of `run/evaluation_index.db` gives vectors
  and report ids, not the reports.
- Building and querying send the report text or question to the embedding
  endpoint. On a server/computer keep `ollama_embed_url` on the hub or a local
  daemon; the hosted fallback would send report prose to the model vendor.
- The sealed history remains the source of truth and the only copy of the prose.

## Tests

`t/1247-evaluation-index.t` covers build, unchanged reuse, query and excerpt,
incremental append, model-change rebuild and the setting gate.
