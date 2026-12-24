# The Denon/Marantz network adapter

This note records the second vendor adapter behind Stage's `network` driver: a
Denon or Marantz receiver reached over the HTTP IP control API. It is the
companion to `docs/stage-yamaha.md` (the first vendor adapter),
`docs/stage-network-driver.md` (the generic command map) and
`docs/stage-devices.md` (the registry and the closed driver contract).

## What landed

- `lib/JawnOS/Stage/Driver.pm` — `_denon_step`, the status XML parser, the input
  map, the dB volume mapping and the readback comparison.
- `t/stage-denon.t` — its tests, with the outbound request helper localized so no
  test touches a real network.

A network device takes this path only when its `protocol` is `denon` or
`marantz`, case-insensitively. `protocol => 'yamaha'` keeps the YXC adapter;
`protocol => 'http'` keeps the generic data-only `commands` map unchanged.
`driver` stays `network`; the result adds `protocol` and `vendor` (the protocol
word) and the zone.

## The device record

```perl
{
  name          => 'living_room_receiver',
  room          => 'living_room',
  kind          => 'receiver',
  driver        => 'network',
  host          => 'server',
  protocol      => 'denon',           # or 'marantz'
  address       => 'receiver.test',   # host or http:// URL
  port          => 80,                # optional; 80 is the default
  zone          => 'MainZone',        # optional; MainZone is the default
  capabilities  => [ 'power', 'input', 'mute', 'volume', 'status', 'mode' ],
  input_map     => { hdmi1 => 'HDMI3' },   # optional override
  volume_db_min => -80,               # optional; default -80
  volume_db_max => 0,                 # optional; default 0
  dsp           => 'receiver',        # optional; the receiver owns its mode
  presets       => { movie => 'MOVIE' },   # with dsp receiver
}
```

`protocol`, `port`, `zone`, `input_map` and the two volume fields are not known
fields in `JawnOS::Stage::Devices`; they are preserved verbatim, like `commands`
and `headers`, so no store or schema change was needed.

- `address` is required. It may carry `http://` or be a bare host.
- `port` is appended only when the address has no port of its own.
- `zone` must be one safe token (`[A-Za-z][A-Za-z0-9_]*`); `MainZone` is used
  when absent. The status path is `/goform/form<Zone>_<Zone>Xml.xml` and the
  write path is `/<Zone>/index.put.asp`, so a bad zone is refused rather than
  placed in a URL.
- `capabilities` is still checked first: an undeclared capability is refused
  before any request.

## Supported commands

| Capability | Value | Sent as (`cmd0=`) |
|---|---|---|
| `power` | `on` / `off` (`true`/`false`, `1`/`0`, `yes`/`no`, `standby`) | `PutZone_OnOff%2FON` / `PutZone_OnOff%2FOFF` |
| `input` | a house input name | `PutZone_InputFunction%2F<name>` |
| `mute` | `on` / `off` (same spellings as power) | `PutVolumeMute%2FON` / `PutVolumeMute%2FOFF` |
| `volume` | an integer 0–100 | `PutMasterVolumeSet%2F<dB>` |
| `status` | any value, ignored | a GET of the zone status XML; nothing is written |
| `mode` | a receiver sound mode (with `dsp => 'receiver'`) | `PutSoundMode%2F<mode>` |

A capability the adapter does not implement returns `ok => 0`,
`unsupported => 1` and a named error. `mode` is used by the receiver preset
adapter (`docs/stage-dsp.md`); the preset name is the device's own `presets`
value, never a house mode name. Tone, surround and tuner commands are still not
mapped.

## Requests and readback

A write is `GET http://<address>[:port]/<Zone>/index.put.asp?cmd0=<command>`.
After the writes the adapter GETs
`http://<address>[:port]/goform/form<Zone>_<Zone>Xml.xml` and parses the zone's
`Power`, `InputFuncSelect`, `SoundMode`, `Mute` and `MasterVolume` values with a
small closed set of element matches (no XML dependency):

- `Power` → `on` for `ON`, `off` for `OFF`/`STANDBY`;
- `InputFuncSelect` → the raw source name;
- `SoundMode` → the running sound mode;
- `Mute` → `on` for `true`/`ON`, `off` for `false`/`OFF`;
- `MasterVolume` → `volume_db` (a number, with an optional `dB` suffix), plus
  `volume` in 0–100; a `--` value means the zone does not report a level and is
  left out rather than treated as a number.

A readable answer is included as `state` in the result. Each requested write is
compared with the readback:

- all match → `assumed => 0`, and the speech says the state was read back;
- a value disagrees → `assumed => 1`, the state that was actually read is still
  reported, and the speech names the disagreement (for example
  `power is 'off', not 'on'`);
- the read fails or answers non-2xx → `assumed => 1`, no `state` is claimed, and
  the speech says the status read failed.

A step that names only `status` reads without writing: `ok => 1`,
`applied => 0`, `assumed => 0`, `read => 1`, and the parsed `state`. If that read
fails or the body carries no `Power` value, the step fails with the parse error;
an unreadable answer is never reported as a state.

The result keeps the generic network shape and adds `protocol`, `vendor`, `zone`,
optional `state`, and a `readback` hash (`ok`, optional `code` or `error`). The
`capabilities` entries also carry the value that was sent.

## Input names

The built-in map is deliberately small. Keys are the house spelling (after the
driver's `_key`), so `HDMI 1` and `hdmi1` both reach `HDMI1`.

| House value | Denon source |
|---|---|
| `hdmi1` … `hdmi8` (and `hdmi_1` … `hdmi_8`) | `HDMI1` … `HDMI8` |
| `optical`, `optical1`, `opt`, `opt1` | `OPT1` |
| `optical2`, `opt2` | `OPT2` |
| `coaxial`, `coaxial1`, `coax`, `coax1` | `COAX1` |
| `coaxial2`, `coax2` | `COAX2` |
| `stream`, `streaming`, `net`, `network` | `NET` |
| `bluetooth` | `BT` |
| `aux`, `aux1` / `aux2` | `AUX1` / `AUX2` |
| `tv`, `tv_audio` | `TV` |
| `cd`, `tuner`, `phono`, `usb`, `dvd`, `game` | `CD`, `TUNER`, `PHONO`, `USB`, `DVD`, `GAME` |
| `bluray`, `blu_ray`, `bd` | `BD` |
| `media_player` | `MEDIA PLAYER` |
| `heos` | `HEOS` |

A device `input_map` wins over the built-in map; its keys use the same house
spelling and its values are sent as written (URL-encoded in the command). An
input with neither a built-in entry nor an `input_map` entry returns a named
`unsupported` error that points at `input_map`. The adapter never guesses a
source name.

## Volume mapping

The house volume is an integer 0–100, mapped linearly onto the configured dB
range and rounded to the nearest 0.5 dB step. With the defaults (`-80` to `0`),
volume 50 is `-40.0` dB; volume 0 is `-80.0`; volume 100 is `0.0`.

- `volume_db_min` must be less than `volume_db_max` and both must sit inside
  Denon's `-80.0`…`+18.0` dB range. Anything else returns a named `unsupported`
  error (“unsafe volume mapping”) rather than clamping or guessing.
- Readback maps the other way and is compared with a tolerance of one step.

## Security boundary

- **No secrets.** This is unauthenticated HTTP on the house network. The device
  row carries no password or token, and `credentials_ref` is not resolved by
  this adapter. Nothing is discovered.
- **No arbitrary code.** The command is built from six fixed `cmd0` shapes. The
  only variable parts are a validated zone token, a URL-encoded input/mode name,
  a validated dB number and a 0–100 integer. There is no `eval`, shell, template
  expansion or open-ended verb.
- **No discovery or pairing.** The address is manual house data written through
  the authenticated Stage route. Nothing scans the network on scene recall.
- **Short, bounded requests.** One GET per capability plus at most one status
  GET, using the existing 1 s connect / 3 s inactivity timeouts.
- **No state write.** The adapter does not write settings or a store; it only
  makes the device request and reports what it read.

## What remains open

- Authentication and TLS, pairing/discovery and a per-model source catalogue;
  the same open list as `docs/stage-yamaha.md`.
- Other vendors: Pioneer ISCP, Sonos, smart TVs.
- Some models spell their zones and sources differently; `zone` and `input_map`
  are the honest overrides until a model catalogue exists.
