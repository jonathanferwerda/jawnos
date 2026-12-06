# Guide completion audit

`scripts/guide_completion_audit.pl` reads the Guide's turn ledger (`guide_turn`)
and finds the runs a person would call **“the Guide did not complete it.”** It
is the read-only counterpart to `guide_audit.pl`: that script measures volume,
speed and misses; this one looks for the failure shapes inside a run.

## What it looks for

Rows are grouped by `conversation` and consecutive `question`. A `say`, `ask`
or `done` row is terminal and ends the run. Flags:

| Flag | Meaning |
| --- | --- |
| `cap` | six or more action rows with no terminal `say`/`ask`/`done` after them |
| `repeat_failed` | the same action signature failed at least twice (`action_ok=0`, or outcome `failed`/`unverified`) |
| `retry_after_success` | a completed success (`action_ok=1`, or `ran`/`verified`/`confirmed`; a `staged` proposal does not count) followed by a failed/unverified action in the same run, with no terminal answer |
| `staged_loop` | a `staged` write, a confirmation question, then the same action/app/do `staged` again with no `ran`/`verified` row between |
| `no_terminal` | two or more action rows and no terminal `say`/`ask`/`done` |
| `waived_but_staged` | a `staged` action whose app has a remembered no-confirmation rule (the per-app fix should make future ones run) |

The no-confirmation rules come from the `__president/guide_rules` setting. A
rule with a non-empty `app` scopes to that app; an empty `app` scopes to an app
slug named as a whole word in `rule`/`match`. The rule's sentence must carry a
no-confirmation idea (`without … confirm`, `no … confirm`, `don't ask for
confirmation`, `never … confirm`, `confirm … off`); naming the app alone does
not waive the tick.

A `verified` or `confirmed` action is a completion: the browser loop stops on
the read-back and shows its observation, so the audit does not require a later
`say`/`done`. A run with an earlier orphan step and a verified finish is
therefore clean.

## Usage

```sh
# the last week, in the house's own words
perl scripts/guide_completion_audit.pl --days 7

# one conversation, with clean runs shown too
perl scripts/guide_completion_audit.pl --conversation abc123 --verbose

# machine-readable; exit 1 if anything is wrong
perl scripts/guide_completion_audit.pl --days 7 --json --strict
```

Options:

- `--db PATH` — database to read (default `./database/jawnos.db`)
- `--days N` — window in days (default 7)
- `--json` — print one JSON object
- `--verbose` — also list runs that completed cleanly
- `--strict` — exit 1 when any finding is present
- `--conversation NAME` — read one conversation only
- `--limit N` — show at most N findings (default all)
- `--help` — usage, without opening a database

## JSON

```json
{
  "days": 7,
  "total": 123,
  "runs": 45,
  "findings": [
    {
      "conversation": "abc123",
      "question": "pause music",
      "started_at": 1796581282000,
      "actions": [
        { "action": "app", "outcome": "staged", "path": "", "ok": 1, "question": "pause music" }
      ],
      "flags": ["staged_loop", "waived_but_staged"],
      "last_success": null,
      "terminal": null
    }
  ],
  "summary": {
    "cap": 0,
    "repeat_failed": 0,
    "retry_after_success": 0,
    "staged_loop": 1,
    "no_terminal": 0,
    "waived_but_staged": 1
  }
}
```

`summary` counts findings per flag over the whole window, even when `--limit`
shortens `findings`.

## Read-only

The script opens SQLite with `mode=ro` (falling back to `PRAGMA query_only=ON`
when a build does not accept a URI), reads `guide_turn` and the `guide_rules`
setting, and writes nothing to the database, a setting or a file.

## Limitation

For an `app` action the ledger redacts the nested `params` to `[structured]`
before storing `action_args`. The audit therefore compares the **action shape**
(action verb plus `app`/`do`), not the payload. Two app writes to the same
app/action with different parameters look the same to `repeat_failed` and
`staged_loop`. The report never prints an `action_args` value.
