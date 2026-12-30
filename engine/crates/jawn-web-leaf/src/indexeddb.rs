//! Origin-scoped IndexedDB core for `jawn-web` (A5).
//!
//! Databases belong to an origin and hold named object stores of key/value
//! records. Keys and values are opaque strings at this seam (the JS shim
//! stores JSON text), keys are validated and ordered, and a store may be
//! configured to auto-generate keys. `add` refuses an existing key while `put`
//! replaces it. Host functions (`__jawn_idb_*`) expose the core to page script
//! and `INDEXEDDB_SHIM_JS` installs a small synchronous `jawnosIDB` helper
//! and the asynchronous `indexedDB` API shim (`open`/`deleteDatabase`,
//! `IDBRequest`/`IDBTransaction`/`IDBObjectStore`/`IDBIndex` with
//! `onsuccess`/`onerror`/`onupgradeneeded`). `IndexedDbPolicy` mirrors the
//! house storage policy so a refused origin or an ephemeral profile keeps the
//! policy refusal on both surfaces (A4.12).

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::fs;
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::runtime::{JsError, JsRuntime, JsValue};

const MAX_KEY_BYTES: usize = 1024;
const IDB_MAGIC: &[u8] = b"JWIDB2";
const IDB_MAGIC_V1: &[u8] = b"JWIDB1";
const MAX_IDB_FILE_BYTES: usize = 64 * 1024 * 1024;
const MAX_IDB_COUNT: usize = 1_000_000;

/// A secondary index on one object store: a JSON key path and whether
/// duplicate index keys are refused.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IndexSpec {
    pub name: String,
    pub key_path: String,
    pub unique: bool,
}

/// An inclusive/exclusive range of secondary-index keys.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct KeyRange {
    pub lower: Option<String>,
    pub upper: Option<String>,
    pub lower_inclusive: bool,
    pub upper_inclusive: bool,
}

impl KeyRange {
    /// A range matching exactly `key`.
    pub fn only(key: &str) -> KeyRange {
        KeyRange {
            lower: Some(key.to_string()),
            upper: Some(key.to_string()),
            lower_inclusive: true,
            upper_inclusive: true,
        }
    }

    /// A range from `key` upward.
    pub fn lower_bound(key: &str, inclusive: bool) -> KeyRange {
        KeyRange {
            lower: Some(key.to_string()),
            upper: None,
            lower_inclusive: inclusive,
            upper_inclusive: false,
        }
    }

    /// A range up to `key`.
    pub fn upper_bound(key: &str, inclusive: bool) -> KeyRange {
        KeyRange {
            lower: None,
            upper: Some(key.to_string()),
            lower_inclusive: false,
            upper_inclusive: inclusive,
        }
    }

    /// A bounded range between `lower` and `upper`.
    pub fn bound(
        lower: &str,
        upper: &str,
        lower_inclusive: bool,
        upper_inclusive: bool,
    ) -> KeyRange {
        KeyRange {
            lower: Some(lower.to_string()),
            upper: Some(upper.to_string()),
            lower_inclusive,
            upper_inclusive,
        }
    }

    /// Whether `key` falls inside the range.
    pub fn contains(&self, key: &str) -> bool {
        if let Some(lower) = &self.lower {
            if key < lower.as_str() || (!self.lower_inclusive && key == lower.as_str()) {
                return false;
            }
        }
        if let Some(upper) = &self.upper {
            if key > upper.as_str() || (!self.upper_inclusive && key == upper.as_str()) {
                return false;
            }
        }
        true
    }
}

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
    IndexExists(String),
    IndexNotFound(String),
    Constraint(String),
    TransactionNotFound(u64),
    TransactionAborted(u64),
    NotAllowed(String),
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
            IndexedDbError::IndexExists(name) => {
                write!(f, "indexeddb index already exists: {name}")
            }
            IndexedDbError::IndexNotFound(name) => {
                write!(f, "indexeddb index not found: {name}")
            }
            IndexedDbError::Constraint(message) => {
                write!(f, "indexeddb constraint failed: {message}")
            }
            IndexedDbError::TransactionNotFound(id) => {
                write!(f, "indexeddb transaction not found: {id}")
            }
            IndexedDbError::TransactionAborted(id) => {
                write!(f, "indexeddb transaction was aborted: {id}")
            }
            IndexedDbError::NotAllowed(origin) => {
                write!(f, "indexeddb refused: {origin} storage is not allowed")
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
    indexes: BTreeMap<String, IndexSpec>,
}

#[derive(Debug, Default, Clone)]
struct Database {
    stores: BTreeMap<String, ObjectStore>,
}

/// IndexedDB's view of the house storage policy (A4.12): persistent storage
/// is refused when the profile forbids local storage (ephemeral/strict), and
/// an origin allowlist narrows which origins may hold databases. An empty
/// `allowed_origins` admits every origin, mirroring `StoragePolicy`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IndexedDbPolicy {
    pub allow_persistent: bool,
    pub allowed_origins: Vec<String>,
}

impl Default for IndexedDbPolicy {
    fn default() -> IndexedDbPolicy {
        IndexedDbPolicy::permissive()
    }
}

impl IndexedDbPolicy {
    /// Every origin, persistent storage allowed.
    pub fn permissive() -> IndexedDbPolicy {
        IndexedDbPolicy {
            allow_persistent: true,
            allowed_origins: Vec::new(),
        }
    }

    /// The house default: persistent storage, every origin until a profile
    /// narrows it.
    pub fn house() -> IndexedDbPolicy {
        IndexedDbPolicy::permissive()
    }

    /// Session-only profiles (localStorage refused) refuse IndexedDB too.
    pub fn ephemeral() -> IndexedDbPolicy {
        IndexedDbPolicy {
            allow_persistent: false,
            allowed_origins: Vec::new(),
        }
    }

    /// No persistent storage at all.
    pub fn strict() -> IndexedDbPolicy {
        IndexedDbPolicy::ephemeral()
    }

    pub fn allow_origin(mut self, origin: &str) -> IndexedDbPolicy {
        self.allowed_origins.push(origin.to_string());
        self
    }

    pub fn allows_origin(&self, origin: &str) -> bool {
        self.allow_persistent
            && (self.allowed_origins.is_empty()
                || self.allowed_origins.iter().any(|allowed| allowed == origin))
    }
}

/// Origin-scoped IndexedDB databases; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct IndexedDb {
    inner: Arc<Mutex<BTreeMap<String, BTreeMap<String, Database>>>>,
    transactions: Arc<Mutex<BTreeMap<u64, TransactionState>>>,
    next_tx: Arc<Mutex<u64>>,
    policy: Arc<Mutex<IndexedDbPolicy>>,
}

#[derive(Debug, Clone)]
struct TransactionState {
    origin: String,
    db: String,
    database: Database,
    stores: BTreeSet<String>,
    aborted: bool,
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

    fn lock_tx(&self) -> MutexGuard<'_, BTreeMap<u64, TransactionState>> {
        self.transactions
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// The IndexedDB storage policy currently enforced.
    pub fn policy(&self) -> IndexedDbPolicy {
        self.policy
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .clone()
    }

    /// Set the storage policy IndexedDB enforces for every origin.
    pub fn set_policy(&self, policy: IndexedDbPolicy) {
        *self.policy.lock().unwrap_or_else(|poison| poison.into_inner()) = policy;
    }

    fn check_origin(&self, origin: &str) -> Result<(), IndexedDbError> {
        if self.policy().allows_origin(origin) {
            Ok(())
        } else {
            Err(IndexedDbError::NotAllowed(origin.to_string()))
        }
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
        self.check_origin(origin)?;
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
                    indexes: BTreeMap::new(),
                });
        }
        Ok(())
    }

    /// Delete `name` for `origin`; returns whether it existed.
    pub fn delete_database(&self, origin: &str, name: &str) -> bool {
        if self.check_origin(origin).is_err() {
            return false;
        }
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
        if self.check_origin(origin).is_err() {
            return Vec::new();
        }
        self.lock()
            .get(origin)
            .map_or_else(Vec::new, |databases| databases.keys().cloned().collect())
    }

    /// Remove an object store and its records/indexes; returns whether it existed.
    pub fn delete_store(
        &self,
        origin: &str,
        db: &str,
        store: &str,
    ) -> Result<bool, IndexedDbError> {
        self.check_origin(origin)?;
        let mut root = self.lock();
        let database = root
            .get_mut(origin)
            .and_then(|databases| databases.get_mut(db))
            .ok_or_else(|| IndexedDbError::DatabaseNotFound(db.to_string()))?;
        Ok(database.stores.remove(store).is_some())
    }

    /// Object-store names for a database, sorted.
    pub fn store_names(&self, origin: &str, db: &str) -> Result<Vec<String>, IndexedDbError> {
        self.check_origin(origin)?;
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
        self.check_origin(origin)?;
        let mut root = self.lock();
        let database = root
            .get_mut(origin)
            .and_then(|databases| databases.get_mut(db))
            .ok_or_else(|| IndexedDbError::DatabaseNotFound(db.to_string()))?;
        write_into_database(database, store, key, value, reject_existing)
    }

    /// Start a staged transaction over `stores` (empty means every store).
    pub fn begin_transaction(
        &self,
        origin: &str,
        db: &str,
        stores: &[&str],
    ) -> Result<u64, IndexedDbError> {
        self.check_origin(origin)?;
        let database = {
            let root = self.lock();
            root.get(origin)
                .and_then(|databases| databases.get(db))
                .cloned()
                .ok_or_else(|| IndexedDbError::DatabaseNotFound(db.to_string()))?
        };
        for store in stores {
            if !database.stores.contains_key(*store) {
                return Err(IndexedDbError::StoreNotFound(store.to_string()));
            }
        }
        let id = {
            let mut next = self
                .next_tx
                .lock()
                .unwrap_or_else(|poison| poison.into_inner());
            let id = *next;
            *next += 1;
            id
        };
        self.lock_tx().insert(
            id,
            TransactionState {
                origin: origin.to_string(),
                db: db.to_string(),
                database,
                stores: stores.iter().map(|store| store.to_string()).collect(),
                aborted: false,
            },
        );
        Ok(id)
    }

    fn tx_mut(
        &self,
        tx_id: u64,
    ) -> Result<MutexGuard<'_, BTreeMap<u64, TransactionState>>, IndexedDbError> {
        let mut txs = self.lock_tx();
        let Some(tx) = txs.get(&tx_id) else {
            return Err(IndexedDbError::TransactionNotFound(tx_id));
        };
        if tx.aborted {
            return Err(IndexedDbError::TransactionAborted(tx_id));
        }
        Ok(txs)
    }

    fn store_in_tx<'a>(
        tx: &'a mut TransactionState,
        store: &str,
    ) -> Result<&'a mut ObjectStore, IndexedDbError> {
        if !tx.stores.is_empty() && !tx.stores.contains(store) {
            return Err(IndexedDbError::StoreNotFound(store.to_string()));
        }
        tx.database
            .stores
            .get_mut(store)
            .ok_or_else(|| IndexedDbError::StoreNotFound(store.to_string()))
    }

    pub fn transaction_put(
        &self,
        tx_id: u64,
        store: &str,
        key: Option<&str>,
        value: &str,
        reject_existing: bool,
    ) -> Result<String, IndexedDbError> {
        let mut txs = self.tx_mut(tx_id)?;
        let tx = txs.get_mut(&tx_id).expect("checked transaction");
        if !tx.stores.is_empty() && !tx.stores.contains(store) {
            return Err(IndexedDbError::StoreNotFound(store.to_string()));
        }
        write_into_database(&mut tx.database, store, key, value, reject_existing)
    }

    pub fn transaction_get(
        &self,
        tx_id: u64,
        store: &str,
        key: &str,
    ) -> Result<Option<String>, IndexedDbError> {
        let mut txs = self.tx_mut(tx_id)?;
        let tx = txs.get_mut(&tx_id).expect("checked transaction");
        let store = Self::store_in_tx(tx, store)?;
        Ok(store.records.get(key).cloned())
    }

    pub fn transaction_get_key(
        &self,
        tx_id: u64,
        store: &str,
        key: &str,
    ) -> Result<Option<String>, IndexedDbError> {
        Ok(self
            .transaction_get(tx_id, store, key)?
            .map(|_| key.to_string()))
    }

    pub fn transaction_delete(
        &self,
        tx_id: u64,
        store: &str,
        key: &str,
    ) -> Result<bool, IndexedDbError> {
        let mut txs = self.tx_mut(tx_id)?;
        let tx = txs.get_mut(&tx_id).expect("checked transaction");
        let store = Self::store_in_tx(tx, store)?;
        Ok(store.records.remove(key).is_some())
    }

    pub fn transaction_clear(&self, tx_id: u64, store: &str) -> Result<usize, IndexedDbError> {
        let mut txs = self.tx_mut(tx_id)?;
        let tx = txs.get_mut(&tx_id).expect("checked transaction");
        let store = Self::store_in_tx(tx, store)?;
        let removed = store.records.len();
        store.records.clear();
        Ok(removed)
    }

    pub fn transaction_count(&self, tx_id: u64, store: &str) -> Result<usize, IndexedDbError> {
        let mut txs = self.tx_mut(tx_id)?;
        let tx = txs.get_mut(&tx_id).expect("checked transaction");
        Ok(Self::store_in_tx(tx, store)?.records.len())
    }

    pub fn transaction_keys(&self, tx_id: u64, store: &str) -> Result<Vec<String>, IndexedDbError> {
        let mut txs = self.tx_mut(tx_id)?;
        let tx = txs.get_mut(&tx_id).expect("checked transaction");
        Ok(Self::store_in_tx(tx, store)?
            .records
            .keys()
            .cloned()
            .collect())
    }

    pub fn transaction_entries(
        &self,
        tx_id: u64,
        store: &str,
    ) -> Result<Vec<(String, String)>, IndexedDbError> {
        let mut txs = self.tx_mut(tx_id)?;
        let tx = txs.get_mut(&tx_id).expect("checked transaction");
        Ok(Self::store_in_tx(tx, store)?
            .records
            .iter()
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect())
    }

    /// Commit a staged transaction, replacing the live database state.
    pub fn commit_transaction(&self, tx_id: u64) -> Result<bool, IndexedDbError> {
        let tx = self
            .lock_tx()
            .remove(&tx_id)
            .ok_or(IndexedDbError::TransactionNotFound(tx_id))?;
        if tx.aborted {
            return Ok(false);
        }
        self.check_origin(&tx.origin)?;
        let mut root = self.lock();
        root.entry(tx.origin)
            .or_default()
            .insert(tx.db, tx.database);
        Ok(true)
    }

    /// Abort a staged transaction, discarding every staged change.
    pub fn abort_transaction(&self, tx_id: u64) -> Result<bool, IndexedDbError> {
        let mut txs = self.lock_tx();
        let Some(mut tx) = txs.remove(&tx_id) else {
            return Err(IndexedDbError::TransactionNotFound(tx_id));
        };
        tx.aborted = true;
        Ok(true)
    }

    pub fn get(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        key: &str,
    ) -> Result<Option<String>, IndexedDbError> {
        self.check_origin(origin)?;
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
        self.check_origin(origin)?;
        let mut root = self.lock();
        let store_ref = lookup_mut(&mut root, origin, db, store)?;
        Ok(store_ref.records.remove(key).is_some())
    }

    /// Remove every record in a store; returns the count removed.
    pub fn clear(&self, origin: &str, db: &str, store: &str) -> Result<usize, IndexedDbError> {
        self.check_origin(origin)?;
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
        self.check_origin(origin)?;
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
        self.check_origin(origin)?;
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref
            .records
            .iter()
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect())
    }

    pub fn count(&self, origin: &str, db: &str, store: &str) -> Result<usize, IndexedDbError> {
        self.check_origin(origin)?;
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref.records.len())
    }

    /// `(key, value)` records whose primary key falls in `range`, ordered by key.
    pub fn entries_in_range(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        range: &KeyRange,
    ) -> Result<Vec<(String, String)>, IndexedDbError> {
        self.check_origin(origin)?;
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref
            .records
            .iter()
            .filter(|(key, _)| range.contains(key))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect())
    }

    /// Primary keys in `range`, ordered by key.
    pub fn keys_in_range(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        range: &KeyRange,
    ) -> Result<Vec<String>, IndexedDbError> {
        Ok(self
            .entries_in_range(origin, db, store, range)?
            .into_iter()
            .map(|(key, _)| key)
            .collect())
    }

    /// How many records have a primary key in `range`.
    pub fn count_range(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        range: &KeyRange,
    ) -> Result<usize, IndexedDbError> {
        Ok(self.entries_in_range(origin, db, store, range)?.len())
    }

    /// The primary key if a record exists at `key` (`getKey`).
    pub fn get_key(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        key: &str,
    ) -> Result<Option<String>, IndexedDbError> {
        self.check_origin(origin)?;
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref
            .records
            .get_key_value(key)
            .map(|(found, _)| found.clone()))
    }

    /// The primary key of the first record whose index key equals `key`.
    pub fn index_get_key(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        index: &str,
        key: &str,
    ) -> Result<Option<String>, IndexedDbError> {
        Ok(self
            .index_entries(origin, db, store, index, &KeyRange::only(key))?
            .into_iter()
            .next()
            .map(|(_, primary, _)| primary))
    }

    /// Add a secondary index on `store`. Refuses a duplicate index name and a
    /// unique index whose key path already repeats among existing records.
    pub fn create_index(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        name: &str,
        key_path: &str,
        unique: bool,
    ) -> Result<IndexSpec, IndexedDbError> {
        if name.is_empty() || name.len() > MAX_KEY_BYTES {
            return Err(IndexedDbError::InvalidKey(name.to_string()));
        }
        if key_path.is_empty() || key_path.len() > MAX_KEY_BYTES {
            return Err(IndexedDbError::InvalidKey(key_path.to_string()));
        }
        self.check_origin(origin)?;
        let mut root = self.lock();
        let store_ref = lookup_mut(&mut root, origin, db, store)?;
        if store_ref.indexes.contains_key(name) {
            return Err(IndexedDbError::IndexExists(name.to_string()));
        }
        let spec = IndexSpec {
            name: name.to_string(),
            key_path: key_path.to_string(),
            unique,
        };
        if unique {
            let mut seen: BTreeMap<String, String> = BTreeMap::new();
            for (primary, value) in &store_ref.records {
                if let Some(index_key) = index_key_for(value, key_path) {
                    if let Some(other) = seen.get(&index_key) {
                        return Err(IndexedDbError::Constraint(format!(
                            "duplicate key {index_key:?} for unique index {name} (records {other} and {primary})"
                        )));
                    }
                    seen.insert(index_key, primary.clone());
                }
            }
        }
        store_ref.indexes.insert(name.to_string(), spec.clone());
        Ok(spec)
    }

    /// Remove a secondary index; returns whether it existed.
    pub fn delete_index(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        name: &str,
    ) -> Result<bool, IndexedDbError> {
        self.check_origin(origin)?;
        let mut root = self.lock();
        let store_ref = lookup_mut(&mut root, origin, db, store)?;
        Ok(store_ref.indexes.remove(name).is_some())
    }

    /// The secondary indexes on a store, sorted by name.
    pub fn index_specs(
        &self,
        origin: &str,
        db: &str,
        store: &str,
    ) -> Result<Vec<IndexSpec>, IndexedDbError> {
        self.check_origin(origin)?;
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        Ok(store_ref.indexes.values().cloned().collect())
    }

    /// `(index_key, primary_key, value)` entries for `index` within `range`,
    /// ordered by index key then primary key. Records whose value lacks the
    /// index's key path are not indexed.
    pub fn index_entries(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        index: &str,
        range: &KeyRange,
    ) -> Result<Vec<(String, String, String)>, IndexedDbError> {
        self.check_origin(origin)?;
        let root = self.lock();
        let store_ref = lookup(&root, origin, db, store)?;
        let spec = index_spec(store_ref, index)?;
        let mut hits: Vec<(String, String, String)> = Vec::new();
        for (primary, value) in &store_ref.records {
            if let Some(index_key) = index_key_for(value, &spec.key_path) {
                if range.contains(&index_key) {
                    hits.push((index_key, primary.clone(), value.clone()));
                }
            }
        }
        hits.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
        Ok(hits)
    }

    /// The index keys of entries in `range`, in index-key order.
    pub fn index_keys(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        index: &str,
        range: &KeyRange,
    ) -> Result<Vec<String>, IndexedDbError> {
        Ok(self
            .index_entries(origin, db, store, index, range)?
            .into_iter()
            .map(|(index_key, _, _)| index_key)
            .collect())
    }

    /// The first `(primary_key, value)` whose index key equals `key`.
    pub fn index_get(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        index: &str,
        key: &str,
    ) -> Result<Option<(String, String)>, IndexedDbError> {
        Ok(self
            .index_entries(origin, db, store, index, &KeyRange::only(key))?
            .into_iter()
            .next()
            .map(|(_, primary, value)| (primary, value)))
    }

    /// How many indexed records fall in `range`.
    pub fn index_count(
        &self,
        origin: &str,
        db: &str,
        store: &str,
        index: &str,
        range: &KeyRange,
    ) -> Result<usize, IndexedDbError> {
        Ok(self.index_entries(origin, db, store, index, range)?.len())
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
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                db.open(&scope, &name, &[(&store, StoreOptions::new().auto_increment())])
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_delete_database",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                Ok(JsValue::Bool(db.delete_database(&scope, &name)))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_put",
            crate::hardening::guard_host(Box::new(move |args| idb_write(&db, &scope, args, false))),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_add",
            crate::hardening::guard_host(Box::new(move |args| idb_write(&db, &scope, args, true))),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_get",
            crate::hardening::guard_host(Box::new(move |args| {
                let (name, store, key) = get_args(args)?;
                match db
                    .get(&scope, &name, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?
                {
                    Some(value) => Ok(JsValue::String(value)),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_delete",
            crate::hardening::guard_host(Box::new(move |args| {
                let (name, store, key) = get_args(args)?;
                let removed = db
                    .delete(&scope, &name, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(removed))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_clear",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let removed = db
                    .clear(&scope, &name, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(removed as f64))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_tx_begin",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let stores_csv = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .unwrap_or("");
                let stores: Vec<&str> = stores_csv
                    .split(',')
                    .map(str::trim)
                    .filter(|store| !store.is_empty())
                    .collect();
                let id = db
                    .begin_transaction(&scope, &name, &stores)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(id as f64))
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_put",
            crate::hardening::guard_host(Box::new(move |args| idb_tx_write(&db, args, false))),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_add",
            crate::hardening::guard_host(Box::new(move |args| idb_tx_write(&db, args, true))),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_get",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let key = string_arg(args.get(2), "indexeddb key")?;
                Ok(match db
                    .transaction_get(tx, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?
                {
                    Some(value) => JsValue::String(value),
                    None => JsValue::Null,
                })
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_get_key",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let key = string_arg(args.get(2), "indexeddb key")?;
                Ok(match db
                    .transaction_get_key(tx, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?
                {
                    Some(found) => JsValue::String(found),
                    None => JsValue::Null,
                })
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_delete",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let key = string_arg(args.get(2), "indexeddb key")?;
                let removed = db
                    .transaction_delete(tx, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(removed))
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_clear",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let removed = db
                    .transaction_clear(tx, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(removed as f64))
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_count",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let count = db
                    .transaction_count(tx, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(count as f64))
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_keys",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let keys = db
                    .transaction_keys(tx, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(json_array(&keys)))
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_entries",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let entries = db
                    .transaction_entries(tx, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let rows: Vec<String> = entries
                    .iter()
                    .map(|(key, value)| {
                        format!("[{},{}]", json_quote(key), json_quote(value))
                    })
                    .collect();
                Ok(JsValue::String(format!("[{}]", rows.join(","))))
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_commit",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                Ok(JsValue::Bool(
                    db.commit_transaction(tx)
                        .map_err(|error| JsError::new(error.to_string()))?,
                ))
            })),
        )?;
        let db = self.clone();
        runtime.define_host_function(
            "__jawn_idb_tx_abort",
            crate::hardening::guard_host(Box::new(move |args| {
                let tx = tx_id_arg(args, 0)?;
                Ok(JsValue::Bool(
                    db.abort_transaction(tx)
                        .map_err(|error| JsError::new(error.to_string()))?,
                ))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_get_key",
            crate::hardening::guard_host(Box::new(move |args| {
                let (name, store, key) = get_args(args)?;
                match db
                    .get_key(&scope, &name, &store, &key)
                    .map_err(|error| JsError::new(error.to_string()))?
                {
                    Some(found) => Ok(JsValue::String(found)),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_index_get_key",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let index = string_arg(args.get(2), "indexeddb index name")?;
                let key = string_arg(args.get(3), "indexeddb index key")?;
                match db
                    .index_get_key(&scope, &name, &store, &index, &key)
                    .map_err(|error| JsError::new(error.to_string()))?
                {
                    Some(found) => Ok(JsValue::String(found)),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_count",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let count = if args.len() > 2 {
                    let range = index_range_args(args, 2)?;
                    db.count_range(&scope, &name, &store, &range)
                } else {
                    db.count(&scope, &name, &store)
                }
                .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(count as f64))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_keys",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let keys = if args.len() > 2 {
                    let range = index_range_args(args, 2)?;
                    db.keys_in_range(&scope, &name, &store, &range)
                } else {
                    db.keys(&scope, &name, &store)
                }
                .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(json_array(&keys)))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_entries",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let entries = if args.len() > 2 {
                    let range = index_range_args(args, 2)?;
                    db.entries_in_range(&scope, &name, &store, &range)
                } else {
                    db.entries(&scope, &name, &store)
                }
                .map_err(|error| JsError::new(error.to_string()))?;
                let pairs: Vec<String> = entries
                    .iter()
                    .map(|(key, value)| format!("[{},{}]", json_quote(key), json_quote(value)))
                    .collect();
                Ok(JsValue::String(format!("[{}]", pairs.join(","))))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_open_database",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let existed = db.databases(&scope).iter().any(|existing| existing == &name);
                db.open(&scope, &name, &[])
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(existed))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_create_store",
            crate::hardening::guard_host(Box::new(move |args| {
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
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_databases",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::String(json_array(&db.databases(&scope)))))),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_stores",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let stores = db.store_names(&scope, &name).unwrap_or_default();
                Ok(JsValue::String(json_array(&stores)))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_create_index",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let index = string_arg(args.get(2), "indexeddb index name")?;
                let key_path = string_arg(args.get(3), "indexeddb index key path")?;
                let unique = match args.get(4) {
                    Some(JsValue::Bool(flag)) => *flag,
                    Some(JsValue::Number(number)) => *number != 0.0,
                    _ => false,
                };
                db.create_index(&scope, &name, &store, &index, &key_path, unique)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_delete_store",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let removed = db
                    .delete_store(&scope, &name, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(removed))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_delete_index",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let index = string_arg(args.get(2), "indexeddb index name")?;
                let removed = db
                    .delete_index(&scope, &name, &store, &index)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(removed))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_index_specs",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let specs = db
                    .index_specs(&scope, &name, &store)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let items: Vec<String> = specs
                    .iter()
                    .map(|spec| {
                        format!(
                            "{{\"name\":{},\"keyPath\":{},\"unique\":{}}}",
                            json_quote(&spec.name),
                            json_quote(&spec.key_path),
                            spec.unique
                        )
                    })
                    .collect();
                Ok(JsValue::String(format!("[{}]", items.join(","))))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_index_entries",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let index = string_arg(args.get(2), "indexeddb index name")?;
                let range = index_range_args(args, 3)?;
                let hits = db
                    .index_entries(&scope, &name, &store, &index, &range)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let rows: Vec<String> = hits
                    .iter()
                    .map(|(index_key, primary, value)| {
                        format!(
                            "[{},{},{}]",
                            json_quote(index_key),
                            json_quote(primary),
                            json_quote(value)
                        )
                    })
                    .collect();
                Ok(JsValue::String(format!("[{}]", rows.join(","))))
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_index_get",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let index = string_arg(args.get(2), "indexeddb index name")?;
                let key = string_arg(args.get(3), "indexeddb index key")?;
                match db
                    .index_get(&scope, &name, &store, &index, &key)
                    .map_err(|error| JsError::new(error.to_string()))?
                {
                    Some((_, value)) => Ok(JsValue::String(value)),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let db = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_idb_index_count",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "indexeddb database name")?;
                let store = string_arg(args.get(1), "indexeddb store name")?;
                let index = string_arg(args.get(2), "indexeddb index name")?;
                let range = index_range_args(args, 3)?;
                let count = db
                    .index_count(&scope, &name, &store, &index, &range)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(count as f64))
            })),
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
    },
    createIndex: function (db, store, index, keyPath, unique) {
      return __jawn_idb_create_index(
        String(db), String(store), String(index), String(keyPath), !!unique);
    },
    indexSpecs: function (db, store) {
      return JSON.parse(String(__jawn_idb_index_specs(String(db), String(store))));
    },
    indexEntries: function (db, store, index, range) {
      var bounds = indexRangeArgs(range);
      return JSON.parse(String(__jawn_idb_index_entries(
        String(db), String(store), String(index),
        bounds[0], bounds[1], bounds[2], bounds[3])));
    },
    indexGet: function (db, store, index, key) {
      return __jawn_idb_index_get(String(db), String(store), String(index), String(key));
    }
  };

  function indexRangeArgs(range) {
    if (!range) return [null, null, true, true];
    return [
      range.lower === undefined || range.lower === null ? null : String(range.lower),
      range.upper === undefined || range.upper === null ? null : String(range.upper),
      range.lowerOpen ? false : true,
      range.upperOpen ? false : true
    ];
  }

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
        var message = String(error && error.message || error);
        var name = /refused/i.test(message) ? 'SecurityError'
          : (error && error.name ? String(error.name) : 'Error');
        req.error = { name: name, message: message };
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
    var db = this;
    return {
      name: String(store),
      keyPath: keyPath === undefined ? null : keyPath,
      createIndex: function (name, indexKeyPath, indexOptions) {
        indexOptions = indexOptions || {};
        __jawn_idb_create_index(
          db.name, String(store), String(name), String(indexKeyPath), !!indexOptions.unique);
        return {
          name: String(name),
          keyPath: indexKeyPath,
          unique: !!indexOptions.unique
        };
      }
    };
  };
  Database.prototype.deleteObjectStore = function (store) {
    __jawn_idb_delete_store(this.name, String(store));
  };
  Database.prototype.close = function () { return undefined; };
  Database.prototype.transaction = function (stores, mode) {
    var db = this;
    var names = [];
    if (typeof stores === 'string') {
      names = [String(stores)];
    } else if (stores && stores.length !== undefined) {
      for (var i = 0; i < stores.length; i++) { names.push(String(stores[i])); }
    }
    var txId = Number(__jawn_idb_tx_begin(db.name, names.join(',')));
    var tx = {
      mode: mode || 'readonly',
      oncomplete: null,
      onerror: null,
      onabort: null,
      _pending: 0,
      _done: false,
      _aborted: false,
      _id: txId
    };
    tx._settle = function () {
      if (tx._pending !== 0 || tx._done) return;
      tx._done = true;
      try {
        __jawn_idb_tx_commit(tx._id);
      } catch (error) {
        tx._aborted = true;
        if (typeof tx.onerror === 'function') tx.onerror.call(tx, { target: tx, error: error });
        Promise.resolve().then(function () {
          if (typeof tx.onabort === 'function') tx.onabort.call(tx, { target: tx });
        });
        return;
      }
      Promise.resolve().then(function () {
        if (typeof tx.oncomplete === 'function') tx.oncomplete.call(tx, { target: tx });
      });
    };
    tx.abort = function () {
      if (tx._done) return;
      tx._done = true;
      tx._aborted = true;
      try { __jawn_idb_tx_abort(tx._id); } catch (error) {}
      Promise.resolve().then(function () {
        if (typeof tx.onabort === 'function') tx.onabort.call(tx, { target: tx });
      });
    };
    tx.objectStore = function (store) { return new TransactionStore(db, String(store), tx); };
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
    var tx = this._tx._id, store = this._store;
    return this._run(function () {
      return __jawn_idb_tx_put(tx, store, key === undefined || key === null ? null : String(key), serializeValue(value));
    });
  };
  TransactionStore.prototype.add = function (value, key) {
    var tx = this._tx._id, store = this._store;
    return this._run(function () {
      return __jawn_idb_tx_add(tx, store, key === undefined || key === null ? null : String(key), serializeValue(value));
    });
  };
  TransactionStore.prototype.get = function (key) {
    var tx = this._tx._id, store = this._store;
    return this._run(function () {
      return parseStored(__jawn_idb_tx_get(tx, store, String(key)));
    });
  };
  TransactionStore.prototype.getKey = function (key) {
    var tx = this._tx._id, store = this._store;
    return this._run(function () {
      return __jawn_idb_tx_get_key(tx, store, String(key));
    });
  };
  TransactionStore.prototype.delete = function (key) {
    var tx = this._tx._id, store = this._store;
    return this._run(function () { return __jawn_idb_tx_delete(tx, store, String(key)); });
  };
  TransactionStore.prototype.clear = function () {
    var tx = this._tx._id, store = this._store;
    return this._run(function () { return __jawn_idb_tx_clear(tx, store); });
  };
  TransactionStore.prototype.count = function (range) {
    var tx = this._tx._id, store = this._store;
    return this._run(function () {
      return __jawn_idb_tx_count(tx, store);
    });
  };
  TransactionStore.prototype.getAllKeys = function (range) {
    var tx = this._tx._id, store = this._store;
    return this._run(function () {
      return JSON.parse(String(__jawn_idb_tx_keys(tx, store)));
    });
  };
  TransactionStore.prototype.getAll = function (range) {
    var tx = this._tx._id, store = this._store;
    return this._run(function () {
      var entries = JSON.parse(String(__jawn_idb_tx_entries(tx, store)));
      return entries.map(function (pair) { return parseStored(pair[1]); });
    });
  };
  TransactionStore.prototype.openCursor = function (range, direction) {
    return this._openCursor(range, direction, false);
  };
  TransactionStore.prototype.openKeyCursor = function (range, direction) {
    return this._openCursor(range, direction, true);
  };
  TransactionStore.prototype._openCursor = function (range, direction, keysOnly) {
    var db = this._db.name, store = this._store;
    var dir = String(direction || 'next').toLowerCase();
    var reverse = dir.indexOf('prev') === 0;
    var entries = [];
    try {
      var bounds = indexRangeArgs(range);
      var pairs = JSON.parse(String(__jawn_idb_entries(
        db, store, bounds[0], bounds[1], bounds[2], bounds[3])));
      entries = pairs.map(function (pair) {
        return {
          key: pair[0],
          primaryKey: pair[0],
          value: keysOnly ? undefined : parseStored(pair[1]),
          delete: function () { return __jawn_idb_delete(db, store, String(pair[0])); },
          update: function (value) {
            return __jawn_idb_put(db, store, String(pair[0]), serializeValue(value));
          }
        };
      });
    } catch (error) {
      entries = [];
    }
    if (reverse) entries.reverse();
    return buildCursorRequest(this._tx, entries, dir);
  };
  TransactionStore.prototype.createIndex = function (name, keyPath, options) {
    options = options || {};
    __jawn_idb_create_index(
      this._db.name, this._store, String(name), String(keyPath), !!options.unique);
    return {
      name: String(name),
      keyPath: keyPath,
      unique: !!options.unique
    };
  };
  TransactionStore.prototype.deleteIndex = function (name) {
    __jawn_idb_delete_index(this._db.name, this._store, String(name));
  };
  TransactionStore.prototype.index = function (name) {
    return new IndexRef(this._db, this._store, String(name), this._tx);
  };

  function IndexRef(db, store, index, tx) {
    this._db = db;
    this._store = store;
    this._index = index;
    this._tx = tx;
    this.name = index;
  }
  IndexRef.prototype._run = function (work) {
    this._tx._pending += 1;
    return asyncRequest(this._tx, work);
  };
  IndexRef.prototype.get = function (key) {
    var db = this._db.name, store = this._store, index = this._index;
    return this._run(function () {
      return parseStored(__jawn_idb_index_get(db, store, index, String(key)));
    });
  };
  IndexRef.prototype.getKey = function (key) {
    var db = this._db.name, store = this._store, index = this._index;
    return this._run(function () {
      return __jawn_idb_index_get_key(db, store, index, String(key));
    });
  };
  IndexRef.prototype.delete = function () {
    __jawn_idb_delete_index(this._db.name, this._store, this._index);
  };
  IndexRef.prototype.getAll = function (range) {
    var db = this._db.name, store = this._store, index = this._index;
    return this._run(function () {
      var bounds = indexRangeArgs(range);
      var hits = JSON.parse(String(__jawn_idb_index_entries(
        db, store, index, bounds[0], bounds[1], bounds[2], bounds[3])));
      return hits.map(function (hit) { return parseStored(hit[2]); });
    });
  };
  IndexRef.prototype.getAllKeys = function (range) {
    var db = this._db.name, store = this._store, index = this._index;
    return this._run(function () {
      var bounds = indexRangeArgs(range);
      var hits = JSON.parse(String(__jawn_idb_index_entries(
        db, store, index, bounds[0], bounds[1], bounds[2], bounds[3])));
      return hits.map(function (hit) { return hit[1]; });
    });
  };
  IndexRef.prototype.count = function (range) {
    var db = this._db.name, store = this._store, index = this._index;
    return this._run(function () {
      var bounds = indexRangeArgs(range);
      var hits = JSON.parse(String(__jawn_idb_index_entries(
        db, store, index, bounds[0], bounds[1], bounds[2], bounds[3])));
      return hits.length;
    });
  };
  IndexRef.prototype.openCursor = function (range, direction) {
    return this._openCursor(range, direction, false);
  };
  IndexRef.prototype.openKeyCursor = function (range, direction) {
    return this._openCursor(range, direction, true);
  };
  IndexRef.prototype._openCursor = function (range, direction, keysOnly) {
    var db = this._db.name, store = this._store, index = this._index;
    var dir = String(direction || 'next').toLowerCase();
    var reverse = dir.indexOf('prev') === 0;
    var unique = dir.indexOf('unique') >= 0;
    var entries = [];
    try {
      var bounds = indexRangeArgs(range);
      var hits = JSON.parse(String(__jawn_idb_index_entries(
        db, store, index, bounds[0], bounds[1], bounds[2], bounds[3])));
      var seen = {};
      for (var i = 0; i < hits.length; i++) {
        if (unique && seen[hits[i][0]]) continue;
        seen[hits[i][0]] = true;
        (function (hit) {
          entries.push({
            key: hit[0],
            primaryKey: hit[1],
            value: keysOnly ? undefined : parseStored(hit[2]),
            delete: function () { return __jawn_idb_delete(db, store, String(hit[1])); },
            update: function (value) {
              return __jawn_idb_put(db, store, String(hit[1]), serializeValue(value));
            }
          });
        })(hits[i]);
      }
    } catch (error) {
      entries = [];
    }
    if (reverse) entries.reverse();
    return buildCursorRequest(this._tx, entries, dir);
  };

  function buildCursorRequest(tx, entries, direction) {
    var req = {
      result: null,
      error: null,
      readyState: 'pending',
      source: null,
      transaction: tx || null,
      onsuccess: null,
      onerror: null,
      addEventListener: function (type, handler) {
        if (type === 'success') this.onsuccess = handler;
        else if (type === 'error') this.onerror = handler;
      },
      removeEventListener: function () {}
    };
    var index = 0;
    var finished = false;
    function done() {
      if (finished) return;
      finished = true;
      if (tx) { tx._pending -= 1; tx._settle(); }
    }
    function fire() {
      if (index >= entries.length) {
        req.result = null;
        req.readyState = 'done';
        done();
        if (typeof req.onsuccess === 'function') req.onsuccess.call(req, { target: req });
        return;
      }
      var at = index;
      var source = entries[at];
      var cursor = {
        key: source.key,
        primaryKey: source.primaryKey,
        value: source.value,
        direction: direction || 'next',
        delete: source.delete || function () { return false; },
        update: source.update || function () { return false; },
        continue: function (key) {
          if (key !== undefined) {
            var found = entries.length;
            for (var i = at + 1; i < entries.length; i++) {
              if (String(entries[i].key) === String(key)) { found = i; break; }
            }
            index = found;
          } else {
            index = at + 1;
          }
          Promise.resolve().then(fire);
        },
        advance: function (count) {
          index = at + Math.max(1, Number(count) || 1);
          Promise.resolve().then(fire);
        }
      };
      req.result = cursor;
      req.readyState = 'done';
      if (typeof req.onsuccess === 'function') req.onsuccess.call(req, { target: req });
    }
    if (tx) tx._pending += 1;
    Promise.resolve().then(function () {
      try {
        fire();
      } catch (error) {
        req.error = { name: 'Error', message: String(error && error.message || error) };
        req.readyState = 'done';
        done();
        if (typeof req.onerror === 'function') req.onerror.call(req, { target: req });
      }
    });
    return req;
  }

  function makeKeyRange(lower, upper, lowerOpen, upperOpen) {
    if (lower !== undefined && lower !== null && upper !== undefined && upper !== null
        && String(lower) > String(upper)) {
      throw new RangeError('lower bound must not be greater than upper bound');
    }
    return {
      lower: lower,
      upper: upper,
      lowerOpen: !!lowerOpen,
      upperOpen: !!upperOpen,
      includes: function (key) {
        key = String(key);
        if (lower !== undefined && lower !== null) {
          var lo = String(lower);
          if (key < lo || (lowerOpen && key === lo)) return false;
        }
        if (upper !== undefined && upper !== null) {
          var hi = String(upper);
          if (key > hi || (upperOpen && key === hi)) return false;
        }
        return true;
      }
    };
  }
  globalThis.IDBKeyRange = {
    only: function (value) { return makeKeyRange(value, value, false, false); },
    lowerBound: function (value, open) { return makeKeyRange(value, undefined, !!open, false); },
    upperBound: function (value, open) { return makeKeyRange(undefined, value, false, !!open); },
    bound: function (lower, upper, lowerOpen, upperOpen) {
      return makeKeyRange(lower, upper, !!lowerOpen, !!upperOpen);
    }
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

fn write_into_database(
    database: &mut Database,
    store: &str,
    key: Option<&str>,
    value: &str,
    reject_existing: bool,
) -> Result<String, IndexedDbError> {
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
    for (index_name, spec) in &store.indexes {
        if !spec.unique {
            continue;
        }
        if let Some(index_key) = index_key_for(value, &spec.key_path) {
            let conflict = store.records.iter().any(|(existing_key, existing_value)| {
                existing_key != &resolved
                    && index_key_for(existing_value, &spec.key_path).as_deref()
                        == Some(index_key.as_str())
            });
            if conflict {
                return Err(IndexedDbError::Constraint(format!(
                    "duplicate key {index_key:?} for unique index {index_name}"
                )));
            }
        }
    }
    store.records.insert(resolved.clone(), value.to_string());
    Ok(resolved)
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

fn index_spec<'a>(store: &'a ObjectStore, name: &str) -> Result<&'a IndexSpec, IndexedDbError> {
    store
        .indexes
        .get(name)
        .ok_or_else(|| IndexedDbError::IndexNotFound(name.to_string()))
}

#[derive(Debug)]
enum JsonScalar {
    Null,
    Bool(bool),
    Number(String),
    String(String),
    Array(Vec<JsonScalar>),
    Object(BTreeMap<String, JsonScalar>),
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonParser<'a> {
    fn new(text: &'a str) -> JsonParser<'a> {
        JsonParser {
            bytes: text.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len()
            && matches!(self.bytes[self.pos], b' ' | b'\t' | b'\n' | b'\r')
        {
            self.pos += 1;
        }
    }

    fn parse(&mut self) -> Option<JsonScalar> {
        let value = self.parse_depth(0)?;
        self.skip_ws();
        if self.pos != self.bytes.len() {
            return None;
        }
        Some(value)
    }

    fn parse_depth(&mut self, depth: usize) -> Option<JsonScalar> {
        if depth > 32 {
            return None;
        }
        self.skip_ws();
        let byte = *self.bytes.get(self.pos)?;
        match byte {
            b'{' => self.parse_object(depth),
            b'[' => self.parse_array(depth),
            b'"' => self.parse_string().map(JsonScalar::String),
            b't' => {
                self.expect(b"true")?;
                Some(JsonScalar::Bool(true))
            }
            b'f' => {
                self.expect(b"false")?;
                Some(JsonScalar::Bool(false))
            }
            b'n' => {
                self.expect(b"null")?;
                Some(JsonScalar::Null)
            }
            b'-' | b'0'..=b'9' => self.parse_number(),
            _ => None,
        }
    }

    fn expect(&mut self, literal: &[u8]) -> Option<()> {
        if self.bytes.get(self.pos..self.pos + literal.len())? == literal {
            self.pos += literal.len();
            Some(())
        } else {
            None
        }
    }

    fn parse_object(&mut self, depth: usize) -> Option<JsonScalar> {
        self.pos += 1;
        let mut map = BTreeMap::new();
        self.skip_ws();
        if self.bytes.get(self.pos) == Some(&b'}') {
            self.pos += 1;
            return Some(JsonScalar::Object(map));
        }
        loop {
            self.skip_ws();
            let key = self.parse_string()?;
            self.skip_ws();
            if self.bytes.get(self.pos) != Some(&b':') {
                return None;
            }
            self.pos += 1;
            let value = self.parse_depth(depth + 1)?;
            map.insert(key, value);
            self.skip_ws();
            match self.bytes.get(self.pos) {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Some(JsonScalar::Object(map));
                }
                _ => return None,
            }
        }
    }

    fn parse_array(&mut self, depth: usize) -> Option<JsonScalar> {
        self.pos += 1;
        let mut items = Vec::new();
        self.skip_ws();
        if self.bytes.get(self.pos) == Some(&b']') {
            self.pos += 1;
            return Some(JsonScalar::Array(items));
        }
        loop {
            let value = self.parse_depth(depth + 1)?;
            items.push(value);
            self.skip_ws();
            match self.bytes.get(self.pos) {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Some(JsonScalar::Array(items));
                }
                _ => return None,
            }
        }
    }

    fn parse_string(&mut self) -> Option<String> {
        if self.bytes.get(self.pos) != Some(&b'"') {
            return None;
        }
        self.pos += 1;
        let mut out = String::new();
        while let Some(&byte) = self.bytes.get(self.pos) {
            match byte {
                b'"' => {
                    self.pos += 1;
                    return Some(out);
                }
                b'\\' => {
                    self.pos += 1;
                    let esc = *self.bytes.get(self.pos)?;
                    self.pos += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let code = self.hex4()?;
                            if (0xD800..=0xDBFF).contains(&code) {
                                if self.bytes.get(self.pos) == Some(&b'\\')
                                    && self.bytes.get(self.pos + 1) == Some(&b'u')
                                {
                                    self.pos += 2;
                                    let low = self.hex4()?;
                                    if !(0xDC00..=0xDFFF).contains(&low) {
                                        return None;
                                    }
                                    let scalar = 0x10000
                                        + (((code as u32 - 0xD800) << 10) | (low as u32 - 0xDC00));
                                    out.push(char::from_u32(scalar)?);
                                } else {
                                    return None;
                                }
                            } else {
                                out.push(char::from_u32(code as u32)?);
                            }
                        }
                        _ => return None,
                    }
                }
                0..=0x1f => return None,
                _ => {
                    let rest = std::str::from_utf8(&self.bytes[self.pos..]).ok()?;
                    let ch = rest.chars().next()?;
                    out.push(ch);
                    self.pos += ch.len_utf8();
                }
            }
        }
        None
    }

    fn hex4(&mut self) -> Option<u16> {
        let slice = self.bytes.get(self.pos..self.pos + 4)?;
        let text = std::str::from_utf8(slice).ok()?;
        let value = u16::from_str_radix(text, 16).ok()?;
        self.pos += 4;
        Some(value)
    }

    fn parse_number(&mut self) -> Option<JsonScalar> {
        let start = self.pos;
        if self.bytes.get(self.pos) == Some(&b'-') {
            self.pos += 1;
        }
        while let Some(&byte) = self.bytes.get(self.pos) {
            if byte.is_ascii_digit() || matches!(byte, b'.' | b'e' | b'E' | b'+' | b'-') {
                self.pos += 1;
            } else {
                break;
            }
        }
        let text = std::str::from_utf8(&self.bytes[start..self.pos]).ok()?;
        if text.is_empty() || text == "-" {
            return None;
        }
        Some(JsonScalar::Number(text.to_string()))
    }
}

/// Derive the secondary-index key from a stored JSON value at `key_path`
/// (a dot-separated property path). Strings, numbers and booleans index;
/// missing paths, nulls, arrays and objects do not.
fn index_key_for(value: &str, key_path: &str) -> Option<String> {
    let mut parser = JsonParser::new(value.trim());
    let root = parser.parse()?;
    let mut current = &root;
    for segment in key_path.split('.') {
        match current {
            JsonScalar::Object(map) => current = map.get(segment)?,
            _ => return None,
        }
    }
    match current {
        JsonScalar::String(text) => Some(text.clone()),
        JsonScalar::Number(text) => Some(text.clone()),
        JsonScalar::Bool(flag) => Some(if *flag { "true" } else { "false" }.to_string()),
        _ => None,
    }
}

fn tx_id_arg(args: &[JsValue], index: usize) -> Result<u64, JsError> {
    args.get(index)
        .and_then(JsValue::as_f64)
        .filter(|value| *value >= 0.0 && value.fract() == 0.0)
        .map(|value| value as u64)
        .ok_or_else(|| JsError::new("indexeddb transaction id must be a number"))
}

fn idb_tx_write(
    db: &IndexedDb,
    args: &[JsValue],
    reject_existing: bool,
) -> Result<JsValue, JsError> {
    let tx = tx_id_arg(args, 0)?;
    let store = string_arg(args.get(1), "indexeddb store name")?;
    let key = args
        .get(2)
        .and_then(JsValue::as_str)
        .map(|value| value.to_string());
    let value = string_arg(args.get(3), "indexeddb value")?;
    let resolved = db
        .transaction_put(tx, &store, key.as_deref(), &value, reject_existing)
        .map_err(|error| JsError::new(error.to_string()))?;
    Ok(JsValue::String(resolved))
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

fn index_range_args(args: &[JsValue], offset: usize) -> Result<KeyRange, JsError> {
    let bound = |value: Option<&JsValue>, what: &str| -> Result<Option<String>, JsError> {
        match value {
            None | Some(JsValue::Null) | Some(JsValue::Undefined) => Ok(None),
            Some(JsValue::String(text)) => Ok(Some(text.clone())),
            Some(JsValue::Number(number)) => Ok(Some(number.to_string())),
            _ => Err(JsError::new(format!(
                "indexeddb {what} must be a string, number or null"
            ))),
        }
    };
    let lower = bound(args.get(offset), "range lower bound")?;
    let upper = bound(args.get(offset + 1), "range upper bound")?;
    let flag = |value: Option<&JsValue>, default: bool| match value {
        Some(JsValue::Bool(flag)) => *flag,
        Some(JsValue::Number(number)) => *number != 0.0,
        _ => default,
    };
    Ok(KeyRange {
        lower,
        upper,
        lower_inclusive: flag(args.get(offset + 2), true),
        upper_inclusive: flag(args.get(offset + 3), true),
    })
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
                write_u32(&mut out, store.indexes.len() as u32);
                for spec in store.indexes.values() {
                    write_str(&mut out, &spec.name);
                    write_str(&mut out, &spec.key_path);
                    out.push(if spec.unique { 1 } else { 0 });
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
    let (magic_len, has_indexes) = if bytes.starts_with(IDB_MAGIC) {
        (IDB_MAGIC.len(), true)
    } else if bytes.starts_with(IDB_MAGIC_V1) {
        (IDB_MAGIC_V1.len(), false)
    } else {
        return Err(invalid_data("indexeddb file has the wrong magic"));
    };
    let mut reader = Reader {
        bytes: &bytes[magic_len..],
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
                let mut indexes = BTreeMap::new();
                if has_indexes {
                    let index_count = reader.count()?;
                    for _ in 0..index_count {
                        let index_name = reader.string()?;
                        let key_path = reader.string()?;
                        let unique = match reader.u8()? {
                            0 => false,
                            1 => true,
                            _ => return Err(invalid_data("indexeddb index unique flag is invalid")),
                        };
                        indexes.insert(
                            index_name.clone(),
                            IndexSpec {
                                name: index_name,
                                key_path,
                                unique,
                            },
                        );
                    }
                }
                stores.insert(
                    store_name,
                    ObjectStore {
                        key_path,
                        auto_increment,
                        next_key,
                        records: store_records,
                        indexes,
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

    #[test]
    fn indexeddb_secondary_indexes_query_and_enforce_uniqueness() {
        let db = IndexedDb::new();
        db.open(
            ORIGIN,
            "app",
            &[("people", StoreOptions::new().key_path("id"))],
        )
        .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p1"),
            r#"{"id":"p1","role":"admin","team":{"name":"core"}}"#,
        )
        .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p2"),
            r#"{"id":"p2","role":"user","team":{"name":"ops"}}"#,
        )
        .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p3"),
            r#"{"id":"p3","role":"admin","team":{"name":"ops"}}"#,
        )
        .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p4"),
            r#"{"id":"p4"}"#,
        )
        .unwrap();

        let role = db
            .create_index(ORIGIN, "app", "people", "by_role", "role", false)
            .unwrap();
        assert_eq!(role.key_path, "role");
        assert_eq!(
            db.create_index(ORIGIN, "app", "people", "by_role", "role", false),
            Err(IndexedDbError::IndexExists("by_role".to_string()))
        );
        db.create_index(ORIGIN, "app", "people", "by_team", "team.name", false)
            .unwrap();
        let names: Vec<String> = db
            .index_specs(ORIGIN, "app", "people")
            .unwrap()
            .iter()
            .map(|spec| spec.name.clone())
            .collect();
        assert_eq!(names, vec!["by_role".to_string(), "by_team".to_string()]);

        let admins: Vec<String> = db
            .index_entries(
                ORIGIN,
                "app",
                "people",
                "by_role",
                &KeyRange::only("admin"),
            )
            .unwrap()
            .into_iter()
            .map(|(_, primary, _)| primary)
            .collect();
        assert_eq!(admins, vec!["p1".to_string(), "p3".to_string()]);
        assert_eq!(
            db.index_keys(
                ORIGIN,
                "app",
                "people",
                "by_team",
                &KeyRange::lower_bound("ops", true)
            )
            .unwrap(),
            vec!["ops".to_string(), "ops".to_string()]
        );
        assert_eq!(
            db.index_count(
                ORIGIN,
                "app",
                "people",
                "by_team",
                &KeyRange::bound("ops", "ops", true, true)
            )
            .unwrap(),
            2
        );
        assert_eq!(
            db.index_get(ORIGIN, "app", "people", "by_role", "user")
                .unwrap()
                .map(|(primary, _)| primary),
            Some("p2".to_string())
        );
        assert!(db
            .index_get(ORIGIN, "app", "people", "by_role", "ghost")
            .unwrap()
            .is_none());
        let range = KeyRange::bound("core", "ops", false, true);
        assert!(!range.contains("core"));
        assert!(range.contains("ops"));
        assert_eq!(
            db.index_entries(
                ORIGIN,
                "app",
                "people",
                "by_team",
                &KeyRange::upper_bound("core", false)
            )
            .unwrap()
            .len(),
            0
        );

        db.create_index(ORIGIN, "app", "people", "by_id", "id", true)
            .unwrap();
        assert!(matches!(
            db.put(ORIGIN, "app", "people", Some("p5"), r#"{"id":"p1"}"#),
            Err(IndexedDbError::Constraint(_))
        ));
        assert!(matches!(
            db.create_index(ORIGIN, "app", "people", "by_role_unique", "role", true),
            Err(IndexedDbError::Constraint(_))
        ));
        assert!(db
            .delete_index(ORIGIN, "app", "people", "by_team")
            .unwrap());
        assert!(!db
            .delete_index(ORIGIN, "app", "people", "by_team")
            .unwrap());
        assert_eq!(
            db.index_entries(
                ORIGIN,
                "app",
                "people",
                "missing",
                &KeyRange::default()
            ),
            Err(IndexedDbError::IndexNotFound("missing".to_string()))
        );
    }

    #[test]
    fn indexeddb_indexes_persist_and_host_functions_cross_the_seam() {
        let db = IndexedDb::new();
        db.open(ORIGIN, "app", &[("people", StoreOptions::new())])
            .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p1"),
            r#"{"role":"admin"}"#,
        )
        .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p2"),
            r#"{"role":"user"}"#,
        )
        .unwrap();
        db.create_index(ORIGIN, "app", "people", "by_role", "role", false)
            .unwrap();

        let path = temp_indexeddb_path("indexes");
        db.save_to_path(&path).unwrap();
        let loaded = IndexedDb::new();
        loaded.load_from_path(&path).unwrap();
        assert_eq!(
            loaded.index_specs(ORIGIN, "app", "people").unwrap()[0].name,
            "by_role"
        );
        assert_eq!(
            loaded
                .index_keys(
                    ORIGIN,
                    "app",
                    "people",
                    "by_role",
                    &KeyRange::default()
                )
                .unwrap(),
            vec!["admin".to_string(), "user".to_string()]
        );
        let _ = std::fs::remove_file(&path);

        let mut runtime = RecordingRuntime::new();
        db.install_host_functions(ORIGIN, &mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("IDBKeyRange")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("createIndex")));
        assert!(runtime
            .call_global(
                "__jawn_idb_create_index",
                &[
                    "app".into(),
                    "people".into(),
                    "by_role".into(),
                    "role".into(),
                    false.into()
                ]
            )
            .is_err());
        runtime
            .call_global(
                "__jawn_idb_create_index",
                &[
                    "app".into(),
                    "people".into(),
                    "by_id".into(),
                    "id".into(),
                    false.into()
                ],
            )
            .unwrap();
        let specs = runtime
            .call_global(
                "__jawn_idb_index_specs",
                &["app".into(), "people".into()],
            )
            .unwrap();
        assert!(matches!(specs, JsValue::String(ref text) if text.contains("\"by_id\"")));
        let entries = runtime
            .call_global(
                "__jawn_idb_index_entries",
                &[
                    "app".into(),
                    "people".into(),
                    "by_role".into(),
                    JsValue::Null,
                    JsValue::Null,
                    true.into(),
                    true.into()
                ],
            )
            .unwrap();
        assert_eq!(
            entries,
            JsValue::String(
                r#"[["admin","p1","{\"role\":\"admin\"}"],["user","p2","{\"role\":\"user\"}"]]"#
                    .into()
            )
        );
        let count = runtime
            .call_global(
                "__jawn_idb_index_count",
                &[
                    "app".into(),
                    "people".into(),
                    "by_role".into(),
                    "admin".into(),
                    "admin".into(),
                    true.into(),
                    true.into()
                ],
            )
            .unwrap();
        assert_eq!(count, JsValue::Number(1.0));
        let value = runtime
            .call_global(
                "__jawn_idb_index_get",
                &[
                    "app".into(),
                    "people".into(),
                    "by_role".into(),
                    "user".into()
                ],
            )
            .unwrap();
        assert_eq!(value, JsValue::String(r#"{"role":"user"}"#.into()));
    }

    #[test]
    fn indexeddb_ranges_and_cursor_shim_surface() {
        let db = IndexedDb::new();
        db.open(ORIGIN, "app", &[("kv", StoreOptions::new())]).unwrap();
        for (key, value) in [("a", "1"), ("b", "2"), ("c", "3"), ("d", "4")] {
            db.put(ORIGIN, "app", "kv", Some(key), value).unwrap();
        }
        assert_eq!(
            db.entries_in_range(ORIGIN, "app", "kv", &KeyRange::bound("b", "d", true, false))
                .unwrap(),
            vec![
                ("b".to_string(), "2".to_string()),
                ("c".to_string(), "3".to_string()),
            ]
        );
        assert_eq!(
            db.keys_in_range(ORIGIN, "app", "kv", &KeyRange::lower_bound("c", true))
                .unwrap(),
            vec!["c".to_string(), "d".to_string()]
        );
        assert_eq!(
            db.count_range(ORIGIN, "app", "kv", &KeyRange::only("b"))
                .unwrap(),
            1
        );

        let mut runtime = RecordingRuntime::new();
        db.install_host_functions(ORIGIN, &mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("openCursor")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("openKeyCursor")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("buildCursorRequest")));
        let entries = runtime
            .call_global(
                "__jawn_idb_entries",
                &[
                    "app".into(),
                    "kv".into(),
                    "b".into(),
                    "d".into(),
                    true.into(),
                    false.into(),
                ],
            )
            .unwrap();
        assert_eq!(
            entries,
            JsValue::String("[[\"b\",\"2\"],[\"c\",\"3\"]]".into())
        );
        let keys = runtime
            .call_global(
                "__jawn_idb_keys",
                &[
                    "app".into(),
                    "kv".into(),
                    "c".into(),
                    JsValue::Null,
                    true.into(),
                    true.into(),
                ],
            )
            .unwrap();
        assert_eq!(keys, JsValue::String("[\"c\",\"d\"]".into()));
        let count = runtime
            .call_global(
                "__jawn_idb_count",
                &[
                    "app".into(),
                    "kv".into(),
                    JsValue::Null,
                    "b".into(),
                    true.into(),
                    true.into(),
                ],
            )
            .unwrap();
        assert_eq!(count, JsValue::Number(2.0));
    }

    #[test]
    fn indexeddb_get_key_cursor_update_and_range_includes() {
        let db = IndexedDb::new();
        db.open(ORIGIN, "app", &[("people", StoreOptions::new())])
            .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p1"),
            r#"{"role":"admin"}"#,
        )
        .unwrap();
        db.put(
            ORIGIN,
            "app",
            "people",
            Some("p2"),
            r#"{"role":"user"}"#,
        )
        .unwrap();
        db.create_index(ORIGIN, "app", "people", "by_role", "role", false)
            .unwrap();
        assert_eq!(
            db.get_key(ORIGIN, "app", "people", "p1").unwrap(),
            Some("p1".to_string())
        );
        assert_eq!(
            db.get_key(ORIGIN, "app", "people", "missing").unwrap(),
            None
        );
        assert_eq!(
            db.index_get_key(ORIGIN, "app", "people", "by_role", "user")
                .unwrap(),
            Some("p2".to_string())
        );
        assert_eq!(
            db.index_get_key(ORIGIN, "app", "people", "by_role", "ghost")
                .unwrap(),
            None
        );

        let mut runtime = RecordingRuntime::new();
        db.install_host_functions(ORIGIN, &mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("getKey")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("makeKeyRange")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("includes")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("update: source.update")));
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_idb_get_key",
                    &["app".into(), "people".into(), "p1".into()]
                )
                .unwrap(),
            JsValue::String("p1".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_idb_get_key",
                    &["app".into(), "people".into(), "missing".into()]
                )
                .unwrap(),
            JsValue::Null
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_idb_index_get_key",
                    &[
                        "app".into(),
                        "people".into(),
                        "by_role".into(),
                        "admin".into()
                    ]
                )
                .unwrap(),
            JsValue::String("p1".into())
        );
        // A cursor update is a put over the record's primary key.
        runtime
            .call_global(
                "__jawn_idb_put",
                &[
                    "app".into(),
                    "people".into(),
                    "p1".into(),
                    r#"{"role":"owner"}"#.into()
                ],
            )
            .unwrap();
        assert_eq!(
            db.index_get_key(ORIGIN, "app", "people", "by_role", "owner")
                .unwrap(),
            Some("p1".to_string())
        );
    }

    #[test]
    fn indexeddb_delete_store_index_and_transaction_abort_shim() {
        let db = IndexedDb::new();
        db.open(
            ORIGIN,
            "app",
            &[("people", StoreOptions::new()), ("notes", StoreOptions::new())],
        )
        .unwrap();
        db.put(ORIGIN, "app", "people", Some("p1"), r#"{"role":"admin"}"#)
            .unwrap();
        db.create_index(ORIGIN, "app", "people", "by_role", "role", false)
            .unwrap();
        assert!(db.delete_index(ORIGIN, "app", "people", "by_role").unwrap());
        assert!(!db.delete_index(ORIGIN, "app", "people", "by_role").unwrap());
        assert!(db.delete_store(ORIGIN, "app", "notes").unwrap());
        assert!(!db.delete_store(ORIGIN, "app", "notes").unwrap());
        assert_eq!(db.store_names(ORIGIN, "app").unwrap(), vec!["people"]);

        let mut runtime = RecordingRuntime::new();
        db.install_host_functions(ORIGIN, &mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.indexedDB"))
            .expect("the async API shim is installed");
        assert!(shim.contains("deleteObjectStore"), "deleteObjectStore is wired");
        assert!(shim.contains("deleteIndex"), "deleteIndex is wired");
        assert!(shim.contains("onabort"), "transaction abort fires onabort");
        assert!(shim.contains("_aborted"), "abort marks the transaction");

        runtime
            .call_global(
                "__jawn_idb_create_index",
                &[
                    "app".into(),
                    "people".into(),
                    "by_role".into(),
                    "role".into(),
                    false.into(),
                ],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_idb_delete_index",
                    &["app".into(), "people".into(), "by_role".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_idb_delete_index",
                    &["app".into(), "people".into(), "by_role".into()]
                )
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_idb_delete_store", &["app".into(), "people".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_idb_delete_store", &["app".into(), "people".into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert!(db.store_names(ORIGIN, "app").unwrap().is_empty());
    }

    #[test]
    fn indexeddb_transactions_stage_commit_and_abort() {
        let db = IndexedDb::new();
        db.open(ORIGIN, "app", &[("kv", StoreOptions::new())])
            .unwrap();
        db.put(ORIGIN, "app", "kv", Some("base"), "0").unwrap();
        let tx = db.begin_transaction(ORIGIN, "app", &["kv"]).unwrap();
        db.transaction_put(tx, "kv", Some("new"), "1", false).unwrap();
        assert_eq!(
            db.transaction_get(tx, "kv", "new").unwrap(),
            Some("1".to_string())
        );
        assert_eq!(db.transaction_count(tx, "kv").unwrap(), 2);
        assert_eq!(
            db.get(ORIGIN, "app", "kv", "new").unwrap(),
            None,
            "staged writes stay invisible until commit"
        );
        assert!(db.commit_transaction(tx).unwrap());
        assert_eq!(
            db.get(ORIGIN, "app", "kv", "new").unwrap(),
            Some("1".to_string())
        );

        let tx2 = db.begin_transaction(ORIGIN, "app", &["kv"]).unwrap();
        db.transaction_put(tx2, "kv", Some("gone"), "2", false).unwrap();
        db.transaction_delete(tx2, "kv", "base").unwrap();
        assert!(db.abort_transaction(tx2).unwrap());
        assert_eq!(db.get(ORIGIN, "app", "kv", "gone").unwrap(), None);
        assert_eq!(
            db.get(ORIGIN, "app", "kv", "base").unwrap(),
            Some("0".to_string())
        );

        let tx3 = db.begin_transaction(ORIGIN, "app", &["kv"]).unwrap();
        assert!(matches!(
            db.transaction_put(tx3, "kv", Some("new"), "dup", true),
            Err(IndexedDbError::KeyExists(_))
        ));
        assert!(db.abort_transaction(tx3).unwrap());

        let mut runtime = RecordingRuntime::new();
        db.install_host_functions(ORIGIN, &mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.indexedDB"))
            .expect("the async API shim is installed");
        assert!(shim.contains("__jawn_idb_tx_begin"));
        assert!(shim.contains("__jawn_idb_tx_put"));
        assert!(shim.contains("__jawn_idb_tx_commit"));
        assert!(shim.contains("__jawn_idb_tx_abort"));
        let tx_id = match runtime
            .call_global("__jawn_idb_tx_begin", &["app".into(), "kv".into()])
            .unwrap()
        {
            JsValue::Number(value) => value as u64,
            other => panic!("expected a transaction id, got {other:?}"),
        };
        runtime
            .call_global(
                "__jawn_idb_tx_put",
                &[
                    JsValue::Number(tx_id as f64),
                    "kv".into(),
                    "h".into(),
                    "9".into(),
                ],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_idb_tx_commit",
                &[JsValue::Number(tx_id as f64)],
            )
            .unwrap();
        assert_eq!(
            db.get(ORIGIN, "app", "kv", "h").unwrap(),
            Some("9".to_string())
        );
    }

    #[test]
    fn indexeddb_policy_refuses_origins_and_ephemeral_profiles() {
        let db = IndexedDb::new();
        db.open(ORIGIN, "app", &[("kv", StoreOptions::new())])
            .unwrap();
        db.put(ORIGIN, "app", "kv", Some("k"), "v").unwrap();
        assert!(db.open(ORIGIN, "app", &[]).is_ok());

        db.set_policy(IndexedDbPolicy::house().allow_origin("https://allowed.test"));
        assert!(matches!(
            db.open(ORIGIN, "app", &[]),
            Err(IndexedDbError::NotAllowed(_))
        ));
        assert!(matches!(
            db.put(ORIGIN, "app", "kv", Some("k2"), "v2"),
            Err(IndexedDbError::NotAllowed(_))
        ));
        assert!(matches!(
            db.get(ORIGIN, "app", "kv", "k"),
            Err(IndexedDbError::NotAllowed(_))
        ));
        assert!(matches!(
            db.begin_transaction(ORIGIN, "app", &["kv"]),
            Err(IndexedDbError::NotAllowed(_))
        ));
        assert!(db.databases(ORIGIN).is_empty());
        assert!(!db.delete_database(ORIGIN, "app"));
        assert!(db.open("https://allowed.test", "app", &[]).is_ok());

        db.set_policy(IndexedDbPolicy::ephemeral());
        assert_eq!(db.policy(), IndexedDbPolicy::strict());
        assert!(matches!(
            db.open("https://allowed.test", "app2", &[]),
            Err(IndexedDbError::NotAllowed(_))
        ));

        db.set_policy(IndexedDbPolicy::default());
        assert_eq!(db.policy(), IndexedDbPolicy::house());
        assert_eq!(
            db.get(ORIGIN, "app", "kv", "k").unwrap().as_deref(),
            Some("v")
        );
    }
}
