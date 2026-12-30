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
use std::sync::{Arc, Mutex, MutexGuard};

use crate::rtc::{CaptureConstraints, CaptureGrant, CaptureKind, RtcError};
use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::timers::HouseClock;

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
    InvalidStoredDecision(String),
    Io(String),
    PromptNotFound(u64),
    PromptExpired(u64),
}

impl fmt::Display for PermissionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PermissionError::InvalidOrigin(origin) => write!(f, "invalid permission origin: {origin}"),
            PermissionError::InvalidDecision(decision) => {
                write!(f, "permission decisions are allow or deny, not {}", decision.as_str())
            }
            PermissionError::InvalidStoredDecision(message) => {
                write!(f, "invalid stored permission decision: {message}")
            }
            PermissionError::Io(message) => {
                write!(f, "permission decision storage error: {message}")
            }
            PermissionError::PromptNotFound(id) => write!(f, "permission prompt {id} is not pending"),
            PermissionError::PromptExpired(id) => {
                write!(f, "permission prompt {id} expired before an answer")
            }
        }
    }
}

impl std::error::Error for PermissionError {}

/// How long a pending permission prompt waits for an answer before expiry.
pub const DEFAULT_PROMPT_TIMEOUT_MS: u64 = 120_000;

/// One prompt waiting for a person's answer (the host's dialog record).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PermissionPrompt {
    pub id: u64,
    pub origin: String,
    pub permission: Permission,
    pub user_gesture: bool,
    pub expires_at_ms: u64,
}

#[derive(Debug)]
struct BrokerState {
    decisions: BTreeMap<(String, Permission), PermissionDecision>,
    requests: Vec<PermissionRequest>,
    prompts: Vec<PermissionPrompt>,
    next_prompt_id: u64,
    prompt_timeout_ms: u64,
}

impl Default for BrokerState {
    fn default() -> BrokerState {
        BrokerState {
            decisions: BTreeMap::new(),
            requests: Vec::new(),
            prompts: Vec::new(),
            next_prompt_id: 1,
            prompt_timeout_ms: DEFAULT_PROMPT_TIMEOUT_MS,
        }
    }
}

/// Per-page permission broker; clones share the same state so host functions
/// and the host dialog see one set of decisions and prompts.
#[derive(Clone, Debug)]
pub struct PermissionBroker {
    inner: Arc<Mutex<BrokerState>>,
}

impl Default for PermissionBroker {
    fn default() -> PermissionBroker {
        PermissionBroker {
            inner: Arc::new(Mutex::new(BrokerState::default())),
        }
    }
}

impl PermissionBroker {
    pub fn new() -> PermissionBroker {
        PermissionBroker::default()
    }

    fn lock(&self) -> MutexGuard<'_, BrokerState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn set_prompt_timeout_ms(&self, timeout_ms: u64) {
        self.lock().prompt_timeout_ms = timeout_ms;
    }

    pub fn prompt_timeout_ms(&self) -> u64 {
        self.lock().prompt_timeout_ms
    }

    /// Resolve a request and, when the policy says `Prompt`, queue one
    /// pending prompt for the host's dialog (deduplicated per origin and
    /// permission). The prompt expires after `prompt_timeout_ms`.
    pub fn request_with_prompt(
        &self,
        origin: &str,
        permission: Permission,
        policy: &PermissionPolicy,
        user_gesture: bool,
        now_ms: u64,
    ) -> PermissionDecision {
        let origin = permission_origin(origin);
        let mut state = self.lock();
        let decision = Self::decide_request(&mut state, &origin, permission, policy, user_gesture);
        if decision != PermissionDecision::Prompt {
            return decision;
        }
        let timeout_ms = state.prompt_timeout_ms;
        if let Some(existing) = state
            .prompts
            .iter_mut()
            .find(|prompt| prompt.origin.as_str() == origin.as_str() && prompt.permission == permission)
        {
            if existing.expires_at_ms <= now_ms {
                existing.expires_at_ms = now_ms.saturating_add(timeout_ms);
            }
            return decision;
        }
        let id = state.next_prompt_id.max(1);
        state.next_prompt_id = id.wrapping_add(1).max(1);
        state.prompts.push(PermissionPrompt {
            id,
            origin: origin.clone(),
            permission,
            user_gesture,
            expires_at_ms: now_ms.saturating_add(timeout_ms),
        });
        decision
    }

    pub fn prompts(&self) -> Vec<PermissionPrompt> {
        self.lock().prompts.clone()
    }

    pub fn prompt_for(&self, origin: &str, permission: Permission) -> Option<PermissionPrompt> {
        let origin = permission_origin(origin);
        self.lock()
            .prompts
            .iter()
            .find(|prompt| prompt.origin.as_str() == origin.as_str() && prompt.permission == permission)
            .cloned()
    }

    /// Answer a pending prompt: `Allow`/`Deny` stores the decision for the
    /// origin and permission and returns the pair; `Prompt` is refused.
    pub fn answer_prompt(
        &self,
        id: u64,
        decision: PermissionDecision,
        now_ms: u64,
    ) -> Result<(String, Permission), PermissionError> {
        let mut state = self.lock();
        let Some(index) = state.prompts.iter().position(|prompt| prompt.id == id) else {
            return Err(PermissionError::PromptNotFound(id));
        };
        let prompt = state.prompts.remove(index);
        if prompt.expires_at_ms <= now_ms {
            return Err(PermissionError::PromptExpired(id));
        }
        match decision {
            PermissionDecision::Allow | PermissionDecision::Deny => {
                state
                    .decisions
                    .insert((prompt.origin.clone(), prompt.permission), decision);
                Ok((prompt.origin, prompt.permission))
            }
            PermissionDecision::Prompt => {
                state.prompts.insert(index, prompt);
                Err(PermissionError::InvalidDecision(decision))
            }
        }
    }

    /// Drop prompts whose timeout passed; the host treats each as denied for
    /// that request (no permanent decision is stored) and the timeout is
    /// recorded as a denied request.
    pub fn expire_prompts(&self, now_ms: u64) -> Vec<PermissionPrompt> {
        let mut state = self.lock();
        let mut expired = Vec::new();
        let existing = std::mem::take(&mut state.prompts);
        let mut keep = Vec::with_capacity(existing.len());
        for prompt in existing {
            if prompt.expires_at_ms <= now_ms {
                state.requests.push(PermissionRequest {
                    origin: prompt.origin.clone(),
                    permission: prompt.permission,
                    decision: PermissionDecision::Deny,
                    user_gesture: prompt.user_gesture,
                    stored: false,
                });
                expired.push(prompt);
            } else {
                keep.push(prompt);
            }
        }
        state.prompts = keep;
        expired
    }

    pub fn clear_prompts(&self) -> usize {
        let mut state = self.lock();
        let before = state.prompts.len();
        state.prompts.clear();
        before
    }

    fn decide_request(
        state: &mut BrokerState,
        origin: &str,
        permission: Permission,
        policy: &PermissionPolicy,
        user_gesture: bool,
    ) -> PermissionDecision {
        let origin = permission_origin(origin);
        let key = (origin.clone(), permission);
        if let Some(decision) = state.decisions.get(&key) {
            let decision = *decision;
            state.requests.push(PermissionRequest {
                origin,
                permission,
                decision,
                user_gesture,
                stored: true,
            });
            return decision;
        }
        let decision = policy.decide(permission, user_gesture);
        state.requests.push(PermissionRequest {
            origin,
            permission,
            decision,
            user_gesture,
            stored: false,
        });
        decision
    }

    /// Resolve a request. A stored decision wins; otherwise the policy decides
    /// (with the gesture rule) and the attempt is recorded.
    pub fn request(
        &self,
        origin: &str,
        permission: Permission,
        policy: &PermissionPolicy,
        user_gesture: bool,
    ) -> PermissionDecision {
        let mut state = self.lock();
        Self::decide_request(&mut state, origin, permission, policy, user_gesture)
    }

    /// Answer the permission's current state without recording a request or
    /// queuing a prompt (used by `navigator.permissions.query`).
    pub fn check(
        &self,
        origin: &str,
        permission: Permission,
        policy: &PermissionPolicy,
        user_gesture: bool,
    ) -> PermissionDecision {
        let origin = permission_origin(origin);
        let state = self.lock();
        if let Some(decision) = state.decisions.get(&(origin, permission)).copied() {
            return decision;
        }
        policy.decide(permission, user_gesture)
    }

    /// Store a person's allow/deny decision for one origin and permission.
    pub fn decide(
        &self,
        origin: &str,
        permission: Permission,
        decision: PermissionDecision,
    ) -> Result<(), PermissionError> {
        let origin = permission_origin(origin);
        if origin.is_empty() {
            return Err(PermissionError::InvalidOrigin(origin));
        }
        match decision {
            PermissionDecision::Allow | PermissionDecision::Deny => {
                self.lock()
                    .decisions
                    .insert((origin, permission), decision);
                Ok(())
            }
            PermissionDecision::Prompt => Err(PermissionError::InvalidDecision(decision)),
        }
    }

    pub fn decision(&self, origin: &str, permission: Permission) -> Option<PermissionDecision> {
        let origin = permission_origin(origin);
        self.lock()
            .decisions
            .get(&(origin, permission))
            .copied()
    }

    pub fn forget(&self, origin: &str, permission: Permission) -> bool {
        let origin = permission_origin(origin);
        self.lock().decisions.remove(&(origin, permission)).is_some()
    }

    pub fn clear_origin(&self, origin: &str) -> usize {
        let origin = permission_origin(origin);
        let mut state = self.lock();
        let before = state.decisions.len();
        state
            .decisions
            .retain(|(key_origin, _), _| key_origin != &origin);
        before - state.decisions.len()
    }

    pub fn clear(&self) {
        self.lock().decisions.clear();
    }

    pub fn requests(&self) -> Vec<PermissionRequest> {
        self.lock().requests.clone()
    }

    pub fn decisions(&self) -> Vec<(String, Permission, PermissionDecision)> {
        self.lock()
            .decisions
            .iter()
            .map(|((origin, permission), decision)| (origin.clone(), *permission, *decision))
            .collect()
    }

    /// Serialise stored allow/deny decisions as sorted `origin permission
    /// decision` lines for persistence; prompts and the request log are not
    /// stored.
    pub fn export_decisions(&self) -> String {
        let state = self.lock();
        let mut out = String::new();
        for ((origin, permission), decision) in &state.decisions {
            out.push_str(origin);
            out.push(' ');
            out.push_str(permission.as_str());
            out.push(' ');
            out.push_str(decision.as_str());
            out.push('\n');
        }
        out
    }

    /// Load stored decisions from `origin permission decision` lines, keeping
    /// existing decisions. Any malformed line refuses the whole import and
    /// leaves the decisions unchanged.
    pub fn import_decisions(&self, text: &str) -> Result<usize, PermissionError> {
        let mut parsed = Vec::new();
        for (index, line) in text.lines().enumerate() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let mut fields = line.split_whitespace();
            let (Some(origin), Some(permission), Some(decision)) =
                (fields.next(), fields.next(), fields.next())
            else {
                return Err(PermissionError::InvalidStoredDecision(format!(
                    "line {}: expected origin permission decision",
                    index + 1
                )));
            };
            if fields.next().is_some() {
                return Err(PermissionError::InvalidStoredDecision(format!(
                    "line {}: too many fields",
                    index + 1
                )));
            }
            let permission = Permission::parse(permission).ok_or_else(|| {
                PermissionError::InvalidStoredDecision(format!(
                    "line {}: unknown permission {permission:?}",
                    index + 1
                ))
            })?;
            let decision = PermissionDecision::parse(decision).ok_or_else(|| {
                PermissionError::InvalidStoredDecision(format!(
                    "line {}: unknown decision {decision:?}",
                    index + 1
                ))
            })?;
            match decision {
                PermissionDecision::Allow | PermissionDecision::Deny => {}
                PermissionDecision::Prompt => {
                    return Err(PermissionError::InvalidStoredDecision(format!(
                        "line {}: stored decisions are allow or deny, not prompt",
                        index + 1
                    )));
                }
            }
            let origin = permission_origin(origin);
            if origin.is_empty() {
                return Err(PermissionError::InvalidStoredDecision(format!(
                    "line {}: empty origin",
                    index + 1
                )));
            }
            parsed.push(((origin, permission), decision));
        }
        let mut state = self.lock();
        for (key, decision) in &parsed {
            state.decisions.insert(key.clone(), *decision);
        }
        Ok(parsed.len())
    }

    /// Save stored decisions to `path` atomically: write a sibling temporary
    /// file and rename it into place. Returns the number of decisions written.
    pub fn save_to_file(&self, path: &std::path::Path) -> Result<usize, PermissionError> {
        let decisions = self.export_decisions();
        let mut temp = path.as_os_str().to_os_string();
        temp.push(format!(".tmp.{}", std::process::id()));
        let temp = std::path::PathBuf::from(temp);
        std::fs::write(&temp, decisions.as_bytes())
            .map_err(|error| PermissionError::Io(error.to_string()))?;
        if let Err(error) = std::fs::rename(&temp, path) {
            let _ = std::fs::remove_file(&temp);
            return Err(PermissionError::Io(error.to_string()));
        }
        Ok(self.lock().decisions.len())
    }

    /// Load decisions from `path`, keeping existing decisions; malformed lines
    /// refuse the whole file and missing/unreadable files are `Io`.
    pub fn load_from_file(&self, path: &std::path::Path) -> Result<usize, PermissionError> {
        let text = std::fs::read_to_string(path)
            .map_err(|error| PermissionError::Io(error.to_string()))?;
        self.import_decisions(&text)
    }

    /// Register the `__jawn_permission_*` host functions for `origin` under
    /// `policy` (read through `clock`) and evaluate
    /// `JAWNOS_PERMISSIONS_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        origin: &str,
        policy: &PermissionPolicy,
        clock: &HouseClock,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let broker = self.clone();
        let scope_origin = origin.to_string();
        let request_policy = policy.clone();
        let request_clock = clock.clone();
        runtime.define_host_function(
            "__jawn_permission_request",
            Box::new(move |args| {
                let name = string_arg(args.first(), "permission name")?;
                let permission = Permission::parse(&name)
                    .ok_or_else(|| JsError::new(format!("unknown permission {name:?}")))?;
                let user_gesture = bool_arg(args.get(1));
                let decision = broker.request_with_prompt(
                    &scope_origin,
                    permission,
                    &request_policy,
                    user_gesture,
                    request_clock.now_ms(),
                );
                Ok(JsValue::String(decision.as_str().to_string()))
            }),
        )?;
        let broker = self.clone();
        let scope_origin = origin.to_string();
        let query_policy = policy.clone();
        runtime.define_host_function(
            "__jawn_permission_query",
            Box::new(move |args| {
                let name = string_arg(args.first(), "permission name")?;
                let permission = Permission::parse(&name)
                    .ok_or_else(|| JsError::new(format!("unknown permission {name:?}")))?;
                let user_gesture = bool_arg(args.get(1));
                let decision = broker.check(&scope_origin, permission, &query_policy, user_gesture);
                Ok(JsValue::String(decision.as_str().to_string()))
            }),
        )?;
        runtime.eval(JAWNOS_PERMISSIONS_SHIM_JS)?;
        Ok(())
    }
}

/// Per-origin host capture grant: the permission broker's decision behind
/// `navigator.mediaDevices.getUserMedia` (Camera and Microphone) and
/// `getDisplayMedia` (DisplayCapture). A `Prompt` is queued for the host
/// dialog and treated as a refusal for this request until a person answers.
#[derive(Debug)]
pub struct PermissionCaptureGrant {
    pub origin: String,
    pub policy: PermissionPolicy,
    pub broker: PermissionBroker,
    pub clock: HouseClock,
}

impl PermissionCaptureGrant {
    pub fn new(
        origin: &str,
        policy: PermissionPolicy,
        broker: PermissionBroker,
        clock: HouseClock,
    ) -> PermissionCaptureGrant {
        PermissionCaptureGrant {
            origin: permission_origin(origin),
            policy,
            broker,
            clock,
        }
    }

    /// Resolve the capture permissions this request needs and record each
    /// decision through the broker.
    pub fn authorize_capture(
        &self,
        kind: CaptureKind,
        constraints: &CaptureConstraints,
    ) -> Result<(), RtcError> {
        let mut required = Vec::new();
        match kind {
            CaptureKind::UserMedia => {
                if constraints.audio {
                    required.push(Permission::Microphone);
                }
                if constraints.video {
                    required.push(Permission::Camera);
                }
            }
            CaptureKind::DisplayMedia => {
                if constraints.audio || constraints.video {
                    required.push(Permission::DisplayCapture);
                }
            }
        }
        let now_ms = self.clock.now_ms();
        let mut all_allowed = true;
        for permission in required {
            let decision = self.broker.request_with_prompt(
                &self.origin,
                permission,
                &self.policy,
                false,
                now_ms,
            );
            if decision != PermissionDecision::Allow {
                all_allowed = false;
            }
        }
        if all_allowed {
            Ok(())
        } else {
            Err(RtcError::CaptureDenied(kind.as_str().to_string()))
        }
    }
}

impl CaptureGrant for PermissionCaptureGrant {
    fn authorize(
        &self,
        kind: CaptureKind,
        constraints: &CaptureConstraints,
    ) -> Result<(), RtcError> {
        self.authorize_capture(kind, constraints)
    }
}

/// Canonical origin key for permission decisions: the parsed URL origin when
/// the input is a URL, otherwise the trimmed lower-case string.
fn permission_origin(origin: &str) -> String {
    crate::storage::origin_of(origin).unwrap_or_else(|| origin.trim().to_ascii_lowercase())
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

fn bool_arg(value: Option<&JsValue>) -> bool {
    match value {
        Some(JsValue::Bool(value)) => *value,
        Some(JsValue::Number(value)) => *value != 0.0,
        _ => false,
    }
}

/// JavaScript shim exposing `navigator.permissions.query` and the house
/// `jawnosPermissions.request` helper over the permission host functions.
pub const JAWNOS_PERMISSIONS_SHIM_JS: &str = r#"
(function () {
  function nameOf(options) {
    if (typeof options === "string") { return options; }
    if (options && typeof options === "object" && typeof options.name === "string") {
      return options.name;
    }
    return "";
  }
  function stateOf(decision) {
    if (decision === "allow") { return "granted"; }
    if (decision === "deny") { return "denied"; }
    return "prompt";
  }
  if (typeof globalThis.navigator === "undefined" || globalThis.navigator === null) {
    globalThis.navigator = {};
  }
  globalThis.navigator.permissions = {
    query: function (descriptor) {
      try {
        var decision = String(__jawn_permission_query(nameOf(descriptor), false));
        return Promise.resolve({ state: stateOf(decision) });
      } catch (error) {
        return Promise.reject(error);
      }
    }
  };
  globalThis.jawnosPermissions = {
    request: function (name, gesture) {
      return String(__jawn_permission_request(String(name), !!gesture));
    },
    query: function (name, gesture) {
      return String(__jawn_permission_query(String(name), !!gesture));
    }
  };
})();
"#;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn untrusted_policy_denies_by_default_and_prompts_need_a_gesture() {
        let policy = PermissionPolicy::house_untrusted();
        let broker = PermissionBroker::new();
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
        let broker = PermissionBroker::new();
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
    fn prompts_queue_dedupe_answer_store_and_expire() {
        let policy = PermissionPolicy::first_party();
        let broker = PermissionBroker::new();
        broker.set_prompt_timeout_ms(500);
        assert_eq!(
            broker.request_with_prompt(
                "https://house.test",
                Permission::Camera,
                &policy,
                false,
                100
            ),
            PermissionDecision::Prompt
        );
        assert_eq!(broker.prompts().len(), 1);
        let prompt = broker.prompts()[0].clone();
        assert_eq!(prompt.id, 1);
        assert_eq!(prompt.expires_at_ms, 600);
        assert_eq!(
            broker.prompt_for("https://house.test", Permission::Camera),
            Some(prompt.clone())
        );

        // A repeat request for the same origin and permission reuses the prompt.
        assert_eq!(
            broker.request_with_prompt(
                "https://house.test",
                Permission::Camera,
                &policy,
                true,
                110
            ),
            PermissionDecision::Prompt
        );
        assert_eq!(broker.prompts().len(), 1);

        // Answering stores the decision and clears the prompt.
        assert_eq!(
            broker
                .answer_prompt(prompt.id, PermissionDecision::Allow, 120)
                .unwrap(),
            ("https://house.test".to_string(), Permission::Camera)
        );
        assert!(broker.prompts().is_empty());
        assert_eq!(
            broker.decision("https://house.test", Permission::Camera),
            Some(PermissionDecision::Allow)
        );
        assert_eq!(
            broker.request_with_prompt(
                "https://house.test",
                Permission::Camera,
                &policy,
                false,
                130
            ),
            PermissionDecision::Allow,
            "stored decisions skip the prompt"
        );

        // A Prompt answer is refused and keeps the prompt; unknown ids error.
        assert_eq!(
            broker.request_with_prompt(
                "https://house.test",
                Permission::Microphone,
                &policy,
                true,
                200
            ),
            PermissionDecision::Prompt
        );
        let mic = broker
            .prompt_for("https://house.test", Permission::Microphone)
            .unwrap()
            .clone();
        assert!(matches!(
            broker.answer_prompt(mic.id, PermissionDecision::Prompt, 210),
            Err(PermissionError::InvalidDecision(_))
        ));
        assert!(matches!(
            broker.answer_prompt(999, PermissionDecision::Deny, 210),
            Err(PermissionError::PromptNotFound(999))
        ));

        // Timeout removes the prompt; answering it later is an expired error.
        let expired = broker.expire_prompts(710);
        assert_eq!(expired.len(), 1);
        assert!(broker.prompts().is_empty());
        assert!(broker
            .decision("https://house.test", Permission::Microphone)
            .is_none(),
            "timeout does not store a permanent decision");
        broker
            .request_with_prompt(
                "https://house.test",
                Permission::Microphone,
                &policy,
                true,
                800,
            );
        let fresh = broker.prompts()[0].clone();
        assert!(matches!(
            broker.answer_prompt(fresh.id, PermissionDecision::Deny, 2000),
            Err(PermissionError::PromptExpired(_))
        ));
        assert_eq!(broker.clear_prompts(), 0);
    }

    #[test]
    fn decisions_export_and_import_round_trip_and_reject_bad_lines() {
        let broker = PermissionBroker::new();
        broker
            .decide(
                "https://a.test",
                Permission::Camera,
                PermissionDecision::Allow,
            )
            .unwrap();
        broker
            .decide(
                "https://b.test",
                Permission::Microphone,
                PermissionDecision::Deny,
            )
            .unwrap();
        let exported = broker.export_decisions();
        assert!(exported.contains("https://a.test camera allow"));
        assert!(exported.contains("https://b.test microphone deny"));

        let restored = PermissionBroker::new();
        assert_eq!(restored.import_decisions(&exported).unwrap(), 2);
        assert_eq!(
            restored.decision("https://a.test", Permission::Camera),
            Some(PermissionDecision::Allow)
        );
        assert_eq!(
            restored.decision("https://b.test", Permission::Microphone),
            Some(PermissionDecision::Deny)
        );
        // Comments and blank lines are ignored; re-import overwrites by key.
        assert_eq!(
            restored
                .import_decisions("# saved\n\nhttps://a.test camera deny\n")
                .unwrap(),
            1
        );
        assert_eq!(
            restored.decision("https://a.test", Permission::Camera),
            Some(PermissionDecision::Deny)
        );
        // A malformed line refuses the whole import without changing state.
        for bad in [
            "https://a.test camera",
            "https://a.test camera allow extra",
            "https://a.test bogus allow",
            "https://a.test camera maybe",
            "https://a.test camera prompt",
        ] {
            let error = restored.import_decisions(bad).unwrap_err();
            assert!(matches!(error, PermissionError::InvalidStoredDecision(_)));
        }
        assert_eq!(
            restored.decision("https://a.test", Permission::Camera),
            Some(PermissionDecision::Deny)
        );
    }

    #[test]
    fn decisions_save_and_load_atomically_from_a_file() {
        use std::time::{SystemTime, UNIX_EPOCH};

        let dir = std::env::temp_dir().join(format!(
            "jawn-web-permissions-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|duration| duration.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("decisions.txt");
        let broker = PermissionBroker::new();
        broker
            .decide(
                "https://a.test",
                Permission::Camera,
                PermissionDecision::Allow,
            )
            .unwrap();
        broker
            .decide(
                "https://b.test",
                Permission::Microphone,
                PermissionDecision::Deny,
            )
            .unwrap();
        assert_eq!(broker.save_to_file(&path).unwrap(), 2);
        let temp = {
            let mut name = path.as_os_str().to_os_string();
            name.push(format!(".tmp.{}", std::process::id()));
            std::path::PathBuf::from(name)
        };
        assert!(!temp.exists());

        let restored = PermissionBroker::new();
        assert_eq!(restored.load_from_file(&path).unwrap(), 2);
        assert_eq!(
            restored.decision("https://a.test", Permission::Camera),
            Some(PermissionDecision::Allow)
        );
        assert_eq!(
            restored.decision("https://b.test", Permission::Microphone),
            Some(PermissionDecision::Deny)
        );

        std::fs::write(&path, "not a decision line").unwrap();
        assert!(matches!(
            restored.load_from_file(&path).unwrap_err(),
            PermissionError::InvalidStoredDecision(_)
        ));
        assert!(matches!(
            PermissionBroker::new()
                .load_from_file(&dir.join("missing.txt"))
                .unwrap_err(),
            PermissionError::Io(_)
        ));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn origins_are_canonicalized_for_permission_decisions_and_prompts() {
        let broker = PermissionBroker::new();
        broker
            .decide(
                "HTTPS://Example.TEST:443/Page",
                Permission::Camera,
                PermissionDecision::Allow,
            )
            .unwrap();
        assert_eq!(
            broker.decision("https://example.test", Permission::Camera),
            Some(PermissionDecision::Allow)
        );
        assert_eq!(
            broker.decision("HTTPS://EXAMPLE.TEST/", Permission::Camera),
            Some(PermissionDecision::Allow)
        );
        assert!(broker.forget("HTTPS://example.test:443", Permission::Camera));

        broker
            .decide(
                "https://User.TEST/path",
                Permission::Microphone,
                PermissionDecision::Deny,
            )
            .unwrap();
        let policy = PermissionPolicy::house_untrusted();
        assert_eq!(
            broker.request(
                "HTTPS://User.TEST/x",
                Permission::Microphone,
                &policy,
                true
            ),
            PermissionDecision::Deny
        );
        assert_eq!(broker.requests()[0].origin, "https://user.test");
        assert!(broker.requests()[0].stored);
        assert_eq!(broker.clear_origin("HTTPS://USER.TEST:443/"), 1);
        assert_eq!(
            broker.decision("https://user.test", Permission::Microphone),
            None
        );

        let prompt_policy = PermissionPolicy {
            default: PermissionDecision::Prompt,
            always_allow: Vec::new(),
            always_deny: Vec::new(),
            prompt_requires_gesture: false,
        };
        broker.request_with_prompt(
            "HTTPS://Prompt.TEST:443/a",
            Permission::Camera,
            &prompt_policy,
            true,
            1_000,
        );
        let prompt = broker
            .prompt_for("https://prompt.test", Permission::Camera)
            .unwrap();
        assert_eq!(prompt.origin, "https://prompt.test");
        assert!(broker.decision("https://prompt.test", Permission::Camera).is_none());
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

    #[test]
    fn permission_host_functions_cross_the_runtime_seam() {
        use crate::runtime::test_support::RecordingRuntime;

        let broker = PermissionBroker::new();
        let policy = PermissionPolicy::first_party();
        let clock = HouseClock::fixed(500);
        let mut runtime = RecordingRuntime::new();
        broker
            .install_host_functions("https://house.test", &policy, &clock, &mut runtime)
            .unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("navigator.permissions"))
            .expect("the permissions shim is installed");
        assert!(shim.contains("jawnosPermissions"));
        assert!(shim.contains("__jawn_permission_request"));
        assert!(shim.contains("__jawn_permission_query"));

        assert_eq!(
            broker.check(
                "https://house.test",
                Permission::Camera,
                &policy,
                false
            ),
            PermissionDecision::Prompt
        );
        assert!(broker.requests().is_empty(), "check does not record a request");
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_permission_query",
                    &["camera".into(), JsValue::Bool(false)]
                )
                .unwrap(),
            JsValue::String("prompt".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_permission_request",
                    &["camera".into(), JsValue::Bool(false)]
                )
                .unwrap(),
            JsValue::String("prompt".into())
        );
        let prompt = broker
            .prompt_for("https://house.test", Permission::Camera)
            .expect("the request queued a prompt");
        assert_eq!(prompt.expires_at_ms, 500 + DEFAULT_PROMPT_TIMEOUT_MS);
        broker
            .answer_prompt(prompt.id, PermissionDecision::Allow, 500)
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_permission_query",
                    &["camera".into(), JsValue::Bool(false)]
                )
                .unwrap(),
            JsValue::String("allow".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_permission_request",
                    &["camera".into(), JsValue::Bool(true)]
                )
                .unwrap(),
            JsValue::String("allow".into())
        );
        assert!(runtime
            .call_global("__jawn_permission_request", &["bogus".into()])
            .is_err());
    }
}
