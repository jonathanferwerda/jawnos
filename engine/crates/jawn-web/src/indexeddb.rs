//! Origin-scoped IndexedDB core for `jawn-web` (A5).
//!
//! Databases belong to an origin and hold named object stores of key/value
//! records. Keys and values are opaque strings at this seam (the JS shim
//! stores JSON text), keys are validated and ordered, and a store may be
//! configured to auto-generate keys. `add` refuses an existing key while `put`
//! replaces it. Host functions (`__jawn_idb_*`) expose the core to page script
//! and `INDEXEDDB_SHIM_JS` installs a small synchronous `jawnosIDB` helper;
//! the full asynchronous `indexedDB` API shim follows.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::runtime::{JsError, JsRuntime, JsValue};

const MAX_KEY_BYTES: usize = 1024;

/// Options for one object store when a database is opened.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StoreOptions {
    pub key_path: Option<String>,
    pub auto_increment: bool,
}

impl StoreOptions {
    pub fn new() -> StoreOptions {
        StoreOptions::default()
    }

    pub fn key_path(mut self, path: &str) -> StoreOptions {
        self.key_path = Some(path.to_string());
        self
    }

    pub fn auto_increment(mut self) -> StoreOptions {
        self.auto_increment = true;
        self
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum IndexedDbError {
    DatabaseNotFound(String),
    StoreNotFound(String),
    KeyRequired,
    InvalidKey(String),
    KeyExists(String),
}

impl fmt::Display for IndexedDbError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            IndexedDbError::DatabaseNotFound(name) => {
                write!(f, "indexeddb database not found: {name}")
            }
            IndexedDbError::StoreNotFound(name) => {
                write!(f, "indexeddb object store not found: {name}")
            }
            IndexedDbError::KeyRequired => {
                f.write_str("indexeddb store does not auto-generate keys")
            }
            IndexedDbError::InvalidKey(key) => write!(f, "invalid indexeddb key: {key:?}"),
            IndexedDbError::KeyExists(key) => {
                write!(f, "indexeddb key already exists: {key}")
            }
        }
    }
}

impl std::error::Error for IndexedDbError {}

#[derive(Debug, Default, Clone)]
struct ObjectStore {
    key_path: Option<String>,
    auto_increment: bool,
    next_key: u64,
    records: BTreeMap<String, String>,
}

#[derive(Debug, Default, Clone)]
struct Database {
    stores: BTreeMap<String, ObjectStore>,
}

/// Origin-scoped IndexedDB databases; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct IndexedDb {
    inner: Arc<Mutex<BTreeMap<String, BTreeMap<String, Database>>>>,
}

impl IndexedDb {
    pub fn new() -> IndexedDb {
        IndexedDb::default()
    }

    fn lock(&self) -> MutexGuard<'_, BTreeMap<String, BTreeMap<String, Database>>> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Open (create or reuse) `name` for `origin`, adding any missing stores.
    pub fn open(
        &self,
        origin: &str,
        name: &str,
        stores: &[(&str, StoreOptions)],
    ) -> Result<(), IndexedDbError> {
        let mut root = self.lock();
        let databases = root.entry(origin.to_string()).or_default();
        let database = databases.entry(name.to_string()).or_default();
        for (store_name, options) in stores {
            database
                .stores
                .entry(store_name.to_string())
                .or_insert_with(|| ObjectStore {
                    key_path: options.key_path.clone(),
                    auto_increment: options.auto_increment,
                    next_key: 1,
                    records: BTreeMap::new(),
                });
        }
        Ok(())
    }

    /// Delete `name` for `origin`; returns whether it existed.
    pub fn delete_database(&self, origin: &str, name: &str) -> bool {
        let mut root = self.lock();
        let Some(databases) = root.get_mut(origin) else {
            return false;
        };
        let removed = databases.remove(name).is_some();
        if databases.is_empty() {
            root.remove(origin);
        }
        removed
    }

    /// Database names for `origin`, sorted.
    pub fn databases(&self, origin: &str) -> Vec<String> {
        self.lock()
            .get(origin)
            .map_or_else(Vec::new, |databases| databases.keys().cloned().collect())
    }

    /// Object-store names for a database, sorted.
    pub fn store_names(&self, origin: &str, db: &str) -> Result<Vec<String>, IndexedDbError> {
        let root = self.lock();
        let database = root
            .get(origin)
            .and_then(|databases| databases.get(db))
            .ok_or_else(|| IndexedDbError::DatabaseNotFound(db.to_string()))?;
        Ok(database.stores.keys().cloned().collect())
    }

    /// Store `value` under `key` (or a generated key), replacing a record at
    /// the same key. Returns the resolved key.
    pub fn put(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        key: Option<&str>,
        value: &str,
    ) -> Result<String, IndexedDbError> {
        self.write(origin, db, store, key, value, false)
    }

    /// Store `value` under `key`, refusing to replace an existing record.
    pub fn add(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        key: Option<&str>,
        value: &str,
    ) -> Result<String, IndexedDbError> {
        self.write(origin, db, store, key, value, true)
    }

    fn write(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        key: Option<&str>,
        value: &str,
        reject_existing: bool,
    ) -> Result<String, IndexedDbError> {
        let mut root = self.lock();
        let database = root
            .get_mut(origin)
            .and_then(|databases| databases.get_mut(db))
            .ok_or_else(|| IndexedDbError::DatabaseNotFound(db.to_string()))?;
        let store = database
            .stores
            .get_mut(store)
            .ok_or_else(|| IndexedDbError::StoreNotFound(store.to_string()))?;
        let resolved = match key {
            Some(key) => {
                validate_key(key)?;
                key.to_string()
            }
            None => {
                if !store.auto_increment {
                    return Err(IndexedDbError::KeyRequired);
                }
                let mut next = store.next_key.max(1);
                while store.records.contains_key(&next.to_string()) {
                    next += 1;
                }
                store.next_key = next + 1;
                next.to_string()
            }
        };
        if reject_existing && store.records.contains_key(&resolved) {
            return Err(IndexedDbError::KeyExists(resolved));
        }
        store.records.insert(resolved.clone(), value.to_string());
        Ok(resolved)
    }

    pub fn get(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        key: &str,
    ) -> Result<Option<String>, IndexedDbError> {
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref.records.get(key).cloned())
    }

    /// Delete one record; returns whether it existed.
    pub fn delete(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        key: &str,
    ) -> Result<bool, IndexedDbError> {
        let mut root = self.lock();
        let store_ref = lookup_mut(&mut root, origin, db, store)?;
        Ok(store_ref.records.remove(key).is_some())
    }

    /// Remove every record in a store; returns the count removed.
    pub fn clear(&self, origin: &str, db: &str, store: &str) -> Result<usize, IndexedDbError> {
        let mut root = self.lock();
        let store_ref = lookup_mut(&mut root, origin, db, store)?;
        let removed = store_ref.records.len();
        store_ref.records.clear();
        Ok(removed)
    }

    /// All keys in a store, sorted.
    pub fn keys(
        &self,
        origin: &str,
        db: &str,
        store: &str,
    ) -> Result<Vec<String>, IndexedDbError> {
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref.records.keys().cloned().collect())
    }

    /// All `(key, value)` records in a store, ordered by key.
    pub fn entries(
        &self,
        origin: &str,
        db: &str,
        store: &str,
    ) -> Result<Vec<(String, String)>, IndexedDbError> {
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref
            .records
            .iter()
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect())
    }

    pub fn count(&self, origin: &str, db: &str, store: &str) -> Result<usize, IndexedDbError> {
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref.records.len())
    }

    /// Register the `__jawn_idb_*` host functions for `origin` and evaluate
    /// `INDEXEDDB_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        origin: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_open",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                db.open(&scope, &name, &[(&store, StoreOptions::new().auto_increment())])
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_delete_database",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                Ok(JsValue::Bool(db.delete_database(&scope, &name)))
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_put",
            Box::new(move |args| idb_write(&db, &scope, args, false)),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_add",
            Box::new(move |args| idb_write(&db, &scope, args, true)),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_get",
            Box::new(move |args| {
                let (name, store, key) = get_args(args)?;
                match db
                    .get(&scope, &name, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?
                {
                    Some(value) => Ok(JsValue::String(value)),
                    None => Ok(JsValue::Null),
                }
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_delete",
            Box::new(move |args| {
                let (name, store, key) = get_args(args)?;
                let removed = db
                    .delete(&scope, &name, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(removed))
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_clear",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let removed = db
                    .clear(&scope, &name, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(removed as f64))
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_count",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let count = db
                    .count(&scope, &name, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(count as f64))
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_keys",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let keys = db
                    .keys(&scope, &name, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(json_array(&keys)))
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_entries",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let entries = db
                    .entries(&scope, &name, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let pairs: Vec<String> = entries
                    .iter()
                    .map(|(key, value)| format!("[{},{}]", json_quote(key), json_quote(value)))
                    .collect();
                Ok(JsValue::String(format!("[{}]", pairs.join(","))))
            }),
        )?;
        runtime.eval(INDEXEDDB_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript that exposes the host functions as a small synchronous helper.
/// The full asynchronous `indexedDB` API shim follows.
pub const INDEXEDDB_SHIM_JS: &str = r#"
(function () {
  globalThis.jawnosIDB = {
    open: function (db, store) { __jawn_idb_open(String(db), String(store)); },
    remove: function (db) { return __jawn_idb_delete_database(String(db)); },
    put: function (db, store, key, value) {
      return __jawn_idb_put(
        String(db), String(store),
        key === undefined || key === null ? null : String(key), String(value)
      );
    },
    add: function (db, store, key, value) {
      return __jawn_idb_add(
        String(db), String(store),
        key === undefined || key === null ? null : String(key), String(value)
      );
    },
    get: function (db, store, key) {
      return __jawn_idb_get(String(db), String(store), String(key));
    },
    delete: function (db, store, key) {
      return __jawn_idb_delete(String(db), String(store), String(key));
    },
    clear: function (db, store) { return __jawn_idb_clear(String(db), String(store)); },
    count: function (db, store) { return __jawn_idb_count(String(db), String(store)); },
    keys: function (db, store) {
      return JSON.parse(__jawn_idb_keys(String(db), String(store)));
    },
    entries: function (db, store) {
      return JSON.parse(__jawn_idb_entries(String(db), String(store)));
    }
  };
})();
"#;

fn validate_key(key: &str) -> Result<(), IndexedDbError> {
    if key.is_empty() || key.len() > MAX_KEY_BYTES {
        return Err(IndexedDbError::InvalidKey(key.to_string()));
    }
    Ok(())
}

fn lookup<'a>(
    root: &'a BTreeMap<String, BTreeMap<String, Database>>,
    origin: &str,
    db: &str,
    store: &str,
) -> Result<&'a ObjectStore, IndexedDbError> {
    root.get(origin)
        .and_then(|databases| databases.get(db))
        .ok_or_else(|| IndexedDbError::DatabaseNotFound(db.to_string()))?
        .stores
        .get(store)
        .ok_or_else(|| IndexedDbError::StoreNotFound(store.to_string()))
}

fn lookup_mut<'a>(
    root: &'a mut BTreeMap<String, BTreeMap<String, Database>>,
    origin: &str,
    db: &str,
    store: &str,
) -> Result<&'a mut ObjectStore, IndexedDbError> {
    root.get_mut(origin)
        .and_then(|databases| databases.get_mut(db))
        .ok_or_else(|| IndexedDbError::DatabaseNotFound(db.to_string()))?
        .stores
        .get_mut(store)
        .ok_or_else(|| IndexedDbError::StoreNotFound(store.to_string()))
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    match value {
        Some(JsValue::String(text)) => Ok(text.clone()),
        Some(JsValue::Number(number)) => Ok(number.to_string()),
        _ => Err(JsError::new(format!("{what} must be a string"))),
    }
}

fn key_arg(value: Option<&JsValue>) -> Result<Option<String>, JsError> {
    match value {
        None | Some(JsValue::Null) | Some(JsValue::Undefined) => Ok(None),
        Some(JsValue::String(text)) => Ok(Some(text.clone())),
        Some(JsValue::Number(number)) => Ok(Some(number.to_string())),
        _ => Err(JsError::new(
            "indexeddb key must be a string, number or null",
        )),
    }
}

fn idb_write(
    db: &IndexedDb,
    origin: &str,
    args: &[JsValue],
    add: bool,
) -> Result<JsValue, JsError> {
    let name = string_arg(args.first(), "indexeddb database name")?;
    let store = string_arg(args.get(1), "indexeddb store name")?;
    let key = key_arg(args.get(2))?;
    let value = string_arg(args.get(3), "indexeddb value")?;
    let resolved = if add {
        db.add(origin, &name, &store, key.as_deref(), &value)
    } else {
        db.put(origin, &name, &store, key.as_deref(), &value)
    }
    .map_err(|error| JsError::new(error.to_string()))?;
    Ok(JsValue::String(resolved))
}

fn get_args(args: &[JsValue]) -> Result<(String, String, String), JsError> {
    let name = string_arg(args.first(), "indexeddb database name")?;
    let store = string_arg(args.get(1), "indexeddb store name")?;
    let key = string_arg(args.get(2), "indexeddb key")?;
    Ok((name, store, key))
}

fn json_quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn json_array(items: &[String]) -> String {
    let quoted: Vec<String> = items.iter().map(|item| json_quote(item)).collect();
    format!("[{}]", quoted.join(","))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::Page;

    const ORIGIN: &str = "https://example.com";

    #[test]
    fn indexeddb_stores_records_per_origin_and_database() {
        let db = IndexedDb::new();
        db.open(
            ORIGIN,
            "notes",
            &[("notes", StoreOptions::new().key_path("id").auto_increment())],
        )
        .unwrap();
        assert_eq!(db.databases(ORIGIN), vec!["notes"]);
        assert_eq!(db.store_names(ORIGIN, "notes").unwrap(), vec!["notes"]);

        let first = db.put(ORIGIN, "notes", "notes", None, "first").unwrap();
        assert_eq!(first, "1");
        let custom = db
            .add(ORIGIN, "notes", "notes", Some("custom"), "second")
            .unwrap();
        assert_eq!(custom, "custom");
        assert_eq!(
            db.get(ORIGIN, "notes", "notes", "1").unwrap().as_deref(),
            Some("first")
        );
        assert_eq!(
            db.keys(ORIGIN, "notes", "notes").unwrap(),
            vec!["1".to_string(), "custom".to_string()]
        );
        assert_eq!(
            db.entries(ORIGIN, "notes", "notes").unwrap(),
            vec![
                ("1".to_string(), "first".to_string()),
                ("custom".to_string(), "second".to_string()),
            ]
        );
        assert_eq!(db.count(ORIGIN, "notes", "notes").unwrap(), 2);

        assert_eq!(
            db.add(ORIGIN, "notes", "notes", Some("custom"), "third"),
            Err(IndexedDbError::KeyExists("custom".to_string()))
        );
        db.put(ORIGIN, "notes", "notes", Some("custom"), "updated")
            .unwrap();
        assert_eq!(
            db.get(ORIGIN, "notes", "notes", "custom").unwrap().as_deref(),
            Some("updated")
        );
        assert!(db.delete(ORIGIN, "notes", "notes", "1").unwrap());
        assert!(!db.delete(ORIGIN, "notes", "notes", "1").unwrap());

        // Auto-increment continues past used keys, even after a delete.
        assert_eq!(
            db.put(ORIGIN, "notes", "notes", None, "third").unwrap(),
            "2"
        );

        assert_eq!(
            db.get("https://other.com", "notes", "notes", "custom"),
            Err(IndexedDbError::DatabaseNotFound("notes".to_string()))
        );
        assert_eq!(
            db.put(ORIGIN, "notes", "missing", Some("k"), "v"),
            Err(IndexedDbError::StoreNotFound("missing".to_string()))
        );
        assert_eq!(
            db.put(ORIGIN, "notes", "notes", Some(""), "v"),
            Err(IndexedDbError::InvalidKey(String::new()))
        );

        db.open(ORIGIN, "manual", &[("kv", StoreOptions::new())])
            .unwrap();
        assert_eq!(
            db.put(ORIGIN, "manual", "kv", None, "v"),
            Err(IndexedDbError::KeyRequired)
        );
        assert_eq!(db.clear(ORIGIN, "manual", "kv").unwrap(), 0);

        // Origins are isolated and databases can be deleted.
        assert!(db.databases("https://other.com").is_empty());
        assert!(db.delete_database(ORIGIN, "notes"));
        assert!(!db.delete_database(ORIGIN, "notes"));
        assert_eq!(db.databases(ORIGIN), vec!["manual"]);
    }

    #[test]
    fn indexeddb_host_functions_cross_the_runtime_seam() {
        let db = IndexedDb::new();
        let mut runtime = RecordingRuntime::new();
        db.install_host_functions(ORIGIN, &mut runtime).unwrap();
        assert!(runtime.evals.iter().any(|script| script.contains("jawnosIDB")));

        runtime
            .call_global(
                "__jawn_idb_open",
                &["notes".into(), "notes".into()],
            )
            .unwrap();
        let key = runtime
            .call_global(
                "__jawn_idb_put",
                &[
                    "notes".into(),
                    "notes".into(),
                    JsValue::Null,
                    "hello".into(),
                ],
            )
            .unwrap();
        assert_eq!(key, JsValue::String("1".into()));
        let value = runtime
            .call_global(
                "__jawn_idb_get",
                &["notes".into(), "notes".into(), "1".into()],
            )
            .unwrap();
        assert_eq!(value, JsValue::String("hello".into()));
        let keys = runtime
            .call_global("__jawn_idb_keys", &["notes".into(), "notes".into()])
            .unwrap();
        assert_eq!(keys, JsValue::String("[\"1\"]".into()));
        let entries = runtime
            .call_global("__jawn_idb_entries", &["notes".into(), "notes".into()])
            .unwrap();
        assert_eq!(entries, JsValue::String("[[\"1\",\"hello\"]]".into()));
        let count = runtime
            .call_global("__jawn_idb_count", &["notes".into(), "notes".into()])
            .unwrap();
        assert_eq!(count, JsValue::Number(1.0));
        let removed = runtime
            .call_global(
                "__jawn_idb_delete",
                &["notes".into(), "notes".into(), "1".into()],
            )
            .unwrap();
        assert_eq!(removed, JsValue::Bool(true));
        assert!(runtime
            .call_global("__jawn_idb_get", &["missing".into(), "notes".into(), "1".into()])
            .is_err());
    }

    #[test]
    fn page_indexeddb_round_trips_through_the_page_api() {
        let page = Page::parse("<p>hi</p>");
        page.indexeddb
            .open("https://example.com", "app", &[("kv", StoreOptions::new())])
            .unwrap();
        page.indexeddb
            .put("https://example.com", "app", "kv", Some("theme"), "dark")
            .unwrap();
        assert_eq!(
            page.indexeddb
                .get("https://example.com", "app", "kv", "theme")
                .unwrap()
                .as_deref(),
            Some("dark")
        );
        let mut runtime = RecordingRuntime::new();
        page.install_indexeddb_host_functions("https://example.com/page", &mut runtime)
            .unwrap();
        let value = runtime
            .call_global(
                "__jawn_idb_get",
                &["app".into(), "kv".into(), "theme".into()],
            )
            .unwrap();
        assert_eq!(value, JsValue::String("dark".into()));
        assert!(page
            .install_indexeddb_host_functions("not a url", &mut runtime)
            .is_err());
    }
}
