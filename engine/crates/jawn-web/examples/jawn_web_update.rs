//! Check, apply and roll back a staged jawn-web host update (A6.4).
//!
//!   jawn_web_update --host perl/web/jawn-web --check
//!   jawn_web_update --host perl/web/jawn-web --current 0.1.7441 \
//!       --apply new-jawn-web [--now-ms N] [--channel working|stable]
//!   jawn_web_update --host perl/web/jawn-web --rollback [--channel working|stable]
//!
//! The host's manifest sidecar (`<host>.update`) is written by
//! `scripts/build_web.pl`; the cadence state lives in `<host>.update-state` and
//! the previous host is kept at `<host>.previous` for rollback.

use std::process::ExitCode;

use jawn_web::{
    apply_staged_host_update, check_staged_host, read_manifest_sidecar, rollback_staged_host,
    update_state_path, EngineVersion, UpdateCadence, UpdateChannel, UpdatePolicy, UpdateStatus,
};

const USAGE: &str = "usage: jawn_web_update --host PATH [--check | --apply ARTIFACT | --rollback]\n\
       [--current VERSION] [--channel working|stable] [--now-ms N]";

struct Options {
    host: String,
    check: bool,
    apply: Option<String>,
    rollback: bool,
    current: Option<EngineVersion>,
    channel: Option<UpdateChannel>,
    now_ms: u64,
}

fn parse_args() -> Result<Options, String> {
    let mut host = "perl/web/jawn-web".to_string();
    let mut check = false;
    let mut apply = None;
    let mut rollback = false;
    let mut current = None;
    let mut channel = None;
    let mut now_ms = 0u64;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--host" => host = args.next().ok_or("--host needs a path")?,
            "--check" => check = true,
            "--apply" => apply = Some(args.next().ok_or("--apply needs an artifact path")?),
            "--rollback" => rollback = true,
            "--current" => {
                let text = args.next().ok_or("--current needs a version")?;
                current = Some(EngineVersion::parse(&text).ok_or("--current needs a version")?);
            }
            "--channel" => {
                let text = args.next().ok_or("--channel needs working or stable")?;
                channel = Some(UpdateChannel::parse(&text).ok_or("--channel needs working or stable")?);
            }
            "--now-ms" => {
                let text = args.next().ok_or("--now-ms needs a number")?;
                now_ms = text.parse().map_err(|_| "--now-ms needs a number")?;
            }
            "--help" | "-h" => return Err(USAGE.to_string()),
            other => return Err(format!("unknown argument {other}\n{USAGE}")),
        }
    }
    let modes = [check, apply.is_some(), rollback].iter().filter(|mode| **mode).count();
    if modes != 1 {
        return Err(USAGE.to_string());
    }
    Ok(Options {
        host,
        check,
        apply,
        rollback,
        current,
        channel,
        now_ms,
    })
}

fn policy_for(channel: Option<UpdateChannel>) -> UpdatePolicy {
    match channel {
        Some(UpdateChannel::Stable) => UpdatePolicy::stable(),
        _ => UpdatePolicy::working(),
    }
}

fn status_text(status: UpdateStatus) -> String {
    match status {
        UpdateStatus::UpToDate => "up-to-date".to_string(),
        UpdateStatus::Available(version) => format!("applied {version}"),
        UpdateStatus::RolledBack(version) => format!("rolled-back {version}"),
    }
}

fn run(options: Options) -> Result<String, String> {
    if options.check {
        let manifest = check_staged_host(&options.host).map_err(|err| err.to_string())?;
        let size = manifest.size_bytes.unwrap_or(0);
        return Ok(format!(
            "ok {} {} {}",
            manifest.version, manifest.sha256, size
        ));
    }
    if let Some(artifact) = options.apply {
        let manifest = read_manifest_sidecar(&options.host).map_err(|err| err.to_string())?;
        let bytes = std::fs::read(&artifact)
            .map_err(|err| format!("cannot read update artifact {artifact}: {err}"))?;
        let policy = policy_for(options.channel.or(Some(manifest.channel)));
        let state_path = update_state_path(&options.host);
        let mut cadence = match std::fs::read_to_string(&state_path) {
            Ok(text) => UpdateCadence::from_record(policy.clone(), text.trim())
                .map_err(|err| err.to_string())?,
            Err(_) => {
                let current = options
                    .current
                    .ok_or("--current VERSION is required for the first update")?;
                UpdateCadence::new(policy, current).map_err(|err| err.to_string())?
            }
        };
        let status = apply_staged_host_update(
            &options.host,
            manifest,
            &bytes,
            &mut cadence,
            options.now_ms,
        )
        .map_err(|err| err.to_string())?;
        return Ok(status_text(status));
    }
    let policy = policy_for(options.channel);
    let restored = rollback_staged_host(&options.host, policy).map_err(|err| err.to_string())?;
    Ok(format!("rolled-back {restored}"))
}

fn main() -> ExitCode {
    match parse_args().and_then(run) {
        Ok(message) => {
            println!("{message}");
            ExitCode::SUCCESS
        }
        Err(message) => {
            eprintln!("jawn_web_update: {message}");
            ExitCode::FAILURE
        }
    }
}
