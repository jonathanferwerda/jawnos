# Guide learning: thumbs, the turn ledger, and the learned connection

The Guide already has the feedback loop the person asked for. This page records
what is built, how it learns without a training job, and what the next layer is.

## The signal

- The 👍/👎 under every Guide answer is `public/js/manager/help.js:284-314`. It
  posts the question, the answer, the topic and the server's turn uuid to
  `POST /manager/help/feedback` (`lib/JawnOS/Controller/manager_help.pm:224`).
- `guide_turn_verdict` writes `guide_turn.verdict` (`1` good, `0` bad) and
  `verdict_at` (`lib/JawnOS/Domain/Guide.pm:979`). The row is the exact turn, not
  a copy of the words.
- The browser executor reports what happened to a write through
  `POST /manager/help/outcome`: `guide_turn.outcome`, `action_ok`, `action_app`
  and `action_result_uuid` (`Guide.pm:992-1029`). A thumbs-up on a turn whose
  outcome is `failed` or `undone` is not a success.
- The ledger is `guide_turn` (`database/schema.sql:614`), one row per answer,
  syncs like the other tables, prunes after `guide_ledger_days` (90 by default),
  and redacts `action_args` before it stores them.

## What learns from it

Three reads of the ledger are already wired into the Guide prompt:

- `guide_turn_lessons` (`Guide.pm:1100`) appends a bounded block of earlier
  **answers that worked** for a similar question. It never reads a thumbs-down,
  a failed/undone turn, an error or `action_args`.
- `guide_turn_action_hint` (added beside it) compares the words of the new
  question with the words of each successful **acting** turn, adds a bonus for a
  matching topic or window app, and names the action that won:
  `A similar request that worked used the action "money"; prefer it when it fits.`
  It is a bounded weighted memory (200 turns), not a prompt of every past answer,
  and it carries no earlier answer, error or argument.
- `guide_rule_candidates` (`Guide.pm:1166`) groups repeated question shapes with
  at least two good or two bad turns and suggests a rule; `guide_rule_remember`
  stores one only when the person or the Guide accepts it.

`help::actions_prompt` appends the action hint and then the lessons block
(`perl/help.pl:1115-1125`), after the tool list and the rules, so neither can
crowd out the vocabulary. The report over the same rows is
`perl scripts/guide_audit.pl --days 7`: volume, speed, verdict/outcome, misses,
repeats and the rule candidates.

## The step budget

The Guide's acting loop stops after six browser steps
(`public/js/manager/help/02_converse_coding_wiring.js:244`). That guard is
deliberate; the learned hint is what keeps a question from spending those steps
guessing between `find`, `app` and a tool. A question such as "how much money do
I have available" should start on `money`, which answers from the Accounting
ledger in one step.

## Why not PDL yet

PDL is a numerical array library, not a neural-network framework, and it is not
installed here (`perl -MPDL` fails) nor in the QA/installer package set. Adding
it would put a large C/Fortran build on every machine for a ledger that is still
small. The current layer is pure Perl, bounded and testable; the same interface
can grow a perceptron or an embedding index when the volume justifies it.

`scripts/guide_audit.pl` already names the threshold: when misses accumulate or
the fast/funnel share is low, "consider semantic retrieval (embeddings/PDL)".
That is the point to add a numerical backend, not before. If PDL is added then,
it belongs behind `guide_turn_action_hint` (or a `guide_learn_*` module) so the
prompt and the tests do not change.

## Next

1. **A confident fast path.** When the hint's score and margin are high and the
   action is a read with safe defaults (`money` available, `weather` now,
   `agenda` today), return it without calling the model. That is the quick
   response the feedback is meant to buy.
2. **A perceptron or an embedding index** over the same ledger when the rows and
   the misses justify matrix math; a PDL backend is the natural experiment at
   that point.
3. **Show the lesson.** If the person wants to see why the Guide chose a verb,
   the turn row already carries the action and the rating; a small disclosure
   under the answer is enough.
