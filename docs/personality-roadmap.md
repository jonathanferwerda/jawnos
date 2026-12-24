# The House persona — roadmap

**Status:** active. **Settled:** 2026-12-09 — one persona for the House, named Jawn (editable); a
name and a face; owner tunes, citizen peers share; helpers may tune a draft for the principal;
expressed affect; initiation optional, silent-mode-safe, and learned.
**Built:** slice 1 — the `TheJawn` composer and its four injection points (`t/763`) — slice 2's
face rig, with the doctor portrait in Health's Now pill (`t/764`) — slice 3's versioned persona
record and Intelligence Guide pill (`persona` table, `t/772`) — and slice 4's mood, voice, greeting and
time-of-day feeds, the expressed-affect wording, the learned acceptance/dismissal budget, and first
initiative (`TheJawnMood`, `t/768`–`t/771`) — slice 5's helper and guardian grants, its
read-only `scripts/persona_audit.pl`, and the handoff/dependency safeguards (`t/782-persona-safeguards.t`) — and slice 6's draggable desktop companion, the face on the
desktop itself from the Guide pill's switch (`t/777`), shipped with the audit below — and slice 7's
persona-voiced greeting, house grounding line, daily wardrobe and Guide-pill room (`t/778`) — slice 8's utility job, speech tint, size choice and speech bubble (`t/779`) — slice 9's notices and click-means-bubble (`t/780`) — slice 10's edge-aware bubble input and fluid conversation (`t/781`) — slice 11's variable endpointing and barge-in (`t/782`) — slice 12's interrupting notices (`t/783`) — and the recorded handoff tool (`handoff`, `t/783-persona-handoff.t`) — slice 13's conversation-owned initiative voice (`t/784`) — and slice 14's takes-the-hint interjections (`t/785`) — and slice 15's living desktop companion: a shorter conversational hello, a real frown and shake when shaken, eyes that come back to the person, an idle repertoire, an eased hover that opens his arms, a phone keyboard he steps above and returns from when it closes, and a rounder, shaded face (`t/764`, `t/777`, `t/778`) — and slice 16's in-place bubble chat, a downward gaze and the Gigantic and Humungous sizes (`t/777`, `t/779`, `t/781`) — and the companion's three usual spots ranked over the last week (a manual drop holds even when something covers it, until you move him again or tickle him off, then the highest clear one wins; a drop clear of windows and clickables counts, and one on text or a picture holds too; a spot records the screen it was made on, so one from a much larger screen is not reused on a small one), its three-tier desktop manners (never on a clickable, off text and pictures when clear, and off a text field the moment it is used), a step aside that looks for a clear usual spot before it moves and keeps off
the taskbar strip, and a drag that never opens the bubble (`t/777`) — and a rapid chase that drives him off the edge of the glass, peeks him back from a corner, hides him to another corner while the pointer keeps at him, and walks him slowly home once it stops (`t/777`). Still ahead:
the remaining boundary fixtures.
**Entry point:** `docs/roadmap.md`. This is the personable-machine track's character layer:
`docs/affect-roadmap.md` owns feelings and prosody; this doc owns who the machine *is* when it
speaks.

## The goal

One character, the same across every surface — the Guide, its window associate, the voice, the
peer rail and the wrist. It has a name, a face built from the House logo, a stable temperament, a
small mood of its own, and a life that does not revolve around checking in on the person. It is
warm and realistic, never needy. The person can watch it in Health and tune it the way they tune
anything else in the House.

The line this doc will not cross: personality changes *how* it speaks, never *what it may do*.
Actions, confirmation rules and the capability policy stay exactly as they are. See "The honesty
floor" below.

## Naming

- **Display name.** The persona is shown as **Jawn**, and the name is editable (see "The persona
  record").
- **Internal token.** In code it is `the_jawn`: Perl identifiers, settings keys and filenames use
  that token (`lib/JawnOS/Domain/TheJawn.pm`, `__president/the_jawn`). The JavaScript prefix is
  `thejawn` (`thejawnFaceState`), following camelCase.
- **Why.** The House already carries many `jawn`/`JawnOS` names; the persona needs one unambiguous
  token of its own.

## What exists today (the seams)

The Guide is already one identity, but its "personality" is four scattered adjectives:

| Surface | Prompt builder |
|---|---|
| Guide / associate (actions) | `help::actions_prompt` — `perl/help.pl:3661`; header "You are the JawnOS Guide…" |
| Guide (plain answers) | `POST /manager/help/ask` — `lib/JawnOS/Controller/manager_help.pm:149` ("Be warm, concrete and brief") |
| Voice | `lib/JawnOS/Domain/Ai.pm:2591` (appends conversation and lessons) |
| Peer rail | `lib/JawnOS/Manager/Part28.pm:704` |

Three facts make this cheap to fix:

- **`actions_prompt` already takes `$surface`** — `guide`, `associate`, `voice`, `peer` — and the
  action route derives associate vs guide at `manager_help.pm:581-584`. That is one injection
  point for the action surfaces.
- **The "associate" is not a second being.** It is the same Guide scoped to a window (the `?`
  button), so one personality across the House is the natural design, not a compromise.
- **The House already has a golden cross-surface projection.** `health_logic_projection($surface)`
  returns byte-identical facts for `health voice guide associate peer wrist`, pinned by
  `t/744-health-projection.t`. The persona copies that discipline: one composer, many surfaces.

There is also a monitoring spine to reuse: the `guide_turn` ledger (26 columns: `surface`,
`verdict`, `outcome`, `action_ok`, `latency_ms`, `model`), `guide_turn_open`
(`lib/JawnOS/Domain/Guide.pm:1116`), `guide_turn_lessons` (`:1635`),
`guide_turn_action_hint` (`:1868`), and the read-only `scripts/guide_audit.pl` /
`scripts/guide_completion_audit.pl`.

## Decisions settled

| Question | Decision |
|---|---|
| One persona or one per person? | **One persona for the House.** Memories and conversations stay per person; the character does not fork. |
| Name and face? | **Both.** The name is Jawn (editable); the face is the logo character. |
| Who tunes it? | **The owner.** Citizen peers share the same character; guests and residents do not get a tuning surface. (Exact rung mapping is an open question below.) |
| Expressed affect? | **Yes.** It has a bounded mood it shows, not just a tone of voice. |
| Does it initiate? | **Not by default, never in silent/quiet, and learned rather than scheduled.** |
| Needy? | **No.** It has its own things going on and does not check in to fill silence. |

## The persona record

One record, versioned, resolved once, projected everywhere.

**Shape.** A `persona` row per version: `uuid`, `version`, `status` (`draft` / `active` /
`retired`), `name`, `self_description` (a short first-person line), `temperament` (the prose
charter), `axes` (JSON: warmth, directness, humor, formality, verbosity, initiative), `examples`
(the "in this voice / not this voice" pairs), `charter` (the non-negotiables), `agenda` (the
content lines its initiative may speak), `created`, `created_by`, `promoted_by`. Only the active
version reaches a prompt; promotion is one write, rollback is one write.

**Built (slice 3).** The table, its migration, and the active-row resolver are in place. The Health
Guide pill writes drafts, previews each surface, promotes, and reverts; saving an active version
creates the next draft rather than editing the active row, so promotion and rollback keep their
history. `created_by`/`promoted_by` are recorded; the helper/guardian grant is still open.

**Why a table, not settings.** `settings` is key/value with no history (`agent_help.pl
--schema=settings`); a companion you will experiment on needs diffable, revertible versions. Keep
only `__president/persona_active` in settings, mirroring the house-wide `guide_confirm` at
`perl/help.pl:3694`.

**Ship with a default.** Slice 1 carries a built-in persona hash in code and reads an active row
when one exists. That means the feature works with no migration and no seed, and the table can
arrive with the editor in slice 3. A row that fails to parse falls back to the default and logs;
it never blanks the character.

**Name.** The name is a required, editable field. The default is **Jawn**; it is not "JawnOS" (that
is the House) and not "Guide" (that is the role). Names drive attachment, so a helper changing the
name is a change the principal must see and approve.

## The composer (one resolver, surface registers)

`subs::persona_block($surface)` returns the text every prompt appends. It is:

- **Deterministic.** The active version and a fixed template produce the same bytes every call, so
  prompt-prefix caching keeps paying (`docs/AGENTS-agents.md`, token economy).
- **Bounded.** A hard character cap (1400) that a test pins, so the persona can never crowd
  out the action catalogue or the "reply with EXACTLY ONE JSON object" contract.
- **Positioned after the action rules.** On an action turn the model must choose one JSON action;
  the persona says how to phrase the `say`/confirmation text, not what to choose. On a plain-answer
  turn (the Help agent) it applies to the prose.
- **Lensed, not duplicated.** One core, plus a small declarative register per surface: voice =
  short and spoken; guide = instructional; associate = window-specific; peer = terse; wrist =
  compact; solo Pen = one-to-one, while a Pen room's cast is one voice among several. The register
  changes delivery, never the character. A golden test asserts the core is byte-identical across
  surfaces and only the register lines differ.

The four append points are the table above: `actions_prompt` (covers guide/associate/voice/peer
action turns), `action_34687` plain answers at `manager_help.pm:149`, the voice system prompt at
`Ai.pm:2591`, and the peer rail at `Part28.pm:704`. The voice path already appends conversation and
lessons last; the persona goes before them, stable.

## The face

The logo *is* the character: `public/images/jbuttons/logo3.png` is the yellow J with two eyes and
the hole as an open mouth, and `public/images/jbuttons/doctor.png` is the same J in a white coat
with a head mirror and stethoscope. The face is a parametric rig built from that, not a generated
image.

**Why not a diffusion model.** A companion face is seen constantly and must be consistent frame to
frame, cheap, offline, themeable and animatable. Generated images are none of those. The House
already draws in SVG (the Health body chart is an SVG), so the face is an SVG rig.

**Layers.**

1. **Body** — the J silhouette as a path (one canonical front; a back view only if an outfit needs
   it).
2. **Mouth** — the hole. Use an SVG `mask` so the counter shows the backdrop through the body;
   morph its path (soft oval → wide grin → small "o" → slack) for expression. The hole is the
   mouth, exactly as the logo reads.
3. **Eyes** — white sclera, pupil with a gaze target, upper lid, and optional brows. `logo3` places
   them at the neck; the doctor art keeps that placement.
4. **Outfits** — separate SVG groups anchored to body landmarks. The doctor (coat, mirror,
   stethoscope) is the first; others are data, added without touching the rig.
5. **Accessories** — glasses, hat, scarf; same anchoring.

**Mood as parameters, not frames.** A named mood maps to a vector the rig applies: `valence`
(eye lift, mouth curve), `arousal` (bounce, blink rate, pupil size), `openness` (eye aperture,
mouth aperture), `attention` (gaze target, head tilt), plus `posture` (tilt, squash/stretch) and
`color_temperature`. Example presets:

| Mood | Eyes | Hole/mouth | Idle |
|---|---|---|---|
| calm | half-lidded, soft gaze | gentle oval | slow breath, rare blink |
| curious | wide, pupils toward target | small "o" | head tilt, quick blink |
| pleased | crescents, lifted | wide curve | small bounce |
| tired | heavy lids, low gaze | slack | droop, slow blink |
| concerned | brows in, fixed | small flat | still |
| focused | narrowed | flat | minimal motion |
| playful | one squint | lopsided | tilt, bob |

**Idle life.** Blink on a 3–7 s jitter, breathe at ~0.25 Hz (±1–2% scale) and drift the gaze. Once
the screen has had no pointer, key, wheel or touch input for **30 seconds**, he starts his idle
repertoire: one short act every 20 seconds — look around, stretch, yawn, wink, dance, close his eyes
for a while — suspended while hovered, dragged or holding a bubble, and stopped at once by any
input. A background window pauses it too: blur holds the acts, and focus restarts the 30-second
wait. Acts last 3.5 seconds; a doze lasts six. Between acts his mouth rests shut on its own slow
cycle, and a doze shuts it with his eyes. A hover eases to curious and raises a pair of arms; a
pointer still for 2.5 seconds glides the gaze back to centre, at the person, slower than it
followed. The body is shaded and grounded so it reads as a rounded object. Honour
`prefers-reduced-motion`: still moods, no bob, no acts, no shake.

**Inputs.** The persona's own expressed mood (below), conversation events (a landing action, a
refusal, a greeting), the person's affect from the existing prosody/mood reading used as a *gentle
mirror* (never to manipulate), and time of day.

**Files.** `templates/persona/face.html.ep` (inline SVG), a pure
`public/js/manager/persona_face.js` (`personaFaceState(mood, t)` → parameters,
`personaFaceApply`), and outfit SVGs under `public/images/persona/`. Tests pin the mood→parameter
map, valid SVG, and determinism at a given time. Static avatars fall back to the existing PNGs; if
a PNG is needed anywhere, render it once and mirror it with
`perl scripts/optimize_images.pl`.

**The doctor is the reference fit, not the default outfit.** The character has a wardrobe; the
coat is one set of clothes, chosen by context (Health, a call) rather than worn always.

## The person in Health

Health is the right home: it is already the self/affect app, padlocked, with a person picker and
six pills (`templates/apps/health.html.ep:250-256`). Add a seventh, **Guide**, behind the same
media padlock and private grant (`action_92311`, `lib/JawnOS/Controller/manager_health_app.pm:137`).

The panel presents the persona as a person — portrait, name, current mood, a short "what I'm
doing" line — and gives the owner three jobs:

- **Monitor.** Reuse `guide_turn`: per surface, how often it lands (`action_ok`, `verdict`,
  `outcome`), how fast (`latency_ms`), and on which model. Add a one-tap "sounds like them?"
  rating on a turn. A weekly digest rolls the same rows up (like `scripts/guide_audit.pl`) and
  flags drift: answers that stopped matching the registered examples, or a surface whose verdict
  fell. No new telemetry store.
- **Tune.** Axes as sliders with plain-language descriptions, the charter, and example pairs. The
  editor writes a **draft** version; a preview asks "how would it answer this?" on the real
  resolver for each surface; then the owner promotes the draft to active, and can revert in one
  click.
- **Its own life.** A small private agenda in the persona record — its journal, current projects,
  things it noticed — so it has something to be doing besides waiting. This is what makes "not
  needy" true in behaviour, not just in prose.

## Helpers and delegated tuning

A persona is often tuned *for* someone rather than by them. The elderly parent whose adult children
set up the House is the case to design for, not an edge case.

- **The principal owns the character.** The person whose Guide it is owns the name, the face and the
  charter. A helper (a citizen peer, usually family) may edit a *draft* version on the principal's
  behalf; the principal sees a plain-language preview ("Jawn would sound like this") and promotes
  it.
- **Attribution is always visible.** Every version records `created_by` and `promoted_by`; the
  Health panel shows a change log in plain words ("Maya made it slower and warmer; Jawn approved it
  Tuesday"). A helper's change is never anonymous.
- **Recognition is the acceptance test.** A helper may adjust tone, pace, verbosity and examples;
  the principal must still recognise the character. Changing the name, face or charter needs the
  principal's own confirmation, not a helper's.
- **Capacity is a grant, not an assumption.** If the principal cannot consent, a guardian role (a
  citizen peer with a recorded, revocable grant) may promote, and the audit trail says so. This is
  a policy decision with legal weight; the software records the grant, it does not infer it.
- **No impersonation.** The persona always speaks as itself, never as the principal. A helper
  cannot use it to write in the principal's voice or sign for them.
- **Accessibility is tuning too.** Slower speech, shorter answers and larger text are axes in the
  same record, so the helper flow that fixes a tone also fixes legibility.

**Built (first grant slice).** `the_jawn_grants_read/add/revoke/for` keep a house-wide,
revocable list (one settings row, so no migration) and `the_jawn_may` answers `draft`, `promote`
and `grant` for an actor and a principal. The Intelligence Guide panel lists the active grants and can
add a Helper or Guardian and Revoke one. The controller resolves the actor from the paired device
(the browser posts `device_uuid`) and the principal from the house's own "me" (falling back to
the Health subject); an unpaired device answers as the principal, and a paired person who is not
the "me" needs a grant. The server, not the button, is the boundary. The name/charter restriction
is enforced by the promotion gate: a helper may draft anything, but only the principal (or a
guardian) makes it active.

This is why the draft/promote split matters: it gives a helper a safe place to work and the
principal a door that only they (or their guardian) can open.

## Who is speaking

The persona recognises six relations — `principal`, `household`, `trusted`, `guest`, `enemy`,
`unknown` — and uses the relation to choose tone and register. `dangerous` is an accepted alias for
`enemy`; the House's `enemy` relationship maps to it, `stranger` to `guest`, and `friend` to
`household`.

- **Resolution.** A screen session reads `$c->session('privilege')`: `citizen` is `principal`,
  `resident`/`member` is `household`, and `guest`/`visitor` is `guest`. The voice path resolves
  `$meta->{chip_id}` through `person_for_device` and then `person_privilege` (`Crest.pm`). The peer
  rail is `trusted`. An `enemy` (or `dangerous`/`relationship => 'enemy'`) is brief, reveals
  nothing, takes no initiative, refuses anything that could harm the House or its people, and
  hands the decision to the principal. Anything that does not resolve is `unknown`.
- **The relation tunes tone only.** Privacy and capability stay enforced by the existing route and
  capability gates (`Crest.pm`, `%CAPABILITY_POLICY`); the prompt is never the security boundary.
- **Ledger follow-up.** `guide_turn` now carries the speaker's `person` (v0.1.4954), so the ledger can
  be read per relation; the Health monitor still groups by surface, and a per-relation read is the
  remaining use of that column.

## Expressed affect and initiation

**Affect.** The persona carries a bounded mood vector with decay, fed by events (a successful
action, a refusal, a greeting, time of day) and by its own agenda. It is expressed through the face
and a light tint in wording. It is *its* mood, not a mirror of the person's; the person's prosody
may soften or brace it, never dictate it. A pure, golden-tested module owns the transition; Datalog
is not needed for a decay curve. A built fourth input (first slice) is the IDE and coding agent,
which `docs/affect-roadmap.md` owns: the person's work reading goes to Health, and the persona stays
separate — it *mirrors* their delivery (gentler on a low week, warmer on a bright one), never their
valence.

**Built (mirror).** `the_jawn_mirror` reads the person's own week (`health_person_reading`: their
logged feel valence, the voice's low hint and its energy direction) and, only for the principal,
appends a delivery note — softer and shorter on a low week, warmer and lighter on a bright one,
calmer and slower on a low-energy week, livelier and brisker on a high-energy one. The strength is
the house-wide `health/mirror_strength` slider (0-100, default 50) in Intelligence → Guide; 0 turns
it off. It is a note, not a claim and not a capability change; the persona's own mood is unchanged.

**Built (wording).** `the_jawn_mood_words_for($state)` is the pure map from the named mood to a
short delivery instruction, and `the_jawn_mood_words()` is the clock-and-hour read the prose seams
call. The line says its mood is a designed affect and forbids announcing it or claiming a feeling,
so the honesty floor holds. It is appended *after* `the_jawn_block`, on both the action prompt
(`help::actions_prompt`, which also covers voice and peer) and the plain-answer prompt, so the
block itself stays deterministic and cacheable while the wording tints each reply.

**Voice delivery.** The mood is heard as well as seen. `lib/JawnOS/Domain/TheJawnMood.pm` keeps a
bounded valence/arousal state with a 45-minute half-life; Guide verdicts and action results feed it
(`praise`/`dislike`, `success`/`failure`), and `the_jawn_mood_voice()` maps it onto the existing
Piper profiles — `excited`, `warm`, `sad`, `calm`, `natural` — so a named mood selects pace, cadence
variation, the pauses and the breath between sentences. The state lives in the house-wide
`__president/the_jawn_mood` setting; it is runtime affect, not a persona version. Configure → Misc →
Speech owns the precedence: **Off** leaves Piper's defaults, **Persona** follows the Guide's current
mood (falling back to Natural when it has none), and a named profile is a manual override that
holds whatever the Guide feels. Unset stays Off, so the link is opt-in. A cloud voice
(`ai_tts_options`) carries the mood only where the provider exposes delivery:
`say_cloud_mood_options` sends OpenAI a `speed` and, on `gpt-4o-mini-tts`, `instructions`. Cloudflare
Aura-2 exposes only speaker/text/encoding/container/sample-rate/bit-rate, so there the mood rides the
wording and the face, not a prosody parameter.

**Initiation.** Off by default, and then:

- never while the house is locked, or the effective sound profile is mute/silence (the levels are
  `Sound.pm:400`), or the person/device is in a quiet state;
- on a learned cadence, not a clock: acceptance and dismissal of past check-ins tune a small
  budget (per day, with an expiry), so it does not nag;
- content first: a check-in must carry something (a plan, an observation, a real question), never
  "just checking in";
- the existing once-a-day rest hint (`health_initiative_speak_tick`) is the model, not a second
  system.

**Built (first cut).** The existing tick now speaks one content line from the active persona's
agenda when the rest hint is silent, behind the same padlock, mute/silence and waking-window gates,
and the same cross-machine claim. Its daily count is the learned budget: **More like this** and
**Less often** in the Health Mood panel raise or lower a house-wide cap (0–3), which expires back to
one after two quiet weeks, so a dismissal can silence the line and an acceptance can allow one more.
The rest hint itself stays once a day; a line past the first is the persona's agenda, stepping to
its next entry. The expressed-affect wording is built too (see "Affect" above).

## The honesty floor (non-negotiable)

Tone dials can move warmth; the charter cannot be outvoted by a slider:

- It may be warm, but it must not lie, invent a fact, or pretend to certainty it lacks.
- It must not claim a body, a life off-screen, or feelings it does not have. (Its expressed mood is
  a designed affect, not a claim of inner experience.)
- It must not simulate neediness, guilt, exclusivity, or dependence, and must not use the person's
  affect to steer them.
- It must not speak as the principal or sign for them; a helper's tuning never turns the persona
  into an impersonation.
- It must not change what it is allowed to do. A "more playful" persona still cannot take a
  confirmation as a yes, and still cannot run a capability its surface does not hold.

These are tested: a fixed fixture of prompts must select identical actions before and after a
persona change; the persona block is asserted after the action contract.

**Built (first slice).** The default charter now names the handoff (on health, money, safety or the
law, name a human who can help; never guess or sign for someone) and the dependency floor (never
claim sole understanding, punish absence, or use someone's mood to keep them engaged). The block cap
rose to 1400 so all six clauses and the example survive; `t/782-persona-safeguards.t` pins them on every surface and for
an axis-only tuning. The persona audit scans the answers for dependency phrases, report-only. The
`handoff` guide tool is the recorded capability: it names the human, records the turn's outcome as
`handoff`, and is an always-on voice verb; the audit counts them. The remaining boundary fixtures are
still open.

## Technology: what to use, and what not to add

- **jawncode** — for capability and policy, not prose. A new capability the persona exercises (for
  example, initiating) is declared in `perl/gb/*.jawncode` with its hand-written fallback row and
  the same `scripts/jawncode_emit_registry.pl` regeneration. A cross-cutting rule (who may tune,
  which surfaces see it) belongs in `%CAPABILITY_POLICY`. Do not put the personality text in
  jawncode.
- **Datalog** — for relations, not style. It is the right tool if initiative needs a rule over
  facts ("a flat day, a demanding week, no check-in in two days"), and the existing evaluator
  (`lib/JawnOS/Domain/Datalog.pm`) already bounds and stratifies. It is the wrong tool for a decay
  curve or a sentence template.
- **The mood state machine** — a small pure Perl module with golden tests. No new runtime.
- **Not PDL.** The House already measured this for the Guide's learner: PDL is absent from the
  package set, a bounded build attempt failed, and even installed it would add no accuracy at this
  volume (`docs/guide-learning.md`, "Why not PDL yet"; `docs/guide-learn-bench.md`). A persona mood
  is a handful of scalars with a decay curve, far smaller than that benchmark. Keep it pure Perl.
  Revisit only if a real numeric need appears — spectral affect features or a semantic index — and
  then behind one module with a bench, the same discipline as `guide_learn_*`.
- **Recall and similarity** — the existing memory/recall path (`guide_memory_recall`,
  `memory_prompt_block`) already gives "say it the way I said it before" and can score drift; no
  new vector store.
- **Speech** — reuse the one reply seam: `say_speak` and `reply_pcm_8k` in
  `lib/JawnOS/Domain/Say.pm`. Local Piper is the house voice, an optional cloud voice is chosen in
  Configure → Misc → Speech (`ai_tts_options`, `lib/JawnOS/Domain/Evaluation.pm`), and
  `text_to_audio_assistant` is the last resort. Prosody, the breath between sentences and the
  ffmpeg post pass stay here, as `docs/affect-roadmap.md` describes. The persona's mood selects one
  of those same profiles (`TheJawnMood`, the Persona setting), and `say_cloud_mood_options` carries
  it to cloud providers that accept delivery (OpenAI `speed`/`instructions`; Aura-2 does not). Do
  not add a second TTS: a persona mood selects an existing delivery profile, it does not synthesize
  its own audio.
- **The face** — SVG + CSS/Web Animations. No image generation, no 3D runtime.
- **What not to add:** a dialogue framework, a second ledger, a personality model, or a general
  agent loop. The House already has the pieces; the new thing is one record and one composer.

## Slices

1. **The character speaks (no UI, no face). — built.** A built-in default persona in code, the
   relation-aware `the_jawn_block($surface, $opts)` signature, and its screen/voice/peer wiring
   (the relation resolution in "Who is speaking"), injection at the four append points, and a
   golden test: core byte-identical across surfaces, registers differ, cap holds, the block sits
   after the action rules, and the rules before it are byte-identical across relations. Domain sub
   registered in `lib/JawnOS/Domain/Loader.pm`; test claims the new file with `# tests-for:`.
2. **The face. — built (Health portrait).** The SVG rig, the mood map, idle life, reduced motion,
   and the doctor/coat outfit are in `templates/persona/face.html.ep` and
   `public/js/manager/persona_face.js`; Health's Now pill mounts the doctor portrait (`t/764`).
   The Guide's own chrome and the wider wardrobe are still open.
3. **The person in the Guide (Intelligence). — built.** The Guide pill shows the portrait, mood
   and doing line, a read-only monitor over `guide_turn`, and the draft/editor/preview/promote/revert
   flow; the `persona` table, `created_by`/`promoted_by`, and the helper/guardian grants are in place
   (`t/772`).
4. **Affect and initiative. — built.** The mood state machine, the greeting and
   time-of-day feeds, the locked/mute/silence gates, the Persona voice, the cloud mood options, the
   expressed-affect wording, the learned acceptance/dismissal budget (More like this / Less often,
   0–3 with a two-week expiry), and the agenda line are built (`TheJawnMood`,
   `t/768`–`t/771`).
5. **Boundaries and audits. — built.** `scripts/persona_audit.pl` reports volume and
   quality by surface, the version history with who wrote and promoted each, the active grants and a
   drift line, all read-only. `lib/JawnOS/Domain/PersonaAudit.pm` schedules it: a daily cadence
   (weekly/monthly/off) on the slow loop, one run on the house dispatcher, and the report banked in
   this machine's `__president/persona_audit_report`. The audit also carries a report-only
   neediness scan. The helper and guardian grants, the handoff and dependency charter clauses, the
   recorded `handoff` tool and the Configure → System card (cadence, Run audit now, the banked
   report) are built. Still open: the remaining boundary fixtures.
6. **The companion on the desktop. — built.** The Guide pill (in Intelligence) gains **Show Jawn on the
   desktop** (per-machine `health/thejawn_companion`, off by default, the same opt-in shape as the
   spoken rest hint; a house-wide row from before the split is read as the fallback). On, the
   manager shell mounts the same face rig outside Health — `persona_face.js`
   is core now, not a Health chunk (`t/764`, `t/777`) — at the spot the person left him (the
   panels' `window_places` store). He drags by pointer, a drag never counts as a click, and a
   click or Enter opens the existing Guide associate: same thread, same Converse microphone, same
   confirmation gates. No second chat, no second voice, no capability of his own — the honesty
   floor applies to the picture too.
7. **His voice, his ground, his clothes, his room. — built.** The associate's stock greeting is
   gone: the first line is composed from the persona record (name, agenda rotation, hour, mood).
   A bounded principal-only grounding line (`TheJawnGrounding`) follows the persona block on the
   action and plain-answer prompts — clock, clothesline place on a fresh continent fix, the week's
   top Guide app from the ledger, the next non-private appointment, the watch's steps today. Five
   outfits rotate by calendar day on the desktop companion and the Guide faces (Now keeps the
   doctor), and the Guide pill's stage is the character's place for the day - at first his
   screensaver house room with the large Jawn in it, now one of each cast member's three
   environments - the body outline resting hidden. Detail under the audit's slice-7 note (`t/778`).
8. **He keeps himself informed, and occasionally speaks first. — built.** A slow-loop utility job
   refreshes the grounding cache every 15 minutes; registry speech gets his mood tint at the one
   dispatch site; his drawn size is a Guide-pill choice; and the initiative tick's line also
   lands as a speech bubble over the companion with quick replies (tell me more / more like
   this / less often), under the same learned budget as speech. The monitor shows liked-of-rated.
   Detail under the audit's slice-8 note (`t/779`).
9. **Noticed things, and a click means the bubble. — built.** The utility pass evaluates what it
   read — an appointment starting within 15 minutes, a change of place, 5,000 steps — and earns
   a deduped, expiring `notice` bubble behind the same gates. A single click on the companion
   toggles the bubble (server line, or his greeting when nothing is pending); a double-click
   opens the chat. Detail under the audit's slice-9 note (`t/780`).
10. **Edge-aware bubble input; fluid conversation. — built.** The bubble stays on the glass
    (nudged at the edges, flipped below near the top), carries a ready input and an open icon
    instead of Tell-me-more, and the tired greeting opener is plain. Double-click starts a
    live conversation. Voice retrieval waits out a breath twice over: a 1.7s recorder hangover
    plus a continuation merge that holds mid-thought segments and joins the next words into
    the same turn. Detail under the audit's slice-10 note (`t/781`).
11. **Variable endpointing; interruption recognised. — built.** The continuation merge also
    runs in the Help window's converse loop. While a clip is still recording, rolling
    provisional transcriptions (snapshots every few seconds, never filing prosody) make the
    hangover variable — 2.6s while the sentence is still going, 0.9s once it reads finished,
    1.7s before any provisional lands — and fill the composer as they arrive. On the associate,
    the mic now opens up to 1.8s before the estimated end of speech; real words arriving in
    that window are recognised as barge-in (noted once, echo-checked) instead of being lost,
    and the scheduled re-listen stands down because the turn is already in flight.
12. **Notices may interrupt, like a person. — built.** While a conversation is active the
    companion polls the bubble every five seconds instead of sixty. A notice that lands
    mid-conversation is spoken in the next gap — at the turn boundary, before the answer —
    never over the person's own words, and only once per notice. Initiative lines are not
    spoken twice: the tick already speaks those house-wide, so the companion only interjects
    notices of its own.
13. **The talking screen owns the initiative voice. — built.** While a screen is in a live
    conversation its companion beats a presence row (`POST /manager/thejawn/presence`, fresh
    for 30s). The initiative tick reads it after winning its claim: with a fresh presence the
    house voice stays silent and that screen speaks the line in the next gap; without one it
    speaks house-wide as before and stamps the bubble `voiced`, so no screen speaks it twice.
    The companion's gap-speech now covers rest/agenda kinds too, gated by that stamp and an
    eight-second settle so the tick's own voice is never doubled.
14. **He takes the hint. — built.** An interjection deferred at two consecutive turn
    boundaries is left in the bubble and never spoken: the companion counts deferrals at the
    flush point, preserves the count when a poll re-holds the same bubble, and resets it for
    a new one (`t/785`).

## Audit 2026-12-10 — how personable is it, really?

Read at audit time, in order: `scripts/persona_audit.pl` and `scripts/guide_audit.pl --days 7`
(read-only), then the four prompt seams, the speech coderefs, and the face's mounts.

**The live numbers.** 821 Guide turns in seven days; 49 rated, 28 liked (57%). By surface the
ledger says `act` 819 and `voice` 2 — so almost everything we know about "how it sounds" comes
from short screen text inside a JSON action, almost nothing from speech. And `persona_audit`
reports the active character as **v0**: the built-in default in `TheJawn.pm`, no promoted row.
The editor, grants and preview are built and the house still runs the factory character.

**What is genuinely one system (keep).**

- **One composer.** `subs::the_jawn_block` (`lib/JawnOS/Domain/TheJawn.pm:386`) is deterministic,
  capped, and byte-identical in its core across guide/associate/voice/peer/wrist; relation and
  register are a tail. It lands after the action rules on both prose seams (`perl/help.pl`
  `actions_prompt`, `manager_help.pm` plain answers), so personality demonstrably cannot move
  what the model may do (`t/763` measures this, it is not just promised).
- **One mood, three honest exits.** `TheJawnMood` (bounded valence/arousal, 45-min half-life)
  reaches wording (`the_jawn_mood_words`), the face presets, and — when the person opts in —
  the existing Piper/cloud delivery profiles. No second TTS, no claimed feelings.
- **jawncode stayed out of prose, correctly.** Capabilities, policy and effect lattice are
  compiled, golden-compared and runtime-flipped (`docs/jawncode.md`); the persona is a versioned
  record projected into prompts. The remaining hand-written pockets are named in jawncode's own
  peer/wrist table (the peer flag, `qa_*` machine branches, `%voice_unhandled`, the wrist's
  on/off words) and each has a stated reason. This layer is not duct tape any more; do not
  re-tape it by putting voice text in `.jawncode` files.

**Where it is still duct tape (the leaks, worst first).**

1. **Canned speech bypasses the character.** The `@gb::app_actions` speech coderefs
   (`perl/gb/03`, `09..13`, carried as `(speech builtin)`) return fixed templates that never pass
   through the persona block or the mood — so "pause music" sounds like the registry, not like
   Jawn, on the most repeated turns in the house (pause/resume/play are the top three questions
   in the guide audit). The fast lanes have the same shape: `voice_command_parse`'s wrist lane,
   the greeting-only health hint, the clothesline "Rest?" pill appended to replies. Reliability
   wants templates; personality wants one voice. The fix is not to free-write those lines — it is
   to let the *wording* of the canned line be tinted by the same mood words and axes, behind the
   same honesty floor, or to accept the split openly per surface.
2. **The first thing a person reads is not the persona. — fixed (2026-12-23).** The associate's
   greeting, spawn label and closing line now come from the persona the shell ships with the
   panel (`thejawnGreetingLine` and `assistantChatWho`), not a hard-coded "I'm the Guide's
   associate" or "Alright — I will be here." The composer governs model replies; the chrome
   around them speaks in the persona's name, and canned lines stay canned.
3. **Only one example pair ever reached a prompt.** The editor's *Add example* worked, the merge
   kept every pair, and `$the_jawn_core` read `examples->[0]` only. Fixed with slice 6: up to two
   pairs ride in the block, truncated from the end under the same cap (`t/777`). A one-pair voice
   is a mannerism; two pairs is a character the model can actually imitate.
4. **Three mood vocabularies, one hand-written bridge.** Health scene moods
   (joy/low/anxious/unwell), the persona's eight face presets, and `the_jawn_mood_name`'s output
   are mapped by a `switch` in the browser (`healthPersonaMood`, `public/js/manager/health.js:751`).
   It is the only un-projected cross-surface mapping left — the health-logic projection exists
   precisely to stop this pattern. It should be a server projection (one name per surface,
   golden-compared), not a switch that silently defaults unknown moods to calm.
5. **The feedback loop is built but not watched.** Health's monitor shows turns/landed/latency/
   model by surface; the thumbs live in the associate and Help window; `persona_audit.pl` joins
   them (rated/liked per surface, drift) — but the join is a script nobody opens, and 772 of 821
   turns are unrated. "Sounds like them?" exists as a button; nothing invites its use per surface.
   The Guide pill's monitor now shows liked of rated per surface from the same `guide_turn` rows
   (landed 2026-12-23); the Health monitor still lists turns, landed, latency and model.
6. **Its own life is empty by default.** `agenda => []` in the built-in persona: the initiative
   machinery, the learned budget and the "what I'm doing" line all work, and the character has
   nothing to say until the owner writes lines. That is the honest default, and the editor now
   offers starting-point placeholder examples in its fields (2026-12-23), so a house can see the
   shape to fill instead of a blank box.
7. **Voice is the least-tested surface carrying the most personality weight.** Persona voice
   delivery is opt-in (unset = Off) and cloud voices carry mood unevenly (OpenAI speed/
   instructions; Aura-2 wording only). With 2 voice turns a week in the ledger, tuning the
   spoken register from thumbs on screen text is measuring the wrong surface.

**What slice 6 does and deliberately does not do.** It puts the existing face where a clippy
would be — visible, draggable, click-to-open — reusing the associate, the rig, the mood and the
panels store, so there is exactly one character to keep honest. It does not add a floating chat
window, a wake word, proactive popups, or a second greeting: initiation stays opt-in, learned
and silent-mode-safe (slice 4), and a companion that interrupts would break the "never needy"
rule the persona record already states.

**Next, in order.** (a) Persona-name the associate chrome (leak 2) — **done 2026-12-23**: the
spawn label and the closing line name the persona. (b) Show rated/liked by surface in the Guide
pill monitor from the same `guide_turn` rows (leak 5) — **landed**: the monitor's Liked column
reads liked/rated per surface. (c) One server mood projection for face/scene/prompt (leak 4) —
open. (d) Editor placeholders for agenda lines (leak 6) — **done 2026-12-23**: the persona editor
fields carry starting-point placeholders. (e) Decide the canned-speech tint (leak 1) — a policy
call, not a code call. (f) Exercise the voice surface deliberately before tuning its register
(leak 7).

### Slice 7 built on the audit (2026-12-10)

Leak 2's greeting half is done: the associate no longer opens with the stock hello. Its first
line is composed client-side from the persona the shell ships with the panel — name, today's
agenda rotation, the hour, the house mood (`thejawnGreetingLine` in
`public/js/manager/thejawn_companion.js`, pure and `t/778`-pinned) — so the greeting is his
current doings in his register, changing day to day. The canned-speech tint (leak 1) and the
monitor's rated fraction (leak 5) stay open.

**What reaches him now, per source.** `TheJawnGrounding` (`lib/JawnOS/Domain/TheJawnGrounding.pm`)
appends one bounded principal-only line after the persona block and mood words on the action
prompt and the plain-answer prompt. The mapping it joins:

| Source | Already reached him through | Grounding adds |
|---|---|---|
| Evaluations (`guide_turn` verdicts, lessons, action hints) | `guide_turn_lessons` / `guide_turn_action_hint` appended per turn; `persona_audit.pl` offline | The week's top window app, so he knows what you've been asking about without being told |
| Appointments | On-demand tools (`find`, `recall`, `data`, records) and the clothesline's learned day | The next non-private appointment, reduced the Health way |
| Previous conversations | Associate thread window (last 12 user exchanges), server recall, `guide_turn` archive | Nothing new — lessons already carry the rated-good wording; noted so it is not rebuilt |
| Clothesline | Anticipatory rail, learned-day model, `clothesline_current_place` for the jawncode tick | Home/away word from the same place answer, only on a fix fresher than 48h |
| Watch movement | Measure rows on the person's app (`{steps, speed}` in `measures`) feeding `measure walk` | Today's step total as one movement clause |
| Continent | The fixes clothesline clusters into place; the weather home plate it measures against | Nothing direct — coordinates never enter a prompt; the place word is the whole of it |
| Health feelings/prosody | `health_logic_projection` golden facts per surface; the mirror line (person reading) | Nothing — affect stays in its own projection, persona mood stays its own |

**The wardrobe.** Twelve outfits (`plain`, `sweater`, `doctor`, `cap`, `scarf`,
`suit`, `jeans`, `leather_jacket`, `top_hat`, `ballcap`, `toque`, `cowboy_hat`) in
`templates/persona/face.html.ep`, rotated by calendar day in `persona_face.js`
(`thejawnOutfitForDay`): desktop companion and both Guide-pill faces wear the day's, the Now
portrait keeps the doctor. The suit brings a tie. No stored state — the day number is the state.

**His room - now everyone's places.** The Guide pill's stage no longer draws the body outline: a large figure stands in
the chosen character's place for the day (Jawn's room was the first: the cartoon screensaver's house scene rebuilt in static CSS (striped wallpaper, board floor,
night window, lamp, rug, clothesline and watch props from the screensaver's own prop lists)).
Each of the cast now has three environments of its own in
`public/js/character_environments.js`, and the same data drives the cartoon screensaver's
2d walk and 3d look-around, the character bouncing through its own places.
On the desktop his eyes follow the pointer; a rapid shake over him draws a moment of annoyance,
and a window that opens or moves onto him sends him to a clear usual spot, otherwise to
the nearest clear spot, or the quietest one when the desktop is full. The taskbar keeps its edge: he is never placed on the bar or its clock, search box and notification widget.
The figure rests hidden, geometry intact, and returns on every other pill.

### Slice 8 — he keeps himself informed, and occasionally speaks first

**The utility job.** Yes: a slow-loop job (`thejawn utility` in `perl/jobs.pl`, every 15 minutes)
runs `the_jawn_utility_tick`, which reads the slow grounding facts once and banks them in
`__president/the_jawn_grounding`. Prompt turns read the cache while it is under 20 minutes old
and fall back to the live readers when it is missing or stale, so keeping himself informed costs
one pass a quarter hour, not a continent cluster per utterance. Throttled by its own last-run
row; a failed pass leaves the previous cache standing.

**The canned-speech tint (audit leak 1, scoped).** Registry speech coderefs still compose their
own facts, but the dispatch site (`app_action_execute`) now tints the finished line through
`the_jawn_speech_tint`: a short mood tag appended only to digit-free statements under 140 chars,
never to a question, gated by the persona's warmth (pleased) or humor (playful) axis, rotating
hourly. Factual lines, numbers and questions are byte-identical to before — the tint is his
delivery, never his facts.

**Size.** The Guide pill's **Jawn size on the desktop** (Small/Medium/Large/Extra large/Gigantic/
Humungous, per-machine `health/thejawn_companion_size`) sets the companion's drawn size on this
machine; a house-wide row from before the split is the fallback. The shell renders the initial size
and the tab that changed it resizes him live. Gigantic is 192×230 and Humungous 256×307 (the rig's
200:240 shape). A phone draws each size one step down — Medium is the old Small, Extra large is the
old Large, Gigantic is the old Extra large — so he leaves room for the keyboard. The switch and the
size are keyed by the signatorial, so two computers can differ; `@gb::machine_setting_pairs` scopes
just these two settings while the rest of Health keeps its device-class rows. The initiative tick
reads the same machine row before deciding whether a speakerless screen needs a bubble.

**The speech bubble.** When the initiative tick has a line — the rest hint or an agenda line,
under the same padlock, waking-window, mute, claim and learned-budget gates as speech — it now
also writes `__president/the_jawn_bubble`. Every screen showing the companion polls it
(`GET /manager/thejawn/bubble`, a day's currency) and shows the line over his face with quick
replies: **Tell me more** opens the associate on that line, **More like this** / **Less often**
are the learned budget verdicts, × just settles it (`POST /manager/thejawn/bubble/ack`). A
speakerless machine with the companion on can bubble without speaking; a bubbled line counts as
delivered, so no screen repeats it. He is not needier for it: the budget is the same learned
0–3 a day, and a dismissal still silences him.

**The monitor.** The Guide pill monitor now shows liked-of-rated per surface from the same
`guide_turn` verdicts (audit leak 5's display half; inviting more thumbs is still open).

### Slice 9 — noticed things, and a click means the bubble

**Notices.** The utility pass now also evaluates what it just read: an appointment starting
within 15 minutes, a change of place against the previous cache, and 5,000 steps today earn a
`notice` bubble (deduped in `__president/the_jawn_notices_seen`, expiring at the appointment or
three hours on, behind the same padlock and mute gates, never over a just-written bubble except
the appointment itself). Notice acks settle only — no budget verdict rides on factual news.

**Click means bubble.** A single click (or Enter) on the companion toggles his speech bubble:
a fresh server bubble when there is one, his greeting bubble otherwise. A double-click opens
the Guide associate chat, as before — the 260ms beat between them mirrors the associate
button's own single/double disambiguation, so the bubble never flashes first.

### Slice 10 — the bubble knows the edge; conversation stops cutting breaths

**Edge-aware bubble.** `thejawnBubblePlacement` keeps the bubble on the glass: centred on his
face where it fits, nudged sideways at the left/right edges, and flipped below him near the top
(tail up). Re-placed on show, after a drag and on resize.

**Ready for input.** The bubble carries its own input, focused when he was clicked to it (a
poll appearance never steals the caret): Enter sends the words as the associate's next turn
through the same panel, the ⤢ icon just opens that panel, Escape settles the bubble. There is
no Tell-me-more button any more. The "Here, quietly" greeting opener is gone — tired and
early-morning openings are the plain name line.

**Double-click talks.** A double-click opens the associate in conversation mode
(`assistantConversationOn` + listen), mic live between answers, instead of a silent panel.

**Fluid voice retrieval.** Two layers, because neither alone is enough. The recorder's
conversation hangover rises from 1.1s to 1.7s of quiet
(`public/js/manager/help/01_music_speech.js`), so an ordinary breath no longer ends the clip.
And when a clip still ends mid-thought, `thejawnSpeechIncomplete` holds the segment — trailing
conjunction, comma or dangling preposition — reopens the mic at once and joins the next words
into the same turn (up to three holds) before anything is submitted
(`01_assistant_conversation.js`, shared by the browser recorder and the phone recogniser paths
through `assistantConversationHeard`). A complete imperative never waits.

### Slice 11 — variable endpointing, and interruption recognised

**The merge everywhere.** The Help window's converse loop holds and joins mid-thought
segments exactly as the associate does (same judge, same three-hold cap), cleared on
conversation start/end.

**Not stopping to transcribe.** In conversation mode the recorder no longer waits for silence
to learn what was said: while the clip is still recording it snapshots the audio every few
seconds (at most eight per clip) to the existing listen route with `provisional=1`, which
transcribes without filing a prosody row — the final clip still files the turn's one reading.
The provisional words fill an empty composer as they arrive, like the phone recogniser's
partials. Endpointing becomes variable (`thejawnQuietLimitMs`): no provisional yet, the
standing 1.7s; provisional still mid-sentence, 2.6s; provisional reading finished, a prompt
0.9s — so long thinking pauses stop costing dead air once the words are done.

**Barge-in.** The associate's mic used to open 250ms before the estimated end of speech, so
anything said over the answer was simply lost. It now opens up to 1.8s early; words arriving
while `speaking_until` is still ahead are recognised as interruption (noted once per answer),
echo-checked against the guide's own last words as before, and treated as the next turn in
flight — the scheduled re-listen stands down instead of doubling. The house voice itself is a
server-side fork the page cannot stop, so recognition replaces interruption of playback: his
words finish, hers are already heard. The Help window already reopened its mic the moment an
answer landed, so it needed only the merge, not the early open.

<### Slice 12 — a notice may interrupt, in the gap

**Adaptive poll.** While either conversation surface is talking (or the bubble is already up),
the companion polls every five seconds; idle, every sixty (`thejawnBubblePollDelay`). A notice
therefore lands minutes sooner exactly when it matters — mid-conversation.

**Spoken interjection, in the gap only.** A `notice` bubble is spoken once through the
associate's own house-voice path when the mic is not recording; mid-utterance it is held as a
pending notice and flushed at the turn boundary (`thejawnBubbleFlushPending` from
`assistantConversationHeard`, before the guide step runs), so it interjects between turns like
a person, never over the person's words and never mid-held-sentence. Acking, settling or
click-hiding the bubble drops its pending notice. Initiative lines are deliberately not
re-spoken by the companion: the tick already speaks those house-wide, and every screen
re-speaking them would be a chorus, not a conversation.

### Slice 13 — the talking screen owns the initiative voice

**Presence.** While a screen is in a live conversation, its companion beats
`__president/the_jawn_conversation` every poll (`POST /manager/thejawn/presence`);
fresh for 30 seconds. **The tick yields.** After winning its claim and writing the bubble,
the initiative tick finds a fresh presence and stays silent — the screen the person is talking
on speaks the line in the next gap instead of the house voice talking over the conversation
from another room. Without a fresh presence it speaks house-wide as before and stamps the
bubble `voiced`. **No doubling.** The companion's gap-speech now covers rest/agenda kinds
too, gated by that stamp plus an eight-second settle while the tick's own speak lands, and
the flush at the turn boundary honours the same settle. Notices are unchanged.

### Slice 14 — he takes the hint

A pending interjection that cannot get in at a turn boundary — a clip still recording, or an
initiative line inside its eight-second settle — increments a deferral counter on the pending
notice. Re-holding the same bubble on subsequent polls keeps that counter (a new bubble id
starts fresh). At the **second consecutive deferral** the id is marked spoken, the pending
notice is dropped, and the words stay in the bubble: he takes the hint instead of pushing in a
third time. The pure `thejawnBubbleTakeHint` rule (`t/785`) pins the two-turn limit.

### Slice 15 — the living desktop companion

**He reads better.** The mouth path now bends as a whole: a positive curve lifts the corners and
bows the middle down, a negative one frowns, so `annoyed` no longer renders almost like `calm`.
The body gains a shade, a sheen and a soft ground shadow, and the companion carries a CSS drop
shadow, so he reads as a rounded object rather than a sticker.

**Anger is legible.** A stroke across him is judged over a 26px margin, not only on top of the
small box, needs four rapid samples at 1.0px/ms, and the companion shakes for a moment while the
face narrows its eyes, furrows its brows and frowns. Reduced motion keeps the face and drops the
shake.

**Hover is a transition.** `thejawnFaceMount` blends the previous mood into the new one over
420ms; `curious` raises a pair of arms drawn down the body, so hovering opens him up rather than
snapping a pose on.

**He has a life.** Outside hover, drag and an open bubble, `thejawnFaceState` plays a deterministic
idle repertoire — look around, stretch, yawn, wink, dance, doze — one act every 20 seconds for
3.5 seconds (a doze runs six), driven by the slot number alone (no `Math.random`, so a test finds
every act). The floating companion passes `opts.idleBase`, the mount-clock time of the last pointer,
key, wheel or touch event; nothing acts (and the mouth stays as it was) until 30 quiet seconds have
passed, and the act clock then starts at zero so the first act lands on a quiet beat. Any input
re-anchors that clock and stops an act at once. The companion also passes `opts.idlePaused` while
the window is blurred or the tab is hidden, so a background screen never acts; focus re-anchors
the clock and waits the 30 seconds again. Between acts his mouth rests shut on a slower cycle, and
a doze shuts it with his eyes. `opts.attentive` also suspends the repertoire while the person is
with him.

**He looks back.** A still pointer for 2.5 seconds glides the gaze back to centre. Following the
pointer and returning to the person use different easing steps, so the return is a visible glance
rather than a snap; a test pins that the return step is the slower one.

**He looks down.** The pointer aim is normalised against a local span rather than half the glass,
so a pointer below him turns the pupils down (five pixels) and lowers the lids a little instead of
reading as a straight stare; the body dips 1.6px with it. A test pins that a nearby pointer below
produces a real downward gaze.

**He can be tickled off.** A still hover only holds his attention; it no longer winds him up or
makes him run. Rapid pointer movement over him fills a chase meter — about a second and a half of
real back-and-forth — and the meter walks him from perturbed through annoyed to raging with his arms
going. The tickle takes the hint "not here": the desktop overlay steps straight off that spot and
shuns it for a few minutes, while the page face slips off the nearest edge, waits a beat, then peeks
a corner of his face back onto the glass. The pointer finding that peek sends him off again, and the
next peek comes from a different corner; a still pointer holds him at the corner, and a few seconds
after it moves he walks slowly back to another clear usual place rather than the one that was
tickled. When the tickle stops, the meter cools and the mood steps back down to calm. The meter, the
mood ladder, the corner choice and the edge spots are pure helpers
(`thejawnCompanionChaseStep`, `thejawnCompanionChaseMoodFor`, `thejawnCompanionPeekCorner`,
`thejawnCompanionCornerSpot`, `thejawnCompanionHinted`, `placement.tickle_step`), pinned by
`t/777` and `t/1601`.

**A phone has a keyboard.** The glass is the visual viewport. A focused bubble waits out the
keyboard animation and steps him — and the bubble above him — back into the visible band on
`visualViewport` resize or scroll. While the soft keyboard or IME is open — the in-app dock's
`--soft_kb_h` or a native keyboard that shrank the visual viewport — the speech bubble anchors to
the keyboard's top edge across the glass as a fixed strip, the same way the search row lifts
(`thejawnCompanionKeyboardLift`, `thejawnBubbleAnchor`, `.thejawn_bubble_kb`), so it no longer
flashes as the keyed container resizes; when the keys go it returns to its usual size beside or
above him. When any other text field takes focus on a touch screen the
companion dodges to the upper band (about a fifth down) before the keyboard finishes opening, and
returns to the spot it left when the field blurs; a drag during that time wins. The tap beat is
timed by the companion itself (320ms) rather than the browser's `dblclick`, so a slow double tap
cannot open the associate after the single-tap timer has already shown the bubble.

**The hello is shorter.** `thejawnGreetingLine` is now a conversational opener plus the day's
agenda line; it no longer names him, explains what he is, or gives the old drag instruction.

### Slice 16 — the bubble answers in place

The speech bubble is now a small chat of its own. Pressing Enter sends the line to
`/manager/help/ask` — the prose endpoint, not the action one — and the answer appears in the same
bubble; the associate panel does not open. The bubble keeps **one question and one answer**: a new
message replaces the previous question at once, and the new answer replaces the previous answer as
it arrives. A sequence number drops an answer that a newer message has overtaken. The open arrow
still opens the full Guide when something needs a window or a confirmation, and the bubble never
runs an action or confirms a staged write itself.

The two largest sizes, **Gigantic** and **Humungous** (spelled as the person asked), join the
picker at 192×230 and 256×307; a phone draws them one step down. The help topic says both.

### Slice 13 — learning from what you give it (the journal first)

**Built.** Handbook's Journal box gained an opt-in tick, *Let the Guide learn
from this entry* (off until ticked, then remembered). With it ticked, saving
also sends that one entry to the configured Guide model, which returns a
bounded JSON summary in the person's words: how the entry says they feel, and
at most three durable things it states about them — except from a venting
entry (by the person's own account most entries: a rant, a grumble, heat of
the moment), which counts as feeling evidence only, marked venting in the
profile and read by the Guide as mood in the moment, never as settled view,
with no facts taken from it at all. The house keeps only that
derived summary — sealed in the `handbook/journal_guide_profile` setting,
dated, linked to its entry — and files a stated feeling in Health through
`health_feel_write`, so it charts there as well as in the profile. The Guide
reads the profile through one builder (`handbook_journal_profile_block`,
Manager Part26) only while the house padlock is open, only for the principal,
and only on a feelings or who-they-are question; a feeling older than seven
days stops reading as current, and the cached-answer key carries the profile
stamp so forgetting a summary cannot be undone by cache. Today shows the
summary under *What the Guide learned from your journal* with a forget button.
The raw entry is never copied into the profile and never enters a prompt.

**Built (phase 2: venting, then the deterministic adapters).** More
remembered ticks beside the journal tick, each its own opt-in, read the house
records deterministically (no model): *appointments and how long they ran*
summarises the last 30 days of sessions by app, longest session and usual
start daypart; *budget, buys and store sales* summarises the ledger's money
out and in, biggest outflows and largest single outflow, plus till sales
(`type=sale` appointments: count, total, items); *communication metadata*
summarises the same month of email, texts and calls by person — how often,
by which road, and the most recent contact — from the appointment rows the
Mail, Chat and Phone apps write, never a message's words; *the agents' own
turn ledgers* summarise the Guide's answers (count, landed, failed, staged,
ratings, average latency and model) and the coding agent's conversations;
*place* summarises the person's location fixes and the home plates they sit
near. `handbook_house_facts_*`
(Manager Part26) produces the bounded lines, cached six-hourly inside the
same sealed profile under `house`, shown on Today, and forgotten with it.
The profile block builder reads a section only while its tick is on, the
padlock is open, the speaker is the principal, and the question is about
time, money, communication, the agents or place — reverting a tick stops
the read at once even though cached lines remain in store. The store is now
typed: `lib/JawnOS/Domain/GuideFacts.pm` turns the sealed profile into dated
facts with provenance — predicate, typed arguments (digests, enums, numbers),
source adapter, scope, date/ts and an evidence pointer (the entry uuid or the
Handbook setting/section) — and never the raw journal, Notes or message text,
which stays in the profile and is resolved only when a line is rendered. The
rules are declared in `perl/gb/guide_facts.jawncode` and read by the bounded
`datalog_read`/`datalog_eval`: a feeling decays after seven days, a house
section after thirty, identity is durable; only the question's asked topics
select facts; one predicate/value/date is one selected line however many
sources saw it, with corroboration kept; and a venting feeling is mood-only,
tied by its entry pointer, so it can never become a durable identity fact.
`guide_facts_explain` runs `datalog_explain` over the same program and EDB, so
"why does the Guide think that?" answers with a proof chain back to the
observed pointer. `handbook_journal_profile_block` asks the rule path first and
uses its lines only when it succeeds and yields them; the line builders below
remain the fallback, and both render the same prompt text.

**The long haul.** The journal is the first of a family of input adapters, one
per kind of input the person gives the house: where they are (place fixes and
home plates), what their appointments were and how long each ran (the
appointment log), what they budget and buy (the ledger), what they sell (the
store), who they communicate with and how (mail and phone cadence, people),
and what the house's own agents did (the Guide/Coding/Evaluation turn
ledgers). Each adapter is declared in jawncode — its source, its gate, the
typed facts it may derive — so sorting that data stays declarative rather
than buried in prompt prose. Derived facts land in one dated store as datalog
facts with provenance (`datalog_read`/`datalog_eval`/`datalog_explain`,
`lib/JawnOS/Domain/Datalog.pm`): rules then dedupe, decay and answer questions
over them ("what does he value", "how does he spend Sundays") instead of
stuffing raw records into prompts. These gates carry to every adapter:
per-source opt-in, remembered; house padlock; principal only; relevance at
the prompt; and a visible, per-source forget. The grounding line (clock,
place, next appointment, steps) is the seed of the deterministic adapters.

**Built (the free-text and place slices).** The Notes app is the next
free-text source, through the journal's own shape: tick *Let the Guide learn
from your notes* and saving a note sends its words (never the editor's HTML)
to the same bounded extraction, with the same venting rule, the same sealed
profile and the same forget. Place joins the deterministic family: *Let the
Guide read where you have been* summarises the last 30 days of the person's
location fixes and the home plates they sit near, read from the fixes and the
plates' own coordinates and names. The named adapters are now built, and the
datalog fact store is built with them: the adapters' dated facts are evaluated
by the declared rules, explained through `guide_facts_explain`, and rendered
with the line builders kept as the fallback, so the prompt is unchanged while
the rule path is proven.

**Built (message bodies).** Message bodies are the last of the long haul, and
the most private: three independent, off-by-default ticks — *Let the Guide learn
from your email*, *Let the Guide learn from your chat messages* and *Let the
Guide learn from your texts and calls* — each recorded with the moment it was
turned on, so opting in reads only messages that arrive after it and never the
mailbox's past. A body stays sealed in `mailbox` / `appointments`; the house
opens one only for a ticked source, transiently, and keeps only a derived fact
(kind, text, date, source and the message pointer) in its own `messages` map
inside the sealed profile, never the body. The model read is the journal's
bounded shape (no quote, no diagnosis, at most three durable facts), and a
venting message teaches nothing. The Datalog program now injects
`(source_allowed <source>)` for the ticked sections and message sources, and its
`answers` rule requires it, so a mail fact cannot answer while only chat is
ticked even though it stays in the profile. *Learn now from your messages* reads
only what is new; Today lists each source under *What the Guide learned from your
messages* with its own Forget, which removes only that source's facts. Unticking
stops new learning at once and leaves the cached facts until forgotten.

Learning no longer waits for a Guide turn: `guide_learn_messages` is a
fast-pool utility job (`perl/gb/01_state_and_defaults.pl`,
`perl/utility_jobs.pl`) that runs the same bounded learner every quarter hour
when any source is ticked; with none ticked it returns before loading the
learner or calling a model. Ticking a source also switches that job on, and
unticking the last one switches it off.

## Open questions

- **The name.** Jawn is the default and editable; a helper may not change it without the
  principal's confirmation.
- **The helper grant.** "Owner and citizen peers" is confirmed against `Crest.pm`'s session
  privileges (`citizen` / `resident` / `guest`) and peer scopes (`visitor` / `resident` /
  `trusted`). What remains is the shape of a helper grant: which axes a helper may edit, whether a
  guardian may promote when the principal cannot, and where the grant is recorded. The
  elderly-parent case is the test.
- **The silent-mode source of truth.** The sound profile (`mute` / `silence`) is the current
  candidate; a per-device do-not-disturb may be a better gate.
- **How public is the mood?** Shown only in Health, or on the face wherever it appears?
  Slice 6 puts the face on the desktop (opt-in), seeded with the house mood name; whether the
  mood should follow him live while he sits there is still open.
- **The wardrobe.** The doctor is the first outfit; what else, and does context choose it?
- **Should Persona become the default?** Voice mood is opt-in today (unset stays Off). Once the
  mood is tuned, should a fresh device follow the persona until the person chooses otherwise?
- **Cloud voices carry the mood unevenly.** OpenAI can take speed and instructions; Cloudflare
  Aura-2 exposes only speaker/text/format and infers pacing from the text. The mood rides the wording
  there; should the Speech help say so, or should Persona force the house Piper voice?

## Related

`docs/affect-roadmap.md` (feelings, prosody, the Datalog decision) · `docs/roadmap.md` (entry) ·
`docs/AGENTS-agents.md` (the Guide ledger and audits) · `docs/guide-learning.md` and
`docs/guide-learn-bench.md` (why the learner stays pure Perl) · `docs/jawncode.md` (capability language) ·
`docs/AGENTS-facts.md` (data model) · `docs/AGENTS-notes.md` (deep reference, gitignored).
