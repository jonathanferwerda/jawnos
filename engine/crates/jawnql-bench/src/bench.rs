//! The `jawnql bench` measurement engine (docs/jawnql.md decision 19 and the
//! scorecard "How it runs" contract).
//!
//! `scripts/jawnql_scorecard.pl --compare-sqlite` invokes
//! `<jawnql-bin> bench --db PATH --queries FILE --profile NAME --repeat N
//! --writes N --json` and parses the `jawnql-bench/1` document this module
//! prints. The SQLite copy is read with [`crate::sqlite::SqliteReader`], its
//! tables are loaded into typed executor rows and the supported query shapes
//! run through `jawnql-sql-parser` -> `jawnql-planner` lowering -> the
//! `jawnql-exec` planner/executor. Shapes the engine does not support yet are
//! reported as explicit `pending` gaps with a code and message instead of
//! crashing the bench; the scorecard records those as pending gates.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::PathBuf;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use jawnql_exec::planner::compile_plan;
use jawnql_exec::{execute, Table};
use jawnql_functions::Value;
use jawnql_planner::catalog::Catalog;
use jawnql_planner::lowering::lower_statement;
use jawnql_planner::{ColumnDef as PlanColumnDef, TableDef as PlanTableDef};
use jawnql_sql_parser::parse_statement;
use jawnql_txn::durable::{DurableOptions, DurableTxnStore};
use jawnql_txn::Isolation;
use serde_json::{json, Map, Value as Json};
use sha2::{Digest, Sha256};

use crate::sqlite::{Cell, LoadedTable, SqliteReader};

const BENCH_KEY: [u8; 32] = [0x2A; 32];

/// Options for one `jawnql bench` run.
#[derive(Debug, Clone)]
pub struct BenchOptions {
    pub db: PathBuf,
    pub queries: PathBuf,
    pub profile: Option<String>,
    pub repeat: usize,
    pub writes: usize,
    /// Include the executed result rows (`result_rows`) in each ok query
    /// entry; used by the slice 10 dual-read adapter for typed row parity.
    pub export_rows: bool,
}

#[derive(Debug, Clone, Default)]
struct ProcSample {
    cpu_ticks: u64,
    wall_ms: f64,
    write_bytes: Option<u64>,
    write_calls: Option<u64>,
    voluntary_ctxt_switches: Option<u64>,
    nonvoluntary_ctxt_switches: Option<u64>,
}

fn read_proc_sample() -> ProcSample {
    let mut sample = ProcSample::default();
    if let Ok(stat) = fs::read_to_string("/proc/self/stat") {
        if let Some((_, rest)) = stat.rsplit_once(')') {
            let fields: Vec<&str> = rest.split_whitespace().collect();
            let utime: u64 = fields.get(11).and_then(|v| v.parse().ok()).unwrap_or(0);
            let stime: u64 = fields.get(12).and_then(|v| v.parse().ok()).unwrap_or(0);
            sample.cpu_ticks = utime + stime;
        }
    }
    sample.wall_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64() * 1000.0)
        .unwrap_or(0.0);
    if let Ok(io) = fs::read_to_string("/proc/self/io") {
        for line in io.lines() {
            if let Some(v) = line.strip_prefix("write_bytes:") {
                sample.write_bytes = v.trim().parse().ok();
            } else if let Some(v) = line.strip_prefix("syscw:") {
                sample.write_calls = v.trim().parse().ok();
            }
        }
    }
    if let Ok(status) = fs::read_to_string("/proc/self/status") {
        for line in status.lines() {
            if let Some(v) = line.strip_prefix("voluntary_ctxt_switches:") {
                sample.voluntary_ctxt_switches = v.trim().parse().ok();
            } else if let Some(v) = line.strip_prefix("nonvoluntary_ctxt_switches:") {
                sample.nonvoluntary_ctxt_switches = v.trim().parse().ok();
            }
        }
    }
    sample
}

fn opt_kb(status: &str, key: &str) -> Option<f64> {
    for line in status.lines() {
        if let Some(rest) = line.strip_prefix(key) {
            let digits: String = rest
                .trim()
                .chars()
                .take_while(|c| c.is_ascii_digit() || *c == '.')
                .collect();
            if let Ok(kb) = digits.parse::<f64>() {
                return Some(kb / 1024.0);
            }
        }
    }
    None
}

fn opt_int(status: &str, key: &str) -> Option<f64> {
    for line in status.lines() {
        if let Some(rest) = line.strip_prefix(key) {
            let digits: String = rest
                .trim()
                .chars()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            if let Ok(v) = digits.parse::<f64>() {
                return Some(v);
            }
        }
    }
    None
}

/// Escape a text value exactly the way the Perl scorecard hashes SQLite rows:
/// DBD::SQLite hands values to Perl as raw bytes and `JSON::PP->ascii` escapes
/// each byte over 0x7f as `\u00XX` (lower-case hex). Our `Value::Text` keeps
/// UTF-8, so escape its UTF-8 bytes one at a time.
fn escape_jsonpp_ascii(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() + 8);
    for &byte in bytes {
        match byte {
            b'"' => out.push_str("\\\""),
            b'\\' => out.push_str("\\\\"),
            0x08 => out.push_str("\\b"),
            0x0c => out.push_str("\\f"),
            b'\n' => out.push_str("\\n"),
            b'\r' => out.push_str("\\r"),
            b'\t' => out.push_str("\\t"),
            0x00..=0x1f => {
                out.push_str(&format!("\\u00{:02x}", byte));
            }
            0x80..=0xff => {
                out.push_str(&format!("\\u00{:02x}", byte));
            }
            other => out.push(other as char),
        }
    }
    out
}

/// Decode bytes as Latin-1 (one char per byte) — the shape Perl's byte
/// strings take through `JSON::PP` with `ascii`: each byte > 0x7f becomes
/// `\u00xx`.
fn latin1_string(bytes: &[u8]) -> String {
    bytes.iter().map(|&b| b as char).collect()
}

fn value_to_canonical_json(value: &Value) -> String {
    match value {
        Value::Null => "null".to_string(),
        Value::Int(number) => number.to_string(),
        Value::Real(number) => {
            if *number == 0.0 {
                "0".to_string()
            } else {
                format!("{}", number)
            }
        }
        Value::Text(text) => format!("\"{}\"", escape_jsonpp_ascii(text.as_bytes())),
        Value::RawText(bytes) => format!("\"{}\"", escape_jsonpp_ascii(bytes)),
        Value::Blob(bytes) => format!("\"{}\"", escape_jsonpp_ascii(bytes)),
    }
}

/// Canonical JSON (`JSON::PP->new->canonical->allow_nonref->ascii`) of the
/// result rows, as `scripts/jawnql_bench.pl` hashes SQLite results.
pub fn rows_canonical_json(rows: &[Vec<Value>]) -> String {
    let mut out = String::from("[");
    for (row_index, row) in rows.iter().enumerate() {
        if row_index > 0 {
            out.push(',');
        }
        out.push('[');
        for (cell_index, cell) in row.iter().enumerate() {
            if cell_index > 0 {
                out.push(',');
            }
            out.push_str(&value_to_canonical_json(cell));
        }
        out.push(']');
    }
    out.push(']');
    out
}

pub fn rows_digest(rows: &[Vec<Value>]) -> (usize, String) {
    let text = rows_canonical_json(rows);
    let digest = Sha256::digest(text.as_bytes());
    let mut hex = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(hex, "{:02x}", byte);
    }
    (rows.len(), hex)
}

/// Plain JSON rows for `--rows`: the executed values as JSON arrays, one array
/// per row, preserving SQLite's storage classes (null, integer, real, text,
/// blob as text) so the dual-read adapter can rebuild the typed cell wire and
/// compare real rows instead of only the digest.
pub fn rows_to_json(rows: &[Vec<Value>]) -> Json {
    let mut out: Vec<Json> = Vec::with_capacity(rows.len());
    for row in rows {
        let mut cells: Vec<Json> = Vec::with_capacity(row.len());
        for cell in row {
            cells.push(match cell {
                Value::Null => Json::Null,
                Value::Int(number) => json!(number),
                Value::Real(number) => match serde_json::Number::from_f64(*number) {
                    Some(number) => Json::Number(number),
                    None => Json::Null,
                },
                Value::Text(text) => Json::String(text.clone()),
                // Non-UTF-8 text bytes (and BLOBs) are exported Latin-1 so
                // the JSON value matches the Perl byte string SQLite returns
                // instead of losing the bytes to U+FFFD (job 00001256).
                Value::RawText(bytes) => Json::String(latin1_string(bytes)),
                Value::Blob(bytes) => Json::String(latin1_string(bytes)),
            });
        }
        out.push(Json::Array(cells));
    }
    Json::Array(out)
}

/// Nearest-rank latency statistics, matching `scripts/jawnql_bench.pl`.
pub fn latency_stats(samples: &[f64]) -> Json {
    if samples.is_empty() {
        return Json::Null;
    }
    let mut sorted: Vec<f64> = samples.iter().map(|v| *v).collect();
    sorted.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let percentile = |pct: f64| -> f64 {
        let n = sorted.len() as f64;
        let mut idx = ((pct / 100.0) * n).ceil() as isize - 1;
        if idx < 0 {
            idx = 0;
        }
        if idx as usize >= sorted.len() {
            idx = sorted.len() as isize - 1;
        }
        sorted[idx as usize]
    };
    let sum: f64 = sorted.iter().sum();
    json!({
        "runs": sorted.len(),
        "min_ms": sorted.first().copied().unwrap_or(0.0),
        "p50_ms": percentile(50.0),
        "p95_ms": percentile(95.0),
        "p99_ms": percentile(99.0),
        "max_ms": sorted.last().copied().unwrap_or(0.0),
        "mean_ms": sum / sorted.len() as f64,
    })
}

fn identifier_words(sql: &str) -> BTreeSet<String> {
    let mut words = BTreeSet::new();
    let mut current = String::new();
    for ch in sql.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' || ch == '$' {
            current.push(ch.to_ascii_lowercase());
        } else if !current.is_empty() {
            words.insert(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        words.insert(current);
    }
    words
}

/// Extract the single table name following `FROM` in the fixture SQL (the hot
/// queries are single-table SELECTs; joins are reported pending by lowering).
struct OrderInfo {
    present: bool,
    column: Option<String>,
}

/// Find the top-level ORDER BY (outside strings/quoted identifiers/comments)
/// and the first column it names. Used only to flag queries whose tie/limit
/// order can depend on SQLite's index plan (the bench executes a table scan).
fn order_info(sql: &str) -> OrderInfo {
    let mut tokens: Vec<(String, usize, usize)> = Vec::new();
    let chars: Vec<char> = sql.chars().collect();
    let mut i = 0usize;
    let mut quote: Option<char> = None;
    while i < chars.len() {
        let ch = chars[i];
        if let Some(q) = quote {
            if ch == q {
                if q != ']' && chars.get(i + 1) == Some(&q) {
                    i += 2;
                    continue;
                }
                quote = None;
            }
            i += 1;
            continue;
        }
        match ch {
            '\'' | '"' | '`' => {
                quote = Some(ch);
                i += 1;
            }
            '[' => {
                quote = Some(']');
                i += 1;
            }
            '-' if chars.get(i + 1) == Some(&'-') => {
                while i < chars.len() && chars[i] != '\n' {
                    i += 1;
                }
            }
            '/' if chars.get(i + 1) == Some(&'*') => {
                i += 2;
                while i + 1 < chars.len() && !(chars[i] == '*' && chars[i + 1] == '/') {
                    i += 1;
                }
                i = (i + 2).min(chars.len());
            }
            c if c.is_ascii_alphanumeric() || c == '_' => {
                let start = i;
                while i < chars.len() && (chars[i].is_ascii_alphanumeric() || chars[i] == '_') {
                    i += 1;
                }
                let word: String = chars[start..i].iter().collect::<String>().to_ascii_lowercase();
                tokens.push((word, start, i));
            }
            _ => i += 1,
        }
    }
    for window in tokens.windows(2) {
        if window[0].0 == "order" && window[1].0 == "by" {
            let after = window[1].2;
            let mut j = after;
            while j < chars.len() && chars[j].is_whitespace() {
                j += 1;
            }
            if j < chars.len() && matches!(chars[j], '"' | '`' | '[') {
                let close = if chars[j] == '[' { ']' } else { chars[j] };
                j += 1;
                let start = j;
                while j < chars.len() && chars[j] != close {
                    j += 1;
                }
                let column: String = chars[start..j].iter().collect();
                return OrderInfo { present: true, column: Some(column) };
            }
            let start = j;
            while j < chars.len() && (chars[j].is_ascii_alphanumeric() || chars[j] == '_') {
                j += 1;
            }
            if j > start {
                let first: String = chars[start..j].iter().collect();
                let mut k = j;
                while k < chars.len() && chars[k].is_whitespace() {
                    k += 1;
                }
                if k < chars.len() && chars[k] == '.' {
                    k += 1;
                    while k < chars.len() && chars[k].is_whitespace() {
                        k += 1;
                    }
                    let qstart = k;
                    while k < chars.len() && (chars[k].is_ascii_alphanumeric() || chars[k] == '_') {
                        k += 1;
                    }
                    if k > qstart {
                        return OrderInfo { present: true, column: Some(chars[qstart..k].iter().collect()) };
                    }
                }
                return OrderInfo { present: true, column: Some(first) };
            }
            return OrderInfo { present: true, column: None };
        }
    }
    OrderInfo { present: false, column: None }
}

fn table_has_duplicate_column(table: &Table, column: &str) -> bool {
    let Some(index) = table.columns.iter().position(|c| c.eq_ignore_ascii_case(column)) else {
        return false;
    };
    let mut seen = std::collections::HashSet::new();
    for row in &table.rows {
        let Some(value) = row.get(index) else { continue };
        if !seen.insert(value_to_canonical_json(value)) {
            return true;
        }
    }
    false
}

fn sql_from_table(sql: &str) -> Option<String> {
    let lower = sql.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut i = 0usize;
    while i + 4 <= bytes.len() {
        if &bytes[i..i + 4] == b"from" {
            let before_ok = i == 0 || !(bytes[i - 1].is_ascii_alphanumeric() || bytes[i - 1] == b'_');
            let after = i + 4;
            let after_ok = after >= bytes.len()
                || !(bytes[after].is_ascii_alphanumeric() || bytes[after] == b'_');
            if before_ok && after_ok {
                let mut j = after;
                while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j >= bytes.len() {
                    return None;
                }
                if bytes[j] == b'"' || bytes[j] == b'`' || bytes[j] == b'[' {
                    let close = if bytes[j] == b'[' { b']' } else { bytes[j] };
                    j += 1;
                    let start = j;
                    while j < bytes.len() && bytes[j] != close {
                        j += 1;
                    }
                    return Some(sql[start..j].to_string());
                }
                let start = j;
                while j < bytes.len()
                    && (bytes[j].is_ascii_alphanumeric() || bytes[j] == b'_' || bytes[j] == b'$')
                {
                    j += 1;
                }
                if j > start {
                    return Some(sql[start..j].to_string());
                }
                return None;
            }
        }
        i += 1;
    }
    None
}

/// Tokens for a light SQL scan of table sources: bare words, quoted
/// identifiers and the few punctuation marks the scanner needs. Comments and
/// string literals are dropped so `from` inside either cannot look like a
/// table source.
enum SqlTok<'a> {
    Word(&'a str),
    Ident(&'a str),
    Punct(char),
}

fn sql_tokens(sql: &str) -> Vec<SqlTok<'_>> {
    let bytes = sql.as_bytes();
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < bytes.len() {
        let ch = bytes[i];
        if ch.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if ch == b'\'' {
            i += 1;
            while i < bytes.len() {
                if bytes[i] == b'\'' {
                    if i + 1 < bytes.len() && bytes[i + 1] == b'\'' {
                        i += 2;
                        continue;
                    }
                    break;
                }
                i += 1;
            }
            i += 1;
            continue;
        }
        if ch == b'-' && i + 1 < bytes.len() && bytes[i + 1] == b'-' {
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if ch == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            continue;
        }
        if matches!(ch, b'"' | b'`' | b'[') {
            let close = if ch == b'[' { b']' } else { ch };
            let start = i + 1;
            i += 1;
            while i < bytes.len() && bytes[i] != close {
                i += 1;
            }
            let end = i.min(bytes.len());
            out.push(SqlTok::Ident(&sql[start..end]));
            i = (end + 1).min(bytes.len());
            continue;
        }
        if ch.is_ascii_alphabetic() || ch == b'_' {
            let start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_' || bytes[i] == b'$')
            {
                i += 1;
            }
            out.push(SqlTok::Word(&sql[start..i]));
            continue;
        }
        if matches!(ch, b'(' | b')' | b',' | b'.') {
            out.push(SqlTok::Punct(ch as char));
        }
        i += 1;
    }
    out
}

/// A keyword that introduces a table source: `true` when a following table
/// can be table-valued (FROM/JOIN) and `false` for `UPDATE`/`INTO` where a
/// following parenthesis is a column list, not a function call.
fn table_source_keyword(word: &str) -> Option<bool> {
    match word {
        "from" | "join" => Some(true),
        "update" | "into" => Some(false),
        _ => None,
    }
}

fn from_clause_term(word: &str) -> bool {
    matches!(
        word,
        "where" | "group" | "order" | "having" | "limit" | "union" | "except" | "intersect"
            | "window" | "values" | "set" | "returning" | "select"
    )
}

/// Every table name referenced as a source after FROM/JOIN/UPDATE/INTO at any
/// nesting depth, including comma FROM lists and subqueries. Table-valued
/// functions (`json_each(`, `pragma_table_info(`) are skipped, as are
/// parenthesized subqueries (their own FROM is scanned on its own). Names are
/// returned lowercased in scan order, duplicates kept.
fn sql_referenced_tables(sql: &str) -> Vec<String> {
    let tokens = sql_tokens(sql);
    let mut out: Vec<String> = Vec::new();
    // One flag per open paren depth: whether this depth is inside a FROM list
    // (so a comma at the same depth introduces another table source).
    let mut from_lists: Vec<bool> = vec![false];
    let mut pending: Option<bool> = None;
    let mut i = 0usize;
    while i < tokens.len() {
        let depth = from_lists.len() - 1;
        match &tokens[i] {
            SqlTok::Punct('(') => {
                from_lists.push(false);
                pending = None;
                i += 1;
                continue;
            }
            SqlTok::Punct(')') => {
                if from_lists.len() > 1 {
                    from_lists.pop();
                }
                pending = None;
                i += 1;
                continue;
            }
            SqlTok::Punct(',') => {
                if from_lists[depth] {
                    pending = Some(true);
                }
                i += 1;
                continue;
            }
            SqlTok::Punct(_) => {
                i += 1;
                continue;
            }
            SqlTok::Word(word) => {
                let lower = word.to_ascii_lowercase();
                if let Some(function_ok) = table_source_keyword(&lower) {
                    from_lists[depth] = function_ok;
                    pending = Some(function_ok);
                    i += 1;
                    continue;
                }
                if pending.is_none() && from_clause_term(&lower) {
                    from_lists[depth] = false;
                    i += 1;
                    continue;
                }
                if let Some(function_ok) = pending.take() {
                    let mut j = i;
                    // A schema-qualified name (`main.appointments`): take the
                    // part after the dot.
                    if matches!(tokens.get(j + 1), Some(SqlTok::Punct('.'))) {
                        j += 2;
                        if !matches!(
                            tokens.get(j),
                            Some(SqlTok::Word(_)) | Some(SqlTok::Ident(_))
                        ) {
                            i += 1;
                            continue;
                        }
                    }
                    if function_ok && matches!(tokens.get(j + 1), Some(SqlTok::Punct('('))) {
                        i += 1;
                        continue;
                    }
                    if let SqlTok::Word(name) | SqlTok::Ident(name) = &tokens[j] {
                        let name = name.to_ascii_lowercase();
                        if !matches!(
                            name.as_str(),
                            "select" | "values" | "distinct" | "or" | "if" | "as"
                        ) {
                            out.push(name);
                        }
                    }
                }
                i += 1;
                continue;
            }
            SqlTok::Ident(name) => {
                if pending.take().is_some() {
                    let lower_name = name.to_ascii_lowercase();
                    if !lower_name.is_empty() {
                        out.push(lower_name);
                    }
                }
                i += 1;
                continue;
            }
        }
    }
    out
}

fn find_view<'a>(
    views: &'a BTreeMap<String, crate::sqlite::ViewSchema>,
    name: &str,
) -> Option<&'a crate::sqlite::ViewSchema> {
    views
        .get(name)
        .or_else(|| views.iter().find(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, view)| view))
}

/// True when the SELECT list has a top-level `*` (`SELECT *`, `t.*`), not a
/// `COUNT(*)` argument (which is inside parentheses) or a quoted `'*'`/`"*"`.
fn select_list_has_star(sql: &str) -> bool {
    let bytes = sql.as_bytes();
    let lower = sql.to_ascii_lowercase();
    let lower_bytes = lower.as_bytes();
    let keyword_at = |pos: usize, word: &[u8]| -> bool {
        if pos + word.len() > lower_bytes.len() || &lower_bytes[pos..pos + word.len()] != word {
            return false;
        }
        let before_ok = pos == 0
            || !(bytes[pos - 1].is_ascii_alphanumeric() || bytes[pos - 1] == b'_' || bytes[pos - 1] == b'$');
        let after = pos + word.len();
        let after_ok = after >= bytes.len()
            || !(bytes[after].is_ascii_alphanumeric() || bytes[after] == b'_' || bytes[after] == b'$');
        before_ok && after_ok
    };
    let mut i = 0usize;
    let mut depth = 0i32;
    let mut in_select = false;
    while i < bytes.len() {
        let ch = bytes[i];
        if matches!(ch, b'\'' | b'"' | b'`' | b'[') {
            let close = if ch == b'[' { b']' } else { ch };
            i += 1;
            while i < bytes.len() {
                if bytes[i] == close {
                    if (ch == b'\'' || ch == b'"') && i + 1 < bytes.len() && bytes[i + 1] == close {
                        i += 2;
                        continue;
                    }
                    break;
                }
                i += 1;
            }
            i += 1;
            continue;
        }
        if ch == b'(' {
            depth += 1;
        } else if ch == b')' && depth > 0 {
            depth -= 1;
        } else if depth == 0 {
            if !in_select {
                if keyword_at(i, b"select") {
                    in_select = true;
                    i += 6;
                    continue;
                }
            } else {
                if keyword_at(i, b"from") {
                    return false;
                }
                if ch == b'*' {
                    return true;
                }
            }
        }
        i += 1;
    }
    false
}

/// Columns to project for one table from the fixture's referenced words: every
/// schema column for `SELECT *`, the referenced columns otherwise, and at
/// least one cheap column (rowid alias or the first) when a query references
/// none (whole-table `COUNT(*)`, literal filters) so the table still loads
/// into the executor and planner catalog instead of surfacing as
/// EXEC_UNKNOWN_TABLE on a valid table.
fn wanted_columns_for(
    schema: &crate::sqlite::TableSchema,
    words: &BTreeSet<String>,
    all_columns: bool,
) -> BTreeSet<String> {
    if all_columns {
        return schema.columns.iter().map(|column| column.name.clone()).collect();
    }
    let mut wanted = words.clone();
    let has_column = schema
        .columns
        .iter()
        .any(|column| words.iter().any(|w| w.eq_ignore_ascii_case(&column.name)));
    if !has_column {
        if let Some(column) = schema
            .columns
            .iter()
            .find(|column| column.rowid_alias)
            .or_else(|| schema.columns.first())
        {
            wanted.insert(column.name.clone());
        }
    }
    wanted
}

fn find_schema_name(tables: &BTreeMap<String, crate::sqlite::TableSchema>, name: &str) -> Option<String> {
    if tables.contains_key(name) {
        return Some(name.to_string());
    }
    tables
        .keys()
        .find(|key| key.eq_ignore_ascii_case(name))
        .cloned()
}

fn split_ci_and(where_clause: &str) -> Vec<String> {
    let bytes = where_clause.as_bytes();
    let lower = where_clause.to_ascii_lowercase();
    let mut parts = Vec::new();
    let mut last = 0usize;
    let mut i = 0usize;
    while i + 5 <= lower.len() {
        if &lower.as_bytes()[i..i + 5] == b" and " {
            parts.push(where_clause[last..i].to_string());
            i += 5;
            last = i;
            continue;
        }
        i += 1;
    }
    parts.push(where_clause[last..].to_string());
    let _ = bytes;
    parts
}

fn sample_where_matches(
    where_clause: &str,
    row: &[Value],
    columns: &[String],
) -> Result<bool, String> {
    if where_clause.trim().is_empty() {
        return Ok(true);
    }
    for clause in split_ci_and(where_clause) {
        let clause = clause.trim();
        let lower = clause.to_ascii_lowercase();
        if let Some(prefix) = lower.strip_suffix("is not null") {
            let column = prefix.trim().trim_matches('"').trim_matches('`').trim_matches('[').trim_matches(']');
            let idx = columns
                .iter()
                .position(|c| c.eq_ignore_ascii_case(column))
                .ok_or_else(|| format!("sample where names unknown column {column}"))?;
            if matches!(row.get(idx), Some(Value::Null) | None) {
                return Ok(false);
            }
            continue;
        }
        if lower.starts_with("length(") {
            let open = clause.find('(').unwrap_or(0);
            let close = clause.find(')').ok_or_else(|| format!("bad sample where: {clause}"))?;
            let column = clause[open + 1..close]
                .trim()
                .trim_matches('"')
                .trim_matches('`')
                .trim_matches('[')
                .trim_matches(']');
            let rest = clause[close + 1..].trim();
            let (op, number) = if let Some(n) = rest.strip_prefix('>') {
                (">", n.trim())
            } else if let Some(n) = rest.strip_prefix(">=") {
                (">=", n.trim())
            } else {
                return Err(format!("unsupported sample where comparison: {clause}"));
            };
            let limit: usize = number
                .parse()
                .map_err(|_| format!("bad sample where length bound: {clause}"))?;
            let idx = columns
                .iter()
                .position(|c| c.eq_ignore_ascii_case(column))
                .ok_or_else(|| format!("sample where names unknown column {column}"))?;
            let length = match row.get(idx) {
                Some(Value::Text(text)) => text.chars().count(),
                Some(Value::Blob(bytes)) => bytes.len(),
                Some(Value::Null) | None => return Ok(false),
                Some(other) => value_to_canonical_json(other).trim_matches('"').chars().count(),
            };
            let ok = if op == ">" { length > limit } else { length >= limit };
            if !ok {
                return Ok(false);
            }
            continue;
        }
        return Err(format!("unsupported sample where clause: {clause}"));
    }
    Ok(true)
}

fn sql_literal(cell: &Cell, format: Option<&str>) -> Result<String, String> {
    match cell {
        Cell::Null => Ok("NULL".to_string()),
        Cell::Int(value) => Ok(value.to_string()),
        Cell::Real(value) => Ok(format!("{}", value)),
        Cell::Blob(bytes) => {
            let mut hex = String::with_capacity(bytes.len() * 2);
            for byte in bytes {
                use std::fmt::Write as _;
                let _ = write!(hex, "{:02x}", byte);
            }
            Ok(format!("X'{}'", hex))
        }
        Cell::RawText(bytes) => {
            // Non-UTF-8 TEXT samples bind as a byte literal (X'..') so the
            // bytes stay exact (job 00001272).
            let mut hex = String::with_capacity(bytes.len() * 2);
            for byte in bytes {
                use std::fmt::Write as _;
                let _ = write!(hex, "{:02x}", byte);
            }
            Ok(format!("X'{}'", hex))
        }
        Cell::Text(text) => {
            let value = if format == Some("fts_phrase") {
                format!("\"{}\"", text.replace('"', "\"\""))
            } else {
                text.clone()
            };
            Ok(format!("'{}'", value.replace('\'', "''")))
        }
    }
}

/// Substitute each `?` placeholder (outside strings, quoted identifiers and
/// comments) with the resolved sample literal.
fn bind_placeholders(sql: &str, params: &[String]) -> Result<String, String> {
    let mut out = String::with_capacity(sql.len() + 32);
    let mut param_index = 0usize;
    let mut chars = sql.chars().peekable();
    let mut state = 0u8; // 0 normal, 1 single, 2 double, 3 backtick, 4 bracket, 5 line comment, 6 block comment
    let mut prev = '\0';
    while let Some(ch) = chars.next() {
        match state {
            0 => {
                if ch == '\'' {
                    state = 1;
                    out.push(ch);
                } else if ch == '"' {
                    state = 2;
                    out.push(ch);
                } else if ch == '`' {
                    state = 3;
                    out.push(ch);
                } else if ch == '[' {
                    state = 4;
                    out.push(ch);
                } else if ch == '-' && chars.peek() == Some(&'-') {
                    state = 5;
                    out.push(ch);
                    out.push(chars.next().unwrap());
                    continue;
                } else if ch == '/' && chars.peek() == Some(&'*') {
                    state = 6;
                    out.push(ch);
                    out.push(chars.next().unwrap());
                    continue;
                } else if ch == '?' {
                    let literal = params
                        .get(param_index)
                        .ok_or_else(|| format!("SQL has more placeholders than sample values ({param_index})"))?;
                    param_index += 1;
                    out.push_str(literal);
                } else {
                    out.push(ch);
                }
            }
            1 => {
                out.push(ch);
                if ch == '\'' {
                    if chars.peek() == Some(&'\'') {
                        out.push(chars.next().unwrap());
                    } else {
                        state = 0;
                    }
                }
            }
            2 | 3 => {
                out.push(ch);
                let q = if state == 2 { '"' } else { '`' };
                if ch == q {
                    state = 0;
                }
            }
            4 => {
                out.push(ch);
                if ch == ']' {
                    state = 0;
                }
            }
            5 => {
                out.push(ch);
                if ch == '\n' {
                    state = 0;
                }
            }
            _ => {
                out.push(ch);
                if prev == '*' && ch == '/' {
                    state = 0;
                }
            }
        }
        prev = ch;
    }
    if param_index < params.len() {
        return Err(format!(
            "sample resolved {} value(s) but only {} placeholder(s) were found",
            params.len(),
            param_index
        ));
    }
    Ok(out)
}

/// Load the fixture's profiles and query list from the JSON file.
fn read_fixture(path: &std::path::Path, profile: &Option<String>) -> Result<(String, Vec<Json>), String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    let data: Json = serde_json::from_str(&raw).map_err(|e| format!("invalid JSON in {}: {e}", path.display()))?;
    let profiles = data
        .get("profiles")
        .and_then(|v| v.as_object())
        .ok_or_else(|| format!("{} has no profiles", path.display()))?;
    let name = match profile {
        Some(name) if profiles.contains_key(name) => name.clone(),
        Some(name) => return Err(format!("unknown profile '{name}' in {}", path.display())),
        None => {
            let keys: Vec<String> = profiles.keys().cloned().collect();
            if keys.len() == 1 {
                keys[0].clone()
            } else {
                return Err(format!(
                    "--profile is required; {} has profiles: {}",
                    path.display(),
                    keys.join(", ")
                ));
            }
        }
    };
    let queries = profiles
        .get(&name)
        .and_then(|p| p.get("queries"))
        .and_then(|q| q.as_array())
        .cloned()
        .unwrap_or_default();
    Ok((name, queries))
}

fn query_string(query: &Json, key: &str) -> Option<String> {
    query.get(key).and_then(|v| v.as_str()).map(|s| s.to_string())
}

fn class_result(
    kind: &str,
    status: &str,
    detail: Option<String>,
    code: Option<String>,
) -> Json {
    let mut entry = Map::new();
    entry.insert("kind".to_string(), json!(kind));
    entry.insert("status".to_string(), json!(status));
    if let Some(code) = code {
        let key = if status == "pending" { "pending_code" } else { "error_code" };
        entry.insert(key.to_string(), json!(code));
    }
    if let Some(detail) = detail {
        entry.insert(
            if status == "pending" {
                "pending_reason".to_string()
            } else {
                "error".to_string()
            },
            json!(detail),
        );
    }
    Json::Object(entry)
}

fn run_writes(ops: usize) -> Result<Json, String> {
    if ops == 0 {
        return Ok(json!({ "status": "skipped", "ops": 0 }));
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!(
        "jawnql-bench-writes-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).map_err(|e| format!("cannot create write bench dir: {e}"))?;
    let path = dir.join("writes.jawnql");
    let options = DurableOptions {
        max_batch: 64,
        idle_checkpoint_ms: 0,
        lazy_checkpoint_batches: 0,
        ..DurableOptions::default()
    };
    let mut store = DurableTxnStore::open_or_create(&path, &BENCH_KEY, options)
        .map_err(|e| format!("cannot open write bench store: {e}"))?;
    let payload = vec![b'x'; 64];
    let run_batch = |store: &mut DurableTxnStore, class: &'static str| -> Result<f64, String> {
        let start = Instant::now();
        for i in 0..ops {
            let key = format!("k{i}");
            let mut txn = store.begin(Isolation::Snapshot);
            match class {
                "insert" => store.put(&mut txn, "bench", &key, payload.clone()),
                "update" => store.put(&mut txn, "bench", &key, payload.clone()),
                _ => store.delete(&mut txn, "bench", &key),
            }
            store.queue_commit(txn);
            if store.should_flush() {
                store.flush().map_err(|e| format!("write bench flush: {e}"))?;
            }
        }
        if store.pending() > 0 {
            store.flush().map_err(|e| format!("write bench flush: {e}"))?;
        }
        let elapsed = start.elapsed().as_secs_f64();
        if elapsed <= 0.0 {
            Ok(0.0)
        } else {
            Ok(ops as f64 / elapsed)
        }
    };
    let insert_ops = run_batch(&mut store, "insert")?;
    let update_ops = run_batch(&mut store, "update")?;
    let delete_ops = run_batch(&mut store, "delete")?;
    let mut commit_latencies = Vec::new();
    for i in 0..10usize {
        let start = Instant::now();
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "bench_commit", &format!("c{i}"), payload.clone());
        store.commit_txn(txn).map_err(|e| format!("single commit: {e}"))?;
        commit_latencies.push(start.elapsed().as_secs_f64() * 1000.0);
    }
    let metrics = store.metrics();
    let fsyncs_per_batch = if metrics.batches > 0 {
        metrics.fsyncs as f64 / metrics.batches as f64
    } else {
        0.0
    };
    let _ = fs::remove_dir_all(&dir);
    Ok(json!({
        "status": "partial",
        "ops": ops,
        "insert_ops_per_sec": insert_ops,
        "update_ops_per_sec": update_ops,
        "delete_ops_per_sec": delete_ops,
        "single_commit": latency_stats(&commit_latencies),
        "fsyncs_per_commit_batch": fsyncs_per_batch,
        "note": "measured on the engine durable group-commit store (jawnql-txn DurableTxnStore) with one transaction per row; SQL storage-backed write parity is pending (slice 3 DML/storage CRUD).",
    }))
}

/// Sampled real DML shapes through the durable engine write path (job 00001189):
/// settings upsert, appointments row insert/update/delete, cache put/delete.
/// Deterministic pseudonymous values only; result state is verified per shape.
fn run_sampled_dml(ops: usize) -> Result<Json, String> {
    if ops == 0 {
        return Ok(json!({"status": "skipped", "ops": 0}));
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!(
        "jawnql-bench-dml-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).map_err(|e| format!("cannot create dml bench dir: {e}"))?;
    let path = dir.join("dml.jawnql");
    let options = DurableOptions {
        max_batch: 64,
        idle_checkpoint_ms: 0,
        lazy_checkpoint_batches: 0,
        ..DurableOptions::default()
    };
    let mut store = DurableTxnStore::open_or_create(&path, &BENCH_KEY, options)
        .map_err(|e| format!("cannot open dml bench store: {e}"))?;
    let mut shapes = Map::new();

    // settings upsert: insert then update the same keys through the durable store.
    let keys = ops.min(8);
    let start = Instant::now();
    for i in 0..ops {
        let key = format!("misc/bench_setting_{}", i % keys);
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(
            &mut txn,
            "settings",
            &key,
            format!("{{\"value\":\"v{i}\",\"n\":{i}}}").into_bytes(),
        );
        store.queue_commit(txn);
        if store.should_flush() {
            store.flush().map_err(|e| format!("dml settings flush: {e}"))?;
        }
    }
    if store.pending() > 0 {
        store.flush().map_err(|e| format!("dml settings flush: {e}"))?;
    }
    let secs = start.elapsed().as_secs_f64().max(0.000001);
    let settings_rows = store.scan_table("settings");
    for i in 0..keys {
        let key = format!("misc/bench_setting_{}", i);
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(
            &mut txn,
            "settings",
            &key,
            format!("{{\"value\":\"v2-{i}\",\"n\":{i}}}").into_bytes(),
        );
        store
            .commit_txn(txn)
            .map_err(|e| format!("dml settings upsert: {e}"))?;
    }
    let settings_after = store.scan_table("settings");
    let settings_verified = settings_rows.len() == keys
        && settings_after.len() == keys
        && settings_after
            .iter()
            .filter(|(key, value)| {
                key.starts_with("misc/bench_setting_")
                    && String::from_utf8_lossy(value).contains("v2-")
            })
            .count()
            == keys;
    shapes.insert(
        "settings_upsert".to_string(),
        json!({
            "ops": ops,
            "ops_per_sec": ops as f64 / secs,
            "final_rows": settings_after.len(),
            "verified": settings_verified,
        }),
    );

    // appointments row insert -> update -> delete.
    let start = Instant::now();
    for i in 0..ops {
        let key = format!("dml-row-{i}");
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(
            &mut txn,
            "appointments",
            &key,
            format!("{{\"uuid\":\"{key}\",\"type\":\"test\",\"n\":{i}}}").into_bytes(),
        );
        store.queue_commit(txn);
        if store.should_flush() {
            store.flush().map_err(|e| format!("dml appointments flush: {e}"))?;
        }
    }
    if store.pending() > 0 {
        store.flush().map_err(|e| format!("dml appointments flush: {e}"))?;
    }
    let secs = start.elapsed().as_secs_f64().max(0.000001);
    let inserted = store.scan_table("appointments");
    let update_keys: Vec<String> = inserted.iter().take(keys).map(|(k, _)| k.clone()).collect();
    for key in &update_keys {
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(
            &mut txn,
            "appointments",
            key,
            b"{\"type\":\"test\",\"state\":\"updated\"}".to_vec(),
        );
        store
            .commit_txn(txn)
            .map_err(|e| format!("dml appointments update: {e}"))?;
    }
    let updated_ok = update_keys.iter().all(|key| {
        store
            .scan_table("appointments")
            .into_iter()
            .any(|(k, v)| &k == key && String::from_utf8_lossy(&v).contains("updated"))
    });
    for (key, _) in store.scan_table("appointments") {
        let mut txn = store.begin(Isolation::Snapshot);
        store.delete(&mut txn, "appointments", &key);
        store
            .commit_txn(txn)
            .map_err(|e| format!("dml appointments delete: {e}"))?;
    }
    let after = store.scan_table("appointments");
    shapes.insert(
        "appointments_insert_update_delete".to_string(),
        json!({
            "ops": ops,
            "ops_per_sec": ops as f64 / secs,
            "inserted_rows": inserted.len(),
            "updated_verified": updated_ok,
            "final_rows": after.len(),
            "verified": inserted.len() == ops && updated_ok && after.is_empty(),
        }),
    );

    // cache put -> delete.
    let start = Instant::now();
    for i in 0..ops {
        let key = format!("cache-key-{i}");
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(
            &mut txn,
            "cache",
            &key,
            format!("cache-value-{i}").into_bytes(),
        );
        store
            .commit_txn(txn)
            .map_err(|e| format!("dml cache put: {e}"))?;
        let mut txn = store.begin(Isolation::Snapshot);
        store.delete(&mut txn, "cache", &key);
        store
            .commit_txn(txn)
            .map_err(|e| format!("dml cache delete: {e}"))?;
    }
    let secs = start.elapsed().as_secs_f64().max(0.000001);
    let cache_after = store.scan_table("cache");
    shapes.insert(
        "cache_put_delete".to_string(),
        json!({
            "ops": ops,
            "ops_per_sec": ops as f64 / secs,
            "final_rows": cache_after.len(),
            "verified": cache_after.is_empty(),
        }),
    );

    let _ = fs::remove_dir_all(&dir);
    let all_verified = shapes
        .values()
        .all(|shape| shape.get("verified").and_then(|v| v.as_bool()) == Some(true));
    Ok(json!({
        "status": if all_verified { "ok" } else { "error" },
        "ops_per_shape": ops,
        "shapes": shapes,
        "note": "sampled real DML shapes (settings upsert, appointments insert/update/delete, cache put/delete) through the jawnql-txn DurableTxnStore write path; final state verified per shape; SQLite state comparison recorded in docs/jawnql-scorecard.md",
    }))
}

/// Load the content rows and rowids of one FTS5 virtual table: the
/// `content=` table when the FTS5 schema names one (columns by name), else
/// its `<name>_content` shadow table's `c0..cN-1` columns.
fn load_fts_content(
    reader: &mut SqliteReader,
    schemas: &BTreeMap<String, crate::sqlite::TableSchema>,
    fts: &jawnql_fts::fts_scan::Fts5Schema,
) -> Result<(Vec<Vec<Value>>, Vec<i64>), String> {
    if let Some(content_name) = &fts.content {
        let canonical = find_schema_name(schemas, content_name)
            .ok_or_else(|| format!("FTS5 content table {content_name} not found"))?;
        let wanted: BTreeSet<String> = fts
            .columns
            .iter()
            .map(|column| column.to_ascii_lowercase())
            .collect();
        let loaded = reader.load_table(&canonical, &wanted)?;
        let mut positions = Vec::with_capacity(fts.columns.len());
        for column in &fts.columns {
            let pos = loaded
                .columns
                .iter()
                .position(|c| c.name.eq_ignore_ascii_case(column))
                .ok_or_else(|| {
                    format!("FTS5 column {column} is missing from content table {canonical}")
                })?;
            positions.push(pos);
        }
        let rows = loaded
            .rows
            .iter()
            .map(|row| positions.iter().map(|&pos| row[pos].clone()).collect())
            .collect();
        Ok((rows, loaded.rowids))
    } else {
        let shadow_name = fts.content_shadow_table();
        let canonical = find_schema_name(schemas, &shadow_name)
            .ok_or_else(|| format!("FTS5 shadow table {shadow_name} not found"))?;
        let mut wanted: BTreeSet<String> = BTreeSet::new();
        for index in 0..fts.columns.len() {
            wanted.insert(format!("c{index}"));
        }
        let loaded = reader.load_table(&canonical, &wanted)?;
        if loaded.columns.len() != fts.columns.len() {
            return Err(format!(
                "FTS5 shadow table {shadow_name} has {} column(s), expected {}",
                loaded.columns.len(),
                fts.columns.len()
            ));
        }
        Ok((loaded.rows, loaded.rowids))
    }
}

/// Create one table in the bench catalog, carrying the DDL metadata its
/// CREATE TABLE statement declares (WITHOUT ROWID/STRICT, PRIMARY KEY and
/// UNIQUE constraints) so schema probes such as `pragma_index_list` see the
/// autoindexes SQLite creates for them. A statement the planner cannot lower
/// falls back to the plain column list.
fn create_table_with_ddl(
    catalog: &mut Catalog,
    name: &str,
    columns: Vec<PlanColumnDef>,
    ddl_sql: &str,
) -> Result<(), String> {
    if let Ok(statement @ jawnql_sql_parser::Statement::CreateTable(_)) = parse_statement(ddl_sql) {
        let mut scratch = Catalog::new();
        if jawnql_planner::lowering::apply_ddl(&mut scratch, &statement).is_ok() {
            let schema = scratch.table_schema(name).cloned().unwrap_or_default();
            let mut column_constraints = BTreeMap::new();
            for column in &columns {
                if let Some(meta) = scratch.column_constraints(name, &column.name) {
                    column_constraints.insert(column.name.clone(), meta.clone());
                }
            }
            return catalog
                .create_table_with(
                    PlanTableDef {
                        name: name.to_string(),
                        columns,
                    },
                    schema,
                    column_constraints,
                )
                .map(|_| ())
                .map_err(|e| format!("planner catalog: {e}"));
        }
    }
    catalog
        .create_table(PlanTableDef {
            name: name.to_string(),
            columns,
        })
        .map(|_| ())
        .map_err(|e| format!("planner catalog: {e}"))
}

fn build_catalog(
    tables: &[Table],
    schemas: &BTreeMap<String, crate::sqlite::TableSchema>,
    views: &BTreeMap<String, crate::sqlite::ViewSchema>,
    indexes: &BTreeMap<String, crate::sqlite::IndexSchema>,
    master: &[crate::sqlite::MasterRow],
) -> Result<Catalog, String> {
    let mut catalog = Catalog::new();
    let mut loaded: BTreeSet<String> = BTreeSet::new();
    for table in tables {
        let schema = schemas
            .values()
            .find(|s| s.name.eq_ignore_ascii_case(&table.name))
            .ok_or_else(|| format!("missing schema for table {}", table.name))?;
        let columns = table
            .columns
            .iter()
            .map(|name| {
                let declared = schema
                    .columns
                    .iter()
                    .find(|c| c.name.eq_ignore_ascii_case(name))
                    .map(|c| c.declared.clone())
                    .unwrap_or_else(|| "TEXT".to_string());
                PlanColumnDef {
                    name: name.clone(),
                    ty: declared,
                    nullable: true,
                }
            })
            .collect();
        create_table_with_ddl(&mut catalog, &table.name, columns, &schema.sql)?;
        loaded.insert(table.name.to_ascii_lowercase());
    }
    // Add every other real table from sqlite_master so the schema-probe shims
    // (sqlite_master, pragma_table_info/index_list/table_list) see the full
    // schema instead of only the fixture-referenced tables. Referenced tables
    // keep their projected columns above; virtual tables carry no parsed
    // columns here and are skipped.
    for schema in schemas.values() {
        if schema.virtual_table || schema.root_page == 0 || schema.columns.is_empty() {
            continue;
        }
        if loaded.contains(&schema.name.to_ascii_lowercase()) {
            continue;
        }
        let columns = schema
            .columns
            .iter()
            .map(|column| PlanColumnDef {
                name: column.name.clone(),
                ty: if column.declared.trim().is_empty() {
                    "TEXT".to_string()
                } else {
                    column.declared.clone()
                },
                nullable: true,
            })
            .collect();
        create_table_with_ddl(&mut catalog, &schema.name, columns, &schema.sql)?;
    }
    // Register indexes and views from sqlite_master (job 00001173) so
    // pragma_index_list and view-backed fixtures see the full schema. Each
    // DDL is applied best-effort: an index on a skipped virtual table or a
    // view whose body the planner cannot lower is left out instead of
    // failing the bench.
    for index in indexes.values() {
        if let Ok(statement) = parse_statement(&index.sql) {
            let _ = jawnql_planner::lowering::apply_ddl(&mut catalog, &statement);
        }
    }
    for view in views.values() {
        if let Ok(statement) = parse_statement(&view.sql) {
            let _ = jawnql_planner::lowering::apply_ddl(&mut catalog, &statement);
        }
    }
    // The schema-probe shim sees the source file's sqlite_master verbatim:
    // every table (internal and virtual ones included), every index (autoindex
    // rows with NULL sql and expression-index SQL), and every view, so schema
    // probes match SQLite instead of the catalog subset the loader models.
    let master_rows: Vec<Vec<jawnql_types::Value>> = master
        .iter()
        .map(|row| row.to_catalog_row())
        .collect();
    catalog.set_sqlite_master_rows(master_rows);
    Ok(catalog)
}

/// Run the bench and return the `jawnql-bench/1` JSON document text.
pub fn run_bench(opts: &BenchOptions) -> Result<String, String> {
    let proc_before = read_proc_sample();
    let start_all = Instant::now();
    let (profile_name, queries) = read_fixture(&opts.queries, &opts.profile)?;
    let db = opts.db.clone();

    let startup_start = Instant::now();
    let mut reader = SqliteReader::open(&db)?;
    let startup_ms = startup_start.elapsed().as_secs_f64() * 1000.0;
    let schemas: BTreeMap<String, crate::sqlite::TableSchema> = reader.tables().clone();
    let views = reader.views().clone();
    let indexes = reader.indexes().clone();
    let master_rows = reader.master_rows().to_vec();

    // Pass 1: which tables and columns the fixture touches.
    let mut table_words: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut table_all_columns: BTreeSet<String> = BTreeSet::new();
    for query in &queries {
        let sql = query_string(query, "sql").unwrap_or_default();
        // Every table source in the SQL, not just the outer FROM: subquery and
        // EXISTS tables must load too or the executor reports EXEC_UNKNOWN_TABLE.
        let mut referenced: Vec<String> = sql_referenced_tables(&sql);
        let all_columns = select_list_has_star(&sql);
        if let Some(samples) = query.get("sample").and_then(|v| v.as_array()) {
            for sample in samples {
                if let Some(table) = sample.get("table").and_then(|v| v.as_str()) {
                    referenced.push(table.to_ascii_lowercase());
                }
            }
        }
        let mut words = identifier_words(&sql);
        if let Some(samples) = query.get("sample").and_then(|v| v.as_array()) {
            for sample in samples {
                for key in ["column", "where"] {
                    if let Some(text) = sample.get(key).and_then(|v| v.as_str()) {
                        words.extend(identifier_words(text));
                    }
                }
            }
        }
        // A referenced view pulls in the tables its body reads, with the body's
        // identifiers as their referenced columns (and all columns when the
        // view selects `*`).
        let mut view_all_columns: BTreeSet<String> = BTreeSet::new();
        let mut seen: BTreeSet<String> = referenced.iter().cloned().collect();
        let mut scan = 0usize;
        while scan < referenced.len() {
            let name = referenced[scan].clone();
            scan += 1;
            let view_sql = match find_view(&views, &name) {
                Some(view) => view.sql.clone(),
                None => continue,
            };
            words.extend(identifier_words(&view_sql));
            let view_star = select_list_has_star(&view_sql);
            for inner in sql_referenced_tables(&view_sql) {
                if view_star {
                    view_all_columns.insert(inner.clone());
                }
                if seen.insert(inner.clone()) {
                    referenced.push(inner);
                }
            }
        }
        for table in referenced {
            if all_columns || view_all_columns.contains(&table) {
                table_all_columns.insert(table.clone());
            }
            table_words.entry(table).or_default().extend(words.iter().cloned());
        }
    }

    // Load each referenced real table with only the columns it needs.
    let mut tables: Vec<Table> = Vec::new();
    let mut table_index: BTreeMap<String, usize> = BTreeMap::new();
    let mut loaded_summary = Map::new();
    for (requested, words) in &table_words {
        let canonical = match find_schema_name(&schemas, requested) {
            Some(name) => name,
            None => continue,
        };
        let schema = &schemas[&canonical];
        if schema.virtual_table || schema.root_page == 0 {
            if schema.virtual_table {
                if let Some(fts) = jawnql_fts::fts_scan::parse_fts5_schema(&schema.sql) {
                    let (rows, rowids) = load_fts_content(&mut reader, &schemas, &fts)?;
                    let column_refs: Vec<&str> = fts.columns.iter().map(|s| s.as_str()).collect();
                    let table = Table::with_rowids(
                        &fts.name,
                        &column_refs,
                        rows,
                        rowids,
                    )
                    .map_err(|e| format!("executor table {}: {e}", fts.name))?;
                    let index = tables.len();
                    table_index.insert(canonical.to_ascii_lowercase(), index);
                    loaded_summary.insert(
                        fts.name.clone(),
                        json!({
                            "columns": table.columns.len(),
                            "rows": table.rows.len(),
                            "fts5": true,
                        }),
                    );
                    tables.push(table);
                }
            }
            continue;
        }
        let wanted = wanted_columns_for(schema, words, table_all_columns.contains(requested));
        let loaded: LoadedTable = reader.load_table(&canonical, &wanted)?;
        let column_names: Vec<String> = loaded.columns.iter().map(|c| c.name.clone()).collect();
        let column_refs: Vec<&str> = column_names.iter().map(|s| s.as_str()).collect();
        let declared_refs: Vec<&str> = loaded.columns.iter().map(|c| c.declared.as_str()).collect();
        let table = Table::with_rowids(&loaded.name, &column_refs, loaded.rows, loaded.rowids)
            .map_err(|e| format!("executor table {}: {e}", loaded.name))?
            .with_column_types(&declared_refs);
        let index = tables.len();
        table_index.insert(canonical.to_ascii_lowercase(), index);
        loaded_summary.insert(
            loaded.name.clone(),
            json!({
                "columns": loaded.columns.len(),
                "rows": table.rows.len(),
            }),
        );
        tables.push(table);
    }

    let catalog = build_catalog(&tables, &schemas, &views, &indexes, &master_rows)?;

    // Run the fixture queries.
    let mut query_results = Map::new();
    let mut pending_gaps = Vec::new();
    let mut query_hashes = Vec::new();
    let (mut ok_count, mut error_count, mut skipped_count, mut pending_count) = (0usize, 0usize, 0usize, 0usize);
    let repeat = opts.repeat.max(1);

    for (index, query) in queries.iter().enumerate() {
        let name = query_string(query, "name").unwrap_or_else(|| format!("query_{index}"));
        let kind = query_string(query, "kind").unwrap_or_else(|| "query".to_string());
        let sql = query_string(query, "sql").unwrap_or_default();
        let optional_table = query_string(query, "optional_table");
        if let Some(optional) = &optional_table {
            if find_schema_name(&schemas, optional).is_none() {
                skipped_count += 1;
                let mut entry = class_result(&kind, "skipped_missing_table", None, None);
                if let Json::Object(map) = &mut entry {
                    map.insert("missing_table".to_string(), json!(optional));
                }
                query_results.insert(name, entry);
                continue;
            }
        }
        if let Some(table) = sql_from_table(&sql) {
            if let Some(canonical) = find_schema_name(&schemas, &table) {
                let schema = &schemas[&canonical];
                if (schema.virtual_table || schema.root_page == 0)
                    && !table_index.contains_key(&canonical.to_ascii_lowercase())
                {
                    pending_count += 1;
                    let reason = format!("table {canonical} is a virtual table/view; the engine scan path does not read it yet");
                    pending_gaps.push(json!({"query": name, "code": "VIRTUAL_TABLE", "message": reason}));
                    query_results.insert(
                        name,
                        class_result(&kind, "pending", Some(reason), Some("VIRTUAL_TABLE".to_string())),
                    );
                    continue;
                }
            }
        }
        // Resolve the sample parameters in rowid order.
        let mut params: Vec<String> = Vec::new();
        let mut param_error: Option<String> = None;
        if let Some(samples) = query.get("sample").and_then(|v| v.as_array()) {
            for sample in samples {
                let table_name = sample.get("table").and_then(|v| v.as_str()).unwrap_or("");
                let column_name = sample.get("column").and_then(|v| v.as_str()).unwrap_or("");
                let where_clause = sample.get("where").and_then(|v| v.as_str()).unwrap_or("");
                let format = sample.get("format").and_then(|v| v.as_str());
                let canonical = match find_schema_name(&schemas, table_name) {
                    Some(name) => name,
                    None => {
                        param_error = Some(format!("sample table {table_name} not found"));
                        break;
                    }
                };
                let index = match table_index.get(&canonical.to_ascii_lowercase()) {
                    Some(index) => *index,
                    None => {
                        param_error = Some(format!("sample table {canonical} has no loaded columns"));
                        break;
                    }
                };
                let table = &tables[index];
                let column_index = match table
                    .columns
                    .iter()
                    .position(|c| c.eq_ignore_ascii_case(column_name))
                {
                    Some(pos) => pos,
                    None => {
                        param_error = Some(format!("sample column {canonical}.{column_name} is not loaded"));
                        break;
                    }
                };
                let offset = sample.get("offset").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
                let order = sample.get("order").and_then(|v| v.as_str()).unwrap_or("rowid");
                if !order.eq_ignore_ascii_case("rowid") && !order.trim().is_empty() {
                    param_error = Some(format!("sample order '{order}' is not supported (rowid only)"));
                    break;
                }
                let mut matching = 0usize;
                let mut chosen: Option<Cell> = None;
                for row in &table.rows {
                    let matched = match sample_where_matches(where_clause, row, &table.columns) {
                        Ok(flag) => flag,
                        Err(message) => {
                            param_error = Some(message);
                            break;
                        }
                    };
                    if param_error.is_some() {
                        break;
                    }
                    if matched {
                        if matching == offset {
                            chosen = Some(match row.get(column_index) {
                                Some(Value::Null) | None => Cell::Null,
                                Some(Value::Int(v)) => Cell::Int(*v),
                                Some(Value::Real(v)) => Cell::Real(*v),
                                Some(Value::Text(v)) => Cell::Text(v.clone()),
                                Some(Value::RawText(v)) => Cell::RawText(v.clone()),
                                Some(Value::Blob(v)) => Cell::Blob(v.clone()),
                            });
                            break;
                        }
                        matching += 1;
                    }
                }
                let Some(cell) = chosen else {
                    param_error = Some(format!("sample query returned no value for {table_name}.{column_name}"));
                    break;
                };
                match sql_literal(&cell, format) {
                    Ok(literal) => params.push(literal),
                    Err(message) => {
                        param_error = Some(message);
                        break;
                    }
                }
            }
            if param_error.is_none() {
                if let Some(explicit) = query.get("params").and_then(|v| v.as_array()) {
                    for value in explicit {
                        match value {
                            Json::String(text) => params.push(format!("'{}'", text.replace('\'', "''"))),
                            Json::Number(number) => params.push(number.to_string()),
                            Json::Bool(flag) => params.push(if *flag { "1" } else { "0" }.to_string()),
                            _ => params.push("NULL".to_string()),
                        }
                    }
                }
            }
        }
        if let Some(message) = param_error {
            error_count += 1;
            query_results.insert(name, class_result(&kind, "error", Some(message), None));
            continue;
        }
        let bound_sql = match bind_placeholders(&sql, &params) {
            Ok(sql) => sql,
            Err(message) => {
                error_count += 1;
                query_results.insert(name, class_result(&kind, "error", Some(message), None));
                continue;
            }
        };

        let statement = match parse_statement(&bound_sql) {
            Ok(statement) => statement,
            Err(error) => {
                let status = if error.code == "UNSUPPORTED" { "pending" } else { "error" };
                let reason = format!("{}: {}", error.code, error.message);
                if status == "pending" {
                    pending_count += 1;
                    pending_gaps.push(json!({"query": name, "code": error.code, "message": reason}));
                } else {
                    error_count += 1;
                }
                query_results.insert(name, class_result(&kind, status, Some(reason), Some(error.code.to_string())));
                continue;
            }
        };
        let plan = match lower_statement(&statement) {
            Ok(plan) => plan,
            Err(error) => {
                let code = error.code().to_string();
                let status = if code.contains("UNSUPPORTED") { "pending" } else { "error" };
                let reason = format!("{code}: {error}");
                if status == "pending" {
                    pending_count += 1;
                    pending_gaps.push(json!({"query": name, "code": code, "message": reason}));
                } else {
                    error_count += 1;
                }
                query_results.insert(name, class_result(&kind, status, Some(reason), Some(code)));
                continue;
            }
        };
        let compiled = match compile_plan(&plan, &catalog) {
            Ok(compiled) => compiled,
            Err(error) => {
                let code = error.code().to_string();
                let status = if code.contains("UNSUPPORTED") || code.contains("UNKNOWN") || code.contains("FUNC") {
                    "pending"
                } else {
                    "error"
                };
                let reason = format!("{code}: {error}");
                if status == "pending" {
                    pending_count += 1;
                    pending_gaps.push(json!({"query": name, "code": code.clone(), "message": reason}));
                } else {
                    error_count += 1;
                }
                query_results.insert(name, class_result(&kind, status, Some(reason), Some(code)));
                continue;
            }
        };
        let warm = match execute(&compiled.plan, &tables) {
            Ok(rows) => rows,
            Err(error) => {
                let code = error.code().to_string();
                let status = if code.contains("UNSUPPORTED") || code.contains("UNKNOWN") || code.contains("FUNC") {
                    "pending"
                } else {
                    "error"
                };
                let reason = format!("{code}: {error}");
                if status == "pending" {
                    pending_count += 1;
                    pending_gaps.push(json!({"query": name, "code": code.clone(), "message": reason}));
                } else {
                    error_count += 1;
                }
                query_results.insert(name, class_result(&kind, status, Some(reason), Some(code)));
                continue;
            }
        };
        let mut timings = Vec::with_capacity(repeat);
        let mut run_error: Option<String> = None;
        for _ in 0..repeat {
            let start = Instant::now();
            if let Err(error) = execute(&compiled.plan, &tables) {
                run_error = Some(format!("{}: {}", error.code(), error));
                break;
            }
            timings.push(start.elapsed().as_secs_f64() * 1000.0);
        }
        if let Some(message) = run_error {
            error_count += 1;
            query_results.insert(name, class_result(&kind, "error", Some(message), None));
            continue;
        }
        let (rows_count, digest) = rows_digest(&warm);
        ok_count += 1;
        query_hashes.push(json!({"name": name, "rows": rows_count, "result_sha256": digest}));
        let mut entry = class_result(&kind, "ok", None, None);
        if let Json::Object(map) = &mut entry {
            map.insert("rows".to_string(), json!(rows_count));
            map.insert("result_sha256".to_string(), json!(digest));
            if opts.export_rows {
                map.insert("result_rows".to_string(), rows_to_json(&warm));
            }
            map.insert("runs".to_string(), json!(timings.len()));
            map.insert("latency".to_string(), latency_stats(&timings));
            let order = order_info(&sql);
            if !order.present {
                map.insert("order_unspecified".to_string(), json!(true));
            } else if let Some(column) = order.column {
                let has_ties = sql_from_table(&sql)
                    .and_then(|table| find_schema_name(&schemas, &table))
                    .and_then(|canonical| table_index.get(&canonical.to_ascii_lowercase()).copied())
                    .map(|index| table_has_duplicate_column(&tables[index], &column))
                    .unwrap_or(false);
                if has_ties {
                    map.insert("order_ties".to_string(), json!(true));
                }
            }
        }
        query_results.insert(name, entry);
    }

    // Writes measurement (engine durable group-commit path).
    let writes_start = Instant::now();
    let writes_result = match run_writes(opts.writes) {
        Ok(value) => value,
        Err(message) => json!({"status": "error", "ops": opts.writes, "error": message}),
    };
    let dml_result = match run_sampled_dml(opts.writes) {
        Ok(value) => value,
        Err(message) => json!({"status": "error", "ops": opts.writes.min(8), "error": message}),
    };
    let writes_ms = writes_start.elapsed().as_secs_f64() * 1000.0;
    let _ = writes_ms;

    let proc_after = read_proc_sample();
    let wall_ms = start_all.elapsed().as_secs_f64() * 1000.0;
    let status_text = fs::read_to_string("/proc/self/status").unwrap_or_default();
    let cpu_ms = (proc_after.cpu_ticks.saturating_sub(proc_before.cpu_ticks)) as f64 * 10.0;
    let cpu_user_ms = 0.0;
    let cpu_sys_ms = 0.0;
    let disk_write_bytes = match (proc_before.write_bytes, proc_after.write_bytes) {
        (Some(a), Some(b)) => Some(b.saturating_sub(a)),
        _ => None,
    };
    let disk_write_calls = match (proc_before.write_calls, proc_after.write_calls) {
        (Some(a), Some(b)) => Some(b.saturating_sub(a)),
        _ => None,
    };
    let ctxt = match (proc_before.voluntary_ctxt_switches, proc_after.voluntary_ctxt_switches) {
        (Some(a), Some(b)) => Some(b.saturating_sub(a)),
        _ => None,
    };
    let rss_peak_mb = opt_kb(&status_text, "VmHWM:");
    let rss_end_mb = opt_kb(&status_text, "VmRSS:");
    let threads = opt_int(&status_text, "Threads:");
    let source_bytes = fs::metadata(&db).map(|m| m.len()).unwrap_or(0);

    let partial = pending_count > 0 || error_count > 0 || writes_result.get("status").and_then(|v| v.as_str()) != Some("ok");
    let report = json!({
        "schema": "jawnql-bench/1",
        "engine": "jawnql",
        "engine_version": jawnql_types::BUILD_VERSION,
        "partial": partial,
        "label": profile_name,
        "source_db": db.display().to_string(),
        "queries_file": opts.queries.display().to_string(),
        "profile": profile_name,
        "repeat": repeat,
        "writes_ops": opts.writes,
        "engine_path": "jawnql-sql-parser -> jawnql-planner lowering -> jawnql-exec in-memory table scan/filter/project/order/limit (SQLite copy read by jawnql-bench sqlite reader; storage-backed page cursor pending)",
        "startup_ms": startup_ms,
        "storage": {
            "status": "pending",
            "source_db_bytes": source_bytes,
            "loaded_tables": loaded_summary,
            "note": "the bench loads the SQLite copy into in-memory executor tables; a built jawnql store size comparison is pending the slice 10 store import/migration path",
        },
        "queries": query_results,
        "writes": writes_result,
        "dml": dml_result,
        "power": {
            "status": "partial",
            "cpu_ms": cpu_ms,
            "cpu_user_ms": cpu_user_ms,
            "cpu_sys_ms": cpu_sys_ms,
            "wall_ms": wall_ms,
            "voluntary_ctxt_switches": ctxt,
            "disk_write_bytes": disk_write_bytes,
            "disk_write_calls": disk_write_calls,
            "idle_wakeups": 0,
            "network_bytes": 0,
            "note": "CPU/wall/context/disk from /proc around the whole bench; the SQLite-row hash path and durable writes are exercised, fsync per batch is recorded with the writes measurement",
        },
        "memory": {
            "rss_peak_mb": rss_peak_mb,
            "rss_end_mb": rss_end_mb,
            "threads": threads,
        },
        "correctness": {
            "queries_total": queries.len(),
            "queries_ok": ok_count,
            "queries_skipped": skipped_count,
            "queries_error": error_count,
            "queries_pending": pending_count,
            "errors": error_count,
            "query_hashes": query_hashes,
        },
        "pending_gaps": pending_gaps,
    });
    let text = serde_json::to_string(&report).map_err(|e| format!("cannot encode bench JSON: {e}"))?;
    Ok(text)
}

/// Human summary of the bench document (the CLI prints JSON with `--json`).
pub fn summary_line(report_json: &str) -> String {
    let Ok(value) = serde_json::from_str::<Json>(report_json) else {
        return "jawnql bench: invalid report".to_string();
    };
    let profile = value.get("profile").and_then(|v| v.as_str()).unwrap_or("?");
    let correctness = value.get("correctness").cloned().unwrap_or(Json::Null);
    format!(
        "jawnql bench profile {profile}: ok={} pending={} error={} skipped={}",
        correctness.get("queries_ok").and_then(|v| v.as_u64()).unwrap_or(0),
        correctness.get("queries_pending").and_then(|v| v.as_u64()).unwrap_or(0),
        correctness.get("queries_error").and_then(|v| v.as_u64()).unwrap_or(0),
        correctness.get("queries_skipped").and_then(|v| v.as_u64()).unwrap_or(0),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(s: &str) -> Value {
        Value::Text(s.to_string())
    }

    #[test]
    fn canonical_json_matches_json_pp_ascii_bytes() {
        let rows = vec![
            vec![Value::Int(1), text("payment_x"), Value::Null],
            vec![Value::Int(2), text("h\u{e9}llo"), text("a\"b\\c")],
        ];
        let encoded = rows_canonical_json(&rows);
        // JSON::PP->ascii escapes the raw UTF-8 bytes of e-acute as \u00c3\u00a9.
        assert_eq!(
            encoded,
            "[[1,\"payment_x\",null],[2,\"h\\u00c3\\u00a9llo\",\"a\\\"b\\\\c\"]]"
        );
        let (rows_count, digest) = rows_digest(&rows);
        assert_eq!(rows_count, 2);
        assert_eq!(digest.len(), 64);
    }

    #[test]
    fn rows_to_json_keeps_values_and_storage_classes() {
        let rows = vec![
            vec![Value::Int(1), text("alpha"), Value::Null],
            vec![Value::Real(2.5), Value::Blob(vec![65, 66])],
        ];
        let exported = rows_to_json(&rows);
        assert_eq!(exported, json!([[1, "alpha", null], [2.5, "AB"]]));
    }

    #[test]
    fn binary_text_bytes_stay_byte_exact_in_canonical_json_and_rows() {
        // SQLite TEXT with invalid UTF-8 is carried as Value::RawText bytes
        // (TEXT storage class, job 00001272): the canonical JSON (hash input)
        // escapes them as \u00xx and the exported row value is Latin-1,
        // matching what Perl's SQLite byte strings see through JSON::PP ascii.
        let rows = vec![vec![Value::RawText(vec![0xff, 0x00, 0xfe])]];
        assert_eq!(
            rows_canonical_json(&rows),
            "[[\"\\u00ff\\u0000\\u00fe\"]]"
        );
        let exported = rows_to_json(&rows);
        let encoded = serde_json::to_string(&exported).unwrap();
        assert!(encoded.contains("\u{ff}"), "latin-1 chars: {encoded}");
        assert!(!encoded.contains('\u{fffd}'), "no replacement char: {encoded}");
    }

    #[test]
    fn escapes_controls_and_high_bytes_like_json_pp() {
        let bytes = [0x01u8, 0x08, 0x0c, b'\n', b'\r', b'\t', 0x7f, 0x80, 0xff];
        let escaped = escape_jsonpp_ascii(&bytes);
        assert_eq!(escaped, "\\u0001\\b\\f\\n\\r\\t\x7f\\u0080\\u00ff");
    }

    #[test]
    fn binds_placeholders_outside_strings_and_identifiers() {
        let sql = "SELECT \"?\" FROM t WHERE a = ? AND b = '?' /* ? */ -- ?\nLIMIT ?";
        let bound = bind_placeholders(sql, &["'x'".to_string(), "2".to_string()]).unwrap();
        assert_eq!(
            bound,
            "SELECT \"?\" FROM t WHERE a = 'x' AND b = '?' /* ? */ -- ?\nLIMIT 2"
        );
        assert!(bind_placeholders("SELECT ?", &[]).is_err());
    }

    #[test]
    fn extracts_from_table_and_words() {
        assert_eq!(
            sql_from_table("SELECT uuid, app FROM appointments WHERE app = ? ORDER BY timestamp DESC LIMIT 20").as_deref(),
            Some("appointments")
        );
        assert_eq!(sql_from_table("SELECT \"end\" FROM \"chunk\"").as_deref(), Some("chunk"));
        let words = identifier_words("SELECT id, setting FROM settings WHERE setting LIKE 'payment%' LIMIT 50");
        assert!(words.contains("setting"));
        assert!(words.contains("id"));
    }

    #[test]
    fn verbatim_sqlite_master_rows_drive_schema_probes() {
        let mut schemas = BTreeMap::new();
        schemas.insert(
            "appointments".to_string(),
            crate::sqlite::TableSchema {
                name: "appointments".to_string(),
                root_page: 2,
                virtual_table: false,
                sql: "CREATE TABLE appointments (uuid TEXT, app TEXT)".to_string(),
                columns: vec![
                    crate::sqlite::ColumnInfo {
                        name: "uuid".to_string(),
                        declared: "TEXT".to_string(),
                        rowid_alias: false,
                    },
                    crate::sqlite::ColumnInfo {
                        name: "app".to_string(),
                        declared: "TEXT".to_string(),
                        rowid_alias: false,
                    },
                ],
            },
        );
        let master = vec![
            crate::sqlite::MasterRow {
                kind: "table".to_string(),
                name: "appointments".to_string(),
                table_name: "appointments".to_string(),
                root_page: Some(2),
                sql: Some("CREATE TABLE appointments (uuid TEXT, app TEXT)".to_string()),
            },
            crate::sqlite::MasterRow {
                kind: "index".to_string(),
                name: "idx_appointments_lower_app".to_string(),
                table_name: "appointments".to_string(),
                root_page: Some(3),
                sql: Some("CREATE INDEX idx_appointments_lower_app ON appointments (lower(app))".to_string()),
            },
            crate::sqlite::MasterRow {
                kind: "index".to_string(),
                name: "sqlite_autoindex_appointments_1".to_string(),
                table_name: "appointments".to_string(),
                root_page: Some(4),
                sql: None,
            },
            crate::sqlite::MasterRow {
                kind: "table".to_string(),
                name: "sqlite_sequence".to_string(),
                table_name: "sqlite_sequence".to_string(),
                root_page: Some(5),
                sql: Some("CREATE TABLE sqlite_sequence(name,seq)".to_string()),
            },
            crate::sqlite::MasterRow {
                kind: "view".to_string(),
                name: "unlowerable_view".to_string(),
                table_name: "unlowerable_view".to_string(),
                root_page: Some(0),
                sql: Some("CREATE VIEW unlowerable_view AS SELECT 1 AS x".to_string()),
            },
        ];
        // No structured indexes or lowerable views: the probes see the source
        // file's sqlite_master verbatim (autoindex NULL sql, expression SQL,
        // internal tables and views the catalog cannot model).
        let catalog = build_catalog(&[], &schemas, &BTreeMap::new(), &BTreeMap::new(), &master).unwrap();
        let tables: Vec<Table> = Vec::new();
        let run = |sql: &str| -> Vec<Vec<Value>> {
            let statement = parse_statement(sql).unwrap();
            let plan = lower_statement(&statement).unwrap();
            let compiled = compile_plan(&plan, &catalog).unwrap();
            execute(&compiled.plan, &tables).unwrap()
        };
        let total = run("select count(*) from sqlite_master");
        assert_eq!(total[0][0], Value::Int(5));
        let grouped = run("select type, count(*) from sqlite_master group by type order by type");
        assert_eq!(
            grouped,
            vec![
                vec![text("index"), Value::Int(2)],
                vec![text("table"), Value::Int(2)],
                vec![text("view"), Value::Int(1)],
            ]
        );
        let expression = run(
            "select name from sqlite_master where type = 'index' and sql like '%lower(%' order by name",
        );
        assert_eq!(expression, vec![vec![text("idx_appointments_lower_app")]]);
        let autoindex = run("select name from sqlite_master where sql is null");
        assert_eq!(autoindex, vec![vec![text("sqlite_autoindex_appointments_1")]]);
        // The structured catalog still answers pragma_table_info for the loaded table.
        let columns = run("select name from pragma_table_info('appointments') order by cid");
        assert_eq!(columns, vec![vec![text("uuid")], vec![text("app")]]);
    }

    #[test]
    fn referenced_tables_include_subquery_join_and_comma_sources() {
        assert_eq!(
            sql_referenced_tables(
                "select app from appointments where app in (select app from settings where setting = 'pos' limit 5) limit 20"
            ),
            vec!["appointments".to_string(), "settings".to_string()]
        );
        assert_eq!(
            sql_referenced_tables(
                "select count(*) as n from journal j where (j.source_kind='money' and not exists (select 1 from warehouse w where w.uuid = j.source_uuid)) or (j.source_kind='transfer' and not exists (select 1 from warehouse w where w.uuid = j.source_uuid))"
            ),
            vec![
                "journal".to_string(),
                "warehouse".to_string(),
                "warehouse".to_string()
            ]
        );
        assert_eq!(
            sql_referenced_tables(
                "select a.uuid from appointments a join journal j on j.uuid = a.uuid"
            ),
            vec!["appointments".to_string(), "journal".to_string()]
        );
        assert_eq!(
            sql_referenced_tables(
                "select uuid from appointments a, journal j where a.uuid = j.uuid"
            ),
            vec!["appointments".to_string(), "journal".to_string()]
        );
        assert_eq!(
            sql_referenced_tables("update settings set value = 'x' where name = 'pos'"),
            vec!["settings".to_string()]
        );
        assert_eq!(
            sql_referenced_tables(
                "select count(*) from appointments where data not like '%from journal%' -- from warehouse"
            ),
            vec!["appointments".to_string()]
        );
        assert!(sql_referenced_tables("select key, value from json_each('{\"a\":1}') limit 5").is_empty());
        assert!(sql_referenced_tables("select name from pragma_table_info('appointments')").is_empty());
        assert_eq!(
            sql_referenced_tables(
                "select a.uuid from main.appointments a where exists (select 1 from \"journal\" j where j.uuid = a.uuid)"
            ),
            vec!["appointments".to_string(), "journal".to_string()]
        );
    }

    #[test]
    fn view_references_resolve_to_underlying_tables() {
        let mut views = BTreeMap::new();
        views.insert(
            "appointment_names".to_string(),
            crate::sqlite::ViewSchema {
                name: "appointment_names".to_string(),
                sql: "CREATE VIEW appointment_names AS SELECT a.uuid, s.value FROM appointments a JOIN settings s ON s.name = a.app".to_string(),
            },
        );
        let view = find_view(&views, "APPOINTMENT_NAMES").unwrap();
        assert_eq!(view.name, "appointment_names");
        assert_eq!(
            sql_referenced_tables(&view.sql),
            vec!["appointments".to_string(), "settings".to_string()]
        );
        assert!(find_view(&views, "missing").is_none());
    }

    #[test]
    fn select_list_star_is_distinct_from_count_star() {
        assert!(!select_list_has_star("SELECT count(*) FROM appointments;"));
        assert!(!select_list_has_star("SELECT count(*), max(id) FROM appointments WHERE x = 'a*b'"));
        assert!(!select_list_has_star("SELECT \"*\" FROM appointments"));
        assert!(select_list_has_star("SELECT * FROM appointments"));
        assert!(select_list_has_star("SELECT app, t.* FROM appointments t"));
    }

    #[test]
    fn no_column_query_still_projects_a_table_column() {
        let schema = crate::sqlite::TableSchema {
            name: "appointments".to_string(),
            root_page: 2,
            virtual_table: false,
            sql: String::new(),
            columns: vec![
                crate::sqlite::ColumnInfo {
                    name: "uuid".to_string(),
                    declared: "TEXT".to_string(),
                    rowid_alias: false,
                },
                crate::sqlite::ColumnInfo {
                    name: "id".to_string(),
                    declared: "INTEGER".to_string(),
                    rowid_alias: true,
                },
            ],
        };
        let words: BTreeSet<String> = ["select", "count", "appointments"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let wanted = wanted_columns_for(&schema, &words, false);
        assert!(wanted.contains("id"), "no-column query keeps a cheap column");
        assert!(!wanted.contains("uuid"));
        let all = wanted_columns_for(&schema, &words, true);
        assert!(all.contains("uuid") && all.contains("id"));
        let referenced: BTreeSet<String> = ["uuid"].iter().map(|s| s.to_string()).collect();
        let only = wanted_columns_for(&schema, &referenced, false);
        assert!(only.contains("uuid") && !only.contains("id"));
    }

    #[test]
    fn sample_where_matches_is_not_null_and_length() {
        let columns = vec!["name".to_string(), "note".to_string()];
        let row = vec![text("alpha"), Value::Null];
        assert!(sample_where_matches("name IS NOT NULL", &row, &columns).unwrap());
        assert!(!sample_where_matches("note IS NOT NULL", &row, &columns).unwrap());
        assert!(sample_where_matches("name IS NOT NULL AND length(name) > 0", &row, &columns).unwrap());
        assert!(!sample_where_matches("name IS NOT NULL AND length(name) > 5", &row, &columns).unwrap());
    }

    #[test]
    fn latency_stats_nearest_rank() {
        let stats = latency_stats(&[4.0, 1.0, 3.0, 2.0, 5.0]);
        assert_eq!(stats["p50_ms"], json!(3.0));
        assert_eq!(stats["p95_ms"], json!(5.0));
        assert_eq!(stats["min_ms"], json!(1.0));
        assert_eq!(stats["max_ms"], json!(5.0));
        assert_eq!(stats["runs"], json!(5));
    }

    #[test]
    fn sampled_dml_shapes_verify_final_state() {
        let dml = run_sampled_dml(4).unwrap();
        assert_eq!(dml["status"], json!("ok"));
        assert_eq!(dml["shapes"]["settings_upsert"]["verified"], json!(true));
        assert_eq!(
            dml["shapes"]["appointments_insert_update_delete"]["verified"],
            json!(true)
        );
        assert_eq!(dml["shapes"]["cache_put_delete"]["verified"], json!(true));
    }

    #[test]
    fn catalog_includes_unreferenced_tables_for_schema_probes() {
        let mut schemas = BTreeMap::new();
        schemas.insert(
            "appointments".to_string(),
            crate::sqlite::TableSchema {
                name: "appointments".to_string(),
                root_page: 2,
                virtual_table: false,
                sql: String::new(),
                columns: vec![
                    crate::sqlite::ColumnInfo {
                        name: "uuid".to_string(),
                        declared: "TEXT".to_string(),
                        rowid_alias: false,
                    },
                    crate::sqlite::ColumnInfo {
                        name: "timestamp".to_string(),
                        declared: "VARCHAR(25)".to_string(),
                        rowid_alias: false,
                    },
                ],
            },
        );
        let mut views = BTreeMap::new();
        views.insert(
            "appointment_names".to_string(),
            crate::sqlite::ViewSchema {
                name: "appointment_names".to_string(),
                sql: "CREATE VIEW appointment_names AS SELECT uuid FROM appointments".to_string(),
            },
        );
        let mut indexes = BTreeMap::new();
        indexes.insert(
            "idx_appointments_timestamp".to_string(),
            crate::sqlite::IndexSchema {
                name: "idx_appointments_timestamp".to_string(),
                table: "appointments".to_string(),
                sql: "CREATE INDEX idx_appointments_timestamp ON appointments (timestamp)".to_string(),
            },
        );
        // No fixture-referenced tables loaded: the schema probes still see the
        // SQLite copy's full catalog instead of returning 0 rows.
        let catalog = build_catalog(&[], &schemas, &views, &indexes, &[]).unwrap();
        let tables: Vec<Table> = Vec::new();
        let run = |sql: &str| -> Vec<Vec<Value>> {
            let statement = parse_statement(sql).unwrap();
            let plan = lower_statement(&statement).unwrap();
            let compiled = compile_plan(&plan, &catalog).unwrap();
            execute(&compiled.plan, &tables).unwrap()
        };
        let master = run("select count(*) from sqlite_master");
        assert_eq!(master[0][0], Value::Int(3), "table + index + view");
        let index_names = run("select name from pragma_index_list('appointments')");
        assert_eq!(
            index_names,
            vec![vec![Value::Text("idx_appointments_timestamp".to_string())]]
        );
        let view_rows = run("select name from sqlite_master where type = 'view'");
        assert_eq!(
            view_rows,
            vec![vec![Value::Text("appointment_names".to_string())]]
        );
        let columns = run("select name from pragma_table_info('appointments') order by cid");
        let names: Vec<String> = columns
            .iter()
            .map(|row| match &row[0] {
                Value::Text(name) => name.clone(),
                other => panic!("expected text column name, got {other:?}"),
            })
            .collect();
        assert_eq!(names, vec!["uuid".to_string(), "timestamp".to_string()]);
    }
}
