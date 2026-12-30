//! Vector-index database migration for the machine-local derived stores
//! (slice 5, job 00000881).
//!
//! `run/code_index.db`, `run/memory_index.db` and `run/evaluation_index.db`
//! keep one f32 vector per chunk/report row in a SQLite BLOB written as
//! `pack('f*', @vec)` (little-endian f32, 4 bytes per dimension). The native
//! index stores each vector as an int8 [`QuantizedVector`] and persists the
//! compact `JQVI1` segment (`VectorIndex::serialize`); this module carries
//! the migration from the SQLite row shape to the native index and measures
//! the storage saving.
//!
//! Callers read the rows (`SELECT rowid, dim, vector FROM <table>`) and hand
//! each one to [`VectorMigrator::add_row`]. A row whose declared `dim` or
//! `vector` length disagrees with the other (or with an earlier row's
//! dimension) is refused, never truncated, so a half-rebuilt index cannot
//! smuggle a wrong-dimension vector into the segment. A lexical-only chunk
//! (`dim = 0`, empty blob) is skipped. The Perl query paths keep their own
//! readers this round; the crate API is the seam slice 11 (Guide/voice call
//! sites) and the change feed call.
//!
//! [`QuantizedVector`]: crate::QuantizedVector

use crate::{DocId, VectorIndex};

/// The storage ratio floor from decision 14: a codec/quantization must save
/// at least 12.5% (encoded bytes <= 0.875 of the f32 bytes).
pub const STORAGE_RATIO_FLOOR: f64 = 0.875;

/// A machine-local vector index database migrated in slice 5.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VectorTable {
    /// `run/code_index.db` — `chunk(id, ..., dim, vector)`.
    CodeIndex,
    /// `run/memory_index.db` — `chunk(id, ..., dim, vector)`.
    MemoryIndex,
    /// `run/evaluation_index.db` — `report(uuid, ..., dim, vector)`.
    EvaluationIndex,
}

impl VectorTable {
    /// The three vector tables migrated in slice 5.
    pub const ALL: [VectorTable; 3] = [
        VectorTable::CodeIndex,
        VectorTable::MemoryIndex,
        VectorTable::EvaluationIndex,
    ];

    /// The database path relative to the run directory (as the Perl owners
    /// name it).
    pub fn db_file(self) -> &'static str {
        match self {
            VectorTable::CodeIndex => "run/code_index.db",
            VectorTable::MemoryIndex => "run/memory_index.db",
            VectorTable::EvaluationIndex => "run/evaluation_index.db",
        }
    }

    /// The table holding the vector rows.
    pub fn table_name(self) -> &'static str {
        match self {
            VectorTable::CodeIndex | VectorTable::MemoryIndex => "chunk",
            VectorTable::EvaluationIndex => "report",
        }
    }

    /// The text primary key column (the rowid is the migration `doc_id`).
    pub fn id_column(self) -> &'static str {
        match self {
            VectorTable::CodeIndex | VectorTable::MemoryIndex => "id",
            VectorTable::EvaluationIndex => "uuid",
        }
    }

    /// The vector column holding the `pack('f*')` BLOB.
    pub fn vector_column(self) -> &'static str {
        "vector"
    }

    /// Resolve a database path basename (`code_index.db`, ...).
    pub fn from_db_file(path: &str) -> Option<Self> {
        let base = path.rsplit(['/', '\\']).next().unwrap_or(path);
        match base {
            "code_index.db" => Some(VectorTable::CodeIndex),
            "memory_index.db" => Some(VectorTable::MemoryIndex),
            "evaluation_index.db" => Some(VectorTable::EvaluationIndex),
            _ => None,
        }
    }
}

/// One SQLite vector row: the rowid used as the native doc id, the declared
/// `dim`, and the `vector` BLOB (`pack('f*')`, little-endian f32).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VectorRow<'a> {
    /// The native index doc id (the SQLite rowid, or a caller-assigned id).
    pub doc_id: DocId,
    /// The declared dimension (`dim` column).
    pub dim: usize,
    /// The raw `vector` BLOB.
    pub vector: &'a [u8],
}

/// Decode a `pack('f*')` BLOB: exactly `dim` little-endian f32 values.
/// `None` when the byte length is not `dim * 4`.
pub fn decode_f32_vector(bytes: &[u8], dim: usize) -> Option<Vec<f32>> {
    if bytes.len() != dim.checked_mul(4)? {
        return None;
    }
    Some(
        bytes
            .chunks_exact(4)
            .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect(),
    )
}

/// Encode a dense vector as the `pack('f*')` BLOB (little-endian f32).
pub fn encode_f32_vector(vector: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(vector.len() * 4);
    for value in vector {
        out.extend_from_slice(&value.to_le_bytes());
    }
    out
}

/// What offering one row to the migrator did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RowOutcome {
    /// The row's vector is in the native index.
    Indexed,
    /// The row declares no vector (`dim = 0`, empty blob; a lexical-only
    /// chunk) and was skipped.
    Skipped,
    /// The row was refused: the declared `dim` and the blob length disagree,
    /// `dim` is 0 with bytes, or the dimension differs from the earlier rows.
    Refused,
}

/// Row counts from a migration batch.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct MigrationCounts {
    /// Rows whose vector entered the index.
    pub indexed: usize,
    /// Lexical-only rows skipped (`dim = 0`).
    pub skipped: usize,
    /// Malformed or mismatched rows refused.
    pub refused: usize,
}

/// How one migrated segment compares with SQLite's f32 vectors.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VectorMigrationReport {
    /// Vectors in the index.
    pub vectors: usize,
    /// The shared vector dimension (0 when empty).
    pub dimension: usize,
    /// Bytes the f32 vectors occupy in SQLite (`dim * 4` per vector).
    pub f32_bytes: usize,
    /// Bytes of the compact int8 `JQVI1` segment.
    pub encoded_bytes: usize,
}

impl VectorMigrationReport {
    /// `encoded_bytes / f32_bytes` (0.0 for an empty index).
    pub fn ratio(&self) -> f64 {
        if self.f32_bytes == 0 {
            0.0
        } else {
            self.encoded_bytes as f64 / self.f32_bytes as f64
        }
    }

    /// Percentage of f32 bytes saved.
    pub fn saved_percent(&self) -> f64 {
        (1.0 - self.ratio()) * 100.0
    }

    /// Whether a non-empty segment meets the decision-14 storage floor
    /// (ratio <= 0.875, i.e. saved >= 12.5%).
    pub fn meets_threshold(&self) -> bool {
        self.vectors > 0 && self.ratio() <= STORAGE_RATIO_FLOOR
    }
}

/// Turns SQLite f32 vector rows into a native quantized [`VectorIndex`] and
/// measures the compact segment.
#[derive(Debug, Default)]
pub struct VectorMigrator {
    index: VectorIndex,
    dimension: Option<usize>,
    counts: MigrationCounts,
}

impl VectorMigrator {
    /// An empty migrator.
    pub fn new() -> Self {
        VectorMigrator::default()
    }

    /// Offer one SQLite row to the index.
    pub fn add_row(&mut self, row: &VectorRow) -> RowOutcome {
        if row.dim == 0 {
            if row.vector.is_empty() {
                self.counts.skipped += 1;
                return RowOutcome::Skipped;
            }
            self.counts.refused += 1;
            return RowOutcome::Refused;
        }
        if let Some(dim) = self.dimension {
            if dim != row.dim {
                self.counts.refused += 1;
                return RowOutcome::Refused;
            }
        }
        let values = match decode_f32_vector(row.vector, row.dim) {
            Some(values) => values,
            None => {
                self.counts.refused += 1;
                return RowOutcome::Refused;
            }
        };
        if self.dimension.is_none() {
            self.dimension = Some(row.dim);
        }
        self.index.add(row.doc_id, &values);
        self.counts.indexed += 1;
        RowOutcome::Indexed
    }

    /// Offer a batch of rows in order, returning the counts for this batch.
    pub fn add_rows(&mut self, rows: &[VectorRow]) -> MigrationCounts {
        let before = self.counts;
        for row in rows {
            self.add_row(row);
        }
        MigrationCounts {
            indexed: self.counts.indexed - before.indexed,
            skipped: self.counts.skipped - before.skipped,
            refused: self.counts.refused - before.refused,
        }
    }

    /// The shared dimension seen so far, if any vector was indexed.
    pub fn dimension(&self) -> Option<usize> {
        self.dimension
    }

    /// The native index built so far.
    pub fn index(&self) -> &VectorIndex {
        &self.index
    }

    /// Consume the migrator and return the native index.
    pub fn into_index(self) -> VectorIndex {
        self.index
    }

    /// The cumulative row counts.
    pub fn counts(&self) -> MigrationCounts {
        self.counts
    }

    /// The compact int8 `JQVI1` segment for the migrated index.
    pub fn encode(&self) -> Vec<u8> {
        self.index.serialize()
    }

    /// The measured size of the migrated index against SQLite's f32 bytes.
    pub fn report(&self) -> VectorMigrationReport {
        let segment = self.index.serialize();
        VectorMigrationReport {
            vectors: self.index.len(),
            dimension: self.dimension.unwrap_or(0),
            f32_bytes: self.index.f32_size(),
            encoded_bytes: segment.len(),
        }
    }
}

/// One-shot migration: build the quantized index, its compact segment, the
/// storage report and the row counts from SQLite vector rows.
pub fn migrate_vector_rows(
    rows: &[VectorRow],
) -> (VectorIndex, Vec<u8>, VectorMigrationReport, MigrationCounts) {
    let mut migrator = VectorMigrator::new();
    let counts = migrator.add_rows(rows);
    let segment = migrator.encode();
    let report = migrator.report();
    (migrator.into_index(), segment, report, counts)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::VectorIndex;

    fn blob(values: &[f32]) -> Vec<u8> {
        encode_f32_vector(values)
    }

    #[test]
    fn vector_tables_name_the_three_index_dbs() {
        assert_eq!(
            VectorTable::from_db_file("/home/x/run/code_index.db"),
            Some(VectorTable::CodeIndex)
        );
        assert_eq!(
            VectorTable::from_db_file("run/memory_index.db"),
            Some(VectorTable::MemoryIndex)
        );
        assert_eq!(
            VectorTable::from_db_file("evaluation_index.db"),
            Some(VectorTable::EvaluationIndex)
        );
        assert_eq!(VectorTable::from_db_file("jawnos.db"), None);
        assert_eq!(VectorTable::CodeIndex.table_name(), "chunk");
        assert_eq!(VectorTable::MemoryIndex.table_name(), "chunk");
        assert_eq!(VectorTable::EvaluationIndex.table_name(), "report");
        assert_eq!(VectorTable::CodeIndex.id_column(), "id");
        assert_eq!(VectorTable::MemoryIndex.id_column(), "id");
        assert_eq!(VectorTable::EvaluationIndex.id_column(), "uuid");
        assert_eq!(VectorTable::ALL.len(), 3);
    }

    #[test]
    fn f32_blob_round_trips_little_endian() {
        let values = [1.0f32, -0.5, 0.25, 2.0];
        let bytes = blob(&values);
        assert_eq!(bytes.len(), 16);
        // 1.0f32 little-endian is 00 00 80 3F, the Perl pack('f*') spelling on
        // the little-endian hosts the index DBs live on.
        assert_eq!(&bytes[0..4], &[0x00, 0x00, 0x80, 0x3F]);
        assert_eq!(
            decode_f32_vector(&bytes, 4),
            Some(vec![1.0f32, -0.5, 0.25, 2.0])
        );
        assert_eq!(decode_f32_vector(&bytes, 3), None, "short dim is refused");
        assert_eq!(decode_f32_vector(&bytes[..12], 4), None, "short blob is refused");
        assert_eq!(decode_f32_vector(&bytes, 0), None, "a non-empty blob is not zero-dim");
        assert_eq!(decode_f32_vector(&[], 0), Some(Vec::new()));
    }

    #[test]
    fn malformed_and_mixed_dimension_rows_are_refused() {
        let rows_ok = [
            VectorRow { doc_id: 1, dim: 4, vector: &blob(&[1.0, 0.0, 0.0, 0.0]) },
            VectorRow { doc_id: 2, dim: 4, vector: &blob(&[0.0, 1.0, 0.0, 0.0]) },
        ];
        let mismatched = blob(&[0.0; 4]);
        let wrong_len = [1u8, 2, 3, 4, 5];
        let zero_with_bytes = [1u8];
        let rows_bad = [
            // declared dim 4, blob is 3 f32 (12 bytes)
            VectorRow { doc_id: 3, dim: 4, vector: &mismatched[..12] },
            // declared dim 4, blob is 5 bytes
            VectorRow { doc_id: 4, dim: 4, vector: &wrong_len },
            // declared dim 0 but bytes present
            VectorRow { doc_id: 5, dim: 0, vector: &zero_with_bytes },
            // declared dim 2 after the index chose dim 4
            VectorRow { doc_id: 6, dim: 2, vector: &blob(&[0.0, 0.0]) },
            // lexical-only chunk: skipped, not refused
            VectorRow { doc_id: 7, dim: 0, vector: &[] },
        ];
        let mut migrator = VectorMigrator::new();
        assert_eq!(migrator.add_row(&rows_ok[0]), RowOutcome::Indexed);
        assert_eq!(migrator.add_row(&rows_ok[1]), RowOutcome::Indexed);
        for bad in &rows_bad[..4] {
            assert_eq!(migrator.add_row(bad), RowOutcome::Refused);
        }
        assert_eq!(migrator.add_row(&rows_bad[4]), RowOutcome::Skipped);
        assert_eq!(
            migrator.counts(),
            MigrationCounts { indexed: 2, skipped: 1, refused: 4 }
        );
        assert_eq!(migrator.index().len(), 2);
        assert_eq!(migrator.dimension(), Some(4));
    }

    #[test]
    fn migrate_rows_yields_a_compact_segment_under_a_third_of_f32() {
        // Mirror the chunk table: 20 x 128-d vectors, each one seeded toward
        // its own row so the nearest search hit is unambiguous.
        let dim = 128usize;
        let mut storage = Vec::new();
        for doc in 1..=20u64 {
            let mut values = vec![0.0f32; dim];
            values[(doc as usize * 5) % dim] = 1.0;
            values[(doc as usize * 7 + 1) % dim] = 0.5;
            storage.push((doc, blob(&values)));
        }
        let rows: Vec<VectorRow> = storage
            .iter()
            .map(|(doc, bytes)| VectorRow { doc_id: *doc, dim, vector: bytes })
            .collect();
        let (mut index, segment, report, counts) = migrate_vector_rows(&rows);
        assert_eq!(counts, MigrationCounts { indexed: 20, skipped: 0, refused: 0 });
        assert_eq!(report.vectors, 20);
        assert_eq!(report.dimension, dim);
        assert_eq!(report.f32_bytes, 20 * dim * 4);
        assert_eq!(report.encoded_bytes, segment.len());
        assert!(
            report.ratio() < 1.0 / 3.0,
            "encoded ratio {} should be under a third of f32",
            report.ratio()
        );
        assert!(report.saved_percent() > 66.0);
        assert!(report.meets_threshold(), "quantization clears the 12.5% floor");

        // The persisted JQVI1 segment reloads to the same index and keeps the
        // top hit, since the rerank vectors are rebuilt from the codes.
        let reloaded = VectorIndex::deserialize(&segment).expect("segment reloads");
        assert_eq!(reloaded.len(), 20);
        let query: Vec<f32> = decode_f32_vector(&storage[6].1, dim).unwrap();
        let hits = reloaded.search(&query, 3);
        assert_eq!(hits[0].doc_id, storage[6].0);
        assert!(hits[0].score > 0.99);
        let live_hits = index.search(&query, 3);
        assert_eq!(live_hits[0].doc_id, hits[0].doc_id);
        // The reloaded segment reranks with vectors rebuilt from the int8 codes,
        // so the score is near the f32-exact one rather than identical.
        assert!((live_hits[0].score - hits[0].score).abs() < 0.02);
        // The migrator still owns a usable index after reporting.
        index.add(999, &vec![0.0f32; dim]);
        assert_eq!(index.len(), 21);
    }

    #[test]
    fn empty_and_lexical_only_migrations_stay_empty_and_do_not_claim_a_saving() {
        let rows = [
            VectorRow { doc_id: 1, dim: 0, vector: &[] },
            VectorRow { doc_id: 2, dim: 0, vector: &[] },
        ];
        let (index, segment, report, counts) = migrate_vector_rows(&rows);
        assert!(index.is_empty());
        assert_eq!(counts, MigrationCounts { indexed: 0, skipped: 2, refused: 0 });
        assert_eq!(report.vectors, 0);
        assert_eq!(report.f32_bytes, 0);
        assert_eq!(report.ratio(), 0.0);
        assert!(!report.meets_threshold(), "an empty segment is not a saving");
        assert_eq!(segment.len(), 12, "header only");
    }
}
