# Design pack authoring

A **pack** is a domain on top of the Design kernel: a schema, a set of entities, the general
primitives it uses, advisory rules, views, libraries and exporters. A pack never edits the kernel
(`lib/JawnOS/Domain/Design.pm`, `Design/Analysis.pm`, `Design/Geometry.pm`, `Design/Sketch.pm`); it
declares itself, registers its own JS part and wires its own dispatcher. The shipped packs are
`house`, `board`, `network`, `sewing` and `vehicle`; the smallest complete one to copy is the
example pack **`demo`** (`lib/JawnOS/Domain/Design/Pack/Demo.pm`,
`public/js/manager/design/packs/demo.js`).

## The contract

The kernel publishes the contract in `subs::design_pack_contract()` (`Design.pm`); the page serves
it at `GET /manager/design/packs`. A declaration is checked by `subs::design_pack_validate($decl)`.

| Key | Shape | Notes |
| --- | --- | --- |
| `id` | lowercase slug (`a-z`, digits, `_`, `-`) | required; names the pack, the JS part and the document `pack` value |
| `title` | string | shown in the Pack list |
| `entity_schema` | hash or array | one entry per entity `type`: `required => [...]`, `props => { name => type }` (`'string'`, `'number'`, `'point'`, `'array'`, `'hash'`, or an array of allowed values), `derived => 1` for computed entities |
| `primitives` | array (required, may be empty) | kernel primitives the pack calls; every name must be in the contract's list (`mass_cg`, `dc_power`, `dc_circuit`, `beam_deflection`, `lumped_thermal`, `longitudinal_motion`, `route_motion`, `acoustic`, `geometry`, `graph_flow`) |
| `rules` | array of `{ id, severity, check, message }` | `severity` is `info`, `warning` or `error`; `check` names the pack sub that produces the findings (the kernel validator checks the id and severity) |
| `views` | array | subset of the contract's views (`sketch`, `view3d`, `sheet`, `graph`) |
| `libraries` | hash | `{ fields, provenance, source }` — the shape of a pack library entry (provenance follows `Design/Parts.pm`: a datasheet value needs a quote, source and page) |
| `exporters` | array of `{ id, format, label, run }` | each exporter has an id, a text `format` and the pack sub that runs it |
| `js_part` | string | must match `public/js/manager/design/packs/<id>.js`; omitted, it defaults to that path |

`subs::design_pack_validate($decl)` answers `{ ok, errors, warnings, id, js_part, contract }`. It
refuses a missing or non-slug id, a missing `primitives` array, an unknown primitive or view, an
unknown rule severity, an exporter without an id, and a `js_part` outside the packs directory.

## What a pack ships

1. **The declaration** — `design_<id>_schema()` in `lib/JawnOS/Domain/Design/Pack/<Name>.pm`
   (example: `design_demo_schema`).
2. **The entities** — ordinary Design entities in `doc.entities`:
   `{ type, id, props, relations, provenance }`. Give guessed numbers the `guessed` provenance; a
   measured value needs a source, a datasheet value a quote, source and page.
3. **The measures** — call the general primitives through the kernel rather than writing a formula
   in the pack: `subs::design_analysis_run($doc, $id, $primitive, \%input_exprs, title => ...)`
   (example: `design_demo_mass` feeds the items to `mass_cg`). The record is stored read-only on
   `doc.derived` and goes stale when an input changes; a pack never writes a derived value by hand.
4. **The rules** — a sub returning findings in the kernel's shape:
   `{ id, rule, severity, passed, skipped, refs, message }` per rule plus totals
   (example: `design_demo_rules`).
5. **The exporters** — a sub answering `{ ok, format, filename, content, rows }`
   (example: `design_demo_export_csv`).
6. **The dispatcher** — `design_<id>_handle($req)` with one `op` per action, mapped in
   `lib/JawnOS/Domain/Loader.pm` (list every sub it defines, private helpers included) and wired to
   its own route in `lib/JawnOS/Routes/manager_design.pm` + `Controller/manager_design.pm` (a new
   free action index; the controller calls the handler directly — a `defined &subs::…` dynamic
   guard never triggers the Loader AUTOLOAD).
   Controller rules in `Controller/manager_design.pm`: a failed call logs the error
   server-side and answers only a stable code (`project_failed`, `library_failed`,
   `kernel_failed`, ...), never a `detail` key; untrusted sizes are capped in the
   domain sub (`design_project_save` refuses a name over 120 bytes with
   `name_too_long` and a document JSON over 1 MiB with `document_too_large`); and
   a read the Guide offers over GET gets a read-only GET route
   (`GET /manager/design/kernel`, `/sketch`, `/graph`, `/library`, actions
   44914-44917) that serves its read ops only and refuses write ops with
   `read_only`, while the POST dispatcher stays the write path.
7. **The JS part** — `public/js/manager/design/packs/<id>.js` calling
   `registerDesignPack('<id>', { title, entity_schema, primitives, rules, views, exporters, init,
   drawSketch, clickSketch })`, named in the `[[js-split]]` manifest of
   `public/js/manager/design.js`. The shell loads the part on demand from
   `/js/manager/design/packs/<id>.js` and keeps packs in `window.jawnosDesignPacks`.
8. **A test** — `t/<n>-design-<id>.t` with a `# tests-for:` header naming the pack module, the JS
   part, `Loader.pm` and this document.

## Worked example: the `demo` pack

`lib/JawnOS/Domain/Design/Pack/Demo.pm` declares `item` entities (`name`, `mass_kg`, `qty`,
`x_mm`, `y_mm`, `z_mm`, `length_mm`), the `mass_cg` primitive, two rules (`item_no_mass` warning,
`item_no_name` error), the `items_csv` exporter and the `sketch`/`sheet` views, and serves:
`schema`, `normalise`, `add_item`, `items`, `rules`, `mass`, `export_csv`. Its operations are pinned
in `t/2352-design-pack-authoring.t`: the declaration validates against the kernel contract, the
items become ordinary entities, the mass roll-up runs the kernel's `mass_cg` primitive (3 kg at
100 mm and 0.5 kg at 0 mm give 3.5 kg and a CG at 85.71 mm), the rules flag a nameless item and an
item with no mass, and the CSV reads back. No kernel file is edited to add it.

## Checklist for a new pack

```text
[ ] declare design_<id>_schema() and prove design_pack_validate() ok in a test
[ ] add the pack module row to lib/JawnOS/Domain/Loader.pm (every sub, private ones too)
[ ] wire a dispatcher op set + its own route/controller action (free index; direct call)
[ ] feed the general primitives through design_analysis_run — no formula in the pack
[ ] return rule findings in { id, rule, severity, passed, skipped, refs, message }
[ ] exporter answers { ok, format, filename, content, rows }
[ ] public/js/manager/design/packs/<id>.js calls registerDesignPack('<id>', {...}) and is
    named in the [[js-split]] manifest of public/js/manager/design.js
[ ] add the id to the Pack select in templates/design.html.ep if a person can choose the pack
[ ] help topic paragraph + step in perl/help/topics_apps.pl for any new UI
[ ] docs/design-roadmap.md slice status + this doc if the contract grows
[ ] t/<n>-design-<id>.t with a # tests-for: header; perl scripts/tests_for.pl --staged --run
```

## When the kernel itself has to change

Record on `docs/design-roadmap.md` which slices must land before a kernel change is safe: the
document and pack contract (slice 1), the general primitives and the analysis record, variants,
rules and summary sheet (slice 5), the geometry/extrude kernel (slice 4) and the shared sketch
solver (slice 2). Until those are settled a pack calls the existing primitive rather than adding
one; a new **general** primitive belongs in `Design/Analysis.pm` (with its own golden test in
`t/2329-design-analysis.t`), and a pack that needs a product-specific formula stays out — the
e-bike, speaker cabinet, shelf, house, board and network are acceptance examples only (slices 8,
11, 14, 15, 16).
