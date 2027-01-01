# Office — Writer, Spreadsheet and Presentation — roadmap

**Status:** complete — 2026-12-24. Phase 0 landed as v0.1.4926; Phase 1's first slice (the
Office window with DOCX/XLSX/PDF previews) is in the tree, and the PDF surface now marks up, fills
forms, reorders pages and saves a copy. Phase 2's first slice — the document core with
version-checked saves and a CSV import/export round-trip — is in the tree, and its editable
virtualised grid has landed on top, its Group A formula engine (with SUMIF/SUMIFS) on top
of that, text/date functions with number formats, a cell context menu and
textarea-upgrader variables on top of those, lookups, variable formula operands and
XLSX import/export (download or attach to email) on top of those, and cell styles, merged
cells, freeze panes and column widths on top of those, and the Writer block model with
DOCX import/edit/export on top of those. Phase 4's first slice — the house deck editor
(title/text/image slides, speaker notes, present mode, images inserted from the Marker
app by reference) — is in the tree on top of those, and loose `.pptx` now imports into a
house deck and exports back out, with real slide tables and bar/line charts (native
chart parts with embedded workbooks) and a client-side PDF export; exports are validated
in LibreOffice on the table machine. The ribbon's New makes a blank document on the surface on screen, and a plain
open starts on a blank page of the surface last used (remembered server-side). Asset-backed images
(`office_asset` upload and read routes) and the Office app actions the Guide and Coding agent may call
are in the tree on top of that. Spreadsheet hidden rows and columns, cell hyperlinks, an XLSX
chart/pivot import report, PDF text wrapping beside a floating Writer picture and off-thread
(Web Worker) document parsing are in the tree on top of that (2026-12-24). Remote reads
(the machine picker reading a peer's office files read-only) and the Guide's office actions
reading their writes back live are in the tree on top of that (2026-12-24); Phase 5 is complete.
Next five slices are in the tree (2026-12-25): Writer table merges (`w:gridSpan`/`w:vMerge`),
Spreadsheet named ranges, active sheet and column widths, PPTX slide transitions/animations in
the import report, Writer page columns, and merged Writer cells drawn in the page view.
**Section 16 build slices (2026-12-30):** five build slices remain open on the board as jobs
`00000341`–`00000345`. The 19:55 office session landed three partial increments (Slice 3 v0.1.8205,
Slice 5 v0.1.8208, Slice 2 v0.1.8209); Slices 1 and 4 did not start. They are carried to a follow-up
session: board job `00000944` (labels `slice`, `follow-up`), with each slice section below carrying
its dated Status note.
**Entry point:** `docs/roadmap.md`.
**Working rule:** this document is updated in the same landing as any Office work. A change that
moves a phase, a trust rule, the file map or a landing note edits this file before it is queued.
**Settled:** one Office app with three surfaces; house-native documents are the editable unit;
OOXML, ODF, CSV and PDF are import/export formats; only house documents and trusted
appointment-attached files may enter the editor; loose files, uploads and email attachments open
read-only; desktop and phone both matter; sheet formulas recalculate; PDF belongs to Presentation,
where markup, form fill and page order save a new copy and never rewrite the original.

## 1. The promise

Open a Word file, see it as it is, edit it in a house-native Writer, and write it back to `.docx`
without surprising the person. Do the same for workbooks and slide decks. Create new documents in
Office. Never open an untrusted file in an editor, and never write over a file the house did not
make.

The hard part is not parsing `.docx`; it is **round-tripping it without damaging it**. This
roadmap therefore separates the two jobs that “the IDE does Word docs” hides:

- **Reading and viewing** — render an existing file faithfully enough to recognise it, in a
  sandbox, with no write path.
- **Editing** — operate on a document model JawnOS owns, then export a fresh `.docx`/`.xlsx`/`.pptx`.
  The original file is an input, not the editing surface.

## 2. What exists today

| Area | What is in the tree | What Office still needs |
|---|---|---|
| Container detection | `lib/JawnOS/Domain/Note.pm:199-277` already distinguishes OOXML Word/Excel/PowerPoint, ODF, iWork, legacy OLE2 and macro-enabled variants. | Use the verdict to classify, refuse and choose a surface. |
| File types | `lib/JawnOS/Manager/Part24.pm:446-452` now returns `office` plus a `surface` (`writer`/`sheet`/`slides`) for the binary family and `pdf` for PDF; `lib/JawnOS/Controller/manager_folders2.pm:518-526` dispatches them to Office. `lib/JawnOS/Domain/Archive.pm:948` and `lib/JawnOS/Domain/Warehouse.pm:548` keep the older document words. | One owner for extension → type → app; the Office surfaces and read-only rules. |
| IDE | `templates/ide.html.ep:138-141`, `public/js/manager/ide.js`, `public/js/manager/ide_code.js`. Phase 0 refuses the binary family and PDF in `ide_file_open` and in the text Save before `read_file` (`lib/JawnOS/Manager/Part24.pm:564`, `lib/JawnOS/Controller/manager_misc10.pm:262-280`) and hands them to one read-only notice. | The Office editor; the IDE stays the code editor. |
| Editor | `perl/help/topics_apps.pl:342-352`; a block-based article surface with styles, media blocks and a page. | A reference for Writer’s block model, not a dependency; articles stay articles. |
| Files and attachments | Appointment files are JSON in `appointments.file`; Folders and the IDE tree list loose paths; the upload renamer uses `document_location` (`lib/JawnOS/Domain/File.pm:1499`); the upload routes classify an incoming file by its real bytes (`subs::upload_family` from `plaintext_verdict`) before the browser header, and record a risk level and any ClamAV verdict on the file record (`subs::upload_risk`). | A document record, revisions, managed exports, and a trust gate. |
| Privacy | `subs::app_private_now`, the media padlock, `seal_file` / `sealed_file_open` (`lib/JawnOS/Domain/Note.pm`). | Private documents wear the same lock and sealing. |
| Sync | `subs::sync_table_list` discovers any table carrying `server_time` (`lib/JawnOS/Domain/Backup.pm:1479-1491`); `ost` drives the merge. | New tables carry both; conflicts keep a losing copy. |
| PDF | `lib/JawnOS/PDF.pm` writes PDFs without an external tool; `pdftoppm`/Ghostscript are optional on the print path; PDF.js and pdf-lib are vendored for the Office PDF surface. | A page-layout exporter; PDF text reflow is not a goal; markup, form fill and page order save a copy. |
| Client libraries | jQuery, three.js and js-dos are vendored and documented in `docs/THIRD-PARTY.md`. | Vendor permissive office parsers/renderers; keep the server a byte store. |
| Indexes and tests | `t/58` routes, `t/11` help, `t/54` helpers, `t/99` untested files, `t/63` JS parts. | New tests for dispatch, storage, import/export and formulas. |

**Phase 0 is in the tree (2026-12-08).** `file_type_recognizer` classifies the binary office family
and PDF with a surface; the IDE route returns `open_app => 'office'` without reading bytes;
`ide_file_open` and the text Save refuse them; Folders maps `office`/`pdf` to Office and
reclassifies a stale listing; IDE and Folders share `jawnosOfficeReadOnly` (Download, Open with,
and a sealed-file path back to Folders). `t/office-phase0.t` is the evidence.

Still missing: the Office app, the document model, its tables, the import/export libraries, the
binary save path, the trust gate, and a phone layout.

## 3. Product decisions

### 3.1 One app, three surfaces

The internal app id is `office_app`; the visible name is **Office**. `office` is already the
house's office-inventory appointment app, so the two ids must differ. It opens one window with three surfaces:

- **Writer** — pages and blocks.
- **Spreadsheet** — workbooks and cells.
- **Presentation** — slides, and PDFs as read-only pages.

The surfaces share the toolbar, the document picker, the trust banner, Save, Export, revisions and
the Coding agent mount. Heavy parsers and the grid load only when a surface needs them.

The IDE and Folders dispatch to Office; they do not grow a second editor. The IDE keeps its tab
strip and file tree if the person wants one workbench, but the document surface behind a tab is
Office’s.

### 3.2 House-native is the editable unit

An Office **document** is a record in the house, not a path on disk. Its canonical form is the
house model (JSON): blocks, cells, slides, styles and assets with stable ids. `.docx`, `.xlsx`,
`.pptx`, `.odt`, `.ods`, `.csv` and `.pdf` are boundaries:

- **Import** reads a file once, in a sandbox, and builds a house document. It reports what was
  preserved, converted and dropped.
- **Export** builds a fresh file from the model. It never patches the original in place.
- **The original is preserved.** Replacing an appointment attachment is an explicit press and
  keeps the previous export as a revision.

This is what makes “edit my Word files here” safe: the person edits a house document that came
from the file, and the file is written only by an export the person asked for.

### 3.3 Trust: what may be edited

Trust is about **provenance**, not about the file extension. The rule is deliberately simple:

| Source | Default | How it becomes editable |
|---|---|---|
| A document created in Office | **editable** | It is already a house document. |
| A file attached to an appointment (`appointments.file`) | **editable via Edit a copy** | **Edit a copy** opens a house document linked to that appointment; Save exports a new revision. **Replace attachment** is a separate, confirmed press. The raw file is never written in place. |
| A loose file under home or `/sdcard`, seen in Folders or the IDE tree, with no appointment | **read-only** | **Import into Office** creates a house document; the file is untouched. |
| An upload, a download, or a file handed over by a browser | **read-only** | Import into Office. |
| An email attachment (`mailbox.attachments`) | **read-only** | Import into Office. |
| A file on another machine / a peer | **read-only** | Import on the machine holding it, or copy it here first. |
| A PDF | **editable as a copy** | Presentation views it; markup, form values and page order are written to a new `<name> edited.pdf`, never to the original. Text reflow is not offered. |
| A legacy binary `.doc/.xls/.ppt`, a macro-enabled `.docm/.xlsm/.pptm`, an encrypted file | **read-only** | Convert externally, or import only when a safe parser can read it. |

Appointment-attached files are trusted enough to open in the editor in one press; the editor still
works on a linked house document, and the raw file is written only by an export the person asks
for.

Provenance is sticky: a file marked as an email attachment, an upload or a download stays read-only
even when it is later attached to an appointment; attaching it does not launder its source. Import
into Office is the way to edit it.

Read-only does **not** mean “useless”: the preview renders it, and Import is always available. It
means the raw file is never written by the editor. The import itself is sandboxed and reports
what it could not carry.

### 3.4 Formats by surface

| Surface | Import | Edit | Export |
|---|---|---|---|
| Writer | `.docx`; `.odt` later; `.txt`/`.md` as plain text | House document | `.docx`; `.odt` later; PDF later |
| Spreadsheet | `.csv`, `.tsv`, `.xlsx`; `.ods` later | House workbook, formulas recalculated | `.csv`, `.xlsx`; `.ods` later |
| Presentation | `.pptx`; `.pdf` as pages | House deck; PDF markup, form fill and page order | `.pptx`; PDF export; edited PDF copy |
| Any | macro-enabled and legacy binary | Preview only | Never |

PDF sits in Presentation. It is a **page format** there: view it, mark it up, fill its form fields,
rotate/reorder/delete pages, and save a new copy; export a deck or document to PDF. Rewriting the
existing text or pictures of a PDF (text reflow) is not offered.

## 4. The model

### 4.1 Common document record

Every kind shares a small envelope:

```
office_document(
  uuid, kind, title, status, visibility, owner, person,
  source, source_uuid, appointment_uuid, version,
  model (JSON), created, modified, timestamp, server_time, device, ost
)
```

- `kind` is `writer`, `sheet` or `slides`.
- `model` is versioned JSON (`schema` integer) and migrated on read.
- `source` names where it came from (`new`, `file`, `attachment`, `email`, `import`), and
  `source_uuid` / `appointment_uuid` keep the link without making the raw file the document.
- The document is the unit of locking, sharing, export and revision. A raw attachment is not.

Every create, open, save, import and export also files an `office` appointment, so the timeline,
rollups, search and the Guide see the activity like any other app.

### 4.2 Writer

A block document with stable block ids and inline runs:

- Paragraphs, headings, body, quote, caption, code.
- Inline bold, italic, underline, strike, superscript, subscript, links.
- Bulleted and numbered lists; nesting.
- Tables with header rows, column widths and merged cells.
- Images (inline and floating), with alt text and a stored asset id.
- Page setup: size, orientation, margins, page breaks, headers and footers.
- Sections and columns later; footnotes, comments and tracked changes later.

The Editor app’s block model is the closest existing surface and should be read before designing
this one, but Writer must not depend on the `magazine` table or the article lifecycle.

### 4.3 Spreadsheet

A workbook of sheets:

- Cell: value, formula, style, number format, comment, hyperlink.
- Sheet: name, order, row/column sizes, hidden rows/columns, frozen panes, merged ranges.
- Workbook: named ranges, active sheet, calculation mode.
- Formula engine: dependency graph, recalculation, cycle detection, error values.
- Charts and pivot tables are placeholders in v1 (preserved as images where the importer can
  render them); full chart editing is later.

The grid is virtualised: only visible rows and columns exist in the DOM. Large workbooks parse
and recalculate in a Web Worker, not on the UI thread.

### 4.4 Presentation and PDF

A deck of slides:

- Slide: layout, background, shapes (text box, image, table, placeholder), speaker notes.
- Deck: theme colours and fonts, slide size, slide order.
- Presentation mode: full-screen, keyboard and touch navigation, presenter notes.
- Animations, transitions, SmartArt and embedded video are converted or dropped in v1, and the
  import report says so.

PDF is a page surface in the same app: open a PDF, page through it, mark it up (text, highlight,
ink), fill its form fields, rotate/reorder/delete pages, and save a new copy. Export Writer or
Presentation pages to PDF. The existing text and pictures are not reflowed or edited in place.

### 4.5 Assets

Embedded images and other media are stored as house files with stable ids and referenced from the
model; they are not base64 blobs inside the JSON. Export inlines them into the target file.
External image URLs are never fetched; the import report names them. Assets are garbage-collected
when no current or revision model references them: `scripts/office_asset_gc.pl` (dry run by default)
deletes the `office_asset` row and its house file under `document_location/Office/assets`, keeps a
recent unreferenced row behind an age floor (24 hours by default) so an upload waiting for its first
save is safe, never unlinks a file outside that folder, and removes a per-document folder it leaves
empty. `lib/JawnOS/Office/Store.pm` (`office_asset_gc`) is the rule `t/office-asset-gc.t` pins.
`POST /manager/office_app/asset_gc` serves the same rule to the Office window: a dry run
by default, and removal only with `apply=1` and `confirm=1`; the Files panel's **Clean unused
images** button arms a second press.

## 5. Storage, sync and privacy

### 5.1 Tables

Three new tables, each carrying `server_time` and `ost` so the sync rail discovers them:

- `office_document` — one row per document; the current model and its envelope.
- `office_revision` — append-only snapshots: `document_uuid`, `version`, `summary`, `model`,
  `export_path`, `timestamp`, `server_time`, `ost`.
- `office_asset` — `uuid`, `document_uuid`, `file`, `mime`, `size`, `sha256`, `timestamp`,
  `server_time`, `ost`.

The same `CREATE TABLE IF NOT EXISTS` statements go in three places, following Stage’s pattern
(`lib/JawnOS/Stage/Store.pm:52-98`): `database/schema.sql`, `lib/JawnOS/Domain/Migrations.pm`, and
the Office store’s lazy create. A database built before this change gets the tables on first boot.

### 5.2 Exports

Exports land under the existing `document_location` setting (the upload renamer already uses it,
`lib/JawnOS/Domain/File.pm:1499`), in an `Office` folder:

```
<document_location>/Office/<title>-<version>.<ext>
```

The server chooses the path; the request never supplies one. A write is temp-file + rename with
mode 0600, the same rule `Note.pm:189-195` uses. A private document exports sealed (`.enc`) with
the existing `seal_file`. The export is recorded on the revision and, when the person asks, added
to the appointment’s `file` JSON.

**Plain CSV/TSV on disk (2026-12-23):** `POST /manager/office_app/export` with `on_disk=1` writes
`<title>-v<version>.<fmt>` into that Office folder through a temp file and rename (mode 0600) and
returns the path; the sheet bar's **Save to Office folder** button calls it.

### 5.3 Privacy

Office is an app like any other for visibility: `app_private_now` and the media padlock decide
whether the window draws. A locked Office window shows only the padlock. No preview, thumbnail or
public-homepage path may read a private document. Model JSON and asset bytes stay out of logs;
log the uuid, kind and size.

If the house’s at-rest policy requires sealing database payloads, seal `model` with the house key
through the existing `subs` sealing helpers (`lib/JawnOS/Domain/Crypt.pm`,
`lib/JawnOS/Domain/Note.pm`); do not invent a second key path.

### 5.4 Sync and conflicts

Documents and revisions sync like any table. Assets sync as files through the existing file
relay/CloudSync path, not inside the row.

Two devices saving the same revision is a real case. The rule:

- `office_document.version` is monotonic per document.
- A save carries the version it read. A save against a stale version is refused and offers
  **reload** or **keep my copy as a separate conflict revision**.
- The losing model is never discarded. It becomes a `.conflict-<uuid>` revision, the same spirit
  as CloudSync’s `.conflict` file.
- Retention keeps the last `revision_retain` revisions per document (50 by default; the Office
  window's **Revisions kept** field under Files sets 5–500), with an older revision kept when it is
  named by an export or an appointment attachment and every conflict copy kept as well.

## 6. Import, export and the fidelity contract

### 6.1 Import

Import is a one-way, sandboxed conversion:

1. Read the bytes on the server only inside the allowed roots; no path from the request reaches a
   shell or an unsanitised filesystem call.
2. Classify the container (ZIP/OLE/plain) and refuse encrypted, malformed or over-limit files.
3. Parse in a Web Worker: no network, no external entities, no macros, no external relationships.
4. Build the house model; store embedded assets as house files.
5. Write revision 1 and an import report: **preserved**, **converted**, **dropped**, **refused**.

The report is shown before the person starts editing. A large import can be cancelled; the
partial document is discarded.

### 6.2 Export

Export is a fresh generation, never a patch:

1. Recalculate any dirty formulas.
2. Inline assets.
3. Write the target format from the model.
4. Verify the file opens (a header/container check at minimum) and record its size and sha256.
5. Add a revision and, when asked, replace the appointment attachment after keeping the old export.

The original file is never the write target. “Replace attachment” is the only operation that
changes what an appointment points at, and it is a second, confirmed press.

### 6.3 The fidelity contract

The contract is the product. It is a table in the Help topic and a fixture test set, and it says
what the person should expect.

**Writer — preserved:** paragraph text and headings, inline bold/italic/underline/strike/super/sub,
links, bulleted and numbered lists, tables with header rows and column widths, images, page size,
orientation, margins, page breaks, headers and footers.

**Writer — converted (reported):** fonts substituted when missing, theme colours mapped to the
house palette, SmartArt and charts rendered as images or blocks, text boxes turned into blocks,
tracked changes flattened to the accepted view, comments carried as document notes where the
model can hold them.

**Writer — dropped (reported):** macros/VBA, embedded OLE objects, external relationships,
digital signatures, custom XML, complex fields (page/date fields keep their last text), equations
rendered as images or text, 3D and drawing objects the exporter cannot place.

**Spreadsheet — preserved:** cell values, supported formulas, number formats, fonts/fills/borders,
merged cells, row/column sizes, freeze panes, sheet names and order, named ranges, hyperlinks.

**Spreadsheet — converted (reported):** charts as images or placeholders, pivot tables as values,
conditional formatting and data validation where the supported subset covers them.

**Spreadsheet — dropped (reported):** macros, external links and queries, unsupported array and
dynamic-array formulas, 3D references, embedded objects, sheet protection.

**Presentation — preserved:** slide order, text, images, tables, speaker notes, theme colours and
fonts.

**Presentation — converted (reported):** layouts simplified to the house layouts, charts as
images, SmartArt as text/shapes, embedded video as a placeholder.

**Presentation — dropped (reported):** animations, transitions, macros, external links, unusual
masters and 3D objects.

**PDF — preserved:** page content, existing annotations, form field values, page order and
rotation (as changed). **PDF — added:** house text, highlight and ink marks, carried into the new
copy as ordinary PDF additions. **PDF — dropped/reported:** an encrypted or password-protected PDF
is refused; a form field or font this writer cannot carry is left as it was. **PDF — not offered:**
editing existing body text or images (reflow).

**Refused:** password-protected or encrypted office files (PDF included), macro-enabled files as edit sources,
malformed ZIP/OLE containers, files over the size/cell/page caps, and legacy binary formats as
edit targets. They remain preview-only or “Open with”.

### 6.4 Formula recalculation

The sheet is a calculator, not a grid of saved text.

- A dependency graph per sheet; edit a cell, recalculate its dependants, detect cycles.
- Operators, A1 references, ranges, absolute/relative references, cross-sheet references.
- v1 functions: `SUM`, `AVERAGE`, `MIN`, `MAX`, `COUNT`, `COUNTA`, `IF`, `AND`, `OR`, `NOT`,
  `ROUND`, `ABS`, `INT`, `MOD`, `POWER`, `SQRT`, `LEN`, `LEFT`, `RIGHT`, `MID`, `CONCAT`,
  `CONCATENATE`, `UPPER`, `LOWER`, `TRIM`, `TODAY`, `NOW`, `DATE`, `VLOOKUP`, `INDEX`, `MATCH`,
  plus `SUMIF`, `SUMIFS`, `COUNTIF`, `COUNTIFS`, `AVERAGEIF`, `AVERAGEIFS` and `IFERROR`.
  The list is closed and tested; adding a function is a deliberate change.
- Excel date serials (1900 and 1904), number formats and error values (`#DIV/0!`, `#VALUE!`,
  `#REF!`, `#NAME?`, `#N/A`).
- An unknown function keeps its formula text, shows `#NAME?`, and is reported on import/export;
  it is never silently turned into a value.
- Formulas are parsed by a closed grammar. They are never evaluated as JavaScript or Perl.
- Cached values from the file are used for display until the workbook is recalculated; open
  recalculates in the background, and a **Recalculate** press recalculates everything.

## 7. Security

Office files are untrusted input in a page that holds the house session. The rules are not
optional:

- Parse in a Web Worker; never on the UI thread.
- Render converted document HTML in a sandboxed iframe without `allow-same-origin`; the iframe
  carries no document scripts. The PDF viewer runs PDF.js with PDF JavaScript disabled. No external
  images, fonts or stylesheets.
- ZIP limits: entry count, uncompressed size, compression ratio, and a streamed reader. Reject
  `..`, absolute paths, symlinks and duplicate names. Never extract arbitrary paths.
- XML: no DTDs, no external entities, size and depth caps. A parser that resolves entities is not
  acceptable.
- Macros are never imported or executed. Macro-enabled files are preview-only.
- File writes use `path_is_under` + `O_NOFOLLOW`, server-chosen paths, temp-file + rename and
  mode 0600.
- Routes use the normal session and the existing CSRF/auth patterns; there is no public Office
  route.
- Per-request caps: file size, rows, cells, pages, assets, import time. A cap that trips produces
  a refused import, not a half-written document.
- Logs carry uuid, kind, bytes and outcome; never document text, formulas or asset bytes.

## 8. Platform, performance and phone

- **Desktop:** Qt WebEngine (Chromium). The web implementation is the product; no native editor.
- **Phone:** the same window in the Android WebView, with a phone layout: one surface at a time,
  a compact toolbar, touch selection, on-screen keyboard that does not cover the caret.
- **Windows portable / Linux:** the same web UI, offline, no CDN.
- **Lazy loading:** `office.js` is the shell. The Writer, Spreadsheet and Presentation chunks and
  their parsers load on first use; importing a `.docx` must not pull the sheet or slide libraries.
- **Budgets:** shell under ~150 KB of JS; a 10 MB `.docx` preview under 2 s on desktop and 4 s on a
  phone; a 1,000 × 50 workbook imported and recalculated under 1.5 s on desktop; grid scrolling at
  60 fps; no idle CPU when nothing is open; document memory capped and released on close.
- **Fonts:** the house cannot assume Word’s fonts. Substitute, report the substitution, and never
  fetch a web font.
- **Editing on a phone:** Writer text editing and sheet cell editing are first-class. Complex page
  layout, chart editing and slide arrangement may arrive later on the phone; the roadmap says so
  in the Help topic rather than implying parity.

## 9. Integration points

### 9.1 Dispatch and the IDE

- One extension → type → app map, owned in one place. `docx/xlsx/pptx/odt/ods/odp/pdf` (and the
  legacy and macro-enabled siblings) become Office types; `csv/tsv` stay text until the
  Spreadsheet surface lands; `doc/xls/ppt` stay preview-only.
- `lib/JawnOS/Controller/manager_folders2.pm:518-526` maps `document` to Office, not IDE.
- `lib/JawnOS/Controller/manager_misc10.pm:174-248` (`/manager/ide/file_open`) refuses binary
  content and answers `open_app => 'office'`.
- The Folders topic's "A document opens in IDE on its own" sentence (`perl/help/topics_apps.pl:32`)
  moves to Office; the IDE topic stays about code.
- `lib/JawnOS/Manager/Part24.pm:564` (`ide_file_open`) never `read_file`s a binary; it returns a
  refusal or a preview hand-off.
- The text Save route (`lib/JawnOS/Controller/manager_misc10.pm:262-280`) stays for code. Office
  gets its own binary/model route with the same path guard and an atomic write.

### 9.2 App registration

- `%manager_app_scripts`, `%manager_app_entry` and `%manager_toggle_apps` in
  `lib/JawnOS/Manager/Core1_tables_hooks.pm:280-344` gain `office` and its entry functions.
- A start-menu entry in `templates/start_menu/start_menu.html.ep`, beside IDE and Editor.
- A Help topic in `perl/help/topics_apps.pl` with `app => 'office_app'`, covering the three surfaces,
  the trust rules, the fidelity contract and the phone limits (`t/11`).
- A `t/30` app-identity row and a `t/72` app-section row if the app registers there.

### 9.3 Routes (proposed)

```
GET  /manager/office_app                   the window
GET  /manager/office_app/document              read a house document + revision list
POST /manager/office_app/document              create or save a house document (version-checked)
POST /manager/office_app/import                file -> house document (sandboxed)
POST /manager/office_app/export                house document -> file
GET  /manager/office_app/preview               raw file bytes for the read-only renderer
POST /manager/office_app/attach                link a document to an appointment
GET  /manager/office_app/revision              one revision
POST /manager/office_app/restore               restore a revision as a new version
POST /manager/office_app/replace_attachment    explicit, confirmed replacement
```

Every row goes in `lib/JawnOS/Routes/manager_office.pm` and `@NAMES` in
`lib/JawnOS/Routes.pm`, and `t/58` keeps the table honest.

### 9.4 Capabilities and tests

- Declare `office` actions in `perl/gb/app_actions.jawncode` / `guide_tools.jawncode` when the
  Guide may create or fill a document; regenerate and update the fallbacks and pinned counts
  (`t/628`, `t/631`, `t/639`).
- New tests: dispatch and refusal (fixtures for `.docx/.xlsx/.pptx/.pdf`), the trust matrix,
  import/export round-trips, formula recalculation, revision conflicts, private/sealed exports,
  and the phone layout at a 390 × 844 viewport.
- Every new source file gets a `# tests-for:` header; `t/99` must not grow an entry.

### 9.5 Third-party notices

Office parsers and renderers are vendored, pinned and listed in `docs/THIRD-PARTY.md` with their
SPDX licence. Candidates to evaluate (confirm the current licence at adoption):

- Sheets: ExcelJS (MIT) or SheetJS Community Edition (Apache-2.0).
- Word read: `docx-preview` (Apache-2.0) or Mammoth (BSD-2-Clause).
- Word write: a small OOXML writer of our own, or a permissive generator.
- Slides: a PPTX reader/writer; no GPL-only engine in the core bundle.
- PDF view: PDF.js (Apache-2.0); PDF structure and page operations: pdf-lib (MIT).
- Formula evaluation: our own closed engine; do not adopt a GPL calculator.

## 10. Phases

The order is chosen to prove the pipeline on the least risky surface first. If word editing is the
only near-term need, Phases 2 and 3 can swap; Phases 0 and 1 should not.

| Phase | Ships | Done when |
|---|---|---|
| 0 | Safety and dispatch — **done 2026-12-08** | A binary office file or PDF can no longer be read as text or saved as text anywhere. |
| 1 | Office shell and read-only previews — **first slice in the tree** | `.docx`, `.xlsx` and `.pdf` open in a read-only Office window; `.pptx` shows the Phase 4 placeholder. |
| 2 | Document core and Spreadsheet | A house workbook round-trips CSV and `.xlsx`, and formulas recalculate. |
| 3 | Writer | A real `.docx` imports, edits and exports under the fidelity contract. |
| 4 | Presentation and PDF | A `.pptx` round-trips; PDF views and exports. |
| 5 | Trust, privacy, sync and the agent | A private document is locked and sealed, syncs, and the Guide can create one. |

### Phase 0 — Safety and dispatch (**done 2026-12-08**)

**In the tree:** one type map with `office` and `pdf`; the IDE route's `open_app => 'office'`
answer; the `ide_file_open` and text Save guards; Folders' dispatch and stale-listing
reclassification; the shared `jawnosOfficeReadOnly` notice; and `t/office-phase0.t`.

**Landing note (2026-12-09).** The first wave was refused (`suite`) because the Stage results panel
on `origin/working` still used `window.prompt`/`window.confirm`, which `t/255-house-confirm.t`
rejects. The Stage fix landed on `working` as v0.1.4923 and `t/255` pins it; this branch was
rebased onto that tip and landed as v0.1.4926.

- Add the binary Office types and PDF to the single type map; map `office` and `pdf` to Office
  in Folders. CSV and TSV stay in the text editor until the Spreadsheet surface lands.
- Make `ide_file_open` and the Folders opener hand a binary file to an Office preview or the
  platform opener, never to the textarea.
- Add a minimal read-only notice or the platform “Open with” for formats Office cannot view yet.
- Fixtures for `.docx`, `.xlsx`, `.pptx`, `.pdf` and a legacy `.doc`; assert no text load and no
  write.

**Met (2026-12-08):** selecting or opening any binary office file or PDF cannot reach the text
Save route, the original bytes are unchanged, and `t/office-phase0.t` passes. CSV and TSV remain
ordinary editable text in the IDE.

### Phase 1 — Office shell and read-only previews (**first slice in the tree**)

- The `office_app` app (visible **Office**): window, three surface tabs, document list, trust banner, start-menu entry and
  Help topic.
- Read-only renderers for `.docx` (docx-preview + JSZip, moved into a sandboxed frame with a
  restrictive CSP and `useBase64URL`), `.xlsx`/`.xls`/`.ods` (SheetJS into a text table, first 200
  rows and 50 columns) and `.pdf` (PDF.js drawing the pages to canvases), all loaded on demand.
- `.pptx`/`.ppt`/`.odp` show a read-only placeholder until the Presentation surface (Phase 4).
- The preview route serves only real office/PDF bytes inside the house roots, refuses sealed names
  and symlinks out, caps at 20 MB, and sets `nosniff`; the window has no write path.
- Tests: `t/office-phase1.t` covers the route guard, the window action, the template, the client
  renderers, the lazy maps, the start menu, the help topic and the vendored versions.

**First slice met (2026-12-09):** `t/office-phase1.t` passes; the window lists, selects and renders
the fixtures read-only; the preview route refuses text, sealed and outside paths. Still open for
Phase 1 completion: the PPTX renderer (moved to Phase 4), a browser-side zip-bomb/size-cap fixture,
and the full offline/security pass.

**Table note (2026-12-09).** The real Qt WebEngine check rendered the DOCX and XLSX fixtures
correctly but showed a native PDF iframe as raw bytes. PDF.js is now vendored and draws the pages
to canvases; the guarded `/manager/office_app/file` route still supplies the bytes.

**Table blocker (2026-12-09, resolved server-side the same day).** The real Qt check rendered
DOCX and XLSX through the direct `/manager/office_app` route and the client `windowMaker`, and
PDF.js drew the PDF canvas. The start-menu/opener path that sends `window_maker=yes` returned
500 on the table at v0.1.4956 after the app-id, known-app and settings fixes; the plain route
worked. The two fixes landed after that note — `office_app` joined the `office` permission key
in `lib/JawnOS/Domain/Access.pm`, and the window action's `setting_grabber` hash dereference
(every open with no `folder` died before the window eval) became `settings_grabber` in
v0.1.4964 — and a ticket-session probe on the table at v0.1.4984 answered both the plain route
and `?window_maker=yes` with 200 and a JSON window. The window title read **Office App**
because the action passed `title` but not `window_name` to `window_maker` (which defaults the
visible name to the formatted app id); it now passes `window_name => Office`, pinned in
`t/office-phase1.t`. Verified in the real Qt desk view on the laptop (2026-12-09): the
top navbar reads just **Office**, with the Writer, Spreadsheet and Presentation tabs below it.

**App-id note (2026-12-09).** The table's house already has an `office` appointment app for its
office inventory, so the new app is internally `office_app` and visibly **Office**; the route is
`/manager/office_app`. The collision was what made the first table open the wrong window.

### Phase 2 — Document core and Spreadsheet

**First slice in the tree (2026-12-09): the document core and a CSV round-trip.** The three
tables (`office_document`, `office_revision`, `office_asset`) live in `database/schema.sql`,
`lib/JawnOS/Domain/Migrations.pm` and the store's lazy create (`lib/JawnOS/Office/Store.pm`),
each carrying `server_time`/`ost` for sync discovery. Routes 99963–99968 read a document with
its revision list, create or version-checked save one (a stale save answers 409 and keeps the
submitted model as a conflict revision sharing the base version, identified by its revision
uuid), read one revision, restore by appending it as a new head, import a loose CSV/TSV file
inside the house roots into a house spreadsheet document, and export a document's first sheet
as CSV/TSV text. The Office window now lists and previews CSV/TSV files on the Spreadsheet
surface, with Import/Export buttons in the sheet bar; the loose original is never written.
`t/office-phase2.t` drives create → save → restore → stale-save-conflict → CSV import/export
through the real actions. Open in this slice: a revision read by version returns the newest
row at that version (a conflict copy shares its base version; `office_revision_get_by_uuid` and
`office_document_restore_by_revision` now read and restore the exact row), the editable virtualised grid,
the formula engine, `.xlsx` import/export, on-disk exports, and the import/export reports.

**Grid slice in the tree (2026-12-09): the editable spreadsheet grid.** A house spreadsheet
document opens in a virtualised grid (`public/js/manager/office/06_grid.js`): only a window of
rows/columns around the viewport is in the DOM over a spacer canvas at fixed pitch, with one
reused cell editor, arrow/Enter/Tab editing, and the blank row/column beyond the data editable.
Import switches straight into Edit; Preview toggles back to the loose-file table. Saves are
whole-model, debounced (plus a manual Save), single-flight and version-checked: a 409 latches
autosave, keeps the local cells, and offers Reload, with the refused copy already stored as a
conflict revision. Saved sheets reopen from the Saved sheets picker (route 99969 lists house
documents). Cells are verbatim text — `=…` is not calculated yet — and the save route now
enforces the import caps as workbook totals. Still open: the formula engine, styles/number
formats/merged cells/freeze/resize, paste-distribution, `.xlsx` import into the grid, on-disk
exports, and the import/export reports. The grid maths and save flow are pinned in
`t/office-phase2.t`; scroll feel on phone WebView still wants a real-device glance.

**Formula slice in the tree (2026-12-09): Group A functions.** A pure, DOM-free engine
(`public/js/manager/office/07_formula.js`) parses a closed grammar to an AST — never
`eval` — and recalculates through a workbook dependency graph (rect-node ranges, SCC order,
incremental dependant recalc on commit, background recalc on open, Recalculate press).
Functions: `SUM AVERAGE MIN MAX COUNT COUNTA IF AND OR NOT ROUND ABS INT MOD POWER SQRT
SUMIF SUMIFS`, with Excel error values (`#DIV/0! #VALUE! #REF! #NAME? #N/A #NUM!`) and
`#CYCLE!` for dependency cycles and their dependants. Formula cells are schema-2 `{f, v}`
objects with typed `v`; the model stays schema 1 until the first formula cell appears, and
the server only shape-checks cells (keys `v`/`f`, `f` starting `=`, length-capped) — it never
evaluates. Golden semantics live in `t/office-formula.t` as a node-vm harness with
hand-computed Excel expectations. Still open: text/date functions (`LEN LEFT RIGHT MID
CONCAT UPPER LOWER TRIM DATE TODAY NOW`, with Excel serials and a workbook date-system
field), lookups (`VLOOKUP INDEX MATCH`), number formats, and the rest of the grid list above.

**Text/date/format slice in the tree (2026-12-09).** The engine gains the text functions
(`LEN LEFT RIGHT MID CONCAT CONCATENATE UPPER LOWER TRIM` — CONCATENATE pinned identical to
CONCAT) and the date functions (`DATE TODAY NOW`) over Excel serials: civil-date arithmetic
with the 1900 leap bug (`DATE(1900,2,29)` is serial 60), a workbook `date1904` flag on the
model, and one injected browser-local clock per recalc pass so `TODAY`/`NOW` are
deterministic within a pass. Cells may carry a `fmt` key (`{v,fmt}` plain or `{v,f,fmt}`
formula; the server shape-checks it and never evaluates): display formatting implements
General/Number/Integer/Percent/Currency/Date/Date & time/Time/Scientific/Text presets with
half-away rounding, grouping, percent scaling and date/time tokens, falling back to General
for unsupported patterns — `v` itself stays the typed value, so CSV export is unchanged.
Right-clicking (or long-pressing) a grid cell opens a context menu: number-format presets,
Copy, Cut, Paste (tab/newline text spreads across cells; an internal clipboard keeps `{f,v}`
cells intact, system clipboard is best-effort) and Delete, with Ctrl+C/X/V and Delete keys
while not editing. The textarea upgrader’s variables are available too: a Variables button
lists the registry chips for the document’s context (`document:<appointment>` when the sheet
is linked to one, else `template:sheet`), inserting `$app->setting;` at the caret, and cells
display the server-resolved text while storing the token verbatim (route 99970; variables as
formula operands remain a later step). Still open: lookups (`VLOOKUP INDEX MATCH`), styles,
merged cells, freeze panes, column resize, and `.xlsx` import into the grid.

**Lookups, variable operands and XLSX slice in the tree (2026-12-09).** The engine gains
`VLOOKUP INDEX MATCH` with kind-strict exact matching (wildcards for text), linear-scan
approximate matching as a pinned deviation from Excel's binary search, and `INDEX` slice
forms that return ranges (`SUM(INDEX(range,0,2))` works). JawnOS variables are now formula
operands too: `$app->setting` atoms (braced and bare forms included) evaluate from the
resolved-values map the grid fetches with the document — numeric text coerces as usual,
unknown variables are `#NAME?`, and a variable-only formula refreshes on open, on the
Recalculate press, and when its variables are refetched. Loose `.xlsx` files import into the
grid from Preview (formulas, cached values, number formats and the workbook date system
carried over; shared-formula followers become plain values, array/external formulas are
demoted to values and counted in the status line). Export XLSX writes a real workbook from
the live model — plain variable cells as their resolved text, formula cells with `f` plus
recalculated `v` — either as a downloaded file or attached to a composed email (the bytes go
through the house upload route, then a preset compose window with the attachment descriptor,
mirroring the Store's invoice flow); CSV export likewise resolves plain variable cells to
actual values server-side. Still open: styles, merged cells, freeze panes, column resize,
charts/pivots, and on-disk Office exports.

**Grid features slice in the tree (2026-12-09): styles, merges, freeze, column widths.**
Cells may carry a `style` object (bold/italic/underline/strike, fill/text colours,
alignment, font size) toggled from the context menu alongside number formats; styles ride
copy/paste and survive edits, render as inline CSS only where present, and are
shape-checked server-side. Merged ranges live on the sheet (`merges`), anchor-held with
blank slaves (editing a slave is refused), created by Merge right/Merge down (repeating
extends), and are written to XLSX exports; XLSX import now maps merges and cell styles
instead of dropping them. Freeze panes (`freeze:{rows,cols}`, capped at 20, merges may not
cross a freeze line) render as sticky overlays in the single scroller, and column widths
(`colWidths` prefix sums, drag the letter edge, double-click resets) replace the fixed
pitch the window maths was built on. Styles and freeze panes deliberately do not travel
into XLSX files (the vendored writer emits neither; the export status says so). Server
validation caps merges at 256/sheet with blank-slave and overlap checks. Still open:
charts/pivots and hidden rows/columns. Plain CSV/TSV on-disk export landed through the export
route's `on_disk=1` path and the sheet bar's Save to Office folder.
**Spreadsheet comments (2026-12-23):** a sheet carries a bounded `comments` list
`[{r,c,text}]` (validated server-side, 1000/sheet, 2000 chars each); the cell menu Comment
adds, edits or removes one, a red corner marks the cell, and the sheet bar Comments panel lists
them and selects the cell.
**Spreadsheet hidden rows/columns and cell links (2026-12-24):** a sheet carries bounded
`hiddenRows`/`hiddenCols` index lists (validated server-side, unique and in range, capped at
5000 rows and 500 columns); the grid collapses them to zero size in the row/column maths,
skips them when rendering and navigating, and the cell menu's Hide submenu hides the selected
rows or columns and shows them again. XLSX import/export carries hidden rows and columns.
Cells may also carry a `link` (http, https, mailto or `#`, validated on save), shown underlined
and opened on Ctrl/Cmd+click or from the cell menu's Link submenu (add, edit, open, remove);
XLSX import and export carry hyperlinks too. `t/office-hidden-rows-cols.t` and
`t/office-cell-hyperlinks.t` pin the slices.
**XLSX chart and pivot report (2026-12-24):** an imported `.xlsx` archive's chart and
pivot-table parts are counted from the ZIP member names, recorded on the model's
`importReport.converted` (`charts`, `pivots`) and reported on the status line (charts as
placeholders only, pivot tables kept as values); the export status names them as staying in
the Office document rather than the workbook file. `t/office-xlsx-objects.t` pins the report.

- `office_document`, `office_revision`, `office_asset`, the store, migrations and sync fields.
- Create, open, save, revision list, restore; version-checked saves and conflict revisions.
- The virtualised grid; CSV import/export; `.xlsx` import/export.
- The formula engine and recalculation; number formats; merged cells; row/column sizes; freeze.
- The import report and the export report.

**Done when:** a fixture workbook round-trips with the contract’s preserved features intact,
formulas recalculate after an edit, a stale save is refused without losing either copy, and the
phone grid meets the budget.

### Phase 3 — Writer

**First slice in the tree (2026-12-10): block model, DOCX import/edit/export.** A pure,
host-free module (`public/js/manager/office/09_docx.js`) imports `.docx`/`.dotx` with its own
XML parser — heading styles by outline level, bold/italic/underline/strike/super/sub runs,
hyperlinks, grouped bullet/decimal lists with levels, tables with header rows and column
widths, inline images (data URLs under per-image/total caps, oversize ones become named
placeholders), text boxes spliced in, tracked insertions kept and deletions dropped,
equations as bracketed text, comments/footnotes as document notes, and page setup with
headers/footers — while counting converted/dropped features into the model’s import report.
Macro-enabled files are refused (preview-only, as before). The page view
(`08_writer.js`) edits one block at a time (style select, Bold/Italic/Underline), saves
through the same debounced version-checked route as the grid, and reopens from the Saved
documents picker; appointment-attached files import with their appointment link when the
opener passes one. Export builds a fresh minimal OOXML package (ordered emitters, static
styles/numbering, deduped hyperlink rels, inline images, table grid normalised to text
width) and downloads it or attaches it to a composed email through the generalised
99971 compose route. Server-side, writer models are shape-checked only (block/run/image
caps beside the sheet caps); nothing is evaluated. `t/office-writer.t` drives the importer
and exporter against a hand-built fixture workbook in a bare node vm; opening the export in
real Word/LibreOffice remains a manual check (none on this box). Phase 3's named open items are
now in the tree: document parsing runs in a Web Worker (`public/js/office/document_parse_worker.js`)
for DOCX, PPTX and XLSX with a main-thread fallback, and a floating Writer picture wraps
following text beside it in the PDF export (a left/right `wrapBand` the paragraph, list, code
and placeholder drawing reads). `t/office-writer-wrap.t` and `t/office-parse-worker.t` pin them.
**Shared-heap Office parse (2026-12-25):** on a first-party `jawnjs` page the Office import parse runs off the page loop on `jawnos.spawn` over the shared heap (`officeParseOnHeap` in `public/js/manager/office/02_previews.js`, A4.9.5) instead of building a Web Worker; other engines keep the `document_parse_worker.js` Worker path and every engine keeps the `{fallback: true}` main-thread fallback, and a parser refusal (`{error, refused}`) is still returned as-is.
**Writer image alignment (2026-12-23):** a floating picture's Word anchor keeps its left, centre or
right alignment in the model (`officeDocxImpImageAlign`), renders with CSS float or centring in the
Writer page, positions in PDF export and emits `<w:jc>` on the picture paragraph in DOCX export.
**Writer notes (2026-12-23):** imported comments and footnotes are shown read-only through the
Writer toolbar's **Notes** panel (kind, author and text from `model.notes`; nothing is rewritten).

**Asset-backed images (2026-12-10).** `POST /manager/office_app/asset` (99976) stores one
picked PNG/JPEG/GIF/WebP under `document_location/Office/assets` (server-chosen path, temp
file + rename, mode 0600, sniffed type, 2 MB cap) as an `office_asset` row, and
`GET /manager/office_app/asset` (99977) serves its bytes back to the document that names it;
a private document's pictures follow the same grant as its model. Writer’s Insert ▸ Image
and the deck’s Upload image insert by asset id, and DOCX/PPTX/PDF exports resolve the ids to
data URLs on a copy, so the saved model keeps the id and the export embeds the bytes.

**Replace attachment (2026-12-10).** The confirmed second press now exists as
`POST /manager/office_app/replace_attachment` (99973): export a fresh copy as a revision, then
re-read `appointments.file` at write time, keep the previous descriptor in the document’s
revision history, and swap only the named entry — a stale version is refused (409) and a
descriptor not on the appointment is refused (404). The ribbon Replace button arms for five
seconds and asks for the second press.

**Phase 5 privacy slice (2026-12-10).** `POST /manager/office_app/privacy` (99974) marks a
document private/public in its envelope; the window clears the remembered private document and
the variables route refuses its model while the private grant is closed (reusing the house’s
`app_private_now`/`private_revealed`/`private_reachable_now` rules). **Private guard landed
(2026-12-23):** `$office_private_locked` covers the document read, save, revision read, restore,
plain export and replace-attachment routes (403/400) and hides private documents from the
saved-documents list while the grant is closed; assets and variables already used the same rule. `POST /manager/office_app/
sealed_export` (99975) writes a private document’s CSV/TSV under `document_location/Office`
through a server-chosen path and temp file, sealed with `seal_file` and the session suds
(the house key, no second path). The ribbon Private button arms for five seconds to confirm.

- The block document model and page view.
- `.docx` import and export under the fidelity contract.
- Paragraph styles, inline runs, lists, tables, images, links, page setup, headers/footers.
- **Edit a copy** from an appointment attachment; **Replace attachment** as a confirmed action.
- Revisions and the import/export report in the window. *(Revisions listed with conflict copies and
  Restore in the ribbon History panel; the import/export report stays on the status line.)*

**Done when:** a real Word fixture imports, edits and exports; the exported file opens in Word and
LibreOffice; every preserved feature survives; every dropped feature is named in the report.

### Phase 4 — Presentation and PDF

- The deck model; `.pptx` import/export; speaker notes; presentation mode.
- The PDF surface: PDF.js viewer, text/highlight/ink marks, form fill, rotate/reorder/delete
  pages, and **Save a copy** through a guarded route that never rewrites the original.
- PDF export from a deck and, where the layout engine supports it, from Writer.

**PDF surface first slice (2026-12-09).** The read-only PDF preview is now an edit surface: PDF.js
draws the page, pdf-lib writes page order/rotation/deletion, form values and the house marks into
`<name> edited.pdf` through `POST /manager/office_app/pdf_save`. The original is never written.
Text reflow remains a non-goal. `t/office-phase1.t` covers the route guard and the copy.

**Deck editor first slice (2026-12-10).** A house deck (`kind: slides`) now edits in place
(`public/js/manager/office/10_slides.js`): slides with a Title / Title and text / Blank layout,
title and text shapes typed on the canvas, speaker notes, add/delete slides, autosave through
the same version-checked document route as the grid and Writer (with conflict copies), and a
Present mode (Previous/Next, arrow keys, Escape). **Marker feeds Presentation by reference:**
Insert Marker image lists Marker gallery drawings (`/manager/marker/gallery`) and saved Marker
sessions (`/manager/marker/session/list`); inserting one stores `{marker:{file_uuid|session_uuid,
image}}` — the `/file_open` picture URL or the session thumbnail — never copied pixels, and the
server shape-checks that source on save alongside `src` data-URL and `asset` images. The ribbon
(New, the surface tabs, Saved documents, Save) is the one toolbar for all three surfaces, every
control carries its Help label, and a plain open starts on a blank page of the remembered surface
(`last_surface`/`last_document` settings; an untouched blank is reused). `t/office-slides.t` pins
the model helpers and the Marker feed; `t/office-phase2.t` pins the server-side deck validation
and the remember route.

**PPTX import/export slice (2026-12-10).** A loose `.pptx` now imports in the browser like DOCX
does (`11_pptx.js`, riding on `09_docx.js`'s XML parser, zip caps and rels readers): slide order
from `sldIdLst`, title/body placeholders to shapes, tables to pipe-joined text, pictures to
data-URL image shapes under the import caps (oversize/unsupported become bracketed placeholders),
speaker notes, slide size from `sldSz`, and a preserved/converted/dropped report in the status
line; macro packages (`vbaProject.bin` or macroEnabled content types) are refused. Export builds
a fresh minimal package (master, blank layout, theme, notes master when notes exist) from the
house model — Marker images are resolved to bytes by the caller first — and downloads it or
attaches it to a composed email (the compose route now accepts `.pptx`). `t/office-pptx.t` drives
import → export → reparse against a hand-built fixture.

**Tables, charts and PDF slice (2026-12-10).** Slides now carry real table shapes (rows of
plain-text cells: Add table in the editor, cells typed in place, native `a:tbl` graphic frames
on export with the Medium Style 2 table style) and bar/line chart shapes (imported from the
chart part's cached series data, drawn as SVG in the editor, exported back as native chart
parts with cached data and a small embedded workbook generated by a stored-zip writer).
Picture/table/chart shapes share the content band in order (28%–92% of the slide, split evenly)
in the editor, the PPTX export (pictures aspect-fitted into their band) and the new client-side
**Export PDF** (each slide drawn to a canvas and embedded with pdf-lib). Exports were validated
in LibreOffice 26.2 on the table machine: the PPTX export converts to PDF with table and chart
rendering correctly (an early build overlapped table and chart in one band — the band layout is
the fix), and a Writer DOCX export converts with heading, runs, list and table intact.

**Chart-data editing and free placement slice (2026-12-10).** Charts now edit in place:
**Add chart** creates one, and the Chart data panel under the slide edits categories, series
names and values (Add/Delete category and series, Bar/Line switch), redrawing the SVG on
commit. Every shape carries an optional `pos` (slide fractions, server-validated in the slides
save route): drag its Move grip to place it or Resize grip to resize it in the editor, and the
same box drives the PPTX export (`spPr`/`xfrm` offsets, pictures aspect-fitted inside the box),
the PDF export and PPTX import (`xfrm` becomes `pos` again). Unpositioned shapes keep the band
layout above, excluding positioned siblings. Validated in LibreOffice on the table machine
with a placed title/table/line-chart deck rendering exactly as placed.

**Ribbon, variables, zoom and grid mouse slice (2026-12-10).** The window contents drop the
Office heading/description block (the window title bar still says Office); the ribbon carries
icon-set icons (`subs::icon_for`) on New/surfaces/Save/Download/Open with, and the loose-files
list moved behind a **Files** ribbon toggle (hidden by default, shown as an overlay panel), so
the document surface gets the whole window. `$variables` now work in Writer and Presentation
as in the sheet: the variables route scans their text for tokens (context `template:writer` /
`template:slides` for unlinked documents), display shows values while the stored model keeps
tokens (Writer restores raw tokens when a block goes editable; slides textareas always edit
raw, Present mode and charts resolve), and a Variables chip panel inserts a token at the caret
in both surfaces. Ctrl+wheel/trackpad-pinch zooms the Writer page and the slide canvas (shared
`officeAttachPinchZoom` helper). Spreadsheet mouse tools repaired and completed: blank
row/column extension with a minimum clickable grid (a trimmed save no longer strands mouse
users in column A), pointer drag range selection (Shift+arrows too) with range copy/cut/paste/
delete, touch long-press cell menu, and right-click while editing (the menu handler also
accepts the editor overlay).

**Phone layout and Writer Enter slice (2026-12-10).** Under 760px the ribbon becomes a
single sideways-scrolling row of icon-only buttons, the Files panel caps to the viewport
width, the slide rail narrows, chart-data panels scroll sideways, and sheet column grips
widen for thumbs — Office is now usable in a phone-width window, not just a squeezed desktop
one. Writer Enter now splits the block at the caret (new paragraph; a heading continues as a
paragraph; list items split, an empty item outdents or leaves the list) via a pure
`officeDocxSplitRuns` helper, with Shift+Enter keeping the in-block line break; previously
Enter only moved the caret to the next existing block, so a document could not grow by typing.
**Menus, structure and print slice (2026-12-10).** All three surfaces share one submenu-capable
context menu (`officeOpenContextMenu`): the sheet menu regroups into Format (number formats,
styles, alignment, colours), Insert and Delete (rows/columns), Merge and Freeze; Writer blocks
get Style/Insert/Block menus (variables, page break, table, duplicate/delete block); slides get
Slide/Insert/Shape menus (duplicate slide, layout, marker/table/chart/variable insertion,
bring-to-front/send-to-back). The sheet gained insert/delete rows and columns (merges, freeze
counts, selection and active cell shifting with the data) and an effectively unlimited grid —
1000×100 clickable floor with on-scroll growth to the server caps (50,000 rows × 500 columns),
virtualised so only the visible window renders. Charts gained Pie (per-point colours) and
Scatter (editable x values) in editor, PPTX import/export (native chart parts) and PDF; group
shapes import/export/render/PDF recursively (children keep relative positions; only the group
itself drags in v1). Print arrived on every surface: a ribbon Print button plus per-surface
toolbar buttons, printing through a throwaway iframe (Writer page clone with inlined typography,
slide canvas snapshots, sheet used-range table with merge spans). On phones the chart-data panel
spans the stage width and drag handles grow touch padding under 760px. Group children now
drag and resize individually (deltas measured against the group holder, positions stored
group-relative; the chart-data panel and delete also reach grouped shapes), and under 760px
the slide rail becomes a horizontal strip along the top with the canvas full-width below it.

**Phase 4 close-out (2026-12-10).** The remaining Phase 4 gaps closed: Writer **Export PDF**
(pdf-lib text-flow layout over the house model — paragraphs/headings/lists/tables/images with
pagination and header/footer blocks, pure wrap/segment helpers in `09_docx.js`); Present mode
now enters true full-screen (`requestFullscreen` on the deck mount, `fullscreenchange`/Esc
return to editing) where the engine allows it; and nested group shapes (depth 2+) are verified
round-tripping through PPTX with group-relative positions intact. Against the done-when list:
the `.pptx` fixture round-trips under the contract (LibreOffice-validated, with one documented
exception — LO’s scatter import misreads even literal caches, while the exported scatter XML is
schema-correct with caches and embedded workbook); the PDF surface pages offline (vendored
PDF.js, no network) on desktop and phone; a marked-up PDF saves a second copy with marks and
form values, original byte-identical (Phase 1, pinned in `t/office-phase1.t`); and presentation
mode runs full-screen. **Phase 4 is complete.** Phase 3's Replace attachment and
asset-backed image uploads are in the tree, Writer comments/footnotes display read-only in the
Notes panel, floating pictures keep their Word alignment, sheet cell comments have their menu and
Comments panel, and CSV/TSV can be saved on disk under the Office folder; remaining named work
lives in Phase 5
(remote reads and Guide actions' live behaviour). Document search, templates, revision retention,
asset GC and document history with conflict review are in: the Office ribbon searches house
documents by title and text and lists stored revisions (conflict copies marked, Restore brings one
back), the Files panel lists templates, saves the open document as one and cleans unused embedded
images, and the Office window keeps 5–500 revisions per document (default 50).

**Done when:** a `.pptx` fixture round-trips under the contract; a PDF pages offline on desktop and
phone; a marked-up PDF saves a second copy with the marks and form values, and the original is
byte-identical; presentation mode runs full-screen without the browser chrome. *(Met — see the
close-out note above.)*

### Phase 5 — Trust, privacy, sync and the agent

- Private and sealed documents; padlock behaviour; sealed exports.
- Sync and remote reads; conflict review in the window. *(Conflict review landed: History in the
  Office ribbon reads `GET /manager/office_app/document`, lists every stored revision, marks a
  conflict copy (`office_revision_list` carries `conflict => 1`), and Restore posts
  `/manager/office_app/restore` with the chosen revision's uuid
  (`office_document_restore_by_revision`), so a conflict copy sharing its base version with an
  ordinary revision restores the exact row picked; the current version stays in history. Remote
  reads landed 2026-12-24: the ribbon's machine picker and a remote Folders file open relay
  `GET /manager/office_app` and `GET /manager/office_app/file` over the signed peer rail and the
  remote window is read-only.)*
- Search across documents and their text; templates. *(Search landed: `office_document_search` in
  `JawnOS::Office::Store` matches title and model text, `GET /manager/office_app/search`
  serves it, and the ribbon's **Search documents** field opens a result in the window; a private
  document is omitted while the private grant is closed. Templates landed too: a template is an
  `office_document` row with status `template`; `GET /manager/office_app/templates` lists them,
  `POST /manager/office_app/template` saves the open document as one, and
  `POST /manager/office_app/template_new` creates a fresh active document from it. Templates stay
  out of the saved-documents picker and the Guide list; a private document cannot become a
  template.)*
- Guide/Coding capabilities: create a document, fill a template, import a file, export a copy.
  Import remains sandboxed; the agent never bypasses the trust gate. *(Landed 2026-12-10:
  five `office_app` app actions — `documents`, `variables`, `create`, `import`, `export` — with
  a blank model for a create that names only a kind, declared in jawncode and pinned by the
  registry tests.)*
- Revision retention settings. *(Landed: `JawnOS::Office::Store::office_revision_retain` reads the
  `office_app` setting `revision_retain` (5–500, default 50) on every prune, and
  `POST /manager/office_app/retention` saves it from the Office window's **Revisions kept** field
  under Files. Asset GC landed 2026-12-10 as the dry-run script `scripts/office_asset_gc.pl`.)*

**Remote reads and Guide actions live (2026-12-24).** The Office ribbon's machine picker (and a
file opened from a remote Folders window) sends `remote_uuid` to `GET /manager/office_app` and
`GET /manager/office_app/file`; the routes relay the same request over the signed peer rail
(`subs::remote_relay_request`) and a relayed render carries `remoted=yes` so it never relays
again. A remote window is read-only: its root carries `data-remote_uuid`, New/Save/Import/PDF
Save a copy/Private/Replace/History/Search/Saved and the template/retention controls are hidden,
and the JS guards refuse a save, new blank, import or PDF save from it. Folders passes its remote
machine with the file it opens. The Guide read-back work adds the `office_app_document` read
action (`GET /manager/office_app/document`) and verify clauses for `office_app_create`,
`office_app_import` and `office_app_export` (read the document uuid / kind back), with the
generated registry, hand-written fallback speech and golden fixture in step. `t/office-remote-reads.t`
and `t/office-guide-actions.t` drive the real routes, the relay and the live app-action bridge
(confirmation staging, create, document read, variables, CSV import and export, verification and
errors). **Phase 5 is complete (2026-12-24).**

**Office next five slices (2026-12-25).** Five gaps named in the contract landed together: 
- **Writer table merges** — `09_docx.js` now keeps a Word table's `w:gridSpan` and `w:vMerge` on the cell (`span` and `vmerge: 'restart'|'continue'`, the covered slaves pushed with `spanSlave`) instead of flattening them into empty cells, and the DOCX exporter writes `w:gridSpan` / `w:vMerge` (with the combined `tcW`) back out. The page view (`08_writer.js`) draws the merged cell with `colspan`/`rowspan`, the PDF export spans the columns and skips covered cells, and the save route shape-checks `span` (2–100) and `vmerge`.
- **Spreadsheet named ranges, active sheet and column widths** — XLSX import reads `Workbook.Names`, `Workbook.Views.ActiveTab` and `!cols` widths into `model.names`, `model.activeSheet` and `sheet.colWidths` (`wch`/`wpx` → whole pixels), and export writes them back. The formula engine resolves a named range as an operand and as a dependency (`officeFormulaNamedRanges`), so `=SUM(Sales)` recalculates when a covered cell changes, while an unknown name stays `#NAME?`. The grid reopens on the recorded active sheet.
- **Presentation transitions and animations reported** — a slide carrying `p:transition` or `p:timing` counts `transitions` / `animations` in the PPTX import report's dropped list.
- **Writer page columns** — a multi-column `w:cols` section keeps its count on `page.columns` (2–6), the Writer page lays the body out in columns, and the DOCX export writes `w:cols` back.
- **Writer merged cells in the page view** — the `colspan`/`rowspan` drawing above.

`t/office-next5.t` pins the five slices (the pure DOCX/PPTX/formula/sheet modules in a bare node vm).

**Done when:** a private document is invisible while locked and sealed at rest; two devices
produce a conflict revision instead of losing one; the Guide creates a document without ever
writing a loose file.

## 11. Risks

| Risk | Why it matters | Mitigation |
|---|---|---|
| Fidelity loss | A lost header, font or formula reads as a broken file. | House model + contract + fixtures; report every dropped feature; never promise pixel parity. |
| OOXML parser security | Untrusted files in a same-origin page can reach the house session. | Worker + sandboxed iframe + no network + caps; pin and review vendored parsers. |
| Formula correctness | A wrong recalculation is worse than no recalculation. | Closed function list, cycle detection, golden tests against Excel/LibreOffice values. |
| Bundle and memory | Office libraries are large against the PSS and phone budgets. | Per-surface lazy chunks; release on close; measure before adding a library. |
| Phone editing | A sheet and a page are different on a small screen. | Phone layout first-class for text/cells; state the layout limits in Help. |
| Sync conflicts | Two devices can edit the same document. | Monotonic version, stale-save refusal, conflict revision, never discard. |
| Trust confusion | People expect to edit the file they opened. | “Read-only” banner, **Edit a copy**, **Import**, and a report; never a silent write. |
| Scope creep | “Office” can become “replace Microsoft Office”. | Non-goals below; contract and phases gate each surface. |
| Licence drift | A GPL formula or parser engine would contaminate the bundle. | Permissive only; `docs/THIRD-PARTY.md`; review before adoption. |
| Fonts and layout | Missing fonts change every page. | Substitute and report; no web fonts; page view shows the substitution. |
| PDF structure edits | A page reorder or a form flatten can damage a document. | The original is never written; **Save a copy** writes a new file; pdf-lib is the writer; text reflow is refused rather than approximated. |

## 12. Non-goals

- Pixel-perfect Word, Excel or PowerPoint layout.
- Editing legacy binary `.doc/.xls/.ppt`.
- Running macros, VBA, external links or field code.
- Real-time collaborative editing (later, if ever).
- Rewriting the existing text or pictures of a PDF (text reflow); markup, form fill and page order
  are in the PDF surface, saving a copy.
- A server-side LibreOffice/Pandoc dependency.
- Replacing the IDE’s code editor or the Editor app’s magazine articles.
- Storing a document only as a file; the house model is canonical.
- Fetching external images or fonts during import or preview.

## 13. Open questions

1. **Revision retention.** Is 50 revisions per document the right default, and should exports
   beyond that be kept forever?
2. **Export naming and attachment.** Should an export automatically join the source appointment’s
   `file` JSON, or wait for the person to attach it?
3. **Writer v1 cut.** Are headers/footers and page setup in the first Writer release, or after
   lists/tables/images? Are comments and tracked changes v2?
4. **Presentation v1.** Are charts and transitions deferred entirely, or is a rendered chart image
   worth carrying?
5. **Sync conflict UX.** Should the losing copy become a visible conflict document, or a revision
   the person reviews later?
6. **Formula list.** Is the closed v1 function list above the right cut, or does a specific
   spreadsheet need more before it is useful?
7. **Phone parity.** Is slide arrangement on a phone required, or is present/view enough there?
8. **Name.** Is the visible name “Office”, or “Documents” with three surfaces?

## 14. File map (planned)

```
templates/apps/office_app.html.ep        the window and surface tabs
templates/apps/office/writer.html.ep     Writer chrome and page
templates/apps/office/sheet.html.ep      grid chrome
templates/apps/office/presentation.html.ep  deck chrome and present mode
templates/apps/office/preview.html.ep    sandboxed read-only frame
templates/apps/office/import_report.html.ep  preserved / converted / dropped

public/js/manager/office.js              shell (index + parts)
public/js/manager/office/01_shell.js
public/js/manager/office/02_trust.js
public/js/manager/office/03_writer.js
public/js/manager/office/04_sheet.js
public/js/manager/office/05_presentation.js
public/js/manager/office/06_import.js
public/js/manager/office/07_export.js
public/js/manager/office/08_formula.js

lib/JawnOS/Office/Store.pm               tables, revisions, assets, asset GC
scripts/office_asset_gc.pl               the dry-run/apply asset collection
lib/JawnOS/Office/Model.pm               envelope and schema versions
lib/JawnOS/Office/Import.pm              container dispatch and sandbox hand-off
lib/JawnOS/Office/Export.pm              format writers and verification
lib/JawnOS/Office/Formula.pm             server-side checks/golden data if needed
lib/JawnOS/Controller/manager_office.pm  route actions
lib/JawnOS/Routes/manager_office.pm      route rows + @NAMES

database/schema.sql                      three tables
lib/JawnOS/Domain/Migrations.pm          the same CREATE TABLE IF NOT EXISTS
t/office-dispatch.t                      type map and binary refusal
t/office-trust.t                         editable vs read-only
t/office-import-export.t                 fixtures and the fidelity contract
t/office-formula.t                       recalculation and errors
t/office-revisions.t                     version checks and conflicts
```

## 15. Next, concretely

1. **Phase 0 is in the tree.** The type map, the no-binary-as-text guards, the Folders dispatch
   and the shared read-only notice are landed; `t/office-phase0.t` holds them.
2. **Phase 1's first slice and the PDF surface are in the tree.** The Office window, the
   DOCX/XLSX/PDF previews, the guarded preview route and the PDF edit/save-a-copy surface are
   landed; the PPTX preview joins Phase 4. Document search (`GET /manager/office_app/search`)
   and configurable revision retention are now in the Office window.
3. **Phase 2's document core, CSV round-trip, editable grid, formula engine (Group A,
   text/date, lookups), number formats, cell menu, XLSX import/export and grid features
   (styles, merges, freeze, column widths) are in the tree** (see the Phase 2 slice notes).
   Writer's remaining Phase 3 edges (Replace attachment, asset-backed images) have landed;
   hidden rows/columns, cell hyperlinks and the XLSX chart/pivot report landed 2026-12-24, so
   charts/pivots are no longer open. Formula breadth gained `COUNTIF`, `COUNTIFS`, `AVERAGEIF`,
   `AVERAGEIFS` and `IFERROR` on the closed engine. Phase 4's deck editor, `.pptx` import/export, and tables/charts/PDF
   slices (above) are also in the tree, with chart-data editing and free shape placement on top.
   Phase 4 is closed out (see the Phase 4 close-out note): Writer PDF export, true full-screen
   Present mode, and nested groups verified. Asset GC landed as a dry-run script
   (`scripts/office_asset_gc.pl`). Phase 5 is complete (2026-12-24): the machine picker reads a
   peer's office files read-only and the Guide's office actions verify their writes; no named
   work remains in the plan.

## 16. Build slices — proposed open work

The `### Slice` sections below are parsed by `scripts/roadmap_slices.pl` into child jobs under board
job `00000009`. They stay open work: the 2026-12-30 session landed the partial increments named in
each slice's Status note (Slices 2, 3 and 5) and Slices 1 and 4 have not started; the remainder is
carried by follow-up job `00000944`. Each names the files it owns and the contract clause it closes.

### Slice 1 — Writer tracked changes and editable comments

- **Notes editing:** a comment in `model.notes` opens for editing in the Notes panel (author and text) and saves through the same version-checked document route; a footnote stays read-only.
- **Tracked changes:** a tracked insertion/deletion imports as a marked run (`ins`/`del`) instead of flattening to the accepted view, shows with review styling in the page view and exports as `w:ins`/`w:del`; an Accept and a Reject press resolve one change or all.
- **Server check:** the save route shape-checks the run marks and the notes list (bounded text, allowed kinds).
- **Tests:** extend `t/office-writer.t` with tracked-change and comment-edit round-trips; run `perl scripts/tests_for.pl --staged --run`.

Exit: a tracked change survives DOCX import → page edit → DOCX export with Accept/Reject, a comment can be edited and saved, and the existing Writer tests stay green.

**Status (2026-12-30): not started.** Nothing landed for this slice; a worker acked it and stopped on a claim overlap on `lib/JawnOS/Controller/manager_office.pm` with Slice 3's claim. Follow-up session, recommended first partial: shape-check writer `model.notes` in the save route (`action_99964`; array; id/kind/author/text bounds; kind `comment`|`footnote`) with route tests; then make only `kind=comment` rows editable in `officeWriterNotesPopulate` (author and text -> mark dirty -> `officeWriterSave`), footnotes static, pinned in `t/office-writer-notes.t`; then tracked `w:ins`/`w:del` import/export and Accept/Reject with `t/office-writer.t` round-trips.

### Slice 2 — Writer plain text and Markdown import/export

- **Landed 2026-12-30 (partial, job 00000342, v0.1.8209):** pure `officeTextParse` / `officeTextExport` helpers in `public/js/manager/office/09_docx.js` (paragraphs, `h1`-`h6`, bulleted/numbered list blocks, inline bold/italic/code/link runs, 200k-character cap, no DOM or network), with the `md -> model -> md` and `txt -> model -> txt` node-vm round-trip in `t/office-writer-text.t`.
- **Import wiring:** the Writer preview lists `.txt`/`.md` with an Import button like `.docx`, saving the parsed house writer document through the version-checked document route under the existing caps and trust gate.
- **Export:** the Office ribbon exports a writer document as plain text or Markdown (headings, lists, bold/italic, links) using `officeTextExport`, never writing the loose source.
- **Tests:** add the route test to `t/office-writer-text.t`; keep `t/office-writer.t` green.

Exit: a `.md` file imports to a house document, exports back as Markdown, and the loose file is never written.

### Slice 3 — Spreadsheet conditional formatting and data validation reported

- **Landed 2026-12-30 (partial, job 00000343, v0.1.8205):** the XLSX importer preserves conditional-formatting rules and data-validation ranges as bounded sheet metadata (`conditionalFormatting` / `dataValidations`: at most 64 ranges per sheet, 32 rules per range, capped type/operator/formula text, formulas stored as text and never evaluated), records `conditionalFormattingRules` / `dataValidationRanges` in `importReport.converted`, and names both counts on the import status line as kept sheet metadata (pinned by `t/office-xlsx-objects.t`, including a both-parts workbook fixture).
- **Grid rendering:** render the kept subset of preserved conditional formatting and data validation in the grid (the mapped number-format subset; report the rest).
- **Export:** the XLSX export carries the preserved sheet metadata back out.
- **Server check:** shape-check the new sheet keys in `lib/JawnOS/Controller/manager_office.pm` (bounded rule list, range in bounds, no formula evaluation).
- **Report:** name each unsupported rule rather than silently keeping it.

Exit: an imported workbook with conditional formatting and data validation reports both, the kept subset renders or exports, and an unsupported rule is named rather than silent.

### Slice 4 — Spreadsheet chart import as real deck-like chart shapes

- **Model:** a workbook chart imports as a house chart shape on the sheet (kind, categories, series) instead of a placeholder count.
- **Render and export:** the grid draws the chart beside the cells and the XLSX export rebuilds a native chart part from it.
- **Report:** the import report names the charts promoted and any left as placeholders.
- **Tests:** extend `t/office-xlsx-objects.t` and add a chart round-trip in the node-vm harness.

Exit: a workbook with one bar chart imports, shows the chart on the sheet, and exports it back as a native XLSX chart part.

**Status (2026-12-30): not started.** No increment landed tonight (no worker was free after the other slices took the session). Follow-up session, first increment: parse the workbook chart parts during XLSX import into house chart shapes on the sheet (`kind`, `categories`, `series`) instead of only counting them as placeholders, name the promoted and placeholder charts in the import report, and pin it with a node-vm chart round-trip in `t/office-xlsx-objects.t`; then draw the chart beside the cells in the grid and rebuild a native chart part in the XLSX export.

### Slice 5 — Presentation slide reorder by drag and a presenter notes view

- **Landed 2026-12-30 (partial, job 00000345, v0.1.8208):** `public/js/manager/office/10_slides.js` adds the pure non-mutating `officeSlidesReorderedSlides` and model `officeSlidesReorderSlide` helpers and wires Move up / Move down into the Slide context menu; the order saves through the existing dirty/autosave path on the version-checked document route (pinned by `t/office-slides.t`).
- **Rail drag:** drag a slide in the rail to a new index using the landed reorder helper.
- **Presenter view:** Present mode gains a notes pane showing Speaker notes for the current slide and a next-slide preview, toggleable without leaving full screen.
- **Help and tests:** the Presentation help topic names the reorder controls and presenter notes; `t/office-slides.t` covers the reorder helper and the notes view state.

Exit: a slide can be dragged to a new index and saved, Present mode shows speaker notes for the current slide, and the deck still exports to PPTX in the new order.

**Lazy domain guards (2027-01-01, job 00001233 wave 2).** `lib/JawnOS/Domain/Note.pm` now writes `defined subs::decrypter_strict($K, $v)` (a call, not a `defined &subs::name` code-ref test) at the re-seal checks.
