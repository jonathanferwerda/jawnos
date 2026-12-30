//! jawnql-cli: the `jawnql` command-line tool for `check`, `compact`, `backup`,
//! `restore` and `rekey` administration.
//!
//! Slice 1 (docs/jawnql.md) implements the `store` subcommands over the
//! [`jawnql_storage`] core API. The crate keeps the slice 0d boundary, the
//! `cli` feature flag and the shared [`jawnql_types`] vocabulary, plus
//! `--version`, which prints the stamped repository `VERSION`
//! (`jawnql_types::BUILD_VERSION`) so a staged binary and its `.update` sidecar
//! report the same number.

pub mod bench;
pub mod cli_args;
pub mod import;
pub mod ops;
pub mod store;

pub use store::{Outcome, USAGE};

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-cli";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Entry point shared by the `jawnql` binary and tests: run one command line
/// and return the exit code with its stdout/stderr text.
pub fn run(args: &[String]) -> Outcome {
    if args.is_empty() {
        return Outcome { code: 2, stdout: String::new(), stderr: format!("jawnql: no command given\n\n{USAGE}") };
    }
    match args[0].as_str() {
        "-V" | "--version" | "version" => Outcome {
            code: 0,
            stdout: format!("jawnql {}\n", jawnql_types::BUILD_VERSION),
            stderr: String::new(),
        },
        "-h" | "--help" | "help" => Outcome {
            code: 0,
            stdout: format!("{USAGE}\n{}{}", ops::USAGE, bench::USAGE),
            stderr: String::new(),
        },
        "store" => store::dispatch(&args[1..]),
        "bench" => bench::dispatch(&args[1..]),
        "import-bundle" => import::dispatch(&args[1..]),
        "status" => ops::dispatch_status(&args[1..]),
        "doctor" => ops::dispatch_doctor(&args[1..], false),
        "verify" => ops::dispatch_doctor(&args[1..], true),
        "backup" => ops::dispatch_backup(&args[1..]),
        "restore" => ops::dispatch_restore(&args[1..]),
        other => Outcome {
            code: 2,
            stdout: String::new(),
            stderr: format!("jawnql: unknown command '{other}'\n\n{USAGE}"),
        },
    }
}

/// Print the outcome and return its exit code (used by main and tests).
pub fn main_entry(args: &[String]) -> i32 {
    let outcome = run(args);
    if !outcome.stdout.is_empty() {
        print!("{}", outcome.stdout);
    }
    if !outcome.stderr.is_empty() {
        eprint!("{}", outcome.stderr);
    }
    outcome.code
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-cli");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn help_names_all_store_subcommands() {
        let out = run(&["--help".to_string()]);
        assert_eq!(out.code, 0);
        for word in ["store check", "store compact", "store backup", "store restore", "store rekey"] {
            assert!(out.stdout.contains(word), "usage missing {word}");
        }
    }

    #[test]
    fn version_prints_the_stamped_build_version() {
        for flag in ["--version", "-V", "version"] {
            let out = run(&[flag.to_string()]);
            assert_eq!(out.code, 0, "{flag} exits 0");
            assert_eq!(out.stdout, format!("jawnql {}\n", jawnql_types::BUILD_VERSION));
            assert!(out.stderr.is_empty(), "{flag} writes no stderr");
        }
        assert!(!jawnql_types::BUILD_VERSION.is_empty());
        assert_eq!(jawnql_types::BUILD_VERSION.split('.').count(), 3);
    }

    #[test]
    fn unknown_top_level_command_is_usage_error() {
        let out = run(&["frobnicate".to_string()]);
        assert_eq!(out.code, 2);
        assert!(out.stderr.contains("unknown command"));
    }
}
