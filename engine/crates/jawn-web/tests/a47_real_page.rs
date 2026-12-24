//! A4.7 real-page exit check: a first-party Manager page with trusted bindings
//! and an untrusted page with the default-deny policy, both run through the
//! `jawn-web` host pump on the `jawnjs` backend.
//!
//! Gated on the `jawnjs` Cargo feature (run with
//! `cargo test --features jawnjs -p jawn-web --test a47_real_page`). The
//! first-party page also records the A4.5 per-machine measurement shape
//! (`startup_ms`/`frame_ms`/`cpu_ms`/`rss_kb`) so a box/laptop/phone run has
//! one reproducible record.
#![cfg(feature = "jawnjs")]

use jawn_web::{
    host_page_policy, measure_page, select_runtime, JsError, JsValue, Page, PagePolicy, PageTrust,
    RouteCall, RouteTransport,
};

/// A deterministic route transport: answers every allowed call with its name.
struct EchoRoute;
impl RouteTransport for EchoRoute {
    fn call(&mut self, call: &RouteCall) -> Result<String, JsError> {
        Ok(format!("{{\"route\":\"{}\"}}", call.name()))
    }
}

/// A first-party Manager page: it mutates the DOM and uses the trusted route
/// bridge, and the page starts idle (no timers).
const FIRST_PARTY_PAGE: &str = r#"<html><head></head><body>
<div id="a">x</div>
<script>
  var el = document.getElementById('a');
  el.textContent = 'hello';
  globalThis.__text = document.getElementById('a').textContent;
  globalThis.__route = JSON.stringify(jawnos.route('box_office.requests'));
</script>
</body></html>"#;

/// An untrusted page: one script writes the DOM, a second tries the route
/// bridge that untrusted content is never granted.
const UNTRUSTED_PAGE: &str = r#"<html><head></head><body>
<div id="u">start</div>
<script>
  document.getElementById('u').textContent = 'changed';
  globalThis.__dom = document.getElementById('u').textContent;
</script>
<script>
  jawnos.route('box_office.requests');
</script>
</body></html>"#;

#[test]
fn first_party_page_has_trusted_bindings_and_measures() {
    let mut page = Page::parse(FIRST_PARTY_PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = host_page_policy(true);
    assert_eq!(policy.trust, PageTrust::FirstParty);
    assert!(policy.allows_route_bridge());

    page.install_route_bridge_with_policy(&mut *runtime, &policy, EchoRoute)
        .expect("a first-party page may install the typed route bridge");

    let report = page
        .run_page("https://box.jawnos.test/manager/clock", &mut *runtime, &policy, 100_000)
        .expect("first-party page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(report.executed, 1);
    assert_eq!(report.skipped, 0);

    assert_eq!(
        runtime.eval("globalThis.__text").unwrap(),
        JsValue::String("hello".to_string()),
        "the DOM shim ran and wrote the element text"
    );
    let route = runtime.eval("globalThis.__route").unwrap();
    let JsValue::String(route) = route else {
        panic!("route result was not a string: {route:?}");
    };
    assert!(
        route.contains("box_office.requests"),
        "the trusted route bridge answered: {route}"
    );
    // No timers or animation frames were scheduled, so the page is idle.
    assert!(page.next_wakeup_ms().is_none(), "a static page schedules no wakeup");

    // A4.5 per-machine measurement record for the real page.
    let measurement = measure_page(&page, 480, 160, 5);
    assert_eq!(measurement.frames, 5);
    assert!(!measurement.machine.is_empty());
    assert!(measurement.startup_ms >= 0.0);
    assert!(measurement.frame_ms >= 0.0);
    assert!(measurement.rss_kb > 0, "RSS was sampled from /proc");
    let json = measurement.to_json();
    assert!(json.contains("\"frames\":5"), "{json}");
    assert!(json.contains("\"rss_kb\":"), "{json}");
    eprintln!("a47 real-page measurement: {json}");
}

#[test]
fn untrusted_page_default_denies_route_bridge_and_contains_failure() {
    let mut page = Page::parse(UNTRUSTED_PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = host_page_policy(false);
    assert_eq!(policy.trust, PageTrust::Untrusted);
    assert!(!policy.allows_route_bridge(), "untrusted content gets no route bridge");

    // The host boundary refuses the bridge for untrusted content before
    // anything is installed.
    let refused = page.install_route_bridge_with_policy(&mut *runtime, &policy, EchoRoute);
    assert!(refused.is_err(), "the route bridge install must be refused");
    let message = refused.unwrap_err().message;
    assert!(message.contains("untrusted"), "{message}");

    let report = page
        .run_page("https://outsider.test/page", &mut *runtime, &policy, 100_000)
        .expect("untrusted page still runs under the house policy");
    assert_untrusted_report(&report);
    assert_eq!(
        runtime.eval("globalThis.__dom").unwrap(),
        JsValue::String("changed".to_string()),
        "the DOM script ran before the refused route call"
    );
    // The failure is contained: the page still renders and schedules nothing.
    let frame = page.frame(80, 40);
    assert_eq!(frame.width(), 80);
    assert!(page.next_wakeup_ms().is_none());
    assert_eq!(page.crash_count(), 0, "a script failure is not a host crash");
}

#[track_caller]
fn assert_untrusted_report(report: &jawn_web::ScriptReport) {
    assert_eq!(report.executed, 1, "only the DOM script executed");
    assert_eq!(
        report.failures.len(),
        1,
        "the refused route call is reported: {:?}",
        report.failures
    );
    let message = report.failures[0].message.to_lowercase();
    assert!(
        message.contains("callable")
            || message.contains("route")
            || message.contains("jawnos")
            || message.contains("non-object"),
        "unexpected containment message: {}",
        report.failures[0].message
    );
}

#[test]
fn house_policy_and_untrusted_presets_differ_only_by_capability() {
    let trusted: PagePolicy = PagePolicy::first_party();
    let untrusted: PagePolicy = PagePolicy::untrusted();
    assert!(trusted.allows_route_bridge());
    assert!(!untrusted.allows_route_bridge());
    assert!(trusted.max_response_bytes > untrusted.max_response_bytes);
    assert!(trusted.max_timers > untrusted.max_timers);
}
