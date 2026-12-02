#![cfg(not(windows))]
//! `remote-agent --selftest --frames 1` on the real binary: the pure §9/§10.4
//! checks must pass and the capture half must be skipped on this host.
//!
//! `CARGO_BIN_EXE_remote-agent` is set by Cargo for integration tests; if it is
//! absent (an unusual runner) fall back to `cargo run` at the same crate.

use std::process::{Command, Output};

fn selftest_output() -> Output {
    if let Some(binary) = option_env!("CARGO_BIN_EXE_remote-agent") {
        Command::new(binary)
            .args(["--selftest", "--frames", "1"])
            .output()
            .expect("run remote-agent --selftest")
    } else {
        let manifest = concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml");
        Command::new("cargo")
            .args([
                "run",
                "--quiet",
                "--manifest-path",
                manifest,
                "--",
                "--selftest",
                "--frames",
                "1",
            ])
            .output()
            .expect("run cargo run --selftest")
    }
}

#[test]
fn selftest_passes_the_pure_vectors() {
    let output = selftest_output();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "status {:?}\nstdout:\n{stdout}\nstderr:\n{stderr}",
        output.status
    );

    for line in [
        "ok frame-header",
        "ok input-batch",
        "ok chunk-json",
        "ok chunk-picture",
        "capture skipped: needs a Windows host",
        "selftest: 4 checks ok",
    ] {
        assert!(stdout.contains(line), "missing {line:?} in:\n{stdout}");
    }

    for vector in [
        "44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00",
        "4A 52 43 31 00 07 00 00 00 00 00 01 00",
        "4A 52 43 31 01 08 00 00 00 00 00 02 00",
    ] {
        assert!(stdout.contains(vector), "missing {vector:?} in:\n{stdout}");
    }
}
