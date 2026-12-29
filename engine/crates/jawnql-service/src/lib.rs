//! jawnql-service: the `jawnqld` local service, client authentication, key
//! isolation and foreground phone operation.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! daemon, local client auth and key isolation land in slice 6; this crate
//! fixes the service boundary, the `service` feature flag and a green smoke
//! test. Depending only on [`jawnql_types`] means a service-only change does
//! not rebuild the storage/query crates.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-service";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-service");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
