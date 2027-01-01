# Design — a general design workbench inside JawnOS

> **Entry point:** `docs/roadmap.md`. **Status:** active — planned 2026-12-31; 17 slices seeded with write paths, dependency edges and estimates.
> **Single home:** the Design app, its kernel (document, sketch, views, analysis, library, packs),
> the domain packs and the fabric/contract handoff packets. Bench instruments are their own
> roadmap (`docs/bench-roadmap.md`); Marker owns raster painting; Studio owns audio.
> **Not this season's critical path.** The season plan stays `docs/roadmap.md`.
>
> **Layout and projects (2027-01-01, job 00001228):** `templates/design.html.ep` and `public/js/manager/design/` follow Marker's two-rail pattern: a left Tools rail (Sketch, Layers, Entities, Parameters, Packs, underlay/trace), the 2D/3D/Sheet/Graph stage in the centre, a right Project rail (name, units, pack, Save/New/Save project/Open project/Open as drawing, Projects list, Analysis, Part library) and the AI consultant chat docked at the bottom of the stage with a visible chat log (`public/js/manager/design/07_projects.js`, `06_consultant.js`). The chat log rows ride the design document (`doc.consultant_log`, up to 100 rows and 4 KiB each, escaped on render with quiet timestamps) so Save, project Open and reload restore the conversation, and New clears it (job 00001243); the project delete button carries a translated accessible name and the rails, stage and dialog keep a visible keyboard focus ring in `public/css/manager.css`. Design projects save and open like Studio's songs through `lib/JawnOS/Domain/Design.pm` (`design_project_*`, appointments `type='design'`, `design last_project`) and routes `POST /manager/design/project/save` (action_44908), `GET /manager/design/projects` (44909), `GET /manager/design/project/load` (44910), `POST /manager/design/project/delete` (44911) and `GET /manager/design/last_project` (44912); the shared Marker session handoff is kept. **Keyboard and accessibility charm polish (2027-01-01, job 00001251):** Ctrl/Cmd+S Save, Ctrl/Cmd+Shift+S Save project, Ctrl/Cmd+O Open project dialog, Ctrl/Cmd+N New, Alt+1..4 view tabs, Enter sends in the chat (Shift+Enter newline), Escape closes the project dialog; the view tabs are ARIA tabs with `aria-selected`, rail/dialog controls carry `aria-expanded`/`aria-controls`, the project dialog traps focus and restores it to Open project with ArrowUp/ArrowDown/Home/End list navigation, `:focus-visible` rings cover the chat log too, chat row colours use theme-safe tints with `var(--ink)` text (no hard-coded dark plates), rail heads are sticky, and `prefers-reduced-motion` turns transitions off. The `perl/help.pl` `keyboard_shortcuts` 'design' row is a named remainder while `perl/help.pl` is held by claim 00000039 (Jimi Hendrix, jobs 00001236/00001247).

A person draws a house, an e-bike, a circuit or a t-shirt on paper in **Marker**, and wants to
turn it into something a contractor, fabricator or seamstress can **make** — with real units,
a 3D mockup, calculations that hold up, and neutral files (PDF, DXF, STL/3MF, Gerber, AAMA).
This roadmap adds that as a new app named **Design**, a small domain-agnostic kernel plus
pluggable **packs**, reusing Marker's canvas, three.js, the AI seams and the house's storage
rather than building a second paint board or a CAD kernel.

---

## 1. Charter

1. **Design is its own app, one click from the drawing.** The paper drawing stays a Marker
   raster layer; Design opens the same project with the drawing as its underlay, and
   "Open as drawing" goes back. Continuity is the shared project record, not the same page.
2. **A small kernel, general by construction.** The kernel knows no product: a typed
   entity–relation document, SI quantities and units, named parameters, derived values,
   an analysis registry, a rule runner, generators, libraries, exporters and undoable AI ops.
3. **Packs are data, not kernel code.** A pack declares its entity schema, which **model
   primitives** it composes (mass/CG, DC power, thermal, beam, motion, acoustics, geometry
   math, graph rules), its rules, its views, libraries and exporters. A new domain should
   mostly be a pack definition plus at most one new primitive.
4. **The calculations are deterministic; the AI is the consultant.** Physics/solvers compute
   every number with units, assumptions and provenance; the consultant panel reads the design
   and results, proposes part swaps, parameters and scenarios through undoable design ops,
   and never writes a derived value or claims validation.
5. **Propose, don't guess.** Parts carry per-field provenance (`datasheet` / `measured` /
   `guessed`) and a source; a missing value stays unknown; an AI reading of a spec PDF, site
   or photo returns candidates with quotes for the person to confirm.
6. **Everything a maker receives is a packet.** Dimensioned PDFs, BOM/cut list, Gerber and
   drill, STL/3MF/GLB, DXF/AAMA/SVG, configs, a cable/parts schedule and an engineering
   summary sheet with assumptions — plus the honest footer that it is not a permit set.

---

## 2. Decisions recorded (2026-12-31)

| Question | Decision |
| --- | --- |
| Own app or a Marker mode | **Own app `Design`**, with the "Design this drawing" ↔ "Open as drawing" handoff on the shared project record |
| Units | SI stored internally (mm, kg, s, A, J, W, N); display/entry **default cm**, per-design dropdown mm/cm/in, per-field override |
| Domain order | **House → PCB + enclosure → network → sewing → vehicles** (after the kernel slices) |
| Vehicles scope | **Workshop class** (e-bike, go-kart, trailer, robot, camper, stitch-and-glue hull); Class-A surfacing, CFD, FEA, crash, suspension kinematics explicitly later / not in the kernel |
| Network pack | Aimed at **customer networks**; device library starts **blank**, not seeded from the house roster |
| Analysis scope | **Tier 0 closed form + Tier 1 lumped simulation** per pack; Tier 2 field solvers (FEA/CFD/EM/crash) out of scope |
| Example products | **e-bike, speaker cabinet, shelf/house** are acceptance examples only — the kernel and primitives stay product-neutral |
| Consultant | Panel inside Design, after the first pack with analyses (house) |

---

## 3. What already exists (do not rebuild)

| Need | Existing code |
| --- | --- |
| Raster paint board, layers, frames, undo/redo, zoom/pan, Stylus | `public/js/manager/marker.js` + `public/js/manager/marker/01_painting.js`…`06_ai_draw.js`, `templates/marker.html.ep` |
| Portfolio save, save to appointment, sessions (JSON of layers) | `lib/JawnOS/Controller/manager_misc13.pm:346-410`, `lib/JawnOS/Manager/Part35.pm:459` (`marker_sessions`, `marker_session_store`) |
| Image/photo capture and upload | Camera app (`public/js/manager/camera.js`, `POST /manager/camera/photo`) |
| AI text→canvas operations, played back op-by-op with per-op undo | `marker_ai_toolkit`, `marker_ai_plan_validate`, `marker_ai_toolkit_prompt` (`lib/JawnOS/Domain/Evaluation.pm:1842`, `:1968`, `:2091`), `06_ai_draw.js` |
| Image generation/editing models, chat with image parts, vision role | `lib/JawnOS/Domain/Ai2.pm` (`ai_chat_parts:2954`, `image_url` parts `:882-894`, capability filter `:673`); role `visual_assistant` |
| 3D rendering in the browser | `public/js/three.min.js` (vendored, ~600 KB), lazy-load pattern in `public/js/manager/travel/03_near3d.js:1-40` |
| App page, route, registry, help topic, Guide capability | `docs/AGENTS-agents.md:298-301`; JS parts `t/63-js-parts.t`; routes `t/58-route-contract.t`; help `t/11-help.t`; capabilities `%CAPABILITY_POLICY` in `perl/help.pl` + `app_actions.jawncode` |
| Guarded web fetch, PDF parsing, cache | `subs::url_public_http_ok`; Office/PDF path (`lib/JawnOS/PDF/Store.pm`); `subs::cache_set`/`cache_get` (note: `cache_get` does not check warranty — filter it) |
| Rust engine crates (audio/video/jawnql/web) | `engine/crates/*`, `scripts/build_engine.pl --if-stale` |
| Roadmap slices and board seeding | `scripts/roadmap_slices.pl`, `scripts/roadmap_jobs_seed.pl`, `docs/roadmap-slices.md` |

---

## 4. Architecture

### 4.1 The design document

One JSON **Design** stored beside the Marker session and referenced from the `appointments`
file list the way a session is:

```
Design { name, units, layers: [ {kind:"raster", ref}, {kind:"sketch", geometry, constraints} ],
         features: [ {kind:"extrude", sketch, height, op:"add"|"cut"} ],
         entities: [ {type, id, props, relations, provenance} ],      // the pack's typed graph
         params:   { name: {value, unit, expr?} },                    // named parameters
         pack:     { house | board | network | pattern | vehicle },
         variants: [ {name, overrides} ], exports: [...] }
```

- **SI internally**; the unit dropdown is display and entry only.
- **Entities are a typed graph** (the same store holds walls/rooms, footprints/nets, devices/
  links, pieces/seams, assembly parts); geometry is a property of some entities, not the root.
- **Provenance rides each value**: `datasheet` (with source/revision/page/quote), `measured`
  (with device/calibration/time), or `guessed`; unknown is a value, not zero.
- **Derived values** (analyses) are stamped with the analysis version, inputs and assumptions;
  an input change marks them **stale** until re-run. They are never hand-edited.

### 4.2 Views (three shared views, not one per pack)

| View | Used by | Notes |
| --- | --- | --- |
| **2D sketch** | every spatial pack and the network diagram | Marker's canvas and layers, calibrated underlay, units, grid/snap, constraints, dimensions |
| **3D viewport** | house, PCB + case, vehicles, sewing mannequin later | three.js (lazy), orbit/pan/zoom, section/dollhouse, extrude + Boolean cut |
| **Table / sheet** | all packs | BOM, measurements, IP plan, cut list, analysis results, scenarios |
| **Graph** (added with the network pack) | network, schematic, plumbing | node/edge topology with layout; the same entity graph rendered |

### 4.3 Kernel responsibilities

Document + revisions + variants/scenarios; quantities and units; parameters and expressions;
entity–relation graph; analysis registry and model primitives; rule runner; generators
(deterministic derived artefacts); part/material library; exporter registry; packet builder;
undoable AI **design ops** (the same play-back pattern as `marker_ai_toolkit`); the
consultant panel context; help topics and Guide capabilities.

### 4.4 Model primitives (general, product-neutral)

| Primitive | Used by (examples) |
| --- | --- |
| Mass & centre-of-gravity roll-up | e-bike, shelf, vehicle, robot |
| DC power/energy/battery (Wh, C-rate, range, charge time) | e-bike, handheld, outlet relay, solar |
| DC circuit / voltage drop / wire & fuse sizing | e-bike, PCB, amp, outlet |
| Force / moment / beam deflection (table-based) | furniture, house, rack, trailer, bracket |
| Lumped thermal | motor, amplifier, battery, PCB, enclosure, house |
| Longitudinal motion (Tier 1) | e-bike, vehicle, robot |
| Acoustic basics (Helmholtz, cabinet volume, power/heat) | speaker cabinet, amplifier |
| Geometry math (offset, area, volume, clearance) | all spatial packs |
| Graph / flow rules (connectivity, capacity, loops) | network, schematic, plumbing |

An e-bike is an assembly of mass + battery + DC circuit + motion + thermal; a speaker cabinet
is geometry + acoustic + thermal; a shelf is geometry + beam + mass; a house is geometry +
thermal + beam + DC/AC rules; a network is graph + flow.

### 4.5 Where code lives

- **Design app page**: `templates/design.html.ep`, `public/js/manager/design.js` + lazy
  `public/js/manager/design/NN_*.js` parts (2D sketch, 3D, graph, table, library, analysis,
  consultant); routes under `/manager/design/...`; controller actions in a new controller.
  The Pack select offers the declared pack ids (`house`, `board`, `network`, `sewing`,
  `vehicle`), each loading `public/js/manager/design/packs/<id>.js`; Generic is the empty
  choice, and the design help topic names the same ids.
- **Geometry / analysis numerics**: start in browser JS where it is cheap and testable;
  Tier-1 simulation and heavy CSG/export move into a new Rust crate `engine/crates/jawn-geom`
  beside the existing engines when the first ODE analysis lands (`scripts/build_engine.pl
  --if-stale`). Formulas live in exactly one place.
- **Library**: a new synced table in `database/schema.sql` (parts with JSON characteristics,
  per-field provenance, source), schema documented via `scripts/agent_help.pl --schema`.
- **Marker**: one button, "Design this drawing", and shared project record read/write only.

### 4.6 Honest limits (kept on the roadmap)

- Tier 0–1 numbers guide decisions; they do not replace a prototype or a qualified reviewer.
- Contractor packets are **drawings + bill of materials, not a permit set**; structural
  sizing and stamped drawings need a licensed designer/engineer.
- PCB DRC checks manufacturing rules and netlist connectivity, not electrical correctness;
  footprints must match real parts; >2 layers, impedance, SMD placement are later.
- Fitting a garment needs a muslin; 3D drape is approximate; embroidery stitch formats are a
  separate later pipeline.
- AI tracing/proposing is assistive; the person confirms; photos/PDFs leave the machine only
  to the configured model, as Marker AI already does.
- We produce STL/3MF; slicing stays in the printer's slicer. No FEA, CFD, EM, crash or
  suspension-kinematics solvers in the kernel.

---

## 5. Build slices

The sections below are parsed by `scripts/roadmap_slices.pl` into child jobs. Slices 1-8 and 10-13 are built; 9, 14 and 15 are landing; the rest are proposed open work.

### Slice 1 — Design app shell and shared project record

**Estimate:** 5d

**Status:** 1a app shell built (page, routes, controller, JS shell, lazy maps, help topic, `t/2328-design-app-shell.t`); 1b shared project record landed (v0.1.8368). **1a** is the app shell (template, route,
controller, JS shell, lazy maps, help topic). **1b** is the shared project record:
`lib/JawnOS/Domain/Design.pm` (`subs::design_document_v1`, `subs::design_load`,
`subs::design_save`, `subs::design_pack_contract`, `subs::design_pack_validate`), the
Design document v1 kept in the Marker session row's `design` key (a Marker autosave
merges the existing session so it never drops that key), and the "Design this drawing" /
`?session=<uuid>` handoff with Marker.

- **App page:** add `templates/design.html.ep`, route `/manager/design`, registry entry and a
  help topic (`perl/help/topics_apps.pl`); JS `public/js/manager/design.js` + lazy parts
  (three.js and heavy editors loaded only when a view opens); the three lazy-app maps
  (`lib/JawnOS/Manager/Core1_tables_hooks.pm`, `t/63`).
- **Shared project record:** extend the Marker session/document store (`marker_sessions`,
  `marker_session_store`, `lib/JawnOS/Manager/Part35.pm:459`) with a `design` section; a
  Design document v1 (SI units, per-design unit dropdown default cm, `raster` ref layers and
  one `sketch` layer with geometry/constraints, `entities`, `params`, `pack`, `variants`,
  `exports`).
- **Pack contract skeleton:** define the kernel↔pack contract (entity schema, primitives,
  rules, views, libraries, exporters and auto-registration of a pack JS part) so pack slices
  never edit kernel files; slice 17 verifies and documents it.
- **Handoff:** Marker gains a **"Design this drawing"** button (opens Design on that record
  with the drawing as underlay); Design has **"Open as drawing"** back. Portfolio/save to
  appointment keep working through the existing routes.
- **Tests:** new `t/` test claiming the template/JS/route; `t/58-route-contract.t`,
  `t/63-js-parts.t`, `t/11-help.t`, `t/56-image-formats.t` and `t/358-marker-ui.t` stay green;
  help topic updated in the same commit.

Exit: a Marker drawing opens in Design as a shared project with its raster underlay, saves
and reopens the design document beside it, and "Open as drawing" returns to Marker.

### Slice 2 — 2D sketch and constraint solver

**Estimate:** 5d

**Status:** built — `lib/JawnOS/Domain/Design/Sketch.pm` (entities, deterministic LM
constraint solver with conflict/over-constrained refusal, snap, dimensions, trim/extend,
delete/move) and `public/js/manager/design/01_sketch.js` (tools, constraints, selection,
undo/redo, dimensions); `POST /manager/design/sketch` (action_44895). Tests:
`t/2336-design-sketch.t`.

- **Tools:** line, rectangle, circle, arc, polyline, point; grid/snap (grid, endpoint, mid,
  intersection), origin and named-parameter dimensions shown in the design's unit.
- **Constraints:** horizontal, vertical, coincident, parallel, perpendicular, equal, distance,
  radius/angle; a deterministic solver with a tolerance; a conflict/over-constrained state the
  person can see and undo.
- **Editing:** handles, move/trim/extend, delete, selection; undo/redo on the same history
  pattern Marker uses; edits recompute dependent features and mark analyses stale.
- **Tests:** solver unit tests (convergence, conflict, over-constraint), geometry round-trip
  through the document JSON, and a JS-level pin of the tool behavior.

Exit: a sketch drawn with dimensions and constraints solves deterministically, survives save
and reload, and an over-constrained sketch is refused with a visible reason.

### Slice 3 — Sketch ingestion and calibration

**Estimate:** 3d

- **Underlay:** add a picture/photo (Camera app, portfolio, file) as an underlay with
  scale/rotate/translate; **two-point calibration** (pick two points, type the real distance)
  producing the px→mm transform; a calibration block is mandatory before dimensions are trusted.
- **Trace assist:** deterministic clean-up (threshold, straighten, snap 90°, close loops) and
  an optional vision-model read (`visual_assistant` role through `ai_chat_parts` image parts,
  `lib/JawnOS/Domain/Ai2.pm:882-894`) returning JSON primitives in the calibrated frame.
- **Proposals:** every assisted result lands as **candidate geometry** the person accepts,
  corrects or discards; nothing writes straight into the model. The request sends the photo
  (crop) and the prompt only to the configured model; privacy rule recorded in the help.
- **Tests:** calibration math, candidate accept/discard, a mocked vision response validated
  against the primitive schema (`marker_ai_plan_validate` pattern).

Exit: a photographed sketch is calibrated, traced into editable primitives and accepted or
corrected by the person, with the photo kept as the underlay layer.

**Status:** built — `lib/JawnOS/Domain/Design/Ingest.pm` (`subs::design_ingest_handle`, `design_ingest_*`): the underlay picture layer (`doc.ingest.underlay` + the raster layer), two-point calibration (`design_ingest_calibration`, `design_ingest_px_to_mm` / `mm_to_px`: uniform scale and rotation, p1 to the origin), the mandatory calibration check (`design_ingest_calibration_check`), deterministic trace assist (grayscale grid threshold to ink loops, Ramer-Douglas-Peucker simplify, straighten with a 90 degree snap, endpoint close, px to mm), primitive validation (`point line circle arc polyline`, the `marker_ai_plan_validate` pattern of checking a model reply as data), the optional vision read through `subs::ai_chat_role` (role `visual_assistant` else `help_assistant`, image part, mockable reply), candidate geometry (add / accept / correct / discard; only accept calls `design_sketch_add`) and `POST /manager/design/ingest` (action_44906). `public/js/manager/design/02_ingest.js` is the Underlay and trace fold: file picker, rotate, pick two points, calibrate, trace, vision read and the candidate list with Accept / Correct / Discard. Tests in `t/2350-design-ingest.t`.

### Slice 4 — 3D view and extrude

**Estimate:** 4d

**Status:** built — `lib/JawnOS/Domain/Design/Geometry.pm` collects the closed sketch loops (line chains, closed polylines, circles as 24-gons), triangulates and extrudes them into prisms, applies Boolean add/cut with a deterministic BSP CSG, and builds an indexed mesh with volume and bounds; it exports binary STL, OBJ and glTF 2.0 GLB and parses each back. `POST /manager/design/geometry` (`subs::design_geometry_handle`, action_44897) serves the mesh, loops and base64 export to `public/js/manager/design/03_view3d.js`: the lazy three.js viewport (orbit/pan/zoom, section and dollhouse clipping, extrude add/cut, STL/OBJ/GLB download). Golden numbers, determinism, round-trip parses and the lazy-load guard live in `t/2337-design-geometry.t`. The viewport enables `localClippingEnabled` so section/dollhouse `clippingPlanes` apply, disposes replaced geometry/materials (and on hide), resizes with the panel through `ResizeObserver`, coalesces orbit/pan/wheel renders with `requestAnimationFrame`, and only updates clipping planes on a section/dollhouse toggle; the geometry `view`/`mesh` dispatcher caches meshes by a canonical document digest (bounded, 16 entries) so a repeat view skips the CSG build and returns identical mesh bytes.
- **Features:** extrude a closed sketch (prism), Boolean add/cut against existing solids,
  sketch planes and origin; the 2.5D scope (not NURBS/freeform).
- **Viewport:** three.js lazy-loaded (`public/js/three.min.js`), orbit/pan/zoom, section and
  dollhouse views; per-pack display hints (wall thickness, component height).
- **Export:** STL (binary), OBJ and GLB written from the mesh, attached to the design and
  offered in the packet; export files stored in the design folder like Marker images.
- **Tests:** mesh determinism from a fixture document, STL/OBJ/GLB round-trip parse, and the
  lazy-load guard.

Exit: a sketch extrudes to a solid, a cut subtracts, the three.js view orbits it, and STL,
OBJ and GLB export from the same document deterministically.

### Slice 5 — Quantities, parameters and the analysis kernel

**Estimate:** 5d

**Status:** 5a kernel built in `lib/JawnOS/Domain/Design/Analysis.pm`: quantities and units (SI factors, house unit names), named parameters with expressions, the analysis registry with the ten general primitives and declared inputs/outputs/assumptions, derived records that are read-only and marked stale on an input change, the advisory rule runner (seven rules), variants (clone, set an input, compare as a delta, keep or discard), the engineering summary sheet and its packet attachment, and `POST /manager/design/kernel` (`subs::design_kernel_handle`). 5b is the analysis panel `public/js/manager/design/04_analysis.js` (landed, no JS formula mirror). Golden numbers live in `t/2329-design-analysis.t`; the sketch edits of slice 2 mark derived analyses stale.
- **Quantities/units:** a kernel quantity type (dimension + unit) with SI storage and the
  design's unit dropdown table; a formula cannot mix dimensions.
- **Parameters and derived values:** named parameters with expressions; derived outputs carry
  analysis id/version, inputs, assumptions, timestamp and a `stale` flag on input change;
  derived values are read-only.
- **Analysis registry and primitives:** register the general primitives (section 4.4) with
  declared inputs, outputs and assumptions; packs map their parameters to them. Rule runner
  for advisory checks with a severity.
- **Scenarios/variants:** clone a variant, change inputs, run, compare in a delta table; keep
  or discard. An **engineering summary sheet** joins the packet builder.
- **Tests:** unit/dimension tests, a golden-number test per primitive, stale/recompute
  behavior and a variant compare fixture; no JS/Rust formula mirror.

Exit: parameters drive derived analyses with units and assumptions, input changes mark
results stale, variants compare, and the summary sheet renders into a packet.

### Slice 6 — Part library and spec capture

**Estimate:** 4d

**Status:** built — `lib/JawnOS/Domain/Design/Parts.pm` (`subs::design_parts_handle`, `design_part_*`),
`POST /manager/design/library` (action_44907), the synced `parts` table in `database/schema.sql` (per-field provenance, source,
revision, source date, starter packs, guarded URL/text/photo capture into a
quote-carrying candidate (the `candidate_photo` op calls the house vision role,
`visual_assistant` else `help_assistant`, and is mockable for tests), review acceptance, BOM, and a changed part marking its
design's analyses stale through the analysis kernel); `public/js/manager/design/05_library.js`
is the thin review panel.

- **Library:** a synced `parts` table (category, manufacturer, MPN, description, photo,
  electrical/mechanical parameters with units, interfaces/pins, footprint, cost/supplier) with
  **per-field provenance** and source; a blank default plus small shipped starter packs
  (passives, connectors, standard beams/fasteners, fabric/trim, common e-bike kit parts).
- **Spec capture:** give a URL, PDF or label photo → guarded fetch (`subs::url_public_http_ok`),
  cache a summary (`cache_set`, honoring warranty), PDF text extraction (Office/PDF path) or
  the vision role → a **candidate part** where every field carries a quote/page and anything
  unstated is unknown → a review sheet to tick/edit/accept → saved with source, revision and
  date. Facts + link are stored, not the PDF.
- **Use:** analyses and the BOM read library parts; changing a part re-runs its analyses.
- **Tests:** provenance validation (no guessed value may be `datasheet`), quote-required
  candidates, library schema/agent-help output, and a mocked PDF/URL/photo extraction.

Exit: a part can be created by hand or from a PDF, URL or photo as reviewed candidates with
quotes and provenance, and analyses/BOM use the saved record.

### Slice 7 — House plan model and walls

**Estimate:** 4d

**Status:** built — `lib/JawnOS/Domain/Design/Pack/House.pm` (house pack schema and
`subs::design_pack_validate`; walls, openings and storeys in the document's entity
graph; room detection from closed wall faces with T-junction splitting and areas in
the design unit; snap; equal opening spacing; the four advisory rules; dimensions) and
`public/js/manager/design/packs/house.js` (registers the `house` pack, plan tools,
wall/opening/room drawing, area labels). `POST /manager/design/house` (action_44896).
Tests: `t/2338-design-house.t`.

- **Pack schema:** walls (centreline, thickness, height, type), rooms (auto-detected closed
  faces with name and area), openings (door/window inserted on a wall with size), storeys.
- **Editing:** plan drawing with snapping/constraints (H/V, angle, equal spacing), room area
  labels, wall joins, dimension tool; the 2D view only (3D in slice 8).
- **Rules:** advisory checks (open/unclosed room, wall with no thickness, opening wider than
  its wall, storey height outside a configured range).
- **Tests:** room detection from a fixture plan, area math in the design unit, rules and
  round-trip of the house pack document.

Exit: a calibrated floorplan is drawn or traced as walls, openings and rooms with areas and
advisory checks, saved in the shared design document.

### Slice 8 — House 3D, analyses and the contractor packet

**Estimate:** 4d

**Status:** built — `design_house_solids` extrudes each wall from its centreline and thickness to its height at the storey elevation, cuts every door and window with the kernel CSG, and closes the shell with a floor slab and a flat roof slab; `export_solids` writes GLB. `design_house_analyses` records four derived analyses (floor/wall/envelope areas, wall mass, lumped heating load, header deflection) with assumptions and the not-a-permit-set note, and the rule runner flags an over-deflected header. `lib/JawnOS/Domain/Design/Packet.pm` builds the contractor packet: plan and elevation PDF sheets (JawnOS::PDF), room and opening schedules, the study/plate cut list, assumptions, the engineer-review notice and the slice 5 engineering summary sheet. The house pack JS adds the House 3D, House analyses, Contractor packet and House GLB buttons in the Sheet view. Tests: `t/2341-design-house-packet.t` (opening cuts, golden numbers, packet contents).
- **3D:** walls extruded with thickness/height, openings cut, floor and simple roof shell,
  dollhouse and section views, GLB export.
- **Analyses:** mass/area roll-up (primitive), a beam/span table check for openings/headers,
  a lumped heating-load estimate from envelope areas — each with assumptions and a
  **not a permit set** disclaimer.
- **Packet:** dimensioned plan and elevation PDFs (mm + chosen unit), room and opening
  schedules, study/plate cut list, assumptions and engineer-review notice; the engineering
  summary sheet from slice 5.
- **Tests:** PDF sheet generation fixture, opening-cut geometry, analysis golden numbers and
  the packet contents list.

Exit: a house design produces an extruded 3D model, analyzed estimates with assumptions, and a
downloadable contractor packet that clearly states what needs licensed review.

### Slice 9 — Design consultant panel

**Estimate:** 3d

**Status:** built — `lib/JawnOS/Domain/Design/Consultant.pm`: the structured context (entities, evaluated parameters, derived analyses, rule findings, parts, selected entities), plan validation on a copy (set_parameter, run_analysis, recompute_analysis, add_entity, edit_entity, delete_entity, propose_scenario, compare_scenario, run_rules, propose_part; derived writes refused as `derived_value_forbidden`), applying one op at a time with undo snapshots, scenario propose/compare via the variant delta, safety and privacy notes, a mockable model call through `subs::ai_chat_role` (role `design_assistant` else `help_assistant`), and `design_consultant_handle` for `POST /manager/design/consultant` (action_44901). `public/js/manager/design/06_consultant.js` is the Consultant fold (prompt, Ask, validated plan with verify-with-a-professional badges, Apply / Apply all / Discard / Undo). Tests in `t/2348-design-consultant.t`.
- **Panel:** the AI console pattern (model picker, prompt, Stop/Cancel, status naming the
  model) inside Design, like Marker's AI fold; roles via `subs::ai_chat_parts` and the house
  role config.
- **Context:** reads the design document, selected entities, part records with provenance, and
  the latest analysis results/warnings — the structured design, not a screenshot.
- **Design ops:** an undoable op set (add/edit/delete entity, set parameter, swap part,
  propose a scenario, run an analysis) validated like `marker_ai_plan_validate` and played
  back one op at a time on the undo stack. The consultant **never** writes a derived value.
- **Scenarios and limits:** it can propose a variant and compare results; safety-critical
  items carry a verify-with-a-professional warning; a datasheet/label photo read becomes a
  candidate part record (slice 6) for confirmation.
- **Tests:** op validation (a derived-value write is refused), undo per op, mocked model
  responses, privacy rule in the help topic.

Exit: the consultant answers questions about the open design and its results, proposes edits
only as undoable ops, and cannot write a computed value.

### Slice 10 — Board editor (PCB pack)

**Estimate:** 5d

**Status:** built — `lib/JawnOS/Domain/Design/Pack/Board.pm` (through-hole footprint
library: resistor, capacitor, diode, LED, DIP IC, header, jack, switch, relay, terminal;
board outline and 2-layer profile; placement with rotation/side/nets; traces and vias;
connectivity from copper with net grouping and ratsnest; DRC rules min_trace_width,
min_space, min_drill, pad_to_edge, unrouted_nets; BOM; snap) and
`public/js/manager/design/packs/board.js` (registers the `board` pack, Board size/Part/
Trace/Via/Board select/DRC/Delete tools, board/pad/trace/via/ratsnest drawing).
`POST /manager/design/board` (action_44898). Tests: `t/2339-design-board.t`.

- **Board model:** outline/edge cuts, copper top, copper bottom, silkscreen, drill; board
  layer stack-up profile (starter: 2-layer fabricator rule profile).
- **Library and placement:** through-hole-first footprint library (resistor, capacitor,
  diode, LED, DIP IC, header, jack, switch, relay, terminal block); placement with
  rotation/side; pad and footprint properties.
- **Routing:** traces with width/clearance, vias, net labels and a connection table; ratsnest
  from connectivity; connectivity extraction from copper; DRC against the rule profile
  (min trace/space, drill, pad-to-edge, unrouted nets).
- **Tests:** footprint fixture, connectivity from a small board fixture, DRC pass/fail cases
  and a Gerber-independent geometry round-trip.

Exit: a board outline, footprints, copper and drill are editable, connectivity produces a
netlist and ratsnest, and DRC reports rule violations with locations.

### Slice 11 — PCB outputs and the enclosure

**Estimate:** 4d

**Status:** built — `lib/JawnOS/Domain/Design/Pack/BoardOutput.pm`: Gerber RS-274X for
outline, copper top, copper bottom and silkscreen with a parser that reads each
layer back and checks it agrees with the board model; Excellon drill with a
parser check; the 2-layer fabricator profile check (0.15 mm trace/space, 0.3 mm
drill); the enclosure generator (shell, lid, four standoffs, a cutout for each
port at the board edge) with deterministic STL and 3MF export; the assembly
drawing PDF, BOM CSV and the packet (Gerber zip, drill, BOM, assembly, STL, 3MF,
build notes and assumptions). Board pack ops gerber/gerber_check/drill/drill_check/
fab_check/enclosure/stl/3mf/assembly/bom_csv/packet in Board.pm; board.js gains
Outputs and Enclosure buttons. Tests: `t/2342-design-pcb-outputs.t`.

- **Outputs:** Gerber RS-274X per layer, Excellon drill, BOM (from the library), assembly
  drawing PDF; a parser that reads the written Gerber/drill back and checks it agrees with the
  board model; a fabricator-rule profile check (starter: a common 2-layer fab).
- **Enclosure generator:** from the board outline, component height envelope and declared
  ports (jacks, switches, LEDs, USB, vents) build a parametric case (shell, lid, standoffs,
  bosses, cutouts) as 3D features; STL/3MF export and the 3D view.
- **Packet:** Gerber zip, drill, BOM, assembly PDF, case STL/3MF and a simple build notes
  sheet; assumptions listed.
- **Tests:** Gerber/drill round-trip parse, enclosure geometry from a fixture board, port
  cutout placement and export determinism.

Exit: a board design produces Gerbers, drill, BOM and assembly PDF that round-trip check, plus
a 3D-printable enclosure fitted to the board and its ports.

### Slice 12 — Graph view and the network pack

**Estimate:** 4d

**Status:** built — `lib/JawnOS/Domain/Design/Graph.pm` (design_graph_data:
entities as nodes, connector entities and relations as edges;
design_graph_layout: deterministic breadth-first layering; design_graph_svg
and design_graph_pdf: the diagram as SVG and as a PDF through
JawnOS::PDF; design_graph_move: a dragged node's x/y stored on the entity;
POST /manager/design/graph action_44902) and
`lib/JawnOS/Domain/Design/Pack/Network.pm` (network pack declaration;
device/interface/link/VLAN/subnet/address/DHCP range/route/room/rack/port
entities with the blank device library; advisory rules subnet_overlap,
duplicate_address, gateway_outside_subnet, link_missing_device,
vlan_consistency, loop_spof, port_capacity, link_vlan_mismatch and
link_speed_mismatch; the IP plan and cabling schedule with CSV and PDF, a
config template per vendor type and the packet; POST /manager/design/network
action_44900). `public/js/manager/design/02_graph.js` is the Graph view
(canvas nodes and edges, deterministic layout, drag to move, node detail
pane, Export SVG/PDF) and `public/js/manager/design/packs/network.js` the
Network pack (Device, Link, VLAN, Subnet, Address, DHCP range, Route, Rules,
IP plan, Cabling, Config, Packet, Delete tools; sketch canvas devices and
links). Graph view, help topic and docs/design-roadmap.md slice 12 status /
Tests: `t/2344-design-network.t`.

- **Graph view:** the kernel's entity graph rendered as nodes and edges with automatic layout
  and manual drag; selections and detail panes shared with the table view; export to SVG/PDF
  diagram.
- **Network pack (customer networks, blank library):** devices (router, switch, access
  point, server, workstation, camera, printer, PD/Ubiquiti/generic types), interfaces, links
  (type, length, run path), VLANs, subnets, IP plan (addresses, DHCP ranges), routes/rules,
  rooms/racks/ports.
- **Rules:** subnet overlap, duplicate address, gateway outside subnet, link to a missing
  device, loop/single point of failure, port capacity and VLAN consistency; advisory
  capacity/bandwidth checks.
- **Generators/exports:** IP plan and cabling schedule (table + PDF), a device config template
  per vendor type, and the diagram.
- **Tests:** graph document round-trip, each rule's pass/fail fixture, IP-plan generation and
  config-template golden output.

Exit: a customer network is modelled as devices, links, VLANs and subnets in the graph view,
the rule runner flags real mistakes, and the packet carries an IP plan, cabling schedule,
configs and a diagram.

### Slice 13 — Measurements, garment blocks and the piece editor (sewing pack)

**Estimate:** 4d

**Status:** built — `lib/JawnOS/Domain/Design/Pack/Sewing.pm` (measurement profile
with defaults, blocks t-shirt/trousers/backpack/bag, deterministic drafting with
golden outlines, piece editor for outline/seam allowance/fold/cut count/grainline/
notches/labels, seams, miter seam-allowance polygon offset, edge lengths, fabric
consumption estimate, rules seam_length_mismatch / seam_allowance_too_wide /
missing_grainline_label / fabric_consumption, snap) and
`public/js/manager/design/packs/sewing.js` (registers `sewing`, Measurements/Draft/
Piece select/Seam/Allowance/Rules/Fabric/Delete piece tools, pieces with cut
outline, grainline, notches and labels). `POST /manager/design/sewing`
(action_44899). Tests: `t/2343-design-sewing.t`.

- **Pack schema:** a measurement profile (a person or size: chest, waist, hip, inseam, sleeve,
  neck, height, ease), garment blocks (t-shirt, trousers, backpack panels, simple bag),
  pieces (polygon/curve outline, grainline, notches, labels), seams (which edges join, seam
  type), fabric/trim.
- **Drafting:** draft pieces from a block + measurements + ease (deterministic rules, editable
  afterwards); piece editor with outline editing, seam allowance offset, fold/on-fold,
  cut-count and size grading later.
- **Rules:** seam length mismatch, seam allowance wider than piece, missing grainline/label,
  fabric consumption estimate.
- **Tests:** block drafting golden numbers, seam-allowance offset geometry, seam-length check
  and document round-trip.

Exit: measurements and a block produce editable pieces with seams, seam allowances,
grainlines and labels, and the rules catch mismatched seams.

### Slice 14 — Pattern packet and 3D preview

**Estimate:** 3d

**Status:** built — `lib/JawnOS/Domain/Design/Pack/SewingOutput.pm`
(design_sewing_export_pieces / design_sewing_pattern_bounds;
design_sewing_export_svg and design_sewing_svg_parse / _check;
design_sewing_export_dxf (LINE entities on CUT and STITCH) and
design_sewing_dxf_parse / _check; design_sewing_export_aama (AAMA/ASTM
D6673-style text) and design_sewing_aama_parse / _check;
design_sewing_cut_list with yardage; design_sewing_instructions;
design_sewing_tiled_pdf: A4/Letter 1:1 tiling with overlap, crop crosses, a
100 mm scale check bar and page labels; design_sewing_preview3d: a simple
mannequin from the measurements with the pieces wrapped on it as a static
approximate drape, labelled a visual not a fit guarantee; design_sewing_packet
writes the packet files and records the export). Sewing.pm ops export_svg /
export_dxf / export_aama / cut_list / instructions / tiled_pdf / preview3d /
packet on POST /manager/design/sewing; packs/sewing.js Packet, Cut list and
3D preview buttons and the preview canvas; help topic and this status.
Tests: `t/2350-design-sewing-packet.t`.

- **Packet:** tiled A4/Letter PDF with page tiles, overlap and crop marks, a 1:1 scale check
  bar, SVG and DXF, an **AAMA/ASTM D6673**-style file, fabric cut list with yardage and a
  simple assembly instruction sheet.
- **3D preview:** mannequin/avatar fitted piece preview (static approximate drape first, no
  cloth solver); clearly labelled as a visual, not a fit guarantee.
- **Tests:** tiled PDF page math, DXF/SVG/AAMA parse-back checks, cut-list golden numbers.

Exit: a garment design produces printable tiled patterns, SVG/DXF/AAMA files, a cut list and
instructions a seamstress can cut from, plus a labelled 3D preview.

### Slice 15 — Tube sweep, assembly tree and purchased-part library

**Estimate:** 4d

- **Tube/beam sweep:** a profile swept along a 3D path (frame, cage, handlebar), with length
  and mass roll-up.
- **Assembly tree:** made parts vs purchased parts; library parts carry envelopes, mass and
  electrical parameters; clearance/interference checks between envelopes; fastener/drill
  list; mass and centre-of-gravity roll-up (primitives).
- **Analyses:** longitudinal motion (Tier 1) with a simple route/grade profile, DC power/
  energy/battery, wire/fuse, lumped thermal — parameterised, product-neutral.
- **Tests:** sweep geometry, envelope interference fixture, mass/CG roll-up and a Tier-1
  ride/route golden test.

Exit: an assembly of made and bought parts computes mass, centre of gravity, clearances and
lengths, and the motion/power primitives run on a parameter set.

**Status:** built — `lib/JawnOS/Domain/Design/Pack/Vehicle.pm` (`subs::design_vehicle_handle`, `POST /manager/design/vehicle` action_44904): tube/beam profile sweeps along a 3D path (round, square, rect and flat strip, hollow walls; length, swept volume, mass and length-weighted centroid), the made/purchased assembly tree with a starter purchased-part library carrying envelopes, mass and electrical values, envelope clearance and interference, the fastener and drill roll-up, the bill of materials and the mass/CG roll-up. The Tier-1 route/grade `route_motion` primitive joins the analysis registry and `mass_cg`, `route_motion`, `dc_power`, `dc_circuit` and `lumped_thermal` run over the assembly; `engine/crates/jawn-geom` (added to the `engine/Cargo.toml` workspace members) implements the same sweep, envelope pair, mass/CG and route-motion ODE in Rust with golden tests. `public/js/manager/design/packs/vehicle.js` registers the Vehicle pack; `t/2349-design-vehicle.t` pins sweep geometry, the interference fixture, mass/CG, the Tier-1 golden ride and the route/Loader/JS/help/crate pins.

### Slice 16 — Vehicle pack and workshop-class acceptance

**Estimate:** 4d

- **Pack schema and views:** chassis/panels/brackets/tubes, wheels, motor/controller/battery,
  mounts, port/interface positions; 2D cut sheet, 3D assembly, BOM table.
- **Generators:** flat-panel cut sheets (DXF/PDF with drill/fastener marks), bracket STL,
  printed/3MF parts, assembly sheet, purchased-parts BOM, engineering summary with
  assumptions.
- **Acceptance build:** an e-bike (workshop class) reproduces golden numbers from slices 5/15
  (mass/CG, speed, range, current draw, wire/fuse, thermal, advisory e-bike class limits), and
  a speaker cabinet and a shelf reproduce their golden numbers from the same primitives —
  proving the primitive layer is product-neutral. Class-A surfacing and CFD/FEA stay out.
- **Tests:** e-bike/cabinet/shelf acceptance fixtures, cut-sheet export parse-back and the
  advisory rule fixtures.

Exit: an e-bike, speaker cabinet and shelf each compute their numbers and produce a build
packet from the same general primitives, with no product-specific kernel code.

**Status:** built — `lib/JawnOS/Domain/Design/Pack/Vehicle.pm` adds flat `panel` cut-sheet entities (holes per panel), `design_vehicle_cut_sheet` (ASCII DXF sheet layout, SVG and parse-back), `design_vehicle_bom_csv`, `design_vehicle_part_stl` (axis-aligned envelope mesh), `design_vehicle_engineering_summary`, the advisory e-bike class limit rules (`ebike_power_limit` 500 W, `ebike_speed_limit` 32 km/h, `fuse_undersized`) and the acceptance fixtures `design_vehicle_acceptance_doc` / `design_vehicle_acceptance_fixtures` for a workshop e-bike, a speaker cabinet (acoustic Helmholtz tuning) and a shelf (beam deflection). The packet carries the assembly sheet and engineering summary PDFs, cut-sheet DXF/PDF, the BOM CSV and part STLs; `public/js/manager/design/packs/vehicle.js` adds Panel, Cut sheet and Summary tools. `t/2351-design-vehicle-acceptance.t` pins the three fixtures' golden numbers (mass/CG, Tier-1 speed/range/energy, DC current draw, wire drop, thermal rise, Helmholtz tuning, beam deflection), the cut-sheet parse-back and the advisory rule failures.

### Slice 17 — Pack contract extraction and authoring doc

**Estimate:** 2d

- **Verify the pack contract** fixed in slices 1 and 5 against the three shipped packs (house, PCB, network/pattern/
  vehicle): schema, primitives, rules, views, libraries, generators, exporters; make the
  kernel API documented and tested.
- **Authoring guide:** `docs/design-pack-authoring.md` plus a small example pack and a test
  that a new pack can be added without touching the kernel; record which slices are required
  before slicing the kernel changes further.
- **Docs:** update this roadmap, the single-home rows in `docs/roadmap.md` and help topics;
  run the docs gate.

Exit: a new pack can be declared (schema + primitives + rules + exporters) and pass a fixture
test without kernel edits, and the pack contract is documented and pinned.

**Status:** built — the contract is pinned by `subs::design_pack_contract` / `subs::design_pack_validate` (`lib/JawnOS/Domain/Design.pm`) and every shipped pack declaration (house, board, network, sewing, vehicle) validates against it, with its JS part registering in `jawnosDesignPacks` and matching `public/js/manager/design/packs/<id>.js`. The example pack is `lib/JawnOS/Domain/Design/Pack/Demo.pm` + `public/js/manager/design/packs/demo.js` (entities, `mass_cg` through the kernel, advisory rules, CSV exporter, dispatcher; no kernel edit). `docs/design-pack-authoring.md` is the authoring guide (contract table, what a pack ships, worked example, checklist, when the kernel itself must change and which slices must land first). Tests: `t/2352-design-pack-authoring.t` (contract shape, validator refusals, all six declarations, the example pack's ops and golden mass/CG, CSV parse-back).

---

## 6. Build order and parallel tracks

Dependencies live on the board (`scripts/agent_jobs.pl gate` / `ready --parent 00001054`) and
are repeated here so the plan has one home. Slice 1 blocks everything; after it the kernel
splits into two disjoint tracks and the domain packs run in parallel once the pack contract
is fixed.

| Track | Slices | Write window |
| --- | --- | --- |
| Shell (blocks all) | 1 | `templates/design.html.ep`, `public/js/manager/design.js`, `public/js/manager/design/00_shell.js`, `lib/JawnOS/Controller/manager_design.pm`, `lib/JawnOS/Domain/Design.pm`, `lib/JawnOS/Manager/Core1_tables_hooks.pm` (lazy maps), Marker handoff (`lib/JawnOS/Manager/Part35.pm`, `lib/JawnOS/Controller/manager_misc13.pm`, `public/js/manager/marker.js`) |
| UI (after 1) | 2 → 3, 4 | `public/js/manager/design/01_sketch.js`, `02_ingest.js`, `03_view3d.js` |
| Numerics (after 1, parallel with UI) | 5 → 6 | `public/js/manager/design/04_analysis.js`, `05_library.js`, `lib/JawnOS/Domain/Design/Analysis.pm`, `lib/JawnOS/Domain/Design/Parts.pm`, `database/schema.sql` (`parts`) |
| Pack: house | 7 → 8 | `public/js/manager/design/packs/house.js`, `lib/JawnOS/Domain/Design/Pack/House.pm` |
| Pack: PCB + enclosure | 10 → 11 | `public/js/manager/design/packs/board.js`, `lib/JawnOS/Domain/Design/Pack/Board.pm` |
| Pack: network | 12 | `public/js/manager/design/02_graph.js`, `public/js/manager/design/packs/network.js`, `lib/JawnOS/Domain/Design/Pack/Network.pm`, `lib/JawnOS/Domain/Design/Graph.pm` |
| Pack: sewing | 13 → 14 | `public/js/manager/design/packs/sewing.js`, `lib/JawnOS/Domain/Design/Pack/Sewing.pm` |
| Pack: vehicle | 15 → 16 | `public/js/manager/design/packs/vehicle.js`, `lib/JawnOS/Domain/Design/Pack/Vehicle.pm`, `engine/crates/jawn-geom` |
| Consultant | 9 | `public/js/manager/design/06_consultant.js`, `lib/JawnOS/Domain/Design/Consultant.pm` |
| Contract | 17 | `docs/design-pack-authoring.md` |

- **Edges:** 2→1, 3→2, 4→2, 5→1, 6→5, 7→2, 8→7+4+5, 9→8+6+5, 10→2, 11→10+4,
  12→2, 13→2, 14→13+4+5, 15→4+5+6, 16→15, 17→8+11+12+14+16.
- **Pack contract early:** the kernel↔pack contract (schema, primitives, rules, views,
  libraries, exporters and auto-registration of a pack JS part) is fixed in slices 1 and 5 so
  pack slices never edit kernel files and can run in parallel; slice 17 verifies and documents it.
- **Single owners for shared files:** the Design document v1 JSON schema (slice 1),
  `database/schema.sql` (`parts`, slice 6), the packet/export builder (slice 5),
  `engine/crates/jawn-geom` (slice 15, the first ODE) and the Marker handoff (slice 1). Pack
  exporters are declared in the pack file, not the shared exporter.
- **Capacity:** run two heavy tracks at once with peasant workers on child jobs; hot, test and
  doc path overlaps are allowed, non-hot shared files block.
- **Bench:** `docs/bench-roadmap.md` slice 5 depends on Design slices 5 and 6.

## 7. Verification

- Each slice carries its own `t/` test claiming the changed paths; a behaviour change ships
  with its test in the same commit.
- `perl scripts/docs_for_change.pl --staged` and the docs gate run before landing; update
  this doc and `docs/roadmap.md` in the same change.
- Golden-number acceptance for the general primitives (e-bike, speaker cabinet, shelf, house,
  board, network IP plan) so a primitive change is visible.
- Landing through the queue only: `scripts/land_enqueue.pl --trunk working --wait`.

## 8. JS parts audit (2026-01-01)

The Design JS parts (`public/js/manager/design/01_sketch.js`, `02_graph.js`, `02_ingest.js`,
`03_view3d.js`, `04_analysis.js`, `05_library.js`, `packs/*.js`) carry a hint or aria-label on
every control they build, use the house `jawnosPrompt` dialog instead of a native
`window.prompt` (the ingest Correct flow), keep no stale old-layout ids (`design_bar`,
`design_body`), and draw the sewing preview overlay in theme-safe system colours.
`t/2357-design-parts-audit.t` scans every part and pack for those rules plus `node --check`.
