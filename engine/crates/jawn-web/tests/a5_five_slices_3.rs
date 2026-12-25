//! A5 next five slices (3): CSP report endpoints and directives, IndexedDB
//! store/index deletion and transaction abort, Cache Storage query options and
//! `Cache.add`/`addAll`, and the fetch `Request`/`Response` constructors with
//! the `cache` request option.
//!
//! Run with `cargo test -p jawn-web`.

use jawn_web::{
    CacheQueryOptions, CacheStorage, ContentSecurityPolicy, CookieJar, CspViolation, HeaderMap,
    HttpResponse, IndexedDb, NetError, Network, RequestCache, RequestInit, ScriptedTransport,
    StoreOptions, FETCH_SHIM_JS, INDEXEDDB_SHIM_JS, JAWNOS_CACHES_SHIM_JS,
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
fn csp_report_endpoints_and_directives_parse() {
    let csp = ContentSecurityPolicy::parse(
        "default-src *; report-uri /csp https://report.test/r; \
         report-to default; upgrade-insecure-requests; block-all-mixed-content",
    );
    assert_eq!(
        csp.report_uris(),
        vec!["/csp".to_string(), "https://report.test/r".to_string()]
    );
    assert_eq!(csp.report_to_groups(), vec!["default".to_string()]);
    assert!(csp.upgrade_insecure_requests());
    assert!(csp.block_all_mixed_content());

    let report_only = ContentSecurityPolicy::parse_report_only(
        "script-src 'self'; report-to groups; report-uri /only",
    );
    assert_eq!(report_only.report_uris(), vec!["/only".to_string()]);
    assert_eq!(report_only.report_to_groups(), vec!["groups".to_string()]);
    assert!(!report_only.upgrade_insecure_requests());

    let violation = CspViolation {
        directive: "script-src".to_string(),
        blocked_uri: "https://evil.test/a.js".to_string(),
        document_uri: "https://app.test/page".to_string(),
    };
    let report = violation.report_json("report");
    assert!(report.contains("\"csp-report\""));
    assert!(report.contains("\"blocked-uri\":\"https://evil.test/a.js\""));
    assert!(report.contains("\"disposition\":\"report\""));
    assert_eq!(violation.to_report_json(), report);
}

#[test]
fn csp_upgrade_insecure_requests_and_block_all_mixed_content_apply_to_fetch() {
    let transport = ScriptedTransport::new(vec![Ok(response(
        200,
        &[("access-control-allow-origin", "*")],
        b"ok",
    ))]);
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    network.set_content_security_policy(ContentSecurityPolicy::parse(
        "default-src *; upgrade-insecure-requests",
    ));
    let cookies = CookieJar::new();
    let upgraded = network
        .fetch(
            "https://app.test/page",
            "http://cdn.test/a.js",
            &RequestInit::default(),
            &cookies,
            100,
        )
        .unwrap();
    assert_eq!(upgraded.url, "https://cdn.test/a.js");
    assert_eq!(requests.lock().unwrap()[0].url, "https://cdn.test/a.js");

    let blocked = Network::with_transport(ScriptedTransport::new(vec![Ok(response(200, &[], b"ok"))]));
    blocked.set_content_security_policy(ContentSecurityPolicy::parse(
        "default-src *; block-all-mixed-content",
    ));
    let error = blocked
        .fetch(
            "https://app.test/page",
            "http://cdn.test/b.js",
            &RequestInit::default(),
            &cookies,
            100,
        )
        .unwrap_err();
    assert!(matches!(error, NetError::MixedContent { .. }));
}

#[test]
fn fetch_cache_modes_apply_to_the_http_cache() {
    assert_eq!(RequestCache::parse("no-store"), Some(RequestCache::NoStore));
    assert_eq!(RequestCache::parse("bogus"), None);
    assert_eq!(RequestCache::ForceCache.as_str(), "force-cache");

    let transport = ScriptedTransport::new(vec![
        Ok(response(200, &[("cache-control", "max-age=60")], b"one")),
        Ok(response(200, &[("cache-control", "max-age=60")], b"two")),
    ]);
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    let first = network
        .fetch("https://app.test/", "/data", &RequestInit::default(), &cookies, 100)
        .unwrap();
    assert_eq!(first.text(), "one");
    let cached = network
        .fetch("https://app.test/", "/data", &RequestInit::default(), &cookies, 110)
        .unwrap();
    assert_eq!(cached.text(), "one");
    assert_eq!(requests.lock().unwrap().len(), 1);

    let mut no_store = RequestInit::default();
    no_store.cache = RequestCache::NoStore;
    let fresh = network
        .fetch("https://app.test/", "/data", &no_store, &cookies, 110)
        .unwrap();
    assert_eq!(fresh.text(), "two");
    assert_eq!(requests.lock().unwrap().len(), 2);
    assert_eq!(
        requests.lock().unwrap()[1].headers.get("cache-control"),
        Some("no-store")
    );
    let still_cached = network
        .fetch("https://app.test/", "/data", &RequestInit::default(), &cookies, 111)
        .unwrap();
    assert_eq!(still_cached.text(), "one");

    let mut only = RequestInit::default();
    only.cache = RequestCache::OnlyIfCached;
    let cached = network
        .fetch("https://app.test/", "/data", &only, &cookies, 112)
        .unwrap();
    assert_eq!(cached.text(), "one");
    let missing = network
        .fetch("https://app.test/", "/missing", &only, &cookies, 112)
        .unwrap_err();
    assert!(matches!(missing, NetError::Http(_)));
}

#[test]
fn fetch_shim_exposes_request_response_and_cache_option() {
    assert!(FETCH_SHIM_JS.contains("globalThis.Request"));
    assert!(FETCH_SHIM_JS.contains("globalThis.Response"));
    assert!(FETCH_SHIM_JS.contains("invalid fetch cache"));
    assert!(FETCH_SHIM_JS.contains("options.cache"));
    assert!(FETCH_SHIM_JS.contains("utf8Bytes"));
}

#[test]
fn indexeddb_delete_store_and_index_round_trip() {
    let origin = "https://app.test";
    let db = IndexedDb::new();
    db.open(
        origin,
        "app",
        &[("people", StoreOptions::new()), ("notes", StoreOptions::new())],
    )
    .unwrap();
    db.put(origin, "app", "people", Some("p1"), r#"{"role":"admin"}"#)
        .unwrap();
    db.create_index(origin, "app", "people", "by_role", "role", false)
        .unwrap();
    assert!(db.delete_index(origin, "app", "people", "by_role").unwrap());
    assert!(!db.delete_index(origin, "app", "people", "by_role").unwrap());
    assert!(db.delete_store(origin, "app", "notes").unwrap());
    assert!(!db.delete_store(origin, "app", "notes").unwrap());
    assert_eq!(db.store_names(origin, "app").unwrap(), vec!["people"]);
    assert!(INDEXEDDB_SHIM_JS.contains("deleteObjectStore"));
    assert!(INDEXEDDB_SHIM_JS.contains("deleteIndex"));
    assert!(INDEXEDDB_SHIM_JS.contains("onabort"));
    assert!(INDEXEDDB_SHIM_JS.contains("_aborted"));
}

#[test]
fn cache_storage_query_options_and_add_all_shim() {
    let storage = CacheStorage::new();
    let origin = "https://app.test";
    let cache = storage.open(origin, "v1");
    cache
        .put(
            "https://app.test/a.js?v=1",
            &response(200, &[("content-type", "text/javascript")], b"a"),
        )
        .unwrap();
    let exact = CacheQueryOptions::default();
    assert!(cache.match_request("https://app.test/a.js?v=2", &exact).is_none());
    let ignored = CacheQueryOptions::new().with_ignore_search();
    assert_eq!(
        cache
            .match_request("https://app.test/a.js?v=2", &ignored)
            .unwrap()
            .text(),
        "a"
    );
    assert_eq!(
        storage
            .match_request(origin, "v1", "https://app.test/a.js?v=9", &ignored)
            .unwrap()
            .status,
        200
    );
    assert!(JAWNOS_CACHES_SHIM_JS.contains("ignoreSearch"));
    assert!(JAWNOS_CACHES_SHIM_JS.contains("addAll"));
    assert!(JAWNOS_CACHES_SHIM_JS.contains("cache.add(request)"));
}
