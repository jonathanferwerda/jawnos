# Guide learning: thumbs, the turn ledger, and the learned connection

The Guide already has the feedback loop the person asked for. This page records
what is built, how it learns without a training job, and what the next layer is.

## The signal

- The 👍/👎 under every Guide answer is `public/js/manager/help.js:284-314`. It
  posts the question, the answer, the topic and the server's turn uuid to
  `POST /manager/help/feedback` (`lib/JawnOS/Controller/manager_help.pm:224`).
- `guide_turn_verdict` writes `guide_turn.verdict` (`1` good, `0` bad) and
  `verdict_at` (`lib/JawnOS/Domain/Guide.pm:984`). The row is the exact turn, not
  a copy of the words.
- The browser executor reports what happened to a write through
  `POST /manager/help/outcome`: `guide_turn.outcome`, `action_ok`, `action_app`
  and `action_result_uuid` (`Guide.pm:997-1012`). A thumbs-up on a turn whose
  outcome is `failed` or `undone` is not a success. `unverified` is different: it
  says the read-back could not confirm the write, so a thumbs-up can still make it
  a lesson (the state may have settled after the read).
- An app write or page action the executor read back as changed records
  `outcome = 'verified'` (`POST /manager/help/verb`,
  `lib/JawnOS/Controller/manager_help.pm`). That is a success even without a
  thumbs-up; a verified turn that also carries a thumbs-down is still not a
  success.
- A **terminal read** is its own read-back: the query ran and its observation is
  the answer. A successful terminal read is labelled `verified` too, on the
  server path and when the browser shows it, so the safe reads that fill most of
  the ledger count as proven turns without waiting for a rating. A fast
  server-side read (`money`) and a cache hit are labelled the same way. A named
  machine's play is different: the peer reads its own player back, and only that
  answer is `verified`; a reply that was lost or a player that had not started is
  `unverified`, never a blind success. The Guide window and the associate also
  ask for that turn again when the browser loses its answer, so a command that
  ran is not reported as unreachable.
- Outcomes only strengthen within one turn. A `verified` or `confirmed` row, and
  a `failed` or `undone` row, is never replaced by a later weak `ran` report from
  a second client callback (the browser used to post `ran` after a read-back had
  already proved the write, and again when it showed a read answer). Each step of
  a run has its own turn uuid, so a genuine retry is still a new row.
- The ledger is `guide_turn` (`database/schema.sql:657`), one row per answer,
  syncs like the other tables, prunes after `guide_ledger_days` (90 by default),
  and redacts `action_args` before it stores them. The `person` column holds the
  speaker's person id - the session's `person_uuid`, or the person a paired
  device resolves to (a voice turn uses its `chip_id`) - so a turn can be
  attributed without storing a name, a secret or a credential.

## Ephemeral turns (private unlock)

A private answer while the fingerprint lock is open is **ephemeral**: it is
stored only in `guide_ephemeral` cache rows (`lib/JawnOS/Domain/GuidePrivate.pm`),
keyed by device and conversation, expiring with the ordinary `media_unlock`
grant (whose window is `me/activity_timeout`). No `guide_turn` row is opened,
so `guide_memory_note` never folds it, `guide_turn_lessons` never mines it,
and neither answer cache (`guide_answer` on either surface) stores it. The
prompt builders include it only while `private_reachable_now() &&
private_revealed(device)`; the moment that gate shuts - inactivity expiry or
`private_relock` - the rows are purged lazily, and the Help window purges the
marked bubbles from the visible thread on the same relock push.

The ask flow is the existing padlock: a locked private verb (or a locked
answer carrying `needs_fingerprint => 1`) starts one 30-second episode and a
`padlock_request` for mode `private` to the asking device. Attempts are
counted from the biometric flow's own failure rows (`padlock_bio_fail`,
manager_security2) plus explicit failure notes. Five counted failures or the
30-second deadline answer exactly "Locked.". Continuation is the honest
two-step on both surfaces: the ask ends that run, and the next turn after
unlocking proceeds with the pending question carried in ephemeral context.
Audit and completion reads read the ledger, so ephemeral turns are simply
absent there - by design, not a gap.

Contract for answer modules: locked => `{ ok, speech (names the fingerprint
need), needs_fingerprint => 1 }`; revealed => `{ ok, speech (data),
ephemeral => 1 }`. Folders already follows it; health/security answers join
the private-verb set in `GuidePrivate.pm` when they land.

## What learns from it

Three reads of the ledger are already wired into the Guide prompt:

- `guide_turn_lessons` (`Guide.pm:1105`) appends a bounded block of earlier
  **answers that worked** for a similar question. It never reads a thumbs-down,
  a failed/undone turn, an error or `action_args`; an `unverified` turn is read only
  when the person also gave it a thumbs-up.
- `guide_turn_action_hint` (`Guide.pm:1338`) names the action that won for a
  similar question. With eight or more successful acting turns over at least
  two actions it trains the pure-Perl hashed perceptron (4096 buckets, eight
  epochs, deterministic LCG) and predicts; below that it falls back to a bounded
  weighted word-overlap memory (200 turns). Either way it emits the same one
  sentence and carries no earlier answer, error or argument.
- `guide_rule_candidates` (`Guide.pm:1599`) groups repeated question shapes with
  at least two good or two bad turns and suggests a rule; `guide_rule_remember`
  stores one only when the person or the Guide accepts it.

`help::actions_prompt` appends the action hint and then the lessons block
(`perl/help.pl:1115-1125`), after the tool list and the rules, so neither can
crowd out the vocabulary. The report over the same rows is
`perl scripts/guide_audit.pl` (no `--days`; it starts at the saved marker): its sections are volume (surface and
path, now keeping `voice_brain`, `intent`, `draft`, `cache`, `data`, `feel` and
`embedded` apart instead of folding them into `other`), speed, `== GUIDE TIMING`
(the request timer's stage breakdown by front door and route), quality (verdict,
outcome state including `asked`, `discarded`, `handoff` and a blank `missing`,
and action_ok), `== COMPLETION` (the completion/loop audit folded from
`guide_completion_audit.pl` on the same run), `== PERSONA` (the persona audit
folded from `persona_audit.pl` on the same run: turns, rated, liked, rate,
handoffs, persona name and active version, drift lines and dependency-phrase
neediness), `== LEGACY` (the retired-verb audit folded from
`guide_legacy_audit.pl`: retired verbs, total counted and any non-zero verb
count), what people ask (topics, verbs,
the per-app `apps` breakdown, repeats), the misses (`verify_miss` count
too), `== MEMORY / RECALL` (bare pronoun misses, explicit recall success,
choice rescues and their trend), the learned-signal rule candidates, and a
`== RELATED AUDITS` list of companion read-only commands (`guide_test.pl
--strict`, `data_plan_audit.pl --days N`, `qa/guide-replay/bench.pl --ledger`). It now tallies
`verified` and `unverified`
outcomes beside the other outcome states, so a write the executor read back is
visible even without a thumbs-up. Its cache line counts a turn that checked the
short answer cache and missed as well as a hit, so the rate has a real
denominator. The voice turn checks the same 30-second cache under its own
surface, person, device and conversation (`voice_answer_cache_check` in
`Ai.pm`), records the hit or miss on its `guide_turn` row, and keeps a terminal
read's answer for the next spoken repeat with the Guide's own key and TTL; a
successful write drops the entries as the screen's verb route does. The report
carries Pen's own answer-cache counter beside it (Pen has no turn ledger, so
that counter is not windowed). That counter is a map by machine, keyed by the
signatorial, so one machine's hits never inflate another's; the audit prints
this machine's share and lists each machine when more than one has counted,
and Configure -> System's answer-cache card shows the same per-machine line
beneath its headline, so the breakdown needs no terminal; Reset clears only the
local entry. The Guide's own line gets the same cut: the report's
`volume.cache_hit.by_device` groups the window's turns by the `guide_turn.device`
the turn recorded (a signatorial, or the device class when the turn had none
better), the audit lists that cut under the Guide line, local device first,
only when more than one device checked the cache, and the card draws it as its
own `Guide by machine:` line from the same banked report. Each entry carries a
`label` beside the raw `device`: `guide_audit_device_labels` maps the key
through the house's own machine table, so the local class reads as
`dev (computer)`, a class only one peer carries as `Phone (mobile)`, and a key
the house cannot place stays raw. The ordering stays on the raw key, and the
CLI prints the same labels.

## Audit marks

A bad turn can be marked with what was done about it, on its own `guide_turn`
row, so the next audit shows what is still open:

- `fix_state` — blank (open), `worked` (code has been worked on), or `corrected`
  (the call itself has been corrected).
- `fix_at` — epoch milliseconds of the last mark.
- `fix_note` — an optional short pointer (`file:line` or a commit), bounded and
  redacted the same way `guide_turn.error` is.

`subs::guide_turn_audit_mark($uuid, $state, $note)` writes the mark. From the
terminal:

```
perl scripts/guide_audit.pl --mark <turn-uuid>=worked --note "lib/JawnOS/Domain/Budget.pm:534"
perl scripts/guide_audit.pl --mark <turn-uuid>=corrected
perl scripts/guide_audit.pl --mark <turn-uuid>=open
```

The report names each miss's turn uuid and its fix state, sorts open and worked
misses ahead of corrected ones, counts them in `misses.fix` (`open` / `worked` /
`corrected`), and the semantic-pressure verdict counts only unresolved (not
corrected) misses. `--mark` updates that turn's fix mark; the report itself
only writes the audit marker setting described below.

## Audit marker

The audit saves when it was last performed in the house setting
`guide_audit_marker` (`__president`, device `all`) as epoch milliseconds.
`subs::guide_audit_marker()` reads it and `subs::guide_audit_marker_set($when)`
writes it; it rides the house-wide audit setting list in
`Domain/Name.pm` alongside the cadence and master switch.

A `guide_audit.pl` report with no window option starts at that marker when one
is saved, so earlier turns are not reviewed again; with no marker it keeps the
7-day default. `--days N` and `--since TIME` (epoch milliseconds or
`YYYY-MM-DD`) name a window explicitly and ignore the marker for that report.
Every successful report writes the marker to its own read time, and
`guide_audit_run` writes it beside the banked report; `--mark` updates only the
turn's fix mark. The JSON carries `since`, `since_source`
(`marker`/`days`/`since`/`default`), `marker_before` and `marker`, and the
human report prints the window start and audit marker.

**For agents:** run `guide_audit.pl` with no `--days` so the report starts at the
saved marker and only new turns are reviewed. Do not default to `--days 7`: that
ignores the marker and re-reviews turns already audited and fixed. The
2026-12-21 Guide audit was completed and its marker saved; the brightness,
named-play and open-app fixes it produced landed in v0.1.6724, so a later run
starts after them and must not redo those changes.

## Completion audit

The ledger also answers the harder question: did the Guide finish?
`perl scripts/guide_completion_audit.pl` is the read-only completion
and loop audit; `guide_audit.pl` runs it on the saved marker window, so an
ongoing agent audit uses that report rather than passing `--days 7`. It It flags a run that spent the six-action cap, repeated the same
failed action shape, retried after a success, staged the same write again on
the confirmation that should have run it, has no terminal `say`/`ask`/`done`,
or staged a write for an app with a remembered no-confirmation rule. It also
flags a completed-with-problems run whose question leaned on a bare pronoun
(`pronoun_failed`) or an explicit recall (`recall_failed`). A
`verified` or `confirmed` action ends a run successfully, so the audit does not
ask for a later `say`/`done`. `--json`
is the machine form and `--strict` exits 1 when a finding is present. The
flags, the JSON shape and the `action_args` redaction limit are
`docs/guide-completion-audit.md`. Configure → System runs it with the Guide
audit on the same cadence, and the Sys panel shows the summary counts and the
newest findings beside the speed and quality report. `guide_audit.pl` runs the
same completion audit as a sibling process and folds its report into its own
JSON and its `== COMPLETION` text block; the Guide audit's banked report uses
that embedded completion report instead of spawning the sibling a second time.

## The step budget

The Guide's acting loop stops after six browser steps
(`public/js/manager/help/02_converse_coding_wiring.js:264`). That guard is
deliberate; the learned hint is what keeps a question from spending those steps
guessing between `find`, `app` and a tool. A question such as "how much money do
I have available" should start on `money`, which answers from the Accounting
ledger in one step.

A bare play is a transport step, not a search. "Play music", "play something" or
"resume" with a track loaded means the Music app's own transport play
(`{"action":"app","app":"music","do":"transport","params":{"action":"play"}}`);
a bare "pause" or "stop" is the same transport with `pause` or `stop`.
`play_music` is only for a named track, artist, album, show or episode; a bare
query such as `music` would search the library for the word and reload the queue,
so the prompt and the fast path both refuse it. The local Guide and the voice
executor (`remote_command_execute`) do the same on the server: a generic query
reads the player state, resumes the loaded track through
`Manager::music_transport_local`, reads the state back up to four times at 0.25 s,
and says what is already playing or asks what to play when nothing is loaded.

A held write stops the loop with the confirmation question: `/manager/help/verb`
carries the `staged` marker (and `confirm`) beside the observation, so the next
turn is the person's yes instead of the model asking again. A verified action
stops the loop with the observation it read back. A repeated action is not run
twice in one request, whether the first attempt worked or failed. At the
six-step cap, and when the same action repeats, the loop concludes with the
last successful observation instead of declaring failure; a failed retry after
a success cannot erase it.

The clear-intent rule (`guide_turn_action_rule`, `Guide.pm:1437`) is what fixes
the money questions now, with no labels: "how much cash do I have" reads the
**cash account's** closing balance (not the runway's available figure), "what's
my balance" reads every account, and "the balance of libro chequing" or "how
much money is in the koho account" read that one account. It runs in
`/manager/help/act` before the learned fast path (which still needs eight
labelled turns), refuses a write-intent or a different money figure, and answers
in one `say` turn.

A money `balance` reads the budget's account activity at `rightNow()`
(`lib/JawnOS/Manager/Part29.pm:498`). The figure is the latest inventory anchor
plus every later movement up to that instant, the same sum as
`Manager::bank_ledger_balance`. Without the timestamp the route falls back to
the app's saved scope and `time_when`, which can be stale on the laptop and end
before the anchor, so the window reports 0.00; the 0.00 was the stale period,
not the anchor or the ledger. `net worth` passes the same instant so the
balance sheet's equity is read at now.

## Per-app confirmation

A remembered rule that names an app and says "without asking for
confirmation" waives the Confirmation Requirement for that app. The executor
checks `guide_rule_confirmation_waived` for the app action; for a program it
lifts the whole-list tick only when every write step is an app step whose own
app is waived, and a mixed or non-app step keeps it. Forgetting the rule
restores the tick. The completion audit above reads the same rules to flag a
write that was staged anyway (`waived_but_staged`).

## When the Guide needs a tool

The tool-request loop is not a learning loop; a no-code request the Guide files
activates automatically, while a patch is a request a person approves. Learning
here reads the turn ledger and changes the prompt; a request that needs **code**
cannot be taught, so it goes through the repo instead, and the Guide only starts
it:

- **The Guide asks how first.** `consult_coding` is the fallback before a patch:
  when the Guide does not know how the house does something, it asks the Coding
  agent, which uses the Coding agent's read-phase prompt and full read-only
  toolset - files, docs, the repository index, schema/routes/help, history,
  tests, locate, semantic and batched reads - and answers with the
  control/anchor or the code location. It writes nothing, files no row and
  refuses a batch that contains a write. The Guide then uses a control on the
  screen (a page action or a gesture) or, only when the answer shows the code
  must change, files a patch. It is offered to the Guide, its associate and the
  voice, filtered by the device's Voice controls.
- **The Guide asks.** Asked for an ability it does not have, the Guide files a
  request - the words the person used, the app, the expected effect, the
  parameters and why. A binding or a compiled no-code jawncode definition is
  activated automatically; a patch is filed as a proposal the Coding agent
  builds. It never claims a patch or ability exists before the result says so.
- **A plan is data, not code.** When the gap is only a phrasing over known
  tables, columns and the read-only money action - a correction such as "no, I
  meant in the last year" - the Guide proposes a **plan rule**
  (`request_tool kind=plan`): a closed word pattern (`all`/`any`/`none` plus
  slots), a typed `data` plan or `money` action, a `format` and example
  questions. A person approves then merges it into
  `__president/data_plan_rules`; `help::data_plan_question` and
  `help::money_spend_plan` consult the approved rules before their hard-coded
  phrases, so the new phrasing answers on the next turn with no deploy and no
  model retraining. A new primitive, table, column or write is refused as a plan
  and keeps the binding/definition/patch path. The Guide never approves, merges
  or runs a plan itself.
- **The Coding agent builds.** A person presses Build; the Coding agent writes
  the change and its test in a sandbox - a worktree, a fixture database, no live
  `database/jawnos.db`, no network and no secrets - under the existing step and
  purse caps. The row comes back *built*, or *quarantined* with the reason.
- **QA reviews.** Configure -> Plat -> QA shows the proposal with its test
  state, the file list and the test log. The person presses Approve or Reject.
- **Merge.** A person presses Merge on an approved row and names the device. In
  this version a patch merges on the machine serving the panel and every device
  pulls it on the next sync; a binding - only words tied to an action the house
  already declares - is saved as house data with no restart.

A binding or validated no-code definition requested by the Guide activates at
once; a patch runs nothing before both presses. The Guide and the Coding agent
can take a patch only as far as *tested*; neither can approve or merge a patch.
Code is never run from the table: a binding is read through a closed vocabulary,
and a patch is inert text until the normal verified apply writes it. The
contract and the guards are `docs/agent-tools.md`.

## Gestures: a control the Guide remembers

A gesture is the other half of that loop, and it is still a request a person
approves, not a training job. After the Guide operates a page control and the
screen changes, and only when the person asks it to remember that control, the
Guide files a **gesture** proposal with `request_tool kind=gesture`: the app, the
page action, the words, the surfaces and the risk. It does not propose a patch
for a control that is already on screen.

A thumbs-up does it without the ask: when a turn's action was a page press,
click, key, select, focus, hover or scroll, the thumbs offers that same control
as a gesture - the app and the action, `proposed` and waiting for approval. A
`fill` or `type` action is never captured, because typing a value is not a
control the Guide should press again.

A gesture needs no build, but it takes the same two presses as a binding: a
person approves it from `proposed`, then merges it, and merge appends it to the
synced `__president/agent_gestures` setting. From then on the Guide's prompt
lists it by name. When the person names it to the voice, the turn sends the same
action, or the same steps, to the last active screen as the `pageAgentRun`
console command, and `page_agent.js` performs it and checks that the state on
screen matches what the gesture expected; an ambiguous target, a destructive
control or a high-risk action is guarded rather than run blind. Nothing on the page changes until the
person approved and merged it, and the Guide can never merge its own gesture.

Two things narrow and widen that list. When the turn is scoped to an app - the
window in front - only that app's gestures are listed, so a Music gesture is not
offered on a Budget turn. A gesture may also carry `slots`: at most eight typed
values, each a string or a number. A page action's value can be `{slot:"percent"}`
instead of a literal, so one learned seek control takes a percentage; the Guide
lists the slot names, and a missing value is refused rather than guessed.

## Training mode: show it once

Use training when the Guide cannot do the task but the person can show it once.
Press **Watch me** in the Guide associate - its configuration menu, just above
**Staged** - or in the Help window: a yellow border
appears around the screen and a bar says "Watching — do the task, then press
Done." The page agent records the presses, keys and field changes - never a
password or a secret field - as one multi-step gesture. The gesture is scoped to
the window the person actually worked in, not the one in front when **Watch me**
was pressed, so a task shown in an app opened afterwards still belongs to that
window. A built-in app (one in the start menu's app list) keeps its own name;
an appointment window is scoped by its part of speech (the `pos` in its
settings): `appointment_service` covers every service appointment, while a
product or idea appointment is a different scope. A window with no pos is the
bare `appointment`, which matches any appointment window. Done
posts them to
`POST /manager/help/train` (`agent_tool_gesture_train`), which names the gesture
from the task words and files it as **proposed** with 1..20 steps. A **Test**
button then replays the recorded steps on the same window, so the person sees
the Guide do what it learned before approving it.

Nothing runs at that point: a person still approves it, then merges it in
Configure -> Plat -> QA, exactly like the one-control gesture above. A merged
step gesture replays in order on the screen it names, and a voice turn sends the
same steps to the last active screen.

## Why not PDL yet

PDL is a numerical array library, not a neural-network framework, and it is not
installed here (`perl -MPDL` fails) nor in the QA/installer package set. Adding
it would put a large C/Fortran build on every machine for a ledger that is still
small. The current layer is pure Perl, bounded and testable, and it now carries
a hashed perceptron; the same interface can grow an embedding index when the
volume justifies it.

`scripts/guide_audit.pl` already names the threshold: when misses accumulate or
the fast/funnel share is low, "consider semantic retrieval (embeddings/PDL)".
That is the point to add a numerical backend, not before. If PDL is added then,
it belongs behind `guide_turn_action_hint` (or a `guide_learn_*` module) so the
prompt and the tests do not change.

The measured answer - fixture accuracy, the live ledger's labelled-turn count and
a timed PDL install attempt - is in `docs/guide-learn-bench.md`.

The same 60-turn fixture was also run through sqlite-vec (TF-IDF/LSA and MiniLM
vectors) and a set of standard Python models: `docs/guide-learn-sqlite-vec.md`
and `docs/guide-learn-python.md`. Neither beat the pure-Perl perceptron under
leave-one-out by more than a turn or two, neither is worth a Python/PyTorch
sidecar at this label volume, and the live ledger still has zero successes to
train on. The gate is labelled turns, not the toolchain.

Synthetic paraphrases were the data-side experiment: `docs/guide-learn-distill.md`
asks a local generative model (or a deterministic template expander) for more
labelled questions over the same ten actions, validates every reply against the
closed vocabulary, and scores seed-only versus seed+synthetic training. On the
fixture it is a wash for the perceptron and the logistic router and a
four-question lift for the weighted memory, so it also stays an experiment until
the ledger has real labelled turns and a local model is installed.

The one GPU experiment worth trying at that point is a **router fine-tune**, not
a custom LLM: a LoRA adapter on a small open model that answers the single JSON
action, measured against the perceptron port on the same split.
`docs/guide-router-lora.md` and `qa/guide_router_lora_bench.py` hold the
harness; the baseline reproduces the Perl report (77.8% / 0.767 on the fixture).

That experiment has now been run on the laptop's CPU (its Iris Xe iGPU is not a
PyTorch XPU): a 360M-parameter LoRA ties the perceptron at 77.8% / 0.780 after
three epochs, at about a second per routing decision versus two milliseconds for
the whole perceptron run. The fine-tune is **shelved**; the harness stays for a
future GPU and a larger ledger.

## Next

1. **A confident fast path - built.** `guide_turn_action_fast`
   (`Guide.pm:1571`) reuses the hint's score and returns `{ action, params,
   score, margin }` only when the top action is a defaultable read (`money`
   available, `weather` now, `agenda` today, `brief`) or a labelled
   `play_music`, the score is at least 0.75 and the margin at least 0.25. The
   defaultable reads also require no write-intent word (add, create, set,
   delete, remove, pay, send, remind, open, play, stop, update, undo, buy,
   sell, confirm); `play_music` is the one exception, because `play` is that
   write word, so its own play predicate reads the request instead (item 4).
   The question must also ask for that
   default: for `money`, `available` reads the available figure, `cash` reads the
   cash account's balance, a named account reads that account's balance, and
   `balance` reads every account; now or current for `weather`, today for
   `agenda`; a spend/paid/net-worth, tomorrow/past or week question falls through
   to the model instead of taking the coarse default. `/manager/help/act` answers
   it before the model guard, so a learned read needs no selected model: `money`
   runs `Manager::guide_verb_execute` server-side and replies with the speech, the
   other actions go to the browser, and one `surface 'act'` / `path 'fast'` turn
   (`model 'learned'`) carries the thumbs. A write or an ambiguous intent is never
   fast-pathed. The label-free `guide_turn_action_rule` (`Guide.pm:1437`) runs
   before it and answers a clear money read now; the learned predicate stays
   dormant while the live ledger has zero labelled successes.
2. **A perceptron - built and dormant.** The benchmark's hashed perceptron is
   now `_guide_learn_*` in `Guide.pm`; the hint uses it once there are eight
   successful acting turns over two actions. The live ledger still has zero
   labelled successes, so the weighted memory and the clear-intent rule carry the
   work until the person rates turns. An embedding index is the next experiment
   when the rows and the misses justify matrix math; PDL is the natural backend
   at that point.
3. **Show the lesson.** If the person wants to see why the Guide chose a verb,
   the turn row already carries the action and the rating; a small disclosure
   under the answer is enough.
4. **Play is a labelled, verified fast path - built.** `play_music` now takes
   the confident fast path when a similar labelled success exists (a thumbs-up
   or a verified outcome): the
   ranked action must be exactly `play_music`, the score at least 0.75 and the
   margin at least 0.25. Its play predicate then reads a clear imperative
   play request - an optional polite prefix (`please`, `can you`, `i'd like
   to`, ...) followed by a play verb (`play`, `put on`, `listen to`, `watch`,
   `start`) - and carries the person's own remaining words as `query`, never an
   earlier answer. It strips trailing politeness, refuses an empty or
   meaningless query (`play music`, `play something`, `play it`), a
   transport/control (`pause`, `stop`, `next`, `volume`), or a second write
   intent (`... and remind me`), and the empty-query/control checks keep a real
   name intact. `play` stays a write-intent word for every other fast path, and
   the action still needs a similar labelled turn; semantic retrieval and PDL
   remain the next experiment when the ledger has enough rows.
5. **A plan registry for phrasing - built.** The two data planners now consult
   approved plan rules (`lib/JawnOS/Domain/DataPlanRegistry.pm`) before their
   hard-coded phrases, so a corrected phrasing over known tables, columns and
   the read-only money action is a person-approved data change rather than a
   deploy. `scripts/data_questions_eval.pl` proves the two rules answer with no
   model; `scripts/data_plan_audit.pl --days 7` is the read-only ledger of
   broken examples, conflicts, expiry, hits/misses and recent misses. A
   rule-driven turn records `rule:<name>` in `guide_turn.model`, so the ledger is
   the telemetry with no per-turn counter write; the Agent Tools card prompts
   when a rule's review date is due, and the audit reports it. The same change
   closes two live-history gaps: a model's symbolic bounds (`now`, `this year`,
   `since last christmas`) are resolved before the typed engine runs, and the
   clear volume shapes ("turn the volume up", "set the volume to 20%") are a
   deterministic intent rather than a guess at an app named volume. A
   thumbs-down on a model-path turn now files a proposed rule from the
   deterministic plan (`data_plan_propose_from_turn`, 30-day review), so the
   person's correction becomes a rule they can approve. The follow-up gaps are
   closed too: "how much time was that?" repeats the previous span,
   "since dinner ended" anchors to the appointment's stop, and relative seeks
   ("fast forward 2 minutes") use the player's own clock.

**Lazy domain guards (2027-01-01, job 00001233 wave 2).** `lib/JawnOS/Domain/Guide.pm` now asks `subs::provides($name)` instead of `eval { defined &subs::name }` for the jawncode index lookups: a Domain Loader name is lazy, so `defined &` never triggers AUTOLOAD and the lookup was skipped in a fresh worker.
