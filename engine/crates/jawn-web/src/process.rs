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
use std::process::{Child, Command, Stdio};

use crate::storage::origin_of;

/// Command-line flag that switches `jawn-web` into content-process mode.
pub const CONTENT_PROCESS_FLAG: &str = "--content-process";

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
        origin_of(url).map(|origin| SiteKey::new(origin, profile))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ProcessId(pub u64);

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
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcessPolicy {
    pub isolate_sites: bool,
    pub isolate_profiles: bool,
    pub max_processes: usize,
    pub sandbox: SandboxProfile,
}

impl Default for ProcessPolicy {
    fn default() -> ProcessPolicy {
        ProcessPolicy {
            isolate_sites: true,
            isolate_profiles: true,
            max_processes: 16,
            sandbox: SandboxProfile::untrusted(),
        }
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
            origin: if policy.isolate_sites {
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
        self.specs.insert(
            id,
            ProcessSpec {
                id,
                site: key.clone(),
                sandbox: policy.sandbox.clone(),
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
    /// channel; stderr is inherited so host logs keep its diagnostics.
    pub fn spawn(&self) -> std::io::Result<Child> {
        let mut command = self.command();
        command.stdin(Stdio::piped()).stdout(Stdio::piped());
        command.spawn()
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
}

impl SupervisorEntry {
    fn starting() -> SupervisorEntry {
        SupervisorEntry {
            state: ProcessState::Starting,
            crashes: 0,
            last_crash_ms: None,
            next_restart_ms: None,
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
            states: BTreeMap::new(),
        }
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
        Ok(entry.state)
    }

    pub fn terminate(&mut self, id: ProcessId) -> bool {
        if let Some(entry) = self.states.get_mut(&id) {
            entry.state = ProcessState::Terminated;
            entry.next_restart_ms = None;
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
}
