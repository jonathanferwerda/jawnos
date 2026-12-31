//! Link the prebuilt LiteRT C runtime when `--features vision` is on.
//!
//! The default engine has no build-script work and no C dependency. With the
//! feature on, `LITERT_LIB_DIR` must name the directory that holds
//! `libLiteRtRuntimeCApi.so` (the runtime from the `ai-edge-litert` 1.4.0
//! wheel); this script emits the search path and link name. There is
//! deliberately no download and no crate: docs/vision-engine.md.
//!
//! A missing variable or library is a loud, one-line failure. Falling through
//! to a build without the feature would stage a vision worker that cannot load
//! its models.

use std::env;
use std::path::{Path, PathBuf};

fn main() {
    emit_engine_version();

    // Off is the ordinary case: emit nothing, so the default build and the
    // offline suite are byte-for-byte what they were before this script.
    if env::var_os("CARGO_FEATURE_VISION").is_none() {
        return;
    }

    println!("cargo:rerun-if-env-changed=LITERT_LIB_DIR");

    let value = match env::var_os("LITERT_LIB_DIR") {
        Some(value) if !value.is_empty() => PathBuf::from(value),
        _ => fail(
            "LITERT_LIB_DIR is unset: point it at the directory holding \
             libLiteRtRuntimeCApi.so (docs/vision-engine.md)",
        ),
    };

    if !has_library(&value, "LiteRtRuntimeCApi") {
        fail(&format!(
            "{} has no libLiteRtRuntimeCApi.so: point LITERT_LIB_DIR at the \
             directory holding the LiteRT C runtime shared library (docs/vision-engine.md)",
            value.display()
        ));
    }

    println!("cargo:rustc-link-search=native={}", value.display());
    println!("cargo:rustc-link-lib=dylib=LiteRtRuntimeCApi");

    // The video supervisor stages the shared library beside the binary, so the
    // pair moves together without a caller's LD_LIBRARY_PATH.
    let target = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if target == "linux" || target == "android" {
        println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN");
    } else if target == "macos" || target == "ios" {
        println!("cargo:rustc-link-arg=-Wl,-rpath,@loader_path");
    }
}

/// Stamp the engine with the repository's `VERSION` so `--version` reports the
/// house version number (the same one the web host's update manifest carries)
/// rather than the Cargo crate version.
fn emit_engine_version() {
    // Read the manifest dir at script run time, not with a compile-time env!
    // of CARGO_MANIFEST_DIR: a shared CARGO_TARGET_DIR can reuse this
    // build-script binary from another checkout, whose embedded path may no
    // longer exist.
    let manifest = match env::var("CARGO_MANIFEST_DIR") {
        Ok(path) if !path.is_empty() => PathBuf::from(path),
        _ => return,
    };
    let version_path = manifest
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
        .map(|p| p.join("VERSION"));
    let Some(path) = version_path else { return };
    println!("cargo:rerun-if-changed={}", path.display());
    if let Ok(text) = std::fs::read_to_string(&path) {
        let version = text.trim();
        if !version.is_empty() {
            println!("cargo:rustc-env=JAWNOS_ENGINE_VERSION={version}");
        }
    }
}

/// `lib<name>.so`, a versioned `lib<name>.so.N`, or a dylib.
fn has_library(dir: &Path, name: &str) -> bool {
    let lib = format!("lib{name}");
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(_) => return false,
    };
    entries.flatten().any(|entry| {
        let file = entry.file_name();
        let file = file.to_string_lossy();
        file == format!("{lib}.so")
            || file.starts_with(&format!("{lib}.so."))
            || file == format!("{lib}.dylib")
    })
}

/// A build-script failure that reads as one actionable line rather than a
/// panic and a backtrace.
fn fail(message: &str) -> ! {
    eprintln!("{message}");
    std::process::exit(1)
}
