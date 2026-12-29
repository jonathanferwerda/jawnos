//! jawnql-fts: full-text (BM25) and quantized vector/search operators.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! FTS/vector indexes land in slice 5; this crate fixes the search boundary,
//! the `fts`/`vector`/`fixtures` feature flags and a green smoke test. Depending
//! only on [`jawnql_types`] means an FTS-only change rebuilds this crate (and
//! its reverse dependents) without rebuilding storage or the query core.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-fts";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-fts");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
