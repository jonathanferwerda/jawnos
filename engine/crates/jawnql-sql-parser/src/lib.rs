//! jawnql-sql-parser: the corpus-driven SQLite-dialect SQL front-end.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decisions 16 and 23).
//! The parser lowers the extracted dialect corpus to the same typed logical
//! query IR the native CRUD/typed API uses; the real parser lands with the
//! query/SQL-breadth slices. This crate fixes the boundary and a green smoke
//! test, depending only on the shared [`jawnql_types`] vocabulary.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-sql-parser";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-sql-parser");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
