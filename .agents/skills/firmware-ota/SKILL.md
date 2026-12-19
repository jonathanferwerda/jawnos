---
name: firmware-ota
description: Build, bump and stage JawnOS firmware/OTA before commit when a change touches jp/, jt/, jw/, ESP32/LoRa boards, LittleFS or the manager's hardwired firmware paths. Staging is required so an unstaged build is not served.
---

# Firmware / OTA (stage every build)

The manager serves firmware from **hardwired paths**, not `.pio/build/`; an unstaged build sends the
previous firmware. For a change, before commit:
`perl scripts/stage_firmware.pl --build --bump --target <board> --from origin/working`. `--bump`
takes the patch bump before the build and the lander keeps it; omit `--target` to do all; ESP32 takes
`.pio/build/<env>/*.bin`. Paths, LittleFS, LoRaWAN: `docs/AGENTS-firmware.md`.

Keep parallel builds capped: `pio run -j 4`.
