#![cfg(not(windows))]
//! A mock switch sends a viewer's `offer` and the real `--room` binary answers
//! it on the room socket with an `answer` envelope carrying an SDP
//! `application`/`webrtc-datachannel` section. No browser is driven here; the
//! peer-to-peer data path is `tests/webrtc_loop.rs`.

use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use str0m::{Candidate, Rtc};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

type Socket = tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>;

const AGENT_JTI: &str = "agent-jti";
const VIEWER_JTI: &str = "viewer-jti";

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

#[tokio::test]
async fn a_switch_offer_is_answered_with_a_data_channel_sdp() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("an address").port();

    let mut child = tokio::process::Command::new(env!("CARGO_BIN_EXE_remote-agent"))
        .args([
            "--consent=none",
            "--room",
            &format!("ws://127.0.0.1:{port}/v1/rooms/house/lobby/ws"),
            "--pass",
            "test-pass",
            "--stun",
            "127.0.0.1:3478",
        ])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn the agent");

    // A viewer SDP with one application m-line and a data channel.
    let mut viewer = Rtc::new(Instant::now());
    viewer.add_local_candidate(
        Candidate::host("127.0.0.1:4000".parse().expect("address"), "udp").expect("candidate"),
    );
    let mut change = viewer.sdp_api();
    change.add_channel("jawnos-remote".to_string());
    let (offer, _pending) = change.apply().expect("offer");

    let server = tokio::time::timeout(Duration::from_secs(20), async {
        let (stream, _) = listener.accept().await.expect("accept the agent");
        let mut socket = tokio_tungstenite::accept_async(stream)
            .await
            .expect("WebSocket handshake");

        socket
            .send(text(
                &json!({
                    "type": "hello",
                    "jti": AGENT_JTI,
                    "room": "house/lobby",
                    "subject": Value::Null,
                    "role": "resident",
                    "caps": ["join"],
                    "peers": 1,
                    "ice_servers": [],
                    "media": {"mode": "mesh", "reason": "below_threshold"},
                })
                .to_string(),
            ))
            .await
            .expect("room hello");

        socket
            .send(text(
                &json!({
                    "type": "offer",
                    "from": "viewer",
                    "from_jti": VIEWER_JTI,
                    "at": 1_760_000_000,
                    "sdp": offer.to_sdp_string(),
                })
                .to_string(),
            ))
            .await
            .expect("offer");

        let answer = loop {
            let envelope = next_json(&mut socket).await;
            if envelope["type"] == "answer" {
                break envelope;
            }
        };
        assert_eq!(answer["to"], VIEWER_JTI);
        let sdp = answer["sdp"].as_str().expect("answer SDP");
        assert!(sdp.contains("m=application"), "{sdp}");
        assert!(sdp.contains("webrtc-datachannel"), "{sdp}");
        assert!(sdp.contains("a=sctp-port"), "{sdp}");

        socket
            .send(text(&json!({"type": "bye"}).to_string()))
            .await
            .expect("bye");
        while let Some(Ok(message)) = socket.next().await {
            if matches!(message, Message::Close(_)) {
                break;
            }
        }
    })
    .await;

    if server.is_err() {
        let _ = child.kill().await;
        let _ = child.wait().await;
        panic!("the offer exchange did not finish within 20 s");
    }

    let output = tokio::time::timeout(Duration::from_secs(10), child.wait_with_output())
        .await
        .expect("the agent did not exit after bye")
        .expect("wait for the agent");
    assert!(
        output.status.success(),
        "agent failed: {}\n{}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("answered WebRTC offer from viewer-jti"),
        "the agent should report answering the offer:\n{stderr}"
    );
}

/// The House revokes the pass once the agent's contract hello arrives, and the
/// switch then closes the signaling socket. The desktop is already on the data
/// channel, so that close must not end the agent's session.
#[tokio::test]
async fn a_room_close_after_the_answer_keeps_the_session() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("an address").port();

    let mut child = tokio::process::Command::new(env!("CARGO_BIN_EXE_remote-agent"))
        .args([
            "--consent=none",
            "--room",
            &format!("ws://127.0.0.1:{port}/v1/rooms/house/lobby/ws"),
            "--pass",
            "test-pass",
            "--stun",
            "127.0.0.1:3478",
        ])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .expect("spawn the agent");

    let mut viewer = Rtc::new(Instant::now());
    viewer.add_local_candidate(
        Candidate::host("127.0.0.1:4001".parse().expect("address"), "udp").expect("candidate"),
    );
    let mut change = viewer.sdp_api();
    change.add_channel("jawnos-remote".to_string());
    let (offer, _pending) = change.apply().expect("offer");

    let exchange = tokio::time::timeout(Duration::from_secs(20), async {
        let (stream, _) = listener.accept().await.expect("accept the agent");
        let mut socket = tokio_tungstenite::accept_async(stream)
            .await
            .expect("WebSocket handshake");
        socket
            .send(text(
                &json!({
                    "type": "hello",
                    "jti": AGENT_JTI,
                    "room": "house/lobby",
                    "subject": Value::Null,
                    "role": "resident",
                    "caps": ["join"],
                    "peers": 1,
                    "ice_servers": [],
                    "media": {"mode": "mesh", "reason": "below_threshold"},
                })
                .to_string(),
            ))
            .await
            .expect("room hello");
        socket
            .send(text(
                &json!({
                    "type": "offer",
                    "from": "viewer",
                    "from_jti": VIEWER_JTI,
                    "at": 1_760_000_000,
                    "sdp": offer.to_sdp_string(),
                })
                .to_string(),
            ))
            .await
            .expect("offer");
        loop {
            let envelope = next_json(&mut socket).await;
            if envelope["type"] == "answer" {
                break;
            }
        }
        socket.close(None).await.expect("close the room socket");
    })
    .await;

    assert!(
        exchange.is_ok(),
        "the offer exchange did not finish within 20 s"
    );
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(
        child.try_wait().expect("inspect the agent").is_none(),
        "the agent exited when the room socket closed; the data channel still carried the session"
    );

    let _ = child.kill().await;
    let _ = child.wait().await;
}
