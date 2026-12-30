//! Public MVCC and group-commit contract used by the slice-2 stress harness.
//!
//! These are in-process integration tests: they pin the interleaving rules
//! that the durable/process harness relies on. The process tests exercise the
//! WAL/storage boundary separately.

use jawnql_txn::{CommitRequest, GroupCommitter, Isolation, MvccStore, TxnError};

fn s(value: &str) -> String {
    value.to_string()
}

#[test]
fn overlapping_row_and_index_writes_use_first_committer_wins() {
    let mut store: MvccStore<String> = MvccStore::new();

    let mut seed = store.begin(Isolation::Snapshot);
    store.put(&mut seed, "users", "u1", s("user-1"));
    store.put(&mut seed, "idx_email", "one@example", s("u1"));
    assert_eq!(store.commit(seed).expect("seed commit"), 1);

    let mut first = store.begin(Isolation::Snapshot);
    let mut second = store.begin(Isolation::Snapshot);

    // Both transactions insert a user and the same unique-email index entry.
    store.put(&mut first, "users", "u2", s("user-2"));
    store.put(&mut first, "idx_email", "two@example", s("u2"));
    store.put(&mut second, "users", "u3", s("user-3"));
    store.put(&mut second, "idx_email", "two@example", s("u3"));

    assert_eq!(store.commit(first).expect("first writer wins"), 2);
    match store.commit(second) {
        Err(TxnError::WriteConflict { key, winner_commit }) => {
            assert_eq!(key, ("idx_email".to_string(), "two@example".to_string()));
            assert_eq!(winner_commit, 2);
        }
        other => panic!("expected index write conflict, got {other:?}"),
    }

    // The loser's user row and index entry are both absent: validation is
    // all-or-nothing and never leaves a half-applied transaction.
    assert_eq!(
        store.visible_at(2, "idx_email", "two@example"),
        Some(&s("u2"))
    );
    assert_eq!(store.visible_at(2, "users", "u3"), None);
    assert_eq!(store.metrics().commits, 2);
    assert_eq!(store.metrics().conflicts, 1);
}

#[test]
fn serializable_read_set_rejects_a_write_based_on_stale_read() {
    let mut store: MvccStore<i64> = MvccStore::new();

    let mut seed = store.begin(Isolation::Snapshot);
    store.put(&mut seed, "acct", "a", 100);
    store.put(&mut seed, "acct", "b", 100);
    assert_eq!(store.commit(seed).expect("seed commit"), 1);

    let mut serial = store.begin(Isolation::Serializable);
    assert_eq!(store.get(&mut serial, "acct", "a"), Some(100));

    let mut mover = store.begin(Isolation::Snapshot);
    store.put(&mut mover, "acct", "a", 60);
    assert_eq!(store.commit(mover).expect("mover commit"), 2);

    store.put(&mut serial, "acct", "b", 140);
    match store.commit(serial) {
        Err(TxnError::SerializationFailure {
            key,
            changer_commit,
        }) => {
            assert_eq!(key, ("acct".to_string(), "a".to_string()));
            assert_eq!(changer_commit, 2);
        }
        other => panic!("expected serialization failure, got {other:?}"),
    }

    assert_eq!(store.visible_at(2, "acct", "b"), Some(&100));
    assert_eq!(store.metrics().conflicts, 1);
}

#[test]
fn group_commit_keeps_total_order_and_one_fsync_per_batch() {
    let mut store: MvccStore<u64> = MvccStore::new();
    let mut committer: GroupCommitter<u64> = GroupCommitter::with_max_batch(4);

    for i in 0..10u64 {
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "t", &format!("k{i}"), i);
        committer.submit(CommitRequest::from_transaction(txn));
    }

    let mut fsyncs = 0usize;
    let mut next_commit = 1u64;
    let mut committed = 0usize;

    while committer.pending() > 0 {
        let results = committer.flush(&mut store, |_| {
            fsyncs += 1;
            Ok::<(), ()>(())
        });
        assert!(!results.is_empty(), "pending queue flushes a batch");
        for (_txn_id, outcome) in results {
            let commit_id = outcome.expect("queued transaction commits");
            assert_eq!(commit_id, next_commit, "commit ids stay sequential");
            next_commit += 1;
            committed += 1;
        }
    }

    assert_eq!(committed, 10);
    assert_eq!(next_commit, 11);
    assert_eq!(fsyncs, 3, "10 requests split into batches of 4, 4 and 2");

    let metrics = store.metrics();
    assert_eq!(metrics.commits, 10);
    assert_eq!(metrics.batches, 3);
    assert_eq!(metrics.fsyncs, 3);
    assert_eq!(metrics.conflicts, 0);
    assert!(metrics.batches < metrics.commits);

    let before_empty = fsyncs;
    let empty = committer.flush(&mut store, |_| {
        fsyncs += 1;
        Ok::<(), ()>(())
    });
    assert!(empty.is_empty());
    assert_eq!(fsyncs, before_empty, "an empty flush never calls fsync");
}
