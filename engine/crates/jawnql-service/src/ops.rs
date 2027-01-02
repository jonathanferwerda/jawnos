//! jawnqld operations (slice 6 part 2, job 706): the house-key holder kept
//! inside the service process, the cross-platform exclusive database lock,
//! `doctor`/`verify`, online backup/restore and the `jawnql status` renderers.
//!
//! It also holds the `jawnqld` ops subcommands (job 00000850): a small parser
//! and dispatcher ([`run_ops_command`]) for `status`, `health`, `doctor`,
//! `verify`, `backup` and `restore`, so the daemon entry can hand an operator
//! command to [`run_ops_command`] and fall through to serve mode otherwise.
//!
//! Key isolation (decision 2): [`KeyHolder`] holds the 32-byte house key for
//! the service in a zeroizing [`jawnql_crypto::HouseKey`] (wiped on drop and
//! redacted in `Debug`), never serialises it, never prints it in a
//! `Debug`/`Display` and never puts it in a Status/Error payload — clients
//! hold a per-process session token, not the database key. Transient key-file
//! and hex buffers are zeroized after the key is loaded.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::fmt::Write as _;
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};

use jawnql_crypto::HouseKey;
use jawnql_storage::{BackupReport, CheckReport, RestoreReport, StorageError, Store};
use zeroize::Zeroize;

use crate::transport;
use crate::StatusMetrics;

/// The house key held inside the service in a zeroizing
/// [`jawnql_crypto::HouseKey`] (wiped on drop); `Debug` redacts it.
pub struct KeyHolder {
    house_key: HouseKey,
}

impl KeyHolder {
    /// Wrap 32 raw key bytes (the temporary array is wiped after the copy).
    pub fn from_bytes(mut house_key: [u8; 32]) -> Self {
        let holder = KeyHolder { house_key: HouseKey::from_bytes(house_key) };
        house_key.zeroize();
        holder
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
        let holder = KeyHolder { house_key: HouseKey::from_bytes(key) };
        key.zeroize();
        Ok(holder)
    }

    /// Read the house key from a file: 32 raw bytes or 64 hex characters. The
    /// file buffer and hex text are zeroized after the key is parsed.
    pub fn load_file(path: &Path) -> Result<Self, String> {
        let mut bytes = fs::read(path)
            .map_err(|e| format!("cannot read key file '{}': {e}", path.display()))?;
        if bytes.len() == 32 {
            let mut key = [0u8; 32];
            key.copy_from_slice(&bytes);
            bytes.zeroize();
            let holder = Self::from_bytes(key);
            key.zeroize();
            return Ok(holder);
        }
        let mut text = String::from_utf8_lossy(&bytes).into_owned();
        bytes.zeroize();
        let out = Self::from_hex(&text);
        text.zeroize();
        out
    }

    /// The key bytes, crate-visible only (the service is the key holder; a
    /// client or status payload never receives them).
    pub(crate) fn house_key(&self) -> &[u8; 32] {
        self.house_key.as_bytes()
    }

    /// Open the durable embedded handler for `db`, moving the held
    /// house key into it: the holder is consumed, so after this call
    /// the handler's zeroizing `HouseKey` is the service's single key
    /// copy (key isolation / DEK separation — the storage layer derives
    /// and wraps the database DEK from it; no second raw copy is kept
    /// beside the handler for the daemon's lifetime). The key bytes
    /// stay inside this call (key isolation): the returned handler
    /// owns the store's only key reference.
    pub fn open_durable(
        self,
        db: &Path,
    ) -> Result<crate::embedded::DurableHandler, jawnql_txn::durable::DurableError> {
        crate::embedded::DurableHandler::open_with_house_key(
            db,
            self.house_key,
            jawnql_txn::durable::DurableOptions::default(),
        )
    }
}

impl fmt::Debug for KeyHolder {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("KeyHolder(<redacted>)")
    }
}

/// Load a local client-auth token file: 32 raw bytes or 64 hex
/// characters, the same spellings as the house key file. The two are
/// distinct secrets: this token only gates `Hello` session issue, it
/// never opens the database. File and hex buffers are zeroized after
/// parsing, mirroring [`KeyHolder::load_file`].
pub fn load_local_auth_token_file(
    path: &Path,
) -> Result<[u8; crate::LOCAL_AUTH_TOKEN_LEN], String> {
    let mut bytes = fs::read(path).map_err(|e| {
        format!("cannot read local auth token file '{}': {e}", path.display())
    })?;
    if bytes.len() == crate::LOCAL_AUTH_TOKEN_LEN {
        let mut token = [0u8; crate::LOCAL_AUTH_TOKEN_LEN];
        token.copy_from_slice(&bytes);
        bytes.zeroize();
        return Ok(token);
    }
    let mut text = String::from_utf8_lossy(&bytes).into_owned();
    bytes.zeroize();
    let trimmed_len = text.trim().len();
    if trimmed_len != crate::LOCAL_AUTH_TOKEN_LEN * 2 {
        text.zeroize();
        return Err(format!(
            "local auth token must be {} raw bytes or {} hex characters (got {})",
            crate::LOCAL_AUTH_TOKEN_LEN,
            crate::LOCAL_AUTH_TOKEN_LEN * 2,
            trimmed_len
        ));
    }
    let raw = text.trim().as_bytes();
    let mut token = [0u8; crate::LOCAL_AUTH_TOKEN_LEN];
    let mut parsed = Ok(());
    for i in 0..crate::LOCAL_AUTH_TOKEN_LEN {
        let hi = hex_nibble(raw[i * 2]);
        let lo = hex_nibble(raw[i * 2 + 1]);
        match (hi, lo) {
            (Some(hi), Some(lo)) => token[i] = (hi << 4) | lo,
            _ => {
                parsed = Err("local auth token has a non-hex character".to_string());
                break;
            }
        }
    }
    text.zeroize();
    parsed.map(|()| token)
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

/// Result of pruning snapshots beside a backup destination.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PruneReport {
    /// Snapshots left after the prune.
    pub kept: usize,
    /// Snapshot files removed, oldest first.
    pub removed: Vec<PathBuf>,
}

/// The snapshot family root: the file stem with every trailing `_<digits>` or
/// `-<digits>` group stripped (`store_0007` -> `store`,
/// `store-20270101-120000` -> `store`).
fn snapshot_base_stem(stem: &str) -> &str {
    let mut base = stem;
    while let Some(pos) = base.rfind(|c| c == '_' || c == '-') {
        let tail = &base[pos + 1..];
        if pos > 0 && !tail.is_empty() && tail.bytes().all(|b| b.is_ascii_digit()) {
            base = &base[..pos];
        } else {
            break;
        }
    }
    base
}

/// Whether `stem` names a snapshot of the family rooted at `base`: the root
/// itself, or the root followed by a `_`/`-` suffix that carries a digit (a
/// timestamp or sequence number) and only file-name characters.
fn snapshot_family_member(stem: &str, base: &str) -> bool {
    if stem == base {
        return true;
    }
    let Some(rest) = stem
        .strip_prefix(base)
        .and_then(|tail| tail.strip_prefix(|c| c == '_' || c == '-'))
    else {
        return false;
    };
    !rest.is_empty()
        && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        && rest.bytes().any(|b| b.is_ascii_digit())
}

fn split_file_ext(name: &str) -> (&str, Option<&str>) {
    match name.rfind('.') {
        Some(pos) if pos > 0 => (&name[..pos], Some(&name[pos + 1..])),
        _ => (name, None),
    }
}

/// Prune old snapshots beside `dest` after a successful backup, keeping the
/// `keep` newest by modification time (ties broken by name). This is the
/// retention option behind `jawnql store backup --keep N`, `jawnql backup
/// --keep N` and `jawnqld backup --keep N` (job 00001363).
///
/// A snapshot family is `dest` plus the siblings in its directory that share
/// its extension and whose stem is the destination's base stem (`store_0007`
/// -> `store`) or a `_`/`-` suffix of it carrying a digit (a timestamp or a
/// sequence number, e.g. `store-20270101-120000.jawnql`). Unrelated files are
/// never touched, and the just-written snapshot and the newest snapshot are
/// never removed.
pub fn prune_snapshots(dest: &Path, keep: usize) -> Result<PruneReport, String> {
    if keep == 0 {
        return Err("keep must be at least 1 (the newest snapshot is never pruned)".to_string());
    }
    let name = dest
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| format!("backup destination '{}' has no file name", dest.display()))?;
    let (stem, ext) = split_file_ext(name);
    let base = snapshot_base_stem(stem);
    let parent = match dest.parent() {
        Some(p) if !p.as_os_str().is_empty() => p,
        _ => Path::new("."),
    };
    let entries = fs::read_dir(parent)
        .map_err(|e| format!("cannot list snapshots in '{}': {e}", parent.display()))?;
    let mut members: Vec<(PathBuf, std::time::SystemTime)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(file_name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let (member_stem, member_ext) = split_file_ext(file_name);
        if member_ext != ext || !snapshot_family_member(member_stem, base) {
            continue;
        }
        let modified = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .unwrap_or(std::time::UNIX_EPOCH);
        members.push((path, modified));
    }
    // Newest first; equal mtimes sort by name so the choice is deterministic.
    members.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| b.0.cmp(&a.0)));
    let newest = members.first().map(|(path, _)| path.clone());
    // Protect the just-written destination by its file name in this directory
    // and by its canonical path, so an unnormalized `--dest` spelling
    // (`./snap.jawnql`, `dir/../snap.jawnql`) and tied mtimes (coarse
    // timestamps) can never put the fresh snapshot past `keep` (job 00001398).
    let dest_name = dest.file_name().map(|name| name.to_os_string());
    let dest_canonical = fs::canonicalize(dest).ok();
    let is_dest = |path: &Path| -> bool {
        path.file_name().map(|name| name.to_os_string()) == dest_name
            || match (&dest_canonical, fs::canonicalize(path).ok()) {
                (Some(want), Some(got)) => want == &got,
                _ => false,
            }
    };
    let mut removed = Vec::new();
    for (idx, (path, _)) in members.iter().enumerate() {
        if idx < keep || is_dest(path) || Some(path) == newest.as_ref() {
            continue;
        }
        if let Err(e) = fs::remove_file(path) {
            return Err(format!(
                "cannot prune snapshot '{}': {e} ({} older snapshot(s) removed first)",
                path.display(),
                removed.len()
            ));
        }
        removed.push(path.clone());
    }
    Ok(PruneReport { kept: members.len() - removed.len(), removed })
}

/// Parse the `--keep N` retention option (a positive snapshot count).
pub fn keep_option(raw: Option<&str>) -> Result<Option<usize>, String> {
    match raw {
        None => Ok(None),
        Some(text) => {
            let value: usize = text
                .trim()
                .parse()
                .map_err(|_| format!("--keep wants a positive integer (got '{text}')"))?;
            if value == 0 {
                return Err(
                    "--keep must be at least 1 (the newest snapshot is never pruned)".to_string()
                );
            }
            Ok(Some(value))
        }
    }
}

fn prune_after_backup(dest: &Path, keep: Option<usize>) -> Result<Option<PruneReport>, String> {
    match keep {
        Some(keep) => prune_snapshots(dest, keep).map(Some),
        None => Ok(None),
    }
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

/// The `jawnqld` ops subcommands an operator can run (job 00000850): a live
/// probe (`status`, `health`, `power`), an offline integrity check (`doctor`,
/// `verify`) and the online backup/restore the daemon exposes over its socket
/// (`backup`, `restore`).
pub const OPS_SUBCOMMANDS: &[&str] = &[
    "status", "health", "power", "jawncode", "doctor", "verify", "backup", "restore",
];

/// Usage for the `jawnqld` ops subcommands (shared with the daemon entry).
pub const OPS_USAGE: &str = "\
jawnqld ops subcommands

usage:
  jawnqld status  --socket PATH [--client-name NAME] [--auth-token-file PATH] [--json]
  jawnqld health  --socket PATH [--client-name NAME] [--auth-token-file PATH] [--json]
  jawnqld power   --socket PATH --power SPEC [--client-name NAME] [--auth-token-file PATH] [--json]
  jawnqld jawncode --socket PATH --query TEXT [--surface S] [--app A] [--limit N] [--client-name NAME] [--auth-token-file PATH] [--json]
  jawnqld doctor  --db PATH [--quick] [--json] [--key-file PATH | --key-hex HEX]
  jawnqld verify  --db PATH [--json] [--key-file PATH | --key-hex HEX]
  jawnqld backup  --socket PATH --dest PATH [--keep N] [--client-name NAME] [--auth-token-file PATH] [--json]
  jawnqld restore --socket PATH --src PATH --dest PATH [--client-name NAME] [--auth-token-file PATH] [--json]

status, health, power, backup and restore talk to a running jawnqld over its
local socket; doctor and verify check an offline database with the house key.
power reports a runtime power change (mains, charging or battery:<percent>) to
the foreground controller. --auth-token-file presents the local client-auth
token (32 raw bytes or 64 hex) a daemon started with --auth-token-file
requires at Hello.
";

/// Exit code plus the captured output of one ops subcommand.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpsOutcome {
    /// Process exit code: 0 on success, 1 on failure, 2 on a usage error.
    pub code: u8,
    /// Text for stdout (empty on a failure).
    pub stdout: String,
    /// Text for stderr (empty on success).
    pub stderr: String,
}

impl OpsOutcome {
    fn ok(stdout: String) -> Self {
        OpsOutcome {
            code: 0,
            stdout,
            stderr: String::new(),
        }
    }

    fn fail(message: impl AsRef<str>) -> Self {
        OpsOutcome {
            code: 1,
            stdout: String::new(),
            stderr: format!("jawnqld: {}\n", message.as_ref()),
        }
    }

    fn usage(message: impl AsRef<str>) -> Self {
        OpsOutcome {
            code: 2,
            stdout: String::new(),
            stderr: format!("jawnqld: {}\n\n{}", message.as_ref(), OPS_USAGE),
        }
    }
}

/// True when `args` names a `jawnqld` ops subcommand.
pub fn is_ops_subcommand(args: &[String]) -> bool {
    args.first()
        .map(|first| OPS_SUBCOMMANDS.contains(&first.as_str()))
        .unwrap_or(false)
}

/// Run one `jawnqld` ops subcommand (`status`, `health`, `power`, `doctor`,
/// `verify`, `backup`, `restore`). Returns `None` when `args` does not start
/// with an ops subcommand, so the daemon entry can fall through to serve mode.
pub fn run_ops_command(args: &[String]) -> Option<OpsOutcome> {
    let (name, rest) = args.split_first()?;
    match name.as_str() {
        "status" => Some(dispatch_status(rest)),
        "health" => Some(dispatch_health(rest)),
        "power" => Some(dispatch_power(rest)),
        "jawncode" => Some(dispatch_jawncode(rest)),
        "doctor" => Some(dispatch_doctor(rest, false)),
        "verify" => Some(dispatch_doctor(rest, true)),
        "backup" => Some(dispatch_backup(rest)),
        "restore" => Some(dispatch_restore(rest)),
        _ => None,
    }
}

/// Parsed `--name VALUE` options and boolean switches of one subcommand.
struct OpsFlags {
    values: BTreeMap<String, String>,
    switches: BTreeSet<String>,
}

impl OpsFlags {
    fn value(&self, name: &str) -> Option<&str> {
        self.values.get(name).map(String::as_str)
    }

    fn switch(&self, name: &str) -> bool {
        self.switches.contains(name)
    }

    fn require(&self, name: &str) -> Result<&str, String> {
        self.value(name)
            .ok_or_else(|| format!("--{name} is required"))
    }
}

fn parse_flags(
    args: &[String],
    value_flags: &[&str],
    switch_flags: &[&str],
) -> Result<OpsFlags, String> {
    let mut flags = OpsFlags {
        values: BTreeMap::new(),
        switches: BTreeSet::new(),
    };
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "-h" || arg == "--help" || arg == "help" {
            flags.switches.insert("help".to_string());
        } else if let Some(rest) = arg.strip_prefix("--") {
            let (name, inline) = match rest.split_once('=') {
                Some((name, value)) => (name, Some(value.to_string())),
                None => (rest, None),
            };
            if switch_flags.contains(&name) {
                if inline.is_some() {
                    return Err(format!("switch --{name} takes no value"));
                }
                flags.switches.insert(name.to_string());
            } else if value_flags.contains(&name) {
                let value = match inline {
                    Some(value) => value,
                    None => {
                        i += 1;
                        args.get(i)
                            .cloned()
                            .ok_or_else(|| format!("option --{name} needs a value"))?
                    }
                };
                flags.values.insert(name.to_string(), value);
            } else {
                return Err(format!("unknown option --{name}"));
            }
        } else if arg.starts_with('-') && arg.len() > 1 {
            return Err(format!("unknown option {arg}"));
        } else {
            return Err(format!("unexpected argument '{arg}'"));
        }
        i += 1;
    }
    Ok(flags)
}

fn json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out
}

fn load_key(flags: &OpsFlags) -> Result<KeyHolder, String> {
    if let Some(hex) = flags.value("key-hex") {
        return KeyHolder::from_hex(hex);
    }
    match flags.value("key-file") {
        Some(path) => KeyHolder::load_file(Path::new(path)),
        None => Err("a house key is required (--key-file PATH or --key-hex HEX)".to_string()),
    }
}

struct SocketSession {
    client: transport::Client<transport::LocalStream>,
    session: u64,
    token: [u8; crate::TOKEN_LEN],
}

impl SocketSession {
    fn open(
        socket: &Path,
        client_name: &str,
        label: &str,
        local_auth: Option<&[u8; crate::LOCAL_AUTH_TOKEN_LEN]>,
    ) -> Result<Self, String> {
        let mut client = transport::connect(socket)
            .map_err(|e| format!("{label} {}: {}: {}", socket.display(), e.code(), e))?;
        let hello = match local_auth {
            Some(token) => client.hello_with_local_auth(client_name, token),
            None => client.hello(client_name),
        };
        let (session, token) = hello
            .map_err(|e| format!("{label} hello: {}: {}", e.code(), e))?;
        Ok(SocketSession {
            client,
            session,
            token,
        })
    }

    fn close(mut self) {
        let _ = self.client.bye(self.session, &self.token);
    }
}

/// The optional `--auth-token-file` local-auth token for a socket op.
fn flags_local_auth(
    flags: &OpsFlags,
) -> Result<Option<[u8; crate::LOCAL_AUTH_TOKEN_LEN]>, String> {
    match flags.value("auth-token-file") {
        Some(path) => load_local_auth_token_file(Path::new(path)).map(Some),
        None => Ok(None),
    }
}

/// `jawnqld status --socket PATH [--client-name NAME] [--json]` — ask a
/// running daemon for its status metrics and render them.
pub fn dispatch_status(args: &[String]) -> OpsOutcome {
    let flags = match parse_flags(args, &["socket", "client-name", "auth-token-file"], &["json", "help"]) {
        Ok(f) => f,
        Err(e) => return OpsOutcome::usage(e),
    };
    if flags.switch("help") {
        return OpsOutcome::ok(OPS_USAGE.to_string());
    }
    let socket = match flags.require("socket") {
        Ok(value) => PathBuf::from(value),
        Err(e) => return OpsOutcome::usage(e),
    };
    let local_auth = match flags_local_auth(&flags) {
        Ok(token) => token,
        Err(e) => return OpsOutcome::usage(e),
    };
    let client_name = flags.value("client-name").unwrap_or("jawnqld-ops");
    let mut session = match SocketSession::open(&socket, client_name, "status", local_auth.as_ref()) {
        Ok(s) => s,
        Err(e) => return OpsOutcome::fail(e),
    };
    let metrics = match session.client.status(session.session, &session.token) {
        Ok(metrics) => metrics,
        Err(e) => return OpsOutcome::fail(format!("status: {}: {}", e.code(), e)),
    };
    session.close();
    if flags.switch("json") {
        OpsOutcome::ok(status_json(&metrics))
    } else {
        OpsOutcome::ok(status_text(&metrics))
    }
}

/// `jawnqld power --socket PATH --power SPEC [--client-name NAME] [--json]` —
/// report a runtime power change to a running daemon through the `Power`
/// opcode: the foreground controller resizes the adaptive cache, sets the
/// store cache limit and rewrites the state file. Prints the resolved policy;
/// fails when the daemon has no foreground controller (started without
/// `--state-file`).
pub fn dispatch_power(args: &[String]) -> OpsOutcome {
    let flags = match parse_flags(args, &["socket", "client-name", "power", "auth-token-file"], &["json", "help"]) {
        Ok(f) => f,
        Err(e) => return OpsOutcome::usage(e),
    };
    if flags.switch("help") {
        return OpsOutcome::ok(OPS_USAGE.to_string());
    }
    let socket = match flags.require("socket") {
        Ok(value) => PathBuf::from(value),
        Err(e) => return OpsOutcome::usage(e),
    };
    let spec = match flags.require("power") {
        Ok(value) => value.to_string(),
        Err(e) => return OpsOutcome::usage(e),
    };
    let client_name = flags.value("client-name").unwrap_or("jawnqld-ops");
    let local_auth = match flags_local_auth(&flags) {
        Ok(token) => token,
        Err(e) => return OpsOutcome::usage(e),
    };
    let mut session = match SocketSession::open(&socket, client_name, "power", local_auth.as_ref()) {
        Ok(s) => s,
        Err(e) => return OpsOutcome::fail(e),
    };
    let policy = match session.client.power(session.session, &session.token, &spec) {
        Ok(policy) => policy,
        Err(e) => return OpsOutcome::fail(format!("power: {}: {}", e.code(), e)),
    };
    session.close();
    if flags.switch("json") {
        OpsOutcome::ok(format!(
            "{{\"ok\":true,\"socket\":\"{}\",\"power\":\"{}\",\"cache_bytes\":{},\"maintenance_allowed\":{},\"interactive_compression\":{}}}\n",
            json_escape(&socket.to_string_lossy()),
            json_escape(&spec),
            policy.cache_bytes,
            policy.maintenance_allowed,
            policy.interactive_compression
        ))
    } else {
        OpsOutcome::ok(format!(
            "power: ok (socket={} power={} cache_bytes={} maintenance={} interactive_compression={})\n",
            socket.display(),
            spec,
            policy.cache_bytes,
            if policy.maintenance_allowed { "allowed" } else { "deferred" },
            if policy.interactive_compression { "on" } else { "off" }
        ))
    }
}

/// `jawnqld jawncode --socket PATH --query TEXT [--surface S] [--app A] [--limit N]
/// [--client-name NAME] [--auth-token-file PATH] [--json]` — the Guide/voice
/// one-call capability lookup over a running daemon's native jawncode index
/// (`Opcode::Jawncode`): prints the best capability, its score and its compiled
/// plan, or a no-match line with exit code 0.
pub fn dispatch_jawncode(args: &[String]) -> OpsOutcome {
    let flags = match parse_flags(
        args,
        &["socket", "client-name", "query", "surface", "app", "limit", "auth-token-file"],
        &["json", "help"],
    ) {
        Ok(f) => f,
        Err(e) => return OpsOutcome::usage(e),
    };
    if flags.switch("help") {
        return OpsOutcome::ok(OPS_USAGE.to_string());
    }
    let socket = match flags.require("socket") {
        Ok(value) => PathBuf::from(value),
        Err(e) => return OpsOutcome::usage(e),
    };
    let query = match flags.require("query") {
        Ok(value) => value.to_string(),
        Err(e) => return OpsOutcome::usage(e),
    };
    let limit = match flags.value("limit") {
        Some(raw) => match raw.parse::<u32>() {
            Ok(n) if n >= 1 => n,
            _ => return OpsOutcome::usage("--limit must be a positive integer".to_string()),
        },
        None => 1,
    };
    let client_name = flags.value("client-name").unwrap_or("jawnqld-ops");
    let local_auth = match flags_local_auth(&flags) {
        Ok(token) => token,
        Err(e) => return OpsOutcome::usage(e),
    };
    let mut session =
        match SocketSession::open(&socket, client_name, "jawncode", local_auth.as_ref()) {
            Ok(s) => s,
            Err(e) => return OpsOutcome::fail(e),
        };
    let request = crate::jawncode_wire::JawncodeLookupRequest {
        query,
        surface: flags.value("surface").map(str::to_string),
        app: flags.value("app").map(str::to_string),
        vector: None,
        limit,
    };
    let reply = match session
        .client
        .jawncode_lookup(session.session, &session.token, &request)
    {
        Ok(reply) => reply,
        Err(e) => return OpsOutcome::fail(format!("jawncode: {}: {}", e.code(), e)),
    };
    session.close();
    let Some(hit) = reply else {
        if flags.switch("json") {
            return OpsOutcome::ok(format!(
                "{{\"ok\":true,\"socket\":\"{}\",\"found\":0}}\n",
                json_escape(&socket.to_string_lossy())
            ));
        }
        return OpsOutcome::ok(format!(
            "jawncode: no capability matched (socket={})\n",
            socket.display()
        ));
    };
    if flags.switch("json") {
        OpsOutcome::ok(format!(
            "{{\"ok\":true,\"socket\":\"{}\",\"found\":1,\"name\":\"{}\",\"score\":{},\"canonical\":\"{}\",\"ir\":\"{}\"}}\n",
            json_escape(&socket.to_string_lossy()),
            json_escape(&hit.name),
            hit.score,
            json_escape(&hit.canonical),
            json_escape(&hit.ir)
        ))
    } else {
        OpsOutcome::ok(format!(
            "jawncode: {} score={} (socket={})\n{}\n",
            hit.name,
            hit.score,
            socket.display(),
            hit.canonical
        ))
    }
}

/// `jawnqld health --socket PATH [--client-name NAME] [--json]` — a liveness
/// probe of a running daemon: connect, open a session and confirm a Status
/// reply comes back. A dead socket exits 1 (`{"ok":false,...}` with `--json`).
pub fn dispatch_health(args: &[String]) -> OpsOutcome {
    let flags = match parse_flags(args, &["socket", "client-name", "auth-token-file"], &["json", "help"]) {
        Ok(f) => f,
        Err(e) => return OpsOutcome::usage(e),
    };
    if flags.switch("help") {
        return OpsOutcome::ok(OPS_USAGE.to_string());
    }
    let socket = match flags.require("socket") {
        Ok(value) => PathBuf::from(value),
        Err(e) => return OpsOutcome::usage(e),
    };
    let client_name = flags.value("client-name").unwrap_or("jawnqld-ops");
    let json = flags.switch("json");
    let local_auth = match flags_local_auth(&flags) {
        Ok(token) => token,
        Err(e) => return health_failure(&socket, json, &e),
    };

    let open = SocketSession::open(&socket, client_name, "health", local_auth.as_ref());
    let mut session = match open {
        Ok(s) => s,
        Err(e) => return health_failure(&socket, json, &e),
    };
    let metrics = match session.client.status(session.session, &session.token) {
        Ok(metrics) => metrics,
        Err(e) => {
            let message = format!("health: {}: {}", e.code(), e);
            return health_failure(&socket, json, &message);
        }
    };
    session.close();
    if json {
        OpsOutcome::ok(format!(
            "{{\"ok\":true,\"socket\":\"{}\",\"sessions\":{},\"queries\":{},\"commits\":{},\"conflicts\":{},\"auth_failures\":{}}}\n",
            json_escape(&socket.to_string_lossy()),
            metrics.sessions,
            metrics.queries,
            metrics.commits,
            metrics.conflicts,
            metrics.auth_failures
        ))
    } else {
        OpsOutcome::ok(format!(
            "health: ok (socket={} sessions={} queries={} commits={} conflicts={})\n",
            socket.display(),
            metrics.sessions,
            metrics.queries,
            metrics.commits,
            metrics.conflicts
        ))
    }
}

fn health_failure(socket: &Path, json: bool, message: &str) -> OpsOutcome {
    if json {
        OpsOutcome {
            code: 1,
            stdout: format!(
                "{{\"ok\":false,\"socket\":\"{}\",\"error\":\"{}\"}}\n",
                json_escape(&socket.to_string_lossy()),
                json_escape(message)
            ),
            stderr: String::new(),
        }
    } else {
        OpsOutcome::fail(message)
    }
}

/// `jawnqld doctor --db PATH ... [--quick]` / `jawnqld verify --db PATH ...` —
/// offline integrity check of the encrypted store with the house key plus
/// whether a daemon lock file is present. `verify` always checks every page.
pub fn dispatch_doctor(args: &[String], verify: bool) -> OpsOutcome {
    let flags = match parse_flags(
        args,
        &["db", "key-file", "key-hex"],
        &["json", "quick", "help"],
    ) {
        Ok(f) => f,
        Err(e) => return OpsOutcome::usage(e),
    };
    if flags.switch("help") {
        return OpsOutcome::ok(OPS_USAGE.to_string());
    }
    let db = match flags.require("db") {
        Ok(value) => PathBuf::from(value),
        Err(e) => return OpsOutcome::usage(e),
    };
    let key = match load_key(&flags) {
        Ok(key) => key,
        Err(e) => return OpsOutcome::usage(e),
    };
    let quick = !verify && flags.switch("quick");
    let report = match doctor(&db, &key, quick) {
        Ok(report) => report,
        Err(e) => return OpsOutcome::fail(format!("{}: {}", e.code, e.message)),
    };
    let label = if verify { "verify" } else { "doctor" };
    let code = if report.ok() { 0 } else { 1 };
    if flags.switch("json") {
        let failure_json = match &report.check.first_failure {
            Some(f) => format!(
                "{{\"code\":\"{}\",\"page\":{},\"message\":\"{}\"}}",
                json_escape(f.code),
                f.page.map(|p| p.to_string()).unwrap_or_else(|| "null".to_string()),
                json_escape(&f.message)
            ),
            None => "null".to_string(),
        };
        let body = format!(
            "{{\"ok\":{},\"quick\":{},\"pages_checked\":{},\"superblock_generation\":{},\"lock_present\":{},\"first_failure\":{}}}\n",
            report.check.ok,
            report.check.quick,
            report.check.pages_checked,
            report.check.superblock_generation,
            report.lock_present,
            failure_json
        );
        return OpsOutcome {
            code,
            stdout: body,
            stderr: String::new(),
        };
    }
    let mut out = format!(
        "{}: {} (pages_checked={} generation={} quick={} locked={})\n",
        label,
        if report.ok() { "ok" } else { "failed" },
        report.check.pages_checked,
        report.check.superblock_generation,
        report.check.quick,
        report.lock_present
    );
    if let Some(f) = &report.check.first_failure {
        let page = f.page.map(|p| p.to_string()).unwrap_or_else(|| "-".to_string());
        let _ = writeln!(out, "  failure: {} page {}: {}", f.code, page, f.message);
    }
    OpsOutcome {
        code,
        stdout: out,
        stderr: String::new(),
    }
}

/// `jawnqld backup --socket PATH --dest PATH [--client-name NAME] [--json]` —
/// an online backup requested from a running daemon.
pub fn dispatch_backup(args: &[String]) -> OpsOutcome {
    let flags = match parse_flags(
        args,
        &["socket", "dest", "client-name", "auth-token-file", "keep"],
        &["json", "help"],
    ) {
        Ok(f) => f,
        Err(e) => return OpsOutcome::usage(e),
    };
    if flags.switch("help") {
        return OpsOutcome::ok(OPS_USAGE.to_string());
    }
    let socket = match flags.require("socket") {
        Ok(value) => PathBuf::from(value),
        Err(e) => return OpsOutcome::usage(e),
    };
    let dest = match flags.require("dest") {
        Ok(value) => value.to_string(),
        Err(e) => return OpsOutcome::usage(e),
    };
    let keep = match keep_option(flags.value("keep")) {
        Ok(value) => value,
        Err(e) => return OpsOutcome::usage(e),
    };
    let client_name = flags.value("client-name").unwrap_or("jawnqld-ops");
    let local_auth = match flags_local_auth(&flags) {
        Ok(token) => token,
        Err(e) => return OpsOutcome::usage(e),
    };
    let mut session = match SocketSession::open(&socket, client_name, "backup", local_auth.as_ref()) {
        Ok(s) => s,
        Err(e) => return OpsOutcome::fail(e),
    };
    let report = match session.client.backup(session.session, &session.token, &dest) {
        Ok(report) => report,
        Err(e) => return OpsOutcome::fail(format!("backup: {}: {}", e.code(), e)),
    };
    session.close();
    let (pages, bytes, snapshot_seq) = match crate::embedded::decode_backup_report(&report) {
        Ok(values) => values,
        Err(e) => return OpsOutcome::fail(format!("backup report: {}", e)),
    };
    let pruned = match prune_after_backup(Path::new(&dest), keep) {
        Ok(report) => report,
        Err(e) => {
            return OpsOutcome::fail(format!("backup wrote {dest} but pruning failed: {e}"))
        }
    };
    let pruned_field = match &pruned {
        Some(report) => format!(",\"pruned\":{}", report.removed.len()),
        None => String::new(),
    };
    let prune_text = match &pruned {
        Some(report) => format!(
            ", kept {} snapshot(s), pruned {}",
            report.kept,
            report.removed.len()
        ),
        None => String::new(),
    };
    if flags.switch("json") {
        return OpsOutcome::ok(format!(
            "{{\"ok\":true,\"dest\":\"{}\",\"pages\":{},\"bytes\":{},\"snapshot_seq\":{}{}}}\n",
            json_escape(&dest),
            pages,
            bytes,
            snapshot_seq,
            pruned_field
        ));
    }
    OpsOutcome::ok(format!(
        "backup: ok ({} pages, {} bytes, snapshot {} -> {}{})\n",
        pages, bytes, snapshot_seq, dest, prune_text
    ))
}

/// `jawnqld restore --socket PATH --src PATH --dest PATH [--client-name NAME] [--json]`
/// — restore a backup into a new database file through a running daemon.
pub fn dispatch_restore(args: &[String]) -> OpsOutcome {
    let flags = match parse_flags(
        args,
        &["socket", "src", "dest", "client-name", "auth-token-file"],
        &["json", "help"],
    ) {
        Ok(f) => f,
        Err(e) => return OpsOutcome::usage(e),
    };
    if flags.switch("help") {
        return OpsOutcome::ok(OPS_USAGE.to_string());
    }
    let socket = match flags.require("socket") {
        Ok(value) => PathBuf::from(value),
        Err(e) => return OpsOutcome::usage(e),
    };
    let src = match flags.require("src") {
        Ok(value) => value.to_string(),
        Err(e) => return OpsOutcome::usage(e),
    };
    let dest = match flags.require("dest") {
        Ok(value) => value.to_string(),
        Err(e) => return OpsOutcome::usage(e),
    };
    let client_name = flags.value("client-name").unwrap_or("jawnqld-ops");
    let local_auth = match flags_local_auth(&flags) {
        Ok(token) => token,
        Err(e) => return OpsOutcome::usage(e),
    };
    let mut session = match SocketSession::open(&socket, client_name, "restore", local_auth.as_ref()) {
        Ok(s) => s,
        Err(e) => return OpsOutcome::fail(e),
    };
    let report = match session
        .client
        .restore(session.session, &session.token, &src, &dest)
    {
        Ok(report) => report,
        Err(e) => return OpsOutcome::fail(format!("restore: {}: {}", e.code(), e)),
    };
    session.close();
    let (pages, bytes, verified) = match crate::embedded::decode_restore_report(&report) {
        Ok(values) => values,
        Err(e) => return OpsOutcome::fail(format!("restore report: {}", e)),
    };
    if flags.switch("json") {
        return OpsOutcome::ok(format!(
            "{{\"ok\":true,\"src\":\"{}\",\"dest\":\"{}\",\"pages\":{},\"bytes\":{},\"verified\":{}}}\n",
            json_escape(&src),
            json_escape(&dest),
            pages,
            bytes,
            verified
        ));
    }
    OpsOutcome::ok(format!(
        "restore: ok ({} pages, {} bytes, verified={} -> {})\n",
        pages, bytes, verified, dest
    ))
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

    fn touch(path: &Path, unix_secs: u64) {
        fs::write(path, b"snapshot").unwrap();
        OpenOptions::new()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(unix_secs))
            .unwrap();
    }

    #[test]
    fn prune_snapshots_keeps_the_newest_and_the_just_written_backup() {
        let dir = temp_dir("prune");
        let dest = dir.join("store-20270104-000004.jawnql");
        touch(&dir.join("store-20270101-000001.jawnql"), 1_700_000_001);
        touch(&dir.join("store-20270102-000002.jawnql"), 1_700_000_002);
        touch(&dir.join("store-20270103-000003.jawnql"), 1_700_000_003);
        touch(&dest, 1_700_000_004);
        // Not part of the family: another stem, another extension, and a
        // suffix without a digit.
        touch(&dir.join("other-000001.jawnql"), 1_700_000_000);
        touch(&dir.join("store-20270101-000001.json"), 1_700_000_000);
        touch(&dir.join("store-backup.jawnql"), 1_700_000_000);

        let report = prune_snapshots(&dest, 2).unwrap();
        assert_eq!(report.kept, 2);
        assert_eq!(report.removed.len(), 2);
        assert!(!dir.join("store-20270101-000001.jawnql").exists());
        assert!(!dir.join("store-20270102-000002.jawnql").exists());
        assert!(dir.join("store-20270103-000003.jawnql").exists());
        assert!(dest.exists());
        assert!(dir.join("other-000001.jawnql").exists());
        assert!(dir.join("store-20270101-000001.json").exists());
        assert!(dir.join("store-backup.jawnql").exists());

        // The just-written snapshot is protected even when the caller names an
        // older file as the destination.
        let older = dir.join("store-20270101-000001.jawnql");
        touch(&older, 1_700_000_001);
        let report = prune_snapshots(&older, 1).unwrap();
        assert_eq!(report.kept, 2);
        assert!(older.exists(), "the destination is never pruned");
        assert!(dest.exists(), "the newest snapshot is never pruned");
        assert!(!dir.join("store-20270103-000003.jawnql").exists());

        assert!(prune_snapshots(&dest, 0).is_err());
        assert_eq!(keep_option(None).unwrap(), None);
        assert_eq!(keep_option(Some("3")).unwrap(), Some(3));
        assert!(keep_option(Some("0")).is_err());
        assert!(keep_option(Some("two")).is_err());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn prune_snapshots_protects_unnormalized_dest_with_tied_mtimes() {
        // Freja II follow-up (job 00001398): tied mtimes and a `./` or `..`
        // destination spelling must still keep the just-written snapshot.
        let dir = temp_dir("prune-tie");
        let dest = dir.join("store-1.jawnql");
        touch(&dest, 1_700_000_000);
        touch(&dir.join("store-2.jawnql"), 1_700_000_000);
        touch(&dir.join("store-3.jawnql"), 1_700_000_000);
        let spelled = dir.join(".").join("store-1.jawnql");
        let report = prune_snapshots(&spelled, 1).unwrap();
        assert!(
            dest.exists(),
            "a tied mtime and unnormalized dest never prune the written snapshot"
        );
        assert!(dir.join("store-3.jawnql").exists(), "the kept newest survives");
        assert!(!dir.join("store-2.jawnql").exists());
        assert_eq!(report.kept, 2);
        assert_eq!(report.removed.len(), 1);

        let nested = dir.join("sub");
        fs::create_dir_all(&nested).unwrap();
        touch(&dir.join("store-2.jawnql"), 1_700_000_000);
        let via_dotdot = nested.join("..").join("store-1.jawnql");
        let report = prune_snapshots(&via_dotdot, 1).unwrap();
        assert!(dest.exists());
        assert!(dir.join("store-3.jawnql").exists());
        assert!(!dir.join("store-2.jawnql").exists());
        assert_eq!(report.kept, 2);
        assert_eq!(report.removed.len(), 1);
        let _ = fs::remove_dir_all(&dir);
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
        let err = KeyHolder::from_hex(&"cd".repeat(31)).unwrap_err();
        assert!(!err.contains("cdcd"), "key error must not echo the key text: {err}");
        assert_eq!(std::mem::size_of::<KeyHolder>(), 32, "KeyHolder is one HouseKey");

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
