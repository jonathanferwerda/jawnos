//! jawnql-fts: full-text search (BM25) and quantized vector search
//! (slice 5, job 705).
//!
//! The search operators of the sealed engine (docs/jawnql.md decision 15):
//!
//! * **unicode61 tokenization.** [`tokenize`] folds case (Unicode lowercase)
//!   and splits on anything that is not alphanumeric or `_`, the FTS5
//!   unicode61 default vocabulary, so `Café` and `café` index identically
//!   and punctuation never becomes a term.
//! * **Inverted index with positions.** [`FtsIndex`] keeps, per term, the
//!   (document, field, position) postings needed for BM25 scoring and for
//!   exact phrase queries. Documents are multi-field (title, body, …);
//!   positions restart per field so a phrase cannot reach across a field
//!   boundary.
//! * **BM25 ranking.** Okapi BM25 with [`BM25_K1`] / [`BM25_B`] using
//!   SQLite FTS5's idf/frequency shape (job 00001245):
//!   `idf = ln((N - n + 0.5)/(n + 0.5))` floored at `1e-6`, term frequency
//!   aggregated across the row's columns, row length = total tokens across
//!   columns, and the unicode61 tokenizer splits on `_` like SQLite; exposed
//!   for the Guide/voice hybrid retrieval path (slice 11) to blend with
//!   vector scores.
//! * **Query grammar.** Juxtaposition and `AND` (the FTS5 default binary
//!   operator), `OR`, binary `NOT`, `"exact phrase"` and `prefix*` terms.
//! * **`optimize()`.** Rebuilds the postings from the stored documents —
//!   the in-memory analogue of an FTS5 `optimize` rebuild: stale postings
//!   from replaced/deleted documents are dropped and the index is left
//!   exactly as a fresh build of the same documents would be.
//! * **Quantized vectors.** [`QuantizedVector`] is a per-vector int8 scalar
//!   quantization (min/max scale); [`VectorIndex::search`] scores by the
//!   quantized codes, then reranks the shortlist with exact cosine against
//!   the retained originals — small storage, exact top hits. Both scoring
//!   passes run through [`simd::cosine`], which dispatches to an x86_64
//!   AVX2+FMA kernel at runtime and falls back to the scalar reference on
//!   other hosts (the scalar [`cosine`] stays the parity reference).
//!
//! Persistence (compressed delta-varint postings in the page layer) lives in
//! `segment_store` (chained overflow chunks and the segment-id/page map).
//! Automatic maintenance without the six legacy FTS triggers lives in
//! `maintenance` (`FtsTable`/`FtsChange`/`FtsMaintainer` apply the
//! insert/delete/update operations those triggers performed, including
//! `jawncode_index_fts`, and `FtsChangeFeed` records row writes and drains
//! them folded per rowid to their net trigger effect).
//! Migration of the machine-local index DBs' f32 vector rows to the compact
//! quantized segment lives in `vector_migration`; migration of the legacy
//! FTS5 tables' content rows (`notes_fts`, `appointments_fts`,
//! `jawncode_index_fts`) into the native index lives in `fts_migration`.
//! FTS5 virtual-table scan support (`SELECT ... FROM <fts> WHERE <fts> MATCH`)
//! lives in `fts_scan`: it parses a `CREATE VIRTUAL TABLE ... USING fts5(...)`
//! schema and answers the query over a native index built from the table's
//! content rows (rowid scan order by default, `ranked` for BM25 order).

pub mod fts_migration;
pub mod fts_scan;
pub mod jawncode_fts;
pub mod maintenance;
pub mod segment_store;
pub mod simd;
pub mod vector_migration;

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-fts";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// BM25 term-frequency saturation.
pub const BM25_K1: f64 = 1.2;
/// BM25 document-length normalization weight.
pub const BM25_B: f64 = 0.75;

/// A document id in the index: the caller's row id (uuid/revision pairs are
/// resolved by the service layer, slice 11).
pub type DocId = u64;

/// One ranked search result.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SearchHit {
    /// The matching document.
    pub doc_id: DocId,
    /// BM25 score (higher is better); for vector search, the exact cosine
    /// of the reranked hit in [-1, 1].
    pub score: f64,
}

/// Why a query was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FtsError {
    /// The query string did not parse.
    Parse(String),
    /// A phrase/prefix term tokenized to nothing.
    EmptyTerm,
    /// Serialized segment bytes were truncated or failed cross-checks.
    CorruptSegment(String),
}

impl FtsError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            FtsError::Parse(_) => "FTS_PARSE",
            FtsError::EmptyTerm => "FTS_EMPTY_TERM",
            FtsError::CorruptSegment(_) => "FTS_CORRUPT_SEGMENT",
        }
    }
}

impl fmt::Display for FtsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FtsError::Parse(msg) => write!(f, "fts parse error: {}", msg),
            FtsError::EmptyTerm => write!(f, "fts query term is empty after tokenization"),
            FtsError::CorruptSegment(msg) => write!(f, "fts segment corrupt: {}", msg),
        }
    }
}

impl std::error::Error for FtsError {}

/// unicode61-fold `text` into terms: Unicode lowercase, split on any char
/// that is not alphanumeric (`_`, `-` and other punctuation are separators in
/// SQLite's unicode61 tokenizer too; job 00001245 bm25 parity).
pub fn tokenize(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    for ch in text.chars() {
        if ch.is_alphanumeric() {
            for folded in ch.to_lowercase() {
                current.push(folded);
            }
        } else if !current.is_empty() {
            tokens.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

/// SQLite FTS5's BM25 inverse document frequency (job 00001245):
/// `ln((N - n + 0.5) / (n + 0.5))`, floored at `1e-6` when non-positive so a
/// term in half or more of the rows contributes only a tiny weight — SQLite
/// clamps this way rather than adding 1 inside the log.
fn sqlite_idf(total_docs: f64, docs_with_term: f64) -> f64 {
    let idf = ((total_docs - docs_with_term + 0.5) / (docs_with_term + 0.5)).ln();
    if idf <= 0.0 {
        1e-6
    } else {
        idf
    }
}

/// A parsed MATCH-style query.
#[derive(Debug, Clone, PartialEq)]
pub enum Query {
    /// One folded term.
    Term(String),
    /// A term prefix (`term*`): matches any indexed term with this prefix.
    Prefix(String),
    /// Exact consecutive tokens within one field.
    Phrase(Vec<String>),
    /// Intersection.
    And(Box<Query>, Box<Query>),
    /// Union.
    Or(Box<Query>, Box<Query>),
    /// `left NOT right`: left minus right.
    Not(Box<Query>, Box<Query>),
}

/// Parse a query string: `"…"` phrases, `term*` prefixes, binary
/// `AND`/`OR`/`NOT` (case-insensitive operators), juxtaposition meaning
/// `AND`. Precedence: `NOT` binds tightest after primaries, then `AND`,
/// then `OR`, matching FTS5.
pub fn parse_query(input: &str) -> Result<Query, FtsError> {
    let tokens = lex_query(input)?;
    let mut pos = 0usize;
    let query = parse_or(&tokens, &mut pos)?;
    if pos != tokens.len() {
        return Err(FtsError::Parse("unexpected trailing tokens".to_string()));
    }
    Ok(query)
}

#[derive(Debug, Clone, PartialEq)]
enum Lex {
    Term(String),
    Prefix(String),
    Phrase(Vec<String>),
    And,
    Or,
    Not,
}

fn lex_query(input: &str) -> Result<Vec<Lex>, FtsError> {
    let mut out = Vec::new();
    let mut chars = input.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch.is_whitespace() {
            continue;
        }
        if ch == '"' {
            let mut phrase = String::new();
            let mut closed = false;
            for inner in chars.by_ref() {
                if inner == '"' {
                    closed = true;
                    break;
                }
                phrase.push(inner);
            }
            if !closed {
                return Err(FtsError::Parse("unterminated phrase".to_string()));
            }
            let tokens = tokenize(&phrase);
            if tokens.is_empty() {
                return Err(FtsError::EmptyTerm);
            }
            out.push(Lex::Phrase(tokens));
            continue;
        }
        if ch == '(' || ch == ')' {
            return Err(FtsError::Parse(format!(
                "parentheses are not supported in this query grammar: '{}'",
                ch
            )));
        }
        let mut word = String::new();
        if ch.is_alphanumeric() || ch == '_' || ch == '*' {
            word.push(ch);
        } else {
            continue;
        }
        while let Some(&next) = chars.peek() {
            if next.is_alphanumeric() || next == '_' || next == '*' {
                word.push(next);
                chars.next();
            } else {
                break;
            }
        }
        if word.ends_with('*') {
            let stem = word.trim_end_matches('*');
            let tokens = tokenize(stem);
            match tokens.as_slice() {
                [single] => out.push(Lex::Prefix(single.clone())),
                _ => return Err(FtsError::EmptyTerm),
            }
            continue;
        }
        match word.to_ascii_uppercase().as_str() {
            "AND" => out.push(Lex::And),
            "OR" => out.push(Lex::Or),
            "NOT" => out.push(Lex::Not),
            _ => {
                let tokens = tokenize(&word);
                match tokens.as_slice() {
                    [single] => out.push(Lex::Term(single.clone())),
                    [] => return Err(FtsError::EmptyTerm),
                    many => out.push(Lex::Phrase(many.to_vec())),
                }
            }
        }
    }
    if out.is_empty() {
        return Err(FtsError::EmptyTerm);
    }
    Ok(out)
}

fn parse_or(tokens: &[Lex], pos: &mut usize) -> Result<Query, FtsError> {
    let mut left = parse_and(tokens, pos)?;
    while matches!(tokens.get(*pos), Some(Lex::Or)) {
        *pos += 1;
        let right = parse_and(tokens, pos)?;
        left = Query::Or(Box::new(left), Box::new(right));
    }
    Ok(left)
}

fn parse_and(tokens: &[Lex], pos: &mut usize) -> Result<Query, FtsError> {
    let mut left = parse_not(tokens, pos)?;
    loop {
        match tokens.get(*pos) {
            Some(Lex::And) => {
                *pos += 1;
                let right = parse_not(tokens, pos)?;
                left = Query::And(Box::new(left), Box::new(right));
            }
            Some(Lex::Term(_)) | Some(Lex::Prefix(_)) | Some(Lex::Phrase(_)) => {
                // Juxtaposition is AND (the FTS5 default operator).
                let right = parse_not(tokens, pos)?;
                left = Query::And(Box::new(left), Box::new(right));
            }
            _ => break,
        }
    }
    Ok(left)
}

fn parse_not(tokens: &[Lex], pos: &mut usize) -> Result<Query, FtsError> {
    let mut left = parse_primary(tokens, pos)?;
    while matches!(tokens.get(*pos), Some(Lex::Not)) {
        *pos += 1;
        let right = parse_primary(tokens, pos)?;
        left = Query::Not(Box::new(left), Box::new(right));
    }
    Ok(left)
}

fn parse_primary(tokens: &[Lex], pos: &mut usize) -> Result<Query, FtsError> {
    match tokens.get(*pos) {
        Some(Lex::Term(term)) => {
            *pos += 1;
            Ok(Query::Term(term.clone()))
        }
        Some(Lex::Prefix(stem)) => {
            *pos += 1;
            Ok(Query::Prefix(stem.clone()))
        }
        Some(Lex::Phrase(phrase)) => {
            *pos += 1;
            Ok(Query::Phrase(phrase.clone()))
        }
        Some(other) => Err(FtsError::Parse(format!(
            "expected a term, found operator {:?}",
            other
        ))),
        None => Err(FtsError::Parse("unexpected end of query".to_string())),
    }
}

/// Posting block size for block-max BM25 pruning: blocks cover this many
/// distinct documents of one term.
pub const BM25_BLOCK_SIZE: usize = 8;

/// One block's summary over a term's document postings: the highest doc id
/// in the block and the largest term frequency of any document inside it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlockMax {
    /// Highest document id covered by the block.
    pub last_doc: DocId,
    /// Largest per-document term frequency within the block.
    pub max_tf: usize,
}

/// One posting: where a term occurs in a document.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct Posting {
    doc_id: DocId,
    field: usize,
    position: usize,
}

/// The inverted index over multi-field documents.
#[derive(Debug, Default)]
pub struct FtsIndex {
    /// doc -> its raw fields (the source of truth `optimize` rebuilds from).
    documents: BTreeMap<DocId, Vec<String>>,
    /// term -> sorted postings.
    postings: BTreeMap<String, Vec<Posting>>,
    /// doc -> total token count across fields (BM25 length norm).
    doc_lengths: BTreeMap<DocId, usize>,
}

impl FtsIndex {
    /// An empty index.
    pub fn new() -> Self {
        FtsIndex::default()
    }

    /// Documents currently indexed.
    pub fn document_count(&self) -> usize {
        self.documents.len()
    }

    /// Insert or replace a document's fields, retiring its old postings.
    pub fn add_document(&mut self, doc_id: DocId, fields: &[&str]) {
        self.remove_document(doc_id);
        let owned: Vec<String> = fields.iter().map(|field| field.to_string()).collect();
        let mut length = 0usize;
        for (field_idx, text) in owned.iter().enumerate() {
            for (position, term) in tokenize(text).into_iter().enumerate() {
                length += 1;
                let list = self.postings.entry(term).or_default();
                list.push(Posting {
                    doc_id,
                    field: field_idx,
                    position,
                });
                // Keeps each term's postings sorted by (doc_id, field,
                // position) even when documents are added out of doc order,
                // so phrase position lookup and doc-range binary search hold.
                if list.len() >= 2 && list[list.len() - 2] > list[list.len() - 1] {
                    list.sort();
                }
            }
        }
        self.documents.insert(doc_id, owned);
        self.doc_lengths.insert(doc_id, length);
    }

    /// Convenience for a single-field document.
    pub fn add_text(&mut self, doc_id: DocId, text: &str) {
        self.add_document(doc_id, &[text]);
    }

    /// Remove a document and all its postings. Returns false when absent.
    pub fn remove_document(&mut self, doc_id: DocId) -> bool {
        let Some(fields) = self.documents.remove(&doc_id) else {
            return false;
        };
        self.doc_lengths.remove(&doc_id);
        let terms: BTreeSet<String> = fields
            .iter()
            .flat_map(|text| tokenize(text))
            .collect();
        for term in terms {
            if let Some(list) = self.postings.get_mut(&term) {
                list.retain(|posting| posting.doc_id != doc_id);
                if list.is_empty() {
                    self.postings.remove(&term);
                }
            }
        }
        true
    }

    /// Rebuild postings from the stored documents: the part-1 `optimize`.
    /// Semantics-preserving — search results are identical before and
    /// after; stale entries from replaced documents cannot survive it.
    pub fn optimize(&mut self) {
        let documents: Vec<(DocId, Vec<String>)> =
            self.documents.iter().map(|(id, f)| (*id, f.clone())).collect();
        self.postings.clear();
        self.doc_lengths.clear();
        for (doc_id, fields) in documents {
            let mut length = 0usize;
            for (field_idx, text) in fields.iter().enumerate() {
                for (position, term) in tokenize(text).into_iter().enumerate() {
                    length += 1;
                    self.postings.entry(term).or_default().push(Posting {
                        doc_id,
                        field: field_idx,
                        position,
                    });
                }
            }
            self.doc_lengths.insert(doc_id, length);
        }
    }

    fn term_docs(&self, term: &str) -> BTreeSet<DocId> {
        self.postings
            .get(term)
            .map(|list| list.iter().map(|p| p.doc_id).collect())
            .unwrap_or_default()
    }

    fn phrase_docs(&self, phrase: &[String]) -> BTreeSet<DocId> {
        let Some(first) = phrase.first() else {
            return BTreeSet::new();
        };
        if phrase.len() == 1 {
            // A one-token phrase matches every document containing that term.
            return self.term_docs(first);
        }
        let mut candidates = self.term_docs(first);
        for term in &phrase[1..] {
            candidates = candidates.intersection(&self.term_docs(term)).copied().collect();
        }
        candidates.retain(|doc_id| self.phrase_in_doc(*doc_id, phrase));
        candidates
    }

    fn phrase_in_doc(&self, doc_id: DocId, phrase: &[String]) -> bool {
        let Some(first_list) = self.postings.get(&phrase[0]) else {
            return false;
        };
        let from = first_list.partition_point(|p| p.doc_id < doc_id);
        let until = first_list.partition_point(|p| p.doc_id <= doc_id);
        'starts: for start in &first_list[from..until] {
            for (offset, term) in phrase.iter().enumerate().skip(1) {
                let wanted = Posting {
                    doc_id,
                    field: start.field,
                    position: start.position + offset,
                };
                let hit = self
                    .postings
                    .get(term)
                    .map(|list| list.binary_search(&wanted).is_ok())
                    .unwrap_or(false);
                if !hit {
                    continue 'starts;
                }
            }
            return true;
        }
        false
    }

    /// The set of documents a query matches (unscored, for boolean use).
    pub fn matching_docs(&self, query: &Query) -> BTreeSet<DocId> {
        match query {
            Query::Term(term) => self.term_docs(term),
            Query::Prefix(stem) => self
                .postings
                .range(stem.clone()..)
                .take_while(|(term, _)| term.starts_with(stem.as_str()))
                .flat_map(|(_, list)| list.iter().map(|p| p.doc_id))
                .collect(),
            Query::Phrase(phrase) => self.phrase_docs(phrase),
            Query::And(left, right) => self
                .matching_docs(left)
                .intersection(&self.matching_docs(right))
                .copied()
                .collect(),
            Query::Or(left, right) => self
                .matching_docs(left)
                .union(&self.matching_docs(right))
                .copied()
                .collect(),
            Query::Not(left, right) => self
                .matching_docs(left)
                .difference(&self.matching_docs(right))
                .copied()
                .collect(),
        }
    }

    fn collect_terms(query: &Query, positive: bool, terms: &mut Vec<String>) {
        match query {
            Query::Term(term) => {
                if positive {
                    terms.push(term.clone());
                }
            }
            Query::Prefix(stem) => {
                if positive {
                    terms.push(stem.clone());
                }
            }
            Query::Phrase(phrase) => {
                if positive {
                    terms.extend(phrase.iter().cloned());
                }
            }
            Query::And(left, right) | Query::Or(left, right) => {
                Self::collect_terms(left, positive, terms);
                Self::collect_terms(right, positive, terms);
            }
            Query::Not(left, right) => {
                Self::collect_terms(left, positive, terms);
                Self::collect_terms(right, false, terms);
            }
        }
    }

    /// Average document length (tokens across fields), the BM25 length norm.
    fn average_doc_length(&self) -> f64 {
        let total_docs = self.documents.len();
        if total_docs == 0 {
            return 0.0;
        }
        let total_len: usize = self.doc_lengths.values().sum();
        total_len as f64 / total_docs as f64
    }

    /// Distinct documents in a sorted postings list.
    fn term_doc_count(list: &[Posting]) -> usize {
        let mut count = 0usize;
        let mut last: Option<DocId> = None;
        for posting in list {
            if last != Some(posting.doc_id) {
                count += 1;
                last = Some(posting.doc_id);
            }
        }
        count
    }

    /// Per-term BM25 data precomputed once per query: the term's sorted
    /// postings list and its idf.
    fn bm25_terms<'a>(&'a self, terms: &[String]) -> Vec<(&'a [Posting], f64)> {
        let total_docs = self.documents.len() as f64;
        if total_docs == 0.0 {
            return Vec::new();
        }
        let mut out = Vec::new();
        for term in terms {
            let Some(list) = self.postings.get(term) else {
                continue;
            };
            let docs_with_term = Self::term_doc_count(list) as f64;
            let idf = sqlite_idf(total_docs, docs_with_term);
            out.push((list.as_slice(), idf));
        }
        out
    }

    /// BM25 score of one document from precomputed per-term data, counting the
    /// doc's term frequency by binary-searching the sorted postings doc range.
    fn bm25_precomputed(&self, doc_id: DocId, avgdl: f64, terms: &[(&[Posting], f64)]) -> f64 {
        let doc_len = *self.doc_lengths.get(&doc_id).unwrap_or(&0) as f64;
        let mut score = 0.0;
        for (list, idf) in terms {
            let from = list.partition_point(|p| p.doc_id < doc_id);
            let until = list.partition_point(|p| p.doc_id <= doc_id);
            let freq = (until - from) as f64;
            if freq == 0.0 {
                continue;
            }
            let denom = freq + BM25_K1 * (1.0 - BM25_B + BM25_B * doc_len / avgdl.max(1.0));
            score += idf * (freq * (BM25_K1 + 1.0)) / denom;
        }
        score
    }

    /// BM25 score of one document for the query's positive terms.
    fn bm25(&self, doc_id: DocId, terms: &[String]) -> f64 {
        let avgdl = self.average_doc_length();
        let precomputed = self.bm25_terms(terms);
        self.bm25_precomputed(doc_id, avgdl, &precomputed)
    }

    /// Parse and run a MATCH-style query string, returning at most `limit`
    /// hits ordered by BM25 score descending (doc id ascending on ties).
    pub fn search(&self, query_str: &str, limit: usize) -> Result<Vec<SearchHit>, FtsError> {
        let query = parse_query(query_str)?;
        let docs = self.matching_docs(&query);
        let mut terms = Vec::new();
        Self::collect_terms(&query, true, &mut terms);
        let avgdl = self.average_doc_length();
        let precomputed = self.bm25_terms(&terms);
        let mut hits: Vec<SearchHit> = docs
            .into_iter()
            .map(|doc_id| SearchHit {
                doc_id,
                score: self.bm25_precomputed(doc_id, avgdl, &precomputed),
            })
            .collect();
        hits.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then(a.doc_id.cmp(&b.doc_id))
        });
        hits.truncate(limit.max(1));
        Ok(hits)
    }

    /// Per-document term frequencies for `term`, in ascending doc order.
    fn term_doc_tfs(&self, term: &str) -> Vec<(DocId, usize)> {
        let Some(list) = self.postings.get(term) else {
            return Vec::new();
        };
        let mut out: Vec<(DocId, usize)> = Vec::new();
        for posting in list {
            match out.last_mut() {
                Some((doc, freq)) if *doc == posting.doc_id => *freq += 1,
                _ => out.push((posting.doc_id, 1)),
            }
        }
        out
    }

    /// Block-max summary of one term's postings: blocks of
    /// [`BM25_BLOCK_SIZE`] distinct documents in doc order, each carrying
    /// the highest doc id and the largest per-document term frequency.
    pub fn block_max(&self, term: &str) -> Vec<BlockMax> {
        let tfs = self.term_doc_tfs(term);
        let mut blocks = Vec::new();
        for chunk in tfs.chunks(BM25_BLOCK_SIZE) {
            let last_doc = chunk.last().map(|(doc, _)| *doc).unwrap_or(0);
            let max_tf = chunk.iter().map(|(_, tf)| *tf).max().unwrap_or(0);
            blocks.push(BlockMax { last_doc, max_tf });
        }
        blocks
    }

    /// Block-max BM25 search: the same hits and ordering as
    /// [`FtsIndex::search`], skipping candidate documents whose block-max
    /// score ceiling cannot beat the current top-`limit` threshold. Returns
    /// the hits and how many candidates were pruned.
    pub fn search_block_max(&self, query_str: &str, limit: usize) -> Result<(Vec<SearchHit>, usize), FtsError> {
        let query = parse_query(query_str)?;
        let docs = self.matching_docs(&query);
        let mut terms = Vec::new();
        Self::collect_terms(&query, true, &mut terms);
        let limit = limit.max(1);
        let total_docs = self.documents.len() as f64;
        if total_docs == 0.0 {
            return Ok((Vec::new(), 0));
        }
        let total_len: usize = self.doc_lengths.values().sum();
        let avgdl = (total_len as f64 / total_docs).max(1.0);
        let precomputed = self.bm25_terms(&terms);
        struct TermState {
            idf: f64,
            blocks: Vec<BlockMax>,
            cursor: usize,
        }
        let mut states: Vec<TermState> = terms
            .iter()
            .filter_map(|term| {
                let blocks = self.block_max(term);
                if blocks.is_empty() {
                    return None;
                }
                let docs_with_term = self.term_docs(term).len() as f64;
                let idf = sqlite_idf(total_docs, docs_with_term);
                Some(TermState { idf, blocks, cursor: 0 })
            })
            .collect();
        let mut top: Vec<SearchHit> = Vec::new();
        let mut pruned = 0usize;
        // matching_docs is a BTreeSet, so candidates arrive in doc order and
        // each term's block cursor only moves forward.
        for doc_id in docs {
            let doc_len = *self.doc_lengths.get(&doc_id).unwrap_or(&0) as f64;
            let mut upper = 0.0;
            for state in states.iter_mut() {
                while state.cursor + 1 < state.blocks.len()
                    && state.blocks[state.cursor].last_doc < doc_id
                {
                    state.cursor += 1;
                }
                let block = state.blocks[state.cursor];
                if block.last_doc < doc_id {
                    continue;
                }
                let max_tf = block.max_tf as f64;
                let denom = max_tf + BM25_K1 * (1.0 - BM25_B + BM25_B * doc_len / avgdl);
                upper += state.idf * (max_tf * (BM25_K1 + 1.0)) / denom;
            }
            if top.len() >= limit {
                let worst = top[top.len() - 1];
                // A tie goes to the lower doc id, matching search().
                let can_beat = upper > worst.score
                    || (upper == worst.score && doc_id < worst.doc_id);
                if !can_beat {
                    pruned += 1;
                    continue;
                }
            }
            let score = self.bm25_precomputed(doc_id, avgdl, &precomputed);
            let hit = SearchHit { doc_id, score };
            let pos = top
                .iter()
                .position(|h| score > h.score || (score == h.score && doc_id < h.doc_id))
                .unwrap_or(top.len());
            top.insert(pos, hit);
            if top.len() > limit {
                top.pop();
            }
        }
        Ok((top, pruned))
    }

    /// Distinct terms in the index.
    pub fn term_count(&self) -> usize {
        self.postings.len()
    }

    /// Total postings across all terms.
    pub fn posting_count(&self) -> usize {
        self.postings.values().map(|list| list.len()).sum()
    }

    /// Serialize the index as a persisted segment (part 2): magic,
    /// documents verbatim, then per-term postings delta-varint encoded
    /// (doc-id deltas; position deltas within one document+field).
    pub fn serialize(&self) -> Vec<u8> {
        let mut buf = Vec::new();
        buf.extend_from_slice(b"JQFTS1\0\0");
        buf.extend_from_slice(&(self.documents.len() as u32).to_le_bytes());
        for (doc_id, fields) in &self.documents {
            buf.extend_from_slice(&doc_id.to_le_bytes());
            buf.extend_from_slice(&(fields.len() as u32).to_le_bytes());
            for field in fields {
                buf.extend_from_slice(&(field.len() as u32).to_le_bytes());
                buf.extend_from_slice(field.as_bytes());
            }
        }
        buf.extend_from_slice(&(self.postings.len() as u32).to_le_bytes());
        for (term, list) in &self.postings {
            buf.extend_from_slice(&(term.len() as u32).to_le_bytes());
            buf.extend_from_slice(term.as_bytes());
            let mut sorted: Vec<Posting> = list.clone();
            sorted.sort();
            buf.extend_from_slice(&(sorted.len() as u32).to_le_bytes());
            let (mut prev_doc, mut prev_field, mut prev_pos) = (0u64, 0usize, 0usize);
            for posting in &sorted {
                write_varint(&mut buf, posting.doc_id - prev_doc);
                write_varint(&mut buf, posting.field as u64);
                let pos_code = if posting.doc_id == prev_doc && posting.field == prev_field {
                    posting.position - prev_pos
                } else {
                    posting.position
                };
                write_varint(&mut buf, pos_code as u64);
                prev_doc = posting.doc_id;
                prev_field = posting.field;
                prev_pos = posting.position;
            }
        }
        buf
    }

    /// Parse a segment written by [`FtsIndex::serialize`]. The stored
    /// postings are cross-checked against a rebuild from the stored
    /// documents; any mismatch (or truncation) is
    /// [`FtsError::CorruptSegment`].
    pub fn deserialize(bytes: &[u8]) -> Result<Self, FtsError> {
        let corrupt = |msg: &str| FtsError::CorruptSegment(msg.to_string());
        if bytes.get(..8) != Some(&b"JQFTS1\0\0"[..]) {
            return Err(corrupt("bad segment magic"));
        }
        let mut pos = 8usize;
        let take_u32 = |bytes: &[u8], pos: &mut usize| -> Result<u32, FtsError> {
            let raw = bytes
                .get(*pos..*pos + 4)
                .ok_or_else(|| corrupt("truncated segment"))?;
            *pos += 4;
            Ok(u32::from_le_bytes(raw.try_into().expect("4 bytes")))
        };
        let doc_count = take_u32(bytes, &mut pos)? as usize;
        let mut documents: BTreeMap<DocId, Vec<String>> = BTreeMap::new();
        for _ in 0..doc_count {
            let raw_id = bytes
                .get(pos..pos + 8)
                .ok_or_else(|| corrupt("truncated document id"))?;
            pos += 8;
            let doc_id = u64::from_le_bytes(raw_id.try_into().expect("8 bytes"));
            let field_count = take_u32(bytes, &mut pos)? as usize;
            let mut fields = Vec::with_capacity(field_count);
            for _ in 0..field_count {
                let len = take_u32(bytes, &mut pos)? as usize;
                let raw = bytes
                    .get(pos..pos + len)
                    .ok_or_else(|| corrupt("truncated field"))?;
                pos += len;
                fields.push(
                    String::from_utf8(raw.to_vec())
                        .map_err(|_| corrupt("invalid field utf-8"))?,
                );
            }
            documents.insert(doc_id, fields);
        }
        let term_count = take_u32(bytes, &mut pos)? as usize;
        let mut postings: BTreeMap<String, Vec<Posting>> = BTreeMap::new();
        for _ in 0..term_count {
            let len = take_u32(bytes, &mut pos)? as usize;
            let raw_term = bytes
                .get(pos..pos + len)
                .ok_or_else(|| corrupt("truncated term"))?;
            pos += len;
            let term = String::from_utf8(raw_term.to_vec())
                .map_err(|_| corrupt("invalid term utf-8"))?;
            let count = take_u32(bytes, &mut pos)? as usize;
            let mut list = Vec::with_capacity(count);
            let (mut prev_doc, mut prev_field, mut prev_pos) = (0u64, 0usize, 0usize);
            for _ in 0..count {
                let doc_delta = read_varint(bytes, &mut pos)?;
                let field = read_varint(bytes, &mut pos)? as usize;
                let pos_code = read_varint(bytes, &mut pos)? as usize;
                let doc_id = prev_doc + doc_delta;
                let position = if doc_delta == 0 && field == prev_field {
                    prev_pos + pos_code
                } else {
                    pos_code
                };
                if !documents.contains_key(&doc_id) {
                    return Err(corrupt("posting for unknown document"));
                }
                list.push(Posting {
                    doc_id,
                    field,
                    position,
                });
                prev_doc = doc_id;
                prev_field = field;
                prev_pos = position;
            }
            postings.insert(term, list);
        }
        if pos != bytes.len() {
            return Err(corrupt("trailing bytes after segment"));
        }
        // Cross-check: a rebuild from the stored documents must produce
        // exactly the stored postings (sorted).
        let mut rebuilt = FtsIndex::new();
        for (doc_id, fields) in &documents {
            let refs: Vec<&str> = fields.iter().map(String::as_str).collect();
            rebuilt.add_document(*doc_id, &refs);
        }
        let mut stored_sorted: BTreeMap<String, Vec<Posting>> = postings.clone();
        for list in stored_sorted.values_mut() {
            list.sort();
        }
        if stored_sorted != rebuilt.postings {
            return Err(corrupt("postings do not match documents"));
        }
        Ok(FtsIndex {
            documents,
            postings,
            doc_lengths: rebuilt.doc_lengths,
        })
    }
}

fn write_varint(buf: &mut Vec<u8>, mut value: u64) {
    loop {
        let byte = (value & 0x7f) as u8;
        value >>= 7;
        if value == 0 {
            buf.push(byte);
            return;
        }
        buf.push(byte | 0x80);
    }
}

fn read_varint(bytes: &[u8], pos: &mut usize) -> Result<u64, FtsError> {
    let mut value = 0u64;
    let mut shift = 0u32;
    loop {
        let byte = *bytes
            .get(*pos)
            .ok_or_else(|| FtsError::CorruptSegment("truncated varint".to_string()))?;
        *pos += 1;
        value |= ((byte & 0x7f) as u64) << shift;
        if byte & 0x80 == 0 {
            return Ok(value);
        }
        shift += 7;
        if shift > 63 {
            return Err(FtsError::CorruptSegment("varint overflow".to_string()));
        }
    }
}

/// A per-vector int8 scalar quantization: code `c` reconstructs to
/// `min + (c + 128) * step` (255 steps across [min, max]).
#[derive(Debug, Clone, PartialEq)]
pub struct QuantizedVector {
    /// Signed int8 codes, one per dimension.
    pub codes: Vec<i8>,
    /// Smallest original component.
    pub min: f32,
    /// `(max - min) / 255`, or 0 for a constant vector.
    pub step: f32,
}

impl QuantizedVector {
    /// Quantize a dense vector to int8 codes.
    pub fn quantize(vector: &[f32]) -> Self {
        let min = vector.iter().copied().fold(f32::INFINITY, f32::min);
        let max = vector.iter().copied().fold(f32::NEG_INFINITY, f32::max);
        let (min, max) = if vector.is_empty() {
            (0.0, 0.0)
        } else {
            (min, max)
        };
        let step = if max > min { (max - min) / 255.0 } else { 0.0 };
        let codes = vector
            .iter()
            .map(|value| {
                if step == 0.0 {
                    0i8
                } else {
                    (((value - min) / step).round() as i32 - 128).clamp(-128, 127) as i8
                }
            })
            .collect();
        QuantizedVector { codes, min, step }
    }

    /// Reconstruct approximate components.
    pub fn dequantize(&self) -> Vec<f32> {
        self.codes
            .iter()
            .map(|code| self.min + (*code as f32 + 128.0) * self.step)
            .collect()
    }

    /// Bytes this vector occupies on disk (codes + min/step header).
    pub fn encoded_len(&self) -> usize {
        self.codes.len() + 8
    }

    /// Encode as bytes: little-endian `min` and `step` (4 bytes each) then
    /// one signed byte per code — exactly [`encoded_len`](Self::encoded_len).
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.encoded_len());
        out.extend_from_slice(&self.min.to_le_bytes());
        out.extend_from_slice(&self.step.to_le_bytes());
        out.extend(self.codes.iter().map(|code| *code as u8));
        out
    }

    /// Decode the [`to_bytes`](Self::to_bytes) spelling; `None` when the
    /// bytes are shorter than the 8-byte min/step header.
    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < 8 {
            return None;
        }
        let min = f32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        let step = f32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        let codes = bytes[8..].iter().map(|byte| *byte as i8).collect();
        Some(QuantizedVector { codes, min, step })
    }
}

/// Cosine similarity of two dense vectors (0 when either is zero-norm or
/// the lengths differ).
pub fn cosine(a: &[f32], b: &[f32]) -> f64 {
    if a.len() != b.len() || a.is_empty() {
        return 0.0;
    }
    let mut dot = 0f64;
    let mut norm_a = 0f64;
    let mut norm_b = 0f64;
    for (x, y) in a.iter().zip(b.iter()) {
        dot += *x as f64 * *y as f64;
        norm_a += (*x as f64) * (*x as f64);
        norm_b += (*y as f64) * (*y as f64);
    }
    if norm_a == 0.0 || norm_b == 0.0 {
        0.0
    } else {
        dot / (norm_a.sqrt() * norm_b.sqrt())
    }
}

/// In-memory quantized vector index. Originals are retained for the exact
/// rerank; a persisted segment (slice 1 storage) would store only codes.
#[derive(Debug, Default)]
pub struct VectorIndex {
    quantized: BTreeMap<DocId, QuantizedVector>,
    originals: BTreeMap<DocId, Vec<f32>>,
}

/// How many quantized candidates are reranked exactly per requested hit.
pub const RERANK_OVERSAMPLE: usize = 4;

/// Magic and version of the compact int8 vector-index segment (slice 5,
/// job 00000881).
const VECTOR_SEGMENT_MAGIC: &[u8; 8] = b"JQVI1\0\0\0";

impl VectorIndex {
    /// An empty index.
    pub fn new() -> Self {
        VectorIndex::default()
    }

    /// Insert or replace a vector.
    pub fn add(&mut self, doc_id: DocId, vector: &[f32]) {
        self.quantized
            .insert(doc_id, QuantizedVector::quantize(vector));
        self.originals.insert(doc_id, vector.to_vec());
    }

    /// Remove a vector; false when absent.
    pub fn remove(&mut self, doc_id: DocId) -> bool {
        let had_quantized = self.quantized.remove(&doc_id).is_some();
        let had_original = self.originals.remove(&doc_id).is_some();
        had_quantized && had_original
    }

    /// Vectors currently indexed.
    pub fn len(&self) -> usize {
        self.originals.len()
    }

    /// Whether the index is empty.
    pub fn is_empty(&self) -> bool {
        self.originals.is_empty()
    }

    /// Search by exact cosine over the quantized shortlist: score all
    /// vectors against the quantized query, rerank the top
    /// `limit * RERANK_OVERSAMPLE` exactly, return up to `limit` hits
    /// scored by their exact cosine (descending, doc id on ties).
    pub fn search(&self, query: &[f32], limit: usize) -> Vec<SearchHit> {
        let limit = limit.max(1);
        let quantized_query = QuantizedVector::quantize(query);
        let query_approx = quantized_query.dequantize();
        let mut scored: Vec<SearchHit> = self
            .quantized
            .iter()
            .map(|(doc_id, codes)| SearchHit {
                doc_id: *doc_id,
                score: simd::cosine(&query_approx, &codes.dequantize()),
            })
            .collect();
        scored.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then(a.doc_id.cmp(&b.doc_id))
        });
        scored.truncate(limit * RERANK_OVERSAMPLE);
        let mut exact: Vec<SearchHit> = scored
            .into_iter()
            .map(|hit| SearchHit {
                doc_id: hit.doc_id,
                score: simd::cosine(
                    query,
                    self.originals.get(&hit.doc_id).map(Vec::as_slice).unwrap_or(&[]),
                ),
            })
            .collect();
        exact.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then(a.doc_id.cmp(&b.doc_id))
        });
        exact.truncate(limit);
        exact
    }

    /// Compact int8 segment encoding of the index: the magic, the entry
    /// count, then per document (doc id, dimension, `QuantizedVector`
    /// min/step header and codes). Originals are not stored — the codes are
    /// the persisted form, about a quarter of the f32 size; a deserialized
    /// index reconstructs its rerank vectors from the codes.
    pub fn serialize(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(VECTOR_SEGMENT_MAGIC);
        out.extend_from_slice(&(self.quantized.len() as u32).to_le_bytes());
        for (doc_id, qv) in &self.quantized {
            out.extend_from_slice(&doc_id.to_le_bytes());
            out.extend_from_slice(&(qv.codes.len() as u32).to_le_bytes());
            out.extend_from_slice(&qv.to_bytes());
        }
        out
    }

    /// Decode a [`serialize`](Self::serialize) segment. The rerank vectors
    /// are reconstructed from the int8 codes (dequantized); a truncated or
    /// mis-tagged segment is [`FtsError::CorruptSegment`].
    pub fn deserialize(bytes: &[u8]) -> Result<Self, FtsError> {
        if bytes.len() < 12 || &bytes[0..8] != VECTOR_SEGMENT_MAGIC {
            return Err(FtsError::CorruptSegment(
                "vector segment: bad magic or truncated header".to_string(),
            ));
        }
        let count = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
        let mut pos = 12usize;
        let mut index = VectorIndex::new();
        for _ in 0..count {
            if pos + 12 > bytes.len() {
                return Err(FtsError::CorruptSegment(
                    "vector segment truncated in entry header".to_string(),
                ));
            }
            let mut idb = [0u8; 8];
            idb.copy_from_slice(&bytes[pos..pos + 8]);
            let doc_id = u64::from_le_bytes(idb);
            let mut db = [0u8; 4];
            db.copy_from_slice(&bytes[pos + 8..pos + 12]);
            let dim = u32::from_le_bytes(db) as usize;
            pos += 12;
            let need = dim + 8;
            if pos + need > bytes.len() {
                return Err(FtsError::CorruptSegment(
                    "vector segment truncated in codes".to_string(),
                ));
            }
            let qv = QuantizedVector::from_bytes(&bytes[pos..pos + need]).ok_or_else(|| {
                FtsError::CorruptSegment("vector segment: bad quantized header".to_string())
            })?;
            pos += need;
            if qv.codes.len() != dim {
                return Err(FtsError::CorruptSegment(
                    "vector segment: code count mismatch".to_string(),
                ));
            }
            index.originals.insert(doc_id, qv.dequantize());
            index.quantized.insert(doc_id, qv);
        }
        if pos != bytes.len() {
            return Err(FtsError::CorruptSegment(
                "vector segment has trailing bytes".to_string(),
            ));
        }
        Ok(index)
    }

    /// Bytes of the compact int8 segment (the persisted form).
    pub fn encoded_size(&self) -> usize {
        self.serialize().len()
    }

    /// Bytes the retained f32 originals occupy — the size the compact
    /// segment replaces in the migration measurement.
    pub fn f32_size(&self) -> usize {
        self.originals.values().map(|vector| vector.len() * 4).sum()
    }
}

// --- Hybrid retrieval (slice 11 part 1, job 716) -----------------------

/// Visibility class of an indexed document. Sealed and tombstoned
/// documents are never returned by this layer; private documents only
/// when the caller explicitly asks (`include_private`). The normal
/// visibility rules still gate live-row read-back in the service layer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Visibility {
    /// Ordinary house-visible record.
    House,
    /// Private-app record (excluded unless requested).
    Private,
    /// Sealed record (never returned here).
    Sealed,
    /// Tombstoned record (never returned here).
    Tombstoned,
}

/// Structured metadata for one indexed document.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocMeta {
    /// House uuid of the record.
    pub uuid: String,
    /// Owning app (e.g. `notes`, `appointments`).
    pub app: String,
    /// Record type within the app.
    pub doc_type: String,
    /// Index name (`memory`, `code`, `semantic`, `jawncode`).
    pub index: String,
    /// Read/write action kind for the semantic index (empty otherwise).
    pub action_kind: String,
    /// Record time in unix milliseconds (filters compare against this).
    pub time_ms: i64,
    /// Visibility class.
    pub visibility: Visibility,
}

/// One hybrid retrieval request: text and/or vector, structured filters,
/// modality weights.
#[derive(Debug, Clone, PartialEq)]
pub struct RetrievalQuery {
    /// MATCH-style text query (empty = text-only browse, all candidates).
    pub text: String,
    /// Exact uuid filter.
    pub uuid: Option<String>,
    /// Exact app filter.
    pub app: Option<String>,
    /// Exact type filter.
    pub doc_type: Option<String>,
    /// Exact index filter (`memory`, `code`, `semantic`, `jawncode`).
    pub index: Option<String>,
    /// Exact action_kind filter.
    pub action_kind: Option<String>,
    /// Inclusive lower time bound (unix ms).
    pub time_from_ms: Option<i64>,
    /// Inclusive upper time bound (unix ms).
    pub time_to_ms: Option<i64>,
    /// Include private-app documents (default false).
    pub include_private: bool,
    /// Dense query vector for the vector modality.
    pub vector: Option<Vec<f32>>,
    /// BM25 blend weight (default 0.7).
    pub bm25_weight: f64,
    /// Vector blend weight (default 0.3).
    pub vector_weight: f64,
    /// Maximum hits to return.
    pub limit: usize,
}

impl RetrievalQuery {
    /// A text-only query with the default 0.7/0.3 blend.
    pub fn new(text: &str) -> Self {
        RetrievalQuery {
            text: text.to_string(),
            uuid: None,
            app: None,
            doc_type: None,
            index: None,
            action_kind: None,
            time_from_ms: None,
            time_to_ms: None,
            include_private: false,
            vector: None,
            bm25_weight: 0.7,
            vector_weight: 0.3,
            limit: 10,
        }
    }
}

/// One retrieval hit: the blended score, both modality scores, and an
/// excerpt of the live text the caller follows back through normal
/// read paths (this layer never stores a second full copy beyond the
/// indexed fields themselves).
#[derive(Debug, Clone, PartialEq)]
pub struct RetrievalHit {
    /// Index document id.
    pub doc_id: DocId,
    /// House uuid from metadata.
    pub uuid: String,
    /// Blended normalized score.
    pub score: f64,
    /// Raw BM25 score when the text modality matched.
    pub bm25: Option<f64>,
    /// Exact cosine when the vector modality matched.
    pub vector: Option<f64>,
    /// Excerpt around the first matching term (or the field head).
    pub excerpt: String,
}

/// Hybrid BM25 + quantized-vector retrieval over metadata-filtered
/// documents (the Guide/voice lookup shape, slice 11 part 1).
#[derive(Debug, Default)]
pub struct RetrievalIndex {
    fts: FtsIndex,
    vectors: VectorIndex,
    meta: BTreeMap<DocId, DocMeta>,
}

impl RetrievalIndex {
    /// An empty retrieval index.
    pub fn new() -> Self {
        RetrievalIndex::default()
    }

    /// Indexed documents.
    pub fn len(&self) -> usize {
        self.meta.len()
    }

    /// Whether the index is empty.
    pub fn is_empty(&self) -> bool {
        self.meta.is_empty()
    }

    /// Insert or replace a document with metadata, fields and an
    /// optional dense vector.
    pub fn add(
        &mut self,
        doc_id: DocId,
        meta: DocMeta,
        fields: &[&str],
        vector: Option<&[f32]>,
    ) {
        self.fts.add_document(doc_id, fields);
        match vector {
            Some(values) => self.vectors.add(doc_id, values),
            None => {
                self.vectors.remove(doc_id);
            }
        }
        self.meta.insert(doc_id, meta);
    }

    /// Remove a document from every modality.
    pub fn remove(&mut self, doc_id: DocId) -> bool {
        self.fts.remove_document(doc_id);
        self.vectors.remove(doc_id);
        self.meta.remove(&doc_id).is_some()
    }

    fn passes_filters(&self, doc_id: DocId, query: &RetrievalQuery) -> bool {
        let Some(meta) = self.meta.get(&doc_id) else {
            return false;
        };
        match meta.visibility {
            Visibility::Sealed | Visibility::Tombstoned => return false,
            Visibility::Private if !query.include_private => return false,
            _ => {}
        }
        if let Some(uuid) = &query.uuid {
            if &meta.uuid != uuid {
                return false;
            }
        }
        if let Some(app) = &query.app {
            if &meta.app != app {
                return false;
            }
        }
        if let Some(doc_type) = &query.doc_type {
            if &meta.doc_type != doc_type {
                return false;
            }
        }
        if let Some(index) = &query.index {
            if &meta.index != index {
                return false;
            }
        }
        if let Some(action_kind) = &query.action_kind {
            if &meta.action_kind != action_kind {
                return false;
            }
        }
        if let Some(from) = query.time_from_ms {
            if meta.time_ms < from {
                return false;
            }
        }
        if let Some(to) = query.time_to_ms {
            if meta.time_ms > to {
                return false;
            }
        }
        true
    }

    fn excerpt_for(&self, doc_id: DocId, terms: &[String]) -> String {
        let Some(fields) = self.fts.documents.get(&doc_id) else {
            return String::new();
        };
        for field in fields {
            let lowered = field.to_lowercase();
            for term in terms {
                if let Some(byte_pos) = lowered.find(term.as_str()) {
                    let chars: Vec<char> = field.chars().collect();
                    let char_pos = field[..byte_pos].chars().count();
                    let start = char_pos.saturating_sub(40);
                    let end = (char_pos + 100).min(chars.len());
                    let mut excerpt: String = chars[start..end].iter().collect();
                    if start > 0 {
                        excerpt.insert(0, '…');
                    }
                    if end < chars.len() {
                        excerpt.push('…');
                    }
                    return excerpt;
                }
            }
        }
        fields.first().map(|field| field.chars().take(120).collect()).unwrap_or_default()
    }

    /// Run a hybrid retrieval query. Candidates come from whichever
    /// modalities are present (text BM25 and/or vector cosine); scores
    /// are max-normalized per modality and blended by the query weights.
    /// BM25 scores for the query's positive terms over the matching docs,
    /// precomputing the corpus average length, per-term IDF and document term
    /// frequencies once per query instead of rescanning postings per candidate
    /// (`FtsIndex::bm25` recomputes `term_docs` and the posting scan for every
    /// candidate). Scores match `FtsIndex::search` exactly.
    fn fast_bm25_scores(&self, query_str: &str) -> Result<BTreeMap<DocId, f64>, FtsError> {
        let parsed = parse_query(query_str)?;
        let docs = self.fts.matching_docs(&parsed);
        let mut terms = Vec::new();
        FtsIndex::collect_terms(&parsed, true, &mut terms);
        let total_docs = self.fts.documents.len() as f64;
        let mut out: BTreeMap<DocId, f64> = BTreeMap::new();
        if total_docs == 0.0 {
            return Ok(out);
        }
        let total_len: usize = self.fts.doc_lengths.values().sum();
        let avgdl = (total_len as f64 / total_docs).max(1.0);
        struct TermStats {
            idf: f64,
            tfs: std::collections::HashMap<DocId, usize>,
        }
        let stats: Vec<TermStats> = terms
            .iter()
            .filter_map(|term| {
                let list = self.fts.postings.get(term)?;
                let mut tfs: std::collections::HashMap<DocId, usize> = std::collections::HashMap::new();
                for posting in list {
                    *tfs.entry(posting.doc_id).or_insert(0) += 1;
                }
                if tfs.is_empty() {
                    return None;
                }
                let docs_with_term = tfs.len() as f64;
                let idf = sqlite_idf(total_docs, docs_with_term);
                Some(TermStats { idf, tfs })
            })
            .collect();
        for doc_id in docs {
            let doc_len = *self.fts.doc_lengths.get(&doc_id).unwrap_or(&0) as f64;
            let mut score = 0.0;
            for st in &stats {
                let Some(&freq) = st.tfs.get(&doc_id) else {
                    continue;
                };
                let freq = freq as f64;
                let denom = freq + BM25_K1 * (1.0 - BM25_B + BM25_B * doc_len / avgdl);
                score += st.idf * (freq * (BM25_K1 + 1.0)) / denom;
            }
            out.insert(doc_id, score);
        }
        Ok(out)
    }

    pub fn search(&self, query: &RetrievalQuery) -> Result<Vec<RetrievalHit>, FtsError> {
        let bm25_scores: BTreeMap<DocId, f64> = if query.text.trim().is_empty() {
            BTreeMap::new()
        } else {
            self.fast_bm25_scores(&query.text)?
        };
        let mut vector_scores: BTreeMap<DocId, f64> = BTreeMap::new();
        if let Some(vector) = &query.vector {
            for hit in self.vectors.search(vector, usize::MAX / 4) {
                vector_scores.insert(hit.doc_id, hit.score);
            }
        }
        let mut candidates: BTreeSet<DocId> = BTreeSet::new();
        candidates.extend(bm25_scores.keys().copied());
        candidates.extend(vector_scores.keys().copied());
        if query.text.trim().is_empty() && query.vector.is_none() {
            candidates = self.meta.keys().copied().collect();
        }
        let bm25_max = bm25_scores.values().copied().fold(0.0f64, f64::max);
        let vector_max = vector_scores.values().copied().fold(0.0f64, f64::max);
        let terms = tokenize(&query.text);
        // Score and filter first; build the ranked hits (uuid clone + excerpt)
        // only for the returned top `limit`, not for every candidate.
        let mut ranked: Vec<(DocId, f64, Option<f64>, Option<f64>)> = Vec::new();
        for doc_id in candidates {
            if !self.passes_filters(doc_id, query) {
                continue;
            }
            let bm25 = bm25_scores.get(&doc_id).copied();
            let vector = vector_scores.get(&doc_id).copied();
            let normalized = |score: Option<f64>, max: f64| match score {
                Some(value) if max > 0.0 => value / max,
                _ => 0.0,
            };
            let score = query.bm25_weight * normalized(bm25, bm25_max)
                + query.vector_weight * normalized(vector, vector_max);
            ranked.push((doc_id, score, bm25, vector));
        }
        ranked.sort_by(|a, b| {
            b.1.partial_cmp(&a.1)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then(a.0.cmp(&b.0))
        });
        ranked.truncate(query.limit.max(1));
        let mut hits = Vec::with_capacity(ranked.len());
        for (doc_id, score, bm25, vector) in ranked {
            let Some(meta) = self.meta.get(&doc_id) else {
                continue;
            };
            hits.push(RetrievalHit {
                doc_id,
                uuid: meta.uuid.clone(),
                score,
                bm25,
                vector,
                excerpt: self.excerpt_for(doc_id, &terms),
            });
        }
        Ok(hits)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Lcg(u64);

    impl Lcg {
        fn next_f32(&mut self) -> f32 {
            self.0 = self
                .0
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            let unit = ((self.0 >> 40) as f32) / ((1u32 << 24) as f32);
            unit * 2.0 - 1.0
        }
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-fts");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn tokenizer_unicode61_folds_case_and_splits() {
        // SQLite's unicode61 tokenizer treats `_` and `-` as separators too
        // (job 00001245 bm25 parity).
        assert_eq!(
            tokenize("The Café's Über-Cool_2 FILE—9"),
            vec!["the", "café", "s", "über", "cool", "2", "file", "9"]
        );
        assert!(tokenize("… — …").is_empty());
    }

    #[test]
    fn bm25_ranks_the_relevant_document_first() {
        let mut index = FtsIndex::new();
        index.add_text(1, "the quick brown fox jumps over the lazy dog");
        index.add_text(2, "quick quick quick hare");
        index.add_text(3, "a completely unrelated sentence about taxes");
        let hits = index.search("quick", 10).unwrap();
        assert_eq!(hits.len(), 2);
        assert_eq!(hits[0].doc_id, 2, "repeated term in a short doc wins BM25");
        assert!(hits[0].score > hits[1].score);
        assert_eq!(hits[1].doc_id, 1);
    }

    #[test]
    fn phrase_requires_consecutive_tokens_in_one_field() {
        let mut index = FtsIndex::new();
        index.add_document(1, &["new york city", "big apple"]);
        index.add_document(2, &["new", "york city"]);
        index.add_document(3, &["york new city"]);
        let hits = index.search("\"new york\"", 10).unwrap();
        let ids: Vec<DocId> = hits.iter().map(|h| h.doc_id).collect();
        assert_eq!(ids, vec![1], "phrase spans neither fields nor word order");
    }

    #[test]
    fn boolean_and_or_not_and_prefix() {
        let mut index = FtsIndex::new();
        index.add_text(1, "alpha beta gamma");
        index.add_text(2, "alpha delta");
        index.add_text(3, "beta alphabet soup");
        let ids = |q: &str| {
            index
                .search(q, 10)
                .unwrap()
                .iter()
                .map(|h| h.doc_id)
                .collect::<BTreeSet<_>>()
        };
        assert_eq!(ids("alpha beta"), BTreeSet::from([1])); // juxtaposition = AND
        assert_eq!(ids("alpha OR delta"), BTreeSet::from([1, 2]));
        assert_eq!(ids("alpha NOT beta"), BTreeSet::from([2]));
        assert_eq!(ids("alph*"), BTreeSet::from([1, 2, 3])); // alpha + alphabet
        assert_eq!(ids("alpha NOT gamma"), BTreeSet::from([2]));
    }

    #[test]
    fn replace_and_delete_retire_postings_optimize_rebuilds() {
        let mut index = FtsIndex::new();
        index.add_text(1, "shared first version");
        index.add_text(1, "shared second version");
        index.add_text(2, "shared other doc");
        assert!(index.search("first", 10).unwrap().is_empty());
        assert_eq!(index.search("second", 10).unwrap().len(), 1);
        index.optimize();
        assert_eq!(index.search("shared", 10).unwrap().len(), 2);
        assert!(index.remove_document(1));
        assert!(!index.remove_document(1));
        let hits = index.search("second", 10).unwrap();
        assert!(hits.is_empty());
        assert_eq!(index.document_count(), 1);
    }

    #[test]
    fn bad_queries_are_refused_with_stable_codes() {
        let mut index = FtsIndex::new();
        index.add_text(1, "hello world");
        assert_eq!(index.search("", 5).unwrap_err().code(), "FTS_EMPTY_TERM");
        assert_eq!(
            index.search("\"unterminated", 5).unwrap_err().code(),
            "FTS_PARSE"
        );
        assert!(matches!(
            index.search("hello AND", 5),
            Err(FtsError::Parse(_))
        ));
    }

    #[test]
    fn quantization_round_trips_within_one_step() {
        let vector = vec![-1.0f32, 0.25, 0.5, 3.75, 42.0];
        let quantized = QuantizedVector::quantize(&vector);
        assert_eq!(quantized.codes.len(), vector.len());
        assert_eq!(quantized.encoded_len(), vector.len() + 8);
        for (original, approx) in vector.iter().zip(quantized.dequantize().iter()) {
            assert!(
                (original - approx).abs() <= quantized.step * 0.51 + 1e-6,
                "{original} vs {approx}"
            );
        }
        let constant = QuantizedVector::quantize(&[2.0, 2.0]);
        assert_eq!(constant.dequantize(), vec![2.0, 2.0]);
    }

    #[test]
    fn vector_search_reranks_to_the_exact_nearest() {
        let mut index = VectorIndex::new();
        index.add(1, &[1.0, 0.0, 0.0]);
        index.add(2, &[0.0, 1.0, 0.0]);
        index.add(3, &[0.71, 0.71, 0.0]);
        let hits = index.search(&[0.9, 0.1, 0.0], 2);
        assert_eq!(hits[0].doc_id, 1);
        assert!(
            hits[0].score > 0.98,
            "exact cosine after rerank: {}",
            hits[0].score
        );
        assert_eq!(index.len(), 3);
        assert!(index.remove(1));
        assert_eq!(index.search(&[0.9, 0.1, 0.0], 1)[0].doc_id, 3);
    }

    #[test]
    fn cosine_handles_zero_and_mismatched() {
        assert_eq!(cosine(&[0.0, 0.0], &[1.0, 2.0]), 0.0);
        assert_eq!(cosine(&[1.0], &[1.0, 2.0]), 0.0);
        assert!((cosine(&[1.0, 0.0], &[1.0, 0.0]) - 1.0).abs() < 1e-12);
        assert!((cosine(&[1.0, 0.0], &[0.0, 1.0])).abs() < 1e-12);
    }

    #[test]
    fn simd_cosine_matches_scalar_on_many_lengths() {
        let mut rng = Lcg(0x9e3779b97f4a7c15);
        for &n in &[1usize, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33, 64, 100, 257] {
            let a: Vec<f32> = (0..n).map(|_| rng.next_f32()).collect();
            let b: Vec<f32> = (0..n).map(|_| rng.next_f32()).collect();
            let scalar = cosine(&a, &b);
            let simd = simd::cosine(&a, &b);
            assert!(
                (scalar - simd).abs() < 1e-4,
                "len {n}: scalar {scalar} vs simd {simd} ({})",
                simd::backend()
            );
        }
        assert!(matches!(simd::backend(), "avx2+fma" | "scalar"));
    }

    #[test]
    fn simd_cosine_handles_zero_and_mismatched() {
        assert_eq!(simd::cosine(&[0.0, 0.0], &[1.0, 2.0]), 0.0);
        assert_eq!(simd::cosine(&[1.0], &[1.0, 2.0]), 0.0);
        assert_eq!(simd::cosine(&[], &[]), 0.0);
        assert!((simd::cosine(&[1.0, 0.0], &[1.0, 0.0]) - 1.0).abs() < 1e-12);
        assert!((simd::cosine(&[1.0, 0.0], &[0.0, 1.0])).abs() < 1e-12);
    }

    #[test]
    fn vector_search_uses_simd_and_matches_scalar_ranking() {
        let mut rng = Lcg(0x2545f4914f6cdd1d);
        let mut index = VectorIndex::new();
        let mut originals: Vec<(DocId, Vec<f32>)> = Vec::new();
        for doc in 1..=40u64 {
            let vector: Vec<f32> = (0..24).map(|_| rng.next_f32()).collect();
            index.add(doc, &vector);
            originals.push((doc, vector));
        }
        let query: Vec<f32> = (0..24).map(|_| rng.next_f32()).collect();
        // limit * RERANK_OVERSAMPLE covers every doc (10 * 4 >= 40), so the
        // shortlist is the whole index and the exact rerank is the scalar
        // top-10 over the same originals.
        let hits = index.search(&query, 10);
        let mut expected: Vec<(DocId, f64)> = originals
            .iter()
            .map(|(doc, vector)| (*doc, cosine(&query, vector)))
            .collect();
        expected.sort_by(|a, b| {
            b.1.partial_cmp(&a.1)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then(a.0.cmp(&b.0))
        });
        let expected_ids: Vec<DocId> = expected.iter().take(10).map(|(id, _)| *id).collect();
        let got_ids: Vec<DocId> = hits.iter().map(|h| h.doc_id).collect();
        assert_eq!(got_ids, expected_ids, "backend {}", simd::backend());
        for (hit, (_, score)) in hits.iter().zip(expected.iter()) {
            assert!(
                (hit.score - score).abs() < 1e-4,
                "doc {}: {} vs {}",
                hit.doc_id, hit.score, score
            );
        }
    }

    #[test]
    fn quantized_vector_bytes_round_trip() {
        let vector = vec![-1.5f32, 0.25, 0.5, 3.75, 42.0];
        let quantized = QuantizedVector::quantize(&vector);
        let bytes = quantized.to_bytes();
        assert_eq!(bytes.len(), quantized.encoded_len());
        let decoded = QuantizedVector::from_bytes(&bytes).expect("decodes");
        assert_eq!(decoded, quantized);
        assert!(QuantizedVector::from_bytes(&bytes[..7]).is_none());
        let constant = QuantizedVector::quantize(&[2.0, 2.0]);
        assert_eq!(
            QuantizedVector::from_bytes(&constant.to_bytes()),
            Some(constant)
        );
    }

    #[test]
    fn vector_index_serialize_round_trips_compact_codes() {
        let mut rng = Lcg(0x51ed270b9b1a7c15);
        let mut index = VectorIndex::new();
        for doc in 1..=20u64 {
            let vector: Vec<f32> = (0..128).map(|_| rng.next_f32()).collect();
            index.add(doc, &vector);
        }
        let bytes = index.serialize();
        assert_eq!(bytes.len(), index.encoded_size());
        // Codes-only int8 segment is well under the f32 originals.
        assert!(
            index.encoded_size() * 3 < index.f32_size(),
            "encoded {} vs f32 {}",
            index.encoded_size(),
            index.f32_size()
        );
        let restored = VectorIndex::deserialize(&bytes).expect("round trip");
        assert_eq!(restored.len(), index.len());
        for doc in 1..=20u64 {
            assert_eq!(
                restored.quantized.get(&doc),
                index.quantized.get(&doc),
                "doc {doc} codes round trip"
            );
        }
        let query: Vec<f32> = (0..128).map(|_| rng.next_f32()).collect();
        let before = index.search(&query, 5);
        let after = restored.search(&query, 5);
        assert_eq!(after.len(), before.len());
        assert_eq!(after[0].doc_id, before[0].doc_id);
        for (a, b) in before.iter().zip(after.iter()) {
            assert!(
                (a.score - b.score).abs() < 0.05,
                "doc {}: {} vs {}",
                a.doc_id, a.score, b.score
            );
        }
    }

    #[test]
    fn vector_index_deserialize_refuses_bad_segments() {
        let mut index = VectorIndex::new();
        index.add(1, &[1.0, 0.0, 0.0]);
        let bytes = index.serialize();
        assert!(matches!(
            VectorIndex::deserialize(b"short"),
            Err(FtsError::CorruptSegment(_))
        ));
        let mut bad = bytes.clone();
        bad[0] = b'X';
        assert!(matches!(
            VectorIndex::deserialize(&bad),
            Err(FtsError::CorruptSegment(_))
        ));
        assert!(matches!(
            VectorIndex::deserialize(&bytes[..bytes.len() - 1]),
            Err(FtsError::CorruptSegment(_))
        ));
        let mut trailing = bytes.clone();
        trailing.push(0);
        assert!(matches!(
            VectorIndex::deserialize(&trailing),
            Err(FtsError::CorruptSegment(_))
        ));
    }

    #[test]
    fn out_of_order_adds_keep_postings_sorted_and_single_term_phrases_match() {
        let mut index = FtsIndex::new();
        index.add_document(7, &["the quick brown fox", "jumps over"]);
        index.add_document(3, &["quick quick hare", "the fox"]);
        let quick = index.postings.get("quick").unwrap();
        assert!(
            quick.windows(2).all(|pair| pair[0] <= pair[1]),
            "add_document keeps each term's postings sorted even for out-of-order docs"
        );
        let phrase = index.search("\"quick brown\"", 10).unwrap();
        assert_eq!(phrase.iter().map(|hit| hit.doc_id).collect::<Vec<_>>(), vec![7]);
        let single = index.search("\"hare\"", 10).unwrap();
        assert_eq!(single.iter().map(|hit| hit.doc_id).collect::<Vec<_>>(), vec![3]);
    }

    #[test]
    fn bm25_precomputed_matches_the_reference_formula_and_block_max_order() {
        let mut index = FtsIndex::new();
        index.add_document(1, &["alpha beta beta", "gamma"]);
        index.add_document(2, &["beta", "alpha"]);
        index.add_document(3, &["gamma delta"]);
        let terms = vec!["alpha".to_string(), "beta".to_string()];
        let avgdl = index.average_doc_length();
        let precomputed = index.bm25_terms(&terms);
        for doc in [1u64, 2, 3] {
            let doc_len = index.doc_lengths[&doc] as f64;
            let mut expected = 0.0;
            for term in &terms {
                let list = index.postings.get(term).unwrap();
                let from = list.partition_point(|p| p.doc_id < doc);
                let until = list.partition_point(|p| p.doc_id <= doc);
                let freq = (until - from) as f64;
                if freq == 0.0 {
                    continue;
                }
                let docs_with = FtsIndex::term_doc_count(list) as f64;
                let idf = sqlite_idf(3.0, docs_with);
                let denom = freq + BM25_K1 * (1.0 - BM25_B + BM25_B * doc_len / avgdl.max(1.0));
                expected += idf * (freq * (BM25_K1 + 1.0)) / denom;
            }
            let got = index.bm25_precomputed(doc, avgdl, &precomputed);
            assert!((got - expected).abs() < 1e-12, "doc {doc}: {got} vs {expected}");
        }
        let hits = index.search("alpha beta", 10).unwrap();
        let (blocked, _) = index.search_block_max("alpha beta", 10).unwrap();
        assert_eq!(hits, blocked, "search and block-max BM25 agree");
    }

    #[test]
    fn sqlite_fts5_bm25_scores_and_order_match_sqlite() {
        // Reference values from sqlite3 3.46.1 FTS5 (Perl DBD::SQLite) for the same
        // rows: CREATE VIRTUAL TABLE g USING fts5(a,b) ... ORDER BY bm25(g), rowid.
        // Pins the SQLite idf (ln((N-n+0.5)/(n+0.5)), 1e-6 floor), the aggregated
        // term frequency across columns, the row length across columns and the
        // negative-is-better direction (job 00001245).
        let mut index = FtsIndex::new();
        index.add_document(1, &["rare one one", "other"]);
        index.add_document(2, &["common rare", ""]);
        index.add_document(3, &["common common", "common"]);
        index.add_document(4, &["common filler filler", ""]);
        index.add_document(5, &["common", "common filler"]);
        let cases: Vec<(&str, Vec<(u64, f64)>)> = vec![
            ("rare", vec![(2, 0.389599431877), (1, 0.296095568227)]),
            ("one", vec![(1, 1.381112591468)]),
            ("rare one", vec![(1, 1.677208159695)]),
            (
                "common",
                vec![
                    (3, 0.000001571429),
                    (5, 0.000001375),
                    (2, 0.000001157895),
                    (4, 0.000001),
                ],
            ),
            ("filler", vec![(4, 0.462649325354), (5, 0.336472236621)]),
        ];
        for (query, expected) in cases {
            let hits = index.search(query, 10).unwrap();
            assert_eq!(hits.len(), expected.len(), "hits for {query}");
            for (hit, (doc, want)) in hits.iter().zip(expected.iter()) {
                assert_eq!(hit.doc_id, *doc, "rank order for {query}");
                assert!(
                    (hit.score - want).abs() < 1e-9,
                    "bm25 for {query} doc {doc}: {} vs {want}",
                    hit.score
                );
            }
            let (blocked, _) = index.search_block_max(query, 10).unwrap();
            assert_eq!(hits, blocked, "block-max parity for {query}");
        }
    }

    #[test]
    fn segment_round_trip_preserves_search_results() {
        let mut index = FtsIndex::new();
        index.add_document(7, &["the quick brown fox", "jumps over"]);
        index.add_document(3, &["quick quick hare", "the fox"]);
        index.add_text(9, "an unrelated tax report");
        let postings_before = index.posting_count();
        assert!(postings_before > 10);
        let bytes = index.serialize();
        let restored = FtsIndex::deserialize(&bytes).unwrap();
        assert_eq!(restored.document_count(), 3);
        assert_eq!(restored.posting_count(), postings_before);
        for query in ["quick", "\"quick brown\"", "fox OR hare", "quick NOT hare"] {
            let before: Vec<(DocId, i64)> = index
                .search(query, 10)
                .unwrap()
                .iter()
                .map(|h| (h.doc_id, (h.score * 1e9) as i64))
                .collect();
            let after: Vec<(DocId, i64)> = restored
                .search(query, 10)
                .unwrap()
                .iter()
                .map(|h| (h.doc_id, (h.score * 1e9) as i64))
                .collect();
            assert_eq!(before, after, "query {query}");
        }
    }

    #[test]
    fn segment_delta_postings_beat_naive_encoding() {
        let mut index = FtsIndex::new();
        let mut raw_text_bytes = 0usize;
        for doc in 0..200u64 {
            let text = format!("the quick brown fox doc{doc} jumps over the lazy dog {doc}");
            raw_text_bytes += text.len();
            index.add_text(doc, &text);
        }
        let segment = index.serialize();
        // Naive postings would cost 24 bytes each (3 x u64); the delta
        // section must keep the whole segment below raw text + naive.
        let naive_postings = index.posting_count() * 24;
        assert!(
            segment.len() < raw_text_bytes + naive_postings,
            "segment {} vs raw {} + naive {}",
            segment.len(),
            raw_text_bytes,
            naive_postings
        );
        // The delta-varint posting payload is far below the naive
        // 24-bytes-per-posting encoding the segment replaces.
        assert!(segment.len() < raw_text_bytes + naive_postings / 2);
    }

    #[test]
    fn block_max_bm25_matches_search_and_prunes() {
        let mut index = FtsIndex::new();
        // A corpus where rare terms repeat heavily and common terms are spread
        // over many documents, so the top-k threshold lets blocks be skipped.
        for doc in 1..=80u64 {
            let mut text = String::from("common filler words here");
            if doc % 5 == 0 {
                text.push_str(" alpha alpha alpha");
            }
            if doc % 7 == 0 {
                text.push_str(" beta beta");
            }
            if doc % 11 == 0 {
                text.push_str(" gamma");
            }
            if doc % 13 == 0 {
                text.push_str(" delta alpha");
            }
            index.add_text(doc, &text);
        }
        let blocks = index.block_max("alpha");
        assert!(!blocks.is_empty(), "alpha has block summaries");
        assert!(blocks.windows(2).all(|w| w[0].last_doc <= w[1].last_doc));
        let tfs = index.term_doc_tfs("alpha");
        for block in &blocks {
            let in_block: Vec<usize> = tfs
                .iter()
                .filter(|(doc, _)| *doc <= block.last_doc)
                .map(|(_, tf)| *tf)
                .collect();
            let max_seen = tfs
                .iter()
                .filter(|(doc, _)| {
                    let prev = blocks
                        .iter()
                        .take_while(|b| b.last_doc < block.last_doc)
                        .last()
                        .map(|b| b.last_doc)
                        .unwrap_or(0);
                    *doc > prev && *doc <= block.last_doc
                })
                .map(|(_, tf)| *tf)
                .max()
                .unwrap_or(0);
            assert!(block.max_tf >= max_seen, "block max is an upper bound");
            assert!(!in_block.is_empty());
        }
        let mut total_pruned = 0usize;
        for query in [
            "alpha", "alpha beta", "alpha OR gamma", "alpha AND common",
            "alpha NOT beta", "delta alpha", "common",
        ] {
            for limit in [1usize, 3, 10] {
                let want = index.search(query, limit).unwrap();
                let (got, pruned) = index.search_block_max(query, limit).unwrap();
                assert_eq!(got, want, "block-max hits match search for {query:?} limit {limit}");
                total_pruned += pruned;
            }
        }
        assert!(total_pruned > 0, "block-max pruning skipped candidates ({total_pruned})");
        // The same parity holds after a persisted segment round trip.
        let bytes = index.serialize();
        let reloaded = FtsIndex::deserialize(&bytes).unwrap();
        for query in ["alpha", "alpha beta", "alpha OR gamma"] {
            let want = reloaded.search(query, 3).unwrap();
            let (got, _) = reloaded.search_block_max(query, 3).unwrap();
            assert_eq!(got, want, "reloaded block-max hits match for {query:?}");
        }
    }

    #[test]
    fn segment_corruption_is_refused() {
        let mut index = FtsIndex::new();
        index.add_text(1, "hello brave new world");
        let bytes = index.serialize();
        assert_eq!(
            FtsIndex::deserialize(&bytes[..20]).unwrap_err().code(),
            "FTS_CORRUPT_SEGMENT"
        );
        let mut tampered = bytes.clone();
        let last = tampered.len() - 1;
        tampered[last] ^= 0xff;
        // Tampering may still parse but must fail the cross-check, or be
        // out of range; either way it is refused as corrupt.
        match FtsIndex::deserialize(&tampered) {
            Err(FtsError::CorruptSegment(_)) => {}
            Ok(_) => panic!("tampered segment must not deserialize"),
            Err(other) => panic!("expected corrupt-segment error, got {other:?}"),
        }
        assert_eq!(
            FtsIndex::deserialize(b"not a segment").unwrap_err().code(),
            "FTS_CORRUPT_SEGMENT"
        );
    }

    fn meta(uuid: &str, app: &str, doc_type: &str, time_ms: i64, visibility: Visibility) -> DocMeta {
        DocMeta {
            uuid: uuid.to_string(),
            app: app.to_string(),
            doc_type: doc_type.to_string(),
            index: String::new(),
            action_kind: String::new(),
            time_ms,
            visibility,
        }
    }

    fn retrieval_index() -> RetrievalIndex {
        let mut index = RetrievalIndex::new();
        index.add(
            1,
            meta("u-1", "notes", "note", 1_700_000_000_000, Visibility::House),
            &["the garden gate hinges squeak in the wind"],
            Some(&[1.0, 0.0]),
        );
        index.add(
            2,
            meta("u-2", "notes", "note", 1_700_100_000_000, Visibility::House),
            &["garden of forking paths and the stone gate"],
            Some(&[0.0, 1.0]),
        );
        index.add(
            3,
            meta("u-3", "appointments", "appt", 1_700_200_000_000, Visibility::Private),
            &["garden appointment at the gate house"],
            Some(&[1.0, 0.0]),
        );
        index.add(
            4,
            meta("u-4", "notes", "note", 1_700_300_000_000, Visibility::Sealed),
            &["garden gate sealed record"],
            Some(&[1.0, 0.0]),
        );
        index.add(
            5,
            meta("u-5", "notes", "note", 1_700_400_000_000, Visibility::Tombstoned),
            &["garden gate deleted record"],
            Some(&[1.0, 0.0]),
        );
        index
    }

    #[test]
    fn retrieval_text_bm25_with_visibility_exclusions() {
        let index = retrieval_index();
        let hits = index.search(&RetrievalQuery::new("garden gate")).unwrap();
        let ids: Vec<DocId> = hits.iter().map(|h| h.doc_id).collect();
        assert_eq!(ids, vec![1, 2], "private/sealed/tombstoned excluded by default");
        assert!(hits[0].bm25.is_some());
        assert!(hits[0].excerpt.to_lowercase().contains("garden gate"));
        assert_eq!(hits[0].uuid, "u-1");

        let mut with_private = RetrievalQuery::new("garden gate");
        with_private.include_private = true;
        let hits = index.search(&with_private).unwrap();
        let ids: Vec<DocId> = hits.iter().map(|h| h.doc_id).collect();
        assert!(ids.contains(&3), "private included on request");
        assert!(!ids.contains(&4) && !ids.contains(&5), "sealed/tombstoned never return");
    }

    #[test]
    fn retrieval_structured_filters() {
        let index = retrieval_index();
        let mut by_app = RetrievalQuery::new("garden");
        by_app.app = Some("appointments".to_string());
        by_app.include_private = true;
        let hits = index.search(&by_app).unwrap();
        assert_eq!(hits.iter().map(|h| h.doc_id).collect::<Vec<_>>(), vec![3]);

        let mut by_time = RetrievalQuery::new("garden");
        by_time.time_from_ms = Some(1_700_050_000_000);
        by_time.time_to_ms = Some(1_700_150_000_000);
        let hits = index.search(&by_time).unwrap();
        assert_eq!(hits.iter().map(|h| h.doc_id).collect::<Vec<_>>(), vec![2]);

        let mut by_uuid = RetrievalQuery::new("");
        by_uuid.uuid = Some("u-2".to_string());
        let hits = index.search(&by_uuid).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].uuid, "u-2");
    }

    #[test]
    fn retrieval_index_filter_applies_before_rank_limit_and_matches_fts_bm25() {
        let mut index = RetrievalIndex::new();
        let mut code_meta = meta("u-code", "code", "source", 1, Visibility::House);
        code_meta.index = "code".to_string();
        let mut mem_meta = meta("u-mem", "notes", "note", 2, Visibility::House);
        mem_meta.index = "memory".to_string();
        mem_meta.action_kind = "read".to_string();
        index.add(1, code_meta, &["garden gate garden gate"], None);
        index.add(2, mem_meta, &["garden gate path"], None);

        let all = index.search(&RetrievalQuery::new("garden gate")).unwrap();
        assert_eq!(all[0].doc_id, 1, "the code doc wins unfiltered BM25");

        // The index filter runs in the candidate filter, so a limit of 1 with
        // index = memory yields the memory doc instead of an empty page from
        // truncating the unfiltered top-1 first.
        let mut by_index = RetrievalQuery::new("garden gate");
        by_index.index = Some("memory".to_string());
        by_index.limit = 1;
        let hits = index.search(&by_index).unwrap();
        assert_eq!(hits.iter().map(|h| h.doc_id).collect::<Vec<_>>(), vec![2]);
        assert!(hits[0].excerpt.to_lowercase().contains("garden"));

        let mut by_action = RetrievalQuery::new("garden");
        by_action.action_kind = Some("read".to_string());
        assert_eq!(
            index.search(&by_action).unwrap().iter().map(|h| h.doc_id).collect::<Vec<_>>(),
            vec![2]
        );

        // The precomputed BM25 matches FtsIndex::search's score exactly.
        let fts_hits = index.fts.search("garden gate", 10).unwrap();
        let fts_score = fts_hits.iter().find(|h| h.doc_id == 1).unwrap().score;
        let hit = all.iter().find(|h| h.doc_id == 1).unwrap();
        assert!((hit.bm25.unwrap() - fts_score).abs() < 1e-12);
    }

    #[test]
    fn retrieval_hybrid_blend_ranks_both_modalities() {
        let index = retrieval_index();
        // Vector points at docs 1/3/4/5 (private/sealed filtered to 1);
        // text points at 1/2. Doc 1 must win the blend.
        let mut query = RetrievalQuery::new("garden");
        query.vector = Some(vec![1.0, 0.0]);
        query.limit = 10;
        let hits = index.search(&query).unwrap();
        assert_eq!(hits[0].doc_id, 1);
        assert!(hits[0].vector.is_some());
        assert!(hits[0].score > hits[1].score);

        // Vector-only query (no text) still ranks and filters.
        let mut vector_only = RetrievalQuery::new("");
        vector_only.vector = Some(vec![0.0, 1.0]);
        let hits = index.search(&vector_only).unwrap();
        assert_eq!(hits[0].doc_id, 2);
        assert!(hits[0].bm25.is_none());
    }

    #[test]
    fn retrieval_remove_and_limit() {
        let mut index = retrieval_index();
        assert!(index.remove(1));
        assert!(!index.remove(1));
        let mut query = RetrievalQuery::new("garden gate");
        query.limit = 1;
        let hits = index.search(&query).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].doc_id, 2);
        assert_eq!(index.len(), 4);
    }
}
