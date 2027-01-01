//! Minimal read-only SQLite database-file reader for the jawnql bench.
//!
//! The scorecard hands `<jawnql-bin> bench` a copy of a SQLite database. The
//! engine has no SQLite library dependency (and adds none here): this module
//! reads the table b-trees directly from the file so the bench can load the
//! fixture's tables into the executor's typed [`Value`] rows and run the
//! supported query shapes through `jawnql-sql-parser` + `jawnql-planner` +
//! `jawnql-exec`.
//!
//! Scope (docs/jawnql-scorecard.md slice 3 bench): standard SQLite 3 files
//! (TEXT cells are kept byte-exact: valid UTF-8 as `Cell::Text`, non-UTF-8
//! bytes as `Cell::RawText` so the row bytes, storage class and hashes match
//! SQLite — jobs 00001256/00001272), rowid tables and ordinary table b-trees (leaf 0x0d,
//! interior 0x05), including overflow payload chains. Index b-trees, WITHOUT
//! ROWID tables, virtual tables and UTF-16 databases are not read; a query
//! that needs one is reported as pending by the bench instead of crashing.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};

use jawnql_functions::Value;

/// One column of a SQLite table as declared in its `CREATE TABLE` SQL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnInfo {
    pub name: String,
    pub declared: String,
    /// True for an `INTEGER PRIMARY KEY` rowid alias: SQLite stores NULL in
    /// the record and returns the rowid for this column.
    pub rowid_alias: bool,
}

/// One view from `sqlite_master` (`type = 'view'`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ViewSchema {
    pub name: String,
    pub sql: String,
}

/// One index from `sqlite_master` (`type = 'index'`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexSchema {
    pub name: String,
    pub table: String,
    pub sql: String,
}

/// One table from `sqlite_master`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableSchema {
    pub name: String,
    pub root_page: u32,
    pub columns: Vec<ColumnInfo>,
    pub virtual_table: bool,
    /// The `CREATE ...` SQL from `sqlite_master` (FTS5 schema parsing reads
    /// the module arguments / `content=` options from it).
    pub sql: String,
}

/// One verbatim `sqlite_master` row (type, name, tbl_name, rootpage, sql),
/// kept for the bench's schema-map compatibility probes so `select ... from
/// sqlite_master` matches SQLite's catalog exactly (all tables including
/// internal/virtual ones, all indexes including autoindexes, all views).
#[derive(Debug, Clone, PartialEq)]
pub struct MasterRow {
    pub kind: String,
    pub name: String,
    pub table_name: String,
    pub root_page: Option<i64>,
    pub sql: Option<String>,
}

impl MasterRow {
    /// The row as a `jawnql-types` value row (the planner catalog's
    /// `sqlite_master_rows` shape).
    pub fn to_catalog_row(&self) -> Vec<jawnql_types::Value> {
        use jawnql_types::Value as CatalogValue;
        vec![
            CatalogValue::Text(self.kind.clone()),
            CatalogValue::Text(self.name.clone()),
            CatalogValue::Text(self.table_name.clone()),
            match self.root_page {
                Some(value) => CatalogValue::Int(value),
                None => CatalogValue::Null,
            },
            match &self.sql {
                Some(sql) => CatalogValue::Text(sql.clone()),
                None => CatalogValue::Null,
            },
        ]
    }
}

/// One decoded SQLite cell (storage class preserved).
#[derive(Debug, Clone, PartialEq)]
pub enum Cell {
    Null,
    Int(i64),
    Real(f64),
    Text(String),
    /// TEXT with non-UTF-8 bytes (Value::RawText, job 00001272).
    RawText(Vec<u8>),
    Blob(Vec<u8>),
}

impl Cell {
    pub fn to_value(&self) -> Value {
        match self {
            Cell::Null => Value::Null,
            Cell::Int(value) => Value::Int(*value),
            Cell::Real(value) => Value::Real(*value),
            Cell::Text(value) => Value::Text(value.clone()),
            Cell::RawText(value) => Value::RawText(value.clone()),
            Cell::Blob(value) => Value::Blob(value.clone()),
        }
    }
}

/// Rows of one loaded table projected to the requested column names (in
/// schema column order).
#[derive(Debug, Clone, PartialEq)]
pub struct LoadedTable {
    pub name: String,
    pub columns: Vec<ColumnInfo>,
    pub rows: Vec<Vec<Value>>,
    /// SQLite rowids of the loaded rows (1:1 with `rows`).
    pub rowids: Vec<i64>,
}

/// A read-only SQLite database file.
pub struct SqliteReader {
    file: File,
    page_size: usize,
    usable: usize,
    encoding: u32,
    tables: BTreeMap<String, TableSchema>,
    views: BTreeMap<String, ViewSchema>,
    indexes: BTreeMap<String, IndexSchema>,
    master: Vec<MasterRow>,
}

fn read_u16_be(bytes: &[u8], at: usize) -> Option<u16> {
    bytes
        .get(at..at + 2)
        .map(|b| u16::from_be_bytes([b[0], b[1]]))
}

fn read_u32_be(bytes: &[u8], at: usize) -> Option<u32> {
    bytes
        .get(at..at + 4)
        .map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
}

/// Decode one SQLite varint (big-endian base-128, up to 9 bytes).
fn varint(buf: &[u8], pos: &mut usize) -> Result<u64, String> {
    let mut value: u64 = 0;
    for _ in 0..8 {
        let byte = *buf
            .get(*pos)
            .ok_or_else(|| "varint runs past the record".to_string())?;
        *pos += 1;
        value = (value << 7) | (byte & 0x7f) as u64;
        if byte & 0x80 == 0 {
            return Ok(value);
        }
    }
    let byte = *buf
        .get(*pos)
        .ok_or_else(|| "varint ninth byte runs past the record".to_string())?;
    *pos += 1;
    value = (value << 8) | byte as u64;
    Ok(value)
}

fn signed_be(bytes: &[u8]) -> i64 {
    let mut value: u64 = 0;
    for &byte in bytes {
        value = (value << 8) | byte as u64;
    }
    if bytes.len() < 8 && bytes.first().map(|&b| b & 0x80 != 0).unwrap_or(false) {
        value |= !0u64 << (bytes.len() * 8);
    }
    value as i64
}

fn decode_record(payload: &[u8]) -> Result<Vec<Cell>, String> {
    let mut pos = 0usize;
    let header_size = varint(payload, &mut pos)? as usize;
    if header_size < pos || header_size > payload.len() {
        return Err(format!("record header size {header_size} out of range"));
    }
    let mut serials = Vec::new();
    while pos < header_size {
        serials.push(varint(payload, &mut pos)?);
    }
    let mut body = header_size;
    let mut cells = Vec::with_capacity(serials.len());
    for serial in serials {
        let cell = match serial {
            0 => Cell::Null,
            1..=6 => {
                let size = match serial {
                    1 => 1,
                    2 => 2,
                    3 => 3,
                    4 => 4,
                    5 => 6,
                    _ => 8,
                };
                let bytes = payload
                    .get(body..body + size)
                    .ok_or_else(|| "record integer runs past the payload".to_string())?;
                body += size;
                Cell::Int(signed_be(bytes))
            }
            7 => {
                let bytes = payload
                    .get(body..body + 8)
                    .ok_or_else(|| "record real runs past the payload".to_string())?;
                body += 8;
                let bits = u64::from_be_bytes([
                    bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                ]);
                Cell::Real(f64::from_bits(bits))
            }
            8 => Cell::Int(0),
            9 => Cell::Int(1),
            10 | 11 => return Err(format!("reserved serial type {serial}")),
            _ => {
                let is_text = serial & 1 == 1;
                let len = if is_text {
                    ((serial - 13) / 2) as usize
                } else {
                    ((serial - 12) / 2) as usize
                };
                let bytes = payload
                    .get(body..body + len)
                    .ok_or_else(|| "record value runs past the payload".to_string())?;
                body += len;
                if is_text {
                    match String::from_utf8(bytes.to_vec()) {
                        Ok(text) => Cell::Text(text),
                        // SQLite TEXT is a byte string: non-UTF-8 bytes are
                        // kept byte-exact as a RawText cell (TEXT storage
                        // class) instead of U+FFFD, so typeof/rank/compare and
                        // row hashes match SQLite (jobs 00001256/00001272).
                        Err(_) => Cell::RawText(bytes.to_vec()),
                    }
                } else {
                    Cell::Blob(bytes.to_vec())
                }
            }
        };
        cells.push(cell);
    }
    Ok(cells)
}

struct ParsedPart {
    column: Option<ColumnInfo>,
    inline_pk: bool,
    table_pk: Vec<String>,
}

fn parse_column_part(part: &str) -> Result<ParsedPart, String> {
    let trimmed = part.trim();
    if trimmed.is_empty() {
        return Ok(ParsedPart { column: None, inline_pk: false, table_pk: Vec::new() });
    }
    let lower = trimmed.to_ascii_lowercase();
    let first = lower.split(|c: char| c.is_whitespace() || c == '(').next().unwrap_or("");
    if matches!(first, "constraint" | "unique" | "check" | "foreign") {
        return Ok(ParsedPart { column: None, inline_pk: false, table_pk: Vec::new() });
    }
    if first == "primary" {
        let mut names = Vec::new();
        if let (Some(open), Some(close)) = (trimmed.find('('), trimmed.rfind(')')) {
            let inner = &trimmed[open + 1..close];
            for item in inner.split(',') {
                let name = item
                    .split_whitespace()
                    .next()
                    .unwrap_or("")
                    .trim_matches('"')
                    .trim_matches('`')
                    .trim_matches('[')
                    .trim_matches(']');
                if !name.is_empty() {
                    names.push(name.to_string());
                }
            }
        }
        return Ok(ParsedPart { column: None, inline_pk: false, table_pk: names });
    }
    let chars: Vec<char> = trimmed.chars().collect();
    let mut idx = 0usize;
    let mut name = String::new();
    match chars[0] {
        '"' | '`' => {
            let quote = chars[0];
            idx = 1;
            while idx < chars.len() {
                if chars[idx] == quote {
                    if chars.get(idx + 1) == Some(&quote) {
                        name.push(quote);
                        idx += 2;
                        continue;
                    }
                    idx += 1;
                    break;
                }
                name.push(chars[idx]);
                idx += 1;
            }
        }
        '[' => {
            idx = 1;
            while idx < chars.len() {
                if chars[idx] == ']' {
                    idx += 1;
                    break;
                }
                name.push(chars[idx]);
                idx += 1;
            }
        }
        _ => {
            while idx < chars.len() && !chars[idx].is_whitespace() && chars[idx] != '(' && chars[idx] != ',' {
                name.push(chars[idx]);
                idx += 1;
            }
        }
    }
    if name.is_empty() {
        return Ok(ParsedPart { column: None, inline_pk: false, table_pk: Vec::new() });
    }
    let declared: String = chars[idx..]
        .iter()
        .skip_while(|c| c.is_whitespace())
        .take_while(|c| !c.is_whitespace() && **c != '(')
        .collect::<String>()
        .to_ascii_uppercase();
    let declared = if declared.is_empty() {
        "TEXT".to_string()
    } else {
        declared
    };
    let inline_pk = lower.contains("primary key");
    Ok(ParsedPart {
        column: Some(ColumnInfo { name, declared, rowid_alias: false }),
        inline_pk,
        table_pk: Vec::new(),
    })
}

fn parse_columns(sql: &str) -> Result<Vec<ColumnInfo>, String> {
    let mut chars = sql.chars().peekable();
    let mut depth = 0usize;
    let mut quote: Option<char> = None;
    let mut body = String::new();
    let mut started = false;
    while let Some(ch) = chars.next() {
        if let Some(q) = quote {
            if started {
                body.push(ch);
            }
            if ch == q {
                if chars.peek() == Some(&q) {
                    body.push(chars.next().unwrap());
                } else {
                    quote = None;
                }
            }
            continue;
        }
        match ch {
            '\'' | '"' | '`' => {
                quote = Some(ch);
                if started {
                    body.push(ch);
                }
            }
            '[' => {
                quote = Some(']');
                if started {
                    body.push(ch);
                }
            }
            '(' => {
                if !started {
                    started = true;
                    depth = 1;
                    continue;
                }
                depth += 1;
                body.push(ch);
            }
            ')' => {
                if started {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        break;
                    }
                    body.push(ch);
                }
            }
            _ => {
                if started {
                    body.push(ch);
                }
            }
        }
        if started && ch == ']' {
            quote = None;
        }
    }
    if !started {
        return Err(format!("CREATE TABLE without a column list: {sql}"));
    }
    let mut parts = Vec::new();
    let mut current = String::new();
    let mut depth = 0i32;
    let mut quote: Option<char> = None;
    let mut iter = body.chars().peekable();
    while let Some(ch) = iter.next() {
        if let Some(q) = quote {
            current.push(ch);
            if ch == q {
                if iter.peek() == Some(&q) {
                    current.push(iter.next().unwrap());
                } else {
                    quote = None;
                }
            }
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
                depth -= 1;
                current.push(ch);
            }
            ',' if depth == 0 => {
                parts.push(std::mem::take(&mut current));
            }
            _ => current.push(ch),
        }
    }
    if !current.trim().is_empty() {
        parts.push(current);
    }
    let mut columns = Vec::new();
    let mut inline_pk: Vec<String> = Vec::new();
    let mut table_pk: Vec<String> = Vec::new();
    for part in parts {
        let parsed = parse_column_part(&part)?;
        if let Some(info) = parsed.column {
            if parsed.inline_pk {
                inline_pk.push(info.name.clone());
            }
            columns.push(info);
        }
        table_pk.extend(parsed.table_pk);
    }
    let pk_names: &[String] = if !inline_pk.is_empty() { &inline_pk } else { &table_pk };
    if pk_names.len() == 1 {
        if let Some(column) = columns
            .iter_mut()
            .find(|column| column.name.eq_ignore_ascii_case(&pk_names[0]))
        {
            if column.declared.eq_ignore_ascii_case("INTEGER") {
                column.rowid_alias = true;
            }
        }
    }
    Ok(columns)
}

impl SqliteReader {
    /// Open the database file, validate the header and read `sqlite_master`.
    pub fn open(path: &std::path::Path) -> Result<Self, String> {
        let file = File::open(path).map_err(|e| format!("cannot open {}: {e}", path.display()))?;
        let mut reader = SqliteReader {
            file,
            page_size: 4096,
            usable: 4096,
            encoding: 1,
            tables: BTreeMap::new(),
            views: BTreeMap::new(),
            indexes: BTreeMap::new(),
            master: Vec::new(),
        };
        let mut header = [0u8; 100];
        reader
            .file
            .seek(SeekFrom::Start(0))
            .map_err(|e| format!("cannot seek {}: {e}", path.display()))?;
        reader
            .file
            .read_exact(&mut header)
            .map_err(|e| format!("cannot read SQLite header: {e}"))?;
        if &header[0..16] != b"SQLite format 3\0" {
            return Err("not a SQLite 3 database (bad header magic)".to_string());
        }
        let raw_size = read_u16_be(&header, 16).unwrap_or(4096);
        let page_size = if raw_size == 1 { 65536 } else { raw_size as usize };
        if page_size < 512 || page_size > 65536 || !page_size.is_power_of_two() {
            return Err(format!("invalid SQLite page size {page_size}"));
        }
        let reserved = header[20] as usize;
        reader.page_size = page_size;
        reader.usable = page_size.saturating_sub(reserved);
        reader.encoding = read_u32_be(&header, 56).unwrap_or(1);
        if reader.encoding != 1 {
            return Err(format!(
                "only UTF-8 SQLite databases are read by the bench (encoding {})",
                reader.encoding
            ));
        }
        let master = reader.scan_table(1)?;
        for (_, cells) in master {
            let kind = match cells.first() {
                Some(Cell::Text(value)) => value.as_str(),
                _ => continue,
            };
            // Keep every sqlite_master row verbatim for the schema-map probes
            // (sqlite_ autoindexes, internal and virtual tables, every view),
            // independent of the structured schema the loader registers below.
            let master_sql = match cells.get(4) {
                Some(Cell::Text(value)) => Some(value.clone()),
                _ => None,
            };
            let master_name = match cells.get(1) {
                Some(Cell::Text(value)) => value.clone(),
                _ => String::new(),
            };
            let master_table = match cells.get(2) {
                Some(Cell::Text(value)) => value.clone(),
                _ => String::new(),
            };
            if !kind.is_empty() && !master_name.is_empty() {
                reader.master.push(MasterRow {
                    kind: kind.to_string(),
                    name: master_name,
                    table_name: master_table,
                    root_page: match cells.get(3) {
                        Some(Cell::Int(value)) => Some(*value),
                        _ => None,
                    },
                    sql: master_sql,
                });
            }
            if !matches!(kind, "table" | "view" | "index") {
                continue;
            }
            let name = match cells.get(1) {
                Some(Cell::Text(value)) => value.clone(),
                _ => continue,
            };
            if name.starts_with("sqlite_") {
                continue;
            }
            let table_name = match cells.get(2) {
                Some(Cell::Text(value)) => value.clone(),
                _ => String::new(),
            };
            let root_page = match cells.get(3) {
                Some(Cell::Int(value)) => *value as u32,
                _ => 0,
            };
            let sql = match cells.get(4) {
                Some(Cell::Text(value)) => value.clone(),
                _ => String::new(),
            };
            match kind {
                "table" => {
                    let virtual_table = sql.to_ascii_lowercase().starts_with("create virtual ");
                    let columns = if virtual_table {
                        Vec::new()
                    } else {
                        parse_columns(&sql).unwrap_or_default()
                    };
                    reader.tables.insert(
                        name.clone(),
                        TableSchema {
                            name,
                            root_page,
                            columns,
                            virtual_table,
                            sql,
                        },
                    );
                }
                "view" => {
                    reader.views.insert(name.clone(), ViewSchema { name, sql });
                }
                "index" => {
                    if sql.is_empty() {
                        continue;
                    }
                    reader.indexes.insert(
                        name.clone(),
                        IndexSchema {
                            name,
                            table: table_name,
                            sql,
                        },
                    );
                }
                _ => {}
            }
        }
        Ok(reader)
    }

    /// The parsed `sqlite_master` tables.
    pub fn tables(&self) -> &BTreeMap<String, TableSchema> {
        &self.tables
    }

    /// The parsed `sqlite_master` views.
    pub fn views(&self) -> &BTreeMap<String, ViewSchema> {
        &self.views
    }

    /// The parsed `sqlite_master` indexes.
    pub fn indexes(&self) -> &BTreeMap<String, IndexSchema> {
        &self.indexes
    }

    /// Every `sqlite_master` row read from the file, verbatim (type, name,
    /// tbl_name, rootpage, sql).
    pub fn master_rows(&self) -> &[MasterRow] {
        &self.master
    }

    pub fn table(&self, name: &str) -> Option<&TableSchema> {
        self.tables.get(name)
    }

    fn read_page(&mut self, page: u32) -> Result<Vec<u8>, String> {
        if page == 0 {
            return Err("page 0 is not a database page".to_string());
        }
        let offset = (page as u64 - 1) * self.page_size as u64;
        self.file
            .seek(SeekFrom::Start(offset))
            .map_err(|e| format!("seek page {page}: {e}"))?;
        let mut buf = vec![0u8; self.page_size];
        let mut filled = 0usize;
        while filled < self.page_size {
            match self.file.read(&mut buf[filled..]) {
                Ok(0) => break,
                Ok(n) => filled += n,
                Err(e) => return Err(format!("read page {page}: {e}")),
            }
        }
        if filled == 0 {
            return Err(format!("page {page} is past the end of the database"));
        }
        Ok(buf)
    }

    fn local_payload_size(&self, payload_size: usize) -> usize {
        let usable = self.usable;
        if usable <= 35 {
            return payload_size;
        }
        let x = usable - 35;
        if payload_size <= x {
            return payload_size;
        }
        let m = ((usable - 12) * 32 / 255).saturating_sub(23);
        if payload_size <= m {
            return payload_size;
        }
        let k = m + ((payload_size - m) % (usable - 4));
        if k <= x {
            k
        } else {
            m
        }
    }

    fn read_payload(
        &mut self,
        page: &[u8],
        page_num: u32,
        pos: usize,
        payload_size: usize,
    ) -> Result<Vec<u8>, String> {
        let local = self.local_payload_size(payload_size).min(payload_size);
        let start = pos;
        let end = start + local;
        if end > page.len() {
            return Err(format!(
                "record payload on page {page_num} runs past the page ({end} > {})",
                page.len()
            ));
        }
        let mut payload = Vec::with_capacity(payload_size);
        payload.extend_from_slice(&page[start..end]);
        if payload.len() < payload_size {
            let mut next_page = read_u32_be(page, end).unwrap_or(0);
            let mut guard = 0usize;
            while payload.len() < payload_size {
                guard += 1;
                if guard > 100_000 {
                    return Err("overflow chain is too deep".to_string());
                }
                if next_page == 0 {
                    return Err(format!(
                        "overflow chain ended early with {} of {} bytes",
                        payload.len(),
                        payload_size
                    ));
                }
                let overflow = self.read_page(next_page)?;
                let usable = self.usable.min(overflow.len());
                if usable <= 4 {
                    return Err(format!("overflow page {next_page} is unusable"));
                }
                let take = (payload_size - payload.len()).min(usable - 4);
                payload.extend_from_slice(&overflow[4..4 + take]);
                next_page = read_u32_be(&overflow, 0).unwrap_or(0);
            }
        }
        Ok(payload)
    }

    fn walk_table(
        &mut self,
        page_num: u32,
        out: &mut Vec<(i64, Vec<Cell>)>,
    ) -> Result<(), String> {
        if page_num == 0 {
            return Ok(());
        }
        let page = self.read_page(page_num)?;
        let base = if page_num == 1 { 100 } else { 0 };
        let page_type = *page
            .get(base)
            .ok_or_else(|| format!("page {page_num} is too short for a b-tree header"))?;
        match page_type {
            0x0d => {
                let ncell = read_u16_be(&page, base + 3).unwrap_or(0) as usize;
                for i in 0..ncell {
                    let pointer_at = base + 8 + i * 2;
                    let cell_at = read_u16_be(&page, pointer_at).unwrap_or(0) as usize;
                    if cell_at >= page.len() {
                        return Err(format!("cell pointer {cell_at} out of page {page_num}"));
                    }
                    let mut pos = cell_at;
                    let payload_size = varint(&page, &mut pos)? as usize;
                    let rowid = varint(&page, &mut pos)?;
                    let payload = self.read_payload(&page, page_num, pos, payload_size)?;
                    let cells = decode_record(&payload)?;
                    out.push((rowid as i64, cells));
                }
            }
            0x05 => {
                let ncell = read_u16_be(&page, base + 3).unwrap_or(0) as usize;
                for i in 0..ncell {
                    let pointer_at = base + 12 + i * 2;
                    let cell_at = read_u16_be(&page, pointer_at).unwrap_or(0) as usize;
                    let child = read_u32_be(&page, cell_at)
                        .ok_or_else(|| format!("interior cell on page {page_num} is short"))?;
                    self.walk_table(child, out)?;
                }
                let rightmost = read_u32_be(&page, base + 8).unwrap_or(0);
                self.walk_table(rightmost, out)?;
            }
            other => {
                return Err(format!(
                    "page {page_num} has unsupported b-tree page type {other:#04x}"
                ))
            }
        }
        Ok(())
    }

    fn scan_table(&mut self, root_page: u32) -> Result<Vec<(i64, Vec<Cell>)>, String> {
        let mut out = Vec::new();
        self.walk_table(root_page, &mut out)?;
        Ok(out)
    }

    fn projected_row(
        schema: &TableSchema,
        keep: &[usize],
        rowid: i64,
        cells: &[Cell],
    ) -> Vec<Value> {
        let mut row = Vec::with_capacity(keep.len());
        for &index in keep {
            if schema.columns.get(index).map(|c| c.rowid_alias).unwrap_or(false) {
                row.push(Value::Int(rowid));
                continue;
            }
            row.push(match cells.get(index) {
                Some(cell) => cell.to_value(),
                None => Value::Null,
            });
        }
        row
    }

    /// Walk a table b-tree and project each leaf record straight into the
    /// wanted columns, so unwanted (often large) cells are dropped per row
    /// instead of being retained for the whole scan.
    fn walk_table_projected(
        &mut self,
        page_num: u32,
        schema: &TableSchema,
        keep: &[usize],
        out: &mut Vec<Vec<Value>>,
        rowids: &mut Vec<i64>,
    ) -> Result<(), String> {
        if page_num == 0 {
            return Ok(());
        }
        let page = self.read_page(page_num)?;
        let base = if page_num == 1 { 100 } else { 0 };
        let page_type = *page
            .get(base)
            .ok_or_else(|| format!("page {page_num} is too short for a b-tree header"))?;
        match page_type {
            0x0d => {
                let ncell = read_u16_be(&page, base + 3).unwrap_or(0) as usize;
                for i in 0..ncell {
                    let pointer_at = base + 8 + i * 2;
                    let cell_at = read_u16_be(&page, pointer_at).unwrap_or(0) as usize;
                    if cell_at >= page.len() {
                        return Err(format!("cell pointer {cell_at} out of page {page_num}"));
                    }
                    let mut pos = cell_at;
                    let payload_size = varint(&page, &mut pos)? as usize;
                    let rowid = varint(&page, &mut pos)?;
                    let payload = self.read_payload(&page, page_num, pos, payload_size)?;
                    let cells = decode_record(&payload)?;
                    out.push(Self::projected_row(schema, keep, rowid as i64, &cells));
                    rowids.push(rowid as i64);
                }
            }
            0x05 => {
                let ncell = read_u16_be(&page, base + 3).unwrap_or(0) as usize;
                for i in 0..ncell {
                    let pointer_at = base + 12 + i * 2;
                    let cell_at = read_u16_be(&page, pointer_at).unwrap_or(0) as usize;
                    let child = read_u32_be(&page, cell_at)
                        .ok_or_else(|| format!("interior cell on page {page_num} is short"))?;
                    self.walk_table_projected(child, schema, keep, out, rowids)?;
                }
                let rightmost = read_u32_be(&page, base + 8).unwrap_or(0);
                self.walk_table_projected(rightmost, schema, keep, out, rowids)?;
            }
            other => {
                return Err(format!(
                    "page {page_num} has unsupported b-tree page type {other:#04x}"
                ))
            }
        }
        Ok(())
    }

    /// Load one table's rows projected to the requested column names.
    pub fn load_table(
        &mut self,
        table: &str,
        wanted: &std::collections::BTreeSet<String>,
    ) -> Result<LoadedTable, String> {
        let schema = self
            .tables
            .get(table)
            .ok_or_else(|| format!("no such table: {table}"))?
            .clone();
        if schema.virtual_table || schema.root_page == 0 {
            return Err(format!("table {table} is a virtual table or view"));
        }
        let keep: Vec<usize> = schema
            .columns
            .iter()
            .enumerate()
            .filter(|(_, column)| {
                wanted
                    .iter()
                    .any(|name| name.eq_ignore_ascii_case(&column.name))
            })
            .map(|(index, _)| index)
            .collect();
        let columns: Vec<ColumnInfo> = keep
            .iter()
            .map(|&index| schema.columns[index].clone())
            .collect();
        let mut out = Vec::new();
        let mut rowids = Vec::new();
        self.walk_table_projected(schema.root_page, &schema, &keep, &mut out, &mut rowids)?;
        Ok(LoadedTable {
            name: schema.name,
            columns,
            rows: out,
            rowids,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn enc_varint(mut value: u64) -> Vec<u8> {
        if value == 0 {
            return vec![0];
        }
        let mut groups = Vec::new();
        while value > 0 {
            groups.push((value & 0x7f) as u8);
            value >>= 7;
        }
        groups.reverse();
        let last = groups.len() - 1;
        for (index, byte) in groups.iter_mut().enumerate() {
            if index != last {
                *byte |= 0x80;
            }
        }
        groups
    }

    fn serial_for(cell: &Cell) -> (u64, Vec<u8>) {
        match cell {
            Cell::Null => (0, Vec::new()),
            Cell::Int(value) => match *value {
                0 => (8, Vec::new()),
                1 => (9, Vec::new()),
                v => {
                    let bytes = v.to_be_bytes();
                    // Smallest two's-complement width that stores v.
                    let len = if v >= i8::MIN as i64 && v <= i8::MAX as i64 {
                        1
                    } else if v >= i16::MIN as i64 && v <= i16::MAX as i64 {
                        2
                    } else if v >= -(1i64 << 23) && v < (1i64 << 23) {
                        3
                    } else if v >= -(1i64 << 31) && v < (1i64 << 31) {
                        4
                    } else if v >= -(1i64 << 47) && v < (1i64 << 47) {
                        6
                    } else {
                        8
                    };
                    let serial = match len {
                        1 => 1u64,
                        2 => 2,
                        3 => 3,
                        4 => 4,
                        6 => 5,
                        _ => 6,
                    };
                    (serial, bytes[8 - len..].to_vec())
                }
            },
            Cell::Real(value) => (7u64, value.to_bits().to_be_bytes().to_vec()),
            Cell::Text(text) => (13 + 2 * text.len() as u64, text.as_bytes().to_vec()),
            Cell::RawText(bytes) => (13 + 2 * bytes.len() as u64, bytes.clone()),
            Cell::Blob(bytes) => (12 + 2 * bytes.len() as u64, bytes.clone()),
        }
    }

    fn encode_record(cells: &[Cell]) -> Vec<u8> {
        let mut serials = Vec::new();
        let mut body = Vec::new();
        for cell in cells {
            let (serial, bytes) = serial_for(cell);
            serials.push(serial);
            body.extend_from_slice(&bytes);
        }
        let serial_bytes: Vec<u8> = serials.iter().flat_map(|s| enc_varint(*s)).collect();
        let mut header_size = serial_bytes.len() + 1;
        loop {
            let candidate = enc_varint(header_size as u64);
            let total = candidate.len() + serial_bytes.len();
            if total == header_size {
                let mut out = candidate;
                out.extend_from_slice(&serial_bytes);
                out.extend_from_slice(&body);
                return out;
            }
            header_size = total;
        }
    }

    fn leaf_page(page_num: u32, rows: &[(u64, Vec<Cell>)]) -> Vec<u8> {
        let page_size = 4096usize;
        let base = if page_num == 1 { 100 } else { 0 };
        let mut page = vec![0u8; page_size];
        if page_num == 1 {
            page[0..16].copy_from_slice(b"SQLite format 3\0");
            page[16..18].copy_from_slice(&(page_size as u16).to_be_bytes());
            page[18] = 1;
            page[19] = 1;
            page[21] = 64;
            page[22] = 32;
            page[23] = 32;
            page[56..60].copy_from_slice(&1u32.to_be_bytes());
        }
        let ncell = rows.len() as u16;
        let pointer_base = base + 8;
        let mut cursor = pointer_base + rows.len() * 2;
        page[base] = 0x0d;
        page[base + 3..base + 5].copy_from_slice(&ncell.to_be_bytes());
        let content_start = cursor as u16;
        page[base + 5..base + 7].copy_from_slice(&content_start.to_be_bytes());
        for (index, (rowid, cells)) in rows.iter().enumerate() {
            let payload = encode_record(cells);
            let mut cell = enc_varint(payload.len() as u64);
            cell.extend_from_slice(&enc_varint(*rowid));
            cell.extend_from_slice(&payload);
            let at = pointer_base + index * 2;
            page[at..at + 2].copy_from_slice(&(cursor as u16).to_be_bytes());
            page[cursor..cursor + cell.len()].copy_from_slice(&cell);
            cursor += cell.len();
        }
        page
    }

    fn temp_db(tag: &str, pages: &[Vec<u8>]) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "jawnql-bench-sqlite-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("test.db");
        let mut bytes = Vec::new();
        for page in pages {
            bytes.extend_from_slice(page);
        }
        std::fs::write(&path, bytes).unwrap();
        path
    }

    #[test]
    fn reads_sqlite_master_and_table_rows() {
        let master = leaf_page(
            1,
            &[
                (
                    1,
                    vec![
                        Cell::Text("table".to_string()),
                        Cell::Text("items".to_string()),
                        Cell::Text("items".to_string()),
                        Cell::Int(2),
                        Cell::Text("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, note VARCHAR(50))".to_string()),
                    ],
                ),
                (
                    2,
                    vec![
                        Cell::Text("index".to_string()),
                        Cell::Text("idx_items_name".to_string()),
                        Cell::Text("items".to_string()),
                        Cell::Int(0),
                        Cell::Text("CREATE INDEX idx_items_name ON items (name)".to_string()),
                    ],
                ),
                (
                    3,
                    vec![
                        Cell::Text("view".to_string()),
                        Cell::Text("items_view".to_string()),
                        Cell::Text("items_view".to_string()),
                        Cell::Int(0),
                        Cell::Text("CREATE VIEW items_view AS SELECT id, name FROM items".to_string()),
                    ],
                ),
            ],
        );
        let table = leaf_page(
            2,
            &[
                (1, vec![Cell::Int(1), Cell::Text("alpha".to_string()), Cell::Null]),
                (2, vec![Cell::Int(2), Cell::Text("beta".to_string()), Cell::Text("note text".to_string())]),
            ],
        );
        let path = temp_db("rows", &[master, table]);
        let mut reader = SqliteReader::open(&path).unwrap();
        assert_eq!(
            reader.views().get("items_view").map(|view| view.sql.as_str()),
            Some("CREATE VIEW items_view AS SELECT id, name FROM items")
        );
        assert_eq!(
            reader.indexes().get("idx_items_name").map(|index| index.table.as_str()),
            Some("items")
        );
        let schema = reader.table("items").unwrap();
        assert_eq!(schema.root_page, 2);
        assert_eq!(
            schema
                .columns
                .iter()
                .map(|column| column.name.as_str())
                .collect::<Vec<_>>(),
            vec!["id", "name", "note"]
        );
        let wanted: std::collections::BTreeSet<String> =
            ["name", "id"].iter().map(|s| s.to_string()).collect();
        let loaded = reader.load_table("items", &wanted).unwrap();
        assert_eq!(
            loaded.columns.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(),
            vec!["id", "name"]
        );
        assert_eq!(
            loaded.rows,
            vec![
                vec![Value::Int(1), Value::Text("alpha".to_string())],
                vec![Value::Int(2), Value::Text("beta".to_string())],
            ]
        );
        assert_eq!(loaded.rowids, vec![1, 2]);
    }

    #[test]
    fn decodes_integer_widths_real_and_overflow_text() {
        let long_text = "x".repeat(6000);
        let big = 1_797_880_035_957i64;
        let payload = encode_record(&[
            Cell::Int(-5),
            Cell::Int(big),
            Cell::Real(1.5),
            Cell::Text(long_text.clone()),
        ]);
        let local = {
            let usable = 4096usize;
            let p = payload.len();
            let x = usable - 35;
            if p <= x {
                p
            } else {
                let m = ((usable - 12) * 32 / 255).saturating_sub(23);
                let k = m + ((p - m) % (usable - 4));
                if k <= x { k } else { m }
            }
        };
        assert!(local < payload.len());
        let master = leaf_page(
            1,
            &[(
                1,
                vec![
                    Cell::Text("table".to_string()),
                    Cell::Text("notes".to_string()),
                    Cell::Text("notes".to_string()),
                    Cell::Int(2),
                    Cell::Text("CREATE TABLE notes (n INTEGER, big INTEGER, r REAL, body TEXT)".to_string()),
                ],
            )],
        );
        let mut table = leaf_page(2, &[]);
        // Hand-build one leaf cell whose payload overflows onto page 3.
        let base = 0usize;
        let pointer_at = base + 8;
        let cursor = base + 10;
        table[base] = 0x0d;
        table[base + 3..base + 5].copy_from_slice(&1u16.to_be_bytes());
        table[base + 5..base + 7].copy_from_slice(&(cursor as u16).to_be_bytes());
        table[pointer_at..pointer_at + 2].copy_from_slice(&(cursor as u16).to_be_bytes());
        let mut cell = enc_varint(payload.len() as u64);
        cell.extend_from_slice(&enc_varint(7));
        cell.extend_from_slice(&payload[..local]);
        cell.extend_from_slice(&3u32.to_be_bytes());
        table[cursor..cursor + cell.len()].copy_from_slice(&cell);
        let mut overflow = vec![0u8; 4096];
        overflow[0..4].copy_from_slice(&0u32.to_be_bytes());
        overflow[4..4 + (payload.len() - local)].copy_from_slice(&payload[local..]);
        let path = temp_db("overflow", &[master, table, overflow]);
        let mut reader = SqliteReader::open(&path).unwrap();
        let wanted: std::collections::BTreeSet<String> =
            ["n", "big", "r", "body"].iter().map(|s| s.to_string()).collect();
        let loaded = reader.load_table("notes", &wanted).unwrap();
        assert_eq!(
            loaded.rows,
            vec![vec![
                Value::Int(-5),
                Value::Int(big),
                Value::Real(1.5),
                Value::Text(long_text),
            ]]
        );
    }

    #[test]
    fn non_utf8_text_records_keep_raw_bytes_as_raw_text() {
        // A record whose single TEXT column holds invalid UTF-8 bytes (serial
        // type 17 = 2-byte TEXT) is carried byte-exact with TEXT storage class
        // (Value::RawText) instead of losing the bytes to U+FFFD (jobs
        // 00001256/00001272); valid UTF-8 stays Cell::Text.
        let record = [0x02u8, 17, 0xff, 0xfe];
        let cells = decode_record(&record).unwrap();
        assert_eq!(cells, vec![Cell::RawText(vec![0xff, 0xfe])]);
        assert_eq!(cells[0].to_value(), Value::RawText(vec![0xff, 0xfe]));
        assert_eq!(cells[0].to_value().type_name(), "text");
        let record = [0x02u8, 15, b'h'];
        assert_eq!(
            decode_record(&record).unwrap(),
            vec![Cell::Text("h".to_string())]
        );
    }
}
