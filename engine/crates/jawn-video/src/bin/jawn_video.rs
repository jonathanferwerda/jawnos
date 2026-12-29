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
use std::io::{BufRead, BufReader, Read, Write};
#[cfg(unix)]
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(unix)]
use std::sync::Arc;
#[cfg(unix)]
use std::thread;
#[cfg(unix)]
use std::time::Duration;

use jawn_video::serve::{handle_line, Engine};

/// The one-line usage string.
const USAGE: &str = "usage: jawn-video --serve [--socket PATH] [--plan FILE]\n\
                     jawn-video screen [--device /dev/video2] [--fps 15] [--region WxH+X+Y]\n\
                     jawn-video --version";

/// How long a probe of an existing socket waits for its peer to answer. A live
/// engine answers in microseconds; this only bounds a wedged one.
#[cfg(unix)]
const PROBE_TIMEOUT: Duration = Duration::from_millis(500);

/// How often the watchdog compares the bound socket file's identity. An engine
/// that lost its socket is invisible to the manager either way; this only
/// bounds how long it keeps serving first.
#[cfg(unix)]
const SOCKET_WATCH: Duration = Duration::from_millis(250);

/// A request is one JSON line; this bounds a client that never sends a newline.
#[cfg(unix)]
const MAX_LINE: usize = 4 * 1024 * 1024;

/// How long one client may stay idle mid-conversation. The serve loop is
/// single-threaded, so an unbounded read would wedge every other client.
#[cfg(unix)]
const CLIENT_READ_TIMEOUT: Duration = Duration::from_secs(30);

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
    if options.version {
        println!("jawn-video {}", jawn_video::ENGINE_VERSION);
        return Ok(());
    }
    if options.help {
        println!("{USAGE}");
        return Ok(());
    }
    if options.screen {
        return run_screen(
            options.device.unwrap_or_else(|| PathBuf::from("/dev/video2")),
            options.fps,
            options.region,
        );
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
    /// `--version`: print the engine version and exit.
    version: bool,
    /// `--help`: print usage and exit.
    help: bool,
    /// `--socket PATH`: override the default socket path.
    socket: Option<PathBuf>,
    /// `--plan FILE`: apply a stored plan before accepting clients.
    plan: Option<PathBuf>,
    /// `screen`: capture the desktop into a virtual camera and run.
    screen: bool,
    /// `--device PATH`: the v4l2loopback device (screen mode).
    device: Option<PathBuf>,
    /// `--fps N`: the capture ceiling (screen mode, default 15).
    fps: u32,
    /// `--region GEOMETRY`: one grim region instead of the whole output.
    region: Option<String>,
}

/// The screen subcommand: desktop frames from `GrimScreenSource` into the
/// `V4l2Sink`, until one of them refuses or the process is stopped (the
/// sink's Drop kills its ffmpeg child, so a stop never strands a writer).
fn run_screen(device: PathBuf, fps: u32, region: Option<String>) -> Result<(), String> {
    use jawn_video::{FrameRate, GrimScreenSource, Sink, Source, V4l2Sink};
    let rate = FrameRate::hz(fps.max(1));
    let mut source = GrimScreenSource::with_region(rate, region);
    let mut sink = V4l2Sink::new(&device, rate);
    eprintln!(
        "jawn-video screen: capturing to {} at {} fps (ctrl-c stops)",
        device.display(),
        rate.as_f64()
    );
    loop {
        let frame = source
            .next_frame()
            .map_err(|error| error.to_string())?
            .ok_or_else(|| "screen source ended".to_string())?;
        sink.write(&frame).map_err(|error| error.to_string())?;
    }
}

impl Options {
    /// Parse arguments, refusing anything this process does not understand.
    fn from_args<I: Iterator<Item = String>>(mut args: I) -> Result<Self, String> {
        let mut options = Self {
            serve: false,
            version: false,
            help: false,
            socket: None,
            plan: None,
            screen: false,
            device: None,
            fps: 15,
            region: None,
        };
        while let Some(argument) = args.next() {
            match argument.as_str() {
                "screen" => options.screen = true,
                "--serve" => options.serve = true,
                "--version" | "-V" => options.version = true,
                "--device" => {
                    let value = args.next().ok_or("--device wants a path")?;
                    options.device = Some(PathBuf::from(value));
                }
                "--fps" => {
                    let value = args.next().ok_or("--fps wants a number")?;
                    options.fps = value
                        .parse()
                        .map_err(|_| format!("--fps {value:?} is not a number"))?;
                }
                "--region" => {
                    options.region = Some(args.next().ok_or("--region wants a geometry")?);
                }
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

/// What a live engine's status answer tells us about the process behind it.
#[cfg(unix)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct LiveEngine {
    /// The pid the engine reports, when it is new enough to report one. The
    /// video status reply does not carry one today, so this is usually absent.
    pid: Option<u32>,
}

/// The file identity of a path. A replacement at the same path is a different
/// inode, which is how a displaced engine notices it no longer owns the name.
#[cfg(unix)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct SocketId {
    dev: u64,
    ino: u64,
}

#[cfg(unix)]
fn socket_id(path: &Path) -> Option<SocketId> {
    use std::os::unix::fs::MetadataExt;
    let meta = fs::metadata(path).ok()?;
    Some(SocketId {
        dev: meta.dev(),
        ino: meta.ino(),
    })
}

/// Ask whatever is listening on `path` for a status line.
///
/// `Some` means the peer answered in this engine's protocol with an ok status.
/// The pid rides in the status object when the engine reports one, so it is
/// absent for an engine too old to report one (and for the current video
/// status, which reports none). Only a path with nothing behind it — or a peer
/// that never answers — is stale.
#[cfg(unix)]
fn probe_live_engine(path: &Path) -> Option<LiveEngine> {
    use std::os::unix::net::UnixStream;
    let stream = UnixStream::connect(path).ok()?;
    stream.set_read_timeout(Some(PROBE_TIMEOUT)).ok()?;
    stream.set_write_timeout(Some(PROBE_TIMEOUT)).ok()?;
    (&stream)
        .write_all(b"{\"cmd\":\"video\",\"action\":\"status\"}\n")
        .ok()?;
    let mut reader = BufReader::new(&stream).take(MAX_LINE as u64);
    let mut line = String::new();
    match reader.read_line(&mut line) {
        Ok(0) | Err(_) => return None,
        Ok(_) => {}
    }
    let value: serde_json::Value = serde_json::from_str(line.trim()).ok()?;
    let answers_ok = match value.get("ok") {
        Some(serde_json::Value::Bool(true)) => true,
        Some(serde_json::Value::Number(number)) => {
            number.as_i64() == Some(1) || number.as_u64() == Some(1)
        }
        _ => false,
    };
    if !answers_ok {
        return None;
    }
    let pid = value
        .get("pid")
        .and_then(serde_json::Value::as_u64)
        .filter(|pid| *pid >= 1 && *pid <= u32::MAX as u64)
        .map(|pid| pid as u32);
    Some(LiveEngine { pid })
}

/// Block until the file at `path` is gone or is no longer the one `bound`
/// described. The serve loop calls this on a thread; returning is the signal
/// that another engine (or a person) took the path.
#[cfg(unix)]
fn wait_for_socket_change(path: &Path, bound: SocketId) {
    loop {
        thread::sleep(SOCKET_WATCH);
        if socket_id(path) != Some(bound) {
            return;
        }
    }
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

    // A socket left by a previous run would make bind fail. A live engine
    // behind the path answers a status probe, and unlinking it would steal
    // its path and leave it serving where nothing can reach it: refuse
    // instead. A file with nothing behind it (a crash remnant) does not
    // answer, and removing it is safe. `symlink_metadata` also clears a
    // dangling link that `exists()` would follow and miss.
    if fs::symlink_metadata(socket).is_ok() {
        if let Some(live) = probe_live_engine(socket) {
            return Err(match live.pid {
                Some(pid) => format!(
                    "another engine (pid {pid}) is already serving {}",
                    socket.display()
                ),
                None => format!("another engine is already serving {}", socket.display()),
            });
        }
        let _ = fs::remove_file(socket);
    }
    let listener = UnixListener::bind(socket)
        .map_err(|error| format!("bind {}: {error}", socket.display()))?;
    let _ = fs::set_permissions(socket, fs::Permissions::from_mode(0o600));
    let bound = socket_id(socket).ok_or_else(|| {
        format!(
            "cannot stat the socket {}: {}",
            socket.display(),
            std::io::Error::last_os_error()
        )
    })?;

    // A second engine used to unlink this path and bind its own, leaving this
    // one serving where nothing could reach it. Watch the file we bound: if
    // it is gone, or another engine replaced it (a new inode), this engine is
    // the invisible one and must go. The check runs on a thread so a blocked
    // `accept` cannot postpone it.
    let watched = socket.to_path_buf();
    let finished = Arc::new(AtomicBool::new(false));
    let watch_finished = Arc::clone(&finished);
    thread::spawn(move || {
        wait_for_socket_change(&watched, bound);
        // A clean exit removes the path just before the process goes; that is
        // not a replacement, and it must not print a second exit line.
        if watch_finished.load(Ordering::SeqCst) {
            return;
        }
        eprintln!(
            "jawn-video: the control socket {} was removed or replaced; exiting",
            watched.display()
        );
        // The clean unlink below must not run here: the replacement owns the
        // path now, and removing it would strand the engine that took over.
        std::process::exit(0);
    });

    let outcome = serve_loop(listener, socket, plan);
    finished.store(true, Ordering::SeqCst);
    // A clean exit unlinks the socket, but only if it is still the file this
    // engine bound. A crash leaves it behind, and the next start removes that
    // stale path before it binds.
    if socket_id(socket) == Some(bound) {
        let _ = fs::remove_file(socket);
    }
    outcome
}

/// Accept and serve clients until the listener fails.
#[cfg(unix)]
fn serve_loop(
    listener: std::os::unix::net::UnixListener,
    socket: &Path,
    plan: Option<&Path>,
) -> Result<(), String> {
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

/// Read one request per line and write one reply per line until the client
/// goes, the line grows past [`MAX_LINE`], or the client stays idle for
/// [`CLIENT_READ_TIMEOUT`]. The loop is single-threaded, so both bounds keep
/// one client from wedging every other one.
#[cfg(unix)]
fn serve_client(engine: &mut Engine, stream: std::os::unix::net::UnixStream) -> Result<(), String> {
    stream
        .set_read_timeout(Some(CLIENT_READ_TIMEOUT))
        .map_err(|error| format!("set client read timeout: {error}"))?;
    stream
        .set_write_timeout(Some(CLIENT_READ_TIMEOUT))
        .map_err(|error| format!("set client write timeout: {error}"))?;
    let mut reader = BufReader::new(
        stream
            .try_clone()
            .map_err(|error| format!("clone client stream: {error}"))?,
    );
    let mut writer = stream;
    loop {
        let mut line = String::new();
        // One byte past the cap, so a line of exactly the cap plus its newline
        // still fits while anything longer is seen as longer.
        let read = reader
            .by_ref()
            .take(MAX_LINE as u64 + 1)
            .read_line(&mut line);
        let read = match read {
            Ok(read) => read,
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                return Err(format!(
                    "read client: idle for {}s; closing",
                    CLIENT_READ_TIMEOUT.as_secs()
                ));
            }
            Err(error) => return Err(format!("read client: {error}")),
        };
        if read == 0 {
            return Ok(());
        }
        let content = line.strip_suffix('\n').unwrap_or(&line);
        if content.len() > MAX_LINE {
            let reply = serde_json::json!({"ok": 0, "error": "request line too large"}).to_string();
            let _ = writer
                .write_all(reply.as_bytes())
                .and_then(|_| writer.write_all(b"\n"))
                .and_then(|_| writer.flush());
            return Ok(());
        }
        if content.trim().is_empty() {
            continue;
        }
        let reply = handle_line(engine, content);
        let written = writer
            .write_all(reply.as_bytes())
            .and_then(|_| writer.write_all(b"\n"))
            .and_then(|_| writer.flush());
        if written.is_err() {
            // The client hung up mid-reply; accept the next one.
            return Ok(());
        }
    }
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
