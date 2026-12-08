# Stage logic: a specification and proof tool

`scripts/stage_logic.pl` is a small, bounded Datalog evaluator that restates Stage's
mode/level decision table as facts and rules. It exists to **specify and prove** the
precedence, not to run it. Nothing in JawnOS loads the script, no service calls it, and
it needs no SWI-Prolog — only the same Perl that runs the manager.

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
unification steps (default 20,000); exhaustion is an error, not a partial answer.

## Fact and rule shape

The program is a heredoc string in the script, read by a tiny reader:

```prolog
room_mode(movie).                         % a ground fact
room_base(movie, 30).
summed(V) :- base(B), offset(_, O), add(B, O, V).   % a rule
final(V) :- summed(V), not stop(_,_,_,_), not error(_,_).
```

- Terms are lowercase atoms and integers. Variables start with a capital (`V`) and
  are local to one clause; `_` is anonymous and fresh at each occurrence.
- `A :- B, C.` is a rule. `not p(...)` (or `\+ p(...)`) is stratified negation.
- Builtins constrain rather than enumerate: `eq`, `ne`, `lt`, `le`, `gt`, `ge`,
  `add`, `sub`, `min`, `max`, `isnum`. Inputs must be bound; an output may be a
  variable.
- Predicates are stratified before evaluation: positive cycles are allowed, a
  negative cycle is rejected as unstratifiable. A stratum never reads a negation from
  its own or a higher stratum, so the fixpoint is finite and order-independent.
- Negation is **existence** over the current fact set, which is why the policy facts
  must be fresh. In production the gate reads the live Silence/call/padlock state;
  the spec is only as good as the facts fed to it.

The program encodes the closed vocabulary, the room base, the content offset, the
night cap, the device ceiling, the safety/policy stops (silence, mute, call) and a
`final`/`trace_*` derivation. The `trace_*` facts are what let `--check` compare the
resolver's own reason chain, not just the final number.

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
`scripts/stage_logic.pl` is a second, declarative statement of the same rules, and
`--check` is the proof that the two agree. `t/737-stage-modes.t` tests the compiled
resolver directly; `t/743-stage-logic.t` runs the check.

If they disagree, treat it as a finding about one of the two, not as permission to
change the runtime. Fix the compiled table and its test (or the spec and its case) in
the same change; if the disagreement is about intended behaviour, take it to the
roadmap first.

## Boundary

- No SWI-Prolog, no Prolog runtime, in the manager, an engine, Docker, Termux,
  Android, Windows or the light loop. The evaluator is this script.
- The script is development-only. It is not in `@manager_bundle_files`, is not loaded
  by a service, and does not read the database, the network or a config file.
- It is not a general Prolog: no cut, no `eval`, no dynamic predicates, no arithmetic
  in heads, no unbounded search. That is deliberate — the bounded shape is the point.

## Extending it

1. Add the fact or rule to `$SPEC`, keeping one definition per line.
2. Add a case to `@CASES`, or extend an existing input, then run `--check`.
3. If the change is intended behaviour, make the same change in
   `lib/JawnOS/Stage/Mode.pm` and cover it in `t/737-stage-modes.t` first; the check
   will then hold the two together.
4. Keep the vocabulary closed: a new mode is a roadmap change, not a new atom.
5. Re-run `perl scripts/stage_logic.pl --check` and `perl t/743-stage-logic.t`.

## When to revisit the decision

Reopen the spec/runtime boundary only if one of the triggers in
`docs/affect-roadmap.md` fires: the prompt can no longer carry the facts a turn needs,
the projection gates drift again despite jawncode, or a plan needs search that the flat
program cannot express. Until then the script stays a proof tool and the manager stays
free of a logic runtime.
