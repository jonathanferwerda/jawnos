//! jawnql-txn: concurrency control — MVCC snapshots, conflict detection and
//! serializable option.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! transaction/conflict/group-commit implementation lands in slice 2; this
//! crate fixes the boundary and a green smoke test. It depends on the shared
//! [`jawnql_types`] vocabulary and stays independent of planner/exec/fts.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-txn";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-txn");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
