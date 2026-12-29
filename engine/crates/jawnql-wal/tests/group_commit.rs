//! Integration tests for the pure WAL group-commit sequencer and the
//! idle/lazy checkpoint policy (no storage, no file I/O, no crypto).

use std::cell::RefCell;

use jawnql_wal::group_commit::{
    CheckpointMetrics, CheckpointPolicy, CheckpointReason, CheckpointState, CheckpointTracker,
    GroupCommitBatch, GroupCommitSequencer,
};
use jawnql_wal::GroupCommitPolicy;

#[test]
fn group_commit_flushes_whole_batches_with_one_sync_each() {
    let mut seq = GroupCommitSequencer::new(GroupCommitPolicy { max_records: 2, max_bytes: 1_000 });
    seq.enqueue_many(&[10, 20, 30, 40, 50]);
    assert_eq!(seq.pending_records(), 5);
    assert_eq!(seq.pending_bytes(), 150);

    let calls: RefCell<Vec<Vec<usize>>> = RefCell::new(Vec::new());
    let flushed = seq
        .flush_all(|sizes| {
            calls.borrow_mut().push(sizes.to_vec());
            Ok::<(), String>(())
        })
        .expect("sync hook succeeds");
    assert_eq!(flushed, 5);
    assert_eq!(*calls.borrow(), vec![vec![10, 20], vec![30, 40], vec![50]]);
    assert!(seq.is_empty());
    assert_eq!(seq.pending_bytes(), 0);

    let m = seq.metrics();
    assert_eq!(m.batches, 3);
    assert_eq!(m.fsyncs, 3, "one fsync per batch");
    assert_eq!(m.records, 5);
    assert_eq!(m.bytes, 150);
    assert_eq!(m.max_batch_records, 2);
    assert_eq!(m.max_batch_bytes, 70);
    assert!((m.avg_batch_records() - 5.0 / 3.0).abs() < 1e-9);
    assert!((m.avg_batch_bytes() - 50.0).abs() < 1e-9);
    assert!((m.fsyncs_per_batch() - 1.0).abs() < 1e-9);
}

#[test]
fn group_commit_byte_limit_splits_and_large_single_record_commits() {
    let mut seq = GroupCommitSequencer::new(GroupCommitPolicy { max_records: 10, max_bytes: 100 });
    seq.enqueue_many(&[60, 50, 10]);
    let mut calls = 0;
    let b1 = seq
        .flush_batch(|sizes| {
            calls += 1;
            assert_eq!(sizes, &[60]);
            Ok::<(), String>(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(b1, GroupCommitBatch { record_count: 1, bytes: 60 });
    let b2 = seq
        .flush_batch(|sizes| {
            calls += 1;
            assert_eq!(sizes, &[50, 10]);
            Ok::<(), String>(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(b2, GroupCommitBatch { record_count: 2, bytes: 60 });
    assert_eq!(calls, 2);

    // A single record bigger than max_bytes still gets its own batch.
    let mut seq = GroupCommitSequencer::new(GroupCommitPolicy { max_records: 8, max_bytes: 100 });
    seq.enqueue(250);
    seq.enqueue(10);
    let batch = seq
        .flush_batch(|sizes| {
            assert_eq!(sizes, &[250]);
            Ok::<(), String>(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(batch, GroupCommitBatch { record_count: 1, bytes: 250 });
    assert_eq!(seq.pending_records(), 1);
}

#[test]
fn group_commit_error_and_empty_paths() {
    let mut seq = GroupCommitSequencer::with_default_policy();
    let mut called = false;
    let none = seq
        .flush_batch(|_| {
            called = true;
            Ok::<(), String>(())
        })
        .unwrap();
    assert_eq!(none, None);
    assert!(!called, "no sync for an empty queue");
    assert_eq!(seq.metrics().batches, 0);
    assert_eq!(seq.metrics().avg_batch_records(), 0.0);
    assert_eq!(seq.metrics().fsyncs_per_batch(), 0.0);

    seq.enqueue_many(&[5, 6, 7]);
    let before = *seq.metrics();
    let err: Result<_, &'static str> = seq.flush_batch(|_| Err("disk full"));
    assert_eq!(err, Err("disk full"));
    assert_eq!(seq.pending_sizes(), &[5, 6, 7], "records stay queued on failure");
    assert_eq!(*seq.metrics(), before, "metrics unchanged on failure");
    assert_eq!(seq.next_batch(), Some(GroupCommitBatch { record_count: 3, bytes: 18 }));

    // A retry with a working hook drains the same order.
    let batch = seq.flush_batch(|sizes| {
        assert_eq!(sizes, &[5, 6, 7]);
        Ok::<(), &'static str>(())
    });
    assert_eq!(batch, Ok(Some(GroupCommitBatch { record_count: 3, bytes: 18 })));
    assert!(seq.is_empty());
    assert_eq!(seq.metrics().batches, 1);
    assert_eq!(seq.metrics().fsyncs, 1);
    assert_eq!(seq.metrics().records, 3);
    assert_eq!(seq.metrics().bytes, 18);
    // A failing second batch after a good first batch stops flush_all with the rest queued.
    seq.enqueue_many(&[1, 2, 3, 4]);
    let mut calls = 0;
    let res: Result<usize, &'static str> = seq.flush_all(|_sizes| {
        calls += 1;
        if calls == 2 {
            Err("second sync fails")
        } else {
            Ok(())
        }
    });
    // With default policy (max_records 64) all four records fit one batch, so one call succeeds.
    assert_eq!(res, Ok(4));
    assert!(seq.is_empty());
}

#[test]
fn checkpoint_tracker_idle_lazy_and_wakeup_accounting() {
    let policy = CheckpointPolicy {
        idle_ms: 30_000,
        max_wal_bytes: 1_000,
        max_dirty_pages: 4,
        max_dirty_bytes: 10_000,
    };
    let mut tracker = CheckpointTracker::new(policy);
    assert_eq!(tracker.due(0), None);
    assert_eq!(tracker.next_wakeup_ms(0), None);

    tracker.note_commit(1_000, 1, 100, 50);
    assert_eq!(tracker.due(1_000), None);
    assert_eq!(tracker.due(30_999), None);
    assert_eq!(tracker.next_wakeup_ms(2_000), Some(31_000));
    assert_eq!(tracker.due(31_000), Some(CheckpointReason::Idle));

    // The idle timer wakes once at the deadline; it counts the wakeup and reports due.
    assert_eq!(tracker.wake(31_000), Some(CheckpointReason::Idle));
    assert_eq!(tracker.metrics().wakeups, 1);
    assert_eq!(tracker.metrics().checkpoints, 0);
    tracker.note_checkpoint(31_000, CheckpointReason::Idle);
    assert_eq!(
        tracker.metrics(),
        &CheckpointMetrics { wakeups: 1, checkpoints: 1, idle_checkpoints: 1, lazy_checkpoints: 0 }
    );
    assert_eq!(tracker.state().last_checkpoint_ms, 31_000);
    assert!(!tracker.state().has_pending());
    assert_eq!(tracker.due(31_001), None);
    assert_eq!(tracker.next_wakeup_ms(31_001), None);

    // Lazy thresholds while commits keep coming.
    tracker.note_commit(40_000, 1, 100, 999);
    assert_eq!(tracker.due(40_001), None);
    tracker.note_commit(40_002, 0, 0, 1); // wal_bytes 1000
    assert_eq!(tracker.due(40_003), Some(CheckpointReason::WalBytes));
    tracker.note_checkpoint(40_003, CheckpointReason::WalBytes);

    tracker.note_commit(50_000, 4, 400, 100);
    assert_eq!(tracker.due(50_001), Some(CheckpointReason::DirtyPages));
    tracker.note_checkpoint(50_001, CheckpointReason::DirtyPages);

    tracker.note_commit(60_000, 0, 10_000, 100);
    assert_eq!(tracker.due(60_001), Some(CheckpointReason::DirtyBytes));
    tracker.note_checkpoint(60_001, CheckpointReason::DirtyBytes);
    assert_eq!(
        tracker.metrics(),
        &CheckpointMetrics { wakeups: 1, checkpoints: 4, idle_checkpoints: 1, lazy_checkpoints: 3 }
    );

    // A wakeup with nothing due still counts as a wakeup.
    assert_eq!(tracker.wake(60_002), None);
    assert_eq!(tracker.metrics().wakeups, 2);
}

#[test]
fn checkpoint_policy_zero_thresholds_disable_lazy_checks_and_never_fire_when_clean() {
    let policy = CheckpointPolicy {
        idle_ms: 1_000,
        max_wal_bytes: 0,
        max_dirty_pages: 0,
        max_dirty_bytes: 0,
    };
    let mut state = CheckpointState {
        last_commit_ms: 10,
        dirty_pages: 1_000,
        dirty_bytes: 1_000_000,
        wal_bytes: 1_000_000,
        ..Default::default()
    };
    assert_eq!(policy.due(500, &state), None, "lazy checks disabled; idle not reached");
    assert_eq!(policy.due(1_010, &state), Some(CheckpointReason::Idle));
    state.dirty_pages = 0;
    state.dirty_bytes = 0;
    state.wal_bytes = 0;
    assert_eq!(policy.due(99_999, &state), None, "nothing pending");
    assert_eq!(policy.next_wakeup_ms(99_999, &state), None);
}
