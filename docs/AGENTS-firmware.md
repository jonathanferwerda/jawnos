# Firmware / OTA (stage every build)

Moved out of `AGENTS.md` (a per-task reference, not an every-request map).

## Firmware / OTA (stage every build)

The manager serves device firmware from **hardwired paths**, not from a device's `.pio/build/`. An
unstaged build means an OTA sends the previous firmware.

- **alarmclock (Pico 2 W)** — OTA reads
  `jp/alarmclock/build/rp2040.rp2040.rpipico2w/alarmclock.ino.bin`. After `pio run` in
  `jp/alarmclock`, run `perl scripts/stage_firmware.pl` (or `--build` to build first). It copies
  `.pio/build/pico2w/firmware.bin` onto that path; add an entry to its `@targets` when another
  device gains a hardwired OTA path.
- **Versions are per board.** Each firmware project carries its own `VERSION` — `jt/VERSION` (deck),
  `jw/VERSION` (watch), `jp/alarmclock/VERSION` (Pico). `scripts/fw_version.py` stamps the nearest one
  into the build, and `scripts/stage_firmware.pl` writes it into the sidecar the manager reads, so a
  board is only "behind" relative to its own number: the house moving on does not make every device
  look stale. **A board's patch moves when its firmware changes and nothing else moves it**; the
  lander does this for you (`scripts/fw_bump.pl --sync`, run from `agent_land.pl`): a landing that
  touched a board's firmware sources bumps that board's patch, unless the branch already bumped it by
  hand. **Bump before the build, not after the landing:** for a firmware change run `perl scripts/stage_firmware.pl --build --bump --target watch --from origin/working` (add `--target` for one board, or omit it to build and stage all). Run it before you commit so the bump rides with the change; `--bump` moves the patch before the build, and the lander's `--sync` sees the branch's bump and keeps it - so one build/stage serves both the branch and the landed tree. `perl scripts/fw_bump.pl deck|watch|alarmclock` bumps one by hand and
  `--list` shows all three.
- **The major.minor follows the house.** The house counter is `scripts/version_bump.pl` (`--minor`,
  `--major`, patch by default; the lander runs it without arguments). A board on an older major.minor
  is moved to `<house major>.<house minor>.0` — at the next landing, or immediately with
  `perl scripts/fw_bump.pl --sync` — so 0.1.x → 0.2.x takes every board to 0.2.0 while the house's own
  patch keeps running. The lander discards `VERSION` hunks from a branch and bumps the trunk's own
  counter, so a deliberate cut is recorded in `scripts/version_bump.pl` itself (the one-shot 0.2 cut:
  the first landing of the 0.1.<8000+> counter lands 0.2.1 and later landings patch-bump 0.2.x);
  running `version_bump.pl --minor` and `fw_bump.pl --sync` by hand sets the local tree up, and the
  landing then carries the cut.
- **Staging warns** when an image's bytes changed but its version did not: the device would otherwise
  report the new image under the old number and read as up to date for ever.
- **OTA needs a LittleFS partition.** `jp/alarmclock/platformio.ini` sets
  `board_build.filesystem_size = 2M` (2 MB sketch + 2 MB filesystem). The default 0 MB filesystem
  leaves the uploaded image nowhere to live and the new firmware boots without `config.txt`, so
  the device drops to its AP. Keep the split when changing the build.
- **ESP32 boards** — the panel hands over the picked `.bin` (`ota_uploader_wifi`), so pick the build
  from that device's `.pio/build/<env>/`; `usb_upload` builds on the machine over USB.
- **LoRaWAN (T-Deck SX1262)** — Chat's **LoRa** section owns the network mode. Credentials are
  `mail/lorawan_*` settings (band, sub-band, Join/Dev EUI, App key, port, confirmed); the manager
  pushes them to the deck's `/lorawan_config` and drives `/lorawan_join`, `/lorawan_send` and
  `/lorawan_status`. A LoRaWAN network server forwards uplinks to `/watch/lorawan?token=…` (the URL
  is shown in the panel), and downlinks reach `/watch/chat_received?transport=lorawan`. While
  LoRaWAN is on, the old raw-LoRa point-to-point broadcast/receive stand down. Build and stage the
  firmware with the same `stage_firmware.pl` path before an OTA.
- **Raw LoRa mesh and GPS (T-Deck)** — the raw mesh settings `lora_frequency`,
  `lora_spreading_factor`, `lora_bandwidth` and `lora_tx_power`, and the GPS settings `gps_enabled`,
  `gps_constellation` and `gps_rate`, are `__specs` values pushed by Now Me and saved in the deck's
  `config.json`. The raw path runs a CAD listen-before-talk check before transmit, reports RSSI/SNR
  for received packets in the deck's Radio tab, and re-arms receive after a send. A chat over the
  240-byte single-frame cap is split into numbered fragments and rebuilt on the far side
  (`jt/jt_19_lora_long.ino`, `jw/jw_18_lora_long.ino`): the receiver acks a bitmap, the sender
  re-sends only the gaps for a bounded number of passes, and the completed message takes the
  ordinary chat path so the house files one row. The radio is
  band-specific (LilyGo 433/868/915 SKUs): the Chat → LoRa band dropdown is not a hardware
  selector, so the band must match the board.

## Watch IR blaster

The T-Watch S3 can drive the house's IR appliances. Its emitter is **GPIO 2** (`jw/jw_16_ir.ino`;
LilyGoLib's `IR_SEND` comes from the 2020 V3 header as 13, so the sketch names its own pin). A phone or
laptop writes one JSON message to the watch's existing BLE RX characteristic and reads the reply on the
TX characteristic (`ble_send`, the same `ir_result` path every other watch message uses).

```json
{"type":"ir","protocol":"NEC","address":0,"command":0,"bits":32,"repeats":1}
{"type":"ir","raw":"9000,4500,560,560,1690,560,...","khz":38}
```

- **NEC** builds the frame from `address`, `command`, `bits` (1-32, default 32) and `repeats` (1-10).
  An 8-bit address and command carry their complements; wider values pack `address | (command << 16)`.
  Each extra repeat sends the NEC repeat frame (9 ms / 2.25 ms / 560 us).
- **raw** is the alarm clock's learned form: comma-separated microsecond legs, mark first, alternating.
  `khz` is the carrier (default 38; 0 disables it). The frame is bounded (1024 legs, 1.5 s), so a bad
  code is refused instead of holding the radio.
- The reply is `{"type":"ir_result","ok":1,"edt":"watch","protocol":"NEC","symbols":34,"khz":38}`,
  or `ok:0` with a named `error` (`bad_raw`, `bad_protocol`, `too_long`, `tx_failed`, `no_mem`).
- Sending runs on the ESP32 RMT peripheral on GPIO 2; nothing busy-waits the carrier. The staged image
  is built with `perl scripts/stage_firmware.pl --build --bump --target watch --from origin/working`.
- A watch on USB has a console diagnostic: `irtest` sends one known NEC frame, `irtest burst` / `irtest on`
  a 200 ms 38 kHz burst, and `irtest off` the same burst with the carrier disabled. The transmitter logs
  `[ir] carrier <status> <Hz> duty` and `[ir] transmit <status> symbols=N`, so a silent LED is told
  apart from an unmodulated one.

### HTTP relay (the manager's `remote_send_http` path)

The watch's `WebServer` (`jw/jw_01_globals.ino`, port **3000**) registers `GET /relay` in
`jw/jw_03_setup.ino`. `lib/JawnOS/Domain/Remotes.pm` uses it when its websocket frame does not land, so
the manager can blast a learned remote over WiFi. The route hands `code` to `jw_ir_send_raw()`
(`jw/jw_16_ir.ino`) — the same function the BLE `"ir"` raw message uses — so both roads parse, bound
and transmit identically. WiFi must be up (the watch naps with its web server down); BLE remains the
fallback, its message shape is unchanged, and the manager tries its own bridge before any named
`relay_host` peer.

```
GET /relay?component=ir&pin=2&code=<comma-separated us>&authorization=<token>&timestamp=<unix>&uuid=<id>&when=now
```

- `component` is `ir` (or `irtx`); `pin`, when present, must be `2`; `when`, when present, must be
  `now` (the route has no deferred job runner). `code` is the learned raw sequence, exactly the `raw`
  string in the BLE shape. Query order does not matter.
- Success is `200` with `{"ok":1,"state":"sent","pin":2}`. A refusal is a non-2xx status with
  `{"ok":0,"error":"<name>"}`: `unauthorized`, `bad_component`, `bad_pin`, `bad_when`, `bad_code`,
  `bad_raw`, `no_mem` or `tx_failed`. The non-2xx matters because `remote_send_http()` treats any 2xx
  JSON object as a send.
- `authorization` is checked only when the watch already holds a token (the `/now_me` rule).

The store's websocket frame (`component:"ir"`) is not the BLE shape above; `remote_send_http()` is the
road that reaches the watch, with the BLE `"ir"` message as its fallback.

### Chirp console link (deck)

The house packs a chirp frame and picks a tone per symbol in
`lib/JawnOS/Domain/ChirpTransport.pm`. The deck renders the tones itself:
`JAWNSYMS [tone_ms gap_ms] <hex>`, one digit (0-3) per symbol on the 18.5-20 kHz
table, written to the same 48 kHz voice I2S as `JAWNTONE`. A frame crosses the
console as about ninety characters instead of the 161 KB of PCM that
`JAWNLOAD`/`JAWNPLAY` would carry, and each endpoint keeps its own clock. The
last symbols are still queued in the I2S DMA when the loop ends, so the renderer
waits 40 ms before closing the channel; without that wait the tag byte is cut
off.

The console accumulates a host line to 1024 characters. The old 96-character
cap cut every `JAWNLOAD` base64 chunk (512 characters) to 72 bytes and dropped
the tail of a symbol line. Base64 being uploaded is not mirrored to the GPS:
`SerialGPS.write()` blocks on a full UART, and a long upload would stall the
loop mid-chunk.

The beacon and listener share a sixteen-slot phase period: the phone, laptop,
deck and watch each speak once every 32 s in a phase taken from their origin,
and a neighbour or place lease lasts 70 s so one lost burst is harmless. A
listener opens the microphone only on the phases it has heard plus a sixteen-slot
discovery pass every four minutes, which keeps the audio device quiet between
slots.

### Chirp console link (watch)

The T-Watch S3 carries the same symbol renderer (`jw/jw_20_chirp.ino`) and is
send-only: it cannot hear the ultrasonic band. Its lowercased USB console parser
(`jw/jw_13_serial_lowpower.ino`) accepts `syms [tone_ms gap_ms] <hex>`. The
manager's `chirp_watch_devices()` / `chirp_watch_send()` match the watch USB
serial label to its Bluetooth MAC, send presence frames in the watch's own
slot (`watch:<chip_id>` in `chirp_sent.json`), and the P2P map draws the watch as
its own node beside the T-Deck.

### ESP-NOW mesh (deck and watch)

`jt/jt_20_espnow.ino` and `jw/jw_21_espnow.ino` share a broadcast JWNP v1
packed ping/pong frame (magic `0x4A574E50`, version, kind, purpose, ASCII chip
id, origin, seq, uptime; 36 bytes, little-endian). ESP-NOW starts on demand only
while WiFi is already on (never forcing a WiFi mode, and retrying after sleep or
failure), adds the broadcast peer `FF:FF:FF:FF:FF:FF`, sends a ping every 5 s,
and answers a ping with a pong. The receive callback only snapshots into a
volatile buffer; loop logs `[espnow] rx ...` with the sender MAC and RSSI.
Console diagnostics are `JAWNESPNOW [ping|on|off]` on the deck and
`espnow [status|ping|on|off]` on the watch. The loop records each heard peer
(chip, purpose, RSSI, age) in a fixed eight-slot table, and `/device_query`
reports `espnow` (on/off), `espnow_ready` and `espnow_peers`; the manager's
levels scan stores that on the board's entry, the P2P map draws the direct
links, and a co-located reporter's ESP-NOW peer counts as being in the same
place (see `same_place_evidence` in `lib/JawnOS/Domain/Lan.pm`).

### Pico BLE ping

The Pico 2 W's primary advertising packet carries its JawnOS manufacturer
identity (company `0xFFFF`, `JW`, version, flags, purpose 3, chip id), so a
passive or active BLE scan sees the chip and RSSI; the scan response carries
the NUS service UUID and the `JawnPico` name. The NUS handler answers
`{"type":"ping"}` with `{"type":"pong","chip_id":...,"edt":"microcontroller","uptime":...}`.
A USB `JAWNPING` / `JAWNPING?` command refreshes advertising and prints one
`JAWNPING ...` status line. The manager's BLE listing keeps the RSSI and adds
an estimated distance in metres.

### Connected-link BLE RSSI

A connected peripheral stops advertising, so the scan path cannot refresh its
RSSI. The T-Watch (`jw/jw_02_ble.ino`), T-Deck (`jt/jt_01_globals_ble_house.ino`)
and Pico (`jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino`) query their
live link's RSSI every 15 s and send a small
`{"type":"ble_rssi","chip_id":...,"rssi":...,"version":...}` message over
the NUS bridge. The Pico uses BTstack's HCI Read RSSI command, queued to the
BTstack async-context worker (never `BluetoothLock` on the main loop, which
stalls the HTTP server); the ESP32 boards use NimBLE's `ble_gap_conn_rssi()`.
The manager's `ble_message_processor` stores
the reading with `ble_rssi_record`, which refreshes the anchor's `rssi_seen` so
the P2P map can range a connected board.

### Pico keyboard/mouse and serial relay (jkeyboard)

The Pico 2 W sketch (`jp/alarmclock`) is also a composite USB device: its CDC
`Serial` port plus a HID keyboard and HID mouse. The arduino-pico 6.1.0 core
ships `Keyboard`/`Mouse` for the Pico SDK USB stack (the stack this project
uses), and `cores/rp2040/USB.cpp` composes every registered HID report
(keyboard, consumer, mouse) into one HID interface beside CDC. The new part is
`jp/alarmclock/alarmclock_06_hid_serial_relay.ino`; `docs/jkeyboard-roadmap.md`
owns the roadmap.

- **Default off, armed only.** Board config `hid.armed` defaults to `0`
  (`config_ensure`). `hid_set_armed()` starts `Keyboard.begin(KeyboardLayout_en_US)`
  and `Mouse.begin()`, or releases all and calls `Keyboard.end()`/`Mouse.end()`.
  Arming persists the flag; the USB provision keep list and `config_init()`
  preserve it. USB/HID runs **only on core 0** (`hid_command_poll`,
  `hid_core_poll` in `jawn_loop`); core 1 and the BLE path enqueue JSON commands
  into a locked bounded queue (`hid_command_submit`).
- **Trust boundary (security).** HID commands (`arm`/`disarm`/`type`/`key`/
  `move`/`click`/`release_all`/`state`) and `host_cmd` are honoured only from the
  **house-authenticated `/device/ws` socket** and the **local USB CDC console** of
  the machine the Pico is plugged into. BLE NUS is `ATT_SECURITY_NONE` and the
  handler explicitly refuses `type:"hid"` and `type:"host_cmd"` with
  `untrusted_ble`; never add HID acceptance there without bonding/encryption and
  a token check. `arm`/`disarm` from the trusted paths persist the config flag.
  The host-side reporter treats `JAWNCMD <json>` as data only (never shell
  execution).
- **Commands.** `/device/ws` frames `{"t":"hid","op":...}` and the USB console
  `JAWNHID <json>` carry `arm`, `disarm`, `type`/`text`, `key`/`combo` (with
  `mods` and optional `down`), `move` (`dx`/`dy`/`wheel`), `wheel` (vertical
  wheel only — `dy` maps to the wheel axis and never moves the pointer), `click`
  (`left`/`right`/`middle`), `release_all` and `state`. Ack/err frames
  (`{"t":"ack",...}` / `{"t":"err",...}`) and `{"t":"host_report","report":{...}}`
  leave through `hid_relay_poll()` on core 1: `dev_ws_send_out()` first, BLE NUS
  (`ble_send_json`) fallback. Text is capped at 96 characters, mouse deltas at
  -127..127, queues at 4 commands / 8 outbox frames (384/512 bytes). Typing and
  key taps are a non-blocking state machine pumped from `hid_core_poll()`, so a
  command never stalls `jawn_loop()` with `delay()`.
- **Safety.** `release_all` runs on disarm, `/device/ws` close, BLE disconnect,
  host loss (`tud_mounted()` false) and a 1.5 s idle timeout after held input;
  commands while unarmed answer `not_armed`. Typed text is never printed to
  serial or logged.
- **USB CDC lines.** Alongside `JAWNCFG?`/`JAWNPINS?`/`JAWNREBOOT`, the console
  accepts `JAWNARM 1|0`, `JAWNARM?`/`JAWNHID?` (status), `JAWNHID <json>` (a
  local HID command) and `JAWNREPORT <json>` (a bounded JSON object from the host
  computer; validated and forwarded as `host_report`). Manager `host_cmd` frames
  are written to the host as `JAWNCMD <json>` lines. `/device_query` reports
  `hid_armed`, `hid_begun`, `hid_host` and `hid_status`.
- **Tests / staging.** `t/2384-jkeyboard-firmware.t` pins the source contract.
  Build and stage before commit with
  `perl scripts/stage_firmware.pl --build --bump --target alarmclock --from origin/working`.
  Bench hardware is serialized: do **not** flash, open serial on or touch the Pico
  while it is plugged into the owner's laptop. Ask the owner (through the team
  leader) to move it to the dev box, then run one operation at a time (flash,
  serial read, `/device/ws` test) and check its config with `JAWNCFG?` before
  overwriting a live role.

## Bench verification

After a voice or OTA firmware change, run `docs/firmware-bench-checklist.md` on
the real watch and deck. It names the serial lines (`[voice] …`, `[say] …`) and
the `~/manager.log` lines that prove the preload cushion, the WiFi reply-fetch
retry and its final-failure cleanup, the stream's header auth, the deck's note
mode, and the BLE part pace. The unit tests pin the source; the bench pins the
radios and the speakers.
