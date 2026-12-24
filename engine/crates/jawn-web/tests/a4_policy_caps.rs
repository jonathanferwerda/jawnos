//! A4.4 house-policy caps integration test: per-policy network body caps,
//! privacy-filtered console/error logging with rate limits, and stylesheet caps
//! plus the broadened house user stylesheet.

use std::collections::HashMap;
use std::sync::Arc;

use jawn_web::{
    ConsoleLevel, CookieJar, HeaderMap, HostFunction, HttpResponse, JsError, JsRuntime, JsValue,
    Network, Page, PagePolicy, RequestInit, ScriptedTransport, StyleSheet,
};

struct FakeRuntime {
    host: HashMap<String, HostFunction>,
}

impl FakeRuntime {
    fn new() -> FakeRuntime {
        FakeRuntime {
            host: HashMap::new(),
        }
    }

    fn call_host(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        let func = self
            .host
            .get_mut(name)
            .ok_or_else(|| JsError::new(format!("missing host function {name}")))?;
        func(args)
    }
}

impl JsRuntime for FakeRuntime {
    fn name(&self) -> &str {
        "policy-caps-test"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        if source.contains("console_leak") {
            self.call_host("__jawn_console", &["log".into(), "password=hunter2".into()])?;
        } else if source.contains("script_boom") {
            return Err(JsError::new(
                "ReferenceError: secret_token=abc123 is undefined",
            ));
        }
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
        if self.host.contains_key(name) {
            self.call_host(name, args)
        } else {
            Ok(JsValue::Undefined)
        }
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
fn network_body_cap_refuses_oversize_and_follows_page_policy() {
    let transport = ScriptedTransport::new(vec![Ok(response(vec![b'x'; 32]))]);
    let network = Network::with_transport(transport);
    network.set_max_response_bytes(8);
    assert_eq!(network.max_response_bytes(), 8);
    let error = network
        .fetch(
            "https://jawnos.test/",
            "/big",
            &RequestInit::default(),
            &CookieJar::new(),
            0,
        )
        .unwrap_err();
    assert!(
        error.to_string().contains("over the 8 byte limit"),
        "{}",
        error
    );

    let mut page = Page::parse("<body></body>");
    let policy = PagePolicy::untrusted();
    page.apply_policy(&policy);
    assert_eq!(page.network.max_response_bytes(), policy.max_response_bytes);
}

#[test]
fn page_console_filters_secrets_and_logs_script_failures() {
    let mut page = Page::parse("<script>console_leak()</script>");
    let mut runtime = FakeRuntime::new();
    let policy = PagePolicy::first_party();
    page.run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .unwrap();
    let entries = page.take_console();
    assert!(
        entries
            .iter()
            .any(|entry| entry.message.contains("password=[redacted]")),
        "{entries:?}"
    );
    assert!(entries.iter().all(|entry| !entry.message.contains("hunter2")));

    let mut failing = Page::parse("<script>script_boom()</script>");
    let mut runtime = FakeRuntime::new();
    failing
        .run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .unwrap();
    let entries = failing.take_console();
    assert!(
        entries
            .iter()
            .any(|entry| entry.level == ConsoleLevel::Error
                && entry.message.contains("[redacted]")),
        "{entries:?}"
    );
    assert!(entries.iter().all(|entry| !entry.message.contains("abc123")));
}

#[test]
fn console_rate_limit_and_custom_privacy_filter() {
    let mut page = Page::parse("<body></body>");
    let mut policy = PagePolicy::first_party();
    policy.console_messages = 1;
    page.apply_policy(&policy);
    assert!(page.console.record(ConsoleLevel::Log, "one"));
    assert!(!page.console.record(ConsoleLevel::Log, "two"));
    assert_eq!(page.console.dropped_count(), 1);
    let taken = page.take_console();
    assert_eq!(taken.len(), 1);
    // A drain starts a new window.
    assert!(page.console.record(ConsoleLevel::Log, "after drain"));
    let _ = page.take_console();

    page.set_console_privacy_filter(Arc::new(|text| text.replace("pepper", "***")));
    page.console.record(ConsoleLevel::Log, "the pepper line");
    assert!(page
        .take_console()
        .iter()
        .any(|entry| entry.message == "the *** line"));
}

#[test]
fn stylesheet_caps_and_broadened_house_rules() {
    let truncated = StyleSheet::parse_limited("p { color: red }", 8, 10, 10);
    assert!(truncated.rules.is_empty());
    let capped = StyleSheet::parse_limited(
        ".a{color:red}.b{color:blue}.c{color:green}",
        1000,
        2,
        10,
    );
    assert_eq!(capped.rules.len(), 2);
    let declarations = StyleSheet::parse_limited(
        "p { color: red; background: blue; padding: 1px; }",
        1000,
        10,
        2,
    );
    assert_eq!(declarations.rules[0].declarations.len(), 2);

    let mut page = Page::parse(
        "<style>.a{color:red}.b{color:blue}.c{color:green}</style><body><p>x</p></body>",
    );
    let mut policy = PagePolicy::untrusted();
    policy.styles.max_rules = 2;
    page.apply_policy(&policy);
    assert_eq!(page.stylesheet.rules.len(), 2);
    assert!(!page.stylesheet.user_rules.is_empty());
    assert!(page.stylesheet.user_rules.iter().any(|rule| rule
        .declarations
        .iter()
        .any(|declaration| declaration.property == "font-size")));
    assert!(page.stylesheet.user_rules.iter().any(|rule| rule
        .declarations
        .iter()
        .any(|declaration| declaration.property == "display"
            && declaration.value == "none")));
}
