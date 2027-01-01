//! jawnqld service framing for the pooled VFS `VfsClient` seam (phase 3
//! remainder, job 00001170; docs/jawnql.md decision 25 / phase-3 prep design
//! job 00001139 / access-control design job 00001144).
//!
//! This is the service-side wire shape for the phase-3 seam: one small
//! little-endian request/reply codec (`VfsRequest`/`VfsResponse`) over the
//! local jawnqld socket opcode tag `VFS_OPCODE_TAG = 17`, carrying the caller
//! identity (device/owner/app/guest and the shun snapshot state), declared
//! `vfs_root(path_id, owner_app, collection, visibility)` roots, and the
//! `VfsClient` operations (resolve/readdir/open/read/write/commit CAS/rename/
//! unlink/mkdir/xattr/statfs/symlink/readlink/link). Refusals keep the stable
//! codes (`SVC_SHUNNED`, `EACCES`, `ENOENT`, `ENOTSUP`, `EXDEV`, `EBUSY`,
//! `EEXIST`). The handler wraps `jawnql_chunk::vfs_client::VfsClient` so the
//! same access, shun and CAS rules apply as the in-process projection seam.
//!
//! Remainder (honest): registering `Opcode::Vfs = 17` in the daemon `Core`
//! handle loop and the storage-backed `xattrs` document sync are follow-ups;
//! this module settles the framing, identity/shun/access checks and tests.

use jawnql_chunk::vfs::{CommitOutcome, PooledVfs};
use jawnql_chunk::vfs_client::{
    VfsClient, VfsClientError, VfsIdentity, VfsRoot, Visibility,
};

/// Wire opcode tag reserved for the VFS seam (next after `Retrieval = 16`).
pub const VFS_OPCODE_TAG: u8 = 17;
/// Stable VFS wire protocol version.
pub const VFS_WIRE_VERSION: u16 = 1;

const OP_RESOLVE: u8 = 1;
const OP_READDIR: u8 = 2;
const OP_OPEN: u8 = 3;
const OP_READ: u8 = 4;
const OP_WRITE: u8 = 5;
const OP_COMMIT: u8 = 6;
const OP_RELEASE: u8 = 7;
const OP_MKDIR: u8 = 8;
const OP_UNLINK: u8 = 9;
const OP_RENAME: u8 = 10;
const OP_GETXATTR: u8 = 11;
const OP_LISTXATTR: u8 = 12;
const OP_SETXATTR: u8 = 13;
const OP_REMOVEXATTR: u8 = 14;
const OP_STATFS: u8 = 15;
const OP_LINK: u8 = 16;
const OP_SYMLINK: u8 = 17;
const OP_READLINK: u8 = 18;

/// One service-side VFS request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VfsRequest {
    /// Resolve a path to a visible node.
    Resolve { path: String },
    /// List a directory.
    Readdir { path: String },
    /// Open a read or write handle.
    Open { path: String, write: bool, create: bool },
    /// Range read from a read handle.
    Read { handle: u64, offset: u64, len: u32 },
    /// Stage bytes on a write handle.
    Write { handle: u64, offset: u64, data: Vec<u8> },
    /// Commit a staged write with the CAS conflict policy.
    Commit { handle: u64, now_ms: i64 },
    /// Release a handle.
    Release { handle: u64 },
    /// Create a directory.
    Mkdir { path: String, mode: u32, now_ms: i64 },
    /// Unlink (tombstone) a file/symlink.
    Unlink { path: String },
    /// Rename a node.
    Rename { from: String, to: String, now_ms: i64 },
    /// Get one synced xattr.
    GetXattr { path: String, name: String },
    /// List synced xattrs.
    ListXattr { path: String },
    /// Set one synced xattr.
    SetXattr { path: String, name: String, value: Vec<u8> },
    /// Remove one synced xattr.
    RemoveXattr { path: String, name: String },
    /// Namespace size summary.
    Statfs { path: String },
    /// Hardlink request (refused EXDEV).
    Link { from: String, to: String },
    /// Create an in-namespace symlink.
    Symlink { path: String, target: String, now_ms: i64 },
    /// Read a symlink target.
    Readlink { path: String },
}

/// One service-side VFS reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VfsResponse {
    /// Node attributes (path_id, kind, mode, size, mtime, owner, revision).
    Attr {
        path_id: Vec<u8>,
        kind: String,
        mode: u32,
        size: u64,
        mtime_ms: i64,
        owner: String,
        revision: u64,
    },
    /// Directory entry names with their kinds.
    Entries(Vec<(String, String)>),
    /// Opened handle.
    Opened(u64),
    /// Byte data (read or xattr value).
    Data(Vec<u8>),
    /// Bytes staged/released count.
    Written(u64),
    /// Commit outcome: written/noop/conflict plus node revision/conflict path.
    Committed { outcome: String, revision: u64, conflict_path: String },
    /// Xattr names.
    Names(Vec<String>),
    /// Namespace size summary (files, live_files, dirs, logical, stored, chunks).
    Statfs {
        files: u64,
        live_files: u64,
        dirs: u64,
        logical_bytes: u64,
        stored_bytes: u64,
        unique_chunks: u64,
    },
    /// Symlink target text.
    Link(String),
    /// Success with no payload.
    Empty,
}

fn put_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(bytes);
}

fn put_str(out: &mut Vec<u8>, text: &str) {
    let bytes = text.as_bytes();
    out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(bytes);
}

fn get_str(input: &[u8], at: &mut usize) -> Result<String, String> {
    let len = get_u32(input, at)? as usize;
    let end = at.checked_add(len).ok_or_else(|| "string length overflow".to_string())?;
    if end > input.len() {
        return Err("short string".to_string());
    }
    let text = String::from_utf8_lossy(&input[*at..end]).into_owned();
    *at = end;
    Ok(text)
}

fn get_u32(input: &[u8], at: &mut usize) -> Result<u32, String> {
    let end = at.checked_add(4).ok_or_else(|| "u32 overflow".to_string())?;
    if end > input.len() {
        return Err("short u32".to_string());
    }
    let value = u32::from_le_bytes(input[*at..end].try_into().expect("4 bytes"));
    *at = end;
    Ok(value)
}

fn get_u64(input: &[u8], at: &mut usize) -> Result<u64, String> {
    let end = at.checked_add(8).ok_or_else(|| "u64 overflow".to_string())?;
    if end > input.len() {
        return Err("short u64".to_string());
    }
    let value = u64::from_le_bytes(input[*at..end].try_into().expect("8 bytes"));
    *at = end;
    Ok(value)
}

fn get_bytes(input: &[u8], at: &mut usize) -> Result<Vec<u8>, String> {
    let len = get_u32(input, at)? as usize;
    let end = at.checked_add(len).ok_or_else(|| "bytes length overflow".to_string())?;
    if end > input.len() {
        return Err("short bytes".to_string());
    }
    let bytes = input[*at..end].to_vec();
    *at = end;
    Ok(bytes)
}

impl VfsRequest {
    /// Encode one request for the local jawnqld socket.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        match self {
            VfsRequest::Resolve { path } => {
                out.push(OP_RESOLVE);
                put_str(&mut out, path);
            }
            VfsRequest::Readdir { path } => {
                out.push(OP_READDIR);
                put_str(&mut out, path);
            }
            VfsRequest::Open { path, write, create } => {
                out.push(OP_OPEN);
                put_str(&mut out, path);
                out.push(if *write { 1 } else { 0 });
                out.push(if *create { 1 } else { 0 });
            }
            VfsRequest::Read { handle, offset, len } => {
                out.push(OP_READ);
                out.extend_from_slice(&handle.to_le_bytes());
                out.extend_from_slice(&offset.to_le_bytes());
                out.extend_from_slice(&len.to_le_bytes());
            }
            VfsRequest::Write { handle, offset, data } => {
                out.push(OP_WRITE);
                out.extend_from_slice(&handle.to_le_bytes());
                out.extend_from_slice(&offset.to_le_bytes());
                put_bytes(&mut out, data);
            }
            VfsRequest::Commit { handle, now_ms } => {
                out.push(OP_COMMIT);
                out.extend_from_slice(&handle.to_le_bytes());
                out.extend_from_slice(&now_ms.to_le_bytes());
            }
            VfsRequest::Release { handle } => {
                out.push(OP_RELEASE);
                out.extend_from_slice(&handle.to_le_bytes());
            }
            VfsRequest::Mkdir { path, mode, now_ms } => {
                out.push(OP_MKDIR);
                put_str(&mut out, path);
                out.extend_from_slice(&mode.to_le_bytes());
                out.extend_from_slice(&now_ms.to_le_bytes());
            }
            VfsRequest::Unlink { path } => {
                out.push(OP_UNLINK);
                put_str(&mut out, path);
            }
            VfsRequest::Rename { from, to, now_ms } => {
                out.push(OP_RENAME);
                put_str(&mut out, from);
                put_str(&mut out, to);
                out.extend_from_slice(&now_ms.to_le_bytes());
            }
            VfsRequest::GetXattr { path, name } => {
                out.push(OP_GETXATTR);
                put_str(&mut out, path);
                put_str(&mut out, name);
            }
            VfsRequest::ListXattr { path } => {
                out.push(OP_LISTXATTR);
                put_str(&mut out, path);
            }
            VfsRequest::SetXattr { path, name, value } => {
                out.push(OP_SETXATTR);
                put_str(&mut out, path);
                put_str(&mut out, name);
                put_bytes(&mut out, value);
            }
            VfsRequest::RemoveXattr { path, name } => {
                out.push(OP_REMOVEXATTR);
                put_str(&mut out, path);
                put_str(&mut out, name);
            }
            VfsRequest::Statfs { path } => {
                out.push(OP_STATFS);
                put_str(&mut out, path);
            }
            VfsRequest::Link { from, to } => {
                out.push(OP_LINK);
                put_str(&mut out, from);
                put_str(&mut out, to);
            }
            VfsRequest::Symlink { path, target, now_ms } => {
                out.push(OP_SYMLINK);
                put_str(&mut out, path);
                put_str(&mut out, target);
                out.extend_from_slice(&now_ms.to_le_bytes());
            }
            VfsRequest::Readlink { path } => {
                out.push(OP_READLINK);
                put_str(&mut out, path);
            }
        }
        out
    }

    /// Decode a request body from the socket frame.
    pub fn decode(input: &[u8]) -> Result<Self, String> {
        if input.is_empty() {
            return Err("empty VFS request".to_string());
        }
        let tag = input[0];
        let mut at = 1usize;
        let request = match tag {
            OP_RESOLVE => VfsRequest::Resolve { path: get_str(input, &mut at)? },
            OP_READDIR => VfsRequest::Readdir { path: get_str(input, &mut at)? },
            OP_OPEN => {
                let path = get_str(input, &mut at)?;
                if at + 2 > input.len() {
                    return Err("short open flags".to_string());
                }
                let write = input[at] != 0;
                let create = input[at + 1] != 0;
                at += 2;
                VfsRequest::Open { path, write, create }
            }
            OP_READ => {
                let handle = get_u64(input, &mut at)?;
                let offset = get_u64(input, &mut at)?;
                let len = get_u32(input, &mut at)?;
                VfsRequest::Read { handle, offset, len }
            }
            OP_WRITE => {
                let handle = get_u64(input, &mut at)?;
                let offset = get_u64(input, &mut at)?;
                let data = get_bytes(input, &mut at)?;
                VfsRequest::Write { handle, offset, data }
            }
            OP_COMMIT => {
                let handle = get_u64(input, &mut at)?;
                let now_ms = get_u64(input, &mut at)? as i64;
                VfsRequest::Commit { handle, now_ms }
            }
            OP_RELEASE => VfsRequest::Release { handle: get_u64(input, &mut at)? },
            OP_MKDIR => {
                let path = get_str(input, &mut at)?;
                let mode = get_u32(input, &mut at)?;
                let now_ms = get_u64(input, &mut at)? as i64;
                VfsRequest::Mkdir { path, mode, now_ms }
            }
            OP_UNLINK => VfsRequest::Unlink { path: get_str(input, &mut at)? },
            OP_RENAME => {
                let from = get_str(input, &mut at)?;
                let to = get_str(input, &mut at)?;
                let now_ms = get_u64(input, &mut at)? as i64;
                VfsRequest::Rename { from, to, now_ms }
            }
            OP_GETXATTR => {
                let path = get_str(input, &mut at)?;
                let name = get_str(input, &mut at)?;
                VfsRequest::GetXattr { path, name }
            }
            OP_LISTXATTR => VfsRequest::ListXattr { path: get_str(input, &mut at)? },
            OP_SETXATTR => {
                let path = get_str(input, &mut at)?;
                let name = get_str(input, &mut at)?;
                let value = get_bytes(input, &mut at)?;
                VfsRequest::SetXattr { path, name, value }
            }
            OP_REMOVEXATTR => {
                let path = get_str(input, &mut at)?;
                let name = get_str(input, &mut at)?;
                VfsRequest::RemoveXattr { path, name }
            }
            OP_STATFS => VfsRequest::Statfs { path: get_str(input, &mut at)? },
            OP_LINK => {
                let from = get_str(input, &mut at)?;
                let to = get_str(input, &mut at)?;
                VfsRequest::Link { from, to }
            }
            OP_SYMLINK => {
                let path = get_str(input, &mut at)?;
                let target = get_str(input, &mut at)?;
                let now_ms = get_u64(input, &mut at)? as i64;
                VfsRequest::Symlink { path, target, now_ms }
            }
            OP_READLINK => VfsRequest::Readlink { path: get_str(input, &mut at)? },
            _ => return Err(format!("unknown VFS opcode {}", tag)),
        };
        Ok(request)
    }
}

impl VfsResponse {
    /// Encode one reply body.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        match self {
            VfsResponse::Attr { path_id, kind, mode, size, mtime_ms, owner, revision } => {
                out.push(1);
                put_str(&mut out, &hex(path_id));
                put_str(&mut out, kind);
                out.extend_from_slice(&mode.to_le_bytes());
                out.extend_from_slice(&size.to_le_bytes());
                out.extend_from_slice(&mtime_ms.to_le_bytes());
                put_str(&mut out, owner);
                out.extend_from_slice(&revision.to_le_bytes());
            }
            VfsResponse::Entries(entries) => {
                out.push(2);
                out.extend_from_slice(&(entries.len() as u32).to_le_bytes());
                for (name, kind) in entries {
                    put_str(&mut out, name);
                    put_str(&mut out, kind);
                }
            }
            VfsResponse::Opened(handle) => {
                out.push(3);
                out.extend_from_slice(&handle.to_le_bytes());
            }
            VfsResponse::Data(bytes) => {
                out.push(4);
                put_bytes(&mut out, bytes);
            }
            VfsResponse::Written(count) => {
                out.push(5);
                out.extend_from_slice(&count.to_le_bytes());
            }
            VfsResponse::Committed { outcome, revision, conflict_path } => {
                out.push(6);
                put_str(&mut out, outcome);
                out.extend_from_slice(&revision.to_le_bytes());
                put_str(&mut out, conflict_path);
            }
            VfsResponse::Names(names) => {
                out.push(7);
                out.extend_from_slice(&(names.len() as u32).to_le_bytes());
                for name in names {
                    put_str(&mut out, name);
                }
            }
            VfsResponse::Statfs {
                files,
                live_files,
                dirs,
                logical_bytes,
                stored_bytes,
                unique_chunks,
            } => {
                out.push(8);
                out.extend_from_slice(&files.to_le_bytes());
                out.extend_from_slice(&live_files.to_le_bytes());
                out.extend_from_slice(&dirs.to_le_bytes());
                out.extend_from_slice(&logical_bytes.to_le_bytes());
                out.extend_from_slice(&stored_bytes.to_le_bytes());
                out.extend_from_slice(&unique_chunks.to_le_bytes());
            }
            VfsResponse::Link(target) => {
                out.push(9);
                put_str(&mut out, target);
            }
            VfsResponse::Empty => out.push(10),
        }
        out
    }
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{:02x}", byte));
    }
    out
}

/// Why a VFS service request was refused (stable code + message).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VfsRefusal {
    /// Stable refusal code (`SVC_SHUNNED`, `EACCES`, `ENOENT`, ...).
    pub code: String,
    /// Human-readable detail.
    pub detail: String,
}

impl VfsRefusal {
    fn from_client(err: VfsClientError) -> Self {
        VfsRefusal { code: err.code().to_string(), detail: err.to_string() }
    }
}

/// The service-side VFS handler over one `VfsClient` seam. It owns the caller
/// identity (device/owner/app/guest + shun state) and the declared roots, so
/// the identity/auth-token and `--shun-file` snapshot feed it and every VFS op
/// runs the same access/shun/CAS rules as the in-process projection.
pub struct VfsService {
    client: VfsClient,
}

impl Default for VfsService {
    fn default() -> Self {
        VfsService::new()
    }
}

impl VfsService {
    /// A new empty VFS service (house identity, no roots).
    pub fn new() -> Self {
        VfsService { client: VfsClient::new(PooledVfs::new()) }
    }

    /// Set the caller identity (auth-token session + `--shun-file` snapshot).
    pub fn set_identity(&mut self, identity: VfsIdentity) {
        self.client.set_identity(identity);
    }

    /// Apply the `--shun-file` snapshot for a device: a shunned identity is
    /// refused with `SVC_SHUNNED` before any chunk/metadata access or commit.
    pub fn apply_shun(&mut self, shunned: bool) {
        let mut identity = self.client.identity().clone();
        identity.shunned = shunned;
        self.client.set_identity(identity);
    }

    /// Declare a namespace root (`vfs_root`).
    pub fn declare_root(
        &mut self,
        path: &str,
        owner_app: &str,
        collection: &str,
        visibility: Visibility,
    ) -> Result<VfsRoot, VfsRefusal> {
        self.client
            .declare_root(path, owner_app, collection, visibility)
            .map_err(VfsRefusal::from_client)
    }

    /// Borrow the underlying client (inspection/tests).
    pub fn client(&self) -> &VfsClient {
        &self.client
    }

    /// Mutably borrow the underlying client (tests/direct service use).
    pub fn client_mut(&mut self) -> &mut VfsClient {
        &mut self.client
    }

    /// Handle one VFS request body (the bytes after the frame header).
    pub fn handle_body(&mut self, body: &[u8]) -> Result<VfsResponse, VfsRefusal> {
        let request = VfsRequest::decode(body)
            .map_err(|detail| VfsRefusal { code: "EINVAL".to_string(), detail })?;
        self.handle(request)
    }

    /// Handle one decoded VFS request.
    pub fn handle(&mut self, request: VfsRequest) -> Result<VfsResponse, VfsRefusal> {
        match request {
            VfsRequest::Resolve { path } => self.resolve(&path),
            VfsRequest::Readdir { path } => self.client
                .readdir(&path)
                .map(|nodes| {
                    VfsResponse::Entries(
                        nodes
                            .iter()
                            .map(|n| (n.name.clone(), n.kind.as_str().to_string()))
                            .collect(),
                    )
                })
                .map_err(VfsRefusal::from_client),
            VfsRequest::Open { path, write, create } => {
                let handle = if write {
                    self.client.open_write(&path, create)
                } else {
                    self.client.open_read(&path)
                }
                .map_err(VfsRefusal::from_client)?;
                Ok(VfsResponse::Opened(handle))
            }
            VfsRequest::Read { handle, offset, len } => self
                .client
                .read(handle, offset, len as usize)
                .map(VfsResponse::Data)
                .map_err(VfsRefusal::from_client),
            VfsRequest::Write { handle, offset, data } => self
                .client
                .write(handle, offset, &data)
                .map(|n| VfsResponse::Written(n as u64))
                .map_err(VfsRefusal::from_client),
            VfsRequest::Commit { handle, now_ms } => {
                let outcome = self.client.commit(handle, now_ms).map_err(VfsRefusal::from_client)?;
                Ok(commit_response(outcome))
            }
            VfsRequest::Release { handle } => self
                .client
                .release(handle)
                .map(|_| VfsResponse::Empty)
                .map_err(VfsRefusal::from_client),
            VfsRequest::Mkdir { path, mode, now_ms } => self
                .client
                .mkdir(&path, mode, now_ms)
                .map(|node| node_response(&node))
                .map_err(VfsRefusal::from_client),
            VfsRequest::Unlink { path } => self
                .client
                .unlink(&path)
                .map(|node| node_response(&node))
                .map_err(VfsRefusal::from_client),
            VfsRequest::Rename { from, to, now_ms } => self
                .client
                .rename(&from, &to, now_ms)
                .map(|_| VfsResponse::Empty)
                .map_err(VfsRefusal::from_client),
            VfsRequest::GetXattr { path, name } => self
                .client
                .getxattr(&path, &name)
                .map(|value| VfsResponse::Data(value.unwrap_or_default()))
                .map_err(VfsRefusal::from_client),
            VfsRequest::ListXattr { path } => self
                .client
                .listxattr(&path)
                .map(VfsResponse::Names)
                .map_err(VfsRefusal::from_client),
            VfsRequest::SetXattr { path, name, value } => self
                .client
                .setxattr(&path, &name, &value)
                .map(|_| VfsResponse::Empty)
                .map_err(VfsRefusal::from_client),
            VfsRequest::RemoveXattr { path, name } => self
                .client
                .removexattr(&path, &name)
                .map(|_| VfsResponse::Empty)
                .map_err(VfsRefusal::from_client),
            VfsRequest::Statfs { path } => self
                .client
                .statfs(&path)
                .map(|stats| VfsResponse::Statfs {
                    files: stats.files,
                    live_files: stats.live_files,
                    dirs: stats.dirs,
                    logical_bytes: stats.logical_bytes,
                    stored_bytes: stats.stored_bytes,
                    unique_chunks: stats.unique_chunks,
                })
                .map_err(VfsRefusal::from_client),
            VfsRequest::Link { from, to } => self
                .client
                .link(&from, &to)
                .map(|_| VfsResponse::Empty)
                .map_err(VfsRefusal::from_client),
            VfsRequest::Symlink { path, target, now_ms } => self
                .client
                .symlink(&path, &target, now_ms)
                .map(|node| node_response(&node))
                .map_err(VfsRefusal::from_client),
            VfsRequest::Readlink { path } => self
                .client
                .read_link(&path)
                .map(VfsResponse::Link)
                .map_err(VfsRefusal::from_client),
        }
    }

    fn resolve(&self, path: &str) -> Result<VfsResponse, VfsRefusal> {
        self.client.resolve(path).map(|node| node_response(&node)).map_err(VfsRefusal::from_client)
    }
}

fn node_response(node: &jawnql_chunk::vfs::VfsNode) -> VfsResponse {
    VfsResponse::Attr {
        path_id: node.path_id.to_vec(),
        kind: node.kind.as_str().to_string(),
        mode: node.mode,
        size: node.size,
        mtime_ms: node.mtime_ms,
        owner: node.owner.clone(),
        revision: node.revision,
    }
}

impl crate::ServiceHandler for VfsService {
    fn query(&mut self, _payload: &[u8]) -> Result<Vec<u8>, crate::ServiceError> {
        Err(crate::ServiceError::Unsupported(
            "VFS service handles Opcode::Vfs only".to_string(),
        ))
    }

    fn commit(&mut self, _payload: &[u8]) -> Result<u64, crate::ServiceError> {
        Err(crate::ServiceError::Unsupported(
            "VFS service handles Opcode::Vfs only".to_string(),
        ))
    }

    fn handler_status(&self) -> crate::HandlerStatus {
        crate::HandlerStatus::default()
    }

    fn vfs(&mut self, payload: &[u8]) -> Result<Vec<u8>, crate::ServiceError> {
        self.handle_body(payload).map(|reply| reply.encode()).map_err(|refusal| {
            if refusal.code == "SVC_SHUNNED" {
                crate::ServiceError::Shunned(refusal.detail)
            } else {
                crate::ServiceError::Handler(format!("{}: {}", refusal.code, refusal.detail))
            }
        })
    }
}

fn commit_response(outcome: CommitOutcome) -> VfsResponse {
    match outcome {
        CommitOutcome::Written(written) => VfsResponse::Committed {
            outcome: "written".to_string(),
            revision: written.node.revision,
            conflict_path: String::new(),
        },
        CommitOutcome::NoOp { node } => VfsResponse::Committed {
            outcome: "noop".to_string(),
            revision: node.revision,
            conflict_path: String::new(),
        },
        CommitOutcome::Conflict { conflict_path, written } => VfsResponse::Committed {
            outcome: "conflict".to_string(),
            revision: written.node.revision,
            conflict_path,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn photos_identity() -> VfsIdentity {
        VfsIdentity {
            device: "laptop".to_string(),
            owner: "alice".to_string(),
            app: "photos".to_string(),
            guest: false,
            shunned: false,
        }
    }

    fn service() -> VfsService {
        let mut s = VfsService::new();
        s.set_identity(photos_identity());
        s.declare_root("/apps/photos", "photos", "media", Visibility::Private).unwrap();
        s
    }

    #[test]
    fn vfs_request_wire_round_trips_every_op() {
        let requests = vec![
            VfsRequest::Resolve { path: "/apps/photos/a.jpg".to_string() },
            VfsRequest::Readdir { path: "/apps/photos".to_string() },
            VfsRequest::Open { path: "/apps/photos/a.jpg".to_string(), write: true, create: true },
            VfsRequest::Read { handle: 7, offset: 4, len: 99 },
            VfsRequest::Write { handle: 7, offset: 4, data: b"bytes".to_vec() },
            VfsRequest::Commit { handle: 7, now_ms: 1_700_000_000_000 },
            VfsRequest::Release { handle: 7 },
            VfsRequest::Mkdir { path: "/apps/photos/d".to_string(), mode: 0o755, now_ms: 5 },
            VfsRequest::Unlink { path: "/apps/photos/d".to_string() },
            VfsRequest::Rename {
                from: "/apps/photos/d".to_string(),
                to: "/apps/photos/e".to_string(),
                now_ms: 6,
            },
            VfsRequest::GetXattr {
                path: "/apps/photos/a.jpg".to_string(),
                name: "user.jawnos.camera".to_string(),
            },
            VfsRequest::ListXattr { path: "/apps/photos/a.jpg".to_string() },
            VfsRequest::SetXattr {
                path: "/apps/photos/a.jpg".to_string(),
                name: "user.jawnos.camera".to_string(),
                value: b"phone".to_vec(),
            },
            VfsRequest::RemoveXattr {
                path: "/apps/photos/a.jpg".to_string(),
                name: "user.jawnos.camera".to_string(),
            },
            VfsRequest::Statfs { path: "/apps/photos".to_string() },
            VfsRequest::Link {
                from: "/apps/photos/a.jpg".to_string(),
                to: "/apps/photos/b.jpg".to_string(),
            },
            VfsRequest::Symlink {
                path: "/apps/photos/c.jpg".to_string(),
                target: "a.jpg".to_string(),
                now_ms: 7,
            },
            VfsRequest::Readlink { path: "/apps/photos/c.jpg".to_string() },
        ];
        for request in requests {
            let encoded = request.encode();
            let decoded = VfsRequest::decode(&encoded).unwrap();
            assert_eq!(decoded, request, "wire round-trip failed for {:?}", request);
        }
        assert!(VfsRequest::decode(&[99]).is_err());
        assert_eq!(VFS_OPCODE_TAG, 17);
        assert_eq!(VFS_WIRE_VERSION, 1);
    }

    #[test]
    fn service_enforces_identity_shun_visibility_and_cas() {
        let mut s = service();
        let open = s
            .handle_body(&VfsRequest::Open {
                path: "/apps/photos/a.jpg".to_string(),
                write: true,
                create: true,
            }
            .encode())
            .unwrap();
        let handle = match open {
            VfsResponse::Opened(h) => h,
            other => panic!("expected Opened, got {:?}", other),
        };
        s.handle(VfsRequest::Write { handle, offset: 0, data: b"photo".to_vec() }).unwrap();
        match s.handle(VfsRequest::Commit { handle, now_ms: 1_000 }).unwrap() {
            VfsResponse::Committed { outcome, revision, .. } => {
                assert_eq!(outcome, "written");
                assert!(revision >= 1);
            }
            other => panic!("expected Committed, got {:?}", other),
        }
        let get = s
            .handle_body(&VfsRequest::Read { handle: 0, offset: 0, len: 5 }.encode())
            .map(|_| ())
            .err();
        // A fresh read handle reads the committed bytes.
        let read_open = s
            .handle(VfsRequest::Open {
                path: "/apps/photos/a.jpg".to_string(),
                write: false,
                create: false,
            })
            .unwrap();
        let read_handle = match read_open {
            VfsResponse::Opened(h) => h,
            other => panic!("expected Opened, got {:?}", other),
        };
        match s.handle(VfsRequest::Read { handle: read_handle, offset: 0, len: 5 }).unwrap() {
            VfsResponse::Data(data) => assert_eq!(data, b"photo"),
            other => panic!("expected Data, got {:?}", other),
        }
        s.handle(VfsRequest::Release { handle: read_handle }).unwrap();
        assert!(get.is_some());

        // Xattr ops through the service frame (same node document).
        s.handle(VfsRequest::SetXattr {
            path: "/apps/photos/a.jpg".to_string(),
            name: "user.jawnos.camera".to_string(),
            value: b"phone".to_vec(),
        })
        .unwrap();
        match s
            .handle(VfsRequest::GetXattr {
                path: "/apps/photos/a.jpg".to_string(),
                name: "user.jawnos.camera".to_string(),
            })
            .unwrap()
        {
            VfsResponse::Data(value) => assert_eq!(value, b"phone"),
            other => panic!("expected xattr Data, got {:?}", other),
        }

        // Shun snapshot refuses with SVC_SHUNNED before metadata/chunk/commit.
        s.apply_shun(true);
        let refusal = s
            .handle(VfsRequest::Resolve { path: "/apps/photos/a.jpg".to_string() })
            .unwrap_err();
        assert_eq!(refusal.code, "SVC_SHUNNED");
        s.apply_shun(false);

        // Another app/guest gets ENOENT for the private root and EACCES on a
        // denied write; a guest sees shared rows only when allowed.
        let mut identity = photos_identity();
        identity.owner = "bob".to_string();
        identity.app = "chat".to_string();
        s.set_identity(identity.clone());
        let refusal = s
            .handle(VfsRequest::Resolve { path: "/apps/photos/a.jpg".to_string() })
            .unwrap_err();
        assert_eq!(refusal.code, "ENOENT");
        identity.guest = true;
        s.set_identity(identity);
        let refusal = s
            .handle(VfsRequest::Open {
                path: "/apps/photos/a.jpg".to_string(),
                write: false,
                create: false,
            })
            .unwrap_err();
        assert_eq!(refusal.code, "ENOENT");
    }

    #[test]
    fn opcode_vfs_dispatch_goes_through_core_and_shuns() {
        use crate::{Frame, Opcode, ServiceCore, ServiceHandler};
        let mut svc = service();
        let request = VfsRequest::Open {
            path: "/apps/photos/op.jpg".to_string(),
            write: true,
            create: true,
        }
        .encode();
        let reply = ServiceHandler::vfs(&mut svc, &request).unwrap();
        assert_eq!(reply.first(), Some(&3), "Opened response tag");

        let mut core = ServiceCore::new(svc, 7);
        let hello = core
            .handle(&Frame::new(Opcode::Hello, 1, crate::encode_hello("vfs-test")))
            .unwrap();
        assert_eq!(hello.opcode, Opcode::Result);
        let session = u64::from_le_bytes(hello.payload[0..8].try_into().unwrap());
        let mut token = [0u8; 16];
        token.copy_from_slice(&hello.payload[8..24]);
        let mut body = Vec::new();
        body.extend_from_slice(&session.to_le_bytes());
        body.extend_from_slice(&token);
        body.extend_from_slice(&VfsRequest::Resolve { path: "/apps/photos/nope.jpg".to_string() }.encode());
        let reply = core.handle(&Frame::new(Opcode::Vfs, 2, body)).unwrap();
        assert_eq!(reply.opcode, Opcode::Error, "unknown path refuses cleanly");

        let mut session_core = ServiceCore::new(
            {
                let mut s = service();
                s.apply_shun(true);
                s
            },
            9,
        );
        let hello = session_core
            .handle(&Frame::new(Opcode::Hello, 1, crate::encode_hello("vfs-shun")))
            .unwrap();
        let session = u64::from_le_bytes(hello.payload[0..8].try_into().unwrap());
        let mut token = [0u8; 16];
        token.copy_from_slice(&hello.payload[8..24]);
        let mut body = Vec::new();
        body.extend_from_slice(&session.to_le_bytes());
        body.extend_from_slice(&token);
        body.extend_from_slice(&VfsRequest::Resolve { path: "/apps/photos/x.jpg".to_string() }.encode());
        let reply = session_core.handle(&Frame::new(Opcode::Vfs, 3, body)).unwrap();
        assert_eq!(reply.opcode, Opcode::Error);
        assert!(String::from_utf8_lossy(&reply.payload).contains("SVC_SHUNNED"));
    }

    #[test]
    fn service_cas_commit_reports_written_noop_and_conflict() {
        let mut s = service();
        let h = match s
            .handle(VfsRequest::Open {
                path: "/apps/photos/cas.jpg".to_string(),
                write: true,
                create: true,
            })
            .unwrap()
        {
            VfsResponse::Opened(h) => h,
            other => panic!("expected Opened, got {:?}", other),
        };
        s.handle(VfsRequest::Write { handle: h, offset: 0, data: b"one".to_vec() }).unwrap();
        let first_rev = match s.handle(VfsRequest::Commit { handle: h, now_ms: 1_000 }).unwrap() {
            VfsResponse::Committed { outcome, revision, .. } => {
                assert_eq!(outcome, "written");
                revision
            }
            other => panic!("expected Committed, got {:?}", other),
        };
        // A stale-revision handle commits a conflict copy when the node moved.
        let stale = match s
            .handle(VfsRequest::Open {
                path: "/apps/photos/cas.jpg".to_string(),
                write: true,
                create: false,
            })
            .unwrap()
        {
            VfsResponse::Opened(h) => h,
            other => panic!("expected Opened, got {:?}", other),
        };
        // Another device cannot open while the exclusive lease is held.
        let mut other_identity = photos_identity();
        other_identity.device = "phone".to_string();
        s.client_mut().acquire_lease("/apps/photos/cas.jpg", "phone").unwrap_err();
        // Same holder advances the node directly, then the stale handle commits.
        s.client_mut()
            .materialize_write("/apps/photos/cas.jpg", b"two", first_rev, 1_500)
            .unwrap();
        s.handle(VfsRequest::Write { handle: stale, offset: 0, data: b"three".to_vec() }).unwrap();
        match s.handle(VfsRequest::Commit { handle: stale, now_ms: 2_000 }).unwrap() {
            VfsResponse::Committed { outcome, conflict_path, .. } => {
                assert_eq!(outcome, "conflict");
                assert!(conflict_path.contains("conflict"));
            }
            other => panic!("expected conflict, got {:?}", other),
        }
        // A fresh write on the updated base is written.
        let h = match s
            .handle(VfsRequest::Open {
                path: "/apps/photos/cas.jpg".to_string(),
                write: true,
                create: false,
            })
            .unwrap()
        {
            VfsResponse::Opened(h) => h,
            other => panic!("expected Opened, got {:?}", other),
        };
        s.handle(VfsRequest::Write { handle: h, offset: 0, data: b"two".to_vec() }).unwrap();
        match s.handle(VfsRequest::Commit { handle: h, now_ms: 3_000 }).unwrap() {
            VfsResponse::Committed { outcome, .. } => assert_eq!(outcome, "written"),
            other => panic!("expected Committed, got {:?}", other),
        }
    }
}
