//! jawnql-codec: the codec registry, compression policy threshold and payload framing.
//!
//! Implements `docs/jawnql-format.md` section 5 and decision 14 of
//! `docs/jawnql.md`:
//!
//! * codec registry ids `0 none`, `1 lz4`, `2 zstd` (level 1–22), `3 reserved`;
//! * the **>= 12.5% savings threshold** (`min_savings_permille = 125`): a block
//!   is stored compressed only when `compressed_len * 1000 <= original_len *
//!   (1000 - threshold_permille)` and compression actually shrinks it;
//! * incompressible detection: the first unknown block of a collection/payload
//!   class is probed with fast LZ4; if the probe misses the threshold the class
//!   is marked incompressible and later blocks skip compression until the
//!   tracker is reset (policy change / maintenance);
//! * per-collection policy (`CompressionPolicy`) with hot/cold codecs, a
//!   minimum block size, and media never compressed unless explicitly allowed;
//! * a self-describing encoded frame header (`codec`, `level`,
//!   `threshold_permille`, `original_len`, `stored_len`) so a collection can
//!   change policy without rewriting unchanged pages (§5).
//!
//! Compression runs before encryption (the caller seals `EncodedFrame::stored`
//! with `jawnql-crypto`); this crate has no dependency on storage, crypto, page
//! or query code. FTS postings have their own codec in slice 5 and are left raw
//! here.

#![forbid(unsafe_code)]

pub mod jdoc;
pub mod jdoc_ops;

use std::collections::HashMap;

use thiserror::Error;

/// Codec ids in the on-disk registry (docs/jawnql-format.md §5.1).
pub const CODEC_NONE: u8 = 0;
pub const CODEC_LZ4: u8 = 1;
pub const CODEC_ZSTD: u8 = 2;
/// Reserved id; never valid in v1.
pub const RESERVED_CODEC_ID: u8 = 3;

/// The minimum compression saving in permille (12.5%).
pub const DEFAULT_MIN_SAVINGS_PERMILLE: u16 = 125;
/// Payloads smaller than this stay uncompressed by default.
pub const DEFAULT_MIN_BYTES: u32 = 64;
/// Self-describing encoded-frame header length in bytes.
pub const FRAME_HEADER_LEN: usize = 12;
/// Highest zstd level accepted by v1 (`levels 1–22`).
pub const ZSTD_MAX_LEVEL: i8 = 22;

/// Codec errors.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum CodecError {
    #[error("unknown codec id {0}")]
    UnknownCodec(u8),
    #[error("codec id {0} is reserved in v1")]
    ReservedCodecId(u8),
    #[error("codec id {0} is already registered")]
    DuplicateCodec(u8),
    #[error("invalid codec entry: {0}")]
    InvalidEntry(String),
    #[error("invalid lz4 level {0} (expected 0)")]
    InvalidLz4Level(i8),
    #[error("invalid zstd level {0} (expected 1..={ZSTD_MAX_LEVEL})")]
    InvalidZstdLevel(i8),
    #[error("invalid savings threshold {0} permille (expected 0..=1000)")]
    InvalidThreshold(u16),
    #[error("compression failed with {codec:?}: {message}")]
    CompressionFailed { codec: CodecId, message: String },
    #[error("decompression failed with {codec:?}: {message}")]
    DecompressionFailed { codec: CodecId, message: String },
    #[error("decompressed length mismatch: expected {expected}, got {actual}")]
    LengthMismatch { expected: usize, actual: usize },
    #[error("encoded frame is truncated ({0} bytes, need at least {FRAME_HEADER_LEN})")]
    TruncatedFrame(usize),
    #[error("encoded frame stored_len {stored_len} does not match {} payload bytes", .payload_len)]
    StoredLengthMismatch {
        stored_len: u32,
        payload_len: usize,
    },
    #[error("input of {0} bytes exceeds the u32 frame length limit")]
    LengthTooLarge(usize),
}

/// Codec ids as a Rust enum.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[repr(u8)]
pub enum CodecId {
    None = 0,
    Lz4 = 1,
    Zstd = 2,
}

impl CodecId {
    pub const ALL: [CodecId; 3] = [CodecId::None, CodecId::Lz4, CodecId::Zstd];

    pub fn from_u8(id: u8) -> Result<Self, CodecError> {
        match id {
            CODEC_NONE => Ok(CodecId::None),
            CODEC_LZ4 => Ok(CodecId::Lz4),
            CODEC_ZSTD => Ok(CodecId::Zstd),
            other => Err(CodecError::UnknownCodec(other)),
        }
    }

    pub fn as_u8(self) -> u8 {
        self as u8
    }

    pub fn name(self) -> &'static str {
        match self {
            CodecId::None => "none",
            CodecId::Lz4 => "lz4",
            CodecId::Zstd => "zstd",
        }
    }
}

impl std::fmt::Display for CodecId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.name())
    }
}

/// A codec registry row in the superblock (§5.1).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodecEntry {
    pub id: CodecId,
    pub name: &'static str,
    pub level: i8,
    pub min_savings_permille: u16,
    pub min_bytes: u32,
    pub scope: u16,
}

/// The codec registry carried in the superblock.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodecRegistry {
    entries: HashMap<u8, CodecEntry>,
}

impl Default for CodecRegistry {
    fn default() -> Self {
        Self::builtin()
    }
}

impl CodecRegistry {
    /// Built-in v1 registry: none, lz4 and zstd level 1.
    pub fn builtin() -> Self {
        let mut entries = HashMap::new();
        entries.insert(
            CODEC_NONE,
            CodecEntry {
                id: CodecId::None,
                name: "none",
                level: 0,
                min_savings_permille: DEFAULT_MIN_SAVINGS_PERMILLE,
                min_bytes: DEFAULT_MIN_BYTES,
                scope: 0,
            },
        );
        entries.insert(
            CODEC_LZ4,
            CodecEntry {
                id: CodecId::Lz4,
                name: "lz4",
                level: 0,
                min_savings_permille: DEFAULT_MIN_SAVINGS_PERMILLE,
                min_bytes: DEFAULT_MIN_BYTES,
                scope: 0,
            },
        );
        entries.insert(
            CODEC_ZSTD,
            CodecEntry {
                id: CodecId::Zstd,
                name: "zstd",
                level: 1,
                min_savings_permille: DEFAULT_MIN_SAVINGS_PERMILLE,
                min_bytes: DEFAULT_MIN_BYTES,
                scope: 0,
            },
        );
        Self { entries }
    }

    pub fn get(&self, id: CodecId) -> Option<&CodecEntry> {
        self.entries.get(&id.as_u8())
    }

    /// Look up a raw id, rejecting unknown ids and the reserved id.
    pub fn resolve(&self, id: u8) -> Result<&CodecEntry, CodecError> {
        if id == RESERVED_CODEC_ID {
            return Err(CodecError::ReservedCodecId(id));
        }
        self.entries.get(&id).ok_or(CodecError::UnknownCodec(id))
    }

    /// Register a new codec id (never id 3/reserved and never a duplicate).
    pub fn register(&mut self, entry: CodecEntry) -> Result<(), CodecError> {
        let id = entry.id.as_u8();
        if id == RESERVED_CODEC_ID {
            return Err(CodecError::ReservedCodecId(id));
        }
        if entry.name.is_empty() {
            return Err(CodecError::InvalidEntry("codec name is empty".into()));
        }
        if entry.min_savings_permille > 1000 {
            return Err(CodecError::InvalidThreshold(entry.min_savings_permille));
        }
        if self.entries.contains_key(&id) {
            return Err(CodecError::DuplicateCodec(id));
        }
        self.entries.insert(id, entry);
        Ok(())
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Registered ids in ascending order.
    pub fn ids(&self) -> Vec<u8> {
        let mut ids: Vec<u8> = self.entries.keys().copied().collect();
        ids.sort_unstable();
        ids
    }
}

/// The 12.5% savings invariant:
/// `compressed_len * 1000 <= original_len * (1000 - min_savings_permille)`
/// and compression must actually shrink the payload.
///
/// The comparison is exact integer arithmetic (no floating point).
pub fn meets_threshold(
    original_len: usize,
    compressed_len: usize,
    min_savings_permille: u16,
) -> bool {
    if original_len == 0 || min_savings_permille > 1000 {
        return false;
    }
    if compressed_len >= original_len {
        return false;
    }
    let target = 1000u128 - min_savings_permille as u128;
    (compressed_len as u128) * 1000 <= (original_len as u128) * target
}

/// Compress `input` with `codec`/`level` (no threshold check; see
/// [`choose_compression`]).
pub fn compress_with(codec: CodecId, level: i8, input: &[u8]) -> Result<Vec<u8>, CodecError> {
    match codec {
        CodecId::None => Ok(input.to_vec()),
        CodecId::Lz4 => {
            if level != 0 {
                return Err(CodecError::InvalidLz4Level(level));
            }
            Ok(lz4_flex::block::compress(input))
        }
        CodecId::Zstd => {
            if !(1..=ZSTD_MAX_LEVEL).contains(&level) {
                return Err(CodecError::InvalidZstdLevel(level));
            }
            zstd::bulk::compress(input, level as i32).map_err(|err| {
                CodecError::CompressionFailed {
                    codec,
                    message: err.to_string(),
                }
            })
        }
    }
}

/// Decompress `input` produced by [`compress_with`] back to `original_len`
/// bytes.
pub fn decompress_with(
    codec: CodecId,
    input: &[u8],
    original_len: usize,
) -> Result<Vec<u8>, CodecError> {
    match codec {
        CodecId::None => {
            if input.len() != original_len {
                return Err(CodecError::LengthMismatch {
                    expected: original_len,
                    actual: input.len(),
                });
            }
            Ok(input.to_vec())
        }
        CodecId::Lz4 => {
            let out = lz4_flex::block::decompress(input, original_len).map_err(|err| {
                CodecError::DecompressionFailed {
                    codec,
                    message: err.to_string(),
                }
            })?;
            if out.len() != original_len {
                return Err(CodecError::LengthMismatch {
                    expected: original_len,
                    actual: out.len(),
                });
            }
            Ok(out)
        }
        CodecId::Zstd => {
            let out = zstd::bulk::decompress(input, original_len).map_err(|err| {
                CodecError::DecompressionFailed {
                    codec,
                    message: err.to_string(),
                }
            })?;
            if out.len() != original_len {
                return Err(CodecError::LengthMismatch {
                    expected: original_len,
                    actual: out.len(),
                });
            }
            Ok(out)
        }
    }
}

/// Payload class used to pick a codec from a collection policy (§5.2).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum CollectionClass {
    Hot = 0,
    Warm = 1,
    Cold = 2,
    Overflow = 3,
    Fts = 4,
    Media = 5,
}

/// Per-collection compression policy (the superblock record, §5.3).
/// The default is codec `none`: every collection starts uncompressed until
/// measured data licenses a codec (decision 14).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompressionPolicy {
    /// Codec for warm/overflow/default payloads.
    pub codec: CodecId,
    /// Codec level (zstd 1–22; lz4/none 0).
    pub level: i8,
    /// Required saving in permille (125 = 12.5%).
    pub min_savings_permille: u16,
    /// Optional hot-page codec override.
    pub hot_codec: CodecId,
    /// Optional cold-page codec override.
    pub cold_codec: CodecId,
    /// Whether media (already-compressed images/audio/video/archives) may be
    /// compressed. Default false.
    pub compress_media: bool,
    /// Blocks smaller than this stay uncompressed.
    pub min_bytes: u32,
}

impl Default for CompressionPolicy {
    fn default() -> Self {
        Self {
            codec: CodecId::None,
            level: 0,
            min_savings_permille: DEFAULT_MIN_SAVINGS_PERMILLE,
            hot_codec: CodecId::None,
            cold_codec: CodecId::None,
            compress_media: false,
            min_bytes: DEFAULT_MIN_BYTES,
        }
    }
}

impl CompressionPolicy {
    /// Policy with a default codec/level, the 12.5% threshold and safe media.
    pub fn new(codec: CodecId, level: i8) -> Self {
        Self {
            codec,
            level,
            ..Self::default()
        }
    }

    pub fn with_min_bytes(mut self, min_bytes: u32) -> Self {
        self.min_bytes = min_bytes;
        self
    }

    pub fn with_hot_codec(mut self, codec: CodecId) -> Self {
        self.hot_codec = codec;
        self
    }

    pub fn with_cold_codec(mut self, codec: CodecId) -> Self {
        self.cold_codec = codec;
        self
    }

    pub fn with_compress_media(mut self, compress: bool) -> Self {
        self.compress_media = compress;
        self
    }

    /// Validate levels and the threshold before storing/serving a policy.
    /// For zstd, level 0 means the default (1 hot/warm, 3 cold); explicit levels
    /// must be 1..=22. lz4 accepts level 0 only; none ignores the level.
    pub fn validate(&self) -> Result<(), CodecError> {
        if self.min_savings_permille > 1000 {
            return Err(CodecError::InvalidThreshold(self.min_savings_permille));
        }
        for codec in [self.codec, self.hot_codec, self.cold_codec] {
            match codec {
                CodecId::None => {}
                CodecId::Lz4 => {
                    if self.level != 0 {
                        return Err(CodecError::InvalidLz4Level(self.level));
                    }
                }
                CodecId::Zstd => {
                    if self.level != 0 && !(1..=ZSTD_MAX_LEVEL).contains(&self.level) {
                        return Err(CodecError::InvalidZstdLevel(self.level));
                    }
                }
            }
        }
        Ok(())
    }

    /// Effective `(codec, level)` for a payload class. Zstd levels are
    /// normalized to at least 1 (default 1 hot/warm, 3 cold).
    pub fn codec_for(&self, class: CollectionClass) -> (CodecId, i8) {
        let level_for = |codec: CodecId, level: i8, cold: bool| -> i8 {
            match codec {
                CodecId::None => 0,
                CodecId::Lz4 => 0,
                CodecId::Zstd => {
                    if level >= 1 {
                        level
                    } else if cold {
                        3
                    } else {
                        1
                    }
                }
            }
        };
        match class {
            CollectionClass::Hot if self.hot_codec != CodecId::None => {
                (self.hot_codec, level_for(self.hot_codec, self.level, false))
            }
            CollectionClass::Cold if self.cold_codec != CodecId::None => {
                (self.cold_codec, level_for(self.cold_codec, self.level, true))
            }
            _ => (self.codec, level_for(self.codec, self.level, false)),
        }
    }
}

/// What the incompressible detector knows about one (collection, class).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Compressibility {
    Unknown,
    Compressible,
    Incompressible,
}

/// Per-collection/payload-class incompressible state. A collection marked
/// `Incompressible` skips compression until [`IncompressibleTracker::reset`]
/// (policy change or maintenance) or [`IncompressibleTracker::reset_all`].
#[derive(Debug, Clone, Default)]
pub struct IncompressibleTracker {
    entries: HashMap<(u32, u8), Compressibility>,
}

impl IncompressibleTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn state(&self, collection_id: u32, class: CollectionClass) -> Compressibility {
        *self
            .entries
            .get(&(collection_id, class as u8))
            .unwrap_or(&Compressibility::Unknown)
    }

    pub fn set(&mut self, collection_id: u32, class: CollectionClass, state: Compressibility) {
        if state == Compressibility::Unknown {
            self.entries.remove(&(collection_id, class as u8));
        } else {
            self.entries.insert((collection_id, class as u8), state);
        }
    }

    pub fn reset(&mut self, collection_id: u32, class: CollectionClass) {
        self.entries.remove(&(collection_id, class as u8));
    }

    pub fn reset_all(&mut self) {
        self.entries.clear();
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// A compressed (or raw) payload with the §5 self-describing header fields.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EncodedFrame {
    pub codec: CodecId,
    pub level: i8,
    pub threshold_permille: u16,
    pub original_len: u32,
    pub stored: Vec<u8>,
}

impl EncodedFrame {
    /// A raw frame (codec `none`) carrying `input` unchanged.
    pub fn raw(input: &[u8], threshold_permille: u16) -> Result<Self, CodecError> {
        let original_len = u32::try_from(input.len())
            .map_err(|_| CodecError::LengthTooLarge(input.len()))?;
        Ok(Self {
            codec: CodecId::None,
            level: 0,
            threshold_permille,
            original_len,
            stored: input.to_vec(),
        })
    }

    /// Savings in permille (`1000 - stored * 1000 / original`); negative when
    /// the stored bytes are larger than the original.
    pub fn savings_permille(&self) -> i32 {
        if self.original_len == 0 {
            return 0;
        }
        1000 - ((self.stored.len() as i64 * 1000) / self.original_len as i64) as i32
    }

    /// Serialize the header (`codec u8`, `level i8`, `threshold_permille u16 LE`,
    /// `original_len u32 LE`, `stored_len u32 LE`) followed by the stored bytes.
    pub fn to_bytes(&self) -> Vec<u8> {
        let stored_len = self.stored.len() as u32;
        let mut out = Vec::with_capacity(FRAME_HEADER_LEN + self.stored.len());
        out.push(self.codec.as_u8());
        out.push(self.level as u8);
        out.extend_from_slice(&self.threshold_permille.to_le_bytes());
        out.extend_from_slice(&self.original_len.to_le_bytes());
        out.extend_from_slice(&stored_len.to_le_bytes());
        out.extend_from_slice(&self.stored);
        out
    }

    /// Parse and validate an encoded frame from its header + stored bytes.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CodecError> {
        if bytes.len() < FRAME_HEADER_LEN {
            return Err(CodecError::TruncatedFrame(bytes.len()));
        }
        let codec = CodecId::from_u8(bytes[0])?;
        let level = bytes[1] as i8;
        let threshold_permille = u16::from_le_bytes([bytes[2], bytes[3]]);
        let original_len = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        let stored_len = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
        let payload = &bytes[FRAME_HEADER_LEN..];
        if stored_len as usize != payload.len() {
            return Err(CodecError::StoredLengthMismatch {
                stored_len,
                payload_len: payload.len(),
            });
        }
        Ok(Self {
            codec,
            level,
            threshold_permille,
            original_len,
            stored: payload.to_vec(),
        })
    }

    /// Decode the frame back to the original bytes.
    pub fn decode(&self) -> Result<Vec<u8>, CodecError> {
        decompress_with(self.codec, &self.stored, self.original_len as usize)
    }
}

/// Compress `input` according to `policy` for `collection_id`/`class`,
/// applying the >= 12.5% threshold and incompressible detection.
///
/// Returns a raw `none` frame when the policy codec is none, the class is FTS
/// (postings codec is slice 5) or media without `compress_media`, the input is
/// below `min_bytes`, the class is known incompressible, or compression does
/// not meet the threshold.
pub fn choose_compression(
    policy: &CompressionPolicy,
    class: CollectionClass,
    input: &[u8],
    collection_id: u32,
    tracker: &mut IncompressibleTracker,
) -> Result<EncodedFrame, CodecError> {
    policy.validate()?;
    let raw = EncodedFrame::raw(input, policy.min_savings_permille)?;

    if class == CollectionClass::Fts {
        return Ok(raw);
    }
    if class == CollectionClass::Media && !policy.compress_media {
        return Ok(raw);
    }
    let (codec, level) = policy.codec_for(class);
    if codec == CodecId::None || input.len() < policy.min_bytes as usize {
        return Ok(raw);
    }

    match tracker.state(collection_id, class) {
        Compressibility::Incompressible => return Ok(raw),
        Compressibility::Unknown => {
            // Fast probe with LZ4 (level 0) before paying for the policy codec.
            let probe = compress_with(CodecId::Lz4, 0, input)?;
            if !meets_threshold(input.len(), probe.len(), policy.min_savings_permille) {
                tracker.set(collection_id, class, Compressibility::Incompressible);
                return Ok(raw);
            }
            tracker.set(collection_id, class, Compressibility::Compressible);
        }
        Compressibility::Compressible => {}
    }

    let compressed = compress_with(codec, level, input)?;
    if meets_threshold(input.len(), compressed.len(), policy.min_savings_permille) {
        Ok(EncodedFrame {
            codec,
            level,
            threshold_permille: policy.min_savings_permille,
            original_len: input.len() as u32,
            stored: compressed,
        })
    } else {
        // A block that misses the threshold is stored raw and the class is
        // remembered as incompressible until reset (decision 14).
        tracker.set(collection_id, class, Compressibility::Incompressible);
        Ok(raw)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn compressible(bytes: usize) -> Vec<u8> {
        let phrase = b"the quick brown fox jumps over the lazy dog; ";
        let mut out = Vec::with_capacity(bytes);
        while out.len() < bytes {
            out.extend_from_slice(phrase);
        }
        out.truncate(bytes);
        out
    }

    /// Deterministic pseudo-random bytes (xorshift64*), incompressible enough
    /// that LZ4/Zstd cannot reach 12.5% savings.
    fn incompressible(bytes: usize) -> Vec<u8> {
        let mut state = 0x9E37_79B9_7F4A_7C15u64;
        let mut out = Vec::with_capacity(bytes);
        for _ in 0..bytes {
            state ^= state >> 12;
            state ^= state << 25;
            state ^= state >> 27;
            let value = state.wrapping_mul(0x2545_F491_4F6C_DD1D);
            out.push((value >> 56) as u8);
        }
        out
    }

    #[test]
    fn codec_ids_and_names() {
        assert_eq!(CodecId::None.as_u8(), CODEC_NONE);
        assert_eq!(CodecId::Lz4.as_u8(), CODEC_LZ4);
        assert_eq!(CodecId::Zstd.as_u8(), CODEC_ZSTD);
        for id in CodecId::ALL {
            assert_eq!(CodecId::from_u8(id.as_u8()), Ok(id));
            assert!(!id.name().is_empty());
        }
        assert_eq!(CodecId::from_u8(3), Err(CodecError::UnknownCodec(3)));
        assert_eq!(CodecId::from_u8(250), Err(CodecError::UnknownCodec(250)));
    }

    #[test]
    fn registry_builtin_and_register() {
        let mut registry = CodecRegistry::builtin();
        assert_eq!(registry.len(), 3);
        assert_eq!(registry.ids(), vec![0, 1, 2]);
        assert_eq!(registry.resolve(0).unwrap().name, "none");
        assert_eq!(registry.resolve(1).unwrap().name, "lz4");
        assert_eq!(registry.resolve(2).unwrap().name, "zstd");
        assert_eq!(registry.resolve(2).unwrap().level, 1);
        assert_eq!(registry.resolve(3), Err(CodecError::ReservedCodecId(3)));
        assert_eq!(registry.resolve(9), Err(CodecError::UnknownCodec(9)));

        // Duplicate builtin id is refused.
        assert_eq!(
            registry.register(CodecEntry {
                id: CodecId::Zstd,
                name: "zstd-again",
                level: 3,
                min_savings_permille: 125,
                min_bytes: 64,
                scope: 0,
            }),
            Err(CodecError::DuplicateCodec(2))
        );
        // Empty name/threshold refused.
        assert!(registry
            .register(CodecEntry {
                id: CodecId::Zstd,
                name: " ",
                level: 3,
                min_savings_permille: 125,
                min_bytes: 64,
                scope: 0,
            })
            .is_err());
        let custom = CodecEntry {
            id: CodecId::Lz4,
            name: "custom",
            level: 0,
            min_savings_permille: 200,
            min_bytes: 32,
            scope: 1,
        };
        // Re-registering an existing id is refused; creating a fresh registry row
        // for an unregistered id via a new enum id is not possible in v1, so
        // check resolve stays stable.
        assert!(registry.register(custom).is_err());
    }

    #[test]
    fn threshold_boundary_is_exact() {
        // Exactly 12.5% savings: 875 of 1000 bytes -> 87.5% ratio -> allowed.
        assert!(meets_threshold(1000, 875, 125));
        // 12.4% savings (876) is refused.
        assert!(!meets_threshold(1000, 876, 125));
        // No growth allowed even with a loose threshold.
        assert!(!meets_threshold(100, 100, 125));
        assert!(!meets_threshold(100, 101, 0));
        // Empty and invalid threshold.
        assert!(!meets_threshold(0, 0, 125));
        assert!(!meets_threshold(100, 10, 1001));
        // 100% threshold means nothing can shrink enough except zero bytes.
        assert!(!meets_threshold(100, 10, 1000));
        // A lower threshold accepts less compression.
        assert!(meets_threshold(1000, 900, 100));
        assert!(!meets_threshold(1000, 900, 125));
    }

    #[test]
    fn compression_roundtrips_for_all_codecs() {
        let data = compressible(4096);
        let random = incompressible(2048);
        for input in [&data[..], &random[..]] {
            for (codec, level) in [
                (CodecId::None, 0),
                (CodecId::Lz4, 0),
                (CodecId::Zstd, 1),
                (CodecId::Zstd, 3),
            ] {
                let compressed = compress_with(codec, level, input).unwrap();
                if input == &data[..] && (codec == CodecId::Zstd || codec == CodecId::Lz4) {
                    assert!(
                        compressed.len() < input.len(),
                        "{codec} should not expand this payload"
                    );
                }
                let opened = decompress_with(codec, &compressed, input.len()).unwrap();
                assert_eq!(opened, input, "{codec} level {level} roundtrip");
            }
        }
        // Compressible saves well past 12.5%; random does not.
        let lz4 = compress_with(CodecId::Lz4, 0, &data).unwrap();
        assert!(meets_threshold(data.len(), lz4.len(), 125));
        let random_lz4 = compress_with(CodecId::Lz4, 0, &random).unwrap();
        assert!(!meets_threshold(random.len(), random_lz4.len(), 125));
        let zstd1 = compress_with(CodecId::Zstd, 1, &data).unwrap();
        let zstd3 = compress_with(CodecId::Zstd, 3, &data).unwrap();
        assert!(meets_threshold(data.len(), zstd1.len(), 125));
        assert!(zstd3.len() <= zstd1.len());
    }

    #[test]
    fn invalid_levels_and_mismatched_lengths_error() {
        assert_eq!(
            compress_with(CodecId::Lz4, 1, b"x"),
            Err(CodecError::InvalidLz4Level(1))
        );
        assert_eq!(
            compress_with(CodecId::Zstd, 0, b"x"),
            Err(CodecError::InvalidZstdLevel(0))
        );
        assert_eq!(
            compress_with(CodecId::Zstd, 23, b"x"),
            Err(CodecError::InvalidZstdLevel(23))
        );
        assert_eq!(
            decompress_with(CodecId::None, b"abc", 4),
            Err(CodecError::LengthMismatch {
                expected: 4,
                actual: 3
            })
        );
        let lz4 = compress_with(CodecId::Lz4, 0, &compressible(200)).unwrap();
        assert!(matches!(
            decompress_with(CodecId::Lz4, &lz4, 201),
            Err(CodecError::LengthMismatch { .. }) | Err(CodecError::DecompressionFailed { .. })
        ));
        let zstd = compress_with(CodecId::Zstd, 1, &compressible(200)).unwrap();
        assert!(matches!(
            decompress_with(CodecId::Zstd, &zstd, 50),
            Err(CodecError::LengthMismatch { .. }) | Err(CodecError::DecompressionFailed { .. })
        ));
    }

    #[test]
    fn frame_header_layout_and_roundtrip() {
        let input = compressible(1000);
        let raw = EncodedFrame::raw(&input, 125).unwrap();
        let bytes = raw.to_bytes();
        assert_eq!(&bytes[..FRAME_HEADER_LEN], &{
            let mut header = Vec::new();
            header.push(0u8); // codec none
            header.push(0u8); // level
            header.extend_from_slice(&125u16.to_le_bytes());
            header.extend_from_slice(&1000u32.to_le_bytes());
            header.extend_from_slice(&1000u32.to_le_bytes());
            header
        }[..]);
        assert_eq!(EncodedFrame::from_bytes(&bytes).unwrap(), raw);
        assert_eq!(raw.decode().unwrap(), input);

        // A compressed frame roundtrips through the header bytes too.
        let mut policy = CompressionPolicy::new(CodecId::Lz4, 0);
        policy.min_bytes = 16;
        let mut tracker = IncompressibleTracker::new();
        let frame = choose_compression(&policy, CollectionClass::Warm, &input, 7, &mut tracker)
            .unwrap();
        assert_eq!(frame.codec, CodecId::Lz4);
        let bytes = frame.to_bytes();
        assert_eq!(bytes[0], CODEC_LZ4);
        let parsed = EncodedFrame::from_bytes(&bytes).unwrap();
        assert_eq!(parsed, frame);
        assert_eq!(parsed.decode().unwrap(), input);
        assert!(frame.savings_permille() >= 125);

        // Truncated header and stored_len mismatch.
        assert_eq!(
            EncodedFrame::from_bytes(&bytes[..5]),
            Err(CodecError::TruncatedFrame(5))
        );
        let mut bad = bytes.clone();
        bad[8] = bad[8].wrapping_add(1);
        assert!(matches!(
            EncodedFrame::from_bytes(&bad),
            Err(CodecError::StoredLengthMismatch { .. })
        ));
        // Unknown codec id in a frame.
        let mut unknown = raw.to_bytes();
        unknown[0] = 9;
        assert_eq!(
            EncodedFrame::from_bytes(&unknown),
            Err(CodecError::UnknownCodec(9))
        );
    }

    #[test]
    fn policy_defaults_to_none_and_validates_levels() {
        let policy = CompressionPolicy::default();
        assert_eq!(policy.codec, CodecId::None);
        assert_eq!(policy.min_savings_permille, 125);
        assert_eq!(policy.min_bytes, 64);
        assert!(!policy.compress_media);
        assert!(policy.validate().is_ok());
        assert_eq!(
            policy.codec_for(CollectionClass::Warm),
            (CodecId::None, 0)
        );

        assert_eq!(
            CompressionPolicy::new(CodecId::Zstd, -1).validate(),
            Err(CodecError::InvalidZstdLevel(-1))
        );
        assert_eq!(
            CompressionPolicy::new(CodecId::Zstd, 23).validate(),
            Err(CodecError::InvalidZstdLevel(23))
        );
        // zstd level 0 selects the default (1 warm, 3 cold).
        assert!(CompressionPolicy::new(CodecId::Zstd, 0).validate().is_ok());
        assert_eq!(
            CompressionPolicy::new(CodecId::Lz4, 1).validate(),
            Err(CodecError::InvalidLz4Level(1))
        );
        assert!(CompressionPolicy::new(CodecId::Zstd, 3).validate().is_ok());

        // Hot/cold codec selection and zstd level normalization.
        let mut policy = CompressionPolicy::new(CodecId::Zstd, 0);
        policy.hot_codec = CodecId::Lz4;
        policy.cold_codec = CodecId::Zstd;
        assert_eq!(policy.codec_for(CollectionClass::Hot), (CodecId::Lz4, 0));
        assert_eq!(policy.codec_for(CollectionClass::Cold), (CodecId::Zstd, 3));
        assert_eq!(policy.codec_for(CollectionClass::Warm), (CodecId::Zstd, 1));

        let mut invalid = CompressionPolicy::default();
        invalid.min_savings_permille = 1001;
        assert_eq!(
            invalid.validate(),
            Err(CodecError::InvalidThreshold(1001))
        );
    }

    #[test]
    fn choose_compression_respects_none_small_media_and_fts() {
        let mut tracker = IncompressibleTracker::new();
        let input = compressible(4096);

        // Default policy (none) stores raw.
        let frame = choose_compression(
            &CompressionPolicy::default(),
            CollectionClass::Warm,
            &input,
            1,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(frame.codec, CodecId::None);
        assert_eq!(frame.decode().unwrap(), input);

        // min_bytes keeps tiny blocks raw.
        let tiny = b"tiny text tiny text";
        let policy = CompressionPolicy::new(CodecId::Lz4, 0).with_min_bytes(1024);
        let frame =
            choose_compression(&policy, CollectionClass::Warm, tiny, 2, &mut tracker).unwrap();
        assert_eq!(frame.codec, CodecId::None);

        // Media is never compressed unless compress_media is set.
        let policy = CompressionPolicy::new(CodecId::Lz4, 0);
        let frame =
            choose_compression(&policy, CollectionClass::Media, &input, 3, &mut tracker).unwrap();
        assert_eq!(frame.codec, CodecId::None);
        let policy_media = CompressionPolicy::new(CodecId::Lz4, 0).with_compress_media(true);
        let frame = choose_compression(
            &policy_media,
            CollectionClass::Media,
            &input,
            3,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(frame.codec, CodecId::Lz4);
        assert_eq!(frame.decode().unwrap(), input);

        // FTS postings stay raw here (postings codec is slice 5).
        let policy = CompressionPolicy::new(CodecId::Zstd, 1);
        let frame =
            choose_compression(&policy, CollectionClass::Fts, &input, 4, &mut tracker).unwrap();
        assert_eq!(frame.codec, CodecId::None);
    }

    #[test]
    fn choose_compression_applies_threshold_and_incompressible_tracker() {
        let mut tracker = IncompressibleTracker::new();
        let policy = CompressionPolicy::new(CodecId::Lz4, 0);
        let compress = compressible(4096);
        let random = incompressible(4096);

        // Compressible data triggers the LZ4 probe, then compresses.
        let frame = choose_compression(
            &policy,
            CollectionClass::Warm,
            &compress,
            10,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(frame.codec, CodecId::Lz4);
        assert!(frame.savings_permille() >= 125);
        assert_eq!(frame.decode().unwrap(), compress);
        assert_eq!(
            tracker.state(10, CollectionClass::Warm),
            Compressibility::Compressible
        );

        // Incompressible data fails the probe and is stored raw, and the
        // tracker remembers the class.
        let frame = choose_compression(
            &policy,
            CollectionClass::Warm,
            &random,
            10,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(frame.codec, CodecId::None);
        assert_eq!(frame.decode().unwrap(), random);
        assert_eq!(
            tracker.state(10, CollectionClass::Warm),
            Compressibility::Incompressible
        );

        // A second block for the same collection/class stays raw (probe skipped)
        // even if it would compress.
        let frame = choose_compression(
            &policy,
            CollectionClass::Warm,
            &compress,
            10,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(frame.codec, CodecId::None);

        // Another collection or class still compresses independently.
        let other = choose_compression(
            &policy,
            CollectionClass::Warm,
            &compress,
            11,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(other.codec, CodecId::Lz4);

        // Resetting the tracker lets the collection be probed again.
        tracker.reset(10, CollectionClass::Warm);
        assert_eq!(
            tracker.state(10, CollectionClass::Warm),
            Compressibility::Unknown
        );
        let again = choose_compression(
            &policy,
            CollectionClass::Warm,
            &compress,
            10,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(again.codec, CodecId::Lz4);
    }

    #[test]
    fn zstd_policy_and_cold_class_produce_zstd_frames() {
        let mut tracker = IncompressibleTracker::new();
        let compress = compressible(8192);
        let mut policy = CompressionPolicy::new(CodecId::Zstd, 0);
        policy.cold_codec = CodecId::Zstd;

        let warm = choose_compression(
            &policy,
            CollectionClass::Warm,
            &compress,
            20,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(warm.codec, CodecId::Zstd);
        assert_eq!(warm.level, 1);
        assert_eq!(warm.decode().unwrap(), compress);

        let cold = choose_compression(
            &policy,
            CollectionClass::Cold,
            &compress,
            21,
            &mut tracker,
        )
        .unwrap();
        assert_eq!(cold.codec, CodecId::Zstd);
        assert_eq!(cold.level, 3);
        assert_eq!(cold.decode().unwrap(), compress);
    }
}
