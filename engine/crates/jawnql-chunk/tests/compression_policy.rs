//! Integration tests for the pooled-VFS per-collection compression policy
//! (job 00001141, docs/jawnql.md decision 25): `Auto` (lz4, >=12.5% threshold)
//! vs `Raw` per collection on deterministic media-shaped, incompressible and
//! compressible data at the VFS chunk profile (1 MiB target).

use jawnql_chunk::{Chunker, ChunkStore, Compression, CompressionPolicies};

fn next(state: &mut u64) -> u64 {
    let mut x = *state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    x.wrapping_mul(0x2545_f491_4f6c_dd1d)
}

/// Same deterministic media-shaped blob as examples/chunk_size_sweep.rs and
/// examples/compression_policy.rs.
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

/// Compressible archive-like text: repeated metadata records with a counter.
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

#[test]
fn policy_defaults_auto_for_media_and_archive_and_allows_raw_override() {
    let mut policies = CompressionPolicies::new(Compression::Auto);
    assert_eq!(policies.compression_for("media"), Compression::Auto);
    assert_eq!(policies.compression_for("archive"), Compression::Auto);
    assert_eq!(
        policies.compression_for("any-unlisted-collection"),
        Compression::Auto
    );
    policies.set("media-raw", Compression::Raw);
    assert_eq!(policies.compression_for("media-raw"), Compression::Raw);
    assert_eq!(
        policies.compression_for("media"),
        Compression::Auto,
        "an override is per collection"
    );

    let mut raw_default = CompressionPolicies::new(Compression::Raw);
    assert_eq!(raw_default.compression_for("media"), Compression::Raw);
    raw_default.set("measured-text", Compression::Auto);
    assert_eq!(raw_default.compression_for("measured-text"), Compression::Auto);
}

#[test]
fn auto_policy_saves_on_media_shaped_content_where_raw_only_dedupes() {
    let len = 4 * 1024 * 1024;
    let data = media_blob(0xA11CE, len);
    let chunker = vfs_chunker();

    let mut auto = ChunkStore::new();
    let am = auto
        .store_blob_with(&chunker, &data, Compression::Auto)
        .expect("auto store A");
    let am2 = auto
        .store_blob_with(&chunker, &data, Compression::Auto)
        .expect("auto store B");
    assert_eq!(auto.read_blob(&am).expect("auto read A"), data);
    assert_eq!(auto.read_blob(&am2).expect("auto read B"), data);

    let mut raw = ChunkStore::new();
    let rm = raw
        .store_blob_with(&chunker, &data, Compression::Raw)
        .expect("raw store A");
    let rm2 = raw
        .store_blob_with(&chunker, &data, Compression::Raw)
        .expect("raw store B");
    assert_eq!(raw.read_blob(&rm).expect("raw read A"), data);
    assert_eq!(raw.read_blob(&rm2).expect("raw read B"), data);

    // Raw only dedupes the identical second file: one copy of the input.
    assert_eq!(
        raw.stored_bytes(),
        len,
        "Raw stores one uncompressed copy of the duplicate fixture"
    );
    // Auto dedupes and additionally compresses the compressible regions, with
    // a floor at 50% saved (dedupe) and a real win over Raw.
    assert!(
        auto.stored_bytes() < raw.stored_bytes(),
        "Auto ({}) should store less than Raw ({}) on media-shaped data",
        auto.stored_bytes(),
        raw.stored_bytes()
    );
    let saved_pct = 100.0 * (1.0 - auto.stored_bytes() as f64 / (2 * len) as f64);
    assert!(
        saved_pct >= 55.0,
        "Auto saved {saved_pct:.1}% on the media-shaped fixture, expected >= 55% (dedupe 50% + compression)"
    );
    // The compressible chunks were actually offered to the codec.
    let compressed_chunks = am.chunks.iter().filter(|r| !r.incompressible).count();
    assert!(
        compressed_chunks > 0,
        "Auto compresses the compressible regions of the media-shaped fixture"
    );
    assert_eq!(
        am.chunks.len(),
        am2.chunks.len(),
        "chunk boundaries are deterministic"
    );
}

#[test]
fn auto_threshold_keeps_incompressible_media_raw_and_never_grows_storage() {
    let len = 2 * 1024 * 1024;
    let data = random_blob(0xC0FFEE, len);
    let chunker = vfs_chunker();

    let mut auto = ChunkStore::new();
    let am = auto
        .store_blob_with(&chunker, &data, Compression::Auto)
        .expect("auto store");
    assert_eq!(auto.read_blob(&am).expect("auto read"), data);
    assert_eq!(
        auto.stored_bytes(),
        len,
        "pseudorandom media below the >=12.5% threshold is stored raw under Auto (no growth, no codec cost paid)"
    );
    assert!(
        am.chunks.iter().all(|r| r.incompressible),
        "every incompressible chunk is flagged incompressible under Auto"
    );

    let mut raw = ChunkStore::new();
    raw.store_blob_with(&chunker, &data, Compression::Raw)
        .expect("raw store");
    assert_eq!(
        raw.stored_bytes(),
        auto.stored_bytes(),
        "Auto and Raw agree on pure incompressible media"
    );
}

#[test]
fn raw_policy_skips_the_codec_on_compressible_collections() {
    let len = 1024 * 1024;
    let data = text_blob(7, len);
    let chunker = vfs_chunker();

    let mut auto = ChunkStore::new();
    auto.store_blob_with(&chunker, &data, Compression::Auto)
        .expect("auto store");
    let mut raw = ChunkStore::new();
    let rm = raw
        .store_blob_with(&chunker, &data, Compression::Raw)
        .expect("raw store");
    assert_eq!(raw.read_blob(&rm).expect("raw read"), data);
    assert_eq!(
        raw.stored_bytes(),
        len,
        "Raw never offers compressible chunks to the codec"
    );
    assert!(
        auto.stored_bytes() < raw.stored_bytes() / 2,
        "Auto saves well over half on compressible archive text ({} vs {})",
        auto.stored_bytes(),
        raw.stored_bytes()
    );
    assert!(
        rm.chunks.iter().all(|r| r.incompressible),
        "Raw marks every stored chunk as uncompressed"
    );
}
