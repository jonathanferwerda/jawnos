# Affect and the Self app — roadmap

**Status:** active. **Settled:** 2026-12-08 — the parser-versus-resolver decision; its first
resolver slice (the Datalog evaluator, the Health derivation and their shared projection) is built.
**Updated:** 2026-12-23 — the mirror strength is a slider (default 50) and mirrors voice arousal
too; the coding model-tone confidence floor (default 50) and the spoken-feeling confirmation are
settings; the 60% low threshold is settled; the coding readings get their own Mood chart lane.
**Entry point:** `docs/roadmap.md`. Read this for the personable-machine track: what the
Health/Self app records, how the voice's energy is read, and the Prolog/logic resolver.

## The goal

A machine that is personable and anticipates, not one that waits to be shouted at. The Self
app (app id `health`, named Health on screen) is where the person's feelings live; the voice is
the natural way in; and the whole point of clothesline, ghost appointments and evaluation is to
notice the day before the person has to say it. Two halves matter and are different problems:

- **Natural interaction** — language and dialogue: what the person means, references resolved,
  the machine remembering and taking initiative.
- **Reading state** — affect: tired, angry, giddy. This is signal and statistics, not logic. It
  is sensed, stored, and only later reasoned over.

## What is built

**Self-report.**
- `Health` is the visible name (the app id stays `health`); the window is still media-padlocked.
- "How are you feeling?" plus a person picker that remembers the last person
  (`templates/apps/health.html.ep`, `public/js/manager/health.js`,
  `lib/JawnOS/Controller/manager_health_app.pm`). A description is split into the feelings it
  names by the model and cleaned to the closed kind/zone vocabulary. When the words are too vague
  to name a feeling (or the body part they point at), the window asks one short follow-up and
  records the answer with the first words (`_health_feel_parse`/`_health_feel_merge`). A long
  description is split into one observation per body part, side and symptom; the parse carries
  the qualified descriptor (itch, rash, mole, stinging, popping, taste loss), the side and finer
  part, the pattern and onset, the trend, the evidence (`sign`, `sensation`, `worry`, `unknown`),
  the certainty, whether the person wants it checked, and a named treatment with its response.
  The time the words give is read deterministically (`health_symptom_onset_moment` and
  `health_symptom_duration` in `lib/JawnOS/Domain/HealthVocabulary.pm`): a clock time, a day part,
  a day or weekday, a span or a bucket word sets the record's own moment, and a stated length
  rides on the row, so a feeling is filed at 10am for 20 minutes rather than at the time it was
  typed. A stated feeling is a session: a current one starts it, and one the words call history is
  closed at its own end (a stop with its length); a derived or check-in annotation stays a note.
  The first record of a new condition asks whether it stays private, which sets that app's
  visibility. The input sits under the conversation, and Hide/Clear conversation fold or empty the
  thread. A new record on a front-only or back-only zone turns the body to that side, so its glow
  is never hidden by the other view. A tap on a body part in Designate or Now opens the same closed
  shelf for that part instead of
  writing the one draft kind (`health_symptom_candidates`, `_health_zone_symptoms`). A descriptor
  outside the shelf is kept as the person's own short `custom` words beside the broad kind, so an
  unusual symptom is not dropped or forced into the nearest match. Three uses of the same words
  promote them into the shelf (`lib/JawnOS/Domain/HealthSymptom.pm`): they get a stable
  `custom_<slug>` id, their own star mark, the most-used kind and the places they were used, and the
  matching experiences are re-pointed at the id so the Datalog recurrence sees them like any other
  descriptor. Below the prompt,
  a one-question-at-a-time check-in asks about the symptoms still on the record and the ones the
  Datalog recurrence finds, and its answers refresh, lower or clear the row they ask about
  (`_health_checkin_questions`/`_health_checkin_answer`).
- `lib/JawnOS/Domain/Feel.pm` holds `health_feel_write`, the one writer the window and the voice
  share. It files a `pos=feel` appointment with `measures {intensity, polarity}`, a `subtype`,
  a `source`, the subject person, and — when a body kind and zone are named — a body-map
  experience, the way Weather writes a reading and a station appointment.
- A description that says an ailment has cleared ("my headache went away", "it is gone") is read
  before the model: `_health_feel_resolve` in the controller removes the matching body-map
  experiences, stops their sessions, and writes the relief as a gentle `better` feel row. A
  description that says it has only eased ("my back feels a lot better", "not totally clear")
  keeps the record, lowers its severity and notes the trend, so a cream that helped is not
  mistaken for a cure. The common phrase works even when the model names nothing, and it is a
  response to a record rather than a second ailment. The parse prompt names the allowed zones,
  kinds and descriptors, and maps everyday words onto them (knuckles to the hand, blurred vision
  to the eye, back to upper/lower back, left/right picking the side, crotch to the pelvis). An
  unknown body word is kept as `zone_raw` rather than dropped or asked back.

**The Guide monitor.** The Health app's Guide pill monitor (`_health_guide_monitor` in
`lib/JawnOS/Controller/manager_health_app.pm`, rendered by
`templates/apps/intelligence/guide.html.ep`) reads `guide_turn` rows and shows turns, landed,
liked of rated, mean latency and newest model per surface; `t/779-thejawn-slice8.t` pins the
liked/rated counts against supplied rows.

**The body's weather.** `public/js/manager/health_environments.js` gives the Health stage the
same kind of place the Guide's characters stand in: a painter family (`outdoors`, `house`,
`cave`, `underwater`), a palette, particles, an orb, and pictures from the house's own folders.
The newest feeling (or body-map entry) chooses one of eight weathers — bright, low, anxious,
angry, tired, unwell, tender, calm — through a word list that covers the emotional vocabulary
(excited, discouraged, giddy, nervous, ecstatic, horny, overwhelmed with happiness) and a
valence/intensity fallback for an unknown word. `healthSceneApply` paints the palette as CSS
variables, stands the place's first pictures at the stage edges, and shows a window in a house
and a lamp in a house or a cave. Each weather also carries `art`: a painted backdrop of that place, 512x768, under
`public/images/rooms/user/<mood>.webp`, drawn full-bleed behind the body outline with
`data-art="1"` hiding the synthetic window, lamp, orb, rug and props (the gradient stays as the
fallback when the picture is absent). A record older than two days leaves the scene blank, the plain gradient
Health had before places existed, so the weather is never last week's. The Now pill also lists
the newest feelings of the same two days, which is what makes an emotional feeling visible when
it has no body zone. `t/1242-health-feelings.t` pins the data, the word map, the staleness
rule and the wiring.

**One health vocabulary.** `lib/JawnOS/Domain/HealthVocabulary.pm` is the authority for the
words: the static emotions with a weather and polarity, the aliases for every zone and kind,
and every `pos=feel` app, merged on read so a manually added feeling joins the list. The most
specific phrase wins ("overwhelmed with happiness" is bright, "sore throat" is a sore throat),
and a side word narrows a paired zone (`knee_right`). `semantic_health_vocabulary_documents`
adds one vector document per term, `semantic_scope` turns a hit into Health's `feel` action with
the canonical term, and the Guide and voice prompts carry `health_vocabulary_prompt`'s reading.
The `health_feel` jawncode capability gained `kind` and `zone` slots, so the typed Guide can pass
the body reading through the action bridge; the body-map experience still checks the closed
lists. `t/1245-health-vocabulary.t` and `t/1246-semantic-vocabulary.t` pin the words, the
semantic scope, the manual-feel merge and the source hash.

**Feelings and actions.** `lib/JawnOS/Domain/HealthLinks.pm` reads the links the Relational
board keeps between a feeling (`pos=feel`) and an action (`pos=action`) through the same
`people_index()` the board uses. `health_feeling_actions` and `health_action_feelings` name
the other side; `health_feeling_action_map` is the one read the Health window uses to name the
linked actions beside a recent feeling. The `feel_actions` Guide tool (declared in
`guide_tools.jawncode`, read-only) answers "what helps when I feel discouraged?" and "how do I
feel after walking?"; the spoken path gates it on the house padlock and the screen path on
Health's media padlock. `t/1247-feel-actions.t` pins the read, the tool and the page.

**Voice recording on an unlocked house.**
- A single house-padlock gate at `voice_ingest` refuses a watch/deck clip before whisper when
  `Manager::padlock_global_locked()` is true: no command, no memo, no toggle.
- When the house is unlocked, the voice brain intercepts `health/feel` before the media-padlocked
  app-action bridge and calls `health_feel_write` directly, so an unlocked watch records without a
  media-unlock token it can never carry. The screen keeps its own padlock. This is deliberate: the
  media padlock and the house padlock are different doors.
- A spoken feeling that passes the Guide's cheap word gate is read by the same parser and merge
  (`health_voice_feel_turn`, a thin wrapper over the Guide's `_feel_turn_read`), so a vague
  description gets the same one short follow-up. The question is held in Guide memory under a
  speaker key that survives the five-minute voice conversation, and the answer is merged and written
  with `source=voice`; the pending expires on Guide memory's ten-minute clock. The direct
  `health/feel` intercept stays as the fallback when the parser is missing or fails, and the Health
  window's `health/guide_feel` switch is deliberately not applied to the voice path. A clear spoken
  feeling records at once by default; `health/voice_feel_confirm` (Ask before recording a spoken
  feeling) asks one short yes/no question first and holds the parsed feeling and its clip's prosody
  in the pending (`lib/JawnOS/Domain/Memory.pm` keeps the held confirmation) until the answer;
  `perl/help/topics_apps.pl` names the switch in the Health help.

**Prosody (the acoustic half).**
- `subs::voice_prosody` (`lib/JawnOS/Domain/Ai.pm`) parses a PCM (8/16/24/32-bit) or IMA ADPCM WAV
  into RMS, peak, zero-crossing rate and seconds, plus pitch (F0), speaking rate and a voiced
  ratio. IMA stereo is averaged across its two channels. The Guide's browser microphone clip is
  converted from webm/ogg/mp4 to a mono 8 kHz WAV (`voice_prosody_wav`, ffmpeg) and analyzed too.
  The soft keyboard's dictation prefers its own recorder (`getUserMedia`/`MediaRecorder`) and posts
  to `/manager/dictate`, which keeps the language and punctuation pass and adds the acoustic half;
  the OEM `JawnSpeech` bridge remains a text-only fallback when the recorder cannot start. It claims
  no valence — words decide that.
- `voice_ingest` keeps it on the turn's meta; a spoken feeling carries the features in the row's
  `data`, and when the words did not state an intensity, the voice's energy fills it.
- `health_feel_calibration` fits `intensity = a + b·rms` per person from the feel rows that carried
  both a stated intensity and the prosody of the same turn (≥4 pairs, positive slope, memoized ten
  minutes; otherwise the default `rms × 250`). `_feel_fit` is pure and tested.
- `health_prosody_log` records every whole-clip voice turn (`health/voice_prosody`, last 240) under
  a cross-process `flock`, so two forked voice children cannot drop an entry. The rows carry the
  pitch, speaking rate and the person as well as the energy; a chip is resolved through
  `person_for_device`, a `devices.chip_ids` sighting (a bounded `LIKE`, with a one-minute package
  memo), or a matching `paired_devices` row. `health_prosody_recent` / `health_prosody_summary`
  read it, and the summary compares the window's mean energy to the same person's prior seven-day
  baseline (the legacy rows that carry no person when this person has no rows) for a `low` hint.
- The Mood panel's source selector (`health/prosody_sources`, house-wide) gates both the log and
  the feel row's attached prosody. The five keys are `keyboard`, `guide`, `recording`, `call` and
  `other`; the window's None and Always are shortcuts. An absent setting keeps every source (the
  old behaviour), an empty list keeps none.
- The soft keyboard has three microphone paths: its WebView recorder, the APK's `window.JawnRecorder`
  (`AudioRecord`, a 16 kHz mono clip returned as base64 WAV), and last the text-only `JawnSpeech`
  recogniser. The first two post to `/manager/dictate`, so the turn keeps punctuation and the
  `keyboard` prosody source; only the recogniser sends words with no audio.
- A kept screened-call name recording is the caller's own voice: when the caller matches a living
  person, `health_call_prosody` logs it as the `call` source, filed under that person's name. The
  call's voicemail is the same caller's voice, so it is logged too, attributed through the name row
  the kept index already holds (`health_call_person_from_index`); an unknown caller, a voicemail
  whose call matched no name, and a non-audio clip leave no row.
- `health_initiative_speak_tick` (the `health rest hint` slow loop) speaks the rest hint once a day,
  unprompted, but only when `health/initiative_voice` is on (opt-in, default off), the house is
  unlocked, the hour is 08:00–21:00 house time, the machine has a speaker, and the day marker is
  not already set. The per-person machine picker (`health/initiative_voice_machines`, a house-wide
  person→machine map) restricts it to the chosen machine; a peer is matched by its manager file,
  and Any speaker machine keeps the speaker gate. A non-blocking per-machine `flock` spans the
  check, the speak and the marker, and a house-wide claim (`health/initiative_speak_claim`) is
  staked and re-read after a half-second settle before the words are spoken, so two speaker
  machines no longer both speak. The same tick may instead speak one content line from the active
  persona's agenda when the rest hint is silent and `__president/the_jawn_initiative` is on; it shares
  the padlock, mute/silence, waking-window, day-marker and cross-machine claim gates.

**Voice delivery (the output half).** `say_prosody` (Configure, Misc, Speech) picks Piper's delivery —
Off, Natural, Warm, Calm, Excited or Sad — without changing the voice: `say_prosody_flags` sets its
pace, cadence variation and pauses from `%say_prosody_profiles`, and `say_shape_text` keeps markdown,
dashes and ellipses from being read literally (`lib/JawnOS/Domain/Say.pm`). The full-band desktop clip
also takes `say_post_filter_chain`, a light ffmpeg level-and-tone pass; the 8 kHz stream keeps the raw
clip, a mood bypasses the warm daemon (it renders at model defaults), and the post pass is ffmpeg
rather than the audio engine, which is a live mixer with no offline render. Off by default. When a mood
is on, a multi-sentence reply is rendered sentence by sentence (`say_render_wav_phrased`) with a
synthesized breath between (`say_breath_wav`), and the desktop clip gets the post chain. The voice picker
also lists the text-to-speech models of every provider whose key is set (`ai_tts_options`,
`lib/JawnOS/Domain/Evaluation.pm`), so a cloud voice (`say_voice_spec` engine `cloud`, routed in
`say_speak` and `reply_pcm_8k`) can stand in for Piper; the engine stays a live mixer, so the post pass
is ffmpeg. The Guide's own mood now selects one of these profiles: `TheJawnMood` keeps a bounded
valence/arousal state (45-minute half-life) fed by turn verdicts, action results, greetings and the
hour, and the `persona` Voice mood follows it. A named profile is a manual override, Off is a hard
disable, and unset stays Off, so the link is opt-in (`docs/personality-roadmap.md`, slice 4). Cloud
voices carry it only where the provider exposes delivery: `say_cloud_mood_options` sends OpenAI a
`speed` and, on `gpt-4o-mini-tts`, `instructions`; Cloudflare Aura-2 exposes no speed or style, so
its mood rides the text and the face.

**The Mood pill.** Read-only: an SVG line of each turn's RMS over the last week with a dated axis,
a heavier line for each day's average, and points marked red when the summary says the window is
low. A second track is the person's own valence: polarity from the feel rows, normalised and
averaged per day, never inferred from the voice. It is a reading, not a diagnosis. The Mood panel
also carries the source selector and the once-a-day spoken-hint switch, and the health-logic readout
described under "The Prolog / logic question" below: the rest suggestion and any recurrence the
week's facts derive.

**One vocabulary.** The body zones, ailments and old-zone aliases live in `Domain::Feel`; the
controller asks for them at the point of use (`t/738` pins this).

## Who is speaking — findings (2026-12-10)

The house answers "who is talking" for the device the words were spoken into, and does not
answer it for a shared microphone. The two cases need different work. This is a finding, not a
settled decision; the privacy rule below has to be settled before any of it is built.

**What is already true.** A watch or deck clip carries `chip_id`; `person_for_device`
(`lib/JawnOS/Domain/Crest.pm:735`) turns it into the active `people` row. A device in a
lost/stolen shun is refused at the session gate (`Crest.pm` `device_active` consults
`device_identity_shunned`) until a proved Clear shun (`docs/jawnql.md`). The voice turn writes
that person into `guide_turn` (`lib/JawnOS/Domain/Ai.pm:2168`) and gives the persona their
relation (`Ai.pm:2667`, `Domain/TheJawn.pm:268`: principal, household, trusted, guest). The
conversation window is keyed by the device, not the person (`voice_conversation_for`,
`Ai.pm:2032`). The browser/Help Guide knows the session's privilege and derives the same
relation from it (`Controller/manager_help.pm:1150`), but not the person behind the session. A
kept screened call already resolves the caller through the name row and files their prosody
under their name (`health_call_prosody`, `health_call_person_from_index`). So device identity is
built; person identity across the browser and the room is not.

**Why prosody is not enough.** `voice_prosody` keeps RMS, peak, zero-crossing rate, F0, speaking
rate and voiced ratio, and `health_prosody_log` keeps them per person. They read energy and
affect well and are not speaker-discriminative: two people with a similar pitch and pace are
indistinguishable, and the same person changes both with mood and distance. Identification needs
an embedding trained for it, not a feature we already compute.

**Can we? Yes, and the dependency is already vendored.** `vendor/sherpa-onnx-v2.0.3-linux-x64-shared`
is the same Apache-2.0 library `jawn-asr` links. Its C API carries
`SherpaOnnxSpeakerEmbeddingExtractor*` (one vector per clip, cosine-compared to a profile) and
`SherpaOnnxOfflineSpeakerDiarization*` (segments a multi-speaker clip), and the vendor tree ships
`sherpa-onnx-offline-speaker-identification` and `sherpa-onnx-offline-speaker-diarization`. A
`jawn-speaker` binary in `engine/` behind the existing `sherpa` feature would follow `jawn-asr`
exactly: separate process, model as an argument, absent from the default build. The model is a
download-and-stage (tens of MB; the WeSpeaker and 3D-Speaker families are the candidates, and the
licence is reviewed in `docs/THIRD-PARTY.md` before adoption), not a new runtime.

**The smallest first slice is not the model.** Unify the voice conversation key on the person
when `person_for_device` knows one, so a person's watch and phone share one thread, and pass the
session person — not only the privilege — into the browser Guide's prompt. That makes the house
address the right person with no new dependency.

**Then enrollment, then identification.** The labelled turns already exist: watch and deck clips
are attributed by device, dictated keyboard clips by the session's paired device, kept calls by
the caller index. Each such turn could compute an embedding at ingest and bank a bounded,
per-person, per-mic profile; a shared mic then compares an utterance's embedding (cosine over a
threshold) and names the person. Diarization is the later step for a clip with several voices: it
labels local speakers, which then match the same profiles.

**What must be true before it is built.**

- **Never authentication.** A voice can be recorded. A match may choose a name for the reply, the
  persona relation and the Health attribution; it may not raise privilege, unlock, or satisfy a
  confirmation. The policy gate stays the door.
- **Opt-in, sealed, audio never kept.** A profile is a biometric template. It is written only with
  the person's yes, stored behind the house key and the private gate, and deletable per person;
  the clip is still dropped after transcription, as it is today.
- **Per-microphone profiles.** A watch's close mic and a room mic are different channels, and the
  cross-channel equal-error rate is the real risk. Enrol and match on the same channel, and
  measure on the house's own clips before trusting a threshold.

**Built (2026-12-10, diarization slice 2026-12-22).** The first slice is in
the tree: `jawn-speaker` embeds a WAV through the vendored sherpa-onnx API,
`voice_profile` keeps a sealed vector per person and microphone, and a voice
turn measures itself when a profile exists — from the watch, the deck, or the
browser and soft-keyboard dictation, whose match the Guide/associate turn then
consumes as a prompt hint. The conversation is keyed to the matched person, and
the Guide's prompt carries the name and score. The browser Guide now receives
the session's person as well as the privilege. Enrolment and measurement are
`scripts/voice_speaker.pl`, and the Intelligence Guide pill enrols, lists and
forgets a profile from its own microphone and carries the naming switch;
`docs/voice-speaker.md` is the operational and design record. The busy-room
slice adds `jawn-speaker --diarize` (pyannote segmentation + embeddings + fast
clustering) and `voice_print_gate_from_clusters`, which matches each speaker
cluster with a minimum duration and identity/cluster margins; it is a hint for
a non-authentication policy gate, not a credential. The gate is wired behind
the off-by-default **Only answer when it's me** switch in Sound's wake row
(listener, Guide microphone and watch/deck commands), and a profile can be grown
only through the bounded, explicit **Reinforce voice** door (0.70 similarity,
0.10 margin, five samples per person and microphone). A calibrated posterior and
automatic profile adaptation are still open; profiles never learn from a turn.

## Reading the person from the work — the IDE and coding agent (first slice built)

Today the person's mood has several inputs: the words typed into Health, the acoustic half of the
voice, a kept call's recording, the coding agent's runs (below), and the person's own words to the
Guide (below).

**What is already there to read.** The IDE agent keeps a conversation thread
(`/manager/agents/thread`, `{role: user|assistant, content}`), a small run snapshot
(`coding_run_for_<conversation>`), and an append-only live event stream
(`thinking|acting|done`, `step`, `said`). A run ends `finished`, `failed`, `awaiting_approval` or
`stale`, and the panel can cancel it. The person's turns are the `user` messages; the agent's work
is the run.

**Two kinds of signal, never the code itself.** Text: the person's own words — frustration,
relief, a correction — read by the same bounded parser the Health window uses, or a small rule
set. Behaviour: run failures, retries, cancellations, near-identical asks repeated, a long run that
lands cleanly, the hour. The code and file contents are never stored or sent to a model for this; a
derived feeling and a bounded reason are.

**Where it lands.** A derived reading is a `pos=feel` row with `source=coding` (the source
vocabulary in `lib/JawnOS/Domain/Feel.pm` gains it, beside `self|voice|guide|associate|prosody`),
so it plots on the Mood pill's existing valence track with no new store. The row carries the
signals in `data` the way a spoken feeling carries prosody: `friction`, `runs`, `outcome`, `hour`,
and how sure the read is. A session (or a day's session) produces one row, not one per message, so
the chart stays readable.

**Plotting.** The Mood pill draws the week's valence from every `pos=feel` fact, so a coding feeling
appears as soon as it is written. The controller builds a second series (`_health_feel_coding`) from
the `source=coding` rows without changing the golden `feel/8` projection, and the chart draws it as
a dashed amber Work line in a lane of its own below the words' valence, so work and life can be read
apart.

**Gates.** The house padlock and the Health media padlock as today; a house-wide `coding` source
switch beside the prosody source list, off unless chosen; and the honesty floor — it is a reading,
not a diagnosis, and it never changes what the Guide may do.

**Built (first slice).** The source vocabulary gains `coding`. `health_coding_feel` in
`Domain::Feel.pm` runs at the end of a coding run: when `health/coding_feel` is on, it reads the
person's follow-up turns and the run's outcome with a small rule set (`_coding_feel_derive`: explicit
frustration or praise, never the task text), and writes one `source=coding` feeling per conversation
per day, carrying `followups`, `frustration`, `praise`, `outcome` and `hour` as `signals` on the row.
The Mood panel has the switch and the chart draws the coding readings as a dashed amber Work line
in a lane of its own below the words' valence.

**Built (the Guide conversation).** The Guide window is the fifth input, on unless the person turns
it off (`health/guide_feel`, the switch beside the coding one). At each acting Guide turn (surface
`act`), the Guide reads only the person's own words, before it answers: a cheap word gate (the rule
set's own expressions plus body and mood words) keeps a neutral turn away from every model, and a
feeling turn goes to the Health window's own parser (`health_feel_parse_for_guide`, the same
`_health_feel_parse` the window calls). That read splits a description the same way and asks the same
one short follow-up when the words are too vague to name a body part; the question becomes the Guide's
reply, held as `pending_feel` in the conversation memory for ten minutes, and the next turn's words are
merged with the description that raised it (`health_feel_merge_for_guide`) and written then. A clear
feeling is written at once. The write is the one shared writer with `source=guide`, one row per feeling
per conversation per day (`_guide_feel_day_taken`). It never reads the Guide's reply, never infers a
mood from a task or a silence, and never asks twice; the pending follow-up is per machine, never
carried between machines. When the parser is unavailable or its model call fails, the original rule
set (tired, stressed, anxious, sad, frustrated, happy and a physical complaint) reads the turn
instead, so the rules are the fallback and the parser is the read. The Intelligence Guide panel's portrait
stays; the duplicate portrait at the top of Now is gone. The same reader serves a spoken turn through
`health_voice_feel_turn`, with a speaker-keyed follow-up and the voice path's own switch behaviour
(the window's switch is not read for voice).

**Conversation memory and the old bubble (built).** After the per-character key, an ambient thread
reads the pre-upgrade `thejawn_bubble` archive and copies its working memory once, so an upgrade does
not start blank. That carry-over is a courtesy with an expiry: it applies only while the newest legacy
turn (and the working memory's `updated`) is within 365 days, or `__president/guide_legacy_max_days`
when the person sets it. A stale legacy thread is left where it is, never deleted, but it is not
replayed into every new character or device key; the new key starts clean. A named conversation never
falls back to the old bubble, fresh or stale.

**The Help window's own archive (built).** The same age rule now covers the Help window's null
conversation: its acting turns (surface `act`, this device) are read back only while the newest is
within 365 days, or `__president/guide_help_archive_max_days` when set. An older Help turn is left in
the table but is not recalled or replayed into a prompt; a recent one is. Named and ambient
conversations read their own keys and are not bounded this way.

The Help window's working memory ages with that archive. Its null conversation defaults to the
literal `help` memory key, so on load an `updated` older than the same limit (365 days, or
`__president/guide_help_archive_max_days`) is not read: the caller gets a fresh empty memory and the
stored row is left exactly where it is, never written or deleted. A recent memory is used as before,
and a named or ambient conversation is not judged by age.

**Behaviour-only friction (built).** A run with no emotional words can still be rough. The same call
keeps a bounded per-conversation history (`health/coding_friction`, seven days, twenty entries) of
`failed`, `cancelled` and `retry` signals, where a retry is the same task signature after a failed or
stopped run. **Two friction signals inside an hour** write a mild `stuck` reading (polarity 42,
intensity 55) marked `basis: behaviour`; explicit words always win, and a single bad run is not
enough. The history is counts and outcomes only — never the code, never the task text.

**Model tone read (built).** When the words name no tone, the coding read asks the Help model once,
over the person's follow-up messages only (never the code, never the agent's reply), for
`{tone, polarity, intensity, confidence}`. A non-neutral tone at or above the confidence floor
(50 by default, `health/coding_model_confidence`, a slider in the Health Mood panel) writes the
reading with `basis: model` and the confidence on the row; a failed, slow or unparseable call is no
reading, so behaviour still covers the session. `health/coding_model_tone` turns it off. It costs one
small model call per ambiguous session that has a follow-up. The persona's mirror is built in
`docs/personality-roadmap.md`.

**Mirror, precisely.** People pick up the affect of the people around them — that is the model, not
"the persona is a mirror." Its own mood (`__president/the_jawn_mood`) is still its own and does not
become the person's valence, but its *delivery* reflects the person's week: gentler and briefer on a
low week, a little warmer and lighter on a bright one, and calmer and slower on a low-energy week or
livelier and brisker on a high-energy one. The reading is never a claim about the person, never
changes what the persona may do, and reaches only the principal.

**Built (mirror).** `health_person_reading` reads the person's own week from the feel rows (their
polarity, at least three rows), the voice's `low` hint and the voice's `energy` (the same RMS against
the person's prior week: `high` above 125%, `low` below 75%), memoized for a minute, and answers
`low`, `high`, an `energy` direction or neither. Valence comes from the words; a low week also
accepts the voice's flat hint, because a loud voice is not a happy one. `the_jawn_mirror({ relation })`
turns that into up to two short delivery notes — valence and energy, never "you seem low" and never a
comment on their mood — and returns them only for the principal. How strongly it speaks is the
house-wide `health/mirror_strength` slider (0-100, default 50): 0 turns it off, below 34 is light,
34-66 the normal reading, and above 66 stronger. The slider sits in Intelligence → Guide (Mood
mirroring), read and saved through `lib/JawnOS/Controller/manager_intelligence.pm` and drawn in
`templates/apps/intelligence/guide.html.ep` with `public/js/manager/guide.js` posting the change. It
rides after the persona block on the action and plain-answer prompts, so the block
stays deterministic. The persona editor fields in the same `guide.html.ep` carry
starting-point placeholder examples (2026-12-23), so a blank agenda or charter
shows the shape to fill.

## What is still open (ordered)

1. **The last-resort recogniser is still text-only.** The keyboard tries its WebView recorder, then
   the APK's `window.JawnRecorder` AudioRecord bridge, and only then the `JawnSpeech` recogniser.
   A WebView where neither audio recorder can start still falls back to words with no audio; the
   vendor bridge would have to return the audio itself.
2. **The crossing-machine race is narrowed, not eliminated.** A non-blocking per-machine `flock`
   closes two ticks on one machine, and a house-wide claim staked before speaking and re-read after
   a half-second settle stops two machines that see each other's claim in time. Settings still
   replicate asynchronously, so two machines whose claims cross inside the settle can both speak; a
   true distributed lock remains out of scope. The learned daily count and its day marker are the
   final per-day guard.
3. **The person's work reading is words, model and pattern.** One `source=coding` feeling per
   conversation per day comes from the person's follow-up words, or a model tone read of those words
   when they name no tone (`basis: model`), or two friction signals in an hour (a failure or stop and
   a retry, `basis: behaviour`). The persona's mirror is built; see `docs/personality-roadmap.md`.

## The Prolog / logic question — the resolver, first slice built

**Canonical decision.** This section owns the house's answer; `docs/stage-roadmap.md` §10.7 applies
it to Stage's mode/level resolver and does not reopen it.

This was the subject of the 2026-12-08 discussion. We are **not** adopting a Prolog-based
natural-language parser, and no general logic engine or search was added. The reasoning, so it is
not re-litigated:

- **Not a parser.** Prolog/DCG grammar over raw English is brittle against the speech we actually
  get (on-device ASR mangles a lot). The LLM is the semantic parser and stays so. Ambiguity is
  pragmatic — reference, ellipsis, shared context — not grammatical.
- **The useful shape is a resolver, not a parser.** The strongest hybrid: the LLM emits a logical
  form with typed holes ("do X to ?target", "remind me ?when"), and a closed-term logic layer
  unifies those holes against a shared fact base (people, places, apps, recent nouns, the learned
  day, the calendar). "Logic decides, LLM speaks." The same fact base is what anticipation reasons
  over, so reference resolution and anticipation are one model, not two guesses.
- **The textbook instinct is already half-present.** `pos` + `app_measures` + `subtype` is a closed
  ontology with typed readings; `JawncodeVm` is already a hand-rolled closed-term evaluator for
  conditions and schedules. Where logic would earn its place is *relational work over facts*:
  projection/policy consolidation (the six vocabularies jawncode exists to collapse), plan
  synthesis/verification, and contract diagnostics with an explanation — not affect sensing.

**The shipped slice is a projection layer, not the language.** It kept the constraints the decision
set: a `(rule ...)` form in the same reader, ground-term facts, a small stratified Datalog
(no `cut`, no negation cycles, bounded, no `eval`), and a golden test that every projection (voice,
Guide, associate, peer, wrist) agrees — the same golden-compare discipline as the app-action flip.
The executor stays imperative: Prolog backtracking does not undo side effects, and the plan
executor holds writes for confirmation. The engine stays embedded in Perl; no SWI-Prolog runtime
on Termux/Android/Windows.

### What shipped — the resolver's first slice (2026-12-08)

It is the projection layer described above:

- **The evaluator** — `lib/JawnOS/Domain/Datalog.pm` is a pure, bounded, stratified Datalog over
  closed terms. It reads `(fact (pred a b))` and `(rule (head ?x ?y) (body ...))` with the jawncode
  reader (`capability_lang_read`), not a second parser. Joins use a per-predicate, per-position,
  per-value index. Negation is stratified and may read only a lower stratum; builtins are the
  comparisons `lt le gt ge eq ne` and `within`, the only arithmetic-like form. There are no
  function symbols, no `cut`, no backtracking outside a rule body, and no `eval` of rule or
  expression text. Two hard budgets — `max_steps` (50,000) and `max_facts` (20,000) — fail closed,
  so a pathological fact set cannot spin a worker. Output is sorted deterministically, and
  first-derivation provenance backs `datalog_explain`. The API is `datalog_read`, `datalog_eval`,
  `datalog_explain`.
- **The Health derivation** — `lib/JawnOS/Domain/HealthLogic.pm` is read-only and keeps the numbers
  in Perl; Datalog only relates facts. The pure builder `_health_logic_facts_from` emits the EDB:
  `feel/8`, `exp/7`, `rest_logged/2`, `mean_low/2`, `demanding/1`, `day/1`. `health_logic_facts` is
  the DB/settings wrapper, `health_logic_derive` evaluates `health_logic_program` and groups the
  derived IDB relations `flat`, `recur` and `suggest_rest`, and `health_logic_explain` returns
  plain sentences. The three rules are: `flat` from `mean_low`; `suggest_rest` when a flat day is
  demanding and no rest was logged; and `recur` when three `exp` facts of one person, zone and
  kind fall within 72 hours (ordered with `lt`, bounded with `within`). "Demanding" is a closed
  heuristic: work-like apps always count (`work`, `stage`, `studio`, `ide`, `box_office`, `warehouse`,
  `inventory`, `market`, `store`, `office`, `budget`, `tasks`, `travel`, `health`, `house`, `scan`,
  `process_monitor`, `security`, `agents`), rest or leisure apps never do (`sleep`, `nap`, `rest`,
  `eat`, `meal`, `breakfast`, `lunch`, `dinner`, `coffee`, `tea`, `break`, `presence`, `leisure`,
  `music`, `video`, `media`, `gallery`, `games`, `read`, `browse`, `chat`, `help`, `weather`, `clock`,
  `notifications`, `camera`), and anything else counts only when it ran at least two hours - from
  start/end when both are present (`end >= start`), otherwise the stored duration, all epoch
  milliseconds. The day is UTC `YYYY-MM-DD` from epoch milliseconds (overridable by
  `day_of`); the wrapper filters experiences to the window and caps them at 200.
- **The shared projection** — `lib/JawnOS/Domain/HealthProjection.pm`'s
  `health_logic_projection($surface, $opts)` returns one canonical `facts` list, byte-for-byte
  identical for `health voice guide associate peer wrist`, plus surface-specific `text`; an unknown
  surface is refused. The golden agreement is pinned by `t/744-health-projection.t`.
- **The Stage specification harness** — `scripts/stage_logic.pl` reuses this evaluator and the
  jawncode reader in development to prove the Stage mode/level table; it is not a runtime use.
- **The window readout** — the Health window (`templates/apps/health.html.ep`) renders the
  projection in the Mood panel (server-rendered) and emits a `health_logic` JSON block;
  `action_92311` passes `health_logic`.

The voice, the Guide, the associate, the peer rail and the wrist all read the same projection, each
behind its own door: the voice only on a health turn while the house is unlocked (the wrist uses the
compact form), the Guide and its associate only on a health turn while the Health page's media
padlock is open (the panel forwards the window's own unlock token), and the peer only on a health
turn while the house is unlocked. The Handbook Today ghost line carries the unprompted hint when
rest is suggested, and opening it goes to Health to log the feeling. The clothesline rail leads with
a per-request "Rest?" pill under the house gate; the pill is appended to the reply, never written
into the shared clothesline cache. A greeting-only voice turn also carries the hint in its prompt, so the
house can speak first when addressed; it does not initiate without a greeting. The projection is
golden-tested so those surfaces cannot disagree.

**Trigger to revisit:** the prompt can no longer carry the facts a turn needs, or the projection
gates drift again despite jawncode, or a plan needs search we cannot express in the flat program.

## Open questions

- Which surface gets the next native pilot — the voice path or the Self window — and does
  anticipation speak first or wait to be asked?
- **A coding lane or one valence line?** The first slice draws both: the words stay violet and the
  coding readings are a dashed amber Work line on the same lane. Does that read clearly enough, or
  should work get its own lane?

- **A coding lane or one valence line?** The first slice draws both: the words stay violet and the
  coding readings are a dashed amber Work line on the same lane. Does that read clearly enough, or
  should work get its own lane?

**Settled (2026-12-23).**
- Work gets its own lane on the Mood chart: the words' valence stays violet in one lane and the
  coding readings are a dashed amber Work line in a lane of their own below it.
- The `low` threshold stays at mean < 60% of the prior week — the Mood pill is for judging the
  threshold by eye, and 60% is right.
- A spoken feeling records at once by default; `health/voice_feel_confirm` (Ask before recording a
  spoken feeling) asks one short yes/no question before writing.
- The mirror's strength is a slider (`health/mirror_strength`, 0-100, default 50) in
  Intelligence → Guide, and the voice's energy mirrors arousal as well as valence.
- The coding model tone read uses a confidence floor (`health/coding_model_confidence`, default 50,
  a slider in the Health Mood panel), because a long illness or a reading we cannot measure should
  not be pinned to one hard-coded floor.

## Related

`docs/roadmap.md` (entry) · `docs/stage-roadmap.md` (the mode/level application) ·
`docs/jawncode.md` (the capability language and its closed-term VM) ·
`docs/AGENTS-facts.md` (data model) · `docs/AGENTS-records.md` (appointments and repairs) ·
`docs/AGENTS-agent-work.md` (worktree, checkpoint, landing) ·
`docs/personality-roadmap.md` (the character layer: one persona, its face, the Health panel).

## Large-file splits (2026-12-26)

Source-grep tests for the split `Coding.pm`/`VoiceFunnel.pm` modules read the index plus numbered sibling modules through `module_source()`.

**Lazy domain guards (2027-01-01, job 00001233 wave 2).** `lib/JawnOS/Domain/Feel.pm` now asks `subs::provides($name)` instead of `defined &subs::name` for the health vocabulary and format helpers: a Domain Loader name is lazy, so `defined &` never triggers AUTOLOAD and the physical symptom read was dead in a fresh worker until another path loaded HealthVocabulary.
