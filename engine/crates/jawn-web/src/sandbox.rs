//! Guest-side sandbox checks and violation log for `jawn-web` (A6).
//!
//! A content process answers path, device, network and route-bridge questions
//! through one `SandboxAudit`, which applies its `SandboxProfile`, refuses
//! anything outside the profile and keeps a bounded log of the refusals for
//! the host log.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::process::SandboxProfile;
use crate::runtime::{JsError, JsRuntime, JsValue};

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

/// JavaScript shim exposing the page sandbox profile as `jawnosSandbox`.
pub const JAWNOS_SANDBOX_SHIM_JS: &str = r#"
(function () {
  globalThis.jawnosSandbox = {
    canRead: function (path) {
      return !!__jawn_sandbox_read(String(path));
    },
    canWrite: function (path) {
      return !!__jawn_sandbox_write(String(path));
    },
    canUseDevice: function (name) {
      return !!__jawn_sandbox_device(String(name));
    },
    canNetwork: function () {
      return !!__jawn_sandbox_network();
    },
    canRouteBridge: function () {
      return !!__jawn_sandbox_route_bridge();
    }
  };
})();
"#;

/// A cloneable handle over one `SandboxAudit` so page host functions and the
/// host share the same profile and violation log.
#[derive(Clone, Debug)]
pub struct SandboxBridge {
    audit: Arc<Mutex<SandboxAudit>>,
}

impl SandboxBridge {
    pub fn new(profile: SandboxProfile) -> SandboxBridge {
        SandboxBridge {
            audit: Arc::new(Mutex::new(SandboxAudit::new(profile))),
        }
    }

    pub fn with_audit(audit: SandboxAudit) -> SandboxBridge {
        SandboxBridge {
            audit: Arc::new(Mutex::new(audit)),
        }
    }

    fn lock(&self) -> MutexGuard<'_, SandboxAudit> {
        self.audit
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn profile(&self) -> SandboxProfile {
        self.lock().profile().clone()
    }

    /// Replace the profile and clear the pending violation log.
    pub fn set_profile(&self, profile: SandboxProfile) {
        *self.lock() = SandboxAudit::new(profile);
    }

    pub fn allow_read(&self, path: &str) -> bool {
        self.lock().allow_read(path)
    }

    pub fn allow_write(&self, path: &str) -> bool {
        self.lock().allow_write(path)
    }

    pub fn allow_device(&self, device: &str) -> bool {
        self.lock().allow_device(device)
    }

    pub fn allow_network(&self) -> bool {
        self.lock().allow_network()
    }

    pub fn allow_route_bridge(&self) -> bool {
        self.lock().allow_route_bridge()
    }

    pub fn violations(&self) -> Vec<SandboxViolation> {
        self.lock().violations().to_vec()
    }

    pub fn take_violations(&self) -> Vec<SandboxViolation> {
        self.lock().take_violations()
    }

    pub fn clear_violations(&self) {
        self.lock().clear_violations();
    }

    /// Register the `__jawn_sandbox_*` host functions and evaluate
    /// `JAWNOS_SANDBOX_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let bridge = self.clone();
        runtime.define_host_function(
            "__jawn_sandbox_read",
            Box::new(move |args| {
                let path = sandbox_string_arg(args.first(), "path")?;
                Ok(JsValue::Bool(bridge.allow_read(&path)))
            }),
        )?;
        let bridge = self.clone();
        runtime.define_host_function(
            "__jawn_sandbox_write",
            Box::new(move |args| {
                let path = sandbox_string_arg(args.first(), "path")?;
                Ok(JsValue::Bool(bridge.allow_write(&path)))
            }),
        )?;
        let bridge = self.clone();
        runtime.define_host_function(
            "__jawn_sandbox_device",
            Box::new(move |args| {
                let device = sandbox_string_arg(args.first(), "device")?;
                Ok(JsValue::Bool(bridge.allow_device(&device)))
            }),
        )?;
        let bridge = self.clone();
        runtime.define_host_function(
            "__jawn_sandbox_network",
            Box::new(move |_args| Ok(JsValue::Bool(bridge.allow_network()))),
        )?;
        let bridge = self.clone();
        runtime.define_host_function(
            "__jawn_sandbox_route_bridge",
            Box::new(move |_args| Ok(JsValue::Bool(bridge.allow_route_bridge()))),
        )?;
        runtime.eval(JAWNOS_SANDBOX_SHIM_JS)?;
        Ok(())
    }
}

fn sandbox_string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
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
    fn bridge_shares_the_audit_and_crosses_the_runtime_seam() {
        use crate::runtime::test_support::RecordingRuntime;

        let bridge = SandboxBridge::new(kiosk_profile());
        let clone = bridge.clone();
        assert!(!bridge.allow_read("/secret"));
        assert_eq!(clone.violations().len(), 1);
        assert!(bridge.allow_read("/assets/app.css"));
        let mut runtime = RecordingRuntime::new();
        bridge.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosSandbox")));
        assert_eq!(
            runtime
                .call_global("__jawn_sandbox_read", &["/assets/app.css".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_sandbox_device", &["microphone".into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(clone.violations().len(), 2);
        assert_eq!(
            runtime.call_global("__jawn_sandbox_route_bridge", &[]).unwrap(),
            JsValue::Bool(false)
        );
        bridge.set_profile(SandboxProfile::first_party());
        assert!(bridge.violations().is_empty());
        assert_eq!(
            runtime.call_global("__jawn_sandbox_route_bridge", &[]).unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime.call_global("__jawn_sandbox_network", &[]).unwrap(),
            JsValue::Bool(true)
        );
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
