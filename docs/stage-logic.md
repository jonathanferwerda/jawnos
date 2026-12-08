# Stage logic: a specification and proof tool

`scripts/stage_logic.pl` restates Stage's mode/level decision table as facts and
rules for the house's shared bounded Datalog engine,
`lib/JawnOS/Domain/Datalog.pm`. It exists to **specify and prove** the
precedence, not to run it. Nothing in JawnOS loads the script, no service calls
it, and it needs no SWI-Prolog — only the same Perl that runs the manager.

The decision is owned by [the Prolog / logic question](affect-roadmap.md) in
`docs/affect-roadmap.md`, applied to Stage in
[§10.7 Declarative resolution](stage-roadmap.md#107-declarative-resolution-where-prolog-fits).
The short version: a logic layer earns its place as a design tool and a compiled
decision layer, never as a runtime dependency in the manager, an engine or the light
loop.

## Run it

From the repository root:

```sh
perl scripts/stage_logic.pl --check
perl scripts/stage_logic.pl --explain 'movie+action+night 25'
perl scripts/stage_logic.pl --explain 'silence blocked'
perl scripts/stage_logic.pl --check --budget 50000
```

`--check` runs every golden case and compares the derivation with
`JawnOS::Stage::Mode::stage_mode_resolve`. It prints one `ok` line per case and exits
**0** on agreement; on disagreement it prints a field-by-field diff and exits **1**.
`--explain` prints the input facts, the outcome and the proof tree for one case; the
case name may be given in full or as any unambiguous substring. `--budget` bounds the
engine's steps (default 20,000); exhaustion is an error, not a partial answer.

## The shared evaluator

The spec is data for `JawnOS::Domain::Datalog`, the same engine the Health
derivation uses (`lib/JawnOS/Domain/HealthLogic.pm`). The engine reads
`(fact ...)` and `(rule ...)` with the jawncode reader, joins ground terms with a
per-predicate index, evaluates stratified negation dependency-first, and fails
closed on a step or fact budget. It has no function symbols, no `cut`, no
backtracking outside a rule body and no `eval` of rule text. Builtins are filters:
`lt le gt ge eq ne`, plus `within` as the only arithmetic-like form.

## Perl holds the numbers

The engine cannot add, subtract or take a minimum. Following the HealthLogic
pattern, the script computes every number in Perl and injects it as a ground fact
for the case:

| Injected fact | Meaning |
| --- | --- |
| `(base_val 30)` | the room/base floor, or the `base_volume` override |
| `(offset_val action 8)` | the content mode's additive offset (`zero, 0` when none) |
| `(summed 38)` | base + offset, computed once in Perl |
| `(night_cap 25)` | the context ceiling, when `late_night` is set |
| `(device_cap 35)` | the device ceiling (default 100) |

The program then only relates and compares them. It chooses the capped level with
`lt`/`ge` rules, chooses the final level by comparing `capped` with `device_cap`,
and derives `trace_*` facts from the same comparisons. `--explain` shows the
proof: for `movie+action+night 25`, `capped(25)` is derived from `night_cap(25)`
and `summed(38)`, and `final(25)` from `capped(25)` and `device_cap(100)`. No
arithmetic leaves Perl, and no number is hardcoded in a rule.

## The vocabulary comes from the role map

The mode vocabulary is not restated in the script. Facts are generated from
`JawnOS::Stage::Mode::stage_mode_definitions()` (plus any stored definitions the
case supplies) and from `stage_mode_key_role()`:

- `layer`, `volume`, `offset`, `cap` and `tone` are the roles the spec models.
  Each declared key becomes a fact of the matching predicate; a `tone` key becomes
  `(tone <mode> <key> <value>)` and its key appears in `stage_logic_outcome`'s
  `tone_keys`.
- `layer` facts drive the validation and precedence rules (`room`, `content`,
  `context`), so a new mode is a new fact set, not a new rule.
- A key with no declared role is an error. A role outside the five above fails
  closed with `stage_logic: key '...' has role '...', which the spec cannot
  model`, rather than being ignored.

**Adding a tone key is a one-place change:** add it to `%MODE_KEY_ROLES` in
`lib/JawnOS/Stage/Mode.pm`. It then validates as a stored definition key, is
copied into `values`, and reaches the spec's generated facts automatically. A
test localizes the role map to prove this (`t/737`, `t/743`); the shipped map stays
closed. A new *semantic* role (not `layer`/`volume`/`offset`/`cap`/`tone`) requires
a matching rule here in the same change, and the spec refuses to guess.

## Golden cases

| Case | Outcome |
| --- | --- |
| `default movie 30` | movie, 30 |
| `movie+action 38` | action, 38 |
| `movie+action+night 25` | action, 25 |
| `party+night 25` | party, 25 |
| `dialogue 34` | dialogue, 34 |
| `silence blocked` | blocked by safety/silence |
| `mute blocked` | blocked by safety/house_level |
| `call deferred` | deferred by policy/call_active |
| `unknown mode error` | error `unknown mode 'disco'` |
| `device cap 35` | action, 35 |
| `base override` | action, 30 (base 22 + action 8) |

Agreement covers `ok`, `mode`, `volume`, `blocked`, `deferred`, the error text, the
blocking layer/source, and the joined `trace` string. A diff names the field and both
answers.

## Relationship to `lib/JawnOS/Stage/Mode.pm`

`JawnOS::Stage::Mode` is the **compiled, shipped decision table**. It is the source of
truth for what a device receives; it reads no table, setting, network or engine.
`scripts/stage_logic.pl` is a second, declarative statement of the same rules on the
shared evaluator, and `--check` is the proof that the two agree.
`t/737-stage-modes.t` tests the compiled resolver, the role map and the new-tone-key
path directly; `t/743-stage-logic.t` runs the check and drives the spec through the
same new-key case.

If they disagree, treat it as a finding about one of the two, not as permission to
change the runtime. Fix the compiled table and its test (or the spec and its case) in
the same change; if the disagreement is about intended behaviour, take it to the
roadmap first.

## Boundary

- No SWI-Prolog, no Prolog runtime, in the manager, an engine, Docker, Termux,
  Android, Windows or the light loop. The evaluator is the shared
  `JawnOS::Domain::Datalog` module, run only by this development script.
- The script is development-only. It is not in `@manager_bundle_files`, is not loaded
  by a service, and does not read the database, the network or a config file.
- It is not a general Prolog: no cut, no `eval`, no dynamic predicates, no arithmetic
  in heads, no unbounded search. That is deliberate — the bounded shape is the point.

## Extending it

1. Add the fact or rule to `$RULES`, keeping one definition per line.
2. If the change needs a number, compute it in Perl and inject it as a fact; do not
   add arithmetic to the rules.
3. Add a case to `@CASES`, or extend an existing input, then run `--check`.
4. If the change is intended behaviour, make the same change in
   `lib/JawnOS/Stage/Mode.pm` and cover it in `t/737-stage-modes.t` first; the check
   will then hold the two together.
5. A new key goes in `%MODE_KEY_ROLES`; a new role also needs a fact shape and rule
   here, or the spec fails closed on purpose.
6. Keep the vocabulary closed: a new mode is a roadmap change, not a new atom.
7. Re-run `perl scripts/stage_logic.pl --check` and `perl t/743-stage-logic.t`.

## When to revisit the decision

Reopen the spec/runtime boundary only if one of the triggers in
`docs/affect-roadmap.md` fires: the prompt can no longer carry the facts a turn needs,
the projection gates drift again despite jawncode, or a plan needs search that the flat
program cannot express. Until then the script stays a proof tool and the manager stays
free of a logic runtime.
