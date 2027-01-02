//! `jawnqld` — the local jawnql database daemon (slice 6 part 2, job 706).
//!
//! The daemon owns one encrypted database file, its writer, page cache and
//! house key; every local process talks to it over the Unix-domain socket
//! with a per-process session token (docs/jawnql.md decisions 3, 8, 9, 17).
//! It runs in the foreground so a phone can host it as an Android foreground
//! service and a desktop/laptop can run it as a managed child.

use std::path::PathBuf;
use std::process::ExitCode;

use jawnql_service::foreground;
use jawnql_service::ops::{self, DbLock, KeyHolder};
use jawnql_service::policy::{AdaptiveCache, DeviceClass, PowerState};
use jawnql_service::{transport, ServiceCore, VERSION};

const USAGE: &str = "\
jawnqld — the local jawnql database service

usage:
  jawnqld --db PATH --key-file PATH [--socket PATH]
          [--device-class server|member|leaf] [--key-hex HEX]
          [--power mains|charging|battery:<percent>] [--state-file PATH]
          [--auth-token-file PATH]
          [--shun-file PATH] [--node NAME --sync-key-file PATH]
          [--sync-peer NAME=SOCKET]...
          [--json]
  jawnqld --version | --help
  jawnqld status|health|doctor|verify|backup|restore ...   (see --help)

The daemon takes the exclusive <db>.lock, opens the encrypted store with the
house key, binds the local socket (owner-only, default
$XDG_RUNTIME_DIR/jawnqld.sock or ~/.president/jawnqld.sock) and serves
connections in the foreground until interrupted. A second daemon on the same
database is refused with SVC_DB_LOCKED. --state-file writes the phone
foreground-service state (running, pid, device class, power, cache size) for
the Android wrapper to read for its notification. --auth-token-file
(32 raw bytes or 64 hex) additionally requires clients to present that
local token at Hello before a session is issued.
";

struct Args {
    db: Option<PathBuf>,
    key_file: Option<PathBuf>,
    key_hex: Option<String>,
    socket: Option<PathBuf>,
    device_class: DeviceClass,
    power: PowerState,
    state_file: Option<PathBuf>,
    auth_token_file: Option<PathBuf>,
    shun_file: Option<PathBuf>,
    node: Option<String>,
    sync_key_file: Option<PathBuf>,
    sync_peers: Vec<String>,
    json: bool,
    help: bool,
    version: bool,
}

fn default_socket() -> PathBuf {
    if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR") {
        if !dir.is_empty() {
            return PathBuf::from(dir).join("jawnqld.sock");
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        if !home.is_empty() {
            return PathBuf::from(home).join(".president").join("jawnqld.sock");
        }
    }
    PathBuf::from("jawnqld.sock")
}

fn parse_power(text: &str) -> Result<PowerState, String> {
    PowerState::from_config(text)
}

fn parse_args(args: &[String]) -> Result<Args, String> {
    let mut out = Args {
        db: None,
        key_file: None,
        key_hex: None,
        socket: None,
        device_class: DeviceClass::Member,
        power: PowerState::Mains,
        state_file: None,
        auth_token_file: None,
        shun_file: None,
        node: None,
        sync_key_file: None,
        sync_peers: Vec::new(),
        json: false,
        help: false,
        version: false,
    };
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "-h" || arg == "--help" || arg == "help" {
            out.help = true;
        } else if arg == "-V" || arg == "--version" || arg == "version" {
            out.version = true;
        } else if arg == "--json" {
            out.json = true;
        } else if let Some(value) = arg.strip_prefix("--") {
            let (name, inline) = match value.split_once('=') {
                Some((name, value)) => (name, Some(value.to_string())),
                None => (value, None),
            };
            let mut value_for = |name: &str| -> Result<String, String> {
                if let Some(value) = inline.clone() {
                    return Ok(value);
                }
                i += 1;
                args.get(i)
                    .cloned()
                    .ok_or_else(|| format!("option --{name} needs a value"))
            };
            match name {
                "db" => out.db = Some(PathBuf::from(value_for(name)?)),
                "key-file" => out.key_file = Some(PathBuf::from(value_for(name)?)),
                "key-hex" => out.key_hex = Some(value_for(name)?),
                "socket" => out.socket = Some(PathBuf::from(value_for(name)?)),
                "device-class" => {
                    out.device_class = DeviceClass::from_config(&value_for(name)?)?
                }
                "power" => out.power = parse_power(&value_for(name)?)?,
                "state-file" => out.state_file = Some(PathBuf::from(value_for(name)?)),
                "auth-token-file" => out.auth_token_file = Some(PathBuf::from(value_for(name)?)),
                "shun-file" => out.shun_file = Some(PathBuf::from(value_for(name)?)),
                "node" => out.node = Some(value_for(name)?),
                "sync-key-file" => out.sync_key_file = Some(PathBuf::from(value_for(name)?)),
                "sync-peer" => out.sync_peers.push(value_for(name)?),
                other => return Err(format!("unknown option --{other}")),
            }
        } else {
            return Err(format!("unexpected argument '{arg}'"));
        }
        i += 1;
    }
    Ok(out)
}

fn load_key(args: &Args) -> Result<KeyHolder, String> {
    if let Some(hex) = &args.key_hex {
        return KeyHolder::from_hex(hex);
    }
    match &args.key_file {
        Some(path) => KeyHolder::load_file(path),
        None => Err("a house key is required (--key-file PATH or --key-hex HEX)".to_string()),
    }
}

fn run(args: &[String]) -> Result<String, (u8, String)> {
    let parsed = parse_args(args).map_err(|e| (2u8, format!("jawnqld: {e}\n\n{USAGE}")))?;
    if parsed.help {
        return Ok(format!("{USAGE}\n{}", ops::OPS_USAGE));
    }
    if parsed.version {
        return Ok(format!("jawnqld {VERSION}\n"));
    }
    let db = parsed
        .db
        .clone()
        .ok_or_else(|| (2u8, format!("jawnqld: --db PATH is required\n\n{USAGE}")))?;
    let key = load_key(&parsed).map_err(|e| (2u8, format!("jawnqld: {e}\n\n{USAGE}")))?;
    let socket = parsed.socket.clone().unwrap_or_else(default_socket);

    let lock = DbLock::acquire(&db).map_err(|e| (1u8, format!("jawnqld: {e}\n")))?;
    let handler = key
        .open_durable(&db)
        .map_err(|e| (1u8, format!("jawnqld: open {}: {}: {}\n", db.display(), e.code(), e)))?;
    // The adaptive cache policy is resolved now and re-resolved whenever the
    // platform reports a power change (decision 17).
    let cache = AdaptiveCache::new(parsed.device_class, parsed.power);
    let policy = cache.policy();
    handler.set_cache_limit_bytes(policy.cache_bytes);
    #[cfg(feature = "peer")]
    let (handler, sync_driver) = {
        use jawnql_service::peer::{load_sync_key, PeerHandler, PeerSyncDriver, PeerSyncTarget};
        match (&parsed.node, &parsed.sync_key_file) {
            (Some(node), Some(path)) => {
                let sync_key = load_sync_key(path)
                    .map_err(|e| (2u8, format!("jawnqld: {e}\n")))?;
                let mut targets = Vec::new();
                for text in &parsed.sync_peers {
                    targets.push(
                        PeerSyncTarget::parse(text).map_err(|e| (2u8, format!("jawnqld: {e}\n")))?,
                    );
                }
                let driver = if targets.is_empty() {
                    None
                } else {
                    Some(PeerSyncDriver::new(node, socket.clone(), sync_key.clone(), targets))
                };
                (PeerHandler::new(handler, node, sync_key), driver)
            }
            (None, None) => {
                if !parsed.sync_peers.is_empty() {
                    return Err((
                        2u8,
                        "jawnqld: --sync-peer needs --node and --sync-key-file\n".to_string(),
                    ));
                }
                (PeerHandler::plain(handler), None)
            }
            _ => {
                return Err((
                    2u8,
                    "jawnqld: --node and --sync-key-file must be given together\n".to_string(),
                ))
            }
        }
    };
    #[cfg(not(feature = "peer"))]
    if parsed.node.is_some() || parsed.sync_key_file.is_some() {
        return Err((
            2u8,
            "jawnqld: --node/--sync-key-file need a build with the peer feature\n".to_string(),
        ));
    }
    #[cfg(not(feature = "peer"))]
    if !parsed.sync_peers.is_empty() {
        return Err((
            2u8,
            "jawnqld: --sync-peer needs a build with the peer feature\n".to_string(),
        ));
    }
    let server = transport::LocalServer::bind(&socket)
        .map_err(|e| (1u8, format!("jawnqld: bind {}: {}: {}\n", socket.display(), e.code(), e)))?;

    // The peer sync driver: one background tick per peer every 120 ms, pushing
    // this daemon's change feed delta over the signed Peer=13 rail. A peer that
    // is down keeps its cursor and is retried on the next tick; the loop ends
    // when the process does.
    #[cfg(feature = "peer")]
    if let Some(mut driver) = sync_driver {
        std::thread::spawn(move || loop {
            let _ = driver.tick_with(jawnql_service::peer::send_peer_envelope);
            std::thread::sleep(std::time::Duration::from_millis(120));
        });
    }

    // The phone foreground-service seam: write the state file an Android
    // wrapper reads for its notification (decision 8); the same policy drives
    // the cache size and maintenance gating (decision 17).
    let foreground = match &parsed.state_file {
        Some(path) => {
            let mut service = foreground::ForegroundService::new(
                path,
                &db,
                &socket,
                parsed.device_class,
                parsed.power,
                std::process::id(),
                foreground::now_ms(),
            );
            service
                .start()
                .map_err(|e| (1u8, format!("jawnqld: state file {}: {}", path.display(), e)))?;
            Some(service)
        }
        None => None,
    };

    let mut core = ServiceCore::with_os_entropy(handler);
    if let Some(path) = &parsed.auth_token_file {
        let token = ops::load_local_auth_token_file(path)
            .map_err(|e| (2u8, format!("jawnqld: {e}\n")))?;
        core = core.with_local_auth_token(token);
    }
    if let Some(path) = &parsed.shun_file {
        core = core.with_shun_file(path);
    }
    if let Some(service) = foreground {
        core = core.with_foreground(service);
    }
    let ready = if parsed.json {
        format!(
            "{{\"ok\":true,\"pid\":{},\"db\":\"{}\",\"socket\":\"{}\",\"device_class\":\"{}\",\"cache_bytes\":{},\"maintenance_allowed\":{},\"lock\":\"{}\"}}\n",
            std::process::id(),
            db.display(),
            socket.display(),
            policy.device_class.as_str(),
            policy.cache_bytes,
            policy.maintenance_allowed,
            lock.path().display()
        )
    } else {
        format!(
            "jawnqld: serving {} on {} (pid {}, device_class={}, cache_bytes={}, maintenance={})\n",
            db.display(),
            socket.display(),
            std::process::id(),
            policy.device_class.as_str(),
            policy.cache_bytes,
            if policy.maintenance_allowed { "allowed" } else { "deferred" }
        )
    };
    // Report readiness on stderr so a supervisor can watch the log; the
    // foreground loop below owns stdout.
    eprint!("{ready}");
    // The lock lives for the whole serve loop.
    let _held = lock;
    let served = server.serve(&mut core);
    if let Some(service) = core.foreground_mut() {
        let _ = service.stop();
    }
    served.map_err(|e| (1u8, format!("jawnqld: serve {}: {}\n", socket.display(), e)))?;
    Ok(String::new())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    // An ops subcommand (status/health/doctor/verify/backup/restore) runs
    // instead of the serve loop; anything else is parsed as serve flags.
    if let Some(outcome) = ops::run_ops_command(&args) {
        if !outcome.stdout.is_empty() {
            print!("{}", outcome.stdout);
        }
        if !outcome.stderr.is_empty() {
            eprint!("{}", outcome.stderr);
        }
        return ExitCode::from(outcome.code);
    }
    match run(&args) {
        Ok(text) => {
            if !text.is_empty() {
                print!("{text}");
            }
            ExitCode::SUCCESS
        }
        Err((code, message)) => {
            eprint!("{message}");
            ExitCode::from(code)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_device_class_power_and_help() {
        let args = vec![
            "--db".to_string(),
            "/tmp/x.jawnql".to_string(),
            "--key-hex".to_string(),
            "00".repeat(32),
            "--device-class".to_string(),
            "phone".to_string(),
            "--power".to_string(),
            "battery:15".to_string(),
            "--state-file".to_string(),
            "/tmp/jawnqld.state".to_string(),
            "--auth-token-file".to_string(),
            "/tmp/jawnqld-auth.token".to_string(),
            "--shun-file".to_string(),
            "/tmp/jawnql-shun.list".to_string(),
            "--node".to_string(),
            "hub".to_string(),
            "--sync-key-file".to_string(),
            "/tmp/jawnql-sync.key".to_string(),
            "--sync-peer".to_string(),
            "usab-b=/tmp/b.sock".to_string(),
            "--json".to_string(),
        ];
        let parsed = parse_args(&args).unwrap();
        assert_eq!(parsed.device_class, DeviceClass::Leaf);
        assert_eq!(parsed.power, PowerState::Battery(15));
        assert!(parsed.json);
        assert_eq!(parsed.socket, None);
        assert_eq!(parsed.state_file, Some(std::path::PathBuf::from("/tmp/jawnqld.state")));
        assert_eq!(
            parsed.auth_token_file,
            Some(std::path::PathBuf::from("/tmp/jawnqld-auth.token"))
        );
        assert_eq!(parsed.shun_file, Some(std::path::PathBuf::from("/tmp/jawnql-shun.list")));
        assert_eq!(parsed.node.as_deref(), Some("hub"));
        assert_eq!(
            parsed.sync_key_file,
            Some(std::path::PathBuf::from("/tmp/jawnql-sync.key"))
        );
        assert_eq!(parsed.sync_peers, vec!["usab-b=/tmp/b.sock".to_string()]);
        let help = parse_args(&["--help".to_string()]).unwrap();
        assert!(help.help);
        assert_eq!(parse_power("mains").unwrap(), PowerState::Mains);
        assert_eq!(parse_power("charging").unwrap(), PowerState::Charging);
        assert!(parse_power("battery:abc").is_err());
        assert!(parse_args(&["--bogus".to_string()]).is_err());
    }

    #[test]
    fn missing_db_or_key_is_a_usage_error() {
        let err = run(&["--help".to_string()]).unwrap();
        assert!(err.contains("jawnqld --db"));
        let (code, msg) = run(&[]).unwrap_err();
        assert_eq!(code, 2);
        assert!(msg.contains("--db"));
        let (code, msg) = run(&["--db".to_string(), "/tmp/none.jawnql".to_string()]).unwrap_err();
        assert_eq!(code, 2);
        assert!(msg.contains("key"));
    }
}
