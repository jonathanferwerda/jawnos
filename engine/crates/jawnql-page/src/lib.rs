//! jawnql-page: the fixed-block page boundary (8 KiB pages, headers, offsets).
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). Page
//! encoding, checksums and off-page value framing land with the storage slice;
//! this crate establishes the boundary and a green smoke test. It shares the
//! [`jawnql_types`] vocabulary but stays independent of WAL, crypto and query
//! crates so a page-layout edit rebuilds only this crate and its dependents.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-page";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-page");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
