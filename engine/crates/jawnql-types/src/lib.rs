//! jawnql-types: the shared value and type vocabulary for the jawnql sealed engine.
//!
//! Slice 0d is the modular-workspace skeleton (docs/jawnql.md decision 16 and the
//! "Modular workspace and build" section). Later slices fill in the canonical JDoc
//! value model, catalog/table identifiers and the typed logical query IR here.
//! Keeping those types in one dependency-free crate lets the codec, page, storage,
//! transaction and query crates share them without depending on one another.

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
// Canonical dynamic value model (query-core foundation, slice 703 part 1).
//
// Std-only in-memory type shared by rows and JDoc documents (docs/jawnql.md
// decisions 4, 22, 23). The on-disk JDoc binary layout, key dictionary,
// compression and the NULL-bitmap / varint / off-page row encoding land with
// codec + page + storage; here we fix the value vocabulary, object
// canonicalization (sorted keys) and accessors every later crate shares.
// ---------------------------------------------------------------------------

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
}

/// A compact dynamic row: one optional value per column; `None` is SQL NULL.
pub type Row = Vec<Option<Value>>;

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
