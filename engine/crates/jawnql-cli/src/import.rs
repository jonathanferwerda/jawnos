//! `jawnql import-bundle` — import a `jawnql-import-sqlite/1` migration bundle
//! into the encrypted durable transaction store ([`jawnql_txn`]) and verify
//! every table's rows on read-back (jawnql slice 10 part 2, job 00000710;
//! job 00001355; docs/jawnql.md).
//!
//! The Perl importer (`scripts/jawnql_import_sqlite.pl`) writes the bundle:
//! `manifest.json` (schema hash, per-table row count and SHA-256 row hash,
//! columns), `data/<table>.jsonl` (one canonical typed row per line) and
//! `schema.sql`/`objects.json`. This module turns each typed cell into the
//! [`jawnql_types::Value`] model and writes every row into the **same store
//! format `jawnqld` opens** — a `jawnql_txn` [`DurableTxnStore`] recovered into
//! its MVCC collections:
//!
//! * **Collections, not a page format of our own.** A table import
//!   names one collection (the SQL table name); each row is one `(collection,
//!   key)` transaction write whose value is the row's JSON object (`{"column":
//!   value}`), the shape the service IR scan serves. A rowid table's key is
//!   its integer rowid; a WITHOUT ROWID table's key is `row-<digest>` of
//!   the canonical row line. Rows are packed into transaction pages up to the
//!   durable page payload (`IMPORT_PAGE_SIZE`, 32 KiB), so importing a house
//!   copy is one commit per packed page, not one fsync per row.
//! * **Typed values.** INTEGER and REAL are JSON numbers, TEXT a JSON string,
//!   NULL null; a BLOB cell is `{"$bytes":"<hex>"}` and a non-finite REAL is
//!   `{"$real":"inf"|"-inf"|"nan"}` so read-back restores every typed cell
//!   exactly (a plain JSON string is always TEXT). The service IR row layer has
//!   no bytes or non-finite-number cell, so a BLOB is served to `jawnqld`
//!   clients as that tagged JSON text (`{"$bytes":"00ff"}`).
//! * **Catalog page.** Page 2 is a `Catalog` page holding `jawnql-import-store/1`
//!   JSON: the bundle schema hash and, per table, its row count, row hash,
//!   columns and rowid flag. `DurableTxnStore::recover` skips non-`BtreeLeaf`
//!   pages, so the catalog never looks like a transaction cell.
//! * **Verification.** After import the store is reopened through
//!   `DurableTxnStore` (the same recovery `jawnqld` runs), every table's rows
//!   are read from its collection, reconstructed into the canonical typed row
//!   line and hashed; the row count, row hash and rowid flag must equal both the
//!   catalog and the bundle manifest. `--verify-only` runs the same read-back
//!   without importing. A mismatch is named by table and field and exits 1.
//!
//! Real [`jawnql_types::Value`] types are stored, not just JSON text: integer
//! 64-bit values, IEEE floats (re-formatted to the bundle's `%.17g` text for the
//! hash), UTF-8 text and raw blob bytes.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use jawnql_page::{
    decode_payload, encode_payload, PageType, PayloadHeader, PAYLOAD_FLAG_LEAF,
    PAYLOAD_HEADER_LEN,
};
use jawnql_storage::{max_payload_size, Store, StoreOptions};
use jawnql_txn::durable::{DurableOptions, DurableTxnStore};
use jawnql_txn::Isolation;
use jawnql_types::{Row, Value};
use serde_json::{json, Value as Json};
use sha2::{Digest, Sha256};

use crate::cli_args::{parse, Parsed};
use crate::store::{load_key, Outcome};

/// Bundle format written by `scripts/jawnql_import_sqlite.pl`.
pub const BUNDLE_SCHEMA: &str = "jawnql-import-sqlite/1";
/// Catalog format written into page 2 of the imported store.
pub const IMPORT_SCHEMA: &str = "jawnql-import-store/1";
/// Page number of the catalog (superblocks occupy pages 0 and 1).
pub const CATALOG_PAGE: u64 = 2;
/// Page size of a store `import-bundle` creates: the same 32 KiB durable page
/// `StateFs` uses, so one transaction page holds one large house row. The page
/// size lives in the superblock, so `jawnqld` opens the file with its own
/// options.
pub const IMPORT_PAGE_SIZE: usize = 32 * 1024;
/// JSON key carrying a BLOB cell's hex bytes in an imported row object; a plain
/// JSON string is always TEXT.
const BLOB_TAG: &str = "$bytes";
/// JSON key carrying a non-finite REAL (`inf`, `-inf`, `nan`), which a JSON
/// number cannot express.
const REAL_TAG: &str = "$real";
/// A transaction cell's fixed header (magic, version, write count) and one
/// write's length prefixes (collection, key, value) and delete tag.
const TXN_CELL_HEADER: usize = 9;
const TXN_WRITE_OVERHEAD: usize = 13;

fn page_chunk_cap(page_size: usize) -> usize {
    let payload = max_payload_size(page_size);
    if payload <= 40 {
        0
    } else {
        // 32-byte payload header + one 2-byte cell pointer.
        payload - 34
    }
}

fn encode_page(page_size: usize, page_type: PageType, chunk: &[u8]) -> Result<Vec<u8>, String> {
    let header = PayloadHeader {
        page_type,
        flags: PAYLOAD_FLAG_LEAF,
        cell_count: 0,
        cell_content_start: 0,
        free_space_end: 0,
        fragmented_free_bytes: 0,
        reserved: 0,
        collection_id: 0,
        page_lsn: 0,
        page_generation: 0,
    };
    encode_payload(max_payload_size(page_size), &header, &[chunk.to_vec()])
        .map_err(|e| format!("page encode: {e}"))
}

fn decode_page_chunk(payload: &[u8]) -> Result<Vec<u8>, String> {
    let parsed = decode_payload(payload).map_err(|e| format!("page decode: {e}"))?;
    Ok(parsed.cells.into_iter().next().unwrap_or_default())
}

pub const USAGE: &str = "\
jawnql — the JawnOS database admin tool

usage:
  jawnql import-bundle --bundle DIR --db PATH [--verify-only] [--json]
                       [--key-file PATH | --key-hex HEX]

  --bundle DIR     a jawnql-import-sqlite/1 migration bundle
  --db PATH        the encrypted jawnql store to create (or verify)
  --verify-only    skip the import and verify the imported rows against the bundle
  --key-file PATH | --key-hex HEX
                   the 32-byte house key (64 hex characters)
  --json           print the report as JSON
";

const VALUE_FLAGS: &[&str] = &["bundle", "db", "key-file", "key-hex"];
const SWITCH_FLAGS: &[&str] = &["json", "verify-only", "help"];

fn ok(stdout: String) -> Outcome {
    Outcome { code: 0, stdout, stderr: String::new() }
}

fn fail(message: impl Into<String>) -> Outcome {
    Outcome { code: 1, stdout: String::new(), stderr: format!("jawnql: {}\n", message.into()) }
}

fn usage(message: impl Into<String>) -> Outcome {
    Outcome {
        code: 2,
        stdout: String::new(),
        stderr: format!("jawnql: {}\n\n{}", message.into(), USAGE),
    }
}

/// One column from the bundle manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnSpec {
    pub name: String,
    pub declared_type: String,
    pub notnull: u32,
    pub pk: u32,
}

/// One table from the bundle manifest.
#[derive(Debug, Clone)]
pub struct TableSpec {
    pub name: String,
    pub file: String,
    pub row_count: u64,
    pub row_hash: String,
    pub file_sha256: String,
    pub rowid: bool,
    pub columns: Vec<ColumnSpec>,
}

/// The parsed bundle manifest.
#[derive(Debug, Clone)]
pub struct Manifest {
    pub schema: String,
    pub schema_hash: String,
    pub partial: bool,
    pub normalizer: String,
    pub tables: BTreeMap<String, TableSpec>,
}

/// One canonical typed cell.
#[derive(Debug, Clone, PartialEq)]
pub enum Cell {
    Null,
    Integer(i64),
    Real(f64),
    Text(String),
    Blob(Vec<u8>),
}

#[derive(Debug, Clone)]
struct RowDoc {
    rowid: Option<i64>,
    values: BTreeMap<String, Cell>,
}

#[derive(Debug, Clone)]
struct StoredTable {
    row_count: u64,
    row_hash: String,
    rowid: bool,
    columns: Vec<ColumnSpec>,
}

/// What import/verify reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub ok: bool,
    pub mode: &'static str,
    pub bundle: String,
    pub db: String,
    pub schema_hash: String,
    pub tables: usize,
    pub rows: u64,
    pub mismatches: Vec<String>,
}

impl Report {
    fn to_json(&self) -> String {
        let mut out = String::new();
        let esc = |s: &str| json_escape(s);
        let mismatches = self
            .mismatches
            .iter()
            .map(|m| format!("\"{}\"", esc(m)))
            .collect::<Vec<_>>()
            .join(",");
        let _ = write!(
            out,
            "{{\"ok\":{},\"mode\":\"{}\",\"bundle\":\"{}\",\"db\":\"{}\",\"schema_hash\":\"{}\",\"tables\":{},\"rows\":{},\"mismatches\":[{}]}}",
            if self.ok { "true" } else { "false" },
            esc(self.mode),
            esc(&self.bundle),
            esc(&self.db),
            esc(&self.schema_hash),
            self.tables,
            self.rows,
            mismatches
        );
        out
    }
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out
}

fn json_str<'a>(v: &'a Json, key: &str) -> Result<&'a str, String> {
    v.get(key)
        .and_then(|x| x.as_str())
        .ok_or_else(|| format!("missing string field '{key}'"))
}

fn parse_columns(v: &Json) -> Result<Vec<ColumnSpec>, String> {
    let arr = v
        .as_array()
        .ok_or_else(|| "columns must be an array".to_string())?;
    let mut out = Vec::with_capacity(arr.len());
    for c in arr {
        out.push(ColumnSpec {
            name: json_str(c, "name")?.to_string(),
            declared_type: c
                .get("type")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_string(),
            notnull: c.get("notnull").and_then(|x| x.as_u64()).unwrap_or(0) as u32,
            pk: c.get("pk").and_then(|x| x.as_u64()).unwrap_or(0) as u32,
        });
    }
    Ok(out)
}

/// Read and validate `manifest.json`.
pub fn parse_manifest(dir: &Path) -> Result<Manifest, String> {
    let path = dir.join("manifest.json");
    let text = fs::read_to_string(&path)
        .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    let v: Json =
        serde_json::from_str(&text).map_err(|e| format!("cannot parse {}: {e}", path.display()))?;
    let schema = json_str(&v, "schema")?.to_string();
    if schema != BUNDLE_SCHEMA {
        return Err(format!(
            "unsupported bundle schema '{schema}' (expected {BUNDLE_SCHEMA})"
        ));
    }
    let schema_hash = json_str(&v, "schema_hash")?.to_string();
    let partial = v.get("partial").and_then(|x| x.as_bool()).unwrap_or(false);
    let normalizer = v
        .get("normalization")
        .and_then(|n| n.get("normalizer"))
        .and_then(|x| x.as_str())
        .unwrap_or("sqlite-storage-class")
        .to_string();
    let tables_v = v
        .get("tables")
        .and_then(|x| x.as_object())
        .ok_or_else(|| "manifest has no tables object".to_string())?;
    let mut tables = BTreeMap::new();
    for (name, tv) in tables_v {
        let columns = parse_columns(
            tv.get("columns")
                .ok_or_else(|| format!("table {name} has no columns"))?,
        )?;
        let spec = TableSpec {
            name: name.clone(),
            file: json_str(tv, "file")?.to_string(),
            row_count: tv
                .get("row_count")
                .and_then(|x| x.as_u64())
                .ok_or_else(|| format!("table {name} has no row_count"))?,
            row_hash: json_str(tv, "row_hash")?.to_string(),
            file_sha256: tv
                .get("file_sha256")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_string(),
            rowid: tv
                .get("rowid")
                .and_then(|x| x.as_u64())
                .map(|n| n != 0)
                .unwrap_or(false),
            columns,
        };
        tables.insert(name.clone(), spec);
    }
    Ok(Manifest { schema, schema_hash, partial, normalizer, tables })
}

fn decode_hex(s: &str) -> Result<Vec<u8>, String> {
    if s.len() % 2 != 0 {
        return Err(format!("odd-length hex string ({} chars)", s.len()));
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let hi = hex_nibble(bytes[i]).ok_or_else(|| "non-hex blob character".to_string())?;
        let lo = hex_nibble(bytes[i + 1]).ok_or_else(|| "non-hex blob character".to_string())?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Ok(out)
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn encode_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

/// Format an `f64` the way the bundle's Perl `sprintf('%.17g', $v)` did, so the
/// canonical row line hashed on read-back matches the manifest's row hash.
pub fn format_f64_17g(value: f64) -> String {
    if value.is_nan() {
        return "nan".to_string();
    }
    if value.is_infinite() {
        return if value < 0.0 { "-inf".to_string() } else { "inf".to_string() };
    }
    if value == 0.0 {
        return "0".to_string();
    }
    let negative = value < 0.0;
    let abs = value.abs();
    let scientific = format!("{:.16e}", abs);
    let (mantissa, exp_text) = scientific
        .split_once('e')
        .unwrap_or((scientific.as_str(), "0"));
    let exp: i32 = exp_text.parse().unwrap_or(0);
    let digits: String = mantissa.chars().filter(|c| *c != '.').collect();
    let digits = digits.trim_end_matches('0');
    let digits = if digits.is_empty() { "0" } else { digits };
    let body = if exp < -4 || exp >= 17 {
        let mut m = String::new();
        let mut chars = digits.chars();
        if let Some(first) = chars.next() {
            m.push(first);
        }
        let rest: String = chars.collect();
        if !rest.is_empty() {
            m.push('.');
            m.push_str(&rest);
        }
        m.push('e');
        m.push(if exp < 0 { '-' } else { '+' });
        let magnitude = exp.unsigned_abs();
        if magnitude < 10 {
            m.push('0');
        }
        let _ = write!(m, "{magnitude}");
        m
    } else if exp >= 0 {
        let int_len = (exp + 1) as usize;
        if digits.len() <= int_len {
            let mut s = digits.to_string();
            for _ in 0..(int_len - digits.len()) {
                s.push('0');
            }
            s
        } else {
            let (int_part, frac_part) = digits.split_at(int_len);
            format!("{int_part}.{frac_part}")
        }
    } else {
        let zeros = "0".repeat((-exp - 1) as usize);
        format!("0.{zeros}{digits}")
    };
    if negative {
        format!("-{body}")
    } else {
        body
    }
}

fn parse_cell(v: &Json) -> Result<Cell, String> {
    let t = json_str(v, "t")?;
    match t {
        "null" => Ok(Cell::Null),
        "integer" => {
            let raw = json_str(v, "v")?;
            let parsed = raw
                .parse::<i64>()
                .map_err(|_| format!("integer cell '{raw}' is not a 64-bit integer"))?;
            Ok(Cell::Integer(parsed))
        }
        "real" => {
            let raw = json_str(v, "v")?;
            let parsed = raw
                .parse::<f64>()
                .map_err(|_| format!("real cell '{raw}' is not a number"))?;
            Ok(Cell::Real(parsed))
        }
        "text" => Ok(Cell::Text(json_str(v, "v")?.to_string())),
        "blob" => Ok(Cell::Blob(decode_hex(json_str(v, "v")?)?)),
        other => Err(format!("unknown typed cell tag '{other}'")),
    }
}

fn parse_row_line(line: &str) -> Result<RowDoc, String> {
    let v: Json = serde_json::from_str(line).map_err(|e| format!("bad row JSON: {e}"))?;
    let rowid = match v.get("rowid") {
        None | Some(Json::Null) => None,
        Some(Json::String(s)) => Some(
            s.parse::<i64>()
                .map_err(|_| format!("rowid '{s}' is not an integer"))?,
        ),
        Some(Json::Number(n)) => Some(
            n.as_i64()
                .ok_or_else(|| "rowid number is not a 64-bit integer".to_string())?,
        ),
        Some(_) => return Err("rowid must be a string or null".to_string()),
    };
    let values_v = v
        .get("values")
        .and_then(|x| x.as_object())
        .ok_or_else(|| "row has no values object".to_string())?;
    let mut values = BTreeMap::new();
    for (name, cell_v) in values_v {
        values.insert(name.clone(), parse_cell(cell_v)?);
    }
    Ok(RowDoc { rowid, values })
}

fn row_from_cells(columns: &[ColumnSpec], cells: &BTreeMap<String, Cell>) -> Result<Row, String> {
    let mut row = Vec::with_capacity(columns.len());
    for col in columns {
        let cell = cells
            .get(&col.name)
            .ok_or_else(|| format!("row is missing column '{}'", col.name))?;
        row.push(match cell {
            Cell::Null => None,
            Cell::Integer(i) => Some(Value::Int(*i)),
            Cell::Real(f) => Some(Value::Float(*f)),
            Cell::Text(s) => Some(Value::Text(s.clone())),
            Cell::Blob(b) => Some(Value::Bytes(b.clone())),
        });
    }
    Ok(row)
}

fn cells_from_row(columns: &[ColumnSpec], row: &Row) -> Result<BTreeMap<String, Cell>, String> {
    if row.len() != columns.len() {
        return Err(format!(
            "decoded row has {} columns, expected {}",
            row.len(),
            columns.len()
        ));
    }
    let mut cells = BTreeMap::new();
    for (col, value) in columns.iter().zip(row.iter()) {
        let cell = match value {
            None | Some(Value::Null) => Cell::Null,
            Some(Value::Int(i)) => Cell::Integer(*i),
            Some(Value::Float(f)) => Cell::Real(*f),
            Some(Value::Text(s)) => Cell::Text(s.clone()),
            Some(Value::Bytes(b)) => Cell::Blob(b.clone()),
            Some(other) => {
                return Err(format!(
                    "column '{}' holds an imported value type that is not part of the SQLite bundle: {other:?}",
                    col.name
                ))
            }
        };
        cells.insert(col.name.clone(), cell);
    }
    Ok(cells)
}

fn cell_json(cell: &Cell) -> Json {
    let mut obj = serde_json::Map::new();
    match cell {
        Cell::Null => {
            obj.insert("t".to_string(), Json::String("null".to_string()));
        }
        Cell::Integer(i) => {
            obj.insert("t".to_string(), Json::String("integer".to_string()));
            obj.insert("v".to_string(), Json::String(i.to_string()));
        }
        Cell::Real(f) => {
            obj.insert("t".to_string(), Json::String("real".to_string()));
            obj.insert("v".to_string(), Json::String(format_f64_17g(*f)));
        }
        Cell::Text(s) => {
            obj.insert("t".to_string(), Json::String("text".to_string()));
            obj.insert("v".to_string(), Json::String(s.clone()));
        }
        Cell::Blob(b) => {
            obj.insert("t".to_string(), Json::String("blob".to_string()));
            obj.insert("v".to_string(), Json::String(encode_hex(b)));
        }
    }
    Json::Object(obj)
}

/// One typed cell as the JSON value an imported row object carries: INTEGER
/// and REAL are JSON numbers, TEXT a string, NULL null; a BLOB is
/// `{"$bytes":"<hex>"}` and a non-finite REAL `{"$real":"inf"}` so read-back
/// restores the typed cell exactly.
fn cell_value_json(cell: &Cell) -> Json {
    match cell {
        Cell::Null => Json::Null,
        Cell::Integer(i) => Json::Number((*i).into()),
        Cell::Real(f) => match serde_json::Number::from_f64(*f) {
            Some(n) => Json::Number(n),
            None => json!({ REAL_TAG: format_f64_17g(*f) }),
        },
        Cell::Text(s) => Json::String(s.clone()),
        Cell::Blob(b) => json!({ BLOB_TAG: encode_hex(b) }),
    }
}

fn cell_from_value_json(column: &str, v: &Json) -> Result<Cell, String> {
    match v {
        Json::Null => Ok(Cell::Null),
        Json::Bool(_) => Err(format!(
            "column '{column}' holds a JSON bool, which no imported cell produces"
        )),
        Json::Number(n) => {
            if let Some(i) = n.as_i64() {
                Ok(Cell::Integer(i))
            } else if let Some(f) = n.as_f64() {
                Ok(Cell::Real(f))
            } else {
                Err(format!(
                    "column '{column}' holds a JSON number that is neither an integer nor a float"
                ))
            }
        }
        Json::String(s) => Ok(Cell::Text(s.clone())),
        Json::Object(map) => {
            if map.len() == 1 {
                if let Some(hex) = map.get(BLOB_TAG).and_then(Json::as_str) {
                    return Ok(Cell::Blob(
                        decode_hex(hex).map_err(|e| format!("column '{column}': {e}"))?,
                    ));
                }
                if let Some(text) = map.get(REAL_TAG).and_then(Json::as_str) {
                    let value = match text {
                        "inf" => f64::INFINITY,
                        "-inf" => f64::NEG_INFINITY,
                        "nan" => f64::NAN,
                        other => other
                            .parse::<f64>()
                            .map_err(|_| format!("column '{column}': bad real tag '{other}'"))?,
                    };
                    return Ok(Cell::Real(value));
                }
            }
            Err(format!("column '{column}' holds a JSON object that is not a typed tag"))
        }
        Json::Array(_) => Err(format!(
            "column '{column}' holds a JSON array, which no imported cell produces"
        )),
    }
}

/// The row's stored value: a flat JSON object of column name to typed value,
/// the shape the service IR scan serves.
fn row_value_json(columns: &[ColumnSpec], cells: &BTreeMap<String, Cell>) -> Result<Vec<u8>, String> {
    let mut obj = serde_json::Map::new();
    for col in columns {
        let cell = cells
            .get(&col.name)
            .ok_or_else(|| format!("row is missing column '{}'", col.name))?;
        obj.insert(col.name.clone(), cell_value_json(cell));
    }
    serde_json::to_vec(&Json::Object(obj)).map_err(|e| format!("row JSON encode: {e}"))
}

fn cells_from_row_json(columns: &[ColumnSpec], value: &Json) -> Result<BTreeMap<String, Cell>, String> {
    let obj = value
        .as_object()
        .ok_or_else(|| "stored row value is not a JSON object".to_string())?;
    if obj.len() != columns.len() {
        return Err(format!(
            "stored row has {} columns, expected {}",
            obj.len(),
            columns.len()
        ));
    }
    let mut cells = BTreeMap::new();
    for col in columns {
        let v = obj
            .get(&col.name)
            .ok_or_else(|| format!("stored row is missing column '{}'", col.name))?;
        cells.insert(col.name.clone(), cell_from_value_json(&col.name, v)?);
    }
    Ok(cells)
}

/// The collection row key for one imported row: a rowid table key is the
/// rowid itself; a WITHOUT ROWID table key is `row-<digest>` of its canonical
/// row line (its primary key makes that unique).
fn imported_row_key(rowid: Option<i64>, canonical: &str) -> String {
    match rowid {
        Some(rid) => rid.to_string(),
        None => {
            let mut h = Sha256::new();
            h.update(canonical.as_bytes());
            let digest = format!("{:x}", h.finalize());
            format!("row-{}", &digest[..32])
        }
    }
}

/// Bytes one row write costs inside a transaction cell: its collection name,
/// key and value plus the encoding overheads, so a batch packs up to the
/// durable page payload before committing.
fn txn_write_cost(collection: &str, key: &str, value_len: usize) -> usize {
    TXN_WRITE_OVERHEAD + collection.len() + key.len() + value_len
}

/// The canonical typed row line: sorted keys, `rowid` (when present) then
/// `values`, each cell `{t, v}`; matches JSON::PP canonical encode of the Perl
/// importer so the row hash is the same on both sides.
pub fn canonical_row_line(
    columns: &[ColumnSpec],
    rowid: Option<i64>,
    cells: &BTreeMap<String, Cell>,
) -> Result<String, String> {
    let mut names: Vec<&str> = columns.iter().map(|c| c.name.as_str()).collect();
    names.sort_unstable();
    let mut values = serde_json::Map::new();
    for name in names {
        let cell = cells
            .get(name)
            .ok_or_else(|| format!("row is missing column '{name}'"))?;
        values.insert(name.to_string(), cell_json(cell));
    }
    // Build the object keys already in canonical order: "rowid" < "values".
    let mut doc = serde_json::Map::new();
    if let Some(rid) = rowid {
        doc.insert("rowid".to_string(), Json::String(rid.to_string()));
    }
    doc.insert("values".to_string(), Json::Object(values));
    serde_json::to_string(&Json::Object(doc)).map_err(|e| format!("cannot encode row: {e}"))
}

fn write_pages(
    store: &mut Store,
    page_size: usize,
    page_type: PageType,
    bytes: &[u8],
) -> Result<Vec<u64>, String> {
    let cap = page_chunk_cap(page_size);
    if cap == 0 {
        return Err("store page chunk cap too small".to_string());
    }
    let mut pages = Vec::new();
    for chunk in bytes.chunks(cap) {
        let payload = encode_page(page_size, page_type, chunk)?;
        let page = store
            .put_page(page_type, &payload)
            .map_err(|e| format!("{}: {}", e.code, e.message))?;
        pages.push(page);
    }
    Ok(pages)
}

fn read_catalog(store: &Store) -> Result<Json, String> {
    let payload = store
        .read_page(CATALOG_PAGE)
        .map_err(|e| format!("catalog page {CATALOG_PAGE}: {}", e.code))?;
    let chunk = decode_page_chunk(&payload)?;
    let header: Json = serde_json::from_slice(&chunk)
        .map_err(|e| format!("catalog pointer page is not JSON: {e}"))?;
    let Some(pages_v) = header.get("catalog_pages") else {
        return Ok(header);
    };
    let pages = pages_v
        .as_array()
        .ok_or_else(|| "catalog_pages must be an array".to_string())?
        .iter()
        .map(|p| p.as_u64().ok_or_else(|| "catalog page number".to_string()))
        .collect::<Result<Vec<u64>, String>>()?;
    let mut bytes = Vec::new();
    for page in pages {
        let payload = store
            .read_page(page)
            .map_err(|e| format!("catalog page {page}: {}", e.code))?;
        bytes.extend_from_slice(&decode_page_chunk(&payload)?);
    }
    serde_json::from_slice(&bytes).map_err(|e| format!("catalog JSON: {e}"))
}

fn table_sha(hasher: &mut Sha256, line: &str) {
    hasher.update(line.as_bytes());
    hasher.update(b"\n");
}

fn read_bundle_rows<F>(
    bundle_dir: &Path,
    spec: &TableSpec,
    mut visit: F,
) -> Result<(u64, String, String), String>
where
    F: FnMut(Option<i64>, Row) -> Result<(), String>,
{
    let path = bundle_dir.join(&spec.file);
    let file = File::open(&path)
        .map_err(|e| format!("table {}: cannot open {}: {e}", spec.name, path.display()))?;
    let mut reader = BufReader::new(file);
    let mut file_hasher = Sha256::new();
    let mut row_hasher = Sha256::new();
    let mut count: u64 = 0;
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader
            .read_line(&mut line)
            .map_err(|e| format!("table {}: read {}: {e}", spec.name, path.display()))?;
        if n == 0 {
            break;
        }
        file_hasher.update(line.as_bytes());
        let trimmed = line.trim_end_matches('\n').trim_end_matches('\r');
        if trimmed.is_empty() {
            continue;
        }
        let doc = parse_row_line(trimmed)
            .map_err(|e| format!("table {}: {e}", spec.name))?;
        if spec.rowid && doc.rowid.is_none() {
            return Err(format!("table {}: row {} has no rowid", spec.name, count + 1));
        }
        if !spec.rowid && doc.rowid.is_some() {
            return Err(format!(
                "table {}: row {} carries a rowid but the manifest says WITHOUT ROWID",
                spec.name,
                count + 1
            ));
        }
        let canonical = canonical_row_line(&spec.columns, doc.rowid, &doc.values)
            .map_err(|e| format!("table {}: {e}", spec.name))?;
        table_sha(&mut row_hasher, &canonical);
        let row = row_from_cells(&spec.columns, &doc.values)
            .map_err(|e| format!("table {}: {e}", spec.name))?;
        visit(doc.rowid, row)?;
        count += 1;
    }
    let file_hex = format!("{:x}", file_hasher.finalize());
    let row_hex = format!("{:x}", row_hasher.finalize());
    if !spec.file_sha256.is_empty() && file_hex != spec.file_sha256 {
        return Err(format!(
            "table {}: bundle file_sha256 mismatch ({} vs {})",
            spec.name, file_hex, spec.file_sha256
        ));
    }
    if count != spec.row_count {
        return Err(format!(
            "table {}: bundle row count {} != manifest {}",
            spec.name, count, spec.row_count
        ));
    }
    if row_hex != spec.row_hash {
        return Err(format!(
            "table {}: bundle row hash {} != manifest {}",
            spec.name, row_hex, spec.row_hash
        ));
    }
    Ok((count, row_hex, file_hex))
}

fn catalog_column_json(columns: &[ColumnSpec]) -> Json {
    Json::Array(
        columns
            .iter()
            .map(|c| {
                json!({
                    "name": c.name,
                    "type": c.declared_type,
                    "notnull": c.notnull,
                    "pk": c.pk,
                })
            })
            .collect(),
    )
}

fn parse_stored_table(name: &str, v: &Json) -> Result<StoredTable, String> {
    Ok(StoredTable {
        row_count: v
            .get("row_count")
            .and_then(|x| x.as_u64())
            .ok_or_else(|| format!("stored table {name} has no row_count"))?,
        row_hash: json_str(v, "row_hash")?.to_string(),
        rowid: v
            .get("rowid")
            .and_then(|x| x.as_u64())
            .map(|n| n != 0)
            .unwrap_or(false),
        columns: parse_columns(
            v.get("columns")
                .ok_or_else(|| format!("stored table {name} has no columns"))?,
        )?,
    })
}

fn verify_store_with_manifest(
    store: &DurableTxnStore,
    manifest: &Manifest,
    bundle_label: &str,
    db_label: &str,
) -> Result<Report, String> {
    let mut mismatches = Vec::new();
    let catalog = read_catalog(store.storage())?;
    let cat_schema = catalog
        .get("schema")
        .and_then(|x| x.as_str())
        .unwrap_or("");
    if cat_schema != IMPORT_SCHEMA {
        mismatches.push(format!(
            "catalog schema mismatch: store '{cat_schema}', expected {IMPORT_SCHEMA}"
        ));
    }
    if json_str(&catalog, "schema_hash").unwrap_or("") != manifest.schema_hash {
        mismatches.push(format!(
            "schema_hash mismatch: store '{}' vs bundle '{}'",
            catalog.get("schema_hash").and_then(|x| x.as_str()).unwrap_or(""),
            manifest.schema_hash
        ));
    }
    let stored_v = catalog
        .get("tables")
        .and_then(|x| x.as_object())
        .ok_or_else(|| "catalog has no tables object".to_string())?;
    let mut stored: BTreeMap<String, StoredTable> = BTreeMap::new();
    for (name, tv) in stored_v {
        stored.insert(name.clone(), parse_stored_table(name, tv)?);
    }
    let mut total_rows: u64 = 0;
    for (name, spec) in &manifest.tables {
        let Some(table) = stored.get(name) else {
            mismatches.push(format!("table {name}: missing from the store catalog"));
            continue;
        };
        if table.row_count != spec.row_count {
            mismatches
                .push(format!("table {name}: catalog row_count {} != manifest {}", table.row_count, spec.row_count));
        }
        if table.row_hash != spec.row_hash {
            mismatches.push(format!(
                "table {name}: catalog row_hash {} != manifest {}",
                table.row_hash, spec.row_hash
            ));
        }
        if table.rowid != spec.rowid {
            mismatches.push(format!("table {name}: catalog rowid flag differs from manifest"));
        }
        if table.columns != spec.columns {
            mismatches.push(format!("table {name}: catalog columns differ from manifest"));
        }
        let mut row_hasher = Sha256::new();
        let mut count: u64 = 0;
        let mut read_error = None;
        for (key, bytes) in store.scan_table(name) {
            let value: Json = match serde_json::from_slice(&bytes) {
                Ok(v) => v,
                Err(e) => {
                    read_error = Some(format!("table {name}: row {key} is not JSON: {e}"));
                    break;
                }
            };
            let cells = match cells_from_row_json(&table.columns, &value) {
                Ok(cells) => cells,
                Err(e) => {
                    read_error = Some(format!("table {name}: row {key}: {e}"));
                    break;
                }
            };
            let rowid = if spec.rowid {
                match key.parse::<i64>() {
                    Ok(rid) => Some(rid),
                    Err(_) => {
                        read_error = Some(format!(
                            "table {name}: row key '{key}' is not an integer rowid"
                        ));
                        break;
                    }
                }
            } else {
                None
            };
            let canonical = match canonical_row_line(&table.columns, rowid, &cells) {
                Ok(line) => line,
                Err(e) => {
                    read_error = Some(format!("table {name}: {e}"));
                    break;
                }
            };
            table_sha(&mut row_hasher, &canonical);
            count += 1;
        }
        if let Some(err) = read_error {
            mismatches.push(err);
            continue;
        }
        let row_hex = format!("{:x}", row_hasher.finalize());
        if count != spec.row_count {
            mismatches.push(format!(
                "table {name}: read-back row_count {count} != manifest {}",
                spec.row_count
            ));
        }
        if row_hex != spec.row_hash {
            mismatches.push(format!(
                "table {name}: read-back row_hash {row_hex} != manifest {}",
                spec.row_hash
            ));
        }
        total_rows += count;
    }
    for name in stored.keys() {
        if !manifest.tables.contains_key(name) {
            mismatches.push(format!("table {name}: stored but not in the bundle manifest"));
        }
    }
    Ok(Report {
        ok: mismatches.is_empty(),
        mode: "verify",
        bundle: bundle_label.to_string(),
        db: db_label.to_string(),
        schema_hash: manifest.schema_hash.clone(),
        tables: manifest.tables.len(),
        rows: total_rows,
        mismatches,
    })
}

/// Import `bundle_dir` into a new encrypted store at `store_path` and verify the
/// rows read back from the store against the bundle manifest.
pub fn import_bundle(
    bundle_dir: &Path,
    store_path: &Path,
    house_key: &[u8; 32],
) -> Result<Report, String> {
    let manifest = parse_manifest(bundle_dir)?;
    if store_path.exists() {
        return Err(format!(
            "database already exists: {} (import-bundle creates a new store)",
            store_path.display()
        ));
    }
    if let Some(parent) = store_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
        }
    }
    let mut store = Store::create(
        store_path,
        house_key,
        0,
        StoreOptions { page_size: IMPORT_PAGE_SIZE, ..StoreOptions::default() },
    )
    .map_err(|e| format!("{}: {}", e.code, e.message))?;
    let page_size = store.options().page_size;
    let placeholder = encode_page(page_size, PageType::Catalog, b"{}")?;
    let catalog_page = store
        .put_page(PageType::Catalog, &placeholder)
        .map_err(|e| format!("{}: {}", e.code, e.message))?;
    if catalog_page != CATALOG_PAGE {
        return Err(format!(
            "catalog page allocated at {catalog_page}, expected {CATALOG_PAGE}"
        ));
    }
    store
        .commit()
        .map_err(|e| format!("catalog placeholder commit: {}", e.code))?;
    drop(store);

    // Rows go into the durable transaction store `jawnqld` opens: one
    // collection per table, one (collection, key) write per row, packed up to
    // the transaction page payload before each commit. The `Catalog` page at
    // page 2 is not a `BtreeLeaf` page, so recovery skips it.
    let mut rows = DurableTxnStore::open_or_create(
        store_path,
        house_key,
        DurableOptions { page_size: IMPORT_PAGE_SIZE, ..DurableOptions::default() },
    )
    .map_err(|e| format!("open {} for rows: {}: {e}", store_path.display(), e.code()))?;
    let limit = max_payload_size(page_size);
    let page_base = PAYLOAD_HEADER_LEN + 2 + TXN_CELL_HEADER;
    if page_base >= limit {
        return Err(format!("store page payload too small ({limit} bytes)"));
    }
    let mut tables_json = serde_json::Map::new();
    let mut total_rows: u64 = 0;
    for (name, spec) in &manifest.tables {
        let mut batch = Some(rows.begin(Isolation::Snapshot));
        let mut used = 0usize;
        let mut packed = 0usize;
        let (count, row_hex, file_hex) = read_bundle_rows(bundle_dir, spec, |rowid, row| {
            let cells = cells_from_row(&spec.columns, &row)
                .map_err(|e| format!("table {name}: {e}"))?;
            let canonical = canonical_row_line(&spec.columns, rowid, &cells)
                .map_err(|e| format!("table {name}: {e}"))?;
            let key = imported_row_key(rowid, &canonical);
            let value = row_value_json(&spec.columns, &cells)
                .map_err(|e| format!("table {name}: row {key}: {e}"))?;
            let cost = txn_write_cost(name, &key, value.len());
            if page_base + cost > limit {
                return Err(format!(
                    "table {name}: row {key} needs {cost} bytes, a transaction page holds {} (row spill is not implemented)",
                    limit - page_base
                ));
            }
            if packed > 0 && page_base + used + cost > limit {
                rows.commit_txn(batch.take().expect("packed batch"))
                    .map_err(|e| format!("table {name}: commit: {}: {e}", e.code()))?;
                batch = Some(rows.begin(Isolation::Snapshot));
                used = 0;
                packed = 0;
            }
            rows.put(batch.as_mut().expect("packed batch"), name, &key, value);
            used += cost;
            packed += 1;
            Ok(())
        })?;
        if packed > 0 {
            rows.commit_txn(batch.take().expect("packed batch"))
                .map_err(|e| format!("table {name}: commit: {}: {e}", e.code()))?;
        }
        let mut t = serde_json::Map::new();
        t.insert("row_count".to_string(), json!(count));
        t.insert("row_hash".to_string(), json!(row_hex));
        t.insert("file_sha256".to_string(), json!(file_hex));
        t.insert("rowid".to_string(), json!(if spec.rowid { 1 } else { 0 }));
        t.insert("columns".to_string(), catalog_column_json(&spec.columns));
        tables_json.insert(name.clone(), Json::Object(t));
        total_rows += count;
    }
    rows.checkpoint()
        .map_err(|e| format!("checkpoint: {}: {e}", e.code()))?;
    drop(rows);

    let mut store = Store::open(store_path, house_key).map_err(|e| {
        format!(
            "reopen {} for the catalog: {}: {}",
            store_path.display(),
            e.code,
            e.message
        )
    })?;
    let catalog = json!({
        "schema": IMPORT_SCHEMA,
        "bundle_schema": manifest.schema,
        "schema_hash": manifest.schema_hash,
        "partial": manifest.partial,
        "normalizer": manifest.normalizer,
        "tables": Json::Object(tables_json),
        "totals": { "tables": manifest.tables.len(), "rows": total_rows },
    });
    let catalog_bytes = serde_json::to_vec(&catalog).map_err(|e| format!("catalog encode: {e}"))?;
    let catalog_pages = write_pages(&mut store, page_size, PageType::Catalog, &catalog_bytes)?;
    let pointer = serde_json::to_vec(&json!({
        "schema": IMPORT_SCHEMA,
        "catalog_pages": catalog_pages,
    }))
    .map_err(|e| format!("catalog pointer encode: {e}"))?;
    let pointer_payload = encode_page(page_size, PageType::Catalog, &pointer)?;
    store
        .update_page(CATALOG_PAGE, PageType::Catalog, &pointer_payload)
        .map_err(|e| format!("catalog update: {}", e.code))?;
    store
        .commit()
        .map_err(|e| format!("catalog commit: {}", e.code))?;
    drop(store);

    // Verify through the same recovery `jawnqld` runs, so a stored row that
    // does not come back (or a store the daemon cannot open) fails here.
    let rows = DurableTxnStore::open_or_create(
        store_path,
        house_key,
        DurableOptions { page_size: IMPORT_PAGE_SIZE, ..DurableOptions::default() },
    )
    .map_err(|e| format!("reopen {}: {}: {e}", store_path.display(), e.code()))?;
    let mut report = verify_store_with_manifest(
        &rows,
        &manifest,
        &bundle_dir.display().to_string(),
        &store_path.display().to_string(),
    )?;
    report.mode = "import";
    Ok(report)
}

/// Verify an already-imported store against `bundle_dir`'s manifest.
pub fn verify_store(
    bundle_dir: &Path,
    store_path: &Path,
    house_key: &[u8; 32],
) -> Result<Report, String> {
    let manifest = parse_manifest(bundle_dir)?;
    if !store_path.exists() {
        return Err(format!("open {}: no such store", store_path.display()));
    }
    let store = DurableTxnStore::open_or_create(
        store_path,
        house_key,
        DurableOptions { page_size: IMPORT_PAGE_SIZE, ..DurableOptions::default() },
    )
    .map_err(|e| format!("open {}: {}: {e}", store_path.display(), e.code()))?;
    verify_store_with_manifest(
        &store,
        &manifest,
        &bundle_dir.display().to_string(),
        &store_path.display().to_string(),
    )
}

fn print_report(report: &Report, as_json: bool) -> Outcome {
    if as_json {
        return Outcome {
            code: if report.ok { 0 } else { 1 },
            stdout: format!("{}\n", report.to_json()),
            stderr: String::new(),
        };
    }
    if report.ok {
        ok(format!(
            "ok - {} {}: {} table(s), {} row(s), schema_hash {}\n",
            report.mode, report.db, report.tables, report.rows, report.schema_hash
        ))
    } else {
        let mut text = format!(
            "mismatch - {} {}: {} table(s), {} row(s)\n",
            report.mode, report.db, report.tables, report.rows
        );
        for m in &report.mismatches {
            let _ = writeln!(text, "  - {m}");
        }
        Outcome { code: 1, stdout: text, stderr: String::new() }
    }
}

fn bundle_and_db(p: &Parsed) -> Result<(PathBuf, PathBuf), String> {
    Ok((
        PathBuf::from(p.require_flag("bundle")?),
        PathBuf::from(p.require_flag("db")?),
    ))
}

/// `jawnql import-bundle --bundle DIR --db PATH ...`
pub fn dispatch(args: &[String]) -> Outcome {
    let parsed = match parse(args, VALUE_FLAGS, SWITCH_FLAGS) {
        Ok(p) => p,
        Err(e) => return usage(e),
    };
    if parsed.switch("help") {
        return ok(USAGE.to_string());
    }
    let (bundle, db) = match bundle_and_db(&parsed) {
        Ok(v) => v,
        Err(e) => return usage(e),
    };
    let key = match load_key(&parsed, "key-file", "key-hex") {
        Ok(k) => k,
        Err(e) => return usage(e),
    };
    let result = if parsed.switch("verify-only") {
        verify_store(&bundle, &db, &key)
    } else {
        import_bundle(&bundle, &db, &key)
    };
    match result {
        Ok(report) => print_report(&report, parsed.switch("json")),
        Err(e) => fail(e),
    }
}

/// Run `import-bundle` over the given arguments and return the outcome.
pub fn run_import(args: &[String]) -> Outcome {
    dispatch(args)
}

// Public helpers used by the CLI tests and by callers that want the typed
// canonical form without the store.
pub fn canonical_cell_json(cell: &Cell) -> Json {
    cell_json(cell)
}

pub fn cell_from_typed_json(v: &Json) -> Result<Cell, String> {
    parse_cell(v)
}

pub fn row_doc_from_line(line: &str) -> Result<(Option<i64>, BTreeMap<String, Cell>), String> {
    let doc = parse_row_line(line)?;
    Ok((doc.rowid, doc.values))
}

pub fn cells_to_row(columns: &[ColumnSpec], cells: &BTreeMap<String, Cell>) -> Result<Row, String> {
    row_from_cells(columns, cells)
}

pub fn row_to_cells(columns: &[ColumnSpec], row: &Row) -> Result<BTreeMap<String, Cell>, String> {
    cells_from_row(columns, row)
}

pub fn stored_catalog_for_test(store: &Store) -> Result<Json, String> {
    read_catalog(store)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cols(names: &[&str]) -> Vec<ColumnSpec> {
        names
            .iter()
            .map(|name| ColumnSpec {
                name: name.to_string(),
                declared_type: String::new(),
                notnull: 0,
                pk: 0,
            })
            .collect()
    }

    #[test]
    fn row_json_restores_every_typed_cell() {
        let columns = cols(&["a", "b", "c", "d", "e", "f", "g"]);
        let mut cells = BTreeMap::new();
        cells.insert("a".to_string(), Cell::Integer(i64::MIN));
        cells.insert("b".to_string(), Cell::Real(0.1));
        cells.insert(
            "c".to_string(),
            Cell::Text("text {\"$bytes\":\"00\"}".to_string()),
        );
        cells.insert("d".to_string(), Cell::Blob(vec![0x00, 0xff]));
        cells.insert("e".to_string(), Cell::Null);
        cells.insert("f".to_string(), Cell::Real(f64::INFINITY));
        cells.insert("g".to_string(), Cell::Real(f64::NAN));
        let bytes = row_value_json(&columns, &cells).unwrap();
        let value: Json = serde_json::from_slice(&bytes).unwrap();
        // INTEGER and REAL are JSON numbers, TEXT a plain string, NULL null; the
        // tags carry the two cells JSON cannot express.
        assert_eq!(value["a"], json!(i64::MIN));
        assert_eq!(value["b"], json!(0.1));
        assert_eq!(value["c"], json!("text {\"$bytes\":\"00\"}"));
        assert_eq!(value["d"], json!({"$bytes": "00ff"}));
        assert_eq!(value["e"], Json::Null);
        assert_eq!(value["f"], json!({"$real": "inf"}));
        assert_eq!(value["g"], json!({"$real": "nan"}));
        let back = cells_from_row_json(&columns, &value).unwrap();
        assert_eq!(back["a"], Cell::Integer(i64::MIN));
        assert_eq!(back["b"], Cell::Real(0.1));
        assert_eq!(back["c"], cells["c"]);
        assert_eq!(back["d"], Cell::Blob(vec![0x00, 0xff]));
        assert_eq!(back["e"], Cell::Null);
        assert!(matches!(back["f"], Cell::Real(f) if f.is_infinite() && f > 0.0));
        assert!(matches!(back["g"], Cell::Real(f) if f.is_nan()));
    }

    #[test]
    fn row_json_refuses_shapes_no_imported_cell_produces() {
        let columns = cols(&["a"]);
        for bad in [
            json!(true),
            json!([1, 2]),
            json!({"other": 1}),
            json!({"$bytes": "zz"}),
            json!({"$real": "nan", "extra": 1}),
        ] {
            let got = cells_from_row_json(&columns, &json!({"a": bad}));
            assert!(got.is_err(), "expected refusal for {bad}");
        }
        assert!(cells_from_row_json(&columns, &json!({"a": "text"})).is_ok());
        assert!(
            cells_from_row_json(&columns, &json!({"b": "text"})).is_err(),
            "a missing column is refused"
        );
        assert!(
            cells_from_row_json(&columns, &json!({"a": "text", "b": 1})).is_err(),
            "an extra column is refused"
        );
    }

    #[test]
    fn imported_row_keys_are_rowids_or_a_canonical_digest() {
        assert_eq!(imported_row_key(Some(42), "whatever"), "42");
        assert_eq!(imported_row_key(Some(-1), "whatever"), "-1");
        let key = imported_row_key(None, "{\"values\":{}}");
        assert!(key.starts_with("row-"), "{key}");
        assert_eq!(key.len(), 4 + 32);
        assert_ne!(key, imported_row_key(None, "{\"values\":{\"k\":1}}"));
    }
}
