//! Native jawncode at the service boundary (slice 13, job 00000786; docs/jawnql.md
//! decision 24). Wraps the in-crate `jawnql_jawncode::CapabilityRegistry` so the
//! service can serve the compiled capability index: FTS/vector index documents
//! derived from `CapabilityIndexRow::to_fts_fields()`/`search_text()` (ready for
//! the storage and change-feed wiring) and the Guide/voice one-call
//! best-capability-plus-plan lookup.

use jawnql_jawncode::{
    CapabilityIndexRow, CapabilityRegistry, FtsFields, JawncodeError, RegistryHit,
};

/// One capability's FTS/vector index document at the service boundary: the
/// stable key (capability name), the FTS mirror fields and the folded
/// searchable text a vector embedding derives from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeIndexDocument {
    /// Primary key in `jawncode_index` (the capability name).
    pub name: String,
    /// FTS mirror fields (`to_fts_fields`).
    pub fts: FtsFields,
    /// Searchable text (`search_text`), the FTS/vector input.
    pub search_text: String,
    /// The compiled canonical IR (`ir` column).
    pub ir: String,
    /// Source hash (`source_hash` column) for change detection.
    pub source_hash: String,
}

impl JawncodeIndexDocument {
    /// Derive the index document for one registry row.
    pub fn from_row(row: &CapabilityIndexRow) -> Self {
        JawncodeIndexDocument {
            name: row.name.clone(),
            fts: row.to_fts_fields(),
            search_text: row.search_text(),
            ir: row.ir.clone(),
            source_hash: row.source_hash.clone(),
        }
    }
}

/// The service-boundary capability index over a compiled `CapabilityRegistry`.
#[derive(Debug, Default, Clone)]
pub struct JawncodeIndex {
    registry: CapabilityRegistry,
}

impl JawncodeIndex {
    /// An empty index (the change feed upserts rows by name).
    pub fn new() -> Self {
        JawncodeIndex {
            registry: CapabilityRegistry::new(),
        }
    }

    /// Build from registry sources (the emitted registry text).
    pub fn from_sources(sources: &[&str]) -> Result<Self, JawncodeError> {
        Ok(JawncodeIndex {
            registry: CapabilityRegistry::from_sources(sources)?,
        })
    }

    /// Compile and upsert one source; returns how many capabilities were stored.
    pub fn add_source(&mut self, source_text: &str) -> Result<usize, JawncodeError> {
        self.registry.add_source(source_text)
    }

    /// Apply a JSONL batch of native capability rows (the change feed / emit
    /// importer): each row is parsed and upserted by name.
    pub fn apply_jsonl(&mut self, text: &str) -> Result<usize, JawncodeError> {
        self.registry.apply_jsonl(text)
    }

    /// Upsert one native row by name (the change feed replace).
    pub fn apply_row(&mut self, row: CapabilityIndexRow) -> Result<(), JawncodeError> {
        self.registry.apply_row(row)
    }

    /// The wrapped registry.
    pub fn registry(&self) -> &CapabilityRegistry {
        &self.registry
    }

    /// The wrapped registry (mutable; change-feed upserts and removals).
    pub fn registry_mut(&mut self) -> &mut CapabilityRegistry {
        &mut self.registry
    }

    /// How many capabilities are indexed.
    pub fn len(&self) -> usize {
        self.registry.len()
    }

    /// Whether the index is empty.
    pub fn is_empty(&self) -> bool {
        self.registry.is_empty()
    }

    /// Every capability's FTS/vector index document, in name order.
    pub fn documents(&self) -> Vec<JawncodeIndexDocument> {
        self.registry
            .rows()
            .into_iter()
            .map(JawncodeIndexDocument::from_row)
            .collect()
    }

    /// The one document for `name`, when indexed.
    pub fn document(&self, name: &str) -> Option<JawncodeIndexDocument> {
        self.registry.get(name).map(JawncodeIndexDocument::from_row)
    }

    /// The Guide/voice one-call lookup: the best capability for `query` on
    /// `surface`, with its compiled plan, when anything scores above zero.
    pub fn lookup_best(&self, query: &str, surface: Option<&str>) -> Option<RegistryHit> {
        self.registry.lookup_best(query, surface)
    }

    /// Ranked search (surface/app filters, limit clamped 1..=50).
    pub fn search(
        &self,
        query: &str,
        surface: Option<&str>,
        app: Option<&str>,
        limit: usize,
    ) -> Vec<RegistryHit> {
        self.registry.search(query, surface, app, limit)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SOURCE: &str = r#"
(define-capability (mailbox_count_threads)
  (words "count threads in a folder")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (route "/manager/mailbox/count")
  (method "get")
  (surfaces :voice :guide :associate :script)
  (applies :computer :server)
  (returns "the count, spoken")
  (answers "how many threads are in my inbox?")
  (cost :fast)
  (scope :local)
  (permission :member)
  (speech builtin)
  (slots
    (folder string "inbox, starred, drafts, sent, outbox, archive, trash or contacts" required "which folder")
  )
  (does (app "mailbox" "count_threads" (folder $folder)))
  (example "how many threads in my inbox?" (folder "inbox"))
)
"#;

    #[test]
    fn change_feed_jsonl_upserts_native_rows() {
        let seeded = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let line = seeded
            .registry()
            .get("mailbox_count_threads")
            .unwrap()
            .to_json_line();

        let mut imported = JawncodeIndex::new();
        assert_eq!(imported.apply_jsonl(&line).unwrap(), 1);
        assert_eq!(imported.len(), 1);
        assert_eq!(
            imported.document("mailbox_count_threads").unwrap().name,
            "mailbox_count_threads"
        );
        assert!(imported
            .lookup_best("count threads in a folder", None)
            .is_some());

        // Applying the same row again replaces it in place.
        assert_eq!(imported.apply_jsonl(&line).unwrap(), 1);
        assert_eq!(imported.len(), 1);
    }

    #[test]
    fn documents_carry_fts_fields_and_search_text() {
        let index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        assert_eq!(index.len(), 1);
        assert!(!index.is_empty());

        let doc = index.document("mailbox_count_threads").unwrap();
        assert_eq!(doc.name, "mailbox_count_threads");
        assert_eq!(doc.fts.name, "mailbox_count_threads");
        assert!(doc.fts.words.contains("count threads"), "words: {}", doc.fts.words);
        assert!(doc.fts.surfaces.contains("voice"), "surfaces: {}", doc.fts.surfaces);
        assert!(doc.search_text.contains("mailbox_count_threads"));
        assert!(doc.search_text.contains("count threads"));
        assert!(!doc.ir.is_empty());
        assert_eq!(doc.source_hash.len(), 64);

        let docs = index.documents();
        assert_eq!(docs.len(), 1);
        assert_eq!(docs[0], doc);
    }

    #[test]
    fn lookup_best_returns_the_capability_and_plan() {
        let mut index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let hit = index
            .lookup_best("how many threads in my inbox", Some("voice"))
            .expect("a best capability");
        assert_eq!(hit.row.name, "mailbox_count_threads");
        assert!(hit.plan.to_canonical().contains("mailbox_count_threads"));
        assert!(index.lookup_best("zzzz", None).is_none());

        // The change feed removes a capability by name through the registry.
        assert!(index.registry_mut().remove("mailbox_count_threads"));
        assert!(index.is_empty());
        assert!(index.document("mailbox_count_threads").is_none());
        assert!(index.documents().is_empty());
    }
}
