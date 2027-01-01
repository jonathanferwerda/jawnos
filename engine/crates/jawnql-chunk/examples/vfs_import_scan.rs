//! Read-only content-hash import scanner for the pooled VFS (job 00001151,
//! docs/jawnql.md decision 25 "Migration design", 00001142).
//!
//! Usage:
//!   cargo run -p jawnql-chunk --release --example vfs_import_scan -- --measure
//!   cargo run -p jawnql-chunk --release --example vfs_import_scan -- \
//!       --archive-dir archive=/srv/archive --location photo=/home/u/Pictures \
//!       [--machine local] [--checkpoint FILE] [--checkpoint-every N]
//!       [--stop-after N] [--resume] [--shunned MACHINE] [--compression auto|raw]
//!
//! `--measure` (the default with no roots) builds a deterministic media/archive
//! tree in a temporary directory (the same media-shaped/text generators as the
//! chunk-size sweep and compression policy examples) and prints the storage
//! saved, scan throughput and resume/idempotency numbers the scorecard records.
//! Source files are only ever read.

#[path = "../tests/support/vfs_import.rs"]
mod vfs_import;

use jawnql_chunk::vfs::PooledVfs;
use jawnql_chunk::Compression;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use vfs_import::{
    new_vfs, scan_roots, vfs_chunker, ImportRoot, ScanOptions, LOCATION_TYPES, HOUSE_OWNER,
};

fn next(state: &mut u64) -> u64 {
    let mut x = *state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    x.wrapping_mul(0x2545_f491_4f6c_dd1d)
}

/// Deterministic media-shaped blob (60% incompressible pseudorandom frames,
/// 40% compressible container regions), same generator as the sweep examples.
fn media_blob(seed: u64, len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    let mut state = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) ^ 0x2545_f491_4f6c_dd1d;
    while out.len() < len {
        let mode = next(&mut state) % 10;
        let run = 4096 + (next(&mut state) % 16384) as usize;
        let end = (out.len() + run).min(len);
        match mode {
            0..=5 => {
                while out.len() < end {
                    let v = next(&mut state);
                    out.extend_from_slice(&v.to_le_bytes());
                }
            }
            6..=7 => {
                let pat = [0x55u8; 16];
                while out.len() < end {
                    let take = 16.min(end - out.len());
                    out.extend_from_slice(&pat[..take]);
                }
            }
            8 => {
                while out.len() < end {
                    out.push(0);
                }
            }
            _ => {
                let mut v = (next(&mut state) & 0xff) as u8;
                while out.len() < end {
                    out.push(v);
                    v = v.wrapping_add(1);
                }
            }
        }
    }
    out.truncate(len);
    out
}

fn text_blob(seed: u64, len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    let mut state = seed;
    let mut n: u64 = 0;
    while out.len() < len {
        let jitter = next(&mut state) % 97;
        let line = format!(
            "{{\"kind\":\"archive_record\",\"path\":\"/house/archive/2027/photo-{:06}.jpg\",\"size\":{:07},\"jitter\":{:02}}}\n",
            n % 5000,
            100_000 + (n % 50_000),
            jitter
        );
        out.extend_from_slice(line.as_bytes());
        n += 1;
    }
    out.truncate(len);
    out
}

fn write_file(root: &Path, rel: &str, data: &[u8]) {
    let path = root.join(rel);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).expect("create parent");
    }
    fs::write(&path, data).expect("write fixture file");
    // Deterministic mtime so the conflict-copy names and CAS stamps repeat.
    let secs = 1_800_000_000u64;
    let file = fs::File::options().write(true).open(&path).expect("open fixture");
    if let Ok(t) = file.set_modified(UNIX_EPOCH + std::time::Duration::from_secs(secs)) {
        // ignore on platforms without set_modified
        let _ = t;
    }
}

fn mib(n: f64) -> String {
    format!("{n:.2}")
}

fn pct(part: u64, whole: u64) -> f64 {
    if whole == 0 {
        0.0
    } else {
        100.0 * part as f64 / whole as f64
    }
}

/// Deterministic media/archive tree: one subfolder per location type plus
/// local-only junk that must be skipped (and never touched).
fn build_fixture(root: &Path) -> Vec<ImportRoot> {
    let media = media_blob(0xA11CE, 1536 * 1024); // 1.5 MiB
    write_file(root, "music/track-0001.bin", &media);
    write_file(root, "photo/IMG_0001.jpg", &media_blob(0xB0B, 2 * 1024 * 1024));
    // An identical duplicate copy: file-level/chunk-level dedupe must store one copy.
    write_file(
        root,
        "photo/IMG_0002.jpg",
        &media_blob(0xB0B, 2 * 1024 * 1024),
    );
    write_file(
        root,
        "photo/2027/nested/IMG_0003.jpg",
        &media_blob(0xC0C, 1024 * 1024),
    );
    write_file(root, "document/notes.jsonl", &text_blob(7, 1024 * 1024));
    write_file(root, "video/clip-0001.mp4", &media_blob(0xD0D, 3 * 1024 * 1024));
    write_file(root, "scan/scan-0001.png", &media_blob(0xE0E, 1024 * 1024));
    write_file(root, "rec/reminder-0001.m4a", &media_blob(0xF0F, 512 * 1024));
    // Local-only junk: must never get a vfs_node and must stay on disk.
    write_file(root, "photo/.presence/state.json", b"{\"seen\":true}");
    write_file(root, "photo/jawnos.db-wal", b"wal-bytes");
    write_file(root, "photo/local/scratch.txt", b"local only");
    write_file(root, "photo/target/build.o", b"cache object");
    write_file(root, "video/clip-0002.mp4.inprogress", b"recording still open");
    vec![ImportRoot::archive_dir("archive", root)]
}

fn parse_compression(text: &str) -> Compression {
    match text.to_ascii_lowercase().as_str() {
        "raw" => Compression::Raw,
        _ => Compression::Auto,
    }
}

fn run_measure(compression: Compression) -> i32 {
    let base = std::env::temp_dir().join(format!(
        "jawnql-vfs-import-fixture-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    let root = base.join("archive");
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&root).expect("fixture root");
    let roots = build_fixture(&root);
    let checkpoint = base.join("checkpoint.tsv");
    let compression_label = match compression {
        Compression::Auto => "Auto",
        Compression::Raw => "Raw",
    };
    let chunker = vfs_chunker();
    println!(
        "jawnql-vfs-import-scan/1 chunker=1MiB min={} mask={:#x} max={} compression={} owner={} locations={}",
        chunker.min_size,
        chunker.mask,
        chunker.max_size,
        compression_label,
        HOUSE_OWNER,
        LOCATION_TYPES.join(",")
    );

    // Pass 1: full scan (fresh VFS).
    let mut vfs = new_vfs(compression);
    let opts = ScanOptions {
        compression,
        ..Default::default()
    };
    let full = match scan_roots(&mut vfs, &roots, &opts) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("measure full scan failed: {e}");
            return 1;
        }
    };
    let stats = vfs.stats();
    let secs = (full.elapsed_ms as f64 / 1000.0).max(1e-9);
    println!(
        "pass=full roots={} files_seen={} files_processed={} written={} idempotent={} conflicts={} skipped_local={} chunks_added={} chunks_deduped={} new_revisions={} logical_bytes={} unique_plain_bytes={} stored_bytes={} dedupe_saved={} compression_saved={} saved_bytes={} logical_mib={} stored_mib={} dedupe_saved_mib={} compression_saved_mib={} saved_pct={:.1} stored_ratio={:.3} files_per_s={:.1} mib_per_s={:.1} elapsed_ms={}",
        full.roots,
        full.files_seen,
        full.files_processed,
        full.files_written,
        full.files_idempotent,
        full.files_conflict,
        full.files_skipped_local,
        full.chunks_added,
        full.chunks_deduped,
        full.new_revisions,
        stats.logical_bytes,
        stats.unique_plain_bytes,
        stats.stored_bytes,
        stats.dedupe_saved_bytes,
        stats.compression_saved_bytes,
        stats.saved_bytes,
        mib(stats.logical_bytes as f64 / (1024.0 * 1024.0)),
        mib(stats.stored_bytes as f64 / (1024.0 * 1024.0)),
        mib(stats.dedupe_saved_bytes as f64 / (1024.0 * 1024.0)),
        mib(stats.compression_saved_bytes as f64 / (1024.0 * 1024.0)),
        pct(stats.saved_bytes, stats.logical_bytes),
        stats.stored_ratio(),
        full.files_processed as f64 / secs,
        (full.bytes_read as f64 / (1024.0 * 1024.0)) / secs,
        full.elapsed_ms
    );
    println!(
        "pass=nodes roots={} nodes={} files={} dirs={} chunk_refs={} unique_chunks={}",
        full.roots, stats.nodes, stats.files, stats.dirs, stats.chunk_refs, stats.unique_chunks
    );

    // Pass 2: second full pass on the same VFS (idempotent: 0 new chunks, 0 new revisions).
    let second = scan_roots(&mut vfs, &roots, &opts).expect("second pass");
    println!(
        "pass=second files_seen={} files_processed={} written={} idempotent={} conflicts={} chunks_added={} new_revisions={}",
        second.files_seen,
        second.files_processed,
        second.files_written,
        second.files_idempotent,
        second.files_conflict,
        second.chunks_added,
        second.new_revisions
    );

    // Pass 3: crash mid-tree at a checkpoint, then resume lexicographically.
    let mut resume_vfs = new_vfs(compression);
    let stop_opts = ScanOptions {
        checkpoint_file: Some(checkpoint.clone()),
        checkpoint_every: 3,
        stop_after_files: Some(4),
        compression,
        ..Default::default()
    };
    let first = match scan_roots(&mut resume_vfs, &roots, &stop_opts) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("measure resume_first failed: {e}");
            return 1;
        }
    };
    println!(
        "pass=resume_first files_processed={} written={} idempotent={} stop_after_hit={} checkpoint_last={} checkpoint_files={}",
        first.files_processed,
        first.files_written,
        first.files_idempotent,
        first.stop_after_hit,
        first.checkpoint_last.as_deref().unwrap_or("-"),
        if first.files_processed >= 3 { 3 } else { first.files_processed }
    );
    let resume_opts = ScanOptions {
        checkpoint_file: Some(checkpoint.clone()),
        checkpoint_every: 3,
        resume: true,
        compression,
        ..Default::default()
    };
    let tail = scan_roots(&mut resume_vfs, &roots, &resume_opts).expect("resume");
    let total_files = first.files_processed + tail.files_skipped_resume;
    let re_read = first.files_processed.saturating_sub(tail.files_skipped_resume);
    println!(
        "pass=resume_second files_processed={} written={} idempotent={} skipped_resume={} re_read_files={} chunks_added={} new_revisions={} files_total={}",
        tail.files_processed,
        tail.files_written,
        tail.files_idempotent,
        tail.files_skipped_resume,
        re_read,
        tail.chunks_added,
        tail.new_revisions,
        tail.files_processed + tail.files_skipped_resume
    );
    let _ = total_files;

    // Pass 4: shunned machine refused (decision 21).
    let mut shun_vfs: PooledVfs = new_vfs(compression);
    let shun_opts = ScanOptions {
        shunned: vec!["archive".to_string()],
        compression,
        ..Default::default()
    };
    match scan_roots(&mut shun_vfs, &roots, &shun_opts) {
        Err(e) => {
            let st = shun_vfs.stats();
            println!("pass=shunned refused=1 nodes={} files={} error={}", st.nodes, st.files, e);
        }
        Ok(_) => {
            println!("pass=shunned refused=0 nodes={} error=-", shun_vfs.stats().nodes);
        }
    }

    let _ = fs::remove_dir_all(&base);
    0
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut roots: Vec<ImportRoot> = Vec::new();
    let mut opts = ScanOptions::default();
    let mut machine = "local".to_string();
    let mut measure = args.is_empty();
    let mut i = 0;
    while i < args.len() {
        let arg = args[i].as_str();
        let mut next_val = |i: &mut usize| -> String {
            *i += 1;
            args.get(*i).cloned().unwrap_or_default()
        };
        match arg {
            "--measure" => measure = true,
            "--archive-dir" => {
                let v = next_val(&mut i);
                if let Some((name, path)) = v.split_once('=') {
                    roots.push(ImportRoot::archive_dir(name, path));
                }
            }
            "--location" => {
                let v = next_val(&mut i);
                if let Some((loc, path)) = v.split_once('=') {
                    roots.push(ImportRoot::location(&machine, loc, path));
                }
            }
            "--machine" => machine = next_val(&mut i),
            "--checkpoint" => opts.checkpoint_file = Some(PathBuf::from(next_val(&mut i))),
            "--checkpoint-every" => {
                opts.checkpoint_every = next_val(&mut i).parse().unwrap_or(100)
            }
            "--stop-after" => {
                opts.stop_after_files = Some(next_val(&mut i).parse().unwrap_or(0))
            }
            "--resume" => opts.resume = true,
            "--shunned" => opts.shunned.push(next_val(&mut i)),
            "--compression" => opts.compression = parse_compression(&next_val(&mut i)),
            "--local-only" => opts.local_only_prefixes.push(next_val(&mut i)),
            other => {
                eprintln!("vfs_import_scan: unknown argument {other}");
                return std::process::exit(2);
            }
        }
        i += 1;
    }
    if roots.is_empty() {
        std::process::exit(run_measure(opts.compression));
    }
    let mut vfs = new_vfs(opts.compression);
    match scan_roots(&mut vfs, &roots, &opts) {
        Ok(r) => {
            let st = vfs.stats();
            println!(
                "jawnql-vfs-import-scan/1 roots={} files_seen={} files_processed={} written={} idempotent={} conflicts={} skipped_local={} skipped_resume={} missing={} chunks_added={} chunks_deduped={} new_revisions={} logical_bytes={} stored_bytes={} saved_pct={:.1} nodes={} files={} dirs={} unique_chunks={} elapsed_ms={}",
                r.roots,
                r.files_seen,
                r.files_processed,
                r.files_written,
                r.files_idempotent,
                r.files_conflict,
                r.files_skipped_local,
                r.files_skipped_resume,
                r.files_missing,
                r.chunks_added,
                r.chunks_deduped,
                r.new_revisions,
                st.logical_bytes,
                st.stored_bytes,
                pct(st.saved_bytes, st.logical_bytes),
                st.nodes,
                st.files,
                st.dirs,
                st.unique_chunks,
                r.elapsed_ms
            );
        }
        Err(e) => {
            eprintln!("vfs_import_scan: {e}");
            std::process::exit(1);
        }
    }
}
