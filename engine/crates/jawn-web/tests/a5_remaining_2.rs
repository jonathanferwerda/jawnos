//! A5 remaining slices: WebAuthn attestation breadth, fetch streaming, HTTP
//! proxy, HTTP/2 framing and WebSocket permessage-deflate.
//!
//! Run with `cargo test -p jawn-web`.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

use jawn_web::{
    client_preface, compress_permessage_deflate, decompress_permessage_deflate, parse_permessage_deflate,
    settings_frame, CookieJar, HeaderMap, Http2Connection, Http2Frame, HttpRequest, HttpResponse,
    NetError, Network, ProxyTransport, RequestInit, Transport, WebAuthn, WebAuthnError,
};

fn response(status: u16, headers: &[(&str, &str)], body: &[u8]) -> HttpResponse {
    let mut map = HeaderMap::new();
    for (name, value) in headers {
        map.append(name, value);
    }
    HttpResponse {
        status,
        status_text: "OK".to_string(),
        headers: map,
        body: body.to_vec(),
        url: String::new(),
        from_cache: false,
    }
}

#[test]
fn web_authn_counter_rollback_is_rejected() {
    let store = WebAuthn::new();
    let challenge = "Y2hhbGxlbmdlMTIzNDU2";
    let created = store
        .register("https://app.test/", "app.test", challenge, "user")
        .unwrap();
    assert_eq!(
        store
            .authenticate_with_counter("https://app.test/", &created.id, challenge, 7)
            .unwrap()
            .sign_count,
        7
    );
    assert!(matches!(
        store.authenticate_with_counter("https://app.test/", &created.id, challenge, 3),
        Err(WebAuthnError::CounterRollback { .. })
    ));
    assert_eq!(
        store
            .authenticate("https://app.test/", &created.id, challenge)
            .unwrap()
            .sign_count,
        8
    );
}

#[test]
fn http2_frames_and_settings_round_trip() {
    let mut connection = Http2Connection::new();
    let stream = connection.open_stream().unwrap();
    assert_eq!(stream, 1);
    let frame = settings_frame(&[(0x5, 16_384)]).unwrap();
    let wire = frame.encode().unwrap();
    let (decoded, used) = Http2Frame::decode(&wire).unwrap().unwrap();
    assert_eq!(used, wire.len());
    assert_eq!(connection.apply_settings(&decoded).unwrap(), vec![(0x5, 16_384)]);
    let headers = connection.headers(stream, b"block".to_vec()).unwrap();
    let wire = headers.encode().unwrap();
    let (round_trip, _) = Http2Frame::decode(&wire).unwrap().unwrap();
    assert_eq!(round_trip, headers);
    let preface = client_preface().unwrap();
    assert!(preface.starts_with(jawn_web::HTTP2_PREFACE));
}

struct StreamingTransport {
    chunks: Vec<Vec<u8>>,
}

impl Transport for StreamingTransport {
    fn send(&mut self, _request: &HttpRequest) -> Result<HttpResponse, NetError> {
        Err(NetError::Transport("streaming only".to_string()))
    }

    fn send_stream(
        &mut self,
        request: &HttpRequest,
        on_chunk: &mut dyn FnMut(&[u8]),
    ) -> Result<HttpResponse, NetError> {
        let mut body = Vec::new();
        for chunk in &self.chunks {
            on_chunk(chunk);
            body.extend_from_slice(chunk);
        }
        Ok(HttpResponse {
            status: 200,
            status_text: "OK".to_string(),
            headers: HeaderMap::new(),
            body,
            url: request.url.clone(),
            from_cache: false,
        })
    }
}

#[test]
fn fetch_streams_chunks_and_proxy_uses_absolute_form() {
    let network = Network::with_transport(StreamingTransport {
        chunks: vec![b"a".to_vec(), b"b".to_vec(), b"c".to_vec()],
    });
    let cookies = CookieJar::new();
    let mut seen = Vec::new();
    let streamed = network
        .fetch_stream(
            "https://app.test/page",
            "/stream",
            &RequestInit::default(),
            &cookies,
            100,
            |chunk| seen.push(chunk.to_vec()),
        )
        .unwrap();
    assert_eq!(seen, vec![b"a".to_vec(), b"b".to_vec(), b"c".to_vec()]);
    assert_eq!(streamed.text(), "abc");

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let seen_request = Arc::new(Mutex::new(String::new()));
    let seen_thread = Arc::clone(&seen_request);
    let handle = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0u8; 4096];
        let count = stream.read(&mut buffer).unwrap();
        *seen_thread.lock().unwrap() = String::from_utf8_lossy(&buffer[..count]).into_owned();
        let wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
        stream.write_all(wire.as_bytes()).unwrap();
    });
    let proxied = Network::with_proxy(&format!("http://{address}")).unwrap();
    let response = proxied
        .fetch(
            "http://example.com/page",
            "/path",
            &RequestInit::default(),
            &cookies,
            100,
        )
        .unwrap();
    assert_eq!(response.text(), "ok");
    handle.join().unwrap();
    assert!(seen_request
        .lock()
        .unwrap()
        .starts_with("GET http://example.com/path HTTP/1.1\r\n"));
    assert!(ProxyTransport::new("https://proxy.test").is_err());
}

#[test]
fn websocket_permessage_deflate_round_trips() {
    let extension = parse_permessage_deflate(
        "permessage-deflate; server_no_context_takeover; client_max_window_bits=12",
    )
    .unwrap();
    assert!(extension.server_no_context_takeover);
    assert_eq!(extension.client_max_window_bits, Some(12));
    let mut extra = HeaderMap::new();
    extra.insert("sec-websocket-extensions", "permessage-deflate");
    let request = jawn_web::handshake_request_with_headers(
        "ws://example.com/ws",
        "key",
        &extra,
    )
    .unwrap();
    assert_eq!(
        request.headers.get("sec-websocket-extensions"),
        Some("permessage-deflate")
    );
    let data = b"permessage-deflate payload".repeat(8);
    let compressed = compress_permessage_deflate(&data).unwrap();
    assert_eq!(
        decompress_permessage_deflate(&compressed, 1024).unwrap(),
        data
    );
    assert!(decompress_permessage_deflate(&compressed, 4).is_err());
}
