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
  `where_feedback`, `window_events`) are **carry-only** (always ride a pull,
  never trigger one, so a mobile pass spends its one table slot on the
  person's rows, not on bookkeeping).
- `Manager::sync_rows_pull` reads only the bands this machine does not already
  hold: a peer that is merely behind has nothing to fetch even when its picture
  moved. A peer's own write coming back through a merge is not a reason to
  re-read the block.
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
