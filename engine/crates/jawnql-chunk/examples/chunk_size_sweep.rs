//! Chunk-size sweep for the pooled VFS (job 00001137, docs/jawnql.md
//! decision 25).
//!
//! Runs the jawnql-chunk content-defined chunker at the candidate profiles
//! named in the VFS design's open question — 256 KiB / 1 MiB / 4 MiB targets
//! (min = target/4, mask = target-1, max = target*4) plus the crate default —
//! over deterministic media-shaped data, and prints a table of chunk count,
//! chunk-size distribution, dedupe+compression storage saved and throughput.
//!
//! Run: `cargo run -p jawnql-chunk --release --example chunk_size_sweep [-- <blob_mib>]`

use jawnql_chunk::{Chunker, ChunkStore, Compression};
use std::time::Instant;

fn next(state: &mut u64) -> u64 {
    let mut x = *state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    x.wrapping_mul(0x2545_f491_4f6c_dd1d)
}

/// Deterministic media-shaped blob: a majority of incompressible pseudorandom
/// payload (photo/video frames), interrupted by compressible container
/// regions (repeated headers, zero padding, slowly varying ramps).
pub fn media_blob(seed: u64, len: usize) -> Vec<u8> {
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

fn percentile(sorted: &[usize], p: f64) -> usize {
    if sorted.is_empty() {
        return 0;
    }
    let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[idx]
}

struct Profile {
    name: &'static str,
    target: &'static str,
    chunker: Chunker,
}

fn main() {
    let mib: usize = std::env::args()
        .nth(1)
        .and_then(|a| a.parse().ok())
        .unwrap_or(24);
    let len = mib * 1024 * 1024;
    let a = media_blob(0xA11CE, len);
    let b = a.clone(); // an identical second file: dedupe must store one copy
    let input_bytes = a.len() + b.len();

    let profiles = vec![
        Profile {
            name: "default",
            target: "~4 KiB avg (1 KiB min / 64 KiB max)",
            chunker: Chunker::default_profile(),
        },
        Profile {
            name: "256 KiB",
            target: "256 KiB (64 KiB min / 1 MiB max)",
            chunker: Chunker::new(64 * 1024, 256 * 1024 - 1, 1024 * 1024),
        },
        Profile {
            name: "1 MiB",
            target: "1 MiB (256 KiB min / 4 MiB max)",
            chunker: Chunker::new(256 * 1024, 1024 * 1024 - 1, 4 * 1024 * 1024),
        },
        Profile {
            name: "4 MiB",
            target: "4 MiB (1 MiB min / 16 MiB max)",
            chunker: Chunker::new(1024 * 1024, 4 * 1024 * 1024 - 1, 16 * 1024 * 1024),
        },
    ];

    println!(
        "jawnql-chunk-sweep/1 blob={} MiB input_total={} MiB profiles={}",
        mib,
        input_bytes / (1024 * 1024),
        profiles.len()
    );
    println!(
        "{:<8} {:<38} {:>7} {:>7} {:>9} {:>9} {:>9} {:>10} {:>11} {:>9} {:>9} {:>9}",
        "profile",
        "target",
        "chunks",
        "unique",
        "mean KiB",
        "med KiB",
        "p95 KiB",
        "MB/s",
        "stored KiB",
        "auto%",
        "raw%",
        "rt"
    );

    for p in &profiles {
        let mut store = ChunkStore::new();
        let t0 = Instant::now();
        let ma = match store.store_blob_with(&p.chunker, &a, Compression::Auto) {
            Ok(m) => m,
            Err(e) => {
                eprintln!("{}: store A failed: {:?}", p.name, e);
                continue;
            }
        };
        let mb = match store.store_blob_with(&p.chunker, &b, Compression::Auto) {
            Ok(m) => m,
            Err(e) => {
                eprintln!("{}: store B failed: {:?}", p.name, e);
                continue;
            }
        };
        let elapsed = t0.elapsed();

        let roundtrip = store.read_blob(&ma).map(|x| x == a).unwrap_or(false)
            && store.read_blob(&mb).map(|x| x == b).unwrap_or(false);

        let mut sizes: Vec<usize> = ma.chunks.iter().map(|c| c.plain_len).collect();
        sizes.sort_unstable();
        let mean = sizes.iter().sum::<usize>() / sizes.len().max(1);
        let median = percentile(&sizes, 0.5);
        let p95 = percentile(&sizes, 0.95);

        let stored = store.stored_bytes();
        let auto_pct = 100.0 * (1.0 - stored as f64 / input_bytes as f64);
        let mbps = (input_bytes as f64 / (1024.0 * 1024.0)) / elapsed.as_secs_f64().max(1e-9);

        // Dedupe-only baseline (compression disabled): the identical second
        // file must add no stored bytes.
        let mut raw = ChunkStore::new();
        let _ = raw.store_blob_with(&p.chunker, &a, Compression::Raw);
        let _ = raw.store_blob_with(&p.chunker, &b, Compression::Raw);
        let raw_pct = 100.0 * (1.0 - raw.stored_bytes() as f64 / input_bytes as f64);

        println!(
            "{:<8} {:<38} {:>7} {:>7} {:>9.1} {:>9.1} {:>9.1} {:>10.1} {:>11} {:>8.1}% {:>8.1}% {:>9}",
            p.name,
            p.target,
            ma.chunks.len() + mb.chunks.len(),
            store.stored_chunks(),
            mean as f64 / 1024.0,
            median as f64 / 1024.0,
            p95 as f64 / 1024.0,
            mbps,
            stored / 1024,
            auto_pct,
            raw_pct,
            if roundtrip { "ok" } else { "FAIL" }
        );
    }
}
