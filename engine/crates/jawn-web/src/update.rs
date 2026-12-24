//! Engine update cadence and rollback for `jawn-web` (A6).
//!
//! A host checks the release feed on the channel's cadence, stages a newer
//! engine build, activates it on restart, and rolls back when the new build
//! crashes repeatedly before proving healthy. A rolled-back build is
//! quarantined so the next check does not stage it again. This module is the
//! pure schedule and state machine; transport and file staging stay with the
//! host.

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
            UpdateError::NotNewer { current, candidate } => write!(
                f,
                "engine update {candidate} is not newer than {current}"
            ),
        }
    }
}

impl std::error::Error for UpdateError {}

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
        }
        UpdateStatus::Available(self.staged.unwrap_or(latest))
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
        self.startup_crashes = 0;
        Some(staged)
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
        self.startup_crashes = 0;
        Some(self.current)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
