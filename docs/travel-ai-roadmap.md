# Travel AI — an AI panel over the ground you are looking at

> **Entry point:** `docs/roadmap.md`. **Status:** planned, 2026-12-28 (slice 1 landed, slice 2 building, slice 3 queued).
> Only the saved looks are shipped so far.
>
> **Not this season's critical path.** The season plan stays `docs/roadmap.md`.

Travel already knows how to draw the ground (measured maps, a tile provider, the house vector
basemap, fixes and tracks), how to judge a shape against a GPS fix (`lib/JawnOS/Domain/Plates.pm`),
and how to run an app when you enter or leave a plate (`navigation_automation` in
`lib/JawnOS/Domain/Appointment.pm`, `home_plate_duties`). What it lacks is a place to **ask** — about
the map in front of you, about the roads and water on it, about the paths you usually take, and
about the spots you have only been to once — and a way to turn a **named place** into ground
(a home plate polygon) without tracing its boundary by hand.

This roadmap adds that in small slices, reusing the existing pieces rather than inventing a second
geofence or a second map store.

---

## 1. Charter

1. **Ask the ground.** An AI panel inside the Travel window answers inquiries about the view on
   screen: which roads run through it, where the water is, how this area relates to places you
   have measured, and what you usually do here.
2. **Look once, keep it.** Every piece of ground you look at is saved as a lightweight *look*
   record for a year, and looking again refreshes it. A look is a `cache` row, not a map picture:
   cheap, bounded, and already swept by the house's cache rules.
3. **Named place to ground.** "Make Warwick Conservation Area a home plate" finds the place on
   OpenStreetMap, takes its real boundary polygon, and writes it as a `home_plate_duties` plate —
   no manual drawing.
4. **Automatic enter/leave.** A plate made that way carries `placement` (`within` = arriving,
   `without` = leaving) and an `action` (`start`, `record`, `stop`); `navigation_automation` already
   reads those on every GPS fix and starts/stops the app. The slice only has to produce a plate the
   existing reader understands.
5. **Usual paths and one-time spots.** From the recorded `continent` fixes, derive the routes you
   take repeatedly and the places you have stood at exactly once, so the panel can answer "where do
   I usually walk?" and "what have I only been to once?" — and ground a look with that context.

Private data rule: the panel sends **place names, area summaries and map crops** to a model, never
raw GPS coordinates or fix timestamps as free text. `PrivacyFilter.pm` treats coordinates as
`personal`, so a prompt built from names is the honest shape.

---

## 2. What already exists (do not rebuild)

| Need | Existing code |
| --- | --- |
| Plate shapes (circle, box, path, polygon) and point-in-shape with GPS accuracy | `lib/JawnOS/Domain/Plates.pm` (`plate_areas`, `plate_contains`, `plate_fix_relation`, `plate_normalize`, `plate_ground_for`) |
| Enter/leave duties run on every fix | `lib/JawnOS/Domain/Appointment.pm` `navigation_automation` (~line 1239), `home_plate_duties` setting |
| Plate written from the map or from Configure | `POST /manager/travel/plate` (`action_32878`), `POST /manager/configure/home_plate/shape` (`action_54102`) |
| Overpass lookup + 7-day cache pattern | `POST /manager/travel/branches` (`action_54031`), `plate_branch_escape`, `plate_branch_dedupe` |
| Cache with a warranty, swept by the alarm | `subs::cache_set` / `cache_get` (`lib/JawnOS/Domain/File.pm`), `perl/Alarm.pl` (deletes `cache` where `warranty < now`) |
| Vision and chat roles | `subs::ai_chat_role`, `visual_assistant`, `help_assistant` (`lib/JawnOS/Domain/Ai2.pm`), Configure → Plat role pickers |
| Map crops from measured maps | `travel_map_box_bytes`, `travel_map_bounds` (`lib/JawnOS/Manager/Part26.pm`, `Part25.pm`) |
| Map view and overlays | `public/js/manager/travel.js` + `travel/` parts; `jawnosMap` `onChange`, `onDraw`, `viewBounds`, `fitBounds`; `jawnosPlateAreaDraw` |
| Fixes and tracks | `continent` rows, `travel_atlas_points`, `travel_atlas_appointments`, `carrier_track` |
| Vector basemap layers (roads, water, boundaries, landuse) | `basemaps/*.pmtiles` staged by `scripts/osm_basemap.pl`, served at `/manager/travel/basemap` |

**Two facts to respect** (they shape the slices):

- `cache_get` does **not** check the warranty (`lib/JawnOS/Domain/File.pm:730` says so). Only the
  alarm sweeps it, hourly. A look read must filter `warranty > now` itself, and a relook is a
  `cache_set` on the same key (it updates the row in place and moves the warranty out a year).
- The `cache` table is per-device unless `cache_context_shared` names the context
  (`lib/JawnOS/Domain/File.pm:865`). Slice 1 keeps looks per-device (a look on the phone stays on
  the phone); sharing looks across the house is an open question in §5.

---

## 3. Data shapes

### 3.1 A look (slice 1)

One `cache` row: `app = 'travel'`, `context = 'travel_look'`, `subcontext = <cell key>`,
`warranty = ago_calc('-1y', now)`, data (Sereal, like every cache row):

```json
{
  "key": "z15:12345:23456",
  "nw": { "lat": 0.0, "lon": 0.0 },
  "se": { "lat": 0.0, "lon": 0.0 },
  "z": 15,
  "provider": "osm",
  "name": "",
  "placed": 1,           // a measured map covered the view
  "fixes": 12,           // fixes inside the box at save time
  "visits": 1,           // distinct appointment sessions those fixes belong to
  "at": 1798495178105    // epoch ms of the last look
}
```

`key` is the map-engine tile cell at the view's rounded zoom (`z` + tile x/y of the centre of the
bounds), so panning a metre does not spam rows: one look per cell, refreshed in place. Bounds are
stored too so the panel can say "this ground" and a later slice can answer by area.

### 3.2 A place plate (slice 3–4)

Written through the existing `plate_normalize` shape:

```json
{
  "uuid": "…", "kind": "area", "placement": "within", "action": "start",
  "self": "on", "app": "…",
  "name": "Warwick Conservation Area",
  "source": "osm:nwr/123456",
  "areas": [ { "shape": "polygon", "points": [ { "lat": 0.0, "lon": 0.0 }, … ] } ]
}
```

Stored in the app's `home_plate_duties` exactly like a drawn flag, so `navigation_automation`,
`plate_fix_relation` and the Travel map's `jawnosPlateAreaDraw` need no new reader.

---

## 4. Slices

### Slice 1 — Saved travel looks (one-year warranty, refreshed on relook)

- **Domain:** new `lib/JawnOS/Domain/TravelLook.pm`: `travel_look_key` (tile-cell key at the
  rounded zoom), `travel_look_save` (validates numbers, clamps zoom 1..20, writes `cache_set` with
  `context => 'travel_look'`, `warranty => '-1y'`), `travel_look_list` (reads rows, drops any whose
  `warranty < now`, newest first), `travel_look_contains`, `travel_look_context` (fixes and
  appointment sessions inside the box). Registered in `lib/JawnOS/Domain/Loader.pm` on its own
  `JawnOS::Domain::TravelLook` line.
- **Route:** `POST /manager/travel/look` (`action_99000`) saves the look from the engine's bounds
  (`nw_lat/nw_lon/se_lat/se_lon`, with `minLat/maxLat/minLon/maxLon` accepted too), its zoom and
  provider, and what the house knows about the ground; `GET /manager/travel/look` (`action_99001`)
  lists the live looks on this device.
- **Client:** `public/js/manager/travel.js`'s settle hook posts the look 1.2 s after the view
  settles (`travelLookSave`), skipping a cell already sent.
- **Docs/help:** the travel topic in `perl/help/topics_people.pl` names saved looks and their
  yearly refresh; this doc and the `docs/roadmap.md` single-home row.
- **Tests:** `t/2270-travel-looks.t`.

Exit: a Travel window that settles posts one look per tile cell, the row carries a one-year
warranty, a relook refreshes it, an expired row is not returned, and the travel topic names it.

### Slice 2 — Travel AI panel (ask about the map on screen)

- **Domain:** new `lib/JawnOS/Domain/TravelAi.pm`: `travel_ai_question` (trim, fold, cap at
  1000), `travel_ai_trim` (answer cap 4000), `travel_ai_context` (the bounded block: VIEW in
  words with the places in view, zoom and provider, the reverse-geocoded place name when one
  comes back, MEASURED MAPS IN VIEW with guesses marked, PLACES IN VIEW, SAVED LOOK's
  placed/fixes/visits counts, and honest "not derived yet" lines for usual paths and one-time
  spots), `travel_ai_system_prompt` (never invent a street, water body or property name; admit
  a gap), `travel_ai_ask` (asks the `travel_assistant` role, falls back to the Guide's model
  when unset, a plain "no Travel model is set" error when nothing is configured). Raw
  coordinates are never put in the context text: names and counts only. Registered in
  `lib/JawnOS/Domain/Loader.pm` on its own `JawnOS::Domain::TravelAi` line.
- **Route:** `POST /manager/travel/ask` (`action_99002`) takes `question`, the view bounds/zoom
  and provider; `travel_ai_facts` gathers the measured maps in view (with `travel_map_bounds`
  and hidden maps dropped), the measured places in view (`travel_place_list` +
  `travel_ai_view_has`) and the saved look for the same cell (`travel_look_list`). The model
  call runs in a child (`render_in_subprocess`), the Guide's pattern.
- **Panel:** `templates/travel/travel.html.ep` carries the layer (`#travel_ai`, the same title
  bar + close + stage shape as the other layers), opened from the toolbar's Travel AI button
  and from `travelViewMenu`'s "Ask about this ground" entry. `travel/10_ai_panel.js` holds the
  log, the input and the send; the index manifest names the part.
- **Roles/help/docs:** `travel_assistant` row in `templates/configure/plat_setting_list.html.ep`
  (Label "Travel (map questions)"); the travel topic in `perl/help/topics_people.pl` names the
  panel, the privacy rule and the panel part.
- **Tests:** `t/2271-travel-ai-ask.t`.

Exit: pressing Travel AI in a Travel window opens the panel, a question about the view answers with
the house's own facts about that ground (places, looks, fix counts) and never sends a raw coordinate
as text. Slice 2 is built and tested here; the model answer lands live after the branch is
enqueued.

### Slice 3 — Named place to ground (OpenStreetMap boundary lookup)

- **Domain:** new `lib/JawnOS/Domain/TravelPlace.pm`: `travel_place_clean_name` (trim, fold,
  drop control characters, cap 80), `travel_place_radius` (1..50 km, default 20 km),
  `travel_place_centre`, `travel_place_query` (four boundary-like tag groups — `boundary`,
  `leisure~park|nature_reserve|golf_course`, `landuse~forest|meadow|recreation_ground|conservation`,
  `natural~wood|wetland` — with `out geom` and an optional `around`), `travel_place_kind`,
  `travel_place_close_ring` (valid points, closing repeat), `travel_place_simplify` (even stride
  to ≤ 200 points, first point kept), `travel_place_area_m2` (planar shoelace about the first point),
  `travel_place_parse` (way geometry is one ring; a relation's `outer` members are polygons and
  `inner` rings are dropped — the plate model has no holes; nodes skipped; biggest area first,
  capped at 20), `travel_place_exact` (case/space-insensitive name match) and
  `travel_place_cache_key` (name|centre|radius). Registered in `lib/JawnOS/Domain/Loader.pm`.
- **Route:** `POST /manager/travel/place_shape` (`action_99003`) takes `name` and optional `lat`,
  `lon`, `radius`; validates the centre and radius, reads `cache_get` under
  `context => 'travel_place_shape'` bought with `warranty => '-7d'` (the branches cache pattern),
  else posts the query to Overpass, parses, caches, and answers
  `{ ok, name, places, exact, none }` — an empty answer says no boundary was found, never a
  guessed circle. Works out the whole boundary: it never invents one.
- **Tests:** `t/2272-travel-place-shape.t` — name cleaning, radius/centre validation, query tag
  groups and escaping, ring closing, 200-point cap, shoelace area, way/relation/node parse, inner
  ring dropped, exact match, cache key, route row and controller contract, travel topic.

Exit: "Warwick Conservation Area" returns its OSM boundary as polygon areas; no answer invents a
boundary when Overpass has none (it says so).

### Slice 4 — Place-derived home plate duty (auto start/stop on enter/leave)

- **Domain:** new `lib/JawnOS/Domain/TravelDuty.pm`: `travel_duty_behaviour` (placement
  `within|without`, action `start|record|stop`, safe defaults), `travel_duty_area` (valid polygon
  points, ring closed, capped at 200 points), `travel_duty_build` (validates app/name, normalises
  through `plate_normalize`, keeps `source => 'osm:<id>'` and `name`), `travel_duty_merge`
  (replace by uuid or append) and `travel_duty_ok` (ground present, reach > 0, areas non-empty,
  placement/action in the reader's vocabulary). Registered in `lib/JawnOS/Domain/Loader.pm`.
- **Route:** `POST /manager/travel/plate_from_place` (`action_99004`) takes `app`, `name` (or an
  explicit `areas` from slice 3), `placement`, `action`, optional `device`, `id`, `lat`, `lon`,
  `radius`. It looks the name up with `travel_place_shape_lookup` (the slice 3 helper, shared with
  the find route) when no `areas` are given; when several places share the name it answers them
  with `area_m2` so the person picks (a single exact match is the default). A hidden app, a bad
  ground, a bad placement/action writes nothing. On success it writes `home_plate_duties` through
  `setting_setter`, sets the app's base `home_plate` when there is none (`created`), relays to
  peers with `remote_relay_request`, and answers `{ ok, saved, app, name, plate, created }`.
- **Reuse, not a second geofence:** `navigation_automation` already reads `plate_ground_for` →
  `plate_fix_relation` → `appointment_writer` for every fix. This slice proves that path end to
  end for a polygon plate: a fix in the middle is `inside`, a far fix `outside`, and a loose fix
  on the edge stays `uncertain` instead of flipping.
- **Tests:** `t/2273-travel-place-duty.t` — behaviour defaults, area validation/closing/cap, build
  and refusal cases, merge by uuid, `navigation_automation`'s readers against the polygon, the
  route row/controller contract, travel topic.

Exit: a named place becomes a home-plate duty with one call, and a GPS fix inside the polygon
starts the app while a fix well outside stops it — the existing navigation automation doing the work.

### Slice 5 — Usual paths and one-time spots

- **Domain:** new `lib/JawnOS/Domain/TravelPaths.pm`: `travel_paths_cell` (~50 m grid cell about
  the latitude), `travel_paths_day` (UTC day of an epoch-ms moment), `travel_paths_fixes` (bounded
  read of the newest 5000 `continent` fixes in a 90-day window, with the session prefix before the
  first `-` and the day), `travel_paths_build` (cells seen on ≥ 3 distinct days are usual, an edge
  between consecutive fixes of one session walked ≥ 3 times and within 500 m is a usual edge, a
  cell seen on exactly one day and in no usual edge is once; each carries days/crossings, and an
  edge names both ends' centres so a line can be drawn), `travel_paths_summary` (fresh cache row
  `context => 'travel_paths'`, `subcontext => 'house'`, `warranty => '-1d'`, else build and store)
  and `travel_paths_named` (usual cells named by the nearest measured place within 2 km, else "an
  unnamed spot visited N days"; the once count). Registered in `lib/JawnOS/Domain/Loader.pm`.
- **Routes:** `GET /manager/travel/paths` (`action_99006`) reads the summary;
  `POST /manager/travel/paths` (`action_99005`) rebuilds it and answers the named form.
- **Tests:** `t/2274-travel-paths.t` — cell stability and range, day math, the usual/once split
  (4-day walk usual, one spot once, two days neither, parked jitter once not usual, a 5 km jump
  not an edge), bounded read, the cache row, named/unnamed places, route rows/controller, travel
  topic.

Exit: the house names the paths you take repeatedly and the spots you have visited once, and the
AI panel can cite them when you ask. Slice 5 adds the derivation and routes; the panel's context
reads `usual`/`once` when slice 2+5 meet in the roadmap's follow-up.

### Slice 6 — Guide, voice and help coverage

- **Guide tool:** `travel_query` (`perl/gb/guide_tools.jawncode`, regenerated into
  `perl/gb/guide_tools_generated.pl`) gains three read modes: `looks` (the saved Travel looks,
  optionally narrowed by `place`), `usual_paths` (the derived usual cells named by the nearest
  measured place, else unnamed) and `once` (the one-time spots). The read-only contract and the
  decline rules (weather, a person's visits) are unchanged; the runtime fallback in
  `perl/gb/03_engines_and_tools.pl` stays in step with the generated desc.
- **Domain:** `lib/JawnOS/Domain/GuideTravel.pm` gains `_guide_travel_looks`,
  `_guide_travel_spot_name` (nearest measured place within 200 m, else "an unnamed spot") and the
  three mode branches reading `travel_look_list` and `travel_paths_summary`. Registered in
  `lib/JawnOS/Domain/Loader.pm` on its existing `GuideTravel` line.
- **Help:** the travel topic names the Guide's saved-looks, usual-paths and one-time-spots reads.
- **Tests:** `t/1381-travel-query.t` extended with the new modes; the jawncode guard
  (`scripts/jawncode_emit_registry.pl --guard`) and `t/628`, `t/639` stay green.

Exit: "what places have I only been to once?", "where do I usually walk?" and "what maps have I
saved?" answer from the Guide with the same facts the panel shows, and the travel help topic
describes the panel.

---

## 5. Open questions (record the answer when a slice reaches them)

1. **Look granularity:** one row per tile cell at the rounded view zoom, or one per measured map?
   Proposed: per tile cell (slice 1), because it also covers tile-only ground with no measured map.
2. **Shared looks across machines:** proposed per-device at first (slice 1), then shared
   (`cache_context_shared`) once the privacy read is agreed. Confirm with `known_places`.
3. **Place plates and hidden apps:** a plate is created on a specific app; refuse hidden apps as
   `/manager/travel/plate` already does.
4. **Overpass availability:** the branch lookup already depends on Overpass; a place boundary that
   Overpass cannot answer should say so, not fall back to a guessed circle.
5. **Model choice for the Travel AI panel:** a dedicated `travel_assistant` role or the existing
   `help_assistant` with a Travel brief? Proposed: a dedicated role so a mapping model can be
   picked without changing the Guide, with `help_assistant` as the documented fallback.
