//! Phase-1 pooled VFS prototype measurement (docs/jawnql.md decision 25,
//! job 00001132).
//!
//! Builds a small deterministic media/archive tree, ingests it into
//! `PooledVfs`, prints the dedupe + compression saving, then simulates a
//! phone leaf cache: materialize-on-read through the read-through cache,
//! cold eviction and the phone recording-floor reservation
//! (`min(10% of storage, 20 GiB)`).
//!
//! Run:
//!   cargo run --offline --manifest-path engine/Cargo.toml \
//!     -p jawnql-chunk --example vfs_prototype

use jawnql_chunk::vfs::{
    phone_recording_floor_bytes, LeafCache, NodeAttrs, PooledVfs, DEFAULT_RECENT_WINDOW_MS, GIB,
};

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

/// Media-like payload: sparse zero runs plus short frame headers, so the
/// slice-8 >=12.5% compression policy finds real savings while staying
/// unlike plain text.
fn media_like(seed: u64, len: usize) -> Vec<u8> {
    let mut out = vec![0u8; len];
    let mut state = seed ^ 0xA24B_AED4_963E_E407;
    let mut pos = 0usize;
    while pos < len {
        state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        let tag = (state >> 33) as u32;
        let end = (pos + 64).min(len);
        for (i, byte) in out[pos..end].iter_mut().enumerate() {
            *byte = ((tag >> ((i % 4) * 8)) & 0xff) as u8;
        }
        pos += 4096;
    }
    out
}

/// Archive metadata JSONL: repetitive records with incrementing row ids,
/// so LZ4 clears the savings threshold.
fn mib(bytes: u64) -> String {
    format!("{:.3}", bytes as f64 / (1024.0 * 1024.0))
}

fn gib(bytes: u64) -> String {
    format!("{:.3}", bytes as f64 / (1024.0 * 1024.0 * 1024.0))
}

fn metadata_log(len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    let mut row = 0usize;
    while out.len() < len {
        let line = format!(
            "{{\"archive\":\"photos\",\"year\":2026,\"row\":{},\"machine\":\"{{machine}}\",\"kind\":\"image\",\"status\":\"indexed\"}}\n",
            row
        );
        out.extend_from_slice(line.as_bytes());
        row += 1;
    }
    out.truncate(len);
    out
}

fn main() {
    let now_ms: i64 = 1_798_773_107_209;
    let day_ms: i64 = 24 * 60 * 60 * 1000;
    let recent_mtime = now_ms - 2 * day_ms;
    let cold_mtime = now_ms - 75 * day_ms;
    let pin_until = now_ms + 30 * day_ms;

    let photo_a = pseudo_random(1, 512 * 1024);
    let photo_b = pseudo_random(2, 384 * 1024);
    let video = media_like(3, 2 * 1024 * 1024);
    let archive_photo = pseudo_random(4, 320 * 1024);
    let notes = metadata_log(192 * 1024);

    let inputs: Vec<(&str, &[u8], i64, i64)> = vec![
        (
            "/media/2026-12/IMG_0001.jpg",
            &photo_a,
            recent_mtime,
            0,
        ),
        (
            "/media/2026-12/IMG_0001 (conflict phone 1798000000000).jpg",
            &photo_a,
            recent_mtime,
            0,
        ),
        (
            "/media/2026-12/IMG_0002.jpg",
            &photo_b,
            recent_mtime,
            0,
        ),
        (
            "/media/2026-12/VID_0001.mp4",
            &video,
            recent_mtime,
            0,
        ),
        (
            "/media/2026-12/VID_0001 (conflict laptop 1798000600000).mp4",
            &video,
            cold_mtime,
            0,
        ),
        (
            "/archive/photos/2026-11/ARCH_0001.jpg",
            &archive_photo,
            cold_mtime,
            0,
        ),
        (
            "/archive/docs/notes.json",
            &notes,
            cold_mtime,
            0,
        ),
        (
            "/archive/docs/pinned.json",
            &notes,
            cold_mtime,
            pin_until,
        ),
    ];

    let mut vfs = PooledVfs::new();
    for (path, data, mtime_ms, pinned_until) in &inputs {
        let attrs = NodeAttrs::file("house", *mtime_ms).pinned_until(*pinned_until);
        vfs.put_file(path, data, &attrs).expect("put_file");
    }
    for (path, data, _mtime, _pin) in &inputs {
        assert_eq!(
            &vfs.read_file(path).expect("read_file"),
            data,
            "roundtrip {}",
            path
        );
    }

    let stats = vfs.stats();
    println!("vfs_phase1_prototype");
    println!("nodes={}", stats.nodes);
    println!("files={}", stats.files);
    println!("dirs={}", stats.dirs);
    println!("chunk_refs={}", stats.chunk_refs);
    println!("logical_bytes_mib={}", mib(stats.logical_bytes));
    println!("unique_chunks={}", stats.unique_chunks);
    println!("unique_plain_bytes_mib={}", mib(stats.unique_plain_bytes));
    println!("stored_bytes_mib={}", mib(stats.stored_bytes));
    println!("dedupe_saved_bytes_mib={}", mib(stats.dedupe_saved_bytes));
    println!(
        "compression_saved_bytes_mib={}",
        mib(stats.compression_saved_bytes)
    );
    println!("saved_bytes_mib={}", mib(stats.saved_bytes));
    println!("saved_ratio={:.4}", stats.saved_ratio());
    println!("stored_ratio={:.4}", stats.stored_ratio());

    // Phone leaf: 4 MiB working cache, recent window 30 days.
    let mut leaf = LeafCache::new(4 * 1024 * 1024, DEFAULT_RECENT_WINDOW_MS);
    let mut materialized_bytes = 0usize;
    for path in [
        "/media/2026-12/IMG_0001.jpg",
        "/media/2026-12/IMG_0001 (conflict phone 1798000000000).jpg",
        "/media/2026-12/IMG_0002.jpg",
        "/media/2026-12/VID_0001.mp4",
        "/archive/photos/2026-11/ARCH_0001.jpg",
        "/archive/docs/notes.json",
    ] {
        let data = leaf
            .read_through(&vfs, path, true)
            .expect("read_through materializes the file");
        materialized_bytes += data.len();
    }
    let leaf_stats = leaf.stats();
    println!("leaf_cache_capacity_mib={}", mib(leaf.capacity_bytes() as u64));
    println!("leaf_materialized_bytes_mib={}", mib(materialized_bytes as u64));
    println!("leaf_hits={}", leaf_stats.hits);
    println!("leaf_misses={}", leaf_stats.misses);
    println!("leaf_fetched_chunks={}", leaf_stats.fetched_chunks);
    println!("leaf_fetched_bytes_mib={}", mib(leaf_stats.fetched_bytes));
    println!("leaf_cached_chunks_after_reads={}", leaf_stats.cached_chunks);
    println!(
        "leaf_cached_bytes_after_reads_mib={}",
        mib(leaf_stats.cached_bytes as u64)
    );

    let storage_bytes = 128 * GIB;
    let floor_bytes = phone_recording_floor_bytes(storage_bytes);
    let shortfall = 256 * 1024u64;
    let free_before = floor_bytes.saturating_sub(shortfall);
    let outcome = leaf.reserve_recording_floor(&vfs, free_before, storage_bytes, now_ms);
    println!("phone_storage_gib={}", gib(storage_bytes));
    println!("recording_floor_gib={}", gib(outcome.floor_bytes));
    println!("free_before_reserve_gib={}", gib(outcome.free_before_bytes));
    println!("free_after_reserve_gib={}", gib(outcome.free_after_bytes));
    println!("freed_bytes_mib={}", mib(outcome.freed_bytes));
    println!("evicted_chunks={}", outcome.evicted_chunks);
    println!("protected_chunks={}", outcome.protected_chunks);
    println!("cached_bytes_after_reserve_mib={}", mib(outcome.cached_bytes));
    println!("reservation_met={}", outcome.met);
    assert!(outcome.met, "cold archive chunks cover the shortfall");
    assert!(
        leaf.read_through(&vfs, "/media/2026-12/IMG_0001.jpg", false)
            .is_ok(),
        "recent files stay readable offline after the reservation"
    );
}
