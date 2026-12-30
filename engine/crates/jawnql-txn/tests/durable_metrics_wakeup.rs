//! Durable group-commit fsync metrics and deadline-driven idle checkpointing.
//!
//! The idle test injects `now_ms` through the public checkpoint API, so it
//! pins the wakeup decision without sleeping or busy-polling.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use jawnql_txn::durable::{DurableOptions, DurableTxnStore};
use jawnql_txn::Isolation;

const KEY: [u8; 32] = [0x5a; 32];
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
            "jawnql-txn-it-metrics-{tag}-{}-{nanos}-{n}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).expect("create temp db directory");
        Self { dir }
    }

    fn db(&self) -> PathBuf {
        self.dir.join("metrics.jawnql")
    }
}

impl Drop for TempDb {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn options(max_batch: usize, idle_checkpoint_ms: u64, lazy_batches: u64) -> DurableOptions {
    DurableOptions {
        max_batch,
        idle_checkpoint_ms,
        lazy_checkpoint_batches: lazy_batches,
        ..DurableOptions::default()
    }
}

fn open(path: &Path, options: DurableOptions) -> DurableTxnStore {
    DurableTxnStore::open_or_create(path, &KEY, options).expect("open durable transaction store")
}

fn bytes(value: &str) -> Vec<u8> {
    value.as_bytes().to_vec()
}

#[test]
fn durable_group_commit_reports_one_fsync_per_batch_and_recovers() {
    let tmp = TempDb::new("fsync");
    let path = tmp.db();
    let opts = options(4, 0, 0);
    let mut store = open(&path, opts);

    for i in 0..10u64 {
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(
            &mut txn,
            "metrics",
            &format!("k{i}"),
            bytes(&format!("v{i}")),
        );
        store.queue_commit(txn);
    }

    let mut committed = 0usize;
    let mut expected_commit = 1u64;
    while store.pending() > 0 {
        let results = store.flush().expect("durable group flush");
        assert!(!results.is_empty(), "pending requests produce a batch");
        for (_txn_id, outcome) in results {
            let commit_id = outcome.expect("durable queued commit");
            assert_eq!(commit_id, expected_commit);
            expected_commit += 1;
            committed += 1;
        }
    }

    assert_eq!(committed, 10);
    let metrics = store.metrics();
    assert_eq!(metrics.commits, 10);
    assert_eq!(metrics.batches, 3, "batches of 4, 4 and 2");
    assert_eq!(metrics.fsyncs, 3);
    assert_eq!(metrics.fsyncs, metrics.batches);
    assert!(metrics.batches < metrics.commits);

    drop(store);

    let reopened = open(&path, opts);
    assert_eq!(reopened.last_commit(), 10);
    assert_eq!(reopened.metrics().recovered_commits, 10);
    for i in 0..10u64 {
        assert_eq!(
            reopened.visible_at(10, "metrics", &format!("k{i}")),
            Some(&bytes(&format!("v{i}")))
        );
    }
}

#[test]
fn idle_checkpoint_wakeup_is_deadline_driven_and_does_not_repeat() {
    let tmp = TempDb::new("idle-wakeup");
    let path = tmp.db();
    let opts = options(8, 50, 0);
    let mut store = open(&path, opts);

    // A clean store has no dirty batch, so even a very late wakeup is a no-op.
    let clean_now = store.last_commit_ms();
    assert!(!store
        .maybe_checkpoint(clean_now + 10_000)
        .expect("clean idle wakeup"));
    assert_eq!(store.metrics().checkpoints, 0);

    let mut txn = store.begin(Isolation::Snapshot);
    store.put(&mut txn, "idle", "k", bytes("v"));
    assert_eq!(store.commit_txn(txn).expect("commit"), 1);

    let last_commit = store.last_commit_ms();
    assert!(!store
        .maybe_checkpoint(last_commit)
        .expect("zero-age poll is not due"));
    assert!(!store
        .maybe_checkpoint(last_commit + 49)
        .expect("just before idle deadline is not due"));
    assert_eq!(store.metrics().checkpoints, 0);

    assert!(store
        .maybe_checkpoint(last_commit + 50)
        .expect("idle deadline checkpoints"));
    assert_eq!(store.metrics().checkpoints, 1);

    // The checkpoint cleared dirty state; later timer ticks must not run the
    // checkpoint again just because the wall clock remains past the deadline.
    assert!(!store
        .maybe_checkpoint(last_commit + 51)
        .expect("post-checkpoint tick is idle"));
    assert!(!store
        .maybe_checkpoint(last_commit + 10_000)
        .expect("later idle tick remains a no-op"));
    assert_eq!(store.metrics().checkpoints, 1);
    assert_eq!(store.dirty_batches(), 0);
}
