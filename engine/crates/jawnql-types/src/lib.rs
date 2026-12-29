//! jawnql-types: the shared value and type vocabulary for the jawnql sealed engine.
//!
//! Slice 0d is the modular-workspace skeleton (docs/jawnql.md decision 16 and the
//! "Modular workspace and build" section). Later slices fill in the canonical JDoc
//! value model, catalog/table identifiers and the typed logical query IR here.
//! Keeping those types in one dependency-free crate lets the codec, page, storage,
//! transaction and query crates share them without depending on one another.

/// Package/crate name, used by the per-crate smoke test and by `build_jawnql.pl -p`.
pub const CRATE_NAME: &str = "jawnql-types";

/// Crate version, taken from the package manifest so it cannot drift.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-types");
        assert!(!VERSION.is_empty());
    }
}
