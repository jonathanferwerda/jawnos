//! Native Guide/voice retrieval at the service boundary (slice 11, job
//! 00001030; docs/jawnql.md decision 20).
//!
//! The Perl retrieval seam (`SemanticIndex.pm` / `MemoryIndex.pm` /
//! `CodeIndex.pm`) holds pointers, excerpts and scores over the separate
//! machine-local indexes. This module is the native service body that seam
//! bridges to: a `RetrievalStore` over `jawnql_fts::RetrievalIndex` (BM25 +
//! int8-quantized vector rerank) with the structured filters the seam applies
//! (uuid, app, kind/doc_type, action_kind, from/to epoch ms, include_private)
//! and the `index` selector (memory/code/semantic).
//!
//! Documents enter the store through the change-feed collection
//! [`RETRIEVAL_INDEX`] (`retrieval_index`) as one deterministic JSONL line per
//! document, keyed by `index:pointer`; a committed Put upserts by that key, a
//! committed Delete removes it. The durable handler rebuilds the store from
//! the [`RETRIEVAL_INDEX`] collection rows on open (one row per document, so
//! a transaction stays within one page however many documents exist); a
//! legacy [`RETRIEVAL_META`] manifest row is still read when the collection is
//! empty. A reopen answers the same lookup without a rebuild.
//!
//! Visibility is the `jawnql-fts` contract: private documents only when the
//! caller asks (`include_private`), sealed and tombstoned documents never.
//! The Perl seam still re-reads each returned pointer live before the Guide
//! sees it, so a stale index row cannot name a hidden or deleted record.

use std::collections::BTreeMap;

use jawnql_fts::{DocId, DocMeta, RetrievalIndex, RetrievalQuery, Visibility};

use crate::ServiceError;

/// The change-feed collection holding native retrieval documents.
pub const RETRIEVAL_INDEX: &str = "retrieval_index";
/// The durable manifest collection rebuilt into the store on open.
pub const RETRIEVAL_META: &str = "retrieval_index_meta";
/// Manifest row key holding every document's JSONL line.
pub const RETRIEVAL_MANIFEST_KEY: &str = "rows";

fn bad(message: impl Into<String>) -> ServiceError {
    ServiceError::BadFrame(message.into())
}

/// One indexed retrieval document: the pointer/excerpt/metadata shape the Perl
/// seam returns, plus the indexed searchable text and optional dense vector.
#[derive(Debug, Clone, PartialEq)]
pub struct RetrievalDoc {
    /// Index name (`memory`, `code`, `semantic`).
    pub index: String,
    /// Stable pointer inside the index (`note:<uuid>`, `path:start-end`, ...).
    pub pointer: String,
    /// House uuid the pointer follows back to.
    pub uuid: String,
    /// Owning app (for the app filter and privacy gate).
    pub app: String,
    /// Record kind / doc_type (`note`, `appointment`, `source`, `doc`, ...).
    pub kind: String,
    /// Read/write action kind for the semantic index (`read`/`write`/`''`).
    pub action_kind: String,
    /// Record time in unix milliseconds (filters compare against this).
    pub ts: i64,
    /// Display title.
    pub title: String,
    /// Indexed searchable text (the BM25/vector document body).
    pub text: String,
    /// Visibility class: `house` (default), `private`, `sealed`, `tombstoned`.
    pub visibility: String,
    /// Optional dense vector (empty -> text-only document).
    pub vector: Option<Vec<f32>>,
}

impl RetrievalDoc {
    /// The storage key shared by the change feed, Delete and the manifest:
    /// `index:pointer`.
    pub fn key(&self) -> String {
        format!("{}:{}", self.index, self.pointer)
    }

    /// The `jawnql-fts` visibility class for the row.
    pub fn visibility_class(&self) -> Visibility {
        match self.visibility.trim().to_ascii_lowercase().as_str() {
            "private" => Visibility::Private,
            "sealed" => Visibility::Sealed,
            "tombstoned" | "tombstone" => Visibility::Tombstoned,
            _ => Visibility::House,
        }
    }

    fn meta(&self) -> DocMeta {
        DocMeta {
            uuid: self.uuid.clone(),
            app: self.app.clone(),
            doc_type: self.kind.clone(),
            index: self.index.clone(),
            action_kind: self.action_kind.clone(),
            time_ms: self.ts,
            visibility: self.visibility_class(),
        }
    }

    fn fields(&self) -> Vec<String> {
        let mut fields = Vec::new();
        if !self.title.is_empty() {
            fields.push(self.title.clone());
        }
        if !self.text.is_empty() {
            fields.push(self.text.clone());
        }
        if fields.is_empty() {
            fields.push(String::new());
        }
        fields
    }

    /// One deterministic JSONL line, keys sorted (`action_kind`, `app`,
    /// `index`, `kind`, `pointer`, `text`, `title`, `ts`, `uuid`, `vector`,
    /// `visibility`), no spaces.
    pub fn to_json_line(&self) -> String {
        let mut out = String::from("{");
        let mut first = true;
        let mut field = |key: &str, out: &mut String| {
            if !first {
                out.push(',');
            }
            first = false;
            json_string_into(key, out);
            out.push(':');
        };
        field("action_kind", &mut out);
        json_string_into(&self.action_kind, &mut out);
        field("app", &mut out);
        json_string_into(&self.app, &mut out);
        field("index", &mut out);
        json_string_into(&self.index, &mut out);
        field("kind", &mut out);
        json_string_into(&self.kind, &mut out);
        field("pointer", &mut out);
        json_string_into(&self.pointer, &mut out);
        field("text", &mut out);
        json_string_into(&self.text, &mut out);
        field("title", &mut out);
        json_string_into(&self.title, &mut out);
        field("ts", &mut out);
        out.push_str(&self.ts.to_string());
        field("uuid", &mut out);
        json_string_into(&self.uuid, &mut out);
        if let Some(vector) = &self.vector {
            field("vector", &mut out);
            out.push('[');
            for (i, value) in vector.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&format!("{value}"));
            }
            out.push(']');
        }
        field("visibility", &mut out);
        json_string_into(&self.visibility, &mut out);
        out.push('}');
        out
    }

    /// Parse one native retrieval row from its JSONL line (the inverse of
    /// [`RetrievalDoc::to_json_line`]).
    pub fn from_json_line(line: &str) -> Result<Self, ServiceError> {
        let mut parser = Parser::new(line);
        parser.skip_ws();
        if parser.peek() != Some('{') {
            return Err(bad("retrieval row must be a json object"));
        }
        parser.at += 1;
        let mut strings: BTreeMap<String, String> = BTreeMap::new();
        let mut vector: Option<Vec<f32>> = None;
        loop {
            parser.skip_ws();
            match parser.peek() {
                Some('}') => {
                    parser.at += 1;
                    break;
                }
                Some(',') => parser.at += 1,
                Some('"') => {
                    let key = parser.string()?;
                    parser.skip_ws();
                    if parser.peek() != Some(':') {
                        return Err(bad(format!("expected ':' after retrieval key '{key}'")));
                    }
                    parser.at += 1;
                    parser.skip_ws();
                    match parser.peek() {
                        Some('"') => {
                            let value = parser.string()?;
                            strings.insert(key, value);
                        }
                        Some('[') => {
                            let values = parser.number_array()?;
                            vector = Some(values);
                        }
                        _ => {
                            let raw = parser.token()?;
                            strings.insert(key, raw);
                        }
                    }
                }
                _ => return Err(bad("malformed retrieval json row")),
            }
        }
        parser.skip_ws();
        if parser.at != parser.chars.len() {
            return Err(bad("trailing content after retrieval json row"));
        }
        let take = |key: &str| strings.get(key).cloned().unwrap_or_default();
        let doc = RetrievalDoc {
            index: take("index"),
            pointer: take("pointer"),
            uuid: take("uuid"),
            app: take("app"),
            kind: take("kind"),
            action_kind: take("action_kind"),
            ts: take("ts").trim().parse::<i64>().unwrap_or(0),
            title: take("title"),
            text: take("text"),
            visibility: take("visibility"),
            vector,
        };
        if doc.index.is_empty() || doc.pointer.is_empty() {
            return Err(bad("retrieval row needs a non-empty index and pointer"));
        }
        Ok(doc)
    }
}

fn json_string_into(value: &str, out: &mut String) {
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

struct Parser {
    chars: Vec<char>,
    at: usize,
}

impl Parser {
    fn new(text: &str) -> Self {
        Parser {
            chars: text.trim().chars().collect(),
            at: 0,
        }
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.at).copied()
    }

    fn skip_ws(&mut self) {
        while matches!(self.peek(), Some(c) if c.is_whitespace()) {
            self.at += 1;
        }
    }

    fn string(&mut self) -> Result<String, ServiceError> {
        if self.peek() != Some('"') {
            return Err(bad("expected a json string"));
        }
        self.at += 1;
        let mut out = String::new();
        while let Some(ch) = self.peek() {
            self.at += 1;
            match ch {
                '"' => return Ok(out),
                '\\' => {
                    let esc = self
                        .peek()
                        .ok_or_else(|| bad("truncated json escape"))?;
                    self.at += 1;
                    match esc {
                        '"' => out.push('"'),
                        '\\' => out.push('\\'),
                        '/' => out.push('/'),
                        'n' => out.push('\n'),
                        'r' => out.push('\r'),
                        't' => out.push('\t'),
                        'b' => out.push('\u{0008}'),
                        'f' => out.push('\u{000c}'),
                        'u' => {
                            let mut code = 0u32;
                            for _ in 0..4 {
                                let hex = self
                                    .peek()
                                    .ok_or_else(|| bad("truncated json unicode"))?;
                                self.at += 1;
                                code = code * 16
                                    + hex.to_digit(16)
                                        .ok_or_else(|| bad("bad json unicode escape"))?;
                            }
                            out.push(char::from_u32(code).unwrap_or('\u{fffd}'));
                        }
                        other => return Err(bad(format!("unknown json escape \\{other}"))),
                    }
                }
                other => out.push(other),
            }
        }
        Err(bad("unterminated json string"))
    }

    fn token(&mut self) -> Result<String, ServiceError> {
        let start = self.at;
        while let Some(ch) = self.peek() {
            if ch == ',' || ch == '}' || ch == ']' || ch.is_whitespace() {
                break;
            }
            self.at += 1;
        }
        if self.at == start {
            return Err(bad("expected a json value"));
        }
        Ok(self.chars[start..self.at].iter().collect())
    }

    fn number_array(&mut self) -> Result<Vec<f32>, ServiceError> {
        if self.peek() != Some('[') {
            return Err(bad("expected a json array"));
        }
        self.at += 1;
        let mut out = Vec::new();
        loop {
            self.skip_ws();
            match self.peek() {
                Some(']') => {
                    self.at += 1;
                    return Ok(out);
                }
                Some(',') => {
                    self.at += 1;
                }
                Some(_) => {
                    let raw = self.token()?;
                    let value = raw
                        .trim()
                        .parse::<f32>()
                        .map_err(|_| bad("bad json vector number"))?;
                    out.push(value);
                }
                None => return Err(bad("unterminated json vector array")),
            }
        }
    }
}

/// One native retrieval search request (the Perl seam's structured filters).
#[derive(Debug, Clone, PartialEq)]
pub struct RetrievalSearchRequest {
    /// Restrict to one index (`memory`, `code`, `semantic`); empty = all.
    pub index: Option<String>,
    /// MATCH-style text query (empty = browse all candidates).
    pub text: String,
    /// Exact uuid filter.
    pub uuid: Option<String>,
    /// Exact app filter.
    pub app: Option<String>,
    /// Exact kind/doc_type filter.
    pub kind: Option<String>,
    /// Exact action_kind filter.
    pub action_kind: Option<String>,
    /// Inclusive lower record-time bound (unix ms).
    pub from_ms: Option<i64>,
    /// Inclusive upper record-time bound (unix ms).
    pub to_ms: Option<i64>,
    /// Include private-app documents (default false).
    pub include_private: bool,
    /// Optional dense query vector.
    pub vector: Option<Vec<f32>>,
    /// Maximum hits to return (at least 1).
    pub limit: u32,
}

impl RetrievalSearchRequest {
    /// A text-only search with limit 10.
    pub fn new(text: impl Into<String>) -> Self {
        RetrievalSearchRequest {
            index: None,
            text: text.into(),
            uuid: None,
            app: None,
            kind: None,
            action_kind: None,
            from_ms: None,
            to_ms: None,
            include_private: false,
            vector: None,
            limit: 10,
        }
    }
}

/// One ranked retrieval hit returned to the caller.
#[derive(Debug, Clone, PartialEq)]
pub struct RetrievalItem {
    /// Index name (`memory`, `code`, `semantic`).
    pub index: String,
    /// Stable pointer inside the index.
    pub pointer: String,
    /// House uuid the pointer follows back to.
    pub uuid: String,
    /// Owning app.
    pub app: String,
    /// Record kind / doc_type.
    pub kind: String,
    /// Read/write action kind.
    pub action_kind: String,
    /// Record time in unix ms.
    pub ts: i64,
    /// Display title.
    pub title: String,
    /// Excerpt around the first matching term (or the field head).
    pub excerpt: String,
    /// Blended normalized score.
    pub score: f64,
    /// Raw BM25 score when the text modality matched.
    pub bm25: Option<f64>,
    /// Exact cosine when the vector modality matched.
    pub vector: Option<f64>,
}

/// The native retrieval store: indexed documents keyed by `index:pointer`.
#[derive(Debug, Default)]
pub struct RetrievalStore {
    index: RetrievalIndex,
    ids: BTreeMap<String, DocId>,
    docs: BTreeMap<DocId, RetrievalDoc>,
    next_id: DocId,
}

impl RetrievalStore {
    /// An empty store.
    pub fn new() -> Self {
        RetrievalStore {
            next_id: 1,
            ..RetrievalStore::default()
        }
    }

    /// Indexed documents.
    pub fn len(&self) -> usize {
        self.docs.len()
    }

    /// Whether the store has no documents.
    pub fn is_empty(&self) -> bool {
        self.docs.is_empty()
    }

    /// Every indexed document (in doc-id order).
    pub fn documents(&self) -> Vec<&RetrievalDoc> {
        self.docs.values().collect()
    }

    /// One document by its `index:pointer` key.
    pub fn document(&self, key: &str) -> Option<&RetrievalDoc> {
        let id = self.ids.get(key)?;
        self.docs.get(id)
    }

    /// Insert or replace a document by its `index:pointer` key.
    pub fn upsert(&mut self, doc: RetrievalDoc) {
        let key = doc.key();
        let id = match self.ids.get(&key).copied() {
            Some(id) => id,
            None => {
                let id = self.next_id;
                self.next_id += 1;
                self.ids.insert(key, id);
                id
            }
        };
        let fields = doc.fields();
        let refs: Vec<&str> = fields.iter().map(String::as_str).collect();
        self.index
            .add(id, doc.meta(), &refs, doc.vector.as_deref());
        self.docs.insert(id, doc);
    }

    /// Remove the document under `index:pointer`; returns whether one existed.
    pub fn remove(&mut self, key: &str) -> bool {
        let Some(id) = self.ids.remove(key) else {
            return false;
        };
        self.index.remove(id);
        self.docs.remove(&id).is_some()
    }

    /// Parse a JSONL retrieval row and upsert it.
    pub fn upsert_json_line(&mut self, line: &str) -> Result<(), ServiceError> {
        let doc = RetrievalDoc::from_json_line(line)?;
        self.upsert(doc);
        Ok(())
    }

    /// Every document's JSONL line in key order: the legacy manifest body
    /// (`retrieval_index_meta`) an old database's reopen may still read.
    pub fn manifest_jsonl(&self) -> String {
        let mut docs: Vec<&RetrievalDoc> = self.docs.values().collect();
        docs.sort_by(|a, b| a.key().cmp(&b.key()));
        docs.iter()
            .map(|doc| doc.to_json_line())
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// Run a hybrid retrieval query with the seam's structured filters.
    pub fn search(&self, request: &RetrievalSearchRequest) -> Result<Vec<RetrievalItem>, ServiceError> {
        let mut query = RetrievalQuery::new(&request.text);
        query.uuid = request.uuid.clone().filter(|s| !s.is_empty());
        query.app = request.app.clone().filter(|s| !s.is_empty());
        query.doc_type = request.kind.clone().filter(|s| !s.is_empty());
        query.time_from_ms = request.from_ms;
        query.time_to_ms = request.to_ms;
        query.include_private = request.include_private;
        query.vector = request.vector.clone();
        let want = request.limit.max(1) as usize;
        // Index/action_kind filters go into the indexed filter pass so the
        // ranked scan only ranks matching documents, and the index returns
        // the top `want` (excerpting only those hits).
        query.index = request.index.clone().filter(|s| !s.is_empty());
        query.action_kind = request.action_kind.clone().filter(|s| !s.is_empty());
        query.limit = want;
        let hits = self
            .index
            .search(&query)
            .map_err(|e| ServiceError::Handler(format!("retrieval search failed: {e}")))?;
        let mut out = Vec::with_capacity(hits.len());
        for hit in hits {
            let Some(doc) = self.docs.get(&hit.doc_id) else {
                continue;
            };
            let excerpt = if hit.excerpt.is_empty() {
                doc.text.chars().take(120).collect()
            } else {
                hit.excerpt.clone()
            };
            out.push(RetrievalItem {
                index: doc.index.clone(),
                pointer: doc.pointer.clone(),
                uuid: doc.uuid.clone(),
                app: doc.app.clone(),
                kind: doc.kind.clone(),
                action_kind: doc.action_kind.clone(),
                ts: doc.ts,
                title: doc.title.clone(),
                excerpt,
                score: hit.score,
                bm25: hit.bm25,
                vector: hit.vector,
            });
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn doc(index: &str, pointer: &str, uuid: &str, app: &str, kind: &str, ts: i64, title: &str, text: &str) -> RetrievalDoc {
        RetrievalDoc {
            index: index.to_string(),
            pointer: pointer.to_string(),
            uuid: uuid.to_string(),
            app: app.to_string(),
            kind: kind.to_string(),
            action_kind: String::new(),
            ts,
            title: title.to_string(),
            text: text.to_string(),
            visibility: "house".to_string(),
            vector: None,
        }
    }

    #[test]
    fn json_line_round_trips_with_escapes_and_vector() {
        let mut original = doc(
            "memory",
            "note:u-1",
            "u-1",
            "notes",
            "note",
            1_700_000_000_000,
            "Garden \"gate\"",
            "line one\nline two \\ path",
        );
        original.action_kind = "read".to_string();
        original.visibility = "private".to_string();
        original.vector = Some(vec![0.5, -0.25, 1.0]);
        let line = original.to_json_line();
        let parsed = RetrievalDoc::from_json_line(&line).unwrap();
        assert_eq!(parsed, original);
        assert_eq!(parsed.key(), "memory:note:u-1");
        assert_eq!(parsed.visibility_class(), Visibility::Private);
    }

    #[test]
    fn json_line_refuses_missing_key_and_trailing_garbage() {
        assert!(RetrievalDoc::from_json_line("{\"index\":\"memory\",\"pointer\":\"p\",\"title\":\"x\"}trailing").is_err());
        assert!(RetrievalDoc::from_json_line("{\"index\":\"memory\"}").is_err());
        assert!(RetrievalDoc::from_json_line("not json").is_err());
    }

    #[test]
    fn store_search_filters_index_app_action_and_visibility() {
        let mut store = RetrievalStore::new();
        store.upsert(doc("memory", "note:u-1", "u-1", "notes", "note", 1_700_000_000_000, "Garden gate", "the garden gate code is 4411"));
        let mut semantic_doc = doc("semantic", "topic:garden", "t-1", "guide", "doc", 0, "Garden help", "how to open the garden gate");
        semantic_doc.action_kind = "read".to_string();
        store.upsert(semantic_doc);
        let mut private = doc("memory", "note:u-2", "u-2", "notes", "note", 1_700_050_000_000, "Private garden", "hidden garden gate note");
        private.visibility = "private".to_string();
        store.upsert(private);
        let mut write = doc("semantic", "action:set_garden", "a-1", "guide", "action", 0, "Set garden", "write the garden gate setting");
        write.action_kind = "write".to_string();
        store.upsert(write);
        assert_eq!(store.len(), 4);

        let mut request = RetrievalSearchRequest::new("garden gate");
        request.index = Some("memory".to_string());
        let hits = store.search(&request).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].pointer, "note:u-1");
        assert_eq!(hits[0].index, "memory");
        assert!(hits[0].score > 0.0);

        // Private is excluded by default and included on request.
        request.include_private = true;
        let hits = store.search(&request).unwrap();
        assert_eq!(hits.len(), 2);

        // App and action_kind filters.
        let mut semantic = RetrievalSearchRequest::new("garden gate");
        semantic.app = Some("guide".to_string());
        semantic.action_kind = Some("read".to_string());
        let hits = store.search(&semantic).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].pointer, "topic:garden");

        // Removing by key drops it from search and manifest.
        assert!(store.remove("memory:note:u-1"));
        assert!(!store.remove("memory:note:u-1"));
        assert!(!store.manifest_jsonl().contains("note:u-1"));
        let hits = store.search(&request).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].pointer, "note:u-2");
    }

    #[test]
    fn store_index_filter_before_limit_returns_requested_index_top_hit() {
        let mut store = RetrievalStore::new();
        store.upsert(doc("code", "file:a", "u-a", "code", "source", 2, "Code gate",
            "garden gate garden gate"));
        store.upsert(doc("memory", "note:b", "u-b", "notes", "note", 1, "Memory gate",
            "garden gate path"));
        let mut request = RetrievalSearchRequest::new("garden gate");
        request.limit = 1;
        let all = store.search(&request).unwrap();
        assert_eq!(all.len(), 1);
        assert_eq!(all[0].pointer, "file:a");
        request.index = Some("memory".to_string());
        let hits = store.search(&request).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].pointer, "note:b");
    }

    #[test]
    fn store_replaces_a_document_by_key_and_keeps_the_manifest_sorted() {
        let mut store = RetrievalStore::new();
        store.upsert(doc("memory", "note:u-2", "u-2", "notes", "note", 1, "Second", "second garden"));
        store.upsert(doc("memory", "note:u-1", "u-1", "notes", "note", 2, "First", "first garden"));
        let mut replacement = doc("memory", "note:u-2", "u-2", "notes", "note", 3, "Second", "replaced lantern");
        replacement.visibility = "house".to_string();
        store.upsert(replacement);
        assert_eq!(store.len(), 2);
        assert_eq!(store.document("memory:note:u-2").unwrap().ts, 3);
        let manifest = store.manifest_jsonl();
        let lines: Vec<&str> = manifest.lines().collect();
        assert_eq!(lines.len(), 2);
        assert!(lines[0].contains("note:u-1") && lines[1].contains("note:u-2"));
    }
}
