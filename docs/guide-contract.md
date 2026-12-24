# The Guide's small contract

**Status:** built 2026-12-18. The typed Guide, its window associate and the
voice use the contract by default; the peer rail keeps its own list. The
executor still accepts every legacy action, so this is a new front door, not a
rewrite.

## The problem

The Guide grew roughly a hundred Guide verbs and almost two hundred app
actions. The audit's own words are that the failures are mostly **routing**
failures: which action to take, and with which slots. A model choosing one JSON
object from that surface spends its attention on the menu instead of the
person's request.

## The sixteen verbs

`lib/JawnOS/Domain/GuideContract.pm` defines one small surface: six core verbs,
six record verbs, the house verbs `stop` and `generate`, and the teaching verbs
`alias` and `unalias`.

| Verb | Shape | Runs |
|---|---|---|
| `answer` | `{"verb":"answer","text":"..."}` | `say`; the value first, then stop |
| `ask` | `{"verb":"ask","text":"..."}` | one clarifying question |
| `search` | `{"verb":"search","query":"..."}` | `find`; a thing by name or meaning, returned as what it found |
| `read` | `{"verb":"read","app":"budget","do":"account_balance"}` | a known app read action |
| `read` | `{"verb":"read","kind":"note","text":"..."}` | `records` over one record kind |
| `read` | `{"verb":"read","table":"appointments","metric":"count",...}` | the typed data read |
| `act` | `{"verb":"act","app":"market","do":"add_item","params":{...}}` | the app bridge; a write is staged |
| `act` | `{"verb":"act","do":"remind","text":"buy milk","when":"tomorrow at nine"}` | `remind`; a reminder, not a clock timer, alarm or repeat |
| `plan` | `{"verb":"plan","steps":[ ... ]}` | `program`, with each step normalized |
| `create` | `{"verb":"create","app":"meditate","title":"evening sit","when":"in 3 hours","type":"start","duration":"20 minutes"}` | a staged new appointment |
| `update` | `{"verb":"update","app":"email test","delay":"5 minutes"}` | a staged change to an existing appointment |
| `delete` | `{"verb":"delete","app":"email test","which":"upcoming"}` | a staged delete, named by `which` or `when` |
| `undo` | `{"verb":"undo"}` | reverses the last appointment change |
| `promote` | `{"verb":"promote"}` | saves the staged appointment proposal |
| `discard` | `{"verb":"discard"}` | drops the staged appointment proposal |
| `stop` | `{"verb":"stop","app":"email test","when":"in 10 minutes"}` | stops what the app has running; not staged |
| `generate` | `{"verb":"generate","kind":"image","prompt":"a red barn at dawn","app":"kitchen renovation"}` | makes an image, a sound or a video; not staged |
| `alias` | `{"verb":"alias","alias":"zzz","target":"sleep"}` | teaches a word for a thing |
| `unalias` | `{"verb":"unalias","alias":"zzz"}` | forgets a word the person taught |

`act` also has general shapes that need no app action: `open`, `close`,
`play_music`, `remind`, `open_url`, `browser` and `screen`. A reminder's `when` is the
person's own words, never an epoch.

`open_url` opens `url` (an http or https address; a bare host with a dot is made
https) in `browser` when named (including `jawnos-browse`, the JawnOS browser),
or the system browser, on the desktop, and through the phone's `open.url`
bridge on Android. `act` with `do: "browser"` works the JawnOS browser page:
`action` (or `op`) is `read`, `click`, `hover`, `fill`, `type`, `select`, `key`,
`scroll`, `back`, `forward`, `reload`, `search`, `open`, `sitemap`, `tabs`,
`switch_tab`, `new_tab`, `close_tab`, `wait_for`, `find`, `media` or
`download`. A click, hover,
fill, type or select takes `target` (a key such as `b3` or `f1` from the last
read, or a label matching exactly one control); fill and type take `text` (fill
replaces the value, type appends to it); select takes `text` as the option
label or value; key takes `key` (Enter, Escape, Tab, Space, an arrow, Home,
End, PageUp or PageDown) and optional `mods` (shift only; delete, backspace and
ctrl/alt/meta need the person's confirmation and are refused); search takes
`query`; open takes `url`; scroll takes `direction` and `amount`; sitemap takes
`site` (a domain such as `tubitv.com`) and `query` (a title): it reads the
public sitemap via `Web.pm`'s `web_sitemap_lookup` and opens the one exact
title/slug match, or names the closest matches when there is no exact match;
season and episode qualifiers (`season 1 episode 4`, `s1e4`) are left out of
the title match while the answer keeps the person's query; when the request
also names a season/episode (explicit fields, or the same title words) the
opened page then chooses that episode itself — a season list first, then at
most two scrolls for a long list — and `play` presses the page's play control,
all inside the one sitemap action; a successful lookup
is cached for 10 minutes, so a repeated title skips the sitemap walk; a clear
phrase such as "go to tubi and watch the red green show season 1 episode 4"
plans `browser` `sitemap` in the JawnOS browser through
`browser_sitemap_intent_plan`, mapping `tubi` to `tubitv.com` and carrying
`season`, `episode` and `play` from the person's words; `expect` may carry `url_contains`, `title_contains` or `text_contains`. The next turn
receives a `BROWSER PAGE` block with the page's title, URL, keyed controls
(including a select's options) and visible text, which stays volatile for that
turn and is never stored. A follow-up turn is a browser turn too when the
previous exchange worked the browser (`browser_transcript_asked`) or the
words are browsing words (`browser_question_asked`: episode/season, click,
scroll, watch/play a video, and the like), so "play episode 4" keeps both the
snapshot and the `browser` tool in the narrowed prompt. `open` also takes
`new_tab`; false reuses the current tab. `tabs` lists the tab strip (also in
every snapshot), `switch_tab`/`close_tab` take `target` (a listed tab number or
a unique title/address fragment; the last tab is not closable this way),
`new_tab` opens a blank tab or one at `url`, `wait_for` polls snapshots until
`text`/`url`/`title`/`label` conditions hold (`timeout` 1–60s, default 15;
the reply carries `found` and `waited_ms`), `find` counts matches of `query`
on the page and jumps to one (`next` for the following match), and `media`
takes `media_action` `play`, `pause`, `toggle`, `mute`, `unmute`,
`fullscreen`, `exit_fullscreen` or `seek` (seek takes `position` in seconds
or `percent`) on the page's first audio/video (snapshots
carry a `media` list), and `download` takes `url` or `target` with an
optional `filename`, saving to Downloads without the save dialog. The
snapshot walk now includes shadow-tree controls and same-origin frame
controls (cross-origin frames stay unreadable), puts in-viewport controls
first, and reports whether the browser window itself is focused.
A turn is routed to exactly one surface: `guide_browser_turn` in
`help.pl` decides it — explicit browser words win, then a focused browser
window, then weak browsing signals only when no WebUI window is in front
(an attached page/controls payload or a manager front app). The WebUI
`page` blocks are suppressed on a browser turn, and the `browser` tool is
not forced into the narrowed prompt on a WebUI turn; `prompt_tool_set`'s
fifth argument, when given, is that decision and stands. Destructive controls are refused, and a password or
file field is never filled. `screen` with `action: "read"`
returns the active screen's visible text and node ids. On the phone it uses the
Android accessibility service; on an X11 desktop it runs at the OS level through
`scripts/desktop_x11.pl` (xdotool/xprop window identity and geometry, ImageMagick
capture and tesseract OCR lines with node boxes) and falls back to
`scripts/accessibility_linux.pl` (AT-SPI2) when X11 is unavailable. `screen` with
`action: "click"` (target is a node id from the read, or on the desktop a short
description such as "the picture from Joe"), `set_text` (with `text`),
`scroll_forward`, `scroll_backward` (with an optional `amount` in wheel clicks;
default 3, and a percentage such as `200%` is accepted), `back`, `home` or
`recents` acts on that screen. A desktop click uses the OCR node box, the
matched OCR word/phrase box inside the line, or the Vision role on a screenshot
when the target is only described; scroll uses the X11 window centre and
`amount` wheel clicks, and typing/clicking are injected through
`perl/remote_input.pl` (xdotool on X11, dotool/ydotool on Wayland). On the X11
desktop `action` may also be `minimize`, `restore`, `activate` or
`close_window`: the target is an app name, class, window title or id, and
`that`/`this`/`it` means the active window. A screen action is a write and is
proposed for confirmation.

A JawnOS app's own window is the in-page window manager, reached through `act`
with `do: "window"`. `action` is `left`, `right`, `maximize`, `restore`,
`minimize`, `fullscreen`, `exit_fullscreen` or `activate`; `app` names the app
the person said, and is omitted or `that`/`this` for the window in front. It
normalizes to the legacy `{"action":"window","app":...,"do":...}` the client
runs (`windowHalfski`, `windowMaximizer`, `windowFullViewportEnter`). A name a
help topic or the front app places is the in-page window; any other name (zed,
chromium) stays the X11 `screen` path. `act` with `do: "video"` fills the screen
with the video the person is looking at (Gallery's viewer, an appointment's
details or Music): `action` is `fullscreen` or `exit_fullscreen`, normalizing to
`{"action":"video","do":...}`; "make the video full screen",
"put the video in full screen" and "fullscreen the video" reach it. The word
app or window picks the whole window ("put the music app in full screen");
"put music in full screen", "put video in full screen" and "fill the screen"
keep the Music player's own fullscreen action.

The record verbs are **top-level verbs, not `act` + `do`**, because the `do`
namespace already belongs to app actions: `notes/delete` is a real app action
(`perl/gb/app_actions.jawncode`), so `{"verb":"act","do":"delete"}` would
shadow it and "delete my note" would become an appointment delete. A verb
cannot collide with an app action. When `__president/guide_confirm` is `off`,
`create` and `update` save at once, so the prompt does not offer `promote` or
`discard`; a `delete` keeps its own Confirm tick (`guide_confirm_delete`) and
still stages.

`stop` and `generate` are top-level for the same reason, and also because
they are not app actions: `stop` ends the app's own running appointment and
`generate` makes media through the matching agent. `stop` takes `app` (a
missing app asks "Which app?"), and optional `when` (a length from now or a
clock time) and `title`; it acts at once and is never staged. `generate` takes
`kind` (`image`, `audio` or `video`) and a self-contained `prompt`, and an
optional `app` naming the appointment it belongs to; without an app the media
waits in the Camera pool. A missing kind or prompt asks for that one value;
the model usually hears image, sound or video, so the question appears only
when the words truly leave it out. Neither verb has a confirmation card.

`alias` and `unalias` are top-level for the same reason: teaching a word is a
normal sentence ("call it zzz", "zzz means sleep"), not an app action, and the
`do` namespace already belongs to app actions. `alias` carries `alias` (the
word exactly as the person said it) and `target` (the thing, in their words);
the controller stores it and answers in words, and the target is resolved like
any other name, so an ambiguous target is asked about downstream and never
guessed. `unalias` carries the word to forget. A missing word asks "What should
I call it?", a missing target asks `What does "zzz" mean?`, and a missing
`unalias` word asks "Which word should I forget?". Neither is staged.

A bare yes or no in the typed Guide answers a live appointment proposal
without a model turn: yes promotes it through the same path the Staged card
presses, and no discards it.  The `promote` and `discard` verbs remain for a
yes that carries another instruction ("yes, and play music") or for the person
who says "promote it"; a yes with a command on it is never read as a bare yes.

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
   built. The prompt asks this index (`memory => 1`) and shows a matched record
   as `read kind=note "title" (when)`, so a record question reads rather than
   searches; the app-action selection still skips records because a record is
   not an app.

The four sources count in different units — a lexical word-overlap sum (tens),
a semantic cosine (0–1), and the learned router's unbounded similarity sum — so
each is mapped into one 0–1 band before the sort. A read action on a read
question and a write action on a write question get the same small bonus the
semantic scope already uses. When the words name an app and that app has a
runnable action, the action is lifted just above the bare app hint: the top of a
three-line hint should be something the executor can run, not only its topic.
The bare hint stays just below, and `confidence` compares subjects (one score per
app, one per app-less kind), not the presentation order inside a subject. The
list is cached for a minute per worker; two calls in one turn (the prompt and the
app-action selection) pay one lookup.

The prompt asks for the sixteen verbs, then shows the candidates as a hint,
then the app-action block for the apps the turn may use. It never shows the
whole catalogue.

### Search, read or answer

`search` finds a thing by its name or meaning and returns what it found. It is
not the way to read a record: a question *about* a record — "when did I last
talk to someone", "what did we decide", "when is my next appointment" — is
`read` with a `kind`. The kinds are the six in the table above; the kind is
what the record is, not a word in the question, so an appointment with a clinic
is still an appointment. A named app's own read action (`email/search`,
`market/list`) is preferred over the general search when it plainly serves the
words.

`answer` explains what the house, an app or a project is or can do. `ask` is one
clarifying question when a required value is missing or the person's words name
something the house cannot place, including "which app should I use" when no
candidate or listed app fits. The prompt and the normalizer agree:
`guide_contract_normalize` drops `app` and `do` from a `search` object, so the
replay fixture refuses a `search` expectation that names them rather than
scoring a correct reply as a miss.

### The read shadow (evidence only)

`subs::guide_semantic_shadow` is a shadow, not a path the person sees. On the
`guide` surface it is scheduled on the request's `finish` event, after the
reply has gone out; the voice calls it after the spoken turn. It asks the same
candidate resolver for the top candidate that is a **read action with no
required slot** (the catalogue's `kind` wins over the semantic row's label), and
runs that one action through `Manager::app_action_execute`. The call carries no
`confirmed`, no `resume` and no `voice`, so a read runs and a write can never be
made by this path; the write-shaped question is refused before the executor.

It is silent on every miss: a non-read action, a required slot, a write-intent
question, a hidden/private/locked or not-applicable app, a surface other than
`guide` or `voice`, or any executor error all leave the normal reply and action
exactly as they were. The would-be answer and latency are written as a separate
`guide_turn` row with `path=semantic_shadow`, `action_app`, and an
`action_args` JSON carrying the app, do, score and success. The row carries no
outcome or verdict, and every prompt, lesson, learned-router, archive, audit and
replay reader skips that path, so the shadow cannot teach the house or change
the numbers the person's real turns produce.

The switch is `__president/guide_semantic_shadow`; it is on by default so the
slice collects evidence, and `off` stops it. The semantic query may embed the
question when the index has a model backend - that is retrieval, not a
generative model call.

Measured on the 2026-12-18 live ledger (7 days, 83 successful turns, the real
`nomic-embed-text` index): the shadow found a runnable read on **54/83 (65%)**
of successful turns, and its app agreed with the app the turn actually used on
**10/54 (19%)** of those. That is evidence against turning it on as the answer:
the selector reaches a read often, but not the read the person's turn used.

## What stays outside the contract

The executor still accepts these legacy verbs, but the typed Guide does not
offer them as contract verbs and the contract has no shape for them. Three are
final exclusions: `schedule`, `remote` and `page`. Each is outside for its own
reason:

- **`schedule`** is machinery. It finishes a clarification the model already
  asked for, carrying the token from the question and the person's clarified
  words; the person never says it, so the prompt has nothing to offer.
- **`remote`** is the peer rail. The typed Guide is not a remote-control
  surface; "tell the table to ..." belongs to the peer channel, which keeps
  its own prompt.
- **`page`** is not a person's command. A page-agent turn keeps the old prompt by
  design.

The legacy `screen_context` and `accessibility_action` names are also not
top-level contract verbs, but the typed Guide reaches the same screen tools
through `act` with `do: "screen"` (read normalizes to `screen_context`; the
actions normalize to `accessibility_action`). Likewise `window` and `video` are
reached through `act` with `do: "window"` or `do: "video"`, normalizing to the
client actions `{"action":"window",...}` and `{"action":"video",...}`.

The escalation path is not one of the sixteen verbs but is always offered in a
compact `FALLBACK VERBS` block when the live registry and the device's Voice
controls allow it: `capabilities` looks up a declared action, binding or learned
verb before the Guide says it cannot. A specific request is only matched when
the action carries its object words (a single generic word is not an ability),
and a miss or a loose match returns the plain refusal "I can't do that." - never
"I can do that" followed by a capability list; `consult_coding` asks the Coding agent
(read-only) for the value, control or code location; and `request_tool` files a
binding or no-code jawncode definition, or a patch the Coding agent builds, only
after the person agrees. A binding or validated no-code definition from the Guide
is activated automatically; a patch, gesture or plan is still only a proposal.
The fallback block and rules are on the typed Guide, its associate and the
voice. The data catalog in the contract prompt is appended only when the turn's
words are analytical (`_prompt_analytical`), so ordinary turns stay shorter.

Everything else the executor still accepts is the old surface kept for stored
actions, programs, bindings, gestures, learned verbs and the voice and peer
channels; it is not offered to the typed Guide's model.

## The rollback

`__president/guide_contract = off` puts the typed Guide and the voice back on
the old prompt with no code change. The default is on for `guide`, `associate`
and `voice`, and off for the peer rail. A page-agent turn (the Guide attached
to a form) keeps the old prompt and the old action block; the contract is not
mixed into it. On voice the device's Voice controls still filter the contract
shapes, the fallback block and app actions before the prompt is built, and the
hard gate still checks the normalized action before it runs. The voice contract
prompt also carries a short `VOICE LEGACY VERBS` block for the legacy verbs the
contract has no shape for but the voice still runs (`remote`, `schedule`,
`translate`, `translate_page`, `translate_languages`, `show_place`,
`open_gallery`, `lookup`, `remember_rule`, `forget_rule`, `close_windows`,
`window`, `video`, `handoff`, `where_when`); the same allow-list hides any the
device turns off.
The voice also shares the typed Guide's deterministic intent chain
(`help::guide_intent_plan`), data planner and definition/gesture visibility, so a
turn the panel settles without a model is claimed by the voice too; only the
device's Voice controls narrow it.

## Retiring the legacy verbs

Retiring the old surface is gradual: the executor keeps every legacy branch, and
stored actions, programs, bindings, gestures and learned verbs must keep working.
The first layer only **observes** the old top-level shapes the contract replaces.
`lib/JawnOS/Domain/GuideLegacy.pm` classifies a raw model action before
`guide_contract_normalize` runs:

- a contract object carries `verb`, so it is never a legacy shape and is never
  counted;
- a legacy top-level action is a hash with an `action` and no `verb`;
- an approved binding, definition, gesture or learned verb is also a top-level
  `action`, but its name is not in the retired list, so it passes untouched.

The retired list is curated, not "everything that is not a contract verb":

| Legacy actions | Contract verb |
|---|---|
| `say`, `done` | `answer` |
| `ask` | `ask` |
| `find`, `lookup` | `search` |
| `app`, `play_music`, `open_app`, `close_app` | `act` |
| `program` | `plan` |
| `records`, `recall`, `data`, `money`, `agenda`, `brief`, `where_when`, `measure`, `task`, `note`, `person`, `place`, `travel`, `media`, `weather` | `read` |

`create`, `update`, `delete`, `undo`, `promote`, `discard`, `stop`, `generate`,
`alias`, `unalias` and `remind` are listed as well. For ten of the eleven the
typed shape and the legacy action share a word, so the entry does not translate
— it observes whether the model still reaches for the untyped name; `stop` acts
at once rather than staging, and `alias`/`unalias` write before the executor
sees them, but the counter is about the shape, not the timing or the effect.
`remind` is the exception, shaped as `act` with `do: "remind"` since
v0.1.6429.

Three names are **not** listed in that table, and all three are final, because the
typed Guide will not offer them as contract choices: `schedule` (recurring
machinery, not a turn), `remote` (the peer rail speaks its own vocabulary) and
`page` (a page-agent turn keeps the old action block). The legacy
`screen_context`, `accessibility_action`, `window` and `video` names also stay
off that table: `act` with `do: "screen"`, `do: "window"` or `do: "video"`
shapes them to the contract. `capabilities`,
`consult_coding` and `request_tool` are the shared escalation path and appear in
the contract's `FALLBACK VERBS` block, not in the legacy retirement table.

### Modes

`__president/guide_legacy = allow|warn|refuse` sets one mode for the house. With
no value, the default is surface-specific:

| Surface | Default |
|---|---|
| `guide`, `associate` | `warn` |
| `voice`, `peer`, anything else | `allow` |

- **`warn`** (the default on the typed Guide and its associate) accepts the
  legacy action, increments a machine-local counter and logs one short line. The
  turn proceeds normally, so compatibility is preserved while the remaining
  legacy traffic is visible.
- **`allow`** accepts the action silently.
- **`refuse`** is a QA-only mode: it returns a short `say` and does not execute
  the action. It is never the default and is not a replacement rollback.

The counter is `__president/guide_legacy_counts`, a JSON object keyed by the
legacy action name, on this machine's own device row (never `all`, and not an
explicit sync write). It is bounded to the retired verbs and a ceiling, and a
broken or unreadable store is an empty counter: counting never fails a turn.

`scripts/guide_legacy_audit.pl` prints the retired list and the counter
(read-only, `--json` for machine form).

## Replay

`qa/guide-replay/bench.pl` scores the contract in two ways:

- **fixture** — synthetic questions with an expected verb/app/do. It checks
  normalization and candidate ranking; no model and no database.
- **ledger** — the last `--days` of `guide_turn`, read-only. It compares the
  contract candidates with the lexical baseline on the Guide's own successful
  turns, and counts the turns where a new top candidate would differ on a
  failed or repeated one. `action_args` is never read.

`qa/guide-replay/model_bench.pl` is the model-backed replay. It asks the same
question through the contract prompt and the legacy action prompt, gives both
the same app-action block, and scores the raw shape, the normalized
action/app/do, the terminal answer and latency. It reads the live settings and
database with `--root DIR` (or `--db PATH`) through a read-only handle; the
spend note, vault seed and log writers are stubbed. `--self-test` validates the
fixture and exercises the prompt builders and normalizer with no model call.

On the live ledger at 2026-12-18 (7 days, 176 turns, 83 successful), with the
real `nomic-embed-text` index, the contract had **coverage 83/83**, **top-1 app
33/43 (77%)** and **app hit 37/43 (86%)**; the lexical baseline was **top-1 app
32/43 (74%)**. Before the score band the same candidate resolver put the bare
lexical app first on every turn whose words matched a topic, so it never led
with a runnable action. The fixture scores **app top1 17/23, do top1 13/20**
(from 16/23 and 2/20); three of its six app misses name `meditate` or
`email test`, which are not in the catalogue and so cannot be ranked. The ledger
harness does not read `action_args`, so it scores apps only.

The ledger command below needs the local embedder for a model-backed index; the
live server reads the `mail/ollama_embed_url` setting, and the standalone harness
honours `JAWNOS_OLLAMA_EMBED_URL`:

On the 33-row typed model replay against the same live model, the contract
scored **shape 33/33, action 33/33, full 33/33** (app 22/22, do 18/18, plan 2/2,
mean 846 ms); the legacy prompt scored **full 23/33** in the same run (shape
33/33, action 24/33, app 19/22, do 15/18, plan 1/2).

The three house rows, `stop the email test in 10 minutes`, `make me an image of a red barn at dawn`
and the new `call the test lamp zzz`, matched on both prompts; the teaching row
answered `{"verb":"alias","alias":"zzz","target":"test lamp"}` through the
contract prompt and the same shape with `action` through the legacy prompt. In
this run the contract had no miss: `turn the volume down in the office`, which
missed in earlier runs with `sound/set_target`, chose `sound/set_volume` this
time. The model is nondeterministic, so a run may miss a row that another run
gets; the 33-row full count is the one run recorded here, not a guarantee.

The voice surface has its own 33-row replay (`--surface voice`, voice model
`glm-5.3-flash` with the role primary as fallback). Before the voice-only legacy
block was added it scored **shape 33/33, action 32/33, full 31/33** (mean 1,476
ms) against the legacy voice prompt's **full 19/33** (mean 2,535 ms); after the
block, a repeat run scored **full 29/33** (mean 1,741 ms) against **17/33**
(mean 2,776 ms). The model is nondeterministic, but the margin held in both
runs; the voice default is on because of that replay. The contract misses were
model choices (`sound/set_target` instead of `set_volume`, `ask` instead of
`answer`, and one legacy `capabilities` reply after the block), not
normalization misses.

```sh
perl -Ilib qa/guide-replay/bench.pl --self-test
perl -Ilib qa/guide-replay/bench.pl --fixture
JAWNOS_OLLAMA_EMBED_URL=http://127.0.0.1:11434/api/embed \
  perl -Ilib qa/guide-replay/bench.pl --ledger --db /path/to/jawnos.db --days 7 \
  --semantic-index ~/jawnos/run/semantic_index.json --embed
perl -Ilib qa/guide-replay/model_bench.pl --self-test
perl -Ilib qa/guide-replay/model_bench.pl --limit 2 --contract-only --root ~/jawnos
perl -Ilib qa/guide-replay/model_bench.pl --surface voice --all --root ~/jawnos
```

## Tests

- `t/1436-guide-contract.t` — the sixteen verbs, normalization (including a
  plan's steps, the six record verbs, the two house verbs and the two teaching
  verbs, with each missing word or target asking one short question), candidate
  ranking/caching, the candidate app list, the setting, the typed and voice prompts versus the legacy
  rollback, voice-control filtering of the contract shapes, its `guide_confirm`-off
  variant, and the memory tick's device gate.
- `t/1437-guide-replay.t` — the replay fixture (including a search expectation
  that names no app or do, the `stop` and `generate` rows, the `alias` row and
  the 34-row ceiling), both harness self-tests, and the fixture guard.
- `t/1438-guide-model-replay.t` — the model-backed replay's fixture, its
  `--self-test` (no model call), the fixture guard against a search with an
  app or do and against a row over the ceiling, and the read-only guarantees in
  `model_bench.pl`.
- `t/1439-guide-legacy.t` — the retired list and its verb mapping, the shape
  guard (contract objects, unlisted verbs and learned verbs are not legacy),
  the mode defaults and overrides, a counter that increments through a local
  setting store and survives a broken one, and the controller's guard ordering.
- `t/1440-guide-semantic-shadow.t` — the evidence-only read shadow: a read
  action with no required slot runs and logs its would-be answer and latency
  under `path=semantic_shadow`; a write action, a write-shaped question, a
  locked app, a missing required slot and an unsupported surface skip without
  executing or logging; the reply is unchanged; the evidence row carries no
  outcome or verdict; the prompt archive and `guide_turn_recent` skip it; and
  the Guide audit excludes its path.
- `t/91-domain-loader-qa.t` — the new `guide_contract_*`,
  `guide_legacy_*` and `memory_index_enabled` helpers are mapped in the loader.
- `t/2041-batch-plan.t` — the app-agnostic batch-plan registry, the built-in
  Budget handlers (`record_spend`, `pay_bill`, `record_payable`) and fake
  Studio/Marker registrations.
- `t/2043-guide-batch-plan.t` — the program executor's prepare/preview/confirm
  hook, an invalid batch refused before staging, the preview in the one
  confirmation, the Koho ledger rows in the screen-context summary, and the
  batch-plan prompt guidance.

## A step that fails inside a program

A program runs its steps in order after one confirmation. A step that fails is
named, and a failed read does not stop the steps after it. A failed write still
stops the program where it failed, exactly as before, keeping `failed_step`,
`steps_done` and `results` for existing callers. A failed read that carries a
`bind` stops too, because a later step may consume that value and the rest would
only add cascading errors.

The reason is that a read has no side effects, while a write may invalidate
everything after it. A plan like "play music at 30% volume in fullscreen" is
three steps; if fullscreen is refused, the person still wants the music at 30%.
The one confirmation still covers the whole list, so a partial run is not a
second proposal: it returns `ok` with `partial`, `failed` (the step index and
error for each failure), `steps_done` and `results`. Nothing is staged again.

The person hears the successes first, then one sentence per failure using the
step name the confirmation card showed, for example: "I could not play music:
that control is turned off for this device's voice." The speech never says the
list was done. When every step failed, nothing succeeded, so the run returns
`ok` false with the first error instead of a partial report.

## Batch-plan validation and preview

A program or `plan` is still the one confirmation path for several app writes:
the executor does not add a pending kind or a second confirmation. Before
`_guide_program_execute` flattens the steps, checks the device gates, detects
writes or stages anything, it calls `subs::batch_plan_prepare_steps($steps)`
when the app-agnostic engine is available (`lib/JawnOS/Domain/BatchPlan.pm`).
The engine is a registry keyed by app and action; an app registers a `normalize`
and `label` handler, and unhandled or non-app steps pass through untouched. The
built-in Budget handlers cover `record_spend`, `pay_bill` and `record_payable`,
and a new app (Studio, Marker, ...) only registers its own handler.

The call returns `{ ok => 1, steps => [...], entries => [...], preview => $text,
changed => 0|1 }` or `{ ok => 0, error => $msg }`. On success the normalized
`steps` are used for the rest of the program path, including the device gates,
write detection, pending payload and execution; the pending row keeps the
existing shape (`kind => 'program'`, `action => 'program'`, `steps => [...]`).
When a write is staged and `preview` has text, the one confirmation leads with
it: `I can plan: <preview>. Confirm that and I will run them in order.` Without
a preview the older step-label wording is kept. On failure the executor returns
`ok` false with the step error (and `failed_step` when it names one) and does not
stage or run anything.

The same hook lets the Guide resolve a narrative batch: `screen_context`
returns the active screen's visible text and node ids (the phone through the
Android accessibility service, the desktop through `scripts/accessibility_linux.pl`),
and for `ca.libro` and `ca.koho` packages the phone summary appends dated ledger rows with explicit signed amounts (bare `$` on
Koho is money out; `+$` is money in), while `accounting_query` reads the
house's own accounts and payables. The prompt tells the Guide to use those
reads for unknown account names, dates, fees or Pay Later amounts, and never to
invent an advance or fee amount from memory.

When the phone's accessibility check is holding waiting reconcile lines, the Guide
prompt lists the expense and income ones (account, date, timestamp, signed amount,
movement, description and any suggested app or vendor) and offers the budget
`record_spend` action even when no budget window is in front. The Guide records a
line only when the person's message clearly refers to that line (for example naming
a merchant in its description), so a sentence about a different, already-recorded
transaction records nothing; a waiting transfer line is not listed and keeps its own
card, since a transfer needs its counterpart leg rather than a category and vendor.
For a matched line the Guide records the named category as `app`, the named vendor as
`vendor`, the line's timestamp and a signed total. The record route settles the
matching `record_line` card only when the written row's movement also agrees, so a
wrong kind of row cannot clear the card; the recorded `app`/`vendor` feeds the
merchant memory for later lines.
