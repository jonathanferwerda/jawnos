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
//! * **Envelope keys.** An encrypted store owns a random DEK and derives
//!   its keyed-id key from it. [`EnvelopeWrap`] records are
//!   `(device_id, wrapped_dek)` AEAD wraps under device/machine KEKs;
//!   [`ChunkStore::seal_envelope`], [`ChunkStore::open_envelope`] and
//!   [`ChunkStore::rekey_envelope`] implement enrollment, use and rotation,
//!   while revocation removes one wrap without touching chunk bytes.
//! * **Bounded leaf cache.** [`BoundedCache`] is the placement half a
//!   leaf runs locally: LRU eviction under a byte budget, so cold
//!   collections live on the hub while the leaf keeps a bounded working
//!   set (placement policy proper lands with the service slice).
//! * **Roles + dynamic hub selection (part 2).** [`assign_role`] maps
//!   measured node facts to a [`NodeRole`] (decision 11);
//!   [`rank_hubs`]/[`select_hub`] order hub candidates the decision-7
//!   way — a reachable server first, else reachable mains-powered
//!   machines by fewest disconnects in the last month — returning the
//!   full fallback order so a leaf syncs to whichever hub answers.
//! * **Per-collection compression.** [`CompressionPolicies`] carries
//!   per-collection `Auto`/`Raw` overrides beside [`PlacementPolicy`];
//!   `Raw` collections skip the codec entirely (decision 14: start at
//!   `none`, enable only after a measured ratio).
//! * **Deferred maintenance.** [`maintenance_decision`] gates chunk
//!   GC/compaction to idle time on mains or charging (decision 17).
//!
//! Hub query serving sits in the service slice; this crate supplies the
//! role/hub ordering and the chunk store those roles move around.

pub mod vfs;
pub mod vfs_client;
pub mod vfs_pool;
#[cfg(feature = "fuse")]
pub mod vfs_fuse;

use hmac::{Hmac, Mac};
use jawnql_crypto::{
    open as aead_open, seal_random as aead_seal_random, CipherSuite, FileDek,
};
use sha2::{Digest, Sha256};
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
    /// Stored payload failed its codec decode or authentication.
    CorruptChunk(String),
    /// Key generation, wrapping or opening failed.
    Crypto(String),
}

impl ChunkError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            ChunkError::MissingChunk(_) => "CHUNK_MISSING",
            ChunkError::CorruptChunk(_) => "CHUNK_CORRUPT",
            ChunkError::Crypto(_) => "CHUNK_CRYPTO",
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
        ChunkError::Crypto(msg) => write!(f, "chunk crypto failed: {}", msg),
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

const CHUNK_NONCE_LEN: usize = jawnql_crypto::NONCE_LEN;
const CHUNK_TAG_LEN: usize = jawnql_crypto::TAG_LEN;
const CHUNK_ID_KEY_DOMAIN: &[u8] = b"jawnql-chunk-id-key-v1";
const CHUNK_ID_HMAC_DOMAIN: &[u8] = b"jawnql-chunk-id-v1";
const CHUNK_AAD_DOMAIN: &[u8] = b"jawnql-chunk-v1";
const ENVELOPE_AAD_DOMAIN: &[u8] = b"jawnql-envelope-v1";

type HmacSha256 = Hmac<Sha256>;

/// Keyed content address: HMAC-SHA256 truncated to the 16-byte chunk id.
/// Unlike [`chunk_id`], this does not let someone who holds a chunk id test
/// whether a known plaintext is present without the chunk-id key.
pub fn keyed_chunk_id(key: &[u8; 32], data: &[u8]) -> ChunkId {
    let mut mac = HmacSha256::new_from_slice(key).expect("32-byte HMAC key");
    mac.update(CHUNK_ID_HMAC_DOMAIN);
    mac.update(data);
    let tag = mac.finalize().into_bytes();
    let mut id = [0u8; 16];
    id.copy_from_slice(&tag[..16]);
    id
}

fn derive_id_key(dek: &FileDek) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(CHUNK_ID_KEY_DOMAIN);
    hasher.update(dek.as_bytes());
    let digest = hasher.finalize();
    let mut key = [0u8; 32];
    key.copy_from_slice(&digest[..32]);
    key
}

fn chunk_aad(id: &ChunkId, plain_len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(CHUNK_AAD_DOMAIN.len() + 16 + 8);
    out.extend_from_slice(CHUNK_AAD_DOMAIN);
    out.extend_from_slice(id);
    out.extend_from_slice(&(plain_len as u64).to_le_bytes());
    out
}

fn envelope_aad(device_id: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(ENVELOPE_AAD_DOMAIN.len() + device_id.len());
    out.extend_from_slice(ENVELOPE_AAD_DOMAIN);
    out.extend_from_slice(device_id.as_bytes());
    out
}

fn seal_dek_to_device(
    dek: &FileDek,
    device_key: &DeviceKey,
    device_id: &str,
) -> Result<Vec<u8>, ChunkError> {
    let aad = envelope_aad(device_id);
    let (nonce, sealed) = aead_seal_random(
        CipherSuite::Aes256Gcm,
        device_key.as_bytes(),
        dek.as_bytes(),
        &aad,
    )
    .map_err(|e| ChunkError::Crypto(e.to_string()))?;
    let mut wrapped = Vec::with_capacity(CHUNK_NONCE_LEN + sealed.len());
    wrapped.extend_from_slice(&nonce);
    wrapped.extend_from_slice(&sealed);
    Ok(wrapped)
}

fn open_dek_from_device(
    wrapped: &[u8],
    device_key: &DeviceKey,
    device_id: &str,
) -> Result<FileDek, ChunkError> {
    if wrapped.len() < CHUNK_NONCE_LEN + CHUNK_TAG_LEN {
        return Err(ChunkError::Crypto("short envelope wrap".to_string()));
    }
    let nonce: [u8; CHUNK_NONCE_LEN] = wrapped[..CHUNK_NONCE_LEN]
        .try_into()
        .map_err(|_| ChunkError::Crypto("bad envelope nonce".to_string()))?;
    let plain = aead_open(
        CipherSuite::Aes256Gcm,
        device_key.as_bytes(),
        &nonce,
        &wrapped[CHUNK_NONCE_LEN..],
        &envelope_aad(device_id),
    )
    .map_err(|e| ChunkError::Crypto(e.to_string()))?;
    let bytes: [u8; 32] = plain
        .as_slice()
        .try_into()
        .map_err(|_| ChunkError::Crypto("wrapped DEK has the wrong length".to_string()))?;
    Ok(FileDek::from_bytes(bytes))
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
    encrypted: bool,
    plain_len: usize,
    refs: usize,
}

#[derive(Debug)]
struct ChunkCipher {
    dek: FileDek,
    id_key: [u8; 32],
}

/// A device/machine key-encryption key used to wrap a chunk-store DEK.
#[derive(Clone, PartialEq, Eq)]
pub struct DeviceKey([u8; 32]);

impl DeviceKey {
    /// Generate a random device/machine KEK.
    pub fn generate() -> Result<Self, ChunkError> {
        let mut bytes = [0u8; 32];
        jawnql_crypto::fill_random(&mut bytes)
            .map_err(|e| ChunkError::Crypto(e.to_string()))?;
        Ok(Self(bytes))
    }

    /// Load an existing 32-byte device/machine key.
    pub fn from_bytes(bytes: [u8; 32]) -> Self {
        Self(bytes)
    }

    /// Raw key bytes for the AEAD wrapper.
    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

impl fmt::Debug for DeviceKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("DeviceKey(redacted)")
    }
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
    cipher: Option<ChunkCipher>,
}

impl ChunkStore {
    /// An empty, unencrypted store (unit tests and explicit raw mode).
    pub fn new() -> Self {
        ChunkStore::default()
    }

    /// An encrypted store using an existing chunk DEK. The DEK also derives
    /// the separate keyed-chunk-id key.
    pub fn with_dek(dek: FileDek) -> Self {
        let id_key = derive_id_key(&dek);
        let mut store = Self::new();
        store.cipher = Some(ChunkCipher { dek, id_key });
        store
    }

    /// Generate a chunk DEK and return an encrypted store.
    pub fn generate_encrypted() -> Result<Self, ChunkError> {
        let dek = FileDek::generate().map_err(|e| ChunkError::Crypto(e.to_string()))?;
        Ok(Self::with_dek(dek))
    }

    /// Whether chunk payloads and keyed ids are encrypted/keyed.
    pub fn is_encrypted(&self) -> bool {
        self.cipher.is_some()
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
        self.store_blob_with(chunker, data, Compression::Auto)
    }

    /// [`store_blob`](Self::store_blob) with an explicit per-collection
    /// compression stance: `Raw` never offers a chunk to the codec, so
    /// already-compressed media and unmeasured collections stay raw
    /// (decision 14) instead of paying codec CPU for no saving.
    pub fn store_blob_with(
        &mut self,
        chunker: &Chunker,
        data: &[u8],
        compression: Compression,
    ) -> Result<Manifest, ChunkError> {
        let mut refs = Vec::new();
        for chunk in chunker.chunk(data) {
            let plain_id = chunk_id(chunk);
            let id = match self.cipher.as_ref() {
                Some(cipher) => keyed_chunk_id(&cipher.id_key, chunk),
                None => plain_id,
            };

            if let Some(existing) = self.chunks.get_mut(&id) {
                existing.refs += 1;
                refs.push(ChunkRef {
                    id,
                    stored_len: existing.payload.len(),
                    plain_len: existing.plain_len,
                    incompressible: !existing.compressed,
                });
                continue;
            }

            let compressed = match compression {
                Compression::Auto => jawnql_codec::compress_with(
                    jawnql_codec::CodecId::Lz4,
                    0,
                    chunk,
                )
                .ok()
                .filter(|encoded| {
                    jawnql_codec::meets_threshold(chunk.len(), encoded.len(), 125)
                }),
                Compression::Raw => None,
            };
            let compressed_flag = compressed.is_some();
            let inner = compressed.unwrap_or_else(|| chunk.to_vec());
            let (payload, encrypted) = match self.cipher.as_ref() {
                Some(cipher) => {
                    let aad = chunk_aad(&id, chunk.len());
                    let (nonce, sealed) = aead_seal_random(
                        CipherSuite::Aes256Gcm,
                        cipher.dek.as_bytes(),
                        &inner,
                        &aad,
                    )
                    .map_err(|e| ChunkError::Crypto(e.to_string()))?;
                    let mut payload = Vec::with_capacity(CHUNK_NONCE_LEN + sealed.len());
                    payload.extend_from_slice(&nonce);
                    payload.extend_from_slice(&sealed);
                    (payload, true)
                }
                None => (inner, false),
            };
            let stored_len = payload.len();
            self.chunks.insert(
                id,
                StoredChunk {
                    payload,
                    compressed: compressed_flag,
                    encrypted,
                    plain_len: chunk.len(),
                    refs: 1,
                },
            );
            refs.push(ChunkRef {
                id,
                stored_len,
                plain_len: chunk.len(),
                incompressible: !compressed_flag,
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
            encrypted: false,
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
            if stored.encrypted {
                let cipher = self.cipher.as_ref().ok_or_else(|| {
                    ChunkError::Crypto("encrypted chunk store is locked".to_string())
                })?;
                if stored.payload.len() < CHUNK_NONCE_LEN + CHUNK_TAG_LEN {
                    return Err(ChunkError::CorruptChunk(
                        "short encrypted chunk".to_string(),
                    ));
                }
                let nonce: [u8; CHUNK_NONCE_LEN] = stored.payload[..CHUNK_NONCE_LEN]
                    .try_into()
                    .map_err(|_| ChunkError::CorruptChunk("bad chunk nonce".to_string()))?;
                let aad = chunk_aad(&chunk_ref.id, stored.plain_len);
                let decrypted = aead_open(
                    CipherSuite::Aes256Gcm,
                    cipher.dek.as_bytes(),
                    &nonce,
                    &stored.payload[CHUNK_NONCE_LEN..],
                    &aad,
                )
                .map_err(|e| ChunkError::CorruptChunk(e.to_string()))?;
                if stored.compressed {
                    let decoded = jawnql_codec::decompress_with(
                        jawnql_codec::CodecId::Lz4,
                        &decrypted,
                        stored.plain_len,
                    )
                    .map_err(|e| ChunkError::CorruptChunk(e.to_string()))?;
                    out.extend_from_slice(&decoded);
                } else {
                    out.extend_from_slice(&decrypted);
                }
            } else if stored.compressed {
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

    /// Wrap the current store DEK to a device/machine key and add it to
    /// the envelope set. Enrolling one device never rewraps other devices.
    pub fn seal_envelope(
        &mut self,
        device_id: &str,
        device_key: &DeviceKey,
    ) -> Result<(), ChunkError> {
        let wrapped = {
            let dek = &self
                .cipher
                .as_ref()
                .ok_or_else(|| ChunkError::Crypto("encrypted store required".to_string()))?
                .dek;
            seal_dek_to_device(dek, device_key, device_id)?
        };
        self.add_envelope(EnvelopeWrap {
            device_id: device_id.to_string(),
            wrapped_dek: wrapped,
        });
        Ok(())
    }

    /// Unwrap one device's envelope and return the store DEK.
    pub fn open_envelope(
        &self,
        device_id: &str,
        device_key: &DeviceKey,
    ) -> Result<FileDek, ChunkError> {
        let wrap = self
            .envelopes
            .iter()
            .find(|wrap| wrap.device_id == device_id)
            .ok_or_else(|| ChunkError::Crypto(format!("no envelope for {}", device_id)))?;
        open_dek_from_device(&wrap.wrapped_dek, device_key, device_id)
    }

    /// Re-key one device envelope: prove the old KEK, unwrap the stable
    /// store DEK, and wrap it to the new KEK. Chunk bytes and other wraps
    /// are untouched.
    pub fn rekey_envelope(
        &mut self,
        device_id: &str,
        old_key: &DeviceKey,
        new_key: &DeviceKey,
    ) -> Result<(), ChunkError> {
        let dek = self.open_envelope(device_id, old_key)?;
        let wrapped = seal_dek_to_device(&dek, new_key, device_id)?;
        self.add_envelope(EnvelopeWrap {
            device_id: device_id.to_string(),
            wrapped_dek: wrapped,
        });
        Ok(())
    }

    /// Add (or replace) one device's DEK wrap without disturbing the
    /// other wraps — enrolling a new device must not re-wrap the set.
    pub fn add_envelope(&mut self, wrap: EnvelopeWrap) {
        if let Some(existing) = self
            .envelopes
            .iter_mut()
            .find(|w| w.device_id == wrap.device_id)
        {
            existing.wrapped_dek = wrap.wrapped_dek;
        } else {
            self.envelopes.push(wrap);
        }
    }

    /// Revoke one device's DEK wrap (lost/stolen device): that device
    /// can no longer unwrap the store DEK, chunk bytes untouched.
    /// Returns true when a wrap was present.
    pub fn revoke_envelope(&mut self, device_id: &str) -> bool {
        let before = self.envelopes.len();
        self.envelopes.retain(|w| w.device_id != device_id);
        self.envelopes.len() != before
    }

    /// Whether a device currently holds a DEK wrap.
    pub fn has_envelope(&self, device_id: &str) -> bool {
        self.envelopes.iter().any(|w| w.device_id == device_id)
    }

    /// Current envelope wraps.
    pub fn envelopes(&self) -> &[EnvelopeWrap] {
        &self.envelopes
    }

    /// Ids of chunks held (hub inventory / placement sync).
    pub fn chunk_ids(&self) -> Vec<ChunkId> {
        self.chunks.keys().copied().collect()
    }

    /// Whether the store currently holds this chunk.
    pub fn has_chunk(&self, id: &ChunkId) -> bool {
        self.chunks.contains_key(id)
    }

    /// Distinct plaintext bytes held after dedupe (before compression).
    pub fn plain_bytes(&self) -> usize {
        self.chunks.values().map(|c| c.plain_len).sum()
    }

    /// Read one chunk's plaintext back (leaf read-through fetch).
    pub fn read_chunk(&self, id: &ChunkId) -> Result<Vec<u8>, ChunkError> {
        let plain_len = self
            .chunks
            .get(id)
            .map(|c| c.plain_len)
            .ok_or(ChunkError::MissingChunk(*id))?;
        let manifest = Manifest {
            chunks: vec![ChunkRef {
                id: *id,
                stored_len: plain_len,
                plain_len,
                incompressible: false,
            }],
            total_len: plain_len,
        };
        self.read_blob(&manifest)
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

    /// Drop one cached chunk (explicit leaf eviction); returns its bytes.
    pub fn remove(&mut self, id: &ChunkId) -> Option<usize> {
        let size = self.sizes.remove(id)?;
        self.total_bytes -= size;
        self.order.retain(|existing| existing != id);
        Some(size)
    }

    /// Cached chunk ids, least-recently-used first.
    pub fn ids(&self) -> Vec<ChunkId> {
        self.order.iter().copied().collect()
    }
}

/// Per-collection compression stance (decision 14).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Compression {
    /// Offer chunks to the codec; keep the compressed form only past
    /// the >=12.5% savings threshold.
    Auto,
    /// Store chunks raw: never compress (already-compressed media,
    /// tiny hot data, collections not yet measured).
    Raw,
}

/// Per-collection compression overrides over a default (the
/// compression twin of [`PlacementPolicy`]).
#[derive(Debug, Clone)]
pub struct CompressionPolicies {
    default: Compression,
    overrides: BTreeMap<String, Compression>,
}

impl CompressionPolicies {
    /// Policies with the given default stance. Start every collection
    /// at `Raw` (`Compression::Raw`) and enable `Auto` per collection
    /// only after its measured ratio and CPU/battery cost (decision 14).
    pub fn new(default: Compression) -> Self {
        CompressionPolicies {
            default,
            overrides: BTreeMap::new(),
        }
    }

    /// Override one collection's compression stance.
    pub fn set(&mut self, collection: &str, compression: Compression) {
        self.overrides.insert(collection.to_string(), compression);
    }

    /// Compression stance for a collection (override or default).
    pub fn compression_for(&self, collection: &str) -> Compression {
        self.overrides
            .get(collection)
            .copied()
            .unwrap_or(self.default)
    }
}

impl Default for CompressionPolicies {
    fn default() -> Self {
        CompressionPolicies::new(Compression::Auto)
    }
}

/// The role a node plays in the hybrid design (decision 11).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum NodeRole {
    /// The designated always-on server.
    Server,
    /// Always-on hub: full history, indexes, media chunks, backups.
    Hub,
    /// Laptop/desktop: core data plus the working set.
    Member,
    /// Phone/battery device: core plus recent window plus outbox.
    Leaf,
}

impl NodeRole {
    /// Stable short name.
    pub fn label(self) -> &'static str {
        match self {
            NodeRole::Server => "server",
            NodeRole::Hub => "hub",
            NodeRole::Member => "member",
            NodeRole::Leaf => "leaf",
        }
    }

    /// Always-on roles carry the full history and serve chunks.
    pub fn is_always_on(self) -> bool {
        matches!(self, NodeRole::Server | NodeRole::Hub)
    }

    /// Whether this role holds full history (not a recent window).
    pub fn holds_full_history(self) -> bool {
        matches!(self, NodeRole::Server | NodeRole::Hub)
    }

    /// Whether this role serves chunks to other nodes.
    pub fn serves_chunks(self) -> bool {
        matches!(self, NodeRole::Server | NodeRole::Hub)
    }
}

/// Measured facts role assignment is decided from. The service/roster
/// layer supplies them (device class, power source); this crate only
/// maps facts to a role so the rule is testable without a house.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NodeFacts {
    /// Designated server-class machine.
    pub is_server: bool,
    /// Always-on (does not sleep with its lid/user).
    pub always_on: bool,
    /// Currently mains-powered.
    pub mains_powered: bool,
    /// Battery-only phone-class device.
    pub battery_only: bool,
}

/// Assign a node's role from its measured facts (decision 11):
/// server first, then an always-on mains machine as hub, battery-only
/// devices as leaves, everything else a member.
pub fn assign_role(facts: &NodeFacts) -> NodeRole {
    if facts.is_server {
        NodeRole::Server
    } else if facts.always_on && facts.mains_powered {
        NodeRole::Hub
    } else if facts.battery_only {
        NodeRole::Leaf
    } else {
        NodeRole::Member
    }
}

/// One hub candidate with the facts hub selection is measured from
/// (decision 7). `disconnects_last_month` comes from the roster/usage
/// layer; this crate consumes the count, it does not measure it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HubCandidate {
    /// Device/machine identity.
    pub device_id: String,
    /// The candidate's assigned role.
    pub role: NodeRole,
    /// Whether the candidate is mains-powered.
    pub mains_powered: bool,
    /// Disconnects in the last month.
    pub disconnects_last_month: u32,
    /// Whether the candidate answers right now.
    pub reachable: bool,
}

impl HubCandidate {
    /// Selection tier (lower wins): server, hub, other mains-powered,
    /// then anything else. A leaf never serves as a hub.
    fn tier(&self) -> u8 {
        match self.role {
            NodeRole::Server => 0,
            NodeRole::Hub => 1,
            NodeRole::Leaf => 99,
            NodeRole::Member => {
                if self.mains_powered {
                    2
                } else {
                    3
                }
            }
        }
    }
}

/// The ordered hub fallback list (decision 7): reachable servers
/// first, then hubs, then other mains-powered machines, then the
/// rest — each tier by fewest disconnects last month, ties by device
/// id so the order is stable. Unreachable candidates are excluded: a
/// leaf syncs to the first entry that answers, and records locally
/// while the list is empty.
pub fn rank_hubs(candidates: &[HubCandidate]) -> Vec<String> {
    let mut eligible: Vec<&HubCandidate> = candidates
        .iter()
        .filter(|c| c.reachable && c.tier() < 99)
        .collect();
    eligible.sort_by(|a, b| {
        (a.tier(), a.disconnects_last_month, &a.device_id)
            .cmp(&(b.tier(), b.disconnects_last_month, &b.device_id))
    });
    let mut ranked: Vec<String> = Vec::with_capacity(eligible.len());
    for c in eligible {
        if !ranked.contains(&c.device_id) {
            ranked.push(c.device_id.clone());
        }
    }
    ranked
}

/// The chosen hub: the head of [`rank_hubs`], or `None` when no hub
/// answers (the leaf records locally and syncs when one returns).
pub fn select_hub(candidates: &[HubCandidate]) -> Option<String> {
    rank_hubs(candidates).into_iter().next()
}

/// Power facts for the deferred-maintenance gate (decision 17).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PowerFacts {
    /// On mains power.
    pub on_mains: bool,
    /// Battery is charging.
    pub charging: bool,
}

/// Whether deferred maintenance (chunk GC, compaction) may run now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MaintenanceDecision {
    /// Idle and powered: run it.
    Run,
    /// The node is busy; defer rather than steal interactive time.
    DeferNotIdle,
    /// Idle but on battery and not charging: defer to mains/charging.
    DeferOnBattery,
}

/// Gate deferred maintenance to idle time on mains or while charging
/// (decision 17: checkpoints, compaction and backups run when idle,
/// on mains power, or while charging — never on a draining battery).
pub fn maintenance_decision(facts: &PowerFacts, idle: bool) -> MaintenanceDecision {
    if !idle {
        MaintenanceDecision::DeferNotIdle
    } else if facts.on_mains || facts.charging {
        MaintenanceDecision::Run
    } else {
        MaintenanceDecision::DeferOnBattery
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
    fn roles_assign_from_facts() {
        let facts = |is_server, always_on, mains_powered, battery_only| NodeFacts {
            is_server,
            always_on,
            mains_powered,
            battery_only,
        };
        assert_eq!(assign_role(&facts(true, false, false, false)), NodeRole::Server);
        assert_eq!(assign_role(&facts(false, true, true, false)), NodeRole::Hub);
        assert_eq!(assign_role(&facts(false, true, false, false)), NodeRole::Member);
        assert_eq!(assign_role(&facts(false, false, false, true)), NodeRole::Leaf);
        assert_eq!(assign_role(&facts(false, false, true, false)), NodeRole::Member);
        assert!(NodeRole::Server.is_always_on() && NodeRole::Server.serves_chunks());
        assert!(NodeRole::Hub.holds_full_history());
        assert!(!NodeRole::Leaf.serves_chunks() && !NodeRole::Leaf.holds_full_history());
        assert_eq!(NodeRole::Leaf.label(), "leaf");
    }

    #[test]
    fn hub_selection_prefers_server_then_least_disconnecting_mains() {
        let cand = |device_id: &str, role, mains_powered, d, reachable| HubCandidate {
            device_id: device_id.to_string(),
            role,
            mains_powered,
            disconnects_last_month: d,
            reachable,
        };
        let candidates = vec![
            cand("laptop", NodeRole::Member, true, 2, true),
            cand("dev", NodeRole::Server, true, 9, true),
            cand("box", NodeRole::Hub, true, 0, true),
            cand("phone", NodeRole::Leaf, false, 0, true),
            cand("old-server", NodeRole::Server, true, 0, false),
            cand("desktop", NodeRole::Member, true, 5, true),
            cand("tablet", NodeRole::Member, false, 1, true),
        ];
        // Server first even with more disconnects; unreachable server
        // and leaves are out; mains members by disconnects; battery
        // member last.
        assert_eq!(
            rank_hubs(&candidates),
            vec!["dev", "box", "laptop", "desktop", "tablet"]
        );
        assert_eq!(select_hub(&candidates).as_deref(), Some("dev"));
        // No server: the least-disconnecting mains machine wins.
        let no_server: Vec<HubCandidate> = candidates
            .into_iter()
            .filter(|c| c.role != NodeRole::Server)
            .collect();
        assert_eq!(select_hub(&no_server).as_deref(), Some("box"));
        // Nobody answers: no hub, the leaf records locally.
        let down: Vec<HubCandidate> = no_server
            .iter()
            .map(|c| HubCandidate { reachable: false, ..c.clone() })
            .collect();
        assert_eq!(select_hub(&down), None);
        assert!(rank_hubs(&down).is_empty());
    }

    #[test]
    fn raw_compression_policy_stores_uncompressed() {
        let chunker = Chunker::default_profile();
        let mut policies = CompressionPolicies::new(Compression::Raw);
        assert_eq!(policies.compression_for("anything"), Compression::Raw);
        policies.set("measured-text", Compression::Auto);
        assert_eq!(policies.compression_for("measured-text"), Compression::Auto);

        let repetitive: Vec<u8> = b"the quick brown fox ".repeat(4096);
        let mut store = ChunkStore::new();
        let raw = store
            .store_blob_with(&chunker, &repetitive, policies.compression_for("media"))
            .unwrap();
        assert!(
            raw.chunks.iter().all(|c| c.incompressible),
            "Raw stance never compresses, even past the threshold"
        );
        assert_eq!(store.read_blob(&raw).unwrap(), repetitive);
        // A fresh store: dedupe would otherwise (correctly) keep the
        // raw copies above.
        let mut store = ChunkStore::new();
        let auto = store
            .store_blob_with(&chunker, &repetitive, policies.compression_for("measured-text"))
            .unwrap();
        assert!(
            auto.chunks.iter().any(|c| !c.incompressible),
            "Auto stance compresses repetitive content for measured collections"
        );
        assert_eq!(store.read_blob(&auto).unwrap(), repetitive);
    }

    #[test]
    fn envelope_add_and_revoke_are_per_device() {
        let mut store = ChunkStore::new();
        store.add_envelope(EnvelopeWrap { device_id: "phone-1".into(), wrapped_dek: vec![1] });
        store.add_envelope(EnvelopeWrap { device_id: "laptop-1".into(), wrapped_dek: vec![2] });
        assert!(store.has_envelope("phone-1") && store.has_envelope("laptop-1"));
        // Re-adding a device replaces only its wrap.
        store.add_envelope(EnvelopeWrap { device_id: "phone-1".into(), wrapped_dek: vec![9, 9] });
        assert_eq!(store.envelopes().len(), 2);
        assert_eq!(store.envelopes()[0].wrapped_dek, vec![9, 9]);
        // Revoking a lost device leaves the others wrapped.
        assert!(store.revoke_envelope("phone-1"));
        assert!(!store.has_envelope("phone-1") && store.has_envelope("laptop-1"));
        assert!(!store.revoke_envelope("phone-1"), "second revoke finds nothing");
    }

    #[test]
    fn maintenance_gates_to_idle_mains_or_charging() {
        let facts = |on_mains, charging| PowerFacts { on_mains, charging };
        assert_eq!(maintenance_decision(&facts(true, false), true), MaintenanceDecision::Run);
        assert_eq!(maintenance_decision(&facts(false, true), true), MaintenanceDecision::Run);
        assert_eq!(
            maintenance_decision(&facts(false, false), true),
            MaintenanceDecision::DeferOnBattery
        );
        assert_eq!(
            maintenance_decision(&facts(true, true), false),
            MaintenanceDecision::DeferNotIdle
        );
    }

    #[test]
    fn keyed_chunk_ids_are_stable_and_distinct_from_plain_ids() {
        let key = [0x42u8; 32];
        assert_eq!(keyed_chunk_id(&key, b"abc"), keyed_chunk_id(&key, b"abc"));
        assert_ne!(keyed_chunk_id(&key, b"abc"), keyed_chunk_id(&key, b"abd"));
        assert_ne!(
            keyed_chunk_id(&key, b"abc"),
            keyed_chunk_id(&[0x43u8; 32], b"abc")
        );
        assert_ne!(keyed_chunk_id(&key, b"abc"), chunk_id(b"abc"));
    }

    #[test]
    fn encrypted_chunks_dedupe_round_trip_and_hide_plaintext() {
        let chunker = Chunker::default_profile();
        let mut store = ChunkStore::generate_encrypted().unwrap();
        assert!(store.is_encrypted());
        let data = b"encrypted chunk marker ".repeat(1_500);
        let data = data.as_slice();

        let first = store.store_blob(&chunker, data).unwrap();
        let second = store.store_blob(&chunker, data).unwrap();
        assert_eq!(
            first.chunks.iter().map(|c| c.id).collect::<Vec<_>>(),
            second.chunks.iter().map(|c| c.id).collect::<Vec<_>>(),
            "same plaintext converges to the same keyed ids"
        );
        assert_eq!(store.stored_chunks(), first.chunks.len());
        assert_eq!(store.read_blob(&first).unwrap(), data);
        assert_eq!(store.read_blob(&second).unwrap(), data);

        let id_key = store.cipher.as_ref().unwrap().id_key;
        for (chunk, reference) in chunker.chunk(data).iter().zip(&first.chunks) {
            assert_eq!(reference.id, keyed_chunk_id(&id_key, chunk));
            assert_ne!(reference.id, chunk_id(chunk));
        }
        for stored in store.chunks.values() {
            assert!(stored.encrypted);
            assert!(
                !stored
                    .payload
                    .windows(b"encrypted chunk marker".len())
                    .any(|window| window == b"encrypted chunk marker"),
                "ciphertext must not contain the plaintext marker"
            );
        }
    }

    #[test]
    fn encrypted_compression_still_detects_incompressible_chunks() {
        let chunker = Chunker::default_profile();
        let mut store = ChunkStore::generate_encrypted().unwrap();

        let repetitive: Vec<u8> = b"the quick brown fox ".repeat(4_096);
        let compressed = store
            .store_blob_with(&chunker, &repetitive, Compression::Auto)
            .unwrap();
        assert!(
            compressed.chunks.iter().any(|c| !c.incompressible),
            "compressible chunks are compressed before encryption"
        );
        assert_eq!(store.read_blob(&compressed).unwrap(), repetitive);

        let random = data_with_pattern(64 * 1024);
        let raw = store
            .store_blob_with(&chunker, &random, Compression::Auto)
            .unwrap();
        assert!(
            raw.chunks.iter().all(|c| c.incompressible),
            "random chunks remain raw inside the encrypted envelope"
        );
        assert_eq!(store.read_blob(&raw).unwrap(), random);
    }

    #[test]
    fn device_envelopes_wrap_rekey_and_revoke() {
        let dek = FileDek::generate().unwrap();
        let mut store = ChunkStore::with_dek(dek);
        let phone = DeviceKey::generate().unwrap();
        let laptop = DeviceKey::generate().unwrap();

        store.seal_envelope("phone", &phone).unwrap();
        store.seal_envelope("laptop", &laptop).unwrap();
        let opened = store.open_envelope("phone", &phone).unwrap();
        assert_eq!(
            opened.as_bytes(),
            store.cipher.as_ref().unwrap().dek.as_bytes()
        );
        assert!(store.open_envelope("phone", &laptop).is_err());

        let new_phone = DeviceKey::generate().unwrap();
        store
            .rekey_envelope("phone", &phone, &new_phone)
            .unwrap();
        assert!(store.open_envelope("phone", &phone).is_err());
        assert_eq!(
            store.open_envelope("phone", &new_phone).unwrap().as_bytes(),
            store.cipher.as_ref().unwrap().dek.as_bytes()
        );
        assert_eq!(store.envelopes().len(), 2);

        assert!(store.revoke_envelope("phone"));
        assert!(store.open_envelope("phone", &new_phone).is_err());
        assert!(store.open_envelope("laptop", &laptop).is_ok());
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
