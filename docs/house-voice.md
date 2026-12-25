# House voice: corpus, advisory evaluation and fallback inventory

Status: seed, 2026-12-25
Source: docs/ferwerda-charm-roadmap.md (Slice 4)

## The boundary

Humor aims at the machine, the confusion or the situation — never at identity,
speech, ability, accent or knowledge. Every error still says what happened and
what to do next; a joke is optional, and an on-brand line does not have to be
funny.

## Canonical no-usable-speech line

`You're just mumbling — no usable words in that clip. Try again, or type it.`

- Server helper: `help_voice_no_speech_line` in
  `lib/JawnOS/Controller/manager_help.pm` (the `POST /manager/help/listen` route).
- Browser mirror: `helpVoiceNoSpeechLine` in
  `public/js/manager/help/02_converse_coding_wiring.js`.
- Used only for an empty clip or a transcription with no usable words. It
  always offers a retry and the text path. It is never used for an accent, a
  stutter, a parsed prompt the Guide misunderstood, or repeated misunderstanding;
  those get the prompt/retry path.

## Corpus and advisory evaluation

- `qa/voice/voice_corpus.json` — 20 curated fallback lines labelled
  `voice_flat`, `voice_corporate`, `voice_verbose`, `voice_cruel` and
  `voice_on_brand`, covering misunderstood prompt, no usable speech, no model
  selected, remote machine offline/error, timeout, permission denied and
  playback failure.
- `scripts/voice_charm_eval.pl` — advisory only. It scores a line from
  transparent features (generic failure wording, apology/corporate phrasing,
  jargon, ritual padding, length, second-person insult, whether the line names
  the situation and a next step) and prints the advisory label, confidence,
  signals and per-label scores beside the expected label.
  - `perl scripts/voice_charm_eval.pl [--json]`
  - `perl scripts/voice_charm_eval.pl --text "a line" [--json]`
  - `perl scripts/voice_charm_eval.pl --inventory [--json]`
- A label mismatch is reported and never exits non-zero; there is no blocking
  sarcasm regex and no landing gate in this slice. Test: `t/2172-house-voice.t`.

## Fallback inventory

`qa/voice/fallback_inventory.json` lists every high-value moment with its file,
symbol, disposition and text. `house_voice` rows must contain the named copy;
`accepted` rows carry a reason.

| Moment | Where | Disposition |
|---|---|---|
| Misunderstood prompt | `06_prompt_calibration.js` `embeddedPromptError` | house voice: prompt did not compile, reword or pin a simple action |
| No usable speech | `manager_help.pm` `help_voice_no_speech_line`, `02_converse_coding_wiring.js` | canonical mumbling line with retry and text path |
| No model selected | `06_prompt_calibration.js`, `manager_help.pm` | says the setting and Configure, Plat, then try again |
| Remote machine offline/error | `Manager/Part28.pm` `guide_play_music_machine_result` | accepted: pinned machine-facing contract (t/740, t/741) plainly names the machine; the stage wrapper carries the voice |
| Timeout | `02_converse_coding_wiring.js` `jawnClipSend` | names the transcription service, retry or type it |
| Permission denied | `configure/18_accessibility_sensors.js` | accepted: already names the exact grant and phone app path beside the permission control |
| Playback failure | `help/01_music_speech.js` `helpMusicResume` | dry player status with retry and the Music app path |
