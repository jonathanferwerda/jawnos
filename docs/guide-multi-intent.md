# Multi-intent requests: split, work, join

Should one sentence carrying several asks be split into parts, worked separately,
and joined back — like subagents? The Guide already has the safe end of that
shape: the `program` action. This note says what `program` does today, what a
splitter/joiner would add, and where parallel work is safe.

## Today: one ordered program is the join

- The model answers one utterance with **one** `program` whose `steps` are
  ordinary action objects, in the person's order. The prompt rule is
  `perl/help.pl:4537`; each step is exactly what the model would reply on its own.
- The server executor is `_guide_program_execute` (`lib/JawnOS/Manager/Part29.pm:605`).
  It validates every step, flattens wrapper steps (`fallback`, `optional`,
  `retry`) for the device gate, then runs the list **sequentially**, feeding each
  step back through `guide_verb_execute` / `app_action_execute` so every step
  keeps its own voice, visibility and app gate.
- A program with **any write** is staged **once for the whole list**
  (`app_action_pending_store`, `kind => 'program'`). The person's one "yes"
  resumes the list; no step may ask for its own second confirmation.
- A step that fails stops the rest. The result is `{ ok => 0, failed_step => N,
  steps_done => [...], results => [...], error => 'Step N did not run: ...' }`
  and the client speaks that failure instead of the remaining steps.
- A read-only program runs immediately: no staging, no question, same order.

## Deterministic stacking

A line of clear commands is split before the model: `guide_command_split`
(`perl/help.pl`) separates on commas, semicolons and "then", and on "and" only
when the next words open a command (so "start and zup go" stays one start).
When every clause gets a deterministic plan, `guide_intent_plan` returns one
`program` of those steps in the person's order, and `_guide_program_execute`
stages and runs it as above. `voice_funnel_fast` declines a stacked line so one
fast resolver cannot claim the whole sentence and drop the other commands.
`guide_name_sounds` / `guide_name_phonetic` (`lib/JawnOS/Domain/Guide.pm`) let
an app name that speech-to-text heard in another spelling ("Anzuko", "ends up
go") still resolve when one appointment name is the clear sound-alike; a tie
stays unresolved.

This is already a split/join in the only place it matters — **the join is a
single ordered turn**. The split is the model's; the execution and the spoken
answer are the server's. The cost is that a slow step delays every step after it,
including independent reads.

## What a splitter/joiner would add

A second, cheap model pass could turn one utterance into an explicit plan:

```json
{ "subrequests": [
  { "id": "a", "text": "play some music",              "depends_on": [] },
  { "id": "b", "text": "remind me to call alex at five", "depends_on": [] }
] }
```

Then:

1. **Split** — the planner emits independent sub-requests as short texts, not
   executable actions. Each part is planned by the normal Guide turn, so a part
   that needs a follow-up question can still ask it.
2. **Work** — each part runs through the same executor it would alone. Parts
   with `depends_on` wait for their parent's bound result (the existing
   `{result: 'name'}` binding already does this inside a `program`).
3. **Join** — one joiner orders the results by the person's original order and
   speaks one answer, naming a part that failed and what did not run.

The splitter is the new risk: a model that mis-splits ("call alex at five" is one
intent, not "call alex" plus "at five") is worse than a model that emits one
program. Treat its output as a proposal with the same validation as `program`
steps, and fall back to a single turn when it is unsure.

## Parallelize only pure reads

- **Reads** (`find`, `agenda`, `weather`, `data`, an app `kind => 'read'`) touch
  no shared state. An independent set may run concurrently; the joiner restores
  the person's order. This is the only real latency win.
- **Writes** stay ordered and keep **one confirmation for the whole list**. Two
  writes in the same breath can depend on each other (create then promote, open
  then act), and a partial parallel write has no single answer to confirm. Run
  them sequentially, exactly as `program` does.
- **Mixed lists** are sequential end to end. A read may run before the write it
  feeds, but never beside it without a dependency check.

## Partial failure

Keep the current contract: stop at the first failed step, report `failed_step`
and `steps_done`. A parallel read set adds one rule — a failed read is reported
by its id, and reads that already succeeded are still spoken, in order, before
the failure. Never silently drop a part; the person asked for it.

## The subagent analogy and its costs

A splitter/joiner is subagents for a single utterance: a planner, independent
workers, a synthesizer. The analogy is useful, but the costs differ from a
general agent fleet:

| Cost | Why it bites here |
| --- | --- |
| **Shared state** | Writes touch one database and one confirmation slot. Two workers cannot each stage a write; the pending store holds one row per speaker. |
| **Confirmation** | The person confirms **once**. A second worker that asks would break the one-yes promise and could confirm a write the person never saw. |
| **Ordering** | The person said the asks in an order. Parallel reads may finish out of order; the joiner must restore the spoken order, not completion order. |
| **Latency** | A planner pass plus a joiner pass is two extra model calls per multi-intent turn. Only pure-read parallelism pays that back. |
| **Attribution** | One spoken answer must name which part failed. A bare "done" hides a half-finished request. |

## Recommendation

Keep `program` as the default and the fallback. Add a planner only if turns with
several independent **reads** are common enough to justify the extra model call:
split those reads, run them concurrently, join in the person's order. Leave
writes on the sequential, one-confirmation `program` path. The join is not a new
subsystem — it is the ordered program the Guide already runs, with the planner
allowed to widen only the read steps.

## Where the code lives

- Prompt rule: `perl/help.pl:4537` (`actions_prompt`).
- Executor: `_guide_program_execute`, `lib/JawnOS/Manager/Part29.pm:605`;
  routing from `guide_verb_execute`, same file.
- Staging and resume: `lib/JawnOS/Manager/Part29.pm` (`app_action_pending_store`)
  and the `kind => 'program'` branch in `_voice_brain_turn`
  (`lib/JawnOS/Domain/Ai.pm:2412`).
- Client: `helpDoAction` in `public/js/manager/help.js` and `assistantGuideStep`
  in `public/js/chunks/assistant.js` carry the single action per turn; the server
  owns the list.
- Test: `t/1229-multi-intent-program.t`.
