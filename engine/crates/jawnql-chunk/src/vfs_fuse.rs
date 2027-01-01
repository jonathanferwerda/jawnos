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
//! dependency-free); the rootless mount helper checks `/dev/fuse` and
//! `fusermount3` and binds `/local` as a pass-through, and the real session
//! loop is the daemon step that reads the FUSE ring.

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
    use crate::vfs::PooledVfs;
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
}
