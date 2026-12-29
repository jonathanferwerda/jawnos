//! Page-level wiring tests for the network/storage/policy layer.
//!
//! These used to live inside `jawn-web-net`'s modules; they build a
//! `jawn_web::Page` and touch its private fields, so they stay in the
//! `jawn-web` crate after the 00000652 crate split and drive the re-exported
//! modules through the crate root exactly as before.

use crate::*;
use crate::runtime::test_support::RecordingRuntime;
use crate::net::{HttpResponse, Network, RequestInit, ScriptedTransport};

fn response(status: u16, body: &str) -> HttpResponse {
    HttpResponse {
        status,
        status_text: if status == 200 { "OK".to_string() } else { "ERR".to_string() },
        headers: crate::net::HeaderMap::new(),
        body: body.as_bytes().to_vec(),
        url: String::new(),
        from_cache: false,
    }
}

fn response_with_headers(
    url: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> HttpResponse {
    let mut map = crate::net::HeaderMap::new();
    for (key, value) in headers {
        map.insert(key, value);
    }
    HttpResponse {
        status: 200,
        status_text: "OK".to_string(),
        headers: map,
        body: body.to_vec(),
        url: url.to_string(),
        from_cache: false,
    }
}

#[test]
fn page_meta_csp_blocks_inline_scripts() {
    let mut page = Page::parse(
        "<meta http-equiv=\"Content-Security-Policy\" content=\"script-src 'self'\">\
         <script>first()</script>",
    );
    assert_eq!(page.csp.len(), 1);
    let mut runtime = RecordingRuntime::new();
    page.run_scripts(&mut runtime).unwrap();
    assert!(runtime.evals.is_empty(), "inline script blocked by CSP");
    page.apply_csp_header("script-src 'self' 'unsafe-inline'");
    page.run_scripts(&mut runtime).unwrap();
    assert!(!runtime.evals.is_empty(), "unsafe-inline allows the script");
}

#[test]
fn page_report_only_meta_records_violations_without_blocking_scripts() {
    let page = Page::parse(
        "<meta http-equiv=\"Content-Security-Policy-Report-Only\" \
             content=\"script-src 'self'\">\
         <script>run()</script>",
    );
    assert!(page.csp.has_report_only());
    let mut runtime = RecordingRuntime::new();
    let report = page.run_page_scripts(
        "https://app.test/page",
        &mut runtime,
        &crate::policy::ScriptPolicy::house(),
        0,
    );
    assert!(report.failures.is_empty(), "{report:?}");
    assert_eq!(report.executed, 1, "report-only never blocks");
    let violations = page.csp_violations();
    assert_eq!(violations.len(), 1, "{violations:?}");
    assert_eq!(violations[0].directive, "script-src");
    assert_eq!(violations[0].blocked_uri, "<inline>");
    assert!(violations[0].line().contains("report-only csp violation"));
    assert_eq!(page.take_csp_violations().len(), 1);
    assert!(page.csp_violations().is_empty());
}

#[test]
fn page_delivers_report_only_violations_to_report_uri_and_report_to() {
    let mut page = Page::parse("<p>hi</p>");
    page.apply_csp_report_only_header(
        "script-src 'self'; report-uri /csp; report-to group",
    );
    page.register_report_endpoint("group", "https://app.test/group");
    page.csp_reports.record(crate::csp::CspViolation {
        directive: "script-src".to_string(),
        blocked_uri: "<inline>".to_string(),
        document_uri: "https://app.test/page".to_string(),
    });
    let transport = ScriptedTransport::new(vec![Ok(response(200, "ok")), Ok(response(200, "ok"))]);
    let requests = transport.requests();
    page.network = Network::with_transport(transport);
    let deliveries = page.deliver_csp_reports("https://app.test/page", 100);
    assert_eq!(deliveries.len(), 2, "{deliveries:?}");
    assert!(deliveries.iter().all(|delivery| delivery.ok));
    assert_eq!(deliveries[0].url, "https://app.test/csp");
    assert_eq!(deliveries[1].url, "https://app.test/group");
    assert!(page.csp_violations().is_empty(), "the log drained");
    assert_eq!(
        page.csp_report_endpoints(),
        vec!["/csp".to_string(), "https://app.test/group".to_string()]
    );
    let sent = requests.lock().unwrap();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[0].method, "POST");
    assert_eq!(sent[0].url, "https://app.test/csp");
    assert_eq!(
        sent[0].headers.get("content-type"),
        Some("application/csp-report")
    );
    let body = String::from_utf8_lossy(&sent[0].body);
    assert!(body.contains("\"document-uri\":\"https://app.test/page\""), "{body}");
    assert!(body.contains("\"blocked-uri\":\"<inline>\""), "{body}");

    // With no configured endpoint the violations stay pending.
    let mut pending = Page::parse("<p>hi</p>");
    pending.csp_reports.record(crate::csp::CspViolation {
        directive: "script-src".to_string(),
        blocked_uri: "<inline>".to_string(),
        document_uri: "https://app.test/page".to_string(),
    });
    assert!(pending.deliver_csp_reports("https://app.test/page", 100).is_empty());
    assert_eq!(pending.csp_violations().len(), 1);
}

#[test]
fn parses_report_to_groups_and_enforcing_violations_are_reported() {
    let groups = crate::csp::parse_report_to(
        r#"[{"group":"csp","max_age":60,"endpoints":[{"url":"https://report.test/csp"},{"url":"/bad"}]},{"group":"empty","endpoints":[]}]"#,
        1_000,
    );
    assert_eq!(groups.len(), 1);
    assert_eq!(groups[0].name, "csp");
    assert_eq!(groups[0].max_age, 60);
    assert_eq!(groups[0].endpoints, vec!["https://report.test/csp"]);
    assert_eq!(groups[0].expires_at, Some(1_060));
    assert!(crate::csp::parse_report_to("not json", 1_000).is_empty());

    let mut page = Page::parse("<p>hi</p>");
    page.apply_csp_report_only_header("script-src 'self'; report-to grp");
    let mut headers = crate::net::HeaderMap::new();
    headers.insert(
        "report-to",
        r#"[{"group":"grp","max_age":60,"endpoints":[{"url":"https://app.test/report"}]}]"#,
    );
    let first = HttpResponse {
        status: 200,
        status_text: "OK".to_string(),
        headers,
        body: b"ok".to_vec(),
        url: String::new(),
        from_cache: false,
    };
    let mut delivery_headers = crate::net::HeaderMap::new();
    delivery_headers.insert("access-control-allow-origin", "*");
    let delivery = HttpResponse {
        status: 200,
        status_text: "OK".to_string(),
        headers: delivery_headers,
        body: Vec::new(),
        url: String::new(),
        from_cache: false,
    };
    let transport = ScriptedTransport::new(vec![Ok(first), Ok(delivery)]);
    page.network = Network::with_transport(transport);
    page.record_csp_enforcing_violation(
        "script-src",
        "<inline>",
        "https://app.test/page",
    );
    page.network
        .fetch(
            "https://app.test/page",
            "/api",
            &RequestInit::default(),
            &page.cookies,
            100,
        )
        .unwrap();
    let deliveries = page.deliver_csp_reports("https://app.test/page", 110);
    assert_eq!(deliveries.len(), 1, "{deliveries:?}");
    assert_eq!(deliveries[0].url, "https://app.test/report");
    assert!(deliveries[0].ok);
    let body = deliveries[0].violation.report_json("enforce");
    assert!(body.contains("\"disposition\":\"enforce\""));
    assert!(page.csp_enforcing_violations().is_empty());
}

#[test]
fn page_url_wiring_exposes_the_shim() {
    let page = Page::parse("<p>hi</p>");
    let mut runtime = RecordingRuntime::new();
    page.install_url_host_functions(&mut runtime).unwrap();
    assert!(runtime
        .evals
        .iter()
        .any(|script| script.contains("URLSearchParams")));
}

#[test]
fn page_downloads_through_the_page_api() {
    let mut page = Page::parse("<p>hi</p>");
    let attachment = response_with_headers(
        "https://example.com/report.pdf",
        &[("content-disposition", "attachment; filename=\"report.pdf\"")],
        b"PDF",
    );
    page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(attachment)]));
    let id = page
        .download_url("https://example.com/report.pdf", &RequestInit::default())
        .unwrap();
    let download = page.downloads.get(id).unwrap();
    assert_eq!(download.filename, "report.pdf");
    assert_eq!(download.bytes, b"PDF");
    assert!(download.attachment);
    assert_eq!(
        page.record_download(
            "https://example.com/other.txt",
            &response_with_headers("https://example.com/other.txt", &[], b"x"),
        ),
        id + 1
    );
}

#[test]
fn downloads_persist_to_disk_and_load_back() {
    let manager = crate::download::DownloadManager::new();
    let attachment = response_with_headers(
        "https://example.com/report.pdf",
        &[
            ("content-disposition", "attachment; filename=\"report.pdf\""),
            ("content-type", "application/pdf"),
        ],
        b"PDF-BYTES",
    );
    let inline = response_with_headers(
        "https://example.com/page.html",
        &[("content-type", "text/html")],
        b"<p>hi</p>",
    );
    let first = manager.record("https://example.com/report.pdf", &attachment);
    let second = manager.record("https://example.com/page.html", &inline);
    let dir = std::env::temp_dir().join(format!("jawn-web-split-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("downloads.bin");
    assert_eq!(manager.save_to_path(&path).unwrap(), 2);
    let loaded = crate::download::DownloadManager::new();
    assert_eq!(loaded.load_from_path(&path).unwrap(), 2);
    assert_eq!(loaded.list(), manager.list());
    assert_eq!(loaded.get(first).unwrap().bytes, b"PDF-BYTES");
    assert!(loaded.get(first).unwrap().attachment);
    assert!(!loaded.get(second).unwrap().attachment);
    assert_eq!(
        loaded.record("https://example.com/next.txt", &inline),
        second + 1,
        "ids continue after the loaded history"
    );
    let page = Page::parse("<p>hi</p>");
    page.load_downloads(&path).unwrap();
    assert_eq!(page.save_downloads(&path).unwrap(), 2);
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn page_history_wiring_exposes_the_history() {
    let page = Page::parse("<p>hi</p>");
    let mut runtime = RecordingRuntime::new();
    page.install_history_host_functions("https://example.com/app", &mut runtime)
        .unwrap();
    assert_eq!(page.history.length(), 1);
    runtime
        .call_global(
            "__jawn_history_push",
            &["null".into(), "Next".into(), "next".into()],
        )
        .unwrap();
    assert_eq!(page.history.length(), 2);
    assert_eq!(page.history.current().url, "https://example.com/next");
}

#[test]
fn page_webauthn_wiring_uses_the_page_url() {
    const PAGE: &str = "https://example.com/webauthn";
    const CHALLENGE: &str = "dGVzdC1jaGFsbGVuZ2U";
    let page = Page::parse("<p>hi</p>");
    let credential = page
        .webauthn
        .register(PAGE, "example.com", CHALLENGE, "dXNlcg")
        .unwrap();
    let mut runtime = RecordingRuntime::new();
    page.install_webauthn_host_functions(PAGE, &mut runtime)
        .unwrap();
    assert_eq!(
        runtime
            .call_global("__jawn_webauthn_list", &[])
            .unwrap(),
        JsValue::String(format!("[\"{}\"]", credential.id))
    );
    assert!(page
        .install_webauthn_host_functions("not a url", &mut runtime)
        .is_err());
}

#[test]
fn page_cache_storage_round_trips_through_the_page_api() {
    let page = Page::parse("<p>hi</p>");
    let cache = page.cache_storage.open("https://example.com", "assets");
    let entry = response_with_headers(
        "https://example.com/a.css",
        &[("content-type", "text/css")],
        b"body{}",
    );
    cache.put("https://example.com/a.css", &entry).unwrap();
    assert_eq!(
        String::from_utf8_lossy(
            &page
                .cache_storage
                .open("https://example.com", "assets")
                .match_response("https://example.com/a.css")
                .unwrap()
                .body
        ),
        "body{}"
    );
    let mut runtime = RecordingRuntime::new();
    page.install_cache_storage_host_functions("https://example.com/page", &mut runtime)
        .unwrap();
    assert_eq!(
        runtime
            .call_global(
                "__jawn_caches_match_body",
                &["assets".into(), "https://example.com/a.css".into()],
            )
            .unwrap(),
        JsValue::String("body{}".into())
    );
    assert!(page
        .install_cache_storage_host_functions("not a url", &mut runtime)
        .is_err());
}

#[test]
fn run_scripts_for_url_installs_the_service_worker_guard() {
    let page = Page::parse("<script>var ok = !!navigator.serviceWorker;</script>");
    page.service_workers.allow_origin("https://app.test");
    let mut runtime = RecordingRuntime::new();
    page.run_scripts_for_url("https://app.test/page", &mut runtime)
        .unwrap();
    assert!(runtime.evals.iter().any(|script| {
        script.contains("navigator") && script.contains("serviceWorker")
    }));
}

#[test]
fn page_canvas_wiring_exposes_the_hub() {
    let page = Page::parse("<canvas id=\"c\"></canvas>");
    let id = page.canvases.create(4, 4);
    assert_eq!(page.canvases.context(id).unwrap().canvas().width(), 4);
    let mut runtime = RecordingRuntime::new();
    page.install_canvas_host_functions(&mut runtime).unwrap();
    assert_eq!(
        runtime
            .call_global("__jawn_canvas_size", &[(id as f64).into()])
            .unwrap(),
        JsValue::String("[4,4]".into())
    );
}
