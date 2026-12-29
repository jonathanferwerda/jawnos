//! jawnql-ffi: the C ABI and wire-protocol boundary for the Perl `DBD::JawnQL`
//! adapter and the desktop Python client.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). Wire/ABI
//! headers and the shared library are kept independent of engine internals;
//! the real ABI lands with the integration slice. This crate fixes the
//! boundary, the `ffi` feature flag and a green smoke test, depending only on
//! the shared [`jawnql_types`] vocabulary.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-ffi";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-ffi");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
