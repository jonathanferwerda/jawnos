//! jawnql-jawncode: native jawncode compiler, closed condition/schedule VM and
//! the capability registry/index (decision 24, slice 13).
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! compiler/golden-IR parity, closed VM and capability rows land in slice 13;
//! this crate fixes the boundary and a green smoke test so the workspace
//! already reserves the jawncode component. It depends only on the shared
//! [`jawnql_types`] vocabulary.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-jawncode";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-jawncode");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
