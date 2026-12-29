//! jawnql-exec: the query executor for the typed logical IR.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decisions 16 and 23).
//! CRUD, joins, aggregates, JDoc/FTS/vector/jawncode operators land with the
//! query and breadth slices; this crate fixes the execution boundary and a
//! green smoke test. It depends only on the shared [`jawnql_types`] vocabulary,
//! so an executor-only change does not rebuild storage or the parser.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-exec";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-exec");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
