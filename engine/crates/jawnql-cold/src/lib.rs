//! jawnql-cold: cold columnar storage for append-only collections
//! (slice 8b, job 714).
//!
//! Compressed columnar segments for the cold append-only tables named in
//! docs/jawnql.md (`continent`, `mcp_calls`, `where_calls`, `window_events`,
//! `power_sample`/`power_bucket`, `webui_latency`, `agent_step`):
//!
//! * **Per-column encodings, chosen by measured size.** Each sealed column
//!   is stored in the smallest of: **dictionary** (distinct-value table +
//!   bitpacked codes), **RLE** (run-length pairs), **delta** (zigzag-varint
//!   deltas for integers), **bitpacked** (min-offset integers at the exact
//!   bit width of their range) and **plain**. The choice is recorded in the
//!   segment, so scans decode without guessing.
//! * **Null bitmaps.** One bit per row per column, separate from every
//!   encoding; encodings carry only non-null values.
//! * **Zone maps.** Per column `[min, max]` plus a null count, serialized
//!   in the segment. A scan whose predicate falls outside the zone
//!   (`lt`/`gt`/`eq`/`is null`) skips the segment without decoding a
//!   column — the lazy column reads the slice calls for.
//! * **Projection.** [`ColumnarSegment::scan`] decodes only the requested
//!   columns (plus the predicate column).
//! * **Delta overlay.** [`ColdTable`] keeps sealed segments immutable and
//!   carries later updates/tombstones in a small delta map keyed by the
//!   global row id, so `get` and `scan_all` reconcile segment + delta
//!   without rewriting cold data.
//! * **Segment bytes.** [`ColumnarSegment::to_bytes`] /
//!   [`ColumnarSegment::from_bytes`] round-trip schema, zone maps, null
//!   bitmaps and encoded payloads, ready for the page layer (job 701) to
//!   place and compress further.
//!
//! Measuring storage/scan savings on copies of the real house data before
//! enabling a collection stays an operator step per the slice; this part
//! lands the format and its semantics with tests.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-cold";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Segment magic: `JQCOL1` + two reserved bytes.
pub const SEGMENT_MAGIC: &[u8; 8] = b"JQCOL1\0\0";

/// The typed kind of a column.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColumnKind {
    /// Signed 64-bit integer.
    Int,
    /// 64-bit float.
    Float,
    /// UTF-8 text.
    Text,
    /// Boolean.
    Bool,
}

impl ColumnKind {
    fn tag(self) -> u8 {
        match self {
            ColumnKind::Int => 0,
            ColumnKind::Float => 1,
            ColumnKind::Text => 2,
            ColumnKind::Bool => 3,
        }
    }

    fn from_tag(tag: u8) -> Option<Self> {
        match tag {
            0 => Some(ColumnKind::Int),
            1 => Some(ColumnKind::Float),
            2 => Some(ColumnKind::Text),
            3 => Some(ColumnKind::Bool),
            _ => None,
        }
    }

    /// Map a declared SQL or JawnOS DataCatalog native type name to the cold
    /// column kind, mirroring `lib/JawnOS/Domain/DataCatalog.pm`'s
    /// `data_catalog_normalized_type` storage mapping: `epoch_ms` /
    /// `duration_ms` / integer types -> `Int` (timestamps and durations are
    /// epoch-millisecond integers), `money` / real types -> `Float`, text /
    /// uuid / JSON or document types -> `Text` (JSON and documents ride as JSON
    /// text in a cold column), and boolean -> `Bool`. A parenthesised size
    /// (`VARCHAR(64)`) is ignored. Returns `None` for an unsupported type.
    pub fn from_declared_type(declared: &str) -> Option<ColumnKind> {
        let base = declared
            .split('(')
            .next()
            .unwrap_or(declared)
            .trim()
            .to_ascii_lowercase();
        match base.as_str() {
            "integer" | "int" | "bigint" | "smallint" | "tinyint" | "epoch_ms"
            | "duration_ms" | "time" | "timestamp" | "datetime" => Some(ColumnKind::Int),
            "real" | "double" | "float" | "numeric" | "decimal" | "money" => {
                Some(ColumnKind::Float)
            }
            "text" | "varchar" | "char" | "clob" | "uuid" | "json" | "document" | "jdoc" => {
                Some(ColumnKind::Text)
            }
            "boolean" | "bool" => Some(ColumnKind::Bool),
            _ => None,
        }
    }
}

/// One cell value. `Null` is carried by the column null bitmap, never by
/// an encoding payload.
#[derive(Debug, Clone, PartialEq)]
pub enum ColumnValue {
    /// SQL NULL.
    Null,
    /// Integer cell.
    Int(i64),
    /// Float cell.
    Float(f64),
    /// Text cell.
    Text(String),
    /// Boolean cell.
    Bool(bool),
}

impl ColumnValue {
    fn kind_tag(&self) -> u8 {
        match self {
            ColumnValue::Null => 255,
            ColumnValue::Int(_) => 0,
            ColumnValue::Float(_) => 1,
            ColumnValue::Text(_) => 2,
            ColumnValue::Bool(_) => 3,
        }
    }

    /// Ordering within one kind (the zone-map domain); `None` across kinds.
    fn cmp_within_kind(&self, other: &ColumnValue) -> Option<std::cmp::Ordering> {
        use std::cmp::Ordering;
        match (self, other) {
            (ColumnValue::Int(a), ColumnValue::Int(b)) => Some(a.cmp(b)),
            (ColumnValue::Float(a), ColumnValue::Float(b)) => {
                a.partial_cmp(b).or(Some(Ordering::Equal))
            }
            (ColumnValue::Text(a), ColumnValue::Text(b)) => Some(a.cmp(b)),
            (ColumnValue::Bool(a), ColumnValue::Bool(b)) => Some(a.cmp(b)),
            _ => None,
        }
    }

    fn accepts_kind(&self, kind: ColumnKind) -> bool {
        matches!(
            (self, kind),
            (ColumnValue::Null, _)
                | (ColumnValue::Int(_), ColumnKind::Int)
                | (ColumnValue::Float(_), ColumnKind::Float)
                | (ColumnValue::Text(_), ColumnKind::Text)
                | (ColumnValue::Bool(_), ColumnKind::Bool)
        )
    }
}

/// Why building/scanning a segment was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ColdError {
    /// A row had the wrong width or a value of the wrong kind.
    InvalidRow(String),
    /// Segment bytes were truncated or carried an unknown tag.
    CorruptSegment(String),
}

impl ColdError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            ColdError::InvalidRow(_) => "COLD_INVALID_ROW",
            ColdError::CorruptSegment(_) => "COLD_CORRUPT_SEGMENT",
        }
    }
}

impl fmt::Display for ColdError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ColdError::InvalidRow(msg) => write!(f, "cold row refused: {}", msg),
            ColdError::CorruptSegment(msg) => write!(f, "cold segment corrupt: {}", msg),
        }
    }
}

impl std::error::Error for ColdError {}

/// Build a cold table schema from `(column name, declared type)` pairs (the
/// SQLite declaration or the DataCatalog native type), applying
/// [`ColumnKind::from_declared_type`]. An unknown type for a column is
/// `ColdError::InvalidRow` naming the column.
pub fn schema_from_declared(columns: &[(&str, &str)]) -> Result<Vec<ColumnSchema>, ColdError> {
    let mut schema = Vec::with_capacity(columns.len());
    for (name, declared) in columns {
        match ColumnKind::from_declared_type(declared) {
            Some(kind) => schema.push(ColumnSchema::new(name, kind)),
            None => {
                return Err(ColdError::InvalidRow(format!(
                    "column {name} has unsupported cold declared type {declared:?}"
                )))
            }
        }
    }
    Ok(schema)
}

/// Check that `row` has one value per schema column and every non-null value
/// matches its column kind (the same check the delta overlay performs).
pub fn validate_row(schema: &[ColumnSchema], row: &[ColumnValue]) -> Result<(), ColdError> {
    if row.len() != schema.len() {
        return Err(ColdError::InvalidRow(format!(
            "delta row has {} cells, schema has {} columns",
            row.len(),
            schema.len()
        )));
    }
    for (col, value) in row.iter().enumerate() {
        if !value.accepts_kind(schema[col].kind) {
            return Err(ColdError::InvalidRow(format!(
                "delta column {} value {:?} does not match kind {:?}",
                schema[col].name, value, schema[col].kind
            )));
        }
    }
    Ok(())
}

/// One schema column: name + kind.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnSchema {
    /// Column name (e.g. `power_sample.ts_ms` keeps just `ts_ms` here).
    pub name: String,
    /// Typed kind every non-null value must match.
    pub kind: ColumnKind,
}

impl ColumnSchema {
    /// A named column of the given kind.
    pub fn new(name: &str, kind: ColumnKind) -> Self {
        ColumnSchema {
            name: name.to_string(),
            kind,
        }
    }
}

/// The encoding chosen for one sealed column.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Encoding {
    /// Inline values, no compression.
    Plain,
    /// Distinct-value dictionary + bitpacked codes.
    Dictionary,
    /// Run-length pairs.
    Rle,
    /// Zigzag-varint deltas (integers).
    Delta,
    /// Min-offset integers at exact bit width.
    BitPacked,
}

impl Encoding {
    fn tag(self) -> u8 {
        match self {
            Encoding::Plain => 0,
            Encoding::Dictionary => 1,
            Encoding::Rle => 2,
            Encoding::Delta => 3,
            Encoding::BitPacked => 4,
        }
    }

    fn from_tag(tag: u8) -> Option<Self> {
        match tag {
            0 => Some(Encoding::Plain),
            1 => Some(Encoding::Dictionary),
            2 => Some(Encoding::Rle),
            3 => Some(Encoding::Delta),
            4 => Some(Encoding::BitPacked),
            _ => None,
        }
    }
}

/// Per-column zone map: `[min, max]` over non-null values plus null count.
#[derive(Debug, Clone, PartialEq)]
pub struct ZoneMap {
    /// Smallest non-null value, if any.
    pub min: Option<ColumnValue>,
    /// Largest non-null value, if any.
    pub max: Option<ColumnValue>,
    /// Rows whose cell is NULL.
    pub null_count: usize,
}

impl ZoneMap {
    /// An all-null (or empty) column's zone.
    pub fn empty() -> Self {
        ZoneMap {
            min: None,
            max: None,
            null_count: 0,
        }
    }

    /// Whether the zone proves no row can satisfy `predicate`.
    pub fn excludes(&self, predicate: &Predicate) -> bool {
        match predicate {
            Predicate::IsNull => self.null_count == 0,
            Predicate::IsNotNull => self.null_count > 0 && self.min.is_none(),
            Predicate::Eq(value) => match (&self.min, &self.max) {
                (Some(min), Some(max)) => {
                    value.cmp_within_kind(min) == Some(std::cmp::Ordering::Less)
                        || value.cmp_within_kind(max) == Some(std::cmp::Ordering::Greater)
                }
                (None, None) => true,
                _ => false,
            },
            Predicate::Lt(bound) => match &self.min {
                Some(min) => min.cmp_within_kind(bound) != Some(std::cmp::Ordering::Less),
                None => true,
            },
            Predicate::Gt(bound) => match &self.max {
                Some(max) => max.cmp_within_kind(bound) != Some(std::cmp::Ordering::Greater),
                None => true,
            },
        }
    }
}

/// A single-column predicate a scan can prune with.
#[derive(Debug, Clone, PartialEq)]
pub enum Predicate {
    /// `col = value`
    Eq(ColumnValue),
    /// `col < value`
    Lt(ColumnValue),
    /// `col > value`
    Gt(ColumnValue),
    /// `col IS NULL`
    IsNull,
    /// `col IS NOT NULL`
    IsNotNull,
}

#[derive(Debug, Clone)]
struct EncodedColumn {
    encoding: Encoding,
    payload: Vec<u8>,
    null_bitmap: Vec<u8>,
    zone: ZoneMap,
}

/// An immutable columnar segment: a rectangular batch of rows, sealed.
#[derive(Debug, Clone)]
pub struct ColumnarSegment {
    schema: Vec<ColumnSchema>,
    row_count: usize,
    columns: Vec<EncodedColumn>,
}

fn null_bit(bitmap: &[u8], row: usize) -> bool {
    bitmap
        .get(row / 8)
        .map(|byte| (byte >> (row % 8)) & 1 == 1)
        .unwrap_or(false)
}

fn write_plain_value(buf: &mut Vec<u8>, kind: ColumnKind, value: &ColumnValue) {
    match (kind, value) {
        (ColumnKind::Int, ColumnValue::Int(v)) => buf.extend_from_slice(&v.to_le_bytes()),
        (ColumnKind::Float, ColumnValue::Float(v)) => buf.extend_from_slice(&v.to_le_bytes()),
        (ColumnKind::Text, ColumnValue::Text(s)) => {
            buf.extend_from_slice(&(s.len() as u32).to_le_bytes());
            buf.extend_from_slice(s.as_bytes());
        }
        (ColumnKind::Bool, ColumnValue::Bool(b)) => buf.push(u8::from(*b)),
        _ => {}
    }
}

fn read_plain_value(
    bytes: &[u8],
    pos: &mut usize,
    kind: ColumnKind,
) -> Result<ColumnValue, ColdError> {
    let take = |pos: &mut usize, n: usize| -> Result<&[u8], ColdError> {
        let slice = bytes
            .get(*pos..*pos + n)
            .ok_or_else(|| ColdError::CorruptSegment("truncated segment".to_string()))?;
        *pos += n;
        Ok(slice)
    };
    match kind {
        ColumnKind::Int => {
            let raw = take(pos, 8)?;
            Ok(ColumnValue::Int(i64::from_le_bytes(
                raw.try_into().expect("8 bytes"),
            )))
        }
        ColumnKind::Float => {
            let raw = take(pos, 8)?;
            Ok(ColumnValue::Float(f64::from_le_bytes(
                raw.try_into().expect("8 bytes"),
            )))
        }
        ColumnKind::Text => {
            let len_raw = take(pos, 4)?;
            let len = u32::from_le_bytes(len_raw.try_into().expect("4 bytes")) as usize;
            let raw = take(pos, len)?;
            String::from_utf8(raw.to_vec())
                .map(ColumnValue::Text)
                .map_err(|_| ColdError::CorruptSegment("invalid utf-8 text".to_string()))
        }
        ColumnKind::Bool => {
            let raw = take(pos, 1)?;
            Ok(ColumnValue::Bool(raw[0] != 0))
        }
    }
}

fn plain_len(kind: ColumnKind, value: &ColumnValue) -> usize {
    match (kind, value) {
        (ColumnKind::Text, ColumnValue::Text(s)) => 4 + s.len(),
        _ => match kind {
            ColumnKind::Int | ColumnKind::Float => 8,
            ColumnKind::Text => 4,
            ColumnKind::Bool => 1,
        },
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

fn read_varint(bytes: &[u8], pos: &mut usize) -> Result<u64, ColdError> {
    let mut value = 0u64;
    let mut shift = 0u32;
    loop {
        let byte = *bytes
            .get(*pos)
            .ok_or_else(|| ColdError::CorruptSegment("truncated varint".to_string()))?;
        *pos += 1;
        value |= ((byte & 0x7f) as u64) << shift;
        if byte & 0x80 == 0 {
            return Ok(value);
        }
        shift += 7;
        if shift > 63 {
            return Err(ColdError::CorruptSegment("varint overflow".to_string()));
        }
    }
}

fn zigzag(value: i64) -> u64 {
    ((value << 1) ^ (value >> 63)) as u64
}

fn unzigzag(value: u64) -> i64 {
    ((value >> 1) as i64) ^ -((value & 1) as i64)
}

fn bit_width(max: u64) -> usize {
    64 - max.leading_zeros() as usize
}

/// Pack codes at `width` bits each, LSB-first. Width 0 is the constant case.
fn pack_codes(codes: &[u64], width: usize, buf: &mut Vec<u8>) {
    if width == 0 {
        return;
    }
    let mut acc: u64 = 0;
    let mut acc_bits = 0usize;
    for code in codes {
        acc |= code << acc_bits;
        acc_bits += width;
        while acc_bits >= 8 {
            buf.push((acc & 0xff) as u8);
            acc >>= 8;
            acc_bits -= 8;
        }
    }
    if acc_bits > 0 {
        buf.push((acc & 0xff) as u8);
    }
}

fn unpack_codes(bytes: &[u8], count: usize, width: usize) -> Result<Vec<u64>, ColdError> {
    if width == 0 {
        return Ok(vec![0; count]);
    }
    let mut out = Vec::with_capacity(count);
    let mut acc: u64 = 0;
    let mut acc_bits = 0usize;
    let mut pos = 0usize;
    let mask = if width >= 64 {
        u64::MAX
    } else {
        (1u64 << width) - 1
    };
    while out.len() < count {
        while acc_bits < width {
            let byte = *bytes.get(pos).ok_or_else(|| {
                ColdError::CorruptSegment("truncated bitpacked codes".to_string())
            })?;
            pos += 1;
            acc |= (byte as u64) << acc_bits;
            acc_bits += 8;
        }
        out.push(acc & mask);
        acc >>= width;
        acc_bits -= width;
    }
    Ok(out)
}

fn encode_plain(kind: ColumnKind, values: &[ColumnValue]) -> Vec<u8> {
    let mut buf = Vec::new();
    for value in values {
        write_plain_value(&mut buf, kind, value);
    }
    buf
}

fn encode_dictionary(kind: ColumnKind, values: &[ColumnValue]) -> (Vec<u8>, usize) {
    let mut dict: Vec<ColumnValue> = Vec::new();
    let mut index: BTreeMap<String, u64> = BTreeMap::new();
    let mut codes: Vec<u64> = Vec::with_capacity(values.len());
    for value in values {
        let key = format!("{:?}", value);
        let code = *index.entry(key).or_insert_with(|| {
            dict.push(value.clone());
            (dict.len() - 1) as u64
        });
        codes.push(code);
    }
    let width = bit_width(dict.len().saturating_sub(1) as u64);
    let mut buf = Vec::new();
    buf.extend_from_slice(&(dict.len() as u32).to_le_bytes());
    buf.push(width as u8);
    for value in &dict {
        write_plain_value(&mut buf, kind, value);
    }
    let dict_bytes = buf.len();
    pack_codes(&codes, width, &mut buf);
    (buf, dict_bytes)
}

fn encode_rle(kind: ColumnKind, values: &[ColumnValue]) -> Vec<u8> {
    let mut buf = Vec::new();
    let mut i = 0;
    while i < values.len() {
        let mut run = 1usize;
        while i + run < values.len() && values[i + run] == values[i] {
            run += 1;
        }
        write_varint(&mut buf, run as u64);
        write_plain_value(&mut buf, kind, &values[i]);
        i += run;
    }
    buf
}

fn encode_delta(values: &[ColumnValue]) -> Vec<u8> {
    let mut buf = Vec::new();
    let mut prev = 0i64;
    for (idx, value) in values.iter().enumerate() {
        let ColumnValue::Int(v) = value else { continue };
        if idx == 0 {
            buf.extend_from_slice(&v.to_le_bytes());
        } else {
            write_varint(&mut buf, zigzag(v - prev));
        }
        prev = *v;
    }
    buf
}

fn encode_bitpacked(values: &[ColumnValue]) -> Vec<u8> {
    let ints: Vec<i64> = values
        .iter()
        .map(|v| if let ColumnValue::Int(x) = v { *x } else { 0 })
        .collect();
    let min = ints.iter().copied().min().unwrap_or(0);
    let range = ints.iter().map(|v| (*v - min) as u64).max().unwrap_or(0);
    let width = bit_width(range);
    let mut buf = Vec::new();
    buf.extend_from_slice(&min.to_le_bytes());
    buf.push(width as u8);
    let offsets: Vec<u64> = ints.iter().map(|v| (*v - min) as u64).collect();
    pack_codes(&offsets, width, &mut buf);
    buf
}

fn decode_column(
    column: &EncodedColumn,
    kind: ColumnKind,
    row_count: usize,
) -> Result<Vec<ColumnValue>, ColdError> {
    let non_null = row_count - column.zone.null_count;
    let values: Vec<ColumnValue> =
        match column.encoding {
            Encoding::Plain => {
                let mut pos = 0;
                let mut out = Vec::with_capacity(non_null);
                for _ in 0..non_null {
                    out.push(read_plain_value(&column.payload, &mut pos, kind)?);
                }
                out
            }
            Encoding::Dictionary => {
                let mut pos = 0;
                let count_raw = column
                    .payload
                    .get(pos..pos + 4)
                    .ok_or_else(|| ColdError::CorruptSegment("truncated dictionary".to_string()))?;
                pos += 4;
                let dict_len = u32::from_le_bytes(count_raw.try_into().expect("4 bytes")) as usize;
                let width =
                    *column.payload.get(pos).ok_or_else(|| {
                        ColdError::CorruptSegment("truncated dictionary".to_string())
                    })? as usize;
                pos += 1;
                let mut dict = Vec::with_capacity(dict_len);
                for _ in 0..dict_len {
                    dict.push(read_plain_value(&column.payload, &mut pos, kind)?);
                }
                let codes = unpack_codes(&column.payload[pos..], non_null, width)?;
                codes
                    .into_iter()
                    .map(|code| {
                        dict.get(code as usize).cloned().ok_or_else(|| {
                            ColdError::CorruptSegment("dictionary code out of range".to_string())
                        })
                    })
                    .collect::<Result<Vec<_>, _>>()?
            }
            Encoding::Rle => {
                let mut pos = 0;
                let mut out = Vec::with_capacity(non_null);
                while out.len() < non_null {
                    let run = read_varint(&column.payload, &mut pos)? as usize;
                    let value = read_plain_value(&column.payload, &mut pos, kind)?;
                    for _ in 0..run {
                        out.push(value.clone());
                    }
                }
                out
            }
            Encoding::Delta => {
                let mut pos = 0;
                let mut out = Vec::with_capacity(non_null);
                let mut prev = 0i64;
                for idx in 0..non_null {
                    let value = if idx == 0 {
                        let raw = column.payload.get(pos..pos + 8).ok_or_else(|| {
                            ColdError::CorruptSegment("truncated delta".to_string())
                        })?;
                        pos += 8;
                        i64::from_le_bytes(raw.try_into().expect("8 bytes"))
                    } else {
                        prev + unzigzag(read_varint(&column.payload, &mut pos)?)
                    };
                    prev = value;
                    out.push(ColumnValue::Int(value));
                }
                out
            }
            Encoding::BitPacked => {
                let mut pos = 0;
                let raw = column
                    .payload
                    .get(pos..pos + 8)
                    .ok_or_else(|| ColdError::CorruptSegment("truncated bitpacked".to_string()))?;
                pos += 8;
                let min = i64::from_le_bytes(raw.try_into().expect("8 bytes"));
                let width =
                    *column.payload.get(pos).ok_or_else(|| {
                        ColdError::CorruptSegment("truncated bitpacked".to_string())
                    })? as usize;
                pos += 1;
                unpack_codes(&column.payload[pos..], non_null, width)?
                    .into_iter()
                    .map(|offset| ColumnValue::Int(min + offset as i64))
                    .collect()
            }
        };
    let mut rows = Vec::with_capacity(row_count);
    let mut values = values.into_iter();
    for row in 0..row_count {
        if null_bit(&column.null_bitmap, row) {
            rows.push(ColumnValue::Null);
        } else {
            rows.push(values.next().unwrap_or(ColumnValue::Null));
        }
    }
    Ok(rows)
}

fn seal_column(schema: &ColumnSchema, cells: &[ColumnValue]) -> EncodedColumn {
    let mut bitmap = vec![0u8; cells.len().div_ceil(8)];
    let mut zone = ZoneMap::empty();
    let mut values: Vec<ColumnValue> = Vec::new();
    for (row, value) in cells.iter().enumerate() {
        if matches!(value, ColumnValue::Null) {
            bitmap[row / 8] |= 1 << (row % 8);
            zone.null_count += 1;
            continue;
        }
        let below = zone
            .min
            .as_ref()
            .map(|min| value.cmp_within_kind(min) == Some(std::cmp::Ordering::Less))
            .unwrap_or(true);
        if below {
            zone.min = Some(value.clone());
        }
        let above = zone
            .max
            .as_ref()
            .map(|max| value.cmp_within_kind(max) == Some(std::cmp::Ordering::Greater))
            .unwrap_or(true);
        if above {
            zone.max = Some(value.clone());
        }
        values.push(value.clone());
    }

    // Pick the smallest measured encoding; ties keep the earlier entry in
    // this preference order: dictionary, rle, delta, bitpacked, plain.
    let plain = encode_plain(schema.kind, &values);
    let mut best = (Encoding::Plain, plain.clone());
    let mut consider = |encoding: Encoding, payload: Vec<u8>| {
        if payload.len() < best.1.len() {
            best = (encoding, payload);
        }
    };
    if !values.is_empty() {
        let (dict_payload, _) = encode_dictionary(schema.kind, &values);
        consider(Encoding::Dictionary, dict_payload);
        consider(Encoding::Rle, encode_rle(schema.kind, &values));
        if schema.kind == ColumnKind::Int {
            consider(Encoding::Delta, encode_delta(&values));
            consider(Encoding::BitPacked, encode_bitpacked(&values));
        }
    }
    EncodedColumn {
        encoding: best.0,
        payload: best.1,
        null_bitmap: bitmap,
        zone,
    }
}

impl ColumnarSegment {
    /// Seal rows into one immutable segment. Every row must match the
    /// schema width and per-column kinds (NULL always allowed).
    pub fn seal(schema: &[ColumnSchema], rows: &[Vec<ColumnValue>]) -> Result<Self, ColdError> {
        for (row_idx, row) in rows.iter().enumerate() {
            if row.len() != schema.len() {
                return Err(ColdError::InvalidRow(format!(
                    "row {row_idx} has {} cells, schema has {} columns",
                    row.len(),
                    schema.len()
                )));
            }
            for (col, value) in row.iter().enumerate() {
                if !value.accepts_kind(schema[col].kind) {
                    return Err(ColdError::InvalidRow(format!(
                        "row {row_idx} column {} value {:?} does not match kind {:?}",
                        schema[col].name, value, schema[col].kind
                    )));
                }
            }
        }
        let columns = schema
            .iter()
            .enumerate()
            .map(|(col, schema_col)| {
                let cells: Vec<ColumnValue> = rows.iter().map(|row| row[col].clone()).collect();
                seal_column(schema_col, &cells)
            })
            .collect();
        Ok(ColumnarSegment {
            schema: schema.to_vec(),
            row_count: rows.len(),
            columns,
        })
    }

    /// Rows in this segment.
    pub fn row_count(&self) -> usize {
        self.row_count
    }

    /// The segment schema.
    pub fn schema(&self) -> &[ColumnSchema] {
        &self.schema
    }

    /// Encoding chosen for one column.
    pub fn encoding(&self, column: usize) -> Option<Encoding> {
        self.columns.get(column).map(|c| c.encoding)
    }

    /// Zone map for one column.
    pub fn zone_map(&self, column: usize) -> Option<&ZoneMap> {
        self.columns.get(column).map(|c| &c.zone)
    }

    /// Total encoded payload bytes across columns (bitmaps excluded).
    pub fn encoded_bytes(&self) -> usize {
        self.columns.iter().map(|c| c.payload.len()).sum()
    }

    /// Bytes the same cells would occupy plain-encoded (non-null values).
    pub fn plain_bytes(&self) -> usize {
        self.columns
            .iter()
            .enumerate()
            .map(|(idx, column)| {
                let non_null = self.row_count - column.zone.null_count;
                let per = match self.schema[idx].kind {
                    ColumnKind::Int | ColumnKind::Float => 8,
                    ColumnKind::Bool => 1,
                    ColumnKind::Text => 12,
                };
                non_null * per
            })
            .sum()
    }

    /// Scan with column projection and an optional single-column
    /// predicate. Returns projected rows (requested columns, in request
    /// order); a zone-map exclusion returns no rows without decoding.
    /// `segments_scanned` (when given) counts segments actually decoded.
    pub fn scan(
        &self,
        projection: &[usize],
        predicate: Option<(usize, &Predicate)>,
        segments_scanned: Option<&mut usize>,
    ) -> Result<Vec<Vec<ColumnValue>>, ColdError> {
        if let Some((col, pred)) = predicate {
            if let Some(zone) = self.columns.get(col).map(|c| &c.zone) {
                if zone.excludes(pred) {
                    return Ok(Vec::new());
                }
            }
        }
        if let Some(counter) = segments_scanned {
            *counter += 1;
        }
        let mut wanted: Vec<usize> = projection.to_vec();
        if let Some((col, _)) = predicate {
            if !wanted.contains(&col) {
                wanted.push(col);
            }
        }
        let mut decoded: Vec<(usize, Vec<ColumnValue>)> = Vec::new();
        for col in wanted {
            let column = self
                .columns
                .get(col)
                .ok_or_else(|| ColdError::InvalidRow(format!("column {col} out of range")))?;
            decoded.push((
                col,
                decode_column(column, self.schema[col].kind, self.row_count)?,
            ));
        }
        let predicate_col = predicate.map(|(col, _)| col);
        let mut rows = Vec::new();
        for row in 0..self.row_count {
            if let Some((col, pred)) = predicate {
                let value = &decoded
                    .iter()
                    .find(|(c, _)| *c == col)
                    .map(|(_, cells)| cells[row].clone())
                    .unwrap_or(ColumnValue::Null);
                if !predicate_matches(value, pred) {
                    continue;
                }
            }
            let _ = predicate_col;
            rows.push(
                projection
                    .iter()
                    .map(|col| {
                        decoded
                            .iter()
                            .find(|(c, _)| c == col)
                            .map(|(_, cells)| cells[row].clone())
                            .unwrap_or(ColumnValue::Null)
                    })
                    .collect(),
            );
        }
        Ok(rows)
    }

    /// Serialize the segment: magic, schema, row count, then per column
    /// encoding tag, zone map, null bitmap and payload.
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut buf = Vec::new();
        buf.extend_from_slice(SEGMENT_MAGIC);
        buf.extend_from_slice(&(self.schema.len() as u32).to_le_bytes());
        buf.extend_from_slice(&(self.row_count as u32).to_le_bytes());
        for schema_col in &self.schema {
            buf.extend_from_slice(&(schema_col.name.len() as u32).to_le_bytes());
            buf.extend_from_slice(schema_col.name.as_bytes());
            buf.push(schema_col.kind.tag());
        }
        for (idx, column) in self.columns.iter().enumerate() {
            buf.push(column.encoding.tag());
            write_zone(&mut buf, &column.zone, self.schema[idx].kind);
            buf.extend_from_slice(&(column.null_bitmap.len() as u32).to_le_bytes());
            buf.extend_from_slice(&column.null_bitmap);
            buf.extend_from_slice(&(column.payload.len() as u32).to_le_bytes());
            buf.extend_from_slice(&column.payload);
        }
        buf
    }

    /// Parse a segment written by [`ColumnarSegment::to_bytes`].
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, ColdError> {
        let err = |msg: &str| ColdError::CorruptSegment(msg.to_string());
        if bytes.get(..8) != Some(SEGMENT_MAGIC.as_slice()) {
            return Err(err("bad segment magic"));
        }
        let mut pos = 8usize;
        let take_u32 = |bytes: &[u8], pos: &mut usize| -> Result<u32, ColdError> {
            let raw = bytes
                .get(*pos..*pos + 4)
                .ok_or_else(|| err("truncated segment"))?;
            *pos += 4;
            Ok(u32::from_le_bytes(raw.try_into().expect("4 bytes")))
        };
        let column_count = take_u32(bytes, &mut pos)? as usize;
        let row_count = take_u32(bytes, &mut pos)? as usize;
        let mut schema = Vec::with_capacity(column_count);
        for _ in 0..column_count {
            let name_len = take_u32(bytes, &mut pos)? as usize;
            let name_raw = bytes
                .get(pos..pos + name_len)
                .ok_or_else(|| err("truncated column name"))?;
            pos += name_len;
            let name = String::from_utf8(name_raw.to_vec())
                .map_err(|_| err("invalid column name utf-8"))?;
            let tag = *bytes.get(pos).ok_or_else(|| err("truncated column kind"))?;
            pos += 1;
            let kind = ColumnKind::from_tag(tag).ok_or_else(|| err("unknown column kind"))?;
            schema.push(ColumnSchema { name, kind });
        }
        let mut columns = Vec::with_capacity(column_count);
        for schema_col in &schema {
            let tag = *bytes
                .get(pos)
                .ok_or_else(|| err("truncated encoding tag"))?;
            pos += 1;
            let encoding = Encoding::from_tag(tag).ok_or_else(|| err("unknown encoding"))?;
            let zone = read_zone(bytes, &mut pos, schema_col.kind)?;
            let bitmap_len = take_u32(bytes, &mut pos)? as usize;
            let null_bitmap = bytes
                .get(pos..pos + bitmap_len)
                .ok_or_else(|| err("truncated null bitmap"))?
                .to_vec();
            pos += bitmap_len;
            let payload_len = take_u32(bytes, &mut pos)? as usize;
            let payload = bytes
                .get(pos..pos + payload_len)
                .ok_or_else(|| err("truncated payload"))?
                .to_vec();
            pos += payload_len;
            columns.push(EncodedColumn {
                encoding,
                payload,
                null_bitmap,
                zone,
            });
        }
        if pos != bytes.len() {
            return Err(err("trailing bytes after segment"));
        }
        Ok(ColumnarSegment {
            schema,
            row_count,
            columns,
        })
    }
}

fn predicate_matches(value: &ColumnValue, predicate: &Predicate) -> bool {
    use std::cmp::Ordering;
    match predicate {
        Predicate::IsNull => matches!(value, ColumnValue::Null),
        Predicate::IsNotNull => !matches!(value, ColumnValue::Null),
        Predicate::Eq(wanted) => value == wanted,
        Predicate::Lt(bound) => value.cmp_within_kind(bound) == Some(Ordering::Less),
        Predicate::Gt(bound) => value.cmp_within_kind(bound) == Some(Ordering::Greater),
    }
}

fn write_zone(buf: &mut Vec<u8>, zone: &ZoneMap, kind: ColumnKind) {
    for bound in [&zone.min, &zone.max] {
        match bound {
            Some(value) => {
                buf.push(1);
                write_plain_value(buf, kind, value);
            }
            None => buf.push(0),
        }
    }
    buf.extend_from_slice(&(zone.null_count as u32).to_le_bytes());
}

fn read_zone(bytes: &[u8], pos: &mut usize, kind: ColumnKind) -> Result<ZoneMap, ColdError> {
    let mut bounds = Vec::new();
    for _ in 0..2 {
        let flag = *bytes
            .get(*pos)
            .ok_or_else(|| ColdError::CorruptSegment("truncated zone map".to_string()))?;
        *pos += 1;
        bounds.push(if flag == 1 {
            Some(read_plain_value(bytes, pos, kind)?)
        } else {
            None
        });
    }
    let raw = bytes
        .get(*pos..*pos + 4)
        .ok_or_else(|| ColdError::CorruptSegment("truncated zone map".to_string()))?;
    *pos += 4;
    let null_count = u32::from_le_bytes(raw.try_into().expect("4 bytes")) as usize;
    let mut bounds = bounds.into_iter();
    Ok(ZoneMap {
        min: bounds.next().unwrap_or(None),
        max: bounds.next().unwrap_or(None),
        null_count,
    })
}

/// A cold table: immutable sealed segments plus a delta overlay of
/// updates and tombstones keyed by global row id (rows are numbered in
/// append order across segments and never renumbered).
#[derive(Debug)]
pub struct ColdTable {
    schema: Vec<ColumnSchema>,
    segments: Vec<ColumnarSegment>,
    updates: BTreeMap<u64, Vec<ColumnValue>>,
    tombstones: BTreeSet<u64>,
    next_row_id: u64,
}

impl ColdTable {
    /// An empty cold table over `schema`.
    pub fn new(schema: &[ColumnSchema]) -> Self {
        ColdTable {
            schema: schema.to_vec(),
            segments: Vec::new(),
            updates: BTreeMap::new(),
            tombstones: BTreeSet::new(),
            next_row_id: 0,
        }
    }

    /// The table schema.
    pub fn schema(&self) -> &[ColumnSchema] {
        &self.schema
    }

    /// Sealed segments, oldest first.
    pub fn segments(&self) -> &[ColumnarSegment] {
        &self.segments
    }

    /// Total rows ever appended (including tombstoned ones).
    pub fn appended_rows(&self) -> u64 {
        self.next_row_id
    }

    /// Append rows as one new sealed segment; returns the first row id.
    pub fn append_rows(&mut self, rows: &[Vec<ColumnValue>]) -> Result<u64, ColdError> {
        let segment = ColumnarSegment::seal(&self.schema, rows)?;
        let first = self.next_row_id;
        self.next_row_id += rows.len() as u64;
        self.segments.push(segment);
        Ok(first)
    }

    fn validate_row(&self, row: &[ColumnValue]) -> Result<(), ColdError> {
        validate_row(&self.schema, row)
    }

    /// Append rows in batches of at most `rows_per_segment`, sealing one
    /// segment per batch in order; returns the first row id. A zero batch size
    /// is refused. This is the writer-side counterpart of `append_rows` for a
    /// buffered domain writer.
    pub fn append_batched(
        &mut self,
        rows: &[Vec<ColumnValue>],
        rows_per_segment: usize,
    ) -> Result<u64, ColdError> {
        if rows_per_segment == 0 {
            return Err(ColdError::InvalidRow(
                "rows_per_segment must be at least 1".to_string(),
            ));
        }
        let first = self.next_row_id;
        for chunk in rows.chunks(rows_per_segment) {
            self.append_rows(chunk)?;
        }
        Ok(first)
    }

    /// Stage an update in the delta overlay (the segment stays immutable).
    pub fn update_row(&mut self, row_id: u64, row: Vec<ColumnValue>) -> Result<(), ColdError> {
        self.validate_row(&row)?;
        self.updates.insert(row_id, row);
        self.tombstones.remove(&row_id);
        Ok(())
    }

    /// Stage a tombstone in the delta overlay.
    pub fn delete_row(&mut self, row_id: u64) {
        self.updates.remove(&row_id);
        self.tombstones.insert(row_id);
    }

    /// Read one row through segment + delta overlay.
    pub fn get_row(&self, row_id: u64) -> Option<Vec<ColumnValue>> {
        if self.tombstones.contains(&row_id) {
            return None;
        }
        if let Some(row) = self.updates.get(&row_id) {
            return Some(row.clone());
        }
        let all = self.schema.len();
        let projection: Vec<usize> = (0..all).collect();
        let mut base = 0u64;
        for segment in &self.segments {
            if row_id < base + segment.row_count as u64 {
                let offset = (row_id - base) as usize;
                // Zone maps cannot prune a point read; decode the segment.
                let decoded_columns: Vec<Vec<ColumnValue>> = (0..all)
                    .map(|col| {
                        decode_column(
                            &segment.columns[col],
                            segment.schema[col].kind,
                            segment.row_count,
                        )
                        .unwrap_or_default()
                    })
                    .collect();
                return Some(
                    projection
                        .iter()
                        .map(|col| decoded_columns[*col][offset].clone())
                        .collect(),
                );
            }
            base += segment.row_count as u64;
        }
        None
    }

    /// Scan every live row (segment rows with delta applied), in row-id
    /// order, projecting `projection` columns.
    pub fn scan_all(&self, projection: &[usize]) -> Result<Vec<Vec<ColumnValue>>, ColdError> {
        let mut out = Vec::new();
        let mut base = 0u64;
        for segment in &self.segments {
            let rows = segment.scan(projection, None, None)?;
            for (offset, row) in rows.into_iter().enumerate() {
                let row_id = base + offset as u64;
                if self.tombstones.contains(&row_id) {
                    continue;
                }
                if let Some(updated) = self.updates.get(&row_id) {
                    out.push(projection.iter().map(|col| updated[*col].clone()).collect());
                } else {
                    out.push(row);
                }
            }
            base += segment.row_count as u64;
        }
        // Delta rows beyond the sealed range (updates to ids not yet
        // appended) surface at the end, in id order.
        for (row_id, updated) in &self.updates {
            if *row_id >= base {
                out.push(projection.iter().map(|col| updated[*col].clone()).collect());
            }
        }
        Ok(out)
    }
}

/// The domain-side cold writer: buffer appended rows, validate each against the
/// typed schema immediately, and seal them into immutable segments when the
/// buffer reaches `segment_rows` or on `flush()`. Row ids are assigned at
/// append time in the same order the sealed segments will carry them, so a
/// caller can stage late updates/tombstones on sealed ids through `table_mut`.
#[derive(Debug)]
pub struct ColdWriter {
    table: ColdTable,
    pending: Vec<Vec<ColumnValue>>,
    segment_rows: usize,
    next_row_id: u64,
}

impl ColdWriter {
    /// A writer over `schema` that seals a segment once `segment_rows` rows are
    /// buffered. A zero segment size is refused.
    pub fn new(schema: &[ColumnSchema], segment_rows: usize) -> Result<Self, ColdError> {
        if segment_rows == 0 {
            return Err(ColdError::InvalidRow(
                "segment_rows must be at least 1".to_string(),
            ));
        }
        Ok(ColdWriter {
            table: ColdTable::new(schema),
            pending: Vec::new(),
            segment_rows,
            next_row_id: 0,
        })
    }

    /// The writer's segment size in rows.
    pub fn segment_rows(&self) -> usize {
        self.segment_rows
    }

    /// Rows accepted but not yet sealed.
    pub fn pending_len(&self) -> usize {
        self.pending.len()
    }

    /// The next global row id (equals the number of accepted rows).
    pub fn next_row_id(&self) -> u64 {
        self.next_row_id
    }

    /// Validate and buffer one row, sealing a segment once the buffer is full;
    /// returns the row's global id.
    pub fn append_row(&mut self, row: Vec<ColumnValue>) -> Result<u64, ColdError> {
        validate_row(self.table.schema(), &row)?;
        let row_id = self.next_row_id;
        self.next_row_id += 1;
        self.pending.push(row);
        if self.pending.len() >= self.segment_rows {
            self.flush()?;
        }
        Ok(row_id)
    }

    /// Seal the buffered rows as one segment (no-op when the buffer is empty).
    pub fn flush(&mut self) -> Result<(), ColdError> {
        if self.pending.is_empty() {
            return Ok(());
        }
        let rows = std::mem::take(&mut self.pending);
        self.table.append_rows(&rows)?;
        Ok(())
    }

    /// Read-only view of the sealed table (segments + delta overlay).
    pub fn table(&self) -> &ColdTable {
        &self.table
    }

    /// Mutable view for staging late updates/tombstones on sealed row ids.
    pub fn table_mut(&mut self) -> &mut ColdTable {
        &mut self.table
    }
}

/// Default minimum row count before cold segment metadata/delta cost is
/// worthwhile. This mirrors `scripts/jawnql_bench.pl cold_recommendation`.
pub const DEFAULT_MIN_ROWS: u64 = 1_000;

/// Decision-14 compression floor: cold/plain payload must be at most 0.875
/// (at least 12.5% saved).
pub const DEFAULT_MAX_COLD_OVER_PLAIN: f64 = 0.875;

/// Append-only collections named by slice 8b and measured in the scorecard.
pub const DOCUMENTED_COLLECTIONS: &[&str] = &[
    "continent",
    "mcp_calls",
    "where_calls",
    "window_events",
    "power_sample",
    "power_bucket",
    "webui_latency",
    "agent_step",
];

/// Measured storage profile for one collection.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CollectionProfile {
    /// Rows exported for the measurement.
    pub rows: u64,
    /// Encoded cold payload divided by plain payload.
    pub cold_over_plain: f64,
}

impl CollectionProfile {
    /// Create a measured collection profile.
    pub fn new(rows: u64, cold_over_plain: f64) -> Self {
        Self {
            rows,
            cold_over_plain,
        }
    }
}

/// The one collection enabled live from the measured profile (slice 8b).
pub const LIVE_COLD_COLLECTION: &str = "power_bucket";

/// Fresh measured profile for `power_bucket` on the live house copy
/// (2026-12-31, job 00000714): 4,083 rows, cold/plain 0.4520.
pub const POWER_BUCKET_LIVE_PROFILE: CollectionProfile = CollectionProfile {
    rows: 4_083,
    cold_over_plain: 0.4520,
};

/// The second collection enabled live from its measured profile (job 00001164).
pub const WINDOW_EVENTS_LIVE_COLLECTION: &str = "window_events";

/// Fresh measured profile for `window_events` on the live house copy
/// (2027-01-01, job 00001164): 24,158 rows, cold/plain 0.3385, 66.2% saved.
pub const WINDOW_EVENTS_LIVE_PROFILE: CollectionProfile = CollectionProfile {
    rows: 24_158,
    cold_over_plain: 0.3385,
};

/// The measurement-only recommendation used by the cold profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColdRecommendation {
    /// Too small/hot for cold storage.
    DoNotEnable,
    /// Large enough but below the compression floor.
    Defer,
    /// Meets row-count and compression thresholds.
    EnableCandidate,
}

impl ColdRecommendation {
    /// Stable wire/scorecard token.
    pub fn code(self) -> &'static str {
        match self {
            ColdRecommendation::DoNotEnable => "do_not_enable",
            ColdRecommendation::Defer => "defer",
            ColdRecommendation::EnableCandidate => "enable_candidate",
        }
    }
}

/// Readiness gates beyond the storage measurement.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EnablementGate {
    /// An operator measurement exists for this collection.
    OperatorMeasurement,
    /// Numeric/typed schema migration has landed where needed.
    TypedSchema,
    /// Page-layer zstd/overflow compression is available.
    PageCompression,
    /// The normal SQL read path can query cold segments.
    SqlReadPath,
}

impl EnablementGate {
    /// Stable machine-readable gate code.
    pub fn code(self) -> &'static str {
        match self {
            EnablementGate::OperatorMeasurement => "COLD_GATE_OPERATOR_MEASUREMENT",
            EnablementGate::TypedSchema => "COLD_GATE_TYPED_SCHEMA",
            EnablementGate::PageCompression => "COLD_GATE_PAGE_COMPRESSION",
            EnablementGate::SqlReadPath => "COLD_GATE_SQL_READ_PATH",
        }
    }
}

/// Current integration readiness for a measured collection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CollectionReadiness {
    /// The collection has a current operator measurement.
    pub operator_measurement: bool,
    /// Typed schema/writer support is present.
    pub typed_schema: bool,
    /// Page compression/overflow support is present.
    pub page_compression: bool,
    /// The SQL surface can read cold segments.
    pub sql_read_path: bool,
}

impl CollectionReadiness {
    /// Every integration gate is ready.
    pub fn all_ready() -> Self {
        Self {
            operator_measurement: true,
            typed_schema: true,
            page_compression: true,
            sql_read_path: true,
        }
    }

    /// Gates that are still missing.
    pub fn missing_gates(self) -> Vec<EnablementGate> {
        let mut missing = Vec::new();
        if !self.operator_measurement {
            missing.push(EnablementGate::OperatorMeasurement);
        }
        if !self.typed_schema {
            missing.push(EnablementGate::TypedSchema);
        }
        if !self.page_compression {
            missing.push(EnablementGate::PageCompression);
        }
        if !self.sql_read_path {
            missing.push(EnablementGate::SqlReadPath);
        }
        missing
    }
}

/// Why a collection cannot yet be enabled.
#[derive(Debug, Clone, PartialEq)]
pub enum EnablementBlocker {
    /// The collection has fewer than the policy minimum rows.
    BelowMinimumRows { rows: u64, min_rows: u64 },
    /// The measured ratio does not meet the compression floor.
    CompressionFloorNotMet {
        cold_over_plain: f64,
        max_cold_over_plain: f64,
    },
    /// An integration/readiness gate is still open.
    MissingGate(EnablementGate),
}

impl EnablementBlocker {
    /// Stable machine-readable blocker code.
    pub fn code(&self) -> &'static str {
        match self {
            EnablementBlocker::BelowMinimumRows { .. } => "COLD_BELOW_MIN_ROWS",
            EnablementBlocker::CompressionFloorNotMet { .. } => "COLD_COMPRESSION_FLOOR",
            EnablementBlocker::MissingGate(gate) => gate.code(),
        }
    }
}

/// A per-collection enablement evaluation.
#[derive(Debug, Clone, PartialEq)]
pub struct EnablementDecision {
    collection: String,
    profile: CollectionProfile,
    readiness: CollectionReadiness,
    recommendation: ColdRecommendation,
    blockers: Vec<EnablementBlocker>,
}

impl EnablementDecision {
    /// Collection this decision applies to.
    pub fn collection(&self) -> &str {
        &self.collection
    }

    /// Measured profile used by the decision.
    pub fn profile(&self) -> CollectionProfile {
        self.profile
    }

    /// Readiness state used by the decision.
    pub fn readiness(&self) -> CollectionReadiness {
        self.readiness
    }

    /// Measurement recommendation.
    pub fn recommendation(&self) -> ColdRecommendation {
        self.recommendation
    }

    /// Blockers preventing live enablement.
    pub fn blockers(&self) -> &[EnablementBlocker] {
        &self.blockers
    }

    /// True when the measurement and every integration gate pass.
    pub fn can_enable(&self) -> bool {
        self.blockers.is_empty()
    }
}

/// Thresholds and gate evaluation for cold collection enablement.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ColdPolicy {
    /// Minimum rows for a non-tiny cold collection.
    pub min_rows: u64,
    /// Maximum cold/plain ratio accepted by the compression floor.
    pub max_cold_over_plain: f64,
}

impl Default for ColdPolicy {
    fn default() -> Self {
        Self {
            min_rows: DEFAULT_MIN_ROWS,
            max_cold_over_plain: DEFAULT_MAX_COLD_OVER_PLAIN,
        }
    }
}

impl ColdPolicy {
    /// Create a policy with explicit thresholds.
    pub fn new(min_rows: u64, max_cold_over_plain: f64) -> Self {
        Self {
            min_rows,
            max_cold_over_plain,
        }
    }

    /// Measurement recommendation using the same order as the Perl bench.
    pub fn recommendation(&self, profile: CollectionProfile) -> ColdRecommendation {
        if profile.rows < self.min_rows {
            ColdRecommendation::DoNotEnable
        } else if profile.cold_over_plain <= self.max_cold_over_plain {
            ColdRecommendation::EnableCandidate
        } else {
            ColdRecommendation::Defer
        }
    }

    /// Evaluate a named collection against measurement and integration gates.
    pub fn evaluate(
        &self,
        collection: &str,
        profile: CollectionProfile,
        readiness: CollectionReadiness,
    ) -> EnablementDecision {
        let recommendation = self.recommendation(profile);
        let mut blockers = Vec::new();
        match recommendation {
            ColdRecommendation::DoNotEnable => blockers.push(EnablementBlocker::BelowMinimumRows {
                rows: profile.rows,
                min_rows: self.min_rows,
            }),
            ColdRecommendation::Defer => blockers.push(EnablementBlocker::CompressionFloorNotMet {
                cold_over_plain: profile.cold_over_plain,
                max_cold_over_plain: self.max_cold_over_plain,
            }),
            ColdRecommendation::EnableCandidate => {}
        }
        blockers.extend(
            readiness
                .missing_gates()
                .into_iter()
                .map(EnablementBlocker::MissingGate),
        );
        EnablementDecision {
            collection: collection.to_string(),
            profile,
            readiness,
            recommendation,
            blockers,
        }
    }
}

/// A collection accepted into the cold registry.
#[derive(Debug, Clone, PartialEq)]
pub struct EnabledColdCollection {
    /// Collection name.
    pub name: String,
    /// Measured row count at enablement time.
    pub rows: u64,
    /// Measured cold/plain ratio at enablement time.
    pub cold_over_plain: f64,
}

/// Per-collection cold enablement registry. This is the in-crate path that a
/// later writer/domain/SQL integration can consult; it does not itself change
/// SQLite or enable a live House collection.
#[derive(Debug, Default)]
pub struct ColdEnablement {
    enabled: BTreeMap<String, EnabledColdCollection>,
}

impl ColdEnablement {
    /// Empty registry.
    pub fn new() -> Self {
        Self::default()
    }

    /// Live registry for slice 8b: enable every measured collection whose
    /// profile meets all readiness gates (`power_bucket` and `window_events`).
    /// Other enable candidates (`continent`, `mcp_calls`, ...) stay out of the
    /// live registry.
    pub fn live() -> Self {
        let mut registry = Self::new();
        let policy = ColdPolicy::default();
        let readiness = CollectionReadiness::all_ready();
        for (collection, profile) in [
            (LIVE_COLD_COLLECTION, POWER_BUCKET_LIVE_PROFILE),
            (WINDOW_EVENTS_LIVE_COLLECTION, WINDOW_EVENTS_LIVE_PROFILE),
        ] {
            let decision = policy.evaluate(collection, profile, readiness);
            if decision.can_enable() {
                registry
                    .enable(decision)
                    .expect("measured live profile meets the cold policy");
            }
        }
        registry
    }

    /// Enable a collection only when its decision has no blockers.
    pub fn enable(
        &mut self,
        decision: EnablementDecision,
    ) -> Result<EnabledColdCollection, EnablementDecision> {
        if !decision.can_enable() {
            return Err(decision);
        }
        let record = EnabledColdCollection {
            name: decision.collection.clone(),
            rows: decision.profile.rows,
            cold_over_plain: decision.profile.cold_over_plain,
        };
        self.enabled.insert(record.name.clone(), record.clone());
        Ok(record)
    }

    /// Remove a collection from the registry.
    pub fn disable(&mut self, collection: &str) -> Option<EnabledColdCollection> {
        self.enabled.remove(collection)
    }

    /// Whether a collection is registered as enabled.
    pub fn is_enabled(&self, collection: &str) -> bool {
        self.enabled.contains_key(collection)
    }

    /// Enabled collection names in stable lexicographic order.
    pub fn names(&self) -> Vec<String> {
        self.enabled.keys().cloned().collect()
    }

    /// Accessor for an enabled collection's measured record.
    pub fn enabled(&self, collection: &str) -> Option<&EnabledColdCollection> {
        self.enabled.get(collection)
    }
}

#[cfg(test)]
mod policy_tests {
    use super::*;

    #[test]
    fn policy_thresholds_match_bench_recommendation() {
        let policy = ColdPolicy::default();
        assert_eq!(
            policy.recommendation(CollectionProfile::new(72, 0.3866)),
            ColdRecommendation::DoNotEnable
        );
        assert_eq!(
            policy.recommendation(CollectionProfile::new(16_635, 0.8760)),
            ColdRecommendation::Defer
        );
        assert_eq!(
            policy.recommendation(CollectionProfile::new(23_589, 0.3383)),
            ColdRecommendation::EnableCandidate
        );
        // The bench uses strict `< 1000` and `<= 0.875`.
        assert_eq!(
            policy.recommendation(CollectionProfile::new(999, 0.1)),
            ColdRecommendation::DoNotEnable
        );
        assert_eq!(
            policy.recommendation(CollectionProfile::new(1_000, 0.875)),
            ColdRecommendation::EnableCandidate
        );
    }

    #[test]
    fn enablement_requires_every_readiness_gate() {
        let policy = ColdPolicy::default();
        let decision = policy.evaluate(
            "window_events",
            CollectionProfile::new(23_589, 0.3383),
            CollectionReadiness::default(),
        );
        assert_eq!(
            decision.recommendation(),
            ColdRecommendation::EnableCandidate
        );
        assert!(!decision.can_enable());
        assert_eq!(decision.blockers().len(), 4);
        let codes: Vec<&str> = decision.blockers().iter().map(|b| b.code()).collect();
        assert!(codes.contains(&"COLD_GATE_OPERATOR_MEASUREMENT"));
        assert!(codes.contains(&"COLD_GATE_TYPED_SCHEMA"));
        assert!(codes.contains(&"COLD_GATE_PAGE_COMPRESSION"));
        assert!(codes.contains(&"COLD_GATE_SQL_READ_PATH"));

        let mut registry = ColdEnablement::new();
        let rejected = registry.enable(decision).unwrap_err();
        assert!(!rejected.can_enable());
        assert!(registry.names().is_empty());
    }

    #[test]
    fn registry_accepts_only_a_ready_candidate() {
        let policy = ColdPolicy::default();
        let decision = policy.evaluate(
            "window_events",
            CollectionProfile::new(23_589, 0.3383),
            CollectionReadiness::all_ready(),
        );
        assert!(decision.can_enable());

        let mut registry = ColdEnablement::new();
        let record = registry.enable(decision).unwrap();
        assert_eq!(record.name, "window_events");
        assert_eq!(record.rows, 23_589);
        assert!(registry.is_enabled("window_events"));
        assert_eq!(registry.names(), vec!["window_events".to_string()]);

        let removed = registry.disable("window_events").unwrap();
        assert_eq!(removed.cold_over_plain, 0.3383);
        assert!(!registry.is_enabled("window_events"));
    }

    #[test]
    fn defer_and_small_profiles_keep_policy_blockers() {
        let policy = ColdPolicy::default();
        let deferred = policy.evaluate(
            "where_calls",
            CollectionProfile::new(16_635, 0.8760),
            CollectionReadiness::all_ready(),
        );
        assert_eq!(deferred.recommendation(), ColdRecommendation::Defer);
        assert_eq!(deferred.blockers().len(), 1);
        assert_eq!(deferred.blockers()[0].code(), "COLD_COMPRESSION_FLOOR");

        let tiny = policy.evaluate(
            "webui_latency",
            CollectionProfile::new(72, 0.3866),
            CollectionReadiness::all_ready(),
        );
        assert_eq!(tiny.recommendation(), ColdRecommendation::DoNotEnable);
        assert_eq!(tiny.blockers().len(), 1);
        assert_eq!(tiny.blockers()[0].code(), "COLD_BELOW_MIN_ROWS");
    }

    #[test]
    fn power_bucket_measurement_remains_blocked_on_sql_read_path() {
        let policy = ColdPolicy::default();
        let readiness = CollectionReadiness {
            operator_measurement: true,
            typed_schema: true,
            page_compression: true,
            sql_read_path: false,
        };
        let decision = policy.evaluate(
            "power_bucket",
            CollectionProfile::new(3_162, 0.4526),
            readiness,
        );
        assert_eq!(decision.recommendation(), ColdRecommendation::EnableCandidate);
        assert!(!decision.can_enable());
        assert_eq!(decision.blockers().len(), 1);
        assert_eq!(decision.blockers()[0].code(), "COLD_GATE_SQL_READ_PATH");

        let mut registry = ColdEnablement::new();
        assert!(registry.enable(decision).is_err());
        assert!(registry.names().is_empty());
    }

    #[test]
    fn live_registry_enables_only_the_measured_profiles() {
        let registry = ColdEnablement::live();
        let mut expected = vec![
            LIVE_COLD_COLLECTION.to_string(),
            WINDOW_EVENTS_LIVE_COLLECTION.to_string(),
        ];
        expected.sort();
        assert_eq!(registry.names(), expected);
        assert!(registry.is_enabled("power_bucket"));
        assert!(registry.is_enabled("window_events"));
        for other in DOCUMENTED_COLLECTIONS {
            if *other != LIVE_COLD_COLLECTION && *other != WINDOW_EVENTS_LIVE_COLLECTION {
                assert!(!registry.is_enabled(other), "{other} must stay out");
            }
        }
        assert!(!registry.is_enabled("continent"));
        assert!(!registry.is_enabled("mcp_calls"));
        let power = registry.enabled("power_bucket").unwrap();
        assert_eq!(power.name, "power_bucket");
        assert_eq!(power.rows, 4_083);
        assert_eq!(power.cold_over_plain, 0.4520);
        let windows = registry.enabled("window_events").unwrap();
        assert_eq!(windows.name, "window_events");
        assert_eq!(windows.rows, 24_158);
        assert_eq!(windows.cold_over_plain, 0.3385);
        assert!(registry.enabled("continent").is_none());
    }

    #[test]
    fn live_profile_meets_the_policy_floor_and_minimum() {
        let policy = ColdPolicy::default();
        for (collection, profile, rows, ratio) in [
            (LIVE_COLD_COLLECTION, POWER_BUCKET_LIVE_PROFILE, 4_083u64, 0.4520f64),
            (
                WINDOW_EVENTS_LIVE_COLLECTION,
                WINDOW_EVENTS_LIVE_PROFILE,
                24_158,
                0.3385,
            ),
        ] {
            assert!(profile.rows >= policy.min_rows);
            assert!(profile.cold_over_plain <= policy.max_cold_over_plain);
            assert_eq!(
                policy.recommendation(profile),
                ColdRecommendation::EnableCandidate
            );
            assert_eq!(profile.rows, rows);
            assert_eq!(profile.cold_over_plain, ratio);
            let decision = policy.evaluate(collection, profile, CollectionReadiness::all_ready());
            assert_eq!(decision.collection(), collection);
            assert!(decision.can_enable());
            assert!(decision.blockers().is_empty());
        }
    }

    #[test]
    fn documented_collection_catalog_matches_scorecard() {
        assert_eq!(DOCUMENTED_COLLECTIONS.len(), 8);
        for name in [
            "continent",
            "mcp_calls",
            "where_calls",
            "window_events",
            "power_sample",
            "power_bucket",
            "webui_latency",
            "agent_step",
        ] {
            assert!(DOCUMENTED_COLLECTIONS.contains(&name), "missing {name}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text_schema() -> Vec<ColumnSchema> {
        vec![
            ColumnSchema::new("kind", ColumnKind::Text),
            ColumnSchema::new("n", ColumnKind::Int),
            ColumnSchema::new("ratio", ColumnKind::Float),
            ColumnSchema::new("flag", ColumnKind::Bool),
        ]
    }

    fn row(kind: &str, n: i64, ratio: f64, flag: bool) -> Vec<ColumnValue> {
        vec![
            ColumnValue::Text(kind.to_string()),
            ColumnValue::Int(n),
            ColumnValue::Float(ratio),
            ColumnValue::Bool(flag),
        ]
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-cold");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn dictionary_wins_for_repeated_text() {
        let rows: Vec<Vec<ColumnValue>> = (0..500)
            .map(|i| row(&format!("kind-{}", i % 4), i, 1.5, true))
            .collect();
        let segment = ColumnarSegment::seal(&text_schema(), &rows).unwrap();
        assert!(
            matches!(
                segment.encoding(0),
                Some(Encoding::Rle) | Some(Encoding::Dictionary)
            ),
            "column compresses, got {:?}",
            segment.encoding(0)
        );
        let scanned = segment.scan(&[0, 1], None, None).unwrap();
        assert_eq!(scanned.len(), 500);
        assert_eq!(scanned[7][0], ColumnValue::Text("kind-3".to_string()));
        assert_eq!(scanned[7][1], ColumnValue::Int(7));
    }

    #[test]
    fn rle_and_delta_and_bitpacked_cover_their_shapes() {
        let schema = vec![ColumnSchema::new("v", ColumnKind::Int)];
        let runs: Vec<Vec<ColumnValue>> = (0..300)
            .map(|i| vec![ColumnValue::Int((i / 100) as i64)])
            .collect();
        let run_segment = ColumnarSegment::seal(&schema, &runs).unwrap();
        assert!(
            matches!(
                run_segment.encoding(0),
                Some(Encoding::Rle) | Some(Encoding::Dictionary)
            ),
            "long runs compress, got {:?}",
            run_segment.encoding(0)
        );

        let monotonic: Vec<Vec<ColumnValue>> =
            (0..300).map(|i| vec![ColumnValue::Int(i * 7)]).collect();
        let mono_segment = ColumnarSegment::seal(&schema, &monotonic).unwrap();
        assert!(
            matches!(
                mono_segment.encoding(0),
                Some(Encoding::Delta) | Some(Encoding::BitPacked)
            ),
            "monotonic ints delta/bitpack, got {:?}",
            mono_segment.encoding(0)
        );
        assert!(mono_segment.encoded_bytes() < mono_segment.plain_bytes());
        let scanned = mono_segment.scan(&[0], None, None).unwrap();
        assert_eq!(scanned[299][0], ColumnValue::Int(299 * 7));
        assert_eq!(scanned[0][0], ColumnValue::Int(0));
    }

    #[test]
    fn nulls_round_trip_and_zone_counts_and_predicate_prunes() {
        let schema = vec![ColumnSchema::new("v", ColumnKind::Int)];
        let rows = vec![
            vec![ColumnValue::Int(10)],
            vec![ColumnValue::Null],
            vec![ColumnValue::Int(20)],
            vec![ColumnValue::Null],
            vec![ColumnValue::Int(15)],
        ];
        let segment = ColumnarSegment::seal(&schema, &rows).unwrap();
        let zone = segment.zone_map(0).unwrap();
        assert_eq!(zone.null_count, 2);
        assert_eq!(zone.min, Some(ColumnValue::Int(10)));
        assert_eq!(zone.max, Some(ColumnValue::Int(20)));

        let mut scanned_segments = 0usize;
        let misses = segment
            .scan(
                &[0],
                Some((0, &Predicate::Gt(ColumnValue::Int(100)))),
                Some(&mut scanned_segments),
            )
            .unwrap();
        assert!(misses.is_empty());
        assert_eq!(scanned_segments, 0, "zone map prunes without decoding");

        let hits = segment
            .scan(
                &[0],
                Some((0, &Predicate::Gt(ColumnValue::Int(12)))),
                Some(&mut scanned_segments),
            )
            .unwrap();
        assert_eq!(scanned_segments, 1);
        assert_eq!(
            hits,
            vec![vec![ColumnValue::Int(20)], vec![ColumnValue::Int(15)]]
        );
        let nulls = segment
            .scan(&[0], Some((0, &Predicate::IsNull)), None)
            .unwrap();
        assert_eq!(nulls.len(), 2);
    }

    #[test]
    fn projection_decodes_only_requested_columns() {
        let rows: Vec<Vec<ColumnValue>> =
            (0..50).map(|i| row("k", i, i as f64, i % 2 == 0)).collect();
        let segment = ColumnarSegment::seal(&text_schema(), &rows).unwrap();
        let scanned = segment.scan(&[1, 3], None, None).unwrap();
        assert_eq!(scanned.len(), 50);
        assert_eq!(
            scanned[3],
            vec![ColumnValue::Int(3), ColumnValue::Bool(false)]
        );
    }

    #[test]
    fn segment_bytes_round_trip() {
        let rows: Vec<Vec<ColumnValue>> = (0..120)
            .map(|i| {
                if i % 17 == 0 {
                    vec![
                        ColumnValue::Null,
                        ColumnValue::Int(-3),
                        ColumnValue::Float(2.5),
                        ColumnValue::Bool(true),
                    ]
                } else {
                    row(
                        &format!("s{}", i % 3),
                        i * 3 - 100,
                        i as f64 * 0.5,
                        i % 5 == 0,
                    )
                }
            })
            .collect();
        let segment = ColumnarSegment::seal(&text_schema(), &rows).unwrap();
        let bytes = segment.to_bytes();
        assert!(bytes.starts_with(SEGMENT_MAGIC));
        let restored = ColumnarSegment::from_bytes(&bytes).unwrap();
        assert_eq!(restored.row_count(), 120);
        assert_eq!(restored.schema(), segment.schema());
        for col in 0..4 {
            assert_eq!(restored.encoding(col), segment.encoding(col));
            assert_eq!(restored.zone_map(col), segment.zone_map(col));
        }
        assert_eq!(
            restored.scan(&[0, 1, 2, 3], None, None).unwrap(),
            segment.scan(&[0, 1, 2, 3], None, None).unwrap()
        );
        assert!(ColumnarSegment::from_bytes(&bytes[..20]).is_err());
        assert_eq!(
            ColumnarSegment::from_bytes(&bytes[..20])
                .unwrap_err()
                .code(),
            "COLD_CORRUPT_SEGMENT"
        );
    }

    #[test]
    fn schema_violations_are_refused() {
        let schema = text_schema();
        let short = vec![vec![ColumnValue::Int(1)]];
        assert_eq!(
            ColumnarSegment::seal(&schema, &short).unwrap_err().code(),
            "COLD_INVALID_ROW"
        );
        let wrong_kind = vec![vec![
            ColumnValue::Int(1),
            ColumnValue::Int(1),
            ColumnValue::Float(1.0),
            ColumnValue::Bool(true),
        ]];
        assert!(ColumnarSegment::seal(&schema, &wrong_kind).is_err());
    }

    #[test]
    fn delta_overlay_updates_and_tombstones_without_rewrite() {
        let mut table = ColdTable::new(&text_schema());
        let first = table
            .append_rows(&[row("a", 1, 1.0, true), row("b", 2, 2.0, false)])
            .unwrap();
        let second = table.append_rows(&[row("c", 3, 3.0, true)]).unwrap();
        assert_eq!(first, 0);
        assert_eq!(second, 2);
        assert_eq!(table.segments().len(), 2);

        table.update_row(1, row("b2", 22, 2.5, true)).unwrap();
        table.delete_row(0);
        assert_eq!(table.get_row(0), None);
        assert_eq!(table.get_row(1), Some(row("b2", 22, 2.5, true)));
        assert_eq!(table.get_row(2), Some(row("c", 3, 3.0, true)));
        assert_eq!(table.get_row(9), None);

        let live = table.scan_all(&[0, 1]).unwrap();
        assert_eq!(
            live,
            vec![
                vec![ColumnValue::Text("b2".to_string()), ColumnValue::Int(22)],
                vec![ColumnValue::Text("c".to_string()), ColumnValue::Int(3)],
            ]
        );
        // Sealed segments are untouched by the overlay.
        assert_eq!(table.segments()[0].row_count(), 2);
    }

    #[test]
    fn repetitive_data_compresses_well_below_plain() {
        let schema = vec![
            ColumnSchema::new("src", ColumnKind::Text),
            ColumnSchema::new("seq", ColumnKind::Int),
        ];
        let rows: Vec<Vec<ColumnValue>> = (0..2000)
            .map(|i| {
                vec![
                    ColumnValue::Text("window_events".to_string()),
                    ColumnValue::Int(i),
                ]
            })
            .collect();
        let segment = ColumnarSegment::seal(&schema, &rows).unwrap();
        assert!(
            matches!(
                segment.encoding(0),
                Some(Encoding::Rle) | Some(Encoding::Dictionary)
            ),
            "column compresses, got {:?}",
            segment.encoding(0)
        );
        assert!(
            segment.encoded_bytes() * 4 < segment.plain_bytes(),
            "encoded {} vs plain {}",
            segment.encoded_bytes(),
            segment.plain_bytes()
        );
    }

    #[test]
    fn declared_types_map_to_cold_kinds() {
        assert_eq!(ColumnKind::from_declared_type("INTEGER"), Some(ColumnKind::Int));
        assert_eq!(ColumnKind::from_declared_type("epoch_ms"), Some(ColumnKind::Int));
        assert_eq!(ColumnKind::from_declared_type("duration_ms"), Some(ColumnKind::Int));
        assert_eq!(ColumnKind::from_declared_type("REAL"), Some(ColumnKind::Float));
        assert_eq!(ColumnKind::from_declared_type("money"), Some(ColumnKind::Float));
        assert_eq!(ColumnKind::from_declared_type("VARCHAR(64)"), Some(ColumnKind::Text));
        assert_eq!(ColumnKind::from_declared_type("uuid"), Some(ColumnKind::Text));
        assert_eq!(ColumnKind::from_declared_type("JSON"), Some(ColumnKind::Text));
        assert_eq!(ColumnKind::from_declared_type("boolean"), Some(ColumnKind::Bool));
        assert_eq!(ColumnKind::from_declared_type("BLOB"), None);
        assert_eq!(ColumnKind::from_declared_type("unknown_type"), None);

        let schema = schema_from_declared(&[
            ("ts_ms", "epoch_ms"),
            ("ratio", "REAL"),
            ("src", "TEXT(32)"),
            ("ok", "boolean"),
        ])
        .unwrap();
        assert_eq!(
            schema,
            vec![
                ColumnSchema::new("ts_ms", ColumnKind::Int),
                ColumnSchema::new("ratio", ColumnKind::Float),
                ColumnSchema::new("src", ColumnKind::Text),
                ColumnSchema::new("ok", ColumnKind::Bool),
            ]
        );
        let refused = schema_from_declared(&[("payload", "BLOB")]).unwrap_err();
        assert_eq!(refused.code(), "COLD_INVALID_ROW");
        assert!(refused.to_string().contains("payload"));
    }

    #[test]
    fn cold_writer_batches_flushes_and_matches_plain_scan() {
        let schema = text_schema();
        assert!(ColdWriter::new(&schema, 0).is_err());
        let mut writer = ColdWriter::new(&schema, 2).unwrap();
        assert_eq!(writer.pending_len(), 0);
        assert_eq!(writer.append_row(row("a", 1, 1.0, true)).unwrap(), 0);
        assert_eq!(writer.pending_len(), 1);
        assert_eq!(writer.table().segments().len(), 0);
        assert_eq!(writer.append_row(row("b", 2, 2.0, false)).unwrap(), 1);
        // Sealed at the segment threshold of 2 rows.
        assert_eq!(writer.pending_len(), 0);
        assert_eq!(writer.table().segments().len(), 1);
        assert_eq!(writer.append_row(row("c", 3, 3.0, true)).unwrap(), 2);
        assert_eq!(writer.table().segments().len(), 1);
        writer.flush().unwrap();
        assert_eq!(writer.table().segments().len(), 2);
        assert_eq!(writer.next_row_id(), 3);
        assert!(writer.append_row(vec![ColumnValue::Int(1)]).is_err());

        // The late update and tombstone overlay work on sealed ids.
        writer.table_mut().update_row(1, row("b2", 22, 2.5, true)).unwrap();
        writer.table_mut().delete_row(0);
        assert_eq!(
            writer.table().scan_all(&[0, 1]).unwrap(),
            vec![
                vec![ColumnValue::Text("b2".to_string()), ColumnValue::Int(22)],
                vec![ColumnValue::Text("c".to_string()), ColumnValue::Int(3)],
            ]
        );

        // append_batched seals in order and refuses a zero batch size.
        let mut table = ColdTable::new(&schema);
        let rows = vec![
            row("d", 4, 4.0, true),
            row("e", 5, 5.0, false),
            row("f", 6, 6.0, true),
        ];
        assert_eq!(table.append_batched(&rows, 2).unwrap(), 0);
        assert_eq!(table.segments().len(), 2);
        assert_eq!(table.segments()[0].row_count(), 2);
        assert_eq!(table.segments()[1].row_count(), 1);
        assert_eq!(table.get_row(2), Some(row("f", 6, 6.0, true)));
        assert_eq!(table.append_batched(&rows, 0).unwrap_err().code(), "COLD_INVALID_ROW");
    }
}
