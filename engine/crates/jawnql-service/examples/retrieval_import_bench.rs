//! Measure the packed `retrieval_index` import on a generated JSONL corpus:
//! `retrieval_import_bench PATH.jsonl [DB_PATH]` (job 00001113).
//!
//! Reads the rows the importer wrote (`retrieval_index.jsonl`), imports them
//! in one `retrieval_import_lines` call into a fresh encrypted database
//! (packed rows per durable page), checkpoints, then reports rows, pages,
//! import wall time, database bytes, open (reopen) wall time, first-use
//! index load wall time and reopened rows as one JSON line on stdout. Exits 1 on any error.

use std::fs;
use std::path::Path;
use std::time::Instant;

use jawnql_service::embedded::DurableHandler;
use jawnql_txn::durable::DurableOptions;

fn main() {
    let mut args = std::env::args().skip(1);
    let corpus = match args.next() {
        Some(path) => path,
        None => {
            eprintln!("usage: retrieval_import_bench PATH.jsonl [DB_PATH]");
            std::process::exit(2);
        }
    };
    let db = args
        .next()
        .unwrap_or_else(|| "/tmp/jawnql-retrieval-import-bench.jdb".to_string());
    let _ = fs::remove_file(&db);
    let text = fs::read_to_string(&corpus).expect("read retrieval jsonl");
    let lines: Vec<String> = text
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(str::to_string)
        .collect();
    let rows = lines.len();
    let key = [7u8; 32];
    let started = Instant::now();
    let report = {
        let mut handler =
            DurableHandler::open(Path::new(&db), &key, DurableOptions::default())
                .expect("open fresh database");
        let report = handler.retrieval_import_lines(&lines).expect("import rows");
        handler.checkpoint().expect("checkpoint");
        report
    };
    let import_ms = started.elapsed().as_secs_f64() * 1000.0;
    let db_bytes = fs::metadata(&db).map(|m| m.len()).unwrap_or(0);
    let reopened_at = Instant::now();
    let mut handler = DurableHandler::open_default(Path::new(&db), &key).expect("reopen database");
    let reopen_ms = reopened_at.elapsed().as_secs_f64() * 1000.0;
    let reopen_cache_misses = handler.cache_stats().misses;
    let loaded_after_open = handler.retrieval_loaded();
    let first_use_at = Instant::now();
    let reopened_rows = handler.retrieval_index().len();
    let first_use_ms = first_use_at.elapsed().as_secs_f64() * 1000.0;
    let first_use_cache_misses = handler.cache_stats().misses - reopen_cache_misses;
    let rows_per_s = if import_ms > 0.0 {
        (rows as f64) / (import_ms / 1000.0)
    } else {
        0.0
    };
    println!(
        "{{\"rows\":{rows},\"imported\":{},\"pages\":{},\"last_commit\":{},\"import_ms\":{:.1},\"rows_per_s\":{:.0},\"db_bytes\":{db_bytes},\"reopen_ms\":{:.1},\"reopen_cache_misses\":{reopen_cache_misses},\"loaded_after_open\":{loaded_after_open},\"first_use_ms\":{:.1},\"first_use_cache_misses\":{first_use_cache_misses},\"reopened_rows\":{reopened_rows}}}",
        report.imported, report.pages, report.last_commit, import_ms, rows_per_s, reopen_ms, first_use_ms
    );
    if reopened_rows != rows {
        eprintln!("reopened rows {reopened_rows} != imported rows {rows}");
        std::process::exit(1);
    }
}
