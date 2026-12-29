//! jawnql-cold: cold columnar storage for append-only collections (slice 8b).
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! columnar format and tiering land later; this crate fixes the boundary and a
//! green smoke test, depending only on the shared [`jawnql_types`] vocabulary.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-cold";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-cold");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
