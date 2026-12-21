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
| `claimed_unverified` | a write answered ok (`action_ok=1`) but its read-back disagreed (`outcome=unverified`), with no verified/confirmed proof later in the same run. One occurrence is enough: the app accepted the command and its own state still says otherwise |
| `staged_loop` | a `staged` write, a confirmation question, then the same action/app/do `staged` again with no `ran`/`verified` row between |
| `no_terminal` | two or more action rows and no terminal `say`/`ask`/`done` |
| `waived_but_staged` | a `staged` action whose app has a remembered no-confirmation rule (the per-app fix should make future ones run) |
| `pronoun_failed` | a run that failed or did not complete asked a bare pronoun/ellipsis question |
| `recall_failed` | a run that failed or did not complete asked an explicit recall question |

The `claimed_unverified` finding is the "it said it did, but it did not" shape.
A write's route can answer ok before the browser or the relay has acted; the
read-back is what proves it. `guide_turn.verify_miss` keeps the sentence the
read-back missed on (bounded and redacted), and `guide_audit.pl` prints it as
`read-back:` under the question when the turn is a miss for another reason.

The no-confirmation rules come from the `__president/guide_rules` setting. A
rule with a non-empty `app` scopes to that app; an empty `app` scopes to an app
slug named as a whole word in `rule`/`match`. The rule's sentence must carry a
no-confirmation idea (`without … confirm`, `no … confirm`, `don't ask for
confirmation`, `never … confirm`, `confirm … off`); naming the app alone does
not waive the tick.

A `verified` or `confirmed` action is a completion: the browser loop stops on
the read-back and shows its observation, so the audit does not require a later
`say`/`done`. A terminal read that returned its observation is labelled
`verified` as well (the read is its own read-back), so a clean read finish is
also a completion. A run with an earlier orphan step and a verified finish is
therefore clean.

## Usage

For an agent audit, run `perl scripts/guide_audit.pl` with no `--days`: it folds
this audit on the saved `guide_audit_marker` window, so only new turns are
reviewed. Do not default to `--days 7`, which ignores the marker and re-reviews
turns already audited and fixed.

```sh
# the last week, in the house's own words
perl scripts/guide_completion_audit.pl --days 7

# one conversation, with clean runs shown too
perl scripts/guide_completion_audit.pl --conversation abc123 --verbose

# machine-readable; exit 1 if anything is wrong
perl scripts/guide_completion_audit.pl --days 7 --json --strict

# only what happened since a fix, on one device
perl scripts/guide_completion_audit.pl --since '2026-12-01 09:00' --device phone
```

Options:

- `--db PATH` — database to read (default `./database/jawnos.db`)
- `--days N` — window in days (default 7)
- `--since TIME` — read turns at or after `TIME` instead of the `--days`
  window. It takes precedence over `--days`, and the report still carries the
  supplied/default `days` for compatibility. Accepted forms:
  - epoch milliseconds, 13 digits (e.g. `1796581282000`)
  - epoch seconds, 10 digits (e.g. `1796581282`)
  - `YYYY-MM-DD`, `YYYY-MM-DD HH:MM`, or `YYYY-MM-DD HH:MM:SS`

  The date forms are read in the **box's local zone** (via
  `Time::Local::timelocal`), the same zone the report prints. A value it
  cannot read is a clear error and exit 2.
- `--device NAME` — read only turns whose `guide_turn.device` is exactly
  `NAME`
- `--json` — print one JSON object
- `--verbose` — also list runs that completed cleanly
- `--strict` — exit 1 when any finding is present
- `--conversation NAME` — read one conversation only
- `--limit N` — show at most N findings (default all)
- `--help` — usage, without opening a database

`--days` and `--limit` need a whole number; anything else is a clear error and
exit 2.

## JSON

```json
{
  "days": 7,
  "since": 1795976482000,
  "device": "",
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
    },
    {
      "conversation": "def456",
      "question": "resume music",
      "started_at": 1796581282000,
      "actions": [
        { "action": "app", "outcome": "unverified", "path": "model", "ok": 1, "question": "resume music" }
      ],
      "flags": ["claimed_unverified"],
      "last_success": null,
      "terminal": null,
      "verify_miss": "the player did not resume"
    }
  ],
  "summary": {
    "cap": 0,
    "repeat_failed": 0,
    "retry_after_success": 0,
    "claimed_unverified": 1,
    "staged_loop": 1,
    "no_terminal": 0,
    "waived_but_staged": 1,
    "pronoun_failed": 0,
    "recall_failed": 0
  }
}
```

`summary` counts findings per flag over the whole window, even when `--limit`
shortens `findings`. `since` is the lower bound actually used, in epoch
milliseconds (the `--since` value when given, otherwise `now - days`).
`device` is the device filter, or an empty string when none is set.

`guide_audit.pl --json` embeds this report under `completion` (with `ok: 1`) on
the same run, and its text report prints it as `== COMPLETION`; if the sibling
script is missing or fails, `guide_audit.pl` carries `ok: 0` and the error
instead and never changes its own exit code.

The human header prints `since <time>` (local zone) when `--since` was given
and `last N day(s)` otherwise; it adds `device: NAME` when `--device` is set.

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
