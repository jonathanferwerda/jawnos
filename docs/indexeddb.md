# IndexedDB: schema versions, compatibility and backfill

The browser stores that outlive a build — the text history, the coding drafts and
Office's virtual document models — live in IndexedDB. That data belongs to the
browser profile, not to the tree. **The JawnOS `VERSION` is not the schema
version.** A build bump changes no store and must not touch the data.

## The stores

| Database | Store | Keeps | Cleared |
|---|---|---|---|
| `jawnos_text` | `drafts` | the latest unsent text per document | on send/save |
| `jawnos_text` | `versions` | text snapshots, newest last | 100 kept, 30 days |
| `jawnos_drafts` | `drafts` | the coding chat's unsent text | on send |
| `jawnos_documents` | `models` | Office sheet/deck model as JSON + its base | on a successful save |

All three open through `public/js/manager/idb.js` (`jawnosIdbOpen`) with a
`jawnos_*_schema` constant and a `jawnos_*_steps` list.

## When the shape changes

1. Bump that store's `jawnos_*_schema` by one.
2. Add a step to `jawnos_*_steps`:

   ```js
   { version: 2, up: function (db, tx) {
       jawnosIdbBackfill(tx, 'drafts', function (rec) {
           rec.base = rec.base || '';
           return rec;
       });
   } }
   ```

3. Create a new store or index in the step's `up` (or in `migrate`), and backfill
   the records that already exist with `jawnosIdbBackfill(tx, store, fn)`.
4. **Never** call `deleteDatabase` and never clear a store on an upgrade. A
   migration moves old records forward; it does not start over.

The steps run inside the `versionchange` transaction, so the old records are
backfilled before the first read of the new build.

## An older build meeting a newer database

A rollback, a second tab, or a page served by an old worker can meet a database
a newer build created. Opening it with the older version throws `VersionError`.
`jawnosIdbOpen` catches that and reopens **without a version**, reading the stores
and fields it knows; extra stores and fields are ignored. It never lowers the
version and never clears the data. That is why a record reader defaults a missing
field instead of assuming the newest shape.

## What is stored

Only plain data. A DOM node, a function or a cyclic reference is refused: the
text store holds strings, and Office's `jawnosDocPlain` serialises the model to
JSON text before it reaches IndexedDB. The live objects never cross the boundary.

## Related

- `public/js/manager/text_history.js` — the text drafts, versions and the History
  panel the IDE and the text-editor upgrader use.
- `public/js/manager/coding/03_reload.js` — the coding chat's unsent text.
- `public/js/manager/office/12_documents.js` — the Office spreadsheet and deck
  models.
