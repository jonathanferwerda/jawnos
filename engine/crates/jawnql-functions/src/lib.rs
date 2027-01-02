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
//! * **Date/time** evaluates the SQLite `date`/`time`/`datetime`/
//!   `julianday`/`strftime` functions: time strings (`now`,
//!   `YYYY-MM-DD HH:MM:SS`, `YYYY-MM-DD`, `HH:MM`, fractional seconds and
//!   zone suffix), Julian-day numbers and the `unixepoch` modifier, and the
//!   modifier chain (`localtime`/`utc`, `+N/-N days|hours|minutes|seconds|
//!   months|years`, `start of day|month|year`, `weekday N`), with SQLite
//!   NULL propagation. `datetime_from_unix_ms` still converts stored
//!   Unix-epoch milliseconds with an explicit UTC offset; `localtime` uses
//!   the house default Eastern zone (`clock_timezone`), never the host zone.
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
    /// TEXT whose bytes are not valid UTF-8 (SQLite keeps TEXT as bytes):
    /// carried byte-exact with TEXT storage class so typeof/rank/compare and
    /// text functions match SQLite (job 00001272).
    RawText(Vec<u8>),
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
            Value::Text(_) | Value::RawText(_) => "text",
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
            Value::Text(_) | Value::RawText(_) | Value::Blob(_) => match cast_value(self, "REAL") {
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
            Value::RawText(bytes) => String::from_utf8_lossy(bytes).into_owned(),
            Value::Blob(bytes) => String::from_utf8_lossy(bytes).into_owned(),
        }
    }

    /// Three-valued truth: NULL → None, numeric nonzero → Some(true).
    pub fn truthy(&self) -> Option<bool> {
        match self {
            Value::Null => None,
            Value::Int(v) => Some(*v != 0),
            Value::Real(v) => Some(*v != 0.0),
            Value::Text(_) | Value::RawText(_) | Value::Blob(_) => match cast_value(self, "INTEGER") {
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
        Value::Text(_) | Value::RawText(_) => 2,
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
        (Value::Text(x), Value::RawText(y)) => x.as_bytes().cmp(y.as_slice()),
        (Value::RawText(x), Value::Text(y)) => x.as_slice().cmp(y.as_bytes()),
        (Value::RawText(x), Value::RawText(y)) => x.cmp(y),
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

/// SQLite column affinity: how a column's declared type converts operands
/// before a comparison (job 00001158).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Affinity {
    /// BLOB affinity or no declared type: no conversion.
    Blob,
    /// TEXT affinity: numbers are compared as text.
    Text,
    /// INTEGER affinity.
    Integer,
    /// REAL affinity.
    Real,
    /// NUMERIC affinity.
    Numeric,
}

/// Derive SQLite column affinity from a declared column type, in SQLite's
/// rule order: `INT` -> INTEGER; `CHAR`/`CLOB`/`TEXT` -> TEXT; `BLOB` or no
/// type -> BLOB; `REAL`/`FLOA`/`DOUB` -> REAL; anything else -> NUMERIC.
pub fn affinity_from_declared(declared: &str) -> Affinity {
    let ty = declared.trim().to_ascii_uppercase();
    if ty.is_empty() {
        return Affinity::Blob;
    }
    if ty.contains("INT") {
        Affinity::Integer
    } else if ty.contains("CHAR") || ty.contains("CLOB") || ty.contains("TEXT") {
        Affinity::Text
    } else if ty.contains("BLOB") {
        Affinity::Blob
    } else if ty.contains("REAL") || ty.contains("FLOA") || ty.contains("DOUB") {
        Affinity::Real
    } else {
        Affinity::Numeric
    }
}

fn parse_sqlite_number(text: &str) -> Option<Value> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(int) = trimmed.parse::<i64>() {
        return Some(Value::Int(int));
    }
    if let Ok(real) = trimmed.parse::<f64>() {
        if real.is_finite() {
            return Some(Value::Real(real));
        }
    }
    None
}

/// Apply a column affinity to an operand the way SQLite does before a
/// comparison: TEXT turns numbers into their text form; INTEGER/REAL/NUMERIC
/// turn a well-formed numeric text into a number and leave other text alone;
/// BLOB changes nothing.
pub fn apply_affinity(affinity: Affinity, value: &Value) -> Value {
    if value.is_null() {
        return Value::Null;
    }
    match affinity {
        Affinity::Blob => value.clone(),
        Affinity::Text => match value {
            Value::Int(_) | Value::Real(_) => Value::Text(value.to_text()),
            other => other.clone(),
        },
        Affinity::Integer | Affinity::Real | Affinity::Numeric => match value {
            Value::Text(text) => parse_sqlite_number(text).unwrap_or_else(|| value.clone()),
            Value::RawText(bytes) => {
                parse_sqlite_number(&String::from_utf8_lossy(bytes)).unwrap_or_else(|| value.clone())
            }
            other => other.clone(),
        },
    }
}

/// Fold a value for `COLLATE NOCASE`: SQLite's NOCASE collation folds the
/// ASCII letters A-Z only, so TEXT is ASCII-lowercased and every other storage
/// class is unchanged. A comparison or ORDER BY key that is COLLATE NOCASE
/// folds both operands and compares the folded values (exercised by job
/// 00001283: `name = 'testing' collate nocase`).
pub fn nocase_fold(value: &Value) -> Value {
    match value {
        Value::Text(text) => Value::Text(
            text.chars()
                .map(|c| c.to_ascii_lowercase())
                .collect(),
        ),
        Value::RawText(bytes) => Value::RawText(
            bytes.iter().map(|b| b.to_ascii_lowercase()).collect(),
        ),
        other => other.clone(),
    }
}

/// Compare two values under SQLite's comparison affinity rules: an operand
/// with INTEGER/REAL/NUMERIC affinity gives the other (TEXT/BLOB/no affinity)
/// operand numeric affinity; a TEXT-affinity operand gives a no-affinity
/// operand TEXT affinity. Without affinities this is [`cmp_values`].
pub fn compare_affine(
    a: &Value,
    b: &Value,
    a_affinity: Option<Affinity>,
    b_affinity: Option<Affinity>,
) -> Ordering {
    let a_aff = a_affinity.unwrap_or(Affinity::Blob);
    let b_aff = b_affinity.unwrap_or(Affinity::Blob);
    let numeric = |affinity: Affinity| {
        matches!(affinity, Affinity::Integer | Affinity::Real | Affinity::Numeric)
    };
    let (av, bv) = if numeric(a_aff) && matches!(b_aff, Affinity::Text | Affinity::Blob) {
        (a.clone(), apply_affinity(Affinity::Numeric, b))
    } else if numeric(b_aff) && matches!(a_aff, Affinity::Text | Affinity::Blob) {
        (apply_affinity(Affinity::Numeric, a), b.clone())
    } else if a_aff == Affinity::Text && b_aff == Affinity::Blob {
        (a.clone(), apply_affinity(Affinity::Text, b))
    } else if b_aff == Affinity::Text && a_aff == Affinity::Blob {
        (apply_affinity(Affinity::Text, a), b.clone())
    } else {
        (a.clone(), b.clone())
    };
    cmp_values(&av, &bv)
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
                Value::RawText(bytes) => numeric_prefix(&String::from_utf8_lossy(bytes))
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
                Value::RawText(bytes) => numeric_prefix(&String::from_utf8_lossy(bytes))
                    .parse::<f64>()
                    .unwrap_or(0.0),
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
        | "NATIVE CHARACTER" | "NVARCHAR" => Ok(match value {
            // SQLite CAST keeps the bytes: valid UTF-8 stays Text, any other
            // byte string (a BLOB or RawText) becomes byte-exact TEXT (job
            // 00001272).
            Value::Text(text) => Value::Text(text.clone()),
            Value::RawText(bytes) => Value::RawText(bytes.clone()),
            Value::Blob(bytes) => match String::from_utf8(bytes.clone()) {
                Ok(text) => Value::Text(text),
                Err(_) => Value::RawText(bytes.clone()),
            },
            other => Value::Text(other.to_text()),
        }),
        "BLOB" | "CLOB" => Ok(match value {
            Value::Text(text) => Value::Blob(text.as_bytes().to_vec()),
            Value::RawText(bytes) => Value::Blob(bytes.clone()),
            Value::Blob(bytes) => Value::Blob(bytes.clone()),
            other => Value::Blob(other.to_text().into_bytes()),
        }),
        _ => Err(FuncError::TypeMismatch(format!(
            "unknown CAST target type {}",
            type_name
        ))),
    }
}

/// SQLite's LIMIT for a LIKE/GLOB pattern: a longer pattern is refused with
/// "LIKE or GLOB pattern too complex" instead of being matched (job 00001283).
pub const MAX_LIKE_PATTERN_BYTES: usize = 50000;

/// ASCII case-insensitive LIKE matcher (`%` any run, `_` one char).
/// `escape` (when Some) quotes the next pattern char literally. The match runs
/// as an O(pattern * text) dynamic program over the pattern's tokens rather
/// than a backtracking recursion, so a pattern full of `%` cannot blow the
/// stack or take exponential time (job 00001283). A trailing escape character
/// (with no following pattern char) matches nothing, as in SQLite.
pub fn like_match(pattern: &str, text: &str, escape: Option<char>) -> bool {
    enum Tok {
        Lit(char),
        Any,
        Run,
    }
    let pat: Vec<char> = pattern.chars().collect();
    let txt: Vec<char> = text.chars().collect();
    let mut toks: Vec<Tok> = Vec::with_capacity(pat.len());
    let mut i = 0usize;
    while i < pat.len() {
        let pc = pat[i];
        if Some(pc) == escape {
            match pat.get(i + 1) {
                Some(&next) => {
                    toks.push(Tok::Lit(next));
                    i += 2;
                }
                // SQLite: an escape character with nothing to escape never
                // matches any text.
                None => return false,
            }
        } else if pc == '%' {
            // Collapse runs of %.
            if !matches!(toks.last(), Some(Tok::Run)) {
                toks.push(Tok::Run);
            }
            i += 1;
        } else if pc == '_' {
            toks.push(Tok::Any);
            i += 1;
        } else {
            toks.push(Tok::Lit(pc));
            i += 1;
        }
    }
    let n = txt.len();
    // reachable[t] = the tokens so far consume exactly the first t chars.
    let mut cur = vec![false; n + 1];
    cur[0] = true;
    let mut next = vec![false; n + 1];
    for tok in &toks {
        next.iter_mut().for_each(|v| *v = false);
        match tok {
            Tok::Lit(c) => {
                for t in 0..n {
                    if cur[t] && ascii_eq(*c, txt[t]) {
                        next[t + 1] = true;
                    }
                }
            }
            Tok::Any => {
                for t in 0..n {
                    if cur[t] {
                        next[t + 1] = true;
                    }
                }
            }
            Tok::Run => {
                // % consumes any run, including the empty one.
                let mut seen = false;
                for t in 0..=n {
                    if cur[t] {
                        seen = true;
                    }
                    if seen {
                        next[t] = true;
                    }
                }
            }
        }
        std::mem::swap(&mut cur, &mut next);
    }
    cur[n]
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

/// House local-time offset in minutes east of UTC for a Unix-ms instant:
/// the default `clock_timezone` Eastern zone (America/New_York/Toronto,
/// US daylight saving from 2007: second Sunday in March 02:00 local to
/// first Sunday in November 02:00 local). Nothing here reads the host zone.
pub fn house_offset_minutes(unix_ms_utc: i64) -> i64 {
    let year = datetime_from_unix_ms(unix_ms_utc, 0).year;
    let start = days_from_civil(year, 3, nth_sunday(year, 3, 2)) * 86_400_000 + 7 * 3_600_000;
    let end = days_from_civil(year, 11, nth_sunday(year, 11, 1)) * 86_400_000 + 6 * 3_600_000;
    if unix_ms_utc >= start && unix_ms_utc < end {
        -240
    } else {
        -300
    }
}

fn nth_sunday(year: i64, month: u32, n: u32) -> u32 {
    let first = days_from_civil(year, month, 1);
    let weekday = (first + 4).rem_euclid(7) as u32; // 1970-01-01 was Thursday (4)
    let first_sunday = 1 + (7 - weekday) % 7;
    first_sunday + (n - 1) * 7
}

fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400) as u64;
    let mp = if month > 2 { month - 3 } else { month + 9 } as u64;
    let doy = (153 * mp + 2) / 5 + day as u64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe as i64 - 719_468
}

fn days_in_month(year: i64, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap(year) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

fn system_now_unix_ms() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(duration) => duration.as_millis() as i64,
        Err(error) => -(error.duration().as_millis() as i64),
    }
}

fn parse_two_digits(bytes: &[u8], i: &mut usize) -> Option<u32> {
    if *i + 2 > bytes.len() {
        return None;
    }
    let hi = bytes[*i];
    let lo = bytes[*i + 1];
    if !hi.is_ascii_digit() || !lo.is_ascii_digit() {
        return None;
    }
    *i += 2;
    Some(((hi - b'0') as u32) * 10 + (lo - b'0') as u32)
}

/// Parse the SQLite time-string forms: 'now', 'YYYY-MM-DD HH:MM:SS',
/// 'YYYY-MM-DDTHH:MM', 'YYYY-MM-DD', 'HH:MM[:SS]', optional fractional
/// seconds and a 'Z' or '+HH:MM'/'-HH:MM' zone suffix. A time-only string
/// defaults to 2000-01-01 like SQLite. Returns Unix-epoch milliseconds or
/// None for an unrecognized value.
pub fn parse_time_string(text: &str) -> Option<i64> {
    let text = text.trim();
    if text.eq_ignore_ascii_case("now") {
        return Some(system_now_unix_ms());
    }
    let bytes = text.as_bytes();
    let len = bytes.len();
    if len == 0 {
        return None;
    }
    let mut i = 0usize;
    let mut year: i64 = 2000;
    let mut month: u32 = 1;
    let mut day: u32 = 1;
    let mut has_date = false;
    if len >= 10 && bytes[4] == b'-' && bytes[7] == b'-' {
        let mut j = 0usize;
        let mut parsed_year = 0i64;
        for _ in 0..4 {
            if j >= len || !bytes[j].is_ascii_digit() {
                return None;
            }
            parsed_year = parsed_year * 10 + (bytes[j] - b'0') as i64;
            j += 1;
        }
        j += 1; // '-'
        let parsed_month = parse_two_digits(bytes, &mut j)?;
        if j >= len || bytes[j] != b'-' {
            return None;
        }
        j += 1;
        let parsed_day = parse_two_digits(bytes, &mut j)?;
        if parsed_month == 0
            || parsed_month > 12
            || parsed_day == 0
            || parsed_day > days_in_month(parsed_year, parsed_month)
        {
            return None;
        }
        year = parsed_year;
        month = parsed_month;
        day = parsed_day;
        has_date = true;
        i = j;
    }
    let mut hour = 0u32;
    let mut minute = 0u32;
    let mut second = 0u32;
    let mut millis = 0u32;
    let mut tz_minutes = 0i64;
    if i < len {
        if has_date {
            if bytes[i] != b' ' && bytes[i] != b'T' && bytes[i] != b't' {
                return None;
            }
            i += 1;
        }
        if i + 5 > len || bytes[i + 2] != b':' {
            return None;
        }
        hour = parse_two_digits(bytes, &mut i)?;
        i += 1; // ':'
        minute = parse_two_digits(bytes, &mut i)?;
        if hour > 23 || minute > 59 {
            return None;
        }
        if i < len && bytes[i] == b':' {
            i += 1;
            second = parse_two_digits(bytes, &mut i)?;
            if second > 59 {
                return None;
            }
            if i < len && bytes[i] == b'.' {
                i += 1;
                let start = i;
                while i < len && bytes[i].is_ascii_digit() {
                    i += 1;
                }
                if i == start {
                    return None;
                }
                let mut value = 0u32;
                let mut scale = 100u32;
                for (position, ch) in text[start..i].chars().enumerate() {
                    if position < 3 {
                        value += (ch as u8 - b'0') as u32 * scale;
                        scale /= 10;
                    }
                }
                millis = value;
            }
        }
        if i < len {
            match bytes[i] {
                b'Z' | b'z' => i += 1,
                b'+' | b'-' => {
                    let sign = if bytes[i] == b'+' { 1 } else { -1 };
                    i += 1;
                    let offset_hour = parse_two_digits(bytes, &mut i)?;
                    if i < len && bytes[i] == b':' {
                        i += 1;
                    }
                    let offset_minute = parse_two_digits(bytes, &mut i)?;
                    if offset_hour > 23 || offset_minute > 59 {
                        return None;
                    }
                    tz_minutes = sign * ((offset_hour as i64) * 60 + offset_minute as i64);
                }
                _ => return None,
            }
        }
        if i != len {
            return None;
        }
    }
    let days = days_from_civil(year, month, day);
    let unix_ms = days * 86_400_000
        + (hour as i64) * 3_600_000
        + (minute as i64) * 60_000
        + (second as i64) * 1_000
        + millis as i64;
    Some(unix_ms - tz_minutes * 60_000)
}

fn add_months(unix_ms: i64, months: i64) -> i64 {
    let parts = datetime_from_unix_ms(unix_ms, 0);
    let time_of_day = (parts.hour as i64) * 3_600_000
        + (parts.minute as i64) * 60_000
        + (parts.second as i64) * 1_000
        + parts.millis as i64;
    let total = parts.year * 12 + (parts.month as i64 - 1) + months;
    let year = total.div_euclid(12);
    let month = (total.rem_euclid(12) + 1) as u32;
    // Keep the day-of-month and let overflow carry into later months, the
    // way SQLite's Julian-day arithmetic does (Jan 31 +1 month -> Mar 2).
    let days = days_from_civil(year, month, 1) + (parts.day as i64 - 1);
    days * 86_400_000 + time_of_day
}

/// Resolve the time value plus a leading `unixepoch` modifier to Unix-ms.
fn resolve_time_value(value: &Value, modifiers: &[Value]) -> Option<(i64, usize)> {
    let mut start = 0usize;
    let mut unixepoch = false;
    if let Some(Value::Text(first)) = modifiers.first() {
        if first.trim().eq_ignore_ascii_case("unixepoch") {
            unixepoch = true;
            start = 1;
        }
    }
    if unixepoch {
        let seconds = match value {
            Value::Int(v) => *v as f64,
            Value::Real(v) => *v,
            Value::Text(text) => text.trim().parse::<f64>().ok()?,
            Value::RawText(bytes) => String::from_utf8_lossy(bytes).trim().parse::<f64>().ok()?,
            _ => return None,
        };
        return Some(((seconds * 1_000.0).round() as i64, start));
    }
    let unix_ms = match value {
        Value::Int(v) => unix_ms_from_julian_day(*v as f64),
        Value::Real(v) => unix_ms_from_julian_day(*v),
        Value::Text(text) => parse_time_string(text)?,
        Value::RawText(bytes) => parse_time_string(&String::from_utf8_lossy(bytes))?,
        Value::Blob(bytes) => parse_time_string(&String::from_utf8_lossy(bytes))?,
        Value::Null => return None,
    };
    Some((unix_ms, start))
}

fn apply_time_modifiers(mut unix_ms: i64, modifiers: &[Value]) -> Option<i64> {
    for modifier in modifiers {
        let text = modifier.to_text();
        let text = text.trim();
        let lower = text.to_ascii_lowercase();
        if lower == "unixepoch" {
            continue;
        }
        if lower == "localtime" {
            unix_ms += house_offset_minutes(unix_ms) * 60_000;
            continue;
        }
        if lower == "utc" {
            unix_ms -= house_offset_minutes(unix_ms) * 60_000;
            continue;
        }
        if lower == "start of day" || lower == "start of month" || lower == "start of year" {
            let parts = datetime_from_unix_ms(unix_ms, 0);
            let (year, month, day) = if lower == "start of day" {
                (parts.year, parts.month, parts.day)
            } else if lower == "start of month" {
                (parts.year, parts.month, 1)
            } else {
                (parts.year, 1, 1)
            };
            unix_ms = days_from_civil(year, month, day) * 86_400_000;
            continue;
        }
        if let Some(rest) = lower.strip_prefix("weekday ") {
            let target: i64 = rest.trim().parse().ok()?;
            if !(0..=6).contains(&target) {
                return None;
            }
            let days = unix_ms.div_euclid(86_400_000);
            let current = (days + 4).rem_euclid(7);
            let delta = (target - current).rem_euclid(7);
            unix_ms += delta * 86_400_000;
            continue;
        }
        let (sign, rest) = if let Some(rest) = text.strip_prefix('+') {
            (1.0, rest)
        } else if let Some(rest) = text.strip_prefix('-') {
            (-1.0, rest)
        } else {
            return None;
        };
        let mut split = rest.trim().splitn(2, char::is_whitespace);
        let amount_text = split.next()?;
        let unit = split.next()?.trim().to_ascii_lowercase();
        let amount = sign * amount_text.parse::<f64>().ok()?;
        match unit.as_str() {
            "days" | "day" => unix_ms += (amount * 86_400_000.0).round() as i64,
            "hours" | "hour" => unix_ms += (amount * 3_600_000.0).round() as i64,
            "minutes" | "minute" => unix_ms += (amount * 60_000.0).round() as i64,
            "seconds" | "second" => unix_ms += (amount * 1_000.0).round() as i64,
            "months" | "month" => unix_ms = add_months(unix_ms, amount.trunc() as i64),
            "years" | "year" => unix_ms = add_months(unix_ms, (amount.trunc() as i64) * 12),
            _ => return None,
        }
    }
    Some(unix_ms)
}

fn eval_date_time(name: &str, args: &[Value]) -> Result<Value, FuncError> {
    let min_arity = if name == "strftime" { 2 } else { 1 };
    arity(name, args, min_arity, usize::MAX)?;
    if any_null(args) {
        return Ok(Value::Null);
    }
    let (format, value, modifiers) = if name == "strftime" {
        (Some(&args[0]), &args[1], &args[2..])
    } else {
        (None, &args[0], &args[1..])
    };
    let Some((unix_ms, start)) = resolve_time_value(value, modifiers) else {
        return Ok(Value::Null);
    };
    let Some(unix_ms) = apply_time_modifiers(unix_ms, &modifiers[start..]) else {
        return Ok(Value::Null);
    };
    let parts = datetime_from_unix_ms(unix_ms, 0);
    Ok(match name {
        "date" => Value::Text(format!("{:04}-{:02}-{:02}", parts.year, parts.month, parts.day)),
        "time" => Value::Text(format!(
            "{:02}:{:02}:{:02}",
            parts.hour, parts.minute, parts.second
        )),
        "datetime" => Value::Text(format!(
            "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
            parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second
        )),
        "julianday" => Value::Real(julian_day_from_unix_ms(unix_ms)),
        "strftime" => Value::Text(strftime_format(
            &format.map(|value| value.to_text()).unwrap_or_default(),
            &parts,
            unix_ms,
        )),
        _ => unreachable!("eval_date_time called for {name}"),
    })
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
        Value::RawText(bytes) => {
            let (begin, end) = substr_range(bytes.len(), start, count);
            Value::RawText(bytes[begin..end].to_vec())
        }
        other => substr_value(&Value::Text(other.to_text()), start, count),
    }
}

/// Evaluate a scalar function by (case-insensitive) name. NULL in →
/// NULL out for the strict functions; `coalesce`/`ifnull`/`nullif` and
/// `typeof` are the non-strict exceptions, matching SQLite.
/// FTS5 `snippet()` / `highlight()` text helper. `terms` are lowercased
/// query tokens (a trailing `*` matches a token prefix). `highlight` keeps
/// the whole text; otherwise the first `max_tokens`-token window around the
/// first match is returned with `ellipsis` marking elided text. Matched
/// tokens are wrapped in `before`/`after`; tokenization is the unicode61
/// shape used by the FTS index (runs of alphanumeric characters or `_`).
pub fn fts_snippet(
    text: &str,
    terms: &[String],
    before: &str,
    after: &str,
    ellipsis: &str,
    max_tokens: i64,
    highlight: bool,
) -> String {
    struct Token {
        start: usize,
        end: usize,
        matched: bool,
    }
    let is_match = |lower: &str| -> bool {
        terms.iter().any(|term| {
            if let Some(prefix) = term.strip_suffix('*') {
                !prefix.is_empty() && lower.starts_with(prefix)
            } else {
                lower == term
            }
        })
    };
    let mut tokens: Vec<Token> = Vec::new();
    let mut current: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if ch.is_alphanumeric() || ch == '_' {
            if current.is_none() {
                current = Some(idx);
            }
        } else if let Some(start) = current.take() {
            let lower = text[start..idx].to_lowercase();
            tokens.push(Token {
                start,
                end: idx,
                matched: is_match(&lower),
            });
        }
    }
    if let Some(start) = current {
        let lower = text[start..].to_lowercase();
        tokens.push(Token {
            start,
            end: text.len(),
            matched: is_match(&lower),
        });
    }
    if tokens.is_empty() {
        return text.to_string();
    }
    let render = |window: &[Token], end_byte: usize| -> String {
        let mut out = String::new();
        let mut at = window.first().map(|token| token.start).unwrap_or(0);
        for token in window {
            out.push_str(&text[at..token.start]);
            if token.matched {
                out.push_str(before);
                out.push_str(&text[token.start..token.end]);
                out.push_str(after);
            } else {
                out.push_str(&text[token.start..token.end]);
            }
            at = token.end;
        }
        if end_byte > at {
            out.push_str(&text[at..end_byte]);
        }
        out
    };
    if highlight || max_tokens <= 0 || (tokens.len() as i64) <= max_tokens {
        return render(&tokens, text.len());
    }
    let first_match = tokens.iter().position(|token| token.matched).unwrap_or(0);
    let want = max_tokens as usize;
    let mut start = first_match.saturating_sub(want / 3);
    let mut end = start + want;
    if end > tokens.len() {
        end = tokens.len();
        start = end.saturating_sub(want);
    }
    let end_byte = if end == tokens.len() {
        text.len()
    } else {
        tokens[end - 1].end
    };
    let mut out = String::new();
    if start > 0 {
        out.push_str(ellipsis);
    }
    out.push_str(&render(&tokens[start..end], end_byte));
    if end < tokens.len() {
        out.push_str(ellipsis);
    }
    out
}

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
        "max" | "min" => {
            // SQLite scalar max()/min() (two or more arguments, job 00001293):
            // NULL if any argument is NULL, otherwise the greatest/least
            // argument by SQLite's storage-class comparison order.
            arity(&name, args, 2, usize::MAX)?;
            if args.iter().any(|value| value.is_null()) {
                return Ok(Value::Null);
            }
            let mut best = &args[0];
            for value in &args[1..] {
                let ordering = cmp_values(value, best);
                if (name == "max" && ordering == Ordering::Greater)
                    || (name == "min" && ordering == Ordering::Less)
                {
                    best = value;
                }
            }
            Ok(best.clone())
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
                Value::RawText(bytes) => Value::Int(
                    bytes.iter().filter(|b| (**b & 0xC0) != 0x80).count() as i64,
                ),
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
            // SQLite: `x LIKE p ESCAPE e` is `like(p, x, e)`. A NULL escape
            // yields NULL and any escape that is not exactly one character is
            // an error ("ESCAPE expression must be a single character"); a
            // number is converted to its text first (`escape 1` is `'1'`).
            let escape = match args.get(2) {
                None => None,
                Some(Value::Null) => return Ok(Value::Null),
                Some(arg) => {
                    let text = arg.to_text();
                    let mut chars = text.chars();
                    match (chars.next(), chars.next()) {
                        (Some(ch), None) => Some(ch),
                        _ => {
                            return Err(FuncError::TypeMismatch(
                                "ESCAPE expression must be a single character".to_string(),
                            ))
                        }
                    }
                }
            };
            let pattern = args[0].to_text();
            if pattern.len() > MAX_LIKE_PATTERN_BYTES {
                return Err(FuncError::TypeMismatch(
                    "LIKE or GLOB pattern too complex".to_string(),
                ));
            }
            Ok(Value::Int(u8::from(like_match(
                &pattern,
                &args[1].to_text(),
                escape,
            )) as i64))
        }
        "glob" => {
            arity(&name, args, 2, 2)?;
            if any_null(args) {
                return Ok(Value::Null);
            }
            let pattern = args[0].to_text();
            if pattern.len() > MAX_LIKE_PATTERN_BYTES {
                return Err(FuncError::TypeMismatch(
                    "LIKE or GLOB pattern too complex".to_string(),
                ));
            }
            Ok(Value::Int(u8::from(glob_match(
                &pattern,
                &args[1].to_text(),
            )) as i64))
        }
        "date" | "datetime" | "time" | "julianday" | "strftime" => {
            eval_date_time(&name, args)
        }
        "json_valid" => {
            arity(&name, args, 1, 1)?;
            if json_doc::is_jdoc(&args[0]) {
                return Ok(Value::Int(1));
            }
            let valid = match &args[0] {
                Value::Null => false,
                Value::Text(text) => Json::parse(text).is_ok(),
                Value::RawText(bytes) => Json::parse(&String::from_utf8_lossy(bytes)).is_ok(),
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
        Value::RawText(bytes) => Json::Text(String::from_utf8_lossy(bytes).into_owned()),
    }
}

/// `count` aggregate over a group: non-NULL values, or every row when
/// `star` (COUNT(*)) — the caller passes the row count separately then.
pub fn aggregate_count(values: &[Value]) -> Value {
    Value::Int(values.iter().filter(|v| !v.is_null()).count() as i64)
}

/// SQLite's `SumCtx`: Kahan-Babuska-Neumaier compensated summation, the
/// algorithm SQLite 3.44+ uses for `sum()`, `total()` and `avg()` so a
/// floating-point result keeps the accurate last digits SQLite reports.
struct SqliteSum {
    r_sum: f64,
    r_err: f64,
    i_sum: i64,
    count: i64,
    approx: bool,
    overflow: bool,
}

impl SqliteSum {
    fn new() -> Self {
        SqliteSum {
            r_sum: 0.0,
            r_err: 0.0,
            i_sum: 0,
            count: 0,
            approx: false,
            overflow: false,
        }
    }

    fn kahan_step(&mut self, r: f64) {
        let s = self.r_sum;
        let t = s + r;
        if s.abs() > r.abs() {
            self.r_err += (s - t) + r;
        } else {
            self.r_err += (r - t) + s;
        }
        self.r_sum = t;
    }

    /// SQLite's `kahanBabuskaNeumaierStepInt64`: a large integer is split on a
    /// 16384 boundary so both halves are exact doubles before the step.
    fn kahan_step_int64(&mut self, v: i64) {
        if v <= -4_503_599_627_370_496 || v >= 4_503_599_627_370_496 {
            let small = v % 16384;
            let big = v - small;
            self.kahan_step(big as f64);
            self.kahan_step(small as f64);
        } else {
            self.kahan_step(v as f64);
        }
    }

    fn step(&mut self, value: &Value) {
        match value {
            Value::Null => {}
            Value::Int(v) => {
                self.count += 1;
                if !self.approx && !self.overflow {
                    match self.i_sum.checked_add(*v) {
                        Some(next) => self.i_sum = next,
                        None => self.overflow = true,
                    }
                }
                self.kahan_step_int64(*v);
            }
            other => {
                self.count += 1;
                if !self.approx {
                    self.approx = true;
                    self.overflow = false;
                }
                self.kahan_step(other.as_f64().unwrap_or(0.0));
            }
        }
    }

    fn real_total(&self) -> f64 {
        self.r_sum + self.r_err
    }
}

/// `sum`: INTEGER when every non-null input is integer, REAL once any
/// REAL (or text cast) appears, NULL over no non-null rows. REAL inputs use
/// SQLite's Kahan-Babuska-Neumaier summation so the result matches SQLite's
/// last digits (the exact sum of `cast(debit as real) - cast(credit as real)`
/// rows). An integer sum that overflows keeps the historical REAL fallback
/// (now compensated) where SQLite raises `integer overflow`.
pub fn aggregate_sum(values: &[Value]) -> Value {
    let mut sum = SqliteSum::new();
    for value in values {
        sum.step(value);
    }
    if sum.count == 0 {
        return Value::Null;
    }
    if sum.approx || sum.overflow {
        Value::Real(sum.real_total())
    } else {
        Value::Int(sum.i_sum)
    }
}

/// `total`: like `sum` but always REAL and 0.0 over no rows, using the same
/// Kahan-Babuska-Neumaier accumulation.
pub fn aggregate_total(values: &[Value]) -> Value {
    let mut sum = SqliteSum::new();
    for value in values {
        sum.step(value);
    }
    Value::Real(sum.real_total())
}

/// `avg`: REAL mean of non-null rows, NULL over none, of the compensated
/// Kahan-Babuska-Neumaier sum divided by the non-null count (like SQLite).
pub fn aggregate_avg(values: &[Value]) -> Value {
    let mut sum = SqliteSum::new();
    for value in values {
        sum.step(value);
    }
    if sum.count == 0 {
        return Value::Null;
    }
    Value::Real(sum.real_total() / sum.count as f64)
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

/// `first`: the SQLite bare-column rule for a non-grouped column beside an
/// aggregate: the value from the first row of the group (SQLite takes bare
/// columns from an arbitrary row; for sum/count/avg it is the first row).
/// Empty groups yield NULL.
pub fn aggregate_first(values: &[Value]) -> Value {
    values.first().cloned().unwrap_or(Value::Null)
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

/// Canonical hashable key for `COUNT(DISTINCT ...)` under SQLite DISTINCT
/// equality: NULL is never distinct-counted, integer and integral real
/// spellings unify, and text/blob keys keep their type so `'1'` and `1`
/// stay distinct. The enum avoids formatting a String per value (job 00001249).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum DistinctKey {
    /// An integer (or an integral REAL unified onto the integer).
    Int(i64),
    /// A non-integral REAL, keyed by its bit pattern.
    Real(u64),
    /// Text, kept distinct from numeric spellings.
    Text(String),
    /// Non-UTF-8 TEXT bytes (Value::RawText), keyed distinct from valid text.
    TextBytes(Vec<u8>),
    /// Blob bytes, kept distinct from text.
    Blob(Vec<u8>),
}

/// Map one value to its DISTINCT key, or `None` for NULL/NaN (never counted).
pub fn distinct_value_key(value: &Value) -> Option<DistinctKey> {
    match value {
        Value::Null => None,
        Value::Int(v) => Some(DistinctKey::Int(*v)),
        Value::Real(v) => {
            if v.is_nan() {
                None
            } else if v.fract() == 0.0 && *v >= i64::MIN as f64 && *v <= i64::MAX as f64 {
                Some(DistinctKey::Int(*v as i64))
            } else {
                Some(DistinctKey::Real(v.to_bits()))
            }
        }
        Value::Text(s) => Some(DistinctKey::Text(s.clone())),
        Value::RawText(bytes) => Some(DistinctKey::TextBytes(bytes.clone())),
        Value::Blob(bytes) => Some(DistinctKey::Blob(bytes.clone())),
    }
}

/// FNV-1a 64-bit hash over a canonical byte encoding of a value: shared by
/// the DISTINCT bucket index so repeated text/blob values never allocate a
/// key (job 00001249).
fn distinct_value_hash(value: &Value) -> Option<u64> {
    const OFFSET: u64 = 0xcbf29ce484222325;
    const PRIME: u64 = 0x100000001b3;
    let mut hash = OFFSET;
    let mut mix = |bytes: &[u8]| {
        for byte in bytes {
            hash ^= u64::from(*byte);
            hash = hash.wrapping_mul(PRIME);
        }
    };
    match value {
        Value::Null => return None,
        Value::Int(v) => {
            mix(&[b'i']);
            mix(&v.to_le_bytes());
        }
        Value::Real(v) => {
            if v.is_nan() {
                return None;
            }
            if v.fract() == 0.0 && *v >= i64::MIN as f64 && *v <= i64::MAX as f64 {
                mix(&[b'i']);
                mix(&(*v as i64).to_le_bytes());
            } else {
                mix(&[b'f']);
                mix(&v.to_bits().to_le_bytes());
            }
        }
        Value::Text(s) => {
            mix(&[b't']);
            mix(s.as_bytes());
        }
        Value::RawText(bytes) => {
            mix(&[b't']);
            mix(bytes);
        }
        Value::Blob(bytes) => {
            mix(&[b'b']);
            mix(bytes);
        }
    }
    Some(hash)
}

/// Whether a stored DISTINCT key equals a value under the same canonical
/// equality [`distinct_value_key`] applies (used to check a hash bucket
/// without building a key first).
fn distinct_key_matches_value(key: &DistinctKey, value: &Value) -> bool {
    match (key, value) {
        (DistinctKey::Int(k), Value::Int(v)) => k == v,
        (DistinctKey::Int(k), Value::Real(v)) => {
            !v.is_nan()
                && v.fract() == 0.0
                && *v >= i64::MIN as f64
                && *v <= i64::MAX as f64
                && *k == *v as i64
        }
        (DistinctKey::Real(k), Value::Real(v)) => !v.is_nan() && *k == v.to_bits(),
        (DistinctKey::Text(k), Value::Text(s)) => k == s,
        (DistinctKey::TextBytes(k), Value::RawText(bytes)) => k == bytes,
        (DistinctKey::Blob(k), Value::Blob(b)) => k == b,
        _ => false,
    }
}

/// Incremental `COUNT(DISTINCT expr)` accumulator: a compact open-addressed
/// hash table of canonical keys fed row by row so a streaming group-by never
/// buffers every value in a Vec and repeated values cost no allocation (job
/// 00001249). Slots are 4-byte key indexes in one power-of-two table (the
/// key + hash live in side lists), so a probe touches a cache line rather
/// than a whole key struct (job 00001271).
#[derive(Debug)]
pub struct DistinctCounter {
    /// Canonical keys, one per distinct non-null value, in insertion order.
    keys: Vec<DistinctKey>,
    /// Hash of each key (same index as `keys`).
    hashes: Vec<u64>,
    /// Open-addressed slot table: 0 empty, otherwise key index + 1.
    slots: Vec<u32>,
}

impl Default for DistinctCounter {
    fn default() -> Self {
        DistinctCounter {
            keys: Vec::new(),
            hashes: Vec::new(),
            slots: Vec::new(),
        }
    }
}

impl DistinctCounter {
    /// An empty counter.
    pub fn new() -> Self {
        DistinctCounter::default()
    }

    /// Add one value (NULL and NaN are ignored, like SQLite COUNT(DISTINCT)).
    #[inline]
    pub fn insert(&mut self, value: &Value) {
        let Some(hash) = distinct_value_hash(value) else {
            return;
        };
        if self.slots.is_empty() {
            self.slots = vec![0u32; 16];
        } else if (self.keys.len() + 1) * 10 >= self.slots.len() * 7 {
            self.grow();
        }
        let mask = self.slots.len() - 1;
        let mut idx = (hash as usize) & mask;
        loop {
            let slot = self.slots[idx];
            if slot == 0 {
                if let Some(key) = distinct_value_key(value) {
                    self.keys.push(key);
                    self.hashes.push(hash);
                    self.slots[idx] = self.keys.len() as u32;
                }
                return;
            }
            let key_idx = (slot - 1) as usize;
            if self.hashes[key_idx] == hash
                && distinct_key_matches_value(&self.keys[key_idx], value)
            {
                return;
            }
            idx = (idx + 1) & mask;
        }
    }

    /// Double the slot table and reinsert every stored key.
    fn grow(&mut self) {
        let new_len = (self.slots.len() * 2).max(16);
        self.slots = vec![0u32; new_len];
        let mask = new_len - 1;
        for key_idx in 0..self.keys.len() {
            let mut idx = (self.hashes[key_idx] as usize) & mask;
            while self.slots[idx] != 0 {
                idx = (idx + 1) & mask;
            }
            self.slots[idx] = (key_idx + 1) as u32;
        }
    }

    /// How many distinct non-null values were seen.
    pub fn len(&self) -> usize {
        self.keys.len()
    }

    /// True when no non-null value was seen.
    pub fn is_empty(&self) -> bool {
        self.keys.is_empty()
    }
}

/// `count(DISTINCT expr)`: count of distinct non-null values.
pub fn aggregate_count_distinct(values: &[Value]) -> Value {
    let mut counter = DistinctCounter::new();
    for value in values {
        counter.insert(value);
    }
    Value::Int(counter.len() as i64)
}

/// Evaluate a named aggregate over a group's values. `count` counts
/// non-nulls; the caller handles COUNT(*) with the row count directly.
pub fn eval_aggregate(name: &str, values: &[Value]) -> Result<Value, FuncError> {
    match name.to_ascii_lowercase().as_str() {
        "count" => Ok(aggregate_count(values)),
        "count_distinct" => Ok(aggregate_count_distinct(values)),
        "sum" => Ok(aggregate_sum(values)),
        "total" => Ok(aggregate_total(values)),
        "avg" => Ok(aggregate_avg(values)),
        "min" => Ok(aggregate_min(values)),
        "max" => Ok(aggregate_max(values)),
        "group_concat" => Ok(aggregate_group_concat(values, ",")),
        "first" => Ok(aggregate_first(values)),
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
    fn raw_text_is_byte_exact_text_storage() {
        let raw = Value::RawText(vec![b'a', 0xff, b'b']);
        assert_eq!(raw.type_name(), "text");
        assert_eq!(rank(&raw), 2);
        assert_eq!(rank(&Value::Text("x".to_string())), 2);
        assert_eq!(cmp_values(&Value::Text("aa".to_string()), &raw), Ordering::Less);
        assert_eq!(cmp_values(&raw, &Value::Text("aa".to_string())), Ordering::Greater);
        assert_eq!(
            eval_scalar("length", &[raw.clone()]).unwrap(),
            Value::Int(3)
        );
        assert_eq!(
            eval_scalar("typeof", &[raw.clone()]).unwrap(),
            Value::Text("text".to_string())
        );
        assert_eq!(cast_value(&raw, "TEXT").unwrap(), raw);
        assert_eq!(
            cast_value(&Value::Blob(vec![0xff]), "TEXT").unwrap(),
            Value::RawText(vec![0xff])
        );
        assert!(matches!(
            distinct_value_key(&raw),
            Some(DistinctKey::TextBytes(_))
        ));
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-functions");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn aggregate_first_keeps_the_first_row_value_including_null() {
        assert_eq!(
            aggregate_first(&[t("a"), t("b"), t("c")]),
            t("a"),
            "the first row's value wins like SQLite's bare-column rule"
        );
        assert_eq!(aggregate_first(&[Value::Null, t("b")]), Value::Null);
        assert_eq!(aggregate_first(&[]), Value::Null);
        assert_eq!(
            eval_aggregate("first", &[Value::Int(7), Value::Int(8)]).unwrap(),
            Value::Int(7)
        );
    }

    #[test]
    fn distinct_counter_matches_aggregate_and_unifies_numeric_spellings() {
        let values = [
            Value::Int(1),
            Value::Real(1.0),
            Value::Text("1".to_string()),
            Value::Null,
            Value::Real(1.5),
            Value::Blob(vec![1, 2]),
            Value::Text("1".to_string()),
        ];
        let mut counter = DistinctCounter::new();
        for value in &values {
            counter.insert(value);
        }
        // 1 == 1.0 (one), text '1' separate, 1.5, blob: 4 distinct.
        assert_eq!(counter.len(), 4);
        assert_eq!(aggregate_count_distinct(&values), Value::Int(4));
        assert!(DistinctCounter::new().is_empty());
        assert_eq!(distinct_value_key(&Value::Real(f64::NAN)), None);
    }

    #[test]
    fn distinct_counter_rehashes_as_distinct_keys_grow() {
        // 100 distinct integers force several slot-table doublings; every key
        // must survive the rehash, and integral REALs still unify (job 00001271).
        let mut counter = DistinctCounter::new();
        for i in 0..100 {
            counter.insert(&Value::Int(i));
        }
        for i in 0..100 {
            counter.insert(&Value::Int(i));
            counter.insert(&Value::Real(i as f64));
        }
        counter.insert(&Value::Null);
        counter.insert(&Value::Real(f64::NAN));
        assert_eq!(counter.len(), 100);

        // Text keys grow the table again and repeated lookups stay exact.
        let texts: Vec<Value> = (0..40).map(|i| Value::Text(format!("key-{i}"))).collect();
        let mut counter = DistinctCounter::new();
        for text in &texts {
            counter.insert(text);
        }
        for text in texts.iter().rev() {
            counter.insert(text);
        }
        assert_eq!(counter.len(), 40);
    }

    #[test]
    fn count_distinct_dedupes_with_sqlite_equality() {
        assert_eq!(
            eval_aggregate(
                "count_distinct",
                &[t("a"), Value::Null, t("a"), Value::Int(1), Value::Real(1.0), t("1")]
            )
            .unwrap(),
            Value::Int(3)
        );
        assert_eq!(
            eval_aggregate("count_distinct", &[Value::Null, Value::Null]).unwrap(),
            Value::Int(0)
        );
    }

    #[test]
    fn scalar_max_and_min_pick_by_storage_class() {
        // Job 00001293: max(x, y)/min(x, y) with two or more arguments are
        // scalar functions, NULL when any argument is NULL.
        assert_eq!(
            eval_scalar("max", &[Value::Int(3), Value::Int(7)]).unwrap(),
            Value::Int(7)
        );
        assert_eq!(
            eval_scalar("min", &[Value::Int(3), Value::Int(7)]).unwrap(),
            Value::Int(3)
        );
        assert_eq!(
            eval_scalar("max", &[Value::Null, Value::Int(1)]).unwrap(),
            Value::Null
        );
        assert_eq!(
            eval_scalar("min", &[Value::Int(1), Value::Int(2), Value::Int(3)]).unwrap(),
            Value::Int(1)
        );
        // Storage-class order: numeric < text < blob.
        assert_eq!(
            eval_scalar("max", &[Value::Int(9), t("10")]).unwrap(),
            t("10")
        );
        assert_eq!(
            eval_scalar("min", &[t("a"), Value::Blob(vec![1])]).unwrap(),
            t("a")
        );
        // Mixed numeric comparison and the first-argument tie.
        assert_eq!(
            eval_scalar("max", &[Value::Int(2), Value::Real(2.5)]).unwrap(),
            Value::Real(2.5)
        );
        assert_eq!(
            eval_scalar("max", &[Value::Int(2), Value::Real(2.0)]).unwrap(),
            Value::Int(2)
        );
        assert!(eval_scalar("max", &[Value::Int(1)]).is_err());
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
    fn like_escape_matches_sqlite() {
        // job 00001283: SQLite's 3-argument like(pattern, string, escape).
        let like = |pat: &str, txt: &str, esc: Option<Value>| {
            let mut args = vec![t(pat), t(txt)];
            if let Some(e) = esc {
                args.push(e);
            }
            eval_scalar("like", &args)
        };
        // Without an escape marker `%` stays a wildcard.
        assert_eq!(like("a%c", "a%c", Some(t("!"))).unwrap(), Value::Int(1));
        assert_eq!(like("a!%c", "a%c", Some(t("!"))).unwrap(), Value::Int(1));
        assert_eq!(like("a!%c", "abc", Some(t("!"))).unwrap(), Value::Int(0));
        assert_eq!(like("a!!c", "a!c", Some(t("!"))).unwrap(), Value::Int(1));
        // A trailing escape char matches nothing (SQLite).
        assert!(!like_match("abc!", "abc!", Some('!')));
        assert!(!like_match("a!", "a", Some('!')));
        // A NULL escape yields NULL; a multi-character escape is an error.
        assert_eq!(like("a%", "abc", Some(Value::Null)).unwrap(), Value::Null);
        let err = like("a", "a", Some(t("ab"))).unwrap_err();
        assert!(
            format!("{err:?}").contains("ESCAPE expression must be a single character"),
            "{err:?}"
        );
        // A number escape is its text (`escape 1` is `'1'`), so `a1%` quotes the `%`.
        assert_eq!(
            like("a1%", "a%", Some(Value::Int(1))).unwrap(),
            Value::Int(1)
        );
        // The pattern length cap is SQLite's 50000 bytes.
        let long = format!("{}%", "a".repeat(50000));
        let err = like(&long, "abc", None).unwrap_err();
        assert!(
            format!("{err:?}").contains("LIKE or GLOB pattern too complex"),
            "{err:?}"
        );
        // Exactly 50000 bytes is accepted (the cap is strict); the text is
        // short so the linear matcher stays cheap in the test.
        let at_cap = format!("{}%", "a".repeat(49999));
        assert_eq!(like(&at_cap, &"a".repeat(10), None).unwrap(), Value::Int(0));
        // Many wildcards and many % runs match in linear time without deep
        // recursion (the backtracking matcher was exponential here).
        let pattern = format!("{}b", "a%".repeat(40));
        assert!(!like_match(&pattern, &"a".repeat(40), None));
        assert!(like_match(&"%".repeat(20000), "b", None));
        assert!(like_match(&format!("{}%b", "a%".repeat(40)), &format!("{}b", "a".repeat(40)), None));
    }

    #[test]
    fn nocase_fold_lowers_ascii_letters_only() {
        assert_eq!(nocase_fold(&t("Testing")), t("testing"));
        assert_eq!(nocase_fold(&t("\u{c9}")), t("\u{c9}"));
        assert_eq!(nocase_fold(&Value::Int(5)), Value::Int(5));
        assert_eq!(
            nocase_fold(&Value::RawText(b"A\xffB".to_vec())),
            Value::RawText(b"a\xffb".to_vec())
        );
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
    fn aggregates_empty_set_rules() {        let empty: Vec<Value> = vec![];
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
    fn aggregate_sum_matches_sqlite_kahan_babuska_neumaier() {
        let reals = vec![Value::Real(0.1), Value::Real(0.2), Value::Real(0.3)];
        // Naive f64 addition gives 0.6000000000000001; SQLite reports 0.6.
        assert_eq!(aggregate_sum(&reals), Value::Real(0.6));
        assert_eq!(aggregate_total(&reals), Value::Real(0.6));
        // SQLite's avg divides the compensated sum by the count: 0.6/3.0.
        assert_eq!(aggregate_avg(&reals), Value::Real(0.6f64 / 3.0));
        assert_ne!(
            aggregate_sum(&reals),
            Value::Real(0.1f64 + 0.2f64 + 0.3f64),
            "the compensated sum differs from naive left-to-right addition"
        );

        // SQLite probes (3.46/3.50): 1.0e16 + 0.1 + 0.2 + 0.3 = 1.0e16;
        // 9007199254740993 + 0.1 + 0.2 = 9007199254740994.
        let big = vec![
            Value::Real(1.0e16),
            Value::Real(0.1),
            Value::Real(0.2),
            Value::Real(0.3),
        ];
        assert_eq!(aggregate_sum(&big), Value::Real(1.0e16));
        let split_int = vec![Value::Int(9_007_199_254_740_993), Value::Real(0.1), Value::Real(0.2)];
        assert_eq!(aggregate_sum(&split_int), Value::Real(9_007_199_254_740_994.0));
        let huge_mixed = vec![Value::Int(i64::MAX), Value::Real(0.5)];
        assert_eq!(aggregate_sum(&huge_mixed), Value::Real(9.223372036854776e18));

        // Integer-only sums stay INTEGER; mixed int+real is REAL.
        assert_eq!(aggregate_sum(&[Value::Int(1), Value::Int(2)]), Value::Int(3));
        assert_eq!(aggregate_sum(&[Value::Int(1), Value::Real(0.5)]), Value::Real(1.5));
        // Integer overflow keeps the compensated REAL fallback.
        let overflow = vec![Value::Int(i64::MAX), Value::Int(1)];
        match aggregate_sum(&overflow) {
            Value::Real(v) => assert_eq!(v, 9223372036854775808.0),
            other => panic!("expected a REAL overflow fallback, got {:?}", other),
        }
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
    fn date_time_strings_unixepoch_and_modifiers() {
        assert_eq!(
            eval_scalar("date", &[t("2023-11-14 22:13:20")]).unwrap(),
            t("2023-11-14")
        );
        assert_eq!(
            eval_scalar("datetime", &[t("2023-11-14 22:13:20")]).unwrap(),
            t("2023-11-14 22:13:20")
        );
        assert_eq!(
            eval_scalar("time", &[t("2023-11-14 22:13:20")]).unwrap(),
            t("22:13:20")
        );
        assert_eq!(
            eval_scalar("datetime", &[t("2023-11-14")]).unwrap(),
            t("2023-11-14 00:00:00")
        );
        assert_eq!(
            eval_scalar("datetime", &[t("2023-11-14T22:13:20Z")]).unwrap(),
            t("2023-11-14 22:13:20")
        );
        assert_eq!(
            eval_scalar("datetime", &[t("2023-11-14 22:13:20.250")]).unwrap(),
            t("2023-11-14 22:13:20")
        );
        assert_eq!(
            eval_scalar("time", &[t("22:13")]).unwrap(),
            t("22:13:00")
        );
        assert_eq!(
            eval_scalar("datetime", &[t("2023-11-14 22:13:20+02:00")]).unwrap(),
            t("2023-11-14 20:13:20")
        );
        assert_eq!(
            eval_scalar("datetime", &[Value::Int(1_700_000_000), t("unixepoch")]).unwrap(),
            t("2023-11-14 22:13:20")
        );
        assert_eq!(
            eval_scalar("julianday", &[t("1970-01-01")]).unwrap(),
            Value::Real(2_440_587.5)
        );
        let now = eval_scalar("date", &[t("now")]).unwrap().to_text();
        assert_eq!(now.len(), 10);
        assert!(now.chars().enumerate().all(|(i, c)| if i == 4 || i == 7 {
            c == '-'
        } else {
            c.is_ascii_digit()
        }));

        let date = |value: &str, modifiers: &[&str]| {
            let mut args = vec![t(value)];
            args.extend(modifiers.iter().map(|m| t(m)));
            eval_scalar("date", &args).unwrap()
        };
        assert_eq!(date("2023-11-14", &["+1 day"]), t("2023-11-15"));
        assert_eq!(
            eval_scalar(
                "datetime",
                &[t("2023-11-14 22:13:20"), t("+2 hours")]
            )
            .unwrap(),
            t("2023-11-15 00:13:20")
        );
        assert_eq!(
            eval_scalar(
                "datetime",
                &[t("2023-11-14 22:13:20"), t("-13 minutes")]
            )
            .unwrap(),
            t("2023-11-14 22:00:20")
        );
        assert_eq!(
            eval_scalar(
                "time",
                &[t("2023-11-14 22:13:20"), t("+30 seconds")]
            )
            .unwrap(),
            t("22:13:50")
        );
        assert_eq!(date("2023-11-14", &["+1 month"]), t("2023-12-14"));
        assert_eq!(date("2024-01-31", &["+1 month"]), t("2024-03-02"));
        assert_eq!(date("2024-02-29", &["+1 year"]), t("2025-03-01"));
        assert_eq!(date("2023-11-14", &["start of month"]), t("2023-11-01"));
        assert_eq!(date("2023-11-14", &["start of year"]), t("2023-01-01"));
        assert_eq!(
            eval_scalar(
                "datetime",
                &[t("2023-11-14 22:13:20"), t("start of day")]
            )
            .unwrap(),
            t("2023-11-14 00:00:00")
        );
        assert_eq!(date("2023-11-14", &["weekday 0"]), t("2023-11-19"));
        assert_eq!(date("2023-11-14", &["weekday 2"]), t("2023-11-14"));
        assert_eq!(
            eval_scalar(
                "strftime",
                &[t("%Y-%m-%d %H:%M:%S"), t("2023-11-14 22:13:20"), t("+1 day")]
            )
            .unwrap(),
            t("2023-11-15 22:13:20")
        );

        // House Eastern offset: EST in November, EDT in July.
        assert_eq!(house_offset_minutes(1_700_000_000_000), -300);
        assert_eq!(house_offset_minutes(1_688_212_800_000), -240);
        assert_eq!(
            eval_scalar(
                "datetime",
                &[t("2023-11-14 22:13:20"), t("localtime")]
            )
            .unwrap(),
            t("2023-11-14 17:13:20")
        );
        assert_eq!(
            eval_scalar("datetime", &[t("2023-07-01 12:00:00"), t("localtime")])
                .unwrap(),
            t("2023-07-01 08:00:00")
        );

        // Invalid values and modifiers yield SQL NULL like SQLite.
        assert_eq!(eval_scalar("date", &[Value::Null]).unwrap(), Value::Null);
        assert_eq!(eval_scalar("date", &[t("not a date")]).unwrap(), Value::Null);
        assert_eq!(date("2023-11-14", &["bogus"]), Value::Null);
        assert_eq!(
            eval_scalar("datetime", &[t("2023-11-14"), Value::Null]).unwrap(),
            Value::Null
        );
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

#[cfg(test)]
mod affinity_tests {
    use super::*;

    #[test]
    fn declared_types_map_to_sqlite_affinities() {
        assert_eq!(affinity_from_declared("VARCHAR(25)"), Affinity::Text);
        assert_eq!(affinity_from_declared("TEXT"), Affinity::Text);
        assert_eq!(affinity_from_declared("CLOB"), Affinity::Text);
        assert_eq!(affinity_from_declared("INTEGER"), Affinity::Integer);
        assert_eq!(affinity_from_declared("BIGINT"), Affinity::Integer);
        assert_eq!(affinity_from_declared("REAL"), Affinity::Real);
        assert_eq!(affinity_from_declared("DOUBLE"), Affinity::Real);
        assert_eq!(affinity_from_declared("NUMERIC"), Affinity::Numeric);
        assert_eq!(affinity_from_declared("DECIMAL(10,2)"), Affinity::Numeric);
        assert_eq!(affinity_from_declared("BLOB"), Affinity::Blob);
        assert_eq!(affinity_from_declared(""), Affinity::Blob);
    }

    #[test]
    fn text_column_vs_numeric_literal_compares_as_text() {
        let cell = Value::Text("-137921505368".to_string());
        let ordering = compare_affine(&cell, &Value::Int(0), Some(Affinity::Text), None);
        assert_eq!(ordering, Ordering::Less, "'-137921505368' <= '0' is true");
        let ordering = compare_affine(&cell, &Value::Int(0), None, None);
        assert_eq!(ordering, Ordering::Greater, "without affinity text ranks above numbers");
        assert_eq!(
            compare_affine(&Value::Text("0".to_string()), &Value::Int(0), Some(Affinity::Text), None),
            Ordering::Equal
        );
        assert_eq!(
            compare_affine(&Value::Int(0), &Value::Text("0".to_string()), None, Some(Affinity::Text)),
            Ordering::Equal
        );
        assert_eq!(
            compare_affine(&Value::Text("250".to_string()), &Value::Int(0), Some(Affinity::Text), None),
            Ordering::Greater
        );
    }

    #[test]
    fn integer_column_vs_text_literal_applies_numeric_affinity() {
        assert_eq!(
            compare_affine(&Value::Int(5), &Value::Text("5".to_string()), Some(Affinity::Integer), None),
            Ordering::Equal
        );
        assert_eq!(
            compare_affine(&Value::Real(2.5), &Value::Text("2.5".to_string()), Some(Affinity::Real), None),
            Ordering::Equal
        );
        assert_eq!(
            compare_affine(&Value::Int(5), &Value::Text("x".to_string()), Some(Affinity::Integer), None),
            Ordering::Less,
            "non-numeric text keeps BLOB/none rank above numbers"
        );
        assert_eq!(apply_affinity(Affinity::Text, &Value::Int(0)), Value::Text("0".to_string()));
        assert_eq!(apply_affinity(Affinity::Integer, &Value::Text("12".to_string())), Value::Int(12));
        assert_eq!(
            apply_affinity(Affinity::Numeric, &Value::Text("1.5".to_string())),
            Value::Real(1.5)
        );
        assert_eq!(
            apply_affinity(Affinity::Integer, &Value::Text("abc".to_string())),
            Value::Text("abc".to_string())
        );
        assert_eq!(apply_affinity(Affinity::Text, &Value::Null), Value::Null);
    }
}
