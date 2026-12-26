//! A6.4 staged-host update cadence integration test: manifest sidecar
//! verification, digest-checked apply with the previous host kept for
//! rollback, a refused bad digest, and a crash rollback restoring the previous
//! host and cadence state.

use jawn_web::{
    apply_staged_host_update, check_staged_host, host_previous_path, read_manifest_sidecar,
    rollback_staged_host, sha256, staged_host_manifest, update_state_path, write_manifest_sidecar,
    EngineVersion, UpdateCadence, UpdateChannel, UpdateError, UpdateManifest, UpdatePolicy,
    UpdateStatus,
};

fn version(text: &str) -> EngineVersion {
    EngineVersion::parse(text).expect("valid version")
}

fn digest_hex(bytes: &[u8]) -> String {
    sha256(bytes).iter().map(|byte| format!("{byte:02x}")).collect()
}

fn temp_host(tag: &str) -> String {
    let dir = std::env::temp_dir().join(format!(
        "jawn-web-update-{tag}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("temp dir");
    dir.join("jawn-web").to_string_lossy().to_string()
}

#[test]
fn staged_manifest_verifies_and_detects_tampering() {
    let host = temp_host("manifest");
    std::fs::write(&host, b"host bytes v1").unwrap();
    let manifest =
        staged_host_manifest(&host, version("0.1.7441"), UpdateChannel::Working).unwrap();
    assert_eq!(manifest.sha256, digest_hex(b"host bytes v1"));
    assert_eq!(manifest.size_bytes, Some(13));
    let sidecar = write_manifest_sidecar(&host, &manifest).unwrap();
    assert!(sidecar.ends_with("jawn-web.update"), "{sidecar}");
    assert_eq!(read_manifest_sidecar(&host).unwrap(), manifest);
    assert_eq!(
        check_staged_host(&host).unwrap().version,
        version("0.1.7441")
    );
    assert!(manifest.verify_artifact(b"host bytes v1"));

    std::fs::write(&host, b"tampered").unwrap();
    match check_staged_host(&host) {
        Err(UpdateError::ArtifactMismatch { version: v }) => {
            assert_eq!(v, version("0.1.7441"));
        }
        other => panic!("expected ArtifactMismatch, got {other:?}"),
    }
}

#[test]
fn update_applies_by_digest_and_rolls_back_on_failure() {
    let host = temp_host("apply");
    std::fs::write(&host, b"old host build").unwrap();
    let policy = UpdatePolicy::working();
    let mut cadence = UpdateCadence::new(policy.clone(), version("0.1.7441")).unwrap();

    let new_bytes = b"new host build v2";
    let manifest = UpdateManifest {
        version: version("0.1.7442"),
        channel: UpdateChannel::Working,
        sha256: digest_hex(new_bytes),
        artifact: "jawn-web".to_string(),
        size_bytes: Some(new_bytes.len() as u64),
    };
    let status =
        apply_staged_host_update(&host, manifest, new_bytes, &mut cadence, 1_000).unwrap();
    assert_eq!(status, UpdateStatus::Available(version("0.1.7442")));
    assert_eq!(std::fs::read(&host).unwrap(), new_bytes.to_vec());
    assert_eq!(
        std::fs::read(host_previous_path(&host)).unwrap(),
        b"old host build".to_vec()
    );
    assert_eq!(cadence.current_version(), version("0.1.7442"));
    let state_text = std::fs::read_to_string(update_state_path(&host)).unwrap();
    assert!(state_text.contains("current=0.1.7442"), "{state_text}");
    assert!(state_text.contains("previous=0.1.7441"), "{state_text}");

    // A bad artifact digest is refused and leaves the active host and cadence
    // alone.
    let bad = UpdateManifest {
        version: version("0.1.7443"),
        channel: UpdateChannel::Working,
        sha256: digest_hex(b"something else"),
        artifact: "jawn-web".to_string(),
        size_bytes: None,
    };
    let before = std::fs::read(&host).unwrap();
    match apply_staged_host_update(&host, bad, b"unverified bytes", &mut cadence, 2_000) {
        Err(UpdateError::ArtifactMismatch { version: v }) => {
            assert_eq!(v, version("0.1.7443"));
        }
        other => panic!("expected ArtifactMismatch, got {other:?}"),
    }
    assert_eq!(std::fs::read(&host).unwrap(), before);
    assert_eq!(cadence.current_version(), version("0.1.7442"));

    // A startup-crash rollback restores the saved previous host and version.
    let restored = rollback_staged_host(&host, policy).unwrap();
    assert_eq!(restored, version("0.1.7441"));
    assert_eq!(std::fs::read(&host).unwrap(), b"old host build".to_vec());
    let state_after = std::fs::read_to_string(update_state_path(&host)).unwrap();
    assert!(state_after.contains("current=0.1.7441"), "{state_after}");
    assert!(
        state_after.contains("quarantined=0.1.7442"),
        "{state_after}"
    );
}
