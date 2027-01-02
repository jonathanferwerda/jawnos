# Roadmap — read this first

**Status:** the single entry point. Deep plans are linked by status below; you do not need to read
them to know what is happening this season.
**Settled:** 2026-11-09 · **Updated:** 2026-12-25 on the tree at v0.1.7405 · **Baseline counts:**
measured 2026-11-09 at v0.1.2491 (35–36 processes, 899 routes, 335 test files).

## The direction

1. **Perl stays the server.** No full rewrite. The measured reasons: regex is a wash, the request
   floor is irrelevant at house volume, the monolith is already split (`Manager.pl` is 24 lines),
   and 335 test files already guard behaviour.
2. **Windows native is the active platform lane** (`docs/platform-roadmap.md`).
3. **Engine path: B checkpoint now, A long-term.** The web UI stays the fallback while the
   compositor-backed engine is built: B is the native engine spine and one native screen on table,
   laptop and phone; A is JawnOS's own `jawn-web` engine that renders arbitrary HTML/CSS/JS
   (`docs/compositor-backed-engine.md`).
4. **This season is installation and idle cost**, because those are felt daily.

## This season — three finishable steps

| # | Step | Done when |
|---|---|---|
| 1 | Define "great" with numbers | the table below has targets and a review date |
| 2 | Battery/process experiment | idle CPU < 3% of one core, PSS < 800 MB, one feature shipped while doing it |
| 3 | Desktop install on a clean VM | **done 2026-12-02** — VM103 boots the installed JawnOS OS image from disk; `desktop/install.sh` installs missing distro packages through `scripts/jawnos_deps.pl --desktop --install` (below) |

**Step 3 evidence (2026-12-02).** VM103 (`jawn-image`) is the OS image written to its own disk:
`lsblk` shows `sda1` vfat `JAWNOS-ESP`, `sda2` ext4 `jawnos-root`, and `sda3` ext4
`jawnos-state-img` mounted at `/home/jawn`; `/etc/os-release` says `PRETTY_NAME="JawnOS"`, the tree
is `/home/jawn/jawnos` (VERSION 0.1.1941) with `./perl/President.pl` workers running from it, and
there is no `~/.local/share/jawnos/desktop`. That proves the **live-image / install-to-disk** path,
where the image carries the packages. On the distro path `desktop/install.sh` now keeps the
"one command; no manual distro packages" promise: when the dependency checker reports a missing
desktop extra it runs `scripts/jawnos_deps.pl --desktop --install` (using sudo) and re-checks
before it prints Done.; `--no-deps` keeps the old report-and-stop path
(`desktop/install.sh:376-412`).

## What great looks like

| Metric | Measured 2026-11-09 | Target |
|---|---|---|
| Idle CPU, whole tree | 4.0–6.3% of one core | < 3% |
| PSS, whole tree | ~1.08 GB (private ~650 MB) | < 800 MB PSS |
| `/manager/health` p50 | 32 ms new connection, ~15 ms keep-alive | < 10 ms |
| Process start | ~0.25 s | < 0.1 s |
| Desktop install | 4–6 prerequisites across distros | one command |
| Phone UI cost | WebView + 223k JS + 24 pollers | one native screen pilot |

Summed RSS overstates fork-shared pages, which PSS counts once and splits between their mappers. The
earlier 10.8% CPU sample was taken while the box was busy.

**Battery experiment — 2026-11-09.** From v0.1.2505 to v0.1.2511 the LAN presence listener
(`lib/JawnOS/Domain/Lan.pm`, with the per-peer fingerprint in `lib/JawnOS/Domain/House.pm`) fell from
1.4–1.8% of one core and 10–16 wakeups a second to 0.4–0.8% and 5.5–6.6. Three changes did it: a
non-blocking drain once a second, a per-peer fingerprint that ignores the changing signature, and
navigation applied at most every five seconds.

## Decisions

| Decision | State |
|---|---|
| Perl server | **kept** — no rewrite this season |
| Full rewrite (Go or Rust) | **deferred**; revisit only on the triggers below |
| Database engine and at-rest encryption | **jawnql built — slices 0–10, 12, 13 done (root 00000698 complete); cutover closed v0.1.8412 (default prefers jawnql when a jawnql backend/socket connects; SQLite kept by design as the rollback engine); phase-2 open items 00000714, 00001112, 00001119, 00001004 (00001113 and the 00001082 VFS design landed v0.1.8414/8415; VFS phase 3 closed 2027-01-01: 00001183/00001170 complete, 00001193 transport VfsClient + synced xattrs, 00001194 FUSE session ring + live laptop measurement, 00001195 Backup/IDE app paths; phase 2 umbrella 00001083 closed 2027-01-01: members 00000714/00000716/00000723/00001082 done, 00001004 Eastman Standard Time the sole deferred backlog member)** (`docs/jawnql.md`) |
| Windows roadmap | **active** (`docs/platform-roadmap.md`) |
| Native UI / engine | **B checkpoint now; A long-term** — Rust engine spine in `engine/crates/jawn-ui`; A is JawnOS's own `jawn-web` engine in `engine/crates/jawn-web`; language-neutral seam, see `docs/compositor-backed-engine.md` |
| OS image (`desktop/mkosi`) | **built**; VM103 runs the installed image (install evidence above); further image work not this season |
| Prolog/Datalog reasoning layer | **first slice built** — a bounded, stratified Datalog evaluator plus the read-only Health derivation and its shared projection; the Health window renders it, the voice, Guide, associate, peer rail and wrist read it behind their own gates, the Handbook Today ghost line carries the unprompted rest hint, the clothesline rail leads with a per-request Rest? pill, and a greeting-only voice turn carries the hint. See `docs/affect-roadmap.md` |

Revisit the rewrite if: third parties install it, Windows parity stays unmaintainable even
bundled, or one worker is a measured bottleneck. Not because the code is Perl.

## Where the roadmaps meet

There is one current plan per area. Where two documents touch the same subject, the **single home**
below owns the decision; the other document links to it instead of restating or revising it. A doc
is part of the change it describes: update the owning doc in the same commit (skill `update-docs`,
`perl scripts/docs_for_change.pl --staged`; the `scripts/docs_gate.pl` gate enforces a doc update
or a one-line reason in `scripts/docs_gate_accepted.json`).

Seed the shared job board from this file with `perl scripts/roadmap_jobs_seed.pl`: one job per
open season step and per active or under-way doc in "Documents, by status". Re-run after changing
this file; an existing task slug is skipped.

| Subject | Single home | Other documents |
|---|---|---|
| Audio engine, patchbay, zones, mixer | `docs/studio-audio-roadmap.md` | Stage §9/§10.4 recalls the plan; the Music app supplies playback |
| Scenes, shows, cues, lighting, AV console | `docs/stage-roadmap.md` | Studio audio supplies the engine; Music supplies playback; Video supplies the picture |
| Whisper, ASR, streaming and partials | `docs/transcription-roadmap.md` | handoff points here for ASR |
| Native Windows, platform seams, installers | `docs/platform-roadmap.md` | handoff keeps only the multi-user identity/tenancy plan and iOS |
| Hub, tailnet, VPS, containers | `docs/infrastructure-roadmap.md` | handoff's tenancy/deployment model links here for the metal |
| Database engine, at-rest encryption, local service and hybrid data placement | `docs/jawnql.md` | `docs/AGENTS-facts.md` owns the data model and sync facts; `docs/infrastructure-roadmap.md` owns the metal |
| Cryptography profile: algorithm registry, versioned envelopes, hybrids, PQC migration | `docs/crypto-profile.md` | `docs/house-key-phase2.md` owns the wrap, `docs/house-key-roles-and-shamir.md` the Shamir split, `docs/app-only-access.md` the app proof keys; `scripts/house_ca.pl` and `perl/webauthn.pl` own CA and passkey behaviour |
| Perl vs Go, per-worker port reference | `docs/migration-roadmap.md` (paused) | this file keeps the active decision: Perl stays |
| Prolog/logic engine | `docs/affect-roadmap.md` | Stage §10.7 still uses the hand-written decision table; it does not call the Datalog evaluator |
| Persona, temperament and the Guide's character | `docs/personality-roadmap.md` | `docs/affect-roadmap.md` supplies feelings and prosody; this doc owns the character and its face |
| House-shared workspaces | `docs/workspaces-house.md` | `docs/remote-desktop-protocol.md` (window picture and input) |
| Desktop session (Sway), native apps and windows | `docs/desktop-wayland.md` | `desktop/wayland/README.md` is the setup guide; `docs/workspace-per-window-apps.md` owns in-page windows |
| Compositor-backed engine (B spine, A web engine) | `docs/compositor-backed-engine.md` | `docs/jawnos-compositor-handoff.md` owns compositor contracts; `docs/webengine-interface.md` owns the capability seam |
| Page refreshes after a code update | `docs/refresh-roadmap.md` | `docs/AGENTS-restart.md` owns when a landing restarts the tree; this file owns how few landings still make a refresh |
| Roadmap slices, prompts and coding threads | `docs/roadmap-slices.md` | the IDE Claims → Progress report, slice fields and the prompt-to-thread path |
| Agent teams, leader/worker coordination and live agent messaging | `docs/agent-teams.md` | `docs/AGENTS-concurrency.md` owns claims, one-way messages and landing; `docs/roadmap-slices.md` owns slice-to-thread start; this doc owns dynamic teams, mailboxes, wake and worker lifecycle |
| Deferred operational items | `docs/AGENTS-roadmap.md` | handoff links here for the house key |
| Battery/power logging and the week history graph | `docs/power-log.md` | the start menu's System page opens the history view; Process Monitor owns the chart |
| Travel AI panel, saved looks, named-place plates, usual paths | `docs/travel-ai-roadmap.md` | `perl/help/topics_people.pl` (travel topic) describes the UI words |
| Design workbench: kernel, packs, analyses, part library, handoff packets | `docs/design-roadmap.md` | Marker supplies the raster drawing and underlay; `docs/bench-roadmap.md` supplies measured values; pack authors read `docs/design-pack-authoring.md` |
| J — the JawnOS kernel, device HAL and the boundary above Linux | `docs/j-kernel.md` | `docs/roadmap-handoff.md` owns the OS image and boot; `docs/jawnql.md` owns the database engine; `docs/compositor-backed-engine.md` owns the UI/web engines |
| Bench instruments: Pico 2 W probe, calibration, Bench page | `docs/bench-roadmap.md` | `docs/design-roadmap.md` consumes readings as `measured` provenance |
| Pico 2 W as HID keyboard/mouse and serial relay for the table | `docs/jkeyboard-roadmap.md` | `docs/j-kernel.md` owns kernel bring-up and slice 8; `docs/AGENTS-firmware.md` owns firmware build/OTA; `docs/bench-roadmap.md` shares the Pico 2 W pattern |

## Documents, by status

| Doc | Status | Read it for |
|---|---|---|
| `docs/platform-roadmap.md` | **active** | Windows native install (current work) |
| `docs/crypto-profile.md` | **planned — design note 2027-01-01; 7 build slices seeded** | the house's algorithm registry, versioned envelopes, hybrid defaults, durability tiers and migration order off P-256/Ed25519 to P-384 and ML-KEM/ML-DSA (USG follow-up PQC statement) |
| `docs/jawnql.md` | **done — 2027-01-01 status update (00001120): root 00000698 complete; slices 0–10, 12, 13 done (5 via 00001103/00001109, 9 via 00001098/00001104, 10 via 00001105/00001111 cutover closed v0.1.8412, 11 via 00001116/00001101); phase-2 open items (00000714, 00001112, 00001119, 00001004; 00001113 and the 00001082 VFS design landed v0.1.8414/8415; VFS phase 3 closed 2027-01-01: 00001183/00001170 complete, 00001193 transport VfsClient + synced xattrs, 00001194 FUSE session ring + live laptop measurement, 00001195 Backup/IDE app paths; phase 2 umbrella 00001083 closed 2027-01-01: members 00000714/00000716/00000723/00001082 done, 00001004 Eastman Standard Time the sole deferred backlog member)** | sealed jawnql engine replacing SQLite, IR-first typed query core with SQL as a compatibility front-end, per-machine `jawnqld` service, offline leaves (about a month back/forward), dynamic hub selection, concurrent MVCC writers, adaptive compression, cold columnar storage, modular per-crate builds, native JDoc document type, SQLite comparison scorecard, Guide/voice retrieval, native jawncode capabilities and lost/stolen device shun |
| `docs/roadmap-slices.md` | **complete — 2026-12-24** | IDE Roadmap detail, slice tree, prompts and coding threads: all six phases landed |
| `docs/agent-teams.md` | **active — Peasantry S1–S11 landed; runtime wake open (2026-12-25)** | dynamic leader/worker teams and the peasantry idle pool around a running agent, non-preemptive realtime messaging (tool-result piggyback plus idle wake, never a mid-turn interrupt), team roster, correlated mailboxes, mixed Zed-MCP + Coding runtime and worker lifecycle; the IDE Teams board adds workers and teams, drags/reassigns, removes idle workers and deletes empty teams over its illustrated village-green drawing; runtime idle wake/tee-fold open under job 00000031 / 00000258 |
| `docs/desktop-wayland.md` | **under way** | the Sway desktop session for the table and laptop: decisions, session shape, native apps and windows, migration order |
| `docs/compositor-backed-engine.md` | **active** | A web-engine destination, B checkpoint, Rust engine spine, per-window surfaces, slices and CPU targets |
| `docs/roadmap-handoff.md` | **active** | the remaining feature plan and the multi-user/tenancy design (long; sections listed there) |
| `docs/memory-index.md` | **built — first slice** | the Guide's machine-local index over Notes and appointment notes, its `find` fallback, and the `all-minilm` vs granite benchmark |
| `docs/guide-contract.md` | **built — first slice** | the twelve-verb Guide contract (six core and six record verbs), its semantic candidate resolver, the rollback setting and the replay harness |
| `docs/affect-roadmap.md` | **active** | the personable machine: feelings, voice prosody, the Prolog/logic question |
| `docs/personality-roadmap.md` | **active** | the House persona: one character across Guide/associate/voice, its name and face, the Health tuning panel |
| `docs/office-roadmap.md` | **complete — 2026-12-25** | Writer, Spreadsheet and Presentation: Phases 0–5 landed — previews and round-trips, the grid with formulas, hidden rows/columns and cell hyperlinks, PDF markup and export, Worker-side parsing, remote read-only machine reads and verified Guide office actions; next five slices (table merges, named ranges, active sheet, column widths, PPTX transitions report, page columns) |
| `docs/transcription-roadmap.md` | **complete — 2026-11-27** | whisper roles, the shelved sherpa path, and the remaining operational work |
| `docs/AGENTS-roadmap.md` | **active** | deferred operational items |
| `docs/power-log.md` | **built — S1–S5 landed 2026-12-25** | 60s power samples with version stamp, tiered retention to 1y, WebUI presence, `/manager/power/history`, Process Monitor History, System card press |
| `docs/travel-ai-roadmap.md` | **planned — 2026-12-28; slice 2 building** | Travel AI panel, saved looks (1y warranty, refreshed on relook), named-place plates from OSM boundaries and auto start/stop, usual paths and one-time spots; board job `00000613`+ |
| `docs/design-roadmap.md` | **active — slices 1–17 built (1a/1b shell + record, sketch, ingest/calibration, geometry, analysis kernel, parts, house, house packet, consultant, board, PCB outputs, network/graph, sewing, pattern packet, vehicle, vehicle acceptance, pack contract)** | The Design app: kernel (document, 2D sketch + constraints, 3D extrude, units/analysis primitives, part library + spec capture, consultant) and the house, PCB + enclosure, network, sewing and workshop-vehicle packs; slice 1 blocks all, then the sketch/3D UI track and the numerics track run in parallel, then the packs; e-bike, speaker cabinet, shelf, house, board and network are acceptance examples only; `docs/design-pack-authoring.md` pins the pack contract |
| `docs/bench-roadmap.md` | **planned — 2026-12-31; 5 slices seeded with paths, dependencies and estimates** | A Pico 2 W bench probe (multimeter, logic analyzer, audio-band scope, signal source), calibration, Bench page, and the Design hook that promotes a reading to a `measured` part field (slice 5 depends on Design slices 5 and 6) |
| `docs/jkeyboard-roadmap.md` | **planned — 2027-01-01; 5 slices seeded with paths, dependencies and estimates** | The `jkeyboard` Pico 2 W as USB HID keyboard + mouse and serial condition relay, driven through the Embedded app and an agent capability, so the table (the i5-6500T box) can be rebooted, driven and diagnosed without ssh for J kernel and JawnOS bring-up |
| `docs/j-kernel.md` | **planned — hypothetical; slices 0–1 mechanisms built under QEMU (slice 1 built: ring-3 user mode, syscalls, two ELF64-loaded user programs, capability IPC and SMP bring-up); not this season** | J — the JawnOS kernel and device HAL: kernel mechanisms vs userspace services, seed filesystem + JawnQL state store, media routing, and a staged QEMU-to-box build ladder |
| `docs/migration-roadmap.md` | **paused** | per-worker port reference; §3 baseline is stale |
| `docs/infrastructure-roadmap.md` | **active but off-path** | hub/VPS/tailnet move |
| `docs/studio-audio-roadmap.md` | **under way** | the native audio engine and the house patchbay |
| `docs/stage-roadmap.md` | **under way** | the Stage AV console: page, `run_scene`, table-backed stores with delete/tombstone, IR/Sound/network/Yamaha/pin drivers, receiver presets, opt-in engine DSP with next-transport arming and the patchbay master rack, alias; PWM/light cues, lighting engine, shows and other vendors open |
| `docs/refresh-roadmap.md` | **done — forward floor 0; Sys cadence wired** | how few shipped updates need a page refresh: the metric, the shell floor, the widget/chunk swap, Stages 0–6, the shell-purity gate and the Sys cadence |
| `docs/platform-p0.md`, `docs/platform-go-no-go.md` | **historical** | the measured P0 record |

## Not this season

No server rewrite · no template or web-UI deletion · no full engine cutover this season (B checkpoint
starts; A's own `jawn-web` engine builds in slices) · no new OS-image work beyond keeping `mkosi` building.
