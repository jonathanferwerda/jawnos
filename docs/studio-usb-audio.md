# Studio USB audio — the direct path (UAC1, isochronous)

Status (2026-11-26): built and measured on the tablet (SM-X400) with a Behringer
UM2. Capture is lossless 48 kHz. The UM2's playback endpoint answered **32 kHz**
and `SET_CUR` for 48 kHz stalls (`EPIPE`), so the engine runs the strict UAC1
rate sequence (Sec. 2.1), verifies it with `GET_CUR`, and then **resamples the
monitor 48 -> 32** and sends 128-byte packets (Sec. 2.2). Capture, the take and
the DSP stay at 48 kHz. A rate this 1 ms-packet path cannot carry as whole
frames (44.1 kHz) still leaves the monitor off and records why. The 32 kHz
monitor works: four takes on the tablet, all audible, with the resample in place
(Sec. 5.1). **8 ms is clean when the fifo does not trim** (one take: 0 drops);
the same preset trimmed 1,336 frames on another and crackled. 4/2 ms crackle
more. The monitor now runs the take's own strip and the song's master rack
(Sec. 3.1), so a guitar on channel 1 is heard through its pedals. `SCHED_FIFO`
is still EPERM, and the next tuning is the OUT shape at the same runway
(Sec. 8).

## 1. Why a direct path

Java's `android.hardware.usb.UsbRequest` speaks bulk and interrupt only; it cannot
queue isochronous transfers. Android's audio HAL is the supported path, but it
measured **13.1 ms** wired (UM2 patch cable) and **58.5 ms** on the phone's own
speaker/mic (`docs/studio-oboe-slice.md` §11). The USB host controller already
speaks isochronous; the connection's usbfs fd can carry it. The gate (app
1362/1363) proved the app can force-claim the UM2's AudioControl and
AudioStreaming interfaces and submit `USBDEVFS_SUBMITURB` URBs on
`UsbDeviceConnection.getFileDescriptor()`.

Why not libusb/rusb: libusb's Android path wraps this same fd and issues these
same ioctls. The probe proved the ioctls; adding `libusb1-sys` would add an
Android cross-build for no new capability.

## 2. The interface

Behringer UM2, UAC1, full speed, 1 ms frames. It supports **32, 44.1 and 48 kHz**.

| direction | iface / alt | endpoint | max packet | current rate | packet |
| --- | --- | --- | --- | --- | --- |
| capture | 2 / 1 | `0x84` | 196 | 48,000 (`GET_CUR` `80 bb 00`) | 192 B = 48 frames/ms |
| playback | 1 / 1 | `0x02` | 192 | **32,000** (`GET_CUR` `00 7d 00`) | 192 B is the max; 32 kHz needs 128 B = 32 frames/ms |

The playback rate is the open defect. The P0 probe's `SET_CUR` for 48,000 Hz was
refused (`-1`) on the endpoint recipient, the interface recipient, and the alt-0
fallback; the tablet's takes now confirm the stall as `EPIPE` (errno 32). The
engine retries the strict endpoint request and then the interface form, requires
a `GET_CUR` readback, and when the readback stays at 32 kHz it **resamples the
monitor** and sends 32 frames/ms (128-byte packets). Feeding 48 frames/ms to an
endpoint running at 32 kHz overruns it and distorts independently of buffer
depth.

### 2.1 The PCM2902 rate sequence (implemented; device gate pending)

The part is a TI PCM2902 (08bb:2902). `GET_CUR` works and returns `00 7d 00`, so
the control transport is fine; the stall is the chip's state machine refusing
`SET_CUR` at that moment. The strict UAC1 request is an **endpoint** request:

| field | value |
| --- | --- |
| bmRequestType | `0x22` (class, host to device, endpoint) |
| bRequest | `0x01` (SET_CUR) |
| wValue | `0x0100` (SAMPLING_FREQ_CONTROL selector in the high byte) |
| wIndex | `0x0002` (the playback OUT endpoint address, not interface 1) |
| wLength | `3` |
| data | `80 bb 00` (48,000, 24-bit little-endian) |

An interface recipient (`0x21`) or a zero `wValue` always stalls on this part.
The engine now tries the endpoint form first, then the interface form for cards
that implement the selector there, and reads the rate back after each attempt
(`set_playback_rate` in `engine/src/usb_device.rs`). Nothing is reported as set
without that readback. The 1363 probe already sent the endpoint form at alt 1
with no ISO in flight and got `-1`, so the remaining variables are the alternate
setting and the exact order:

1. **Pick the right alternate.** Dump interface 1's alternates and choose the one
   with `bNrChannels = 2`, `bSubframeSize = 2`, `bBitResolution = 16` and
   `wMaxPacketSize = 192` (48 frames x 4 bytes in one 1 ms frame). A 128-byte or
   96-byte alternate cannot carry 48 frames and will reject 48,000 Hz.
2. **Quiesce the endpoint.** No ISO OUT URBs in flight or scheduled: cancel,
   discard and reap them before the control transfer. The PCM2902's SpAct PLL
   locks to the ISO cadence, and a `SET_CUR` while the schedule is live is
   refused.
3. **Set the alternate, then the rate, then read it back.** `SET_INTERFACE`
   (bmRequestType `0x01`, bRequest `0x0B`, `wValue` = the chosen alternate,
   `wIndex` = 1), then immediately the `SET_CUR` above, then `GET_CUR`
   (bmRequestType `0xA2`, bRequest `0x81`, same `wValue`/`wIndex`/length) and
   require `80 bb 00` **before** submitting any 192-byte/ms stream. Do not claim
   the rate was set without that readback.

If that still stalls, the chip is going to stay at its current setting; the
engine takes the fallback below rather than burning another session on it. The
report carries the attempt in `rate_set` and the monitor's device rate in
`out_rate.hz`; `monitor_off` appears only when the endpoint's rate cannot be
carried by whole 1 ms packets.

### 2.2 Fallback: monitor at the endpoint's current rate (implemented)

When the playback endpoint stays at 32 kHz, the engine resamples the monitor
48 -> 32 (linear interpolation, an exact 3:2 ratio) and sends **128-byte packets
= 32 stereo 16-bit frames per 1 ms**. The capture, the record ring and the DSP
stay at 48 kHz; the monitor FIFO also stays in 48 kHz frames, so priming, the
high-water trim and the fill counters keep their meaning. Only the packet fill
converts, with one frame of lookahead so the 3:2 step does not click at a packet
boundary. `out_rate.hz` reports 32000 and `out_packets`/`underruns_out` say
whether the monitor kept up. The cost is a 16 kHz monitor bandwidth; the capture
is unaffected.

## 3. The engine

`engine/src/usb_device.rs` (Android-only, raw usbfs ioctls, no libusb):

- Kernel structs are `#[repr(C)]` with compile-time size assertions; the `_IOC`
  numbers are derived and tested; `USBDEVFS_URB_TYPE_ISO` is 0, not 1.
- Capture: 4 URBs × 8 packets by default, `ISO_ASAP`, resubmit; 16-bit LE stereo
  is decoded into both channels, and the take's plan chooses the one the record
  ring carries (`channel` 0 = left/mic, 1 = right/instrument, default 0). The
  ring is duplicated mono, so the strip, `DiskWriter` and reports are unchanged.
- Monitor: the plan's strip, then the song's master rack, then one FIFO on the
  USB thread between IN decode and OUT fill, primed to the output runway and
  trimmed at a high water; every trim is counted. The strip is
  `listen::ListenStrip::from_plan`, so it runs the same `Channel` (trim, pedals,
  pan) the take records and `Mixer::run_master` for the rack — a listener hears
  what the take belongs to, not a second, dry path. The WAV still carries only
  the channel strip; the rack runs once at mixdown. At least two OUT URBs stay
  in flight. When the endpoint runs below 48 kHz, a linear resampler converts
  each OUT packet (48 -> 32 at the UM2's rate) while the FIFO stays at 48 kHz
  frames.
- Safety: every in-flight URB is `DISCARDURB`ed and reaped before its buffer is
  freed; an URB the kernel still owns after the bounded reap is deliberately
  leaked; the fd is owned by Java and is never closed or freed here.
- One process-wide control slot: `jawn_audio_stop`/`jawn_audio_status` stop and
  read the USB take exactly as they do the Oboe one.

C ABI (optional to the app shim; an older engine still loads):

```c
char *jawn_audio_start_usb(int fd,
    int iface_in, int alt_in, int ep_in, int packet_in,
    int iface_out, int alt_out, int ep_out, int packet_out,
    double seconds, const char *out_path, const char *plan);
char *jawn_audio_set_usb_depth(int in_urbs, int in_packets,
                               int out_urbs, int out_packets);
char *jawn_audio_roundtrip_usb(int fd,
    int iface_in, int alt_in, int ep_in, int packet_in,
    int iface_out, int alt_out, int ep_out, int packet_out,
    int millis);
```

`set_usb_depth` clamps each dimension to 1..=8 and keeps `out_urbs` at a floor of
2; `monitor_ms = out_urbs × out_packets`. The take report carries `in_depth`,
`out_depth`, `monitor_ms`, `in_delivery_ms`, `out_urbs_effective`, `out_lag_ms`,
`monitor_fill_max_ms`, `monitor_fill_avg_ms`, `fifo_capacity_ms`,
`high_water_ms`, `out_rate` (the monitor's device rate; 32000 means the packets
are resampled), `rate_set` (target, the `SET_CUR` return and errno, which
recipient accepted it, and `verified`), `monitor_off`, `monitor_channel` and
`monitor_master` (what the live path actually ran), and the existing capture
counters.

### 3.1 The plan a take and its monitor share

The plan is one JSON object, read by `engine/crates/jawn-audio-dsp/src/plan.rs`. It is additive: a
plan written before these keys parses exactly as it did.

| key | meaning |
| --- | --- |
| `channel` | `0` (left/mic) or `1` (right/instrument); the input the take records and the monitor listens to. Default `0`. |
| `gain`, `pan` | the strip's trim and placement. |
| `<insert>` / `inserts` | the track pedals, in key order (`fuzz`, `delay`, …). |
| `master` | the master rack: an array of names (`["master_comp","master_limiter"]`) or an object carrying each one's knobs. A bare `master_*` key is also the rack. `bypass` is the slot's footswitch. |

```json
{"channel":1,"gain":1.0,"pan":0.0,
 "fuzz":{"gain":0.6,"tone":0.5,"level":0.8},
 "master":{"master_comp":{"thresh":-18},"master_limiter":{"ceiling":-1}}}
```

The rack is the house's fixed five (`mixer::MASTER_ORDER`) whatever order the
plan names, and a track pedal named in `master` is refused with the list the
rack does hold.

## 4. The app

App 1364-1370 (0.118.372). `JawnUsbAudio` finds any attached USB audio device
with an AudioStreaming interface and an isochronous IN endpoint (no
vendor/product constants), force-claims AudioControl and the streaming
interfaces, selects the operational alternate, and holds the
`UsbDeviceConnection` for the session. `JawnUsbAudioService` is the foreground
anchor (`microphone|connectedDevice`, `PARTIAL_WAKE_LOCK`); its notification Stop
is the way out, and `pagehide` only stops the poll. `JawnUsbAudio` is a
process-wide singleton so the Activity and the service share one connection.

The Studio panel puts **USB take (direct)** first, with a device line and
Refresh, a `Monitor buffer (ms)` select (8/4/2), the result line, and the USB
probe (which now also runs the cable round trip). The final report is written to
`/sdcard/Download/jawnos-usb-take-<stamp>.json` with the WAV path and counters.

The Studio page drives this path itself. Its **Monitor through** row (beside the
Round trip row) lists only what the device has - `Auto`, `Oboe` when the app
registers the bridge, `Direct USB` when an interface is attached and allowed -
and Listen and a track's Monitor start the chosen path. Choosing Direct USB
sends `JawnAudioEngine.usbTake(seconds, plan)` with `seconds = 0` (until
stopped) and a plan built from the song: the input channel the Listen input
picked, the selected track's pedals with their values, and the master rack with
every footswitch. Stop calls `usbTakeStop()` and the poll reads
`usbTakeStatus()`, so the row under Listen shows the input, the rack, the device
rate and the drops.

The row is re-read when Configure opens and every two seconds while it stays
open, and on the window regaining focus: the page outlives a cable being
plugged in, so a list built once at load would keep saying `Auto` for a device
that is already attached. A path that is not offered says why in the note beside
the select (`USB 08bb:2902`, or that no interface is attached), and a desktop
says nothing because the house engine is its normal path.

The app's own **Take through** select still offers only `raw` and the tone+delay
fixture, so a test take from the app panel sends no `channel` and no `master`:
the engine reads the mic and the monitor is dry. That panel is a test harness;
the Studio page is the real path.

## 5. Measurements (tablet, 2026-11-26)

Capture, 5.000 s of speech: **5,000/5,000** packets of 192 bytes, `missed_in 0`,
`dropped_ring 0`, `dropped_disk 0`, 240,000 frames written. The WAV measures
peak -21.4 dBFS, RMS -41.6 dBFS, with speech rising from about 1 s. Capture is
done.

Cable round trip, patch cable OUT -> IN: **2.841 ms**, score 0.462. The tablet's
HCD returns `start_frame = 0`, so this is the monotonic fallback (±1-2 ms), which
also includes the OUT scheduling delay. The Linux ALSA path on the same
interface measures 2.71-2.79 ms. The rate sequence proved the endpoint will not
move to 48 kHz, so this probe is still a 48 kHz chirp into a 32 kHz endpoint;
its score is not comparable until the probe resamples the chirp too (Sec. 8).

Monitor depth sweep after the two-URB fix (engine v0.1.3848, app 1370):

| runway | out_lag_ms | dropped_out | underruns_out | heard |
| --- | --- | --- | --- | --- |
| 8 ms (2×4) | 0-8 (the prime) | 0 | 4 | a couple of clicks |
| 4 ms (2×2) | 16 | 572 | 2 | more clicks |
| 2 ms (2×1) | 83 | 3,886 | 1 | lots of clicks |

### 5.1 The 32 kHz monitor resample — 2026-11-26

Engine v0.1.3869, app 1370, `out_rate.hz 32000`, `rate_set.verified false`
(`EPIPE`), `monitor_off null` on all four takes. Every take was audible, so the
48 -> 32 monitor path is in service. Four takes, one after another:

| preset | out depth | out_lag_ms | dropped_out | underruns_out | fill max/avg | heard |
| --- | --- | --- | --- | --- | --- | --- |
| 8 ms | 2×4 | 32 | 1,336 | 4 | 16/10 | a little crackling |
| 4 ms | 2×2 | 6 | 188 | 2 | 8/5 | more crackling |
| 2 ms | 2×1 | 78 | 3,694 | 1 | 4/3 | a lot |
| 8 ms | 2×4 | -4 | **0** | 8 | 16/10 | **clean** |

The clean 8 ms take and the crackling one share a depth and a fill pattern
(max 16, avg 10), so the difference was whether a capture burst pushed the fifo
over its high water and trimmed. `dropped_out` is the audible quantity here;
`underruns_out` alone (8 on the clean take) does not explain the clicks. The
fill sits at the high water (prime + one IN burst) in every preset, so an 8 ms
IN burst can arrive before the 4 ms OUT refill drains. More, smaller OUT URBs at
the same runway (4×2 or 8×1) are the next thing to try; the engine's depth ABI
already accepts them. App 1371 asks for 8 ms as 8×2 IN / 4×2 OUT, and that is
the setting the guitar milestone measures.

### 5.2 2026-11-26, later: the grit is packet loss, not clipping

Three takes on the same tablet (hot, and near 15% battery, so the CPU may have
been throttled), pulled from `/sdcard/Download/jawnos-usb-take-*.json`:

| preset | run | dropped_out | underruns_out | out_ms / capture_ms | out_peak | monitor_peak |
| --- | --- | --- | --- | --- | --- | --- |
| 4 ms (Auto) | 20.3 s | 11,230 | 0 | 20.08 / 20.32 | 0.325 | — |
| 16 ms | 1.43 s | 2,110 | 0 | 1.38 / 1.43 | — | 0.33 / 0.17 |
| 16 ms | 190 s | **361,150** | 0 | **182.8 / 190.3** | — | 0.17 |

Two facts settle what the grit is:

- **Nothing clips.** `monitor_peak` 0.33 and `out_peak` 0.32-0.17 with an input
  peak of 0.63. The harshness is not the level and not the i16 conversion.
- **The OUT stream only carried 94-96% of the capture duration**, and the missing
  time matches `dropped_out` almost exactly (11,230 frames = 234 ms at 48 kHz
  against a 240 ms gap). The fifo was trimmed because the output side fell
  behind, not because packets starved: `underruns_out` stayed 0.

A single lost OUT submission explains the shape: each refusal leaves that URB
out of the pipeline and, in 3907, nothing retried it, so the slot stayed idle for
the rest of the take. With two URBs at 4-5 ms each, one refusal every ~0.4 s is
enough for 1-2% loss. It also explains why the grit grows with a shorter buffer
(each stall costs a larger share of the runway) and why a longer buffer reduces
but never removes it.

Engine v0.1.3908 instruments and fixes that path:

- `out_submit_errors` / `out_submit_errno` count every refused `SUBMITURB` on
  the monitor endpoint with its errno; `out_sent` counts the packets the kernel
  actually accepted (`out_packets` also counts a fill that is waiting to retry).
- `submit_out` marks a refused slot and the loop retries it on its next pass, so
  a refusal costs one late packet instead of the rest of the take at reduced
  depth.
- Auto treats a new `out_submit_errors` as a fault, so it no longer settles on a
  window whose drops happen to be zero.

The 48 -> 32 kHz linear resample is still unfiltered, so it adds some aliasing
harshness of its own, but it is constant across buffer sizes and cannot account
for crackle that appears and disappears with the preset. Fix the packet loss
first, then re-measure on a charged, cool tablet before changing the resampler.

## 6. The pacing lessons

- **One OUT URB is wrong.** With one in flight the next is submitted only after
  the previous completes, leaving a 0.3-0.5 ms hole. The host sent only
  944/890/831/768 packets/s instead of 1000; that is audible static, worse as
  the URB shortens. Two or more URBs keep one queued while the other refills.
- **One thread, one FIFO.** `absorb_in` and the OUT fill run on the same USB
  thread; the intermediate monitor ring bought nothing and hid drops. Push
  straight into the FIFO and count every trim.
- **Absorb before refill.** Reap ready IN completions before filling a completed
  OUT URB, or one URB of every fill is zero-padded.
- **High water, not capacity.** Size for a capture burst; trim at
  `prime + one IN burst`; the steady fill is the runway.
- **Poll, then count.** `poll(fd, 1 ms)` wakes on completion; `out_lag_ms`,
  `dropped_out`, `underruns_out` and `monitor_fill_*` make continuity visible.
- **No RT on stock Android.** `sched_setscheduler(SCHED_FIFO)` is EPERM
  (`sched.errno 1`); a 1-2 ms runway can starve, and the counters say so.

## 7. Latency

The direct loop is **~2.8 ms** before any queue, so 2-3 ms end to end is below
the interface's own floor. The practical monitor adds the input delivery and the
output runway; the 8 ms preset is the clean setting when the fifo does not trim
(Sec. 5.1), and its observed fill averages 10 ms because the high water is the
prime plus one IN burst. Without RT, 4 ms and 2 ms starve. A deeper pipeline at
the same runway (4×2 or 8×1 OUT with 8×2 IN) buys refill slack; a negative nice
or a performance-core affinity is worth trying where `SCHED_FIFO` is refused.
Below ~3 ms needs a high-speed UAC2 interface (125 us microframes) and a
feedback-aware output path; the current backend assumes full-speed 1 ms frames.

## 8. Next

1. **Re-measure after the submit retry.** Same guitar path, on a charged and
   cool tablet, 16 ms and 4 ms. Read `out_submit_errors` first: non-zero means
   the kernel is refusing resubmits and the next fix is a fresh URB rather than
   a retry of the refused one. Zero, with `dropped_out` still climbing, moves the
   search to the reap loop (late OUT completion) instead.
2. **The milestone test.** With Monitor through set to Direct USB, the guitar on
   Input 2 (channel 1), a couple of pedals on the track and the song's rack on,
   at the 8 ms preset (IN 8×2 / OUT 4×2), with a take recording at the same
   time. The plan the page sends is the one the engine records and monitors
   (Sec. 3.1, Sec. 4), and the report names `monitor_channel` and
   `monitor_master`.
3. **ASIO.** The same picker on Windows: asio4all and the DAW's own ASIO
   driver, populated the way `Direct USB` is populated here.
4. A per-device latency preset (Safe 16 / Balanced 8 / Low 4 / Ultra 2),
   storing the measured floor and the last take's health; Auto picks the
   smallest preset that ran clean.
5. A proper low-pass in `MonitorResampler`, once the packet loss is gone, so the
   48 -> 32 kHz decimation stops folding content above 16 kHz back down.
6. Resample the probe's chirp, so its score is comparable at the 32 kHz
   endpoint (Sec. 5).
7. Playback of a file into the UM2.
8. A high-speed UAC2 interface for the sub-3 ms target.

## 9. Reproduce

- App 1370; patch cable OUT -> IN and tap **USB probe** for `usb_roundtrip`; run
  the USB take at monitor buffer 8/4/2.
- Pull `/sdcard/Download/jawnos-usb-take-*.json` and read `out_lag_ms`,
  `dropped_out`, `underruns_out`, `monitor_fill_*`, `out_rate`, `rate_set`,
  `monitor_off`, `monitor_channel` and `monitor_master`.
- The probe's `usb_iso` and `usb_roundtrip` live in
  `/sdcard/Download/jawnos-usb-probe-*.json`; `usb_roundtrip` now runs the same
  rate sequence before the chirp and reports its own `rate_set`.
