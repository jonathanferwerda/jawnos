# Voice → Guide seam (implemented)

Who this is for: anyone changing the spoken-input path. This is a reference, not
a plan — the seam it used to describe as a stub is implemented. The contract and
the watch facts below are still the useful parts.

## The seam

`subs::voice_brain($text, $meta)` lives in `lib/JawnOS/Domain/Ai.pm` (registered
in `lib/JawnOS/Domain/Loader.pm`) and is called from `voice_ingest`
(`Ai.pm:967`) for an utterance that was **addressed to us but is not a plain
`start/stop <app>` command**:

    my $cmd = &subs::voice_command_parse($text, $wake_optional);
    if (($cmd->{status}||'') ne 'ok') {
        my $addressed = $wake_optional || (($cmd->{status}||'') ne 'no_wake');
        if ($addressed) {
            my $brain = eval { &subs::voice_brain($text, $meta) };
            if ($brain && ref $brain eq 'HASH' && $brain->{handled}) {
                &subs::voice_clip_ack($meta);
                return { status => 'brain', said => $text, %{$brain} };
            }
        }
        ... falls through to voice_note_store ...
    }

So: **return `{ handled => 1, ... }` to claim the utterance** (the clip is acked
and the note fallback is skipped); return `undef`/`{}` and it is filed as a note.
The fast lane (`start`/`stop <app>`) never reaches here.

## What the watch already provides (`$meta`)

    { edt, chip_id, ts, voice }

- `ts` — **when the utterance began** (the wake word), epoch ms. Stamp any
  appointment/note the brain creates with it, not with `rightNow()`. (The watch
  sends epoch *seconds* — `timestamp_maker` in `jw.ino` — and `voice_ingest`
  normalizes to ms; the raw seconds stay in `meta->{'ts_watch'}` for
  `voice_clip_ack`, which must echo the watch's own clock.)
- `voice` — the capture mode, tagged with the **active model** (`vad`, `hey_jawn`,
  `jawn_do`). A wake-word capture already consumed the phrase on the watch, so
  **its transcript is the command itself**; a `vad` capture still opens with the
  phrase. (This is why `voice_ingest` passes `$wake_optional`.)
- `edt` / `chip_id` — which device spoke, for routing a reply or a `now_me` back.

## What the brain actually calls

- **The guide's model role** — `subs::ai_role_models('help_assistant')`, with the
  optional `mail/voice_assistant` fast model tried first (falling back to the
  role primary); without that setting the role's primary is called with the role
  fallback behind it (`evaluation_model_call_with_fallback`, else
  `evaluation_model_call_role`). Without a guide model it returns `undef` and the
  transcript stays a note.
- **One action registry** — `help::actions_prompt($verbs, 0, $text, 1)` over the
  union of the funnel topic's hint set, `help::live_verb_names()` (every live Guide
  verb, including the general `data` read and the Guide's definitions and
  gestures) and `help::binding_verb_names()` (every approved binding). The topic's
  `voice_funnel_verbs` is a prompt hint, never a ceiling: it cannot hide a live
  verb or a binding. The device's voice controls then filter that union with
  `voice_verb_allowed`, and the app actions and capability rows with
  `voice_action_allowed`. A `page` action, or a learned reading returned as a page
  gesture, is forwarded to the screen's page agent; the `web_measure` capability
  rows have no voice executor and stay out.
- **Name resolution** — `subs::guide_resolve_action` rewrites a clear app name to
  its canonical key; a tie becomes a spoken `ask`, never a guess.
- **Writes** — `create` stages a proposal through
  `Manager::guide_stage_appointment` (the `staged_appointments` table) and, when
  `guide_confirm` is `off`, promotes it in the same turn. It never calls
  `appointment_writer` directly.
- **The Guide's executor** — after its own cases, `_voice_brain_turn` calls
  `Manager::guide_verb_execute($c, $action, { voice => 1, voice_controls => $controls, ... })`
  for any live verb or binding it does not special-case, `Manager::app_action_execute` for the `app` verb, and
  `subs::data_action_execute` for the general `data` read. All three re-check the device's
  controls. A string is spoken; a hash carrying `confirm`/`staged` was already
  held through `Manager::app_action_pending_store`, so the wrist's next "yes" runs
  it exactly as a spoken app write is resumed.
- **The panel's deterministic intents** — `help::guide_intent_plan` is shared by the
  typed Guide and the voice, along with the data planner, birthday, speech-voice
  and misc-setting plans, so a request the panel settles without a model is not
  handed to the spoken model or the desktop's Guide-window fallback.
- **The server reads** — `weather`, `history`, `person`, `place`, `media`, `note`,
  `task`, `travel`, `records` and `brief` call the same GET routes the browser uses
  (`Manager::_guide_read_route`), so the screen and the watch answer one way.
- **Speech** — `subs::watch_reply` when `chip_id` is present, otherwise
  `subs::say_it`. `measure`/`where_when`/`play_music`/`open_app` run through
  `Manager::remote_command_execute`, so they reach the open tabs over the socket.

The raw model reply and the chosen action are logged as `voice: brain ...`.

## Conversation and the ledger

`voice_brain` is now a wrapper around `_voice_brain_turn`. It resolves the
speaker's conversation with `subs::voice_conversation_for` — a five-minute window
in the machine-local cache, keyed by `chip_id` and otherwise by `edt` — and after
the turn records it in `guide_turn` with `surface => 'voice'` and
`path => 'voice_brain'`. The prompt gains the recent turns for that conversation
(`voice_conversation_prompt`) plus the related lessons (`voice_lessons_prompt`),
so a follow-up and an answer to the Guide's own question are in context.

- **Reset and recall.** "new topic", "start over" and "forget that" rotate the
  conversation key before the turn is recorded, when that is the whole
  utterance; "forget that rule" and "start over with the music" stay with the
  guide, which can read them. "what did I just ask" answers from the newest
  question in the ledger without calling a model.
- **Learning.** An action that landed is written with `verdict => 1`, so
  `guide_turn_lessons` and `guide_turn_action_hint` teach from voice as they do
  from the screen. A plain read is recorded for the conversation and the audit
  but is not marked good automatically, so a weather answer is not taught as a
  fact tomorrow. A failed or undone turn is never used as a lesson. The ledger
  syncs; the conversation cache is machine-local.
- **A typed answer.** `_voice_brain_turn`'s reply closure honours
  `$meta->{reply_sink}`: when set (the typed deck Guide route), the answer is
  passed to that closure and returned in the HTTP body instead of only spoken
  over BLE/WiFi. The card and repeat store still happen.

## Caveats

- `voice_ingest` may hold a **database handle**; do not fork inside the brain (a
  forked child loses the SQLite handle). The BLE path already runs `voice_ingest`
  inside a subprocessor, so a model call there is off the listener; the WiFi path
  runs inline in the request, so a slow brain delays its HTTP response — keep the
  call bounded, or hand the work to the existing queue.
- Only **addressed** utterances reach the brain (wake word present/mode). Room
  chatter over VAD never does, so the brain is not called on overheard
  conversation.
- Keep the watch facts (`ts`, `voice`) plumbed as-is; they are the two things the
  watch adds and the brain cannot recover on its own.
- The conversation is a five-minute window per speaker, but every handled turn is
  written to the synced `guide_turn` ledger (`surface` voice), so the privacy rule
  that governs the screen governs voice too.

## Ownership

Implemented in `lib/JawnOS/Domain/Ai.pm`; `voice_brain` is the wrapper that keeps
the conversation and writes the ledger, and `_voice_brain_turn` is the turn body.
The watch-side facts (`voice` tag, `ts` at the utterance onset) are stable. If the
interface needs to change — e.g. a richer return, or a separate queue — change
`voice_brain`'s signature here and say so, so the two halves stay in step.
