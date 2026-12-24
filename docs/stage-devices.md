# Stage devices, the IR and sound drivers and the scene alias index

This note documents the Stage device registry, the two real drivers in this
slice (IR and sound) and the scene alias/referent index. It is the companion to
`docs/stage-roadmap.md` sections 3.2–3.5, 5, 10.1, 10.4, 10.6 and 16; the
roadmap remains the design, and this file records what is built.

## What landed

- `lib/JawnOS/Stage/Devices.pm` — the table-backed device registry.
- `lib/JawnOS/Stage/Driver.pm` — the closed driver contract, the IR driver and
  the first receiver/engine driver (`sound`).
- `lib/JawnOS/Stage/Dsp.pm` — the compiled mode → engine master-rack plan.
- `lib/JawnOS/Stage/Codes.pm` — the online remote-code catalogue, the IRDB
  CSV/LIRC XML parsers, the `stage_code_source`/`stage_remote_code` store, the
  brand lookup and the paste path.
- `lib/JawnOS/Stage/Alias.pm` — the deterministic scene alias/referent index.
- `GET /manager/stage/devices`, `POST /manager/stage/device`,
  `POST /manager/stage/device/command` and `POST /manager/stage/delete`, with the
  page listing devices.
- `GET /manager/stage/ir`, `POST /manager/stage/ir/{learn,save,send,delete}`,
  `GET /manager/stage/ir/codes`, `POST /manager/stage/ir/codes/{import,refresh,paste,setup}`,
  with the Remote pill's right-hand handset, online code library and Pico learn bench.
- `t/744-stage-devices.t`, `t/745-stage-alias.t`, `t/747-stage-engine-driver.t`,
  `t/751-stage-dsp.t`, `t/752-stage-dsp-arming.t`, `t/774-stage-codes.t` and
  `t/775-stage-relay.t`.

`docs/stage-dsp.md` is the companion for the mode/DSP mapping and the ownership
rule.

## The device record

A device is one controllable thing, with a driver and a closed capability
vocabulary. The stored shape is:

```
{
  uuid, name, room, kind, driver, host, address, credentials_ref,
  capabilities => [ ... ],
  dsp          => 'none' | 'engine' | 'receiver',
  pin          => 0..29,             # a pin/relay/light output
  component    => 'relay' | 'led' | 'servo',
  presets      => { mode => receiver preset },
  state        => { ... },
  state_scope  => 'host' | 'house',
  position
}
```

| Field | Meaning |
|---|---|
| `name` | The stored key, in the house spelling (`living_room_tv`). |
| `uuid` | Optional stable identity. It rides in the payload and is preserved. |
| `room` | The place the device belongs to, as a key (`living_room`). |
| `kind` | A label from the closed list: `receiver`, `tv`, `screen`, `amp`, `speaker`, `lights`, `player`, `ir-blaster`, `relay`, `dmx-node`, `heat-pump`. |
| `driver` | How to talk to it: `ir`, `sound`, `pin`, `relay`, `pwm`, `network`, `music`, `video`, `light`, `cec`. `ir`, `sound`, `network` (generic HTTP or Yamaha YXC), `video` and the digital `pin`/`relay`/`light` path are implemented; `pwm`, `music` and `cec` are not. |
| `host` | The machine or board that executes the driver. |
| `address` | The device's address on that host; for the IR driver it is the board's chip id unless `chip_id` is given. For the sound driver it is the Sound output id (or the input id when `sound_kind` is `input`). |
| `sound_kind` | The sound driver's side of the machine's audio: `output` (the default, an output sink) or `input` (a source). |
| `dsp` | Who owns a mode's DSP: `none` (the default, record-only), `engine` (the JawnOS audio engine's master rack, through `JawnOS::Stage::Dsp`), or `receiver` (the device's own preset name, sent through the network driver). |
| `pin` | A `pin`/`relay`/`light` device's board pin, a whole number from 0 to 29. |
| `component` | What the pin switches: `relay` (the default for `pin`/`relay`), `led` (the default for `light`), or `servo`. |
| `presets` | A `dsp => 'receiver'` device's `{ house mode => receiver preset }` map. |
| `credentials_ref` | A reference only. The secret lives in Security/`.secrets`, never in this record. |
| `capabilities` | The closed vocabulary a scene may use (`power`, `input`, `volume`, …). A scene that names an undeclared capability is refused by the driver. |
| `state` | The last known live state, when a driver reports one. |
| `state_scope` | `host` or `house`: whose state this is. Defaults to `host`. |
| `position` | Display order within its room. |

A device may carry driver-specific fields. This slice uses:

- `remotes` — the IR driver's `{ capability => learned remote name }` map, and
  the Remote pill's `{ handset key => stored remote name }` map (they share
  `power`/`input`/`volume`; a heat pump adds `mode`, `fan`, `temp_up`,
  `swing`). Values keep their captured spelling.
- `brand` — the maker the Remote pill prints on the handset (for example
  `Toshiba`, `Polaroid`); kept verbatim.
- `skin` — the handset face: `tv`, `stereo` or `heatpump`; absent means infer it
  from `kind`.
- `remote` — one default learned remote for every capability.
- `edt` — the board app that owns the learned remote; defaults to
  `microcontroller`.
- `chip_id` — the board chip; falls back to `address`.
- `relay_host` — a peer whose BLE bridge holds a watch when it is paired there
  (`Phone`); the sender tries the direct address first, then this peer.
- `sound_kind` — the sound driver's `output` (default) or `input`; validated and
  normalized when the device is saved.
- `dsp` — `none` (the default), `engine`, or `receiver`; validated and
  normalized when the device is saved. `engine` opts the device into the
  mode/DSP mapping in `docs/stage-dsp.md`; `receiver` maps the mode to its own
  `presets` entry for the network driver.
- `pin` — the board pin (0..29) for a `pin`/`relay`/`light` device.
- `component` — `relay`, `led` or `servo`; the board component the pin drives.
- `presets` — a `dsp => 'receiver'` device's `{ mode => preset }` map. Keys use
  the house spelling; values keep the receiver's own spelling.

Unknown fields on a new device are kept, so a later driver or table migration
does not need a store change. The network driver's `protocol`, `commands` and
`headers` are the current example: they are not validated here, and the payload
round-trips them exactly.

## The table-backed store

Definitions are house-wide, in the `stage_device` table:

```
stage_device(uuid, name, room, kind, driver, payload, position,
             version, updated, server_time, ost)
```

The scalar columns carry the indexed keys (`name`, `room`, `kind`, `driver`), the
stored order, and the `version`/`updated` pair. `payload` is the device hash minus
those columns, so every field this slice does not know — `remotes`, `edt`,
`chip_id`, `sound_kind`, and a later driver's `protocol`/`commands`/`headers` —
survives a save and a read untouched. `uuid`/`server_time`/`ost` are storage; a
caller-supplied `uuid` stays in the payload exactly as it was saved.

The public API is unchanged:

```perl
my $list = JawnOS::Stage::Devices::stage_device_list();       # arrayref
my $row  = JawnOS::Stage::Devices::stage_device_get($name, $room);  # hashref or undef
my $save = JawnOS::Stage::Devices::stage_device_save($device);      # { ok, device, count } or { ok => 0, error }
my $gone = JawnOS::Stage::Devices::stage_device_delete({ name => $name });  # or { uuid => ... }
```

`stage_device_save` validates and normalizes the known fields:

- a name is required;
- `kind` and `driver` must be in their closed lists;
- room and capability names use the house spelling;
- capabilities are de-duplicated;
- `state` must be an object;
- `state_scope` must be `host` or `house`;
- `position` must be a number;
- `sound_kind` must be `output`/`input` (its Sound spellings are normalized);
- `dsp` must be `none`, `engine` or `receiver`; `receiver` requires a
  `network` driver and a non-empty `presets` map;
- `pin` must be a whole number from 0 to 29;
- `component` must be `relay`, `led` or `servo`;
- `presets` must be an object of mode → preset names;
- `remotes` must be an object, and its values keep their captured spelling.

A partial save keeps the fields it does not name, the same rule the scene store
uses. A new device starts at version 1 and each save increments it. A save that
names a `version` the stored row has left is refused without writing
(`{ ok => 0, stale => 1, error, version, device }`); a save that omits `version`
keeps the old last-writer-wins behaviour. There is no seed and no fake hardware:
an empty registry is valid, and the page says `No devices yet`.

The old settings row (`app => 'stage', setting => 'stage_device', device => 'all'`)
is read once when the table is empty and never deleted, so a peer on the previous
build keeps working. The table is authoritative afterwards, and the backfill
skips a name a tombstone holds, so a deleted device is not imported back.

The table is added to `database/schema.sql` and the idempotent migration list;
it carries `server_time`, so the ordinary sync rail discovers it with no separate
list. `JawnOS::Stage::Devices` also creates it lazily so a worker can use the
store before the boot migration.

## Delete and tombstones

`stage_device_delete({ name => ... , room => ... })` (or `{ uuid => ... }`) finds
the row, writes a durable `single` tombstone into `sync_log`
(`tbl => 'stage_device'`, `app => 'stage'`, the row uuid and the stored name in
`additional`) and then removes the row. The merge in `Manager::Part17` drops any
incoming row whose uuid a `single` tombstone names, so a peer cannot hand the
device back; a local-only delete would return on the next pull. The result is
`{ ok => 1, deleted => 1, table, uuid, name, count }`.

- A second delete finds no row but the tombstone and answers
  `{ ok => 1, deleted => 0, already => 1, ... }`; it is not an error and writes no
  second tombstone. An unknown device with no tombstone is an error.
- A read also skips a stored row whose uuid is tombstoned.
- A device row saved before the uuid column was written has no identity to
  tombstone. The delete gives it one (and persists it) before writing the
  tombstone, so the peer's merge can match it.
- There is no seed: the row is the only identity, so no seed rule applies.
- `POST /manager/stage/delete` with `kind => 'device'` reaches the same function.

The cross-version caveat matches `docs/stage-tables.md`: the tombstone uuid only
matches a peer's copy when both machines hold the same uuid, and tombstones are
kept until every known peer has confirmed reading past them.

## The driver contract

`JawnOS::Stage::Driver::stage_apply_step($c, $step, $opts)` is the stable entry
point the resolver calls from the runner. A step names a device and a
capability, never a protocol:

```perl
{
  type   => 'device' | 'ir' | 'pin',
  device => 'living_room_tv',
  set    => { power => 'on' },
}
```

`$opts` may carry `room` to narrow the device lookup.

The driver:

1. looks the device up by name and optional room;
2. refuses a step type it does not own;
3. dispatches on the device's `driver` — `ir`, `sound`, `network`, `pin`, `relay`,
   `light`, or `unsupported` for any other driver;
4. verifies every named capability is declared by the device.

### The IR driver

The IR path maps the capability to a learned remote:

- `remotes->{capability}` first (`power`);
- then `remotes->{capability_value}` (`input_hdmi1`);
- then the `ir` capability's own value;
- then the device's `remote` default;

and sends it through
`subs::remote_send({ edt => ..., chip_id => ..., name => ... })`. The Remote
pill reads the same `remotes` map to decide which handset key is live and which
stored name it sends, so a device's `Polaroid Power` code lights the `Power`
key.

A watch (`host` naming a watch, or an `ir-blaster` kind) is different: its
`address` is the LAN host and `port` the relay (3000 by default), its `edt`
defaults to `watch`, and the driver hands `address`/`port` to `remote_send()`,
which dials the watch's `GET /relay`. A Pico keeps its `address` as the board
chip id and stays on the socket road; handing that `address` as a target would
be a promise the board cannot keep.

The Remote pill can name a remote on a blaster even though it has no receiver.
Two writes reach `POST /manager/stage/ir/save`: the raw form saves a pasted
comma-separated microsecond sequence unchanged, and the NEC form takes an
address and command from a manufacturer's code chart (`bits` defaults to 32,
`repeats` to 1). For NEC the backend builds the same frame the firmware's
`jw_ir_nec_code` / `jw_ir_push_nec` send: a 9000/4500 leader, `bits` LSB-first
with a 560 mark and a 1690 or 560 space, a 560 trailing mark, and a 40000 us gap
before each repeat frame (9000/2250/560). Both paths store an ordinary named
remote, so a send replays either one unchanged and the watch's one emitter pin
is forced on save the same way.

A successful send returns:

```perl
{
  type => 'device', step_type => $step_type,
  ok => 1, applied => 1, assumed => 1, skipped => 0,
  device => 'living_room_tv',
  capability => 'power', value => 'on', remote => 'TV Power',
  capabilities => [ { capability, value, remote } ],
  driver => 'ir', host => ..., chip_id => ...,
  speech => "sent 'TV Power' to 'living_room_tv' (one-way, so assumed)",
}
```

IR is one-way. `applied => 1` means the board accepted the send;
`assumed => 1` means the device's state was not read back. The driver never
claims the device reached the requested state.

A missing device, an undeclared capability, a capability with no learned
remote, a device with no board chip, a send the board did not confirm (`sent`
false), or an unsupported driver returns `ok => 0` with a named error. The
result also carries the step type, the device, the capability and any remotes
already sent.

### The code store, the brand lookup and the relay

`JawnOS::Stage::Codes` is the Remote pill's code library, backed by two real
tables (both in `database/schema.sql` and the migration list):

| Table | Holds |
|---|---|
| `stage_code_source` | one public code file per brand/kind/model (`source`, `url`, `note`) |
| `stage_remote_code` | the parsed NEC buttons for a source (`button`, `label`, `address`, `command`, `seq`) |

Two curated sources are seeded on first use: the Toshiba TV set from IRDB
(`codes/Toshiba/TV/64,-1.csv`, NEC address 64) and the Polaroid DVP-1000 set
from LIRC (`polaroid/DVP-1000.xml`, NEC address 32). The catalogue itself is not
fixed to them:

- `stage_code_search($query, $kind)` searches the store by brand, model, button
  or kind, so a heat pump, an AC, a fan or a projector is a row like any other.
- `stage_code_refresh($brand)` reads the public LIRC and IRDB tree directories
  for that brand and records every model file it finds (IRDB's kind directory
  becomes the type; LIRC's brand directory becomes `remote`). A brand the
  catalogue has never seen becomes searchable after one lookup.
- `stage_code_paste($data)` takes a pasted LIRC XML or IRDB CSV file, parses it
  with the same parsers and stores it as an ordinary source. This is the path
  for a code set no tree carries, and it works offline.
- `stage_code_source($key)` returns a source's buttons from the store when they
  are already there, otherwise reads its URL once, parses and stores them. The
  page asks for a source row (uuid or curated id), never a URL, so a request
  cannot aim the house's HTTP client at another host. A failed fetch or an empty
  parse is a named error with no buttons.
- `stage_code_skin($kind)` chooses the handset face from the source kind: TV,
  projector or display -> `tv`; AC, heat pump, dehumidifier, climate or fan ->
  `heatpump`; stereo, audio, amp or receiver -> `stereo`.
- `stage_code_setup($data)` is the one-press path: the source's probable buttons
  (the canonical set the handset draws), imported under a brand namespace
  (`Toshiba Power`, `Sony Volume Up`) so two brands share one emitter, and the
  device's `brand`, `skin` and merged `remotes` map saved through the device
  store. The response carries `added`, `buttons`, `map`, `saved` and `errors`.

An IRDB row is `functionname,protocol,device,subdevice,function`; a LIRC
`<code>` carries `<decoding protocol="NEC" device=".." subdevice=".."
obc="..">`. Both parsers keep NEC and Sony SIRC rows (Sony12/15/20), use `device`
(and a non-negative `subdevice`) as the address and `function`/`obc` as the
command, and map the source's own button names onto the handset's names (`POWER`/`KEY_POWER` →
`Power`, `VOLUME +`/`KEY_VOLUMEUP` → `Volume Up`, `ENTER` → `OK`, `EXIT` →
`Back`, the cursor codes → `Up`/`Down`/`Left`/`Right`, digits unchanged). The
climate aliases cover `TEMP +`/`TEMP -` → `Temp Up`/`Temp Down`, `FAN SPEED` →
`Fan`, `HUMIDITY +`/`-` → `Humidity Up`/`Humidity Down`, `SWING V` → `Swing`,
`TIMER`, `TURBO`, `ECO` and `SLEEP`; `auto`/`heat`/`cool`/`dry` are modes, not
the cycle key. A button with no canonical match keeps a readable label and is
still importable from the endpoint list. A Sony row builds the SIRC raw frame (a
2400/600 leader, the 7- or 8-bit command LSB first, 5 device bits, then the
extended bits of a 15/20-bit frame; 600 us for 0, 1200 us for 1) and stores it as
the button's `seq`; the import uses that sequence instead of a NEC frame. The
source is 40 kHz and the send path asks the watch for 38 kHz, which the Sony band
accepts.

`POST /manager/stage/ir/codes/import` takes an endpoint, a source key and an
optional comma-separated `names` list (empty means the whole source) and saves
each button as an ordinary named remote, under the source's own (canonical)
names. `POST /manager/stage/ir/codes/setup` is the device-aware variant: it
imports the probable set under a brand namespace and saves the device's
`brand`/`skin`/`remotes`, so the same emitter can hold a Toshiba and a Sony set
without one overwriting the other. The NEC sequence is built by
`JawnOS::Stage::Remote::stage_ir_nec_seq`, the same frame the watch firmware
sends, so a library code, a typed code-chart value and a learned capture all
replay through the same send path. The endpoint must be a configured blaster:
an unconfigured watch is refused with its address/chip-id reason rather than
storing a remote it cannot send.

A watch is not always reachable on the LAN (it naps with its WiFi and web
server down), so the send also has a Bluetooth road. `remote_send` tries the
direct `address`/`port` first, then hands one BLE relay envelope with the
watch's `ir` message to this machine's own bridge when it is bridge-capable and
may serve the watch — the phone the watch is paired to need not name itself in
`relay_host`, because `remote_machine_lister()` never carries a self row. If
this machine cannot serve the chip, it posts the same envelope to each host
named in `relay_host` (in order) on that peer's `/manager/ble/relay`. The watch
unwraps the envelope and emits on GPIO 2; a relay the bridge accepted is
`sent` (the watch heard the bridge, so the step stays assumed). The peer must
be the machine the watch is paired to (its homebase); another machine's bridge
refuses the envelope. Resolve the named host by calling the Manager resolver,
never by testing `defined &...`: the manager and domain packages are lazy
loaders, so those subs stay undefined until something calls them, and a
`defined &` guard silently skips every relay. The Remote pill's send response
also carries a read-only `preflight` (the stored address, the last Bluetooth
sighting and its age, the bridge's availability and the named homebase), so a
failure names the stale road instead of only "the watch did not answer".

The Remote pill's Learn search is the blaster's version of the Pico bench. It
steps a short list of common Power codes — the code store's matching Power rows
first, then a built-in set (the Polaroid TV raw code and common NEC power
addresses) — sending each through `remote_send_seq`, which takes a sequence
without a store row. The page shows the candidate, and the person presses
That worked when the device answers; that candidate is saved as the remote
(under the name the device's Power key already maps). Nothing is stored during
the search.

The Pico verify pairs a receiver with a blaster: `POST /manager/stage/ir/verify`
starts the receiver's learn window, sends the selected stored remote through the
blaster, and, when the capture arrives, compares the captured sequence to the
sent one (`stage_ir_seq_match`, 20% or 150 us per leg, one outlier allowed). The
finish phase deletes the capture, so a verify leaves no pending remote. It is
the check for "the LED flashes but the device does not answer": if the Pico
hears the watch, the emitter is good; if not, the fault is aim, range or the
LED.

The Pico bench is the complement for a code no source carries. A receiver
endpoint (`irrx` pins from the board's operator door or pins report) starts a
learn window through `/manager/stage/ir/learn`; the board captures the burst and
POSTs it to `/watch/ir`, which stores it as a pending remote. The page polls the
endpoint list for the new pending name, asks for a name, and calls
`/manager/stage/ir/save` with `from` naming the pending entry; the save keeps the
captured sequence and drops the pending name. A blaster cannot learn, so it
keeps the raw-sequence and NEC forms.

The handset itself is a right-hand remote: a forearm and a watch are drawn
behind it, the keys are the canonical names above, and a key is enabled only
when its remote is stored on the selected emitter. The emitter defaults to a
configured watch, then to any configured blaster; the watch is the wrist that
sends the IR.

### The sound driver

A `sound` device is a receiver, amp or speaker the machine's own audio stack can
address. Its `address` is the Sound output id; `sound_kind` is `output` (the
default) or `input`. The driver is a thin adapter over the Sound app's routes,
not a second mixer:

| Capability | Applied through | Result |
|---|---|---|
| `volume` (0–100) | `subs::sound_set($sound_kind, $address, $volume)` | `applied => 1`, `assumed => 0` |
| `mute` (`on`/`off`) | `subs::sound_mute($sound_kind, $address, $value)` | `applied => 1`, `assumed => 0` |
| `mode`, `dsp => 'none'` | recorded only | `ok => 1`, `applied => 0`, `skipped => 1` |
| `mode`, `dsp => 'engine'` | `JawnOS::Stage::Dsp` → `audio_engine_param(undef, $name, $value, 'master')` | `applied => 1` when every knob is accepted, `armed => 1` always |

A successful write returns the device, capability, value, `sound_kind`,
`address`, the per-capability list and a speech line. It is two-way in the sense
that Sound answered; the driver still does not read the sink back to verify the
level.

A mode is **recorded by default**. A device that declares `dsp => 'engine'`
opts into the JawnOS audio engine's master rack instead: the driver builds a plan
with `JawnOS::Stage::Dsp::stage_mode_dsp` from the effective mode and the
runner's resolved `values`, then writes each control through
`audio_engine_param(undef, $name, $value, 'master')`. The mapping table, the
night overlay and the engine availability/refusal rules are in
`docs/stage-dsp.md`. An engine that is not running, or that refuses a knob, makes
the step a `skipped` answer with the engine's reason — never a claimed DSP
change. `power`, `input` and any other capability the sound driver does not
implement return `ok => 0` with `unsupported => 1` and the capability named.

The runner passes `values` and `resolved_mode` in the driver's `$opts`, so a
night overlay's `drc => 'compressed'` reaches the plan even though the effective
mode name is still `action`. A sound device without `dsp` (or with
`dsp => 'none'`) is unchanged: the mode is recorded, not applied.

A `dsp => 'engine'` mode step also writes a per-machine **pending plan**
(`app => 'stage', setting => 'stage_dsp_plan', device => <machine>`) on every
recall, live engine or not. The result reports `armed => 1` when that row was
written; `applied => 1` stays reserved for a live engine that accepted every
knob. An unavailable or refusing engine is `skipped => 1` with a speech line
saying the mode is armed for the next playback. The next Music/Studio transport
reads the row and merges it into its master rack
(`docs/stage-dsp.md` § *Arming the next transport*). A record-only device reads
and writes no plan.

A missing device, an undeclared capability, a `volume`/`mute` step with no
`address`, or a Sound writer that refuses (or dies) returns `ok => 0` with the
Sound error named.

A device's `volume` is that device's own level. The house level (`sound`,
`quiet`, `mute`, `silence`) is separate: it belongs to Silence and goes through
`sound_house_level_write`, never through this driver. The runner's policy gate
still decides whether a sound step runs at all.

The store is the table-backed `stage_device` collection; the sound driver does
not add a table of its own.

The IR, Sound, HTTP `network`, `video` and digital `pin`/`relay`/`light`
drivers are implemented; the network command map is documented in
`docs/stage-network-driver.md`, and the Yamaha YXC adapter in
`docs/stage-yamaha.md`. A `dsp => 'receiver'` device uses its own `presets` map
on that path (`docs/stage-dsp.md`). PWM, other vendor adapters, DMX and lighting
deliberately return unsupported in this slice.

### The video driver

A `video` device is the JawnOS picture on a screen, not the panel's power or
input: those stay IR and a separate device. Its `screen` capability takes
`on`/`off` (also `true`/`false`/`1`/`0`), and a declared `cap` capability takes
`auto`, `high`, `medium`, `low` or `lowest`; a step that names only one keeps
the other at its stored value. The step writes Music's own per-screen map
(`settings` `app=music`, `setting=mvo`) for the device's `host` — `me` when the
host is this machine, otherwise every alias Music's reader checks (`uuid`,
`fqdn || ip`, `ip`, `hostname`), preserving the other screens. The value is the
same `on`/`off` string or `{ on, cap }` object the Audio drawer writes, so the
Remote video toggle and a scene agree. The step is reported `armed`, not
`applied`: the map is the intent the engine reads, and nothing here can prove
the panel lit. An unknown host is a named refusal, and a device with no `screen`
capability keeps the closed-driver refusal. The peer lookup accepts the domain
lister's `Mojo::Collection` (a blessed arrayref) as well as a plain list; the
first live run refused `Table` until that was fixed (`v0.1.5058`).

### The pin/relay/light driver

A `pin`, `relay` or `light` device is one digital output on an embedded board.
The board owns the wire; Stage only says which pin and what state:

| Field | Meaning |
|---|---|
| `pin` | The board's 0..29 pin number. |
| `component` | `relay` (default for `pin`/`relay`), `led` (default for `light`), or `servo`. |
| `chip_id` | The board chip; falls back to `address`. |
| `edt` | The board app; defaults to `microcontroller`. |

The step says `on`, `off`, `1`, `0`, or `toggle`; `toggle` inverts the device's
last reported `state`. The driver calls `subs::embedded_toggle` with the
`stage` toggle ledger, the pin, the chip and the component. The send is
asynchronous, so a successful call is `applied => 1` and `assumed => 1`: the
board's own state is the confirmation, not this reply. The result carries the
pin, component, chip and intended state.

A missing pin, a device with no chip, an unknown component, an undeclared
capability or an unreadable value returns `ok => 0` with a named error. `pwm`
(fades) and DMX are not this driver.

## The scene alias/referent index

`lib/JawnOS/Stage/Alias.pm` reads `JawnOS::Stage::Store::stage_scene_list()` and
never writes. The index is deterministic and in stored order:

```perl
my $index = JawnOS::Stage::Alias::stage_scene_alias_list();
# [ { name, room, aliases => [...], order, scene => <the scene hash> }, ... ]

my $match = JawnOS::Stage::Alias::stage_scene_resolve($name, $room);
# { scene => <the scene hash>, reason => 'exact'|'alias'|'words'|'substring',
#   name => ..., room => ..., aliases => [...] }
# or undef
```

Matching order:

1. the stored scene name, after the house's normalization, narrowed by the room
   when one is given;
2. one of the scene's explicit `aliases` (or single `alias`);
3. the words in the name, aliases or room;
4. a short substring of the name or a known alias.

Examples with the stored scenes:

| Asked | Reaches | Reason |
|---|---|---|
| `watch_movie` / `Watch Movie` | `watch_movie` | exact |
| `watch tv` (when saved as an alias) | `watch_movie` | alias |
| `the kitchen` | `music_in_the_kitchen` | words (its room/name token) |
| `watch tv` (without an alias) | `watch_movie` | words (`watch`) |
| `mov` | `watch_movie` | substring |

A room named `the living room` matches a stored `living_room`. A scene name in
the wrong room does not match. No match returns undef, so the caller can keep the
name it was given; a scene is never invented.

The run action `POST /manager/stage/run` resolves the alias before calling
`JawnOS::Stage::Runner::stage_run_scene` and passes the scene hash when one
matches. An exact match is passed the same way; a non-exact match adds an
`alias` note to the JSON result (`reason`, `name`, `room`). The scene list route
`GET /manager/stage/scenes` exposes the alias index alongside the scenes, modes
and runs.

## Routes, page and access

| Route | Method | Purpose |
|---|---|---|
| `/manager/stage/devices` | GET | the stored device registry |
| `/manager/stage/device` | POST | create/update one device (`device` is a JSON object) |
| `/manager/stage/device/command` | POST | one capability write (`device`, optional `room`, `capability`, `value`) |
| `/manager/stage/delete` | POST | delete one record (`kind` = `scene`/`mode`/`device`/`run`, `name` or `uuid`, optional `room`; a run is uuid-only and this machine's) |
| `/manager/stage/ir` | GET | the IR endpoints, their pins, reachability and stored remotes |
| `/manager/stage/ir/learn` | POST | start a Pico learn window (`endpoint`, `pin`, `ms`) |
| `/manager/stage/ir/save` | POST | name a capture or save a raw/NEC code (`endpoint`, `name`, `seq` or `protocol=NEC`/`address`/`command`/`bits`/`repeats`, optional `from`) |
| `/manager/stage/ir/send` | POST | replay one named remote through a blaster (`endpoint`, `name`) |
| `/manager/stage/ir/delete` | POST | remove one named remote (`endpoint`, `name`) |
| `/manager/stage/ir/codes` | GET | the online catalogue, or one source's parsed buttons (`source`) |
| `/manager/stage/ir/codes/import` | POST | save chosen library buttons on a blaster (`endpoint`, `source`, optional `names`) |
| `/manager/stage/ir/codes/refresh` | POST | record the public tree's model files for one brand (`brand`) |
| `/manager/stage/ir/codes/paste` | POST | store a pasted LIRC XML/IRDB CSV file (`brand`, `kind`, `model`, `source`, `text`) |
| `/manager/stage/ir/codes/setup` | POST | import a source's probable buttons under a brand namespace and save the device's brand/skin/remotes (`endpoint`, `source`, optional `device`, `names`) |

The page lists each stored device's name, room, kind and capabilities, with
Edit, Command and Delete controls, and says `No devices yet` when the registry is
empty. It also lists the stored scenes with Run, Edit and Delete. The scene
editor builds a scene from a name, room, kind, mode, modes, params and ordered
steps; the device editor writes the basic fields and puts driver-specific data
(IR `remotes`/`edt`/`chip_id`, network `protocol`/`commands`, DSP fields) in a
JSON object. Saves post to the routes above; Command posts one capability.

Every `/manager/stage/...` path is classified under the existing `stage`
permission by the first-segment map in `lib/JawnOS/Domain/Access.pm`, so no new
access row was needed.

## Deliberately not built

- Other vendor network receiver adapters (Pioneer/Denon/Sonos/smart TV),
  pairing and discovery. The generic HTTP command map, the Yamaha YXC adapter
  and the receiver preset adapter have landed; their device fields are
  documented in `docs/stage-network-driver.md`, `docs/stage-yamaha.md` and
  `docs/stage-dsp.md`.
- PWM output (a light fade or a servo ramp) and the cue/fade layer; the
digital pin/relay/light path is in the tree.
- DMX/Art-Net/sACN and the lighting engine.
- Credentials storage in the device record; only `credentials_ref` is kept.
- Any runtime Prolog/Datalog. The alias index and the drivers are plain,
  deterministic Perl; the canonical decision is
  `docs/affect-roadmap.md` and `docs/stage-roadmap.md` 10.7.

## Next step

`stage_apply_step` applies a resolved device volume and mute through Sound,
sends a configured HTTP command or drives the Yamaha YXC adapter, switches a
board pin or relay, and maps a mode either to the engine's master rack
(`dsp => 'engine'`) or to the receiver's own preset (`dsp => 'receiver'`). The
first device records are the Polaroid and Toshiba TVs (IR first, the generic HTTP
network driver when a set answers), then the peer-hosted endpoints named by host
(`docs/stage-roadmap.md` §2.3). The Remote pill's code store and the Pico learn
bench fill the watch's named remotes; the `toshiba_tv` row is configured with
the watch id/address and the `Phone, Laptop, Table` relay hosts, and 45 Toshiba
codes are imported. The live BLE link is proven (2026-12-10): the watch is
paired to the Laptop, the direct LAN address is still not routable from the lab
box, and the signed relay to the Laptop's bridge delivered `Polaroid Power` (the
watch answered `ir_result ok:1`, 34 symbols at 38 kHz). The first checks failed
because the Laptop's peer roster had been torn by a crash (its `dev` and `Phone`
rows held a sync payload's bytes), so its bridge refused the signed request; the
database was rebuilt with `.recover` and the two rows repaired. The Polaroid's `video`
driver is in the tree (`v0.1.5035`/`v0.1.5038`): a `screen` step arms the named host's
`mvo` entry (and a declared quality cap) and is reported as armed, not applied; power and
input stay IR. The Remote pill's handset is drawn as a moulded television remote
(`v0.1.5033`). The per-device remote set is in (`v0.1.5059`): `brand`,
`skin` and a `remotes` map light the handset from the device's own stored
names, and the live `watch_polaroid` scene runs — `polaroid_ir` power
(`assumed`, `Polaroid Power`) then `polaroid_tv` screen (`armed`), with the
Table's `mvo` aliases on and the watch acking `ir_result ok:1` (2026-12-10).
A live "Set up remote" of the Toshiba TV source on the watch imported 24 probable
buttons as `Toshiba Power`, `Toshiba Volume Up` and so on, leaving the older
`Power` and `Polaroid Power` in place (2026-12-10). The same setup of a Sony TV
source imported 26 buttons as `Sony Power`, `Sony Volume Up`, `Sony Channel Up`
and so on; its stored frame is `SIRC`/12 bits (`2400,600,...`), and the watch
holds 96 remotes with the Sony, Toshiba and Polaroid sets side by side. Samsung32
is in (2026-12-24): the IRDB/LIRC parsers build its 32-bit 4500/4500 frame (the
device, second address, command and its complement), the import stores it, and
the manual save path builds it from a device/address and command
(`docs/stage-samsung32.md`, `t/stage-samsung32.t`). AC, RC5/RC6 and other
non-NEC sets still need the Pico learn bench or another protocol slice.
The next engine-shaped changes are PWM/light cues and another vendor adapter
behind the same contract. The `stage_device` table and its delete/tombstone path have landed; the alias
index and the IR driver do not need to move.
