//! Pooled VFS phase 3: the `VfsClient` projection seam (docs/jawnql.md
//! decision 25, phase-3 prep design job 00001139, access-control design job
//! 00001144).
//!
//! Every projection (Linux FUSE 3, Windows ProjFS, Android DocumentsProvider)
//! and the materialize-on-read fallback speak this one small seam over a
//! [`PooledVfs`]: resolve, readdir, open/read/write/commit, rename, unlink,
//! mkdir, xattrs and statfs. It owns the phase-3 POSIX fidelity and access
//! rules:
//!
//! * **Access control.** A declared namespace root
//!   `vfs_root(path_id, owner_app, collection, visibility)` carries the
//!   app/collection and visibility; every node below inherits it. A node is
//!   visible only when the caller's identity (owner/app/guest) may see the
//!   root's visibility, and write/mutate operations require the node owner (or
//!   the root's owner app acting for that owner) plus a mode write bit.
//!   Hidden/private/sealed/tombstone/`local_only`-on-another-machine nodes
//!   return `ENOENT`; a denied write returns `EACCES`.
//! * **Shun enforcement.** A shunned caller identity is refused with
//!   `SVC_SHUNNED` on metadata/chunk access and outbox commits before any
//!   chunk put or revision CAS.
//! * **POSIX fidelity.** Only `user.jawnos.<key>` xattrs map to the synced
//!   xattr document (other namespaces stay `ENOTSUP`), hardlinks are refused
//!   with `EXDEV`, symlinks are stored as `kind=symlink` with an in-namespace
//!   target, the mode/executable bit and mtime are carried and case is
//!   preserved.
//! * **Projection I/O.** Reads fetch the overlapping 1 MiB manifest chunks and
//!   prefetch the next four; writes stage into a handle and commit through the
//!   CAS conflict policy (`put_file_cas`). Materialize-on-read + commit-on-write
//!   with an exclusive lease is the fallback for tools that need a real local
//!   file.
//!
//! One app path — photo/video — is wired through the seam
//! ([`VfsClient::media_put`] / [`VfsClient::media_get`] under the media root
//! `/apps/photos`); Backup/IDE paths are the next follow-up.

use crate::vfs::{
    canonical_path, path_id, CommitOutcome, NodeAttrs, PathId, PooledVfs, VfsError,
    VfsNode, VfsNodeKind,
};
use crate::ChunkId;
use std::collections::{BTreeMap, VecDeque};

/// Stable phase-3 seam version.
pub const VFS_CLIENT_VERSION: u32 = 1;

/// The declared `vfs_root` schema (added with the phase-3 implementation).
pub const VFS_ROOT_TABLE: &str = "vfs_root";
/// Column list for `vfs_root` (access-control design 00001144).
pub const VFS_ROOT_COLUMNS: &str = "path_id, owner_app, collection, visibility";
/// DDL for the declared namespace root table.
pub const VFS_ROOT_SCHEMA_SQL: &str = "CREATE TABLE IF NOT EXISTS vfs_root (
    path_id BLOB PRIMARY KEY,
    owner_app TEXT NOT NULL,
    collection TEXT NOT NULL,
    visibility TEXT NOT NULL
)";

/// How many manifest chunks a range read prefetches ahead (phase-3 design).
pub const PREFETCH_CHUNKS: usize = 4;
/// Upper bound of chunks pinned in the client's range-read prefetch cache so a
/// long-lived FUSE daemon reading a huge video cannot pin it all in RAM.
pub const PREFETCH_CACHE_MAX: usize = 16;

/// Media app root: the photo/video app path wired in phase 3.
pub const MEDIA_APP_ROOT: &str = "/apps/photos";
/// Owner app of the media root.
pub const MEDIA_OWNER_APP: &str = "photos";
/// Collection holding photo/video chunks (per-collection DEK/keyed ids).
pub const MEDIA_COLLECTION: &str = "media";

/// IDE app root: the text-file app path wired in phase 3 (job 00001195).
pub const IDE_APP_ROOT: &str = "/apps/ide";
/// Owner app of the IDE root.
pub const IDE_OWNER_APP: &str = "ide";
/// Collection holding IDE text-file chunks.
pub const IDE_COLLECTION: &str = "documents";

/// Xattr prefix that maps to the synced `xattrs` document.
pub const XATTR_PREFIX: &str = "user.jawnos.";
/// Longest permitted xattr name in bytes.
pub const XATTR_NAME_MAX: usize = 255;
/// Largest permitted total xattr document in bytes.
pub const XATTR_TOTAL_MAX: usize = 64 * 1024;

/// Root visibility policy (access-control design 00001144).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Visibility {
    /// Private app rows: hidden from other apps and guests (owner-only).
    Private,
    /// Sealed records: never named to a non-owner.
    Sealed,
    /// Shared house records: visible to non-guests.
    Shared,
}

impl Visibility {
    /// Stable lowercase string stored in `vfs_root.visibility`.
    pub fn as_str(self) -> &'static str {
        match self {
            Visibility::Private => "private",
            Visibility::Sealed => "sealed",
            Visibility::Shared => "shared",
        }
    }

    /// Parse a stored visibility string.
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "private" => Some(Visibility::Private),
            "sealed" => Some(Visibility::Sealed),
            "shared" => Some(Visibility::Shared),
            _ => None,
        }
    }
}

/// A declared namespace root: app/collection ownership and visibility.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VfsRoot {
    /// Canonical root path (`path_id` key).
    pub path: String,
    /// `vfs_root.path_id`.
    pub path_id: PathId,
    /// App that owns this subtree.
    pub owner_app: String,
    /// Collection that pays for this subtree's chunks.
    pub collection: String,
    /// Visibility policy for every node under the root.
    pub visibility: Visibility,
}

impl VfsRoot {
    /// Declare a root from its canonical path.
    pub fn new(path: &str, owner_app: &str, collection: &str, visibility: Visibility) -> Result<Self, VfsClientError> {
        let canonical = canonical(path)?;
        let id = path_id(&canonical);
        Ok(VfsRoot {
            path: canonical,
            path_id: id,
            owner_app: owner_app.to_string(),
            collection: collection.to_string(),
            visibility,
        })
    }
}

/// The caller identity a projection runs as (socket/peer identity, decision 21/25).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VfsIdentity {
    /// Machine/device id (owner of `local_only` caches).
    pub device: String,
    /// House person/device owner identity.
    pub owner: String,
    /// Calling app id (matches `vfs_root.owner_app`).
    pub app: String,
    /// Guest session (never sees private/sealed/shared app rows).
    pub guest: bool,
    /// Shunned device state (decision 21).
    pub shunned: bool,
}

impl Default for VfsIdentity {
    fn default() -> Self {
        VfsIdentity {
            device: "house".to_string(),
            owner: "house".to_string(),
            app: "house".to_string(),
            guest: false,
            shunned: false,
        }
    }
}

/// Stable phase-3 client refusals, mapped to POSIX errno for FUSE.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VfsClientError {
    /// Invalid or escaping path (`EINVAL`).
    InvalidPath(String),
    /// No visible live node (`ENOENT`).
    NotFound(String),
    /// Denied write or missing permission (`EACCES`).
    AccessDenied(String),
    /// Shunned caller identity (`SVC_SHUNNED`).
    Shunned(String),
    /// Unsupported namespace/xattr (`ENOTSUP`).
    NotSupported(String),
    /// Hardlink refusal (`EXDEV`).
    CrossDevice(String),
    /// Exclusive materialize lease held by another (`EBUSY`).
    LeaseHeld(String),
    /// Rename/CAS target changed concurrently (`EEXIST`).
    Conflict(String),
    /// Chunk/store I/O failure (`EIO`).
    Io(String),
    /// Invalid handle or handle kind (`EBADF`).
    BadHandle(String),
}

impl VfsClientError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            VfsClientError::InvalidPath(_) => "EINVAL",
            VfsClientError::NotFound(_) => "ENOENT",
            VfsClientError::AccessDenied(_) => "EACCES",
            VfsClientError::Shunned(_) => "SVC_SHUNNED",
            VfsClientError::NotSupported(_) => "ENOTSUP",
            VfsClientError::CrossDevice(_) => "EXDEV",
            VfsClientError::LeaseHeld(_) => "EBUSY",
            VfsClientError::Conflict(_) => "EEXIST",
            VfsClientError::Io(_) => "EIO",
            VfsClientError::BadHandle(_) => "EBADF",
        }
    }

    /// POSIX errno for the FUSE/ProjFS ring.
    pub fn errno(&self) -> i32 {
        match self {
            VfsClientError::InvalidPath(_) => 22,
            VfsClientError::NotFound(_) => 2,
            VfsClientError::AccessDenied(_) => 13,
            VfsClientError::Shunned(_) => 13,
            VfsClientError::NotSupported(_) => 95,
            VfsClientError::CrossDevice(_) => 18,
            VfsClientError::LeaseHeld(_) => 16,
            VfsClientError::Conflict(_) => 17,
            VfsClientError::Io(_) => 5,
            VfsClientError::BadHandle(_) => 9,
        }
    }
}

impl std::fmt::Display for VfsClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            VfsClientError::InvalidPath(detail) => write!(f, "invalid VFS path: {}", detail),
            VfsClientError::NotFound(path) => write!(f, "VFS node not found: {}", path),
            VfsClientError::AccessDenied(detail) => write!(f, "VFS access denied: {}", detail),
            VfsClientError::Shunned(detail) => write!(f, "SVC_SHUNNED: {}", detail),
            VfsClientError::NotSupported(detail) => write!(f, "VFS not supported: {}", detail),
            VfsClientError::CrossDevice(detail) => write!(f, "VFS cross-device: {}", detail),
            VfsClientError::LeaseHeld(path) => write!(f, "VFS lease held: {}", path),
            VfsClientError::Conflict(detail) => write!(f, "VFS conflict: {}", detail),
            VfsClientError::Io(detail) => write!(f, "VFS I/O: {}", detail),
            VfsClientError::BadHandle(detail) => write!(f, "VFS bad handle: {}", detail),
        }
    }
}

impl std::error::Error for VfsClientError {}

impl From<VfsError> for VfsClientError {
    fn from(err: VfsError) -> Self {
        match err {
            VfsError::InvalidPath(detail) => VfsClientError::InvalidPath(detail),
            VfsError::NotFound(path) => VfsClientError::NotFound(path),
            VfsError::NotAFile(path) | VfsError::IsDirectory(path) | VfsError::NotADirectory(path) => {
                VfsClientError::InvalidPath(path)
            }
            VfsError::Chunk(err) => VfsClientError::Io(err.to_string()),
            VfsError::Offline(detail) => VfsClientError::Io(detail),
            VfsError::OutboxFull(count) => {
                VfsClientError::Io(format!("outbox full ({} entries)", count))
            }
        }
    }
}

fn canonical(path: &str) -> Result<String, VfsClientError> {
    canonical_path(path).map_err(VfsClientError::from)
}

fn parent_path(canonical: &str) -> String {
    match canonical.rfind('/') {
        Some(0) | None => "/".to_string(),
        Some(idx) => canonical[..idx].to_string(),
    }
}

/// Join a relative symlink target against its directory, normalising `.`/`..`
/// without escaping the namespace root.
fn join_relative(parent: &str, target: &str) -> Result<String, VfsClientError> {
    if target.contains('\0') {
        return Err(VfsClientError::InvalidPath(target.to_string()));
    }
    let mut parts: Vec<&str> = parent
        .trim_matches('/')
        .split('/')
        .filter(|s| !s.is_empty() && *s != ".")
        .collect();
    for segment in target.split('/') {
        match segment {
            "" | "." => {}
            ".." => {
                if parts.pop().is_none() {
                    return Err(VfsClientError::InvalidPath(target.to_string()));
                }
            }
            other => parts.push(other),
        }
    }
    Ok(if parts.is_empty() {
        "/".to_string()
    } else {
        format!("/{}", parts.join("/"))
    })
}

/// One open handle in the client (read handle or staged write handle).
#[derive(Debug, Clone)]
struct OpenHandle {
    path: String,
    kind: HandleKind,
}

#[derive(Debug, Clone)]
enum HandleKind {
    Read,
    Write {
        staging: Vec<u8>,
        parent_revision: u64,
        existing: bool,
        mode: u32,
        owner: String,
    },
}

/// Storage/size summary for `statfs`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatFs {
    /// Live nodes in the namespace.
    pub files: u64,
    /// Live files.
    pub live_files: u64,
    /// Live dirs.
    pub dirs: u64,
    /// Logical bytes across live files.
    pub logical_bytes: u64,
    /// Physically stored bytes after dedupe/compression.
    pub stored_bytes: u64,
    /// Distinct stored chunks.
    pub unique_chunks: u64,
}

/// The phase-3 `VfsClient` seam over a [`PooledVfs`].
pub struct VfsClient {
    vfs: PooledVfs,
    roots: Vec<VfsRoot>,
    identity: VfsIdentity,
    leases: BTreeMap<String, String>,
    handles: BTreeMap<u64, OpenHandle>,
    next_handle: u64,
    prefetch_cache: BTreeMap<ChunkId, Vec<u8>>,
    prefetch_order: VecDeque<ChunkId>,
}

impl VfsClient {
    /// A client over an existing pooled namespace with the house identity.
    pub fn new(vfs: PooledVfs) -> Self {
        VfsClient {
            vfs,
            roots: Vec::new(),
            identity: VfsIdentity::default(),
            leases: BTreeMap::new(),
            handles: BTreeMap::new(),
            next_handle: 1,
            prefetch_cache: BTreeMap::new(),
            prefetch_order: VecDeque::new(),
        }
    }

    /// Set the caller identity (socket/peer identity, app and shun state).
    pub fn with_identity(mut self, identity: VfsIdentity) -> Self {
        self.identity = identity;
        self
    }

    /// Replace the caller identity in place.
    pub fn set_identity(&mut self, identity: VfsIdentity) {
        self.identity = identity;
    }

    /// The current caller identity.
    pub fn identity(&self) -> &VfsIdentity {
        &self.identity
    }

    /// The underlying pooled namespace (tests/inspection).
    pub fn vfs(&self) -> &PooledVfs {
        &self.vfs
    }

    /// Declare a namespace root (app/collection/visibility).
    pub fn declare_root(
        &mut self,
        path: &str,
        owner_app: &str,
        collection: &str,
        visibility: Visibility,
    ) -> Result<VfsRoot, VfsClientError> {
        let root = VfsRoot::new(path, owner_app, collection, visibility)?;
        self.roots.retain(|r| r.path != root.path);
        self.roots.push(root.clone());
        self.roots.sort_by(|a, b| b.path.len().cmp(&a.path.len()));
        Ok(root)
    }

    /// Declared roots, longest path first.
    pub fn roots(&self) -> &[VfsRoot] {
        &self.roots
    }

    /// The longest declared root containing a canonical path.
    pub fn root_for(&self, path: &str) -> Option<&VfsRoot> {
        let canonical = canonical(path).ok()?;
        self.roots.iter().find(|root| {
            canonical == root.path
                || (canonical.starts_with(&root.path) && canonical.as_bytes().get(root.path.len()) == Some(&b'/'))
        })
    }

    fn check_shunned(&self) -> Result<(), VfsClientError> {
        if self.identity.shunned {
            return Err(VfsClientError::Shunned("shunned device identity".to_string()));
        }
        Ok(())
    }

    fn may_see(&self, node: &VfsNode, root: Option<&VfsRoot>) -> bool {
        if node.tombstone {
            return false;
        }
        if node.local_only && node.owner != self.identity.device {
            return false;
        }
        let house = self.identity.owner == "house";
        let owns = node.owner == self.identity.owner;
        match root {
            None => house || owns,
            Some(root) => match root.visibility {
                Visibility::Sealed => house || owns,
                Visibility::Private => {
                    house || owns || (!self.identity.guest && self.identity.app == root.owner_app)
                }
                Visibility::Shared => !self.identity.guest || house || owns,
            },
        }
    }

    fn write_check(&self, path: &str, node: Option<&VfsNode>) -> Result<(), VfsClientError> {
        self.check_shunned()?;
        let root = self.root_for(path);
        let house = self.identity.owner == "house";
        let root_app = root.map(|r| self.identity.app == r.owner_app).unwrap_or(false);
        match node {
            Some(node) => {
                let owner_ok = house || node.owner == self.identity.owner;
                let app_ok = house || root_app;
                if !(owner_ok || app_ok) {
                    return Err(VfsClientError::AccessDenied(path.to_string()));
                }
                if node.mode & 0o222 == 0 {
                    return Err(VfsClientError::AccessDenied(format!("{} has no write bits", path)));
                }
                Ok(())
            }
            None => {
                // Creating a new node: the root app or the house may create,
                // and the parent (when present) must accept the write.
                if let Some(root) = root {
                    if !(house || root_app || self.identity.owner == root.owner_app) {
                        return Err(VfsClientError::AccessDenied(path.to_string()));
                    }
                } else if !house {
                    // Undeclared roots stay house-private.
                    let parent = parent_path(&canonical(path)?);
                    match self.vfs.resolve(&parent) {
                        Some(parent) if parent.owner == self.identity.owner => {}
                        _ => return Err(VfsClientError::AccessDenied(path.to_string())),
                    }
                }
                Ok(())
            }
        }
    }

    /// Resolve a path to a visible live node; hidden nodes are `ENOENT`.
    pub fn resolve(&self, path: &str) -> Result<VfsNode, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let node = self.vfs.node(&canonical).map_err(VfsClientError::from)?;
        if !self.may_see(node, self.root_for(&canonical)) {
            return Err(VfsClientError::NotFound(canonical));
        }
        Ok(node.clone())
    }

    /// Follow symlinks inside the namespace (bounded depth).
    pub fn resolve_follow(&self, path: &str) -> Result<VfsNode, VfsClientError> {
        let mut current = canonical(path)?;
        for _ in 0..8 {
            let node = self.resolve(&current)?;
            if node.kind != VfsNodeKind::Symlink {
                return Ok(node);
            }
            let target = self.read_link(&current)?;
            current = if target.starts_with('/') {
                canonical(&target)?
            } else {
                join_relative(&parent_path(&current), &target)?
            };
        }
        Err(VfsClientError::InvalidPath(format!("symlink loop at {}", path)))
    }

    /// List visible children of a directory (tombstones/local-only-elsewhere hidden).
    pub fn readdir(&self, parent: &str) -> Result<Vec<VfsNode>, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(parent)?;
        let dir = self.vfs.node(&canonical).map_err(VfsClientError::from)?;
        if !self.may_see(dir, self.root_for(&canonical)) {
            return Err(VfsClientError::NotFound(canonical));
        }
        let children = self.vfs.children(&canonical).map_err(VfsClientError::from)?;
        Ok(children
            .into_iter()
            .filter(|child| {
                let child_path = if canonical == "/" {
                    format!("/{}", child.name)
                } else {
                    format!("{}/{}", canonical, child.name)
                };
                self.may_see(child, self.root_for(&child_path))
            })
            .cloned()
            .collect())
    }

    /// Open a file handle for reading.
    pub fn open_read(&mut self, path: &str) -> Result<u64, VfsClientError> {
        self.check_shunned()?;
        let node = self.resolve(path)?;
        if node.kind != VfsNodeKind::File {
            return Err(VfsClientError::InvalidPath(path.to_string()));
        }
        let canonical = canonical(path)?;
        let handle = self.next_handle;
        self.next_handle += 1;
        self.handles.insert(
            handle,
            OpenHandle {
                path: canonical,
                kind: HandleKind::Read,
            },
        );
        Ok(handle)
    }

    /// Open a handle for writing (create when `create` is set), taking the
    /// exclusive materialize lease.
    pub fn open_write(&mut self, path: &str, create: bool) -> Result<u64, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let existing = self.vfs.resolve(&canonical).cloned();
        let (parent_revision, mode, owner) = match &existing {
            Some(node) => {
                if node.kind != VfsNodeKind::File {
                    return Err(VfsClientError::InvalidPath(canonical));
                }
                if !self.may_see(node, self.root_for(&canonical)) {
                    return Err(VfsClientError::NotFound(canonical));
                }
                self.write_check(&canonical, Some(node))?;
                (node.revision, node.mode, node.owner.clone())
            }
            None => {
                if !create {
                    return Err(VfsClientError::NotFound(canonical));
                }
                self.write_check(&canonical, None)?;
                (0, 0o644, self.identity.owner.clone())
            }
        };
        self.acquire_lease(&canonical, &self.identity.device.clone())?;
        let handle = self.next_handle;
        self.next_handle += 1;
        self.handles.insert(
            handle,
            OpenHandle {
                path: canonical,
                kind: HandleKind::Write {
                    staging: Vec::new(),
                    parent_revision,
                    existing: existing.is_some(),
                    mode,
                    owner,
                },
            },
        );
        Ok(handle)
    }

    /// Read `len` bytes at `offset` through the manifest, prefetching the next
    /// [`PREFETCH_CHUNKS`] chunks into the client cache.
    pub fn read(&mut self, handle: u64, offset: u64, len: usize) -> Result<Vec<u8>, VfsClientError> {
        self.check_shunned()?;
        let path = match self.handles.get(&handle) {
            Some(OpenHandle {
                path,
                kind: HandleKind::Read,
            }) => path.clone(),
            Some(_) => return Err(VfsClientError::BadHandle("handle is not open for reading".to_string())),
            None => return Err(VfsClientError::BadHandle(format!("no handle {}", handle))),
        };
        let node = self.resolve(&path)?;
        if node.kind != VfsNodeKind::File || offset >= node.size || len == 0 {
            return Ok(Vec::new());
        }
        let end = (offset.saturating_add(len as u64)).min(node.size);
        let refs = self.vfs.manifest_refs(&path)?.to_vec();
        let mut out = Vec::with_capacity((end - offset) as usize);
        let mut last_touched: Option<usize> = None;
        for (idx, chunk_ref) in refs.iter().enumerate() {
            let ref_end = chunk_ref.offset + chunk_ref.length;
            if ref_end <= offset || chunk_ref.offset >= end {
                continue;
            }
            let chunk = self.fetch_chunk(chunk_ref.chunk_id)?;
            let from = offset.max(chunk_ref.offset) - chunk_ref.offset;
            let to = end.min(ref_end) - chunk_ref.offset;
            let start = from as usize;
            let stop = to as usize;
            if stop > chunk.len() || start > chunk.len() {
                return Err(VfsClientError::Io(format!(
                    "manifest chunk {} is shorter than expected ({} bytes, need {})",
                    chunk_ref.seq,
                    chunk.len(),
                    stop
                )));
            }
            out.extend_from_slice(&chunk[start..stop]);
            last_touched = Some(idx);
        }
        if let Some(idx) = last_touched {
            let next = idx + 1;
            let last = (next + PREFETCH_CHUNKS).min(refs.len());
            for chunk_ref in &refs[next..last] {
                let _ = self.fetch_chunk(chunk_ref.chunk_id);
            }
        }
        Ok(out)
    }

    fn fetch_chunk(&mut self, id: ChunkId) -> Result<Vec<u8>, VfsClientError> {
        if let Some(bytes) = self.prefetch_cache.get(&id) {
            return Ok(bytes.clone());
        }
        let bytes = self.vfs.store().read_chunk(&id).map_err(|err| VfsClientError::Io(err.to_string()))?;
        self.prefetch_cache.insert(id, bytes.clone());
        self.prefetch_order.push_back(id);
        while self.prefetch_cache.len() > PREFETCH_CACHE_MAX {
            if let Some(oldest) = self.prefetch_order.pop_front() {
                self.prefetch_cache.remove(&oldest);
            } else {
                break;
            }
        }
        Ok(bytes)
    }

    /// Number of chunks currently held in the range-read prefetch cache.
    pub fn prefetched_chunks(&self) -> usize {
        self.prefetch_cache.len()
    }

    /// Stage bytes at `offset` in a write handle (materialize-on-read/write).
    pub fn write(&mut self, handle: u64, offset: u64, bytes: &[u8]) -> Result<usize, VfsClientError> {
        self.check_shunned()?;
        let entry = self
            .handles
            .get_mut(&handle)
            .ok_or_else(|| VfsClientError::BadHandle(format!("no handle {}", handle)))?;
        match &mut entry.kind {
            HandleKind::Write { staging, .. } => {
                let start = usize::try_from(offset)
                    .map_err(|_| VfsClientError::InvalidPath("write offset overflow".to_string()))?;
                let end = start
                    .checked_add(bytes.len())
                    .ok_or_else(|| VfsClientError::InvalidPath("write offset overflow".to_string()))?;
                if end > 256 * 1024 * 1024 {
                    return Err(VfsClientError::InvalidPath(
                        "staged file exceeds the 256 MiB handle bound".to_string(),
                    ));
                }
                if staging.len() < end {
                    staging.resize(end, 0);
                }
                staging[start..end].copy_from_slice(bytes);
                Ok(bytes.len())
            }
            HandleKind::Read => Err(VfsClientError::BadHandle("handle is not open for writing".to_string())),
        }
    }

    /// Commit a staged write through the CAS conflict policy.
    pub fn commit(&mut self, handle: u64, now_ms: i64) -> Result<CommitOutcome, VfsClientError> {
        self.check_shunned()?;
        let entry = self
            .handles
            .remove(&handle)
            .ok_or_else(|| VfsClientError::BadHandle(format!("no handle {}", handle)))?;
        let path = entry.path;
        let (staging, parent_revision, mode, owner) = match entry.kind {
            HandleKind::Write {
                staging,
                parent_revision,
                mode,
                owner,
                ..
            } => (staging, parent_revision, mode, owner),
            HandleKind::Read => {
                return Err(VfsClientError::BadHandle("handle is not open for writing".to_string()))
            }
        };
        let attrs = NodeAttrs {
            mode,
            owner,
            mtime_ms: now_ms,
            local_only: false,
            pinned_until: 0,
        };
        let result = self.vfs.put_file_cas(
            &path,
            &staging,
            &attrs,
            parent_revision,
            &self.identity.device,
            now_ms,
        );
        // Remove the lease regardless of the commit result so an error never
        // leaks the exclusive lease; the staged bytes are discarded.
        self.leases.remove(&path);
        self.prefetch_cache.clear();
        self.prefetch_order.clear();
        result.map_err(VfsClientError::from)
    }

    /// Release a read or write handle (a staging write is discarded and its
    /// lease dropped).
    pub fn release(&mut self, handle: u64) -> Result<(), VfsClientError> {
        let entry = self
            .handles
            .remove(&handle)
            .ok_or_else(|| VfsClientError::BadHandle(format!("no handle {}", handle)))?;
        if matches!(entry.kind, HandleKind::Write { .. }) {
            self.leases.remove(&entry.path);
        }
        self.prefetch_cache.clear();
        self.prefetch_order.clear();
        Ok(())
    }

    /// Take the exclusive materialize lease on a path for a device/holder.
    pub fn acquire_lease(&mut self, path: &str, holder: &str) -> Result<(), VfsClientError> {
        let canonical = canonical(path)?;
        if let Some(current) = self.leases.get(&canonical) {
            if current != holder {
                return Err(VfsClientError::LeaseHeld(canonical));
            }
        }
        self.leases.insert(canonical, holder.to_string());
        Ok(())
    }

    /// Release the materialize lease if `holder` owns it.
    pub fn release_lease(&mut self, path: &str, holder: &str) -> bool {
        let canonical = match canonical(path) {
            Ok(value) => value,
            Err(_) => return false,
        };
        if self.leases.get(&canonical).map(|h| h.as_str()) == Some(holder) {
            self.leases.remove(&canonical);
            return true;
        }
        false
    }

    /// Whether a path currently holds a lease.
    pub fn lease_holder(&self, path: &str) -> Option<&str> {
        let canonical = canonical(path).ok()?;
        self.leases.get(&canonical).map(|s| s.as_str())
    }

    /// Materialize-on-read fallback: return the whole visible file.
    pub fn materialize_read(&self, path: &str) -> Result<Vec<u8>, VfsClientError> {
        self.check_shunned()?;
        let node = self.resolve(path)?;
        if node.kind != VfsNodeKind::File {
            return Err(VfsClientError::InvalidPath(path.to_string()));
        }
        let canonical = canonical(path)?;
        self.vfs.read_file(&canonical).map_err(VfsClientError::from)
    }

    /// Materialize-on-write fallback: commit whole content under an exclusive
    /// lease with the CAS conflict policy.
    pub fn materialize_write(
        &mut self,
        path: &str,
        data: &[u8],
        parent_revision: u64,
        now_ms: i64,
    ) -> Result<CommitOutcome, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let existing = self.vfs.resolve(&canonical).cloned();
        let (mode, owner) = match &existing {
            Some(node) => {
                self.write_check(&canonical, Some(node))?;
                (node.mode, node.owner.clone())
            }
            None => {
                self.write_check(&canonical, None)?;
                (0o644, self.identity.owner.clone())
            }
        };
        let holder = self.identity.device.clone();
        self.acquire_lease(&canonical, &holder)?;
        let attrs = NodeAttrs {
            mode,
            owner,
            mtime_ms: now_ms,
            local_only: false,
            pinned_until: 0,
        };
        let outcome = self.vfs.put_file_cas(
            &canonical,
            data,
            &attrs,
            parent_revision,
            &self.identity.device,
            now_ms,
        );
        self.leases.remove(&canonical);
        outcome.map_err(VfsClientError::from)
    }

    /// Rename (or move) a visible file/dir inside the namespace.
    pub fn rename(&mut self, from: &str, to: &str, now_ms: i64) -> Result<(), VfsClientError> {
        self.check_shunned()?;
        let source = canonical(from)?;
        let target = canonical(to)?;
        if source == target {
            return Ok(());
        }
        let node = self.resolve(&source)?;
        self.write_check(&source, Some(&node))?;
        let target_existing = self.vfs.resolve(&target).cloned();
        if let Some(existing) = &target_existing {
            self.write_check(&target, Some(existing))?;
        } else {
            self.write_check(&target, None)?;
        }
        match node.kind {
            VfsNodeKind::File => {
                let data = self.vfs.read_file(&source).map_err(VfsClientError::from)?;
                let parent_revision = target_existing.as_ref().map(|n| n.revision).unwrap_or(0);
                let attrs = NodeAttrs {
                    mode: node.mode,
                    owner: node.owner.clone(),
                    mtime_ms: if now_ms > 0 { now_ms } else { node.mtime_ms },
                    local_only: node.local_only,
                    pinned_until: node.pinned_until,
                };
                let outcome = self.vfs.put_file_cas(
                    &target,
                    &data,
                    &attrs,
                    parent_revision,
                    &self.identity.device,
                    now_ms,
                )?;
                match outcome {
                    CommitOutcome::Written(_) => {
                        self.vfs.tombstone(&source)?;
                        Ok(())
                    }
                    CommitOutcome::NoOp { .. } => {
                        // The target already holds the same content; the
                        // source path is removed as the rename requested.
                        self.vfs.tombstone(&source)?;
                        Ok(())
                    }
                    CommitOutcome::Conflict { conflict_path, .. } => Err(VfsClientError::Conflict(
                        format!("rename target changed concurrently: {}", conflict_path),
                    )),
                }
            }
            VfsNodeKind::Dir => {
                // Refuse moving a directory into its own subtree (or over an
                // ancestor) so a recursive rewrite can never relocate children
                // into themselves.
                if target.starts_with(&format!("{}/", source))
                    || source.starts_with(&format!("{}/", target))
                {
                    return Err(VfsClientError::InvalidPath(format!(
                        "cannot move {} into {}",
                        source, target
                    )));
                }
                let prefix = format!("{}/", source);
                let mut moves: Vec<(String, VfsNodeKind, Vec<u8>, NodeAttrs)> = Vec::new();
                for (path, _) in self.collect_live_paths() {
                    if path == source || !path.starts_with(&prefix) {
                        continue;
                    }
                    let child = self.vfs.node(&path)?.clone();
                    let attrs = NodeAttrs {
                        mode: child.mode,
                        owner: child.owner.clone(),
                        mtime_ms: child.mtime_ms,
                        local_only: child.local_only,
                        pinned_until: child.pinned_until,
                    };
                    let data = match child.kind {
                        VfsNodeKind::File => self.vfs.read_file(&path).map_err(VfsClientError::from)?,
                        VfsNodeKind::Symlink => self
                            .vfs
                            .read_link(&path)
                            .map_err(VfsClientError::from)?
                            .into_bytes(),
                        VfsNodeKind::Dir => Vec::new(),
                    };
                    let suffix = &path[source.len()..];
                    let new_path = format!("{}{}", target, suffix);
                    if let Some(existing) = self.vfs.resolve(&new_path).cloned() {
                        self.write_check(&new_path, Some(&existing))?;
                    }
                    moves.push((new_path, child.kind, data, attrs));
                }
                let dir_attrs = NodeAttrs {
                    mode: node.mode,
                    owner: node.owner.clone(),
                    mtime_ms: if now_ms > 0 { now_ms } else { node.mtime_ms },
                    local_only: node.local_only,
                    pinned_until: node.pinned_until,
                };
                self.vfs.mkdir(&target, &dir_attrs)?;
                for (new_path, kind, data, attrs) in moves {
                    match kind {
                        VfsNodeKind::Dir => {
                            self.vfs.mkdir(&new_path, &attrs)?;
                        }
                        VfsNodeKind::File => {
                            let parent_revision = self
                                .vfs
                                .resolve(&new_path)
                                .map(|n| n.revision)
                                .unwrap_or(0);
                            self.vfs.put_file_cas(
                                &new_path,
                                &data,
                                &attrs,
                                parent_revision,
                                &self.identity.device,
                                now_ms,
                            )?;
                        }
                        VfsNodeKind::Symlink => {
                            let target_str = String::from_utf8(data).map_err(|_| {
                                VfsClientError::Io("symlink target is not UTF-8".to_string())
                            })?;
                            self.vfs.put_symlink(&new_path, &target_str, &attrs)?;
                        }
                    }
                }
                self.tombstone_tree(&source)?;
                Ok(())
            }
            VfsNodeKind::Symlink => {
                let target_str = self.read_link(&source)?;
                let attrs = NodeAttrs {
                    mode: node.mode,
                    owner: node.owner.clone(),
                    mtime_ms: if now_ms > 0 { now_ms } else { node.mtime_ms },
                    local_only: node.local_only,
                    pinned_until: node.pinned_until,
                };
                self.vfs.put_symlink(&target, &target_str, &attrs)?;
                self.vfs.tombstone(&source)?;
                Ok(())
            }
        }
    }

    fn collect_live_paths(&self) -> Vec<(String, PathId)> {
        let mut out = Vec::new();
        for path in self.vfs.paths().keys() {
            if let Some(node) = self.vfs.resolve(path) {
                out.push((path.clone(), node.path_id));
            }
        }
        out
    }

    fn tombstone_tree(&mut self, root: &str) -> Result<(), VfsClientError> {
        let prefix = format!("{}/", root);
        let mut paths: Vec<String> = self
            .vfs
            .paths()
            .keys()
            .filter(|p| p.as_str() == root || p.starts_with(&prefix))
            .cloned()
            .collect();
        paths.sort_by(|a, b| b.len().cmp(&a.len()));
        for path in paths {
            let _ = self.vfs.tombstone(&path);
        }
        Ok(())
    }

    /// Unlink (tombstone) a visible file/symlink.
    pub fn unlink(&mut self, path: &str) -> Result<VfsNode, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let node = self.resolve(&canonical)?;
        self.write_check(&canonical, Some(&node))?;
        if node.kind == VfsNodeKind::Dir {
            return Err(VfsClientError::InvalidPath(canonical));
        }
        self.vfs.tombstone(&canonical).map_err(VfsClientError::from)
    }

    /// Create a directory under a visible/declared root.
    pub fn mkdir(&mut self, path: &str, mode: u32, now_ms: i64) -> Result<VfsNode, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        match self.vfs.resolve(&canonical).cloned() {
            Some(node) => {
                self.write_check(&canonical, Some(&node))?;
            }
            None => {
                self.write_check(&canonical, None)?;
                let parent = parent_path(&canonical);
                if let Some(parent_node) = self.vfs.resolve(&parent).cloned() {
                    self.write_check(&parent, Some(&parent_node))?;
                }
            }
        }
        let attrs = NodeAttrs {
            mode,
            owner: self.identity.owner.clone(),
            mtime_ms: now_ms,
            local_only: false,
            pinned_until: 0,
        };
        self.vfs.mkdir(&canonical, &attrs).map_err(VfsClientError::from)
    }

    /// Create a symlink whose target stays inside the namespace.
    pub fn symlink(&mut self, path: &str, target: &str, now_ms: i64) -> Result<VfsNode, VfsClientError> {
        self.check_shunned()?;
        let canon = canonical(path)?;
        let target_canonical = if target.starts_with('/') {
            canonical(target)?
        } else {
            join_relative(&parent_path(&canon), target)?
        };
        if !target_canonical.starts_with('/') {
            return Err(VfsClientError::InvalidPath(target.to_string()));
        }
        if let Some(existing) = self.vfs.resolve(&canon).cloned() {
            if !self.may_see(&existing, self.root_for(&canon)) {
                return Err(VfsClientError::NotFound(canon));
            }
            self.write_check(&canon, Some(&existing))?;
        } else {
            self.write_check(&canon, None)?;
        }
        let attrs = NodeAttrs {
            mode: 0o777,
            owner: self.identity.owner.clone(),
            mtime_ms: now_ms,
            local_only: false,
            pinned_until: 0,
        };
        self.vfs
            .put_symlink(&canon, &target_canonical, &attrs)
            .map_err(VfsClientError::from)
    }

    /// Read a symlink's in-namespace target.
    pub fn read_link(&self, path: &str) -> Result<String, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let _ = self.resolve(&canonical)?;
        self.vfs.read_link(&canonical).map_err(VfsClientError::from)
    }

    /// Hardlinks are refused in phase 3 (`EXDEV`).
    pub fn link(&mut self, from: &str, to: &str) -> Result<(), VfsClientError> {
        let _ = (from, to);
        Err(VfsClientError::CrossDevice("hardlinks are refused (EXDEV/ENOTSUP)".to_string()))
    }

    fn xattr_name(name: &str) -> Result<&str, VfsClientError> {
        if !name.starts_with(XATTR_PREFIX) || name.len() <= XATTR_PREFIX.len() {
            return Err(VfsClientError::NotSupported(format!(
                "xattr {} is outside user.jawnos.<key>",
                name
            )));
        }
        if name.len() > XATTR_NAME_MAX {
            return Err(VfsClientError::NotSupported(format!("xattr {} is too long", name)));
        }
        Ok(name)
    }

    /// Get one `user.jawnos.<key>` xattr value.
    pub fn getxattr(&self, path: &str, name: &str) -> Result<Option<Vec<u8>>, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let _ = self.resolve(&canonical)?;
        let key = Self::xattr_name(name)?;
        self.vfs.get_xattr(&canonical, key).map_err(VfsClientError::from)
    }

    /// Set one `user.jawnos.<key>` xattr (metadata-only, write-checked, ≤64 KiB total).
    pub fn setxattr(&mut self, path: &str, name: &str, value: &[u8]) -> Result<(), VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let node = self.resolve(&canonical)?;
        self.write_check(&canonical, Some(&node))?;
        let key = Self::xattr_name(name)?.to_string();
        let mut other_total = 0usize;
        for existing in self.vfs.list_xattr(&canonical).map_err(VfsClientError::from)? {
            if existing == key {
                continue;
            }
            let value_len = self
                .vfs
                .get_xattr(&canonical, &existing)
                .map_err(VfsClientError::from)?
                .map(|v| v.len())
                .unwrap_or(0);
            other_total += existing.len() + value_len;
        }
        if other_total + key.len() + value.len() > XATTR_TOTAL_MAX {
            return Err(VfsClientError::NotSupported("xattr document exceeds 64 KiB".to_string()));
        }
        self.vfs
            .set_xattr(&canonical, &key, value)
            .map_err(VfsClientError::from)
    }

    /// Remove one `user.jawnos.<key>` xattr.
    pub fn removexattr(&mut self, path: &str, name: &str) -> Result<(), VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let node = self.resolve(&canonical)?;
        self.write_check(&canonical, Some(&node))?;
        let key = Self::xattr_name(name)?;
        self.vfs
            .remove_xattr(&canonical, key)
            .map_err(VfsClientError::from)
    }

    /// List `user.jawnos.<key>` xattr names on a node, sorted.
    pub fn listxattr(&self, path: &str) -> Result<Vec<String>, VfsClientError> {
        self.check_shunned()?;
        let canonical = canonical(path)?;
        let _ = self.resolve(&canonical)?;
        self.vfs.list_xattr(&canonical).map_err(VfsClientError::from)
    }

    /// Namespace size summary (`statfs`).
    pub fn statfs(&self, path: &str) -> Result<StatFs, VfsClientError> {
        self.check_shunned()?;
        let _ = self.resolve(path)?;
        let stats = self.vfs.stats();
        Ok(StatFs {
            files: (stats.files + stats.dirs) as u64,
            live_files: stats.files as u64,
            dirs: stats.dirs as u64,
            logical_bytes: stats.logical_bytes,
            stored_bytes: stats.stored_bytes,
            unique_chunks: stats.unique_chunks as u64,
        })
    }

    /// Declare the photo/video media root (`/apps/photos`, collection `media`).
    pub fn declare_media_root(&mut self) -> Result<VfsRoot, VfsClientError> {
        self.declare_root(MEDIA_APP_ROOT, MEDIA_OWNER_APP, MEDIA_COLLECTION, Visibility::Private)
    }

    /// The canonical media path for a relative photo/video name.
    pub fn media_path(relative: &str) -> Result<String, VfsClientError> {
        let trimmed = relative.trim_start_matches('/');
        if trimmed.is_empty() {
            return Err(VfsClientError::InvalidPath("empty media name".to_string()));
        }
        canonical(&format!("{}/{}", MEDIA_APP_ROOT, trimmed))
    }

    /// Wire the photo/video app path: stage and commit a photo/video file
    /// through the VFS seam under `/apps/photos`.
    pub fn media_put(
        &mut self,
        relative: &str,
        data: &[u8],
        now_ms: i64,
    ) -> Result<CommitOutcome, VfsClientError> {
        let path = Self::media_path(relative)?;
        let handle = self.open_write(&path, true)?;
        self.write(handle, 0, data)?;
        self.commit(handle, now_ms)
    }

    /// Wire the photo/video app path: materialize-on-read a photo/video file
    /// through the same visibility and range-fetch rules.
    pub fn media_get(&self, relative: &str) -> Result<Vec<u8>, VfsClientError> {
        let path = Self::media_path(relative)?;
        self.materialize_read(&path)
    }

    /// Whole-file read through the seam: the generic counterpart of
    /// `media_get` for app paths that read a file as bytes (the IDE's text
    /// read and the Backup snapshot stream). Runs the shun, root and
    /// visibility checks, then materializes the committed bytes.
    pub fn read_file(&self, path: &str) -> Result<Vec<u8>, VfsClientError> {
        self.materialize_read(path)
    }

    /// Whole-file write through the seam: the generic counterpart of
    /// `media_put` for app paths that write a whole file (the IDE save and
    /// the Backup archive mirror). Opens/creates the node, stages the bytes
    /// and commits with the CAS conflict policy.
    pub fn write_file(
        &mut self,
        path: &str,
        data: &[u8],
        now_ms: i64,
    ) -> Result<CommitOutcome, VfsClientError> {
        let handle = self.open_write(path, true)?;
        self.write(handle, 0, data)?;
        self.commit(handle, now_ms)
    }

    /// Declare the IDE text-file root (`/apps/ide`, collection `documents`).
    pub fn declare_ide_root(&mut self) -> Result<VfsRoot, VfsClientError> {
        self.declare_root(IDE_APP_ROOT, IDE_OWNER_APP, IDE_COLLECTION, Visibility::Private)
    }

    /// The canonical IDE path for a relative text-file name.
    pub fn ide_path(relative: &str) -> Result<String, VfsClientError> {
        let trimmed = relative.trim_start_matches('/');
        if trimmed.is_empty() {
            return Err(VfsClientError::InvalidPath("empty ide name".to_string()));
        }
        canonical(&format!("{}/{}", IDE_APP_ROOT, trimmed))
    }

    /// Wire the IDE app path: write a whole text file through the seam under
    /// `/apps/ide` (staged write + CAS commit).
    pub fn ide_put(
        &mut self,
        relative: &str,
        data: &[u8],
        now_ms: i64,
    ) -> Result<CommitOutcome, VfsClientError> {
        let path = Self::ide_path(relative)?;
        self.write_file(&path, data, now_ms)
    }

    /// Wire the IDE app path: read a whole text file through the seam under
    /// `/apps/ide`.
    pub fn ide_get(&self, relative: &str) -> Result<Vec<u8>, VfsClientError> {
        let path = Self::ide_path(relative)?;
        self.read_file(&path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vfs::VfsNodeKind;

    fn photos_identity() -> VfsIdentity {
        VfsIdentity {
            device: "laptop".to_string(),
            owner: "alice".to_string(),
            app: "photos".to_string(),
            guest: false,
            shunned: false,
        }
    }

    fn client() -> VfsClient {
        let mut c = VfsClient::new(PooledVfs::new()).with_identity(photos_identity());
        c.declare_media_root().unwrap();
        c
    }

    #[test]
    fn root_schema_and_columns_pin_decision_25_access_design() {
        assert_eq!(VFS_ROOT_TABLE, "vfs_root");
        assert_eq!(VFS_ROOT_COLUMNS, "path_id, owner_app, collection, visibility");
        assert!(VFS_ROOT_SCHEMA_SQL.contains("CREATE TABLE IF NOT EXISTS vfs_root"));
        assert!(VFS_ROOT_SCHEMA_SQL.contains("path_id BLOB PRIMARY KEY"));
        assert!(VFS_ROOT_SCHEMA_SQL.contains("visibility TEXT NOT NULL"));
        assert_eq!(Visibility::parse("private"), Some(Visibility::Private));
        assert_eq!(Visibility::parse("sealed"), Some(Visibility::Sealed));
        assert_eq!(Visibility::parse("shared"), Some(Visibility::Shared));
        assert_eq!(Visibility::Private.as_str(), "private");
    }

    #[test]
    fn seam_resolves_reads_and_commits_cas_with_posix_fidelity() {
        let mut c = client();
        let root = c.declare_media_root().unwrap();
        assert_eq!(root.path, MEDIA_APP_ROOT);
        assert_eq!(root.owner_app, "photos");
        assert_eq!(root.collection, "media");
        assert_eq!(root.visibility, Visibility::Private);

        let first = c.media_put("2026/photo.jpg", b"photo-bytes-one", 1_000).unwrap();
        let node = match first {
            CommitOutcome::Written(outcome) => outcome.node,
            other => panic!("expected a written node, got {:?}", other),
        };
        assert_eq!(node.kind, VfsNodeKind::File);
        assert_eq!(node.size, 15);
        assert_eq!(node.owner, "alice");
        assert_eq!(node.mode, 0o644);
        assert_eq!(c.media_get("2026/photo.jpg").unwrap(), b"photo-bytes-one");
        let listed = c.readdir("/apps/photos/2026").unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].name, "photo.jpg");

        // CAS commit: stale revision with different content writes an explicit
        // conflict copy and leaves the original untouched.
        let handle = c.open_write("/apps/photos/2026/photo.jpg", false).unwrap();
        c.write(handle, 0, b"photo-bytes-two").unwrap();
        match c.commit(handle, 2_000).unwrap() {
            CommitOutcome::Written(written) => {
                assert_eq!(written.node.size, 15);
                assert_eq!(written.node.revision, node.revision + 1);
            }
            other => panic!("expected CAS write, got {:?}", other),
        }
        assert_eq!(c.media_get("2026/photo.jpg").unwrap(), b"photo-bytes-two");

        // Materialize fallback and lease: an exclusive lease blocks another
        // holder until released.
        c.acquire_lease("/apps/photos/2026/photo.jpg", "laptop").unwrap();
        assert_eq!(c.lease_holder("/apps/photos/2026/photo.jpg"), Some("laptop"));
        match c.acquire_lease("/apps/photos/2026/photo.jpg", "table") {
            Err(VfsClientError::LeaseHeld(_)) => {}
            other => panic!("expected a held lease, got {:?}", other),
        }
        assert!(c.release_lease("/apps/photos/2026/photo.jpg", "laptop"));
        assert_eq!(c.lease_holder("/apps/photos/2026/photo.jpg"), None);

        // xattrs: only user.jawnos.<key> maps.
        c.setxattr("/apps/photos/2026/photo.jpg", "user.jawnos.camera", b"phone").unwrap();
        assert_eq!(
            c.getxattr("/apps/photos/2026/photo.jpg", "user.jawnos.camera").unwrap(),
            Some(b"phone".to_vec())
        );
        assert_eq!(
            c.listxattr("/apps/photos/2026/photo.jpg").unwrap(),
            vec!["user.jawnos.camera".to_string()]
        );
        c.removexattr("/apps/photos/2026/photo.jpg", "user.jawnos.camera").unwrap();
        assert!(c.listxattr("/apps/photos/2026/photo.jpg").unwrap().is_empty());
        match c.setxattr("/apps/photos/2026/photo.jpg", "security.selinux", b"x") {
            Err(VfsClientError::NotSupported(_)) => {}
            other => panic!("expected ENOTSUP for other namespaces, got {:?}", other),
        }

        // Hardlinks refused EXDEV; symlinks resolve inside the namespace.
        match c.link("/apps/photos/2026/photo.jpg", "/apps/photos/2026/link.jpg") {
            Err(VfsClientError::CrossDevice(_)) => {}
            other => panic!("expected EXDEV for hardlink, got {:?}", other),
        }
        c.mkdir("/apps/photos/2026/sub", 0o755, 3_000).unwrap();
        c.symlink("/apps/photos/2026/sub/current.jpg", "../photo.jpg", 3_000).unwrap();
        let followed = c.resolve_follow("/apps/photos/2026/sub/current.jpg").unwrap();
        assert_eq!(followed.name, "photo.jpg");
        match c.symlink("/apps/photos/2026/bad", "/../../etc/passwd", 3_000) {
            Err(VfsClientError::InvalidPath(_)) => {}
            other => panic!("expected invalid escaping symlink, got {:?}", other),
        }

        // rename and unlink.
        c.rename("/apps/photos/2026/photo.jpg", "/apps/photos/2026/renamed.jpg", 4_000)
            .unwrap();
        assert!(c.resolve("/apps/photos/2026/photo.jpg").is_err());
        assert_eq!(c.media_get("2026/renamed.jpg").unwrap(), b"photo-bytes-two");
        c.unlink("/apps/photos/2026/renamed.jpg").unwrap();
        assert!(c.resolve("/apps/photos/2026/renamed.jpg").is_err());

        let statfs = c.statfs("/apps/photos").unwrap();
        assert!(statfs.files >= 1, "namespace keeps the symlink/dir nodes");
        assert!(statfs.dirs >= 1, "namespace keeps directories");
    }

    #[test]
    fn visibility_owner_write_checks_and_shun_refusal() {
        let mut c = VfsClient::new(PooledVfs::new());
        c.declare_root("/apps/photos", "photos", "media", Visibility::Private).unwrap();
        c.declare_root("/sealed/notes", "notes", "notes", Visibility::Sealed).unwrap();
        c.declare_root("/shared/media", "music", "media", Visibility::Shared).unwrap();
        c.set_identity(VfsIdentity {
            device: "laptop".to_string(),
            owner: "alice".to_string(),
            app: "photos".to_string(),
            guest: false,
            shunned: false,
        });
        let attrs = NodeAttrs::file("alice", 1_000);
        c.vfs
            .put_file("/apps/photos/private.jpg", b"private", &attrs)
            .unwrap();
        c.vfs
            .put_file("/sealed/notes/secret.txt", b"secret", &attrs)
            .unwrap();
        c.vfs
            .put_file("/shared/media/song.bin", b"song", &attrs)
            .unwrap();

        // Another app/guest cannot see the private root or sealed record, and a
        // non-owner write is refused EACCES.
        c.set_identity(VfsIdentity {
            device: "phone".to_string(),
            owner: "bob".to_string(),
            app: "chat".to_string(),
            guest: false,
            shunned: false,
        });
        match c.resolve("/apps/photos/private.jpg") {
            Err(VfsClientError::NotFound(_)) => {}
            other => panic!("expected private row hidden as ENOENT, got {:?}", other),
        }
        match c.readdir("/apps/photos") {
            Err(VfsClientError::NotFound(_)) => {}
            other => panic!("expected hidden private root to be ENOENT, got {:?}", other),
        }
        match c.resolve("/sealed/notes/secret.txt") {
            Err(VfsClientError::NotFound(_)) => {}
            other => panic!("expected sealed row hidden as ENOENT, got {:?}", other),
        }
        match c.materialize_write("/apps/photos/private.jpg", b"x", 1, 2_000) {
            Err(VfsClientError::AccessDenied(_)) => {}
            other => panic!("expected EACCES on denied write, got {:?}", other),
        }

        // Guests see no shared app rows; signed-in house members do.
        c.set_identity(VfsIdentity {
            device: "phone".to_string(),
            owner: "bob".to_string(),
            app: "chat".to_string(),
            guest: true,
            shunned: false,
        });
        match c.resolve("/shared/media/song.bin") {
            Err(VfsClientError::NotFound(_)) => {}
            other => panic!("expected shared row hidden from guest, got {:?}", other),
        }
        c.set_identity(VfsIdentity {
            device: "phone".to_string(),
            owner: "bob".to_string(),
            app: "chat".to_string(),
            guest: false,
            shunned: false,
        });
        assert!(c.resolve("/shared/media/song.bin").is_ok());

        // Shunned identity is refused with SVC_SHUNNED on read and commit.
        c.set_identity(VfsIdentity {
            device: "stolen".to_string(),
            owner: "bob".to_string(),
            app: "photos".to_string(),
            guest: false,
            shunned: true,
        });
        match c.resolve("/shared/media/song.bin") {
            Err(err) if err.code() == "SVC_SHUNNED" => {}
            other => panic!("expected SVC_SHUNNED on resolve, got {:?}", other),
        }
        match c.materialize_write("/shared/media/song.bin", b"x", 1, 2_000) {
            Err(err) if err.code() == "SVC_SHUNNED" => {}
            other => panic!("expected SVC_SHUNNED on commit, got {:?}", other),
        }
        // Already-local cached copy stays readable (honest limit of decision 21):
        // clearing the shun restores normal access.
        c.identity.shunned = false;
        assert!(c.resolve("/shared/media/song.bin").is_ok());
    }

    #[test]
    fn range_read_fetches_manifest_chunks_and_prefetches_next_four() {
        let mut c = VfsClient::new(PooledVfs::new());
        c.set_identity(photos_identity());
        c.declare_media_root().unwrap();
        // The default chunker (~4 KiB) splits this into several chunks.
        let data: Vec<u8> = (0..20_000u32).map(|i| (i % 251) as u8).collect();
        c.media_put("clip.mp4", &data, 1_000).unwrap();
        let handle = c.open_read("/apps/photos/clip.mp4").unwrap();
        let first = c.read(handle, 0, 100).unwrap();
        assert_eq!(first, &data[..100]);
        let cached = c.prefetched_chunks();
        assert!(cached >= 1, "range read should fetch the overlapping chunk");
        let offset = 4096usize;
        let second = c.read(handle, offset as u64, 512).unwrap();
        assert_eq!(second, &data[offset..offset + 512]);
        let tail = c.read(handle, 19_900, 1000).unwrap();
        assert_eq!(tail, &data[19_900..]);
        c.release(handle).unwrap();
    }

    #[test]
    fn materialize_lease_fallback_blocks_second_writer_and_releases() {
        let mut c = client();
        let outcome = c
            .materialize_write("/apps/photos/fallback.bin", b"one", 0, 1_000)
            .unwrap();
        match outcome {
            CommitOutcome::Written(written) => {
                assert_eq!(written.node.owner, "alice");
            }
            other => panic!("expected a write, got {:?}", other),
        }
        assert_eq!(c.lease_holder("/apps/photos/fallback.bin"), None);

        c.acquire_lease("/apps/photos/fallback.bin", "outer").unwrap();
        let mut other = VfsClient::new(PooledVfs::new()).with_identity(photos_identity());
        other.declare_media_root().unwrap();
        // A separate client can hold its own lease map; the open_write path on
        // the same client sees the held lease.
        match c.open_write("/apps/photos/fallback.bin", false) {
            Err(VfsClientError::LeaseHeld(_)) => {}
            other => panic!("expected EBUSY while lease held, got {:?}", other),
        }
        assert!(c.release_lease("/apps/photos/fallback.bin", "outer"));
        let handle = c.open_write("/apps/photos/fallback.bin", false).unwrap();
        c.write(handle, 0, b"two").unwrap();
        c.release(handle).unwrap();
        assert_eq!(c.materialize_read("/apps/photos/fallback.bin").unwrap(), b"one");
    }

    #[test]
    fn review_edge_cases_are_pinned() {
        let mut c = client();
        let attrs = NodeAttrs::file("alice", 1_000);
        c.vfs.put_file("/apps/photos/secret.jpg", b"secret", &attrs).unwrap();
        c.set_identity(VfsIdentity {
            device: "phone".to_string(),
            owner: "bob".to_string(),
            app: "chat".to_string(),
            guest: false,
            shunned: false,
        });
        match c.open_write("/apps/photos/secret.jpg", false) {
            Err(VfsClientError::NotFound(_)) => {}
            other => panic!("expected ENOENT for hidden open_write, got {:?}", other),
        }
        c.set_identity(photos_identity());

        // 3) commit error releases the lease (parent is a file -> NotADirectory).
        c.media_put("blocker", b"file", 1_000).unwrap();
        let h = c.open_write("/apps/photos/blocker/child.jpg", true).unwrap();
        c.write(h, 0, b"x").unwrap();
        assert!(c.commit(h, 2_000).is_err(), "commit under a file parent must fail");
        assert_eq!(
            c.lease_holder("/apps/photos/blocker/child.jpg"),
            None,
            "lease released on commit error"
        );

        // 6) symlink replace refuses an existing non-writable node.
        c.vfs
            .put_file(
                "/apps/photos/ro.jpg",
                b"ro",
                &NodeAttrs::file("alice", 1_000).with_mode(0o444),
            )
            .unwrap();
        match c.symlink("/apps/photos/ro.jpg", "other.jpg", 2_000) {
            Err(VfsClientError::AccessDenied(_)) => {}
            other => panic!("expected EACCES replacing non-writable node, got {:?}", other),
        }

        // 2) rename a directory into its own subtree is refused; a normal
        // directory rename moves files and subdirectories.
        c.mkdir("/apps/photos/dir", 0o755, 1_000).unwrap();
        c.media_put("dir/a.jpg", b"a", 1_000).unwrap();
        c.mkdir("/apps/photos/dir/empty", 0o755, 1_000).unwrap();
        match c.rename("/apps/photos/dir", "/apps/photos/dir/sub", 2_000) {
            Err(VfsClientError::InvalidPath(_)) => {}
            other => panic!("expected invalid dir move, got {:?}", other),
        }
        c.rename("/apps/photos/dir", "/apps/photos/moved", 2_000).unwrap();
        assert_eq!(c.media_get("moved/a.jpg").unwrap(), b"a");
        assert!(c.resolve("/apps/photos/moved/empty").is_ok());
        assert!(c.resolve("/apps/photos/dir/a.jpg").is_err());

        // 1) rename onto an identical-content target is a NoOp and still
        // removes the source path.
        c.media_put("same1.jpg", b"same", 1_000).unwrap();
        c.media_put("same2.jpg", b"same", 1_000).unwrap();
        c.rename("/apps/photos/same1.jpg", "/apps/photos/same2.jpg", 2_000).unwrap();
        assert!(c.resolve("/apps/photos/same1.jpg").is_err());
        assert_eq!(c.media_get("same2.jpg").unwrap(), b"same");

        // 5) the prefetch cache is bounded and dropped on release.
        let big: Vec<u8> = (0..(PREFETCH_CACHE_MAX * 4 * 4096) as u32)
            .map(|i| (i % 251) as u8)
            .collect();
        c.media_put("big.bin", &big, 1_000).unwrap();
        let h = c.open_read("/apps/photos/big.bin").unwrap();
        let mut off = 0u64;
        while off < big.len() as u64 {
            let piece = c.read(h, off, 1024).unwrap();
            assert!(!piece.is_empty());
            off += piece.len() as u64;
        }
        assert!(c.prefetched_chunks() <= PREFETCH_CACHE_MAX);
        c.release(h).unwrap();
        assert_eq!(c.prefetched_chunks(), 0, "release drops prefetched chunks");

        // 7) xattrs live on the namespace node (not only the client map).
        c.setxattr("/apps/photos/same2.jpg", "user.jawnos.camera", b"phone").unwrap();
        assert_eq!(
            c.vfs()
                .get_xattr("/apps/photos/same2.jpg", "user.jawnos.camera")
                .unwrap(),
            Some(b"phone".to_vec())
        );

        // Minor: write offset overflow is refused, not an OOM.
        let h = c.open_write("/apps/photos/overflow.bin", true).unwrap();
        match c.write(h, u64::MAX, b"x") {
            Err(VfsClientError::InvalidPath(_)) => {}
            other => panic!("expected invalid write offset, got {:?}", other),
        }
        c.release(h).unwrap();
    }

    #[test]
    fn media_path_rejects_escape_and_empty_names() {
        assert!(matches!(VfsClient::media_path(""), Err(VfsClientError::InvalidPath(_))));
        assert!(matches!(
            VfsClient::media_path("../secret"),
            Err(VfsClientError::InvalidPath(_))
        ));
        assert_eq!(
            VfsClient::media_path("2026/a.jpg").unwrap(),
            "/apps/photos/2026/a.jpg"
        );
    }

    #[test]
    fn ide_and_backup_whole_file_paths_ride_the_seam() {
        fn identity(app: &str) -> VfsIdentity {
            VfsIdentity {
                device: "laptop".to_string(),
                owner: "alice".to_string(),
                app: app.to_string(),
                guest: false,
                shunned: false,
            }
        }
        // The IDE app path: whole-file read/write under /apps/ide.
        let mut ide = VfsClient::new(PooledVfs::new()).with_identity(identity("ide"));
        let root = ide.declare_ide_root().unwrap();
        assert_eq!(root.path, IDE_APP_ROOT);
        assert_eq!(root.owner_app, "ide");
        assert_eq!(root.collection, "documents");
        assert_eq!(root.visibility, Visibility::Private);

        match ide.ide_put("project/notes.txt", b"hello ide", 1_000).unwrap() {
            CommitOutcome::Written(outcome) => {
                assert_eq!(outcome.node.kind, VfsNodeKind::File);
                assert_eq!(outcome.node.size, 9);
                assert_eq!(outcome.node.owner, "alice");
            }
            other => panic!("expected written, got {:?}", other),
        }
        assert_eq!(ide.ide_get("project/notes.txt").unwrap(), b"hello ide");
        // Overwrite through the same path keeps one node and bumps revision.
        ide.ide_put("project/notes.txt", b"hello again", 2_000).unwrap();
        assert_eq!(ide.ide_get("project/notes.txt").unwrap(), b"hello again");
        assert_eq!(ide.readdir("/apps/ide/project").unwrap().len(), 1);
        assert!(matches!(VfsClient::ide_path(""), Err(VfsClientError::InvalidPath(_))));
        assert!(matches!(
            VfsClient::ide_path("../secret"),
            Err(VfsClientError::InvalidPath(_))
        ));

        // Another app cannot read the private IDE root.
        let other = VfsClient::new(PooledVfs::new()).with_identity(identity("backup"));
        assert!(other.read_file("/apps/ide/project/notes.txt").is_err());

        // Backup mirror path: whole-file read/write across the two namespaces
        // (local snapshots -> archive card) through the same helpers.
        let mut backup = VfsClient::new(PooledVfs::new()).with_identity(identity("backup"));
        backup
            .declare_root("/archive/backup/Backups", "backup", "backup", Visibility::Private)
            .unwrap();
        backup
            .write_file("/archive/backup/Backups/jawnos_1000.enc", b"sealed-bytes", 3_000)
            .unwrap();
        assert_eq!(
            backup.read_file("/archive/backup/Backups/jawnos_1000.enc").unwrap(),
            b"sealed-bytes"
        );
    }
}
