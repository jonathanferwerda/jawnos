//! A5 next five slices (4): service worker lifecycle, CSP Reporting API,
//! aggregate profile and Partitioned cookies, IndexedDB atomic transactions and
//! download streaming/cancel/pause controls.
//!
//! Run with `cargo test -p jawn-web`.

use std::time::{SystemTime, UNIX_EPOCH};

use jawn_web::{
    CookieJar, CookiePolicy, DownloadControlError, DownloadManager, HeaderMap, HostFunction,
    HttpResponse, IndexedDb, JsError, JsRuntime, JsValue, Network, Page, RequestInit,
    ScriptedTransport, ServiceWorkerError, ServiceWorkerGuard, StorageArea, StoreOptions,
    parse_report_to,
};

struct TestRuntime {
    evals: Vec<String>,
}

impl TestRuntime {
    fn new() -> TestRuntime {
        TestRuntime { evals: Vec::new() }
    }
}

impl JsRuntime for TestRuntime {
    fn name(&self) -> &str {
        "test"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.evals.push(source.to_string());
        Ok(JsValue::Undefined)
    }

    fn define_host_function(&mut self, _name: &str, _func: HostFunction) -> Result<(), JsError> {
        Ok(())
    }

    fn call_global(&mut self, _name: &str, _args: &[JsValue]) -> Result<JsValue, JsError> {
        Ok(JsValue::Undefined)
    }
}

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

fn temp_dir(tag: &str) -> std::path::PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_nanos())
        .unwrap_or(0);
    std::env::temp_dir().join(format!(
        "jawn-web-a5-four-{tag}-{}-{nanos}",
        std::process::id()
    ))
}

#[test]
fn report_to_groups_and_enforcing_csp_violations_are_exposed() {
    let groups = parse_report_to(
        r#"[{"group":"csp","max_age":60,"endpoints":[{"url":"https://report.test/csp"}]}]"#,
        1_000,
    );
    assert_eq!(groups.len(), 1);
    assert_eq!(groups[0].name, "csp");
    assert_eq!(groups[0].endpoints, vec!["https://report.test/csp"]);

    let headers = &[(
        "report-to",
        r#"[{"group":"csp","max_age":60,"endpoints":[{"url":"https://report.test/csp"}]}]"#,
    )];
    let transport = ScriptedTransport::new(vec![Ok(response(200, headers, b"ok"))]);
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    network
        .fetch(
            "https://app.test/page",
            "/api",
            &RequestInit::default(),
            &cookies,
            1_000,
        )
        .unwrap();
    assert_eq!(
        network.report_to_endpoints("csp", 1_010),
        vec!["https://report.test/csp"]
    );
    assert!(network.report_to_endpoints("csp", 1_100).is_empty());

    let blocked = Network::with_transport(ScriptedTransport::new(vec![]));
    blocked.set_content_security_policy(jawn_web::ContentSecurityPolicy::parse(
        "connect-src 'self'",
    ));
    let error = blocked
        .fetch(
            "https://app.test/page",
            "https://other.test/x",
            &RequestInit::default(),
            &cookies,
            1_000,
        )
        .unwrap_err();
    assert!(matches!(error, jawn_web::NetError::CspBlocked { .. }));
    let violations = blocked.csp_violations();
    assert_eq!(violations.len(), 1);
    assert_eq!(violations[0].directive, "connect-src");
    assert_eq!(violations[0].document_uri, "https://app.test/page");
}

#[test]
fn partitioned_cookies_and_profile_bundle_round_trip() {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let jar = CookieJar::with_policy(
        CookiePolicy::permissive().with_third_party_blocking(false),
    );
    assert!(jar
        .store_set_cookie("https://app.test/", "p=1; Partitioned; Path=/", now)
        .is_err());
    let partitioned = jar
        .store_set_cookie_partitioned(
            "https://app.test/",
            "p=1; Partitioned; Secure; SameSite=None; Path=/; Max-Age=3600",
            Some("https://top.test/page"),
            now,
        )
        .unwrap()
        .unwrap();
    assert!(partitioned.partitioned);
    assert!(jar
        .header_for_request(
            "https://app.test/",
            Some("https://top.test/page"),
            "GET",
            false,
            now
        )
        .contains("p=1"));
    assert!(!jar
        .header_for_request(
            "https://app.test/",
            Some("https://other.test/page"),
            "GET",
            false,
            now
        )
        .contains("p=1"));

    let dir = temp_dir("bundle");
    let page = Page::parse("<p>bundle</p>");
    page.cookies
        .store_set_cookie(
            "https://app.test/",
            "sid=1; Path=/; Max-Age=3600",
            now,
        )
        .unwrap();
    page.storage
        .set_item("https://app.test", StorageArea::Local, "theme", "dark")
        .unwrap();
    page.indexeddb
        .open("https://app.test", "app", &[("notes", StoreOptions::new())])
        .unwrap();
    page.indexeddb
        .put("https://app.test", "app", "notes", Some("n1"), "\"one\"")
        .unwrap();
    page.cache_storage
        .open("https://app.test", "v1")
        .put(
            "https://app.test/a.js",
            &response(200, &[("content-type", "text/javascript")], b"a"),
        )
        .unwrap();
    page.downloads
        .record("https://example.com/f.txt", &response(200, &[], b"file"));
    let counts = page.save_profile_bundle(&dir).unwrap();
    assert_eq!(counts.cookies, 1);
    assert_eq!(counts.local_origins, 1);
    assert_eq!(counts.indexeddb, 1);
    assert_eq!(counts.cache_storage, 1);
    assert_eq!(counts.downloads, 1);

    let loaded = Page::parse("<p>bundle</p>");
    let loaded_counts = loaded.load_profile_bundle(&dir).unwrap();
    assert_eq!(loaded_counts, counts);
    assert!(loaded.cookies.header_for("https://app.test/", now).contains("sid=1"));
    assert_eq!(
        loaded
            .storage
            .get_item("https://app.test", StorageArea::Local, "theme")
            .as_deref(),
        Some("dark")
    );
    assert_eq!(
        loaded
            .indexeddb
            .get("https://app.test", "app", "notes", "n1")
            .unwrap()
            .as_deref(),
        Some("\"one\"")
    );
    assert!(loaded
        .cache_storage
        .open("https://app.test", "v1")
        .match_response("https://app.test/a.js")
        .is_some());
    assert_eq!(loaded.downloads.len(), 1);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn indexeddb_transactions_stage_commit_and_abort() {
    let origin = "https://app.test";
    let db = IndexedDb::new();
    db.open(origin, "app", &[("kv", StoreOptions::new())]).unwrap();
    db.put(origin, "app", "kv", Some("base"), "0").unwrap();
    let tx = db.begin_transaction(origin, "app", &["kv"]).unwrap();
    db.transaction_put(tx, "kv", Some("new"), "1", false).unwrap();
    assert_eq!(
        db.transaction_get(tx, "kv", "new").unwrap(),
        Some("1".to_string())
    );
    assert_eq!(db.get(origin, "app", "kv", "new").unwrap(), None);
    assert!(db.commit_transaction(tx).unwrap());
    assert_eq!(
        db.get(origin, "app", "kv", "new").unwrap(),
        Some("1".to_string())
    );
    let tx2 = db.begin_transaction(origin, "app", &["kv"]).unwrap();
    db.transaction_put(tx2, "kv", Some("gone"), "2", false).unwrap();
    db.transaction_delete(tx2, "kv", "base").unwrap();
    assert!(db.abort_transaction(tx2).unwrap());
    assert_eq!(db.get(origin, "app", "kv", "gone").unwrap(), None);
    assert_eq!(
        db.get(origin, "app", "kv", "base").unwrap(),
        Some("0".to_string())
    );
}

#[test]
fn download_streaming_pause_resume_and_cancel() {
    let manager = DownloadManager::new();
    let dir = temp_dir("stream");
    let meta = response(
        200,
        &[("content-length", "6")],
        b"",
    );
    let id = manager
        .begin_stream("https://example.com/big.bin", &meta, &dir)
        .unwrap();
    let path = manager.get(id).unwrap().partial_path.unwrap();
    manager.append_chunk(id, b"abc").unwrap();
    assert_eq!(std::fs::read(&path).unwrap(), b"abc");
    manager.pause(id).unwrap();
    assert_eq!(
        manager.append_chunk(id, b"x"),
        Err(DownloadControlError::Paused(id))
    );
    manager.resume(id).unwrap();
    manager.append_chunk(id, b"def").unwrap();
    assert_eq!(manager.get(id).unwrap().bytes, b"abcdef");
    assert!(manager.get(id).unwrap().complete);

    let cancel_id = manager
        .begin_stream("https://example.com/part.bin", &response(200, &[], b""), &dir)
        .unwrap();
    let cancel_path = manager.get(cancel_id).unwrap().partial_path.unwrap();
    manager.append_chunk(cancel_id, b"zz").unwrap();
    assert!(manager.cancel(cancel_id).unwrap());
    assert!(!cancel_path.exists());
    assert!(manager.get(cancel_id).unwrap().cancelled);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn service_worker_lifecycle_and_cache_fetch() {
    let guard = ServiceWorkerGuard::new();
    guard.allow_origin("https://app.test");
    assert!(matches!(
        guard.register("https://app.test/page", "/static/sw.js", Some("/")),
        Err(ServiceWorkerError::InvalidScope(_))
    ));
    let widened = guard
        .register_with_allowed(
            "https://app.test/page",
            "/static/sw.js",
            Some("/"),
            Some("/"),
        )
        .unwrap();
    assert_eq!(widened.scope, "https://app.test/");

    let script = "self.addEventListener('install', function(){}); self.addEventListener('activate', function(){});";
    let transport = ScriptedTransport::new(vec![Ok(response(200, &[], script.as_bytes()))]);
    let requests = transport.requests();
    let network = Network::with_transport(transport);
    let cookies = CookieJar::new();
    let mut runtime = TestRuntime::new();
    let run = guard
        .run_lifecycle(
            "https://app.test/page",
            "/static/sw.js",
            Some("/"),
            Some("/"),
            &network,
            &cookies,
            &mut runtime,
            1_000,
        )
        .unwrap();
    assert!(run.installed && run.activated);
    assert_eq!(requests.lock().unwrap()[0].url, "https://app.test/static/sw.js");
    assert!(runtime.evals.iter().any(|eval| eval == script));
    assert!(runtime
        .evals
        .iter()
        .any(|eval| eval.contains("__sw_fire('install')")));
    assert!(runtime
        .evals
        .iter()
        .any(|eval| eval.contains("__sw_fire('activate')")));

    let cache = jawn_web::CacheStorage::new();
    let cached = response(200, &[], b"cached");
    cache
        .open("https://app.test", "v1")
        .put("https://app.test/api", &cached)
        .unwrap();
    let answer = guard
        .dispatch_fetch(
            "https://app.test/page",
            "https://app.test/api",
            &cache,
            &mut runtime,
        )
        .unwrap();
    assert_eq!(answer.text(), "cached");
    assert!(runtime
        .evals
        .iter()
        .any(|eval| eval.contains("__sw_fetch_event")));
}
