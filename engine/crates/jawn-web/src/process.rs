//! Content-process isolation model for `jawn-web` (A6).
//!
//! The engine is multi-process: a host process owns windows, the Manager seam
//! and policy, and isolated content processes render untrusted pages under a
//! sandbox profile. This module holds the decisions the process split needs:
//! site keys built from page URLs, process and view assignment with per-origin
//! and per-profile isolation, the sandbox profile and launch specification a
//! content process gets, and a crash/restart state machine with a bounded
//! restart count and exponential backoff.

use std::collections::BTreeMap;
use std::fmt;
use std::io;
use std::process::{Child, Command, Stdio};
#[cfg(unix)]
use std::os::unix::process::CommandExt;

use crate::storage::origin_of;

/// Command-line flag that switches `jawn-web` into content-process mode.
pub const CONTENT_PROCESS_FLAG: &str = "--content-process";

/// Hard caps on a sandbox profile's allowlists.
pub const MAX_SANDBOX_ROOTS: usize = 64;
pub const MAX_SANDBOX_DEVICES: usize = 32;

/// Default per-content-process resource limits.
pub const DEFAULT_SANDBOX_MEMORY_BYTES: u64 = 512 * 1024 * 1024;
pub const DEFAULT_SANDBOX_OPEN_FILES: u32 = 256;
pub const DEFAULT_SANDBOX_CPU_MS: u64 = 60_000;
pub const DEFAULT_SANDBOX_FILE_SIZE_BYTES: u64 = 64 * 1024 * 1024;

/// The unit of process isolation: an origin (scheme/host/port) in a profile.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SiteKey {
    pub origin: String,
    pub profile: String,
}

impl SiteKey {
    pub fn new(origin: impl Into<String>, profile: impl Into<String>) -> SiteKey {
        SiteKey {
            origin: origin.into(),
            profile: profile.into(),
        }
    }

    /// Build the isolation key for a page URL: the URL's canonical origin
    /// (scheme and host lowercased, default port dropped) in `profile`.
    /// Opaque or malformed URLs have no origin and return `None`.
    pub fn from_url(url: &str, profile: impl Into<String>) -> Option<SiteKey> {
        let origin = origin_of(url)?;
        if !origin.starts_with("http://") && !origin.starts_with("https://") {
            return None;
        }
        Some(SiteKey::new(origin, profile))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ProcessId(pub u64);

/// Resource ceilings applied to a content process (`None` = unlimited).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SandboxLimits {
    pub max_memory_bytes: Option<u64>,
    pub max_open_files: Option<u32>,
    pub max_cpu_ms: Option<u64>,
    pub max_file_size_bytes: Option<u64>,
}

impl Default for SandboxLimits {
    fn default() -> SandboxLimits {
        SandboxLimits::unlimited()
    }
}

impl SandboxLimits {
    pub fn unlimited() -> SandboxLimits {
        SandboxLimits {
            max_memory_bytes: None,
            max_open_files: None,
            max_cpu_ms: None,
            max_file_size_bytes: None,
        }
    }

    /// The house content-process limits: 512 MiB address space, 256 open
    /// files, 60 s CPU time and 64 MiB file writes.
    pub fn content_process() -> SandboxLimits {
        SandboxLimits {
            max_memory_bytes: Some(DEFAULT_SANDBOX_MEMORY_BYTES),
            max_open_files: Some(DEFAULT_SANDBOX_OPEN_FILES),
            max_cpu_ms: Some(DEFAULT_SANDBOX_CPU_MS),
            max_file_size_bytes: Some(DEFAULT_SANDBOX_FILE_SIZE_BYTES),
        }
    }

    pub fn is_limited(&self) -> bool {
        self.max_memory_bytes.is_some()
            || self.max_open_files.is_some()
            || self.max_cpu_ms.is_some()
            || self.max_file_size_bytes.is_some()
    }

    pub fn validate(&self) -> Result<(), ProcessError> {
        if self.max_memory_bytes == Some(0) {
            return Err(ProcessError::InvalidSandbox(
                "memory limit must be positive".to_string(),
            ));
        }
        if self.max_open_files == Some(0) {
            return Err(ProcessError::InvalidSandbox(
                "open-file limit must be positive".to_string(),
            ));
        }
        if self.max_cpu_ms == Some(0) {
            return Err(ProcessError::InvalidSandbox(
                "CPU limit must be positive".to_string(),
            ));
        }
        if self.max_file_size_bytes == Some(0) {
            return Err(ProcessError::InvalidSandbox(
                "file-size limit must be positive".to_string(),
            ));
        }
        Ok(())
    }
}

/// Namespace and privilege isolation a content process asks for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SandboxIsolation {
    pub user: bool,
    pub pid: bool,
    pub mount: bool,
    pub no_new_privs: bool,
}

impl Default for SandboxIsolation {
    fn default() -> SandboxIsolation {
        SandboxIsolation {
            user: true,
            pid: true,
            mount: true,
            no_new_privs: true,
        }
    }
}

/// The sandbox a content process runs under. The default for untrusted page
/// content is the house floor: network only, no filesystem roots, no devices
/// and no typed route bridge.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SandboxProfile {
    pub name: String,
    pub filesystem_read_roots: Vec<String>,
    pub filesystem_write_roots: Vec<String>,
    pub network: bool,
    pub devices: Vec<String>,
    pub route_bridge: bool,
    pub limits: SandboxLimits,
    pub isolation: SandboxIsolation,
}

impl SandboxProfile {
    pub fn untrusted() -> SandboxProfile {
        SandboxProfile {
            name: "untrusted".to_string(),
            filesystem_read_roots: Vec::new(),
            filesystem_write_roots: Vec::new(),
            network: true,
            devices: Vec::new(),
            route_bridge: false,
            limits: SandboxLimits::content_process(),
            isolation: SandboxIsolation::default(),
        }
    }

    pub fn first_party() -> SandboxProfile {
        SandboxProfile {
            name: "first-party".to_string(),
            filesystem_read_roots: Vec::new(),
            filesystem_write_roots: Vec::new(),
            network: true,
            devices: Vec::new(),
            route_bridge: true,
            limits: SandboxLimits::content_process(),
            isolation: SandboxIsolation::default(),
        }
    }

    pub fn allows_network(&self) -> bool {
        self.network
    }

    pub fn allows_route_bridge(&self) -> bool {
        self.route_bridge
    }

    pub fn allows_device(&self, device: &str) -> bool {
        self.devices.iter().any(|allowed| allowed == device)
    }

    /// Whether an absolute path stays inside one of the sandbox's read roots.
    pub fn allows_read_path(&self, path: &str) -> bool {
        let Some(path) = normalize_sandbox_path(path) else {
            return false;
        };
        self.filesystem_read_roots
            .iter()
            .any(|root| path_within_root(&path, root))
    }

    /// Whether an absolute path stays inside one of the sandbox's write roots.
    pub fn allows_write_path(&self, path: &str) -> bool {
        let Some(path) = normalize_sandbox_path(path) else {
            return false;
        };
        self.filesystem_write_roots
            .iter()
            .any(|root| path_within_root(&path, root))
    }

    /// Check that the profile names itself and that every root/device is
    /// usable by the launch specification.
    pub fn validate(&self) -> Result<(), ProcessError> {
        if self.name.trim().is_empty() {
            return Err(ProcessError::InvalidSandbox(
                "sandbox name is empty".to_string(),
            ));
        }
        if self.filesystem_read_roots.len() + self.filesystem_write_roots.len() > MAX_SANDBOX_ROOTS {
            return Err(ProcessError::InvalidSandbox(format!(
                "sandbox has more than {MAX_SANDBOX_ROOTS} filesystem roots"
            )));
        }
        for root in self
            .filesystem_read_roots
            .iter()
            .chain(self.filesystem_write_roots.iter())
        {
            if normalize_sandbox_path(root).is_none() {
                return Err(ProcessError::InvalidSandbox(format!(
                    "sandbox root {root:?} is not a normalized absolute path"
                )));
            }
        }
        if self.devices.len() > MAX_SANDBOX_DEVICES {
            return Err(ProcessError::InvalidSandbox(format!(
                "sandbox has more than {MAX_SANDBOX_DEVICES} devices"
            )));
        }
        for device in &self.devices {
            if device.trim().is_empty() || device.contains('\0') {
                return Err(ProcessError::InvalidSandbox(
                    "sandbox device name is empty or has a NUL".to_string(),
                ));
            }
        }
        self.limits.validate()?;
        Ok(())
    }
}

/// Normalize a lexical absolute sandbox path, resolving `.` and `..` without
/// touching the filesystem. Non-absolute paths, NUL bytes and `..` above `/`
/// are refused.
fn normalize_sandbox_path(path: &str) -> Option<String> {
    if path.is_empty() || path.contains('\0') || !path.starts_with('/') {
        return None;
    }
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            other => parts.push(other),
        }
    }
    if parts.is_empty() {
        Some("/".to_string())
    } else {
        Some(format!("/{}", parts.join("/")))
    }
}

fn path_within_root(path: &str, root: &str) -> bool {
    let Some(root) = normalize_sandbox_path(root) else {
        return false;
    };
    if root == "/" {
        return path.starts_with('/');
    }
    path == root
        || (path.starts_with(&root) && path.as_bytes().get(root.len()) == Some(&b'/'))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcessPolicy {
    pub isolate_sites: bool,
    pub isolate_profiles: bool,
    pub max_processes: usize,
    pub sandbox: SandboxProfile,
    /// Origins that always get a dedicated content process even when sites are
    /// shared (for example a bank or a password vault).
    pub isolated_origins: Vec<String>,
    /// Origins trusted with the first-party sandbox profile (and a dedicated
    /// process so its capabilities are never shared with untrusted content).
    pub trusted_origins: Vec<String>,
}

impl Default for ProcessPolicy {
    fn default() -> ProcessPolicy {
        ProcessPolicy {
            isolate_sites: true,
            isolate_profiles: true,
            max_processes: 16,
            sandbox: SandboxProfile::untrusted(),
            isolated_origins: Vec::new(),
            trusted_origins: Vec::new(),
        }
    }
}

impl ProcessPolicy {
    /// Pin an origin to its own content process (case-insensitively deduped).
    pub fn isolate_origin(&mut self, origin: impl Into<String>) {
        let origin = origin.into();
        let origin = crate::storage::origin_of(&origin).unwrap_or(origin);
        if !self
            .isolated_origins
            .iter()
            .any(|existing| existing.eq_ignore_ascii_case(&origin))
        {
            self.isolated_origins.push(origin);
        }
    }

    pub fn is_isolated_origin(&self, origin: &str) -> bool {
        self.isolated_origins
            .iter()
            .any(|isolated| isolated.eq_ignore_ascii_case(origin))
    }

    /// Trust an origin with the first-party sandbox (case-insensitively deduped).
    pub fn trust_origin(&mut self, origin: impl Into<String>) {
        let origin = origin.into();
        let origin = crate::storage::origin_of(&origin).unwrap_or(origin);
        if !self
            .trusted_origins
            .iter()
            .any(|existing| existing.eq_ignore_ascii_case(&origin))
        {
            self.trusted_origins.push(origin);
        }
    }

    pub fn is_trusted_origin(&self, origin: &str) -> bool {
        self.trusted_origins
            .iter()
            .any(|trusted| trusted.eq_ignore_ascii_case(origin))
    }

    /// The sandbox profile a process for `origin` receives: first-party for a
    /// trusted origin, otherwise the policy's default sandbox.
    pub fn sandbox_for_origin(&self, origin: &str) -> SandboxProfile {
        if self.is_trusted_origin(origin) {
            SandboxProfile::first_party()
        } else {
            self.sandbox.clone()
        }
    }

    /// Check the policy itself: at least one process, a valid sandbox and
    /// canonical origins in the isolation and trust lists.
    pub fn validate(&self) -> Result<(), ProcessError> {
        if self.max_processes == 0 {
            return Err(ProcessError::InvalidPolicy(
                "max_processes must be at least 1".to_string(),
            ));
        }
        self.sandbox.validate()?;
        for origin in self.isolated_origins.iter().chain(self.trusted_origins.iter()) {
            if crate::storage::origin_of(origin).as_deref() != Some(origin.as_str()) {
                return Err(ProcessError::InvalidPolicy(format!(
                    "origin {origin:?} is not a canonical origin"
                )));
            }
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcessSpec {
    pub id: ProcessId,
    pub site: SiteKey,
    pub sandbox: SandboxProfile,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProcessError {
    LimitReached { limit: usize },
    UnknownProcess(ProcessId),
    SiteIsolationViolation {
        process: ProcessId,
        expected: SiteKey,
        actual: SiteKey,
    },
    RestartLimitReached { process: ProcessId, limit: usize },
    RestartCooldown {
        process: ProcessId,
        retry_at_ms: u64,
    },
    InvalidUrl(String),
    InvalidSandbox(String),
    SandboxEnforcement(String),
    LaunchFailed(String),
    WaitFailed(String),
    CrashSenderMismatch { sender: ProcessId, claimed: u64 },
    InvalidPolicy(String),
    UnroutedWindow { window_id: u64 },
    WindowOwnership {
        window_id: u64,
        sender: ProcessId,
        owner: ProcessId,
    },
}

impl fmt::Display for ProcessError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ProcessError::LimitReached { limit } => {
                write!(f, "content process limit reached: at most {limit}")
            }
            ProcessError::UnknownProcess(id) => write!(f, "unknown content process {}", id.0),
            ProcessError::SiteIsolationViolation {
                process,
                expected,
                actual,
            } => write!(
                f,
                "process {} belongs to {}:{}, not {}:{}",
                process.0,
                actual.origin,
                actual.profile,
                expected.origin,
                expected.profile
            ),
            ProcessError::RestartLimitReached { process, limit } => write!(
                f,
                "process {} exceeded its {limit} restart budget",
                process.0
            ),
            ProcessError::RestartCooldown {
                process,
                retry_at_ms,
            } => write!(
                f,
                "process {} is in restart cooldown until {retry_at_ms} ms",
                process.0
            ),
            ProcessError::InvalidUrl(url) => write!(f, "page URL has no isolation origin: {url}"),
            ProcessError::InvalidSandbox(message) => {
                write!(f, "invalid sandbox profile: {message}")
            }
            ProcessError::SandboxEnforcement(message) => {
                write!(f, "sandbox enforcement failed: {message}")
            }
            ProcessError::LaunchFailed(message) => {
                write!(f, "content process launch failed: {message}")
            }
            ProcessError::WaitFailed(message) => {
                write!(f, "content process wait failed: {message}")
            }
            ProcessError::CrashSenderMismatch { sender, claimed } => write!(
                f,
                "process {} reported a crash for process {claimed}",
                sender.0
            ),
            ProcessError::InvalidPolicy(message) => {
                write!(f, "invalid process policy: {message}")
            }
            ProcessError::UnroutedWindow { window_id } => {
                write!(f, "window {window_id} is not routed to a content process")
            }
            ProcessError::WindowOwnership {
                window_id,
                sender,
                owner,
            } => write!(
                f,
                "process {} sent a message for window {window_id}, owned by process {}",
                sender.0, owner.0
            ),
        }
    }
}

impl std::error::Error for ProcessError {}

/// Assigns views to content processes under a `ProcessPolicy`.
#[derive(Clone, Debug, Default)]
pub struct ProcessTable {
    next_id: u64,
    by_site: BTreeMap<SiteKey, ProcessId>,
    specs: BTreeMap<ProcessId, ProcessSpec>,
    views: BTreeMap<u64, ProcessId>,
}

impl ProcessTable {
    pub fn new() -> ProcessTable {
        ProcessTable::default()
    }

    fn key_for(site: &SiteKey, policy: &ProcessPolicy) -> SiteKey {
        SiteKey {
            origin: if policy.isolate_sites
                || policy.is_isolated_origin(&site.origin)
                || policy.is_trusted_origin(&site.origin)
            {
                site.origin.clone()
            } else {
                "*".to_string()
            },
            profile: if policy.isolate_profiles {
                site.profile.clone()
            } else {
                "shared".to_string()
            },
        }
    }

    /// Acquire the content process for a view's site, creating one when needed.
    pub fn acquire(
        &mut self,
        site: SiteKey,
        policy: &ProcessPolicy,
    ) -> Result<ProcessId, ProcessError> {
        policy.validate()?;
        let key = Self::key_for(&site, policy);
        if let Some(id) = self.by_site.get(&key) {
            return Ok(*id);
        }
        if self.specs.len() >= policy.max_processes {
            return Err(ProcessError::LimitReached {
                limit: policy.max_processes,
            });
        }
        let id = ProcessId(self.next_id + 1);
        self.next_id += 1;
        let sandbox = policy.sandbox_for_origin(&site.origin);
        self.specs.insert(
            id,
            ProcessSpec {
                id,
                site: key.clone(),
                sandbox,
            },
        );
        self.by_site.insert(key, id);
        Ok(id)
    }

    /// Acquire the content process for a page URL's origin and profile.
    pub fn acquire_url(
        &mut self,
        url: &str,
        profile: impl Into<String>,
        policy: &ProcessPolicy,
    ) -> Result<ProcessId, ProcessError> {
        let site = SiteKey::from_url(url, profile)
            .ok_or_else(|| ProcessError::InvalidUrl(url.to_string()))?;
        self.acquire(site, policy)
    }

    /// Route a window to the content process for its site, recording the
    /// window-to-process binding for later input/frame routing.
    pub fn bind_view(
        &mut self,
        window_id: u64,
        site: SiteKey,
        policy: &ProcessPolicy,
    ) -> Result<ProcessId, ProcessError> {
        let id = self.acquire(site, policy)?;
        self.views.insert(window_id, id);
        Ok(id)
    }

    /// Route a window to the content process for a page URL's site.
    pub fn bind_view_url(
        &mut self,
        window_id: u64,
        url: &str,
        profile: impl Into<String>,
        policy: &ProcessPolicy,
    ) -> Result<ProcessId, ProcessError> {
        let site = SiteKey::from_url(url, profile)
            .ok_or_else(|| ProcessError::InvalidUrl(url.to_string()))?;
        self.bind_view(window_id, site, policy)
    }

    /// The content process currently owning `window_id`.
    pub fn view_process(&self, window_id: u64) -> Option<ProcessId> {
        self.views.get(&window_id).copied()
    }

    /// Drop a window binding without touching the process itself.
    pub fn release_view(&mut self, window_id: u64) -> Option<ProcessId> {
        self.views.remove(&window_id)
    }

    /// The windows currently routed to one content process.
    pub fn views_for(&self, id: ProcessId) -> Vec<u64> {
        self.views
            .iter()
            .filter(|(_, process)| **process == id)
            .map(|(window_id, _)| *window_id)
            .collect()
    }

    /// Check that an inbound IPC message from `sender` only names a window
    /// routed to that process. Process-scoped messages are always allowed.
    pub fn check_ipc_sender(
        &self,
        sender: ProcessId,
        message: &crate::ipc::IpcMessage,
    ) -> Result<(), ProcessError> {
        if !self.specs.contains_key(&sender) {
            return Err(ProcessError::UnknownProcess(sender));
        }
        let Some(window_id) = message.window_id() else {
            return Ok(());
        };
        let Some(owner) = self.views.get(&window_id).copied() else {
            return Err(ProcessError::UnroutedWindow { window_id });
        };
        if owner != sender {
            return Err(ProcessError::WindowOwnership {
                window_id,
                sender,
                owner,
            });
        }
        Ok(())
    }

    /// The existing process for a site under this policy, without creating one.
    pub fn process_for(&self, site: &SiteKey, policy: &ProcessPolicy) -> Option<ProcessId> {
        self.by_site.get(&Self::key_for(site, policy)).copied()
    }

    /// Check that a view may be rendered by `id` without violating isolation.
    pub fn check_view(
        &self,
        id: ProcessId,
        site: &SiteKey,
        policy: &ProcessPolicy,
    ) -> Result<(), ProcessError> {
        let spec = self
            .specs
            .get(&id)
            .ok_or(ProcessError::UnknownProcess(id))?;
        let expected = Self::key_for(site, policy);
        if spec.site != expected {
            return Err(ProcessError::SiteIsolationViolation {
                process: id,
                expected,
                actual: spec.site.clone(),
            });
        }
        Ok(())
    }

    pub fn release(&mut self, id: ProcessId) -> bool {
        let Some(spec) = self.specs.remove(&id) else {
            return false;
        };
        self.by_site.remove(&spec.site);
        self.views.retain(|_, process| *process != id);
        true
    }

    pub fn spec(&self, id: ProcessId) -> Option<&ProcessSpec> {
        self.specs.get(&id)
    }

    pub fn process_count(&self) -> usize {
        self.specs.len()
    }

    pub fn processes(&self) -> Vec<&ProcessSpec> {
        self.specs.values().collect()
    }

    /// Route a window to a site for a navigation, releasing the old process
    /// when this window was its last view so a cross-site navigation does not
    /// leak a process (or hit the process cap).
    pub fn navigate_view(
        &mut self,
        window_id: u64,
        site: SiteKey,
        policy: &ProcessPolicy,
    ) -> Result<ViewNavigation, ProcessError> {
        let previous = self.view_process(window_id);
        let mut released = None;
        if let Some(prev) = previous {
            let target = Self::key_for(&site, policy);
            let stays = self
                .specs
                .get(&prev)
                .map(|spec| spec.site == target)
                .unwrap_or(false);
            if !stays
                && policy.max_processes > 0
                && self.views_for(prev) == vec![window_id]
                && self.specs.len() >= policy.max_processes
            {
                self.release(prev);
                released = Some(prev);
            }
        }
        let id = self.acquire(site, policy)?;
        self.views.insert(window_id, id);
        if previous != Some(id) {
            if let Some(prev) = previous {
                if released.is_none() && self.views_for(prev).is_empty() {
                    self.release(prev);
                    released = Some(prev);
                }
            }
        }
        Ok(ViewNavigation {
            previous: previous.filter(|prev| *prev != id),
            process: id,
            switched: previous != Some(id),
            released,
        })
    }
}

/// The result of routing a window to a page URL's site.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ViewNavigation {
    /// The process the window was in before, when it differed from `process`.
    pub previous: Option<ProcessId>,
    /// The process now rendering the window.
    pub process: ProcessId,
    /// Whether the window moved to a different content process.
    pub switched: bool,
    /// The old process released because this window was its last view.
    pub released: Option<ProcessId>,
}

/// The launch specification for one content process: the program, the args
/// that select content-process mode and encode its site/sandbox, a minimal
/// cleared environment, and the OS child command it builds.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcessLaunch {
    pub program: String,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    pub working_directory: Option<String>,
    pub site: SiteKey,
    pub sandbox: SandboxProfile,
}

impl ProcessLaunch {
    /// Build the content-process launch for a process spec. The environment is
    /// the house minimum only (no caller environment is inherited).
    pub fn for_content_process(program: impl Into<String>, spec: &ProcessSpec) -> ProcessLaunch {
        let mut args = vec![
            CONTENT_PROCESS_FLAG.to_string(),
            "--ipc-stdio".to_string(),
            "--site".to_string(),
            spec.site.origin.clone(),
            "--profile".to_string(),
            spec.site.profile.clone(),
            "--sandbox".to_string(),
            spec.sandbox.name.clone(),
        ];
        if !spec.sandbox.network {
            args.push("--no-network".to_string());
            args.push("--unshare-net".to_string());
        }
        if !spec.sandbox.route_bridge {
            args.push("--no-route-bridge".to_string());
        }
        for root in &spec.sandbox.filesystem_read_roots {
            args.push("--read-root".to_string());
            args.push(root.clone());
        }
        for root in &spec.sandbox.filesystem_write_roots {
            args.push("--write-root".to_string());
            args.push(root.clone());
        }
        for device in &spec.sandbox.devices {
            args.push("--device".to_string());
            args.push(device.clone());
        }
        let limits = &spec.sandbox.limits;
        if let Some(bytes) = limits.max_memory_bytes {
            args.push("--limit-memory".to_string());
            args.push(bytes.to_string());
        }
        if let Some(files) = limits.max_open_files {
            args.push("--limit-open-files".to_string());
            args.push(files.to_string());
        }
        if let Some(cpu_ms) = limits.max_cpu_ms {
            args.push("--limit-cpu-ms".to_string());
            args.push(cpu_ms.to_string());
        }
        if let Some(bytes) = limits.max_file_size_bytes {
            args.push("--limit-file-size".to_string());
            args.push(bytes.to_string());
        }
        let isolation = &spec.sandbox.isolation;
        if isolation.user {
            args.push("--unshare-user".to_string());
        }
        if isolation.pid {
            args.push("--unshare-pid".to_string());
        }
        if isolation.mount {
            args.push("--unshare-mount".to_string());
        }
        if isolation.no_new_privs {
            args.push("--no-new-privs".to_string());
        }
        let env = vec![
            ("JAWNOS_SITE".to_string(), spec.site.origin.clone()),
            ("JAWNOS_PROFILE".to_string(), spec.site.profile.clone()),
            ("JAWNOS_SANDBOX".to_string(), spec.sandbox.name.clone()),
        ];
        ProcessLaunch {
            program: program.into(),
            args,
            env,
            working_directory: None,
            site: spec.site.clone(),
            sandbox: spec.sandbox.clone(),
        }
    }

    /// Build the OS command: cleared environment, explicit house env and args.
    pub fn command(&self) -> Command {
        let mut command = Command::new(&self.program);
        command.args(&self.args);
        command.env_clear();
        for (key, value) in &self.env {
            command.env(key, value);
        }
        if let Some(directory) = &self.working_directory {
            command.current_dir(directory);
        }
        command
    }

    /// Spawn the content process with piped stdin/stdout for the IPC line
    /// channel; stderr is inherited so host logs keep its diagnostics. On
    /// Unix the sandbox's resource limits and no-new-privs flag are applied in
    /// the child before exec.
    pub fn spawn(&self) -> std::io::Result<Child> {
        let mut command = self.command();
        command.stdin(Stdio::piped()).stdout(Stdio::piped());
        #[cfg(unix)]
        apply_sandbox_to_command(&mut command, &self.sandbox);
        command.spawn()
    }
}

#[cfg(unix)]
fn apply_sandbox_to_command(command: &mut Command, sandbox: &SandboxProfile) {
    let limits = sandbox.limits.clone();
    let no_new_privs = sandbox.isolation.no_new_privs;
    // SAFETY: pre_exec runs between fork and exec and calls only getrlimit,
    // setrlimit and prctl, which are async-signal-safe, with stack-owned values.
    unsafe {
        command.pre_exec(move || {
            enforce_limits_raw(&limits)?;
            if no_new_privs {
                apply_no_new_privs()?;
            }
            Ok(())
        });
    }
}

#[cfg(unix)]
fn set_rlimit(resource: libc::c_int, value: u64) -> io::Result<()> {
    let mut current = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    if unsafe { libc::getrlimit(resource as _, &mut current) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let cap = if current.rlim_max == libc::RLIM_INFINITY {
        value
    } else {
        value.min(current.rlim_max)
    };
    let limit = libc::rlimit {
        rlim_cur: cap,
        rlim_max: cap,
    };
    if unsafe { libc::setrlimit(resource as _, &limit) } == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(unix)]
fn enforce_limits_raw(limits: &SandboxLimits) -> io::Result<()> {
    if let Some(bytes) = limits.max_memory_bytes {
        set_rlimit(libc::RLIMIT_AS as libc::c_int, bytes)?;
    }
    if let Some(files) = limits.max_open_files {
        set_rlimit(libc::RLIMIT_NOFILE as libc::c_int, files as u64)?;
    }
    if let Some(cpu_ms) = limits.max_cpu_ms {
        let seconds = ((cpu_ms + 999) / 1000).max(1);
        set_rlimit(libc::RLIMIT_CPU as libc::c_int, seconds)?;
    }
    if let Some(bytes) = limits.max_file_size_bytes {
        set_rlimit(libc::RLIMIT_FSIZE as libc::c_int, bytes)?;
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn apply_no_new_privs() -> io::Result<()> {
    let rc = unsafe { libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) };
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(all(unix, not(target_os = "linux")))]
fn apply_no_new_privs() -> io::Result<()> {
    Ok(())
}

/// Apply the sandbox's OS isolation (Linux namespaces), resource limits and
/// no-new-privs flag to the current process (the content-process guest side).
///
/// Fails closed: when the profile asks for user/pid/mount/network isolation
/// and the kernel refuses it, the guest returns `SandboxEnforcement` so the
/// host never runs content outside the sandbox.
pub fn enforce_sandbox_in_process(sandbox: &SandboxProfile) -> Result<(), ProcessError> {
    sandbox.validate()?;
    #[cfg(unix)]
    {
        #[cfg(target_os = "linux")]
        {
            apply_namespace_isolation(sandbox)
                .map_err(|error| ProcessError::SandboxEnforcement(error.to_string()))?;
            if sandbox.isolation.mount {
                confine_root_filesystem(sandbox)
                    .map_err(|error| ProcessError::SandboxEnforcement(error.to_string()))?;
            }
        }
        #[cfg(all(unix, not(target_os = "linux")))]
        {
            if wants_namespace_isolation(sandbox) {
                return Err(ProcessError::SandboxEnforcement(
                    "namespace isolation is only enforced on Linux".to_string(),
                ));
            }
        }
        enforce_limits_raw(&sandbox.limits)
            .map_err(|error| ProcessError::SandboxEnforcement(error.to_string()))?;
        if sandbox.isolation.no_new_privs {
            apply_no_new_privs()
                .map_err(|error| ProcessError::SandboxEnforcement(error.to_string()))?;
        }
        #[cfg(target_os = "linux")]
        {
            if wants_namespace_isolation(sandbox) {
                apply_seccomp_filter(sandbox)
                    .map_err(|error| ProcessError::SandboxEnforcement(error.to_string()))?;
            }
        }
    }
    #[cfg(not(unix))]
    {
        if sandbox.limits.is_limited()
            || sandbox.isolation.no_new_privs
            || wants_namespace_isolation(sandbox)
        {
            return Err(ProcessError::SandboxEnforcement(
                "resource limits and namespace isolation are not enforced on this platform"
                    .to_string(),
            ));
        }
    }
    Ok(())
}

/// Whether `sandbox` asks for an OS namespace that must be enforced.
fn wants_namespace_isolation(sandbox: &SandboxProfile) -> bool {
    sandbox.isolation.user
        || sandbox.isolation.pid
        || sandbox.isolation.mount
        || !sandbox.network
}

/// The `unshare(2)` flags a profile asks for on Linux.
#[cfg(target_os = "linux")]
fn isolation_unshare_flags(sandbox: &SandboxProfile) -> libc::c_int {
    let mut flags: libc::c_int = 0;
    if sandbox.isolation.user {
        flags |= libc::CLONE_NEWUSER;
    }
    if sandbox.isolation.pid {
        flags |= libc::CLONE_NEWPID;
    }
    if sandbox.isolation.mount {
        flags |= libc::CLONE_NEWNS;
    }
    if !sandbox.network {
        flags |= libc::CLONE_NEWNET;
    }
    flags
}

/// Write `"0 <outside> 1\n"` to a proc id-map file with only stack buffers so
/// the call stays usable between `fork` and `exec`.
#[cfg(target_os = "linux")]
fn write_id_map(path: &[u8], outside: u32) -> io::Result<()> {
    let fd = unsafe { libc::open(path.as_ptr() as *const libc::c_char, libc::O_WRONLY) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let mut buf = [0u8; 32];
    let mut len = 0usize;
    buf[len] = b'0';
    len += 1;
    buf[len] = b' ';
    len += 1;
    let mut digits = [0u8; 10];
    let mut count = 0usize;
    let mut value = outside;
    if value == 0 {
        digits[0] = b'0';
        count = 1;
    }
    while value > 0 {
        digits[count] = b'0' + (value % 10) as u8;
        value /= 10;
        count += 1;
    }
    for index in 0..count {
        buf[len] = digits[count - 1 - index];
        len += 1;
    }
    buf[len] = b' ';
    len += 1;
    buf[len] = b'1';
    len += 1;
    buf[len] = b'\n';
    len += 1;
    let written = unsafe { libc::write(fd, buf.as_ptr() as *const libc::c_void, len) };
    let close_rc = unsafe { libc::close(fd) };
    if written < 0 {
        return Err(io::Error::last_os_error());
    }
    if written as usize != len {
        return Err(io::Error::new(
            io::ErrorKind::WriteZero,
            "short write to id map",
        ));
    }
    if close_rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Put this process into the requested Linux namespaces, map the caller's
/// uid/gid into a new user namespace and make the mount namespace private.
#[cfg(target_os = "linux")]
fn apply_namespace_isolation(sandbox: &SandboxProfile) -> io::Result<()> {
    if !wants_namespace_isolation(sandbox) {
        return Ok(());
    }
    let flags = isolation_unshare_flags(sandbox);
    if flags == 0 {
        return Ok(());
    }
    // Capture the caller's host uid/gid before unshare: inside a fresh user
    // namespace these read as the overflow ids until the map is written.
    let host_uid = unsafe { libc::geteuid() };
    let host_gid = unsafe { libc::getegid() };
    if unsafe { libc::unshare(flags) } != 0 {
        return Err(io::Error::last_os_error());
    }
    if sandbox.isolation.user {
        // Unprivileged gid maps require setgroups to be denied first; the
        // file is absent on kernels that predate it, which is fine.
        let setgroups = b"/proc/self/setgroups\0";
        let fd = unsafe {
            libc::open(
                setgroups.as_ptr() as *const libc::c_char,
                libc::O_WRONLY,
            )
        };
        if fd >= 0 {
            let text = b"deny\n";
            unsafe {
                libc::write(fd, text.as_ptr() as *const libc::c_void, text.len());
                libc::close(fd);
            }
        }
        write_id_map(b"/proc/self/uid_map\0", host_uid)?;
        write_id_map(b"/proc/self/gid_map\0", host_gid)?;
    }
    if sandbox.isolation.mount {
        let root = b"/\0";
        let rc = unsafe {
            libc::mount(
                std::ptr::null(),
                root.as_ptr() as *const libc::c_char,
                std::ptr::null(),
                libc::MS_REC | libc::MS_PRIVATE,
                std::ptr::null(),
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Confine the process's root filesystem to a fresh tmpfs tree: mount the
/// tmpfs as the new root, bind allowed read-only roots and a best-effort
/// `/dev/null`, `pivot_root` into it and detach the old root. Requires the
/// mount namespace to be unshared already.
#[cfg(target_os = "linux")]
fn confine_root_filesystem(sandbox: &SandboxProfile) -> io::Result<()> {
    let new_root = std::env::temp_dir().join(format!("jawn-web-root-{}", std::process::id()));
    std::fs::create_dir_all(&new_root)?;
    let c_root = std::ffi::CString::new(new_root.to_string_lossy().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "new root path has NUL"))?;
    let tmpfs = b"tmpfs\0";
    let opts = b"size=4m,mode=700\0";
    let rc = unsafe {
        libc::mount(
            tmpfs.as_ptr() as *const libc::c_char,
            c_root.as_ptr(),
            tmpfs.as_ptr() as *const libc::c_char,
            0,
            opts.as_ptr() as *const libc::c_void,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    // Bind the profile's read roots read-only at their configured paths.
    for root in &sandbox.filesystem_read_roots {
        let trimmed = root.trim_end_matches('/');
        if trimmed.is_empty() {
            continue;
        }
        let target = new_root.join(trimmed.trim_start_matches('/'));
        std::fs::create_dir_all(&target)?;
        let c_src = std::ffi::CString::new(root.as_str())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "read root has NUL"))?;
        let c_tgt = std::ffi::CString::new(target.to_string_lossy().as_bytes())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "read root target has NUL"))?;
        let rc = unsafe {
            libc::mount(
                c_src.as_ptr(),
                c_tgt.as_ptr(),
                std::ptr::null(),
                libc::MS_BIND | libc::MS_REC,
                std::ptr::null(),
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        let rc = unsafe {
            libc::mount(
                std::ptr::null(),
                c_tgt.as_ptr(),
                std::ptr::null(),
                libc::MS_BIND | libc::MS_REMOUNT | libc::MS_RDONLY,
                std::ptr::null(),
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    // Provide /dev/null; best effort, a missing device never weakens isolation.
    let dev = new_root.join("dev");
    std::fs::create_dir_all(&dev)?;
    let dev_null = dev.join("null");
    std::fs::File::create(&dev_null)?;
    if let Ok(c_dev_null) = std::ffi::CString::new(dev_null.to_string_lossy().as_bytes()) {
        let source = b"/dev/null\0";
        unsafe {
            libc::mount(
                source.as_ptr() as *const libc::c_char,
                c_dev_null.as_ptr(),
                std::ptr::null(),
                libc::MS_BIND,
                std::ptr::null(),
            );
        }
    }
    let old_root = new_root.join("oldroot");
    std::fs::create_dir_all(&old_root)?;
    let c_old = std::ffi::CString::new(old_root.to_string_lossy().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "old root has NUL"))?;
    let rc = unsafe {
        libc::syscall(
            libc::SYS_pivot_root,
            c_root.as_ptr(),
            c_old.as_ptr(),
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    std::env::set_current_dir("/")?;
    let old = b"/oldroot\0";
    unsafe {
        libc::umount2(old.as_ptr() as *const libc::c_char, libc::MNT_DETACH);
    }
    let _ = std::fs::remove_dir("/oldroot");
    Ok(())
}

/// The syscalls a confined content process may make under the seccomp
/// allowlist: memory, stdio, time, signals, futex, read-only file access and
/// process information, plus sockets only when the profile allows network.
#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
fn seccomp_allowed_syscalls(network: bool) -> Vec<u32> {
    let mut allowed: Vec<u32> = vec![
        libc::SYS_read as u32,
        libc::SYS_write as u32,
        libc::SYS_readv as u32,
        libc::SYS_writev as u32,
        libc::SYS_pread64 as u32,
        libc::SYS_pwrite64 as u32,
        libc::SYS_close as u32,
        libc::SYS_lseek as u32,
        libc::SYS_fstat as u32,
        libc::SYS_newfstatat as u32,
        libc::SYS_statx as u32,
        libc::SYS_access as u32,
        libc::SYS_faccessat as u32,
        libc::SYS_faccessat2 as u32,
        libc::SYS_open as u32,
        libc::SYS_openat as u32,
        libc::SYS_readlink as u32,
        libc::SYS_readlinkat as u32,
        libc::SYS_getdents64 as u32,
        libc::SYS_getcwd as u32,
        libc::SYS_chdir as u32,
        libc::SYS_fchdir as u32,
        libc::SYS_mmap as u32,
        libc::SYS_mprotect as u32,
        libc::SYS_munmap as u32,
        libc::SYS_brk as u32,
        libc::SYS_mremap as u32,
        libc::SYS_madvise as u32,
        libc::SYS_msync as u32,
        libc::SYS_mincore as u32,
        libc::SYS_rt_sigaction as u32,
        libc::SYS_rt_sigprocmask as u32,
        libc::SYS_rt_sigreturn as u32,
        libc::SYS_rt_sigtimedwait as u32,
        libc::SYS_sigaltstack as u32,
        libc::SYS_ioctl as u32,
        libc::SYS_fcntl as u32,
        libc::SYS_dup as u32,
        libc::SYS_dup2 as u32,
        libc::SYS_dup3 as u32,
        libc::SYS_pipe as u32,
        libc::SYS_pipe2 as u32,
        libc::SYS_poll as u32,
        libc::SYS_ppoll as u32,
        libc::SYS_select as u32,
        libc::SYS_pselect6 as u32,
        libc::SYS_epoll_create1 as u32,
        libc::SYS_epoll_ctl as u32,
        libc::SYS_epoll_wait as u32,
        libc::SYS_epoll_pwait as u32,
        libc::SYS_eventfd2 as u32,
        libc::SYS_futex as u32,
        libc::SYS_sched_yield as u32,
        libc::SYS_sched_getaffinity as u32,
        libc::SYS_clock_gettime as u32,
        libc::SYS_clock_getres as u32,
        libc::SYS_clock_nanosleep as u32,
        libc::SYS_nanosleep as u32,
        libc::SYS_gettimeofday as u32,
        libc::SYS_time as u32,
        libc::SYS_getpid as u32,
        libc::SYS_gettid as u32,
        libc::SYS_getppid as u32,
        libc::SYS_getuid as u32,
        libc::SYS_geteuid as u32,
        libc::SYS_getgid as u32,
        libc::SYS_getegid as u32,
        libc::SYS_uname as u32,
        libc::SYS_getrlimit as u32,
        libc::SYS_prlimit64 as u32,
        libc::SYS_getrusage as u32,
        libc::SYS_arch_prctl as u32,
        libc::SYS_set_tid_address as u32,
        libc::SYS_set_robust_list as u32,
        libc::SYS_get_robust_list as u32,
        libc::SYS_rseq as u32,
        libc::SYS_prctl as u32,
        libc::SYS_getrandom as u32,
        libc::SYS_restart_syscall as u32,
        libc::SYS_membarrier as u32,
        libc::SYS_exit as u32,
        libc::SYS_exit_group as u32,
        libc::SYS_tgkill as u32,
        libc::SYS_tkill as u32,
    ];
    if network {
        allowed.extend_from_slice(&[
            libc::SYS_socket as u32,
            libc::SYS_socketpair as u32,
            libc::SYS_connect as u32,
            libc::SYS_bind as u32,
            libc::SYS_listen as u32,
            libc::SYS_accept as u32,
            libc::SYS_accept4 as u32,
            libc::SYS_sendto as u32,
            libc::SYS_recvfrom as u32,
            libc::SYS_sendmsg as u32,
            libc::SYS_recvmsg as u32,
            libc::SYS_shutdown as u32,
            libc::SYS_getsockopt as u32,
            libc::SYS_setsockopt as u32,
            libc::SYS_getsockname as u32,
            libc::SYS_getpeername as u32,
        ]);
    }
    allowed
}

/// Install a classic seccomp-bpf allowlist that returns `EPERM` for every
/// syscall outside `seccomp_allowed_syscalls`. `no_new_privs` must be set.
#[cfg(target_os = "linux")]
fn apply_seccomp_filter(sandbox: &SandboxProfile) -> io::Result<()> {
    #[cfg(target_arch = "x86_64")]
    {
        const BPF_LD_W_ABS: u16 = 0x20;
        const BPF_JMP_JEQ_K: u16 = 0x15;
        const BPF_RET_K: u16 = 0x06;
        const SECCOMP_RET_ALLOW: u32 = 0x7fff_0000;
        const SECCOMP_RET_ERRNO: u32 = 0x0005_0000;
        const SECCOMP_RET_DATA: u32 = 0x0000_ffff;
        const AUDIT_ARCH_X86_64: u32 = 0xC000_003E;
        let errno_eperm = SECCOMP_RET_ERRNO | (libc::EPERM as u32 & SECCOMP_RET_DATA);
        let stmt = |code: u16, k: u32| libc::sock_filter {
            code,
            jt: 0,
            jf: 0,
            k,
        };
        let jump = |code: u16, k: u32, jt: u8, jf: u8| libc::sock_filter { code, jt, jf, k };
        let mut filter: Vec<libc::sock_filter> = Vec::new();
        // Load the audit arch and refuse anything but x86_64.
        filter.push(stmt(BPF_LD_W_ABS, 4));
        filter.push(jump(BPF_JMP_JEQ_K, AUDIT_ARCH_X86_64, 1, 0));
        filter.push(stmt(BPF_RET_K, errno_eperm));
        // Load the syscall number and allow only the listed syscalls.
        filter.push(stmt(BPF_LD_W_ABS, 0));
        for nr in seccomp_allowed_syscalls(sandbox.network) {
            filter.push(jump(BPF_JMP_JEQ_K, nr, 0, 1));
            filter.push(stmt(BPF_RET_K, SECCOMP_RET_ALLOW));
        }
        filter.push(stmt(BPF_RET_K, errno_eperm));
        let program = libc::sock_fprog {
            len: filter.len() as u16,
            filter: filter.as_ptr() as *mut libc::sock_filter,
        };
        let rc = unsafe {
            libc::prctl(
                libc::PR_SET_SECCOMP,
                libc::SECCOMP_MODE_FILTER as libc::c_ulong,
                &program as *const libc::sock_fprog as libc::c_ulong,
                0,
                0,
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(not(target_arch = "x86_64"))]
    {
        let _ = sandbox;
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "seccomp isolation is only enforced on x86_64 Linux",
        ))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProcessState {
    Starting,
    Running,
    Crashed,
    Terminated,
}

#[derive(Clone, Debug)]
struct SupervisorEntry {
    state: ProcessState,
    crashes: usize,
    last_crash_ms: Option<u64>,
    next_restart_ms: Option<u64>,
    last_crash_reason: Option<String>,
    running_since_ms: Option<u64>,
}

impl SupervisorEntry {
    fn starting() -> SupervisorEntry {
        SupervisorEntry {
            state: ProcessState::Starting,
            crashes: 0,
            last_crash_ms: None,
            next_restart_ms: None,
            last_crash_reason: None,
            running_since_ms: None,
        }
    }
}

/// Tracks process health and allows a bounded number of restarts after a
/// crash before a view is left terminated (and reported to the host). With a
/// backoff configured, restarts wait longer after each crash up to the cap.
#[derive(Clone, Debug)]
pub struct ProcessSupervisor {
    pub max_restarts: usize,
    base_backoff_ms: u64,
    max_backoff_ms: u64,
    stable_after_ms: u64,
    states: BTreeMap<ProcessId, SupervisorEntry>,
}

impl Default for ProcessSupervisor {
    fn default() -> ProcessSupervisor {
        ProcessSupervisor::new(3)
    }
}

impl ProcessSupervisor {
    pub fn new(max_restarts: usize) -> ProcessSupervisor {
        ProcessSupervisor::with_backoff(max_restarts, 0, 0)
    }

    /// A supervisor with exponential restart backoff: `base_backoff_ms` after
    /// the first crash, doubling per crash up to `max_backoff_ms`.
    pub fn with_backoff(
        max_restarts: usize,
        base_backoff_ms: u64,
        max_backoff_ms: u64,
    ) -> ProcessSupervisor {
        ProcessSupervisor {
            max_restarts,
            base_backoff_ms,
            max_backoff_ms: max_backoff_ms.max(base_backoff_ms),
            stable_after_ms: 0,
            states: BTreeMap::new(),
        }
    }

    /// Set how long a running process must stay up before its crash count and
    /// backoff reset (0 disables the reset).
    pub fn with_stability(mut self, stable_after_ms: u64) -> ProcessSupervisor {
        self.stable_after_ms = stable_after_ms;
        self
    }

    pub fn set_stable_after_ms(&mut self, stable_after_ms: u64) {
        self.stable_after_ms = stable_after_ms;
    }

    fn backoff_delay_ms(&self, crashes: usize) -> u64 {
        if crashes == 0 || self.base_backoff_ms == 0 {
            return 0;
        }
        let exponent = (crashes - 1).min(63) as u32;
        let factor = 1u64.checked_shl(exponent).unwrap_or(u64::MAX);
        self.base_backoff_ms
            .saturating_mul(factor)
            .min(self.max_backoff_ms)
    }

    pub fn start(&mut self, id: ProcessId) {
        self.states
            .entry(id)
            .or_insert_with(SupervisorEntry::starting);
    }

    pub fn mark_running(&mut self, id: ProcessId) -> Result<(), ProcessError> {
        let entry = self
            .states
            .get_mut(&id)
            .ok_or(ProcessError::UnknownProcess(id))?;
        entry.state = ProcessState::Running;
        entry.next_restart_ms = None;
        entry.running_since_ms = None;
        Ok(())
    }

    /// Mark a process running at `now_ms`, starting its stability window.
    pub fn mark_running_at(&mut self, id: ProcessId, now_ms: u64) -> Result<(), ProcessError> {
        let entry = self
            .states
            .get_mut(&id)
            .ok_or(ProcessError::UnknownProcess(id))?;
        entry.state = ProcessState::Running;
        entry.next_restart_ms = None;
        entry.running_since_ms = Some(now_ms);
        Ok(())
    }

    /// Record a crash with no timestamp; returns `true` when a restart is
    /// still allowed, `false` once the restart budget is spent.
    pub fn mark_crashed(&mut self, id: ProcessId) -> bool {
        self.mark_crashed_at(id, 0).is_some()
    }

    /// Record a crash at `now_ms`. Returns the next allowed restart time when
    /// a restart is still allowed, or `None` once the budget is spent (the
    /// process becomes terminated).
    pub fn mark_crashed_at(&mut self, id: ProcessId, now_ms: u64) -> Option<u64> {
        self.mark_crashed_at_with_reason(id, now_ms, "")
    }

    /// Record a crash at `now_ms` with a host-readable reason (stored for
    /// diagnostics; the next crash replaces it).
    pub fn mark_crashed_at_with_reason(
        &mut self,
        id: ProcessId,
        now_ms: u64,
        reason: &str,
    ) -> Option<u64> {
        let delay = {
            let crashes = self.states.get(&id).map_or(0, |entry| entry.crashes);
            self.backoff_delay_ms(crashes + 1)
        };
        let entry = self
            .states
            .entry(id)
            .or_insert_with(SupervisorEntry::starting);
        entry.state = ProcessState::Crashed;
        entry.crashes += 1;
        entry.last_crash_ms = Some(now_ms);
        entry.running_since_ms = None;
        entry.last_crash_reason = if reason.is_empty() {
            None
        } else {
            Some(reason.to_string())
        };
        if entry.crashes > self.max_restarts {
            entry.state = ProcessState::Terminated;
            entry.next_restart_ms = None;
            None
        } else {
            let next = now_ms.saturating_add(delay);
            entry.next_restart_ms = Some(next);
            Some(next)
        }
    }

    /// Whether a crashed process's cooldown has elapsed and it may restart.
    pub fn restart_due(&self, id: ProcessId, now_ms: u64) -> bool {
        let Some(entry) = self.states.get(&id) else {
            return false;
        };
        entry.state == ProcessState::Crashed
            && entry.next_restart_ms.map_or(true, |next| now_ms >= next)
    }

    /// Recover immediately (ignoring any backoff cooldown).
    pub fn recover(&mut self, id: ProcessId) -> Result<ProcessState, ProcessError> {
        self.recover_at(id, u64::MAX)
    }

    /// Recover a crashed process at `now_ms`, honouring the restart cooldown.
    pub fn recover_at(&mut self, id: ProcessId, now_ms: u64) -> Result<ProcessState, ProcessError> {
        let limit = self.max_restarts;
        let entry = self
            .states
            .get_mut(&id)
            .ok_or(ProcessError::UnknownProcess(id))?;
        if entry.state == ProcessState::Terminated || entry.crashes > limit {
            entry.state = ProcessState::Terminated;
            return Err(ProcessError::RestartLimitReached { process: id, limit });
        }
        if let Some(retry_at_ms) = entry.next_restart_ms {
            if now_ms < retry_at_ms {
                return Err(ProcessError::RestartCooldown {
                    process: id,
                    retry_at_ms,
                });
            }
        }
        entry.state = ProcessState::Running;
        entry.next_restart_ms = None;
        entry.running_since_ms = Some(now_ms);
        Ok(entry.state)
    }

    /// If a running process has stayed up for the stability window, reset its
    /// crash count and backoff history (returns true when it reset).
    pub fn observe_running_at(&mut self, id: ProcessId, now_ms: u64) -> bool {
        let stable_after_ms = self.stable_after_ms;
        if stable_after_ms == 0 {
            return false;
        }
        let Some(entry) = self.states.get_mut(&id) else {
            return false;
        };
        if entry.state != ProcessState::Running || entry.crashes == 0 {
            return false;
        }
        let Some(since) = entry.running_since_ms else {
            return false;
        };
        if now_ms.saturating_sub(since) < stable_after_ms {
            return false;
        }
        entry.crashes = 0;
        entry.last_crash_reason = None;
        true
    }

    pub fn terminate(&mut self, id: ProcessId) -> bool {
        if let Some(entry) = self.states.get_mut(&id) {
            entry.state = ProcessState::Terminated;
            entry.next_restart_ms = None;
            entry.running_since_ms = None;
            true
        } else {
            false
        }
    }

    pub fn state(&self, id: ProcessId) -> Option<ProcessState> {
        self.states.get(&id).map(|entry| entry.state)
    }

    pub fn crashes(&self, id: ProcessId) -> usize {
        self.states.get(&id).map_or(0, |entry| entry.crashes)
    }

    pub fn last_crash_ms(&self, id: ProcessId) -> Option<u64> {
        self.states.get(&id).and_then(|entry| entry.last_crash_ms)
    }

    pub fn next_restart_ms(&self, id: ProcessId) -> Option<u64> {
        self.states.get(&id).and_then(|entry| entry.next_restart_ms)
    }

    pub fn last_crash_reason(&self, id: ProcessId) -> Option<&str> {
        self.states
            .get(&id)
            .and_then(|entry| entry.last_crash_reason.as_deref())
    }

    pub fn running_since_ms(&self, id: ProcessId) -> Option<u64> {
        self.states.get(&id).and_then(|entry| entry.running_since_ms)
    }
}

/// Human-readable exit reason for a dead content process.
fn exit_reason(status: std::process::ExitStatus) -> String {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(signal) = status.signal() {
            return format!("content process terminated by signal {signal}");
        }
    }
    match status.code() {
        Some(0) => "content process exited".to_string(),
        Some(code) => format!("content process exited with status {code}"),
        None => format!("content process exited: {status}"),
    }
}

/// What polling a spawned content process found.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChildHealth {
    /// The child is still running; its stability window was observed.
    Running,
    /// The child exited; the crash is recorded and `next_restart_ms` is the
    /// next allowed restart time (`None` once the restart budget is spent).
    Exited {
        reason: String,
        next_restart_ms: Option<u64>,
    },
}

/// What the host did with one inbound content-process message.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HostMessageOutcome {
    /// The message passed ownership checks and carried no host action.
    Accepted,
    /// The host must answer the process's `ping`.
    Reply(crate::ipc::IpcMessage),
    /// The process reported a crash; the crash is recorded with its reason
    /// and the next allowed restart time (`None` once the budget is spent).
    Crash {
        reason: String,
        next_restart_ms: Option<u64>,
    },
    /// The process announced a clean shutdown and was released.
    Shutdown { reason: String },
}

/// One content process's health record for the host's crash/status UI.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcessCrashReport {
    pub process: ProcessId,
    pub site: SiteKey,
    pub sandbox: String,
    pub views: Vec<u64>,
    pub state: ProcessState,
    pub crashes: usize,
    pub last_crash_ms: Option<u64>,
    pub last_crash_reason: Option<String>,
    pub next_restart_ms: Option<u64>,
    pub running_since_ms: Option<u64>,
}

/// Host-side window state observed from a content process's IPC messages.
#[derive(Clone, Debug, Default)]
struct HostWindowState {
    surface: Option<crate::content_process::SurfaceInfo>,
    last_frame_sequence: Option<u64>,
    frames: u64,
    inputs: u64,
    actions: u64,
}

/// Host-side coordinator for the content-process split: owns the view/process
/// table, the isolation policy and the crash/restart supervisor so the host
/// opens views, routes IPC, observes crashes and cleans up terminated
/// processes in one place.
#[derive(Clone, Debug)]
pub struct ProcessHost {
    pub policy: ProcessPolicy,
    pub table: ProcessTable,
    pub supervisor: ProcessSupervisor,
    windows: BTreeMap<u64, HostWindowState>,
}

impl ProcessHost {
    pub fn new(policy: ProcessPolicy, supervisor: ProcessSupervisor) -> ProcessHost {
        ProcessHost {
            policy,
            table: ProcessTable::new(),
            supervisor,
            windows: BTreeMap::new(),
        }
    }

    /// Route a window to its page URL's content process and start supervising
    /// a newly created process.
    pub fn open_view(
        &mut self,
        window_id: u64,
        url: &str,
        profile: impl Into<String>,
        now_ms: u64,
    ) -> Result<ProcessId, ProcessError> {
        let site = SiteKey::from_url(url, profile)
            .ok_or_else(|| ProcessError::InvalidUrl(url.to_string()))?;
        let id = self.bind_view_with_reap(window_id, site)?;
        match self.supervisor.state(id) {
            None => {
                self.supervisor.start(id);
                self.supervisor.mark_running_at(id, now_ms)?;
            }
            Some(ProcessState::Starting) => {
                self.supervisor.mark_running_at(id, now_ms)?;
            }
            Some(_) => {}
        }
        Ok(id)
    }

    /// Route a window to a new page URL, switching content process on a
    /// cross-site navigation and supervising the new process.
    pub fn navigate_view(
        &mut self,
        window_id: u64,
        url: &str,
        profile: impl Into<String>,
        now_ms: u64,
    ) -> Result<ViewNavigation, ProcessError> {
        let site = SiteKey::from_url(url, profile)
            .ok_or_else(|| ProcessError::InvalidUrl(url.to_string()))?;
        let navigation = match self.table.navigate_view(window_id, site.clone(), &self.policy) {
            Err(ProcessError::LimitReached { limit }) => {
                if self.reap_idle_processes().is_empty() {
                    return Err(ProcessError::LimitReached { limit });
                }
                self.table.navigate_view(window_id, site, &self.policy)?
            }
            other => other?,
        };
        if navigation.switched {
            match self.supervisor.state(navigation.process) {
                None => {
                    self.supervisor.start(navigation.process);
                    self.supervisor.mark_running_at(navigation.process, now_ms)?;
                }
                Some(ProcessState::Starting) => {
                    self.supervisor.mark_running_at(navigation.process, now_ms)?;
                }
                Some(_) => {}
            }
        }
        if let Some(old) = navigation.released {
            self.supervisor.terminate(old);
        }
        Ok(navigation)
    }

    /// The last surface configured for a routed window by its content process.
    pub fn window_surface(
        &self,
        window_id: u64,
    ) -> Option<&crate::content_process::SurfaceInfo> {
        self.windows
            .get(&window_id)
            .and_then(|state| state.surface.as_ref())
    }

    /// `(frames, last sequence)` recorded for a routed window.
    pub fn window_frames(&self, window_id: u64) -> (u64, Option<u64>) {
        self.windows.get(&window_id).map_or((0, None), |state| {
            (state.frames, state.last_frame_sequence)
        })
    }

    /// `(inputs, actions)` recorded for a routed window.
    pub fn window_events(&self, window_id: u64) -> (u64, u64) {
        self.windows
            .get(&window_id)
            .map_or((0, 0), |state| (state.inputs, state.actions))
    }

    /// The content process currently routing a window.
    pub fn view_process(&self, window_id: u64) -> Option<ProcessId> {
        self.table.view_process(window_id)
    }

    /// Build the sandboxed launch specification for an existing content
    /// process.
    pub fn launch_plan(
        &self,
        id: ProcessId,
        program: impl Into<String>,
    ) -> Result<ProcessLaunch, ProcessError> {
        let spec = self
            .table
            .spec(id)
            .ok_or(ProcessError::UnknownProcess(id))?;
        spec.sandbox.validate()?;
        Ok(ProcessLaunch::for_content_process(program, spec))
    }

    /// Spawn a content process from a launch matching `id`'s site, complete
    /// the IPC handshake and mark the process running.
    pub fn spawn_launch(
        &mut self,
        id: ProcessId,
        launch: &ProcessLaunch,
        now_ms: u64,
    ) -> Result<crate::content_process::SpawnedContentProcess, ProcessError> {
        let site = self
            .table
            .spec(id)
            .ok_or(ProcessError::UnknownProcess(id))?
            .site
            .clone();
        if launch.site != site {
            return Err(ProcessError::SiteIsolationViolation {
                process: id,
                expected: site,
                actual: launch.site.clone(),
            });
        }
        launch.sandbox.validate()?;
        let mut spawned = match crate::content_process::SpawnedContentProcess::spawn(launch) {
            Ok(spawned) => spawned,
            Err(error) => {
                let message = error.to_string();
                self.process_crashed(id, now_ms, &format!("launch failed: {message}"));
                return Err(ProcessError::LaunchFailed(message));
            }
        };
        if let Err(error) = spawned.accept_handshake(&site, id.0) {
            let message = error.to_string();
            self.process_crashed(id, now_ms, &format!("handshake failed: {message}"));
            return Err(ProcessError::LaunchFailed(message));
        }
        if self.supervisor.state(id).is_none() {
            self.supervisor.start(id);
        }
        self.supervisor.mark_running_at(id, now_ms)?;
        Ok(spawned)
    }

    /// Drop a window's routing binding without tearing down the process.
    pub fn close_view(&mut self, window_id: u64) -> Option<ProcessId> {
        let process = self.table.release_view(window_id);
        self.windows.remove(&window_id);
        process
    }

    /// Check that an inbound IPC message from `sender` names only a window it
    /// owns.
    pub fn route_message(
        &self,
        sender: ProcessId,
        message: &crate::ipc::IpcMessage,
    ) -> Result<(), ProcessError> {
        self.table.check_ipc_sender(sender, message)
    }

    /// Consume one IPC message from a content process: enforce window
    /// ownership, answer pings, record crash notices (with backoff) and
    /// release cleanly shut-down processes.
    pub fn ingest_message(
        &mut self,
        sender: ProcessId,
        message: &crate::ipc::IpcMessage,
        now_ms: u64,
    ) -> Result<HostMessageOutcome, ProcessError> {
        use crate::ipc::IpcMessage;
        self.route_message(sender, message)?;
        match message {
            IpcMessage::Surface {
                window_id,
                width,
                height,
                format,
            } => {
                let state = self.windows.entry(*window_id).or_default();
                state.surface = Some(crate::content_process::SurfaceInfo {
                    window_id: *window_id,
                    width: *width,
                    height: *height,
                    format: format.clone(),
                });
            }
            IpcMessage::Frame {
                window_id, sequence, ..
            } => {
                let state = self.windows.entry(*window_id).or_default();
                state.last_frame_sequence = Some(*sequence);
                state.frames += 1;
            }
            IpcMessage::Input { window_id, .. } => {
                self.windows.entry(*window_id).or_default().inputs += 1;
            }
            IpcMessage::Action { window_id, .. } => {
                self.windows.entry(*window_id).or_default().actions += 1;
            }
            _ => {}
        }
        Ok(match message {
            IpcMessage::Crash { process_id, reason } => {
                if *process_id != sender.0 {
                    return Err(ProcessError::CrashSenderMismatch {
                        sender,
                        claimed: *process_id,
                    });
                }
                let next_restart_ms = self.process_crashed(sender, now_ms, reason);
                HostMessageOutcome::Crash {
                    reason: reason.clone(),
                    next_restart_ms,
                }
            }
            IpcMessage::Shutdown { reason } => {
                self.release_process(sender);
                HostMessageOutcome::Shutdown {
                    reason: reason.clone(),
                }
            }
            IpcMessage::Ping { id } => {
                HostMessageOutcome::Reply(IpcMessage::Pong { id: *id })
            }
            _ => HostMessageOutcome::Accepted,
        })
    }

    fn bind_view_with_reap(
        &mut self,
        window_id: u64,
        site: SiteKey,
    ) -> Result<ProcessId, ProcessError> {
        match self.table.bind_view(window_id, site.clone(), &self.policy) {
            Err(ProcessError::LimitReached { limit }) => {
                if self.reap_idle_processes().is_empty() {
                    return Err(ProcessError::LimitReached { limit });
                }
                self.table.bind_view(window_id, site, &self.policy)
            }
            other => other,
        }
    }

    /// Record a content-process crash and return the next allowed restart
    /// time. Once the restart budget is spent the process is released from
    /// the view table.
    pub fn process_crashed(
        &mut self,
        id: ProcessId,
        now_ms: u64,
        reason: &str,
    ) -> Option<u64> {
        let next = self
            .supervisor
            .mark_crashed_at_with_reason(id, now_ms, reason);
        if next.is_none() {
            self.release_process(id);
        }
        next
    }

    /// Recover a crashed process when its backoff cooldown has elapsed.
    pub fn restart_due(
        &mut self,
        id: ProcessId,
        now_ms: u64,
    ) -> Result<Option<ProcessState>, ProcessError> {
        if !self.supervisor.restart_due(id, now_ms) {
            return Ok(None);
        }
        Ok(Some(self.supervisor.recover_at(id, now_ms)?))
    }

    /// Let the supervisor observe a running process's stability window.
    pub fn observe_running(&mut self, id: ProcessId, now_ms: u64) -> bool {
        self.supervisor.observe_running_at(id, now_ms)
    }

    /// Snapshot a content process for relaunch after a crash: the restart
    /// cooldown must have elapsed and the restart budget must remain. The new
    /// child gets a fresh launch plan from `program`, completes the handshake
    /// and is marked running.
    pub fn relaunch_crashed(
        &mut self,
        id: ProcessId,
        program: impl Into<String>,
        now_ms: u64,
    ) -> Result<crate::content_process::SpawnedContentProcess, ProcessError> {
        match self.supervisor.state(id) {
            None => return Err(ProcessError::UnknownProcess(id)),
            Some(ProcessState::Terminated) => {
                return Err(ProcessError::RestartLimitReached {
                    process: id,
                    limit: self.supervisor.max_restarts,
                });
            }
            Some(ProcessState::Crashed) => {}
            Some(state) => {
                return Err(ProcessError::LaunchFailed(format!(
                    "process {} is {state:?}, not crashed",
                    id.0
                )));
            }
        }
        if !self.supervisor.restart_due(id, now_ms) {
            let retry_at_ms = self.supervisor.next_restart_ms(id).unwrap_or(now_ms);
            return Err(ProcessError::RestartCooldown {
                process: id,
                retry_at_ms,
            });
        }
        let launch = self.launch_plan(id, program)?;
        self.spawn_launch(id, &launch, now_ms)
    }

    /// Relaunch every crashed process whose backoff has elapsed at `now_ms`,
    /// asking `program` for each launch path. A failed launch leaves that
    /// process crashed for the next pass.
    pub fn relaunch_due(
        &mut self,
        program: impl Fn(ProcessId) -> String,
        now_ms: u64,
    ) -> Vec<(
        ProcessId,
        Result<crate::content_process::SpawnedContentProcess, ProcessError>,
    )> {
        let due = self.due_restarts(now_ms);
        let mut results = Vec::with_capacity(due.len());
        for id in due {
            let result = self.relaunch_crashed(id, program(id), now_ms);
            results.push((id, result));
        }
        results
    }

    /// Poll a spawned content process: a running child advances the stability
    /// window, while an exited child becomes a recorded crash with the exit
    /// reason and the next allowed restart time.
    pub fn check_child(
        &mut self,
        id: ProcessId,
        spawned: &mut crate::content_process::SpawnedContentProcess,
        now_ms: u64,
    ) -> Result<ChildHealth, ProcessError> {
        if self.table.spec(id).is_none() {
            return Err(ProcessError::UnknownProcess(id));
        }
        let status = spawned
            .try_wait()
            .map_err(|error| ProcessError::WaitFailed(error.to_string()))?;
        let Some(status) = status else {
            self.supervisor.observe_running_at(id, now_ms);
            return Ok(ChildHealth::Running);
        };
        let reason = exit_reason(status);
        let next_restart_ms = self.process_crashed(id, now_ms, &reason);
        Ok(ChildHealth::Exited {
            reason,
            next_restart_ms,
        })
    }

    /// The health report of every live content process, by process id.
    pub fn crash_reports(&self) -> Vec<ProcessCrashReport> {
        self.table
            .processes()
            .into_iter()
            .map(|spec| ProcessCrashReport {
                process: spec.id,
                site: spec.site.clone(),
                sandbox: spec.sandbox.name.clone(),
                views: self.table.views_for(spec.id),
                state: self
                    .supervisor
                    .state(spec.id)
                    .unwrap_or(ProcessState::Starting),
                crashes: self.supervisor.crashes(spec.id),
                last_crash_ms: self.supervisor.last_crash_ms(spec.id),
                last_crash_reason: self
                    .supervisor
                    .last_crash_reason(spec.id)
                    .map(|reason| reason.to_string()),
                next_restart_ms: self.supervisor.next_restart_ms(spec.id),
                running_since_ms: self.supervisor.running_since_ms(spec.id),
            })
            .collect()
    }

    /// Crashed processes whose backoff cooldown has elapsed at `now_ms`.
    pub fn due_restarts(&self, now_ms: u64) -> Vec<ProcessId> {
        self.table
            .processes()
            .into_iter()
            .filter(|spec| self.supervisor.restart_due(spec.id, now_ms))
            .map(|spec| spec.id)
            .collect()
    }

    /// Close a view's routing binding; when it was its process's last view,
    /// release and terminate that process too. Returns `(closed, released)`.
    pub fn close_view_if_idle(&mut self, window_id: u64) -> (Option<ProcessId>, Option<ProcessId>) {
        let Some(process) = self.close_view(window_id) else {
            return (None, None);
        };
        if self.table.views_for(process).is_empty() && self.release_process(process) {
            (Some(process), Some(process))
        } else {
            (Some(process), None)
        }
    }

    /// Release and terminate every content process with no window views.
    pub fn reap_idle_processes(&mut self) -> Vec<ProcessId> {
        let idle: Vec<ProcessId> = self
            .table
            .processes()
            .into_iter()
            .filter(|spec| self.table.views_for(spec.id).is_empty())
            .map(|spec| spec.id)
            .collect();
        let mut reaped = Vec::new();
        for id in idle {
            if self.release_process(id) {
                reaped.push(id);
            }
        }
        reaped
    }

    /// Terminate and remove a content process and all its view bindings.
    pub fn release_process(&mut self, id: ProcessId) -> bool {
        let views = self.table.views_for(id);
        let released = self.table.release(id);
        for window_id in views {
            self.windows.remove(&window_id);
        }
        let terminated = self.supervisor.terminate(id);
        released || terminated
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn isolation_reuses_same_site_and_separates_origins_and_profiles() {
        let policy = ProcessPolicy::default();
        let mut table = ProcessTable::new();
        let a = SiteKey::new("https://example.test", "default");
        let a2 = SiteKey::new("https://example.test", "default");
        let other = SiteKey::new("https://other.test", "default");
        let profile = SiteKey::new("https://example.test", "private");

        let first = table.acquire(a.clone(), &policy).unwrap();
        assert_eq!(table.acquire(a2, &policy).unwrap(), first);
        let second = table.acquire(other.clone(), &policy).unwrap();
        let third = table.acquire(profile.clone(), &policy).unwrap();
        assert_ne!(first, second);
        assert_ne!(first, third);
        assert_eq!(table.process_count(), 3);
        assert_eq!(table.process_for(&a, &policy), Some(first));
        assert_eq!(table.spec(first).unwrap().sandbox, SandboxProfile::untrusted());
        assert!(!table.spec(first).unwrap().sandbox.allows_route_bridge());

        assert!(table.check_view(first, &a, &policy).is_ok());
        assert!(matches!(
            table.check_view(first, &other, &policy),
            Err(ProcessError::SiteIsolationViolation { .. })
        ));
        assert!(table.release(third));
        assert!(!table.release(third));
        assert!(!table.spec(third).is_some());
    }

    #[test]
    fn isolation_can_share_processes_and_enforces_the_process_limit() {
        let mut shared = ProcessPolicy::default();
        shared.isolate_sites = false;
        shared.isolate_profiles = false;
        let mut table = ProcessTable::new();
        let a = SiteKey::new("https://a.test", "one");
        let b = SiteKey::new("https://b.test", "two");
        let id = table.acquire(a.clone(), &shared).unwrap();
        assert_eq!(table.acquire(b.clone(), &shared).unwrap(), id);
        assert_eq!(table.process_count(), 1);

        let limited = ProcessPolicy {
            max_processes: 1,
            ..ProcessPolicy::default()
        };
        let mut table = ProcessTable::new();
        assert!(table.acquire(a, &limited).is_ok());
        assert_eq!(
            table.acquire(b, &limited),
            Err(ProcessError::LimitReached { limit: 1 })
        );
    }

    #[test]
    fn sandbox_profiles_encode_the_house_floor() {
        let untrusted = SandboxProfile::untrusted();
        assert!(untrusted.allows_network());
        assert!(!untrusted.allows_route_bridge());
        assert!(!untrusted.allows_device("camera"));
        assert!(untrusted.filesystem_read_roots.is_empty());
        let first = SandboxProfile::first_party();
        assert!(first.allows_route_bridge());
    }

    #[test]
    fn supervisor_restarts_a_crashed_process_a_bounded_number_of_times() {
        let mut supervisor = ProcessSupervisor::new(2);
        let id = ProcessId(1);
        supervisor.start(id);
        assert_eq!(supervisor.state(id), Some(ProcessState::Starting));
        supervisor.mark_running(id).unwrap();
        assert!(supervisor.mark_crashed(id));
        assert_eq!(supervisor.state(id), Some(ProcessState::Crashed));
        assert_eq!(supervisor.crashes(id), 1);
        assert_eq!(supervisor.recover(id), Ok(ProcessState::Running));
        assert!(supervisor.mark_crashed(id));
        assert!(!supervisor.mark_crashed(id), "third crash exceeds the budget");
        assert_eq!(supervisor.state(id), Some(ProcessState::Terminated));
        assert!(matches!(
            supervisor.recover(id),
            Err(ProcessError::RestartLimitReached { .. })
        ));
        assert!(supervisor.terminate(id));
        assert!(!supervisor.terminate(ProcessId(9)));
    }

    #[test]
    fn site_keys_build_from_urls_and_views_route_to_processes() {
        assert_eq!(
            SiteKey::from_url("HTTPS://Example.TEST:443/Path?q=1", "default"),
            Some(SiteKey::new("https://example.test", "default"))
        );
        assert_eq!(
            SiteKey::from_url("http://example.test:80/", "default"),
            Some(SiteKey::new("http://example.test", "default"))
        );
        assert_eq!(
            SiteKey::from_url("http://example.test:8080/", "default"),
            Some(SiteKey::new("http://example.test:8080", "default"))
        );
        assert_eq!(SiteKey::from_url("about:blank", "default"), None);
        assert_eq!(SiteKey::from_url("/relative/path", "default"), None);

        let policy = ProcessPolicy::default();
        let mut table = ProcessTable::new();
        let first = table
            .bind_view_url(7, "https://example.test/a", "default", &policy)
            .unwrap();
        let same = table
            .bind_view_url(8, "https://example.test/b", "default", &policy)
            .unwrap();
        let other = table
            .bind_view_url(9, "https://other.test/", "default", &policy)
            .unwrap();
        assert_eq!(first, same);
        assert_ne!(first, other);
        assert_eq!(table.view_process(7), Some(first));
        assert_eq!(table.view_process(9), Some(other));
        assert_eq!(table.views_for(first), vec![7, 8]);
        assert_eq!(table.release_view(7), Some(first));
        assert_eq!(table.view_process(7), None);
        assert_eq!(table.views_for(first), vec![8]);
        assert!(matches!(
            table.acquire_url("about:blank", "default", &policy),
            Err(ProcessError::InvalidUrl(url)) if url == "about:blank"
        ));
        assert!(table.release(first));
        assert_eq!(table.view_process(8), None, "releasing a process drops its views");
    }

    #[test]
    fn launch_spec_encodes_site_sandbox_and_clears_environment() {
        let sandbox = SandboxProfile {
            name: "kiosk".to_string(),
            filesystem_read_roots: vec!["/assets".to_string()],
            filesystem_write_roots: vec!["/tmp/jawn".to_string()],
            network: false,
            devices: vec!["camera".to_string()],
            route_bridge: true,
            limits: SandboxLimits {
                max_memory_bytes: Some(128 * 1024 * 1024),
                max_open_files: Some(64),
                max_cpu_ms: Some(2_000),
                max_file_size_bytes: Some(8 * 1024 * 1024),
            },
            isolation: SandboxIsolation {
                user: true,
                pid: true,
                mount: false,
                no_new_privs: true,
            },
        };
        let spec = ProcessSpec {
            id: ProcessId(5),
            site: SiteKey::new("https://example.test", "work"),
            sandbox,
        };
        let launch = ProcessLaunch::for_content_process("jawn-web", &spec);
        assert_eq!(launch.program, "jawn-web");
        assert!(launch.args.contains(&CONTENT_PROCESS_FLAG.to_string()));
        assert!(launch.args.contains(&"--ipc-stdio".to_string()));
        assert!(launch.args.contains(&"https://example.test".to_string()));
        assert!(launch.args.contains(&"work".to_string()));
        assert!(launch.args.contains(&"kiosk".to_string()));
        assert!(launch.args.contains(&"--no-network".to_string()));
        assert!(launch.args.contains(&"--read-root".to_string()));
        assert!(launch.args.contains(&"--write-root".to_string()));
        assert!(launch.args.contains(&"--device".to_string()));
        assert!(launch.args.contains(&"--limit-memory".to_string()));
        assert!(launch.args.contains(&"--limit-open-files".to_string()));
        assert!(launch.args.contains(&"--limit-cpu-ms".to_string()));
        assert!(launch.args.contains(&"--limit-file-size".to_string()));
        assert!(launch.args.contains(&"--unshare-net".to_string()));
        assert!(launch.args.contains(&"--unshare-user".to_string()));
        assert!(launch.args.contains(&"--unshare-pid".to_string()));
        assert!(launch.args.contains(&"--no-new-privs".to_string()));
        assert!(!launch.args.contains(&"--unshare-mount".to_string()));
        assert!(!launch.args.contains(&"--no-route-bridge".to_string()));
        assert!(launch
            .env
            .contains(&("JAWNOS_SITE".to_string(), "https://example.test".to_string())));

        let command = launch.command();
        assert_eq!(command.get_program(), "jawn-web");
        assert_eq!(command.get_args().count(), launch.args.len());
        assert_eq!(command.get_envs().count(), launch.env.len());
        assert!(command.get_envs().any(|(key, value)| {
            key == "JAWNOS_PROFILE" && value == Some(std::ffi::OsStr::new("work"))
        }));
    }

    #[cfg(unix)]
    #[test]
    fn spawned_content_process_gets_the_cleared_house_environment() {
        let launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec![
                "-c".to_string(),
                "test -z \"$HOME\" && test \"$JAWNOS_SITE\" = \"https://example.test\"".to_string(),
            ],
            env: vec![(
                "JAWNOS_SITE".to_string(),
                "https://example.test".to_string(),
            )],
            working_directory: None,
            site: SiteKey::new("https://example.test", "default"),
            sandbox: SandboxProfile::untrusted(),
        };
        let mut child = launch.spawn().unwrap();
        assert!(child.wait().unwrap().success());
    }

    #[test]
    fn supervisor_backoff_waits_between_restarts_and_caps_the_delay() {
        let mut supervisor = ProcessSupervisor::with_backoff(3, 100, 250);
        let id = ProcessId(1);
        supervisor.start(id);
        supervisor.mark_running(id).unwrap();

        assert_eq!(supervisor.mark_crashed_at(id, 1_000), Some(1_100));
        assert_eq!(supervisor.state(id), Some(ProcessState::Crashed));
        assert_eq!(supervisor.last_crash_ms(id), Some(1_000));
        assert_eq!(supervisor.next_restart_ms(id), Some(1_100));
        assert!(!supervisor.restart_due(id, 1_099));
        assert!(supervisor.restart_due(id, 1_100));
        assert_eq!(
            supervisor.recover_at(id, 1_099),
            Err(ProcessError::RestartCooldown {
                process: id,
                retry_at_ms: 1_100,
            })
        );
        assert_eq!(supervisor.recover_at(id, 1_100), Ok(ProcessState::Running));
        assert_eq!(supervisor.next_restart_ms(id), None);

        assert_eq!(supervisor.mark_crashed_at(id, 2_000), Some(2_200));
        assert_eq!(supervisor.recover_at(id, 2_200), Ok(ProcessState::Running));
        assert_eq!(
            supervisor.mark_crashed_at(id, 3_000),
            Some(3_250),
            "the third crash is capped at max_backoff_ms"
        );
        assert_eq!(supervisor.recover_at(id, 3_250), Ok(ProcessState::Running));
        assert_eq!(supervisor.mark_crashed_at(id, 4_000), None);
        assert_eq!(supervisor.state(id), Some(ProcessState::Terminated));
        assert_eq!(supervisor.crashes(id), 4);
        assert!(matches!(
            supervisor.recover_at(id, 9_999),
            Err(ProcessError::RestartLimitReached { .. })
        ));
    }

    #[test]
    fn sandbox_paths_stay_within_configured_roots() {
        let untrusted = SandboxProfile::untrusted();
        assert!(!untrusted.allows_read_path("/assets/app.css"));
        assert!(!untrusted.allows_write_path("/tmp/jawn"));
        let sandbox = SandboxProfile {
            name: "host-test".to_string(),
            filesystem_read_roots: vec!["/assets/".to_string()],
            filesystem_write_roots: vec!["/tmp/jawn".to_string()],
            network: true,
            devices: vec!["camera".to_string()],
            route_bridge: false,
            limits: SandboxLimits::unlimited(),
            isolation: SandboxIsolation::default(),
        };
        assert!(sandbox.allows_read_path("/assets/app.css"));
        assert!(sandbox.allows_read_path("/assets"));
        assert!(sandbox.allows_read_path("/assets/./css/../img/a.png"));
        assert!(!sandbox.allows_read_path("/assets2/app.css"));
        assert!(!sandbox.allows_read_path("/assets/../secret"));
        assert!(!sandbox.allows_read_path("assets/app.css"));
        assert!(!sandbox.allows_read_path("/../assets/app.css"));
        assert!(sandbox.allows_write_path("/tmp/jawn/out.bin"));
        assert!(!sandbox.allows_write_path("/tmp/jawn2/out.bin"));
        assert!(!sandbox.allows_write_path("/tmp/jawn/../other"));
        sandbox.validate().unwrap();
    }

    #[test]
    fn sandbox_profile_validation_rejects_bad_roots_names_and_devices() {
        let mut profile = SandboxProfile::untrusted();
        profile.validate().unwrap();
        profile.name = " ".to_string();
        assert!(matches!(
            profile.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
        let mut profile = SandboxProfile::untrusted();
        profile
            .filesystem_read_roots
            .push("relative/root".to_string());
        assert!(matches!(
            profile.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
        let mut profile = SandboxProfile::untrusted();
        profile.filesystem_read_roots = vec!["/r".to_string(); MAX_SANDBOX_ROOTS + 1];
        assert!(matches!(
            profile.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
        let mut profile = SandboxProfile::untrusted();
        profile.devices.push(String::new());
        assert!(matches!(
            profile.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
        let mut profile = SandboxProfile::untrusted();
        profile.devices = vec!["camera".to_string(); MAX_SANDBOX_DEVICES + 1];
        assert!(matches!(
            profile.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
    }

    #[test]
    fn inbound_ipc_from_a_process_must_own_its_window() {
        use crate::ipc::IpcMessage;

        let policy = ProcessPolicy::default();
        let mut table = ProcessTable::new();
        let first = table
            .bind_view_url(7, "https://a.test/", "default", &policy)
            .unwrap();
        let other = table
            .bind_view_url(8, "https://b.test/", "default", &policy)
            .unwrap();
        assert_ne!(first, other);
        let frame = IpcMessage::Frame {
            window_id: 7,
            sequence: 1,
            damage: None,
        };
        assert!(table.check_ipc_sender(first, &frame).is_ok());
        assert_eq!(
            table.check_ipc_sender(other, &frame),
            Err(ProcessError::WindowOwnership {
                window_id: 7,
                sender: other,
                owner: first,
            })
        );
        assert!(table
            .check_ipc_sender(first, &IpcMessage::Ping { id: 1 })
            .is_ok());
        assert_eq!(
            table.check_ipc_sender(
                first,
                &IpcMessage::Input {
                    window_id: 99,
                    kind: "key".to_string(),
                    detail: String::new(),
                }
            ),
            Err(ProcessError::UnroutedWindow { window_id: 99 })
        );
        assert_eq!(
            table.check_ipc_sender(ProcessId(99), &IpcMessage::Ping { id: 1 }),
            Err(ProcessError::UnknownProcess(ProcessId(99)))
        );
    }

    #[test]
    fn supervisor_records_crash_reasons_and_resets_after_stable_uptime() {
        let mut supervisor =
            ProcessSupervisor::with_backoff(3, 100, 1_000).with_stability(5_000);
        let id = ProcessId(2);
        supervisor.start(id);
        supervisor.mark_running_at(id, 100).unwrap();
        assert_eq!(supervisor.running_since_ms(id), Some(100));
        assert_eq!(
            supervisor.mark_crashed_at_with_reason(id, 1_000, "script oom"),
            Some(1_100)
        );
        assert_eq!(supervisor.last_crash_reason(id), Some("script oom"));
        assert_eq!(supervisor.recover_at(id, 1_100), Ok(ProcessState::Running));
        assert_eq!(supervisor.running_since_ms(id), Some(1_100));
        assert!(!supervisor.observe_running_at(id, 6_099));
        assert!(supervisor.observe_running_at(id, 6_100));
        assert_eq!(supervisor.crashes(id), 0);
        assert_eq!(supervisor.last_crash_reason(id), None);
        assert_eq!(
            supervisor.mark_crashed_at(id, 7_000),
            Some(7_100),
            "backoff restarts at the base delay after a stable run"
        );

        let mut plain = ProcessSupervisor::new(2);
        plain.start(id);
        plain.mark_running_at(id, 0).unwrap();
        plain.mark_crashed_at(id, 10);
        plain.recover_at(id, 10).unwrap();
        assert!(!plain.observe_running_at(id, 999_999));
    }

    #[test]
    fn process_host_routes_messages_crashes_restarts_and_cleans_up() {
        use crate::ipc::IpcMessage;

        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(1, 100, 500).with_stability(1_000),
        );
        let id = host
            .open_view(7, "https://a.test/x", "default", 1_000)
            .unwrap();
        let other = host
            .open_view(8, "https://b.test/", "default", 1_000)
            .unwrap();
        assert_ne!(id, other);
        assert_eq!(host.table.view_process(7), Some(id));
        let frame = IpcMessage::Frame {
            window_id: 7,
            sequence: 1,
            damage: None,
        };
        assert!(host.route_message(id, &frame).is_ok());
        assert!(matches!(
            host.route_message(other, &frame),
            Err(ProcessError::WindowOwnership { .. })
        ));

        assert_eq!(host.process_crashed(id, 2_000, "oom"), Some(2_100));
        assert_eq!(host.supervisor.last_crash_reason(id), Some("oom"));
        assert_eq!(host.restart_due(id, 2_099).unwrap(), None);
        assert_eq!(
            host.restart_due(id, 2_100).unwrap(),
            Some(ProcessState::Running)
        );
        assert_eq!(host.close_view(7), Some(id));
        assert_eq!(host.table.view_process(7), None);

        assert_eq!(host.process_crashed(id, 3_000, "again"), None);
        assert_eq!(
            host.supervisor.state(id),
            Some(ProcessState::Terminated)
        );
        assert!(host.table.spec(id).is_none(), "terminated process is released");
        assert!(host.table.view_process(8) == Some(other));
        assert!(!host.release_process(ProcessId(99)));
        assert!(host.release_process(other));
        assert_eq!(host.table.process_count(), 0);
    }

    #[test]
    fn sandbox_limits_validate_and_carry_presets() {
        let limits = SandboxLimits::content_process();
        assert!(limits.is_limited());
        assert_eq!(limits.max_memory_bytes, Some(DEFAULT_SANDBOX_MEMORY_BYTES));
        assert_eq!(limits.max_open_files, Some(DEFAULT_SANDBOX_OPEN_FILES));
        assert_eq!(limits.max_cpu_ms, Some(DEFAULT_SANDBOX_CPU_MS));
        assert_eq!(
            limits.max_file_size_bytes,
            Some(DEFAULT_SANDBOX_FILE_SIZE_BYTES)
        );
        limits.validate().unwrap();
        assert!(!SandboxLimits::unlimited().is_limited());
        SandboxLimits::unlimited().validate().unwrap();

        let mut bad = SandboxLimits::unlimited();
        bad.max_memory_bytes = Some(0);
        assert!(matches!(
            bad.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
        bad = SandboxLimits::unlimited();
        bad.max_open_files = Some(0);
        assert!(matches!(
            bad.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
        bad = SandboxLimits::unlimited();
        bad.max_cpu_ms = Some(0);
        assert!(matches!(
            bad.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
        bad = SandboxLimits::unlimited();
        bad.max_file_size_bytes = Some(0);
        assert!(matches!(
            bad.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));

        let mut profile = SandboxProfile::untrusted();
        profile.limits.max_memory_bytes = Some(0);
        assert!(matches!(
            profile.validate(),
            Err(ProcessError::InvalidSandbox(_))
        ));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn spawned_process_applies_resource_limits_and_no_new_privs() {
        let mut sandbox = SandboxProfile::untrusted();
        sandbox.limits = SandboxLimits {
            max_memory_bytes: None,
            max_open_files: Some(64),
            max_cpu_ms: Some(2_000),
            max_file_size_bytes: Some(1024 * 1024),
        };
        sandbox.isolation = SandboxIsolation {
            user: false,
            pid: false,
            mount: false,
            no_new_privs: true,
        };
        let launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec![
                "-c".to_string(),
                "test \"$(ulimit -n)\" -le 64 && test \"$(ulimit -t)\" -le 2 && grep -q '^NoNewPrivs:[[:space:]]*1' /proc/self/status".to_string(),
            ],
            env: Vec::new(),
            working_directory: None,
            site: SiteKey::new("https://example.test", "default"),
            sandbox,
        };
        let mut child = launch.spawn().unwrap();
        assert!(child.wait().unwrap().success());
    }

    #[test]
    fn navigation_switches_processes_and_releases_orphans() {
        let policy = ProcessPolicy::default();
        let mut routes = ProcessTable::new();
        let first = routes
            .bind_view_url(7, "https://a.test/one", "default", &policy)
            .unwrap();
        let same = routes
            .navigate_view(7, SiteKey::new("https://a.test", "default"), &policy)
            .unwrap();
        assert_eq!(same.process, first);
        assert!(!same.switched);
        assert_eq!(same.previous, None);
        assert_eq!(same.released, None);

        // A second window keeps the first process alive across a switch.
        let second = routes
            .bind_view_url(8, "https://a.test/two", "default", &policy)
            .unwrap();
        assert_eq!(second, first);
        let kept = routes
            .navigate_view(7, SiteKey::new("https://b.test", "default"), &policy)
            .unwrap();
        assert!(kept.switched);
        assert_eq!(kept.previous, Some(first));
        assert_ne!(kept.process, first);
        assert_eq!(kept.released, None);
        assert_eq!(routes.view_process(8), Some(first));

        // Moving the last window releases the orphan process.
        let moved = routes
            .navigate_view(8, SiteKey::new("https://b.test", "default"), &policy)
            .unwrap();
        assert_eq!(moved.process, kept.process);
        assert_eq!(moved.released, Some(first));
        assert!(routes.spec(first).is_none());
    }

    #[test]
    fn navigation_swaps_processes_at_the_process_cap() {
        let policy = ProcessPolicy {
            max_processes: 1,
            ..ProcessPolicy::default()
        };
        let mut routes = ProcessTable::new();
        let first = routes
            .bind_view_url(7, "https://a.test/", "default", &policy)
            .unwrap();
        let nav = routes
            .navigate_view(7, SiteKey::new("https://b.test", "default"), &policy)
            .unwrap();
        assert_ne!(nav.process, first);
        assert_eq!(nav.released, Some(first));
        assert_eq!(routes.process_count(), 1);
        assert_eq!(routes.view_process(7), Some(nav.process));
    }

    #[test]
    fn process_host_navigates_views_and_supervises_the_new_process() {
        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(2, 100, 500),
        );
        let first = host.open_view(7, "https://a.test/", "default", 100).unwrap();
        let nav = host
            .navigate_view(7, "https://b.test/next", "default", 200)
            .unwrap();
        assert!(nav.switched);
        assert_eq!(nav.previous, Some(first));
        assert_eq!(nav.released, Some(first));
        assert_eq!(
            host.supervisor.state(nav.process),
            Some(ProcessState::Running)
        );
        assert_eq!(host.supervisor.state(first), Some(ProcessState::Terminated));
        assert_eq!(host.view_process(7), Some(nav.process));
        let same = host
            .navigate_view(7, "https://b.test/other", "default", 300)
            .unwrap();
        assert!(!same.switched);
        assert_eq!(same.process, nav.process);
        assert!(matches!(
            host.navigate_view(7, "about:blank", "default", 400),
            Err(ProcessError::InvalidUrl(_))
        ));
    }

    #[test]
    fn trusted_origins_get_a_first_party_sandbox_and_own_process() {
        let mut policy = ProcessPolicy {
            isolate_sites: false,
            isolate_profiles: false,
            ..ProcessPolicy::default()
        };
        policy.trust_origin("https://house.test");
        policy.trust_origin("HTTPS://HOUSE.TEST");
        assert_eq!(policy.trusted_origins.len(), 1);
        assert!(policy.is_trusted_origin("https://house.test"));
        assert!(!policy.is_trusted_origin("https://other.test"));

        let mut routes = ProcessTable::new();
        let untrusted = routes
            .acquire(SiteKey::new("https://a.test", "default"), &policy)
            .unwrap();
        let trusted = routes
            .acquire(SiteKey::new("https://house.test", "default"), &policy)
            .unwrap();
        let other = routes
            .acquire(SiteKey::new("https://b.test", "default"), &policy)
            .unwrap();
        assert_ne!(trusted, untrusted);
        assert_eq!(other, untrusted);
        assert_eq!(
            routes.spec(untrusted).unwrap().sandbox,
            SandboxProfile::untrusted()
        );
        assert_eq!(
            routes.spec(trusted).unwrap().sandbox,
            SandboxProfile::first_party()
        );
        assert!(routes.spec(trusted).unwrap().sandbox.allows_route_bridge());
        assert!(!routes.spec(untrusted).unwrap().sandbox.allows_route_bridge());
    }

    #[test]
    fn isolated_origins_get_a_dedicated_process_in_shared_mode() {
        let mut policy = ProcessPolicy {
            isolate_sites: false,
            isolate_profiles: false,
            ..ProcessPolicy::default()
        };
        policy.isolate_origin("https://bank.test");
        policy.isolate_origin("HTTPS://BANK.TEST");
        assert_eq!(policy.isolated_origins.len(), 1);
        assert!(policy.is_isolated_origin("https://bank.test"));
        assert!(!policy.is_isolated_origin("https://other.test"));

        let mut routes = ProcessTable::new();
        let shared = routes
            .acquire(SiteKey::new("https://a.test", "one"), &policy)
            .unwrap();
        let bank = routes
            .acquire(SiteKey::new("https://bank.test", "one"), &policy)
            .unwrap();
        let bank_other_profile = routes
            .acquire(SiteKey::new("https://bank.test", "two"), &policy)
            .unwrap();
        let shared_b = routes
            .acquire(SiteKey::new("https://b.test", "two"), &policy)
            .unwrap();
        assert_ne!(bank, shared);
        assert_eq!(shared_b, shared);
        assert_eq!(bank, bank_other_profile);
        assert_eq!(
            routes.spec(bank).unwrap().site,
            SiteKey::new("https://bank.test", "shared")
        );
        assert_eq!(routes.process_count(), 2);
    }

    #[cfg(unix)]
    #[test]
    fn process_host_relaunches_a_crashed_process_after_backoff() {
        use std::os::unix::fs::PermissionsExt;

        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(2, 100, 500),
        );
        let id = host
            .open_view(9, "https://example.test/page", "default", 100)
            .unwrap();
        assert_eq!(host.process_crashed(id, 500, "oom"), Some(600));

        let path = std::env::temp_dir().join(format!(
            "jawn-web-relaunch-{}-{}.sh",
            std::process::id(),
            now_nanos()
        ));
        let script = "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"hello\",\"version\":1,\"site\":\"https://example.test\",\"profile\":\"default\"}'; read ready; read shutdown\n";
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
        let program = path.to_string_lossy().to_string();

        assert!(matches!(
            host.relaunch_crashed(id, program.clone(), 599),
            Err(ProcessError::RestartCooldown {
                process,
                retry_at_ms: 600,
            }) if process == id
        ));
        let mut spawned = host.relaunch_crashed(id, program, 600).unwrap();
        assert_eq!(host.supervisor.state(id), Some(ProcessState::Running));
        spawned.shutdown("done").unwrap();
        let _ = spawned.wait();
        let _ = std::fs::remove_file(&path);

        let mut limited = ProcessHost::new(ProcessPolicy::default(), ProcessSupervisor::new(1));
        let gone = limited
            .open_view(1, "https://a.test/", "default", 0)
            .unwrap();
        assert_eq!(limited.process_crashed(gone, 10, "first"), Some(10));
        assert_eq!(limited.process_crashed(gone, 20, "second"), None);
        assert!(matches!(
            limited.relaunch_crashed(gone, "/bin/true", 30),
            Err(ProcessError::RestartLimitReached { .. })
        ));
        assert!(matches!(
            limited.relaunch_crashed(ProcessId(99), "/bin/true", 30),
            Err(ProcessError::UnknownProcess(ProcessId(99)))
        ));
    }

    #[cfg(unix)]
    fn now_nanos() -> u128 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    }

    #[test]
    fn host_ingests_messages_records_crashes_and_reports_health() {
        use crate::ipc::IpcMessage;

        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(2, 100, 500),
        );
        let id = host
            .open_view(7, "https://a.test/", "default", 100)
            .unwrap();
        let other = host
            .open_view(8, "https://b.test/", "default", 100)
            .unwrap();
        assert_ne!(id, other);

        assert_eq!(
            host.ingest_message(id, &IpcMessage::Ping { id: 9 }, 200).unwrap(),
            HostMessageOutcome::Reply(IpcMessage::Pong { id: 9 })
        );
        assert_eq!(
            host.ingest_message(
                id,
                &IpcMessage::Surface {
                    window_id: 7,
                    width: 10,
                    height: 10,
                    format: "rgba8".to_string(),
                },
                200,
            )
            .unwrap(),
            HostMessageOutcome::Accepted
        );
        assert!(matches!(
            host.ingest_message(
                id,
                &IpcMessage::Frame {
                    window_id: 8,
                    sequence: 1,
                    damage: None,
                },
                200,
            ),
            Err(ProcessError::WindowOwnership { .. })
        ));
        assert!(matches!(
            host.ingest_message(
                id,
                &IpcMessage::Crash {
                    process_id: other.0,
                    reason: "spoof".to_string(),
                },
                300,
            ),
            Err(ProcessError::CrashSenderMismatch { .. })
        ));
        assert_eq!(host.supervisor.state(id), Some(ProcessState::Running));
        assert_eq!(
            host.ingest_message(
                id,
                &IpcMessage::Crash {
                    process_id: id.0,
                    reason: "oom".to_string(),
                },
                300,
            )
            .unwrap(),
            HostMessageOutcome::Crash {
                reason: "oom".to_string(),
                next_restart_ms: Some(400),
            }
        );

        let reports = host.crash_reports();
        let report = reports.iter().find(|report| report.process == id).unwrap();
        assert_eq!(report.site, SiteKey::new("https://a.test", "default"));
        assert_eq!(report.sandbox, "untrusted");
        assert_eq!(report.views, vec![7]);
        assert_eq!(report.state, ProcessState::Crashed);
        assert_eq!(report.crashes, 1);
        assert_eq!(report.last_crash_ms, Some(300));
        assert_eq!(report.last_crash_reason.as_deref(), Some("oom"));
        assert_eq!(report.next_restart_ms, Some(400));
        let other_report = reports
            .iter()
            .find(|report| report.process == other)
            .unwrap();
        assert_eq!(other_report.state, ProcessState::Running);
        assert_eq!(other_report.crashes, 0);
        assert!(host.due_restarts(399).is_empty());
        assert_eq!(host.due_restarts(400), vec![id]);

        let shutdown = host
            .ingest_message(
                other,
                &IpcMessage::Shutdown {
                    reason: "done".to_string(),
                },
                500,
            )
            .unwrap();
        assert_eq!(
            shutdown,
            HostMessageOutcome::Shutdown {
                reason: "done".to_string()
            }
        );
        assert_eq!(host.view_process(8), None);
        assert!(host
            .crash_reports()
            .iter()
            .all(|report| report.process != other));
    }

    #[test]
    fn closing_views_reaps_idle_processes() {
        let mut host = ProcessHost::new(ProcessPolicy::default(), ProcessSupervisor::new(2));
        let a = host
            .open_view(7, "https://a.test/one", "default", 100)
            .unwrap();
        let b = host
            .open_view(8, "https://b.test/", "default", 100)
            .unwrap();
        let a2 = host
            .open_view(9, "https://a.test/two", "default", 100)
            .unwrap();
        assert_eq!(a, a2);
        assert_ne!(a, b);
        assert!(host.reap_idle_processes().is_empty());

        assert_eq!(host.close_view_if_idle(7), (Some(a), None));
        assert_eq!(host.view_process(9), Some(a));
        assert_eq!(host.close_view_if_idle(9), (Some(a), Some(a)));
        assert_eq!(host.supervisor.state(a), Some(ProcessState::Terminated));
        assert!(host
            .crash_reports()
            .iter()
            .all(|report| report.process != a));

        assert_eq!(host.close_view(8), Some(b));
        assert_eq!(host.reap_idle_processes(), vec![b]);
        assert!(host.reap_idle_processes().is_empty());
        assert_eq!(host.close_view_if_idle(99), (None, None));
    }

    #[test]
    fn site_keys_accept_only_http_and_https_urls() {
        assert_eq!(
            SiteKey::from_url("HTTPS://Example.TEST:443/a", "default"),
            Some(SiteKey::new("https://example.test", "default"))
        );
        assert_eq!(
            SiteKey::from_url("http://example.test:80/", "default"),
            Some(SiteKey::new("http://example.test", "default"))
        );
        for url in [
            "ftp://example.test/",
            "javascript://example.test/",
            "data://example.test/",
            "about:blank",
            "mailto:user@example.test",
            "/relative",
        ] {
            assert_eq!(SiteKey::from_url(url, "default"), None, "{url}");
        }
    }

    #[test]
    fn policies_validate_and_refuse_bad_configuration() {
        let policy = ProcessPolicy::default();
        policy.validate().unwrap();
        let mut zero = ProcessPolicy {
            max_processes: 0,
            ..ProcessPolicy::default()
        };
        assert!(matches!(
            ProcessTable::new().acquire(SiteKey::new("https://a.test", "default"), &zero),
            Err(ProcessError::InvalidPolicy(_))
        ));
        zero.max_processes = 1;
        zero.isolated_origins.push("not-an-origin".to_string());
        assert!(matches!(
            ProcessTable::new().acquire(SiteKey::new("https://a.test", "default"), &zero),
            Err(ProcessError::InvalidPolicy(_))
        ));
        let mut bad_sandbox = ProcessPolicy::default();
        bad_sandbox.sandbox.name = " ".to_string();
        assert!(matches!(
            ProcessTable::new().acquire(SiteKey::new("https://a.test", "default"), &bad_sandbox),
            Err(ProcessError::InvalidSandbox(_))
        ));

        let mut normalized = ProcessPolicy::default();
        normalized.trust_origin("HTTPS://House.TEST:443/Path");
        normalized.isolate_origin("HTTPS://Bank.TEST:443/Path");
        assert_eq!(normalized.trusted_origins, vec!["https://house.test"]);
        assert_eq!(normalized.isolated_origins, vec!["https://bank.test"]);
        normalized.validate().unwrap();
    }

    #[test]
    fn opening_views_and_navigating_reap_idle_processes_at_the_cap() {
        let mut policy = ProcessPolicy::default();
        policy.max_processes = 1;
        let mut host = ProcessHost::new(policy, ProcessSupervisor::new(2));
        let first = host
            .open_view(1, "https://a.test/", "default", 100)
            .unwrap();
        assert_eq!(host.close_view(1), Some(first));
        let second = host
            .open_view(2, "https://b.test/", "default", 200)
            .unwrap();
        assert_ne!(first, second);
        assert_eq!(host.supervisor.state(first), Some(ProcessState::Terminated));
        assert_eq!(host.view_process(2), Some(second));

        let mut policy = ProcessPolicy::default();
        policy.max_processes = 2;
        let mut host = ProcessHost::new(policy, ProcessSupervisor::new(2));
        let a = host
            .open_view(1, "https://a.test/one", "default", 100)
            .unwrap();
        let a2 = host
            .open_view(2, "https://a.test/two", "default", 100)
            .unwrap();
        assert_eq!(a, a2);
        let b = host
            .open_view(3, "https://b.test/", "default", 100)
            .unwrap();
        assert_ne!(a, b);
        assert_eq!(host.close_view(3), Some(b));
        let nav = host
            .navigate_view(1, "https://c.test/", "default", 200)
            .unwrap();
        assert!(nav.switched);
        assert_eq!(nav.previous, Some(a));
        assert_eq!(nav.released, None);
        assert_ne!(nav.process, a);
        assert_eq!(host.view_process(2), Some(a));
        assert_eq!(host.view_process(1), Some(nav.process));
        assert_eq!(host.supervisor.state(b), Some(ProcessState::Terminated));
        assert!(host
            .crash_reports()
            .iter()
            .all(|report| report.process != b));
    }

    #[cfg(unix)]
    #[test]
    fn relaunch_due_restarts_crashed_processes_after_backoff() {
        use std::os::unix::fs::PermissionsExt;

        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(2, 100, 500),
        );
        let id = host
            .open_view(9, "https://a.test/page", "default", 100)
            .unwrap();
        assert_eq!(host.process_crashed(id, 500, "oom"), Some(600));
        let path = std::env::temp_dir().join(format!(
            "jawn-web-relaunch-due-{}-{}.sh",
            std::process::id(),
            now_nanos()
        ));
        let script = "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"hello\",\"version\":1,\"site\":\"https://a.test\",\"profile\":\"default\"}'; read ready; read shutdown\n";
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
        let program = path.to_string_lossy().to_string();
        assert!(host.relaunch_due(|_| program.clone(), 599).is_empty());

        let mut results = host.relaunch_due(
            |process| {
                assert_eq!(process, id);
                program.clone()
            },
            600,
        );
        assert_eq!(results.len(), 1);
        let (restarted, outcome) = results.pop().unwrap();
        assert_eq!(restarted, id);
        let mut spawned = outcome.unwrap();
        assert_eq!(host.supervisor.state(id), Some(ProcessState::Running));
        spawned.shutdown("done").unwrap();
        let _ = spawned.wait();
        let _ = std::fs::remove_file(&path);

        let mut failing = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(2, 100, 500),
        );
        let bad = failing
            .open_view(10, "https://b.test/", "default", 100)
            .unwrap();
        assert_eq!(failing.process_crashed(bad, 500, "oom"), Some(600));
        let results = failing.relaunch_due(|_| "/nonexistent/jawn-web".to_string(), 600);
        assert_eq!(results.len(), 1);
        assert!(matches!(results[0].1, Err(ProcessError::LaunchFailed(_))));
        assert_eq!(failing.supervisor.state(bad), Some(ProcessState::Crashed));
    }

    #[test]
    fn host_tracks_window_surfaces_frames_inputs_and_actions() {
        use crate::ipc::IpcMessage;

        let mut host = ProcessHost::new(ProcessPolicy::default(), ProcessSupervisor::new(2));
        let id = host
            .open_view(7, "https://a.test/", "default", 100)
            .unwrap();
        let other = host
            .open_view(8, "https://b.test/", "default", 100)
            .unwrap();
        assert!(host.window_surface(7).is_none());
        assert_eq!(host.window_frames(7), (0, None));
        assert_eq!(host.window_events(7), (0, 0));

        host.ingest_message(
            id,
            &IpcMessage::Surface {
                window_id: 7,
                width: 320,
                height: 200,
                format: "rgba8".to_string(),
            },
            200,
        )
        .unwrap();
        let surface = host.window_surface(7).unwrap();
        assert_eq!(
            (surface.width, surface.height, surface.format.as_str()),
            (320, 200, "rgba8")
        );
        host.ingest_message(
            id,
            &IpcMessage::Frame {
                window_id: 7,
                sequence: 4,
                damage: None,
            },
            210,
        )
        .unwrap();
        host.ingest_message(
            id,
            &IpcMessage::Input {
                window_id: 7,
                kind: "key".to_string(),
                detail: "a".to_string(),
            },
            220,
        )
        .unwrap();
        host.ingest_message(
            id,
            &IpcMessage::Action {
                window_id: 7,
                kind: "press".to_string(),
                target: "go".to_string(),
                value: String::new(),
            },
            230,
        )
        .unwrap();
        assert_eq!(host.window_frames(7), (1, Some(4)));
        assert_eq!(host.window_events(7), (1, 1));

        // Window state is dropped with its view and with its process.
        host.ingest_message(
            other,
            &IpcMessage::Surface {
                window_id: 8,
                width: 100,
                height: 50,
                format: "rgba8".to_string(),
            },
            240,
        )
        .unwrap();
        assert!(host.window_surface(8).is_some());
        assert_eq!(host.close_view(8), Some(other));
        assert!(host.window_surface(8).is_none());
        assert_eq!(host.close_view_if_idle(7), (Some(id), Some(id)));
        assert!(host.window_surface(7).is_none());
        assert_eq!(host.window_frames(7), (0, None));
    }

    #[cfg(unix)]
    #[test]
    fn spawn_launch_records_launch_and_handshake_failures_as_crashes() {
        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(2, 100, 500),
        );
        let site = SiteKey::new("https://example.test", "default");
        let id = host
            .open_view(9, "https://example.test/page", "default", 100)
            .unwrap();
        let plan = host.launch_plan(id, "/bin/sh").unwrap();

        let mut bad_handshake = plan.clone();
        bad_handshake.args = vec!["-c".to_string(), "exit 3".to_string()];
        let error = match host.spawn_launch(id, &bad_handshake, 200) {
            Err(error) => error,
            Ok(_) => panic!("expected a launch failure"),
        };
        assert!(matches!(error, ProcessError::LaunchFailed(_)));
        assert_eq!(host.supervisor.state(id), Some(ProcessState::Crashed));
        assert_eq!(host.supervisor.crashes(id), 1);
        let reason = host.supervisor.last_crash_reason(id).unwrap().to_string();
        assert!(reason.contains("handshake failed"), "{reason}");
        assert_eq!(host.supervisor.next_restart_ms(id), Some(300));

        let missing = ProcessLaunch {
            program: "/nonexistent/jawn-web".to_string(),
            args: Vec::new(),
            env: Vec::new(),
            working_directory: None,
            site: site.clone(),
            sandbox: plan.sandbox.clone(),
        };
        let error = match host.spawn_launch(id, &missing, 300) {
            Err(error) => error,
            Ok(_) => panic!("expected a launch failure"),
        };
        assert!(matches!(error, ProcessError::LaunchFailed(_)));
        assert_eq!(host.supervisor.crashes(id), 2);
        assert!(host
            .supervisor
            .last_crash_reason(id)
            .unwrap()
            .contains("launch failed"));
    }

    #[cfg(unix)]
    #[test]
    fn process_host_polls_a_child_and_records_its_exit_as_a_crash() {
        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(2, 100, 500),
        );
        let site = SiteKey::new("https://example.test", "default");
        let id = host
            .open_view(9, "https://example.test/page", "default", 100)
            .unwrap();
        let script = r#"printf '%s\n' '{"type":"hello","version":1,"site":"https://example.test","profile":"default"}'; read ready; read shutdown; exit 7"#;
        let launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec!["-c".to_string(), script.to_string()],
            env: Vec::new(),
            working_directory: None,
            site: site.clone(),
            sandbox: SandboxProfile::untrusted(),
        };
        let mut spawned = host.spawn_launch(id, &launch, 200).unwrap();
        assert_eq!(host.check_child(id, &mut spawned, 250).unwrap(), ChildHealth::Running);
        spawned.shutdown("done").unwrap();
        assert_eq!(spawned.wait().unwrap().code(), Some(7));
        let health = host.check_child(id, &mut spawned, 500).unwrap();
        match health {
            ChildHealth::Exited {
                reason,
                next_restart_ms,
            } => {
                assert!(reason.contains("status 7"), "{reason}");
                assert_eq!(next_restart_ms, Some(600));
            }
            other => panic!("expected an exit, got {other:?}"),
        }
        assert_eq!(
            host.supervisor.last_crash_reason(id),
            Some("content process exited with status 7")
        );
        assert_eq!(host.supervisor.state(id), Some(ProcessState::Crashed));
        assert_eq!(
            host.check_child(ProcessId(99), &mut spawned, 700),
            Err(ProcessError::UnknownProcess(ProcessId(99)))
        );
    }

    #[cfg(unix)]
    #[test]
    fn process_host_launch_plan_and_spawn_launch_handshake() {
        let mut host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::new(2),
        );
        let site = SiteKey::new("https://example.test", "default");
        let id = host
            .open_view(9, "https://example.test/page", "default", 100)
            .unwrap();
        let plan = host.launch_plan(id, "jawn-web").unwrap();
        assert_eq!(plan.site, site);
        plan.sandbox.validate().unwrap();
        assert!(plan.args.contains(&"--no-new-privs".to_string()));

        let script = r#"printf '%s\n' '{"type":"hello","version":1,"site":"https://example.test","profile":"default"}'; read ready; read shutdown"#;
        let sh_launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec!["-c".to_string(), script.to_string()],
            env: Vec::new(),
            working_directory: None,
            site: site.clone(),
            sandbox: plan.sandbox.clone(),
        };
        let mut spawned = host.spawn_launch(id, &sh_launch, 200).unwrap();
        spawned.shutdown("done").unwrap();
        assert!(spawned.wait().unwrap().success());
        assert_eq!(host.supervisor.state(id), Some(ProcessState::Running));

        let mut wrong = sh_launch.clone();
        wrong.site = SiteKey::new("https://other.test", "default");
        assert!(matches!(
            host.spawn_launch(id, &wrong, 300),
            Err(ProcessError::SiteIsolationViolation { .. })
        ));
    }

    #[test]
    fn isolation_flags_follow_the_sandbox_profile() {
        assert!(wants_namespace_isolation(&SandboxProfile::untrusted()));
        let mut plain = SandboxProfile::untrusted();
        plain.isolation = SandboxIsolation {
            user: false,
            pid: false,
            mount: false,
            no_new_privs: false,
        };
        assert!(!wants_namespace_isolation(&plain));

        #[cfg(target_os = "linux")]
        {
            let mut sandbox = SandboxProfile::untrusted();
            assert_eq!(
                isolation_unshare_flags(&sandbox),
                libc::CLONE_NEWUSER | libc::CLONE_NEWPID | libc::CLONE_NEWNS
            );
            sandbox.network = false;
            assert_eq!(
                isolation_unshare_flags(&sandbox),
                libc::CLONE_NEWUSER
                    | libc::CLONE_NEWPID
                    | libc::CLONE_NEWNS
                    | libc::CLONE_NEWNET
            );
            sandbox.isolation = SandboxIsolation {
                user: false,
                pid: false,
                mount: false,
                no_new_privs: true,
            };
            sandbox.network = true;
            assert_eq!(isolation_unshare_flags(&sandbox), 0);
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn user_namespace_isolation_is_enforced_in_a_forked_child() {
        // unshare(CLONE_NEWUSER) is refused in a threaded process, so run the
        // enforcement in a fresh forked child.
        let sandbox = SandboxProfile {
            name: "probe".to_string(),
            filesystem_read_roots: Vec::new(),
            filesystem_write_roots: Vec::new(),
            network: true,
            devices: Vec::new(),
            route_bridge: false,
            limits: SandboxLimits::unlimited(),
            isolation: SandboxIsolation {
                user: true,
                pid: false,
                mount: false,
                no_new_privs: true,
            },
        };
        let pid = unsafe { libc::fork() };
        assert!(pid >= 0, "fork failed: {}", io::Error::last_os_error());
        if pid == 0 {
            let code = match enforce_sandbox_in_process(&sandbox) {
                Ok(()) => {
                    let euid = unsafe { libc::geteuid() };
                    let mut buf = [0u8; 64];
                    let fd = unsafe {
                        libc::open(
                            b"/proc/self/uid_map\0".as_ptr() as *const libc::c_char,
                            libc::O_RDONLY,
                        )
                    };
                    let mut ok = euid == 0 && fd >= 0;
                    if fd >= 0 {
                        let read = unsafe {
                            libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len())
                        };
                        unsafe { libc::close(fd) };
                        // The kernel prints the map with fixed-width, space-padded
                        // columns, e.g. "         0       1000          1".
                        let mut offset = 0usize;
                        let length = read.max(0) as usize;
                        while offset < length && buf[offset] == b' ' {
                            offset += 1;
                        }
                        let mapped = offset + 1 < length
                            && buf[offset] == b'0'
                            && buf[offset + 1] == b' ';
                        if !mapped {
                            ok = false;
                        }
                    }
                    if ok {
                        0
                    } else {
                        3
                    }
                }
                Err(error) => {
                    let text = error.to_string();
                    if text.contains("Operation not permitted")
                        || text.contains("Permission denied")
                        || text.contains("Invalid argument")
                    {
                        2
                    } else {
                        4
                    }
                }
            };
            unsafe { libc::_exit(code) };
        }
        let mut status: libc::c_int = 0;
        let waited = unsafe { libc::waitpid(pid, &mut status, 0) };
        assert_eq!(
            waited,
            pid,
            "waitpid failed: {}",
            io::Error::last_os_error()
        );
        let code = if libc::WIFEXITED(status) {
            libc::WEXITSTATUS(status)
        } else {
            -1
        };
        match code {
            0 => {}
            2 => eprintln!("skipping: unprivileged user namespaces unavailable"),
            other => panic!("sandbox child exited with status {other}"),
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn seccomp_filter_blocks_unlisted_syscalls_in_a_forked_child() {
        let sandbox = SandboxProfile {
            name: "probe".to_string(),
            filesystem_read_roots: Vec::new(),
            filesystem_write_roots: Vec::new(),
            network: false,
            devices: Vec::new(),
            route_bridge: false,
            limits: SandboxLimits::unlimited(),
            isolation: SandboxIsolation {
                user: true,
                pid: false,
                mount: false,
                no_new_privs: true,
            },
        };
        let pid = unsafe { libc::fork() };
        assert!(pid >= 0, "fork failed: {}", io::Error::last_os_error());
        if pid == 0 {
            let code = match enforce_sandbox_in_process(&sandbox) {
                Ok(()) => {
                    let pid_ok = unsafe { libc::getpid() } > 0;
                    let fork_denied = unsafe { libc::fork() } == -1
                        && io::Error::last_os_error().raw_os_error() == Some(libc::EPERM);
                    let socket_denied =
                        unsafe { libc::socket(libc::AF_INET, libc::SOCK_STREAM, 0) } == -1
                            && io::Error::last_os_error().raw_os_error() == Some(libc::EPERM);
                    if pid_ok && fork_denied && socket_denied {
                        0
                    } else {
                        3
                    }
                }
                Err(error) => {
                    let text = error.to_string();
                    if text.contains("Operation not permitted")
                        || text.contains("Permission denied")
                        || text.contains("Invalid argument")
                    {
                        2
                    } else {
                        4
                    }
                }
            };
            unsafe { libc::_exit(code) };
        }
        let mut status: libc::c_int = 0;
        let waited = unsafe { libc::waitpid(pid, &mut status, 0) };
        assert_eq!(
            waited,
            pid,
            "waitpid failed: {}",
            io::Error::last_os_error()
        );
        let code = if libc::WIFEXITED(status) {
            libc::WEXITSTATUS(status)
        } else {
            -1
        };
        match code {
            0 => {}
            2 => eprintln!("skipping: unprivileged user namespaces unavailable"),
            other => panic!("seccomp child exited with status {other}"),
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn mount_isolation_pivots_to_a_minimal_root_in_a_forked_child() {
        let mut sandbox = SandboxProfile::untrusted();
        sandbox.isolation = SandboxIsolation {
            user: true,
            pid: false,
            mount: true,
            no_new_privs: true,
        };
        sandbox.limits = SandboxLimits::unlimited();
        sandbox.network = true;
        let pid = unsafe { libc::fork() };
        assert!(pid >= 0, "fork failed: {}", io::Error::last_os_error());
        if pid == 0 {
            let code = match enforce_sandbox_in_process(&sandbox) {
                Ok(()) => {
                    let etc_denied = unsafe {
                        libc::open(
                            b"/etc/passwd\0".as_ptr() as *const libc::c_char,
                            libc::O_RDONLY,
                        )
                    } == -1;
                    let proc_denied = unsafe {
                        libc::open(
                            b"/proc/self/uid_map\0".as_ptr() as *const libc::c_char,
                            libc::O_RDONLY,
                        )
                    } == -1;
                    if etc_denied && proc_denied {
                        0
                    } else {
                        3
                    }
                }
                Err(error) => {
                    let text = error.to_string();
                    if text.contains("Operation not permitted")
                        || text.contains("Permission denied")
                        || text.contains("Invalid argument")
                        || text.contains("No such file")
                    {
                        2
                    } else {
                        4
                    }
                }
            };
            unsafe { libc::_exit(code) };
        }
        let mut status: libc::c_int = 0;
        let waited = unsafe { libc::waitpid(pid, &mut status, 0) };
        assert_eq!(
            waited,
            pid,
            "waitpid failed: {}",
            io::Error::last_os_error()
        );
        let code = if libc::WIFEXITED(status) {
            libc::WEXITSTATUS(status)
        } else {
            -1
        };
        match code {
            0 => {}
            2 => eprintln!("skipping: mount/pivot_root confinement unavailable"),
            other => panic!("mount confinement child exited with status {other}"),
        }
    }
}
