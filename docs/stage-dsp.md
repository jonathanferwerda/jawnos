# Stage DSP: the engine owns a mode only when the device opts in

This note records the mode-to-DSP slice: `lib/JawnOS/Stage/Dsp.pm`, the sound
driver's `mode` path, the `stage_device.dsp` field and `t/751-stage-dsp.t`. It
is the companion to `docs/stage-roadmap.md` §3.6, §4.9, §5, §9, §15 items
18–19 and §16, and to `docs/stage-devices.md`. The roadmap remains the design.

## Ownership decision

A mode can describe a tone/dynamics shape, but Stage does not assume which
device should implement it. The rule is explicit and per device:

- A sound device **opts in** with `dsp => 'engine'`. Only then does a `mode`
  step build a master-rack plan and write it through the JawnOS audio engine.
- A sound device with `dsp => 'none'` (the default) or no `dsp` field keeps the
  previous behaviour: the mode is **recorded** in the step result and the scene
  is not changed. Nothing is invented.
- A receiver's own DSP preset (`Movie/Action`, `Night`, `Dialogue`) is a later,
  separate per-device adapter behind the same driver contract. When it lands it
  will be another `dsp` value, not a silent fallback inside `engine`.

So the engine wins only where a person registered a device that says the engine
owns its mode. Two devices in one room may make different choices; Stage does
not pick a global winner.

The mapping itself (`JawnOS::Stage::Dsp`) is pure, deterministic Perl — no
Datalog/Prolog, no table read, no setting and no network. `JawnOS::Stage::Mode`
resolves the mode to `values`; `Dsp` turns those values into controls; the
driver decides whether to send them.

## The compiled mapping

The table lives in `lib/JawnOS/Stage/Dsp.pm` so a review reads the whole rule
in one place. The resolver already supplies the mode's `bass`, `center` and
`drc` in `values`; `Dsp` does not restate them.

### Tone: the master EQ

`bass` moves the 125 Hz and 250 Hz faders; `center` moves the 1 kHz and 2 kHz
faders. Both bands are adjacent so the change reads as a shelf rather than a
spike. Every value is clamped to the graphic EQ's travel, **-12 .. +12 dB**.

| Resolved value | Controls |
|---|---|
| `bass => N` | `master_eq.b125 = clamp(N)`, `master_eq.b250 = clamp(N)` |
| `center => N` | `master_eq.b1k = clamp(N)`, `master_eq.b2k = clamp(N)` |

`action` (bass 2) and `party` (bass 3) move the bass bands; `dialogue`
(center 4) moves the centre bands. `movie` and `music` carry no tone value, so
they are neutral.

### Dynamics: compressor, limiter, maximizer

`drc` selects one of three profiles. The names and values are the engine's
master-rack controls (`docs/studio-effects.md`), with the wire units the socket
uses (attack/release in milliseconds; the engine converts them to seconds).

| Control | `wide` | `compressed` | `night` |
|---|---:|---:|---:|
| `master_comp.thresh` (dB) | -18 | -24 | -28 |
| `master_comp.attack` (ms) | 30 | 10 | 8 |
| `master_comp.ratio` | 2 | 4 | 5 |
| `master_comp.release` (ms) | 250 | 150 | 120 |
| `master_comp.mix` | 0.25 | 0.5 | 0.6 |
| `master_limiter.ceiling` (dB) | 0 | -3 | -9 |
| `master_limiter.release` (ms) | 100 | 80 | 60 |
| `master_maximizer.ceiling` (dB) | 0 | -1 | -6 |
| `master_maximizer.loudness` | 0 | 0.35 | 0.2 |

Rationale:

- `wide` preserves transients: a high threshold, a low ratio and an open
  limiter. It is the `action` profile.
- `compressed` narrows dynamics and raises the average level. It is the
  `dialogue` profile and the default when `night` is the mode.
- `night` is the context overlay: it tightens the limiter ceiling and lowers
  the maximizer loudness **further** than `compressed`, so a late-night scene
  stays quiet without changing the content mode's intent.

The ranges these values sit inside are the engine's own: threshold -60 .. 0 dB,
attack 1 .. 200 ms, ratio 1 .. 20, release 50 .. 1000 ms, mix 0 .. 1, ceiling
-24 .. 0 dB, limiter release 10 .. 500 ms, maximizer loudness 0 .. 1. The
master EQ's `b32` .. `b16k` faders are -12 .. +12 dB.

A mode with no tone value and no `drc` produces `ok => 1, controls => []`.
That is the **pending** form: a neutral scene clears the Mode plan and leaves
the transport's own master settings alone. The driver's live write asks for
`neutral => 1`, which returns the two Stage-owned EQ pairs (125/250 Hz and
1/2 kHz) to 0 dB and the dynamics to a neutral profile (dry compressor, open
limiter, no maximizer drive), so the previous scene does not linger on a
running patch. The rest of the graphic EQ and any other control belong to the
house and are never reset by Stage.

### Where `night` comes from

The resolver treats `night` as a context overlay, not as the scene's content
mode. When a scene is `movie` + `action` at night, the effective mode stays
`action` but the night overlay replaces its `drc => 'wide'` with
`'compressed'`. The runner passes the resolved `values` and the effective
`mode` to the driver, so the DSP plan uses the night `drc` even though the mode
name is still `action`. `Dsp` also accepts an explicit `mode => 'night'` and
uses the night profile directly.

## The engine path

For a `sound` device with `dsp => 'engine'`, the sound driver's `mode`
capability:

1. builds the plan with `JawnOS::Stage::Dsp::stage_mode_dsp` from the effective
   mode (`set->{mode}` when present, otherwise the resolved mode) and the
   resolved `values`;
2. builds a second, `neutral => 1` plan for the live write: the Stage-owned EQ
   bands and the dynamics the mode does not name return to neutral, so a neutral
   mode clears the previous scene instead of leaving it on a running patch;
3. if `JawnOS::Audio::Engine::audio_engine_available()` is false, returns
   `ok => 1, applied => 0, skipped => 1` and says the engine is not running —
   an absent engine never fails a scene;
4. otherwise writes each live control with
   `JawnOS::Audio::Engine::audio_engine_param(undef, $name, $value, 'master')`
   — the master rack, never a track;
5. if every write succeeds, returns `ok => 1, applied => 1, skipped => 0` with
   the `controls` list and a speech line (`cleared …` for a neutral mode);
6. if the engine refuses, returns `ok => 1, applied => 0, skipped => 1`, names
   the engine's reason, carries the attempted `controls` (and any
   `controls_applied` prefix) and never claims the DSP change.

The result also carries `driver => 'sound'`, the device, the `mode` capability
and its value, `mode`, and `dsp => 'engine'`.

## Arming the next transport

A recall on a `dsp => 'engine'` device stores the plan it built, live engine or
not, so a later Music/Studio transport can arm the master rack from cold. The
plan is one per-machine settings row:

```
app     = 'stage'
setting = 'stage_dsp_plan'
device  = <machine>          # the recall's target, else stage_store_machine()
value   = { mode, controls: [ { name, value } ], updated }
```

`JawnOS::Stage::Dsp::stage_dsp_remember($plan, $opts)` writes it and
`stage_dsp_pending($opts)` reads it; a missing or malformed row reads as no plan
and never fails the caller. Both take `$opts->{'machine'}` when a recall names a
target, so a plan written for one machine is not armed on another.

The sound driver reports the row it wrote:

| Engine | Result |
|---|---|
| live, every knob accepted | `applied => 1`, `armed => 1` |
| not running, or a knob refused | `skipped => 1`, `armed => 1`, and the speech says the mode is armed for the next playback |
| `dsp => 'none'` device | record-only; no row is read or written |

`armed => 1` never stands in for `applied => 1`: a pending plan is not a claim
that the engine heard the mode. A neutral mode (no controls) is remembered too,
so a recall clears an older plan instead of leaving it armed.

`music_video_audio_master_values` in `perl/Music/04_music_websockets.pl` reads the
plan once for the current machine and merges it with
`JawnOS::Stage::Dsp::stage_dsp_merge_master`: every insert the plan needs joins
the transport's `master` names, a control in the same `name` takes the plan's
value, and a new control is appended. Music's own EQ and normalization controls
the plan does not name stay exactly as they were. With no pending plan the
returned names and values are unchanged. Music reads the plan; it never writes
one.

**The exact limit.** This arms the next Music/Studio **transport** — the `start`
call already accepts `master` names and `master_values`, so the rack exists when
the playback begins. Separately, the **patchbay's own master rack** is now in
the plan: `lib/JawnOS/Audio/Plan.pm` carries a `master` array, Sound's Patchbay
arms its slots, `engine/src/patchbay.rs` builds them on the programme mix, and
the socket's `param target:"master"` reaches them while a patch runs. A recall
for another machine writes that machine's row, so Music must play on that
machine to hear it.

## The receiver adapter

A receiver can own its mode instead of the engine. The device is a `network`
device (generic HTTP or Yamaha YXC) with:

```
dsp     = 'receiver'
presets = { movie => 'Movie', action => 'Action', night => 'Night' }
```

The key is the house mode; the value is the name the receiver uses, kept as
written. A step that sets `mode` (or carries no value and inherits the runner's
`resolved_mode`) is translated to the preset and sent as the `mode` capability.
The result names both: `dsp => 'receiver'`, `mode => 'action'`,
`preset => 'Action'`, and `value` stays the mode the scene named.

- **Generic HTTP.** The device's `commands` map needs a `mode` command whose
  path or body carries `{value}`; the preset replaces it. There is no readback,
  so the step is `assumed => 1`.
- **Yamaha.** The adapter sends
  `<DSP><DSP_Program><Param>preset</Param></DSP_Program></DSP>` and reads
  `Basic_Status` back. A status that reports the same `DSP_Program` confirms the
  step (`assumed => 0`); a different program, or a status with no program, is
  `assumed => 1` with the reason.
- **No preset.** A mode the map does not name is a named error listing the modes
  the device has. A `dsp => 'receiver'` save without a `presets` map, or on a
  non-network driver, is refused by the store.

`dsp => 'engine'` and `dsp => 'receiver'` are mutually exclusive per device: the
engine owns a sound device's mode only where the device opts in, and a receiver
owns its own mode through its preset map.

## Engine-control assumptions

- **The master rack must already be armed by a running session.** For a take,
  a listen or a transport, `param` with `target: "master"` moves a knob on the
  take or Listen that is currently running; a name whose insert is not in that
  rack is queued and ignored, and no session is an error (`no audio session is
  running`). A **patch** is the fourth owner: when the plan's `master` array
  armed the rack, `param target:"master"` reaches it, and a knob for a slot the
  plan did not arm is a named refusal rather than a queued no-op. A Stage recall
  cannot add an insert to a running patch; it can only move the ones the plan
  armed. A neutral mode writes the neutral profile (dry compressor, open limiter,
  no maximizer drive) so the previous scene does not linger.
- **The engine clamps, and so does the plan.** The EQ is clamped by `Dsp`; every
  dynamics value is inside the engine's published range, so a valid scene is
  never rejected for a missing clamp.
- **No readback.** The engine answers the write, not the resulting mix. The
  step is `applied => 1` (the engine accepted every knob), not
  `assumed => 0` proof that the sound is what the person heard.

## What remains open

- Per-room and per-device DSP profiles, and whether a mode may lock a lower
  layer (§15 item 16).
- A readback or confidence check for the engine's own state.
- The roadmap's open question 19 is settled: the engine owns the mode only where
  a sound device opts in; a receiver owns its own mode through `presets`; the
  two do not silently override each other. The native patchbay master rack and
  the receiver adapter are landed.

## Files and tests

| Concern | File |
|---|---|
| Mode → plan table | `lib/JawnOS/Stage/Dsp.pm` |
| Pending plan and master merge | `lib/JawnOS/Stage/Dsp.pm` (`stage_dsp_remember`, `stage_dsp_pending`, `stage_dsp_merge_master`) |
| Mode path and engine writes | `lib/JawnOS/Stage/Driver.pm` (`_sound_step`, `_sound_dsp_result`) |
| Receiver preset adapter | `lib/JawnOS/Stage/Driver.pm` (`_receiver_mode`, the `mode` capability in `_network_step`/`_yamaha_step`) |
| Passes `values`/`resolved_mode` | `lib/JawnOS/Stage/Runner.pm` (`_driver_step`) |
| `dsp`/`presets` validation | `lib/JawnOS/Stage/Devices.pm` (`stage_device_save`) |
| Plan's master rack | `lib/JawnOS/Audio/Plan.pm` (`audio_plan_default`, `audio_plan_normalize`, `audio_plan_valid`) |
| Patchbay rack and live knob | `engine/src/patchbay.rs` (`master_inserts`, `apply_pending`, `render`), `engine/src/socket.rs` (`param_master`) |
| Sound's rack control | `public/js/manager/sound/01_patchbay.js` (`soundPatchMasterGroup`) |
| Music master merge | `perl/Music/04_music_websockets.pl` (`music_video_audio_master_values`) |
| Tests | `t/751-stage-dsp.t`, `t/752-stage-dsp-arming.t`, `t/754-stage-pin-driver.t`, `t/755-stage-receiver-dsp.t`, `t/334-audio-plan.t`, `t/344-audio-patchbay.t` (the engine device/profile settings are machine-scoped: `t/2291-sound-engine-machine-scope.t`); the older sound tests are `t/747-stage-engine-driver.t` |

The audio DSP crate `engine/crates/jawn-audio-dsp` holds the effect/graph/mixer/plan/reverb
layer after the 2026-12-28 engine split; `t/334-audio-plan.t` follows
`engine/crates/jawn-audio-dsp/src/plan.rs`.
