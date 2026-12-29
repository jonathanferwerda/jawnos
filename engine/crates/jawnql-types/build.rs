//! Stamp the jawnql crates with the repository's `VERSION` so a staged
//! `jawnql` binary reports the house version number (the same one its `.update`
//! sidecar carries) rather than the Cargo crate version.
//!
//! `scripts/build_jawnql.pl` stages the release artifact under `perl/jawnql/`
//! and writes the sidecar; the value the binary prints comes from
//! `jawnql_types::BUILD_VERSION`, which this script emits as `JAWNQL_VERSION`.
//! Only the repository `VERSION` (three levels above the crate) is read: a
//! machine without it falls back to the crate version, the same way the audio
//! and video engines treat `JAWNOS_ENGINE_VERSION`.

fn emit_build_version() {
    let manifest = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let Some(root) = manifest
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
    else {
        return;
    };
    let path = root.join("VERSION");
    println!("cargo:rerun-if-changed={}", path.display());
    if let Ok(text) = std::fs::read_to_string(&path) {
        let version = text.trim();
        if !version.is_empty() {
            println!("cargo:rustc-env=JAWNQL_VERSION={version}");
        }
    }
}

fn main() {
    emit_build_version();
}
