//! jawnql-repl: replication and offline leaves — change feed, outbox,
//! the +/-1 month offline window and last-writer-wins merge
//! (slice 7 part 1, job 767; parent job 707).
//!
//! The replication core of the sealed engine (docs/jawnql.md decisions
//! 5–7 and 17), split from the parent slice so it can land disjoint from
//! the Perl sync paths:
//!
//! * **Change feed.** Every mutation is a [`ChangeRecord`] keyed by
//!   `(uuid, revision)` with a hybrid-logical-clock stamp. The feed keeps
//!   the full history in append order (a durable sequence number per
//!   record is the pull cursor); the *current* view of a uuid is its
//!   winning record under last-writer-wins.
//! * **LWW merge.** The winner is the greatest `(revision, hlc)` pair —
//!   revision first (a uuid's own sequence), then the HLC
//!   `(physical_ms, logical, node)` for concurrent forks. A tombstone
//!   (delete) winner is retained forever in the feed, so a stale upsert
//!   replayed later can never resurrect the row; same-revision divergent
//!   records are recorded as conflicts (first arrival wins at that
//!   revision) instead of silently overwriting.
//! * **Outbox.** A leaf's offline queue coalesces repeated edits to the
//!   same uuid down to the newest pending record, batches them for push,
//!   and drops them only on ack — idempotent replay by `(uuid,
//!   revision)` on the hub makes re-push after a dropped connection safe.
//! * **Leaf window.** Retention keeps roughly one month back and one
//!   month forward of record time, plus pinned rows and future/open/
//!   active rows at any distance, so an offline phone holds exactly the
//!   slice of the house store it can be asked about.
//! * **Serialization.** Feed and outbox round-trip through compact
//!   binary segments (magic `JQREP1`) and their durable files (`store.rs`) are
//!   encrypted `jawnql-storage` databases: each committed batch/outbox is an
//!   opaque segment in the encrypted page/WAL layer (`put_segment` /
//!   `read_segment_from`), one WAL append and one `fdatasync` per batch.
//!   Signed-TLS peer transport and UI offline states land with the service
//!   slice (job 706/768).
//!
//! Slice 7 part 2 (job 707) adds the durable and peer-facing halves beside
//! this core:
//!
//! * [`batch`] — compressed, batched and per-uuid coalesced deltas and the
//!   compressed durable outbox segment (codec registry from `jawnql-codec`,
//!   >=12.5% threshold, no high-level codec on the interactive path).
//! * [`store`] — [`DurableFeed`] (append-only framed log with torn-tail
//!   recovery and atomic compaction) and [`DurableOutbox`] (atomic compressed
//!   queue file).
//! * [`peer`] — HMAC-SHA256-signed [`PeerEnvelope`] push/ack/pull messages,
//!   idempotent apply, ack-gated outbox drain and hub-unreachable retry.
//! * [`rail`] — [`PeerRail`]/[`PeerEnvelopeCaller`], the leaf-side send seam
//!   bound to jawnqld's `Peer=13` opcode or the Perl signed-peer TLS proxy.
//! * [`leaf`] — battery/network-aware [`SyncPolicy`], the [`OfflineState`]
//!   UI vocabulary, [`LeafReplica`] (offline record, coalesced outbox,
//!   +/-1 month window with pins, safe replay) and [`LeafSync`], the one-tick
//!   push/pull driver over a [`PeerTransport`] seam (the jawnqld
//!   `Client::peer_envelope` or the Perl TLS proxy). Legacy `server_time`/`ost`
//!   rows merge through [`ChangeRecord::from_legacy`].

pub mod batch;
pub mod leaf;
pub mod peer;
pub mod rail;
pub mod store;

pub use batch::{
    coalesce_records, decode_batch, encode_batch, encode_outbox_batch, BatchCodec, BATCH_MAGIC,
};
pub use leaf::{
    offline_state, DeviceEnergy, LeafReplica, LeafSync, LeafTick, NetworkState, OfflineState,
    PeerTransport, PowerState, SyncDecision, SyncPolicy, SyncReason, DEFAULT_BATTERY_BATCH_RECORDS,
    DEFAULT_BATTERY_INTERVAL_MS, DEFAULT_LOW_BATTERY_PERCENT, DEFAULT_MAINS_BATCH_RECORDS,
    DEFAULT_MAINS_INTERVAL_MS, DEFAULT_MAX_BATCH_BYTES, DEFAULT_URGENT_PENDING, REPL_OFFLINE,
};
pub use peer::{
    PeerEnvelope, PeerMessageKind, PeerReply, PeerSync, PeerSyncHandler, PushAck, SyncKey,
    SyncStats, DEFAULT_PULL_LIMIT, PEER_MAGIC, SIGNATURE_LEN,
};
pub use rail::{PeerEnvelopeCaller, PeerRail};
pub use store::{DurableFeed, DurableOutbox, FRAME_MAGIC};

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::fmt;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-repl";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Milliseconds in one day.
pub const MS_PER_DAY: i64 = 86_400_000;
/// Default leaf window reach: about one month back.
pub const DEFAULT_BACK_MS: i64 = 30 * MS_PER_DAY;
/// Default leaf window reach: about one month forward.
pub const DEFAULT_FORWARD_MS: i64 = 30 * MS_PER_DAY;

/// Segment magic for serialized feeds/outboxes: `JQREP1` + padding.
pub const SEGMENT_MAGIC: &[u8; 8] = b"JQREP1\0\0";

/// Hybrid logical clock stamp: physical time, per-node logical counter
/// for same-millisecond events, and the originating node id as the final
/// deterministic tie-break.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Hlc {
    /// Wall-clock milliseconds at the origin node.
    pub physical_ms: i64,
    /// Logical counter within the physical millisecond.
    pub logical: u32,
    /// Originating node id.
    pub node: String,
}

impl Hlc {
    /// A stamp from its three parts.
    pub fn new(physical_ms: i64, logical: u32, node: &str) -> Self {
        Hlc {
            physical_ms,
            logical,
            node: node.to_string(),
        }
    }
}

/// A monotonic HLC clock for one node: `tick` stamps local events,
/// `observe` merges a remote stamp (Lamport rules on the prefix).
#[derive(Debug, Clone)]
pub struct HlcClock {
    node: String,
    last_physical: i64,
    last_logical: u32,
}

impl HlcClock {
    /// A clock for `node`, starting at physical 0.
    pub fn new(node: &str) -> Self {
        HlcClock {
            node: node.to_string(),
            last_physical: 0,
            last_logical: 0,
        }
    }

    /// Stamp a local event at wall time `now_ms` (strictly increasing).
    pub fn tick(&mut self, now_ms: i64) -> Hlc {
        if now_ms > self.last_physical {
            self.last_physical = now_ms;
            self.last_logical = 0;
        } else {
            self.last_logical += 1;
        }
        Hlc::new(self.last_physical, self.last_logical, &self.node)
    }

    /// Merge a remote stamp and return the next local stamp.
    pub fn observe(&mut self, remote: &Hlc, now_ms: i64) -> Hlc {
        let mut candidate = now_ms.max(self.last_physical).max(remote.physical_ms);
        if candidate == self.last_physical && candidate == remote.physical_ms {
            self.last_logical = self.last_logical.max(remote.logical) + 1;
        } else if candidate == remote.physical_ms && remote.physical_ms >= self.last_physical {
            self.last_physical = candidate;
            self.last_logical = remote.logical + 1;
            return Hlc::new(candidate, self.last_logical, &self.node);
        } else if now_ms > self.last_physical && now_ms > remote.physical_ms {
            candidate = now_ms;
            self.last_physical = candidate;
            self.last_logical = 0;
            return Hlc::new(candidate, 0, &self.node);
        } else {
            self.last_logical += 1;
        }
        self.last_physical = candidate;
        Hlc::new(self.last_physical, self.last_logical, &self.node)
    }
}

/// What a change record does to its row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChangeKind {
    /// Insert or replace the row payload.
    Upsert,
    /// Delete the row (tombstone; retained in the feed forever).
    Delete,
}

/// One durable change: a row's state at one revision.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChangeRecord {
    /// Row identity (house uuid).
    pub uuid: String,
    /// Per-uuid revision sequence (monotonic per origin writer chain).
    pub revision: u64,
    /// Hybrid logical clock stamp of the change.
    pub hlc: Hlc,
    /// Upsert or delete.
    pub kind: ChangeKind,
    /// Encoded row payload (empty for deletes).
    pub payload: Vec<u8>,
    /// Origin server/ost time in milliseconds, when known (LWW tie-break
    /// material after revision+HLC): 0 when the origin did not supply one.
    pub origin_time_ms: i64,
}

/// Origin node name for records imported from a legacy `server_time`/`ost` row.
pub const LEGACY_NODE: &str = "legacy";

/// A legacy row stamp is a millisecond epoch only when it has 13 digits.
pub fn is_13_digit_ms(value: i64) -> bool {
    (1_000_000_000_000..10_000_000_000_000).contains(&value)
}

/// Effective write time for a legacy `server_time`/`ost` row: `ost` is the
/// original write time (the Perl merge rewrites a bulk re-stamp back to its
/// `ost`), so a valid 13-digit `ost` wins over `server_time`.
pub fn legacy_effective_time_ms(server_time_ms: i64, ost_ms: Option<i64>) -> i64 {
    ost_ms
        .filter(|value| is_13_digit_ms(*value))
        .unwrap_or(server_time_ms)
}

impl ChangeRecord {
    /// LWW ordering key: revision, then HLC, then origin time.
    pub fn lww_key(&self) -> (u64, &Hlc, i64) {
        (self.revision, &self.hlc, self.origin_time_ms)
    }

    /// True when this record is a tombstone.
    pub fn is_delete(&self) -> bool {
        self.kind == ChangeKind::Delete
    }

    /// A change record for an existing `server_time`/`ost` row, so legacy
    /// rows stay readable and mergeable with the new revision/HLC records.
    /// The HLC physical stamp is the row's effective write time (a valid
    /// 13-digit `ost`, else `server_time`) on the [`LEGACY_NODE`] tie-break
    /// node; `server_time` is kept in `origin_time_ms`.
    pub fn from_legacy(
        uuid: &str,
        revision: u64,
        server_time_ms: i64,
        ost_ms: Option<i64>,
        kind: ChangeKind,
        payload: Vec<u8>,
    ) -> Self {
        let physical_ms = legacy_effective_time_ms(server_time_ms, ost_ms);
        ChangeRecord {
            uuid: uuid.to_string(),
            revision,
            hlc: Hlc::new(physical_ms, 0, LEGACY_NODE),
            kind,
            payload: if kind == ChangeKind::Delete {
                Vec::new()
            } else {
                payload
            },
            origin_time_ms: server_time_ms,
        }
    }
}

/// Outcome of appending one record to a feed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppendOutcome {
    /// New (uuid, revision) and it became the current winner.
    Applied,
    /// New (uuid, revision) kept in history but not current (it loses LWW
    /// to an already-seen newer record).
    Superseded,
    /// Exact replay of a record already in the feed (idempotent).
    Duplicate,
    /// Same (uuid, revision) with different content: recorded as a
    /// conflict, first arrival kept at that revision.
    Conflict,
}

/// A same-revision fork kept for audit: the kept record and the rejected
/// divergent one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConflictRecord {
    /// Row uuid.
    pub uuid: String,
    /// Forked revision.
    pub revision: u64,
    /// The record kept at that revision.
    pub kept: ChangeRecord,
    /// The divergent record that was refused.
    pub rejected: ChangeRecord,
}

/// Why a segment was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReplError {
    /// Serialized bytes were truncated or carried an unknown tag.
    CorruptSegment(String),
    /// A compressed/batched delta or peer message was malformed.
    BadBatch(String),
    /// A peer envelope failed its HMAC-SHA256 signature check.
    BadSignature,
    /// A durable log/outbox read or write failed.
    Io(String),
}

impl ReplError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            ReplError::CorruptSegment(_) => "REPL_CORRUPT_SEGMENT",
            ReplError::BadBatch(_) => "REPL_BAD_BATCH",
            ReplError::BadSignature => "REPL_BAD_SIGNATURE",
            ReplError::Io(_) => "REPL_IO",
        }
    }
}

impl fmt::Display for ReplError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ReplError::CorruptSegment(msg) => write!(f, "replication segment corrupt: {}", msg),
            ReplError::BadBatch(msg) => write!(f, "replication batch invalid: {}", msg),
            ReplError::BadSignature => write!(f, "replication peer signature invalid"),
            ReplError::Io(msg) => write!(f, "replication I/O failed: {}", msg),
        }
    }
}

impl std::error::Error for ReplError {}

/// The durable change feed: full history by (uuid, revision) in append
/// order, with the LWW current view derived from it.
#[derive(Debug, Default, Clone)]
pub struct ChangeFeed {
    /// (uuid, revision) -> record, plus its sequence number.
    by_key: BTreeMap<(String, u64), (u64, ChangeRecord)>,
    /// seq -> (uuid, revision), in append order (seq starts at 1).
    sequence: Vec<(String, u64)>,
    /// Same-revision forks, in arrival order.
    conflicts: Vec<ConflictRecord>,
    next_seq: u64,
}

impl ChangeFeed {
    /// An empty feed.
    pub fn new() -> Self {
        ChangeFeed::default()
    }

    /// Records in the feed (history, including superseded and tombstones).
    pub fn len(&self) -> usize {
        self.by_key.len()
    }

    /// Whether the feed is empty.
    pub fn is_empty(&self) -> bool {
        self.by_key.is_empty()
    }

    /// Conflicts recorded so far.
    pub fn conflicts(&self) -> &[ConflictRecord] {
        &self.conflicts
    }

    /// The current winning record for a uuid, tombstone or not.
    pub fn current(&self, uuid: &str) -> Option<&ChangeRecord> {
        self.by_key
            .iter()
            .filter(|((u, _), _)| u == uuid)
            .map(|(_, (_, record))| record)
            .max_by(|a, b| a.lww_key().cmp(&b.lww_key()))
    }

    /// The live record for a uuid: its winner unless tombstoned/absent.
    pub fn get(&self, uuid: &str) -> Option<&ChangeRecord> {
        self.current(uuid).filter(|record| !record.is_delete())
    }

    /// All records in feed (append) order, including superseded records and
    /// tombstones.
    pub fn records(&self) -> Vec<ChangeRecord> {
        self.sequence
            .iter()
            .filter_map(|key| self.by_key.get(key).map(|(_, record)| record.clone()))
            .collect()
    }

    /// Highest revision seen for `uuid` (0 when the uuid is unknown).
    pub fn max_revision(&self, uuid: &str) -> u64 {
        self.by_key
            .keys()
            .filter(|(entry_uuid, _)| entry_uuid == uuid)
            .map(|(_, revision)| *revision)
            .max()
            .unwrap_or(0)
    }

    /// Conflicts recorded for one uuid, in arrival order.
    pub fn conflicts_for(&self, uuid: &str) -> Vec<&ConflictRecord> {
        self.conflicts.iter().filter(|c| c.uuid == uuid).collect()
    }

    /// A feed built by replaying `records` in order (sequence starts at 1).
    pub fn from_records(records: &[ChangeRecord]) -> Self {
        let mut feed = ChangeFeed::new();
        feed.append_batch(records);
        feed
    }

    /// Append one record. See [`AppendOutcome`] for the four cases;
    /// replaying a record the hub already has is always safe.
    pub fn append(&mut self, record: ChangeRecord) -> AppendOutcome {
        let key = (record.uuid.clone(), record.revision);
        if let Some((_, existing)) = self.by_key.get(&key) {
            if existing.kind == record.kind
                && existing.payload == record.payload
                && existing.hlc == record.hlc
                && existing.origin_time_ms == record.origin_time_ms
            {
                return AppendOutcome::Duplicate;
            }
            self.conflicts.push(ConflictRecord {
                uuid: record.uuid.clone(),
                revision: record.revision,
                kept: existing.clone(),
                rejected: record,
            });
            return AppendOutcome::Conflict;
        }
        let became_current = match self.current(&record.uuid) {
            None => true,
            Some(winner) => record.lww_key() > winner.lww_key(),
        };
        let seq = self.next_seq + 1;
        self.next_seq = seq;
        self.sequence.push(key.clone());
        self.by_key.insert(key, (seq, record));
        if became_current {
            AppendOutcome::Applied
        } else {
            AppendOutcome::Superseded
        }
    }

    /// Append a batch of records in order, returning each outcome.
    pub fn append_batch(&mut self, records: &[ChangeRecord]) -> Vec<AppendOutcome> {
        records
            .iter()
            .map(|record| self.append(record.clone()))
            .collect()
    }

    /// Cursor pull coalesced per uuid: among the feed rows after `cursor`
    /// only the latest `(revision, HLC)` record per uuid is returned
    /// (tombstones included), while the cursor advances over every row
    /// consumed. Callers keep pulling until the returned cursor stops moving.
    pub fn pull_coalesced(&self, cursor: u64, limit: usize) -> (Vec<ChangeRecord>, u64) {
        let (raw, next_cursor) = self.pull(cursor, limit);
        (coalesce_records(&raw), next_cursor)
    }

    /// All records with sequence numbers after `cursor`, in feed order,
    /// up to `limit`; returns the records and the cursor to resume from
    /// (the last returned sequence, or the input cursor when empty).
    pub fn pull(&self, cursor: u64, limit: usize) -> (Vec<ChangeRecord>, u64) {
        let mut out = Vec::new();
        let mut next_cursor = cursor;
        for (uuid, revision) in &self.sequence {
            let Some((seq, record)) = self.by_key.get(&(uuid.clone(), *revision)) else {
                continue;
            };
            if *seq <= cursor {
                continue;
            }
            if out.len() >= limit.max(1) {
                break;
            }
            next_cursor = *seq;
            out.push(record.clone());
        }
        (out, next_cursor)
    }

    /// Serialize the whole feed (history + conflicts + sequence state).
    pub fn serialize(&self) -> Vec<u8> {
        let mut buf = Vec::new();
        buf.extend_from_slice(SEGMENT_MAGIC);
        buf.extend_from_slice(&(self.sequence.len() as u32).to_le_bytes());
        for (uuid, revision) in &self.sequence {
            let (_, record) = &self.by_key[&(uuid.clone(), *revision)];
            write_record(&mut buf, record);
        }
        buf.extend_from_slice(&(self.conflicts.len() as u32).to_le_bytes());
        for conflict in &self.conflicts {
            write_record(&mut buf, &conflict.kept);
            write_record(&mut buf, &conflict.rejected);
        }
        buf
    }

    /// Parse a segment written by [`ChangeFeed::serialize`]. Records are
    /// replayed through `append`, so conflicts and winners recompute
    /// exactly; truncated input is `REPL_CORRUPT_SEGMENT`.
    pub fn deserialize(bytes: &[u8]) -> Result<Self, ReplError> {
        let corrupt = |msg: &str| ReplError::CorruptSegment(msg.to_string());
        if bytes.get(..8) != Some(SEGMENT_MAGIC.as_slice()) {
            return Err(corrupt("bad segment magic"));
        }
        let mut pos = 8usize;
        let count = read_u32(bytes, &mut pos)?;
        let mut feed = ChangeFeed::new();
        for _ in 0..count {
            let record = read_record(bytes, &mut pos)?;
            feed.append(record);
        }
        let conflict_count = read_u32(bytes, &mut pos)?;
        for _ in 0..conflict_count {
            let kept = read_record(bytes, &mut pos)?;
            let rejected = read_record(bytes, &mut pos)?;
            // Replaying the rejected fork re-records the conflict; the
            // appended kept record is a duplicate and changes nothing.
            feed.append(kept);
            feed.append(rejected);
        }
        if pos != bytes.len() {
            return Err(corrupt("trailing bytes after segment"));
        }
        Ok(feed)
    }
}

/// The leaf outbox: offline changes awaiting push, coalesced per uuid.
#[derive(Debug, Default, Clone)]
pub struct Outbox {
    queue: VecDeque<ChangeRecord>,
}

impl Outbox {
    /// An empty outbox.
    pub fn new() -> Self {
        Outbox::default()
    }

    /// Pending records.
    pub fn pending(&self) -> usize {
        self.queue.len()
    }

    /// Whether nothing is pending.
    pub fn is_empty(&self) -> bool {
        self.queue.is_empty()
    }

    /// Stage a record for push. A newer pending record for the same uuid
    /// replaces the older one in place (coalescing); an older-or-equal
    /// replay is dropped. Returns true when the record was staged.
    pub fn append(&mut self, record: ChangeRecord) -> bool {
        if let Some(slot) = self.queue.iter_mut().find(|r| r.uuid == record.uuid) {
            if record.lww_key() > slot.lww_key() {
                *slot = record;
                return true;
            }
            return false;
        }
        self.queue.push_back(record);
        true
    }

    /// The next batch to push (up to `max`), without removing it.
    pub fn peek_batch(&self, max: usize) -> Vec<ChangeRecord> {
        self.queue.iter().take(max.max(1)).cloned().collect()
    }

    /// Drop the first `count` pending records (push acknowledged).
    pub fn ack(&mut self, count: usize) {
        for _ in 0..count.min(self.queue.len()) {
            self.queue.pop_front();
        }
    }

    /// Pending records in queue order.
    pub fn records(&self) -> Vec<ChangeRecord> {
        self.queue.iter().cloned().collect()
    }

    /// Highest pending revision for `uuid` (0 when none is pending).
    pub fn max_revision(&self, uuid: &str) -> u64 {
        self.queue
            .iter()
            .filter(|record| record.uuid == uuid)
            .map(|record| record.revision)
            .max()
            .unwrap_or(0)
    }

    /// Drop pending records a push acknowledgement covered: an entry is
    /// removed when an acked record has the same uuid and its LWW key is at
    /// least the pending one. A newer coalesced edit stays queued. Returns
    /// how many pending records were dropped.
    pub fn ack_records(&mut self, acked: &[ChangeRecord]) -> usize {
        let before = self.queue.len();
        self.queue.retain(|pending| {
            !acked
                .iter()
                .any(|a| a.uuid == pending.uuid && a.lww_key() >= pending.lww_key())
        });
        before - self.queue.len()
    }

    /// Serialize the pending queue (durable across leaf restarts).
    pub fn serialize(&self) -> Vec<u8> {
        let mut buf = Vec::new();
        buf.extend_from_slice(SEGMENT_MAGIC);
        buf.extend_from_slice(&(self.queue.len() as u32).to_le_bytes());
        for record in &self.queue {
            write_record(&mut buf, record);
        }
        buf
    }

    /// Parse a segment written by [`Outbox::serialize`].
    pub fn deserialize(bytes: &[u8]) -> Result<Self, ReplError> {
        if bytes.get(..8) != Some(SEGMENT_MAGIC.as_slice()) {
            return Err(ReplError::CorruptSegment("bad segment magic".to_string()));
        }
        let mut pos = 8usize;
        let count = read_u32(bytes, &mut pos)?;
        let mut outbox = Outbox::new();
        for _ in 0..count {
            outbox.queue.push_back(read_record(bytes, &mut pos)?);
        }
        if pos != bytes.len() {
            return Err(ReplError::CorruptSegment(
                "trailing bytes after segment".to_string(),
            ));
        }
        Ok(outbox)
    }
}

/// The leaf recent-window reach, in milliseconds each direction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LeafWindow {
    /// How far back from `now` record times are retained.
    pub back_ms: i64,
    /// How far forward from `now` record times are retained.
    pub forward_ms: i64,
}

impl Default for LeafWindow {
    fn default() -> Self {
        LeafWindow {
            back_ms: DEFAULT_BACK_MS,
            forward_ms: DEFAULT_FORWARD_MS,
        }
    }
}

/// Whether a record survives leaf retention at `now_ms`: pinned rows and
/// future/open/active rows always survive; the rest inside the window.
pub fn should_retain(
    record_time_ms: i64,
    now_ms: i64,
    window: &LeafWindow,
    pinned: bool,
    open_active: bool,
) -> bool {
    if pinned || open_active {
        return true;
    }
    if record_time_ms >= now_ms {
        record_time_ms <= now_ms + window.forward_ms
    } else {
        record_time_ms >= now_ms - window.back_ms
    }
}

/// The retained subset of `records` at `now_ms`: a record is kept when
/// its uuid is pinned/open-active or its stamp time is inside the window.
pub fn collect_retained(
    records: &[ChangeRecord],
    now_ms: i64,
    window: &LeafWindow,
    pinned: &BTreeSet<String>,
    open_active: &BTreeSet<String>,
) -> Vec<ChangeRecord> {
    records
        .iter()
        .filter(|record| {
            should_retain(
                record.hlc.physical_ms,
                now_ms,
                window,
                pinned.contains(&record.uuid),
                open_active.contains(&record.uuid),
            )
        })
        .cloned()
        .collect()
}

pub(crate) fn write_record(buf: &mut Vec<u8>, record: &ChangeRecord) {
    buf.extend_from_slice(&(record.uuid.len() as u32).to_le_bytes());
    buf.extend_from_slice(record.uuid.as_bytes());
    buf.extend_from_slice(&record.revision.to_le_bytes());
    buf.extend_from_slice(&record.hlc.physical_ms.to_le_bytes());
    buf.extend_from_slice(&record.hlc.logical.to_le_bytes());
    buf.extend_from_slice(&(record.hlc.node.len() as u32).to_le_bytes());
    buf.extend_from_slice(record.hlc.node.as_bytes());
    buf.push(match record.kind {
        ChangeKind::Upsert => 0,
        ChangeKind::Delete => 1,
    });
    buf.extend_from_slice(&(record.payload.len() as u32).to_le_bytes());
    buf.extend_from_slice(&record.payload);
    buf.extend_from_slice(&record.origin_time_ms.to_le_bytes());
}

pub(crate) fn read_u32(bytes: &[u8], pos: &mut usize) -> Result<u32, ReplError> {
    let raw = bytes
        .get(*pos..*pos + 4)
        .ok_or_else(|| ReplError::CorruptSegment("truncated segment".to_string()))?;
    *pos += 4;
    Ok(u32::from_le_bytes(raw.try_into().expect("4 bytes")))
}

pub(crate) fn take_bytes<'a>(bytes: &'a [u8], pos: &mut usize, n: usize) -> Result<&'a [u8], ReplError> {
    let slice = bytes
        .get(*pos..*pos + n)
        .ok_or_else(|| ReplError::CorruptSegment("truncated record".to_string()))?;
    *pos += n;
    Ok(slice)
}

pub(crate) fn read_record(bytes: &[u8], pos: &mut usize) -> Result<ChangeRecord, ReplError> {
    let corrupt = |msg: &str| ReplError::CorruptSegment(msg.to_string());
    let uuid_len = read_u32(bytes, pos)? as usize;
    let uuid = String::from_utf8(take_bytes(bytes, pos, uuid_len)?.to_vec())
        .map_err(|_| corrupt("invalid uuid utf-8"))?;
    let revision = u64::from_le_bytes(take_bytes(bytes, pos, 8)?.try_into().expect("8 bytes"));
    let physical_ms = i64::from_le_bytes(take_bytes(bytes, pos, 8)?.try_into().expect("8 bytes"));
    let logical = u32::from_le_bytes(take_bytes(bytes, pos, 4)?.try_into().expect("4 bytes"));
    let node_len = read_u32(bytes, pos)? as usize;
    let node = String::from_utf8(take_bytes(bytes, pos, node_len)?.to_vec())
        .map_err(|_| corrupt("invalid node utf-8"))?;
    let kind_tag = *take_bytes(bytes, pos, 1)?.first().ok_or_else(|| corrupt("missing kind"))?;
    let kind = match kind_tag {
        0 => ChangeKind::Upsert,
        1 => ChangeKind::Delete,
        _ => return Err(corrupt("unknown change kind")),
    };
    let payload_len = read_u32(bytes, pos)? as usize;
    let payload = take_bytes(bytes, pos, payload_len)?.to_vec();
    let origin_time_ms = i64::from_le_bytes(take_bytes(bytes, pos, 8)?.try_into().expect("8 bytes"));
    Ok(ChangeRecord {
        uuid,
        revision,
        hlc: Hlc {
            physical_ms,
            logical,
            node,
        },
        kind,
        payload,
        origin_time_ms,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rec(uuid: &str, revision: u64, ms: i64, payload: &str) -> ChangeRecord {
        ChangeRecord {
            uuid: uuid.to_string(),
            revision,
            hlc: Hlc::new(ms, 0, "leaf-a"),
            kind: ChangeKind::Upsert,
            payload: payload.as_bytes().to_vec(),
            origin_time_ms: ms,
        }
    }

    fn del(uuid: &str, revision: u64, ms: i64) -> ChangeRecord {
        ChangeRecord {
            kind: ChangeKind::Delete,
            payload: Vec::new(),
            ..rec(uuid, revision, ms, "")
        }
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-repl");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn append_current_and_pull_cursor() {
        let mut feed = ChangeFeed::new();
        assert_eq!(feed.append(rec("u1", 1, 100, "v1")), AppendOutcome::Applied);
        assert_eq!(feed.append(rec("u1", 2, 200, "v2")), AppendOutcome::Applied);
        assert_eq!(feed.append(rec("u2", 1, 150, "x")), AppendOutcome::Applied);
        assert_eq!(feed.get("u1").unwrap().payload, b"v2");
        assert_eq!(feed.len(), 3);

        let (first, cursor) = feed.pull(0, 2);
        assert_eq!(first.len(), 2);
        assert_eq!(cursor, 2);
        let (rest, cursor) = feed.pull(cursor, 10);
        assert_eq!(rest.len(), 1);
        assert_eq!(rest[0].uuid, "u2");
        assert_eq!(cursor, 3);
        let (none, cursor) = feed.pull(cursor, 10);
        assert!(none.is_empty());
        assert_eq!(cursor, 3);
    }

    #[test]
    fn replay_is_idempotent_and_forks_conflict() {
        let mut feed = ChangeFeed::new();
        let original = rec("u1", 1, 100, "v1");
        assert_eq!(feed.append(original.clone()), AppendOutcome::Applied);
        assert_eq!(feed.append(original), AppendOutcome::Duplicate);
        assert_eq!(feed.len(), 1);
        assert!(feed.conflicts().is_empty());

        let fork = rec("u1", 1, 999, "forked");
        assert_eq!(feed.append(fork.clone()), AppendOutcome::Conflict);
        assert_eq!(feed.conflicts().len(), 1);
        assert_eq!(feed.conflicts()[0].rejected, fork);
        assert_eq!(feed.get("u1").unwrap().payload, b"v1", "first arrival kept");
        assert_eq!(feed.len(), 1);
    }

    #[test]
    fn lww_superseded_and_tombstone_never_resurrects() {
        let mut feed = ChangeFeed::new();
        assert_eq!(feed.append(rec("u1", 5, 500, "newer")), AppendOutcome::Applied);
        // An older revision arriving late is history, not current.
        assert_eq!(feed.append(rec("u1", 3, 900, "older-rev")), AppendOutcome::Superseded);
        assert_eq!(feed.get("u1").unwrap().payload, b"newer");

        assert_eq!(feed.append(del("u1", 6, 600)), AppendOutcome::Applied);
        assert!(feed.get("u1").is_none(), "tombstone hides the row");
        assert_eq!(feed.current("u1").unwrap().kind, ChangeKind::Delete);

        // Replaying the pre-delete upsert cannot resurrect it.
        assert_eq!(feed.append(rec("u1", 5, 500, "newer")), AppendOutcome::Duplicate);
        assert!(feed.get("u1").is_none());
        feed.append(rec("u1", 4, 700, "zombie"));
        assert!(feed.get("u1").is_none());
    }

    #[test]
    fn outbox_coalesces_and_acks() {
        let mut outbox = Outbox::new();
        assert!(outbox.append(rec("u1", 1, 100, "v1")));
        assert!(outbox.append(rec("u2", 1, 100, "x")));
        assert!(outbox.append(rec("u1", 2, 200, "v2")), "newer coalesces");
        assert!(!outbox.append(rec("u1", 1, 300, "stale-replay")));
        assert_eq!(outbox.pending(), 2);
        let batch = outbox.peek_batch(10);
        assert_eq!(batch[0].payload, b"v2");
        assert_eq!(batch[0].revision, 2);
        assert_eq!(outbox.pending(), 2, "peek does not drain");
        outbox.ack(1);
        assert_eq!(outbox.pending(), 1);
        assert_eq!(outbox.peek_batch(10)[0].uuid, "u2");
        outbox.ack(99);
        assert!(outbox.is_empty());
    }

    #[test]
    fn leaf_window_retention_boundaries() {
        let window = LeafWindow::default();
        assert_eq!(window.back_ms, 30 * MS_PER_DAY);
        let now = 100 * MS_PER_DAY;
        // Inside the back window.
        assert!(should_retain(now - 29 * MS_PER_DAY, now, &window, false, false));
        // Just outside the back window.
        assert!(!should_retain(now - 31 * MS_PER_DAY, now, &window, false, false));
        // Exactly on the boundary is retained.
        assert!(should_retain(now - window.back_ms, now, &window, false, false));
        // Near future retained, far future only when pinned/open-active.
        assert!(should_retain(now + 29 * MS_PER_DAY, now, &window, false, false));
        assert!(!should_retain(now + 31 * MS_PER_DAY, now, &window, false, false));
        assert!(should_retain(now + 31 * MS_PER_DAY, now, &window, true, false));
        assert!(should_retain(now - 90 * MS_PER_DAY, now, &window, false, true));

        let mut feed_records = vec![
            rec("old", 1, now - 40 * MS_PER_DAY, "old"),
            rec("recent", 1, now - MS_PER_DAY, "recent"),
            rec("far-future", 1, now + 40 * MS_PER_DAY, "future"),
        ];
        feed_records[0].hlc.physical_ms = now - 40 * MS_PER_DAY;
        let pinned: BTreeSet<String> = BTreeSet::from(["old".to_string()]);
        let kept = collect_retained(&feed_records, now, &window, &pinned, &BTreeSet::new());
        let uuids: Vec<&str> = kept.iter().map(|r| r.uuid.as_str()).collect();
        assert_eq!(uuids, vec!["old", "recent"]);
    }

    #[test]
    fn hlc_clock_ticks_and_observes_monotonically() {
        let mut clock = HlcClock::new("node-a");
        let t1 = clock.tick(1000);
        let t2 = clock.tick(1000);
        assert_eq!((t1.physical_ms, t1.logical), (1000, 0));
        assert_eq!((t2.physical_ms, t2.logical), (1000, 1));
        let t3 = clock.tick(500);
        assert_eq!((t3.physical_ms, t3.logical), (1000, 2));

        let remote = Hlc::new(2000, 7, "node-b");
        let merged = clock.observe(&remote, 1200);
        assert!(merged > remote, "merged stamp exceeds the remote one");
        assert_eq!(merged.node, "node-a");
        let next = clock.tick(1200);
        assert!(next > merged);
    }

    #[test]
    fn feed_segment_round_trip_and_corruption() {
        let mut feed = ChangeFeed::new();
        feed.append(rec("u1", 1, 100, "v1"));
        feed.append(rec("u1", 2, 200, "v2"));
        feed.append(rec("u1", 2, 999, "fork"));
        feed.append(del("u2", 1, 150));
        let bytes = feed.serialize();
        let restored = ChangeFeed::deserialize(&bytes).unwrap();
        assert_eq!(restored.len(), feed.len());
        assert_eq!(restored.conflicts().len(), 1);
        assert_eq!(restored.get("u1"), feed.get("u1"));
        assert!(restored.get("u2").is_none());
        let (records, _) = restored.pull(0, 100);
        assert_eq!(records.len(), 3);

        assert_eq!(
            ChangeFeed::deserialize(&bytes[..12]).unwrap_err().code(),
            "REPL_CORRUPT_SEGMENT"
        );
        assert_eq!(
            ChangeFeed::deserialize(b"nope").unwrap_err().code(),
            "REPL_CORRUPT_SEGMENT"
        );

        let mut outbox = Outbox::new();
        outbox.append(rec("u9", 3, 300, "pending"));
        let restored_outbox = Outbox::deserialize(&outbox.serialize()).unwrap();
        assert_eq!(restored_outbox.pending(), 1);
        assert_eq!(restored_outbox.peek_batch(1)[0].payload, b"pending");
    }

    #[test]
    fn legacy_server_time_ost_rows_merge_and_never_resurrect() {
        assert_eq!(
            legacy_effective_time_ms(1_795_304_127_000, Some(1_700_000_000_000)),
            1_700_000_000_000,
            "a valid 13-digit ost is the original write time"
        );
        assert_eq!(
            legacy_effective_time_ms(1_795_304_127_000, Some(123)),
            1_795_304_127_000,
            "a non-ms ost falls back to server_time"
        );
        let legacy = ChangeRecord::from_legacy(
            "u1",
            1,
            1_795_304_127_000,
            Some(1_700_000_000_000),
            ChangeKind::Upsert,
            b"legacy".to_vec(),
        );
        assert_eq!(legacy.hlc.physical_ms, 1_700_000_000_000);
        assert_eq!(legacy.hlc.node, LEGACY_NODE);
        assert_eq!(legacy.origin_time_ms, 1_795_304_127_000);

        let mut feed = ChangeFeed::new();
        assert_eq!(feed.append(legacy), AppendOutcome::Applied);
        // A newer revision from an offline phone wins even with an older clock.
        let offline = ChangeRecord {
            hlc: Hlc::new(1_600_000_000_000, 0, "phone"),
            origin_time_ms: 1_600_000_000_000,
            ..rec("u1", 2, 0, "phone-edit")
        };
        assert_eq!(feed.append(offline), AppendOutcome::Applied);
        assert_eq!(feed.get("u1").unwrap().payload, b"phone-edit");

        // A tombstone at a newer revision is never resurrected by a stale
        // legacy row replayed later.
        feed.append(del("u1", 3, 0));
        assert!(feed.get("u1").is_none());
        let stale = ChangeRecord::from_legacy(
            "u1",
            1,
            1_795_304_127_000,
            None,
            ChangeKind::Upsert,
            b"legacy".to_vec(),
        );
        assert_ne!(feed.append(stale), AppendOutcome::Applied);
        assert!(feed.get("u1").is_none());

        // A same-revision legacy/phone fork is recorded as a conflict.
        let mut fork_feed = ChangeFeed::new();
        fork_feed.append(ChangeRecord::from_legacy(
            "u2",
            1,
            1_700_000_000_000,
            None,
            ChangeKind::Upsert,
            b"legacy".to_vec(),
        ));
        assert_eq!(
            fork_feed.append(rec("u2", 1, 1_800_000_000_000, "phone")),
            AppendOutcome::Conflict
        );
        assert_eq!(fork_feed.get("u2").unwrap().payload, b"legacy");
    }
}
