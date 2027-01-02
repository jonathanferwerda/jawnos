# J — the JawnOS kernel, the HAL and the boundary above it

**Status:** planned — hypothetical design note, 2026-12-31; **slices 0–1 mechanisms built** (`kernel/`, `scripts/j_kernel.pl`, `t/2344-j-kernel-boot.t`, `t/2345-j-kernel-slice1.t`; slice 1's ring-3 user mode, syscalls, two user programs and SMP bring-up are built); **not this season**. Cross-device process outsourcing and the Crew answer recorded 2027-01-01 (see **Cross-device processes and the Crew**); the remote-envelope slice (X1) is built (`kernel/crates/j-remote`).
**Name:** J — we know J means kernel. Crates and paths use the `j-*` prefix so J stays a display name, not a bare identifier.
**Single home:** the kernel-mechanism/device-HAL boundary, the OS storage split (seed filesystem +
JawnQL state store) and media routing below the apps.
**Read with:** `docs/roadmap.md` (direction and the single-home table),
`docs/compositor-backed-engine.md` (the native UI and web engines), `docs/jawnql.md` (the sealed
database engine), `docs/desktop-wayland.md` (the compositor session),
`docs/roadmap-handoff.md#operating-system-backbones` (the mkosi image, live USB, `jawnos-state`,
A/B root).

This note answers a design question raised on 2026-12-31: could JawnOS grow its own kernel and
stop depending on Linux, add a HAL so its devices run it, use JawnQL as the filesystem, and put the
video and audio engines in the kernel? It records the boundary decisions and a bounded build
ladder. Slices 0 and 1 are built and tested under QEMU; the remaining slices are
proposed.

## 1. What is hard

| Layer | What it means | Rough effort, one x86_64 box, focused solo |
| --- | --- | --- |
| Kernel core | boot, virtual memory, scheduler, IPC, syscalls, ELF/process model, security | 6–18 months to something real |
| HAL + drivers | UEFI/ACPI, APIC/SMP, timers, PCIe, NVMe/SATA, USB HID, NIC, audio (HDA), suspend, Intel GPU/KMS | 1–3+ years; GPU and power are long |
| Userland port | libc, Perl, Rust target, Wayland compositor, `jawn-web`, `jawnql`, Mesa/Vulkan, PipeWire/ALSA | 1–3+ years with aggressive reuse |
| Ecosystem | filesystems, networking, TLS, logging, updates, security, tooling | permanent |

The kernel core is the cheap part. Replacing Linux end-to-end for the house is a **multi-year,
multi-person** project: roughly 3–5 years solo to a daily-drivable box (GPU, audio, network,
suspend), ~1.5–2.5 years for a small dedicated team (4–6) with heavy reuse, plus later years for
the laptop; arbitrary hardware is effectively unbounded. A HAL organises drivers; it does not
remove the per-device work. The phone (SM-S721W, Android 17) stays Android/Linux (bootloader,
vendor firmware, TrustZone, blobs); the ESP32/LoRa boards stay firmware (a different, much smaller
RTOS/HAL problem). This is not a season plan and must not block the roadmaps.

## 2. Decisions recorded (2026-12-31)

| Question | Decision |
| --- | --- |
| Kernel boundary | **Kernel owns mechanism only**: scheduling, memory/address spaces, capability IPC, interrupts, DMA-BUF/IOMMU, timers, KMS/display modes, audio DMA rings, power states. No product, no codecs, no pipeline policy. |
| Video/audio engines | Stay **privileged userspace services** (`engine/crates/jawn-audio-*`, `jawn-video-*`) with real-time scheduling and pinned cores; a userspace **media router** (the Studio patchbay generalised) routes buffers. A decoder or pipeline bug must be a restarted service, not a Ring-0 crash. |
| JawnQL | Is the **state/model store layer** (typed objects, provenance, encryption at rest, MVCC, sync), not the boot filesystem. Boot reads a tiny read-only seed filesystem (ESP/root, dm-verity, A/B); the writable state partition holds the JawnQL store. Large media are extent/content-addressed blobs (`jawnql-chunk`) referenced from JawnQL objects. The kernel does not know the schema: JawnQL is a userspace file server over the block device. |
| "Kernel reads everything" | Split control from reading: the kernel **controls** hardware, timing and DMA; content access is **policy** gated by per-device capabilities, the gate/permissions model and the privacy filter. The router needs buffer descriptors, not payload inspection. |
| Hardware order | Box (i5-6500T, Skylake HD 530) first, laptop (i5-1235U, Iris Xe) second. Phone and ESP32/LoRa out of scope. |
| First target | QEMU x86_64 + serial console; then a spare disk/box; never the daily machine first. |
| Scope | Not this season; separate from the Design and OS-image roadmaps; no code until a slice is claimed. |

## 3. Architecture

```
apps (Design, Marker, Studio, ...)
  └─ jawn-ui / jawn-web / compositor                userspace
       └─ media services (jawn-audio, jawn-video) + media router   userspace, RT-scheduled
            └─ jawnql-service (typed objects + blob extents)      userspace file server
                 └─ kernel mechanisms: sched, memory, capabilities/IPC, IRQ,
                    DMA-BUF/IOMMU, KMS/audio rings, timers, power
                      └─ HAL/driver services (mostly userspace; MMIO/IRQ/DMA grants)
                           └─ hardware
```

Kernel mechanism vs service:

| Concern | Kernel owns | Service owns |
| --- | --- | --- |
| Scheduling | policy hooks, preemption, RT priorities, core pinning | which thread/component gets which class |
| Memory | page tables, physical frames, DMA pinning, IOMMU | allocation policy, heaps, buffers |
| Devices | enumeration, MMIO mapping, IRQ delivery, DMA grants | most drivers, firmware protocols |
| Display | KMS modes, framebuffer/page flip, cursor | compositor, `jawn-ui` scene |
| Audio/video | DMA rings, clocks, buffer sharing, interrupts | `jawn-audio-*`, `jawn-video-*`, codecs, routing |
| Storage | block device, atomic update/WAL primitive | seed filesystem read, JawnQL object store + blobs |
| Security | capabilities, isolation, MMU/IOMMU | permissions, gate, privacy filter, auth |

## 4. Storage: seed filesystem + JawnQL state store

- **Seed (read-only):** a minimal read-only filesystem on the ESP/root slot (dm-verity, A/B updated
  as in `docs/roadmap-handoff.md#operating-system-backbones`) carrying the kernel image, the boot
  loader, the first services and recovery.
- **State (read/write):** the `jawnos-state` partition holds `jawnql-service` data; a kernel-level
  journal/atomic-write primitive keeps power-cut recovery simple, and JawnQL's own WAL/MVCC covers
  the database.
- **Hybrid objects + extents:** structured data lives as JawnQL entities; photos, video takes,
  STLs and PDFs are content-addressed extent blobs referenced by objects (the `jawnql-chunk`
  path). No "every byte is a row".
- **Namespace:** JawnQL exposes typed objects over a userspace file server (Plan 9/FUSE-style); a
  POSIX/object shim lets existing binaries and languages resolve paths. The kernel sees only a
  block device and IPC.
- **Updates:** A/B root + dm-verity + systemd-sysupdate (or the kernel's own slot switch) keep the
  state partition untouched.

## 5. Media: mechanisms in the kernel, routing in userspace

- Kernel provides: display/KMS, audio DMA rings and clocks, DMA-BUF + IOMMU zero-copy buffer
  sharing, interrupt delivery, real-time scheduling policy and power states (suspend/resume of the
  device).
- Services provide: decode/encode, DSP, mixing, capture, the media graph/router, per-app streams.
  Routing is a userspace graph with capability-gated endpoints; devices are granted to a service,
  not to every caller.
- A capture device (camera, mic, screen) is opened through a capability; the privacy filter and
  permissions decide who may receive buffers. The kernel never inspects payloads.

## 6. Priority-based CPU load and user-touch classes

J does not treat every runnable thread as equal. Every thread carries one **J priority
number (JPN), 0–99**: the tens digit is a band (lower number = more urgent) and the units
digit is the grade inside the band (0 highest, 9 lowest). The number is the single
priority vocabulary shared by the kernel scheduler and the JawnOS userland mapping, so a
thread's class does not change meaning at the kernel boundary.

| Band | Name | Who | Base weight |
| --- | --- | --- | --- |
| 00–09 | **Mechanism / RT** | kernel threads, IRQ work, driver services; audio/video DMA services at 05 while playing (real-time class) | 16384 |
| 10–19 | **Touch** | the process the user is touching or waiting on right now: the focused input target, a call, a voice/Guide reply in flight, an interactive WebUI request whose response a person is waiting for | 4096 |
| 20–29 | **Visible** | on-screen or audible response: the focused app, animation, audio/video playout, a streaming answer | 2048 |
| 30–39 | **House** | Manager, Websocket, core house services and idle guides | 1024 |
| 40–49 | **Agents** | Coding, Evaluation, Pen, subagents and other background workers | 256 |
| 50–59 | **Batch** | land-queue tests, builds, index rebuilds, sync, firmware, audits | 64 |
| 60–69 | **Idle** | prefetch, cleanup, training, opportunistic rebuilds (run only in spare CPU) | 16 |
| 70–79 | **Deferred** | parked or advisory work; runs only when promoted or the box is idle | 4 |
| 80–99 | reserved | future classes | — |

**Weight inside a band.** `weight = base × (10 − grade) / 10`, so a band-10 thread carries
4× a band-30 thread, 16× a band-40 agent and 64× a band-50 batch worker. One normal
(house, grade 0) thread is the unit of CPU load.

**Telling user-touched from background.** Base priority comes from the launch manifest
(service role: kernel, interactive app, house service, agent, batch). It is then adjusted
by signals the house already owns:

- **Input and focus** from the compositor: a key, pointer or touch event grants the target
  process a *touch lease* at band 10–19 for about 2 s, renewed on every event; the input
  path itself stays in the mechanism band so it can never wait behind an app.
- **Response in flight**: a voice wake word, a Guide turn, or a Manager/Websocket request
  a person is waiting for holds the lease for the responder and renderer until the reply
  is out, capped so a stalled request cannot hold Touch forever.
- **Visible or audible**: the focused window becomes Visible while focused; an app with
  an audible stream is Visible while playing; hidden apps fall back to House.
- **Direct agent interaction**: typing in or watching an agent view leases that agent
  worker to Touch only while the visible response is in flight; the agent's remaining work
  stays at Agents.
- **Decay**: when input stops and no response is pending the lease expires and the thread
  returns to its base band; a hidden background process never keeps a Touch lease.
- **Explicit pin**: the user may pin a service (a call, a video app) to a band from
  Configure → System; the pin is a setting, not a per-thread override.

**Who may set it.** Only a holder of the `PRIORITY_GRANT` capability — the input/
compositor service and the session manager — can raise a process to Touch; a process may
lower its own band or set its children at spawn, never raise itself. In J the kernel
applies the lease expiry on the timer tick; no user lease survives beyond its deadline.

**Priority-based CPU load.** Each runnable thread contributes its weight to the weighted
CPU load, reported per band (`load = Σ weight / (1024 × cpus)`; 1.0 = one house thread).
The scheduler allocates CPU by weight (weighted fair share inside a band and between
bands), preempts a lower band immediately when a higher band wakes (touch latency target:
wake to running in microseconds, one frame for Visible), and runs the RT class (00–09)
ahead of all weighted work. Under overload it **sheds from the bottom up**: while
Touch + Visible + House demand fills the box, Deferred, Idle, Batch and then Agents are
not dispatched and their queued tasks stay queued; when interactive demand drops they
resume at full idle CPU. A small floor per non-shed band keeps long builds and agents
advancing when the box is quiet, and no RT stream may pin a core past its admitted budget
(audio/video services yield their remainder).

**Before J boots (today's Linux userland).** The same JPN runs now through
`lib/JawnOS/Platform/Process.pm` and `Domain/Process.pm`: band → nice/cgroup weight
(Mechanism = RT/nice −20, Touch/Visible = negative nice, House = 0, Agents = 10,
Batch = 15, Idle/Deferred = 19/SCHED_IDLE), the UI/Manager/compositor report touch events
to hold the lease, and Process Monitor shows the per-band weighted load. The userland
implementation is Slice 9 below; the kernel scheduler in Slice 1 uses the same numbers.

## 7. Honest limits

- This is a bounded hobby/research ladder, not a plan to replace Linux for arbitrary hardware.
- No in-kernel codecs, pipelines or product policy; no "kernel reads everything" model.
- Phone (SM-S721W) and ESP32/LoRa firmware are out of scope; they keep their current stacks.
- Real hardware bring-up begins only after QEMU milestones; the daily machine is never the first
  target.
- The ecosystem (drivers, GPU, WiFi, power) is where the years go; a HAL organises it but does not
  shrink it.
- The note is architectural; estimates in section 1 are order-of-magnitude, not commitments.

## Test runner VM on ks5

<a id="test-vm"></a>

The kernel's QEMU selftests also run in a dedicated, disposable Debian VM on the ks5
Proxmox host: VM 104, `j-kernel-test` (Debian 13 cloud image, 4 vCPU with nested KVM via
`cpu: host`, 8 GB RAM, 32 GB disk on `local-zfs`, q35 + OVMF, a static address on
`vmbr1`, cloud-init user `jawn` with the dev key). The VM carries `qemu-system-x86`,
`ovmf` (`/usr/share/ovmf/OVMF.fd`), `mtools`/`dosfstools`, git/perl/build-essential and
a rustup stable toolchain with the `x86_64-unknown-uefi` target; `jawn` is in the `kvm`
group. Smoke run 2027-01-01: 8/8 selftests passed (`J: selftest done passed=8 failed=0`).
Treat the VM as disposable: it is for kernel testing while the kernel work proceeds; the
real JawnOS image build comes later.

From dev, `scripts/j_kernel_vm.pl` resolves the VM's address from the host's
`qm config 104` (`ipconfig0`), syncs `kernel/Cargo.toml`, `kernel/Cargo.lock`,
`kernel/crates`, `services` (the net service asm `j-core` embeds) and `scripts/j_kernel.pl`
to the VM over ssh (`ProxyJump ks5`), uploads any
scenario image (`--blk-image FILE`, `--handoff FILE`) into `<remote-dir>/j-input`, and runs
`j_kernel.pl` there with the VM's toolchain:

```sh
perl scripts/j_kernel_vm.pl --selftest
perl scripts/j_kernel_vm.pl --run --timeout 30
perl scripts/j_kernel_vm.pl --seed-image
perl scripts/j_kernel_vm.pl --blk-image /path/state.img
perl scripts/j_kernel_vm.pl --handoff /path/slot.img --expect refused
perl scripts/j_kernel_vm.pl --matrix
perl scripts/j_kernel_vm.pl --matrix --blk-image /path/state.img --handoff /path/slot.img --expect ready
perl scripts/j_kernel_vm.pl --dry-run
```

`--selftest`, `--run` (boot smoke), `--build`, `--seed-image` (seed/state fw_cfg boot),
`--blk-image [FILE]` (a JSTATE1 state image on a legacy virtio-blk-pci disk; without FILE
`j_kernel.pl` builds its own, with FILE the local image is uploaded and passed through),
`--handoff FILE [--expect ready|refused|aborted|rolled-back]` (the local staged slot image
is uploaded and handed off) and `--drivers` each run one kernel QEMU scenario by passing
the matching flags to `scripts/j_kernel.pl` in the VM; `--expect` needs `--handoff`.
`--matrix` runs `selftest`, `run` and `seed-image` in one pass plus `blk-image` (when
`--blk-image` is given) and `handoff` (when `--handoff` is given), prints a per-scenario
ok/FAILED line and a `matrix: N/M scenarios passed` summary, and exits non-zero when any
scenario fails.

`--dry-run` prints the planned resolve/sync/upload/run commands (and the `matrix: plan:`
line for `--matrix`) without connecting; `--no-sync` runs against the VM's existing copy;
`--address` skips the `qm config` resolution. `--timeout N` is passed through to
`j_kernel.pl` and defaults to 60 s in the VM (`j_kernel.pl`'s own default is 10 s). The runner validates `--host`, `--vmuser`, `--address` and `--remote-dir` strictly (plain
names/addresses only, no `..` escapes, absolute paths, leading dashes or shell
metacharacters), validates the `--blk-image`/`--handoff` local image paths (readable
regular files, plain basename, no `..`), checks every flag forwarded to `j_kernel.pl`, and runs tar and ssh list-form, never through a shell.
The same QEMU runs also pass in about ten seconds on dev; the VM is for isolation and the
four-core/nested-KVM work (SMP, later virtio and display tests).

**Per-machine staging.** `scripts/build_engine.pl --kernel-vpn` builds the `j-boot` EFI image
(`x86_64-unknown-uefi`, offline, `-j` capped) and stages it as `perl/kernel/jawn-kernel.efi` with a
`.update` sidecar, and builds each VPN crate that has landed in `kernel/crates` (`j-vpn`, `j-dns`,
`j-vpn-l3`) as a host rlib under `perl/vpn/`; `--if-stale` compares those against `kernel/Cargo.toml`,
`kernel/Cargo.lock`, `kernel/crates` and `services`. `scripts/restage_engines.pl` runs it as its
`kernel and vpn` program on every pull path (git watcher, boot self-update, Update now and peer
deploy), so a device that pulls a kernel or VPN change restages instead of keeping the old artifact
(docs/AGENTS-restart.md, docs/runtime-parts.md).

**Test map.** `scripts/engine_tests.pl` addresses the kernel workspace (`kernel/Cargo.toml`,
members `kernel/crates/*`) as its own set of packages: a change under `kernel/crates/<crate>/`
runs `cargo test --offline --manifest-path kernel/Cargo.toml -p <crate>` (narrowed to a test target
or `--lib module` like the engine crates), a `kernel/Cargo.toml` or `Cargo.lock` change runs every
kernel crate, and a `services/` change runs `j-core` and its dependents. `t/2383-j-kernel-test-parity.t`
pins that every kernel crate with host cargo tests (`j-vpn`, `j-dns`, `j-vpn-l3`, the IPC and device
crates) has a `t/` wrapper that runs `cargo test --offline -p <crate>`; `j-core` is `no_std` with its
own panic handler, so its unit tests are the QEMU selftests pinned by `t/2345` and `t/2377`.

## 8. Build slices

The sections below are parsed by `scripts/roadmap_slices.pl` into child jobs. Slices 0 and 1 are
built in part; the remaining slices are proposed open work.

## Kernel hot reload

<a id="hot-reload"></a>

A running J kernel can be replaced from a compiled update without reinstalling the
house: build a new kernel image, stage it into an A/B slot with a verified
descriptor, hand off or swap the core with ABI/build compatibility checked, roll
back if the new image fails to come up, and reconnect privileged services. The
update slot format is shared by userland and the kernel: `kernel/crates/j-reload`
(host-testable, no_std) owns the descriptor, build id and slot verification;
`scripts/j_kernel_reload.pl` builds, stages and verifies a slot image.

Slices:

- **H1 Build, verify and stage a J update image** — ready now, no slice 1 dependency; built (see below).
- **H2 Warm handoff to the new kernel** — kexec-lite; depends on slice 1 and storage; built (see below).
- **H2a Handoff block format** — child of H2; built (see below).
- **H3 Live core swap with state transfer, ABI check and rollback** — depends on H2; built (see below).
- **H4 Services reconnect and the one-command reload trigger** — depends on H2/H3; built (see below).

<a id="hot-reload-h1"></a>
### Hot reload H1 — Build, verify and stage a J update image

**Estimate:** 1w

**Status:** built 2026-12-31 — `kernel/crates/j-reload` (`JRELOAD1` 128-byte slot descriptor: format version, A/B slot, version text, image length, FNV-1a 32 image checksum, 64-bit build id of two FNV-1a 32 passes, descriptor checksum; `stage_image`/`verify_image`/`descriptor_encode`/`descriptor_decode`/`pack_slot_image`/`verify_slot_image`, no allocation, bounded `ReloadError`; a staged image must be non-empty, <= 16 MiB and start with the `MZ` kernel magic, and verification refuses corruption, oversize, wrong size/magic/checksum/build id and a corrupted descriptor) and `scripts/j_kernel_reload.pl`: `--stage` builds `j-boot` for `x86_64-unknown-uefi` release via cargo (or takes `--image PATH`), computes the build id/checksum, packs the A/B slot image, verifies it and prints the slot descriptor; `--verify` re-checks an existing slot image. Host tests `cargo test -p j-reload`, runner test `t/2350-j-kernel-reload-stage.t` (also checks the Rust crate and the Perl runner agree on the slot bytes via `examples/verify_slot.rs`).

- **Slot image:** 128-byte descriptor (`JRELOAD1`, format version 1, slot A=0/B=1, version length and 32-byte text, image length, FNV-1a 32 checksum, 64-bit build id, descriptor checksum) followed by the kernel image.
- **Build id:** high 32 bits = FNV-1a 32 checksum, low 32 bits = an independent FNV-1a 32 pass with offset basis `0x811c9dc5 ^ 0x9e3779b9`.
- **Tests:** `t/2350-j-kernel-reload-stage.t` claims the crate and script and runs the crate tests, the runner's stage/verify/refusal cases and the Rust cross-check.

Exit: `perl scripts/j_kernel_reload.pl --stage` builds the J kernel image, stages it into a verified A/B slot descriptor, refuses corrupted or oversized images, and `cargo test -p j-reload` plus `t/2350-j-kernel-reload-stage.t` pass.

<a id="hot-reload-h2a"></a>
### Hot reload H2a — Handoff block format

**Estimate:** 1w

**Status:** built 2026-12-31 — `kernel/crates/j-handoff` (no_std, no dependencies, allocation-free): the handoff block is a fixed 128-byte header followed by `memmap_count` fixed 32-byte memory-map entries. The header carries the `JHANDOF1` magic, format version 1, a 32-bit state-layout ABI version, the 64-bit build id, the entry count and whole-block length, the state-partition block-device descriptor (`StateDescriptor`: A/B slot, block count, journal id), console kind/baud, build flags, a 32-byte build tag and an FNV-1a 32 header checksum over bytes 0..124. `encode`/`decode`/`entry` work over caller-owned buffers with bounds checks; entries carry base, non-zero length and kind and must not overflow u64 or cross the 52-bit `MAX_PHYS_ADDR`; at most 64 entries. `check_compatibility`/`is_compatible` refuse a mismatched state-layout ABI (`JHANDOFF_ABI_MISMATCH`) or build id (`JHANDOFF_BUILD_ID_MISMATCH`). The bounded `HandoffError` covers buffer too small, bad magic/version/length/checksum/slot/console/build tag/kind, too many entries, overflow and entry out of bounds. Tests: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-handoff` (6 host tests: round trip, buffer too small, entry bounds/overflow, bad magic/version/checksum/length, build-id/ABI mismatch, bad slot/console/tag/kind) and `t/2357-j-handoff-block.t`.

Exit: `cargo test -p j-handoff --offline` passes and `t/2357-j-handoff-block.t` passes.

<a id="hot-reload-h2"></a>
### Hot reload H2 — Warm handoff to the new kernel (kexec-lite)

**Estimate:** 2w

**Status:** built 2027-01-01 — kernel A (`kernel/crates/j-core/src/handoff_boot.rs`) reads a staged A/B slot image from QEMU fw_cfg (`opt/j/update`, at most 8 MiB) into reserved frames and validates it with `j-reload` (`verify_slot_image`: descriptor, size, `MZ` magic, checksum, build id); a valid image must also carry the position-independent warm record (`JWARM01\0` + fixed 32-byte header + entry code) that every j-core build embeds, and the handoff block built for it (`j-handoff` with the staged build id, usable-memory and kernel memory-map entries, the state-partition descriptor sized from `opt/j/state`, COM1 at 38400 and the `warm-handoff` build tag) passes `j_handoff::check_compatibility`. A quiesces interrupts and the scheduler, brings CPU 1 online (`smp::start_aps`) and arms its timer ISR to leave kernel A for the copied warm entry (`smp::arm_ap_jump`, `arch::j_ap_jump`) while the BSP watches the ready cell with a TSC watchdog; the entry reattaches COM1, validates the handoff block itself (magic `JHANDOF1`, format version, length, FNV-1a header checksum, COM1 console and non-zero state blocks), prints `J: warm boot build <16 hex>` from the block's build id and `J: warm ready`, stamps `READY_MAGIC` and parks the AP while kernel A reports `J: handoff ok`. Failure paths keep kernel A running: a corrupt or oversized slot is refused by `j-reload` (`J: handoff refused JRELOAD_*`), a valid image with no warm record or bad flags is refused (`JWARM_MISSING`/`JWARM_BAD_FLAGS`), a missing AP is refused (`JWARM_NO_AP`), and a warm entry that never stamps ready is aborted by the watchdog (`J: handoff aborted no ready marker`); the warm record's diagnostic `WARM_FLAG_STALL` bit exercises that path. The kernel prints `J: build <tag>` from the `J_BUILD_TAG` build tag (default `dev`) so a staged kernel build has its own build id. `scripts/j_kernel.pl --handoff FILE [--expect ready|refused|aborted]` boots QEMU with the slot on fw_cfg (path validated) and checks the expected outcome; the boot path skips the selftests when an update is staged and prints `J: ready` after the handoff outcome. Does not yet preserve live threads or services (H3/H4). Tests: `t/2351-j-kernel-warm-handoff.t` (static contract plus four QEMU runs: staged kernel B's build-id banner and ready marker, corrupt slot refused with A continuing, image without a warm record refused, stalled entry aborted with A continuing); the `handoff` selftest record checks the warm record scan, `j-reload` slot pack/verify/corruption refusal and the handoff block encode/decode/compatibility/checksum under `--selftest`.

- **Handoff block:** memory map, state-partition descriptor, build id, COM1 console and build tag (`j-handoff`).
- **Warm entry:** `JWARM01` record with a position-independent 64-bit entry that validates the block, prints its banner and stamps ready.
- **Failure paths:** slot validation refusal, missing warm record, stalled entry (watchdog) — A keeps running.
- **Tests:** `t/2351-j-kernel-warm-handoff.t` runs staged kernel B, refusal and abort cases in QEMU.

Exit: qemu boots kernel A, hands off to staged kernel B, and B prints its build id and ready marker; a bad image is refused and A continues; tests pass.

<a id="hot-reload-h3"></a>
### Hot reload H3 — Live core swap with state transfer, ABI check and rollback

**Estimate:** 3w

**Status:** built 2027-01-01 — kernel A snapshots its live state into a `kernel/crates/j-core/src/live_swap.rs` `SwapState` block (magic `JSWAP1\0\0`, version, state-layout ABI, staged build id, `j-handoff` pointer/length, state-partition slot/blocks/journal, total live capability handles from the IPC table, scheduler thread totals and the scheduler-ready flag, FNV-1a 32 checksum over the first 104 bytes) in reserved frames; the warm record header declares the new core's state-layout ABI at offset 20 and A refuses a mismatched core before the switch (`J: handoff refused JWARM_ABI_MISMATCH`, old core keeps serving). A reports `J: swap state abi=… caps=… threads=… ready=…` before arming the AP; the warm entry validates both the handoff block and the swap block (magic `JSWAP1\0\0`, version, ABI, FNV checksum), prints `J: warm state abi=… caps=… threads=… ready=…` (hex) with the transferred values before `J: warm ready`, and A prints `J: swap ok` on a successful swap. The old core stays as the rollback image while the BSP watches the ready cell: on timeout A prints `J: handoff aborted no ready marker`, resets the AP with INIT/SIPI back into itself (`smp::restart_ap`, reloading its per-CPU GDT/TSS through `ring3::reinit_cpu`) and prints `J: swap rolled back`, then keeps serving (`J: ready`). `scripts/j_kernel.pl --handoff FILE --expect rolled-back` checks the rollback. Does not yet reconnect services (H4). Tests: `t/2352-j-kernel-live-swap.t` runs a successful swap (A and B agree on the transferred state), an incompatible-ABI refusal and a stalled-core watchdog rollback in QEMU; the `handoff` selftest record also covers `SwapState` sealing, round trip and corruption refusal.

- **State snapshot:** SwapState block (magic/version/ABI/build id/handoff pointer/state descriptor/capability and scheduler totals/checksum) from live IPC and scheduler state.
- **ABI check:** the new core's warm record declares its state-layout ABI; A refuses a mismatch before the switch.
- **Rollback:** the old core stays in watch; a stalled new core is aborted by the watchdog and the AP restarts into the old core (`J: swap rolled back`).
- **Tests:** `t/2352-j-kernel-live-swap.t` covers swap success, ABI refusal and rollback in QEMU.

Exit: a staged compatible core receives the transferred state and reports ready, an incompatible state-layout ABI is refused before the switch, and a stalled new core is rolled back with the old core still serving; tests pass.

<a id="hot-reload-h4"></a>
### Hot reload H4 — Services reconnect and the one-command reload trigger

**Estimate:** 2w

**Status:** built 2027-01-01 — `kernel/crates/j-core/src/services.rs` keeps the bounded table of the eight privileged services (`jawnql-state`, `jawnql-service`, `media-router`, `display`, `compositor`, `driver-blk`, `driver-net`, `driver-input`). Before the handoff the kernel bootstraps the two stateful endpoints it can keep (`jawnql-state` on pid 1, `media-router` on pid 2) in the live IPC table and `prepare_handoff` reconnects every service whose capability endpoint is still live (`STATE_RECONNECTED`, handle kept) while a service with no live endpoint is marked `STATE_RESTARTED` (handle cleared); the sealed `ServiceBlock` (magic `JSVC1\0\0\0`, version, ABI, count, 40-byte entries, reconnected/restarted totals and FNV-1a checksum) travels in `WarmParams::services_ptr` (+48), A prints `J: services reconnected=… restarted=…`, the swap state's capability total includes the kept endpoints (`J: swap state abi=1 caps=2 threads=1 ready=1`), and the warm entry validates the block (magic/version/ABI/count/totals/checksum) and prints `J: warm services reconnected=<hex> restarted=<hex>` before `J: warm ready`. `scripts/j_kernel_reload.pl --apply [--slot a|b] [--version TEXT] [--image PATH] [--out PATH] [--expect ready|refused|aborted|rolled-back] [--timeout N] [--record PATH] [--json]` is the one-command trigger: it stages the verified slot image (the H1 path), runs `scripts/j_kernel.pl --handoff <slot> --expect … --timeout …` (strict path allowlist, list-form exec, no shell), parses the new build id, the ready/rollback/refusal outcome and the reconnected/restarted counts, writes a JSON record (`kernel/target/kernel-reload.json` by default, `JAWNOS_KERNEL_RELOAD_RECORD` override) and exits non-zero unless the expected outcome happened. Process Monitor reads the record through `subs::process_kernel_status()` (mapped in `Domain/Loader.pm`) in `/manager/process_monitor/data` and shows the J kernel build id and last reload result in the health strip (hover for version and service counts); the `process_monitor` help topic describes it. Rollback path: a stalled new core is aborted by the watchdog and the AP restarts into the old core (`J: swap rolled back`), which keeps serving; `--apply --expect rolled-back` reports the rollback and a default apply exits non-zero. State preservation: the SwapState block carries the capability total (kept endpoints), scheduler thread totals and the scheduler-ready flag across the swap, and the `--apply` run reports the preserved counts before (`J: swap state …`) and after (`J: warm state …`); live user threads/services are not migrated yet (H4 reconnects services by endpoint handle), which stays a later slice. Tests: `t/2353-j-kernel-reload-services.t` (services selftest under `--selftest`, `--apply` against a real staged kernel image including services reconnect, rollback and refusal outcomes, and the Process Monitor payload/JS/template/help pins).

- **Services:** bounded reconnect table and sealed ServiceBlock (reconnected keeps its live endpoint handle, restarted clears it); printed by A and the warm entry.
- **Trigger:** `scripts/j_kernel_reload.pl --apply` stages, hands off, waits for the ready marker, reports the new build id or rollback, and records the result.
- **Monitor and help:** Process Monitor shows the J kernel build id and last reload result in the health strip; the `process_monitor` help topic describes it.
- **Tests:** `t/2353-j-kernel-reload-services.t` covers the services block, the one-command apply, rollback/refusal and the monitor/help surface.

Exit: a compiled kernel update replaces the running one from one command; stateful services reconnect and report; Process Monitor shows the new build id; rollback remains available; tests pass.

## Cross-device processes and the Crew

<a id="cross-device"></a>

J stays one kernel per device. The question raised on 2027-01-01 — could two machines
share a kernel and outsource a process to another device in the house over the network —
is answered with a **remote capability**, not a shared image and not live process
migration. Each device keeps its own J kernel and its own scheduler; what crosses the
network is a capability call to an endpoint on another device, discovered and placed by
the Crew (`perl/crew.pl`).

| Question | Decision |
| --- | --- |
| Shared kernel image / transparent single system image | **No.** Every device runs its own J kernel (a multikernel); address spaces, devices and scheduler stay local. |
| Live process migration (moving a running address space, thread state, device handles, capability graph and clocks) | **Out of scope.** It is a multi-year research problem and conflicts with "kernel owns mechanism only". |
| Kernel-level outsourcing | A **peer endpoint capability**: an ordinary J capability whose transport is the network instead of the local IPC endpoint. It is attenuated to the operations it names and authorised by the peer kernel's own capability check; no ambient authority and nothing named by a path or a command. |
| Discovery, identity and placement | The **Crew** is the control plane: adverts say which peer can run the kind (cores, load, GPU/media, local models), the signed peer route bootstraps identity, and the fixed job-kind registry is the policy whitelist (a remote process kind is a registry entry, not a program). |
| Data path | The request and response ride the J kernel/network capability endpoint; the Crew does not carry one HTTP job per call. |
| First work | Coarse-grained services only — media encode/transcode, audio DSP, whisper/LLM inference, agent/batch/build workers, say.render. A far call is a service boundary, not a thread: 10–100 ms+ latency and partition failure are normal. Fine-grained syscalls or cross-device shared memory are not outsourced; they would wreck the Touch/Visible latency targets. |
| Isolation and privacy | A remote worker holds only the capabilities delegated to it (no local device grants); a capture stays under the privacy filter and permissions; the kernel never inspects payloads. |
| Limits | No shared address space or zero-copy without RDMA; partitions turn far processes into failing calls; the phone (SM-S721W) and ESP32/LoRa stay out; a remote endpoint is a service boundary. |

Prerequisites: slice 1 (capability IPC and processes) and slice 4 (virtio-net plus a minimal
stack behind a capability-gated socket/IPC endpoint). Once slice 4 lands, the mechanism is
the host-testable `j-remote` envelope crate below.

Slices:

- **X1 Remote endpoint capability and Crew job envelope** — host-testable, no slice 1 dependency; built (see below; job 00001221).

### Parallel slice — Remote endpoint capability and Crew job envelope (X1)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-remote` (no_std, no dependencies, allocation-free): `JREMOTE1` fixed 96-byte header (format version 1, Crew job kind id from a fixed registry of 11 kinds including `ProcessHost`, attenuated capability token + operation mask `OP_INVOKE`/`OP_STATUS`/`OP_CANCEL`, payload length, 64-bit deadline, 48-byte job id, origin peer, flags, FNV-1a 32 header checksum, reserved) followed by a bounded payload (max 1024 bytes); `encode`/`decode`/`encoded_len`/`checksum32`/`check_deadline`/`attenuate`/`check_capability`/`accept_frame` over caller buffers with bounds checks and a bounded `RemoteError`; the `TransportAuth` trait is the signed-transport seam (peer trusted + signature over the frame) so the real network service reuses the Crew peer signatorial identity without the kernel depending on the Crew; `accept_frame` refuses an untrusted peer, bad signature, expired deadline, capability wider than granted and a mismatched job id. Host tests `cargo test -p j-remote` (7 tests) and `t/2359-j-remote-envelope.t`. Slice 4 integrates the crate when networking lands.

- **Envelope:** fixed header (magic `JREMOTE1`/version, kind id, job id, capability token/scope, deadline, payload length) followed by the bounded payload; encode/decode over caller-owned buffers.
- **Refusals:** unknown kind, oversize, bad magic/version/checksum, bad job id, bad flags, mismatched job id, expired deadline, untrusted peer, bad signature, capability scope wider than granted.
- **Tests:** `t/2359-j-remote-envelope.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-remote` passes and `t/2359-j-remote-envelope.t` passes.

### Slice 0 — Boot skeleton in QEMU

**Estimate:** 2w

**Status:** built 2026-12-31 — `kernel/` no_std workspace (`j-core`: COM1 serial console, rdtsc tick and panic handler; `j-boot`: `x86_64-unknown-uefi` entry); `scripts/j_kernel.pl` builds the PE32+ image and boots it under OVMF/QEMU. Verified: serial prints `J: boot` and `J: tick 1`..`3`; test `t/2344-j-kernel-boot.t`.

**Paths:** `kernel/Cargo.toml`, `kernel/crates/j-boot/`, `kernel/crates/j-core/`

- Add a separate `kernel/` Rust workspace (no_std) beside `engine/`, so kernel work never touches
  the userland engines.
- x86_64 UEFI entry, a serial console, a panic handler and a QEMU target (`qemu-system-x86_64`
  with `-serial stdio`); print a boot banner and a tick.
- A `scripts/` runner and a `t/` test claiming the boot path (build + QEMU smoke check under a
  timeout).
- Keep the kernel free of product names, JawnQL and media code.

Exit: `qemu-system-x86_64` boots the J image to a serial banner and a timer tick, and
the smoke test passes.

### Slice 1 — Memory, scheduler and capability IPC

**Estimate:** 6w

**Status:** built 2027-01-01 — `j-hal` primitives; bitmap physical frame allocator (`frame.rs`), four-level paging and per-process address spaces (`paging.rs`), the JPN scheduler with RT class, weighted fairness, touch leases, bottom-up shedding and weighted CPU load (`priority.rs`, `sched.rs`, `arch.rs`), capability IPC with no ambient authority (`kernel/crates/j-core/src/ipc.rs`), the ELF64 loader (`elf.rs`), and ring-3 user mode (`ring3.rs`): our own GDT/TSS selectors (kernel 0x08/0x10, user 0x1B/0x23, TSS 0x28) with TSS.RSP0 per user thread, per-process user address spaces (code at `0x80_0040_0000` RX, data and stack RW/NX in PML4 slot 1, the kernel identity half shared supervisor-only), `spawn_user` installing an iretq frame to CPL 3, and the `int 0x80` syscall gate (DPL 3 interrupt gate) with entry/exit for yield, send, send_cap and recv (handle, right and user-pointer validation on every call) plus Slice 9's syscall 6 `j_sched_set_priority`. `scripts/j_kernel.pl --selftest` boots QEMU with `-smp 2` and runs the isolation, preemption, IPC, ring-3 and SMP selftests (`t/2345-j-kernel-slice1.t`); the ring-3 test runs two user programs in isolated address spaces that exchange a capability-hosted message and reply under timer preemption, and verifies rights denial, no ambient authority and unsupported priority raises. `ring3::spawn_elf` loads ELF64 ET_EXEC user images through `elf::load_elf_in` (segments and entry must lie in the user window `USER_BASE`..`USER_LIMIT` and clear of the data and stack pages, so an image can never touch the shared kernel half) and starts them at their entry point; the `ring3_elf` selftest loads two such ELF images, runs the same capability exchange and reply under timer preemption, and refuses a kernel-half image. SMP after UP (`smp.rs`): the local APIC mapped uncached, an INIT/SIPI real-mode→32-bit→64-bit trampoline copied to `0x8000` and patched with the PML4/stack/entry, per-CPU GDT/TSS and entry stacks (`ring3::init_cpu`), per-CPU TSS.RSP0 and CR3 on switch (`ring3::on_thread_switch(cpu, ...)`), per-CPU scheduler current slots with a cross-CPU scheduler spinlock (`sched::lock`, `pick_next_for`, `on_tick_cpu`, per-CPU idle threads, BSP-owned tick clock; kernel/process-0 threads stay on the BSP while APs pick user threads plus their own idle thread) and a periodic local-APIC timer on vector 0x20 for the AP; the SMP test brings up CPU 1 and proves user programs run in ring 3 and are timer-preempted on both CPUs.

**Paths:** `kernel/crates/j-core/`, `kernel/crates/j-hal/`

- Physical frame allocator, page tables and per-process address spaces; kernel and user mappings.
- Preemptive timer scheduling with priorities (including a real-time class) and a minimal
  thread/process model; SMP bring-up after UP works.
- Capability-based IPC endpoints; no ambient authority; a small ELF/image loader for a user
  program.
- Unit and QEMU tests for isolation, preemption and IPC.

Exit: two user programs run in isolated address spaces, exchange capability messages and are
preempted by a timer; QEMU tests pass.

### Parallel slice — Seed filesystem format and block-device seam (2a)

**Estimate:** 1w

**Status:** built 2026-12-31 — `kernel/crates/j-block` (512-byte `BlockDevice` seam + `MemBlockDevice`) and `kernel/crates/j-fs` (`JSEEDIMG` v1 read-only seed image: 32-byte superblock, 64-byte directory entries, FNV-1a checksums, bounds-checked `build_seed_image`/`SeedFs::parse`, no allocation); host tests `cargo test -p j-block -p j-fs` and `t/2345-j-seed-fs.t`. Ready in parallel with slice 1; slice 2 integrates both with the kernel allocator and virtio-blk.

- **Block seam:** `j-block` defines the fixed-block trait and a RAM test device; a virtio-blk driver plugs in behind it later.
- **Seed format:** block 0 superblock (`JSEEDIMG`, v1, 512-byte blocks, file count, directory blocks, data start), directory entries (31-byte names, first block, length, checksum), file data blocks; build and parse refuse bad magic/version/block size, truncation, out-of-range blocks, overlaps, duplicates, bad names, no space and bad checksums.
- **Tests:** `t/2345-j-seed-fs.t` claims both crates and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-block -p j-fs` passes and `t/2345-j-seed-fs.t` passes.

### Parallel slice — Writable state-partition journal (2b)

**Estimate:** 1w

**Status:** built 2026-12-31 — `kernel/crates/j-state` (append-only commit journal over the `j-block` seam: block 0 superblock as the atomic commit point, one-block commit records with sequence, payload length, FNV-1a payload and record-header checksums, `format`/`append`/`header`/`recover`, no allocation, bounded `StateError`; recovery replays committed records and discards an uncommitted or torn tail). Deterministic tests over `MemBlockDevice` simulate a power cut at every block boundary and refuse oversize payloads, a full device, an uncommitted tail, and bad magic/version/block size/checksum/sequence. `cargo test --offline --manifest-path kernel/Cargo.toml -p j-state` and `t/2346-j-state-journal.t`. The kernel workspace now uses the `crates/*` member glob so parallel crates join without editing the shared manifest (parallel slice 0b).

- **Superblock:** block 0 (`JSTATE1`, v1, 512-byte blocks, committed blocks, last sequence, record count, FNV-1a header checksum); writing it is the commit point.
- **Record:** one block (`JREC`, v1, sequence, record blocks, payload length, payload checksum, header checksum, payload <= 480 bytes).
- **Recovery:** validate the superblock, replay blocks 1..committed in sequence order, refuse a bad committed record, and ignore every block past the committed region (an uncommitted/torn tail).
- **Tests:** `t/2346-j-state-journal.t` claims the crate and runs the host tests; the power-cut test cuts at each write boundary and replays exactly the committed prefix.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-state` passes and `t/2346-j-state-journal.t` passes.

### Parallel slice — JPN priority band userland mapping (9b)

**Estimate:** 1w

**Status:** built 2026-12-31 — the userland half of the J priority policy lives in `lib/JawnOS/Platform/Process.pm`: one shared JPN 0-99 table (Mechanism / RT 0-9 weight 16384, Touch 10-19 4096, Visible 20-29 2048, House 30-39 1024, Agents 40-49 256, Batch 50-59 64, Idle 60-69 16, Deferred 70-79 4, 80-99 reserved), weight `base * (10 - grade) / 10` (at least 1), nice `-20 + floor(jpn * 39 / 99)` and cgroup `cpu.weight` equal to the band weight; `jpn_touch_lease_state` raises a touched process to the Touch band (10-19; Mechanism / RT stays RT), holds it to the 2000 ms lease deadline and decays linearly back to the base JPN over `decay_ms` (1000 ms). `lib/JawnOS/Domain/Process.pm` classifies a process (`process_jpn_class_for`: rt, visible, house, agents, batch, idle, deferred), applies the lease/decay state (`process_jpn_for`, `process_jpn_annotate`, `process_jpn_lease_record`) and is mapped in `Domain/Loader.pm`. Process Monitor (`/manager/process_monitor/data`) annotates every process with its JPN, band, weight, nice/cgroup weight and lease state, and sends the band table and lease/decay timings; `public/js/manager/monitor.js` and `templates/monitor/monitor.html.ep` show the JPN weighted load line (CPU share weighted by each process's band weight), the sortable BAND column, the JPN and the touch-lease/decay state without duplicating the numbers; `perl/help/topics_mail.pl` describes them. `t/2347-jpn-userland.t` pins the band table, weight/nice/cgroup formulas, lease raise/decay, the payload/template/JS/help surface and kernel/userland identity. Kernel slices 1 and 9 keep the same table in kernel code; this mapping consumes the one shared userland table.

Exit: `perl scripts/tests_for.pl --staged --run` passes and `t/2347-jpn-userland.t` passes.

### Slice 2 — Storage mechanism and the seed filesystem

**Estimate:** 6w

**Status:** built 2027-01-01 — host-testable pieces: `j-block` 512-byte seam, `j-fs` read-only `JSEEDIMG` seed image, `j-state` append-only commit journal, and `kernel/crates/j-virtio-blk` (16-byte request header encode/decode, status mapping, `VirtioBlk<T: BlkTransport>` implementing `j_block::BlockDevice`, legacy virtio-pci PIO transport `legacy.rs` with a 4096-aligned vring sized to the device's advertised queue up to 1024 descriptors, three-descriptor request chain, bounded used-ring poll, used-element id and status validation; 10 host tests). `kernel/crates/j-core/src/storage.rs` joins them: mount_seed/read_seed_file over j-fs; mount_state formats a blank partition or recovers an existing one; append_state; recover_state_into; `storage::selftest()` run by `selftest::run_all` in QEMU (builds/mounts a seed image, formats the state partition, appends records, writes a torn uncommitted tail, recovers the committed prefix and re-opens without reformatting). **QEMU boots from external images:** `scripts/j_kernel.pl --seed-image` builds a JSEEDIMG seed image (`kernel`, `boot.cfg`) and a 64-block JSTATE1 state image with one committed record and passes them with QEMU fw_cfg (`name=opt/j/seed,file=...`, `opt/j/state,file=...`); `storage::boot_if_present()` (called from `boot_with_region` after the selftests) reads them through the fw_cfg I/O ports 0x510/0x511 with a bounded directory walk and bounded 32 KiB buffers, mounts the seed read-only, opens the state partition, appends a committed record, writes a torn uncommitted tail, recovers the committed prefix (`replayed=2 discarded=61`) and prints the `J: storage ...` lines; `t/2365-j-storage-image-boot.t` asserts them. **Real PCI virtio-blk:** `kernel/crates/j-core/src/virtio_blk.rs` finds the legacy virtio-blk PCI function (`0x1af4:0x1001`) through `j-pci`, enables I/O and bus-master bits, drives the BAR0 I/O port block with x86 port I/O and runs the state check on the real disk; `scripts/j_kernel.pl --blk-image [FILE]` attaches a JSTATE1 state image (built by the runner, or FILE when given) on `virtio-blk-pci,drive=jstate,disable-modern=on`; the boot prints `J: virtio-blk pci 00:04.0 iobase=c000`, `capacity=64`, `state open formatted=0 records=1`, `state recovered replayed=1 last=1`, `append sequence=2`, `verify replayed=2 discarded=61 last=2`, `done ok` (a bad BAR, queue size, capacity, used element or status prints `J: virtio-blk FAIL <why>` and never panics); `t/2366-j-storage-blk.t` asserts the host tests and the QEMU disk boot.

**Paths:** `kernel/crates/j-block/`, `kernel/crates/j-fs/`, `kernel/crates/j-state/`, `kernel/crates/j-virtio-blk/`, `kernel/crates/j-core/src/storage.rs`, `scripts/j_kernel.pl`

- Block-device abstraction (virtio-blk first), read/write with an atomic-update/journal
  primitive.
- Read-only seed filesystem (A/B root, dm-verity) and the writable state-partition layout; the
  kernel exposes the state partition as a block device to user space rather than interpreting it.
- Boot from the seed image in QEMU; crash-consistency test for power-cut recovery.

Exit: QEMU boots from a seed image, mounts it read-only, opens the state partition and survives a
simulated power cut without losing committed state.

### Parallel slice — Virtio PCI capability parser (3d)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-virtio-pci`: allocation-free parser over a 256-byte PCI config image: vendor 0x1AF4, PCI device id to virtio device type (modern 0x1040..0x107F and legacy ids), capability-list walk (status bit 4, pointer at 0x34, aligned/bounded, loop guard) and vendor-specific virtio capabilities (cfg_type, bar, offset, length, notify multiplier) into a bounded `CapList`; host tests `cargo test -p j-virtio-pci` and `t/2356-j-virtio-pci.t`. Feeds slice 3/4/5 virtio drivers.

- **Device type:** modern device id 0x1040 + type and the legacy ids 0x1000.. map to the virtio type; other vendors are refused.
- **Capabilities:** common config, notify, ISR, device and vendor caps parsed with bounds checks; a bad or unaligned capability pointer, a loop and an over-full cap list are refused.
- **Tests:** `t/2356-j-virtio-pci.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-virtio-pci` passes and `t/2356-j-virtio-pci.t` passes.

### Parallel slice — Virtio split virtqueue (3c)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-virtio`: allocation-free split virtqueue over a caller byte buffer (descriptor table, available and used rings, aligned layout); `add_buffer`/`add_chain` with NEXT/WRITE flags, `publish`, `pop_used` chain reclaim, bounded errors (BadQueueSize, BufferTooSmall, EmptyChain, ChainTooLong, Unavailable, RingFull, BadIndex, Loop); host tests `cargo test -p j-virtio` and `t/2355-j-virtio-queue.t`. Feeds slice 3/4/5 virtio drivers.

- **Layout:** 16-byte descriptors, available ring (flags, idx, ring, used_event) and used ring (flags, idx, ring, avail_event) at the standard alignments; `required_bytes(size)` sizes the buffer.
- **Queue ops:** chain building links descriptors with NEXT and marks write buffers with WRITE; publish pushes a head to the available ring; pop_used validates and reclaims the completed chain; loop and bad-index detection keep a corrupted ring from hanging.
- **Tests:** `t/2355-j-virtio-queue.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-virtio` passes and `t/2355-j-virtio-queue.t` passes.

### Parallel slice — Device-capability grant table (3b)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-grant`: allocation-free bounded grant table for Mmio/Dma windows, Irq, Clock and Power with grant/check/revoke/revoke_service, overlap and duplicate refusal, full-table refusal and deterministic slot-order iteration; host tests `cargo test -p j-grant` and `t/2354-j-grant.t`. Feeds slice 3 HAL device grants and slice 6 media device grants.

- **Grant kinds:** MMIO and DMA windows (base + length), IRQ number, clock id and power id.
- **Checks:** overlapping MMIO/DMA windows refused; a second grant of the same IRQ/clock/power refused; a zero-length window refused; revoking a service frees every grant it holds; a full table refuses cleanly.
- **Tests:** `t/2354-j-grant.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-grant` passes and `t/2354-j-grant.t` passes.

### Parallel slice — PCI config-space enumerator (3a)

**Estimate:** 1w

**Status:** built 2026-12-31 — `kernel/crates/j-pci`: `PortIo` seam, 0xCF8/0xCFC config address/read, `probe` (skips vendor 0xFFFF), multi-function scan and BAR decode (I/O, MMIO32, MMIO64, size probing); host tests `cargo test -p j-pci` and `t/2349-j-pci-enum.t`. Feeds slice 3's HAL enumeration.

- **Seam:** `PortIo` supplies 32-bit port reads/writes; the kernel plugs in x86 `in`/`out`, host tests a mock config space.
- **Probe:** config address encoding, vendor/device/class/header decode, absent functions skipped (vendor 0xFFFF), multi-function header bit honoured.
- **BARs:** I/O, 32-bit MMIO and 64-bit MMIO bases plus region-size probing (write all ones, read mask, restore).
- **Tests:** `t/2349-j-pci-enum.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-pci` passes and `t/2349-j-pci-enum.t` passes.

### Slice 3 — HAL and the user-space driver framework

**Estimate:** 6w

**Status:** built 2027-01-01 (job 00001126) — `kernel/crates/j-drivers` (no_std, no dependencies outside the kernel crates): `DriverManifest` declares a service's device (by PCI address and class), BAR windows, IRQ line, DMA windows, clock and power domains; `Hal::register_device` validates an enumerated device (bars, virtio windows inside decoded BARs, duplicate/full refusal); `Hal::bind` grants only the declared resources through `j_grant::GrantTable`, refuses an undeclared/out-of-range BAR, class mismatch, already-owned device, overlapping DMA window or duplicate clock/power/IRQ, and rolls back every grant on any refusal; `Hal::check_mmio_access`/`check_dma_access` allow only a window inside the service's own grant (a driver bound to one device cannot touch another's MMIO), `Hal::irq_owner` routes an IRQ only to the service granted it, `Hal::unbind` revokes everything; `parse_virtio_config` reads a 256-byte PCI config image over `j-virtio-pci` into the virtio type, class and common/notify/ISR/device windows with every window checked against the BAR. 6 host tests (`cargo test -p j-drivers`) and `t/2367-j-drivers-hal.t`. `kernel/crates/j-core/src/drivers.rs` wires the boot PCI scan (`j-pci` + 256-byte config reads + `j-virtio-pci`) to the HAL: every enumerated device is registered (decoded BARs, firmware IRQ line or a stable synthetic line when firmware leaves it unassigned, virtio type/class and windows), then two driver-service manifests bind two legacy virtio-blk disks (`scripts/j_kernel.pl --drivers`, two `virtio-blk-pci,disable-modern=on` disks) and the boot prints `J: drivers devices=N`, `bind service=1 grants=3`, `bind service=2 grants=2`, `isolation cross=denied`, `dma confinement=ok`, `irq owner=1 line=…`, `unbind revoke=ok`, `done ok` (`t/2368-j-drivers-qemu.t`); malformed device data or a refused bind prints `J: drivers FAIL <why>` and never panics. **Ring-3 driver service:** `kernel/crates/j-core/src/driver_service.rs` runs two unprivileged ring-3 user processes that hold the `DRIVER_GRANT` capability (`0x0002_0000`) and call the new driver syscalls in `ring3.rs` — `7 j_driver_bind(device_index, caps)` binds the HAL manifest for the caller's device (the service id is the pid and the token comes from the kernel's table, so no process picks its own authority), `8 j_driver_check(kind, base, len, caps)` answers MMIO/DMA window checks from the HAL grant table, and `9 j_driver_irq(caps)` returns the IRQ line granted to the caller; each service reaches its own BAR0/DMA window, is denied the other device's MMIO and DMA outside its grant, only service 1 owns the IRQ line, and calls without the capability are refused (`E_NO_CAPABILITY`), with the boot printing `J: drivers ring3 ok`. Slice 3 exit met: a user-space driver service binds a virtio device through the HAL, holds its IRQ and DMA window and is isolated from other devices. **Fast `--drivers` boot:** `scripts/j_kernel.pl --drivers` passes fw_cfg `opt/j/fast` so `boot_with_region` skips the unrelated selftest suite (every other boot runs the full selftests); the ring-3 proof brings up the PIT timer itself and waits on the user data pages (2-tick polls, capped at 600 ticks) instead of a fixed sleep, and `t/2368-j-drivers-qemu.t` allows 240 s with one retry so the two-disk QEMU scenario is not starved under parallel suite load.

**Paths:** `kernel/crates/j-hal/`, `kernel/crates/j-pci/`, `kernel/crates/j-drivers/`

- HAL interface per device class: IRQ, MMIO mapping, DMA/IOMMU grants, clocks, power; PCI
  enumeration.
- Drivers run as unprivileged user-space services by default; the kernel grants only the device
  ranges, interrupts and DMA windows a service declares.
- virtio drivers (blk, net, console, input) behind the HAL; a test proving a driver service cannot
  touch another device's MMIO.

Exit: a user-space driver service binds a virtio device through the HAL, handles interrupts and
DMA buffers, and is isolated from other devices; tests pass.

### Slice 4 — Networking and one JawnOS service

**Estimate:** 4w

**Paths:** `kernel/crates/j-net/`, `services/`, `t/`

- virtio-net driver service plus a minimal network stack (or a ported one) behind a
  capability-gated socket/IPC endpoint.
- Boot a real JawnOS process in user space (a small native service first, then a Perl/Rust
  service) with a capability-scoped service launch.
- No house data yet; just prove the launch and the workspace IPC.

Exit: the kernel boots to a user-space JawnOS service that listens on a network endpoint and
answers a capability-scoped request; the suite passes.

**Status:** built 2027-01-01 (job 00001127) — `kernel/crates/j-core/src/net_service.rs` and the native user-space service `services/net-service/service.asm` (embedded, copied into a ring-3 code page and started at CPL 3): the boot PCI scan finds the legacy virtio-net `Network` device and the `j-drivers` HAL grants its BAR0, IRQ line and DMA window to service 1 with a kernel-derived token (cross-service MMIO and out-of-grant DMA refused, IRQ routed only to service 1); syscalls 10-13 (`SYS_NET_BIND`, `SYS_NET_SOCKET`, `SYS_NET_RECV`, `SYS_NET_SEND`) gate the service on the `CAP_NET_SERVICE` capability bit (0x00040000), so a process without it gets `E_NO_CAPABILITY` and an unbound service `E_NOT_FOUND`; the kernel binds the UDP endpoint in the `j-socket` `SocketTable` with a capability token derived from the pid (the user picks only the port, 7000 in the proof) and a bounded receive ring; the minimal stack's receive path `receive_frame` decodes and validates the legacy `j-virtio-net` header, parses the Ethernet/IPv4/UDP frame over `j-net`, inserts the sender's MAC in the `j-route` ARP cache and delivers the payload to the endpoint; the user service reads the request with `SYS_NET_RECV` and answers `J-NET-ACK` with `SYS_NET_SEND`, which resolves the next hop through the `j-route` `RouteTable` and ARP cache, builds the reply frame with `j-net`, prepends the legacy virtio-net header and parses it back (checksums, ports, payload). `t/2375-j-net-service.t` runs `scripts/j_kernel.pl --net` (a legacy virtio-net-pci device on a QEMU user-mode NIC) and asserts `J: net device`, `J: net bind service=1 grants=3`, `J: net socket port=7000`, `J: net request delivered port=7000 len=9`, `J: net user request ok len=9`, `J: net reply payload=J-NET-ACK port=4660`, `J: net isolation cross=denied`, `J: net capability denied`, `J: net done ok` and `J: net ring3 ok`. Known limitation: the `CAP_NET_SERVICE` capability bit is carried in a user register and tested by the syscall entry (the same pattern as slice 3's `CAP_DRIVER_GRANT`), not held per process by the kernel, so moving the capability bits to kernel-held per-process rights is a follow-up; the QEMU proof runs only the network service. The ARP cache learns a sender's MAC only after the frame reaches the bound endpoint on its port, so an inbound frame to no socket cannot poison the cache.

### Parallel slice — Minimal IPv4/UDP packet codec (4a)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-net` (no_std, no dependencies, allocation-free): Ethernet parse/build (14-byte header, ethertype 0x0800), IPv4 parse/build (version/IHL including options, total length, protocol, src/dst, fragment refusal, header checksum verify/compute), UDP parse/build (ports, length, pseudo-header checksum verify/compute), and one complete Ethernet/IPv4/UDP `build_udp_frame`/`parse_udp_frame` round trip, all over caller buffers with bounds checks and a bounded `NetError` (TooSmall, NotEthernet, NotIPv4, BadIhl, Truncated, BadChecksum, Fragmented, BadUdpLength, NotUdp, TooLarge). Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-net` (13 tests: round trip, empty and large payloads, checksum verify and corruption refusal, zero UDP checksum, ethertype/version/IHL refusals, truncation, fragments, malformed UDP lengths, non-UDP protocol, builder bounds/oversize, checksum vector, IPv4 options) and `t/2358-j-net-ipv4-udp.t`. Slice 4 integrates the codec into the virtio-net driver service and minimal stack behind the capability-gated socket/IPC endpoint.

- **Codec:** Ethernet (ethertype 0x0800), IPv4 (version/IHL, total length, protocol, src/dst, fragment refusal, header checksum) and UDP (ports, length, pseudo-header checksum) parse/build over caller buffers; bounded error enum; no allocation.
- **Tests:** `t/2358-j-net-ipv4-udp.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-net` passes and `t/2358-j-net-ipv4-udp.t` passes.

### Parallel slice — Capability-gated socket endpoint table (4b)

**Estimate:** 1w

**Status:** built 2027-01-01 — job 00001222 — `kernel/crates/j-socket` (no_std, no dependencies, allocation-free): `SocketTable` holds up to 16 bound endpoints (protocol `Proto::Udp`/`Proto::Stream`, port, attenuated capability token and operation mask `OP_SEND`/`OP_RECV`/`OP_CLOSE`) with a bounded receive ring of 4 datagrams of up to 256 bytes each; `bind`/`deliver`/`recv`/`send`/`close`/`dropped`/`queued`. An incoming datagram reaches only the endpoint whose protocol and port match, and a capability for one endpoint cannot read, write or close another's (token and operation-mask check); a full ring counts the drop and reports `QueueFull`; `send` builds a checked `proto+port+len+payload` frame into a caller buffer; `close` drops queued datagrams and later calls with the token are refused as `Closed` until the slot is reused; a bounded `SocketError` covers table full, port in use, duplicate token, unknown endpoint, capability denied, oversize payload, small buffer, empty ring, closed, bad capability and port 0. Host tests `cargo test -p j-socket` (7 tests) and `t/2360-j-socket-endpoint.t`. Slice 4 integrates the table between the j-net codec and the capability-gated socket/IPC endpoint.

- **Table:** 16 endpoints, each a token + operation mask, protocol and port, and a 4-slot receive ring (max 256 bytes per datagram).
- **Refusals:** wrong token/port, operation outside the mask, closed endpoint, full table, duplicate port/token, oversize payload, small buffer, empty or full ring.
- **Tests:** `t/2360-j-socket-endpoint.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-socket` passes and `t/2360-j-socket-endpoint.t` passes.

### Parallel slice — ARP cache and IPv4 route table (4c)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-route` (no_std, no dependencies, allocation-free) over caller buffers: `encode_arp`/`decode_arp` code an ARP packet (Ethernet hardware type 1, IPv4 protocol 0x0800, hlen 6, plen 4, op 1 request / 2 reply, sender/target MAC+IP, 28 bytes) and refuse a wrong hardware/protocol type or address length (`WrongType`), an unknown op (`UnsupportedOp`), a truncated buffer (`Truncated`) and a zero sender IP (`ZeroSender`); `encode_eth_header`/`parse_eth_header` handle the 14-byte Ethernet header and `build_arp_frame`/`parse_arp_frame` pair it with the ARP payload under ethertype 0x0806 (a non-ARP ethertype is refused). `ArpCache` is bounded (`MAX_ENTRIES` 64, `MAX_PENDING` 64): `insert` updates an existing IP in place or refuses a full table (`Full`), `lookup`/`touch` refresh a live entry and drop an expired one, `expire(now_ms)` removes all entries past `updated_ms + ttl_ms` (default `DEFAULT_ARP_TTL_MS` 60 s), `entries()` iterates in deterministic insertion order and `pending_add`/`pending_remove`/`pending_contains`/`pending` keep the unresolved next-hop queue. `RouteTable` holds up to `MAX_INTERFACES` 8 interfaces (IP, prefix length, MTU; refuses a prefix over 32, a zero address, a zero MTU and a full table), a default `gateway` reached through one interface, and `lookup(dest)` returns the longest-prefix-match `Route` (`next_hop`, `interface_index`, `on_link`, `prefix_len`) where an on-link destination resolves to itself and an unmatched one to the gateway, with `NoInterface`/`NoRoute`/`InvalidAddress`/`NoInterface` refusals; `Route::arp_target()` names the address ARP must resolve. Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-route` (7 tests: ARP request/reply round trip, malformed ARP refusals, Ethernet header + ARP frame round trip and wrong ethertype, cache insert/lookup/touch/expiry boundary, full table + pending list, longest-prefix on-link and gateway match, invalid prefix/zero interfaces/missing gateway interface) and `t/2369-j-route-arp.t`. Slice 4 integrates it with the j-net IPv4/UDP codec and the j-socket endpoint.

- **ARP codec:** Ethernet/IPv4 header fields, request/reply, 14-byte Ethernet header and 28-byte payload; wrong type/length/op, truncation and zero sender IP refused.
- **ARP cache:** 64 entries with insert/update, lookup, touch, expiry by `now_ms`, pending request list and deterministic order; a full table refuses new entries.
- **IPv4 routes:** bounded interfaces (prefix length, MTU), default gateway, longest-prefix lookup returning the next hop and outgoing interface, on-link vs gateway, `NoRoute` and `InvalidPrefix` refusals, ARP target for the next hop.
- **Tests:** `t/2369-j-route-arp.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-route` passes and `t/2369-j-route-arp.t` passes: ARP codec/refusals, cache lifetime/full refusal and route longest-prefix/on-link/gateway/no-route are covered.

### Parallel slice — Virtio-net header and control-queue protocol crate (4d)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-virtio-net` (no_std, no dependencies, allocation-free) over caller buffers: `VirtioNetHeader` carries the modern 12-byte (with `num_buffers`) and legacy 10-byte virtio-net packet headers (`flags` bits NEEDS_CSUM 0x01, HOST_CSUM 0x02, HOST_CSUM_DATA_VALID 0x04, HOST_CSUM_DATA 0x08, GSO 0x10, GSO_UDP 0x20; `gso_type` NONE/TCPV4/UDP/TCPV6 with the ECN bit 0x80; `hdr_len`, `gso_size`, `csum_start`, `csum_offset`), with `encode_modern`/`decode_modern`, `encode_legacy`/`decode_legacy` and `validate_header(header, frame_len)` refusing unknown flag bits, an unknown GSO type, a GSO flag without a GSO type (or the reverse), GSO_UDP with a non-UDP type, a zero gso_size, a zero hdr_len when GSO/checksum is requested, a hdr_len past the frame and checksum offsets outside the frame. `udp_checksum_offsets`/`udp_payload`/`udp_offload_header` compute csum_start and csum_offset (UDP checksum at offset 6) and the payload offset/length inside an Ethernet+IPv4+UDP frame, refusing a non-IPv4 ethertype, bad version/IHL, a non-UDP protocol and truncation. Control virtqueue commands: `encode_ctrl_mac_set`/`decode_ctrl_command` for `VIRTIO_NET_CTRL_MAC_ADDR_SET` (class 0x01, command 0x01, 6-byte MAC; zero/broadcast MAC refused) and `encode_ctrl_rx` for the RX mode commands (class 0x00, commands 0x01-0x06, bounded 0/1 value), with class/command/length/value refusals. Feature constants (MAC, STATUS, CSUM, GUEST_CSUM, GSO, MRG_RXBUF, CTRL_VQ, CTRL_RX, CTRL_MAC_ADDR, ...), `validate_features` over a supported subset and `negotiate_features(device, wanted)` answering the accepted intersection and refusing a wanted-but-unsupported or wanted-but-unoffered bit. Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-virtio-net` (9 tests: modern and legacy header round trips, header refusals, csum offsets outside the frame, UDP offsets/payload in an Ethernet+IPv4+UDP frame with IPv4 options, UDP helper refusals, control MAC set, control RX mode, feature validation and negotiation) and `t/2370-j-virtio-net.t`. Slice 4 integrates it with the virtio-net driver service, j-net, j-route and the j-socket endpoint.

- **Header:** modern 12-byte and legacy 10-byte virtio-net headers, flags/gso_type/offsets, validated against the frame.
- **UDP helper:** csum_start/csum_offset and payload offset/length inside an Ethernet+IPv4+UDP frame.
- **Control queue:** MAC_ADDR_SET (0x01/0x01) and RX mode commands (0x01-0x06) encoded/decoded with bounded value masks and refusals.
- **Features:** named bit constants, supported-subset validation and the negotiation helper.
- **Tests:** `t/2370-j-virtio-net.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-virtio-net` passes and `t/2370-j-virtio-net.t` passes: header round trips/refusals, control-queue commands and feature negotiation are covered.

### Parallel slice — L3 VPN interface (kernel)

<a id="kernel-vpn-l3"></a>

**Estimate:** 1w

**Status:** built 2027-01-01 (job 00001317) — `kernel/crates/j-vpn-l3` (no_std, allocation-free, depending only on the internal `j-net`, `j-route` and `j-socket` crates) is the kernel side of the house VPN (`docs/home-vpn-engine.md` §8). It is a capability-gated L3 interface (`open`/`attenuate` over `OP_TUN_READ`, `OP_TUN_WRITE`, `OP_KEY_INSTALL`, `OP_PEER_CONFIG`, `OP_TRANSPORT`) registered in `j-route` (`PeerRoute`, `add_peer_route`, `set_exit_node`, `clear_exit_node`, `lookup_peer`; `lookup` competes peer prefixes with interface routes and falls back to the exit-node default). A 36-byte VPN wire header (`JVPNL3` magic, version, flags, algorithm id, peer, epoch, counter, payload length, FNV-1a checksum) carries a sealed inner IPv4 packet; the first 28 header bytes are the AEAD associated data. The 64-counter replay window is two-phase (`peek` is a pure pre-check, `PacketCrypto::open` runs next, `commit` only after it succeeds), and `MAX_COUNTER_JUMP` (1 << 20, the `j-vpn` reference) bounds a forward jump so a forged frame moves no window state. Key slots are installed through `OP_KEY_INSTALL` with a per-peer current epoch and send counter; the AEAD itself is the `PacketCrypto` seam (host tests use a deterministic mock, `j-vpn` supplies the real cipher) — the handshake, key agreement and policy stay in the service and the kernel holds only key slots, the nonce window and the header/route/delivery checks. `tun_deliver` parses the outer Ethernet/IPv4/UDP frame with `j-net`, checks the peer, epoch, algorithm, key, replay window, opens the seam, then enforces the peer's inner prefix grant and the NAT/DNAT boundary (`SnatExit`, `Dnat { protocol, port }`, `LanInbound { peer }`), every refusal counted; `tun_write` routes an inner packet, applies the exit SNAT rule, seals it and queues an `j_net::build_udp_frame` on the VPN transport port (41820) through `j-socket`'s sized VPN endpoint (`VPN_MAX_DATAGRAMS` 8, `VPN_MAX_PAYLOAD` 2100, `bind_vpn`/`deliver_vpn`/`recv_vpn`/`send_vpn`/`close_vpn`); `tun_read` drains the bounded TUN queue (8 packets of at most 1420 bytes). The network device grant stays with the `j-drivers`/`j-grant` driver service; the VPN TUN endpoint capability is this interface's own capability table. Tests: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-vpn-l3 -p j-route -p j-socket` (9 + 7 + 7 host tests, including the forged-packet replay-window test and the NAT/DNAT boundary test) and `t/2377-j-kernel-vpn-l3.t`, which also runs the QEMU `J: selftest vpn_l3 ok` boot (j-core's `test_vpn_l3`). **Bridge and net-service wiring (job 00001351, 2027-01-01):** `kernel/crates/j-vpn-l3/src/bridge.rs` bridges the `PacketCrypto` seam both ways with the house protocol crate (`j-vpn-l3` now depends on `j-vpn`): `SeamSuite` implements `j_vpn::CryptoSuite` over any `PacketCrypto` seam (checks the `JVPN0001` `DataHeader` version, algorithm id against `j_vpn::cipher_alg_supported`, key epoch and peer; builds the 56-byte header AAD; seals/opens through the seam), so `j_vpn::PeerTable::accept_authenticated` (two-phase replay `peek`/`commit`, `MAX_COUNTER_JUMP`, grant check after the tag) drives the kernel seam; `SuiteCrypto` implements the L3 seam over any `j_vpn::CryptoSuite` (the L3 28-byte AAD fills the 32-byte peer slot of the `JVPN0001` header so the suite authenticates the whole L3 header; payload length is the sealed length; an algorithm downgrade is refused). `kernel/crates/j-core/src/vpn_bridge.rs` holds the kernel's one L3 interface; `net_service::receive_frame_with_crypto` routes a frame on `VPN_TRANSPORT_PORT` (41820) to `vpn_bridge::deliver_transport` -> `tun_deliver` instead of a socket endpoint (matched before the outer-IP check because the outer address is the interface's `outer_ip`), and `net_service::vpn_nic_frame` seals an inner packet (`tun_write` + `transport_recv`) into a legacy-virtio-net NIC frame; the QEMU `vpn_l3` selftest drives that full round trip through the net service. The `j-remote` `TransportAuth` seam for the relay/direct-UDP path remains a later wiring. Host tests: 4 bridge tests in `cargo test --offline --manifest-path kernel/Cargo.toml -p j-vpn-l3` (13 total).

**Paths:** `kernel/crates/j-vpn-l3/`, `kernel/crates/j-route/`, `kernel/crates/j-socket/`, `kernel/crates/j-core/src/selftest.rs`, `t/2377-j-kernel-vpn-l3.t`

- **L3 interface:** capability-gated interface, per-peer prefix routes, optional exit-node default route.
- **TUN endpoint:** `tun_write`/`tun_read` under the capability, bounded queue, counted drops.
- **Encapsulation:** VPN header plus AEAD seam inside an Ethernet/IPv4/UDP frame on the transport port, sized `j-socket` ring.
- **Boundary:** peer prefix grant, NAT/DNAT rules, replay window peek/commit, bounded counter jump.
- **Tests:** `t/2377-j-kernel-vpn-l3.t`, host tests in the three crates and the QEMU `vpn_l3` selftest.

Exit: a host packet routes through a peer prefix or the exit node into a sealed transport frame, the far side verifies header, epoch, key, replay and AEAD, enforces the prefix grant and NAT/DNAT rules and reads the inner packet out of the TUN endpoint; forged frames change no state; tests pass.

### Slice 5 — Display, input and the compositor port

**Estimate:** 6w

**Paths:** `kernel/crates/j-display/`, `kernel/crates/j-input/`, `desktop/compositor/`

**Status:** built 2027-01-01 (job 00001128) — the display and input mechanisms and the user-space compositor proof. `kernel/crates/j-display` adds the scanout surface (`Surface`, `PixelFormat` bgrx/rgbx encode/decode, mode selection `choose_mode`/`mode_fits` over the EDID mode list), the damage-only page flip (`flip`: copies only the clipped damage rectangles from the back buffer to the scanout, refusing a short buffer) and the kernel-owned software cursor (`Cursor`: bounded 32x32 image with transparent pixels, clamped position, saved pixels restored before each compose, `present` restores, flips, then composites). `kernel/crates/j-input` adds the virtio-input record decoder (`VirtioInputEvent` 8-byte little-endian record, `evdev_to_scancode` for the PC set-1 keymap, `decode_virtio_event` for keys, pointer motion/buttons, wheel and the sync boundary; unhandled records are ignored). `kernel/crates/j-compositor` (new, no_std, depends only on j-display/j-input) is the host-testable compositor core: a bounded window table, focused title bar, desktop colour, software cursor and a damage region; `render` paints only the pending damage (a damaged-list overflow falls back to a full redraw), a key press damages only the focused window, Tab cycles focus and damages both windows, pointer motion damages the old and new cursor rects. `kernel/crates/j-boot` reads the UEFI GOP mode (framebuffer base/size/width/height/stride/pixel format) before `ExitBootServices` and calls `j_core::boot_with_framebuffer`. `kernel/crates/j-core/src/display.rs` is the kernel mechanism: `Surface::new` over the firmware framebuffer, a contiguous back buffer from the frame allocator, the **modern** virtio-pci input driver (`virtio-input` type 18 device 0x1052: capability parser, common/notify/ISR BAR windows — a BAR above the identity-mapped 4 GiB is remapped uncached into the shared slot-0 MMIO window by `paging::map_kernel_mmio` — feature negotiation with `VIRTIO_F_VERSION_1`, event queue 0 with 8 event buffers, status DRIVER_OK, polling) feeding the capability-gated `j-input` `InputQueue` (owner token injects, attenuated `OP_READ` token reads). Syscalls 14 `j_display_info(out_va, caps)` (surface facts into the caller's data page), 15 `j_display_flip(rects_va, count, caps)` (validates the user's damage rectangles, flips them, composites the cursor) and 16 `j_input_read(out_va, caps)` (pops one decoded event; the compositor can read input but never inject), gated by `CAP_DISPLAY`/`CAP_INPUT`; `ring3::map_user_pages` maps the back buffer at `FB_VA`. The ring-3 compositor service (asm, like the driver service) draws the desktop and two windows, flips the full first frame, then reads input and on a key press redraws the focused window with its keyed body colour and flips only that window's damage rectangle (Tab redraws the second window). `scripts/j_kernel.pl --display` boots with a `virtio-keyboard-pci` and a QMP socket, takes a `screendump` when the kernel prints `J: display ready`, injects a key with `input-send-event`, takes a second `screendump`, and checks both PPM frames (desktop, borders, focused/unfocused title bars, both bodies; after the key only the focused window's body changed and no pixel changed outside its damage rectangle); the boot proof prints `J: display framebuffer …`, `J: display input virtio-input …`, `J: display ready flips=1`, `J: display key scancode=0x1e char=a`, `J: display redraw flips=2 redraws=1` and `J: display done ok`. `t/2378-j-display-compositor.t` pins the crate/kernel/runner/doc surface and runs the host tests plus the QEMU display proof. The host compositor core is the window/damage model the ring-3 service realises; running the wlroots `desktop/compositor` itself over J stays a later port (it needs libc/Wayland).

**Slice 5 follow-up built (job 00001338, 2027-01-02):** the host-testable port model of the JawnOS desktop compositor and the USB HID input seam. `kernel/crates/j-compositor/src/port.rs` (exported as `j_compositor::port`; no_std, allocation-free) is the bounded port of the `desktop/compositor/wm.c` window-manager policy over the J display/input mechanisms: `Wm` holds 32 native `WmWindow`s and 16 page `PageWindow`s, desks (1-based), stack order, focus/refocus and stack cycling, the floating/tiled/fullscreen/minimised states, the 32-pixel `jawnos-coordinator` bar strip across the bottom of the usable area, `set_geometry`/`resize_at` with the wlroots edge bit positions (a covering window's interior occludes a lower window's edge), `at` hit-testing with the bar on top, the 70% centred floating default, the page-surface `jawnos-window:` prefix, `stack_rows` occlusion, the page title-bar action queue (`close`/`minimize`/`fullscreen`, FIFO and per-id drain) and `page_settle_focus`. `kernel/crates/j-input/src/usb_hid.rs` (exported as `j_input::usb_hid`; no_std, allocation-free) decodes USB HID boot-protocol reports: `HidKeyboard` takes the 8-byte keyboard report (modifier bitmask, six page-0x07 usages) through `hid_usage_to_scancode` to PC set-1 scancodes with modifier-bit edges, press/release diffs, no re-report of held keys and phantom/unmapped usages ignored, and `HidMouse` takes the 3-byte boot report (button mask, signed motion) plus the wheel byte into `InputEvent`s ending in a `Sync` that feed the `InputQueue`/`Keymap`/`PointerState`. Host tests: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-input -p j-compositor` (6 compositor-port + 4 USB HID tests beside the existing ones) and `t/2389-j-compositor-port.t` (static pins plus the host tests). Kernel VM runs stay on ks5 VM 104 (`perl scripts/j_kernel_vm.pl`), not the dev box. Named remainder (later owner-approved window): binding `desktop/compositor` (wlroots and the Wayland/libc layer) as the ring-3 J service, the USB HID kernel driver (xHCI/OHCI) on the QEMU ladder and the on-box hardware pieces.

- KMS/framebuffer mode setting, page flip and cursor; keyboard/pointer input (virtio-input first,
  then USB HID).
- Run the existing `desktop/compositor` (or the `jawn-ui` host) as a user-space service over the
  kernel's display/input mechanisms; compositing and damage stay in user space.
- A QEMU display test that presents a frame and reacts to an injected input event.

Exit: a user-space compositor presents a frame on the kernel's display, receives input, and two
windows redraw on damage; the suite passes.

### Parallel slice — Display mode table and damage-region helpers (5a)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-display` (no_std, no dependencies, allocation-free): `parse_edid` reads a 128-byte EDID base block (header and checksum, manufacturer/product/serial, established timings, 8 standard timing entries, 4 detailed timing descriptors with the first DTD marked preferred) into a bounded `ModeList` (width, height, refresh in mHz, preferred flag), refusing a truncated block, bad header/checksum, zero timing and out-of-range timing; `DamageRegion` is a bounded rectangle list (add with overlapping/adjacent coalescing, add_clamped, clamp_all, coalesce, count, clear). Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-display` (9 tests: good 1080p preferred mode, established+standard timings, bad header/checksum/truncation, zero timing, out-of-range timing and monitor-descriptor skip, non-preferred second descriptor, damage add/clamp/coalesce/count/clear) and `t/2361-j-display-mode.t`. Slice 5 integrates it with the KMS/framebuffer mechanism and the compositor port.

- **Parser:** EDID base block header/manufacturer/product, established timings, detailed timing descriptors for preferred/additional modes (width, height, refresh, preferred flag); bounded mode count; error enum.
- **Damage:** bounded rectangle list with add, clamp to a screen extent, coalesce overlapping or adjacent rects, count, clear.
- **Tests:** `t/2361-j-display-mode.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-display` passes and `t/2361-j-display-mode.t` passes.

### Parallel slice — Input event queue and keymap crate (5b)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-input` (no_std, no dependencies, allocation-free): `InputQueue` is a bounded FIFO of 64 `InputEvent`s (key press/release with keycode, pointer motion dx/dy, pointer button, wheel on a vertical/horizontal axis, `Sync` report boundary); a push while full drops the event, increments `dropped()` and returns `QueueFull`, `pop` refuses `Empty`, `iter()` walks FIFO order and `clear()` empties the queue. The read seam is capability-gated: `open_owner(token)` registers the input/compositor token (`OP_READ | OP_INJECT | OP_GRANT`); `attenuate` delegates an attenuated token clipped to `OP_READ`/`OP_INJECT` (never `OP_GRANT`); `inject` needs `OP_INJECT` and `read` needs `OP_READ`, forged/unknown/zero tokens are refused with `CapabilityDenied`, and `revoke` withdraws a token (bounded 8-slot cap table). `Keymap::pc_set1()` maps PC set-1 scancodes (digits, letters, punctuation, space/tab/enter/backspace/escape) to ASCII with a US shift table and tracks shift/ctrl/alt state from modifier key events (`key_event`/`apply_event`), refusing unmapped scancodes with `UnknownKey`. `PointerState` accumulates motion clamped to the `width` x `height` extent without overflow, refuses out-of-extent absolute positions, keeps an 8-button mask and applies `PointerMotion`/`PointerButton` events while ignoring others. Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-input` (6 tests: queue order/wrap, overflow count, modifier+key translation, pointer clamp and buttons, read-vs-inject with wrong/forged tokens, attenuation/revoke/cap-table-full) and `t/2364-j-input-event.t`. Slice 5 integrates the queue and keymap between the input drivers (virtio-input, then USB HID) and the compositor input path.

- **Queue:** bounded events with overflow count, FIFO order/wrap and the sync boundary.
- **Keymap:** bounded PC set-1 table to ASCII plus shift/ctrl/alt state; unknown keys refused.
- **Pointer:** clamped accumulation to a screen extent and an 8-button mask.
- **Capability seam:** attenuated tokens with OP_READ/OP_INJECT; a read-only service cannot inject; wrong token/op refused.
- **Tests:** `t/2364-j-input-event.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-input` passes and `t/2364-j-input-event.t` passes: event order/overflow, keymap/modifiers, pointer clamp and capability separation are covered.

### Parallel slice — ACPI RSDP/RSDT/MADT parser (8a)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-acpi` (no_std, no dependencies, allocation-free) over caller buffers: `find_rsdp` scans a 16-byte aligned region for the RSDP signature and validates the 20-byte checksum (revision 0 RSDT address) plus, for revision 2, the 36-byte extended checksum and XSDT address; `parse_sdt_table` walks an RSDT (4-byte entries) or XSDT (8-byte entries) into a bounded `SdtList` (`MAX_TABLES` 32) of signature/length/physical-address entries and `read_sdt_header` fills an entry's signature and length from its own table buffer; `parse_madt` parses the MADT (ACPI "APIC") table into a bounded `Madt`: local APIC entries (ACPI id, APIC id, enabled/online-capable flags, `MAX_LOCAL_APICS` 64), I/O APIC entries (`MAX_IO_APICS` 16), interrupt source overrides (`MAX_ISOS` 32), the local APIC address and the PCAT compatibility flag, skipping unknown entry types by their length. Every declared length is checked before stepping and a malformed table answers an `AcpiError` (`BadChecksum`, `BadSignature`, `TooSmall`, `Truncated`, `BadLength`, `TooManyEntries`, `NotFound`, `UnsupportedRevision`) instead of panicking. Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-acpi` (9 tests: RSDP v0/v2 find+checksum, bad RSDP checksum/signature/size, RSDT and XSDT walks, malformed SDT tables, SDT entry header read, MADT BSP+AP with I/O APIC and ISO, unknown entry skip, malformed MADT entries, bounded local APIC list) and `t/2366-j-acpi-madt.t`. Slice 8 uses it for ACPI timers/NVMe/USB and the SMP follow-up replaces its BSP+1 assumption with the MADT APIC ids.

- **RSDP:** find by signature and validate the 20-byte checksum; revision 2 adds the 36-byte extended checksum and XSDT address.
- **RSDT/XSDT:** bounded list of entry signature, length and address; entry length validated before stepping.
- **MADT:** local APIC entries (ACPI id, APIC id, enabled/online-capable), I/O APIC entries, interrupt source overrides, local APIC address and PCAT flag; unknown entry types skipped by length.
- **Errors:** bounded `AcpiError` enum; no panic on malformed tables.
- **Tests:** `t/2366-j-acpi-madt.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-acpi` passes and `t/2366-j-acpi-madt.t` passes: RSDP find/checksum, RSDT/XSDT walk, MADT local/IO APIC + ISO parse and malformed-table refusals are covered.

### Parallel slice — Media DMA-ring and buffer-descriptor crate (6a)

**Estimate:** 1w

**Status:** built 2027-01-01 — `kernel/crates/j-media` (no_std, no dependencies, allocation-free, metadata only — no payload bytes and the kernel never inspects content): `MediaBuffers` is a bounded table of 16 zero-copy buffer descriptors (handle, base/offset/length, format tag/stride, owner service id, valid byte range) with a 32-entry grant table; `create` validates the geometry (non-zero length, no overflow, valid range inside the buffer, stride 0 or within the buffer) and returns `(handle, owner_token)` where the owner token carries `OP_READ | OP_WRITE | OP_GRANT`; `grant` delegates an attenuated token clipped to `OP_READ`/`OP_WRITE` (never `OP_GRANT`), `check` validates service, token, handle and op, `update_valid_range` requires `OP_WRITE`, and `revoke` / `revoke_token` / `revoke_service` / `destroy` withdraw authority; `iter()` walks live descriptors in deterministic slot order. `DmaRing` describes an audio DMA ring (capacity in frames, frame size, wrapped read/write positions, queued/free frames, `frame_offset`, `bytes_queued`) with `fill`/`queue` and `consume` refusing zero transfers (`ZeroTransfer`), overflow (`RingFull`) and underflow (`RingEmpty`) without changing state. Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-media` (10 tests: grant/check/revoke across services, attenuation and no delegation from a child token, revoke_service/destroy, descriptor and grant table full, deterministic iteration, valid-range update needs write, bad specs, DMA ring fill/consume/wrap/errors and multi-cycle wrap) and `t/2362-j-media-buffer.t`. Slice 6 integrates it with the audio/video services and the media router.

- **Descriptors:** handle, base/offset/length, format tag/stride, owner service, valid range; bounded table; metadata only.
- **Grants:** attenuated capability token with read/write ops per service; check, revoke, revoke_service, destroy; full-table, bad-op and bad-range refusals.
- **DMA ring:** capacity/frame size, wrapped read/write positions, queued/free frames, fill/consume with bounded overflow and underflow errors.
- **Tests:** `t/2362-j-media-buffer.t` claims the crate and runs the host tests.

Exit: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-media` passes and `t/2362-j-media-buffer.t` passes: descriptor grant/revoke/isolation and DMA ring fill/consume/wrap refusals are covered.

### Slice 6 — Audio/video mechanisms and the media router

**Estimate:** 6w

**Paths:** `kernel/crates/j-media/`, `engine/crates/jawn-audio-core/`, `engine/crates/jawn-video/`

**Status:** built 2027-01-01 (job 00001129, remainder job 00001344) — the media router, the media mechanisms and the ring-3 audio/video service proof. `kernel/crates/j-media-router` (no_std, depends only on j-media): bounded endpoints owned by services (`EndpointKind`: app stream, audio in/out, video in/out, microphone, camera, screen) that only accept their format family; capability-gated edges (`connect` needs both endpoint owner tokens and an exact format match, so audio and video families never cross and there is no codec in the router); zero-copy buffer routing (`route` checks the producer's buffer with the producer token and the edge format, delegates a read-only grant to the consumer service in the `j-media` table and returns the same geometry; `consumer_check` answers whether a service holds that read grant); capture devices (microphone, camera, screen) granted only when a `CaptureGate` — the privacy filter and permission seam (`DenyAll` by default, `PermissionGate` per service and device) — allows them; `revoke_endpoint`/`revoke_service` drop endpoints, edges, router-delegated consumer grants, capture grants and buffer grants when a service stops. `kernel/crates/j-media` adds the media device power policy (`DevicePower`: Active→Idle→Suspended by idle ticks, activity/resume/suspend, transitions) and the `MediaClock` (frame position, frames↔nanoseconds at a sample rate). `kernel/crates/j-core/src/media.rs` is the kernel mechanism: the router, the buffer table, audio DMA rings, the media clock and the device power state are exposed to privileged ring-3 services through syscalls 17–24 gated by `CAP_MEDIA` — `j_media_endpoint(kind, format, caps)`, `j_media_connect(from, to, caps)` (both endpoints must belong to the caller's service), `j_media_buffer(length, format, caps)`, `j_media_route(edge, handle, caps)`, `j_media_check(handle, caps)`, `j_media_ring(capacity, frame_size, caps)`, `j_media_ring_push(frames, caps)` and `j_media_capture(device, caps)` (through the kernel's `PermissionGate`). `scripts/j_kernel.pl --media` boots with fw_cfg `opt/j/media` and runs the proof: the privacy gate consents the microphone to the audio service only; the ring-3 video service (pid 2) registers an AppStream + VideoOut pair at RGBA8, connects, creates a buffer and routes it (its route and read grant succeed, its microphone capture is refused `E_CAPTURE_DENIED`); the ring-3 audio service (pid 1, `PRIO_MEDIA_RT` real-time class, with the kernel proof thread raised to the mechanism band so the RT yield loop cannot starve it) registers an AppStream + AudioOut pair at PCM S16, connects, routes a 48000-byte buffer, checks its read grant, is granted the microphone and refused the camera, creates a 64-frame audio DMA ring and keeps queueing frames while the kernel plays 64 frames from the ring (`underruns=0`), advances the media clock by the played frames and moves the device power state Active→Suspended→Active. It prints `J: media endpoints=4 edges=2 routed=2`, the per-service route/check lines, the three capture decisions, `J: media audio class=rt priority=5 ring_consumed=64 underruns=0 pushes=N clock_frames=64`, `J: media power ...` and `J: media done ok`. Tests: `cargo test -p j-media` (12), `cargo test -p j-media-router` (6), `t/2380-j-media-router.t`, `t/2381-j-media-services.t` (static pins plus the QEMU `--media` proof). Known limitation (same pattern as `driver_service` and `net_service`): the media syscalls check a caller-supplied `CAP_MEDIA` bit rather than a kernel-held per-process capability; the service identity in the router is the pid. Named remainder: porting the existing `jawn-audio-core`/`jawn-video` engine crates (codecs and real audio devices) onto these ring-3 services, interrupt-driven DAC playback and DMA-BUF/IOMMU zero-copy mappings. **Engine port built (job 00001369, 2027-01-01):** `kernel/crates/j-media/src/dac.rs` adds the interrupt-driven DAC (`AudioDac`: one DMA ring drained one period per `tick_irq`; a short ring plays what it has, pads the period with silence and counts the underrun; `queue` bounded by free frames; a stopped DAC refuses), the capture ring (`AudioCapture`: `start(granted)` refuses without the capture grant, `push` fills free frames and counts drops, `drain` bounded) and the DMA-BUF IOMMU mapping table (`IommuMap`: `map` requires the service's grant covering `OP_READ`/`OP_WRITE` plus page-aligned bounded disjoint IOVAs, `translate` answers the buffer handle and DMA address, `unmap`/`revoke_service`/`revoke_buffer` revoke with the grant, bounded to 16 mappings). `kernel/crates/j-media-router` adds the bounded engine pipeline table (`MAX_PIPELINES` 8): `register_pipeline(gate, service, kind, input_format, output_format, capture)` checks the format family (audio PCM, video RGBA8) and refuses a capture device the `PermissionGate` did not grant (`CaptureDenied`), with `pipeline`/`pipelines_of`/`revoke_pipelines`/`pipeline_count`. The engine crates expose their pipeline descriptors (`engine/crates/jawn-audio-core/src/media_service.rs` and `engine/crates/jawn-video/src/media_service.rs`: bounded stage chain, formats, capture device, host-tested) which the privileged services mirror. The `--media` QEMU proof now also exercises DAC playback with two periods and two underruns, the gated capture ring, an IOMMU map/translate/revoke and the engine pipelines (audio microphone capture allowed, video camera capture denied, render registered, both revoked), printing `J: media dac rate=48000 period=16 ring=64 played=40 silence=24 underruns=2 irqs=4`, `J: media capture rate=48000 ring=32 frames=16 drained=16 granted=1`, `J: media iommu mapped=1 translate=ok bytes=4096 revoked=1` and `J: media engine pipelines=2 capture=allowed video_capture=denied revoked=2`. `cargo test -p j-media` (15), `cargo test -p j-media-router` (6 unit + the `tests/pipelines.rs` integration test) and `t/2381-j-media-services.t` pin it. The `CAP_MEDIA` caller-supplied-capability limitation is unchanged (recorded above). Remaining: running the full engine codecs inside the ring-3 service and the real virtio-snd/HDA interrupt source. Freja II review follow-ups recorded: the `state()` accessor's single-hart safety invariant is documented beside it in `kernel/crates/j-core/src/media.rs` (only the int 0x80 media syscall path on the BSP hart, which never yields and runs with preemption masked, and the boot-time `boot_if_present` proof touch media state; never an IRQ handler or another hart), `sys_buffer`'s base is documented as a descriptor tag that is never dereferenced until an IOMMU map, and `sys_route` bounds the edge through the checked `router.edge()` lookup instead of a magic cap.

- Kernel mechanisms: audio DMA rings and clocks, DMA-BUF + IOMMU zero-copy buffer sharing,
  interrupt delivery, real-time scheduling and device power states.
- Port `jawn-audio-core` and `jawn-video` as privileged user-space services; implement the
  userspace media router (Studio patchbay graph generalised to system endpoints).
- Capability-gated device grants for mic/camera/screen; the privacy filter/permission layer gates
  capture. No codec or pipeline in the kernel.

Exit: a user-space audio service and a video service exchange a zero-copy buffer through the
router, an audio stream plays at real-time priority, and a device is granted only to the
authorised service; tests pass.

### Slice 7 — JawnQL as the state filesystem

**Estimate:** 6w

**Paths:** `engine/crates/jawnql-service/`, `kernel/crates/j-fs/`, `lib/JawnOS/DB.pm`

- Run `jawnql-service` on the state partition as a userspace file server: typed objects plus
  content-addressed blob extents (`jawnql-chunk`), encryption at rest, WAL/MVCC recovery.
- A POSIX/object namespace shim so existing JawnOS code resolves objects; the kernel never parses
  JawnQL.
- Migrate a small JawnOS dataset onto it and prove a power-cut recovery and a sync round-trip.

Exit: a JawnOS service reads and writes typed objects and a blob through `jawnql-service` on the
state partition, survives a power-cut injection and syncs to a peer; tests pass.

**Status:** built 2027-01-01 (job 00001130) — `engine/crates/jawnql-service/src/statefs.rs` (exported from `engine/crates/jawnql-service/src/lib.rs` as `pub mod statefs` under the `service` feature) and `StateFs` run `jawnql-service` on a state-partition directory over one encrypted durable MVCC store (`jawnql-txn::durable`, `state.jawnql` + `.jwal`): typed objects (`ObjectKind` Text/Json/Counter/Event/Media at a normalized namespace path, committed one object per commit), content-addressed blob extents (a blob is split by `jawnql-chunk`'s content-defined `Chunker`, 1 KiB min / ~4 KiB average / 16 KiB max so one chunk fits a 32 KiB durable WAL page; each chunk addressed by `keyed_chunk_id(KHouse-derived chunk key, chunk)`, a new extent committed in its own transaction and once per id in the `blob_chunks` table, then the manifest and the `Media` object committed last so a power cut can only leave unreferenced extents — `put_blob` dedupes identical extents, `get_blob` re-verifies every chunk's content address and the total length), and the namespace shim (`normalize_path`, `namespace_uri`/`parse_uri` for `jawnos-state://<path>`, `resolve` → `Object`/`Blob`/`Directory`, `readdir`); `migrate_dataset` writes a small JawnOS dataset (rows as Json objects under `/<table>/<key>`, blobs under `/media/<name>`, row by row and blob by blob, answering the last commit); `simulate_torn_wal` + reopen proves the WAL/MVCC power-cut recovery (committed prefix kept, later commits dropped, store accepts new commits); `sync_to` (feature `peer`) pushes the objects and blob extents as signed `jawnql-repl` peer envelopes (`Outbox` → `PeerSync::build_push` → `PeerEnvelope::decode` → `apply_push` → `apply_changes` → push-ack); `apply_changes` pre-validates every replicated record before writing anything — object keys must be canonical normalized namespace paths (root, traversal and non-canonical keys refused), objects and manifests must decode, chunk keys must be 32 lowercase hex digits whose payload re-hashes to the keyed content address within the 16 KiB chunk cap, and payloads are capped per record (64 KiB object/manifest, 16 KiB chunk) and per call (4 MiB), so a hostile signed feed is refused (`BadPath`/`Corrupt`/`TooLarge`) and applies nothing, and a peer with a different key cannot hold the content-addressed extents. `children_of` scans `TABLE_OBJECTS` per `resolve`/`readdir` (prefix-index note for growth). `lib/JawnOS/DB.pm` gains the pure namespace helpers `statefs_normalize_path`/`statefs_uri`/`statefs_parse_uri`/`statefs_kind_for_path` so existing JawnOS code resolves objects without the kernel parsing JawnQL. Host tests `cargo test --offline --manifest-path engine/Cargo.toml -p jawnql-service statefs` (object round trip + encryption at rest, blob content addressing/round trip/dedup, namespace resolve/readdir/URI, power-cut torn WAL recovery, dataset migration, malformed object/chunk corruption refusal, peer sync round trip, hostile replicated-record refusal) and `t/2376-j-statefs.t` claim the module and the Perl helpers.

### Slice 8 — Real-hardware bring-up: box first, then laptop

**Estimate:** 12w

**Paths:** `kernel/crates/j-acpi/`, `kernel/crates/j-gpu/`, `kernel/crates/j-power/`

**Status:** host-testable groundwork built 2027-01-01 (job 00001131; the physical bring-up is a later owner-approved window — nothing here changes the box's or laptop's boot order):

- `kernel/crates/j-acpi/src/hardware.rs` (exported as `j_acpi::hardware`): `parse_fadt` over the fixed FADT layout (SCI_INT, SMI_CMD/ACPI_ENABLE/ACPI_DISABLE, the PM1a/PM1b event and control blocks, PM timer, GPE0/GPE1 blocks, flags; signature/length/checksum/PM1a-control checks), the 3.579545 MHz PM timer (`PM_TIMER_HZ`, `pm_ticks_to_us`/`pm_ticks_to_ms`, `PmTimer` 24-bit wrap tracker), PM1 status decoding (`decode_pm1_status`: power button, sleep button, RTC alarm, wake status), the lid switch edge (`lid_event`) and the S3 sleep control value (`sleep_control` + `SleepTypes::intel_s3`, SLP_TYP in bits 10..12 with `PM1_SLP_EN`; S4/S5 refused as suspend targets).
- `kernel/crates/j-gpu`: the Intel GPU/KMS bring-up model — `classify` (Intel vendor 0x8086 + display class; `SKYLAKE_HD530` 0x1912 for the box, `ALDERLAKE_IRIS_XE` 0x46A6 for the laptop, other Intel display devices as `IntelOther`, non-Intel/non-display refused), `probe` (MMIO >= 16 MiB and aperture >= 64 MiB, both non-zero and page aligned), `pick_mode` (preferred supported EDID mode else first supported, limits 320..4096 x 200..2304), `Kms` (`set_mode` with a page-aligned framebuffer and a 64-byte-aligned stride, `page_flip`, `set_cursor` clamped inside the mode, flip count).
- `kernel/crates/j-power`: the power management state machine — `PowerState` (Running, SuspendRequested, Suspending, Suspended, Resuming, WakeFailed), `PowerEvent` (lid, power/sleep button, idle tick, suspend entered/failed, wake, resume done), `PowerManager::handle` (lid close or sleep/power button -> SuspendRequested, idle-timeout suspend of a closed lid, S3 entry, lid-open/power-button wake -> Resuming -> Running, a failed suspend rolling back through WakeFailed with counters), `PowerError::BadTransition` for events that do not fit the state, `lid_event` for the lid edge.
- **Port-I/O glue (job 00001375):** `kernel/crates/j-acpi/src/hardware.rs` adds `PmPortIo` (inw/outw/inl/outb seam) and the register glue over the FADT: `read_pm_timer_io` (32-bit when the FADT flag says so, else 24-bit masked), `read_pm1_status_io`, `clear_pm1_status_io` (write-1-to-clear), `enter_sleep_io` (writes the `sleep_control` word to PM1a_CNT and PM1b_CNT when present, refusing S4/S5), `acpi_enable_io` (SMI command port); ports are range-checked and 0/out-of-range refused, with a recording mock in the host tests.
- **EDID and mode-set model (job 00001375):** `kernel/crates/j-gpu/src/edid.rs` parses/builds the 128-byte EDID base block (header, checksum, manufacturer/product, 18-byte detailed timings decoded from the nibble-bit fields into `Mode`, preferred = DTD slot 1; bad header/checksum/too-small refused); `kernel/crates/j-gpu/src/modeset.rs` encodes the HD 530/Iris Xe mode-set register plan (`plan_modeset`: transcoder off, pipe config, pipe source, plane stride/surface/control, transcoder on; 7 bounded writes; mode/framebuffer/stride/alignment refusals) and `verify_modeset` reads the writes back to the geometry (missing enable or mismatched geometry refused).
- **User-space GPU stack model (job 00001375):** `kernel/crates/j-gpu/src/gpu_stack.rs` is the bounded command ring a display service submits (`Alloc`, `DrawRect`, `Flip`, `Nop`; `MAX_BUFFERS` 8, `MAX_RING` 8 over a 64 MiB aperture at 0xC0000000): allocations page-aligned and bounded (`ApertureFull`), draws bounded by the set mode and a known buffer (`NoModeSet`/`BadCommand`), flips through `Kms::page_flip`; overflow, empty-ring and unknown-buffer refusals are typed.
- `kernel/crates/j-core/src/selftest.rs`: the `hw_bringup` QEMU selftest (`J: selftest hw_bringup ok`, run by `scripts/j_kernel.pl --selftest`) drives the FADT/PM timer/S3 control value, the HD 530 classification/probe/mode-set/flip/cursor and the lid-close -> suspend -> lid-open -> resume plus failed-suspend rollback flow, and (job 00001375) the port-I/O glue over a recording mock (S3 write to PM1a_CNT 0x404, ACPI enable), the EDID parse of a built 1920x1080 block, the mode-set plan/read-back and the GPU stack alloc/draw/flip, printing `J: hw_bringup portio=ok sleep=9216 edid=1920x1080 modeset=ok stack=flips:1`. Host tests: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-acpi -p j-gpu -p j-power` (17 + 11 + 5) and `t/2384-j-hw-bringup.t` (static pins, the host tests and the QEMU selftest boot).
- **NVMe driver model (job 00001415):** `kernel/crates/j-nvme` (no_std, depends only on `j-block`) is the host-testable NVMe protocol driver over an `NvmeTransport` seam: the 64-byte `NvmeCommand` (opcode/flags/cid/nsid/PRP/cdw10-15 with constructors for Identify, Create I/O CQ, Create I/O SQ, Read and Write) and the 16-byte `NvmeCompletion` (result, SQ head/id, cid, phase tag, status field decoded to the bounded `NvmeError`), the `NvmeQueue` Admin/Io split (0x01 is both Create I/O SQ and Write), the CAP/CC/CSTS/AQA register model and doorbell offsets, the bounded `QueueRing` (power-of-two depth up to 256, full refusal, used-slot wrap and the expected phase that flips when the CQ head wraps), `plan_prp` (one page -> PRP1 only, two pages -> PRP2 as the page address, more pages -> PRP2 as a PRP list in a caller buffer), Identify Controller/Namespace parsing and fixtures (512/4096-byte LBAs, FLBAS format index, trimmed serial/model/firmware, MDTS, CNTLID, version), and `NvmeDisk<T: NvmeTransport>` which identifies the namespace, creates I/O queues and implements `j_block::BlockDevice` over LBA reads/writes (a 4096-byte LBA read-modify-writes 512-byte blocks). `MockNvme` is the host controller (one namespace over a caller buffer, admin queue recording, status-code refusals). Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-nvme` (9 tests) and `t/2390-j-nvme-driver.t`. Kernel VM runs stay on ks5 VM 104.
- **SATA/AHCI driver model (job 00001447):** `kernel/crates/j-ahci` (no_std, depends only on `j-block`) is the host-testable AHCI/SATA protocol driver over an `AhciTransport` seam: the generic host control and per-port register model (CAP NP/S64A/FBSS/SNCQ/SSS parse, GHC AE/IE, port-base arithmetic, PxCMD ST/FRE/CLO/POD, TFD BSY/DRQ/ERR/DRDY, SSTS DET=3, SIG ATA/ATAPI/SEMB/PM, command-issue slot bits), the 20-byte Register H2D FIS (type 0x27, C bit, features, 48-bit LBA bytes, device, count; READ DMA EXT 0x25, WRITE DMA EXT 0x35, IDENTIFY DEVICE 0xEC, FLUSH CACHE EXT 0xEA helpers) and the Register D2H FIS (type 0x34, interrupt bit, status/error check mapping to the bounded `AhciError`), the 32-byte command header (CFL/W/PRDTL/PRDBC/CTBA) and the command-table/PRDT layout (PRDT at 0x80), PRD entries with 4 MiB boundary splitting and the I flag on the last entry (bounded 16 entries), Identify Device parsing and a fixture (LBA48 words 100-103, LBA28 words 60-61, word 83 bit 10, byte-swapped model string), `MockAhci` over a caller disk buffer and `AhciDisk<T: AhciTransport>` implementing `j_block::BlockDevice` over DMA reads/writes with a FLUSH CACHE EXT per write. Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-ahci` (8 tests) and `t/2391-j-ahci-driver.t`. Kernel VM runs stay on ks5 VM 104.
- **Ethernet real-NIC + DHCP model (job 00001460):** `kernel/crates/j-nic` (no_std, depends on `j-net` and `j-route`) is the host-testable real-NIC driver and DHCP client over a `NicTransport` seam: e1000-style register offsets and enable values (CTRL SLU/ASDE, STATUS LU, RCTL EN/BAM/SECRC, TCTL EN/PSP/CT/COLD, RDBAL..RDT, TDBAL..TDT, RAL/RAH), MAC RAL/RAH packing and parse, 16-byte legacy RX/TX descriptors (DD, EOP, error bits, EOP/IFCS/RS commands) and the bounded `DescRing` (power-of-two depth 8..=256, ring-length validation, full/empty refusals, wrap), a DHCP client (`DhcpClient`, states Init/Selecting/Requesting/Bound/Failed) that builds BOOTP/magic-cookie/option packets (53/1/3/6/50/51/54/55/255), frames DISCOVER and REQUEST as broadcast Ethernet/IPv4/UDP 68->67 through `j-net::build_udp_frame`, parses replies with xid/chaddr checks and handles OFFER/ACK/NAK, `prefix_from_mask` and `apply_lease` adding the `j-route` interface and gateway, and `MockNic` (a caller-visible mock NIC + DHCP server over real frames with link-down, silent and NAK modes). Host tests `cargo test --offline --manifest-path kernel/Cargo.toml -p j-nic` (8 tests) and `t/2393-j-nic-dhcp.t`. Kernel VM runs stay on ks5 VM 104.- **Selftest ladder wiring (job 00001467):** `kernel/crates/j-core` depends on `j-nvme`, `j-ahci` and `j-nic`, and `selftest::run_all` records three new deterministic in-kernel selftests: `nvme_driver` (NvmeCommand encode/decode, QueueRing push/full/pop, `plan_prp` 3-page PRP list, `NvmeDisk::identify` over `MockNvme` and a 512-byte write/read round trip), `ahci_driver` (H2dFis encode/decode, READ DMA EXT LBA round trip, `build_prdt` 4 MiB split, `AhciDisk::identify` over `MockAhci` and a write/read + flush round trip with counters) and `nic_dhcp` (mac RAL/RAH round trip, ring length, `DescRing` push/complete, `DhcpClient::acquire` over `MockNic` to the 10.0.2.15/24 lease, `apply_lease` into the `j-route` RouteTable with gateway and on-link/gateway lookups). Markers `J: selftest nvme_driver ok`, `J: selftest ahci_driver ok`, `J: selftest nic_dhcp ok`; verified locally under QEMU and on the ks5 VM 104 selftest ladder (`perl scripts/j_kernel_vm.pl --selftest` -> `J: selftest done passed=18 failed=0`). Test `t/2394-j-kernel-storage-nic-selftest.t` pins the dependencies, records and markers and runs the QEMU selftest boot.

- **USB HID driver model (job 00001459):** `kernel/crates/j-input/src/usb_host.rs` (no_std, allocation-free) is the host-testable xHCI/OHCI host-controller model: the xHCI capability, operational and runtime register offsets with their bit masks (CAPLENGTH/HCIVERSION, HCSPARAMS1/2, HCCPARAMS1, DBOFF/RTOFF, USBCMD/USBSTS, CRCR, DCBAAP, CONFIG, the 0x400 port register sets and PORTSC CCS/PED/PR/PP/speed/change bits, the interrupter registers), `parse_xhci_capabilities`, `xhci_port_register_set`/`xhci_doorbell`/`xhci_command_ring`; the 16-byte `Trb` (cycle bit, flags, TRB type, parameter/status/control encode/decode, constructors for Normal, Setup Stage, Data Stage, Status Stage, Link, No-Op, Enable Slot, Address Device, Configure Endpoint and the Transfer/Command Completion/Port Status Change events, the completion codes Success..Stopped, slot/endpoint/port id accessors) and the bounded `TrbRing` (power-of-two depth up to 64, producer/consumer cycle states that flip on wrap, full refusal); and the OHCI model (the 0x00..0x54 register offsets, HcControl CBSR/PLE/IE/CLE/BLE/HCFS states, HcCommandStatus HCR/CLF/BLF/OCR, HcInterruptStatus/Enable SO..RHSC/OC/MI, the root-hub port status bits, the 16-byte `OhciEd` (function address, endpoint, direction, speed, skip/format, max packet, tail/head TD, halted/toggle flags), the 16-byte `OhciTd` (next TD, current buffer pointer, buffer end, completion code/error count/toggle/delay/PID/rounding, `complete`/`remaining`), the 256-byte HCCA offsets and frame-number/done-head readers, and the OHCI completion codes). `kernel/crates/j-input/src/usb_hid_driver.rs` is the HID class driver over a `UsbTransport` seam: the 8-byte `SetupPacket` with GET_DESCRIPTOR (device, configuration, HID report), SET_ADDRESS, SET_CONFIGURATION, HID SET_IDLE and SET_PROTOCOL constructors; the 18-byte `DeviceDescriptor`; `parse_configuration` walking the interface 0x03 HID, the HID descriptor 0x21 (`wDescriptorLength`, protocol) and the interrupt-IN endpoint 0x03; `parse_report_descriptor` walking the bounded short items (up to 64 items, long items skipped) into a `HidLayout` (report id/size/count bits, usage page/usage, boot keyboard/mouse classification, at most an 8-byte input report); `HidDevice<T: UsbTransport>` enumeration (device, address, configuration header and full walk, SET_CONFIGURATION, report descriptor, boot protocol, idle) and `poll` decoding keyboard/mouse reports through `usb_hid::{HidKeyboard,HidMouse}` into `InputQueue::inject` under the capability; and the `MockUsb` keyboard/mouse fixture (descriptor sets, scripted reports, recorded requests, stall). Host tests: `cargo test --offline --manifest-path kernel/Cargo.toml -p j-input` (33) and `t/2392-j-usb-hid-driver.t`.

**Bring-up plan and runbook (box first, then laptop; read-only until the owner opens a window):**

The table (the i5-6500T box) is driven and diagnosed through the jp Pico 2 W USB HID keyboard/mouse and serial condition reporter; the exact boot keys (F9/Esc/F10), marker/reboot steps and return-to-Manjaro path are in `docs/jkeyboard-roadmap.md` (Runbook — table boot, diagnosis and J kernel/JawnOS install).

1. **Box — i5-6500T, Skylake HD 530.** Read the ACPI tables off the box (root required, read-only: `cp /sys/firmware/acpi/tables/{FACP,APIC,DSDT} /tmp/` and `iasl -d /tmp/DSDT` to read `_S3`'s SLP_TYP for `SleepTypes::intel_s3`), check the HD 530 PCI ids (0x1912, class 0x030000, BAR0 MMIO >= 16 MiB, aperture >= 64 MiB), record the Ethernet/NVMe/USB-HID PCI ids and the EDID modes. Stage the J image on a separate ESP and a UEFI NVRAM entry for J beside the Linux entry; boot Linux by default until the acceptance numbers are met.
2. **QEMU ladder (headless, ks5 VM 104 via `perl scripts/j_kernel_vm.pl --matrix`):** every mechanism lands and passes there first — the FADT/PM timer/power events, the GPU model (with the Skylake ids supplied as a fixture), the power state machine, and the existing slice selftests.
3. **Box daily-driver acceptance (measured against the same machine's Linux baseline):** boot J from disk to the JawnOS desktop compositor over the framebuffer; **suspend/resume** — close the lid or sleep button -> S3, wake by lid open or power button, the desktop returns; **idle CPU/PSS targets** — idle package C-state/PSS residency and idle watts at or below the Linux baseline (idle CPU % and package power recorded by the same meter both sides), no timer wakeups above the Linux baseline; **audio** (speaker/headset playback through the audio service), **network** (Ethernet DHCP + a peer sync round trip), **compositor** (a window drag at the refresh rate with damage, no tearing) and the **JawnOS UI** (Manager page load and the taskbar clock ticking). Record each number in this section; only then make J the default boot entry.
4. **Laptop — i5-1235U, Iris Xe.** Repeat the ladder with the Iris Xe ids (0x46A6) and the same acceptance numbers, and keep the **Linux dual-boot rollback**: the Linux ESP entry stays in the UEFI boot order (and a boot USB beside it) so the laptop can return to Linux at any boot until the acceptance holds for two weeks.
5. **Rollback.** Any step that fails returns the box/laptop to the Linux entry; nothing in this slice changes GRUB/systemd-boot/ESP defaults, and the bring-up itself is a later owner-approved window (follow-up jobs carry the on-hardware steps).

- ACPI/APIC/timers, NVMe/SATA, USB HID, Ethernet/WiFi and power management (suspend, lid) on the
  box (i5-6500T, Skylake HD 530).
- Intel GPU/KMS bring-up and the user-space GPU stack; then repeat the ladder on the laptop
  (i5-1235U, Iris Xe), keeping the Linux dual-boot rollback.
- The daily-driver acceptance is explicit and measured: idle CPU/PSS targets, suspend/resume,
  audio, network, compositor and the JawnOS UI.

Exit: the box boots J from disk to the JawnOS desktop, suspends and resumes, plays
audio, networks and runs the compositor with measured idle cost at or below the Linux baseline;
the laptop follows with the rollback kept.

**Remainder (on-hardware, later owner-approved window):** the real PCI NVMe MMIO/queue transport, the real PCI AHCI MMIO/command-list transport and the real PCI NIC MMIO/DMA transport in j-core (BAR mapping, queue bring-up, interrupts), the USB HID kernel driver (xHCI/OHCI host controller side; the host-testable boot-protocol report decoder landed in job 00001338), pinning the model's port/MMIO offsets to the box's real FADT/PM1/S3 registers and HD 530 display block (and the laptop's Iris Xe) with read-back, the box and laptop acceptance measurements, and switching the default boot entry once the acceptance numbers hold. (The port-I/O glue, EDID model, mode-set register model, user-space GPU stack model, NVMe driver model, SATA/AHCI driver model and Ethernet real-NIC + DHCP model landed as host/QEMU-tested groundwork in jobs 00001375, 00001415, 00001447 and 00001460.)
**Remainder (on-hardware, later owner-approved window):** the real PCI NVMe MMIO/queue transport and the real PCI AHCI MMIO/command-list transport in j-core (BAR mapping, queue bring-up, interrupts), the USB HID kernel driver's real PCI xHCI/OHCI MMIO and IRQ wiring in j-core (the boot-protocol report decoder, host-controller register/TRB/ED/TD/ring models and HID class driver landed in jobs 00001338 and 00001459), the Ethernet/WiFi virtio/real-NIC paths, pinning the model's port/MMIO offsets to the box's real FADT/PM1/S3 registers and HD 530 display block (and the laptop's Iris Xe) with read-back, the box and laptop acceptance measurements, and switching the default boot entry once the acceptance numbers hold. (The port-I/O glue, EDID model, mode-set register model, user-space GPU stack model, NVMe driver model, SATA/AHCI driver model and USB HID driver model landed as host/QEMU-tested groundwork in jobs 00001375, 00001415, 00001447 and 00001459.)

The in-kernel QEMU selftest ladder wiring for the NVMe, AHCI and NIC models landed in job 00001467 (`kernel/crates/j-core/src/selftest.rs`, `t/2394-j-kernel-storage-nic-selftest.t`).

### Slice 9 — Priority-based CPU load and user-touch classes

**Estimate:** 3w

**Status:** kernel half built 2027-01-01 — `kernel/crates/j-core/src/priority.rs` pins the JPN 0-99 table and weights (identical to `Platform/Process.pm` and section 6), `touch_raise` (Touch 10-19), the `PRIORITY_GRANT` authority rule (`CAP_PRIORITY_GRANT`, `check_priority_request`/`sys_sched_set_priority`: a holder may raise, a process may only lower itself), the touch lease with a 200-tick (2 s) deadline and 100-tick (1 s) linear decay, weighted load per band and the proc-like `write_load_query` text; `sched.rs` adds `set_priority`/`sys_sched_set_priority`, capability-gated `grant_touch_with_caps`, `query_load` and `selftest_policy()` (weighted share, RT ahead, bottom-up shedding order, lease raise/decay on the timer tick, authority rules, load query), run by `selftest::run_all` under QEMU (`t/2345-j-kernel-slice1.t`). Ring-3 syscall 6 dispatch rides with Slice 1's `ring3.rs`.

**Paths:** `kernel/crates/j-core/`, `lib/JawnOS/Platform/Process.pm`, `lib/JawnOS/Domain/Process.pm`

- Kernel scheduler policy: assign every thread a JPN 0–99 (band + grade), weighted fair
  CPU share from the band weight table, RT class (00–09) ahead of weighted work, immediate
  preemption when a higher band wakes, and bottom-up shedding under overload.
- Touch leases granted only to a `PRIORITY_GRANT` capability holder (input/compositor and
  session manager), with kernel-side deadline expiry and a `j_sched_set_priority` syscall.
- Weighted CPU load accounting per band, readable from a proc-like query for Process Monitor
  and the kernel console.
- Userland mapping today: `Platform/Process.pm` and `Domain/Process.pm` map the same JPN to
  nice/cgroup weights, the UI/Manager/compositor report touch events, and Process Monitor
  shows the per-band weighted load; tests pin the band table, weight formula and lease decay.

Exit: a touch lease raises the touched process to band 10–19 and decays back to its base
band on time; under synthetic overload the weighted scheduler sheds Deferred/Idle/Batch then
Agents while the Touch/Visible response meets its latency target; the J priority table and
weights are identical in the kernel and the userland mapping; tests pass.

## House VPN protocol crate (j-vpn)

`kernel/crates/j-vpn` (job 00001316, `docs/home-vpn-engine.md`) is the house VPN framing crate beside the
networking parallel crates above: no_std, no-dependency and allocation-free over caller buffers, with the
fixed 60-byte data header (`JVPN0001` magic, version, cipher algorithm id, key epoch, peer id, 64-bit
counter, payload length, FNV-1a 32 header checksum), the 1-RTT handshake header sized for a ~1.2 KiB hybrid
X25519 + ML-KEM-768 payload, a 64-counter sliding replay window bound to the key epoch, per-peer capability
grants (bounded IPv4 prefixes plus the exit-node grant, longest-prefix lookup) and a bounded `PeerTable`.
**The crate implements no cryptography**: encryption and key agreement sit behind the `CryptoSuite` and
`HandshakeSuite` traits, and the header bytes are the AAD so the algorithm id in the header cannot be
flipped to force a downgrade. The kernel L3 VPN slice (00001317) pins to the parallel crates 4a–4d and
slice 4; key agreement stays in a service.

## House DNS codec (j-dns)

`kernel/crates/j-dns` (job 00001324, `docs/house-dns.md`) is the house DNS wire codec beside the networking
parallel crates: no_std, no-dependency and allocation-free over caller buffers — the 12-byte message header,
the question section, QNAME parsing/building with compression pointers (backward-only, jump-capped, label
<= 63 bytes, wire name <= 255 bytes), and the A/AAAA/PTR/SRV/TXT/OPT records with EDNS0 payload size and the
DO bit, every malformed input answering a bounded `DnsError`. The dedicated house zone (`house.internal`) is
pinned as `HOUSE_ZONE`. The resolver service (job 00001323) runs over it in a user-space service; the kernel
delivers port 53 to it through a capability-gated `j-socket` endpoint once slice 4 lands.
