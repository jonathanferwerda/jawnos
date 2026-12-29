//! jawnql-functions: built-in scalar/aggregate functions and compatibility
//! shims (JSON1, date/time, sqlite_master/pragma surfaces).
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! function library lands with the SQL-breadth slice; this crate fixes the
//! boundary and a green smoke test, depending only on [`jawnql_types`].

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-functions";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-functions");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
