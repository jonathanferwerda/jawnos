//! Run the slice 2 write-throughput and power-budget measurement and print
//! the `jawnql-bench/1` JSON fragment on stdout (the gate results go to
//! stderr; a failed budget exits 1).
//!
//! Tuning: `JAWNQL_SLICE2_COMMITS` (default 400), `JAWNQL_SLICE2_BATCH`
//! (16), `JAWNQL_SLICE2_VALUE_BYTES` (64), `JAWNQL_SLICE2_IDLE_MS` (200).

use std::time::Duration;

use jawnql_bench::slice2::{check_slice2_budgets, run_slice2, Slice2Budgets};

fn env_usize(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(default)
}

fn main() {
    let commits = env_usize("JAWNQL_SLICE2_COMMITS", 400);
    let batch = env_usize("JAWNQL_SLICE2_BATCH", 16);
    let value_bytes = env_usize("JAWNQL_SLICE2_VALUE_BYTES", 64);
    let idle_ms = env_usize("JAWNQL_SLICE2_IDLE_MS", 200);

    let report = match run_slice2(
        commits,
        batch,
        value_bytes,
        Duration::from_millis(idle_ms as u64),
    ) {
        Ok(report) => report,
        Err(e) => {
            eprintln!("jawnql-bench slice2: {e}");
            std::process::exit(1);
        }
    };

    let checks = check_slice2_budgets(&report, &Slice2Budgets::default());
    println!("{}", report.to_json());
    let mut ok = true;
    for c in &checks {
        eprintln!(
            "{}: {} - {}",
            if c.pass { "pass" } else { "fail" },
            c.name,
            c.detail
        );
        ok &= c.pass;
    }
    if !ok {
        std::process::exit(1);
    }
}
