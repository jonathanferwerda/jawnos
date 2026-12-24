//! A4.1/A4.3 dynamic first-party assets integration test.
//!
//! Drives the public `Page`/`ScriptPolicy` API: a page appends and switches a
//! same-origin `<script>` and `<link rel="stylesheet">` at runtime with no
//! reload, while an outsider origin is refused.

use jawn_web::{
    run_document_scripts, HeaderMap, HostFunction, HttpResponse, JsError, JsRuntime, JsValue,
    Network, Page, ScriptPolicy, ScriptedTransport,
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
        "dynamic-assets-test"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.evals.push(source.to_string());
        Ok(JsValue::Undefined)
    }

    fn define_host_function(
        &mut self,
        _name: &str,
        _func: HostFunction,
    ) -> Result<(), JsError> {
        Ok(())
    }

    fn call_global(&mut self, _name: &str, _args: &[JsValue]) -> Result<JsValue, JsError> {
        Ok(JsValue::Undefined)
    }
}

fn response(body: &[u8]) -> HttpResponse {
    HttpResponse {
        status: 200,
        status_text: String::new(),
        headers: HeaderMap::new(),
        body: body.to_vec(),
        url: String::new(),
        from_cache: false,
    }
}

fn has_rule(page: &Page, value: &str) -> bool {
    page.stylesheet.rules.iter().any(|rule| {
        rule.declarations
            .iter()
            .any(|declaration| declaration.property == "color" && declaration.value == value)
    })
}

#[test]
fn dynamic_script_and_stylesheet_switch_without_reload() {
    let mut page = Page::parse("<head></head><body></body>");
    page.network = Network::with_transport(ScriptedTransport::new(vec![
        Ok(response(b"p { color: red; }")),
        Ok(response(b"dynamic_call();")),
        Ok(response(b"p { color: blue; }")),
    ]));

    let head = page.dom.head().unwrap();
    let body = page.dom.body().unwrap();
    let link = page.dom.create_element("link");
    page.dom.set_attribute(link, "rel", "stylesheet").unwrap();
    page.dom.set_attribute(link, "href", "/css/one.css").unwrap();
    page.dom.append_child(head, link).unwrap();
    let script = page.dom.create_element("script");
    page.dom.set_attribute(script, "src", "/js/house.js").unwrap();
    page.dom.append_child(body, script).unwrap();

    let policy = ScriptPolicy::first_party();
    let mut runtime = TestRuntime::new();
    let report = page
        .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
        .unwrap();
    assert!(report.ok(), "{report:?}");
    assert_eq!(report.scripts.executed, 1, "{report:?}");
    assert_eq!(report.styles_loaded, 1, "{report:?}");
    assert!(runtime
        .evals
        .iter()
        .any(|script| script == "dynamic_call();"));
    assert!(has_rule(&page, "red"));

    page.dom.set_attribute(link, "href", "/css/two.css").unwrap();
    let switched = page
        .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
        .unwrap();
    assert_eq!(switched.styles_loaded, 1, "{switched:?}");
    assert!(has_rule(&page, "blue"));
    assert!(!has_rule(&page, "red"));
}

#[test]
fn outsider_dynamic_script_is_refused_by_policy() {
    let mut page = Page::parse("<body></body>");
    let body = page.dom.body().unwrap();
    let script = page.dom.create_element("script");
    page.dom
        .set_attribute(script, "src", "https://outsider.test/evil.js")
        .unwrap();
    page.dom.append_child(body, script).unwrap();
    let policy = ScriptPolicy::house();
    let mut runtime = TestRuntime::new();
    let report = page
        .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
        .unwrap();
    assert_eq!(report.scripts.executed, 0, "{report:?}");
    assert!(report
        .scripts
        .failures
        .iter()
        .any(|failure| failure.phase == "policy"));
    assert!(!runtime
        .evals
        .iter()
        .any(|script| script.contains("evil")));
}

#[test]
fn dynamic_inline_script_ignored_when_inline_is_disabled() {
    let mut page = Page::parse("<body></body>");
    let body = page.dom.body().unwrap();
    let script = page.dom.create_element("script");
    page.dom.set_text_content(script, "inline_call();").unwrap();
    page.dom.append_child(body, script).unwrap();
    let policy = ScriptPolicy::strict();
    let mut runtime = TestRuntime::new();
    let report = page
        .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
        .unwrap();
    assert_eq!(report.scripts.executed, 0, "{report:?}");
    assert!(!runtime
        .evals
        .iter()
        .any(|script| script.contains("inline_call")));
}

#[test]
fn run_document_scripts_still_merges_into_the_report_shape() {
    let page = Page::parse("<script>one()</script>");
    let mut runtime = TestRuntime::new();
    let report = run_document_scripts(
        &page,
        "https://jawnos.test/manager",
        &mut runtime,
        &ScriptPolicy::first_party(),
        0,
    );
    assert_eq!(report.executed, 1, "{report:?}");
}
