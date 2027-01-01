//! Per-collection compression policy for the pooled VFS (job 00001141,
//! docs/jawnql.md decision 25).
//!
//! Measures the `Auto` (lz4, >=12.5% savings threshold) vs `Raw` compression
//! stance per VFS collection at the VFS chunk profile (1 MiB target: 256 KiB
//! min / mask 0xFFFFF / 4 MiB max) on deterministic data:
//!
//! * `media` — the media-shaped fixture (60% incompressible pseudorandom
//!   frames, 40% repeated headers/zero padding/ramps), stored twice as an
//!   identical duplicate file, the same fixture as examples/chunk_size_sweep.rs;
//! * `media-raw` — the same fixture under the explicit `Raw` override;
//! * `archive` — highly compressible text (repeated words + counters);
//! * `archive-raw` — the same text under `Raw`;
//! * `incompressible` — pure pseudorandom bytes (a codec must not grow it).
//!
//! Run: `cargo run -p jawnql-chunk --release --example compression_policy [-- <blob_mib>]`

use jawnql_chunk::{Chunker, ChunkStore, Compression, CompressionPolicies};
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
/// regions (repeated headers, zero padding, slowly varying ramps). Same
/// generator as examples/chunk_size_sweep.rs.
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

/// Deterministic compressible archive-like text: repeated metadata records
/// with a changing counter, the shape of a JSONL archive index.
fn text_blob(seed: u64, len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    let mut state = seed;
    let mut n: u64 = 0;
    while out.len() < len {
        let jitter = next(&mut state) % 97;
        let line = format!(
            "{{\"kind\":\"archive_record\",\"path\":\"/house/archive/2027/photo-{:06}.jpg\",\"size\":{:07},\"jitter\":{:02}}}\n",
            n % 5000, 100_000 + (n % 50_000), jitter
        );
        out.extend_from_slice(line.as_bytes());
        n += 1;
    }
    out.truncate(len);
    out
}

fn vfs_chunker() -> Chunker {
    Chunker::new(256 * 1024, 1024 * 1024 - 1, 4 * 1024 * 1024)
}

struct Case {
    name: &'static str,
    collection: &'static str,
    data: Vec<u8>,
    duplicate: bool,
}

fn measure(
    chunker: &Chunker,
    policies: &CompressionPolicies,
    case: &Case,
) -> (usize, usize, usize, usize, bool) {
    let compression = policies.compression_for(case.collection);
    let mut store = ChunkStore::new();
    let t0 = Instant::now();
    let a = match store.store_blob_with(chunker, &case.data, compression) {
        Ok(m) => m,
        Err(e) => {
            eprintln!("{}: store failed: {:?}", case.name, e);
            return (0, 0, 0, 0, false);
        }
    };
    let b = if case.duplicate {
        store
            .store_blob_with(chunker, &case.data, compression)
            .ok()
    } else {
        None
    };
    let _elapsed = t0.elapsed();
    let roundtrip = store.read_blob(&a).map(|x| x == case.data).unwrap_or(false)
        && b.as_ref()
            .map(|m| store.read_blob(m).map(|x| x == case.data).unwrap_or(false))
            .unwrap_or(true);
    let raw_chunks = a.chunks.iter().filter(|r| r.incompressible).count();
    let input = case.data.len() * if case.duplicate { 2 } else { 1 };
    (input, store.stored_bytes(), a.chunks.len(), raw_chunks, roundtrip)
}

fn policy_label(compression: Compression) -> &'static str {
    match compression {
        Compression::Auto => "Auto",
        Compression::Raw => "Raw",
    }
}

fn main() {
    let mib: usize = std::env::args()
        .nth(1)
        .and_then(|a| a.parse().ok())
        .unwrap_or(16);
    let len = mib * 1024 * 1024;
    let chunker = vfs_chunker();

    let mut policies = CompressionPolicies::new(Compression::Auto);
    policies.set("media-raw", Compression::Raw);
    policies.set("archive-raw", Compression::Raw);

    let cases = [
        Case {
            name: "media-fixture",
            collection: "media",
            data: media_blob(0xA11CE, len),
            duplicate: true,
        },
        Case {
            name: "media-fixture",
            collection: "media-raw",
            data: media_blob(0xA11CE, len),
            duplicate: true,
        },
        Case {
            name: "compressible-archive",
            collection: "archive",
            data: text_blob(0xA11CE, len / 2),
            duplicate: false,
        },
        Case {
            name: "compressible-archive",
            collection: "archive-raw",
            data: text_blob(0xA11CE, len / 2),
            duplicate: false,
        },
        Case {
            name: "incompressible-random",
            collection: "media",
            data: random_blob(0xC0FFEE, len / 4),
            duplicate: false,
        },
    ];

    println!(
        "jawnql-chunk-compression-policy/1 blob={} MiB chunker=1 MiB target (256 KiB min / 4 MiB max)",
        mib
    );
    println!(
        "{:<22} {:<12} {:<6} {:>10} {:>11} {:>8} {:>7} {:>9} {:>4}",
        "case", "collection", "policy", "input MiB", "stored MiB", "saved%", "chunks", "rawChunks", "rt"
    );
    for case in &cases {
        let (input, stored, chunks, raw_chunks, roundtrip) =
            measure(&chunker, &policies, case);
        let saved = if input > 0 {
            100.0 * (1.0 - stored as f64 / input as f64)
        } else {
            0.0
        };
        println!(
            "{:<22} {:<12} {:<6} {:>10.2} {:>11.2} {:>7.1}% {:>7} {:>9} {:>4}",
            case.name,
            case.collection,
            policy_label(policies.compression_for(case.collection)),
            input as f64 / (1024.0 * 1024.0),
            stored as f64 / (1024.0 * 1024.0),
            saved,
            chunks,
            raw_chunks,
            if roundtrip { "ok" } else { "FAIL" }
        );
    }
}
