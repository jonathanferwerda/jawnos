//! End-to-end tests for the foreground `jawnqld` daemon binary: start it on a
//! temp database and socket, connect as a local client (commit, query,
//! status), confirm the exclusive database lock refuses a second daemon, and
//! check the version/help surface.

use std::fs;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

use jawnql_service::embedded::{decode_value, encode_get, encode_put};
use jawnql_service::ops::lock_path;
use jawnql_service::transport;

fn temp_dir(tag: &str) -> PathBuf {
    static COUNTER: AtomicU32 = AtomicU32::new(0);
    let n = COUNTER.fetch_add(1, Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!(
        "jawnql-daemon-{tag}-{}-{n}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn wait_for_socket(child: &mut Child, socket: &std::path::Path) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !socket.exists() {
        if let Ok(Some(status)) = child.try_wait() {
            panic!("jawnqld exited before binding {}: {status:?}", socket.display());
        }
        if Instant::now() >= deadline {
            panic!("jawnqld did not bind {} in time", socket.display());
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn daemon_serves_a_session_and_holds_the_database_lock() {
    let dir = temp_dir("serve");
    let db = dir.join("house.jawnql");
    let sock = dir.join("jawnqld.sock");
    let key_hex = "44".repeat(32);
    let bin = env!("CARGO_BIN_EXE_jawnqld");

    let mut child = Command::new(bin)
        .arg("--db")
        .arg(&db)
        .arg("--key-hex")
        .arg(&key_hex)
        .arg("--socket")
        .arg(&sock)
        .arg("--device-class")
        .arg("leaf")
        .arg("--json")
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn jawnqld");
    wait_for_socket(&mut child, &sock);

    let lock = lock_path(&db);
    assert!(lock.exists(), "the daemon holds {}", lock.display());
    let owner = fs::read_to_string(&lock).unwrap();
    assert_eq!(owner.trim(), child.id().to_string(), "lock records the daemon pid");

    let mut client = transport::connect(&sock).expect("connect to jawnqld");
    let (session, token) = client.hello("integration").expect("hello");
    let commit = client
        .commit(session, &token, &encode_put("people", "p1", b"ada"))
        .expect("commit");
    assert_eq!(commit, 1);
    let value = client
        .query(session, &token, &encode_get("people", "p1"))
        .expect("query");
    assert_eq!(decode_value(&value).unwrap(), Some(b"ada".to_vec()));
    let status = client.status(session, &token).expect("status");
    assert_eq!(status.sessions, 1);
    assert_eq!(status.commits, 1);
    assert_eq!(status.queries, 1);
    client.bye(session, &token).unwrap();
    drop(client);

    let second = Command::new(bin)
        .arg("--db")
        .arg(&db)
        .arg("--key-hex")
        .arg(&key_hex)
        .arg("--socket")
        .arg(dir.join("second.sock"))
        .output()
        .expect("run second jawnqld");
    assert!(!second.status.success(), "a second daemon on the same db must be refused");
    let stderr = String::from_utf8_lossy(&second.stderr);
    assert!(stderr.contains("SVC_DB_LOCKED"), "stderr was: {stderr}");
    assert!(!dir.join("second.sock").exists(), "the second daemon did not bind");

    let _ = child.kill();
    let _ = child.wait();
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn daemon_writes_the_foreground_state_file() {
    use jawnql_service::foreground::read_state;
    use jawnql_service::policy::{DeviceClass, PowerState, MIB};

    let dir = temp_dir("foreground");
    let db = dir.join("house.jawnql");
    let sock = dir.join("jawnqld.sock");
    let state_path = dir.join("jawnqld.state");
    let key_hex = "66".repeat(32);
    let bin = env!("CARGO_BIN_EXE_jawnqld");

    let mut child = Command::new(bin)
        .arg("--db")
        .arg(&db)
        .arg("--key-hex")
        .arg(&key_hex)
        .arg("--socket")
        .arg(&sock)
        .arg("--device-class")
        .arg("leaf")
        .arg("--power")
        .arg("battery:10")
        .arg("--state-file")
        .arg(&state_path)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn jawnqld");
    wait_for_socket(&mut child, &sock);
    let deadline = Instant::now() + Duration::from_secs(10);
    while !state_path.exists() && Instant::now() < deadline {
        if let Ok(Some(status)) = child.try_wait() {
            panic!("jawnqld exited before writing its state file: {status:?}");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let state = read_state(&state_path).expect("read the foreground state file");
    assert!(state.running);
    assert_eq!(state.pid, child.id());
    assert_eq!(state.db, db.to_string_lossy());
    assert_eq!(state.socket, sock.to_string_lossy());
    assert_eq!(state.device_class, DeviceClass::Leaf);
    assert_eq!(state.power, PowerState::Battery(10));
    assert_eq!(state.cache_bytes, 4 * MIB);
    assert!(!state.maintenance_allowed);
    assert!(state.notification_text().contains("leaf"));
    let _ = child.kill();
    let _ = child.wait();
    let _ = fs::remove_dir_all(&dir);
}

fn peer_envelope(from: &str, to: &str) -> Vec<u8> {
    let mut out = b"JQPEER1\0".to_vec();
    out.push(1);
    out.extend_from_slice(&0u64.to_le_bytes());
    out.extend_from_slice(&0u64.to_le_bytes());
    for value in [from, to] {
        out.extend_from_slice(&(value.len() as u32).to_le_bytes());
        out.extend_from_slice(value.as_bytes());
    }
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&[0u8; 32]);
    out
}

#[test]
fn daemon_rejects_a_shunned_peer_envelope() {
    let dir = temp_dir("shun");
    let db = dir.join("house.jawnql");
    let sock = dir.join("jawnqld.sock");
    let shun_file = dir.join("shun.list");
    fs::write(&shun_file, "bad-peer\n").unwrap();
    let key_hex = "77".repeat(32);
    let bin = env!("CARGO_BIN_EXE_jawnqld");

    let mut child = Command::new(bin)
        .arg("--db")
        .arg(&db)
        .arg("--key-hex")
        .arg(&key_hex)
        .arg("--socket")
        .arg(&sock)
        .arg("--shun-file")
        .arg(&shun_file)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn jawnqld");
    wait_for_socket(&mut child, &sock);
    let mut client = transport::connect(&sock).expect("connect");
    let (session, token) = client.hello("proxy").expect("hello");

    let bad = peer_envelope("BAD-PEER", "hub");
    let err = client.peer_envelope(session, &token, &bad).unwrap_err();
    assert!(err.to_string().contains("SVC_SHUNNED"), "err: {err}");

    let good = peer_envelope("good-peer", "hub");
    let err = client.peer_envelope(session, &token, &good).unwrap_err();
    assert!(err.to_string().contains("SVC_UNSUPPORTED"), "err: {err}");

    let _ = client.bye(session, &token);
    drop(client);
    let _ = child.kill();
    let _ = child.wait();
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn version_and_help_surface() {
    let bin = env!("CARGO_BIN_EXE_jawnqld");
    let version = Command::new(bin).arg("--version").output().expect("run jawnqld");
    assert!(version.status.success());
    let text = String::from_utf8_lossy(&version.stdout);
    assert!(text.starts_with("jawnqld "), "version output: {text}");

    let help = Command::new(bin).arg("--help").output().expect("run jawnqld");
    assert!(help.status.success());
    let text = String::from_utf8_lossy(&help.stdout);
    assert!(text.contains("--device-class"), "help names the device class flag");
    assert!(text.contains("SVC_DB_LOCKED"), "help names the lock refusal");
}

#[test]
fn a_stale_lock_does_not_strand_the_daemon() {
    let dir = temp_dir("stale");
    let db = dir.join("house.jawnql");
    let sock = dir.join("jawnqld.sock");
    let key_hex = "55".repeat(32);
    let bin = env!("CARGO_BIN_EXE_jawnqld");
    fs::write(lock_path(&db), "4294967295\n").unwrap();

    let mut child = Command::new(bin)
        .arg("--db")
        .arg(&db)
        .arg("--key-hex")
        .arg(&key_hex)
        .arg("--socket")
        .arg(&sock)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn jawnqld");
    wait_for_socket(&mut child, &sock);
    let mut client = transport::connect(&sock).expect("connect");
    let (session, token) = client.hello("stale-test").expect("hello");
    let _ = client.status(session, &token).expect("status");
    drop(client);
    let _ = child.kill();
    let _ = child.wait();
    let _ = fs::remove_dir_all(&dir);
}

fn spawn_daemon(bin: &str, db: &std::path::Path, sock: &std::path::Path, key_hex: &str) -> Child {
    let mut child = Command::new(bin)
        .arg("--db")
        .arg(db)
        .arg("--key-hex")
        .arg(key_hex)
        .arg("--socket")
        .arg(sock)
        .arg("--device-class")
        .arg("leaf")
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn jawnqld");
    wait_for_socket(&mut child, sock);
    child
}

#[test]
fn daemon_imports_more_than_a_page_of_retrieval_rows_and_reopens() {
    use jawnql_service::retrieval::{RetrievalDoc, RetrievalSearchRequest, RETRIEVAL_INDEX};

    let dir = temp_dir("retrieval-import");
    let db = dir.join("house.jawnql");
    let sock = dir.join("jawnqld.sock");
    let key_hex = "88".repeat(32);
    let bin = env!("CARGO_BIN_EXE_jawnqld");
    let n = 20u32;
    let docs: Vec<RetrievalDoc> = (0..n)
        .map(|i| RetrievalDoc {
            index: "memory".to_string(),
            pointer: format!("note:u-{i}"),
            uuid: format!("u-{i}"),
            app: "notes".to_string(),
            kind: "note".to_string(),
            action_kind: String::new(),
            ts: 1_700_000_000_000 + i as i64,
            title: format!("Garden note {i}"),
            text: format!("the garden gate code for note {i} is {}", "x".repeat(400)),
            visibility: "house".to_string(),
            vector: None,
        })
        .collect();
    let request = || {
        let mut request = RetrievalSearchRequest::new("garden gate");
        request.limit = 64;
        request
    };

    // Push every row over the socket, one Commit per row; together the rows
    // exceed one durable page, so the old full-manifest rewrite refused at
    // row 12 with TXN_BATCH_TOO_LARGE.
    let mut child = spawn_daemon(bin, &db, &sock, &key_hex);
    {
        let mut client = transport::connect(&sock).expect("connect");
        let (session, token) = client.hello("retrieval-import").expect("hello");
        for (i, doc) in docs.iter().enumerate() {
            let line = doc.to_json_line();
            let id = client
                .commit(
                    session,
                    &token,
                    &encode_put(RETRIEVAL_INDEX, &doc.key(), line.as_bytes()),
                )
                .unwrap_or_else(|e| panic!("row {i} commit failed: {e}"));
            assert_eq!(id, i as u64 + 1, "row {i} commits with its own id");
        }
        let hits = client
            .retrieval_search(session, &token, &request())
            .expect("search");
        assert_eq!(hits.len(), n as usize);
        let _ = client.bye(session, &token);
    }
    let _ = child.kill();
    let _ = child.wait();
    let _ = fs::remove_file(&sock);

    // Reopen: the daemon rescans the retrieval_index collection on open, so
    // every imported row is searchable again without a manifest.
    let mut child = spawn_daemon(bin, &db, &sock, &key_hex);
    {
        let mut client = transport::connect(&sock).expect("reconnect");
        let (session, token) = client.hello("retrieval-reopen").expect("hello");
        let hits = client
            .retrieval_search(session, &token, &request())
            .expect("search after reopen");
        assert_eq!(hits.len(), n as usize);
        for i in 0..n {
            let pointer = format!("note:u-{i}");
            assert!(
                hits.iter().any(|hit| hit.pointer == pointer),
                "row {pointer} must survive reopen"
            );
        }
        let _ = client.bye(session, &token);
    }
    let _ = child.kill();
    let _ = child.wait();
    let _ = fs::remove_dir_all(&dir);
}
