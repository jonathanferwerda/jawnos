# The network receiver driver

This note records the first network receiver driver behind Stage's closed
driver contract. It is the companion to `docs/stage-roadmap.md` sections 3.2–3.4,
5 and 10.4. The device registry itself (the table-backed `stage_device` collection,
validation and the IR/sound drivers) is documented in `docs/stage-devices.md`;
this file adds only what the network path changes.

## What landed

- `lib/JawnOS/Stage/Driver.pm` — a `network` branch in `stage_apply_step`, the
  base-URL builder, command lookup, header filter and the one outbound
  `Mojo::UserAgent` request helper (connect timeout 1 s, inactivity timeout
  3 s). A device with `protocol => 'yamaha'` dispatches to the YXC vendor
  adapter (`docs/stage-yamaha.md`), and `protocol => 'denon'` or `'marantz'`
  to the Denon/Marantz IP control adapter (`docs/stage-denon.md`).
- `t/749-stage-network-driver.t` — the driver's own tests with the request
  helper localized, so no test touches a real network.
- `t/750-stage-yamaha.t` — the Yamaha adapter's tests, also with the request
  helper localized.
- `t/stage-denon.t` — the Denon/Marantz adapter's tests, also with the request
  helper localized.

`network` was already a declared driver name in `JawnOS::Stage::Devices`
(`ir sound pin relay pwm network music video light cec`), so the device
vocabulary did not change. A row that carries no `commands` map keeps the old
`unsupported` answer with the `'network' driver is not implemented` wording;
`t/744` continues to rely on that for an unconfigured row.

## The device record

A network device is an ordinary Stage device with driver-specific fields beside
the known ones:

```perl
{
  name         => 'living_room_receiver',
  room         => 'living_room',
  kind         => 'receiver',
  driver       => 'network',
  host         => 'server',
  protocol     => 'http',                 # yamaha/denon/marantz go to their adapters
  address      => '127.0.0.1',            # or 'http://host'
  port         => 8080,                  # optional
  capabilities => [ 'power', 'input', 'volume' ],
  commands     => { ... },               # see below
  headers      => { 'X-Request-Id' => 'stage' },  # optional, non-secret
  credentials_ref => 'credentials/living-room-receiver',  # kept, never resolved
}
```

`protocol`, `port`, `commands` and `headers` are not known fields in
`JawnOS::Stage::Devices`; they are preserved verbatim, the same rule that keeps
`remotes`, `edt` and `chip_id`. A later `stage_device` table migration therefore
does not need a driver-specific schema to carry them.

### Base URL

- `protocol` must be `http`; an absent value means `http`. Any other protocol is
  refused with a named error.
- `address` may already carry a scheme or be a bare host. A bare host gets
  `http://`.
- `port`, when given, is appended only when the address has no port of its own
  (`127.0.0.1` + `8080` → `http://127.0.0.1:8080`; `http://host:9000` keeps
  `9000`). It must be 1–65535.
- An address with whitespace or control characters is refused rather than
  handed to the user agent.
- An `https://` address is used as written; TLS client configuration,
  certificate pinning and authentication are still open (see below).

## The command map

`commands` is data, keyed by capability or by capability and value:

```perl
commands => {
  power_on    => { method => 'GET',  path => '/power/on' },
  input_hdmi1 => { method => 'GET',  path => '/input/hdmi1' },
  input       => { method => 'POST', path => '/input',
                   body => '{"input":"{value}"}' },
  volume      => { method => 'GET',  path => '/volume/{value}' },
}
```

Lookup order for a step `{ input => 'hdmi1' }`:

1. `input_hdmi1` (capability and value), then
2. `input` (the bare capability).

The value key uses the house spelling, so `hdmi1` stays `hdmi1` and `HDMI 1`
becomes `hdmi_1`. A stored row whose key spelling has drifted still matches by
the same normalized comparison the IR driver uses for `remotes`.

A command is:

| Field | Rule |
|---|---|
| `method` | `GET`, `POST` or `PUT`; an absent method means `GET`. Anything else is refused before a request is built. |
| `path` | Required. Made absolute if it does not start with `/`, then `{value}` is substituted (percent-encoded for a path). |
| `body` | Optional. `{value}` is substituted as the person wrote it; the command is a template for the device, not a URL. |
| headers | Come from the device's `headers`, not the command. Names are restricted to a token and control characters are removed. A body gets `Content-Type: application/json` unless the row sets its own. |

### A receiver that owns its mode

A network device may set `dsp => 'receiver'` with a `presets` map. A `mode`
step is then translated to the receiver's own preset name and sent as the
`mode` capability, so the command map needs a `mode` entry whose path or body
carries `{value}`. The result keeps the house mode in `mode`/`value` and adds
the preset; the translation rules are in `docs/stage-dsp.md`. A device without
`dsp => 'receiver'` sends `mode` exactly as written, as before.

## Result shape

A 2xx answer returns the existing per-step result:

```perl
{
  type => 'device', step_type => $step_type,
  ok => 1, applied => 1, assumed => 1, skipped => 0,
  device => 'living_room_receiver',
  capability => 'input', value => 'hdmi1',
  method => 'GET', path => '/input/hdmi1',
  url => 'http://127.0.0.1:8080/input/hdmi1',
  code => 200, status => 200,
  capabilities => [ { capability, value, method, path, url, code, status } ],
  driver => 'network',
  speech => "sent GET /input/hdmi1 to 'living_room_receiver' (network accepted; state not read back)",
}
```

A step with several capabilities sends one request per capability, in sorted
key order, and reports the first as the headline. `applied` is the count of
requests that answered 2xx.

## Assumed, not verified

`applied => 1` means the device accepted the HTTP request. For the generic
command map `assumed => 1` means its live state was not read back: there is no
`read`/`verify` on that path yet, and the speech line says so. The Yamaha
adapter reads `Basic_Status` after a write and reports `assumed => 0` only when
the readback matches; `docs/stage-yamaha.md` has those rules. Neither path ever
claims the receiver switched to HDMI 1 or reached a volume without evidence; a
failed request is not silently “done”.

If an earlier capability in the same step already succeeded, a later failure
keeps that partial `applied` count and is still marked `assumed`.

## Named failures

`ok => 0` with a named `error` (and the same text in `speech`) for:

- the device is missing;
- the capability is not declared by the device;
- the device has no command map (kept `unsupported`, per-device);
- no `capability_value` or `capability` command exists;
- no address, an unsupported protocol, an invalid address or an invalid port;
- a command with no `path`;
- a method outside `GET`/`POST`/`PUT`;
- a non-2xx answer (the status is carried as `code`/`status`);
- a transport error, a request that could not be built, or no answer.

## Security boundary

- **Data, not code.** A command is a method, a path and an optional body. The
  only expansion is `{value}`. There is no `eval`, no shell, no arbitrary Perl
  and no open-ended verb set. The methods are a closed list.
- **No secrets in the row.** `credentials_ref` is not resolved by this driver;
  `headers` are explicitly non-secret and are passed as data after a token-name
  check and control-character strip. A password, token or API key belongs in
  Security/`.secrets`, referenced by `credentials_ref`, never in the device
  record.
- **TLS and authentication are open.** An `https://` address is used as given,
  but no certificate policy, client certificate, bearer token or digest auth is
  configured. Vendors that need authentication need a credentials route that
  resolves the reference on the host that owns the device.
- **A short, bounded request.** Connect timeout 1 s, inactivity timeout 3 s, one
  request per capability. The manager is the client, so the address is reachable
  from the manager; the device row is trusted house data written through the
  authenticated Stage route.
- **No state write.** Nothing is written to a settings row or a store; the
  driver only makes the device request.

## Vendor adapters — the next step

This driver is the generic HTTP path. The first vendor adapter has landed: a
network device whose `protocol` is `yamaha` (case-insensitive) talks YXC to a
Yamaha receiver, sends the power/input/mute/volume PUT commands and reads
`Basic_Status` back. `docs/stage-yamaha.md` records its device fields, XML
shapes, volume mapping and readback rules.

The remaining adapters (Denon/Marantz, Pioneer ISCP, Sonos, a smart TV) are a
closed module behind the same contract, not a scene convention:

- `describe`, `read`, `write`, `verify`, `capabilities`, with state readback so
  a successful step can become `assumed => 0` and an already-correct step can be
  skipped (roadmap §4, idempotence);
- a Setup pairing step (SSDP/mDNS or a manual address) that stores the address
  and `credentials_ref`; discovery never runs on scene recall;
- credential resolution on the device's `host`, per the execution-locality
  rule (§5.4), so the secret never travels in the scene;
- tests against a local fake device, not live hardware.

The Yamaha adapter already does the state readback and the local fake-device
tests. Pairing/discovery and credential resolution are still open for every
vendor, Yamaha included. A generic command-map device remains opt-in and every
successful generic step is honest about being assumed.

## Tests

`t/749-stage-network-driver.t` localizes
`JawnOS::Stage::Driver::_http_request`, so it proves URL building, GET path
substitution, POST body substitution, headers, a 500, a transport error, and
the named failures without a listener. `t/750-stage-yamaha.t` does the same for
the Yamaha adapter's XML bodies, volume mapping, readback and refusals. Both
save their devices through `JawnOS::Stage::Devices` to show unknown fields
survive, and `t/749` checks that an IR step and a sound step still reach their
own drivers. `t/744-stage-devices.t` and `t/747-stage-engine-driver.t` stay
green.
