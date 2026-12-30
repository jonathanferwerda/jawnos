//! JDoc-side helpers for the upper layers (docs/jawnql-format.md 12.7,
//! docs/jawnql.md decisions 22/23):
//!
//! * **JSON text edge** — [`from_json_text`] parses legacy JSON text into the
//!   canonical [`Value`] model so a JSON text inserted into a `DOCUMENT` column
//!   canonicalizes to JDoc on write (§12: JSON is the text edge format).
//! * **Path-index key extraction** — [`encode_index_key`] writes one or more
//!   values as canonical typed index-key bytes using the row/index value tags
//!   of docs/jawnql-format.md §4.1 (0x00..0x0A); [`compare_values`] and
//!   [`compare_index_keys`] give canonical key ordering and equality. The key
//!   *values* come from `jawnql_types::Value::doc_index_entries` (single,
//!   compound, array multi-key; unique/partial are index metadata over those
//!   entries).
//! * **JSON1 over documents** — [`json_extract`], [`json_extract_many`],
//!   [`json_type`], [`json_array_length`], [`json_each`], [`json_object`],
//!   [`json_array`] and [`json_valid_text`] reproduce SQLite JSON1 value
//!   semantics over a native [`Value`] (and legacy JSON text via
//!   [`from_json_text`]). `t/fixtures/jawnql-jdoc-json1.json` holds the
//!   SQLite-verified expectations asserted by the tests below.
//!
//! The functions are pure and dependency-free beyond `jawnql-types` and
//! `crate::jdoc`; storage/planner/functions own the SQL integration.

use std::cmp::Ordering;

use jawnql_types::{parse_path, Decimal, PathSegment, Value};

use crate::jdoc::{encode_document, to_json_text, JdocError, JdocLimits};

fn malformed(msg: impl Into<String>) -> JdocError {
    JdocError::Malformed(msg.into())
}

fn limit(msg: impl Into<String>) -> JdocError {
    JdocError::Limit(msg.into())
}

fn zigzag_encode(number: i64) -> u64 {
    ((number << 1) ^ (number >> 63)) as u64
}

// ---------------------------------------------------------------------------
// JSON text edge: from_json_text
// ---------------------------------------------------------------------------

/// Parse legacy JSON text into the canonical [`Value`] model with the default
/// JDoc limits. Integers that fit `i64` stay integers; numbers with a fraction
/// or exponent (or an integer beyond `i64`) become floats; object keys are
/// canonicalized (sorted UTF-8 bytes, duplicate keys last-wins); NaN/Infinity
/// literals and trailing data are rejected as `JDOC_MALFORMED`.
pub fn from_json_text(text: &str) -> Result<Value, JdocError> {
    from_json_text_with(text, &JdocLimits::default())
}

/// Parse legacy JSON text with explicit limits (depth, array count, object
/// keys, total entries — same `JDOC_LIMIT` rules as the JDoc decode).
pub fn from_json_text_with(text: &str, limits: &JdocLimits) -> Result<Value, JdocError> {
    let mut parser = JsonParser {
        text,
        bytes: text.as_bytes(),
        pos: 0,
        limits: *limits,
        entries_used: 0,
    };
    parser.skip_ws();
    let value = parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err(malformed("trailing characters after the JSON value"));
    }
    Ok(value)
}

struct JsonParser<'a> {
    text: &'a str,
    bytes: &'a [u8],
    pos: usize,
    limits: JdocLimits,
    entries_used: usize,
}

impl<'a> JsonParser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len()
            && matches!(self.bytes[self.pos], b' ' | b'\t' | b'\n' | b'\r')
        {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn bump(&mut self) -> Option<u8> {
        let byte = self.peek()?;
        self.pos += 1;
        Some(byte)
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

    fn parse_value(&mut self, depth: usize) -> Result<Value, JdocError> {
        if depth > self.limits.max_depth {
            return Err(limit(format!(
                "nesting depth exceeds the {} level limit",
                self.limits.max_depth
            )));
        }
        self.skip_ws();
        let byte = self
            .peek()
            .ok_or_else(|| malformed("unexpected end of JSON input"))?;
        match byte {
            b'n' => {
                self.literal("null")?;
                Ok(Value::Null)
            }
            b't' => {
                self.literal("true")?;
                Ok(Value::Bool(true))
            }
            b'f' => {
                self.literal("false")?;
                Ok(Value::Bool(false))
            }
            b'"' => Ok(Value::Text(self.parse_string()?)),
            b'[' => self.parse_array(depth),
            b'{' => self.parse_object(depth),
            b'-' | b'0'..=b'9' => self.parse_number(),
            other => Err(malformed(format!(
                "unexpected byte 0x{other:02x} in JSON input"
            ))),
        }
    }

    fn literal(&mut self, word: &str) -> Result<(), JdocError> {
        if self.bytes[self.pos..].starts_with(word.as_bytes()) {
            self.pos += word.len();
            Ok(())
        } else {
            Err(malformed(format!("expected JSON literal {word}")))
        }
    }

    fn parse_array(&mut self, depth: usize) -> Result<Value, JdocError> {
        self.pos += 1; // '['
        self.skip_ws();
        let mut items = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(Value::Array(items));
        }
        loop {
            let value = self.parse_value(depth + 1)?;
            if items.len() >= self.limits.max_array_count {
                return Err(limit(format!(
                    "array has more than {} elements",
                    self.limits.max_array_count
                )));
            }
            self.count_entries(1)?;
            items.push(value);
            self.skip_ws();
            match self.bump() {
                Some(b',') => continue,
                Some(b']') => break,
                _ => return Err(malformed("expected ',' or ']' in JSON array")),
            }
        }
        Ok(Value::Array(items))
    }

    fn parse_object(&mut self, depth: usize) -> Result<Value, JdocError> {
        self.pos += 1; // '{'
        self.skip_ws();
        let mut entries: Vec<(String, Value)> = Vec::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(Value::Object(entries));
        }
        loop {
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err(malformed("expected a string object key"));
            }
            let key = self.parse_string()?;
            if entries.len() >= self.limits.max_keys_per_object {
                return Err(limit(format!(
                    "object has more than {} keys",
                    self.limits.max_keys_per_object
                )));
            }
            self.count_entries(1)?;
            self.skip_ws();
            if self.bump() != Some(b':') {
                return Err(malformed("expected ':' after an object key"));
            }
            let value = self.parse_value(depth + 1)?;
            entries.push((key, value));
            self.skip_ws();
            match self.bump() {
                Some(b',') => continue,
                Some(b'}') => break,
                _ => return Err(malformed("expected ',' or '}' in JSON object")),
            }
        }
        // Canonical object form: sorted keys, duplicate keys last-wins.
        Ok(Value::object_from(entries))
    }

    fn parse_number(&mut self) -> Result<Value, JdocError> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => {
                self.pos += 1;
                if matches!(self.peek(), Some(b'0'..=b'9')) {
                    return Err(malformed("leading zero in JSON number"));
                }
            }
            Some(b'1'..=b'9') => {
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(malformed("expected a digit in JSON number")),
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(malformed("expected a digit after the decimal point"));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(malformed("expected a digit in the JSON exponent"));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        let raw = &self.text[start..self.pos];
        if !is_float {
            if let Ok(number) = raw.parse::<i64>() {
                return Ok(Value::Int(number));
            }
        }
        let number: f64 = raw
            .parse()
            .map_err(|_| malformed(format!("invalid JSON number {raw:?}")))?;
        if !number.is_finite() {
            return Err(malformed("JSON number is out of range"));
        }
        Ok(Value::Float(if number == 0.0 { 0.0 } else { number }))
    }

    fn parse_string(&mut self) -> Result<String, JdocError> {
        if self.bump() != Some(b'"') {
            return Err(malformed("expected a JSON string"));
        }
        let mut out = String::new();
        loop {
            let byte = self
                .peek()
                .ok_or_else(|| malformed("unterminated JSON string"))?;
            if byte == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if byte == b'\\' {
                self.pos += 1;
                let escape = self
                    .bump()
                    .ok_or_else(|| malformed("unterminated JSON escape"))?;
                match escape {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000C}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let high = self.parse_hex4()?;
                        let code = if (0xD800..=0xDBFF).contains(&high) {
                            if self.bump() != Some(b'\\') || self.bump() != Some(b'u') {
                                return Err(malformed(
                                    "high surrogate without a following low surrogate",
                                ));
                            }
                            let low = self.parse_hex4()?;
                            if !(0xDC00..=0xDFFF).contains(&low) {
                                return Err(malformed("invalid low surrogate in JSON string"));
                            }
                            0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
                        } else if (0xDC00..=0xDFFF).contains(&high) {
                            return Err(malformed("lone low surrogate in JSON string"));
                        } else {
                            high
                        };
                        let ch = char::from_u32(code)
                            .ok_or_else(|| malformed("invalid unicode escape in JSON string"))?;
                        out.push(ch);
                    }
                    _ => return Err(malformed("unknown escape in JSON string")),
                }
                continue;
            }
            if byte < 0x20 {
                return Err(malformed("unescaped control character in JSON string"));
            }
            if byte < 0x80 {
                out.push(byte as char);
                self.pos += 1;
            } else {
                let ch = self.text[self.pos..]
                    .chars()
                    .next()
                    .ok_or_else(|| malformed("invalid UTF-8 in JSON input"))?;
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
    }

    fn parse_hex4(&mut self) -> Result<u32, JdocError> {
        if self.pos + 4 > self.bytes.len() {
            return Err(malformed("short \\u escape in JSON string"));
        }
        let hex = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
            .map_err(|_| malformed("invalid \\u escape in JSON string"))?;
        let value = u32::from_str_radix(hex, 16)
            .map_err(|_| malformed("invalid \\u escape in JSON string"))?;
        self.pos += 4;
        Ok(value)
    }
}

// ---------------------------------------------------------------------------
// Path-index keys: canonical typed key bytes, ordering and equality (§4.1)
// ---------------------------------------------------------------------------

/// Encode one or more values as a canonical typed index key using the §4.1
/// row/index value tags (`0x00` null, `0x01` false, `0x02` true, `0x03` int
/// zigzag, `0x04` real LE, `0x05` decimal, `0x06` text, `0x07` blob, `0x08`
/// uuid, `0x09` time, `0x0A` JDoc document for an array/object key). Values are
/// canonicalized (`-0.0` to `+0.0`, canonical decimal, sorted object keys), so
/// byte equality is canonical key equality.
pub fn encode_index_key(values: &[Value]) -> Result<Vec<u8>, JdocError> {
    let mut out = Vec::new();
    for value in values {
        encode_index_value(&mut out, value)?;
    }
    Ok(out)
}

fn encode_index_value(out: &mut Vec<u8>, value: &Value) -> Result<(), JdocError> {
    match value {
        Value::Null => out.push(0x00),
        Value::Bool(false) => out.push(0x01),
        Value::Bool(true) => out.push(0x02),
        Value::Int(number) => {
            out.push(0x03);
            write_varint(out, zigzag_encode(*number));
        }
        Value::Float(number) => {
            if number.is_nan() || number.is_infinite() {
                return Err(malformed("NaN and infinity are not valid index keys"));
            }
            let normalized = if *number == 0.0 { 0.0f64 } else { *number };
            out.push(0x04);
            out.extend_from_slice(&normalized.to_bits().to_le_bytes());
        }
        Value::Decimal(decimal) => {
            let canonical = Decimal::canonical(decimal.scale, decimal.negative, decimal.magnitude);
            out.push(0x05);
            out.push(canonical.scale);
            out.push(if canonical.negative { 1 } else { 0 });
            write_uleb128(out, canonical.magnitude);
        }
        Value::Text(text) => {
            out.push(0x06);
            write_varint(out, text.len() as u64);
            out.extend_from_slice(text.as_bytes());
        }
        Value::Bytes(bytes) => {
            out.push(0x07);
            write_varint(out, bytes.len() as u64);
            out.extend_from_slice(bytes);
        }
        Value::Uuid(uuid) => {
            out.push(0x08);
            out.extend_from_slice(uuid);
        }
        Value::Time(time) => {
            out.push(0x09);
            write_varint(out, zigzag_encode(*time));
        }
        Value::Array(_) | Value::Object(_) => {
            let document = encode_document(value)?;
            out.push(0x0A);
            write_varint(out, document.len() as u64);
            out.extend_from_slice(&document);
        }
    }
    Ok(())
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

fn write_uleb128(out: &mut Vec<u8>, mut value: u128) {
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

/// Canonical typed ordering of two values for index keys: null < bool <
/// numeric (int/float/decimal compared numerically) < text (UTF-8 bytes) <
/// bytes < uuid < time < array (element-wise, then length) < object (sorted
/// key bytes, then value, then length). `-0.0` sorts as `+0.0`.
pub fn compare_values(a: &Value, b: &Value) -> Ordering {
    fn rank(value: &Value) -> u8 {
        match value {
            Value::Null => 0,
            Value::Bool(_) => 1,
            Value::Int(_) | Value::Float(_) | Value::Decimal(_) => 2,
            Value::Text(_) => 3,
            Value::Bytes(_) => 4,
            Value::Uuid(_) => 5,
            Value::Time(_) => 6,
            Value::Array(_) => 7,
            Value::Object(_) => 8,
        }
    }
    let rank_a = rank(a);
    let rank_b = rank(b);
    if rank_a != rank_b {
        return rank_a.cmp(&rank_b);
    }
    match (a, b) {
        (Value::Null, Value::Null) => Ordering::Equal,
        (Value::Bool(x), Value::Bool(y)) => x.cmp(y),
        (Value::Int(x), Value::Int(y)) => x.cmp(y),
        (Value::Float(x), Value::Float(y)) => cmp_f64(*x, *y),
        (Value::Decimal(x), Value::Decimal(y)) => compare_decimals(*x, *y),
        (Value::Int(x), Value::Float(y)) => compare_i64_f64(*x, *y),
        (Value::Float(x), Value::Int(y)) => compare_i64_f64(*y, *x).reverse(),
        (Value::Int(x), Value::Decimal(y)) => compare_decimals(int_as_decimal(*x), *y),
        (Value::Decimal(x), Value::Int(y)) => compare_decimals(*x, int_as_decimal(*y)),
        (Value::Float(x), Value::Decimal(y)) => cmp_f64(*x, decimal_as_f64(*y)),
        (Value::Decimal(x), Value::Float(y)) => cmp_f64(decimal_as_f64(*x), *y),
        (Value::Text(x), Value::Text(y)) => x.as_bytes().cmp(y.as_bytes()),
        (Value::Bytes(x), Value::Bytes(y)) => x.cmp(y),
        (Value::Uuid(x), Value::Uuid(y)) => x.cmp(y),
        (Value::Time(x), Value::Time(y)) => x.cmp(y),
        (Value::Array(x), Value::Array(y)) => {
            for (xi, yi) in x.iter().zip(y.iter()) {
                let order = compare_values(xi, yi);
                if order != Ordering::Equal {
                    return order;
                }
            }
            x.len().cmp(&y.len())
        }
        (Value::Object(x), Value::Object(y)) => {
            for ((xk, xv), (yk, yv)) in x.iter().zip(y.iter()) {
                let key_order = xk.as_bytes().cmp(yk.as_bytes());
                if key_order != Ordering::Equal {
                    return key_order;
                }
                let value_order = compare_values(xv, yv);
                if value_order != Ordering::Equal {
                    return value_order;
                }
            }
            x.len().cmp(&y.len())
        }
        _ => Ordering::Equal, // unreachable: ranks above match every variant
    }
}

/// Canonical ordering of two compound keys (element-wise, then length).
pub fn compare_index_keys(a: &[Value], b: &[Value]) -> Ordering {
    for (x, y) in a.iter().zip(b.iter()) {
        let order = compare_values(x, y);
        if order != Ordering::Equal {
            return order;
        }
    }
    a.len().cmp(&b.len())
}

/// Canonical index-key equality (`compare_index_keys == Equal`).
pub fn index_keys_equal(a: &[Value], b: &[Value]) -> bool {
    compare_index_keys(a, b) == Ordering::Equal
}

fn normalize_f64(number: f64) -> f64 {
    if number == 0.0 {
        0.0
    } else {
        number
    }
}

fn cmp_f64(a: f64, b: f64) -> Ordering {
    normalize_f64(a).total_cmp(&normalize_f64(b))
}

fn int_as_decimal(number: i64) -> Decimal {
    Decimal::canonical(0, number < 0, number.unsigned_abs() as u128)
}

fn compare_i64_f64(integer: i64, float: f64) -> Ordering {
    if float.is_nan() {
        return Ordering::Less;
    }
    if float == f64::INFINITY {
        return Ordering::Less;
    }
    if float == f64::NEG_INFINITY {
        return Ordering::Greater;
    }
    // 2^63 as f64; anything at or above is outside the i64 range.
    if float >= 9_223_372_036_854_775_808.0 {
        return Ordering::Less;
    }
    if float < -9_223_372_036_854_775_808.0 {
        return Ordering::Greater;
    }
    let truncated = float.trunc();
    let as_int = truncated as i64;
    match integer.cmp(&as_int) {
        Ordering::Equal => {
            let fraction = float - truncated;
            if fraction > 0.0 {
                Ordering::Less
            } else if fraction < 0.0 {
                Ordering::Greater
            } else {
                Ordering::Equal
            }
        }
        other => other,
    }
}

fn compare_decimals(a: Decimal, b: Decimal) -> Ordering {
    let a = Decimal::canonical(a.scale, a.negative, a.magnitude);
    let b = Decimal::canonical(b.scale, b.negative, b.magnitude);
    if a.magnitude == 0 && b.magnitude == 0 {
        return Ordering::Equal;
    }
    if a.negative != b.negative {
        return if a.negative {
            Ordering::Less
        } else {
            Ordering::Greater
        };
    }
    let abs = compare_decimal_abs(a, b);
    if a.negative {
        abs.reverse()
    } else {
        abs
    }
}

fn compare_decimal_abs(a: Decimal, b: Decimal) -> Ordering {
    let (a_int, a_frac) = decimal_parts(a);
    let (b_int, b_frac) = decimal_parts(b);
    let int_order = a_int.len().cmp(&b_int.len());
    if int_order != Ordering::Equal {
        return int_order;
    }
    let digit_order = a_int.cmp(&b_int);
    if digit_order != Ordering::Equal {
        return digit_order;
    }
    let max_len = a_frac.len().max(b_frac.len());
    let mut a_frac = a_frac;
    let mut b_frac = b_frac;
    a_frac.resize(max_len, b'0');
    b_frac.resize(max_len, b'0');
    a_frac.cmp(&b_frac)
}

fn decimal_parts(decimal: Decimal) -> (Vec<u8>, Vec<u8>) {
    let digits = decimal.magnitude.to_string().into_bytes();
    let scale = decimal.scale as usize;
    if digits.len() > scale {
        let split = digits.len() - scale;
        (digits[..split].to_vec(), digits[split..].to_vec())
    } else {
        let mut frac = vec![b'0'; scale - digits.len()];
        frac.extend_from_slice(&digits);
        (b"0".to_vec(), frac)
    }
}

fn decimal_as_f64(decimal: Decimal) -> f64 {
    let canonical = Decimal::canonical(decimal.scale, decimal.negative, decimal.magnitude);
    let magnitude = canonical.magnitude as f64 / 10f64.powi(canonical.scale as i32);
    if canonical.negative && canonical.magnitude != 0 {
        -magnitude
    } else {
        magnitude
    }
}

// ---------------------------------------------------------------------------
// JSON1 over documents
// ---------------------------------------------------------------------------

/// `json_valid` over legacy JSON text: whether `from_json_text` accepts it.
pub fn json_valid_text(text: &str) -> bool {
    from_json_text(text).is_ok()
}

/// The SQLite JSON1 `type` spelling of a value (`null`, `true`, `false`,
/// `integer`, `real`, `text`, `blob`, `array`, `object`). Native document
/// types project for legacy callers: decimal -> `real`, uuid -> `text`
/// (dashed), time -> `integer` (epoch ms), bytes -> `blob`.
pub fn json_type_name(value: &Value) -> &'static str {
    match value {
        Value::Null => "null",
        Value::Bool(true) => "true",
        Value::Bool(false) => "false",
        Value::Int(_) | Value::Time(_) => "integer",
        Value::Float(_) | Value::Decimal(_) => "real",
        Value::Text(_) | Value::Uuid(_) => "text",
        Value::Bytes(_) => "blob",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    }
}

/// `json_extract(doc, path)`: the value at `path`, or `None` (SQL NULL - a
/// missing path) when the path does not exist.
pub fn json_extract(doc: &Value, path: &str) -> Option<Value> {
    doc.doc_get(path).cloned()
}

/// `json_extract(doc, path1, path2, ...)`: a single path behaves like
/// [`json_extract`]; multiple paths return an array with a JSON null for each
/// missing path, or `None` when every path is missing (SQLite semantics).
pub fn json_extract_many(doc: &Value, paths: &[&str]) -> Option<Value> {
    if paths.is_empty() {
        return None;
    }
    if paths.len() == 1 {
        return json_extract(doc, paths[0]);
    }
    let mut any_present = false;
    let mut values = Vec::with_capacity(paths.len());
    for path in paths {
        match doc.doc_get(path) {
            Some(value) => {
                any_present = true;
                values.push(value.clone());
            }
            None => values.push(Value::Null),
        }
    }
    if any_present {
        Some(Value::Array(values))
    } else {
        None
    }
}

/// `json_type(doc, path)`: the JSON type name at `path`, or `None` (SQL NULL)
/// when the path is missing.
pub fn json_type(doc: &Value, path: &str) -> Option<&'static str> {
    doc.doc_get(path).map(json_type_name)
}

/// `json_array_length(doc, path)`: the length of the array at `path`;
/// `Some(0)` when the path holds a non-array value (SQLite returns 0) and
/// `None` when the path is missing (SQL NULL).
pub fn json_array_length(doc: &Value, path: &str) -> Option<usize> {
    match doc.doc_get(path) {
        None => None,
        Some(Value::Array(items)) => Some(items.len()),
        Some(_) => Some(0),
    }
}

/// One row of `json_each` (the meaningful SQLite columns; `id`/`parent` are
/// internal `json_tree` traversal counters).
#[derive(Debug, Clone, PartialEq)]
pub struct JsonEachRow {
    /// Array index (`Int`), object key (`Text`), or SQL NULL (`Null`) for a
    /// scalar at the path (SQLite returns NULL for the root scalar).
    pub key: Value,
    /// The SQL `value` column: scalars typed (JSON true/false are integers
    /// 1/0 as in SQLite), containers as their JSON text.
    pub value: Value,
    /// The SQLite `type` spelling (`null`, `true`, `false`, `integer`, `real`,
    /// `text`, `blob`, `array`, `object`).
    pub type_name: &'static str,
    /// The SQL `atom` column: the scalar value, or `None` (SQL NULL) for
    /// null/array/object.
    pub atom: Option<Value>,
    /// The full path from the document root, e.g. `$.a` or `$[0]`.
    pub fullkey: String,
    /// The path of the parent container (or the element path itself for a
    /// scalar at the path), matching SQLite's `path` column.
    pub path: String,
}

/// `json_each(doc, path)`: one row per element of the array or object at
/// `path`, or one row for a scalar at `path` (SQLite semantics). A missing
/// path yields no rows.
pub fn json_each(doc: &Value, path: &str) -> Vec<JsonEachRow> {
    let Ok(segments) = parse_path(path) else {
        return Vec::new();
    };
    let Some(target) = doc.resolve_path(&segments) else {
        return Vec::new();
    };
    let base = path_string(&segments);
    match target {
        Value::Array(items) => items
            .iter()
            .enumerate()
            .map(|(index, child)| {
                let fullkey = format!("{base}[{index}]");
                each_row(Value::Int(index as i64), child, fullkey, base.clone())
            })
            .collect(),
        Value::Object(entries) => entries
            .iter()
            .map(|(key, child)| {
                let fullkey = child_path(&base, key);
                each_row(Value::Text(key.clone()), child, fullkey, base.clone())
            })
            .collect(),
        other => vec![each_row(Value::Null, other, base.clone(), base)],
    }
}

fn each_row(key: Value, value: &Value, fullkey: String, path: String) -> JsonEachRow {
    let type_name = json_type_name(value);
    let atom = match value {
        Value::Array(_) | Value::Object(_) | Value::Null => None,
        other => Some(sql_value(other)),
    };
    let sql = sql_value(value);
    JsonEachRow {
        key,
        value: sql,
        type_name,
        atom,
        fullkey,
        path,
    }
}

/// SQLite-facing value projection for a JSON1 `value`/`atom` column: JSON
/// true/false become 1/0, containers become their JSON text, and native
/// document types project as documented on [`json_type_name`].
fn sql_value(value: &Value) -> Value {
    match value {
        Value::Null => Value::Null,
        Value::Bool(flag) => Value::Int(if *flag { 1 } else { 0 }),
        Value::Int(number) => Value::Int(*number),
        Value::Float(number) => Value::Float(*number),
        Value::Decimal(decimal) => Value::Float(decimal_as_f64(*decimal)),
        Value::Text(text) => Value::Text(text.clone()),
        Value::Bytes(bytes) => Value::Bytes(bytes.clone()),
        Value::Uuid(uuid) => Value::Text(uuid_string(*uuid)),
        Value::Time(time) => Value::Int(*time),
        Value::Array(_) | Value::Object(_) => Value::Text(to_json_text(value).unwrap_or_default()),
    }
}

/// `json_object(key, value, ...)`: a canonical object (sorted keys; duplicate
/// keys last-wins because the canonical JDoc object has unique keys).
pub fn json_object(entries: Vec<(String, Value)>) -> Value {
    Value::object_from(entries)
}

/// `json_array(value, ...)`: an array value.
pub fn json_array(values: Vec<Value>) -> Value {
    Value::Array(values)
}

fn path_string(segments: &[PathSegment]) -> String {
    let mut out = String::from("$");
    for segment in segments {
        match segment {
            PathSegment::Key(key) => out.push_str(&child_key_path(key)),
            PathSegment::Index(index) => {
                out.push('[');
                out.push_str(&index.to_string());
                out.push(']');
            }
        }
    }
    out
}

fn child_path(base: &str, key: &str) -> String {
    let mut out = base.to_string();
    out.push_str(&child_key_path(key));
    out
}

/// SQLite `fullkey` spelling for an object key: a simple identifier uses
/// `.key`, anything else uses `."quoted"` (JSON string escaping).
fn child_key_path(key: &str) -> String {
    if is_simple_key(key) {
        format!(".{key}")
    } else {
        let mut out = String::from(".\"");
        push_json_escaped(&mut out, key);
        out.push('"');
        out
    }
}

fn is_simple_key(key: &str) -> bool {
    let mut chars = key.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_') {
        return false;
    }
    chars.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
}

fn push_json_escaped(out: &mut String, text: &str) {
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
}

fn uuid_string(uuid: [u8; 16]) -> String {
    let hex: String = uuid.iter().map(|byte| format!("{byte:02x}")).collect();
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

    fn object(entries: Vec<(&str, Value)>) -> Value {
        Value::object_from(
            entries
                .into_iter()
                .map(|(key, value)| (key.to_string(), value))
                .collect(),
        )
    }

    #[test]
    fn json_text_parses_to_canonical_values() {
        assert_eq!(from_json_text("null").unwrap(), Value::Null);
        assert_eq!(from_json_text(" true ").unwrap(), Value::Bool(true));
        assert_eq!(from_json_text("false").unwrap(), Value::Bool(false));
        assert_eq!(from_json_text("42").unwrap(), Value::Int(42));
        assert_eq!(from_json_text("-7").unwrap(), Value::Int(-7));
        assert_eq!(from_json_text("1.0").unwrap(), Value::Float(1.0));
        assert_eq!(from_json_text("-0.0").unwrap(), Value::Float(0.0));
        assert_eq!(from_json_text("1e3").unwrap(), Value::Float(1000.0));
        assert_eq!(
            from_json_text("9223372036854775807").unwrap(),
            Value::Int(i64::MAX)
        );
        // Beyond i64 becomes a float (SQLite/JSON1 behaviour).
        assert!(matches!(
            from_json_text("9223372036854775808").unwrap(),
            Value::Float(_)
        ));
        assert_eq!(
            from_json_text("\"h\\u00e9llo \\u2603 \\uD83E\\uDD80\\n\"").unwrap(),
            Value::from("h\u{e9}llo \u{2603} \u{1F980}\n")
        );
        // Object keys canonicalize (sorted UTF-8 bytes, duplicates last-wins).
        assert_eq!(
            from_json_text("{\"b\":2,\"a\":1,\"b\":3}").unwrap(),
            object(vec![("a", Value::Int(1)), ("b", Value::Int(3))])
        );
        assert_eq!(
            from_json_text("[1, true, null, {\"x\": -2.5}, \"y\"]").unwrap(),
            Value::Array(vec![
                Value::Int(1),
                Value::Bool(true),
                Value::Null,
                object(vec![("x", Value::Float(-2.5))]),
                Value::from("y"),
            ])
        );
        assert!(from_json_text("").is_err());
        assert!(from_json_text("01").is_err());
        assert!(from_json_text("1.").is_err());
        assert!(from_json_text("1e").is_err());
        assert!(from_json_text("{\"a\":}").is_err());
        assert!(from_json_text("[1,]").is_err());
        assert!(from_json_text("{\"a\":1} x").is_err());
        assert!(from_json_text("NaN").is_err());
        assert!(from_json_text("Infinity").is_err());
        assert!(from_json_text("\"\\x\"").is_err());
        assert!(from_json_text("\"\u{0001}\"").is_err());
        assert!(from_json_text("\"\\uD800\"").is_err());
        assert!(from_json_text("truex").is_err());
        // Depth limit.
        let tight = JdocLimits {
            max_depth: 2,
            ..JdocLimits::default()
        };
        assert!(from_json_text_with("[[[1]]]", &tight).is_err());
        assert!(from_json_text_with("[[1]]", &tight).is_ok());
    }

    #[test]
    fn index_keys_encode_canonically_and_order() {
        // Canonical encoding: -0.0 normalizes to +0.0.
        let neg_zero = encode_index_key(&[Value::Float(-0.0)]).unwrap();
        let zero = encode_index_key(&[Value::Float(0.0)]).unwrap();
        assert_eq!(neg_zero, zero);
        assert_eq!(zero[0], 0x04);
        // Tag bytes follow §4.1.
        assert_eq!(encode_index_key(&[Value::Null]).unwrap(), vec![0x00]);
        assert_eq!(encode_index_key(&[Value::Bool(false)]).unwrap(), vec![0x01]);
        assert_eq!(encode_index_key(&[Value::Bool(true)]).unwrap(), vec![0x02]);
        assert_eq!(
            encode_index_key(&[Value::Int(1)]).unwrap(),
            vec![0x03, 0x02]
        );
        assert_eq!(
            encode_index_key(&[Value::from("x")]).unwrap(),
            vec![0x06, 0x01, b'x']
        );
        assert_eq!(
            encode_index_key(&[Value::Bytes(vec![0, 1])]).unwrap(),
            vec![0x07, 0x02, 0x00, 0x01]
        );
        assert_eq!(encode_index_key(&[Value::Uuid([7u8; 16])]).unwrap(), {
            let mut key = vec![0x08];
            key.extend_from_slice(&[7u8; 16]);
            key
        });
        assert_eq!(
            encode_index_key(&[Value::Time(-1)]).unwrap(),
            vec![0x09, 0x01]
        );
        // Compound key is the concatenation of the tagged values; equality is
        // canonical.
        let a = vec![Value::Int(1), Value::from("x")];
        let b = vec![Value::Int(1), Value::from("x")];
        assert!(index_keys_equal(&a, &b));
        assert_eq!(encode_index_key(&a).unwrap(), encode_index_key(&b).unwrap());
        assert!(!index_keys_equal(&a, &[Value::Int(1), Value::from("y")]));
        assert!(!index_keys_equal(&a, &[Value::Int(1)]));
        // Canonical ordering across types and within numbers.
        assert_eq!(
            compare_values(&Value::Null, &Value::Bool(false)),
            Ordering::Less
        );
        assert_eq!(
            compare_values(&Value::Bool(true), &Value::Int(0)),
            Ordering::Less
        );
        assert_eq!(
            compare_values(&Value::Int(10), &Value::Float(10.5)),
            Ordering::Less
        );
        assert_eq!(
            compare_values(&Value::Float(1.5), &Value::Int(1)),
            Ordering::Greater
        );
        assert_eq!(
            compare_values(&Value::Float(-0.0), &Value::Float(0.0)),
            Ordering::Equal
        );
        assert_eq!(
            compare_values(&Value::Decimal(Decimal::new(2, false, 150)), &Value::Int(1)),
            Ordering::Greater
        );
        assert_eq!(
            compare_values(
                &Value::Decimal(Decimal::new(2, false, 150)),
                &Value::Float(1.5)
            ),
            Ordering::Equal
        );
        assert_eq!(
            compare_values(&Value::Decimal(Decimal::new(2, true, 150)), &Value::Int(-1)),
            Ordering::Less
        );
        // Int vs float exactness beyond f64's integer precision.
        assert_eq!(
            compare_values(
                &Value::Int(i64::MAX),
                &Value::Float(9_223_372_036_854_775_808.0)
            ),
            Ordering::Less
        );
        assert_eq!(
            compare_values(&Value::Int(2), &Value::Int(10)),
            Ordering::Less
        );
        assert_eq!(
            compare_values(&Value::from("a"), &Value::from("b")),
            Ordering::Less
        );
        assert_eq!(
            compare_values(
                &Value::Array(vec![Value::Int(1)]),
                &Value::Array(vec![Value::Int(2)])
            ),
            Ordering::Less
        );
        assert_eq!(
            compare_index_keys(&[Value::Int(1), Value::Null], &[Value::Int(1)]),
            Ordering::Greater
        );
        // NaN is refused by the key encoder.
        assert!(encode_index_key(&[Value::Float(f64::NAN)]).is_err());
    }

    fn fixture_value<'a>(value: &'a Value, key: &str) -> &'a Value {
        value
            .get_key(key)
            .unwrap_or_else(|| panic!("fixture missing {key}"))
    }

    fn fixture_array<'a>(value: &'a Value, key: &str) -> &'a Vec<Value> {
        fixture_value(value, key)
            .as_array()
            .unwrap_or_else(|| panic!("fixture {key} is not an array"))
    }

    #[test]
    fn json1_helpers_match_the_sqlite_fixture() {
        let fixture_path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../t/fixtures/jawnql-jdoc-json1.json");
        let fixture_text = std::fs::read_to_string(&fixture_path)
            .unwrap_or_else(|err| panic!("read {}: {err}", fixture_path.display()));
        let fixture = from_json_text(&fixture_text).expect("fixture is valid JSON");
        assert_eq!(
            fixture.get_key("schema").and_then(|v| v.as_str()),
            Some("jawnql-jdoc-json1/1")
        );

        for case in fixture_array(&fixture, "extract") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let path = fixture_value(case, "path").as_str().unwrap();
            let doc = from_json_text(json).unwrap();
            let got = json_extract(&doc, path);
            if case.get_key("missing").and_then(|v| v.as_bool()) == Some(true) {
                assert_eq!(got, None, "json_extract {json} {path} should be missing");
            } else {
                let expected = fixture_value(case, "expected").clone();
                assert_eq!(got, Some(expected), "json_extract {json} {path}");
            }
        }

        for case in fixture_array(&fixture, "extract_many") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let paths: Vec<&str> = fixture_array(case, "paths")
                .iter()
                .map(|p| p.as_str().unwrap())
                .collect();
            let doc = from_json_text(json).unwrap();
            let got = json_extract_many(&doc, &paths);
            if case.get_key("missing").and_then(|v| v.as_bool()) == Some(true) {
                assert_eq!(
                    got, None,
                    "json_extract_many {json} {paths:?} should be missing"
                );
            } else {
                let expected = fixture_value(case, "expected").clone();
                assert_eq!(got, Some(expected), "json_extract_many {json} {paths:?}");
            }
        }

        for case in fixture_array(&fixture, "type") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let path = fixture_value(case, "path").as_str().unwrap();
            let doc = from_json_text(json).unwrap();
            if case.get_key("missing").and_then(|v| v.as_bool()) == Some(true) {
                assert_eq!(json_type(&doc, path), None, "json_type {json} {path}");
            } else {
                let expected = fixture_value(case, "expected").as_str().unwrap();
                assert_eq!(
                    json_type(&doc, path),
                    Some(expected),
                    "json_type {json} {path}"
                );
            }
        }

        for case in fixture_array(&fixture, "array_length") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let path = fixture_value(case, "path").as_str().unwrap();
            let doc = from_json_text(json).unwrap();
            if case.get_key("missing").and_then(|v| v.as_bool()) == Some(true) {
                assert_eq!(
                    json_array_length(&doc, path),
                    None,
                    "json_array_length {json} {path}"
                );
            } else {
                let expected = fixture_value(case, "expected").as_i64().unwrap() as usize;
                assert_eq!(
                    json_array_length(&doc, path),
                    Some(expected),
                    "json_array_length {json} {path}"
                );
            }
        }

        for case in fixture_array(&fixture, "each") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let path = fixture_value(case, "path").as_str().unwrap();
            let doc = from_json_text(json).unwrap();
            let rows = json_each(&doc, path);
            let expected_rows = fixture_array(case, "rows");
            assert_eq!(
                rows.len(),
                expected_rows.len(),
                "json_each row count {json} {path}"
            );
            for (row, expected) in rows.iter().zip(expected_rows.iter()) {
                assert_eq!(
                    row.key,
                    fixture_value(expected, "key").clone(),
                    "json_each key {json} {path}"
                );
                assert_eq!(
                    row.value,
                    fixture_value(expected, "value").clone(),
                    "json_each value {json} {path}"
                );
                assert_eq!(
                    row.type_name,
                    fixture_value(expected, "type").as_str().unwrap(),
                    "json_each type {json} {path}"
                );
                match fixture_value(expected, "atom") {
                    Value::Null => assert_eq!(row.atom, None, "json_each atom {json} {path}"),
                    other => assert_eq!(
                        row.atom.as_ref(),
                        Some(other),
                        "json_each atom {json} {path}"
                    ),
                }
                assert_eq!(
                    row.fullkey,
                    fixture_value(expected, "fullkey").as_str().unwrap(),
                    "json_each fullkey {json} {path}"
                );
                assert_eq!(
                    row.path,
                    fixture_value(expected, "path").as_str().unwrap(),
                    "json_each path {json} {path}"
                );
            }
        }

        for case in fixture_array(&fixture, "valid") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let expected = fixture_value(case, "expected").as_bool().unwrap();
            assert_eq!(json_valid_text(json), expected, "json_valid {json:?}");
        }

        for case in fixture_array(&fixture, "object") {
            let mut entries = Vec::new();
            for pair in fixture_array(case, "entries") {
                let pair = pair.as_array().unwrap();
                entries.push((pair[0].as_str().unwrap().to_string(), pair[1].clone()));
            }
            let expected = fixture_value(case, "expected").clone();
            assert_eq!(json_object(entries), expected, "json_object");
            assert_eq!(
                json_array(vec![Value::Int(1), Value::from("x")]),
                Value::Array(vec![Value::Int(1), Value::from("x")])
            );
        }
    }

    #[test]
    fn json1_scalar_and_missing_edge_cases() {
        let doc = object(vec![
            ("a", Value::Int(1)),
            ("b", Value::Array(vec![Value::Int(10), Value::from("x")])),
            ("c", Value::Null),
        ]);
        assert_eq!(json_extract(&doc, "$.a"), Some(Value::Int(1)));
        assert_eq!(json_extract(&doc, "$.missing"), None);
        assert_eq!(json_extract_many(&doc, &["$.a"]), Some(Value::Int(1)));
        assert_eq!(json_extract_many(&doc, &[]), None);
        assert_eq!(json_type(&doc, "$.c"), Some("null"));
        assert_eq!(json_type(&doc, "$.missing"), None);
        assert_eq!(json_array_length(&doc, "$.b"), Some(2));
        assert_eq!(json_array_length(&doc, "$.a"), Some(0));
        assert_eq!(json_array_length(&doc, "$.missing"), None);
        assert!(json_each(&doc, "$.missing").is_empty());
        assert!(json_each(&doc, "$.b[").is_empty());
        // A scalar at the path yields one row with a NULL key and its own path.
        let rows = json_each(&doc, "$.a");
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].key, Value::Null);
        assert_eq!(rows[0].value, Value::Int(1));
        assert_eq!(rows[0].type_name, "integer");
        assert_eq!(rows[0].atom, Some(Value::Int(1)));
        assert_eq!(rows[0].fullkey, "$.a");
        assert_eq!(rows[0].path, "$.a");
        // Native typed values project for legacy callers.
        assert_eq!(
            json_type_name(&Value::Decimal(Decimal::new(1, false, 5))),
            "real"
        );
        assert_eq!(json_type_name(&Value::Uuid([0u8; 16])), "text");
        assert_eq!(json_type_name(&Value::Time(5)), "integer");
        assert_eq!(json_type_name(&Value::Bytes(vec![1])), "blob");
    }

    #[test]
    fn doc_set_and_remove_roundtrip_preserves_canonical_hash_and_order() {
        use crate::jdoc::{canonical_hash, Jdoc};
        let original = object(vec![
            ("a", Value::Int(1)),
            ("items", Value::Array(vec![Value::Int(1), Value::Int(2)])),
            ("z", Value::from("last")),
        ]);
        let original_bytes = encode_document(&original).unwrap();
        let original_hash = canonical_hash(&original).unwrap();
        let assert_roundtrip = |value: &Value| {
            let bytes = encode_document(value).unwrap();
            let view = Jdoc::open_default(&bytes).unwrap();
            assert_eq!(&view.to_value(None).unwrap(), value);
            assert_eq!(view.canonical_hash(), canonical_hash(value).unwrap());
        };

        // Path update: new nested key, changed scalar, appended array element.
        let mut edited = original.clone();
        edited.doc_set("$.c.d", Value::Int(2)).unwrap();
        edited.doc_set("$.a", Value::Int(9)).unwrap();
        edited.doc_set("$.items[2]", Value::Int(3)).unwrap();
        assert_ne!(canonical_hash(&edited).unwrap(), original_hash);
        assert_roundtrip(&edited);

        // Removing the added key and restoring the changed value round-trips
        // to the original bytes, canonical hash and key/order table.
        let mut restored = edited.clone();
        assert_eq!(
            restored.doc_remove("$.c"),
            Ok(Some(Value::object_from(vec![(
                "d".to_string(),
                Value::Int(2)
            )])))
        );
        restored.doc_set("$.a", Value::Int(1)).unwrap();
        assert_eq!(restored.doc_remove("$.items[2]"), Ok(Some(Value::Int(3))));
        assert_eq!(restored, original);
        assert_eq!(canonical_hash(&restored).unwrap(), original_hash);
        assert_eq!(encode_document(&restored).unwrap(), original_bytes);

        // Removing a key drops it from the key table and keeps sorted order.
        let mut removed = original.clone();
        assert_eq!(removed.doc_remove("$.z"), Ok(Some(Value::from("last"))));
        let removed_bytes = encode_document(&removed).unwrap();
        let view = Jdoc::open_default(&removed_bytes).unwrap();
        assert!(!view.keys().iter().any(|key| *key == "z"));
        assert_eq!(view.keys(), &["a", "items"][..]);
        assert_roundtrip(&removed);

        // Array element removal shifts later elements and round-trips.
        let mut shifted = original.clone();
        assert_eq!(shifted.doc_remove("$.items[0]"), Ok(Some(Value::Int(1))));
        assert_eq!(shifted.doc_get("$.items[0]"), Some(&Value::Int(2)));
        assert_roundtrip(&shifted);
    }
}
