//! jawnql-bench: the recurring benchmark/scorecard harness and the fixed
//! speed, power and storage budgets.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decisions 16 and 19).
//! The cross-engine SQLite-vs-jawnql scorecard is driven by
//! `scripts/jawnql_scorecard.pl` (slice 0); this Rust crate is the in-engine
//! benchmark target later slices populate. It fixes the boundary, a green
//! smoke test and the slice 2 write-throughput/power-budget measurements
//! ([`slice2`]).

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-bench";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Slice 2 (concurrent writers, decisions 9 and 17) write-throughput and
/// power-budget measurements over the group-commit path.
pub mod slice2;

/// Slice 6b (native DOCUMENT type, decision 22) benchmark cell: canonical
/// JDoc encode/decode, docstore overflow/path index and B+tree.
pub mod slice6b;

/// Minimal read-only SQLite table-file reader used by the slice 3 `jawnql
/// bench` command to load a database copy into the executor.
pub mod sqlite;

/// The slice 3 `jawnql bench` measurement engine (jawnql-bench/1 document).
pub mod bench;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-bench");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
