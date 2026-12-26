//! A4.4 policy refusal matrix: one test per house-policy refusal — third-party
//! and script cookies, over-quota or disallowed storage, the untrusted route
//! bridge, the timer cap and delay clamp, the DOM node cap, the network body
//! cap, the privacy-filtered console and the stylesheet caps.

use std::collections::HashMap;

use jawn_web::{
    clamp_delay_ms, count_nodes, parse_with_limit, privacy_filter_text, CookieJar, CookiePolicy,
    HeaderMap, HostFunction, HttpResponse, JsError, JsRuntime, JsValue, Network, Page, PagePolicy,
    RequestInit, RouteCall, RouteTransport, ScriptedTransport, Storage, StorageArea, StorageError,
    StoragePolicy, StyleSheet, TimerError, TimerQueue, MAX_TIMER_DELAY_MS, MIN_TIMER_DELAY_MS,
};

struct NoopRuntime {
    host: HashMap<String, HostFunction>,
}

impl NoopRuntime {
    fn new() -> NoopRuntime {
        NoopRuntime {
            host: HashMap::new(),
        }
    }
}

impl JsRuntime for NoopRuntime {
    fn name(&self) -> &str {
        "policy-refusal-noop"
    }

    fn eval(&mut self, _source: &str) -> Result<JsValue, JsError> {
        Ok(JsValue::Undefined)
    }

    fn define_host_function(
        &mut self,
        name: &str,
        func: HostFunction,
    ) -> Result<(), JsError> {
        self.host.insert(name.to_string(), func);
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        if let Some(func) = self.host.get_mut(name) {
            func(args)
        } else {
            Ok(JsValue::Undefined)
        }
    }
}

struct EchoRoute;

impl RouteTransport for EchoRoute {
    fn call(&mut self, _call: &RouteCall) -> Result<String, JsError> {
        Ok("{}".to_string())
    }
}

fn response(body: Vec<u8>) -> HttpResponse {
    HttpResponse {
        status: 200,
        status_text: String::new(),
        headers: HeaderMap::new(),
        body,
        url: String::new(),
        from_cache: false,
    }
}

#[test]
fn third_party_and_script_cookies_are_refused_under_house_policy() {
    let jar = CookieJar::with_policy(CookiePolicy::house());
    jar.store_set_cookie(
        "https://tracker.test/pixel",
        "tid=abc; SameSite=None; Secure",
        0,
    )
    .unwrap();
    // Same-site requests still carry the cookie; a third-party site does not.
    let same = jar.header_for_request(
        "https://tracker.test/x",
        Some("https://tracker.test/"),
        "GET",
        false,
        0,
    );
    assert!(same.contains("tid=abc"), "{same}");
    let cross = jar.cookies_for_request(
        "https://tracker.test/x",
        Some("https://jawnos.test/"),
        "GET",
        false,
        0,
    );
    assert!(cross.is_empty(), "third-party cookies are blocked: {cross:?}");

    // Page script cannot write cookies under the house policy.
    let err = jar
        .store_cookie_from_script("https://jawnos.test/", "a=1", 0)
        .unwrap_err();
    assert!(err.to_string().contains("refused"), "{err}");
}

#[test]
fn over_quota_and_disallowed_storage_are_refused() {
    let storage = Storage::with_policy(StoragePolicy::house());
    let quota = storage.quota();
    let big = "x".repeat(quota + 1);
    let err = storage
        .set_item("https://jawnos.test/", StorageArea::Local, "k", &big)
        .unwrap_err();
    assert!(
        matches!(err, StorageError::QuotaExceeded { .. }),
        "over-quota storage is refused: {err}"
    );

    let strict = Storage::with_policy(StoragePolicy::strict());
    let err = strict
        .set_item("https://jawnos.test/", StorageArea::Local, "k", "v")
        .unwrap_err();
    assert!(
        matches!(err, StorageError::NotAllowed(_)),
        "localStorage is refused by the strict policy: {err}"
    );
}

#[test]
fn untrusted_route_bridge_is_refused() {
    let page = Page::parse("<body></body>");
    let mut runtime = NoopRuntime::new();
    let policy = PagePolicy::untrusted();
    assert!(!policy.allows_route_bridge());
    let err = page
        .install_route_bridge_with_policy(&mut runtime, &policy, EchoRoute)
        .unwrap_err();
    assert!(
        err.message.contains("untrusted") || err.message.contains("refused"),
        "{}",
        err.message
    );
}

#[test]
fn timer_cap_refuses_and_delay_is_clamped() {
    assert_eq!(clamp_delay_ms(0), MIN_TIMER_DELAY_MS);
    assert_eq!(clamp_delay_ms(u64::MAX), MAX_TIMER_DELAY_MS);

    let timers = TimerQueue::with_limits(2);
    timers.set_timer(1, 100, false).unwrap();
    timers.set_timer(2, 100, false).unwrap();
    let err = timers.set_timer(3, 100, false).unwrap_err();
    assert!(
        matches!(err, TimerError::LimitReached { limit: 2 }),
        "a timer over the cap is refused: {err}"
    );
}

#[test]
fn dom_node_cap_truncates_and_refuses_growth() {
    let doc = parse_with_limit("<div><span>a</span><span>b</span><span>c</span></div>", 3);
    assert!(count_nodes(&doc.children) <= 3, "the parsed document is truncated to the cap");

    let mut page = Page::parse("<body><p>one</p></body>");
    let mut policy = PagePolicy::untrusted();
    policy.max_dom_nodes = 4;
    page.apply_policy(&policy);
    assert_eq!(page.dom.max_nodes(), 4);
    while page.dom.node_count() < 4 {
        let _ = page.dom.try_create_element("div");
    }
    assert!(
        page.dom.try_create_element("div").is_err() || page.dom.node_count() <= 4,
        "DOM growth past the cap is refused"
    );
}

#[test]
fn network_console_and_stylesheet_caps_refuse() {
    let transport = ScriptedTransport::new(vec![Ok(response(vec![b'x'; 16]))]);
    let network = Network::with_transport(transport);
    network.set_max_response_bytes(4);
    let err = network
        .fetch(
            "https://jawnos.test/",
            "/big",
            &RequestInit::default(),
            &CookieJar::new(),
            0,
        )
        .unwrap_err();
    assert!(err.to_string().contains("limit"), "the network cap refuses: {err}");

    let scrubbed = privacy_filter_text("password=hunter2");
    assert!(!scrubbed.contains("hunter2"), "the privacy filter scrubs: {scrubbed}");

    let capped = StyleSheet::parse_limited(
        ".a{color:red}.b{color:blue}.c{color:green}",
        1000,
        2,
        10,
    );
    assert_eq!(capped.rules.len(), 2, "the stylesheet rule cap refuses extra rules");
}
