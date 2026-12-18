# The Guide's small contract

**Status:** built 2026-12-18. The typed Guide and its window associate use the
contract by default; the wrist and the peer rail keep the older list until
their own replay says otherwise. The executor still accepts every legacy
action, so this is a new front door, not a rewrite.

## The problem

The Guide grew roughly a hundred Guide verbs and almost two hundred app
actions. The audit's own words are that the failures are mostly **routing**
failures: which action to take, and with which slots. A model choosing one JSON
object from that surface spends its attention on the menu instead of the
person's request.

## The twelve verbs

`lib/JawnOS/Domain/GuideContract.pm` defines one small surface: six core verbs
and six record verbs.

| Verb | Shape | Runs |
|---|---|---|
| `answer` | `{"verb":"answer","text":"..."}` | `say`; the value first, then stop |
| `ask` | `{"verb":"ask","text":"..."}` | one clarifying question |
| `search` | `{"verb":"search","query":"..."}` | `find`; a thing by name or meaning, returned as what it found |
| `read` | `{"verb":"read","app":"budget","do":"account_balance"}` | a known app read action |
| `read` | `{"verb":"read","kind":"note","text":"..."}` | `records` over one record kind |
| `read` | `{"verb":"read","table":"appointments","metric":"count",...}` | the typed data read |
| `act` | `{"verb":"act","app":"market","do":"add_item","params":{...}}` | the app bridge; a write is staged |
| `act` | `{"verb":"act","do":"remind","text":"buy milk","when":"tomorrow at nine"}` | `remind`; a reminder, not a clock timer, alarm or repeat |
| `plan` | `{"verb":"plan","steps":[ ... ]}` | `program`, with each step normalized |
| `create` | `{"verb":"create","app":"meditate","title":"evening sit","when":"in 3 hours","type":"start","duration":"20 minutes"}` | a staged new appointment |
| `update` | `{"verb":"update","app":"email test","delay":"5 minutes"}` | a staged change to an existing appointment |
| `delete` | `{"verb":"delete","app":"email test","which":"upcoming"}` | a staged delete, named by `which` or `when` |
| `undo` | `{"verb":"undo"}` | reverses the last appointment change |
| `promote` | `{"verb":"promote"}` | saves the staged appointment proposal |
| `discard` | `{"verb":"discard"}` | drops the staged appointment proposal |

`act` also has general shapes that need no app action: `open`, `close`,
`play_music` and `remind`. A reminder's `when` is the person's own words, never
an epoch.

The record verbs are **top-level verbs, not `act` + `do`**, because the `do`
namespace already belongs to app actions: `notes/delete` is a real app action
(`perl/gb/app_actions.jawncode`), so `{"verb":"act","do":"delete"}` would
shadow it and "delete my note" would become an appointment delete. A verb
cannot collide with an app action. When `__president/guide_confirm` is `off`,
`create` and `update` save at once, so the prompt does not offer `promote` or
`discard`; a `delete` keeps its own Confirm tick (`guide_confirm_delete`) and
still stages.

A bare yes or no in the typed Guide answers a live appointment proposal
without a model turn: yes promotes it through the same path the Staged card
presses, and no discards it.  The `promote` and `discard` verbs remain for a
yes that carries another instruction ("yes, and play music") or for the person
who says "promote it"; a yes with a command on it is never read as a bare yes.

`guide_contract_normalize` turns the object into the legacy action the
executor already runs. A legacy object has no `verb` and passes through
untouched, so a model that ignores the contract still works, and a stored
action, a program step, a binding or a learned verb keeps its old path.

The controller normalizes the model's reply immediately after
`json_from_model` (`lib/JawnOS/Controller/manager_help.pm`), before the choice
guard, the honesty pass and the ledger row. The ledger therefore records the
legacy `action` the executor ran, so the existing audit and replay tools keep
working.

## The candidate resolver

`guide_contract_candidates($question, { memory => 0|1, limit => N })` returns
the few apps worth offering:

1. **lexical** — `voice_funnel_scope`, the person's exact word;
2. **semantic** — the help/app-action index (`semantic_query`), one document
   per declared action with its read/write kind;
3. **learned** — `guide_turn_action_fast`, the pure-Perl perceptron;
4. **record** — the record-memory index, only for a record-shaped question
   ("when did I last...", "what did we decide..."), and only when the index is
   built. The prompt asks this index (`memory => 1`) and shows a matched record
   as `read kind=note "title" (when)`, so a record question reads rather than
   searches; the app-action selection still skips records because a record is
   not an app.

A read action on a read question and a write action on a write question get the
same small bonus the semantic scope already uses, so a bare app topic does not
outrank the action the person asked for. The list is cached for a minute per
worker; two calls in one turn (the prompt and the app-action selection) pay one
lookup.

The prompt asks for the twelve verbs, then shows the candidates as a hint, then
the app-action block for the apps the turn may use. It never shows the whole
catalogue.

### Search, read or answer

`search` finds a thing by its name or meaning and returns what it found. It is
not the way to read a record: a question *about* a record — "when did I last
talk to someone", "what did we decide", "when is my next appointment" — is
`read` with a `kind`. The kinds are the six in the table above; the kind is
what the record is, not a word in the question, so an appointment with a clinic
is still an appointment. A named app's own read action (`email/search`,
`market/list`) is preferred over the general search when it plainly serves the
words.

`answer` explains what the house, an app or a project is or can do. `ask` is one
clarifying question when a required value is missing or the person's words name
something the house cannot place, including "which app should I use" when no
candidate or listed app fits. The prompt and the normalizer agree:
`guide_contract_normalize` drops `app` and `do` from a `search` object, so the
replay fixture refuses a `search` expectation that names them rather than
scoring a correct reply as a miss.

## The rollback

`__president/guide_contract = off` puts the typed Guide back on the old prompt
with no code change. The default is on for `guide` and `associate`, and off for
`voice` and the peer rail. A page-agent turn (the Guide attached to a form) keeps
the old prompt and the old action block; the contract is not mixed into it. The Help window and an app's associate are the two
surfaces with the larger model and the person's full attention; the wrist has
its own shorter list.

## Retiring the legacy verbs

Retiring the old surface is gradual: the executor keeps every legacy branch, and
stored actions, programs, bindings, gestures and learned verbs must keep working.
The first layer only **observes** the old top-level shapes the contract replaces.
`lib/JawnOS/Domain/GuideLegacy.pm` classifies a raw model action before
`guide_contract_normalize` runs:

- a contract object carries `verb`, so it is never a legacy shape and is never
  counted;
- a legacy top-level action is a hash with an `action` and no `verb`;
- an approved binding, definition, gesture or learned verb is also a top-level
  `action`, but its name is not in the retired list, so it passes untouched.

The retired list is curated, not "everything that is not a contract verb":

| Legacy actions | Contract verb |
|---|---|
| `say`, `done` | `answer` |
| `ask` | `ask` |
| `find`, `lookup` | `search` |
| `app`, `play_music`, `open_app`, `close_app` | `act` |
| `program` | `plan` |
| `records`, `recall`, `data`, `money`, `agenda`, `brief`, `where_when`, `measure`, `task`, `note`, `person`, `place`, `travel`, `media`, `weather` | `read` |

`create`, `update`, `delete`, `undo`, `promote`, `discard` and `remind` are
listed as well. For the first six the typed shape and the legacy action share a
word, so the entry does not translate — it observes whether the model still
reaches for the untyped name; `remind` is the exception, shaped as `act` with
`do: "remind"` since v0.1.6429. `stop`, `schedule`, `generate`, `remote`,
`request_tool`, `page`, `alias`, `unalias` and `accessibility_action` are
deliberately **not** listed yet: they carry time or page semantics the contract
does not shape.

### Modes

`__president/guide_legacy = allow|warn|refuse` sets one mode for the house. With
no value, the default is surface-specific:

| Surface | Default |
|---|---|
| `guide`, `associate` | `warn` |
| `voice`, `peer`, anything else | `allow` |

- **`warn`** (the default on the typed Guide and its associate) accepts the
  legacy action, increments a machine-local counter and logs one short line. The
  turn proceeds normally, so compatibility is preserved while the remaining
  legacy traffic is visible.
- **`allow`** accepts the action silently.
- **`refuse`** is a QA-only mode: it returns a short `say` and does not execute
  the action. It is never the default and is not a replacement rollback.

The counter is `__president/guide_legacy_counts`, a JSON object keyed by the
legacy action name, on this machine's own device row (never `all`, and not an
explicit sync write). It is bounded to the retired verbs and a ceiling, and a
broken or unreadable store is an empty counter: counting never fails a turn.

`scripts/guide_legacy_audit.pl` prints the retired list and the counter
(read-only, `--json` for machine form).

## Replay

`qa/guide-replay/bench.pl` scores the contract in two ways:

- **fixture** — synthetic questions with an expected verb/app/do. It checks
  normalization and candidate ranking; no model and no database.
- **ledger** — the last `--days` of `guide_turn`, read-only. It compares the
  contract candidates with the lexical baseline on the Guide's own successful
  turns, and counts the turns where a new top candidate would differ on a
  failed or repeated one. `action_args` is never read.

`qa/guide-replay/model_bench.pl` is the model-backed replay. It asks the same
question through the contract prompt and the legacy action prompt, gives both
the same app-action block, and scores the raw shape, the normalized
action/app/do, the terminal answer and latency. It reads the live settings and
database with `--root DIR` (or `--db PATH`) through a read-only handle; the
spend note, vault seed and log writers are stubbed. `--self-test` validates the
fixture and exercises the prompt builders and normalizer with no model call.

On the live ledger at 2026-12-18 (7 days, 60 turns, 30 successful), the
contract had **coverage 25/30** against the lexical baseline's **21/30**;
top-1 app and app hit were **9/15** for both, and the record index supplied a
candidate on 3 of the 3 record-shaped turns.

On the 30-row model replay against the same live model, the contract scored
**shape 30/30, action 30/30, full 29/30** (app 21/21, do 17/18, plan 2/2, mean
857 ms); the legacy prompt scored **action 21/30, full 17/30** in the same run.
The one contract miss was `turn the volume down in the office`, where the model
chose `sound/set_target` instead of `sound/set_volume`. The model is
nondeterministic: the same row passed in an earlier run, and a run may miss a
row that a later run gets.

```sh
perl -Ilib qa/guide-replay/bench.pl --self-test
perl -Ilib qa/guide-replay/bench.pl --fixture
perl -Ilib qa/guide-replay/bench.pl --ledger --db /path/to/jawnos.db --days 7
perl -Ilib qa/guide-replay/model_bench.pl --self-test
perl -Ilib qa/guide-replay/model_bench.pl --limit 2 --contract-only --root ~/jawnos
```

## Tests

- `t/1436-guide-contract.t` — the twelve verbs, normalization (including a plan's
  steps and the six record verbs), candidate ranking/caching, the candidate app
  list, the setting, the typed prompt versus the voice prompt and its
  `guide_confirm`-off variant, and the memory tick's device gate.
- `t/1437-guide-replay.t` — the replay fixture (including a search expectation
  that names no app or do), both harness self-tests, and the fixture guard.
- `t/1438-guide-model-replay.t` — the model-backed replay's fixture, its
  `--self-test` (no model call), the fixture guard against a search with an
  app or do, and the read-only guarantees in `model_bench.pl`.
- `t/1439-guide-legacy.t` — the retired list and its verb mapping, the shape
  guard (contract objects, unlisted verbs and learned verbs are not legacy),
  the mode defaults and overrides, a counter that increments through a local
  setting store and survives a broken one, and the controller's guard ordering.
- `t/91-domain-loader-qa.t` — the new `guide_contract_*`,
  `guide_legacy_*` and `memory_index_enabled` helpers are mapped in the loader.

## A step that fails inside a program

A program runs its steps in order after one confirmation. A step that fails is
named, and a failed read does not stop the steps after it. A failed write still
stops the program where it failed, exactly as before, keeping `failed_step`,
`steps_done` and `results` for existing callers. A failed read that carries a
`bind` stops too, because a later step may consume that value and the rest would
only add cascading errors.

The reason is that a read has no side effects, while a write may invalidate
everything after it. A plan like "play music at 30% volume in fullscreen" is
three steps; if fullscreen is refused, the person still wants the music at 30%.
The one confirmation still covers the whole list, so a partial run is not a
second proposal: it returns `ok` with `partial`, `failed` (the step index and
error for each failure), `steps_done` and `results`. Nothing is staged again.

The person hears the successes first, then one sentence per failure using the
step name the confirmation card showed, for example: "I could not play music:
that control is turned off for this device's voice." The speech never says the
list was done. When every step failed, nothing succeeded, so the run returns
`ok` false with the first error instead of a partial report.
