# Guide replay bench

A read-only replay and scoring harness for the Guide's small contract,
`lib/JawnOS/Domain/GuideContract.pm`. It answers three different questions:

- **The fixture is the new contract.** Does the sixteen-verb contract (six
  core verbs, six record verbs, the house verbs `stop` and `generate`, and the
  teaching verbs `alias` and `unalias`) resolve synthetic questions to the
  right app and action, and does every contract object normalize to the legacy
  action the executor runs?
- **The ledger is the current Guide.** On its own successful `guide_turn`
  rows, does the new candidate resolver find the app the old Guide actually
  used? How does it compare with the old lexical short path?
- **The model is the shape.** `model_bench.pl` asks a live model the same
  question through the contract prompt and the legacy prompt, with the same
  app-action rows, and scores both replies.

Nothing here writes the database, settings, the memory index or the semantic
index. The fixture mode writes one hashed semantic index to
`/tmp/guide-replay-semantic.json`; the ledger mode opens the database with
`mode=ro` and writes nothing at all.

## Usage

From the worktree root:

```sh
perl -Ilib -c qa/guide-replay/bench.pl
perl -Ilib qa/guide-replay/bench.pl --self-test
perl -Ilib qa/guide-replay/bench.pl --fixture
perl -Ilib qa/guide-replay/bench.pl --ledger --db /path/to/jawnos.db
```

Options:

| option | meaning |
| --- | --- |
| `--fixture` | score `fixture.json` through the new contract (the default) |
| `--fixture-file FILE` | use another fixture |
| `--ledger` | replay the last `--days` of `guide_turn`, read-only |
| `--db PATH` | ledger database (default `./database/jawnos.db`) |
| `--days N` | ledger window in days (default 7) |
| `--limit N` | score at most N successful ledger turns (default all) |
| `--memory-index PATH` | memory index the resolver may read |
| `--semantic-index PATH` | semantic index the resolver may read |
| `--embed` | allow the embedder for model-backed indexes (off by default) |
| `--json` | one JSON object instead of the table |
| `--self-test` | no database, no Ollama; validate the fixture and the contract |
| `--root DIR` | checkout to load (default this worktree) |

A worktree usually has no `database/jawnos.db` of its own. Point `--db` at the
live database read-only; never copy a database between machines. The default
memory and semantic index paths are nonexistent `/tmp` paths, so a plain
`--ledger` run measures the lexical and learned sources only. Pass the live
index paths with `--memory-index`/`--semantic-index` to include record and
semantic candidates; they are opened read-only. `--embed` is deliberately off
by default so a replay is deterministic and does not call an embedder. Without
it, a model-backed memory index falls back to its lexical half and a
model-backed semantic index simply reports unavailable.

## The sixteen-verb contract

The typed Guide and its window associate choose from the six core verbs, the
six record verbs, the two house verbs and the two teaching verbs:

```
answer   say the answer in text
ask      ask the person a question
search   find something by words
read     read a record or a table, or call an app's read action
act      run one app action
plan     run an ordered list of steps
create   stage a new appointment
update   stage a change to an existing appointment
delete   stage a delete of one appointment
undo     reverse the last appointment change
promote  save the staged appointment proposal
discard  drop the staged appointment proposal
stop     stop what an app has running, at once and not staged
generate make an image, a sound or a video, not staged
alias    teach a word for a thing, answered in words
unalias  forget a word the person taught
```

The record verbs, the two house verbs and the two teaching verbs are top-level
verbs, not `act` + `do`, because the `do` namespace already belongs to app
actions: `notes/delete` is a real app action, so
`{"verb":"act","do":"delete"}` would shadow it and "delete my note" would
become an appointment delete.

`stop` names the app whose running appointment ends and may carry `when` (a
length from now or a clock time) and `title`; a missing app asks "Which app?".
`generate` carries `kind` (image, audio or video), a self-contained `prompt`
and an optional `app` naming the appointment it belongs to; a missing kind or
prompt asks for that one value. Neither is staged. `alias` carries a word and
the thing it names; `unalias` carries the word to forget. The word keeps the
person's own spelling, the target is resolved like any other name, and a
missing word or target asks one short question rather than guessing. Neither
is staged.

A contract object carries `verb`. `subs::guide_contract_normalize` turns it
into the legacy action the executor already runs (`say`, `ask`, `find`,
`recall`, `data`, `app`, `program`, `stop`, `generate`, `alias`, `unalias`, and
the record verbs
`create`, `update`, `delete`, `undo`, `promote`, `discard`). A legacy object
with `action` passes through untouched, so the contract is a new front door
rather than a rewrite.

The candidate resolver, `subs::guide_contract_candidates`, returns a short
ranked list of `{ kind, app, do, score, why }` rows. Kinds are `lexical`,
`action`, `help`, `learned` and `record`. The list is a hint, not an
allow-list.

## What `--fixture` measures

`fixture.json` holds 33 synthetic questions under the documented 34-row
ceiling; the fixture used to hold 30, and the `stop` and `generate` rows took it
to 32. The `alias` row and room for its `unalias` sibling take the ceiling to
34. Each row is:

```json
{
  "q": "add milk to the shopping list",
  "group": "direct",
  "expect": { "verb": "act", "app": "market", "do": "add_item" },
  "why": "market add_item writes the list"
}
```

Groups cover direct commands, read commands, paraphrases, analytical
questions, record/memory questions, a two-step plan, a three-step Music plan,
one `ask`, one `answer`, and the three `house` rows for `stop`, `generate` and
`alias`. A plan row also carries `steps`, each step a nested `expect`. The four
appointment rows cover `create`, `update`, `delete` and `undo`. `promote` and
`discard` cannot be replayed without a staged proposal, so they are covered by
the unit tests and `--self-test` instead. `unalias` also needs a taught word to
exist, so it is covered there and not in the fixture.

The fixture mode:

1. loads the shipped contract and help catalogue without an application
   instance;
2. builds an offline **hashed** semantic index in `/tmp` from
   `subs::semantic_documents` (no embedder, no database);
3. runs `subs::guide_contract_candidates($q, { memory => 0 })` on every row
   and scores coverage, top-1 app, any-rank app, top-1 do and any-rank do;
4. runs `subs::guide_contract_normalize` on the contract object implied by
   `expect` and asserts the legacy `action`, `app` and `do` (plus `kind`,
   `table`, `query`, `text` or plan steps where they apply);
5. reports the top candidate kind and the misses.

A `search` expectation names no `app` or `do`: the normalizer's search branch
carries neither, so an app's own read action is `read` with that app and do.
Both harnesses refuse the contradictory shape rather than score a correct reply
as a miss.

`memory => 0` is deliberate: the fixture is offline, so record candidates are
not requested and the record metric is expected to stay at zero. Record hits
are measured in ledger mode instead.

## What `--ledger` measures

The ledger mode reads `guide_turn` from the named database for the last
`--days` (default 7) through a read-only SQLite handle. It selects question,
action, `action_ok`, `action_app`, outcome, verdict, conversation and rescue.
It never selects or prints `action_args`.

A successful turn is one with `action_ok` in (`ok`, `1`), or `outcome` in
(`verified`, `confirmed`), or `verdict = 1`. (`1` is the value the live ledger
stores next to `ok`, so both are accepted.)

For each successful turn with a question, it runs the candidate resolver with
`memory => 1` and measures, for the resolver and for the old lexical baseline
`subs::voice_funnel_scope($q)` on the same rows:

- **coverage** — turns with at least one candidate/app;
- **top-1 app match** — the first candidate app equals the recorded
  `action_app`;
- **app hit** — any candidate app equals `action_app`;
- **record hits** — candidates of kind `record`;
- **rescue check** — on turns that were failed or repeated (the same
  conversation/question appears more than once, an earlier attempt failed, or
  the row carries a `rescue` value), whether the top candidate app differs
  from the recorded `action_app`. That is a potential rescue.

The table prints both columns so the new resolver and the old short path can
be compared at a glance. `--json` carries the same numbers plus up to ten
potential-rescue examples.

## `--self-test`

`--self-test` needs no database and no Ollama. It:

- validates the fixture (20–34 rows, unique questions, a verb from the
  contract, the required groups, a plan with at least two steps, an alias with
  its word and target and an unalias with its word);
- runs every normalization check;
- checks the verb list, the legacy pass-through, `do` lower-casing,
  `guide_contract_enabled` and `guide_contract_candidate_apps`;
- exercises the candidate ranking with deterministic local stubs for
  `subs::voice_funnel_scope`, `subs::semantic_query` and
  `subs::guide_turn_action_fast`.

It prints `self-test ok` and exits 0, or prints the failure and exits non-zero.

## Model-backed replay

`model_bench.pl` asks the live model the same question through both prompts and
scores the replies. It is the follow-up the fixture and ledger runs point at:
the fixture proves the contract can normalize and resolve, the ledger proves
the resolver finds the app the old Guide used, and this bench asks whether the
**shape** of the prompt changes what the model chooses.

For each row it builds:

- **contract** — `help::guide_contract_prompt($surface, $expect_app, 'principal',
  $q, $with_bindings)`, then `help::guide_contract_action_lines` for the expected
  app and a plan's step apps;
- **old** — `help::actions_prompt(undef, 0, $q, $with_bindings, $surface,
  $expect_app, 'principal', '', 0)`, then `help::app_action_lines` for the same
  apps.

`--surface voice` builds the spoken pairs with the voice suffix both prompts
carry in `voice_brain`, starts from `voice_assistant` when set (with the role
primary as its fallback), otherwise the role primary with the role fallback, and
is the replay that put the voice on the contract (31/33 full against 19/33 legacy before the voice-only legacy block,
29/33 against 17/33 after it; the model is nondeterministic).

Both prompts carry the same app-action rows, so the difference measured is the
contract shape against the legacy action list, not missing context. The reply
is parsed with `subs::json_from_model` and normalized with
`subs::guide_contract_normalize`, exactly as `lib/JawnOS/Controller/manager_help.pm`
does. The bench scores:

- the raw shape (`verb` for the contract, `action` for the legacy prompt);
- the normalized action, app and do (a plan by step count and each step's
  app/do);
- the terminal answer (`say`/`ask`/`done`);
- latency and the model used.

```sh
perl -Ilib qa/guide-replay/model_bench.pl --limit 2 --contract-only \
  --root /home/jawn/jawnos
perl -Ilib qa/guide-replay/model_bench.pl --json --limit 4
perl -Ilib qa/guide-replay/model_bench.pl --self-test
```

Options:

| option | meaning |
| --- | --- |
| `--limit N` | score at most N rows (default 8; keeps the model bill small) |
| `--all` | score every row |
| `--contract-only` | run only the contract prompt |
| `--old-only` | run only the legacy prompt |
| `--model NAME` | use this model instead of `mail/help_assistant` |
| `--surface SURFACE` | compare as `guide` (default) or `voice`; voice uses the spoken prompt tail and the voice model selection |
| `--fixture FILE` | use another fixture |
| `--root DIR` | checkout holding the live settings and database (the default is this worktree, which has no live database) |
| `--db PATH` | database to read (default `ROOT/database/jawnos.db`) |
| `--json` | one JSON object instead of the table |
| `--report [FILE]` | write the JSON report to `FILE` (default `/tmp/guide-model-replay-<time>-<pid>.json`) |
| `--self-test` | validate the fixture and exercise the prompt builders and normalizer with local stubs; no database, no model |

Use `--root /home/jawn/jawnos` for the live rows. The default root is the
worktree, which deliberately has no `database/jawnos.db`; a live run against it
would have no model or settings to read. The live root is opened with
`mode=ro` and `PRAGMA query_only=ON`, the spend note, vault seed and log writers
are stubbed, and a missed write path still lands on the read-only handle. The
only file the bench may create is the optional `--report` JSON (or the same
JSON on stdout with `--json`). It never writes the database, a setting or an
index.

The live model's three-step plan for `Play music at 30% volume in fullscreen`
is the realistic example behind the fixture row, not a hardcoded model answer:

```json
{"verb":"plan","steps":[
  {"verb":"act","app":"music","do":"transport","params":{"action":"play"}},
  {"verb":"act","app":"music","do":"transport","params":{"action":"volume","value":0.3}},
  {"verb":"act","app":"music","do":"fullscreen","params":{"value":1}}
]}
```

The fixture row for that sentence (`group: "plan"`) records the same three acts
as the expected plan. The bench scores whatever the model returns against that
expectation; it never replays the sample as a canned answer. `--self-test` only
feeds the sample through the normalizer to prove the shape and makes no model
call.

## Read-only guarantees

- The ledger database is opened with `dbi:SQLite:uri=file:...?mode=ro`, with
  a `ReadOnly => 1` connection and `PRAGMA query_only=ON` as the fallback.
- Resolver database reads go through a read-only wrapper over that same
  handle; the shipped `database_grabber` is stubbed so a missed branch cannot
  bootstrap or write a database.
- Settings reads are stubbed to their defaults, and the machine-identity writer
  is inert, so a visibility read cannot create `database/.jawnos_signatorial_id`.
- The memory index is opened with `ReadOnly => 1`.
- The deterministic bench may create only the `/tmp/guide-replay-*.json`
  hashed index (and its transient `*.tmp.<pid>` while renaming).
- `model_bench.pl` writes only its optional `--report` JSON. It opens the live
  database with `mode=ro` and `PRAGMA query_only=ON`, stubs the spend note,
  vault seed, settings and log writers, and its `--self-test` opens no database
  at all.
