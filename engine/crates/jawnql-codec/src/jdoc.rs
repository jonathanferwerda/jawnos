//! Canonical JDoc v1 document codec (docs/jawnql-format.md section 12,
//! docs/jawnql.md decision 22).
//!
//! JDoc is the native binary `DOCUMENT` value: a 36-byte header, a root value
//! record, a document-local sorted/interned key table and an optional overflow
//! table. Values carry typed tags (null/bool/int/float/decimal/string/bytes/
//! uuid/time/array/object plus off-page string/bytes), containers carry offset
//! tables so a path read can skip straight to one node without decoding the
//! whole document, and canonical byte order (sorted keys, canonical varints,
//! normalised floats/decimals, contiguous children) gives a unique encoding per
//! value for equality, dedupe and SHA-256 hashing.
//!
//! The encoder produces exactly the vectors in docs/jawnql-format.md section
//! 12.6. Decode enforces configurable bounds (`JdocLimits`) and returns the
//! stable `JDOC_MALFORMED` / `JDOC_LIMIT` codes, never panics or unchecked
//! allocations. Large strings/blobs are placed off-page through the
//! `place_overflow` callback (the storage layer writes them to `doc_store`
//! pages and supplies the `OverflowRef`); decoding resolves them through an
//! [`OverflowResolver`] only when the requested path needs them.
//!
//! The simple path API (`doc_get` / `doc_exists` / `doc_keys` /
//! `doc_array_each` / `doc_set`) lives in `jawnql-types`; this module provides
//! the matching offset-walking partial read (`Jdoc::get_path`) and the legacy
//! JSON text edge (`to_json_text`).

use std::cmp::Ordering;

use jawnql_types::{parse_path, Decimal, PathSegment, Value};
use sha2::{Digest, Sha256};

/// Document magic bytes `JD`.
pub const MAGIC: [u8; 2] = *b"JD";
/// JDoc format version in v1.
pub const VERSION: u8 = 1;
/// Fixed header length in bytes.
pub const HEADER_LEN: usize = 36;
/// Fixed offset of the root value record in v1.
pub const ROOT_OFFSET: u32 = HEADER_LEN as u32;
/// Header flag bit 0: canonical document.
pub const FLAG_CANONICAL: u8 = 0x01;
/// Header flag bit 1: the overflow table is non-empty.
pub const FLAG_HAS_OVERFLOW: u8 = 0x02;

/// Value tag: JSON null.
pub const TAG_NULL: u8 = 0x00;
/// Value tag: false.
pub const TAG_FALSE: u8 = 0x01;
/// Value tag: true.
pub const TAG_TRUE: u8 = 0x02;
/// Value tag: int64 (zigzag varint).
pub const TAG_INT: u8 = 0x03;
/// Value tag: IEEE-754 float64 little-endian.
pub const TAG_FLOAT: u8 = 0x04;
/// Value tag: canonical decimal (scale, sign, ULEB128 magnitude).
pub const TAG_DECIMAL: u8 = 0x05;
/// Value tag: inline UTF-8 string.
pub const TAG_STRING: u8 = 0x06;
/// Value tag: inline raw bytes.
pub const TAG_BYTES: u8 = 0x07;
/// Value tag: 16-byte UUID.
pub const TAG_UUID: u8 = 0x08;
/// Value tag: epoch milliseconds UTC (zigzag varint).
pub const TAG_TIME: u8 = 0x09;
/// Value tag: array (count, entries_offset, u32 offsets, values).
pub const TAG_ARRAY: u8 = 0x0A;
/// Value tag: object (count, entries_offset, {key_index, value_offset}, values).
pub const TAG_OBJECT: u8 = 0x0B;
/// Value tag: off-page string (u32 overflow index).
pub const TAG_OFFPAGE_STRING: u8 = 0x86;
/// Value tag: off-page bytes (u32 overflow index).
pub const TAG_OFFPAGE_BYTES: u8 = 0x87;

/// Fixed overflow-table entry length in bytes.
pub const OVERFLOW_ENTRY_LEN: usize = 24;
/// Maximum key length in the key table (u16 length field).
pub const MAX_KEY_LEN: usize = 65_535;
/// Maximum inline string/bytes length in v1 (`docs/jawnql-format.md` 12.4).
pub const MAX_INLINE_LEN: usize = 65_535;
/// Container header length: tag + count + entries_offset.
pub const CONTAINER_HEADER_LEN: usize = 9;

/// Errors with the stable format codes (`JDOC_MALFORMED`, `JDOC_LIMIT`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JdocError {
    /// The bytes are not a valid canonical JDoc value.
    Malformed(String),
    /// A bounded decode/encode limit was exceeded.
    Limit(String),
}

impl JdocError {
    /// Stable error code (`JDOC_MALFORMED` or `JDOC_LIMIT`).
    pub fn code(&self) -> &'static str {
        match self {
            JdocError::Malformed(_) => "JDOC_MALFORMED",
            JdocError::Limit(_) => "JDOC_LIMIT",
        }
    }
}

impl std::fmt::Display for JdocError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            JdocError::Malformed(msg) => write!(f, "JDOC_MALFORMED: {msg}"),
            JdocError::Limit(msg) => write!(f, "JDOC_LIMIT: {msg}"),
        }
    }
}

impl std::error::Error for JdocError {}

fn malformed(msg: impl Into<String>) -> JdocError {
    JdocError::Malformed(msg.into())
}

fn limit(msg: impl Into<String>) -> JdocError {
    JdocError::Limit(msg.into())
}

/// Bounded encode/decode limits (docs/jawnql-format.md 12.4). Decoders never
/// trust offsets or counts before checking them against these bounds and the
/// document length, and never allocate based on an unchecked length.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JdocLimits {
    /// Maximum whole-document size (default 64 MiB).
    pub max_document_bytes: usize,
    /// Maximum nesting depth of containers (default 64).
    pub max_depth: usize,
    /// Maximum keys in one object (default 100000).
    pub max_keys_per_object: usize,
    /// Maximum entries in the document-local key table (default 1000000).
    pub max_key_table: usize,
    /// Maximum inline string/bytes length (default 65535; capped at 65535).
    pub max_inline_len: usize,
    /// Maximum elements in one array (default 1000000).
    pub max_array_count: usize,
    /// Maximum total entries across all arrays/objects (default 1000000).
    pub max_total_entries: usize,
    /// Maximum entries in the overflow table (default 1000000).
    pub max_overflow_entries: usize,
}

impl Default for JdocLimits {
    fn default() -> Self {
        Self {
            max_document_bytes: 64 * 1024 * 1024,
            max_depth: 64,
            max_keys_per_object: 100_000,
            max_key_table: 1_000_000,
            max_inline_len: MAX_INLINE_LEN,
            max_array_count: 1_000_000,
            max_total_entries: 1_000_000,
            max_overflow_entries: 1_000_000,
        }
    }
}

impl JdocLimits {
    pub fn new() -> Self {
        Self::default()
    }

    /// The effective inline length limit (`max_inline_len` capped at 65535).
    fn inline_limit(&self) -> usize {
        self.max_inline_len.min(MAX_INLINE_LEN)
    }
}

/// Encode options: limits and the per-page/collection key-dictionary id carried
/// in the header (`0` = document-local only).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EncodeOptions {
    pub limits: JdocLimits,
    pub key_dict_id: u64,
}

impl Default for EncodeOptions {
    fn default() -> Self {
        Self {
            limits: JdocLimits::default(),
            key_dict_id: 0,
        }
    }
}

impl EncodeOptions {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_limits(mut self, limits: JdocLimits) -> Self {
        self.limits = limits;
        self
    }

    pub fn with_key_dict_id(mut self, key_dict_id: u64) -> Self {
        self.key_dict_id = key_dict_id;
        self
    }
}

/// A reference to a value stored off-page in the `doc_store` overflow space
/// (the 24-byte overflow-table entry, docs/jawnql-format.md 12.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OverflowRef {
    /// Page number in the `doc_store` / overflow page space.
    pub page: u64,
    /// Offset inside the page.
    pub offset: u32,
    /// Stored (compressed/encrypted) payload length.
    pub stored_len: u32,
    /// Original (uncompressed) value length.
    pub original_len: u32,
    /// Codec id used for the stored payload (0 none, 1 lz4, 2 zstd).
    pub codec_id: u8,
}

impl OverflowRef {
    fn to_bytes(self) -> [u8; OVERFLOW_ENTRY_LEN] {
        let mut out = [0u8; OVERFLOW_ENTRY_LEN];
        out[0..8].copy_from_slice(&self.page.to_le_bytes());
        out[8..12].copy_from_slice(&self.offset.to_le_bytes());
        out[12..16].copy_from_slice(&self.stored_len.to_le_bytes());
        out[16..20].copy_from_slice(&self.original_len.to_le_bytes());
        out[20] = self.codec_id;
        // bytes 21..24 are reserved zero
        out
    }

    fn from_bytes(bytes: &[u8]) -> Result<Self, JdocError> {
        debug_assert!(bytes.len() >= OVERFLOW_ENTRY_LEN);
        let page = u64::from_le_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        ]);
        let offset = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
        let stored_len = u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]);
        let original_len = u32::from_le_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let codec_id = bytes[20];
        if bytes[21] != 0 || bytes[22] != 0 || bytes[23] != 0 {
            return Err(malformed("overflow entry reserved bytes are not zero"));
        }
        Ok(Self {
            page,
            offset,
            stored_len,
            original_len,
            codec_id,
        })
    }
}

/// The kind of value offered to an overflow placer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OverflowKind {
    String,
    Bytes,
}

/// Resolves an off-page value when decoding (or reading a path) needs it.
/// The storage layer implements it by reading the `doc_store` page, checking
/// the page bounds and applying the recorded codec.
pub trait OverflowResolver {
    fn resolve(&self, reference: &OverflowRef) -> Result<Vec<u8>, JdocError>;
}

impl<F> OverflowResolver for F
where
    F: Fn(&OverflowRef) -> Result<Vec<u8>, JdocError>,
{
    fn resolve(&self, reference: &OverflowRef) -> Result<Vec<u8>, JdocError> {
        self(reference)
    }
}

/// The parsed 36-byte JDoc header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Header {
    pub version: u8,
    pub flags: u8,
    pub total_len: u32,
    pub root_offset: u32,
    pub key_count: u32,
    pub keys_offset: u32,
    pub overflow_count: u32,
    pub overflow_offset: u32,
    pub key_dict_id: u64,
}

impl Header {
    pub fn is_canonical(&self) -> bool {
        self.flags & FLAG_CANONICAL != 0
    }

    pub fn has_overflow(&self) -> bool {
        self.flags & FLAG_HAS_OVERFLOW != 0
    }
}

// ---------------------------------------------------------------------------
// Encoding
// ---------------------------------------------------------------------------

/// Encode a value as canonical JDoc v1 with default limits, all values inline.
pub fn encode_document(value: &Value) -> Result<Vec<u8>, JdocError> {
    encode_document_with(value, &EncodeOptions::default(), |_, _| Ok(None))
}

/// Encode a value as canonical JDoc v1, offering every string/bytes value to
/// `place_overflow`; returning `Some(OverflowRef)` stores the value off-page and
/// writes an `0x86`/`0x87` tag plus an overflow-table entry instead of the
/// bytes. The reference's `original_len` must equal the value's byte length.
pub fn encode_document_with<F>(
    value: &Value,
    options: &EncodeOptions,
    mut place_overflow: F,
) -> Result<Vec<u8>, JdocError>
where
    F: FnMut(OverflowKind, &[u8]) -> Result<Option<OverflowRef>, JdocError>,
{
    let limits = options.limits;
    let mut keys: Vec<String> = Vec::new();
    collect_keys(value, &mut keys)?;
    keys.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    keys.dedup();
    if keys.len() > limits.max_key_table {
        return Err(limit(format!(
            "document has {} keys, over the {} key-table limit",
            keys.len(),
            limits.max_key_table
        )));
    }
    if keys.len() > u32::MAX as usize {
        return Err(limit("document key table exceeds u32 count"));
    }

    let mut state = EncodeState {
        keys,
        limits,
        overflow: Vec::new(),
        entries_used: 0,
    };
    let mut root = Vec::new();
    state.encode_value(&mut root, value, 0, &mut place_overflow)?;

    let root_len =
        u32::try_from(root.len()).map_err(|_| limit("document root record exceeds u32 length"))?;
    let after_root = HEADER_LEN
        .checked_add(root.len())
        .ok_or_else(|| limit("document length overflow"))?;
    let after_root_u32 =
        u32::try_from(after_root).map_err(|_| limit("document length exceeds u32"))?;

    let mut key_table = Vec::new();
    if !state.keys.is_empty() {
        let count = state.keys.len() as u32;
        let base = 4usize
            .checked_add(
                4usize
                    .checked_mul(state.keys.len())
                    .ok_or_else(|| limit("key table length overflow"))?,
            )
            .ok_or_else(|| limit("key table length overflow"))?;
        let mut offsets = Vec::with_capacity(state.keys.len());
        let mut entries = Vec::new();
        for key in &state.keys {
            let rel = base
                .checked_add(entries.len())
                .ok_or_else(|| limit("key table offset overflow"))?;
            offsets.push(u32::try_from(rel).map_err(|_| limit("key table offset exceeds u32"))?);
            let bytes = key.as_bytes();
            let key_len = u16::try_from(bytes.len())
                .map_err(|_| limit(format!("object key is {} bytes, over 65535", bytes.len())))?;
            entries.extend_from_slice(&key_len.to_le_bytes());
            entries.extend_from_slice(bytes);
        }
        key_table.extend_from_slice(&count.to_le_bytes());
        for offset in offsets {
            key_table.extend_from_slice(&offset.to_le_bytes());
        }
        key_table.extend_from_slice(&entries);
    }

    let mut overflow_table = Vec::new();
    if !state.overflow.is_empty() {
        overflow_table.reserve(state.overflow.len() * OVERFLOW_ENTRY_LEN);
        for reference in &state.overflow {
            overflow_table.extend_from_slice(&reference.to_bytes());
        }
    }

    let keys_offset: u32 = if state.keys.is_empty() {
        0
    } else {
        after_root_u32
    };
    let overflow_offset: u32 = if state.overflow.is_empty() {
        0
    } else {
        u32::try_from(after_root + key_table.len())
            .map_err(|_| limit("overflow table offset exceeds u32"))?
    };
    let total_len = after_root
        .checked_add(key_table.len())
        .and_then(|n| n.checked_add(overflow_table.len()))
        .ok_or_else(|| limit("document length overflow"))?;
    if total_len > limits.max_document_bytes {
        return Err(limit(format!(
            "document is {total_len} bytes, over the {} byte limit",
            limits.max_document_bytes
        )));
    }
    let total_len_u32 =
        u32::try_from(total_len).map_err(|_| limit("document length exceeds u32"))?;
    let _ = root_len;

    let mut flags = FLAG_CANONICAL;
    if !state.overflow.is_empty() {
        flags |= FLAG_HAS_OVERFLOW;
    }

    let mut out = Vec::with_capacity(total_len);
    out.extend_from_slice(&MAGIC);
    out.push(VERSION);
    out.push(flags);
    out.extend_from_slice(&total_len_u32.to_le_bytes());
    out.extend_from_slice(&ROOT_OFFSET.to_le_bytes());
    out.extend_from_slice(&(state.keys.len() as u32).to_le_bytes());
    out.extend_from_slice(&keys_offset.to_le_bytes());
    out.extend_from_slice(&(state.overflow.len() as u32).to_le_bytes());
    out.extend_from_slice(&overflow_offset.to_le_bytes());
    out.extend_from_slice(&options.key_dict_id.to_le_bytes());
    debug_assert_eq!(out.len(), HEADER_LEN);
    out.extend_from_slice(&root);
    out.extend_from_slice(&key_table);
    out.extend_from_slice(&overflow_table);
    debug_assert_eq!(out.len(), total_len);
    Ok(out)
}

fn collect_keys(value: &Value, keys: &mut Vec<String>) -> Result<(), JdocError> {
    match value {
        Value::Array(items) => {
            for item in items {
                collect_keys(item, keys)?;
            }
        }
        Value::Object(entries) => {
            for (key, child) in entries {
                if key.len() > MAX_KEY_LEN {
                    return Err(limit(format!(
                        "object key is {} bytes, over {MAX_KEY_LEN}",
                        key.len()
                    )));
                }
                keys.push(key.clone());
                collect_keys(child, keys)?;
            }
        }
        _ => {}
    }
    Ok(())
}

struct EncodeState {
    keys: Vec<String>,
    limits: JdocLimits,
    overflow: Vec<OverflowRef>,
    entries_used: usize,
}

impl EncodeState {
    fn key_index(&self, key: &str) -> Result<u32, JdocError> {
        match self
            .keys
            .binary_search_by(|candidate| candidate.as_bytes().cmp(key.as_bytes()))
        {
            Ok(index) => u32::try_from(index).map_err(|_| limit("key table index exceeds u32")),
            Err(_) => Err(malformed(
                "internal error: object key missing from key table",
            )),
        }
    }

    fn count_entries(&mut self, count: usize) -> Result<(), JdocError> {
        self.entries_used = self
            .entries_used
            .checked_add(count)
            .ok_or_else(|| limit("document entry count overflow"))?;
        if self.entries_used > self.limits.max_total_entries {
            return Err(limit(format!(
                "document has more than {} entries",
                self.limits.max_total_entries
            )));
        }
        Ok(())
    }

    fn push_overflow(&mut self, reference: OverflowRef) -> Result<u32, JdocError> {
        if self.overflow.len() >= self.limits.max_overflow_entries {
            return Err(limit(format!(
                "document has more than {} overflow entries",
                self.limits.max_overflow_entries
            )));
        }
        self.overflow.push(reference);
        u32::try_from(self.overflow.len() - 1).map_err(|_| limit("overflow index exceeds u32"))
    }

    fn encode_value<F>(
        &mut self,
        out: &mut Vec<u8>,
        value: &Value,
        depth: usize,
        place_overflow: &mut F,
    ) -> Result<(), JdocError>
    where
        F: FnMut(OverflowKind, &[u8]) -> Result<Option<OverflowRef>, JdocError>,
    {
        if depth > self.limits.max_depth {
            return Err(limit(format!(
                "nesting depth exceeds the {} level limit",
                self.limits.max_depth
            )));
        }
        match value {
            Value::Null => out.push(TAG_NULL),
            Value::Bool(false) => out.push(TAG_FALSE),
            Value::Bool(true) => out.push(TAG_TRUE),
            Value::Int(number) => {
                out.push(TAG_INT);
                write_varint(out, zigzag_encode(*number));
            }
            Value::Float(number) => {
                if number.is_nan() || number.is_infinite() {
                    return Err(malformed("NaN and infinity are not valid JDoc floats"));
                }
                // Normalise -0.0 to +0.0 (canonical rule 12.3).
                let normalized = if *number == 0.0 { 0.0f64 } else { *number };
                out.push(TAG_FLOAT);
                out.extend_from_slice(&normalized.to_bits().to_le_bytes());
            }
            Value::Decimal(decimal) => {
                let canonical =
                    Decimal::canonical(decimal.scale, decimal.negative, decimal.magnitude);
                out.push(TAG_DECIMAL);
                out.push(canonical.scale);
                out.push(if canonical.negative { 1 } else { 0 });
                write_uleb128_u128(out, canonical.magnitude);
            }
            Value::Text(text) => {
                let bytes = text.as_bytes();
                if let Some(reference) = place_overflow(OverflowKind::String, bytes)? {
                    check_overflow_ref(&reference, bytes.len())?;
                    let index = self.push_overflow(reference)?;
                    out.push(TAG_OFFPAGE_STRING);
                    out.extend_from_slice(&index.to_le_bytes());
                } else {
                    if bytes.len() > self.limits.inline_limit() {
                        return Err(limit(format!(
                            "inline string is {} bytes, over the {} byte limit",
                            bytes.len(),
                            self.limits.inline_limit()
                        )));
                    }
                    out.push(TAG_STRING);
                    write_varint(out, bytes.len() as u64);
                    out.extend_from_slice(bytes);
                }
            }
            Value::Bytes(bytes) => {
                if let Some(reference) = place_overflow(OverflowKind::Bytes, bytes)? {
                    check_overflow_ref(&reference, bytes.len())?;
                    let index = self.push_overflow(reference)?;
                    out.push(TAG_OFFPAGE_BYTES);
                    out.extend_from_slice(&index.to_le_bytes());
                } else {
                    if bytes.len() > self.limits.inline_limit() {
                        return Err(limit(format!(
                            "inline bytes are {} bytes, over the {} byte limit",
                            bytes.len(),
                            self.limits.inline_limit()
                        )));
                    }
                    out.push(TAG_BYTES);
                    write_varint(out, bytes.len() as u64);
                    out.extend_from_slice(bytes);
                }
            }
            Value::Uuid(uuid) => {
                out.push(TAG_UUID);
                out.extend_from_slice(uuid);
            }
            Value::Time(time) => {
                out.push(TAG_TIME);
                write_varint(out, zigzag_encode(*time));
            }
            Value::Array(items) => {
                let count = items.len();
                if count > self.limits.max_array_count {
                    return Err(limit(format!(
                        "array has {count} elements, over the {} limit",
                        self.limits.max_array_count
                    )));
                }
                self.count_entries(count)?;
                let count_u32 =
                    u32::try_from(count).map_err(|_| limit("array count exceeds u32"))?;
                let entries_offset = CONTAINER_HEADER_LEN;
                let table_bytes = count
                    .checked_mul(4)
                    .ok_or_else(|| limit("array entry table length overflow"))?;
                let base = entries_offset
                    .checked_add(table_bytes)
                    .ok_or_else(|| limit("array entry table length overflow"))?;
                let mut body = Vec::new();
                let mut offsets = Vec::with_capacity(count);
                for item in items {
                    let rel = base
                        .checked_add(body.len())
                        .ok_or_else(|| limit("array offset overflow"))?;
                    offsets
                        .push(u32::try_from(rel).map_err(|_| limit("array offset exceeds u32"))?);
                    self.encode_value(&mut body, item, depth + 1, place_overflow)?;
                }
                out.push(TAG_ARRAY);
                out.extend_from_slice(&count_u32.to_le_bytes());
                out.extend_from_slice(&(entries_offset as u32).to_le_bytes());
                for offset in offsets {
                    out.extend_from_slice(&offset.to_le_bytes());
                }
                out.extend_from_slice(&body);
            }
            Value::Object(entries) => {
                let count = entries.len();
                if count > self.limits.max_keys_per_object {
                    return Err(limit(format!(
                        "object has {count} keys, over the {} key limit",
                        self.limits.max_keys_per_object
                    )));
                }
                self.count_entries(count)?;
                let count_u32 =
                    u32::try_from(count).map_err(|_| limit("object count exceeds u32"))?;
                let mut sorted: Vec<&(String, Value)> = entries.iter().collect();
                sorted.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
                for pair in sorted.windows(2) {
                    if pair[0].0 == pair[1].0 {
                        return Err(malformed(format!("duplicate object key {:?}", pair[0].0)));
                    }
                }
                let entries_offset = CONTAINER_HEADER_LEN;
                let table_bytes = count
                    .checked_mul(8)
                    .ok_or_else(|| limit("object entry table length overflow"))?;
                let base = entries_offset
                    .checked_add(table_bytes)
                    .ok_or_else(|| limit("object entry table length overflow"))?;
                let mut body = Vec::new();
                let mut table = Vec::with_capacity(table_bytes);
                for (key, child) in &sorted {
                    let key_index = self.key_index(key)?;
                    let rel = base
                        .checked_add(body.len())
                        .ok_or_else(|| limit("object offset overflow"))?;
                    let value_offset =
                        u32::try_from(rel).map_err(|_| limit("object offset exceeds u32"))?;
                    table.extend_from_slice(&key_index.to_le_bytes());
                    table.extend_from_slice(&value_offset.to_le_bytes());
                    self.encode_value(&mut body, child, depth + 1, place_overflow)?;
                }
                out.push(TAG_OBJECT);
                out.extend_from_slice(&count_u32.to_le_bytes());
                out.extend_from_slice(&(entries_offset as u32).to_le_bytes());
                out.extend_from_slice(&table);
                out.extend_from_slice(&body);
            }
        }
        Ok(())
    }
}

fn check_overflow_ref(reference: &OverflowRef, data_len: usize) -> Result<(), JdocError> {
    let expected =
        u32::try_from(data_len).map_err(|_| limit("off-page value exceeds u32 length"))?;
    if reference.original_len != expected {
        return Err(malformed(format!(
            "overflow reference original_len {} does not match the {expected} byte value",
            reference.original_len
        )));
    }
    Ok(())
}

fn zigzag_encode(number: i64) -> u64 {
    ((number << 1) ^ (number >> 63)) as u64
}

fn zigzag_decode(raw: u64) -> i64 {
    ((raw >> 1) as i64) ^ -((raw & 1) as i64)
}

fn write_varint(out: &mut Vec<u8>, mut value: u64) {
    loop {
        let mut byte = (value & 0x7f) as u8;
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            break;
        }
    }
}

fn write_uleb128_u128(out: &mut Vec<u8>, mut value: u128) {
    loop {
        let mut byte = (value & 0x7f) as u8;
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            break;
        }
    }
}

fn read_varint(bytes: &[u8], pos: &mut usize, end: usize) -> Result<u64, JdocError> {
    let start = *pos;
    let mut value = 0u64;
    let mut shift = 0u32;
    loop {
        if *pos >= end {
            return Err(malformed("truncated varint"));
        }
        let byte = bytes[*pos];
        *pos += 1;
        let chunk = (byte & 0x7f) as u64;
        if shift >= 64 {
            return Err(malformed("varint is longer than 10 bytes"));
        }
        if shift == 63 && chunk > 1 {
            return Err(malformed("varint overflows u64"));
        }
        value |= chunk << shift;
        if byte & 0x80 == 0 {
            if *pos - start > 1 && byte == 0 {
                return Err(malformed("non-canonical varint"));
            }
            return Ok(value);
        }
        shift += 7;
    }
}

fn read_uleb128_u128(bytes: &[u8], pos: &mut usize, end: usize) -> Result<u128, JdocError> {
    let start = *pos;
    let mut value = 0u128;
    let mut shift = 0u32;
    loop {
        if *pos >= end {
            return Err(malformed("truncated decimal magnitude"));
        }
        let byte = bytes[*pos];
        *pos += 1;
        let chunk = (byte & 0x7f) as u128;
        if shift >= 128 {
            if chunk != 0 {
                return Err(limit("decimal magnitude exceeds 128 bits"));
            }
        } else {
            if chunk > (u128::MAX >> shift) {
                return Err(limit("decimal magnitude exceeds 128 bits"));
            }
            value |= chunk << shift;
        }
        if byte & 0x80 == 0 {
            if *pos - start > 1 && byte == 0 {
                return Err(malformed("non-canonical decimal magnitude"));
            }
            return Ok(value);
        }
        shift += 7;
    }
}

fn need(bytes: &[u8], at: usize, len: usize, end: usize) -> Result<(), JdocError> {
    let stop = at
        .checked_add(len)
        .ok_or_else(|| malformed("offset overflow"))?;
    if stop > end || stop > bytes.len() {
        return Err(malformed(
            "field runs past the end of the document value section",
        ));
    }
    Ok(())
}

fn read_u16_at(bytes: &[u8], at: usize, end: usize) -> Result<u16, JdocError> {
    need(bytes, at, 2, end)?;
    Ok(u16::from_le_bytes([bytes[at], bytes[at + 1]]))
}

fn read_u32_at(bytes: &[u8], at: usize, end: usize) -> Result<u32, JdocError> {
    need(bytes, at, 4, end)?;
    Ok(u32::from_le_bytes([
        bytes[at],
        bytes[at + 1],
        bytes[at + 2],
        bytes[at + 3],
    ]))
}

fn read_u64_at(bytes: &[u8], at: usize, end: usize) -> Result<u64, JdocError> {
    need(bytes, at, 8, end)?;
    let mut raw = [0u8; 8];
    raw.copy_from_slice(&bytes[at..at + 8]);
    Ok(u64::from_le_bytes(raw))
}

// ---------------------------------------------------------------------------
// Decoding and partial path reads
// ---------------------------------------------------------------------------

/// A validated view over a JDoc v1 byte buffer. Opening checks the header,
/// key table and overflow table bounds; values are decoded lazily, and
/// [`Jdoc::get_path`] walks only the records along the requested path (an
/// unrelated off-page value is never resolved).
#[derive(Debug, Clone)]
pub struct Jdoc<'a> {
    bytes: &'a [u8],
    limits: JdocLimits,
    header: Header,
    keys: Vec<&'a str>,
    overflow: Vec<OverflowRef>,
    value_end: usize,
}

impl<'a> Jdoc<'a> {
    /// Open and validate the document structure against `limits`.
    pub fn open(bytes: &'a [u8], limits: &JdocLimits) -> Result<Self, JdocError> {
        let limits = *limits;
        if bytes.len() > limits.max_document_bytes {
            return Err(limit(format!(
                "document is {} bytes, over the {} byte limit",
                bytes.len(),
                limits.max_document_bytes
            )));
        }
        if bytes.len() < HEADER_LEN {
            return Err(malformed(format!(
                "truncated JDoc header ({} bytes, need {HEADER_LEN})",
                bytes.len()
            )));
        }
        if bytes[0..2] != MAGIC {
            return Err(malformed("bad JDoc magic"));
        }
        let version = bytes[2];
        if version != VERSION {
            return Err(malformed(format!("unsupported JDoc version {version}")));
        }
        let flags = bytes[3];
        if flags & !(FLAG_CANONICAL | FLAG_HAS_OVERFLOW) != 0 {
            return Err(malformed(format!("unknown JDoc flags 0x{flags:02x}")));
        }
        if flags & FLAG_CANONICAL == 0 {
            return Err(malformed("JDoc canonical flag is not set"));
        }
        let end = bytes.len();
        let total_len = read_u32_at(bytes, 4, end)?;
        let root_offset = read_u32_at(bytes, 8, end)?;
        let key_count = read_u32_at(bytes, 12, end)?;
        let keys_offset = read_u32_at(bytes, 16, end)?;
        let overflow_count = read_u32_at(bytes, 20, end)?;
        let overflow_offset = read_u32_at(bytes, 24, end)?;
        let key_dict_id = read_u64_at(bytes, 28, end)?;
        let header = Header {
            version,
            flags,
            total_len,
            root_offset,
            key_count,
            keys_offset,
            overflow_count,
            overflow_offset,
            key_dict_id,
        };

        if total_len as usize != end {
            return Err(malformed(format!(
                "total_len {total_len} does not match the {end} document bytes"
            )));
        }
        if root_offset != ROOT_OFFSET {
            return Err(malformed(format!(
                "root_offset {root_offset} is not {ROOT_OFFSET} for v1"
            )));
        }
        let has_overflow_flag = flags & FLAG_HAS_OVERFLOW != 0;
        if has_overflow_flag != (overflow_count > 0) {
            return Err(malformed("has_overflow flag disagrees with overflow_count"));
        }
        if key_count as usize > limits.max_key_table {
            return Err(limit(format!(
                "key table has {key_count} keys, over the {} limit",
                limits.max_key_table
            )));
        }
        if overflow_count as usize > limits.max_overflow_entries {
            return Err(limit(format!(
                "overflow table has {overflow_count} entries, over the {} limit",
                limits.max_overflow_entries
            )));
        }

        // Work out the value-section end and validate the table offsets.
        let mut value_end: usize;
        if key_count > 0 {
            if keys_offset == 0 {
                return Err(malformed("keys_offset is 0 with a nonzero key_count"));
            }
            let keys_offset_usize = keys_offset as usize;
            if keys_offset_usize < HEADER_LEN || keys_offset_usize >= end {
                return Err(malformed(format!(
                    "keys_offset {keys_offset} is outside the document"
                )));
            }
            value_end = keys_offset_usize;
        } else {
            if keys_offset != 0 {
                return Err(malformed("keys_offset must be 0 when key_count is 0"));
            }
            value_end = end;
        }

        if overflow_count > 0 {
            if overflow_offset == 0 {
                return Err(malformed(
                    "overflow_offset is 0 with a nonzero overflow_count",
                ));
            }
            let overflow_offset_usize = overflow_offset as usize;
            let table_len = (overflow_count as usize)
                .checked_mul(OVERFLOW_ENTRY_LEN)
                .ok_or_else(|| malformed("overflow table length overflow"))?;
            let table_end = overflow_offset_usize
                .checked_add(table_len)
                .ok_or_else(|| malformed("overflow table end overflow"))?;
            if overflow_offset_usize < HEADER_LEN || table_end != end {
                return Err(malformed(format!(
                    "overflow table at {overflow_offset} (+{table_len}) does not end at total_len {end}"
                )));
            }
            if key_count > 0 {
                if overflow_offset_usize < keys_offset as usize {
                    return Err(malformed("overflow table lies before the key table"));
                }
            } else {
                value_end = overflow_offset_usize;
            }
        } else if overflow_offset != 0 {
            return Err(malformed(
                "overflow_offset must be 0 when overflow_count is 0",
            ));
        }

        if value_end <= HEADER_LEN {
            return Err(malformed("document has no room for a root record"));
        }

        let keys = if key_count > 0 {
            let table_end = if overflow_count > 0 {
                overflow_offset as usize
            } else {
                end
            };
            parse_key_table(bytes, keys_offset as usize, table_end, key_count)?
        } else {
            Vec::new()
        };

        let overflow = if overflow_count > 0 {
            let start = overflow_offset as usize;
            let mut entries = Vec::with_capacity(overflow_count as usize);
            for i in 0..overflow_count as usize {
                let at = start + i * OVERFLOW_ENTRY_LEN;
                entries.push(OverflowRef::from_bytes(
                    &bytes[at..at + OVERFLOW_ENTRY_LEN],
                )?);
            }
            entries
        } else {
            Vec::new()
        };

        Ok(Self {
            bytes,
            limits,
            header,
            keys,
            overflow,
            value_end,
        })
    }

    /// Open with the default limits.
    pub fn open_default(bytes: &'a [u8]) -> Result<Self, JdocError> {
        Self::open(bytes, &JdocLimits::default())
    }

    pub fn header(&self) -> &Header {
        &self.header
    }

    /// Document-local key table in canonical (UTF-8 byte) order.
    pub fn keys(&self) -> &[&'a str] {
        &self.keys
    }

    /// Overflow table entries in document order.
    pub fn overflow(&self) -> &[OverflowRef] {
        &self.overflow
    }

    /// The raw canonical document bytes.
    pub fn bytes(&self) -> &'a [u8] {
        self.bytes
    }

    pub fn limits(&self) -> &JdocLimits {
        &self.limits
    }

    /// SHA-256 over the canonical document bytes (the canonical document hash,
    /// docs/jawnql-format.md 12.3).
    pub fn canonical_hash(&self) -> [u8; 32] {
        sha256(self.bytes)
    }

    /// Decode the whole document into a [`Value`]. Off-page values require a
    /// resolver, otherwise decoding errors with `JDOC_MALFORMED`.
    pub fn to_value(&self, resolver: Option<&dyn OverflowResolver>) -> Result<Value, JdocError> {
        let mut ctx = DecodeCtx {
            resolver,
            entries_used: 0,
        };
        let (value, record_end) =
            self.decode_value(self.header.root_offset as usize, 0, &mut ctx)?;
        if record_end != self.value_end {
            return Err(malformed(format!(
                "root record ends at {record_end}, expected {}",
                self.value_end
            )));
        }
        Ok(value)
    }

    /// Full structural validation: decode every record and check that it
    /// exactly fills the value section (canonical layout, bounds, tags, keys).
    pub fn validate(&self, resolver: Option<&dyn OverflowResolver>) -> Result<(), JdocError> {
        self.to_value(resolver).map(|_| ())
    }

    /// Read the value at a parsed path, decoding only the records along the
    /// path and the requested subtree. Returns `Ok(None)` when the path is
    /// missing.
    pub fn get(
        &self,
        segments: &[PathSegment],
        resolver: Option<&dyn OverflowResolver>,
    ) -> Result<Option<Value>, JdocError> {
        let Some((offset, depth)) = self.locate(segments)? else {
            return Ok(None);
        };
        let mut ctx = DecodeCtx {
            resolver,
            entries_used: 0,
        };
        let (value, _end) = self.decode_value(offset, depth, &mut ctx)?;
        Ok(Some(value))
    }

    /// Read the value at a path string (`"a.b"`, `"$.a.b"`, `"items[0]"`,
    /// `"$[\"a.b\"]"`), decoding only the records along the path.
    pub fn get_path(
        &self,
        path: &str,
        resolver: Option<&dyn OverflowResolver>,
    ) -> Result<Option<Value>, JdocError> {
        let segments =
            parse_path(path).map_err(|err| malformed(format!("invalid document path: {err}")))?;
        self.get(&segments, resolver)
    }

    /// Walk `segments` using the offset/entry tables without decoding sibling
    /// values. Returns the node offset and its nesting depth, or `None` when
    /// the path is missing.
    fn locate(&self, segments: &[PathSegment]) -> Result<Option<(usize, usize)>, JdocError> {
        let mut offset = self.header.root_offset as usize;
        let mut depth = 0usize;
        for segment in segments {
            if offset >= self.value_end {
                return Err(malformed("value offset is outside the value section"));
            }
            let tag = self.bytes[offset];
            match segment {
                PathSegment::Key(key) => {
                    if tag != TAG_OBJECT {
                        return Ok(None);
                    }
                    depth += 1;
                    if depth > self.limits.max_depth {
                        return Err(limit(format!(
                            "nesting depth exceeds the {} level limit",
                            self.limits.max_depth
                        )));
                    }
                    let count = read_u32_at(self.bytes, offset + 1, self.value_end)? as usize;
                    let entries_offset = read_u32_at(self.bytes, offset + 5, self.value_end)?;
                    if entries_offset != CONTAINER_HEADER_LEN as u32 {
                        return Err(malformed("object entries_offset is not 9"));
                    }
                    if count > self.limits.max_keys_per_object {
                        return Err(limit(format!(
                            "object has {count} keys, over the {} key limit",
                            self.limits.max_keys_per_object
                        )));
                    }
                    let table_start = offset
                        .checked_add(CONTAINER_HEADER_LEN)
                        .ok_or_else(|| malformed("object table offset overflow"))?;
                    need(self.bytes, table_start, 8 * count, self.value_end)?;
                    let mut lo = 0usize;
                    let mut hi = count;
                    let mut found = None;
                    while lo < hi {
                        let mid = lo + (hi - lo) / 2;
                        let entry = table_start + mid * 8;
                        let key_index = read_u32_at(self.bytes, entry, self.value_end)? as usize;
                        let Some(candidate) = self.keys.get(key_index) else {
                            return Err(malformed("object key index is out of range"));
                        };
                        match candidate.as_bytes().cmp(key.as_bytes()) {
                            Ordering::Equal => {
                                found = Some(mid);
                                break;
                            }
                            Ordering::Less => lo = mid + 1,
                            Ordering::Greater => hi = mid,
                        }
                    }
                    let Some(mid) = found else {
                        return Ok(None);
                    };
                    let rel = read_u32_at(self.bytes, table_start + mid * 8 + 4, self.value_end)?
                        as usize;
                    offset = offset
                        .checked_add(rel)
                        .ok_or_else(|| malformed("object value offset overflow"))?;
                }
                PathSegment::Index(index) => {
                    if tag != TAG_ARRAY {
                        return Ok(None);
                    }
                    depth += 1;
                    if depth > self.limits.max_depth {
                        return Err(limit(format!(
                            "nesting depth exceeds the {} level limit",
                            self.limits.max_depth
                        )));
                    }
                    let count = read_u32_at(self.bytes, offset + 1, self.value_end)? as usize;
                    let entries_offset = read_u32_at(self.bytes, offset + 5, self.value_end)?;
                    if entries_offset != CONTAINER_HEADER_LEN as u32 {
                        return Err(malformed("array entries_offset is not 9"));
                    }
                    if count > self.limits.max_array_count {
                        return Err(limit(format!(
                            "array has {count} elements, over the {} limit",
                            self.limits.max_array_count
                        )));
                    }
                    if *index >= count {
                        return Ok(None);
                    }
                    let entry = offset
                        .checked_add(CONTAINER_HEADER_LEN)
                        .and_then(|start| start.checked_add(4 * *index))
                        .ok_or_else(|| malformed("array entry offset overflow"))?;
                    let rel = read_u32_at(self.bytes, entry, self.value_end)? as usize;
                    offset = offset
                        .checked_add(rel)
                        .ok_or_else(|| malformed("array value offset overflow"))?;
                }
            }
        }
        if offset >= self.value_end {
            return Err(malformed("value offset is outside the value section"));
        }
        Ok(Some((offset, depth)))
    }

    fn decode_value(
        &self,
        offset: usize,
        depth: usize,
        ctx: &mut DecodeCtx<'_>,
    ) -> Result<(Value, usize), JdocError> {
        if depth > self.limits.max_depth {
            return Err(limit(format!(
                "nesting depth exceeds the {} level limit",
                self.limits.max_depth
            )));
        }
        if offset >= self.value_end {
            return Err(malformed("value offset is outside the value section"));
        }
        let bytes = self.bytes;
        let end = self.value_end;
        let tag = bytes[offset];
        let mut pos = offset + 1;
        match tag {
            TAG_NULL => Ok((Value::Null, pos)),
            TAG_FALSE => Ok((Value::Bool(false), pos)),
            TAG_TRUE => Ok((Value::Bool(true), pos)),
            TAG_INT => {
                let raw = read_varint(bytes, &mut pos, end)?;
                Ok((Value::Int(zigzag_decode(raw)), pos))
            }
            TAG_FLOAT => {
                need(bytes, pos, 8, end)?;
                let mut raw = [0u8; 8];
                raw.copy_from_slice(&bytes[pos..pos + 8]);
                pos += 8;
                let number = f64::from_bits(u64::from_le_bytes(raw));
                if number.is_nan() || number.is_infinite() {
                    return Err(malformed("NaN and infinity are not valid JDoc floats"));
                }
                if number == 0.0 && number.is_sign_negative() {
                    return Err(malformed("non-canonical negative zero float"));
                }
                Ok((Value::Float(number), pos))
            }
            TAG_DECIMAL => {
                need(bytes, pos, 2, end)?;
                let scale = bytes[pos];
                let sign = bytes[pos + 1];
                pos += 2;
                if sign > 1 {
                    return Err(malformed(format!("invalid decimal sign {sign}")));
                }
                let magnitude = read_uleb128_u128(bytes, &mut pos, end)?;
                let negative = sign == 1;
                let raw = Decimal {
                    scale,
                    negative,
                    magnitude,
                };
                let canonical = Decimal::canonical(scale, negative, magnitude);
                if canonical != raw {
                    return Err(malformed("non-canonical decimal"));
                }
                Ok((Value::Decimal(canonical), pos))
            }
            TAG_STRING => {
                let len = read_varint(bytes, &mut pos, end)?;
                if len > self.limits.inline_limit() as u64 {
                    return Err(limit(format!(
                        "inline string length {len} is over the {} byte limit",
                        self.limits.inline_limit()
                    )));
                }
                let len = len as usize;
                need(bytes, pos, len, end)?;
                let text = std::str::from_utf8(&bytes[pos..pos + len])
                    .map_err(|_| malformed("inline string is not valid UTF-8"))?;
                pos += len;
                Ok((Value::Text(text.to_string()), pos))
            }
            TAG_BYTES => {
                let len = read_varint(bytes, &mut pos, end)?;
                if len > self.limits.inline_limit() as u64 {
                    return Err(limit(format!(
                        "inline bytes length {len} is over the {} byte limit",
                        self.limits.inline_limit()
                    )));
                }
                let len = len as usize;
                need(bytes, pos, len, end)?;
                let data = bytes[pos..pos + len].to_vec();
                pos += len;
                Ok((Value::Bytes(data), pos))
            }
            TAG_UUID => {
                need(bytes, pos, 16, end)?;
                let mut uuid = [0u8; 16];
                uuid.copy_from_slice(&bytes[pos..pos + 16]);
                pos += 16;
                Ok((Value::Uuid(uuid), pos))
            }
            TAG_TIME => {
                let raw = read_varint(bytes, &mut pos, end)?;
                Ok((Value::Time(zigzag_decode(raw)), pos))
            }
            TAG_ARRAY => {
                let count = read_u32_at(bytes, pos, end)? as usize;
                let entries_offset = read_u32_at(bytes, pos + 4, end)?;
                pos += 8;
                if entries_offset != CONTAINER_HEADER_LEN as u32 {
                    return Err(malformed("array entries_offset is not 9"));
                }
                if count > self.limits.max_array_count {
                    return Err(limit(format!(
                        "array has {count} elements, over the {} limit",
                        self.limits.max_array_count
                    )));
                }
                self.count_entries(ctx, count)?;
                let table_bytes = count
                    .checked_mul(4)
                    .ok_or_else(|| malformed("array entry table length overflow"))?;
                need(bytes, pos, table_bytes, end)?;
                let table_start = pos;
                let first = offset
                    .checked_add(CONTAINER_HEADER_LEN + table_bytes)
                    .ok_or_else(|| malformed("array record length overflow"))?;
                let mut expected = first;
                let mut items = Vec::with_capacity(count.min(1024));
                for i in 0..count {
                    let rel = read_u32_at(bytes, table_start + i * 4, end)? as usize;
                    let child = offset
                        .checked_add(rel)
                        .ok_or_else(|| malformed("array entry offset overflow"))?;
                    if child != expected {
                        return Err(malformed(
                            "array entries are not contiguous in canonical order",
                        ));
                    }
                    let (item, child_end) = self.decode_value(child, depth + 1, ctx)?;
                    items.push(item);
                    expected = child_end;
                }
                if count == 0 {
                    expected = offset + CONTAINER_HEADER_LEN;
                }
                Ok((Value::Array(items), expected))
            }
            TAG_OBJECT => {
                let count = read_u32_at(bytes, pos, end)? as usize;
                let entries_offset = read_u32_at(bytes, pos + 4, end)?;
                pos += 8;
                if entries_offset != CONTAINER_HEADER_LEN as u32 {
                    return Err(malformed("object entries_offset is not 9"));
                }
                if count > self.limits.max_keys_per_object {
                    return Err(limit(format!(
                        "object has {count} keys, over the {} key limit",
                        self.limits.max_keys_per_object
                    )));
                }
                self.count_entries(ctx, count)?;
                let table_bytes = count
                    .checked_mul(8)
                    .ok_or_else(|| malformed("object entry table length overflow"))?;
                need(bytes, pos, table_bytes, end)?;
                let table_start = pos;
                let first = offset
                    .checked_add(CONTAINER_HEADER_LEN + table_bytes)
                    .ok_or_else(|| malformed("object record length overflow"))?;
                let mut expected = first;
                let mut previous_key: Option<usize> = None;
                let mut entries = Vec::with_capacity(count.min(1024));
                for i in 0..count {
                    let entry = table_start + i * 8;
                    let key_index = read_u32_at(bytes, entry, end)? as usize;
                    let Some(key) = self.keys.get(key_index) else {
                        return Err(malformed("object key index is out of range"));
                    };
                    if let Some(previous) = previous_key {
                        if key_index <= previous {
                            return Err(malformed(
                                "object keys are not strictly ascending in key-table order",
                            ));
                        }
                    }
                    previous_key = Some(key_index);
                    let rel = read_u32_at(bytes, entry + 4, end)? as usize;
                    let child = offset
                        .checked_add(rel)
                        .ok_or_else(|| malformed("object value offset overflow"))?;
                    if child != expected {
                        return Err(malformed(
                            "object values are not contiguous in canonical order",
                        ));
                    }
                    let (value, child_end) = self.decode_value(child, depth + 1, ctx)?;
                    entries.push((key.to_string(), value));
                    expected = child_end;
                }
                if count == 0 {
                    expected = offset + CONTAINER_HEADER_LEN;
                }
                Ok((Value::Object(entries), expected))
            }
            TAG_OFFPAGE_STRING | TAG_OFFPAGE_BYTES => {
                let index = read_u32_at(bytes, pos, end)? as usize;
                pos += 4;
                let Some(reference) = self.overflow.get(index) else {
                    return Err(malformed("overflow index is out of range"));
                };
                let reference = *reference;
                let resolver = ctx
                    .resolver
                    .ok_or_else(|| malformed("off-page value requires an overflow resolver"))?;
                let data = resolver.resolve(&reference)?;
                if data.len() != reference.original_len as usize {
                    return Err(malformed(format!(
                        "overflow value is {} bytes, expected original_len {}",
                        data.len(),
                        reference.original_len
                    )));
                }
                if tag == TAG_OFFPAGE_STRING {
                    let text = String::from_utf8(data)
                        .map_err(|_| malformed("off-page string is not valid UTF-8"))?;
                    Ok((Value::Text(text), pos))
                } else {
                    Ok((Value::Bytes(data), pos))
                }
            }
            other => Err(malformed(format!("unknown JDoc value tag 0x{other:02x}"))),
        }
    }

    fn count_entries(&self, ctx: &mut DecodeCtx<'_>, count: usize) -> Result<(), JdocError> {
        ctx.entries_used = ctx
            .entries_used
            .checked_add(count)
            .ok_or_else(|| limit("document entry count overflow"))?;
        if ctx.entries_used > self.limits.max_total_entries {
            return Err(limit(format!(
                "document has more than {} entries",
                self.limits.max_total_entries
            )));
        }
        Ok(())
    }
}

struct DecodeCtx<'r> {
    resolver: Option<&'r dyn OverflowResolver>,
    entries_used: usize,
}

fn parse_key_table<'a>(
    bytes: &'a [u8],
    start: usize,
    end: usize,
    key_count: u32,
) -> Result<Vec<&'a str>, JdocError> {
    let count = key_count as usize;
    let table_bytes = 4usize
        .checked_add(
            4usize
                .checked_mul(count)
                .ok_or_else(|| malformed("key table length overflow"))?,
        )
        .ok_or_else(|| malformed("key table length overflow"))?;
    let entries_base = start
        .checked_add(table_bytes)
        .ok_or_else(|| malformed("key table start overflow"))?;
    if entries_base > end {
        return Err(malformed("key table does not fit before the next section"));
    }
    let mut keys = Vec::with_capacity(count.min(1024));
    let mut previous_end = entries_base;
    let mut previous_bytes: Option<&[u8]> = None;
    for i in 0..count {
        let rel = read_u32_at(bytes, start + 4 + i * 4, end)? as usize;
        let entry = start
            .checked_add(rel)
            .ok_or_else(|| malformed("key entry offset overflow"))?;
        if i == 0 && rel != table_bytes {
            return Err(malformed(
                "first key entry does not follow the offset table",
            ));
        }
        if entry != previous_end {
            return Err(malformed("key entries are not contiguous"));
        }
        let key_len = read_u16_at(bytes, entry, end)? as usize;
        let key_start = entry + 2;
        need(bytes, key_start, key_len, end)?;
        let key_bytes = &bytes[key_start..key_start + key_len];
        if let Some(previous) = previous_bytes {
            if previous >= key_bytes {
                return Err(malformed("key table is not strictly ascending"));
            }
        }
        let key = std::str::from_utf8(key_bytes)
            .map_err(|_| malformed("key table entry is not valid UTF-8"))?;
        keys.push(key);
        previous_bytes = Some(key_bytes);
        previous_end = key_start + key_len;
    }
    if previous_end != end {
        return Err(malformed(format!(
            "key table ends at {previous_end}, expected {end}"
        )));
    }
    Ok(keys)
}

fn sha256(bytes: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

/// Canonical SHA-256 hash of a value's JDoc encoding.
pub fn canonical_hash(value: &Value) -> Result<[u8; 32], JdocError> {
    Ok(sha256(&encode_document(value)?))
}

/// Decode a document with the default limits (no off-page resolver).
pub fn decode_document(bytes: &[u8]) -> Result<Value, JdocError> {
    decode_document_with(bytes, &JdocLimits::default(), None)
}

/// Decode a document with explicit limits and an optional overflow resolver.
pub fn decode_document_with(
    bytes: &[u8],
    limits: &JdocLimits,
    resolver: Option<&dyn OverflowResolver>,
) -> Result<Value, JdocError> {
    let view = Jdoc::open(bytes, limits)?;
    view.to_value(resolver)
}

// ---------------------------------------------------------------------------
// Legacy JSON text edge
// ---------------------------------------------------------------------------

/// Serialize a value to JSON text for legacy callers (`doc->...` / JSON1
/// adapters read legacy JSON text; native documents return the same text on
/// demand). Decimals render as JSON numbers, UUIDs as dashed hex strings,
/// times as epoch-millisecond integers and bytes as lowercase hex strings.
/// Non-finite floats error because JSON has no spelling for them.
pub fn to_json_text(value: &Value) -> Result<String, JdocError> {
    let mut out = String::new();
    write_json(&mut out, value)?;
    Ok(out)
}

fn write_json(out: &mut String, value: &Value) -> Result<(), JdocError> {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(true) => out.push_str("true"),
        Value::Bool(false) => out.push_str("false"),
        Value::Int(number) => out.push_str(&number.to_string()),
        Value::Float(number) => {
            if number.is_nan() || number.is_infinite() {
                return Err(malformed("NaN and infinity are not valid JSON numbers"));
            }
            let normalized = if *number == 0.0 { 0.0f64 } else { *number };
            let text = format!("{normalized}");
            out.push_str(&text);
            if !text.contains('.') && !text.contains('e') && !text.contains('E') {
                out.push_str(".0");
            }
        }
        Value::Decimal(decimal) => {
            let canonical = Decimal::canonical(decimal.scale, decimal.negative, decimal.magnitude);
            out.push_str(&decimal_to_string(canonical));
        }
        Value::Text(text) => write_json_string(out, text),
        Value::Bytes(bytes) => {
            let mut hex = String::with_capacity(bytes.len() * 2);
            for byte in bytes {
                hex.push_str(&format!("{byte:02x}"));
            }
            write_json_string(out, &hex);
        }
        Value::Uuid(uuid) => write_json_string(out, &uuid_to_string(*uuid)),
        Value::Time(time) => out.push_str(&time.to_string()),
        Value::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json(out, item)?;
            }
            out.push(']');
        }
        Value::Object(entries) => {
            out.push('{');
            let mut first = true;
            for (key, child) in entries {
                if !first {
                    out.push(',');
                }
                first = false;
                write_json_string(out, key);
                out.push(':');
                write_json(out, child)?;
            }
            out.push('}');
        }
    }
    Ok(())
}

fn write_json_string(out: &mut String, text: &str) {
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{0008}' => out.push_str("\\b"),
            '\u{000C}' => out.push_str("\\f"),
            control if (control as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", control as u32));
            }
            other => out.push(other),
        }
    }
    out.push('"');
}

fn decimal_to_string(decimal: Decimal) -> String {
    let mut digits = decimal.magnitude.to_string();
    let scale = decimal.scale as usize;
    let mut out = String::new();
    if decimal.negative && decimal.magnitude != 0 {
        out.push('-');
    }
    if scale == 0 {
        out.push_str(&digits);
    } else {
        if digits.len() <= scale {
            let pad = scale - digits.len() + 1;
            let mut padded = String::with_capacity(digits.len() + pad);
            for _ in 0..pad {
                padded.push('0');
            }
            padded.push_str(&digits);
            digits = padded;
        }
        let split = digits.len() - scale;
        out.push_str(&digits[..split]);
        out.push('.');
        out.push_str(&digits[split..]);
    }
    out
}

fn uuid_to_string(uuid: [u8; 16]) -> String {
    let hex: String = uuid.iter().map(|b| format!("{b:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn hex(bytes: &[u8]) -> String {
        let mut out = String::with_capacity(bytes.len() * 2);
        for byte in bytes {
            out.push_str(&format!("{byte:02x}"));
        }
        out
    }

    fn object(entries: Vec<(&str, Value)>) -> Value {
        Value::object_from(
            entries
                .into_iter()
                .map(|(k, v)| (k.to_string(), v))
                .collect(),
        )
    }

    #[test]
    fn matches_the_documented_jdoc_v1_vectors() {
        let vectors: Vec<(Value, &str)> = vec![
            (
                Value::Null,
                "4a440101250000002400000000000000000000000000000000000000000000000000000000",
            ),
            (
                object(vec![("a", Value::Int(1))]),
                "4a44010142000000240000000100000037000000000000000000000000000000000000000b0100000009000000000000001100000003020100000008000000010061",
            ),
            (
                Value::Array(vec![Value::Int(1), Value::Bool(true), Value::from("x")]),
                "4a4401013f000000240000000000000000000000000000000000000000000000000000000a0300000009000000150000001700000018000000030202060178",
            ),
            (
                object(vec![
                    ("b", Value::Null),
                    ("a", Value::Array(vec![Value::Int(1), Value::Int(2)])),
                ]),
                "4a44010165000000240000000200000053000000000000000000000000000000000000000b02000000090000000000000019000000010000002e0000000a020000000900000011000000130000000302030400020000000c0000000f000000010061010062",
            ),
        ];
        for (value, expected) in vectors {
            let encoded = encode_document(&value).expect("encode vector");
            assert_eq!(hex(&encoded), expected, "canonical hex for {value:?}");
            assert_eq!(
                encoded.len(),
                u32::from_le_bytes([encoded[4], encoded[5], encoded[6], encoded[7]]) as usize
            );
            let view = Jdoc::open_default(&encoded).expect("open vector");
            assert!(view.header().is_canonical());
            assert!(!view.header().has_overflow());
            assert_eq!(view.header().key_dict_id, 0);
            let decoded = view.to_value(None).expect("decode vector");
            assert_eq!(decoded, value, "decoded vector {value:?}");
            // Re-encoding the decoded value reproduces the exact bytes.
            assert_eq!(encode_document(&decoded).unwrap(), encoded);
        }
    }

    #[test]
    fn roundtrips_every_value_tag() {
        let uuid = [
            0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x10, 0x32, 0x54, 0x76, 0x98, 0xba,
            0xdc, 0xfe,
        ];
        let doc = object(vec![
            ("null", Value::Null),
            ("false", Value::Bool(false)),
            ("true", Value::Bool(true)),
            ("int", Value::Int(-9_223_372_036_854_775_808)),
            ("max_int", Value::Int(i64::MAX)),
            ("float", Value::Float(-1.5)),
            ("neg_zero", Value::Float(-0.0)),
            ("zero", Value::Float(0.0)),
            ("decimal", Value::Decimal(Decimal::new(2, true, 1250))),
            ("string", Value::from("héllo \u{1F980} \u{0}")),
            ("empty_string", Value::from("")),
            ("bytes", Value::Bytes(vec![0, 1, 2, 255])),
            ("empty_bytes", Value::Bytes(Vec::new())),
            ("uuid", Value::Uuid(uuid)),
            ("time", Value::Time(-1_700_000_000_000)),
            ("empty_array", Value::Array(Vec::new())),
            ("empty_object", Value::Object(Vec::new())),
            (
                "nested",
                Value::Array(vec![
                    object(vec![("id", Value::Int(1)), ("tags", Value::from("a"))]),
                    object(vec![
                        ("id", Value::Int(2)),
                        ("items", Value::Array(vec![Value::Null, Value::Bool(true)])),
                    ]),
                ]),
            ),
        ]);
        let encoded = encode_document(&doc).expect("encode all tags");
        let view = Jdoc::open_default(&encoded).expect("open all tags");
        assert!(view.header().is_canonical());
        assert!(!view.header().has_overflow());
        assert_eq!(view.keys().len() as u32, view.header().key_count);
        assert!(view
            .keys()
            .windows(2)
            .all(|w| { w[0].as_bytes() < w[1].as_bytes() }));
        let decoded = view.to_value(None).expect("decode all tags");
        // -0.0 normalises to +0.0 on encode.
        assert!(matches!(
            decoded.get_key("neg_zero"),
            Some(Value::Float(f)) if *f == 0.0 && !f.is_sign_negative()
        ));
        assert_eq!(encode_document(&decoded).unwrap(), encoded);
        // Deterministic canonical hash.
        assert_eq!(view.canonical_hash(), canonical_hash(&decoded).unwrap());
        assert_eq!(view.canonical_hash().len(), 32);
    }

    #[test]
    fn object_keys_are_canonical_sorted_and_duplicates_rejected() {
        let sorted = object(vec![
            ("z", Value::Int(1)),
            ("a", Value::Int(2)),
            ("é", Value::Int(3)),
        ]);
        // Raw UTF-8 byte order: "a" (61) < "z" (7a) < "é" (c3 a9).
        assert_eq!(sorted.doc_keys().unwrap(), vec!["a", "z", "\u{e9}"]);
        // Direct Object construction in a different order encodes identically.
        let unsorted = Value::Object(vec![
            ("é".to_string(), Value::Int(3)),
            ("z".to_string(), Value::Int(1)),
            ("a".to_string(), Value::Int(2)),
        ]);
        assert_eq!(
            encode_document(&unsorted).unwrap(),
            encode_document(&sorted).unwrap()
        );
        // Duplicate keys are rejected at encode time.
        let duplicate = Value::Object(vec![
            ("a".to_string(), Value::Int(1)),
            ("a".to_string(), Value::Int(2)),
        ]);
        assert!(matches!(
            encode_document(&duplicate),
            Err(JdocError::Malformed(_))
        ));
        // The in-memory doc_get on a direct Object with unsorted keys still
        // matches through binary search only when sorted; canonical values are.
        assert_eq!(sorted.doc_get("é").and_then(|v| v.as_i64()), Some(3));
    }

    #[test]
    fn partial_path_reads_skip_unrelated_values() {
        let doc = object(vec![
            (
                "items",
                Value::Array(vec![
                    object(vec![("id", Value::Int(1)), ("name", Value::from("one"))]),
                    object(vec![("id", Value::Int(2))]),
                ]),
            ),
            ("large", Value::from("this string is placed off-page")),
            ("meta", object(vec![("dot.key", Value::from("dotted"))])),
        ]);
        let calls = Cell::new(0usize);
        let resolver = |reference: &OverflowRef| -> Result<Vec<u8>, JdocError> {
            calls.set(calls.get() + 1);
            assert_eq!(reference.page, 9);
            Ok(b"this string is placed off-page".to_vec())
        };
        let encoded = encode_document_with(&doc, &EncodeOptions::default(), |kind, data| {
            if data.len() <= 20 {
                return Ok(None);
            }
            assert_eq!(kind, OverflowKind::String);
            Ok(Some(OverflowRef {
                page: 9,
                offset: 40,
                stored_len: data.len() as u32,
                original_len: data.len() as u32,
                codec_id: 0,
            }))
        })
        .expect("encode with overflow");
        let view = Jdoc::open_default(&encoded).expect("open");
        assert!(view.header().has_overflow());
        assert_eq!(view.overflow().len(), 1);

        // Reading a path that does not cross the off-page value never calls
        // the resolver and never decodes the sibling string.
        let items = view
            .get_path("$.items[0].name", Some(&resolver))
            .unwrap()
            .expect("value");
        assert_eq!(items, Value::from("one"));
        assert_eq!(calls.get(), 0);
        let dotted = view
            .get_path("$[\"meta\"][\"dot.key\"]", Some(&resolver))
            .unwrap()
            .expect("dotted key");
        assert_eq!(dotted, Value::from("dotted"));
        assert_eq!(calls.get(), 0);
        // A missing path returns None; stepping through a scalar returns None.
        assert_eq!(view.get_path("$.missing", Some(&resolver)).unwrap(), None);
        assert_eq!(view.get_path("$.items[9]", Some(&resolver)).unwrap(), None);
        assert_eq!(
            view.get_path("$.items[0].name.x", Some(&resolver)).unwrap(),
            None
        );
        assert_eq!(view.get_path("$.items.x", Some(&resolver)).unwrap(), None);
        assert_eq!(view.get_path("$.items[2]", Some(&resolver)).unwrap(), None);
        // Reading the off-page path resolves exactly once.
        let large = view
            .get_path("$.large", Some(&resolver))
            .unwrap()
            .expect("large");
        assert_eq!(large, Value::from("this string is placed off-page"));
        assert_eq!(calls.get(), 1);
        // Whole-document decode resolves it once more and validates the layout.
        let decoded = view.to_value(Some(&resolver)).expect("full decode");
        assert_eq!(decoded, doc);
        assert_eq!(view.to_value(None).is_err(), true);
        // An invalid path string is a malformed error.
        assert!(matches!(
            view.get_path("$.items[", Some(&resolver)),
            Err(JdocError::Malformed(_))
        ));
    }

    #[test]
    fn off_page_bytes_roundtrip_and_header_fields() {
        let blob: Vec<u8> = (0..300u32).map(|i| (i * 7) as u8).collect();
        let doc = object(vec![("blob", Value::Bytes(blob.clone()))]);
        let options = EncodeOptions::new().with_key_dict_id(42);
        let encoded = encode_document_with(&doc, &options, |kind, data| {
            assert_eq!(kind, OverflowKind::Bytes);
            Ok(Some(OverflowRef {
                page: 1234,
                offset: 5678,
                stored_len: data.len() as u32,
                original_len: data.len() as u32,
                codec_id: 0,
            }))
        })
        .expect("encode bytes overflow");
        let view = Jdoc::open_default(&encoded).expect("open");
        assert_eq!(view.header().key_dict_id, 42);
        assert!(view.header().has_overflow());
        assert_eq!(view.overflow().len(), 1);
        assert_eq!(view.overflow()[0].page, 1234);
        assert_eq!(view.overflow()[0].offset, 5678);
        assert_eq!(view.overflow()[0].original_len, 300);
        let resolver = |reference: &OverflowRef| -> Result<Vec<u8>, JdocError> {
            assert_eq!(*reference, view.overflow()[0]);
            Ok(blob.clone())
        };
        let decoded = view.to_value(Some(&resolver)).expect("decode");
        assert_eq!(decoded, doc);
        // The documented tag for the off-page value is 0x87; the overflow
        // index sits right after the offset table.
        // Root object: tag 0x0B, count 1, offset table 8 bytes, then value.
        assert_eq!(encoded[HEADER_LEN + 9 + 8], TAG_OFFPAGE_BYTES);
    }

    #[test]
    fn overflow_reference_original_len_is_checked() {
        let doc = Value::from("abcdef");
        let result = encode_document_with(&doc, &EncodeOptions::default(), |_, _| {
            Ok(Some(OverflowRef {
                page: 1,
                offset: 0,
                stored_len: 3,
                original_len: 99,
                codec_id: 0,
            }))
        });
        assert!(matches!(result, Err(JdocError::Malformed(_))));
    }

    #[test]
    fn limits_are_enforced_on_encode() {
        // Depth limit.
        let mut nested = Value::Int(1);
        for _ in 0..5 {
            nested = Value::Array(vec![nested]);
        }
        let tight = JdocLimits {
            max_depth: 3,
            ..JdocLimits::default()
        };
        let result =
            encode_document_with(&nested, &EncodeOptions::new().with_limits(tight), |_, _| {
                Ok(None)
            });
        assert!(matches!(result, Err(JdocError::Limit(_))), "depth limit");
        // Inline string limit (format cap 65535 regardless of the configured
        // higher limit).
        let huge = "x".repeat(MAX_INLINE_LEN + 1);
        assert!(matches!(
            encode_document(&Value::from(huge)),
            Err(JdocError::Limit(_))
        ));
        // A lower configured inline limit applies too.
        let small = JdocLimits {
            max_inline_len: 4,
            ..JdocLimits::default()
        };
        assert!(matches!(
            encode_document_with(
                &Value::from("12345"),
                &EncodeOptions::new().with_limits(small),
                |_, _| { Ok(None) }
            ),
            Err(JdocError::Limit(_))
        ));
        // Keys longer than 65535 are refused.
        let long_key = "k".repeat(MAX_KEY_LEN + 1);
        assert!(matches!(
            encode_document(&object(vec![(long_key.as_str(), Value::Null)])),
            Err(JdocError::Limit(_))
        ));
        // Document byte limit.
        let tiny = JdocLimits {
            max_document_bytes: 10,
            ..JdocLimits::default()
        };
        assert!(matches!(
            encode_document_with(
                &Value::from("1234567890"),
                &EncodeOptions::new().with_limits(tiny),
                |_, _| { Ok(None) }
            ),
            Err(JdocError::Limit(_))
        ));
        // Array count and total entry limits.
        let five = Value::Array((0..5).map(Value::Int).collect());
        let few = JdocLimits {
            max_array_count: 4,
            ..JdocLimits::default()
        };
        assert!(matches!(
            encode_document_with(&five, &EncodeOptions::new().with_limits(few), |_, _| Ok(
                None
            )),
            Err(JdocError::Limit(_))
        ));
        let total = JdocLimits {
            max_total_entries: 4,
            ..JdocLimits::default()
        };
        assert!(matches!(
            encode_document_with(&five, &EncodeOptions::new().with_limits(total), |_, _| Ok(
                None
            )),
            Err(JdocError::Limit(_))
        ));
        // Per-object key limit.
        let many = object(vec![("a", Value::Int(1)), ("b", Value::Int(2))]);
        let one_key = JdocLimits {
            max_keys_per_object: 1,
            ..JdocLimits::default()
        };
        assert!(matches!(
            encode_document_with(
                &many,
                &EncodeOptions::new().with_limits(one_key),
                |_, _| Ok(None)
            ),
            Err(JdocError::Limit(_))
        ));
        // Non-finite floats are malformed, not limits.
        assert!(matches!(
            encode_document(&Value::Float(f64::NAN)),
            Err(JdocError::Malformed(_))
        ));
        assert!(matches!(
            encode_document(&Value::Float(f64::INFINITY)),
            Err(JdocError::Malformed(_))
        ));
    }

    #[test]
    fn malformed_documents_are_rejected_without_panicking() {
        let valid = encode_document(&object(vec![
            ("a", Value::Array(vec![Value::Int(1), Value::from("x")])),
            ("b", Value::Null),
        ]))
        .expect("valid document");
        // Every strict prefix is malformed (never a panic).
        for cut in 0..valid.len() {
            let result = decode_document(&valid[..cut]);
            assert!(result.is_err(), "prefix of {cut} bytes must be rejected");
        }
        // Trailing bytes make total_len disagree.
        let mut trailing = valid.clone();
        trailing.push(0);
        assert!(decode_document(&trailing).is_err());
        // Bad magic / version / flags / canonical bit.
        let mut bad = valid.clone();
        bad[0] = b'X';
        assert!(decode_document(&bad).is_err());
        let mut bad = valid.clone();
        bad[2] = 2;
        assert!(decode_document(&bad).is_err());
        let mut bad = valid.clone();
        bad[3] = 0x80;
        assert!(decode_document(&bad).is_err());
        let mut bad = valid.clone();
        bad[3] = 0x00;
        assert!(decode_document(&bad).is_err());
        // has_overflow flag without an overflow table.
        let mut bad = valid.clone();
        bad[3] = FLAG_CANONICAL | FLAG_HAS_OVERFLOW;
        assert!(decode_document(&bad).is_err());
        // total_len mismatch.
        let mut bad = valid.clone();
        bad[4] = bad[4].wrapping_add(1);
        assert!(decode_document(&bad).is_err());
        // root_offset not 36.
        let mut bad = valid.clone();
        bad[8] = 35;
        assert!(decode_document(&bad).is_err());
        // Every single-byte flip inside the value records either decodes to
        // something (rarely) or errors, and never panics.
        for index in HEADER_LEN..valid.len() {
            let mut mutated = valid.clone();
            mutated[index] ^= 0xff;
            let _ = decode_document(&mutated);
        }
        // Unknown tag.
        let scalar_root = encode_document(&Value::Null).unwrap();
        let mut bad = scalar_root.clone();
        bad[HEADER_LEN] = 0x7f;
        assert!(matches!(
            decode_document(&bad),
            Err(JdocError::Malformed(_))
        ));
        // Non-canonical varint (int 1 as 0x82 0x00) and unknown root tag.
        let mut bad = vec![0u8; HEADER_LEN + 3];
        bad[0..2].copy_from_slice(&MAGIC);
        bad[2] = VERSION;
        bad[3] = FLAG_CANONICAL;
        bad[8..12].copy_from_slice(&ROOT_OFFSET.to_le_bytes());
        bad[HEADER_LEN] = TAG_INT;
        bad[HEADER_LEN + 1] = 0x82;
        bad[HEADER_LEN + 2] = 0x00;
        let len = (HEADER_LEN + 3) as u32;
        bad[4..8].copy_from_slice(&len.to_le_bytes());
        assert!(matches!(
            decode_document(&bad),
            Err(JdocError::Malformed(_))
        ));
        // Negative zero float and NaN float roots.
        for bits in [(-0.0f64).to_bits(), f64::NAN.to_bits()] {
            let mut bad = vec![0u8; HEADER_LEN + 9];
            bad[0..2].copy_from_slice(&MAGIC);
            bad[2] = VERSION;
            bad[3] = FLAG_CANONICAL;
            bad[8..12].copy_from_slice(&ROOT_OFFSET.to_le_bytes());
            bad[HEADER_LEN] = TAG_FLOAT;
            bad[HEADER_LEN + 1..HEADER_LEN + 9].copy_from_slice(&bits.to_le_bytes());
            let len = bad.len() as u32;
            bad[4..8].copy_from_slice(&len.to_le_bytes());
            assert!(matches!(
                decode_document(&bad),
                Err(JdocError::Malformed(_))
            ));
        }
        // Non-canonical decimal: scale 2 magnitude 120 (trailing zero).
        let mut bad = vec![0u8; HEADER_LEN + 4];
        bad[0..2].copy_from_slice(&MAGIC);
        bad[2] = VERSION;
        bad[3] = FLAG_CANONICAL;
        bad[8..12].copy_from_slice(&ROOT_OFFSET.to_le_bytes());
        bad[HEADER_LEN] = TAG_DECIMAL;
        bad[HEADER_LEN + 1] = 2;
        bad[HEADER_LEN + 2] = 0;
        bad[HEADER_LEN + 3] = 120; // one-byte ULEB128 120
        let len = bad.len() as u32;
        bad[4..8].copy_from_slice(&len.to_le_bytes());
        assert!(matches!(
            decode_document(&bad),
            Err(JdocError::Malformed(_))
        ));
        // Invalid UTF-8 inline string.
        let mut bad = vec![0u8; HEADER_LEN + 3];
        bad[0..2].copy_from_slice(&MAGIC);
        bad[2] = VERSION;
        bad[3] = FLAG_CANONICAL;
        let len = bad.len() as u32;
        bad[4..8].copy_from_slice(&len.to_le_bytes());
        bad[8..12].copy_from_slice(&ROOT_OFFSET.to_le_bytes());
        bad[HEADER_LEN] = TAG_STRING;
        bad[HEADER_LEN + 1] = 1;
        bad[HEADER_LEN + 2] = 0xff;
        assert!(matches!(
            decode_document(&bad),
            Err(JdocError::Malformed(_))
        ));
    }

    #[test]
    fn decode_limits_are_enforced() {
        let doc = object(vec![
            ("a", Value::Array(vec![Value::Int(1), Value::Int(2)])),
            ("b", Value::from("hello")),
        ]);
        let encoded = encode_document(&doc).unwrap();
        // Document byte limit (decoder).
        let tiny = JdocLimits {
            max_document_bytes: encoded.len() - 1,
            ..JdocLimits::default()
        };
        assert!(matches!(
            decode_document_with(&encoded, &tiny, None),
            Err(JdocError::Limit(_))
        ));
        // Key table limit.
        let keys = JdocLimits {
            max_key_table: 1,
            ..JdocLimits::default()
        };
        assert!(matches!(
            Jdoc::open(&encoded, &keys),
            Err(JdocError::Limit(_))
        ));
        // Inline length limit (lower than the encoded string).
        let inline = JdocLimits {
            max_inline_len: 2,
            ..JdocLimits::default()
        };
        assert!(matches!(
            decode_document_with(&encoded, &inline, None),
            Err(JdocError::Limit(_))
        ));
        // Array count limit.
        let array = JdocLimits {
            max_array_count: 1,
            ..JdocLimits::default()
        };
        assert!(matches!(
            decode_document_with(&encoded, &array, None),
            Err(JdocError::Limit(_))
        ));
        // Total entries limit.
        let entries = JdocLimits {
            max_total_entries: 2,
            ..JdocLimits::default()
        };
        assert!(matches!(
            decode_document_with(&encoded, &entries, None),
            Err(JdocError::Limit(_))
        ));
        // Per-object key limit.
        let object_keys = JdocLimits {
            max_keys_per_object: 1,
            ..JdocLimits::default()
        };
        assert!(matches!(
            decode_document_with(&encoded, &object_keys, None),
            Err(JdocError::Limit(_))
        ));
        // The defaults accept the document.
        assert_eq!(decode_document(&encoded).unwrap(), doc);
    }

    #[test]
    fn json_text_edge_renderings() {
        assert_eq!(to_json_text(&Value::Null).unwrap(), "null");
        assert_eq!(to_json_text(&Value::Bool(true)).unwrap(), "true");
        assert_eq!(to_json_text(&Value::Int(-3)).unwrap(), "-3");
        assert_eq!(to_json_text(&Value::Float(1.5)).unwrap(), "1.5");
        assert_eq!(to_json_text(&Value::Float(2.0)).unwrap(), "2.0");
        assert_eq!(
            to_json_text(&Value::Decimal(Decimal::new(2, true, 150))).unwrap(),
            "-1.5"
        );
        assert_eq!(
            to_json_text(&Value::Decimal(Decimal::new(3, false, 5))).unwrap(),
            "0.005"
        );
        assert_eq!(
            to_json_text(&Value::Time(1_700_000_000_000)).unwrap(),
            "1700000000000"
        );
        assert_eq!(
            to_json_text(&Value::Uuid([
                0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x10, 0x32, 0x54, 0x76, 0x98, 0xba,
                0xdc, 0xfe
            ]))
            .unwrap(),
            "\"01234567-89ab-cdef-1032-547698badcfe\""
        );
        assert_eq!(
            to_json_text(&Value::Bytes(vec![0x0a, 0xff])).unwrap(),
            "\"0aff\""
        );
        assert_eq!(
            to_json_text(&object(vec![
                ("text", Value::from("a\"b\n\u{0001}")),
                ("items", Value::Array(vec![Value::Int(1), Value::Null])),
            ]))
            .unwrap(),
            "{\"items\":[1,null],\"text\":\"a\\\"b\\n\\u0001\"}"
        );
        assert!(to_json_text(&Value::Float(f64::NAN)).is_err());
    }

    #[test]
    fn canonical_hash_matches_encoded_bytes() {
        let value = object(vec![("x", Value::Int(7))]);
        let encoded = encode_document(&value).unwrap();
        let view = Jdoc::open_default(&encoded).unwrap();
        assert_eq!(view.canonical_hash(), sha256(&encoded));
        assert_eq!(canonical_hash(&value).unwrap(), sha256(&encoded));
        // Different key order encodes to the same canonical hash.
        let reordered = Value::Object(vec![
            ("b".to_string(), Value::Int(2)),
            ("a".to_string(), Value::Int(1)),
        ]);
        let reordered_sorted = Value::object_from(vec![
            ("b".to_string(), Value::Int(2)),
            ("a".to_string(), Value::Int(1)),
        ]);
        assert_eq!(
            canonical_hash(&reordered).unwrap(),
            canonical_hash(&reordered_sorted).unwrap()
        );
    }
}
