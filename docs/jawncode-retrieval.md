# Jawncode retrieval: what the prompt lists and what the tool searches

The prompt is sent on every Guide turn. A house may have approved thousands of
definitions, so the prompt cannot list them all. Retrieval is the answer: the
prompt carries the abilities that matter to *this* turn, and the `capabilities`
tool searches the rest on demand.

The allow-list is a separate question. `help::definition_verb_names` and
`help::live_verb_names` stay complete: a definition with a valid name is still
accepted by the executor even when the prompt did not list it. Retrieval only
narrows what the model is shown, never what it may run. `definition_verb_names`
reads the compact snapshot (name and `surfaces` only) when the index is loaded,
so the allow-list does not decode a full spec per definition, and falls back to
the approved rows when the snapshot is absent or empty.

## The prompt: app-scoped rows plus the top K

`help::_definition_prompt_selection($surface, $app, $match_text)` returns the
rows a turn lists:

1. **App-scoped rows first.** Every definition whose `app` is the app in front
   of the person is offered, because that is what the turn is about. The set is
   bounded by `$help::DEFINITION_PROMPT_K` (20; `$DEFINITION_PROMPT_TOP_K` is its
   older alias).
2. **The top K for the turn's words.** `help::_retrieval_terms($match_text)`
   reuses `help::capabilities_query_plan` (filler and action verbs are dropped),
   and `help::_retrieval_search($terms, $surface, $app, $limit)` returns the
   best-scoring rows. A name match outranks a body match, and a row scoped to
   the named app gets a bonus so it is not pushed out by a noisier match from
   another app. The app is a ranking signal, not a filter: the search is global,
   so an app's own rows and the top matches from other apps are both listed.
3. **A stable bounded subset when the turn names nothing.** With no object
   words, the tail is the first K rows by name instead of the whole shelf. A
   small house (at or under K) lists everything and gets no notice.

When the shown set is smaller than the house, the block carries one line:

> Only abilities matching this turn are listed; call capabilities with the object
> words to find another.

Bindings and gestures keep their own cap (`$help::ABILITY_PROMPT_CAP`); only the
definition block is retrieval-driven. `actions_prompt` passes its `$match_text`
into both `live_ability_lines` and `learned_tool_lines`, so the same turn words
choose the rows in both blocks.

## Recent definitions (the hot set)

A definition that just ran is likely to run again in the same conversation, so
retrieval keeps a small in-process hot set. When `_guide_definition_execute`
returns a run result (`ok`), `lib/JawnOS/Manager/Part29.pm` notes the name with
`help::retrieval_note_recent`. A held proposal has not run, so it is not noted.

- **Bounded.** `$help::RETRIEVAL_RECENT_MAX` is 10 names; a repeat moves to the
  front rather than duplicating. `help::retrieval_recent_names` reads the set and
  `help::retrieval_recent_clear` empties it (tests use both).
- **A ranking hint, never an allow-list.** `_retrieval_search` includes a recent
  row even when the turn's words do not match it, and keeps it ahead of the
  `$limit` cut so the prompt actually lists it. The allow-list is unchanged.
- **No extra scan.** The index path reads the snapshot's `by_name` map for the
  recent names; the fallback's candidate set is already every row.
- **In-process only.** The set lives in one worker, is never persisted or synced,
  and is cleared by a restart. It carries house-wide ability names, not person
  data.

`t/761-jawncode-perf-budget.t` proves a noted name is listed on a turn whose
words do not match it, that the set stays at 10, and that only a definition that
ran is noted.

## The index and the fallback

Two implementations produce the same compact row shape:

| Path | Source | When |
|---|---|---|
| Index (Stage 1) | `subs::jawncode_index_snapshot()` and `subs::jawncode_index_search($terms, { surface, app, limit })` | present and already loaded |
| Fallback | `subs::agent_tool_active_definitions()` (Stage 0 memoized) compacted by `help::_definition_row_compact` | no index, or the snapshot has no rows |

Inside the index path, `jawncode_index_search` takes the **union** of the
machine-local FTS5 mirror's names and the in-memory term map's rows (the mirror
is `bm25`-ordered and capped, but it only narrows: a partially stale mirror
cannot hide a row the map finds). Both feed the same compact rows and the same
scorer, so the result does not depend on the path (docs/jawncode-index.md). Text
is folded the way the mirror tokenizes it (lowercase, NFD, combining marks
stripped), so `cafe` and `café` agree. A missing or broken mirror just means the
term map, which is also the fallback when no `jawncode_index_*` function exists;
a cold snapshot read also heals an out-of-sync mirror.

`help::_jawncode_index_call` checks `defined &subs::<name>` before calling, so
an index that has not loaded is the fallback rather than an error; forcing the
module to load here would overwrite a caller that supplied its own
`agent_tool_active_definitions`. The call itself is wrapped in `eval`, so a
broken index also degrades gracefully. The index's `app` option is a hard
filter, so `_retrieval_search` asks for the global top K once and the named
app's rows once, then merges them. The fallback compacts the memoized array
once per array identity and reuses it, so a turn does not pay the compaction
twice; `help::_retrieval_rows($surface, $app)` is its public shape.

A compact row is `{ name, uuid, kind, surfaces, app, group, words, desc, slots,
source_hash, spec_hash, updated }` and carries no `source` or `compiled`. The
prompt renders it with `_definition_prompt_facts_compact` (argument names from
the slots, one line of `desc`/`words`) and `_definition_prompt_slot_specs`.
A full row keeps the richer `definition_prompt_facts`, including a program's
unbound slots and its grounded examples.

Visibility is the same rule as the executor's: a row is offered only on a
surface its compiled record declares. For a program, the compact `surfaces` is
the intersection across its steps, which is exactly the set
`help::definition_visible_on` accepts.

## The `capabilities` tool search

The Guide's `capabilities` read includes definitions beside app actions,
bindings, learned verbs and gestures. Its branch in
`lib/JawnOS/Manager/Part29.pm` calls
`help::_retrieval_search(\@terms, $surface, $want_app, 50)` — or
`help::_retrieval_rows($surface, $want_app)` for a plain "what can you do" —
then scores each row with the branch's own scorer so the result ranks beside the
other kinds. The caller's surface is used (`$opts->{surface}`, else `voice`,
else `guide`), so a voice or peer turn never sees a definition it cannot run.

A hit is one line `  name - desc` and the name is spoken in the summary, which
is the same shape the other kinds use. A miss keeps the short "I found nothing
specific" answer; it never repeats the catalogue.

## Measuring the two paths

`perl scripts/jawncode_bench.pl [--definitions N[,M,...]]` measures both paths at
each size (default `1000,10000,100000`) with the sample question
`start the griddle sausages cooking`:

| Path | What it sets up |
|---|---|
| `fallback` | `jawncode_index_snapshot`/`_search` answer `undef`; `agent_tool_active_definitions` returns N full rows |
| `index` | a compact snapshot with N rows; search returns only the matching row; `agent_tool_active_definitions` dies |

The script reports `calls / ms / lines / chars / retrieved` for
`live_ability_lines` and `learned_tool_lines` on each path. It is read-only and
exits 0. Representative run on this box (milliseconds are indicative, not a
contract):

| definitions | fallback live | fallback learned | index live | index learned |
|---:|---:|---:|---:|---:|
| 1,000 | 56 ms | 24 ms | 3 ms | 3 ms |
| 10,000 | 469 ms | 312 ms | 43 ms | 29 ms |
| 100,000 | 3,354 ms | 1,697 ms | 341 ms | 342 ms |

`lines` and `chars` stay flat as N grows — 6 lines / 553 chars for the live
block and 2 lines / 212 chars for the learned block on this question (the
matching row plus the header, notice and instructions). The fallback's cold cost
is the whole-shelf compaction and local scoring; the indexed path scans the
snapshot and trusts the search for the candidates.

## The performance budget

`t/761-jawncode-perf-budget.t` pins the bound at 100,000 compact rows. With the
sample question (no app-scoped row) both builders must stay within

- **lines:** app-scoped rows + `$DEFINITION_PROMPT_K` (20) + 10 lines of fixed
  scaffolding; a named app adds only its own rows to the same bound,
- **chars:** 6,000 characters per builder.

The test also asserts one global index search per builder, a bounded number of
snapshot reads, that the matching definition is present and a distant one is
absent, that the allow-list and `capabilities` still see the snapshot, and that
the fallback still answers when the index functions return `undef`. Wall-clock
is deliberately not asserted; the line/char bounds and the call counts are the
contract.

## Rules

- **The prompt is bounded.** App rows plus at most K retrieved rows, never the
  whole house.
- **The allow-list stays complete.** An exact-named definition still runs even
  when the prompt did not show it. Do not narrow `definition_verb_names` or
  `live_verb_names` to "fix" a large prompt.
- **One row shape.** The index and the fallback both produce compact rows; the
  prompt and the tool read the same fields.
- **The hot set is a hint.** Recently run names are promoted for ranking only;
  they never widen what may run and never persist.
- **The index is optional.** No `jawncode_index_*` is a supported state: the
  fallback scores the memoized definitions locally.
