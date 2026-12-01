//! `remote-agent` — the JawnOS remote desktop endpoint (v1, Windows first).
//!
//! `--check` is the offline half: it prints the hello, the picture header and a
//! validated input batch without opening a socket or injecting anything.
//! `--serve` dials the viewer, sends hello, waits for welcome, then streams
//! live pictures from Windows Graphics Capture (or one framed JPEG with
//! `--jpeg`), applying input batches until stop.
//! `--room` joins a switch room with a bearer pass instead; see `TRANSPORT.md`
//! for what the switch relay carries and what it cannot.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

use remote_agent::capture::{self, CaptureConfig, CapturedFrame};
use remote_agent::clipboard::{self, ClipboardBackend, ThreadSleeper};
use remote_agent::consent::{self, ConsentMode, LOCAL_STOP_REASON, LocalSession};
use remote_agent::local_input::{self, YIELD_THRESHOLD};
use remote_agent::protocol::{
    AgentInfo, FRAME_MAGIC, Hello, MAX_PICTURE_BYTES, Screen, Welcome, build_frame,
    frame_header_hex, looks_like_jpeg, parse_batch,
};
use remote_agent::room;
use remote_agent::stream::{Decision, Pacer, STATS_INTERVAL};
use remote_agent::transport::{require_tls_for_remote, room_ws_url, with_grant};

#[cfg(windows)]
use remote_agent::windows::Injector;

/// A build for a non-Windows host still checks and still speaks the wire; it
/// simply cannot put a key down. The endpoint itself is a Windows binary.
#[cfg(not(windows))]
struct Injector;

#[cfg(not(windows))]
impl Injector {
    fn new() -> Self {
        Self
    }

    fn apply(&mut self, _event: &remote_agent::protocol::InputEvent) {}

    fn release(&mut self) {}
}

#[cfg(not(windows))]
impl remote_agent::inject::InputSink for Injector {
    fn apply(&mut self, event: &remote_agent::protocol::InputEvent) {
        Injector::apply(self, event);
    }

    fn release(&mut self) {
        Injector::release(self);
    }
}

type Socket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

type WsNext = Result<
    Option<Result<Message, tokio_tungstenite::tungstenite::Error>>,
    tokio::time::error::Elapsed,
>;

/// One ready event in the `--serve` loop.
enum ServeInput {
    Ws(WsNext),
    Frame(Option<CapturedFrame>),
    Stats,
    /// The customer pressed Stop on this machine.
    LocalStop,
}

const IDLE_TIMEOUT: Duration = Duration::from_secs(30);

const CHECK_BATCH: &str = r#"{"type":"input","events":[
  {"t":"move","x":0.5,"y":0.25},
  {"t":"button","b":"left","d":1},
  {"t":"button","b":"left","d":0},
  {"t":"type","s":"hello"},
  {"t":"key","k":"ctrl+v"}
]}"#;

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("remote-agent: {message}");
            ExitCode::from(2)
        }
    }
}

fn run() -> Result<(), String> {
    let args = Args::parse(std::env::args().skip(1))?;
    if args.help {
        print!("{}", usage());
        return Ok(());
    }
    // Consent is a customer-side promise: ask on a Windows desktop unless the
    // caller opted out for tests or automation. The flag is validated even for
    // `--check` so a typo is named rather than ignored; a desktop is only
    // required once a session actually runs.
    let consent_mode = ConsentMode::from_arg(args.consent.as_deref())?;
    if args.check {
        return run_check();
    }
    consent::consent_supported(consent_mode, cfg!(windows))?;

    // A session token is the customer's zero-argument path: the page saved the
    // agent as JawnOS-Remote-Agent-<token>.exe, and first run asks the switch
    // for the room and pass behind that token. An explicit --room/--pass wins.
    let mut session_room = None;
    let mut session_pass = None;
    if !args.serve && args.room.is_none() && args.pass.is_none() {
        let token = args
            .session
            .clone()
            .or_else(remote_agent::session::token_from_exe);
        if let Some(token) = token {
            let switch = args
                .switch
                .clone()
                .unwrap_or_else(|| "https://thejunderground.com".to_string());
            let url = remote_agent::session::session_url(&switch, &token)?;
            let found = remote_agent::session::fetch_session(&url, args.session_insecure, 30)?;
            let full = room_ws_url(&switch, Some(&found.handle), Some(&found.room))?;
            eprintln!("remote-agent: session {} -> {}", found.handle, full);
            session_room = Some(full);
            session_pass = Some(found.pass);
        }
    }

    let room_mode = args.room.is_some() || args.pass.is_some() || session_room.is_some();
    if room_mode && args.serve {
        return Err("choose --serve or a room, not both".to_string());
    }
    // A live `--serve` picture is Windows-only. Refuse before dialing so a
    // Linux run is deterministic; `--jpeg` still gives the static fallback.
    // A room is left to connect: its signaling-only test never starts capture,
    // and a real welcome fails at `capture::start` with the same explanation.
    live_capture_gate(args.serve, args.jpeg.is_some())?;
    if room_mode {
        warn_if_agent_rule_missing();
        let base = args
            .room
            .or(args.url)
            .or(session_room)
            .ok_or("a room session needs --room <wss-url> or --url <wss-url>")?;
        let grant = args
            .pass
            .or(args.grant)
            .or(session_pass)
            .ok_or("a room session needs --pass <ticket>")?;
        let url = room_ws_url(&base, args.handle.as_deref(), args.room_name.as_deref())?;
        require_tls_for_remote(&url)?;
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|error| format!("tokio runtime: {error}"))?;
        return runtime.block_on(room::run(
            url,
            grant,
            args.jpeg,
            &args.stun,
            &remote_agent::webrtc::TurnOptions {
                insecure: args.turn_insecure,
                roots: Vec::new(),
            },
            consent_mode,
        ));
    }

    if !args.serve {
        print!("{}", usage());
        return Err("no mode given: use --check, --serve or --room".to_string());
    }

    let url = args.url.ok_or("--serve needs --url <ws-url>")?;
    let grant = args.grant.ok_or("--serve needs --grant <token>")?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| format!("tokio runtime: {error}"))?;
    runtime.block_on(serve(url, grant, args.jpeg, consent_mode))
}

/// The agent dials out, but its ICE socket receives the viewer's packets, so a
/// Windows host needs an inbound allowance for this program. The rule is an
/// administrator step; the agent runs unprivileged and cannot add it, and the
/// blocked packets fail silently. Say so once when it is missing instead of
/// leaving the person with a viewer that never connects.
#[cfg(windows)]
fn warn_if_agent_rule_missing() {
    let present = std::process::Command::new("netsh")
        .args([
            "advfirewall",
            "firewall",
            "show",
            "rule",
            "name=JawnOS Remote Agent",
        ])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false);
    if present {
        return;
    }
    let exe = std::env::current_exe()
        .map(|path| path.display().to_string())
        .unwrap_or_else(|_| "remote-agent.exe".to_string());
    eprintln!(
        "remote-agent: no inbound 'JawnOS Remote Agent' firewall rule. If the viewer cannot connect, \
         add it once from an elevated prompt:\n  netsh advfirewall firewall add rule name=\"JawnOS Remote Agent\" \
         dir=in action=allow program=\"{exe}\" enable=yes profile=any protocol=udp"
    );
}

#[cfg(not(windows))]
fn warn_if_agent_rule_missing() {}

/// Live capture is Windows-only; a non-Windows `--serve` without a static
/// picture says so before dialing.
fn live_capture_gate(serve: bool, have_jpeg: bool) -> Result<(), String> {
    if serve && !cfg!(windows) && !have_jpeg {
        return Err("live screen capture needs a Windows host; \
                    pass --jpeg <path> for a static picture"
            .to_string());
    }
    Ok(())
}

fn usage() -> &'static str {
    "usage:\n\
     \x20 remote-agent --check\n\
     \x20 remote-agent --serve --url <wss://…> --grant <token> [--jpeg <path>] [--consent prompt|none]\n\
     \x20 remote-agent --room <wss://…|…/v1/rooms/<h>/<r>/ws> --pass <ticket>\n\
     \x20   [--handle <h> --room-name <r>] [--jpeg <path>] [--stun <host:port>]...\n\
     \x20   [--turn-insecure] [--consent prompt|none]\n\
     \x20 remote-agent --session <token> [--switch <https://…>] [--session-insecure]\n\
     \x20   (or run JawnOS-Remote-Agent-<token>.exe; the token comes from the filename)\n\
     consent: prompt (default on Windows) asks the local person before joining;\n\
     \x20        none is headless for tests and automation.\n"
}

// ------------------------------------------------------------------- --check

fn run_check() -> Result<(), String> {
    let hello = hello_for("check-agent", 1920, 1080);
    let hello_json =
        serde_json::to_string(&hello).map_err(|error| format!("hello JSON: {error}"))?;
    println!("hello {hello_json}");
    println!("header {}", frame_header_hex(12.5, 2));

    let events = parse_batch(CHECK_BATCH).map_err(|error| format!("sample batch: {error}"))?;
    let normalized =
        serde_json::to_string(&events).map_err(|error| format!("batch JSON: {error}"))?;
    println!("input {} events ok {normalized}", events.len());
    Ok(())
}

fn hello_for(name: &str, w: u32, h: u32) -> Hello {
    Hello::new(
        AgentInfo {
            id: agent_id(name),
            name: name.to_string(),
            os: "windows".to_string(),
            arch: std::env::consts::ARCH.to_string(),
        },
        Screen::new(w, h),
        15,
    )
}

/// The hello this host can service: on Windows that includes the text
/// clipboard; the non-Windows harness omits it (it has no clipboard).
fn hello_for_platform(name: &str, w: u32, h: u32) -> Hello {
    Hello::platform(
        AgentInfo {
            id: agent_id(name),
            name: name.to_string(),
            os: "windows".to_string(),
            arch: std::env::consts::ARCH.to_string(),
        },
        Screen::new(w, h),
        15,
    )
}

/// A stable-looking agent id without storing state: the same machine name maps
/// to the same id. The viewer treats it as opaque; it is not a secret.
fn agent_id(seed: &str) -> String {
    let mut hasher = DefaultHasher::new();
    seed.hash(&mut hasher);
    format!("{:016x}", hasher.finish())
}

fn machine_name() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "jawnos-agent".to_string())
}

#[cfg(windows)]
fn screen_size() -> (u32, u32) {
    remote_agent::windows::screen_size()
}

#[cfg(not(windows))]
fn screen_size() -> (u32, u32) {
    (1920, 1080)
}

// ------------------------------------------------------------------- --serve

async fn serve(
    url: String,
    grant: String,
    jpeg: Option<PathBuf>,
    consent_mode: ConsentMode,
) -> Result<(), String> {
    #[cfg(windows)]
    remote_agent::windows::make_dpi_aware();
    require_tls_for_remote(&url)?;
    let target = with_grant(&url, &grant);

    // §7: ask before dialing, so a Deny never opens a socket. The direct path
    // has no switch room, so the name is the viewer's host.
    let viewer_name = consent::serve_name(&url);
    if !LocalSession::ask(consent_mode, &viewer_name)? {
        eprintln!("remote-agent: the local person declined the session; nothing was shared");
        return Ok(());
    }

    let name = machine_name();
    let (width, height) = screen_size();
    let hello = hello_for_platform(&name, width, height);
    let hello_json =
        serde_json::to_string(&hello).map_err(|error| format!("hello JSON: {error}"))?;

    let started = Instant::now();
    let (mut socket, _response) = tokio_tungstenite::connect_async(target.as_str())
        .await
        .map_err(|error| format!("connect {url}: {error}"))?;

    socket
        .send(Message::Text(hello_json.into()))
        .await
        .map_err(|error| format!("send hello: {error}"))?;

    let welcome = wait_welcome(&mut socket).await?;

    // The visible indicator and local Stop, up for the whole session.
    let mut local = LocalSession::indicator(consent_mode, &viewer_name)?;
    local.set_connected(true);

    eprintln!(
        "remote-agent: session {} — {}x{}, hello fps {}, viewer quality {}",
        welcome.session, width, height, hello.fps, welcome.quality
    );

    let mut injector = Injector::new();
    let mut clipboard = clipboard::platform();
    let mut local_input = local_input::LocalInput::new(local_input::platform());
    let seq = 1u32;
    let has_jpeg = jpeg.is_some();

    if let Some(path) = jpeg {
        let bytes = std::fs::read(&path).map_err(|error| format!("{}: {error}", path.display()))?;
        if bytes.len() > MAX_PICTURE_BYTES {
            return Err(format!(
                "{} is {} bytes; the picture cap is {MAX_PICTURE_BYTES}",
                path.display(),
                bytes.len()
            ));
        }
        if !looks_like_jpeg(&bytes) {
            return Err(format!("{} does not start with FF D8 FF", path.display()));
        }
        let media = started.elapsed().as_secs_f64();
        socket
            .send(Message::binary(build_frame(media, seq, &bytes)))
            .await
            .map_err(|error| format!("send picture: {error}"))?;
        eprintln!(
            "remote-agent: picture seq={seq} media={media:.3}s {} bytes (magic {FRAME_MAGIC:#010x})",
            bytes.len()
        );
    }

    // A live session: start capture once the viewer's welcome names the rate
    // and quality. `--jpeg` keeps its one-shot behaviour and starts nothing.
    let mut capture = if has_jpeg {
        None
    } else {
        let config = CaptureConfig::new(welcome.fps, welcome.quality);
        let handle =
            capture::start(config).map_err(|error| format!("live capture unavailable: {error}"))?;
        eprintln!(
            "remote-agent: live capture on the primary monitor at up to {} fps, JPEG quality {}",
            config.fps, config.quality
        );
        Some(handle)
    };
    let mut pacer = capture
        .as_ref()
        .map(|_| Pacer::new(welcome.fps, welcome.quality, Instant::now()));
    let mut last_viewer = Instant::now();
    let mut next_stats = Instant::now() + STATS_INTERVAL;

    let stop_reason = loop {
        let now = Instant::now();
        let idle_remaining =
            IDLE_TIMEOUT.saturating_sub(now.saturating_duration_since(last_viewer));
        if idle_remaining.is_zero() {
            break "no traffic for 30 s";
        }
        let stats_wait = next_stats.saturating_duration_since(now);
        let incoming = match capture.as_mut() {
            Some(handle) => tokio::select! {
                ws = tokio::time::timeout(idle_remaining, socket.next()) => ServeInput::Ws(ws),
                frame = remote_agent::capture::newest_frame(handle.frames()) => ServeInput::Frame(frame),
                _ = tokio::time::sleep(stats_wait) => ServeInput::Stats,
                _ = local.wait_stop() => ServeInput::LocalStop,
            },
            None => tokio::select! {
                ws = tokio::time::timeout(idle_remaining, socket.next()) => ServeInput::Ws(ws),
                _ = local.wait_stop() => ServeInput::LocalStop,
            },
        };

        match incoming {
            ServeInput::LocalStop => {
                let _ = send_json(&mut socket, json!({"type": "stop"})).await;
                break LOCAL_STOP_REASON;
            }
            ServeInput::Ws(Err(_)) => break "no traffic for 30 s",
            ServeInput::Ws(Ok(None)) => break "connection closed",
            ServeInput::Ws(Ok(Some(Err(error)))) => return Err(format!("read: {error}")),
            ServeInput::Ws(Ok(Some(Ok(message)))) => {
                last_viewer = Instant::now();
                match message {
                    Message::Text(text) => {
                        let value: Value = match serde_json::from_str(&text) {
                            Ok(value) => value,
                            Err(_) => continue,
                        };
                        match value["type"].as_str().unwrap_or("") {
                            "input" => {
                                let yield_local =
                                    local_input.should_yield(Instant::now(), YIELD_THRESHOLD);
                                handle_input(
                                    &text,
                                    &mut socket,
                                    &mut injector,
                                    clipboard.as_mut(),
                                    yield_local,
                                )
                                .await?
                            }
                            "ping" => {
                                let at = value.get("at").cloned().unwrap_or(Value::Null);
                                send_json(&mut socket, json!({"type": "pong", "at": at})).await?;
                            }
                            "ack" => {
                                if let (Some(pacer), Some(seq)) =
                                    (pacer.as_mut(), value["seq"].as_u64())
                                {
                                    pacer.ack(seq as u32, Instant::now());
                                }
                            }
                            "pause" => {
                                if let Some(handle) = capture.as_ref() {
                                    handle.set_paused(true);
                                }
                                if let Some(pacer) = pacer.as_mut() {
                                    pacer.pause();
                                }
                            }
                            "resume" => {
                                if let Some(handle) = capture.as_mut() {
                                    handle.set_paused(false);
                                    // Frames captured before the resume are stale.
                                    handle.drain();
                                }
                                if let Some(pacer) = pacer.as_mut() {
                                    pacer.resume(Instant::now());
                                }
                            }
                            "stop" => {
                                let _ = send_json(&mut socket, json!({"type": "stop"})).await;
                                break "stop from viewer";
                            }
                            "error" => {
                                let message = value
                                    .get("message")
                                    .and_then(|message| message.as_str())
                                    .unwrap_or("viewer error");
                                return Err(format!("viewer: {message}"));
                            }
                            _ => {}
                        }
                    }
                    Message::Ping(payload) => {
                        socket
                            .send(Message::Pong(payload))
                            .await
                            .map_err(|error| format!("pong: {error}"))?;
                    }
                    Message::Close(_) => break "viewer closed",
                    _ => {}
                }
            }
            ServeInput::Frame(frame) => {
                let Some(frame) = frame else {
                    eprintln!("remote-agent: capture stopped; the session keeps applying input");
                    capture = None;
                    pacer = None;
                    continue;
                };
                let Some(pacer) = pacer.as_mut() else {
                    continue;
                };
                let now = Instant::now();
                match pacer.next_frame(&frame, now) {
                    Decision::Skip(_) => {}
                    Decision::Send { seq, geometry } => {
                        if let Some(geometry) = geometry {
                            let screen = Screen::new(geometry.width, geometry.height);
                            send_json(&mut socket, json!({"type": "geometry", "screen": screen}))
                                .await?;
                        }
                        let media = started.elapsed().as_secs_f64();
                        socket
                            .send(Message::binary(build_frame(media, seq, &frame.jpeg)))
                            .await
                            .map_err(|error| format!("send picture: {error}"))?;
                    }
                }
            }
            ServeInput::Stats => {
                let Some(pacer) = pacer.as_mut() else {
                    continue;
                };
                let queue = capture.as_ref().map_or(0, |handle| handle.queue_len());
                let stats = pacer.take_stats(Instant::now(), queue);
                send_json(&mut socket, stats.to_json()).await?;
                next_stats = Instant::now() + STATS_INTERVAL;
            }
        }
    };

    injector.release();
    // Dropping the capture handle stops WGC and joins the encoder.
    drop(capture.take());
    local.close();
    eprintln!("remote-agent: {stop_reason}");
    let _ = socket
        .send(Message::Close(Some(CloseFrame {
            code: CloseCode::Normal,
            reason: "stop".into(),
        })))
        .await;
    Ok(())
}

async fn wait_welcome(socket: &mut Socket) -> Result<Welcome, String> {
    let welcome = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            match socket.next().await {
                Some(Ok(Message::Text(text))) => {
                    let value: Value = serde_json::from_str(&text)
                        .map_err(|error| format!("handshake JSON: {error}"))?;
                    match value["type"].as_str().unwrap_or("") {
                        "welcome" => {
                            return serde_json::from_value::<Welcome>(value)
                                .map_err(|error| format!("welcome: {error}"));
                        }
                        "error" => {
                            return Err(format!("viewer refused the session: {text}"));
                        }
                        _ => continue,
                    }
                }
                Some(Ok(Message::Ping(payload))) => {
                    socket
                        .send(Message::Pong(payload))
                        .await
                        .map_err(|error| format!("pong: {error}"))?;
                }
                Some(Ok(Message::Close(_))) => {
                    return Err("viewer closed before welcome".to_string());
                }
                Some(Ok(_)) => continue,
                Some(Err(error)) => return Err(format!("handshake read: {error}")),
                None => return Err("connection closed before welcome".to_string()),
            }
        }
    })
    .await
    .map_err(|_| "no welcome within 10 s".to_string())??;
    Ok(welcome)
}

async fn handle_input(
    text: &str,
    socket: &mut Socket,
    injector: &mut Injector,
    clipboard: &mut dyn ClipboardBackend,
    yield_local: bool,
) -> Result<(), String> {
    let mut sleeper = ThreadSleeper;
    for response in clipboard::dispatch_batch(text, clipboard, &mut sleeper, injector, yield_local)
    {
        send_json(socket, response).await?;
    }
    Ok(())
}

async fn send_json(socket: &mut Socket, value: Value) -> Result<(), String> {
    socket
        .send(Message::Text(value.to_string().into()))
        .await
        .map_err(|error| format!("send: {error}"))
}

// ---------------------------------------------------------------------- args

#[derive(Default)]
struct Args {
    check: bool,
    serve: bool,
    help: bool,
    url: Option<String>,
    grant: Option<String>,
    jpeg: Option<PathBuf>,
    /// A switch room: an origin plus --handle/--room-name, or a complete
    /// `/v1/rooms/<h>/<r>/ws` URL. `--pass` is the bearer room pass.
    room: Option<String>,
    pass: Option<String>,
    handle: Option<String>,
    room_name: Option<String>,
    /// A switch session token, or the token in the exe's own filename, that
    /// names a room and one-use pass the switch holds for a spent code.
    session: Option<String>,
    /// The switch origin for a session fetch (`https://thejunderground.com`).
    switch: Option<String>,
    /// Accept the switch's certificate without checking it (tests only).
    session_insecure: bool,
    /// `prompt` (the Windows default) asks before joining; `none` is headless.
    consent: Option<String>,
    /// Repeatable `--stun <host:port>` for the WebRTC ICE gatherer.
    stun: Vec<String>,
    /// Accept any TURN TLS certificate. A lab switch with a self-signed cert
    /// needs it; a public CA does not.
    turn_insecure: bool,
}

impl Args {
    fn parse(mut argv: impl Iterator<Item = String>) -> Result<Self, String> {
        let mut args = Self::default();
        while let Some(arg) = argv.next() {
            match arg.as_str() {
                "--check" => args.check = true,
                "--serve" => args.serve = true,
                "-h" | "--help" => args.help = true,
                "--url" => {
                    args.url = Some(argv.next().ok_or("--url needs a value")?);
                }
                "--grant" => {
                    args.grant = Some(argv.next().ok_or("--grant needs a value")?);
                }
                "--jpeg" => {
                    args.jpeg = Some(PathBuf::from(argv.next().ok_or("--jpeg needs a value")?));
                }
                "--room" => {
                    args.room = Some(argv.next().ok_or("--room needs a value")?);
                }
                "--pass" => {
                    args.pass = Some(argv.next().ok_or("--pass needs a value")?);
                }
                "--handle" => {
                    args.handle = Some(argv.next().ok_or("--handle needs a value")?);
                }
                "--room-name" => {
                    args.room_name = Some(argv.next().ok_or("--room-name needs a value")?);
                }
                "--session" => {
                    args.session = Some(argv.next().ok_or("--session needs a value")?);
                }
                "--switch" => {
                    args.switch = Some(argv.next().ok_or("--switch needs a value")?);
                }
                "--session-insecure" => args.session_insecure = true,
                "--consent" => {
                    args.consent = Some(argv.next().ok_or("--consent needs a value")?);
                }
                "--headless" => args.consent = Some("none".to_string()),
                "--stun" => {
                    args.stun.push(argv.next().ok_or("--stun needs a value")?);
                }
                "--turn-insecure" => args.turn_insecure = true,
                other if other.starts_with("--url=") => {
                    args.url = Some(other["--url=".len()..].to_string());
                }
                other if other.starts_with("--grant=") => {
                    args.grant = Some(other["--grant=".len()..].to_string());
                }
                other if other.starts_with("--jpeg=") => {
                    args.jpeg = Some(PathBuf::from(&other["--jpeg=".len()..]));
                }
                other if other.starts_with("--room-name=") => {
                    args.room_name = Some(other["--room-name=".len()..].to_string());
                }
                other if other.starts_with("--session=") => {
                    args.session = Some(other["--session=".len()..].to_string());
                }
                other if other.starts_with("--switch=") => {
                    args.switch = Some(other["--switch=".len()..].to_string());
                }
                other if other.starts_with("--consent=") => {
                    args.consent = Some(other["--consent=".len()..].to_string());
                }
                other if other.starts_with("--room=") => {
                    args.room = Some(other["--room=".len()..].to_string());
                }
                other if other.starts_with("--pass=") => {
                    args.pass = Some(other["--pass=".len()..].to_string());
                }
                other if other.starts_with("--handle=") => {
                    args.handle = Some(other["--handle=".len()..].to_string());
                }
                other if other.starts_with("--stun=") => {
                    args.stun.push(other["--stun=".len()..].to_string());
                }
                other => return Err(format!("unknown argument {other}")),
            }
        }
        Ok(args)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grant_is_appended_and_encoded() {
        assert_eq!(
            with_grant("wss://house/agent", "a b&c"),
            "wss://house/agent?grant=a%20b%26c"
        );
        assert_eq!(
            with_grant("wss://house/agent?x=1", "abc"),
            "wss://house/agent?x=1&grant=abc"
        );
    }

    #[test]
    fn plaintext_is_loopback_only() {
        assert!(require_tls_for_remote("ws://127.0.0.1:3000/agent").is_ok());
        assert!(require_tls_for_remote("ws://localhost:3000/agent").is_ok());
        assert!(require_tls_for_remote("ws://[::1]:3000/agent").is_ok());
        assert!(require_tls_for_remote("ws://house.example/agent").is_err());
        assert!(require_tls_for_remote("wss://house.example/agent").is_ok());
        assert!(require_tls_for_remote("https://house.example/agent").is_err());
    }

    #[test]
    fn agent_id_is_stable_and_opaque() {
        assert_eq!(agent_id("Dorinda-PC"), agent_id("Dorinda-PC"));
        assert_ne!(agent_id("Dorinda-PC"), agent_id("other"));
        assert_eq!(agent_id("Dorinda-PC").len(), 16);
    }

    #[test]
    fn serve_without_a_jpeg_is_refused_off_windows() {
        // `--jpeg` is the static fallback on every host; live capture is not.
        assert_eq!(live_capture_gate(true, false).is_err(), !cfg!(windows));
        assert!(live_capture_gate(true, true).is_ok());
        assert!(live_capture_gate(false, false).is_ok());
    }
}
