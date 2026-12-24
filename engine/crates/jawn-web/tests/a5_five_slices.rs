//! A5 next five slices: HTTP content-encoding decoding, fetch request options
//! and binary response bodies, `navigator.sendBeacon`, Cache Storage
//! persistence and `TextDecoder` windows-1252/UTF-16 support.
//!
//! Run with `cargo test -p jawn-web` (the crate tests run by
//! `t/2105-jawn-web-engine.t`).

use jawn_web::{
    base64_decode, text_decode, CacheStorage, CookieJar, Credentials, HeaderMap, HostFunction,
    HttpResponse, JsError, JsRuntime, JsValue, Network, RequestInit, ScriptedTransport,
};

/// A dependency-free test runtime: records installed shims and runs registered
/// host functions for `call_global`.
struct RecordingRuntime {
    evals: Vec<String>,
    host: Vec<(String, HostFunction)>,
}

impl RecordingRuntime {
    fn new() -> RecordingRuntime {
        RecordingRuntime {
            evals: Vec::new(),
            host: Vec::new(),
        }
    }
}

impl JsRuntime for RecordingRuntime {
    fn name(&self) -> &str {
        "recording"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.evals.push(source.trim().to_string());
        Ok(JsValue::Undefined)
    }

    fn define_host_function(
        &mut self,
        name: &str,
        func: HostFunction,
    ) -> Result<(), JsError> {
        self.host.push((name.to_string(), func));
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        let index = self
            .host
            .iter()
            .position(|(key, _)| key == name)
            .ok_or_else(|| JsError::new(format!("unknown host function: {name}")))?;
        (self.host[index].1)(args)
    }

    fn drain_jobs(&mut self) -> Result<(), JsError> {
        Ok(())
    }
}

fn response(status: u16, headers: &[(&str, &str)], body: Vec<u8>) -> HttpResponse {
    let mut map = HeaderMap::new();
    for (name, value) in headers {
        map.append(name, value);
    }
    HttpResponse {
        status,
        status_text: "OK".to_string(),
        headers: map,
        body,
        url: String::new(),
        from_cache: false,
    }
}

/// gzip.compress(b"hello compressed world", mtime=0)
fn gzip_hello() -> Vec<u8> {
    vec![
        31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 203, 72, 205, 201, 201, 87, 72, 206, 207, 45, 40, 74,
        45, 46, 78, 77, 81, 40, 207, 47, 202, 73, 1, 0, 161, 45, 148, 83, 22, 0, 0, 0,
    ]
}

#[test]
fn gzip_responses_are_decoded_and_headers_dropped_before_the_page() {
    let transport = ScriptedTransport::new(vec![Ok(response(
        200,
        &[
            ("content-encoding", "gzip"),
            ("content-length", "46"),
            ("content-type", "text/plain"),
        ],
        gzip_hello(),
    ))]);
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    let response = network
        .fetch(
            "https://example.com/app",
            "/hello",
            &RequestInit::default(),
            &cookies,
            100,
        )
        .unwrap();
    assert_eq!(response.text(), "hello compressed world");
    assert_eq!(response.headers.get("content-encoding"), None);
    assert_eq!(response.headers.get("content-length"), None);
    assert_eq!(response.headers.get("content-type"), Some("text/plain"));
    assert_eq!(
        requests.lock().unwrap()[0].headers.get("accept-encoding"),
        Some("gzip, deflate")
    );
}

#[test]
fn a_corrupt_gzip_body_is_a_content_encoding_error() {
    let mut body = gzip_hello();
    let last = body.len() - 6;
    body[last] ^= 0xff;
    let transport = ScriptedTransport::new(vec![Ok(response(
        200,
        &[("content-encoding", "gzip")],
        body,
    ))]);
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    let error = network
        .fetch(
            "https://example.com/app",
            "/hello",
            &RequestInit::default(),
            &cookies,
            100,
        )
        .unwrap_err();
    assert!(
        error.to_string().contains("CRC-32"),
        "unexpected error: {error}"
    );
}

#[test]
fn fetch_host_function_maps_credentials_mode_and_redirect_options() {
    let transport = ScriptedTransport::new(vec![
        Ok(response(200, &[], b"ok".to_vec())),
        Ok(response(
            200,
            &[
                ("access-control-allow-origin", "https://app.test"),
                ("access-control-allow-credentials", "true"),
            ],
            b"ok".to_vec(),
        )),
        Ok(response(200, &[], b"ok".to_vec())),
    ]);
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    cookies
        .store_set_cookie("https://app.test/", "own=1; Path=/", 100)
        .unwrap();
    cookies
        .store_set_cookie("https://api.test/", "sid=1; SameSite=None; Secure; Path=/", 100)
        .unwrap();
    let mut runtime = RecordingRuntime::new();
    network
        .install_host_functions("https://app.test/app", &cookies, &mut runtime)
        .unwrap();
    let shim = runtime
        .evals
        .iter()
        .find(|script| script.contains("globalThis.fetch"))
        .unwrap();
    for needle in [
        "AbortController",
        "AbortSignal",
        "sendBeacon",
        "arrayBuffer",
        "blob",
        "__jawn_fetch_body_b64",
    ] {
        assert!(shim.contains(needle), "{needle} missing from the fetch shim");
    }
    // Same-origin fetch with credentials "include" sends the cookie.
    runtime
        .call_global(
            "__jawn_fetch",
            &[
                "GET".into(),
                "https://app.test/x".into(),
                "".into(),
                "include".into(),
                "cors".into(),
                "follow".into(),
            ],
        )
        .unwrap();
    // Cross-origin include succeeds only with an exact ACAO + credentials header.
    runtime
        .call_global(
            "__jawn_fetch",
            &[
                "GET".into(),
                "https://api.test/x".into(),
                "".into(),
                "include".into(),
                "cors".into(),
                "follow".into(),
            ],
        )
        .unwrap();
    assert_eq!(
        requests.lock().unwrap()[0].headers.get("cookie"),
        Some("own=1")
    );
    assert_eq!(
        requests.lock().unwrap()[1].headers.get("cookie"),
        Some("sid=1")
    );
    // mode "no-cors" skips the CORS header check and credentials "omit" drops the cookie.
    runtime
        .call_global(
            "__jawn_fetch",
            &[
                "GET".into(),
                "https://api.test/y".into(),
                "".into(),
                "omit".into(),
                "no-cors".into(),
                "follow".into(),
            ],
        )
        .unwrap();
    let sent = requests.lock().unwrap();
    assert_eq!(sent[2].headers.get("cookie"), None);
}

#[test]
fn fetch_binary_body_and_send_beacon_cross_the_seam() {
    let transport = ScriptedTransport::new(vec![
        Ok(response(200, &[], vec![0, 1, 2, 250])),
        Ok(response(204, &[], Vec::new())),
    ]);
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    let mut runtime = RecordingRuntime::new();
    network
        .install_host_functions("https://example.com/app", &cookies, &mut runtime)
        .unwrap();
    runtime
        .call_global(
            "__jawn_fetch",
            &[
                "GET".into(),
                "/bin".into(),
                "".into(),
                "same-origin".into(),
                "cors".into(),
                "follow".into(),
            ],
        )
        .unwrap();
    let encoded = runtime
        .call_global("__jawn_fetch_body_b64", &[])
        .unwrap();
    assert_eq!(
        base64_decode(encoded.as_str().unwrap()).unwrap(),
        vec![0, 1, 2, 250]
    );
    assert_eq!(
        runtime
            .call_global(
                "__jawn_send_beacon",
                &["/beacon".into(), "exit=1".into()]
            )
            .unwrap(),
        JsValue::Bool(true)
    );
    let sent = requests.lock().unwrap();
    assert_eq!(sent[1].method, "POST");
    assert_eq!(sent[1].url, "https://example.com/beacon");
    assert_eq!(sent[1].body, b"exit=1");
    drop(sent);
    assert_eq!(
        runtime
            .call_global("__jawn_send_beacon", &["/beacon".into(), "x".into()])
            .unwrap(),
        JsValue::Bool(false),
        "a failed beacon reports false rather than throwing"
    );
}

#[test]
fn cache_storage_survives_a_save_and_load_round_trip() {
    let dir = std::env::temp_dir().join(format!(
        "jawn-web-a5-cs-{}-{}.bin",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0)
    ));
    let storage = CacheStorage::new();
    storage
        .open("https://example.com", "shell-v1")
        .put(
            "https://example.com/app.js",
            &response(
                200,
                &[("content-type", "text/javascript")],
                b"console.log(1);".to_vec(),
            ),
        )
        .unwrap();
    assert_eq!(storage.save_to_path(&dir).unwrap(), 1);
    let restored = CacheStorage::new();
    assert_eq!(restored.load_from_path(&dir).unwrap(), 1);
    let entry = restored
        .open("https://example.com", "shell-v1")
        .match_response("https://example.com/app.js")
        .unwrap();
    assert_eq!(entry.text(), "console.log(1);");
    assert_eq!(entry.headers.get("content-type"), Some("text/javascript"));
    let _ = std::fs::remove_file(&dir);
}

#[test]
fn text_decoder_covers_windows_1252_and_utf16() {
    assert_eq!(text_decode("windows-1252", "128,147,148").unwrap(), "\u{20AC}\u{201C}\u{201D}");
    assert_eq!(text_decode("utf-16le", "104,0,105,0").unwrap(), "hi");
    assert_eq!(text_decode("utf-16", "254,255,0,104,0,105").unwrap(), "hi");
    assert!(text_decode("utf-16le", "104").is_err());
    // Credentials is re-exported and still names the three fetch modes.
    let _ = Credentials::SameOrigin;
    let init = RequestInit::default();
    assert_eq!(init.method, "GET");
}
