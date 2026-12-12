//! The WebRTC data-channel transport for `--room` (§10), engine half.
//!
//! Copied from `remote/agent/src/webrtc.rs` (the agent half: it *answers*)
//! and turned around: this side is the viewer, so it *offers*. The switch
//! relays only `offer`/`answer`/`ice`/`bye`/`video`/`broadcast`, so the
//! desktop contract rides a peer-to-peer data channel instead: the engine
//! creates the reliable, ordered channel labelled [`CHANNEL_LABEL`] and
//! carries the `JRC1` envelope from [`crate::remote_chunk`] over it. The
//! point of the copy is dependency freedom for the page: an engine with no
//! `RTCPeerConnection` (WebKitGTK on Debian, Ladybird) still gets remote
//! desktop, because the termination happens here, not in Chromium.
//!
//! `str0m` is sans-I/O. One task owns the `Rtc` and the UDP socket, because the
//! library requires every mutation to be followed by a complete drain of
//! `poll_output` before the next mutation. The room task talks to it over two
//! channels: commands in, events out.

use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

use serde_json::Value;
use str0m::change::{SdpAnswer, SdpOffer, SdpPendingOffer};
use str0m::channel::{ChannelId, Reliability};
use str0m::ice::{StunMessage, StunMessageBuilder, TransId};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;

use crate::remote_chunk::{Encoder, Kind, Reassembler};
use crate::remote_turn as turn;
use crate::remote_turn::TurnClient;

/// The one channel the agent accepts (§10.2).
pub const CHANNEL_LABEL: &str = "jawnos-remote";
/// A public STUN server is the v1 default (§10.1).
pub const DEFAULT_STUN: &str = "stun:stun.l.google.com:19302";
/// The viewer abandons a peer connection whose channel has not opened (§10.2).
const CHANNEL_OPEN_TIMEOUT: Duration = Duration::from_secs(15);
/// How long STUN gathering may delay the run loop.
const STUN_TIMEOUT: Duration = Duration::from_secs(2);
/// How many data-channel chunks one flush pass may write before the loop
/// returns to read the socket and the command channel. A picture is a handful
/// of chunks; the bound keeps a backlog from delaying an input batch or an ack.
const FLUSH_CHUNKS_PER_TURN: usize = 4;

/// One `RTCIceServer`, the shape the room `hello` and the viewer use.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IceServer {
    pub urls: Vec<String>,
    pub username: Option<String>,
    pub credential: Option<String>,
}

/// Commands from the room task into the WebRTC task.
#[derive(Debug)]
pub enum Command {
    /// One logical JSON message (§2–§6).
    SendJson(Vec<u8>),
    /// One complete §3 frame, already carrying the 16-byte header.
    SendPicture(Vec<u8>),
    /// One complete webcam frame (the `JCAM` header and a JPEG).
    SendCamera(Vec<u8>),
    /// One trickled candidate object from the agent.
    RemoteCandidate(Value),
    /// The agent's SDP answer to this session's offer (viewer half only).
    RemoteAnswer(String),
    /// Leave the peer connection.
    Close,
}

/// Events from the WebRTC task into the room task.
#[derive(Debug)]
pub enum SessionEvent {
    /// The `jawnos-remote` channel is open; the room must send `hello` next.
    ChannelOpen,
    /// One completed `kind 0` logical message.
    Json(Vec<u8>),
    /// One completed `kind 2` webcam message.
    Camera(Vec<u8>),
    /// One completed `kind 1` Motion JPEG screen frame (viewer half: the
    /// agent drops these because it is their sender).
    Picture(Vec<u8>),
    /// A locally discovered candidate to trickle to the viewer.
    Candidate(Value),
    /// The session ended (the room should stop).
    Closed(String),
}

/// Build the effective ICE-server list: the room's when it is non-empty, plus
/// the repeatable `--stun` values (or [`DEFAULT_STUN`] when none were given).
pub fn ice_servers(room: &[Value], stun: &[String]) -> Vec<IceServer> {
    let mut servers = Vec::new();
    for entry in room {
        if let Some(server) = parse_ice_server(entry) {
            servers.push(server);
        }
    }

    let fallback;
    let extra = if stun.is_empty() {
        fallback = vec![DEFAULT_STUN.to_string()];
        fallback.as_slice()
    } else {
        stun
    };
    for value in extra {
        servers.push(IceServer {
            urls: vec![normalize_stun(value)],
            username: None,
            credential: None,
        });
    }
    servers
}

fn parse_ice_server(value: &Value) -> Option<IceServer> {
    if let Some(url) = value.as_str() {
        return Some(IceServer {
            urls: vec![url.to_string()],
            username: None,
            credential: None,
        });
    }
    let object = value.as_object()?;
    let mut urls = Vec::new();
    match object.get("urls")? {
        Value::String(url) => urls.push(url.clone()),
        Value::Array(values) => {
            urls.extend(
                values
                    .iter()
                    .filter_map(|value| value.as_str().map(str::to_string)),
            );
        }
        _ => return None,
    }
    if urls.is_empty() {
        return None;
    }
    Some(IceServer {
        urls,
        username: object
            .get("username")
            .and_then(Value::as_str)
            .map(str::to_string),
        credential: object
            .get("credential")
            .and_then(Value::as_str)
            .map(str::to_string),
    })
}

/// `--stun` accepts `host:port`, `stun:host:port` or `stuns:host:port`.
fn normalize_stun(value: &str) -> String {
    let value = value.trim();
    if value.starts_with("stun:") || value.starts_with("stuns:") {
        value.to_string()
    } else {
        format!("stun:{value}")
    }
}

/// Whether an ICE URL names a TURN relay (`turn:` or `turns:`).
fn is_turn_url(url: &str) -> bool {
    url.starts_with("turn:") || url.starts_with("turns:")
}

/// The distinct TURN URLs in `servers`, in order.
///
/// [`answer`] allocates the first usable relay URL (UDP preferred, then TCP,
/// then TLS) through [`crate::turn`]. These URLs are still named when an
/// allocation was not possible: an operator can then tell a direct-path failure
/// from a room that offered only a relay. URLs are logged, never the credentials
/// beside them.
pub fn turn_urls(servers: &[IceServer]) -> Vec<String> {
    let mut urls: Vec<String> = Vec::new();
    for server in servers {
        for url in &server.urls {
            if is_turn_url(url) && !urls.iter().any(|seen| seen == url) {
                urls.push(url.clone());
            }
        }
    }
    urls
}

/// Trust settings for a `turns:` (TLS) relay.
///
/// `insecure` skips certificate and hostname verification — a lab switch only;
/// production relies on the platform trust store. `roots` adds PEM anchors,
/// e.g. a private CA, on top of that store. `tls_pin` pins the TURN server's
/// leaf certificate DER (SHA-256); `None` leaves the chain check alone.
#[derive(Debug, Clone, Default)]
pub struct TurnOptions {
    pub insecure: bool,
    pub roots: Vec<Vec<u8>>,
    pub tls_pin: Option<[u8; 32]>,
}

/// Answer a viewer offer and return the session plus its SDP answer.
///
/// When the room offers a relay URL with credentials, a relay candidate is
/// allocated first and included in the answer; otherwise the session uses the
/// host candidate plus STUN-discovered server-reflexive candidates. TURN URLs
/// are tried UDP first, then TCP, then TLS, and a failed allocation falls
/// through to the next transport.
///
/// `bind` exists for tests; production discovers the local interface address
/// from the first reachable STUN/TURN server and falls back to loopback.
pub async fn answer(
    offer_sdp: &str,
    servers: &[IceServer],
    bind: Option<SocketAddr>,
    turn_options: &TurnOptions,
) -> Result<(Session, String), String> {
    let offer =
        SdpOffer::from_sdp_string(offer_sdp).map_err(|error| format!("offer SDP: {error}"))?;

    let bind = match bind {
        Some(bind) => bind,
        None => choose_bind_addr(servers).await,
    };
    let socket = UdpSocket::bind(bind)
        .await
        .map_err(|error| format!("bind {bind}: {error}"))?;
    let local = socket
        .local_addr()
        .map_err(|error| format!("local address: {error}"))?;

    let mut rtc = Rtc::new(Instant::now());
    let candidate =
        Candidate::host(local, "udp").map_err(|error| format!("host candidate: {error}"))?;
    rtc.add_local_candidate(candidate);

    // A relay candidate needs the TURN allocation before `accept_offer` so it
    // appears in the SDP answer. Failure is not fatal: host/STUN still works.
    let configs = find_turn_configs(servers, turn_options).await;
    let mut turn = None;
    let mut relay_addr = None;
    for config in configs {
        // Match the TURN server's address family; the host socket may differ.
        let turn_bind = if config.server.is_ipv4() == local.is_ipv4() {
            SocketAddr::new(local.ip(), 0)
        } else if config.server.is_ipv4() {
            SocketAddr::from(([0, 0, 0, 0], 0))
        } else {
            SocketAddr::from(([0u16; 8], 0))
        };
        match TurnClient::allocate(&config, turn_bind).await {
            Ok(client) => {
                match Candidate::relayed(client.relay_addr(), client.local_addr(), "udp") {
                    Ok(relay_candidate) => {
                        rtc.add_local_candidate(relay_candidate);
                        relay_addr = Some(client.relay_addr());
                        eprintln!(
                            "remote-agent: TURN relay available over {}",
                            config.transport
                        );
                        turn = Some(client);
                    }
                    Err(error) => {
                        eprintln!("remote-agent: TURN relay candidate rejected: {error}")
                    }
                }
                break;
            }
            Err(error) => eprintln!(
                "remote-agent: TURN allocation over {} failed ({error}); \
                 trying the next relay",
                config.transport
            ),
        }
    }

    let answer = rtc
        .sdp_api()
        .accept_offer(offer)
        .map_err(|error| format!("accept offer: {error}"))?;
    let answer_sdp = answer.to_sdp_string();

    Ok((
        Session {
            rtc,
            socket,
            local,
            servers: servers.to_vec(),
            turn,
            relay_addr,
            channel: None,
            encoder: Encoder::new(),
            reassembler: Reassembler::new(),
            outgoing: std::collections::VecDeque::new(),
            pending_offer: None,
        },
        answer_sdp,
    ))
}

/// Create an offer and return the session plus its SDP offer (viewer half).
///
/// Mirrors [`answer`] with the roles turned around: bind, host candidate,
/// TURN allocation first (so a relay candidate rides in the offer), then add
/// the one reliable, ordered [`CHANNEL_LABEL`] channel and apply. The
/// pending offer is kept in the session for [`Command::RemoteAnswer`].
/// Failure of a TURN allocation is not fatal, exactly as in [`answer`]:
/// host/STUN still works.
pub async fn offer(
    servers: &[IceServer],
    bind: Option<SocketAddr>,
    turn_options: &TurnOptions,
) -> Result<(Session, String), String> {
    let bind = match bind {
        Some(bind) => bind,
        None => choose_bind_addr(servers).await,
    };
    let socket = UdpSocket::bind(bind)
        .await
        .map_err(|error| format!("bind {bind}: {error}"))?;
    let local = socket
        .local_addr()
        .map_err(|error| format!("local address: {error}"))?;

    let mut rtc = Rtc::new(Instant::now());
    let candidate =
        Candidate::host(local, "udp").map_err(|error| format!("host candidate: {error}"))?;
    rtc.add_local_candidate(candidate);

    let configs = find_turn_configs(servers, turn_options).await;
    let mut turn = None;
    let mut relay_addr = None;
    for config in configs {
        let turn_bind = if config.server.is_ipv4() == local.is_ipv4() {
            SocketAddr::new(local.ip(), 0)
        } else if config.server.is_ipv4() {
            SocketAddr::from(([0, 0, 0, 0], 0))
        } else {
            SocketAddr::from(([0u16; 8], 0))
        };
        match TurnClient::allocate(&config, turn_bind).await {
            Ok(client) => {
                match Candidate::relayed(client.relay_addr(), client.local_addr(), "udp") {
                    Ok(relay_candidate) => {
                        rtc.add_local_candidate(relay_candidate);
                        relay_addr = Some(client.relay_addr());
                        eprintln!("jawn-video remote: TURN relay available over {}", config.transport);
                        turn = Some(client);
                    }
                    Err(error) => {
                        eprintln!("jawn-video remote: TURN relay candidate rejected: {error}")
                    }
                }
                break;
            }
            Err(error) => eprintln!(
                "jawn-video remote: TURN allocation over {} failed ({error}); \
                 trying the next relay",
                config.transport
            ),
        }
    }

    let mut api = rtc.sdp_api();
    api.add_channel(CHANNEL_LABEL.to_string());
    let (offer_sdp, pending) = api
        .apply()
        .ok_or_else(|| "no data channel change to offer".to_string())?;
    let offer_text = offer_sdp.to_sdp_string();

    Ok((
        Session {
            rtc,
            socket,
            local,
            servers: servers.to_vec(),
            turn,
            relay_addr,
            channel: None,
            encoder: Encoder::new(),
            reassembler: Reassembler::new(),
            outgoing: std::collections::VecDeque::new(),
            pending_offer: Some(pending),
        },
        offer_text,
    ))
}

/// True when an ICE candidate line names an mDNS host instead of a literal
/// address. Browsers hide host candidates behind `.local` names; str0m's
/// `Candidate` parser rejects those, but a rejected trickle must not end the
/// session (the relay or a real host candidate still works).
fn is_mdns_candidate(text: &str) -> bool {
    matches!(
        text.split_whitespace().nth(4),
        Some(address) if address.parse::<IpAddr>().is_err()
    )
}

/// One answered peer connection and the UDP socket that carries it.
pub struct Session {
    rtc: Rtc,
    socket: UdpSocket,
    local: SocketAddr,
    servers: Vec<IceServer>,
    turn: Option<TurnClient>,
    relay_addr: Option<SocketAddr>,
    channel: Option<ChannelId>,
    encoder: Encoder,
    reassembler: Reassembler,
    outgoing: std::collections::VecDeque<Vec<u8>>,
    /// The outstanding local offer, taken by `RemoteAnswer` (viewer half).
    pending_offer: Option<SdpPendingOffer>,
}

impl Session {
    /// Drive the session until `Close`, a channel close, or an error.
    pub async fn run(
        mut self,
        mut commands: mpsc::Receiver<Command>,
        mut events: mpsc::Sender<SessionEvent>,
    ) -> Result<(), String> {
        let result = self.run_inner(&mut commands, &mut events).await;
        if let Err(ref message) = result {
            let _ = events.send(SessionEvent::Closed(message.clone())).await;
        }
        result
    }

    async fn run_inner(
        &mut self,
        commands: &mut mpsc::Receiver<Command>,
        events: &mut mpsc::Sender<SessionEvent>,
    ) -> Result<(), String> {
        self.drain(events).await?;
        self.gather_stun(events).await?;
        let mut deadline = self.drain(events).await?;

        let channel_deadline = Instant::now() + CHANNEL_OPEN_TIMEOUT;
        let mut buf = vec![0u8; 2000];
        let mut turn_buf = vec![0u8; 2048];

        loop {
            if self.channel.is_none() && Instant::now() >= channel_deadline {
                return Err(format!(
                    "the peer connection did not open a `{CHANNEL_LABEL}` channel within {} s",
                    CHANNEL_OPEN_TIMEOUT.as_secs()
                ));
            }

            if self.channel.is_some() && !self.outgoing.is_empty() {
                deadline = self.flush(events, deadline).await?;
            }

            // Keep the allocation alive. Permissions are re-created inside.
            if let Some(turn) = self.turn.as_mut() {
                if turn.needs_refresh(Instant::now()) {
                    if let Err(error) = turn.refresh().await {
                        eprintln!("remote-agent: TURN refresh failed: {error}");
                    }
                    let pending = turn.take_pending();
                    for datagram in pending {
                        self.feed_turn_datagram(&datagram)?;
                    }
                    deadline = self.drain(events).await?;
                }
            }

            let wait = deadline.saturating_duration_since(Instant::now());
            // A picture backlog must not starve the socket: after the bounded
            // flush, wake at once so the next pass reads input/acks first.
            let flush_wait = if self.outgoing.is_empty() {
                wait
            } else {
                Duration::ZERO
            };
            let outcome = match self.turn.as_mut() {
                Some(turn) => tokio::select! {
                    command = commands.recv() => Outcome::Command(command),
                    packet = self.socket.recv_from(&mut buf) => Outcome::Packet(packet),
                    received = turn.recv_message(&mut turn_buf) => Outcome::Turn(received),
                    _ = tokio::time::sleep(flush_wait) => Outcome::Timeout,
                },
                None => tokio::select! {
                    command = commands.recv() => Outcome::Command(command),
                    packet = self.socket.recv_from(&mut buf) => Outcome::Packet(packet),
                    _ = tokio::time::sleep(flush_wait) => Outcome::Timeout,
                },
            };

            match outcome {
                Outcome::Command(None) => break,
                Outcome::Command(Some(command)) => {
                    let close = self.handle_command(command).await?;
                    deadline = self.drain(events).await?;
                    if close {
                        // Best effort: carry a queued `stop` out before leaving.
                        let _ = self.flush(events, deadline).await;
                        break;
                    }
                }
                Outcome::Packet(Ok((len, source))) => {
                    let receive = Receive::new(Protocol::Udp, source, self.local, &buf[..len])
                        .map_err(|error| format!("UDP packet from {source}: {error}"))?;
                    self.rtc
                        .handle_input(Input::Receive(Instant::now(), receive))
                        .map_err(|error| format!("WebRTC input: {error}"))?;
                    deadline = self.drain(events).await?;
                }
                Outcome::Packet(Err(error)) => {
                    return Err(format!("UDP receive: {error}"));
                }
                Outcome::Turn(Ok(())) => {
                    self.handle_turn_datagram(&turn_buf).await?;
                    deadline = self.drain(events).await?;
                }
                Outcome::Turn(Err(error)) => {
                    return Err(format!("TURN receive: {error}"));
                }
                Outcome::Timeout => {
                    self.rtc
                        .handle_input(Input::Timeout(Instant::now()))
                        .map_err(|error| format!("WebRTC timeout: {error}"))?;
                    deadline = self.drain(events).await?;
                }
            }
        }

        Ok(())
    }

    async fn handle_command(&mut self, command: Command) -> Result<bool, String> {
        match command {
            Command::SendJson(payload) => {
                let (_, chunks) = self
                    .encoder
                    .message(Kind::Json, &payload)
                    .map_err(|error| format!("chunk JSON: {error}"))?;
                self.outgoing.extend(chunks);
            }
            Command::SendPicture(frame) => {
                let (_, chunks) = self
                    .encoder
                    .message(Kind::Picture, &frame)
                    .map_err(|error| format!("chunk picture: {error}"))?;
                self.outgoing.extend(chunks);
            }
            Command::SendCamera(frame) => {
                let (_, chunks) = self
                    .encoder
                    .message(Kind::Camera, &frame)
                    .map_err(|error| format!("chunk camera: {error}"))?;
                self.outgoing.extend(chunks);
            }
            Command::RemoteCandidate(value) => {
                let text = value["candidate"].as_str().unwrap_or("");
                if text.is_empty() {
                    // An empty candidate is end-of-candidates.
                    return Ok(false);
                }
                if is_mdns_candidate(text) {
                    eprintln!("remote-agent: ignoring mDNS ICE candidate");
                    return Ok(false);
                }
                let candidate: Candidate = match serde_json::from_value(value) {
                    Ok(candidate) => candidate,
                    Err(error) => {
                        eprintln!("remote-agent: ignoring remote candidate: {error}");
                        return Ok(false);
                    }
                };
                let remote = candidate.addr();
                self.rtc.add_remote_candidate(candidate);
                // A TURN permission must exist before str0m sends a check to
                // this peer through the relay. Same address family only.
                let relayed = self
                    .relay_addr
                    .map(|relay| relay.is_ipv4() == remote.is_ipv4());
                if relayed == Some(true) {
                    if let Some(turn) = self.turn.as_mut() {
                        if let Err(error) = turn.ensure_peer(remote).await {
                            eprintln!(
                                "remote-agent: TURN permission for {remote} unavailable: {error}"
                            );
                        }
                    }
                }
                // Peer traffic that arrived during the control exchange.
                let pending = self
                    .turn
                    .as_mut()
                    .map(TurnClient::take_pending)
                    .unwrap_or_default();
                for datagram in pending {
                    self.feed_turn_datagram(&datagram)?;
                }
            }
            Command::RemoteAnswer(sdp) => {
                let pending = self
                    .pending_offer
                    .take()
                    .ok_or_else(|| "answer arrived with no pending offer".to_string())?;
                let answer = SdpAnswer::from_sdp_string(&sdp)
                    .map_err(|error| format!("answer SDP: {error}"))?;
                self.rtc
                    .sdp_api()
                    .accept_answer(pending, answer)
                    .map_err(|error| format!("accept answer: {error}"))?;
            }
            Command::Close => return Ok(true),
        }
        Ok(false)
    }

    async fn flush(
        &mut self,
        events: &mut mpsc::Sender<SessionEvent>,
        mut deadline: Instant,
    ) -> Result<Instant, String> {
        for _ in 0..FLUSH_CHUNKS_PER_TURN {
            if self.outgoing.is_empty() {
                return Ok(deadline);
            }
            let Some(id) = self.channel else {
                return Ok(deadline);
            };
            let Some(chunk) = self.outgoing.pop_front() else {
                return Ok(deadline);
            };
            let written = {
                let Some(mut channel) = self.rtc.channel(id) else {
                    self.channel = None;
                    return Ok(deadline);
                };
                channel
                    .write(true, &chunk)
                    .map_err(|error| format!("data channel write: {error}"))?
            };
            if written {
                deadline = self.drain(events).await?;
            } else {
                self.outgoing.push_front(chunk);
                return Ok(deadline);
            }
        }
        Ok(deadline)
    }

    /// Drain `poll_output` completely, sending datagrams and dispatching events.
    async fn drain(&mut self, events: &mut mpsc::Sender<SessionEvent>) -> Result<Instant, String> {
        loop {
            match self
                .rtc
                .poll_output()
                .map_err(|error| format!("WebRTC output: {error}"))?
            {
                Output::Timeout(deadline) => return Ok(deadline),
                Output::Transmit(transmit) => {
                    if self.relay_addr == Some(transmit.source) {
                        let Some(turn) = self.turn.as_mut() else {
                            continue;
                        };
                        turn.relay(transmit.destination, &transmit.contents)
                            .await
                            .map_err(|error| {
                                format!("TURN relay to {}: {error}", transmit.destination)
                            })?;
                    } else {
                        self.socket
                            .send_to(&transmit.contents, transmit.destination)
                            .await
                            .map_err(|error| {
                                format!("UDP send to {}: {error}", transmit.destination)
                            })?;
                    }
                }
                Output::Event(event) => self.handle_event(event, events).await?,
            }
        }
    }

    async fn handle_event(
        &mut self,
        event: Event,
        events: &mut mpsc::Sender<SessionEvent>,
    ) -> Result<(), String> {
        match event {
            Event::ChannelOpen(id, label) => {
                let reliable = self
                    .rtc
                    .channel(id)
                    .and_then(|channel| channel.config().cloned())
                    .map(|config| config.ordered && config.reliability == Reliability::Reliable)
                    .unwrap_or(true);
                if label == CHANNEL_LABEL && self.channel.is_none() && reliable {
                    self.channel = Some(id);
                    send(events, SessionEvent::ChannelOpen).await?;
                } else {
                    // §10.2: close any channel that is not the reliable, ordered one.
                    self.rtc.direct_api().close_data_channel(id);
                }
            }
            Event::ChannelData(data) => {
                if self.channel != Some(data.id) || !data.binary {
                    return Ok(());
                }
                match self.reassembler.push(&data.data) {
                    Ok(Some(message)) => match message.kind {
                        Kind::Json => send(events, SessionEvent::Json(message.payload)).await?,
                        Kind::Camera => send(events, SessionEvent::Camera(message.payload)).await?,
                        Kind::Picture => {
                            send(events, SessionEvent::Picture(message.payload)).await?
                        }
                    },
                    Ok(None) => {}
                    Err(error) => eprintln!("remote-agent: dropped data-channel chunk: {error}"),
                }
            }
            Event::ChannelClose(id) => {
                if self.channel == Some(id) {
                    self.channel = None;
                    send(
                        events,
                        SessionEvent::Closed("viewer closed the data channel".to_string()),
                    )
                    .await?;
                }
            }
            Event::ChannelBufferedAmountLow(_) => {
                // The run loop flushes the queue before it next waits.
            }
            Event::Connected => {
                eprintln!("remote-agent: WebRTC connected");
            }
            Event::IceConnectionStateChange(state) => {
                if state == IceConnectionState::Disconnected {
                    eprintln!("remote-agent: WebRTC ICE disconnected (waiting for recovery)");
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// Ask each usable STUN server for our server-reflexive address and trickle
    /// the result. TURN is allocated separately in [`answer`]; a `turn:` URL
    /// that could not be allocated is named once here.
    async fn gather_stun(&mut self, events: &mut mpsc::Sender<SessionEvent>) -> Result<(), String> {
        let mut requests: HashMap<TransId, SocketAddr> = HashMap::new();
        for server in &self.servers {
            for url in &server.urls {
                if is_turn_url(url) {
                    continue;
                }
                let Some(address) = stun_addr(url).await else {
                    continue;
                };
                let transaction = TransId::new();
                let request = StunMessageBuilder::new()
                    .binding()
                    .request()
                    .build(transaction);
                let mut buf = [0u8; 128];
                let len = request
                    .to_bytes(None, &mut buf, |_, _| [0u8; 20])
                    .map_err(|error| format!("STUN request: {error}"))?;
                self.socket
                    .send_to(&buf[..len], address)
                    .await
                    .map_err(|error| format!("STUN send to {address}: {error}"))?;
                requests.insert(transaction, address);
            }
        }
        if self.turn.is_none() {
            let turn = turn_urls(&self.servers);
            if !turn.is_empty() {
                eprintln!(
                    "remote-agent: no TURN relay allocated; gathering host/STUN only \
                     (relay URLs skipped: {})",
                    turn.join(", ")
                );
            }
        }
        if requests.is_empty() {
            return Ok(());
        }

        let deadline = Instant::now() + STUN_TIMEOUT;
        let mut buf = vec![0u8; 2000];
        while !requests.is_empty() {
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            let wait = deadline - now;
            let received = tokio::time::timeout(wait, self.socket.recv_from(&mut buf)).await;
            let Ok(Ok((len, _source))) = received else {
                break;
            };
            let Ok(message) = StunMessage::parse(&buf[..len]) else {
                continue;
            };
            if !message.is_successful_binding_response() {
                continue;
            }
            if requests.remove(&message.trans_id()).is_none() {
                continue;
            }
            let Some(mapped) = message.mapped_address() else {
                continue;
            };
            let Ok(candidate) = Candidate::server_reflexive(mapped, self.local, "udp") else {
                continue;
            };
            self.rtc.add_local_candidate(candidate.clone());
            self.drain(events).await?;
            let value = serde_json::to_value(&candidate)
                .map_err(|error| format!("candidate JSON: {error}"))?;
            send(events, SessionEvent::Candidate(value)).await?;
        }
        Ok(())
    }

    /// Feed a datagram the TURN server forwarded (Data indication or
    /// ChannelData) into str0m with the peer as its source and the relay
    /// allocation as its destination, so the local relayed candidate matches.
    async fn handle_turn_datagram(&mut self, datagram: &[u8]) -> Result<(), String> {
        let parsed = self
            .turn
            .as_ref()
            .and_then(|turn| turn.parse_incoming(datagram));
        if let Some((peer, payload)) = parsed {
            self.feed_peer_datagram(peer, &payload)?;
        } else if let Some(turn) = self.turn.as_mut() {
            turn.handle_control(datagram);
        }
        Ok(())
    }

    /// Feed a buffered peer datagram; used when a control exchange was in
    /// flight and could not return it through the run-loop branch.
    fn feed_turn_datagram(&mut self, datagram: &[u8]) -> Result<(), String> {
        let parsed = self
            .turn
            .as_ref()
            .and_then(|turn| turn.parse_incoming(datagram));
        if let Some((peer, payload)) = parsed {
            self.feed_peer_datagram(peer, &payload)?;
        }
        Ok(())
    }

    fn feed_peer_datagram(&mut self, peer: SocketAddr, payload: &[u8]) -> Result<(), String> {
        let Some(relay) = self.relay_addr else {
            return Ok(());
        };
        let receive = Receive::new(Protocol::Udp, peer, relay, payload)
            .map_err(|error| format!("TURN datagram from {peer}: {error}"))?;
        self.rtc
            .handle_input(Input::Receive(Instant::now(), receive))
            .map_err(|error| format!("WebRTC input: {error}"))
    }
}

enum Outcome {
    Command(Option<Command>),
    Packet(std::io::Result<(usize, SocketAddr)>),
    Turn(Result<(), crate::remote_turn::TurnError>),
    Timeout,
}

async fn send(events: &mut mpsc::Sender<SessionEvent>, event: SessionEvent) -> Result<(), String> {
    events
        .send(event)
        .await
        .map_err(|_| "the room task stopped listening".to_string())
}

/// Resolve one `stun:` URL to an address. Only `stun:` is resolved here;
/// `stuns:`, `turn:` and `turns:` are handled elsewhere.
async fn stun_addr(url: &str) -> Option<SocketAddr> {
    let rest = url.strip_prefix("stun:")?;
    let rest = rest.split('?').next().unwrap_or(rest);
    let (host, port) = split_host_port(rest).unwrap_or((rest, 3478));
    let mut addresses = tokio::net::lookup_host((host, port)).await.ok()?;
    addresses.find(SocketAddr::is_ipv4)
}

/// Resolve one parsed TURN URL, preferring IPv4.
async fn resolve_turn(url: &turn::TurnUrl) -> Option<SocketAddr> {
    let addresses: Vec<SocketAddr> = tokio::net::lookup_host((url.host.as_str(), url.port))
        .await
        .ok()?
        .collect();
    addresses
        .iter()
        .copied()
        .find(SocketAddr::is_ipv4)
        .or_else(|| addresses.first().copied())
}

/// Every usable TURN relay that comes with long-term credentials, in preference
/// order: UDP, then TCP, then TLS, and the room's order within a rank.
async fn find_turn_configs(servers: &[IceServer], options: &TurnOptions) -> Vec<turn::TurnConfig> {
    let mut found: Vec<(u8, turn::TurnConfig)> = Vec::new();
    for server in servers {
        let (Some(username), Some(credential)) =
            (server.username.as_deref(), server.credential.as_deref())
        else {
            continue;
        };
        for url in &server.urls {
            let Some(parsed) = turn::TurnUrl::parse(url) else {
                continue;
            };
            let Some(address) = resolve_turn(&parsed).await else {
                continue;
            };
            if found
                .iter()
                .any(|(_, config)| config.server == address && config.transport == parsed.transport)
            {
                continue;
            }
            found.push((
                parsed.transport.rank(),
                turn::TurnConfig {
                    server: address,
                    username: username.to_string(),
                    credential: credential.to_string(),
                    transport: parsed.transport,
                    server_name: Some(parsed.host.clone()),
                    insecure: options.insecure,
                    tls_roots: options.roots.clone(),
                    tls_pin: options.tls_pin,
                },
            ));
        }
    }
    found.sort_by_key(|(rank, _)| *rank);
    found.into_iter().map(|(_, config)| config).collect()
}

fn split_host_port(value: &str) -> Option<(&str, u16)> {
    let (host, port) = value.rsplit_once(':')?;
    if host.is_empty() {
        return None;
    }
    Some((host.trim_matches(['[', ']']), port.parse().ok()?))
}

/// Pick a local interface address by asking the OS which source it would use
/// for the first STUN or TURN server, falling back to loopback when there is no
/// route.
async fn choose_bind_addr(servers: &[IceServer]) -> SocketAddr {
    for server in servers {
        for url in &server.urls {
            let remote = if let Some(parsed) = turn::TurnUrl::parse(url) {
                resolve_turn(&parsed).await
            } else {
                stun_addr(url).await
            };
            let Some(remote) = remote else {
                continue;
            };
            if let Some(ip) = probe_local(remote) {
                return SocketAddr::new(ip, 0);
            }
        }
    }
    SocketAddr::from(([127, 0, 0, 1], 0))
}

fn probe_local(remote: SocketAddr) -> Option<IpAddr> {
    let socket = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    // UDP `connect` sends nothing; it only asks the routing table for a source.
    socket.connect(remote).ok()?;
    let ip = socket.local_addr().ok()?.ip();
    if ip.is_unspecified() { None } else { Some(ip) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn room_ice_servers_and_stun_flags_are_combined() {
        let room = vec![json!({
            "urls": ["stun:room.example:3478", "turn:turn.example:3478"],
            "username": "u",
            "credential": "c",
        })];
        let servers = ice_servers(&room, &["192.0.2.1:3478".to_string()]);
        assert_eq!(servers.len(), 2);
        assert_eq!(servers[0].urls[0], "stun:room.example:3478");
        assert_eq!(servers[0].credential.as_deref(), Some("c"));
        assert_eq!(servers[1].urls[0], "stun:192.0.2.1:3478");
    }

    #[test]
    fn the_default_stun_server_is_used_when_none_is_given() {
        let servers = ice_servers(&[], &[]);
        assert_eq!(servers.len(), 1);
        assert_eq!(servers[0].urls[0], DEFAULT_STUN);
    }

    #[test]
    fn a_string_room_ice_server_is_understood() {
        let servers = ice_servers(&[json!("stun:room.example:3478")], &[]);
        assert_eq!(servers[0].urls[0], "stun:room.example:3478");
    }

    #[test]
    fn turn_urls_are_named_and_deduplicated() {
        let room = vec![
            json!({
                "urls": ["stun:room.example:3478", "turn:relay.example:3478?transport=udp"],
                "username": "u",
                "credential": "c",
            }),
            json!("turns:relay.example:5349"),
            json!("turn:relay.example:3478?transport=udp"),
        ];
        let servers = ice_servers(&room, &["192.0.2.1:3478".to_string()]);
        assert_eq!(
            turn_urls(&servers),
            vec![
                "turn:relay.example:3478?transport=udp".to_string(),
                "turns:relay.example:5349".to_string(),
            ]
        );
    }

    #[test]
    fn turn_urls_ignores_stun_and_host_entries() {
        let servers = ice_servers(&[], &["192.0.2.1:3478".to_string()]);
        assert!(turn_urls(&servers).is_empty());
    }

    #[tokio::test]
    async fn turn_relays_are_selected_udp_then_tcp_then_tls() {
        // The room lists TLS and TCP first; UDP is still preferred, then TCP,
        // then TLS.
        let servers = vec![IceServer {
            urls: vec![
                "turns:127.0.0.1:5349".to_string(),
                "turn:127.0.0.1:3478?transport=tcp".to_string(),
                "turn:127.0.0.1:3478?transport=udp".to_string(),
            ],
            username: Some("user".to_string()),
            credential: Some("secret".to_string()),
        }];
        let configs = find_turn_configs(&servers, &TurnOptions::default()).await;
        let transports: Vec<turn::TurnTransport> =
            configs.iter().map(|config| config.transport).collect();
        assert_eq!(
            transports,
            vec![
                turn::TurnTransport::Udp,
                turn::TurnTransport::Tcp,
                turn::TurnTransport::Tls,
            ]
        );
        assert_eq!(configs[2].server_name.as_deref(), Some("127.0.0.1"));

        // A relay URL without credentials is not usable.
        let servers = vec![IceServer {
            urls: vec!["turn:127.0.0.1:3478".to_string()],
            username: None,
            credential: None,
        }];
        assert!(
            find_turn_configs(&servers, &TurnOptions::default())
                .await
                .is_empty()
        );

        // An entry that also carries STUN still yields its TURN URL once.
        let servers = vec![IceServer {
            urls: vec![
                "stun:127.0.0.1:3478".to_string(),
                "turn:127.0.0.1:3478?transport=udp".to_string(),
                "turn:127.0.0.1:3478?transport=udp".to_string(),
            ],
            username: Some("user".to_string()),
            credential: Some("secret".to_string()),
        }];
        let configs = find_turn_configs(&servers, &TurnOptions::default()).await;
        assert_eq!(configs.len(), 1);
        assert_eq!(
            configs[0].server,
            "127.0.0.1:3478".parse().expect("address")
        );
    }

    #[tokio::test]
    async fn an_offer_is_answered_with_a_data_channel_section() {
        let mut offerer = Rtc::new(Instant::now());
        offerer.add_local_candidate(
            Candidate::host("127.0.0.1:4000".parse().expect("address"), "udp").expect("candidate"),
        );
        let mut change = offerer.sdp_api();
        change.add_channel(CHANNEL_LABEL.to_string());
        let (offer, _pending) = change.apply().expect("offer");
        let offer_sdp = offer.to_sdp_string();
        assert!(offer_sdp.contains("m=application"));

        let (_session, answer_sdp) = answer(
            &offer_sdp,
            &[],
            Some("127.0.0.1:0".parse().expect("address")),
            &TurnOptions::default(),
        )
        .await
        .expect("answer");

        assert!(answer_sdp.contains("m=application"), "{answer_sdp}");
        assert!(answer_sdp.contains("webrtc-datachannel"), "{answer_sdp}");
        assert!(answer_sdp.contains("a=sctp-port"), "{answer_sdp}");
        assert!(answer_sdp.contains("a=fingerprint:sha-256"), "{answer_sdp}");
        assert!(answer_sdp.contains("127.0.0.1"), "{answer_sdp}");
    }

    #[test]
    fn an_mdns_candidate_is_recognised() {
        assert!(is_mdns_candidate(
            "candidate:1 1 udp 2113937151 3ec2c2c0-e0a2-4e51-b712-5a9f0c8280f5.local 46673 typ host"
        ));
    }

    #[test]
    fn a_literal_ip_candidate_is_not_mdns() {
        assert!(!is_mdns_candidate(
            "candidate:1 1 udp 2113937151 192.168.1.5 46673 typ host"
        ));
        assert!(!is_mdns_candidate(
            "candidate:1 1 udp 2113937151 2001:db8::1 46673 typ host"
        ));
    }
}
