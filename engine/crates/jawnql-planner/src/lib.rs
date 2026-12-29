//! jawnql-planner: catalog, DDL, index selection and the typed logical plan.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decisions 16 and 23).
//! The planner works on the typed query IR shared with the SQL front-end; the
//! real implementation lands with the query-core slice. This crate fixes the
//! boundary and a green smoke test, depending only on [`jawnql_types`].

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-planner";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-planner");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
