//! Automatic FTS index maintenance replacing the six legacy SQLite triggers
//! (slice 5, job 00000881).
//!
//! The SQLite schema kept `notes_fts` and `appointments_fts` (external-content
//! FTS5 tables) in step with three triggers each — AFTER INSERT, AFTER DELETE
//! and AFTER UPDATE — because a write to the content table does not touch the
//! index otherwise. The native engine owns the index directly, so the same
//! three operations are applied here on [`FtsIndex`]:
//!
//! * `Insert`: index the new row under its rowid (trigger `*_ai`).
//! * `Delete`: drop the row's postings (trigger `*_ad`).
//! * `Update`: drop the old postings and index the new row (trigger `*_au`).
//!
//! The old row values ride along in the change (as the triggers' `old.*`
//! does) so a change feed can carry the exact trigger shape; the native
//! index removes by rowid and only needs the new values.
//!
//! `jawncode_index_fts` had no triggers — the jawncode path maintained it
//! explicitly by delete+insert per capability name — but it is a plain
//! [`FtsTable::JawncodeIndex`] here: the same insert/delete/update row
//! operations, keyed by the row's rowid.
//!
//! [`FtsChangeFeed`] is the change-feed wiring on top: callers record
//! [`FtsChange`]s as row writes happen, and a drain folds each rowid's
//! queued changes and applies the survivors through [`FtsMaintainer`],
//! which is exactly the net effect the triggers would have produced.
//!
//! This is the callable maintenance path for the change feed / DAL seam when
//! the trigger-free switch lands; it performs the same operations the six
//! triggers did, without SQL triggers. `Notes.pm` mirrors it with the
//! `$NOTES_FTS_MAINTAINER` hook.

use std::collections::BTreeMap;

use crate::fts_migration::{FtsMigrationCounts, FtsMigrationReport, FtsMigrationRow};
use crate::{DocId, FtsError, FtsIndex, SearchHit};

/// A content table whose external-content FTS index the six legacy triggers
/// kept in step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum FtsTable {
    /// `notes_fts(text, app)` over `notes`.
    Notes,
    /// `appointments_fts(app, file, notes)` over `appointments`.
    Appointments,
    /// `jawncode_index_fts(name, words, desc, app, grp, surfaces)` over
    /// `jawncode_index` — no legacy triggers (maintained explicitly by the
    /// jawncode path), migrated here as the same row operations.
    JawncodeIndex,
}

impl FtsTable {
    /// The three maintained FTS tables.
    pub const ALL: [FtsTable; 3] = [
        FtsTable::Notes,
        FtsTable::Appointments,
        FtsTable::JawncodeIndex,
    ];

    /// The content table name.
    pub fn name(self) -> &'static str {
        match self {
            FtsTable::Notes => "notes",
            FtsTable::Appointments => "appointments",
            FtsTable::JawncodeIndex => "jawncode_index",
        }
    }

    /// The legacy external-content FTS table the triggers wrote to.
    pub fn fts_name(self) -> &'static str {
        match self {
            FtsTable::Notes => "notes_fts",
            FtsTable::Appointments => "appointments_fts",
            FtsTable::JawncodeIndex => "jawncode_index_fts",
        }
    }

    /// The indexed columns, in the order the triggers inserted them.
    pub fn fields(self) -> &'static [&'static str] {
        match self {
            FtsTable::Notes => &["text", "app"],
            FtsTable::Appointments => &["app", "file", "notes"],
            FtsTable::JawncodeIndex => &["name", "words", "desc", "app", "grp", "surfaces"],
        }
    }

    /// Resolve a content table name; an unknown table is `None`.
    pub fn from_table(name: &str) -> Option<Self> {
        match name {
            "notes" => Some(FtsTable::Notes),
            "appointments" => Some(FtsTable::Appointments),
            "jawncode_index" => Some(FtsTable::JawncodeIndex),
            _ => None,
        }
    }
}

/// One row change against a table, matching the trigger's old/new row shape.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FtsChange<'a> {
    /// AFTER INSERT: the new row is indexed under its rowid.
    Insert {
        rowid: DocId,
        new: &'a [&'a str],
    },
    /// AFTER DELETE: the old row's postings are dropped.
    Delete {
        rowid: DocId,
        old: &'a [&'a str],
    },
    /// AFTER UPDATE: the old row's postings are dropped and the new row is
    /// indexed under the same rowid.
    Update {
        rowid: DocId,
        old: &'a [&'a str],
        new: &'a [&'a str],
    },
}

/// The maintenance applier for one table.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FtsMaintainer {
    table: FtsTable,
}

impl FtsMaintainer {
    /// A maintainer for `table`.
    pub fn new(table: FtsTable) -> Self {
        FtsMaintainer { table }
    }

    /// The table this maintainer serves.
    pub fn table(&self) -> FtsTable {
        self.table
    }

    /// Apply one row change to `index`, mirroring the trigger. A row whose
    /// field count does not match the table's indexed columns is refused
    /// (returns `false`) rather than silently truncated.
    pub fn apply(&self, index: &mut FtsIndex, change: &FtsChange) -> bool {
        let width = self.table.fields().len();
        match change {
            FtsChange::Insert { rowid, new } => {
                if new.len() != width {
                    return false;
                }
                index.add_document(*rowid, new);
                true
            }
            FtsChange::Delete { rowid, old } => {
                if old.len() != width {
                    return false;
                }
                index.remove_document(*rowid);
                true
            }
            FtsChange::Update { rowid, old, new } => {
                if old.len() != width || new.len() != width {
                    return false;
                }
                index.remove_document(*rowid);
                index.add_document(*rowid, new);
                true
            }
        }
    }

    /// Apply a batch of changes in order, returning how many were applied.
    pub fn apply_all(&self, index: &mut FtsIndex, changes: &[FtsChange]) -> usize {
        let mut applied = 0usize;
        for change in changes {
            if self.apply(index, change) {
                applied += 1;
            }
        }
        applied
    }
}

/// An owned [`FtsChange`]: the feed cannot borrow caller rows that may be
/// gone by drain time, so recorded changes carry their field values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OwnedFtsChange {
    /// AFTER INSERT with owned new values.
    Insert { rowid: DocId, new: Vec<String> },
    /// AFTER DELETE with owned old values.
    Delete { rowid: DocId, old: Vec<String> },
    /// AFTER UPDATE with owned old and new values.
    Update {
        rowid: DocId,
        old: Vec<String>,
        new: Vec<String>,
    },
}

impl OwnedFtsChange {
    /// Own a borrowed change (copying its field values).
    pub fn from_borrowed(change: &FtsChange) -> Self {
        match change {
            FtsChange::Insert { rowid, new } => OwnedFtsChange::Insert {
                rowid: *rowid,
                new: new.iter().map(|v| v.to_string()).collect(),
            },
            FtsChange::Delete { rowid, old } => OwnedFtsChange::Delete {
                rowid: *rowid,
                old: old.iter().map(|v| v.to_string()).collect(),
            },
            FtsChange::Update { rowid, old, new } => OwnedFtsChange::Update {
                rowid: *rowid,
                old: old.iter().map(|v| v.to_string()).collect(),
                new: new.iter().map(|v| v.to_string()).collect(),
            },
        }
    }

    /// Apply this change to `index` through `maintainer` (the borrowed-view
    /// the maintainer consumes is built here, in scope for the call).
    pub fn apply_to(&self, maintainer: &FtsMaintainer, index: &mut FtsIndex) -> bool {
        match self {
            OwnedFtsChange::Insert { rowid, new } => maintainer.apply(
                index,
                &FtsChange::Insert { rowid: *rowid, new: &borrowed_fields(new) },
            ),
            OwnedFtsChange::Delete { rowid, old } => maintainer.apply(
                index,
                &FtsChange::Delete { rowid: *rowid, old: &borrowed_fields(old) },
            ),
            OwnedFtsChange::Update { rowid, old, new } => maintainer.apply(
                index,
                &FtsChange::Update {
                    rowid: *rowid,
                    old: &borrowed_fields(old),
                    new: &borrowed_fields(new),
                },
            ),
        }
    }

    /// The rowid this change touches.
    pub fn rowid(&self) -> DocId {
        match self {
            OwnedFtsChange::Insert { rowid, .. }
            | OwnedFtsChange::Delete { rowid, .. }
            | OwnedFtsChange::Update { rowid, .. } => *rowid,
        }
    }

    fn width_ok(&self, width: usize) -> bool {
        match self {
            OwnedFtsChange::Insert { new, .. } => new.len() == width,
            OwnedFtsChange::Delete { old, .. } => old.len() == width,
            OwnedFtsChange::Update { old, new, .. } => {
                old.len() == width && new.len() == width
            }
        }
    }
}

/// What one feed drain did.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FtsFeedReport {
    /// Changes recorded when the drain started (before folding).
    pub recorded: usize,
    /// Changes folded away by per-rowid coalescing.
    pub coalesced: usize,
    /// Surviving changes applied to the index.
    pub applied: usize,
    /// Surviving changes the maintainer refused (wrong field width).
    pub refused: usize,
}

/// The native change feed for one table: record each row write as an
/// [`OwnedFtsChange`], then [`drain`](FtsChangeFeed::drain) folds every
/// rowid's queued changes to their net trigger effect and applies them
/// through [`FtsMaintainer`]. Folding assumes the index is in step with the
/// table before the window (the state a drain leaves it in):
///
/// * insert then update/insert -> insert of the latest values;
/// * insert then delete -> nothing (the row never reaches the index);
/// * update then update -> update from the first old row to the latest;
/// * update then delete -> delete of the first old row;
/// * delete then insert/update -> update from the deleted old row (the row
///   is present again with the latest values);
/// * delete then delete -> the first delete.
///
/// Rowids keep first-occurrence order, so a drain applies rows in the order
/// they were first touched; the index is keyed by rowid, so per-row effects
/// are independent of that order.
#[derive(Debug, Clone)]
pub struct FtsChangeFeed {
    table: FtsTable,
    pending: Vec<OwnedFtsChange>,
}

impl FtsChangeFeed {
    /// An empty feed for `table`.
    pub fn new(table: FtsTable) -> Self {
        FtsChangeFeed { table, pending: Vec::new() }
    }

    /// The table this feed serves.
    pub fn table(&self) -> FtsTable {
        self.table
    }

    /// Changes queued but not yet drained.
    pub fn len(&self) -> usize {
        self.pending.len()
    }

    /// Whether nothing is queued.
    pub fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }

    /// The queued changes, in record order (before folding).
    pub fn pending(&self) -> &[OwnedFtsChange] {
        &self.pending
    }

    /// Drop every queued change without applying it.
    pub fn clear(&mut self) {
        self.pending.clear();
    }

    /// Record one borrowed change; a row whose field count does not match
    /// the table's indexed columns is refused (`false`) and never queued.
    pub fn record(&mut self, change: &FtsChange) -> bool {
        self.record_owned(OwnedFtsChange::from_borrowed(change))
    }

    /// Record one owned change, with the same width rule as [`record`](Self::record).
    pub fn record_owned(&mut self, change: OwnedFtsChange) -> bool {
        if !change.width_ok(self.table.fields().len()) {
            return false;
        }
        self.pending.push(change);
        true
    }

    /// Fold queued changes per rowid to their net effect (see the type
    /// docs), returning how many were folded away. The survivors stay
    /// queued in first-occurrence rowid order.
    pub fn coalesce(&mut self) -> usize {
        let before = self.pending.len();
        let mut folded: Vec<OwnedFtsChange> = Vec::with_capacity(before);
        for change in std::mem::take(&mut self.pending) {
            match folded.iter().position(|c| c.rowid() == change.rowid()) {
                Some(idx) => {
                    let first = folded.remove(idx);
                    if let Some(merged) = merge_changes(first, change) {
                        folded.insert(idx, merged);
                    }
                    // None: insert-then-delete cancels the row entirely.
                }
                None => folded.push(change),
            }
        }
        self.pending = folded;
        before - self.pending.len()
    }

    /// Fold and apply every queued change to `index` through the table's
    /// maintainer, clearing the feed. Returns the drain counts.
    pub fn drain(&mut self, index: &mut FtsIndex) -> FtsFeedReport {
        let recorded = self.pending.len();
        let coalesced = self.coalesce();
        let maintainer = FtsMaintainer::new(self.table);
        let mut report = FtsFeedReport { recorded, coalesced, applied: 0, refused: 0 };
        for change in std::mem::take(&mut self.pending) {
            if change.apply_to(&maintainer, index) {
                report.applied += 1;
            } else {
                report.refused += 1;
            }
        }
        report
    }
}

/// Owned field values as the borrowed `&[&str]` slice a maintainer takes.
fn borrowed_fields<'a>(values: &'a [String]) -> Vec<&'a str> {
    values.iter().map(|v| v.as_str()).collect()
}

/// The net effect of `first` followed by `next` on the same rowid, or `None`
/// when the pair cancels (insert then delete). Widths are pre-validated by
/// the feed, so the merged change keeps the first change's old row and the
/// latest change's new row.
fn merge_changes(first: OwnedFtsChange, next: OwnedFtsChange) -> Option<OwnedFtsChange> {
    use OwnedFtsChange::*;
    let rowid = first.rowid();
    match (first, next) {
        (Insert { .. }, Insert { new, .. }) => Some(Insert { rowid, new }),
        (Insert { .. }, Update { new, .. }) => Some(Insert { rowid, new }),
        (Insert { .. }, Delete { .. }) => None,
        (Update { old, .. }, Insert { new, .. }) => Some(Update { rowid, old, new }),
        (Update { old, .. }, Update { new, .. }) => Some(Update { rowid, old, new }),
        (Update { old, .. }, Delete { .. }) => Some(Delete { rowid, old }),
        (Delete { old, .. }, Insert { new, .. }) => Some(Update { rowid, old, new }),
        (Delete { old, .. }, Update { new, .. }) => Some(Update { rowid, old, new }),
        (Delete { old, .. }, Delete { .. }) => Some(Delete { rowid, old }),
    }
}

/// The three maintained FTS indexes and their change feeds, keyed by
/// [`FtsTable`]: the single write-path owner the service/exec seam drives.
/// A row write records against its table ([`record`](FtsIndexSet::record)),
/// a drain folds that table's queued changes to their net trigger effect
/// and applies them to its own index, and a content migration builds one
/// table's index from its legacy rows. Each table's documents, terms and
/// postings stay separate, so `notes_fts`, `appointments_fts` and
/// `jawncode_index_fts` each read only their own index.
#[derive(Debug)]
pub struct FtsIndexSet {
    slots: BTreeMap<FtsTable, FtsIndexSlot>,
}

#[derive(Debug)]
struct FtsIndexSlot {
    index: FtsIndex,
    feed: FtsChangeFeed,
}

impl Default for FtsIndexSet {
    fn default() -> Self {
        FtsIndexSet::new()
    }
}

impl FtsIndexSet {
    /// An empty index set: every maintained table has an empty index and feed.
    pub fn new() -> Self {
        let mut slots = BTreeMap::new();
        for table in FtsTable::ALL {
            slots.insert(
                table,
                FtsIndexSlot {
                    index: FtsIndex::new(),
                    feed: FtsChangeFeed::new(table),
                },
            );
        }
        FtsIndexSet { slots }
    }

    fn slot(&self, table: FtsTable) -> &FtsIndexSlot {
        self.slots.get(&table).expect("every maintained table has a slot")
    }

    fn slot_mut(&mut self, table: FtsTable) -> &mut FtsIndexSlot {
        self.slots.get_mut(&table).expect("every maintained table has a slot")
    }

    /// The native index for `table`.
    pub fn index(&self, table: FtsTable) -> &FtsIndex {
        &self.slot(table).index
    }

    /// Changes recorded for `table` and not yet drained.
    pub fn pending(&self, table: FtsTable) -> usize {
        self.slot(table).feed.len()
    }

    /// Record one borrowed row change against `table`; a wrong-width row is
    /// refused (`false`) and never queued.
    pub fn record(&mut self, table: FtsTable, change: &FtsChange) -> bool {
        self.slot_mut(table).feed.record(change)
    }

    /// Record one owned row change against `table`, with the same width rule.
    pub fn record_owned(&mut self, table: FtsTable, change: OwnedFtsChange) -> bool {
        self.slot_mut(table).feed.record_owned(change)
    }

    /// Fold and apply `table`'s queued changes to its index, clearing its feed.
    pub fn drain(&mut self, table: FtsTable) -> FtsFeedReport {
        let slot = self.slot_mut(table);
        slot.feed.drain(&mut slot.index)
    }

    /// Drain every table in [`FtsTable::ALL`] order, reporting each drain.
    pub fn drain_all(&mut self) -> Vec<(FtsTable, FtsFeedReport)> {
        FtsTable::ALL
            .iter()
            .map(|table| (*table, self.drain(*table)))
            .collect()
    }

    /// Apply one change to `table`'s index directly (no queue), through that
    /// table's maintainer.
    pub fn apply(&mut self, table: FtsTable, change: &FtsChange) -> bool {
        FtsMaintainer::new(table).apply(&mut self.slot_mut(table).index, change)
    }

    /// Build `table`'s index from its legacy content rows, replacing any
    /// previous index for that table, and report the migrated state.
    pub fn migrate(
        &mut self,
        table: FtsTable,
        rows: &[FtsMigrationRow],
    ) -> (FtsMigrationReport, FtsMigrationCounts) {
        let (index, report, counts) = crate::fts_migration::migrate_fts_rows(table, rows);
        self.slot_mut(table).index = index;
        (report, counts)
    }

    /// Run a search over `table`'s index (BM25, the same query grammar as
    /// [`FtsIndex::search`]).
    pub fn search(
        &self,
        table: FtsTable,
        query: &str,
        limit: usize,
    ) -> Result<Vec<SearchHit>, FtsError> {
        self.slot(table).index.search(query, limit)
    }

    /// Documents indexed for `table`.
    pub fn document_count(&self, table: FtsTable) -> usize {
        self.slot(table).index.document_count()
    }

    /// Documents across all three maintained tables.
    pub fn total_documents(&self) -> usize {
        FtsTable::ALL
            .iter()
            .map(|table| self.document_count(*table))
            .sum()
    }

    /// The measured state of `table`'s index for the scorecard row.
    pub fn report(&self, table: FtsTable) -> FtsMigrationReport {
        let index = &self.slot(table).index;
        FtsMigrationReport {
            table,
            documents: index.document_count(),
            terms: index.term_count(),
            postings: index.posting_count(),
            segment_bytes: index.serialize().len(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::FtsIndex;

    #[test]
    fn maintenance_matches_triggers_for_notes_and_appointments() {
        let mut index = FtsIndex::new();
        let m = FtsMaintainer::new(FtsTable::Notes);
        // AFTER INSERT (notes_fts_ai): the new row is indexed under its rowid.
        assert!(m.apply(
            &mut index,
            &FtsChange::Insert {
                rowid: 1,
                new: &["the kitchen tile", "notes"],
            }
        ));
        assert!(m.apply(
            &mut index,
            &FtsChange::Insert {
                rowid: 2,
                new: &["the garden bench", "notes"],
            }
        ));
        assert_eq!(index.document_count(), 2);
        assert_eq!(index.search("kitchen", 5).unwrap()[0].doc_id, 1);

        // AFTER UPDATE (notes_fts_au): old postings are dropped, new indexed.
        assert!(m.apply(
            &mut index,
            &FtsChange::Update {
                rowid: 1,
                old: &["the kitchen tile", "notes"],
                new: &["the bathroom tile", "notes"],
            }
        ));
        assert!(index.search("kitchen", 5).unwrap().is_empty());
        assert_eq!(index.search("bathroom", 5).unwrap()[0].doc_id, 1);
        assert_eq!(index.document_count(), 2);

        // AFTER DELETE (notes_fts_ad): the row's postings are gone.
        assert!(m.apply(
            &mut index,
            &FtsChange::Delete {
                rowid: 1,
                old: &["the bathroom tile", "notes"],
            }
        ));
        assert!(index.search("bathroom", 5).unwrap().is_empty());
        assert_eq!(index.document_count(), 1);

        // Appointments carries the (app, file, notes) triple of
        // appointments_fts.
        let mut appts = FtsIndex::new();
        let am = FtsMaintainer::new(FtsTable::Appointments);
        assert_eq!(am.table().fields(), &["app", "file", "notes"]);
        assert!(am.apply(
            &mut appts,
            &FtsChange::Insert {
                rowid: 9,
                new: &["appointments", "scan.pdf", "follow up with the dentist"],
            }
        ));
        assert_eq!(appts.search("dentist", 5).unwrap()[0].doc_id, 9);
        assert!(am.apply(
            &mut appts,
            &FtsChange::Update {
                rowid: 9,
                old: &["appointments", "scan.pdf", "follow up with the dentist"],
                new: &["appointments", "scan.pdf", "book the car service"],
            }
        ));
        assert!(appts.search("dentist", 5).unwrap().is_empty());
        assert_eq!(appts.search("service", 5).unwrap()[0].doc_id, 9);
        assert!(am.apply(
            &mut appts,
            &FtsChange::Delete {
                rowid: 9,
                old: &["appointments", "scan.pdf", "book the car service"],
            }
        ));
        assert_eq!(appts.document_count(), 0);
    }

    #[test]
    fn maintenance_rejects_wrong_field_count_and_names_tables() {
        let mut index = FtsIndex::new();
        let m = FtsMaintainer::new(FtsTable::Notes);
        assert_eq!(FtsTable::Notes.name(), "notes");
        assert_eq!(FtsTable::Notes.fts_name(), "notes_fts");
        assert_eq!(FtsTable::Appointments.fts_name(), "appointments_fts");
        assert_eq!(FtsTable::from_table("notes"), Some(FtsTable::Notes));
        assert_eq!(
            FtsTable::from_table("appointments"),
            Some(FtsTable::Appointments)
        );
        // jawncode_index_fts had no triggers but migrates as the same
        // row operations under its explicit-maintenance column shape.
        assert_eq!(
            FtsTable::from_table("jawncode_index"),
            Some(FtsTable::JawncodeIndex)
        );
        assert_eq!(FtsTable::JawncodeIndex.fts_name(), "jawncode_index_fts");
        assert_eq!(
            FtsTable::JawncodeIndex.fields(),
            &["name", "words", "desc", "app", "grp", "surfaces"]
        );
        // notes_fts indexes (text, app); a wrong-width row is refused, not
        // silently truncated.
        assert!(!m.apply(
            &mut index,
            &FtsChange::Insert {
                rowid: 1,
                new: &["only text"],
            }
        ));
        assert!(!m.apply(&mut index, &FtsChange::Delete { rowid: 1, old: &[] }));
        assert_eq!(index.document_count(), 0);
        assert!(m.apply(
            &mut index,
            &FtsChange::Insert {
                rowid: 1,
                new: &["text", "app"],
            }
        ));
        assert_eq!(index.document_count(), 1);
    }

    #[test]
    fn maintenance_apply_all_counts_applied_changes() {
        let mut index = FtsIndex::new();
        let m = FtsMaintainer::new(FtsTable::Notes);
        let applied = m.apply_all(
            &mut index,
            &[
                FtsChange::Insert {
                    rowid: 1,
                    new: &["alpha", "notes"],
                },
                FtsChange::Insert {
                    rowid: 2,
                    new: &["beta", "notes"],
                },
                FtsChange::Insert {
                    rowid: 3,
                    new: &["too few"],
                },
            ],
        );
        assert_eq!(applied, 2);
        assert_eq!(index.document_count(), 2);
    }

    #[test]
    fn feed_folds_insert_update_delete_of_a_new_row_to_nothing() {
        let mut index = FtsIndex::new();
        let mut feed = FtsChangeFeed::new(FtsTable::Notes);
        assert_eq!(feed.table(), FtsTable::Notes);
        assert!(feed.record(&FtsChange::Insert {
            rowid: 1,
            new: &["the kitchen tile", "notes"],
        }));
        assert!(feed.record(&FtsChange::Update {
            rowid: 1,
            old: &["the kitchen tile", "notes"],
            new: &["the bathroom tile", "notes"],
        }));
        assert!(feed.record(&FtsChange::Delete {
            rowid: 1,
            old: &["the bathroom tile", "notes"],
        }));
        // A wrong-width row is refused at record time and never queued.
        assert!(!feed.record(&FtsChange::Insert { rowid: 2, new: &["too few"] }));
        assert_eq!(feed.len(), 3);
        let report = feed.drain(&mut index);
        assert_eq!(
            report,
            FtsFeedReport { recorded: 3, coalesced: 3, applied: 0, refused: 0 }
        );
        assert!(feed.is_empty());
        assert_eq!(index.document_count(), 0);
        assert!(index.search("tile", 5).unwrap().is_empty());
    }

    #[test]
    fn feed_folds_to_the_latest_values_and_deletes_preexisting_rows() {
        let mut index = FtsIndex::new();
        let m = FtsMaintainer::new(FtsTable::Notes);
        // Row 1 is already in step before the feed window opens.
        assert!(m.apply(
            &mut index,
            &FtsChange::Insert { rowid: 1, new: &["alpha tile", "notes"] }
        ));
        let mut feed = FtsChangeFeed::new(FtsTable::Notes);
        // insert+update on row 2 folds to one insert of the latest values.
        assert!(feed.record(&FtsChange::Insert {
            rowid: 2,
            new: &["first draft", "notes"],
        }));
        assert!(feed.record(&FtsChange::Update {
            rowid: 2,
            old: &["first draft", "notes"],
            new: &["final version", "notes"],
        }));
        // update+update+delete on pre-existing row 1 folds to one delete.
        assert!(feed.record(&FtsChange::Update {
            rowid: 1,
            old: &["alpha tile", "notes"],
            new: &["beta tile", "notes"],
        }));
        assert!(feed.record(&FtsChange::Update {
            rowid: 1,
            old: &["beta tile", "notes"],
            new: &["gamma tile", "notes"],
        }));
        assert!(feed.record(&FtsChange::Delete {
            rowid: 1,
            old: &["gamma tile", "notes"],
        }));
        let report = feed.drain(&mut index);
        assert_eq!(
            report,
            FtsFeedReport { recorded: 5, coalesced: 3, applied: 2, refused: 0 }
        );
        assert_eq!(index.document_count(), 1);
        assert!(index.search("draft", 5).unwrap().is_empty());
        assert_eq!(index.search("final", 5).unwrap()[0].doc_id, 2);
        assert!(index.search("tile", 5).unwrap().is_empty());
    }

    #[test]
    fn feed_delete_then_insert_replaces_and_coalesce_is_idempotent() {
        let mut index = FtsIndex::new();
        let m = FtsMaintainer::new(FtsTable::Notes);
        assert!(m.apply(
            &mut index,
            &FtsChange::Insert { rowid: 7, new: &["old text", "notes"] }
        ));
        let mut feed = FtsChangeFeed::new(FtsTable::Notes);
        assert!(feed.record(&FtsChange::Delete {
            rowid: 7,
            old: &["old text", "notes"],
        }));
        assert!(feed.record(&FtsChange::Insert {
            rowid: 7,
            new: &["new text", "notes"],
        }));
        assert_eq!(feed.coalesce(), 1);
        assert_eq!(feed.coalesce(), 0, "folding a folded feed changes nothing");
        assert_eq!(feed.pending().len(), 1);
        match &feed.pending()[0] {
            OwnedFtsChange::Update { rowid, old, new } => {
                assert_eq!(*rowid, 7);
                assert_eq!(old, &["old text", "notes"]);
                assert_eq!(new, &["new text", "notes"]);
            }
            other => panic!("delete+insert must fold to an update, got {other:?}"),
        }
        let report = feed.drain(&mut index);
        assert_eq!(report.applied, 1);
        assert!(index.search("old", 5).unwrap().is_empty());
        assert_eq!(index.search("new", 5).unwrap()[0].doc_id, 7);
        assert_eq!(index.document_count(), 1);
    }

    #[test]
    fn feed_drives_appointments_and_jawncode_tables() {
        // Appointments through the feed, in first-touch order across rowids.
        let mut appts = FtsIndex::new();
        let mut feed = FtsChangeFeed::new(FtsTable::Appointments);
        assert!(feed.record_owned(OwnedFtsChange::Insert {
            rowid: 2,
            new: vec!["appointments".into(), "b.pdf".into(), "second row".into()],
        }));
        assert!(feed.record_owned(OwnedFtsChange::Insert {
            rowid: 1,
            new: vec!["appointments".into(), "a.pdf".into(), "first row".into()],
        }));
        assert!(!feed.record_owned(OwnedFtsChange::Insert {
            rowid: 3,
            new: vec!["too".into(), "few".into()],
        }));
        let report = feed.drain(&mut appts);
        assert_eq!(
            report,
            FtsFeedReport { recorded: 2, coalesced: 0, applied: 2, refused: 0 }
        );
        assert_eq!(appts.document_count(), 2);
        assert_eq!(appts.search("second", 5).unwrap()[0].doc_id, 2);

        // jawncode_index_fts (name, words, desc, app, grp, surfaces): the
        // explicit delete+insert maintenance is the same row operations.
        let mut jc = FtsIndex::new();
        let mut feed = FtsChangeFeed::new(FtsTable::JawncodeIndex);
        let row1 = [
            "mailbox_count_threads",
            "count threads folder",
            "Count threads in a folder",
            "mailbox",
            "comms",
            "voice guide",
        ];
        let row2 = [
            "mailbox_count_threads",
            "count threads folder unread",
            "Count unread threads in a folder",
            "mailbox",
            "comms",
            "voice guide",
        ];
        assert!(feed.record(&FtsChange::Insert { rowid: 42, new: &row1 }));
        assert!(feed.record(&FtsChange::Update { rowid: 42, old: &row1, new: &row2 }));
        let report = feed.drain(&mut jc);
        assert_eq!(
            report,
            FtsFeedReport { recorded: 2, coalesced: 1, applied: 1, refused: 0 }
        );
        assert_eq!(jc.search("unread", 5).unwrap()[0].doc_id, 42);
        assert!(feed.record(&FtsChange::Delete { rowid: 42, old: &row2 }));
        assert_eq!(feed.drain(&mut jc).applied, 1);
        assert_eq!(jc.document_count(), 0);
    }

    #[test]
    fn index_set_drains_each_table_into_its_own_index() {
        let mut set = FtsIndexSet::default();
        assert_eq!(set.total_documents(), 0);
        assert_eq!(set.pending(FtsTable::Notes), 0);
        // A notes write and an appointments write record against their own
        // table only.
        assert!(set.record(
            FtsTable::Notes,
            &FtsChange::Insert {
                rowid: 1,
                new: &["the kitchen tile", "notes"],
            }
        ));
        assert!(set.record(
            FtsTable::Notes,
            &FtsChange::Update {
                rowid: 1,
                old: &["the kitchen tile", "notes"],
                new: &["the bathroom tile", "notes"],
            }
        ));
        assert!(set.record(
            FtsTable::Appointments,
            &FtsChange::Insert {
                rowid: 9,
                new: &["appointments", "scan.pdf", "dentist follow up"],
            }
        ));
        // A wrong-width row is refused at record time and never queued.
        assert!(!set.record(
            FtsTable::JawncodeIndex,
            &FtsChange::Insert {
                rowid: 3,
                new: &["only", "two"],
            }
        ));
        assert_eq!(set.pending(FtsTable::Notes), 2);
        assert_eq!(set.pending(FtsTable::Appointments), 1);
        assert_eq!(set.pending(FtsTable::JawncodeIndex), 0);

        let reports = set.drain_all();
        assert_eq!(reports.len(), 3);
        assert_eq!(
            reports[0],
            (
                FtsTable::Notes,
                FtsFeedReport { recorded: 2, coalesced: 1, applied: 1, refused: 0 }
            )
        );
        assert_eq!(
            reports[1],
            (
                FtsTable::Appointments,
                FtsFeedReport { recorded: 1, coalesced: 0, applied: 1, refused: 0 }
            )
        );
        assert_eq!(
            reports[2],
            (FtsTable::JawncodeIndex, FtsFeedReport::default())
        );

        // Each table's index holds only its own rows; the folded update won.
        assert_eq!(set.document_count(FtsTable::Notes), 1);
        assert_eq!(set.document_count(FtsTable::Appointments), 1);
        assert_eq!(set.document_count(FtsTable::JawncodeIndex), 0);
        assert_eq!(set.total_documents(), 2);
        assert!(set.search(FtsTable::Notes, "kitchen", 5).unwrap().is_empty());
        assert_eq!(
            set.search(FtsTable::Notes, "bathroom", 5).unwrap()[0].doc_id,
            1
        );
        assert_eq!(
            set.search(FtsTable::Appointments, "dentist", 5).unwrap()[0].doc_id,
            9
        );
        assert!(set.search(FtsTable::Notes, "dentist", 5).unwrap().is_empty());
        assert_eq!(set.pending(FtsTable::Notes), 0);
    }

    #[test]
    fn index_set_migrates_and_searches_the_three_tables() {
        let mut set = FtsIndexSet::new();
        let notes = [FtsMigrationRow {
            rowid: 1,
            fields: &["alpha launch notes", "notes"],
        }];
        let (report, counts) = set.migrate(FtsTable::Notes, &notes);
        assert_eq!(counts, FtsMigrationCounts { indexed: 1, refused: 0 });
        assert_eq!(report.documents, 1);
        assert!(report.segment_bytes > 0);
        assert_eq!(set.report(FtsTable::Notes).documents, 1);
        let jawncode = [FtsMigrationRow {
            rowid: 42,
            fields: &[
                "mailbox_count_threads",
                "count threads",
                "count threads",
                "mailbox",
                "comms",
                "voice guide",
            ],
        }];
        let (report, _) = set.migrate(FtsTable::JawncodeIndex, &jawncode);
        assert_eq!(report.table, FtsTable::JawncodeIndex);
        assert_eq!(
            set.search(FtsTable::JawncodeIndex, "threads", 5).unwrap()[0].doc_id,
            42
        );
        assert!(set.search(FtsTable::Appointments, "threads", 5).unwrap().is_empty());
        // A migration replaces that table's index and leaves the others.
        let (report, _) = set.migrate(FtsTable::Notes, &[]);
        assert_eq!(report.documents, 0);
        assert_eq!(set.total_documents(), 1);
    }

    #[test]
    fn index_set_applies_a_single_change_directly() {
        let mut set = FtsIndexSet::new();
        assert!(set.apply(
            FtsTable::Notes,
            &FtsChange::Insert {
                rowid: 4,
                new: &["delta fresh item", "notes"],
            }
        ));
        assert_eq!(set.document_count(FtsTable::Notes), 1);
        assert_eq!(set.pending(FtsTable::Notes), 0);
        assert!(set.apply(
            FtsTable::Notes,
            &FtsChange::Delete {
                rowid: 4,
                old: &["delta fresh item", "notes"],
            }
        ));
        assert_eq!(set.document_count(FtsTable::Notes), 0);
    }
}
