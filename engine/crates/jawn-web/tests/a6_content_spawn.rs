//! A6.1 headless content-process spawn/IPC lifecycle integration test.
//!
//! Spawns the real `jawn-web --content-process --ipc-stdio` guest binary with a
//! permissive, non-namespaced test profile (no `--unshare-*`, `--no-new-privs`,
//! `--no-network` or resource-limit flags), so it runs unprivileged in the gate.
//! Drives the host `SpawnedContentProcess` API through the hello/ready handshake,
//! host->guest ping / guest->host pong, clean shutdown and exit, then an abrupt
//! child kill (the crash/EOF signal `ProcessHost::check_child` records) followed
//! by a fresh respawn. The privileged namespace/seccomp/pivot-root enforcement
//! itself is covered by the in-crate forked-child test and t/2209; this target
//! proves the real OS process + stdio IPC + supervisor lifecycle headlessly.
//!
//! The live windowed host bin can be feature-gated, so the guest binary is
//! located at runtime (`CARGO_BIN_EXE_*`, then the profile directory next to the
//! test executable); when no content-process bin is built for this target the
//! test skips cleanly instead of failing the default `cargo test` gate.

use std::time::Duration;

use jawn_web::{
    CONTENT_PROCESS_FLAG, ProcessLaunch, SandboxIsolation, SandboxLimits, SandboxProfile, SiteKey,
    SpawnedContentProcess,
};

const ORIGIN: &str = "https://a6-spawn.test";
const PROFILE: &str = "a6-spawn";
const SANDBOX_NAME: &str = "a6-test-permissive";

/// Locate the built jawn-web host/guest binary. Cargo sets
/// `CARGO_BIN_EXE_<bin>` for integration tests in a full `cargo test`; under a
/// filtered `--test` run or a feature-gated bin it may be absent, so also fall
/// back to the profile directory beside the test executable. Returns `None`
/// (the test skips) when no content-process bin was built for this target.
fn content_process_bin() -> Option<String> {
    for var in ["CARGO_BIN_EXE_jawn_web", "CARGO_BIN_EXE_jawn-web"] {
        if let Ok(path) = std::env::var(var) {
            if !path.is_empty() && std::path::Path::new(&path).exists() {
                return Some(path);
            }
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(deps_dir) = exe.parent() {
            if let Some(profile_dir) = deps_dir.parent() {
                for name in ["jawn_web", "jawn-web"] {
                    let candidate = profile_dir.join(name);
                    if candidate.exists() {
                        return Some(candidate.to_string_lossy().into_owned());
                    }
                }
            }
        }
    }
    None
}

/// A content-process profile that requests no OS isolation: user/pid/mount
/// namespaces, no_new_privs, netns and rlimits are all off/unlimited, so the
/// guest-side `enforce_sandbox_in_process` is an early `Ok` in an unprivileged
/// container. The untrusted production profile (full isolation) is exercised by
/// the live/device slices, not this headless lifecycle test.
fn permissive_sandbox() -> SandboxProfile {
    SandboxProfile {
        name: SANDBOX_NAME.to_string(),
        filesystem_read_roots: Vec::new(),
        filesystem_write_roots: Vec::new(),
        network: true,
        devices: Vec::new(),
        route_bridge: true,
        limits: SandboxLimits::unlimited(),
        isolation: SandboxIsolation {
            user: false,
            pid: false,
            mount: false,
            no_new_privs: false,
        },
    }
}

fn build_launch(bin: &str) -> ProcessLaunch {
    let site = SiteKey::new(ORIGIN, PROFILE);
    let args = vec![
        CONTENT_PROCESS_FLAG.to_string(),
        "--ipc-stdio".to_string(),
        "--site".to_string(),
        ORIGIN.to_string(),
        "--profile".to_string(),
        PROFILE.to_string(),
        "--sandbox".to_string(),
        SANDBOX_NAME.to_string(),
    ];
    let env = vec![
        ("JAWNOS_SITE".to_string(), ORIGIN.to_string()),
        ("JAWNOS_PROFILE".to_string(), PROFILE.to_string()),
        ("JAWNOS_SANDBOX".to_string(), SANDBOX_NAME.to_string()),
    ];
    ProcessLaunch {
        program: bin.to_string(),
        args,
        env,
        working_directory: None,
        site,
        sandbox: permissive_sandbox(),
    }
}

/// Spawn one real content-process child and complete the host-side handshake.
fn spawn_ready(bin: &str, process_id: u64) -> SpawnedContentProcess {
    let launch = build_launch(bin);
    let site = launch.site.clone();
    let mut child = SpawnedContentProcess::spawn(&launch)
        .unwrap_or_else(|error| panic!("spawn content-process binary {bin}: {error}"));
    child
        .accept_handshake(&site, process_id)
        .unwrap_or_else(|error| panic!("content-process handshake: {error}"));
    child
}

/// Poll a spawned child for exit without blocking forever; returns the reaped
/// status, or `None` if it is still running after `wait_ms`.
fn wait_exited(child: &mut SpawnedContentProcess, wait_ms: u64) -> Option<std::process::ExitStatus> {
    let steps = (wait_ms / 50).max(1);
    for _ in 0..steps {
        match child.try_wait() {
            Ok(Some(status)) => return Some(status),
            Ok(None) => {}
            Err(_) => {}
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    None
}

#[test]
fn content_process_spawns_handshakes_pings_and_shuts_down_cleanly() {
    let Some(bin) = content_process_bin() else {
        eprintln!("SKIP: jawn_web content-process bin is not built for this target/feature");
        return;
    };
    let mut child = spawn_ready(&bin, 1);

    // Host -> guest Ping, guest serve loop -> Pong over the stdio JSON channel.
    child
        .channel
        .ping(7)
        .expect("ping/pong over the content-process IPC channel");

    child
        .shutdown("a6 spawn lifecycle test complete")
        .expect("send host shutdown");

    let status = wait_exited(&mut child, 8_000).unwrap_or_else(|| {
        let _ = child.kill();
        panic!("content process did not exit after a clean shutdown");
    });
    assert!(
        status.success(),
        "clean content-process shutdown should exit 0, got {status:?}"
    );
}

#[test]
fn killed_content_process_is_observed_and_a_fresh_child_respawns() {
    let Some(bin) = content_process_bin() else {
        eprintln!("SKIP: jawn_web content-process bin is not built for this target/feature");
        return;
    };

    // Abrupt guest crash (SIGKILL): the host observes a non-clean child exit,
    // the same OS signal ProcessHost::check_child maps to a recorded crash.
    let mut crashed = spawn_ready(&bin, 2);
    crashed.kill().expect("kill the content-process child");
    let crashed_status = wait_exited(&mut crashed, 8_000)
        .expect("the killed content-process child exit is observed");
    assert!(
        !crashed_status.success(),
        "a signal-killed child is not a clean exit: {crashed_status:?}"
    );

    // A fresh content process spawns, handshakes and serves after the crash.
    let mut fresh = spawn_ready(&bin, 3);
    fresh
        .channel
        .ping(9)
        .expect("respawned content process ping/pong");
    fresh.shutdown("respawn ok").expect("shutdown respawned child");
    let fresh_status = wait_exited(&mut fresh, 8_000).unwrap_or_else(|| {
        let _ = fresh.kill();
        panic!("respawned content process did not exit after shutdown");
    });
    assert!(
        fresh_status.success(),
        "respawned clean shutdown should exit 0, got {fresh_status:?}"
    );
}
