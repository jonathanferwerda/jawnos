//! Read-only content-hash import scanner for the pooled VFS (job 00001151,
//! docs/jawnql.md decision 25 "Migration design", 00001142).
//!
//! Shared by `examples/vfs_import_scan.rs` (the CLI/measurement tool) and
//! `tests/vfs_import_scan.rs` (the crate tests). It uses only the public
//! `jawnql_chunk::vfs` API: it never moves, renames or deletes a source file.

#![allow(dead_code)]

use jawnql_chunk::vfs::{self, CommitOutcome, NodeAttrs, PooledVfs};
use jawnql_chunk::{Chunker, ChunkStore, Compression};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// The VFS 1 MiB chunk profile (job 00001137: min 256 KiB, mask 0xFFFFF, max 4 MiB).
pub const VFS_MIN_CHUNK: usize = 256 * 1024;
pub const VFS_MASK: u64 = 1024 * 1024 - 1;
pub const VFS_MAX_CHUNK: usize = 4 * 1024 * 1024;

/// The `subs::location_types()` set: one subfolder per location under an
/// `archive_dir` machine root.
pub const LOCATION_TYPES: [&str; 7] = [
    "music", "download", "photo", "document", "video", "scan", "rec",
];

/// Owner identity carried on every imported node.
pub const HOUSE_OWNER: &str = "house";

/// Directory names that never get a `vfs_node` (local-only / cache / vcs).
pub const LOCAL_ONLY_DIRS: [&str; 6] =
    [".presence", ".git", "target", "node_modules", "__pycache__", ".cache"];

pub fn vfs_chunker() -> Chunker {
    Chunker::new(VFS_MIN_CHUNK, VFS_MASK, VFS_MAX_CHUNK)
}

pub fn new_vfs(compression: Compression) -> PooledVfs {
    PooledVfs::with_parts(ChunkStore::new(), vfs_chunker(), compression)
}

/// One import root: an archive_dir machine root (`location == "*"`, expanded
/// into the `LOCATION_TYPES` subfolders that exist) or a file-location root
/// (a fixed location type such as `photo`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportRoot {
    pub machine: String,
    pub location: String,
    pub path: PathBuf,
}

impl ImportRoot {
    pub fn archive_dir(machine: &str, path: impl Into<PathBuf>) -> Self {
        ImportRoot {
            machine: machine.to_string(),
            location: "*".to_string(),
            path: path.into(),
        }
    }

    pub fn location(machine: &str, location: &str, path: impl Into<PathBuf>) -> Self {
        ImportRoot {
            machine: machine.to_string(),
            location: location.to_string(),
            path: path.into(),
        }
    }
}

/// Skip rule for paths that must never get a `vfs_node` (docs/jawnql.md
/// decision 25: `@house_local_settings`/`$gb::forbidden`, `~/.presence`,
/// build/cache dirs, live SQLite/WAL, device-only recordings and `/local/...`).
pub fn local_only_reason(rel: &str, extra_prefixes: &[String]) -> Option<&'static str> {
    let rel = rel.trim_start_matches('/');
    for part in rel.split('/') {
        if LOCAL_ONLY_DIRS.contains(&part) {
            return Some("local-only dir");
        }
        if part == "local" {
            return Some("/local/ path");
        }
    }
    let lower = rel.to_ascii_lowercase();
    if lower == "local" || lower.starts_with("local/") {
        return Some("/local/ path");
    }
    let name = lower.rsplit('/').next().unwrap_or(&lower);
    if name.ends_with(".db")
        || name.ends_with(".db-wal")
        || name.ends_with(".db-shm")
        || name.ends_with(".sqlite")
        || name.ends_with("-wal")
        || name.ends_with("-shm")
    {
        return Some("live SQLite/WAL");
    }
    if name.ends_with(".inprogress") || name.ends_with(".tmp") || name.ends_with(".part") {
        return Some("device-only recording/temp");
    }
    for prefix in extra_prefixes {
        let p = prefix.trim_matches('/');
        if !p.is_empty()
            && (rel == p
                || rel.starts_with(&format!("{p}/"))
                || rel.split('/').any(|seg| seg == p))
        {
            return Some("configured local-only prefix");
        }
    }
    None
}

#[derive(Debug, Clone)]
pub struct ScanOptions {
    /// Per-machine import record (lexicographic last-completed path).
    pub checkpoint_file: Option<PathBuf>,
    /// Checkpoint every N files (default 100).
    pub checkpoint_every: usize,
    /// Stop at the first checkpoint after this many files (simulated crash).
    pub stop_after_files: Option<usize>,
    /// Resume from the checkpoint record (skip paths <= last_completed).
    pub resume: bool,
    /// Shunned machines (decision 21): their roots are refused.
    pub shunned: Vec<String>,
    /// Compression stance for the collection policy (default Auto).
    pub compression: Compression,
    /// Extra local-only path prefixes (relative to the location root).
    pub local_only_prefixes: Vec<String>,
}

impl Default for ScanOptions {
    fn default() -> Self {
        ScanOptions {
            checkpoint_file: None,
            checkpoint_every: 100,
            stop_after_files: None,
            resume: false,
            shunned: Vec::new(),
            compression: Compression::Auto,
            local_only_prefixes: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct ScanReport {
    pub roots: usize,
    pub files_seen: usize,
    pub files_processed: usize,
    pub files_skipped_local: usize,
    pub files_skipped_resume: usize,
    pub files_missing: usize,
    pub files_idempotent: usize,
    pub files_written: usize,
    pub files_conflict: usize,
    pub bytes_read: u64,
    pub chunks_added: usize,
    pub chunks_deduped: usize,
    pub new_revisions: usize,
    pub stop_after_hit: bool,
    pub checkpoint_last: Option<String>,
    pub elapsed_ms: u128,
}

enum ImportOutcome {
    Idempotent,
    Written {
        chunks_added: usize,
        chunks_deduped: usize,
        revision: u64,
    },
    Conflict {
        conflict_path: String,
        chunks_added: usize,
        chunks_deduped: usize,
        revision: u64,
    },
}

fn mtime_ms(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Recursively list files under `root`, sorted by relative path.
fn list_files(root: &Path) -> Vec<(String, PathBuf, i64, u64)> {
    fn walk(dir: &Path, prefix: &str, out: &mut Vec<(String, PathBuf, i64, u64)>) {
        let Ok(rd) = fs::read_dir(dir) else { return };
        let mut entries: Vec<_> = rd.filter_map(|e| e.ok()).collect();
        entries.sort_by_key(|e| e.file_name());
        for entry in entries {
            let Ok(ft) = entry.file_type() else { continue };
            let name = entry.file_name().to_string_lossy().to_string();
            let rel = if prefix.is_empty() {
                name.clone()
            } else {
                format!("{prefix}/{name}")
            };
            let path = entry.path();
            if ft.is_dir() {
                walk(&path, &rel, out);
            } else if ft.is_file() {
                if let Ok(meta) = entry.metadata() {
                    out.push((rel, path, mtime_ms(&meta), meta.len()));
                }
            }
        }
    }
    let mut out = Vec::new();
    walk(root, "", &mut out);
    out.sort_by(|a, b| a.0.cmp(&b.0));
    out
}

/// Expand archive_dir roots into their existing location subfolders.
pub fn expand_roots(roots: &[ImportRoot]) -> Vec<ImportRoot> {
    let mut out = Vec::new();
    for root in roots {
        if root.location == "*" {
            for loc in LOCATION_TYPES {
                let sub = root.path.join(loc);
                if sub.is_dir() {
                    out.push(ImportRoot {
                        machine: root.machine.clone(),
                        location: loc.to_string(),
                        path: sub,
                    });
                }
            }
        } else {
            out.push(root.clone());
        }
    }
    out
}

type CheckpointKey = (String, String, String);

fn checkpoint_key(machine: &str, location: &str, root: &Path) -> CheckpointKey {
    (
        machine.to_string(),
        location.to_string(),
        root.to_string_lossy().to_string(),
    )
}

fn load_checkpoint(path: &Path) -> BTreeMap<CheckpointKey, String> {
    let mut map = BTreeMap::new();
    let Ok(text) = fs::read_to_string(path) else { return map };
    for line in text.lines() {
        let mut fields = BTreeMap::new();
        for part in line.split('\t') {
            if let Some((k, v)) = part.split_once('=') {
                fields.insert(k.to_string(), v.to_string());
            }
        }
        if let (Some(m), Some(l), Some(r), Some(last)) = (
            fields.get("machine"),
            fields.get("location"),
            fields.get("root"),
            fields.get("last_completed"),
        ) {
            map.insert((m.clone(), l.clone(), r.clone()), last.clone());
        }
    }
    map
}

fn save_checkpoint(path: &Path, key: &CheckpointKey, last_completed: &str, files: usize, bytes: u64) {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            let _ = fs::create_dir_all(parent);
        }
    }
    let mut map: BTreeMap<CheckpointKey, String> = BTreeMap::new();
    if let Ok(text) = fs::read_to_string(path) {
        for line in text.lines() {
            let mut fields = BTreeMap::new();
            for part in line.split('\t') {
                if let Some((k, v)) = part.split_once('=') {
                    fields.insert(k.to_string(), v.to_string());
                }
            }
            if let (Some(m), Some(l), Some(r), Some(last)) = (
                fields.get("machine"),
                fields.get("location"),
                fields.get("root"),
                fields.get("last_completed"),
            ) {
                map.insert((m.clone(), l.clone(), r.clone()), last.clone());
            }
        }
    }
    map.insert(key.clone(), last_completed.to_string());
    let mut out = String::new();
    for ((m, l, r), last) in &map {
        out.push_str(&format!(
            "machine={m}\tlocation={l}\troot={r}\tlast_completed={last}\tcheckpoint_files={files}\tcheckpoint_bytes={bytes}\n"
        ));
    }
    let _ = fs::write(path, out);
}

fn import_file(
    vfs: &mut PooledVfs,
    canonical: &str,
    data: &[u8],
    attrs: &NodeAttrs,
    machine: &str,
    mtime_ms: i64,
) -> Result<ImportOutcome, String> {
    if let Some(node) = vfs.resolve(canonical) {
        if !node.tombstone && node.content_hash == Some(vfs::content_hash(data)) {
            return Ok(ImportOutcome::Idempotent);
        }
        // A differing hash at the same path follows the conflict policy: pass a
        // stale parent_revision (0) so put_file_cas writes an explicit
        // `<name> (conflict <machine> <mtime>)` copy and never overwrites.
        let outcome = vfs
            .put_file_cas(canonical, data, attrs, 0, machine, mtime_ms)
            .map_err(|e| format!("{canonical}: {e:?}"))?;
        return Ok(match outcome {
            CommitOutcome::Written(o) => ImportOutcome::Written {
                chunks_added: o.chunks_added,
                chunks_deduped: o.chunks_deduped,
                revision: o.node.revision,
            },
            CommitOutcome::NoOp { .. } => ImportOutcome::Idempotent,
            CommitOutcome::Conflict {
                conflict_path,
                written,
            } => ImportOutcome::Conflict {
                conflict_path,
                chunks_added: written.chunks_added,
                chunks_deduped: written.chunks_deduped,
                revision: written.node.revision,
            },
        });
    }
    let outcome = vfs
        .put_file(canonical, data, attrs)
        .map_err(|e| format!("{canonical}: {e:?}"))?;
    Ok(ImportOutcome::Written {
        chunks_added: outcome.chunks_added,
        chunks_deduped: outcome.chunks_deduped,
        revision: outcome.node.revision,
    })
}

/// Run the scanner over `roots`, importing into `vfs`. Read-only on the source
/// tree; resumes from and writes the checkpoint record; refuses shunned
/// machines.
pub fn scan_roots(
    vfs: &mut PooledVfs,
    roots: &[ImportRoot],
    opts: &ScanOptions,
) -> Result<ScanReport, String> {
    for root in roots {
        if opts.shunned.iter().any(|m| m == &root.machine) {
            return Err(format!(
                "shunned machine {}: import refused (decision 21)",
                root.machine
            ));
        }
    }
    let expanded = expand_roots(roots);
    let mut report = ScanReport {
        roots: expanded.len(),
        ..Default::default()
    };
    let checkpoint = if opts.resume {
        opts.checkpoint_file
            .as_deref()
            .map(load_checkpoint)
            .unwrap_or_default()
    } else {
        BTreeMap::new()
    };
    let start = Instant::now();
    let every = opts.checkpoint_every.max(1);

    'roots: for root in &expanded {
        if !root.path.is_dir() {
            continue;
        }
        let key = checkpoint_key(&root.machine, &root.location, &root.path);
        let last_completed = checkpoint.get(&key).cloned();
        let files = list_files(&root.path);
        let mut last_rel: Option<String> = None;
        for (rel, abs, mtime, _size) in files {
            report.files_seen += 1;
            if local_only_reason(&rel, &opts.local_only_prefixes).is_some() {
                report.files_skipped_local += 1;
                continue;
            }
            if let Some(last) = &last_completed {
                if rel.as_str() <= last.as_str() {
                    report.files_skipped_resume += 1;
                    continue;
                }
            }
            let Ok(data) = fs::read(&abs) else {
                report.files_missing += 1;
                continue;
            };
            report.bytes_read += data.len() as u64;
            report.files_processed += 1;
            let canonical = format!("/archive/{}/{}", root.location, rel);
            let attrs = NodeAttrs::file(HOUSE_OWNER, mtime);
            match import_file(vfs, &canonical, &data, &attrs, &root.machine, mtime) {
                Ok(ImportOutcome::Idempotent) => report.files_idempotent += 1,
                Ok(ImportOutcome::Written {
                    chunks_added,
                    chunks_deduped,
                    ..
                }) => {
                    report.files_written += 1;
                    report.new_revisions += 1;
                    report.chunks_added += chunks_added;
                    report.chunks_deduped += chunks_deduped;
                }
                Ok(ImportOutcome::Conflict {
                    conflict_path,
                    chunks_added,
                    chunks_deduped,
                    ..
                }) => {
                    report.files_conflict += 1;
                    report.new_revisions += 1;
                    report.chunks_added += chunks_added;
                    report.chunks_deduped += chunks_deduped;
                    let _ = conflict_path;
                }
                Err(e) => return Err(e),
            }
            if report.files_processed % every == 0 {
                if let Some(cp) = opts.checkpoint_file.as_deref() {
                    save_checkpoint(
                        cp,
                        &key,
                        &rel,
                        report.files_processed,
                        report.bytes_read,
                    );
                }
                report.checkpoint_last = Some(format!("{}/{}", root.location, rel));
            }
            last_rel = Some(rel.clone());
            if let Some(limit) = opts.stop_after_files {
                if report.files_processed >= limit {
                    report.stop_after_hit = true;
                    break 'roots;
                }
            }
        }
        // A root that finished is checkpointed too, so a resume skips the whole
        // completed root and re-reads at most the interrupted file.
        if let (Some(cp), Some(last)) = (opts.checkpoint_file.as_deref(), last_rel.as_deref()) {
            save_checkpoint(cp, &key, last, report.files_processed, report.bytes_read);
            report.checkpoint_last = Some(format!("{}/{}", root.location, last));
        }
    }
    report.elapsed_ms = start.elapsed().as_millis();
    Ok(report)
}
