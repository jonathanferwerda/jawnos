//! Permission broker for `jawn-web` (A6).
//!
//! Browser APIs that need a person's consent (camera, microphone, display
//! capture, clipboard, notifications, location, file picker, WebAuthn) ask the
//! host through one broker. The house default for untrusted page content is
//! deny unless the policy prompts and the request carries a user gesture; a
//! decision belongs to one origin and one capability, and a person can grant,
//! deny or forget it.

use std::collections::BTreeMap;
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Permission {
    Camera,
    Microphone,
    DisplayCapture,
    ClipboardRead,
    ClipboardWrite,
    Notifications,
    Location,
    FilePicker,
    WebAuthn,
}

impl Permission {
    pub fn as_str(&self) -> &'static str {
        match self {
            Permission::Camera => "camera",
            Permission::Microphone => "microphone",
            Permission::DisplayCapture => "display-capture",
            Permission::ClipboardRead => "clipboard-read",
            Permission::ClipboardWrite => "clipboard-write",
            Permission::Notifications => "notifications",
            Permission::Location => "location",
            Permission::FilePicker => "file-picker",
            Permission::WebAuthn => "webauthn",
        }
    }

    pub fn parse(value: &str) -> Option<Permission> {
        match value.trim().to_ascii_lowercase().as_str() {
            "camera" => Some(Permission::Camera),
            "microphone" => Some(Permission::Microphone),
            "display-capture" | "displaycapture" => Some(Permission::DisplayCapture),
            "clipboard-read" | "clipboard_read" => Some(Permission::ClipboardRead),
            "clipboard-write" | "clipboard_write" => Some(Permission::ClipboardWrite),
            "notifications" => Some(Permission::Notifications),
            "location" | "geolocation" => Some(Permission::Location),
            "file-picker" | "filepicker" => Some(Permission::FilePicker),
            "webauthn" | "credentials" => Some(Permission::WebAuthn),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PermissionDecision {
    Allow,
    Deny,
    Prompt,
}

impl PermissionDecision {
    pub fn as_str(&self) -> &'static str {
        match self {
            PermissionDecision::Allow => "allow",
            PermissionDecision::Deny => "deny",
            PermissionDecision::Prompt => "prompt",
        }
    }

    pub fn parse(value: &str) -> Option<PermissionDecision> {
        match value.trim().to_ascii_lowercase().as_str() {
            "allow" | "granted" => Some(PermissionDecision::Allow),
            "deny" | "denied" => Some(PermissionDecision::Deny),
            "prompt" | "ask" => Some(PermissionDecision::Prompt),
            _ => None,
        }
    }
}

/// The policy side of the broker: which permissions a page class gets, and
/// whether a `Prompt` needs a user gesture before the host shows a prompt.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PermissionPolicy {
    pub default: PermissionDecision,
    pub always_allow: Vec<Permission>,
    pub always_deny: Vec<Permission>,
    pub prompt_requires_gesture: bool,
}

impl Default for PermissionPolicy {
    fn default() -> PermissionPolicy {
        PermissionPolicy::house_untrusted()
    }
}

impl PermissionPolicy {
    /// Arbitrary web content: deny by default, WebAuthn allowed through the
    /// house seam, and prompts only from a user gesture.
    pub fn house_untrusted() -> PermissionPolicy {
        PermissionPolicy {
            default: PermissionDecision::Deny,
            always_allow: vec![Permission::WebAuthn],
            always_deny: Vec::new(),
            prompt_requires_gesture: true,
        }
    }

    /// First-party Manager pages: prompts for capture/clipboard, common house
    /// actions allowed without a prompt.
    pub fn first_party() -> PermissionPolicy {
        PermissionPolicy {
            default: PermissionDecision::Prompt,
            always_allow: vec![
                Permission::ClipboardRead,
                Permission::ClipboardWrite,
                Permission::Notifications,
                Permission::FilePicker,
            ],
            always_deny: Vec::new(),
            prompt_requires_gesture: false,
        }
    }

    pub fn decide(&self, permission: Permission, user_gesture: bool) -> PermissionDecision {
        if self.always_deny.contains(&permission) {
            return PermissionDecision::Deny;
        }
        if self.always_allow.contains(&permission) {
            return PermissionDecision::Allow;
        }
        if self.prompt_requires_gesture
            && self.default == PermissionDecision::Prompt
            && !user_gesture
        {
            return PermissionDecision::Deny;
        }
        self.default
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PermissionRequest {
    pub origin: String,
    pub permission: Permission,
    pub decision: PermissionDecision,
    pub user_gesture: bool,
    pub stored: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum PermissionError {
    InvalidOrigin(String),
    InvalidDecision(PermissionDecision),
}

impl fmt::Display for PermissionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PermissionError::InvalidOrigin(origin) => write!(f, "invalid permission origin: {origin}"),
            PermissionError::InvalidDecision(decision) => {
                write!(f, "permission decisions are allow or deny, not {}", decision.as_str())
            }
        }
    }
}

impl std::error::Error for PermissionError {}

#[derive(Clone, Debug, Default)]
pub struct PermissionBroker {
    decisions: BTreeMap<(String, Permission), PermissionDecision>,
    requests: Vec<PermissionRequest>,
}

impl PermissionBroker {
    pub fn new() -> PermissionBroker {
        PermissionBroker::default()
    }

    /// Resolve a request. A stored decision wins; otherwise the policy decides
    /// (with the gesture rule) and the attempt is recorded.
    pub fn request(
        &mut self,
        origin: &str,
        permission: Permission,
        policy: &PermissionPolicy,
        user_gesture: bool,
    ) -> PermissionDecision {
        let key = (origin.to_string(), permission);
        if let Some(decision) = self.decisions.get(&key) {
            let decision = *decision;
            self.requests.push(PermissionRequest {
                origin: origin.to_string(),
                permission,
                decision,
                user_gesture,
                stored: true,
            });
            return decision;
        }
        let decision = policy.decide(permission, user_gesture);
        self.requests.push(PermissionRequest {
            origin: origin.to_string(),
            permission,
            decision,
            user_gesture,
            stored: false,
        });
        decision
    }

    /// Store a person's allow/deny decision for one origin and permission.
    pub fn decide(
        &mut self,
        origin: &str,
        permission: Permission,
        decision: PermissionDecision,
    ) -> Result<(), PermissionError> {
        if origin.trim().is_empty() {
            return Err(PermissionError::InvalidOrigin(origin.to_string()));
        }
        match decision {
            PermissionDecision::Allow | PermissionDecision::Deny => {
                self.decisions.insert((origin.to_string(), permission), decision);
                Ok(())
            }
            PermissionDecision::Prompt => Err(PermissionError::InvalidDecision(decision)),
        }
    }

    pub fn decision(&self, origin: &str, permission: Permission) -> Option<PermissionDecision> {
        self.decisions
            .get(&(origin.to_string(), permission))
            .copied()
    }

    pub fn forget(&mut self, origin: &str, permission: Permission) -> bool {
        self.decisions
            .remove(&(origin.to_string(), permission))
            .is_some()
    }

    pub fn clear_origin(&mut self, origin: &str) -> usize {
        let before = self.decisions.len();
        self.decisions.retain(|(key_origin, _), _| key_origin != origin);
        before - self.decisions.len()
    }

    pub fn clear(&mut self) {
        self.decisions.clear();
    }

    pub fn requests(&self) -> &[PermissionRequest] {
        &self.requests
    }

    pub fn decisions(&self) -> Vec<(String, Permission, PermissionDecision)> {
        self.decisions
            .iter()
            .map(|((origin, permission), decision)| (origin.clone(), *permission, *decision))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn untrusted_policy_denies_by_default_and_prompts_need_a_gesture() {
        let policy = PermissionPolicy::house_untrusted();
        let mut broker = PermissionBroker::new();
        assert_eq!(
            broker.request("https://example.test", Permission::Camera, &policy, false),
            PermissionDecision::Deny
        );
        assert_eq!(
            broker.request("https://example.test", Permission::Camera, &policy, true),
            PermissionDecision::Deny
        );
        assert_eq!(
            broker.request("https://example.test", Permission::WebAuthn, &policy, false),
            PermissionDecision::Allow
        );
        let requested = broker.requests();
        assert_eq!(requested.len(), 3);
        assert!(!requested[0].stored);
        assert!(requested[0].user_gesture == false);

        let prompt_policy = PermissionPolicy {
            default: PermissionDecision::Prompt,
            always_allow: Vec::new(),
            always_deny: Vec::new(),
            prompt_requires_gesture: true,
        };
        assert_eq!(
            prompt_policy.decide(Permission::Microphone, false),
            PermissionDecision::Deny
        );
        assert_eq!(
            prompt_policy.decide(Permission::Microphone, true),
            PermissionDecision::Prompt
        );
    }

    #[test]
    fn first_party_policy_allows_house_actions_and_gates_stored_decisions() {
        let policy = PermissionPolicy::first_party();
        let mut broker = PermissionBroker::new();
        assert_eq!(
            broker.request("https://house.test", Permission::ClipboardRead, &policy, false),
            PermissionDecision::Allow
        );
        assert_eq!(
            broker.request("https://house.test", Permission::Camera, &policy, false),
            PermissionDecision::Prompt
        );
        broker
            .decide(
                "https://house.test",
                Permission::Camera,
                PermissionDecision::Deny,
            )
            .unwrap();
        assert_eq!(
            broker.request("https://house.test", Permission::Camera, &policy, true),
            PermissionDecision::Deny
        );
        assert!(broker.requests().last().unwrap().stored);
        assert_eq!(
            broker.decision("https://house.test", Permission::Camera),
            Some(PermissionDecision::Deny)
        );

        broker
            .decide("", Permission::Camera, PermissionDecision::Allow)
            .unwrap_err();
        assert!(matches!(
            broker.decide(
                "https://house.test",
                Permission::Camera,
                PermissionDecision::Prompt
            ),
            Err(PermissionError::InvalidDecision(_))
        ));
        assert!(broker.forget("https://house.test", Permission::Camera));
        assert!(!broker.forget("https://house.test", Permission::Camera));
        broker
            .decide("https://a.test", Permission::Notifications, PermissionDecision::Allow)
            .unwrap();
        broker
            .decide("https://b.test", Permission::Notifications, PermissionDecision::Allow)
            .unwrap();
        assert_eq!(broker.clear_origin("https://a.test"), 1);
        assert_eq!(broker.decisions().len(), 1);
        broker.clear();
        assert!(broker.decisions().is_empty());
    }

    #[test]
    fn permission_names_parse_for_host_and_ui_records() {
        assert_eq!(Permission::parse("camera"), Some(Permission::Camera));
        assert_eq!(
            Permission::parse(" CLIPBOARD-READ "),
            Some(Permission::ClipboardRead)
        );
        assert_eq!(Permission::parse("geolocation"), Some(Permission::Location));
        assert_eq!(Permission::parse("bogus"), None);
        assert_eq!(Permission::Camera.as_str(), "camera");
        assert_eq!(PermissionDecision::parse("granted"), Some(PermissionDecision::Allow));
        assert_eq!(PermissionDecision::Deny.as_str(), "deny");
    }
}
