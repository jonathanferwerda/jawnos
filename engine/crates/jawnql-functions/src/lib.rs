//! jawnql-functions: built-in SQL functions and compatibility shims
//! (slice 4, job 704).
//!
//! The scalar/aggregate library the executor (jawnql-exec), the SQL
//! front-end (jawnql-sql-parser) and the `sqlite_master`/`pragma` shims
//! share. Semantics follow SQLite where the corpus (job 699) pins them:
//!
//! * **Values** are the five SQLite storage classes ([`Value`]) with
//!   SQLite's sort order (NULL < numeric < text < blob) in [`cmp_values`].
//! * **Scalars** cover the breadth the existing call sites use:
//!   `coalesce`/`ifnull`/`nullif`, `abs`, `length`, ASCII `lower`/`upper`
//!   (SQLite folds ASCII only), `trim`/`ltrim`/`rtrim`, `substr`
//!   (1-based, negative start/length per SQLite), `replace`, `instr`,
//!   `round` (half away from zero), `sign`, `typeof`, `unicode`, `char`,
//!   `hex`, `like` (ASCII case-insensitive, `%`/`_`, optional ESCAPE) and
//!   `glob` (case-sensitive `*`/`?`/`[…]`).
//! * **CAST** ([`cast_value`]) implements SQLite's prefix-parse text
//!   conversions (no leading digit → 0), truncation real→int, and
//!   NULL→NULL for every target type.
//! * **Aggregates** (`count` of non-nulls, `sum`/`total`, `avg`, `min`/
//!   `max`, `group_concat`) follow SQLite's empty-set rules: `sum`/`avg`/
//!   `min`/`max` of no non-null rows are NULL, `total` is 0.0.
//! * **Date/time** converts stored Unix-epoch milliseconds (the house
//!   timestamp rule) to civil dates with an explicit UTC offset, and
//!   `strftime` formats the documented `%` fields. Callers pass the
//!   house zone offset from `clock_timezone`; nothing here reads the
//!   host zone. Julian-day entry points match SQLite's `date(jd)` form.
//! * **JSON1 subset** over legacy JSON text: a small order-preserving
//!   parser/serializer plus `json_valid`, `json_type`, `json_extract`
//!   (`$.key`, `$[i]` paths; a missing path is SQL NULL) `json_object`
//!   and `json_array`. Native DOCUMENT values (job 719) reuse the same
//!   extracted-value rules when they land.
//!
//! Whole-corpus differential parity against SQLite is the slice-4 gate;
//! this part lands the function library those tests drive.

use std::cmp::Ordering;
use std::fmt;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-functions";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

pub mod json_doc;

/// A SQLite storage-class value.
#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    /// SQL NULL.
    Null,
    /// INTEGER.
    Int(i64),
    /// REAL.
    Real(f64),
    /// TEXT.
    Text(String),
    /// BLOB.
    Blob(Vec<u8>),
}

impl Value {
    /// SQLite `typeof()` name.
    pub fn type_name(&self) -> &'static str {
        match self {
            Value::Null => "null",
            Value::Int(_) => "integer",
            Value::Real(_) => "real",
            Value::Text(_) => "text",
            Value::Blob(_) => "blob",
        }
    }

    /// True for SQL NULL.
    pub fn is_null(&self) -> bool {
        matches!(self, Value::Null)
    }

    /// Numeric view: Int/Real as f64, Text/Blob via CAST-to-REAL rules.
    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Value::Null => None,
            Value::Int(v) => Some(*v as f64),
            Value::Real(v) => Some(*v),
            Value::Text(_) | Value::Blob(_) => match cast_value(self, "REAL") {
                Ok(Value::Real(v)) => Some(v),
                _ => None,
            },
        }
    }

    /// SQLite text conversion (used by length/text functions).
    pub fn to_text(&self) -> String {
        match self {
            Value::Null => String::new(),
            Value::Int(v) => v.to_string(),
            Value::Real(v) => {
                if v.fract() == 0.0 && v.abs() < 1e15 {
                    format!("{:.1}", v)
                } else {
                    format!("{}", v)
                }
            }
            Value::Text(s) => s.clone(),
            Value::Blob(bytes) => String::from_utf8_lossy(bytes).into_owned(),
        }
    }

    /// Three-valued truth: NULL → None, numeric nonzero → Some(true).
    pub fn truthy(&self) -> Option<bool> {
        match self {
            Value::Null => None,
            Value::Int(v) => Some(*v != 0),
            Value::Real(v) => Some(*v != 0.0),
            Value::Text(_) | Value::Blob(_) => match cast_value(self, "INTEGER") {
                Ok(Value::Int(v)) => Some(v != 0),
                _ => Some(false),
            },
        }
    }
}

fn rank(value: &Value) -> u8 {
    match value {
        Value::Null => 0,
        Value::Int(_) | Value::Real(_) => 1,
        Value::Text(_) => 2,
        Value::Blob(_) => 3,
    }
}

/// SQLite comparison: NULL < INTEGER/REAL (compared numerically) < TEXT
/// (bytewise on the UTF-8 bytes) < BLOB (bytewise).
pub fn cmp_values(a: &Value, b: &Value) -> Ordering {
    let (ra, rb) = (rank(a), rank(b));
    if ra != rb {
        return ra.cmp(&rb);
    }
    match (a, b) {
        (Value::Null, Value::Null) => Ordering::Equal,
        (Value::Int(x), Value::Int(y)) => x.cmp(y),
        (Value::Real(x), Value::Real(y)) => x.total_cmp(y),
        (Value::Int(x), Value::Real(y)) => (*x as f64).total_cmp(y),
        (Value::Real(x), Value::Int(y)) => x.total_cmp(&(*y as f64)),
        (Value::Text(x), Value::Text(y)) => x.as_bytes().cmp(y.as_bytes()),
        (Value::Blob(x), Value::Blob(y)) => x.cmp(y),
        _ => Ordering::Equal,
    }
}

/// Equality under SQLite `=` (numeric unification, no affinity here).
pub fn values_equal(a: &Value, b: &Value) -> bool {
    if a.is_null() || b.is_null() {
        return false;
    }
    cmp_values(a, b) == Ordering::Equal
}

/// Why a function call was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FuncError {
    /// No such function name.
    UnknownFunction(String),
    /// Wrong number of arguments for the name.
    WrongArity {
        /// Function name (lowercase).
        name: String,
        /// Human-readable expected arity.
        expected: String,
    },
    /// An argument had a type the function cannot use.
    TypeMismatch(String),
    /// JSON text did not parse.
    InvalidJson(String),
}

impl FuncError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            FuncError::UnknownFunction(_) => "FUNC_UNKNOWN_FUNCTION",
            FuncError::WrongArity { .. } => "FUNC_WRONG_ARITY",
            FuncError::TypeMismatch(_) => "FUNC_TYPE_MISMATCH",
            FuncError::InvalidJson(_) => "FUNC_INVALID_JSON",
        }
    }
}

impl fmt::Display for FuncError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FuncError::UnknownFunction(name) => write!(f, "no such function: {}", name),
            FuncError::WrongArity { name, expected } => {
                write!(f, "{}: expected {}", name, expected)
            }
            FuncError::TypeMismatch(msg) => write!(f, "type mismatch: {}", msg),
            FuncError::InvalidJson(msg) => write!(f, "invalid JSON: {}", msg),
        }
    }
}

impl std::error::Error for FuncError {}

fn arity(
    name: &str,
    args: &[Value],
    min: usize,
    max: usize,
) -> Result<(), FuncError> {
    if args.len() < min || args.len() > max {
        let expected = if min == max {
            format!("{} argument(s)", min)
        } else {
            format!("{}..{} arguments", min, max)
        };
        Err(FuncError::WrongArity {
            name: name.to_string(),
            expected,
        })
    } else {
        Ok(())
    }
}

fn any_null(args: &[Value]) -> bool {
    args.iter().any(|v| v.is_null())
}

/// Parse the numeric prefix SQLite's CAST uses: optional leading
/// whitespace/sign, digits, optional fraction/exponent. No digits → 0.
fn numeric_prefix(text: &str) -> &str {
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() && (bytes[i] as char).is_whitespace() {
        i += 1;
    }
    let start = i;
    if i < bytes.len() && (bytes[i] == b'+' || bytes[i] == b'-') {
        i += 1;
    }
    let mut digits = false;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
        digits = true;
    }
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
            digits = true;
        }
    }
    if digits && i < bytes.len() && (bytes[i] == b'e' || bytes[i] == b'E') {
        let exp_start = i;
        i += 1;
        if i < bytes.len() && (bytes[i] == b'+' || bytes[i] == b'-') {
            i += 1;
        }
        let mut exp_digits = false;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
            exp_digits = true;
        }
        if !exp_digits {
            i = exp_start;
        }
    }
    if digits {
        &text[start..i]
    } else {
        "0"
    }
}

/// SQLite CAST semantics for INTEGER/REAL/TEXT/BLOB/NUMERIC (and aliases).
pub fn cast_value(value: &Value, type_name: &str) -> Result<Value, FuncError> {
    if value.is_null() {
        return Ok(Value::Null);
    }
    let target = type_name.to_ascii_uppercase();
    match target.as_str() {
        "INTEGER" | "INT" | "BIGINT" | "SMALLINT" | "TINYINT" | "MEDIUMINT"
        | "INT2" | "INT8" | "BOOLEAN" | "BOOL" => {
            let result = match value {
                Value::Int(v) => *v,
                Value::Real(v) => v.trunc().clamp(i64::MIN as f64, i64::MAX as f64) as i64,
                Value::Text(text) => numeric_prefix(text)
                    .parse::<f64>()
                    .map(|f| f.trunc().clamp(i64::MIN as f64, i64::MAX as f64) as i64)
                    .unwrap_or(0),
                Value::Blob(bytes) => numeric_prefix(&String::from_utf8_lossy(bytes))
                    .parse::<f64>()
                    .map(|f| f.trunc().clamp(i64::MIN as f64, i64::MAX as f64) as i64)
                    .unwrap_or(0),
                Value::Null => 0,
            };
            Ok(Value::Int(result))
        }
        "REAL" | "DOUBLE" | "DOUBLE PRECISION" | "FLOAT" => {
            let result = match value {
                Value::Int(v) => *v as f64,
                Value::Real(v) => *v,
                Value::Text(text) => numeric_prefix(text).parse::<f64>().unwrap_or(0.0),
                Value::Blob(bytes) => numeric_prefix(&String::from_utf8_lossy(bytes))
                    .parse::<f64>()
                    .unwrap_or(0.0),
                Value::Null => 0.0,
            };
            Ok(Value::Real(result))
        }
        "NUMERIC" | "DECIMAL" | "DATE" | "DATETIME" => {
            let real = cast_value(value, "REAL")?;
            match real {
                Value::Real(f)
                    if f.fract() == 0.0 && f >= i64::MIN as f64 && f <= i64::MAX as f64 =>
                {
                    Ok(Value::Int(f as i64))
                }
                other => Ok(other),
            }
        }
        "TEXT" | "CHAR" | "CHARACTER" | "VARCHAR" | "VARYING CHARACTER" | "NCHAR"
        | "NATIVE CHARACTER" | "NVARCHAR" => Ok(Value::Text(value.to_text())),
        "BLOB" | "CLOB" => Ok(match value {
            Value::Text(text) => Value::Blob(text.as_bytes().to_vec()),
            Value::Blob(bytes) => Value::Blob(bytes.clone()),
            other => Value::Blob(other.to_text().into_bytes()),
        }),
        _ => Err(FuncError::TypeMismatch(format!(
            "unknown CAST target type {}",
            type_name
        ))),
    }
}

/// ASCII case-insensitive LIKE matcher (`%` any run, `_` one char).
/// `escape` (when Some) quotes the next pattern char literally.
pub fn like_match(pattern: &str, text: &str, escape: Option<char>) -> bool {
    let pattern: Vec<char> = pattern.chars().collect();
    let text: Vec<char> = text.chars().collect();
    like_from(&pattern, 0, &text, 0, escape)
}

fn like_from(
    pattern: &[char],
    mut p: usize,
    text: &[char],
    mut t: usize,
    escape: Option<char>,
) -> bool {
    while p < pattern.len() {
        let pc = pattern[p];
        if Some(pc) == escape && p + 1 < pattern.len() {
            let literal = pattern[p + 1];
            if t >= text.len() || !ascii_eq(literal, text[t]) {
                return false;
            }
            p += 2;
            t += 1;
            continue;
        }
        match pc {
            '%' => {
                // Collapse runs of %.
                while p < pattern.len() && pattern[p] == '%' {
                    p += 1;
                }
                if p == pattern.len() {
                    return true;
                }
                for skip in t..=text.len() {
                    if like_from(pattern, p, text, skip, escape) {
                        return true;
                    }
                }
                return false;
            }
            '_' => {
                if t >= text.len() {
                    return false;
                }
                p += 1;
                t += 1;
            }
            _ => {
                if t >= text.len() || !ascii_eq(pc, text[t]) {
                    return false;
                }
                p += 1;
                t += 1;
            }
        }
    }
    t == text.len()
}

fn ascii_eq(a: char, b: char) -> bool {
    a.eq_ignore_ascii_case(&b) && (a.is_ascii() == b.is_ascii() || a == b)
}

/// Case-sensitive GLOB matcher (`*` any run, `?` one char, `[…]` classes
/// with ranges and leading `^` negation).
pub fn glob_match(pattern: &str, text: &str) -> bool {
    let pattern: Vec<char> = pattern.chars().collect();
    let text: Vec<char> = text.chars().collect();
    glob_from(&pattern, 0, &text, 0)
}

fn glob_from(pattern: &[char], mut p: usize, text: &[char], mut t: usize) -> bool {
    while p < pattern.len() {
        match pattern[p] {
            '*' => {
                while p < pattern.len() && pattern[p] == '*' {
                    p += 1;
                }
                if p == pattern.len() {
                    return true;
                }
                for skip in t..=text.len() {
                    if glob_from(pattern, p, text, skip) {
                        return true;
                    }
                }
                return false;
            }
            '?' => {
                if t >= text.len() {
                    return false;
                }
                p += 1;
                t += 1;
            }
            '[' => {
                if t >= text.len() {
                    return false;
                }
                let mut i = p + 1;
                let negated = i < pattern.len() && pattern[i] == '^';
                if negated {
                    i += 1;
                }
                let mut matched = false;
                let mut first = true;
                while i < pattern.len() && (first || pattern[i] != ']') {
                    first = false;
                    if i + 2 < pattern.len()
                        && pattern[i + 1] == '-'
                        && pattern[i + 2] != ']'
                    {
                        if pattern[i] <= text[t] && text[t] <= pattern[i + 2] {
                            matched = true;
                        }
                        i += 3;
                    } else {
                        if pattern[i] == text[t] {
                            matched = true;
                        }
                        i += 1;
                    }
                }
                if i >= pattern.len() {
                    return false;
                }
                if matched == negated {
                    return false;
                }
                p = i + 1;
                t += 1;
            }
            literal => {
                if t >= text.len() || text[t] != literal {
                    return false;
                }
                p += 1;
                t += 1;
            }
        }
    }
    t == text.len()
}

/// Civil date/time broken out for formatting (no zone attached; the
/// caller supplies the house UTC offset).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DateTimeParts {
    /// Gregorian year (proleptic, astronomical numbering).
    pub year: i64,
    /// Month 1..=12.
    pub month: u32,
    /// Day of month 1..=31.
    pub day: u32,
    /// Hour 0..=23.
    pub hour: u32,
    /// Minute 0..=59.
    pub minute: u32,
    /// Second 0..=59.
    pub second: u32,
    /// Millisecond 0..=999.
    pub millis: u32,
}

impl DateTimeParts {
    /// Day of year, 1..=366.
    pub fn yearday(&self) -> u32 {
        let leap_extra = if self.month > 2 && is_leap(self.year) { 1 } else { 0 };
        let month_starts = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334];
        month_starts[(self.month.max(1) - 1) as usize] + leap_extra + self.day
    }
}

fn is_leap(year: i64) -> bool {
    (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
}

/// Convert Unix-epoch milliseconds + UTC offset (minutes) to civil parts.
/// Howard Hinnant's days_from_civil inverse.
pub fn datetime_from_unix_ms(unix_ms: i64, offset_minutes: i64) -> DateTimeParts {
    let shifted = unix_ms + offset_minutes * 60_000;
    let days = shifted.div_euclid(86_400_000);
    let ms_of_day = shifted.rem_euclid(86_400_000);
    // civil_from_days (Hinnant), epoch 1970-01-01 = serial day 719468.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let year = if month <= 2 { y + 1 } else { y };
    DateTimeParts {
        year,
        month,
        day,
        hour: (ms_of_day / 3_600_000) as u32,
        minute: ((ms_of_day / 60_000) % 60) as u32,
        second: ((ms_of_day / 1_000) % 60) as u32,
        millis: (ms_of_day % 1_000) as u32,
    }
}

/// Julian day number for a Unix-ms instant (SQLite `julianday`).
pub fn julian_day_from_unix_ms(unix_ms: i64) -> f64 {
    unix_ms as f64 / 86_400_000.0 + 2_440_587.5
}

/// Inverse of [`julian_day_from_unix_ms`].
pub fn unix_ms_from_julian_day(jd: f64) -> i64 {
    ((jd - 2_440_587.5) * 86_400_000.0).round() as i64
}

/// Format parts with the supported strftime fields:
/// %Y %m %d %H %M %S %j %s (unix seconds of the UTC instant), %% .
/// Unknown fields pass through literally.
pub fn strftime_format(format: &str, parts: &DateTimeParts, unix_ms_utc: i64) -> String {
    let mut out = String::new();
    let mut chars = format.chars();
    while let Some(ch) = chars.next() {
        if ch != '%' {
            out.push(ch);
            continue;
        }
        match chars.next() {
            Some('Y') => out.push_str(&format!("{:04}", parts.year)),
            Some('m') => out.push_str(&format!("{:02}", parts.month)),
            Some('d') => out.push_str(&format!("{:02}", parts.day)),
            Some('H') => out.push_str(&format!("{:02}", parts.hour)),
            Some('M') => out.push_str(&format!("{:02}", parts.minute)),
            Some('S') => out.push_str(&format!("{:02}", parts.second)),
            Some('j') => out.push_str(&format!("{:03}", parts.yearday())),
            Some('s') => out.push_str(&(unix_ms_utc / 1_000).to_string()),
            Some('%') => out.push('%'),
            Some(other) => {
                out.push('%');
                out.push(other);
            }
            None => out.push('%'),
        }
    }
    out
}

/// Minimal JSON value (order-preserving objects) for the JSON1 subset.
#[derive(Debug, Clone, PartialEq)]
pub enum Json {
    /// JSON null.
    Null,
    /// JSON true/false.
    Bool(bool),
    /// JSON number (kept as f64; integral values read back as Int).
    Number(f64),
    /// JSON string.
    Text(String),
    /// JSON array.
    Array(Vec<Json>),
    /// JSON object, insertion order preserved.
    Object(Vec<(String, Json)>),
}

impl Json {
    /// Parse JSON text; trailing garbage is an error.
    pub fn parse(text: &str) -> Result<Self, FuncError> {
        let chars: Vec<char> = text.chars().collect();
        let mut pos = 0usize;
        let value = parse_json_value(&chars, &mut pos)?;
        skip_ws(&chars, &mut pos);
        if pos != chars.len() {
            return Err(FuncError::InvalidJson("trailing characters".to_string()));
        }
        Ok(value)
    }

    /// Canonical compact serialization (no spaces).
    pub fn serialize(&self) -> String {
        let mut out = String::new();
        self.write(&mut out);
        out
    }

    fn write(&self, out: &mut String) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            Json::Number(n) => {
                if n.fract() == 0.0 && n.abs() < 1e15 {
                    out.push_str(&format!("{}", *n as i64));
                } else {
                    out.push_str(&format!("{}", n));
                }
            }
            Json::Text(s) => write_json_string(s, out),
            Json::Array(items) => {
                out.push('[');
                for (idx, item) in items.iter().enumerate() {
                    if idx > 0 {
                        out.push(',');
                    }
                    item.write(out);
                }
                out.push(']');
            }
            Json::Object(pairs) => {
                out.push('{');
                for (idx, (key, value)) in pairs.iter().enumerate() {
                    if idx > 0 {
                        out.push(',');
                    }
                    write_json_string(key, out);
                    out.push(':');
                    value.write(out);
                }
                out.push('}');
            }
        }
    }

    /// SQLite `json_type` name for this value.
    pub fn type_name(&self) -> &'static str {
        match self {
            Json::Null => "null",
            Json::Bool(_) => "true",
            Json::Number(_) => "integer",
            Json::Text(_) => "text",
            Json::Array(_) => "array",
            Json::Object(_) => "object",
        }
    }

    /// Convert to a SQL [`Value`] (integral numbers become Int).
    pub fn to_value(&self) -> Value {
        match self {
            Json::Null => Value::Null,
            Json::Bool(b) => Value::Int(u8::from(*b) as i64),
            Json::Number(n) => {
                if n.fract() == 0.0 && *n >= i64::MIN as f64 && *n <= i64::MAX as f64 {
                    Value::Int(*n as i64)
                } else {
                    Value::Real(*n)
                }
            }
            Json::Text(s) => Value::Text(s.clone()),
            Json::Array(_) | Json::Object(_) => Value::Text(self.serialize()),
        }
    }

    /// Resolve a `$.a.b[0]`-style path; None when any step is missing.
    pub fn extract_path(&self, path: &str) -> Option<&Json> {
        let mut current = self;
        let mut rest = path.strip_prefix('$')?;
        while !rest.is_empty() {
            if let Some(key_rest) = rest.strip_prefix('.') {
                let end = key_rest
                    .find(|c: char| c == '.' || c == '[')
                    .unwrap_or(key_rest.len());
                let key = &key_rest[..end];
                match current {
                    Json::Object(pairs) => {
                        current = pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v)?;
                    }
                    _ => return None,
                }
                rest = &key_rest[end..];
            } else if let Some(idx_rest) = rest.strip_prefix('[') {
                let end = idx_rest.find(']')?;
                let index: usize = idx_rest[..end].trim().parse().ok()?;
                match current {
                    Json::Array(items) => {
                        current = items.get(index)?;
                    }
                    _ => return None,
                }
                rest = &idx_rest[end + 1..];
            } else {
                return None;
            }
        }
        Some(current)
    }
}

fn write_json_string(text: &str, out: &mut String) {
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out.push('"');
}

fn skip_ws(chars: &[char], pos: &mut usize) {
    while *pos < chars.len() && chars[*pos].is_whitespace() {
        *pos += 1;
    }
}

fn parse_json_value(chars: &[char], pos: &mut usize) -> Result<Json, FuncError> {
    skip_ws(chars, pos);
    match chars.get(*pos) {
        Some('{') => {
            *pos += 1;
            let mut pairs = Vec::new();
            skip_ws(chars, pos);
            if chars.get(*pos) == Some(&'}') {
                *pos += 1;
                return Ok(Json::Object(pairs));
            }
            loop {
                let key = match parse_json_value(chars, pos)? {
                    Json::Text(s) => s,
                    _ => return Err(FuncError::InvalidJson("object key must be a string".into())),
                };
                skip_ws(chars, pos);
                if chars.get(*pos) != Some(&':') {
                    return Err(FuncError::InvalidJson("expected ':' in object".into()));
                }
                *pos += 1;
                let value = parse_json_value(chars, pos)?;
                pairs.push((key, value));
                skip_ws(chars, pos);
                match chars.get(*pos) {
                    Some(',') => *pos += 1,
                    Some('}') => {
                        *pos += 1;
                        return Ok(Json::Object(pairs));
                    }
                    _ => return Err(FuncError::InvalidJson("expected ',' or '}'".into())),
                }
            }
        }
        Some('[') => {
            *pos += 1;
            let mut items = Vec::new();
            skip_ws(chars, pos);
            if chars.get(*pos) == Some(&']') {
                *pos += 1;
                return Ok(Json::Array(items));
            }
            loop {
                items.push(parse_json_value(chars, pos)?);
                skip_ws(chars, pos);
                match chars.get(*pos) {
                    Some(',') => *pos += 1,
                    Some(']') => {
                        *pos += 1;
                        return Ok(Json::Array(items));
                    }
                    _ => return Err(FuncError::InvalidJson("expected ',' or ']'".into())),
                }
            }
        }
        Some('"') => Ok(Json::Text(parse_json_string(chars, pos)?)),
        Some(_) => {
            let start = *pos;
            while *pos < chars.len()
                && !matches!(chars[*pos], ',' | ']' | '}' | ' ' | '\t' | '\n' | '\r')
            {
                *pos += 1;
            }
            let literal: String = chars[start..*pos].iter().collect();
            match literal.as_str() {
                "null" => Ok(Json::Null),
                "true" => Ok(Json::Bool(true)),
                "false" => Ok(Json::Bool(false)),
                _ => literal
                    .parse::<f64>()
                    .map(Json::Number)
                    .map_err(|_| FuncError::InvalidJson(format!("bad literal {}", literal))),
            }
        }
        None => Err(FuncError::InvalidJson("unexpected end of JSON".into())),
    }
}

fn parse_json_string(chars: &[char], pos: &mut usize) -> Result<String, FuncError> {
    if chars.get(*pos) != Some(&'"') {
        return Err(FuncError::InvalidJson("expected string".into()));
    }
    *pos += 1;
    let mut out = String::new();
    loop {
        match chars.get(*pos) {
            None => return Err(FuncError::InvalidJson("unterminated string".into())),
            Some('"') => {
                *pos += 1;
                return Ok(out);
            }
            Some('\\') => {
                *pos += 1;
                match chars.get(*pos) {
                    Some('"') => out.push('"'),
                    Some('\\') => out.push('\\'),
                    Some('/') => out.push('/'),
                    Some('n') => out.push('\n'),
                    Some('t') => out.push('\t'),
                    Some('r') => out.push('\r'),
                    Some('b') => out.push('\u{8}'),
                    Some('f') => out.push('\u{c}'),
                    Some('u') => {
                        let hex: String = chars
                            .get(*pos + 1..*pos + 5)
                            .map(|s| s.iter().collect())
                            .ok_or_else(|| FuncError::InvalidJson("bad \\u escape".into()))?;
                        let code = u32::from_str_radix(&hex, 16)
                            .map_err(|_| FuncError::InvalidJson("bad \\u escape".into()))?;
                        out.push(char::from_u32(code).unwrap_or('\u{fffd}'));
                        *pos += 4;
                    }
                    _ => return Err(FuncError::InvalidJson("bad escape".into())),
                }
                *pos += 1;
            }
            Some(ch) => {
                out.push(*ch);
                *pos += 1;
            }
        }
    }
}

fn substr_range(len: usize, start: i64, count: Option<i64>) -> (usize, usize) {
    // SQLite substr: 1-based; negative start counts from the end;
    // start 0 begins at the first char with the length reduced by one;
    // negative length returns the characters before start.
    let mut begin = start;
    let mut n = count.unwrap_or(len as i64);
    if begin < 0 {
        begin += len as i64 + 1;
        if begin < 1 {
            n += begin - 1;
            begin = 1;
        }
    } else if begin == 0 {
        begin = 1;
        n -= 1;
    }
    let begin0 = (begin - 1).max(0) as usize;
    if n < 0 {
        let from = (begin0 as i64 + n).max(0) as usize;
        (from.min(len), begin0.min(len))
    } else {
        let end0 = (begin0 as i64 + n).max(begin0 as i64) as usize;
        (begin0.min(len), end0.min(len))
    }
}

fn substr_value(value: &Value, start: i64, count: Option<i64>) -> Value {
    match value {
        Value::Text(text) => {
            let chars: Vec<char> = text.chars().collect();
            let (begin, end) = substr_range(chars.len(), start, count);
            Value::Text(chars[begin..end].iter().collect())
        }
        Value::Blob(bytes) => {
            let (begin, end) = substr_range(bytes.len(), start, count);
            Value::Blob(bytes[begin..end].to_vec())
        }
        other => substr_value(&Value::Text(other.to_text()), start, count),
    }
}

/// Evaluate a scalar function by (case-insensitive) name. NULL in →
/// NULL out for the strict functions; `coalesce`/`ifnull`/`nullif` and
/// `typeof` are the non-strict exceptions, matching SQLite.
pub fn eval_scalar(name: &str, args: &[Value]) -> Result<Value, FuncError> {
    let name = name.to_ascii_lowercase();
    match name.as_str() {
        "coalesce" => {
            arity(&name, args, 1, usize::MAX)?;
            // SQLite caps coalesce at 127 arguments in the parser; the
            // evaluator accepts any count the front-end produced.
            Ok(args.iter().find(|v| !v.is_null()).cloned().unwrap_or(Value::Null))
        }
        "ifnull" => {
            arity(&name, args, 2, 2)?;
            Ok(if args[0].is_null() {
                args[1].clone()
            } else {
                args[0].clone()
            })
        }
        "nullif" => {
            arity(&name, args, 2, 2)?;
            if values_equal(&args[0], &args[1]) {
                Ok(Value::Null)
            } else {
                Ok(args[0].clone())
            }
        }
        "typeof" => {
            arity(&name, args, 1, 1)?;
            Ok(Value::Text(args[0].type_name().to_string()))
        }
        "abs" => {
            arity(&name, args, 1, 1)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            match &args[0] {
                Value::Int(v) => Ok(match v.checked_abs() {
                    Some(a) => Value::Int(a),
                    None => Value::Real((*v as f64).abs()),
                }),
                other => Ok(Value::Real(other.as_f64().unwrap_or(0.0).abs())),
            }
        }
        "length" => {
            arity(&name, args, 1, 1)?;
            Ok(match &args[0] {
                Value::Null => Value::Null,
                Value::Blob(bytes) => Value::Int(bytes.len() as i64),
                Value::Text(text) => Value::Int(text.chars().count() as i64),
                other => Value::Int(other.to_text().chars().count() as i64),
            })
        }
        "lower" | "upper" => {
            arity(&name, args, 1, 1)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            let text = args[0].to_text();
            // SQLite folds ASCII only (no ICU), pinned here.
            Ok(Value::Text(if name == "lower" {
                text.to_ascii_lowercase()
            } else {
                text.to_ascii_uppercase()
            }))
        }
        "trim" | "ltrim" | "rtrim" => {
            arity(&name, args, 1, 2)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            let text = args[0].to_text();
            let trim_chars: Vec<char> = if args.len() == 2 {
                args[1].to_text().chars().collect()
            } else {
                vec![' ']
            };
            let trimmed = match name.as_str() {
                "trim" => text.trim_matches(|c| trim_chars.contains(&c)).to_string(),
                "ltrim" => text.trim_start_matches(|c| trim_chars.contains(&c)).to_string(),
                _ => text.trim_end_matches(|c| trim_chars.contains(&c)).to_string(),
            };
            Ok(Value::Text(trimmed))
        }
        "substr" | "substring" => {
            arity(&name, args, 2, 3)?;
            if any_null(args) {
                return Ok(Value::Null);
            }
            let start = args[1].as_f64().unwrap_or(0.0) as i64;
            let count = args.get(2).map(|v| v.as_f64().unwrap_or(0.0) as i64);
            Ok(substr_value(&args[0], start, count))
        }
        "replace" => {
            arity(&name, args, 3, 3)?;
            if any_null(args) {
                return Ok(Value::Null);
            }
            let from = args[1].to_text();
            if from.is_empty() {
                return Ok(args[0].clone());
            }
            Ok(Value::Text(args[0].to_text().replace(&from, &args[2].to_text())))
        }
        "instr" => {
            arity(&name, args, 2, 2)?;
            if any_null(args) {
                return Ok(Value::Null);
            }
            Ok(match (&args[0], &args[1]) {
                (Value::Blob(haystack), Value::Blob(needle)) => {
                    Value::Int(find_subslice(haystack, needle))
                }
                _ => {
                    let haystack: Vec<char> = args[0].to_text().chars().collect();
                    let needle: Vec<char> = args[1].to_text().chars().collect();
                    let mut found = 0i64;
                    if !needle.is_empty() && needle.len() <= haystack.len() {
                        for start in 0..=haystack.len() - needle.len() {
                            if haystack[start..start + needle.len()] == needle[..] {
                                found = start as i64 + 1;
                                break;
                            }
                        }
                    }
                    Value::Int(found)
                }
            })
        }
        "round" => {
            arity(&name, args, 1, 2)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            let digits = args
                .get(1)
                .map(|v| v.as_f64().unwrap_or(0.0) as i32)
                .unwrap_or(0);
            let factor = 10f64.powi(digits);
            let value = args[0].as_f64().unwrap_or(0.0) * factor;
            Ok(Value::Real(value.round() / factor))
        }
        "sign" => {
            arity(&name, args, 1, 1)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            let value = args[0].as_f64().unwrap_or(0.0);
            Ok(Value::Int(if value > 0.0 {
                1
            } else if value < 0.0 {
                -1
            } else {
                0
            }))
        }
        "unicode" => {
            arity(&name, args, 1, 1)?;
            match &args[0] {
                Value::Null => Ok(Value::Null),
                Value::Text(text) => Ok(match text.chars().next() {
                    Some(ch) => Value::Int(ch as i64),
                    None => Value::Null,
                }),
                other => Ok(match other.to_text().chars().next() {
                    Some(ch) => Value::Int(ch as i64),
                    None => Value::Null,
                }),
            }
        }
        "char" => {
            arity(&name, args, 0, usize::MAX)?;
            if any_null(args) {
                return Ok(Value::Null);
            }
            let mut out = String::new();
            for arg in args {
                let code = arg.as_f64().unwrap_or(0.0) as i64;
                out.push(
                    u32::try_from(code)
                        .ok()
                        .and_then(char::from_u32)
                        .unwrap_or('\u{fffd}'),
                );
            }
            Ok(Value::Text(out))
        }
        "hex" => {
            arity(&name, args, 1, 1)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            let bytes = match &args[0] {
                Value::Blob(b) => b.clone(),
                other => other.to_text().into_bytes(),
            };
            Ok(Value::Text(
                bytes.iter().map(|b| format!("{:02X}", b)).collect(),
            ))
        }
        "like" => {
            arity(&name, args, 2, 3)?;
            if args[0].is_null() || args[1].is_null() {
                return Ok(Value::Null);
            }
            let escape = match args.get(2) {
                Some(Value::Text(text)) => text.chars().next(),
                Some(_) => None,
                None => None,
            };
            Ok(Value::Int(u8::from(like_match(
                &args[0].to_text(),
                &args[1].to_text(),
                escape,
            )) as i64))
        }
        "glob" => {
            arity(&name, args, 2, 2)?;
            if any_null(args) {
                return Ok(Value::Null);
            }
            Ok(Value::Int(u8::from(glob_match(
                &args[0].to_text(),
                &args[1].to_text(),
            )) as i64))
        }
        "date" | "datetime" | "time" => {
            arity(&name, args, 1, 1)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            // SQLite form: date(julianday). House unix-ms conversion is
            // `datetime_from_unix_ms` for the service layer.
            let jd = args[0].as_f64().unwrap_or(0.0);
            let parts = datetime_from_unix_ms(unix_ms_from_julian_day(jd), 0);
            Ok(Value::Text(match name.as_str() {
                "date" => format!("{:04}-{:02}-{:02}", parts.year, parts.month, parts.day),
                "time" => format!("{:02}:{:02}:{:02}", parts.hour, parts.minute, parts.second),
                _ => format!(
                    "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
                    parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second
                ),
            }))
        }
        "julianday" => {
            arity(&name, args, 1, 1)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            Ok(Value::Real(julian_day_from_unix_ms(
                args[0].as_f64().unwrap_or(0.0) as i64,
            )))
        }
        "strftime" => {
            arity(&name, args, 2, 2)?;
            if any_null(args) {
                return Ok(Value::Null);
            }
            let jd = args[1].as_f64().unwrap_or(0.0);
            let unix_ms = unix_ms_from_julian_day(jd);
            let parts = datetime_from_unix_ms(unix_ms, 0);
            Ok(Value::Text(strftime_format(
                &args[0].to_text(),
                &parts,
                unix_ms,
            )))
        }
        "json_valid" => {
            arity(&name, args, 1, 1)?;
            if json_doc::is_jdoc(&args[0]) {
                return Ok(Value::Int(1));
            }
            let valid = match &args[0] {
                Value::Null => false,
                Value::Text(text) => Json::parse(text).is_ok(),
                Value::Blob(bytes) => {
                    Json::parse(&String::from_utf8_lossy(bytes)).is_ok()
                }
                _ => false,
            };
            Ok(Value::Int(u8::from(valid) as i64))
        }
        "json_type" => {
            arity(&name, args, 1, 2)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            if json_doc::is_jdoc(&args[0]) {
                let path = match args.get(1) {
                    Some(Value::Text(path)) => Some(path.as_str()),
                    _ => None,
                };
                return json_doc::json_type_sql(&args[0], path);
            }
            let doc = Json::parse(&args[0].to_text())?;
            let found = match args.get(1) {
                Some(Value::Text(path)) => doc.extract_path(path),
                _ => Some(&doc),
            };
            Ok(match found {
                Some(value) => Value::Text(value.type_name().to_string()),
                None => Value::Null,
            })
        }
        "json_extract" => {
            arity(&name, args, 2, usize::MAX)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            if json_doc::is_jdoc(&args[0]) {
                let paths: Vec<String> = args[1..].iter().map(|arg| arg.to_text()).collect();
                let refs: Vec<&str> = paths.iter().map(|path| path.as_str()).collect();
                return json_doc::json_extract_sql(&args[0], &refs);
            }
            let doc = Json::parse(&args[0].to_text())?;
            // Multiple paths return a JSON array in SQLite; the common
            // single-path form returns the value itself.
            let mut extracted = Vec::new();
            for path_arg in &args[1..] {
                extracted.push(
                    doc.extract_path(&path_arg.to_text())
                        .map(|v| v.clone())
                        .unwrap_or(Json::Null),
                );
            }
            if extracted.len() == 1 {
                Ok(extracted[0].to_value())
            } else {
                Ok(Value::Text(Json::Array(extracted).serialize()))
            }
        }
        "json_object" => {
            if args.len() % 2 != 0 {
                return Err(FuncError::WrongArity {
                    name,
                    expected: "an even number of key/value arguments".to_string(),
                });
            }
            if args.iter().any(json_doc::is_jdoc) {
                let mut pairs = Vec::new();
                for pair in args.chunks(2) {
                    pairs.push((pair[0].to_text(), pair[1].clone()));
                }
                return json_doc::json_object_sql(&pairs);
            }
            let mut pairs = Vec::new();
            for pair in args.chunks(2) {
                pairs.push((
                    pair[0].to_text(),
                    json_from_value(&pair[1]),
                ));
            }
            Ok(Value::Text(Json::Object(pairs).serialize()))
        }
        "json_array" => {
            arity(&name, args, 0, usize::MAX)?;
            if args.iter().any(json_doc::is_jdoc) {
                return json_doc::json_array_sql(args);
            }
            let items = args.iter().map(json_from_value).collect();
            Ok(Value::Text(Json::Array(items).serialize()))
        }
        "json_array_length" => {
            arity(&name, args, 1, 2)?;
            if args.iter().any(|value| value.is_null()) {
                return Ok(Value::Null);
            }
            let path = args.get(1).map(|value| value.to_text());
            json_doc::json_array_length_sql(&args[0], path.as_deref())
        }
        "json_insert" | "json_replace" | "json_set" => {
            arity(&name, args, 1, usize::MAX)?;
            if (args.len() - 1) % 2 != 0 {
                return Err(FuncError::WrongArity {
                    name,
                    expected: "an odd number of arguments".to_string(),
                });
            }
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            let mut pairs = Vec::with_capacity((args.len() - 1) / 2);
            for pair in args[1..].chunks(2) {
                // SQLite ignores a NULL path argument rather than making the
                // whole result NULL; a NULL value writes JSON null.
                if pair[0].is_null() {
                    continue;
                }
                pairs.push((pair[0].to_text(), pair[1].clone()));
            }
            match name.as_str() {
                "json_insert" => json_doc::json_insert_sql(&args[0], &pairs),
                "json_replace" => json_doc::json_replace_sql(&args[0], &pairs),
                _ => json_doc::json_set_sql(&args[0], &pairs),
            }
        }
        "json_remove" => {
            arity(&name, args, 1, usize::MAX)?;
            if args[0].is_null() {
                return Ok(Value::Null);
            }
            let paths: Vec<Option<String>> = args[1..]
                .iter()
                .map(|arg| if arg.is_null() { None } else { Some(arg.to_text()) })
                .collect();
            json_doc::json_remove_sql(&args[0], &paths)
        }
        "json_patch" => {
            arity(&name, args, 2, 2)?;
            if args[0].is_null() || args[1].is_null() {
                return Ok(Value::Null);
            }
            json_doc::json_patch_sql(&args[0], &args[1])
        }
        _ => Err(FuncError::UnknownFunction(name)),
    }
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> i64 {
    if needle.is_empty() || needle.len() > haystack.len() {
        return 0;
    }
    for start in 0..=haystack.len() - needle.len() {
        if &haystack[start..start + needle.len()] == needle {
            return start as i64 + 1;
        }
    }
    0
}

fn json_from_value(value: &Value) -> Json {
    match value {
        Value::Null => Json::Null,
        Value::Int(v) => Json::Number(*v as f64),
        Value::Real(v) => Json::Number(*v),
        Value::Text(text) => match Json::parse(text) {
            // SQLite stores text that parses as JSON as-is only for
            // json() subtype values; our values carry no subtype, so
            // text stays a JSON string.
            _ => Json::Text(text.clone()),
        },
        Value::Blob(bytes) => Json::Text(String::from_utf8_lossy(bytes).into_owned()),
    }
}

/// `count` aggregate over a group: non-NULL values, or every row when
/// `star` (COUNT(*)) — the caller passes the row count separately then.
pub fn aggregate_count(values: &[Value]) -> Value {
    Value::Int(values.iter().filter(|v| !v.is_null()).count() as i64)
}

/// `sum`: INTEGER when every non-null input is integer, REAL once any
/// REAL (or text cast) appears, NULL over no non-null rows.
pub fn aggregate_sum(values: &[Value]) -> Value {
    let present: Vec<&Value> = values.iter().filter(|v| !v.is_null()).collect();
    if present.is_empty() {
        return Value::Null;
    }
    if present.iter().all(|v| matches!(v, Value::Int(_))) {
        let mut int_sum: i64 = 0;
        let mut overflow = false;
        for value in &present {
            if let Value::Int(v) = value {
                match int_sum.checked_add(*v) {
                    Some(next) => int_sum = next,
                    None => overflow = true,
                }
            }
        }
        if !overflow {
            return Value::Int(int_sum);
        }
    }
    Value::Real(
        present
            .iter()
            .map(|v| v.as_f64().unwrap_or(0.0))
            .sum(),
    )
}

/// `total`: like `sum` but always REAL and 0.0 over no rows.
pub fn aggregate_total(values: &[Value]) -> Value {
    let total: f64 = values
        .iter()
        .filter(|v| !v.is_null())
        .map(|v| v.as_f64().unwrap_or(0.0))
        .sum();
    Value::Real(total)
}

/// `avg`: REAL mean of non-null rows, NULL over none.
pub fn aggregate_avg(values: &[Value]) -> Value {
    let present: Vec<&Value> = values.iter().filter(|v| !v.is_null()).collect();
    if present.is_empty() {
        return Value::Null;
    }
    let sum: f64 = present.iter().map(|v| v.as_f64().unwrap_or(0.0)).sum();
    Value::Real(sum / present.len() as f64)
}

/// `min`: smallest non-null value by SQLite ordering, NULL over none.
pub fn aggregate_min(values: &[Value]) -> Value {
    values
        .iter()
        .filter(|v| !v.is_null())
        .min_by(|a, b| cmp_values(a, b))
        .cloned()
        .unwrap_or(Value::Null)
}

/// `max`: largest non-null value by SQLite ordering, NULL over none.
pub fn aggregate_max(values: &[Value]) -> Value {
    values
        .iter()
        .filter(|v| !v.is_null())
        .max_by(|a, b| cmp_values(a, b))
        .cloned()
        .unwrap_or(Value::Null)
}

/// `group_concat`: text-concatenated non-null values, NULL over none.
pub fn aggregate_group_concat(values: &[Value], separator: &str) -> Value {
    let parts: Vec<String> = values
        .iter()
        .filter(|v| !v.is_null())
        .map(|v| v.to_text())
        .collect();
    if parts.is_empty() {
        Value::Null
    } else {
        Value::Text(parts.join(separator))
    }
}

/// Evaluate a named aggregate over a group's values. `count` counts
/// non-nulls; the caller handles COUNT(*) with the row count directly.
pub fn eval_aggregate(name: &str, values: &[Value]) -> Result<Value, FuncError> {
    match name.to_ascii_lowercase().as_str() {
        "count" => Ok(aggregate_count(values)),
        "sum" => Ok(aggregate_sum(values)),
        "total" => Ok(aggregate_total(values)),
        "avg" => Ok(aggregate_avg(values)),
        "min" => Ok(aggregate_min(values)),
        "max" => Ok(aggregate_max(values)),
        "group_concat" => Ok(aggregate_group_concat(values, ",")),
        other => Err(FuncError::UnknownFunction(other.to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(text: &str) -> Value {
        Value::Text(text.to_string())
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-functions");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn coalesce_ifnull_nullif_and_typeof() {
        assert_eq!(
            eval_scalar("coalesce", &[Value::Null, Value::Null, Value::Int(3)]).unwrap(),
            Value::Int(3)
        );
        assert_eq!(eval_scalar("coalesce", &[Value::Null]).unwrap(), Value::Null);
        assert_eq!(
            eval_scalar("ifnull", &[Value::Null, t("x")]).unwrap(),
            t("x")
        );
        assert_eq!(
            eval_scalar("nullif", &[Value::Int(1), Value::Int(1)]).unwrap(),
            Value::Null
        );
        assert_eq!(
            eval_scalar("nullif", &[Value::Int(1), Value::Int(2)]).unwrap(),
            Value::Int(1)
        );
        assert_eq!(eval_scalar("typeof", &[Value::Real(1.5)]).unwrap(), t("real"));
        assert_eq!(eval_scalar("typeof", &[Value::Null]).unwrap(), t("null"));
        assert_eq!(eval_scalar("abs", &[Value::Null]).unwrap(), Value::Null);
    }

    #[test]
    fn text_functions_match_sqlite_shapes() {
        assert_eq!(eval_scalar("length", &[t("héllo")]).unwrap(), Value::Int(5));
        assert_eq!(
            eval_scalar("length", &[Value::Blob(vec![0, 0, 0])]).unwrap(),
            Value::Int(3)
        );
        assert_eq!(
            eval_scalar("lower", &[t("AbCÉ")]).unwrap(),
            t("abcÉ"),
            "SQLite lower() folds ASCII only"
        );
        assert_eq!(eval_scalar("upper", &[t("aBc")]).unwrap(), t("ABC"));
        assert_eq!(eval_scalar("trim", &[t("  x  ")]).unwrap(), t("x"));
        assert_eq!(
            eval_scalar("trim", &[t("xxhixx"), t("x")]).unwrap(),
            t("hi")
        );
        assert_eq!(
            eval_scalar("replace", &[t("aabaa"), t("a"), t("o")]).unwrap(),
            t("ooboo")
        );
        assert_eq!(
            eval_scalar("replace", &[t("abc"), t(""), t("x")]).unwrap(),
            t("abc")
        );
        assert_eq!(
            eval_scalar("instr", &[t("hello"), t("l")]).unwrap(),
            Value::Int(3)
        );
        assert_eq!(
            eval_scalar("instr", &[t("hello"), t("z")]).unwrap(),
            Value::Int(0)
        );
        assert_eq!(
            eval_scalar("hex", &[t("AB")]).unwrap(),
            t("4142")
        );
        assert_eq!(
            eval_scalar("unicode", &[t("A")]).unwrap(),
            Value::Int(65)
        );
        assert_eq!(
            eval_scalar("char", &[Value::Int(72), Value::Int(105)]).unwrap(),
            t("Hi")
        );
    }

    #[test]
    fn substr_follows_sqlite_index_rules() {
        let sub = |s: &str, start: i64, len: Option<i64>| {
            let args: Vec<Value> = match len {
                Some(n) => vec![t(s), Value::Int(start), Value::Int(n)],
                None => vec![t(s), Value::Int(start)],
            };
            eval_scalar("substr", &args).unwrap()
        };
        assert_eq!(sub("abcdef", 1, Some(3)), t("abc"));
        assert_eq!(sub("abcdef", 2, None), t("bcdef"));
        assert_eq!(sub("abcdef", -2, None), t("ef"));
        assert_eq!(sub("abcdef", 4, Some(-2)), t("bc"));
        assert_eq!(sub("abcdef", 0, Some(3)), t("ab"));
        assert_eq!(sub("abcdef", 9, Some(2)), t(""));
        assert_eq!(sub("abcdef", -9, Some(3)), t(""));
    }

    #[test]
    fn numeric_functions_and_rounding() {
        assert_eq!(eval_scalar("abs", &[Value::Int(-7)]).unwrap(), Value::Int(7));
        assert_eq!(
            eval_scalar("abs", &[Value::Real(-2.5)]).unwrap(),
            Value::Real(2.5)
        );
        assert_eq!(
            eval_scalar("round", &[Value::Real(2.5)]).unwrap(),
            Value::Real(3.0)
        );
        assert_eq!(
            eval_scalar("round", &[Value::Real(123.456), Value::Int(2)]).unwrap(),
            Value::Real(123.46)
        );
        assert_eq!(eval_scalar("sign", &[Value::Int(-9)]).unwrap(), Value::Int(-1));
        assert_eq!(eval_scalar("sign", &[Value::Int(0)]).unwrap(), Value::Int(0));
    }

    #[test]
    fn like_and_glob_matchers() {
        assert!(like_match("h%o", "Hello", None));
        assert!(like_match("%ell%", "hello", None));
        assert!(like_match("h_llo", "hello", None));
        assert!(!like_match("h_llo", "hllo", None));
        assert!(like_match("100!%", "100%", Some('!')));
        assert!(!like_match("HELLO", "hello2", None));
        assert!(glob_match("*.rs", "lib.rs"));
        assert!(!glob_match("*.rs", "lib.RS"));
        assert!(glob_match("file[0-9].txt", "file7.txt"));
        assert!(!glob_match("file[^0-9].txt", "file7.txt"));
        assert!(glob_match("file[^0-9].txt", "filex.txt"));
        assert!(glob_match("a?c", "abc"));
        assert_eq!(
            eval_scalar("like", &[t("a%"), t("ABC")]).unwrap(),
            Value::Int(1)
        );
        assert_eq!(
            eval_scalar("glob", &[t("a*"), t("ABC")]).unwrap(),
            Value::Int(0), // GLOB is case-sensitive, unlike LIKE
        );
        assert_eq!(
            eval_scalar("glob", &[t("A*"), t("ABC")]).unwrap(),
            Value::Int(1)
        );
    }

    #[test]
    fn cast_prefix_rules() {
        assert_eq!(cast_value(&t("42abc"), "INTEGER").unwrap(), Value::Int(42));
        assert_eq!(cast_value(&t("abc"), "INTEGER").unwrap(), Value::Int(0));
        assert_eq!(cast_value(&t("  -12.9x"), "INTEGER").unwrap(), Value::Int(-12));
        assert_eq!(cast_value(&Value::Real(7.99), "INTEGER").unwrap(), Value::Int(7));
        assert_eq!(
            cast_value(&t("2.5e2junk"), "REAL").unwrap(),
            Value::Real(250.0)
        );
        assert_eq!(cast_value(&Value::Int(5), "TEXT").unwrap(), t("5"));
        assert_eq!(
            cast_value(&t("AB"), "BLOB").unwrap(),
            Value::Blob(vec![b'A', b'B'])
        );
        assert_eq!(cast_value(&Value::Null, "INTEGER").unwrap(), Value::Null);
        assert_eq!(cast_value(&Value::Real(3.0), "NUMERIC").unwrap(), Value::Int(3));
        assert_eq!(
            cast_value(&t("x"), "WIDGET").unwrap_err().code(),
            "FUNC_TYPE_MISMATCH"
        );
    }

    #[test]
    fn aggregates_empty_set_rules() {
        let empty: Vec<Value> = vec![];
        assert_eq!(aggregate_count(&empty), Value::Int(0));
        assert_eq!(aggregate_sum(&empty), Value::Null);
        assert_eq!(aggregate_total(&empty), Value::Real(0.0));
        assert_eq!(aggregate_avg(&empty), Value::Null);
        assert_eq!(aggregate_min(&empty), Value::Null);
        assert_eq!(aggregate_group_concat(&empty, ","), Value::Null);

        let ints = vec![Value::Int(1), Value::Null, Value::Int(2), Value::Int(3)];
        assert_eq!(aggregate_count(&ints), Value::Int(3));
        assert_eq!(aggregate_sum(&ints), Value::Int(6));
        assert_eq!(aggregate_avg(&ints), Value::Real(2.0));
        assert_eq!(aggregate_max(&ints), Value::Int(3));

        let mixed = vec![Value::Int(1), Value::Real(0.5)];
        assert_eq!(aggregate_sum(&mixed), Value::Real(1.5));
        assert_eq!(
            aggregate_group_concat(&[t("a"), Value::Null, t("b")], "-"),
            t("a-b")
        );
        assert_eq!(
            eval_aggregate("median", &ints).unwrap_err().code(),
            "FUNC_UNKNOWN_FUNCTION"
        );
    }

    #[test]
    fn date_parts_and_strftime_from_unix_ms() {
        // 1700000000000 = 2023-11-14 22:13:20 UTC.
        let parts = datetime_from_unix_ms(1_700_000_000_000, 0);
        assert_eq!(
            parts,
            DateTimeParts {
                year: 2023,
                month: 11,
                day: 14,
                hour: 22,
                minute: 13,
                second: 20,
                millis: 0,
            }
        );
        assert_eq!(parts.yearday(), 318);
        assert_eq!(
            strftime_format("%Y-%m-%d %H:%M:%S", &parts, 1_700_000_000_000),
            "2023-11-14 22:13:20"
        );
        // House offset: +60 minutes crosses midnight.
        let shifted = datetime_from_unix_ms(1_700_000_000_000, 60);
        assert_eq!((shifted.day, shifted.hour), (14, 23));
        let shifted2 = datetime_from_unix_ms(1_700_000_000_000, 120);
        assert_eq!((shifted2.day, shifted2.hour), (15, 0));

        let epoch = datetime_from_unix_ms(0, 0);
        assert_eq!((epoch.year, epoch.month, epoch.day), (1970, 1, 1));
        let before = datetime_from_unix_ms(-1, 0);
        assert_eq!(
            (before.year, before.month, before.day, before.hour, before.second),
            (1969, 12, 31, 23, 59)
        );
        // Julian-day round trip through the SQLite date() form.
        assert_eq!(
            eval_scalar("date", &[Value::Real(2_440_587.5)]).unwrap(),
            t("1970-01-01")
        );
        assert_eq!(
            eval_scalar("strftime", &[t("%Y-%m-%d"), Value::Real(2_440_587.5)]).unwrap(),
            t("1970-01-01")
        );
        assert!((julian_day_from_unix_ms(0) - 2_440_587.5).abs() < 1e-9);
    }

    #[test]
    fn json1_subset_parse_extract_build() {
        let doc = r#"{"a":{"b":[10,20,{"c":"x"}]},"flag":true,"nothing":null}"#;
        assert_eq!(eval_scalar("json_valid", &[t(doc)]).unwrap(), Value::Int(1));
        assert_eq!(eval_scalar("json_valid", &[t("{nope")]).unwrap(), Value::Int(0));
        assert_eq!(eval_scalar("json_valid", &[Value::Null]).unwrap(), Value::Int(0));
        assert_eq!(
            eval_scalar("json_extract", &[t(doc), t("$.a.b[2].c")]).unwrap(),
            t("x")
        );
        assert_eq!(
            eval_scalar("json_extract", &[t(doc), t("$.a.b[1]")]).unwrap(),
            Value::Int(20)
        );
        assert_eq!(
            eval_scalar("json_extract", &[t(doc), t("$.missing.deep")]).unwrap(),
            Value::Null
        );
        assert_eq!(
            eval_scalar("json_type", &[t(doc), t("$.flag")]).unwrap(),
            t("true")
        );
        assert_eq!(
            eval_scalar("json_type", &[t(doc)]).unwrap(),
            t("object")
        );
        assert_eq!(
            eval_scalar("json_object", &[t("k"), Value::Int(1), t("s"), t("v")]).unwrap(),
            t(r#"{"k":1,"s":"v"}"#)
        );
        assert_eq!(
            eval_scalar("json_array", &[Value::Int(1), t("two"), Value::Null]).unwrap(),
            t(r#"[1,"two",null]"#)
        );
        let parsed = Json::parse(doc).unwrap();
        assert_eq!(parsed.serialize(), doc.replace(" ", ""));
        assert!(matches!(
            eval_scalar("json_extract", &[t("{broken"), t("$")]),
            Err(FuncError::InvalidJson(_))
        ));
    }

    #[test]
    fn unknown_and_arity_errors_carry_codes() {
        assert_eq!(
            eval_scalar("median", &[Value::Int(1)]).unwrap_err().code(),
            "FUNC_UNKNOWN_FUNCTION"
        );
        assert_eq!(
            eval_scalar("abs", &[Value::Int(1), Value::Int(2)])
                .unwrap_err()
                .code(),
            "FUNC_WRONG_ARITY"
        );
        assert_eq!(
            eval_scalar("substr", &[t("x")]).unwrap_err().code(),
            "FUNC_WRONG_ARITY"
        );
    }

}
