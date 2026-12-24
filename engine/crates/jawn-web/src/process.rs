//! Content-process isolation model for `jawn-web` (A6).
//!
//! The engine is multi-process: a host process owns windows, the Manager seam
//! and policy, and isolated content processes render untrusted pages under a
//! sandbox profile. This module holds the pure decisions the process split
//! needs before any OS process is spawned: site keys, process assignment with
//! per-origin and per-profile isolation, the sandbox profile a process gets,
//! and a crash/restart state machine with a bounded restart count.

use std::collections::BTreeMap;
use std::fmt;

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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProcessState {
    Starting,
    Running,
    Crashed,
    Terminated,
}

/// Tracks process health and allows a bounded number of restarts after a
/// crash before a view is left terminated (and reported to the host).
#[derive(Clone, Debug)]
pub struct ProcessSupervisor {
    pub max_restarts: usize,
    states: BTreeMap<ProcessId, (ProcessState, usize)>,
}

impl Default for ProcessSupervisor {
    fn default() -> ProcessSupervisor {
        ProcessSupervisor::new(3)
    }
}

impl ProcessSupervisor {
    pub fn new(max_restarts: usize) -> ProcessSupervisor {
        ProcessSupervisor {
            max_restarts,
            states: BTreeMap::new(),
        }
    }

    pub fn start(&mut self, id: ProcessId) {
        self.states.entry(id).or_insert((ProcessState::Starting, 0));
    }

    pub fn mark_running(&mut self, id: ProcessId) -> Result<(), ProcessError> {
        let entry = self
            .states
            .get_mut(&id)
            .ok_or(ProcessError::UnknownProcess(id))?;
        entry.0 = ProcessState::Running;
        Ok(())
    }

    /// Record a crash. Returns `true` when a restart is still allowed, `false`
    /// once the restart budget is spent (the process becomes terminated).
    pub fn mark_crashed(&mut self, id: ProcessId) -> bool {
        let entry = self.states.entry(id).or_insert((ProcessState::Starting, 0));
        entry.0 = ProcessState::Crashed;
        entry.1 += 1;
        if entry.1 > self.max_restarts {
            entry.0 = ProcessState::Terminated;
            false
        } else {
            true
        }
    }

    pub fn recover(&mut self, id: ProcessId) -> Result<ProcessState, ProcessError> {
        let limit = self.max_restarts;
        let entry = self
            .states
            .get_mut(&id)
            .ok_or(ProcessError::UnknownProcess(id))?;
        if entry.0 == ProcessState::Terminated || entry.1 > limit {
            entry.0 = ProcessState::Terminated;
            return Err(ProcessError::RestartLimitReached { process: id, limit });
        }
        entry.0 = ProcessState::Running;
        Ok(entry.0)
    }

    pub fn terminate(&mut self, id: ProcessId) -> bool {
        if let Some(entry) = self.states.get_mut(&id) {
            entry.0 = ProcessState::Terminated;
            true
        } else {
            false
        }
    }

    pub fn state(&self, id: ProcessId) -> Option<ProcessState> {
        self.states.get(&id).map(|(state, _)| *state)
    }

    pub fn crashes(&self, id: ProcessId) -> usize {
        self.states.get(&id).map_or(0, |(_, crashes)| *crashes)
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
}
