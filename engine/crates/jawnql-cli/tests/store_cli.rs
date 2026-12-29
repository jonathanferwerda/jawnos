//! End-to-end test of the `jawnql store` CLI against a real encrypted store:
//! check, compact, backup, restore and rekey through the binary.

use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

use jawnql_page::PageType;
use jawnql_page::{encode_payload, PayloadHeader};
use jawnql_storage::{Store, StoreOptions};

static COUNTER: AtomicU64 = AtomicU64::new(0);

fn temp_dir(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    let n = COUNTER.fetch_add(1, Ordering::SeqCst);
    path.push(format!("jawnql-cli-{}-{}-{}", name, std::process::id(), n));
    let _ = fs::remove_dir_all(&path);
    fs::create_dir_all(&path).expect("create temp dir");
    path
}

fn run(args: &[&str]) -> (i32, String, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_jawnql"))
        .args(args)
        .output()
        .expect("run jawnql binary");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

fn key_file(dir: &PathBuf, name: &str, key: &[u8; 32]) -> PathBuf {
    let path = dir.join(name);
    fs::write(&path, key).expect("write key file");
    path
}

fn meta_page(cell: &[u8]) -> Vec<u8> {
    let header = PayloadHeader {
        page_type: PageType::Meta,
        flags: 0,
        cell_count: 0,
        cell_content_start: 0,
        free_space_end: 0,
        fragmented_free_bytes: 0,
        reserved: 0,
        collection_id: 0,
        page_lsn: 0,
        page_generation: 0,
    };
    // 32-byte payload header + cells must fit after the 16-byte frame header,
    // the 12-byte codec frame header and the 16-byte AEAD tag.
    encode_payload(8192 - 44, &header, &[cell.to_vec()]).expect("encode meta payload")
}

#[test]
fn store_check_compact_backup_restore_rekey_roundtrip() {
    let dir = temp_dir("roundtrip");
    let key = [0x42u8; 32];
    let db = dir.join("house.db");
    let kf = key_file(&dir, "house.key", &key);
    let db_s = db.to_string_lossy().into_owned();
    let kf_s = kf.to_string_lossy().into_owned();

    {
        let mut store = Store::create(&db, &key, 0, StoreOptions::default()).expect("create store");
        let page = store
            .put_page(PageType::Meta, &meta_page(b"jawnql-cli-test-payload"))
            .expect("put page");
        assert!(page >= 2, "first data page follows the two superblocks");
        store.commit().expect("commit");
    }

    let (code, out, err) = run(&["store", "check", "--db", &db_s, "--key-file", &kf_s, "--json"]);
    assert_eq!(code, 0, "check failed: stdout={out} stderr={err}");
    assert!(out.contains("\"ok\":true"), "check json: {out}");
    assert!(out.contains("\"pages_checked\""), "check json: {out}");
    assert!(out.contains("\"superblock_generation\""), "check json: {out}");

    let (code, out, err) = run(&["store", "check", "--db", &db_s, "--key-file", &kf_s, "--quick"]);
    assert_eq!(code, 0, "quick check failed: {err}");
    assert!(out.starts_with("check: ok"), "human check: {out}");

    let (code, out, err) = run(&["store", "compact", "--db", &db_s, "--key-file", &kf_s, "--json"]);
    assert_eq!(code, 0, "compact failed: {err}");
    assert!(out.contains("\"pages_before\""), "compact json: {out}");
    assert!(out.contains("\"bytes_reclaimed\""), "compact json: {out}");

    let bak = dir.join("house.snap");
    let bak_s = bak.to_string_lossy().into_owned();
    let (code, out, err) = run(&[
        "store", "backup", "--db", &db_s, "--dest", &bak_s, "--key-file", &kf_s, "--json",
    ]);
    assert_eq!(code, 0, "backup failed: {err}");
    assert!(out.contains("\"pages\""), "backup json: {out}");
    assert!(out.contains("\"snapshot_seq\""), "backup json: {out}");
    assert!(bak.exists(), "backup file written");
    let bak_bytes = fs::read(&bak).expect("read backup");
    assert!(
        !String::from_utf8_lossy(&bak_bytes).contains("jawnql-cli-test-payload"),
        "backup ciphertext must not reveal page plaintext"
    );

    let db2 = dir.join("restored.db");
    let db2_s = db2.to_string_lossy().into_owned();
    let (code, out, err) = run(&[
        "store", "restore", "--src", &bak_s, "--db", &db2_s, "--key-file", &kf_s, "--json",
    ]);
    assert_eq!(code, 0, "restore failed: {err}");
    assert!(out.contains("\"verified\":true"), "restore json: {out}");
    let (code, out, err) = run(&["store", "check", "--db", &db2_s, "--key-file", &kf_s, "--json"]);
    assert_eq!(code, 0, "restored check failed: {err} {out}");
    assert!(out.contains("\"ok\":true"), "restored check json: {out}");

    let new_key = [0x99u8; 32];
    let nkf = key_file(&dir, "new.key", &new_key);
    let nkf_s = nkf.to_string_lossy().into_owned();
    let (code, out, err) = run(&[
        "store", "rekey", "--db", &db_s, "--key-file", &kf_s, "--new-key-file", &nkf_s,
        "--epoch", "1", "--json",
    ]);
    assert_eq!(code, 0, "rekey failed: {err}");
    assert!(out.contains("\"epoch\":1"), "rekey json: {out}");

    let (code, _, _) = run(&["store", "check", "--db", &db_s, "--key-file", &kf_s]);
    assert_ne!(code, 0, "the old house key must not open the rekeyed store");

    let (code, out, err) = run(&["store", "check", "--db", &db_s, "--key-file", &nkf_s, "--json"]);
    assert_eq!(code, 0, "new key check failed: {err} {out}");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn wrong_key_and_bad_options_fail_cleanly() {
    let dir = temp_dir("errors");
    let key = [0x17u8; 32];
    let db = dir.join("house.db");
    let kf = key_file(&dir, "house.key", &key);
    let db_s = db.to_string_lossy().into_owned();
    let kf_s = kf.to_string_lossy().into_owned();
    {
        let mut store = Store::create(&db, &key, 0, StoreOptions::default()).expect("create store");
        store.put_page(PageType::Meta, &meta_page(b"x")).expect("put page");
        store.commit().expect("commit");
    }

    let bad = key_file(&dir, "bad.key", &[0x55u8; 32]);
    let bad_s = bad.to_string_lossy().into_owned();
    let (code, out, err) = run(&["store", "check", "--db", &db_s, "--key-file", &bad_s]);
    assert_ne!(code, 0, "wrong key must fail");
    assert!(out.is_empty(), "no stdout on failure: {out}");
    assert!(err.contains("jawnql:"), "error prefix: {err}");
    assert!(
        err.contains("KEY_WRONG")
            || err.contains("KEY_EPOCH_STALE")
            || err.contains("SUPERBLOCK_CORRUPT")
            || err.contains("PAGE_AAD_MISMATCH"),
        "stable error code expected: {err}"
    );

    let hex_s = "aa".repeat(32);
    let (code, _, err) = run(&["store", "check", "--db", &db_s, "--key-hex", &hex_s]);
    assert_ne!(code, 0, "wrong hex key must fail: {err}");

    let (code, _, err) = run(&["store", "check", "--key-file", &kf_s]);
    assert_eq!(code, 2, "missing --db is a usage error");
    assert!(err.contains("--db"), "usage names the option: {err}");

    let (code, _, err) = run(&["store", "rekey", "--db", &db_s, "--key-file", &kf_s, "--epoch", "x"]);
    assert_eq!(code, 2, "bad epoch is a usage error");
    assert!(err.contains("--epoch"), "usage names the epoch: {err}");

    let _ = fs::remove_dir_all(&dir);
}
