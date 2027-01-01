# Jawncode — the capability language

**Status:** the compiler, the IR, the **golden compile**, **programs**, the
**runtime flip** and the **condition/schedule VM** have landed. All 213
`@gb::app_actions` rows, all 102 `@gb::guide_tools` entries, the 29
`@gb::coding_tools` verbs and the five hand-written policy rows are emitted as
jawncode, compiled, and compared with the live contract
(`t/628-jawncode-golden.t`). The Guide and the voice now emit a
`program`, and the executor runs its steps in order (`t/629`). A capability or
program may also carry a declarative `when`/`every`; the closed term VM that
reads them is landed and driven by an opt-in scheduler (`t/634`, `t/636`, `t/637`). The runtime
`@gb::app_actions` is now built from the generated static data
(`perl/gb/app_actions_generated.pl`), merged with the speech coderefs that stay
in the hand-written rows (`perl/gb/14_app_actions_registry.pl`, `t/631`). The
102 guide tools and the five policy rows are flipped the same way: the boot
registry reads `perl/gb/guide_tools_generated.pl` (`t/639`) and
`help::capability_policy` reads `perl/gb/capability_policy_generated.pl`
(`t/640`), with their emitted jawncode checked in beside them. The app-action
data is now compiled from the checked-in `perl/gb/app_actions.jawncode`
(`t/642`); the hand-written `@gb::app_actions_fallback` rows are the
equivalence reference and the home of the speech coderefs. The office_app actions now include a
`document` read action and read-back verify clauses on `create`, `import` and `export`
(`t/office-guide-actions.t`). The Design app rows read its GET state routes
(`design_packs`, `design_document`, `design_kernel_read`,
`design_sketch_read`, `design_graph_read`, `design_library_read`) and edit the
sketch and analysis kernel
through their POST dispatchers as confirmed writes (`design_sketch_edit`,
`design_kernel_edit`), with accepted verify reasons in
`scripts/guide_test_accepted.json`; the read actions call the read-only GET
routes 44914-44917 (`GET /manager/design/kernel`, `/sketch`, `/graph`,
`/library`), which refuse write ops with `read_only` because a read must be a
GET. A declaration is also
a checked contract: a slot carries a type plus an optional range, closed set and
default; an `example` form carries a grounded utterance and the arguments it
should produce; and a refusal returns a line/column diagnostic with a suggestion
(`t/651`).

## Why a language

The Guide's control surface is already a capability set, described in several
places: `@guide_tools` (`perl/gb/03_engines_and_tools.pl`), `@gb::app_actions`
(`perl/gb/09..13_voice_actions_*.pl`), the hand-written policy rows
(`perl/help.pl`), learned verbs (`perl/help.pl`), approved bindings
(`lib/JawnOS/Domain/AgentTools.pm`), the wrist's generic start/stop fast lane
(`lib/JawnOS/Domain/Ai.pm` `voice_command_parse`) and the peer allow-list
(`lib/JawnOS/Manager/Part28.pm`). The same capability is written in up to six
places, so the vocabularies drift (see `docs/voice-command-audit.md`,
"three vocabularies, one device gate").

Jawncode makes one declaration the source of truth. It compiles to the
normalized record `help::capability_contract` already produces, so one
declaration can feed the prompt, the per-surface allow-list, the executor and
the tests. It is also the authoring form the Guide can use when a person asks
for something the surface does not have yet.

## The three layers

| Layer | What it is | Where it lives |
|---|---|---|
| Description | one record per capability: slots, effect, group, cost, confirm, permissions, surfaces, and either a body or an atomic route/function | a `.jawncode` file or a synced setting, compiled by `CapabilityLang.pm` |
| Projection | for a surface × device controls × fingerprint state, which capabilities are offered and how they render | `capability_lang_offer` (today); `help.pl`/`Ai.pm` gates (to consume it) |
| Invocation | one concrete closed-primitive term an executor runs, or one route/function an atomic capability names | the compiled `body` or its `route`/`function`; dispatch stays in `guide_verb_execute` / `app_action_execute` |

## Source form

A source is a sequence of `defmacro`, `define-capability` and `program` forms.
The extension is `.jawncode`; a file is the base surface and a synced setting is
an extension.

```lisp
(defmacro (nudge-volume by)
  `(app "sound" "set_target" (target "self") (delta ,by)))

(define-capability (volume-down)
  (words "turn the volume down" "quieter")
  (effect :write)
  (group :system)
  (confirm "I can lower the volume.")
  (surfaces :voice :guide)
  (slots (target app required))
  (does (nudge-volume -10)))
```

Clauses:

- `words` — the phrases a person uses; at least one.
- `effect` — `:read`, `:effect`, `:write` or `:compute`. The compiler infers an
  effect from the expanded body and keeps the greater of the two, so a label can
  never lower a real effect.
- `group` — `:records`, `:apps`, `:media`, `:comms`, `:house`, `:system`,
  `:generate`, `:remote`, `:coding`. The same grouping `voice_action_group`
  uses; `:coding` groups the Coding agent's own prompt verbs.
- `confirm` — the sentence a write is proposed with.
- `desc`, `route`, `method`, `function`, `returns`, `answers`, `cost`, `scope`,
  `permission` — the contract fields the Guide's prompt carries. `answers` is a
  list of example questions; `cost` is `:fast`, `:model` or `:batch`; `scope` is
  `:local` or `:peer`; `permission` is `:trusted` for a peer rung.
- `applies` — the device classes that **run** the capability (`:computer`,
  `:server`, `:mobile`, ...). It is the executor, not the thing the action points
  at: an OTA push names the manager that runs it, not the board. Absent or empty
  means no declared restriction; `all` covers every class. The offer drops an
  action declared for another class, and the executor refuses it if a model names
  it anyway.
- `source` — the contract's own source (`page`, `remote_control`, `web_measure`)
  for an atomic policy capability. Without it the record keeps its `jawncode`
  provenance.
- `speech` — marks that the live registry carries a speech coderef. The IR stores
  only the marker (`(speech builtin)`); the code itself never crosses into data.
  In `perl/gb/app_actions.jawncode` the marker is generated for every row whose
  coderef stays in `perl/gb/03` and `09..13`.
- `surfaces` — `:voice`, `:guide`, `:associate`, `:peer`, `:script`, `:coding`,
  `:watch`. Default `:guide :associate :script`. `:coding` is the Coding
  agent's conversation prompt and `:watch` the error watch's narrower share of
  it; neither has a capability executor, because the Coding agent reads the
  verb's name.
- `slots` — typed parameters:
  `(name type ["description"] [required ["required text"]] [(values a b c)]
  [(range min max)] [(default value)])`.
  A plain string after the type is the parameter's prose description; a plain
  string right after `required` is the prose for that required field. Both are
  carried to the record as the `params` and `required` maps (slot name →
  prose). `one-of` is an alias of `values`. `range` is only for a `number` and is
  inclusive; `default` is a literal the executor uses when the argument is
  absent. Types are the vocabulary the resolvers already use (`app`, `person`,
  `place`, `period`, `instant`, `duration`, `money`, `measure`, `string`,
  `number`) plus `enum` and `boolean`; an unknown type is refused, so a typo
  cannot silently mean `string`.
- `example` — a grounded utterance and the arguments it should produce:
  `(example "turn it down" (by -10))`. The capability's slots are the only names
  an example may bind, and every value is checked with the same rules the
  executor applies. The Guide prompt carries up to three examples beside the
  action and its schema, so the model sees a real input → args pair rather than
  only a placeholder.
- `verify` — how a write is proved by reading the app's own state back:
  `(verify (do "volume") (field "volume") (equals "$volume") (needs "volume")
  (miss "the volume did not change"))`. The spec names the read action (`do`),
  the field (`field` or `target`; a dotted field such as `transaction.uuid`
  reads a nested key), the comparison (`equals`, `not_equals`, `contains`,
  `exists`) and the `miss` sentence; `needs` skips the read-back when its named
  write parameter is absent and `skip_if` skips it when present. A placeholder
  `$name` resolves from the write's parameters; `$result.<key>` (or a dotted
  `$result.a.b`) resolves from the write route's own JSON answer, so a write
  that returns a generated uuid can be read back by it:
  `(verify (do "transaction_information") (field "transaction.uuid")
  (equals "$result.uuid") (read_param uuid "$result.uuid")
  (miss "the transaction was not recorded"))`. `(read_param name "value")`
  passes one argument to the read action, with the same substitutions; a
  missing placeholder skips the read-back rather than verifying falsely. A
  write whose proof depends on one write parameter uses `(by "action")` and
  one `(variant "play" ...)` per value. The app-action registry emits the
  clause beside each capability, so verification coverage lives in the same
  form as the action. A Guide or voice write is also checked again a few
  seconds later by a background job (`Manager::app_verify_followup_run`): if
  the read-back still misses and no newer command has taken over (the
  per-command serial in the shared `guide_command_serial` cache), it retries
  the same write once and says what happened on the bubble and aloud instead
  of leaving an optimistic claim standing. A spec whose values depend on the
  write's returned `$result` is reported, not retried blindly.
- `does` — one or more terms.

A capability may also be **atomic**: a `(route ...)` or `(function ...)` with no
`does` body. `no_body` fires only when neither a route nor a function is present.
The hand-written policy rows compile this way (see the golden compile).

A **slot reference** is a symbol that begins with `$`: `(app "power" "plan"
(plan $plan))` compiles the parameter to `{ slot => "plan" }`. The validator
refuses a reference to a slot the declaration does not name.

## Learned readings

A read-only `page` term lets a capability read one element the program marks with
`data-reading` (or a real id), without the Guide scraping arbitrary DOM:

```lisp
(define-capability (programming_week_pace)
  (words "how much programming am I on pace to do this week")
  (desc "read the weekly pace from the appointment window")
  (effect :read)
  (surfaces :guide :associate :script)
  (does (page "read" (target "time.pace.week") (app "appointment"))))
```

`(page "read" ...)` and `(page "describe" ...)` are the only verbs; a press is
the `page` tool, a write. The primitive is offered to the Guide and its
associate, never to the wrist. The executor does not evaluate it server-side: a
definition whose whole body is one page read is handed to the browser as a page
gesture, and the value comes back from the live element each time.

This is the form a learned reading takes when a person drags the associate onto
an element and says what it is. The element's name (its `data-reading`) and the
person's words compile to the definition above, which is approved and merged at
once because a read moves nothing. A reading is live: never a cached number, and
a value it cannot find is reported, not guessed.

The Help window's **What I've learned** panel lists every active reading above
the rule suggestions, read from `GET /manager/help/readings`. A row shows the
name (underscores become spaces), the words that call it up, the jawncode
`source` behind a disclosure, and a **Forget** button. Forget posts the row's
`uuid` to `POST /manager/agent_tools/disable`: the name leaves
`__president/agent_definitions`, the row keeps a `disabled` note, and the next
question reads the page instead of the element. The definitions are still data,
never eval'd; the panel only shows what the compiler already accepted. The same
control sits on the associate's "got it" line, so a reading can be dropped right
after the drag that taught it.

The same **What I've learned** panel carries a **Learned abilities** section,
read from `GET /manager/help/abilities`. It lists every active merged definition
and gesture - not patches or plans - each with its kind and name, the words and
description, and a disclosure holding the jawncode `source` for a definition or
the page action JSON for a gesture. A **Disable** button posts the row's `uuid`
to the same `POST /manager/agent_tools/disable` the QA panel uses. The two views
are related: **Configure → Plat → QA** is the full review surface, and Help shows
the same approved abilities where a person asks for them.

## Programs: one utterance, several intents

A `program` is an ordered plan over declared capabilities, each step carrying
its own context. It is the form a stacked utterance compiles to:

> "Turn on the stereo on le tableau, start the living room appointment, then
> start star trek voyager. I'm going to have chips in 5 minutes, remind me."

```lisp
(program evening
  (call "remote"             (machine "the table") (text "turn on the stereo"))
  (call "start-appointment"  (name "living room"))
  (call "play-music-now"     (query "star trek voyager"))
  (call "remind-me"          (text "chips") (when "5 minutes")))
```

- Steps run in order; each `call` names a capability and binds its slots. A
  missing required slot or an unknown capability is refused at compile time.
- The program's effect is the least upper bound of its steps; it needs the
  fingerprint if any step does.
- The contexts are not merged: each step keeps the capability's own group,
  surfaces and slots, which is what lets one sentence mix a house action, an
  appointment, media and a reminder.
- The executor (landed): the steps run in order through `guide_verb_execute`,
  so each keeps its own voice/app/visibility gate. A program with any write is
  held once as a whole (one pending row) and its confirmation runs the list; a
  read-only program runs at once. A step that fails stops the rest and is named;
  a program cannot contain another program.

A step may also carry a result or a recovery policy. These are still steps in
the same flat plan:

```lisp
(program errand
  (let spot (call "find-place" (query "coffee")))
  (call "show-place" (place $spot))
  (fallback (call "set-light" (where "kitchen"))
            (call "set-light" (where "hall")))
  (optional (call "set-light" (where "porch")))
  (retry 3 (call "compute-thing" (expr "1 + 1"))))
```

- `(let NAME (call ...))` binds the call's result as `NAME`; a `$NAME` in a
  later step's argument compiles to `{ result => "NAME" }`. `NAME` matches
  `^[a-z][a-z0-9_]{0,40}$`. A `$NAME` with no earlier top-level `let` is refused
  as `unknown_result:NAME` with the nearest bound name.
- `(fallback (call ...) (call ...))` is exactly two branches: a primary and its
  fallback.
- `(optional (call ...))` runs the step, but a failure does not stop the plan.
- `(retry N (call ...))` retries up to `N` times; `N` is an integer 1..5 and any
  other count is refused.

The scope is flat for v1: only a top-level `let` binds a name. A `let` inside a
wrapper is refused (`let_inside_wrapper`), and a wrapper holds plain `call`s
only - a wrapper inside a wrapper is refused (`nested_wrapper`). Effect and
fingerprint recurse: a wrapper's effect is the max of its branches and the
program's is the max over every step, so a `compute` inside a fallback still
needs the fingerprint.

The first step is the real `remote` guide tool (`perl/gb/03_engines_and_tools.pl`,
`{ name => 'remote', args => { machine => 'the table', text => '...' } }`, whose
example is `{"action":"remote","machine":"the table","text":"play ..."}`).
There is no "turn on the light outside" capability: a light outside is not in
the house registry, and the stereo on "le tableau" is reached by telling that
machine's own guide. The `remote_control` policy row names the route the tool
dispatches (`/manager/remote_command/send`); the golden policy compare below
pins it.

At the model boundary a program is one action object:

```json
{"action":"program","steps":[{"action":"app","app":"...","do":"..."},
                              {"action":"play_music","query":"..."}]}
```

The prompt offers it beside the single actions. The voice and the Guide window
both dispatch it through `Manager::guide_verb_execute`; a held program is a
`kind => 'program'` row in the same pending store, so the next "yes" (voice) or
the Guide's Confirm card (screen) resumes it.

### Compiled program policy and write dispatch (jawnql-service)

A compiled jawncode program that runs through the service boundary
(`guide_capability_program` -> `AgentTools::jawncode_index_program` ->
`Opcode::Jawncode` op 3) keeps its write gate in Perl. `jawncode_policy_lists`
derives the allow/confirm capability-name lists the wire op 3 carries from the
existing policy sources: the capability's declared effect/confirm/surfaces,
`help::capability_policy()` (`%CAPABILITY_POLICY` in `perl/help.pl`), the
app-action and guide-tool registry rows, the caller's confirmation decision
(`$opts->{confirmed}` / `resume` / `auto_confirm`), the `__president/guide_confirm`
setting `off` and a waived per-app rule (`guide_rule_confirmation_waived`).
Reads always run; a write is allowed only when a confirmation decision covers
it (confirmed only when it was actually confirmed), and the capability's
declared surfaces gate the requested surface. The Rust `CapabilityPolicy` stays
a closed allow-list with no write route in the crate. Confirmed write calls are
dispatched through the existing Perl app-route layer: a caller-supplied
`$opts->{dispatch}` coderef or `Manager::app_action_execute` for the
capability's declared app action, for both a service result's calls and the
local compiled-program VM fallback. The Perl `DBD::JawnQL` op-3 codec carries
the optional `allowed`/`confirmed` lists (flags `0b0100`/`0b1000`) and the
reply's `requires_confirmation` byte from `jawncode_wire.rs`. Pinned by
`t/jawnql-jawncode.t` and `t/jawnql-dbd-skeleton.t`.

## Conditions and schedules

A capability or a program may say *when* it should run. The two clauses are
declarative data on the IR; they are never evaluated as code and the compiler
does not carry a clock.

```lisp
(define-capability (morning-light)
  (words "morning light")
  (when (time "07:00" "10:00")
        (days :mon :tue :wed :thu :fri)
        (place :home))
  (every (day "09:00"))
  (does (say "Good morning.")))
```

`when` holds one or more conditions, all of which must hold. The vocabulary is
closed:

| Condition | Meaning |
|---|---|
| `(time "HH:MM" "HH:MM")` | minute-of-day window, half-open `[from, to)`; wraps midnight when `from > to` |
| `(days :mon :tue ...)` | weekday set, `sun`..`sat` (`0` Sunday .. `6` Saturday) |
| `(date "YYYY-MM-DD")` | one calendar date (UTC unless the context supplies `date`) |
| `(place :home)` / `(place :away)` | the context's `place` |
| `(setting "app" "name" :on)` | a named app setting is on or off (`app_state`) |

`every` holds exactly one schedule:

| Schedule | Meaning |
|---|---|
| `(day "09:00")` | every day at that time |
| `(weekday "09:00")` | every Monday-Friday at that time |
| `(minutes 30)` / `(hours 2)` | a fixed interval, anchored at the Unix epoch |
| `(at "2026-12-05T09:00:00Z")` | one instant (epoch milliseconds also accepted) |

The IR carries `when => { all => [ ... ] }` and `schedule => { kind => ... }`
with small hashes, never a cron string. Each predicate is a hash such as
`{ kind => 'time', from => 480, to => 600 }` or
`{ kind => 'setting', app => 'music', setting => 'enabled', on => 1 }`; a
schedule is `{ kind => 'daily', at => 540 }`, `{ kind => 'interval', ms => ... }`
or `{ kind => 'once', at => ... }`. The fields are absent when the clauses are
absent, so an existing compiled record keeps its hash.

A malformed or unknown condition or schedule - `(when)`, `(every)`,
`(time "25:00" ...)`, `(days :funday)`, `(every (fortnight 2))` - is refused at
compile time, and `capability_lang_validate` re-checks a hand-built record
(`bad_when`, `bad_schedule`). There is no `(after <delay>)`: a delay has no
stable anchor in a declarative record, so a one-off `(at ...)` is the closed
form. A scheduler that wants "in five minutes" turns that into an instant
before compiling.

## The condition/schedule VM (`lib/JawnOS/Domain/JawncodeVm.pm`)

Pure functions; the caller supplies the context. No clock, no database, no
`eval`.

- `jawncode_vm_condition_ok($when, $context)` -> true when every predicate
  holds. The context carries `now` (epoch ms), `minute` (0-1439, optional local
  override), `weekday` (0 Sunday .. 6 Saturday, optional), `date` (optional local
  `YYYY-MM-DD`), `place`, and `app_state` (a hash keyed `"app/setting"`, or
  `app => { setting => ... }`).
- `jawncode_vm_schedule_next($schedule, $now[, $context])` -> the next instant
  strictly after `$now` (epoch ms), or `undef` for a completed one-off. A
  daily/weekday time rolls forward; an interval advances from its epoch-anchored
  boundary. A context `schedule_offset` (seconds local minus UTC) makes a
  daily/weekday `at` a local wall time.
- `jawncode_vm_due($ir, $context)` -> the condition holds, the record has a
  `schedule`, its current occurrence has arrived, and that occurrence has not
  already run (`context->{last_run}`, optional). A daily schedule is due from its
  time until the day ends; a weekday schedule only on a weekday; an interval at
  every boundary; a one-off once. A record without a schedule is not due; a
  record without a `when` is unconditionally eligible. `context->{schedule_offset}`
  shifts a daily/weekday `at` into the house's zone.
- `jawncode_vm_plan($irs, $context)` -> the due names, ordered by latest
  occurrence (newest first), then number of condition predicates (most specific
  first), then schedule kind (one-off, day/weekday, interval), then name.

All calendar arithmetic is UTC unless the context supplies `schedule_offset`.
A caller that wants the house's zone supplies `minute`, `weekday` and `date` for
conditions and `schedule_offset` for a daily/weekday `at`; the scheduler tick
below does this from `subs::clock_zone_house()`.

## The scheduler tick (`lib/JawnOS/Domain/JawncodeTick.pm`)

`jawncode_vm_tick(%opts)` is the one impure step around the VM. It reads the
active definitions (`subs::agent_tool_active_definitions`), takes the
`when`/`schedule` from each definition's compiled record (the program, or its
single capability), and asks `jawncode_vm_due` for each. Options:

- `now` - epoch ms; default `subs::rightNow()`.
- `place`, `app_state` - the condition context.
- `zone` - the wall clock's zone; default `subs::clock_zone_house()`.
- `c` - a controller the caller already has; default
  `subs::controller_builder()`.

The tick derives the local `minute`/`weekday`/`date` and the zone's
`schedule_offset` (seconds local minus UTC) from the house zone, so a daily
`09:00` is 09:00 at the house, not 09:00 UTC. It returns
`{ ok, now, zone, fired, skipped, errors }`: `fired` holds each item it
attempted (`ok` says whether it ran), `skipped` holds each item it did not
attempt (`no_schedule`, `not_due`, `bad_schedule`, `missing_slot:<names>`,
`claim_failed`), and `errors` names the items that need attention. `ok` is
false when `errors` is non-empty.

An item's occurrence is claimed by writing `now` into the synced
`__president/jawncode_last_run` setting (JSON name -> epoch ms) before it
executes. A second tick on the same machine reads the claim and skips it. Two
machines can still race: a peer's write arrives only after the settings sync,
so both may fire the same occurrence; a definition's steps should be
idempotent. A claim is released when nothing ran (a fingerprint or surface
refusal, a missing slot, or the first step failing), so a corrected item can
run on the next tick. Once any step has completed, the claim is kept: a partial
list is not applied twice.

Missed occurrences are not replayed. The VM's current occurrence is today's
time (or the latest interval boundary); after a machine has been off since
yesterday, today's item fires once and yesterday's is gone. An item whose
compiled record has a malformed schedule is skipped and reported, never fired.

The executor is the definition executor: `Manager::guide_verb_execute($c, {
action => $name }, { resume => 1 })`. `resume` is what makes an approved write
list run without a second confirmation; the per-step gates and the
`compute`/`run-command` fingerprint rule still apply, and a failed step stops
the list.

## The opt-in cadence

The tick is not scheduled by itself. `jawncode_tick_tick` is the wrapper the
slow loop (`perl/jobs.pl`, `job_evaluation_dispatch`) calls every minute. It is
off by default; Configure -> System -> Jawncode scheduler turns it on and picks
`1m`, `5m`, `15m`, `30m` or `60m`. Only the house dispatcher runs it, and a
minion lock (`jawncode_tick_run`) keeps two slow loops or a manual run from
overlapping. `__president/jawncode_tick_last` spaces the checks; the per-item
`last_run` claim still decides whether an occurrence fires. `jawncode_tick_next`
is the panel's next-run time.

The lock and the dispatcher do not replace the per-item claim: the claim is the
authority on whether an occurrence ran, the lock only keeps two checks apart.
`scripts/jawncode_tick.pl` remains the manual/cron entry point.

The cadence supplies the condition context the active definitions actually ask
for. If a compiled `when` names `(place ...)`, it reads the ground from
`subs::clothesline_current_place` - home inside a kilometre of the house plate,
away anywhere else, and unknown when there is neither a recent fix nor a plate
(an unknown place does not satisfy `home`). For each `(setting ...)` it fetches
exactly that app setting and keys it `"app/setting"`, the flat shape
`JawncodeVm::_vm_setting_on` reads. A definition with neither condition causes
no extra read. `jawncode_tick_context($now[, $defs])` is the function that does
this; `jawncode_tick_run` calls it after taking the lock, and a caller may still
pass `place` or `app_state` explicitly to override it.

### The script

`perl scripts/jawncode_tick.pl [--now EPOCH_MS|YYYY-MM-DDTHH:MM:SSZ] [--json]`
runs one tick. It loads the house app (`perl/Manager.pl`), calls the tick, and
exits 0 when `ok` is true and 1 otherwise (2 is a usage error). `--json` prints
the structure. It is a one-shot: no timer or background loop is started, and
none is installed by this change. A cron or systemd timer (or a future
supervisor) is the caller still to be wired. The script supplies no `place` or
`app_state`, so a place- or setting-gated item waits for a caller that has that
context.

## Macros

Macros are **expansion-time only**. A `defmacro` body is a template over the
caller's raw argument nodes (`quasiquote`, `unquote`, `unquote-splicing`), and
the compiler walks the expansion again so macros can compose. Macros are
collected before any capability compiles, so a macro may be declared after its
first use.

The house library is the checked-in base surface `perl/gb/macros.jawncode`. A
definition source may call any library macro without declaring it, and the
Guide's prompt carries each macro's call shape and one-line description, so it
can instantiate one when it authors a capability. The compiler is still
standalone: `capability_lang_compile` takes the library as `macro_source` (or a
prepared `macros` map) and merges it ahead of the source's own macros. A source
may not redefine a library macro; that is a `duplicate_macro` refusal, not a
silent shadow.

Authoring a new macro is a code change. `agent_tool_definition_validate` admits
a source that declares its own `defmacro` only on the fingerprint path; without
it the source is refused as `macro_authoring_requires_fingerprint` and the
Guide's request takes the patch path. An approved macro-authored record carries
`macro_authoring => 1`, so the executor recompiles with the same flag and the
approved hash stays stable. It is not a per-run unlock: the expansion is fixed
at approval and a macro body reaches only the closed primitive set. The first
string after a signature is the macro's description; it is not part of the
template.

The rule that keeps this safe: a compiled body is a tree of closed primitives.
The language never `eval`s Perl, never runs a file or a setting, and never
reaches past the primitive set. That is the same property `AgentTools.pm` states
for bindings ("never `eval` or `do` a file, string or setting from this table").

## The primitive set and the effect lattice

| Primitive | Effect | Surfaces |
|---|---|---|
| `say` | read | voice, guide, associate, peer, script |
| `find` | read | voice, guide, associate, script |
| `open-app`, `play-music` | effect | voice, guide, associate, peer, script |
| `app` | read or write, by the action's declared kind | voice, guide, associate, script |
| `tool` | read or write, by the tool-kind callback | voice, guide, associate, script |
| `set-setting`, `toggle`, `stage` | write | guide, associate, script |
| `run-command`, `compute` | compute | guide, associate, script |

`tool` names one of the Guide's live tools (`measure`, `money`, `find`, …) and
carries its parameters as slots; it is the closed primitive the golden compile
uses for `@gb::guide_tools`. `%CAP_PRIM_SURFACE` is the one source for this
table.

The effect lattice is `read < effect < write < compute`; a body's effect is the
least upper bound of its expanded terms. An `app` or `tool` whose kind the
compiler cannot resolve is treated as a write, never a read.

## The fingerprint rule

A body that needs arbitrary computation — `compute`, or `run-command` — is
marked `fingerprint => 1`. That is the same unlock the hidden apps, folders,
music and gallery require: `subs::private_reachable_now()` together with
`subs::private_revealed($device)` (`lib/JawnOS/Domain/Appointment.pm`), never a
token read straight from the cache. `capability_lang_offer` excludes a
fingerprinted capability or program until the caller reports `revealed => 1`,
and `capability_lang_validate` refuses `compute` on a surface that does not
carry it. This is a property of the record, not of the author's honesty: the
compiler computes it from the expanded tree.

## The `compute` primitive

`(compute "…")` is real. The executor passes its expression to
`subs::compute_eval` (`lib/JawnOS/Domain/Compute.pm`), a hand-written
recursive-descent evaluator over a fixed grammar:

```
number, "string"          int or decimal; double-quoted with \" \\ \n \t \r
true, false               boolean literals
( expr )
+ - * / %                 + also concatenates two strings
== != < <= > >=           numbers numerically, strings lexically
and or not                over the booleans a comparison or literal produces
```

There are no identifiers, calls, IO, regexes or macros, and the source is
capped at `$COMPUTE_MAX_LEN` (256). An identifier, a call, a stray character,
a mixed-type arithmetic/comparison, or division/modulo by zero makes the
result `ok => 0` with a named error; nothing is `eval`ed. `and`/`or`
short-circuit: once the left side decides the answer the right side is still
parsed for syntax but not evaluated, so `false and 1/0` is false and
`true or 1/0` is true, while `true and 1/0` and `false or 1/0` still fail. A
computed boolean is spoken as `true`/`false`.

Definitions are **listed only on the surfaces they declare**: `help.pl`'s
`definition_verb_names` / `definition_prompt_facts` / `learned_tool_lines` /
`live_ability_lines` / `live_verb_names` take a surface (default `guide`) and
skip a definition whose compiled capabilities do not all carry it. A definition
with no compiled surfaces is listed nowhere. The Guide window passes `guide`, an
app's associate `associate`, the voice `voice`, and the peer rail `peer`.

## The peer surface and the wrist fast lane

The peer rail and the wrist are often mistaken for a second control surface.
They are not. Both read the same registry, and the one projection table each
needs is named below.

**The peer rail** (`lib/JawnOS/Manager/Part28.pm`). The `$remote_peer_verbs`
helper builds one hash from:

- the guide tools whose registry row carries the `peer` flag, derived from
`@gb::guide_tools` at call time: the eight `remote_command_execute` runs
directly (`open_app close_app play_music measure where_when say ask done`);
- every approved definition whose compiled capabilities all declare `peer`
(`help::definition_verb_names('peer')`);
- every approved binding (`help::binding_verb_names()`), the same active set the
Guide and voice read: a closed primitive `remote_command_execute` runs through
`guide_verb_execute`, which keeps it to `say`, `open_app`, `find`, `play_music`
or `app`; and
- every learned verb (`help::learned_verbs()`).

The **same hash** is passed to `help::actions_prompt(..., 'peer')` and used by
the verb gate, so the prompt cannot offer a verb the rail refuses and the rail
cannot accept one the prompt never offered. A binding is offered by the prompt
already (`with_bindings`), so the gate must accept it too; the executor resolves
it by name from `help::binding_verb_names` and runs its primitive through the
shared executor, and a disabled or unapproved binding is absent from that list,
so it is neither offered nor accepted. A direct verb outside the set is
refused (`unknown verb`); `qa_install`/`qa_retime`/`qa_run_now` and
`release_probe`/`release_now` stay beside it as machine actions that are never
offered to the model.

The eight come from the registry, not a second declaration. Their
`@gb::guide_tools_fallback` row carries `peer => 1`, and the emitter copies that
flag into `perl/gb/guide_tools_generated.pl`; the peer rail projects
`grep { $_->{'peer'} && !$_->{'planned'} } @gb::guide_tools` when it builds the
allow-list, so the set is derived at call time and stays current even when
Part28 loads before `perl/gb`. The flag stays registry data because
the compiler cannot put a guide tool on `peer`: `capability_lang_emit_guide_tool`
writes the generic `tool` primitive and `%CAP_PRIM_SURFACE` keeps `tool` off the
peer surface, so a compiled guide tool always carries `voice guide associate
script` and never `peer`. `t/641` pins the derivation, the exact eight, and that
the compiled record still carries no `peer` surface.

**The wrist fast lane** (`lib/JawnOS/Domain/Ai.pm` `voice_command_parse`). This
is a generic start/stop lane, not a surface. Its `on`/`off` words are English
synonyms for the two toggle states, and the target is whatever follows them: any
app name, with no app vocabulary to compare against a registry. `voice_command_app_find`
resolves the target against the apps the settings table holds, including a
unique sound-alike for a name speech-to-text spelled differently ("Anzuko" for
anzupgo); a hit writes that app's own `toggle` setting and a start/stop
appointment through `voice_command_apply`, and an unknown target goes to the
Guide. Everything
else a wrist clip can ask for goes through the voice brain and the compiled
registry below.

The voice allow-list is `help::live_verb_names('voice')` plus the approved
bindings plus its own `help` turn; a narrow load without `help.pl` falls back to
`@gb::guide_tools` directly rather than a second literal. The vocabulary that is
still hand-written is short and precise:

| Where | What it is | Why it is not compiled |
|---|---|---|
| `03_engines_and_tools.pl` guide-tool `peer` flag | the peer's built-in guide tools | the compiler keeps `tool` off `peer`, so the flag is registry data the emitter carries (above) |
| `Part28.pm` `remote_command_run` | the `qa_*` / `release_*` branches | machine actions, not Guide verbs; never offered |
| `Ai.pm` `%voice_unhandled` | verbs the voice has no branch for (`page`, `translate_page`, `schedule`, `discard`, `learn`) | a presentation exclusion, not a vocabulary |
| `Ai.pm` `%phrase` / `@order` | the "what can I say" suggestions | prose, filtered by the allow-list |
| `Ai.pm` `%on` / `%off` | start/stop synonyms | the wrist's generic fast lane (above) |

## Two sources, one compiler

- A **file** is the base surface: reviewed like code, versioned with the tree.
- A **setting** (`__president`, synced) is an extension: authored at runtime and
  approved like a binding.

`capability_lang_source` accepts exactly one of `file`, `data` or `setting` and
reports which route it used. This is what lets the base surface live in git and
the Guide's additions live in the mesh without a second compiler.

## The Datalog forms

`(fact (pred a b))` and `(rule (head ?x ?y) (body ...))` are read by the same
`capability_lang_read` tokenizer and parser as a capability, but they are **not**
part of the capability compiler: `capability_lang_compile` accepts only
`define-capability` (and the program forms), so no capability or program carries
a fact or rule. The forms feed `lib/JawnOS/Domain/Datalog.pm`, a small relational
evaluator over closed terms. It is stratified (negation may read only a lower
stratum), hard-bounded (`max_steps` 50,000, `max_facts` 20,000, both fail closed)
and never `eval`s rule or expression text; there are no function symbols and no
`cut`. The Health derivation (`lib/JawnOS/Domain/HealthLogic.pm`) is the first
caller: it emits ground facts from stored feelings and the calendar, then derives
`flat`, `suggest_rest` and `recur`. The Guide's learned-fact store
(`lib/JawnOS/Domain/GuideFacts.pm`) is the second: it emits typed, dated facts
with provenance from the sealed Handbook profile and reads its rules from
`perl/gb/guide_facts.jawncode`. That file is a Datalog program, not a registry
source — the jawncode emitters read only `app_actions`, `guide_tools` and
`capability_policy` — so it needs no generated companion. The reader is shared;
the compilers are not.

## Compiler API (`lib/JawnOS/Domain/CapabilityLang.pm`)

- `capability_lang_read($text)` → typed forms.
- `capability_lang_compile($text, %opts)` → `{ ok, capabilities, programs,
  errors, diagnostics }`. `errors` is the bare-code list callers already
  compare; `diagnostics` adds one `{ code, line, column, suggest }` per refusal
  (when the compiler has the source), so the Guide can point at the form and
  offer the nearest real name. `action_kind` resolves an `app` action's kind,
  `tool_kind` a guide tool's. `macro_source` (or `macros`) supplies a house
  macro library to merge ahead of the source's own `defmacro` forms.
- `capability_lang_macro_source()` → the checked-in house macro source
  (`perl/gb/macros.jawncode`, cached per process); `capability_lang_macros($text)`
  → `[ { name, params, desc } ]` for the prompt. An absent file is an empty
  library.
- `capability_lang_validate($ir)` → the surface/primitive, slot-reference and
  fingerprint checks.
- `capability_lang_effect($ir)`, `capability_lang_hash($ir)` → the inferred
  effect and the canonical SHA-256 pin (the same canonical-JSON rule as
  `agent_tool_hash`).
- `capability_lang_offer($irs, $surface, $controls)` → the offered names for one
  surface.
- `capability_lang_source(%opts)`, `capability_lang_run(%opts)` → source
  resolution and compile.
- `capability_lang_emit_app_action($row, %opts)`,
  `capability_lang_emit_guide_tool($tool, %opts)`,
  `capability_lang_emit_policy($row, %opts)` → one registry or policy entry as
  source; `%opts` carries the real `group` and the contract row.
- `capability_lang_golden_compile($app_rows, $guide_tools, %opts)` → emit,
  compile and diff the app-action and guide-tool registry.
- `capability_lang_golden_policy($policy_rows, %opts)` → the same for the five
  hand-written policy rows (a sibling, so the policy `page` does not collide with
  the `page` guide tool).
- `scripts/capability_compile.pl` → the developer CLI (`--file`, `--data`,
  `--setting`, `--surface`, `--level`, `--revealed`, `--json`; exit 0 compiled,
  1 error).

## The golden compile

`t/628-jawncode-golden.t` emits every registry entry, compiles the whole source,
and compares:

- 203 `@gb::app_actions` rows — name, effect vs `kind`, slot names vs `params`,
  **required** slots vs `required`, the parameter and required prose
  (`params`/`required` maps), write-confirm, `desc`, `route`, `method`,
  `returns`, `answers`, `cost`, `scope`, `permission`, the real voice
  `group` (`subs::voice_action_group`), and **speech presence**. The row's
  `speech` is a Perl coderef, so only presence is carried (one `(speech builtin)`
  marker), never the code.
- 99 `@gb::guide_tools` entries — name, slot names vs `args`, `desc`, the voice
  group (`subs::voice_verb_group`, skipped when it is the gate-only `always`),
  and effect vs the controller's read/write maps
  (`lib/JawnOS/Controller/manager_help.pm`). A tool in neither map is
  terminal/meta and its kind is not compared.
- the five policy rows from `help::capability_policy()`, through
  `capability_lang_golden_policy` — source, name, kind, `route`/`method` or
  `function`, parameter names, `returns`, `answers`, `scope`, `cost`, confirm
  presence, `permission`, and `desc`. Each is an atomic route/function
  capability with no `does` body.

It also spot-checks `power/plan`, `sound/set_target` and `market/add_item`
against `help::capability_contract`, and checks the emitted source round-trips
through the reader (one form per entry).

The Rust twin (`engine/crates/jawnql-jawncode`, slice 13) shares a golden
corpus with this compiler: `t/fixtures/jawnql-jawncode-golden.jawncode` +
`.canonical` cover the emitted-registry vocabulary — app/tool bodies,
`source`/`function` atomic policy forms (no `does`), `permission`, `applies`,
`speech` presence, plain and per-parameter `verify` (with `read_param`),
`example` clauses, and the Perl defaults (group `records`, surfaces
`guide/associate/script`, hyphen-to-underscore names). `t/jawnql-jawncode.t`
renders the Perl IR in the Rust canonical spelling (`CapabilityDef::
to_canonical`) and the crate's `golden_fixture_matches_shared_canonical` test
renders the same fixture in Rust; both must equal the `.canonical` lines.
The Perl caller supplies `action_kind`/`tool_kind` as `capability_lang_
golden_compile` does (effect inference stays a caller/policy decision); the
Rust compiler records the declared effect. The real emitted registries are
pinned the same way: `t/fixtures/jawnql-jawncode-emitted.canonical` holds
the Perl canonical IR for the four checked-in `perl/gb` registries (343
capabilities, compiled with the emitter's options) and the crate's
`emitted_registry_matches_shared_canonical` requires `compile_registry`
and `registry_index_rows` to match it line for line. When a source omits
`(effect …)` the Rust compiler takes Perl's default (an `app`/`tool` body
is a write without a kind callback, an atomic row is read); a declared
effect stays authoritative. Its canonical spelling sorts slots, does and
example arguments and verify variants/read_params by name as Perl's
name-keyed IR does. The tick cadence layer (`tick_enabled`,
`tick_cadence`, `tick_interval`, `tick_next`, `tick_due`) mirrors
`JawncodeTick.pm`'s pure scheduler helpers and shares
`t/fixtures/jawnql-jawncode-tick-cases.txt` (76 cases, generated from
the Perl subs with mocked settings and a fixed clock); the impure cron
entry point and its database readers stay with the Perl tick. Program
forms compile in Rust too: `ProgramDef`/`ProgramStep`/`ProgramArg` through
`compile_source`/`compile_programs` mirror `_cap_lang_compile_program`
(`let` result references, plain-call `fallback`/`optional`/`retry`
wrappers, effect least-upper-bound and fingerprint propagation), pinned by
`t/fixtures/jawnql-jawncode-programs.{jawncode,canonical}` (Perl and Rust
renders) and the crate's program tests. The same crate's closed VM runs
compiled programs through `Vm::run_program(program, caps, ctx)`: the
structured `when` gates the run, calls pass through the
`CapabilityHost`/`AllowList` gate, top-level `let` results bind into later
`$result` arguments, and `fallback`/`optional`/`retry` wrap plain calls.
Wiring the registry store/search into the slice 5/6 service (lookup
opcode + FTS rows), executing compiled program steps/read capabilities in
the service, and the Guide/voice one-call lookup there landed under
jobs 00000993/00001028/00001029/00001037/00001041/00001085 (see
`docs/jawnql.md` decision 24). **Slice 13 closeout (2026-12-31, job
00001099):** acceptance verified and the lookup row recorded in
`docs/jawnql-scorecard.md` (release one-call `lookup_best` over the
339-row emitted registry: 412 us/lookup, test-process peak RSS 8.0 MB;
the daemon-socket/durable program-step latency cells stay pending a
`jawnql-bench` slice-13 profile). The leaf-recent/hub-full capability-index
split named in decision 24 is follow-up job 00001102.

Structured `when`/`every` and the schedule VM are at parity too:
`Condition`/`Schedule` in the crate mirror `_cap_lang_condition` /
`_cap_lang_schedule` (closed vocabulary, same refusal names), and
`vm_condition_ok` / `schedule_next` / `vm_due` / `vm_plan` mirror
`JawncodeVm.pm` over a pure `VmContext` (epoch-ms instants, UTC unless the
caller overrides `minute`/`weekday`/`date` or sets `schedule_offset_secs`).
`t/fixtures/jawnql-jawncode-vm.{jawncode,canonical}` pins the structured
compile in both compilers, and `jawnql-jawncode-vm-cases.txt` pins
next/due/condition/plan behaviour (expectations generated by the Perl VM)
against both. The canonical interval spelling is `(hours N)` or
`(minutes N)` when the span divides, else the Rust-only `(ms N)` head,
which the Rust schedule parser accepts back.

The whole emitted registry compiles in Rust through
`compile_registry(sources)` / `registry_index_rows(sources)` (each source
compiled separately, macros do not leak across files; names are unique
within a file, with a few legitimate cross-surface repeats such as `say`
and `page`). That is the library API the `jawnqld` service calls; storing
and searching the rows remains slice 5/6 work.

The registry row shape is `CapabilityIndexRow` in the same crate (the
native twin of the `jawncode_index` compact row in `AgentTools.pm`):
`name`, `words` (space-joined), `desc`, `app` (the `does` app-prim's app,
empty for tool/atomic rows), `grp`, `surfaces`, `source_hash` (SHA-256 of
the capability's source form text, as the Perl row hashes its spec
source), `ir` (the canonical compiled form above), and `examples` (the
example utterance texts; their slot args ride inside `ir`).
`from_definition(def, source_text)` encodes a compiled capability;
`to_jdoc()` is the typed document the service will store, and
`to_json_line()` is the deterministic sorted-key JSONL spelling pinned
by `t/fixtures/jawnql-jawncode-index.{jawncode,jsonl}`. The
`name`/`words`/`desc`/`app`/`grp`/`surfaces` fields are exactly the
`jawncode_index_fts` columns, and `JawncodeFtsIndex` now indexes those values
natively (see the native-index wiring note below).

`CapabilityRegistry` is the in-process store behind that split: rows and
their compiled plans keyed by name (upsert replaces, the change-feed
shape), `search`/`search_terms` mirroring `jawncode_index_search`
(surface/app filters, limit clamped 1–50 with default 20, score
descending then name — weights from `_jawncode_row_score`: exact name 12,
name token 6, name substring 2, words token 5 else substring 2, desc
token 3 else 1, app exact 4 else boundary 2, group exact 2 else
boundary 1), and `lookup_best(query, surface)` returning the best hit
with its compiled plan in one call. Row serializers for the service
boundary: `to_jdoc()`, `to_json_line()`/`CapabilityRegistry::to_jsonl()`,
`to_fts_fields()` (the `jawncode_index_fts` columns, surfaces as compact
JSON text) and `search_text()` (the vector/FTS input text). Pinned by
`t/fixtures/jawnql-jawncode-registry.{jawncode,txt}`. Folding here is
lowercase + alphanumeric tokenization; the unicode61 mirror folds
diacritics at the service layer. Each row's folded text and
name/words/desc token sets are cached on insert and recomputed on an
upsert by name (job 00000834), so search/lookup_best does not re-fold or
rebuild tokens per query; crate tests pin the cached score to the
refolding scorer and identical results before and after an upsert.
Wiring the store/search into
`jawnql-service` (lookup opcode) and `jawnql-fts` is coordinated with
their owners and not done in this crate; the exact remainder is
named in `docs/jawnql.md` decision 24. The one-call lookup over the
whole emitted registry (339 rows) is pinned by
`whole_registry_lookup_best_returns_plan` in the crate tests.

**Native index and service wiring (job 00000993).** `jawnql-fts`
`JawncodeFtsIndex` persists the capability rows in the native
`jawncode_index_fts` retrieval index by capability name: `upsert_fields`
(the service-boundary document shape, built on `to_fts_fields()` and
`search_text()`), `apply_jsonl` for the emitter/change-feed JSONL spelling,
`apply_registry_sources` for the checked-in `perl/gb` sources that
`scripts/jawncode_emit_registry.pl` compiles, `remove` by name and
`folded_or_query` for natural-language lookup terms. `jawnql-service`
`JawncodeIndex` wires the registry to that index: `sync_native` /
`sync_native_with_vectors` / `native_index` persist `documents()`,
`apply_jsonl_native` and `remove_native` keep it in step with change-feed
rows, and `lookup_best_native` serves the Guide/voice one-call
best-capability-plus-plan lookup over the native index with surface/app/
vector filters; `CapabilityRegistry::hit` returns a row's compiled plan by
name. `jawnql-service` depends on `jawnql-fts` for that native index.
Pinned by the crate tests and `t/jawnql-jawncode.t`.

**Lookup opcode (job 00000723).** `jawnql-service` exposes the one-call
lookup on the wire: `Opcode::Jawncode = 15` carries the
`jawncode_wire` request `[u8 version=1][u8 op=1][u16 query_len][query][u8
flags][surface][app][f32 vector][u32 limit]` and reply `[u8 found]` or `[u8
1][name][i64 score][canonical plan IR][row ir]`. `ServiceHandler::jawncode`
has an `SVC_UNSUPPORTED` default, `PeerHandler` forwards it, the transport
client has `jawncode_lookup(request) -> Option<jawncode_wire::JawncodeLookupReply>`,
and both embedded handlers (`MemoryHandler`/`DurableHandler`) seed the registry
(`jawncode_add_source`/`jawncode_apply_jsonl`/`jawncode_remove`) and answer from
`lookup_best_native` over the native index. Malformed bodies (truncated,
unknown version/op/flags, trailing bytes) are refused with `SVC_BAD_FRAME` /
`SVC_UNSUPPORTED`. Pinned by `jawncode_wire::tests`, the embedded handler test
through `ServiceCore`, `t/jawnql-service.t`, and `docs/jawnql-service.md`; the
daemon still starts with an empty registry (persisted store wiring and the
Perl/AgentTools call sites remain).

**Change-feed registry persistence (job 00000723).** A `Commit` `Put` to
`jawncode_index` (key = capability name, value = the row's JSONL line) upserts
the registry and native `JawncodeFtsIndex`; a `Commit` `Delete` removes the
capability from both; each such commit rewrites the durable
`jawncode_index_meta` manifest row (`rows`) and `DurableHandler` rebuilds the
registry and native index from it on open, so the `Jawncode` lookup answers
identically after a reopen. `MemoryHandler` applies the same Put/Delete to its
in-memory registry. Pinned by the embedded handler tests (memory Put/Delete
and durable reopen persistence) and `t/jawnql-service.t`. The daemon CLI runs
the same lookup: `jawnqld jawncode --socket PATH --query TEXT [--surface S]
[--app A] [--limit N] [--json]` (exit 2 on a bad `--limit`, exit 0 with a
no-match line when nothing scores).

The same pipeline is pinned separately by
`scripts/jawncode_emit_registry.pl`: the checked-in
`perl/gb/app_actions.jawncode` is the input. It compiles to the canonical
document (`app`, `do`, capability `name`, the form's `source`) and the
boot-loadable data module. `--check` compares the document to
`t/fixtures/jawncode-app-actions.json`; `--module-out` writes
`perl/gb/app_actions_generated.pl`; `--module-check` compares it. `--source-out`
is the bootstrap/migration path that emits a source from
`@gb::app_actions_fallback`; the fallback rows remain the home of the speech
coderefs (merged at runtime) and the presence of an explicitly empty `required`
map. `t/642-jawncode-app-source.t` pins the source-to-data chain and proves the
authority: an edit to a form in a temporary source reaches a temporary module
while the fallback row still carries the old text.

The `agents_stop_coding` wording is the latest example: its words, desc, answers
and confirm say "stop the coding agent now" in `perl/gb/app_actions.jawncode`,
and the emitter wrote the new text into `t/fixtures/jawncode-app-actions.json`
and `perl/gb/app_actions_generated.pl`, with the fallback row in
`perl/gb/10_voice_actions_comms.pl` and the engine route catalog
`engine/crates/jawn-web-net/src/routes_generated.rs` kept in step.

The same run emits the guide tools and the policy rows. The guide-tool source
is the input too:

- guide tools: `perl/gb/guide_tools.jawncode` compiles to
  `perl/gb/guide_tools_generated.pl` (name, desc, args). `--tools-out` is the
  bootstrap/migration path from `@gb::guide_tools_fallback`; the fallback
  supplies the JSON `example`, the `planned` marker, and any argument example
  that is an array, hash, number or empty string (a slot form carries prose
  only). `--tools-check` compiles the source and compares its module to the
  checked-in one; `--tools-module-check` does the same explicitly.
- coding tools: `perl/gb/coding_tools.jawncode` compiles to
  `perl/gb/coding_tools_generated.pl` (name, desc, surfaces and the fallback's
  JSON example). The body is a `tool` marker, not an executor term: the Coding
  agent's prompt lists the verbs and its own executor runs them (the `job` verb
  also carries the `similar` and `overlaps` actions that rank duplicate jobs
  before a post and list colliding job pairs, plus the read actions `list` with
  `parent`/`roots`, `tree`, `children`, `ready` and `gate`). `--coding-out`
  bootstraps the source from `@gb::coding_tools_fallback`; `--coding-check` and
  `--coding-module-check` pin the source and the module (`t/1259`).
- policy: `--policy-out`/`--policy-check` pin
  `perl/gb/capability_policy.jawncode` (the five rows in
  `@CAPABILITY_POLICY_ORDER`); `--policy-module-out`/`--policy-module-check` pin
  `perl/gb/capability_policy_generated.pl` (the full rows, including the
  parameter prose the jawncode form does not carry).

The data modules keep each scalar's own type, so a string that merely looks
numeric (`"180"`, `"20"`) stays a string and a number literal (`0`) stays a
number.

`--guard` is the one read-only check that catches an unregenerated source: it
compiles both checked-in sources, compares the app document to the fixture, and
compares the app, guide-tool and policy data modules. A stale artifact exits 1
and prints the regenerate command
(`--out t/fixtures/jawncode-app-actions.json --module-out --tools-module-out --policy-module-out`).
The Coding agent runs it after editing a declaration, and `t/735` pins the guard
and its refusal of a write option.

### The runtime flip

`perl/gb/14_app_actions_registry.pl` runs after the last hand-written part. It
reads `perl/gb/app_actions_generated.pl` (data only: `app`, `do`, `kind`,
`method`, `route`, `params`, `required`, `confirm`, `desc`, and a `speaks`
marker), merges the speech coderefs from `%gb::app_action_speech` by `app/do`,
and assigns `@gb::app_actions`. That module is the compiled
`perl/gb/app_actions.jawncode`; the hand-written rows are the equivalence
reference and the fallback when the generated file is absent. Speech is code, so
it is never serialized; the coderefs stay in `perl/gb/03` and `09..13`, so a
checkout that has not run the emitter still boots.
`t/631-jawncode-registry-flip.t` compares the built registry to the fallback row
by row, pins 203 rows, and refuses a stale or mutated module; a stale fixture or
module fails `--check`/`--module-check`.

The guide tools and the policy use the same shape. `perl/gb/03` reads
`perl/gb/guide_tools_generated.pl` and assigns `@gb::guide_tools`; the generated
module is compiled from `perl/gb/guide_tools.jawncode`, with
`@gb::guide_tools_fallback` as the bootstrap/merge source for `example`,
`planned` and non-prose argument examples. The voice group stays
`subs::voice_verb_group(name)`. `help::capability_policy` reads
`perl/gb/capability_policy_generated.pl` and keeps `%CAPABILITY_POLICY` as the
fallback and emitter source. `t/639` and `t/640` compare each flipped array to
its generated source, pin the counts (99 tools, five policy rows), and refuse a
stale or mutated source or module.

The app-action source is now the emitter's input. `perl/gb/app_actions.jawncode`
carries all 199 forms with the real contract row, the real voice group, the
parameter prose and the required-field prose, and the data module is compiled
from it. `--source-out` still bootstraps from the fallback rows (a migration
path); the hand-written rows remain the equivalence reference and the home of
the speech coderefs. `t/642` pins the source-to-data chain and an edit reaching
the module.

The exercise found two real compiler bugs: `read` has effect rank `0`, and the
declared-effect check used a truthiness test, so every explicit `:read` was
rejected; and the bare `required` slot marker was only read as a list head, so
every required slot was silently optional. Both are fixed, with regressions in
`t/627`.

The whole registry now round-trips. A few fields still cannot be carried whole,
and the compare is explicit about it: `speech` is code, so the IR pins that a row
speaks, not what it says; a guide tool's JSON `example`, its `planned` marker and
any non-prose argument example stay in the fallback; and a policy row's boolean
`confirm` is not a sentence, while its parameter descriptions are prose the
atomic policy form does not carry, so that compare keeps confirm presence and the
slot names only. Those are the exact remainder, not an unexamined gap.

## How it plugs into `agent_tools`

The language does not replace the holding table; it becomes the authoring form
that decides `binding` vs `patch`:

1. The Guide proposes a `define-capability` form (or a `program`).
2. The compiler expands it. If every term is an allowed primitive for the
   declared surface, the compiled record is a **definition-class** proposal (a
   declared app action with no source is the special `binding` case): a Guide
   request activates it automatically, no Coding agent, no repo.
3. If it needs a primitive the executor does not have, it is a **patch-class**
   proposal: today's `request_tool` path.

`spec_hash` / `base_commit` pinning slots onto `capability_lang_hash`.

The `definition` kind now carries steps 1-2: `request_tool` builds a candidate
source (or takes the Guide's own `source` argument), `agent_tool_definition_validate`
compiles and checks it, and a Guide-requested definition activates into
`__president/agent_definitions` automatically (a person-written or person-
proposed one still waits for approve and merge). A merged definition is listed only on the
surfaces it declares, and its executor is landed: `guide_verb_execute`
recompiles the source, refuses drift, binds the model's args to the definition's
slots, maps the compiled terms to action objects, and runs them through
`_guide_program_execute` (ordered steps, per-step gates, one whole-list
confirmation, first-failure stop). `compute` runs through the closed
expression evaluator in `lib/JawnOS/Domain/Compute.pm` (`compute_eval`);
`compute` and `run-command` need the fingerprint unlock; a definition is offered
only on the surfaces it declares.

## Staged path

| Step | State |
|---|---|
| Reader, macro expander, IR, effect inference, fingerprint mark, validator, hash, file/data/setting source, projection, CLI, tests | **landed** |
| Golden compile of `@guide_tools` + `@gb::app_actions` against the contract | **landed** (`t/628`) |
| Carry `desc`/`route`/`method`/`returns`/`answers`/`cost`/`scope`/`permission`/`group`/`required` | **landed** |
| Carry speech presence and the five policy rows as atomic `route`/`function` capabilities | **landed** (`t/628`) |
| Programs: one utterance, several ordered contexts | **landed** |
| Programs carry `let` result bindings and `fallback`/`optional`/`retry` steps, with effect and fingerprint recursing through a wrapper | **landed**: compiler/IR and prompt facts (`t/652`), the executor half (`t/653`), and the compiler-to-executor path (`t/654`) |
| Voice/Guide emits a program; the executor runs the steps in order, holds writes once, stops at the first failure | **landed** (`t/629`) |
| Generate one registry (`@gb::app_actions`) from jawncode, keeping `t/587`/`t/628` as the pin | **landed**: generator + fixture pin (`scripts/jawncode_emit_registry.pl`, `t/fixtures/jawncode-app-actions.json`, `t/630`) |
| Runtime reads the registry from jawncode (the flip), keeping the emitted forms identical | **landed**: generated module + loader (`perl/gb/app_actions_generated.pl`, `perl/gb/14_app_actions_registry.pl`), equivalence and count pinned by `t/631`; the hand-written rows remain the equivalence reference and the home of the speech coderefs |
| Generate the guide tools from jawncode and read them at boot | **landed**: generated module + source (`perl/gb/guide_tools_generated.pl`, `perl/gb/guide_tools.jawncode`), flipped in `perl/gb/03`, equivalence and count pinned by `t/639`; `@gb::guide_tools_fallback` remains the bootstrap/merge source |
| Generate the five policy rows from jawncode and read them at run time | **landed**: generated module + source (`perl/gb/capability_policy_generated.pl`, `perl/gb/capability_policy.jawncode`), read by `help::capability_policy`, equivalence and order pinned by `t/640`; `%CAPABILITY_POLICY` remains the source |
| Read `perl/gb/app_actions.jawncode` (and `guide_tools.jawncode`) as the emitter's input, not just a pin | **landed**: the emitter compiles the checked-in source for the fixture and both data modules; `--source-out`/`--tools-out` are bootstrap-only, and the fallback supplies only speech, `example`/`planned`/`peer` and non-prose argument examples (`t/642`, `t/639`) |
| Closed term VM for conditions and schedules (automation and control-surface bindings) | **landed**: `when`/`every` compile to declarative IR, the pure VM is `lib/JawnOS/Domain/JawncodeVm.pm`, pinned by `t/634`; the scheduler entry point (`jawncode_vm_tick`, local clock, `last_run` claim, `scripts/jawncode_tick.pl`) is `lib/JawnOS/Domain/JawncodeTick.pm`, pinned by `t/636`; the opt-in cadence (`jawncode_tick_tick` on the slow loop, Configure -> System switch/cadence, dispatcher + minion lock) is pinned by `t/637` |
| `request_tool` emits definitions; the compiler chooses binding vs patch; the Guide may instantiate macros (new-macro authoring stays behind the patch/fingerprint gate) | **landed**: `request_tool` takes a jawncode `source` and the compiler chooses `definition` vs `patch` (`t/633`); a source may instantiate the checked-in house macros (`perl/gb/macros.jawncode`) and the Guide's prompt lists them; a source that declares its own macro is refused as `macro_authoring_requires_fingerprint` without the unlock and takes the patch path (`t/627`, `t/632`) |
| Slot schema (`range`/`one-of`/`default` and a checked type), `example` forms, and line/column diagnostics with suggestions | **landed** (`t/651`) |
| A merged definition executes by name: slots bind, terms map to actions, gates/confirmation/stop are the program's, fingerprint gates compute/run-command | **landed** (`t/633`) |
| `compute` is real: a closed expression evaluator behind the fingerprint gate, listed only on its declared surfaces | **landed** (`t/635`) |
| Peer allow-list derives from the compiled `peer` surface, and the eight built-in guide tools from a per-row `peer` registry flag the emitter carries (the compiler still keeps `tool` off `peer`) | **landed** (`t/641`) |
| The peer rail runs an approved binding by name through the same closed executor as the Guide, so the prompt's binding list and the verb gate agree | **landed** (`t/643`) |

## Tests

- `t/627-capability-language.t` — the reader, expansion (including a macro
  declared after use and an explicit `:read`, and a docstring beside the
  template), slot references (including a required slot), the `tool` primitive,
  atomic route/function capabilities (with the `source`/`function`/`speech`
  clauses and the `batch` cost), effect inference, the fingerprint mark,
  validation, hashing, both sources, projection, the CLI, a stacked four-step
  program with its missing-argument and unknown-capability refusals, and the
  house macro library: instantiation through `macro_source`, the unknown
  primitive without it, and the `duplicate_macro` refusal.
- `t/628-jawncode-golden.t` — the golden compile of all 220 registry entries,
  including the carried contract fields, speech presence and the real voice
  group, plus the golden policy compile of the five hand-written rows.
- `t/629-jawncode-program-execute.t` — a program is one request with ordered
  steps; each step keeps its own gate; a write program is held once as a whole;
  a resume runs it; a failed step stops the rest; a write step is refused at
  `answers`; a nested program is refused; the prompt offers the verb.
- `t/630-jawncode-emit.t` — the generator emits one record per
  `@gb::app_actions` row, the canonical document is stable across two runs, the
  pinned fixture matches (`--check` exits 0), and a mutated copy is refused
  (`--check` exits 1).
- `t/631-jawncode-registry-flip.t` — `@gb::app_actions` is built from the
  generated module, carries the hand-written speech coderefs, and is identical
  to the fallback in count (203), order and every field; `--module-check` passes
  on the checked-in module and refuses a mutated copy.
- `t/639-jawncode-guide-tools-flip.t` — `@gb::guide_tools` is built from
  `perl/gb/guide_tools_generated.pl` and is identical to
  `@gb::guide_tools_fallback` in count (99), order, name, args, desc, example,
  planned and the `peer` flag; the checked-in `perl/gb/guide_tools.jawncode`
  parses and compiles to one capability per tool; `--tools-check` and
  `--tools-module-check` pass and refuse a mutated copy of either.
- `t/640-jawncode-policy-flip.t` — `help::capability_policy` reads
  `perl/gb/capability_policy_generated.pl` and every row matches
  `%help::CAPABILITY_POLICY` in order and field by field; the accessor returns
  copies; the checked-in `perl/gb/capability_policy.jawncode` parses and
  compiles to one capability per row; `--policy-check` and
  `--policy-module-check` pass and refuse a mutated copy of either.
- `t/633-agent-tools-definition-execute.t` — a merged definition is listed with
  its slots, runs by name in order, binds slots, refuses a missing/unknown arg,
  applies the surface and voice gates, holds a write list once, needs the
  fingerprint for compute/run-command (and evaluates compute once unlocked),
  refuses drift, and `request_tool` with a source creates a definition; the
  guide and voice prompts share the HOUSE MACROS block.
- `t/634-jawncode-vm.t` — `when`/`every` compile to declarative IR (including a
  program's clauses); a fixed clock checks every condition; every-day,
  every-weekday, interval and one-off next instants (including a Friday-to-Monday
  rollover); due with and without `last_run`; the plan's newest/most-specific
  order; and the compile-time refusal of malformed or unknown conditions and
  schedules.
- `t/635-jawncode-compute.t` — `compute_eval` arithmetic and precedence,
  comparisons and booleans, `true`/`false` literals, `and`/`or` short-circuit
  (both directions, including a skipped branch that still fails to parse),
  string concatenation, division/modulo by zero, identifier/call and type
  refusals, the input cap, the fingerprint gate around a compute definition,
  and surface-filtered definition listing (the voice shares the Guide's
  definitions, including a guide-only one; a peer definition needs `:peer`).
- `t/636-jawncode-tick.t` — the scheduler tick on a fixed house clock: a daily
  09:00 is local (not UTC), a due item fires once and the claim skips the next
  tick, a not-due item is skipped, a write runs with `resume`, a compute item
  needs the fingerprint, a failed step stops the list, a required slot with no
  argument is reported, a malformed schedule is never fired, and a program's
  schedule is read from the program record.
- `t/637-jawncode-tick-cadence.t` — the opt-in cadence: off by default, the
  interval/due/next logic, dispatcher-only, the minion lock, the slow-loop hook,
  the Configure switch/cadence and JS, and the help-topic line.
- `t/641-peer-surface.t` — the peer allow-list is the guide tools whose registry
  row carries `peer` (exactly the eight `remote_command_execute` runs) plus the
  compiled definitions that declare `peer` plus approved bindings plus learned
  verbs; the prompt offers exactly that set and the verb gate accepts exactly it
  (a guide tool without the flag, a guide-only definition and a voice-only
  definition are refused). The projection reads the registry flag because the
  compiler still emits guide tools without a `peer` surface. It also pins
  `voice_command_parse` as a free-target on/off fast lane and checks the voice
  allow-list keeps no second literal.
- `t/643-peer-binding.t` — an approved binding is part of the peer surface: the
  prompt offers it, the gate accepts it, and the peer runs its closed primitive
  (a merged `app` binding reaches the app bridge, a `say` binding speaks). A
  binding outside the active set is neither offered nor accepted. A compiled
  peer definition and a learned verb still run, and the prompt's offered set
  equals the gate's accepted set.
- `t/651-jawncode-contract.t` — the contract: slot types, `range`, `one-of`,
  `default`, and `example`; an out-of-range example and program literal are
  refused by name; a typo in a type, a slot clause or a primitive returns a
  line/column diagnostic and the nearest real name; the example is part of the
  reviewed hash; and the prompt carries the schema and the grounded example.
- `t/652-jawncode-let-fallback-compile.t` - `let` result bindings and
  `fallback`/`optional`/`retry` compile to the documented IR shapes; effect and
  fingerprint recurse through a wrapper; an unknown result, a `let` inside a
  wrapper, a nested wrapper, a bad retry count and an unknown capability or bad
  argument inside a wrapper are refused; and the prompt still offers a wrapped
  step's unbound slots.
- `t/653-jawncode-let-fallback-execute.t` - the executor: a `bind` result
  fills a later `{result=>...}` or `{result=>...,field=>...}` argument; a
  fallback runs the alternate only when the primary fails; an optional swallows
  a failure; a retry runs up to N attempts; a wrapper containing a write is held
  once as a whole and runs on resume.
- `t/654-jawncode-let-fallback-e2e.t` - the compiler and executor agree: a
  source program with a `let`, a result reference, an optional and a fallback
  compiles to the documented IR and runs through the definition executor, with
  the let speech filling a later app argument and the fallback alternate running
  only after the primary fails.
- `t/91` checks the `%DOMAIN_MODULE` registration; `t/99` checks every file is
  claimed.

**Lazy domain guards (2027-01-01, job 00001233 wave 2).** `lib/JawnOS/Domain/GuideFacts.pm` now asks `subs::provides($name)` instead of `defined &subs::name` for `install_dir`, `datalog_eval`, `datalog_read` and `datalog_explain`: a Domain Loader name is lazy, so `defined &` never triggers AUTOLOAD and the fact derive returned `datalog_missing` in a fresh worker.
