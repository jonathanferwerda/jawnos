//! Android runtime permissions for the `jawn-web` host (A8 parity).
//!
//! A page asks for a browser capability through the engine's single
//! `PermissionBroker` (camera, microphone, notifications, location, clipboard,
//! file picker, WebAuthn). On Android that broker's `Prompt` is not enough:
//! the platform itself still wants `Activity.requestPermissions` for a
//! manifest permission and an answer back in `onRequestPermissionsResult`.
//! This module turns a pending engine prompt into one `AndroidPermissionAsk`
//! the Java shim raises with the app's existing request codes, and answers the
//! engine prompt from the platform result. The engine's broker stays the one
//! owner of decisions and timeouts; this is only the Android translation.

use jawn_web::{
    Permission, PermissionBroker, PermissionDecision, PermissionError, PermissionPolicy,
    PermissionPrompt,
};

/// Request codes the app's Android shell already uses for `requestPermissions`.
/// They are distinct from the app's own codes so a result is never mistaken
/// for a WebView or Studio request.
pub const REQUEST_CAMERA: i32 = 7301;
pub const REQUEST_MICROPHONE: i32 = 7302;
pub const REQUEST_LOCATION: i32 = 7303;
pub const REQUEST_NOTIFICATIONS: i32 = 7304;
pub const REQUEST_CLIPBOARD: i32 = 7305;

/// The Android manifest permissions one engine capability needs. Camera and
/// clipboard ask for nothing at the platform level: Android 13+ reads and
/// writes the clipboard from the foreground app without a runtime grant.
pub fn manifest_permissions(permission: Permission) -> &'static [&'static str] {
    match permission {
        Permission::Camera => &["android.permission.CAMERA"],
        Permission::Microphone => &["android.permission.RECORD_AUDIO"],
        Permission::Location => &[
            "android.permission.ACCESS_FINE_LOCATION",
            "android.permission.ACCESS_COARSE_LOCATION",
        ],
        Permission::Notifications => &["android.permission.POST_NOTIFICATIONS"],
        Permission::DisplayCapture
        | Permission::ClipboardRead
        | Permission::ClipboardWrite
        | Permission::FilePicker
        | Permission::WebAuthn => &[],
    }
}

/// The app request code for a capability, or `None` when the platform needs no
/// runtime ask (the page's own capability prompt still applies).
pub fn request_code(permission: Permission) -> Option<i32> {
    match permission {
        Permission::Camera => Some(REQUEST_CAMERA),
        Permission::Microphone => Some(REQUEST_MICROPHONE),
        Permission::Location => Some(REQUEST_LOCATION),
        Permission::Notifications => Some(REQUEST_NOTIFICATIONS),
        Permission::ClipboardRead | Permission::ClipboardWrite => Some(REQUEST_CLIPBOARD),
        Permission::DisplayCapture | Permission::FilePicker | Permission::WebAuthn => None,
    }
}

/// What a page asked for as the Java shell should see it: the engine prompt to
/// answer later, the request code and the manifest permissions to ask for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AndroidPermissionAsk {
    pub prompt_id: u64,
    pub permission: Permission,
    pub origin: String,
    pub user_gesture: bool,
    pub request_code: Option<i32>,
    pub manifest_permissions: Vec<&'static str>,
    /// Short text for the system dialog and the log (`Camera`, `Microphone`).
    pub label: &'static str,
}

impl AndroidPermissionAsk {
    /// Whether the Java shell has to raise `requestPermissions` before it can
    /// answer the prompt.
    pub fn needs_platform_ask(&self) -> bool {
        self.request_code.is_some() && !self.manifest_permissions.is_empty()
    }
}

/// The permission's app-facing label.
pub fn permission_label(permission: Permission) -> &'static str {
    match permission {
        Permission::Camera => "Camera",
        Permission::Microphone => "Microphone",
        Permission::DisplayCapture => "Screen capture",
        Permission::ClipboardRead | Permission::ClipboardWrite => "Clipboard",
        Permission::Notifications => "Notifications",
        Permission::Location => "Location",
        Permission::FilePicker => "File picker",
        Permission::WebAuthn => "Passkey",
    }
}

/// Bridges the engine's pending permission prompts to Android's runtime asks.
#[derive(Clone, Debug)]
pub struct AndroidPermissionBridge {
    broker: PermissionBroker,
    origin: String,
    policy: PermissionPolicy,
}

impl AndroidPermissionBridge {
    pub fn new(origin: &str, policy: PermissionPolicy, broker: PermissionBroker) -> Self {
        AndroidPermissionBridge {
            broker,
            origin: origin.to_string(),
            policy,
        }
    }

    pub fn origin(&self) -> &str {
        &self.origin
    }

    pub fn policy(&self) -> &PermissionPolicy {
        &self.policy
    }

    pub fn set_origin(&mut self, origin: &str) {
        self.origin = origin.to_string();
    }

    pub fn set_policy(&mut self, policy: PermissionPolicy) {
        self.policy = policy;
    }

    /// Ask the engine broker for `permission`. A `Prompt` queues the engine
    /// prompt and comes back with the `AndroidPermissionAsk` the shell raises;
    /// an `Allow`/`Deny` needs no platform dialog and returns `ask: None`.
    pub fn request(
        &self,
        permission: Permission,
        user_gesture: bool,
        now_ms: u64,
    ) -> (PermissionDecision, Option<AndroidPermissionAsk>) {
        let decision = self.broker.request_with_prompt(
            &self.origin,
            permission,
            &self.policy,
            user_gesture,
            now_ms,
        );
        if decision != PermissionDecision::Prompt {
            return (decision, None);
        }
        let ask = self
            .broker
            .prompt_for(&self.origin, permission)
            .map(|prompt| self.ask_for(&prompt));
        (decision, ask)
    }

    /// Every pending engine prompt for this origin that the shell has not
    /// answered, oldest first.
    pub fn pending_asks(&self) -> Vec<AndroidPermissionAsk> {
        self.broker
            .prompts()
            .into_iter()
            .filter(|prompt| prompt.origin == self.origin)
            .map(|prompt| self.ask_for(&prompt))
            .collect()
    }

    /// Translate one engine prompt into the Android ask.
    pub fn ask_for(&self, prompt: &PermissionPrompt) -> AndroidPermissionAsk {
        AndroidPermissionAsk {
            prompt_id: prompt.id,
            permission: prompt.permission,
            origin: prompt.origin.clone(),
            user_gesture: prompt.user_gesture,
            request_code: request_code(prompt.permission),
            manifest_permissions: manifest_permissions(prompt.permission).to_vec(),
            label: permission_label(prompt.permission),
        }
    }

    /// Answer a pending prompt from the platform result: a grant stores
    /// `Allow`, a refusal stores `Deny`, and either settles the engine prompt.
    pub fn answer_from_platform(
        &self,
        prompt_id: u64,
        granted: bool,
        now_ms: u64,
    ) -> Result<(String, Permission), PermissionError> {
        let decision = if granted {
            PermissionDecision::Allow
        } else {
            PermissionDecision::Deny
        };
        self.broker.answer_prompt(prompt_id, decision, now_ms)
    }

    /// Answer a pending prompt with the page's own decision (the Android
    /// dialog showed for a capability that needs no platform grant).
    pub fn answer(
        &self,
        prompt_id: u64,
        decision: PermissionDecision,
        now_ms: u64,
    ) -> Result<(String, Permission), PermissionError> {
        self.broker.answer_prompt(prompt_id, decision, now_ms)
    }

    /// Expire prompts whose timeout passed; the host treats each as denied.
    pub fn expire(&self, now_ms: u64) -> Vec<PermissionPrompt> {
        self.broker.expire_prompts(now_ms)
    }

    /// Look up the pending ask for a platform request code so a result lands on
    /// the right prompt.
    pub fn ask_for_request_code(&self, code: i32) -> Option<AndroidPermissionAsk> {
        self.pending_asks()
            .into_iter()
            .find(|ask| ask.request_code == Some(code))
    }
}

/// What a platform permission result did to the engine prompt.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AndroidPermissionResult {
    pub prompt_id: u64,
    pub permission: Permission,
    pub granted: bool,
    pub stored: bool,
}

impl AndroidPermissionBridge {
    /// Apply `onRequestPermissionsResult(requestCode, results)` from the Java
    /// shell: the matching pending ask is answered with whether every manifest
    /// permission in its group came back granted.
    pub fn on_permission_result(
        &self,
        request_code: i32,
        results: &[bool],
        now_ms: u64,
    ) -> Result<Option<AndroidPermissionResult>, PermissionError> {
        let Some(ask) = self.ask_for_request_code(request_code) else {
            return Ok(None);
        };
        let granted = !results.is_empty() && results.iter().all(|granted| *granted);
        let (origin, permission) = self.answer_from_platform(ask.prompt_id, granted, now_ms)?;
        let stored = self
            .broker
            .decision(&origin, permission)
            .is_some();
        Ok(Some(AndroidPermissionResult {
            prompt_id: ask.prompt_id,
            permission,
            granted,
            stored,
        }))
    }
}
