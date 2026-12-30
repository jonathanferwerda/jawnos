//! Real process-boundary crash/recovery harness for the durable txn commit path.
//!
//! The embedded store is single-writer (the future `jawnqld` is the
//! multi-connection writer), so this harness runs writer *generations* as
//! separate OS processes and never opens one database from two writers at
//! once. Overlapping MVCC transactions and group-commit ordering are covered by
//! the sibling integration tests. Each writer child is re-executed from this
//! same test binary, prints committed ids, and is killed with SIGKILL.

#![cfg(unix)]

use std::env;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use jawnql_txn::durable::{DurableOptions, DurableTxnStore};
use jawnql_txn::Isolation;

const WORKER_FILTER: &str = "jawnql_process_worker_dispatch";
const KEY: [u8; 32] = [0x42; 32];
static NEXT_DB: AtomicU64 = AtomicU64::new(1);
static PROCESS_LOCK: Mutex<()> = Mutex::new(());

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
        let dir = env::temp_dir().join(format!(
            "jawnql-txn-it-process-{tag}-{}-{nanos}-{n}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).expect("create temp db directory");
        Self { dir }
    }

    fn db(&self) -> PathBuf {
        self.dir.join("crash.jawnql")
    }
}

impl Drop for TempDb {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn recovery_options() -> DurableOptions {
    DurableOptions {
        idle_checkpoint_ms: 0,
        lazy_checkpoint_batches: 0,
        ..DurableOptions::default()
    }
}

fn bytes(value: &str) -> Vec<u8> {
    value.as_bytes().to_vec()
}

fn parse_commit(line: &str) -> Option<u64> {
    let rest = line.strip_prefix("COMMIT ")?;
    rest.trim().parse::<u64>().ok()
}

fn spawn_writer(
    db: &Path,
    rounds: Option<u64>,
    lazy_checkpoint_batches: u64,
    idle_checkpoint_ms: u64,
) -> Child {
    let exe = env::current_exe().expect("current integration test binary");
    let mut command = Command::new(exe);
    command
        .arg(WORKER_FILTER)
        .arg("--nocapture")
        .env("JAWNQL_IT_WORKER", "writer")
        .env("JAWNQL_IT_DB", db.as_os_str())
        .env("JAWNQL_IT_LAZY", lazy_checkpoint_batches.to_string())
        .env("JAWNQL_IT_IDLE", idle_checkpoint_ms.to_string())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    if let Some(rounds) = rounds {
        command.env("JAWNQL_IT_ROUNDS", rounds.to_string());
    }
    command.spawn().expect("spawn writer child process")
}

fn reader_thread(stdout: ChildStdout) -> Receiver<String> {
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || {
        let reader = BufReader::new(stdout);
        for line in reader.lines().flatten() {
            let _ = sender.send(line);
        }
    });
    receiver
}

fn kill_after_markers(
    db: &Path,
    min_markers: u64,
    lazy_checkpoint_batches: u64,
    idle_checkpoint_ms: u64,
) -> u64 {
    let mut child = spawn_writer(db, None, lazy_checkpoint_batches, idle_checkpoint_ms);
    let stdout = child.stdout.take().expect("piped child stdout");
    let receiver = reader_thread(stdout);

    let mut markers = 0u64;
    let mut highest = 0u64;
    let started = Instant::now();

    loop {
        if started.elapsed() > Duration::from_secs(90) {
            let _ = child.kill();
            let _ = child.wait();
            panic!(
                "timed out waiting for {min_markers} COMMIT markers; saw {markers}, highest {highest}"
            );
        }

        match receiver.recv_timeout(Duration::from_millis(100)) {
            Ok(line) => {
                if let Some(commit_id) = parse_commit(&line) {
                    markers += 1;
                    highest = commit_id;
                    if markers >= min_markers {
                        break;
                    }
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                let status = child.wait().expect("reap exited writer");
                panic!(
                    "writer exited before {min_markers} markers with status {status:?}; saw {markers}, highest {highest}"
                );
            }
        }
    }

    // SIGKILL on Unix: no Rust destructors or store Drop runs in the child.
    let _ = child.kill();
    let _ = child.wait().expect("reap killed writer");
    highest
}

fn run_clean_writer(
    db: &Path,
    rounds: u64,
    lazy_checkpoint_batches: u64,
    idle_checkpoint_ms: u64,
) -> u64 {
    let mut child = spawn_writer(
        db,
        Some(rounds),
        lazy_checkpoint_batches,
        idle_checkpoint_ms,
    );
    let stdout = child.stdout.take().expect("piped child stdout");
    let receiver = reader_thread(stdout);

    let mut highest = 0u64;
    let started = Instant::now();
    loop {
        if started.elapsed() > Duration::from_secs(90) {
            let _ = child.kill();
            let _ = child.wait();
            panic!("clean writer timed out after {rounds} rounds; highest {highest}");
        }
        match receiver.recv_timeout(Duration::from_millis(100)) {
            Ok(line) => {
                if let Some(commit_id) = parse_commit(&line) {
                    highest = commit_id;
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }

    let status = child.wait().expect("wait for clean writer");
    assert!(status.success(), "writer child failed with {status:?}");
    highest
}

fn worker_writer() -> i32 {
    let db = match env::var("JAWNQL_IT_DB") {
        Ok(path) => PathBuf::from(path),
        Err(_) => {
            eprintln!("it writer: missing JAWNQL_IT_DB");
            return 2;
        }
    };
    let rounds = env::var("JAWNQL_IT_ROUNDS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok());
    let lazy = env::var("JAWNQL_IT_LAZY")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(0);
    let idle = env::var("JAWNQL_IT_IDLE")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(0);

    let options = DurableOptions {
        lazy_checkpoint_batches: lazy,
        idle_checkpoint_ms: idle,
        ..DurableOptions::default()
    };
    let mut store = match DurableTxnStore::open_or_create(&db, &KEY, options) {
        Ok(store) => store,
        Err(error) => {
            eprintln!("it writer: open failed: {error}");
            return 1;
        }
    };

    let mut done = 0u64;
    loop {
        if let Some(rounds) = rounds {
            if done >= rounds {
                break;
            }
        }

        let next = store.last_commit() + 1;
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "stress", "counter", bytes(&next.to_string()));
        store.put(
            &mut txn,
            "stress",
            &format!("k{next}"),
            bytes(&format!("v{next}")),
        );

        match store.commit_txn(txn) {
            Ok(commit_id) => {
                if commit_id != next {
                    eprintln!("it writer: expected commit {next}, got {commit_id}");
                    return 1;
                }
                println!("COMMIT {commit_id}");
                let _ = std::io::stdout().flush();
            }
            Err(error) => {
                eprintln!("it writer: commit failed: {error}");
                return 1;
            }
        }
        done += 1;
    }

    let _ = std::io::stdout().flush();
    0
}

/// Re-exec entry point used by every writer child. In normal `cargo test`
/// invocations the environment variable is absent and this test returns.
#[test]
fn jawnql_process_worker_dispatch() {
    if env::var("JAWNQL_IT_WORKER").as_deref() != Ok("writer") {
        return;
    }
    std::process::exit(worker_writer());
}

#[test]
fn kill_9_writer_commits_recover_and_reopen_after_new_commit() {
    let _guard = PROCESS_LOCK.lock().expect("process test lock");
    let tmp = TempDb::new("kill9");
    let path = tmp.db();

    let acknowledged = kill_after_markers(&path, 6, 0, 0);
    assert!(acknowledged >= 6, "acknowledged commit {acknowledged}");

    let mut store = DurableTxnStore::open_or_create(&path, &KEY, recovery_options())
        .expect("fresh process recovers killed WAL writer");
    let last = store.last_commit();
    assert!(last >= acknowledged);
    assert_eq!(
        store.metrics().recovered_commits,
        last,
        "every recovered commit replays into MVCC"
    );
    assert_eq!(
        store.visible_at(last, "stress", "counter"),
        Some(&bytes(&last.to_string()))
    );
    assert_eq!(
        store.visible_at(last, "stress", &format!("k{last}")),
        Some(&bytes(&format!("v{last}")))
    );
    for id in 1..=acknowledged {
        assert_eq!(
            store.visible_at(last, "stress", &format!("k{id}")),
            Some(&bytes(&format!("v{id}"))),
            "acknowledged k{id} survived SIGKILL"
        );
    }

    let mut txn = store.begin(Isolation::Snapshot);
    store.put(&mut txn, "stress", "after-recovery", bytes("ok"));
    let next = store.commit_txn(txn).expect("commit after kill recovery");
    assert_eq!(next, last + 1);
    drop(store);

    let reopened = DurableTxnStore::open_or_create(&path, &KEY, recovery_options())
        .expect("reopen after post-recovery commit");
    assert_eq!(reopened.last_commit(), next);
    assert_eq!(
        reopened.visible_at(next, "stress", "after-recovery"),
        Some(&bytes("ok"))
    );
}

#[test]
fn repeated_kill_9_across_checkpoint_generations_keeps_prefix_and_new_writes() {
    let _guard = PROCESS_LOCK.lock().expect("process test lock");
    let tmp = TempDb::new("generations");
    let path = tmp.db();

    let clean = run_clean_writer(&path, 3, 0, 0);
    assert_eq!(clean, 3);

    let wal_kill = kill_after_markers(&path, 2, 0, 0);
    assert!(wal_kill >= 5, "two commits after prefix 1..=3: {wal_kill}");

    let checkpoint_kill_1 = kill_after_markers(&path, 2, 1, 0);
    assert!(checkpoint_kill_1 > wal_kill);

    let checkpoint_kill_2 = kill_after_markers(&path, 2, 1, 0);
    assert!(checkpoint_kill_2 > checkpoint_kill_1);

    let mut store = DurableTxnStore::open_or_create(&path, &KEY, recovery_options())
        .expect("recover repeated kill/checkpoint generations");
    let last = store.last_commit();
    assert!(
        last >= 9,
        "expected at least 3 clean + 2 + 2 + 2 acknowledged commits, got {last} \
         (clean={clean}, wal={wal_kill}, cp1={checkpoint_kill_1}, cp2={checkpoint_kill_2})"
    );

    for id in 1..=3u64 {
        assert_eq!(
            store.visible_at(last, "stress", &format!("k{id}")),
            Some(&bytes(&format!("v{id}"))),
            "clean generation prefix k{id} survives all later checkpoints"
        );
    }
    assert_eq!(
        store.visible_at(last, "stress", "counter"),
        Some(&bytes(&last.to_string()))
    );
    assert_eq!(
        store.visible_at(last, "stress", &format!("k{last}")),
        Some(&bytes(&format!("v{last}")))
    );

    // Append after the final recovered checkpoint/WAL generation, then reopen.
    // This covers the recycled-WAL LSN monotonicity edge from slice 2.
    let mut txn = store.begin(Isolation::Snapshot);
    store.put(&mut txn, "stress", "final-append", bytes("durable"));
    let next = store.commit_txn(txn).expect("append after generations");
    assert_eq!(next, last + 1);
    drop(store);

    let reopened = DurableTxnStore::open_or_create(&path, &KEY, recovery_options())
        .expect("reopen final append");
    assert_eq!(reopened.last_commit(), next);
    assert_eq!(
        reopened.visible_at(next, "stress", "final-append"),
        Some(&bytes("durable"))
    );
}
