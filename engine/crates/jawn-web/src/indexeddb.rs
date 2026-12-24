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
use std::fs;
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::runtime::{JsError, JsRuntime, JsValue};

const MAX_KEY_BYTES: usize = 1024;
const IDB_MAGIC: &[u8] = b"JWIDB1";
const MAX_IDB_FILE_BYTES: usize = 64 * 1024 * 1024;
const MAX_IDB_COUNT: usize = 1_000_000;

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

    /// Persist every origin's databases and records to `path` atomically (temp
    /// file + rename) in a versioned binary format; returns the record count.
    pub fn save_to_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let (out, count) = {
            let root = self.lock();
            encode_indexeddb(&root)
        };
        let path = path.as_ref();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        let file_name = path
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "indexeddb".to_string());
        let temp = path.with_file_name(format!(
            ".{file_name}.{}.{nanos}.tmp",
            std::process::id()
        ));
        if let Err(error) = fs::write(&temp, &out) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        if let Err(error) = fs::rename(&temp, path) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        Ok(count)
    }

    /// Replace the live IndexedDB contents with the file at `path`; a malformed
    /// or truncated file returns `InvalidData` without changing current entries.
    pub fn load_from_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let bytes = fs::read(path)?;
        if bytes.len() > MAX_IDB_FILE_BYTES {
            return Err(invalid_data("indexeddb file is too large"));
        }
        let (loaded, count) = decode_indexeddb(&bytes)?;
        *self.lock() = loaded;
        Ok(count)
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
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_open_database",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let existed = db.databases(&scope).iter().any(|existing| existing == &name);
                db.open(&scope, &name, &[])
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(existed))
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_create_store",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let auto_increment = match args.get(2) {
                    Some(JsValue::Bool(flag)) => *flag,
                    Some(JsValue::Number(number)) => *number != 0.0,
                    _ => false,
                };
                let key_path = args
                    .get(3)
                    .and_then(JsValue::as_str)
                    .unwrap_or("")
                    .to_string();
                let mut options = StoreOptions::new();
                if !key_path.is_empty() {
                    options = options.key_path(&key_path);
                }
                if auto_increment {
                    options = options.auto_increment();
                }
                db.open(&scope, &name, &[(&store, options)])
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_databases",
            Box::new(move |_args| Ok(JsValue::String(json_array(&db.databases(&scope))))),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_stores",
            Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let stores = db.store_names(&scope, &name).unwrap_or_default();
                Ok(JsValue::String(json_array(&stores)))
            }),
        )?;
        runtime.eval(INDEXEDDB_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript that exposes the host functions as the synchronous `jawnosIDB`
/// helper and the asynchronous `indexedDB` API (`open`, `deleteDatabase`,
/// `databases`, `transaction(...).objectStore(...).put/add/get/delete/clear/`
/// `count/getAllKeys/getAll`) over promise-scheduled requests.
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

  function asyncRequest(tx, work) {
    var req = {
      result: undefined,
      error: null,
      readyState: 'pending',
      source: null,
      transaction: tx || null,
      onsuccess: null,
      onerror: null,
      onupgradeneeded: null,
      addEventListener: function (type, handler) {
        if (type === 'success') this.onsuccess = handler;
        else if (type === 'error') this.onerror = handler;
        else if (type === 'upgradeneeded') this.onupgradeneeded = handler;
      },
      removeEventListener: function () {}
    };
    Promise.resolve().then(function () {
      try {
        var result;
        try {
          result = work(req);
        } finally {
          if (tx) { tx._pending -= 1; tx._settle(); }
        }
        req.result = result;
        req.readyState = 'done';
        if (typeof req.onsuccess === 'function') req.onsuccess.call(req, { target: req });
      } catch (error) {
        req.error = { name: error && error.name ? String(error.name) : 'Error', message: String(error && error.message || error) };
        req.readyState = 'done';
        if (typeof req.onerror === 'function') req.onerror.call(req, { target: req });
      }
    });
    return req;
  }

  function parseStored(raw) {
    if (raw === null || raw === undefined) return undefined;
    try { return JSON.parse(String(raw)); } catch (error) { return String(raw); }
  }

  function serializeValue(value) {
    if (value === undefined) return 'null';
    return JSON.stringify(value);
  }

  function Database(name, version) {
    this.name = String(name);
    this.version = version || 1;
    this.objectStoreNames = {
      contains: function (store) {
        try {
          var names = JSON.parse(String(__jawn_idb_stores(String(name))));
          return names.indexOf(String(store)) >= 0;
        } catch (error) {
          return false;
        }
      }
    };
  }
  Database.prototype.createObjectStore = function (store, options) {
    options = options || {};
    var keyPath = options.keyPath;
    __jawn_idb_create_store(
      this.name, String(store), !!options.autoIncrement,
      keyPath === undefined || keyPath === null ? '' : String(keyPath)
    );
    return { name: String(store), keyPath: keyPath === undefined ? null : keyPath };
  };
  Database.prototype.deleteObjectStore = function () { return undefined; };
  Database.prototype.close = function () { return undefined; };
  Database.prototype.transaction = function (stores, mode) {
    var db = this;
    var tx = {
      mode: mode || 'readonly',
      oncomplete: null,
      onerror: null,
      onabort: null,
      _pending: 0,
      _done: false
    };
    tx._settle = function () {
      if (tx._pending !== 0 || tx._done) return;
      tx._done = true;
      Promise.resolve().then(function () {
        if (typeof tx.oncomplete === 'function') tx.oncomplete.call(tx, { target: tx });
      });
    };
    tx.objectStore = function (store) { return new TransactionStore(db, String(store), tx); };
    tx.abort = function () { tx._done = true; };
    tx.commit = function () { tx._settle(); };
    Promise.resolve().then(function () { tx._settle(); });
    return tx;
  };

  function TransactionStore(db, store, tx) {
    this._db = db;
    this._store = store;
    this._tx = tx;
    this.name = store;
  }
  TransactionStore.prototype._run = function (work) {
    this._tx._pending += 1;
    return asyncRequest(this._tx, work);
  };
  TransactionStore.prototype.put = function (value, key) {
    var db = this._db.name, store = this._store;
    return this._run(function () {
      return __jawn_idb_put(db, store, key === undefined || key === null ? null : String(key), serializeValue(value));
    });
  };
  TransactionStore.prototype.add = function (value, key) {
    var db = this._db.name, store = this._store;
    return this._run(function () {
      return __jawn_idb_add(db, store, key === undefined || key === null ? null : String(key), serializeValue(value));
    });
  };
  TransactionStore.prototype.get = function (key) {
    var db = this._db.name, store = this._store;
    return this._run(function () {
      return parseStored(__jawn_idb_get(db, store, String(key)));
    });
  };
  TransactionStore.prototype.delete = function (key) {
    var db = this._db.name, store = this._store;
    return this._run(function () { return __jawn_idb_delete(db, store, String(key)); });
  };
  TransactionStore.prototype.clear = function () {
    var db = this._db.name, store = this._store;
    return this._run(function () { return __jawn_idb_clear(db, store); });
  };
  TransactionStore.prototype.count = function () {
    var db = this._db.name, store = this._store;
    return this._run(function () { return __jawn_idb_count(db, store); });
  };
  TransactionStore.prototype.getAllKeys = function () {
    var db = this._db.name, store = this._store;
    return this._run(function () {
      return JSON.parse(String(__jawn_idb_keys(db, store)));
    });
  };
  TransactionStore.prototype.getAll = function () {
    var db = this._db.name, store = this._store;
    return this._run(function () {
      var entries = JSON.parse(String(__jawn_idb_entries(db, store)));
      return entries.map(function (pair) { return parseStored(pair[1]); });
    });
  };

  globalThis.indexedDB = {
    open: function (name, version) {
      if (version !== undefined && (typeof version !== 'number' || !isFinite(version) || version < 1)) {
        throw new TypeError('version must be a positive number');
      }
      return asyncRequest(null, function (req) {
        var existed = __jawn_idb_open_database(String(name));
        var db = new Database(name, version);
        if (!existed) {
          req.result = db;
          if (typeof req.onupgradeneeded === 'function') {
            req.onupgradeneeded.call(req, { target: req, oldVersion: 0, newVersion: db.version });
          }
        }
        return db;
      });
    },
    deleteDatabase: function (name) {
      return asyncRequest(null, function () { return __jawn_idb_delete_database(String(name)); });
    },
    databases: function () {
      return Promise.resolve(JSON.parse(String(__jawn_idb_databases())).map(function (name) {
        return { name: name, version: 1 };
      }));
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

fn invalid_data(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn write_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn write_u64(out: &mut Vec<u8>, value: u64) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn write_str(out: &mut Vec<u8>, value: &str) {
    write_u32(out, value.len() as u32);
    out.extend_from_slice(value.as_bytes());
}

fn encode_indexeddb(root: &BTreeMap<String, BTreeMap<String, Database>>) -> (Vec<u8>, usize) {
    let mut out = Vec::new();
    out.extend_from_slice(IDB_MAGIC);
    let mut records = 0usize;
    write_u32(&mut out, root.len() as u32);
    for (origin, databases) in root {
        write_str(&mut out, origin);
        write_u32(&mut out, databases.len() as u32);
        for (database_name, database) in databases {
            write_str(&mut out, database_name);
            write_u32(&mut out, database.stores.len() as u32);
            for (store_name, store) in &database.stores {
                write_str(&mut out, store_name);
                match &store.key_path {
                    Some(path) => {
                        out.push(1);
                        write_str(&mut out, path);
                    }
                    None => out.push(0),
                }
                out.push(if store.auto_increment { 1 } else { 0 });
                write_u64(&mut out, store.next_key);
                write_u32(&mut out, store.records.len() as u32);
                for (key, value) in &store.records {
                    write_str(&mut out, key);
                    write_str(&mut out, value);
                    records += 1;
                }
            }
        }
    }
    (out, records)
}

struct Reader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, length: usize) -> io::Result<&'a [u8]> {
        if self.pos.checked_add(length).map_or(true, |end| end > self.bytes.len()) {
            return Err(invalid_data("indexeddb file is truncated"));
        }
        let slice = &self.bytes[self.pos..self.pos + length];
        self.pos += length;
        Ok(slice)
    }

    fn u8(&mut self) -> io::Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn u32(&mut self) -> io::Result<u32> {
        let bytes = self.take(4)?;
        Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn u64(&mut self) -> io::Result<u64> {
        let bytes = self.take(8)?;
        Ok(u64::from_le_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        ]))
    }

    fn count(&mut self) -> io::Result<usize> {
        let value = self.u32()? as usize;
        if value > MAX_IDB_COUNT {
            return Err(invalid_data("indexeddb file count is too large"));
        }
        Ok(value)
    }

    fn string(&mut self) -> io::Result<String> {
        let length = self.u32()? as usize;
        let bytes = self.take(length)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| invalid_data("indexeddb string is not UTF-8"))
    }
}

fn decode_indexeddb(
    bytes: &[u8],
) -> io::Result<(BTreeMap<String, BTreeMap<String, Database>>, usize)> {
    if !bytes.starts_with(IDB_MAGIC) {
        return Err(invalid_data("indexeddb file has the wrong magic"));
    }
    let mut reader = Reader {
        bytes: &bytes[IDB_MAGIC.len()..],
        pos: 0,
    };
    let origin_count = reader.count()?;
    let mut root = BTreeMap::new();
    let mut records = 0usize;
    for _ in 0..origin_count {
        let origin = reader.string()?;
        let database_count = reader.count()?;
        let mut databases = BTreeMap::new();
        for _ in 0..database_count {
            let database_name = reader.string()?;
            let store_count = reader.count()?;
            let mut stores = BTreeMap::new();
            for _ in 0..store_count {
                let store_name = reader.string()?;
                let key_path = match reader.u8()? {
                    0 => None,
                    1 => Some(reader.string()?),
                    _ => return Err(invalid_data("indexeddb key_path flag is invalid")),
                };
                let auto_increment = match reader.u8()? {
                    0 => false,
                    1 => true,
                    _ => return Err(invalid_data("indexeddb auto_increment flag is invalid")),
                };
                let next_key = reader.u64()?;
                let record_count = reader.count()?;
                let mut store_records = BTreeMap::new();
                for _ in 0..record_count {
                    let key = reader.string()?;
                    let value = reader.string()?;
                    store_records.insert(key, value);
                    records += 1;
                }
                stores.insert(
                    store_name,
                    ObjectStore {
                        key_path,
                        auto_increment,
                        next_key,
                        records: store_records,
                    },
                );
            }
            databases.insert(database_name, Database { stores });
        }
        root.insert(origin, databases);
    }
    if reader.pos != reader.bytes.len() {
        return Err(invalid_data("indexeddb file has trailing bytes"));
    }
    Ok((root, records))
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
        assert!(runtime.evals.iter().any(|script| script.contains("globalThis.indexedDB")));
        assert!(runtime.evals.iter().any(|script| script.contains("createObjectStore")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("getAllKeys")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("onupgradeneeded")));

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
        assert_eq!(
            runtime
                .call_global("__jawn_idb_open_database", &["fresh".into()])
                .unwrap(),
            JsValue::Bool(false),
            "a new database reports existed=false"
        );
        assert_eq!(
            runtime
                .call_global("__jawn_idb_open_database", &["fresh".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global(
                "__jawn_idb_create_store",
                &["fresh".into(), "kv".into(), true.into(), "".into()],
            )
            .unwrap();
        assert_eq!(
            runtime.call_global("__jawn_idb_databases", &[]).unwrap(),
            JsValue::String("[\"fresh\",\"notes\"]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_idb_stores", &["fresh".into()])
                .unwrap(),
            JsValue::String("[\"kv\"]".into())
        );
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

    fn temp_indexeddb_path(tag: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "jawn-web-indexeddb-{tag}-{}-{}.bin",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|elapsed| elapsed.as_nanos())
                .unwrap_or(0)
        ))
    }

    #[test]
    fn indexeddb_persists_to_disk_and_loads_back() {
        let db = IndexedDb::new();
        db.open(
            ORIGIN,
            "notes",
            &[("notes", StoreOptions::new().key_path("id").auto_increment())],
        )
        .unwrap();
        db.put(ORIGIN, "notes", "notes", None, "first").unwrap();
        db.put(ORIGIN, "notes", "notes", Some("custom"), "second")
            .unwrap();
        db.open(
            "https://other.com",
            "settings",
            &[("kv", StoreOptions::new())],
        )
        .unwrap();
        db.put("https://other.com", "settings", "kv", Some("theme"), "dark")
            .unwrap();
        let path = temp_indexeddb_path("roundtrip");
        assert_eq!(db.save_to_path(&path).unwrap(), 3);
        let loaded = IndexedDb::new();
        assert_eq!(loaded.load_from_path(&path).unwrap(), 3);
        assert_eq!(loaded.databases(ORIGIN), vec!["notes"]);
        assert_eq!(loaded.store_names(ORIGIN, "notes").unwrap(), vec!["notes"]);
        assert_eq!(
            loaded.entries(ORIGIN, "notes", "notes").unwrap(),
            vec![
                ("1".to_string(), "first".to_string()),
                ("custom".to_string(), "second".to_string()),
            ]
        );
        assert_eq!(
            loaded
                .get("https://other.com", "settings", "kv", "theme")
                .unwrap()
                .as_deref(),
            Some("dark")
        );
        assert_eq!(
            loaded.put(ORIGIN, "notes", "notes", None, "third").unwrap(),
            "2",
            "auto-increment state persists across the round trip"
        );
        let page = Page::parse("<p>hi</p>");
        page.indexeddb.load_from_path(&path).unwrap();
        assert_eq!(
            page.save_indexeddb(&path).unwrap(),
            3,
            "page helpers save and load IndexedDB"
        );
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn corrupt_indexeddb_files_are_rejected_without_touching_state() {
        let db = IndexedDb::new();
        db.open(ORIGIN, "app", &[("kv", StoreOptions::new())])
            .unwrap();
        db.put(ORIGIN, "app", "kv", Some("theme"), "dark")
            .unwrap();
        let path = temp_indexeddb_path("bad");
        std::fs::write(&path, b"not an indexeddb file").unwrap();
        let error = db.load_from_path(&path).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
        assert_eq!(
            db.get(ORIGIN, "app", "kv", "theme").unwrap().as_deref(),
            Some("dark"),
            "a failed load keeps existing records"
        );
        let valid = temp_indexeddb_path("truncated");
        db.save_to_path(&valid).unwrap();
        let mut bytes = std::fs::read(&valid).unwrap();
        bytes.truncate(bytes.len() - 1);
        std::fs::write(&valid, bytes).unwrap();
        let error = db.load_from_path(&valid).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
        assert_eq!(
            db.get(ORIGIN, "app", "kv", "theme").unwrap().as_deref(),
            Some("dark")
        );
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(&valid);
    }
}
