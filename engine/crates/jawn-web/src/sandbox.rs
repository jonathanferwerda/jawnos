//! Guest-side sandbox checks and violation log for `jawn-web` (A6).
//!
//! A content process answers path, device, network and route-bridge questions
//! through one `SandboxAudit`, which applies its `SandboxProfile`, refuses
//! anything outside the profile and keeps a bounded log of the refusals for
//! the host log.

use std::fmt;

use crate::process::SandboxProfile;

/// Most violations kept pending at once (oldest dropped).
pub const MAX_SANDBOX_VIOLATIONS: usize = 64;

/// One sandbox operation the content process asked about.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SandboxAction {
    ReadPath(String),
    WritePath(String),
    Device(String),
    Network,
    RouteBridge,
}

impl fmt::Display for SandboxAction {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SandboxAction::ReadPath(path) => write!(f, "read {path}"),
            SandboxAction::WritePath(path) => write!(f, "write {path}"),
            SandboxAction::Device(device) => write!(f, "device {device}"),
            SandboxAction::Network => f.write_str("network access"),
            SandboxAction::RouteBridge => f.write_str("route bridge"),
        }
    }
}

/// A refused operation and why it was refused.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SandboxViolation {
    pub action: SandboxAction,
    pub reason: String,
}

impl SandboxViolation {
    pub fn line(&self) -> String {
        format!("{}: {}", self.action, self.reason)
    }
}

/// Checks against one sandbox profile and records refusals.
#[derive(Clone, Debug)]
pub struct SandboxAudit {
    profile: SandboxProfile,
    violations: Vec<SandboxViolation>,
    max_violations: usize,
}

impl SandboxAudit {
    pub fn new(profile: SandboxProfile) -> SandboxAudit {
        SandboxAudit::with_limit(profile, MAX_SANDBOX_VIOLATIONS)
    }

    pub fn with_limit(profile: SandboxProfile, max_violations: usize) -> SandboxAudit {
        SandboxAudit {
            profile,
            violations: Vec::new(),
            max_violations: max_violations.max(1),
        }
    }

    pub fn profile(&self) -> &SandboxProfile {
        &self.profile
    }

    pub fn allow_read(&mut self, path: &str) -> bool {
        if self.profile.allows_read_path(path) {
            return true;
        }
        self.deny(
            SandboxAction::ReadPath(path.to_string()),
            "path is outside the sandbox read roots",
        );
        false
    }

    pub fn allow_write(&mut self, path: &str) -> bool {
        if self.profile.allows_write_path(path) {
            return true;
        }
        self.deny(
            SandboxAction::WritePath(path.to_string()),
            "path is outside the sandbox write roots",
        );
        false
    }

    pub fn allow_device(&mut self, device: &str) -> bool {
        if self.profile.allows_device(device) {
            return true;
        }
        self.deny(
            SandboxAction::Device(device.to_string()),
            "device is not granted by the sandbox profile",
        );
        false
    }

    pub fn allow_network(&mut self) -> bool {
        if self.profile.allows_network() {
            return true;
        }
        self.deny(SandboxAction::Network, "network is disabled by the sandbox profile");
        false
    }

    pub fn allow_route_bridge(&mut self) -> bool {
        if self.profile.allows_route_bridge() {
            return true;
        }
        self.deny(
            SandboxAction::RouteBridge,
            "route bridge is refused for untrusted content",
        );
        false
    }

    pub fn violations(&self) -> &[SandboxViolation] {
        &self.violations
    }

    pub fn take_violations(&mut self) -> Vec<SandboxViolation> {
        std::mem::take(&mut self.violations)
    }

    pub fn clear_violations(&mut self) {
        self.violations.clear();
    }

    fn deny(&mut self, action: SandboxAction, reason: &str) {
        if self.violations.len() >= self.max_violations {
            self.violations.remove(0);
        }
        self.violations.push(SandboxViolation {
            action,
            reason: reason.to_string(),
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::process::{SandboxIsolation, SandboxLimits};

    fn kiosk_profile() -> SandboxProfile {
        SandboxProfile {
            name: "kiosk".to_string(),
            filesystem_read_roots: vec!["/assets".to_string()],
            filesystem_write_roots: vec!["/tmp/jawn".to_string()],
            network: false,
            devices: vec!["camera".to_string()],
            route_bridge: false,
            limits: SandboxLimits::unlimited(),
            isolation: SandboxIsolation::default(),
        }
    }

    #[test]
    fn audit_allows_profile_entries_and_records_refusals() {
        let mut audit = SandboxAudit::new(kiosk_profile());
        assert!(audit.allow_read("/assets/app.css"));
        assert!(audit.allow_read("/assets/./css/../img/a.png"));
        assert!(!audit.allow_read("/assets/../secret"));
        assert!(audit.allow_write("/tmp/jawn/out.bin"));
        assert!(!audit.allow_write("/tmp/other/out.bin"));
        assert!(audit.allow_device("camera"));
        assert!(!audit.allow_device("microphone"));
        assert!(!audit.allow_network());
        assert!(!audit.allow_route_bridge());
        assert_eq!(audit.violations().len(), 5);
        assert_eq!(
            audit.violations()[0].action,
            SandboxAction::ReadPath("/assets/../secret".to_string())
        );
        assert!(audit.violations()[0]
            .line()
            .contains("read /assets/../secret"));
        let taken = audit.take_violations();
        assert_eq!(taken.len(), 5);
        assert!(audit.violations().is_empty());
        audit.clear_violations();
    }

    #[test]
    fn first_party_allows_the_house_surface() {
        let mut audit = SandboxAudit::new(SandboxProfile::first_party());
        assert!(audit.allow_network());
        assert!(audit.allow_route_bridge());
        assert!(!audit.allow_device("camera"));
        assert_eq!(audit.violations().len(), 1);
        assert_eq!(audit.violations()[0].action, SandboxAction::Device("camera".into()));
    }

    #[test]
    fn violation_log_is_bounded_and_drops_the_oldest() {
        let mut audit = SandboxAudit::with_limit(kiosk_profile(), 2);
        assert!(!audit.allow_read("/one"));
        assert!(!audit.allow_read("/two"));
        assert!(!audit.allow_read("/three"));
        let violations = audit.violations();
        assert_eq!(violations.len(), 2);
        assert_eq!(
            violations[0].action,
            SandboxAction::ReadPath("/two".to_string())
        );
        assert_eq!(
            violations[1].action,
            SandboxAction::ReadPath("/three".to_string())
        );
    }
}
