//! The WebRTC data-channel transport for `--room` (§10).
//!
//! The switch relays only `offer`/`answer`/`ice`/`bye`/`video`/`broadcast`, so
//! the desktop contract rides a peer-to-peer data channel instead. This module
//! is the agent half: it answers the viewer's offer with `str0m`, accepts the
//! reliable, ordered channel labelled [`CHANNEL_LABEL`], and carries the
//! `JRC1` envelope from [`crate::chunk`] over it.
//!
//! `str0m` is sans-I/O. One task owns the `Rtc` and the UDP socket, because the
//! library requires every mutation to be followed by a complete drain of
//! `poll_output` before the next mutation. The room task talks to it over two
//! channels: commands in, events out.

use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

use serde_json::Value;
use str0m::change::SdpOffer;
use str0m::channel::{ChannelId, Reliability};
use str0m::ice::{StunMessage, StunMessageBuilder, TransId};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;

use crate::chunk::{Encoder, Kind, Reassembler};

/// The one channel the agent accepts (§10.2).
pub const CHANNEL_LABEL: &str = "jawnos-remote";
/// A public STUN server is the v1 default (§10.1).
pub const DEFAULT_STUN: &str = "stun:stun.l.google.com:19302";
/// The viewer abandons a peer connection whose channel has not opened (§10.2).
const CHANNEL_OPEN_TIMEOUT: Duration = Duration::from_secs(15);
/// How long STUN gathering may delay the run loop.
const STUN_TIMEOUT: Duration = Duration::from_secs(2);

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
    /// One trickled candidate object from the viewer.
    RemoteCandidate(Value),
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
/// str0m 0.26 is sans-I/O and performs no TURN allocation (`Turn` is `:x:` in
/// its feature table), so the agent cannot turn these URLs into relay
/// candidates. The run loop names them once instead of failing silently: an
/// operator can then tell a direct-path failure from a room that offered only a
/// relay, and the room socket never has to carry an opaque error. URLs are
/// logged, never the credentials beside them.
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

/// Answer a viewer offer and return the session plus its SDP answer.
///
/// `bind` exists for tests; production discovers the local interface address
/// from the first reachable STUN server and falls back to loopback.
pub async fn answer(
    offer_sdp: &str,
    servers: &[IceServer],
    bind: Option<SocketAddr>,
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
            channel: None,
            encoder: Encoder::new(),
            reassembler: Reassembler::new(),
            outgoing: std::collections::VecDeque::new(),
        },
        answer_sdp,
    ))
}

/// One answered peer connection and the UDP socket that carries it.
pub struct Session {
    rtc: Rtc,
    socket: UdpSocket,
    local: SocketAddr,
    servers: Vec<IceServer>,
    channel: Option<ChannelId>,
    encoder: Encoder,
    reassembler: Reassembler,
    outgoing: std::collections::VecDeque<Vec<u8>>,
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

            let wait = deadline.saturating_duration_since(Instant::now());
            let outcome = tokio::select! {
                command = commands.recv() => Outcome::Command(command),
                packet = self.socket.recv_from(&mut buf) => Outcome::Packet(packet),
                _ = tokio::time::sleep(wait) => Outcome::Timeout,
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
            Command::RemoteCandidate(value) => {
                let text = value["candidate"].as_str().unwrap_or("");
                if text.is_empty() {
                    // An empty candidate is end-of-candidates.
                    return Ok(false);
                }
                let candidate: Candidate = serde_json::from_value(value)
                    .map_err(|error| format!("remote candidate: {error}"))?;
                self.rtc.add_remote_candidate(candidate);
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
        while !self.outgoing.is_empty() {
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
                    self.socket
                        .send_to(&transmit.contents, transmit.destination)
                        .await
                        .map_err(|error| {
                            format!("UDP send to {}: {error}", transmit.destination)
                        })?;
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
                    Ok(Some(message)) => {
                        if message.kind == Kind::Json {
                            send(events, SessionEvent::Json(message.payload)).await?;
                        }
                    }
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
    /// the result. TURN allocation is not supported by str0m 0.26, so `turn:`
    /// and `turns:` URLs are skipped and named once (v1 has no relay fallback,
    /// §10.1).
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
        let turn = turn_urls(&self.servers);
        if !turn.is_empty() {
            eprintln!(
                "remote-agent: TURN is unavailable with str0m 0.26 (no relay allocation); \
                 gathering host/STUN only, so a symmetric-NAT session cannot relay (v1 has no \
                 relay fallback); skipped {}",
                turn.join(", ")
            );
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
}

enum Outcome {
    Command(Option<Command>),
    Packet(std::io::Result<(usize, SocketAddr)>),
    Timeout,
}

async fn send(events: &mut mpsc::Sender<SessionEvent>, event: SessionEvent) -> Result<(), String> {
    events
        .send(event)
        .await
        .map_err(|_| "the room task stopped listening".to_string())
}

/// Resolve one `stun:` URL to an address. `stuns:`, `turn:` and `turns:` are
/// skipped: str0m has no TLS-TURN or TURN allocation.
async fn stun_addr(url: &str) -> Option<SocketAddr> {
    let rest = url.strip_prefix("stun:")?;
    let rest = rest.split('?').next().unwrap_or(rest);
    let (host, port) = split_host_port(rest).unwrap_or((rest, 3478));
    let mut addresses = tokio::net::lookup_host((host, port)).await.ok()?;
    addresses.find(SocketAddr::is_ipv4)
}

fn split_host_port(value: &str) -> Option<(&str, u16)> {
    let (host, port) = value.rsplit_once(':')?;
    if host.is_empty() {
        return None;
    }
    Some((host.trim_matches(['[', ']']), port.parse().ok()?))
}

/// Pick a local interface address by asking the OS which source it would use
/// for the first STUN server, falling back to loopback when there is no route.
async fn choose_bind_addr(servers: &[IceServer]) -> SocketAddr {
    for server in servers {
        for url in &server.urls {
            let Some(remote) = stun_addr(url).await else {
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
        )
        .await
        .expect("answer");

        assert!(answer_sdp.contains("m=application"), "{answer_sdp}");
        assert!(answer_sdp.contains("webrtc-datachannel"), "{answer_sdp}");
        assert!(answer_sdp.contains("a=sctp-port"), "{answer_sdp}");
        assert!(answer_sdp.contains("a=fingerprint:sha-256"), "{answer_sdp}");
        assert!(answer_sdp.contains("127.0.0.1"), "{answer_sdp}");
    }
}
