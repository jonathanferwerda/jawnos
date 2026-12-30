//! Phone foreground-service seam (slice 6 part 4, job 706; docs/jawnql.md
//! decisions 8 and 17).
//!
//! A phone keeps `jawnqld` in an Android foreground service so the process
//! survives Doze and the same local protocol serves every app there
//! (decision 8). The Android Java wrapper is a thin shell outside this
//! repository: it starts `jawnqld --state-file PATH --device-class leaf
//! --power battery:<pct>`, reads the state file below for its notification,
//! and reports power changes through [`ForegroundService::observe_power`].
//! The service side owns the state file (line-oriented `key=value`, written
//! atomically) and the power observation that resizes the adaptive page
//! cache (decision 17).

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::policy::{AdaptiveCache, CachePolicy, DeviceClass, PowerState, MIB};

/// Current wall-clock time in Unix epoch milliseconds.
pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// The state file an Android wrapper watches for its notification.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForegroundState {
    /// True while the daemon is serving.
    pub running: bool,
    /// Daemon process id.
    pub pid: u32,
    /// Database path the daemon owns.
    pub db: String,
    /// Local socket path the daemon serves.
    pub socket: String,
    /// Device class the daemon was started with.
    pub device_class: DeviceClass,
    /// Power state the daemon last observed.
    pub power: PowerState,
    /// Resolved page-cache capacity in bytes.
    pub cache_bytes: usize,
    /// Whether expensive maintenance is allowed now.
    pub maintenance_allowed: bool,
    /// Last state update in Unix epoch milliseconds.
    pub updated_ms: u64,
}

impl ForegroundState {
    /// Encode the state file text (`key=value`, one per line).
    pub fn encode(&self) -> String {
        format!(
            "running={}\npid={}\ndb={}\nsocket={}\ndevice_class={}\npower={}\ncache_bytes={}\nmaintenance_allowed={}\nupdated_ms={}\n",
            if self.running { 1 } else { 0 },
            self.pid,
            self.db,
            self.socket,
            self.device_class.as_str(),
            self.power.as_config(),
            self.cache_bytes,
            if self.maintenance_allowed { 1 } else { 0 },
            self.updated_ms
        )
    }

    /// Decode the state file text.
    pub fn decode(text: &str) -> Result<Self, String> {
        let mut running = None;
        let mut pid = None;
        let mut db = None;
        let mut socket = None;
        let mut device_class = None;
        let mut power = None;
        let mut cache_bytes = None;
        let mut maintenance_allowed = None;
        let mut updated_ms = None;
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let (key, value) = line
                .split_once('=')
                .ok_or_else(|| format!("malformed state line '{line}'"))?;
            match key {
                "running" => {
                    running = Some(match value {
                        "1" | "true" => true,
                        "0" | "false" => false,
                        other => return Err(format!("bad running flag '{other}'")),
                    })
                }
                "pid" => {
                    pid = Some(
                        value
                            .parse::<u32>()
                            .map_err(|_| format!("bad pid '{value}'"))?,
                    )
                }
                "db" => db = Some(value.to_string()),
                "socket" => socket = Some(value.to_string()),
                "device_class" => device_class = Some(DeviceClass::from_config(value)?),
                "power" => power = Some(PowerState::from_config(value)?),
                "cache_bytes" => {
                    cache_bytes = Some(
                        value
                            .parse::<usize>()
                            .map_err(|_| format!("bad cache_bytes '{value}'"))?,
                    )
                }
                "maintenance_allowed" => {
                    maintenance_allowed = Some(match value {
                        "1" | "true" => true,
                        "0" | "false" => false,
                        other => return Err(format!("bad maintenance flag '{other}'")),
                    })
                }
                "updated_ms" => {
                    updated_ms = Some(
                        value
                            .parse::<u64>()
                            .map_err(|_| format!("bad updated_ms '{value}'"))?,
                    )
                }
                _ => {}
            }
        }
        Ok(ForegroundState {
            running: running.ok_or_else(|| "state has no running flag".to_string())?,
            pid: pid.ok_or_else(|| "state has no pid".to_string())?,
            db: db.ok_or_else(|| "state has no db".to_string())?,
            socket: socket.ok_or_else(|| "state has no socket".to_string())?,
            device_class: device_class.ok_or_else(|| "state has no device_class".to_string())?,
            power: power.ok_or_else(|| "state has no power".to_string())?,
            cache_bytes: cache_bytes.ok_or_else(|| "state has no cache_bytes".to_string())?,
            maintenance_allowed: maintenance_allowed
                .ok_or_else(|| "state has no maintenance_allowed".to_string())?,
            updated_ms: updated_ms.ok_or_else(|| "state has no updated_ms".to_string())?,
        })
    }

    /// One-line notification text for the phone foreground service.
    pub fn notification_text(&self) -> String {
        let mib = self.cache_bytes / MIB;
        let maintenance = if self.maintenance_allowed {
            "maintenance allowed"
        } else {
            "maintenance deferred"
        };
        format!(
            "JawnOS database ({}, {}, cache {} MiB, {})",
            self.device_class.as_str(),
            self.power.as_config(),
            mib,
            maintenance
        )
    }
}

fn write_state_atomic(path: &Path, text: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("cannot create '{}': {e}", parent.display()))?;
        }
    }
    let mut tmp = path.as_os_str().to_os_string();
    tmp.push(".tmp");
    let tmp_path = PathBuf::from(tmp);
    fs::write(&tmp_path, text).map_err(|e| format!("cannot write '{}': {e}", tmp_path.display()))?;
    fs::rename(&tmp_path, path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("cannot rename '{}': {e}", path.display())
    })
}

/// Read the foreground state file.
pub fn read_state(path: &Path) -> Result<ForegroundState, String> {
    let text = fs::read_to_string(path)
        .map_err(|e| format!("cannot read state file '{}': {e}", path.display()))?;
    ForegroundState::decode(&text)
}

/// The foreground-service controller: owns the state file and the power
/// observation that drives the adaptive page cache.
#[derive(Debug)]
pub struct ForegroundService {
    state_path: PathBuf,
    db: PathBuf,
    socket: PathBuf,
    pid: u32,
    cache: AdaptiveCache,
    running: bool,
    updated_ms: u64,
}

impl ForegroundService {
    /// Build a controller (nothing written until [`ForegroundService::start`]).
    pub fn new(
        state_path: impl Into<PathBuf>,
        db: impl Into<PathBuf>,
        socket: impl Into<PathBuf>,
        device_class: DeviceClass,
        power: PowerState,
        pid: u32,
        now_ms: u64,
    ) -> Self {
        ForegroundService {
            state_path: state_path.into(),
            db: db.into(),
            socket: socket.into(),
            pid,
            cache: AdaptiveCache::new(device_class, power),
            running: false,
            updated_ms: now_ms,
        }
    }

    /// The state file path.
    pub fn state_path(&self) -> &Path {
        &self.state_path
    }

    /// The adaptive cache.
    pub fn cache(&self) -> &AdaptiveCache {
        &self.cache
    }

    /// The current resolved policy.
    pub fn policy(&self) -> CachePolicy {
        self.cache.policy()
    }

    /// The current state snapshot.
    pub fn state(&self) -> ForegroundState {
        let policy = self.policy();
        ForegroundState {
            running: self.running,
            pid: self.pid,
            db: self.db.to_string_lossy().into_owned(),
            socket: self.socket.to_string_lossy().into_owned(),
            device_class: policy.device_class,
            power: policy.power,
            cache_bytes: policy.cache_bytes,
            maintenance_allowed: policy.maintenance_allowed,
            updated_ms: self.updated_ms,
        }
    }

    /// Mark running and write the state file.
    pub fn start(&mut self) -> Result<ForegroundState, String> {
        self.running = true;
        let state = self.state();
        write_state_atomic(&self.state_path, &state.encode())?;
        Ok(state)
    }

    /// Adopt a new power state, resize the adaptive cache, rewrite the state
    /// file and return the new policy.
    pub fn observe_power(
        &mut self,
        power: PowerState,
        now_ms: u64,
    ) -> Result<CachePolicy, String> {
        self.updated_ms = now_ms;
        let policy = self.cache.observe_power(power);
        let state = self.state();
        write_state_atomic(&self.state_path, &state.encode())?;
        Ok(policy)
    }

    /// Mark stopped and remove the state file.
    pub fn stop(&mut self) -> Result<(), String> {
        self.running = false;
        match fs::remove_file(&self.state_path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!(
                "cannot remove state file '{}': {e}",
                self.state_path.display()
            )),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn temp_dir(tag: &str) -> PathBuf {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!(
            "jawnql-foreground-{tag}-{}-{n}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn state_round_trips_and_escapes_nothing_needed() {
        let state = ForegroundState {
            running: true,
            pid: 4242,
            db: "/data/jawnos.jawnql".to_string(),
            socket: "/run/jawnqld.sock".to_string(),
            device_class: DeviceClass::Leaf,
            power: PowerState::Battery(35),
            cache_bytes: 8 * MIB,
            maintenance_allowed: false,
            updated_ms: 1_700_000_000_000,
        };
        let text = state.encode();
        assert_eq!(ForegroundState::decode(&text).unwrap(), state);
        assert!(text.contains("device_class=leaf"));
        assert!(text.contains("power=battery:35"));
        assert!(state.notification_text().contains("leaf"));
        assert!(state.notification_text().contains("battery:35"));
        assert!(state.notification_text().contains("cache 8 MiB"));
        assert!(state.notification_text().contains("maintenance deferred"));

        assert!(ForegroundState::decode("running=1\n").is_err());
        assert!(ForegroundState::decode("bogus line\n").is_err());
        assert!(ForegroundState::decode("running=yes\n").is_err());
    }

    #[test]
    fn service_writes_updates_and_removes_the_state_file() {
        let dir = temp_dir("service");
        let path = dir.join("jawnqld.state");
        let mut service = ForegroundService::new(
            &path,
            "/data/house.jawnql",
            "/run/jawnqld.sock",
            DeviceClass::Leaf,
            PowerState::Battery(80),
            777,
            1000,
        );
        assert!(!path.exists());
        let state = service.start().unwrap();
        assert!(state.running);
        assert_eq!(state.cache_bytes, 16 * MIB);
        assert!(!state.maintenance_allowed);
        assert_eq!(read_state(&path).unwrap(), state);

        let policy = service.observe_power(PowerState::Battery(10), 2000).unwrap();
        assert_eq!(policy.cache_bytes, 4 * MIB);
        assert!(!policy.maintenance_allowed);
        let state = read_state(&path).unwrap();
        assert_eq!(state.power, PowerState::Battery(10));
        assert_eq!(state.cache_bytes, 4 * MIB);
        assert_eq!(state.updated_ms, 2000);

        let policy = service.observe_power(PowerState::Mains, 3000).unwrap();
        assert!(policy.maintenance_allowed);
        assert_eq!(policy.cache_bytes, 32 * MIB);
        assert_eq!(service.cache().adjustments(), 2);

        service.stop().unwrap();
        assert!(!path.exists());
        // Stopping twice is harmless.
        service.stop().unwrap();
        let _ = fs::remove_dir_all(&dir);
    }
}
