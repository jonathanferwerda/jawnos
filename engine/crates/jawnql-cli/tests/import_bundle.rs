//! Integration tests for `jawnql import-bundle` (jawnql slice 10 part 2,
//! job 00000710): a bundle written like `scripts/jawnql_import_sqlite.pl`
//! imports into the encrypted store, verifies rows on read-back, and catches
//! manifest tampering.

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

use jawnql_cli::import::{
    canonical_row_line, format_f64_17g, run_import, Cell, ColumnSpec,
};
use jawnql_storage::Store;
use jawnql_types::{Row, Value};
use sha2::{Digest, Sha256};

fn temp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!(
        "jawnql-import-engine-{}-{}-{}",
        std::process::id(),
        tag,
        nanos
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("temp dir");
    dir
}

fn sha_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    format!("{:x}", h.finalize())
}

fn cols(pairs: &[(&str, &str, u32)]) -> Vec<ColumnSpec> {
    pairs
        .iter()
        .map(|(name, ty, pk)| ColumnSpec {
            name: name.to_string(),
            declared_type: ty.to_string(),
            notnull: 0,
            pk: *pk,
        })
        .collect()
}

fn column_json(columns: &[ColumnSpec]) -> serde_json::Value {
    serde_json::Value::Array(
        columns
            .iter()
            .map(|c| {
                serde_json::json!({
                    "name": c.name,
                    "type": c.declared_type,
                    "notnull": c.notnull,
                    "pk": c.pk,
                })
            })
            .collect(),
    )
}

fn table_entry(
    file: &str,
    row_count: u64,
    row_hash: &str,
    file_sha256: &str,
    rowid: bool,
    columns: &[ColumnSpec],
) -> serde_json::Value {
    serde_json::json!({
        "file": file,
        "file_sha256": file_sha256,
        "bytes": 0,
        "row_count": row_count,
        "row_hash": row_hash,
        "rowid": if rowid { 1 } else { 0 },
        "virtual": 0,
        "sql_sha256": "0".repeat(64),
        "columns": column_json(columns),
    })
}

fn write_bundle(dir: &PathBuf) -> (String, serde_json::Value) {
    let data_dir = dir.join("data");
    fs::create_dir_all(&data_dir).unwrap();

    let items_cols = cols(&[
        ("big", "INTEGER", 0),
        ("blob", "BLOB", 0),
        ("id", "INTEGER", 1),
        ("name", "TEXT", 0),
        ("opt", "REAL", 0),
        ("price", "REAL", 0),
        ("qty", "INTEGER", 0),
    ]);
    let line1 = "{\"rowid\":\"1\",\"values\":{\"big\":{\"t\":\"integer\",\"v\":\"9223372036854775807\"},\"blob\":{\"t\":\"blob\",\"v\":\"00ff\"},\"id\":{\"t\":\"integer\",\"v\":\"1\"},\"name\":{\"t\":\"text\",\"v\":\"caf\u{e9} \u{2615}\\nline2\\t\\\"q\\\"\\\\/\"},\"opt\":{\"t\":\"null\"},\"price\":{\"t\":\"real\",\"v\":\"0.10000000000000001\"},\"qty\":{\"t\":\"integer\",\"v\":\"-7\"}}}";
    let line2 = "{\"rowid\":\"2\",\"values\":{\"big\":{\"t\":\"integer\",\"v\":\"-9223372036854775808\"},\"blob\":{\"t\":\"null\"},\"id\":{\"t\":\"integer\",\"v\":\"2\"},\"name\":{\"t\":\"text\",\"v\":\"plain\"},\"opt\":{\"t\":\"real\",\"v\":\"2.5\"},\"price\":{\"t\":\"real\",\"v\":\"-0.25\"},\"qty\":{\"t\":\"integer\",\"v\":\"0\"}}}";
    let items_body = format!("{line1}\n{line2}\n");
    fs::write(data_dir.join("items.jsonl"), &items_body).unwrap();
    let items_hash = sha_hex(format!("{line1}\n{line2}\n").as_bytes());

    // A row larger than the 8 KiB page payload cap: the record spans pages.
    let large_cols = cols(&[("id", "INTEGER", 1), ("body", "TEXT", 0)]);
    let big_text = "x".repeat(20_000);
    let large_line = format!(
        "{{\"rowid\":\"1\",\"values\":{{\"body\":{{\"t\":\"text\",\"v\":\"{big_text}\"}},\"id\":{{\"t\":\"integer\",\"v\":\"1\"}}}}}}"
    );
    let large_body = format!("{large_line}\n");
    fs::write(data_dir.join("large.jsonl"), &large_body).unwrap();
    let large_hash = sha_hex(large_body.as_bytes());

    // WITHOUT ROWID table: no rowid in the canonical line.
    let kv_cols = cols(&[("k", "TEXT", 1), ("v", "BLOB", 0)]);
    let kv_line = "{\"values\":{\"k\":{\"t\":\"text\",\"v\":\"a\"},\"v\":{\"t\":\"blob\",\"v\":\"deadbeef\"}}}";
    let kv_body = format!("{kv_line}\n");
    fs::write(data_dir.join("kv.jsonl"), &kv_body).unwrap();
    let kv_hash = sha_hex(kv_body.as_bytes());

    let empty_cols = cols(&[("id", "INTEGER", 1)]);
    fs::write(data_dir.join("empty.jsonl"), b"").unwrap();
    let empty_hash = sha_hex(b"");

    let manifest = serde_json::json!({
        "schema": "jawnql-import-sqlite/1",
        "created_at": 1,
        "partial": 0,
        "source": { "basename": "fixture.db", "sqlite_version": "3.46.1", "page_size": 4096, "journal_mode": "delete" },
        "objects": [],
        "schema_hash": "abc123def456",
        "tables": {
            "empty_t": table_entry("data/empty.jsonl", 0, &empty_hash, &empty_hash, true, &empty_cols),
            "items": table_entry("data/items.jsonl", 2, &items_hash, &items_hash, true, &items_cols),
            "kv": table_entry("data/kv.jsonl", 1, &kv_hash, &kv_hash, false, &kv_cols),
            "large": table_entry("data/large.jsonl", 1, &large_hash, &large_hash, true, &large_cols),
        },
        "totals": { "tables": 4, "rows": 4, "bytes": 2 },
        "normalization": { "schema": "jawnql-import-typed/1", "normalizer": "sqlite-storage-class" },
    });
    fs::write(
        dir.join("manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap(),
    )
    .unwrap();
    (items_hash, manifest)
}

fn key_hex() -> String {
    "11".repeat(32)
}

fn json_line(out: &str) -> serde_json::Value {
    serde_json::from_str(out.trim()).expect("json output")
}

#[test]
fn canonical_row_line_matches_the_perl_importer_hash() {
    let columns = cols(&[
        ("big", "INTEGER", 0),
        ("blob", "BLOB", 0),
        ("id", "INTEGER", 1),
        ("name", "TEXT", 0),
        ("opt", "REAL", 0),
        ("price", "REAL", 0),
        ("qty", "INTEGER", 0),
    ]);
    let mut cells = BTreeMap::new();
    cells.insert("big".to_string(), Cell::Integer(9223372036854775807));
    cells.insert("blob".to_string(), Cell::Blob(vec![0x00, 0xff]));
    cells.insert("id".to_string(), Cell::Integer(1));
    cells.insert(
        "name".to_string(),
        Cell::Text("caf\u{e9} \u{2615}\nline2\t\"q\"\\/".to_string()),
    );
    cells.insert("opt".to_string(), Cell::Null);
    cells.insert("price".to_string(), Cell::Real(0.1));
    cells.insert("qty".to_string(), Cell::Integer(-7));
    let line = canonical_row_line(&columns, Some(1), &cells).unwrap();
    assert_eq!(
        line,
        "{\"rowid\":\"1\",\"values\":{\"big\":{\"t\":\"integer\",\"v\":\"9223372036854775807\"},\"blob\":{\"t\":\"blob\",\"v\":\"00ff\"},\"id\":{\"t\":\"integer\",\"v\":\"1\"},\"name\":{\"t\":\"text\",\"v\":\"caf\u{e9} \u{2615}\\nline2\\t\\\"q\\\"\\\\/\"},\"opt\":{\"t\":\"null\"},\"price\":{\"t\":\"real\",\"v\":\"0.10000000000000001\"},\"qty\":{\"t\":\"integer\",\"v\":\"-7\"}}}"
    );
    // The hash produced by Perl's JSON::PP canonical encode for this exact row.
    let hash = sha_hex(format!("{line}\n").as_bytes());
    assert_eq!(
        hash,
        "3031812b43257a358ee19183ddbd32969846baf0f17925881a7256a6fe72b00f"
    );
}

#[test]
fn f64_17g_formatting_matches_perl() {
    assert_eq!(format_f64_17g(0.0), "0");
    assert_eq!(format_f64_17g(-0.0), "0");
    assert_eq!(format_f64_17g(1.5), "1.5");
    assert_eq!(format_f64_17g(-0.25), "-0.25");
    assert_eq!(format_f64_17g(0.1), "0.10000000000000001");
    assert_eq!(format_f64_17g(1e-5), "1.0000000000000001e-05");
    assert_eq!(format_f64_17g(1e16), "10000000000000000");
    assert_eq!(format_f64_17g(1e17), "1e+17");
    // Non-finite values use the canonical lowercase spelling (job 00001367).
    assert_eq!(format_f64_17g(f64::INFINITY), "inf");
    assert_eq!(format_f64_17g(f64::NEG_INFINITY), "-inf");
    assert_eq!(format_f64_17g(f64::NAN), "nan");
}

#[test]
fn non_finite_real_bundle_rows_hash_with_the_canonical_lowercase_spelling() {
    // Job 00001367: the Perl importer spells a SQLite REAL Inf/-Inf/NaN as
    // `inf`/`-inf`/`nan`, so the manifest row hash matches the Rust canonical
    // row line and the import verifies.
    let columns = cols(&[("id", "INTEGER", 1), ("r", "REAL", 0)]);
    let mut cells = BTreeMap::new();
    cells.insert("id".to_string(), Cell::Integer(1));
    cells.insert("r".to_string(), Cell::Real(f64::INFINITY));
    let line = canonical_row_line(&columns, Some(1), &cells).unwrap();
    assert_eq!(
        line,
        "{\"rowid\":\"1\",\"values\":{\"id\":{\"t\":\"integer\",\"v\":\"1\"},\"r\":{\"t\":\"real\",\"v\":\"inf\"}}}"
    );

    let dir = temp_dir("nonfinite");
    let bundle = dir.join("bundle");
    let db = dir.join("house.jawnql");
    let data_dir = bundle.join("data");
    fs::create_dir_all(&data_dir).unwrap();
    let line1 = "{\"rowid\":\"1\",\"values\":{\"id\":{\"t\":\"integer\",\"v\":\"1\"},\"r\":{\"t\":\"real\",\"v\":\"inf\"}}}";
    let line2 = "{\"rowid\":\"2\",\"values\":{\"id\":{\"t\":\"integer\",\"v\":\"2\"},\"r\":{\"t\":\"real\",\"v\":\"-inf\"}}}";
    let line3 = "{\"rowid\":\"3\",\"values\":{\"id\":{\"t\":\"integer\",\"v\":\"3\"},\"r\":{\"t\":\"real\",\"v\":\"nan\"}}}";
    let body = format!("{line1}\n{line2}\n{line3}\n");
    fs::write(data_dir.join("reals.jsonl"), &body).unwrap();
    let reals_hash = sha_hex(body.as_bytes());
    let manifest = serde_json::json!({
        "schema": "jawnql-import-sqlite/1",
        "created_at": 1,
        "partial": 0,
        "objects": [],
        "schema_hash": "nonfinite0",
        "tables": {
            "reals": table_entry("data/reals.jsonl", 3, &reals_hash, &reals_hash, true, &columns),
        },
        "totals": { "tables": 1, "rows": 3, "bytes": 3 },
        "normalization": { "schema": "jawnql-import-typed/1", "normalizer": "sqlite-storage-class" },
    });
    fs::write(
        bundle.join("manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap(),
    )
    .unwrap();

    let key = key_hex();
    let outcome = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key.clone(),
        "--json".to_string(),
    ]);
    assert_eq!(outcome.code, 0, "stderr: {}", outcome.stderr);
    let report = json_line(&outcome.stdout);
    assert_eq!(report["ok"], true, "stdout: {}", outcome.stdout);

    let verify = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key,
        "--verify-only".to_string(),
        "--json".to_string(),
    ]);
    assert_eq!(verify.code, 0, "stderr: {}", verify.stderr);
    assert_eq!(json_line(&verify.stdout)["ok"], true);
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn import_round_trips_verifies_and_is_idempotent_by_verify_only() {
    let dir = temp_dir("roundtrip");
    let bundle = dir.join("bundle");
    let db = dir.join("house.jawnql");
    write_bundle(&bundle);
    let key = key_hex();

    let outcome = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key.clone(),
        "--json".to_string(),
    ]);
    assert_eq!(outcome.code, 0, "stderr: {}", outcome.stderr);
    let report = json_line(&outcome.stdout);
    assert_eq!(report["ok"], true);
    assert_eq!(report["mode"], "import");
    assert_eq!(report["tables"], 4);
    assert_eq!(report["rows"], 4);
    assert_eq!(report["schema_hash"], "abc123def456");
    assert_eq!(report["mismatches"].as_array().unwrap().len(), 0);
    assert!(db.exists(), "store file created");

    // The row store itself is the durable transaction store `jawnqld` opens:
    // one collection per table, one (collection, key) write per row. The
    // catalog lives on `Catalog` pages that transaction recovery skips.
    let store = Store::open(&db, &[0x11u8; 32]).expect("open store");
    let catalog: serde_json::Value =
        jawnql_cli::import::stored_catalog_for_test(&store).expect("catalog");
    assert_eq!(catalog["schema"], "jawnql-import-store/1");
    assert_eq!(catalog["bundle_schema"], "jawnql-import-sqlite/1");
    assert_eq!(catalog["tables"]["items"]["row_count"], 2);
    assert_eq!(catalog["tables"]["kv"]["rowid"], 0);
    assert_eq!(catalog["tables"]["large"]["row_count"], 1);
    assert!(catalog["tables"]["large"].get("pages").is_none());
    drop(store);

    let verify = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key.clone(),
        "--verify-only".to_string(),
        "--json".to_string(),
    ]);
    assert_eq!(verify.code, 0, "stderr: {}", verify.stderr);
    let vr = json_line(&verify.stdout);
    assert_eq!(vr["ok"], true);
    assert_eq!(vr["mode"], "verify");
    assert_eq!(vr["rows"], 4);

    // A second import refuses to overwrite the existing store.
    let again = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key,
        "--json".to_string(),
    ]);
    assert_eq!(again.code, 1);
    assert!(again.stderr.contains("already exists"), "stderr: {}", again.stderr);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn verify_reports_row_hash_and_count_tampering_by_table() {
    let dir = temp_dir("tamper");
    let bundle = dir.join("bundle");
    let db = dir.join("house.jawnql");
    let (items_hash, mut manifest) = write_bundle(&bundle);
    let key = key_hex();
    let imported = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key.clone(),
        "--json".to_string(),
    ]);
    assert_eq!(imported.code, 0, "stderr: {}", imported.stderr);

    // Tamper with the manifest's item row hash: read-back must notice.
    manifest["tables"]["items"]["row_hash"] =
        serde_json::Value::String("0".repeat(64));
    fs::write(
        bundle.join("manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap(),
    )
    .unwrap();
    let verify = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key.clone(),
        "--verify-only".to_string(),
        "--json".to_string(),
    ]);
    assert_eq!(verify.code, 1);
    let report = json_line(&verify.stdout);
    assert_eq!(report["ok"], false);
    let mismatches = report["mismatches"].as_array().unwrap();
    let text = mismatches
        .iter()
        .map(|m| m.as_str().unwrap_or(""))
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        text.contains("table items: read-back row_hash"),
        "mismatches: {text} (original hash {items_hash})"
    );

    // A tampered row count is reported too.
    manifest["tables"]["items"]["row_hash"] =
        serde_json::Value::String(items_hash);
    manifest["tables"]["items"]["row_count"] = serde_json::json!(3);
    fs::write(
        bundle.join("manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap(),
    )
    .unwrap();
    let verify = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key,
        "--verify-only".to_string(),
        "--json".to_string(),
    ]);
    assert_eq!(verify.code, 1);
    let report = json_line(&verify.stdout);
    let text = report["mismatches"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m.as_str().unwrap_or(""))
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        text.contains("table items: read-back row_count 2 != manifest 3"),
        "mismatches: {text}"
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn bad_bundle_and_missing_flags_fail_cleanly() {
    let dir = temp_dir("bad");
    let bundle = dir.join("bundle");
    let db = dir.join("house.jawnql");
    let key = key_hex();
    write_bundle(&bundle);

    // Missing --bundle or --db is a usage error (exit 2).
    let usage = run_import(&["--db".to_string(), db.display().to_string(), "--key-hex".to_string(), key.clone()]);
    assert_eq!(usage.code, 2);
    let no_key = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
    ]);
    assert_eq!(no_key.code, 2);

    // Wrong bundle schema is a clean import error (exit 1).
    let mut manifest: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(bundle.join("manifest.json")).unwrap()).unwrap();
    manifest["schema"] = serde_json::json!("something-else/9");
    fs::write(
        bundle.join("manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap(),
    )
    .unwrap();
    let bad = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key,
    ]);
    assert_eq!(bad.code, 1);
    assert!(bad.stderr.contains("unsupported bundle schema"), "stderr: {}", bad.stderr);
    assert!(!db.exists(), "no store left behind on a bad bundle");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn imported_store_opens_as_the_jawnqld_txn_store_and_serves_rows() {
    use jawnql_service::embedded::DurableHandler;
    use jawnql_service::ir_query::execute_ir_json;

    let dir = temp_dir("serve");
    let bundle = dir.join("bundle");
    let db = dir.join("house.jawnql");
    write_bundle(&bundle);
    let key = key_hex();

    let outcome = run_import(&[
        "--bundle".to_string(),
        bundle.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
        "--key-hex".to_string(),
        key,
        "--json".to_string(),
    ]);
    assert_eq!(outcome.code, 0, "stderr: {}", outcome.stderr);

    // Opening through DurableHandler is what `jawnqld --db ...` does: the
    // store must recover as a transaction store, not fail with TXN_CORRUPT.
    let handler = DurableHandler::open_default(&db, &[0x11u8; 32])
        .expect("jawnqld's durable handler opens the imported store");

    let plan = serde_json::json!({
        "plan": "scan",
        "table": "items",
        "columns": ["id", "name", "qty", "blob", "opt"],
    });
    let plan_bytes = serde_json::to_vec(&plan).unwrap();
    let mut scan = |table: &str| handler.ir_rows(table);
    let reply = execute_ir_json(&plan_bytes, &mut scan).expect("IR scan over imported rows");
    let parsed: serde_json::Value = serde_json::from_str(&reply).unwrap();
    let rows = parsed["rows"].as_array().expect("rows array");
    assert_eq!(rows.len(), 2, "two imported rows served: {reply}");
    assert_eq!(rows[0][0], serde_json::json!(1), "id: {reply}");
    assert_eq!(rows[0][1], serde_json::json!("caf\u{e9} \u{2615}\nline2\t\"q\"\\/"), "name: {reply}");
    assert_eq!(rows[0][2], serde_json::json!(-7), "qty: {reply}");
    assert_eq!(rows[1][0], serde_json::json!(2), "id: {reply}");
    assert_eq!(rows[1][2], serde_json::json!(0), "qty: {reply}");
    assert!(rows[0][4].is_null(), "null cell stays null: {reply}");

    // A WITHOUT ROWID table is keyed by `row-<digest>` and serves its cells.
    let plan = serde_json::json!({"plan": "scan", "table": "kv", "columns": ["k", "v"]});
    let plan_bytes = serde_json::to_vec(&plan).unwrap();
    let reply = execute_ir_json(&plan_bytes, &mut scan).expect("IR scan over kv");
    let parsed: serde_json::Value = serde_json::from_str(&reply).unwrap();
    let rows = parsed["rows"].as_array().expect("rows array");
    assert_eq!(rows.len(), 1, "one kv row served: {reply}");
    assert_eq!(rows[0][0], serde_json::json!("a"), "k: {reply}");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn cell_and_row_helpers_round_trip_typed_values() {
    let columns = cols(&[
        ("a", "INTEGER", 0),
        ("b", "REAL", 0),
        ("c", "TEXT", 0),
        ("d", "BLOB", 0),
        ("e", "TEXT", 0),
    ]);
    let mut cells = BTreeMap::new();
    cells.insert("a".to_string(), Cell::Integer(-42));
    cells.insert("b".to_string(), Cell::Real(-0.25));
    cells.insert("c".to_string(), Cell::Text("caf\u{e9}".to_string()));
    cells.insert("d".to_string(), Cell::Blob(vec![0xde, 0xad]));
    cells.insert("e".to_string(), Cell::Null);
    let row: Row = jawnql_cli::import::cells_to_row(&columns, &cells).unwrap();
    assert_eq!(row[0], Some(Value::Int(-42)));
    assert_eq!(row[1], Some(Value::Float(-0.25)));
    assert_eq!(row[2], Some(Value::Text("caf\u{e9}".to_string())));
    assert_eq!(row[3], Some(Value::Bytes(vec![0xde, 0xad])));
    assert_eq!(row[4], None);
    let back = jawnql_cli::import::row_to_cells(&columns, &row).unwrap();
    assert_eq!(back, cells);
}
