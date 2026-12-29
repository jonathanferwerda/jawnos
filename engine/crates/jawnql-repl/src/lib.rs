//! jawnql-repl: replication and offline leaves — change feed, outbox, the
//! +/-1 month offline window and last-writer-wins merge.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decision 16). The
//! replication implementation lands in slice 7; this crate fixes the boundary
//! and a green smoke test. It depends only on the shared [`jawnql_types`]
//! vocabulary. (`repl` here means replication, not an interactive REPL.)

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-repl";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-repl");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}
