//! Slice 11 retrieval benchmark: load a `retrieval_index` JSONL fixture into
//! the native `RetrievalStore` (`jawnql_fts::RetrievalIndex`) and measure the
//! text-query latency and process memory of the service's retrieval search.
//!
//! Usage:
//!   cargo run --release -p jawnql-service --example retrieval_bench -- \
//!       PATH/retrieval_index.jsonl [limit=10] [passes=3]
//!
//! Ten representative queries cover the memory, code and semantic surfaces;
//! each runs `passes` times with the first pass discarded, and the remaining
//! samples give p50/p95 overall and for each `index` filter. Memory is the
//! process VmHWM/VmRSS after the load (store, index, vectors and text).
//!
//! Text queries only: no dense query vector is sent (the local embedder
//! credential is unset on this host), so the vector modality is not exercised.

use std::env;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::time::Instant;

use jawnql_service::retrieval::{RetrievalSearchRequest, RetrievalStore};

const QUERIES: &[&str] = &[
    "appointment",
    "note test",
    "throat clearing",
    "audio engine",
    "android app audio",
    "error string",
    "stop coding",
    "approve action",
    "box office decline",
    "retrieval search",
];

const INDEXES: &[&str] = &["memory", "code", "semantic"];

fn status_kb(field: &str) -> u64 {
    let text = std::fs::read_to_string("/proc/self/status").unwrap_or_default();
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix(field) {
            if let Some(rest) = rest.strip_prefix(':') {
                if let Some(first) = rest.split_whitespace().next() {
                    return first.parse().unwrap_or(0);
                }
            }
        }
    }
    0
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn measure(
    store: &RetrievalStore,
    queries: &[&str],
    index: Option<&str>,
    limit: u32,
    passes: usize,
) -> (usize, usize, f64, f64, usize) {
    let mut samples = Vec::new();
    let mut ok = 0usize;
    let mut errors = 0usize;
    let mut hits = 0usize;
    for q in queries {
        for pass in 0..passes {
            let mut req = RetrievalSearchRequest::new(*q);
            req.limit = limit;
            if let Some(name) = index {
                req.index = Some(name.to_string());
            }
            let start = Instant::now();
            let res = store.search(&req);
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            match res {
                Ok(items) => {
                    if pass > 0 {
                        ok += 1;
                        samples.push(ms);
                        hits += items.len();
                    }
                }
                Err(_) => errors += 1,
            }
        }
    }
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    (
        ok,
        errors,
        percentile(&samples, 0.5),
        percentile(&samples, 0.95),
        hits,
    )
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let path = args.get(1).cloned().unwrap_or_else(|| {
        eprintln!("usage: retrieval_bench JSONL [limit=10] [passes=3]");
        std::process::exit(2);
    });
    let limit: u32 = args.get(2).and_then(|v| v.parse().ok()).unwrap_or(10);
    let passes: usize = args.get(3).and_then(|v| v.parse().ok()).unwrap_or(3);
    let file = File::open(&path).expect("open retrieval JSONL");
    let reader = BufReader::new(file);
    let mut store = RetrievalStore::new();
    let mut docs = 0usize;
    let start = Instant::now();
    for line in reader.lines() {
        let line = line.expect("read line");
        if line.trim().is_empty() {
            continue;
        }
        store.upsert_json_line(&line).expect("upsert retrieval row");
        docs += 1;
    }
    let load_ms = start.elapsed().as_secs_f64() * 1000.0;
    let hwm_mb = status_kb("VmHWM") as f64 / 1024.0;
    let rss_mb = status_kb("VmRSS") as f64 / 1024.0;
    println!("docs={docs} load_ms={load_ms:.1} vmhwm_mb={hwm_mb:.1} vmrss_mb={rss_mb:.1}");
    let (ok, errors, p50, p95, hits) = measure(&store, QUERIES, None, limit, passes);
    println!(
        "overall: queries={} passes={passes} scored={ok} errors={errors} hits={hits} p50_ms={p50:.3} p95_ms={p95:.3}",
        QUERIES.len()
    );
    for index in INDEXES {
        let (iok, ierr, ip50, ip95, ihits) = measure(&store, QUERIES, Some(index), limit, passes);
        println!(
            "index={index}: scored={iok} errors={ierr} hits={ihits} p50_ms={ip50:.3} p95_ms={ip95:.3}"
        );
    }
}
