//! jawnql-cli: the `jawnql` command-line tool for `check`, `compact`, `backup`,
//! `restore` and `rekey` administration.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! admin commands land with the storage/ops slices; this crate fixes the
//! boundary, the `cli` feature flag and a green smoke test. It depends only on
//! the shared [`jawnql_types`] vocabulary.

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-cli";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-cli");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
