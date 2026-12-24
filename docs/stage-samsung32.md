# Samsung32 IR frames

This note records the third raw IR protocol Stage's watch emitter carries, after
NEC and Sony SIRC: Samsung32. It is the companion to `docs/stage-devices.md`
(the device registry and the IR driver) and `docs/stage-roadmap.md` §16 item 1.

## What landed

- `lib/JawnOS/Stage/Remote.pm` — `stage_ir_samsung32_seq($address, $command,
  $subaddress, $repeats)`, `_samsung32_seq_from_data`, and the `Samsung32`
  (`samsung`) branch of `stage_ir_save`.
- `lib/JawnOS/Stage/Codes.pm` — the IRDB CSV and LIRC XML parsers read
  `Samsung32` rows (device, subdevice and function) and prebuild the frame, so a
  Samsung TV source imports like the Sony and Toshiba sets.
- `t/stage-samsung32.t` — the frame, the save path and both parsers.

## The frame

Samsung32 is 38 kHz, a 4500 us mark and 4500 us space leader, then 32 bits,
then a 560 us trailing mark. The 32 bits are four bytes sent LSB-first:

1. the 8-bit device byte,
2. the second address byte (the IRDB/LIRC `subdevice`; when absent the device
   byte is repeated),
3. the 8-bit command (`obc`/function),
4. the command's 8-bit complement.

A 0 bit is a 560 us mark and a 560 us space; a 1 bit is a 560 us mark and a
1690 us space. An extra repeat re-sends the whole frame after a 45000 us gap.

`address` may be the 8-bit device or a 16-bit pair (device low byte, second
address high byte); `subaddress` overrides the second byte when given.
`repeats` is 1–10 (default 1); `bits` is fixed at 32 and any other value is
refused rather than truncated.

Examples:

```perl
# device 7, second address 7, command 2 (the common Samsung TV Power pair)
JawnOS::Stage::Remote::stage_ir_samsung32_seq(7, 2, 7, 1);
# 4500,4500, 560,1690, 560,1690, 560,1690, 560,560, ... , 560
```

The common Samsung TV code `0xE0E040BF` is this pair: the device byte 0x07
(LSB-first wire bits read as the 0xE0 nibble pair), the repeated second address
0x07, command 0x02 and its complement 0xFD.

## Manual save

`POST /manager/stage/ir/save` (the Remote pill's raw-code form or a code chart)
takes `protocol => 'Samsung32'` (or `samsung`, case-insensitive), `address`,
`command`, an optional `subaddress`, `bits` (must be 32 when given) and
`repeats` (1–10). Bad fields are refused with a named error before anything
reaches the remote store:

- missing/non-numeric address or command, command above 255, address above
  65535;
- subaddress above 255, bits other than 32;
- repeats outside 1–10.

An unknown protocol word is still refused (`unknown IR protocol '...'`).

## The parser rows

IRDB CSV rows: `functionname,protocol,device,subdevice,function`, for example
`POWER,Samsung32,7,7,2`. A `subdevice` of `-1` repeats the device byte as the
second address. LIRC XML rows: `<decoding protocol="Samsung32" device="7"
subdevice="7" obc="2"/>`; a missing subdevice repeats the device. The parser
stores `protocol => 'Samsung32'`, `address` (device), `subaddress` (second
address), `command` (function) and a prebuilt `seq`; NEC rows keep their old
shape (no prebuilt `seq`, the import builds the NEC frame).

## What remains open

- AC sets' own protocol variants, RC5/RC6 and other non-NEC sets still need the
  Pico learn bench or another protocol slice.
- A model-specific Samsung code table is not curated; the public IRDB/LIRC
  trees and the brand refresh supply the rows, and the Pico learn bench covers
  a set no tree has.
- `stage_ir_verify` compares a captured sequence to a sent one; a Samsung32
  capture is compared by the same raw legs, so the same check applies.
