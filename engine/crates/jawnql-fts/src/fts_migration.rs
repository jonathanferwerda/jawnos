//! Legacy FTS-table content migration for the slice-5 native index (job
//! 00000881).
//!
//! `notes_fts` (`text`, `app`), `appointments_fts` (`app`, `file`, `notes`)
//! and `jawncode_index_fts` (`name`, `words`, `desc`, `app`, `grp`,
//! `surfaces`) were SQLite external-content FTS5 tables over `notes`,
//! `appointments` and `jawncode_index`. The native engine owns an
//! [`FtsIndex`] keyed by the content rowid, so migrating a table means
//! reading its content rows (`SELECT rowid, <fields> FROM <table>`)
//! and indexing each under its rowid with the same field list and width
//! rule [`FtsMaintainer`](crate::maintenance::FtsMaintainer) applies on a
//! single write.
//!
//! Callers hand each row to [`FtsMigrator::add_row`] (or a whole batch to
//! [`migrate_fts_rows`]). A row whose field count does not match the
//! table's indexed columns is refused, never truncated, so a half-rebuilt
//! index cannot smuggle a wrong-shape row into the postings. Re-offering a
//! rowid replaces it — `add_document` retires the old postings — matching
//! the trigger's insert-or-replace and letting a resumed migration replay
//! rows safely. An empty row is still a document (the trigger indexed it);
//! it simply contributes no postings.

use crate::maintenance::FtsTable;
use crate::{DocId, FtsIndex};

/// One content row offered to the native FTS index: the SQLite rowid and the
/// table's indexed field values in [`FtsTable::fields`] order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FtsMigrationRow<'a> {
    /// The native index doc id (the content row's SQLite rowid).
    pub rowid: DocId,
    /// The indexed fields, in `FtsTable::fields` order.
    pub fields: &'a [&'a str],
}

/// What offering one content row to the migrator did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FtsRowOutcome {
    /// The row is in the native index under its rowid.
    Indexed,
    /// The row was refused: its field count does not match the table's
    /// indexed columns.
    Refused,
}

/// Row counts from a migration batch.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FtsMigrationCounts {
    /// Rows whose fields entered the index.
    pub indexed: usize,
    /// Wrong-width rows refused.
    pub refused: usize,
}

/// What the migrated index holds, measured for the scorecard row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FtsMigrationReport {
    /// The migrated table.
    pub table: FtsTable,
    /// Documents in the native index (content rows migrated).
    pub documents: usize,
    /// Distinct terms in the index.
    pub terms: usize,
    /// Total postings across all terms.
    pub postings: usize,
    /// Bytes of the persisted `JQFTS1` segment (`FtsIndex::serialize`).
    pub segment_bytes: usize,
}

/// Turns content rows of one legacy FTS table into a native
/// [`FtsIndex`].
#[derive(Debug)]
pub struct FtsMigrator {
    table: FtsTable,
    index: FtsIndex,
    counts: FtsMigrationCounts,
}

impl FtsMigrator {
    /// An empty migrator for `table`.
    pub fn new(table: FtsTable) -> Self {
        FtsMigrator {
            table,
            index: FtsIndex::new(),
            counts: FtsMigrationCounts::default(),
        }
    }

    /// The table this migrator serves.
    pub fn table(&self) -> FtsTable {
        self.table
    }

    /// Offer one content row to the index.
    pub fn add_row(&mut self, row: &FtsMigrationRow) -> FtsRowOutcome {
        if row.fields.len() != self.table.fields().len() {
            self.counts.refused += 1;
            return FtsRowOutcome::Refused;
        }
        self.index.add_document(row.rowid, row.fields);
        self.counts.indexed += 1;
        FtsRowOutcome::Indexed
    }

    /// Offer a batch of rows in order, returning the counts for this batch.
    pub fn add_rows(&mut self, rows: &[FtsMigrationRow]) -> FtsMigrationCounts {
        let before = self.counts;
        for row in rows {
            self.add_row(row);
        }
        FtsMigrationCounts {
            indexed: self.counts.indexed - before.indexed,
            refused: self.counts.refused - before.refused,
        }
    }

    /// The native index built so far.
    pub fn index(&self) -> &FtsIndex {
        &self.index
    }

    /// Consume the migrator and return the native index.
    pub fn into_index(self) -> FtsIndex {
        self.index
    }

    /// The cumulative row counts.
    pub fn counts(&self) -> FtsMigrationCounts {
        self.counts
    }

    /// The measured state of the migrated index.
    pub fn report(&self) -> FtsMigrationReport {
        FtsMigrationReport {
            table: self.table,
            documents: self.index.document_count(),
            terms: self.index.term_count(),
            postings: self.index.posting_count(),
            segment_bytes: self.index.serialize().len(),
        }
    }
}

/// One-shot migration: build the native index, its report and the row counts
/// from a legacy FTS table's content rows.
pub fn migrate_fts_rows(
    table: FtsTable,
    rows: &[FtsMigrationRow],
) -> (FtsIndex, FtsMigrationReport, FtsMigrationCounts) {
    let mut migrator = FtsMigrator::new(table);
    let counts = migrator.add_rows(rows);
    let report = migrator.report();
    (migrator.into_index(), report, counts)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::maintenance::{FtsChange, FtsMaintainer};

    fn rows<'a>(fields: &'a [&'a [&'a str]], ids: &[DocId]) -> Vec<FtsMigrationRow<'a>> {
        ids.iter()
            .zip(fields.iter())
            .map(|(rowid, fields)| FtsMigrationRow { rowid: *rowid, fields: *fields })
            .collect()
    }

    #[test]
    fn migrated_notes_and_appointments_match_the_trigger_maintained_index() {
        // The same content the six legacy triggers would have indexed.
        let notes: Vec<FtsMigrationRow> = rows(
            &[
                &["the kitchen tile", "notes"],
                &["the garden bench", "notes"],
                &["beta budget review", "work"],
            ],
            &[1, 2, 3],
        );
        let (migrated, report, counts) = migrate_fts_rows(FtsTable::Notes, &notes);
        assert_eq!(counts, FtsMigrationCounts { indexed: 3, refused: 0 });
        assert_eq!(report.table, FtsTable::Notes);
        assert_eq!(report.documents, 3);
        assert!(report.terms > 0 && report.postings >= report.terms);
        assert!(report.segment_bytes > 0);

        // Build the reference through the single-row trigger path.
        let mut trigger = FtsIndex::new();
        let m = FtsMaintainer::new(FtsTable::Notes);
        for row in &notes {
            assert!(m.apply(
                &mut trigger,
                &FtsChange::Insert { rowid: row.rowid, new: row.fields }
            ));
        }
        assert_eq!(migrated.document_count(), trigger.document_count());
        assert_eq!(migrated.posting_count(), trigger.posting_count());
        for query in ["kitchen", "garden bench", "budget", "tile OR bench"] {
            let a: Vec<(DocId, u64)> = migrated
                .search(query, 10)
                .unwrap()
                .iter()
                .map(|h| (h.doc_id, h.score.to_bits()))
                .collect();
            let b: Vec<(DocId, u64)> = trigger
                .search(query, 10)
                .unwrap()
                .iter()
                .map(|h| (h.doc_id, h.score.to_bits()))
                .collect();
            assert_eq!(a, b, "query {query} differs between migration and triggers");
        }

        // Appointments carries the (app, file, notes) triple.
        let appts: Vec<FtsMigrationRow> = rows(
            &[
                &["appointments", "scan.pdf", "follow up with the dentist"],
                &["appointments", "recipe.txt", "book the car service"],
            ],
            &[9, 10],
        );
        let (index, report, counts) = migrate_fts_rows(FtsTable::Appointments, &appts);
        assert_eq!(counts, FtsMigrationCounts { indexed: 2, refused: 0 });
        assert_eq!(report.table, FtsTable::Appointments);
        assert_eq!(report.documents, 2);
        assert_eq!(index.search("dentist", 5).unwrap()[0].doc_id, 9);
        assert_eq!(index.search("service", 5).unwrap()[0].doc_id, 10);
        assert!(index.search("dentist service", 5).unwrap().is_empty());
    }

    #[test]
    fn migrated_jawncode_rows_use_the_six_field_shape() {
        let jawncode: Vec<FtsMigrationRow> = rows(
            &[
                &[
                    "mailbox_count_threads",
                    "count threads in a folder",
                    "count threads in a folder",
                    "mailbox",
                    "comms",
                    "voice guide associate script",
                ],
                &[
                    "notes_search",
                    "search notes by text",
                    "search notes by text",
                    "notes",
                    "records",
                    "voice script",
                ],
            ],
            &[1, 2],
        );
        let (index, report, counts) = migrate_fts_rows(FtsTable::JawncodeIndex, &jawncode);
        assert_eq!(counts, FtsMigrationCounts { indexed: 2, refused: 0 });
        assert_eq!(report.table, FtsTable::JawncodeIndex);
        assert_eq!(report.documents, 2);
        assert_eq!(index.search("threads", 5).unwrap()[0].doc_id, 1);
        assert_eq!(index.search("notes", 5).unwrap()[0].doc_id, 2);
    }

    #[test]
    fn wrong_width_rows_are_refused_and_reruns_replace_by_rowid() {
        let mut migrator = FtsMigrator::new(FtsTable::Notes);
        assert_eq!(migrator.table(), FtsTable::Notes);
        // A notes row is (text, app); a one-field or three-field row is
        // refused, never truncated.
        assert_eq!(
            migrator.add_row(&FtsMigrationRow { rowid: 1, fields: &["only text"] }),
            FtsRowOutcome::Refused
        );
        assert_eq!(
            migrator.add_row(&FtsMigrationRow { rowid: 2, fields: &["a", "b", "c"] }),
            FtsRowOutcome::Refused
        );
        assert_eq!(migrator.index().document_count(), 0);
        assert_eq!(migrator.counts(), FtsMigrationCounts { indexed: 0, refused: 2 });

        // Re-offering a rowid replaces its fields, as the trigger's
        // insert-or-replace does; the old postings retire.
        assert_eq!(
            migrator.add_row(&FtsMigrationRow { rowid: 1, fields: &["old words", "notes"] }),
            FtsRowOutcome::Indexed
        );
        assert_eq!(
            migrator.add_row(&FtsMigrationRow { rowid: 1, fields: &["new words", "notes"] }),
            FtsRowOutcome::Indexed
        );
        assert_eq!(migrator.index().document_count(), 1);
        assert!(migrator.index().search("old", 5).unwrap().is_empty());
        assert_eq!(migrator.index().search("new", 5).unwrap()[0].doc_id, 1);

        // An empty row is still a document (the trigger indexed it) but adds
        // no postings.
        assert_eq!(
            migrator.add_row(&FtsMigrationRow { rowid: 3, fields: &["", ""] }),
            FtsRowOutcome::Indexed
        );
        assert_eq!(migrator.index().document_count(), 2);
        assert!(migrator.index().search("words", 5).unwrap().len() == 1);
    }

    #[test]
    fn empty_migration_stays_empty() {
        let (index, report, counts) = migrate_fts_rows(FtsTable::Appointments, &[]);
        assert_eq!(counts, FtsMigrationCounts { indexed: 0, refused: 0 });
        assert_eq!(report.table, FtsTable::Appointments);
        assert_eq!(report.documents, 0);
        assert_eq!(report.terms, 0);
        assert_eq!(report.postings, 0);
        assert_eq!(index.document_count(), 0);
        assert_eq!(FtsTable::ALL.len(), 3);
    }
}
