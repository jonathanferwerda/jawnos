//! `jawnql status|doctor|verify` — the local service and integrity ops
//! commands (slice 6 part 2, job 706).
//!
//! * `status` connects to a running `jawnqld` socket, opens a session and
//!   prints the metrics ([`jawnql_service::ops::status_text`] or `--json`).
//! * `doctor` opens the encrypted store and runs the integrity check
//!   (`--quick` samples the superblock-adjacent pages, the default checks
//!   every page) and reports whether a daemon lock file is present.
//! * `verify` is `doctor` with every page checked.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use jawnql_service::ops as service_ops;
use jawnql_service::ops::KeyHolder;
use jawnql_service::transport;

use crate::cli_args::{parse, Parsed};
use crate::store::Outcome;

pub const USAGE: &str = "\
jawnql — the JawnOS database admin tool

usage:
  jawnql --version
  jawnql store check    --db PATH [--quick] [--json] [--key-file PATH | --key-hex HEX]
  jawnql store compact  --db PATH [--json] [--key-file PATH | --key-hex HEX]
  jawnql store backup   --db PATH --dest PATH [--json] [--key-file PATH | --key-hex HEX]
  jawnql store restore  --src PATH --db PATH [--json] [--key-file PATH | --key-hex HEX]
  jawnql store rekey    --db PATH --epoch N [--new-key-file PATH | --new-key-hex HEX]
                        [--json] [--key-file PATH | --key-hex HEX]
  jawnql status         --socket PATH [--client-name NAME] [--json]
  jawnql doctor         --db PATH [--quick] [--json] [--key-file PATH | --key-hex HEX]
  jawnql verify         --db PATH [--json] [--key-file PATH | --key-hex HEX]
";

fn ok(stdout: String) -> Outcome {
    Outcome { code: 0, stdout, stderr: String::new() }
}

fn fail(message: impl Into<String>) -> Outcome {
    Outcome { code: 1, stdout: String::new(), stderr: format!("jawnql: {}\n", message.into()) }
}

fn usage(message: impl Into<String>) -> Outcome {
    Outcome {
        code: 2,
        stdout: String::new(),
        stderr: format!("jawnql: {}\n\n{}", message.into(), USAGE),
    }
}

fn load_key(p: &Parsed) -> Result<KeyHolder, String> {
    if let Some(hex) = p.flag("key-hex") {
        return KeyHolder::from_hex(hex);
    }
    let path = p
        .flag("key-file")
        .ok_or_else(|| "house key required (--key-file PATH or --key-hex HEX)".to_string())?;
    KeyHolder::load_file(Path::new(path))
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out
}

/// `jawnql status --socket PATH [--json]`.
pub fn dispatch_status(args: &[String]) -> Outcome {
    let parsed = match parse(args, &["socket", "client-name"], &["json", "help"]) {
        Ok(p) => p,
        Err(e) => return usage(e),
    };
    if parsed.switch("help") {
        return ok(USAGE.to_string());
    }
    let socket = match parsed.require_flag("socket") {
        Ok(v) => PathBuf::from(v),
        Err(e) => return usage(e),
    };
    let client_name = parsed.flag("client-name").unwrap_or("jawnql-cli");
    let mut client = match transport::connect(&socket) {
        Ok(c) => c,
        Err(e) => return fail(format!("status {}: {}: {}", socket.display(), e.code(), e)),
    };
    let (session, token) = match client.hello(client_name) {
        Ok(pair) => pair,
        Err(e) => return fail(format!("status hello: {}: {}", e.code(), e)),
    };
    let metrics = match client.status(session, &token) {
        Ok(m) => m,
        Err(e) => return fail(format!("status: {}: {}", e.code(), e)),
    };
    let _ = client.bye(session, &token);
    let text = if parsed.switch("json") {
        service_ops::status_json(&metrics)
    } else {
        service_ops::status_text(&metrics)
    };
    ok(text)
}

/// `jawnql doctor [--quick]` / `jawnql verify`.
pub fn dispatch_doctor(args: &[String], verify: bool) -> Outcome {
    let parsed = match parse(args, &["db", "key-file", "key-hex"], &["json", "quick", "help"]) {
        Ok(p) => p,
        Err(e) => return usage(e),
    };
    if parsed.switch("help") {
        return ok(USAGE.to_string());
    }
    let db = match parsed.require_flag("db") {
        Ok(v) => PathBuf::from(v),
        Err(e) => return usage(e),
    };
    let key = match load_key(&parsed) {
        Ok(k) => k,
        Err(e) => return usage(e),
    };
    let quick = !verify && parsed.switch("quick");
    let report = match service_ops::doctor(&db, &key, quick) {
        Ok(r) => r,
        Err(e) => return fail(format!("{}: {}", e.code, e.message)),
    };
    let label = if verify { "verify" } else { "doctor" };
    let code = if report.ok() { 0 } else { 1 };
    if parsed.switch("json") {
        let failure_json = match &report.check.first_failure {
            Some(f) => format!(
                "{{\"code\":\"{}\",\"page\":{},\"message\":\"{}\"}}",
                json_escape(f.code),
                f.page.map(|p| p.to_string()).unwrap_or_else(|| "null".to_string()),
                json_escape(&f.message)
            ),
            None => "null".to_string(),
        };
        let body = format!(
            "{{\"ok\":{},\"quick\":{},\"pages_checked\":{},\"superblock_generation\":{},\"lock_present\":{},\"first_failure\":{}}}\n",
            report.check.ok,
            report.check.quick,
            report.check.pages_checked,
            report.check.superblock_generation,
            report.lock_present,
            failure_json
        );
        return Outcome { code, stdout: body, stderr: String::new() };
    }
    let mut out = format!(
        "{}: {} (pages_checked={} generation={} quick={} locked={})\n",
        label,
        if report.ok() { "ok" } else { "failed" },
        report.check.pages_checked,
        report.check.superblock_generation,
        report.check.quick,
        report.lock_present
    );
    if let Some(f) = &report.check.first_failure {
        let page = f.page.map(|p| p.to_string()).unwrap_or_else(|| "-".to_string());
        let _ = writeln!(out, "  failure: {} page {}: {}", f.code, page, f.message);
    }
    Outcome { code, stdout: out, stderr: String::new() }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_storage::{Store, StoreOptions};
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!(
            "jawnql-cli-ops-{tag}-{}-{n}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn doctor_and_verify_report_on_a_created_store() {
        let dir = temp_dir("doctor");
        let db = dir.join("house.jawnql");
        let key_hex = "11".repeat(32);
        {
            let _store = Store::create(&db, &[0x11u8; 32], 0, StoreOptions::default()).unwrap();
        }
        let out = dispatch_doctor(
            &[
                "--db".to_string(),
                db.display().to_string(),
                "--key-hex".to_string(),
                key_hex.clone(),
            ],
            false,
        );
        assert_eq!(out.code, 0, "stderr: {}", out.stderr);
        assert!(out.stdout.contains("doctor: ok"));
        assert!(out.stdout.contains("locked=false"));

        let quick = dispatch_doctor(
            &[
                "--db".to_string(),
                db.display().to_string(),
                "--key-hex".to_string(),
                key_hex.clone(),
                "--quick".to_string(),
                "--json".to_string(),
            ],
            false,
        );
        assert_eq!(quick.code, 0);
        assert!(quick.stdout.contains("\"ok\":true"));
        assert!(quick.stdout.contains("\"quick\":true"));

        let verify = dispatch_doctor(
            &[
                "--db".to_string(),
                db.display().to_string(),
                "--key-hex".to_string(),
                key_hex,
                "--json".to_string(),
            ],
            true,
        );
        assert_eq!(verify.code, 0);
        assert!(verify.stdout.contains("\"quick\":false"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn doctor_missing_db_or_key_is_a_usage_error() {
        let out = dispatch_doctor(&["--db".to_string(), "/tmp/x".to_string()], false);
        assert_eq!(out.code, 2);
        assert!(out.stderr.contains("key"));
        let out = dispatch_doctor(&["--key-hex".to_string(), "00".repeat(32)], false);
        assert_eq!(out.code, 2);
        assert!(out.stderr.contains("--db"));
    }

    #[test]
    fn doctor_reports_a_corrupt_store_as_failed() {
        let dir = temp_dir("corrupt");
        let db = dir.join("house.jawnql");
        let key_hex = "22".repeat(32);
        {
            let _store = Store::create(&db, &[0x22u8; 32], 0, StoreOptions::default()).unwrap();
        }
        fs::write(&db, b"not a jawnql store").unwrap();
        let out = dispatch_doctor(
            &[
                "--db".to_string(),
                db.display().to_string(),
                "--key-hex".to_string(),
                key_hex,
                "--json".to_string(),
            ],
            false,
        );
        assert_eq!(out.code, 1);
        assert!(out.stdout.contains("\"ok\":false") || !out.stderr.is_empty());
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn status_connects_to_a_live_socket_and_prints_metrics() {
        use jawnql_service::embedded::MemoryHandler;
        use jawnql_service::{transport::LocalServer, ServiceCore};

        let dir = temp_dir("status");
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let socket = dir.join(format!("jawnqld-{nanos}.sock"));
        let server = LocalServer::bind(&socket).unwrap();
        let handle = std::thread::spawn(move || {
            let mut core = ServiceCore::new(MemoryHandler::new(), 3);
            server.serve_n(&mut core, 1).unwrap();
        });
        let out = dispatch_status(&[
            "--socket".to_string(),
            socket.display().to_string(),
            "--client-name".to_string(),
            "cli-test".to_string(),
        ]);
        assert_eq!(out.code, 0, "stderr: {}", out.stderr);
        assert!(out.stdout.contains("status: sessions=1"));
        assert!(out.stdout.contains("latency_ms: p50=0"));
        handle.join().unwrap();
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn status_without_socket_is_a_usage_error() {
        let out = dispatch_status(&[]);
        assert_eq!(out.code, 2);
        assert!(out.stderr.contains("--socket"));
    }
}
