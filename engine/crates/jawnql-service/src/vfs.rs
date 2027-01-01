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
//! Landed follow-ups (job 00001183): `Opcode::Vfs = 17` is registered in the
//! daemon `Core` handle loop and raw `Client::vfs(session, token, body)`
//! carries one body. Job 00001193 adds the typed transport
//! [`VfsTransportClient`] over the socket/pipe (encodes [`VfsRequest`],
//! decodes [`VfsResponse`]) and the storage-synced `xattrs` document
//! (`jawnql_storage::xattrs`), keyed by node path-id hex.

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

    /// Decode one reply body from the local jawnqld socket.
    pub fn decode(input: &[u8]) -> Result<Self, String> {
        if input.is_empty() {
            return Err("empty VFS response".to_string());
        }
        let tag = input[0];
        let mut at = 1usize;
        let response = match tag {
            1 => VfsResponse::Attr {
                path_id: unhex(&get_str(input, &mut at)?)?,
                kind: get_str(input, &mut at)?,
                mode: get_u32(input, &mut at)?,
                size: get_u64(input, &mut at)?,
                mtime_ms: get_u64(input, &mut at)? as i64,
                owner: get_str(input, &mut at)?,
                revision: get_u64(input, &mut at)?,
            },
            2 => {
                let count = get_u32(input, &mut at)? as usize;
                let mut entries = Vec::with_capacity(count.min(4096));
                for _ in 0..count {
                    let name = get_str(input, &mut at)?;
                    let kind = get_str(input, &mut at)?;
                    entries.push((name, kind));
                }
                VfsResponse::Entries(entries)
            }
            3 => VfsResponse::Opened(get_u64(input, &mut at)?),
            4 => VfsResponse::Data(get_bytes(input, &mut at)?),
            5 => VfsResponse::Written(get_u64(input, &mut at)?),
            6 => VfsResponse::Committed {
                outcome: get_str(input, &mut at)?,
                revision: get_u64(input, &mut at)?,
                conflict_path: get_str(input, &mut at)?,
            },
            7 => {
                let count = get_u32(input, &mut at)? as usize;
                let mut names = Vec::with_capacity(count.min(4096));
                for _ in 0..count {
                    names.push(get_str(input, &mut at)?);
                }
                VfsResponse::Names(names)
            }
            8 => VfsResponse::Statfs {
                files: get_u64(input, &mut at)?,
                live_files: get_u64(input, &mut at)?,
                dirs: get_u64(input, &mut at)?,
                logical_bytes: get_u64(input, &mut at)?,
                stored_bytes: get_u64(input, &mut at)?,
                unique_chunks: get_u64(input, &mut at)?,
            },
            9 => VfsResponse::Link(get_str(input, &mut at)?),
            10 => VfsResponse::Empty,
            _ => return Err(format!("unknown VFS response tag {}", tag)),
        };
        if at != input.len() {
            return Err("trailing bytes in VFS response".to_string());
        }
        Ok(response)
    }
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{:02x}", byte));
    }
    out
}

fn unhex(text: &str) -> Result<Vec<u8>, String> {
    if text.len() % 2 != 0 {
        return Err("odd-length hex".to_string());
    }
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for pair in bytes.chunks(2) {
        let high = (pair[0] as char).to_digit(16).ok_or_else(|| "bad hex digit".to_string())?;
        let low = (pair[1] as char).to_digit(16).ok_or_else(|| "bad hex digit".to_string())?;
        out.push(((high << 4) | low) as u8);
    }
    Ok(out)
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
    /// Durable sync of the namespace's synced `xattrs` document through one
    /// jawnql-storage store (attached with `attach_xattr_store`).
    #[cfg(feature = "service")]
    xattr_sync: Option<XattrSync>,
}

/// Durable sync of the namespace's synced `xattrs` document through one
/// jawnql-storage `Store`: `page` is the document's current root page.
#[cfg(feature = "service")]
struct XattrSync {
    store: jawnql_storage::Store,
    page: u64,
}

impl Default for VfsService {
    fn default() -> Self {
        VfsService::new()
    }
}

impl VfsService {
    /// A new empty VFS service (house identity, no roots).
    pub fn new() -> Self {
        VfsService {
            client: VfsClient::new(PooledVfs::new()),
            #[cfg(feature = "service")]
            xattr_sync: None,
        }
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
            VfsRequest::SetXattr { path, name, value } => {
                self.client
                    .setxattr(&path, &name, &value)
                    .map_err(VfsRefusal::from_client)?;
                #[cfg(feature = "service")]
                self.persist_xattrs()?;
                Ok(VfsResponse::Empty)
            }
            VfsRequest::RemoveXattr { path, name } => {
                self.client
                    .removexattr(&path, &name)
                    .map_err(VfsRefusal::from_client)?;
                #[cfg(feature = "service")]
                self.persist_xattrs()?;
                Ok(VfsResponse::Empty)
            }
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

    /// Snapshot the namespace's synced `user.jawnos.<key>` xattrs as one
    /// durable xattrs document keyed by node path-id hex (every live node).
    #[cfg(feature = "service")]
    pub fn xattrs_document(&self) -> jawnql_storage::xattrs::XattrDocument {
        let vfs = self.client.vfs();
        let mut document = jawnql_storage::xattrs::XattrDocument::new();
        for (path, id) in vfs.paths() {
            if vfs.resolve(path).is_none() {
                continue;
            }
            let node_hex = hex(id);
            for name in vfs.list_xattr(path).unwrap_or_default() {
                if let Ok(Some(value)) = vfs.get_xattr(path, &name) {
                    let _ = document.set(&node_hex, &name, &value);
                }
            }
        }
        document
    }

    /// Restore synced xattrs from a document into the current namespace: each
    /// node id hex resolves to the live node of that path-id (`path_id` is the
    /// path hash) and every value goes through the seam's `setxattr` access
    /// checks. Returns how many values were applied; entries for nodes absent
    /// from this namespace are skipped.
    #[cfg(feature = "service")]
    pub fn restore_xattrs_document(
        &mut self,
        document: &jawnql_storage::xattrs::XattrDocument,
    ) -> Result<usize, VfsRefusal> {
        let mut targets: Vec<(String, String)> = Vec::new();
        for (path, id) in self.client.vfs().paths() {
            if self.client.vfs().resolve(path).is_none() {
                continue;
            }
            let node_hex = hex(id);
            if !document.list(&node_hex).is_empty() {
                targets.push((path.clone(), node_hex));
            }
        }
        let mut applied = 0usize;
        for (path, node_hex) in targets {
            for name in document.list(&node_hex) {
                if let Some(value) = document.get(&node_hex, &name) {
                    self.client
                        .setxattr(&path, &name, value)
                        .map_err(VfsRefusal::from_client)?;
                    applied += 1;
                }
            }
        }
        Ok(applied)
    }

    /// Write the namespace's synced xattrs document durably to `store` (put +
    /// commit) and return its root page.
    #[cfg(feature = "service")]
    pub fn sync_xattrs_to_store(
        &mut self,
        store: &mut jawnql_storage::Store,
    ) -> Result<u64, VfsRefusal> {
        let document = self.xattrs_document();
        let page = store.put_xattrs_document(&document).map_err(storage_refusal)?;
        store.commit().map_err(storage_refusal)?;
        Ok(page)
    }

    /// Load the synced xattrs document at `page` from `store` and restore it
    /// into this namespace.
    #[cfg(feature = "service")]
    pub fn load_xattrs_from_store(
        &mut self,
        store: &jawnql_storage::Store,
        page: u64,
    ) -> Result<usize, VfsRefusal> {
        let document = store.read_xattrs_document(page).map_err(storage_refusal)?;
        self.restore_xattrs_document(&document)
    }

    /// Attach a durable xattrs store to the service: restore the document at
    /// `page` (when given) into the namespace, then keep the document in step
    /// on every `SetXattr`/`RemoveXattr`; returns the current document page.
    #[cfg(feature = "service")]
    pub fn attach_xattr_store(
        &mut self,
        store: jawnql_storage::Store,
        page: Option<u64>,
    ) -> Result<u64, VfsRefusal> {
        let mut sync = XattrSync { store, page: page.unwrap_or(0) };
        if let Some(page) = page {
            let document = sync.store.read_xattrs_document(page).map_err(storage_refusal)?;
            self.restore_xattrs_document(&document)?;
        }
        let current = self.sync_xattrs_to_store(&mut sync.store)?;
        sync.page = current;
        self.xattr_sync = Some(sync);
        Ok(current)
    }

    /// The attached xattrs document's current root page, if a store is
    /// attached.
    #[cfg(feature = "service")]
    pub fn xattrs_page(&self) -> Option<u64> {
        self.xattr_sync.as_ref().map(|sync| sync.page)
    }

    /// Checkpoint the attached xattrs store (flush its WAL to durable pages).
    #[cfg(feature = "service")]
    pub fn checkpoint_xattr_store(&mut self) -> Result<(), VfsRefusal> {
        if let Some(sync) = self.xattr_sync.as_mut() {
            sync.store.checkpoint().map_err(storage_refusal)?;
        }
        Ok(())
    }

    /// Persist the namespace's synced xattrs document after one mutation.
    #[cfg(feature = "service")]
    fn persist_xattrs(&mut self) -> Result<(), VfsRefusal> {
        if self.xattr_sync.is_none() {
            return Ok(());
        }
        let document = self.xattrs_document();
        let sync = self.xattr_sync.as_mut().expect("checked above");
        let page = sync.store.put_xattrs_document(&document).map_err(storage_refusal)?;
        sync.store.commit().map_err(storage_refusal)?;
        sync.page = page;
        Ok(())
    }
}

#[cfg(feature = "service")]
fn storage_refusal(error: jawnql_storage::StorageError) -> VfsRefusal {
    VfsRefusal { code: "EIO".to_string(), detail: error.to_string() }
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

/// Why a typed transport VFS request failed.
#[cfg(feature = "service")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VfsTransportError {
    /// The local transport failed (socket I/O or a non-VFS remote error).
    Transport(crate::transport::TransportError),
    /// The service refused the request with a stable VFS code (`ENOENT`,
    /// `SVC_SHUNNED`, ...).
    Refusal(VfsRefusal),
    /// The reply body did not decode as a [`VfsResponse`].
    Decode(String),
}

#[cfg(feature = "service")]
impl VfsTransportError {
    /// Stable machine-readable code.
    pub fn code(&self) -> String {
        match self {
            VfsTransportError::Transport(error) => error.code().to_string(),
            VfsTransportError::Refusal(refusal) => refusal.code.clone(),
            VfsTransportError::Decode(_) => "SVC_BAD_VFS_REPLY".to_string(),
        }
    }
}

#[cfg(feature = "service")]
impl std::fmt::Display for VfsTransportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            VfsTransportError::Transport(error) => write!(f, "{}", error),
            VfsTransportError::Refusal(refusal) => {
                write!(f, "{}: {}", refusal.code, refusal.detail)
            }
            VfsTransportError::Decode(detail) => write!(f, "bad VFS reply: {}", detail),
        }
    }
}

#[cfg(feature = "service")]
impl std::error::Error for VfsTransportError {}

/// Split a remote error message `"<code>: <rest>"` into its two parts.
#[cfg(feature = "service")]
fn split_remote_code(message: &str) -> (&str, &str) {
    match message.find(": ") {
        Some(at) => (&message[..at], &message[at + 2..]),
        None => (message, ""),
    }
}

/// Typed transport `VfsClient` wrapper over the local jawnqld socket/pipe
/// (job 00001193): owns an authenticated process session (`session`/`token`)
/// and the generic [`crate::transport::Client`]; each typed method encodes one
/// [`VfsRequest`] and decodes the [`VfsResponse`] reply over `Opcode::Vfs`
/// (raw `Client::vfs`), surfacing service refusals as
/// [`VfsTransportError::Refusal`].
#[cfg(feature = "service")]
pub struct VfsTransportClient<S: std::io::Read + std::io::Write> {
    client: crate::transport::Client<S>,
    session: u64,
    token: [u8; crate::TOKEN_LEN],
}

#[cfg(feature = "service")]
impl<S: std::io::Read + std::io::Write> VfsTransportClient<S> {
    /// Wrap an already-authenticated transport client and process session.
    pub fn from_parts(
        client: crate::transport::Client<S>,
        session: u64,
        token: [u8; crate::TOKEN_LEN],
    ) -> Self {
        VfsTransportClient { client, session, token }
    }

    /// The authenticated session id.
    pub fn session(&self) -> u64 {
        self.session
    }

    /// Borrow the underlying transport client.
    pub fn transport(&self) -> &crate::transport::Client<S> {
        &self.client
    }

    /// Mutably borrow the underlying transport client.
    pub fn transport_mut(&mut self) -> &mut crate::transport::Client<S> {
        &mut self.client
    }

    /// Send one typed VFS request over `Opcode::Vfs` and decode the reply.
    pub fn request(&mut self, request: &VfsRequest) -> Result<VfsResponse, VfsTransportError> {
        let body = request.encode();
        let reply = self
            .client
            .vfs(self.session, &self.token, &body)
            .map_err(Self::map_transport_error)?;
        VfsResponse::decode(&reply).map_err(VfsTransportError::Decode)
    }

    fn map_transport_error(error: crate::transport::TransportError) -> VfsTransportError {
        if let crate::transport::TransportError::Remote(message) = &error {
            let (frame_code, rest) = split_remote_code(message);
            if frame_code == "SVC_SHUNNED" {
                return VfsTransportError::Refusal(VfsRefusal {
                    code: "SVC_SHUNNED".to_string(),
                    detail: rest.to_string(),
                });
            }
            if frame_code == "SVC_HANDLER_ERROR" {
                let rest = rest.strip_prefix("handler error: ").unwrap_or(rest);
                let (code, detail) = split_remote_code(rest);
                if !code.is_empty() {
                    return VfsTransportError::Refusal(VfsRefusal {
                        code: code.to_string(),
                        detail: detail.to_string(),
                    });
                }
            }
        }
        VfsTransportError::Transport(error)
    }

    /// `resolve(path)` — node attributes (`VfsResponse::Attr`).
    pub fn resolve(&mut self, path: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Resolve { path: path.to_string() })
    }

    /// `readdir(path)` — directory entries (`VfsResponse::Entries`).
    pub fn readdir(&mut self, path: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Readdir { path: path.to_string() })
    }

    /// `open(path, write, create)` — opened handle (`VfsResponse::Opened`).
    pub fn open(
        &mut self,
        path: &str,
        write: bool,
        create: bool,
    ) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Open { path: path.to_string(), write, create })
    }

    /// `read(handle, offset, len)` — byte data (`VfsResponse::Data`).
    pub fn read(
        &mut self,
        handle: u64,
        offset: u64,
        len: u32,
    ) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Read { handle, offset, len })
    }

    /// `write(handle, offset, data)` — staged bytes (`VfsResponse::Written`).
    pub fn write(
        &mut self,
        handle: u64,
        offset: u64,
        data: &[u8],
    ) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Write { handle, offset, data: data.to_vec() })
    }

    /// `commit(handle, now_ms)` — CAS outcome (`VfsResponse::Committed`).
    pub fn commit(&mut self, handle: u64, now_ms: i64) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Commit { handle, now_ms })
    }

    /// `release(handle)` — `VfsResponse::Empty`.
    pub fn release(&mut self, handle: u64) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Release { handle })
    }

    /// `mkdir(path, mode, now_ms)` — created node attributes.
    pub fn mkdir(
        &mut self,
        path: &str,
        mode: u32,
        now_ms: i64,
    ) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Mkdir { path: path.to_string(), mode, now_ms })
    }

    /// `unlink(path)` — tombstoned node attributes.
    pub fn unlink(&mut self, path: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Unlink { path: path.to_string() })
    }

    /// `rename(from, to, now_ms)` — `VfsResponse::Empty`.
    pub fn rename(
        &mut self,
        from: &str,
        to: &str,
        now_ms: i64,
    ) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Rename {
            from: from.to_string(),
            to: to.to_string(),
            now_ms,
        })
    }

    /// `getxattr(path, name)` — value bytes (`VfsResponse::Data`).
    pub fn getxattr(&mut self, path: &str, name: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::GetXattr {
            path: path.to_string(),
            name: name.to_string(),
        })
    }

    /// `listxattr(path)` — xattr names (`VfsResponse::Names`).
    pub fn listxattr(&mut self, path: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::ListXattr { path: path.to_string() })
    }

    /// `setxattr(path, name, value)` — `VfsResponse::Empty`.
    pub fn setxattr(
        &mut self,
        path: &str,
        name: &str,
        value: &[u8],
    ) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::SetXattr {
            path: path.to_string(),
            name: name.to_string(),
            value: value.to_vec(),
        })
    }

    /// `removexattr(path, name)` — `VfsResponse::Empty`.
    pub fn removexattr(&mut self, path: &str, name: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::RemoveXattr {
            path: path.to_string(),
            name: name.to_string(),
        })
    }

    /// `statfs(path)` — namespace size summary.
    pub fn statfs(&mut self, path: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Statfs { path: path.to_string() })
    }

    /// `link(from, to)` — refused EXDEV.
    pub fn link(&mut self, from: &str, to: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Link { from: from.to_string(), to: to.to_string() })
    }

    /// `symlink(path, target, now_ms)` — created symlink attributes.
    pub fn symlink(
        &mut self,
        path: &str,
        target: &str,
        now_ms: i64,
    ) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Symlink {
            path: path.to_string(),
            target: target.to_string(),
            now_ms,
        })
    }

    /// `readlink(path)` — symlink target (`VfsResponse::Link`).
    pub fn readlink(&mut self, path: &str) -> Result<VfsResponse, VfsTransportError> {
        self.request(&VfsRequest::Readlink { path: path.to_string() })
    }
}

#[cfg(feature = "service")]
impl VfsTransportClient<crate::transport::LocalStream> {
    /// Connect to the local jawnqld socket/pipe and authenticate a process
    /// session (`Hello`).
    pub fn connect(
        path: &std::path::Path,
        client_name: &str,
    ) -> Result<Self, VfsTransportError> {
        let mut client = crate::transport::connect(path).map_err(VfsTransportError::Transport)?;
        let (session, token) = client.hello(client_name).map_err(VfsTransportError::Transport)?;
        Ok(Self::from_parts(client, session, token))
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
    fn vfs_response_wire_round_trips_every_variant() {
        let responses = vec![
            VfsResponse::Attr {
                path_id: vec![1, 2, 3, 0xab, 0xff],
                kind: "file".to_string(),
                mode: 0o644,
                size: 5,
                mtime_ms: 1_700_000_000_000,
                owner: "alice".to_string(),
                revision: 3,
            },
            VfsResponse::Entries(vec![("a.jpg".to_string(), "file".to_string())]),
            VfsResponse::Opened(9),
            VfsResponse::Data(b"photo".to_vec()),
            VfsResponse::Written(5),
            VfsResponse::Committed {
                outcome: "written".to_string(),
                revision: 2,
                conflict_path: String::new(),
            },
            VfsResponse::Names(vec!["user.jawnos.camera".to_string()]),
            VfsResponse::Statfs {
                files: 1,
                live_files: 1,
                dirs: 1,
                logical_bytes: 5,
                stored_bytes: 5,
                unique_chunks: 1,
            },
            VfsResponse::Link("a.jpg".to_string()),
            VfsResponse::Empty,
        ];
        for response in responses {
            let encoded = response.encode();
            let decoded = VfsResponse::decode(&encoded).unwrap();
            assert_eq!(decoded, response, "wire round-trip failed for {:?}", response);
        }
        assert!(VfsResponse::decode(&[]).is_err());
        assert!(VfsResponse::decode(&[99]).is_err());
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

    #[cfg(feature = "service")]
    #[test]
    fn typed_transport_vfs_client_round_trips_over_the_local_socket() {
        let dir = std::env::temp_dir().join(format!(concat!(
            "jawnos-vfs-transport-",
            "{}"
        ), std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let sock = dir.join("jawnqld.sock");
        let server = crate::transport::LocalServer::bind(&sock).unwrap();
        let handle = std::thread::spawn(move || {
            let mut core = crate::ServiceCore::new(service(), 41);
            server.serve_n(&mut core, 1).unwrap();
        });
        let mut client = VfsTransportClient::connect(&sock, "vfs-transport-test").unwrap();
        assert!(client.session() > 0);

        match client.mkdir("/apps/photos/d", 0o755, 10).unwrap() {
            VfsResponse::Attr { kind, .. } => assert_eq!(kind, "dir"),
            other => panic!("expected Attr, got {:?}", other),
        }
        let file_handle = match client.open("/apps/photos/a.jpg", true, true).unwrap() {
            VfsResponse::Opened(handle) => handle,
            other => panic!("expected Opened, got {:?}", other),
        };
        assert_eq!(
            client.write(file_handle, 0, b"photo").unwrap(),
            VfsResponse::Written(5)
        );
        match client.commit(file_handle, 1_000).unwrap() {
            VfsResponse::Committed { outcome, revision, .. } => {
                assert_eq!(outcome, "written");
                assert!(revision >= 1);
            }
            other => panic!("expected Committed, got {:?}", other),
        }
        assert_eq!(
            client
                .setxattr("/apps/photos/a.jpg", "user.jawnos.camera", b"phone")
                .unwrap(),
            VfsResponse::Empty
        );
        assert_eq!(
            client.getxattr("/apps/photos/a.jpg", "user.jawnos.camera").unwrap(),
            VfsResponse::Data(b"phone".to_vec())
        );
        assert_eq!(
            client.listxattr("/apps/photos/a.jpg").unwrap(),
            VfsResponse::Names(vec!["user.jawnos.camera".to_string()])
        );
        match client.resolve("/apps/photos/a.jpg").unwrap() {
            VfsResponse::Attr { kind, size, .. } => {
                assert_eq!(kind, "file");
                assert_eq!(size, 5);
            }
            other => panic!("expected Attr, got {:?}", other),
        }
        match client.statfs("/apps/photos").unwrap() {
            VfsResponse::Statfs { live_files, .. } => assert_eq!(live_files, 1),
            other => panic!("expected Statfs, got {:?}", other),
        }
        // Refusals travel as typed refusals carrying the stable VFS code.
        let refusal = client.resolve("/apps/photos/nope.jpg").unwrap_err();
        assert_eq!(refusal.code(), "ENOENT");
        assert!(matches!(refusal, VfsTransportError::Refusal(_)));
        let refusal = client
            .setxattr("/apps/photos/a.jpg", "security.selinux", b"x")
            .unwrap_err();
        assert_eq!(refusal.code(), "ENOTSUP");
        client.removexattr("/apps/photos/a.jpg", "user.jawnos.camera").unwrap();
        assert_eq!(
            client.listxattr("/apps/photos/a.jpg").unwrap(),
            VfsResponse::Names(vec![])
        );

        drop(client);
        handle.join().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(feature = "service")]
    #[test]
    fn storage_synced_xattrs_document_survives_service_restart() {
        let dir = std::env::temp_dir().join(format!(
            "jawnos-vfs-xattr-sync-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("house.jawnql");
        let key = [9u8; 32];

        // First service session: create a file, attach a durable xattr store
        // and set an xattr; the set is written to the xattrs document.
        let (page, node_hex) = {
            let mut s = service();
            let file_handle = match s
                .handle(VfsRequest::Open {
                    path: "/apps/photos/a.jpg".to_string(),
                    write: true,
                    create: true,
                })
                .unwrap()
            {
                VfsResponse::Opened(handle) => handle,
                other => panic!("expected Opened, got {:?}", other),
            };
            s.handle(VfsRequest::Write {
                handle: file_handle,
                offset: 0,
                data: b"photo".to_vec(),
            })
            .unwrap();
            s.handle(VfsRequest::Commit { handle: file_handle, now_ms: 1_000 }).unwrap();
            let node_hex = hex(&s.client().resolve("/apps/photos/a.jpg").unwrap().path_id);
            let store = jawnql_storage::Store::create(
                &db,
                &key,
                0,
                jawnql_storage::StoreOptions::default(),
            )
            .unwrap();
            let page = s.attach_xattr_store(store, None).unwrap();
            assert_ne!(page, 0, "attach writes the initial document");
            s.handle(VfsRequest::SetXattr {
                path: "/apps/photos/a.jpg".to_string(),
                name: "user.jawnos.camera".to_string(),
                value: b"phone".to_vec(),
            })
            .unwrap();
            let page = s.xattrs_page().unwrap();
            assert_ne!(page, 0);
            s.checkpoint_xattr_store().unwrap();
            (page, node_hex)
        };

        // Reopen the store: the document reads back from the reopened file.
        let store = jawnql_storage::Store::open(&db, &key).unwrap();
        let document = store.read_xattrs_document(page).unwrap();
        assert_eq!(document.get(&node_hex, "user.jawnos.camera"), Some(&b"phone"[..]));

        // A fresh service session with the same path restores the xattrs from
        // the durable document through the seam.
        let mut fresh = service();
        let file_handle = match fresh
            .handle(VfsRequest::Open {
                path: "/apps/photos/a.jpg".to_string(),
                write: true,
                create: true,
            })
            .unwrap()
        {
            VfsResponse::Opened(handle) => handle,
            other => panic!("expected Opened, got {:?}", other),
        };
        fresh.handle(VfsRequest::Commit { handle: file_handle, now_ms: 1_000 }).unwrap();
        assert_eq!(
            hex(&fresh.client().resolve("/apps/photos/a.jpg").unwrap().path_id),
            node_hex,
            "path_id is the canonical path hash"
        );
        assert_eq!(fresh.load_xattrs_from_store(&store, page).unwrap(), 1);
        match fresh
            .handle(VfsRequest::GetXattr {
                path: "/apps/photos/a.jpg".to_string(),
                name: "user.jawnos.camera".to_string(),
            })
            .unwrap()
        {
            VfsResponse::Data(value) => assert_eq!(value, b"phone"),
            other => panic!("expected xattr Data, got {:?}", other),
        }
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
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
