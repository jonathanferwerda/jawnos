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
  `vulkaninfo`, and a Vulkan device from `vulkaninfo --summary`.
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
sudo pacman -S --needed vulkan-headers shaderc glslc vulkan-icd-loader vulkan-intel vulkan-tools
```

`vulkan-tools` supplies `vulkaninfo`; `vulkan-intel` supplies the Intel ICD
(`vulkan-radeon` is the AMD equivalent). `--bench` also needs `ffmpeg`.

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
--bench FILE      build, then measure CPU and Vulkan on 60 s of the file
```

## The marker (runtime contract)

The build writes:

```
~/.local/share/jawnos/whisper/whisper-vulkan.json
```

with exactly these fields:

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

Runtime integration is owned by the engine agent: it will add
`~/whisper.cpp/build-vulkan/bin/whisper-cli` to the `whisper_cli_bin`
candidates, and may read this marker. `JAWNOS_WHISPER_CLI` remains the explicit
override and wins over both.

## Selecting it

Explicitly, for one process:

```
export JAWNOS_WHISPER_CLI="$HOME/whisper.cpp/build-vulkan/bin/whisper-cli"
```

Or leave it unset and let the runtime prefer the marker. The built path is also
safe to pass on a command line. The CPU binary at
`~/whisper.cpp/build/bin/whisper-cli` still exists and is unchanged.

## Falling back to the CPU

Unset `JAWNOS_WHISPER_CLI`, or point it at
`~/whisper.cpp/build/bin/whisper-cli`, to use the CPU again. Deleting the marker
is enough if the runtime reads it. A machine with no usable Vulkan device stays
on the CPU: the script reports that and exits without writing a marker.

## iGPU notes

- **Shared memory.** An iGPU uses system RAM. The model, the Vulkan driver and
  the rest of the house share the laptop's memory; a 15 GB machine already
  swapping can thrash. Close other large jobs before a long transcription.
- **Thermals.** A thin laptop throttles under a sustained load. A short run can
  look better than a long subtitle job; measure with the real file.
- **The CPU still helps.** The Vulkan backend uses the CPU for parts of the
  graph. The thread count passed to the benchmark still matters.
- **One device is chosen.** The script prefers an integrated or discrete GPU
  over a CPU/software Vulkan device (llvmpipe). If only llvmpipe is present, it
  treats the machine as having no Vulkan device.
- **No promise across machines.** These notes describe the Iris Xe laptop. An
  AMD iGPU or a discrete card is a different measurement.

## Measuring

```
perl scripts/whisper_build.pl --bench /path/to/episode.mkv
```

The command builds (incrementally) first, then:

1. uses `ffmpeg` to extract 60 seconds as 16 kHz mono PCM;
2. finds the base model (`ggml-base.bin` under the source or the installed
   whisper tree, or `JAWNOS_WHISPER_MODEL`);
3. runs the existing CPU `build/bin/whisper-cli` and the new
   `build-vulkan/bin/whisper-cli` with the same model and thread count;
4. prints the measured wall seconds for each and the measured ratio.

It prints only what that one run measured. That is one sample on the current
machine, not a benchmark suite, and the ratio moves with thermals, the running
job and the file. Do not quote a speedup you have not measured with `--bench`.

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
