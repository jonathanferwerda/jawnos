# Battery and power logging, and the week history graph

**Status:** built — slices S1–S5 landed 2026-12-25 (claim-board jobs 00000296–00000300); open: real-machine verification on the phone and laptop.
**Single home:** this document owns the power-sample schema, the sampling
cadence, the rollup/retention tiers and the `/manager/power/history`
calculation. The start menu's System page and Process Monitor link here for the
history view.

## Decisions (settled 2026-12-25)

- **Sample cadence: 60 seconds**, on every machine and embedded board, taken
  from the readings the System panel already uses (`battery_sample`,
  `system_usage_sample`, the laptop power state). A sample is written only when
  60 s have passed since the device's last row; a change in `screen_on`,
  battery `status`, `power_source` or `power_plan` writes a row at once so the
  graph has exact transition times.
- **Version stamp: every recording carries the JawnOS version** that made it
  (`version` column; `subs::jawn_version()`), on the raw sample and the rollup.
- **Retention ends at one year.** Raw samples older than 7 days are dropped
  after they are rolled up; `15m` buckets live 30 days, `1h` buckets 90 days,
  `6h` buckets one year. Older than one year is deleted. There is no `1d` tier.
- **Boards are logged too**, at the existing embedded pass cadence (their
  readings are already capped at 36 × 5 min in cache; the raw log keeps one row
  per fresh reading and the same rollup tiers).
- **The graph lives in Process Monitor** as a History view, opened by a
  `history` control on the Machine picker. A press on a System card in the
  start menu opens Process Monitor on that machine with History in front
  instead of opening the Network app's Remote control.
- **The graph is fed by synced rollups.** Raw `power_sample` is machine-local
  (in `$gb::forbidden`, not synced or backed up). `power_bucket` is a synced
  carry table, so any machine can show a peer's week even while that peer is
  asleep. Both tables carry `device` (machine signatorial or board chip id),
  `kind` (`machine` | `board`), `version`, `server_time` and `ost`.

## Data model

### `power_sample` (local raw)

```
uuid VARCHAR(255) unique,
device VARCHAR(255),          -- machine signatorial or board chip_id
device_name VARCHAR(500),
kind VARCHAR(16),             -- machine | board
version VARCHAR(50),          -- JawnOS version that recorded the row
at VARCHAR(25),               -- epoch milliseconds
source VARCHAR(25),           -- bridge | sysfs | board | peer
pct VARCHAR(25),              -- battery percent
status VARCHAR(25),           -- charging | discharging | full | not_charging | ''
temp_c VARCHAR(25),
voltage VARCHAR(25),
current_ma VARCHAR(25),
power_w VARCHAR(25),
cpu_pct VARCHAR(25),
cpu_scope VARCHAR(25),        -- system | jawnos
mem_pct VARCHAR(25),
cores VARCHAR(25),
screen_on VARCHAR(25),        -- 1 | 0 | null (unknown)
webui_visible VARCHAR(25),    -- 1 | 0 | null (any visible WebUI tab)
battery_saver VARCHAR(25),
thermal_status VARCHAR(25),
power_source VARCHAR(25),     -- ac | battery
power_plan VARCHAR(25),       -- auto | saver | balanced | performance
plan_limit VARCHAR(25),
plan_boost VARCHAR(25),
governor VARCHAR(50),
epp VARCHAR(50),
firmware_profile VARCHAR(50),
cpu_temp_c VARCHAR(25),
fan_rpm VARCHAR(25),
server_time VARCHAR(25),
ost VARCHAR(25)
```

Index: `(device, cast(at as integer))`.

### `power_bucket` (synced rollup)

```
uuid VARCHAR(255) unique,     -- deterministic: device + tier + bucket_start
device VARCHAR(255),
device_name VARCHAR(500),
kind VARCHAR(16),
version VARCHAR(50),          -- newest recording version in the bucket
tier VARCHAR(16),             -- 15m | 1h | 6h
bucket_start VARCHAR(25),
bucket_end VARCHAR(25),
samples VARCHAR(25),
battery_start VARCHAR(25),
battery_end VARCHAR(25),
battery_min VARCHAR(25),
battery_max VARCHAR(25),
battery_avg VARCHAR(25),
span_hours VARCHAR(25),       -- covered sample interval hours (weight)
drop_pct VARCHAR(25),         -- discharge percent drop accumulated
discharge_hours VARCHAR(25),
charge_hours VARCHAR(25),
ac_hours VARCHAR(25),
screen_on_hours VARCHAR(25),  -- covered hours with screen_on
webui_on_hours VARCHAR(25),   -- covered hours with webui_visible
discharge_screen_on VARCHAR(25),
discharge_screen_off VARCHAR(25),
discharge_webui_on VARCHAR(25),
discharge_webui_off VARCHAR(25),
drop_screen_on VARCHAR(25),
drop_screen_off VARCHAR(25),
drop_webui_on VARCHAR(25),
drop_webui_off VARCHAR(25),
cpu_avg VARCHAR(25),
cpu_max VARCHAR(25),
mem_avg VARCHAR(25),
plan_seconds LONGTEXT,        -- JSON object, seconds per plan
source_seconds LONGTEXT,      -- JSON object, seconds per ac/battery
latency_ms VARCHAR(25),       -- general WebUI interaction latency, ms average
latency_max VARCHAR(25),      -- slowest measured interaction in the bucket
latency_n VARCHAR(25),        -- measured interactions behind latency_ms
latency_kinds LONGTEXT,       -- JSON object, per-kind { n, total_ms, max_ms }
server_time VARCHAR(25),
ost VARCHAR(25)
```

Index: `(device, tier, cast(bucket_start as integer))`.

`power_log_upsert_bucket` writes a bucket through the house adapter: on the
default jawnql engine it sends the typed row from `subs::power_log_typed_bucket`
(epoch-ms/duration-ms/integer -> integers, real -> reals, JSON text preserved)
as a typed `insert` plan (new `uuid`) or typed `update` plan (existing `uuid`)
through `JawnOS::DB`/`jawnqld`; the SQLite `insert or replace` path and the lazy
SQLite rollback handle are kept for the SQLite engine and when the jawnql write
is refused. `jawnqld` accepts the typed insert/update/delete IR plans and
round-trips enabled `power_bucket` rows through `ColdEnablement::live()`'s cold
columnar store (job 00001140).

### `webui_latency` (local raw latency)

```
uuid VARCHAR(255) unique,
device VARCHAR(255),          -- serving machine signatorial
device_name VARCHAR(500),
device_id VARCHAR(255),       -- the browser's persisted id
browser_tab_id VARCHAR(255),
kind VARCHAR(50),             -- appointment_open | appointment_record | window_open | page_load
app VARCHAR(255),             -- the app involved, when known
ms VARCHAR(25),               -- measured duration in milliseconds
at VARCHAR(25),               -- epoch milliseconds when the interaction started
version VARCHAR(50),          -- JawnOS version that recorded the row
server_time VARCHAR(25),
ost VARCHAR(25)
```

Index: `(device, cast(at as integer))`. Posted in batches by
`public/js/manager/webui_latency.js` to `POST /manager/webui_latency`:

- `appointment_open`: the press that opens an app window (`/manager/centre_view`)
  until the window is painted;
- `appointment_record`: a save press until the `appointment_header` shows the new
  timestamp (whichever arrives first, the reply or the socket push);
- `window_open`: any other window opened through `windowMaker`, from the request
  start to the new `.wind` landing.
- `page_load`: the initial full WebUI page load, from browser navigation start to
  the load event.

The raw rows stay on the machine that measured them (listed in `$gb::forbidden`
like `power_sample` and `webui_presence`) and follow the raw 7-day retention. The
general latency and the per-kind breakdown are condensed into the `power_bucket`
`latency_*` columns by the same rollup and coarsening as the power fields, and
the recording handler also updates the current 15-minute bucket at once so the
History view stays fresh between hourly rollups.

### `webui_presence` (local raw presence)

```
uuid VARCHAR(255) unique,
device VARCHAR(255),          -- serving machine signatorial
device_id VARCHAR(255),       -- the browser's persisted id
browser_tab_id VARCHAR(255),
hostname VARCHAR(500),
app VARCHAR(255),
started_at VARCHAR(25),
ended_at VARCHAR(25),
server_time VARCHAR(25),
ost VARCHAR(25)
```

Opened on a `webui_visibility` visible event over the tab WebSocket and closed
on hidden, socket close or cull. The 60-second sample reads the presence cache
into `webui_visible`, and the bucket builder splits `webui_on_hours` and the
`discharge_webui_*`/`drop_webui_*` drain by it. Raw presence follows the raw
7-day retention. On a mobile/bridge handset the Android WebView never fires `visibilitychange` when the screen goes off, so the tab WebSocket and presence cache can stay open and visible; `power_log_tick` reconciles that with the handset `screen_on` state and records `webui_visible=0` for a mobile sample whose screen is off, so the WebUI on/off drain and history do not count screen-off time as foreground WebUI use. The live WebView render/idle pause is the Android app's `WebView.onPause`/`onStop`; the jawn-web desktop host freezes hidden content views separately.

## Sampling

`power_log_tick()` (new `lib/JawnOS/Domain/PowerLog.pm`) rides
`perl/jobs.pl`'s existing `slow loops` slot every 60 s, with
`power_log_maintenance()` on an hourly marker and a standalone
`scripts/power_log_retention.pl` for the stopped-tree pass. It reuses:

- `battery_sample()` (`lib/JawnOS/Domain/Pph.pm`) for battery fields, and for a
  phone `device.state` (or the same fields folded into `battery.status`) for
  `screen_on`, `battery_saver` and `thermal_status`, memoised for the minute;
- `system_usage_sample()` (`lib/JawnOS/Domain/Embedded.pm`) for CPU, cores,
  RAM and `cpu_scope`;
- `power_last_applied()` and `power_cpu_read()` (`lib/JawnOS/Domain/Power.pm`)
  for the laptop plan, source, limit, boost, governor, EPP, firmware profile
  and temperatures; on a phone the applied plan is backed by the phone's own
  settings (`lib/JawnOS/Domain/PhoneSettings.pm`, `device.settings` — refresh
  rate, brightness, adaptive brightness, dark mode, battery saver, private
  DNS), not by an applied CPU row (`t/2231-phone-profiles.t`). Adaptive brightness On omits the fixed brightness level and leaves the screen level to Android; Off writes the profile brightness and manual mode.
- a phone's source and plan come from its own battery status (`UNPLUGGED` is
  not mains) and the laptop's applied row is ignored for it; the Power app's
  idle saver (`POST /manager/power/idle`) applies the saver plan or Android
  Battery saver plus the house phone saver after the screen has been off for
  the chosen minutes, restoring the saved plan on wake; it stays off while
  audio or video is playing (the laptop probe sees an active idle inhibitor and
  the phone reports `media_playing` in `device.state`);
- `embedded_levels_scan` readings for boards (`kind='board'`) on the existing
  levels pass.

`system_usage_sample()` keeps one cached CPU reading per window and compares
`/proc/stat` counters; a reboot changes the boot id and restarts those
counters, so a sample whose counters went backwards (or whose boot id
changed) takes a fresh short reading and overwrites the cache instead of
keeping a pre-boot row that would make the delta negative and leave every
later sample null.

A machine's `device` key is `subs::signatorial_designer()`; a board's is its
`chip_id`. The System page already has these keys on its cards.

Charge reads keep the writable sysfs end threshold separate from the
udev/UPower `CHARGE_LIMIT` tuple. UPower's hwdb can report a start/end pair the
kernel does not expose, or one that differs from the current end value; JawnOS
reports both and flags the mismatch, but only the saved sysfs end threshold is
ever written back. The Power app shows that mismatch under the charge slider
and does not offer the hwdb tuple as a second writable limit.

## Rollup and retention

Rollups are additive: a bucket stores `drop_pct` and `discharge_hours` (plus
the screen/WebUI splits and plan/source seconds) rather than only a rate. Any
PPH is then `sum(drop_pct) / sum(discharge_hours)` at every tier, and coarsening
`15m -> 1h -> 6h` only sums fields and recomputes averages.

For consecutive raw samples `a -> b` with a gap of at most two sample intervals,
both `discharging`, and `b.pct <= a.pct`:

- `drop = a.pct - b.pct`; `hours = (b.at - a.at) / 3600000`; a drop over 10
  points starts a new segment instead of being counted (the same rule as
  `pph_compare_report`).
- accumulate `drop_pct`/`discharge_hours`, and split by `a.screen_on` and
  `a.webui_visible` into the four `drop_*`/`*_hours` pairs;
- accumulate `charge_hours` while charging, `ac_hours` while on mains, CPU/mem
  weighted averages and maxima, and seconds per `power_plan`/`power_source`.

The maintenance pass builds every closed coarser tier first, then deletes:
`power_sample` and `webui_presence` older than **7 days**, `15m` buckets older
than **30 days**, `1h` buckets older than **90 days**, and `6h` buckets older
than **1 year**. A row's tier is never deleted while a coarser row covering it
is missing.

## The calculation and the graph

`GET /manager/power/history?device=<key>&from=&to=&tier=auto` returns:

```
{ ok, device, device_name, kind, version, from, to, tier,
  buckets: [ { start, end, battery_start/end/min/max/avg,
               pph, pph_screen_on, pph_screen_off, pph_webui_on, pph_webui_off,
               screen_on_hours, webui_on_hours, cpu_avg, cpu_max, mem_avg,
               plan_seconds, source_seconds, samples,
               latency_ms, latency_max, latency_n, latency_kinds } ],
  summary: { pph_7d, pph_24h, pph_screen_on, pph_screen_off,
             pph_webui_on, pph_webui_off, screen_on_hours, webui_hours,
             plan_seconds, source_seconds, takeoff: { at, pph, baseline, ratio },
             latency_ms, latency_max, latency_n, latency_kinds },
  notable: [ { at, pph, baseline, ratio, state } ] }
```

- Every `pph_*` is `sum(drop) / sum(hours)` over the selected buckets; a state
  with less than ten minutes in the window returns `null` rather than a noisy
  number. `pph` is the whole discharge rate; `pph_screen_off` is the background
  drain on a phone; `pph_webui_off` is the background drain on a laptop.
- `takeoff`: baseline is the median PPH of the first 24 hours in the window
  (or the 24 hours before `from` when available). The first bucket at least
  1.5× baseline for two consecutive buckets is the takeoff marker; `notable`
  lists every such run. The server marks it on the battery chart.
- Laptop plan hours come from `plan_seconds`; `source_seconds` shows AC vs
  battery. When the plan is `auto`, the governor/EPP/firmware fields in the raw
  sample show what the machine actually chose.

The Process Monitor History view (destination of the System card press) draws:

1. battery percent over the range, with charge/discharge segments and takeoff
   markers;
2. drain rate (PPH) per bucket with the baseline line, and a selector for
   all / screen on / screen off / WebUI on / WebUI off;
3. activity: screen-on minutes, WebUI-visible minutes and CPU average per
   bucket;
4. on a laptop, a plan/source band (auto, saver, balanced, performance; AC vs
   battery) and the hours per plan in the summary;
5. WebUI latency: the general latency per bucket and summary tiles for the
   general figure and each measured kind (appointment open, appointment record,
   window open). The x-axis is clamped to the logged extent, so a range whose
   start predates the first recording begins at that first bucket instead of
   claiming days with no log.

## Slices on the claim board

| Order | Slice | Status | Paths | Depends on |
|---|---|---|---|---|
| 1 | Core schema, `PowerLog.pm` sampling/rollup/retention, `power_log_retention.pl` | done | schema, migrations, forbidden, sync carry, Loader, jobs, script, db_maintenance, `t/2190` | — |
| 2 | Sample inputs: machine + board readings, laptop plan fields, phone `screen_on` via `device.state`, version stamp | done | `PowerLog.pm`, `Embedded.pm`, `Pph.pm`, `t/2190` | S1 |
| 3 | WebUI presence: browser visibility event, socket handler, `webui_presence` + rollup | done | manager JS, `manager_ws.pm`, `PowerLog.pm`, `t/2191` | S1 |
| 4 | History route + calculation + Process Monitor History view | done | `manager_power.pm`, routes, monitor template/JS, help topic, `t/2192` | S1, S2, S3 |
| 5 | System panel card press opens Process Monitor History; help + docs refresh | done | `htop.html.ep`, `05_start_menu.js`, `topics_features.pl`, `docs/*`, `t/2193` | S4 |
| 6 | WebUI interaction latency log: browser timing, `webui_latency` + `power_bucket.latency_*`, Process Monitor health/History and time-scope clamp | done | `PowerLog.pm`, `webui_latency.js`, `monitor.js`, `manager_power.pm`, `t/2194` | S4 |
