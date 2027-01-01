//! Integration tests for the pooled-VFS chunk-size sweep (job 00001137,
//! docs/jawnql.md decision 25): candidate chunk profiles 256 KiB / 1 MiB /
//! 4 MiB plus the crate default over deterministic media-shaped data.

use jawnql_chunk::{Chunker, ChunkStore, Compression};

fn next(state: &mut u64) -> u64 {
    let mut x = *state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    x.wrapping_mul(0x2545_f491_4f6c_dd1d)
}

/// Same deterministic media-shaped blob as examples/chunk_size_sweep.rs.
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

fn random_blob(seed: u64, len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    let mut state = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) ^ 0x2545_f491_4f6c_dd1d;
    while out.len() < len {
        let v = next(&mut state);
        out.extend_from_slice(&v.to_le_bytes());
    }
    out.truncate(len);
    out
}

fn candidate_profiles() -> Vec<(&'static str, Chunker)> {
    vec![
        ("default", Chunker::default_profile()),
        ("256 KiB", Chunker::new(64 * 1024, 256 * 1024 - 1, 1024 * 1024)),
        ("1 MiB", Chunker::new(256 * 1024, 1024 * 1024 - 1, 4 * 1024 * 1024)),
        ("4 MiB", Chunker::new(1024 * 1024, 4 * 1024 * 1024 - 1, 16 * 1024 * 1024)),
    ]
}

#[test]
fn design_target_profile_bounds_match_the_vfs_design() {
    let default = Chunker::default_profile();
    assert_eq!(
        (default.min_size, default.mask, default.max_size),
        (1024, 4095, 64 * 1024),
        "crate default stays 1 KiB min / ~4 KiB avg / 64 KiB max"
    );
    let target = Chunker::new(256 * 1024, 1024 * 1024 - 1, 4 * 1024 * 1024);
    assert_eq!(target.min_size, 256 * 1024, "design 1 MiB target min is 256 KiB");
    assert_eq!(target.mask, 1024 * 1024 - 1, "design 1 MiB target mask is target-1");
    assert_eq!(target.max_size, 4 * 1024 * 1024, "design 1 MiB target max is 4 MiB");
}

#[test]
fn sweep_chunk_counts_shrink_with_target_and_dedupe_round_trips() {
    let len = 8 * 1024 * 1024;
    let data = media_blob(0xA11CE, len);
    let mut counts = Vec::new();
    for (name, chunker) in candidate_profiles() {
        let mut store = ChunkStore::new();
        let a = store
            .store_blob_with(&chunker, &data, Compression::Auto)
            .expect("store A");
        let b = store
            .store_blob_with(&chunker, &data, Compression::Auto)
            .expect("store B");
        assert_eq!(store.read_blob(&a).expect("read A"), data, "{name} round-trip A");
        assert_eq!(store.read_blob(&b).expect("read B"), data, "{name} round-trip B");
        assert_eq!(
            a.chunks.iter().map(|c| c.plain_len).sum::<usize>(),
            data.len(),
            "{name} chunks cover the input exactly"
        );
        assert_eq!(
            store.stored_chunks(),
            a.chunks.len(),
            "{name} dedupes identical chunks across files"
        );
        assert_eq!(
            b.chunks.len(),
            a.chunks.len(),
            "{name} boundaries are deterministic"
        );
        assert!(
            store.stored_bytes() <= data.len(),
            "{name} duplicate file + compression stores at most one copy"
        );
        counts.push(a.chunks.len());
    }
    assert!(
        counts[0] > counts[1],
        "default ({}) should have more chunks than 256 KiB ({})",
        counts[0],
        counts[1]
    );
    assert!(
        counts[1] > counts[2],
        "256 KiB ({}) should have more chunks than 1 MiB ({})",
        counts[1],
        counts[2]
    );
    assert!(
        counts[2] > counts[3],
        "1 MiB ({}) should have more chunks than 4 MiB ({})",
        counts[2],
        counts[3]
    );
}

#[test]
fn incompressible_media_stays_raw_and_never_bloats() {
    let len = 2 * 1024 * 1024;
    let data = random_blob(0xC0FFEE, len);
    let mut profiles = candidate_profiles();
    let (_name, chunker) = profiles.remove(2); // 1 MiB target
    let mut store = ChunkStore::new();
    let manifest = store
        .store_blob_with(&chunker, &data, Compression::Auto)
        .expect("store");
    assert_eq!(store.read_blob(&manifest).expect("read"), data);
    // Random data misses the >=12.5% savings threshold, so it is stored raw.
    assert!(
        store.stored_bytes() <= data.len(),
        "raw fallback never grows storage"
    );
    assert!(
        store.stored_bytes() >= data.len() * 9 / 10,
        "incompressible data is not compressed away"
    );
}
