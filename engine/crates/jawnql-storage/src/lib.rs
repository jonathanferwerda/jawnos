//! jawnql-storage: the durable encrypted store composing page, WAL, codec and
//! crypto boundaries.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The real
//! storage core (encrypted 8 KiB pages, redo WAL, none/lz4/zstd codec registry,
//! superblocks/atomic commit, recovery, DEK/K_house wrap, backup/rekey) lands in
//! slice 1; it will add path dependencies on jawnql-page, jawnql-wal,
//! jawnql-codec and jawnql-crypto. For the skeleton only the shared
//! [`jawnql_types`] vocabulary is required, keeping the workspace star-shaped
//! and every crate independently testable.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-storage";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-storage");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
