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
use remote_agent::media::{self, Media, MediaOut};
use remote_agent::protocol::{
    AgentInfo, FRAME_MAGIC, Hello, MAX_PICTURE_BYTES, Screen, Welcome, build_frame,
    frame_header_hex, looks_like_jpeg, parse_batch,
};
use remote_agent::room;
use remote_agent::selftest::{self, CHECK_BATCH, DEFAULT_FRAMES};
use remote_agent::stream::{Decision, Pacer, STATS_INTERVAL};
use remote_agent::transport::{require_tls_for_remote, room_ws_url, with_grant};
use remote_agent::turn;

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
    /// An audio or webcam chunk is ready to send.
    Media,
    /// The customer pressed Stop on this machine.
    LocalStop,
}

const IDLE_TIMEOUT: Duration = Duration::from_secs(30);

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err(message) => {
            eprintln!("remote-agent: {message}");
            ExitCode::from(2)
        }
    }
}

fn run() -> Result<ExitCode, String> {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let args = Args::parse(argv.clone().into_iter())?;
    if args.usage {
        print!("{}", usage());
        return Ok(ExitCode::SUCCESS);
    }
    // Customer-initiated help: `--help` explicitly, or a Start-menu launch of a
    // plain untokened exe on Windows. The per-token website build keeps its
    // filename, so running it with no arguments still asks the switch for its
    // session below.
    let help_mode = args.help
        || (cfg!(windows) && argv.is_empty() && remote_agent::session::token_from_exe().is_none());
    if help_mode {
        return run_help(args);
    }
    // §9/§10.4 conformance: pure checks on every host, plus capture timing on
    // Windows. Runs before consent so CI never needs a desktop.
    if args.selftest {
        let frames = args.frames.unwrap_or(DEFAULT_FRAMES);
        if frames == 0 {
            return Err("--frames must be at least 1".to_string());
        }
        return run_selftest(frames, args.json);
    }
    // Consent is a customer-side promise: ask on a Windows desktop unless the
    // caller opted out for tests or automation. The flag is validated even for
    // `--check` so a typo is named rather than ignored; a desktop is only
    // required once a session actually runs.
    let consent_mode = ConsentMode::from_arg(args.consent.as_deref())?;
    if args.check {
        run_check()?;
        return Ok(ExitCode::SUCCESS);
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
        let turn = turn_options(&args);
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
        // `--turn-insecure` wins: a pin against a certificate the agent is
        // told not to check is meaningless, so say once that it is ignored.
        // Never print the pin or the credential.
        runtime.block_on(room::run(
            url,
            grant,
            args.jpeg,
            &args.stun,
            &turn,
            consent_mode,
            None,
        ))?;
        return Ok(ExitCode::SUCCESS);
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
    runtime.block_on(serve(url, grant, args.jpeg, consent_mode))?;
    Ok(ExitCode::SUCCESS)
}

/// The customer-initiated help flow: mint one code at the public switch, show
/// it, join the waiting room, and hold capture and input until the customer
/// answers **Allow remote control**. Nothing here prints the code, the pass or
/// the granted URL.
fn run_help(args: Args) -> Result<ExitCode, String> {
    if !cfg!(windows) {
        return Err("the help window needs a Windows desktop".to_string());
    }
    let switch = args
        .switch
        .clone()
        .unwrap_or_else(|| remote_agent::help::DEFAULT_SWITCH.to_string());
    let url = remote_agent::help::mint_url(&switch)?;
    let mint = remote_agent::help::fetch_help_mint(&url, args.session_insecure, 30)?;
    eprintln!("remote-agent: help code minted; waiting for the House");

    let room_name = mint.room_name().map(str::to_string);
    // The switch's URL is authoritative: it already carries the agent grant
    // and any room query it needs. Only a bare origin is rebuilt.
    let room_url = if mint.agent_ws.contains("/v1/rooms/") {
        mint.agent_ws.clone()
    } else {
        room_ws_url(&mint.agent_ws, mint.handle.as_deref(), room_name.as_deref())?
    };
    require_tls_for_remote(&room_url)?;
    warn_if_agent_rule_missing();

    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| format!("tokio runtime: {error}"))?;
    let turn = turn_options(&args);
    runtime.block_on(room::run(
        room_url,
        mint.agent_pass,
        args.jpeg,
        &args.stun,
        &turn,
        ConsentMode::None,
        Some(room::HelpSession {
            code: mint.code,
            expires: mint.expires,
        }),
    ))?;
    Ok(ExitCode::SUCCESS)
}

/// The TURN options both room paths use. `--turn-insecure` wins over a pin and
/// says so once; a credential or the pin is never printed.
fn turn_options(args: &Args) -> remote_agent::webrtc::TurnOptions {
    let turn_pin = if args.turn_insecure {
        if args.turn_pin.is_some() {
            eprintln!("remote-agent: --turn-insecure given; ignoring --turn-pin");
        }
        None
    } else {
        args.turn_pin
    };
    remote_agent::webrtc::TurnOptions {
        insecure: args.turn_insecure,
        roots: Vec::new(),
        tls_pin: turn_pin,
    }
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
     \x20 remote-agent --help\n\
     \x20   (customer remote help: mint a one-use code and wait for a House; the\n\
     \x20    installed app opens this from the Start menu, or with no arguments)\n\
     \x20 remote-agent --usage\n\
     \x20 remote-agent --check\n\
     \x20 remote-agent --selftest [--frames N] [--json]\n\
     \x20 remote-agent --serve --url <wss://…> --grant <token> [--jpeg <path>] [--consent prompt|none]\n\
     \x20 remote-agent --room <wss://…|…/v1/rooms/<h>/<r>/ws> --pass <ticket>\n\
     \x20   [--handle <h> --room-name <r>] [--jpeg <path>] [--stun <host:port>]...\n\
     \x20   [--turn-insecure | --turn-pin <sha256>] [--consent prompt|none]\n\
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

// ---------------------------------------------------------------- --selftest

/// What the Windows capture half measured. Off Windows this stays `ran: false`
/// and the pure checks still decide the exit code.
#[derive(Debug, Default)]
struct CaptureReport {
    ran: bool,
    ok: bool,
    frames: u32,
    requested: u32,
    /// Average pickup latency in milliseconds.
    capture_ms: f64,
    /// Average JPEG encode time in milliseconds, from `CapturedFrame`.
    encode_ms: f64,
    per_frame: Vec<(f64, f64)>,
    detail: Option<String>,
}

/// The executable half of §9/§10.4: pure checks on every host, capture timing
/// on Windows. Exits 1 when a conformance check fails, 0 otherwise.
fn run_selftest(frames: u32, json: bool) -> Result<ExitCode, String> {
    let mut checks = selftest::pure_checks();
    let (capture_check, capture) = capture_report(frames);
    if let Some(check) = capture_check {
        checks.push(check);
    }

    let passed = checks.iter().filter(|check| check.ok).count();
    let all_ok = passed == checks.len();

    if json {
        for check in checks.iter().filter(|check| !check.ok) {
            eprintln!(
                "remote-agent: selftest {} failed: {}",
                check.name,
                check.detail.as_deref().unwrap_or("failed")
            );
        }
        let checks_json: Vec<Value> = checks
            .iter()
            .map(|check| {
                json!({
                    "name": check.name,
                    "ok": check.ok,
                    "vector": check.vector,
                    "detail": check.detail,
                })
            })
            .collect();
        let per_frame: Vec<Value> = capture
            .per_frame
            .iter()
            .map(
                |(capture_ms, encode_ms)| json!({"capture_ms": capture_ms, "encode_ms": encode_ms}),
            )
            .collect();
        let report = json!({
            "ok": all_ok,
            "checks": checks_json,
            "passed": passed,
            "total": checks.len(),
            "frames": frames,
            "vectors": {
                "frame_header": selftest::FRAME_HEADER_VECTOR,
                "frame_header_actual": checks
                    .iter()
                    .find(|check| check.name == "frame-header")
                    .and_then(|check| check.vector.clone()),
                "input_batch_events": selftest::INPUT_BATCH_EVENTS,
                "chunk_json_header": selftest::CHUNK_JSON_HEADER,
                "chunk_json_actual": checks
                    .iter()
                    .find(|check| check.name == "chunk-json")
                    .and_then(|check| check.vector.clone()),
                "chunk_picture_header": selftest::CHUNK_PICTURE_HEADER,
                "chunk_picture_actual": checks
                    .iter()
                    .find(|check| check.name == "chunk-picture")
                    .and_then(|check| check.vector.clone()),
            },
            "capture": {
                "ran": capture.ran,
                "ok": capture.ok,
                "frames": capture.frames,
                "requested": capture.requested,
                "capture_ms": capture.capture_ms,
                "encode_ms": capture.encode_ms,
                "per_frame": per_frame,
                "detail": capture.detail,
            },
        });
        println!(
            "{}",
            serde_json::to_string(&report).map_err(|error| format!("selftest JSON: {error}"))?
        );
        return Ok(if all_ok {
            ExitCode::SUCCESS
        } else {
            ExitCode::from(1)
        });
    }

    for check in &checks {
        if check.ok {
            println!("ok {}", check.name);
            if let Some(vector) = &check.vector {
                println!("{} {vector}", check.name);
            }
        } else {
            eprintln!(
                "remote-agent: selftest {} failed: {}",
                check.name,
                check.detail.as_deref().unwrap_or("failed")
            );
        }
    }

    if !capture.ran {
        println!("capture skipped: needs a Windows host");
    } else {
        for (index, (capture_ms, encode_ms)) in capture.per_frame.iter().enumerate() {
            println!("capture frame {index} capture_ms={capture_ms:.3} encode_ms={encode_ms:.3}");
        }
        println!(
            "capture frames={} capture_ms={:.3} encode_ms={:.3}",
            capture.frames, capture.capture_ms, capture.encode_ms
        );
    }

    if all_ok {
        println!("selftest: {} checks ok", checks.len());
        Ok(ExitCode::SUCCESS)
    } else {
        eprintln!("selftest: {passed} of {} checks ok", checks.len());
        Ok(ExitCode::from(1))
    }
}

/// Off Windows the capture half is skipped, not failed: the pure checks are the
/// meaningful part in CI.
#[cfg(not(windows))]
fn capture_report(frames: u32) -> (Option<selftest::CheckResult>, CaptureReport) {
    (
        None,
        CaptureReport {
            ran: false,
            ok: true,
            requested: frames,
            ..Default::default()
        },
    )
}

/// Windows: capture `frames` pictures at 15 fps / quality 75 and time the
/// pickup and the JPEG encode. No picture bytes are printed.
#[cfg(windows)]
fn capture_report(frames: u32) -> (Option<selftest::CheckResult>, CaptureReport) {
    let mut report = CaptureReport {
        ran: true,
        requested: frames,
        ..Default::default()
    };
    let fail = |report: CaptureReport, detail: String| {
        let check = selftest::CheckResult {
            name: "capture",
            ok: false,
            vector: None,
            detail: Some(detail.clone()),
        };
        (
            Some(check),
            CaptureReport {
                detail: Some(detail),
                ok: false,
                ..report
            },
        )
    };

    let handle = match capture::start(CaptureConfig::new(15, 75)) {
        Ok(handle) => handle,
        Err(error) => return fail(report, error),
    };
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => return fail(report, format!("tokio runtime: {error}")),
    };

    let (captured, per_frame) = runtime.block_on(async move {
        let mut handle = handle;
        let receiver = handle.frames();
        let mut per_frame = Vec::with_capacity(frames as usize);
        while per_frame.len() < frames as usize {
            let started = Instant::now();
            match tokio::time::timeout(Duration::from_secs(5), capture::newest_frame(receiver))
                .await
            {
                Ok(Some(frame)) => {
                    let capture_ms = started.elapsed().as_secs_f64() * 1000.0;
                    per_frame.push((capture_ms, frame.encode_ms));
                }
                Ok(None) => break,
                Err(_) => break,
            }
        }
        (per_frame.len() as u32, per_frame)
    });

    report.frames = captured;
    report.per_frame = per_frame;
    if captured > 0 {
        let count = captured as f64;
        report.capture_ms = report.per_frame.iter().map(|(ms, _)| ms).sum::<f64>() / count;
        report.encode_ms = report.per_frame.iter().map(|(_, ms)| ms).sum::<f64>() / count;
    }
    report.ok = captured == frames;
    if !report.ok {
        report.detail = Some(format!("captured {captured} of {frames} frames"));
    }
    let check = selftest::CheckResult {
        name: "capture",
        ok: report.ok,
        vector: None,
        detail: report.detail.clone(),
    };
    (Some(check), report)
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
    let mut hello = Hello::platform(
        AgentInfo {
            id: agent_id(name),
            name: name.to_string(),
            os: "windows".to_string(),
            arch: std::env::consts::ARCH.to_string(),
        },
        Screen::new(w, h),
        15,
    );
    if remote_agent::media::audio_available() {
        hello.add_cap("audio");
    }
    if remote_agent::media::camera_available() {
        hello.add_cap("camera");
    }
    hello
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
    let mut local = LocalSession::indicator(consent_mode, &viewer_name, welcome.brand.clone())?;
    local.set_connected(true);

    eprintln!(
        "remote-agent: session {} — {}x{}, hello fps {}, viewer quality {}",
        welcome.session, width, height, hello.fps, welcome.quality
    );

    let mut injector = Injector::new();
    let mut clipboard = clipboard::platform();
    let mut local_input = local_input::LocalInput::new(local_input::platform());
    let mut media = Media::new();
    let viewer_audio = welcome.audio;
    let viewer_camera = welcome.camera;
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
    let media_tick = Duration::from_millis(20);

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
                _ = tokio::time::sleep(media_tick), if media.active() => ServeInput::Media,
                _ = local.wait_stop() => ServeInput::LocalStop,
            },
            None => tokio::select! {
                ws = tokio::time::timeout(idle_remaining, socket.next()) => ServeInput::Ws(ws),
                _ = tokio::time::sleep(media_tick), if media.active() => ServeInput::Media,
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
                                .await?;
                                if !yield_local {
                                    local_input.note_injection();
                                }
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
                            "audio" | "camera" => {
                                for response in
                                    media.command(&value, true, viewer_audio, viewer_camera)
                                {
                                    if let MediaOut::Json(response) = response {
                                        send_json(&mut socket, response).await?;
                                    }
                                }
                                if !media.wants_preview() {
                                    local.clear_camera_frame();
                                }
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
                    Message::Binary(bytes) => {
                        // The viewer's camera rides the same socket in a local
                        // test; the customer's panel previews it.
                        if media.wants_preview() {
                            if let Some((rgba, w, h)) = media::camera_preview(&bytes) {
                                local.set_camera_frame(&rgba, w, h);
                            }
                        }
                    }
                    Message::Close(_) => break "viewer closed",
                    _ => {}
                }
            }
            ServeInput::Media => {
                for response in media.tick() {
                    match response {
                        MediaOut::Json(value) => send_json(&mut socket, value).await?,
                        MediaOut::Camera(frame) => socket
                            .send(Message::binary(frame))
                            .await
                            .map_err(|error| format!("send camera: {error}"))?,
                    }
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
    media.stop();
    local.clear_camera_frame();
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
    /// Customer-initiated remote help (`--help`, or a no-argument Windows launch).
    help: bool,
    /// Print this program's usage (`--usage`, `-h`).
    usage: bool,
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
    /// SHA-256 of the TURN server's leaf certificate DER (§10.1 pinning).
    turn_pin: Option<[u8; 32]>,
    /// `--selftest`: the pure §9/§10.4 checks, plus capture timing on Windows.
    selftest: bool,
    /// How many frames the capture half pulls; `0` is refused.
    frames: Option<u32>,
    /// Print the selftest report as one JSON object.
    json: bool,
}

impl Args {
    fn parse(mut argv: impl Iterator<Item = String>) -> Result<Self, String> {
        let mut args = Self::default();
        while let Some(arg) = argv.next() {
            match arg.as_str() {
                "--check" => args.check = true,
                "--serve" => args.serve = true,
                "--help" => args.help = true,
                "-h" | "--usage" | "-?" => args.usage = true,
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
                "--selftest" => args.selftest = true,
                "--json" => args.json = true,
                "--frames" => {
                    let value = argv.next().ok_or("--frames needs a value")?;
                    args.frames = Some(
                        value
                            .parse::<u32>()
                            .map_err(|_| format!("--frames needs a number, got {value:?}"))?,
                    );
                }
                "--turn-pin" => {
                    let value = argv.next().ok_or("--turn-pin needs a value")?;
                    args.turn_pin = Some(
                        turn::parse_pin_hex(&value)
                            .map_err(|error| format!("--turn-pin: {error}"))?,
                    );
                }
                other if other.starts_with("--frames=") => {
                    let value = &other["--frames=".len()..];
                    args.frames = Some(
                        value
                            .parse::<u32>()
                            .map_err(|_| format!("--frames needs a number, got {value:?}"))?,
                    );
                }
                other if other.starts_with("--turn-pin=") => {
                    let value = &other["--turn-pin=".len()..];
                    args.turn_pin = Some(
                        turn::parse_pin_hex(value)
                            .map_err(|error| format!("--turn-pin: {error}"))?,
                    );
                }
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
