# whisper.cpp on the iGPU (Vulkan)

`scripts/whisper_build.pl` builds a second whisper.cpp binary with ggml's Vulkan
backend, so subtitle generation can use an Intel or AMD iGPU on Linux instead of
the CPU. It is a separate build beside the CPU tree, not a replacement: the
existing `~/whisper.cpp/build/bin/whisper-cli` is never configured or written.

## What it does

- Resolves the source from `JAWNOS_WHISPER_SRC`, else `~/whisper.cpp`.
- Checks that the source has a `GGML_VULKAN` CMake option. If it does not, the
  script prints the source commit/version and stops; it does not patch the tree
  or guess.
- Checks CMake, a C and C++ compiler, `glslc`/shaderc, the Vulkan headers,
  the SPIR-V headers, `vulkaninfo`, and a Vulkan device from
  `vulkaninfo --summary`.
- Configures a separate directory (default `<source>/build-vulkan`) with
  `-DGGML_VULKAN=ON -DWHISPER_BUILD_EXAMPLES=ON -DWHISPER_BUILD_SERVER=ON
  -DCMAKE_BUILD_TYPE=Release`, then compiles with at most four jobs, under
  `nice -n 10`.
- Verifies that `build-vulkan/bin/whisper-cli` starts, prints the Vulkan device,
  and writes the marker described below.
- Refuses `build/` as the build directory, including anything inside it.

The CPU build stays usable throughout. A failed configure or compile prints the
error tail and exits non-zero; the CPU binary is not touched.

## Requirements (Arch / Manjaro)

The script names these when something is missing and exits non-zero; it never
installs packages:

```
sudo pacman -S --needed vulkan-headers spirv-headers shaderc glslc vulkan-icd-loader vulkan-intel vulkan-tools
```

`vulkan-tools` supplies `vulkaninfo`; `vulkan-intel` supplies the Intel ICD
(`vulkan-radeon` is the AMD equivalent). `spirv-headers` supplies
`/usr/include/spirv/unified1/spirv.h` and the `SPIRV-Headers` CMake config that
ggml's Vulkan build asks for; without it CMake stops with `Could not find a
package configuration file provided by "SPIRV-Headers"`. The preflight check
now looks for that header or config and exits before configure, with the same
`pacman` line. `--bench` also needs `ffmpeg`.

## On the laptop

The target machine is the Manjaro laptop with the Intel i5-1235U and Iris Xe
iGPU (`8086:46a8`, Vulkan 1.4.357, Mesa 26.2.2). With a subtitle job already
running under `nice -n 19`, keep the build small:

```
perl scripts/whisper_build.pl --jobs 2
```

It builds in `~/whisper.cpp/build-vulkan` and prints the device, the binary and
the marker path. The default `--jobs` is 4 and is capped at 4; `--jobs 2` leaves
more room for the running transcription.

Options:

```
--source DIR      another whisper.cpp checkout
--build-dir DIR   another build directory (build/ is refused)
--jobs N          parallelism, default 4, capped at 4
--if-stale        rebuild only when the source, marker or build script moved
--bench FILE      build, then measure CPU and Vulkan on 60 s of the file
--threads N       benchmark threads, default 4, capped at 4
--model PATH      benchmark model, default a discovered ggml-base.bin
```

`--if-stale` answers `fresh: BIN` (exit 0) when the marker's commit still
matches the source, the binary exists and neither the source tree nor
`scripts/whisper_build.pl` is newer than it. The git watcher runs it after a
pull on a machine that already has the marker, so a moved whisper.cpp checkout
or a changed build script rebuilds the Vulkan binary.

The CPU and Vulkan benchmarks each run with `--threads`, not `--jobs`; the
two are separate knobs. `--model` takes any `ggml-*.bin`, so a larger model
can be measured without moving it into the source tree.

## The marker (runtime contract)

The build writes:

```
~/.local/share/jawnos/whisper/whisper-vulkan.json
```

with these fields:

```json
{
   "path": "/home/<you>/whisper.cpp/build-vulkan/bin/whisper-cli",
   "device": "Intel(R) Iris(R) Xe Graphics",
   "gpu": "8086:46a8",
   "built_at": "2026-12-06T04:05:06Z",
   "commit": "a664346e"
}
```

| field | meaning |
| --- | --- |
| `path` | absolute path to the built `whisper-cli` |
| `device` | `deviceName` from `vulkaninfo --summary` |
| `gpu` | lowercase `vendorID:deviceID` |
| `built_at` | UTC ISO-8601 timestamp |
| `commit` | source short commit, or the CMake version when it is not a git tree |

After a successful `--bench`, the marker records the run twice: `bench` is the
latest run, and `benches` maps the model's file name to that model's own run.
A later build of the same source commit keeps the map, so `base` and `small`
can both be measured.

```json
"bench": { "the latest run" },
"benches": {
   "ggml-small.en-q5_1.bin": {
      "model": "/home/<you>/.local/share/jawnos/whisper/models/ggml-small.en-q5_1.bin",
      "threads": 4,
      "cpu_seconds": 112.16,
      "vulkan_seconds": 47.39,
      "ratio": 2.37,
      "faster": "vulkan"
   }
}
```

`cpu_seconds` and `vulkan_seconds` are the measured wall time of that run;
`ratio` is CPU / Vulkan; `faster` names the backend with the lower measured
time (a tie reads as `cpu`). Nothing is pre-filled: a failed benchmark writes
no bench object.

## How the runtime chooses

`whisper_cli_bin` and `whisper_server_bin` (`lib/JawnOS/Domain/Ai.pm`) read the
marker and prefer the Vulkan binary only when the model that call is about to
load has a `benches` entry with `"faster": "vulkan"`. An unmeasured model, a
measured CPU win, or a marker whose binary is gone stays on the CPU. This is
per model on purpose: the iGPU wins on `small` and can lose on `base`. An
explicit `JAWNOS_WHISPER_CLI` or `JAWNOS_WHISPER_SERVER` still wins over both.
A machine whose only build is Vulkan uses it as a last resort; a machine with
a CPU wrapper or native binary does not. A hand-built
`~/whisper.cpp/build/bin/whisper-*` is preferred over the pip wheel wrapper
(native 1.9.4 measured lower WER and lower wall time than the wheel's
libwhisper 1.8.5). `whisper_warm_model` picks `base.en-q5_1` (60 MB, English-only)
for the warm, one-shot and screened-call defaults when it is installed; an
explicit non-English language code skips it and uses multilingual `base` (tiny
fallback). The warm server is started without `--convert`: the manager's
`whisper_server_wav` already sends 16 kHz mono WAV, and a conversion failure
falls back to the CLI instead of posting raw bytes.

## Selecting it

Explicitly, for one process:

```
export JAWNOS_WHISPER_CLI="$HOME/whisper.cpp/build-vulkan/bin/whisper-cli"
export JAWNOS_WHISPER_SERVER="$HOME/whisper.cpp/build-vulkan/bin/whisper-server"
```

Or leave them unset and let the runtime choose per model from the marker. The
built path is also safe to pass on a command line. The CPU binary at
`~/whisper.cpp/build/bin/whisper-cli` still exists and is unchanged.

## Falling back to the CPU

Unset `JAWNOS_WHISPER_CLI`, or point it at
`~/whisper.cpp/build/bin/whisper-cli`, to use the CPU again. To make the
runtime stop choosing Vulkan for one model, delete that model's entry from
`benches` (or delete the marker to clear every choice). A machine with no
usable Vulkan device stays on the CPU: the script reports that and exits
without writing a marker.

## iGPU notes

- **Shared memory.** An iGPU uses system RAM. The model, the Vulkan driver and
  the rest of the house share the laptop's memory; a 15 GB machine already
  swapping can thrash. Close other large jobs before a long transcription.
- **Thermals.** A thin laptop throttles under a sustained load. A short run can
  look better than a long subtitle job; measure with the real file.
- **The CPU still helps.** The Vulkan backend uses the CPU for parts of the
  graph. The thread count passed to the benchmark still matters.
- **Larger models favour the iGPU.** On the Iris Xe, `small.en-q5_1` with 4
  threads measured 112.16 s on the CPU and 47.39 s on Vulkan for 60 s of audio,
  a 2.37× Vulkan win. The iGPU can be slightly slower on `base`: the CPU is
  already fast there. Measure the model you will use before choosing a backend;
  do not carry the larger-model result down to `base`. A second 60 s run on
  2026-12-18 measured `base` 12.71 s CPU / 6.35 s Vulkan (2.00×) and
  `base.en-q5_1` 8.99 s / 5.14 s (1.75×), `small.en-q5_1` 28.91 s / 11.19 s
  (2.58×); this laptop's base run did win.
- **Warm server.** On a 60-clip subset (30 clean + 30 house commands) with the
  server loaded, Vulkan `base` measured 0.73–0.82 s per clip, Vulkan
  `base.en-q5_1` 0.36–0.48 s, and Vulkan `small` 1.57–1.85 s; the old wheel base
  server took 3.9 s. Dropping the server's `--convert` saved about 0.5 s per
  base clip. Command WER on that subset was 9.3% for base, 9.9% for base.en and
  6.2% for small (13.0% for the wheel base).
- **One device is chosen.** The script prefers an integrated or discrete GPU
  over a CPU/software Vulkan device (llvmpipe). If only llvmpipe is present, it
  treats the machine as having no Vulkan device.
- **No promise across machines.** These notes describe the Iris Xe laptop. An
  AMD iGPU or a discrete card is a different measurement.

## Measuring

```
perl scripts/whisper_build.pl --jobs 2 --bench /path/episode.mkv --threads 4 --model "$HOME/.local/share/jawnos/whisper/models/ggml-small.en-q5_1.bin"
```

The command builds (incrementally) first, then:

1. uses `ffmpeg` to extract 60 seconds as 16 kHz mono PCM;
2. uses `--model`, or finds `ggml-base.bin` under the source or the installed
   whisper tree (`JAWNOS_WHISPER_MODEL` also works);
3. runs the existing CPU `build/bin/whisper-cli` and the new
   `build-vulkan/bin/whisper-cli` with the same model and `--threads`;
4. prints the measured wall seconds for each and the measured ratio, then adds
   the run to `bench` and to `benches` under the model's file name.

It prints only what that one run measured. That is one sample on the current
machine, not a benchmark suite, and the ratio moves with thermals, the running
job and the file. Do not quote a speedup you have not measured with `--bench`.

On the laptop, `ggml-small.en-q5_1.bin` with 4 threads measured CPU 112.16 s
against Vulkan 47.39 s for 60 s of audio, a 2.37× Vulkan win. Measure with the
model you will actually use: the iGPU's advantage grows with model size.

## Troubleshooting

- **`missing dependencies: ...`** — install the Arch packages named on the same
  line. The script intentionally does not run `pacman`.
- **`source ... has no GGML_VULKAN CMake option`** — the checkout predates the
  Vulkan backend or does not vendor it. Update whisper.cpp; the script will not
  patch the tree.
- **`vulkaninfo --summary reported no usable GPU`** — the ICD or driver is
  missing, or only a software device exists. Check `vulkaninfo --summary` as the
  same user.
- **`cmake ... failed`** — the last compiler lines are printed. The CPU build is
  untouched; fix the dependency or source and rerun. The build directory is
  reused, so the next run is incremental.
- **Wrong binary selected** — check `JAWNOS_WHISPER_CLI` first; it always wins.
  Then check the marker's `path`, `device` and `commit`.

## See also

- `scripts/whisper_build.pl` — the implementation and its `--help`.
- `docs/engine-asr.md` — the shelved streaming recogniser; whisper.cpp remains
  the house engine.
