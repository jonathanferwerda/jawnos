//! jawnql-wal: the encrypted redo write-ahead log and crash recovery primitives.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). Framed
//! redo records, fdatasync group commit and recovery land with the storage and
//! concurrency slices; this crate fixes the narrow WAL boundary and a green
//! smoke test. It depends only on the shared [`jawnql_types`] vocabulary, not
//! on page/crypto/query crates.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-wal";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-wal");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
