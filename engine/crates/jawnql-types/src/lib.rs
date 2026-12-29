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

/// The engine build's version number: the repository `VERSION` at build time
/// (the same number the staged binary's `.update` sidecar carries), falling
/// back to the crate version when no `VERSION` file was present. Emitted by
/// `build.rs`; `scripts/build_jawnql.pl` stages artifacts under `perl/jawnql/`.
pub const BUILD_VERSION: &str = match option_env!("JAWNQL_VERSION") {
    Some(version) => version,
    None => env!("CARGO_PKG_VERSION"),
};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-types");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn build_version_carries_the_repository_version() {
        assert!(!BUILD_VERSION.is_empty());
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        if let Ok(text) = std::fs::read_to_string(root.join("VERSION")) {
            assert_eq!(BUILD_VERSION, text.trim());
        }
    }
}
