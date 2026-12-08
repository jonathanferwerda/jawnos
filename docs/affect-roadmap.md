# Affect and the Self app — roadmap

**Status:** active. **Settled:** 2026-12-08 on the tree at v0.1.4840.
**Entry point:** `docs/roadmap.md`. Read this for the personable-machine track: what the
Health/Self app records, how the voice's energy is read, and the open Prolog/logic question.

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
  names by the model and cleaned to the closed kind/zone vocabulary.
- `lib/JawnOS/Domain/Feel.pm` holds `health_feel_write`, the one writer the window and the voice
  share. It files a `pos=feel` appointment with `measures {intensity, polarity}`, a `subtype`,
  a `source`, the subject person, and — when a body kind and zone are named — a body-map
  experience, the way Weather writes a reading and a station appointment.

**Voice recording on an unlocked house.**
- A single house-padlock gate at `voice_ingest` refuses a watch/deck clip before whisper when
  `Manager::padlock_global_locked()` is true: no command, no memo, no toggle.
- When the house is unlocked, the voice brain intercepts `health/feel` before the media-padlocked
  app-action bridge and calls `health_feel_write` directly, so an unlocked watch records without a
  media-unlock token it can never carry. The screen keeps its own padlock. This is deliberate: the
  media padlock and the house padlock are different doors.

**Prosody (the acoustic half).**
- `subs::voice_prosody` (`lib/JawnOS/Domain/Ai.pm`) parses a PCM (8/16/24/32-bit) or IMA ADPCM WAV
  into RMS, peak, zero-crossing rate and seconds. It claims no valence — words decide that.
- `voice_ingest` keeps it on the turn's meta; a spoken feeling carries the features in the row's
  `data`, and when the words did not state an intensity, the voice's energy fills it.
- `health_feel_calibration` fits `intensity = a + b·rms` per person from the feel rows that carried
  both a stated intensity and the prosody of the same turn (≥4 pairs, positive slope, memoized ten
  minutes; otherwise the default `rms × 250`). `_feel_fit` is pure and tested.
- `health_prosody_log` records every whole-clip voice turn (`health/voice_prosody`, last 240);
  `health_prosody_recent` / `health_prosody_summary` read it, and the summary compares the window's
  mean energy to the prior seven days for a `low` hint.

**The Mood pill.** Read-only: an SVG line of each turn's RMS over the last week, points marked red
when the summary says the window is low, with the reading count and mean energy. It is a reading,
not a diagnosis.

**One vocabulary.** The body zones, ailments and old-zone aliases live in `Domain::Feel`; the
controller asks for them at the point of use (`t/738` pins this).

## What is not built (ordered)

1. **A real axis on the Mood chart.** Time/day labels or a per-day average, so the trend has a
   dated axis instead of a stretched line.
2. **Wire `low` into anticipation.** `health_prosody_summary()->{low}` is the signal; the
   clothesline/ghost line should consume it and let the person confirm ("you've sounded flat today —
   want to log it?"). The signal exists; the initiative does not.
3. **Valence (polarity).** Not inferred from the voice on purpose. It needs labels (confirmed
   self-reports) and better cues than energy; today the words carry it and the voice carries only
   arousal.
4. **Richer prosody.** Pitch and speaking rate, and a per-person baseline rather than one energy
   line. The features are stored so this can be added without re-recording.
5. **Coverage.** Prosody is watch/deck whole-clip only: the phone's OEM-STT path supplies no audio,
   and IMA stereo reads channel 0. The log is a read-modify-write from forked voice children, so two
   turns landing at once could drop an entry.
6. **Free-text splitting is one model call** over a closed vocabulary; there is no multi-turn
   clarification yet.

## The Prolog / logic question — evaluated, not built

**Canonical decision.** This section owns the house's answer; `docs/stage-roadmap.md` §10.7 applies
it to Stage's mode/level resolver and does not reopen it.

This was the subject of the 2026-12-08 discussion. We are **not** adopting a Prolog-based
natural-language parser, and no logic engine was added. The reasoning, so it is not re-litigated:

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

**If it is pursued**, the first slice is a projection layer, not the language: a `(rule ...)` form
in the same reader, compiled to ground-term facts, queried by a small stratified Datalog
(no `cut`, no negation cycles, bounded, no `eval`) with a golden test that every projection (voice,
Guide, associate, peer, wrist) agrees — the same golden-compare discipline as the app-action flip.
Keep the executor imperative: Prolog backtracking does not undo side effects, and the plan executor
holds writes for confirmation. Embed the engine in Perl; no SWI-Prolog runtime on Termux/Android/
Windows/Docker.

**Trigger to revisit:** the prompt can no longer carry the facts a turn needs, or the projection
gates drift again despite jawncode, or a plan needs search we cannot express in the flat program.

## Open questions

- Is `low` (mean < 60% of the prior week) the right threshold? The Mood pill exists so it can be
  judged by eye before it drives initiative.
- Does the person want a spoken feeling to ask for confirmation, or record at once? Today it
  records at once (speaking it is the act).
- Which surface gets the next native pilot — the voice path or the Self window — and does
  anticipation speak first or wait to be asked?

## Related

`docs/roadmap.md` (entry) · `docs/stage-roadmap.md` (the mode/level application) ·
`docs/jawncode.md` (the capability language and its closed-term VM) ·
`docs/AGENTS-facts.md` (data model) · `docs/AGENTS-records.md` (appointments and repairs) ·
`docs/AGENTS-agent-work.md` (worktree, checkpoint, landing).
