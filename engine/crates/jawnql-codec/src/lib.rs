//! jawnql-codec: encoding and compression boundary for jawnql pages and values.
//!
//! Slice 0d skeleton (docs/jawnql.md decision 16). The format spec lives in
//! `docs/jawnql-format.md` (owned by the slice-0 spec work), not in engine internals;
//! this crate only implements the codec registry that later storage/page slices use.
//! Depending on [`jawnql_types`] for the shared value vocabulary keeps the codec
//! independent of storage, crypto and query crates.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-codec";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-codec");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn depends_on_types_vocabulary() {
        // The codec shares the type vocabulary rather than redefining it.
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
        assert_eq!(CRATE_NAME, "jawnql-codec");
    }
}
