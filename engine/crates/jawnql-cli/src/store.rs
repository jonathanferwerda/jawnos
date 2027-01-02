//! `jawnql store check|compact|backup|restore|rekey` — the storage maintenance
//! commands over the [`jawnql_storage`] core API (docs/jawnql.md slice 1,
//! docs/jawnql-format.md §10).
//!
//! Every command prints a human line by default and a JSON object with
//! `--json`; failures carry the stable storage error code and message.

use std::fmt::Write as _;
use std::fs;
use std::path::PathBuf;

use jawnql_storage::Store;

use crate::cli_args::{parse, Parsed};

pub const USAGE: &str = "\
jawnql — the JawnOS database admin tool (jawnql slice 1 storage core)

usage:
  jawnql --version
  jawnql store check   --db PATH [--quick] [--json] [--key-file PATH | --key-hex HEX]
  jawnql store compact --db PATH [--json] [--key-file PATH | --key-hex HEX]
  jawnql store backup  --db PATH --dest PATH [--keep N] [--json] [--key-file PATH | --key-hex HEX]
  jawnql store restore --src PATH --db PATH [--json] [--key-file PATH | --key-hex HEX]
  jawnql store rekey   --db PATH --epoch N [--new-key-file PATH | --new-key-hex HEX]
                       [--json] [--key-file PATH | --key-hex HEX]

The house key is 32 raw bytes in --key-file (or 64 hex characters);
--key-hex takes the 64 hex characters directly. rekey rewraps the file DEK
under the new house key/epoch (same key when --new-key-* is omitted).
backup --keep N prunes older snapshots beside --dest after a successful backup
(store_0001.jawnql, store-0002.jawnql, ...) keeping the N newest; the newest
snapshot is never removed.
";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

impl Outcome {
    fn ok(stdout: String) -> Self {
        Self { code: 0, stdout, stderr: String::new() }
    }

    fn fail(message: impl Into<String>) -> Self {
        Self { code: 1, stdout: String::new(), stderr: format!("jawnql: {}\n", message.into()) }
    }

    fn usage(message: impl Into<String>) -> Self {
        Self { code: 2, stdout: String::new(), stderr: format!("jawnql: {}\n\n{}", message.into(), USAGE) }
    }
}

const VALUE_FLAGS: &[&str] = &[
    "db", "dest", "src", "key-file", "key-hex", "new-key-file", "new-key-hex", "epoch", "keep",
];
const SWITCH_FLAGS: &[&str] = &["json", "quick", "help"];

/// Run a `store ...` subcommand (the word `store` has already been consumed).
pub fn dispatch(args: &[String]) -> Outcome {
    if args.is_empty() || args.iter().any(|a| a == "-h" || a == "--help") {
        return Outcome::ok(USAGE.to_string());
    }
    let command = args[0].as_str();
    let parsed = match parse(&args[1..], VALUE_FLAGS, SWITCH_FLAGS) {
        Ok(p) => p,
        Err(e) => return Outcome::usage(e),
    };
    if parsed.switch("help") {
        return Outcome::ok(USAGE.to_string());
    }
    match command {
        "check" => cmd_check(&parsed),
        "compact" => cmd_compact(&parsed),
        "backup" => cmd_backup(&parsed),
        "restore" => cmd_restore(&parsed),
        "rekey" => cmd_rekey(&parsed),
        other => Outcome::usage(format!("unknown store subcommand '{other}'")),
    }
}

fn err_text(e: jawnql_storage::StorageError) -> String {
    format!("{}: {}", e.code, e.message)
}

fn path_arg(p: &Parsed, name: &str) -> Result<PathBuf, String> {
    Ok(PathBuf::from(p.require_flag(name)?))
}

fn decode_hex(s: &str) -> Result<[u8; 32], String> {
    let text = s.trim();
    if text.len() != 64 {
        return Err(format!("house key hex must be 64 hex characters (got {})", text.len()));
    }
    let mut key = [0u8; 32];
    let bytes = text.as_bytes();
    for i in 0..32 {
        let hi = hex_nibble(bytes[i * 2]).ok_or_else(|| "house key has a non-hex character".to_string())?;
        let lo = hex_nibble(bytes[i * 2 + 1]).ok_or_else(|| "house key has a non-hex character".to_string())?;
        key[i] = (hi << 4) | lo;
    }
    Ok(key)
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub(crate) fn load_key(p: &Parsed, file_flag: &str, hex_flag: &str) -> Result<[u8; 32], String> {
    if let Some(hex) = p.flag(hex_flag) {
        return decode_hex(hex);
    }
    let path = p
        .flag(file_flag)
        .ok_or_else(|| format!("house key required (--{file_flag} PATH or --{hex_flag} HEX)"))?;
    let bytes = fs::read(path).map_err(|e| format!("cannot read key file '{path}': {e}"))?;
    if bytes.len() == 32 {
        let mut key = [0u8; 32];
        key.copy_from_slice(&bytes);
        return Ok(key);
    }
    let text = String::from_utf8_lossy(&bytes);
    decode_hex(&text)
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

fn json_opt_u64(value: Option<u64>) -> String {
    match value {
        Some(v) => v.to_string(),
        None => "null".to_string(),
    }
}

fn cmd_check(p: &Parsed) -> Outcome {
    let db = match path_arg(p, "db") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let key = match load_key(p, "key-file", "key-hex") {
        Ok(k) => k,
        Err(e) => return Outcome::usage(e),
    };
    let quick = p.switch("quick");
    let json = p.switch("json");
    let store = match Store::open(&db, &key) {
        Ok(s) => s,
        Err(e) => return Outcome::fail(err_text(e)),
    };
    let report = store.check(quick);
    let failure_json = match &report.first_failure {
        Some(f) => format!(
            "{{\"code\":\"{}\",\"page\":{},\"message\":\"{}\"}}",
            json_escape(f.code),
            json_opt_u64(f.page),
            json_escape(&f.message)
        ),
        None => "null".to_string(),
    };
    let code = if report.ok { 0 } else { 1 };
    if json {
        let body = format!(
            "{{\"ok\":{},\"quick\":{},\"pages_checked\":{},\"superblock_generation\":{},\"first_failure\":{}}}\n",
            report.ok, report.quick, report.pages_checked, report.superblock_generation, failure_json
        );
        return Outcome { code, stdout: body, stderr: String::new() };
    }
    let mut out = format!(
        "check: {} (pages_checked={} generation={} quick={})\n",
        if report.ok { "ok" } else { "failed" },
        report.pages_checked,
        report.superblock_generation,
        report.quick
    );
    if let Some(f) = &report.first_failure {
        let page = f.page.map(|p| p.to_string()).unwrap_or_else(|| "-".to_string());
        let _ = writeln!(out, "  failure: {} page {}: {}", f.code, page, f.message);
    }
    Outcome { code, stdout: out, stderr: String::new() }
}

fn cmd_compact(p: &Parsed) -> Outcome {
    let db = match path_arg(p, "db") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let key = match load_key(p, "key-file", "key-hex") {
        Ok(k) => k,
        Err(e) => return Outcome::usage(e),
    };
    let mut store = match Store::open(&db, &key) {
        Ok(s) => s,
        Err(e) => return Outcome::fail(err_text(e)),
    };
    let report = match store.compact() {
        Ok(r) => r,
        Err(e) => return Outcome::fail(err_text(e)),
    };
    if p.switch("json") {
        let body = format!(
            "{{\"ok\":true,\"pages_before\":{},\"pages_after\":{},\"bytes_reclaimed\":{}}}\n",
            report.pages_before, report.pages_after, report.bytes_reclaimed
        );
        return Outcome::ok(body);
    }
    Outcome::ok(format!(
        "compact: ok (pages {} -> {}, {} bytes reclaimed)\n",
        report.pages_before, report.pages_after, report.bytes_reclaimed
    ))
}

fn cmd_backup(p: &Parsed) -> Outcome {
    let db = match path_arg(p, "db") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let dest = match path_arg(p, "dest") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let keep = match jawnql_service::ops::keep_option(p.flag("keep")) {
        Ok(value) => value,
        Err(e) => return Outcome::usage(e),
    };
    let key = match load_key(p, "key-file", "key-hex") {
        Ok(k) => k,
        Err(e) => return Outcome::usage(e),
    };
    let store = match Store::open(&db, &key) {
        Ok(s) => s,
        Err(e) => return Outcome::fail(err_text(e)),
    };
    let report = match store.backup(&dest) {
        Ok(r) => r,
        Err(e) => return Outcome::fail(err_text(e)),
    };
    let pruned = match keep {
        Some(keep) => match jawnql_service::ops::prune_snapshots(&dest, keep) {
            Ok(r) => Some(r),
            Err(e) => {
                return Outcome::fail(format!(
                    "backup wrote {} but pruning failed: {e}",
                    dest.display()
                ))
            }
        },
        None => None,
    };
    let pruned_field = match &pruned {
        Some(r) => format!(",\"pruned\":{}", r.removed.len()),
        None => String::new(),
    };
    let prune_text = match &pruned {
        Some(r) => format!(", kept {} snapshot(s), pruned {}", r.kept, r.removed.len()),
        None => String::new(),
    };
    if p.switch("json") {
        let body = format!(
            "{{\"ok\":true,\"path\":\"{}\",\"pages\":{},\"bytes\":{},\"snapshot_seq\":{}{}}}\n",
            json_escape(&report.path.to_string_lossy()),
            report.pages,
            report.bytes,
            report.snapshot_seq,
            pruned_field
        );
        return Outcome::ok(body);
    }
    Outcome::ok(format!(
        "backup: ok ({} pages, {} bytes, snapshot {} -> {}{})\n",
        report.pages,
        report.bytes,
        report.snapshot_seq,
        report.path.display(),
        prune_text
    ))
}

fn cmd_restore(p: &Parsed) -> Outcome {
    let src = match path_arg(p, "src") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let db = match path_arg(p, "db") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let key = match load_key(p, "key-file", "key-hex") {
        Ok(k) => k,
        Err(e) => return Outcome::usage(e),
    };
    let report = match Store::restore(&src, &db, &key) {
        Ok(r) => r,
        Err(e) => return Outcome::fail(err_text(e)),
    };
    if p.switch("json") {
        let body = format!(
            "{{\"ok\":true,\"path\":\"{}\",\"pages\":{},\"bytes\":{},\"verified\":{}}}\n",
            json_escape(&report.path.to_string_lossy()),
            report.pages,
            report.bytes,
            report.verified
        );
        return Outcome::ok(body);
    }
    Outcome::ok(format!(
        "restore: ok ({} pages, {} bytes, verified={} -> {})\n",
        report.pages,
        report.bytes,
        report.verified,
        report.path.display()
    ))
}

fn cmd_rekey(p: &Parsed) -> Outcome {
    let db = match path_arg(p, "db") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let key = match load_key(p, "key-file", "key-hex") {
        Ok(k) => k,
        Err(e) => return Outcome::usage(e),
    };
    let epoch_text = match p.require_flag("epoch") {
        Ok(v) => v,
        Err(e) => return Outcome::usage(e),
    };
    let epoch: u32 = match epoch_text.parse() {
        Ok(v) => v,
        Err(_) => return Outcome::usage(format!("--epoch must be an unsigned integer (got '{epoch_text}')")),
    };
    let new_key = if p.flag("new-key-file").is_some() || p.flag("new-key-hex").is_some() {
        match load_key(p, "new-key-file", "new-key-hex") {
            Ok(k) => k,
            Err(e) => return Outcome::usage(e),
        }
    } else {
        key
    };
    let mut store = match Store::open(&db, &key) {
        Ok(s) => s,
        Err(e) => return Outcome::fail(err_text(e)),
    };
    if let Err(e) = store.rekey(&new_key, epoch) {
        return Outcome::fail(err_text(e));
    }
    if p.switch("json") {
        return Outcome::ok(format!("{{\"ok\":true,\"epoch\":{epoch}}}\n"));
    }
    Outcome::ok(format!("rekey: ok (key epoch {epoch})\n"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_keys_decode_and_reject_bad_lengths() {
        let hex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
        let key = decode_hex(hex).unwrap();
        assert_eq!(key[0], 0x00);
        assert_eq!(key[1], 0x11);
        assert_eq!(key[31], 0xff);
        assert!(decode_hex("abcd").is_err());
        assert!(decode_hex(&"zz".repeat(32)).is_err());
    }

    #[test]
    fn missing_db_is_a_usage_error() {
        let out = dispatch(&["check".to_string(), "--json".to_string()]);
        assert_eq!(out.code, 2);
        assert!(out.stderr.contains("--db"));
    }

    #[test]
    fn unknown_subcommand_prints_usage() {
        let out = dispatch(&["frobnicate".to_string()]);
        assert_eq!(out.code, 2);
        assert!(out.stderr.contains("unknown store subcommand"));
    }

    #[test]
    fn json_escaping_handles_quotes_and_controls() {
        assert_eq!(json_escape("a\"b\\c\n"), "a\\\"b\\\\c\\n");
    }

    #[test]
    fn store_backup_keep_prunes_older_snapshots() {
        use std::fs::OpenOptions;
        use std::time::{Duration, UNIX_EPOCH};

        let dir = std::env::temp_dir().join(format!(
            "jawnql-store-backup-keep-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let db = dir.join("house.jawnql");
        let key = [0x44u8; 32];
        Store::create(&db, &key, 0, jawnql_storage::StoreOptions::default()).unwrap();
        let hex = "44".repeat(32);
        for (name, secs) in [("snap-1.jawnql", 1_700_000_001u64), ("snap-2.jawnql", 1_700_000_002)] {
            let path = dir.join(name);
            fs::write(&path, b"old snapshot").unwrap();
            OpenOptions::new()
                .write(true)
                .open(&path)
                .unwrap()
                .set_modified(UNIX_EPOCH + Duration::from_secs(secs))
                .unwrap();
        }
        let dest = dir.join("snap-3.jawnql");
        let out = dispatch(&[
            "backup".to_string(),
            "--db".to_string(),
            db.display().to_string(),
            "--dest".to_string(),
            dest.display().to_string(),
            "--keep".to_string(),
            "2".to_string(),
            "--key-hex".to_string(),
            hex.clone(),
            "--json".to_string(),
        ]);
        assert_eq!(out.code, 0, "stderr: {}", out.stderr);
        assert!(out.stdout.contains("\"pruned\":1"), "stdout: {}", out.stdout);
        assert!(dest.exists());
        assert!(dir.join("snap-2.jawnql").exists());
        assert!(!dir.join("snap-1.jawnql").exists());

        let usage = dispatch(&[
            "backup".to_string(),
            "--db".to_string(),
            db.display().to_string(),
            "--dest".to_string(),
            dir.join("snap-4.jawnql").display().to_string(),
            "--keep".to_string(),
            "0".to_string(),
            "--key-hex".to_string(),
            hex,
        ]);
        assert_eq!(usage.code, 2);
        assert!(!dir.join("snap-4.jawnql").exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
