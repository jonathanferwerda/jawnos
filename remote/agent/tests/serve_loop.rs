#![cfg(not(windows))]
//! A loopback viewer drives the real `--serve` binary through the contract:
//! hello -> welcome -> one picture -> one input batch -> stop.
//!
//! On this host the injector is a no-op, so the test proves the wire and the
//! lifecycle, not SendInput. The Windows build is excluded on purpose: running
//! it here would move the real pointer and press real keys.

use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

// The wire magic is LE 0x4D564944, so its bytes spell DIVM.
const FRAME_MAGIC: [u8; 4] = [0x44, 0x49, 0x56, 0x4D];
const WELCOME: &str =
    r#"{"type":"welcome","version":1,"session":"test","fps":15,"quality":75,"clipboard":false}"#;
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

async fn next_text(socket: &mut Socket) -> serde_json::Value {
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
async fn serve_loop_hello_picture_input_stop() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("an address").port();

    let dir = std::env::temp_dir().join(format!("remote-agent-serve-{port}"));
    std::fs::create_dir_all(&dir).expect("temp dir");
    let jpeg_path = dir.join("one.jpg");
    // looks_like_jpeg only checks the SOI; the frame is otherwise opaque here.
    std::fs::write(&jpeg_path, [0xFF, 0xD8, 0xFF, 0xD9]).expect("jpeg");

    let mut child = tokio::process::Command::new(env!("CARGO_BIN_EXE_remote-agent"))
        .args([
            "--consent=none",
            "--serve",
            "--url",
            &format!("ws://127.0.0.1:{port}/"),
            "--grant",
            "test-grant",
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

        let hello = next_text(&mut socket).await;
        assert_eq!(hello["type"], "hello");
        assert_eq!(hello["version"], 1);
        let caps = hello["caps"].as_array().expect("caps");
        assert!(caps.iter().any(|cap| cap == "jpeg"), "caps: {caps:?}");
        assert!(caps.iter().any(|cap| cap == "input"), "caps: {caps:?}");

        socket.send(text(WELCOME)).await.expect("welcome");

        let frame = loop {
            match socket.next().await.expect("a frame").expect("a frame") {
                Message::Binary(bytes) => break bytes,
                Message::Text(_) | Message::Ping(_) | Message::Pong(_) => continue,
                other => panic!("expected a picture, got {other:?}"),
            }
        };
        assert_eq!(&frame[0..4], FRAME_MAGIC.as_slice(), "frame magic");
        let seq = u32::from_le_bytes(frame[12..16].try_into().expect("seq"));
        assert_eq!(seq, 1, "first picture seq");
        assert_eq!(
            &frame[16..],
            &[0xFFu8, 0xD8, 0xFF, 0xD9][..],
            "JPEG bytes"
        );

        socket.send(text(INPUT)).await.expect("input batch");
        socket.send(text(r#"{"type":"stop"}"#)).await.expect("stop");

        while let Some(message) = socket.next().await {
            if matches!(message.expect("a message"), Message::Close(_)) {
                break;
            }
        }
    })
    .await;

    if server.is_err() {
        let _ = child.kill().await;
        let _ = child.wait().await;
        panic!("the serve loop did not finish within 20 s");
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

    let _ = std::fs::remove_dir_all(&dir);
}
