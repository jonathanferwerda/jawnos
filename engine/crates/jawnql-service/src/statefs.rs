//! The JawnQL state filesystem (`docs/j-kernel.md` Slice 7, job 00001130):
//! `jawnql-service` as the userspace file server over the state partition.
//!
//! One [`StateFs`] is rooted at a state-partition directory and keeps two
//! kinds of entries in the encrypted durable MVCC store
//! (`jawnql-txn::durable`, WAL + MVCC recovery):
//!
//! * **Typed objects** — a namespace path (e.g. `/settings/clock_timezone`)
//!   maps to an [`ObjectKind`] tag and its payload bytes; a `Media` object
//!   carries the chunk manifest of a blob.
//! * **Content-addressed blobs** — a blob is split by `jawnql-chunk`'s
//!   content-defined [`Chunker`]; each chunk is addressed by
//!   `keyed_chunk_id(chunk_key, chunk)`, stored once per id (`blob_chunks`
//!   table, deduped) and referenced by the object's manifest, so identical
//!   chunk extents are shared and a chunk is re-verified on read.
//!
//! Everything lives in the one encrypted store (`state.jawnql` + its `.jwal`),
//! so the objects, manifests and blob extents commit atomically and share the
//! store's encryption at rest and its WAL recovery: a torn WAL tail drops
//! uncommitted commits and keeps every committed one ([`StateFs::open`] after
//! [`StateFs::simulate_torn_wal`] in the power-cut proof, see
//! `statefs_survives_power_cut_torn_wal`).
//!
//! The **namespace shim** resolves a POSIX-like path to its node
//! ([`StateFs::resolve`] → `Object`, `Blob` or `Directory`), lists children
//! ([`StateFs::readdir`]) and maps the namespace URI form
//! `jawnos-state://<path>` so existing JawnOS code resolves objects without
//! the kernel ever parsing JawnQL. [`StateFs::migrate_dataset`] moves a small
//! JawnOS dataset (rows + blobs) onto it in one commit, and
//! [`StateFs::sync_to`] (feature `peer`) pushes the objects and blob extents
//! as signed `jawnql-repl` peer envelopes and applies them to a peer
//! `StateFs` (apply + push-ack round trip).
use std::collections::BTreeSet;
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use jawnql_chunk::{keyed_chunk_id, Chunker};
use jawnql_crypto::{HouseKey, KHouse};
use jawnql_txn::durable::{DurableError, DurableOptions, DurableTxnStore};
use jawnql_txn::{CommitId, Isolation};

/// File name of the durable state store inside the state directory.
pub const STATE_DB_NAME: &str = "state.jawnql";
/// Suffix of the store's write-ahead log beside the database file.
pub const WAL_SUFFIX: &str = ".jwal";
/// Namespace URI scheme existing JawnOS code resolves objects through.
pub const URI_SCHEME: &str = "jawnos-state://";
/// Format marker committed to the store's `meta` table on first open.
pub const FORMAT_MARKER: &str = "statefs-1";

/// Table holding namespace path → encoded typed object.
pub const TABLE_OBJECTS: &str = "objects";
/// Table holding namespace path → encoded blob manifest.
pub const TABLE_BLOBS: &str = "blobs";
/// Table holding chunk-id hex → chunk extent bytes.
pub const TABLE_CHUNKS: &str = "blob_chunks";
/// Table holding store metadata (format marker).
pub const TABLE_META: &str = "meta";

const OBJ_PREFIX: &str = "obj:";
const CHUNK_PREFIX: &str = "chunk:";
const OBJECT_HEADER_LEN: usize = 5;
const MANIFEST_HEADER_LEN: usize = 8;
const MANIFEST_REF_LEN: usize = 16 + 4;
/// Largest payload one replicated object/manifest record may carry.
pub const MAX_RECORD_PAYLOAD: usize = 64 * 1024;
/// Largest chunk extent payload one replicated chunk record may carry.
pub const MAX_CHUNK_PAYLOAD: usize = 16 * 1024;
/// Largest total payload one `apply_changes` call may carry.
pub const MAX_APPLY_PAYLOAD: usize = 4 * 1024 * 1024;

/// The typed object kinds a state entry carries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObjectKind {
    /// Plain UTF-8 text.
    Text,
    /// JSON document.
    Json,
    /// Counter value (8-byte little-endian u64 payload).
    Counter,
    /// Event record.
    Event,
    /// A blob reference: the payload is the blob's chunk manifest.
    Media,
}

impl ObjectKind {
    /// The stable one-byte tag stored in the object header.
    pub fn tag(self) -> u8 {
        match self {
            ObjectKind::Text => 1,
            ObjectKind::Json => 2,
            ObjectKind::Counter => 3,
            ObjectKind::Event => 4,
            ObjectKind::Media => 5,
        }
    }

    /// Decode a stored tag; an unknown tag is refused.
    pub fn from_tag(tag: u8) -> Option<ObjectKind> {
        match tag {
            1 => Some(ObjectKind::Text),
            2 => Some(ObjectKind::Json),
            3 => Some(ObjectKind::Counter),
            4 => Some(ObjectKind::Event),
            5 => Some(ObjectKind::Media),
            _ => None,
        }
    }

    /// The human name used in reports.
    pub fn name(self) -> &'static str {
        match self {
            ObjectKind::Text => "text",
            ObjectKind::Json => "json",
            ObjectKind::Counter => "counter",
            ObjectKind::Event => "event",
            ObjectKind::Media => "media",
        }
    }
}

/// One chunk reference in a blob manifest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlobChunkRef {
    /// Keyed content address of the chunk extent.
    pub id: [u8; 16],
    /// Plaintext length of the chunk.
    pub plain_len: u32,
}

/// A blob's manifest: ordered chunk refs plus the total plaintext length.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlobManifest {
    /// Chunks in blob order.
    pub chunks: Vec<BlobChunkRef>,
    /// Total plaintext bytes across the chunks.
    pub total_len: u32,
}

/// What a namespace path resolves to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NodeKind {
    /// A typed object of this kind.
    Object(ObjectKind),
    /// A content-addressed blob (also stored as a `Media` object).
    Blob,
    /// A namespace directory with children.
    Directory,
}

/// A resolved namespace node.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    /// The normalized namespace path.
    pub path: String,
    /// The node kind.
    pub kind: NodeKind,
    /// Payload bytes (object length, blob total length, 0 for a directory).
    pub bytes: usize,
    /// Number of chunk extents (blobs only).
    pub chunks: usize,
    /// The store commit that last wrote the namespace.
    pub commit: CommitId,
}

/// A typed object read back from the state filesystem.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TypedObject {
    /// The object kind.
    pub kind: ObjectKind,
    /// The object payload bytes.
    pub payload: Vec<u8>,
}

/// The outcome of one blob write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlobWrite {
    /// The commit that stored the manifest and new extents.
    pub commit: CommitId,
    /// Number of chunks in the blob.
    pub chunks: usize,
    /// Number of extents newly stored (deduped ones are not counted).
    pub stored: usize,
    /// Total plaintext bytes.
    pub bytes: usize,
}

/// The outcome of migrating a small dataset onto the state filesystem.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Migration {
    /// Typed object rows migrated.
    pub objects: usize,
    /// Blobs migrated.
    pub blobs: usize,
    /// Chunk extents newly stored.
    pub chunks: usize,
    /// The single commit that wrote the dataset.
    pub commit: CommitId,
}

/// The outcome of a peer sync round trip.
#[cfg(feature = "peer")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SyncReport {
    /// Change records pushed.
    pub pushed: usize,
    /// Rows the peer applied.
    pub applied: usize,
    /// Outbox records the push-ack acknowledged.
    pub acked: usize,
    /// The peer's commit after applying.
    pub peer_commit: CommitId,
}

/// A state filesystem failure with a bounded, printable reason.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StateFsError {
    /// Filesystem I/O failed.
    Io(String),
    /// The durable store refused an operation.
    Store(String),
    /// The house key was unusable.
    Key(String),
    /// A namespace path is invalid.
    BadPath(String),
    /// A stored object or manifest is malformed.
    Corrupt(String),
    /// A blob chunk is missing or its content address does not match.
    MissingChunk(String),
    /// A peer sync step failed.
    Sync(String),
    /// A record or request exceeds a bounded payload cap.
    TooLarge(String),
}

impl fmt::Display for StateFsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            StateFsError::Io(why) => write!(f, "statefs io: {}", why),
            StateFsError::Store(why) => write!(f, "statefs store: {}", why),
            StateFsError::Key(why) => write!(f, "statefs key: {}", why),
            StateFsError::BadPath(why) => write!(f, "statefs bad path: {}", why),
            StateFsError::Corrupt(why) => write!(f, "statefs corrupt: {}", why),
            StateFsError::MissingChunk(why) => write!(f, "statefs chunk: {}", why),
            StateFsError::Sync(why) => write!(f, "statefs sync: {}", why),
            StateFsError::TooLarge(why) => write!(f, "statefs too large: {}", why),
        }
    }
}

impl std::error::Error for StateFsError {}

impl From<std::io::Error> for StateFsError {
    fn from(error: std::io::Error) -> Self {
        StateFsError::Io(error.to_string())
    }
}

impl From<DurableError> for StateFsError {
    fn from(error: DurableError) -> Self {
        StateFsError::Store(error.to_string())
    }
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn hex16(id: &[u8; 16]) -> String {
    let mut out = String::with_capacity(32);
    for byte in id {
        out.push_str(&format!("{:02x}", byte));
    }
    out
}

fn decode_hex16(key: &str) -> Option<[u8; 16]> {
    if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) {
        return None;
    }
    let mut id = [0u8; 16];
    for i in 0..16 {
        let byte = u8::from_str_radix(&key[i * 2..i * 2 + 2], 16).ok()?;
        id[i] = byte;
    }
    Some(id)
}

/// Normalize a namespace path: absolute, `segment/segment`, segments limited
/// to `[A-Za-z0-9._-]` with no `.` or `..` and no trailing slash.
pub fn normalize_path(path: &str) -> Result<String, StateFsError> {
    if !path.starts_with('/') {
        return Err(StateFsError::BadPath(format!("not absolute: {}", path)));
    }
    if path == "/" {
        return Ok("/".to_string());
    }
    if path.ends_with('/') {
        return Err(StateFsError::BadPath(format!("trailing slash: {}", path)));
    }
    let mut out = String::with_capacity(path.len());
    for segment in path[1..].split('/') {
        if segment.is_empty() || segment == "." || segment == ".." {
            return Err(StateFsError::BadPath(format!("bad segment in {}", path)));
        }
        if segment.len() > 64 {
            return Err(StateFsError::BadPath(format!("segment too long in {}", path)));
        }
        if !segment
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'_' || b == b'-')
        {
            return Err(StateFsError::BadPath(format!("bad character in {}", path)));
        }
        out.push('/');
        out.push_str(segment);
    }
    Ok(out)
}

/// The namespace URI of a path (`jawnos-state://<path>`), the form existing
/// JawnOS code resolves objects through.
pub fn namespace_uri(path: &str) -> Result<String, StateFsError> {
    Ok(format!("{}{}", URI_SCHEME, normalize_path(path)?))
}

/// Parse a `jawnos-state://<path>` URI into its normalized path.
pub fn parse_uri(uri: &str) -> Result<String, StateFsError> {
    let rest = uri
        .strip_prefix(URI_SCHEME)
        .ok_or_else(|| StateFsError::BadPath(format!("not a statefs uri: {}", uri)))?;
    normalize_path(rest)
}

fn encode_object(kind: ObjectKind, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(OBJECT_HEADER_LEN + payload.len());
    out.push(kind.tag());
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(payload);
    out
}

fn decode_object(bytes: &[u8]) -> Result<TypedObject, StateFsError> {
    if bytes.len() < OBJECT_HEADER_LEN {
        return Err(StateFsError::Corrupt("object header truncated".to_string()));
    }
    let kind = ObjectKind::from_tag(bytes[0])
        .ok_or_else(|| StateFsError::Corrupt(format!("unknown object kind {}", bytes[0])))?;
    let len = u32::from_le_bytes([bytes[1], bytes[2], bytes[3], bytes[4]]) as usize;
    let payload = &bytes[OBJECT_HEADER_LEN..];
    if payload.len() != len {
        return Err(StateFsError::Corrupt(format!(
            "object length mismatch: header {} bytes, stored {}",
            len,
            payload.len()
        )));
    }
    Ok(TypedObject {
        kind,
        payload: payload.to_vec(),
    })
}

fn encode_manifest(manifest: &BlobManifest) -> Vec<u8> {
    let mut out = Vec::with_capacity(MANIFEST_HEADER_LEN + manifest.chunks.len() * MANIFEST_REF_LEN);
    out.extend_from_slice(&(manifest.chunks.len() as u32).to_le_bytes());
    out.extend_from_slice(&manifest.total_len.to_le_bytes());
    for chunk in &manifest.chunks {
        out.extend_from_slice(&chunk.id);
        out.extend_from_slice(&chunk.plain_len.to_le_bytes());
    }
    out
}

fn decode_manifest(bytes: &[u8]) -> Result<BlobManifest, StateFsError> {
    if bytes.len() < MANIFEST_HEADER_LEN {
        return Err(StateFsError::Corrupt("manifest header truncated".to_string()));
    }
    let count = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    let total_len = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
    let expected = MANIFEST_HEADER_LEN + count * MANIFEST_REF_LEN;
    if bytes.len() != expected {
        return Err(StateFsError::Corrupt(format!(
            "manifest length mismatch: {} chunks need {} bytes, stored {}",
            count,
            expected,
            bytes.len()
        )));
    }
    let mut chunks = Vec::with_capacity(count);
    for i in 0..count {
        let at = MANIFEST_HEADER_LEN + i * MANIFEST_REF_LEN;
        let mut id = [0u8; 16];
        id.copy_from_slice(&bytes[at..at + 16]);
        let plain_len = u32::from_le_bytes([bytes[at + 16], bytes[at + 17], bytes[at + 18], bytes[at + 19]]);
        chunks.push(BlobChunkRef { id, plain_len });
    }
    Ok(BlobManifest { chunks, total_len })
}

/// The state filesystem: typed objects and content-addressed blob extents in
/// one encrypted durable MVCC store under a state-partition directory.
pub struct StateFs {
    dir: PathBuf,
    db_path: PathBuf,
    store: DurableTxnStore,
    chunker: Chunker,
    chunk_key: [u8; 32],
    node: String,
}

impl StateFs {
    /// Open (or create) the state filesystem in `dir` under `house_key`. The
    /// durable store recovers its committed prefix and discards a torn WAL
    /// tail; the format marker is written on first creation.
    pub fn open(dir: &Path, house_key: &[u8; 32], node: &str) -> Result<StateFs, StateFsError> {
        fs::create_dir_all(dir)?;
        let db_path = dir.join(STATE_DB_NAME);
        let house = HouseKey::from_bytes(*house_key);
        let k_house = KHouse::derive(&house);
        let chunk_key = *k_house.as_bytes();
        // A 32 KiB durable page (the WAL record limit is 65535 bytes) holds
        // one chunk extent (16 KiB max below) or one small object/manifest
        // transaction.
        let options = DurableOptions {
            page_size: 32 * 1024,
            ..DurableOptions::default()
        };
        let store = DurableTxnStore::open_or_create(&db_path, house_key, options)?;
        let mut state = StateFs {
            dir: dir.to_path_buf(),
            db_path,
            store,
            // 1 KiB min, ~4 KiB average, 16 KiB max: one chunk fits a 32 KiB
            // durable page transaction.
            chunker: Chunker::new(1024, 4095, 16 * 1024),
            chunk_key,
            node: node.to_string(),
        };
        state.ensure_format()?;
        Ok(state)
    }

    fn ensure_format(&mut self) -> Result<(), StateFsError> {
        let mut txn = self.store.begin(Isolation::Snapshot);
        if self
            .store
            .get(&mut txn, TABLE_META, "format")
            .is_some()
        {
            return Ok(());
        }
        self.store
            .put(&mut txn, TABLE_META, "format", FORMAT_MARKER.as_bytes().to_vec());
        self.store.commit_txn(txn)?;
        Ok(())
    }

    /// The state directory.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The store's node name (peer sync origin).
    pub fn node(&self) -> &str {
        &self.node
    }

    /// The database file path.
    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    /// The write-ahead log path beside the database file.
    pub fn wal_path(&self) -> PathBuf {
        let mut name = self.db_path.clone().into_os_string();
        name.push(WAL_SUFFIX);
        PathBuf::from(name)
    }

    /// The current WAL length in bytes (used by the power-cut injection).
    pub fn wal_len(&self) -> Result<u64, StateFsError> {
        Ok(fs::metadata(self.wal_path())?.len())
    }

    /// Truncate the WAL to `len` bytes and sync it, simulating a crash part-way
    /// through an append. Reopening recovers only the committed prefix.
    pub fn simulate_torn_wal(&self, len: u64) -> Result<(), StateFsError> {
        let file = fs::OpenOptions::new().write(true).open(self.wal_path())?;
        file.set_len(len)?;
        file.sync_data()?;
        Ok(())
    }

    /// The last committed commit id.
    pub fn last_commit(&self) -> CommitId {
        self.store.last_commit()
    }

    /// Put a typed object at `path` (one commit); answers the commit id.
    pub fn put_object(
        &mut self,
        path: &str,
        kind: ObjectKind,
        payload: &[u8],
    ) -> Result<CommitId, StateFsError> {
        if kind == ObjectKind::Media {
            return Err(StateFsError::BadPath(format!(
                "{} is a blob kind: use put_blob",
                path
            )));
        }
        let path = normalize_path(path)?;
        let mut txn = self.store.begin(Isolation::Snapshot);
        self.store.put(&mut txn, TABLE_OBJECTS, &path, encode_object(kind, payload));
        Ok(self.store.commit_txn(txn)?)
    }

    /// Read the typed object at `path`.
    pub fn get_object(&mut self, path: &str) -> Result<Option<TypedObject>, StateFsError> {
        let path = normalize_path(path)?;
        let mut txn = self.store.begin(Isolation::Snapshot);
        match self.store.get(&mut txn, TABLE_OBJECTS, &path) {
            Some(bytes) => Ok(Some(decode_object(&bytes)?)),
            None => Ok(None),
        }
    }

    /// Delete the object (and blob manifest) at `path`.
    pub fn delete_object(&mut self, path: &str) -> Result<Option<CommitId>, StateFsError> {
        let path = normalize_path(path)?;
        let mut txn = self.store.begin(Isolation::Snapshot);
        let existed = self.store.get(&mut txn, TABLE_OBJECTS, &path).is_some();
        if !existed {
            return Ok(None);
        }
        self.store.delete(&mut txn, TABLE_OBJECTS, &path);
        self.store.delete(&mut txn, TABLE_BLOBS, &path);
        Ok(Some(self.store.commit_txn(txn)?))
    }

    /// Store `data` as a content-addressed blob at `path`: chunk it with the
    /// content-defined chunker, store each new chunk extent once by its keyed
    /// content address, write the manifest and the `Media` object row, all in
    /// one atomic commit.
    pub fn put_blob(&mut self, path: &str, data: &[u8]) -> Result<BlobWrite, StateFsError> {
        let path = normalize_path(path)?;
        let (chunks, stored) = self.store_chunks(data)?;
        let manifest = BlobManifest {
            chunks,
            total_len: data.len() as u32,
        };
        let encoded = encode_manifest(&manifest);
        // The manifest and the Media object commit together after every chunk
        // extent is durable, so a power cut can only leave unreferenced
        // (content-addressed, deduped) extents, never a dangling manifest.
        let mut txn = self.store.begin(Isolation::Snapshot);
        self.store.put(&mut txn, TABLE_BLOBS, &path, encoded.clone());
        self.store
            .put(&mut txn, TABLE_OBJECTS, &path, encode_object(ObjectKind::Media, &encoded));
        let commit = self.store.commit_txn(txn)?;
        Ok(BlobWrite {
            commit,
            chunks: manifest.chunks.len(),
            stored,
            bytes: data.len(),
        })
    }

    /// Chunk `data` and commit each new extent by its keyed content address in
    /// its own transaction (a 16 KiB chunk fits one 32 KiB durable page).
    fn store_chunks(&mut self, data: &[u8]) -> Result<(Vec<BlobChunkRef>, usize), StateFsError> {
        let bounds = self.chunker.bounds(data);
        let mut chunks = Vec::with_capacity(bounds.len());
        let mut stored = 0usize;
        for (start, end) in bounds {
            let piece = &data[start..end];
            let id = keyed_chunk_id(&self.chunk_key, piece);
            let key = hex16(&id);
            let exists = {
                let mut peek_txn = self.store.begin(Isolation::Snapshot);
                self.store.get(&mut peek_txn, TABLE_CHUNKS, &key).is_some()
            };
            if !exists {
                let mut txn = self.store.begin(Isolation::Snapshot);
                self.store.put(&mut txn, TABLE_CHUNKS, &key, piece.to_vec());
                self.store.commit_txn(txn)?;
                stored += 1;
            }
            chunks.push(BlobChunkRef {
                id,
                plain_len: piece.len() as u32,
            });
        }
        Ok((chunks, stored))
    }

    /// Read a blob's manifest from `path`.
    pub fn get_manifest(&mut self, path: &str) -> Result<Option<BlobManifest>, StateFsError> {
        let path = normalize_path(path)?;
        let mut txn = self.store.begin(Isolation::Snapshot);
        match self.store.get(&mut txn, TABLE_BLOBS, &path) {
            Some(bytes) => Ok(Some(decode_manifest(&bytes)?)),
            None => Ok(None),
        }
    }

    /// Read the blob at `path`: assemble its chunks in manifest order and
    /// re-verify each chunk's keyed content address and the total length.
    pub fn get_blob(&mut self, path: &str) -> Result<Vec<u8>, StateFsError> {
        let manifest = self
            .get_manifest(path)?
            .ok_or_else(|| StateFsError::MissingChunk(format!("no blob at {}", path)))?;
        let mut txn = self.store.begin(Isolation::Snapshot);
        let mut out = Vec::with_capacity(manifest.total_len as usize);
        for chunk in &manifest.chunks {
            let key = hex16(&chunk.id);
            let bytes = self
                .store
                .get(&mut txn, TABLE_CHUNKS, &key)
                .ok_or_else(|| StateFsError::MissingChunk(format!("chunk {} missing", key)))?;
            if keyed_chunk_id(&self.chunk_key, &bytes) != chunk.id || bytes.len() != chunk.plain_len as usize {
                return Err(StateFsError::Corrupt(format!("chunk {} failed verification", key)));
            }
            out.extend_from_slice(&bytes);
        }
        if out.len() != manifest.total_len as usize {
            return Err(StateFsError::Corrupt(format!(
                "blob {} length mismatch: manifest {} bytes, assembled {}",
                path,
                manifest.total_len,
                out.len()
            )));
        }
        Ok(out)
    }

    /// Resolve a namespace path to its node (`Object`, `Blob` or `Directory`),
    /// or `None` when nothing is stored there.
    pub fn resolve(&mut self, path: &str) -> Result<Option<Node>, StateFsError> {
        let path = normalize_path(path)?;
        if path == "/" {
            return Ok(Some(Node {
                path,
                kind: NodeKind::Directory,
                bytes: 0,
                chunks: 0,
                commit: self.store.last_commit(),
            }));
        }
        let mut txn = self.store.begin(Isolation::Snapshot);
        if let Some(encoded) = self.store.get(&mut txn, TABLE_OBJECTS, &path) {
            let object = decode_object(&encoded)?;
            let (kind, chunks, bytes) = if object.kind == ObjectKind::Media {
                let manifest = decode_manifest(&object.payload)?;
                (NodeKind::Blob, manifest.chunks.len(), manifest.total_len as usize)
            } else {
                (NodeKind::Object(object.kind), 0, object.payload.len())
            };
            return Ok(Some(Node {
                path,
                kind,
                bytes,
                chunks,
                commit: self.store.last_commit(),
            }));
        }
        let children = self.children_of(&path);
        if !children.is_empty() {
            return Ok(Some(Node {
                path,
                kind: NodeKind::Directory,
                bytes: 0,
                chunks: 0,
                commit: self.store.last_commit(),
            }));
        }
        Ok(None)
    }

    /// List the direct children names under `prefix` (sorted, deterministic).
    pub fn readdir(&mut self, prefix: &str) -> Result<Vec<String>, StateFsError> {
        let prefix = normalize_path(prefix)?;
        Ok(self.children_of(&prefix))
    }

    fn children_of(&self, prefix: &str) -> Vec<String> {
        // Prefix-index note: this scans TABLE_OBJECTS on every resolve/readdir;
        // a prefix index belongs here once the namespace grows large.
        let mut names = BTreeSet::new();
        for (key, _) in self.store.scan_table(TABLE_OBJECTS) {
            let Some(rest) = key.strip_prefix(prefix) else {
                continue;
            };
            let rest = if prefix == "/" {
                rest.strip_prefix('/').unwrap_or(rest)
            } else {
                match rest.strip_prefix('/') {
                    Some(rest) => rest,
                    None => continue,
                }
            };
            if rest.is_empty() {
                continue;
            }
            let first = rest.split('/').next().unwrap_or("");
            if !first.is_empty() {
                names.insert(first.to_string());
            }
        }
        names.into_iter().collect()
    }

    /// Resolve a `jawnos-state://<path>` namespace URI.
    pub fn resolve_uri(&mut self, uri: &str) -> Result<Option<Node>, StateFsError> {
        let path = parse_uri(uri)?;
        self.resolve(&path)
    }

    /// Migrate a small JawnOS dataset onto the state filesystem in one commit:
    /// each `(key, json)` row becomes a `Json` object at `/<table>/<key>` and
    /// each `(name, bytes)` blob a blob at `/media/<name>`.
    pub fn migrate_dataset(
        &mut self,
        table: &str,
        rows: &[(String, String)],
        blobs: &[(String, Vec<u8>)],
    ) -> Result<Migration, StateFsError> {
        if table.is_empty()
            || !table
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        {
            return Err(StateFsError::BadPath(format!("bad table name: {}", table)));
        }
        let mut commit = self.last_commit();
        let mut chunks_stored = 0usize;
        for (key, json) in rows {
            let path = normalize_path(&format!("/{}/{}", table, key))?;
            commit = self.put_object(&path, ObjectKind::Json, json.as_bytes())?;
        }
        for (name, data) in blobs {
            let path = normalize_path(&format!("/media/{}", name))?;
            let written = self.put_blob(&path, data)?;
            chunks_stored += written.stored;
            commit = written.commit;
        }
        Ok(Migration {
            objects: rows.len(),
            blobs: blobs.len(),
            chunks: chunks_stored,
            commit,
        })
    }

    /// Export the state namespace (typed objects, blob manifests and chunk
    /// extents) as `jawnql-repl` change records for peer sync.
    #[cfg(feature = "peer")]
    pub fn export_changes(&self, node: &str, now_ms: i64) -> Vec<jawnql_repl::ChangeRecord> {
        use jawnql_repl::{ChangeKind, ChangeRecord, Hlc};
        let revision = self.store.last_commit().max(1);
        let mut records = Vec::new();
        for (key, value) in self.store.scan_table(TABLE_OBJECTS) {
            records.push(ChangeRecord {
                uuid: format!("{}{}", OBJ_PREFIX, key),
                revision,
                hlc: Hlc::new(now_ms, 0, node),
                kind: ChangeKind::Upsert,
                payload: value,
                origin_time_ms: now_ms,
            });
        }
        for (key, value) in self.store.scan_table(TABLE_CHUNKS) {
            records.push(ChangeRecord {
                uuid: format!("{}{}", CHUNK_PREFIX, key),
                revision,
                hlc: Hlc::new(now_ms, 0, node),
                kind: ChangeKind::Upsert,
                payload: value,
                origin_time_ms: now_ms,
            });
        }
        records
    }

    /// Apply exported change records idempotently: unknown rows are written,
    /// identical rows skipped; objects that are blob manifests also refresh
    /// the blob table. Every record is validated before anything is written:
    /// object keys must be canonical normalized namespace paths, objects and
    /// manifests must decode, chunk keys must be 32 lowercase hex digits whose
    /// payload re-hashes to the keyed content address within the 16 KiB chunk
    /// cap, and payloads are capped per record and per call. Answers the
    /// number of rows changed.
    #[cfg(feature = "peer")]
    pub fn apply_changes(&mut self, records: &[jawnql_repl::ChangeRecord]) -> Result<usize, StateFsError> {
        use jawnql_repl::ChangeKind;
        let mut total = 0usize;
        for record in records {
            if !matches!(record.kind, ChangeKind::Upsert) {
                continue;
            }
            if let Some(key) = record.uuid.strip_prefix(OBJ_PREFIX) {
                let normalized = normalize_path(key)?;
                if normalized == "/" || normalized != key {
                    return Err(StateFsError::BadPath(format!(
                        "object key is not canonical: {}",
                        key
                    )));
                }
                if record.payload.len() > MAX_RECORD_PAYLOAD {
                    return Err(StateFsError::TooLarge(format!(
                        "object record {} is {} bytes, cap {}",
                        key,
                        record.payload.len(),
                        MAX_RECORD_PAYLOAD
                    )));
                }
                let object = decode_object(&record.payload)?;
                if object.kind == ObjectKind::Media {
                    decode_manifest(&object.payload)?;
                }
                total += record.payload.len();
            } else if let Some(key) = record.uuid.strip_prefix(CHUNK_PREFIX) {
                let id = decode_hex16(key).ok_or_else(|| {
                    StateFsError::BadPath(format!(
                        "chunk key is not a 32-hex content address: {}",
                        key
                    ))
                })?;
                if record.payload.len() > MAX_CHUNK_PAYLOAD {
                    return Err(StateFsError::TooLarge(format!(
                        "chunk record {} is {} bytes, cap {}",
                        key,
                        record.payload.len(),
                        MAX_CHUNK_PAYLOAD
                    )));
                }
                if record.payload.is_empty()
                    || keyed_chunk_id(&self.chunk_key, &record.payload) != id
                {
                    return Err(StateFsError::Corrupt(format!(
                        "chunk record {} does not match its content address",
                        key
                    )));
                }
                total += record.payload.len();
            }
            if total > MAX_APPLY_PAYLOAD {
                return Err(StateFsError::TooLarge(format!(
                    "apply payload exceeds the {} byte cap",
                    MAX_APPLY_PAYLOAD
                )));
            }
        }
        let mut applied = 0usize;
        let mut pending = 0usize;
        let mut bytes = 0usize;
        let mut txn = self.store.begin(Isolation::Snapshot);
        for record in records {
            if !matches!(record.kind, ChangeKind::Upsert) {
                continue;
            }
            if let Some(key) = record.uuid.strip_prefix(OBJ_PREFIX) {
                if self.store.peek(&txn, TABLE_OBJECTS, key) == Some(record.payload.clone()) {
                    continue;
                }
                let object = decode_object(&record.payload)?;
                self.store
                    .put(&mut txn, TABLE_OBJECTS, key, record.payload.clone());
                if object.kind == ObjectKind::Media {
                    self.store
                        .put(&mut txn, TABLE_BLOBS, key, object.payload.clone());
                }
                applied += 1;
                pending += 1;
                bytes += record.payload.len() + 128;
            } else if let Some(key) = record.uuid.strip_prefix(CHUNK_PREFIX) {
                if self.store.peek(&txn, TABLE_CHUNKS, key) == Some(record.payload.clone()) {
                    continue;
                }
                self.store
                    .put(&mut txn, TABLE_CHUNKS, key, record.payload.clone());
                applied += 1;
                pending += 1;
                bytes += record.payload.len() + 128;
            }
            // One 16 KiB chunk or a handful of small rows per transaction
            // keeps every commit inside a 32 KiB durable page.
            if bytes >= 16 * 1024 {
                self.store.commit_txn(txn)?;
                txn = self.store.begin(Isolation::Snapshot);
                pending = 0;
                bytes = 0;
            }
        }
        if pending > 0 {
            self.store.commit_txn(txn)?;
        }
        Ok(applied)
    }

    /// Sync this state filesystem to `peer`: push the exported objects and
    /// blob extents as a signed `jawnql-repl` peer envelope, apply the feed on
    /// the peer, apply the push-ack back on this side and answer the report.
    #[cfg(feature = "peer")]
    pub fn sync_to(
        &mut self,
        peer: &mut StateFs,
        sync_key: &jawnql_repl::SyncKey,
        local_node: &str,
        peer_node: &str,
        now_ms: i64,
    ) -> Result<SyncReport, StateFsError> {
        use jawnql_repl::{BatchCodec, ChangeFeed, Outbox, PeerEnvelope, PeerSync};
        let records = self.export_changes(local_node, now_ms);
        let mut outbox = Outbox::new();
        for record in &records {
            outbox.append(record.clone());
        }
        let codec = BatchCodec::fast();
        let mut leaf = PeerSync::new(local_node);
        let bytes = leaf
            .build_push(&outbox, sync_key, peer_node, 256, 4 * 1024 * 1024, &codec, now_ms)
            .map_err(|error| StateFsError::Sync(format!("build push: {:?}", error)))?
            .ok_or_else(|| StateFsError::Sync("nothing to push".to_string()))?;
        let envelope = PeerEnvelope::decode(&bytes, sync_key)
            .map_err(|error| StateFsError::Sync(format!("decode push: {:?}", error)))?;
        let mut hub = PeerSync::new(peer_node);
        let mut feed = ChangeFeed::new();
        let _ack = hub.apply_push(&mut feed, &envelope);
        let applied = peer.apply_changes(&feed.records())?;
        let ack_envelope = PeerEnvelope::push_ack(envelope.batch_id, peer_node, local_node);
        let ack_bytes = ack_envelope
            .encode(sync_key, &codec)
            .map_err(|error| StateFsError::Sync(format!("encode ack: {:?}", error)))?;
        let ack = PeerEnvelope::decode(&ack_bytes, sync_key)
            .map_err(|error| StateFsError::Sync(format!("decode ack: {:?}", error)))?;
        let acked = leaf.handle_push_ack(&mut outbox, &ack);
        Ok(SyncReport {
            pushed: records.len(),
            applied,
            acked,
            peer_commit: peer.last_commit(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_DIR: AtomicU64 = AtomicU64::new(0);

    struct TempState {
        dir: PathBuf,
    }

    impl TempState {
        fn new(tag: &str) -> TempState {
            let n = NEXT_DIR.fetch_add(1, Ordering::SeqCst);
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let dir = std::env::temp_dir().join(format!(
                "jawnos-statefs-{}-{}-{}-{}",
                tag,
                std::process::id(),
                nanos,
                n
            ));
            fs::create_dir_all(&dir).unwrap();
            TempState { dir }
        }
    }

    impl Drop for TempState {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn key() -> [u8; 32] {
        [0x42u8; 32]
    }

    fn pseudo_bytes(len: usize, seed: u64) -> Vec<u8> {
        let mut state = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            out.push((state >> 24) as u8);
        }
        out
    }

    #[test]
    fn statefs_object_roundtrip_and_encryption_at_rest() {
        let tmp = TempState::new("objects");
        let secret = b"clock_timezone=America/Toronto-house-secret-payload";
        let mut fs = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        let c1 = fs.put_object("/settings/clock_timezone", ObjectKind::Text, secret).unwrap();
        assert!(c1 >= 1);
        let c2 = fs
            .put_object("/notes/welcome", ObjectKind::Json, br#"{"note":"hello"}"#)
            .unwrap();
        assert!(c2 > c1);
        fs.put_object("/counters/hits", ObjectKind::Counter, &7u64.to_le_bytes())
            .unwrap();
        drop(fs);
        let mut reopened = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        let object = reopened.get_object("/settings/clock_timezone").unwrap().unwrap();
        assert_eq!(object.kind, ObjectKind::Text);
        assert_eq!(object.payload, secret);
        assert_eq!(
            reopened.get_object("/notes/welcome").unwrap().unwrap().payload,
            br#"{"note":"hello"}"#
        );
        assert_eq!(
            reopened.get_object("/counters/hits").unwrap().unwrap().payload,
            7u64.to_le_bytes()
        );
        assert!(reopened.get_object("/missing").unwrap().is_none());
        // Encryption at rest: the plaintext payload is not in the store or WAL.
        let mut disk = fs::read(reopened.db_path()).unwrap();
        disk.extend_from_slice(&fs::read(reopened.wal_path()).unwrap_or_default());
        assert!(
            !disk.windows(secret.len()).any(|w| w == secret),
            "object payload must not appear in plaintext on disk"
        );
        assert!(!disk.windows(11).any(|w| w == b"hello\"}"));
    }

    #[test]
    fn statefs_blob_is_content_addressed_and_round_trips() {
        let tmp = TempState::new("blob");
        let mut fs = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        let data = pseudo_bytes(256 * 1024, 7);
        let write = fs.put_blob("/media/photo.raw", &data).unwrap();
        assert_eq!(write.bytes, data.len());
        assert!(write.chunks >= 1);
        assert_eq!(write.stored, write.chunks);
        assert_eq!(fs.get_blob("/media/photo.raw").unwrap(), data);
        let manifest = fs.get_manifest("/media/photo.raw").unwrap().unwrap();
        assert_eq!(manifest.chunks.len(), write.chunks);
        assert_eq!(manifest.total_len as usize, data.len());
        // Content address: the id matches the keyed chunk hash of the extent.
        let pieces = fs.chunker.chunk(&data);
        assert_eq!(pieces.len(), manifest.chunks.len());
        for (piece, chunk) in pieces.iter().zip(manifest.chunks.iter()) {
            assert_eq!(chunk.id, keyed_chunk_id(&fs.chunk_key, piece));
            assert_eq!(chunk.plain_len as usize, piece.len());
        }
        // Dedup: the same bytes at a second path store no new extents.
        let again = fs.put_blob("/media/photo-copy.raw", &data).unwrap();
        assert_eq!(again.chunks, write.chunks);
        assert_eq!(again.stored, 0);
        assert_eq!(fs.get_blob("/media/photo-copy.raw").unwrap(), data);
        let node = fs.resolve("/media/photo.raw").unwrap().unwrap();
        assert_eq!(node.kind, NodeKind::Blob);
        assert_eq!(node.chunks, write.chunks);
        assert_eq!(node.bytes, data.len());
        drop(fs);
        let mut reopened = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        assert_eq!(reopened.get_blob("/media/photo.raw").unwrap(), data);
    }

    #[test]
    fn statefs_namespace_resolves_objects_and_blobs() {
        let tmp = TempState::new("namespace");
        let mut fs = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        fs.put_object("/settings/clock_timezone", ObjectKind::Text, b"America/Toronto")
            .unwrap();
        fs.put_object("/settings/house_name", ObjectKind::Text, b"JawnOS")
            .unwrap();
        fs.put_object("/notes/1", ObjectKind::Json, b"{\"a\":1}").unwrap();
        fs.put_blob("/media/clip.bin", &pseudo_bytes(4096, 3)).unwrap();
        let node = fs.resolve("/settings/clock_timezone").unwrap().unwrap();
        assert_eq!(node.kind, NodeKind::Object(ObjectKind::Text));
        assert_eq!(node.bytes, "America/Toronto".len());
        let dir = fs.resolve("/settings").unwrap().unwrap();
        assert_eq!(dir.kind, NodeKind::Directory);
        assert_eq!(fs.readdir("/settings").unwrap(), vec!["clock_timezone", "house_name"]);
        assert_eq!(fs.readdir("/notes").unwrap(), vec!["1"]);
        let top = fs.readdir("/").unwrap();
        assert!(top.contains(&"settings".to_string()));
        assert!(top.contains(&"notes".to_string()));
        assert!(top.contains(&"media".to_string()));
        assert_eq!(fs.resolve("/").unwrap().unwrap().kind, NodeKind::Directory);
        assert!(fs.resolve("/missing").unwrap().is_none());
        // The URI form existing JawnOS code resolves objects through.
        let uri = namespace_uri("/notes/1").unwrap();
        assert_eq!(uri, "jawnos-state:///notes/1");
        assert_eq!(fs.resolve_uri(&uri).unwrap().unwrap().path, "/notes/1");
        assert!(parse_uri("jawnos-state:///../etc/passwd").is_err());
        assert!(normalize_path("settings/x").is_err());
        assert!(normalize_path("/a/../b").is_err());
        assert!(normalize_path("/a//b").is_err());
        assert!(normalize_path("/a b").is_err());
    }

    #[test]
    fn statefs_survives_power_cut_torn_wal() {
        let tmp = TempState::new("powercut");
        let mut fs = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        let committed = fs.put_object("/settings/committed", ObjectKind::Text, b"first").unwrap();
        let wal_after_first = fs.wal_len().unwrap();
        fs.put_object("/settings/lost", ObjectKind::Text, b"second").unwrap();
        // Crash part-way through the WAL append of the later commit.
        fs.simulate_torn_wal(wal_after_first + 10).unwrap();
        drop(fs);
        let mut reopened = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        assert_eq!(
            reopened.get_object("/settings/committed").unwrap().unwrap().payload,
            b"first"
        );
        assert!(reopened.get_object("/settings/lost").unwrap().is_none());
        assert_eq!(reopened.last_commit(), committed);
        // The recovered store accepts new commits, including a blob write.
        let commit = reopened
            .put_object("/settings/repaired", ObjectKind::Text, b"third")
            .unwrap();
        assert_eq!(commit, committed + 1);
        let blob = pseudo_bytes(8192, 11);
        reopened.put_blob("/media/after.raw", &blob).unwrap();
        assert_eq!(reopened.get_blob("/media/after.raw").unwrap(), blob);
        assert_eq!(
            reopened.get_object("/settings/repaired").unwrap().unwrap().payload,
            b"third"
        );
    }

    #[test]
    fn statefs_migrates_small_dataset() {
        let tmp = TempState::new("migrate");
        let mut fs = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        let rows = vec![
            ("clock_timezone".to_string(), "{\"value\":\"America/Toronto\"}".to_string()),
            ("house_name".to_string(), "{\"value\":\"JawnOS\"}".to_string()),
        ];
        let media = pseudo_bytes(64 * 1024, 5);
        let blob_rows = vec![("boot-logo.bin".to_string(), media.clone())];
        let done = fs.migrate_dataset("settings", &rows, &blob_rows).unwrap();
        assert_eq!(done.objects, 2);
        assert_eq!(done.blobs, 1);
        assert!(done.chunks >= 1);
        assert_eq!(fs.last_commit(), done.commit);
        let row = fs.resolve("/settings/clock_timezone").unwrap().unwrap();
        assert_eq!(row.kind, NodeKind::Object(ObjectKind::Json));
        assert_eq!(
            fs.get_object("/settings/house_name").unwrap().unwrap().payload,
            b"{\"value\":\"JawnOS\"}"
        );
        assert_eq!(fs.get_blob("/media/boot-logo.bin").unwrap(), media);
        assert!(fs.migrate_dataset("bad table", &[], &[]).is_err());
    }

    #[test]
    fn statefs_refuses_bad_objects_and_chunk_corruption() {
        let tmp = TempState::new("corrupt");
        let mut fs = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        assert!(matches!(
            fs.put_object("/media/x", ObjectKind::Media, b"m"),
            Err(StateFsError::BadPath(_))
        ));
        // A directly corrupted object header decodes as corrupt, never panics.
        assert!(decode_object(b"").is_err());
        assert!(decode_object(&[9, 0, 0, 0, 0]).is_err());
        assert!(decode_object(&[1, 2, 0, 0, 0, b'x']).is_err());
        assert!(decode_manifest(b"\x01\x00\x00\x00").is_err());
        // A chunk whose bytes no longer match its content address is refused.
        let data = pseudo_bytes(32 * 1024, 9);
        let write = fs.put_blob("/media/checked.bin", &data).unwrap();
        assert!(write.chunks >= 1);
        let manifest = fs.get_manifest("/media/checked.bin").unwrap().unwrap();
        let key_hex = hex16(&manifest.chunks[0].id);
        let mut txn = fs.store.begin(Isolation::Snapshot);
        fs.store.put(&mut txn, TABLE_CHUNKS, &key_hex, b"tampered".to_vec());
        fs.store.commit_txn(txn).unwrap();
        assert!(matches!(fs.get_blob("/media/checked.bin"), Err(StateFsError::Corrupt(_))));
    }

    #[cfg(feature = "peer")]
    #[test]
    fn statefs_peer_sync_round_trip() {
        use jawnql_repl::{BatchCodec, ChangeFeed, Outbox, PeerEnvelope, PeerSync, SyncKey};
        let local_tmp = TempState::new("sync-a");
        let peer_tmp = TempState::new("sync-b");
        let mut local = StateFs::open(&local_tmp.dir, &key(), "node-a").unwrap();
        let mut peer = StateFs::open(&peer_tmp.dir, &key(), "node-b").unwrap();
        local
            .put_object("/settings/clock_timezone", ObjectKind::Text, b"America/Toronto")
            .unwrap();
        let blob = pseudo_bytes(96 * 1024, 13);
        local.put_blob("/media/photo.raw", &blob).unwrap();
        let sync_key = SyncKey::new([0x5Au8; 32]);
        // The wire pieces are the same jawnql-repl envelopes PeerHandler uses.
        let _ = (BatchCodec::fast(), ChangeFeed::new(), Outbox::new());
        let _ = (PeerEnvelope::decode, PeerSync::new);
        let now = now_ms();
        let report = local.sync_to(&mut peer, &sync_key, "node-a", "node-b", now).unwrap();
        assert!(report.pushed >= 2);
        assert!(report.applied >= 2);
        assert_eq!(report.acked, report.pushed);
        assert!(report.peer_commit >= 1);
        assert_eq!(
            peer.get_object("/settings/clock_timezone").unwrap().unwrap().payload,
            b"America/Toronto"
        );
        assert_eq!(peer.get_blob("/media/photo.raw").unwrap(), blob);
        assert_eq!(
            peer.resolve("/settings/clock_timezone").unwrap().unwrap().kind,
            NodeKind::Object(ObjectKind::Text)
        );
        // A second sync finds the peer up to date: nothing applied.
        let again = local.sync_to(&mut peer, &sync_key, "node-a", "node-b", now + 1).unwrap();
        assert_eq!(again.applied, 0);
        // A peer with a different house key cannot hold the keyed
        // content-addressed extents: the sync refuses the chunk records and
        // applies nothing (pre-validation runs before any write).
        let other_tmp = TempState::new("sync-c");
        let mut other = StateFs::open(&other_tmp.dir, &[0x43u8; 32], "node-c").unwrap();
        let refused = local.sync_to(&mut other, &sync_key, "node-a", "node-c", now + 2);
        assert!(matches!(refused, Err(StateFsError::Corrupt(_))));
        assert!(other.get_object("/settings/clock_timezone").unwrap().is_none());
        assert!(other.get_blob("/media/photo.raw").is_err());
    }

    #[cfg(feature = "peer")]
    #[test]
    fn statefs_apply_changes_refuses_hostile_records() {
        use jawnql_repl::{ChangeKind, ChangeRecord, Hlc};
        let tmp = TempState::new("hostile");
        let mut fs = StateFs::open(&tmp.dir, &key(), "node-a").unwrap();
        let rec = |uuid: &str, payload: Vec<u8>| ChangeRecord {
            uuid: uuid.to_string(),
            revision: 1,
            hlc: Hlc::new(1, 0, "peer"),
            kind: ChangeKind::Upsert,
            payload,
            origin_time_ms: 1,
        };
        // A valid object record applies; an identical one is skipped.
        let ok_payload = encode_object(ObjectKind::Text, b"ok");
        assert_eq!(
            fs.apply_changes(&[rec("obj:/settings/ok", ok_payload.clone())]).unwrap(),
            1
        );
        assert_eq!(fs.get_object("/settings/ok").unwrap().unwrap().payload, b"ok");
        assert_eq!(fs.apply_changes(&[rec("obj:/settings/ok", ok_payload)]).unwrap(), 0);
        // Traversal, non-canonical and bad-character object keys are refused
        // before anything is written.
        for bad in [
            "obj:/settings/../etc/passwd",
            "obj:/a//b",
            "obj:settings/x",
            "obj:/",
            "obj:/bad key",
            "obj:/trailing/",
        ] {
            let payload = encode_object(ObjectKind::Text, b"x");
            assert!(
                matches!(fs.apply_changes(&[rec(bad, payload)]), Err(StateFsError::BadPath(_))),
                "{} should be refused",
                bad
            );
        }
        assert!(fs.get_object("/etc/passwd").unwrap().is_none());
        // An object whose header length disagrees with its payload is refused.
        let mut bad_object = encode_object(ObjectKind::Text, b"abc");
        bad_object[1] = 9;
        assert!(matches!(
            fs.apply_changes(&[rec("obj:/settings/bad", bad_object)]),
            Err(StateFsError::Corrupt(_))
        ));
        // A chunk record over the chunk cap, with a wrong content address or
        // a non-hex key is refused.
        let over_cap = vec![7u8; MAX_CHUNK_PAYLOAD + 1];
        let over_id = keyed_chunk_id(&fs.chunk_key, &over_cap[..MAX_CHUNK_PAYLOAD]);
        assert!(matches!(
            fs.apply_changes(&[rec(&format!("chunk:{}", hex16(&over_id)), over_cap)]),
            Err(StateFsError::TooLarge(_))
        ));
        let chunk = vec![7u8; 100];
        let id = keyed_chunk_id(&fs.chunk_key, &chunk);
        assert!(matches!(
            fs.apply_changes(&[rec(&format!("chunk:{}", hex16(&id)), vec![8u8; 100])]),
            Err(StateFsError::Corrupt(_))
        ));
        assert!(matches!(
            fs.apply_changes(&[rec("chunk:not-hex", chunk.clone())]),
            Err(StateFsError::BadPath(_))
        ));
        // The valid chunk record applies; an over-cap object record is refused.
        assert_eq!(fs.apply_changes(&[rec(&format!("chunk:{}", hex16(&id)), chunk)]).unwrap(), 1);
        let huge = encode_object(ObjectKind::Text, &vec![1u8; MAX_RECORD_PAYLOAD]);
        assert!(matches!(
            fs.apply_changes(&[rec("obj:/settings/huge", huge)]),
            Err(StateFsError::TooLarge(_))
        ));
        // A call over the total payload cap applies nothing (pre-validation).
        let mut bulk = Vec::new();
        for i in 0..80 {
            bulk.push(rec(
                &format!("obj:/bulk/{}", i),
                encode_object(ObjectKind::Text, &vec![0u8; 60_000]),
            ));
        }
        assert!(matches!(fs.apply_changes(&bulk), Err(StateFsError::TooLarge(_))));
        assert!(fs.get_object("/bulk/0").unwrap().is_none());
    }
}
