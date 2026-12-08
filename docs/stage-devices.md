# Stage devices, the IR driver and the scene alias index

This note documents the first Stage device registry, the one real driver in this
slice (IR) and the scene alias/referent index. It is the companion to
`docs/stage-roadmap.md` sections 3.2–3.5, 5, 10.1, 10.4, 10.6 and 16; the
roadmap remains the design, and this file records what is built.

## What landed

- `lib/JawnOS/Stage/Devices.pm` — the settings-backed device registry.
- `lib/JawnOS/Stage/Driver.pm` — the closed driver contract and the IR driver.
- `lib/JawnOS/Stage/Alias.pm` — the deterministic scene alias/referent index.
- `GET /manager/stage/devices`, `POST /manager/stage/device` and
  `POST /manager/stage/device/command`, with the page listing devices.
- `t/744-stage-devices.t` and `t/745-stage-alias.t`.

## The device record

A device is one controllable thing, with a driver and a closed capability
vocabulary. The stored shape is:

```
{
  uuid, name, room, kind, driver, host, address, credentials_ref,
  capabilities => [ ... ],
  state        => { ... },
  state_scope  => 'host' | 'house',
  position
}
```

| Field | Meaning |
|---|---|
| `name` | The stored key, in the house spelling (`living_room_tv`). |
| `uuid` | Optional stable identity for a later table migration. |
| `room` | The place the device belongs to, as a key (`living_room`). |
| `kind` | A label from the closed list: `receiver`, `tv`, `screen`, `amp`, `lights`, `player`, `ir-blaster`, `relay`, `dmx-node`. |
| `driver` | How to talk to it: `ir`, `pin`, `relay`, `pwm`, `network`, `music`, `video`, `light`, `cec`. Only `ir` is implemented in this slice. |
| `host` | The machine or board that executes the driver. |
| `address` | The device's address on that host; for the IR driver it is the board's chip id unless `chip_id` is given. |
| `credentials_ref` | A reference only. The secret lives in Security/`.secrets`, never in this record. |
| `capabilities` | The closed vocabulary a scene may use (`power`, `input`, `volume`, …). A scene that names an undeclared capability is refused by the driver. |
| `state` | The last known live state, when a driver reports one. |
| `state_scope` | `host` or `house`: whose state this is. Defaults to `host`. |
| `position` | Display order within its room. |

A device may carry driver-specific fields. This slice uses:

- `remotes` — the IR driver's `{ capability => learned remote name }` map.
- `remote` — one default learned remote for every capability.
- `edt` — the board app that owns the learned remote; defaults to
  `microcontroller`.
- `chip_id` — the board chip; falls back to `address`.

Unknown fields on a new device are kept, so a later driver or table migration
does not need a store change.

## The settings-backed store

Definitions are house-wide, on the same settings table the scene store uses:

```
app     => 'stage'
setting => 'stage_device'
device  => 'all'
```

The public API is table-shaped so a later `stage_device` table can replace the
storage without a caller rewrite:

```perl
my $list = JawnOS::Stage::Devices::stage_device_list();       # arrayref
my $row  = JawnOS::Stage::Devices::stage_device_get($name, $room);  # hashref or undef
my $save = JawnOS::Stage::Devices::stage_device_save($device);      # { ok, device, count } or { ok => 0, error }
```

`stage_device_save` validates and normalizes the known fields:

- a name is required;
- `kind` and `driver` must be in their closed lists;
- room and capability names use the house spelling;
- capabilities are de-duplicated;
- `state` must be an object;
- `state_scope` must be `host` or `house`;
- `position` must be a number;
- `remotes` must be an object, and its values keep their captured spelling.

A partial save keeps the fields it does not name, the same rule the scene store
uses. There is no seed and no fake hardware: an empty registry is valid, and the
page says `No devices yet`.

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
3. refuses a driver other than `ir` with `unsupported => 1`;
4. verifies every named capability is declared by the device;
5. maps the capability to a learned remote:
   - `remotes->{capability}` first (`power`);
   - then `remotes->{capability_value}` (`input_hdmi1`);
   - then the `ir` capability's own value;
   - then the device's `remote` default;
6. sends the learned remote through
   `subs::remote_send({ edt => ..., chip_id => ..., name => ... })`.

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

Only the IR driver is implemented. Network receivers, pin/relay/PWM outputs, DMX
and lighting deliberately return unsupported in this slice.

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

The page lists each stored device's name, room, kind and capabilities, and says
`No devices yet` when the registry is empty. It still lists the stored scenes
and the last-run note.

Every `/manager/stage/...` path is classified under the existing `stage`
permission by the first-segment map in `lib/JawnOS/Domain/Access.pm`, so no new
access row was needed.

## Deliberately not built

- A network receiver driver (Yamaha/Pioneer/Denon/Sonos/smart TV), pairing and
  discovery.
- Pin, relay and PWM output through the embedded board.
- DMX/Art-Net/sACN and the lighting engine.
- A `stage_device` table, delete/tombstone and optimistic concurrency; the
  settings row is the first cut.
- Credentials storage in the device record; only `credentials_ref` is kept.
- Any runtime Prolog/Datalog. The alias index and the driver are plain,
  deterministic Perl; the canonical decision is
  `docs/affect-roadmap.md` and `docs/stage-roadmap.md` 10.7.

## Next step

The resolver/runner slice should call `stage_apply_step` for `device`, `ir` and
`pin` steps instead of reporting `applied => 0`. Then a network receiver driver
(or the real `stage_device` table, when delete and concurrency need it) is the
next driver-shaped change; the alias index and the IR driver do not need to
move.
