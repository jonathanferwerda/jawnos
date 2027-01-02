# Agent tools: the holding table, the guards, and the volume test

Status: **build contract, v1**. This file is the shared interface for the
`agent/agent-tools` worktree. Keep it current when the code lands.

## Implemented

Landed in the shared `agent/agent-tools` worktree on 2026-12-03, with the
scoped picker green over 285 tests.

| Piece | File | State |
|---|---|---|
| Table + migration | `database/schema.sql`, `Migrations.pm` | present; factory seed rebuilt with `scripts/factory_seed.pl` |
| Domain API | `lib/JawnOS/Domain/AgentTools.pm`, `Domain/Loader.pm` | present |
| Routes | `lib/JawnOS/Routes/manager_agent_tools.pm`, `Routes.pm` | present; `/manager/agent_tools` is core (`Domain/Access.pm`) |
| Controller | `lib/JawnOS/Controller/manager_agent_tools.pm` | present |
| QA panel | `templates/configure/agent_tools.html.ep`, `qa_panel.html.ep`, `public/js/manager/configure/15_agent_tools.js` | present |
| Guide `request_tool` | `perl/gb/03_engines_and_tools.pl`, `Manager/Part29.pm`, `perl/help.pl`, `Controller/manager_help.pm` | present |
| Tests | `t/604` to `t/608`, `t/631` | present |
| Definition kind | `AgentTools.pm`, `Part29.pm`, the panel | present: classification, storage, validation, approve/merge; execution is the named follow-up |
| Gesture kind | `AgentTools.pm`, `page_agent.js`, the panel | present: validation, approve/merge into `__president/agent_gestures`, the browser executor and the `pageAgentRun` voice bridge |
| Plan kind | `AgentTools.pm`, `DataPlanRegistry.pm`, the panel | present: validated create, approve/merge into `__president/data_plan_rules`, disable, and the active list |
| Help paragraph | `perl/help/topics_configure.pl` | present; the same file's rename-merge paragraph names the Select non-defaults button |

Validated: `t/604`-`t/608`, `t/58`, `t/91`, `t/11`, `t/96`, `t/99`, `t/235`
and `t/309`; the scoped picker selected 285 tests.

The first row is the volume binding: `volume_down`, the words "turn the volume
down", bound to the `sound` / `set_target` action. It is created, approved and
merged in `t/610-agent-tools-volume-binding.t`; the action, its routes and its
tests are `t/609-sound-volume-targets.t`. The live house records its own row
when the Guide asks on a device running this code.

## The five kinds

| Kind | Stored as | Runs when | Scope |
|---|---|---|---|
| `binding` | closed JSON: one allowed primitive, or `app` + `do`, with declared args | a person approves, or a Guide no-code binding activates automatically; synced | house, or one device |
| `definition` | the jawncode source plus its canonical compiled bundle and hash | a person approves and merges, or a Guide-requested compiled definition activates automatically; synced as data, not run yet | house |
| `gesture` | closed JSON: one page action (`press`, `click`, `key`, `fill`, `type`, `select`, `focus`, `hover`, `scroll`), or an ordered `steps` list of 1..20 of them, with target, key/mods, scope, value, optional `slots` and expected state | a person approves, then merges; synced | house; runs on the screen it names, and a scoped turn lists only that app's gestures |
| `plan` | closed JSON: a phrase `pattern`, a typed `data` plan or read-only `action`, a `format` and 1..5 examples | a person approves, then merges; synced | house; the planner reads it as the live rule list |
| `patch` | whole files + a test, like `staged_fixes.files` | a person merges on a repo machine | trunk, then every device pulls |

A binding, a definition, a gesture and a plan are data the executor or planner
interprets (a definition only once the executor follow-up below lands). A
gesture is the Guide remembering one control it operated, or a task the person
showed it once, not new code: it runs in the browser and over the voice bridge.
A plan is the Guide's phrase-to-plan rule: a new phrasing over known tables,
columns and read-only actions, not a new primitive. A patch is inert text until
merged.
**Never `eval` or `do` a file, string or setting from this table.**

## Table `agent_tools` (synced; not in `$gb::forbidden`)

Add to `database/schema.sql` and to the `Migrations.pm` SQL list:

```
uuid VARCHAR(255) unique,
created_at VARCHAR(25), updated_at VARCHAR(25),
server_time VARCHAR(255), ost VARCHAR(25),
name VARCHAR(100) unique,
words VARCHAR(500), desc LONGTEXT,
kind VARCHAR(25), status VARCHAR(25),
scope VARCHAR(25), device VARCHAR(255),
app VARCHAR(100),
spec LONGTEXT,           -- binding: canonical JSON; definition: { source, compiled }
files LONGTEXT,          -- patch: { relative path => whole file content }
test_path VARCHAR(500),  -- patch: the test file inside files
test_status VARCHAR(25), test_log LONGTEXT,
base_version VARCHAR(25), base_commit VARCHAR(255), spec_hash VARCHAR(255),
requested_by VARCHAR(25), requested_turn VARCHAR(255), model VARCHAR(255),
reviewed_by VARCHAR(25), reviewed_at VARCHAR(25),
merged_at VARCHAR(25), merged_device VARCHAR(255), merged_version VARCHAR(25),
note LONGTEXT
```

Indexes: `(status, created_at)`, `(kind, status)`, `(name)`.

## Status machine (actor is checked, never trusted from a route param)

```
proposed     -> building      coding
proposed     -> approved      person (binding, definition, gesture or plan)
proposed     -> rejected      person
building     -> built         coding
building     -> quarantined   coding
built        -> tested        coding
built        -> quarantined   coding
tested       -> approved      person
tested       -> rejected      person
approved     -> merged        person
approved     -> rejected      person
quarantined  -> building      coding
merged       -> terminal
rejected     -> terminal
```

- **Guide**: may only create a `proposed` row. It cannot move any row.
- **Coding**: may move `proposed -> building -> built -> tested/quarantined` and
  retry a quarantine. It may never approve, reject or merge.
- **Person** (a `/manager` route with the screen's session): may reject a
  proposal, approve a tested row (or a proposed binding/definition/gesture/plan),
  merge an approved row, disable a merged binding, definition, gesture or plan. The
  panel is the only caller of these routes.
- A merged row is immutable (except a person's disable flag for bindings,
  definitions, gestures and plans).
- A binding, definition, gesture or plan has no build or test step. A person
  approves it from `proposed`, then merges it; a Guide-requested binding or
  compiled definition is activated directly with `agent_tool_merge`'s
  `auto => 1` (only for `requested_by => 'guide'` and `proposed`). A patch must
  reach `approved` through built and tested first.

## Domain API (`lib/JawnOS/Domain/AgentTools.pm`, package `subs`)

Every name must be added to `%DOMAIN_MODULE` in `lib/JawnOS/Domain/Loader.pm`
(`t/91` checks both directions).

- `agent_tool_kinds()` -> `binding definition gesture patch plan`
- `agent_tool_statuses()` -> the list above
- `agent_tool_binding_validate($spec)` -> `{ ok, error, spec, hash }`
- `agent_tool_gesture_validate($spec)` -> `{ ok, error, spec, hash }`
- `agent_tool_definition_validate($source, %opts)` -> `{ ok, error, errors, name, source, compiled, hash, effect, app }`
- `agent_tool_definition_source($req)` -> a candidate jawncode source, or `''`
- `agent_tool_path_ok($rel)` -> boolean; the repo-relative path a patch may write
- `agent_tool_create($req)` -> `{ ok, error, uuid }`
- `agent_tool_gesture_train($req)` -> `{ ok, error, uuid }`; files a proposed step gesture from a recorded training run
- `agent_tool_transition($uuid, $to, $actor, $extra)` -> `{ ok, error }`
- `agent_tool_get($uuid)` -> row hashref (spec/files decoded)
- `agent_tool_list($opts)` -> arrayref of rows (bounded, newest first)
- `agent_tool_active_bindings()` -> arrayref of merged/approved binding specs
- `agent_tool_active_definitions()` -> arrayref of merged/approved definition bundles (`{ name, source, compiled, spec_hash, words, desc }`)
- `jawncode_index_snapshot()` -> `{ version, rows, by_name, by_term }`; compact definition rows from the local index (with a table/manifest fallback), no source or compiled bundle
- `jawncode_index_search($terms, $opts)` -> arrayref of compact rows, best first; `$opts` is `{ surface, app, limit }`. The optional FTS5 mirror narrows the candidates; the in-memory term map is the fallback.
- `jawncode_index_fts_available()` -> whether the machine-local FTS5 mirror is present and usable (a test hook forces it)
- `jawncode_index_get($name)` -> the full definition (`source`, `compiled`, `slots`, ...) or `undef`
- `jawncode_index_refresh(%opts)` -> `{ ok, schema_version, scanned, changed, removed, count, watermark, ms }`; incremental, or `full => 1`
- `jawncode_index_status(%opts)` -> `{ ok, schema_version, manifest_rows, table_rows, indexed_rows, fts_present, fts_rows, fts_in_sync, stale, watermark, table_watermark, built_at, build_ms }`
- `agent_tool_active_gestures()` -> arrayref of merged/approved gesture specs
- `agent_tool_active_plans()` -> arrayref of active plan rules (the live list)
- `agent_tool_build($uuid)` -> `{ ok, error, status }`; coding actor only
- `agent_tool_merge($uuid, $opts)` -> `{ ok, error, version, commit, push, device }`
- `agent_tool_disable($uuid)` -> `{ ok, error }`; person actor only (binding, definition, gesture or plan)
- `agent_tool_hash($data)` -> lowercase hex SHA-256 of canonical JSON

`agent_tool_create` requires `requested_by` in `guide|person`. A binding is
validated before it is stored. A gesture's action is validated before it is
stored. A definition's source is compiled and validated before it is stored. A
plan is validated by `data_plan_rule_validate` before it is stored, and its
canonical JSON and hash are kept. A patch may be proposed with no files yet — the
Coding agent fills them at build — or arrive pre-built with 1..10 whole files
and a `test_path` inside them; each path passes `agent_tool_path_ok`; each file
is <= 200 KB and the total <= 500 KB. A build requires a test file and a passing
verify; a merge refuses a patch without both.

### Binding vocabulary

`spec = { name, words, desc, primitive, params, args, speech }`

- `primitive` in `say open_app find play_music app`. Refused:
  `run_command`, `set_setting`, `stage`, `toggle`, and anything else.
- `app` requires `params.app` and `params.do`, and
  `help::app_action_find($app, $do)` must return a row. `args` keys must be a
  subset of that action's declared `params`. `unlock` is never allowed.
- `say` needs `params.text`; `open_app` needs `params.app`; `find` needs
  `params.query` or `args.query`; `play_music` needs `params.query` or
  `args.query`.
- `name` is `^[a-z][a-z0-9_]{1,40}$` and unique.
- `words` <= 200, `desc`/`speech` <= 300, each param value one printable line
  <= 500. No control characters.
- The hash is canonical JSON: sorted keys, no whitespace.

### Definition

`spec = { source, compiled, fingerprint? }`

- `source` is the jawncode text exactly as proposed; `compiled` is the bundle
  `capability_lang_hash` pins: `{ kind => 'capability', capability => {...} }`
  for one `define-capability`, or `{ kind => 'program', program => {...},
  capabilities => [...] }` when a program carries its supporting capabilities.
  `spec_hash` is `capability_lang_hash(compiled)`.
- The source is compiled with `capability_lang_compile`, using `action_kind =>
  help::app_action_find` and a `tool_kind` callback over the live Guide verbs
  (`@gb::guide_tools`, `help::learned_verbs`, and active bindings). A `read`
  tool infers a read; anything else is a write.
- A source may instantiate a house macro from `perl/gb/macros.jawncode`
  (`capability_lang_macro_source`) without declaring it; the macro expands to
  closed terms before the single-record check, and a source that redefines a
  library macro is refused as `duplicate_macro`. Declaring a new `defmacro` is
  new-macro authoring: it is refused as `macro_authoring_requires_fingerprint`
  unless the fingerprint path is chosen, so a Guide request for a new macro takes
  the patch path. An approved macro-authored record carries `macro_authoring => 1`
  and the executor recompiles with that flag, so its approved hash stays stable.
- A person writes a new macro on the same path from the panel's **Write a macro**
  box: `POST /manager/agent_tools/request` with `kind=definition` and `source`.
  The controller passes `fingerprint => 1` to `agent_tool_create` only when the
  screen is unlocked - `private_reachable_now()` and `private_revealed($device)`
  for the request's device, the same check definition execution makes - never a
  flag the request sets. A locked screen refuses a `defmacro` source as
  `macro_authoring_requires_fingerprint` and files no row; an ordinary definition
  with no `defmacro` is still accepted while locked.
- Refused: an `app` term whose `app`/`do` is not a declared action; a `tool`
  term that is not a live Guide verb; a primitive outside a declared surface; a
  source without the `guide` surface; more than one top-level record; and
  `compute`/`run-command` unless `fingerprint => 1` is explicitly passed (the
  existing fingerprint unlock path).
- Nothing is ever `eval`'d: the compiled bundle is JSON data.

### Gesture

`spec = { name, app, action|steps, words, desc, speech?, surfaces, risk, slots? }`

- Exactly one of `action` or `steps` is present. `action` is one page action:
  `do` is `press`, `click`, `key`, `fill`, `type`, `select`, `focus`, `hover` or
  `scroll`. `target` names the control (a selector or the words on it); `key` and
  `mods` belong to `key`; `scope` narrows where the page agent looks; `value`
  belongs to `fill`, `type` and `select`; `expect` is the state the page agent
  checks after it runs.
- `steps` is the multi-step form: an ordered list of 1..20 page actions, each
  with the same shape and closed vocabulary as `action`. The page agent replays
  them in order and checks each step's `expect` before moving on. A step gesture
  is how a task the Guide cannot do is recorded: see **Training (Watch me)**.
- `slots` is optional: at most eight named values the gesture takes, each
  `{ type => 'string' }` or `{ type => 'number' }`. A page action's `value` may
  be `{ slot => 'percent' }` in place of a literal, so one learned seek control
  takes a percentage. The Guide lists the slot names in its prompt, and a call
  that omits a required slot is refused.
- On a turn scoped to an app (the window in front), the Guide lists only the
  gestures whose `app` is that app; a gesture for Music is not offered on a
  Budget turn.
- `surfaces` is a non-empty subset of `guide`, `associate`, `voice`, `peer` and
  `script`; an omitted list defaults to `guide`, `associate` and `voice`. The
  Guide lists a gesture only on those surfaces.
- `risk` is `low` or `high`; a high-risk action, or a destructive target, is
  held for a person's confirmation in the browser.
- `name`, `words`, `desc` and `speech` are validated and hashed like a binding.
- The action vocabulary is closed: an unknown `do`, or a field that does not
  belong to that `do`, is refused in `action` and in every `steps` entry.
- A thumbs-up on a Guide turn whose action was a page `press`, `click`, `key`,
  `select`, `focus`, `hover` or `scroll` proposes that same control as a gesture
  (through `agent_tool_gesture_propose`); a `fill` or `type` action is excluded.

### Plan

`spec = { name, words, pattern, kind, data|action, format, examples, priority?, confidence?, read_only, review_after?, source?, requested_turn?, notes? }`

A plan is the phrase -> typed read the Guide's data questions use. It is
validated by `DataPlanRegistry::data_plan_rule_validate` (the same seam the
planner uses), which returns the clean canonical spec, its hash and its JSON.
`agent_tool_create` stores that JSON in `spec`, the hash in `spec_hash`, and the
rule's `words` joined with spaces in the row's `words` column.

- `pattern` is closed: `all`, `any` and `none` are normalized literal phrases
  (no regex), and `slots` declares up to 16 named values with `type`, `required`
  and `from` (`quoted`, `app`, `vendor`, `period` or `after:<words>`).
- `kind` is `data` or `action`. A `data` plan names a `table`, `metric`
  (`count rows sum avg min max duration`), filters, range, group, order and
  limit, checked against `DataCatalog` and built (never run) by
  `DataQuery::data_query_sql`. An `action` plan is read-only `money` (`mode`,
  `period`, optional `vendor`); no other primitive is allowed in v1.
- `format` is `count`, `duration`, `date`, `time_of_day`, `money_speech` or
  `rows`. `examples` is 1..5 `{ question, expect }` pairs and is the review
  evidence.
- `read_only` must be true. An unknown table, column, metric, period, action,
  slot reference, primitive or key is refused by name.
- Merge appends `{ %spec, spec_hash }` to the synced
  `__president/data_plan_rules` setting (`device => 'all'`) and marks the row
  merged. `DataPlanRegistry::data_plan_rules_active` is the live list (with a
  merged-row fallback) and skips a disabled, expired or drifted rule.
- Disable removes the name from `data_plan_rules` and keeps the row with a
  `disabled <time>` note. V1 cannot write, run a command, use raw SQL, add a new
  primitive or table, or bypass the privacy gates.
- `format` is review metadata in v1: the live path returns the typed plan or the
  money action and the existing executor (`action_36856`) formats the answer.
  `DataPlanRegistry::data_plan_format` is the tested helper a future formatter
  uses; `examples.expect` is the review evidence the audit checks, not a live
  assertion.
- Two rules that tie on specificity, priority and confidence are a conflict: the
  matcher returns `{ conflict => [...] }`, the planner returns `undef` (the
  built-in or model answers), and `scripts/data_plan_audit.pl` reports it. The
  review row shows the rule's words, pattern and example questions.
- A plan runs through the same `action_36856` executor as a model or built-in
  plan. That executor passes `visible_app => \&Manager::help_app_visible`, so a
  private app, an enemy's app in a lockdown, or a private app outside a
  revealed place never reaches the answer (the same gate the recall/records
  reads use). `app_allow` remains available to a caller that has an explicit
  allowlist. The executor also resolves a model's symbolic bounds (`now`,
  `this year`, `since last christmas`, `{ period => ... }`) with
  `DataPlanRegistry::data_plan_resolve_bounds` before the typed engine sees
  them, so a correct plan is not refused as "not an epoch time or date".
- A rule-driven turn records `rule:<name>` in its `guide_turn.model`; the path
  stays `data`/`fast`. `scripts/data_plan_audit.pl` counts those rows as hits
  and a question whose words reach a rule but whose turn did not run it as a
  miss, so the ledger is the telemetry without a second write per turn.
- A rule's `review_after` is a TTL. `DataPlanRegistry::data_plan_rules_review`
  returns the active and expired rules due within 14 days; the Agent Tools card
  shows them as "Plan rules to review" and the audit reports `review_soon` and
  `expired`. There is no automatic extension: a person extends the date or
  disables the rule.
- A thumbs-down on a model-path turn is correction evidence:
  `DataPlanRegistry::data_plan_propose_from_turn` asks the deterministic planner
  for the plan and, when it can read the question, files a `proposed` rule whose
  pattern is the exact phrase, with a 30-day review date. The Guide files it; a
  person still approves and merges. A deterministic-path turn, an existing rule
  or a question the planner cannot read files nothing.

### Training (Watch me)

When the Guide cannot do a task but the person can show it once, they press
**Watch me** in the Guide associate (its configuration menu, above **Staged**) or
in the Help window. A yellow border appears
around the screen and a bar says "Watching — do the task, then press Done." The
page agent records the presses, keys and field changes as the person works. It
never records a password or a secret field. The gesture's `app` is the window the
person actually worked in, not the one in front when they pressed Watch me, so a
task shown in an app opened afterwards is scoped to that window. A built-in app
(one in the start menu's app list) keeps its own name; an appointment window is
scoped by its part of speech (the `pos` in its settings): `appointment_service`
covers every service appointment, while a product or idea appointment is a
different scope, and a window with no pos is the bare `appointment`, which
matches any appointment window. Done posts the
recorded steps to
`POST /manager/help/train`, which calls `agent_tool_gesture_train`: the steps
must be 1..20 valid page actions, are named from the task words, and become a
**proposed** gesture carrying the usual `app`, `surfaces` and `risk` (and,
optionally, `slots`). A **Test** button then replays the recorded steps on the
same window, so the person sees the Guide do what it learned.
Nothing runs and nothing changes on the page until a person approves it, then
merges it in Configure → Plat → QA, exactly like any other gesture.

### Patch guard

`agent_tool_path_ok` first asks `subs::error_watch_path`; on top of that it
refuses the guard and approval surface:

- `lib/JawnOS/Domain/AgentTools.pm`
- `lib/JawnOS/Controller/manager_agent_tools.pm`
- `lib/JawnOS/Routes/manager_agent_tools.pm`
- `perl/gb/01_state_and_defaults.pl`
- `scripts/verify_change.pl`, `scripts/tests_for.pl`, `scripts/run_tests.pl`,
  `scripts/land_enqueue.pl`, `scripts/agent_land.pl`
- `.git`, `.secrets`, `.president`, `database/`, `config.json`, `releases/`,
  `voices/` (also covered by `error_watch_path`, repeated here for clarity)

Do not protect `perl/gb/13_voice_actions_media.pl` or `perl/gb/03_engines_and_tools.pl`:
the volume test must be allowed to declare its action there.

### Merge

- **Binding**: append the canonical spec to the synced
  `__president/agent_bindings` setting (`device => 'all'`), set
  `status=merged`, `merged_at`, `merged_device`, `merged_version`; no restart.
  `agent_tool_active_bindings` reads that setting and, when a machine's settings pull has not carried it yet, the merged `agent_tools` rows (a disabled row is excluded); the guide prompt lists them.
- **Definition**: write a schema-2 version marker to the synced
  `__president/agent_definitions` setting (`device => 'all'`),
  `{ version, updated, schema => 2 }`, with no rows, no source and no compiled
  bundle; set `status=merged`, `merged_at`, `merged_device`, `merged_version`;
  no restart. The full `spec` stays on the `agent_tools` row, which is the
  durable source of truth; each machine derives its compact local
  `jawncode_index` from those rows. An old array-of-bundles setting and the
  Stage 1 `{rows}` list are still read. It is deliberately not `agent_bindings`,
  so the executor never treats a definition as a closed binding.
  `agent_tool_active_definitions` reads the merged rows (one query) and folds in
  a legacy setting row the table does not have; a disabled row is excluded.
  Merge recompiles the source and refuses on `spec_drift`. The local Guide's
  prompt and the voice list active definitions by name with their description
  and declared slots, only on the surfaces the definition declares, and
  `guide_verb_execute` runs one through `_guide_program_execute` (see below). The
  marker, the local index and the read API are described in
  `docs/jawncode-index.md`.
- **Gesture**: append the canonical spec to the synced
  `__president/agent_gestures` setting (`device => 'all'`), set `status=merged`,
  `merged_at`, `merged_device`, `merged_version`; no restart.
  `agent_tool_active_gestures` reads that setting and, when a machine's pull has
  not carried it yet, the merged `agent_tools` rows (a disabled row is excluded).
  Every surface lists its gestures by name in the Guide prompt; the browser and
  the voice bridge run one only on a screen it names.
- **Plan**: append `{ %spec, spec_hash }` to the synced
  `__president/data_plan_rules` setting (`device => 'all'`), set `status=merged`,
  `merged_at`, `merged_device`, `merged_version`; no restart. Merge recomputes
  `data_plan_rule_hash` from the stored spec and refuses on `spec_drift`.
  `agent_tool_active_plans` reads the setting (and merged rows whose pull has not
  arrived); a disabled, expired or drifted rule is skipped.
- **Patch**: on the machine the person names. `POST /manager/agent_tools/build`
  and `/merge` relay to that peer's `/manager/agent_tools/relay` over the signed
  rail when it is not this machine. The peer proves the caller (`peer_verify`
  plus `peer_allows trusted`), proves the name is its own, and only then runs the
  Coding agent or the verified apply against its own repo. A relay that fails
  puts the row in quarantine (build) or leaves it approved (merge), so a person
  can retry. Locally, insert a `staged_fixes` row
  (`source=agent_tool`, `signature="tool:$uuid"`, `files`, `summary`) and call
  `subs::staged_fix_apply($staged_uuid)`. That existing path runs
  `scripts/verify_change.pl`, restores every file on failure, bumps, commits
  only what it wrote, and pushes. Mark the tool merged only when it returns ok.
- Refuse if `spec_hash` or `base_commit` no longer matches what was reviewed.

### Error-watch database repair offer

The error watch (`error_watch_tick` in `lib/JawnOS/Domain/Records2.pm`, scheduled from
`perl/jobs.pl`) tails the house logs and records `staged_fixes` for the Coding agent.
Alongside that propose/apply loop, a sqlite corruption report latches a one-click
doctor offer. `doctor_corruption_match` classifies a caught line as malformed,
not-a-database or corrupt (lock contention such as `database is locked` is busy
state, not damage), and `doctor_corruption_offer` dedupes and snoozes the incident in
the `__president/doctor_corrupt_latch` setting. On a new incident it pushes the
existing doctor Repair panel over the `yellow`/`uuid` websocket channel and records a
persistent notification; every offer side effect is fail-open so the watch tick never
dies. Repair reuses `POST /manager/configure/database_doctor_confirm` and its live
progress, and the dialog close dismisses the offer. The latch suppresses repeated
reports of one incident, and once the database is repaired the corruption log lines
stop, so the offer does not recur for it.

### Definition execution

A merged definition is a named bundle, not a closed binding. The local Guide's
prompt and the voice list `agent_tool_active_definitions` by name with their
words/desc/slots (`help::definition_verb_names`, `help::definition_prompt_facts`,
`help::learned_tool_lines`, `help::live_ability_lines`), filtered by the caller's
surface (`guide`, `voice`, `associate` or `peer`): the voice shares the Guide's
abilities, so a guide-declared definition is offered to the voice too; a peer
definition must declare `:peer`. A definition with no compiled surfaces is listed
nowhere.

`guide_verb_execute` resolves the name (`_guide_definition_lookup`) and runs it
(`_guide_definition_execute`):

- **Surfaces**: the current surface (`guide` on screen, `voice` on the wrist,
  `associate`, or `peer` over the rail) must be in the compiled capability's
  `surfaces`; the compiler already requires `guide`, and adds neither `voice` nor
  `peer` unless the source declares them. A voice turn also accepts a
  capability that declares `guide`, with the device's Voice controls as the
  only extra ceiling.
- **Drift**: the stored source is recompiled with
  `agent_tool_definition_validate`; a source that no longer compiles, or a hash
  that differs from the approved `compiled`/`spec_hash`, is refused.
- **Slots**: the model's args fill the definition's declared slots. A missing
  required slot or an unknown argument is refused; every `{slot => name}` in an
  `app`/`tool`/`play_music` parameter is replaced with the value.
- **Terms**: each compiled body term becomes one action object
  (`say`→`say`, `find`→`find`, `open_app`→`open_app`,
  `play_music`→`play_music`, `app`→`app`, `tool`→the named live tool,
  `compute`→`compute`) and
  `set_setting`/`toggle`/`stage`/`run_command` reuse the learned-verb primitive
  handler. A program definition maps each `call` step the same way.
- **Order and confirmation**: the action objects run through
  `_guide_program_execute`, so the steps keep their order and per-step voice/app
  gates, a write list is held once as a whole `program`, and execution stops at
  the first failing step. The held payload carries a `definition` flag so a
  confirmed resume (`app_action_pending_confirm`, or the voice's pending path)
  runs the primitive steps.
- **Fingerprint**: `compute` and `run-command` are refused until
  `subs::private_reachable_now()` and `subs::private_revealed($device)` are both
  true. Once unlocked, `compute` evaluates its expression through
  `subs::compute_eval` (a closed evaluator, no `eval`) and returns the value as
  speech; `run-command` runs the term's command. A `run-command` term names only
  its command, so the executor labels the run as the Guide's own.

### Gesture execution

A merged gesture is one control the Guide learned to operate, run on the page
it names:

- **Browser**: `page_agent.js` runs the stored `action`, or each `steps` entry in
  order, on the open page. It resolves `target` and refuses an ambiguous match; a
  destructive target or a `high` risk is held for the person before it runs.
- **Voice bridge**: a voice turn sends the same action, or the same ordered
  steps, to the last active screen as the `pageAgentRun` console command. The
  page agent performs it and verifies the state on screen against `expect`; a
  failed check is reported, not claimed as done.
- The Guide's prompt lists active gestures by name, filtered by the caller's
  surface; one whose `surfaces` does not include the caller is never offered.
  When the turn is scoped to an app, the list is narrowed further to gestures
  whose `app` matches the window in front, so a Music gesture is not offered on
  a Budget turn. A parameterised gesture names its `slots`; the call fills them,
  and a missing value is refused rather than pressed.

### Build

On the chosen machine, `agent_tool_build` reuses the Coding agent's existing
propose loop; the panel's machine only sends the request over the relay. Insert a
`staged_fixes` row with `source=agent_tool`, a signature keyed to the tool uuid,
and `sample` = the request in words + the app + the expected effect + the
`words` the person used. Call `subs::coding_propose_fix($row)`; read back
`files`, `steps`, `summary`, `status`; copy `files` into the tool row, set
`test_path` from the test file the Coding agent wrote, run
`coding_verify_text` on each file, and move the tool to `built` or `quarantined`.
`coding_propose_fix` routes a `source eq 'agent_tool'` row through
`coding_propose_brief` (`lib/JawnOS/Domain/Records2.pm`): the brief names
jawncode as the declaration, says a patch means no source compiled, tells the
agent to add only the primitive or route the language lacks, to edit the
hand-written rows the emitter reads and regenerate after apply, and to keep the
declaration, executor and golden-compile test in one change. The test file
carries a `# tests-for:` header. One model run, the existing step cap and purse.
No new shell.

## Routes (`lib/JawnOS/Routes/manager_agent_tools.pm`)

Add the module to `@JawnOS::Routes::NAMES` in `lib/JawnOS/Routes.pm`. Every row is
`[index, method, path, action_<index>]`; `t/58` checks the action names, no
duplicate indexes, and that every action is routed. Use indexes `86200..86209`.

| Method | Path | Action | Actor |
|---|---|---|---|
| GET | `/manager/agent_tools` | 86200 | person (list) |
| POST | `/manager/agent_tools/request` | 86201 | person (create) |
| POST | `/manager/agent_tools/build` | 86202 | person (ask the Coding agent) |
| POST | `/manager/agent_tools/approve` | 86203 | person |
| POST | `/manager/agent_tools/reject` | 86204 | person |
| POST | `/manager/agent_tools/merge` | 86205 | person |
| POST | `/manager/agent_tools/disable` | 86206 | person |
| POST | `/manager/agent_tools/relay` | 86207 | a trusted peer (build/merge) |
| GET | `/manager/agent_tools/landing_queue` | 86208 | a person or signed peer (queue summary) |
| POST | `/manager/agent_tools/landing_queue_peer` | 86209 | a signed peer (landing summary push) |

The landing queue watcher slot (`land_queue_watch`, five seconds) in `perl/gb/01_state_and_defaults.pl` checks the
QA authority's local directory cheaply and pushes a changed summary to machines whose IDE Claims pane has the Land subpill open over
`landing_queue_peer`; a remote machine's fallback read is throttled to 25 seconds. A watcher tick that only returns
its gate verdict (not a computer or server, not the coding box, not in view) gives its pass slot back and holds its
next check a minute out, so two four-to-five-second watchers cannot fill the two-job pass cap and starve
`remote_machine_sync` on a laptop or phone. While a wave is in its suite, the
coordinator mirrors the runner's finished/total test count to `<git-common-dir>/land-queue.progress`; the watcher and
`landing_queue_peer` push that counter as a `land_queue_progress` websocket frame and the Land panel updates the running
row in place without fetching the summary.

A `summary=1` poll whose sidecar is stale builds a summary-only snapshot from `<git-common-dir>/land-queue.index`
(`land_queue_build_from_index` in `lib/JawnOS/Domain/Land.pm`) instead of decoding every history ticket; the history
drawer's `history=1` request still rebuilds the full snapshot (`t/1193-landing-queue.t`).

Controller actions live in `lib/JawnOS/Controller/manager_agent_tools.pm`
(package `Manager`). Every action renders JSON. The routes never accept an
`actor` param: they pass `person`. The Guide and Coding call the domain
directly with their own actor.

Training posts to `/manager/help/train` (`lib/JawnOS/Controller/manager_help.pm`),
not to this module: it calls `agent_tool_gesture_train` and files the same
proposed gesture row a `request_tool` gesture would.

## QA panel

- New partial `templates/configure/agent_tools.html.ep`, included from
  `templates/configure/qa_panel.html.ep`.
- New part `public/js/manager/configure/15_agent_tools.js`; add it to the
  comment list at the top of `public/js/manager/configure.js`.
- The card lists name, kind, status, device, words, created and the test state.
  A details toggle shows the canonical spec (binding or gesture), the jawncode
  source (definition), or the file list and test log (patch). Buttons: Build
  (patch, proposed or quarantined), Approve (tested patch; proposed binding,
  definition or gesture), Reject, Merge (approved; the build-and-merge picker
  defaults to the QA machine), Disable (merged binding, definition or gesture).
  Every button confirms first.
- Text is `subs::ui()`; a new string is not a new core label.
- The **Write a macro** box posts the jawncode source to
  `/manager/agent_tools/request` as `kind=definition`, with the screen's own
  `device_uuid` (`jawnDeviceUuid()`), the same value the media padlocks send, so
  the server's unlock check keys off this screen. The panel never posts an unlock
  flag: the server reads the reveal row for that device. It files a `proposed` row
  only; the panel never approves or merges it, and a locked screen keeps the
  fingerprint sentence on the box.

## Guide integration

- `consult_coding` is the Guide's fallback before a patch. When it does not know
  how the house does something - the words, the route or the control that would
  carry it - it asks the Coding agent, which reads files, docs, the repository
  index, routes and functions and answers with the control/anchor or the code
  location. It runs the Coding agent's read-phase prompt and full read-only
  toolset (list, read by range/symbol/outline, grep, git history, tests_for,
  test, locate, help with schema/routes/list/index, semantic when enabled, run),
  accepts a batch of up to six independent reads per model call, and has a
  bounded ten-turn / 60k-token budget. It is read-only: every write, patch,
  commit, bump, learn or agent verb is refused before any executor runs, it
  writes no file, files no `agent_tools` row and stages nothing. The Guide then
  uses a control on the screen (a page action or a gesture), tries a jawncode
  source first, and files a patch only when the language cannot express the
  change. It is offered to the typed Guide, its associate and the voice in the
  contract prompt's `FALLBACK VERBS` block, filtered by the device's Voice
  controls on a spoken turn; Pen's `@Coding` sense uses the same bounded consult.
- Add a `request_tool` tool to `@gb::guide_tools` (`perl/gb/03_engines_and_tools.pl`)
  with args `words`, `app`, `effect`, `params`, `source`, `why`. It is a write.
- Resolve it in `Manager::guide_verb_execute` (`lib/JawnOS/Manager/Part29.pm`):
  call `subs::agent_tool_create({ requested_by => 'guide', ... })`. A binding or
  compiled no-code definition is activated automatically (`agent_tool_merge`
  with `auto => 1`) and the answer says it is active; a gesture or plan still
  waits for approval. A patch answers
  "I tried a jawncode capability first, but it needs code the language does not
  have, so I asked the Coding agent to build it; it will be tested and shown to
  you before anything changes." Never claim a patch or ability exists.
- Add `request_tool` to the write-verb map in
  `lib/JawnOS/Controller/manager_help.pm` and a rule in `help::actions_prompt`
  (`perl/help.pl`): when a request names an ability the Guide does not have, ask
  first, then use `request_tool` only after the person agrees. The default
  contract prompt carries the same escalation (capabilities lookup, read-only
  `consult_coding`, then `request_tool`) in its `FALLBACK VERBS` block.

- `request_tool` prefers a binding. When `app` + `params.do` name an action in
  `@gb::app_actions`, the resolver stores a binding (`primitive=app`,
  `params={app,do}`, the remaining params as `args`) instead of a patch. Otherwise
  it asks the compiler: `agent_tool_definition_source` builds a candidate form
  (an explicit `source`, an `app`/`do` term, or a live-tool term) and
  `agent_tool_definition_validate` compiles it. A compiled candidate is a
  **definition** proposal; one that does not compile falls back to the patch path
  unchanged. A patch is also requested when the Guide says `kind=patch`. A
  binding or definition needs no build and no connected machine. A Guide
  `request_tool` binding/definition is activated at once through
  `agent_tool_merge($uuid, { auto => 1 })`, which accepts only a `guide`-requested
  proposed binding or definition; a person-created proposal, a gesture, a plan
  and every patch still wait for approval.
  The `request_tool` tool declares a `source` argument and names jawncode in its
  description, so the Guide can pass a multi-term form; a form that does not
  compile still falls back to the app/do, live-tool or patch path.
- The guide prompt carries a bounded HOUSE MACROS block, built by
  `help::macro_lines` from the same library, so the Guide can instantiate a
  macro by name in the `source` it proposes. It is omitted on the wrist, where
  `request_tool` is the only authoring verb and the shelf would crowd the
  prompt. A source that declares a new macro is the patch path; the prompt does
  not invite it.
- A gesture is a control the Guide already operated, not a missing ability:
  after a page action that changed the screen, and only when the person asks to
  remember it, the Guide proposes one with `request_tool kind=gesture` (the app,
  the action, the words, the surfaces and the risk). It never proposes a patch
  for a control already on screen.
- `help::learned_tool_lines` (or the prompt builder) also lists
  `help::binding_verb_names()` (from `subs::agent_tool_active_bindings()`) in the
  same shape as learned verbs, and `guide_verb_execute` executes an active binding
  through the same closed path (for an `app` binding, `app_action_execute`).
- The local Guide, its associate and the voice share that registry: `actions_prompt`
  takes a fourth flag that lists the bindings even when a topic narrows the tool
  list, and `voice_brain` falls back to `guide_verb_execute` for any live verb or
  binding it does not special-case (holding a `confirm`/`staged` write for the next
  "yes"). The remote command channel passes no flag and keeps its smaller list.
- `capabilities` is the read-only discovery verb: it searches `@gb::app_actions`,
  the active bindings and `help::learned_verbs()` for the person's words or app and
  lists the matches. `actions_prompt` tells the Guide to ask it before saying an
  ability is missing.

## Music audio-effects rack (Guide and controller)

The Music window's audio-effects rack is an app action, not an `agent_tools`
row: it needs no approval because it changes a setting, not code. It is the
worked example of a Guide/controller write over shared app data.

- **Setting** (`music.audio_fx`, the source of truth): a JSON array
  `[{"name":"reverb","bypass":0,"values":{"mix":40,"model":2}}]`, at most
  16 effects. Every value is the Studio contract's **0..100** slider or a
  dropdown **option index**; the browser maps it to the engine's natural unit
  with `musicAudioFxValue` and sends `musicAudioFxState`, so nothing on the
  server stores decibels, hertz or milliseconds. The catalogue is
  `$gb::studio->{'effects'}` / `->{'palette'}` (`perl/gb/05_abilities_and_studio.pl`,
  `docs/studio-effects.md`); `stereowidener` is offered in the catalogue but
  never added, because the engine's mono insert chain has no L/R pair.
- **Guide**: two app actions in `perl/gb/13_voice_actions_media.pl`.
  `music/effects` (`GET /manager/music/remote_effects`) reads the catalogue and
  the current rack. `music/effect` (`POST /manager/music/remote_effect`) is a
  write and waits for the usual confirmation: `mode` is `add`, `set`, `bypass`
  or `remove`; `name` (label or wire name) or `index` (1-based) picks the card;
  `control` and `value` set one control; `bypass` is `1`, `0` or empty (toggle).
  The Guide reaches them with the `app` tool like any other app action, and
  `capabilities` lists them. The same file also carries the `office_app`
  actions (`documents`, `document`, `variables`, `create`, `import`, `export`),
  with verify clauses on the three writes read back through `document`
  (`t/office-guide-actions.t`).
- **Controller**: `GET /music/remote_effects` and `POST /music/remote_effect`
  in `perl/Music/09_remote_control.pl`, relayed to the target like the other
  remote routes. They call the same helpers as the app-bridge twins in
  `lib/JawnOS/Controller/voice_music_extra.pm` (`action_99746`, `action_99747`).
- **Live apply**: the helper writes the setting with `subs::setting_setter` and
  sends `musicSettingApply('audio_fx', json)` on the server console channel; the
  open Music window's handler replaces `music_audio_fx`, repaints the cards and
  re-sends the engine rack through `musicVideoMseAudioFx`. There is no second
  command channel.

## Guards, restated

1. No `eval`/`do` of DB content.
2. Binding and gesture vocabularies are closed; declared params and page actions
   only; no `unlock`.
3. Actor-checked transitions; the Guide and Coding can never approve or merge.
4. Build runs in a worktree, with a fixture/test DB, no network, no live
   `database/jawnos.db`, no secrets, time/output caps.
5. Protected paths and a diff/file cap.
6. Two human presses: approve the plan, then merge the diff.
7. Hash + base-commit pinning; refuse on drift.
8. `verify_change.pl`, the scoped picker, then the full suite at merge.
9. Kill switch (`agent_tools_off`), per-tool disable, rate cap, audit rows.
10. Rollback: disable a binding; `git revert` + restart a patch.
11. The relay is peer-signed and trusted; only the machine the request names
    runs the build or merge.
12. A plan is a typed read only: `data` or read-only `money`, catalog
    identifiers only, no raw SQL, no eval, no write and no new primitive/table.

## v1 limits (say so in the panel and the doc)

- The chosen machine does the build and the merge; the panel's machine only
  sends the request. The relay needs the peer to be connected and trusted, and
  the tool row to have synced there; a row that has not synced is refused with a
  retry message.
- A build requires the Coding model and the day's purse on the chosen machine.
- The panel shows file names and test output, not a rendered diff, in v1.
- A merged definition is listed and executed by name (see **Definition
  execution**). `compute` evaluates through the closed `compute_eval` and
  `run-command` runs its command; both need the fingerprint unlock. A definition
  may instantiate a checked-in house macro; authoring a new macro needs the
  fingerprint unlock on the panel's Write a macro box (the Guide's own request
  otherwise takes the patch path). A definition is
  not offered over the peer rail unless its source declares `:peer`.
- A plan is read-only: it cannot add a primitive, table or column, or use raw
  SQL. A question that needs one is still a patch.

## Tests

- `t/604-agent-tools.t` - domain: status matrix, validator refusals, hashes,
  path guard, create/list, binding activation, patch merge against a stubbed
  apply.
- `t/605-agent-tools-routes.t` - route rows, controller actions, JSON.
- `t/611-agent-tools-relay.t` - the build/merge relay, the peer's trusted gate,
  and the local-versus-relayed choice.
- `t/606-agent-tools-guide.t` - `request_tool` in the tool list, resolver creates
  a proposed row, prompt carries the ask rule, active bindings are listed.
- `t/607-agent-tools-panel.t` - the partial and JS are claimed and include the
  card and the button handlers.
- `t/608-agent-tools-help.t` - the Configure help topic names the panel.
- `t/632-agent-tools-definition.t` - the definition kind: compile success and
  refusals, source storage and hash, approve/merge into its own setting, disable,
  `request_tool` choosing binding vs definition vs patch, a definition that
  instantiates a house macro, and new-macro authoring refused without the
  fingerprint and marked `macro_authoring` with it.
- `t/633-agent-tools-definition-execute.t` - a merged definition is listed with
  its slots, runs its terms in order by name, binds slots, refuses a missing or
  unknown arg, applies the surface and voice gates, holds a write list once,
  needs the fingerprint for compute/run-command (and evaluates compute once
  unlocked), refuses a drifted or broken source, and `request_tool` with a source
  creates a definition rather than a binding.
- `t/635-jawncode-compute.t` - the closed `compute_eval` grammar and refusals,
  the fingerprint gate around a compute definition, and surface-filtered
  definition listing.
- `t/686-agent-tools-plan.t` - the plan kind: create from a spec or top-level
  fields, validator refusals, approve then merge into
  `__president/data_plan_rules`, `spec_hash`/drift, disable, and
  `agent_tool_active_plans`.
- `t/764-agent-tools-macro-author.t` - the person's Write a macro path: a locked
  screen refuses a `defmacro` source and files no row, an unlocked screen stores a
  proposed definition carrying the source, an ordinary definition is still
  accepted while locked, and the panel/JS carry the form and post the real route.
- `t/58`, `t/91`, `t/11`, `t/99` must stay green.

Run only your own test while iterating, then the scoped picker:
`perl scripts/tests_for.pl --run` from the worktree root. No commits, no
restarts, no writes outside the worktree.

## Large-file splits (2026-12-26)

`perl/help.pl` keeps its runtime in `perl/help/code_*.pl`; tests that pin the tier-3 prompt read it with `help_source()`.

**Lazy domain guards (2027-01-01, job 00001233 wave 2).** `lib/JawnOS/Domain/AgentTools.pm` now asks `subs::provides($name)` (or calls the `subs::` sub directly inside the surrounding `eval`) instead of `defined &subs::name`: a Domain Loader name is lazy, so `defined &` never triggers AUTOLOAD and the guarded branch was dead in a fresh worker.
