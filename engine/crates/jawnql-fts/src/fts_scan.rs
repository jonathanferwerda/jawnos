//! FTS5 virtual-table scan support for the native index (slice 5 gap, job
//! 00001024).
//!
//! SQLite's FTS5 tables (`appointments_fts`, `notes_fts`, `chunk_fts`,
//! `jawncode_index_fts`) are virtual tables: the engine's table scan path
//! cannot read them directly, and `SELECT ... FROM <fts> WHERE <fts> MATCH ?`
//! is lowered to the native [`FtsIndex`] instead. This module is that bridge's
//! data layer:
//!
//! * [`parse_fts5_schema`] reads a `CREATE VIRTUAL TABLE ... USING fts5(...)`
//!   statement from `sqlite_master.sql`, giving the indexed columns and the
//!   `content=` / `content_rowid=` / `tokenize=` options. A statement that is
//!   not an `fts5` virtual table yields `None`.
//! * [`FtsScanIndex::build`] indexes the table's content rows under their
//!   rowid with the same unicode61 tokenizer and per-field positions the
//!   native index uses (the content rows come from the external content table
//!   when `content=` is set, otherwise from the `<name>_content` shadow table;
//!   the caller supplies them, so this crate stays free of SQLite file I/O).
//! * [`FtsScanIndex::scan`] answers the SQLite-ordered query — a bare
//!   `MATCH ... LIMIT n` with no `ORDER BY` returns matching rows in rowid
//!   ascending scan order — while [`FtsScanIndex::ranked`] gives the `bm25(...)`
//!   order. Column projection reads the row's [`FtsScanRow::values`].
//!
//! A row whose field count does not match the FTS5 column list is refused
//! (never truncated), and a query the grammar cannot parse is reported with
//! its own error so the caller can surface `EXEC_UNSUPPORTED` rather than
//! silently return no rows.

use crate::{DocId, FtsIndex};

/// A parsed `CREATE VIRTUAL TABLE ... USING fts5(...)` schema.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Fts5Schema {
    /// The virtual table name (`appointments_fts`, `chunk_fts`, ...).
    pub name: String,
    /// The indexed columns, in declaration order.
    pub columns: Vec<String>,
    /// The external content table (`content='appointments'`), when set.
    pub content: Option<String>,
    /// The content table's rowid column (`content_rowid='rowid'`), when set.
    pub content_rowid: Option<String>,
    /// The tokenizer option (`tokenize='unicode61'`), when set.
    pub tokenize: Option<String>,
}

impl Fts5Schema {
    /// The table whose rows hold the indexed content: the `content=` table
    /// when set, otherwise the FTS5 table itself (whose rows live in the
    /// `<name>_content` shadow table).
    pub fn content_table(&self) -> String {
        match &self.content {
            Some(content) => content.clone(),
            None => self.name.clone(),
        }
    }

    /// The shadow table holding the FTS5 table's own content rows when there
    /// is no external `content=` table (`chunk_fts` -> `chunk_fts_content`).
    pub fn content_shadow_table(&self) -> String {
        format!("{}_content", self.name)
    }

    /// The rowid column name (`rowid` unless `content_rowid=` says otherwise).
    pub fn rowid_column(&self) -> &str {
        self.content_rowid.as_deref().unwrap_or("rowid")
    }

    /// Column index for `column` (case-insensitive), for projecting a value
    /// out of a content row.
    pub fn column_index(&self, column: &str) -> Option<usize> {
        if column.eq_ignore_ascii_case("rowid") {
            return None;
        }
        self.columns
            .iter()
            .position(|name| name.eq_ignore_ascii_case(column))
    }
}

/// One content row of an FTS5 table: its rowid and the indexed column values
/// in [`Fts5Schema::columns`] order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FtsScanRow {
    /// The document rowid (the content row's `rowid` freshly imported, or
    /// the `<name>_content` rowid for a plain FTS5 table).
    pub rowid: DocId,
    /// The indexed field values, in schema column order.
    pub values: Vec<String>,
}

/// Why an FTS5 scan was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FtsScanError {
    /// A content row's field count does not match the FTS5 columns.
    FieldCount {
        /// The offending rowid.
        rowid: DocId,
        /// Columns declared by the schema.
        expected: usize,
        /// Fields supplied by the row.
        found: usize,
    },
    /// The MATCH query could not be parsed.
    Query(String),
}

impl FtsScanError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            FtsScanError::FieldCount { .. } => "FTS_SCAN_FIELD_COUNT",
            FtsScanError::Query(_) => "FTS_SCAN_QUERY",
        }
    }
}

impl std::fmt::Display for FtsScanError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FtsScanError::FieldCount {
                rowid,
                expected,
                found,
            } => write!(
                f,
                "rowid {rowid} has {found} field(s) but the FTS5 table declares {expected}"
            ),
            FtsScanError::Query(message) => write!(f, "FTS5 MATCH query refused: {message}"),
        }
    }
}

impl std::error::Error for FtsScanError {}

/// The native index for one FTS5 virtual table, built from its content rows.
#[derive(Debug)]
pub struct FtsScanIndex {
    schema: Fts5Schema,
    index: FtsIndex,
    rows: Vec<FtsScanRow>,
}

impl FtsScanIndex {
    /// Build the native index from `schema` and its content rows. Rows are
    /// kept in rowid ascending order (the scan order a bare FTS5 `MATCH`
    /// returns) and indexed in that order, so each term's postings stay
    /// sorted for phrase matching; a row whose field count does not match the
    /// schema is refused.
    pub fn build(schema: Fts5Schema, mut rows: Vec<FtsScanRow>) -> Result<Self, FtsScanError> {
        let width = schema.columns.len();
        rows.sort_by_key(|row| row.rowid);
        let mut index = FtsIndex::new();
        for row in &rows {
            if row.values.len() != width {
                return Err(FtsScanError::FieldCount {
                    rowid: row.rowid,
                    expected: width,
                    found: row.values.len(),
                });
            }
            let fields: Vec<&str> = row.values.iter().map(String::as_str).collect();
            index.add_document(row.rowid, &fields);
        }
        Ok(FtsScanIndex { schema, index, rows })
    }

    /// The FTS5 schema the index was built from.
    pub fn schema(&self) -> &Fts5Schema {
        &self.schema
    }

    /// Content rows indexed.
    pub fn len(&self) -> usize {
        self.rows.len()
    }

    /// Whether there are no indexed rows.
    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }

    /// The wrapped native index.
    pub fn index(&self) -> &FtsIndex {
        &self.index
    }

    /// The content row for `rowid`, when indexed.
    pub fn row(&self, rowid: DocId) -> Option<&FtsScanRow> {
        self.rows.iter().find(|row| row.rowid == rowid)
    }

    /// The matching rows in SQLite FTS5 scan order (rowid ascending), limited
    /// to `limit` — what `SELECT ... FROM <fts> WHERE <fts> MATCH ? LIMIT n`
    /// returns without an `ORDER BY`.
    pub fn scan(&self, query: &str, limit: usize) -> Result<Vec<&FtsScanRow>, FtsScanError> {
        if limit == 0 || self.rows.is_empty() {
            return Ok(Vec::new());
        }
        let parsed = crate::parse_query(query)
            .map_err(|error| FtsScanError::Query(format!("{error}")))?;
        // A single-term query (a bare term or a one-token phrase) can walk
        // the term's sorted postings directly and stop at `limit`, without
        // collecting every matching doc id first.
        let simple_term = match &parsed {
            crate::Query::Term(term) => Some(term.as_str()),
            crate::Query::Phrase(phrase) if phrase.len() == 1 => Some(phrase[0].as_str()),
            _ => None,
        };
        if let Some(term) = simple_term {
            let mut out = Vec::new();
            let mut last: Option<DocId> = None;
            if let Some(list) = self.index.postings.get(term) {
                for posting in list {
                    if last == Some(posting.doc_id) {
                        continue;
                    }
                    last = Some(posting.doc_id);
                    if let Ok(idx) =
                        self.rows.binary_search_by_key(&posting.doc_id, |row| row.rowid)
                    {
                        out.push(&self.rows[idx]);
                        if out.len() >= limit {
                            break;
                        }
                    }
                }
            }
            return Ok(out);
        }
        let matched = self.index.matching_docs(&parsed);
        let mut out = Vec::with_capacity(matched.len().min(limit));
        for doc in matched.iter().take(limit) {
            if let Ok(idx) = self.rows.binary_search_by_key(doc, |row| row.rowid) {
                out.push(&self.rows[idx]);
            }
        }
        Ok(out)
    }

    /// The matching rows in BM25 order (highest score first), limited to
    /// `limit` — the `ORDER BY bm25(<fts>)` order.
    pub fn ranked(&self, query: &str, limit: usize) -> Result<Vec<(DocId, f64)>, FtsScanError> {
        if limit == 0 || self.rows.is_empty() {
            return Ok(Vec::new());
        }
        let hits = self
            .index
            .search(query, limit)
            .map_err(|error| FtsScanError::Query(format!("{error}")))?;
        Ok(hits.iter().map(|hit| (hit.doc_id, hit.score)).collect())
    }

    /// Project one column of a matched row: `rowid` yields the row's rowid as
    /// text, a schema column its indexed value; `None` for an unknown column.
    pub fn column_value(&self, row: &FtsScanRow, column: &str) -> Option<String> {
        if column.eq_ignore_ascii_case("rowid") {
            return Some(row.rowid.to_string());
        }
        self.schema
            .column_index(column)
            .and_then(|index| row.values.get(index).cloned())
    }
}

/// Unquote a SQL identifier/string literal: `"x"`, `` `x` ``, `[x]` or `'x'`.
fn unquote(token: &str) -> String {
    let token = token.trim();
    let bytes = token.as_bytes();
    if bytes.len() >= 2 {
        let first = bytes[0] as char;
        let last = bytes[bytes.len() - 1] as char;
        let matches = match first {
            '"' | '\'' | '`' => last == first,
            '[' => last == ']',
            _ => false,
        };
        if matches {
            let inner = &token[1..token.len() - 1];
            return match first {
                '\'' | '"' => inner.replace(&format!("{first}{first}"), &first.to_string()),
                _ => inner.to_string(),
            };
        }
    }
    token.to_string()
}

/// Split `args` at top-level commas, respecting quotes and parentheses.
fn split_top_level(args: &str) -> Vec<String> {
    let mut parts = Vec::new();
    let mut current = String::new();
    let mut depth = 0usize;
    let mut quote: Option<char> = None;
    let mut prev = '\0';
    for ch in args.chars() {
        if let Some(q) = quote {
            current.push(ch);
            if ch == q {
                if prev == q {
                    prev = '\0';
                    continue;
                }
                quote = None;
            }
            prev = ch;
            continue;
        }
        match ch {
            '\'' | '"' | '`' => {
                quote = Some(ch);
                current.push(ch);
            }
            '[' => {
                quote = Some(']');
                current.push(ch);
            }
            '(' => {
                depth += 1;
                current.push(ch);
            }
            ')' => {
                depth = depth.saturating_sub(1);
                current.push(ch);
            }
            ',' if depth == 0 => {
                parts.push(std::mem::take(&mut current));
            }
            _ => current.push(ch),
        }
        prev = ch;
    }
    if !current.trim().is_empty() {
        parts.push(current);
    }
    parts
}

/// Find the keyword `keyword` (ASCII case-insensitive) at a word boundary.
fn find_keyword(haystack: &str, keyword: &str) -> Option<usize> {
    let lower = haystack.to_ascii_lowercase();
    let needle = keyword.to_ascii_lowercase();
    let mut from = 0usize;
    while let Some(offset) = lower[from..].find(&needle) {
        let start = from + offset;
        let end = start + needle.len();
        let before_ok = start == 0
            || !lower.as_bytes()[start - 1].is_ascii_alphanumeric()
                && lower.as_bytes()[start - 1] != b'_';
        let after_ok = end >= lower.len()
            || !lower.as_bytes()[end].is_ascii_alphanumeric() && lower.as_bytes()[end] != b'_';
        if before_ok && after_ok {
            return Some(start);
        }
        from = end;
    }
    None
}

/// Parse a `CREATE VIRTUAL TABLE ... USING fts5(...)` statement; `None` for
/// any other statement (an ordinary table, a view, another virtual module).
pub fn parse_fts5_schema(sql: &str) -> Option<Fts5Schema> {
    let trimmed = sql.trim().trim_end_matches(';').trim();
    let lower = trimmed.to_ascii_lowercase();
    if !lower.starts_with("create virtual table") {
        return None;
    }
    let using_at = find_keyword(trimmed, "using")?;
    let after_using = trimmed[using_at + "using".len()..].trim_start();
    let module_end = after_using
        .find(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .unwrap_or(after_using.len());
    let module = &after_using[..module_end];
    if !module.eq_ignore_ascii_case("fts5") {
        return None;
    }
    let rest = after_using[module_end..].trim_start();
    if !rest.starts_with('(') {
        return None;
    }
    // The table name sits between "table" and "using", after an optional
    // IF NOT EXISTS and schema qualifier.
    let head = &trimmed[..using_at];
    let mut head_rest = head.trim();
    if let Some(at) = find_keyword(head_rest, "table") {
        head_rest = head_rest[at + "table".len()..].trim_start();
    }
    let mut head_lower = head_rest.to_ascii_lowercase();
    if head_lower.starts_with("if not exists") {
        head_rest = head_rest["if not exists".len()..].trim_start();
    }
    let _ = &mut head_lower;
    let name_token = head_rest
        .find(|c: char| c.is_whitespace())
        .map(|end| &head_rest[..end])
        .unwrap_or(head_rest);
    let name = unquote(name_token);
    if name.is_empty() {
        return None;
    }

    // Find the matching closing parenthesis of the module argument list.
    let open_at = rest.find('(')?;
    let mut depth = 0usize;
    let mut quote: Option<char> = None;
    let mut close_at = None;
    let mut prev = '\0';
    for (offset, ch) in rest[open_at..].char_indices() {
        if let Some(q) = quote {
            if ch == q {
                if prev == q {
                    prev = '\0';
                    continue;
                }
                quote = None;
            }
            prev = ch;
            continue;
        }
        match ch {
            '\'' | '"' | '`' => quote = Some(ch),
            '[' => quote = Some(']'),
            '(' => depth += 1,
            ')' => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    close_at = Some(open_at + offset);
                    break;
                }
            }
            _ => {}
        }
        prev = ch;
    }
    let close_at = close_at?;
    let args = &rest[open_at + 1..close_at];

    let mut columns = Vec::new();
    let mut content = None;
    let mut content_rowid = None;
    let mut tokenize = None;
    for part in split_top_level(args) {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        if let Some(eq) = part.find('=') {
            let key = part[..eq].trim().to_ascii_lowercase();
            let value = unquote(&part[eq + 1..]);
            match key.as_str() {
                "content" => content = Some(value),
                "content_rowid" => content_rowid = Some(value),
                "tokenize" => tokenize = Some(value),
                _ => {}
            }
            continue;
        }
        // A plain column, possibly suffixed with UNINDEXED.
        let column = part
            .split_whitespace()
            .next()
            .map(unquote)
            .unwrap_or_default();
        if !column.is_empty() {
            columns.push(column);
        }
    }

    Some(Fts5Schema {
        name,
        columns,
        content,
        content_rowid,
        tokenize,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn notes_schema() -> Fts5Schema {
        parse_fts5_schema(
            "CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5(text, app, content='notes', content_rowid='rowid')",
        )
        .expect("a notes_fts schema")
    }

    #[test]
    fn parses_external_content_and_plain_fts5_schemas() {
        let notes = notes_schema();
        assert_eq!(notes.name, "notes_fts");
        assert_eq!(notes.columns, vec!["text", "app"]);
        assert_eq!(notes.content.as_deref(), Some("notes"));
        assert_eq!(notes.content_rowid.as_deref(), Some("rowid"));
        assert_eq!(notes.content_table(), "notes");
        assert_eq!(notes.rowid_column(), "rowid");

        let chunk = parse_fts5_schema(
            "CREATE VIRTUAL TABLE chunk_fts USING fts5(id, path, name, words, tokenize='unicode61')",
        )
        .expect("a chunk_fts schema");
        assert_eq!(chunk.name, "chunk_fts");
        assert_eq!(chunk.columns, vec!["id", "path", "name", "words"]);
        assert!(chunk.content.is_none());
        assert_eq!(chunk.content_table(), "chunk_fts");
        assert_eq!(chunk.content_shadow_table(), "chunk_fts_content");
        assert_eq!(chunk.tokenize.as_deref(), Some("unicode61"));
        assert_eq!(chunk.column_index("NAME"), Some(2));
        assert_eq!(chunk.column_index("rowid"), None);

        // Quoted identifiers, brackets and an UNINDEXED suffix still parse.
        let quoted = parse_fts5_schema(
            "CREATE VIRTUAL TABLE IF NOT EXISTS jawncode_index_fts USING fts5(name, words, \"desc\", app, grp, surfaces UNINDEXED, tokenize = 'unicode61')",
        )
        .expect("a quoted schema");
        assert_eq!(
            quoted.columns,
            vec!["name", "words", "desc", "app", "grp", "surfaces"]
        );

        // Anything that is not an fts5 virtual table is refused.
        assert!(parse_fts5_schema("CREATE TABLE notes (uuid TEXT)").is_none());
        assert!(parse_fts5_schema("CREATE VIRTUAL TABLE t USING rtree(id, minX, maxX)").is_none());
        assert!(parse_fts5_schema("SELECT 1").is_none());
    }

    #[test]
    fn scan_returns_rowid_order_and_ranked_returns_bm25_order() {
        let schema = Fts5Schema {
            name: "t_fts".to_string(),
            columns: vec!["title".to_string(), "body".to_string()],
            content: None,
            content_rowid: None,
            tokenize: None,
        };
        let rows = vec![
            FtsScanRow {
                rowid: 9,
                values: vec!["other".into(), "notes about the kitchen tile".into()],
            },
            FtsScanRow {
                rowid: 3,
                values: vec!["alpha tile".into(), "more tile words".into()],
            },
            FtsScanRow {
                rowid: 7,
                values: vec!["beta".into(), "a garden bench".into()],
            },
        ];
        let index = FtsScanIndex::build(schema, rows).unwrap();
        assert_eq!(index.len(), 3);
        assert!(!index.is_empty());

        // Bare MATCH LIMIT returns matching rows in rowid ascending order,
        // like SQLite's FTS5 scan.
        let hits = index.scan("tile", 10).unwrap();
        let ids: Vec<DocId> = hits.iter().map(|row| row.rowid).collect();
        assert_eq!(ids, vec![3, 9]);
        let limited = index.scan("tile", 1).unwrap();
        assert_eq!(limited.len(), 1);
        assert_eq!(limited[0].rowid, 3);
        assert!(index.scan("tile", 0).unwrap().is_empty());
        assert!(index.scan("nothing", 10).unwrap().is_empty());
        // A phrase query matches only the row with the adjacent terms.
        let phrase = index.scan("\"kitchen tile\"", 10).unwrap();
        assert_eq!(phrase.len(), 1);
        assert_eq!(phrase[0].rowid, 9);
        // The AND default across two terms.
        assert_eq!(index.scan("kitchen garden", 10).unwrap().len(), 0);
        assert_eq!(index.scan("kitchen OR garden", 10).unwrap().len(), 2);

        // Ranked order is BM25, best first.
        let ranked = index.ranked("tile", 10).unwrap();
        assert_eq!(ranked.len(), 2);
        assert!(ranked[0].1 >= ranked[1].1);

        // Column projection.
        let row = index.row(9).unwrap();
        assert_eq!(index.column_value(row, "rowid").as_deref(), Some("9"));
        assert_eq!(
            index.column_value(row, "TITLE").as_deref(),
            Some("other")
        );
        assert_eq!(index.column_value(row, "nope"), None);

        // A query the grammar refuses is reported, not silently empty.
        let err = index.scan("(", 10).unwrap_err();
        assert_eq!(err.code(), "FTS_SCAN_QUERY");
        assert!(format!("{err}").contains("MATCH"));
    }

    #[test]
    fn wrong_width_rows_and_empty_tables_are_handled() {
        let schema = notes_schema();
        let err = FtsScanIndex::build(
            schema,
            vec![FtsScanRow {
                rowid: 5,
                values: vec!["only text".into()],
            }],
        )
        .unwrap_err();
        assert_eq!(
            err,
            FtsScanError::FieldCount {
                rowid: 5,
                expected: 2,
                found: 1
            }
        );
        assert_eq!(err.code(), "FTS_SCAN_FIELD_COUNT");

        let empty = FtsScanIndex::build(notes_schema(), Vec::new()).unwrap();
        assert!(empty.is_empty());
        assert!(empty.scan("tile", 10).unwrap().is_empty());
        assert!(empty.ranked("tile", 10).unwrap().is_empty());
    }
}
