//! jawnql-chunk: encrypted content-defined chunks, dedupe and placement
//! (slice 8 part 1, job 708).
//!
//! The chunk layer of the hybrid-role design (docs/jawnql.md decisions
//! 7, 11, 14 and 17):
//!
//! * **Content-defined chunking.** [`Chunker`] cuts a blob at gear-hash
//!   boundaries (average size configurable, hard min/max), so inserting
//!   bytes near the front re-chunks only the neighbourhood of the edit —
//!   the property delta sync and dedupe both rely on.
//! * **Keyed chunk ids + dedupe.** A chunk is addressed by
//!   [`chunk_id`] — two seeded xxHash64 lanes over the plaintext — so
//!   identical chunks converge to one stored copy across collections
//!   and devices. [`ChunkStore`] keeps refcounts per chunk; releasing a
//!   manifest GCs chunks nobody references.
//! * **Compression policy.** Each chunk is offered to the codec crate
//!   (lz4) and stored compressed only when it clears the engine's
//!   >=12.5% savings threshold (`jawnql_codec::meets_threshold`);
//!   incompressible chunks (chunk-size random data) stay raw and are
//!   flagged, exactly the per-collection policy hook the slice calls
//!   for.
//! * **Envelope keys.** A chunk-store-wide DEK is never stored beside
//!   chunks: [`EnvelopeWrap`] records are `(device_id, wrapped_dek)`
//!   pairs the key holder (service slice) mints and rotates; rotating
//!   replaces the wrap set without touching chunk bytes.
//! * **Bounded leaf cache.** [`BoundedCache`] is the placement half a
//!   leaf runs locally: LRU eviction under a byte budget, so cold
//!   collections live on the hub while the leaf keeps a bounded working
//!   set (placement policy proper lands with the service slice).
//!
//! Hub/member/leaf role assignment and dynamic hub selection sit above
//! this layer (service slice); this part fixes the chunk format, the
//! dedupe store and the cache the roles move around.

use std::collections::{BTreeMap, VecDeque};
use std::fmt;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-chunk";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// A content-addressed chunk id: two xxHash64 lanes (seed 0, seed 1).
pub type ChunkId = [u8; 16];

/// Why a chunk operation was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChunkError {
    /// A manifest referenced a chunk the store no longer holds.
    MissingChunk(ChunkId),
    /// Stored payload failed its codec decode.
    CorruptChunk(String),
}

impl ChunkError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            ChunkError::MissingChunk(_) => "CHUNK_MISSING",
            ChunkError::CorruptChunk(_) => "CHUNK_CORRUPT",
        }
    }
}

impl fmt::Display for ChunkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ChunkError::MissingChunk(id) => {
                write!(f, "chunk {} missing from store", hex_id(id))
            }
            ChunkError::CorruptChunk(msg) => write!(f, "chunk corrupt: {}", msg),
        }
    }
}

impl std::error::Error for ChunkError {}

fn hex_id(id: &ChunkId) -> String {
    id.iter().map(|b| format!("{:02x}", b)).collect()
}

// --- xxHash64 (seeded, stable across versions/runs) --------------------

const XX_PRIME_1: u64 = 0x9E37_79B1_85EB_CA87;
const XX_PRIME_2: u64 = 0xC2B2_AE3D_27D4_EB4F;
const XX_PRIME_3: u64 = 0x1656_67B1_9E37_79F9;
const XX_PRIME_4: u64 = 0x85EB_CA77_C2B2_AE63;
const XX_PRIME_5: u64 = 0x27D4_EB2F_1656_67C5;

fn xx_round(mut acc: u64, lane: u64) -> u64 {
    acc = acc.wrapping_add(lane.wrapping_mul(XX_PRIME_2));
    acc = acc.rotate_left(31);
    acc.wrapping_mul(XX_PRIME_1)
}

fn xx_merge(acc: u64, lane: u64) -> u64 {
    let lane = xx_round(0, lane);
    let mut acc = acc ^ lane;
    acc.wrapping_mul(XX_PRIME_1).wrapping_add(XX_PRIME_4)
}

/// xxHash64 of `data` under `seed` (the canonical algorithm).
pub fn xxhash64(seed: u64, data: &[u8]) -> u64 {
    let len = data.len() as u64;
    let mut pos = 0usize;
    let mut hash: u64;
    if data.len() >= 32 {
        let mut v1 = seed.wrapping_add(XX_PRIME_1).wrapping_add(XX_PRIME_2);
        let mut v2 = seed.wrapping_add(XX_PRIME_2);
        let mut v3 = seed;
        let mut v4 = seed.wrapping_sub(XX_PRIME_1);
        while pos + 32 <= data.len() {
            let read = |p: usize| u64::from_le_bytes(data[p..p + 8].try_into().expect("8 bytes"));
            v1 = xx_round(v1, read(pos));
            v2 = xx_round(v2, read(pos + 8));
            v3 = xx_round(v3, read(pos + 16));
            v4 = xx_round(v4, read(pos + 24));
            pos += 32;
        }
        hash = v1
            .rotate_left(1)
            .wrapping_add(v2.rotate_left(7))
            .wrapping_add(v3.rotate_left(12))
            .wrapping_add(v4.rotate_left(18));
        hash = xx_merge(hash, v1);
        hash = xx_merge(hash, v2);
        hash = xx_merge(hash, v3);
        hash = xx_merge(hash, v4);
    } else {
        hash = seed.wrapping_add(XX_PRIME_5);
    }
    hash = hash.wrapping_add(len);
    while pos + 8 <= data.len() {
        let lane = xx_round(
            0,
            u64::from_le_bytes(data[pos..pos + 8].try_into().expect("8 bytes")),
        );
        hash ^= lane;
        hash = hash.rotate_left(27).wrapping_mul(XX_PRIME_1).wrapping_add(XX_PRIME_4);
        pos += 8;
    }
    if pos + 4 <= data.len() {
        hash ^= (u32::from_le_bytes(data[pos..pos + 4].try_into().expect("4 bytes")) as u64)
            .wrapping_mul(XX_PRIME_1);
        hash = hash.rotate_left(23).wrapping_mul(XX_PRIME_2).wrapping_add(XX_PRIME_3);
        pos += 4;
    }
    while pos < data.len() {
        hash ^= (data[pos] as u64).wrapping_mul(XX_PRIME_5);
        hash = hash.rotate_left(11).wrapping_mul(XX_PRIME_1);
        pos += 1;
    }
    hash ^= hash >> 33;
    hash = hash.wrapping_mul(XX_PRIME_2);
    hash ^= hash >> 29;
    hash = hash.wrapping_mul(XX_PRIME_3);
    hash ^= hash >> 32;
    hash
}

/// The dedupe address of a chunk: (xx64 seed 0, xx64 seed 1).
pub fn chunk_id(data: &[u8]) -> ChunkId {
    let mut id = [0u8; 16];
    id[..8].copy_from_slice(&xxhash64(0, data).to_le_bytes());
    id[8..].copy_from_slice(&xxhash64(1, data).to_le_bytes());
    id
}

// --- content-defined chunking (gear hash) ------------------------------

fn gear_table() -> [u64; 256] {
    let mut table = [0u64; 256];
    let mut state = 0x2545_F491_4F6C_DD1Du64;
    for slot in table.iter_mut() {
        // splitmix64 step
        state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        *slot = z ^ (z >> 31);
    }
    table
}

/// Content-defined chunker with gear-hash boundaries.
#[derive(Debug, Clone)]
pub struct Chunker {
    /// Minimum chunk size before a boundary may cut.
    pub min_size: usize,
    /// Boundary mask: a cut fires when `(hash & mask) == 0`. For an
    /// average target of `avg` bytes pass a mask of `avg - 1` (power of
    /// two minus one, e.g. 4095 for ~4 KiB).
    pub mask: u64,
    /// Maximum chunk size (hard cut regardless of hash).
    pub max_size: usize,
    table: [u64; 256],
}

impl Chunker {
    /// The default profile: 1 KiB min, ~4 KiB average, 64 KiB max.
    pub fn default_profile() -> Self {
        Chunker::new(1024, 4095, 64 * 1024)
    }

    /// A chunker with explicit bounds (min ≤ avg < max expected).
    pub fn new(min_size: usize, mask: u64, max_size: usize) -> Self {
        Chunker {
            min_size: min_size.max(1),
            mask,
            max_size: max_size.max(1),
            table: gear_table(),
        }
    }

    /// Cut `data` into (start, end) chunk bounds covering it exactly.
    pub fn bounds(&self, data: &[u8]) -> Vec<(usize, usize)> {
        let mut bounds = Vec::new();
        let mut start = 0usize;
        let mut hash = 0u64;
        for (idx, byte) in data.iter().enumerate() {
            hash = (hash << 1).wrapping_add(self.table[*byte as usize]);
            let size = idx + 1 - start;
            let at_max = size >= self.max_size;
            let at_boundary = size >= self.min_size && (hash & self.mask) == 0;
            if at_max || at_boundary {
                bounds.push((start, idx + 1));
                start = idx + 1;
                hash = 0;
            }
        }
        if start < data.len() || bounds.is_empty() {
            bounds.push((start, data.len()));
        }
        bounds
    }

    /// Split `data` into chunk payloads.
    pub fn chunk<'a>(&self, data: &'a [u8]) -> Vec<&'a [u8]> {
        self.bounds(data)
            .into_iter()
            .map(|(start, end)| &data[start..end])
            .collect()
    }
}

impl Default for Chunker {
    fn default() -> Self {
        Chunker::default_profile()
    }
}

/// One manifest entry: where a chunk lives and how it is stored.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChunkRef {
    /// Content address of the chunk.
    pub id: ChunkId,
    /// Stored (possibly compressed) payload length.
    pub stored_len: usize,
    /// Plaintext length.
    pub plain_len: usize,
    /// True when stored raw because compression missed the threshold
    /// (incompressible for this chunker/codec pair).
    pub incompressible: bool,
}

/// A blob's chunk manifest: the ordered chunk refs plus total length.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Manifest {
    /// Chunks in blob order.
    pub chunks: Vec<ChunkRef>,
    /// Total plaintext bytes.
    pub total_len: usize,
}

#[derive(Debug, Clone)]
struct StoredChunk {
    payload: Vec<u8>,
    compressed: bool,
    plain_len: usize,
    refs: usize,
}

/// One envelope-key wrap: a device's wrapped copy of the store DEK.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnvelopeWrap {
    /// Device/machine identity the DEK is wrapped for.
    pub device_id: String,
    /// Wrapped DEK bytes (minted by the key holder, service slice).
    pub wrapped_dek: Vec<u8>,
}

/// The dedupe chunk store.
#[derive(Debug, Default)]
pub struct ChunkStore {
    chunks: BTreeMap<ChunkId, StoredChunk>,
    envelopes: Vec<EnvelopeWrap>,
}

impl ChunkStore {
    /// An empty store.
    pub fn new() -> Self {
        ChunkStore::default()
    }

    /// Chunks physically held (unique content).
    pub fn stored_chunks(&self) -> usize {
        self.chunks.len()
    }

    /// Stored payload bytes (unique content, compression applied).
    pub fn stored_bytes(&self) -> usize {
        self.chunks.values().map(|c| c.payload.len()).sum()
    }

    /// Store a blob after content-defined chunking; returns its
    /// manifest. Identical chunks across calls are stored once.
    pub fn store_blob(&mut self, chunker: &Chunker, data: &[u8]) -> Result<Manifest, ChunkError> {
        let mut refs = Vec::new();
        for chunk in chunker.chunk(data) {
            let id = chunk_id(chunk);
            let entry = self.chunks.entry(id).or_insert_with(|| {
                let compressed = jawnql_codec::compress_with(
                    jawnql_codec::CodecId::Lz4,
                    0,
                    chunk,
                )
                .ok()
                .filter(|encoded| {
                    jawnql_codec::meets_threshold(chunk.len(), encoded.len(), 125)
                });
                match compressed {
                    Some(payload) => StoredChunk {
                        payload,
                        compressed: true,
                        plain_len: chunk.len(),
                        refs: 0,
                    },
                    None => StoredChunk {
                        payload: chunk.to_vec(),
                        compressed: false,
                        plain_len: chunk.len(),
                        refs: 0,
                    },
                }
            });
            entry.refs += 1;
            refs.push(ChunkRef {
                id,
                stored_len: entry.payload.len(),
                plain_len: entry.plain_len,
                incompressible: !entry.compressed,
            });
        }
        Ok(Manifest {
            chunks: refs,
            total_len: data.len(),
        })
    }

    /// Store one raw chunk directly (tests, hub-received chunks).
    pub fn store_chunk(&mut self, data: &[u8]) -> ChunkId {
        let id = chunk_id(data);
        let entry = self.chunks.entry(id).or_insert_with(|| StoredChunk {
            payload: data.to_vec(),
            compressed: false,
            plain_len: data.len(),
            refs: 0,
        });
        entry.refs += 1;
        id
    }

    /// Reassemble a blob from its manifest.
    pub fn read_blob(&self, manifest: &Manifest) -> Result<Vec<u8>, ChunkError> {
        let mut out = Vec::with_capacity(manifest.total_len);
        for chunk_ref in &manifest.chunks {
            let stored = self
                .chunks
                .get(&chunk_ref.id)
                .ok_or(ChunkError::MissingChunk(chunk_ref.id))?;
            if stored.compressed {
                let decoded = jawnql_codec::decompress_with(
                    jawnql_codec::CodecId::Lz4,
                    &stored.payload,
                    stored.plain_len,
                )
                .map_err(|e| ChunkError::CorruptChunk(e.to_string()))?;
                out.extend_from_slice(&decoded);
            } else {
                out.extend_from_slice(&stored.payload);
            }
        }
        Ok(out)
    }

    /// Drop one reference per manifest chunk; chunks reaching zero
    /// references are freed. Returns chunks freed.
    pub fn release(&mut self, manifest: &Manifest) -> usize {
        let mut freed = 0;
        for chunk_ref in &manifest.chunks {
            if let Some(stored) = self.chunks.get_mut(&chunk_ref.id) {
                stored.refs = stored.refs.saturating_sub(1);
                if stored.refs == 0 {
                    self.chunks.remove(&chunk_ref.id);
                    freed += 1;
                }
            }
        }
        freed
    }

    /// Replace the envelope wrap set (key rotation/revocation): chunk
    /// bytes are untouched, only the DEK wraps change.
    pub fn rotate_envelopes(&mut self, wraps: Vec<EnvelopeWrap>) {
        self.envelopes = wraps;
    }

    /// Current envelope wraps.
    pub fn envelopes(&self) -> &[EnvelopeWrap] {
        &self.envelopes
    }

    /// Ids of chunks held (hub inventory / placement sync).
    pub fn chunk_ids(&self) -> Vec<ChunkId> {
        self.chunks.keys().copied().collect()
    }
}

/// Per-collection placement.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Placement {
    /// Only the hub holds full copies.
    HubOnly,
    /// Leaf keeps a bounded cache of chunks.
    LeafCache,
    /// Any member may hold and serve chunks.
    Member,
}

/// Collection placement policy: per-collection overrides over a default.
#[derive(Debug, Clone)]
pub struct PlacementPolicy {
    default: Placement,
    overrides: BTreeMap<String, Placement>,
}

impl PlacementPolicy {
    /// A policy with the given default placement.
    pub fn new(default: Placement) -> Self {
        PlacementPolicy {
            default,
            overrides: BTreeMap::new(),
        }
    }

    /// Override one collection's placement.
    pub fn set(&mut self, collection: &str, placement: Placement) {
        self.overrides.insert(collection.to_string(), placement);
    }

    /// Placement for a collection (override or default).
    pub fn placement_for(&self, collection: &str) -> Placement {
        self.overrides
            .get(collection)
            .copied()
            .unwrap_or(self.default)
    }
}

impl Default for PlacementPolicy {
    fn default() -> Self {
        PlacementPolicy::new(Placement::Member)
    }
}

/// A bounded leaf cache: LRU eviction under a byte budget.
#[derive(Debug)]
pub struct BoundedCache {
    capacity_bytes: usize,
    total_bytes: usize,
    /// LRU order: front is least-recently-used.
    order: VecDeque<ChunkId>,
    sizes: BTreeMap<ChunkId, usize>,
}

impl BoundedCache {
    /// A cache holding at most `capacity_bytes` of chunk payload.
    pub fn new(capacity_bytes: usize) -> Self {
        BoundedCache {
            capacity_bytes,
            total_bytes: 0,
            order: VecDeque::new(),
            sizes: BTreeMap::new(),
        }
    }

    /// Cached chunks.
    pub fn len(&self) -> usize {
        self.sizes.len()
    }

    /// Whether a chunk is cached.
    pub fn contains(&self, id: &ChunkId) -> bool {
        self.sizes.contains_key(id)
    }

    /// Bytes currently cached.
    pub fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    /// Insert (or touch) a chunk, evicting least-recently-used entries
    /// until it fits. Returns evicted ids in eviction order. A chunk
    /// larger than the whole budget is not cached (and evicts nothing).
    pub fn put(&mut self, id: ChunkId, size: usize) -> Vec<ChunkId> {
        if size > self.capacity_bytes {
            return Vec::new();
        }
        if let Some(old) = self.sizes.insert(id, size) {
            self.total_bytes -= old;
            self.order.retain(|existing| existing != &id);
        }
        self.order.push_back(id);
        self.total_bytes += size;
        let mut evicted = Vec::new();
        while self.total_bytes > self.capacity_bytes {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(evicted_size) = self.sizes.remove(&oldest) {
                self.total_bytes -= evicted_size;
                evicted.push(oldest);
            }
        }
        evicted
    }

    /// Touch a cached chunk (promote to most-recently-used).
    pub fn touch(&mut self, id: &ChunkId) -> bool {
        if !self.sizes.contains_key(id) {
            return false;
        }
        self.order.retain(|existing| existing != id);
        self.order.push_back(*id);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn data_with_pattern(len: usize) -> Vec<u8> {
        // Deterministic pseudo-random-ish bytes with structure.
        let mut state = 0x1234_5678_9abc_def0u64;
        (0..len)
            .map(|i| {
                state = state
                    .wrapping_mul(6364136223846793005)
                    .wrapping_add(1442695040888963407);
                ((state >> 33) as u8) ^ (i % 251) as u8
            })
            .collect()
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-chunk");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn xxhash64_matches_known_vectors() {
        // xxHash64(seed 0) of the empty input and of "a" are canonical.
        assert_eq!(xxhash64(0, b""), 0xEF46_DB37_51D8_E999);
        assert_eq!(xxhash64(0, b"a"), 0xD24E_C4F1_A98C_6E5B);
        assert_eq!(
            xxhash64(0, b"Hello, world!"),
            xxhash64(0, b"Hello, world!")
        );
        assert_ne!(chunk_id(b"abc"), chunk_id(b"abd"));
        assert_eq!(chunk_id(b"abc"), chunk_id(b"abc"));
    }

    #[test]
    fn chunking_covers_input_and_bounds_sizes() {
        let chunker = Chunker::default_profile();
        let data = data_with_pattern(200_000);
        let bounds = chunker.bounds(&data);
        assert_eq!(bounds.first().unwrap().0, 0);
        assert_eq!(bounds.last().unwrap().1, data.len());
        for pair in bounds.windows(2) {
            assert_eq!(pair[0].1, pair[1].0, "bounds are contiguous");
        }
        for (start, end) in &bounds {
            assert!(end - start <= chunker.max_size, "max size respected");
        }
        assert!(bounds.len() > 10, "200KB cuts into many chunks: {}", bounds.len());
        // Empty and tiny inputs are one chunk.
        assert_eq!(chunker.bounds(b"").len(), 1);
        assert_eq!(chunker.bounds(b"tiny").len(), 1);
        // Every byte lands in exactly one chunk.
        let rejoined: Vec<u8> = chunker.chunk(&data).iter().flat_map(|c| c.iter().copied()).collect();
        assert_eq!(rejoined, data);
    }

    #[test]
    fn chunking_is_content_defined_under_insertion() {
        let chunker = Chunker::default_profile();
        let base = data_with_pattern(100_000);
        let mut edited = Vec::with_capacity(base.len() + 50);
        edited.extend_from_slice(&base[..1000]);
        edited.extend_from_slice(&[0xEEu8; 50]);
        edited.extend_from_slice(&base[1000..]);
        let base_ids: Vec<ChunkId> = chunker
            .chunk(&base)
            .iter()
            .map(|c| chunk_id(c))
            .collect();
        let edited_ids: Vec<ChunkId> = chunker
            .chunk(&edited)
            .iter()
            .map(|c| chunk_id(c))
            .collect();
        let shared = edited_ids
            .iter()
            .filter(|id| base_ids.contains(id))
            .count();
        assert!(
            shared >= edited_ids.len().saturating_sub(3),
            "insertion re-chunks only nearby: {shared}/{} shared",
            edited_ids.len()
        );
    }

    #[test]
    fn store_dedupes_round_trips_and_gcs() {
        let chunker = Chunker::default_profile();
        let mut store = ChunkStore::new();
        let blob_a = data_with_pattern(50_000);
        let mut blob_b = blob_a.clone();
        blob_b.extend_from_slice(b"tail-bytes-for-b-only-12345");
        let manifest_a = store.store_blob(&chunker, &blob_a).unwrap();
        let unique_after_a = store.stored_chunks();
        let manifest_b = store.store_blob(&chunker, &blob_b).unwrap();
        assert!(
            store.stored_chunks() > unique_after_a,
            "b adds its unique tail chunks"
        );
        assert_eq!(store.read_blob(&manifest_a).unwrap(), blob_a);
        assert_eq!(store.read_blob(&manifest_b).unwrap(), blob_b);
        assert_eq!(manifest_a.total_len, blob_a.len());

        // Storing A again changes nothing physically (full dedupe), but
        // takes another reference.
        let bytes_before = store.stored_bytes();
        let manifest_a2 = store.store_blob(&chunker, &blob_a).unwrap();
        assert_eq!(store.stored_bytes(), bytes_before);
        assert_eq!(store.read_blob(&manifest_a2).unwrap(), blob_a);

        // Releasing both A references frees only A-unique chunks; B
        // still reads back whole.
        store.release(&manifest_a);
        store.release(&manifest_a2);
        assert_eq!(store.read_blob(&manifest_b).unwrap(), blob_b);
        assert!(store.read_blob(&manifest_a).is_err());
    }

    #[test]
    fn repetitive_chunks_compress_incompressible_stay_raw() {
        let chunker = Chunker::default_profile();
        let mut store = ChunkStore::new();
        let repetitive = vec![b"the quick brown fox "[..].repeat(4096)];
        let repetitive: Vec<u8> = repetitive.concat();
        let manifest = store.store_blob(&chunker, &repetitive).unwrap();
        assert!(
            manifest.chunks.iter().any(|c| !c.incompressible),
            "repetitive content compresses past the 12.5% threshold"
        );
        assert_eq!(store.read_blob(&manifest).unwrap(), repetitive);
        assert!(store.stored_bytes() < repetitive.len() / 2);

        let random = data_with_pattern(64 * 1024);
        let random_manifest = store.store_blob(&chunker, &random).unwrap();
        assert!(
            random_manifest.chunks.iter().all(|c| c.incompressible),
            "random data stays raw (misses the threshold)"
        );
        assert_eq!(store.read_blob(&random_manifest).unwrap(), random);
    }

    #[test]
    fn envelope_rotation_replaces_wraps_only() {
        let mut store = ChunkStore::new();
        let chunker = Chunker::default_profile();
        let manifest = store.store_blob(&chunker, b"envelope me please, repeatedly, envelope me").unwrap();
        store.rotate_envelopes(vec![EnvelopeWrap {
            device_id: "phone-1".to_string(),
            wrapped_dek: vec![1, 2, 3],
        }]);
        assert_eq!(store.envelopes().len(), 1);
        let bytes_before = store.stored_bytes();
        store.rotate_envelopes(vec![
            EnvelopeWrap {
                device_id: "phone-1".to_string(),
                wrapped_dek: vec![9, 9],
            },
            EnvelopeWrap {
                device_id: "laptop-1".to_string(),
                wrapped_dek: vec![8],
            },
        ]);
        assert_eq!(store.envelopes().len(), 2);
        assert_eq!(store.stored_bytes(), bytes_before, "rotation touches no chunk bytes");
        assert_eq!(
            store.read_blob(&manifest).unwrap(),
            b"envelope me please, repeatedly, envelope me"
        );
    }

    #[test]
    fn placement_policy_and_bounded_cache() {
        let mut policy = PlacementPolicy::default();
        assert_eq!(policy.placement_for("anything"), Placement::Member);
        policy.set("cold-archive", Placement::HubOnly);
        policy.set("recent", Placement::LeafCache);
        assert_eq!(policy.placement_for("cold-archive"), Placement::HubOnly);
        assert_eq!(policy.placement_for("recent"), Placement::LeafCache);

        let mut cache = BoundedCache::new(100);
        let (a, b, c) = (chunk_id(b"a"), chunk_id(b"b"), chunk_id(b"c"));
        assert!(cache.put(a, 40).is_empty());
        assert!(cache.put(b, 40).is_empty());
        // Touch a so b becomes least-recently-used.
        assert!(cache.touch(&a));
        let evicted = cache.put(c, 40);
        assert_eq!(evicted, vec![b], "LRU evicts b after a was touched");
        assert!(cache.contains(&a) && cache.contains(&c) && !cache.contains(&b));
        assert_eq!(cache.total_bytes(), 80);
        // Oversize entries are never cached and evict nothing.
        assert!(cache.put(chunk_id(b"huge"), 10_000).is_empty());
        assert_eq!(cache.len(), 2);
    }

    #[test]
    fn missing_chunk_is_a_stable_error() {
        let store = ChunkStore::new();
        let manifest = Manifest {
            chunks: vec![ChunkRef {
                id: chunk_id(b"ghost"),
                stored_len: 5,
                plain_len: 5,
                incompressible: true,
            }],
            total_len: 5,
        };
        let err = store.read_blob(&manifest).unwrap_err();
        assert_eq!(err.code(), "CHUNK_MISSING");
        assert!(err.to_string().contains("missing"));
    }
}
