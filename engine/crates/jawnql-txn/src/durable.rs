//! Durable WAL/storage-backed transaction layer (docs/jawnql.md decisions 9
//! and 17, slice 2 job 702).
//!
//! The pure [`MvccStore`](super::MvccStore) keeps every row version in memory.
//! This module wires that policy to the encrypted page/WAL store
//! (`jawnql-storage`) so an accepted commit survives a restart or a torn WAL:
//!
//! * **One page per group-commit batch.** Every request accepted in a flush
//!   becomes one cell (an encoded row-write set) of a `BtreeLeaf` page staged
//!   in the current storage transaction; cells are in commit order. One
//!   [`jawnql_storage::Store::commit`] appends the batch's redo records and
//!   calls `fdatasync` exactly once, so N unrelated writers share one fsync.
//! * **Order and conflicts.** Within a batch requests are validated in queue
//!   order against the evolving view: an earlier accepted request's commit id
//!   counts for later requests of the same batch, so overlapping writes still
//!   keep a total order and the loser gets [`TxnError::WriteConflict`] (or
//!   [`TxnError::SerializationFailure`] for a serializable read set). A
//!   refused request applies nothing and never stops its batch-mates.
//! * **Recovery.** On open the committed pages are replayed in page order
//!   into a fresh [`MvccStore`], so commit ids resume where they stopped. The
//!   storage layer already discards uncommitted or torn WAL transactions.
//! * **Checkpointing.** After `lazy_checkpoint_batches` committed batches or
//!   `idle_checkpoint_ms` without a commit (`maybe_checkpoint`), the pages
//!   are flushed to the database file and the WAL is recycled.
//! * **Retry API.** [`DurableTxnStore::commit_with_retry`] re-runs a body on
//!   a fresh snapshot when its commit loses a conflict race.
//!
//! A batch is bounded by one page payload: a request whose encoded cell
//! cannot fit a single page is refused with [`DurableError::TooLarge`] (row
//! spill and the multi-page row codec land with the query core). The storage
//! commit is the WAL sequencer boundary; per-batch fsync is its single
//! `sync_data`.

use std::collections::{BTreeMap, VecDeque};
use std::fmt;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use jawnql_page::{
    decode_payload, encode_payload, PageType, PayloadHeader, PAYLOAD_FLAG_LEAF,
    PAYLOAD_HEADER_LEN,
};
use jawnql_storage::{max_payload_size, StorageError, Store, StoreOptions};

use super::{
    CommitId, CommitRequest, Isolation, MvccStore, RowKey, Transaction, TxnError, TxnId,
};

const CELL_MAGIC: &[u8; 4] = b"JTXN";
const CELL_VERSION: u8 = 1;

/// Result of one queued commit request.
pub type BatchOutcome = Result<CommitId, DurableError>;

/// Options for a durable store. `page_size` is used only when the database
/// file is created; the rest govern batching and checkpointing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DurableOptions {
    /// Page size for a newly created file (`jawnql_page::DEFAULT_PAGE_SIZE`).
    pub page_size: usize,
    /// Group-commit batch ceiling: unrelated writers in one batch share one
    /// WAL append and one `fdatasync`.
    pub max_batch: usize,
    /// Idle checkpoint threshold in milliseconds for `maybe_checkpoint`
    /// (0 disables idle checkpointing).
    pub idle_checkpoint_ms: u64,
    /// Lazy checkpoint threshold in committed batches (0 disables).
    pub lazy_checkpoint_batches: u64,
}

impl Default for DurableOptions {
    fn default() -> Self {
        DurableOptions {
            page_size: jawnql_page::DEFAULT_PAGE_SIZE,
            max_batch: super::DEFAULT_MAX_BATCH,
            idle_checkpoint_ms: 5_000,
            lazy_checkpoint_batches: 128,
        }
    }
}

/// Why a durable commit failed. A [`DurableError::Txn`] conflict is retryable
/// on a fresh snapshot; a storage/page error is not silently retried here.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DurableError {
    /// Conflict validation refused the request (retryable).
    Txn(TxnError),
    /// The encrypted page/WAL store refused the commit.
    Storage(StorageError),
    /// A page payload could not be encoded or decoded.
    Page(String),
    /// A persisted transaction cell was malformed.
    Corrupt(String),
    /// One request's encoded writes do not fit a page payload.
    TooLarge {
        /// Encoded size the request would need.
        needed: usize,
        /// Page payload limit.
        limit: usize,
    },
}

impl DurableError {
    /// Stable machine-readable code for logs and the scorecard.
    pub fn code(&self) -> &'static str {
        match self {
            DurableError::Txn(e) => e.code(),
            DurableError::Storage(_) => "TXN_STORAGE",
            DurableError::Page(_) => "TXN_PAGE",
            DurableError::Corrupt(_) => "TXN_CORRUPT",
            DurableError::TooLarge { .. } => "TXN_BATCH_TOO_LARGE",
        }
    }

    /// True for a conflict the caller may retry on a fresh snapshot.
    pub fn is_conflict(&self) -> bool {
        matches!(self, DurableError::Txn(_))
    }
}

impl fmt::Display for DurableError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DurableError::Txn(e) => write!(f, "{e}"),
            DurableError::Storage(e) => write!(f, "storage: {e}"),
            DurableError::Page(m) => write!(f, "page: {m}"),
            DurableError::Corrupt(m) => write!(f, "corrupt transaction cell: {m}"),
            DurableError::TooLarge { needed, limit } => {
                write!(f, "transaction writes need {needed} bytes, page holds {limit}")
            }
        }
    }
}

impl std::error::Error for DurableError {}

impl From<TxnError> for DurableError {
    fn from(error: TxnError) -> Self {
        DurableError::Txn(error)
    }
}

impl From<StorageError> for DurableError {
    fn from(error: StorageError) -> Self {
        DurableError::Storage(error)
    }
}

/// Counters a worker can expose through `jawnql status` (fsyncs, batches,
/// checkpoints) plus what recovery replayed on open.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct DurableMetrics {
    pub commits: u64,
    pub conflicts: u64,
    /// Group-commit batches persisted (one WAL append + one fsync each).
    pub batches: u64,
    /// Storage commits issued (one `fdatasync` per batch).
    pub fsyncs: u64,
    pub checkpoints: u64,
    pub recovered_batches: u64,
    pub recovered_commits: u64,
}

/// The encrypted MVCC store: an in-memory version map backed by the page/WAL
/// store, with group commit, lazy/idle checkpointing and a retry helper.
pub struct DurableTxnStore {
    storage: Store,
    mvcc: MvccStore<Vec<u8>>,
    options: DurableOptions,
    queue: VecDeque<CommitRequest<Vec<u8>>>,
    metrics: DurableMetrics,
    dirty_batches: u64,
    last_commit_ms: u64,
    last_checkpoint_ms: u64,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn put_u32(out: &mut Vec<u8>, value: usize) -> Result<(), DurableError> {
    let v = u32::try_from(value).map_err(|_| DurableError::TooLarge {
        needed: value,
        limit: u32::MAX as usize,
    })?;
    out.extend_from_slice(&v.to_le_bytes());
    Ok(())
}

fn put_bytes(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), DurableError> {
    put_u32(out, bytes.len())?;
    out.extend_from_slice(bytes);
    Ok(())
}

fn encode_writes(writes: &BTreeMap<RowKey, Option<Vec<u8>>>) -> Result<Vec<u8>, DurableError> {
    let mut out = Vec::new();
    out.extend_from_slice(CELL_MAGIC);
    out.push(CELL_VERSION);
    put_u32(&mut out, writes.len())?;
    for ((table, key), value) in writes {
        put_bytes(&mut out, table.as_bytes())?;
        put_bytes(&mut out, key.as_bytes())?;
        match value {
            Some(bytes) => {
                out.push(1);
                put_bytes(&mut out, bytes)?;
            }
            None => out.push(0),
        }
    }
    Ok(out)
}

struct Cursor<'a> {
    buf: &'a [u8],
    at: usize,
}

impl<'a> Cursor<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], DurableError> {
        if self.at + n > self.buf.len() {
            return Err(DurableError::Corrupt("truncated cell".to_string()));
        }
        let slice = &self.buf[self.at..self.at + n];
        self.at += n;
        Ok(slice)
    }

    fn u8(&mut self) -> Result<u8, DurableError> {
        Ok(self.take(1)?[0])
    }

    fn u32(&mut self) -> Result<usize, DurableError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize)
    }

    fn bytes(&mut self) -> Result<&'a [u8], DurableError> {
        let len = self.u32()?;
        self.take(len)
    }
}

fn decode_writes(cell: &[u8]) -> Result<BTreeMap<RowKey, Option<Vec<u8>>>, DurableError> {
    let mut cur = Cursor { buf: cell, at: 0 };
    if cur.take(4)? != CELL_MAGIC {
        return Err(DurableError::Corrupt("bad cell magic".to_string()));
    }
    let version = cur.u8()?;
    if version != CELL_VERSION {
        return Err(DurableError::Corrupt(format!(
            "unsupported cell version {version}"
        )));
    }
    let count = cur.u32()?;
    let mut writes = BTreeMap::new();
    for _ in 0..count {
        let table = String::from_utf8(cur.bytes()?.to_vec())
            .map_err(|_| DurableError::Corrupt("table name is not UTF-8".to_string()))?;
        let key = String::from_utf8(cur.bytes()?.to_vec())
            .map_err(|_| DurableError::Corrupt("row key is not UTF-8".to_string()))?;
        let value = match cur.u8()? {
            0 => None,
            1 => Some(cur.bytes()?.to_vec()),
            other => {
                return Err(DurableError::Corrupt(format!(
                    "unknown cell value tag {other}"
                )))
            }
        };
        if writes.insert((table, key), value).is_some() {
            return Err(DurableError::Corrupt(
                "duplicate row key in one transaction cell".to_string(),
            ));
        }
    }
    if cur.at != cell.len() {
        return Err(DurableError::Corrupt(
            "trailing bytes after transaction cell".to_string(),
        ));
    }
    Ok(writes)
}

fn validate_request(
    store: &MvccStore<Vec<u8>>,
    request: &CommitRequest<Vec<u8>>,
    pending: &BTreeMap<RowKey, CommitId>,
) -> Result<(), TxnError> {
    let newest = |row_key: &RowKey| -> CommitId {
        let committed = store.newest_commit(row_key);
        let staged = pending.get(row_key).copied().unwrap_or(0);
        committed.max(staged)
    };
    if request.isolation == Isolation::Serializable {
        for row_key in &request.reads {
            if request.writes.contains_key(row_key) {
                continue;
            }
            let changer = newest(row_key);
            if changer > request.snapshot {
                return Err(TxnError::SerializationFailure {
                    key: row_key.clone(),
                    changer_commit: changer,
                });
            }
        }
    }
    for row_key in request.writes.keys() {
        let winner = newest(row_key);
        if winner > request.snapshot {
            return Err(TxnError::WriteConflict {
                key: row_key.clone(),
                winner_commit: winner,
            });
        }
    }
    Ok(())
}

impl DurableTxnStore {
    /// Open an existing database and replay its committed pages into the
    /// MVCC map, or create a new encrypted database when `path` does not
    /// exist. Recovery uses the storage layer's WAL recovery: a torn tail is
    /// discarded, so every returned version was a committed batch.
    pub fn open_or_create(
        path: &Path,
        house_key: &[u8; 32],
        options: DurableOptions,
    ) -> Result<Self, DurableError> {
        let storage = if path.exists() {
            Store::open(path, house_key)?
        } else {
            let store_options = StoreOptions {
                page_size: options.page_size,
                ..StoreOptions::default()
            };
            Store::create(path, house_key, 0, store_options)?
        };
        let now = now_ms();
        let mut store = DurableTxnStore {
            storage,
            mvcc: MvccStore::new(),
            options: DurableOptions {
                max_batch: options.max_batch.max(1),
                ..options
            },
            queue: VecDeque::new(),
            metrics: DurableMetrics::default(),
            dirty_batches: 0,
            last_commit_ms: now,
            last_checkpoint_ms: now,
        };
        store.recover()?;
        Ok(store)
    }

    /// Replay every committed transaction page in page order. Non-`BtreeLeaf`
    /// pages (catalog/meta pages from later slices) are skipped.
    fn recover(&mut self) -> Result<(), DurableError> {
        let page_count = self.storage.superblock().page_count;
        for page_number in 2..page_count {
            let payload = self.storage.read_page(page_number)?;
            let decoded = decode_payload(&payload).map_err(|e| DurableError::Page(e.to_string()))?;
            if decoded.header.page_type != PageType::BtreeLeaf {
                continue;
            }
            let mut cells = 0u64;
            for cell in &decoded.cells {
                let writes = decode_writes(cell)?;
                self.mvcc.apply_batch_writes(writes);
                self.metrics.recovered_commits += 1;
                cells += 1;
            }
            if cells > 0 {
                self.metrics.recovered_batches += 1;
            }
        }
        Ok(())
    }

    /// The payload size of one page for the open store's page size.
    fn page_payload_limit(&self) -> usize {
        max_payload_size(self.storage.options().page_size)
    }

    /// Begin a transaction on the current snapshot.
    pub fn begin(&mut self, isolation: Isolation) -> Transaction<Vec<u8>> {
        self.mvcc.begin(isolation)
    }

    /// Read through a transaction (records the read set for serializable).
    pub fn get(&self, txn: &mut Transaction<Vec<u8>>, table: &str, key: &str) -> Option<Vec<u8>> {
        self.mvcc.get(txn, table, key)
    }

    /// Snapshot read without recording the read set.
    pub fn peek(&self, txn: &Transaction<Vec<u8>>, table: &str, key: &str) -> Option<Vec<u8>> {
        self.mvcc.peek(txn, table, key)
    }

    /// Stage a write in `txn`.
    pub fn put(&mut self, txn: &mut Transaction<Vec<u8>>, table: &str, key: &str, value: Vec<u8>) {
        self.mvcc.put(txn, table, key, value);
    }

    /// Stage a tombstone delete in `txn`.
    pub fn delete(&mut self, txn: &mut Transaction<Vec<u8>>, table: &str, key: &str) {
        self.mvcc.delete(txn, table, key);
    }

    /// The value visible at `snapshot` (in-memory view, includes recovered
    /// and committed versions).
    pub fn visible_at(&self, snapshot: CommitId, table: &str, key: &str) -> Option<&Vec<u8>> {
        self.mvcc.visible_at(snapshot, table, key)
    }

    /// Last commit id (recovered batches count from 1).
    pub fn last_commit(&self) -> CommitId {
        self.mvcc.last_commit()
    }

    /// The in-memory version map (for tests and read-only inspection).
    pub fn mvcc(&self) -> &MvccStore<Vec<u8>> {
        &self.mvcc
    }

    /// The underlying encrypted page/WAL store.
    pub fn storage(&self) -> &Store {
        &self.storage
    }

    /// Queue a transaction's outcome for the next group flush. The queue
    /// keeps request order; the returned id echoes the transaction id.
    pub fn queue_commit(&mut self, txn: Transaction<Vec<u8>>) -> TxnId {
        let id = txn.id();
        self.queue.push_back(CommitRequest::from_transaction(txn));
        id
    }

    /// Requests waiting for the next flush.
    pub fn pending(&self) -> usize {
        self.queue.len()
    }

    /// True when the batch ceiling is reached and a flush is due.
    pub fn should_flush(&self) -> bool {
        self.queue.len() >= self.options.max_batch
    }

    /// Validate and persist up to one page of queued requests: one page
    /// `put_page`, one storage `commit` (one WAL append and one `fdatasync`)
    /// when at least one request is accepted, sequential commit ids in queue
    /// order, conflicts reported per request without stopping batch-mates.
    /// Results come back in queue order, one per request consumed. A request
    /// too large for a page is consumed and reported as
    /// [`DurableError::TooLarge`] (the queue keeps moving).
    pub fn flush(&mut self) -> Result<Vec<(TxnId, BatchOutcome)>, DurableError> {
        if self.queue.is_empty() {
            return Ok(Vec::new());
        }
        let limit = self.page_payload_limit();
        let mut candidates = Vec::new();
        let mut bytes = PAYLOAD_HEADER_LEN;
        while candidates.len() < self.options.max_batch {
            let Some(request) = self.queue.pop_front() else {
                break;
            };
            let cell = encode_writes(&request.writes)?;
            let needed = bytes + 2 + cell.len();
            if needed > limit {
                if candidates.is_empty() {
                    return Ok(vec![(
                        request.txn_id,
                        Err(DurableError::TooLarge { needed, limit }),
                    )]);
                }
                self.queue.push_front(request);
                break;
            }
            bytes = needed;
            candidates.push(request);
        }
        self.commit_candidates(candidates)
    }

    /// Commit one transaction immediately (one page, one storage commit).
    pub fn commit_txn(&mut self, txn: Transaction<Vec<u8>>) -> Result<CommitId, DurableError> {
        let request = CommitRequest::from_transaction(txn);
        let limit = self.page_payload_limit();
        let needed = PAYLOAD_HEADER_LEN + 2 + encode_writes(&request.writes)?.len();
        if needed > limit {
            return Err(DurableError::TooLarge { needed, limit });
        }
        let mut out = self.commit_candidates(vec![request])?;
        match out.pop() {
            Some((_, Ok(id))) => Ok(id),
            Some((_, Err(e))) => Err(e),
            None => Err(DurableError::Corrupt("empty commit result".to_string())),
        }
    }

    /// Run a transaction body and commit it; on a conflict rerun the body on
    /// a fresh snapshot, up to `max_attempts` attempts. Non-conflict errors
    /// (storage, size) return immediately.
    pub fn commit_with_retry<F>(
        &mut self,
        isolation: Isolation,
        max_attempts: u32,
        mut body: F,
    ) -> Result<CommitId, DurableError>
    where
        F: FnMut(&mut DurableTxnStore, &mut Transaction<Vec<u8>>),
    {
        let attempts = max_attempts.max(1);
        let mut last: Option<DurableError> = None;
        for _ in 0..attempts {
            let mut txn = self.begin(isolation);
            body(self, &mut txn);
            match self.commit_txn(txn) {
                Ok(id) => return Ok(id),
                Err(DurableError::Txn(e @ TxnError::WriteConflict { .. }))
                | Err(DurableError::Txn(e @ TxnError::SerializationFailure { .. })) => {
                    last = Some(DurableError::Txn(e));
                }
                Err(e) => return Err(e),
            }
        }
        Err(last.unwrap_or_else(|| DurableError::Corrupt("no attempt made".to_string())))
    }

    /// Flush dirty pages into the database file and recycle the WAL.
    pub fn checkpoint(&mut self) -> Result<(), DurableError> {
        self.storage.checkpoint()?;
        self.metrics.checkpoints += 1;
        self.dirty_batches = 0;
        self.last_checkpoint_ms = now_ms();
        Ok(())
    }

    /// Idle checkpoint trigger: checkpoint when the last commit is at least
    /// `idle_checkpoint_ms` old and dirty batches exist. Returns true when a
    /// checkpoint ran. A worker loop calls this on its tick; a storage error
    /// is returned rather than swallowed.
    pub fn maybe_checkpoint(&mut self, now_ms: u64) -> Result<bool, DurableError> {
        if self.dirty_batches == 0 || self.options.idle_checkpoint_ms == 0 {
            return Ok(false);
        }
        if now_ms.saturating_sub(self.last_commit_ms) < self.options.idle_checkpoint_ms {
            return Ok(false);
        }
        self.checkpoint()?;
        self.last_checkpoint_ms = now_ms;
        Ok(true)
    }

    /// Commit/fsync/checkpoint/recovery counters.
    pub fn metrics(&self) -> DurableMetrics {
        self.metrics
    }

    /// Committed batches since the last checkpoint.
    pub fn dirty_batches(&self) -> u64 {
        self.dirty_batches
    }

    /// Wall time (ms since the Unix epoch) of the last accepted flush.
    pub fn last_commit_ms(&self) -> u64 {
        self.last_commit_ms
    }

    /// Wall time (ms since the Unix epoch) of the last checkpoint.
    pub fn last_checkpoint_ms(&self) -> u64 {
        self.last_checkpoint_ms
    }

    fn commit_candidates(
        &mut self,
        candidates: Vec<CommitRequest<Vec<u8>>>,
    ) -> Result<Vec<(TxnId, BatchOutcome)>, DurableError> {
        let mut pending_newest: BTreeMap<RowKey, CommitId> = BTreeMap::new();
        let mut next_commit = self.mvcc.last_commit();
        let mut accepted: Vec<BTreeMap<RowKey, Option<Vec<u8>>>> = Vec::new();
        let mut results: Vec<(TxnId, BatchOutcome)> = Vec::with_capacity(candidates.len());
        for request in candidates {
            match validate_request(&self.mvcc, &request, &pending_newest) {
                Err(e) => {
                    self.metrics.conflicts += 1;
                    results.push((request.txn_id, Err(DurableError::Txn(e))));
                }
                Ok(()) => {
                    next_commit += 1;
                    let commit_id = next_commit;
                    for row_key in request.writes.keys() {
                        pending_newest.insert(row_key.clone(), commit_id);
                    }
                    results.push((request.txn_id, Ok(commit_id)));
                    accepted.push(request.writes);
                }
            }
        }
        if accepted.is_empty() {
            return Ok(results);
        }

        // One page per accepted batch: cells in commit order, one storage
        // commit (one WAL append + one fdatasync) for the whole batch.
        let mut cells = Vec::with_capacity(accepted.len());
        for writes in &accepted {
            cells.push(encode_writes(writes)?);
        }
        let header = PayloadHeader {
            page_type: PageType::BtreeLeaf,
            flags: PAYLOAD_FLAG_LEAF,
            cell_count: cells.len() as u16,
            cell_content_start: 0,
            free_space_end: 0,
            fragmented_free_bytes: 0,
            reserved: 0,
            collection_id: 0,
            page_lsn: 0,
            page_generation: 0,
        };
        let limit = self.page_payload_limit();
        let payload = encode_payload(limit, &header, &cells)
            .map_err(|e| DurableError::Page(e.to_string()))?;
        self.storage.put_page(PageType::BtreeLeaf, &payload)?;
        self.storage.commit()?;

        let accepted_count = accepted.len() as u64;
        for writes in accepted {
            self.mvcc.apply_batch_writes(writes);
        }
        self.metrics.commits += accepted_count;
        self.metrics.batches += 1;
        self.metrics.fsyncs += 1;
        self.dirty_batches += 1;
        self.last_commit_ms = now_ms();
        if self.options.lazy_checkpoint_batches > 0
            && self.dirty_batches >= self.options.lazy_checkpoint_batches
        {
            self.checkpoint()?;
        }
        Ok(results)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::io::{BufRead, BufReader, Write};
    use std::path::PathBuf;
    use std::process::{Child, ChildStdout, Command, Stdio};
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::mpsc;
    use std::time::{Duration, Instant};

    static NEXT_DB: AtomicU64 = AtomicU64::new(1);

    struct TempDb {
        dir: PathBuf,
    }

    impl TempDb {
        fn new(tag: &str) -> Self {
            let n = NEXT_DB.fetch_add(1, Ordering::SeqCst);
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let dir = std::env::temp_dir().join(format!(
                "jawnql-txn-{tag}-{}-{nanos}-{n}",
                std::process::id()
            ));
            fs::create_dir_all(&dir).unwrap();
            TempDb { dir }
        }

        fn db(&self) -> PathBuf {
            self.dir.join("test.jawnql")
        }

        fn wal(&self) -> PathBuf {
            let mut s = self.db().as_os_str().to_os_string();
            s.push(".jwal");
            PathBuf::from(s)
        }
    }

    impl Drop for TempDb {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn key() -> [u8; 32] {
        [7u8; 32]
    }

    fn value(v: &str) -> Vec<u8> {
        v.as_bytes().to_vec()
    }

    fn opts() -> DurableOptions {
        DurableOptions {
            idle_checkpoint_ms: 0,
            lazy_checkpoint_batches: 0,
            ..DurableOptions::default()
        }
    }

    #[test]
    fn commits_persist_and_recover_from_the_wal_alone() {
        let tmp = TempDb::new("persist");
        let path = tmp.db();
        {
            let mut store = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
            let mut t1 = store.begin(Isolation::Snapshot);
            store.put(&mut t1, "settings", "a", value("one"));
            store.put(&mut t1, "settings", "b", value("two"));
            assert_eq!(store.commit_txn(t1).unwrap(), 1);

            let mut t2 = store.begin(Isolation::Snapshot);
            store.delete(&mut t2, "settings", "b");
            store.put(&mut t2, "appointments", "u1", value("row"));
            assert_eq!(store.commit_txn(t2).unwrap(), 2);
            assert_eq!(store.metrics().batches, 2);
            assert_eq!(store.metrics().fsyncs, 2);
            // Dropped without a checkpoint: the pages exist only in the WAL.
            assert!(fs::metadata(tmp.wal()).unwrap().len() > 96);
        }

        let mut reopened = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
        let metrics = reopened.metrics();
        assert_eq!(metrics.recovered_batches, 2);
        assert_eq!(metrics.recovered_commits, 2);
        assert_eq!(reopened.last_commit(), 2);
        assert_eq!(reopened.visible_at(1, "settings", "a"), Some(&value("one")));
        assert_eq!(reopened.visible_at(1, "settings", "b"), Some(&value("two")));
        assert_eq!(reopened.visible_at(2, "settings", "b"), None);
        assert_eq!(
            reopened.visible_at(2, "appointments", "u1"),
            Some(&value("row"))
        );

        // Commit ids continue after the recovered ones.
        let mut t3 = reopened.begin(Isolation::Snapshot);
        reopened.put(&mut t3, "settings", "c", value("three"));
        assert_eq!(reopened.commit_txn(t3).unwrap(), 3);
    }

    #[test]
    fn group_commit_flushes_one_storage_commit_in_total_order() {
        let tmp = TempDb::new("group");
        let path = tmp.db();
        let mut store = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();

        let mut ids = Vec::new();
        for i in 0..3 {
            let mut txn = store.begin(Isolation::Snapshot);
            store.put(&mut txn, "t", &format!("k{i}"), value(&format!("v{i}")));
            ids.push(store.queue_commit(txn));
        }
        assert_eq!(store.pending(), 3);
        let results = store.flush().unwrap();
        assert_eq!(results.len(), 3);
        for (i, (txn_id, outcome)) in results.iter().enumerate() {
            assert_eq!(*txn_id, ids[i]);
            assert_eq!(*outcome.as_ref().unwrap(), i as u64 + 1);
        }
        assert_eq!(store.pending(), 0);
        let metrics = store.metrics();
        assert_eq!(metrics.batches, 1);
        assert_eq!(metrics.fsyncs, 1, "one storage commit / one fsync per batch");
        assert_eq!(metrics.commits, 3);
        drop(store);

        let reopened = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
        assert_eq!(reopened.last_commit(), 3);
        assert_eq!(reopened.visible_at(3, "t", "k2"), Some(&value("v2")));
        assert_eq!(reopened.metrics().recovered_batches, 1);
        assert_eq!(reopened.metrics().recovered_commits, 3);
    }

    #[test]
    fn batch_conflict_keeps_bystander_and_retry_api_recovers() {
        let tmp = TempDb::new("conflict");
        let path = tmp.db();
        let mut store = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();

        let mut a = store.begin(Isolation::Snapshot);
        let mut b = store.begin(Isolation::Snapshot);
        let mut c = store.begin(Isolation::Snapshot);
        store.put(&mut a, "t", "k", value("from-a"));
        store.put(&mut b, "t", "k", value("from-b"));
        store.put(&mut c, "t", "z", value("bystander"));
        let a_id = store.queue_commit(a);
        let b_id = store.queue_commit(b);
        let c_id = store.queue_commit(c);
        let results = store.flush().unwrap();
        assert_eq!(results[0].0, a_id);
        assert_eq!(results[1].0, b_id);
        assert_eq!(results[2].0, c_id);
        assert_eq!(results[0].1.as_ref().unwrap(), &1);
        match &results[1].1 {
            Err(DurableError::Txn(TxnError::WriteConflict { key, winner_commit })) => {
                assert_eq!(key, &("t".to_string(), "k".to_string()));
                assert_eq!(*winner_commit, 1);
            }
            other => panic!("expected a batch-mate write conflict, got {other:?}"),
        }
        assert_eq!(results[2].1.as_ref().unwrap(), &2, "bystander commits");
        assert_eq!(store.metrics().conflicts, 1);
        assert_eq!(store.metrics().commits, 2);
        assert_eq!(store.visible_at(2, "t", "k"), Some(&value("from-a")));
        assert_eq!(store.visible_at(2, "t", "z"), Some(&value("bystander")));

        // The loser retries its body on a fresh snapshot and lands.
        let id = store
            .commit_with_retry(Isolation::Snapshot, 3, |s, txn| {
                let current = s.get(txn, "t", "k").unwrap();
                let next = format!("{}-retry", String::from_utf8(current).unwrap());
                s.put(txn, "t", "k", value(&next));
            })
            .unwrap();
        assert_eq!(id, 3);
        assert_eq!(store.visible_at(3, "t", "k"), Some(&value("from-a-retry")));
    }

    #[test]
    fn serializable_retry_reruns_the_body_on_a_fresh_snapshot() {
        let tmp = TempDb::new("serializable");
        let path = tmp.db();
        let mut store = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
        let mut seed = store.begin(Isolation::Snapshot);
        store.put(&mut seed, "acct", "a", value("100"));
        store.put(&mut seed, "acct", "b", value("100"));
        assert_eq!(store.commit_txn(seed).unwrap(), 1);

        let mut attempts = 0;
        let mut saw_a = Vec::new();
        let id = store
            .commit_with_retry(Isolation::Serializable, 2, |s, txn| {
                attempts += 1;
                let a = s.get(txn, "acct", "a").unwrap();
                let a_text = String::from_utf8(a.clone()).unwrap();
                saw_a.push(a_text.clone());
                if attempts == 1 {
                    // A competing transaction moves money between the read
                    // and our commit: the first attempt must fail validation.
                    let mut mover = s.begin(Isolation::Snapshot);
                    s.put(&mut mover, "acct", "a", value("60"));
                    s.commit_txn(mover).unwrap();
                }
                let moved = format!("{}", a_text.parse::<i64>().unwrap() + 40);
                s.put(txn, "acct", "b", value(&moved));
            })
            .unwrap();
        assert_eq!(attempts, 2);
        assert_eq!(saw_a, vec!["100".to_string(), "60".to_string()]);
        assert_eq!(id, 3);
        assert_eq!(store.visible_at(3, "acct", "b"), Some(&value("100")));
        assert!(store.metrics().conflicts >= 1);
    }

    #[test]
    fn torn_wal_tail_keeps_only_completed_batches() {
        let tmp = TempDb::new("torn");
        let path = tmp.db();
        let wal = tmp.wal();
        {
            let mut store = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
            let mut t1 = store.begin(Isolation::Snapshot);
            store.put(&mut t1, "t", "k1", value("first"));
            assert_eq!(store.commit_txn(t1).unwrap(), 1);
            let wal_len_after_first = fs::metadata(&wal).unwrap().len();

            let mut t2 = store.begin(Isolation::Snapshot);
            store.put(&mut t2, "t", "k2", value("second"));
            assert_eq!(store.commit_txn(t2).unwrap(), 2);

            // Simulate a crash part-way through the second commit's WAL append.
            let file = fs::OpenOptions::new().write(true).open(&wal).unwrap();
            file.set_len(wal_len_after_first + 10).unwrap();
            file.sync_data().unwrap();
        }
        let mut reopened = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
        assert_eq!(reopened.last_commit(), 1);
        assert_eq!(reopened.visible_at(1, "t", "k1"), Some(&value("first")));
        assert_eq!(reopened.visible_at(2, "t", "k2"), None);
        assert_eq!(reopened.metrics().recovered_commits, 1);

        let mut t3 = reopened.begin(Isolation::Snapshot);
        reopened.put(&mut t3, "t", "k3", value("third"));
        assert_eq!(reopened.commit_txn(t3).unwrap(), 2);
    }

    #[test]
    fn lazy_and_idle_checkpoints_recycle_the_wal() {
        let tmp = TempDb::new("checkpoint");
        let path = tmp.db();
        let wal = tmp.wal();
        let mut options = opts();
        options.lazy_checkpoint_batches = 2;
        options.idle_checkpoint_ms = 50;
        let mut store = DurableTxnStore::open_or_create(&path, &key(), options).unwrap();

        for i in 0..2 {
            let mut txn = store.begin(Isolation::Snapshot);
            store.put(&mut txn, "t", &format!("k{i}"), value("v"));
            store.commit_txn(txn).unwrap();
        }
        assert_eq!(store.metrics().checkpoints, 1, "lazy threshold checkpoints");
        assert_eq!(store.dirty_batches(), 0);
        assert_eq!(store.metrics().fsyncs, 2);

        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "t", "idle", value("v"));
        store.commit_txn(txn).unwrap();
        assert_eq!(store.dirty_batches(), 1);
        let last = store.last_commit_ms();
        assert!(!store.maybe_checkpoint(last).unwrap(), "not idle yet");
        assert!(store.maybe_checkpoint(last + 50).unwrap(), "idle triggers");
        assert_eq!(store.metrics().checkpoints, 2);
        assert_eq!(store.dirty_batches(), 0);
        assert!(
            fs::metadata(&wal).unwrap().len() <= 96,
            "checkpoint recycles the WAL"
        );
        drop(store);

        let reopened = DurableTxnStore::open_or_create(&path, &key(), options).unwrap();
        assert_eq!(reopened.last_commit(), 3);
        assert_eq!(reopened.visible_at(3, "t", "idle"), Some(&value("v")));
    }

    #[test]
    fn oversized_request_is_reported_and_the_queue_keeps_moving() {
        let tmp = TempDb::new("too-large");
        let path = tmp.db();
        let mut store = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
        let big = vec![b'x'; 9000];
        let mut t1 = store.begin(Isolation::Snapshot);
        store.put(&mut t1, "t", "big", big);
        let big_err = store.commit_txn(t1).unwrap_err();
        assert_eq!(big_err.code(), "TXN_BATCH_TOO_LARGE");
        assert!(matches!(big_err, DurableError::TooLarge { .. }));

        let mut t2 = store.begin(Isolation::Snapshot);
        store.put(&mut t2, "t", "small", value("ok"));
        assert_eq!(store.commit_txn(t2).unwrap(), 1);
        assert_eq!(store.visible_at(1, "t", "small"), Some(&value("ok")));
    }

    #[test]
    fn many_queued_writers_share_batches_with_a_total_order() {
        let tmp = TempDb::new("many");
        let path = tmp.db();
        let mut options = opts();
        options.max_batch = 8;
        let mut store = DurableTxnStore::open_or_create(&path, &key(), options).unwrap();

        // 20 disjoint writers: one full batch of 8, one of 8, one of 4.
        let mut expected = 0u64;
        for wave in 0..3 {
            let count = if wave < 2 { 8 } else { 4 };
            for i in 0..count {
                let mut txn = store.begin(Isolation::Snapshot);
                store.put(&mut txn, "t", &format!("w{wave}-{i}"), value("v"));
                store.queue_commit(txn);
            }
            assert_eq!(store.should_flush(), count >= 8, "a full batch is flush-ready");
            let results = store.flush().unwrap();
            assert_eq!(results.len(), count);
            for (_, outcome) in results {
                expected += 1;
                assert_eq!(outcome.unwrap(), expected);
            }
        }
        assert_eq!(store.pending(), 0);
        let metrics = store.metrics();
        assert_eq!(metrics.batches, 3);
        assert_eq!(metrics.fsyncs, 3);
        assert_eq!(metrics.commits, 20);
        assert_eq!(store.last_commit(), 20);
        drop(store);

        let reopened = DurableTxnStore::open_or_create(&path, &key(), options).unwrap();
        assert_eq!(reopened.last_commit(), 20);
        assert_eq!(reopened.visible_at(20, "t", "w2-3"), Some(&value("v")));
    }

    // ===== Multi-process / kill-9 durable-boundary tests (slice 2, job 702) =====
    //
    // The in-process tests above simulate a torn WAL with `set_len`; these
    // tests cross the real process boundary: a writer runs in a re-executed
    // child process (the single-writer `jawnqld` stand-in, since the embedded
    // store has no multi-writer file lock), the parent kills it with SIGKILL
    // at WAL/checkpoint/superblock moments, and a fresh process reopens and
    // recovers. The child re-runs this same test binary filtered to
    // `jawnql_worker_dispatch`, which calls `process::exit` before the harness
    // runs any parent test in the child.

    /// Unique libtest filter for the re-exec worker entry point.
    const WORKER_FILTER: &str = "jawnql_worker_dispatch";

    fn parse_commit(line: &str) -> Option<u64> {
        let rest = line.strip_prefix("COMMIT ")?;
        rest.trim().parse::<u64>().ok()
    }

    /// Spawn the writer child. `rounds = None` runs until the parent kills it.
    fn spawn_writer(
        db: &std::path::Path,
        rounds: Option<u64>,
        lazy_checkpoint_batches: u64,
        idle_checkpoint_ms: u64,
    ) -> Child {
        let exe = std::env::current_exe().expect("current test binary path");
        let mut cmd = Command::new(exe);
        cmd.arg(WORKER_FILTER)
            .arg("--nocapture")
            .env("JAWNQL_TXN_WORKER", "writer")
            .env("JAWNQL_TXN_DB", db.as_os_str())
            .env("JAWNQL_TXN_LAZY", lazy_checkpoint_batches.to_string())
            .env("JAWNQL_TXN_IDLE", idle_checkpoint_ms.to_string())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        if let Some(r) = rounds {
            cmd.env("JAWNQL_TXN_ROUNDS", r.to_string());
        }
        cmd.spawn().expect("spawn writer child process")
    }

    /// Move a child's piped stdout onto a reader thread that forwards lines
    /// to a channel, so a chatty killed child can never block on a full pipe.
    fn reader_thread(stdout: ChildStdout) -> mpsc::Receiver<String> {
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let reader = BufReader::new(stdout);
            for line in reader.lines().flatten() {
                let _ = tx.send(line);
            }
        });
        rx
    }

    /// Run an infinite writer child, wait until it has acknowledged at least
    /// `min_markers` committed batches, then SIGKILL and reap it. Returns the
    /// highest commit id the child printed before the kill.
    fn kill_writer_after(
        db: &std::path::Path,
        min_markers: u64,
        lazy_checkpoint_batches: u64,
        idle_checkpoint_ms: u64,
    ) -> u64 {
        let mut child = spawn_writer(db, None, lazy_checkpoint_batches, idle_checkpoint_ms);
        let stdout = child.stdout.take().expect("piped child stdout");
        let rx = reader_thread(stdout);

        let mut count = 0u64;
        let mut highest = 0u64;
        let deadline = Instant::now() + Duration::from_secs(120);
        while count < min_markers {
            let left = deadline
                .checked_duration_since(Instant::now())
                .unwrap_or(Duration::ZERO);
            match rx.recv_timeout(left) {
                Ok(line) => {
                    if let Some(id) = parse_commit(&line) {
                        count += 1;
                        highest = id;
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    panic!(
                        "timed out waiting for {min_markers} COMMIT markers, got {count} (highest {highest})"
                    );
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    let _ = child.wait();
                    panic!(
                        "writer child exited before {min_markers} markers, got {count} (highest {highest})"
                    );
                }
            }
        }
        let _ = child.kill(); // SIGKILL on Unix: real process death, no destructors.
        let _ = child.wait().expect("reap killed writer");
        highest
    }

    /// Run a finite writer child to clean exit and return its highest commit.
    fn run_writer_clean(
        db: &std::path::Path,
        rounds: u64,
        lazy_checkpoint_batches: u64,
        idle_checkpoint_ms: u64,
    ) -> u64 {
        let mut child = spawn_writer(db, Some(rounds), lazy_checkpoint_batches, idle_checkpoint_ms);
        let stdout = child.stdout.take().expect("piped child stdout");
        let rx = reader_thread(stdout);

        let mut highest = 0u64;
        let deadline = Instant::now() + Duration::from_secs(120);
        loop {
            let left = deadline
                .checked_duration_since(Instant::now())
                .unwrap_or(Duration::ZERO);
            match rx.recv_timeout(left) {
                Ok(line) => {
                    if let Some(id) = parse_commit(&line) {
                        highest = id;
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    panic!("clean writer timed out after {rounds} rounds, highest {highest}");
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        }
        let status = child.wait().expect("wait clean writer");
        assert!(status.success(), "writer child exited {:?}", status.code());
        highest
    }

    /// Child-process entry point. Runs the writer loop and exits the process.
    fn worker_writer() -> i32 {
        let db = match std::env::var("JAWNQL_TXN_DB") {
            Ok(p) => PathBuf::from(p),
            Err(_) => {
                eprintln!("worker: missing JAWNQL_TXN_DB");
                return 2;
            }
        };
        let rounds = std::env::var("JAWNQL_TXN_ROUNDS")
            .ok()
            .and_then(|s| s.parse::<u64>().ok());
        let lazy = std::env::var("JAWNQL_TXN_LAZY")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let idle = std::env::var("JAWNQL_TXN_IDLE")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);

        let mut options = opts();
        options.lazy_checkpoint_batches = lazy;
        options.idle_checkpoint_ms = idle;

        let mut store = match DurableTxnStore::open_or_create(&db, &key(), options) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("worker: open_or_create failed: {e}");
                return 1;
            }
        };

        let mut done = 0u64;
        loop {
            if let Some(r) = rounds {
                if done >= r {
                    break;
                }
            }
            // Single writer process: the next commit id is last+1 and no
            // conflict is possible, so the staged key can name its own id.
            let next = store.last_commit() + 1;
            let mut txn = store.begin(Isolation::Snapshot);
            store.put(&mut txn, "stress", "counter", value(&next.to_string()));
            store.put(
                &mut txn,
                "stress",
                &format!("k{next}"),
                value(&format!("v{next}")),
            );
            match store.commit_txn(txn) {
                Ok(cid) => {
                    if cid != next {
                        eprintln!("worker: expected commit {next}, got {cid}");
                        return 1;
                    }
                    println!("COMMIT {cid}");
                    let _ = std::io::stdout().flush();
                }
                Err(e) => {
                    eprintln!("worker: commit failed: {e}");
                    return 1;
                }
            }
            done += 1;
        }
        let _ = std::io::stdout().flush();
        0
    }

    /// Re-exec dispatch test. In a normal `cargo test` run `JAWNQL_TXN_WORKER`
    /// is unset and this is a no-op; spawned children run with the filter and
    /// the env var, execute [`worker_writer`], and exit before the harness can
    /// run any parent test in the child process.
    #[test]
    fn jawnql_worker_dispatch() {
        let mode = match std::env::var("JAWNQL_TXN_WORKER") {
            Ok(m) => m,
            Err(_) => return,
        };
        let code = match mode.as_str() {
            "writer" => worker_writer(),
            other => {
                eprintln!("jawnql worker: unknown mode {other}");
                2
            }
        };
        std::process::exit(code);
    }

    #[test]
    fn kill_9_writer_is_recovered_by_a_fresh_process() {
        let tmp = TempDb::new("kill9");
        let path = tmp.db();

        // Infinite WAL-only writer (no checkpoint): committed batches exist
        // only in the encrypted redo log. SIGKILL after 8 acknowledged commits.
        let acked = kill_writer_after(&path, 8, 0, 0);
        assert!(acked >= 8, "acked {acked}");

        // This test process is a fresh OS process relative to the killed child:
        // open, run WAL/superblock recovery and replay committed pages.
        let mut store = DurableTxnStore::open_or_create(&path, &key(), opts())
            .expect("reopen after kill -9 recovers the durable WAL");
        let lc = store.last_commit();
        assert!(lc >= acked, "recovered last_commit {lc} must include acked {acked}");
        assert_eq!(
            store.metrics().recovered_commits,
            lc,
            "every committed batch replays into the MVCC map"
        );
        // The last recovered batch is whole: both writes of that batch landed.
        assert_eq!(
            store.visible_at(lc, "stress", "counter"),
            Some(&value(&lc.to_string()))
        );
        assert_eq!(
            store.visible_at(lc, "stress", &format!("k{lc}")),
            Some(&value(&format!("v{lc}")))
        );
        // Every acknowledged prefix key survived the real kill.
        for id in 1..=acked {
            assert_eq!(
                store.visible_at(lc, "stress", &format!("k{id}")),
                Some(&value(&format!("v{id}"))),
                "acknowledged k{id} survived kill -9"
            );
        }

        // The recovered store keeps accepting writes and re-recovering.
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "stress", "after", value("ok"));
        let nid = store.commit_txn(txn).expect("commit after recovery");
        assert_eq!(nid, lc + 1);
        drop(store);

        let reopened = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();
        assert_eq!(reopened.last_commit(), nid);
        assert_eq!(
            reopened.visible_at(nid, "stress", "after"),
            Some(&value("ok"))
        );
    }

    #[test]
    fn kill_9_during_checkpoints_and_writer_generations_recover_in_order() {
        let tmp = TempDb::new("gens");
        let path = tmp.db();

        // Generation 1: a clean writer process commits 5 batches and exits.
        let g1 = run_writer_clean(&path, 5, 0, 0);
        assert_eq!(g1, 5);

        // Generation 2: SIGKILL a WAL-only writer after 3 markers (resumes at 6).
        let g2 = kill_writer_after(&path, 3, 0, 0);
        assert!(g2 >= 8, "gen2 commits 6,7,8 before the kill: {g2}");

        // Generations 3 and 4 checkpoint every batch (lazy=1), so real SIGKILLs
        // land around WAL append, page checkpoint, dual superblock slot write
        // and WAL truncate. Each child is killed and reaped before the next
        // opens the same file (single-writer / future jawnqld model).
        let g3 = kill_writer_after(&path, 4, 1, 0);
        assert!(g3 > g2, "gen3 resumes after gen2: {g3} > {g2}");
        let g4 = kill_writer_after(&path, 4, 1, 0);
        assert!(g4 > g3, "gen4 resumes after gen3: {g4} > {g3}");

        // Final fresh-process recovery across every kill and checkpoint.
        let mut store = DurableTxnStore::open_or_create(&path, &key(), opts())
            .expect("reopen after repeated kill -9 and checkpoint");
        let lc = store.last_commit();
        // 5 clean + at least 3 + 4 + 4 marker-acknowledged commits.
        assert!(
            lc >= 16,
            "expected >=16 recovered commits, got {lc} (g1={g1} g2={g2} g3={g3} g4={g4})"
        );

        // The generation-1 prefix survives all later kills and WAL recycling.
        for id in 1..=5u64 {
            assert_eq!(
                store.visible_at(lc, "stress", &format!("k{id}")),
                Some(&value(&format!("v{id}"))),
                "gen1 k{id} persists across kills/checkpoints"
            );
        }
        // The last recovered batch is whole and the store remains writable.
        assert_eq!(
            store.visible_at(lc, "stress", "counter"),
            Some(&value(&lc.to_string()))
        );
        assert_eq!(
            store.visible_at(lc, "stress", &format!("k{lc}")),
            Some(&value(&format!("v{lc}")))
        );
        // The killed generations recover into a consistent store with every
        // acknowledged batch present. Appending a NEW batch after this recovery
        // and reopening can lose it when a recycled WAL reset its LSN below the
        // persisted checkpoint_lsn (a jawnql-storage defect); that end-to-end
        // append/reopen durability is pinned by the ignored regression test
        // `checkpoint_recycle_reopen_append_is_not_lost` below.
    }

    /// Slice-2 remainder (job 00000702): deterministic reproduction of the
    /// post-checkpoint-recycle append loss found by the multi-process kill
    /// stress. `checkpoint()` persists `checkpoint_lsn = wal_lsn` and truncates
    /// the WAL to its header (`engine/crates/jawnql-storage/src/lib.rs:1352`,
    /// `:1390`); reopening a header-only recycled WAL scans `last_lsn = 0`
    /// (`:1696`,`:1715`) so `wal_lsn` resets while the superblock keeps the high
    /// water mark. New appends then reuse low LSNs and recovery skips them as
    /// already checkpointed (`record.lsn <= checkpoint_lsn`, `:1103`), losing a
    /// cleanly committed batch on the next reopen. Blocked on the storage slice
    /// owner (Fran, claim 00000021 / agent/jawnql-storage-fix; see
    /// t/jawnql-storage-core.t #34 and emergency #00000805). Enable after storage
    /// keeps the WAL LSN monotonic across recycle/reopen (persist the next LSN in
    /// the WAL header, or initialise wal_lsn to max(checkpoint_lsn, scanned)).
    #[test]
    #[ignore = "blocked on jawnql-storage WAL LSN reset after checkpoint recycle/reopen (lib.rs:1103/1352/1390/1696); owner Fran claim 00000021 / storage-fix, t/jawnql-storage-core.t #34, job 00000702 remainder"]
    fn checkpoint_recycle_reopen_append_is_not_lost() {
        let tmp = TempDb::new("lsn-reset");
        let path = tmp.db();
        let key = key();

        // Three committed batches, then a checkpoint: the WAL is recycled to
        // its header and checkpoint_lsn is persisted at the high water mark.
        let mut store = DurableTxnStore::open_or_create(&path, &key, opts()).unwrap();
        for i in 0..3 {
            let mut txn = store.begin(Isolation::Snapshot);
            store.put(&mut txn, "t", &format!("k{i}"), value("v"));
            store.commit_txn(txn).unwrap();
        }
        store.checkpoint().unwrap();
        drop(store);

        // Reopen the recycled store: recovery replays the checkpointed pages.
        let mut store = DurableTxnStore::open_or_create(&path, &key, opts()).unwrap();
        assert_eq!(store.last_commit(), 3);

        // A new WAL-only commit reuses low LSNs after the reset; it is fsynced
        // and the process closes cleanly (no checkpoint in this session).
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "t", "after", value("z"));
        let nid = store.commit_txn(txn).unwrap();
        assert_eq!(nid, 4);
        drop(store);

        // The next reopen must recover the new batch, not skip it as old WAL.
        let reopened = DurableTxnStore::open_or_create(&path, &key, opts()).unwrap();
        assert_eq!(
            reopened.last_commit(),
            nid,
            "post-recovery append must survive reopen (recovered {})",
            reopened.last_commit()
        );
        assert_eq!(
            reopened.visible_at(nid, "t", "after"),
            Some(&value("z"))
        );
    }

    #[test]
    fn group_commit_throughput_keeps_one_fsync_per_batch() {
        let tmp = TempDb::new("throughput");
        let path = tmp.db();
        let mut store = DurableTxnStore::open_or_create(&path, &key(), opts()).unwrap();

        // 2000 disjoint writers queued in waves of max_batch (64); each wave is
        // one group-commit batch = one WAL append + one fdatasync.
        let total = 2000u64;
        let start = Instant::now();
        let mut done = 0u64;
        while done < total {
            let mut queued = 0u64;
            while queued < 64 && done < total {
                let mut txn = store.begin(Isolation::Snapshot);
                store.put(&mut txn, "bench", &format!("k{done}"), value("v"));
                store.queue_commit(txn);
                done += 1;
                queued += 1;
            }
            let outcomes = store.flush().expect("group flush");
            for (_, outcome) in outcomes {
                outcome.expect("queued writer commits");
            }
        }
        let elapsed = start.elapsed();
        let m = store.metrics();

        assert_eq!(m.commits, total, "all disjoint writers commit");
        assert_eq!(m.fsyncs, m.batches, "one fdatasync per group-commit batch (decision 17)");
        assert!(
            m.batches < m.commits,
            "group commit amortizes fsync: {} batches for {} commits",
            m.batches,
            m.commits
        );
        eprintln!(
            "SCORECARD jawnql-txn durable group-commit: {total} commits in {:.3}s = {:.0} ops/s; {} batches, {} fsyncs, {} checkpoints, {} recovered",
            elapsed.as_secs_f64(),
            total as f64 / elapsed.as_secs_f64().max(f64::MIN_POSITIVE),
            m.batches,
            m.fsyncs,
            m.checkpoints,
            m.recovered_commits
        );
    }
}
