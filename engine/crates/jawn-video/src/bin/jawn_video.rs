//! `jawn-video` — the frame-graph process and its JSON-line control socket.
//!
//! The process is optional, like `jawn-audio`: the manager starts it when the
//! machine can build it and speaks one JSON object per line over a UNIX socket
//! (`docs/video-engine.md` §4.1, §4.5). One client at a time; when it
//! disconnects the loop accepts the next.
//!
//! Usage: `jawn-video --serve [--socket PATH] [--plan FILE]`.
//! The socket path defaults to `$JAWNOS_VIDEO_SOCKET`, then
//! `$XDG_STATE_HOME/jawnos/video/video.sock`, then
//! `$HOME/.local/state/jawnos/video/video.sock`, then `.president/video.sock`.

use std::env;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

#[cfg(unix)]
use std::fs;
#[cfg(unix)]
use std::io::{BufRead, BufReader, Write};

use jawn_video::serve::{handle_line, Engine};

/// The one-line usage string.
const USAGE: &str = "usage: jawn-video --serve [--socket PATH] [--plan FILE]";

/// Parse the command line, serve, and map a failure to a non-zero status.
fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("jawn-video: {message}");
            ExitCode::FAILURE
        }
    }
}

/// Everything `main` does, so errors are values rather than a panic.
fn run() -> Result<(), String> {
    let options = Options::from_args(env::args().skip(1))?;
    if options.help {
        println!("{USAGE}");
        return Ok(());
    }
    if !options.serve {
        println!("{USAGE}");
        return Ok(());
    }
    let socket = match options.socket {
        Some(path) => path,
        None => default_socket_path(),
    };
    serve(&socket, options.plan.as_deref())
}

/// The small flag set this process understands.
struct Options {
    /// `--serve`: run the control socket.
    serve: bool,
    /// `--help`: print usage and exit.
    help: bool,
    /// `--socket PATH`: override the default socket path.
    socket: Option<PathBuf>,
    /// `--plan FILE`: apply a stored plan before accepting clients.
    plan: Option<PathBuf>,
}

impl Options {
    /// Parse arguments, refusing anything this process does not understand.
    fn from_args<I: Iterator<Item = String>>(mut args: I) -> Result<Self, String> {
        let mut options = Self {
            serve: false,
            help: false,
            socket: None,
            plan: None,
        };
        while let Some(argument) = args.next() {
            match argument.as_str() {
                "--serve" => options.serve = true,
                "--help" | "-h" => options.help = true,
                "--socket" => {
                    let value = args.next().ok_or("--socket wants a path")?;
                    options.socket = Some(PathBuf::from(value));
                }
                "--plan" => {
                    let value = args.next().ok_or("--plan wants a file")?;
                    options.plan = Some(PathBuf::from(value));
                }
                other => return Err(format!("unknown argument {other:?}\n{USAGE}")),
            }
        }
        Ok(options)
    }
}

/// The socket path, in the order the design names.
fn default_socket_path() -> PathBuf {
    if let Some(path) = env::var_os("JAWNOS_VIDEO_SOCKET") {
        if !path.is_empty() {
            return PathBuf::from(path);
        }
    }
    if let Some(state) = env::var_os("XDG_STATE_HOME") {
        let state = PathBuf::from(state);
        if !state.as_os_str().is_empty() {
            return state.join("jawnos").join("video").join("video.sock");
        }
    }
    if let Some(home) = env::var_os("HOME") {
        let home = PathBuf::from(home);
        if !home.as_os_str().is_empty() {
            return home
                .join(".local")
                .join("state")
                .join("jawnos")
                .join("video")
                .join("video.sock");
        }
    }
    PathBuf::from(".president").join("video.sock")
}

/// Bind the socket and serve clients until the process is stopped.
#[cfg(unix)]
fn serve(socket: &Path, plan: Option<&Path>) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::UnixListener;

    if let Some(parent) = socket.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|error| format!("create {}: {error}", parent.display()))?;
            // Owner-only, so another account cannot watch or replace the socket.
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
    }

    // A socket left by a previous run would make bind fail. This process owns
    // the path, so removing it is safe; a genuinely live engine will hold the
    // bind and the error below will say so. `symlink_metadata` also clears a
    // dangling link that `exists()` would follow and miss.
    if fs::symlink_metadata(socket).is_ok() {
        let _ = fs::remove_file(socket);
    }
    let listener = UnixListener::bind(socket)
        .map_err(|error| format!("bind {}: {error}", socket.display()))?;
    let _ = fs::set_permissions(socket, fs::Permissions::from_mode(0o600));

    let mut engine = Engine::new();
    if let Some(plan_path) = plan {
        apply_plan_file(&mut engine, plan_path)?;
    }

    for stream in listener.incoming() {
        match stream {
            Ok(stream) => {
                if let Err(error) = serve_client(&mut engine, stream) {
                    // A client failure is that client's problem; keep serving.
                    eprintln!("jawn-video: client: {error}");
                }
            }
            Err(error) => {
                return Err(format!("accept on {}: {error}", socket.display()));
            }
        }
    }
    Ok(())
}

/// A build without UNIX sockets says so plainly instead of failing to compile.
#[cfg(not(unix))]
fn serve(_socket: &Path, _plan: Option<&Path>) -> Result<(), String> {
    Err("the video control socket is not supported on this platform".to_string())
}

/// Read one request per line and write one reply per line until the client goes.
#[cfg(unix)]
fn serve_client(engine: &mut Engine, stream: std::os::unix::net::UnixStream) -> Result<(), String> {
    let reader = BufReader::new(
        stream
            .try_clone()
            .map_err(|error| format!("clone client stream: {error}"))?,
    );
    let mut writer = stream;
    for line in reader.lines() {
        let line = match line {
            Ok(line) => line,
            Err(error) => return Err(format!("read client: {error}")),
        };
        if line.trim().is_empty() {
            continue;
        }
        let reply = handle_line(engine, &line);
        let written = writer
            .write_all(reply.as_bytes())
            .and_then(|_| writer.write_all(b"\n"))
            .and_then(|_| writer.flush());
        if written.is_err() {
            // The client hung up mid-reply; accept the next one.
            return Ok(());
        }
    }
    Ok(())
}

/// Apply `--plan FILE` at startup.
///
/// The file may hold the plan object alone or a whole
/// `{"cmd":"video","action":"plan","plan":{...}}` request, so either saved form
/// works. A refused plan is a startup error, not a silent no-op.
#[cfg(unix)]
fn apply_plan_file(engine: &mut Engine, path: &Path) -> Result<(), String> {
    let text = fs::read_to_string(path)
        .map_err(|error| format!("read plan {}: {error}", path.display()))?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(format!("plan file {} is empty", path.display()));
    }
    let line = match serde_json::from_str::<serde_json::Value>(trimmed) {
        Ok(serde_json::Value::Object(object)) if object.contains_key("cmd") => trimmed.to_string(),
        Ok(_) => format!(r#"{{"cmd":"video","action":"plan","plan":{trimmed}}}"#),
        Err(error) => {
            return Err(format!(
                "plan file {} is not JSON: {error}",
                path.display()
            ))
        }
    };
    let reply = handle_line(engine, &line);
    let accepted = serde_json::from_str::<serde_json::Value>(&reply)
        .ok()
        .and_then(|value| value.get("ok").and_then(serde_json::Value::as_i64))
        .map(|ok| ok == 1)
        .unwrap_or(false);
    if accepted {
        Ok(())
    } else {
        Err(format!("plan file {} was refused: {reply}", path.display()))
    }
}
