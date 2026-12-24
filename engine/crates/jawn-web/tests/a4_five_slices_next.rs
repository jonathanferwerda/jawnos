//! A4 five-slice integration checks: script error locations, multi-name module
//! exports, form validation/submission JS bindings, report-only CSP violations
//! and the document/window surface (readyState, visibility, cookies, window
//! listeners, screen and scroll offsets).

use std::sync::{Arc, Mutex};

use jawn_web::{
    parse_error_location, transform_module, ContentSecurityPolicy, CspReportLog, CspViolation,
    HostFunction, JsError, JsRuntime, JsValue, Page, PagePolicy, ScriptPolicy,
    MAX_CSP_VIOLATIONS,
};

/// Records every host function registered by a shim install so the test can
/// call one by name, and keeps the evaluated shim source.
#[derive(Default)]
struct HostRuntime {
    hosts: Vec<(String, HostFunction)>,
    evals: Vec<String>,
}

impl HostRuntime {
    fn has_host(&self, name: &str) -> bool {
        self.hosts.iter().any(|(key, _)| key == name)
    }
}

impl JsRuntime for HostRuntime {
    fn name(&self) -> &str {
        "host"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.evals.push(source.to_string());
        Ok(JsValue::Undefined)
    }

    fn define_host_function(&mut self, name: &str, func: HostFunction) -> Result<(), JsError> {
        self.hosts.push((name.to_string(), func));
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        let index = self
            .hosts
            .iter()
            .position(|(key, _)| key == name)
            .ok_or_else(|| JsError::new(format!("unknown host function: {name}")))?;
        (self.hosts[index].1)(args)
    }
}

#[derive(Clone, Default)]
struct CaptureRuntime {
    dispatched: Arc<Mutex<Vec<String>>>,
}

impl JsRuntime for CaptureRuntime {
    fn name(&self) -> &str {
        "capture"
    }

    fn eval(&mut self, _source: &str) -> Result<JsValue, JsError> {
        Ok(JsValue::Undefined)
    }

    fn define_host_function(&mut self, _name: &str, _func: HostFunction) -> Result<(), JsError> {
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        if name == "__jawn_dom_dispatch_js" {
            if let Some(JsValue::String(kind)) = args.get(1) {
                self.dispatched.lock().unwrap().push(kind.clone());
            }
        }
        Ok(JsValue::Undefined)
    }
}

#[test]
fn script_error_location_parses_backend_messages() {
    assert_eq!(
        parse_error_location("lex error on line 3: bad token"),
        (Some(3), None)
    );
    assert_eq!(
        parse_error_location("SyntaxError: unexpected token on line 7, column 12"),
        (Some(7), Some(12))
    );
    assert_eq!(
        parse_error_location("/app/main.js:4:6: cannot parse"),
        (Some(4), Some(6))
    );
    assert_eq!(parse_error_location("script stopped"), (None, None));
    assert_eq!(
        parse_error_location("fetch https://example.test:8443/a.js failed"),
        (None, None),
        "a URL port is not a line number"
    );
}

#[test]
fn script_failure_formats_its_location_and_reaches_the_console() {
    struct Failing;
    impl JsRuntime for Failing {
        fn name(&self) -> &str {
            "failing"
        }
        fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
            if source.contains("boom()") {
                // A typical jawnjs/SpiderMonkey parse error with a line.
                return Err(JsError::new("lex error on line 9: unterminated string"));
            }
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

    let page = Page::parse("<script>boom()</script>");
    let mut runtime = Failing;
    let report = page.run_page_scripts(
        "https://example.test/page",
        &mut runtime,
        &ScriptPolicy::house(),
        0,
    );
    assert_eq!(report.executed, 0, "{report:?}");
    let failure = report
        .failures
        .iter()
        .find(|failure| failure.phase == "eval")
        .expect("an eval failure");
    assert_eq!(failure.line, Some(9));
    assert_eq!(failure.location(), "<inline>:9");
    assert!(failure.summary().contains("<inline>:9 [eval]"));
}

#[test]
fn multi_name_module_exports_bind_every_name() {
    let transformed = transform_module(
        "export const a = 1, b = \"x, y\", c;\n\
         export let first = f(1, 2), second = 3;\n",
    )
    .unwrap();
    for name in ["a", "b", "c", "first", "second"] {
        assert!(
            transformed.body.contains(&format!(
                "Object.defineProperty(__exports, \"{name}\", {{ enumerable: true, configurable: true, get: function () {{ return {name}; }} }});"
            )),
            "missing export getter for {name}: {}",
            transformed.body
        );
    }
    // Top-level commas inside strings and parens do not split declarators.
    assert!(transformed.body.contains("const a = 1, b = \"x, y\", c;"));
    // Destructuring exports are refused as a contained syntax error.
    assert!(transform_module("export const { a } = obj;").is_err());
}

#[test]
fn form_validation_and_submission_bindings_answer_scripts() {
    let mut page = Page::parse(
        "<form id=\"f\" action=\"/save\" method=\"post\">\
           <input id=\"name\" name=\"n\" required>\
           <input id=\"mail\" name=\"m\" type=\"email\" value=\"bad\">\
         </form>",
    );
    let form = page.dom.get_element_by_id("f").unwrap();
    let name = page.dom.get_element_by_id("name").unwrap();
    let mail = page.dom.get_element_by_id("mail").unwrap();
    let mut runtime = HostRuntime::default();
    // The page's own script install is enough here: storage/network/timers are
    // not needed to drive the DOM bindings.
    let report = page.run_page(
        "https://example.test/form",
        &mut runtime,
        &PagePolicy::first_party(),
        0,
    );
    assert!(report.is_ok(), "{report:?}");
    let shim = runtime
        .evals
        .iter()
        .find(|script| script.contains("reportValidity"))
        .expect("the DOM shim installed")
        .clone();
    for needle in [
        "get validationMessage()",
        "setCustomValidity: function",
        "requestSubmit: function",
        "submit: function",
        "reset: function",
        "document, 'readyState'",
        "document, 'visibilityState'",
        "document, 'hidden'",
        "document, 'cookie'",
        "document, 'defaultView'",
        "globalThis.addEventListener",
        "devicePixelRatio",
        "globalThis.screen",
        "pageXOffset",
    ] {
        assert!(shim.contains(needle), "DOM shim missing {needle}");
    }
    for host in [
        "__jawn_dom_validity_json",
        "__jawn_dom_validation_message",
        "__jawn_dom_check_validity",
        "__jawn_dom_report_validity",
        "__jawn_dom_set_custom_validity",
        "__jawn_dom_form_submit",
        "__jawn_dom_form_request_submit",
        "__jawn_dom_form_reset",
        "__jawn_dom_visible",
    ] {
        assert!(runtime.has_host(host), "missing host function {host}");
    }
    assert_eq!(
        page.dom.validation_message(name),
        "Please fill out this field."
    );
    assert!(!page.dom.check_validity(name));
    assert!(!page.dom.report_validity(form));
    // Script submit skips constraint validation; requestSubmit validates.
    assert!(page.dom.script_submit_form(form).is_some());
    assert!(page.dom.submit_form_with(form, None).is_none());
    assert!(page.dom.set_custom_validity(mail, "address taken"));
    assert_eq!(page.dom.validation_message(mail), "address taken");
    page.dom.set_custom_validity(mail, "");
    assert!(page.dom.validation_message(mail).contains("valid"));
}

#[test]
fn report_only_csp_never_blocks_and_records_violations() {
    let mut csp = ContentSecurityPolicy::parse_report_only("script-src 'self'");
    assert!(csp.has_report_only());
    assert_eq!(csp.enforcing_len(), 0);
    assert!(csp.allows(
        "connect-src",
        "https://app.test/",
        "https://other.test/x"
    ));
    assert!(csp.allows_inline_script_with(None, "run()"));
    assert!(csp.report_only_would_block(
        "script-src",
        "https://app.test/",
        "https://other.test/a.js"
    ));
    assert!(csp.report_only_inline_script_would_block(None, "run()"));

    let page = Page::parse(
        "<meta http-equiv=\"Content-Security-Policy-Report-Only\" \
             content=\"script-src 'self'\">\
         <script>run()</script>",
    );
    let mut runtime = CaptureRuntime::default();
    let report = page.run_page_scripts(
        "https://app.test/page",
        &mut runtime,
        &ScriptPolicy::house(),
        0,
    );
    assert!(report.failures.is_empty(), "{report:?}");
    assert_eq!(report.executed, 1, "report-only never blocks a script");
    let violations = page.csp_violations();
    assert_eq!(violations.len(), 1, "{violations:?}");
    assert_eq!(violations[0].directive, "script-src");
    assert_eq!(violations[0].blocked_uri, "<inline>");
    assert!(violations[0].line().contains("report-only csp violation"));
    assert_eq!(page.take_csp_violations().len(), 1);
    assert!(page.csp_violations().is_empty());

    // The log is bounded so a hostile page cannot grow it without limit.
    let log = CspReportLog::new();
    for index in 0..(MAX_CSP_VIOLATIONS + 4) {
        log.record(CspViolation {
            directive: "script-src".to_string(),
            blocked_uri: format!("https://x.test/{index}"),
            document_uri: "https://app.test/".to_string(),
        });
    }
    assert_eq!(log.len(), MAX_CSP_VIOLATIONS);
}

#[test]
fn document_visibility_and_window_surface_reach_page_scripts() {
    let mut page = Page::parse("<body><div id=\"x\">hi</div></body>");
    let mut runtime = HostRuntime::default();
    page.run_page(
        "https://house.test/app",
        &mut runtime,
        &PagePolicy::first_party(),
        0,
    )
    .unwrap();
    let shim = runtime
        .evals
        .iter()
        .find(|script| script.contains("visibilityState"))
        .expect("the document/window shim installed")
        .clone();
    for needle in [
        "__jawn_dom_visible",
        "globalThis.__jawn_set_ready_state",
        "globalThis.removeEventListener",
        "globalThis.dispatchEvent",
        "globalThis.scrollTo",
        "globalThis.scrollBy",
        "scrollX",
        "scrollY",
        "innerHeight",
    ] {
        assert!(shim.contains(needle), "window shim missing {needle}");
    }
    assert!(runtime.has_host("__jawn_dom_visible"));
    assert!(page.is_visible());
    page.set_visible(false);
    assert!(!page.is_visible(), "hiding the view flips document.visibilityState");
    // Window scrolling reads the root element's offset.
    let root = page.dom.document_element().expect("an html element");
    assert_eq!(page.dom.scroll_offset(root), (0, 0));
    assert_eq!(page.dom.set_scroll_offset(root, 12, 34), (12, 34));
    assert_eq!(page.dom.scroll_offset(root), (12, 34));
}
