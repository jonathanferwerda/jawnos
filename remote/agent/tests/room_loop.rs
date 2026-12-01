#![cfg(not(windows))]
//! A mock switch drives the real `--room` binary through the rendezvous:
//! room hello -> contract hello -> join -> welcome -> one picture -> one input
//! -> stop.
//!
//! The mock mimics the switch's relay envelope (`type`, `from`, `from_jti`,
//! `to`, `at`) and, because the deployed switch carries signaling only, it also
//! sets the proposed `data` capability described in `TRANSPORT.md`. That is what
//! lets the contract bytes cross a room in this test; the real switch does not
//! advertise it, and the agent does not send contract bytes unless it does.
//!
//! The Windows build is excluded on purpose: running it here would move the
//! real pointer and press real keys.

use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

use remote_agent::transport::decode_hex;

// The wire magic is LE 0x4D564944, so its bytes spell DIVM.
const FRAME_MAGIC: [u8; 4] = [0x44, 0x49, 0x56, 0x4D];
const AGENT_JTI: &str = "agent-jti";
const VIEWER_JTI: &str = "viewer-jti";

const WELCOME: &str = r#"{"type":"welcome","version":1,"session":"s-test","fps":15,"quality":75,"clipboard":false}"#;
const INPUT: &str = r#"{"type":"input","events":[
    {"t":"move","x":0.5,"y":0.25},
    {"t":"button","b":"left","d":1},
    {"t":"button","b":"left","d":0},
    {"t":"type","s":"hello"},
    {"t":"key","k":"ctrl+v"}
]}"#;

type Socket = tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>;

fn text(value: &str) -> Message {
    Message::Text(value.to_string().into())
}

async fn next_json(socket: &mut Socket) -> Value {
    loop {
        match socket.next().await.expect("a message").expect("a message") {
            Message::Text(text) => {
                return serde_json::from_str(&text).expect("JSON on the wire");
            }
            Message::Ping(_) | Message::Pong(_) => continue,
            other => panic!("expected JSON, got {other:?}"),
        }
    }
}

async fn next_data(socket: &mut Socket) -> Value {
    loop {
        let envelope = next_json(socket).await;
        if envelope["type"] == "data" {
            return envelope;
        }
    }
}

fn payload_of(envelope: &Value) -> Value {
    let text = envelope["payload"].as_str().expect("a text payload");
    serde_json::from_str(text).expect("contract JSON in the payload")
}

/// A relayed data envelope with the switch's stamps.
fn data(from_jti: &str, to: &str, payload: &str) -> String {
    json!({
        "type": "data",
        "from": "viewer",
        "from_jti": from_jti,
        "to": to,
        "at": 1_760_000_000,
        "encoding": "text",
        "payload": payload,
    })
    .to_string()
}

#[tokio::test]
async fn room_join_picture_input_stop() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("an address").port();

    let dir = std::env::temp_dir().join(format!("remote-agent-room-{port}"));
    std::fs::create_dir_all(&dir).expect("temp dir");
    let jpeg_path = dir.join("one.jpg");
    // looks_like_jpeg only checks the SOI; the frame is otherwise opaque here.
    std::fs::write(&jpeg_path, [0xFF, 0xD8, 0xFF, 0xD9]).expect("jpeg");

    let mut child = tokio::process::Command::new(env!("CARGO_BIN_EXE_remote-agent"))
        .args([
            "--consent=none",
            "--room",
            &format!("ws://127.0.0.1:{port}/v1/rooms/house/lobby/ws"),
            "--pass",
            "test-pass",
            "--jpeg",
            jpeg_path.to_str().expect("a path"),
        ])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn the agent");

    let server = tokio::time::timeout(Duration::from_secs(20), async {
        let (stream, _) = listener.accept().await.expect("accept the agent");
        let mut socket = tokio_tungstenite::accept_async(stream)
            .await
            .expect("WebSocket handshake");

        // The switch's room hello. `data: true` is the proposed relay capability.
        socket
            .send(text(&json!({
                "type": "hello",
                "jti": AGENT_JTI,
                "room": "house/lobby",
                "subject": Value::Null,
                "role": "resident",
                "caps": ["join", "publish_audio", "publish_video"],
                "peers": 2,
                "ice_servers": [],
                "media": {"mode": "mesh", "reason": "below_threshold"},
                "data": true,
            }).to_string()))
            .await
            .expect("room hello");

        // The agent answers with the contract hello, broadcast to the room.
        let hello = next_data(&mut socket).await;
        assert_eq!(hello["encoding"], "text");
        assert!(hello.get("to").is_none(), "hello is a room broadcast: {hello}");
        let hello = payload_of(&hello);
        assert_eq!(hello["type"], "hello");
        assert_eq!(hello["version"], 1);
        let caps = hello["caps"].as_array().expect("caps");
        assert!(caps.iter().any(|cap| cap == "jpeg"), "caps: {caps:?}");
        assert!(caps.iter().any(|cap| cap == "input"), "caps: {caps:?}");

        // The viewer is already in the room; the switch announces a later peer.
        socket
            .send(text(&json!({
                "type": "join",
                "from": "viewer",
                "from_jti": VIEWER_JTI,
                "subject": "viewer",
                "at": 1_760_000_000,
            }).to_string()))
            .await
            .expect("join");

        socket
            .send(text(&data(VIEWER_JTI, AGENT_JTI, WELCOME)))
            .await
            .expect("welcome");

        // One picture, addressed to the viewer's grant id.
        let picture = next_data(&mut socket).await;
        assert_eq!(picture["to"], VIEWER_JTI);
        assert_eq!(picture["encoding"], "hex");
        let frame = decode_hex(picture["payload"].as_str().expect("hex")).expect("hex frame");
        assert_eq!(&frame[0..4], FRAME_MAGIC.as_slice(), "frame magic");
        let seq = u32::from_le_bytes(frame[12..16].try_into().expect("seq"));
        assert_eq!(seq, 1, "first picture seq");
        assert_eq!(
            &frame[16..],
            &[0xFFu8, 0xD8, 0xFF, 0xD9][..],
            "JPEG bytes"
        );

        // One input batch, then stop.
        socket
            .send(text(&data(VIEWER_JTI, AGENT_JTI, INPUT)))
            .await
            .expect("input batch");
        socket
            .send(text(&data(VIEWER_JTI, AGENT_JTI, r#"{"type":"stop"}"#)))
            .await
            .expect("stop");

        // The agent answers stop inside the relay and then leaves with `bye`.
        let mut saw_bye = false;
        loop {
            match socket.next().await {
                Some(Ok(Message::Text(text))) => {
                    let envelope: Value = serde_json::from_str(&text).expect("JSON");
                    if envelope["type"] == "bye" {
                        saw_bye = true;
                    }
                }
                Some(Ok(Message::Close(_))) | None => break,
                Some(Ok(_)) => continue,
                Some(Err(error)) => panic!("agent read error: {error}"),
            }
        }
        assert!(saw_bye, "the agent leaves the room with bye");
    })
    .await;

    if server.is_err() {
        let _ = child.kill().await;
        let _ = child.wait().await;
        panic!("the room loop did not finish within 20 s");
    }

    let output = tokio::time::timeout(Duration::from_secs(10), child.wait_with_output())
        .await
        .expect("the agent did not exit after stop")
        .expect("wait for the agent");
    assert!(
        output.status.success(),
        "agent failed: {}\n{}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("room house/lobby joined"),
        "the agent should report the room hello:\n{stderr}"
    );
    assert!(
        stderr.contains("peer joined viewer"),
        "the agent should follow the room's join:\n{stderr}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
