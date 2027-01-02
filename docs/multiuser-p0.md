# Multi-user identity pre-flight (P0) — findings

**Dated 2027-01-02** (job `00000154`, claim `00000156`). Read-only pre-flight:
nothing was written to the database, no setting or row was changed.

Run the audit with `perl scripts/multiuser_p0_audit.pl [--db PATH] [--json]`
(this house DB measured 2027-01-02; `PRAGMA query_only = 1`; the script never
writes a row, setting or file). The audit is pinned by
`t/2391-multiuser-p0-audit.t`.

P0 in `docs/roadmap-handoff.md` asks for: a canonical person id per person, a
`house_uuid` per house, an audit of app identity values, duplicate app
identities and `sc_*` references, and a device-local settings proposal using
the app `unique` flag. This is the audit output and the proposal.

## 1. People and person ids

| Measure | Count |
|---|---|
| people rows (all) | 390 |
| people rows active | 151 |
| person apps (`settings pos` or `mab` = `person`) | 71 |
| active people rows on a person app | 70 |
| active people rows with no app key | 81 |
| person apps with no active people row | 1 |
| person apps whose `uuid` differs across devices | 0 |
| duplicate active app keys | 0 (the empty-app rows have no key) |
| names with more than one active row | 8 (including `desktop` ×16 and one name ×14) |
| `people.uuid` values matching an app `uuid` setting | 0 |

**Findings.**

- There is **no canonical person id**. A person is an app whose `pos` or `mab`
  is `person`; its identity value is the per-device `settings` row
  `setting = 'uuid'` (rows are keyed by `device`). A `people` row carries its
  own `uuid`, which does not match the app's `settings.uuid` (0 matches), and
  one person app has several `people` rows with different uuids. A ticket,
  membership row or record `person` column therefore has nothing stable to
  carry today.
- 81 active `people` rows have no `app` key (the `desktop` rows among them), so
  the people table carries more than the 71 person apps. Those rows are legacy
  or login-shaped rows; they are not person apps.
- One person app has no active `people` row, and 8 names appear on more than one
  active row (one name ×14, `desktop` ×16, the rest 2–5).

**Proposal (no write in P0):** mint one canonical `person_id` per person, store
it on a small record, and keep the app name + `aka` as aliases; carry that id
on tickets, memberships and record `person` columns; keep the per-device
`settings.uuid` as an app identity value, not the person id. Reconcile the 81
no-app rows and the 8 duplicate names before minting.

## 2. house_uuid

| Measure | Count |
|---|---|
| `house_uuid` setting rows | 1 |
| fixture (`fixture…`) values | 1 |
| production house_uuid present | **no** |

The only `house_uuid` row belongs to a fixture app (`testing_garden`) and holds
a fixture value. The production house has **no** `house_uuid` today. Proposal:
mint one stable `house_uuid` per house (non-fixture) and bind it to the house
owner's person id and keypair.

## 3. App identity values and duplicate app identities

| Measure | Count |
|---|---|
| apps with a `uuid` setting | 2,355 |
| `uuid` setting rows | 2,391 |
| distinct uuid values | 2,312 |
| apps with settings but no `uuid` row | 29 |
| apps whose `uuid` differs across devices | 2 |
| uuid values shared by more than one app | 19 groups |
| — encoding-variant app-key groups | 18 |
| — distinct-app collisions | 1 |

**Findings.**

- **Two apps drift their identity across devices.** `music` has 4 distinct
  `uuid` values across 4 device ids; one other app (private name) has 26
  distinct `uuid` values on one device. These are the P1 canonical-copy cases
  (Decision 3 in `docs/roadmap-handoff.md`): pick the copy the house already
  references, rewrite the losing references, and tie-break deterministically.
- **18 shared-uuid groups are encoding variants of the same app key** — the
  same title stored as mojibake / UTF-8 byte variants, each variant a separate
  app row sharing one uuid (e.g. a title with `’` stored in several shifted
  encodings). They are duplicate app identities, not different apps, and should
  collapse to one app key with the rest as `aka` aliases.
- **One real collision:** two different apps share one uuid value.
- 29 apps have settings but no `uuid` row (their identity has never been
  minted); every person app has a uuid, and no person app differs across devices.
- Decision 2 (`docs/roadmap-handoff.md`) still needs the owner's confirmation:
  one identity per app across every device, **even for a `unique` app**.

## 4. `sc_*` references

20 `sc_*` settings carry 1,047 rows and **3,274 references** (777 distinct
uuids). The largest are `sc_idea` (285 rows, 1,409 refs), `sc_product` (152
rows, 641), `sc_action` (120 rows, 403), `sc_event` (106 rows, 187),
`sc_service` (82 rows, 110), `sc_thing` (55 rows, 106), `sc_place` (41 rows,
107), `sc_person` (34 rows, 58), `sc_feel` (33 rows, 50), `sc_media` (23 rows,
76), `sc_vendor` (19 rows, 22), `sc_community` (16 rows, 17), `sc_project` (16
rows, 11), `sc_` (14 rows, 29), `sc_category` (12), `sc_team` (11),
`sc_subcategory` (9), `sc_manufacturer` (8), `sc_corporation` (7), `sc_account`
(4).

| Measure | Count |
|---|---|
| `sc_*` rows | 1,047 |
| total references | 3,274 |
| distinct referenced uuids | 777 |
| duplicate entries within one array | 460 |
| resolve to an app `uuid` setting | 180 distinct |
| resolve to a `people.uuid` | 0 |
| unresolved (neither) | **597 distinct** |
| invalid JSON rows | 0 |

**Findings.**

- 597 distinct referenced uuids resolve to nothing (not an app `uuid`, not a
  `people.uuid`), and 460 entries are duplicates within a single array (one
  array repeats the same uuid several times). Only 180 distinct references
  resolve to a live app identity.
- No `sc_*` reference resolves through a `people.uuid`; the people key is not
  what the arrays hold today.
- Repairing these is P1's "rewrite `sc_*`/stored references" plus a data
  cleanup slice (see follow-ups below).

## 5. Device-local settings proposal

| Measure | Count |
|---|---|
| apps with `unique = checked` | **0** |
| app+setting pairs whose values differ across devices (excluding `uuid`) | 46 |
| hard-coded house-local keys in `lib/JawnOS/Domain/Backup.pm` | 22 |

**Findings.**

- **No app uses the `unique` flag today.** None of the device-local signal the
  design expects is set, so `merge_table_rows` (which skips all settings for a
  `unique` app) has nothing to act on, and `unique` apps' settings are merged
  by the normal rules.
- 46 app+setting pairs vary across devices (excluding the `uuid` identity);
  the top apps by varying setting count are `music` (16 settings: video, album,
  resizes, archive, artist, equalizer, layout, normalize, …), one private-named
  app (4), `health` (3: companion size/status/face tracking), `watch` (3),
  `clock` (2: alarms, notifications), `mail` (2: `ollama_embed_url`,
  `ollama_embed_key` — per-machine model endpoints), `microcontroller` (2:
  `operator_door`, `wifi`), `__president` (`last_active`), plus several
  measurement apps (`web_measure_data`, `measure_calc`).

**Proposed device-local list (no write in P0; owner confirms each):**

1. Mark `unique = checked` on the apps whose **operational** settings are
   per-device: `music` (layout, archive, resizes, queue/player state),
   `health` (`thejawn_companion_size`, `thejawn_companion_status`,
   `face_tracking`), `mail` (`ollama_embed_url`, `ollama_embed_key`),
   `clock` (alarms, notifications — if per device), `watch`, `microcontroller`,
   the door/wifi operator settings, and `sync` (`update_interval`). The
   measurement apps (`web_measure_data`, `measure_calc`) are derived data, not
   device-local config — decide whether to sync or recompute them; do not mark
   them `unique` without that decision.
2. Keep these hard-coded house-local keys device-local (already excluded from
   backup in `lib/JawnOS/Domain/Backup.pm`): `open_tabs`, `scrollTop`, `jopen`,
   `dimensions`, `utility_controller`, `remote_connect_timer`, `remote_upgrade`,
   `remote_backup_lock`, `remote_auth_probe_timer`, `ws_pa`, `chip_chyea`,
   `settings_sync_timer`, `remote_sync_state`, `log`, `schema_version`,
   `toggle`, `ci`, `errors`, `email_config`, `rotation_pending`,
   `rotation_progress`, `rotation_last`. The four sync-excluded settings are
   `open_tabs`, `scrollTop`, `jopen`, `dimensions`.
3. **The identity row (`uuid`) plus `pos`/`mab`/`name`/`aka` must always merge,
   even for a `unique` app** (Decision 2). Otherwise a `unique` app keeps
   divergent identities per device (the `music` drift above is the live case).

## 6. Decisions still needing the owner's word

`docs/roadmap-handoff.md` "Decisions needed before code" records eight answers
(job `00000155` done); P1 should not write rows until they are confirmed,
especially Decision 2 (one identity per app even for `unique`), Decision 3
(canonical copy rule: house-referenced copy, tie-break oldest row then
lexically smallest uuid), Decision 4 (one person id reused across clubs) and
Decision 5 (signed roster deltas, local `can()` enforcement).

## 7. Follow-up slices posted from this audit

- `00001454` — P0 follow-up: mint canonical person ids and a production
  `house_uuid`.
- `00001455` — P0 follow-up: mark device-local settings with the app `unique`
  flag and make the identity row always merge.
- `00001456` — P0 follow-up: collapse mojibake app-key variants and repair
  duplicate app identities (18 encoding-variant groups, 1 collision, 29 apps
  missing uuid, 2 drifting identities).
- `00001457` — P0 follow-up: resolve 597 unresolved `sc_*` references and 460
  duplicate array entries.

All four depend on P1 (`00001426`) and are children of The Master Plan
(`00001423`); reconcile the owner's Decision 2–5 confirmations before writing.
