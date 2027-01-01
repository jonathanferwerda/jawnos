//! jawnql-storage: the durable encrypted store composing page, WAL, codec and
//! crypto boundaries.
//!
//! Implements the storage core of `docs/jawnql-format.md`: the 120-byte boot
//! envelope and dual superblock slots (§3.1), encrypted 8 KiB page frames with
//! the compressed page payload (§3.2/§5), the encrypted redo WAL and crash
//! recovery (§8), per-file random DEKs wrapped under K_house (§6), online
//! K_house rekey, `check`, `compact`, `backup` and `restore` (§10.4).
//!
//! The store owns the file, its WAL file, the page cache and the keys. Tests
//! and single-process tools (slice 1) embed it directly; slice 6 adds the
//! `jawnqld` service on top of the same API.

#![forbid(unsafe_code)]

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, VecDeque};
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use jawnql_codec::{
    choose_compression, CodecError, CodecId, CollectionClass, CompressionPolicy,
    EncodedFrame, IncompressibleTracker,
};
use jawnql_crypto::{
    open as crypto_open, page_aad as crypto_page_aad, random_nonce, seal as crypto_seal,
    superblock_aad, unwrap_dek, wal_record_aad, wrap_dek, CipherSuite, CryptoError, FileDek,
    FileUuid, HouseKey, KeyEpoch, KHouse, WrappedDek,
};
use jawnql_page::{
    check_type_match, decode_frame, decode_payload, encode_frame, validate_page_size, PageError,
    PayloadHeader, PAYLOAD_HEADER_LEN,
};
use jawnql_wal::{
    decode_frame as wal_decode_frame, decode_payload as wal_decode_payload,
    encode_frame as wal_encode_frame, encode_payload as wal_encode_payload, plan_recovery,
    DecodedRecord, RecordPayload, RecordType, WalError, WAL_MAGIC, WAL_VERSION,
};

pub mod btree;
pub mod catalog;
pub mod docstore;
pub mod row;
pub mod segment;
pub mod table;
pub mod xattrs;
pub use jawnql_page::PageType;
pub use segment::PlacedSegment;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-storage";
/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Superblock boot envelope magic (§3.1).
pub const DB_MAGIC: &[u8; 8] = b"JAWNQLDB";
/// Format version written in the boot envelope.
pub const FORMAT_VERSION: u16 = 1;
/// KDF id for HKDF-SHA256.
pub const KDF_ID_HKDF_SHA256: u8 = 1;
/// Length of the clear boot envelope prefix.
pub const BOOT_ENVELOPE_LEN: usize = 120;
/// Length of the clear WAL file header (own envelope, §8.1).
pub const WAL_HEADER_LEN: usize = 96;
/// Reserved bytes at the end of the boot envelope.
const BOOT_RESERVED_LEN: usize = 2;

/// Overhead around a page payload inside one page frame when stored raw:
/// 16-byte frame header, 12-byte codec frame header and the 16-byte AEAD tag.
const FRAME_OVERHEAD: usize = FRAME_HEADER_LEN_DEF + jawnql_crypto::TAG_LEN + 12;
const FRAME_HEADER_LEN_DEF: usize = 16;

/// Largest page payload that fits one page frame uncompressed; callers build
/// payloads of at most this size for the store's page size.
pub fn max_payload_size(page_size: usize) -> usize {
    page_size.saturating_sub(FRAME_OVERHEAD)
}

/// A storage failure with a stable §10.3 code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StorageError {
    pub code: &'static str,
    pub message: String,
}

impl StorageError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }

    pub fn format(message: impl Into<String>) -> Self {
        Self::new("FORMAT", message)
    }

    pub fn corrupt(message: impl Into<String>) -> Self {
        Self::new("PAGE_CORRUPT", message)
    }
}

impl fmt::Display for StorageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for StorageError {}

impl From<std::io::Error> for StorageError {
    fn from(err: std::io::Error) -> Self {
        Self::format(format!("io error: {err}"))
    }
}

impl From<PageError> for StorageError {
    fn from(err: PageError) -> Self {
        Self::new(err.code, err.message)
    }
}

impl From<WalError> for StorageError {
    fn from(err: WalError) -> Self {
        Self::new(err.code, err.message)
    }
}

fn map_crypto(err: CryptoError) -> StorageError {
    match err {
        CryptoError::AadMismatch => StorageError::new("KEY_WRONG", err.to_string()),
        CryptoError::UnknownCipherSuite(_) => {
            StorageError::new("FORMAT_UNSUPPORTED", err.to_string())
        }
        other => StorageError::format(other.to_string()),
    }
}

fn map_codec(err: CodecError) -> StorageError {
    StorageError::format(err.to_string())
}

/// Default page-cache capacity in bytes (overridden by the adaptive policy in
/// the daemon loop).
pub const DEFAULT_CACHE_LIMIT_BYTES: usize = 64 * 1024 * 1024;

/// Store options for a new database file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StoreOptions {
    pub page_size: usize,
    pub cipher_suite: u8,
    pub codec_id: u8,
    /// Page-cache capacity in bytes (0 means unbounded; the daemon resizes it
    /// from the adaptive policy).
    pub cache_limit_bytes: usize,
}

impl Default for StoreOptions {
    fn default() -> Self {
        Self {
            page_size: jawnql_page::DEFAULT_PAGE_SIZE,
            cipher_suite: 1,
            codec_id: 0,
            cache_limit_bytes: DEFAULT_CACHE_LIMIT_BYTES,
        }
    }
}

/// Live page-cache counters and capacity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CacheStats {
    /// Configured cache limit in bytes (0 = unbounded).
    pub limit_bytes: usize,
    /// Bytes held by dirty (committed, not yet checkpointed) and clean pages.
    pub used_bytes: usize,
    /// Bytes held by dirty pages that must stay until the next checkpoint.
    pub dirty_bytes: usize,
    /// Total cached pages (dirty + clean).
    pub pages: u64,
    /// Dirty pages awaiting checkpoint.
    pub dirty_pages: u64,
    /// Cache hits (dirty or clean).
    pub hits: u64,
    /// Cache misses that read the file.
    pub misses: u64,
    /// Clean pages evicted by the LRU limit.
    pub evictions: u64,
    /// Commits that triggered a checkpoint because dirty pages exceeded the limit.
    pub over_cap_checkpoints: u64,
}

impl StoreOptions {
    fn validate(&self) -> Result<(), StorageError> {
        validate_page_size(self.page_size)?;
        CipherSuite::from_id(self.cipher_suite)
            .map_err(|e| StorageError::new("FORMAT_UNSUPPORTED", e.to_string()))?;
        CodecId::from_u8(self.codec_id)
            .map_err(|e| StorageError::new("FORMAT_UNSUPPORTED", e.to_string()))?;
        Ok(())
    }

    fn policy(&self) -> Result<CompressionPolicy, StorageError> {
        let codec = CodecId::from_u8(self.codec_id)
            .map_err(|e| StorageError::new("FORMAT_UNSUPPORTED", e.to_string()))?;
        let level = if codec == CodecId::Zstd { 1 } else { 0 };
        let mut policy = CompressionPolicy::new(codec, level);
        policy.min_bytes = 256;
        Ok(policy)
    }
}

/// The encrypted superblock body (§3.1).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Superblock {
    pub page_size: u32,
    pub catalog_root_page: u64,
    pub catalog_root_level: u16,
    pub page_count: u64,
    pub freelist_head_page: u64,
    pub freelist_page_count: u64,
    pub checkpoint_lsn: u64,
    pub last_commit_seq: u64,
    pub schema_version: u32,
    pub feature_flags: u64,
    pub codec_registry: Vec<u8>,
    pub collection_policies: Vec<u8>,
    pub change_feed_cursor: u64,
    pub oldest_snapshot_seq: u64,
    pub created_wall_ms: u64,
}

impl Superblock {
    fn copy_metadata_from(&mut self, other: &Superblock) {
        self.catalog_root_page = other.catalog_root_page;
        self.catalog_root_level = other.catalog_root_level;
        self.schema_version = other.schema_version;
        self.feature_flags = other.feature_flags;
        self.codec_registry = other.codec_registry.clone();
        self.collection_policies = other.collection_policies.clone();
        self.change_feed_cursor = other.change_feed_cursor;
        self.oldest_snapshot_seq = other.oldest_snapshot_seq;
        self.created_wall_ms = other.created_wall_ms;
    }
}

const SB_TAG_PAGE_SIZE: u8 = 1;
const SB_TAG_CATALOG_ROOT_PAGE: u8 = 2;
const SB_TAG_CATALOG_ROOT_LEVEL: u8 = 3;
const SB_TAG_PAGE_COUNT: u8 = 4;
const SB_TAG_FREELIST_HEAD: u8 = 5;
const SB_TAG_FREELIST_COUNT: u8 = 6;
const SB_TAG_CHECKPOINT_LSN: u8 = 7;
const SB_TAG_LAST_COMMIT_SEQ: u8 = 8;
const SB_TAG_SCHEMA_VERSION: u8 = 9;
const SB_TAG_FEATURE_FLAGS: u8 = 10;
const SB_TAG_CODEC_REGISTRY: u8 = 11;
const SB_TAG_COLLECTION_POLICIES: u8 = 12;
const SB_TAG_CHANGE_FEED_CURSOR: u8 = 13;
const SB_TAG_OLDEST_SNAPSHOT_SEQ: u8 = 14;
const SB_TAG_CREATED_WALL_MS: u8 = 15;

fn put_varint(out: &mut Vec<u8>, mut value: u64) {
    loop {
        let mut byte = (value & 0x7f) as u8;
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            break;
        }
    }
}

fn get_varint(buf: &[u8], at: &mut usize) -> Result<u64, StorageError> {
    let mut value = 0u64;
    let mut shift = 0u32;
    loop {
        if *at >= buf.len() {
            return Err(StorageError::new("SUPERBLOCK_CORRUPT", "truncated varint"));
        }
        let byte = buf[*at];
        *at += 1;
        value |= ((byte & 0x7f) as u64) << shift;
        if byte & 0x80 == 0 {
            return Ok(value);
        }
        shift += 7;
        if shift > 63 {
            return Err(StorageError::new("SUPERBLOCK_CORRUPT", "varint overflow"));
        }
    }
}

fn put_sb_tlv(out: &mut Vec<u8>, tag: u8, value: &[u8]) {
    out.push(tag);
    put_varint(out, value.len() as u64);
    out.extend_from_slice(value);
}

fn encode_superblock(sb: &Superblock) -> Vec<u8> {
    let mut out = Vec::new();
    put_sb_tlv(&mut out, SB_TAG_PAGE_SIZE, &sb.page_size.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_CATALOG_ROOT_PAGE, &sb.catalog_root_page.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_CATALOG_ROOT_LEVEL, &sb.catalog_root_level.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_PAGE_COUNT, &sb.page_count.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_FREELIST_HEAD, &sb.freelist_head_page.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_FREELIST_COUNT, &sb.freelist_page_count.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_CHECKPOINT_LSN, &sb.checkpoint_lsn.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_LAST_COMMIT_SEQ, &sb.last_commit_seq.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_SCHEMA_VERSION, &sb.schema_version.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_FEATURE_FLAGS, &sb.feature_flags.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_CODEC_REGISTRY, &sb.codec_registry);
    put_sb_tlv(&mut out, SB_TAG_COLLECTION_POLICIES, &sb.collection_policies);
    put_sb_tlv(&mut out, SB_TAG_CHANGE_FEED_CURSOR, &sb.change_feed_cursor.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_OLDEST_SNAPSHOT_SEQ, &sb.oldest_snapshot_seq.to_le_bytes());
    put_sb_tlv(&mut out, SB_TAG_CREATED_WALL_MS, &sb.created_wall_ms.to_le_bytes());
    out
}

fn take_u64(tag: u8, val: &[u8]) -> Result<u64, StorageError> {
    val.try_into().map(u64::from_le_bytes).map_err(|_| {
        StorageError::new("SUPERBLOCK_CORRUPT", format!("superblock tag {tag} wants 8 bytes"))
    })
}

fn take_u32(tag: u8, val: &[u8]) -> Result<u32, StorageError> {
    val.try_into().map(u32::from_le_bytes).map_err(|_| {
        StorageError::new("SUPERBLOCK_CORRUPT", format!("superblock tag {tag} wants 4 bytes"))
    })
}

fn take_u16(tag: u8, val: &[u8]) -> Result<u16, StorageError> {
    val.try_into().map(u16::from_le_bytes).map_err(|_| {
        StorageError::new("SUPERBLOCK_CORRUPT", format!("superblock tag {tag} wants 2 bytes"))
    })
}

fn decode_superblock(buf: &[u8]) -> Result<Superblock, StorageError> {
    let mut sb = Superblock {
        page_size: 0,
        catalog_root_page: 0,
        catalog_root_level: 0,
        page_count: 0,
        freelist_head_page: 0,
        freelist_page_count: 0,
        checkpoint_lsn: 0,
        last_commit_seq: 0,
        schema_version: 0,
        feature_flags: 0,
        codec_registry: Vec::new(),
        collection_policies: Vec::new(),
        change_feed_cursor: 0,
        oldest_snapshot_seq: 0,
        created_wall_ms: 0,
    };
    let mut at = 0usize;
    let mut last_tag = 0u8;
    let mut seen_page_size = false;
    while at < buf.len() {
        let tag = buf[at];
        at += 1;
        if tag <= last_tag {
            return Err(StorageError::new(
                "SUPERBLOCK_CORRUPT",
                format!("superblock tag {tag} not in ascending order"),
            ));
        }
        last_tag = tag;
        let len = get_varint(buf, &mut at)? as usize;
        if at + len > buf.len() {
            return Err(StorageError::new("SUPERBLOCK_CORRUPT", "superblock TLV truncated"));
        }
        let val = &buf[at..at + len];
        at += len;
        match tag {
            SB_TAG_PAGE_SIZE => {
                sb.page_size = take_u32(tag, val)?;
                seen_page_size = true;
            }
            SB_TAG_CATALOG_ROOT_PAGE => sb.catalog_root_page = take_u64(tag, val)?,
            SB_TAG_CATALOG_ROOT_LEVEL => sb.catalog_root_level = take_u16(tag, val)?,
            SB_TAG_PAGE_COUNT => sb.page_count = take_u64(tag, val)?,
            SB_TAG_FREELIST_HEAD => sb.freelist_head_page = take_u64(tag, val)?,
            SB_TAG_FREELIST_COUNT => sb.freelist_page_count = take_u64(tag, val)?,
            SB_TAG_CHECKPOINT_LSN => sb.checkpoint_lsn = take_u64(tag, val)?,
            SB_TAG_LAST_COMMIT_SEQ => sb.last_commit_seq = take_u64(tag, val)?,
            SB_TAG_SCHEMA_VERSION => sb.schema_version = take_u32(tag, val)?,
            SB_TAG_FEATURE_FLAGS => sb.feature_flags = take_u64(tag, val)?,
            SB_TAG_CODEC_REGISTRY => sb.codec_registry = val.to_vec(),
            SB_TAG_COLLECTION_POLICIES => sb.collection_policies = val.to_vec(),
            SB_TAG_CHANGE_FEED_CURSOR => sb.change_feed_cursor = take_u64(tag, val)?,
            SB_TAG_OLDEST_SNAPSHOT_SEQ => sb.oldest_snapshot_seq = take_u64(tag, val)?,
            SB_TAG_CREATED_WALL_MS => sb.created_wall_ms = take_u64(tag, val)?,
            other => {
                return Err(StorageError::new(
                    "SUPERBLOCK_CORRUPT",
                    format!("unknown superblock tag {other}"),
                ))
            }
        }
    }
    if !seen_page_size || sb.page_size == 0 {
        return Err(StorageError::new("SUPERBLOCK_CORRUPT", "superblock without page_size"));
    }
    Ok(sb)
}

/// The clear boot envelope prefix of a superblock slot (§3.1).
#[derive(Debug, Clone)]
struct BootEnvelope {
    cipher_suite: CipherSuite,
    kdf_id: u8,
    page_size: u32,
    file_uuid: FileUuid,
    key_epoch: KeyEpoch,
    generation: u64,
    wrapped_dek: WrappedDek,
    sb_nonce: [u8; jawnql_crypto::NONCE_LEN],
    sb_stored_len: u16,
}

impl BootEnvelope {
    fn encode(&self) -> [u8; BOOT_ENVELOPE_LEN] {
        let mut out = [0u8; BOOT_ENVELOPE_LEN];
        out[0..8].copy_from_slice(DB_MAGIC);
        out[8..10].copy_from_slice(&FORMAT_VERSION.to_le_bytes());
        out[10] = self.cipher_suite.id();
        out[11] = self.kdf_id;
        out[12..16].copy_from_slice(&self.page_size.to_le_bytes());
        out[16..32].copy_from_slice(self.file_uuid.as_bytes());
        out[32..36].copy_from_slice(&self.key_epoch.0.to_le_bytes());
        out[36..44].copy_from_slice(&self.generation.to_le_bytes());
        let wrapped = self.wrapped_dek.to_bytes();
        out[44..56].copy_from_slice(&wrapped[0..12]);
        out[56..104].copy_from_slice(&wrapped[12..60]);
        out[104..116].copy_from_slice(&self.sb_nonce);
        out[116..118].copy_from_slice(&self.sb_stored_len.to_le_bytes());
        out[118..118 + BOOT_RESERVED_LEN].copy_from_slice(&[0u8; BOOT_RESERVED_LEN]);
        out
    }

    fn decode(page: &[u8]) -> Result<Self, StorageError> {
        if page.len() < BOOT_ENVELOPE_LEN {
            return Err(StorageError::new("SUPERBLOCK_CORRUPT", "boot envelope truncated"));
        }
        if &page[0..8] != DB_MAGIC {
            return Err(StorageError::new("SUPERBLOCK_CORRUPT", "bad boot magic"));
        }
        let version = u16::from_le_bytes([page[8], page[9]]);
        if version != FORMAT_VERSION {
            return Err(StorageError::new(
                "FORMAT_UNSUPPORTED",
                format!("boot format version {version}"),
            ));
        }
        let cipher_suite = CipherSuite::from_id(page[10])
            .map_err(|e| StorageError::new("FORMAT_UNSUPPORTED", e.to_string()))?;
        let kdf_id = page[11];
        if kdf_id != KDF_ID_HKDF_SHA256 {
            return Err(StorageError::new(
                "FORMAT_UNSUPPORTED",
                format!("unknown KDF id {kdf_id}"),
            ));
        }
        let page_size = u32::from_le_bytes([page[12], page[13], page[14], page[15]]);
        validate_page_size(page_size as usize)?;
        let mut uuid = [0u8; 16];
        uuid.copy_from_slice(&page[16..32]);
        let file_uuid = FileUuid::from_bytes(uuid);
        let key_epoch = KeyEpoch(u32::from_le_bytes([page[32], page[33], page[34], page[35]]));
        let generation = u64::from_le_bytes(page[36..44].try_into().unwrap());
        let mut wrapped_bytes = [0u8; jawnql_crypto::WRAPPED_DEK_LEN];
        wrapped_bytes[0..12].copy_from_slice(&page[44..56]);
        wrapped_bytes[12..60].copy_from_slice(&page[56..104]);
        let wrapped_dek =
            WrappedDek::from_bytes(&wrapped_bytes).map_err(|e| StorageError::format(e.to_string()))?;
        let mut sb_nonce = [0u8; jawnql_crypto::NONCE_LEN];
        sb_nonce.copy_from_slice(&page[104..116]);
        let sb_stored_len = u16::from_le_bytes([page[116], page[117]]);
        if page[118..120] != [0u8; BOOT_RESERVED_LEN] {
            return Err(StorageError::new("SUPERBLOCK_CORRUPT", "boot reserved bytes set"));
        }
        Ok(Self {
            cipher_suite,
            kdf_id,
            page_size,
            file_uuid,
            key_epoch,
            generation,
            wrapped_dek,
            sb_nonce,
            sb_stored_len,
        })
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn wal_path_for(db: &Path) -> PathBuf {
    let mut s = db.as_os_str().to_os_string();
    s.push(".jwal");
    PathBuf::from(s)
}

/// A committed page held in memory until the next checkpoint.
#[derive(Debug, Clone)]
struct PendingPage {
    page_type: PageType,
    payload: Vec<u8>,
    lsn: u64,
}

/// The embedded encrypted store.
pub struct Store {
    path: PathBuf,
    wal_path: PathBuf,
    options: StoreOptions,
    suite: CipherSuite,
    file_uuid: FileUuid,
    dek: FileDek,
    wrapped_dek: WrappedDek,
    key_epoch: KeyEpoch,
    wal_uuid: FileUuid,
    wal_dek: FileDek,
    wal_wrapped_dek: WrappedDek,
    house_key: HouseKey,
    superblock: Superblock,
    generation: u64,
    wal_lsn: u64,
    pending_page_count: u64,
    /// Released segment pages available for reuse (durable mirror: the
    /// superblock `freelist_head_page` segment, rewritten at checkpoint).
    free_pages: Vec<u64>,
    staged: BTreeMap<u64, PendingPage>,
    cache: BTreeMap<u64, PendingPage>,
    cache_limit_bytes: Cell<usize>,
    cache_hits: Cell<u64>,
    cache_misses: Cell<u64>,
    cache_evictions: Cell<u64>,
    cache_over_cap_checkpoints: Cell<u64>,
    read_cache: RefCell<BTreeMap<u64, (PageType, Vec<u8>)>>,
    read_order: RefCell<VecDeque<u64>>,
    read_used_bytes: Cell<usize>,
    policy: CompressionPolicy,
    tracker: IncompressibleTracker,
    file: File,
    #[cfg(test)]
    crash_at: Option<CrashPoint>,
}

/// Test-only crash-injection points over the storage write path. Set through
/// the `crash_at` field in the crate's unit tests; production builds do not
/// carry the field or the branches below it.
#[cfg(test)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CrashPoint {
    BeforeWalWrite,
    AfterWalBytes(usize),
    AfterCheckpointPages,
    TornSuperblockSlot,
    AfterSuperblockBeforeWalTruncate,
}

/// Result of a committed transaction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CommitInfo {
    pub lsn: u64,
    pub commit_seq: u64,
    pub generation: u64,
}

/// Result of a checkpoint.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CheckpointInfo {
    pub lsn: u64,
    pub page_count: u64,
    pub generation: u64,
    pub wal_recycled: bool,
}

/// First failing check item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CheckFailure {
    pub code: &'static str,
    pub page: Option<u64>,
    pub message: String,
}

/// Result of `check`/`verify`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CheckReport {
    pub ok: bool,
    pub quick: bool,
    pub pages_checked: u64,
    pub superblock_generation: u64,
    pub first_failure: Option<CheckFailure>,
}

/// Result of `compact`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CompactReport {
    pub pages_before: u64,
    pub pages_after: u64,
    pub bytes_reclaimed: u64,
}

/// Result of `backup`.
#[derive(Debug, PartialEq, Eq)]
pub struct BackupReport {
    pub path: PathBuf,
    pub pages: u64,
    pub bytes: u64,
    pub snapshot_seq: u64,
}

/// Result of `restore`.
#[derive(Debug, PartialEq, Eq)]
pub struct RestoreReport {
    pub path: PathBuf,
    pub pages: u64,
    pub bytes: u64,
    pub verified: bool,
}

fn write_wal_header(
    wal_path: &Path,
    suite: CipherSuite,
    wal_uuid: &FileUuid,
    key_epoch: KeyEpoch,
    wrapped: &WrappedDek,
) -> Result<(), StorageError> {
    let mut header = vec![0u8; WAL_HEADER_LEN];
    header[0..8].copy_from_slice(WAL_MAGIC);
    header[8..10].copy_from_slice(&WAL_VERSION.to_le_bytes());
    header[10] = suite.id();
    header[11] = KDF_ID_HKDF_SHA256;
    header[12..28].copy_from_slice(wal_uuid.as_bytes());
    header[28..32].copy_from_slice(&key_epoch.0.to_le_bytes());
    let wrapped_bytes = wrapped.to_bytes();
    header[32..44].copy_from_slice(&wrapped_bytes[0..12]);
    header[44..92].copy_from_slice(&wrapped_bytes[12..60]);
    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(wal_path)?;
    file.write_all(&header)?;
    file.sync_data()?;
    Ok(())
}

struct WalHeader {
    suite: CipherSuite,
    wal_uuid: FileUuid,
    key_epoch: KeyEpoch,
    wrapped_dek: WrappedDek,
}

fn read_wal_header(wal_path: &Path) -> Result<WalHeader, StorageError> {
    let mut file = File::open(wal_path)?;
    let mut header = [0u8; WAL_HEADER_LEN];
    if file.read_exact(&mut header).is_err() {
        return Err(StorageError::new("WAL_CORRUPT", "WAL header truncated"));
    }
    if &header[0..8] != WAL_MAGIC {
        return Err(StorageError::new("WAL_CORRUPT", "bad WAL magic"));
    }
    let version = u16::from_le_bytes([header[8], header[9]]);
    if version != WAL_VERSION {
        return Err(StorageError::new(
            "FORMAT_UNSUPPORTED",
            format!("WAL format version {version}"),
        ));
    }
    let suite = CipherSuite::from_id(header[10])
        .map_err(|e| StorageError::new("FORMAT_UNSUPPORTED", e.to_string()))?;
    if header[11] != KDF_ID_HKDF_SHA256 {
        return Err(StorageError::new("FORMAT_UNSUPPORTED", "unknown WAL KDF id"));
    }
    let mut uuid = [0u8; 16];
    uuid.copy_from_slice(&header[12..28]);
    let key_epoch = KeyEpoch(u32::from_le_bytes([header[28], header[29], header[30], header[31]]));
    let mut wrapped_bytes = [0u8; jawnql_crypto::WRAPPED_DEK_LEN];
    wrapped_bytes[0..12].copy_from_slice(&header[32..44]);
    wrapped_bytes[12..60].copy_from_slice(&header[44..92]);
    if header[92..96] != [0u8; 4] {
        return Err(StorageError::new("WAL_CORRUPT", "WAL reserved bytes set"));
    }
    let wrapped_dek =
        WrappedDek::from_bytes(&wrapped_bytes).map_err(|e| StorageError::format(e.to_string()))?;
    Ok(WalHeader { suite, wal_uuid: FileUuid::from_bytes(uuid), key_epoch, wrapped_dek })
}

fn patch_page_lsn(payload: &mut [u8], lsn: u64, generation: u64) {
    if payload.len() < PAYLOAD_HEADER_LEN {
        return;
    }
    if let Ok(mut header) = PayloadHeader::decode(payload) {
        header.page_lsn = lsn;
        header.page_generation = generation;
        payload[..PAYLOAD_HEADER_LEN].copy_from_slice(&header.encode());
    }
}

#[allow(clippy::too_many_arguments)]
fn write_page_frame(
    file: &mut File,
    suite: CipherSuite,
    file_uuid: &FileUuid,
    dek: &FileDek,
    page_size: usize,
    page_number: u64,
    page_type: PageType,
    payload: &[u8],
    policy: &CompressionPolicy,
    tracker: &mut IncompressibleTracker,
) -> Result<(), StorageError> {
    let encoded = choose_compression(policy, CollectionClass::Warm, payload, 0, tracker)
        .map_err(map_codec)?;
    let plaintext = encoded.to_bytes();
    let nonce = random_nonce().map_err(map_crypto)?;
    let aad = crypto_page_aad(file_uuid, page_number, page_type.id());
    let ciphertext =
        crypto_seal(suite, dek.as_bytes(), &nonce, &plaintext, &aad).map_err(map_crypto)?;
    let frame = encode_frame(page_size, nonce, page_type, 0, &ciphertext)?;
    file.seek(SeekFrom::Start(page_number * page_size as u64))?;
    file.write_all(&frame)?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn read_page_frame(
    file: &mut File,
    suite: CipherSuite,
    file_uuid: &FileUuid,
    dek: &FileDek,
    page_size: usize,
    page_number: u64,
) -> Result<(PageType, Vec<u8>), StorageError> {
    let mut buf = vec![0u8; page_size];
    file.seek(SeekFrom::Start(page_number * page_size as u64))?;
    file.read_exact(&mut buf)
        .map_err(|_| StorageError::corrupt(format!("page {page_number} is short")))?;
    let (header, ciphertext) = map_page_frame(&buf)?;
    let aad = crypto_page_aad(file_uuid, page_number, header.page_type.id());
    let plaintext = crypto_open(suite, dek.as_bytes(), &header.nonce, ciphertext, &aad)
        .map_err(|e| match e {
            CryptoError::AadMismatch => StorageError::new(
                "PAGE_AAD_MISMATCH",
                format!("page {page_number}: AEAD tag failed (wrong file/number/type or tampered)"),
            ),
            other => StorageError::new("PAGE_CORRUPT", other.to_string()),
        })?;
    let encoded = EncodedFrame::from_bytes(&plaintext).map_err(map_codec)?;
    let payload = encoded.decode().map_err(map_codec)?;
    let payload_header = PayloadHeader::decode(&payload)?;
    check_type_match(header.page_type, payload_header.page_type)?;
    Ok((header.page_type, payload))
}

fn map_page_frame(buf: &[u8]) -> Result<(jawnql_page::FrameHeader, &[u8]), StorageError> {
    decode_frame(buf).map_err(|e| StorageError::new(e.code, e.message))
}

#[allow(clippy::too_many_arguments)]
fn write_superblock_slot(
    file: &mut File,
    suite: CipherSuite,
    dek: &FileDek,
    file_uuid: &FileUuid,
    page_size: usize,
    generation: u64,
    key_epoch: KeyEpoch,
    wrapped_dek: &WrappedDek,
    superblock: &Superblock,
) -> Result<(), StorageError> {
    let slot: u64 = if generation % 2 == 1 { 0 } else { 1 };
    let body = encode_superblock(superblock);
    let aad = superblock_aad(file_uuid, generation, slot as u8);
    let sb_nonce = random_nonce().map_err(map_crypto)?;
    let ciphertext =
        crypto_seal(suite, dek.as_bytes(), &sb_nonce, &body, &aad).map_err(map_crypto)?;
    if ciphertext.len() > page_size - BOOT_ENVELOPE_LEN {
        return Err(StorageError::format(format!(
            "superblock body {} bytes does not fit a {}-byte page",
            ciphertext.len(),
            page_size
        )));
    }
    let envelope = BootEnvelope {
        cipher_suite: suite,
        kdf_id: KDF_ID_HKDF_SHA256,
        page_size: page_size as u32,
        file_uuid: *file_uuid,
        key_epoch,
        generation,
        wrapped_dek: *wrapped_dek,
        sb_nonce,
        sb_stored_len: ciphertext.len() as u16,
    };
    let mut page = vec![0u8; page_size];
    page[..BOOT_ENVELOPE_LEN].copy_from_slice(&envelope.encode());
    page[BOOT_ENVELOPE_LEN..BOOT_ENVELOPE_LEN + ciphertext.len()].copy_from_slice(&ciphertext);
    file.seek(SeekFrom::Start(slot * page_size as u64))?;
    file.write_all(&page)?;
    Ok(())
}

fn probe_boot_page_size(file: &mut File, file_len: u64) -> Result<usize, StorageError> {
    // Fast path: a readable boot envelope in slot 0 carries page_size.
    let mut probe = [0u8; BOOT_ENVELOPE_LEN];
    if file.seek(SeekFrom::Start(0)).is_ok() && file.read_exact(&mut probe).is_ok() {
        if let Ok(env) = BootEnvelope::decode(&probe) {
            if validate_page_size(env.page_size as usize).is_ok() {
                return Ok(env.page_size as usize);
            }
        }
        // Magic + page_size may still be readable when the rest of the slot 0
        // envelope was torn (cipher/kdf/wrap damage).
        if &probe[0..8] == DB_MAGIC
            && u16::from_le_bytes([probe[8], probe[9]]) == FORMAT_VERSION
        {
            let ps = u32::from_le_bytes([probe[12], probe[13], probe[14], probe[15]]) as usize;
            if validate_page_size(ps).is_ok() {
                return Ok(ps);
            }
        }
    }
    // Slot 0's envelope is unreadable: probe the supported page sizes for a
    // valid boot envelope in slot 1 (offset == page_size).
    for ps in [
        jawnql_page::MIN_PAGE_SIZE,
        8192usize,
        16384,
        32768,
        jawnql_page::MAX_PAGE_SIZE,
    ] {
        if (ps + BOOT_ENVELOPE_LEN) as u64 > file_len {
            continue;
        }
        let mut probe = [0u8; BOOT_ENVELOPE_LEN];
        if file.seek(SeekFrom::Start(ps as u64)).is_ok()
            && file.read_exact(&mut probe).is_ok()
        {
            if let Ok(env) = BootEnvelope::decode(&probe) {
                if env.page_size as usize == ps {
                    return Ok(ps);
                }
            }
        }
    }
    Err(StorageError::new(
        "SUPERBLOCK_CORRUPT",
        "boot envelope is missing or its page_size is invalid",
    ))
}

struct OpenedSlot {
    generation: u64,
    file_uuid: FileUuid,
    key_epoch: KeyEpoch,
    suid: CipherSuite,
    wrapped_dek: WrappedDek,
    dek: FileDek,
    superblock: Superblock,
}

#[allow(clippy::too_many_arguments)]
fn read_superblock_slot(
    file: &mut File,
    slot: u64,
    page_size: usize,
    k_house: &KHouse,
) -> Result<OpenedSlot, StorageError> {
    let mut page = vec![0u8; page_size];
    file.seek(SeekFrom::Start(slot * page_size as u64))?;
    file.read_exact(&mut page)
        .map_err(|_| StorageError::new("SUPERBLOCK_CORRUPT", format!("slot {slot} missing")))?;
    let env = BootEnvelope::decode(&page)?;
    if env.page_size as usize != page_size {
        return Err(StorageError::new(
            "SUPERBLOCK_CORRUPT",
            format!("slot {slot} page_size {} disagrees with {}", env.page_size, page_size),
        ));
    }
    let stored = env.sb_stored_len as usize;
    if stored < jawnql_crypto::TAG_LEN || BOOT_ENVELOPE_LEN + stored > page_size {
        return Err(StorageError::new(
            "SUPERBLOCK_CORRUPT",
            format!("slot {slot} stored_len {stored} out of range"),
        ));
    }
    if page[BOOT_ENVELOPE_LEN + stored..].iter().any(|&b| b != 0) {
        return Err(StorageError::new(
            "SUPERBLOCK_CORRUPT",
            format!("slot {slot} has non-zero padding"),
        ));
    }
    let dek = unwrap_dek(
        env.cipher_suite,
        &env.wrapped_dek,
        k_house,
        &env.file_uuid,
        env.key_epoch,
    )
    .map_err(|e| StorageError::new("KEY_WRONG", e.to_string()))?;
    let aad = superblock_aad(&env.file_uuid, env.generation, slot as u8);
    let ciphertext = &page[BOOT_ENVELOPE_LEN..BOOT_ENVELOPE_LEN + stored];
    let body = crypto_open(
        env.cipher_suite,
        dek.as_bytes(),
        &env.sb_nonce,
        ciphertext,
        &aad,
    )
    .map_err(|e| StorageError::new("SUPERBLOCK_CORRUPT", e.to_string()))?;
    let sb = decode_superblock(&body)?;
    if sb.page_size as usize != page_size {
        return Err(StorageError::new(
            "SUPERBLOCK_CORRUPT",
            "superblock body page_size disagrees with the boot envelope",
        ));
    }
    Ok(OpenedSlot {
        generation: env.generation,
        file_uuid: env.file_uuid,
        key_epoch: env.key_epoch,
        suid: env.cipher_suite,
        wrapped_dek: env.wrapped_dek,
        dek,
        superblock: sb,
    })
}

impl Store {
    /// Create a new encrypted database file and its WAL file.
    pub fn create(
        path: &Path,
        house_key: &[u8; 32],
        key_epoch: u32,
        options: StoreOptions,
    ) -> Result<Self, StorageError> {
        options.validate()?;
        if path.exists() {
            return Err(StorageError::format("database already exists"));
        }
        let suite = CipherSuite::from_id(options.cipher_suite)
            .map_err(|e| StorageError::new("FORMAT_UNSUPPORTED", e.to_string()))?;
        let policy = options.policy()?;
        let house_key = HouseKey::from_bytes(*house_key);
        let k_house = house_key.derive_k_house();
        let file_uuid = FileUuid::random().map_err(map_crypto)?;
        let dek = FileDek::generate().map_err(map_crypto)?;
        let epoch = KeyEpoch(key_epoch);
        let wrapped_dek = wrap_dek(suite, &dek, &k_house, &file_uuid, epoch).map_err(map_crypto)?;
        let wal_uuid = FileUuid::random().map_err(map_crypto)?;
        let wal_dek = FileDek::generate().map_err(map_crypto)?;
        let wal_wrapped_dek =
            wrap_dek(suite, &wal_dek, &k_house, &wal_uuid, epoch).map_err(map_crypto)?;
        let page_size = options.page_size;
        let superblock = Superblock {
            page_size: page_size as u32,
            catalog_root_page: 0,
            catalog_root_level: 0,
            page_count: 2,
            freelist_head_page: 0,
            freelist_page_count: 0,
            checkpoint_lsn: 0,
            last_commit_seq: 0,
            schema_version: 0,
            feature_flags: 0,
            codec_registry: Vec::new(),
            collection_policies: Vec::new(),
            change_feed_cursor: 0,
            oldest_snapshot_seq: 0,
            created_wall_ms: now_ms(),
        };
        let mut file = OpenOptions::new()
            .create_new(true)
            .read(true)
            .write(true)
            .open(path)?;
        file.set_len(2 * page_size as u64)?;
        write_superblock_slot(
            &mut file,
            suite,
            &dek,
            &file_uuid,
            page_size,
            1,
            epoch,
            &wrapped_dek,
            &superblock,
        )?;
        file.sync_data()?;
        let wal_path = wal_path_for(path);
        write_wal_header(&wal_path, suite, &wal_uuid, epoch, &wal_wrapped_dek)?;
        Ok(Self {
            path: path.to_path_buf(),
            wal_path,
            options,
            suite,
            file_uuid,
            dek,
            wrapped_dek,
            key_epoch: epoch,
            wal_uuid,
            wal_dek,
            wal_wrapped_dek,
            house_key,
            superblock,
            generation: 1,
            wal_lsn: 0,
            pending_page_count: 2,
            free_pages: Vec::new(),
            staged: BTreeMap::new(),
            cache: BTreeMap::new(),
            cache_limit_bytes: Cell::new(options.cache_limit_bytes),
            cache_hits: Cell::new(0),
            cache_misses: Cell::new(0),
            cache_evictions: Cell::new(0),
            cache_over_cap_checkpoints: Cell::new(0),
            read_cache: RefCell::new(BTreeMap::new()),
            read_order: RefCell::new(VecDeque::new()),
            read_used_bytes: Cell::new(0),
            policy,
            tracker: IncompressibleTracker::new(),
            file,
            #[cfg(test)]
            crash_at: None,
        })
    }

    /// Open an existing database, validate the superblocks and recover the WAL.
    pub fn open(path: &Path, house_key: &[u8; 32]) -> Result<Self, StorageError> {
        let house_key = HouseKey::from_bytes(*house_key);
        let k_house = house_key.derive_k_house();
        let mut file = OpenOptions::new().read(true).write(true).open(path)?;
        let file_len = file.metadata()?.len();
        if file_len < jawnql_page::MIN_PAGE_SIZE as u64 {
            return Err(StorageError::new("SUPERBLOCK_CORRUPT", "file shorter than one page"));
        }
        // Learn page_size from slot 0's boot envelope, falling back to slot 1
        // when slot 0's envelope was torn, then validate both full slots.
        let page_size = probe_boot_page_size(&mut file, file_len)?;
        let mut errors = Vec::new();
        let mut slots: Vec<OpenedSlot> = Vec::new();
        for slot in 0..2u64 {
            if (slot + 1) * page_size as u64 > file_len {
                errors.push(format!("slot {slot}: file too short"));
                continue;
            }
            match read_superblock_slot(&mut file, slot, page_size, &k_house) {
                Ok(opened) => slots.push(opened),
                Err(e) => errors.push(format!("slot {slot}: {e}")),
            }
        }
        if slots.is_empty() {
            let key_only = errors.iter().all(|e| e.contains("KEY_WRONG"));
            return Err(StorageError::new(
                if key_only { "KEY_WRONG" } else { "SUPERBLOCK_CORRUPT" },
                format!("no valid superblock: {}", errors.join("; ")),
            ));
        }
        slots.sort_by_key(|s| s.generation);
        let best = slots.pop().unwrap();
        let options = StoreOptions {
            page_size,
            cipher_suite: best.suid.id(),
            codec_id: 0,
            cache_limit_bytes: DEFAULT_CACHE_LIMIT_BYTES,
        };
        let policy = options.policy()?;
        let wal_path = wal_path_for(path);
        let (wal_uuid, wal_dek, wal_wrapped_dek, wal_lsn, recovered) = if wal_path.exists() {
            let header = read_wal_header(&wal_path)?;
            if header.suite != best.suid {
                return Err(StorageError::new(
                    "FORMAT_UNSUPPORTED",
                    "WAL cipher suite differs from the database",
                ));
            }
            let wal_dek = unwrap_dek(
                header.suite,
                &header.wrapped_dek,
                &k_house,
                &header.wal_uuid,
                header.key_epoch,
            )
            .map_err(|e| {
                if header.key_epoch != best.key_epoch {
                    StorageError::new("KEY_EPOCH_STALE", e.to_string())
                } else {
                    StorageError::new("KEY_WRONG", e.to_string())
                }
            })?;
            let (lsn, records, valid_end) =
                scan_wal(&wal_path, header.suite, &header.wal_uuid, &wal_dek)?;
            let wal_len = fs::metadata(&wal_path)?.len();
            if (valid_end as u64) < wal_len {
                let wf = OpenOptions::new().write(true).open(&wal_path)?;
                wf.set_len(valid_end as u64)?;
                wf.sync_data()?;
            }
            (
                header.wal_uuid,
                wal_dek,
                header.wrapped_dek,
                lsn,
                Some((records, best.generation)),
            )
        } else {
            let epoch = best.key_epoch;
            let wal_uuid = FileUuid::random().map_err(map_crypto)?;
            let wal_dek = FileDek::generate().map_err(map_crypto)?;
            let wal_wrapped_dek =
                wrap_dek(best.suid, &wal_dek, &k_house, &wal_uuid, epoch).map_err(map_crypto)?;
            write_wal_header(&wal_path, best.suid, &wal_uuid, epoch, &wal_wrapped_dek)?;
            (wal_uuid, wal_dek, wal_wrapped_dek, 0, None)
        };
        // A recycled (header-only) WAL scans to LSN 0, but the durable
        // high-water mark is the checkpoint LSN: never let the append counter
        // regress below it, or post-reopen frames reuse low LSNs that recovery
        // then skips as already checkpointed (the recycle/reopen append loss,
        // recovered 3 vs 4).
        let wal_lsn = wal_lsn.max(best.superblock.checkpoint_lsn);

        let mut store = Self {
            path: path.to_path_buf(),
            wal_path,
            options,
            suite: best.suid,
            file_uuid: best.file_uuid,
            dek: best.dek,
            wrapped_dek: best.wrapped_dek,
            key_epoch: best.key_epoch,
            wal_uuid,
            wal_dek,
            wal_wrapped_dek,
            house_key,
            superblock: best.superblock,
            generation: best.generation,
            wal_lsn,
            pending_page_count: 0,
            free_pages: Vec::new(),
            staged: BTreeMap::new(),
            cache: BTreeMap::new(),
            cache_limit_bytes: Cell::new(options.cache_limit_bytes),
            cache_hits: Cell::new(0),
            cache_misses: Cell::new(0),
            cache_evictions: Cell::new(0),
            cache_over_cap_checkpoints: Cell::new(0),
            read_cache: RefCell::new(BTreeMap::new()),
            read_order: RefCell::new(VecDeque::new()),
            read_used_bytes: Cell::new(0),
            policy,
            tracker: IncompressibleTracker::new(),
            file,
            #[cfg(test)]
            crash_at: None,
        };
        store.pending_page_count = store.superblock.page_count.max(2);
        // Reload the durable freelist pool recorded in the superblock.
        if store.superblock.freelist_head_page != 0 {
            if let Ok((bytes, _pages)) = store.read_segment_from(store.superblock.freelist_head_page) {
                store.free_pages = bytes
                    .chunks_exact(8)
                    .map(|c| u64::from_le_bytes([c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7]]))
                    .filter(|&p| p >= 2)
                    .collect();
            }
        }
        if let Some((records, _gen)) = recovered {
            store.apply_recovery(&records)?;
        }
        Ok(store)
    }

    fn apply_recovery(&mut self, records: &[DecodedRecord]) -> Result<(), StorageError> {
        if records.is_empty() {
            return Ok(());
        }
        let plan = plan_recovery(records)?;
        for txn in &plan.committed {
            for record in &txn.records {
                // Frames at or below the superblock checkpoint_lsn are already
                // persisted: never apply a record twice.
                if record.lsn <= self.superblock.checkpoint_lsn {
                    continue;
                }
                if let RecordPayload::PageImage { page_number, image, .. } = &record.payload {
                    if *page_number + 1 > self.pending_page_count {
                        self.pending_page_count = *page_number + 1;
                    }
                    let encoded = EncodedFrame::from_bytes(image).map_err(map_codec)?;
                    let mut payload = encoded.decode().map_err(map_codec)?;
                    let header = PayloadHeader::decode(&payload)?;
                    // Idempotent LSN guard: apply only when the record is newer
                    // than the page already installed.
                    let existing_lsn = self.page_lsn_of(*page_number).unwrap_or(0);
                    if record.lsn <= existing_lsn {
                        continue;
                    }
                    let generation = header.page_generation.max(self.generation + 1);
                    patch_page_lsn(&mut payload, record.lsn, generation);
                    self.cache.insert(
                        *page_number,
                        PendingPage {
                            page_type: header.page_type,
                            payload,
                            lsn: record.lsn,
                        },
                    );
                    if *page_number + 1 > self.pending_page_count {
                        self.pending_page_count = *page_number + 1;
                    }
                }
            }
        }
        self.superblock.last_commit_seq = self.superblock.last_commit_seq.max(plan.last_commit_seq);
        self.superblock.page_count = self.superblock.page_count.max(self.pending_page_count);
        Ok(())
    }

    fn page_lsn_of(&self, page_number: u64) -> Option<u64> {
        if let Some(p) = self.cache.get(&page_number) {
            if let Ok(h) = PayloadHeader::decode(&p.payload) {
                return Some(h.page_lsn);
            }
        }
        let mut file = File::open(&self.path).ok()?;
        let (_, payload) = read_page_frame(
            &mut file,
            self.suite,
            &self.file_uuid,
            &self.dek,
            self.options.page_size,
            page_number,
        )
        .ok()?;
        PayloadHeader::decode(&payload).ok().map(|h| h.page_lsn)
    }

    /// Allocate a new page and stage it in the current transaction.
    pub fn put_page(&mut self, page_type: PageType, payload: &[u8]) -> Result<u64, StorageError> {
        let page_number = self.pending_page_count;
        self.pending_page_count += 1;
        self.staged.insert(
            page_number,
            PendingPage { page_type, payload: payload.to_vec(), lsn: 0 },
        );
        Ok(page_number)
    }

    /// Stage an overwrite of an existing page (>= 2) in the current transaction.
    pub fn update_page(
        &mut self,
        page_number: u64,
        page_type: PageType,
        payload: &[u8],
    ) -> Result<(), StorageError> {
        if page_number < 2 || page_number >= self.pending_page_count {
            return Err(StorageError::format(format!(
                "page {page_number} is not an existing data page"
            )));
        }
        self.staged.insert(
            page_number,
            PendingPage { page_type, payload: payload.to_vec(), lsn: 0 },
        );
        Ok(())
    }

    fn read_page_entry(&self, page_number: u64) -> Result<(PageType, Vec<u8>), StorageError> {
        if page_number < 2 || page_number >= self.pending_page_count {
            return Err(StorageError::format(format!(
                "page {page_number} outside data pages 2..{}",
                self.pending_page_count
            )));
        }
        if let Some(p) = self.cache.get(&page_number) {
            self.cache_hits.set(self.cache_hits.get() + 1);
            return Ok((p.page_type, p.payload.clone()));
        }
        if let Some(p) = self.staged.get(&page_number) {
            return Ok((p.page_type, p.payload.clone()));
        }
        if let Some(cached) = self.read_cache.borrow().get(&page_number) {
            let out = (cached.0, cached.1.clone());
            self.cache_hits.set(self.cache_hits.get() + 1);
            self.touch_read_cache(page_number);
            return Ok(out);
        }
        self.cache_misses.set(self.cache_misses.get() + 1);
        let mut file = File::open(&self.path)?;
        let (page_type, payload) = read_page_frame(
            &mut file,
            self.suite,
            &self.file_uuid,
            &self.dek,
            self.options.page_size,
            page_number,
        )?;
        self.insert_read_cache(page_number, page_type.clone(), payload.clone());
        Ok((page_type, payload))
    }

    fn dirty_cache_bytes(&self) -> usize {
        self.cache.values().map(|p| p.payload.len()).sum()
    }

    fn remove_read_cache(&self, page_number: u64) {
        if let Some((_, old)) = self.read_cache.borrow_mut().remove(&page_number) {
            self.read_used_bytes
                .set(self.read_used_bytes.get().saturating_sub(old.len()));
            let mut order = self.read_order.borrow_mut();
            if let Some(pos) = order.iter().position(|p| *p == page_number) {
                order.remove(pos);
            }
        }
    }

    fn touch_read_cache(&self, page_number: u64) {
        let mut order = self.read_order.borrow_mut();
        if let Some(pos) = order.iter().position(|p| *p == page_number) {
            order.remove(pos);
        }
        order.push_back(page_number);
    }

    fn insert_read_cache(&self, page_number: u64, page_type: PageType, payload: Vec<u8>) {
        let limit = self.cache_limit_bytes.get();
        let bytes = payload.len();
        self.remove_read_cache(page_number);
        if limit > 0 && bytes > limit {
            return;
        }
        if limit > 0 {
            let dirty = self.dirty_cache_bytes();
            loop {
                let used = dirty + self.read_used_bytes.get();
                if used + bytes <= limit {
                    break;
                }
                let oldest = {
                    let mut order = self.read_order.borrow_mut();
                    order.pop_front()
                };
                let Some(oldest) = oldest else { break };
                if let Some((_, old)) = self.read_cache.borrow_mut().remove(&oldest) {
                    self.read_used_bytes
                        .set(self.read_used_bytes.get().saturating_sub(old.len()));
                    self.cache_evictions.set(self.cache_evictions.get() + 1);
                }
            }
            if dirty + self.read_used_bytes.get() + bytes > limit {
                return;
            }
        }
        self.read_cache
            .borrow_mut()
            .insert(page_number, (page_type, payload));
        self.read_order.borrow_mut().push_back(page_number);
        self.read_used_bytes
            .set(self.read_used_bytes.get() + bytes);
    }

    fn clear_read_cache(&self) {
        self.read_cache.borrow_mut().clear();
        self.read_order.borrow_mut().clear();
        self.read_used_bytes.set(0);
    }

    fn evict_clean_to_limit(&self) {
        let limit = self.cache_limit_bytes.get();
        if limit == 0 {
            return;
        }
        let dirty = self.dirty_cache_bytes();
        while dirty + self.read_used_bytes.get() > limit {
            let oldest = {
                let mut order = self.read_order.borrow_mut();
                order.pop_front()
            };
            let Some(oldest) = oldest else { break };
            if let Some((_, old)) = self.read_cache.borrow_mut().remove(&oldest) {
                self.read_used_bytes
                    .set(self.read_used_bytes.get().saturating_sub(old.len()));
                self.cache_evictions.set(self.cache_evictions.get() + 1);
            }
        }
    }

    /// Configured page-cache limit in bytes (0 = unbounded).
    pub fn cache_limit_bytes(&self) -> usize {
        self.cache_limit_bytes.get()
    }

    /// Resize the page cache; clean pages are evicted LRU until the cache
    /// fits. Dirty pages stay until the next checkpoint (see [`Self::cache_stats`]).
    pub fn set_cache_limit_bytes(&self, limit_bytes: usize) {
        self.cache_limit_bytes.set(limit_bytes);
        self.evict_clean_to_limit();
    }

    /// Current cache capacity and hit/miss/eviction counters.
    pub fn cache_stats(&self) -> CacheStats {
        let dirty_bytes = self.dirty_cache_bytes();
        CacheStats {
            limit_bytes: self.cache_limit_bytes.get(),
            used_bytes: dirty_bytes + self.read_used_bytes.get(),
            dirty_bytes,
            pages: (self.cache.len() + self.read_cache.borrow().len()) as u64,
            dirty_pages: self.cache.len() as u64,
            hits: self.cache_hits.get(),
            misses: self.cache_misses.get(),
            evictions: self.cache_evictions.get(),
            over_cap_checkpoints: self.cache_over_cap_checkpoints.get(),
        }
    }

    /// Read one decrypted page payload.
    pub fn read_page(&self, page_number: u64) -> Result<Vec<u8>, StorageError> {
        Ok(self.read_page_entry(page_number)?.1)
    }

    fn seal_record(
        &self,
        lsn: u64,
        record_type: RecordType,
        payload: &RecordPayload,
    ) -> Result<Vec<u8>, StorageError> {
        let plain = wal_encode_payload(payload);
        let nonce = random_nonce().map_err(map_crypto)?;
        let aad = wal_record_aad(&self.wal_uuid, lsn, record_type.id());
        let ciphertext = crypto_seal(
            self.suite,
            self.wal_dek.as_bytes(),
            &nonce,
            &plain,
            &aad,
        )
        .map_err(map_crypto)?;
        wal_encode_frame(nonce, record_type, 0, lsn, &ciphertext).map_err(Into::into)
    }

    /// Commit the staged pages: one contiguous WAL append and one fdatasync.
    pub fn commit(&mut self) -> Result<CommitInfo, StorageError> {
        if self.staged.is_empty() {
            return Ok(CommitInfo {
                lsn: self.wal_lsn,
                commit_seq: self.superblock.last_commit_seq,
                generation: self.generation,
            });
        }
        let commit_seq = self.superblock.last_commit_seq + 1;
        let txn_id = commit_seq;
        let mut next_lsn = self.wal_lsn;
        let mut frames: Vec<u8> = Vec::new();

        let begin_lsn = next_lsn + 1;
        next_lsn = begin_lsn;
        let begin = RecordPayload::Begin {
            txn_id,
            snapshot_seq: self.superblock.last_commit_seq,
            isolation_flags: 0,
        };
        frames.extend_from_slice(&self.seal_record(begin_lsn, RecordType::Begin, &begin)?);

        let staged: Vec<(u64, PendingPage)> =
            self.staged.iter().map(|(k, v)| (*k, v.clone())).collect();
        let policy = self.policy.clone();
        let mut patched: Vec<(u64, PageType, Vec<u8>, u64)> = Vec::with_capacity(staged.len());
        for (page_number, page) in &staged {
            let lsn = next_lsn + 1;
            next_lsn = lsn;
            let mut payload = page.payload.clone();
            patch_page_lsn(&mut payload, lsn, self.generation + 1);
            let encoded =
                choose_compression(&policy, CollectionClass::Warm, &payload, 0, &mut self.tracker)
                    .map_err(map_codec)?;
            let image = encoded.to_bytes();
            let record = RecordPayload::PageImage {
                txn_id,
                page_number: *page_number,
                image,
            };
            frames.extend_from_slice(&self.seal_record(lsn, RecordType::PageImage, &record)?);
            patched.push((*page_number, page.page_type, payload, lsn));
        }
        let commit_lsn = next_lsn + 1;
        next_lsn = commit_lsn;
        let commit = RecordPayload::Commit { txn_id, commit_seq, hlc: now_ms() };
        frames.extend_from_slice(&self.seal_record(commit_lsn, RecordType::Commit, &commit)?);

        // Crash injection (cfg(test) only): fail before the WAL write, or append
        // only a torn prefix of the batch and fail.
        #[cfg(test)]
        if let Some(point) = self.crash_at.take() {
            match point {
                CrashPoint::BeforeWalWrite => {
                    return Err(StorageError::new("CRASH_INJECTED", "before WAL write"));
                }
                CrashPoint::AfterWalBytes(n) => {
                    let cut = n.min(frames.len());
                    let mut wal = OpenOptions::new().write(true).open(&self.wal_path)?;
                    wal.seek(SeekFrom::End(0))?;
                    wal.write_all(&frames[..cut])?;
                    wal.sync_data()?;
                    return Err(StorageError::new("CRASH_INJECTED", "torn WAL batch"));
                }
                _ => {}
            }
        }

        let mut wal = OpenOptions::new().write(true).open(&self.wal_path)?;
        wal.seek(SeekFrom::End(0))?;
        wal.write_all(&frames)?;
        wal.sync_data()?;

        self.wal_lsn = next_lsn;
        self.superblock.last_commit_seq = commit_seq;
        self.superblock.page_count = self.pending_page_count;
        for (page_number, page_type, payload, lsn) in patched {
            self.remove_read_cache(page_number);
            self.cache.insert(
                page_number,
                PendingPage { page_type, payload, lsn },
            );
        }
        self.staged.clear();
        // Checkpoint-on-over-cap policy: dirty pages cannot be evicted safely
        // (the file does not hold them yet), so flush and recycle the WAL.
        let limit = self.cache_limit_bytes.get();
        if limit > 0 && self.dirty_cache_bytes() > limit {
            self.cache_over_cap_checkpoints
                .set(self.cache_over_cap_checkpoints.get() + 1);
            self.checkpoint()?;
        }
        Ok(CommitInfo { lsn: commit_lsn, commit_seq, generation: self.generation })
    }

    /// Flush cached pages, write the next superblock generation and recycle the WAL.
    pub fn checkpoint(&mut self) -> Result<CheckpointInfo, StorageError> {
        // Persist the freelist pool as its own segment (allocated fresh so
        // the pool itself is not consumed) and point the superblock at it;
        // the flush loop below writes those pages before the slot lands.
        if !self.free_pages.is_empty() {
            let pool = std::mem::take(&mut self.free_pages);
            let mut bytes = Vec::with_capacity(pool.len() * 8);
            for page in &pool {
                bytes.extend_from_slice(&page.to_le_bytes());
            }
            let placed = self.put_segment(jawnql_page::PageType::FreelistLeaf, &bytes)?;
            // put_segment stages its pages; the flush loop below writes the
            // cache, so move the freelist pages there before it runs.
            for page in &placed.pages {
                if let Some(pending) = self.staged.remove(page) {
                    self.cache.insert(*page, pending);
                }
            }
            self.superblock.freelist_head_page = placed.page;
            self.superblock.freelist_page_count = pool.len() as u64;
            self.free_pages = pool;
        }
        let new_generation = self.generation + 1;
        let pages: Vec<(u64, PendingPage)> =
            self.cache.iter().map(|(k, v)| (*k, v.clone())).collect();
        for (page_number, page) in &pages {
            let mut payload = page.payload.clone();
            patch_page_lsn(&mut payload, page.lsn, new_generation);
            write_page_frame(
                &mut self.file,
                self.suite,
                &self.file_uuid,
                &self.dek,
                self.options.page_size,
                *page_number,
                page.page_type,
                &payload,
                &self.policy,
                &mut self.tracker,
            )?;
        }
        self.file.sync_data()?;
        // Crash injection: pages were written and synced but the superblock was
        // never updated; recovery must replay the WAL onto the old superblock.
        #[cfg(test)]
        if self.crash_at == Some(CrashPoint::AfterCheckpointPages) {
            self.crash_at = None;
            return Err(StorageError::new("CRASH_INJECTED", "mid-checkpoint before superblock"));
        }
        self.generation = new_generation;
        self.superblock.checkpoint_lsn = self.wal_lsn;
        self.superblock.page_count = self.pending_page_count;
        write_superblock_slot(
            &mut self.file,
            self.suite,
            &self.dek,
            &self.file_uuid,
            self.options.page_size,
            self.generation,
            self.key_epoch,
            &self.wrapped_dek,
            &self.superblock,
        )?;
        // Crash injection: tear the brand-new superblock slot, or stop after the
        // superblock write before the WAL is truncated.
        #[cfg(test)]
        match self.crash_at.take() {
            Some(CrashPoint::TornSuperblockSlot) => {
                let slot: u64 = if new_generation % 2 == 1 { 0 } else { 1 };
                let half = self.options.page_size / 2;
                let garbage = vec![0xAAu8; half];
                self.file.seek(SeekFrom::Start(
                    slot * self.options.page_size as u64 + half as u64,
                ))?;
                self.file.write_all(&garbage)?;
                return Err(StorageError::new("CRASH_INJECTED", "torn superblock slot"));
            }
            Some(CrashPoint::AfterSuperblockBeforeWalTruncate) => {
                return Err(StorageError::new(
                    "CRASH_INJECTED",
                    "after superblock before WAL truncate",
                ));
            }
            _ => {}
        }
        self.file.sync_data()?;
        self.cache.clear();
        self.clear_read_cache();
        let wal = OpenOptions::new().write(true).open(&self.wal_path)?;
        wal.set_len(WAL_HEADER_LEN as u64)?;
        wal.sync_data()?;
        Ok(CheckpointInfo {
            lsn: self.wal_lsn,
            page_count: self.superblock.page_count,
            generation: self.generation,
            wal_recycled: true,
        })
    }

    /// Validate the superblocks and every live page (or a sample when quick).
    pub fn check(&self, quick: bool) -> CheckReport {
        let total = self.superblock.page_count;
        let mut targets: Vec<u64> = Vec::new();
        if quick {
            if total > 2 {
                targets.push(2);
                if total > 3 {
                    targets.push(total - 1);
                }
            }
        } else {
            targets.extend(2..total);
        }
        let mut pages_checked = 0u64;
        let mut first_failure: Option<CheckFailure> = None;
        for page_number in targets {
            pages_checked += 1;
            match self.read_page_entry(page_number) {
                Ok((page_type, payload)) => {
                    if payload.len() < PAYLOAD_HEADER_LEN {
                        first_failure = Some(CheckFailure {
                            code: "PAGE_CORRUPT",
                            page: Some(page_number),
                            message: "payload shorter than the page header".into(),
                        });
                        break;
                    }
                    match PayloadHeader::decode(&payload).and_then(|h| {
                        check_type_match(page_type, h.page_type)?;
                        Ok(h)
                    }) {
                        Ok(_) => {}
                        Err(e) => {
                            first_failure = Some(CheckFailure {
                                code: e.code,
                                page: Some(page_number),
                                message: e.message,
                            });
                            break;
                        }
                    }
                    if let Err(e) = decode_payload(&payload) {
                        first_failure = Some(CheckFailure {
                            code: e.code,
                            page: Some(page_number),
                            message: e.message,
                        });
                        break;
                    }
                }
                Err(e) => {
                    first_failure = Some(CheckFailure {
                        code: e.code,
                        page: Some(page_number),
                        message: e.message,
                    });
                    break;
                }
            }
        }
        CheckReport {
            ok: first_failure.is_none(),
            quick,
            pages_checked,
            superblock_generation: self.generation,
            first_failure,
        }
    }

    /// Rewrite the file pages with the current codec policy and report the
    /// bytes reclaimed.
    pub fn compact(&mut self) -> Result<CompactReport, StorageError> {
        self.checkpoint()?;
        let pages_before = self.superblock.page_count;
        let old_len = fs::metadata(&self.path)?.len();
        let tmp = self.path.with_extension("compact-tmp");
        if tmp.exists() {
            let _ = fs::remove_file(&tmp);
        }
        let mut new_file = OpenOptions::new()
            .create_new(true)
            .read(true)
            .write(true)
            .open(&tmp)?;
        new_file.set_len(pages_before * self.options.page_size as u64)?;
        // Write BOTH superblock slots (two consecutive generations) so the new
        // file is valid at offset 0 no matter which slot the current generation
        // maps to; slot 0 always carries a readable boot envelope.
        let g1 = self.generation;
        write_superblock_slot(
            &mut new_file,
            self.suite,
            &self.dek,
            &self.file_uuid,
            self.options.page_size,
            g1,
            self.key_epoch,
            &self.wrapped_dek,
            &self.superblock,
        )?;
        let g2 = g1 + 1;
        write_superblock_slot(
            &mut new_file,
            self.suite,
            &self.dek,
            &self.file_uuid,
            self.options.page_size,
            g2,
            self.key_epoch,
            &self.wrapped_dek,
            &self.superblock,
        )?;
        for page_number in 2..pages_before {
            let (page_type, payload) = self.read_page_entry(page_number)?;
            write_page_frame(
                &mut new_file,
                self.suite,
                &self.file_uuid,
                &self.dek,
                self.options.page_size,
                page_number,
                page_type,
                &payload,
                &self.policy,
                &mut self.tracker,
            )?;
        }
        new_file.sync_data()?;
        fs::rename(&tmp, &self.path)?;
        self.generation = g2;
        self.file = OpenOptions::new().read(true).write(true).open(&self.path)?;
        let new_len = fs::metadata(&self.path)?.len();
        Ok(CompactReport {
            pages_before,
            pages_after: pages_before,
            bytes_reclaimed: old_len.saturating_sub(new_len),
        })
    }

    /// Write a consistent encrypted snapshot/backup file under K_house.
    pub fn backup(&self, dest: &Path) -> Result<BackupReport, StorageError> {
        if dest.exists() {
            return Err(StorageError::format("backup destination already exists"));
        }
        let mut dst = Store::create(
            dest,
            self.house_key.as_bytes(),
            self.key_epoch.0,
            self.options,
        )?;
        dst.superblock.copy_metadata_from(&self.superblock);
        for page_number in 2..self.superblock.page_count {
            let (page_type, payload) = self.read_page_entry(page_number)?;
            let assigned = dst.put_page(page_type, &payload)?;
            if assigned != page_number {
                return Err(StorageError::format(format!(
                    "backup page numbering drifted at {page_number} (got {assigned})"
                )));
            }
        }
        dst.commit()?;
        dst.checkpoint()?;
        let bytes = fs::metadata(dest)?.len();
        Ok(BackupReport {
            path: dest.to_path_buf(),
            pages: dst.superblock.page_count,
            bytes,
            snapshot_seq: self.superblock.last_commit_seq,
        })
    }

    /// Restore a backup into a fresh file and verify it with `check`.
    pub fn restore(src: &Path, dest: &Path, house_key: &[u8; 32]) -> Result<RestoreReport, StorageError> {
        if dest.exists() {
            return Err(StorageError::format("restore destination already exists"));
        }
        let source = Store::open(src, house_key)?;
        let mut dst = Store::create(
            dest,
            house_key,
            source.key_epoch.0,
            source.options,
        )?;
        dst.superblock.copy_metadata_from(&source.superblock);
        for page_number in 2..source.superblock.page_count {
            let (page_type, payload) = source.read_page_entry(page_number)?;
            let assigned = dst.put_page(page_type, &payload)?;
            if assigned != page_number {
                return Err(StorageError::format(format!(
                    "restore page numbering drifted at {page_number} (got {assigned})"
                )));
            }
        }
        dst.commit()?;
        dst.checkpoint()?;
        let report = dst.check(false);
        if !report.ok {
            let failure = report.first_failure.unwrap_or(CheckFailure {
                code: "PAGE_CORRUPT",
                page: None,
                message: "restore verification failed".into(),
            });
            return Err(StorageError::new(failure.code, failure.message));
        }
        let bytes = fs::metadata(dest)?.len();
        Ok(RestoreReport {
            path: dest.to_path_buf(),
            pages: dst.superblock.page_count,
            bytes,
            verified: true,
        })
    }

    /// Rewrap both file DEKs under a new K_house epoch without rewriting pages.
    pub fn rekey(&mut self, new_house_key: &[u8; 32], new_epoch: u32) -> Result<(), StorageError> {
        let new_house = HouseKey::from_bytes(*new_house_key);
        let new_k_house = new_house.derive_k_house();
        let epoch = KeyEpoch(new_epoch);
        let new_wrapped = wrap_dek(self.suite, &self.dek, &new_k_house, &self.file_uuid, epoch)
            .map_err(map_crypto)?;
        let new_wal_wrapped =
            wrap_dek(self.suite, &self.wal_dek, &new_k_house, &self.wal_uuid, epoch)
                .map_err(map_crypto)?;
        self.wrapped_dek = new_wrapped;
        self.wal_wrapped_dek = new_wal_wrapped;
        self.key_epoch = epoch;
        self.house_key = new_house;
        write_wal_header(&self.wal_path, self.suite, &self.wal_uuid, epoch, &new_wal_wrapped)?;
        // Rewrite BOTH superblock slots under the new key/epoch so the old
        // house key cannot still open the previous generation.
        let g1 = self.generation + 1;
        write_superblock_slot(
            &mut self.file,
            self.suite,
            &self.dek,
            &self.file_uuid,
            self.options.page_size,
            g1,
            self.key_epoch,
            &self.wrapped_dek,
            &self.superblock,
        )?;
        let g2 = g1 + 1;
        write_superblock_slot(
            &mut self.file,
            self.suite,
            &self.dek,
            &self.file_uuid,
            self.options.page_size,
            g2,
            self.key_epoch,
            &self.wrapped_dek,
            &self.superblock,
        )?;
        self.generation = g2;
        self.file.sync_data()?;
        Ok(())
    }

    pub fn options(&self) -> StoreOptions {
        self.options
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn superblock(&self) -> &Superblock {
        &self.superblock
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn last_lsn(&self) -> u64 {
        self.wal_lsn
    }
}

/// Scan the WAL from its header, returning the last valid LSN, the decoded
/// records in the valid prefix and the byte offset where the prefix ends.
fn scan_wal(
    wal_path: &Path,
    suite: CipherSuite,
    wal_uuid: &FileUuid,
    wal_dek: &FileDek,
) -> Result<(u64, Vec<DecodedRecord>, usize), StorageError> {
    let mut data = Vec::new();
    File::open(wal_path)?.read_to_end(&mut data)?;
    if data.len() < WAL_HEADER_LEN {
        return Ok((0, Vec::new(), data.len()));
    }
    let mut offset = WAL_HEADER_LEN;
    let mut records = Vec::new();
    let mut last_lsn = 0u64;
    while offset < data.len() {
        let (header, ciphertext, total) = match wal_decode_frame(&data[offset..]) {
            Ok(v) => v,
            Err(_) => break,
        };
        let aad = wal_record_aad(wal_uuid, header.lsn, header.record_type.id());
        let plaintext =
            match crypto_open(suite, wal_dek.as_bytes(), &header.nonce, ciphertext, &aad) {
                Ok(p) => p,
                Err(_) => break,
            };
        let payload = match wal_decode_payload(header.record_type, &plaintext) {
            Ok(p) => p,
            Err(_) => break,
        };
        if header.lsn <= last_lsn {
            break;
        }
        last_lsn = header.lsn;
        records.push(DecodedRecord {
            lsn: header.lsn,
            record_type: header.record_type,
            flags: header.flags,
            payload,
        });
        offset += total;
    }
    Ok((last_lsn, records, offset))
}

/// A tiny helper used by the tests and by callers that want to check whether
/// a seeded page payload is compressible under a policy.
pub fn compress_payload_for_test(
    policy: &CompressionPolicy,
    payload: &[u8],
) -> Result<EncodedFrame, StorageError> {
    let mut tracker = IncompressibleTracker::new();
    choose_compression(policy, CollectionClass::Warm, payload, 0, &mut tracker).map_err(map_codec)
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_page::{encode_payload, PayloadHeader, PAYLOAD_FLAG_LEAF};

    fn temp_path(name: &str) -> PathBuf {
        let uuid = FileUuid::random().unwrap();
        let dir = std::env::temp_dir();
        dir.join(format!("jawnql-storage-{name}-{}.db", uuid.to_hex()))
    }

    fn cleanup(path: &Path) {
        let _ = fs::remove_file(path);
        let _ = fs::remove_file(wal_path_for(path));
        let _ = fs::remove_file(path.with_extension("compact-tmp"));
    }

    fn page_payload(page_type: PageType, cells: &[&[u8]], lsn: u64) -> Vec<u8> {
        let header = PayloadHeader {
            page_type,
            flags: PAYLOAD_FLAG_LEAF,
            cell_count: 0,
            cell_content_start: 0,
            free_space_end: 0,
            fragmented_free_bytes: 0,
            reserved: 0,
            collection_id: 0,
            page_lsn: lsn,
            page_generation: 0,
        };
        let cells: Vec<Vec<u8>> = cells.iter().map(|c| c.to_vec()).collect();
        encode_payload(
            max_payload_size(jawnql_page::DEFAULT_PAGE_SIZE),
            &header,
            &cells,
        )
        .unwrap()
    }

    /// Compare two page payloads ignoring the engine-owned LSN/generation fields.
    fn same_payload(a: &[u8], b: &[u8]) -> bool {
        if a.len() != b.len() {
            return false;
        }
        if a.len() < PAYLOAD_HEADER_LEN {
            return a == b;
        }
        match (PayloadHeader::decode(a), PayloadHeader::decode(b)) {
            (Ok(ha), Ok(hb)) => {
                ha.page_type == hb.page_type
                    && ha.flags == hb.flags
                    && ha.cell_count == hb.cell_count
                    && ha.collection_id == hb.collection_id
                    && a[PAYLOAD_HEADER_LEN..] == b[PAYLOAD_HEADER_LEN..]
            }
            _ => a == b,
        }
    }

    fn house_key() -> [u8; 32] {
        [0x42u8; 32]
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-storage");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn create_commit_read_checkpoint_roundtrip() {
        let path = temp_path("roundtrip");
        let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
        assert_eq!(store.superblock().page_count, 2);
        let payload = page_payload(PageType::BtreeLeaf, &[b"row-one", b"row-two"], 0);
        let page = store.put_page(PageType::BtreeLeaf, &payload).unwrap();
        assert_eq!(page, 2);
        assert!(same_payload(&store.read_page(page).unwrap(), &payload));
        let info = store.commit().unwrap();
        assert_eq!(info.commit_seq, 1);
        assert!(info.lsn > 0);
        assert!(same_payload(&store.read_page(page).unwrap(), &payload));
        let cp = store.checkpoint().unwrap();
        assert!(cp.wal_recycled);
        assert_eq!(cp.page_count, 3);
        let report = store.check(false);
        assert!(report.ok, "check failed: {:?}", report.first_failure);
        assert_eq!(report.pages_checked, 1);
        drop(store);

        // It reopens from the checkpointed file without a WAL replay.
        let mut reopened = Store::open(&path, &house_key()).unwrap();
        let header = PayloadHeader::decode(&reopened.read_page(page).unwrap()).unwrap();
        assert_eq!(header.page_type, PageType::BtreeLeaf);
        let more = page_payload(PageType::Meta, &[b"meta"], 0);
        let p3 = reopened.put_page(PageType::Meta, &more).unwrap();
        assert_eq!(p3, 3);
        reopened.commit().unwrap();
        reopened.checkpoint().unwrap();
        cleanup(&path);
    }

    #[test]
    fn recovery_replays_committed_wal_pages_after_reopen() {
        let path = temp_path("recovery");
        let payload = page_payload(PageType::BtreeLeaf, &[b"durable-row-text"], 0);
        let page;
        {
            let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            page = store.put_page(PageType::BtreeLeaf, &payload).unwrap();
            store.commit().unwrap();
            // Drop without checkpoint: the page lives only in the WAL.
            assert!(fs::metadata(wal_path_for(&path)).unwrap().len() > WAL_HEADER_LEN as u64);
        }
        let mut store = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&store.read_page(page).unwrap(), &payload));
        assert_eq!(store.superblock().last_commit_seq, 1);
        assert!(store.check(false).ok);
        store.checkpoint().unwrap();
        assert!(fs::metadata(wal_path_for(&path)).unwrap().len() == WAL_HEADER_LEN as u64);
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn torn_wal_tail_keeps_the_last_durable_commit() {
        let path = temp_path("torn");
        let good = page_payload(PageType::BtreeLeaf, &[b"good-commit"], 0);
        let page;
        {
            let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            page = store.put_page(PageType::BtreeLeaf, &good).unwrap();
            store.commit().unwrap();
            let bad = page_payload(PageType::BtreeLeaf, &[b"torn-commit"], 0);
            store.put_page(PageType::BtreeLeaf, &bad).unwrap();
            store.commit().unwrap();
        }
        // Truncate the WAL in the middle of the last commit's frames.
        let wal_path = wal_path_for(&path);
        let len = fs::metadata(&wal_path).unwrap().len();
        let wf = OpenOptions::new().write(true).open(&wal_path).unwrap();
        wf.set_len(len - 7).unwrap();
        wf.sync_data().unwrap();
        let store = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&store.read_page(page).unwrap(), &good));
        assert_eq!(store.superblock().last_commit_seq, 1);
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn plaintext_never_appears_in_file_or_wal() {
        let path = temp_path("zero-plaintext");
        let secret = b"SECRET-ROW-TEXT-THAT-MUST-NOT-LEAK";
        let payload = page_payload(PageType::BtreeLeaf, &[secret], 0);
        let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
        store.put_page(PageType::BtreeLeaf, &payload).unwrap();
        store.commit().unwrap();
        for file in [&path, &wal_path_for(&path)] {
            let bytes = fs::read(file).unwrap();
            assert!(
                !bytes.windows(secret.len()).any(|w| w == secret),
                "plaintext leaked in {}",
                file.display()
            );
        }
        store.checkpoint().unwrap();
        let bytes = fs::read(&path).unwrap();
        assert!(!bytes.windows(secret.len()).any(|w| w == secret));
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn tamper_wrong_key_and_page_swap_are_detected() {
        let path = temp_path("tamper");
        let page;
        {
            let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            let p1 = page_payload(PageType::BtreeLeaf, &[b"first-page"], 0);
            let p2 = page_payload(PageType::Catalog, &[b"second-page"], 0);
            page = store.put_page(PageType::BtreeLeaf, &p1).unwrap();
            store.put_page(PageType::Catalog, &p2).unwrap();
            store.commit().unwrap();
            store.checkpoint().unwrap();
        }
        // Wrong house key is KEY_WRONG.
        let err = Store::open(&path, &[0x43u8; 32]).err().unwrap();
        assert_eq!(err.code, "KEY_WRONG");

        // Tamper with the ciphertext bytes of page 2.
        let page_size = jawnql_page::DEFAULT_PAGE_SIZE as u64;
        let mut bytes = fs::read(&path).unwrap();
        let at = (page * page_size + 40) as usize;
        bytes[at] ^= 0x01;
        fs::write(&path, &bytes).unwrap();
        let store = Store::open(&path, &house_key()).unwrap();
        let err = store.read_page(page).unwrap_err();
        assert_eq!(err.code, "PAGE_AAD_MISMATCH");
        let report = store.check(false);
        assert!(!report.ok);
        assert_eq!(report.first_failure.unwrap().code, "PAGE_AAD_MISMATCH");
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn page_swap_between_numbers_fails_authentication() {
        let path = temp_path("swap");
        let page_size = jawnql_page::DEFAULT_PAGE_SIZE;
        {
            let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            let p1 = page_payload(PageType::BtreeLeaf, &[b"one"], 0);
            let p2 = page_payload(PageType::BtreeLeaf, &[b"two"], 0);
            store.put_page(PageType::BtreeLeaf, &p1).unwrap();
            store.put_page(PageType::BtreeLeaf, &p2).unwrap();
            store.commit().unwrap();
            store.checkpoint().unwrap();
        }
        // Move page 2's frame to page 3's slot.
        let mut bytes = fs::read(&path).unwrap();
        let p2 = bytes[2 * page_size..3 * page_size].to_vec();
        bytes[3 * page_size..4 * page_size].copy_from_slice(&p2);
        fs::write(&path, &bytes).unwrap();
        let store = Store::open(&path, &house_key()).unwrap();
        let err = store.read_page(3).unwrap_err();
        assert_eq!(err.code, "PAGE_AAD_MISMATCH");
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn rekey_rewraps_deks_for_new_house_key_and_epoch() {
        let path = temp_path("rekey");
        let old_key = [0x11u8; 32];
        let new_key = [0x22u8; 32];
        let payload = page_payload(PageType::BtreeLeaf, &[b"rekeyed"], 0);
        let page;
        {
            let mut store = Store::create(&path, &old_key, 0, StoreOptions::default()).unwrap();
            page = store.put_page(PageType::BtreeLeaf, &payload).unwrap();
            store.commit().unwrap();
            store.checkpoint().unwrap();
            store.rekey(&new_key, 1).unwrap();
        }
        assert_eq!(Store::open(&path, &old_key).err().unwrap().code, "KEY_WRONG");
        let store = Store::open(&path, &new_key).unwrap();
        assert!(same_payload(&store.read_page(page).unwrap(), &payload));
        // Idempotent checkpoint still works after rekey.
        drop(store);
        let mut store = Store::open(&path, &new_key).unwrap();
        assert!(store.check(false).ok);
        store.checkpoint().unwrap();
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn backup_and_restore_verify_with_check() {
        let path = temp_path("backup-src");
        let dest = temp_path("backup-dst");
        let restored = temp_path("restored");
        let payload = page_payload(PageType::BtreeLeaf, &[b"backup-row-text"], 0);
        let page;
        {
            let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            page = store.put_page(PageType::BtreeLeaf, &payload).unwrap();
            store.commit().unwrap();
            store.checkpoint().unwrap();
            let report = store.backup(&dest).unwrap();
            assert_eq!(report.pages, 3);
            assert_eq!(report.snapshot_seq, 1);
            assert!(report.bytes > 0);
            let raw = fs::read(&dest).unwrap();
            assert!(!raw
                .windows(b"backup-row-text".len())
                .any(|w| w == b"backup-row-text"));
        }
        let report = Store::restore(&dest, &restored, &house_key()).unwrap();
        assert!(report.verified);
        assert_eq!(report.pages, 3);
        let store = Store::open(&restored, &house_key()).unwrap();
        assert!(same_payload(&store.read_page(page).unwrap(), &payload));
        assert!(store.check(false).ok);
        drop(store);
        cleanup(&path);
        cleanup(&dest);
        cleanup(&restored);
    }

    #[test]
    fn compact_rewrites_pages_under_current_policy() {
        let path = temp_path("compact");
        let payload = page_payload(PageType::BtreeLeaf, &[b"compact-row"], 0);
        let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
        let page = store.put_page(PageType::BtreeLeaf, &payload).unwrap();
        store.commit().unwrap();
        store.checkpoint().unwrap();
        let report = store.compact().unwrap();
        assert_eq!(report.pages_before, 3);
        assert_eq!(report.pages_after, 3);
        assert!(same_payload(&store.read_page(page).unwrap(), &payload));
        assert!(store.check(false).ok);
        drop(store);
        // Regression: the compacted file must reopen cleanly (slot 0 carries a
        // readable boot envelope after both slots are rewritten).
        let reopened = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&reopened.read_page(page).unwrap(), &payload));
        assert!(reopened.check(false).ok);
        drop(reopened);
        cleanup(&path);
    }

    #[test]
    fn torn_slot_zero_boot_envelope_falls_back_to_slot_one() {
        let path = temp_path("torn-slot-zero");
        let payload = page_payload(PageType::BtreeLeaf, &[b"slot-one-fallback"], 0);
        {
            let mut store =
                Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            store.put_page(PageType::BtreeLeaf, &payload).unwrap();
            store.commit().unwrap();
            // Checkpoint writes generation 2 into slot 1, leaving slot 0 at
            // generation 1.
            store.checkpoint().unwrap();
        }
        // Zero slot 0's 120-byte boot envelope (a torn slot 0 write).
        let mut bytes = fs::read(&path).unwrap();
        for b in &mut bytes[0..BOOT_ENVELOPE_LEN] {
            *b = 0;
        }
        fs::write(&path, &bytes).unwrap();
        // Open probes page sizes and finds the valid slot 1 at offset page_size.
        let store = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&store.read_page(2).unwrap(), &payload));
        assert_eq!(store.superblock().last_commit_seq, 1);
        assert!(store.check(false).ok);
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn codec_policy_compresses_compressible_pages_only() {
        let path = temp_path("codec");
        let text = b"the quick brown fox jumps over the lazy dog; ".repeat(100);
        let payload = page_payload(PageType::BtreeLeaf, &[&text], 0);
        let options = StoreOptions {
            page_size: jawnql_page::DEFAULT_PAGE_SIZE,
            cipher_suite: 1,
            codec_id: 2, // zstd level 1 via the policy
            cache_limit_bytes: DEFAULT_CACHE_LIMIT_BYTES,
        };
        let mut store = Store::create(&path, &house_key(), 0, options).unwrap();
        let page = store.put_page(PageType::BtreeLeaf, &payload).unwrap();
        store.commit().unwrap();
        store.checkpoint().unwrap();
        assert!(same_payload(&store.read_page(page).unwrap(), &payload));
        // The stored frame on disk is shorter than the raw 8 KiB payload when
        // compressed: the frame's stored_len reflects the compressed page.
        let mut file = File::open(&path).unwrap();
        let mut buf = vec![0u8; jawnql_page::DEFAULT_PAGE_SIZE];
        file.seek(SeekFrom::Start(page * jawnql_page::DEFAULT_PAGE_SIZE as u64))
            .unwrap();
        file.read_exact(&mut buf).unwrap();
        let (header, _) = decode_frame(&buf).unwrap();
        assert!(
            (header.stored_len as usize) < jawnql_page::DEFAULT_PAGE_SIZE - 256,
            "compressed page frame should be much smaller than 8 KiB, got {}",
            header.stored_len
        );

        // An incompressible payload stays raw (frame stored_len ~ page size).
        let mut noise = vec![0u8; 8000];
        let mut state = 0x9E37_79B9_7F4A_7C15u64;
        for b in noise.iter_mut() {
            state ^= state >> 12;
            state ^= state << 25;
            state ^= state >> 27;
            *b = (state.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 56) as u8;
        }
        let noise_page = store.put_page(PageType::BtreeLeaf, &page_payload(PageType::BtreeLeaf, &[&noise], 0)).unwrap();
        store.commit().unwrap();
        store.checkpoint().unwrap();
        let mut buf2 = vec![0u8; jawnql_page::DEFAULT_PAGE_SIZE];
        let mut file2 = File::open(&path).unwrap();
        file2
            .seek(SeekFrom::Start(noise_page * jawnql_page::DEFAULT_PAGE_SIZE as u64))
            .unwrap();
        file2.read_exact(&mut buf2).unwrap();
        let (header2, _) = decode_frame(&buf2).unwrap();
        assert!(
            (header2.stored_len as usize) > jawnql_page::DEFAULT_PAGE_SIZE - 512,
            "incompressible page should stay near 8 KiB, got {}",
            header2.stored_len
        );
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn update_page_and_checkpoint_generation_advance() {
        let path = temp_path("update");
        let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
        let p1 = page_payload(PageType::BtreeLeaf, &[b"before"], 0);
        let page = store.put_page(PageType::BtreeLeaf, &p1).unwrap();
        store.commit().unwrap();
        store.checkpoint().unwrap();
        let gen1 = store.generation();
        let p2 = page_payload(PageType::BtreeLeaf, &[b"after"], 0);
        store.update_page(page, PageType::BtreeLeaf, &p2).unwrap();
        store.commit().unwrap();
        store.checkpoint().unwrap();
        assert!(store.generation() > gen1);
        assert!(same_payload(&store.read_page(page).unwrap(), &p2));
        // Updating a page outside the data range is refused.
        let err = store.update_page(99, PageType::Meta, &p2).unwrap_err();
        assert_eq!(err.code, "FORMAT");
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn crash_before_wal_write_leaves_no_commit() {
        let path = temp_path("crash-before-wal");
        let payload = page_payload(PageType::BtreeLeaf, &[b"never-durable"], 0);
        {
            let mut store =
                Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            store.put_page(PageType::BtreeLeaf, &payload).unwrap();
            store.crash_at = Some(CrashPoint::BeforeWalWrite);
            assert_eq!(
                store.commit().err().unwrap().code,
                "CRASH_INJECTED",
                "the injected crash fires before the WAL write"
            );
            // Drop without checkpoint: equivalent to the process dying.
        }
        let store = Store::open(&path, &house_key()).unwrap();
        assert_eq!(store.superblock().page_count, 2);
        assert_eq!(store.superblock().last_commit_seq, 0);
        assert_eq!(store.read_page(2).err().unwrap().code, "FORMAT");
        assert!(store.check(false).ok);
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn crash_partial_wal_batch_keeps_previous_commit() {
        let path = temp_path("crash-wal-partial");
        let good = page_payload(PageType::BtreeLeaf, &[b"first-commit"], 0);
        let bad = page_payload(PageType::BtreeLeaf, &[b"second-commit"], 0);
        {
            let mut store =
                Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            let page = store.put_page(PageType::BtreeLeaf, &good).unwrap();
            store.commit().unwrap();
            store.update_page(page, PageType::BtreeLeaf, &bad).unwrap();
            store.crash_at = Some(CrashPoint::AfterWalBytes(40));
            assert_eq!(
                store.commit().err().unwrap().code,
                "CRASH_INJECTED",
                "the torn batch append fails"
            );
        }
        let store = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&store.read_page(2).unwrap(), &good));
        assert_eq!(store.superblock().last_commit_seq, 1);
        assert!(store.check(false).ok);
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn crash_mid_checkpoint_pages_recovers_from_wal() {
        let path = temp_path("crash-checkpoint-pages");
        let payload = page_payload(PageType::BtreeLeaf, &[b"mid-checkpoint-row"], 0);
        {
            let mut store =
                Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            store.put_page(PageType::BtreeLeaf, &payload).unwrap();
            store.commit().unwrap();
            store.crash_at = Some(CrashPoint::AfterCheckpointPages);
            assert_eq!(
                store.checkpoint().err().unwrap().code,
                "CRASH_INJECTED",
                "the crash fires after the page writes, before the superblock"
            );
        }
        let mut store = Store::open(&path, &house_key()).unwrap();
        assert_eq!(store.superblock().last_commit_seq, 1);
        assert_eq!(store.superblock().page_count, 3);
        assert!(same_payload(&store.read_page(2).unwrap(), &payload));
        assert!(store.check(false).ok);
        store.checkpoint().unwrap();
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn crash_torn_superblock_slot_falls_back_to_previous_generation() {
        let path = temp_path("crash-torn-slot");
        let first = page_payload(PageType::BtreeLeaf, &[b"generation-two"], 0);
        let second = page_payload(PageType::BtreeLeaf, &[b"generation-three"], 0);
        {
            let mut store =
                Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            let page = store.put_page(PageType::BtreeLeaf, &first).unwrap();
            store.commit().unwrap();
            store.checkpoint().unwrap();
            store.update_page(page, PageType::BtreeLeaf, &second).unwrap();
            store.commit().unwrap();
            store.crash_at = Some(CrashPoint::TornSuperblockSlot);
            assert_eq!(
                store.checkpoint().err().unwrap().code,
                "CRASH_INJECTED",
                "the new superblock slot is torn"
            );
        }
        let mut store = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&store.read_page(2).unwrap(), &second));
        assert_eq!(store.superblock().last_commit_seq, 2);
        assert!(store.check(false).ok);
        store.checkpoint().unwrap();
        drop(store);
        let reopened = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&reopened.read_page(2).unwrap(), &second));
        assert!(reopened.check(false).ok);
        drop(reopened);
        cleanup(&path);
    }

    #[test]
    fn crash_after_superblock_before_wal_truncate_replays_idempotently() {
        let path = temp_path("crash-before-wal-truncate");
        let payload = page_payload(PageType::BtreeLeaf, &[b"idempotent-replay"], 0);
        {
            let mut store =
                Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            store.put_page(PageType::BtreeLeaf, &payload).unwrap();
            store.commit().unwrap();
            store.crash_at = Some(CrashPoint::AfterSuperblockBeforeWalTruncate);
            assert_eq!(
                store.checkpoint().err().unwrap().code,
                "CRASH_INJECTED",
                "the crash fires after the superblock write, before WAL truncation"
            );
        }
        let wal_before = fs::metadata(wal_path_for(&path)).unwrap().len();
        assert!(wal_before > WAL_HEADER_LEN as u64, "the WAL was not truncated");
        let mut store = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&store.read_page(2).unwrap(), &payload));
        assert_eq!(store.superblock().last_commit_seq, 1);
        assert!(store.check(false).ok);
        // A fresh checkpoint recycles the untruncated WAL.
        store.checkpoint().unwrap();
        assert_eq!(
            fs::metadata(wal_path_for(&path)).unwrap().len(),
            WAL_HEADER_LEN as u64
        );
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn checkpoint_recycle_reopen_append_is_not_lost() {
        // Regression (job 00000811): checkpoint truncates the WAL to its
        // header and persists checkpoint_lsn = wal_lsn. A header-only WAL
        // scans to LSN 0 on reopen, so open must floor wal_lsn at
        // max(scanned, checkpoint_lsn); otherwise post-reopen frames reuse
        // LSNs at or below checkpoint_lsn and recovery skips them as
        // already checkpointed, losing a cleanly committed batch.
        let path = temp_path("lsn-reset");
        let first = page_payload(PageType::BtreeLeaf, &[b"batch-1"], 0);
        let page = {
            let mut store =
                Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
            let page = store.put_page(PageType::BtreeLeaf, &first).unwrap();
            store.commit().unwrap();
            for cell in [&b"batch-2"[..], b"batch-3"] {
                let payload = page_payload(PageType::BtreeLeaf, &[cell], 0);
                store.update_page(page, PageType::BtreeLeaf, &payload).unwrap();
                store.commit().unwrap();
            }
            let cp = store.checkpoint().unwrap();
            assert!(cp.wal_recycled);
            assert!(cp.lsn > 0, "checkpoint persists a non-zero high-water LSN");
            assert_eq!(
                fs::metadata(wal_path_for(&path)).unwrap().len(),
                WAL_HEADER_LEN as u64,
                "checkpoint recycled the WAL to its header"
            );
            assert_eq!(store.superblock().last_commit_seq, 3);
            page
        };
        // Reopen the recycled store: the append counter is floored at the
        // persisted checkpoint LSN, never reset below it.
        let after = page_payload(PageType::BtreeLeaf, &[b"after-recycle"], 0);
        let info = {
            let mut store = Store::open(&path, &house_key()).unwrap();
            let floor = store.superblock().checkpoint_lsn;
            assert!(floor > 0);
            assert_eq!(
                store.last_lsn(),
                floor,
                "reopened wal_lsn must not regress below checkpoint_lsn"
            );
            store.update_page(page, PageType::BtreeLeaf, &after).unwrap();
            let info = store.commit().unwrap();
            assert!(info.lsn > floor, "new frames continue past the floor");
            assert_eq!(info.commit_seq, 4);
            info
            // Drop without checkpoint: the new batch lives only in the WAL.
        };
        // The next reopen must recover the post-recycle batch, not skip it.
        let reopened = Store::open(&path, &house_key()).unwrap();
        assert!(same_payload(&reopened.read_page(page).unwrap(), &after));
        assert_eq!(reopened.superblock().last_commit_seq, 4);
        assert!(reopened.last_lsn() >= info.lsn);
        assert!(reopened.check(false).ok);
        drop(reopened);
        cleanup(&path);
    }

    #[test]
    fn cache_stats_report_hits_misses_and_resize_evicts_clean_pages() {
        let path = temp_path("cache-stats");
        let payload = page_payload(PageType::BtreeLeaf, &[b"cache-row"], 0);
        let mut store = Store::create(&path, &house_key(), 0, StoreOptions::default()).unwrap();
        store.put_page(PageType::BtreeLeaf, &payload).unwrap();
        store.commit().unwrap();
        store.checkpoint().unwrap();
        let base = store.cache_stats();
        assert_eq!(base.pages, 0, "checkpoint clears the page cache");
        assert_eq!(base.limit_bytes, DEFAULT_CACHE_LIMIT_BYTES);

        store.read_page(2).unwrap();
        let after_miss = store.cache_stats();
        assert_eq!(after_miss.misses, base.misses + 1, "a cold read is a miss");
        assert_eq!(after_miss.pages, 1, "the read page is cached");
        assert!(after_miss.used_bytes > 0);
        store.read_page(2).unwrap();
        let after_hit = store.cache_stats();
        assert_eq!(after_hit.hits, base.hits + 1, "the second read is a hit");

        store.set_cache_limit_bytes(8);
        let shrunk = store.cache_stats();
        assert_eq!(shrunk.limit_bytes, 8);
        assert_eq!(shrunk.used_bytes, 0, "a smaller limit evicts clean pages");
        assert!(shrunk.evictions > after_hit.evictions);
        drop(store);
        cleanup(&path);
    }

    #[test]
    fn commit_over_cache_limit_checkpoints_and_recycles_the_wal() {
        let path = temp_path("cache-over-cap");
        let payload = page_payload(PageType::BtreeLeaf, &[b"over-cap-row"], 0);
        let options = StoreOptions { cache_limit_bytes: 8, ..StoreOptions::default() };
        let mut store = Store::create(&path, &house_key(), 0, options).unwrap();
        assert_eq!(store.cache_limit_bytes(), 8);
        store.put_page(PageType::BtreeLeaf, &payload).unwrap();
        let info = store.commit().unwrap();
        let stats = store.cache_stats();
        assert_eq!(stats.over_cap_checkpoints, 1, "commit checkpointed over the cap");
        assert_eq!(stats.dirty_pages, 0, "dirty pages were flushed");
        assert_eq!(stats.dirty_bytes, 0);
        assert_eq!(info.generation, store.generation());
        assert_eq!(
            fs::metadata(wal_path_for(&path)).unwrap().len(),
            WAL_HEADER_LEN as u64,
            "the over-cap checkpoint recycled the WAL"
        );
        assert!(same_payload(&store.read_page(2).unwrap(), &payload));
        assert!(store.check(false).ok);
        drop(store);
        cleanup(&path);
    }
}
