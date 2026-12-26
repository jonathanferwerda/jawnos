# Voice command audit

**Date:** 2026-11-27 · **Refreshed:** 2026-12-02 on the tree at v0.1.4369 · **Scope:** watch, T-Deck,
Guide window, Guide associate · **Status:** inventory, refreshed against the voice funnel and the
app-action bridge.

> **Next catalogue:** 120 further candidates are in `docs/voice-command-audit-2.md` (rows 121-240).

This is a candidate catalogue, not a promise that every phrase runs today. It separates what the house
can already answer from what needs a new resolver. The two motivating examples are worked through
first, then the full list follows.

> **Recovered and refreshed.** This file was written in the `agent/voice-command-audit` worktree and
> never landed. The 120 utterances are unchanged; the "How voice works today" section, the **Status**
> column and the top-12 list were re-checked against the tree on 2026-12-02. Treat the *Evidence*
> column as a pointer to the shape of the answer, not as a line number promise: those move.

**Status key**

| Code | Meaning |
|---|---|
| **Runs** | Reachable by voice today on at least one surface. |
| **Wire** | A Guide tool, route, or domain helper already exists; it needs to be exposed to the spoken path and given a speech-shaped answer. |
| **New** | The data exists, but there is no resolver/query for this question yet. |
| **Gap** | The data, API, or device path is missing. |
| **Confirm** | Writes or moves something; must ask before acting. |

**Surface reach:** a **Wire** command is already usable in the Guide window and the associate, because
the browser executor has the full registry; it needs only a spoken allow-list entry for the watch and
T-Deck. A **New** command needs a resolver on every surface. A **Gap** command needs device, API, or
data work first. "Runs" means at least one surface can do it today.

---

## How voice works today (the short version)

- **Watch and T-Deck** record a clip, transcribe it, and first try a very small grammar:
  `start/begin/open/launch/play/run/resume` or `stop/end/close/finish/pause/halt/quit` plus an app
  name. A hit writes a toggle and a start/stop appointment (`lib/JawnOS/Domain/Ai.pm:826` and `:871`).
  Everything else addressed to the house goes to the Guide (`Ai.pm:1375-2197`).
- **Fast resolvers answer before the model.** `voice_funnel_fast` (`lib/JawnOS/Domain/VoiceFunnel.pm`)
  handles weather, person (who/contact/relationship/birthday), place (where am I / where did I go /
  most visited), note/task reads, agenda, measures, recall (appointment and people analytics),
  travel (distance, nearest place, named moment, leaving home), media (photo count, last drawing),
  daily (world clock, friend, bill, purchase, repeat, find-my-phone) and history/visit deterministically. The
  spoken brain has `find`/`stop`/`remind`, the built-tool verbs and the last-reply repeat. These
  never call an LLM.
- **The spoken Guide brain is topic-scoped.** `voice_funnel_verbs`
  (`lib/JawnOS/Domain/VoiceFunnel.pm:272`) offers the common core plus only the verbs the matched help
  topic can act on; when no topic matches, the fallback set is
  `say ask done measure where_when create remind generate play_music open_app close_app remote alias unalias`
  (`Ai.pm:1924`). The branches the brain actually runs are in `Ai.pm` (`voice_brain` and
  `_voice_brain_turn`). A turn is not one-shot:
  `voice_brain` keeps a five-minute conversation per speaker and records each handled turn in
  `guide_turn` (`surface` voice) so the lessons loop learns from it.
- **The app-action bridge adds one more verb, `app`.** It runs one declared action of the app the turn
  was scoped to, through the app's own route, and speaks the result. There are **70 actions across 27
  apps** in `@gb::app_actions` (`perl/gb/03_engines_and_tools.pl:165`, plus
  `09_voice_actions_house.pl`, `10_voice_actions_comms.pl`, `11_voice_actions_system.pl`). A write is
  held for the next yes unless the Confirmation Requirement is off (`lib/JawnOS/Manager/Part29.pm:1114`).
- **The Guide window and associate** execute the full 32-tool registry
  (`perl/gb/03_engines_and_tools.pl:86`) in the browser (`public/js/manager/help.js:362`); the
  associate can speak the answer. The associate is the floating Guide attached to a window; it shares
  the Guide's tools and the held-write strip.
- **A peer** can run only nine verbs across machines:
  `open_app close_app play_music measure where_when say ask done`
  (`lib/JawnOS/Manager/Part28.pm:454`).
- **"Open" is still ambiguous in the wrist grammar.** It treats `open` as "start the appointment", so
  "open the mail window" can start an appointment instead of showing a window. The Guide's `open_app`
  tool is the window path (`Ai.pm:861`, `:2132`).

---

## The two examples, worked exactly

### "When is the last time I was at the River Trail?"

**What the house has:** `appointments.app = river_trail` has 60 rows: 45 `stop`, 11 `image`,
4 `video`. The `stop` row carries the visit length as a negative accrual in `duration`
(`database/schema.sql:9`); `continent` has 133 place fixes for the same key, and the place has a
`home_plate` setting.

**Current answer path:** **Runs.** `voice_funnel_history_answer` (`VoiceFunnel.pm:429`) resolves the
place, filters `type='stop'`, and answers last/first/next/count/duration. The wrist gets this without
a model; the Guide window and associate get the same answer through `GET /manager/help/history`.

### "When is the next time I see Alex Morgan?"

**What the house has:** 18 `appointments` rows under `alex_morgan`; the next is a `start` on
2026-12-10 15:00 EST. `settings` holds a phone value and `relationship=friend`; the `people` table has
three duplicate rows for the name, from sync.

**Current answer path:** **Runs.** The history resolver answers next/last/count for a named person,
and `find` is now on the spoken set. The name still has to survive transcription: add whisper aliases
for "colbeck", "coldbeck" and "coalbeck", and deduplicate `people` rows before naming a card.

### "When did I last see Alex Morgan?"

**Runs** through the history resolver, and through the typed `find` tool as well: `find`'s `last` is
now the newest moment at or before now (`lib/JawnOS/Manager/Part01.pm:484`), so a future meeting is
reported as `next`, never as "last".

### "What's the weather?" / "What'll the weather be tomorrow?"

**Runs.** `voice_funnel_weather_answer` (`VoiceFunnel.pm:1095`) reads the same forecast as the Weather
app, the archive for past days, and states comparisons. The Guide window and associate use the same
answer through `GET /manager/help/weather`. The route remains `GET /manager/weather/data`
(`lib/JawnOS/Routes/manager_weather.pm:9`), the forecast cache is good for ten minutes, units are
Celsius and km/h, and a named place or the home plate supplies the location.

---

## 120 candidate commands

### 1. Weather, clock, and timers (1-10)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 1 | "What's the weather?" | Weather | Runs | Fast resolver `VoiceFunnel.pm:1095`. |
| 2 | "What'll the weather be tomorrow?" | Weather | Runs | Daily block by date; same resolver. |
| 3 | "Will it rain this afternoon?" | Weather | Runs | `what=precip` in the same resolver. |
| 4 | "What's the high today?" | Weather | Runs | `what=highlow`. |
| 5 | "What time is it?" | Clock | Runs | Local time is in the prompt (`Ai.pm:1455`). |
| 6 | "What time is it in Tokyo?" | Clock | Runs | `DailyVoice.pm` maps a few common cities to IANA zones and reads the house clock helper `clock_zone_text` (`Clock.pm:948`, backed by `/usr/share/zoneinfo`); no `DateTime` module is needed. An unknown city falls through. |
| 7 | "Set a timer for ten minutes." | Clock | Runs | `clock`/`timer` app action -> `POST /manager/clock/timer`. |
| 8 | "What timers are running?" | Clock | Runs | `clock`/`timers` read action -> `GET /manager/clock/state`. |
| 9 | "Wake me at seven." | Clock | Runs | `clock`/`alarm` app action -> `POST /manager/clock/alarm`. |
| 10 | "Snooze the alarm." | Clock | Runs | `clock`/`alarm` -> `POST /manager/clock/alarm` `action=snooze`; with no uuid the route snoozes the alarm that is ringing (`lib/JawnOS/Controller/manager_clock.pm:258-300`) and speaks "I snoozed the alarm." When nothing rings it answers `missing`, and an armed future alarm is never snoozed. |

### 2. Calendar and appointment history (11-20)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 11 | "What's on my calendar today?" | Appointments | Runs | Agenda resolver `voice_funnel_agenda_answer` reads the period's appointments, gates visibility/private, and speaks each day. |
| 12 | "What's my next appointment?" | Appointments | Runs | Agenda resolver's `which=next` reads the earliest visible future row. |
| 13 | "When do I next see Alex Morgan?" | Appointments | Runs | History resolver, `which=next`. |
| 14 | "When did I last see Alex Morgan?" | Appointments | Runs | History resolver and typed `find` both select past-only `last`; a future row is `next`. |
| 15 | "When was I last at the River Trail?" | Appointments | Runs | Visit resolver over `type='stop'` + `continent`. |
| 16 | "How long was I at the River Trail?" | Appointments | Runs | History resolver, `which=duration`. |
| 17 | "How many times did I go to the River Trail this month?" | Appointments | Runs | History resolver, `which=count` + period. |
| 18 | "What was I doing at 3pm yesterday?" | Appointments | Runs | Recall resolver `voice_recall_answer` (`doing`): interval overlap on `timestamp` + `abs(duration)`. |
| 19 | "What's the longest I've spent programming?" | Appointments | Runs | Recall resolver `longest`: max `abs(duration)` for one app. |
| 20 | "How much time did I spend on <app> this week?" | Appointments | Runs | Recall resolver `time`: sums `abs(duration)` over the period for one app. |

### 3. People and relationships (21-30)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 21 | "Who is Alex Morgan?" | People | Runs | Person resolver (`voice_funnel_person_answer`): relationship, contact lines and birthday. |
| 22 | "What's Alex Morgan's phone number?" | People | Runs | Person resolver reads the primary line through `contact_lines()`; typed Guide and wrist share the answer. |
| 23 | "How do I know Alex Morgan?" | Relational | Runs | Person resolver, `person_relationship_value` plus `relationship_label`. |
| 24 | "Who are my friends?" | People | Runs | Recall resolver `friends`: `settings relationship=friend` through `person_relationships`. |
| 25 | "Who did I see last week?" | People | Runs | Recall resolver `seen`: person apps joined to `appointments` in the period. |
| 26 | "Who haven't I seen in a month?" | People | Runs | Recall resolver `unseen`: newest presence row per person app against the span. |
| 27 | "When is Casey's birthday?" | People | Runs | Person resolver, `saved_birthday_ms($app)`; app-key/display-name matching is fixed (v0.1.4299). |
| 28 | "When did I last talk to Casey?" | People/Phone | Runs | Recall resolver `last_talk`: newest `sms` or `subtype='phone'` row under the person app. |
| 29 | "Who did I spend the most time with this month?" | People | Runs | Recall resolver `most_time`: summed `abs(duration)` per person app. |
| 30 | "Add Casey as a friend." | People | Runs/Confirm | `DailyVoice.pm` resolves the person by name, then the `people`/`friend` app action writes the relationship setting through `POST /manager/people/relationship` (`manager_people.pm:action_24706`); a voice turn stages it and the next yes runs it. |

### 4. Places and travel (31-40)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 31 | "Where am I?" | Travel | Runs | Place resolver `_voice_funnel_place_here` reads `Manager::help_where(now)` and names the nearest measured place. |
| 32 | "Where was I last Tuesday at 3pm?" | Travel | Runs | Travel resolver `voice_travel_answer` (`_travel_where_answer`) reads a named weekday or today/yesterday plus a clock or morning/afternoon, then `Manager::help_where(moment)`; an ambiguous day or no fix returns undef. |
| 33 | "Where did I go today?" | Travel | Runs | Place resolver `_voice_funnel_place_day` over `continent` + `travel_collapse_places`, for today/yesterday/this or last week. |
| 34 | "How far did I drive today?" | Travel | Runs | Travel resolver `_travel_drive_answer` sums `app='drive'` fixes the way `Part28:help_walk_distance_km` sums walks, paced for a vehicle (max gap/speed); today, yesterday, this/last week, this/last month. |
| 35 | "When did I last leave the house?" | Travel | Runs | Travel resolver `_travel_leave_answer` finds the newest inside-to-outside crossing of the `home` plate (`Plates.pm` containment) in the last thirty days; no plate or no crossing returns undef. |
| 36 | "What's the nearest place I've measured?" | Travel | Runs | Travel resolver `_travel_nearest_answer` takes the current fix from `Manager::help_where(now)` and names the closest visible home plate at any distance, with `Manager::help_distance_km`. |
| 37 | "Which place do I visit most?" | Travel | Runs | Place resolver `_voice_funnel_place_most` counts past `stop` rows with the history resolver's visibility and private gates; a tie returns undef. |
| 38 | "How far is the River Trail from home?" | Travel | Runs | Travel resolver `_travel_place_distance_answer` resolves the named plate and home (or where you are) through `Plates::plate_anchor`, then measures with `Manager::help_distance_km`; an unknown or ambiguous place returns undef. |
| 39 | "Show me the River Trail on the map." | Travel | Runs | Spoken `show_place` for the travel topic: the server resolves the measured place (`home_plate`, then tracked fixes), writes Travel's `map_view`, and opens Travel on it. |
| 40 | "What's my home address?" | Settings | Runs | A spoken address turn answers without a model: `lookup` reads the `me`/`address` setting (falling back to the record/contact search for other words). |

### 5. Notes, tasks, and reminders (41-50)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 41 | "Add a note: call the plumber." | Notes | Runs | `notes`/`save` app action (write, confirm). |
| 42 | "What did I note about the roof?" | Notes | Runs | Note resolver `voice_funnel_note_answer` searches `notes.text`, skips tombstones and gates each app. |
| 43 | "What did I write down yesterday?" | Notes | Runs | Note resolver, with today/yesterday/this-or-last-week periods. |
| 44 | "Read my last note." | Notes | Runs | Note resolver, `last` reads the newest note. |
| 45 | "What are my open tasks?" | Tasks | Runs | Task resolver `voice_funnel_task_answer`; "open" is the Tasks app's own rule (not done; an elapsed renewal reopens; expired excluded). |
| 46 | "What's due today?" | Tasks | Runs | Task resolver; "due today" is a task's renewal anchor + frequency inside today. Payables are `budget`/`bills_due`. |
| 47 | "Mark 'take out the garbage' done." | Tasks | Runs/Confirm | `tasks`/`tick` app action. |
| 48 | "Add 'buy milk' to my tasks." | Tasks | Runs/Confirm | `tasks`/`add` app action. |
| 49 | "Remind me to call Casey tomorrow at nine." | Clock | Runs | `remind` sets a Clock notification at the moment (silent when asked); a named app is attached and starts when the notification fires, and machines shares it with chosen machines (all/every, or a name). Use `kind: "appointment"` to stage a start appointment plus a same-day Clock alarm instead. The stage response carries the server's full alarm object and the next yes saves it. |
| 50 | "What did I miss?" | Notifications | Runs | `notifications`/`list` app action. |

### 6. Health and measures (51-60)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 51 | "What do I weigh?" | Measures | Runs | `measure weight` is spoken; the self-app fallback fixed the old `me`/`my_name` break (`Manager::help_measure`). |
| 52 | "When did I last weigh myself?" | Measures | Runs | `measure` with `when:last`; the reading's own `ts` supplies the date and clock. |
| 53 | "What's my weight trend this month?" | Measures | Runs | `measure` with `when:trend`; `help_weight_projection` reads the recent pace and the latest value. |
| 54 | "How many steps did I take today?" | Measures | Runs | `measure steps` sums the `steps` readings in a day or week. |
| 55 | "Am I on track for my step goal?" | Budget | Runs | `measure steps` with `when:goal` reads `budget_calculator` against the day's readings. |
| 56 | "What did I measure today?" | Measures | Runs | `measure today`; one line per key, steps summed and the rest at their newest value. |
| 57 | "What's my latest credit score?" | Measures | Runs | Say "what's my latest reading for credit score": `measure` with `reading` maps the spoken name through `app_measures` and reads its newest value. |
| 58 | "How much did I sleep last night?" | Measures | Runs | `measure sleep`; answers only when a sleep reading exists in the last day. |
| 59 | "How much did I walk this week?" | Measures | Runs | `measure walk` is spoken. |
| 60 | "What's my latest reading for <measure>?" | Measures | Runs | `measure` with `reading`; `_voice_funnel_measure_key` maps the spoken name to the key. |

### 7. Money and business (61-70)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 61 | "How much did I spend this month?" | Accounting | Runs | `budget`/`spend_summary`; "month" is the budget app's rolling 30 days, not the calendar month. |
| 62 | "How much did I spend at Walmart?" | Accounting | Runs | `budget`/`spend_summary` with a vendor; punctuation is stripped so "Walmart" matches `wal-mart`. |
| 63 | "What was my biggest expense this month?" | Accounting | Runs | `budget`/`biggest_expense` -> `GET /manager/budget/biggest_expense`; names the amount, vendor and period. |
| 64 | "What's my balance?" | Accounting | Runs | `budget`/`account_balance`. |
| 65 | "How long will my money last?" | Accounting | Runs | `budget`/`runway`. |
| 66 | "What bills are due?" | Accounting | Runs | `budget`/`bills_due` reads `accounting_payables`; an empty set speaks "Nothing is due." |
| 67 | "Pay the hydro bill." | Pay | Runs/Confirm | `DailyVoice.pm` finds the open bill by vendor; the `budget`/`pay_bill` app action writes the payment through `POST /manager/budget/payable/settle` (`manager_budget2.pm:action_22115`); a voice turn stages it and the next yes runs it. `record_payable` remains the way to add a bill, not to settle one. |
| 68 | "What's Bitcoin worth?" | Crypto | Runs | `crypto`/`rate` -> `GET /manager/crypto/rate`; says "no rates yet" on an empty snapshot. |
| 69 | "What's my crypto worth?" | Crypto | Runs | `crypto`/`holdings` -> `GET /manager/crypto/holdings`; an unpriced wallet says "no rate for it yet". |
| 70 | "What did I buy at Costco last month?" | Warehouse | Runs | `warehouse`/`purchases` -> `GET /manager/warehouse/purchases` reads expense rows for the vendor and period. Items are named only when the row has one; a blank item leaves the vendor/period total. No rows falls through. |

### 8. Inventory, shopping, and store (71-80)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 71 | "What's on my shopping list?" | Market | Runs | `market`/`list` read action -> `GET /manager/market/list`; speaks the count and up to four item names from `market_list` (`lib/JawnOS/Manager/Part05.pm:851`). |
| 72 | "Add milk to the shopping list." | Market | Runs | `market`/`add_item`. |
| 73 | "Remove milk from the shopping list." | Market | Runs | `market`/`remove_item` write action -> `POST /manager/market/item_delete`; matches the row by its words when no uuid is given, and asks for confirmation before removing. |
| 74 | "How much coffee is left?" | Warehouse | Runs | `warehouse`/`on_hand`. |
| 75 | "What's running low?" | Warehouse | Runs | `warehouse`/`low` sweeps every item through `warehouse_low_stock` (draw in the last 30 days, low/urgent state). |
| 76 | "Where did the coffee go?" | Warehouse | Runs | `warehouse`/`moves` -> `GET /manager/warehouse/moves`; the newest signed changes and when. |
| 77 | "How many <item> do I have?" | Warehouse | Runs | `warehouse`/`on_hand`. |
| 78 | "What did I sell today?" | Store | Runs | `store`/`sales_today` read action -> `GET /manager/store/sales/today`; totals the type=sale appointments since local midnight and speaks the count and amount. |
| 79 | "Ring up a coffee." | Store | Runs/Confirm | `store`/`sell` -> `POST /manager/store/register/item`; `store`/`sale` completes it. One open order is required. |
| 80 | "Who's working today?" | Store | Runs | `store`/`shifts_today` read action -> `GET /manager/store/shift/today`; names the associates of shifts opened today or still open from `store_shift`. |

### 9. Media, camera, and documents (81-90)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 81 | "Show me photos from the cottage." | Gallery | Runs | Spoken `open_gallery` for gallery/media: the server resolves an album or search, writes Gallery's `apps`/`search`, and opens the window. |
| 82 | "How many photos do I have?" | Gallery | Runs | Fast resolver `voice_media_answer` counts the visible image records behind the Gallery's tiles; the Guide window calls `GET /manager/help/media` (`mode=count`). A named album narrows it; an ambiguous album declines. The `media` Guide tool (`perl/gb/03_engines_and_tools.pl`) also lets the typed Guide select it. |
| 83 | "Play some The Test Band." | Music | Runs | `play_music` is spoken; album/track queue is in `Manager::help_music_file`. |
| 84 | "Play the next episode of <show>." | Music/Video | Runs | `voice_media_answer` reads the remembered queue (`cache_get({app=>'music',context=>'queue'})` -> `files`) and the current track from the player cache the browser writes (`lib/JawnOS/Controller/manager_ws.pm:657`, `cache_set({app=>'music',context=>'player'})`; its `file`, with `key` used only when it matches a queue file). It answers the next file, carries the ordered remainder as `play`, and the brain sends `musicToggle(play, 1)` through `Websocket::send`; the Guide window returns `play` and its associate calls `musicToggle`. A current track not in the queue, an unknown player, or the end of the queue declines rather than guessing. |
| 85 | "Pause / resume / skip." | Music | Runs | `music`/`transport` app action -> `POST /manager/music/transport`. |
| 86 | "Take a photo." | Camera | Runs/Confirm | `camera`/`photo` app action presses the open Camera window's button. |
| 87 | "Scan this document." | Scan | Runs | `scan`/`capture` app action -> `POST /manager/scan/capture`. |
| 88 | "Open my last drawing." | Marker | Runs | `voice_media_answer` reads the newest marker session that `GET /manager/marker/session/list` serves; the Guide window calls `GET /manager/help/media` (`mode=drawing`) and loads it when Marker is open. No saved session declines. |
| 89 | "Generate an image of a red barn." | Studio | Runs | `generate` is spoken; it is expensive, so confirm. |
| 90 | "Make a sound effect of rain." | Studio | Runs | Same `generate` tool with `kind=audio`. |

### 10. Communication (91-100)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 91 | "How many unread emails do I have?" | Email | Runs | `email`/`count`. |
| 92 | "Search my mail for the hydro bill." | Email | Runs | `email`/`search`. |
| 93 | "Read my latest email." | Email | Runs | `email`/`read` -> `GET /manager/mail/email/read_text`; a sealed body is named but not spoken. |
| 94 | "Message Mom that I'm running late." | Chat/SMS | Runs/Confirm | `chat`/`send_text` and `email`/`send`; names resolve through `contact_for_name`. |
| 95 | "Call Mom." | Phone | Runs/Confirm | `phone`/`dial`. |
| 96 | "Who called?" | Phone | Runs | `phone`/`recent` -> `GET /manager/phone/recent`; `missed=yes` filters missed calls, and `phone`/`voicemail` reads the latest transcript. |
| 97 | "Send this to the table." | Guide/remote | Runs | `remote` is spoken; the peer runs nine verbs. |
| 98 | "Read that again." | Voice | Runs | `Ai.pm` keeps the last spoken reply per chip/device under `~/.president/voice-last`; "read/say/repeat that again" and "what did you say" repeat the words before the model, so a write is never re-run. |
| 99 | "Translate this into French." | Translation | Runs | Spoken `translate` for translation/assistant: the server calls the same `translate_engine` as the page. The words must be in the request - a bare "translate this" has no screen text to read. |
| 100 | "What languages can you translate?" | Translation | Runs | Spoken `translate_languages`: the server reads `translation_languages()` and speaks the count and a sample. |

### 11. Device, watch, and system (101-110)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 101 | "How much battery is left on the deck?" | Embedded | Runs | `embedded`/`battery` -> `GET /manager/embedded/device_query`; speaks percent and charging state. |
| 102 | "Turn it up." | Sound | Runs | `sound`/`set_volume` -> `POST /manager/volume/set`; defaults to every active machine. |
| 103 | "Mute." | Sound | Runs | `sound`/`set_volume` with `volume => 0`. |
| 104 | "Update the watch's firmware." | Embedded | Runs/Confirm | `embedded`/`ota` -> `POST /manager/embedded/ota_uploader`. |
| 105 | "Pair the watch here." | Embedded | Runs/Confirm | `embedded`/`now_me` -> `POST /manager/embedded/now_me`. |
| 106 | "Show four rooms on the deck." | Embedded | Runs/Confirm | `embedded`/`rooms` -> `POST /manager/embedded/room_count`; a board with no rooms is refused. |
| 107 | "Where's my phone?" | Devices | Runs | `DailyVoice.pm` answers "where's my phone", "where is my phone", "find my phone", "have you seen my phone" and "locate my phone". The handset is the host named by an `own_phone` setting plus any `remote_machines` row whose `device` is mobile (or whose `hostname` is a handset). The place is the newest `continent` fix filed under that machine's `signatorial`, named by `Manager::help_nearest_place` and timed with `subs::_voice_funnel_when`; with no fix it answers presence from `remote_machines.server_time` / `paired_devices.last_seen` and does not guess. Several handsets decline unless one is named. |
| 108 | "Lock the screen." | Security | Runs | `security`/`lock` app action. |
| 109 | "Are there updates?" | Packages | Runs | `packages`/`outdated`. |
| 110 | "What's my IP?" | Network | Runs | `network`/`status`. |

### 12. Guide actions, windows, and meta (111-120)

| # | Say | App | Status | Evidence / note |
|---|---|---|---|---|
| 111 | "Add lunch with Casey next Tuesday at 3." | Guide | Runs | `create` is spoken; it stages, then `promote` saves. |
| 112 | "Move my 3pm to 4." | Guide | Runs | `update` is spoken and staged. |
| 113 | "Cancel my next appointment." | Guide | Runs | `delete` is spoken and staged. |
| 114 | "Undo that." | Guide | Runs | `undo` is spoken. |
| 115 | "Open the mail window." | Guide/windows | Runs | `open_app` is spoken; the wrist's `open` grammar still prefers appointment-start. |
| 116 | "Close the mail window." | Guide/windows | Runs | `close_app` is spoken; it presses the window's own close path. |
| 117 | "Bring the calendar to the front." | Guide/windows | Runs | `DailyVoice.pm` maps the words to an app through `guide_resolve_target` and sends the existing `openApp` console verb, which reopens the app's one window at the front; an unknown window falls through. |
| 118 | "What's on my screen?" | Guide/page | Runs | When the Guide/associate is in page mode, `pageAgentScreenSummary` (`public/js/manager/page_agent.js`) reads the title, visible fields and buttons of the window in front from the same `pageAgentSnapshot` a page turn sends, and `assistantGuideStep` (`public/js/manager/manager.js`, page mode) answers with that summary without the model. Page mode renews to the window in front each turn, so a window opened after the panel is the one read and filled, and the tab's opened/closed window history rides the Guide's context. A secret field is named, never read. The scope is the browser tab: a watch clip carries no page. |
| 119 | "Search the web for X." | Search | Runs | `search`/`web` app action. |
| 120 | "What can I say?" | Help | Runs | `voice_brain` builds a deterministic list from the help registry and the turn's own scope (`live_verb_names`), so it answers without a model. |

---

## Reserve candidates (not counted in the 120)

These are real, but they either duplicate a neighbour or need a gap closed first.

- "What did I do today?" / "What did I do on November 12?" - day agenda.
- "When did I first record <thing>?" and "How many records do I have for <thing>?" - `find`'s 80-row cap (`Part01:459`) makes counts unreliable.
- "Which apps did I use most this month?" - group by app, sum durations.
- "What did Casey and I talk about?" - SMS bodies are sealed (`JS1:` values); needs the private/media unlock.
- "Who owes me money?" - ledger/people join.
- "How long does it take to get to <place>?" - no routing engine, only plate geometry.
- "Where did I park?" - no data.
- "Remind me in twenty minutes." - a no-app `remind` now sets a labelled Clock notification; `clock`/`timer` remains the explicit timer path.
- "Clear my notifications." - `notifications`/`clear` is an app action; confirm.
- "Remind me when I get home." - no exposed geofence trigger.
- "Will I make it to next payday?" - `accounting_runway` (`Part19:1127`); `budget`/`runway` speaks it.
- "What's in the store order?" / "What's the inventory value?" - `store`/`orders` answers the first; no helper for the second.
- "Missed calls?" - filter `phone_recent_unblocked`.
- "Stop talking." - no TTS interrupt path.
- "Speak slower." / "Speak faster." - Piper has no rate setting (`Say.pm:113-134`).
- "Never mind." / "Cancel." - a held write already drops on "no"/"cancel", and "new topic", "start over"
  or "forget that" rotates the conversation; a general cancel with no proposal still has no verb.
- "Dim the watch screen." / "Wake the watch." - device-local, no BLE message.
- "Fill in my name and email." / "Press Save." - `page` works only when attached.
- "Zoom in." / "Use the dark theme." / "Minimise everything." - console/settings paths exist, no voice verb.
- "What's using the CPU?" - process monitor returns cumulative ticks; needs two samples. `process_monitor`/`read` exists.
- "Back up now." / "When was the last backup?" - `backup_now` `lib/JawnOS/Domain/Backup.pm:755`; confirm.
- "What's the crew doing?" - `perl/crew.pl:67`.
- "Have the coding agent fix the login error." - `public/js/manager/help.js:188`.
- "Who's here?" - answered by the box office's pending-request read (`GET /manager/box_office/requests`, `action_14359`) and the `box_office`/`requests` app action.
- "Is the laptop connected?" - mesh status (`topics_functions.pl:232-247`).
- "What's the weather alert?" / "What's the space weather?" - weather routes `Routes/manager_weather.pm:21-22`.

---

## Top 12 to build first (refreshed)

| # | Resolver | State 2026-12-02 |
|---|---|---|
| 1 | `weather` | **Done** - fast resolver, forecast and archive. |
| 2 | `visit` | **Done** - history/visit resolver. |
| 3 | `history` | **Done** - first/last/next/count/duration. |
| 4 | `person` | **Done** - who/contact/relationship/birthday; last-seen is the history resolver. |
| 5 | `place` | **Done** for where am I / where did I go / most visited, plus the travel resolver's distance, nearest place, named moment and last departure from home. |
| 6 | `note` / `task` | **Done** - note add/read/search and task list/add/tick; open and due rules documented. |
| 7 | `remind` | **Done** - a Clock notification (silent when asked), with a named app started when it fires and optional machine targeting; `kind: "appointment"` stages a start appointment and its Clock alarm. |
| 8 | `measure` | **Done** - walk, weight (last/trend), steps and goal, sleep, today, and a named reading. |
| 9 | `money` | **Done** - spend, balance, net worth, runway, bills, pay, paid, biggest expense, crypto rate and holdings. |
| 10 | `stock` | **Done** - on-hand, stock-in, low sweep, moves, ring-up and sale. |
| 11 | `mail` | **Done** - count, search, send, read, who-called, missed calls and voicemail; sealed bodies remain gated. |
| 12 | `device` | **Done** - battery, volume, OTA, Now Me, rooms, lock, updates and IP. |

---

## Implementation shape: 20 resolvers, not 120 verbs

Adding 120 verbs to the Guide prompt would bloat every turn and invite wrong picks. The list is an
**utterance inventory**; map it onto a small set of parameterized tools:

| Resolver | Parameters | Covers | State |
|---|---|---|---|
| `weather` | `when` (now/tomorrow/date), `where` | 1-4 | built (fast) |
| `agenda` | `period` (today/tomorrow/week), `which` (next) | 11, 12, 18 | built (fast) |
| `history` | `entity`, `which` (first/last/next), `type`, `period` | 13-20 | built (fast) |
| `visit` | `place`, `metric` (last/duration/count), `period` | 15-17 | built (fast) |
| `person` | `name`, `field` (who/contact/relationship/birthday) | 21-23, 27 | built (fast) |
| `place` | `mode` (where/day/most), `place` | 31, 33, 37 | built (fast) |
| `note` | `do` (read/search), `text`, `when` | 41-44 | built (fast) |
| `task` | `mode` (open/due), `app` | 45-48 | built (fast + app) |
| `remind` | `text`, `when`, `app` | 49 | built (action; server-decided same-day alarm) |
| `measure` | `name`, `period`, `target`, `when` (last/trend/goal/last night), `reading` | 51-60 | built (fast) |
| `recall` | `mode` (doing/longest/time/friends/people/unseen/last_talk/most_time), `when`, `period`, `app`, `person` | 18-20, 24-29 | built (fast) |
| `travel` | `mode` (where/drive/leave/nearest/distance), `when`, `period`, `place` | 32, 34-36, 38 | built (fast) |
| `media` | `mode` (count/next/drawing), `query` | 82, 84, 88 | built (fast; next reads the stored player and plays the remainder) |
| `daily` | `mode` (clock/friend/pay/purchases/repeat), `city`, `person`, `vendor`, `period` | 6, 30, 67, 70, 98 | built (fast) |
| `money` | `mode` (available/balance/net_worth/spend/paid/runway/bills/biggest/crypto), `vendor`, `app`, `period`, `coin` | 61-70 | built (tool + app) |
| `stock` | `mode` (list/add/on_hand/low/moves/sell), `item` | 71-80 | built (app) |
| `media` | `mode` (gallery/play/scan/draw/generate), `query` | 81-90 | partly (app) |
| `mail` | `mode` (count/search/read/send/call/voicemail), `query`, `to` | 91-97 | built (app) |
| `device` | `mode` (battery/volume/ota/now_me/rooms/updates/ip/lock), `device` | 101-110 | built (app) |
| `window` | `mode` (open/close/focus/minimise/theme), `app` | 115-117 | partly (open/close) |

Meta commands ("what can I say", "repeat that", "what did I just ask", "new topic", "stop talking",
"never mind") should be handled by the voice layer before the model, not by adding tools. "What did I
just ask" and the conversation reset are already handled.

---

## Where a new command is registered

| Concern | File:line |
|---|---|
| Tool schema (name, args, example, description) | `perl/gb/03_engines_and_tools.pl:86` |
| Prompt is generated from the registry | `perl/help.pl:1038` |
| Server allow-list for the Guide | `perl/help.pl:714`; enforced at `lib/JawnOS/Controller/manager_help.pm` (the tools pass) |
| Person route | `GET /manager/help/person` -> `action_37705` (`lib/JawnOS/Routes/manager_help.pm:42`, `lib/JawnOS/Controller/manager_help.pm:854`) |
| Measure route | `GET /manager/help/measure` -> `action_35508` (`lib/JawnOS/Routes/manager_help.pm:20`, `lib/JawnOS/Controller/manager_help.pm:569`) |
| Recall route | `GET /manager/help/recall` -> `action_37710` (`lib/JawnOS/Routes/manager_help.pm`, `lib/JawnOS/Controller/manager_help.pm`) |
| Place route | `GET /manager/help/whereabout` -> `action_37706` (`lib/JawnOS/Routes/manager_help.pm:43`, `lib/JawnOS/Controller/manager_help.pm:878`) |
| Note/task routes | `GET /manager/help/note` -> `action_37707`, `GET /manager/help/task` -> `action_37708` (`lib/JawnOS/Routes/manager_help.pm:44-45`) |
| Remind tool and branch | `perl/gb/03_engines_and_tools.pl:139`; spoken branch `lib/JawnOS/Domain/Ai.pm:1886` |
| Money | `money` tool -> `budget`/`runway`, `account_balance`, `balance_sheet`, `spend_summary`, `payments`, `bills_due`, `biggest_expense`, `crypto`/`holdings`; the app actions stay for a Budget-scoped turn. The prompt steers money away from `find` |
| Money actions | `perl/gb/09_voice_actions_house.pl:314,339`; JSON routes `/manager/budget/spend_summary` and `/manager/budget/bills_due` |
| Agenda route | `GET /manager/help/agenda` -> `action_37709` (`lib/JawnOS/Routes/manager_help.pm:46`) |
| Agenda types | setting `__president/agenda_types`; default `start stop record command`; both agenda queries bind it |
| Low-stock route | `GET /manager/warehouse/low` -> `action_5503` (`lib/JawnOS/Routes/manager_misc.pm:28`) |
| Mail read route | `GET /manager/mail/email/read_text` -> `action_31763` (`lib/JawnOS/Routes/manager_mail.pm:36`) |
| Device routes | `GET /manager/volume` / `POST /manager/volume/set` (`action_45411`/`45412`); `device_query` (43287), `ota_uploader` (43561), `now_me` (43099), `room_count` (99711) |
| Phone reads | `GET /manager/phone/recent` -> `action_23202`, `GET /manager/phone/voicemail` -> `action_23203` |
| Money reads | `GET /manager/budget/biggest_expense` -> `action_22592`; `GET /manager/crypto/rate` -> `action_8780`, `/manager/crypto/holdings` -> `action_8782` |
| Stock reads/writes | `GET /manager/warehouse/moves` -> `action_5504`; `POST /manager/store/register/item` (6415) and `/sale` (6419) |
| Spoken watch/deck verbs (topic-scoped) | `lib/JawnOS/Domain/VoiceFunnel.pm:272`; fallback set `lib/JawnOS/Domain/Ai.pm:1924` |
| Peer-hop allow-list and executor | `lib/JawnOS/Manager/Part28.pm:454` and `:469` |
| Browser executor and label | `public/js/manager/help.js:362` and `:314` |
| App-action registry | `perl/gb/03_engines_and_tools.pl:165`, `09_voice_actions_house.pl`, `10_voice_actions_comms.pl`, `11_voice_actions_system.pl` |
| App-action gates, held write, confirm | `lib/JawnOS/Manager/Part29.pm:1114` (execute), `:949` (held write) |
| Device voice controls | `voice_controls_for` (`lib/JawnOS/Domain/Ai.pm:1425`); enforced by `voice_brain`, `app_action_execute` and `guide_verb_execute` |
| New console/client effect | `public/js/manager/websocket/00_console_router.js:30` |
| New HTTP route/action | `lib/JawnOS/Routes/manager_*.pm` + `lib/JawnOS/Controller/manager_*.pm` (`t/58`) |
| New domain sub | `lib/JawnOS/Domain/Loader.pm:80` (`t/91`) |
| New Manager helper | `lib/JawnOS/Manager/Index.pm:11` + `Declarations.pm` (`t/54`) |
| Help topic | `perl/help/topics_*.pl` (`t/11`) |
| Runtime verb with no code | setting `__president/guide_verbs`; `perl/help.pl:651`; executor `lib/JawnOS/Manager/Part29.pm:509` |
| Voice tests | `t/483-voice-funnel.t`, `t/484-app-action-bridge.t`, `t/490-guide-parity.t`, `t/499-appointment-voice-loop.t`, `t/493-remote-voice.t`, `t/491-camera-window-voice.t`, `t/570-voice-tool-speech.t`, `t/571-voice-shop-actions.t`, `t/572-voice-recall.t`, `t/620-voice-controls.t`, `t/621-voice-conversation.t` |

---

## Risks and constraints

- **Privacy.** New resolvers must call `help_app_visible` and `appointment_private_now`; `find` already
  does (`Part01:464-466`). Do not read private constructs, contact values, or sealed SMS bodies aloud
  without the same gates and a clear request. A spoken conversation keeps a five-minute window per
  speaker in the machine-local cache, but every handled turn is written to the synced `guide_turn`
  ledger (`surface` voice), so the rule that covers the screen now covers what voice says too.
- **Three vocabularies, one device gate.** The wrist is topic-scoped (`VoiceFunnel.pm:272`), the Guide
  window and associate have the full registry (`help.pl:714`), and a peer offers nine verbs
  (`Part28:454`). A command that works typed may still be impossible on the watch unless it is added
  deliberately. On top of the vocabulary, the speaking device's voice controls (`voice_level` and the
  `voice_type_*` switches in Embedded) are a hard gate: the prompt is built only from allowed verbs and
  app actions, and `voice_brain`, `app_action_execute` and `guide_verb_execute` refuse one the device may
  not use. A read survives `answers`; `act` adds writes that still ask first plus media/window actions;
  only `full` adds system actions, remote machines and generation.
- **`open` collision.** `open/launch/run/play` are appointment-start verbs (`Ai.pm:861`). A window
  command needs a separate verb or a disambiguation step; the Guide's `open_app` is the window path.
- **`find` is still a sample.** It scans at most 80 unordered rows (`Part01:459`), so a busy app can
  omit the true newest past row. Its `last` is now past-only and `next` is future-only (v0.1.4295);
  counts and large apps still need SQL `ORDER BY` and `type` filters.
- **`lookup` reads contacts, not arbitrary settings.** Appointment notes come from `appointments`,
  and phone/email come from the contact lines through `contact_lines()`; the `address` setting and
  other house values are still not exposed. A hidden app is never included. A first-person identity question (`what's my name?`, `who am I?`) is not a records search: the executor answers from the turn's passed speaker hint (`You're <name>.`) or, with no confident hint, a bounded clarification, and never falls through to the broad `help_search` list that recited raw `apps: ...` rows.
- **Birthday names now bridge app keys and display names.** `saved_birthday_ms` turns underscores
  into spaces (v0.1.4299), so an app key like `alex_morgan` matches `Alex Morgan = …` in the
  Configure → App → Birthdays list; a saved name whose words differ still relies on the existing
  subset match.
- **A place name round-trips through the app key.** "Where am I" maps `help_where`'s display name
  back to an app with `unformat_name` for the visibility gate; a name that does not round-trip leaves
  the wrist unanswered rather than naming a hidden place.
- **A reminder's alarm is server-built.** The stage response carries the house-zone hour, minute, date
  and same-day verdict, and the wrist and screen use that object verbatim. The confirmation sentence
  still renders the time with the browser's `toLocaleString`, so another time zone can *show* a
  different wall time than the one that will fire.
- **A spoken sale needs one open order.** With no explicit `id`, `store`/`sell` uses the sole open
  register order; two open tabs make it refuse rather than guess, so the model should read
  `store`/`orders` first and pass the id.
- **The room-count push can re-home a device.** `embedded`/`rooms` calls Now Me with `force_home`, the
  same path the panel's per-setting push uses; a watch whose homebase is another machine can move to
  whichever machine served the turn.
- **The low-stock sweep needs a draw.** It reports an item only when it has been drawn in the last 30
  days and reads low/urgent, matching Market; an already-empty item the house never consumes is not
  reported.
- **Mail read is gated on the caller's session key.** The body opens under `session_suds`, not the raw
  house key; a keyless bootstrap session or an unopenable body is `sealed` and never spoken. The
  on-screen template still calls `suds_grabber` internally, so the controller gate is what protects
  it; passing the resolved key into the template is the follow-up. A voicemail recording the gateway
  has kept but `Reception.pl` has not filed into an appointment is invisible until the next filing
  pass.
- **Crypto reads the live snapshot.** `crypto`/`rate` and `crypto`/`holdings` say "no rates yet" when
  the snapshot is empty, and an unpriced wallet says "no rate for it yet" rather than zero.
- **The agenda's event types are a house setting.** `__president/agenda_types` defaults to `start
  stop record command`; an unset, empty or unusable value falls back to that default. A value made of
  plausible typos (e.g. `starts`) replaces the default and silently hides every event, so the setting
  is for deliberate type names only.
- **"Turn it up" defaults to every active machine.** `sound`/`set_volume` defaults to `target => all`;
  the model must choose `self` to move only the speaker's output. A freshly booted machine may also
  answer "no battery reading" until the first levels pass fills the cache.
- **"This month" is the budget app's rolling 30 days** (`subs::time_span`), not the calendar month;
  the spend summary keeps that definition on purpose.
- **The note resolver reads the same notes the Notes app lists**, including appointment-note drafts
  when their app is visible; restrict it to `app = 'notes'` if voice should read only filed notes.
- **Write actions still need confirmation.** Paying a bill, sending mail/SMS, installing packages, OTA,
  pairing/Now Me, ringing up a sale, and backup all change state. The spoken path is now multi-turn, but
  a write still asks first: it is held for the next yes (or the screen's confirm) rather than staged
  silently.
- **Latency.** A weather cache miss can wait up to 15 s. A voice turn should answer from cache first
  and refresh in the background.
- **Data gaps.** Birthdays are sparse; payables and recurring bills are empty live; sale rows and door
  requests are empty; SMS bodies are sealed; the open Camera window is now reachable through the app
  bridge, but the house lock still has no server path.
- **Transcription.** Names need aliases and fuzzy matching: "Alex Morgan" -> `alex_morgan`;
  whisper variants include colbeck/coldbeck/coalbeck. "Walmart" -> vendor `wal-mart`; "chequing" ->
  the ledger account name.
- **Prompt size.** Prefer parameterized resolvers over 120 narrow verbs. A large tool list costs
  context and makes the model pick worse.

---

## Verification (2026-12-02)

- `perl scripts/where.pl --outline lib/JawnOS/Domain/VoiceFunnel.pm` - the fast resolvers are weather,
  person, place, note/task, agenda, measures, recall, travel, media, daily and history/visit.
- `grep` of `@gb::app_actions` in `perl/gb/0*.pl` and `10/11` - 70 declared actions across 27
  apps.
- `perl scripts/agent_help.pl --schema=appointments` - no `phone` or `email` column; the fixed query
  selects `app, notes, timestamp`, and `t/490-guide-parity.t` proves the note and contact rows.
- `perl scripts/run_tests.pl t/483-voice-funnel.t` - the person, place, note, task and agenda
  resolvers claim their shapes; the agenda honors `agenda_types` and excludes media/invoice rows.
- `perl scripts/run_tests.pl t/499-appointment-voice-loop.t` - a reminder stages, holds for yes, and
  saves with the server-built Clock alarm object.
- `perl scripts/run_tests.pl t/495-voice-house-actions.t` - the spend, bills-due, low-stock, biggest-expense, crypto, moves and store actions name real routes and speak their answers.
- `perl scripts/run_tests.pl t/496-voice-comms-actions.t` - mail read is gated on the session key;
  who-called, missed calls and voicemail speak fixtures and refuse sealed bodies.
- `perl scripts/run_tests.pl t/584-room-count.t` - the room-count route saves before Now Me, and a
  board or bad count is refused without a push.
- `perl scripts/run_tests.pl t/497-voice-system-actions.t` - battery, volume, OTA, Now Me and rooms
  name real routes and speak their answers.
- `perl scripts/run_tests.pl t/583-birthday-app-name.t` - an app key and a display name both find
  the saved birthday.
- `perl scripts/run_tests.pl t/488-history-visit.t` - `find`'s `last` is the newest past-or-present
  row and `next` is the future row; the 80-row cap remains.
- `perl scripts/run_tests.pl t/572-voice-recall.t` - the recall resolver answers doing/longest/time,
  friends, seen/unseen, last talk and most time from fixture rows, drops a tie or a hidden app, and
  leaves the turn to history; the route and Associate carry the same args.
- `perl scripts/run_tests.pl t/570-voice-tool-speech.t t/571-voice-shop-actions.t` - the built tools
  (map, gallery, translation, address, what-can-I-say) and the shop/till/shift/snooze actions run
  through their real routes and speak their JSON.
- `perl scripts/run_tests.pl t/576-voice-travel.t t/577-voice-media.t t/578-voice-daily.t` - travel
  (named moment, drive, departure, nearest, plate distance), media (count, last drawing, and next
  episode from the stored player) and daily (world clock, friend, pay, purchases, repeat) accept
  several phrasings and leave ambiguous shapes to the Guide.
- `perl scripts/run_tests.pl t/580-voice-next-episode.t t/581-voice-phone.t t/582-voice-screen.t` -
  the next episode reads the stored player and plays the remainder, the phone answers from its
  `signatorial` fixes or presence, and the attached page answers "what's on my screen" without the
  model.
- The recall, built-tool and shop changes landed as v0.1.4353-v0.1.4355; the travel/media/daily wave
  landed as v0.1.4358-v0.1.4362; the three remaining gaps closed in v0.1.4367-v0.1.4369. This file is
  their doc sync. **All 120 listed queries are now Runs or Runs/Confirm.**

## Large-file splits (2026-12-26)

`lib/JawnOS/Domain/VoiceFunnel.pm` is now the index plus `VoiceFunnel2.pm`, and `perl/help.pl` keeps its runtime in `perl/help/code_*.pl`; tests read the whole split via `module_source()`/`help_source()`.
