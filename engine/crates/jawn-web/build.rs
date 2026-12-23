//! Link the system SpiderMonkey when `--features spidermonkey` is on.
//!
//! The default `jawn-web` build has no build-script work and no C/C++
//! dependency. With the feature on, `MOZJS_INCLUDE_DIR` must hold `jsapi.h`
//! and `MOZJS_LIB_DIR` must hold `libmozjs-128.so` (Debian: libmozjs-128-dev
//! and libmozjs-128-0). `MOZJS_LIB_NAME` overrides the link name (default
//! `mozjs-128`). The shim `c/spidermonkey_shim.cpp` is compiled with `c++` and
//! archived with `ar`; there is deliberately no crate and no download.

use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn main() {
    if env::var_os("CARGO_FEATURE_SPIDERMONKEY").is_none() {
        return;
    }

    println!("cargo:rerun-if-changed=c/spidermonkey_shim.cpp");
    println!("cargo:rerun-if-env-changed=MOZJS_INCLUDE_DIR");
    println!("cargo:rerun-if-env-changed=MOZJS_LIB_DIR");
    println!("cargo:rerun-if-env-changed=MOZJS_LIB_NAME");
    println!("cargo:rerun-if-env-changed=CXX");
    println!("cargo:rerun-if-env-changed=AR");

    let include = env_path(
        "MOZJS_INCLUDE_DIR",
        "the directory holding jsapi.h (Debian: /usr/include/x86_64-linux-gnu/mozjs-128)",
    );
    let lib_dir = env_path(
        "MOZJS_LIB_DIR",
        "the directory holding libmozjs-128.so (Debian: /usr/lib/x86_64-linux-gnu)",
    );
    let lib_name = env::var("MOZJS_LIB_NAME").unwrap_or_else(|_| "mozjs-128".to_string());

    if !include.join("jsapi.h").is_file() {
        fail(&format!(
            "{} has no jsapi.h: point MOZJS_INCLUDE_DIR at the SpiderMonkey include \
             directory (Debian: libmozjs-128-dev)",
            include.display()
        ));
    }
    if !has_library(&lib_dir, &lib_name) {
        fail(&format!(
            "{} has no lib{lib_name}.so: point MOZJS_LIB_DIR at the SpiderMonkey \
             library directory (Debian: libmozjs-128-0)",
            lib_dir.display()
        ));
    }

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR is set by cargo"));
    let object = out_dir.join("spidermonkey_shim.o");
    let archive = out_dir.join("libjw_mozjs_shim.a");
    let cxx = env::var("CXX").unwrap_or_else(|_| "c++".to_string());
    run(
        &cxx,
        &[
            "-std=c++17",
            "-fPIC",
            "-O2",
            "-isystem",
            include.to_str().unwrap_or(""),
            "-c",
            "c/spidermonkey_shim.cpp",
            "-o",
            object.to_str().unwrap_or(""),
        ],
        "compile c/spidermonkey_shim.cpp",
    );

    let ar = env::var("AR").unwrap_or_else(|_| "ar".to_string());
    run(
        &ar,
        &[
            "crs",
            archive.to_str().unwrap_or(""),
            object.to_str().unwrap_or(""),
        ],
        "archive libjw_mozjs_shim.a",
    );

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=jw_mozjs_shim");
    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    println!("cargo:rustc-link-lib=dylib={lib_name}");
    println!("cargo:rustc-link-lib=dylib=stdc++");
}

fn env_path(name: &str, hint: &str) -> PathBuf {
    match env::var_os(name) {
        Some(value) if !value.is_empty() => PathBuf::from(value),
        _ => fail(&format!("{name} is unset: point it at {hint}")),
    }
}

fn run(program: &str, args: &[&str], what: &str) {
    let status = match Command::new(program).args(args).status() {
        Ok(status) => status,
        Err(error) => fail(&format!("failed to run {program} to {what}: {error}")),
    };
    if !status.success() {
        fail(&format!("{program} failed to {what} (exit {status})"));
    }
}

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

fn fail(message: &str) -> ! {
    eprintln!("{message}");
    std::process::exit(1)
}
