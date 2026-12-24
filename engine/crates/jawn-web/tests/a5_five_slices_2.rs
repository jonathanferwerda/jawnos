//! A5 next five slices (2): Referrer-Policy and the `Referer` header,
//! `Retry-After` cooldowns, HTTP Range partial and resumable downloads, cache
//! `stale-while-revalidate`/`stale-if-error`, and the WebSocket send queue with
//! `bufferedAmount`.
//!
//! Run with `cargo test -p jawn-web`.

use jawn_web::{
    CookieJar, DownloadManager, DownloadResumeError, HeaderMap, HttpResponse, Network,
    ReferrerPolicy, RequestInit, ScriptedTransport, WebSocketError,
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

fn hit(
    responses: Vec<HttpResponse>,
) -> (
    Network,
    std::sync::Arc<std::sync::Mutex<Vec<jawn_web::HttpRequest>>>,
) {
    let transport = ScriptedTransport::new(responses.into_iter().map(Ok).collect());
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    (network, requests)
}

#[test]
fn referrer_policy_trims_and_suppresses_the_referer_header() {
    // Default policy: full URL same-origin, origin only cross-origin.
    let (network, requests) = hit(vec![
        response(200, &[], b"ok"),
        response(200, &[("access-control-allow-origin", "*")], b"ok"),
    ]);
    let cookies = CookieJar::new();
    network
        .fetch(
            "https://app.test/dir/page?x=1#frag",
            "https://app.test/other",
            &RequestInit::default(),
            &cookies,
            100,
        )
        .unwrap();
    network
        .fetch(
            "https://app.test/dir/page?x=1#frag",
            "https://api.test/data",
            &RequestInit::default(),
            &cookies,
            100,
        )
        .unwrap();
    let sent = requests.lock().unwrap();
    assert_eq!(
        sent[0].headers.get("referer"),
        Some("https://app.test/dir/page?x=1")
    );
    assert_eq!(sent[1].headers.get("referer"), Some("https://app.test"));

    // no-referrer suppresses the header; origin-only drops the path.
    let (network, requests) = hit(vec![response(200, &[], b"ok"), response(200, &[], b"ok")]);
    let mut init = RequestInit::default();
    init.referrer_policy = ReferrerPolicy::NoReferrer;
    network
        .fetch("https://app.test/a", "/b", &init, &cookies, 100)
        .unwrap();
    init.referrer_policy = ReferrerPolicy::Origin;
    network
        .fetch("https://app.test/a", "/b", &init, &cookies, 100)
        .unwrap();
    let sent = requests.lock().unwrap();
    assert_eq!(sent[0].headers.get("referer"), None);
    assert_eq!(sent[1].headers.get("referer"), Some("https://app.test"));

    // A downgrade drops the referer under the strict policies but keeps it
    // under no-referrer-when-downgrade (mixed content blocks a real https→http
    // fetch, so the policy itself is checked directly).
    assert_eq!(
        ReferrerPolicy::StrictOriginWhenCrossOrigin.referer_for(
            "https://app.test/a",
            "http://api.test/b"
        ),
        None
    );
    assert_eq!(
        ReferrerPolicy::NoReferrerWhenDowngrade
            .referer_for("https://app.test/a", "http://api.test/b"),
        None,
        "a downgrade drops the referer under no-referrer-when-downgrade too"
    );
    assert_eq!(
        ReferrerPolicy::UnsafeUrl.referer_for("https://app.test/a", "http://api.test/b"),
        Some("https://app.test/a".to_string())
    );
    assert_eq!(
        ReferrerPolicy::OriginWhenCrossOrigin.referer_for(
            "https://app.test/a/path",
            "https://api.test/b"
        ),
        Some("https://app.test".to_string())
    );
    assert_eq!(
        ReferrerPolicy::Origin.referer_for("https://app.test/a", "https://api.test/b"),
        Some("https://app.test".to_string())
    );
    assert_eq!(ReferrerPolicy::parse("origin-when-cross-origin"), Some(ReferrerPolicy::OriginWhenCrossOrigin));
    assert_eq!(ReferrerPolicy::parse("bogus"), None);
    assert_eq!(ReferrerPolicy::Origin.as_str(), "origin");

    // An explicit empty referrer suppresses it; an explicit URL overrides.
    let (network, requests) = hit(vec![response(200, &[], b"ok"), response(200, &[], b"ok")]);
    let mut init = RequestInit::default();
    init.referrer = Some(String::new());
    network
        .fetch("https://app.test/a", "/b", &init, &cookies, 100)
        .unwrap();
    init.referrer = Some("https://app.test/ref".to_string());
    init.referrer_policy = ReferrerPolicy::UnsafeUrl;
    network
        .fetch("https://app.test/a", "/b", &init, &cookies, 100)
        .unwrap();
    let sent = requests.lock().unwrap();
    assert_eq!(sent[0].headers.get("referer"), None);
    assert_eq!(
        sent[1].headers.get("referer"),
        Some("https://app.test/ref")
    );
}

#[test]
fn retry_after_parse_and_origin_cooldown() {
    assert_eq!(jawn_web::parse_retry_after("120", 1_000), Some(1_120));
    assert_eq!(
        jawn_web::parse_retry_after("Sun, 06 Nov 1994 08:49:37 GMT", 784_100_000),
        Some(784_111_777)
    );
    assert_eq!(jawn_web::parse_retry_after("soon", 1_000), None);
    assert_eq!(jawn_web::parse_retry_after("", 1_000), None);
    assert_eq!(
        jawn_web::parse_retry_after("999999999", 1_000),
        Some(1_000 + jawn_web::MAX_RETRY_AFTER_SECONDS)
    );

    // A 429 with Retry-After arms the origin cooldown; a later fetch is refused
    // until the window ends, and another origin is unaffected.
    let (network, requests) = hit(vec![response(
        429,
        &[("retry-after", "30")],
        b"slow down",
    )]);
    let cookies = CookieJar::new();
    let first = network
        .fetch("https://app.test/", "/api", &RequestInit::default(), &cookies, 1_000)
        .unwrap();
    assert_eq!(first.status, 429);
    assert_eq!(network.throttled_until("https://app.test", 1_010), Some(1_030));
    let error = network
        .fetch("https://app.test/", "/api", &RequestInit::default(), &cookies, 1_010)
        .unwrap_err();
    match error {
        jawn_web::NetError::Throttled { origin, until } => {
            assert_eq!(origin, "https://app.test");
            assert_eq!(until, 1_030);
        }
        other => panic!("expected a Throttled error, got {other:?}"),
    }
    assert_eq!(requests.lock().unwrap().len(), 1, "the request was not sent");
    assert_eq!(network.throttled_until("https://app.test", 1_030), None);
    network.clear_throttle();
    assert_eq!(network.throttled_until("https://app.test", 1_005), None);

    // A 503 without Retry-After records no cooldown.
    let (network, _) = hit(vec![response(503, &[], b"busy")]);
    network
        .fetch("https://app.test/", "/api", &RequestInit::default(), &cookies, 1_000)
        .unwrap();
    assert_eq!(network.throttled_until("https://app.test", 1_001), None);
}

#[test]
fn range_headers_and_partial_responses_resume_a_download() {
    assert_eq!(jawn_web::range_header(100, None), "bytes=100-");
    assert_eq!(jawn_web::range_header(0, Some(9)), "bytes=0-9");
    assert_eq!(
        jawn_web::parse_content_range("bytes 10-19/100"),
        Some((10, 19, Some(100)))
    );
    assert_eq!(
        jawn_web::parse_content_range("bytes 0-9/*"),
        Some((0, 9, None))
    );
    assert_eq!(jawn_web::parse_content_range("bytes 9-2/100"), None);
    assert_eq!(jawn_web::parse_content_range("items 0-1/2"), None);

    let manager = DownloadManager::new();
    let first = response(
        206,
        &[
            ("content-range", "bytes 0-4/10"),
            ("accept-ranges", "bytes"),
            ("content-type", "application/octet-stream"),
        ],
        b"hello",
    );
    let id = manager.record("https://example.com/blob", &first);
    let download = manager.get(id).unwrap();
    assert!(!download.complete);
    assert_eq!(download.total_size, Some(10));
    assert!(download.accepts_ranges);
    assert_eq!(manager.resume_range(id), Some("bytes=5-".to_string()));

    // A mismatched range is refused and leaves the held bytes untouched.
    let wrong = response(206, &[("content-range", "bytes 4-9/10")], b"wrong");
    assert_eq!(
        manager.append(id, &wrong),
        Err(DownloadResumeError::RangeMismatch {
            expected: 5,
            found: 4
        })
    );
    assert_eq!(manager.get(id).unwrap().bytes, b"hello");
    // A 200 is not a resumable part.
    let full = response(200, &[], b"hello world");
    assert_eq!(
        manager.append(id, &full),
        Err(DownloadResumeError::NotPartial(200))
    );

    let rest = response(206, &[("content-range", "bytes 5-9/10")], b"world");
    manager.append(id, &rest).unwrap();
    let merged = manager.get(id).unwrap();
    assert_eq!(merged.bytes, b"helloworld");
    assert!(merged.complete);
    assert_eq!(manager.resume_range(id), None, "a complete download has no range");

    // A complete 200 record offers no resume range either.
    let plain = response(
        200,
        &[("content-length", "3")],
        b"abc",
    );
    let plain_id = manager.record("https://example.com/plain", &plain);
    let plain_download = manager.get(plain_id).unwrap();
    assert!(plain_download.complete);
    assert_eq!(plain_download.total_size, Some(3));
    assert_eq!(manager.resume_range(plain_id), None);
    assert_eq!(
        manager.append(plain_id, &rest),
        Err(DownloadResumeError::AlreadyComplete)
    );
    assert_eq!(
        manager.append(9999, &rest),
        Err(DownloadResumeError::UnknownDownload(9999))
    );
}

#[test]
fn stale_while_revalidate_and_stale_if_error_serve_stale_on_failure() {
    // stale-while-revalidate: when the revalidation transport fails, the stale
    // copy is served.
    let transport = ScriptedTransport::new(vec![
        Ok(response(
            200,
            &[
                ("cache-control", "max-age=1, stale-while-revalidate=60"),
                ("etag", "\"v1\""),
            ],
            b"stale body",
        )),
        Err(jawn_web::NetError::Transport("offline".to_string())),
    ]);
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    network
        .fetch("https://app.test/", "/doc", &RequestInit::default(), &cookies, 100)
        .unwrap();
    let served = network
        .fetch("https://app.test/", "/doc", &RequestInit::default(), &cookies, 110)
        .unwrap();
    assert_eq!(served.text(), "stale body");
    assert!(served.from_cache);

    // stale-while-revalidate: a successful revalidation refreshes the entry.
    let transport = ScriptedTransport::new(vec![
        Ok(response(
            200,
            &[
                ("cache-control", "max-age=1, stale-while-revalidate=60"),
                ("etag", "\"v1\""),
            ],
            b"old",
        )),
        Ok(response(
            304,
            &[("cache-control", "max-age=60"), ("etag", "\"v1\"")],
            b"",
        )),
    ]);
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    network
        .fetch("https://app.test/", "/doc", &RequestInit::default(), &cookies, 100)
        .unwrap();
    let refreshed = network
        .fetch("https://app.test/", "/doc", &RequestInit::default(), &cookies, 110)
        .unwrap();
    assert_eq!(refreshed.text(), "old");
    let sent = requests.lock().unwrap();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1].headers.get("if-none-match"), Some("\"v1\""));

    // stale-if-error: a 500 during revalidation returns the cached body.
    let transport = ScriptedTransport::new(vec![
        Ok(response(
            200,
            &[
                ("cache-control", "max-age=1, stale-if-error=60"),
                ("etag", "\"v1\""),
            ],
            b"kept body",
        )),
        Ok(response(500, &[], b"boom")),
    ]);
    let network = Network::with_transport(transport);
    network
        .fetch("https://app.test/", "/doc", &RequestInit::default(), &cookies, 100)
        .unwrap();
    let served = network
        .fetch("https://app.test/", "/doc", &RequestInit::default(), &cookies, 110)
        .unwrap();
    assert_eq!(served.status, 200);
    assert_eq!(served.text(), "kept body");
    assert!(served.from_cache);
}

#[test]
fn websocket_send_queues_while_connecting_and_reports_queue_full() {
    // No connector result yet: the socket stays CONNECTING, so sends queue.
    let hub = jawn_web::WebSocketHub::with_connector(|_| {
        Err(WebSocketError::Transport("not yet".to_string()))
    });
    let id = hub.create("ws://example.com/ws");
    hub.send(id, "first").unwrap();
    hub.send_binary(id, b"12345").unwrap();
    assert_eq!(hub.buffered_amount(id), 10);
    // Past the cap the send is refused and the queue is untouched.
    let huge = "x".repeat(jawn_web::MAX_QUEUED_SEND_BYTES);
    match hub.send(id, &huge) {
        Err(WebSocketError::QueueFull { queued, limit }) => {
            assert_eq!(queued, 10);
            assert_eq!(limit, jawn_web::MAX_QUEUED_SEND_BYTES);
        }
        other => panic!("expected QueueFull, got {other:?}"),
    }
    assert_eq!(hub.buffered_amount(id), 10);
}
