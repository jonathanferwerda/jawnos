# Firmware bench checklist — voice follow-ups

What this proves on real hardware for the firmware change that honoured the
sender preload, retried the watch's WiFi reply fetch, moved the live Com
stream's token to a header, shipped a deck Rec as a note, and quickened the BLE
part pace. The unit tests pin the source; this pins the radios, the speakers and
the house log. Run it after any change to those paths — not on every build.

## Before you start

- **Build and stage** from the tree the house serves (the primary checkout):
  `perl scripts/stage_firmware.pl --build --target deck,watch --from origin/working`
  then `perl scripts/stage_firmware.pl --verify` (it must say every target is
  current). An unstaged build means the OTA sends the old firmware.
- **Flash** each board from the panel (OTA) or over USB, and note the version
  each board reports.
- **Serial:** `cd jt && pio device monitor` (deck) and `cd jw && pio device monitor`
  (watch). The watch's own web server serves on port 3000; the house's watch door
  is `PORT_ARM` (base + 2, so 3002 on a default house).
- **House log:** `tail -f ~/manager.log`.
- **Watch LAN IP** (check 4 only): read `local=<ip>` from its
  `[voice] com stream host=… local=… heap…` line, or from Now Me.
- Use only the fixture email/number. Do not restore a database, and do not open
  an appointment or centre view to "check" a result.

Each check names the line that proves it. A check passes only when the line
appears **and** the person-visible result is right.

## 1. Deck Rec files a Note, not a Guide turn

The deck's manual Rec and `JAWNREC` must arrive as `mode=note`.

1. Press **Rec** on the deck, say "remember to buy milk", press **Rec** again.
   (Serial-only: `JAWNREC 5`, speak, wait.)
2. Deck serial: `[voice] clip ts=<epoch> shipped (acked)`.
3. House log: `voice: arrival … mode=note …` (a WiFi clip adds
   `route=wifi source=file`).
4. Open Notes: the row is there with the transcript. The Guide did **not** answer.

Fail if the arrival says `mode=vad`/`mode=command`, the clip lands as a Guide
message, or no note appears.

**Control — the listener path is untouched.** Say a command with the wake phrase
("hey jawn …"). It must arrive with its own mode (not `note`) and reach the
Guide; the listener still ships `voice_mode_name` (`jt_15_voice_activation.ino`).

## 2. The sender's preload cushion is honoured — watch

Ask something with a long answer ("read my last note", or any Guide answer
longer than about two seconds of speech).

- Watch serial when playback starts: `[say] preload <actual>/<target> bytes`.
- **Pass:** `<target>` is **12000** (the sender's `pre` floor) and `actual` is
  about 12000–13000. Speech starts after 0.75 s of audio, not two.
- The final line — `[say] played … (preload …, first …, underruns 0, …)` — shows
  `underruns 0` on a clean link. (`first` is I2S startup *after* the cushion, not
  the cushion itself.)
- **Fail:** target ≈ 32000 (the old two-second derivation), or underruns
  climbing on a clean link.

## 3. The sender's preload cushion is honoured — deck

Same question on the deck. Its playback summary carries the cushion:

- `[say] played <n> bytes in <ms> ms… (preload <n>, first <ms>, underruns <n>, max write …)`.
- **Pass:** `preload` ≈ 12000–13000 for a long answer, `underruns 0`.
- **Fail:** `preload` ≈ 32000, or `[say] part <n> took … ms` repeating.

Both boards keep the old total-based derivation when `pre` is absent, so an
older sender still works. That fallback is unit-tested; it is not bench-testable
without an old server build.

## 4. The watch's WiFi reply fetch retries, then gives up cleanly

The server keeps the WAV for the re-fetch window, so a failed GET should recover.
Induce a refused connection **on the homebase** (the machine serving `/watch/*`):

```
sudo iptables -I INPUT -s <watch-ip> -j REJECT --reject-with tcp-reset   # block
sudo iptables -D INPUT -s <watch-ip> -j REJECT --reject-with tcp-reset   # unblock
```

`REJECT` fails fast; `DROP` would sit in the 12–15 s timeout. The rule touches
only the watch's IP, and BLE is unaffected.

1. Add the block, ask a question, and watch the watch's serial.
2. When `[say] WiFi audio fetch attempt 1/3` appears, wait for
   `… attempt 1 failed`, then remove the block after about a second.
3. **Retry pass:** `attempt 2/3` and/or `3/3`, then `[say] WiFi audio ready`;
   the answer plays.
4. **Final-failure pass:** re-add the block and keep it for the whole retry.
   Expect `attempt 1/3`, `… 1 failed`, `2/3`, `… 2 failed`, `3/3`, then
   `[say] WiFi audio fetch failed after 3 attempts; giving up`. The watch returns
   to listening (or its idle screen) **before** its 30 s reply hold expires, and
   no `/reply.wav` is left on flash.
5. **Supersede (best effort):** while the first fetch is failing, ask a second
   question. Expect `[say] WiFi fetch superseded by a newer reply; stopping
   retries`, and the newer answer plays.

If the serial says `WiFi audio ready but no WiFi; waiting for BLE parts`, the
server did not choose the WiFi road (the watch's web server was unreachable), so
this check did not run.

## 5. The live Com stream authenticates with a header

Say a command with WiFi up; the stream starts while the clip is captured.

- Watch serial: `[voice] com stream begin session=<ts>-<hex>`.
- Each chunk: `[voice] com stream chunk seq=<n> bytes=<n> last=<0|1> -> 200`.
- House log: `voice: stream chunk status=ok … seq=… last=… bytes=…`.
- **Pass:** every chunk is `200`/`status=ok`, the clip transcribes, and the reply
  arrives. The request carries no `authorization=` query parameter — the token
  rides `X-Jawn-Authorization`, which `embedded_authorizer` reads first
  (`Domain/Network.pm:446`) and `t/469-voice-stream-rate.t` pins.
- **Fail:** `403`, `voice: stream rejected (authorization)`, or a streamed reply
  that never transcribes. The watch should then fall back to the whole-file POST;
  check the log for that line.

`~/manager.log` names only slow requests, not every URL, so the query's absence
is proven by the source and `t/469`; the live proof is the acceptance above.

## 6. The watch's BLE parts still reassemble at the 20 ms pace

The pace moved from 45 ms to 20 ms — the one to watch hardest. Force BLE by
turning the watch's WiFi off (or walking out of range), then record a ~10 s
listener clip.

- Watch serial: `[voice] ship start mode=… path=…`, then
  `[voice] ship mode=… ts=… shipped after <n> attempt(s)`.
- Reassembly failure (house log): `<n> part(s) of a framed BLE message from
  <mac> never arrived; dropped` (`Domain/Ble2.pm:72`).
- **Pass:** no "never arrived" line, the clip transcribes whole, and the ship is
  roughly a third of the 45 ms time (≈2.9 s of pacing for a 10 s clip, vs ≈6.4 s).
- **Fail:** a "never arrived" line with no recovery, or a visibly worse
  transcript. One holed round that the whole-file retry then lands is acceptable
  but must be recorded.
- **Rollback if it holes:** set `VOICE_BLE_PACE_MS` back to 45 in
  `jw/jw_08_voice.ino`, rebuild and stage, reflash the watch, and repeat.

## 7. The raw LoRa link answers a ping

Both consoles take the same commands (`jt/jt_18_lora_bench.ino`,
`jw/jw_17_lora_bench.ino`): the deck's are `JAWNLORA …`, the watch's `lora …`.
Put both on one channel first and turn the mesh flags on.

- `JAWNLORA INFO` (watch: `lora`) prints the modem in use:
  `[lorabench] raw freq=433.000 SF9 BW125.0 pwr=22 tx=… rx=…`.
- `JAWNLORA RX ON` and `JAWNLORA TX ON` (watch: `lora rx on`, `lora tx on`).
- Sender: `JAWNLORA PING N=10 B=48 GAP=1200` (watch: `lora ping n=10 b=48 gap=1200`).
  Each packet logs `[lorabench] tx <n>/<N> 48B air 398ms`; the run closes with
  the airtime summed and the duty that represents. The receiver logs
  `[lora] rx 48 bytes rssi … snr …`, and `JAWNLORA` / `lora` then reports
  `heard <n> (min rssi …, max snr …)`.
- **Pass:** every packet counted as sent and most heard at the far end, with
  SNR well above zero. A same-room pair reads about −15 dBm and +11 dB at SF9.
- **Range walk:** carry one board away and run a long one
  (`PING N=60 B=48 GAP=2000`), then read the stationary end's min RSSI. `CFG SF=12`
  buys about 9 dB at eight times the airtime — raise `GAP` with it, or the duty
  climbs. 22 dBm is a bench setting: on 433 MHz in the US it is above the
  low-power Part 15 limits, so measure at 10 dBm for the figure that counts.
- **Record as a failure:** `[lorabench] no radio` (the boot line names the
  reason), or a send the helper refuses. A watch that answers the console but
  never transmits is dozing — `lora` leaves the doze beat, so the command has to
  come first.

## 8. The nap parks the modem, and the journal prices it

The AXP2101 has no battery-current ADC, so a meter is the only way to read
milliamps — and a USB meter keeps the watch out of the nap it is measuring. The
watch keeps its own record instead (`jw/jw_19_nap_journal.ino`): a CSV row as
the screen goes down and one as it comes back.

```
time,up_s,event,mv,pct,vbus,rx,naps
2026-12-17T00:12:03,1834,sleep,4079,100,0,0,214
2026-12-17T00:41:55,3626,wake,4061,99,0,0,391
```

1. Cable in, watch awake: `nap clear` (empty journal), then `nap` (reports
   `journal 0 bytes, rx during nap off`).
2. **Behavioural half, no cable needed:** with the watch asleep, send it a
   two-fragment message from the deck (`JAWNLORA LONG B=250`). It goes
   unacked — `gave up after 4 passes, 2 of 2 fragments unacked`. Wake it (crown
   or a wrist raise) and send again: `[lora] rx … rssi … snr …` then
   `acked, all 2 fragments`. The re-arm is live. If the asleep case answers,
   the park is not happening.
3. **Drain half:** unplug and leave the watch off the charger for the run (an
   overnight is enough). Before the cable goes back in, **press the crown**: a
   napping watch does not bring its USB up, so the crown is what brings the
   console back — and it writes the wake row at the resting voltage. Plug the
   cable in first and that row reads the charger instead (a 2 m 39 s check logged
   4245 mV at sleep and 4340 mV at the plug-in wake, with 727 naps between, about
   4.6 a second — the wrist-raise sampling rate). Then `dump`, which prints it.
4. **Pass:** every `sleep` row is followed by a `wake` row, the mV/percent drop
   matches the hours between them, and `naps` climbs across the run. Price the
   park by running the same hours twice on the same watch: `nap rx=on` skips the
   park (the modem listens through the naps) and `nap rx=off` restores it. The
   difference between the two runs' mV drop is what the park saves; the SX1262's
   receive current (about 4.6 mA) is what the datasheet predicts for the gap.
5. **Record as a failure:** no `[nap]` lines at all (FFat not mounted), a `wake`
   row with `vbus=1` in the middle of a run (it was charging), or a file that
   stops growing across a whole day with the screen used.

## 9. Pico 2 W HID and serial relay (jkeyboard)

Run on the table with the Pico 2 W plugged into its USB port; one operation at a time (flash, serial read, HID check). Stage with `perl scripts/stage_firmware.pl --build --bump --target alarmclock --from origin/working` and flash `jp/alarmclock` before the check.

1. **Unarmed by default.** `JAWNCFG?` shows `hid:{"armed":"0"}`; the USB id is `2e8a:f00f` and there is no HID input device yet.
2. **Composite HID on arm.** `JAWNARM 1` (or Embedded Keyboard pill Arm) moves the USB id to `2e8a:f00c`; the kernel creates `Raspberry Pi Pico 2W Keyboard` and `Raspberry Pi Pico 2W Mouse` (`/proc/bus/input/devices`); `JAWNHID?` reads `armed=1 begun=1 host=1`.
3. **Mouse.** Movement gives `REL_X`/`REL_Y`; `wheel` gives `REL_WHEEL` only (no `REL_Y`); click gives `BTN_LEFT 1` then `0`. UEFI/BIOS boot menus and GRUB respond to the HID keyboard and mouse on the table.
4. **Keyboard.** With the owner's okay and a scratch window, type a line and press Enter; no typed text appears in the Embedded Recent commands audit (only `type N chars`).
5. **Release and safety.** `JAWNARM 0` removes both HID input devices and returns the USB id to `2e8a:f00f`; an unarmed `JAWNHID` move is refused `not_armed`; unplugging the Pico, losing `/device/ws` or BLE, and the idle timeout release every key and button. OTA to the new build keeps the composite device working.
6. **Serial relay.** `perl scripts/table_report.pl --once` (or the installed service) writes `JAWNREPORT` to the Pico CDC port; with the Pico's house socket up, Embedded Keyboard pill Table condition shows the boot id, uptime, load, memory, root disk, OS, kernel and failed units; Report now produces a fresh report; no password or raw log is in the report.

Fail if the HID devices never appear, wheel moves the pointer, disarm leaves a key/button held, or a typed text lands in the synced audit row.

## Results

| # | Check | Watch | Deck | Notes |
|---|-------|-------|------|-------|
| 1 | Rec files a Note | — | | |
| 1c | Listener still reaches the Guide | | | |
| 2 | Preload ~0.75 s | | — | |
| 3 | Preload ~0.75 s | — | | |
| 4 | Reply fetch retry / final failure | | — | |
| 5 | Com stream header auth | | — | |
| 6 | BLE 20 ms reassembly | | — | |
| 7 | LoRa ping, both directions | | | |
| 8 | Nap parks the modem; journal prices it | | — | |

Record each failure with its serial line and timestamp. If a failure needs a
code change, add or update the matching test in the same change — never edit the
firmware only to make a bench check pass.
