//! Engine update cadence and rollback for `jawn-web` (A6).
//!
//! A host checks the release feed on the channel's cadence, stages a newer
//! engine build, activates it on restart, and rolls back when the new build
//! crashes repeatedly before proving healthy. A rolled-back build is
//! quarantined so the next check does not stage it again. This module holds
//! the pure schedule, manifest/digest check and state machine; transport and
//! writing the staged file stay with the host.

use std::collections::BTreeSet;
use std::fmt;

/// One hour in milliseconds (the cadence unit).
pub const HOUR_MS: u64 = 60 * 60 * 1000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct EngineVersion {
    pub major: u32,
    pub minor: u32,
    pub patch: u32,
}

impl EngineVersion {
    pub fn new(major: u32, minor: u32, patch: u32) -> EngineVersion {
        EngineVersion {
            major,
            minor,
            patch,
        }
    }

    /// Parse `major.minor.patch` (an optional leading `v` is ignored).
    pub fn parse(text: &str) -> Option<EngineVersion> {
        let trimmed = text.trim().trim_start_matches('v');
        let mut parts = trimmed.split('.');
        let major = parts.next()?.parse().ok()?;
        let minor = parts.next()?.parse().ok()?;
        let patch = parts.next()?.parse().ok()?;
        if parts.next().is_some() {
            return None;
        }
        Some(EngineVersion::new(major, minor, patch))
    }
}

impl fmt::Display for EngineVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.patch)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UpdateChannel {
    Stable,
    Working,
}

impl UpdateChannel {
    pub fn as_str(&self) -> &'static str {
        match self {
            UpdateChannel::Stable => "stable",
            UpdateChannel::Working => "working",
        }
    }

    pub fn parse(text: &str) -> Option<UpdateChannel> {
        match text.trim().to_ascii_lowercase().as_str() {
            "stable" => Some(UpdateChannel::Stable),
            "working" | "beta" => Some(UpdateChannel::Working),
            _ => None,
        }
    }
}

/// How often a host checks for updates and when a freshly activated build is
/// rolled back.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdatePolicy {
    pub channel: UpdateChannel,
    pub min_interval_ms: u64,
    pub max_interval_ms: u64,
    pub rollback_after_crashes: usize,
}

impl UpdatePolicy {
    /// Stable channel: one check a day, backing off up to a week on failures;
    /// roll back after three startup crashes.
    pub fn stable() -> UpdatePolicy {
        UpdatePolicy {
            channel: UpdateChannel::Stable,
            min_interval_ms: 24 * HOUR_MS,
            max_interval_ms: 7 * 24 * HOUR_MS,
            rollback_after_crashes: 3,
        }
    }

    /// Working channel: an hourly check, backing off up to a day; roll back
    /// after two startup crashes.
    pub fn working() -> UpdatePolicy {
        UpdatePolicy {
            channel: UpdateChannel::Working,
            min_interval_ms: HOUR_MS,
            max_interval_ms: 24 * HOUR_MS,
            rollback_after_crashes: 2,
        }
    }

    pub fn validate(&self) -> Result<(), UpdateError> {
        if self.min_interval_ms == 0 {
            return Err(UpdateError::InvalidPolicy(
                "check interval must be positive".to_string(),
            ));
        }
        if self.max_interval_ms < self.min_interval_ms {
            return Err(UpdateError::InvalidPolicy(format!(
                "max interval {} is below min interval {}",
                self.max_interval_ms, self.min_interval_ms
            )));
        }
        if self.rollback_after_crashes == 0 {
            return Err(UpdateError::InvalidPolicy(
                "rollback needs at least one crash".to_string(),
            ));
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UpdateError {
    InvalidPolicy(String),
    InvalidVersion(String),
    InvalidManifest(String),
    InvalidState(String),
    ArtifactMismatch {
        version: EngineVersion,
    },
    NotNewer {
        current: EngineVersion,
        candidate: EngineVersion,
    },
}

impl fmt::Display for UpdateError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            UpdateError::InvalidPolicy(message) => write!(f, "invalid update policy: {message}"),
            UpdateError::InvalidVersion(version) => write!(f, "invalid engine version: {version}"),
            UpdateError::InvalidManifest(message) => {
                write!(f, "invalid update manifest: {message}")
            }
            UpdateError::InvalidState(message) => {
                write!(f, "invalid update state record: {message}")
            }
            UpdateError::ArtifactMismatch { version } => {
                write!(f, "staged update artifact for {version} does not match its manifest digest")
            }
            UpdateError::NotNewer { current, candidate } => write!(
                f,
                "engine update {candidate} is not newer than {current}"
            ),
        }
    }
}

impl std::error::Error for UpdateError {}

/// One engine update feed record: the published version, channel, artifact
/// digest, artifact name/path and optional byte size.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdateManifest {
    pub version: EngineVersion,
    pub channel: UpdateChannel,
    pub sha256: String,
    pub artifact: String,
    pub size_bytes: Option<u64>,
}

impl UpdateManifest {
    /// Parse a one-line record of space-separated `key=value` fields:
    /// `version= channel= sha256= artifact= [size=]`.
    pub fn parse(text: &str) -> Result<UpdateManifest, UpdateError> {
        let mut version = None;
        let mut channel = None;
        let mut digest = None;
        let mut artifact = None;
        let mut size_bytes = None;
        for token in text.split_whitespace() {
            let (key, value) = token.split_once('=').ok_or_else(|| {
                UpdateError::InvalidManifest(format!("manifest token {token:?} is not key=value"))
            })?;
            match key {
                "version" => {
                    if version.is_some() {
                        return Err(UpdateError::InvalidManifest(
                            "manifest repeats version".to_string(),
                        ));
                    }
                    let parsed = EngineVersion::parse(value).ok_or_else(|| {
                        UpdateError::InvalidManifest(format!("invalid version {value:?}"))
                    })?;
                    version = Some(parsed);
                }
                "channel" => {
                    if channel.is_some() {
                        return Err(UpdateError::InvalidManifest(
                            "manifest repeats channel".to_string(),
                        ));
                    }
                    let parsed = UpdateChannel::parse(value).ok_or_else(|| {
                        UpdateError::InvalidManifest(format!("invalid channel {value:?}"))
                    })?;
                    channel = Some(parsed);
                }
                "sha256" => {
                    if digest.is_some() {
                        return Err(UpdateError::InvalidManifest(
                            "manifest repeats sha256".to_string(),
                        ));
                    }
                    digest = Some(value.to_ascii_lowercase());
                }
                "artifact" => {
                    if artifact.is_some() {
                        return Err(UpdateError::InvalidManifest(
                            "manifest repeats artifact".to_string(),
                        ));
                    }
                    artifact = Some(value.to_string());
                }
                "size" => {
                    if size_bytes.is_some() {
                        return Err(UpdateError::InvalidManifest(
                            "manifest repeats size".to_string(),
                        ));
                    }
                    let parsed: u64 = value.parse().map_err(|_| {
                        UpdateError::InvalidManifest(format!("invalid artifact size {value:?}"))
                    })?;
                    size_bytes = Some(parsed);
                }
                other => {
                    return Err(UpdateError::InvalidManifest(format!(
                        "unknown manifest field {other:?}"
                    )));
                }
            }
        }
        let manifest = UpdateManifest {
            version: version.ok_or_else(|| {
                UpdateError::InvalidManifest("manifest is missing version".to_string())
            })?,
            channel: channel.ok_or_else(|| {
                UpdateError::InvalidManifest("manifest is missing channel".to_string())
            })?,
            sha256: digest.ok_or_else(|| {
                UpdateError::InvalidManifest("manifest is missing sha256".to_string())
            })?,
            artifact: artifact.ok_or_else(|| {
                UpdateError::InvalidManifest("manifest is missing artifact".to_string())
            })?,
            size_bytes,
        };
        manifest.validate()?;
        Ok(manifest)
    }

    /// Check the manifest fields: a 64-character hex SHA-256 digest, a
    /// non-empty artifact name and a positive size when one is given.
    pub fn validate(&self) -> Result<(), UpdateError> {
        if self.sha256.len() != 64 || !self.sha256.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return Err(UpdateError::InvalidManifest(format!(
                "sha256 {:?} is not a 64-character hex digest",
                self.sha256
            )));
        }
        if self.artifact.trim().is_empty() {
            return Err(UpdateError::InvalidManifest(
                "manifest artifact is empty".to_string(),
            ));
        }
        if self.size_bytes == Some(0) {
            return Err(UpdateError::InvalidManifest(
                "manifest size must be positive".to_string(),
            ));
        }
        Ok(())
    }

    /// Whether `bytes` match the manifest's digest and size (when given).
    pub fn verify_artifact(&self, bytes: &[u8]) -> bool {
        if let Some(size) = self.size_bytes {
            if bytes.len() as u64 != size {
                return false;
            }
        }
        hex_digest(&jawn_web_core::pins::sha256(bytes)).eq_ignore_ascii_case(&self.sha256)
    }

    /// The one-line manifest form that `parse` reads back.
    pub fn to_line(&self) -> String {
        let mut line = format!(
            "version={} channel={} sha256={} artifact={}",
            self.version,
            self.channel.as_str(),
            self.sha256,
            self.artifact
        );
        if let Some(size) = self.size_bytes {
            line.push_str(&format!(" size={size}"));
        }
        line
    }
}

fn hex_digest(digest: &[u8; 32]) -> String {
    let mut out = String::with_capacity(64);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UpdateStatus {
    UpToDate,
    Available(EngineVersion),
    RolledBack(EngineVersion),
}

/// The update schedule and staged-build state for one engine install.
#[derive(Clone, Debug)]
pub struct UpdateCadence {
    policy: UpdatePolicy,
    current: EngineVersion,
    staged: Option<EngineVersion>,
    staged_manifest: Option<UpdateManifest>,
    previous: Option<EngineVersion>,
    quarantined: BTreeSet<EngineVersion>,
    last_check_ms: Option<u64>,
    consecutive_failures: u32,
    startup_crashes: usize,
}

impl UpdateCadence {
    pub fn new(policy: UpdatePolicy, current: EngineVersion) -> Result<UpdateCadence, UpdateError> {
        policy.validate()?;
        Ok(UpdateCadence {
            policy,
            current,
            staged: None,
            staged_manifest: None,
            previous: None,
            quarantined: BTreeSet::new(),
            last_check_ms: None,
            consecutive_failures: 0,
            startup_crashes: 0,
        })
    }

    pub fn policy(&self) -> &UpdatePolicy {
        &self.policy
    }

    pub fn set_policy(&mut self, policy: UpdatePolicy) -> Result<(), UpdateError> {
        policy.validate()?;
        self.policy = policy;
        Ok(())
    }

    pub fn current_version(&self) -> EngineVersion {
        self.current
    }

    pub fn staged_version(&self) -> Option<EngineVersion> {
        self.staged
    }

    /// The manifest of the currently staged build, when one was staged from a
    /// feed record.
    pub fn staged_manifest(&self) -> Option<&UpdateManifest> {
        self.staged_manifest.as_ref()
    }

    pub fn take_staged_manifest(&mut self) -> Option<UpdateManifest> {
        self.staged_manifest.take()
    }

    pub fn previous_version(&self) -> Option<EngineVersion> {
        self.previous
    }

    pub fn last_check_ms(&self) -> Option<u64> {
        self.last_check_ms
    }

    pub fn consecutive_failures(&self) -> u32 {
        self.consecutive_failures
    }

    pub fn startup_crashes(&self) -> usize {
        self.startup_crashes
    }

    pub fn is_quarantined(&self, version: EngineVersion) -> bool {
        self.quarantined.contains(&version)
    }

    pub fn quarantined_versions(&self) -> Vec<EngineVersion> {
        self.quarantined.iter().copied().collect()
    }

    /// The interval before the next check: `min_interval_ms` doubled per
    /// consecutive failure, capped at `max_interval_ms`.
    pub fn current_interval_ms(&self) -> u64 {
        let exponent = self.consecutive_failures.min(16);
        let factor = 1u64.checked_shl(exponent).unwrap_or(u64::MAX);
        self.policy
            .min_interval_ms
            .saturating_mul(factor)
            .min(self.policy.max_interval_ms)
    }

    /// Whether a check is due at `now_ms`. A fresh install with no check yet
    /// is due immediately.
    pub fn is_check_due(&self, now_ms: u64) -> bool {
        match self.last_check_ms {
            None => true,
            Some(last) => now_ms >= last.saturating_add(self.current_interval_ms()),
        }
    }

    /// The next timestamp at which a check should run (`now_ms` when due).
    pub fn next_check_at_ms(&self, now_ms: u64) -> u64 {
        if self.is_check_due(now_ms) {
            now_ms
        } else {
            self.last_check_ms
                .unwrap_or(now_ms)
                .saturating_add(self.current_interval_ms())
        }
    }

    /// Record a successful feed check. A newer, non-quarantined version is
    /// staged; a failure streak resets to the base interval.
    pub fn record_check(&mut self, now_ms: u64, latest: EngineVersion) -> UpdateStatus {
        self.last_check_ms = Some(now_ms);
        self.consecutive_failures = 0;
        if latest <= self.current || self.quarantined.contains(&latest) {
            return UpdateStatus::UpToDate;
        }
        let already_newer = self
            .staged
            .map(|staged| staged >= latest)
            .unwrap_or(false);
        if !already_newer {
            self.staged = Some(latest);
            self.staged_manifest = None;
        }
        UpdateStatus::Available(self.staged.unwrap_or(latest))
    }

    /// Record a successful feed check that carried a full manifest: verify the
    /// manifest, stage it when its channel matches, its version is newer and it
    /// is not quarantined, and expose the artifact through `staged_manifest`.
    pub fn record_manifest(
        &mut self,
        now_ms: u64,
        manifest: UpdateManifest,
    ) -> Result<UpdateStatus, UpdateError> {
        manifest.validate()?;
        self.last_check_ms = Some(now_ms);
        self.consecutive_failures = 0;
        if manifest.channel != self.policy.channel {
            return Ok(UpdateStatus::UpToDate);
        }
        let version = manifest.version;
        if version <= self.current || self.quarantined.contains(&version) {
            return Ok(UpdateStatus::UpToDate);
        }
        match self.staged {
            Some(staged) if staged > version => return Ok(UpdateStatus::Available(staged)),
            Some(staged) if staged == version && self.staged_manifest.is_some() => {
                return Ok(UpdateStatus::Available(staged));
            }
            _ => {}
        }
        self.staged = Some(version);
        self.staged_manifest = Some(manifest);
        Ok(UpdateStatus::Available(version))
    }

    /// Record a failed feed check; the next try waits longer. Returns the new
    /// interval.
    pub fn record_check_failure(&mut self, now_ms: u64) -> u64 {
        self.last_check_ms = Some(now_ms);
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        self.current_interval_ms()
    }

    /// Stage `version` explicitly. Only a newer, non-quarantined version is
    /// accepted.
    pub fn stage(&mut self, version: EngineVersion) -> Result<(), UpdateError> {
        if version <= self.current {
            return Err(UpdateError::NotNewer {
                current: self.current,
                candidate: version,
            });
        }
        if self.quarantined.contains(&version) {
            return Err(UpdateError::InvalidVersion(format!(
                "{version} is quarantined after a rollback"
            )));
        }
        self.staged = Some(version);
        self.staged_manifest = None;
        Ok(())
    }

    /// Swap the staged build into place (the host restarts after this).
    /// Returns the newly active version.
    pub fn activate(&mut self) -> Option<EngineVersion> {
        let staged = self.staged?;
        if staged <= self.current {
            return None;
        }
        self.previous = Some(self.current);
        self.current = staged;
        self.staged = None;
        self.staged_manifest = None;
        self.startup_crashes = 0;
        Some(staged)
    }

    /// Verify the staged artifact bytes against the staged manifest's digest
    /// and size (when one was staged), then activate it. A mismatch is refused
    /// with `ArtifactMismatch` and leaves the staged build in place.
    pub fn activate_verified(
        &mut self,
        bytes: &[u8],
    ) -> Result<Option<EngineVersion>, UpdateError> {
        if let Some(manifest) = &self.staged_manifest {
            if !manifest.verify_artifact(bytes) {
                return Err(UpdateError::ArtifactMismatch {
                    version: manifest.version,
                });
            }
        }
        Ok(self.activate())
    }

    /// Mark the running build healthy: the rollback window closes.
    pub fn mark_healthy(&mut self) {
        self.startup_crashes = 0;
        self.previous = None;
    }

    /// Record a startup crash of a freshly activated build. Once the policy's
    /// crash budget is spent the previous build is restored and the bad build
    /// is quarantined; returns the restored version on rollback.
    pub fn record_startup_crash(&mut self) -> Option<EngineVersion> {
        let previous = self.previous?;
        self.startup_crashes += 1;
        if self.startup_crashes < self.policy.rollback_after_crashes {
            return None;
        }
        let bad = self.current;
        self.quarantined.insert(bad);
        self.current = previous;
        self.previous = None;
        self.staged = None;
        self.staged_manifest = None;
        self.startup_crashes = 0;
        Some(self.current)
    }

    /// Serialise the cadence state (versions, staged manifest, quarantine and
    /// schedule counters) so the host can persist it across restarts.
    pub fn to_record(&self) -> String {
        let mut out = String::new();
        out.push_str(&format!("current={}\n", self.current));
        if let Some(staged) = self.staged {
            out.push_str(&format!("staged={staged}\n"));
        }
        if let Some(previous) = self.previous {
            out.push_str(&format!("previous={previous}\n"));
        }
        if !self.quarantined.is_empty() {
            let versions: Vec<String> = self
                .quarantined
                .iter()
                .map(|version| version.to_string())
                .collect();
            out.push_str(&format!("quarantined={}\n", versions.join(",")));
        }
        if let Some(last_check_ms) = self.last_check_ms {
            out.push_str(&format!("last_check_ms={last_check_ms}\n"));
        }
        out.push_str(&format!(
            "consecutive_failures={}\n",
            self.consecutive_failures
        ));
        out.push_str(&format!("startup_crashes={}\n", self.startup_crashes));
        if let Some(manifest) = &self.staged_manifest {
            out.push_str(&format!("manifest={}\n", manifest.to_line()));
        }
        out
    }

    /// Restore a cadence from `to_record` output under `policy`. A missing
    /// current version, unknown field or bad value is `InvalidState`; a staged
    /// manifest must match the staged version.
    pub fn from_record(policy: UpdatePolicy, record: &str) -> Result<UpdateCadence, UpdateError> {
        let mut current = None;
        let mut staged = None;
        let mut previous = None;
        let mut quarantined = BTreeSet::new();
        let mut last_check_ms = None;
        let mut consecutive_failures = 0u32;
        let mut startup_crashes = 0usize;
        let mut manifest = None;
        for (index, line) in record.lines().enumerate() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let (key, value) = line.split_once('=').ok_or_else(|| {
                UpdateError::InvalidState(format!("line {}: expected key=value", index + 1))
            })?;
            match key {
                "current" => current = Some(parse_state_version(value, index)?),
                "staged" => staged = Some(parse_state_version(value, index)?),
                "previous" => previous = Some(parse_state_version(value, index)?),
                "quarantined" => {
                    for entry in value
                        .split(',')
                        .map(str::trim)
                        .filter(|entry| !entry.is_empty())
                    {
                        quarantined.insert(parse_state_version(entry, index)?);
                    }
                }
                "last_check_ms" => {
                    last_check_ms = Some(value.parse().map_err(|_| {
                        UpdateError::InvalidState(format!(
                            "line {}: invalid last_check_ms {value:?}",
                            index + 1
                        ))
                    })?)
                }
                "consecutive_failures" => {
                    consecutive_failures = value.parse().map_err(|_| {
                        UpdateError::InvalidState(format!(
                            "line {}: invalid consecutive_failures {value:?}",
                            index + 1
                        ))
                    })?
                }
                "startup_crashes" => {
                    startup_crashes = value.parse().map_err(|_| {
                        UpdateError::InvalidState(format!(
                            "line {}: invalid startup_crashes {value:?}",
                            index + 1
                        ))
                    })?
                }
                "manifest" => manifest = Some(UpdateManifest::parse(value)?),
                other => {
                    return Err(UpdateError::InvalidState(format!(
                        "line {}: unknown state field {other:?}",
                        index + 1
                    )));
                }
            }
        }
        let current = current.ok_or_else(|| {
            UpdateError::InvalidState("record is missing current version".to_string())
        })?;
        let mut cadence = UpdateCadence::new(policy, current)?;
        cadence.staged = staged;
        cadence.previous = previous;
        cadence.quarantined = quarantined;
        cadence.last_check_ms = last_check_ms;
        cadence.consecutive_failures = consecutive_failures;
        cadence.startup_crashes = startup_crashes;
        match (cadence.staged, manifest) {
            (Some(version), Some(manifest)) => {
                if manifest.version != version {
                    return Err(UpdateError::InvalidState(format!(
                        "staged manifest {} does not match staged version {version}",
                        manifest.version
                    )));
                }
                cadence.staged_manifest = Some(manifest);
            }
            (None, Some(_)) => {
                return Err(UpdateError::InvalidState(
                    "record has a staged manifest without a staged version".to_string(),
                ));
            }
            (Some(_), None) | (None, None) => cadence.staged_manifest = None,
        }
        Ok(cadence)
    }
}

/// The suffix of the per-host update manifest sidecar written beside a staged
/// host (for example `perl/web/jawn-web.update`).
pub const UPDATE_MANIFEST_SUFFIX: &str = ".update";
/// The suffix of the saved previous staged host used for rollback.
pub const HOST_PREVIOUS_SUFFIX: &str = ".previous";
/// The suffix of the persisted update-cadence state record.
pub const UPDATE_STATE_SUFFIX: &str = ".update-state";

/// The manifest sidecar path for a staged host binary.
pub fn update_manifest_path(host: &str) -> String {
    format!("{host}{UPDATE_MANIFEST_SUFFIX}")
}

/// The saved-previous host path used for rollback.
pub fn host_previous_path(host: &str) -> String {
    format!("{host}{HOST_PREVIOUS_SUFFIX}")
}

/// The persisted update-cadence state path.
pub fn update_state_path(host: &str) -> String {
    format!("{host}{UPDATE_STATE_SUFFIX}")
}

fn write_atomic(path: &str, bytes: &[u8], executable: bool) -> Result<(), UpdateError> {
    let target = std::path::Path::new(path);
    let parent = target.parent().unwrap_or_else(|| std::path::Path::new("."));
    let name = target
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("jawn-web");
    let tmp = parent.join(format!(".{name}.tmp.{}", std::process::id()));
    std::fs::write(&tmp, bytes).map_err(|err| {
        UpdateError::InvalidState(format!("cannot write {}: {err}", tmp.display()))
    })?;
    if executable {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755));
        }
    }
    if let Err(err) = std::fs::rename(&tmp, target) {
        let _ = std::fs::remove_file(&tmp);
        return Err(UpdateError::InvalidState(format!(
            "cannot replace {path}: {err}"
        )));
    }
    Ok(())
}

/// Build the update manifest for the host binary at `host`: its version,
/// channel, byte size and SHA-256 digest.
pub fn staged_host_manifest(
    host: &str,
    version: EngineVersion,
    channel: UpdateChannel,
) -> Result<UpdateManifest, UpdateError> {
    let bytes = std::fs::read(host).map_err(|err| {
        UpdateError::InvalidState(format!("cannot read staged host {host}: {err}"))
    })?;
    let artifact = std::path::Path::new(host)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("jawn-web")
        .to_string();
    let manifest = UpdateManifest {
        version,
        channel,
        sha256: hex_digest(&jawn_web_core::pins::sha256(&bytes)),
        artifact,
        size_bytes: Some(bytes.len() as u64),
    };
    manifest.validate()?;
    Ok(manifest)
}

/// Write a manifest sidecar atomically beside `host`.
pub fn write_manifest_sidecar(host: &str, manifest: &UpdateManifest) -> Result<String, UpdateError> {
    manifest.validate()?;
    let path = update_manifest_path(host);
    write_atomic(&path, format!("{}\n", manifest.to_line()).as_bytes(), false)?;
    Ok(path)
}

/// Read the manifest sidecar beside `host`.
pub fn read_manifest_sidecar(host: &str) -> Result<UpdateManifest, UpdateError> {
    let path = update_manifest_path(host);
    let text = std::fs::read_to_string(&path).map_err(|err| {
        UpdateError::InvalidState(format!("cannot read update manifest {path}: {err}"))
    })?;
    UpdateManifest::parse(text.trim())
}

/// Verify the staged host's bytes against its manifest sidecar without
/// changing anything.
pub fn check_staged_host(host: &str) -> Result<UpdateManifest, UpdateError> {
    let manifest = read_manifest_sidecar(host)?;
    let bytes = std::fs::read(host).map_err(|err| {
        UpdateError::InvalidState(format!("cannot read staged host {host}: {err}"))
    })?;
    if !manifest.verify_artifact(&bytes) {
        return Err(UpdateError::ArtifactMismatch {
            version: manifest.version,
        });
    }
    Ok(manifest)
}

/// Apply a staged host update: verify `artifact_bytes` against `manifest`, save
/// the current host as `<host>.previous`, activate the new build, persist the
/// cadence record and replace the host atomically. A digest/size mismatch is
/// refused with `ArtifactMismatch` and leaves the host and state untouched; a
/// write failure restores the previous host and state.
pub fn apply_staged_host_update(
    host: &str,
    manifest: UpdateManifest,
    artifact_bytes: &[u8],
    cadence: &mut UpdateCadence,
    now_ms: u64,
) -> Result<UpdateStatus, UpdateError> {
    manifest.validate()?;
    if !manifest.verify_artifact(artifact_bytes) {
        return Err(UpdateError::ArtifactMismatch {
            version: manifest.version,
        });
    }
    let state_path = update_state_path(host);
    let previous_state = std::fs::read(&state_path).ok();
    let previous_host = std::fs::read(host).ok();
    let mut next = cadence.clone();
    let status = next.record_manifest(now_ms, manifest)?;
    if matches!(status, UpdateStatus::UpToDate) {
        return Ok(status);
    }
    next.activate_verified(artifact_bytes)?;
    if let Some(bytes) = &previous_host {
        write_atomic(&host_previous_path(host), bytes, true)?;
    }
    let applied = (|| -> Result<(), UpdateError> {
        write_atomic(&state_path, next.to_record().as_bytes(), false)?;
        write_atomic(host, artifact_bytes, true)?;
        Ok(())
    })();
    match applied {
        Ok(()) => {
            *cadence = next;
            Ok(status)
        }
        Err(err) => {
            if let Some(bytes) = &previous_host {
                let _ = write_atomic(host, bytes, true);
            }
            match &previous_state {
                Some(bytes) => {
                    let _ = write_atomic(&state_path, bytes, false);
                }
                None => {
                    let _ = std::fs::remove_file(&state_path);
                }
            }
            Err(err)
        }
    }
}

/// Roll a staged host back to the saved `<host>.previous` copy and record the
/// startup-crash rollback in the persisted cadence state.
pub fn rollback_staged_host(host: &str, policy: UpdatePolicy) -> Result<EngineVersion, UpdateError> {
    let previous = std::fs::read(host_previous_path(host)).map_err(|err| {
        UpdateError::InvalidState(format!("no previous host for {host}: {err}"))
    })?;
    write_atomic(host, &previous, true)?;
    let state_path = update_state_path(host);
    let state = std::fs::read_to_string(&state_path).ok();
    let mut restored = None;
    if let Some(text) = state {
        if let Ok(mut cadence) = UpdateCadence::from_record(policy, text.trim()) {
            for _ in 0..8 {
                match cadence.record_startup_crash() {
                    Some(version) => {
                        restored = Some(version);
                        break;
                    }
                    None => {
                        if cadence.previous_version().is_none() {
                            break;
                        }
                    }
                }
            }
            if restored.is_none() {
                restored = cadence.previous_version();
            }
            let _ = write_atomic(&state_path, cadence.to_record().as_bytes(), false);
        }
    }
    restored.ok_or_else(|| UpdateError::InvalidState(format!("no rollback state for {host}")))
}

fn parse_state_version(value: &str, line: usize) -> Result<EngineVersion, UpdateError> {
    EngineVersion::parse(value).ok_or_else(|| {
        UpdateError::InvalidState(format!("line {}: invalid version {value:?}", line + 1))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifests_parse_validate_and_verify_artifact_digests() {
        let bytes = b"engine build bytes";
        let hex: String = jawn_web_core::pins::sha256(bytes)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let line = format!(
            "version=0.1.7180 channel=stable sha256={} artifact=jawn-web-0.1.7180 size={}",
            hex.to_ascii_uppercase(),
            bytes.len()
        );
        let manifest = UpdateManifest::parse(&line).unwrap();
        assert_eq!(manifest.version, EngineVersion::new(0, 1, 7180));
        assert_eq!(manifest.channel, UpdateChannel::Stable);
        assert_eq!(manifest.sha256, hex);
        assert_eq!(manifest.artifact, "jawn-web-0.1.7180");
        assert_eq!(manifest.size_bytes, Some(bytes.len() as u64));
        assert!(manifest.verify_artifact(bytes));
        assert!(!manifest.verify_artifact(b"other bytes"));
        assert_eq!(UpdateManifest::parse(&manifest.to_line()).unwrap(), manifest);

        assert!(matches!(
            UpdateManifest::parse("version=0.1.7180 channel=stable sha256=abc artifact=x"),
            Err(UpdateError::InvalidManifest(_))
        ));
        assert!(matches!(
            UpdateManifest::parse("version=0.1.7180 channel=beta sha256=00 artifact=x"),
            Err(UpdateError::InvalidManifest(_))
        ));
        assert!(matches!(
            UpdateManifest::parse("version=0.1.7180 channel=stable sha256=00 artifact=x size=0"),
            Err(UpdateError::InvalidManifest(_))
        ));
        assert!(matches!(
            UpdateManifest::parse("version=0.1.7180 channel=stable sha256=00 artifact=x bogus=1"),
            Err(UpdateError::InvalidManifest(_))
        ));
        assert!(matches!(
            UpdateManifest::parse("version=0.1.7180 channel=stable artifact=x"),
            Err(UpdateError::InvalidManifest(_))
        ));
    }

    #[test]
    fn cadence_stages_a_matching_manifest_artifact_and_clears_it_on_activate() {
        let bytes = b"engine build bytes";
        let hex: String = jawn_web_core::pins::sha256(bytes)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let manifest = UpdateManifest {
            version: EngineVersion::new(0, 1, 7180),
            channel: UpdateChannel::Stable,
            sha256: hex,
            artifact: "jawn-web-0.1.7180".to_string(),
            size_bytes: Some(bytes.len() as u64),
        };
        let mut cadence = UpdateCadence::new(
            UpdatePolicy::stable(),
            EngineVersion::new(0, 1, 7179),
        )
        .unwrap();
        assert_eq!(
            cadence.record_manifest(1_000, manifest.clone()).unwrap(),
            UpdateStatus::Available(manifest.version)
        );
        assert_eq!(cadence.staged_manifest(), Some(&manifest));
        assert_eq!(cadence.staged_version(), Some(manifest.version));
        assert_eq!(
            cadence.record_manifest(1_100, manifest.clone()).unwrap(),
            UpdateStatus::Available(manifest.version)
        );
        assert_eq!(cadence.staged_manifest(), Some(&manifest));

        let mut wrong = manifest.clone();
        wrong.channel = UpdateChannel::Working;
        wrong.version = EngineVersion::new(0, 1, 7181);
        assert_eq!(
            cadence.record_manifest(1_200, wrong).unwrap(),
            UpdateStatus::UpToDate
        );
        assert_eq!(cadence.staged_manifest(), Some(&manifest));

        assert_eq!(cadence.take_staged_manifest().unwrap(), manifest);
        assert!(cadence.staged_manifest().is_none());
        cadence.stage(manifest.version).unwrap();
        assert!(cadence.staged_manifest().is_none());
        assert_eq!(cadence.activate(), Some(manifest.version));
    }

    #[test]
    fn verified_activation_checks_the_staged_artifact_digest() {
        let bytes = b"engine binary bytes";
        let hex: String = jawn_web_core::pins::sha256(bytes)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let manifest = UpdateManifest {
            version: EngineVersion::new(0, 1, 7180),
            channel: UpdateChannel::Stable,
            sha256: hex,
            artifact: "jawn-web-0.1.7180".to_string(),
            size_bytes: Some(bytes.len() as u64),
        };
        let mut cadence =
            UpdateCadence::new(UpdatePolicy::stable(), EngineVersion::new(0, 1, 7179)).unwrap();
        cadence.record_manifest(1_000, manifest.clone()).unwrap();
        assert!(matches!(
            cadence.activate_verified(b"tampered"),
            Err(UpdateError::ArtifactMismatch { version }) if version == manifest.version
        ));
        assert_eq!(cadence.current_version(), EngineVersion::new(0, 1, 7179));
        assert_eq!(cadence.staged_version(), Some(manifest.version));
        assert_eq!(cadence.staged_manifest(), Some(&manifest));

        assert_eq!(
            cadence.activate_verified(bytes).unwrap(),
            Some(manifest.version)
        );
        assert_eq!(cadence.current_version(), manifest.version);
        assert_eq!(cadence.staged_manifest(), None);

        let mut bare =
            UpdateCadence::new(UpdatePolicy::stable(), EngineVersion::new(0, 1, 7179)).unwrap();
        bare.stage(EngineVersion::new(0, 1, 7180)).unwrap();
        assert_eq!(
            bare.activate_verified(b"anything").unwrap(),
            Some(EngineVersion::new(0, 1, 7180))
        );
    }

    #[test]
    fn cadence_state_round_trips_and_keeps_quarantine_across_restarts() {
        let policy = UpdatePolicy::stable();
        let manifest = UpdateManifest {
            version: EngineVersion::new(0, 1, 7180),
            channel: UpdateChannel::Stable,
            sha256: "0".repeat(64),
            artifact: "jawn-web-0.1.7180".to_string(),
            size_bytes: Some(4096),
        };
        let mut cadence =
            UpdateCadence::new(policy.clone(), EngineVersion::new(0, 1, 7179)).unwrap();
        cadence.record_manifest(1_000, manifest.clone()).unwrap();
        cadence.record_check_failure(2_000);
        let record = cadence.to_record();
        assert!(record.contains("current=0.1.7179"));
        assert!(record.contains("staged=0.1.7180"));
        assert!(record.contains("manifest=version=0.1.7180 channel=stable"));
        assert!(record.contains("consecutive_failures=1"));
        let restored = UpdateCadence::from_record(policy.clone(), &record).unwrap();
        assert_eq!(restored.current_version(), EngineVersion::new(0, 1, 7179));
        assert_eq!(restored.staged_version(), Some(manifest.version));
        assert_eq!(restored.staged_manifest(), Some(&manifest));
        assert_eq!(restored.last_check_ms(), Some(2_000));
        assert_eq!(restored.consecutive_failures(), 1);
        assert_eq!(restored.current_interval_ms(), cadence.current_interval_ms());

        let mut activated = restored;
        assert_eq!(activated.activate(), Some(manifest.version));
        assert_eq!(activated.staged_manifest(), None);
        assert_eq!(activated.record_startup_crash(), None);
        assert_eq!(activated.record_startup_crash(), None);
        assert_eq!(
            activated.record_startup_crash(),
            Some(EngineVersion::new(0, 1, 7179))
        );
        let record = activated.to_record();
        assert!(record.contains("quarantined=0.1.7180"));
        let mut restored = UpdateCadence::from_record(policy.clone(), &record).unwrap();
        assert!(restored.is_quarantined(manifest.version));
        assert_eq!(restored.current_version(), EngineVersion::new(0, 1, 7179));
        assert_eq!(
            restored.record_check(3_000, manifest.version),
            UpdateStatus::UpToDate
        );
        assert_eq!(restored.staged_version(), None);

        assert!(matches!(
            UpdateCadence::from_record(policy.clone(), "staged=0.1.7180\n"),
            Err(UpdateError::InvalidState(_))
        ));
        assert!(matches!(
            UpdateCadence::from_record(policy.clone(), "current=0.1.7179\nbogus=1\n"),
            Err(UpdateError::InvalidState(_))
        ));
        let valid_manifest = format!(
            "version=0.1.7180 channel=stable sha256={} artifact=jawn-web-0.1.7180",
            "0".repeat(64)
        );
        assert!(matches!(
            UpdateCadence::from_record(
                policy.clone(),
                &format!("current=0.1.7179\nmanifest={valid_manifest}\n")
            ),
            Err(UpdateError::InvalidState(_))
        ));
        assert!(matches!(
            UpdateCadence::from_record(
                policy,
                &format!(
                    "current=0.1.7179\nstaged=0.1.7181\nmanifest={valid_manifest}\n"
                )
            ),
            Err(UpdateError::InvalidState(_))
        ));
    }

    #[test]
    fn versions_parse_display_and_order_by_numeric_parts() {
        assert_eq!(
            EngineVersion::parse("0.1.7179"),
            Some(EngineVersion::new(0, 1, 7179))
        );
        assert_eq!(
            EngineVersion::parse(" v1.2.3 "),
            Some(EngineVersion::new(1, 2, 3))
        );
        assert_eq!(EngineVersion::parse("1.2"), None);
        assert_eq!(EngineVersion::parse("1.2.3.4"), None);
        assert_eq!(EngineVersion::parse("1.2.x"), None);
        assert_eq!(EngineVersion::new(0, 1, 7180).to_string(), "0.1.7180");
        assert!(EngineVersion::new(0, 1, 7180) > EngineVersion::new(0, 1, 7179));
        assert!(EngineVersion::new(0, 2, 0) > EngineVersion::new(0, 1, 9999));
        assert_eq!(UpdateChannel::parse("WORKING"), Some(UpdateChannel::Working));
        assert_eq!(UpdateChannel::parse("nope"), None);
    }

    #[test]
    fn policy_validates_intervals_and_rollback_budget() {
        assert!(UpdatePolicy::stable().validate().is_ok());
        assert!(UpdatePolicy::working().validate().is_ok());
        let mut bad = UpdatePolicy::stable();
        bad.min_interval_ms = 0;
        assert!(matches!(bad.validate(), Err(UpdateError::InvalidPolicy(_))));
        let mut bad = UpdatePolicy::stable();
        bad.max_interval_ms = bad.min_interval_ms - 1;
        assert!(matches!(bad.validate(), Err(UpdateError::InvalidPolicy(_))));
        let mut bad = UpdatePolicy::stable();
        bad.rollback_after_crashes = 0;
        assert!(matches!(bad.validate(), Err(UpdateError::InvalidPolicy(_))));
        assert!(UpdateCadence::new(bad, EngineVersion::new(0, 1, 0)).is_err());
    }

    #[test]
    fn cadence_checks_on_schedule_and_backs_off_on_failures() {
        let policy = UpdatePolicy::stable();
        let mut cadence =
            UpdateCadence::new(policy, EngineVersion::new(0, 1, 7179)).unwrap();
        assert!(cadence.is_check_due(1_000));
        assert_eq!(cadence.next_check_at_ms(1_000), 1_000);

        assert_eq!(cadence.record_check_failure(1_000), 48 * HOUR_MS);
        assert_eq!(cadence.consecutive_failures(), 1);
        assert!(!cadence.is_check_due(1_000 + 24 * HOUR_MS));
        assert!(cadence.is_check_due(1_000 + 48 * HOUR_MS));
        assert_eq!(cadence.next_check_at_ms(1_000 + 24 * HOUR_MS), 1_000 + 48 * HOUR_MS);

        assert_eq!(cadence.record_check_failure(1_000), 96 * HOUR_MS);
        assert_eq!(cadence.record_check_failure(1_000), 168 * HOUR_MS);
        assert_eq!(
            cadence.record_check_failure(1_000),
            168 * HOUR_MS,
            "the interval is capped at max_interval_ms"
        );

        let latest = EngineVersion::new(0, 1, 7180);
        assert_eq!(
            cadence.record_check(10_000, latest),
            UpdateStatus::Available(latest)
        );
        assert_eq!(cadence.consecutive_failures(), 0);
        assert_eq!(cadence.current_interval_ms(), 24 * HOUR_MS);
        assert_eq!(cadence.staged_version(), Some(latest));
        assert_eq!(
            cadence.record_check(20_000, EngineVersion::new(0, 1, 7178)),
            UpdateStatus::UpToDate
        );
        assert_eq!(cadence.record_check(20_000, latest), UpdateStatus::Available(latest));

        let working = UpdatePolicy::working();
        assert_eq!(working.min_interval_ms, HOUR_MS);
        assert_eq!(working.max_interval_ms, 24 * HOUR_MS);
    }

    #[test]
    fn activation_rolls_back_quarantines_and_skips_the_bad_build() {
        let mut cadence = UpdateCadence::new(
            UpdatePolicy::stable(),
            EngineVersion::new(0, 1, 7179),
        )
        .unwrap();
        let bad = EngineVersion::new(0, 1, 7180);
        assert_eq!(
            cadence.record_check(1_000, bad),
            UpdateStatus::Available(bad)
        );
        assert!(cadence.stage(EngineVersion::new(0, 1, 7179)).is_err());
        assert_eq!(cadence.activate(), Some(bad));
        assert_eq!(cadence.current_version(), bad);
        assert_eq!(cadence.previous_version(), Some(EngineVersion::new(0, 1, 7179)));

        assert_eq!(cadence.record_startup_crash(), None);
        assert_eq!(cadence.record_startup_crash(), None);
        assert_eq!(cadence.startup_crashes(), 2);
        assert_eq!(
            cadence.record_startup_crash(),
            Some(EngineVersion::new(0, 1, 7179))
        );
        assert_eq!(cadence.current_version(), EngineVersion::new(0, 1, 7179));
        assert!(cadence.is_quarantined(bad));
        assert_eq!(cadence.quarantined_versions(), vec![bad]);
        assert_eq!(cadence.staged_version(), None);
        assert_eq!(cadence.startup_crashes(), 0);

        assert_eq!(
            cadence.record_check(2_000, bad),
            UpdateStatus::UpToDate,
            "the quarantined build is not staged again"
        );
        assert!(cadence.stage(bad).is_err());
        let good = EngineVersion::new(0, 1, 7181);
        assert_eq!(
            cadence.record_check(3_000, good),
            UpdateStatus::Available(good)
        );

        assert_eq!(cadence.activate(), Some(good));
        cadence.mark_healthy();
        assert_eq!(cadence.previous_version(), None);
        assert_eq!(
            cadence.record_startup_crash(),
            None,
            "no rollback window after a healthy start"
        );
    }
}
