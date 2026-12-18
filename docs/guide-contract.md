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

## The six verbs

`lib/JawnOS/Domain/GuideContract.pm` defines one small surface:

| Verb | Shape | Runs |
|---|---|---|
| `answer` | `{"verb":"answer","text":"..."}` | `say`; the value first, then stop |
| `ask` | `{"verb":"ask","text":"..."}` | one clarifying question |
| `search` | `{"verb":"search","query":"..."}` | `find`, including the record-memory fallback |
| `read` | `{"verb":"read","app":"budget","do":"account_balance"}` | a known app read action |
| `read` | `{"verb":"read","kind":"note","text":"..."}` | `records` over one record kind |
| `read` | `{"verb":"read","table":"appointments","metric":"count",...}` | the typed data read |
| `act` | `{"verb":"act","app":"market","do":"add_item","params":{...}}` | the app bridge; a write is staged |
| `plan` | `{"verb":"plan","steps":[ ... ]}` | `program`, with each step normalized |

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
   built.

A read action on a read question and a write action on a write question get the
same small bonus the semantic scope already uses, so a bare app topic does not
outrank the action the person asked for. The list is cached for a minute per
worker; two calls in one turn (the prompt and the app-action selection) pay one
lookup.

The prompt asks for the six verbs, then shows the candidates as a hint, then
the app-action block for the apps the turn may use. It never shows the whole
catalogue.

## The rollback

`__president/guide_contract = off` puts the typed Guide back on the old prompt
with no code change. The default is on for `guide` and `associate`, and off for
`voice` and the peer rail. A page-agent turn (the Guide attached to a form) keeps
the old prompt and the old action block; the contract is not mixed into it. The Help window and an app's associate are the two
surfaces with the larger model and the person's full attention; the wrist has
its own shorter list.

## Replay

`qa/guide-replay/bench.pl` scores the contract in two ways:

- **fixture** — synthetic questions with an expected verb/app/do. It checks
  normalization and candidate ranking; no model and no database.
- **ledger** — the last `--days` of `guide_turn`, read-only. It compares the
  contract candidates with the lexical baseline on the Guide's own successful
  turns, and counts the turns where a new top candidate would differ on a
  failed or repeated one. `action_args` is never read.

On the live ledger at 2026-12-18 (7 days, 60 turns, 30 successful), the
contract had **coverage 25/30** against the lexical baseline's **21/30**;
top-1 app and app hit were **9/15** for both, and the record index supplied a
candidate on 3 of the 3 record-shaped turns. The measured win so far is
coverage, not a higher top-1 app; the next step is a model-backed replay, not
another prompt rewrite.

```sh
perl -Ilib qa/guide-replay/bench.pl --self-test
perl -Ilib qa/guide-replay/bench.pl --fixture
perl -Ilib qa/guide-replay/bench.pl --ledger --db /path/to/jawnos.db --days 7
```

## Tests

- `t/1436-guide-contract.t` — the six verbs, normalization (including a plan's
  steps), candidate ranking/caching, the candidate app list, the setting,
  the typed prompt versus the voice prompt, and the memory tick's device gate.
- `t/1437-guide-replay.t` — the replay fixture and both harness self-tests.
- `t/91-domain-loader-qa.t` — the new `guide_contract_*` and
  `memory_index_enabled` helpers are mapped in the loader.
