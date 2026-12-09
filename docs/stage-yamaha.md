# The Yamaha YXC network adapter

This note records the first vendor adapter behind Stage's `network` driver: a
Yamaha receiver or amp reached over YXC (Yamaha Extended Control), the
XML-over-HTTP API served at `/YamahaRemoteControl/ctrl`. It is the companion to
`docs/stage-network-driver.md` (the generic command map) and
`docs/stage-devices.md` (the registry and the closed driver contract).

## What landed

- `lib/JawnOS/Stage/Driver.pm` — `_yamaha_step`, the YXC body builders, the
  input table, the dB mapping and a small `Basic_Status` parser.
- `t/750-stage-yamaha.t` — its tests, with the outbound request helper localized
  so no test touches a real network.

A network device takes this path only when its `protocol` is `yamaha`,
case-insensitively. `protocol => 'http'` keeps the generic data-only `commands`
map unchanged. `driver` stays `network`; the result adds
`protocol => 'yamaha'` and `vendor => 'yamaha'`.

## The device record

```perl
{
  name          => 'living_room_receiver',
  room          => 'living_room',
  kind          => 'receiver',
  driver        => 'network',
  host          => 'server',
  protocol      => 'yamaha',
  address       => '192.0.2.10',      # host or http:// URL
  port          => 80,               # optional; 80 is the default
  zone          => 'Main_Zone',      # optional; Main_Zone is the default
  capabilities  => [ 'power', 'input', 'mute', 'volume', 'status', 'mode' ],
  input_map     => { hdmi1 => 'HDMI3' },   # optional override
  volume_db_min => -80,              # optional; default -80
  volume_db_max => 0,                # optional; default 0
  dsp           => 'receiver',       # optional; the receiver owns its mode
  presets       => { movie => 'Sci-Fi', action => 'Action' },  # with dsp receiver
}
```

`protocol`, `port`, `zone`, `input_map` and the two volume fields are not known
fields in `JawnOS::Stage::Devices`; they are preserved verbatim, like
`commands` and `headers`, so no store or schema change was needed.

- `address` is required. It may carry `http://` or be a bare host.
- `port` is appended only when the address has no port of its own.
- `zone` must be one XML-safe token (`[A-Za-z][A-Za-z0-9_]*`); `Main_Zone` is
  used when it is absent. An invalid zone is refused rather than escaped into
  an element name.
- `capabilities` is still checked first: an undeclared capability is refused
  before any request.

## Supported commands

| Capability | Value | YXC element | Sent as |
|---|---|---|---|
| `power` | `on` / `off` (`true`/`false`, `1`/`0`, `yes`/`no`, `standby`) | `Power_Control/Power` | `On` / `Standby` |
| `input` | a house input name | `Input/Input_Sel` | the YXC name |
| `mute` | `on` / `off` (same spellings as power) | `Volume/Mute` | `On` / `Off` |
| `volume` | an integer 0–100 | `Volume/Lvl/Val` + `Exp` | the dB value and the 0–100 position |
| `status` | any value, ignored | `Basic_Status` | a GET; nothing is written |
| `mode` | a receiver preset name (with `dsp => 'receiver'`) | `DSP/DSP_Program/Param` | the preset name |

A capability the adapter does not implement returns `ok => 0`,
`unsupported => 1` and a named error. `mode` is used by the receiver preset
adapter (`docs/stage-dsp.md`); the preset name is the device's own `presets`
value, never a house mode name. Tone, surround and tuner commands are still
not mapped.

## XML bodies

Every write is a POST to `http://<address>[:port]/YamahaRemoteControl/ctrl`
with `Content-Type: text/xml; charset=utf-8`. For `zone => 'Main_Zone'`:

```xml
<?xml version="1.0" encoding="utf-8"?>
<YAMAHA_AV cmd="PUT"><Main_Zone><Power_Control><Power>On</Power></Power_Control></Main_Zone></YAMAHA_AV>
```

```xml
<?xml version="1.0" encoding="utf-8"?>
<YAMAHA_AV cmd="PUT"><Main_Zone><Input><Input_Sel>HDMI1</Input_Sel></Input></Main_Zone></YAMAHA_AV>
```

```xml
<?xml version="1.0" encoding="utf-8"?>
<YAMAHA_AV cmd="PUT"><Main_Zone><Volume><Mute>On</Mute></Volume></Main_Zone></YAMAHA_AV>
```

```xml
<?xml version="1.0" encoding="utf-8"?>
<YAMAHA_AV cmd="PUT"><Main_Zone><Volume><Lvl><Val>-40.0</Val><Exp>50</Exp><Unit>dB</Unit></Lvl></Volume></Main_Zone></YAMAHA_AV>
```

```xml
<?xml version="1.0" encoding="utf-8"?>
<YAMAHA_AV cmd="PUT"><Main_Zone><DSP><DSP_Program><Param>Sci-Fi</Param></DSP_Program></DSP></Main_Zone></YAMAHA_AV>
```

A status read is a POST too, with a GET command:

```xml
<?xml version="1.0" encoding="utf-8"?>
<YAMAHA_AV cmd="GET"><Main_Zone><Basic_Status>GetParam</Basic_Status></Main_Zone></YAMAHA_AV>
```

The adapter uses the same `_http_request` helper as the generic path, so the
timeouts stay connect 1 s and inactivity 3 s. The helper now also returns the
answer body for the status parser.

## Input names

The built-in table is deliberately small. Keys are the house spelling (after
the driver's `_key`), so `HDMI 1` and `hdmi1` both reach `HDMI1`.

| House value | YXC name |
|---|---|
| `hdmi1` … `hdmi4` (and `hdmi_1` … `hdmi_4`) | `HDMI1` … `HDMI4` |
| `optical`, `optical1`, `opt`, `opt1` | `OPTICAL1` |
| `optical2`, `opt2` | `OPTICAL2` |
| `coaxial`, `coaxial1`, `coax`, `coax1` | `COAXIAL1` |
| `stream`, `streaming`, `net`, `network` | `NET` |
| `aux`, `av1` | `AV1` |
| `usb` | `USB` |
| `bluetooth` | `Bluetooth` |
| `tuner` | `TUNER` |
| `phono` | `PHONO` |

A device `input_map` wins over the table; its keys use the same house spelling
and its values are used as written (XML-escaped when placed in the body). An
input with neither a table entry nor an `input_map` entry returns a named
`unsupported` error that points at `input_map`. The adapter never guesses a
raw YXC name from an unknown house value.

`stream → NET` and `optical → OPTICAL1` are house conveniences, not facts about
a particular model; override them per device when the receiver names its inputs
differently.

## Volume mapping

The house volume is an integer 0–100. It maps linearly onto the configured dB
range:

```
dB  = volume_db_min + (volume_db_max - volume_db_min) * volume / 100
dB  = rounded to the nearest 0.5 dB        (YXC's Val step)
Exp = volume                              (the same 0–100 position)
```

With the defaults (`-80` to `0`), volume 50 is `Val = -40.0` and `Exp = 50`;
volume 0 is `-80.0`; volume 100 is `0.0`. A configured `-60` to `0` makes volume
25 `-45.0`.

- `Val` is the authoritative dB level in this adapter. `Exp` is sent as the
  same linear 0–100 position; it is not a claim that every Yamaha model uses
  that curve internally.
- `volume_db_min` must be less than `volume_db_max` and both must sit inside
  YXC's own `-80.0`…`+16.0` range. Anything else returns a named `unsupported`
  error (“unsafe volume mapping”) rather than clamping or guessing.
- A volume value that is not a whole number 0–100 fails with a named error and
  no request.

Readback maps the other way (`Val` back to 0–100, rounded) and is compared with
a tolerance of one step, because the 0.5 dB grid may not land exactly on the
requested percentage.

## Status and readback

After a state-setting write, the adapter sends one `Basic_Status` GET and
parses power, input, mute, volume and the DSP program with a small set of
element matches (no XML dependency):

- `<Power>` → `on` for `On`, `off` for `Standby`;
- `<Input_Sel>` → the raw YXC name;
- `<Mute>` → `on` / `off`;
- `<Lvl><Val>` → `volume_db`, plus `volume` in 0–100;
- `<DSP_Program><Param>` → the running DSP program (`dsp`).

A readable answer is included as `state` in the result. Each requested write is
then compared with the readback:

- all match → `assumed => 0`, and the speech says the state was read back;
- a value disagrees → `assumed => 1`, the state that was actually read is still
  reported, and the speech names the disagreement (for example
  `power is 'off', not 'on'`);
- the read fails or answers non-2xx → `assumed => 1`, no `state` is claimed, and
  the speech says the status read failed.

A step that names only `status` reads without writing: `ok => 1`,
`applied => 0`, `assumed => 0`, `read => 1`, and the parsed `state`. If that read
fails or the body is malformed (no `Power`, a non-numeric `Val`, an unknown
`Mute`), the step fails with the parse error; an unreadable answer is never
reported as a state.

The result keeps the generic network shape (`type`, `ok`, `applied`, `assumed`,
`skipped`, `device`, `capability`, `value`, `method`, `path`, `url`, `code`,
`status`, `capabilities`, `driver`) and adds `protocol`, `vendor`, `zone`,
optional `state`, and a `readback` hash (`ok`, optional `code` or `error`). The
`capabilities` entries also carry the YXC value that was sent.

## Named failures

`ok => 0` with a named error for: a missing device; an undeclared capability; a
missing address, an invalid address/port or an invalid zone; a malformed
`volume_db_min`/`volume_db_max` or an unsafe range; a volume outside 0–100; an
unknown power/mute value; an input with no safe mapping (`unsupported => 1`); a
capability the adapter does not implement (`unsupported => 1`); a non-2xx
answer (the status rides in `code`/`status`); a transport error; and a status
answer that cannot be parsed.

## Security boundary

- **No secrets.** YXC here is unauthenticated HTTP on the house network. The
  device row carries no password or token, and `credentials_ref` is not resolved
  by this adapter. Nothing is discovered.
- **No arbitrary code.** The body is built from five fixed YXC shapes. The only
  variable parts are a validated zone token, an XML-escaped input name, a
  validated dB number and a 0–100 integer. There is no `eval`, shell, template
  expansion or open-ended verb.
- **No discovery or pairing.** The address is manual house data written through
  the authenticated Stage route. Nothing scans SSDP/mDNS on scene recall.
- **Short, bounded requests.** One POST per capability plus at most one status
  GET, using the existing 1 s connect / 3 s inactivity timeouts.
- **No state write.** The adapter does not write settings or a store; it only
  makes the device request and reports what it read.

## What remains open

- Authentication and TLS: Yamaha's newer models and some network settings need
  a key or HTTPS. That needs a credentials route that resolves
  `credentials_ref` on the device's `host`, plus a certificate policy.
- Pairing/SSDP discovery and storing the address from Setup; discovery must
  never run on scene recall.
- Other vendors: Denon/Marantz, Pioneer ISCP, Sonos, smart TVs. The contract is
  ready for more adapters; the roadmap owns the order.
- Per-model input names: the built-in table is a convenience, not a catalogue.
  `input_map` is the honest override until a model-specific catalogue exists.
- `Exp` semantics: this adapter sends the linear 0–100 position alongside
  `Val`. If a model is found to weight `Exp` differently, the mapping should be
  made explicit per device rather than assumed.
