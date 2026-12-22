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
| `mail/evaluation_semantic` | off | `off`, `on`, or `ab` (weekly switchback) |
| `mail/evaluation_index_model` | blank | blank uses the Guide index's model, then `nomic-embed-text` |

The device row is read first, then the house `all` row, so one `all` setting
covers every device class. The index is off until the setting is `on` or `ab`.
Building it with the CLI does not turn it on.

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

## Every machine builds its own

The history syncs; the index does not. Each device with an Evaluation ability
builds its own `run/evaluation_index.db`:

- `evaluation_index_tick` runs beside the Guide and code index ticks in
  `job_evaluation_dispatch` (`perl/jobs.pl`). It checks whether the synced
  history or the model moved, takes a non-blocking lock, builds incrementally,
  and backs off for an hour after a failure.
- The first build is the only expensive one: about 57 reports is a short build
  on a computer; a phone should point `mail/ollama_embed_url` at its local
  llama.cpp server or the hub, not at the hosted fallback.
- A manual `--build` is still the way to fill a device immediately.
- Set `mail/evaluation_semantic` with `device = all` to turn it on for the
  phone, tablet, dev, hub and laptop together.

## A/B

`ab` assigns each scope by a stable hash of scope and week: a scope lands in
the index arm or the control arm for that week, and the assignment changes week
to week. Every report records `semantic_mode`, `semantic_arm` (`index` or
`none`) and `analogue_count`; the index still follows every new report so the
next index week has the corpus.

`perl scripts/evaluation_index_ab.pl --days 28` is the read-only comparison:
runs, tokens per run, analogues, report length, links, autolinks, prunes and
errors per arm. It shows whether the arms are balanced enough to read; it does
not claim a quality win from length or token count alone. `--json` is the
machine form.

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
report. A model change is a rebuild request, not a silent mix of vectors. The
runner also writes `__president/evaluation_index_request` (house-wide) and
runs the tick; every other machine sees the request on its next slow-loop pass
and refreshes its own index. The request is a timestamp, so a machine that has
already handled it does not build again.

## Deploying the fleet

1. Set `mail/evaluation_semantic` with `device = all` to `ab` (or `on`). The
   house row is the fallback for every device class that has no row of its own.
2. Let each machine update and restart. The slow-loop tick builds its own
   `run/evaluation_index.db` when the synced history or model moved.
3. On a device, verify and fill it now if needed:

   ```sh
   perl scripts/evaluation_index.pl --report
   perl scripts/evaluation_index.pl --build --if-stale
   ```

4. The phone and tablet need an embed endpoint they can reach: their local
   llama.cpp server or the hub. If neither is reachable the tick backs off for
   an hour and the report still runs without analogues.
5. Once both arms have reports, compare them:

   ```sh
   perl scripts/evaluation_index_ab.pl --days 28
   ```

## Privacy

- The index is machine-local and derived; it never rides the peer sync.
- The index stores no prose. A copy of `run/evaluation_index.db` gives vectors
  and report ids, not the reports.
- The index keeps raw local text and vectors; the outbound privacy filter runs
  on the embedding wire (`ai_embedding_texts`), so a remote or peer endpoint
  gets filtered report text and questions (a loopback Ollama is untouched). On a
  server/computer keep `ollama_embed_url` on the hub or a local daemon; the
  hosted fallback would send report prose to the model vendor.
- The sealed history remains the source of truth and the only copy of the prose.

## Tests

`t/1247-evaluation-index.t` covers build, unchanged reuse, query and excerpt,
incremental append, model-change rebuild and the setting gate.
