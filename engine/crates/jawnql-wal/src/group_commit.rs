//! WAL-side group-commit sequencing and idle/lazy checkpoint policy
//! (docs/jawnql-format.md §8.2, docs/jawnql.md decisions 9 and 17).
//!
//! This module is pure policy: no file I/O, no crypto and no storage types, so
//! the transaction layer (`jawnql-txn`) and the storage core can share the same
//! batching and checkpoint decisions and test them in isolation.
//!
//! * [`GroupCommitSequencer`] queues record sizes, plans the next batch with
//!   [`GroupCommitPolicy::batch_len`] (record-count and byte limits), and calls
//!   a caller-supplied sync hook **once per batch** — the single `fdatasync` a
//!   group commit shares. A failing hook leaves the queued records and metrics
//!   untouched so the caller can retry the same batch.
//! * [`CheckpointPolicy::due`] is the idle/lazy checkpoint decision: dirty-byte,
//!   dirty-page or WAL-byte thresholds (lazy, while busy) or the last-commit
//!   age reaching `idle_ms` (idle). [`CheckpointTracker`] keeps the state and
//!   accounting (wakeups, checkpoints, idle vs lazy) and the next timer wakeup.

use crate::GroupCommitPolicy;

/// One planned group-commit batch: the count and total size of its records.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct GroupCommitBatch {
    pub record_count: usize,
    pub bytes: usize,
}

/// Counters exposed by the sequencer (`jawnql status` reads the same numbers
/// once they are wired through the service).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct GroupCommitMetrics {
    pub batches: u64,
    pub fsyncs: u64,
    pub records: u64,
    pub bytes: u64,
    pub max_batch_records: usize,
    pub max_batch_bytes: usize,
}

impl GroupCommitMetrics {
    pub fn avg_batch_records(&self) -> f64 {
        if self.batches == 0 {
            0.0
        } else {
            self.records as f64 / self.batches as f64
        }
    }

    pub fn avg_batch_bytes(&self) -> f64 {
        if self.batches == 0 {
            0.0
        } else {
            self.bytes as f64 / self.batches as f64
        }
    }

    /// One `fdatasync`/`fsync` per committed batch (0.0 before any batch).
    pub fn fsyncs_per_batch(&self) -> f64 {
        if self.batches == 0 {
            0.0
        } else {
            self.fsyncs as f64 / self.batches as f64
        }
    }
}

/// Pure group-commit queue and batch planner.
#[derive(Debug, Clone)]
pub struct GroupCommitSequencer {
    policy: GroupCommitPolicy,
    pending: Vec<usize>,
    metrics: GroupCommitMetrics,
}

impl GroupCommitSequencer {
    pub fn new(policy: GroupCommitPolicy) -> Self {
        Self { policy, pending: Vec::new(), metrics: GroupCommitMetrics::default() }
    }

    pub fn with_default_policy() -> Self {
        Self::new(GroupCommitPolicy::default_policy())
    }

    pub fn policy(&self) -> &GroupCommitPolicy {
        &self.policy
    }

    /// Change the batch limits for future batches; queued records stay queued.
    pub fn set_policy(&mut self, policy: GroupCommitPolicy) {
        self.policy = policy;
    }

    pub fn enqueue(&mut self, record_size: usize) {
        self.pending.push(record_size);
    }

    pub fn enqueue_many(&mut self, record_sizes: &[usize]) {
        self.pending.extend_from_slice(record_sizes);
    }

    pub fn pending_records(&self) -> usize {
        self.pending.len()
    }

    pub fn pending_bytes(&self) -> usize {
        self.pending.iter().sum()
    }

    pub fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }

    pub fn pending_sizes(&self) -> &[usize] {
        &self.pending
    }

    pub fn metrics(&self) -> &GroupCommitMetrics {
        &self.metrics
    }

    /// The next batch the policy would commit, without consuming it.
    pub fn next_batch(&self) -> Option<GroupCommitBatch> {
        let count = self.policy.batch_len(&self.pending);
        if count == 0 {
            return None;
        }
        let bytes = self.pending[..count].iter().sum();
        Some(GroupCommitBatch { record_count: count, bytes })
    }

    /// Commit one batch: call `sync` exactly once with the batch's record sizes
    /// (the single group-commit `fdatasync`), then remove those records and
    /// update the metrics. If `sync` fails, nothing is removed and the metrics
    /// are unchanged, so the caller can retry the same order.
    pub fn flush_batch<F, E>(&mut self, sync: F) -> Result<Option<GroupCommitBatch>, E>
    where
        F: FnOnce(&[usize]) -> Result<(), E>,
    {
        let count = self.policy.batch_len(&self.pending);
        if count == 0 {
            return Ok(None);
        }
        let batch_slice = &self.pending[..count];
        let bytes: usize = batch_slice.iter().sum();
        sync(batch_slice)?;
        self.pending.drain(0..count);
        let batch = GroupCommitBatch { record_count: count, bytes };
        let metrics = &mut self.metrics;
        metrics.batches += 1;
        metrics.fsyncs += 1;
        metrics.records += count as u64;
        metrics.bytes += bytes as u64;
        metrics.max_batch_records = metrics.max_batch_records.max(count);
        metrics.max_batch_bytes = metrics.max_batch_bytes.max(bytes);
        Ok(Some(batch))
    }

    /// Drain every queued record batch by batch, one `sync` call per batch.
    /// Returns the number of records flushed; a failing batch stops the drain
    /// with its records still queued.
    pub fn flush_all<F, E>(&mut self, mut sync: F) -> Result<usize, E>
    where
        F: FnMut(&[usize]) -> Result<(), E>,
    {
        let mut flushed = 0usize;
        while let Some(batch) = self.flush_batch(|sizes| sync(sizes))? {
            flushed += batch.record_count;
        }
        Ok(flushed)
    }
}

/// Why a checkpoint is due.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CheckpointReason {
    /// No commit for `idle_ms` while there is uncheckpointed work.
    Idle,
    /// WAL bytes reached `max_wal_bytes`.
    WalBytes,
    /// Dirty pages reached `max_dirty_pages`.
    DirtyPages,
    /// Dirty bytes reached `max_dirty_bytes`.
    DirtyBytes,
}

/// Thresholds for the idle/lazy checkpoint policy. A threshold of `0` disables
/// that lazy check; `idle_ms == 0` checkpoints as soon as work is pending.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CheckpointPolicy {
    pub idle_ms: u64,
    pub max_wal_bytes: u64,
    pub max_dirty_pages: u64,
    pub max_dirty_bytes: u64,
}

impl Default for CheckpointPolicy {
    fn default() -> Self {
        Self {
            idle_ms: 30_000,
            max_wal_bytes: 16 * 1024 * 1024,
            max_dirty_pages: 1024,
            max_dirty_bytes: 8 * 1024 * 1024,
        }
    }
}

impl CheckpointPolicy {
    /// Decide whether a checkpoint is due now. Lazy thresholds (busy machine)
    /// take precedence over the idle age; no pending work means no checkpoint.
    pub fn due(&self, now_ms: u64, state: &CheckpointState) -> Option<CheckpointReason> {
        if !state.has_pending() {
            return None;
        }
        if self.max_dirty_bytes > 0 && state.dirty_bytes >= self.max_dirty_bytes {
            return Some(CheckpointReason::DirtyBytes);
        }
        if self.max_dirty_pages > 0 && state.dirty_pages >= self.max_dirty_pages {
            return Some(CheckpointReason::DirtyPages);
        }
        if self.max_wal_bytes > 0 && state.wal_bytes >= self.max_wal_bytes {
            return Some(CheckpointReason::WalBytes);
        }
        if now_ms.saturating_sub(state.last_commit_ms) >= self.idle_ms {
            return Some(CheckpointReason::Idle);
        }
        None
    }

    /// When the idle timer should next wake this machine: `now_ms` when a
    /// checkpoint is already due, `last_commit_ms + idle_ms` while waiting, or
    /// `None` when there is nothing pending (no timer wakeup needed).
    pub fn next_wakeup_ms(&self, now_ms: u64, state: &CheckpointState) -> Option<u64> {
        if !state.has_pending() {
            return None;
        }
        if self.due(now_ms, state).is_some() {
            return Some(now_ms);
        }
        Some(state.last_commit_ms.saturating_add(self.idle_ms))
    }
}

/// The checkpoint inputs the policy reads (milliseconds are the caller's clock,
/// normally the house UTC epoch milliseconds).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CheckpointState {
    pub last_commit_ms: u64,
    pub last_checkpoint_ms: u64,
    pub dirty_pages: u64,
    pub dirty_bytes: u64,
    pub wal_bytes: u64,
}

impl CheckpointState {
    pub fn has_pending(&self) -> bool {
        self.dirty_pages > 0 || self.dirty_bytes > 0 || self.wal_bytes > 0
    }
}

/// Power/checkpoint accounting (`jawnql status` reports these).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CheckpointMetrics {
    /// Timer wakeups that checked the policy (`wake` calls).
    pub wakeups: u64,
    pub checkpoints: u64,
    pub idle_checkpoints: u64,
    pub lazy_checkpoints: u64,
}

/// State + policy + accounting for the idle/lazy checkpoint trigger.
#[derive(Debug, Clone)]
pub struct CheckpointTracker {
    policy: CheckpointPolicy,
    state: CheckpointState,
    metrics: CheckpointMetrics,
}

impl CheckpointTracker {
    pub fn new(policy: CheckpointPolicy) -> Self {
        Self { policy, state: CheckpointState::default(), metrics: CheckpointMetrics::default() }
    }

    pub fn with_default_policy() -> Self {
        Self::new(CheckpointPolicy::default())
    }

    pub fn policy(&self) -> &CheckpointPolicy {
        &self.policy
    }

    pub fn state(&self) -> &CheckpointState {
        &self.state
    }

    pub fn metrics(&self) -> &CheckpointMetrics {
        &self.metrics
    }

    /// Record a committed batch: refresh the last-commit time and add its dirty
    /// page/byte and WAL byte counts (saturating).
    pub fn note_commit(
        &mut self,
        now_ms: u64,
        dirty_pages_added: u64,
        dirty_bytes_added: u64,
        wal_bytes_added: u64,
    ) {
        self.state.last_commit_ms = now_ms;
        self.state.dirty_pages = self.state.dirty_pages.saturating_add(dirty_pages_added);
        self.state.dirty_bytes = self.state.dirty_bytes.saturating_add(dirty_bytes_added);
        self.state.wal_bytes = self.state.wal_bytes.saturating_add(wal_bytes_added);
    }

    pub fn due(&self, now_ms: u64) -> Option<CheckpointReason> {
        self.policy.due(now_ms, &self.state)
    }

    pub fn next_wakeup_ms(&self, now_ms: u64) -> Option<u64> {
        self.policy.next_wakeup_ms(now_ms, &self.state)
    }

    /// Called when the idle timer wakes: count the wakeup and return whether a
    /// checkpoint is due (the caller then runs it and calls `note_checkpoint`).
    pub fn wake(&mut self, now_ms: u64) -> Option<CheckpointReason> {
        self.metrics.wakeups += 1;
        self.due(now_ms)
    }

    /// Record a completed checkpoint: clear the dirty/WAL counters and count it
    /// as idle or lazy.
    pub fn note_checkpoint(&mut self, now_ms: u64, reason: CheckpointReason) {
        self.state.last_checkpoint_ms = now_ms;
        self.state.dirty_pages = 0;
        self.state.dirty_bytes = 0;
        self.state.wal_bytes = 0;
        self.metrics.checkpoints += 1;
        match reason {
            CheckpointReason::Idle => self.metrics.idle_checkpoints += 1,
            CheckpointReason::WalBytes | CheckpointReason::DirtyPages | CheckpointReason::DirtyBytes => {
                self.metrics.lazy_checkpoints += 1;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sequencer_batches_by_count_and_bytes() {
        let mut seq = GroupCommitSequencer::new(GroupCommitPolicy { max_records: 2, max_bytes: 100 });
        seq.enqueue_many(&[10, 20, 30]);
        assert_eq!(seq.next_batch(), Some(GroupCommitBatch { record_count: 2, bytes: 30 }));
        let mut calls = 0;
        let batch = seq
            .flush_batch(|sizes| {
                calls += 1;
                assert_eq!(sizes, &[10, 20]);
                Ok::<(), String>(())
            })
            .unwrap()
            .unwrap();
        assert_eq!(calls, 1);
        assert_eq!(batch.bytes, 30);
        assert_eq!(seq.pending_records(), 1);
        assert_eq!(seq.metrics().fsyncs, 1);
    }

    #[test]
    fn failed_sync_leaves_queue_and_metrics_untouched() {
        let mut seq = GroupCommitSequencer::new(GroupCommitPolicy { max_records: 4, max_bytes: 100 });
        seq.enqueue_many(&[10, 20]);
        let before = *seq.metrics();
        let err: Result<_, String> = seq.flush_batch(|_| Err("io".to_string()));
        assert_eq!(err.unwrap_err(), "io");
        assert_eq!(seq.pending_records(), 2);
        assert_eq!(*seq.metrics(), before);
    }

    #[test]
    fn checkpoint_due_prefers_lazy_thresholds_then_idle() {
        let state = CheckpointState {
            last_commit_ms: 1_000,
            last_checkpoint_ms: 0,
            dirty_pages: 1,
            dirty_bytes: 10,
            wal_bytes: 10,
        };
        let policy = CheckpointPolicy {
            idle_ms: 5_000,
            max_wal_bytes: 500,
            max_dirty_pages: 10,
            max_dirty_bytes: 1_000,
        };
        assert_eq!(policy.due(1_001, &state), None);
        assert_eq!(policy.next_wakeup_ms(1_001, &state), Some(6_000));
        assert_eq!(policy.due(6_000, &state), Some(CheckpointReason::Idle));
        let mut busy = state;
        busy.dirty_bytes = 1_000;
        assert_eq!(policy.due(1_001, &busy), Some(CheckpointReason::DirtyBytes));
        busy.dirty_bytes = 0;
        busy.dirty_pages = 10;
        assert_eq!(policy.due(1_001, &busy), Some(CheckpointReason::DirtyPages));
        busy.dirty_pages = 0;
        busy.wal_bytes = 500;
        assert_eq!(policy.due(1_001, &busy), Some(CheckpointReason::WalBytes));
        assert_eq!(policy.next_wakeup_ms(1_001, &busy), Some(1_001));
        let clean = CheckpointState::default();
        assert_eq!(policy.due(99_999, &clean), None);
        assert_eq!(policy.next_wakeup_ms(99_999, &clean), None);
    }
}
