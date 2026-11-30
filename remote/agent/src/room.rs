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
//! What this module does today is what the switch actually carries: it joins
//! the room with the bearer pass, prints the room `hello`, follows `join`/
//! `leave`, and leaves with `bye`. When a switch advertises a data path
//! (`hello.data == true`, or `"data"` in `hello.caps`) — the proposed minimal
//! extension in `TRANSPORT.md` — it runs the contract over that relay. The
//! deployed switch does not advertise it, so against production this is a
//! correct signaling participant and nothing more. That limitation is reported
//! on stderr, not hidden.
//!
//! Token and presence are deliberately not attempted. Both are house-signed
//! (`Junderground.Auth.verify/2`), and this endpoint has no house key; the
//! switch's room socket, however, verifies a `JG1` token without checking its
//! `kind` (`rooms.ex` `verify_grant_token/1`), so the pass itself is accepted as
//! the grant. See `TRANSPORT.md` for the exact evidence.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::Message;

use crate::protocol::{
    build_frame, looks_like_jpeg, parse_batch, AgentInfo, BatchError, Hello, InputEvent, Screen,
    MAX_PICTURE_BYTES,
};
use crate::transport::{encode_hex, require_tls_for_remote, with_grant};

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

    fn apply(&mut self, _event: &InputEvent) {}

    fn release(&mut self) {}
}

type Socket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

const HELLO_TIMEOUT: Duration = Duration::from_secs(10);
const WELCOME_TIMEOUT: Duration = Duration::from_secs(10);
/// The switch itself drops an idle socket at 120 s (`ws_idle_timeout`), so the
/// agent does not need a shorter one.
const IDLE_TIMEOUT: Duration = Duration::from_secs(120);

struct RoomHello {
    jti: String,
    room: String,
    subject: Option<String>,
    role: String,
    peers: u64,
    media: Option<String>,
    data: bool,
}

/// Join one switch room and run the contract if the room advertises a data path.
pub async fn run(url: String, grant: String, jpeg: Option<PathBuf>) -> Result<(), String> {
    #[cfg(windows)]
    crate::windows::make_dpi_aware();
    require_tls_for_remote(&url)?;
    let target = with_grant(&url, &grant);

    let started = Instant::now();
    let (mut socket, _response) = tokio::time::timeout(
        Duration::from_secs(15),
        tokio_tungstenite::connect_async(target.as_str()),
    )
    .await
    .map_err(|_| format!("connect {url}: timed out"))?
    .map_err(|error| format!("connect {url}: {error}"))?;

    let hello = wait_room_hello(&mut socket).await?;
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

    let mut injector = Injector::new();
    let mut viewer: Option<String> = None;
    let mut contract_started = false;

    if hello.data {
        let (width, height) = screen_size();
        let contract = contract_hello(&machine_name(), width, height);
        let text =
            serde_json::to_string(&contract).map_err(|error| format!("hello JSON: {error}"))?;
        send_data_text(&mut socket, None, &text).await?;
        eprintln!("remote-agent: contract hello sent over the room's data relay");
    } else {
        eprintln!(
            "remote-agent: the switch room relays signaling only (offer/answer/ice/bye/video/\
             broadcast, text, <= 32 KiB); no data path is advertised, so the desktop contract \
             cannot run over this room. See TRANSPORT.md."
        );
    }

    // A data room must hear the contract welcome quickly; an idle signaling
    // room uses the switch's own 120 s idle timeout.
    let mut wait = if hello.data {
        WELCOME_TIMEOUT
    } else {
        IDLE_TIMEOUT
    };

    let stop_reason = loop {
        let next = tokio::time::timeout(wait, socket.next()).await;
        let message = match next {
            Err(_) if wait == WELCOME_TIMEOUT => break "no contract welcome within 10 s",
            Err(_) => break "no traffic for 120 s",
            Ok(None) => break "connection closed",
            Ok(Some(Err(error))) => return Err(format!("read: {error}")),
            Ok(Some(Ok(message))) => message,
        };

        match message {
            Message::Text(text) => {
                let value: Value = match serde_json::from_str(&text) {
                    Ok(value) => value,
                    Err(_) => continue,
                };
                match value["type"].as_str().unwrap_or("") {
                    "hello" => {}
                    "join" => {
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
                    }
                    // The relay's signaling vocabulary. This build has no
                    // WebRTC peer, so it observes but cannot answer; a real
                    // data channel is the House-side path in TRANSPORT.md.
                    "offer" | "answer" | "ice" => {
                        eprintln!(
                            "remote-agent: signaling {} from {} (no WebRTC peer in this build)",
                            value["type"].as_str().unwrap_or("?"),
                            value["from_jti"].as_str().unwrap_or("?")
                        );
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
                                    wait = IDLE_TIMEOUT;
                                    eprintln!(
                                        "remote-agent: session {} — viewer quality {}, fps {}",
                                        contract["session"].as_str().unwrap_or("?"),
                                        contract["quality"].as_u64().unwrap_or(0),
                                        contract["fps"].as_u64().unwrap_or(0)
                                    );
                                    if let Some(path) = jpeg.as_deref() {
                                        send_picture(&mut socket, path, &from, started).await?;
                                    }
                                }
                            }
                            "input" => {
                                handle_input(payload, &mut socket, &mut injector, &from).await?;
                            }
                            "stop" => {
                                let _ = send_data_text(&mut socket, Some(&from), r#"{"type":"stop"}"#)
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
            Message::Close(_) => break "switch closed",
            _ => {}
        }
    };

    injector.release();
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
                                    .map(|caps| {
                                        caps.iter().any(|cap| cap.as_str() == Some("data"))
                                    })
                                    .unwrap_or(false);
                            return Ok(RoomHello {
                                jti: value["jti"].as_str().unwrap_or("").to_string(),
                                room: value["room"].as_str().unwrap_or("").to_string(),
                                subject: value["subject"].as_str().map(str::to_string),
                                role: value["role"].as_str().unwrap_or("guest").to_string(),
                                peers: value["peers"].as_u64().unwrap_or(0),
                                media: value["media"]["mode"].as_str().map(str::to_string),
                                data,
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
    let frame = build_frame(media, 1, &bytes);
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
        "remote-agent: picture seq=1 media={media:.3}s {} bytes over the data relay",
        bytes.len()
    );
    Ok(())
}

async fn handle_input(
    text: &str,
    socket: &mut Socket,
    injector: &mut Injector,
    to: &str,
) -> Result<(), String> {
    match parse_batch(text) {
        Ok(events) => {
            for event in &events {
                match event {
                    InputEvent::ClipboardGet => {
                        send_data_text(
                            socket,
                            Some(to),
                            r#"{"type":"clipboard","kind":"error","error":"clipboard is not available in this build"}"#,
                        )
                        .await?;
                    }
                    InputEvent::ClipboardSet { .. } | InputEvent::Paste { .. } => {
                        send_data_text(
                            socket,
                            Some(to),
                            r#"{"type":"error","code":"unsupported","message":"clipboard is not available in this build"}"#,
                        )
                        .await?;
                    }
                    _ => injector.apply(event),
                }
            }
        }
        Err(BatchError::TooLarge) | Err(BatchError::TooManyEvents) => {
            send_data_text(
                socket,
                Some(to),
                r#"{"type":"error","code":"too_large","message":"input batch rejected"}"#,
            )
            .await?;
        }
        Err(BatchError::Malformed) => {
            send_data_text(
                socket,
                Some(to),
                r#"{"type":"error","code":"internal","message":"malformed input batch"}"#,
            )
            .await?;
        }
        Err(BatchError::NotInput) => {}
    }
    Ok(())
}

fn parse_object(text: &str) -> Option<Value> {
    let value: Value = serde_json::from_str(text).ok()?;
    value.is_object().then_some(value)
}

fn contract_hello(name: &str, width: u32, height: u32) -> Hello {
    Hello::new(
        AgentInfo {
            id: agent_id(name),
            name: name.to_string(),
            os: "windows".to_string(),
            arch: std::env::consts::ARCH.to_string(),
        },
        Screen::new(width, height),
        15,
    )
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
        assert_eq!(decode_hex(envelope["payload"].as_str().unwrap()).unwrap(), [0, 255]);
    }

    #[test]
    fn a_contract_hello_names_the_input_and_picture_caps() {
        let hello = contract_hello("Room-PC", 1920, 1080);
        assert_eq!(hello.kind, "hello");
        assert!(hello.caps.iter().any(|cap| cap == "jpeg"));
        assert!(hello.caps.iter().any(|cap| cap == "input"));
    }
}
