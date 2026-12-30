//! jawnql-types: the shared value and type vocabulary for the jawnql sealed engine.
//!
//! Slice 0d is the modular-workspace skeleton (docs/jawnql.md decision 16 and the
//! "Modular workspace and build" section). Slice 6b fills in the canonical JDoc
//! value model (decisions 22/23: typed tags, decimal/uuid/time) and the simple
//! document path interface (`doc_get`, `doc_exists`, `doc_keys`, `doc_array_each`,
//! `doc_set`) plus the path parser. The on-disk JDoc binary layout, key table,
//! overflow table, canonical hashing and decode limits live in `jawnql-codec`
//! (`jdoc` module), which depends on this crate. Keeping the value vocabulary and
//! path interface dependency-free lets the codec, page, storage, transaction and
//! query crates share them without depending on one another.

/// Package/crate name, used by the per-crate smoke test and by `build_jawnql.pl -p`.
pub const CRATE_NAME: &str = "jawnql-types";

/// Crate version, taken from the package manifest so it cannot drift.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// The engine build's version number: the repository `VERSION` at build time
/// (the same number the staged binary's `.update` sidecar carries), falling
/// back to the crate version when no `VERSION` file was present. Emitted by
/// `build.rs`; `scripts/build_jawnql.pl` stages artifacts under `perl/jawnql/`.
pub const BUILD_VERSION: &str = match option_env!("JAWNQL_VERSION") {
    Some(version) => version,
    None => env!("CARGO_PKG_VERSION"),
};

// ---------------------------------------------------------------------------
// Canonical dynamic value model (query-core foundation, slice 703 part 1,
// extended for native DOCUMENT/JDoc values in slice 6b, decision 22).
//
// Std-only in-memory type shared by rows and JDoc documents (docs/jawnql.md
// decisions 4, 22, 23). The on-disk JDoc binary layout (`docs/jawnql-format.md`
// section 12), key dictionary, compression and the NULL-bitmap / varint /
// off-page row encoding land with codec + page + storage; here we fix the value
// vocabulary, object canonicalization (sorted keys) and accessors every later
// crate shares, plus the simple document path API that sits behind
// `JawnOS::DB` without MariaDB `COLUMN_CREATE`/`COLUMN_GET` boilerplate.
// ---------------------------------------------------------------------------

/// A fixed-point decimal value (JDoc tag `0x05`, row type tag `0x05`).
///
/// The canonical form strips trailing decimal zeros by lowering `scale` with
/// the same `magnitude`; zero is always `scale = 0`, `negative = false`,
/// `magnitude = 0`. Construct through [`Decimal::new`] so the canonical rules
/// always apply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Decimal {
    /// Number of digits after the decimal point (`0..=255`).
    pub scale: u8,
    /// True for a negative value; never true for zero.
    pub negative: bool,
    /// Unscaled magnitude (the digits without the point).
    pub magnitude: u128,
}

impl Decimal {
    /// Build a canonical decimal: zero has scale 0, positive sign and magnitude
    /// 0; trailing decimal zeros are stripped by lowering the scale.
    pub fn canonical(mut scale: u8, mut negative: bool, mut magnitude: u128) -> Self {
        if magnitude == 0 {
            return Self {
                scale: 0,
                negative: false,
                magnitude: 0,
            };
        }
        while scale > 0 && magnitude % 10 == 0 {
            magnitude /= 10;
            scale -= 1;
        }
        if magnitude == 0 {
            negative = false;
            scale = 0;
        }
        Self {
            scale,
            negative,
            magnitude,
        }
    }

    /// Alias of [`Decimal::canonical`] for callers building a value.
    pub fn new(scale: u8, negative: bool, magnitude: u128) -> Self {
        Self::canonical(scale, negative, magnitude)
    }

    pub fn is_zero(&self) -> bool {
        self.magnitude == 0
    }
}

/// A single dynamic value in a jawnql row or JDoc document.
///
/// Object entries are kept sorted by key (canonical in-memory form); the on-disk
/// JDoc representation interns and dictionary-compresses keys, but the value
/// model is identical across storage, planner, executor and the Perl/Python
/// clients. `f64` prevents `Eq`/`Ord` (NaN); float-aware index-key ordering, if
/// needed, is provided by the codec/index layer rather than via `Ord` here.
#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Null,
    Bool(bool),
    Int(i64),
    Float(f64),
    Text(String),
    Bytes(Vec<u8>),
    Array(Vec<Value>),
    /// Sorted by `(String, Value)` key; use [`Value::object_insert`] /
    /// [`Value::object_from`] to maintain canonical sorted + upserted form.
    Object(Vec<(String, Value)>),
    /// Fixed-point decimal (JDoc tag `0x05`).
    Decimal(Decimal),
    /// 128-bit UUID as 16 raw bytes (JDoc tag `0x08`).
    Uuid([u8; 16]),
    /// Epoch milliseconds UTC (JDoc tag `0x09`).
    Time(i64),
}

/// A compact dynamic row: one optional value per column; `None` is SQL NULL.
pub type Row = Vec<Option<Value>>;

/// Empty slice used by the array-iteration helpers for non-arrays.
const EMPTY_VALUES: &[Value] = &[];

impl Value {
    /// Stable codec/wire type tag.
    pub fn tag(&self) -> u8 {
        match self {
            Value::Null => 0,
            Value::Bool(_) => 1,
            Value::Int(_) => 2,
            Value::Float(_) => 3,
            Value::Text(_) => 4,
            Value::Bytes(_) => 5,
            Value::Array(_) => 6,
            Value::Object(_) => 7,
            Value::Decimal(_) => 8,
            Value::Uuid(_) => 9,
            Value::Time(_) => 10,
        }
    }

    pub fn is_null(&self) -> bool {
        matches!(self, Value::Null)
    }

    pub fn as_bool(&self) -> Option<bool> {
        if let Value::Bool(b) = self {
            Some(*b)
        } else {
            None
        }
    }
    pub fn as_i64(&self) -> Option<i64> {
        if let Value::Int(i) = self {
            Some(*i)
        } else {
            None
        }
    }
    /// Integers widen to f64 for numeric contexts; floats pass through.
    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Value::Float(f) => Some(*f),
            Value::Int(i) => Some(*i as f64),
            _ => None,
        }
    }
    pub fn as_str(&self) -> Option<&str> {
        if let Value::Text(s) = self {
            Some(s)
        } else {
            None
        }
    }
    pub fn as_bytes(&self) -> Option<&[u8]> {
        match self {
            Value::Bytes(b) => Some(b.as_slice()),
            Value::Text(s) => Some(s.as_bytes()),
            _ => None,
        }
    }
    pub fn as_array(&self) -> Option<&Vec<Value>> {
        if let Value::Array(a) = self {
            Some(a)
        } else {
            None
        }
    }
    pub fn as_object(&self) -> Option<&Vec<(String, Value)>> {
        if let Value::Object(o) = self {
            Some(o)
        } else {
            None
        }
    }
    pub fn as_decimal(&self) -> Option<Decimal> {
        if let Value::Decimal(d) = self {
            Some(*d)
        } else {
            None
        }
    }
    pub fn as_uuid(&self) -> Option<[u8; 16]> {
        if let Value::Uuid(u) = self {
            Some(*u)
        } else {
            None
        }
    }
    pub fn as_time(&self) -> Option<i64> {
        if let Value::Time(t) = self {
            Some(*t)
        } else {
            None
        }
    }

    /// Sorted object key lookup (binary search).
    pub fn get_key(&self, key: &str) -> Option<&Value> {
        let o = self.as_object()?;
        match o.binary_search_by(|(k, _)| k.as_str().cmp(key)) {
            Ok(i) => Some(&o[i].1),
            Err(_) => None,
        }
    }

    /// Array index lookup.
    pub fn index(&self, i: usize) -> Option<&Value> {
        self.as_array()?.get(i)
    }

    /// Insert or replace an object key, maintaining sorted order and upsert
    /// semantics (last write wins for an existing key).
    pub fn object_insert(obj: &mut Vec<(String, Value)>, key: String, value: Value) {
        match obj.binary_search_by(|(k, _)| k.as_str().cmp(key.as_str())) {
            Ok(i) => obj[i].1 = value,
            Err(i) => obj.insert(i, (key, value)),
        }
    }

    /// Build an object from entries, canonicalizing to sorted + upserted form.
    pub fn object_from(entries: Vec<(String, Value)>) -> Value {
        let mut o: Vec<(String, Value)> = Vec::with_capacity(entries.len());
        for (k, v) in entries {
            Self::object_insert(&mut o, k, v);
        }
        Value::Object(o)
    }

    // -----------------------------------------------------------------------
    // Simple document path interface (JDoc, decision 22).
    //
    // Path syntax (also used by `doc_get(doc, 'a.b')`, `doc->'a.b'`,
    // `doc->'items[0]'`, `json_extract(doc, '$.a.b')`):
    //
    //   "$"            root
    //   "$.a.b"        object keys a then b
    //   "a.b"          the leading "$." may be omitted
    //   "$.items[0]"   array element by zero-based index
    //   "$[\"a.b\"]"   quoted key with dots, spaces or escapes
    //   "$.'a.b'"      single-quoted key accepted too
    //
    // No MariaDB-style COLUMN_CREATE/COLUMN_GET/COLUMN_JSON or column-ID
    // registry is needed: a document is an ordinary `Value` (object, array or
    // scalar) behind a DOCUMENT column and these helpers cover extraction,
    // existence, key listing, array iteration and path updates.
    // -----------------------------------------------------------------------

    /// Resolve a parsed path against this value. Returns `None` when any key or
    /// index is missing or a segment steps through a non-container.
    pub fn resolve_path(&self, segments: &[PathSegment]) -> Option<&Value> {
        let mut cur = self;
        for seg in segments {
            cur = match seg {
                PathSegment::Key(key) => cur.get_key(key)?,
                PathSegment::Index(i) => cur.index(*i)?,
            };
        }
        Some(cur)
    }

    /// `doc_get`: read the value at a path string (`"a.b"`, `"$.a.b"`,
    /// `"items[0]"`, `"$[\"a.b\"]"`). Front ends map `->` / `->>` and
    /// `json_extract` here. An invalid path returns `None`.
    pub fn doc_get(&self, path: &str) -> Option<&Value> {
        let segments = parse_path(path).ok()?;
        self.resolve_path(&segments)
    }

    /// Does the path exist? A present JSON `null` exists; a missing key does not.
    pub fn doc_exists(&self, path: &str) -> bool {
        self.doc_get(path).is_some()
    }

    /// List an object's keys in canonical (UTF-8 byte) order; `None` when this
    /// value is not an object.
    pub fn doc_keys(&self) -> Option<Vec<&str>> {
        self.as_object()
            .map(|o| o.iter().map(|(k, _)| k.as_str()).collect())
    }

    /// List the keys of the object at `path`; `None` when the path is missing
    /// or does not hold an object.
    pub fn doc_keys_at(&self, path: &str) -> Option<Vec<&str>> {
        self.doc_get(path).and_then(|v| v.doc_keys())
    }

    /// Iterate an array's elements in order; an empty iterator for a non-array.
    pub fn doc_array_each(&self) -> std::slice::Iter<'_, Value> {
        match self {
            Value::Array(a) => a.iter(),
            _ => EMPTY_VALUES.iter(),
        }
    }

    /// Iterate the array at `path`; an empty iterator when the path is missing
    /// or does not hold an array (`json_each` streaming rows map here).
    pub fn doc_array_each_at(&self, path: &str) -> std::slice::Iter<'_, Value> {
        self.doc_get(path)
            .map(|v| v.doc_array_each())
            .unwrap_or_else(|| EMPTY_VALUES.iter())
    }

    /// Update the value at `path`, creating missing intermediate objects (or
    /// arrays for the next segment's index) on the way. `""` / `"$"` replaces
    /// the root. Object keys stay in canonical sorted order; an array index
    /// equal to the length appends, a larger index is `IndexOutOfRange`.
    pub fn doc_set(&mut self, path: &str, value: Value) -> Result<(), PathError> {
        let segments = parse_path(path)?;
        set_at_path(self, &segments, value)
    }

    // -----------------------------------------------------------------------
    // Path-index key extraction (JDoc, decision 22; single, compound, unique,
    // partial and array multi-key indexes). The planner owns index selection
    // and predicate evaluation; these helpers produce the typed key entries an
    // index stores for one document.
    // -----------------------------------------------------------------------

    /// Single-value path-index key: the value at `path`, or `Null` when the
    /// path is missing (SQLite `json_extract` yields SQL NULL for a missing
    /// path, which an index stores as the NULL key).
    pub fn doc_index_value(&self, path: &str) -> Value {
        self.doc_get(path).cloned().unwrap_or(Value::Null)
    }

    /// Compound path-index key: one key value per path in order, `Null` for a
    /// missing path.
    pub fn doc_compound_key(&self, paths: &[&str]) -> Vec<Value> {
        paths
            .iter()
            .map(|path| self.doc_index_value(path))
            .collect()
    }

    /// Array multi-key extraction (`json_each` semantics): the array's
    /// elements when the path holds an array (one index entry per element),
    /// the value itself for any other present value, and no entries for a
    /// missing path.
    pub fn doc_multikey_values(&self, path: &str) -> Vec<Value> {
        match self.doc_get(path) {
            None => Vec::new(),
            Some(Value::Array(items)) => items.clone(),
            Some(other) => vec![other.clone()],
        }
    }

    /// Index entries for a path index: single, compound, unique and partial
    /// indexes share this key extraction (unique and partial are planner/index
    /// metadata over these entries). With `multi_key = false` this is one
    /// compound key (`doc_compound_key`); with `multi_key = true` each path
    /// that resolves to an array expands to one entry per element (a cartesian
    /// product across a compound key, and a missing multi-key path yields no
    /// entries).
    pub fn doc_index_entries(&self, paths: &[&str], multi_key: bool) -> Vec<Vec<Value>> {
        if paths.is_empty() {
            return vec![Vec::new()];
        }
        if !multi_key {
            return vec![self.doc_compound_key(paths)];
        }
        let mut entries: Vec<Vec<Value>> = vec![Vec::new()];
        for path in paths {
            let values = self.doc_multikey_values(path);
            if values.is_empty() {
                return Vec::new();
            }
            let mut next = Vec::with_capacity(entries.len() * values.len());
            for entry in &entries {
                for value in &values {
                    let mut combined = entry.clone();
                    combined.push(value.clone());
                    next.push(combined);
                }
            }
            entries = next;
        }
        entries
    }

    /// Remove the value at `path`: an object key is dropped from the canonical
    /// sorted order, an array element is removed and later elements shift
    /// down. Returns the removed value, or `None` when the path is missing.
    /// Removing the document root is `PathError::Invalid`.
    pub fn doc_remove(&mut self, path: &str) -> Result<Option<Value>, PathError> {
        let segments = parse_path(path)?;
        remove_at_path(self, &segments)
    }
}

fn remove_at_path(value: &mut Value, segments: &[PathSegment]) -> Result<Option<Value>, PathError> {
    if segments.is_empty() {
        return Err(PathError::Invalid("cannot remove the document root".into()));
    }
    if segments.len() == 1 {
        return Ok(match &segments[0] {
            PathSegment::Key(key) => match value {
                Value::Object(obj) => {
                    match obj.binary_search_by(|(k, _)| k.as_str().cmp(key.as_str())) {
                        Ok(i) => Some(obj.remove(i).1),
                        Err(_) => None,
                    }
                }
                _ => None,
            },
            PathSegment::Index(index) => match value {
                Value::Array(arr) => {
                    if *index < arr.len() {
                        Some(arr.remove(*index))
                    } else {
                        None
                    }
                }
                _ => None,
            },
        });
    }
    match &segments[0] {
        PathSegment::Key(key) => {
            let Value::Object(obj) = value else {
                return Ok(None);
            };
            match obj.binary_search_by(|(k, _)| k.as_str().cmp(key.as_str())) {
                Ok(i) => remove_at_path(&mut obj[i].1, &segments[1..]),
                Err(_) => Ok(None),
            }
        }
        PathSegment::Index(index) => {
            let Value::Array(arr) = value else {
                return Ok(None);
            };
            match arr.get_mut(*index) {
                Some(child) => remove_at_path(child, &segments[1..]),
                None => Ok(None),
            }
        }
    }
}

fn set_at_path(
    value: &mut Value,
    segments: &[PathSegment],
    new_value: Value,
) -> Result<(), PathError> {
    if segments.is_empty() {
        *value = new_value;
        return Ok(());
    }
    match &segments[0] {
        PathSegment::Key(key) => {
            if !matches!(value, Value::Object(_)) {
                if matches!(value, Value::Null) {
                    *value = Value::Object(Vec::new());
                } else {
                    return Err(PathError::NotContainer);
                }
            }
            let Value::Object(obj) = value else {
                unreachable!("checked object above");
            };
            match obj.binary_search_by(|(k, _)| k.as_str().cmp(key.as_str())) {
                Ok(i) => set_at_path(&mut obj[i].1, &segments[1..], new_value),
                Err(i) => {
                    if segments.len() == 1 {
                        obj.insert(i, (key.clone(), new_value));
                        Ok(())
                    } else {
                        let mut child = match segments[1] {
                            PathSegment::Key(_) => Value::Object(Vec::new()),
                            PathSegment::Index(_) => Value::Array(Vec::new()),
                        };
                        set_at_path(&mut child, &segments[1..], new_value)?;
                        obj.insert(i, (key.clone(), child));
                        Ok(())
                    }
                }
            }
        }
        PathSegment::Index(index) => {
            if matches!(value, Value::Null) {
                *value = Value::Array(Vec::new());
            }
            let Value::Array(arr) = value else {
                return Err(PathError::NotContainer);
            };
            if *index < arr.len() {
                set_at_path(&mut arr[*index], &segments[1..], new_value)
            } else if *index == arr.len() && segments.len() == 1 {
                arr.push(new_value);
                Ok(())
            } else {
                Err(PathError::IndexOutOfRange(*index))
            }
        }
    }
}

impl From<bool> for Value {
    fn from(v: bool) -> Self {
        Value::Bool(v)
    }
}
impl From<i64> for Value {
    fn from(v: i64) -> Self {
        Value::Int(v)
    }
}
impl From<&str> for Value {
    fn from(v: &str) -> Self {
        Value::Text(v.to_string())
    }
}
impl From<String> for Value {
    fn from(v: String) -> Self {
        Value::Text(v)
    }
}
impl From<Vec<u8>> for Value {
    fn from(v: Vec<u8>) -> Self {
        Value::Bytes(v)
    }
}
impl From<Vec<Value>> for Value {
    fn from(v: Vec<Value>) -> Self {
        Value::Array(v)
    }
}
impl From<Decimal> for Value {
    fn from(v: Decimal) -> Self {
        Value::Decimal(v)
    }
}

// ---------------------------------------------------------------------------
// Document path parsing (shared by the simple path API and the JDoc codec's
// partial path reads).
// ---------------------------------------------------------------------------

/// One step of a document path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PathSegment {
    /// Object key (raw UTF-8 bytes; sorted order is UTF-8 byte order).
    Key(String),
    /// Zero-based array index.
    Index(usize),
}

/// Errors from path parsing and path updates.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PathError {
    Invalid(String),
    /// A key or index that does not exist (reserved for callers).
    Missing,
    /// A path segment stepped through a value that is not an object/array.
    NotContainer,
    /// An array index past the end (an index equal to the length appends).
    IndexOutOfRange(usize),
    /// A bounded structural limit was exceeded (depth, key count, ...).
    Limit(String),
}

impl std::fmt::Display for PathError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PathError::Invalid(msg) => write!(f, "invalid document path: {msg}"),
            PathError::Missing => write!(f, "document path is missing"),
            PathError::NotContainer => write!(f, "document path steps through a non-container"),
            PathError::IndexOutOfRange(i) => write!(f, "array index {i} is out of range"),
            PathError::Limit(msg) => write!(f, "document path limit: {msg}"),
        }
    }
}

impl std::error::Error for PathError {}

/// Parse a document path string into segments.
///
/// Accepted forms: `"$"` (root), `"$.a.b"`, `"a.b"`, `"$.items[0]"`,
/// `"items[0]"`, `"$[\"a.b\"]"`, `"$.'a.b'"`. A leading `$` is optional; dots
/// separate keys and `[n]` indexes an array. Quoted keys support `\"`, `\'`,
/// `\\`, `\/`, `\n`, `\r`, `\t`, `\b`, `\f` and `\uXXXX`.
pub fn parse_path(path: &str) -> Result<Vec<PathSegment>, PathError> {
    let bytes = path.as_bytes();
    let len = bytes.len();
    let mut segments = Vec::new();
    let mut i = 0usize;
    if len == 0 {
        return Ok(segments);
    }
    if bytes[0] == b'$' {
        i = 1;
        if i == len {
            return Ok(segments);
        }
        if bytes[i] != b'.' && bytes[i] != b'[' {
            return Err(PathError::Invalid(format!(
                "expected '.' or '[' after '$' at byte {i}"
            )));
        }
    } else if bytes[i] != b'[' {
        let start = i;
        while i < len && bytes[i] != b'.' && bytes[i] != b'[' {
            i += 1;
        }
        let key = std::str::from_utf8(&bytes[start..i])
            .map_err(|_| PathError::Invalid("path is not UTF-8".into()))?;
        segments.push(PathSegment::Key(key.to_string()));
    }
    loop {
        if i >= len {
            break;
        }
        match bytes[i] {
            b'.' => {
                i += 1;
                if i >= len {
                    return Err(PathError::Invalid("trailing '.' in path".into()));
                }
                if bytes[i] == b'"' || bytes[i] == b'\'' {
                    let (key, next) = parse_quoted_key(bytes, i)?;
                    i = next;
                    segments.push(PathSegment::Key(key));
                } else if bytes[i] == b'[' || bytes[i] == b'.' {
                    return Err(PathError::Invalid(format!(
                        "empty key after '.' at byte {i}"
                    )));
                } else {
                    let start = i;
                    while i < len && bytes[i] != b'.' && bytes[i] != b'[' {
                        i += 1;
                    }
                    let key = std::str::from_utf8(&bytes[start..i])
                        .map_err(|_| PathError::Invalid("path is not UTF-8".into()))?;
                    segments.push(PathSegment::Key(key.to_string()));
                }
            }
            b'[' => {
                i += 1;
                if i >= len {
                    return Err(PathError::Invalid("unterminated '['".into()));
                }
                if bytes[i] == b'"' || bytes[i] == b'\'' {
                    let (key, next) = parse_quoted_key(bytes, i)?;
                    i = next;
                    if i >= len || bytes[i] != b']' {
                        return Err(PathError::Invalid("expected ']' after quoted key".into()));
                    }
                    i += 1;
                    segments.push(PathSegment::Key(key));
                } else {
                    let start = i;
                    while i < len && bytes[i] != b']' {
                        i += 1;
                    }
                    if i >= len {
                        return Err(PathError::Invalid("unterminated '['".into()));
                    }
                    let digits = std::str::from_utf8(&bytes[start..i])
                        .map_err(|_| PathError::Invalid("bad array index".into()))?;
                    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
                        return Err(PathError::Invalid(format!("bad array index '{digits}'")));
                    }
                    let index: usize = digits.parse().map_err(|_| {
                        PathError::Invalid(format!("array index '{digits}' is too large"))
                    })?;
                    i += 1;
                    segments.push(PathSegment::Index(index));
                }
            }
            other => {
                return Err(PathError::Invalid(format!(
                    "unexpected byte {} at byte {i}",
                    other as char
                )));
            }
        }
    }
    Ok(segments)
}

fn parse_quoted_key(bytes: &[u8], start: usize) -> Result<(String, usize), PathError> {
    let quote = bytes[start];
    let mut i = start + 1;
    let mut out = String::new();
    while i < bytes.len() {
        let b = bytes[i];
        if b == quote {
            return Ok((out, i + 1));
        }
        if b == b'\\' {
            i += 1;
            if i >= bytes.len() {
                return Err(PathError::Invalid(
                    "unterminated escape in quoted key".into(),
                ));
            }
            match bytes[i] {
                b'"' => out.push('"'),
                b'\'' => out.push('\''),
                b'\\' => out.push('\\'),
                b'/' => out.push('/'),
                b'n' => out.push('\n'),
                b'r' => out.push('\r'),
                b't' => out.push('\t'),
                b'b' => out.push('\u{0008}'),
                b'f' => out.push('\u{000C}'),
                b'u' => {
                    if i + 4 >= bytes.len() {
                        return Err(PathError::Invalid("short \\u escape in quoted key".into()));
                    }
                    let hex = std::str::from_utf8(&bytes[i + 1..i + 5])
                        .map_err(|_| PathError::Invalid("bad \\u escape in quoted key".into()))?;
                    let code = u32::from_str_radix(hex, 16)
                        .map_err(|_| PathError::Invalid("bad \\u escape in quoted key".into()))?;
                    let ch = char::from_u32(code).ok_or_else(|| {
                        PathError::Invalid("invalid \\u scalar in quoted key".into())
                    })?;
                    out.push(ch);
                    i += 4;
                }
                other => {
                    return Err(PathError::Invalid(format!(
                        "unknown escape \\{} in quoted key",
                        other as char
                    )));
                }
            }
            i += 1;
            continue;
        }
        let rest = std::str::from_utf8(&bytes[i..])
            .map_err(|_| PathError::Invalid("path is not UTF-8".into()))?;
        let ch = rest.chars().next().expect("non-empty UTF-8 slice");
        out.push(ch);
        i += ch.len_utf8();
    }
    Err(PathError::Invalid("unterminated quoted key".into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-types");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn build_version_carries_the_repository_version() {
        assert!(!BUILD_VERSION.is_empty());
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        if let Ok(text) = std::fs::read_to_string(root.join("VERSION")) {
            assert_eq!(BUILD_VERSION, text.trim());
        }
    }
}

#[cfg(test)]
mod value_tests {
    use super::*;

    #[test]
    fn tags_and_null() {
        assert_eq!(Value::Null.tag(), 0);
        assert!(Value::Null.is_null());
        assert!(!Value::Bool(true).is_null());
        assert_eq!(Value::from(1i64).tag(), 2);
        assert_eq!(Value::from("x").tag(), 4);
    }

    #[test]
    fn scalar_accessors_and_widening() {
        assert_eq!(Value::Bool(true).as_bool(), Some(true));
        assert_eq!(Value::Int(7).as_i64(), Some(7));
        assert_eq!(Value::Int(7).as_f64(), Some(7.0));
        assert_eq!(Value::Float(1.5).as_f64(), Some(1.5));
        assert_eq!(Value::from("hi").as_str(), Some("hi"));
        assert_eq!(Value::from(vec![1u8, 2]).as_bytes(), Some(&[1u8, 2][..]));
        assert_eq!(Value::Int(1).as_str(), None);
    }

    #[test]
    fn array_index_and_constructors() {
        let a = Value::from(vec![Value::Int(1), Value::from("two")]);
        assert_eq!(a.as_array().map(|v| v.len()), Some(2));
        assert_eq!(a.index(0).and_then(|v| v.as_i64()), Some(1));
        assert_eq!(a.index(1).and_then(|v| v.as_str()), Some("two"));
        assert_eq!(a.index(9), None);
    }

    #[test]
    fn object_is_sorted_upsert_and_lookup() {
        // Unsorted entries with a duplicate "a" key; object_from canonicalizes.
        let v = Value::object_from(vec![
            ("c".to_string(), Value::Int(3)),
            ("a".to_string(), Value::Int(1)),
            ("b".to_string(), Value::Int(2)),
            ("a".to_string(), Value::Int(10)),
        ]);
        let o = v.as_object().expect("object");
        let keys: Vec<&str> = o.iter().map(|(k, _)| k.as_str()).collect();
        assert_eq!(keys, vec!["a", "b", "c"]);
        // Last write for a duplicate key wins.
        assert_eq!(v.get_key("a").and_then(|x| x.as_i64()), Some(10));
        assert_eq!(v.get_key("b").and_then(|x| x.as_i64()), Some(2));
        assert_eq!(v.get_key("missing"), None);

        // Mutable insert keeps sorted order and upserts.
        let mut obj = Vec::new();
        Value::object_insert(&mut obj, "z".to_string(), Value::Int(9));
        Value::object_insert(&mut obj, "m".to_string(), Value::Int(5));
        Value::object_insert(&mut obj, "z".to_string(), Value::Int(99));
        let keys: Vec<&str> = obj.iter().map(|(k, _)| k.as_str()).collect();
        assert_eq!(keys, vec!["m", "z"]);
        assert_eq!(obj[1].1.as_i64(), Some(99));
    }

    #[test]
    fn row_alias_carries_optional_columns() {
        let row: Row = vec![Some(Value::Int(1)), None, Some(Value::from("x"))];
        assert_eq!(row.len(), 3);
        assert!(row[1].as_ref().map_or(true, |v| v.is_null()));
        assert_eq!(row[2].as_ref().and_then(|v| v.as_str()), Some("x"));
    }
}

#[cfg(test)]
mod typed_value_tests {
    use super::*;

    #[test]
    fn decimal_is_canonicalized() {
        // Trailing decimal zeros strip by lowering scale.
        let d = Decimal::new(2, false, 1230);
        assert_eq!(
            d,
            Decimal {
                scale: 1,
                negative: false,
                magnitude: 123
            }
        );
        // Zero always has scale 0, positive sign, magnitude 0.
        assert_eq!(
            Decimal::new(3, true, 0),
            Decimal {
                scale: 0,
                negative: false,
                magnitude: 0
            }
        );
        // Whole-number trailing zeros are not decimal zeros; kept when scale is 0.
        assert_eq!(
            Decimal::new(0, false, 1200),
            Decimal {
                scale: 0,
                negative: false,
                magnitude: 1200
            }
        );
        // Negative non-zero keeps its sign.
        assert_eq!(
            Decimal::new(2, true, 150),
            Decimal {
                scale: 1,
                negative: true,
                magnitude: 15
            }
        );
        assert_eq!(Value::Decimal(d).tag(), 8);
        assert_eq!(Value::Uuid([7u8; 16]).tag(), 9);
        assert_eq!(Value::Time(1_700_000_000_000).tag(), 10);
        assert_eq!(Value::from(d).as_decimal(), Some(d));
        assert_eq!(Value::Uuid([7u8; 16]).as_uuid(), Some([7u8; 16]));
        assert_eq!(Value::Time(42).as_time(), Some(42));
    }
}

#[cfg(test)]
mod path_tests {
    use super::*;

    fn sample() -> Value {
        Value::object_from(vec![
            (
                "items".to_string(),
                Value::Array(vec![
                    Value::object_from(vec![
                        ("id".to_string(), Value::Int(1)),
                        ("name".to_string(), Value::from("one")),
                    ]),
                    Value::object_from(vec![("id".to_string(), Value::Int(2))]),
                ]),
            ),
            (
                "a.b".to_string(),
                Value::object_from(vec![("c".to_string(), Value::from("dot"))]),
            ),
            ("n".to_string(), Value::Null),
        ])
    }

    #[test]
    fn parse_path_syntax() {
        assert_eq!(parse_path(""), Ok(vec![]));
        assert_eq!(parse_path("$"), Ok(vec![]));
        assert_eq!(
            parse_path("$.a.b"),
            Ok(vec![
                PathSegment::Key("a".into()),
                PathSegment::Key("b".into())
            ])
        );
        assert_eq!(
            parse_path("a.b"),
            Ok(vec![
                PathSegment::Key("a".into()),
                PathSegment::Key("b".into())
            ])
        );
        assert_eq!(
            parse_path("$.items[0].name"),
            Ok(vec![
                PathSegment::Key("items".into()),
                PathSegment::Index(0),
                PathSegment::Key("name".into())
            ])
        );
        assert_eq!(
            parse_path("$[\"a.b\"].c"),
            Ok(vec![
                PathSegment::Key("a.b".into()),
                PathSegment::Key("c".into())
            ])
        );
        assert_eq!(
            parse_path("$.'a.b'"),
            Ok(vec![PathSegment::Key("a.b".into())])
        );
        assert_eq!(
            parse_path("$[\"q\\\"uote\"]"),
            Ok(vec![PathSegment::Key("q\"uote".into())])
        );
        assert!(parse_path("$.a.").is_err());
        assert!(parse_path("$..b").is_err());
        assert!(parse_path("$[x]").is_err());
        assert!(parse_path("$[-1]").is_err());
        assert!(parse_path("$x").is_err());
    }

    #[test]
    fn doc_get_exists_keys_and_array_each() {
        let doc = sample();
        assert_eq!(
            doc.doc_get("$.items[0].name").and_then(|v| v.as_str()),
            Some("one")
        );
        assert_eq!(doc.doc_get("items[1].id").and_then(|v| v.as_i64()), Some(2));
        assert_eq!(
            doc.doc_get("$[\"a.b\"].c").and_then(|v| v.as_str()),
            Some("dot")
        );
        assert_eq!(doc.doc_get("$"), Some(&doc));
        // A present null exists; a missing key does not.
        assert!(doc.doc_exists("n"));
        assert!(doc.doc_get("n").map(|v| v.is_null()).unwrap_or(false));
        assert!(!doc.doc_exists("missing"));
        assert_eq!(doc.doc_get("items[9]"), None);
        assert_eq!(doc.doc_get("items.x"), None);
        // Keys are returned in canonical sorted order.
        let keys = doc.doc_keys().expect("object");
        assert_eq!(keys, vec!["a.b", "items", "n"]);
        assert_eq!(doc.doc_keys_at("items[0]"), Some(vec!["id", "name"]));
        assert_eq!(doc.doc_keys_at("items[0].id"), None);
        // array_each streams elements.
        let ids: Vec<i64> = doc
            .doc_array_each_at("items")
            .filter_map(|v| v.get_key("id").and_then(|x| x.as_i64()))
            .collect();
        assert_eq!(ids, vec![1, 2]);
        assert_eq!(doc.doc_array_each().count(), 0);
        assert_eq!(doc.doc_array_each_at("missing").count(), 0);
    }

    #[test]
    fn doc_set_updates_and_creates_paths() {
        let mut doc = sample();
        doc.doc_set("items[0].name", Value::from("uno")).unwrap();
        assert_eq!(
            doc.doc_get("items[0].name").and_then(|v| v.as_str()),
            Some("uno")
        );
        // Replaces a root key's value and keeps keys sorted.
        doc.doc_set("$[\"a.b\"].c", Value::from("updated")).unwrap();
        assert_eq!(
            doc.doc_get("$[\"a.b\"].c").and_then(|v| v.as_str()),
            Some("updated")
        );
        // Creates missing intermediate objects.
        doc.doc_set("new.deep.key", Value::Int(5)).unwrap();
        assert_eq!(
            doc.doc_get("new.deep.key").and_then(|v| v.as_i64()),
            Some(5)
        );
        let keys = doc.doc_keys().unwrap();
        assert_eq!(keys, vec!["a.b", "items", "n", "new"]);
        // Appends when the index equals the length; rejects a larger index.
        doc.doc_set(
            "items[2]",
            Value::object_from(vec![("id".to_string(), Value::Int(3))]),
        )
        .unwrap();
        assert_eq!(doc.doc_array_each_at("items").count(), 3);
        assert_eq!(
            doc.doc_set("items[4]", Value::Null),
            Err(PathError::IndexOutOfRange(4))
        );
        // A Null intermediate is promoted to the container the path needs.
        doc.doc_set("n.x", Value::Int(7)).unwrap();
        assert_eq!(doc.doc_get("n.x").and_then(|v| v.as_i64()), Some(7));
        // Stepping through a non-null scalar errors.
        assert_eq!(
            doc.doc_set("items[0].id.x", Value::Int(1)),
            Err(PathError::NotContainer)
        );
        // Root replacement.
        let mut root = Value::Int(1);
        root.doc_set("$", Value::from("replaced")).unwrap();
        assert_eq!(root, Value::from("replaced"));
        // Invalid path propagates.
        assert!(matches!(
            doc.doc_set("items[", Value::Null),
            Err(PathError::Invalid(_))
        ));
    }

    #[test]
    fn doc_index_keys_single_compound_and_multikey() {
        let doc = sample();
        // Single path: present value, missing path is the NULL key.
        assert_eq!(doc.doc_index_value("items[0].name"), Value::from("one"));
        assert_eq!(doc.doc_index_value("missing"), Value::Null);
        // Compound key keeps path order and uses NULL for missing parts.
        assert_eq!(
            doc.doc_compound_key(&["items[1].id", "missing", "items[0].name"]),
            vec![Value::Int(2), Value::Null, Value::from("one")]
        );
        // Multi-key extraction: array elements, scalar as one key, missing as none.
        assert_eq!(
            doc.doc_multikey_values("items"),
            vec![
                Value::object_from(vec![
                    ("id".to_string(), Value::Int(1)),
                    ("name".to_string(), Value::from("one")),
                ]),
                Value::object_from(vec![("id".to_string(), Value::Int(2))]),
            ]
        );
        assert_eq!(
            doc.doc_multikey_values("items[0].name"),
            vec![Value::from("one")]
        );
        assert!(doc.doc_multikey_values("missing").is_empty());
        // Non-multi-key entries: exactly one compound key.
        assert_eq!(
            doc.doc_index_entries(&["items[1].id"], false),
            vec![vec![Value::Int(2)]]
        );
        // Multi-key entries: one entry per array element, compound paths expand
        // by cartesian product across array-valued paths.
        assert_eq!(
            doc.doc_index_entries(&["items[0].id", "items[1].id"], true),
            vec![vec![Value::Int(1), Value::Int(2)]]
        );
        let tagged = Value::object_from(vec![(
            "tags".to_string(),
            Value::Array(vec![Value::from("a"), Value::from("b")]),
        )]);
        assert_eq!(
            tagged.doc_index_entries(&["tags"], true),
            vec![vec![Value::from("a")], vec![Value::from("b")]]
        );
        // A missing multi-key path yields no entries for the whole compound key.
        assert_eq!(
            tagged.doc_index_entries(&["tags", "missing", "tags"], true),
            Vec::<Vec<Value>>::new()
        );
        assert!(doc
            .doc_index_entries(&["missing", "items"], true)
            .is_empty());
        assert_eq!(doc.doc_index_entries(&[], true), vec![Vec::<Value>::new()]);
    }

    #[test]
    fn doc_remove_keeps_canonical_order_and_shifts_arrays() {
        let mut doc = sample();
        // Key removal from an object.
        assert_eq!(doc.doc_remove("n"), Ok(Some(Value::Null)));
        assert!(!doc.doc_exists("n"));
        assert_eq!(doc.doc_remove("n"), Ok(None));
        // Nested key removal and quoting for dotted keys.
        assert_eq!(doc.doc_remove("$[\"a.b\"].c"), Ok(Some(Value::from("dot"))));
        assert!(!doc.doc_exists("$[\"a.b\"].c"));
        assert_eq!(doc.doc_keys_at("$[\"a.b\"]"), Some(Vec::<&str>::new()));
        // Array element removal shifts later elements down.
        assert_eq!(
            doc.doc_remove("items[0].name"),
            Ok(Some(Value::from("one")))
        );
        assert_eq!(doc.doc_remove("items[0]").map(|v| v.is_some()), Ok(true));
        assert_eq!(doc.doc_array_each_at("items").count(), 1);
        assert_eq!(doc.doc_get("items[0].id").and_then(|v| v.as_i64()), Some(2));
        // Out-of-range or non-container paths remove nothing.
        assert_eq!(doc.doc_remove("items[9]"), Ok(None));
        assert_eq!(doc.doc_remove("items[0].id.deep"), Ok(None));
        // Root removal is refused.
        assert!(matches!(doc.doc_remove("$"), Err(PathError::Invalid(_))));
    }
}
