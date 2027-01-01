//! Native jawncode FTS/vector index (slice 13, job 00000786; docs/jawnql.md
//! decision 24). Turns compiled capability rows (`jawnql_jawncode::
//! CapabilityIndexRow`) into retrieval documents over `RetrievalIndex`: the FTS
//! mirror fields from `to_fts_fields()` plus the folded `search_text()`, keyed
//! by capability name so a change-feed upsert replaces a row by name.

use std::collections::BTreeMap;

use jawnql_jawncode::{CapabilityIndexRow, FtsFields, JawncodeError};

use crate::{
    DocId, DocMeta, FtsError, RetrievalHit, RetrievalIndex, RetrievalQuery, Visibility,
};

/// The Rust-side FTS/vector index for the native jawncode capability registry
/// (`jawncode_index_fts`). Each row is indexed under its capability name; the
/// retrieval `uuid` is that name and `doc_type` is `"jawncode"`, so a hit
/// follows back to the capability, and `app` carries the owning app for
/// `RetrievalQuery::app` filters.
#[derive(Debug, Default)]
pub struct JawncodeFtsIndex {
    retrieval: RetrievalIndex,
    ids: BTreeMap<String, DocId>,
    next_id: DocId,
}

impl JawncodeFtsIndex {
    /// An empty index.
    pub fn new() -> Self {
        JawncodeFtsIndex::default()
    }

    /// Indexed capabilities.
    pub fn len(&self) -> usize {
        self.ids.len()
    }

    /// Whether the index is empty.
    pub fn is_empty(&self) -> bool {
        self.ids.is_empty()
    }

    /// The wrapped hybrid retrieval index.
    pub fn retrieval(&self) -> &RetrievalIndex {
        &self.retrieval
    }

    /// Upsert one capability row's FTS fields (and optional dense vector) under
    /// its name; a repeated name replaces the indexed document in place.
    pub fn upsert(&mut self, row: &CapabilityIndexRow, vector: Option<&[f32]>) -> DocId {
        let fts = row.to_fts_fields();
        let search = row.search_text();
        self.upsert_fields(&row.name, &fts, &search, vector)
    }

    /// Upsert one capability's FTS mirror fields and folded search text under
    /// its name (the service-boundary `JawncodeIndexDocument` shape), replacing
    /// an existing document in place; optional dense vector.
    pub fn upsert_fields(
        &mut self,
        name: &str,
        fts: &FtsFields,
        search_text: &str,
        vector: Option<&[f32]>,
    ) -> DocId {
        let doc_id = match self.ids.get(name) {
            Some(id) => *id,
            None => {
                let id = self.next_id;
                self.next_id += 1;
                self.ids.insert(name.to_string(), id);
                id
            }
        };
        let meta = DocMeta {
            uuid: name.to_string(),
            app: fts.app.clone(),
            doc_type: "jawncode".to_string(),
            index: "jawncode".to_string(),
            action_kind: String::new(),
            time_ms: 0,
            visibility: Visibility::House,
        };
        let fields: [&str; 7] = [
            fts.name.as_str(),
            fts.words.as_str(),
            fts.desc.as_str(),
            fts.app.as_str(),
            fts.grp.as_str(),
            fts.surfaces.as_str(),
            search_text,
        ];
        self.retrieval.add(doc_id, meta, &fields, vector);
        doc_id
    }

    /// Import a JSONL batch of native index rows (the emitter/change-feed
    /// spelling from `CapabilityIndexRow::to_json_line`), upserting each by
    /// capability name; blank lines are ignored.
    pub fn apply_jsonl(&mut self, text: &str) -> Result<usize, JawncodeError> {
        let mut applied = 0usize;
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let row = CapabilityIndexRow::from_json_line(line)?;
            self.upsert(&row, None);
            applied += 1;
        }
        Ok(applied)
    }

    /// Compile registry sources (the checked-in `perl/gb/*.jawncode` files
    /// that `scripts/jawncode_emit_registry.pl` compiles) and persist every
    /// capability row in the native index by name.
    pub fn apply_registry_sources(&mut self, sources: &[&str]) -> Result<usize, JawncodeError> {
        let rows = jawnql_jawncode::registry_index_rows(sources)?;
        let count = rows.len();
        for row in &rows {
            self.upsert(row, None);
        }
        Ok(count)
    }

    /// Remove a capability by name from every modality; true when present.
    pub fn remove(&mut self, name: &str) -> bool {
        match self.ids.remove(name) {
            Some(id) => self.retrieval.remove(id),
            None => false,
        }
    }

    /// Run a hybrid retrieval query over the indexed capabilities.
    pub fn search(&self, query: &RetrievalQuery) -> Result<Vec<RetrievalHit>, FtsError> {
        self.retrieval.search(query)
    }

    /// The one-call lookup: the best indexed capability for `query_text` (with
    /// optional `app` filter and dense `vector`), highest blended score first.
    pub fn lookup_best(
        &self,
        query_text: &str,
        app: Option<&str>,
        vector: Option<&[f32]>,
        limit: usize,
    ) -> Result<Option<RetrievalHit>, FtsError> {
        let folded = folded_or_query(query_text);
        let mut query = RetrievalQuery::new(&folded);
        query.app = app.map(str::to_string);
        query.vector = vector.map(|values| values.to_vec());
        query.limit = limit.max(1);
        Ok(self.search(&query)?.into_iter().next())
    }
}

/// Fold a natural-language query into an OR-joined FTS query so any term
/// overlap scores (the Guide/voice lookup shape) instead of the FTS5 default
/// AND across every word. Terms are quoted so reserved words stay terms.
pub fn folded_or_query(text: &str) -> String {
    let terms: Vec<String> = text
        .split(|c: char| !c.is_alphanumeric() && c != '_')
        .map(|term| term.to_ascii_lowercase())
        .filter(|term| !term.is_empty())
        .collect();
    if terms.is_empty() {
        text.trim().to_string()
    } else {
        terms
            .iter()
            .map(|term| format!("\"{term}\""))
            .collect::<Vec<_>>()
            .join(" OR ")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row() -> CapabilityIndexRow {
        CapabilityIndexRow {
            name: "mailbox_count_threads".to_string(),
            words: "count threads in a folder".to_string(),
            desc: "count threads in a folder".to_string(),
            app: "mailbox".to_string(),
            grp: "comms".to_string(),
            surfaces: vec![
                "voice".to_string(),
                "guide".to_string(),
                "associate".to_string(),
                "script".to_string(),
            ],
            source_hash: "a".repeat(64),
            ir: "(define-capability (mailbox_count_threads))".to_string(),
            examples: vec!["how many threads in my inbox?".to_string()],
        }
    }

    #[test]
    fn upsert_indexes_fts_fields_and_replaces_by_name() {
        let mut index = JawncodeFtsIndex::new();
        let item = row();
        let id = index.upsert(&item, None);
        assert_eq!(index.len(), 1);
        assert!(!index.is_empty());

        let hit = index
            .lookup_best("count threads in a folder", None, None, 5)
            .unwrap()
            .expect("a matching capability");
        assert_eq!(hit.uuid, "mailbox_count_threads");
        assert!(hit.bm25.unwrap_or(0.0) > 0.0);
        assert!(hit.excerpt.to_lowercase().contains("threads"), "excerpt: {}", hit.excerpt);

        // Upsert by name replaces the document in place (same doc id, one row).
        let id2 = index.upsert(&item, None);
        assert_eq!(id, id2);
        assert_eq!(index.len(), 1);

        // Structured app filter uses the row's owning app.
        let mut query = RetrievalQuery::new("count threads");
        query.app = Some("mailbox".to_string());
        assert_eq!(index.search(&query).unwrap().len(), 1);
        query.app = Some("notes".to_string());
        assert!(index.search(&query).unwrap().is_empty());

        // Remove by name drops the row from every modality.
        assert!(index.remove("mailbox_count_threads"));
        assert!(index.is_empty());
        assert!(!index.remove("mailbox_count_threads"));
    }

    #[test]
    fn jsonl_and_registry_sources_import_into_the_native_index() {
        let mut index = JawncodeFtsIndex::new();
        let item = row();
        assert_eq!(index.apply_jsonl(&item.to_json_line()).unwrap(), 1);
        assert_eq!(
            index
                .lookup_best("count threads", None, None, 5)
                .unwrap()
                .unwrap()
                .uuid,
            "mailbox_count_threads"
        );
        // A later emitter run replaces the row by name, never duplicates it.
        let line = item.to_json_line();
        assert_eq!(index.apply_jsonl(&format!("\n{line}\n{line}\n")).unwrap(), 2);
        assert_eq!(index.len(), 1);
        assert!(index.apply_jsonl("{not json").is_err());

        // The emitted registry sources compile and index natively.
        let source = r#"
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
  (does (app "mailbox" "count_threads" (folder $folder)))
  (slots (folder string "which folder" required "which folder"))
  (example "how many threads in my inbox?" (folder "inbox"))
)
"#;
        let mut registry_index = JawncodeFtsIndex::new();
        assert_eq!(registry_index.apply_registry_sources(&[source]).unwrap(), 1);
        assert_eq!(
            registry_index
                .lookup_best("count threads in a folder", None, None, 5)
                .unwrap()
                .unwrap()
                .uuid,
            "mailbox_count_threads"
        );

        // The service-boundary document shape indexes the same fields.
        let fts = item.to_fts_fields();
        let mut wired = JawncodeFtsIndex::new();
        wired.upsert_fields(&item.name, &fts, &item.search_text(), Some(&[1.0, 0.0]));
        let mut query = RetrievalQuery::new("");
        query.vector = Some(vec![1.0, 0.0]);
        assert_eq!(wired.search(&query).unwrap()[0].uuid, "mailbox_count_threads");
    }

    #[test]
    fn vector_field_ranks_a_row() {
        let mut index = JawncodeFtsIndex::new();
        index.upsert(&row(), Some(&[1.0, 0.0, 0.0, 0.0]));

        let mut query = RetrievalQuery::new("");
        query.vector = Some(vec![1.0, 0.0, 0.0, 0.0]);
        let hits = index.search(&query).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].uuid, "mailbox_count_threads");
        assert!(hits[0].vector.unwrap_or(0.0) > 0.9);
        assert_eq!(hits[0].bm25, None);
    }
}
