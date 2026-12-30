//! Compact typed/dynamic row and value codec (query core, slice 3 / job 00000703).
//!
//! Decision 15 (`docs/jawnql.md`): table rows and index keys use a compact
//! on-disk representation with a NULL bitmap, per-value type tags and
//! variable-length integers; large values stay off-page via the page overflow
//! pointers but still flow through this same value vocabulary. This module is
//! the logical row -> bytes layer above the encrypted page/WAL store: it knows
//! nothing about pages, compression or AEAD, only the canonical
//! [`jawnql_types::Value`] / [`jawnql_types::Row`] model.
//!
//! Encoded row layout:
//! ```text
//! varint column_count
//! ceil(column_count / 8) bytes NULL bitmap (bit i set => column i is SQL NULL)
//! for each non-NULL column i: an encoded Value (tag byte + payload)
//! ```
//! A SQL NULL (`None`) writes only its bitmap bit; an explicit
//! `Some(Value::Null)` is encoded as tag 0. Values are self-delimiting so a row
//! can be embedded as one page cell or an index-key payload. Tags 0..=10 match
//! [`jawnql_types::Value::tag`].

use jawnql_types::{Decimal, Row, Value};

use crate::StorageError;

/// Encode a row to its compact byte representation.
pub fn encode_row(row: &Row) -> Vec<u8> {
    let n = row.len();
    let mut out = Vec::new();
    put_uvarint(&mut out, n as u64);

    let bitmap_len = (n + 7) / 8;
    let mut bitmap = vec![0u8; bitmap_len];
    for (i, col) in row.iter().enumerate() {
        if col.is_none() {
            bitmap[i / 8] |= 1 << (i % 8);
        }
    }
    out.extend_from_slice(&bitmap);

    for col in row {
        if let Some(value) = col {
            encode_value(&mut out, value);
        }
    }
    out
}

/// Encode a composite index key whose **byte order is value order** for the
/// scalar types (decision 15): B-tree pages can compare keys with a plain
/// memcmp. Type-tag order is Null/`None` < Bool < Int < Float < Time < Text
/// < Bytes < Uuid; within a type the payload is order-preserving (ints/times
/// as sign-flipped big-endian, floats via the total-order bit transform,
/// text/bytes with `0x00` escaped as `0x00 0xFF`
/// and terminated by `0x00 0x00`).
///
/// Decimal, Array and Object have no cheap total order here, so they fall
/// back to the tagged [`encode_value`] bytes after tag `0x80`: deterministic
/// and equality-preserving (equal values encode equally, distinct tags keep
/// cross-type keys unequal), but their relative order is encoding order,
/// not numeric order. Keys are encode-only: they exist for comparison, not
/// decoding; a shorter composite key that is a prefix of a longer one sorts
/// first.
pub fn encode_index_key(values: &[Option<Value>]) -> Vec<u8> {
    let mut out = Vec::new();
    for value in values {
        match value {
            None => out.push(0x00),
            Some(Value::Null) => out.push(0x00),
            Some(Value::Bool(b)) => {
                out.push(0x10);
                out.push(*b as u8);
            }
            Some(Value::Int(i)) => {
                out.push(0x20);
                out.extend_from_slice(&((*i as u64) ^ 0x8000_0000_0000_0000).to_be_bytes());
            }
            Some(Value::Float(f)) => {
                out.push(0x30);
                let bits = f.to_bits();
                let ordered = if bits & (1u64 << 63) != 0 { !bits } else { bits | (1u64 << 63) };
                out.extend_from_slice(&ordered.to_be_bytes());
            }
            Some(Value::Time(ms)) => {
                out.push(0x40);
                out.extend_from_slice(&((*ms as u64) ^ 0x8000_0000_0000_0000).to_be_bytes());
            }
            Some(Value::Text(s)) => {
                out.push(0x50);
                encode_index_bytes(&mut out, s.as_bytes());
            }
            Some(Value::Bytes(b)) => {
                out.push(0x60);
                encode_index_bytes(&mut out, b);
            }
            Some(Value::Uuid(bytes)) => {
                out.push(0x70);
                out.extend_from_slice(bytes);
            }
            Some(other @ (Value::Decimal(_) | Value::Array(_) | Value::Object(_))) => {
                out.push(0x80);
                encode_value(&mut out, other);
            }
        }
    }
    out
}

fn encode_index_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    for &b in bytes {
        if b == 0 {
            out.extend_from_slice(&[0x00, 0xff]);
        } else {
            out.push(b);
        }
    }
    out.extend_from_slice(&[0x00, 0x00]);
}

/// Decode a row produced by [`encode_row`]. Corrupt or truncated input returns
/// a stable `ROW_CORRUPT` error rather than panicking.
pub fn decode_row(buf: &[u8]) -> Result<Row, StorageError> {
    let at = &mut 0usize;
    let n = get_uvarint(buf, at)? as usize;

    let bitmap_len = (n + 7) / 8;
    let bitmap = take(buf, at, bitmap_len)?.to_vec();

    let mut row: Row = Vec::with_capacity(n);
    for i in 0..n {
        let is_null = ((bitmap[i / 8] >> (i % 8)) & 1) == 1;
        if is_null {
            row.push(None);
        } else {
            row.push(Some(decode_value(buf, at)?));
        }
    }
    Ok(row)
}

fn encode_value(out: &mut Vec<u8>, v: &Value) {
    match v {
        Value::Null => out.push(0),
        Value::Bool(b) => {
            out.push(1);
            out.push(*b as u8);
        }
        Value::Int(i) => {
            out.push(2);
            put_uvarint(out, zigzag(*i));
        }
        Value::Float(f) => {
            out.push(3);
            out.extend_from_slice(&(*f).to_le_bytes());
        }
        Value::Text(s) => {
            out.push(4);
            put_uvarint(out, s.len() as u64);
            out.extend_from_slice(s.as_bytes());
        }
        Value::Bytes(b) => {
            out.push(5);
            put_uvarint(out, b.len() as u64);
            out.extend_from_slice(b);
        }
        Value::Array(items) => {
            out.push(6);
            put_uvarint(out, items.len() as u64);
            for item in items {
                encode_value(out, item);
            }
        }
        Value::Object(entries) => {
            out.push(7);
            put_uvarint(out, entries.len() as u64);
            for (key, value) in entries {
                // Object keys are always strings; length-prefixed UTF-8 with no
                // second value tag.
                put_uvarint(out, key.len() as u64);
                out.extend_from_slice(key.as_bytes());
                encode_value(out, value);
            }
        }
        Value::Decimal(d) => {
            out.push(8);
            out.push(d.scale);
            out.push(if d.negative { 1 } else { 0 });
            // u128 magnitude as minimal big-endian bytes, length-prefixed.
            let be = d.magnitude.to_be_bytes();
            let first = be.iter().position(|&b| b != 0).unwrap_or(be.len());
            let sig = &be[first..];
            put_uvarint(out, sig.len() as u64);
            out.extend_from_slice(sig);
        }
        Value::Uuid(bytes) => {
            out.push(9);
            out.extend_from_slice(bytes); // fixed 16 bytes
        }
        Value::Time(ms) => {
            out.push(10);
            put_uvarint(out, zigzag(*ms));
        }
    }
}

fn decode_value(buf: &[u8], at: &mut usize) -> Result<Value, StorageError> {
    let tag = take(buf, at, 1)?[0];
    match tag {
        0 => Ok(Value::Null),
        1 => {
            let b = take(buf, at, 1)?[0];
            Ok(Value::Bool(b != 0))
        }
        2 => {
            let zz = get_uvarint(buf, at)?;
            Ok(Value::Int(unzigzag(zz)))
        }
        3 => {
            let raw = take(buf, at, 8)?;
            let arr: [u8; 8] = raw
                .try_into()
                .map_err(|_| StorageError::new("ROW_CORRUPT", "float value needs 8 bytes"))?;
            Ok(Value::Float(f64::from_le_bytes(arr)))
        }
        4 => {
            let len = get_uvarint(buf, at)? as usize;
            let raw = take(buf, at, len)?;
            let s = std::str::from_utf8(raw).map_err(|e| {
                StorageError::new("ROW_CORRUPT", format!("text value is not UTF-8: {e}"))
            })?;
            Ok(Value::Text(s.to_string()))
        }
        5 => {
            let len = get_uvarint(buf, at)? as usize;
            let raw = take(buf, at, len)?;
            Ok(Value::Bytes(raw.to_vec()))
        }
        6 => {
            let count = get_uvarint(buf, at)? as usize;
            let mut items = Vec::with_capacity(count.min(1024));
            for _ in 0..count {
                items.push(decode_value(buf, at)?);
            }
            Ok(Value::Array(items))
        }
        7 => {
            let count = get_uvarint(buf, at)? as usize;
            let mut entries = Vec::with_capacity(count.min(1024));
            for _ in 0..count {
                let klen = get_uvarint(buf, at)? as usize;
                let key_raw = take(buf, at, klen)?;
                let key = std::str::from_utf8(key_raw)
                    .map_err(|e| {
                        StorageError::new("ROW_CORRUPT", format!("object key is not UTF-8: {e}"))
                    })?
                    .to_string();
                let value = decode_value(buf, at)?;
                entries.push((key, value));
            }
            Ok(Value::Object(entries))
        }
        8 => {
            let scale = take(buf, at, 1)?[0];
            let negative = take(buf, at, 1)?[0] != 0;
            let len = get_uvarint(buf, at)? as usize;
            let raw = take(buf, at, len)?;
            if raw.len() > 16 {
                return Err(StorageError::new(
                    "ROW_CORRUPT",
                    "decimal magnitude longer than 16 bytes",
                ));
            }
            let mut be = [0u8; 16];
            be[16 - raw.len()..].copy_from_slice(raw);
            let magnitude = u128::from_be_bytes(be);
            // Canonicalize through the constructor so a corrupt/non-canonical
            // encoding still yields a valid Decimal (and zero is never negative).
            Ok(Value::Decimal(Decimal::new(scale, negative, magnitude)))
        }
        9 => {
            let raw = take(buf, at, 16)?;
            let arr: [u8; 16] = raw.try_into().map_err(|_| {
                StorageError::new("ROW_CORRUPT", "uuid value needs 16 bytes")
            })?;
            Ok(Value::Uuid(arr))
        }
        10 => {
            let zz = get_uvarint(buf, at)?;
            Ok(Value::Time(unzigzag(zz)))
        }
        other => Err(StorageError::new(
            "ROW_CORRUPT",
            format!("unknown value tag {other}"),
        )),
    }
}

/// Bounds-checked read of `n` bytes at `*at`, advancing `*at`. Never panics on
/// truncated or overflowing lengths: corrupt/tampered pages are an expected
/// input and must surface as a stable error.
fn take<'a>(buf: &'a [u8], at: &mut usize, n: usize) -> Result<&'a [u8], StorageError> {
    let end = at
        .checked_add(n)
        .ok_or_else(|| StorageError::new("ROW_CORRUPT", "length overflow in row"))?;
    if end > buf.len() {
        return Err(StorageError::new(
            "ROW_CORRUPT",
            format!("truncated row: need {n} bytes at offset {at}, have {}", buf.len()),
        ));
    }
    let slice = &buf[*at..end];
    *at = end;
    Ok(slice)
}

fn put_uvarint(out: &mut Vec<u8>, mut value: u64) {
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

fn get_uvarint(buf: &[u8], at: &mut usize) -> Result<u64, StorageError> {
    let mut value = 0u64;
    let mut shift = 0u32;
    loop {
        if *at >= buf.len() {
            return Err(StorageError::new("ROW_CORRUPT", "truncated varint in row"));
        }
        let byte = buf[*at];
        *at += 1;
        value |= ((byte & 0x7f) as u64) << shift;
        if byte & 0x80 == 0 {
            break;
        }
        shift += 7;
        if shift > 63 {
            return Err(StorageError::new("ROW_CORRUPT", "varint overflow in row"));
        }
    }
    Ok(value)
}

/// Zigzag maps signed integers to unsigned so small magnitudes, including
/// negatives, use few varint bytes.
fn zigzag(v: i64) -> u64 {
    (v.wrapping_shl(1) ^ v.wrapping_shr(63)) as u64
}

fn unzigzag(z: u64) -> i64 {
    // Logical (unsigned) shift before reinterpreting as signed: shifting the
    // signed value arithmetic/sign-extends and corrupts values whose zigzag has
    // the high bit set (i64::MAX/MIN map to large unsigned z).
    let half = (z >> 1) as i64;
    let sign_mask = -((z & 1) as i64); // even z -> 0, odd z -> -1
    half ^ sign_mask
}

#[cfg(test)]
mod tests {
    use super::{decode_row, encode_index_key, encode_row, get_uvarint, put_uvarint, unzigzag, zigzag};
    use jawnql_types::{Decimal, Row, Value};

    fn rt(row: Row) -> Row {
        let bytes = encode_row(&row);
        decode_row(&bytes).expect("row round-trip decode")
    }

    #[test]
    fn scalar_types_and_null_bitmap_round_trip() {
        let row: Row = vec![
            None,
            Some(Value::Bool(true)),
            Some(Value::Bool(false)),
            Some(Value::Int(-7)),
            Some(Value::Int(0)),
            Some(Value::Float(1.5)),
            Some(Value::Text("héllo".to_string())),
            Some(Value::Bytes(vec![1, 2, 3])),
            Some(Value::Text(String::new())),
        ];
        let back = rt(row.clone());
        assert_eq!(back, row);
        assert!(back[0].is_none());
        assert_eq!(back[1], Some(Value::Bool(true)));
        assert_eq!(back[3], Some(Value::Int(-7)));
        assert_eq!(back[5], Some(Value::Float(1.5)));
    }

    #[test]
    fn nested_array_and_object_round_trip() {
        let obj = Value::object_from(vec![
            ("b".to_string(), Value::Int(2)),
            ("a".to_string(), Value::Text("x".to_string())),
            (
                "nested".to_string(),
                Value::Array(vec![Value::Int(1), Value::Int(2)]),
            ),
        ]);
        let row: Row = vec![
            Some(Value::Array(vec![
                Value::Int(1),
                Value::Text("two".to_string()),
                obj.clone(),
            ])),
            Some(obj),
        ];
        let back = rt(row.clone());
        assert_eq!(back, row);
    }

    #[test]
    fn varint_zigzag_boundaries() {
        for v in [0i64, 1, -1, 127, 128, -128, 255, -256, i64::MAX, i64::MIN] {
            let z = zigzag(v);
            assert_eq!(unzigzag(z), v, "zigzag round trip for {v}");
            let mut buf = Vec::new();
            put_uvarint(&mut buf, z);
            let at = &mut 0;
            let got = get_uvarint(&buf, at).expect("varint decode");
            assert_eq!(got, z);
            assert_eq!(*at, buf.len());
        }
        let row: Row = vec![Some(Value::Int(i64::MIN)), Some(Value::Int(i64::MAX))];
        assert_eq!(rt(row.clone()), row);
    }

    #[test]
    fn null_bitmap_aligns_many_columns() {
        let mut row: Row = Vec::new();
        for i in 0..200 {
            if i % 3 == 0 {
                row.push(None);
            } else {
                row.push(Some(Value::Int(i as i64)));
            }
        }
        let back = rt(row.clone());
        assert_eq!(back.len(), 200);
        assert_eq!(back, row);
    }

    #[test]
    fn truncated_and_garbage_inputs_error_without_panic() {
        assert!(decode_row(&[]).is_err());
        // n=1, one bitmap byte saying "not null", but no value bytes follow.
        assert!(decode_row(&[1, 0]).is_err());
        // A Text value (tag 4) claiming a huge length in a short buffer.
        let mut buf = vec![1u8, 0, 4];
        put_uvarint(&mut buf, 10_000);
        buf.extend_from_slice(b"abc");
        assert!(decode_row(&buf).is_err());
        // Unknown value tag.
        assert!(decode_row(&[1, 0, 99]).is_err());
    }

    #[test]
    fn compact_prefix_format_is_locked() {
        // Two non-null integers: count=2, bitmap=0x00, then tag + zigzag varint.
        let row: Row = vec![Some(Value::Int(1)), Some(Value::Int(2))];
        let bytes = encode_row(&row);
        assert_eq!(bytes, vec![0x02, 0x00, 0x02, 0x02, 0x02, 0x04]);
        let back = decode_row(&bytes).expect("decode");
        assert_eq!(back, row);
    }

    #[test]
    fn index_key_byte_order_matches_scalar_value_order() {
        // Each chain must encode in strictly increasing byte (memcmp) order.
        let chains: Vec<Vec<Option<Value>>> = vec![
            vec![None, Some(Value::Bool(false)), Some(Value::Bool(true))],
            vec![
                Some(Value::Int(i64::MIN)),
                Some(Value::Int(-1)),
                Some(Value::Int(0)),
                Some(Value::Int(42)),
                Some(Value::Int(i64::MAX)),
            ],
            vec![
                Some(Value::Float(f64::NEG_INFINITY)),
                Some(Value::Float(-2.5)),
                Some(Value::Float(0.0)),
                Some(Value::Float(1.5)),
                Some(Value::Float(f64::INFINITY)),
            ],
            vec![
                Some(Value::Text(String::new())),
                Some(Value::Text("a".to_string())),
                Some(Value::Text("a\u{0}b".to_string())),
                Some(Value::Text("aa".to_string())),
                Some(Value::Text("b".to_string())),
            ],
            vec![
                Some(Value::Bytes(vec![])),
                Some(Value::Bytes(vec![0])),
                Some(Value::Bytes(vec![0, 0])),
                Some(Value::Bytes(vec![1])),
            ],
            vec![Some(Value::Time(-5)), Some(Value::Time(0)), Some(Value::Time(5))],
        ];
        for chain in &chains {
            let keys: Vec<Vec<u8>> = chain.iter().map(|v| encode_index_key(std::slice::from_ref(v))).collect();
            for pair in keys.windows(2) {
                assert!(pair[0] < pair[1], "keys out of order: {:?} !< {:?}", pair[0], pair[1]);
            }
        }
        // Cross-type tag order: Null < Bool < Int < Float.
        let ordered = [
            encode_index_key(&[None]),
            encode_index_key(&[Some(Value::Bool(true))]),
            encode_index_key(&[Some(Value::Int(i64::MIN))]),
            encode_index_key(&[Some(Value::Float(f64::NEG_INFINITY))]),
        ];
        for pair in ordered.windows(2) {
            assert!(pair[0] < pair[1]);
        }
    }

    #[test]
    fn index_key_composite_prefix_and_equality() {
        let a = vec![Some(Value::Int(1)), Some(Value::Text("x".to_string()))];
        let b = vec![Some(Value::Int(1)), Some(Value::Text("y".to_string()))];
        let prefix = vec![Some(Value::Int(1))];
        assert_eq!(encode_index_key(&a), encode_index_key(&a), "equal keys encode equally");
        assert!(encode_index_key(&a) < encode_index_key(&b));
        assert!(encode_index_key(&prefix) < encode_index_key(&a), "a strict prefix sorts first");
        // None and Some(Null) are the same key byte.
        assert_eq!(encode_index_key(&[None]), encode_index_key(&[Some(Value::Null)]));
        // Fallback types are deterministic even though not order-meaningful.
        let d = vec![Some(Value::Decimal(Decimal::new(2, true, 12345)))];
        assert_eq!(encode_index_key(&d), encode_index_key(&d));
    }

    #[test]
    fn new_scalar_variants_decimal_uuid_time_round_trip() {
        let d = Decimal::new(2, true, 12345); // -123.45
        let d_zero = Decimal::new(0, true, 0); // zero is never negative
        let uuid = [0xabu8; 16];
        let row: Row = vec![
            Some(Value::Decimal(d)),
            Some(Value::Decimal(d_zero)),
            Some(Value::Uuid(uuid)),
            Some(Value::Time(1_700_000_000_000)),
            Some(Value::Time(-1)),
            None,
        ];
        let back = rt(row.clone());
        assert_eq!(back, row);
    }
}
