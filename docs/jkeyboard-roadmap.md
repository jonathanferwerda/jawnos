# jkeyboard — Pico 2 W as HID keyboard, mouse and serial relay for the table

> **Entry point:** `docs/roadmap.md`. **Status:** planned — 2027-01-01; 5 slices seeded with write paths,
> dependency edges and estimates. Team `jkeyboard`.
> **Single home:** the `jkeyboard` Pico 2 W firmware (USB HID keyboard + mouse + serial relay), the Embedded
> app controls and agent surface that drive it, the table condition reporter, and the table boot/diagnosis
> runbook.
> **Read with:** `docs/AGENTS-firmware.md` (firmware build, OTA staging, Pico BLE/USB facts),
> `docs/j-kernel.md` slice 8 (real-hardware bring-up on the i5-6500T box), `docs/roadmap-handoff.md#operating-system-backbones`
> (mkosi live USB / install-to-disk), `docs/install.md`.

## 1. Goal

When the table restarts — into the J kernel, a live installer, a boot menu or a blank screen — ssh is gone.
A Pico 2 W plugged into the table's USB must be the house's hands and ears there:

- **Hands:** a USB HID keyboard and mouse the house can drive through the Embedded app and through an agent
  capability (type text, press keys and chords, move, click, wheel, release all).
- **Ears:** a serial channel (the Pico's USB CDC port on the table) the table can report its condition on
  (boot id, uptime, load, memory, root disk, failed services, last error, boot markers), forwarded by the
  Pico to the house and kept in Embedded.
- **Loop:** the house can restart the table, pick a boot entry in UEFI/GRUB, type and click inside a running
  OS or installer, read the table's condition, and return to Manjaro — without ssh.

The Pico stays a normal JawnOS Pico 2 W: the alarm-clock firmware already speaks WiFi, BLE NUS, the
`/device/ws` output bus, HTTP rails and USB CDC. This roadmap extends that firmware and the Embedded app; it
does not replace the firmware pattern or the manager's board transport.

## 2. What already exists (do not rebuild)

| Need | Existing code |
| --- | --- |
| Pico 2 W firmware pattern, build, OTA staging | `jp/alarmclock/` (sketch parts `alarmclock_01`…`alarmclock_05`), `jp/alarmclock/platformio.ini`, `docs/AGENTS-firmware.md`, skill `firmware-ota`, `scripts/stage_firmware.pl` |
| USB CDC console and config commands | `jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino` `usb_config_loop()` (`JAWNCFG?`, `JAWNPINS?`, `JAWNPING`, `JAWNREBOOT`, `JAWNCFG <json>`) |
| Board control paths (house → board) | `/device/ws` route `lib/JawnOS/Routes/manager_ws.pm` → `lib/JawnOS/Controller/manager_ws.pm:action_801`; `lib/JawnOS/Domain/Devicews.pm` `device_ws_command`, `device_ws_write_frame`, `device_ws_send_local`, `device_ws_peer_relay`; device socket handler `jp/alarmclock/alarmclock_05_device_ws.ino` (`t:"cmd"`, `t:"learn"`, text frames); BLE NUS fallback in `lib/JawnOS/Domain/Ble.pm` and `jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino` (`type` messages) |
| Embedded app page / routes / help topic | routes `lib/JawnOS/Routes/manager_embedded.pm`, actions `lib/JawnOS/Controller/manager_embedded.pm`, templates `templates/embedded/embed*.html.ep`, JS `public/js/manager/embedded.js` + parts `public/js/manager/embedded/01_ota_nowme.js`…`06_prompt_calibration.js`, help topic `embedded` in `perl/help/topics_*.pl`, `t/11-help.t` |
| Embedded board identity and stored settings | `lib/JawnOS/Domain/Embedded.pm` (`embedded_levels_scan`, `levels_snapshot`, `levels_devices`), board config/`operator_door` rows, `lib/JawnOS/Domain/Ble.pm`, `board_config` push in the Pico firmware |
| USB HID on the Pico 2 W | arduino-pico core `framework-arduinopico` 6.1.0 ships `libraries/Keyboard`, `libraries/Mouse`, `libraries/HID_Keyboard`, `libraries/HID_Mouse` for the **Pico SDK USB stack** (the stack this project uses; `Keyboard`/`Mouse` refuse `USE_TINYUSB`). The core's `cores/rp2040/USB.cpp` composes one HID interface from every registered HID report descriptor (report IDs 1, 2, 3) beside the existing CDC `Serial` interface, so `Keyboard.begin()` + `Mouse.begin()` + `Serial.begin()` is a composite CDC + keyboard + mouse device with no USB-stack switch. `Keyboard` registers a keyboard report and a consumer report, `Mouse` a mouse report; `CFG_TUD_HID` in `include/tusb_config.h` is 2. Bench-confirm descriptor enumeration on the Pico 2 W and on the table's UEFI before building on it. |
| Table identity, reach and hardware | `remote_machines` row signatorial `table` (ssh 8022 via `perl scripts/remote_machine.pl ssh table ...`, skill `remote-machine`). Live facts read 2027-01-01: Manjaro Linux 7.3.4, Intel Core i5-6500T (4 cores, 7 GB RAM, Skylake HD Graphics 530), 238 GB NVMe with a 300 MB vfat `/boot` and LUKS btrfs root, 477 GB LUKS sda archive, Ethernet I219-LM, Wi-Fi 7265, EFI boot order Manjaro first with USB boot entries present. This is the J kernel slice 8 "box (i5-6500T, Skylake HD 530)" target. |
| J kernel and JawnOS image | `docs/j-kernel.md`, `kernel/`, `scripts/j_kernel.pl`, `scripts/j_kernel_vm.pl`, `scripts/j_kernel_reload.pl`; `scripts/build_engine.pl --kernel-vpn` builds and stages the `j-boot` EFI image at `perl/kernel/jawn-kernel.efi`; JawnOS image seed `desktop/mkosi/` (live USB + install-to-disk) built by `scripts/mkosi_build.pl`, VM103 boots the installed image (`docs/roadmap-handoff.md#operating-system-backbones`) |
| Serial port helpers | `lib/JawnOS/Platform/Serial.pm`, `scripts/remote_machine.pl` (table ssh), existing Pico USB port discovery in `lib/JawnOS/Domain/Boardpins.pm` / `lib/JawnOS/Domain/Ble.pm` patterns |

### Bench hardware and test path

- **One operation at a time.** The Pico 2 W bench device is **serialized**: only one agent or operation
  may use it at once (flash, serial read, `/device/ws` test). Claim it in the task note, release when the
  window ends, and do not run concurrent tests.
- **Owner's laptop — do not touch.** While the board is plugged into the owner's laptop, do **not** flash it,
  open its serial port, or send it `/device/ws` commands; the owner is using the laptop. Read-only facts read
  2027-01-01: `perl scripts/remote_machine.pl ssh laptop` sees
  `/dev/serial/by-id/usb-Raspberry_Pi_Pico_2W_*-if00` -> `/dev/ttyACM0` (USB `2e8a:f00f`), and the laptop has
  `~/jawnos` with `~/.platformio/penv/bin/pio`.
- **Dev-box handover.** Ask the owner (through the team leader) to move the Pico 2 W from the laptop to the
  dev box. Once it is on the dev box, claim the device and flash from the dev-box checkout:
  `cd jp/alarmclock && ~/.platformio/penv/bin/pio run -j 4 -e pico2w -t upload` (or
  `perl scripts/stage_firmware.pl --build --bump --target alarmclock --from origin/working`), then read the
  CDC lines (`JAWNCFG?`, `JAWNPINS?`, `JAWNHID?`, `JAWNARM 1`, `JAWNHID <json>`, `JAWNARM 0`) with `stty`/
  `cat` or `JawnOS::Platform::Serial`. Verify UEFI/HID enumeration, typing/mouse/scroll and
  release-on-unplug. Report the window's results and release the device.
- **Fixture naming and what the Embedded app drives.** Pair the board as `edt = microcontroller` with the
  `chip_id` printed by `JAWNCFG STATE` / `/device_query`; name the bench board `jkeyboard-test` through
  Embedded Now Me. The Embedded app drives it over `/device/ws` (`t:"hid"` / `t:"host_cmd"`) with the BLE
  NUS fallback (`type:"hid"` / `host_cmd`), so the house never dials the board's USB serial port.

## 3. Architecture

```
agents / Embedded app (Manager, capability-gated, audited)
  -> Manager embedded HID/host routes (arm/disarm, send, release, state, report)
     -> Devicews device_ws_write_frame (WiFi socket)  --BLE NUS fallback-->  Pico 2 W
        -> jp/alarmclock (core 0 owns USB)
           -> USB composite: CDC serial + HID keyboard + HID mouse
              -> table: UEFI/BIOS menus, GRUB, live installer, Manjaro, JawnOS, J kernel

table reporter (scripts/table_report.pl, runs on the table)
  -> writes `JAWNREPORT {json}` lines to the Pico CDC port (/dev/serial/by-id/...)
     -> Pico forwards {"t":"host_report",...} over /device/ws (BLE NUS fallback)
        -> Manager stores latest + recent reports; Embedded shows the table's condition
  <- reads `JAWNCMD {json}` lines the Pico writes to CDC for manager requests (`report_now`, ...)
```

Protocol (small, framed, bounded):

- **Socket/BLE frames (house ↔ Pico):**
  - `{"t":"hid","arm":1|0}` / `{"t":"hid", ...}` action: `{"op":"type","text":"..."}`,
    `{"op":"key","key":"Enter","mods":["ctrl"]}`, `{"op":"key","down":1|0,...}`, `{"op":"release_all"}`,
    `{"op":"move","dx":..,"dy":..}`, `{"op":"click","button":"left"}`, `{"op":"wheel","dy":..}`.
  - `{"t":"host_cmd","id":"...","cmd":"report_now"}` → Pico writes a `JAWNCMD` line to CDC.
  - Up: `{"t":"ack","id":"...","state":...}`, `{"t":"err","id":"...","error":"..."}`,
    `{"t":"hid_state","armed":...,"host_connected":...,"keys_held":...}`,
    `{"t":"host_report","report":{...}}`.
- **CDC lines (Pico ↔ table):** `JAWNREPORT {json}` (table → Pico), `JAWNCMD {json}` (Pico → table);
  existing `JAWNCFG?`, `JAWNPINS?`, `JAWNPING`, `JAWNREBOOT`, `JAWNCFG <json>` stay unchanged.
- **Safety:** HID is armed only when the board config says so (`hid.armed`, default off) and the Embedded
  control is explicitly armed; `release_all()` runs on disarm, socket/BLE disconnect, host disconnect and a
  short idle timeout after a burst; text length, burst rate and mouse motion are capped; every command is
  audited by the Manager; physical unplug is the kill switch. Commands run on core 0 (the core that owns USB);
  core 1 never touches USB/HID.

## 4. Build slices

The sections below are parsed by `scripts/roadmap_slices.pl` into child jobs under its roadmap job.

### Slice 1 — Pico 2 W composite HID and serial relay firmware

**Estimate:** 3d

- **USB composite:** include `<Keyboard.h>` and `<Mouse.h>`; start HID beside the existing CDC serial
  (`Serial.begin(115200)`, then HID when armed) so the Pico enumerates as a keyboard, a mouse and `Pico
  Serial`; keep OTA, BLE NUS, Wi-Fi and the `/device/ws` client intact; add a build flag/descriptor check
  that all three HID reports and CDC compose (bench-check on the Pico 2 W and the table UEFI).
- **HID executor:** new `jp/alarmclock/alarmclock_06_hid_serial_relay.ino` with an arm flag persisted in
  board config, a bounded command queue drained on core 0, ASCII text typing on a US layout, key/code
  press/release and modifiers, mouse move/click/wheel, `release_all`, rate/length/motion caps, idle
  release timeout, and ack/error replies.
- **House path:** extend `jp/alarmclock/alarmclock_05_device_ws.ino` with `t:"hid"` and `t:"host_cmd"` and
  `jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino` with the BLE `type` equivalents; extend the USB
  line parser with `JAWNHID`, `JAWNARM` and `JAWNREPORT`; forward parsed reports to the house over the device
  socket (BLE NUS fallback) as `t:"host_report"`; `/device_query` reports `hid_armed`, `hid_host` and counters.
- **Tests:** add `t/2384-jkeyboard-firmware.t` pinning the HID includes/begin order, core-0-only USB/HID,
  default-off arming, release-all on disconnect/timeout, bounded buffers and the new frame/line names.
  Update `docs/AGENTS-firmware.md`, bump `jp/alarmclock/VERSION` and stage with
  `perl scripts/stage_firmware.pl --build --bump --target alarmclock --from origin/working`.

Exit: a Pico 2 W plugged into the table enumerates as CDC serial + HID keyboard + HID mouse; an
authenticated house `hid` frame types/moves/clicks on the table; a `JAWNREPORT` line written by the table
arrives at the manager as a `host_report` frame; disarming or unplugging releases every key and button.

### Slice 2 — Embedded app keyboard and mouse controls with audit

**Estimate:** 3d

**Status:** built 2027-01-02 (job 00001388) — `GET/POST /manager/embedded/hid` (routes 44801/44802,
`action_44801`/`action_44802`) with `embedded_hid_state`, `embedded_hid_send` and `embedded_hid_note_frame`
in `lib/JawnOS/Domain/Embedded.pm` (mapped in `Loader.pm`): explicit action allowlist, 96-char text /
-127..127 mouse / key/mods/button bounds, rate limit, 20-row bounded synced `embedded.hid_audit` setting per
chip (typed text stored only as its length), and **device-WS-only** sends (firmware refuses HID over the
unauthenticated BLE NUS link; no BLE fallback). Board acks/errors feed state from
`lib/JawnOS/Controller/manager_ws.pm` action_801. Embedded Keyboard pill in `templates/embedded/keyboard.html.ep`
+ `public/js/manager/embedded/07_keyboard.js` (arm/disarm/release/refresh, text, keys, combos, mouse,
wheel, recent log) and the `embedded` help topic (`perl/help/topics_configure.pl`). Tests:
`t/2385-jkeyboard-embedded-ui.t` (82 checks) plus route/JS/help/loader pins. Review nits (job 00001412): the rate limit uses a dedicated `state->{rate}` timestamp list independent of the 20-row audit window, ack errors clip to 40 chars, and `chip_id` must match `[A-Za-z0-9_-]{4,64}`; `t/2385` grows to 87 checks.

- **Routes/actions:** add `GET/POST /manager/embedded/hid` (`lib/JawnOS/Routes/manager_embedded.pm`,
  `lib/JawnOS/Controller/manager_embedded.pm`) for state, arm/disarm, send, release_all; validate the
  action allowlist and bounds in a domain helper (`lib/JawnOS/Domain/Embedded.pm` or a small `Keyboard.pm`
  mapped in `lib/JawnOS/Domain/Loader.pm` with its `t/91` pin); send through `device_ws_write_frame` on the
  authenticated device socket only (no BLE fallback for HID), refusing when the board is not armed or not present.
- **Audit and safety:** record every sent action and arm/disarm in the house (bounded rows/log) with chip,
  time, action summary and result; apply rate limits; never log typed secrets beyond a redacted summary.
- **Embedded UI:** add an `Embedded` panel section (`templates/embedded/...`, `public/js/manager/embedded/07_keyboard.js`,
  wiring in `public/js/manager/embedded.js`): board picker, arm toggle, text box + Send, key and chord
  buttons, a mouse pad with click/wheel, live armed/host/keys-held state, last ack/error and recent command
  log; help topic `embedded` updated in the on-screen words (`perl/help/topics_apps.pl` or the owning
  `topics_*.pl`).
- **Tests:** `t/2385-jkeyboard-embedded-ui.t` (route contract `t/58`, template/JS part parse `t/63`, help
  `t/11`, validation refusals, audit row round trip, BLE fallback selection).

Exit: a person opens Embedded, arms the Pico on the table, types text and moves/clicks the mouse on the
table, sees arms/host/ack state and the recent command log; disarming releases all input and is audited.

### Slice 3 — Agent control surface (CLI and jawncode capability)

**Estimate:** 2d

**Status:** built 2027-01-02 (job 00001389) — `scripts/jkeyboard.pl` (boards, state/report, arm, off/disarm, release/release_all, type, key/combo, move, click, wheel; app-ticket loopback session, JSON output, bounds and exit codes) and the jawncode app action `embedded_hid` (fallback row in `perl/gb/11_voice_actions_system.pl`, form in `perl/gb/app_actions.jawncode`, generated module + fixture; app-action count 213 -> 214, t/631/t/642 updated; `--guard` current). The CLI is the Coding agent's shell path through the audited `/manager/embedded/hid`; the app action gives the Guide/assistant the same route. Coding-tool and guide-tool counts are unchanged (no new coding executor was added). The CLI prints through the UTF-8 output layer (`binmode STDOUT/STDERR, ':encoding(UTF-8)')` so decoded device names and report text never warn or double-encode (`t/2289`). Tests: `t/2386-jkeyboard-agent.t` + registry pins.

- **CLI:** add `scripts/jkeyboard.pl` with subcommands `boards`, `state`, `arm`, `off`, `type <text>`,
  `key <name> [--mods ctrl,alt,...]`, `combo`, `move <dx> <dy>`, `click [left|right|middle]`,
  `wheel <dy>`, `release`, `report`; resolve the board by chip/signatorial, call the Manager embedded
  route with house auth, print JSON, refuse when unarmed, quote/limit text and never echo secrets.
- **Capability:** register the action/tool so the Guide and Coding agents can drive the table without a
  shell; edit `perl/gb/app_actions.jawncode`, `perl/gb/guide_tools.jawncode`, `perl/gb/coding_tools.jawncode`
  and `%CAPABILITY_POLICY` in `perl/help.pl`, regenerate the jawncode registries with
  `perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json --module-out
  --tools-module-out --coding-module-out --policy-out --policy-module-out`, prove `--guard`, and update
  `t/628`, `t/631`, `t/639`, `t/1259`; document the capability in `docs/jawncode.md` and the help topic.
- **Tests:** `t/2386-jkeyboard-agent.t` (CLI argument validation, safe quoting, route-call fixture, registry
  parity, capability policy entry).

Exit: an agent types a command, presses Enter, moves/clicks the mouse, reboots the table and reads its
condition through one audited path; CLI, guide/coding registry and tests stay in step.

### Slice 4 — Table condition reporter over the Pico serial channel

**Estimate:** 3d

**Status:** built 2027-01-02 (job 00001390) — `scripts/table_report.pl` sends bounded named `JAWNREPORT` fields (boot id, uptime, load, memory, root disk, OS, kernel, failed units, marker; no credentials/raw logs) to the Pico by-id port and treats `JAWNCMD` as data (`report_now`/`collect` only), with `--dry-run`/`--status`/`--once`/`--marker`; `scripts/table_report_install.pl` copies the reporter to `~/.local/bin` and installs/enables a systemd user unit over `remote_machine.pl ssh --machine` (status/uninstall included). Manager: `embedded_host_report_clean/note/state/request` in `lib/JawnOS/Domain/Embedded.pm` (Loader-mapped), bounded 20-row synced `embedded.host_report` setting per chip, device-socket `host_report` frames ingested in `manager_ws.pm`, `GET/POST /manager/embedded/host_report` (44803/44804), and a Table condition card in `templates/embedded/keyboard.html.ep` + `public/js/manager/embedded/08_host.js` with Refresh/Report now; `embedded` help topic updated. Also carries the `scripts/jkeyboard.pl` UTF-8 output layer (t/2289; blocker v0.2.102 deduped on rebase). Tests: `t/2387-jkeyboard-host-report.t` (74 checks).

- **Reporter on the table:** add `scripts/table_report.pl` (and a small install/status helper, e.g.
  `scripts/table_report_install.pl`) that finds the Pico CDC by USB VID/PID or `/dev/serial/by-id/`, sends
  `JAWNREPORT {json}` heartbeats and events (`boot`, `heartbeat`, `service`, `disk`, `error`) with boot id,
  uptime, load, memory, root free space, kernel/os release, failed systemd units and a short bounded note;
  reads `JAWNCMD {json}` (`report_now`, `collect`) and answers; never sends passwords, keys or raw logs;
  bounded payloads and retry when the port disappears.
- **Install on the table:** install/start the reporter as a user or system service over
  `perl scripts/remote_machine.pl ssh table ...`, with a `status`/`uninstall` path; document the command in
  the runbook. The reporter must survive replugging the Pico and report the boot marker written before a
  requested reboot.
- **Manager ingest and panel:** parse incoming `host_report` frames from the board path, store the latest
  snapshot and a bounded recent history (e.g. `appointments` rows `app='embedded'` or the board's stored
  record; keep `--schema` documented), expose it in the Embedded HID/host section (condition card, age,
  boot id, failed units, recent events) and a `GET /manager/embedded/host_report` route; a request button
  sends `host_cmd` `report_now` through the Pico.
- **Tests:** `t/2387-jkeyboard-host-report.t` (line framing/parse/escape fixtures, payload bounds and secret
  refusal, ingest storage round trip, route/panel/help pins).

Exit: the table runs the reporter; its condition (boot id, uptime, load, memory, root disk, failed
services) appears in Embedded within one heartbeat and a Manager `report_now` request is answered over the
same Pico serial channel.

### Slice 5 — Table boot, diagnosis and J kernel/JawnOS install drill

**Estimate:** 4d

**Status:** built 2027-01-02 (job 00001391) — `scripts/table_boot.pl` leaves a boot marker through the table reporter, sends the reboot chord (HID Ctrl+Alt+Delete) and the UEFI/GRUB boot-menu key sequence through `scripts/jkeyboard.pl` with dry-run, bounds and validation; the table runbook, bench checklist and `docs/j-kernel.md` slice-8 pointer are in this change. LUKS passphrases are never accepted, stored or sent by the scripts. Tests: `t/2388-jkeyboard-runbook.t`.

- **Boot control:** add `scripts/table_boot.pl` able to request the reporter write a boot marker, reboot
  the table, wait for UEFI/GRUB, and send the HID key sequence for the boot menu/USB entry (`Esc`/`F9`/
  arrow/`Enter`, configurable) using the Slice 3 surface; report whether the Pico saw a host disconnect and
  how long the boot took; never store or send LUKS passphrases in commands or logs (the owner types any
  passphrase through the Embedded control).
- **Runbook:** write the table bring-up runbook in this document (and link it from `docs/j-kernel.md` slice
  8): arm the Pico, reboot to the UEFI boot menu, choose the USB live image or the J EFI image, watch the
  boot/serial condition, type commands in the installer/OS, return to Manjaro. Record the exact boot keys
  the table firmware uses, the EFI entry names, and the recovery path when the screen is blank.
- **Bench checklist:** extend `docs/firmware-bench-checklist.md` with the Pico 2 W HID/UEFI checks: composite
  enumeration on Manjaro, Windows and Linux; keyboard and mouse in the table UEFI/GRUB; hotplug and unplug
  releases keys; OTA leaves the composite device working; serial reporter reconnects after replug.
- **Known gap to record:** the host reporter only runs once an OS with the script is running; pre-OS and J
  kernel console capture over a UART bridge from a Pico GPIO pair to the table's serial header (or J kernel
  USB CDC support) is a follow-up job if boot logs must reach the house before any OS runs. Do not block
  HID/mouse on it.
- **Tests:** `t/2388-jkeyboard-runbook.t` (static contract for boot script actions, runbook commands, bench
  checklist entries, j-kernel pointer; no passphrase literals).

Exit: from the house with no ssh, a person/agent reboots the table, selects the boot entry with the Pico
HID keyboard, boots the J kernel or JawnOS live image, observes the table condition, and returns to
Manjaro; the loop and exact keys are recorded in the runbook and the bench checklist.

### Runbook — table boot, diagnosis and J kernel/JawnOS install

The table is the i5-6500T HP box. Its UEFI boot order read 2027-01-02 (`efibootmgr`): `Boot000E Manjaro` first, `Boot000A` NVMe second, with the USB entries `Boot000C`/`Boot000D USB:` present. Firmware keys: `Esc` Startup Menu, `F9` Boot Menu (the USB device menu), `F10` BIOS Setup; use the same `F9` menu to return to Manjaro. The Pico 2 W sits on the table's USB port and stays unarmed until a window starts.

1. **Coordinate and claim the window.** Check the claim board/jawn-web for a table test; one agent or operation at a time on the Pico; write the window in the task note. Never type a LUKS passphrase through a script or write one into a note — the owner types it in the Embedded panel or at the console.
2. **Arm the Pico.** `perl scripts/jkeyboard.pl boards` finds the board; `perl scripts/jkeyboard.pl --chip <chip> arm` arms it (USB becomes `2e8a:f00c` with `Raspberry Pi Pico 2W Keyboard` and `Mouse`). The Pico needs its house WiFi/Now Me pair so its `/device/ws` socket is up; the Embedded Keyboard pill shows armed/host state.
3. **Reporter on the table.** `perl scripts/table_report_install.pl --machine table`; `--status` checks the systemd user service; the Embedded Keyboard pill Table condition card reads the latest report. The reporter sends bounded `JAWNREPORT` fields and answers only `JAWNCMD report_now`/`collect`.
4. **Marker and reboot.** Dry-run first, then run `perl scripts/table_boot.pl --chip <chip> --marker "jkernel-install" --reboot --boot-menu-keys f9 --wait-after-reboot 8`. The marker goes through `~/.local/bin/jawnos-table-report.pl --marker`; `--reboot` sends the HID Ctrl+Alt+Delete chord (systemd `ctrl-alt-del.target`). If the desktop swallows that chord, run `sudo -n systemctl reboot` on the table while Manjaro is still up (ssh is available then).
5. **Select the boot target.** After the reboot, `F9` opens the HP boot menu; `Down`/`Up` selects a USB entry (`Boot000C`/`Boot000D USB`) or Manjaro/NVMe. Boot the live JawnOS USB (`desktop/mkosi` install-to-disk image) or the J EFI image (`perl/kernel/jawn-kernel.efi`, staged by `scripts/build_engine.pl --kernel-vpn`); in a GRUB/EFI shell menu use the same HID keyboard (`exit`, arrows, `Enter`). Watch the Table condition card for the new boot id and marker.
6. **Diagnose and install.** In the live OS/installer or the J kernel console, use the Keyboard pill or `scripts/jkeyboard.pl` to type commands and `Enter`; read the table condition (boot id, uptime, load, memory, root disk, OS, kernel, failed services) and the marker. Confirm the EFI/kernel files and JawnOS image against `docs/j-kernel.md` slice 8 and `docs/roadmap-handoff.md#operating-system-backbones`.
7. **Return to Manjaro and release.** Reboot, `F9`, choose Manjaro; wait for a heartbeat with a new boot id and the marker cleared; `perl scripts/jkeyboard.pl --chip <chip> off` disarms (release_all) and the HID input devices disappear. Report the window and release the device claim.
8. **Known gap.** The table reporter only runs once an OS is running; pre-OS and J kernel console capture over a UART bridge (Pico UART pins to the table serial header) or J kernel USB CDC support is a follow-up job, not a blocker for HID boot control.

## 5. Dependencies and write windows

Dependencies live on the board (`scripts/agent_jobs.pl gate` on the slice ids) and are repeated here.

| Track | Slices | Write window |
| --- | --- | --- |
| Firmware (blocks all) | 1 | `jp/alarmclock/*.ino`, `jp/alarmclock/platformio.ini`, `jp/alarmclock/VERSION`, `t/2384-jkeyboard-firmware.t`, `docs/AGENTS-firmware.md` |
| Embedded control + audit | 2 | `lib/JawnOS/Routes/manager_embedded.pm`, `lib/JawnOS/Controller/manager_embedded.pm`, `lib/JawnOS/Domain/Embedded.pm`, `lib/JawnOS/Domain/Loader.pm`, `templates/embedded/`, `public/js/manager/embedded.js`, `public/js/manager/embedded/07_keyboard.js`, `perl/help/topics_apps.pl`, `t/2385-jkeyboard-embedded-ui.t` |
| Agent surface | 3 | `scripts/jkeyboard.pl`, `perl/gb/app_actions.jawncode`, `perl/gb/guide_tools.jawncode`, `perl/gb/coding_tools.jawncode`, `perl/help.pl`, `scripts/jawncode_emit_registry.pl` outputs, `t/2386-jkeyboard-agent.t` |
| Reporter + ingest (after 2) | 4 | `scripts/table_report.pl`, `scripts/table_report_install.pl`, `lib/JawnOS/Domain/Embedded.pm`, `lib/JawnOS/Controller/manager_embedded.pm`, `templates/embedded/`, `public/js/manager/embedded/08_host.js`, `t/2387-jkeyboard-host-report.t` |
| Runbook + real table drill (after 3 + 4) | 5 | `scripts/table_boot.pl`, `docs/jkeyboard-roadmap.md`, `docs/j-kernel.md`, `docs/firmware-bench-checklist.md`, `t/2388-jkeyboard-runbook.t` |

- **Edges:** slice 2 → 1; slice 3 → 2; slice 4 → 1 + 2; slice 5 → 3 + 4.
- **Table is shared by a human** while diagnosing: keep claims narrow and message before bench tests; do
  not reboot the table while another agent reports a live install/test unless the owner asked.

## 6. Risks and open questions

- **UEFI/BIOS HID:** the arduino-pico `Keyboard`/`Mouse` descriptors use report IDs and include a consumer
  report; most UEFI firmware understands them, but the table's HP firmware must be bench-proven in slice 1
  (arrow/Enter/Esc in the boot menu). If it is not recognised, add a fallback boot-keyboard descriptor or a
  single composite report descriptor.
- **Composite USB with CDC + BLE/WiFi:** the Pico SDK USB stack plus BTstack and WiFi already share the
  board; HID runs on core 0 only, and OTA must keep the device enumerating. Validate on a real Pico 2 W, not
  only a build.
- **Safety:** a synthetic keyboard can do real damage on a logged-in machine. Arm-only default off,
  release-all everywhere, caps, audit rows and a capability gate are part of slices 1–3; physical unplug is
  the last resort.
- **Serial noise:** the Pico CDC also carries boot/debug lines; the reporter uses prefixed JSON lines and the
  parser ignores everything else. If noise or contention makes this brittle, a second CDC interface is a
  later option.
- **Pre-OS/early kernel diagnosis:** the table reporter requires a running OS; UEFI and J kernel console
  capture before userspace needs a UART bridge (Pico UART pins to the table serial header) or J USB CDC
  support. Keep it as a follow-up job, not a blocker for keyboard/mouse control.
- **LUKS/login:** the table root is LUKS-encrypted. HID can type a passphrase, but passphrases must never be
  stored in commands, logs or job notes; the owner supplies them interactively through the Embedded control.

## 7. Verification

- Each slice ships its `t/` test with `# tests-for:` naming the source and updates its help/doc in the same
  commit; firmware changes go through the firmware-ota skill and `perl scripts/stage_firmware.pl` before
  commit.
- `perl scripts/docs_for_change.pl --staged` and `perl scripts/docs_gate.pl --staged` run before landing;
  update this doc and `docs/roadmap.md` with the slice.
- Landing through the queue only: `perl scripts/land_enqueue.pl --trunk working --wait`.
