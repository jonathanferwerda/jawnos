//! `jawnql bench` — the slice 3 scorecard measurement command
//! (docs/jawnql.md decision 19, docs/jawnql-scorecard.md "How it runs").
//!
//! `scripts/jawnql_scorecard.pl --compare-sqlite` invokes
//! `<jawnql-bin> bench --db PATH --queries FILE --profile NAME --repeat N
//! --writes N --json` and expects the `jawnql-bench/1` JSON document. The
//! measurement itself lives in the `jawnql-bench` crate
//! ([`jawnql_bench::bench`]); this file only parses the command line and
//! prints the document (or a short human summary without `--json`).

use std::path::PathBuf;

use jawnql_bench::bench::{run_bench, summary_line, BenchOptions};

use crate::cli_args::{parse, Parsed};
use crate::store::Outcome;

pub const USAGE: &str = "\
  jawnql bench --db PATH --queries FILE --profile NAME [--repeat N] [--writes N]
               [--rows] [--json]
      measure the fixture queries on a SQLite copy through the engine
      query path and print the jawnql-bench/1 JSON document (--json);
      --rows adds the executed result rows (result_rows) to each ok query
";

const VALUE_FLAGS: &[&str] = &["db", "queries", "profile", "repeat", "writes"];
const SWITCH_FLAGS: &[&str] = &["json", "rows", "help"];

fn ok(stdout: String) -> Outcome {
    Outcome { code: 0, stdout, stderr: String::new() }
}

fn fail(message: impl Into<String>) -> Outcome {
    Outcome { code: 1, stdout: String::new(), stderr: format!("jawnql: {}\n", message.into()) }
}

fn usage(message: impl Into<String>) -> Outcome {
    Outcome { code: 2, stdout: String::new(), stderr: format!("jawnql: {}\n\n{USAGE}", message.into()) }
}

fn nonnegative(parsed: &Parsed, name: &str, default: usize) -> Result<usize, String> {
    match parsed.flag(name) {
        None => Ok(default),
        Some(raw) => raw
            .trim()
            .parse::<usize>()
            .map_err(|_| format!("--{name} must be a non-negative integer (got '{raw}')")),
    }
}

pub fn dispatch(args: &[String]) -> Outcome {
    let parsed = match parse(args, VALUE_FLAGS, SWITCH_FLAGS) {
        Ok(parsed) => parsed,
        Err(error) => return usage(error),
    };
    if parsed.switch("help") {
        return ok(USAGE.to_string());
    }
    if let Some(extra) = parsed.positional.first() {
        return usage(format!("unexpected argument '{extra}'"));
    }
    let db = match parsed.require_flag("db") {
        Ok(value) => PathBuf::from(value),
        Err(error) => return usage(error),
    };
    let queries = match parsed.require_flag("queries") {
        Ok(value) => PathBuf::from(value),
        Err(error) => return usage(error),
    };
    let repeat = match nonnegative(&parsed, "repeat", 25) {
        Ok(value) => value,
        Err(error) => return usage(error),
    };
    let writes = match nonnegative(&parsed, "writes", 500) {
        Ok(value) => value,
        Err(error) => return usage(error),
    };
    let options = BenchOptions {
        db,
        queries,
        profile: parsed.flag("profile").map(|s| s.to_string()),
        repeat,
        writes,
        export_rows: parsed.switch("rows"),
    };
    match run_bench(&options) {
        Ok(document) => {
            if parsed.switch("json") {
                ok(format!("{document}\n"))
            } else {
                ok(format!("{}\n", summary_line(&document)))
            }
        }
        Err(error) => fail(format!("bench: {error}")),
    }
}
