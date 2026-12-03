//! The switch-room transport.
//!
//! The VPS switch (`/opt/junderground`) is a rendezvous, never a viewer. Its
//! room socket (`GET /v1/rooms/<handle>/<room>/ws?grant=…`) accepts exactly six
//! signaling kinds — `offer`, `answer`, `ice`, `bye`, `video`, `broadcast` —
//! copies no other field, rejects every binary frame, and caps a frame at
//! 32 KiB (`lib/junderground/signaling.ex:72-160`,
//! `lib/junderground/signaling/socket.ex:42-113`). It therefore cannot carry the
//! desktop contract's `hello`/`input` JSON or its Motion JPEG binary frames.
//!
//! The production path is §10: the viewer broadcasts an `offer`, the agent
//! answers it with `str0m` (`crate::webrtc`), and the contract then rides the
//! peer-to-peer data channel. The agent never offers and ignores a second offer
//! while a session is live. If a room advertises the proposed `data` relay
//! (`TRANSPORT.md`), the older relay path still runs unchanged; a room with
//! neither is reported on stderr and the endpoint exits non-zero.
//!
//! Token and presence are deliberately not attempted. Both are house-signed
//! (`Junderground.Auth.verify/2`), and this endpoint has no house key; the
//! switch's room socket, however, verifies a `JG1` token without checking its
//! `kind` (`rooms.ex` `verify_grant_token/1`), so the pass itself is accepted as
//! the grant. See `TRANSPORT.md` for the exact evidence.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

use crate::capture::{self, CaptureConfig, CapturedFrame};
use crate::clipboard::{self, ClipboardBackend, ThreadSleeper};
use crate::consent::{self, ConsentMode, LOCAL_STOP_REASON, LocalSession};
use crate::help;
use crate::local_input::{self, YIELD_THRESHOLD};
use crate::media::{self, Media, MediaOut};
use crate::protocol::{
    AgentInfo, Brand, Hello, MAX_PICTURE_BYTES, Screen, build_frame, looks_like_jpeg,
};
use crate::stream::{Decision, Pacer, STATS_INTERVAL};
use crate::transport::{encode_hex, require_tls_for_remote, with_grant};
use crate::webrtc::{self, Command as WebRtcCommand, SessionEvent as WebRtcEvent};

#[cfg(windows)]
use crate::windows::Injector;

/// On a non-Windows host the injected plan is discarded: the wire and the
/// lifecycle still run, which is what the room test proves.
#[cfg(not(windows))]
struct Injector;

#[cfg(not(windows))]
impl Injector {
    fn new() -> Self {
        Self
    }

    fn apply(&mut self, _event: &crate::protocol::InputEvent) {}

    fn release(&mut self) {}
}

#[cfg(not(windows))]
impl crate::inject::InputSink for Injector {
    fn apply(&mut self, event: &crate::protocol::InputEvent) {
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

const HELLO_TIMEOUT: Duration = Duration::from_secs(10);
const WELCOME_TIMEOUT: Duration = Duration::from_secs(10);
/// A viewer can take a while to open its room socket on a real switch; the
/// production smoke saw ~25 s before the offer arrived. The viewer itself
/// abandons a channel that does not open within 15 s of its own offer, so this
/// wait only covers the socket and offer delay, not a stalled session.
const OFFER_TIMEOUT: Duration = Duration::from_secs(60);
/// The switch itself drops an idle socket at 120 s (`ws_idle_timeout`), so the
/// agent does not need a shorter one.
const IDLE_TIMEOUT: Duration = Duration::from_secs(120);
/// Once the data channel opens the room socket carries no JSON (signaling is
/// done), yet the switch still drops it after 120 s idle (`router.ex:618`, cited
/// in `TRANSPORT.md`). The agent therefore pings well inside that window; the
/// switch's `Pong` is ordinary traffic and refreshes `last_ws` without changing
/// the 120 s `IDLE_TIMEOUT` rule.
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(30);

/// The pre-`hello` notice a customer-initiated help session sends when its data
/// path opens. The House viewer shows *Waiting for the customer to allow…* on
/// it; Live and the desktop row still wait for the contract `hello`, which the
/// agent holds until Allow. An ordinary (token/invite) session never sends it.
pub const CONSENT_PENDING: &str = r#"{"type":"consent","state":"pending"}"#;

/// How long the select loop may wait before the next room ping. A deadline
/// already in the past yields zero, so the loop sends one ping and reschedules
/// rather than spinning.
fn keepalive_wait(deadline: Instant, now: Instant) -> Duration {
    deadline.saturating_duration_since(now)
}

/// The deadline for the ping after the one sent at `now`.
fn keepalive_deadline(now: Instant) -> Instant {
    now + KEEPALIVE_INTERVAL
}

struct RoomHello {
    jti: String,
    room: String,
    subject: Option<String>,
    role: String,
    peers: u64,
    media: Option<String>,
    data: bool,
    ice_servers: Vec<Value>,
}

/// One live WebRTC session, and the channels that drive it.
struct Live {
    commands: mpsc::Sender<WebRtcCommand>,
    events: mpsc::Receiver<WebRtcEvent>,
    task: tokio::task::JoinHandle<Result<(), String>>,
    viewer: String,
}

/// Live capture on the production path: the WGC thread plus its pacer.
struct LiveCapture {
    capture: capture::CaptureHandle,
    pacer: Pacer,
}

enum Incoming {
    Ws(WsNext),
    Session(Option<WebRtcEvent>),
    Frame(Option<CapturedFrame>),
    Stats,
    /// No data-channel traffic for the idle window after the room socket closed.
    Idle,
    Keepalive,
    /// The customer pressed Stop (or closed the indicator) on this machine.
    LocalStop,
    /// The customer cancelled the help code window.
    HelpCancel,
    /// The customer answered the Allow window: `true` is Allow.
    HelpDecision(bool),
    /// An audio or webcam chunk is ready to send.
    Media,
}

/// What a customer-initiated help session carries into the room loop: the
/// one-time code the customer reads out. Nothing here is captured or injected
/// until the Allow window is answered.
#[derive(Clone, Debug)]
pub struct HelpSession {
    pub code: String,
    /// The mint's expiry, as a Unix epoch. The join may be retried until then.
    pub expires: Option<i64>,
}

/// Await a code-window cancel only when the window exists; otherwise wait
/// forever so the `select!` arm is inert.
async fn recv_cancel(rx: &mut Option<tokio::sync::mpsc::UnboundedReceiver<()>>) -> Option<()> {
    match rx {
        Some(rx) => rx.recv().await,
        None => std::future::pending().await,
    }
}

/// Await an Allow decision only when the window exists.
async fn recv_decision(
    rx: &mut Option<tokio::sync::mpsc::UnboundedReceiver<bool>>,
) -> Option<bool> {
    match rx {
        Some(rx) => rx.recv().await,
        None => std::future::pending().await,
    }
}

/// Join one switch room and run the contract over its data path.
///
/// `consent` decides whether the local person is asked before an offer is
/// answered or capture starts; `LocalSession` also owns the visible indicator
/// and the Stop button that ends this end of the session.
pub async fn run(
    url: String,
    grant: String,
    jpeg: Option<PathBuf>,
    stun: &[String],
    turn_options: &webrtc::TurnOptions,
    consent_mode: ConsentMode,
    help_session: Option<HelpSession>,
) -> Result<(), String> {
    #[cfg(windows)]
    crate::windows::make_dpi_aware();
    require_tls_for_remote(&url)?;
    let target = with_grant(&url, &grant);
    let help_mode = help_session.is_some();

    // The customer's code goes up before the dial: the code is the reason the
    // app is open, and it must be visible even if the switch is slow or the
    // waiting room is not ready on the first attempt.
    let (mut help_code, mut code_cancel) = match help_session.as_ref() {
        Some(session) => {
            let (window, cancel) = help::CodeWindowHandle::open(&session.code)?;
            (Some(window), Some(cancel))
        }
        None => (None, None),
    };

    // §7: ask before dialing, so a Deny never joins the room at all. A help
    // session replaces this question with the Allow window inside the room: the
    // customer already asked for help, and the House is not in the room yet.
    if !help_mode {
        let asked = consent::session_name(&url, None, None, None);
        if !LocalSession::ask(consent_mode, &asked)? {
            eprintln!("remote-agent: the local person declined the session; nothing was shared");
            return Ok(());
        }
    }

    let started = Instant::now();
    // The switch can answer the mint a moment before the waiting room is
    // joinable, so a 404 (and a transient network failure) is retried while the
    // code lives. A 410 means the code is gone and is not retried.
    let connect_deadline = help_session
        .as_ref()
        .map(|session| {
            let now_epoch = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|elapsed| elapsed.as_secs() as i64)
                .unwrap_or(0);
            help::connect_deadline(session.expires, now_epoch, Instant::now())
        })
        .unwrap_or_else(Instant::now);
    let (mut socket, _response) = loop {
        let attempt = tokio::select! {
            _ = recv_cancel(&mut code_cancel), if code_cancel.is_some() => {
                if let Some(window) = help_code.take() {
                    window.close();
                }
                eprintln!("remote-agent: the customer cancelled; nothing was shared");
                return Ok(());
            }
            attempt = tokio::time::timeout(
                Duration::from_secs(15),
                tokio_tungstenite::connect_async(target.as_str()),
            ) => attempt,
        };
        match attempt {
            Ok(Ok(socket)) => break socket,
            Ok(Err(error)) => {
                if help_mode
                    && help::retryable_connect_error(&error)
                    && Instant::now() < connect_deadline
                {
                    eprintln!("remote-agent: the help room is not ready yet; retrying");
                    tokio::select! {
                        _ = recv_cancel(&mut code_cancel), if code_cancel.is_some() => {
                            if let Some(window) = help_code.take() {
                                window.close();
                            }
                            eprintln!("remote-agent: the customer cancelled; nothing was shared");
                            return Ok(());
                        }
                        _ = tokio::time::sleep(help::RETRY_INTERVAL) => {}
                    }
                    continue;
                }
                if help_mode {
                    if let Some(window) = help_code.take() {
                        window.close();
                    }
                    let message = if help::expired_connect_error(&error) {
                        help::ONE_USE_MESSAGE.to_string()
                    } else {
                        format!("JawnOS Remote Help could not reach the switch: {error}")
                    };
                    help::show_error(&message);
                }
                return Err(format!("connect {url}: {error}"));
            }
            Err(_) => {
                if help_mode && Instant::now() < connect_deadline {
                    eprintln!("remote-agent: the help room timed out; retrying");
                    tokio::select! {
                        _ = recv_cancel(&mut code_cancel), if code_cancel.is_some() => {
                            if let Some(window) = help_code.take() {
                                window.close();
                            }
                            eprintln!("remote-agent: the customer cancelled; nothing was shared");
                            return Ok(());
                        }
                        _ = tokio::time::sleep(help::RETRY_INTERVAL) => {}
                    }
                    continue;
                }
                if help_mode {
                    if let Some(window) = help_code.take() {
                        window.close();
                    }
                    help::show_error(
                        "JawnOS Remote Help could not reach the switch; check the network and open the app again.",
                    );
                }
                return Err(format!("connect {url}: timed out"));
            }
        }
    };

    let hello = tokio::select! {
        _ = recv_cancel(&mut code_cancel), if code_cancel.is_some() => {
            if let Some(window) = help_code.take() {
                window.close();
            }
            let _ = socket
                .send(Message::Text(json!({"type": "bye"}).to_string().into()))
                .await;
            let _ = socket
                .send(Message::Close(Some(CloseFrame {
                    code: CloseCode::Normal,
                    reason: "stop".into(),
                })))
                .await;
            eprintln!("remote-agent: the customer cancelled; nothing was shared");
            return Ok(());
        }
        result = wait_room_hello(&mut socket) => result,
    };
    let hello = match hello {
        Ok(hello) => hello,
        Err(error) if help_mode => {
            // The agent grant is one-use: a socket that failed before the data
            // channel cannot be retried, so send the customer back to the app.
            if let Some(window) = help_code.take() {
                window.close();
            }
            help::show_error(help::ONE_USE_MESSAGE);
            return Err(format!("{} ({error})", help::ONE_USE_MESSAGE));
        }
        Err(error) => return Err(error),
    };
    eprintln!(
        "remote-agent: room {} joined as {} (jti {}, role {}, peers {}, media {}, data {})",
        hello.room,
        hello.subject.as_deref().unwrap_or("bearer"),
        hello.jti,
        hello.role,
        hello.peers,
        hello.media.as_deref().unwrap_or("unknown"),
        hello.data
    );

    // The code window is already up; a normal session opens the indicator
    // instead, as before.
    let mut help_allow: Option<help::AllowWindowHandle> = None;
    let mut allow_decision: Option<tokio::sync::mpsc::UnboundedReceiver<bool>> = None;
    let mut house: Option<String> = None;
    // Nothing is captured or injected until this is true. A help session starts
    // false; an ordinary session starts true because consent was already asked.
    let mut allowed = !help_mode;
    let mut pending_capture: Option<CaptureConfig> = None;
    let mut pending_picture = false;
    let mut help_denied = false;
    let mut help_cancelled = false;
    // The House's optional branding from `welcome`, kept for the indicator the
    // help flow opens only after Allow.
    let mut brand: Option<Brand> = None;

    // The indicator is up as soon as the room is joined, and its name now
    // carries the switch's verified subject when the hello has one. In help
    // mode it is deferred until Allow, so "Stop" appears only for a live share.
    let name = consent::session_name(&url, None, None, hello.subject.as_deref());
    let mut local = if help_mode {
        LocalSession::headless()
    } else {
        LocalSession::indicator(consent_mode, &name, None)?
    };

    let ice_servers = webrtc::ice_servers(&hello.ice_servers, stun);
    let mut injector = Injector::new();
    let mut clipboard = clipboard::platform();
    let mut local_input = local_input::LocalInput::new(local_input::platform());
    let mut media = Media::new();
    let mut viewer_audio = false;
    let mut viewer_camera = false;
    let mut viewer: Option<String> = None;
    let mut contract_started = false;
    let mut live: Option<Live> = None;
    let mut channel_open = false;
    let mut channel_hello_sent = false;
    let mut consent_sent = false;
    let mut welcomed = false;
    let mut streaming: Option<LiveCapture> = None;
    let mut next_stats = Instant::now() + STATS_INTERVAL;
    // Media polling is cheap but must not spin: 20 ms is one audio chunk.
    let media_tick = std::time::Duration::from_millis(20);
    let mut last_ws = Instant::now();
    let mut room_closed = false;
    let mut next_keepalive = keepalive_deadline(Instant::now());
    // A help session waits for the House to redeem the code, which can take
    // minutes; the 60 s offer window is for a direct room and would end a help
    // session before the customer had finished reading the code out.
    let mut offer_deadline = if help_mode {
        None
    } else {
        (!hello.data).then(|| Instant::now() + OFFER_TIMEOUT)
    };

    if hello.data {
        // The data relay is this room's open data path. A help session tells the
        // viewer it is waiting for the customer before any contract `hello`;
        // the relay carries the notice as a text payload.
        if help_consent_due(help_mode, consent_sent) {
            send_data_text(&mut socket, None, CONSENT_PENDING).await?;
            consent_sent = true;
            eprintln!(
                "remote-agent: told the viewer the help session is waiting for the customer to allow"
            );
        }
        if contract_hello_ready(help_mode, allowed, channel_hello_sent) {
            let (width, height) = screen_size();
            let contract = contract_hello(&machine_name(), width, height);
            let text =
                serde_json::to_string(&contract).map_err(|error| format!("hello JSON: {error}"))?;
            send_data_text(&mut socket, None, &text).await?;
            channel_hello_sent = true;
            eprintln!("remote-agent: contract hello sent over the room's data relay");
        } else {
            eprintln!(
                "remote-agent: the room's data relay is up; holding the contract hello until \
                 the customer allows"
            );
        }
        if jpeg.is_none() {
            eprintln!(
                "remote-agent: the room's data relay caps a frame at 32 KiB and hex doubles it, \
                 so live pictures cannot ride it; pass --jpeg for a static picture"
            );
        }
    } else {
        eprintln!(
            "remote-agent: the room relays signaling only; waiting up to {} s for a WebRTC \
             offer on `{}` (see TRANSPORT.md)",
            OFFER_TIMEOUT.as_secs(),
            webrtc::CHANNEL_LABEL
        );
    }

    let stop_reason = loop {
        let wait = if live.is_some() {
            let remaining =
                IDLE_TIMEOUT.saturating_sub(Instant::now().saturating_duration_since(last_ws));
            if remaining.is_zero() {
                break "no traffic for 120 s";
            }
            remaining
        } else if let Some(deadline) = offer_deadline {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                eprintln!(
                    "remote-agent: no WebRTC offer within {} s, so the room carries no data \
                     channel for the desktop contract; exiting",
                    OFFER_TIMEOUT.as_secs()
                );
                return Err("the room did not carry a WebRTC data channel".to_string());
            }
            remaining
        } else if hello.data && !contract_started {
            WELCOME_TIMEOUT
        } else {
            IDLE_TIMEOUT
        };

        let incoming = match live.as_mut() {
            Some(live) => match streaming.as_mut() {
                Some(stream) => {
                    let stats_wait = next_stats.saturating_duration_since(Instant::now());
                    tokio::select! {
                        ws = tokio::time::timeout(wait, socket.next()), if !room_closed => {
                            if matches!(&ws, Ok(Some(Ok(_)))) {
                                last_ws = Instant::now();
                            }
                            Incoming::Ws(ws)
                        }
                        event = live.events.recv() => Incoming::Session(event),
                        frame = capture::newest_frame(stream.capture.frames()) => Incoming::Frame(frame),
                        _ = tokio::time::sleep(keepalive_wait(next_keepalive, Instant::now())) => Incoming::Keepalive,
                        _ = tokio::time::sleep(stats_wait) => Incoming::Stats,
                        _ = tokio::time::sleep(media_tick), if media.active() => Incoming::Media,
                        _ = tokio::time::sleep(wait), if room_closed => Incoming::Idle,
                        _ = local.wait_stop() => Incoming::LocalStop,
                        _ = recv_cancel(&mut code_cancel), if code_cancel.is_some() => Incoming::HelpCancel,
                        decision = recv_decision(&mut allow_decision), if allow_decision.is_some() => Incoming::HelpDecision(decision.unwrap_or(false)),
                    }
                }
                None => tokio::select! {
                    ws = tokio::time::timeout(wait, socket.next()), if !room_closed => {
                        if matches!(&ws, Ok(Some(Ok(_)))) {
                            last_ws = Instant::now();
                        }
                        Incoming::Ws(ws)
                    }
                    event = live.events.recv() => Incoming::Session(event),
                    _ = tokio::time::sleep(keepalive_wait(next_keepalive, Instant::now())) => Incoming::Keepalive,
                    _ = tokio::time::sleep(media_tick), if media.active() => Incoming::Media,
                    _ = tokio::time::sleep(wait), if room_closed => Incoming::Idle,
                    _ = local.wait_stop() => Incoming::LocalStop,
                    _ = recv_cancel(&mut code_cancel), if code_cancel.is_some() => Incoming::HelpCancel,
                    decision = recv_decision(&mut allow_decision), if allow_decision.is_some() => Incoming::HelpDecision(decision.unwrap_or(false)),
                },
            },
            None => tokio::select! {
                ws = tokio::time::timeout(wait, socket.next()), if !room_closed => Incoming::Ws(ws),
                _ = tokio::time::sleep(keepalive_wait(next_keepalive, Instant::now())) => Incoming::Keepalive,
                _ = local.wait_stop() => Incoming::LocalStop,
                _ = recv_cancel(&mut code_cancel), if code_cancel.is_some() => Incoming::HelpCancel,
                decision = recv_decision(&mut allow_decision), if allow_decision.is_some() => Incoming::HelpDecision(decision.unwrap_or(false)),
            },
        };

        match incoming {
            Incoming::HelpCancel => {
                if let Some(window) = help_code.take() {
                    window.close();
                }
                if let Some(window) = help_allow.take() {
                    window.close();
                }
                help_cancelled = true;
                if let Some(session) = live.as_ref() {
                    let _ = session
                        .commands
                        .send(WebRtcCommand::SendJson(br#"{"type":"stop"}"#.to_vec()))
                        .await;
                }
                break "cancelled by the customer";
            }
            Incoming::HelpDecision(allow) => {
                if let Some(window) = help_allow.take() {
                    window.close();
                }
                allow_decision = None;
                if !allow {
                    help_denied = true;
                    if let Some(session) = live.as_ref() {
                        let _ = session
                            .commands
                            .send(WebRtcCommand::SendJson(br#"{"type":"stop"}"#.to_vec()))
                            .await;
                    } else if hello.data {
                        let _ = send_data_text(&mut socket, None, r#"{"type":"stop"}"#).await;
                    }
                    break "denied by the customer";
                }
                allowed = true;
                // The Allow is the consent. The held contract `hello` goes out
                // now, so the House viewer only goes Live (and only starts its
                // `test` desktop row) after the customer said yes. Capture and
                // input still wait for the viewer's `welcome`.
                if contract_hello_ready(help_mode, allowed, channel_hello_sent) {
                    if let Some(session) = live.as_ref() {
                        if channel_open {
                            send_channel_hello(session, &mut channel_hello_sent).await?;
                            eprintln!(
                                "remote-agent: contract hello sent over the data channel after Allow"
                            );
                        }
                    } else if hello.data {
                        let (width, height) = screen_size();
                        let contract = contract_hello(&machine_name(), width, height);
                        let text = serde_json::to_string(&contract)
                            .map_err(|error| format!("hello JSON: {error}"))?;
                        send_data_text(&mut socket, None, &text).await?;
                        channel_hello_sent = true;
                        eprintln!(
                            "remote-agent: contract hello sent over the data relay after Allow"
                        );
                    }
                }
                // The indicator, capture and input all start here, never before.
                let allowed_name = consent::session_name(&url, None, None, house.as_deref());
                match LocalSession::indicator(ConsentMode::Prompt, &allowed_name, brand.clone()) {
                    Ok(indicator) => local = indicator,
                    Err(error) => {
                        eprintln!("remote-agent: the session indicator could not open: {error}");
                        return Err(error);
                    }
                }
                local.set_connected(welcomed);
                if let Some(config) = pending_capture.take() {
                    let handle = capture::start(config)
                        .map_err(|error| format!("live capture unavailable: {error}"))?;
                    eprintln!(
                        "remote-agent: live capture on the primary monitor at up to {} fps, JPEG quality {}",
                        config.fps, config.quality
                    );
                    streaming = Some(LiveCapture {
                        capture: handle,
                        pacer: Pacer::new(config.fps, config.quality as u32, Instant::now()),
                    });
                    next_stats = Instant::now() + STATS_INTERVAL;
                }
                if pending_picture {
                    pending_picture = false;
                    if let Some(path) = jpeg.as_deref() {
                        if let Some(session) = live.as_ref() {
                            let frame = read_picture(path, started, 1, "data channel")?;
                            session
                                .commands
                                .send(WebRtcCommand::SendPicture(frame))
                                .await
                                .map_err(|_| "the WebRTC task stopped".to_string())?;
                        } else if let Some(to) = viewer.as_deref() {
                            send_picture(&mut socket, path, to, started).await?;
                        }
                    }
                }
                eprintln!(
                    "remote-agent: the customer allowed remote control from {}",
                    house.as_deref().unwrap_or("the person helping them")
                );
            }
            Incoming::LocalStop => {
                // The customer's own stop: tell the viewer on the contract, then
                // fall through to the shared cleanup, which closes the data
                // channel, releases held input, stops capture and sends `bye`.
                if let Some(session) = live.as_ref() {
                    let _ = session
                        .commands
                        .send(WebRtcCommand::SendJson(br#"{"type":"stop"}"#.to_vec()))
                        .await;
                }
                break LOCAL_STOP_REASON;
            }
            Incoming::Keepalive => {
                if room_closed {
                    next_keepalive = keepalive_deadline(Instant::now());
                    continue;
                }
                // A WebSocket Ping is a protocol control frame, not one of the
                // six relayed kinds, so the switch's socket layer (not its
                // signaling relay) answers it with a Pong. Browsers cannot send
                // a protocol Ping; the viewer's half is a relayed `video` no-op
                // (`public/js/manager/remote/02_webrtc.js`).
                if let Err(error) = socket.send(Message::Ping(Vec::new().into())).await {
                    eprintln!("remote-agent: keepalive ping failed: {error}");
                    break "keepalive ping failed";
                }
                next_keepalive = keepalive_deadline(Instant::now());
            }
            Incoming::Idle => break "no data-channel traffic for 120 s",
            Incoming::Ws(Err(_)) => {
                if live.is_some() {
                    break "no traffic for 120 s";
                }
                if offer_deadline.is_some() {
                    eprintln!(
                        "remote-agent: no WebRTC offer within {} s, so the room carries no data \
                         channel for the desktop contract; exiting",
                        OFFER_TIMEOUT.as_secs()
                    );
                    return Err("the room did not carry a WebRTC data channel".to_string());
                }
                if hello.data && !contract_started {
                    break "no contract welcome within 10 s";
                }
                break "no traffic for 120 s";
            }
            Incoming::Ws(Ok(None)) => {
                if live.is_some() {
                    eprintln!(
                        "remote-agent: the room socket closed; the data channel carries the session"
                    );
                    room_closed = true;
                    continue;
                }
                break "connection closed";
            }
            Incoming::Ws(Ok(Some(Err(error)))) => {
                if live.is_some() {
                    eprintln!(
                        "remote-agent: room socket read failed ({error}); the data channel carries the session"
                    );
                    room_closed = true;
                    continue;
                }
                if help_mode {
                    break "the room socket failed before the data channel";
                }
                return Err(format!("read: {error}"));
            }
            Incoming::Ws(Ok(Some(Ok(message)))) => match message {
                Message::Text(text) => {
                    let value: Value = match serde_json::from_str(&text) {
                        Ok(value) => value,
                        Err(_) => continue,
                    };
                    match value["type"].as_str().unwrap_or("") {
                        "hello" => {}
                        "join" => {
                            if let Some(name) = help::house_name(&value) {
                                house = Some(name);
                            }
                            // The House is in the room: the code can go, and the
                            // customer is asked before anything is captured.
                            if help_mode && !allowed && help_allow.is_none() {
                                if let Some(window) = help_code.take() {
                                    window.close();
                                }
                                code_cancel = None;
                                match help::AllowWindowHandle::open(house.as_deref()) {
                                    Ok((window, decision)) => {
                                        help_allow = Some(window);
                                        allow_decision = Some(decision);
                                    }
                                    Err(error) => {
                                        eprintln!("remote-agent: {error}");
                                        break "the Allow window could not open";
                                    }
                                }
                            }
                            if let Some(jti) = value["from_jti"].as_str() {
                                eprintln!(
                                    "remote-agent: peer joined {} ({jti})",
                                    value["subject"].as_str().unwrap_or("?")
                                );
                            }
                        }
                        "leave" => {
                            if let Some(jti) = value["from_jti"].as_str() {
                                if viewer.as_deref() == Some(jti) {
                                    viewer = None;
                                }
                                eprintln!(
                                    "remote-agent: peer left {} ({jti})",
                                    value["subject"].as_str().unwrap_or("?")
                                );
                            }
                            if help_mode && !allowed && help_allow.is_some() {
                                // The House left before the customer answered:
                                // withdraw the question and end this one-use code.
                                if let Some(window) = help_allow.take() {
                                    window.close();
                                }
                                help_denied = true;
                                break "the House left before Allow";
                            }
                        }
                        "offer" => {
                            if live.is_some() {
                                eprintln!(
                                    "remote-agent: ignoring a second offer while a session is live"
                                );
                            } else {
                                handle_offer(
                                    &value,
                                    &ice_servers,
                                    &mut socket,
                                    &mut live,
                                    &mut offer_deadline,
                                    turn_options,
                                )
                                .await?;
                            }
                        }
                        "answer" => {
                            eprintln!("remote-agent: ignoring an answer; the agent never offers")
                        }
                        "ice" => {
                            if let Some(live) = live.as_mut() {
                                let candidate = value["candidate"].clone();
                                let _ = live
                                    .commands
                                    .send(WebRtcCommand::RemoteCandidate(candidate))
                                    .await;
                            }
                        }
                        "bye" => break "switch relayed bye",
                        "error" => {
                            eprintln!(
                                "remote-agent: switch: {}",
                                value["error"].as_str().unwrap_or("error")
                            );
                        }
                        "data" => {
                            let from = value["from_jti"]
                                .as_str()
                                .or_else(|| value["from"].as_str())
                                .unwrap_or("")
                                .to_string();
                            let encoding = value["encoding"].as_str().unwrap_or("text");
                            let payload = value["payload"].as_str().unwrap_or("");
                            if encoding != "text" {
                                continue;
                            }
                            let Some(contract) = parse_object(payload) else {
                                continue;
                            };
                            match contract["type"].as_str().unwrap_or("") {
                                "welcome" => {
                                    if from.is_empty() {
                                        continue;
                                    }
                                    viewer = Some(from.clone());
                                    if !contract_started {
                                        contract_started = true;
                                        viewer_audio = contract["audio"].as_bool().unwrap_or(false);
                                        viewer_camera =
                                            contract["camera"].as_bool().unwrap_or(false);
                                        brand = contract.get("brand").cloned().and_then(|value| {
                                            serde_json::from_value::<Brand>(value).ok()
                                        });
                                        eprintln!(
                                            "remote-agent: session {} — viewer quality {}, fps {}",
                                            contract["session"].as_str().unwrap_or("?"),
                                            contract["quality"].as_u64().unwrap_or(0),
                                            contract["fps"].as_u64().unwrap_or(0)
                                        );
                                        if !allowed {
                                            pending_picture |= jpeg.is_some();
                                            if help_mode && help_allow.is_none() {
                                                if let Some(window) = help_code.take() {
                                                    window.close();
                                                }
                                                code_cancel = None;
                                                match help::AllowWindowHandle::open(
                                                    house.as_deref(),
                                                ) {
                                                    Ok((window, decision)) => {
                                                        help_allow = Some(window);
                                                        allow_decision = Some(decision);
                                                    }
                                                    Err(error) => {
                                                        eprintln!("remote-agent: {error}");
                                                        break "the Allow window could not open";
                                                    }
                                                }
                                            }
                                        } else if let Some(path) = jpeg.as_deref() {
                                            send_picture(&mut socket, path, &from, started).await?;
                                        }
                                        local.set_connected(true);
                                    }
                                }
                                "input" => {
                                    // Nothing is injected before the customer
                                    // answers Allow, even if an input batch
                                    // arrives on the relay first.
                                    if !allowed {
                                        continue;
                                    }
                                    let yield_local =
                                        local_input.should_yield(Instant::now(), YIELD_THRESHOLD);
                                    handle_input(
                                        payload,
                                        &mut socket,
                                        &mut injector,
                                        &from,
                                        clipboard.as_mut(),
                                        yield_local,
                                    )
                                    .await?;
                                    if !yield_local {
                                        local_input.note_injection();
                                    };
                                }
                                "audio" | "camera" => {
                                    if !allowed {
                                        continue;
                                    }
                                    for response in media.command(
                                        &contract,
                                        allowed,
                                        viewer_audio,
                                        viewer_camera,
                                    ) {
                                        // The data relay carries text only; a camera
                                        // frame needs the WebRTC channel.
                                        if let MediaOut::Json(value) = response {
                                            let _ = send_data_text(
                                                &mut socket,
                                                Some(&from),
                                                &value.to_string(),
                                            )
                                            .await;
                                        }
                                    }
                                    if !media.wants_preview() {
                                        local.clear_camera_frame();
                                    }
                                }
                                "stop" => {
                                    let _ = send_data_text(
                                        &mut socket,
                                        Some(&from),
                                        r#"{"type":"stop"}"#,
                                    )
                                    .await;
                                    break "stop from viewer";
                                }
                                "ping" => {
                                    let at = contract.get("at").cloned().unwrap_or(Value::Null);
                                    let pong = json!({"type": "pong", "at": at}).to_string();
                                    let _ = send_data_text(&mut socket, Some(&from), &pong).await;
                                }
                                "error" => {
                                    return Err(format!(
                                        "viewer: {}",
                                        contract["message"].as_str().unwrap_or("viewer error")
                                    ));
                                }
                                _ => {}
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
                Message::Close(_) => {
                    if live.is_some() {
                        eprintln!(
                            "remote-agent: the switch closed the room socket; the data channel carries the session"
                        );
                        room_closed = true;
                        continue;
                    }
                    break "switch closed";
                }
                _ => {}
            },
            Incoming::Session(None) => {
                eprintln!("remote-agent: WebRTC session ended");
                break "WebRTC session ended";
            }
            Incoming::Session(Some(event)) => {
                // The data channel is the session once signaling is done. A
                // viewer ping or an input batch there is activity; without this
                // the room-socket deadline below would end a live session after
                // two minutes even though the channel is healthy.
                last_ws = Instant::now();
                let Some(session) = live.as_mut() else {
                    continue;
                };
                match event {
                    WebRtcEvent::ChannelOpen => {
                        channel_open = true;
                        // Consent notice first: the viewer must say it is waiting
                        // for the customer, not assume the session is live. Then
                        // the held `hello` goes out only if Allow already came.
                        if help_consent_due(help_mode, consent_sent) {
                            send_consent_pending(session, &mut consent_sent).await?;
                            eprintln!(
                                "remote-agent: told the viewer the help session is waiting for the customer to allow"
                            );
                        }
                        if contract_hello_ready(help_mode, allowed, channel_hello_sent) {
                            send_channel_hello(session, &mut channel_hello_sent).await?;
                            eprintln!(
                                "remote-agent: `{}` open; contract hello sent over the data channel",
                                webrtc::CHANNEL_LABEL
                            );
                        } else if help_mode && !allowed {
                            // The customer has not answered Allow yet. Keep the
                            // channel open and responsive, but send nothing: the
                            // House viewer waits for `hello` before it goes Live
                            // or starts its desktop row.
                            eprintln!(
                                "remote-agent: `{}` open; holding the contract hello until the customer allows",
                                webrtc::CHANNEL_LABEL
                            );
                        }
                    }
                    WebRtcEvent::Json(payload) => {
                        let text = match std::str::from_utf8(&payload) {
                            Ok(text) => text,
                            Err(_) => {
                                eprintln!("remote-agent: data-channel JSON is not UTF-8");
                                continue;
                            }
                        };
                        let Some(contract) = parse_object(text) else {
                            continue;
                        };
                        let kind = contract["type"].as_str().unwrap_or("");
                        if !welcomed && kind != "welcome" && kind != "error" {
                            // §10.2: nothing but `welcome` (or `error`) before it.
                            continue;
                        }
                        match kind {
                            "welcome" => {
                                if !welcomed {
                                    welcomed = true;
                                    viewer_audio = contract["audio"].as_bool().unwrap_or(false);
                                    viewer_camera = contract["camera"].as_bool().unwrap_or(false);
                                    brand = contract.get("brand").cloned().and_then(|value| {
                                        serde_json::from_value::<Brand>(value).ok()
                                    });
                                    local.set_connected(true);
                                    eprintln!(
                                        "remote-agent: session {} — viewer quality {}, fps {}",
                                        contract["session"].as_str().unwrap_or("?"),
                                        contract["quality"].as_u64().unwrap_or(0),
                                        contract["fps"].as_u64().unwrap_or(0)
                                    );
                                    let config = CaptureConfig::new(
                                        contract["fps"].as_u64().unwrap_or(0) as u32,
                                        contract["quality"].as_u64().unwrap_or(0) as u32,
                                    );
                                    if !allowed {
                                        // Welcome before Allow: remember what to
                                        // start, and start nothing. The picture
                                        // waits too; nothing is shared yet.
                                        if jpeg.is_some() {
                                            pending_picture = true;
                                        } else {
                                            pending_capture = Some(config);
                                        }
                                        if help_mode && help_allow.is_none() {
                                            if let Some(window) = help_code.take() {
                                                window.close();
                                            }
                                            code_cancel = None;
                                            match help::AllowWindowHandle::open(house.as_deref()) {
                                                Ok((window, decision)) => {
                                                    help_allow = Some(window);
                                                    allow_decision = Some(decision);
                                                }
                                                Err(error) => {
                                                    eprintln!("remote-agent: {error}");
                                                    break "the Allow window could not open";
                                                }
                                            }
                                        }
                                    } else if let Some(path) = jpeg.as_deref() {
                                        let frame = read_picture(path, started, 1, "data channel")?;
                                        session
                                            .commands
                                            .send(WebRtcCommand::SendPicture(frame))
                                            .await
                                            .map_err(|_| "the WebRTC task stopped".to_string())?;
                                    } else {
                                        let handle = capture::start(config).map_err(|error| {
                                            format!("live capture unavailable: {error}")
                                        })?;
                                        eprintln!(
                                            "remote-agent: live capture on the primary monitor at \
                                             up to {} fps, JPEG quality {}",
                                            config.fps, config.quality
                                        );
                                        streaming = Some(LiveCapture {
                                            capture: handle,
                                            pacer: Pacer::new(
                                                config.fps,
                                                config.quality as u32,
                                                Instant::now(),
                                            ),
                                        });
                                        next_stats = Instant::now() + STATS_INTERVAL;
                                    }
                                }
                            }
                            "input" => {
                                if !welcomed || !allowed {
                                    continue;
                                }
                                let yield_local =
                                    local_input.should_yield(Instant::now(), YIELD_THRESHOLD);
                                for response in input_responses(
                                    text,
                                    &mut injector,
                                    clipboard.as_mut(),
                                    yield_local,
                                ) {
                                    session
                                        .commands
                                        .send(WebRtcCommand::SendJson(response.into_bytes()))
                                        .await
                                        .map_err(|_| "the WebRTC task stopped".to_string())?;
                                }
                                if !yield_local {
                                    local_input.note_injection();
                                }
                            }
                            "audio" | "camera" => {
                                if !welcomed || !allowed {
                                    continue;
                                }
                                let responses =
                                    media.command(&contract, allowed, viewer_audio, viewer_camera);
                                for response in responses {
                                    match response {
                                        MediaOut::Json(value) => session
                                            .commands
                                            .send(WebRtcCommand::SendJson(
                                                value.to_string().into_bytes(),
                                            ))
                                            .await
                                            .map_err(|_| "the WebRTC task stopped".to_string())?,
                                        MediaOut::Camera(frame) => session
                                            .commands
                                            .send(WebRtcCommand::SendCamera(frame))
                                            .await
                                            .map_err(|_| "the WebRTC task stopped".to_string())?,
                                    }
                                }
                                if !media.wants_preview() {
                                    local.clear_camera_frame();
                                }
                            }
                            "stop" => {
                                let _ = session
                                    .commands
                                    .send(WebRtcCommand::SendJson(br#"{"type":"stop"}"#.to_vec()))
                                    .await;
                                break "stop from viewer";
                            }
                            "ping" => {
                                let at = contract.get("at").cloned().unwrap_or(Value::Null);
                                let pong = json!({"type": "pong", "at": at}).to_string();
                                let _ = session
                                    .commands
                                    .send(WebRtcCommand::SendJson(pong.into_bytes()))
                                    .await;
                            }
                            "ack" => {
                                if let (Some(stream), Some(seq)) =
                                    (streaming.as_mut(), contract["seq"].as_u64())
                                {
                                    stream.pacer.ack(seq as u32, Instant::now());
                                }
                            }
                            "pause" => {
                                if let Some(stream) = streaming.as_mut() {
                                    stream.capture.set_paused(true);
                                    stream.pacer.pause();
                                }
                            }
                            "resume" => {
                                if let Some(stream) = streaming.as_mut() {
                                    stream.capture.set_paused(false);
                                    stream.capture.drain();
                                    stream.pacer.resume(Instant::now());
                                }
                                next_stats = Instant::now() + STATS_INTERVAL;
                            }
                            "error" => {
                                return Err(format!(
                                    "viewer: {}",
                                    contract["message"].as_str().unwrap_or("viewer error")
                                ));
                            }
                            // geometry and stats travel agent -> viewer; clipboard
                            // is not in this build.
                            _ => {}
                        }
                    }
                    WebRtcEvent::Candidate(candidate) => {
                        let envelope =
                            json!({"type": "ice", "to": session.viewer, "candidate": candidate});
                        socket
                            .send(Message::Text(envelope.to_string().into()))
                            .await
                            .map_err(|error| format!("send ice: {error}"))?;
                    }
                    WebRtcEvent::Camera(payload) => {
                        if media.wants_preview() {
                            if let Some((rgba, w, h)) = media::camera_preview(&payload) {
                                local.set_camera_frame(&rgba, w, h);
                            }
                        }
                    }
                    WebRtcEvent::Closed(reason) => {
                        eprintln!("remote-agent: {reason}");
                        break "WebRTC session closed";
                    }
                }
            }
            Incoming::Frame(frame) => {
                let Some(frame) = frame else {
                    eprintln!("remote-agent: capture stopped; the session keeps applying input");
                    streaming = None;
                    continue;
                };
                let (Some(stream), Some(session)) = (streaming.as_mut(), live.as_mut()) else {
                    continue;
                };
                let now = Instant::now();
                match stream.pacer.next_frame(&frame, now) {
                    Decision::Skip(_) => {}
                    Decision::Send { seq, geometry } => {
                        if let Some(geometry) = geometry {
                            let screen = Screen::new(geometry.width, geometry.height);
                            let bytes =
                                serde_json::to_vec(&json!({"type": "geometry", "screen": screen}))
                                    .map_err(|error| format!("geometry JSON: {error}"))?;
                            session
                                .commands
                                .send(WebRtcCommand::SendJson(bytes))
                                .await
                                .map_err(|_| "the WebRTC task stopped".to_string())?;
                        }
                        let media = started.elapsed().as_secs_f64();
                        let framed = build_frame(media, seq, &frame.jpeg);
                        session
                            .commands
                            .send(WebRtcCommand::SendPicture(framed))
                            .await
                            .map_err(|_| "the WebRTC task stopped".to_string())?;
                    }
                }
            }
            Incoming::Media => {
                let Some(session) = live.as_ref() else {
                    continue;
                };
                for response in media.tick() {
                    match response {
                        MediaOut::Json(value) => session
                            .commands
                            .send(WebRtcCommand::SendJson(value.to_string().into_bytes()))
                            .await
                            .map_err(|_| "the WebRTC task stopped".to_string())?,
                        MediaOut::Camera(frame) => session
                            .commands
                            .send(WebRtcCommand::SendCamera(frame))
                            .await
                            .map_err(|_| "the WebRTC task stopped".to_string())?,
                    }
                }
            }
            Incoming::Stats => {
                let (Some(stream), Some(session)) = (streaming.as_mut(), live.as_mut()) else {
                    continue;
                };
                let stats = stream
                    .pacer
                    .take_stats(Instant::now(), stream.capture.queue_len());
                let bytes = serde_json::to_vec(&stats.to_json())
                    .map_err(|error| format!("stats JSON: {error}"))?;
                session
                    .commands
                    .send(WebRtcCommand::SendJson(bytes))
                    .await
                    .map_err(|_| "the WebRTC task stopped".to_string())?;
                next_stats = Instant::now() + STATS_INTERVAL;
            }
        }
    };

    injector.release();
    // Stop the camera, microphone and speaker before the windows close.
    media.stop();
    local.clear_camera_frame();
    // Dropping the capture handle stops WGC and joins the encoder.
    drop(streaming.take());
    local.close();
    if let Some(window) = help_code.take() {
        window.close();
    }
    if let Some(window) = help_allow.take() {
        window.close();
    }
    if let Some(mut session) = live.take() {
        let _ = session.commands.send(WebRtcCommand::Close).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), &mut session.task).await;
        session.task.abort();
    }
    // `bye` is one of the six kinds the switch relays; it tells the room the
    // socket is going away before the close frame.
    let _ = socket
        .send(Message::Text(json!({"type": "bye"}).to_string().into()))
        .await;
    eprintln!("remote-agent: {stop_reason}");
    let _ = socket
        .send(Message::Close(Some(CloseFrame {
            code: CloseCode::Normal,
            reason: "stop".into(),
        })))
        .await;
    if help_mode {
        if help_denied {
            eprintln!("remote-agent: {}", help::DENIED_MESSAGE);
        } else if help_cancelled {
            eprintln!("remote-agent: the customer cancelled; nothing was shared");
        } else if !welcomed {
            // The agent grant is one-use. A socket that ended before the data
            // channel carried the session cannot be tried again.
            help::show_error(help::ONE_USE_MESSAGE);
            return Err(format!("{} ({stop_reason})", help::ONE_USE_MESSAGE));
        }
    }
    Ok(())
}

/// Answer one viewer `offer` and start its WebRTC task.
async fn handle_offer(
    value: &Value,
    ice_servers: &[webrtc::IceServer],
    socket: &mut Socket,
    live: &mut Option<Live>,
    offer_deadline: &mut Option<Instant>,
    turn_options: &webrtc::TurnOptions,
) -> Result<(), String> {
    let from = value["from_jti"].as_str().unwrap_or("");
    let sdp = value["sdp"].as_str().unwrap_or("");
    if from.is_empty() || sdp.is_empty() {
        eprintln!("remote-agent: offer without from_jti/sdp ignored");
        return Ok(());
    }

    match webrtc::answer(sdp, ice_servers, None, turn_options).await {
        Ok((session, answer_sdp)) => {
            let answer = json!({"type": "answer", "to": from, "sdp": answer_sdp});
            socket
                .send(Message::Text(answer.to_string().into()))
                .await
                .map_err(|error| format!("send answer: {error}"))?;

            let (commands, commands_rx) = mpsc::channel(64);
            let (events, events_rx) = mpsc::channel(64);
            let task = tokio::spawn(session.run(commands_rx, events));
            *live = Some(Live {
                commands,
                events: events_rx,
                task,
                viewer: from.to_string(),
            });
            *offer_deadline = None;
            eprintln!("remote-agent: answered WebRTC offer from {from}");
        }
        Err(error) => eprintln!("remote-agent: could not answer the offer: {error}"),
    }
    Ok(())
}

async fn wait_room_hello(socket: &mut Socket) -> Result<RoomHello, String> {
    tokio::time::timeout(HELLO_TIMEOUT, async {
        loop {
            match socket.next().await {
                Some(Ok(Message::Text(text))) => {
                    let value: Value = match serde_json::from_str(&text) {
                        Ok(value) => value,
                        Err(error) => return Err(format!("room hello JSON: {error}")),
                    };
                    match value["type"].as_str().unwrap_or("") {
                        "hello" => {
                            let data = value["data"].as_bool().unwrap_or(false)
                                || value["caps"]
                                    .as_array()
                                    .map(|caps| caps.iter().any(|cap| cap.as_str() == Some("data")))
                                    .unwrap_or(false);
                            return Ok(RoomHello {
                                jti: value["jti"].as_str().unwrap_or("").to_string(),
                                room: value["room"].as_str().unwrap_or("").to_string(),
                                subject: value["subject"].as_str().map(str::to_string),
                                role: value["role"].as_str().unwrap_or("guest").to_string(),
                                peers: value["peers"].as_u64().unwrap_or(0),
                                media: value["media"]["mode"].as_str().map(str::to_string),
                                data,
                                ice_servers: value["ice_servers"]
                                    .as_array()
                                    .cloned()
                                    .unwrap_or_default(),
                            });
                        }
                        "error" => {
                            return Err(format!(
                                "switch refused the room: {}",
                                value["error"].as_str().unwrap_or("error")
                            ));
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
                    return Err("switch closed before the room hello".to_string());
                }
                Some(Ok(_)) => continue,
                Some(Err(error)) => return Err(format!("room hello read: {error}")),
                None => return Err("connection closed before the room hello".to_string()),
            }
        }
    })
    .await
    .map_err(|_| "no room hello within 10 s".to_string())?
}

async fn send_data_text(
    socket: &mut Socket,
    to: Option<&str>,
    payload: &str,
) -> Result<(), String> {
    let mut envelope = json!({
        "type": "data",
        "encoding": "text",
        "payload": payload,
    });
    if let Some(to) = to.filter(|to| !to.is_empty()) {
        envelope["to"] = json!(to);
    }
    socket
        .send(Message::Text(envelope.to_string().into()))
        .await
        .map_err(|error| format!("send data: {error}"))
}

async fn send_picture(
    socket: &mut Socket,
    path: &std::path::Path,
    to: &str,
    started: Instant,
) -> Result<(), String> {
    let frame = read_picture(path, started, 1, "data relay")?;
    let envelope = json!({
        "type": "data",
        "to": to,
        "encoding": "hex",
        "payload": encode_hex(&frame),
    });
    socket
        .send(Message::Text(envelope.to_string().into()))
        .await
        .map_err(|error| format!("send picture: {error}"))?;
    eprintln!(
        "remote-agent: picture seq=1 {} bytes over the data relay",
        frame.len() - 16
    );
    Ok(())
}

/// Read and validate the `--jpeg` and wrap it in the §3 frame header.
fn read_picture(
    path: &Path,
    started: Instant,
    seq: u32,
    transport: &str,
) -> Result<Vec<u8>, String> {
    let bytes = std::fs::read(path).map_err(|error| format!("{}: {error}", path.display()))?;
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
    eprintln!(
        "remote-agent: picture seq={seq} media={media:.3}s {} bytes over the {transport}",
        bytes.len()
    );
    Ok(build_frame(media, seq, &bytes))
}

async fn handle_input(
    text: &str,
    socket: &mut Socket,
    injector: &mut Injector,
    to: &str,
    clipboard: &mut dyn ClipboardBackend,
    yield_local: bool,
) -> Result<(), String> {
    for response in input_responses(text, injector, clipboard, yield_local) {
        send_data_text(socket, Some(to), &response).await?;
    }
    Ok(())
}

/// Apply one input batch and return the JSON replies it needs (if any).
fn input_responses(
    text: &str,
    injector: &mut Injector,
    clipboard: &mut dyn ClipboardBackend,
    yield_local: bool,
) -> Vec<String> {
    let mut sleeper = ThreadSleeper;
    clipboard::dispatch_batch(text, clipboard, &mut sleeper, injector, yield_local)
        .into_iter()
        .map(|value| value.to_string())
        .collect()
}

fn parse_object(text: &str) -> Option<Value> {
    let value: Value = serde_json::from_str(text).ok()?;
    value.is_object().then_some(value)
}

/// Whether this data path still owes the help consent notice. The notice is
/// sent once, and only by a customer-initiated help session; the ordinary
/// token/invite path never sends it.
fn help_consent_due(help_mode: bool, already_sent: bool) -> bool {
    help_mode && !already_sent
}

/// Send the pre-hello consent notice over the open WebRTC data channel once.
/// It is not the contract `hello`: capture, input and the viewer's Live still
/// wait for the `hello` sent after Allow.
async fn send_consent_pending(session: &Live, sent: &mut bool) -> Result<(), String> {
    session
        .commands
        .send(WebRtcCommand::SendJson(CONSENT_PENDING.as_bytes().to_vec()))
        .await
        .map_err(|_| "the WebRTC task stopped".to_string())?;
    *sent = true;
    Ok(())
}

/// Whether the contract `hello` may go out now. An ordinary room sends it as
/// soon as its data channel opens; a customer-initiated help session holds it
/// until the customer answers Allow, so the House viewer does not go Live (or
/// start its `test` desktop row) before consent.
fn contract_hello_ready(help_mode: bool, allowed: bool, already_sent: bool) -> bool {
    !already_sent && (!help_mode || allowed)
}

/// Send the contract `hello` over the open WebRTC data channel exactly once.
async fn send_channel_hello(session: &Live, sent: &mut bool) -> Result<(), String> {
    let (width, height) = screen_size();
    let contract = contract_hello(&machine_name(), width, height);
    let bytes = serde_json::to_vec(&contract).map_err(|error| format!("hello JSON: {error}"))?;
    session
        .commands
        .send(WebRtcCommand::SendJson(bytes))
        .await
        .map_err(|_| "the WebRTC task stopped".to_string())?;
    *sent = true;
    Ok(())
}

fn contract_hello(name: &str, width: u32, height: u32) -> Hello {
    let mut hello = Hello::platform(
        AgentInfo {
            id: agent_id(name),
            name: name.to_string(),
            os: "windows".to_string(),
            arch: std::env::consts::ARCH.to_string(),
        },
        Screen::new(width, height),
        15,
    );
    if media::audio_available() {
        hello.add_cap("audio");
    }
    if media::camera_available() {
        hello.add_cap("camera");
    }
    hello
}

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
    crate::windows::screen_size()
}

#[cfg(not(windows))]
fn screen_size() -> (u32, u32) {
    (1920, 1080)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transport::decode_hex;

    #[test]
    fn a_data_envelope_has_the_proposed_shape() {
        let envelope = json!({
            "type": "data",
            "to": "viewer-jti",
            "encoding": "hex",
            "payload": "00FF",
        });
        assert_eq!(envelope["type"], "data");
        assert_eq!(
            decode_hex(envelope["payload"].as_str().unwrap()).unwrap(),
            [0, 255]
        );
    }

    #[test]
    fn a_keepalive_is_scheduled_inside_the_switch_idle_timeout() {
        let now = Instant::now();
        let deadline = keepalive_deadline(now);
        assert_eq!(deadline.duration_since(now), KEEPALIVE_INTERVAL);
        assert!(KEEPALIVE_INTERVAL < IDLE_TIMEOUT);
    }

    #[test]
    fn a_past_keepalive_deadline_waits_zero_instead_of_spinning() {
        let now = Instant::now();
        // A deadline equal to or before `now` yields a zero wait, so the loop
        // pings once and reschedules on a fresh interval.
        assert_eq!(
            keepalive_wait(now, now + Duration::from_secs(1)),
            Duration::ZERO
        );
        let future = now + Duration::from_secs(7);
        assert_eq!(keepalive_wait(future, now), Duration::from_secs(7));
    }

    #[test]
    fn the_help_consent_notice_precedes_the_hello() {
        // The exact pre-hello frame the House viewer accepts; it is not `hello`.
        let value: Value = serde_json::from_str(CONSENT_PENDING).unwrap();
        assert_eq!(value["type"], "consent");
        assert_eq!(value["state"], "pending");
        // A help session owes the notice once; the token/invite path never does.
        assert!(help_consent_due(true, false));
        assert!(!help_consent_due(true, true));
        assert!(!help_consent_due(false, false));
        assert!(!help_consent_due(false, true));
        // The notice does not start the session: hello is still gated on Allow.
        assert!(!contract_hello_ready(true, false, false));
    }

    #[test]
    fn the_contract_hello_waits_for_allow_in_help_mode() {
        // An ordinary room sends hello as soon as the data channel opens.
        assert!(contract_hello_ready(false, true, false));
        assert!(contract_hello_ready(false, false, false));
        // A help session holds it until Allow, then sends it once.
        assert!(!contract_hello_ready(true, false, false));
        assert!(contract_hello_ready(true, true, false));
        assert!(!contract_hello_ready(true, true, true));
        assert!(!contract_hello_ready(false, true, true));
    }

    #[test]
    fn the_offer_wait_covers_a_slow_viewer_socket() {
        // The switch took ~25 s to open the viewer's room socket in the
        // production smoke; 15 s expired just before the offer arrived.
        assert!(OFFER_TIMEOUT >= Duration::from_secs(45));
    }
}
