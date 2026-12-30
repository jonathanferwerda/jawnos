//! jawnqld operations (slice 6 part 2, job 706): the house-key holder kept
//! inside the service process, the cross-platform exclusive database lock,
//! `doctor`/`verify`, online backup/restore and the `jawnql status` renderers.
//!
//! Key isolation (decision 2): [`KeyHolder`] holds the 32-byte house key for
//! the service and never serialises it, never prints it in a `Debug`/`Display`
//! and never puts it in a Status/Error payload — clients hold a per-process
//! session token, not the database key.

use std::fmt;
use std::fmt::Write as _;
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};

use jawnql_storage::{BackupReport, CheckReport, RestoreReport, StorageError, Store};

use crate::StatusMetrics;

/// The house key held inside the service. `Debug` redacts it.
pub struct KeyHolder {
    house_key: [u8; 32],
}

impl KeyHolder {
    /// Wrap 32 raw key bytes.
    pub fn from_bytes(house_key: [u8; 32]) -> Self {
        KeyHolder { house_key }
    }

    /// Parse 64 hex characters (whitespace trimmed).
    pub fn from_hex(text: &str) -> Result<Self, String> {
        let trimmed = text.trim();
        if trimmed.len() != 64 {
            return Err(format!(
                "house key hex must be 64 hex characters (got {})",
                trimmed.len()
            ));
        }
        let bytes = trimmed.as_bytes();
        let mut key = [0u8; 32];
        for i in 0..32 {
            let hi = hex_nibble(bytes[i * 2])
                .ok_or_else(|| "house key has a non-hex character".to_string())?;
            let lo = hex_nibble(bytes[i * 2 + 1])
                .ok_or_else(|| "house key has a non-hex character".to_string())?;
            key[i] = (hi << 4) | lo;
        }
        Ok(KeyHolder { house_key: key })
    }

    /// Read the house key from a file: 32 raw bytes or 64 hex characters.
    pub fn load_file(path: &Path) -> Result<Self, String> {
        let bytes = fs::read(path)
            .map_err(|e| format!("cannot read key file '{}': {e}", path.display()))?;
        if bytes.len() == 32 {
            let mut key = [0u8; 32];
            key.copy_from_slice(&bytes);
            return Ok(KeyHolder { house_key: key });
        }
        let text = String::from_utf8_lossy(&bytes);
        Self::from_hex(&text)
    }

    /// The key bytes, crate-visible only (the service is the key holder; a
    /// client or status payload never receives them).
    pub(crate) fn house_key(&self) -> &[u8; 32] {
        &self.house_key
    }

    /// Open the durable embedded handler for `db` with the held key. The key
    /// bytes stay inside this call (key isolation): the returned handler owns
    /// the store's only key reference.
    pub fn open_durable(
        &self,
        db: &Path,
    ) -> Result<crate::embedded::DurableHandler, jawnql_txn::durable::DurableError> {
        crate::embedded::DurableHandler::open_default(db, self.house_key())
    }
}

impl fmt::Debug for KeyHolder {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("KeyHolder(<redacted>)")
    }
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Lock file path for a database (`<db>.lock`).
pub fn lock_path(db: &Path) -> PathBuf {
    let mut name = db.as_os_str().to_os_string();
    name.push(".lock");
    PathBuf::from(name)
}

/// Whether a lock file exists for `db`.
pub fn lock_present(db: &Path) -> bool {
    lock_path(db).exists()
}

/// Why a database lock could not be taken.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LockError {
    /// Stable code (`SVC_DB_LOCKED` when another daemon holds it).
    pub code: &'static str,
    /// Human message naming the owner pid when known.
    pub message: String,
}

impl fmt::Display for LockError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for LockError {}

/// Cross-platform exclusive lock for one database file: an atomically created
/// `<db>.lock` file holding the owner pid. `create_new` is atomic on Unix,
/// Windows and Android, so a second daemon (or embedded writer) refuses
/// instead of opening the same encrypted store twice.
#[derive(Debug)]
pub struct DbLock {
    path: PathBuf,
}

fn pid_is_alive(pid: u32) -> Option<bool> {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        return Some(Path::new("/proc").join(pid.to_string()).exists());
    }
    #[cfg(all(unix, not(any(target_os = "linux", target_os = "android"))))]
    {
        // kill -0 probes liveness without signalling.
        let status = std::process::Command::new("kill")
            .arg("-0")
            .arg(pid.to_string())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .ok()?;
        return Some(status.success());
    }
    #[cfg(not(unix))]
    {
        let _ = pid;
        None
    }
}

impl DbLock {
    /// Take the lock for `db`. Fails with `SVC_DB_LOCKED` when it is held by a
    /// live process; a lock file left by a killed daemon (owner pid gone) is
    /// reclaimed instead of stranding the database.
    pub fn acquire(db: &Path) -> Result<Self, LockError> {
        Self::acquire_inner(db, true)
    }

    fn acquire_inner(db: &Path, allow_reclaim: bool) -> Result<Self, LockError> {
        let path = lock_path(db);
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|e| LockError {
                    code: "SVC_TRANSPORT_IO",
                    message: format!("cannot create lock directory '{}': {e}", parent.display()),
                })?;
            }
        }
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(mut file) => {
                let _ = writeln!(file, "{}", std::process::id());
                let _ = file.sync_all();
                Ok(DbLock { path })
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                let owner = fs::read_to_string(&path)
                    .ok()
                    .and_then(|s| s.trim().parse::<u32>().ok());
                if allow_reclaim {
                    if let Some(pid) = owner {
                        if pid_is_alive(pid) == Some(false) {
                            let _ = fs::remove_file(&path);
                            return Self::acquire_inner(db, false);
                        }
                    }
                }
                let message = match owner {
                    Some(pid) => format!(
                        "database '{}' is locked by pid {} (lock file {})",
                        db.display(),
                        pid,
                        path.display()
                    ),
                    None => format!(
                        "database '{}' is locked (lock file {})",
                        db.display(),
                        path.display()
                    ),
                };
                Err(LockError {
                    code: "SVC_DB_LOCKED",
                    message,
                })
            }
            Err(e) => Err(LockError {
                code: "SVC_TRANSPORT_IO",
                message: format!("cannot create lock file '{}': {e}", path.display()),
            }),
        }
    }

    /// The lock file path.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The pid written in the lock file.
    pub fn owner_pid(&self) -> Option<u32> {
        fs::read_to_string(&self.path)
            .ok()
            .and_then(|s| s.trim().parse::<u32>().ok())
    }
}

impl Drop for DbLock {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

/// Result of `doctor` / `verify`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DoctorReport {
    /// The storage integrity report.
    pub check: CheckReport,
    /// Whether a daemon lock file is present for the database.
    pub lock_present: bool,
}

impl DoctorReport {
    /// True when the storage check passed.
    pub fn ok(&self) -> bool {
        self.check.ok
    }
}

/// Open the store and run the integrity check (`quick` skips page payloads).
pub fn doctor(db: &Path, key: &KeyHolder, quick: bool) -> Result<DoctorReport, StorageError> {
    let store = Store::open(db, key.house_key())?;
    Ok(DoctorReport {
        check: store.check(quick),
        lock_present: lock_present(db),
    })
}

/// Full verification (doctor with every page checked).
pub fn verify(db: &Path, key: &KeyHolder) -> Result<DoctorReport, StorageError> {
    doctor(db, key, false)
}

/// Online backup of the store at `db` to `dest`.
pub fn backup(db: &Path, key: &KeyHolder, dest: &Path) -> Result<BackupReport, StorageError> {
    let store = Store::open(db, key.house_key())?;
    store.backup(dest)
}

/// Restore `src` into `db` and verify the result.
pub fn restore(src: &Path, db: &Path, key: &KeyHolder) -> Result<RestoreReport, StorageError> {
    Store::restore(src, db, key.house_key())
}

/// Render the `jawnql status` human form.
pub fn status_text(metrics: &StatusMetrics) -> String {
    let mut out = String::new();
    let _ = writeln!(
        out,
        "status: sessions={} queries={} commits={} conflicts={} auth_failures={}",
        metrics.sessions,
        metrics.queries,
        metrics.commits,
        metrics.conflicts,
        metrics.auth_failures
    );
    let _ = writeln!(
        out,
        "  handler: wal_bytes={} cache_hits={} cache_misses={} fsyncs={} wakeups={}",
        metrics.handler.wal_bytes,
        metrics.handler.cache_hits,
        metrics.handler.cache_misses,
        metrics.handler.fsyncs,
        metrics.handler.wakeups
    );
    let _ = writeln!(
        out,
        "  latency_ms: p50={} p95={} p99={}",
        metrics.p50_ms, metrics.p95_ms, metrics.p99_ms
    );
    out
}

/// Render the `jawnql status --json` form (one line, trailing newline).
pub fn status_json(metrics: &StatusMetrics) -> String {
    format!(
        concat!(
            "{{\"sessions\":{},\"queries\":{},\"commits\":{},\"conflicts\":{},",
            "\"auth_failures\":{},\"wal_bytes\":{},\"cache_hits\":{},\"cache_misses\":{},",
            "\"fsyncs\":{},\"wakeups\":{},\"p50_ms\":{},\"p95_ms\":{},\"p99_ms\":{}}}\n"
        ),
        metrics.sessions,
        metrics.queries,
        metrics.commits,
        metrics.conflicts,
        metrics.auth_failures,
        metrics.handler.wal_bytes,
        metrics.handler.cache_hits,
        metrics.handler.cache_misses,
        metrics.handler.fsyncs,
        metrics.handler.wakeups,
        metrics.p50_ms,
        metrics.p95_ms,
        metrics.p99_ms
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::HandlerStatus;
    use jawnql_storage::StoreOptions;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn temp_dir(tag: &str) -> PathBuf {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!(
            "jawnql-service-ops-{tag}-{}-{n}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn page_payload(page_type: jawnql_page::PageType) -> Vec<u8> {
        use jawnql_page::{encode_payload, PayloadHeader, PAYLOAD_FLAG_LEAF};
        let header = PayloadHeader {
            page_type,
            flags: PAYLOAD_FLAG_LEAF,
            cell_count: 0,
            cell_content_start: 0,
            free_space_end: 0,
            fragmented_free_bytes: 0,
            reserved: 0,
            collection_id: 0,
            page_lsn: 0,
            page_generation: 0,
        };
        encode_payload(
            jawnql_storage::max_payload_size(jawnql_page::DEFAULT_PAGE_SIZE),
            &header,
            &[b"cell".to_vec()],
        )
        .unwrap()
    }

    fn sample_metrics() -> StatusMetrics {
        StatusMetrics {
            sessions: 2,
            queries: 100,
            commits: 40,
            conflicts: 1,
            auth_failures: 3,
            handler: HandlerStatus {
                wal_bytes: 8192,
                cache_hits: 90,
                cache_misses: 10,
                fsyncs: 40,
                wakeups: 5,
            },
            latencies_ms: (1..=100).collect(),
            p50_ms: 50,
            p95_ms: 95,
            p99_ms: 99,
        }
    }

    #[test]
    fn key_holder_redacts_and_parses_bytes_or_hex() {
        let key = KeyHolder::from_bytes([3u8; 32]);
        assert_eq!(format!("{:?}", key), "KeyHolder(<redacted>)");
        assert_eq!(key.house_key(), &[3u8; 32]);

        let hex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
        let from_hex = KeyHolder::from_hex(hex).unwrap();
        assert_eq!(from_hex.house_key()[0], 0x00);
        assert_eq!(from_hex.house_key()[31], 0xff);
        assert!(KeyHolder::from_hex("abcd").is_err());
        assert!(KeyHolder::from_hex(&"zz".repeat(32)).is_err());

        let dir = temp_dir("key");
        let raw = dir.join("raw.key");
        fs::write(&raw, [9u8; 32]).unwrap();
        assert_eq!(KeyHolder::load_file(&raw).unwrap().house_key(), &[9u8; 32]);
        let text = dir.join("hex.key");
        fs::write(&text, hex).unwrap();
        assert_eq!(KeyHolder::load_file(&text).unwrap().house_key(), from_hex.house_key());
        assert!(KeyHolder::load_file(&dir.join("missing.key")).is_err());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn db_lock_is_exclusive_and_released_on_drop() {
        let dir = temp_dir("lock");
        let db = dir.join("jawnos.jawnql");
        assert!(!lock_present(&db));
        let lock = DbLock::acquire(&db).unwrap();
        assert!(lock_present(&db));
        assert_eq!(lock.owner_pid(), Some(std::process::id()));
        assert_eq!(lock.path(), lock_path(&db));

        let err = DbLock::acquire(&db).unwrap_err();
        assert_eq!(err.code, "SVC_DB_LOCKED");
        assert!(err.to_string().contains("locked by pid"));
        drop(lock);
        assert!(!lock_present(&db));
        // The lock can be taken again once released.
        let again = DbLock::acquire(&db).unwrap();
        drop(again);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn stale_lock_from_a_dead_pid_is_reclaimed() {
        let dir = temp_dir("stalelock");
        let db = dir.join("jawnos.jawnql");
        fs::write(lock_path(&db), "4294967295\n").unwrap();
        assert!(lock_present(&db));
        let lock = DbLock::acquire(&db).expect("a dead owner pid must not strand the database");
        assert_eq!(lock.owner_pid(), Some(std::process::id()));
        drop(lock);
        assert!(!lock_present(&db));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn doctor_backup_and_restore_round_trip() {
        let dir = temp_dir("doctor");
        let db = dir.join("house.jawnql");
        let key = KeyHolder::from_bytes([5u8; 32]);
        let mut store = Store::create(&db, key.house_key(), 0, StoreOptions::default()).unwrap();
        let payload = page_payload(jawnql_page::PageType::BtreeLeaf);
        let _page = store.put_page(jawnql_page::PageType::BtreeLeaf, &payload).unwrap();
        store.commit().unwrap();
        drop(store);

        let report = doctor(&db, &key, true).unwrap();
        assert!(report.ok());
        assert!(report.check.quick);
        assert_eq!(report.check.pages_checked, 1);
        assert!(!report.lock_present);
        let verify_report = verify(&db, &key).unwrap();
        assert!(verify_report.ok());
        assert!(!verify_report.check.quick);

        let backup_path = dir.join("backup.jawnql");
        let backup = backup(&db, &key, &backup_path).unwrap();
        assert!(backup.path.exists());

        let restored = dir.join("restored.jawnql");
        let restore_report = restore(&backup_path, &restored, &key).unwrap();
        assert!(restore_report.verified);
        assert!(doctor(&restored, &key, false).unwrap().ok());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn status_renderers_carry_every_counter() {
        let metrics = sample_metrics();
        let text = status_text(&metrics);
        assert!(text.contains("sessions=2"));
        assert!(text.contains("queries=100"));
        assert!(text.contains("conflicts=1"));
        assert!(text.contains("fsyncs=40"));
        assert!(text.contains("p50=50"), "text was {text}");
        assert!(text.contains("p95=95"));
        assert!(text.contains("p99=99"));

        let json = status_json(&metrics);
        assert!(json.starts_with("{\"sessions\":2,"));
        assert!(json.contains("\"auth_failures\":3"));
        assert!(json.contains("\"p50_ms\":50"));
        assert!(json.trim_end().ends_with('}'));
    }
}
