# jawnos-wakeword

The desktop's always-on gate. It is the watch's model, not a second one:

| Piece | Where |
| --- | --- |
| Model bytes | `jw/hey_jawn_model.h`, `jw/jawn_do_model.h`, `jw/vad_model.h` |
| 40-feature front-end | `~/jawnos-fw/watch-libs/micro_features` |
| Interpreter + kernels | `~/jawnos-fw/tflm-src/esp-tflite-micro` (built for the host) |

`build.sh` compiles those into one small binary. The listener
(`desktop/jawnos_desktop/voice.py`) reads the microphone, writes 16 kHz mono s16le
frames to the binary's stdin, and acts on its lines. The microphone may be the
system default, a named PipeWire/ALSA source, or `engine`: that follows the
`jawnos-audio` patchbay's bound input node (`plan.inputs` from its status
socket), so the gate shares the microphone the engine already captures and
reopens when the plan changes.

```
READY <mode> <cutoff>    the model is loaded; audio may be fed
PROB <0-255>             one per inference (10 a second), for status/test
WAKE <0-255>             the five-window average crossed the cutoff
ERROR <text>             the model could not load; exit 2
```

## Build

```sh
./build.sh                       # -> ~/.local/state/jawnos/jawnos-wakeword
./build.sh --fw ~/jawnos-fw --out /tmp/wakeword
```

The flags mirror the firmware build, not a host default: `TF_LITE_STATIC_MEMORY`,
`-fno-exceptions`, and the vendored flatbuffers/gemmlowp/ruy/kissfft headers. The
front-end settings live in `jawn_micro_features.cpp` and must not drift from
training (16 kHz, 30 ms window, 10 ms step, 40 channels, PCAN, 125–7500 Hz).

The installer does not build this: a compiler and the `jawnos-fw` checkout are
only needed once someone turns the listener on. `jawnosctl voice build` is the
supported path.

## Why not a Python TFLite binding

The desktop tree is deliberately stdlib-only. A Python route would add numpy +
a wheel whose names differ per distro (`tflite-runtime`, `ai-edge-litert`,
`tensorflow`), and the front-end would have to be reimplemented in Python.
Compiling the firmware's own C/C++ is the smaller surface and guarantees the
features are identical to the ones the model was trained on.

## Limits

- `jawn_do` is still the same bytes as `hey_jawn` (see
  `docs/voice-wake-words.md`), so it fires on "Hey Jawn".
- The model is a near-field model. A laptop mic at 1–2 m is fine; across a room
  it inherits the same critical-distance wall the Pico notes describe.
