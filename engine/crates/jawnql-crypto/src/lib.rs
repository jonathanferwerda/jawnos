//! jawnql-crypto: the encryption and key-isolation boundary.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The real
//! AEAD/AAD, DEK/K_house wrap and rekey implementation lands with the storage
//! slice; this crate only fixes the narrow boundary and an always-green smoke
//! test. It depends on the shared [`jawnql_types`] vocabulary and not on the
//! storage/query crates, so a crypto-only change never rebuilds planner/exec.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-crypto";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-crypto");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
