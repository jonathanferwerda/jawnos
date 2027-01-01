# Sync transport

Normal deltas between peers use the **v3 row stream**. The encrypted SQLite
snapshot remains the **full-migration / deep-gimme / v2 / archive** path.

## v3 (default when a peer advertises `sync_version >= 3`)

- The handshake (`/manager/remote_auth_test`) returns the per-table digest
  (`count`, `sum(server_time)`, `max`) and `sync_version: 3`.
- `sync_plan` turns the digest difference into a per-table cut. A table whose
  picture matches is not pulled; the tables `sync_carry_tables` names
  (`continent`, `ai_budget`, `ai_jobs`, `ai_house`, `notifications`,
  `numbering`, `paired_devices`, `routers`, `scan_house`, `where_calls`,
  `where_feedback`, `code_index_calls`, `mcp_calls`, `window_events`,
  `clothesline_opens`, `clothesline_hangs`) are **carry-only** (always ride a pull,
  never trigger one, so a mobile pass spends its one table slot on the
  person's rows, not on bookkeeping).
- `Manager::sync_rows_pull` reads only the bands this machine does not already
  hold: a peer that is merely behind has nothing to fetch even when its picture
  moved. A peer's own write coming back through a merge is not a reason to
  re-read the block. Appointments are compared by total row count when no peer
  baseline exists (a re-stamp moves the same row between hours on each machine,
  so per-band count/sum/max cannot localise them), and a stored appointments
  baseline equal to the peer's summary is kept rather than treated as a stale
  short-pull baseline, so a hub does not pull the whole ~131k-row table every
  sync cycle.
- `Manager::sync_rows_pull` asks `GET /manager/sync_rows` for one table at a time,
  500 rows per batch, cursor = the last rowid received. A dropped link retries the
  batch; a 4xx is the peer's answer and is not retried.
- Each batch is Sereal+zstd, sealed with the level-1 security credential (the same
  secret the snapshot container uses). The peer rail is TLS with `insecure(1)`, so
  transport TLS alone is not trusted for rows.
- The consumer runs the shared `merge_table_rows` / `merge_finish`, then writes its
  local `backups` watermark and `sync_seen`. A short band read is soft: the peer's
  map and a band's rows cannot be read atomically, and a live peer edits past rows
  too, so fewer rows than the map counted is the peer moving under the read. It is
  logged, the remaining tables still merge, and the pull still finishes; the local
  digest then differs, so the next pull's rebuilt map reconciles. A batch that will
  not decrypt, or a row the merge refuses, still fails the pull.
- Settings ride with an appointment pull and merge first, so an appointment window
  never opens against an app with no configuration. A machine with no settings at
  all gets the whole table once.

## Snapshot (fallback, unchanged)

- `full=1` migrations, windowed `gimme` deep pulls, and v2 peers use
  `backup_now` / `backup_serve` / `merge_database`: build a temp SQLite, encrypt,
  transfer, decrypt, merge.
- Backups (`database/backups/`) use the same container.

## Topology

`sync/topology` is house-wide (Configure -> Dev -> Sync topology; the `sync` app is
not protected, so the settings merge carries it). Values: `auto`, `mesh`, `hub`.

- `auto`: a spoke dials the hub and any peer on its own LAN while the hub's last
  handshake is under 6 minutes old and, if the hub is tunnelled, the tunnel has a
  fresh pong. Otherwise it falls back to the full mesh.
- The hub always walks the whole roster.
- `sync_hub` (local `__president`) remembers the chosen server signatorial.
- On mobile data there are no LAN peers, so `auto` is effectively hub-only.

## Peers and jobs

- `sync_jobs.peer` is an identity, not a route: the peer's 8-char signatorial, with
  the address actually dialled in `sync_jobs.note` (`pulling via …`). A caller with
  only an address falls back to it. `sync_stalled` groups failures by this identity,
  so a failure against an address a peer has since left cannot latch the watchdog
  as a different machine.
- A verified LAN beacon reconciles a peer's top-level `ip` / `manager` / `port` to
  the address it arrived on when the stored manager is a different literal IPv4.
  The address book therefore follows the live beacon after a DHCP move. A tunnel
  row, a hostname manager and the USB gadget keep their own route; the `network`
  map keeps every NIC's own truth.

## Measuring

- `sync_jobs.note` distinguishes `rows merged` (v3) from `snapshot merged` /
  `snapshot served` (file path).
- `backups.size` records the sealed wire bytes of a v3 pull.
- The digest is a per-table `count/sum/max` scan. `sync_digest_map` caches it for
  30s per worker; on a 37k-row settings table a raw scan is a few tens of
  milliseconds on a phone.
- The `sync_kick` utility is a watchdog, not a timed pull: it only acts when a pull has failed and none has completed for 30 minutes (twice the 15-minute kick interval, so the next slot cannot miss a failure), a pull marker has no live owner, a pull job is left running, or the saved hub is inactive. A pull in flight withholds only the two marker-shaped signals, so it cannot hide another peer's failed pull, and the kick does not reap a running job while a live owner holds the marker. A quiet house is left alone. `scripts/sync_kick.pl` forces an unconditional kick.

## Priority relay (high-sensitivity settings)

Some settings must apply at once: navigation Autostop, phone routing and IVR,
the house home plate, silence and sound level, notification read marks, tasks,
app measures, NFC actions, the padlock opens, the utility controller schedule,
and alarm edits. Gallery appointments (account gallery: music plays, including the
`played` mark) use the same priority queue under the relay key
`__president/gallery_appts`, so an away peer receives the play when it returns.
The gate that keeps a machine's own Music app from filing a gallery appointment
when its `gallery_appts` setting is off applies only to a local press: a relayed
copy is mirrored whatever the receiving machine's device-class row says.
A change to one of these is sent to every active peer now; for
a peer that is inactive, or whose send failed, the same request is held on the
headless relay queue (`__president/remote_relay_queue`, local to the machine
that made the change):

- The item is keyed by the setting plus its identity
  (uuid/app/setting/number/device/target/name). A newer change to the same
  setting replaces the queued copy, so the peer receives the value the House
  holds now, not the one it had when it went away.
- A priority item is held for thirty days (the ordinary headless bound stays
  thirty minutes / thirty tries), is retried with a required JSON ack, and is
  never replayed as a broadcast.
- A silence message or a `/manager/reset` movement (a music stop, an app
  start) is a transient press, not a durable setting: a queued copy older than
  the press window (`stale_action_ms`, fifteen minutes) is retired before
  selection instead of applying hours later. A drain that delivers, drops and
  receives nothing keeps the queue row it already wrote for the bumped attempts.
- The queue drains every 60s in the `remote_relay` utility, and at once when a
  peer is seen back: the reconnector's pass, a tunnel dial-in, a LAN beacon, an
  address report, and `POST /manager/available`. The waking device's
  announcement carries a relay id; each receiver drains that peer's items and
  hands the same "back" fact on over the signed peer rail, once per
  announcement, so every machine that holds an item for it can deliver.
- A peer that does not answer a relay or a probe is held off, per peer and
  machine-locally, for minutes (five, doubling, capped at fifteen, with a little
  jitter) instead of being dialled by every appointment write, availability
  forward, queue drain and reconnect pass. A targeted relay is a person asking
  for one machine and is always tried; a real answer - a relay, a probe, an
  inbound peer frame (`/manager/available`, a health push, a tunnel dial-in) -
  clears the hold at once. While the peer is held its priority change stays on
  the queue, and a newer change still supersedes it by key. A 404 for the relayed
  route holds the peer too: it lacks the route, so the drain stops re-dialling it.
- The queue lives in `settings` but stays machine-local (`__president` is
  protected and every `remote_*` name is in `@house_local_settings`), so it
  survives a restart without riding the export.

- A spoke that cannot reach the device hands the item to the hub over
  `/manager/relay/hold` (a signed, trusted-peer route). The hub keeps the copy
  with `held` set and retries until the device answers; the origin drops its
  copy once the hub confirms, because the hub is the machine that can reach the
  device in a hub topology.

## House rows of protected apps

`durable_settings_where` already counted a protected app's `device = 'all'`
row as a sync trigger. `merge_table_rows` now accepts the same row (unless the
name is in `@house_local_settings`, is a `remote_*` row, a folder location, or
the junderground handle), so the digest and the merge agree: a house row that
moves the digest also lands. Per-device rows of protected apps stay local as
before.
