//! Run the slice 6b DOCUMENT/JDoc benchmark and print the `jawnql-bench/1`
//! JSON document on stdout (hard checks go to stderr; a failed check exits 1).
//!
//! Tuning: `JAWNQL_SLICE6B_DOCS` (default 64), `JAWNQL_SLICE6B_PAYLOAD`
//! (overflow payload bytes per document, default 4096).

use jawnql_bench::slice6b::{check_slice6b, run_slice6b};

fn env_usize(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(default)
}

fn main() {
    let documents = env_usize("JAWNQL_SLICE6B_DOCS", 64);
    let payload = env_usize("JAWNQL_SLICE6B_PAYLOAD", 4096);
    let report = match run_slice6b(documents, payload) {
        Ok(report) => report,
        Err(error) => {
            eprintln!("jawnql-bench slice6b: {error}");
            std::process::exit(1);
        }
    };
    let failures = check_slice6b(&report);
    println!("{}", report.to_json());
    if failures.is_empty() {
        eprintln!("jawnql-bench slice6b: ok");
    } else {
        for failure in &failures {
            eprintln!("jawnql-bench slice6b: FAIL {failure}");
        }
        std::process::exit(1);
    }
}
