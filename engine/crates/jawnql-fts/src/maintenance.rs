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
//! index removes by rowid and only needs the new values. A table whose FTS
//! index has no triggers (`jawncode_index_fts`, maintained explicitly by the
//! jawncode path) is deliberately not in [`FtsTable`].
//!
//! This is the callable maintenance path for the change feed / DAL seam when
//! the trigger-free switch lands; it performs the same operations the six
//! triggers did, without SQL triggers. `Notes.pm` mirrors it with the
//! `$NOTES_FTS_MAINTAINER` hook.

use crate::{DocId, FtsIndex};

/// A content table whose external-content FTS index the six legacy triggers
/// kept in step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FtsTable {
    /// `notes_fts(text, app)` over `notes`.
    Notes,
    /// `appointments_fts(app, file, notes)` over `appointments`.
    Appointments,
}

impl FtsTable {
    /// The content table name.
    pub fn name(self) -> &'static str {
        match self {
            FtsTable::Notes => "notes",
            FtsTable::Appointments => "appointments",
        }
    }

    /// The legacy external-content FTS table the triggers wrote to.
    pub fn fts_name(self) -> &'static str {
        match self {
            FtsTable::Notes => "notes_fts",
            FtsTable::Appointments => "appointments_fts",
        }
    }

    /// The indexed columns, in the order the triggers inserted them.
    pub fn fields(self) -> &'static [&'static str] {
        match self {
            FtsTable::Notes => &["text", "app"],
            FtsTable::Appointments => &["app", "file", "notes"],
        }
    }

    /// Resolve a content table name; a table without the six triggers (for
    /// example `jawncode_index`, maintained explicitly) is `None`.
    pub fn from_table(name: &str) -> Option<Self> {
        match name {
            "notes" => Some(FtsTable::Notes),
            "appointments" => Some(FtsTable::Appointments),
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
        // jawncode_index_fts has no triggers (maintained explicitly).
        assert_eq!(FtsTable::from_table("jawncode_index"), None);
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
}
