//! Integration tests for the pooled-VFS read-only content-hash import scanner
//! (job 00001151, docs/jawnql.md decision 25 "Migration design").

#[path = "support/vfs_import.rs"]
mod vfs_import;

use jawnql_chunk::vfs::PooledVfs;
use jawnql_chunk::Compression;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};
use vfs_import::{
    expand_roots, local_only_reason, new_vfs, scan_roots, vfs_chunker, ImportRoot, ScanOptions,
    VFS_MASK, VFS_MAX_CHUNK, VFS_MIN_CHUNK,
};

fn temp_root(tag: &str) -> PathBuf {
    static N: AtomicU32 = AtomicU32::new(0);
    let n = N.fetch_add(1, Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!(
        "jawnql-vfs-import-{tag}-{}-{n}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("temp root");
    dir
}

fn write(root: &Path, rel: &str, data: &[u8]) {
    let p = root.join(rel);
    if let Some(parent) = p.parent() {
        fs::create_dir_all(parent).expect("parent");
    }
    fs::write(&p, data).expect("write");
}

/// Deterministic pseudo-media bytes (incompressible-ish, distinct per seed).
fn blob(seed: u64, len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    let mut x = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) ^ 0x2545_f491_4f6c_dd1d;
    while out.len() < len {
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        out.extend_from_slice(&x.wrapping_mul(0x2545_f491_4f6c_dd1d).to_le_bytes());
    }
    out.truncate(len);
    out
}

fn tree_snapshot(root: &Path) -> Vec<(String, u64)> {
    fn walk(dir: &Path, prefix: &str, out: &mut Vec<(String, u64)>) {
        let Ok(rd) = fs::read_dir(dir) else { return };
        let mut entries: Vec<_> = rd.filter_map(|e| e.ok()).collect();
        entries.sort_by_key(|e| e.file_name());
        for e in entries {
            let name = e.file_name().to_string_lossy().to_string();
            let rel = if prefix.is_empty() {
                name
            } else {
                format!("{prefix}/{name}")
            };
            let path = e.path();
            if path.is_dir() {
                walk(&path, &rel, out);
            } else if let Ok(meta) = path.metadata() {
                out.push((rel, meta.len()));
            }
        }
    }
    let mut out = Vec::new();
    walk(root, "", &mut out);
    out
}

#[test]
fn chunker_is_the_vfs_1mib_profile() {
    let c = vfs_chunker();
    assert_eq!(c.min_size, VFS_MIN_CHUNK);
    assert_eq!(c.mask, VFS_MASK);
    assert_eq!(c.max_size, VFS_MAX_CHUNK);
    assert_eq!((c.min_size, c.mask, c.max_size), (256 * 1024, 1024 * 1024 - 1, 4 * 1024 * 1024));
}

#[test]
fn local_only_rules_skip_presence_db_wal_build_cache_and_local_paths() {
    assert!(local_only_reason(".presence/state.json", &[]).is_some());
    assert!(local_only_reason("photo/.presence/cache.tmp", &[]).is_some());
    assert!(local_only_reason("photo/jawnos.db", &[]).is_some());
    assert!(local_only_reason("photo/jawnos.db-wal", &[]).is_some());
    assert!(local_only_reason("photo/jawnos.db-shm", &[]).is_some());
    assert!(local_only_reason("photo/target/build.o", &[]).is_some());
    assert!(local_only_reason("photo/local/scratch.txt", &[]).is_some());
    assert!(local_only_reason("video/clip.inprogress", &[]).is_some());
    assert!(local_only_reason("photo/IMG_0001.jpg", &[]).is_none());
    assert!(local_only_reason("photo/2027/IMG_0001.jpg", &[]).is_none());
    assert!(
        local_only_reason("photo/private/x.jpg", &["private".to_string()]).is_some(),
        "a configured local-only prefix is skipped"
    );
}

#[test]
fn scan_walks_archive_dir_locations_creates_nodes_and_never_touches_sources() {
    let base = temp_root("walk");
    let archive = base.join("archive");
    write(&archive, "photo/IMG_0001.jpg", &blob(1, 600 * 1024));
    write(&archive, "photo/2027/IMG_0002.jpg", &blob(2, 300 * 1024));
    write(&archive, "music/track.bin", &blob(3, 200 * 1024));
    write(&archive, "document/notes.jsonl", b"one\ntwo\nthree\n");
    // Local-only junk: never imported, never removed.
    write(&archive, "photo/.presence/state.json", b"{}");
    write(&archive, "photo/jawnos.db-wal", b"wal");
    write(&archive, "photo/local/scratch.txt", b"local");
    write(&archive, "photo/target/build.o", b"obj");
    write(&archive, "video/clip.inprogress", b"open");

    let before = tree_snapshot(&archive);
    let roots = vec![ImportRoot::archive_dir("archive", &archive)];
    let mut vfs = new_vfs(Compression::Auto);
    let report = scan_roots(&mut vfs, &roots, &ScanOptions::default()).expect("scan");

    assert_eq!(report.roots, 4, "photo, music, document and video location subfolders exist");
    assert_eq!(report.files_processed, 4, "only the four real files are imported");
    assert_eq!(report.files_skipped_local, 5, "five local-only files skipped");
    assert_eq!(report.files_written, 4);

    // Nodes under /archive/<location>/<relative path>, parent dirs created.
    for path in [
        "/archive/photo/IMG_0001.jpg",
        "/archive/photo/2027/IMG_0002.jpg",
        "/archive/music/track.bin",
        "/archive/document/notes.jsonl",
    ] {
        let node = vfs.resolve(path).unwrap_or_else(|| panic!("node {path} exists"));
        assert_eq!(node.size > 0, true, "{path} has a size");
    }
    for dir in ["/archive/photo", "/archive/photo/2027", "/archive/music", "/archive/document", "/archive"] {
        let node = vfs.node(dir).unwrap_or_else(|_| panic!("dir {dir} exists"));
        assert_eq!(node.kind, jawnql_chunk::vfs::VfsNodeKind::Dir, "{dir} is a dir");
    }
    assert!(vfs.resolve("/archive/photo/.presence/state.json").is_none());
    assert!(vfs.resolve("/archive/photo/jawnos.db-wal").is_none());
    assert!(vfs.resolve("/archive/photo/local/scratch.txt").is_none());

    // Read-back round-trips the imported file.
    let got = vfs.read_file("/archive/photo/2027/IMG_0002.jpg").expect("read back");
    assert_eq!(got, blob(2, 300 * 1024));

    // Read-only: the source tree is byte-for-byte the same list (nothing moved,
    // renamed or deleted).
    assert_eq!(tree_snapshot(&archive), before, "source tree untouched by the import");
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn scan_dedupes_and_second_pass_is_idempotent() {
    let base = temp_root("dedupe");
    let archive = base.join("archive");
    let data = blob(9, 1024 * 1024);
    write(&archive, "photo/IMG_a.jpg", &data);
    write(&archive, "photo/IMG_b.jpg", &data); // identical duplicate copy
    write(&archive, "video/clip.mp4", &blob(10, 700 * 1024));
    let roots = vec![ImportRoot::archive_dir("archive", &archive)];
    let mut vfs = new_vfs(Compression::Auto);
    let first = scan_roots(&mut vfs, &roots, &ScanOptions::default()).expect("first pass");
    assert_eq!(first.files_processed, 3);
    assert_eq!(first.files_written, 3);
    assert!(
        first.chunks_deduped >= 1,
        "the identical duplicate file adds no stored chunk (deduped {})",
        first.chunks_deduped
    );
    let stats_first = vfs.stats();
    let rev_a = vfs.node("/archive/photo/IMG_a.jpg").unwrap().revision;

    // Second full pass: unchanged files are a no-op (0 new chunks, 0 new revisions).
    let second = scan_roots(&mut vfs, &roots, &ScanOptions::default()).expect("second pass");
    assert_eq!(second.files_processed, 3);
    assert_eq!(second.files_written, 0);
    assert_eq!(second.files_idempotent, 3);
    assert_eq!(second.files_conflict, 0);
    assert_eq!(second.chunks_added, 0, "0 new chunks on the second pass");
    assert_eq!(second.new_revisions, 0, "0 new node revisions on the second pass");
    let stats_second = vfs.stats();
    assert_eq!(stats_second.nodes, stats_first.nodes);
    assert_eq!(stats_second.stored_bytes, stats_first.stored_bytes);
    assert_eq!(stats_second.unique_chunks, stats_first.unique_chunks);
    assert_eq!(vfs.node("/archive/photo/IMG_a.jpg").unwrap().revision, rev_a);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn scan_conflict_copy_on_differing_hash_and_cas_revision_on_changed_file() {
    let base = temp_root("conflict");
    let archive = base.join("archive");
    write(&archive, "photo/IMG_a.jpg", &blob(21, 400 * 1024));
    let roots = vec![ImportRoot::archive_dir("archive", &archive)];
    let mut vfs = new_vfs(Compression::Auto);
    scan_roots(&mut vfs, &roots, &ScanOptions::default()).expect("first pass");
    let original = vfs.node("/archive/photo/IMG_a.jpg").unwrap().clone();

    // Same path, different content: explicit conflict copy, original untouched.
    write(&archive, "photo/IMG_a.jpg", &blob(22, 450 * 1024));
    let second = scan_roots(&mut vfs, &roots, &ScanOptions::default()).expect("conflict pass");
    assert_eq!(second.files_conflict, 1, "a differing hash at the same path makes a conflict copy");
    assert_eq!(second.new_revisions, 1);
    let still_original = vfs.node("/archive/photo/IMG_a.jpg").unwrap().clone();
    assert_eq!(still_original.revision, original.revision, "original node untouched");
    assert_eq!(still_original.content_hash, original.content_hash);
    let conflict: Vec<_> = vfs
        .nodes()
        .values()
        .filter(|n| n.name.starts_with("IMG_a.jpg (conflict archive "))
        .collect();
    assert_eq!(conflict.len(), 1, "one conflict copy exists beside the original");
    assert_ne!(conflict[0].content_hash, original.content_hash);
    assert!(conflict[0].name.ends_with(')'), "conflict name carries the machine and mtime: {}", conflict[0].name);
    assert_eq!(vfs.read_file("/archive/photo/IMG_a.jpg").expect("read"), blob(21, 400 * 1024));
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn scan_checkpoint_resumes_lexicographically_and_rereads_at_most_one_file() {
    let base = temp_root("resume");
    let archive = base.join("archive");
    write(&archive, "photo/a.jpg", &blob(31, 200 * 1024));
    write(&archive, "photo/b.jpg", &blob(32, 200 * 1024));
    write(&archive, "photo/c.jpg", &blob(33, 200 * 1024));
    write(&archive, "photo/d.jpg", &blob(34, 200 * 1024));
    write(&archive, "photo/e.jpg", &blob(35, 200 * 1024));
    let roots = vec![ImportRoot::archive_dir("archive", &archive)];
    let checkpoint = base.join("checkpoint.tsv");
    let mut vfs = new_vfs(Compression::Auto);

    // Simulated crash after 4 files with a checkpoint every 3: last checkpoint
    // is file c.jpg.
    let stop = ScanOptions {
        checkpoint_file: Some(checkpoint.clone()),
        checkpoint_every: 3,
        stop_after_files: Some(4),
        ..Default::default()
    };
    let first = scan_roots(&mut vfs, &roots, &stop).expect("first run");
    assert!(first.stop_after_hit);
    assert_eq!(first.files_processed, 4);
    let text = fs::read_to_string(&checkpoint).expect("checkpoint written");
    assert!(text.contains("machine=archive"), "checkpoint carries the scanner fingerprint");
    assert!(text.contains("location=photo"));
    assert!(text.contains("last_completed=c.jpg"), "checkpoint last completed path: {text}");
    assert!(text.contains("checkpoint_files=3"));

    // Resume: skips a, b, c (<= c.jpg), re-reads only the interrupted d.jpg.
    let resume = ScanOptions {
        checkpoint_file: Some(checkpoint.clone()),
        checkpoint_every: 3,
        resume: true,
        ..Default::default()
    };
    let tail = scan_roots(&mut vfs, &roots, &resume).expect("resume run");
    assert_eq!(tail.files_skipped_resume, 3, "a, b, c skipped from the checkpoint");
    assert_eq!(tail.files_processed, 2, "d and e processed after resume");
    assert_eq!(tail.files_idempotent, 1, "d was imported before the crash and is now idempotent");
    assert_eq!(tail.files_written, 1, "e is newly written");
    let re_read = first.files_processed - tail.files_skipped_resume;
    assert_eq!(re_read, 1, "at most the interrupted file is re-read on resume");

    // A completed pass checkpoint then a full resume is a pure no-op.
    let done = ScanOptions {
        checkpoint_file: Some(checkpoint.clone()),
        checkpoint_every: 1,
        resume: true,
        ..Default::default()
    };
    let after = scan_roots(&mut vfs, &roots, &done).expect("post-resume pass");
    assert_eq!(after.files_written, 0);
    assert_eq!(after.chunks_added, 0);
    assert_eq!(after.new_revisions, 0);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn scan_refuses_shunned_machine_import() {
    let base = temp_root("shun");
    let archive = base.join("archive");
    write(&archive, "photo/IMG_a.jpg", &blob(41, 300 * 1024));
    let roots = vec![ImportRoot::archive_dir("archive", &archive)];
    let mut vfs: PooledVfs = new_vfs(Compression::Auto);
    let opts = ScanOptions {
        shunned: vec!["archive".to_string()],
        ..Default::default()
    };
    let err = scan_roots(&mut vfs, &roots, &opts).expect_err("shunned machine refused");
    assert!(err.contains("shunned machine archive"), "clear refusal: {err}");
    assert_eq!(vfs.stats().files, 0, "no file node is created from a shunned machine");
    assert!(vfs.stats().nodes <= 1, "only the root dir may exist, got {}", vfs.stats().nodes);
    // The same roots import fine once the shun is lifted.
    let ok = scan_roots(&mut vfs, &roots, &ScanOptions::default()).expect("not shunned");
    assert_eq!(ok.files_written, 1);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn archive_dir_roots_expand_to_location_subfolders_and_locations_are_fixed() {
    let base = temp_root("roots");
    let archive = base.join("archive");
    for loc in ["music", "photo", "video"] {
        fs::create_dir_all(archive.join(loc)).expect("loc dir");
    }
    fs::create_dir_all(archive.join("not-a-location")).expect("other dir");
    let fixed = base.join("Pictures");
    fs::create_dir_all(&fixed).expect("fixed loc");
    let roots = vec![
        ImportRoot::archive_dir("archive", &archive),
        ImportRoot::location("laptop", "photo", &fixed),
    ];
    let expanded = expand_roots(&roots);
    let seen: Vec<(String, String)> = expanded
        .iter()
        .map(|r| (r.machine.clone(), r.location.clone()))
        .collect();
    assert_eq!(
        seen,
        vec![
            ("archive".to_string(), "music".to_string()),
            ("archive".to_string(), "photo".to_string()),
            ("archive".to_string(), "video".to_string()),
            ("laptop".to_string(), "photo".to_string()),
        ],
        "archive_dir expands to existing location subfolders only; a location root is fixed"
    );
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn scan_handles_empty_location_and_zero_byte_files() {
    let base = temp_root("empty");
    let archive = base.join("archive");
    write(&archive, "document/empty.txt", b"");
    let roots = vec![ImportRoot::archive_dir("archive", &archive)];
    let mut vfs = new_vfs(Compression::Auto);
    let r = scan_roots(&mut vfs, &roots, &ScanOptions::default()).expect("scan");
    assert_eq!(r.files_processed, 1);
    assert_eq!(vfs.read_file("/archive/document/empty.txt").expect("read"), b"");
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn system_time_epoch_ms_helper_compiles() {
    // The scanner stamps attrs with the source mtime in epoch milliseconds.
    let t = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    assert!(t > 0);
}
