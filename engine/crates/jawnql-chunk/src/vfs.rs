//! Pooled virtual filesystem phase-1 prototype (docs/jawnql.md decision 25,
//! job 00001132).
//!
//! This module is the phase-1 measurement prototype for the pooled VFS:
//!
//! * **Metadata schema.** [`VFS_NODE_COLUMNS`], [`VFS_CHUNK_REF_COLUMNS`]
//!   and [`VFS_SCHEMA_SQL`] pin the native `vfs_node` and `vfs_chunk_ref`
//!   tables from decision 25 (`path_id` keyed node metadata plus the
//!   ordered chunk manifest with a path-parent and a chunk index).
//! * **Pooled store prototype.** [`PooledVfs`] puts a small media/archive
//!   tree behind the existing slice-8 [`ChunkStore`]: each file is
//!   content-defined chunked, stored with the >=12.5% compression policy,
//!   deduplicated by keyed/content chunk id, and given a `vfs_node` plus
//!   ordered `vfs_chunk_ref` rows; [`PooledVfs::read_file`] reassembles a
//!   file from its manifest, and [`PooledVfs::stats`] measures the
//!   storage saved (dedupe + compression).
//! * **Leaf read-through cache and eviction.** [`LeafCache`] is the phone
//!   leaf side: [`LeafCache::read_through`] serves cached chunks, fetches
//!   missing chunks from the hub on demand and materializes the file
//!   (the phase-1 materialize-on-read fallback), while
//!   [`LeafCache::evict_cold`] drops cold, unpinned chunks and
//!   [`LeafCache::reserve_recording_floor`] enforces the phone recording
//!   floor (`min(10% of storage, 20 GiB`).
//!
//! Domain/Archive.pm and Domain/File.pm behaviour is unchanged until phase
//! 2/3; this module is compiled with the crate and measured by
//! `examples/vfs_prototype.rs`.

use crate::{
    BoundedCache, ChunkError, ChunkId, ChunkRef, ChunkStore, Chunker, Compression, Manifest,
};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

/// Schema version for the phase-1 VFS metadata tables.
pub const VFS_SCHEMA_VERSION: u32 = 1;

/// Native table holding pooled namespace nodes.
pub const VFS_NODE_TABLE: &str = "vfs_node";

/// Native table holding each node's ordered chunk manifest.
pub const VFS_CHUNK_REF_TABLE: &str = "vfs_chunk_ref";

/// A stable content/path key (16 bytes, SHA-256 domain-separated).
pub type PathId = [u8; 16];

/// Plaintext SHA-256 content hash (per-file identity and migration key).
pub type ContentHash = [u8; 32];

/// `vfs_node` columns in declaration order (name, SQL type/constraint).
pub const VFS_NODE_COLUMNS: &[(&str, &str)] = &[
    ("path_id", "BLOB PRIMARY KEY"),
    ("parent", "BLOB"),
    ("name", "TEXT NOT NULL"),
    ("kind", "TEXT NOT NULL"),
    ("mode", "INTEGER NOT NULL"),
    ("owner", "TEXT NOT NULL"),
    ("mtime_ms", "INTEGER NOT NULL"),
    ("size", "INTEGER NOT NULL"),
    ("content_hash", "BLOB"),
    ("revision", "INTEGER NOT NULL"),
    ("tombstone", "INTEGER NOT NULL DEFAULT 0"),
    ("local_only", "INTEGER NOT NULL DEFAULT 0"),
    ("pinned_until", "INTEGER NOT NULL DEFAULT 0"),
];

/// `vfs_chunk_ref` columns in declaration order (name, SQL type/constraint).
pub const VFS_CHUNK_REF_COLUMNS: &[(&str, &str)] = &[
    ("node", "BLOB NOT NULL"),
    ("seq", "INTEGER NOT NULL"),
    ("offset", "INTEGER NOT NULL"),
    ("length", "INTEGER NOT NULL"),
    ("chunk_id", "BLOB NOT NULL"),
];

/// The phase-1 native schema DDL for the pooled VFS metadata tables.
pub const VFS_SCHEMA_SQL: &str = "\
CREATE TABLE vfs_node (
  path_id BLOB PRIMARY KEY,
  parent BLOB,
  name TEXT NOT NULL,
  kind TEXT NOT NULL,
  mode INTEGER NOT NULL,
  owner TEXT NOT NULL,
  mtime_ms INTEGER NOT NULL,
  size INTEGER NOT NULL,
  content_hash BLOB,
  revision INTEGER NOT NULL,
  tombstone INTEGER NOT NULL DEFAULT 0,
  local_only INTEGER NOT NULL DEFAULT 0,
  pinned_until INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX vfs_node_parent_name ON vfs_node(parent, name);
CREATE TABLE vfs_chunk_ref (
  node BLOB NOT NULL,
  seq INTEGER NOT NULL,
  offset INTEGER NOT NULL,
  length INTEGER NOT NULL,
  chunk_id BLOB NOT NULL,
  PRIMARY KEY (node, seq)
);
CREATE INDEX vfs_chunk_ref_chunk ON vfs_chunk_ref(chunk_id);
";

/// Bytes in one gibibyte (phone recording floor and cache budgets).
pub const GIB: u64 = 1024 * 1024 * 1024;

/// The phone recording floor is 10% of device storage...
pub const PHONE_RECORDING_FLOOR_PERCENT: u64 = 10;

/// ...capped at 20 GiB.
pub const PHONE_RECORDING_FLOOR_CAP_BYTES: u64 = 20 * GIB;

/// Default recent window for a leaf's kept nodes (30 days).
pub const DEFAULT_RECENT_WINDOW_MS: i64 = 30 * 24 * 60 * 60 * 1000;

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{:02x}", b)).collect()
}

/// Canonical namespace path: leading `/`, no duplicate or trailing
/// slashes, no `.`/`..` segments. `//a//b/` becomes `/a/b`.
pub fn canonical_path(path: &str) -> Result<String, VfsError> {
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return Err(VfsError::InvalidPath(path.to_string()));
    }
    let mut parts: Vec<&str> = Vec::new();
    for part in trimmed.split('/') {
        match part {
            "" | "." => continue,
            ".." => return Err(VfsError::InvalidPath(path.to_string())),
            other => parts.push(other),
        }
    }
    Ok(format!("/{}", parts.join("/")))
}

fn parent_of(canonical: &str) -> String {
    if canonical == "/" {
        return "/".to_string();
    }
    match canonical.rfind('/') {
        Some(0) | None => "/".to_string(),
        Some(idx) => canonical[..idx].to_string(),
    }
}

fn name_of(canonical: &str) -> String {
    if canonical == "/" {
        return "/".to_string();
    }
    match canonical.rfind('/') {
        Some(idx) => canonical[idx + 1..].to_string(),
        None => canonical.to_string(),
    }
}

/// The `path_id` key for a canonical namespace path.
pub fn path_id(canonical_path: &str) -> PathId {
    let mut hasher = Sha256::new();
    hasher.update(b"jawnql-vfs-path-v1");
    hasher.update(canonical_path.as_bytes());
    let digest = hasher.finalize();
    let mut id = [0u8; 16];
    id.copy_from_slice(&digest[..16]);
    id
}

/// The plaintext SHA-256 content hash of a file.
pub fn content_hash(data: &[u8]) -> ContentHash {
    let digest = Sha256::digest(data);
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

/// The phone recording floor: `min(10% of storage, 20 GiB)`.
pub fn phone_recording_floor_bytes(storage_bytes: u64) -> u64 {
    let pct = ((storage_bytes as u128 * PHONE_RECORDING_FLOOR_PERCENT as u128) / 100) as u64;
    pct.min(PHONE_RECORDING_FLOOR_CAP_BYTES)
}

/// Why a VFS operation was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VfsError {
    /// Path is empty, NUL-bearing or escapes the namespace.
    InvalidPath(String),
    /// No live node at the path.
    NotFound(String),
    /// Path is not a regular file.
    NotAFile(String),
    /// Path component is not a directory.
    NotADirectory(String),
    /// Path is a directory where a file was expected.
    IsDirectory(String),
    /// Chunk store failure.
    Chunk(ChunkError),
    /// A leaf read needed a chunk the leaf does not hold while offline.
    Offline(String),
    /// The leaf outbox is full (its entry limit would be exceeded).
    OutboxFull(usize),
}

impl VfsError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            VfsError::InvalidPath(_) => "VFS_INVALID_PATH",
            VfsError::NotFound(_) => "VFS_NOT_FOUND",
            VfsError::NotAFile(_) => "VFS_NOT_A_FILE",
            VfsError::NotADirectory(_) => "VFS_NOT_A_DIRECTORY",
            VfsError::IsDirectory(_) => "VFS_IS_DIRECTORY",
            VfsError::Chunk(_) => "VFS_CHUNK",
            VfsError::Offline(_) => "VFS_OFFLINE",
            VfsError::OutboxFull(_) => "VFS_OUTBOX_FULL",
        }
    }
}

impl fmt::Display for VfsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            VfsError::InvalidPath(path) => write!(f, "invalid VFS path: {}", path),
            VfsError::NotFound(path) => write!(f, "VFS node not found: {}", path),
            VfsError::NotAFile(path) => write!(f, "VFS path is not a file: {}", path),
            VfsError::NotADirectory(path) => write!(f, "VFS path is not a directory: {}", path),
            VfsError::IsDirectory(path) => write!(f, "VFS path is a directory: {}", path),
            VfsError::Chunk(err) => write!(f, "VFS chunk error: {}", err),
            VfsError::Offline(detail) => write!(f, "VFS offline: {}", detail),
            VfsError::OutboxFull(limit) => write!(f, "VFS outbox is full ({} entries)", limit),
        }
    }
}

impl std::error::Error for VfsError {}

/// Node kind recorded in `vfs_node.kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VfsNodeKind {
    /// Regular file backed by `vfs_chunk_ref` rows.
    File,
    /// Directory (children keyed by `parent`).
    Dir,
    /// Symbolic link (phase-3 resolution inside the namespace).
    Symlink,
}

impl VfsNodeKind {
    /// Stable lowercase kind string.
    pub fn as_str(self) -> &'static str {
        match self {
            VfsNodeKind::File => "file",
            VfsNodeKind::Dir => "dir",
            VfsNodeKind::Symlink => "symlink",
        }
    }

    /// Parse a stored kind string.
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "file" => Some(VfsNodeKind::File),
            "dir" => Some(VfsNodeKind::Dir),
            "symlink" => Some(VfsNodeKind::Symlink),
            _ => None,
        }
    }
}

/// Attributes for a namespace node.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NodeAttrs {
    /// POSIX mode (executable bit carried here).
    pub mode: u32,
    /// House owner identity.
    pub owner: String,
    /// Modification time in epoch milliseconds.
    pub mtime_ms: i64,
    /// Never pooled (local outbox/cache, phase 2/3).
    pub local_only: bool,
    /// Pinned until this epoch-ms timestamp (0 = unpinned).
    pub pinned_until: i64,
}

impl NodeAttrs {
    /// Regular file attributes (0644).
    pub fn file(owner: &str, mtime_ms: i64) -> Self {
        NodeAttrs {
            mode: 0o644,
            owner: owner.to_string(),
            mtime_ms,
            local_only: false,
            pinned_until: 0,
        }
    }

    /// Directory attributes (0755).
    pub fn dir(owner: &str, mtime_ms: i64) -> Self {
        NodeAttrs {
            mode: 0o755,
            owner: owner.to_string(),
            mtime_ms,
            local_only: false,
            pinned_until: 0,
        }
    }

    /// Override the mode bits.
    pub fn with_mode(mut self, mode: u32) -> Self {
        self.mode = mode;
        self
    }

    /// Mark the node local-only (never pooled).
    pub fn local_only(mut self) -> Self {
        self.local_only = true;
        self
    }

    /// Pin the node for leaf eviction until `until_ms`.
    pub fn pinned_until(mut self, until_ms: i64) -> Self {
        self.pinned_until = until_ms;
        self
    }
}

/// One `vfs_node` row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VfsNode {
    /// Path key (`path_id` primary key).
    pub path_id: PathId,
    /// Parent directory's `path_id` (`None` for the root).
    pub parent: Option<PathId>,
    /// Entry name within the parent.
    pub name: String,
    /// File/dir/symlink kind.
    pub kind: VfsNodeKind,
    /// POSIX mode bits.
    pub mode: u32,
    /// House owner identity.
    pub owner: String,
    /// Modification time in epoch milliseconds.
    pub mtime_ms: i64,
    /// Plaintext size in bytes (files; 0 for dirs).
    pub size: u64,
    /// Plaintext SHA-256 of a file (migration/dedupe identity).
    pub content_hash: Option<ContentHash>,
    /// Monotonic HLC-style revision counter.
    pub revision: u64,
    /// Tombstone marker (deleted path kept for replay).
    pub tombstone: bool,
    /// Never pooled (local outbox/cache).
    pub local_only: bool,
    /// Pinned until this epoch-ms timestamp (0 = unpinned).
    pub pinned_until: i64,
}

/// One `vfs_chunk_ref` row: an ordered manifest entry for a node.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VfsChunkRef {
    /// Owning `vfs_node.path_id`.
    pub node: PathId,
    /// Manifest order (`ORDER BY seq`).
    pub seq: u32,
    /// Byte offset in the file's plaintext.
    pub offset: u64,
    /// Plaintext byte length of this chunk.
    pub length: u64,
    /// Slice-8 chunk id (`chunk_id`/`keyed_chunk_id`).
    pub chunk_id: ChunkId,
}

/// Result of ingesting a file into the pooled store.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PutOutcome {
    /// The committed node row.
    pub node: VfsNode,
    /// The ordered manifest rows written for the node.
    pub chunk_refs: Vec<VfsChunkRef>,
    /// New unique chunks physically stored.
    pub chunks_added: usize,
    /// Chunk references that converged on already-stored chunks.
    pub chunks_deduped: usize,
}

/// Outcome of a compare-and-swap commit (`parent_revision` + content hash)
/// under the phase-2 conflict policy (docs/jawnql.md decision 25).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommitOutcome {
    /// The parent revision matched (or a new path with `parent_revision == 0`):
    /// the file was written in place.
    Written(PutOutcome),
    /// The parent revision was stale but the content already matches: no write.
    NoOp {
        /// The live node that already holds the same content.
        node: VfsNode,
    },
    /// The parent revision was stale with different content: the new content
    /// was written as an explicit conflict copy beside the original, and the
    /// original is left untouched.
    Conflict {
        /// Path of the explicit conflict copy (`<name> (conflict <machine> <mtime>)`).
        conflict_path: String,
        /// The written conflict-copy outcome.
        written: PutOutcome,
    },
}

fn manifest_from_node(node: &VfsNode, refs: &[VfsChunkRef]) -> Manifest {
    Manifest {
        chunks: refs
            .iter()
            .map(|r| ChunkRef {
                id: r.chunk_id,
                stored_len: r.length as usize,
                plain_len: r.length as usize,
                incompressible: false,
            })
            .collect(),
        total_len: node.size as usize,
    }
}

/// Storage-saved measurement for a [`PooledVfs`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VfsStats {
    /// Live nodes (files + dirs).
    pub nodes: usize,
    /// Live file nodes.
    pub files: usize,
    /// Live directory nodes.
    pub dirs: usize,
    /// Manifest chunk references across live files.
    pub chunk_refs: usize,
    /// Distinct chunks physically held by the store.
    pub unique_chunks: usize,
    /// Sum of live file sizes (logical bytes).
    pub logical_bytes: u64,
    /// Distinct chunk plaintext bytes after dedupe.
    pub unique_plain_bytes: u64,
    /// Bytes physically stored after compression.
    pub stored_bytes: u64,
    /// Logical bytes saved by content dedupe.
    pub dedupe_saved_bytes: u64,
    /// Distinct plaintext bytes saved by compression.
    pub compression_saved_bytes: u64,
    /// Total logical bytes avoided (dedupe + compression).
    pub saved_bytes: u64,
}

impl VfsStats {
    /// Fraction of logical bytes saved.
    pub fn saved_ratio(&self) -> f64 {
        if self.logical_bytes == 0 {
            0.0
        } else {
            self.saved_bytes as f64 / self.logical_bytes as f64
        }
    }

    /// Physical bytes kept per logical byte.
    pub fn stored_ratio(&self) -> f64 {
        if self.logical_bytes == 0 {
            0.0
        } else {
            self.stored_bytes as f64 / self.logical_bytes as f64
        }
    }
}

/// The pooled namespace over a chunk store: phase-1 prototype.
#[derive(Debug)]
pub struct PooledVfs {
    store: ChunkStore,
    chunker: Chunker,
    compression: Compression,
    nodes: BTreeMap<PathId, VfsNode>,
    paths: BTreeMap<String, PathId>,
    chunk_refs: BTreeMap<PathId, Vec<VfsChunkRef>>,
    xattrs: BTreeMap<PathId, BTreeMap<String, Vec<u8>>>,
    revision_clock: u64,
}

impl Default for PooledVfs {
    fn default() -> Self {
        PooledVfs::new()
    }
}

impl PooledVfs {
    /// An empty pooled namespace over an unencrypted chunk store with
    /// the default chunker and `Compression::Auto`.
    pub fn new() -> Self {
        PooledVfs::with_parts(
            ChunkStore::new(),
            Chunker::default_profile(),
            Compression::Auto,
        )
    }

    /// A namespace over the given store, chunker and compression stance.
    pub fn with_parts(store: ChunkStore, chunker: Chunker, compression: Compression) -> Self {
        let mut vfs = PooledVfs {
            store,
            chunker,
            compression,
            nodes: BTreeMap::new(),
            paths: BTreeMap::new(),
            chunk_refs: BTreeMap::new(),
            xattrs: BTreeMap::new(),
            revision_clock: 0,
        };
        let root_id = path_id("/");
        let root = VfsNode {
            path_id: root_id,
            parent: None,
            name: "/".to_string(),
            kind: VfsNodeKind::Dir,
            mode: 0o755,
            owner: "house".to_string(),
            mtime_ms: 0,
            size: 0,
            content_hash: None,
            revision: 0,
            tombstone: false,
            local_only: false,
            pinned_until: 0,
        };
        vfs.nodes.insert(root_id, root);
        vfs.paths.insert("/".to_string(), root_id);
        vfs
    }

    fn next_revision(&mut self) -> u64 {
        self.revision_clock += 1;
        self.revision_clock
    }

    /// All live and tombstoned path -> id mappings (namespace replay).
    pub fn paths(&self) -> &BTreeMap<String, PathId> {
        &self.paths
    }

    /// The underlying dedupe chunk store.
    pub fn store(&self) -> &ChunkStore {
        &self.store
    }

    /// All node rows (including tombstones, for namespace replay).
    pub fn nodes(&self) -> &BTreeMap<PathId, VfsNode> {
        &self.nodes
    }

    /// Get one synced xattr value on a live node (phase 3: `user.jawnos.<key>`).
    pub fn get_xattr(&self, path: &str, name: &str) -> Result<Option<Vec<u8>>, VfsError> {
        let node = self.node(path)?;
        Ok(self
            .xattrs
            .get(&node.path_id)
            .and_then(|map| map.get(name))
            .cloned())
    }

    /// Set one synced xattr value on a live node.
    pub fn set_xattr(&mut self, path: &str, name: &str, value: &[u8]) -> Result<(), VfsError> {
        let id = self.node(path)?.path_id;
        self.xattrs
            .entry(id)
            .or_default()
            .insert(name.to_string(), value.to_vec());
        Ok(())
    }

    /// Remove one synced xattr value from a live node.
    pub fn remove_xattr(&mut self, path: &str, name: &str) -> Result<(), VfsError> {
        let id = self.node(path)?.path_id;
        if let Some(map) = self.xattrs.get_mut(&id) {
            map.remove(name);
        }
        Ok(())
    }

    /// List synced xattr names on a live node.
    pub fn list_xattr(&self, path: &str) -> Result<Vec<String>, VfsError> {
        let node = self.node(path)?;
        Ok(self
            .xattrs
            .get(&node.path_id)
            .map(|map| map.keys().cloned().collect())
            .unwrap_or_default())
    }

    /// Manifest rows for one node id.
    pub fn chunk_refs_for_id(&self, id: &PathId) -> Option<&[VfsChunkRef]> {
        self.chunk_refs.get(id).map(|refs| refs.as_slice())
    }

    /// Resolve a path to its live node.
    pub fn resolve(&self, path: &str) -> Option<&VfsNode> {
        let canonical = canonical_path(path).ok()?;
        let id = self.paths.get(&canonical)?;
        self.nodes.get(id).filter(|node| !node.tombstone)
    }

    /// Resolve a path or return [`VfsError::NotFound`].
    pub fn node(&self, path: &str) -> Result<&VfsNode, VfsError> {
        let canonical = canonical_path(path)?;
        self.resolve(&canonical)
            .ok_or(VfsError::NotFound(canonical))
    }

    /// Manifest rows (`vfs_chunk_ref`, `ORDER BY seq`) for a path.
    pub fn manifest_refs(&self, path: &str) -> Result<&[VfsChunkRef], VfsError> {
        let node = self.node(path)?;
        if node.kind != VfsNodeKind::File {
            return Err(VfsError::NotAFile(path.to_string()));
        }
        self.chunk_refs_for_id(&node.path_id)
            .ok_or_else(|| VfsError::NotFound(path.to_string()))
    }

    /// Children of a directory sorted by name (the path-parent index).
    pub fn children(&self, dir_path: &str) -> Result<Vec<&VfsNode>, VfsError> {
        let dir = self.node(dir_path)?;
        if dir.kind != VfsNodeKind::Dir {
            return Err(VfsError::NotADirectory(dir_path.to_string()));
        }
        let mut children: Vec<&VfsNode> = self
            .nodes
            .values()
            .filter(|node| !node.tombstone && node.parent == Some(dir.path_id))
            .collect();
        children.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(children)
    }

    fn mkdir_internal(
        &mut self,
        canonical: &str,
        attrs: &NodeAttrs,
    ) -> Result<PathId, VfsError> {
        let id = path_id(canonical);
        if let Some(existing_id) = self.paths.get(canonical).copied() {
            if let Some(node) = self.nodes.get(&existing_id) {
                if !node.tombstone {
                    if node.kind == VfsNodeKind::Dir {
                        return Ok(existing_id);
                    }
                    return Err(VfsError::NotADirectory(canonical.to_string()));
                }
            }
        }
        let (parent_id, name) = if canonical == "/" {
            (None, "/".to_string())
        } else {
            let parent_path = parent_of(canonical);
            let parent_id = *self
                .paths
                .get(&parent_path)
                .ok_or_else(|| VfsError::NotFound(parent_path.clone()))?;
            (Some(parent_id), name_of(canonical))
        };
        let revision = self.next_revision();
        let node = VfsNode {
            path_id: id,
            parent: parent_id,
            name,
            kind: VfsNodeKind::Dir,
            mode: attrs.mode,
            owner: attrs.owner.clone(),
            mtime_ms: attrs.mtime_ms,
            size: 0,
            content_hash: None,
            revision,
            tombstone: false,
            local_only: attrs.local_only,
            pinned_until: attrs.pinned_until,
        };
        self.nodes.insert(id, node);
        self.paths.insert(canonical.to_string(), id);
        self.chunk_refs.remove(&id);
        Ok(id)
    }

    fn ensure_parent_dirs(&mut self, canonical: &str, attrs: &NodeAttrs) -> Result<(), VfsError> {
        let parent = parent_of(canonical);
        if parent == "/" {
            return Ok(());
        }
        let mut prefix = String::new();
        for segment in parent.trim_start_matches('/').split('/') {
            if segment.is_empty() {
                continue;
            }
            prefix.push('/');
            prefix.push_str(segment);
            let dir_attrs = NodeAttrs {
                mode: 0o755,
                owner: attrs.owner.clone(),
                mtime_ms: attrs.mtime_ms,
                local_only: attrs.local_only,
                pinned_until: 0,
            };
            self.mkdir_internal(&prefix, &dir_attrs)?;
        }
        Ok(())
    }

    /// Create (or resolve) a directory, creating missing parents.
    pub fn mkdir(&mut self, path: &str, attrs: &NodeAttrs) -> Result<VfsNode, VfsError> {
        let canonical = canonical_path(path)?;
        if canonical != "/" {
            self.ensure_parent_dirs(&canonical, attrs)?;
        }
        let id = self.mkdir_internal(&canonical, attrs)?;
        self.nodes
            .get(&id)
            .cloned()
            .ok_or_else(|| VfsError::NotFound(canonical))
    }

    /// Ingest a file: chunk, dedupe, compress, write `vfs_node` and
    /// `vfs_chunk_ref` rows, and return the committed outcome.
    pub fn put_file(
        &mut self,
        path: &str,
        data: &[u8],
        attrs: &NodeAttrs,
    ) -> Result<PutOutcome, VfsError> {
        let canonical = canonical_path(path)?;
        if canonical == "/" {
            return Err(VfsError::IsDirectory(canonical));
        }
        self.ensure_parent_dirs(&canonical, attrs)?;
        let parent_path = parent_of(&canonical);
        let parent_id = *self
            .paths
            .get(&parent_path)
            .ok_or_else(|| VfsError::NotFound(parent_path.clone()))?;
        let name = name_of(&canonical);
        let id = path_id(&canonical);

        let old = match self.nodes.get(&id) {
            Some(node) if !node.tombstone => {
                if node.kind == VfsNodeKind::Dir {
                    return Err(VfsError::IsDirectory(canonical));
                }
                Some((
                    node.clone(),
                    self.chunk_refs.get(&id).cloned().unwrap_or_default(),
                ))
            }
            _ => None,
        };

        let before_chunks = self.store.stored_chunks();
        let manifest = self
            .store
            .store_blob_with(&self.chunker, data, self.compression)
            .map_err(VfsError::Chunk)?;
        let after_chunks = self.store.stored_chunks();
        let chunks_added = after_chunks.saturating_sub(before_chunks);
        let chunks_deduped = manifest.chunks.len().saturating_sub(chunks_added);
        let bounds = self.chunker.bounds(data);
        if bounds.len() != manifest.chunks.len() {
            return Err(VfsError::Chunk(ChunkError::CorruptChunk(
                "chunker bounds/manifest length mismatch".to_string(),
            )));
        }
        let mut refs = Vec::with_capacity(manifest.chunks.len());
        for (seq, (chunk_ref, (start, end))) in
            manifest.chunks.iter().zip(bounds.iter()).enumerate()
        {
            refs.push(VfsChunkRef {
                node: id,
                seq: seq as u32,
                offset: *start as u64,
                length: (end - start) as u64,
                chunk_id: chunk_ref.id,
            });
        }
        if let Some((old_node, old_refs)) = old {
            let old_manifest = manifest_from_node(&old_node, &old_refs);
            self.store.release(&old_manifest);
        }
        let revision = self.next_revision();
        let node = VfsNode {
            path_id: id,
            parent: Some(parent_id),
            name,
            kind: VfsNodeKind::File,
            mode: attrs.mode,
            owner: attrs.owner.clone(),
            mtime_ms: attrs.mtime_ms,
            size: data.len() as u64,
            content_hash: Some(content_hash(data)),
            revision,
            tombstone: false,
            local_only: attrs.local_only,
            pinned_until: attrs.pinned_until,
        };
        self.nodes.insert(id, node.clone());
        self.paths.insert(canonical, id);
        self.chunk_refs.insert(id, refs.clone());
        Ok(PutOutcome {
            node,
            chunk_refs: refs,
            chunks_added,
            chunks_deduped,
        })
    }

    /// Ingest a file whose logical bytes repeat one stored pattern `reps`
    /// times (synthetic large-file helper for the phase-3 FUSE measurement):
    /// the pattern is chunked and stored once, then its manifest chunk rows
    /// are repeated `reps` times with advancing offsets, so a 4 GiB logical
    /// file costs one pattern's bytes and manifest memory. Callers that
    /// release the node should not rely on the chunk refcount (one store
    /// reference backs every repetition).
    pub fn put_repeated_file(
        &mut self,
        path: &str,
        pattern: &[u8],
        reps: u32,
        attrs: &NodeAttrs,
    ) -> Result<PutOutcome, VfsError> {
        let canonical = canonical_path(path)?;
        if canonical == "/" {
            return Err(VfsError::IsDirectory(canonical));
        }
        if pattern.is_empty() || reps == 0 {
            return Err(VfsError::InvalidPath(
                "repeated-file pattern is empty or reps is zero".to_string(),
            ));
        }
        self.ensure_parent_dirs(&canonical, attrs)?;
        let parent_path = parent_of(&canonical);
        let parent_id = *self
            .paths
            .get(&parent_path)
            .ok_or_else(|| VfsError::NotFound(parent_path.clone()))?;
        let name = name_of(&canonical);
        let id = path_id(&canonical);
        let before_chunks = self.store.stored_chunks();
        let manifest = self
            .store
            .store_blob_with(&self.chunker, pattern, self.compression)
            .map_err(VfsError::Chunk)?;
        let after_chunks = self.store.stored_chunks();
        let chunks_added = after_chunks.saturating_sub(before_chunks);
        let bounds = self.chunker.bounds(pattern);
        if bounds.len() != manifest.chunks.len() {
            return Err(VfsError::Chunk(ChunkError::CorruptChunk(
                "chunker bounds/manifest length mismatch".to_string(),
            )));
        }
        let pattern_len = pattern.len() as u64;
        let total_len = pattern_len * reps as u64;
        let mut refs = Vec::with_capacity(bounds.len() * reps as usize);
        let mut seq = 0u32;
        for rep in 0..reps {
            let base = rep as u64 * pattern_len;
            for (chunk_ref, (start, end)) in manifest.chunks.iter().zip(bounds.iter()) {
                refs.push(VfsChunkRef {
                    node: id,
                    seq,
                    offset: base + *start as u64,
                    length: (end - start) as u64,
                    chunk_id: chunk_ref.id,
                });
                seq += 1;
            }
        }
        let revision = self.next_revision();
        let node = VfsNode {
            path_id: id,
            parent: Some(parent_id),
            name,
            kind: VfsNodeKind::File,
            mode: attrs.mode,
            owner: attrs.owner.clone(),
            mtime_ms: attrs.mtime_ms,
            size: total_len,
            content_hash: Some(content_hash(pattern)),
            revision,
            tombstone: false,
            local_only: attrs.local_only,
            pinned_until: attrs.pinned_until,
        };
        self.nodes.insert(id, node.clone());
        self.paths.insert(canonical, id);
        self.chunk_refs.insert(id, refs.clone());
        Ok(PutOutcome {
            node,
            chunk_refs: refs,
            chunks_added,
            chunks_deduped: 0,
        })
    }

    /// Reassemble a file from its manifest over the chunk store.
    pub fn read_file(&self, path: &str) -> Result<Vec<u8>, VfsError> {
        let node = self.node(path)?;
        if node.kind != VfsNodeKind::File {
            return Err(VfsError::NotAFile(path.to_string()));
        }
        let refs = self
            .chunk_refs_for_id(&node.path_id)
            .ok_or_else(|| VfsError::NotFound(path.to_string()))?;
        let manifest = manifest_from_node(node, refs);
        self.store.read_blob(&manifest).map_err(VfsError::Chunk)
    }

    /// Create a symlink node (`kind=symlink`) whose target string is stored
    /// in the namespace's chunk manifest (phase 3, decision 25 POSIX fidelity).
    pub fn put_symlink(
        &mut self,
        path: &str,
        target: &str,
        attrs: &NodeAttrs,
    ) -> Result<VfsNode, VfsError> {
        let outcome = self.put_file(path, target.as_bytes(), attrs)?;
        let id = outcome.node.path_id;
        let mut node = self
            .nodes
            .get(&id)
            .cloned()
            .ok_or_else(|| VfsError::NotFound(path.to_string()))?;
        node.kind = VfsNodeKind::Symlink;
        node.revision = self.next_revision();
        self.nodes.insert(id, node.clone());
        Ok(node)
    }

    /// Read a symlink node's in-namespace target string.
    pub fn read_link(&self, path: &str) -> Result<String, VfsError> {
        let node = self.node(path)?;
        if node.kind != VfsNodeKind::Symlink {
            return Err(VfsError::NotAFile(path.to_string()));
        }
        let refs = self
            .chunk_refs_for_id(&node.path_id)
            .ok_or_else(|| VfsError::NotFound(path.to_string()))?;
        let manifest = manifest_from_node(node, refs);
        let bytes = self.store.read_blob(&manifest).map_err(VfsError::Chunk)?;
        String::from_utf8(bytes).map_err(|_| VfsError::Chunk(ChunkError::CorruptChunk(
            "symlink target is not UTF-8".to_string(),
        )))
    }

    /// The canonical path of a node id (`vfs_node.path_id`), if known.
    pub fn node_path(&self, id: &PathId) -> Option<&str> {
        self.paths
            .iter()
            .find(|(_, mapped)| **mapped == *id)
            .map(|(path, _)| path.as_str())
    }

    /// Update a live node's `local_only` and `pinned_until` flags (phase-2
    /// leaf outbox/pinning); bumps the node revision.
    pub fn set_node_flags(
        &mut self,
        path: &str,
        local_only: bool,
        pinned_until: i64,
    ) -> Result<VfsNode, VfsError> {
        let canonical = canonical_path(path)?;
        let id = *self
            .paths
            .get(&canonical)
            .ok_or_else(|| VfsError::NotFound(canonical.clone()))?;
        let mut node = self
            .nodes
            .get(&id)
            .cloned()
            .ok_or_else(|| VfsError::NotFound(canonical.clone()))?;
        if node.tombstone {
            return Err(VfsError::NotFound(canonical));
        }
        node.local_only = local_only;
        node.pinned_until = pinned_until;
        node.revision = self.next_revision();
        self.nodes.insert(id, node.clone());
        Ok(node)
    }

    /// Compare-and-swap commit: a write carries the `parent_revision` it was
    /// based on and its content hash. Same revision writes in place; a stale
    /// revision with equal content is a no-op; a stale revision with different
    /// content writes an explicit conflict copy named
    /// `<name> (conflict <machine> <mtime>)` beside the original and leaves the
    /// original node untouched (never a silent last-write-wins on content).
    pub fn put_file_cas(
        &mut self,
        path: &str,
        data: &[u8],
        attrs: &NodeAttrs,
        parent_revision: u64,
        conflict_machine: &str,
        conflict_mtime_ms: i64,
    ) -> Result<CommitOutcome, VfsError> {
        let canonical = canonical_path(path)?;
        if canonical == "/" {
            return Err(VfsError::IsDirectory(canonical));
        }
        let current = self.resolve(&canonical).cloned();
        let new_hash = content_hash(data);
        match current {
            Some(node) => {
                if node.kind == VfsNodeKind::Dir {
                    return Err(VfsError::IsDirectory(canonical));
                }
                if node.revision == parent_revision {
                    let written = self.put_file(&canonical, data, attrs)?;
                    return Ok(CommitOutcome::Written(written));
                }
                if node.content_hash == Some(new_hash) {
                    return Ok(CommitOutcome::NoOp { node });
                }
                let machine = conflict_machine.trim();
                let machine = if machine.is_empty() { "machine" } else { machine };
                let dir = parent_of(&canonical);
                let name = name_of(&canonical);
                let mut suffix: Option<u32> = None;
                let (conflict_path, conflict_name) = loop {
                    let conflict_name = match suffix {
                        None => format!("{} (conflict {} {})", name, machine, conflict_mtime_ms),
                        Some(n) => format!(
                            "{} (conflict {} {} {})",
                            name, machine, conflict_mtime_ms, n
                        ),
                    };
                    let conflict_path = if dir == "/" {
                        format!("/{}", conflict_name)
                    } else {
                        format!("{}/{}", dir, conflict_name)
                    };
                    if self.resolve(&conflict_path).is_none() {
                        break (conflict_path, conflict_name);
                    }
                    suffix = Some(suffix.unwrap_or(1) + 1);
                };
                let _ = conflict_name;
                let written = self.put_file(&conflict_path, data, attrs)?;
                Ok(CommitOutcome::Conflict {
                    conflict_path,
                    written,
                })
            }
            None => {
                if parent_revision == 0 {
                    let written = self.put_file(&canonical, data, attrs)?;
                    Ok(CommitOutcome::Written(written))
                } else {
                    Err(VfsError::NotFound(canonical))
                }
            }
        }
    }

    /// Tombstone a node and release its chunk references.
    pub fn tombstone(&mut self, path: &str) -> Result<VfsNode, VfsError> {
        let canonical = canonical_path(path)?;
        let id = *self
            .paths
            .get(&canonical)
            .ok_or_else(|| VfsError::NotFound(canonical.clone()))?;
        let mut node = self
            .nodes
            .get(&id)
            .cloned()
            .ok_or_else(|| VfsError::NotFound(canonical.clone()))?;
        let refs = self.chunk_refs.remove(&id).unwrap_or_default();
        if node.kind == VfsNodeKind::File && !refs.is_empty() {
            let manifest = manifest_from_node(&node, &refs);
            self.store.release(&manifest);
        }
        node.tombstone = true;
        node.size = 0;
        node.revision = self.next_revision();
        self.nodes.insert(id, node.clone());
        self.paths.remove(&canonical);
        self.xattrs.remove(&id);
        Ok(node)
    }

    /// Storage-saved measurement over the live namespace.
    pub fn stats(&self) -> VfsStats {
        let mut nodes = 0usize;
        let mut files = 0usize;
        let mut dirs = 0usize;
        let mut logical_bytes = 0u64;
        for node in self.nodes.values().filter(|node| !node.tombstone) {
            nodes += 1;
            match node.kind {
                VfsNodeKind::File => {
                    files += 1;
                    logical_bytes = logical_bytes.saturating_add(node.size);
                }
                VfsNodeKind::Dir => dirs += 1,
                VfsNodeKind::Symlink => {}
            }
        }
        let mut chunk_refs = 0usize;
        for (id, refs) in &self.chunk_refs {
            if self.nodes.get(id).map(|node| !node.tombstone).unwrap_or(false) {
                chunk_refs += refs.len();
            }
        }
        let unique_plain_bytes = self.store.plain_bytes() as u64;
        let stored_bytes = self.store.stored_bytes() as u64;
        VfsStats {
            nodes,
            files,
            dirs,
            chunk_refs,
            unique_chunks: self.store.stored_chunks(),
            logical_bytes,
            unique_plain_bytes,
            stored_bytes,
            dedupe_saved_bytes: logical_bytes.saturating_sub(unique_plain_bytes),
            compression_saved_bytes: unique_plain_bytes.saturating_sub(stored_bytes),
            saved_bytes: logical_bytes.saturating_sub(stored_bytes),
        }
    }
}

/// Leaf cache counters.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct LeafStats {
    /// Chunk reads served from the leaf cache.
    pub hits: u64,
    /// Chunk reads fetched from the hub.
    pub misses: u64,
    /// Chunks fetched from the hub.
    pub fetched_chunks: u64,
    /// Payload bytes fetched from the hub.
    pub fetched_bytes: u64,
    /// Chunks dropped by cache eviction or eviction policy.
    pub evicted_chunks: u64,
    /// Payload bytes dropped by eviction.
    pub evicted_bytes: u64,
    /// Chunks currently cached.
    pub cached_chunks: usize,
    /// Payload bytes currently cached.
    pub cached_bytes: usize,
}

/// Outcome of a recording-floor reservation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReservationOutcome {
    /// Required free-space floor (`min(10% storage, 20 GiB)`).
    pub floor_bytes: u64,
    /// Device free bytes before eviction.
    pub free_before_bytes: u64,
    /// Device free bytes after eviction.
    pub free_after_bytes: u64,
    /// Bytes freed by evicting cold chunks.
    pub freed_bytes: u64,
    /// Chunks evicted.
    pub evicted_chunks: u64,
    /// Ids of evicted chunks.
    pub evicted: Vec<ChunkId>,
    /// Chunks protected (recent, pinned or local-only).
    pub protected_chunks: usize,
    /// Chunks still cached afterwards.
    pub cached_chunks: usize,
    /// Bytes still cached afterwards.
    pub cached_bytes: u64,
    /// Whether the free-space floor is now met.
    pub met: bool,
}

/// The phone/member leaf read-through cache: a bounded LRU of chunk
/// payloads with materialize-on-read and cold eviction.
#[derive(Debug)]
pub struct LeafCache {
    cache: BoundedCache,
    capacity_bytes: usize,
    recent_window_ms: i64,
    payloads: BTreeMap<ChunkId, Vec<u8>>,
    sizes: BTreeMap<ChunkId, usize>,
    hits: u64,
    misses: u64,
    fetched_chunks: u64,
    fetched_bytes: u64,
    evicted_chunks: u64,
    evicted_bytes: u64,
}

impl LeafCache {
    /// A leaf cache holding at most `capacity_bytes` of chunk payload,
    /// keeping nodes newer than `recent_window_ms`.
    pub fn new(capacity_bytes: usize, recent_window_ms: i64) -> Self {
        LeafCache {
            cache: BoundedCache::new(capacity_bytes),
            capacity_bytes,
            recent_window_ms,
            payloads: BTreeMap::new(),
            sizes: BTreeMap::new(),
            hits: 0,
            misses: 0,
            fetched_chunks: 0,
            fetched_bytes: 0,
            evicted_chunks: 0,
            evicted_bytes: 0,
        }
    }

    /// Configured cache capacity in bytes.
    pub fn capacity_bytes(&self) -> usize {
        self.capacity_bytes
    }

    /// Recent window in milliseconds.
    pub fn recent_window_ms(&self) -> i64 {
        self.recent_window_ms
    }

    /// Cached chunk count.
    pub fn cached_chunks(&self) -> usize {
        self.cache.len()
    }

    /// Cached payload bytes.
    pub fn cached_bytes(&self) -> usize {
        self.cache.total_bytes()
    }

    /// Whether a chunk payload is cached.
    pub fn contains(&self, id: &ChunkId) -> bool {
        self.cache.contains(id)
    }

    /// Current leaf counters.
    pub fn stats(&self) -> LeafStats {
        LeafStats {
            hits: self.hits,
            misses: self.misses,
            fetched_chunks: self.fetched_chunks,
            fetched_bytes: self.fetched_bytes,
            evicted_chunks: self.evicted_chunks,
            evicted_bytes: self.evicted_bytes,
            cached_chunks: self.cache.len(),
            cached_bytes: self.cache.total_bytes(),
        }
    }

    fn cache_insert(&mut self, id: ChunkId, payload: &[u8]) {
        let len = payload.len();
        if len > self.capacity_bytes {
            return;
        }
        let evicted = self.cache.put(id, len);
        for evicted_id in evicted {
            self.payloads.remove(&evicted_id);
            let size = self.sizes.remove(&evicted_id).unwrap_or(0);
            self.evicted_chunks += 1;
            self.evicted_bytes += size as u64;
        }
        self.sizes.insert(id, len);
        self.payloads.insert(id, payload.to_vec());
    }

    fn evict_one(&mut self, id: &ChunkId) -> Option<usize> {
        let size = self.cache.remove(id)?;
        self.payloads.remove(id);
        self.sizes.remove(id);
        self.evicted_chunks += 1;
        self.evicted_bytes += size as u64;
        Some(size)
    }

    /// Materialize-on-read: serve a file from cached chunks, fetching any
    /// missing chunks from the pooled store and caching them. When
    /// `online` is false a missing chunk returns [`VfsError::Offline`].
    pub fn read_through(
        &mut self,
        vfs: &PooledVfs,
        path: &str,
        online: bool,
    ) -> Result<Vec<u8>, VfsError> {
        let node = vfs.node(path)?;
        if node.kind != VfsNodeKind::File {
            return Err(VfsError::NotAFile(path.to_string()));
        }
        let refs: Vec<VfsChunkRef> = vfs.manifest_refs(path)?.to_vec();
        let total = node.size as usize;
        let mut out = Vec::with_capacity(total);
        for chunk_ref in refs {
            if let Some(payload) = self.payloads.get(&chunk_ref.chunk_id) {
                self.cache.touch(&chunk_ref.chunk_id);
                self.hits += 1;
                out.extend_from_slice(payload);
            } else {
                if !online {
                    return Err(VfsError::Offline(format!(
                        "chunk {} for {} is not cached",
                        hex(&chunk_ref.chunk_id),
                        path
                    )));
                }
                self.misses += 1;
                let payload = vfs
                    .store()
                    .read_chunk(&chunk_ref.chunk_id)
                    .map_err(VfsError::Chunk)?;
                self.fetched_chunks += 1;
                self.fetched_bytes += payload.len() as u64;
                out.extend_from_slice(&payload);
                self.cache_insert(chunk_ref.chunk_id, &payload);
            }
        }
        Ok(out)
    }

    /// Chunks protected from leaf eviction: recent, pinned or local-only
    /// nodes' chunks.
    pub fn protected_chunks(&self, vfs: &PooledVfs, now_ms: i64) -> BTreeSet<ChunkId> {
        let mut protected = BTreeSet::new();
        for node in vfs.nodes().values() {
            if node.tombstone || node.kind != VfsNodeKind::File {
                continue;
            }
            let recent = now_ms.saturating_sub(node.mtime_ms) <= self.recent_window_ms;
            let pinned = node.pinned_until > now_ms;
            if recent || pinned || node.local_only {
                if let Some(refs) = vfs.chunk_refs_for_id(&node.path_id) {
                    for chunk_ref in refs {
                        protected.insert(chunk_ref.chunk_id);
                    }
                }
            }
        }
        protected
    }

    /// Evict every cached chunk that no recent, pinned or local-only node
    /// protects.
    pub fn evict_cold(&mut self, vfs: &PooledVfs, now_ms: i64) -> Vec<ChunkId> {
        let protected = self.protected_chunks(vfs, now_ms);
        let mut evicted = Vec::new();
        for id in self.cache.ids() {
            if protected.contains(&id) {
                continue;
            }
            if self.evict_one(&id).is_some() {
                evicted.push(id);
            }
        }
        evicted
    }

    /// Enforce the phone recording floor before a camera/video start:
    /// evict cold chunks until device free space reaches
    /// `min(10% of storage, 20 GiB)`, leaving recent/pinned/local-only
    /// chunks. Reports whether the floor was met.
    pub fn reserve_recording_floor(
        &mut self,
        vfs: &PooledVfs,
        device_free_bytes: u64,
        storage_bytes: u64,
        now_ms: i64,
    ) -> ReservationOutcome {
        let floor_bytes = phone_recording_floor_bytes(storage_bytes);
        let free_before_bytes = device_free_bytes;
        let mut free_after_bytes = device_free_bytes;
        let protected = self.protected_chunks(vfs, now_ms);
        let mut evicted = Vec::new();
        if free_after_bytes < floor_bytes {
            for id in self.cache.ids() {
                if free_after_bytes >= floor_bytes {
                    break;
                }
                if protected.contains(&id) {
                    continue;
                }
                if let Some(size) = self.evict_one(&id) {
                    free_after_bytes = free_after_bytes.saturating_add(size as u64);
                    evicted.push(id);
                }
            }
        }
        ReservationOutcome {
            floor_bytes,
            free_before_bytes,
            free_after_bytes,
            freed_bytes: free_after_bytes.saturating_sub(free_before_bytes),
            evicted_chunks: evicted.len() as u64,
            evicted,
            protected_chunks: protected.len(),
            cached_chunks: self.cache.len(),
            cached_bytes: self.cache.total_bytes() as u64,
            met: free_after_bytes >= floor_bytes,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::chunk_id;

    fn pseudo_random(seed: u64, len: usize) -> Vec<u8> {
        let mut state = seed ^ 0x9E37_79B9_7F4A_7C15;
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            out.push((state & 0xff) as u8);
        }
        out
    }

    fn repeats(pattern: &[u8], len: usize) -> Vec<u8> {
        pattern.iter().cycle().take(len).copied().collect()
    }

    #[test]
    fn vfs_schema_matches_decision_25_columns() {
        let node_names: Vec<&str> = VFS_NODE_COLUMNS.iter().map(|(name, _)| *name).collect();
        assert_eq!(
            node_names,
            vec![
                "path_id",
                "parent",
                "name",
                "kind",
                "mode",
                "owner",
                "mtime_ms",
                "size",
                "content_hash",
                "revision",
                "tombstone",
                "local_only",
                "pinned_until",
            ]
        );
        let ref_names: Vec<&str> = VFS_CHUNK_REF_COLUMNS
            .iter()
            .map(|(name, _)| *name)
            .collect();
        assert_eq!(
            ref_names,
            vec!["node", "seq", "offset", "length", "chunk_id"]
        );
        assert_eq!(VFS_SCHEMA_VERSION, 1);
        assert!(VFS_SCHEMA_SQL.contains("CREATE TABLE vfs_node"));
        assert!(VFS_SCHEMA_SQL.contains("CREATE TABLE vfs_chunk_ref"));
        assert!(VFS_SCHEMA_SQL.contains("CREATE INDEX vfs_node_parent_name ON vfs_node(parent, name)"));
        assert!(VFS_SCHEMA_SQL.contains("PRIMARY KEY (node, seq)"));
        assert!(VFS_SCHEMA_SQL.contains("CREATE INDEX vfs_chunk_ref_chunk ON vfs_chunk_ref(chunk_id)"));
        for (name, _) in VFS_NODE_COLUMNS.iter().chain(VFS_CHUNK_REF_COLUMNS.iter()) {
            assert!(
                VFS_SCHEMA_SQL.contains(name),
                "schema SQL is missing column {}",
                name
            );
        }
    }

    #[test]
    fn paths_are_canonical_and_dotdot_refused() {
        assert_eq!(canonical_path("//a//b/").unwrap(), "/a/b");
        assert_eq!(canonical_path("/").unwrap(), "/");
        assert_eq!(canonical_path("media/x.jpg").unwrap(), "/media/x.jpg");
        assert!(matches!(
            canonical_path("/a/../b"),
            Err(VfsError::InvalidPath(_))
        ));
        assert!(matches!(canonical_path(""), Err(VfsError::InvalidPath(_))));
    }

    #[test]
    fn phase1_tree_dedupes_and_compresses() {
        let mut vfs = PooledVfs::new();
        let random = pseudo_random(42, 96 * 1024);
        let text = repeats(b"{\"archive\":\"photos\",\"year\":2026}\n", 48 * 1024);
        let attrs = NodeAttrs::file("house", 1_700_000_000_000);

        let first = vfs
            .put_file("/media/a/IMG_0001.jpg", &random, &attrs)
            .unwrap();
        assert_eq!(first.chunks_added, first.chunk_refs.len());
        assert_eq!(first.chunks_deduped, 0);
        assert_eq!(first.node.kind, VfsNodeKind::File);
        assert_eq!(first.node.size, random.len() as u64);
        assert_eq!(first.node.content_hash, Some(content_hash(&random)));

        let copy = vfs
            .put_file("/media/a/copy/IMG_0001.copy.jpg", &random, &attrs)
            .unwrap();
        assert_eq!(copy.chunks_added, 0, "identical content dedupes to stored chunks");
        assert_eq!(copy.chunks_deduped, copy.chunk_refs.len());
        assert!(copy.chunks_deduped > 0);

        let note = vfs
            .put_file("/archive/notes.json", &text, &attrs)
            .unwrap();
        assert_eq!(note.node.kind, VfsNodeKind::File);
        assert!(note.chunks_added > 0);

        assert_eq!(vfs.read_file("/media/a/IMG_0001.jpg").unwrap(), random);
        assert_eq!(vfs.read_file("/media/a/copy/IMG_0001.copy.jpg").unwrap(), random);
        assert_eq!(vfs.read_file("/archive/notes.json").unwrap(), text);
        assert_eq!(
            vfs.manifest_refs("/media/a/IMG_0001.jpg").unwrap()[0].chunk_id,
            chunk_id(&random[..vfs.manifest_refs("/media/a/IMG_0001.jpg").unwrap()[0].length as usize])
        );

        let refs = vfs.manifest_refs("/media/a/IMG_0001.jpg").unwrap();
        let mut next_offset = 0u64;
        for (seq, chunk_ref) in refs.iter().enumerate() {
            assert_eq!(chunk_ref.seq as usize, seq);
            assert_eq!(chunk_ref.offset, next_offset);
            assert_eq!(chunk_ref.node, vfs.node("/media/a/IMG_0001.jpg").unwrap().path_id);
            next_offset += chunk_ref.length;
        }
        assert_eq!(next_offset, random.len() as u64);

        let children = vfs.children("/media/a").unwrap();
        let names: Vec<&str> = children.iter().map(|node| node.name.as_str()).collect();
        let mut sorted = names.clone();
        sorted.sort();
        assert_eq!(names, sorted);
        assert_eq!(children.len(), 2);

        let stats = vfs.stats();
        assert_eq!(stats.files, 3);
        assert_eq!(
            stats.dirs, 5,
            "root, media, media/a, media/a/copy, archive"
        );
        assert_eq!(
            stats.logical_bytes,
            (random.len() * 2 + text.len()) as u64
        );
        assert_eq!(stats.dedupe_saved_bytes, random.len() as u64);
        assert!(
            stats.compression_saved_bytes > 0,
            "repetitive metadata compresses"
        );
        assert!(stats.stored_bytes < stats.logical_bytes);
        assert_eq!(stats.saved_bytes, stats.dedupe_saved_bytes + stats.compression_saved_bytes);
        assert!(stats.saved_ratio() > 0.0);
        assert!(stats.stored_ratio() < 1.0);
    }

    #[test]
    fn tombstone_releases_chunks_and_removes_path() {
        let mut vfs = PooledVfs::new();
        let data = pseudo_random(13, 32 * 1024);
        vfs.put_file("/tmp/file.bin", &data, &NodeAttrs::file("house", 1))
            .unwrap();
        assert_eq!(vfs.stats().files, 1);
        let node = vfs.tombstone("/tmp/file.bin").unwrap();
        assert!(node.tombstone);
        assert!(vfs.resolve("/tmp/file.bin").is_none());
        assert_eq!(vfs.stats().files, 0);
        assert_eq!(vfs.store().stored_chunks(), 0);
    }

    #[test]
    fn leaf_read_through_cache_and_cold_eviction() {
        let now = 1_798_773_107_209i64;
        let day_ms = 24 * 60 * 60 * 1000;
        let mut vfs = PooledVfs::new();
        let recent_data = pseudo_random(7, 64 * 1024);
        let cold_data = pseudo_random(8, 64 * 1024);
        let pinned_data = pseudo_random(9, 32 * 1024);
        vfs.put_file(
            "/media/recent.bin",
            &recent_data,
            &NodeAttrs::file("house", now - day_ms),
        )
        .unwrap();
        vfs.put_file(
            "/archive/cold.bin",
            &cold_data,
            &NodeAttrs::file("house", now - 60 * day_ms),
        )
        .unwrap();
        vfs.put_file(
            "/archive/pinned.bin",
            &pinned_data,
            &NodeAttrs::file("house", now - 60 * day_ms).pinned_until(now + day_ms),
        )
        .unwrap();

        let cold_ids: Vec<ChunkId> = vfs
            .manifest_refs("/archive/cold.bin")
            .unwrap()
            .iter()
            .map(|chunk_ref| chunk_ref.chunk_id)
            .collect();
        let recent_ids: Vec<ChunkId> = vfs
            .manifest_refs("/media/recent.bin")
            .unwrap()
            .iter()
            .map(|chunk_ref| chunk_ref.chunk_id)
            .collect();
        let pinned_ids: Vec<ChunkId> = vfs
            .manifest_refs("/archive/pinned.bin")
            .unwrap()
            .iter()
            .map(|chunk_ref| chunk_ref.chunk_id)
            .collect();

        let mut leaf = LeafCache::new(512 * 1024, DEFAULT_RECENT_WINDOW_MS);
        assert!(matches!(
            leaf.read_through(&vfs, "/archive/cold.bin", false),
            Err(VfsError::Offline(_))
        ));
        assert_eq!(
            leaf.read_through(&vfs, "/media/recent.bin", true).unwrap(),
            recent_data
        );
        let hits_before = leaf.stats().hits;
        assert_eq!(
            leaf.read_through(&vfs, "/media/recent.bin", true).unwrap(),
            recent_data
        );
        assert!(leaf.stats().hits > hits_before);
        assert_eq!(
            leaf.read_through(&vfs, "/archive/cold.bin", true).unwrap(),
            cold_data
        );
        assert_eq!(
            leaf.read_through(&vfs, "/archive/pinned.bin", true).unwrap(),
            pinned_data
        );
        assert_eq!(leaf.stats().misses, leaf.stats().fetched_chunks);
        assert!(leaf.stats().fetched_bytes >= (cold_data.len() + recent_data.len() + pinned_data.len()) as u64);

        let protected = leaf.protected_chunks(&vfs, now);
        assert!(recent_ids.iter().all(|id| protected.contains(id)));
        assert!(pinned_ids.iter().all(|id| protected.contains(id)));
        assert!(cold_ids.iter().all(|id| !protected.contains(id)));

        let evicted = leaf.evict_cold(&vfs, now);
        assert!(!evicted.is_empty());
        assert!(cold_ids.iter().all(|id| !leaf.contains(id)));
        assert!(recent_ids.iter().all(|id| leaf.contains(id)));
        assert!(pinned_ids.iter().all(|id| leaf.contains(id)));
        assert_eq!(
            leaf.read_through(&vfs, "/media/recent.bin", false).unwrap(),
            recent_data
        );
        assert!(matches!(
            leaf.read_through(&vfs, "/archive/cold.bin", false),
            Err(VfsError::Offline(_))
        ));
        let fetched_before = leaf.stats().fetched_chunks;
        assert_eq!(
            leaf.read_through(&vfs, "/archive/cold.bin", true).unwrap(),
            cold_data
        );
        assert!(leaf.stats().fetched_chunks > fetched_before);
    }

    #[test]
    fn phone_recording_floor_reservation_evicts_cold_chunks() {
        assert_eq!(phone_recording_floor_bytes(128 * GIB), 128 * GIB / 10);
        assert_eq!(phone_recording_floor_bytes(1024 * GIB), 20 * GIB);
        assert_eq!(phone_recording_floor_bytes(32 * GIB), 32 * GIB * 10 / 100);
        assert_eq!(phone_recording_floor_bytes(0), 0);

        let now = 1_798_773_107_209i64;
        let day_ms = 24 * 60 * 60 * 1000;
        let mut vfs = PooledVfs::new();
        let cold = pseudo_random(11, 64 * 1024);
        let recent = pseudo_random(12, 32 * 1024);
        vfs.put_file(
            "/archive/cold.bin",
            &cold,
            &NodeAttrs::file("house", now - 60 * day_ms),
        )
        .unwrap();
        vfs.put_file(
            "/media/recent.bin",
            &recent,
            &NodeAttrs::file("house", now - 60 * 1000),
        )
        .unwrap();
        let mut leaf = LeafCache::new(512 * 1024, DEFAULT_RECENT_WINDOW_MS);
        leaf.read_through(&vfs, "/archive/cold.bin", true).unwrap();
        leaf.read_through(&vfs, "/media/recent.bin", true).unwrap();
        let cached = leaf.cached_bytes() as u64;
        let storage = 128 * GIB;
        let floor = phone_recording_floor_bytes(storage);
        let free_before = floor - cached / 2;
        let outcome = leaf.reserve_recording_floor(&vfs, free_before, storage, now);
        assert_eq!(outcome.floor_bytes, floor);
        assert!(outcome.met, "cold chunks freed enough to meet the floor");
        assert!(outcome.freed_bytes >= cached / 2);
        assert!(outcome.evicted_chunks > 0);
        assert_eq!(outcome.evicted.len() as u64, outcome.evicted_chunks);
        assert!(leaf.read_through(&vfs, "/media/recent.bin", false).is_ok());
        assert!(leaf.read_through(&vfs, "/archive/cold.bin", false).is_err());

        let mut protected_only = PooledVfs::new();
        protected_only
            .put_file(
                "/media/recent2.bin",
                &recent,
                &NodeAttrs::file("house", now - 1000),
            )
            .unwrap();
        let mut leaf2 = LeafCache::new(512 * 1024, DEFAULT_RECENT_WINDOW_MS);
        leaf2
            .read_through(&protected_only, "/media/recent2.bin", true)
            .unwrap();
        let cached2 = leaf2.cached_bytes() as u64;
        let outcome2 = leaf2.reserve_recording_floor(
            &protected_only,
            floor - cached2 - 1,
            storage,
            now,
        );
        assert!(!outcome2.met);
        assert_eq!(outcome2.evicted_chunks, 0);
        assert!(outcome2.cached_chunks > 0);
    }

    #[test]
    fn leaf_cache_respects_byte_budget() {
        let mut vfs = PooledVfs::new();
        let data = pseudo_random(21, 128 * 1024);
        vfs.put_file(
            "/media/big.bin",
            &data,
            &NodeAttrs::file("house", 1_798_000_000_000),
        )
        .unwrap();
        let mut leaf = LeafCache::new(32 * 1024, DEFAULT_RECENT_WINDOW_MS);
        assert_eq!(leaf.read_through(&vfs, "/media/big.bin", true).unwrap(), data);
        assert!(leaf.cached_bytes() <= 32 * 1024);
        assert!(leaf.stats().evicted_chunks > 0);
    }
}
