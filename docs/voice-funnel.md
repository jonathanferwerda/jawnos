# The voice funnel

A spoken request should reach the whole app surface without handing the Guide every app and every tool on every turn. The funnel does that in four stages.

## The path

```
watch / t-deck / Guide / associate
              |
              v
   1. start/stop grammar          (existing, unchanged)
              |
              v
   2. fast resolvers              (weather now; history/visit next)
              |
              v
   3. help-topic matcher          (deterministic, from the help registry)
              |
       weak or tied?
              |
              v
   4. router agent                (one small model call, topic id only)
              |
              v
   scoped Guide prompt             (one topic's help, verbs and actions
              |                      filtered by the device's voice controls)
              v
   the existing action executor   (the controls refuse what the prompt omits)
```

The key point is that the Guide is not given a bigger catalogue as the house grows. It is given **one help topic** and the verbs that topic can actually use.

## 1. The existing fast path

`lib/JawnOS/Domain/Ai.pm:826` already recognises start/stop plus an app name. The funnel leaves that alone: a watch command that reaches it behaves exactly as before.

## 2. Fast resolvers

Some questions are better answered without a model:

- **Weather** — `voice_funnel_weather_answer` reads the same forecast as the Weather app (`lib/JawnOS/Domain/Weather.pm:1139`), using the current GPS fix, the home plate, or a saved place. It answers “now”, any day the app carries (the forecast is fourteen days), rain chance, high/low and wind. A past day or period reads `weather_history_archive_days` (`lib/JawnOS/Domain/WeatherHistory.pm`) — Open-Meteo's gridded archive, the same feed behind the rainfall chart — so “March 5”, “3 months ago” and “last summer” answer. A comparison (“compare this week to last year”, “was it warmer last year”) reads both ranges and states the difference.
- **History / visit** — `voice_funnel_history_answer` resolves the named person or place through `Manager::help_search`, reads only that app's appointments, and answers last (past only), first, next, a count, or a stop's duration. A start from the last twelve hours reads as “now”; an older lone start is the last time. A mail/chat verb ("message", "call", "email") is deliberately left to the model.
- **Person** — `voice_funnel_person_answer` answers who someone is, their phone or email, how you know them, and their birthday. It resolves the name with `guide_resolve_target`, reads the primary line from `contact_lines`, the relationship from the person app, and the birthday from `saved_birthday_ms`; an ambiguous name returns undef so the Guide asks.
- **Place** — `voice_funnel_place_answer` answers where you are (the nearest measured place), where you went today/yesterday/this or last week (the `continent` fixes collapsed by `travel_collapse_places`), and which place you visit most (past `stop` rows). Distance and a standalone nearest query are not built.
- **Note / task** — `voice_funnel_note_answer` searches `notes.text`, skips tombstones and gates each app; `voice_funnel_task_answer` reads open and due-today tasks from the per-app `tasks` settings, using the Tasks app's own rule for open and due. Both run before weather and history, so "what did I note about the weather" is a note.
- **Agenda** — `voice_funnel_agenda_answer` reads the visible appointments in a period (today, tomorrow, this week) or the next future row, groups a week by local day, and speaks each entry; hidden and private rows are skipped. It reads the synced `__president/agenda_types` setting, defaulting to `start`, `stop`, `record` and `command`; media, invoice, measure and note rows are not events.
- **Measure** — `voice_funnel_measure_answer` reads the person's own readings from the `measures` array the measuring app writes on their appointments: the last weigh-in and its date, the weight trend, the steps taken in a day or week, the step goal through `budget_calculator`, what was measured today, a named measure's newest value, and last night's sleep. A spoken name is matched to its recorded key through `app_measures` (`_voice_funnel_measure_key`); a question with no reading returns undef, so the Guide keeps the turn. It builds the same `help_measure` arguments the screen passes.
- **Recall** — `voice_recall_answer` (`lib/JawnOS/Domain/Recall.pm`) reads the appointment log and the people the house knows: what was being done at a moment, the longest or total time on an app, the friends a relationship setting names, who was seen in a period, who has not been seen, the last call or text, and who got the most time. It gates hidden apps and private rows, reads duration by size, and returns undef on a tie or an unresolved person/period, so the Guide keeps the turn.
- **Travel** — `voice_travel_answer` (`lib/JawnOS/Domain/TravelVoice.pm`) answers where you were at a named moment, how far you drove over a period, when you last left home, the nearest measured place, and the distance between a measured place and home. It reads the recorded fixes and the home plates; no home plate, no fixes or an ambiguous place returns undef.
- **Media** — `voice_media_answer` (`lib/JawnOS/Domain/MediaVoice.pm`) counts photos (optionally scoped to an album), names the last drawing, and plays the next episode. The next episode reads the queue from the music cache and the current track from the player cache the browser writes (`cache_set({app=>"music",context=>"player"})`); with no stored current track it declines rather than guessing.
- **Stage** — `voice_funnel_stage_answer` (`lib/JawnOS/Domain/VoiceFunnel.pm` `_voice_funnel_stage_params`) reads the stored Stage record through `guide_stage_answer`: the scene list and one scene's steps, the device registry and one device, the mode catalogue, the show cue lists ("what shows are there", "what is the band set show", "what cues are in the band set show") and this machine's runs. Running a scene or a show cue stays a command for the staged `stage/run_scene`, `stage/show_go` and `stage/show_back` actions, so the parser declines run/start and the neighbour lanes (house lights, music playback, travel, embedded boards).
- **Daily** — `voice_daily_answer` (`lib/JawnOS/Domain/DailyVoice.pm`) reads the world clock from the system IANA zone database, stages “add <person> as a friend” and “pay <bill>”, answers what was bought from a vendor in a period, finds the phone from its `signatorial` place fixes (or its last presence), and leaves the last-reply repeat to `voice_brain`. Every write still goes through the app's own route and its confirmation.
- **Find / stop** — the spoken Guide now has a `find` branch (`Manager::help_search`) and a `stop` branch (`voice_command_apply`). These were already server-side; the funnel exposes them to the wrist.

The Guide window and its associate call the same answers through
`GET /manager/help/weather`, `/history`, `/person`, `/whereabout`, `/note`,
`/task`, `/agenda`, `/measure`, `/recall`, `/travel` and `/media`, so a typed or
spoken request on a screen gets the same answer as the wrist.

A fast resolver returns `{ handled => 1, speech => '...' }`; `voice_brain` speaks it and never calls the model. Add the next one when a question has a reliable, cheap answer. Read parsers decline a command even when Whisper puts a short noise or vocative prefix before the verb (`HR. Put video in full screen`, `here John put video in full screen`), so the media or Guide video action owns the turn instead of a gallery or mail list (put video in full screen stays the player's picture; make the video full screen is the visible video). Every spoken or displayed Guide answer is also clipped by `subs::guide_reply_trim` at a sentence or clause boundary (about 320 characters), so no reply reads the database back at length.
The read path now also answers a person's age from the saved birthday, an average weight over a period, expired tasks and the next task renewal, and the day's sunrise and sunset. The warehouse journal and the store's sales read take a period, so what did I stock in today and how much did the store make this week are app actions over the same tables.

The funnel is on unless `__president/voice_funnel` is set to `off`; that is the escape hatch back to the old unscoped prompt.

## 3. The help-topic matcher

`lib/JawnOS/Domain/VoiceFunnel.pm` builds a catalogue from the same help registry the Help window reads (`help::catalogue`, `help::get`). Each entry carries the title, summary, first few body paragraphs, and any taught aliases (`guide_aka_read`).

Scoring is deliberately simple and inspectable:

- an app or title phrase in whole words;
- each app/title/summary/body word, with a small stemmer;
- everyday synonyms (`weigh` -> `weight`, `spend` -> `budget`, `mail` -> `email`, …).

Matching is **whole-word**, never a substring: “pen” must not fire inside “spend”.

## 4. The router agent

If the match is weak or tied, `voice_funnel_router` sends a compact catalogue (`id | title | summary`) to the small/fast Guide model and asks for one JSON object:

```json
{"id":"market","confidence":0.91}
```

The router never executes anything. It only chooses the topic the final Guide turn will read. That keeps the expensive/unreliable part small and makes the decision observable in the log.

## The scoped prompt

`voice_funnel_scope_for` builds:

- `help::briefing(topic)` — the hand-written page the person reads;
- `help::inventory(topic)` — the generated source files and on-screen controls;
- `voice_funnel_verbs(topic)` — seven common verbs plus only the app family's verbs;
- `voice_funnel_identity_prompt()` — who “me” is.

`voice_brain` passes that block to `help::actions_prompt($verbs, 0, $text, 1, 'voice', ..., $contract)`. The voice uses the Guide's sixteen-verb contract by default (`__president/guide_contract = off` rolls it back): the topic's `voice_funnel_verbs` is a hint, while the contract prompt carries the allowed contract verbs, the device's filtered app actions and every `help::binding_verb_names()` binding. The voice shares the typed Guide's abilities: the general `data` read, the same definitions and gestures (a guide-declared definition or gesture is offered to voice too), the same macro shelf and `consult_coding`. The device's voice controls are the only ceiling on top: every verb `voice_verb_allowed` refuses is dropped before the prompt is built, and the contract shapes are filtered from the same allow-list; `voice_funnel_prompt_block($scope, $controls, $text, $contract)` filters the app actions and capability rows. A live verb, an approved binding or a definition therefore cannot be hidden by a topic that happens not to list it, and the funnel's topic scope is a prompt hint, never a refusal on an app action; only the device can turn one off. The model's contract object is normalized with `guide_contract_normalize` before the voice branches run, exactly as the typed Guide does. A short `FALLBACK VERBS` block after the contract shapes offers the escalation path (`capabilities`, read-only `consult_coding`, and `request_tool` after the person agrees; a binding or no-code definition then activates automatically); a `VOICE LEGACY VERBS` block keeps the voice-only legacy verbs the contract does not shape (`remote`, `schedule`, translation, map/gallery, rule/window housekeeping, handoff, where-when) reachable; the same verb allow-list filters both blocks.

## The voice controls

A device's spoken turn is bounded by its own controls, stored under
`operator_door.__specs` in Embedded:

- `voice_level` — `answers` (reads only), `act` (reads, writes that still ask
  first, and media/window actions), or `full` (also system actions, remote
  machines and generation). A missing value is `full`.
- `voice_type_records`, `voice_type_apps`, `voice_type_media`,
  `voice_type_comms`, `voice_type_house`, `voice_type_system`,
  `voice_type_generate` and `voice_type_remote` — on/off per family. A missing
  value is on, so an old house keeps its old behaviour.

`subs::voice_controls_for($edt, $chip_id)` reads the row on every turn, so a
change in Embedded takes effect without a restart or a device push. Reads stay
open at every level. A learned verb and an approved binding are system actions,
so either needs `full` and `voice_type_system`; the general `data` read is in
the records family and stays a read.

The controls are enforced twice. The prompt is built from allowed verbs and app
actions only, so the model is never told about something it cannot run; and a
model that invents one is refused by `voice_brain`, `app_action_execute` and
`guide_verb_execute` through `voice_verb_allowed` / `voice_action_allowed`. A
voice turn has no page form of its own, but a `page` action is forwarded to the
screen's page agent (and a learned reading is sent as the same page action a
gesture uses), so a screen that has one attached still runs it. The `web_measure`
capability rows have no voice executor and stay out of the voice prompt.

## Turn order, cache and timeout

`voice_brain` runs the deterministic intents first: a held write, the funnel fast
answer, a rule, a feeling, the ledger plan and the same deterministic intent chain
the typed Guide uses (`help::guide_intent_plan`, plus the data planner, birthday,
speech-voice and misc-setting plans). A turn the panel can settle without a model
therefore does not fall back to the spoken model or the desktop's panel fallback.
The answer cache is checked after those and before the prompt is built, so a
repeated read answers without the registry reads, lesson queries, learned-hint
training or a model call. A deterministic plan runs with no configured model and
skips the prompt as well. The Guide's `window` and `video` actions are sent to
the active screen as console commands (`guideWindowAction`,
`guideVideoFullscreen`), the same way `close_windows` sends its close press. The spoken model call is bounded (20 s request, 12 s
inactivity) and the router call shorter (12 s / 8 s), so a stalled provider falls
back instead of holding the watch.

## A spoken conversation

A spoken turn is not one-shot. `subs::voice_conversation_for` keeps a five-minute
conversation window per speaker in the machine-local cache, keyed by `chip_id`
and otherwise by `edt`. `voice_brain` is a wrapper around `_voice_brain_turn`:
it resolves the conversation, then appends the recent `guide_turn` rows for it to
the prompt (`voice_conversation_prompt`), so a follow-up ("and tomorrow?") or an
answer to the Guide's own question is read in context. The next utterance still
has to be addressed to the house (the wake phrase, or the watch's Com button);
only the Guide window's Converse mode keeps its own microphone open.

"new topic", "start over" and "forget that" rotate the conversation key before
the turn is recorded, so the next thing said starts fresh. The whole utterance
must be the reset: "forget that rule" reaches the rule action and "start over
with the music" stays a media command. "What did I just ask" reads the newest
question from the same ledger and answers without a model.

## The lessons loop

`voice_brain` records every handled turn in `guide_turn` with `surface => 'voice'`
and `path => 'voice_brain'`. An action that landed is marked `verdict => 1`, so
`guide_turn_lessons` and `guide_turn_action_hint` teach from voice exactly as they
teach from the screen: the next prompt carries the related earlier answers; once
the ledger has enough successful acting turns, it also carries a hint naming the
verb that worked (`voice_lessons_prompt`). A plain read is recorded for the
conversation and the audit but is not marked good automatically, because a
weather answer that worked today must not be taught as a fact tomorrow. The
ledger syncs like the other tables; the conversation cache does not.

## The typed deck path

The T-Deck's Pen page offers a target:

- **Guide** sends the text to `/teletype/guide` as a voice turn. The route runs
  `voice_brain`, so a line inside the speaker's five-minute conversation window
  continues it and a line outside starts a fresh one; the answer comes back in the
  HTTP body.
- **Pen** sends it to `/teletype/pen` as an ordinary Pen conversation. Its room
  picker lists the Pen conversations from the `now_me`
  `__specs.pen.room_names` / `room_uuids` payload and sends the chosen
  `conversation_uuid`; with none, the house's default conversation takes the turn.

A typed Guide turn passes `$meta->{reply_sink}`, so the answer returns in the
HTTP body instead of only over BLE/WiFi. The card and the repeat store still
happen, so the same answer is visible on the last-touched screen and can be asked
for again.

## Identity

The person is `jon_ferwerda` (“Jonathan Ferwerda”; “Jon” is an alias). If `__president/voice_self` is set, that wins; otherwise the funnel finds the `people` row. `Manager::help_measure` now falls back to this self app when the old `me/my_name` row is absent, so “what do I weigh?” reaches the weight readings.

## Adding a resolver

A new **fast** resolver:

1. Add a `voice_funnel_*` function in `lib/JawnOS/Domain/VoiceFunnel.pm`.
2. Call it from `voice_funnel_fast` (or a new stage) and return `{ handled, speech }`.
3. Add the function name to the `JawnOS::Domain::VoiceFunnel` row in `lib/JawnOS/Domain/Loader.pm` (`t/91`).
4. Add a test to `t/483-voice-funnel.t`.

A new **Guide tool** (the long tail):

1. Declare it in one of the registry files: `perl/gb/03_engines_and_tools.pl`,
   `09_voice_actions_house.pl`, `10_voice_actions_comms.pl` or
   `11_voice_actions_system.pl`.
2. Add it to `voice_funnel_verbs` only when a voice branch can run it.
3. Add the branch in `voice_brain` (`lib/JawnOS/Domain/Ai.pm`).
4. Add it to the peer allow-list in `lib/JawnOS/Manager/Part28.pm` only if it must cross machines.
5. Add the browser executor in `public/js/manager/help.js` if the Guide window can use it.
6. Add a route/action if it needs a new HTTP surface (`lib/JawnOS/Routes/`, `lib/JawnOS/Controller/`, `t/58`).
7. Update the app's help topic (`perl/help/topics_*.pl`, `t/11`) in the same change.

A new **app action** (the bridge): add one entry to `@gb::app_actions` naming the
app, the `do`, the read/write kind, the method and the app's own literal route,
its parameter names, and a `speech` sub that turns the JSON result into a
sentence. No new route is needed if the app already answers JSON. The array is
declared across the files `perl/gb.pl` requires; put a new entry in the one that
matches the app's area (or in `03_engines_and_tools.pl` for a lone action):

- `perl/gb/03_engines_and_tools.pl` — the first actions (clock read, mail count,
  market, store, camera).
- `perl/gb/09_voice_actions_house.pl` — clock alarms and timers, tasks, money,
  warehouse, inventory, weather and the life reads.
- `perl/gb/10_voice_actions_comms.pl` — email send/search, SMS, phone, music.
  It also carries the coding-agent stop action, whose words, desc and confirm
  say "stop the coding agent now" (the hard stop ends the run at once); the
  capability source `perl/gb/app_actions.jawncode` carries the same wording and
  the emitter regenerates the generated rows.
- `perl/gb/11_voice_actions_system.pl` — power, notifications, packages, network,
  security, handbook, scan, studio, games, notes, search, ide, process monitor.
- `perl/gb/12_voice_actions_errand.pl` — market needs/wants, call screening, the
  clothesline and the house state.
- `perl/gb/13_voice_actions_media.pl` — music transport/queue/output, gallery
  sort/archive and the studio.

`t/484-app-action-bridge.t` reads the whole array; the family tests
(`t/495`, `t/496`, `t/497`, `t/585`, `t/586`) read only the keys their file
declares, and `t/587` derives the tier-3 contract from the whole array.

## The app-action bridge (first slice)

A scoped turn is now offered one more verb, `app`. It runs one declared action
of the app the turn was scoped to, through the app's own route, and speaks a
summary. The registry is `@gb::app_actions` in
`perl/gb/03_engines_and_tools.pl`:

- `clock` / `timers` (read) — `GET /manager/clock/state`: the running timers and
  the next alarm.
- `email` / `count` (read) — `GET /manager/mail/email/list`: the thread count in
  one folder.
- `market` / `add_item` (write) — `POST /manager/market/item_add`: `text`,
  `list`, `vendor`.
- `store` / `find` (read) — `GET /manager/store/register/items`: find items and
  prices by `search`.
- `store` / `orders` (read) — `GET /manager/store/register/state`: the open
  register orders and their total.
- `camera` / `photo` (write) — `POST /manager/camera/photo`: press the open
  Camera window's Take a photo button.
- `camera` / `video` (write) — `POST /manager/camera/video`: press its Record a
  video button.
- `budget` / `spend_summary` (read) — `GET /manager/budget/spend_summary`:
  spend over a period, optionally at one vendor.
- `budget` / `bills_due` (read) — `GET /manager/budget/bills_due`: the open
  payables and when they are due.
- `warehouse` / `low` (read) — `GET /manager/warehouse/low`: every item the
  low-stock sweep finds.
- `email` / `read` (read) — `GET /manager/mail/email/read_text`: one letter's
  subject, sender and body, opened under the caller's session key; a keyless or
  sealed body is named, not read.
- `embedded` / `battery` (read) — `GET /manager/embedded/device_query`: a
  device's battery and charging state.
- `embedded` / `ota` and `now_me` (write) — the existing firmware upload and
  Now Me routes.
- `sound` / `volume` (read) and `set_volume` (write) — `GET /manager/volume`
  and `POST /manager/volume/set`; the set defaults to every active machine.
- `budget` / `biggest_expense` (read) — `GET /manager/budget/biggest_expense`.
- `crypto` / `rate` and `holdings` (read) — the live snapshot and the wallet
  report.
- `warehouse` / `moves` (read) — `GET /manager/warehouse/moves`.
- `store` / `sell` and `sale` (write) — the register item and the completed
  sale.
- `phone` / `recent` and `voicemail` (read) — the call log and the latest
  filed voicemail.
- `embedded` / `rooms` (write) — `POST /manager/embedded/room_count`.

The gates are in code, not only in the prompt:

- **The registry is the whole vocabulary.** An app, `do`, method, route or
  parameter not declared there is refused. The route is then looked up in
  `JawnOS::Routes`, the table the server dispatches, so a declaration cannot
  point at a path that does not exist.
- **Visible only.** `help_app_visible` is the Guide's own rule, so a hidden or
  private app is refused however the request arrived.
- **The scoped app only.** The executor receives the turn's app and refuses an
  action another app declares.
- **Confirmation.** A read runs. A write is only proposed; it runs after the
  Confirmation Requirement is off, or after the screen confirms it. A voice turn
  never honours its own `confirmed`: it proposes, and the next utterance from
  that device confirms it (see "A spoken write is held for the next answer").
- **The device's voice controls.** A voice turn runs only what
  `voice_action_allowed` permits for the speaking device; the prompt omits the
  rest, and `app_action_execute` refuses an action the prompt did not name.
- **JSON only.** The route must answer JSON; HTML is not an observation the
  bridge can speak.

The action is the app's own controller action, called on a synthetic request
built from the declared parameters (and the caller's session cookie, when there
is one). The bridge never writes straight to a table.

### A spoken write is held for the next answer

A voice turn cannot certify its own confirmation, so a write that needs one is
held in the machine-local `cache` table, keyed by the speaking watch's
`chip_id` (else the device uuid), for two minutes. The reply asks the person to
say yes. The next utterance from that same watch is taken first, before the
fast resolvers or the model:

- **yes** (`yes`, `yeah`, `sure`, `ok`, `do it`, `go ahead`, `confirm`, …) —
  resume the held action and speak the result;
- **no** (`no`, `nope`, `cancel`, `don't`, `stop`) — drop it and say so;
- anything else, another watch, or an expired row — drop it and continue
  normally, so a later "yes" cannot confirm a proposal the person moved on
  from.

The cache row is never synced between machines, and the executor re-validates
the registry, visibility, parameters and scope when it resumes. With the
Confirmation Requirement off a write still runs at once.

### The Guide's held-write card

The Guide window lists the held writes for this machine in a strip above the
composer. `GET /manager/help/pending` returns the live rows (TTL, registry and
`help_app_visible` filtered); `POST /manager/help/pending/confirm` deletes the
row as its claim and runs the action through the browser path; `POST
/manager/help/pending/cancel` drops it. There is no poller: the server sends the
`helpPendingReload` console command when a row is stored, taken, confirmed or
cancelled, and the strip also loads when the Guide window opens.

The full Guide window and its associate now get the same `app`, `weather` and
`history` tools; the voice turn's scoped list is still smaller, but nothing the
watch can do is missing from the screen.

### The card on the last machine

`activity_touch` records a throttled stamp (one row per device in the synced
`__president/last_active` setting) from a mouse move, key, tap, wheel or a real
device movement; the page throttles to twenty seconds and `activity_touch` does
the same. `voice_card_show` reads the newest stamp and sends a `voiceCard`
console command with the question and reply; every page hears it, and the page
whose `jawnDeviceUuid()` matches draws the card (a page with no known target
draws it only when focused). The hook is in `voice_brain`'s reply closure, so
every voice answer - fast resolver, Guide, held write, remote relay - is shown.

The card hides itself after `voice_card_timeout` seconds - the
`__president/voice_card_timeout` setting, twenty by default and clamped to
3..300 - and its Hide button closes it at once. Its Mute button next to Hide
stops a reply that is already speaking: `/manager/say/mute` kills the current
`say_it` child, sends `speech_stop` to every page, and writes the `voice-mute`
token the desktop wake listener watches for its own Piper playback. The manager
writes that token to both its state dir and the fixed `~/.local/state/jawnos`
on disk, so a systemd listener and an XDG-honouring manager still agree; the
native widget writes its local token directly as well as posting the route, so
its Mute works even if that request cannot land. The speech bubble's Mute button
posts the same route itself when the shared voice-card helper is not loaded, so
it never silently no-ops. Pressing it does not change the next answer's speech.
The speech bubble's Mute button and the native desktop widget's Mute button use
the same route. The Guide
associate's configuration panel writes that setting. The voice phrases
"Please don't say anything" and "Mute yourself ongoing" set the synced
`__president/assistant_speech_muted` switch instead: the speech gate returns
silent for every kind until "Speak your replies again" clears it, so the one-shot
Mute buttons and the global spoken mute stay distinct.

### The spoken appointment loop

`create` stages a proposal through `Manager::guide_stage_appointment` and holds
its uuid the same way a spoken write is held. With the Confirmation Requirement
off it promotes at once; otherwise the reply repeats back what will be saved -
the app, its clock time and how far away it is ("Staging Email Test at 5pm, in
3h 59m. Say yes to save it.") - and the next utterance from that wrist decides:
yes promotes, no marks the
staged row discarded, anything else drops the hold. `update` and `delete` stage
through `Manager::guide_stage_update` / `guide_stage_delete` and hold the same
way, so the whole loop is reachable from the wrist: make it, move it, delete it,
save it, undo it. `undo` acts at once (there is no second thing to confirm) through
`Manager::guide_undo_appointment`, which is the same helper the Guide's
`/manager/help/undo` route now calls. It reads the newest entry from the
appointment's own change log (`appointment_log`, the same log the Log section in
appointment_details shows): an undone create removes the row, an undone delete
re-inserts the saved row, an undone change restores every field it moved, and the
undo is written as its own log entry so undoing that entry restores the change
again. `appt_toggle_checker` plus `guide_refresh_app` redraw the header and any
open detail view.

The clock's alarm route takes a time, so "set an alarm for 7:30" is one call
(`action=add` with `hour`, `minute`, `days`, `label`); it used to force the next
hour. The task, money, warehouse and inventory actions live in `09_`.

### The spoken reminder

`remind` is the appointment loop plus a Clock alarm. It stages a start
appointment through the same held-write path as `create`, and on yes saves the
appointment and sets the Clock alarm for its hour and minute. The alarm route
carries no date, so the extra alarm is set only when the reminder falls today;
the stage response carries the full alarm object (house-zone hour, minute, date
and same-day verdict), and the wrist and screen use it verbatim. A later day
relies on the appointment's own alarm.

### The Guide makes media

`generate` is a Guide tool on the screen and a spoken verb on the wrist. Both
call `Manager::guide_generate_media` (`lib/JawnOS/Manager/Part29.pm`), which
normalises the kind (image, audio, video), trims the prompt, reads the three
mail agent settings, calls `subs::generate_ai_media` and reports the model.
A named appointment files the file onto it; no app leaves it in the Camera
pool. The file is sealed with the asking session's `suds` - the house key, the
same one a Camera capture uses - so another house machine can decrypt it; a
caller with no session falls back to the worker's own key. The
`/manager/help/generate` route is now a thin wrapper around the same helper, so
the two surfaces cannot drift. The verb is offered to the camera,
gallery, media, pen, image, audio and video families.

### Communications by name

Email, SMS and phone accept a person's name instead of an address or number.
`subs::contact_for_name($name, $kind)` resolves the name through the Guide's own
person lookup (`guide_resolve_target(kind => 'person')`) and reads that person's
saved `contact_lines`, preferring a primary line. The phone route
(`manager_phone.pm`, `action_24603`) and the SMS route (`manager_misc12.pm`,
`action_41140`) call it only when no number was given, and answer a JSON error
naming the person when the house cannot reach them. The email send route
(`manager_mail2.pm`, `action_32033`) accepts `to` as a name, defaults `from` to
the first active mailbox account, and generates a `uuid` when the caller did not
bring one (it used to insert NULL).

### Music: album and track queue

`Manager::help_music_file` normalises case, `&` and punctuation, then groups the
library by folder (an album) under its parent (the artist). An artist alone is
every track of theirs. An album, in either word order or as a unique bare album
name, is that album in order (`same_order=1`). A unique track is the album
started at that track, so "Play The Test Band First Album" picks the album
rather than the whole artist, and a song does not stop after one track. The
browser's `musicPlayTrack` jumps to that row when the queue already holds it and
otherwise opens on the album at it, so a track is never queued alone. "Add
<song> to the playlist" (or the queue) instead puts the named track after the
row the player last reported in the remembered queue and starts it there, so the
rest of that list follows; it never replaces the playlist with a single track.
An ambiguous match falls back to the old word search rather than guessing, and a
lone word-search hit inside a folder is widened to that folder so it too has a
next track. When no exact shape names anything, a close spelling of an artist,
album or track is accepted word by word through the shared
`subs::guide_name_near_score` (below), e.g. "Sufjahn Stevens" or "Sufian
Steven" for Sufjan Stevens, but only when one name clearly beats the rest; two
near names still fall back to the word search. Transport (play, pause, next,
previous, stop) is `POST /manager/music/transport` (`voice_music_extra`), which
sends the browser's own `musicTransportLocal`.

### Spoken names: the shared near-name reconciler

`subs::guide_name_near_score($query, $candidate)` (`lib/JawnOS/Domain/Guide.pm`)
is the one word-wise spelling comparison for spoken names. It normalises case,
`&` and punctuation on both sides, compares each query word with its own target
word using Damerau-Levenshtein (an adjacent swap is one slip), rejects words
under three letters unless spelled the same, rejects a different word count,
and returns a 0..1 score. Callers accept 0.75 or better (one edit in a
four-letter word) and only when the best candidate beats the next by 0.05, so two
near names are a question or a decline, never a guess. It is used by
`Manager::help_music_file` (artist/album/track), `_guide_sound_find_target`
(named sound target's label/id/app/media/channel), `_media_output_match` (the
room's speaker output), `_travel_pick_place` (a measured place's name),
`Manager::remote_machine_by_words` (a machine's hostname/label),
`name_token_score` (the 8 kHz caller name), `_guide_appointments_resolve_app`
and `_guide_appointments_match` (an app, person, project or club),
`stage_room_match` and `_guide_stage_room_matches` (a stage room or alias).
A resolver that calls it gets the Guide module loaded, so a test that stubs a
`subs::` Guide function must require `JawnOS/Domain/Guide.pm` before the stub.
For a lookup that only reads a name back (a contact line, not an action),
`guide_resolve_target(..., allow_near => 1)` accepts one clear near spelling
(leading the next candidate by 10); `contact_for_name` passes it, while every
action verb keeps the rule that a fuzzy guess never acts on its own.

### Remote machines

`remote` is in the common voice verb core. "Tell the table to play The Test
Band" sends the words to the named machine's own Guide over the peer rail
(`Manager::remote_command_send`), which runs them there; the reply is spoken
back. The name is resolved by `Manager::remote_machine_by_words`, the same helper
the Network panel's command box uses, so "the table", a hostname and an IP mean
the same machine in both places. A voice turn waits ten seconds for the peer
rather than the panel's thirty.

### Camera and window control

A spoken capture is an app action for `camera`: `photo` and `video` press the
same two buttons the app shows, through the camera app's own socket channel, so
the source choice, the orientation reading and the Unclaimed media pool all
still run. It is a write, so it is proposed and confirmed like any other. Only a
tab showing the Camera window acts, and a hidden tab ignores the press; keep the
window open, or say "open Camera" first.

Window control is the `close_app` tool, the twin of `open_app`: the server sends
the browser's own close press (`appWindowCloser`), so the window's close path
runs - the websocket stop, the save, and the `window_closer` POST that relocks a
private app and encrypts or decrypts its files. It closes one window per tab
(the topmost of that app), so a many-window app loses one at a time. It is
offered to both the screen and the voice turn and needs no confirmation,
matching `open_app`.

To add another action, add one entry to `@gb::app_actions` and a test to
`t/484-app-action-bridge.t` (read/execute), `t/487-store-actions.t` (a read
family's speech), `t/488-history-visit.t` (a fast resolver) or
`t/491-camera-window-voice.t` (the camera press and the window close).

## Files

- `lib/JawnOS/Domain/VoiceFunnel.pm` — catalogue, matcher, router, identity,
  weather, history/visit, person, place, note/task, agenda, app action lines,
  `voice_controls_for` and its allow checks, and the conversation/lessons prompt
  blocks.
- `lib/JawnOS/Domain/Ai.pm` — fast path, scoped prompt, the `voice_brain`
  wrapper around `_voice_brain_turn`, the `find`/`stop`/`app`/`remind`/`agenda`/
  `open_app`/`close_app`/`remote` branches, `reply_sink` for a typed answer, and
  `voice_confirmation_kind` for the held write's yes/no.
- `lib/JawnOS/Manager/Part29.pm` — `app_action_execute` and
  `guide_verb_execute`: the registry gate, the device voice controls,
  visibility, confirmation, route lookup and JSON dispatch; the held-write
  `app_action_pending_store`/`take`/`peek` and the Guide's
  `app_action_pending_list`/`confirm`/`cancel`.
- `lib/JawnOS/Domain/Guide.pm` — `guide_turn_open`, `guide_turn_recent`,
  `guide_turn_lessons` and `guide_turn_action_hint`, the ledger voice now writes
  and learns from.
- `perl/watch.pl` — `/teletype/guide` (the typed voice turn) and
  `/teletype/pen` (a Pen conversation).
- `lib/JawnOS/Manager/Part28.pm` — `remote_command_send` and
  `remote_machine_by_words`, the peer rail and its one name resolver.
- `lib/JawnOS/Routes.pm` — `table`/`lookup`, the one route table the server and
  the bridge share.
- `lib/JawnOS/Controller/manager_help.pm`, `lib/JawnOS/Routes/manager_help.pm` —
  the held-write list, confirm and cancel routes, and the weather/history/
  person/place/note/task/agenda routes the Guide uses.
- `lib/JawnOS/Routes/manager_misc.pm`, `Controller/manager_misc.pm` —
  `/manager/warehouse/low` and `/manager/warehouse/moves`.
- `lib/JawnOS/Routes/manager_mail.pm`, `Controller/manager_mail.pm` —
  `/manager/mail/email/read_text`, the plain-text letter the voice reads.
- `lib/JawnOS/Routes/manager_misc2.pm`, `Controller/manager_misc2.pm` —
  `/manager/volume` and `/manager/volume/set`.
- `lib/JawnOS/Routes/manager_embedded.pm`, `Controller/manager_embedded.pm` —
  the battery, OTA, Now Me and room-count routes the device actions call.
- `lib/JawnOS/Routes/manager_phone.pm`, `Controller/manager_phone.pm` —
  `/manager/phone/recent` and `/manager/phone/voicemail`.
- `lib/JawnOS/Routes/manager_crypto.pm`, `Controller/manager_crypto.pm` —
  `/manager/crypto/rate` and `/manager/crypto/holdings`.
- `lib/JawnOS/Routes/manager_store.pm`, `Controller/manager_store.pm` — the
  register item and sale routes the store actions call.
- `lib/JawnOS/Controller/manager_misc6.pm`, `lib/JawnOS/Routes/manager_misc6.pm` —
  the camera photo/video routes.
- `public/js/manager/camera.js`, `public/js/manager/windows/03_stack.js`,
  `public/js/manager/websocket/00_console_router.js` — the camera press and the
  window close press.
- `lib/JawnOS/Domain/Activity.pm`, `public/js/manager/voice_card.js` — the
  activity stamp and the card on the last-touched machine.
- `public/js/manager/help/03_pending.js`, `public/js/manager/help.js`,
  `public/js/manager/websocket/00_console_router.js`,
  `templates/apps/help.html.ep` — the card strip and its reload command.
- `perl/gb/03_engines_and_tools.pl`, `perl/gb/09_voice_actions_house.pl`,
  `perl/gb/10_voice_actions_comms.pl`, `perl/gb/11_voice_actions_system.pl` —
  `@gb::app_actions` (the app-action vocabulary, in four files) and the `app`,
  `weather` and `history` tools.
- `lib/JawnOS/Routes/voice_music_extra.pm`,
  `lib/JawnOS/Controller/voice_music_extra.pm` — the music transport route.
- `lib/JawnOS/Domain/Web.pm` — `contact_for_name`, the name-to-number/address
  resolver the phone, SMS and email routes share.
- `perl/help.pl` — `app_actions`, `app_action_find`, `app_action_lines`.
- `lib/JawnOS/Manager/Part28.pm` — the measure answers (last/trend, steps and
  goal, today, a named reading, sleep) and the self-app fallback.
- `lib/JawnOS/Domain/Recall.pm` — the appointment and people analytics
  (`voice_recall_answer`); `lib/JawnOS/Controller/manager_help.pm` and
  `Routes/manager_help.pm` serve `/manager/help/recall` to the Guide.
- `lib/JawnOS/Domain/TravelVoice.pm`, `lib/JawnOS/Domain/MediaVoice.pm` and
  `lib/JawnOS/Domain/DailyVoice.pm` — the travel, media and daily resolvers;
  `manager_help.pm` and `Routes/manager_help.pm` serve `/manager/help/travel`
  and `/manager/help/media`.
- `perl/help/topics_features.pl`, `perl/help/topics_business.pl`,
  `perl/help/topics_functions.pl`, `perl/help/topics_devices.pl` — the Voice,
  Store, Appointments and Help topics name the new answers and the card. The
  Features topic also names the JawnOS compositor title-bar controls for
  native and page windows.
- `t/483-voice-funnel.t`, `t/484-app-action-bridge.t`, `t/487-store-actions.t`,
  `t/572-voice-recall.t`, `t/576-voice-travel.t`, `t/577-voice-media.t`, `t/578-voice-daily.t`,
  `t/488-history-visit.t`, `t/489-pending-card.t`, `t/490-guide-parity.t`,
  `t/495-voice-house-actions.t`, `t/496-voice-comms-actions.t`,
  `t/497-voice-system-actions.t`, `t/498-music-album-queue.t`,
  `t/499-appointment-voice-loop.t`, `t/500-guide-undo-appointment.t`,
  `t/501-voice-contact-names.t`, `t/583-birthday-app-name.t`,
  `t/584-room-count.t`, `t/491-camera-window-voice.t`, `t/493-remote-voice.t` — matcher, scope,
  router contract, identity, weather, history/visit, person, place, note/task,
  agenda, the action gates, the held write, the reminder, the Store family,
  the low-stock sweep, moves and sale, mail read/calls/voicemail, device
  battery/volume/OTA/rooms, the card, the Guide parity, the camera press, the
  window close and the remote machine relay; `t/494-activity-card.t` covers
  the activity stamp and the voice card.

## Large-file splits (2026-12-26)

`lib/JawnOS/Domain/VoiceFunnel.pm` is now the index plus `VoiceFunnel2.pm` (`%DOMAIN_MODULE` maps the moved subs); source-grep tests use `module_source()`.
