//! Pooled VFS phase 3: Linux FUSE 3 low-level projection adapter
//! (feature `fuse`, decision 25 / phase-3 prep design job 00001139).
//!
//! This is the dependency-free low-level request dispatcher a `jawnos-vfsd`
//! session talks to: every FUSE operation (lookup, getattr, readdir, open,
//! read, write, create, commit, release, mkdir, unlink, rename, xattrs,
//! statfs, symlink, readlink, link) is translated to one [`VfsClient`] seam
//! call and its reply, with POSIX errno mapping (hardlinks `EXDEV`, other
//! xattr namespaces `ENOTSUP`, hidden/private/sealed `ENOENT`, denied writes
//! `EACCES`, a shunned identity refused). Materialize-on-read + commit-on-write
//! with an exclusive lease stays the universal fallback behind the same seam.
//!
//! The crate can be built without the `fuse` feature (default build stays
//! dependency-free); the session ring loop (`FuseSession`) reads one raw
//! `fuse_in_header` request per `/dev/fuse` read, decodes it to a [`FuseOp`],
//! dispatches through the seam and writes the encoded reply, and the rootless
//! mount helper checks `/dev/fuse` and `fusermount3`, mounts through the
//! setuid `fusermount3` helper (`_FUSE_COMMFD` fd handover) and binds `/local`
//! as a pass-through. [`InProcessRing`] runs the same loop in-process where
//! `/dev/fuse` is absent (tests on a build host).
#![cfg(feature = "fuse")]

use crate::vfs::VfsNode;
use crate::vfs_client::{StatFs, VfsClient, VfsClientError};
use std::path::Path;

/// POSIX errno: no such file or directory.
pub const ENOENT: i32 = 2;
/// POSIX errno: I/O error.
pub const EIO: i32 = 5;
/// POSIX errno: bad file descriptor/handle.
pub const EBADF: i32 = 9;
/// POSIX errno: permission denied.
pub const EACCES: i32 = 13;
/// POSIX errno: resource busy (lease held).
pub const EBUSY: i32 = 16;
/// POSIX errno: file exists (rename/CAS conflict).
pub const EEXIST: i32 = 17;
/// POSIX errno: invalid cross-device link (hardlink refusal).
pub const EXDEV: i32 = 18;
/// POSIX errno: invalid argument.
pub const EINVAL: i32 = 22;
/// POSIX errno: operation not supported.
pub const ENOTSUP: i32 = 95;

/// One node's attribute reply (`getattr`/`lookup`/`open`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FuseAttr {
    /// Path key (`vfs_node.path_id`).
    pub path_id: [u8; 16],
    /// `file`, `dir` or `symlink`.
    pub kind: &'static str,
    /// POSIX mode bits (including the executable bit).
    pub mode: u32,
    /// Plaintext size in bytes.
    pub size: u64,
    /// Modification time in epoch milliseconds.
    pub mtime_ms: i64,
    /// House owner identity.
    pub owner: String,
    /// Namespace revision (CAS base for commits).
    pub revision: u64,
}

impl From<&VfsNode> for FuseAttr {
    fn from(node: &VfsNode) -> Self {
        FuseAttr {
            path_id: node.path_id,
            kind: node.kind.as_str(),
            mode: node.mode,
            size: node.size,
            mtime_ms: node.mtime_ms,
            owner: node.owner.clone(),
            revision: node.revision,
        }
    }
}

/// One readdir entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FuseDirEntry {
    /// Entry name within the directory.
    pub name: String,
    /// Entry attributes.
    pub attr: FuseAttr,
}

/// Size summary for `statfs`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FuseStatfs {
    /// Live nodes.
    pub files: u64,
    /// Live files.
    pub live_files: u64,
    /// Live directories.
    pub dirs: u64,
    /// Logical bytes.
    pub logical_bytes: u64,
    /// Stored bytes.
    pub stored_bytes: u64,
    /// Distinct chunks.
    pub unique_chunks: u64,
}

impl From<StatFs> for FuseStatfs {
    fn from(stats: StatFs) -> Self {
        FuseStatfs {
            files: stats.files,
            live_files: stats.live_files,
            dirs: stats.dirs,
            logical_bytes: stats.logical_bytes,
            stored_bytes: stats.stored_bytes,
            unique_chunks: stats.unique_chunks,
        }
    }
}

/// One low-level FUSE request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FuseOp {
    /// Resolve a path (hidden nodes are `ENOENT`).
    Lookup { path: String },
    /// Read one node's attributes.
    Getattr { path: String },
    /// List a directory.
    Readdir { path: String },
    /// Open an existing file for read or write.
    Open { path: String, write: bool },
    /// Read a byte range from an open read handle.
    Read { handle: u64, offset: u64, len: usize },
    /// Stage bytes on an open write handle.
    Write { handle: u64, offset: u64, data: Vec<u8> },
    /// Create a file and open it for writing.
    Create { path: String, mode: u32, now_ms: i64 },
    /// Commit a staged write (CAS) and close the handle.
    Commit { handle: u64, now_ms: i64 },
    /// Close a handle (discarding an uncommitted staging write).
    Release { handle: u64 },
    /// Create a directory.
    Mkdir { path: String, mode: u32, now_ms: i64 },
    /// Unlink (tombstone) a file/symlink.
    Unlink { path: String },
    /// Rename/move a node.
    Rename { from: String, to: String, now_ms: i64 },
    /// Get one `user.jawnos.<key>` xattr.
    Getxattr { path: String, name: String },
    /// List `user.jawnos.<key>` xattr names.
    Listxattr { path: String },
    /// Set one `user.jawnos.<key>` xattr.
    Setxattr { path: String, name: String, value: Vec<u8> },
    /// Remove one `user.jawnos.<key>` xattr.
    Removexattr { path: String, name: String },
    /// Namespace size summary.
    Statfs { path: String },
    /// Hardlink request (always refused `EXDEV` in phase 3).
    Link { from: String, to: String },
    /// Create a symlink whose target stays inside the namespace.
    Symlink { path: String, target: String, now_ms: i64 },
    /// Read a symlink's target.
    Readlink { path: String },
}

/// One low-level FUSE reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FuseReply {
    /// Node attributes.
    Attr(FuseAttr),
    /// Directory entries.
    Entries(Vec<FuseDirEntry>),
    /// An opened handle and its initial attributes.
    Opened(u64, FuseAttr),
    /// Byte data (possibly empty at EOF).
    Data(Vec<u8>),
    /// Bytes staged by a write.
    Written(usize),
    /// Success with no payload.
    Empty,
    /// Namespace size summary.
    Statfs(FuseStatfs),
    /// Symlink target text.
    Link(String),
}

/// The low-level FUSE dispatcher over one [`VfsClient`] seam.
pub struct FuseDispatcher {
    /// The projection seam every request is translated to.
    pub client: VfsClient,
}

impl FuseDispatcher {
    /// Wrap a client seam.
    pub fn new(client: VfsClient) -> Self {
        FuseDispatcher { client }
    }

    fn err(err: VfsClientError) -> i32 {
        match err {
            VfsClientError::NotFound(_) => ENOENT,
            VfsClientError::AccessDenied(_) => EACCES,
            VfsClientError::Shunned(_) => EACCES,
            VfsClientError::NotSupported(_) => ENOTSUP,
            VfsClientError::CrossDevice(_) => EXDEV,
            VfsClientError::LeaseHeld(_) => EBUSY,
            VfsClientError::Conflict(_) => EEXIST,
            VfsClientError::InvalidPath(_) => EINVAL,
            VfsClientError::BadHandle(_) => EBADF,
            VfsClientError::Io(_) => EIO,
        }
    }

    /// Translate one low-level FUSE op to a seam call.
    pub fn dispatch(&mut self, op: FuseOp) -> Result<FuseReply, i32> {
        match op {
            FuseOp::Lookup { path } => self
                .client
                .resolve(&path)
                .map(|node| FuseReply::Attr(FuseAttr::from(&node)))
                .map_err(Self::err),
            FuseOp::Getattr { path } => self
                .client
                .resolve(&path)
                .map(|node| FuseReply::Attr(FuseAttr::from(&node)))
                .map_err(Self::err),
            FuseOp::Readdir { path } => self
                .client
                .readdir(&path)
                .map(|nodes| {
                    FuseReply::Entries(
                        nodes
                            .iter()
                            .map(|node| FuseDirEntry {
                                name: node.name.clone(),
                                attr: FuseAttr::from(node),
                            })
                            .collect(),
                    )
                })
                .map_err(Self::err),
            FuseOp::Open { path, write } => {
                if write {
                    let handle = self.client.open_write(&path, false).map_err(Self::err)?;
                    let node = self.client.resolve(&path).map_err(Self::err)?;
                    Ok(FuseReply::Opened(handle, FuseAttr::from(&node)))
                } else {
                    let handle = self.client.open_read(&path).map_err(Self::err)?;
                    let node = self.client.resolve(&path).map_err(Self::err)?;
                    Ok(FuseReply::Opened(handle, FuseAttr::from(&node)))
                }
            }
            FuseOp::Read { handle, offset, len } => self
                .client
                .read(handle, offset, len)
                .map(FuseReply::Data)
                .map_err(Self::err),
            FuseOp::Write { handle, offset, data } => self
                .client
                .write(handle, offset, &data)
                .map(FuseReply::Written)
                .map_err(Self::err),
            FuseOp::Create { path, mode, now_ms } => {
                let handle = self.client.open_write(&path, true).map_err(Self::err)?;
                let node = self.client.resolve(&path);
                let attr = match node {
                    Ok(node) => FuseAttr {
                        mode: if mode != 0 { mode } else { node.mode },
                        ..FuseAttr::from(&node)
                    },
                    Err(_) => FuseAttr {
                        path_id: crate::vfs::path_id(&path),
                        kind: "file",
                        mode: if mode != 0 { mode } else { 0o644 },
                        size: 0,
                        mtime_ms: now_ms,
                        owner: self.client.identity().owner.clone(),
                        revision: 0,
                    },
                };
                Ok(FuseReply::Opened(handle, attr))
            }
            FuseOp::Commit { handle, now_ms } => {
                self.client.commit(handle, now_ms).map(|_| FuseReply::Empty).map_err(Self::err)
            }
            FuseOp::Release { handle } => {
                self.client.release(handle).map(|_| FuseReply::Empty).map_err(Self::err)
            }
            FuseOp::Mkdir { path, mode, now_ms } => self
                .client
                .mkdir(&path, mode, now_ms)
                .map(|node| FuseReply::Attr(FuseAttr::from(&node)))
                .map_err(Self::err),
            FuseOp::Unlink { path } => self
                .client
                .unlink(&path)
                .map(|node| FuseReply::Attr(FuseAttr::from(&node)))
                .map_err(Self::err),
            FuseOp::Rename { from, to, now_ms } => self
                .client
                .rename(&from, &to, now_ms)
                .map(|_| FuseReply::Empty)
                .map_err(Self::err),
            FuseOp::Getxattr { path, name } => self
                .client
                .getxattr(&path, &name)
                .map(|value| FuseReply::Data(value.unwrap_or_default()))
                .map_err(Self::err),
            FuseOp::Listxattr { path } => self
                .client
                .listxattr(&path)
                .map(|names| FuseReply::Data(names.join("\0").into_bytes()))
                .map_err(Self::err),
            FuseOp::Setxattr { path, name, value } => self
                .client
                .setxattr(&path, &name, &value)
                .map(|_| FuseReply::Empty)
                .map_err(Self::err),
            FuseOp::Removexattr { path, name } => self
                .client
                .removexattr(&path, &name)
                .map(|_| FuseReply::Empty)
                .map_err(Self::err),
            FuseOp::Statfs { path } => self
                .client
                .statfs(&path)
                .map(|stats| FuseReply::Statfs(FuseStatfs::from(stats)))
                .map_err(Self::err),
            FuseOp::Link { from, to } => self
                .client
                .link(&from, &to)
                .map(|_| FuseReply::Empty)
                .map_err(Self::err),
            FuseOp::Symlink { path, target, now_ms } => self
                .client
                .symlink(&path, &target, now_ms)
                .map(|node| FuseReply::Attr(FuseAttr::from(&node)))
                .map_err(Self::err),
            FuseOp::Readlink { path } => self
                .client
                .read_link(&path)
                .map(FuseReply::Link)
                .map_err(Self::err),
        }
    }
}

/// Whether a rootless FUSE 3 mount is available on this host (`/dev/fuse` +
/// `fusermount3`).
pub fn fuse_mount_supported() -> bool {
    fusermount3_program().is_some() && Path::new("/dev/fuse").exists()
}

/// Locate the rootless `fusermount3` helper on PATH.
pub fn fusermount3_program() -> Option<&'static str> {
    for candidate in [
        "/usr/bin/fusermount3",
        "/bin/fusermount3",
        "/usr/local/bin/fusermount3",
    ] {
        if Path::new(candidate).exists() {
            return Some(candidate);
        }
    }
    None
}

// --- Linux FUSE 3 session ring loop (job 00001194) --------------------------

/// FUSE kernel protocol major version this session speaks.
pub const FUSE_KERNEL_VERSION: u32 = 7;
/// FUSE kernel protocol minor version this session speaks (7.31:
/// `map_alignment`; no `fuse_attr.flags`).
pub const FUSE_KERNEL_MINOR_VERSION: u32 = 31;
/// FUSE opcodes (`linux/fuse.h`).
pub const FUSE_OP_LOOKUP: u32 = 1;
/// `FUSE_FORGET` (no reply).
pub const FUSE_OP_FORGET: u32 = 2;
/// `FUSE_GETATTR`.
pub const FUSE_OP_GETATTR: u32 = 3;
/// `FUSE_SETATTR`.
pub const FUSE_OP_SETATTR: u32 = 4;
/// `FUSE_READLINK`.
pub const FUSE_OP_READLINK: u32 = 5;
/// `FUSE_SYMLINK`.
pub const FUSE_OP_SYMLINK: u32 = 6;
/// `FUSE_MKNOD`.
pub const FUSE_OP_MKNOD: u32 = 8;
/// `FUSE_MKDIR`.
pub const FUSE_OP_MKDIR: u32 = 9;
/// `FUSE_UNLINK`.
pub const FUSE_OP_UNLINK: u32 = 10;
/// `FUSE_RMDIR`.
pub const FUSE_OP_RMDIR: u32 = 11;
/// `FUSE_RENAME`.
pub const FUSE_OP_RENAME: u32 = 12;
/// `FUSE_LINK`.
pub const FUSE_OP_LINK: u32 = 13;
/// `FUSE_OPEN`.
pub const FUSE_OP_OPEN: u32 = 14;
/// `FUSE_READ`.
pub const FUSE_OP_READ: u32 = 15;
/// `FUSE_WRITE`.
pub const FUSE_OP_WRITE: u32 = 16;
/// `FUSE_STATFS`.
pub const FUSE_OP_STATFS: u32 = 17;
/// `FUSE_RELEASE`.
pub const FUSE_OP_RELEASE: u32 = 18;
/// `FUSE_FSYNC`.
pub const FUSE_OP_FSYNC: u32 = 20;
/// `FUSE_SETXATTR`.
pub const FUSE_OP_SETXATTR: u32 = 21;
/// `FUSE_GETXATTR`.
pub const FUSE_OP_GETXATTR: u32 = 22;
/// `FUSE_LISTXATTR`.
pub const FUSE_OP_LISTXATTR: u32 = 23;
/// `FUSE_REMOVEXATTR`.
pub const FUSE_OP_REMOVEXATTR: u32 = 24;
/// `FUSE_FLUSH`.
pub const FUSE_OP_FLUSH: u32 = 25;
/// `FUSE_INIT`.
pub const FUSE_OP_INIT: u32 = 26;
/// `FUSE_OPENDIR`.
pub const FUSE_OP_OPENDIR: u32 = 27;
/// `FUSE_READDIR`.
pub const FUSE_OP_READDIR: u32 = 28;
/// `FUSE_RELEASEDIR`.
pub const FUSE_OP_RELEASEDIR: u32 = 29;
/// `FUSE_FSYNCDIR`.
pub const FUSE_OP_FSYNCDIR: u32 = 30;
/// `FUSE_ACCESS`.
pub const FUSE_OP_ACCESS: u32 = 34;
/// `FUSE_CREATE`.
pub const FUSE_OP_CREATE: u32 = 35;
/// `FUSE_INTERRUPT`.
pub const FUSE_OP_INTERRUPT: u32 = 36;
/// `FUSE_BATCH_FORGET` (no reply).
pub const FUSE_OP_BATCH_FORGET: u32 = 42;
/// `FUSE_RENAME2`.
pub const FUSE_OP_RENAME2: u32 = 45;
/// `FUSE_LSEEK`.
pub const FUSE_OP_LSEEK: u32 = 46;
/// `FUSE_COPY_FILE_RANGE`.
pub const FUSE_OP_COPY_FILE_RANGE: u32 = 47;
/// `FUSE_SYNCFS`.
pub const FUSE_OP_SYNCFS: u32 = 50;
/// `FUSE_TMPFILE`.
pub const FUSE_OP_TMPFILE: u32 = 51;

/// Inode id the kernel uses for the mount root (`/`).
pub const FUSE_ROOT_ID: u64 = 1;
/// Largest request/reply payload negotiated with the kernel (256 pages).
pub const FUSE_MAX_WRITE: u32 = 1024 * 1024;
/// Pages per request negotiated at INIT (`FUSE_MAX_WRITE / 4096`).
pub const FUSE_MAX_PAGES: u16 = 256;
/// Largest readahead the kernel may issue.
pub const FUSE_MAX_READAHEAD: u32 = 1024 * 1024;
/// Background request ceiling negotiated at INIT.
pub const FUSE_MAX_BACKGROUND: u16 = 16;
/// INIT flags: `FUSE_ASYNC_READ | FUSE_BIG_WRITES`.
pub const FUSE_INIT_FLAGS: u32 = 1 | 32;
/// Attribute/entry cache TTL in seconds (0: CAS renames stay visible at once).
pub const FUSE_TTL_SECS: u64 = 0;
/// `fuse_in_header` length in bytes.
pub const FUSE_IN_HEADER_LEN: usize = 40;
/// `fuse_out_header` length in bytes.
pub const FUSE_OUT_HEADER_LEN: usize = 16;
/// `fuse_dirent` fixed header length in bytes.
pub const FUSE_DIRENT_HEADER_LEN: usize = 24;
/// `fuse_attr` length in bytes (7.31 layout).
pub const FUSE_ATTR_LEN: usize = 88;
/// `fuse_entry_out` length in bytes.
pub const FUSE_ENTRY_OUT_LEN: usize = 128;
/// `fuse_attr_out` length in bytes.
pub const FUSE_ATTR_OUT_LEN: usize = 104;
/// `fuse_open_out` length in bytes.
pub const FUSE_OPEN_OUT_LEN: usize = 16;
/// POSIX errno: try again (interrupt not found).
pub const EAGAIN: i32 = 11;
/// POSIX errno: not a directory.
pub const ENOTDIR: i32 = 20;
/// POSIX errno: is a directory.
pub const EISDIR: i32 = 21;
/// POSIX errno: value too large for buffer.
pub const ERANGE: i32 = 34;
/// POSIX errno: function not implemented.
pub const ENOSYS: i32 = 38;
/// POSIX errno: no data (missing xattr).
pub const ENODATA: i32 = 61;
/// POSIX errno: protocol error (unsupported FUSE major version).
pub const EPROTO: i32 = 71;
/// `fuse_dirent` type: directory.
pub const DT_DIR: u32 = 4;
/// `fuse_dirent` type: regular file.
pub const DT_REG: u32 = 8;
/// `fuse_dirent` type: symlink.
pub const DT_LNK: u32 = 10;
/// POSIX mode type bits.
const S_IFDIR: u32 = 0o040000;
/// POSIX mode: regular file.
const S_IFREG: u32 = 0o100000;
/// POSIX mode: symlink.
const S_IFLNK: u32 = 0o120000;

/// One decoded `fuse_in_header`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FuseInHeader {
    /// Request length in bytes (header + payload).
    pub len: u32,
    /// FUSE opcode.
    pub opcode: u32,
    /// Kernel request id (echoed in the reply).
    pub unique: u64,
    /// Target inode id.
    pub nodeid: u64,
    /// Calling process uid.
    pub uid: u32,
    /// Calling process gid.
    pub gid: u32,
    /// Calling process pid.
    pub pid: u32,
}

/// One decoded `fuse_out_header`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FuseOutHeader {
    /// Reply length in bytes (header + payload).
    pub len: u32,
    /// 0 on success or the negated POSIX errno.
    pub error: i32,
    /// Request id this reply answers.
    pub unique: u64,
}

/// Nodeid ↔ namespace path map for one session (the kernel speaks inodes,
/// the seam speaks paths).
#[derive(Debug, Clone, Default)]
pub struct FuseInodes {
    by_path: std::collections::BTreeMap<String, u64>,
    by_id: std::collections::BTreeMap<u64, String>,
    next: u64,
}

impl FuseInodes {
    /// A fresh table with `/` at the kernel root id.
    pub fn new() -> Self {
        let mut inodes = FuseInodes::default();
        inodes.by_path.insert("/".to_string(), FUSE_ROOT_ID);
        inodes.by_id.insert(FUSE_ROOT_ID, "/".to_string());
        inodes.next = FUSE_ROOT_ID + 1;
        inodes
    }

    /// Allocate (or reuse) the nodeid for a canonical namespace path.
    pub fn nodeid(&mut self, path: &str) -> u64 {
        if let Some(id) = self.by_path.get(path) {
            return *id;
        }
        let id = self.next;
        self.next += 1;
        self.by_path.insert(path.to_string(), id);
        self.by_id.insert(id, path.to_string());
        id
    }

    /// The nodeid already assigned to a path (no allocation).
    pub fn lookup_id(&self, path: &str) -> Option<u64> {
        self.by_path.get(path).copied()
    }

    /// The path behind a nodeid.
    pub fn path(&self, nodeid: u64) -> Option<&str> {
        self.by_id.get(&nodeid).map(|s| s.as_str())
    }

    /// The parent directory path of a canonical path (`/` stays `/`).
    pub fn parent_path(&self, path: &str) -> String {
        if path == "/" {
            return "/".to_string();
        }
        match path.rfind('/') {
            Some(0) | None => "/".to_string(),
            Some(at) => path[..at].to_string(),
        }
    }

    /// Drop a nodeid after a kernel `FORGET` (the root id is permanent).
    pub fn forget(&mut self, nodeid: u64) {
        if nodeid == FUSE_ROOT_ID {
            return;
        }
        if let Some(path) = self.by_id.remove(&nodeid) {
            self.by_path.remove(&path);
        }
    }

    /// Number of live nodeid mappings.
    pub fn len(&self) -> usize {
        self.by_id.len()
    }

    /// Whether the table has no mappings (never true: the root is pinned).
    pub fn is_empty(&self) -> bool {
        self.by_id.is_empty()
    }
}

/// An in-process FUSE ring for hosts without `/dev/fuse` (or tests): raw
/// requests are served one per `read`, and the encoded replies are collected
/// in `replies`.
#[derive(Debug, Default)]
pub struct InProcessRing {
    /// Queued raw kernel requests (header + payload), served in order.
    pub requests: std::collections::VecDeque<Vec<u8>>,
    /// Encoded replies the session wrote back.
    pub replies: Vec<Vec<u8>>,
}

impl InProcessRing {
    /// An empty ring.
    pub fn new() -> Self {
        InProcessRing::default()
    }

    /// Queue one raw request (a seeded [`encode_request`]).
    pub fn push(&mut self, request: Vec<u8>) {
        self.requests.push_back(request);
    }

    /// The replies written so far.
    pub fn replies(&self) -> &[Vec<u8>] {
        &self.replies
    }
}

impl std::io::Read for InProcessRing {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self.requests.pop_front() {
            None => Ok(0),
            Some(request) => {
                if request.len() > buf.len() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        "in-process FUSE ring request exceeds the session buffer",
                    ));
                }
                let len = request.len();
                buf[..len].copy_from_slice(&request);
                Ok(len)
            }
        }
    }
}

impl std::io::Write for InProcessRing {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        self.replies.push(data.to_vec());
        Ok(data.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

fn read_u32(buf: &[u8], off: usize) -> Option<u32> {
    let b = buf.get(off..off + 4)?;
    Some(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
}

fn read_u64(buf: &[u8], off: usize) -> Option<u64> {
    let b = buf.get(off..off + 8)?;
    Some(u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]))
}

fn read_i32(buf: &[u8], off: usize) -> Option<i32> {
    read_u32(buf, off).map(|v| v as i32)
}

fn push_u16(out: &mut Vec<u8>, v: u16) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn push_u32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn push_i32(out: &mut Vec<u8>, v: i32) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn push_u64(out: &mut Vec<u8>, v: u64) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn cstr_at(buf: &[u8], off: usize) -> Option<(&str, usize)> {
    let rest = buf.get(off..)?;
    let end = rest.iter().position(|&b| b == 0)?;
    let name = std::str::from_utf8(&rest[..end]).ok()?;
    Some((name, off + end + 1))
}

fn child_path(parent: &str, name: &str) -> String {
    if parent == "/" {
        format!("/{}", name)
    } else {
        format!("{}/{}", parent, name)
    }
}

fn session_now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Build one raw FUSE request (`fuse_in_header` + payload + trailing NUL names
/// already in `payload`) — the corpus [`InProcessRing`] feeds the session.
pub fn encode_request(opcode: u32, unique: u64, nodeid: u64, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(FUSE_IN_HEADER_LEN + payload.len());
    push_u32(&mut out, (FUSE_IN_HEADER_LEN + payload.len()) as u32);
    push_u32(&mut out, opcode);
    push_u64(&mut out, unique);
    push_u64(&mut out, nodeid);
    push_u32(&mut out, current_uid());
    push_u32(&mut out, current_gid());
    push_u32(&mut out, std::process::id());
    push_u32(&mut out, 0);
    out.extend_from_slice(payload);
    out
}

/// Decode one raw reply (`fuse_out_header` + body).
pub fn decode_reply(raw: &[u8]) -> Option<(FuseOutHeader, Vec<u8>)> {
    if raw.len() < FUSE_OUT_HEADER_LEN {
        return None;
    }
    let header = FuseOutHeader {
        len: read_u32(raw, 0)?,
        error: read_i32(raw, 4)?,
        unique: read_u64(raw, 8)?,
    };
    Some((header, raw[FUSE_OUT_HEADER_LEN..].to_vec()))
}

/// Decode one raw request (`fuse_in_header` + payload).
pub fn decode_request(raw: &[u8]) -> Option<(FuseInHeader, &[u8])> {
    if raw.len() < FUSE_IN_HEADER_LEN {
        return None;
    }
    let header = FuseInHeader {
        len: read_u32(raw, 0)?,
        opcode: read_u32(raw, 4)?,
        unique: read_u64(raw, 8)?,
        nodeid: read_u64(raw, 16)?,
        uid: read_u32(raw, 24)?,
        gid: read_u32(raw, 28)?,
        pid: read_u32(raw, 32)?,
    };
    let end = (header.len as usize).min(raw.len());
    let payload = if end > FUSE_IN_HEADER_LEN {
        &raw[FUSE_IN_HEADER_LEN..end]
    } else {
        &[]
    };
    Some((header, payload))
}

fn encode_out_header(unique: u64, error: i32, body_len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(FUSE_OUT_HEADER_LEN + body_len);
    push_u32(&mut out, (FUSE_OUT_HEADER_LEN + body_len) as u32);
    push_i32(&mut out, error);
    push_u64(&mut out, unique);
    out
}

fn reply_body(unique: u64, body: &[u8]) -> Vec<u8> {
    let mut out = encode_out_header(unique, 0, body.len());
    out.extend_from_slice(body);
    out
}

fn reply_errno(unique: u64, errno: i32) -> Vec<u8> {
    encode_out_header(unique, -errno, 0)
}

fn encode_attr_into(out: &mut Vec<u8>, ino: u64, attr: &FuseAttr) {
    let type_bits = match attr.kind {
        "dir" => S_IFDIR,
        "symlink" => S_IFLNK,
        _ => S_IFREG,
    };
    let secs = attr.mtime_ms.div_euclid(1000).max(0) as u64;
    let nsecs = (attr.mtime_ms.rem_euclid(1000) * 1_000_000) as u32;
    push_u64(out, ino);
    push_u64(out, attr.size);
    push_u64(out, (attr.size + 511) / 512);
    push_u64(out, secs);
    push_u64(out, secs);
    push_u64(out, secs);
    push_u32(out, nsecs);
    push_u32(out, nsecs);
    push_u32(out, nsecs);
    push_u32(out, attr.mode | type_bits);
    push_u32(out, if attr.kind == "dir" { 2 } else { 1 });
    push_u32(out, current_uid());
    push_u32(out, current_gid());
    push_u32(out, 0);
    push_u32(out, 4096);
    push_u32(out, 0);
}

fn encode_entry_out(nodeid: u64, attr: &FuseAttr) -> Vec<u8> {
    let mut out = Vec::with_capacity(FUSE_ENTRY_OUT_LEN);
    push_u64(&mut out, nodeid);
    push_u64(&mut out, 0);
    push_u64(&mut out, FUSE_TTL_SECS);
    push_u64(&mut out, FUSE_TTL_SECS);
    push_u32(&mut out, 0);
    push_u32(&mut out, 0);
    encode_attr_into(&mut out, nodeid, attr);
    out
}

fn encode_attr_out(ino: u64, attr: &FuseAttr) -> Vec<u8> {
    let mut out = Vec::with_capacity(FUSE_ATTR_OUT_LEN);
    push_u64(&mut out, FUSE_TTL_SECS);
    push_u32(&mut out, 0);
    push_u32(&mut out, 0);
    encode_attr_into(&mut out, ino, attr);
    out
}

fn encode_open_out(fh: u64, open_flags: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(FUSE_OPEN_OUT_LEN);
    push_u64(&mut out, fh);
    push_u32(&mut out, open_flags);
    push_i32(&mut out, 0);
    out
}

fn encode_dirent(ino: u64, off: u64, name: &str, dtype: u32, out: &mut Vec<u8>) {
    let namelen = name.len();
    let raw_len = FUSE_DIRENT_HEADER_LEN + namelen;
    let aligned = (raw_len + 7) & !7;
    push_u64(out, ino);
    push_u64(out, off);
    push_u32(out, namelen as u32);
    push_u32(out, dtype);
    out.extend_from_slice(name.as_bytes());
    out.resize(out.len() + (aligned - raw_len), 0);
}

fn dirent_len(name: &str) -> usize {
    (FUSE_DIRENT_HEADER_LEN + name.len() + 7) & !7
}

fn dirent_type(kind: &str) -> u32 {
    match kind {
        "dir" => DT_DIR,
        "symlink" => DT_LNK,
        _ => DT_REG,
    }
}

/// A Linux FUSE 3 session over one [`FuseDispatcher`]: the real session ring
/// loop. [`FuseSession::handle_request`] decodes one raw kernel request,
/// translates it to a [`FuseOp`] through the `VfsClient` seam and encodes the
/// reply; [`FuseSession::run_loop`] runs that over any request/reply byte
/// stream (an [`InProcessRing`] where `/dev/fuse` is absent); a
/// [`MountedFuseSession`] serves a real rootless `fusermount3` mount.
pub struct FuseSession {
    /// The seam dispatcher every request goes through.
    pub dispatcher: FuseDispatcher,
    /// Nodeid ↔ path map for this session.
    pub inodes: FuseInodes,
    write_handles: std::collections::BTreeSet<u64>,
    /// Negotiated maximum write/read payload.
    pub max_write: u32,
    /// Raw requests decoded (INIT included).
    pub requests: u64,
    /// Replies encoded (FORGET excluded).
    pub replies: u64,
}

impl FuseSession {
    /// A session over one client seam.
    pub fn new(client: VfsClient) -> Self {
        FuseSession {
            dispatcher: FuseDispatcher::new(client),
            inodes: FuseInodes::new(),
            write_handles: std::collections::BTreeSet::new(),
            max_write: FUSE_MAX_WRITE,
            requests: 0,
            replies: 0,
        }
    }

    /// Run the session ring loop over a request/reply byte stream: one raw
    /// request per `read`, one encoded reply per `write`. Returns `Ok(())` on
    /// EOF (or the `ENODEV` a torn-down `/dev/fuse` reports).
    pub fn run_loop<R: std::io::Read + std::io::Write>(&mut self, io: &mut R) -> std::io::Result<()> {
        let mut buf = vec![0u8; (self.max_write as usize) + 4096];
        loop {
            let n = match io.read(&mut buf) {
                Ok(0) => return Ok(()),
                Ok(n) => n,
                Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(err) => return Err(err),
            };
            if let Some(reply) = self.handle_request(&buf[..n]) {
                io.write_all(&reply)?;
                io.flush()?;
            }
        }
    }

    /// Decode one raw kernel request and encode its reply (`None` for the
    /// no-reply `FORGET`/`BATCH_FORGET` opcodes).
    pub fn handle_request(&mut self, raw: &[u8]) -> Option<Vec<u8>> {
        let (header, payload) = decode_request(raw)?;
        self.requests += 1;
        if header.opcode == FUSE_OP_FORGET {
            let nodeid = header.nodeid;
            self.inodes.forget(nodeid);
            return None;
        }
        if header.opcode == FUSE_OP_BATCH_FORGET {
            let count = read_u32(payload, 0).unwrap_or(0) as usize;
            for i in 0..count {
                if let Some(nodeid) = read_u64(payload, 8 + i * 16) {
                    self.inodes.forget(nodeid);
                }
            }
            return None;
        }
        self.replies += 1;
        let body = self.handle_op(&header, payload);
        Some(match body {
            Ok(payload) => reply_body(header.unique, &payload),
            Err(errno) => reply_errno(header.unique, errno),
        })
    }

    /// Resolve a nodeid (plus optional child name) to a canonical path.
    fn path_of(&mut self, nodeid: u64, name: Option<&str>) -> Result<String, i32> {
        let parent = self.inodes.path(nodeid).ok_or(ENOENT)?.to_string();
        Ok(match name {
            Some(name) => child_path(&parent, name),
            None => parent,
        })
    }

    /// Decode one op into its reply body or a POSIX errno.
    fn handle_op(&mut self, header: &FuseInHeader, payload: &[u8]) -> Result<Vec<u8>, i32> {
        match header.opcode {
            FUSE_OP_INIT => {
                let major = read_u32(payload, 0).ok_or(EINVAL)?;
                if major != FUSE_KERNEL_VERSION {
                    return Err(EPROTO);
                }
                let max_readahead = read_u32(payload, 8).unwrap_or(0).min(FUSE_MAX_READAHEAD);
                self.max_write = FUSE_MAX_WRITE;
                let mut out = Vec::with_capacity(32);
                push_u32(&mut out, FUSE_KERNEL_VERSION);
                push_u32(&mut out, FUSE_KERNEL_MINOR_VERSION);
                push_u32(&mut out, max_readahead);
                push_u32(&mut out, FUSE_INIT_FLAGS);
                push_u16(&mut out, FUSE_MAX_BACKGROUND);
                push_u16(&mut out, FUSE_MAX_BACKGROUND - 4);
                push_u32(&mut out, FUSE_MAX_WRITE);
                push_u32(&mut out, 1);
                push_u16(&mut out, FUSE_MAX_PAGES);
                push_u16(&mut out, 0);
                Ok(out)
            }
            FUSE_OP_LOOKUP => {
                let (name, _) = cstr_at(payload, 0).ok_or(EINVAL)?;
                let path = self.path_of(header.nodeid, Some(name))?;
                let attr = match self.dispatcher.dispatch(FuseOp::Lookup { path: path.clone() })? {
                    FuseReply::Attr(attr) => attr,
                    _ => return Err(EIO),
                };
                let nodeid = self.inodes.nodeid(&path);
                Ok(encode_entry_out(nodeid, &attr))
            }
            FUSE_OP_GETATTR => {
                let path = self.path_of(header.nodeid, None)?;
                let attr = match self.dispatcher.dispatch(FuseOp::Getattr { path })? {
                    FuseReply::Attr(attr) => attr,
                    _ => return Err(EIO),
                };
                Ok(encode_attr_out(header.nodeid, &attr))
            }
            FUSE_OP_SETATTR => Err(ENOSYS),
            FUSE_OP_READLINK => {
                let path = self.path_of(header.nodeid, None)?;
                match self.dispatcher.dispatch(FuseOp::Readlink { path })? {
                    FuseReply::Link(target) => Ok(target.into_bytes()),
                    _ => Err(EIO),
                }
            }
            FUSE_OP_SYMLINK => {
                let (name, next) = cstr_at(payload, 0).ok_or(EINVAL)?;
                let (target, _) = cstr_at(payload, next).ok_or(EINVAL)?;
                let path = self.path_of(header.nodeid, Some(name))?;
                let attr = match self.dispatcher.dispatch(FuseOp::Symlink {
                    path: path.clone(),
                    target: target.to_string(),
                    now_ms: session_now_ms(),
                })? {
                    FuseReply::Attr(attr) => attr,
                    _ => return Err(EIO),
                };
                let nodeid = self.inodes.nodeid(&path);
                Ok(encode_entry_out(nodeid, &attr))
            }
            FUSE_OP_MKNOD | FUSE_OP_TMPFILE => Err(ENOSYS),
            FUSE_OP_MKDIR => {
                let (name, _) = cstr_at(payload, 8).ok_or(EINVAL)?;
                let mode = read_u32(payload, 0).ok_or(EINVAL)? & 0o7777;
                let path = self.path_of(header.nodeid, Some(name))?;
                let attr = match self.dispatcher.dispatch(FuseOp::Mkdir {
                    path: path.clone(),
                    mode: if mode != 0 { mode } else { 0o755 },
                    now_ms: session_now_ms(),
                })? {
                    FuseReply::Attr(attr) => attr,
                    _ => return Err(EIO),
                };
                let nodeid = self.inodes.nodeid(&path);
                Ok(encode_entry_out(nodeid, &attr))
            }
            FUSE_OP_UNLINK | FUSE_OP_RMDIR => {
                let (name, _) = cstr_at(payload, 0).ok_or(EINVAL)?;
                let path = self.path_of(header.nodeid, Some(name))?;
                self.dispatcher.dispatch(FuseOp::Unlink { path })?;
                Ok(Vec::new())
            }
            FUSE_OP_RENAME | FUSE_OP_RENAME2 => {
                let newdir = read_u64(payload, 0).ok_or(EINVAL)?;
                if header.opcode == FUSE_OP_RENAME2 && read_u32(payload, 8).unwrap_or(0) != 0 {
                    return Err(ENOTSUP);
                }
                let names_at = if header.opcode == FUSE_OP_RENAME2 { 16 } else { 8 };
                let (oldname, next) = cstr_at(payload, names_at).ok_or(EINVAL)?;
                let (newname, _) = cstr_at(payload, next).ok_or(EINVAL)?;
                let from = self.path_of(header.nodeid, Some(oldname))?;
                let to = self.path_of(newdir, Some(newname))?;
                self.dispatcher.dispatch(FuseOp::Rename {
                    from,
                    to,
                    now_ms: session_now_ms(),
                })?;
                Ok(Vec::new())
            }
            FUSE_OP_LINK => {
                let oldnodeid = read_u64(payload, 0).ok_or(EINVAL)?;
                let (name, _) = cstr_at(payload, 8).ok_or(EINVAL)?;
                let from = self.path_of(oldnodeid, None)?;
                let to = self.path_of(header.nodeid, Some(name))?;
                self.dispatcher.dispatch(FuseOp::Link { from, to })?;
                Ok(Vec::new())
            }
            FUSE_OP_OPEN => {
                let flags = read_u32(payload, 0).ok_or(EINVAL)?;
                let write = (flags & 3) != 0;
                let path = self.path_of(header.nodeid, None)?;
                let reply = self.dispatcher.dispatch(FuseOp::Open { path, write })?;
                match reply {
                    FuseReply::Opened(handle, _) => {
                        if write {
                            self.write_handles.insert(handle);
                        }
                        Ok(encode_open_out(handle, 0))
                    }
                    _ => Err(EIO),
                }
            }
            FUSE_OP_CREATE => {
                let mode = read_u32(payload, 4).ok_or(EINVAL)? & 0o7777;
                let (name, _) = cstr_at(payload, 16).ok_or(EINVAL)?;
                let path = self.path_of(header.nodeid, Some(name))?;
                let reply = self.dispatcher.dispatch(FuseOp::Create {
                    path: path.clone(),
                    mode: if mode != 0 { mode } else { 0o644 },
                    now_ms: session_now_ms(),
                })?;
                match reply {
                    FuseReply::Opened(handle, attr) => {
                        self.write_handles.insert(handle);
                        let nodeid = self.inodes.nodeid(&path);
                        let mut out = encode_entry_out(nodeid, &attr);
                        out.extend_from_slice(&encode_open_out(handle, 0));
                        Ok(out)
                    }
                    _ => Err(EIO),
                }
            }
            FUSE_OP_READ => {
                let fh = read_u64(payload, 0).ok_or(EINVAL)?;
                let offset = read_u64(payload, 8).ok_or(EINVAL)?;
                let size = read_u32(payload, 16).ok_or(EINVAL)? as usize;
                match self.dispatcher.dispatch(FuseOp::Read {
                    handle: fh,
                    offset,
                    len: size,
                })? {
                    FuseReply::Data(bytes) => Ok(bytes),
                    _ => Err(EIO),
                }
            }
            FUSE_OP_WRITE => {
                let fh = read_u64(payload, 0).ok_or(EINVAL)?;
                let offset = read_u64(payload, 8).ok_or(EINVAL)?;
                let size = read_u32(payload, 16).ok_or(EINVAL)? as usize;
                let data = payload.get(40..40 + size).ok_or(EINVAL)?;
                let written = match self.dispatcher.dispatch(FuseOp::Write {
                    handle: fh,
                    offset,
                    data: data.to_vec(),
                })? {
                    FuseReply::Written(n) => n,
                    _ => return Err(EIO),
                };
                let mut out = Vec::with_capacity(8);
                push_u32(&mut out, written as u32);
                push_u32(&mut out, 0);
                Ok(out)
            }
            FUSE_OP_RELEASE => {
                let fh = read_u64(payload, 0).ok_or(EINVAL)?;
                if self.write_handles.remove(&fh) {
                    // A staged write commits on close (the CAS commit closes
                    // the seam handle, so no separate release is sent).
                    self.dispatcher.dispatch(FuseOp::Commit {
                        handle: fh,
                        now_ms: session_now_ms(),
                    })?;
                } else {
                    self.dispatcher.dispatch(FuseOp::Release { handle: fh })?;
                }
                Ok(Vec::new())
            }
            FUSE_OP_FLUSH | FUSE_OP_FSYNC | FUSE_OP_FSYNCDIR | FUSE_OP_ACCESS | FUSE_OP_SYNCFS => {
                Ok(Vec::new())
            }
            FUSE_OP_OPENDIR => {
                let path = self.path_of(header.nodeid, None)?;
                let attr = match self.dispatcher.dispatch(FuseOp::Lookup { path })? {
                    FuseReply::Attr(attr) => attr,
                    _ => return Err(EIO),
                };
                if attr.kind != "dir" {
                    return Err(ENOTDIR);
                }
                Ok(encode_open_out(0, 0))
            }
            FUSE_OP_READDIR => {
                let offset = read_u64(payload, 8).ok_or(EINVAL)?;
                let size = read_u32(payload, 16).ok_or(EINVAL)? as usize;
                let path = self.path_of(header.nodeid, None)?;
                let entries = match self.dispatcher.dispatch(FuseOp::Readdir { path: path.clone() })? {
                    FuseReply::Entries(entries) => entries,
                    _ => return Err(EIO),
                };
                let parent_path = self.inodes.parent_path(&path);
                let parent_id = self.inodes.nodeid(&parent_path);
                let mut all: Vec<(u64, u64, String, u32)> = Vec::with_capacity(entries.len() + 2);
                let mut off = 1u64;
                all.push((header.nodeid, off, ".".to_string(), DT_DIR));
                off += 1;
                all.push((parent_id, off, "..".to_string(), DT_DIR));
                off += 1;
                for entry in entries {
                    let child = if path == "/" {
                        format!("/{}", entry.name)
                    } else {
                        format!("{}/{}", path, entry.name)
                    };
                    let child_id = self.inodes.nodeid(&child);
                    all.push((child_id, off, entry.name.clone(), dirent_type(entry.attr.kind)));
                    off += 1;
                }
                let mut out = Vec::with_capacity(size.min(64 * 1024));
                for (ino, off, name, dtype) in all {
                    if off <= offset {
                        continue;
                    }
                    if out.len() + dirent_len(&name) > size {
                        break;
                    }
                    encode_dirent(ino, off, &name, dtype, &mut out);
                }
                Ok(out)
            }
            FUSE_OP_RELEASEDIR => Ok(Vec::new()),
            FUSE_OP_GETXATTR => {
                let requested = read_u32(payload, 0).ok_or(EINVAL)? as usize;
                let (name, _) = cstr_at(payload, 8).ok_or(EINVAL)?;
                let path = self.path_of(header.nodeid, None)?;
                let value = self.dispatcher.client.getxattr(&path, name).map_err(FuseDispatcher::err)?;
                let bytes = value.unwrap_or_else(Vec::new);
                if requested == 0 {
                    let mut out = Vec::with_capacity(8);
                    push_u32(&mut out, bytes.len() as u32);
                    push_u32(&mut out, 0);
                    return Ok(out);
                }
                if bytes.len() > requested {
                    return Err(ERANGE);
                }
                Ok(bytes)
            }
            FUSE_OP_LISTXATTR => {
                let requested = read_u32(payload, 0).ok_or(EINVAL)? as usize;
                let path = self.path_of(header.nodeid, None)?;
                let names = self.dispatcher.client.listxattr(&path).map_err(FuseDispatcher::err)?;
                let mut bytes = Vec::new();
                for name in names {
                    bytes.extend_from_slice(name.as_bytes());
                    bytes.push(0);
                }
                if requested == 0 {
                    let mut out = Vec::with_capacity(8);
                    push_u32(&mut out, bytes.len() as u32);
                    push_u32(&mut out, 0);
                    return Ok(out);
                }
                if bytes.len() > requested {
                    return Err(ERANGE);
                }
                Ok(bytes)
            }
            FUSE_OP_SETXATTR => {
                let size = read_u32(payload, 0).ok_or(EINVAL)? as usize;
                let (name, next) = cstr_at(payload, 8).ok_or(EINVAL)?;
                let value = payload.get(next..next + size).ok_or(EINVAL)?;
                let path = self.path_of(header.nodeid, None)?;
                self.dispatcher.dispatch(FuseOp::Setxattr {
                    path,
                    name: name.to_string(),
                    value: value.to_vec(),
                })?;
                Ok(Vec::new())
            }
            FUSE_OP_REMOVEXATTR => {
                let (name, _) = cstr_at(payload, 0).ok_or(EINVAL)?;
                let path = self.path_of(header.nodeid, None)?;
                self.dispatcher.dispatch(FuseOp::Removexattr {
                    path,
                    name: name.to_string(),
                })?;
                Ok(Vec::new())
            }
            FUSE_OP_STATFS => {
                let path = self.path_of(header.nodeid, None)?;
                let stats = match self.dispatcher.dispatch(FuseOp::Statfs { path })? {
                    FuseReply::Statfs(stats) => stats,
                    _ => return Err(EIO),
                };
                let bsize = 4096u64;
                let blocks = stats.logical_bytes / bsize;
                let mut out = Vec::with_capacity(80);
                push_u64(&mut out, blocks.max(1));
                push_u64(&mut out, 0);
                push_u64(&mut out, 0);
                push_u64(&mut out, stats.files.max(1));
                push_u64(&mut out, 0);
                push_u32(&mut out, bsize as u32);
                push_u32(&mut out, 255);
                push_u32(&mut out, bsize as u32);
                push_u32(&mut out, 0);
                for _ in 0..6 {
                    push_u32(&mut out, 0);
                }
                Ok(out)
            }
            FUSE_OP_INTERRUPT => Err(EAGAIN),
            FUSE_OP_LSEEK | FUSE_OP_COPY_FILE_RANGE => Err(ENOSYS),
            _ => Err(ENOSYS),
        }
    }
}

/// A mounted rootless FUSE session: the live `/dev/fuse` device, the mount
/// point and the `fusermount3` helper to unmount with.
pub struct MountedFuseSession {
    /// The session ring loop over the seam.
    pub session: FuseSession,
    /// The mount description (mount point, `/local` pass-through).
    pub mount: FuseMount,
    /// The `/dev/fuse` device fd the kernel reads and writes ring frames on.
    pub device: std::fs::File,
    /// The setuid `fusermount3` helper that performed the mount.
    pub helper: String,
    child: Option<std::process::Child>,
}

impl MountedFuseSession {
    /// Serve the mount: read each raw kernel request from `/dev/fuse`,
    /// dispatch it through the seam and write its reply until unmount.
    pub fn serve(&mut self) -> std::io::Result<()> {
        match self.session.run_loop(&mut self.device) {
            // ENODEV: the mount was unmounted and the kernel tore the ring down.
            Err(err) if err.raw_os_error() == Some(19) => Ok(()),
            other => other,
        }
    }

    /// Unmount through `fusermount3 -u -z` and reap the mount helper.
    pub fn unmount(&mut self) {
        let _ = std::process::Command::new(&self.helper)
            .arg("-u")
            .arg("-z")
            .arg("-q")
            .arg(&self.mount.mount_point)
            .stdin(std::process::Stdio::null())
            .status();
        if let Some(mut child) = self.child.take() {
            let _ = child.wait();
        }
    }
}

/// Mount a rootless Linux FUSE 3 session through `fusermount3` (setuid
/// helper; no root `mount(8)`): it hands the `/dev/fuse` fd back over the
/// `_FUSE_COMMFD` socket and the session serves the ring until unmount.
/// Returns a clear error when `/dev/fuse` or `fusermount3` is absent.  
pub fn mount_rootless_session(
    client: VfsClient,
    mount_point: &str,
    local_passthrough: &str,
) -> Result<MountedFuseSession, String> {
    let mount_point = expand_tilde(mount_point);
    let local_passthrough = expand_tilde(local_passthrough);
    if mount_point.trim().is_empty() {
        return Err("FUSE mount point is blank".to_string());
    }
    if local_passthrough.trim().is_empty() {
        return Err("FUSE /local pass-through path is blank".to_string());
    }
    let helper = fusermount3_program()
        .ok_or_else(|| "FUSE 3 mount unavailable: fusermount3 not found on PATH".to_string())?;
    if !Path::new("/dev/fuse").exists() {
        return Err("FUSE 3 mount unavailable: /dev/fuse is absent".to_string());
    }
    std::fs::create_dir_all(&mount_point)
        .map_err(|err| format!("create FUSE mount point {}: {}", mount_point, err))?;
    let (device, child) = mount_fusermount3(helper, &mount_point)?;
    Ok(MountedFuseSession {
        session: FuseSession::new(client),
        mount: FuseMount {
            mount_point,
            local_passthrough,
            rootless: true,
            ready: true,
        },
        device,
        helper: helper.to_string(),
        child: Some(child),
    })
}

fn expand_tilde(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return format!("{}/{}", home.trim_end_matches('/'), rest);
        }
    }
    if path == "~" {
        if let Ok(home) = std::env::var("HOME") {
            return home;
        }
    }
    path.to_string()
}

#[cfg(target_os = "linux")]
mod fusermount_ffi {
    use std::ffi::c_void;
    use std::os::unix::io::RawFd;

    pub const AF_UNIX: i32 = 1;
    pub const SOCK_STREAM: i32 = 1;
    pub const SCM_RIGHTS: i32 = 1;
    pub const F_SETFD: i32 = 2;
    pub const FD_CLOEXEC: i32 = 1;
    pub const MSG_CMSG_CLOEXEC: i32 = 0x4000_0000;

    #[repr(C)]
    pub struct IoVec {
        pub iov_base: *mut c_void,
        pub iov_len: usize,
    }

    #[repr(C)]
    pub struct MsgHdr {
        pub msg_name: *mut c_void,
        pub msg_namelen: u32,
        pub msg_iov: *mut IoVec,
        pub msg_iovlen: usize,
        pub msg_control: *mut c_void,
        pub msg_controllen: usize,
        pub msg_flags: i32,
    }

    extern "C" {
        pub fn socketpair(domain: i32, ty: i32, protocol: i32, sv: *mut RawFd) -> i32;
        pub fn recvmsg(fd: RawFd, msg: *mut MsgHdr, flags: i32) -> isize;
        pub fn fcntl(fd: RawFd, cmd: i32, ...) -> i32;
        pub fn close(fd: RawFd) -> i32;
        pub fn getuid() -> u32;
        pub fn getgid() -> u32;
    }
}

fn current_uid() -> u32 {
    #[cfg(target_os = "linux")]
    {
        return unsafe { fusermount_ffi::getuid() };
    }
    #[cfg(not(target_os = "linux"))]
    {
        0
    }
}

fn current_gid() -> u32 {
    #[cfg(target_os = "linux")]
    {
        return unsafe { fusermount_ffi::getgid() };
    }
    #[cfg(not(target_os = "linux"))]
    {
        0
    }
}

#[cfg(target_os = "linux")]
fn mount_fusermount3(
    helper: &str,
    mount_point: &str,
) -> Result<(std::fs::File, std::process::Child), String> {
    use std::os::unix::io::FromRawFd;
    use std::os::unix::net::UnixStream;

    // A plain (non-CLOEXEC) socketpair: the child `fusermount3` inherits the
    // handover socket at `_FUSE_COMMFD`; the parent end is CLOEXEC so the
    // child only sees its own.
    let mut fds = [0i32; 2];
    let rc = unsafe { fusermount_ffi::socketpair(fusermount_ffi::AF_UNIX, fusermount_ffi::SOCK_STREAM, 0, fds.as_mut_ptr()) };
    if rc != 0 {
        return Err(format!(
            "socketpair for fusermount3 failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    let parent_fd = fds[0];
    let child_fd = fds[1];
    unsafe {
        fusermount_ffi::fcntl(parent_fd, fusermount_ffi::F_SETFD, fusermount_ffi::FD_CLOEXEC);
    }
    // Keep the child's end open across exec by clearing CLOEXEC if std set it
    // (this socketpair came from the raw FFI call, so it is already clear).
    let opts = "rw,nosuid,nodev,fsname=jawnos-vfs,subtype=jawnos";
    let child = std::process::Command::new(helper)
        .arg("-o")
        .arg(opts)
        .arg("--")
        .arg(mount_point)
        .env("_FUSE_COMMFD", child_fd.to_string())
        .stdin(std::process::Stdio::null())
        .spawn()
        .map_err(|err| format!("spawn {}: {}", helper, err))?;
    // Our copy of the child end closes now; the child process holds it.
    unsafe {
        fusermount_ffi::close(child_fd);
    }
    let fuse_fd = match receive_fd(parent_fd) {
        Ok(fd) => fd,
        Err(err) => {
            unsafe {
                fusermount_ffi::close(parent_fd);
            }
            return Err(err);
        }
    };
    unsafe {
        fusermount_ffi::close(parent_fd);
    }
    let _ = std::any::type_name::<UnixStream>();
    let device = unsafe { std::fs::File::from_raw_fd(fuse_fd) };
    Ok((device, child))
}

#[cfg(target_os = "linux")]
fn receive_fd(sock: std::os::unix::io::RawFd) -> Result<std::os::unix::io::RawFd, String> {
    use fusermount_ffi::{IoVec, MsgHdr};
    let mut byte = [0u8; 1];
    let mut iov = IoVec {
        iov_base: byte.as_mut_ptr() as *mut std::ffi::c_void,
        iov_len: 1,
    };
    let mut cmsg_buf = [0u8; 64];
    let mut msg = MsgHdr {
        msg_name: std::ptr::null_mut(),
        msg_namelen: 0,
        msg_iov: &mut iov,
        msg_iovlen: 1,
        msg_control: cmsg_buf.as_mut_ptr() as *mut std::ffi::c_void,
        msg_controllen: cmsg_buf.len(),
        msg_flags: 0,
    };
    let n = unsafe { fusermount_ffi::recvmsg(sock, &mut msg, fusermount_ffi::MSG_CMSG_CLOEXEC) };
    if n <= 0 {
        return Err(format!(
            "fusermount3 did not hand back a /dev/fuse fd: {}",
            std::io::Error::last_os_error()
        ));
    }
    if msg.msg_controllen < 20 {
        return Err("fusermount3 handed back no file descriptor".to_string());
    }
    let level = i32::from_le_bytes([cmsg_buf[8], cmsg_buf[9], cmsg_buf[10], cmsg_buf[11]]);
    let cmsg_type = i32::from_le_bytes([cmsg_buf[12], cmsg_buf[13], cmsg_buf[14], cmsg_buf[15]]);
    if level != 1 || cmsg_type != fusermount_ffi::SCM_RIGHTS {
        return Err(format!(
            "unexpected fusermount3 cmsg level={} type={}",
            level, cmsg_type
        ));
    }
    let fd = i32::from_le_bytes([cmsg_buf[16], cmsg_buf[17], cmsg_buf[18], cmsg_buf[19]]);
    Ok(fd)
}

#[cfg(not(target_os = "linux"))]
fn mount_fusermount3(
    _helper: &str,
    _mount_point: &str,
) -> Result<(std::fs::File, std::process::Child), String> {
    Err("rootless FUSE 3 mount is Linux-only".to_string())
}

/// A prepared rootless FUSE 3 mount description.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FuseMount {
    /// Mount point (e.g. `~/JawnOS`).
    pub mount_point: String,
    /// `/local` bind pass-through target.
    pub local_passthrough: String,
    /// The mount is rootless (`fusermount3`, no root `mount(8)`).
    pub rootless: bool,
    /// The seam and helper are ready for the daemon session loop.
    pub ready: bool,
}

/// Prepare the rootless Linux FUSE 3 mount (`jawnos-vfsd`, `/dev/fuse` via
/// `fusermount3`, `/local` bind pass-through). Refuses with a clear message
/// when the host lacks the FUSE prerequisites; the session ring loop is the
/// daemon step.
pub fn mount_rootless(
    client: VfsClient,
    mount_point: &str,
    local_passthrough: &str,
) -> Result<FuseMount, String> {
    if mount_point.trim().is_empty() {
        return Err("FUSE mount point is blank".to_string());
    }
    if local_passthrough.trim().is_empty() {
        return Err("FUSE /local pass-through path is blank".to_string());
    }
    if fusermount3_program().is_none() {
        return Err("FUSE 3 mount unavailable: fusermount3 not found on PATH".to_string());
    }
    if !Path::new("/dev/fuse").exists() {
        return Err("FUSE 3 mount unavailable: /dev/fuse is absent".to_string());
    }
    let _dispatcher = FuseDispatcher::new(client);
    Ok(FuseMount {
        mount_point: mount_point.to_string(),
        local_passthrough: local_passthrough.to_string(),
        rootless: true,
        ready: true,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vfs::{NodeAttrs, PooledVfs};
    use crate::vfs_client::{VfsIdentity, VfsRoot};

    fn dispatcher() -> FuseDispatcher {
        let identity = VfsIdentity {
            device: "laptop".to_string(),
            owner: "alice".to_string(),
            app: "photos".to_string(),
            guest: false,
            shunned: false,
        };
        let mut client = VfsClient::new(PooledVfs::new()).with_identity(identity);
        client.declare_media_root().unwrap();
        FuseDispatcher::new(client)
    }

    #[test]
    fn fuse_dispatcher_reads_writes_commits_and_maps_posix_errors() {
        let mut d = dispatcher();
        // Create + write + commit + lookup + read.
        let handle = match d
            .dispatch(FuseOp::Create {
                path: "/apps/photos/a.jpg".to_string(),
                mode: 0o644,
                now_ms: 1_000,
            })
            .unwrap()
        {
            FuseReply::Opened(handle, attr) => {
                assert_eq!(attr.kind, "file");
                handle
            }
            other => panic!("expected Opened, got {:?}", other),
        };
        match d
            .dispatch(FuseOp::Write {
                handle,
                offset: 0,
                data: b"jpeg-bytes".to_vec(),
            })
            .unwrap()
        {
            FuseReply::Written(n) => assert_eq!(n, 10),
            other => panic!("expected Written, got {:?}", other),
        }
        assert_eq!(
            d.dispatch(FuseOp::Commit { handle, now_ms: 2_000 }).unwrap(),
            FuseReply::Empty
        );
        let attr = match d
            .dispatch(FuseOp::Lookup { path: "/apps/photos/a.jpg".to_string() })
            .unwrap()
        {
            FuseReply::Attr(attr) => attr,
            other => panic!("expected Attr, got {:?}", other),
        };
        assert_eq!(attr.size, 10);
        assert_eq!(attr.mode, 0o644);
        assert_eq!(attr.mtime_ms, 2_000);

        let read = d.dispatch(FuseOp::Open { path: "/apps/photos/a.jpg".to_string(), write: false }).unwrap();
        let read_handle = match read {
            FuseReply::Opened(handle, _) => handle,
            other => panic!("expected Opened, got {:?}", other),
        };
        match d
            .dispatch(FuseOp::Read { handle: read_handle, offset: 0, len: 10 })
            .unwrap()
        {
            FuseReply::Data(data) => assert_eq!(data, b"jpeg-bytes"),
            other => panic!("expected Data, got {:?}", other),
        }
        d.dispatch(FuseOp::Release { handle: read_handle }).unwrap();

        // Readdir, mkdir, rename, unlink, xattrs, symlink/readlink, statfs.
        d.dispatch(FuseOp::Mkdir {
            path: "/apps/photos/2026".to_string(),
            mode: 0o755,
            now_ms: 2_100,
        })
        .unwrap();
        d.dispatch(FuseOp::Rename {
            from: "/apps/photos/a.jpg".to_string(),
            to: "/apps/photos/2026/a.jpg".to_string(),
            now_ms: 2_200,
        })
        .unwrap();
        let entries = match d
            .dispatch(FuseOp::Readdir { path: "/apps/photos/2026".to_string() })
            .unwrap()
        {
            FuseReply::Entries(entries) => entries,
            other => panic!("expected Entries, got {:?}", other),
        };
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "a.jpg");

        d.dispatch(FuseOp::Setxattr {
            path: "/apps/photos/2026/a.jpg".to_string(),
            name: "user.jawnos.camera".to_string(),
            value: b"phone".to_vec(),
        })
        .unwrap();
        match d
            .dispatch(FuseOp::Getxattr {
                path: "/apps/photos/2026/a.jpg".to_string(),
                name: "user.jawnos.camera".to_string(),
            })
            .unwrap()
        {
            FuseReply::Data(value) => assert_eq!(value, b"phone"),
            other => panic!("expected xattr Data, got {:?}", other),
        }
        assert_eq!(
            d.dispatch(FuseOp::Setxattr {
                path: "/apps/photos/2026/a.jpg".to_string(),
                name: "security.other".to_string(),
                value: b"nope".to_vec(),
            }),
            Err(ENOTSUP)
        );
        assert_eq!(
            d.dispatch(FuseOp::Link {
                from: "/apps/photos/2026/a.jpg".to_string(),
                to: "/apps/photos/2026/b.jpg".to_string(),
            }),
            Err(EXDEV)
        );
        d.dispatch(FuseOp::Symlink {
            path: "/apps/photos/2026/current.jpg".to_string(),
            target: "a.jpg".to_string(),
            now_ms: 2_300,
        })
        .unwrap();
        match d
            .dispatch(FuseOp::Readlink { path: "/apps/photos/2026/current.jpg".to_string() })
            .unwrap()
        {
            FuseReply::Link(target) => assert_eq!(target, "/apps/photos/2026/a.jpg"),
            other => panic!("expected Link, got {:?}", other),
        }
        match d
            .dispatch(FuseOp::Statfs { path: "/apps/photos".to_string() })
            .unwrap()
        {
            FuseReply::Statfs(stats) => assert!(stats.live_files >= 1),
            other => panic!("expected Statfs, got {:?}", other),
        }
        d.dispatch(FuseOp::Unlink { path: "/apps/photos/2026/current.jpg".to_string() }).unwrap();
        assert_eq!(
            d.dispatch(FuseOp::Lookup { path: "/apps/photos/2026/current.jpg".to_string() }),
            Err(ENOENT)
        );

        // A shunned identity gets EACCES on every op (SVC_SHUNNED) before any
        // chunk/metadata is served.
        d.client.set_identity(VfsIdentity {
            device: "stolen".to_string(),
            owner: "alice".to_string(),
            app: "photos".to_string(),
            guest: false,
            shunned: true,
        });
        assert_eq!(
            d.dispatch(FuseOp::Lookup { path: "/apps/photos/2026/a.jpg".to_string() }),
            Err(EACCES)
        );
        assert_eq!(
            d.dispatch(FuseOp::Create {
                path: "/apps/photos/stolen.jpg".to_string(),
                mode: 0o644,
                now_ms: 3_000,
            }),
            Err(EACCES)
        );
    }

    #[test]
    fn root_schema_and_mount_helpers_are_dependency_free() {
        assert_eq!(ENOENT, 2);
        assert_eq!(EACCES, 13);
        assert_eq!(EXDEV, 18);
        assert_eq!(ENOTSUP, 95);
        // The helper is deterministic without a host mount; ready is only
        // claimed when fusermount3 and /dev/fuse exist.
        let mount = mount_rootless(dispatcher().client, "", "/local");
        assert!(mount.is_err());
        assert_eq!(fuse_mount_supported(), fusermount3_program().is_some() && Path::new("/dev/fuse").exists());
    }

    fn u32s(values: &[u32]) -> Vec<u8> {
        let mut out = Vec::new();
        for v in values {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out
    }

    fn cstr_payload(name: &str) -> Vec<u8> {
        let mut out = name.as_bytes().to_vec();
        out.push(0);
        out
    }

    fn reply_of(ring: &InProcessRing, unique: u64) -> (FuseOutHeader, Vec<u8>) {
        for raw in ring.replies() {
            if let Some((header, body)) = decode_reply(raw) {
                if header.unique == unique {
                    return (header, body);
                }
            }
        }
        panic!("no reply for unique {}", unique);
    }

    #[test]
    fn fuse_session_ring_loop_serves_kernel_requests_in_process() {
        let client = dispatcher().client;
        let mut session = FuseSession::new(client);
        let mut ring = InProcessRing::new();
        // INIT: 7.31, max_readahead 128 KiB, flags FUSE_ASYNC_READ|BIG_WRITES.
        ring.push(encode_request(
            FUSE_OP_INIT,
            1,
            0,
            &u32s(&[7, 31, 128 * 1024, 33, 0]),
        ));
        let apps_id = session.inodes.nodeid("/apps");
        let photos_id = session.inodes.nodeid("/apps/photos");
        // CREATE first: the fixture has no /apps tree until the write is
        // committed on RELEASE (the CAS commit creates the parent dirs).
        let mut create = u32s(&[0o101, 0o644, 0, 0]);
        create.extend_from_slice(&cstr_payload("a.txt"));
        ring.push(encode_request(FUSE_OP_CREATE, 3, photos_id, &create));
        session.run_loop(&mut ring).unwrap();
        let (init_header, init_body) = reply_of(&ring, 1);
        assert_eq!(init_header.error, 0);
        assert_eq!(read_u32(&init_body, 0), Some(7));
        assert_eq!(read_u32(&init_body, 4), Some(31));
        assert_eq!(read_u32(&init_body, 8), Some(128 * 1024));
        assert_eq!(init_body.len(), 32);
        let (_, create_body) = reply_of(&ring, 3);
        assert_eq!(create_body.len(), FUSE_ENTRY_OUT_LEN + FUSE_OPEN_OUT_LEN);
        let fh = read_u64(&create_body, FUSE_ENTRY_OUT_LEN).unwrap();
        assert!(session.write_handles.contains(&fh));

        // WRITE 5 bytes at offset 0, then RELEASE (the CAS commit).
        let mut write = Vec::new();
        write.extend_from_slice(&fh.to_le_bytes());
        write.extend_from_slice(&0u64.to_le_bytes());
        write.extend_from_slice(&5u32.to_le_bytes());
        write.extend_from_slice(&0u32.to_le_bytes());
        write.extend_from_slice(&0u64.to_le_bytes());
        write.extend_from_slice(&0u32.to_le_bytes());
        write.extend_from_slice(&0u32.to_le_bytes());
        write.extend_from_slice(b"hello");
        let write_raw = encode_request(FUSE_OP_WRITE, 5, 0, &write);
        let (write_header, write_body) = match session.handle_request(&write_raw) {
            Some(reply) => decode_reply(&reply).unwrap(),
            None => panic!("WRITE expects a reply"),
        };
        assert_eq!(write_header.error, 0);
        assert_eq!(read_u32(&write_body, 0), Some(5));
        let mut release = Vec::new();
        release.extend_from_slice(&fh.to_le_bytes());
        release.extend_from_slice(&u32s(&[0, 0]));
        release.extend_from_slice(&0u64.to_le_bytes());
        let (release_header, _) = match session.handle_request(&encode_request(FUSE_OP_RELEASE, 6, 0, &release)) {
            Some(reply) => decode_reply(&reply).unwrap(),
            None => panic!("RELEASE expects a reply"),
        };
        assert_eq!(release_header.error, 0);
        assert!(!session.write_handles.contains(&fh));

        // The committed write created the parent dirs: LOOKUP /apps and
        // /apps/photos now resolve.
        let mut ring_l = InProcessRing::new();
        ring_l.push(encode_request(FUSE_OP_LOOKUP, 20, FUSE_ROOT_ID, &cstr_payload("apps")));
        ring_l.push(encode_request(FUSE_OP_LOOKUP, 21, apps_id, &cstr_payload("photos")));
        session.run_loop(&mut ring_l).unwrap();
        let (l1, l1b) = reply_of(&ring_l, 20);
        assert_eq!(l1.error, 0);
        assert_eq!(l1b.len(), FUSE_ENTRY_OUT_LEN);
        assert_eq!(read_u64(&l1b, 0), Some(apps_id));
        let (l2, l2b) = reply_of(&ring_l, 21);
        assert_eq!(l2.error, 0);
        assert_eq!(l2b.len(), FUSE_ENTRY_OUT_LEN);
        assert_eq!(read_u64(&l2b, 0), Some(photos_id));

        // LOOKUP the committed file, OPEN read, READ it back.
        let mut ring2 = InProcessRing::new();
        ring2.push(encode_request(FUSE_OP_LOOKUP, 7, photos_id, &cstr_payload("a.txt")));
        ring2.push(encode_request(FUSE_OP_OPEN, 8, photos_id + 10, &u32s(&[0, 0])));
        session.run_loop(&mut ring2).unwrap();
        let (_, lookup2) = reply_of(&ring2, 7);
        let file_id = read_u64(&lookup2, 0).unwrap();
        assert_eq!(read_u64(&lookup2, 40 + 8), Some(5)); // fuse_attr.size (after the 40-byte entry header)
        // OPEN on the real file nodeid.
        let mut ring3 = InProcessRing::new();
        ring3.push(encode_request(FUSE_OP_OPEN, 9, file_id, &u32s(&[0, 0])));
        session.run_loop(&mut ring3).unwrap();
        let (open_header, open_body) = reply_of(&ring3, 9);
        assert_eq!(open_header.error, 0);
        let read_fh = read_u64(&open_body, 0).unwrap();
        let mut read = Vec::new();
        read.extend_from_slice(&read_fh.to_le_bytes());
        read.extend_from_slice(&0u64.to_le_bytes());
        read.extend_from_slice(&5u32.to_le_bytes());
        read.extend_from_slice(&u32s(&[0, 0]));
        read.extend_from_slice(&0u64.to_le_bytes());
        read.extend_from_slice(&u32s(&[0, 0]));
        let (read_header, read_body) = match session.handle_request(&encode_request(FUSE_OP_READ, 10, file_id, &read)) {
            Some(reply) => decode_reply(&reply).unwrap(),
            None => panic!("READ expects a reply"),
        };
        assert_eq!(read_header.error, 0);
        assert_eq!(read_body, b"hello");

        // GETATTR, READDIR, STATFS, xattrs, LINK (EXDEV), FORGET (no reply), unknown op (ENOSYS).
        let mut ring4 = InProcessRing::new();
        ring4.push(encode_request(FUSE_OP_GETATTR, 11, file_id, &u32s(&[0, 0, 0, 0])));
        let mut readdir_payload = Vec::new();
        readdir_payload.extend_from_slice(&0u64.to_le_bytes());
        readdir_payload.extend_from_slice(&0u64.to_le_bytes());
        readdir_payload.extend_from_slice(&4096u32.to_le_bytes());
        readdir_payload.extend_from_slice(&0u32.to_le_bytes());
        ring4.push(encode_request(FUSE_OP_READDIR, 12, photos_id, &readdir_payload));
        ring4.push(encode_request(FUSE_OP_STATFS, 13, photos_id, &[]));
        let mut setx = u32s(&[1, 0]);
        setx.extend_from_slice(&cstr_payload("user.jawnos.k"));
        setx.extend_from_slice(b"v");
        ring4.push(encode_request(FUSE_OP_SETXATTR, 14, file_id, &setx));
        let mut getx = u32s(&[0, 0]);
        getx.extend_from_slice(&cstr_payload("user.jawnos.k"));
        ring4.push(encode_request(FUSE_OP_GETXATTR, 15, file_id, &getx));
        let mut link_payload = file_id.to_le_bytes().to_vec();
        link_payload.extend_from_slice(&cstr_payload("b.txt"));
        ring4.push(encode_request(FUSE_OP_LINK, 16, photos_id, &link_payload));
        ring4.push(encode_request(FUSE_OP_FORGET, 17, read_fh, &0u64.to_le_bytes()));
        ring4.push(encode_request(99, 18, FUSE_ROOT_ID, &[]));
        session.run_loop(&mut ring4).unwrap();
        assert_eq!(reply_of(&ring4, 11).0.error, 0);
        assert_eq!(reply_of(&ring4, 11).1.len(), FUSE_ATTR_OUT_LEN);
        let (_, dir_body) = reply_of(&ring4, 12);
        assert!(dir_body.len() > FUSE_DIRENT_HEADER_LEN);
        let names = String::from_utf8_lossy(&dir_body).to_string();
        assert!(names.contains("a.txt"));
        assert!(names.contains(".."));
        assert_eq!(reply_of(&ring4, 13).1.len(), 80);
        assert_eq!(reply_of(&ring4, 14).0.error, 0);
        let (_, getx_body) = reply_of(&ring4, 15);
        assert_eq!(read_u32(&getx_body, 0), Some(1));
        assert_eq!(reply_of(&ring4, 16).0.error, -EXDEV);
        assert!(session.handle_request(&encode_request(FUSE_OP_FORGET, 19, apps_id, &0u64.to_le_bytes())).is_none());
        assert_eq!(reply_of(&ring4, 18).0.error, -ENOSYS);
        assert_eq!(ring4.replies().len(), 7); // FORGET is the only no-reply op
        assert!(session.requests >= 18);
        assert!(session.replies >= 16);
    }

    #[test]
    fn repeated_file_helper_repeats_pattern_manifest_and_reads_back() {
        let mut vfs = PooledVfs::new();
        let attrs = NodeAttrs::file("house", 1_000);
        let pattern = b"abcdefgh".to_vec();
        let outcome = vfs
            .put_repeated_file("/big/repeat.bin", &pattern, 3, &attrs)
            .expect("put repeated file");
        assert_eq!(outcome.node.size, 24);
        assert_eq!(outcome.chunk_refs.len(), 3);
        assert_eq!(outcome.chunk_refs[0].offset, 0);
        assert_eq!(outcome.chunk_refs[1].offset, 8);
        assert_eq!(outcome.chunk_refs[2].offset, 16);
        assert_eq!(vfs.read_file("/big/repeat.bin").unwrap(), b"abcdefghabcdefghabcdefgh");
        assert!(vfs.put_repeated_file("/x", &[], 1, &attrs).is_err());
        assert!(vfs.put_repeated_file("/x", &pattern, 0, &attrs).is_err());
    }
}
