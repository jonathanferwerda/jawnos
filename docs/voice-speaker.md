# Speaker identity — the voice profile

**Status:** first slice built 2026-12-10; busy-room diarization and gate
slice built 2026-12-22. The first slice is a measurement plus the wiring that
lets a voice turn name its speaker and say so to the Guide. The busy-room
slice adds offline diarization and a cluster-level duration/margin gate.
Neither is authentication, and a match is still a hint.
**Home:** this document owns the speaker embedder, the profile rows and the
threshold; `docs/affect-roadmap.md` ("Who is speaking — findings") owns the
product question. The model is a biometric template: the privacy rule below is
part of the design, not a later review.

## What is wired

- A whole watch/deck clip that is already through whisper and prosody is also
  measured, when at least one profile is enrolled and the embedder is staged
  (`lib/JawnOS/Domain/Ai.pm`, `voice_ingest`). The match rides on the turn's
  meta as `speaker`; a score below the threshold names nobody.
- The desktop/dictation microphone follows the same measurement. `/manager/dictate`
  embeds the prosody WAV in its off-request child (no database handle there) and
  matches in the parent, returning the match hash as `speaker`. The Guide and the
  window associate forward that hash on the next `/manager/help/act` turn, and the
  action merges `voice_speaker_prompt` into the system prompt; a near miss is
  silent. The client's `speaker` is narrowed to a few scalars and can never raise
  the relation or change the tool list. The audio is not kept, and a missing model
  leaves the transcript untouched.
- The voice conversation is keyed to the matched person when there is one
  (`voice_conversation_for`), so a person's watch and phone share one thread.
  A turn with no match keeps its device key.
- The persona gets the matched person's row (relation and name), not only the
  device's owner, and the Guide prompt gets one line:
  `The voice sounds like <name> (similarity N%). Treat that as a hint from the
  voice, not proof: if the words name a different person, trust the words.`
- The browser/Help Guide was already told the session's privilege; it now gets
  the session's person too and adds `You are speaking with <name>.`
- A first-person identity question (`what's my name?`, `who am I?`) that reaches the
  voice action executor's generic `lookup` path is answered from the turn's speaker
  hint (`speaker.name`) as `You're <name>.`; with no confident hint it is a bounded
  clarification, never a broad records/app search. The hint is not proof and two
  voices share one room, so the executor does not guess the device owner and does not
  recite the raw `apps: ...` match list as speech (that dump was the observed failure).
- The Intelligence Guide's pill enrols a voice from its own microphone: a few
  seconds are converted to one 16 kHz mono WAV and embedded in the off-request
  child, and the parent writes one sealed profile for the person chosen in the
  picker (`persona_voice.js`, `action_92406`). The pill also lists the enrolled
  profiles and forgets one, and carries the switch below. When the recorder or
  the model is missing the pill says which, and offers no button.
- `voice/speaker_id` = `off` stops every naming without deleting a profile; the
  pill's switch writes it. The threshold still has no UI.
- `voice_profile` (schema + migration) holds one sealed embedding per person
  and microphone. Nothing else is stored; the clip is still dropped after
  transcription.

## Busy-room slice: diarize, then match the cluster (built 2026-12-22)

A room clip can hold several voices, so the whole-clip embedding is not
equipped to decide whether the speaker is the owner. This slice adds an offline
diarization path and a cluster-level gate:

- `jawn-speaker --diarize --model EMBED.onnx --seg-model SEG.onnx -f clip.wav`
  (`engine/src/bin/jawn_speaker.rs`, `engine/src/speaker.rs`) runs
  `SherpaOnnxOfflineSpeakerDiarization` from the same sherpa-onnx v2.0.3 C API:
  pyannote segmentation, the speaker embedding model and fast clustering. It
  returns timed segments and, per local speaker cluster, the embedding of that
  cluster's concatenated segment audio (`speaker_math::cluster_samples`).
  Options: `--num-speakers N` (recommended when known; overrides the clustering
  threshold), `--cluster-threshold F` (default 0.5), `--min-duration-on` and
  `--min-duration-off`. Diarization needs 16 kHz audio; another rate is refused
  by name, and the Perl path converts clips to 16 kHz first.
- The segmentation model is a download beside the embedding model, at
  `~/.local/share/jawnos/speaker/sherpa-onnx-pyannote-segmentation-3-0/model.onnx`.
  `JAWNOS_SPEAKER_SEG_MODEL` or the `voice/speaker_seg_model` setting overrides
  the path. Review its licence in `docs/THIRD-PARTY.md` before shipping it in an
  image. `voice_speaker_diarize_available()` requires the binary and both
  models.
- The diarizer knows no names. `voice_speaker_diarize()` runs the binary and
  returns `{rate, seconds, num_speakers, segments, speakers}`;
  `voice_print_gate_from_clusters()` compares each cluster's embedding to the
  profiles and returns `{gate, reason, speaker, similarity, cluster_margin,
  identity_margin, ...}`. `voice_print_gate()` chains the two and carries the
  diarized shape; it honours `voice/speaker_id = off`.
- **The gate rule is fail-closed.** Only the given `person_uuid`'s profiles can
  open it. The candidate cluster must last at least 1.5 s
  (`$VOICE_GATE_MIN_SECONDS`), its similarity must be at or above the threshold,
  its identity margin over the best other-person profile must be at least 0.08
  (`$VOICE_GATE_MARGIN`), and its cluster margin over the next-best cluster's
  owner score must be at least 0.08. A below-threshold, short, ambiguous or
  profile-less clip returns `gate => 0` with a `reason` (`below_threshold`,
  `too_short`, `ambiguous_identity`, `ambiguous_cluster`, `no_owner_profile`,
  `no_speaker_clusters`; `off` when the switch is off). It is a hint for a
  non-authentication policy gate, never proof, and never raises privilege.
- **The gate is wired and off by default.** Sound -> Voice (and the taskbar Sound
  widget's wake row) carries **Only answer when it's me** beside the wake word:
  `voice/only_me` in `voice.json`, default off. When it is on, watch/deck
  commands (`voice_ingest`, not memos) and the Guide's microphone/listener turns
  (`/manager/help/listen`, with `gate_only=1` for the desktop listener's pre-ask
  check) ask `voice_print_owner_gate`: the diarized owner cluster must pass the
  same rule. A refused turn is dropped (watch/deck acknowledge the clip so the
  device deletes it; the desktop stays silent; the browser returns `refused =>
  'only_me'` and does not fall back to the rolling transcript). A missing
  diarizer, segmentation model or owner profile refuses rather than guessing.
- **Reinforcement is bounded and explicit.** `voice_print_reinforce` adds one
  more sample only when the clip matches the person's existing profiles at
  `$VOICE_REINFORCE_THRESHOLD` (0.70) with `$VOICE_REINFORCE_MARGIN` (0.10) clear
  of other enrolled people, and only up to `$VOICE_REINFORCE_MAX_PER_MIC` (5)
  rows per person and microphone; otherwise it refuses with `below_threshold`,
  `ambiguous_identity`, `full` or `not_enrolled`. Display -> Accessibility
  **Reinforce voice**, `perl scripts/voice_speaker.pl --reinforce`, and
  `POST /manager/intelligence/voice` with `op=reinforce` are the opt-in doors.
  Turns still never reinforce on their own.
- Command line:

```sh
perl scripts/voice_speaker.pl --diarize --wav clip.wav
perl scripts/voice_speaker.pl --gate --person-uuid UUID --wav clip.wav
```

The limits are the honest ones: diarization is offline (whole clip), overlapping
segments are kept in both clusters (that audio is duplicated), and overlapping
talk with several voices is still the hard case. A single clean speaker is still
the reliable input; the gate refuses rather than guessing.

## Does the profile learn from every turn?

No. A voice turn measures a match; it never rewrites `voice_profile`. Profiles
change only on the explicit enrolment (`perl scripts/voice_speaker.pl --enroll`
or the Guide pill's **Record and enrol**) and `--delete`. Enrolling another clip
is the supported way to strengthen a profile: rows are kept per enrolment and
microphone, and `voice_print_match` takes the best score over all rows.

Online adaptation is deliberately not built: absorbing every turn would let a
mis-named turn, another voice or a recording poison the template, and a confident
match would then feed itself. The explicit **Reinforce voice** door above is the
bounded opt-in: a high-confidence match with an identity margin, five samples
per person and microphone, and Forget or `--delete` as the reset.

## The embedder

`jawn-speaker` is a separate binary in `engine/`, behind the same `sherpa`
feature as `jawn-asr` (same v2.0.3 C API, no new crate, no C library in the
default engine):

```sh
SHERPA_ONNX_LIB_DIR=/path/to/sherpa-onnx-v2.0.3-linux-x64-shared/lib \
  perl scripts/build_engine.pl --features sherpa
```

A sherpa build stages `perl/audio/jawn-speaker` beside `jawn-asr` and the shared
libraries, with an `$ORIGIN` rpath. The default and `--if-stale` builds adopt
the staged libraries, so a pull rebuilds the speaker embedder with the engine.

The model is a download, not a build. The first choice is WeSpeaker's
`wespeaker_en_voxceleb_CAM++` (Apache-2.0; ~29 MB, 512-dim, English):

```sh
mkdir -p ~/.local/share/jawnos/speaker
curl -L -o ~/.local/share/jawnos/speaker/wespeaker_en_voxceleb_CAM++.onnx \
  https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/wespeaker_en_voxceleb_CAM++.onnx
```

`JAWNOS_SPEAKER_MODEL` (or the `voice/speaker_model` setting) overrides the
path. The model's licence is reviewed in `docs/THIRD-PARTY.md` before it ships
in an image; a different family is a new file, not a new binary.

One WAV embeds to one JSON object:

```sh
perl/audio/jawn-speaker --model ~/.local/share/jawnos/speaker/wespeaker_en_voxceleb_CAM++.onnx -f clip.wav
{"dim":512,"rate":16000,"seconds":2.299,"embedding":[...]}
```

## Enrol, measure, remove

```sh
# The explicit opt-in: one sealed row for this person and microphone.
perl scripts/voice_speaker.pl --enroll --name "Jon Ferwerda" --wav clip.wav --mic desk

# Measure any later clip. The shape is the one a person reads:
perl scripts/voice_speaker.pl --wav later.wav
{"ok":1,"speaker":"Jon Ferwerda","nearest":"Jon Ferwerda","person_uuid":"...",
 "similarity":0.78,"probability":0.78,"percent":78,"threshold":0.55,
 "profiles":2,"dim":512,"seconds":3.2}

# A self-contained measurement, without the house rows (fixtures, a probe box).
perl scripts/voice_speaker.pl --enroll --name speaker-a --wav a.wav --profiles /tmp/voices.json
perl scripts/voice_speaker.pl --wav b.wav --profiles /tmp/voices.json

perl scripts/voice_speaker.pl --list
perl scripts/voice_speaker.pl --delete --person-uuid UUID
```

`probability` is the model's cosine similarity shown as a fraction, not a
calibrated posterior; `percent` is the same number for display. The threshold
defaults to 0.55 and can be set house-wide in the `voice/speaker_threshold`
setting (0.x) or per call with `--threshold`; it has no UI yet. `voice/speaker_id`
= `off` turns the naming off from the Guide pill's switch (or the setting by
hand) and keeps the profiles.

In Intelligence, the Guide pill's **Recognise your voice** does the same enrolment
from the window's microphone: choose the person, name the microphone, press
**Record and enrol**, and speak for a few seconds. The clip is converted,
measured and dropped; only the sealed vector is written. Each profile is listed
with its microphone and day and **Forget** removes it. **Let the Guide tell who
is speaking from the voice** is the `voice/speaker_id` switch.

**Measured on the public sample speakers** from the same release, one enrolment
clip per speaker and a different test clip: same speaker 0.83 and 0.75, the
other speaker 0.34 and 0.39. That is the separation the 0.55 default sits in.

## Privacy and limits

- **Never authentication.** A recording can be replayed. A match may choose a
  name for the reply, the persona relation and the Health attribution; it may
  not raise privilege, unlock, or satisfy a confirmation. The policy gate is
  still the door.
- **Enrolment is the opt-in.** A profile is written only by the explicit
  `--enroll` or the Guide pill's **Record and enrol**, both of which say so. It
  is sealed with the session's suds/house key (`secret_seal`), listed without its
  vector, and deletable per person or per row. The audio itself is not kept.
- **Per-microphone.** A watch's close mic and a room mic are different
  channels. Enrol and measure on the same channel; the profile's `mic` column
  exists so a later slice can filter by it. Measure on the house's own clips
  before trusting a different threshold.
- **One speaker per clip for the whole-clip paths.** The original measurement
  still embeds the whole clip as one vector. The busy-room path uses
  `jawn-speaker --diarize` to label local clusters and match each separately;
  overlapping talk is duplicated into both clusters and is still the hard
  limit. Diarization (`sherpa-onnx-offline-speaker-diarization`) is now wired
  for that path; a calibrated posterior is still open.
- **A near miss is silent.** Below the threshold the measurement reports
  `nearest` and the score but leaves `speaker` empty, so a stranger is not
  turned into somebody.

## The patch-cord check (UM2 loopback)

The table's Behringer UM2 has its headphone output patched into its instrument
input. That is a known-good channel for exercising the whole path: play a clip
out the card and record it back in, then embed the recording.

```sh
# record the loopback while the clip plays (card 1 on the table)
arecord -D hw:1,0 -f S16_LE -r 16000 -c 1 -d 4 /tmp/loop.wav &
aplay -D hw:1,0 /tmp/clip.wav
perl/audio/jawn-speaker --model MODEL -f /tmp/loop.wav
```

The recorded copy is a different channel from the original only if the model
and the card resample differently; what it proves is capture → embed → compare
on the real machine. A person's own enrolment needs their voice once, through
the same microphone that will hear them later.

## Tests

`t/voice-speaker.t` covers the cosine/probability maths, a stand-in embedder,
enrol/list/measure/delete against a sandbox database, the threshold's refusal to
name a stranger, the person-keyed conversation, the prompt line and the two
wiring points. The busy-room slice adds a stand-in diarizer and cases for the
duration rule, below-threshold refusal, identity and cluster margins, the
diarize-then-gate path and the `off` switch; the Rust cluster slicing is tested
by the default `cargo test` (`speaker_math`) and now lives in
`engine/crates/jawn-audio-core/src/speaker_math.rs` after the audio crate split.
`t/voice-speaker.t` follows the moved paths. `t/voice-speaker-desk.t` covers the dictation path: the client's
narrowed parameter, the prompt merge, the act action's clamp and the client
forwarding. `t/health-voice.t` covers the Guide pill: the clip conversion, the
route's enrol/forget/switch, its refusals and the two states it renders. The Rust
maths is tested by the default `cargo test`; the binary itself is exercised on a
real model and on the table's loopback.
