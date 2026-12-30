//! `jawnqld` — the local jawnql database daemon (slice 6 part 2, job 706).
//!
//! The daemon owns one encrypted database file, its writer, page cache and
//! house key; every local process talks to it over the Unix-domain socket
//! with a per-process session token (docs/jawnql.md decisions 3, 8, 9, 17).
//! It runs in the foreground so a phone can host it as an Android foreground
//! service and a desktop/laptop can run it as a managed child.

use std::path::PathBuf;
use std::process::ExitCode;

use jawnql_service::ops::{DbLock, KeyHolder};
use jawnql_service::policy::{AdaptiveCache, DeviceClass, PowerState};
use jawnql_service::{transport, ServiceCore, VERSION};

const USAGE: &str = "\
jawnqld — the local jawnql database service

usage:
  jawnqld --db PATH --key-file PATH [--socket PATH]
          [--device-class server|member|leaf] [--key-hex HEX]
          [--power mains|charging|battery:<percent>] [--json]
  jawnqld --version | --help

The daemon takes the exclusive <db>.lock, opens the encrypted store with the
house key, binds the local socket (owner-only, default
$XDG_RUNTIME_DIR/jawnqld.sock or ~/.president/jawnqld.sock) and serves
connections in the foreground until interrupted. A second daemon on the same
database is refused with SVC_DB_LOCKED.
";

struct Args {
    db: Option<PathBuf>,
    key_file: Option<PathBuf>,
    key_hex: Option<String>,
    socket: Option<PathBuf>,
    device_class: DeviceClass,
    power: PowerState,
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
    match text.trim().to_ascii_lowercase().as_str() {
        "mains" | "ac" => Ok(PowerState::Mains),
        "charging" => Ok(PowerState::Charging),
        "battery" => Ok(PowerState::Battery(100)),
        other => match other.strip_prefix("battery:") {
            Some(percent) => percent
                .parse::<u8>()
                .map(|p| PowerState::Battery(p.min(100)))
                .map_err(|_| format!("battery percent must be 0-100 (got '{other}')")),
            None => Err(format!(
                "unknown power state '{text}' (expected mains, charging or battery:<percent>)"
            )),
        },
    }
}

fn parse_args(args: &[String]) -> Result<Args, String> {
    let mut out = Args {
        db: None,
        key_file: None,
        key_hex: None,
        socket: None,
        device_class: DeviceClass::Member,
        power: PowerState::Mains,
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
        return Ok(USAGE.to_string());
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
    let server = transport::LocalServer::bind(&socket)
        .map_err(|e| (1u8, format!("jawnqld: bind {}: {}: {}\n", socket.display(), e.code(), e)))?;

    // The adaptive cache policy is resolved now and re-resolved whenever the
    // platform reports a power change (decision 17).
    let cache = AdaptiveCache::new(parsed.device_class, parsed.power);
    let policy = cache.policy();

    let mut core = ServiceCore::new(handler, transport::os_seed());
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
    server
        .serve(&mut core)
        .map_err(|e| (1u8, format!("jawnqld: serve {}: {}\n", socket.display(), e)))?;
    Ok(String::new())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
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
            "--json".to_string(),
        ];
        let parsed = parse_args(&args).unwrap();
        assert_eq!(parsed.device_class, DeviceClass::Leaf);
        assert_eq!(parsed.power, PowerState::Battery(15));
        assert!(parsed.json);
        assert_eq!(parsed.socket, None);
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
