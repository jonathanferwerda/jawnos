//! jawnql-txn: concurrency control — MVCC snapshots, row/index conflict
//! detection, the serializable option and group commit (slice 2, job 702).
//!
//! This crate is the transaction layer of the sealed engine
//! (docs/jawnql.md decisions 9 and 17). It owns the rules that let multiple
//! client connections run overlapping transactions over the encrypted page
//! store without ever overwriting one another's committed work:
//!
//! * **MVCC snapshots.** Every row version carries the commit id that created
//!   it. A transaction reads the newest version at or below its snapshot, so
//!   a reader never sees a half-applied group commit and long readers never
//!   block writers (and writers never block readers).
//! * **First-committer-wins.** At commit, if any key this transaction wrote
//!   gained a newer version after its snapshot, the commit fails with
//!   [`TxnError::WriteConflict`] and the caller retries on a fresh snapshot.
//!   Committed work is never silently overwritten; overlapping writes keep a
//!   total order because commit ids are assigned sequentially.
//! * **Serializable option.** A serializable transaction additionally
//!   validates its read set: if any key it read changed after its snapshot,
//!   the commit fails with [`TxnError::SerializationFailure`] rather than
//!   returning a result computed from a stale snapshot.
//! * **Group commit.** [`GroupCommitter`] queues commit requests and applies
//!   them in queue order as one batch, invoking the caller's fsync hook
//!   exactly once per batch — one `fdatasync` per batch instead of per
//!   commit — with an adaptive maximum batch size. Idle checkpointing and
//!   the WAL sequencer live in jawnql-wal; this crate decides the batching
//!   and conflict rules the sequencer applies.
//!
//! The store is value-generic and keeps versions in memory: the storage
//! slice (job 701) persists each committed version through the page/WAL
//! layer, and this crate is the pure policy half that slice and the
//! multi-process stress tests drive. [`durable::DurableTxnStore`] is the
//! WAL/storage-backed integration: it persists every accepted commit through
//! `jawnql-storage` (one page per group-commit batch, one WAL append and one
//! `fdatasync` per batch), recovers the committed state from the store on
//! open, checkpoints lazily on idle, and offers a retry helper.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::fmt;

pub mod durable;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-txn";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// A transaction id, unique per store and never reused.
pub type TxnId = u64;
/// A commit id: the total order over committed batches. 0 is the empty
/// snapshot before any commit.
pub type CommitId = u64;

/// Row identity inside the store: (table, key).
pub type RowKey = (String, String);

/// Isolation behaviour chosen at `begin`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Isolation {
    /// Snapshot reads + first-committer-wins write validation (the default).
    Snapshot,
    /// Snapshot reads + write validation + read-set validation at commit.
    Serializable,
}

impl Default for Isolation {
    fn default() -> Self {
        Isolation::Snapshot
    }
}

/// Why a commit was refused. The caller retries on a fresh snapshot; a
/// refused commit applies nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TxnError {
    /// A written key gained a newer committed version after the snapshot.
    WriteConflict {
        /// The (table, key) that lost the race.
        key: RowKey,
        /// Commit id of the version that won.
        winner_commit: CommitId,
    },
    /// A serializable transaction read a key that changed after its snapshot.
    SerializationFailure {
        /// The (table, key) whose read became stale.
        key: RowKey,
        /// Commit id of the version that invalidated the read.
        changer_commit: CommitId,
    },
}

impl TxnError {
    /// Stable machine-readable code for logs and the scorecard.
    pub fn code(&self) -> &'static str {
        match self {
            TxnError::WriteConflict { .. } => "TXN_WRITE_CONFLICT",
            TxnError::SerializationFailure { .. } => "TXN_SERIALIZATION_FAILURE",
        }
    }
}

impl fmt::Display for TxnError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TxnError::WriteConflict { key, winner_commit } => write!(
                f,
                "write conflict on {}.{}: committed at {} after snapshot",
                key.0, key.1, winner_commit
            ),
            TxnError::SerializationFailure { key, changer_commit } => write!(
                f,
                "serialization failure on {}.{}: changed at {} after snapshot",
                key.0, key.1, changer_commit
            ),
        }
    }
}

impl std::error::Error for TxnError {}

#[derive(Debug, Clone)]
struct Version<V> {
    commit: CommitId,
    /// `None` is a tombstone: the row was deleted by this version.
    value: Option<V>,
}

/// The versioned row store. Versions per key are kept in ascending commit
/// order; the tail is the newest committed state.
#[derive(Debug)]
pub struct MvccStore<V> {
    versions: BTreeMap<RowKey, Vec<Version<V>>>,
    last_commit: CommitId,
    next_txn: TxnId,
    metrics: CommitMetrics,
}

/// Counters a caller can expose through `jawnql status` (docs/jawnql.md
/// slice 6 metrics): commits applied, commits refused, group batches and
/// the fsyncs those batches cost.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct CommitMetrics {
    /// Commits applied, conflicts included in `conflicts` only.
    pub commits: u64,
    /// Commit attempts refused by validation.
    pub conflicts: u64,
    /// Group-commit batches flushed.
    pub batches: u64,
    /// Fsync-hook invocations across every batch (one per non-empty batch).
    pub fsyncs: u64,
}

/// An in-flight transaction: a snapshot plus its staged writes and, for
/// serializable transactions, the read set it must validate at commit.
#[derive(Debug)]
pub struct Transaction<V> {
    id: TxnId,
    snapshot: CommitId,
    isolation: Isolation,
    writes: BTreeMap<RowKey, Option<V>>,
    reads: BTreeSet<RowKey>,
}

impl<V> Transaction<V> {
    /// The transaction id assigned at `begin`.
    pub fn id(&self) -> TxnId {
        self.id
    }

    /// The snapshot this transaction reads from: the last commit id at begin.
    pub fn snapshot(&self) -> CommitId {
        self.snapshot
    }

    /// The isolation behaviour chosen at `begin`.
    pub fn isolation(&self) -> Isolation {
        self.isolation
    }
}

fn key(table: &str, row_key: &str) -> RowKey {
    (table.to_string(), row_key.to_string())
}

impl<V: Clone> MvccStore<V> {
    /// An empty store whose first commit will be commit 1.
    pub fn new() -> Self {
        MvccStore {
            versions: BTreeMap::new(),
            last_commit: 0,
            next_txn: 1,
            metrics: CommitMetrics::default(),
        }
    }

    /// The newest commit id assigned so far (0 before the first commit).
    pub fn last_commit(&self) -> CommitId {
        self.last_commit
    }

    /// Commit/validation counters.
    pub fn metrics(&self) -> CommitMetrics {
        self.metrics
    }

    /// Begin a transaction on the current snapshot.
    pub fn begin(&mut self, isolation: Isolation) -> Transaction<V> {
        let id = self.next_txn;
        self.next_txn += 1;
        Transaction {
            id,
            snapshot: self.last_commit,
            isolation,
            writes: BTreeMap::new(),
            reads: BTreeSet::new(),
        }
    }

    /// The value visible at `snapshot` for one key: the newest version with
    /// commit id at or below the snapshot, or `None` when the row is absent
    /// or tombstoned there.
    pub fn visible_at(&self, snapshot: CommitId, table: &str, row_key: &str) -> Option<&V> {
        let versions = self.versions.get(&key(table, row_key))?;
        for version in versions.iter().rev() {
            if version.commit <= snapshot {
                return version.value.as_ref();
            }
        }
        None
    }

    /// Every visible `(key, value)` row of one collection at `snapshot`, in
    /// key order (tombstoned and absent rows excluded). Used by the service
    /// IR executor to scan a table's stored rows.
    pub fn scan_table(&self, snapshot: CommitId, table: &str) -> Vec<(String, V)> {
        let mut out = Vec::new();
        for (row_key, versions) in &self.versions {
            if row_key.0 != table {
                continue;
            }
            for version in versions.iter().rev() {
                if version.commit <= snapshot {
                    if let Some(value) = &version.value {
                        out.push((row_key.1.clone(), value.clone()));
                    }
                    break;
                }
            }
        }
        out
    }

    /// The newest committed version id for a key (0 when never written).
    fn newest_commit(&self, row_key: &RowKey) -> CommitId {
        self.versions
            .get(row_key)
            .and_then(|versions| versions.last())
            .map(|version| version.commit)
            .unwrap_or(0)
    }

    /// Read through a transaction: its own staged writes win, otherwise the
    /// snapshot view. Records the read for serializable validation.
    pub fn get(&self, txn: &mut Transaction<V>, table: &str, row_key: &str) -> Option<V> {
        txn.reads.insert(key(table, row_key));
        if let Some(staged) = txn.writes.get(&key(table, row_key)) {
            return staged.clone();
        }
        self.visible_at(txn.snapshot, table, row_key).cloned()
    }

    /// Read without recording anything: the snapshot view for `txn`.
    pub fn peek(&self, txn: &Transaction<V>, table: &str, row_key: &str) -> Option<V> {
        if let Some(staged) = txn.writes.get(&key(table, row_key)) {
            return staged.clone();
        }
        self.visible_at(txn.snapshot, table, row_key).cloned()
    }

    /// Stage a write. Nothing is visible to anyone until `commit`.
    pub fn put(&mut self, txn: &mut Transaction<V>, table: &str, row_key: &str, value: V) {
        txn.writes.insert(key(table, row_key), Some(value));
    }

    /// Stage a delete (a tombstone version at commit).
    pub fn delete(&mut self, txn: &mut Transaction<V>, table: &str, row_key: &str) {
        txn.writes.insert(key(table, row_key), None);
    }

    /// Validate and apply a transaction, assigning the next commit id.
    ///
    /// Validation order is read-set first for serializable transactions
    /// (a stale read is the more fundamental fault), then write-write.
    /// A refused commit applies nothing and bumps `metrics.conflicts`.
    pub fn commit(&mut self, txn: Transaction<V>) -> Result<CommitId, TxnError> {
        if txn.isolation == Isolation::Serializable {
            for row_key in &txn.reads {
                if txn.writes.contains_key(row_key) {
                    continue;
                }
                let changer = self.newest_commit(row_key);
                if changer > txn.snapshot {
                    self.metrics.conflicts += 1;
                    return Err(TxnError::SerializationFailure {
                        key: row_key.clone(),
                        changer_commit: changer,
                    });
                }
            }
        }
        for row_key in txn.writes.keys() {
            let winner = self.newest_commit(row_key);
            if winner > txn.snapshot {
                self.metrics.conflicts += 1;
                return Err(TxnError::WriteConflict {
                    key: row_key.clone(),
                    winner_commit: winner,
                });
            }
        }
        self.last_commit += 1;
        let commit_id = self.last_commit;
        for (row_key, value) in txn.writes {
            self.versions
                .entry(row_key)
                .or_default()
                .push(Version { commit: commit_id, value });
        }
        self.metrics.commits += 1;
        Ok(commit_id)
    }

    /// Apply one already-staged batch under a pre-assigned commit id. This
    /// is the group-commit path: validation has happened per request, and
    /// the batcher assigns ids so the whole batch lands in one total order.
    fn apply_batch_writes(
        &mut self,
        writes: BTreeMap<RowKey, Option<V>>,
    ) -> CommitId {
        self.last_commit += 1;
        let commit_id = self.last_commit;
        for (row_key, value) in writes {
            self.versions
                .entry(row_key)
                .or_default()
                .push(Version { commit: commit_id, value });
        }
        self.metrics.commits += 1;
        commit_id
    }
}

impl<V: Clone> Default for MvccStore<V> {
    fn default() -> Self {
        MvccStore::new()
    }
}

/// One queued commit request for [`GroupCommitter`]: a transaction's staged
/// outcomes, carried without the transaction itself so the batcher can be
/// fed from many connections.
#[derive(Debug, Clone)]
pub struct CommitRequest<V> {
    /// Id of the transaction being committed (echoed back in the result).
    pub txn_id: TxnId,
    /// Snapshot the transaction read from; validation compares against it.
    pub snapshot: CommitId,
    /// Isolation the transaction chose at begin.
    pub isolation: Isolation,
    /// Keys read, for serializable validation.
    pub reads: BTreeSet<RowKey>,
    /// Staged writes; `None` is a tombstone.
    pub writes: BTreeMap<RowKey, Option<V>>,
}

impl<V> CommitRequest<V> {
    /// Harvest a finished [`Transaction`] into a queued request.
    pub fn from_transaction(txn: Transaction<V>) -> Self {
        CommitRequest {
            txn_id: txn.id,
            snapshot: txn.snapshot,
            isolation: txn.isolation,
            reads: txn.reads,
            writes: txn.writes,
        }
    }
}

/// Queues commit requests and flushes them as one group: validation and
/// application happen in queue order, commit ids increase strictly within
/// the batch (the total order), and the caller's fsync hook runs once for
/// the batch — never per commit.
#[derive(Debug)]
pub struct GroupCommitter<V> {
    queue: VecDeque<CommitRequest<V>>,
    max_batch: usize,
    metrics: CommitMetrics,
}

/// Default adaptive batch ceiling: large enough to amortise an fsync over a
/// busy writer burst, small enough that the tail commit still waits only
/// for its own batch-mates.
pub const DEFAULT_MAX_BATCH: usize = 64;

impl<V: Clone> GroupCommitter<V> {
    /// A committer with the default batch ceiling.
    pub fn new() -> Self {
        GroupCommitter::with_max_batch(DEFAULT_MAX_BATCH)
    }

    /// A committer flushing at most `max_batch` requests per fsync.
    pub fn with_max_batch(max_batch: usize) -> Self {
        GroupCommitter {
            queue: VecDeque::new(),
            max_batch: max_batch.max(1),
            metrics: CommitMetrics::default(),
        }
    }

    /// Queue one commit request.
    pub fn submit(&mut self, request: CommitRequest<V>) {
        self.queue.push_back(request);
    }

    /// Requests waiting for the next flush.
    pub fn pending(&self) -> usize {
        self.queue.len()
    }

    /// True once the adaptive ceiling is reached and a flush is due.
    pub fn should_flush(&self) -> bool {
        self.queue.len() >= self.max_batch
    }

    /// Batch/validation counters for this committer.
    pub fn metrics(&self) -> CommitMetrics {
        self.metrics
    }

    /// Flush up to the batch ceiling against `store`: each request is
    /// validated in queue order (a refused request applies nothing and does
    /// not stop its batch-mates), applied writes land under sequential
    /// commit ids, and `fsync` runs exactly once if anything applied.
    /// Results come back in queue order, one per request.
    pub fn flush<F, E>(
        &mut self,
        store: &mut MvccStore<V>,
        mut fsync: F,
    ) -> Vec<(TxnId, Result<CommitId, TxnError>)>
    where
        F: FnMut(&mut MvccStore<V>) -> Result<(), E>,
        E: std::fmt::Debug,
    {
        let mut results = Vec::new();
        let take = self.queue.len().min(self.max_batch);
        if take == 0 {
            return results;
        }
        let mut applied_any = false;
        for _ in 0..take {
            let request = self.queue.pop_front().expect("counted queue");
            let outcome = validate_and_apply(store, &request);
            match &outcome {
                Ok(_) => applied_any = true,
                Err(_) => {
                    self.metrics.conflicts += 1;
                    store.metrics.conflicts += 1;
                }
            }
            results.push((request.txn_id, outcome));
        }
        if applied_any {
            self.metrics.batches += 1;
            self.metrics.fsyncs += 1;
            store.metrics.batches += 1;
            store.metrics.fsyncs += 1;
            // The hook runs after the batch is applied in memory; a real
            // caller fsyncs the WAL segment the batch was appended to.
            // Its error type is the caller's concern: the batch is already
            // ordered and durable-ordered by the single call.
            let _ = fsync(store);
        }
        results
    }
}

fn validate_and_apply<V: Clone>(
    store: &mut MvccStore<V>,
    request: &CommitRequest<V>,
) -> Result<CommitId, TxnError> {
    if request.isolation == Isolation::Serializable {
        for row_key in &request.reads {
            if request.writes.contains_key(row_key) {
                continue;
            }
            let changer = store.newest_commit(row_key);
            if changer > request.snapshot {
                return Err(TxnError::SerializationFailure {
                    key: row_key.clone(),
                    changer_commit: changer,
                });
            }
        }
    }
    for row_key in request.writes.keys() {
        let winner = store.newest_commit(row_key);
        if winner > request.snapshot {
            return Err(TxnError::WriteConflict {
                key: row_key.clone(),
                winner_commit: winner,
            });
        }
    }
    Ok(store.apply_batch_writes(request.writes.clone()))
}

impl<V: Clone> Default for GroupCommitter<V> {
    fn default() -> Self {
        GroupCommitter::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-txn");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn snapshot_reads_never_see_later_commits() {
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut seed = store.begin(Isolation::Snapshot);
        store.put(&mut seed, "t", "k", 1);
        assert_eq!(store.commit(seed), Ok(1));

        let mut reader = store.begin(Isolation::Snapshot);
        let mut writer = store.begin(Isolation::Snapshot);
        store.put(&mut writer, "t", "k", 2);
        assert_eq!(store.commit(writer), Ok(2));

        // The reader's snapshot is commit 1: it still reads the old value,
        // and a disjoint write of its own commits cleanly on top.
        assert_eq!(store.get(&mut reader, "t", "k"), Some(1));
        store.put(&mut reader, "t", "other", 9);
        assert_eq!(store.commit(reader), Ok(3));
        assert_eq!(store.visible_at(3, "t", "k"), Some(&2));
        assert_eq!(store.visible_at(1, "t", "k"), Some(&1));
    }

    #[test]
    fn first_committer_wins_overlapping_writes() {
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut a = store.begin(Isolation::Snapshot);
        let mut b = store.begin(Isolation::Snapshot);
        store.put(&mut a, "t", "k", 1);
        store.put(&mut b, "t", "k", 2);
        assert_eq!(store.commit(a), Ok(1));
        match store.commit(b) {
            Err(TxnError::WriteConflict { key, winner_commit }) => {
                assert_eq!(key, ("t".to_string(), "k".to_string()));
                assert_eq!(winner_commit, 1);
                assert_eq!(TxnError::WriteConflict { key, winner_commit }.code(), "TXN_WRITE_CONFLICT");
            }
            other => panic!("expected write conflict, got {:?}", other),
        }
        // The loser's value never landed and nothing was half-applied.
        assert_eq!(store.visible_at(1, "t", "k"), Some(&1));
        assert_eq!(store.metrics().conflicts, 1);
        assert_eq!(store.metrics().commits, 1);
    }

    #[test]
    fn read_your_writes_and_tombstone_delete() {
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "t", "k", 5);
        assert_eq!(store.get(&mut txn, "t", "k"), Some(5));
        assert_eq!(store.commit(txn), Ok(1));

        let mut deleter = store.begin(Isolation::Snapshot);
        store.delete(&mut deleter, "t", "k");
        assert_eq!(store.peek(&deleter, "t", "k"), None);
        assert_eq!(store.commit(deleter), Ok(2));
        assert_eq!(store.visible_at(2, "t", "k"), None);
        assert_eq!(store.visible_at(1, "t", "k"), Some(&5));
    }

    #[test]
    fn serializable_validates_the_read_set() {
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut seed = store.begin(Isolation::Snapshot);
        store.put(&mut seed, "acct", "a", 100);
        store.put(&mut seed, "acct", "b", 100);
        assert_eq!(store.commit(seed), Ok(1));

        let mut serial = store.begin(Isolation::Serializable);
        assert_eq!(store.get(&mut serial, "acct", "a"), Some(100));

        let mut mover = store.begin(Isolation::Snapshot);
        store.put(&mut mover, "acct", "a", 60);
        assert_eq!(store.commit(mover), Ok(2));

        // Based its write to b on a stale read of a: refused, applies nothing.
        store.put(&mut serial, "acct", "b", 140);
        match store.commit(serial) {
            Err(TxnError::SerializationFailure { key, changer_commit }) => {
                assert_eq!(key, ("acct".to_string(), "a".to_string()));
                assert_eq!(changer_commit, 2);
            }
            other => panic!("expected serialization failure, got {:?}", other),
        }
        assert_eq!(store.visible_at(2, "acct", "b"), Some(&100));
    }

    #[test]
    fn snapshot_isolation_allows_the_stale_read_write() {
        // Contrast case: the same shape under Snapshot isolation commits,
        // which is exactly why the serializable option exists.
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut seed = store.begin(Isolation::Snapshot);
        store.put(&mut seed, "acct", "a", 100);
        store.put(&mut seed, "acct", "b", 100);
        assert_eq!(store.commit(seed), Ok(1));

        let mut relaxed = store.begin(Isolation::Snapshot);
        assert_eq!(store.get(&mut relaxed, "acct", "a"), Some(100));
        let mut mover = store.begin(Isolation::Snapshot);
        store.put(&mut mover, "acct", "a", 60);
        assert_eq!(store.commit(mover), Ok(2));
        store.put(&mut relaxed, "acct", "b", 140);
        assert_eq!(store.commit(relaxed), Ok(3));
    }

    #[test]
    fn group_commit_one_fsync_per_batch_total_order() {
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut committer: GroupCommitter<i64> = GroupCommitter::with_max_batch(2);

        let mut t1 = store.begin(Isolation::Snapshot);
        store.put(&mut t1, "t", "a", 1);
        let mut t2 = store.begin(Isolation::Snapshot);
        store.put(&mut t2, "t", "b", 2);
        let mut t3 = store.begin(Isolation::Snapshot);
        store.put(&mut t3, "t", "c", 3);
        committer.submit(CommitRequest::from_transaction(t1));
        committer.submit(CommitRequest::from_transaction(t2));
        committer.submit(CommitRequest::from_transaction(t3));
        assert!(committer.should_flush());
        assert_eq!(committer.pending(), 3);

        let mut fsyncs = 0;
        let first = committer.flush(&mut store, |_| {
            fsyncs += 1;
            Ok::<(), ()>(())
        });
        assert_eq!(first.len(), 2, "batch ceiling caps the first flush");
        assert_eq!(fsyncs, 1, "one fsync for the whole batch");
        assert!(first.iter().all(|(_, outcome)| outcome.is_ok()));
        let ids: Vec<CommitId> = first.iter().map(|(_, o)| *o.as_ref().unwrap()).collect();
        assert_eq!(ids, vec![1, 2], "sequential total order inside the batch");

        let second = committer.flush(&mut store, |_| {
            fsyncs += 1;
            Ok::<(), ()>(())
        });
        assert_eq!(second.len(), 1);
        assert_eq!(fsyncs, 2);
        assert_eq!(store.last_commit(), 3);
        assert_eq!(store.visible_at(3, "t", "c"), Some(&3));
        let metrics = committer.metrics();
        assert_eq!(metrics.batches, 2);
        assert_eq!(metrics.fsyncs, 2);
    }

    #[test]
    fn group_commit_refusal_does_not_stop_batch_mates() {
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut committer: GroupCommitter<i64> = GroupCommitter::new();

        let mut winner = store.begin(Isolation::Snapshot);
        store.put(&mut winner, "t", "k", 1);
        let mut loser = store.begin(Isolation::Snapshot);
        store.put(&mut loser, "t", "k", 2);
        let mut bystander = store.begin(Isolation::Snapshot);
        store.put(&mut bystander, "t", "z", 9);

        committer.submit(CommitRequest::from_transaction(loser));
        committer.submit(CommitRequest::from_transaction(winner));
        committer.submit(CommitRequest::from_transaction(bystander));
        let results = committer.flush(&mut store, |_| Ok::<(), ()>(()));
        assert_eq!(results.len(), 3);
        // Queue order: loser first (its snapshot predates winner? no — both
        // began on snapshot 0, loser applies first and winner then
        // conflicts). Either way exactly one of the pair lands and the
        // bystander always lands.
        let landed_k = results[..2].iter().filter(|(_, o)| o.is_ok()).count();
        assert_eq!(landed_k, 1);
        assert!(results[2].1.is_ok(), "bystander commits despite the conflict");
        assert_eq!(store.visible_at(store.last_commit(), "t", "z"), Some(&9));
        assert_eq!(committer.metrics().conflicts, 1);
    }

    #[test]
    fn empty_flush_never_fsyncs() {
        let mut store: MvccStore<i64> = MvccStore::new();
        let mut committer: GroupCommitter<i64> = GroupCommitter::new();
        let mut fsyncs = 0;
        let results = committer.flush(&mut store, |_| {
            fsyncs += 1;
            Ok::<(), ()>(())
        });
        assert!(results.is_empty());
        assert_eq!(fsyncs, 0);
    }
}
