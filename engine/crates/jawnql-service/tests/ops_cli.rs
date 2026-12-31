//! End-to-end tests for the `jawnqld` ops subcommands (job 00000850):
//! `status`/`health` against a live daemon socket, `backup`/`restore` online
//! through the daemon, and offline `doctor`/`verify` with the house key.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

use jawnql_service::ops::{is_ops_subcommand, run_ops_command, OpsOutcome};
use jawnql_service::transport;

fn temp_dir(tag: &str) -> PathBuf {
    static COUNTER: AtomicU32 = AtomicU32::new(0);
    let n = COUNTER.fetch_add(1, Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!(
        "jawnql-ops-{tag}-{}-{n}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn args(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| s.to_string()).collect()
}

fn run(items: &[&str]) -> OpsOutcome {
    run_ops_command(&args(items)).expect("a jawnqld ops subcommand")
}

struct Daemon {
    child: Child,
    dir: PathBuf,
    db: PathBuf,
    socket: PathBuf,
}

impl Daemon {
    fn start(tag: &str, key_hex: &str) -> Self {
        Self::start_with(tag, key_hex, false).0
    }

    fn start_with_state(tag: &str, key_hex: &str) -> (Self, PathBuf) {
        Self::start_with(tag, key_hex, true)
    }

    fn start_with(tag: &str, key_hex: &str, with_state: bool) -> (Self, PathBuf) {
        Self::start_with_extra(tag, key_hex, with_state, &[])
    }

    fn start_with_extra(
        tag: &str,
        key_hex: &str,
        with_state: bool,
        extra: &[&str],
    ) -> (Self, PathBuf) {
        let dir = temp_dir(tag);
        let db = dir.join("house.jawnql");
        let socket = dir.join("jawnqld.sock");
        let state = dir.join("jawnqld.state");
        let bin = env!("CARGO_BIN_EXE_jawnqld");
        let mut cmd = Command::new(bin);
        cmd.arg("--db")
            .arg(&db)
            .arg("--key-hex")
            .arg(key_hex)
            .arg("--socket")
            .arg(&socket);
        if with_state {
            cmd.arg("--device-class")
                .arg("leaf")
                .arg("--state-file")
                .arg(&state);
        }
        for arg in extra {
            cmd.arg(arg);
        }
        let mut child = cmd
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn jawnqld");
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
        (
            Daemon {
                child,
                dir,
                db,
                socket,
            },
            state,
        )
    }

    fn socket_str(&self) -> String {
        self.socket.display().to_string()
    }

    fn stop(mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn put_one(socket: &Path, key: &str, value: &[u8]) {
    use jawnql_service::embedded::encode_put;
    let mut client = transport::connect(socket).expect("connect");
    let (session, token) = client.hello("ops-test").expect("hello");
    let commit = client
        .commit(session, &token, &encode_put("people", key, value))
        .expect("commit");
    assert_eq!(commit, 1);
    let _ = client.bye(session, &token);
}

#[test]
fn status_and_health_report_a_live_daemon_and_a_dead_socket_fails() {
    let key_hex = "44".repeat(32);
    let daemon = Daemon::start("live", &key_hex);
    put_one(&daemon.socket, "p1", b"ada");

    let status = run(&["status", "--socket", &daemon.socket_str()]);
    assert_eq!(status.code, 0, "stderr: {}", status.stderr);
    assert!(status.stdout.contains("status: "), "stdout: {}", status.stdout);
    assert!(status.stdout.contains("commits=1"), "stdout: {}", status.stdout);
    assert!(status.stdout.contains("latency_ms:"), "stdout: {}", status.stdout);

    let json = run(&["status", "--socket", &daemon.socket_str(), "--json"]);
    assert_eq!(json.code, 0, "stderr: {}", json.stderr);
    assert!(json.stdout.starts_with("{\"sessions\":"), "stdout: {}", json.stdout);
    assert!(json.stdout.contains("\"commits\":1"), "stdout: {}", json.stdout);

    let health = run(&["health", "--socket", &daemon.socket_str()]);
    assert_eq!(health.code, 0, "stderr: {}", health.stderr);
    assert!(health.stdout.starts_with("health: ok"), "stdout: {}", health.stdout);
    assert!(health.stdout.contains("commits=1"), "stdout: {}", health.stdout);

    let health_json = run(&["health", "--socket", &daemon.socket_str(), "--json"]);
    assert_eq!(health_json.code, 0, "stderr: {}", health_json.stderr);
    assert!(health_json.stdout.contains("\"ok\":true"), "stdout: {}", health_json.stdout);

    let dead = daemon.dir.join("no-such.sock");
    let dead_str = dead.display().to_string();
    let dead_health = run(&["health", "--socket", &dead_str]);
    assert_eq!(dead_health.code, 1);
    assert!(dead_health.stderr.contains("health"), "stderr: {}", dead_health.stderr);

    let dead_json = run(&["health", "--socket", &dead_str, "--json"]);
    assert_eq!(dead_json.code, 1);
    assert!(dead_json.stdout.contains("\"ok\":false"), "stdout: {}", dead_json.stdout);

    let dead_status = run(&["status", "--socket", &dead_str]);
    assert_eq!(dead_status.code, 1);
    assert!(dead_status.stderr.contains("status"), "stderr: {}", dead_status.stderr);

    daemon.stop();
}

#[test]
fn power_subcommand_reports_a_runtime_power_change() {
    let key_hex = "55".repeat(32);

    // A daemon started without --state-file has no foreground controller.
    let plain = Daemon::start("power-none", &key_hex);
    let refused = run(&[
        "power",
        "--socket",
        &plain.socket_str(),
        "--power",
        "battery:10",
    ]);
    assert_eq!(refused.code, 1);
    assert!(
        refused.stderr.contains("SVC_UNSUPPORTED"),
        "stderr: {}",
        refused.stderr
    );
    plain.stop();

    // With --state-file the daemon resizes the adaptive cache and rewrites the
    // state file for the new power state.
    let (daemon, state_path) = Daemon::start_with_state("power", &key_hex);
    let power = run(&[
        "power",
        "--socket",
        &daemon.socket_str(),
        "--power",
        "battery:10",
    ]);
    assert_eq!(power.code, 0, "stderr: {}", power.stderr);
    assert!(power.stdout.starts_with("power: ok"), "stdout: {}", power.stdout);
    assert!(power.stdout.contains("cache_bytes=4194304"), "stdout: {}", power.stdout);
    assert!(power.stdout.contains("maintenance=deferred"), "stdout: {}", power.stdout);

    let json = run(&[
        "power",
        "--socket",
        &daemon.socket_str(),
        "--power",
        "mains",
        "--json",
    ]);
    assert_eq!(json.code, 0, "stderr: {}", json.stderr);
    assert!(json.stdout.contains("\"ok\":true"), "stdout: {}", json.stdout);
    assert!(
        json.stdout.contains("\"maintenance_allowed\":true"),
        "stdout: {}",
        json.stdout
    );

    let state = jawnql_service::foreground::read_state(&state_path).unwrap();
    assert_eq!(state.power, jawnql_service::policy::PowerState::Mains);
    assert!(state.maintenance_allowed);

    daemon.stop();
}

#[test]
fn local_auth_token_gates_hello_and_ops_clients() {
    let key_hex = "66".repeat(32);
    let token_dir = temp_dir("local-auth-token");
    let token_file = token_dir.join("auth.token");
    fs::write(&token_file, "aa".repeat(32)).unwrap();
    let token_str = token_file.display().to_string();
    let wrong_file = token_dir.join("wrong.token");
    fs::write(&wrong_file, "bb".repeat(32)).unwrap();
    let wrong_str = wrong_file.display().to_string();

    let (daemon, _state) =
        Daemon::start_with_extra("local-auth", &key_hex, false, &["--auth-token-file", &token_str]);

    // A plain Hello (no token) is refused before a session is issued.
    let mut client = transport::connect(&daemon.socket).expect("connect");
    let refused = client.hello("anon").expect_err("plain hello must be refused");
    assert!(
        refused.to_string().contains("SVC_UNAUTHORIZED"),
        "refused: {refused}"
    );

    // Presenting the configured token registers a working session.
    let token = [0xaau8; jawnql_service::LOCAL_AUTH_TOKEN_LEN];
    let (session, session_token) = client
        .hello_with_local_auth("manager-1", &token)
        .expect("hello with the local auth token");
    let metrics = client.status(session, &session_token).expect("status");
    assert_eq!(metrics.auth_failures, 1);
    let _ = client.bye(session, &session_token);
    // The daemon serves one connection at a time: drop this client so
    // the ops subcommands below get the accept loop.
    drop(client);

    // Ops clients without the token are refused; with it they succeed;
    // with the wrong token file they are refused again.
    let refused = run(&["status", "--socket", &daemon.socket_str()]);
    assert_eq!(refused.code, 1);
    assert!(
        refused.stderr.contains("SVC_UNAUTHORIZED"),
        "stderr: {}",
        refused.stderr
    );

    let wrong = run(&[
        "status",
        "--socket",
        &daemon.socket_str(),
        "--auth-token-file",
        &wrong_str,
    ]);
    assert_eq!(wrong.code, 1);
    assert!(
        wrong.stderr.contains("SVC_UNAUTHORIZED"),
        "stderr: {}",
        wrong.stderr
    );

    let ok = run(&[
        "status",
        "--socket",
        &daemon.socket_str(),
        "--auth-token-file",
        &token_str,
    ]);
    assert_eq!(ok.code, 0, "stderr: {}", ok.stderr);
    assert!(ok.stdout.contains("status: "), "stdout: {}", ok.stdout);

    daemon.stop();
    let _ = fs::remove_dir_all(&token_dir);
}

#[test]
fn jawncode_subcommand_serves_the_one_call_lookup() {
    let key_hex = "66".repeat(32);
    let daemon = Daemon::start("jawncode", &key_hex);

    // An empty registry answers a no-match reply, not an error.
    let none = run(&["jawncode", "--socket", &daemon.socket_str(), "--query", "threads"]);
    assert_eq!(none.code, 0, "stderr: {}", none.stderr);
    assert!(none.stdout.contains("no capability matched"), "stdout: {}", none.stdout);
    let none_json = run(&[
        "jawncode",
        "--socket",
        &daemon.socket_str(),
        "--query",
        "threads",
        "--json",
    ]);
    assert_eq!(none_json.code, 0, "stderr: {}", none_json.stderr);
    assert!(none_json.stdout.contains("\"found\":0"), "stdout: {}", none_json.stdout);

    // Seed one capability row through the change feed (a Commit Put to
    // jawncode_index) and look it up over the CLI.
    let source = r#"
(define-capability (mailbox_count_threads)
  (words "count threads in a folder")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (route "/manager/mailbox/count")
  (method "get")
  (surfaces :voice :guide)
  (returns "the count, spoken")
  (does (app "mailbox" "count_threads" (folder $folder)))
  (slots (folder string "which folder" required "which folder"))
)
"#;
    let line = jawnql_jawncode::CapabilityRegistry::from_sources(&[source])
        .unwrap()
        .get("mailbox_count_threads")
        .unwrap()
        .to_json_line();
    let mut client = transport::connect(&daemon.socket).expect("connect daemon socket");
    let (session, token) = client.hello("ops-test").expect("hello");
    client
        .commit(
            session,
            &token,
            &jawnql_service::embedded::encode_put(
                "jawncode_index",
                "mailbox_count_threads",
                line.as_bytes(),
            ),
        )
        .expect("commit jawncode_index row");
    let _ = client.bye(session, &token);
    // The daemon serves one connection at a time: close this one before the
    // CLI opens its own session.
    drop(client);

    let hit = run(&[
        "jawncode",
        "--socket",
        &daemon.socket_str(),
        "--query",
        "how many threads in my inbox",
        "--surface",
        "voice",
    ]);
    assert_eq!(hit.code, 0, "stderr: {}", hit.stderr);
    assert!(
        hit.stdout.starts_with("jawncode: mailbox_count_threads"),
        "stdout: {}",
        hit.stdout
    );

    let hit_json = run(&[
        "jawncode",
        "--socket",
        &daemon.socket_str(),
        "--query",
        "count threads",
        "--app",
        "mailbox",
        "--json",
    ]);
    assert_eq!(hit_json.code, 0, "stderr: {}", hit_json.stderr);
    assert!(
        hit_json.stdout.contains("\"found\":1"),
        "stdout: {}",
        hit_json.stdout
    );
    assert!(
        hit_json.stdout.contains("\"name\":\"mailbox_count_threads\""),
        "stdout: {}",
        hit_json.stdout
    );

    let bad = run(&[
        "jawncode",
        "--socket",
        &daemon.socket_str(),
        "--query",
        "x",
        "--limit",
        "zero",
    ]);
    assert_eq!(bad.code, 2, "stderr: {}", bad.stderr);

    daemon.stop();
}

#[test]
fn backup_and_restore_round_trip_through_the_live_daemon() {
    let key_hex = "33".repeat(32);
    let daemon = Daemon::start("backup", &key_hex);
    put_one(&daemon.socket, "p1", b"ada");

    let backup_path = daemon.dir.join("backup.jawnql");
    let restored = daemon.dir.join("restored.jawnql");
    let backup_str = backup_path.display().to_string();
    let restored_str = restored.display().to_string();

    let backup = run(&[
        "backup",
        "--socket",
        &daemon.socket_str(),
        "--dest",
        &backup_str,
    ]);
    assert_eq!(backup.code, 0, "stderr: {}", backup.stderr);
    assert!(backup.stdout.starts_with("backup: ok"), "stdout: {}", backup.stdout);
    assert!(backup_path.exists());

    let backup_json_path = daemon.dir.join("backup-json.jawnql");
    let backup_json_str = backup_json_path.display().to_string();
    let backup_json = run(&[
        "backup",
        "--socket",
        &daemon.socket_str(),
        "--dest",
        &backup_json_str,
        "--json",
    ]);
    assert_eq!(backup_json.code, 0, "stderr: {}", backup_json.stderr);
    assert!(backup_json_path.exists());
    assert!(backup_json.stdout.contains("\"ok\":true"), "stdout: {}", backup_json.stdout);
    assert!(backup_json.stdout.contains("\"snapshot_seq\":"), "stdout: {}", backup_json.stdout);

    let restore = run(&[
        "restore",
        "--socket",
        &daemon.socket_str(),
        "--src",
        &backup_str,
        "--dest",
        &restored_str,
    ]);
    assert_eq!(restore.code, 0, "stderr: {}", restore.stderr);
    assert!(restore.stdout.starts_with("restore: ok"), "stdout: {}", restore.stdout);
    assert!(restore.stdout.contains("verified=true"), "stdout: {}", restore.stdout);
    assert!(restored.exists());

    // The restored file opens offline with the same house key.
    let doctor = run(&[
        "doctor",
        "--db",
        &restored_str,
        "--key-hex",
        &key_hex,
        "--json",
    ]);
    assert_eq!(doctor.code, 0, "stderr: {}", doctor.stderr);
    assert!(doctor.stdout.contains("\"ok\":true"), "stdout: {}", doctor.stdout);

    // Restoring over the live database path is refused by the daemon.
    let live = run(&[
        "restore",
        "--socket",
        &daemon.socket_str(),
        "--src",
        &backup_str,
        "--dest",
        &daemon.db.display().to_string(),
    ]);
    assert_eq!(live.code, 1);
    assert!(live.stderr.contains("SVC_RESTORE_LIVE_DB"), "stderr: {}", live.stderr);

    daemon.stop();
}

#[test]
fn doctor_and_verify_check_an_offline_store() {
    use jawnql_service::ops::lock_path;
    use jawnql_storage::{Store, StoreOptions};

    let dir = temp_dir("offline");
    let db = dir.join("house.jawnql");
    let key_hex = "11".repeat(32);
    {
        let _store = Store::create(&db, &[0x11u8; 32], 0, StoreOptions::default()).unwrap();
    }
    let db_str = db.display().to_string();

    let doctor = run(&["doctor", "--db", &db_str, "--key-hex", &key_hex]);
    assert_eq!(doctor.code, 0, "stderr: {}", doctor.stderr);
    assert!(doctor.stdout.starts_with("doctor: ok"), "stdout: {}", doctor.stdout);
    assert!(doctor.stdout.contains("locked=false"), "stdout: {}", doctor.stdout);

    fs::write(lock_path(&db), "0\n").unwrap();
    let locked = run(&[
        "doctor", "--db", &db_str, "--key-hex", &key_hex, "--quick", "--json",
    ]);
    assert_eq!(locked.code, 0, "stderr: {}", locked.stderr);
    assert!(locked.stdout.contains("\"quick\":true"), "stdout: {}", locked.stdout);
    assert!(locked.stdout.contains("\"lock_present\":true"), "stdout: {}", locked.stdout);
    fs::remove_file(lock_path(&db)).unwrap();

    let verify = run(&["verify", "--db", &db_str, "--key-hex", &key_hex, "--json"]);
    assert_eq!(verify.code, 0, "stderr: {}", verify.stderr);
    assert!(verify.stdout.contains("\"quick\":false"), "stdout: {}", verify.stdout);
    assert!(verify.stdout.contains("\"ok\":true"), "stdout: {}", verify.stdout);

    // A corrupt file is reported as a failed doctor (exit 1).
    fs::write(&db, b"not a jawnql store").unwrap();
    let corrupt = run(&["doctor", "--db", &db_str, "--key-hex", &key_hex, "--json"]);
    assert_eq!(corrupt.code, 1, "stdout: {} stderr: {}", corrupt.stdout, corrupt.stderr);
    assert!(
        corrupt.stdout.contains("\"ok\":false") || !corrupt.stderr.is_empty(),
        "stdout: {} stderr: {}",
        corrupt.stdout,
        corrupt.stderr
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn ops_subcommands_have_usage_and_help() {
    assert!(is_ops_subcommand(&args(&["status", "--socket", "/tmp/x"])));
    assert!(is_ops_subcommand(&args(&["health"])));
    assert!(is_ops_subcommand(&args(&[
        "power",
        "--socket",
        "/tmp/x",
        "--power",
        "mains"
    ])));
    assert!(!is_ops_subcommand(&args(&["--db", "/tmp/x"])));
    assert!(!is_ops_subcommand(&args(&[])));
    assert!(run_ops_command(&args(&["--db", "/tmp/x"])).is_none());
    assert!(run_ops_command(&args(&[])).is_none());

    let help = run(&["status", "--help"]);
    assert_eq!(help.code, 0);
    assert!(help.stdout.contains("jawnqld status"));
    assert!(help.stdout.contains("jawnqld health"));
    assert!(help.stdout.contains("jawnqld power"));
    assert!(help.stdout.contains("jawnqld doctor"));
    assert!(help.stdout.contains("jawnqld verify"));
    assert!(help.stdout.contains("jawnqld backup"));
    assert!(help.stdout.contains("jawnqld restore"));

    for name in ["status", "health", "power", "doctor", "verify", "backup", "restore"] {
        let out = run(&[name, "--help"]);
        assert_eq!(out.code, 0, "{name} --help");
        assert!(out.stdout.contains("usage:"), "{name}: {}", out.stdout);
    }

    let missing_socket = run(&["status"]);
    assert_eq!(missing_socket.code, 2);
    assert!(missing_socket.stderr.contains("--socket"), "stderr: {}", missing_socket.stderr);

    let missing_dest = run(&["backup", "--socket", "/tmp/x.sock"]);
    assert_eq!(missing_dest.code, 2);
    assert!(missing_dest.stderr.contains("--dest"), "stderr: {}", missing_dest.stderr);

    let missing_power = run(&["power", "--socket", "/tmp/x.sock"]);
    assert_eq!(missing_power.code, 2);
    assert!(missing_power.stderr.contains("--power"), "stderr: {}", missing_power.stderr);

    let missing_src = run(&["restore", "--socket", "/tmp/x.sock", "--dest", "/tmp/y"]);
    assert_eq!(missing_src.code, 2);
    assert!(missing_src.stderr.contains("--src"), "stderr: {}", missing_src.stderr);

    let missing_db = run(&["doctor", "--key-hex", &"00".repeat(32)]);
    assert_eq!(missing_db.code, 2);
    assert!(missing_db.stderr.contains("--db"), "stderr: {}", missing_db.stderr);

    let missing_key = run(&["doctor", "--db", "/tmp/x"]);
    assert_eq!(missing_key.code, 2);
    assert!(missing_key.stderr.contains("key"), "stderr: {}", missing_key.stderr);

    let bad_key = run(&["verify", "--db", "/tmp/x", "--key-hex", "zz"]);
    assert_eq!(bad_key.code, 2);
    assert!(bad_key.stderr.contains("house key"), "stderr: {}", bad_key.stderr);

    let unknown = run(&["health", "--socket", "/tmp/x.sock", "--bogus"]);
    assert_eq!(unknown.code, 2);
    assert!(unknown.stderr.contains("unknown option --bogus"), "stderr: {}", unknown.stderr);

    let unexpected = run(&["doctor", "extra"]);
    assert_eq!(unexpected.code, 2);
    assert!(unexpected.stderr.contains("unexpected argument"), "stderr: {}", unexpected.stderr);
}

fn run_bin(items: &[&str]) -> std::process::Output {
    let bin = env!("CARGO_BIN_EXE_jawnqld");
    Command::new(bin).args(items).output().expect("run jawnqld")
}

#[test]
fn ops_subcommands_run_through_the_jawnqld_binary() {
    let help = run_bin(&["status", "--help"]);
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("jawnqld status"));

    let verify_help = run_bin(&["verify", "--help"]);
    assert!(verify_help.status.success());
    assert!(String::from_utf8_lossy(&verify_help.stdout).contains("usage:"));

    let usage = run_bin(&["status"]);
    assert_eq!(usage.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&usage.stderr).contains("--socket"));

    let main_help = run_bin(&["--help"]);
    assert!(main_help.status.success());
    let text = String::from_utf8_lossy(&main_help.stdout);
    assert!(text.contains("jawnqld status"), "help: {text}");
    assert!(text.contains("jawnqld ops subcommands"), "help: {text}");

    let key_hex = "12".repeat(32);
    let daemon = Daemon::start("binary", &key_hex);
    let status = run_bin(&["status", "--socket", &daemon.socket_str()]);
    assert!(
        status.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&status.stderr)
    );
    assert!(String::from_utf8_lossy(&status.stdout).contains("status: "));

    let health = run_bin(&["health", "--socket", &daemon.socket_str(), "--json"]);
    assert!(health.status.success());
    assert!(String::from_utf8_lossy(&health.stdout).contains("\"ok\":true"));

    let dead = daemon.dir.join("dead.sock").display().to_string();
    let down = run_bin(&["health", "--socket", &dead]);
    assert_eq!(down.status.code(), Some(1));

    daemon.stop();

    // doctor runs offline through the binary too.
    let dir = temp_dir("binary-doctor");
    let db = dir.join("house.jawnql");
    {
        let _store = jawnql_storage::Store::create(
            &db,
            &[0x12u8; 32],
            0,
            jawnql_storage::StoreOptions::default(),
        )
        .unwrap();
    }
    let doctor = run_bin(&[
        "doctor",
        "--db",
        &db.display().to_string(),
        "--key-hex",
        &key_hex,
        "--json",
    ]);
    assert!(
        doctor.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&doctor.stderr)
    );
    assert!(String::from_utf8_lossy(&doctor.stdout).contains("\"ok\":true"));
    let _ = fs::remove_dir_all(&dir);
}
