//! jawnql-wal: the encrypted redo write-ahead log format and recovery logic.
//!
//! Implements the record frame, the canonical TLV payload and the commit
//! ordering from `docs/jawnql-format.md` §8.1–8.3. Like `jawnql-page` it stays
//! free of the crypto crate: callers seal the TLV payload with the AAD built by
//! [`wal_aad`] and hand the ciphertext+tag to [`encode_frame`]; recovery passes
//! the authenticated plaintext back into [`decode_payload`].
//!
//! Stable error codes match §10.3: `FORMAT`, `WAL_CORRUPT`.

use std::fmt;

pub mod group_commit;

pub use group_commit::{
    CheckpointMetrics, CheckpointPolicy, CheckpointReason, CheckpointState, CheckpointTracker,
    GroupCommitBatch, GroupCommitMetrics, GroupCommitSequencer,
};

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-wal";
/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// WAL file boot magic (§8.1).
pub const WAL_MAGIC: &[u8; 8] = b"JAWNQLWL";
/// WAL format version.
pub const WAL_VERSION: u16 = 1;
/// Length of the clear WAL record header.
pub const RECORD_HEADER_LEN: usize = 24;
/// AEAD nonce length.
pub const NONCE_LEN: usize = 12;
/// AEAD tag length.
pub const TAG_LEN: usize = 16;
/// Frame flag bit 0: payload compressed (codec id recorded inside the TLV).
pub const RECORD_FLAG_COMPRESSED: u8 = 0x01;
/// Maximum stored ciphertext+tag length a frame can carry (`u16`).
pub const MAX_STORED_LEN: usize = u16::MAX as usize;

const AAD_DOMAIN: &[u8] = b"jawnql-wal-v1";

/// A stable WAL error carrying the §10.3 code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WalError {
    pub code: &'static str,
    pub message: String,
}

impl WalError {
    pub fn format(msg: impl Into<String>) -> Self {
        Self { code: "FORMAT", message: msg.into() }
    }

    pub fn corrupt(msg: impl Into<String>) -> Self {
        Self { code: "WAL_CORRUPT", message: msg.into() }
    }
}

impl fmt::Display for WalError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for WalError {}

/// WAL record types (§8.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum RecordType {
    Begin = 1,
    PageImage = 2,
    PageDelta = 3,
    Commit = 4,
    Abort = 5,
    CheckpointMarker = 6,
    Alloc = 7,
    Ddl = 8,
    ChangeFeed = 9,
}

impl RecordType {
    pub fn from_id(id: u8) -> Result<Self, WalError> {
        Ok(match id {
            1 => RecordType::Begin,
            2 => RecordType::PageImage,
            3 => RecordType::PageDelta,
            4 => RecordType::Commit,
            5 => RecordType::Abort,
            6 => RecordType::CheckpointMarker,
            7 => RecordType::Alloc,
            8 => RecordType::Ddl,
            9 => RecordType::ChangeFeed,
            other => {
                return Err(WalError::corrupt(format!(
                    "unknown WAL record type id {other}"
                )))
            }
        })
    }

    pub fn id(self) -> u8 {
        self as u8
    }

    pub fn name(self) -> &'static str {
        match self {
            RecordType::Begin => "begin",
            RecordType::PageImage => "page_image",
            RecordType::PageDelta => "page_delta",
            RecordType::Commit => "commit",
            RecordType::Abort => "abort",
            RecordType::CheckpointMarker => "checkpoint_marker",
            RecordType::Alloc => "alloc",
            RecordType::Ddl => "ddl",
            RecordType::ChangeFeed => "change_feed",
        }
    }
}

/// WAL record AEAD AAD (§7/§8.1):
/// `"jawnql-wal-v1" || wal_uuid(16) || lsn(u64 LE) || record_type(u8)`.
pub fn wal_aad(wal_uuid: &[u8; 16], lsn: u64, record_type: RecordType) -> Vec<u8> {
    let mut aad = Vec::with_capacity(AAD_DOMAIN.len() + 16 + 8 + 1);
    aad.extend_from_slice(AAD_DOMAIN);
    aad.extend_from_slice(wal_uuid);
    aad.extend_from_slice(&lsn.to_le_bytes());
    aad.push(record_type.id());
    aad
}

/// The clear 24-byte WAL record header (§8.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RecordHeader {
    pub nonce: [u8; NONCE_LEN],
    pub record_type: RecordType,
    pub flags: u8,
    pub stored_len: u16,
    pub lsn: u64,
}

impl RecordHeader {
    pub fn encode(&self) -> [u8; RECORD_HEADER_LEN] {
        let mut out = [0u8; RECORD_HEADER_LEN];
        out[0..12].copy_from_slice(&self.nonce);
        out[12] = self.record_type.id();
        out[13] = self.flags;
        out[14..16].copy_from_slice(&self.stored_len.to_le_bytes());
        out[16..24].copy_from_slice(&self.lsn.to_le_bytes());
        out
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, WalError> {
        if bytes.len() < RECORD_HEADER_LEN {
            return Err(WalError::corrupt(format!(
                "WAL record header needs {RECORD_HEADER_LEN} bytes, got {}",
                bytes.len()
            )));
        }
        let mut nonce = [0u8; NONCE_LEN];
        nonce.copy_from_slice(&bytes[0..12]);
        let record_type = RecordType::from_id(bytes[12])?;
        let flags = bytes[13];
        if flags & !RECORD_FLAG_COMPRESSED != 0 {
            return Err(WalError::corrupt(format!(
                "reserved WAL record flags set: 0x{flags:02x}"
            )));
        }
        let stored_len = u16::from_le_bytes([bytes[14], bytes[15]]);
        let lsn = u64::from_le_bytes([
            bytes[16], bytes[17], bytes[18], bytes[19], bytes[20], bytes[21], bytes[22], bytes[23],
        ]);
        Ok(Self { nonce, record_type, flags, stored_len, lsn })
    }
}

/// Encode one WAL record frame: 24-byte header + ciphertext+tag.
/// `ciphertext` must include the 16-byte tag and fit in a `u16` stored_len.
pub fn encode_frame(
    nonce: [u8; NONCE_LEN],
    record_type: RecordType,
    flags: u8,
    lsn: u64,
    ciphertext: &[u8],
) -> Result<Vec<u8>, WalError> {
    if flags & !RECORD_FLAG_COMPRESSED != 0 {
        return Err(WalError::format(format!(
            "reserved WAL record flags set: 0x{flags:02x}"
        )));
    }
    if ciphertext.len() < TAG_LEN {
        return Err(WalError::format(format!(
            "ciphertext {} bytes is shorter than the {TAG_LEN}-byte AEAD tag",
            ciphertext.len()
        )));
    }
    if ciphertext.len() > MAX_STORED_LEN {
        return Err(WalError::format(format!(
            "ciphertext {} bytes exceeds the {MAX_STORED_LEN}-byte WAL record limit",
            ciphertext.len()
        )));
    }
    let header = RecordHeader {
        nonce,
        record_type,
        flags,
        stored_len: ciphertext.len() as u16,
        lsn,
    };
    let mut out = Vec::with_capacity(RECORD_HEADER_LEN + ciphertext.len());
    out.extend_from_slice(&header.encode());
    out.extend_from_slice(ciphertext);
    Ok(out)
}

/// Read one WAL record frame at the start of `buf`. Returns the header, the
/// ciphertext+tag slice and the total frame length. A short or invalid header
/// or a truncated body is `WAL_CORRUPT`.
pub fn decode_frame(buf: &[u8]) -> Result<(RecordHeader, &[u8], usize), WalError> {
    let header = RecordHeader::decode(buf)?;
    let stored = header.stored_len as usize;
    if stored < TAG_LEN {
        return Err(WalError::corrupt(format!(
            "WAL stored_len {stored} is shorter than the {TAG_LEN}-byte tag"
        )));
    }
    let total = RECORD_HEADER_LEN + stored;
    if buf.len() < total {
        return Err(WalError::corrupt(format!(
            "WAL record truncated: needs {total} bytes, got {}",
            buf.len()
        )));
    }
    Ok((header, &buf[RECORD_HEADER_LEN..total], total))
}

/// A structurally valid frame found while scanning a WAL buffer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScannedFrame {
    pub offset: usize,
    pub length: usize,
    pub header: RecordHeader,
}

/// Result of a structural scan of a WAL buffer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WalScan {
    pub frames: Vec<ScannedFrame>,
    /// Offset of the first torn/invalid byte; the valid prefix is `[0, valid_end)`.
    pub valid_end: usize,
    /// Why the scan stopped, if it did not reach the end of the buffer.
    pub stopped: Option<String>,
}

/// Walk frame headers from `start` until the end of `buf` or the first torn or
/// malformed frame. AEAD verification is the caller's job (it needs the WAL
/// DEK): a frame whose tag fails ends the valid prefix exactly like a torn one.
pub fn scan_frames(buf: &[u8], start: usize) -> WalScan {
    let mut frames = Vec::new();
    let mut offset = start;
    let mut stopped = None;
    while offset < buf.len() {
        match decode_frame(&buf[offset..]) {
            Ok((header, _, total)) => {
                frames.push(ScannedFrame { offset, length: total, header });
                offset += total;
            }
            Err(e) => {
                stopped = Some(e.message);
                break;
            }
        }
    }
    WalScan { frames, valid_end: offset, stopped }
}

/// Canonical TLV payload of a WAL record (§8.1). Tags are in ascending order
/// and unknown tags are rejected, matching the superblock TLV rule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RecordPayload {
    Begin { txn_id: u64, snapshot_seq: u64, isolation_flags: u8 },
    PageImage { txn_id: u64, page_number: u64, image: Vec<u8> },
    PageDelta { txn_id: u64, page_number: u64, delta: Vec<u8> },
    Commit { txn_id: u64, commit_seq: u64, hlc: u64 },
    Abort { txn_id: u64 },
    CheckpointMarker { checkpoint_lsn: u64, oldest_snapshot_seq: u64 },
    Alloc { txn_id: u64, runs: Vec<(u64, u64)> },
    Ddl { txn_id: u64, body: Vec<u8> },
    ChangeFeed { txn_id: u64, body: Vec<u8> },
}

impl RecordPayload {
    pub fn record_type(&self) -> RecordType {
        match self {
            RecordPayload::Begin { .. } => RecordType::Begin,
            RecordPayload::PageImage { .. } => RecordType::PageImage,
            RecordPayload::PageDelta { .. } => RecordType::PageDelta,
            RecordPayload::Commit { .. } => RecordType::Commit,
            RecordPayload::Abort { .. } => RecordType::Abort,
            RecordPayload::CheckpointMarker { .. } => RecordType::CheckpointMarker,
            RecordPayload::Alloc { .. } => RecordType::Alloc,
            RecordPayload::Ddl { .. } => RecordType::Ddl,
            RecordPayload::ChangeFeed { .. } => RecordType::ChangeFeed,
        }
    }

    pub fn txn_id(&self) -> Option<u64> {
        match self {
            RecordPayload::Begin { txn_id, .. }
            | RecordPayload::PageImage { txn_id, .. }
            | RecordPayload::PageDelta { txn_id, .. }
            | RecordPayload::Commit { txn_id, .. }
            | RecordPayload::Abort { txn_id }
            | RecordPayload::Alloc { txn_id, .. }
            | RecordPayload::Ddl { txn_id, .. }
            | RecordPayload::ChangeFeed { txn_id, .. } => Some(*txn_id),
            RecordPayload::CheckpointMarker { .. } => None,
        }
    }
}

const TAG_TXN_ID: u8 = 1;
const TAG_SNAPSHOT_SEQ: u8 = 2;
const TAG_ISOLATION_FLAGS: u8 = 3;
const TAG_PAGE_NUMBER: u8 = 4;
const TAG_BODY: u8 = 5;
const TAG_COMMIT_SEQ: u8 = 6;
const TAG_HLC: u8 = 7;
const TAG_CHECKPOINT_LSN: u8 = 8;
const TAG_OLDEST_SNAPSHOT_SEQ: u8 = 9;
const TAG_RUNS: u8 = 10;

fn put_u64(out: &mut Vec<u8>, tag: u8, v: u64) {
    out.push(tag);
    out.extend_from_slice(&8u64.to_le_bytes());
    out.extend_from_slice(&v.to_le_bytes());
}

fn put_bytes(out: &mut Vec<u8>, tag: u8, bytes: &[u8]) {
    out.push(tag);
    out.extend_from_slice(&(bytes.len() as u64).to_le_bytes());
    out.extend_from_slice(bytes);
}

fn put_u8(out: &mut Vec<u8>, tag: u8, v: u8) {
    out.push(tag);
    out.extend_from_slice(&1u64.to_le_bytes());
    out.push(v);
}

/// Encode a record payload in canonical ascending-tag TLV order.
pub fn encode_payload(payload: &RecordPayload) -> Vec<u8> {
    let mut out = Vec::new();
    match payload {
        RecordPayload::Begin { txn_id, snapshot_seq, isolation_flags } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
            put_u64(&mut out, TAG_SNAPSHOT_SEQ, *snapshot_seq);
            put_u8(&mut out, TAG_ISOLATION_FLAGS, *isolation_flags);
        }
        RecordPayload::PageImage { txn_id, page_number, image } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
            put_u64(&mut out, TAG_PAGE_NUMBER, *page_number);
            put_bytes(&mut out, TAG_BODY, image);
        }
        RecordPayload::PageDelta { txn_id, page_number, delta } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
            put_u64(&mut out, TAG_PAGE_NUMBER, *page_number);
            put_bytes(&mut out, TAG_BODY, delta);
        }
        RecordPayload::Commit { txn_id, commit_seq, hlc } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
            put_u64(&mut out, TAG_COMMIT_SEQ, *commit_seq);
            put_u64(&mut out, TAG_HLC, *hlc);
        }
        RecordPayload::Abort { txn_id } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
        }
        RecordPayload::CheckpointMarker { checkpoint_lsn, oldest_snapshot_seq } => {
            put_u64(&mut out, TAG_CHECKPOINT_LSN, *checkpoint_lsn);
            put_u64(&mut out, TAG_OLDEST_SNAPSHOT_SEQ, *oldest_snapshot_seq);
        }
        RecordPayload::Alloc { txn_id, runs } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
            let mut bytes = Vec::with_capacity(runs.len() * 16);
            for (start, len) in runs {
                bytes.extend_from_slice(&start.to_le_bytes());
                bytes.extend_from_slice(&len.to_le_bytes());
            }
            put_bytes(&mut out, TAG_RUNS, &bytes);
        }
        RecordPayload::Ddl { txn_id, body } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
            put_bytes(&mut out, TAG_BODY, body);
        }
        RecordPayload::ChangeFeed { txn_id, body } => {
            put_u64(&mut out, TAG_TXN_ID, *txn_id);
            put_bytes(&mut out, TAG_BODY, body);
        }
    }
    out
}

struct TlvReader<'a> {
    buf: &'a [u8],
    at: usize,
    last_tag: u8,
}

impl<'a> TlvReader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, at: 0, last_tag: 0 }
    }

    fn next(&mut self) -> Result<Option<(u8, &'a [u8])>, WalError> {
        if self.at >= self.buf.len() {
            return Ok(None);
        }
        let tag = self.buf[self.at];
        self.at += 1;
        if tag <= self.last_tag {
            return Err(WalError::corrupt(format!(
                "WAL TLV tag {tag} not in ascending order"
            )));
        }
        self.last_tag = tag;
        if self.at + 8 > self.buf.len() {
            return Err(WalError::corrupt("WAL TLV length truncated"));
        }
        let len = u64::from_le_bytes(
            self.buf[self.at..self.at + 8].try_into().unwrap(),
        ) as usize;
        self.at += 8;
        if self.at + len > self.buf.len() {
            return Err(WalError::corrupt("WAL TLV value truncated"));
        }
        let val = &self.buf[self.at..self.at + len];
        self.at += len;
        Ok(Some((tag, val)))
    }
}

fn read_u64(tag: u8, val: &[u8]) -> Result<u64, WalError> {
    if val.len() != 8 {
        return Err(WalError::corrupt(format!(
            "WAL TLV tag {tag} wants 8 bytes, got {}",
            val.len()
        )));
    }
    Ok(u64::from_le_bytes(val.try_into().unwrap()))
}

fn read_u8(tag: u8, val: &[u8]) -> Result<u8, WalError> {
    if val.len() != 1 {
        return Err(WalError::corrupt(format!(
            "WAL TLV tag {tag} wants 1 byte, got {}",
            val.len()
        )));
    }
    Ok(val[0])
}

/// Decode a canonical TLV payload for the given record type. Unknown, missing
/// or out-of-order tags are `WAL_CORRUPT`.
pub fn decode_payload(record_type: RecordType, buf: &[u8]) -> Result<RecordPayload, WalError> {
    let mut r = TlvReader::new(buf);
    let mut txn_id: Option<u64> = None;
    let mut snapshot_seq: Option<u64> = None;
    let mut isolation_flags: Option<u8> = None;
    let mut page_number: Option<u64> = None;
    let mut body: Option<Vec<u8>> = None;
    let mut commit_seq: Option<u64> = None;
    let mut hlc: Option<u64> = None;
    let mut checkpoint_lsn: Option<u64> = None;
    let mut oldest_snapshot_seq: Option<u64> = None;
    let mut runs: Option<Vec<(u64, u64)>> = None;
    while let Some((tag, val)) = r.next()? {
        match tag {
            TAG_TXN_ID => txn_id = Some(read_u64(tag, val)?),
            TAG_SNAPSHOT_SEQ => snapshot_seq = Some(read_u64(tag, val)?),
            TAG_ISOLATION_FLAGS => isolation_flags = Some(read_u8(tag, val)?),
            TAG_PAGE_NUMBER => page_number = Some(read_u64(tag, val)?),
            TAG_BODY => body = Some(val.to_vec()),
            TAG_COMMIT_SEQ => commit_seq = Some(read_u64(tag, val)?),
            TAG_HLC => hlc = Some(read_u64(tag, val)?),
            TAG_CHECKPOINT_LSN => checkpoint_lsn = Some(read_u64(tag, val)?),
            TAG_OLDEST_SNAPSHOT_SEQ => oldest_snapshot_seq = Some(read_u64(tag, val)?),
            TAG_RUNS => {
                if val.len() % 16 != 0 {
                    return Err(WalError::corrupt("WAL alloc runs are not 16-byte pairs"));
                }
                let mut v = Vec::with_capacity(val.len() / 16);
                for chunk in val.chunks_exact(16) {
                    v.push((
                        u64::from_le_bytes(chunk[0..8].try_into().unwrap()),
                        u64::from_le_bytes(chunk[8..16].try_into().unwrap()),
                    ));
                }
                runs = Some(v);
            }
            other => {
                return Err(WalError::corrupt(format!(
                    "unknown WAL TLV tag {other}"
                )))
            }
        }
    }
    let need_txn = |what: &str| -> Result<u64, WalError> {
        txn_id.ok_or_else(|| WalError::corrupt(format!("WAL {what} record without txn_id")))
    };
    match record_type {
        RecordType::Begin => Ok(RecordPayload::Begin {
            txn_id: need_txn("begin")?,
            snapshot_seq: snapshot_seq
                .ok_or_else(|| WalError::corrupt("WAL begin record without snapshot_seq"))?,
            isolation_flags: isolation_flags.unwrap_or(0),
        }),
        RecordType::PageImage => Ok(RecordPayload::PageImage {
            txn_id: need_txn("page_image")?,
            page_number: page_number
                .ok_or_else(|| WalError::corrupt("WAL page_image without page_number"))?,
            image: body
                .ok_or_else(|| WalError::corrupt("WAL page_image without body"))?,
        }),
        RecordType::PageDelta => Ok(RecordPayload::PageDelta {
            txn_id: need_txn("page_delta")?,
            page_number: page_number
                .ok_or_else(|| WalError::corrupt("WAL page_delta without page_number"))?,
            delta: body
                .ok_or_else(|| WalError::corrupt("WAL page_delta without body"))?,
        }),
        RecordType::Commit => Ok(RecordPayload::Commit {
            txn_id: need_txn("commit")?,
            commit_seq: commit_seq
                .ok_or_else(|| WalError::corrupt("WAL commit without commit_seq"))?,
            hlc: hlc.unwrap_or(0),
        }),
        RecordType::Abort => Ok(RecordPayload::Abort { txn_id: need_txn("abort")? }),
        RecordType::CheckpointMarker => Ok(RecordPayload::CheckpointMarker {
            checkpoint_lsn: checkpoint_lsn
                .ok_or_else(|| WalError::corrupt("WAL checkpoint_marker without checkpoint_lsn"))?,
            oldest_snapshot_seq: oldest_snapshot_seq.unwrap_or(0),
        }),
        RecordType::Alloc => Ok(RecordPayload::Alloc {
            txn_id: need_txn("alloc")?,
            runs: runs.unwrap_or_default(),
        }),
        RecordType::Ddl => Ok(RecordPayload::Ddl {
            txn_id: need_txn("ddl")?,
            body: body.ok_or_else(|| WalError::corrupt("WAL ddl without body"))?,
        }),
        RecordType::ChangeFeed => Ok(RecordPayload::ChangeFeed {
            txn_id: need_txn("change_feed")?,
            body: body
                .ok_or_else(|| WalError::corrupt("WAL change_feed without body"))?,
        }),
    }
}

/// One authenticated redo record in LSN order (the result of a recovery
/// prefix after the caller verified each frame's AEAD tag).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecodedRecord {
    pub lsn: u64,
    pub record_type: RecordType,
    pub flags: u8,
    pub payload: RecordPayload,
}

/// A committed transaction recovered from the WAL prefix, with its records in
/// LSN order and its `commit_seq`/`hlc` from the commit record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommittedTxn {
    pub txn_id: u64,
    pub commit_seq: u64,
    pub hlc: u64,
    pub records: Vec<DecodedRecord>,
}

/// Recovery plan from a verified WAL prefix (§8.3):
/// 1. only transactions with a `commit` record in the prefix survive (`abort`
///    or torn transactions are discarded);
/// 2. transactions are returned in `commit_seq` order;
/// 3. each transaction keeps its records in LSN order, without the begin/commit
///    envelope (data records only).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecoveryPlan {
    pub committed: Vec<CommittedTxn>,
    pub discarded_txns: Vec<u64>,
    pub last_commit_seq: u64,
}

pub fn plan_recovery(records: &[DecodedRecord]) -> Result<RecoveryPlan, WalError> {
    use std::collections::BTreeMap;
    let mut by_txn: BTreeMap<u64, Vec<&DecodedRecord>> = BTreeMap::new();
    let mut commits: BTreeMap<u64, (u64, u64, u64)> = BTreeMap::new(); // txn -> (lsn, commit_seq, hlc)
    let mut aborted: BTreeMap<u64, bool> = BTreeMap::new();
    let mut last_lsn = 0u64;
    for rec in records {
        if rec.lsn == 0 || rec.lsn <= last_lsn {
            return Err(WalError::corrupt(format!(
                "WAL LSNs are not strictly increasing ({} after {last_lsn})",
                rec.lsn
            )));
        }
        last_lsn = rec.lsn;
        if rec.record_type != rec.payload.record_type() {
            return Err(WalError::corrupt(
                "WAL record type does not match payload variant",
            ));
        }
        match &rec.payload {
            RecordPayload::Commit { txn_id, commit_seq, hlc } => {
                commits.insert(*txn_id, (rec.lsn, *commit_seq, *hlc));
            }
            RecordPayload::Abort { txn_id } => {
                aborted.insert(*txn_id, true);
            }
            RecordPayload::CheckpointMarker { .. } => {}
            RecordPayload::Begin { .. } => {}
            other => {
                if let Some(txn_id) = other.txn_id() {
                    by_txn.entry(txn_id).or_default().push(rec);
                }
            }
        }
    }
    if aborted.values().any(|&a| a) {
        // A txn that both committed and aborted is corrupt: keep the rule that
        // abort wins only when there is no commit.
        for txn in aborted.keys() {
            if commits.contains_key(txn) {
                return Err(WalError::corrupt(format!(
                    "transaction {txn} has both commit and abort records"
                )));
            }
        }
    }
    let mut discarded_txns: Vec<u64> = Vec::new();
    for txn in by_txn.keys() {
        if !commits.contains_key(txn) {
            discarded_txns.push(*txn);
        }
    }
    for txn in aborted.keys() {
        if !discarded_txns.contains(txn) {
            discarded_txns.push(*txn);
        }
    }
    discarded_txns.sort_unstable();
    let mut committed = Vec::with_capacity(commits.len());
    let mut last_commit_seq = 0u64;
    let mut seen_seq: BTreeMap<u64, u64> = BTreeMap::new();
    for (txn_id, (_commit_lsn, commit_seq, hlc)) in &commits {
        if *commit_seq == 0 {
            return Err(WalError::corrupt(format!(
                "transaction {txn_id} committed with commit_seq 0"
            )));
        }
        if let Some(prev) = seen_seq.insert(*commit_seq, *txn_id) {
            return Err(WalError::corrupt(format!(
                "commit_seq {commit_seq} used by transactions {prev} and {txn_id}"
            )));
        }
        let mut records: Vec<DecodedRecord> = by_txn
            .get(txn_id)
            .map(|v| v.iter().map(|r| (*r).clone()).collect())
            .unwrap_or_default();
        records.sort_by_key(|r| r.lsn);
        committed.push(CommittedTxn {
            txn_id: *txn_id,
            commit_seq: *commit_seq,
            hlc: *hlc,
            records,
        });
        if *commit_seq > last_commit_seq {
            last_commit_seq = *commit_seq;
        }
    }
    committed.sort_by_key(|t| t.commit_seq);
    Ok(RecoveryPlan { committed, discarded_txns, last_commit_seq })
}

/// Adaptive group-commit batch planning (§8.2). A batch shares one contiguous
/// write and one `fdatasync`; `max_records`/`max_bytes` bound its size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GroupCommitPolicy {
    pub max_records: usize,
    pub max_bytes: usize,
}

impl GroupCommitPolicy {
    pub fn default_policy() -> Self {
        Self { max_records: 64, max_bytes: 1 << 20 }
    }

    /// How many of the queued records (in order) go into the next batch: the
    /// prefix that fits within both limits, always at least one record so a
    /// single large record still commits.
    pub fn batch_len(&self, record_sizes: &[usize]) -> usize {
        if record_sizes.is_empty() {
            return 0;
        }
        let mut bytes = 0usize;
        let mut n = 0usize;
        for &size in record_sizes {
            if n >= self.max_records.max(1) {
                break;
            }
            if n > 0 && bytes + size > self.max_bytes {
                break;
            }
            bytes += size;
            n += 1;
        }
        n.max(1).min(record_sizes.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(lsn: u64, payload: &RecordPayload) -> Vec<u8> {
        let plain = encode_payload(payload);
        // Fake tag bytes (24 bytes: stored_len includes a 16-byte tag).
        let mut ct = plain.clone();
        ct.extend_from_slice(&[0xEEu8; TAG_LEN]);
        encode_frame(
            [lsn as u8; NONCE_LEN],
            payload.record_type(),
            0,
            lsn,
            &ct,
        )
        .unwrap()
    }

    fn rec(lsn: u64, payload: RecordPayload) -> DecodedRecord {
        DecodedRecord {
            lsn,
            record_type: payload.record_type(),
            flags: 0,
            payload,
        }
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-wal");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn record_type_ids_roundtrip() {
        for id in 1u8..=9 {
            let ty = RecordType::from_id(id).unwrap();
            assert_eq!(ty.id(), id);
            assert!(!ty.name().is_empty());
        }
        assert_eq!(RecordType::from_id(0).unwrap_err().code, "WAL_CORRUPT");
        assert_eq!(RecordType::from_id(10).unwrap_err().code, "WAL_CORRUPT");
    }

    #[test]
    fn wal_aad_matches_the_spec() {
        let uuid = [0x11u8; 16];
        let aad = wal_aad(&uuid, 0x0102030405060708, RecordType::PageImage);
        assert_eq!(&aad[0..13], b"jawnql-wal-v1");
        assert_eq!(&aad[13..29], &uuid);
        assert_eq!(&aad[29..37], &0x0102030405060708u64.to_le_bytes());
        assert_eq!(aad[37], 2);
        assert_eq!(aad.len(), 38);
    }

    #[test]
    fn frame_roundtrip_and_validation() {
        let ct = vec![0x55u8; 48];
        let bytes =
            encode_frame([7u8; NONCE_LEN], RecordType::PageImage, 0, 99, &ct).unwrap();
        assert_eq!(bytes.len(), RECORD_HEADER_LEN + ct.len());
        let (header, body, total) = decode_frame(&bytes).unwrap();
        assert_eq!(header.nonce, [7u8; NONCE_LEN]);
        assert_eq!(header.record_type, RecordType::PageImage);
        assert_eq!(header.lsn, 99);
        assert_eq!(header.stored_len as usize, ct.len());
        assert_eq!(body, &ct[..]);
        assert_eq!(total, bytes.len());

        // Short body is corrupt.
        assert_eq!(
            decode_frame(&bytes[..bytes.len() - 1]).unwrap_err().code,
            "WAL_CORRUPT"
        );
        // Unknown record type.
        let mut bad = bytes.clone();
        bad[12] = 99;
        assert_eq!(decode_frame(&bad).unwrap_err().code, "WAL_CORRUPT");
        // Reserved flag.
        let mut bad2 = bytes.clone();
        bad2[13] = 0x80;
        assert_eq!(decode_frame(&bad2).unwrap_err().code, "WAL_CORRUPT");
        // Too short ciphertext cannot be encoded.
        assert_eq!(
            encode_frame([0u8; NONCE_LEN], RecordType::Commit, 0, 1, &[0u8; 4])
                .unwrap_err()
                .code,
            "FORMAT"
        );
    }

    #[test]
    fn scan_stops_at_a_torn_tail() {
        let mut buf = Vec::new();
        buf.extend_from_slice(&frame(1, &RecordPayload::Begin {
            txn_id: 1,
            snapshot_seq: 0,
            isolation_flags: 0,
        }));
        buf.extend_from_slice(&frame(2, &RecordPayload::Commit {
            txn_id: 1,
            commit_seq: 1,
            hlc: 5,
        }));
        let good_end = buf.len();
        buf.extend_from_slice(&frame(3, &RecordPayload::Abort { txn_id: 2 }));
        buf.truncate(buf.len() - 3);
        let scan = scan_frames(&buf, 0);
        assert_eq!(scan.frames.len(), 2);
        assert_eq!(scan.valid_end, good_end);
        assert!(scan.stopped.is_some());
        assert_eq!(scan.frames[0].header.lsn, 1);
        assert_eq!(scan.frames[1].header.lsn, 2);
    }

    #[test]
    fn scan_from_a_checkpoint_lsn_offset() {
        let mut buf = Vec::new();
        for lsn in 1..=4 {
            buf.extend_from_slice(&frame(lsn, &RecordPayload::Abort { txn_id: lsn }));
        }
        let first_two = {
            let (_, _, total) = decode_frame(&buf).unwrap();
            let (_, _, t2) = decode_frame(&buf[total..]).unwrap();
            total + t2
        };
        let scan = scan_frames(&buf, first_two);
        assert_eq!(scan.frames.len(), 2);
        assert_eq!(scan.frames[0].header.lsn, 3);
        assert_eq!(scan.frames[1].header.lsn, 4);
        assert_eq!(scan.valid_end, buf.len());
    }

    #[test]
    fn every_payload_roundtrips_through_tlv() {
        let samples = vec![
            RecordPayload::Begin { txn_id: 9, snapshot_seq: 4, isolation_flags: 1 },
            RecordPayload::PageImage { txn_id: 9, page_number: 12, image: vec![1, 2, 3] },
            RecordPayload::PageDelta { txn_id: 9, page_number: 12, delta: vec![4, 5] },
            RecordPayload::Commit { txn_id: 9, commit_seq: 7, hlc: 0xABC },
            RecordPayload::Abort { txn_id: 9 },
            RecordPayload::CheckpointMarker { checkpoint_lsn: 5, oldest_snapshot_seq: 2 },
            RecordPayload::Alloc { txn_id: 9, runs: vec![(10, 3), (20, 1)] },
            RecordPayload::Ddl { txn_id: 9, body: b"create".to_vec() },
            RecordPayload::ChangeFeed { txn_id: 9, body: b"feed".to_vec() },
        ];
        for p in samples {
            let bytes = encode_payload(&p);
            let back = decode_payload(p.record_type(), &bytes).unwrap();
            assert_eq!(back, p);
        }
    }

    #[test]
    fn payload_tlv_rejects_unknown_and_bad_order() {
        let p = RecordPayload::Commit { txn_id: 1, commit_seq: 2, hlc: 3 };
        let bytes = encode_payload(&p);
        let mut unknown = bytes.clone();
        unknown.extend_from_slice(&[99u8]);
        unknown.extend_from_slice(&0u64.to_le_bytes());
        assert_eq!(
            decode_payload(RecordType::Commit, &unknown).unwrap_err().code,
            "WAL_CORRUPT"
        );
        // Swap the first two entries so tags are out of order.
        let mut out_of_order = Vec::new();
        let mut tag6 = vec![TAG_COMMIT_SEQ];
        tag6.extend_from_slice(&8u64.to_le_bytes());
        tag6.extend_from_slice(&2u64.to_le_bytes());
        let mut tag1 = vec![TAG_TXN_ID];
        tag1.extend_from_slice(&8u64.to_le_bytes());
        tag1.extend_from_slice(&1u64.to_le_bytes());
        out_of_order.extend_from_slice(&tag6);
        out_of_order.extend_from_slice(&tag1);
        assert_eq!(
            decode_payload(RecordType::Commit, &out_of_order).unwrap_err().code,
            "WAL_CORRUPT"
        );
        // Truncated value.
        assert_eq!(
            decode_payload(RecordType::Commit, &bytes[..bytes.len() - 2])
                .unwrap_err()
                .code,
            "WAL_CORRUPT"
        );
    }

    #[test]
    fn recovery_keeps_committed_txns_in_commit_order() {
        let records = vec![
            rec(1, RecordPayload::Begin { txn_id: 1, snapshot_seq: 0, isolation_flags: 0 }),
            rec(2, RecordPayload::PageImage { txn_id: 1, page_number: 2, image: vec![0xAA] }),
            rec(3, RecordPayload::Begin { txn_id: 2, snapshot_seq: 0, isolation_flags: 0 }),
            rec(4, RecordPayload::PageImage { txn_id: 2, page_number: 3, image: vec![0xBB] }),
            rec(5, RecordPayload::Commit { txn_id: 2, commit_seq: 2, hlc: 20 }),
            rec(6, RecordPayload::Commit { txn_id: 1, commit_seq: 1, hlc: 10 }),
            rec(7, RecordPayload::Begin { txn_id: 3, snapshot_seq: 2, isolation_flags: 0 }),
            rec(8, RecordPayload::PageDelta { txn_id: 3, page_number: 2, delta: vec![1] }),
        ];
        let plan = plan_recovery(&records).unwrap();
        assert_eq!(plan.commit_seq_order(), vec![1, 2]);
        assert_eq!(plan.last_commit_seq, 2);
        assert_eq!(plan.discarded_txns, vec![3]);
        assert_eq!(plan.committed[0].txn_id, 1);
        assert_eq!(plan.committed[0].hlc, 10);
        assert_eq!(plan.committed[0].records.len(), 1);
        assert_eq!(plan.committed[1].records[0].lsn, 4);
    }

    #[test]
    fn recovery_discards_aborted_and_rejects_duplicate_commit_seq() {
        let aborted = vec![
            rec(1, RecordPayload::Begin { txn_id: 1, snapshot_seq: 0, isolation_flags: 0 }),
            rec(2, RecordPayload::Abort { txn_id: 1 }),
        ];
        let plan = plan_recovery(&aborted).unwrap();
        assert!(plan.committed.is_empty());
        assert_eq!(plan.discarded_txns, vec![1]);

        let dup = vec![
            rec(1, RecordPayload::Commit { txn_id: 1, commit_seq: 5, hlc: 0 }),
            rec(2, RecordPayload::Commit { txn_id: 2, commit_seq: 5, hlc: 0 }),
        ];
        assert_eq!(plan_recovery(&dup).unwrap_err().code, "WAL_CORRUPT");

        let both = vec![
            rec(1, RecordPayload::Commit { txn_id: 1, commit_seq: 5, hlc: 0 }),
            rec(2, RecordPayload::Abort { txn_id: 1 }),
        ];
        assert_eq!(plan_recovery(&both).unwrap_err().code, "WAL_CORRUPT");

        let unordered = vec![
            rec(2, RecordPayload::Abort { txn_id: 1 }),
            rec(2, RecordPayload::Abort { txn_id: 2 }),
        ];
        assert_eq!(plan_recovery(&unordered).unwrap_err().code, "WAL_CORRUPT");
    }

    #[test]
    fn group_commit_batching() {
        let policy = GroupCommitPolicy { max_records: 3, max_bytes: 100 };
        assert_eq!(policy.batch_len(&[]), 0);
        assert_eq!(policy.batch_len(&[10, 20, 30, 40]), 3);
        assert_eq!(policy.batch_len(&[10, 20]), 2);
        assert_eq!(policy.batch_len(&[60, 50, 10]), 1); // 60 fits alone; 60 + 50 > 100
        assert_eq!(policy.batch_len(&[150]), 1);
    }

    impl RecoveryPlan {
        fn commit_seq_order(&self) -> Vec<u64> {
            self.committed.iter().map(|t| t.commit_seq).collect()
        }
    }
}
