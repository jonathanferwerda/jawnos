# Bench — a Pico 2 W as multimeter, logic analyzer and audio-band scope

> **Entry point:** `docs/roadmap.md`. **Status:** planned — 2026-12-31; 5 slices seeded with write paths, dependency edges and estimates.
> **Single home:** the Bench instrument (Pico 2 W probe firmware, transport, measurement model,
> calibration, Bench page and the Design app hook that promotes a reading to a part field).
> **Not this season's critical path.** The season plan stays `docs/roadmap.md`.

The Design app (`docs/design-roadmap.md`) calculates from part parameters and marks each value
`datasheet`, `measured` or `guessed`. Nothing in the house can currently **measure** a part, so
the measured rung is empty. A Pico 2 W already in the tree's firmware pattern can be a good
low-voltage workbench instrument: DC volts/amps/ohms, a digital logic capture and decode, and
an audio-band scope for rails, PWM and motor/servo signals. Measuring a part promotes its
fields from `datasheet` or `guessed` to `measured`, and the analyses re-run on real numbers.

---

## 1. Charter

1. **Low-voltage bench instrument only.** No mains; fused/shunted inputs and divider isolation
   are part of the design, not an option. Battery packs are handled by the book.
2. **Honest capability.** 12-bit ADC at audio-band rates is a useful scope for power rails,
   PWM and servos — not for fast edges. The help topic says what it is and is not.
3. **One measurement model.** Every mode produces a timestamped reading with unit, channel,
   device and calibration id; readings are stored, listed and can be attached to a part or a
   design.
4. **Calibration is recorded per device.** A known reference produces offsets stored with the
   device; a reading without a calibration record is marked uncalibrated, never silently
   trusted.
5. **The Design app is a consumer.** Design offers "measure this part" and a "promote to
   measured" action; Bench never reaches into the design document directly.

---

## 2. What already exists (do not rebuild)

| Need | Existing code |
| --- | --- |
| Pico 2 W firmware pattern and OTA staging | `jp/alarmclock` (Pico 2 W), `docs/AGENTS-firmware.md:10-14`, skill `firmware-ota`, `scripts/stage_firmware.pl` |
| Pico BLE identity / NUS bridge | `docs/AGENTS-firmware.md:162-167`; BLE bridge and `board_config` relay over BLE or `/watch` |
| App page / route / registry / help topic | `docs/AGENTS-agents.md:298-301`; `t/63-js-parts.t`, `t/58-route-contract.t`, `t/11-help.t` |
| WebSocket push and window channels | existing `Websocket` worker and the per-app console command pattern (`marker_ai` console channel) |
| Reading storage and export | `appointments` file rows and the app folder under `photo_location`, as Marker sessions use; part library table planned in `docs/design-roadmap.md` slice 6 |
| Board parameters in firmware | `board_pins_components` / `board_pins_probe` pattern in `jp/alarmclock` |

---

## 3. Architecture

- **Firmware**: a new sketch `jp/benchprobe` (Pico 2 W) speaking a compact framed protocol
  over USB CDC and BLE NUS; the bridge already carries per-board config, so pin/range config
  rides the same `board_config`-style record. Modes: DC meter, resistance/continuity,
  digital capture, ADC scope, signal source.
- **Transport/domain**: a `Bench` domain module + device record (calibration, ranges, mode);
  samples stream to the page over the existing WebSocket/capture channel; readings persist as
  rows and (for traces) small attachment files.
- **App page**: `Bench` (`templates/bench.html.ep`, `public/js/manager/bench.js` + parts) with
  a live readings panel, a trace chart (Canvas, no new library), calibration and a log; the
  Design app reads the log through the domain API for the "promote to measured" action.
- **No new table if the part library row can carry the reading**: readings are `appointments`
  rows with `app = 'bench'` and a JSON file payload, matching how Marker stores drawings; if
  querying by part is needed, a small `bench_readings` table is added with schema documented
  through `scripts/agent_help.pl --schema`.

---

## 4. Build slices

The sections below are parsed by `scripts/roadmap_slices.pl` into child jobs under its roadmap
job. Nothing here is built yet.

### Slice 1 — Bench probe firmware and transport

**Estimate:** 4d

- **Firmware:** add `jp/benchprobe` (Pico 2 W), `VERSION`, `board_pins`/range config, a framed
  USB CDC + BLE NUS protocol (mode select, sample burst, trigger, calibration write, device
  info), and OTA staging via the firmware-ota skill (`scripts/stage_firmware.pl`).
- **Transport/domain:** `Bench` domain device record, discovery/selection through the
  existing bridge/WebSocket channel, and a bounded sample stream to the page with backpressure.
- **Tests:** protocol framing/parse fixture, a round-trip config test and a simulated device
  feed into the domain; firmware staging checked by the firmware tests.

Exit: a Pico 2 W probe enumerates as a Bench device, accepts a mode/config, streams samples
to the server, and its firmware is built and staged through the house path.

### Slice 2 — Measurement model, calibration and the Bench page

**Estimate:** 3d

- **Model:** readings (time, unit, channel, value, device, calibration id, quality) stored as
  `appointments` rows (`app = 'bench'`) with JSON payload; trace bursts as small attachment
  files; uncalibrated readings marked as such.
- **Calibration:** a reference entry flow with offsets per range stored on the device record;
  re-calibration history.
- **Page:** new `Bench` app page and route with a live reading, a trace chart (Canvas), a
  log and a calibration panel; help topic describing the capability and its low-voltage limit.
- **Tests:** reading/unit/calibration validation, page template/route pin, storage round-trip.

Exit: readings and traces from the probe are stored with unit, time and calibration, visible
on the Bench page, and an uncalibrated reading is clearly labelled.

### Slice 3 — Multimeter and logic analyzer

**Estimate:** 4d

- **Meter modes:** DC voltage (divider + clamp), current (shunt/INA226), resistance and
  continuity (current source), temperature; range selection, auto-range where safe, an input
  over-range warning.
- **Logic capture:** PIO digital capture on 8–16 channels with a sample-rate setting, a
  trigger edge and a decoder pass for UART, I²C, SPI and PWM; the decoded transactions listed
  beside the waveform.
- **Tests:** fixture captures for each decoder, range/unit math, an over-range warning path.

Exit: DC volts/amps/ohms/continuity/temperature read accurately against a reference, and a
logic capture decodes UART, I²C, SPI and PWM with the transactions beside the trace.

### Slice 4 — Audio-band scope and signal source

**Estimate:** 3d

- **Scope:** ADC sampling with a trigger (edge/level), timebase and vertical scale, a 10×
  attenuator path, a measured bandwidth/limit note shown in the UI; trace view with cursors
  (volts, time).
- **Signal source:** PWM/DAC test tone, servo pulse and a simple clock output for testing a
  board without a second instrument.
- **Tests:** trigger fixture, timebase/vertical scale math, a labelled limit check in help.

Exit: an audio-band signal is captured with a stable trigger, scaled correctly with the
attenuator, and the instrument states its bandwidth and input limits.

### Slice 5 — Design integration and the "measured" rung

**Estimate:** 2d

- **Promote to measured:** from a Bench reading (or a trace's DC/AC summary), attach the value
  to a part field or a design parameter with provenance `measured`, the device and calibration
  id, and the timestamp; Design analyses re-run and show what changed.
- **Measure this part:** a Design action that opens Bench pre-set to the part's expected range
  and unit; results land as candidate fields for confirmation.
- **Safety notice:** a once-per-device low-voltage notice and the printed limit in the packet
  when measurements feed an analysis.
- **Tests:** provenance promotion (a measured field requires a reading and calibration id), a
  mocked reading promoting into the Design document, and re-run/stale behavior.

Exit: a reading from the probe becomes a `measured` part field with device, calibration and
time, and the Design analysis re-runs on it showing the change from the datasheet value.

---

## 5. Build order and parallel tracks

Dependencies live on the board (`scripts/agent_jobs.pl gate` on the slice ids) and are
repeated here. Bench slice 1 blocks the rest; slices 3 and 4 run in parallel after slice 2.

| Track | Slices | Write window |
| --- | --- | --- |
| Firmware/transport (blocks all) | 1 | `jp/benchprobe/` (Pico 2 W sketch), `lib/JawnOS/Domain/Bench.pm` |
| Model/page (after 1) | 2 → 3, 4 | `templates/bench.html.ep`, `public/js/manager/bench.js`, `public/js/manager/bench/00_page.js`, `lib/JawnOS/Domain/Bench.pm` |
| Meter/logic UI (after 2) | 3 | `public/js/manager/bench/01_meter.js` |
| Scope UI (after 2, parallel with 3) | 4 | `public/js/manager/bench/02_scope.js` |
| Design integration (after Design 5 + 6) | 5 | `lib/JawnOS/Domain/Bench.pm`, `lib/JawnOS/Domain/Design/Parts.pm`, `public/js/manager/design/05_library.js`, `public/js/manager/bench.js` |

- **Edges:** bench 2→1, bench 3→1+2, bench 4→1+2, bench 5→ Design slice 5 (`00001059`),
  Design slice 6 (`00001060`), bench 2 (`00001074`).
- **No direct writes into Design:** Bench promotes readings through the Design part-library
  domain API, so bench slice 5 lands after Design slices 5 and 6.

## 6. Verification

- Each slice ships its `t/` test and the help topic update; firmware changes go through the
  firmware-ota skill and staging.
- `perl scripts/docs_for_change.pl --staged` and the docs gate run before landing; update this
  doc and `docs/roadmap.md` in the same change.
- Landing through the queue only: `scripts/land_enqueue.pl --trunk working --wait`.
