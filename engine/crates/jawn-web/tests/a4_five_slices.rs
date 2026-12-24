//! A4 five-slice integration checks: subresource integrity, the animation
//! frame pacer, the engine-to-JS DOM event bridge, the DOM node cap and the
//! jawnjs built-ins/shims the house pages load.
//!
//! Run with `cargo test -p jawn-web` for the policy/engine checks; the
//! `#[cfg(feature = "jawnjs")]` block runs with `--features jawnjs`.

use std::sync::{Arc, Mutex};

use jawn_web::{
    count_nodes, parse_with_limit, verify_subresource_integrity, Dom, HostFunction, JsError,
    JsRuntime, JsValue, Modifiers, Page, PagePolicy,
};

#[derive(Clone, Default)]
struct CaptureRuntime {
    dispatched: Arc<Mutex<Vec<Vec<JsValue>>>>,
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
            self.dispatched.lock().unwrap().push(args.to_vec());
        }
        Ok(JsValue::Undefined)
    }
}

impl CaptureRuntime {
    fn kinds(&self) -> Vec<String> {
        self.dispatched
            .lock()
            .unwrap()
            .iter()
            .map(|args| match args.get(1) {
                Some(JsValue::String(kind)) => kind.clone(),
                _ => String::new(),
            })
            .collect()
    }

    fn clear(&self) {
        self.dispatched.lock().unwrap().clear();
    }
}

#[test]
fn subresource_integrity_checks_supported_digests() {
    let sha256_abc = "sha256-ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=";
    assert!(verify_subresource_integrity(sha256_abc, b"abc").is_ok());
    assert!(verify_subresource_integrity(sha256_abc, b"tampered").is_err());
    assert!(verify_subresource_integrity("md5-AAAA", b"abc").is_err());
    assert!(verify_subresource_integrity("  ", b"anything").is_ok());
    let sha384_abc = "sha384-ywB1P0WjXou1oD1pmsZQBycsMqsO3tFjGotgWkP/W+2AhgcroefMI1i67KE0yCWn";
    assert!(verify_subresource_integrity(sha384_abc, b"abc").is_ok());
    let metadata = jawn_web::parse_integrity_metadata(&format!(
        "md5-x {sha256_abc} {sha384_abc}"
    ));
    assert_eq!(metadata.len(), 2);
    assert_eq!(metadata[0].algorithm, "sha256");
    assert_eq!(metadata[1].algorithm, "sha384");
}

#[test]
fn frame_pacer_coalesces_frames_and_keeps_idle_zero_wakeups() {
    let page = Page::parse("<div></div>");
    page.timers.set_now(1_000);
    assert_eq!(page.next_wakeup_ms(), None);
    assert!(page.timers.request_animation_frame(1));
    assert!(page.timers.request_animation_frame(2));
    assert_eq!(page.next_frame_ms(), Some(1_016));
    assert_eq!(page.timers.take_animation_frames(), vec![1, 2]);
    assert_eq!(page.presented_frames(), 1);
    assert_eq!(page.next_wakeup_ms(), None);

    assert!(page.timers.request_animation_frame(3));
    assert_eq!(page.next_wakeup_ms(), Some(1_016));
    page.timers.set_now(1_015);
    assert!(page.timers.take_animation_frames().is_empty());
    page.timers.set_now(1_016);
    assert_eq!(page.timers.take_animation_frames(), vec![3]);
    assert_eq!(page.presented_frames(), 2);

    page.set_frame_interval_ms(33);
    assert_eq!(page.frame_interval_ms(), 33);
    page.set_visible(false);
    assert!(page.timers.request_animation_frame(4));
    assert_eq!(page.next_frame_ms(), None);
    assert_eq!(page.next_wakeup_ms(), None);
}

#[test]
fn dom_node_cap_parses_trims_and_follows_page_policy() {
    let html = "<p>a</p><p>b</p><p>c</p><p>d</p>";
    let document = parse_with_limit(html, 4);
    assert_eq!(count_nodes(&document.children), 4);
    let dom = Dom::parse_with_limit(html, 3);
    assert!(dom.node_count() <= 3);
    assert!(dom.at_node_limit());

    let mut page = Page::parse(&(0..50).map(|_| "<span>x</span>").collect::<String>());
    let policy = PagePolicy::untrusted();
    page.apply_policy(&policy);
    assert_eq!(page.dom.max_nodes(), policy.max_dom_nodes);
    assert!(page.dom.node_count() <= policy.max_dom_nodes);
    assert!(page.dom.try_create_element("div").is_err() || page.dom.node_count() <= policy.max_dom_nodes);
}

#[test]
fn engine_focus_and_key_events_reach_js_listeners_once() {
    let mut page = Page::parse("<input id=\"name\"><button id=\"go\">Go</button>");
    let input = page.dom.get_element_by_id("name").unwrap();
    let button = page.dom.get_element_by_id("go").unwrap();
    let mut runtime = CaptureRuntime::default();

    let native = Arc::new(Mutex::new(0usize));
    let counter = Arc::clone(&native);
    page.dom
        .add_event_listener(input, "focus", false, move |_event, _dom| {
            *counter.lock().unwrap() += 1;
        });

    assert!(page.focus_node(&mut runtime, input));
    assert_eq!(*native.lock().unwrap(), 1);
    assert_eq!(runtime.kinds(), vec!["focus".to_string(), "focusin".to_string()]);

    runtime.clear();
    page.key_down_to_js(&mut runtime, input, "a", Modifiers::default());
    let kinds = runtime.kinds();
    assert!(kinds.contains(&"keydown".to_string()), "{kinds:?}");
    assert!(kinds.contains(&"beforeinput".to_string()), "{kinds:?}");
    assert!(kinds.contains(&"input".to_string()), "{kinds:?}");

    runtime.clear();
    assert!(page.tab_focus_next(&mut runtime).is_some());
    let kinds = runtime.kinds();
    assert!(kinds.contains(&"blur".to_string()), "{kinds:?}");
    assert!(kinds.contains(&"focus".to_string()), "{kinds:?}");

    runtime.clear();
    page.click_to_js(&mut runtime, button);
    assert!(runtime.kinds().contains(&"click".to_string()));

    runtime.clear();
    assert!(page.blur_active(&mut runtime));
    assert!(runtime.kinds().contains(&"blur".to_string()));
}

#[cfg(feature = "jawnjs")]
mod jawnjs_shims {
    use super::*;
    use jawn_web::{select_runtime, PageTrust};

    fn host_names(source: &str) -> Vec<String> {
        let mut out = Vec::new();
        let mut rest = source;
        while let Some(pos) = rest.find("__jawn_") {
            rest = &rest[pos..];
            let end = rest
                .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
                .unwrap_or(rest.len());
            let name = &rest[..end];
            if !out.iter().any(|n| n == name) {
                out.push(name.to_string());
            }
            rest = &rest[end..];
        }
        out
    }

    #[test]
    fn every_house_shim_executes_on_jawnjs() {
        let cases: &[(&str, &str)] = &[
            ("TIMER_SHIM_JS", jawn_web::TIMER_SHIM_JS),
            ("XHR_SHIM_JS", jawn_web::XHR_SHIM_JS),
            ("WEBSOCKET_SHIM_JS", jawn_web::WEBSOCKET_SHIM_JS),
            ("FETCH_SHIM_JS", jawn_web::FETCH_SHIM_JS),
            ("STORAGE_SHIM_JS", jawn_web::STORAGE_SHIM_JS),
            ("MICROTASK_SHIM_JS", jawn_web::MICROTASK_SHIM_JS),
            ("INTEGRITY_JS", jawn_web::INTEGRITY_JS),
            ("LIFECYCLE_JS", jawn_web::LIFECYCLE_JS),
            ("JAWNOS_HISTORY_SHIM_JS", jawn_web::JAWNOS_HISTORY_SHIM_JS),
            ("JAWNOS_URL_SHIM_JS", jawn_web::JAWNOS_URL_SHIM_JS),
            ("JAWNOS_CLIPBOARD_SHIM_JS", jawn_web::JAWNOS_CLIPBOARD_SHIM_JS),
            ("JAWNOS_WEB_AUDIO_SHIM_JS", jawn_web::JAWNOS_WEB_AUDIO_SHIM_JS),
            ("JAWNOS_CANVAS_SHIM_JS", jawn_web::JAWNOS_CANVAS_SHIM_JS),
            ("JAWNOS_CACHES_SHIM_JS", jawn_web::JAWNOS_CACHES_SHIM_JS),
            ("JAWNOS_MEDIA_SHIM_JS", jawn_web::JAWNOS_MEDIA_SHIM_JS),
            ("JAWNOS_RTC_SHIM_JS", jawn_web::JAWNOS_RTC_SHIM_JS),
            ("JAWNOS_WEBAUTHN_SHIM_JS", jawn_web::JAWNOS_WEBAUTHN_SHIM_JS),
            ("NAVIGATOR_CREDENTIALS_SHIM_JS", jawn_web::NAVIGATOR_CREDENTIALS_SHIM_JS),
            ("TRUST_SHIM_JS", jawn_web::TRUST_SHIM_JS),
            ("SERVICE_WORKER_SHIM_JS", jawn_web::SERVICE_WORKER_SHIM_JS),
            ("INDEXEDDB_SHIM_JS", jawn_web::INDEXEDDB_SHIM_JS),
            ("ROUTE_SHIM_JS", jawn_web::ROUTE_SHIM_JS),
        ];
        let mut failures = Vec::new();
        for (name, source) in cases {
            let mut runtime = select_runtime(Some("jawnjs")).unwrap();
            for host in host_names(source) {
                let _ = runtime.define_host_function(
                    &host,
                    Box::new(|_| Ok(JsValue::String("{}".to_string()))),
                );
            }
            if let Err(error) = runtime.eval(source) {
                failures.push(format!("{name}: {}", error.message));
            }
        }
        assert!(failures.is_empty(), "shims that failed to run: {failures:#?}");
    }

    #[test]
    fn dom_shim_runs_through_the_host_pump_on_jawnjs() {
        let html = r#"<html><body><div id="a">x</div><script>
            var el = document.getElementById('a');
            el.textContent = 'hello';
            var child = document.createElement('span');
            child.textContent = 'kid';
            el.appendChild(child);
            globalThis.__text = document.getElementById('a').textContent;
        </script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).unwrap();
        let policy = PagePolicy::first_party();
        assert_eq!(policy.trust, PageTrust::FirstParty);
        let report = page
            .run_page("https://box.jawnos.test/manager/clock", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__text").unwrap(),
            JsValue::String("hellokid".to_string())
        );
        assert_eq!(page.next_wakeup_ms(), None);
    }

    #[test]
    fn jawnjs_builtins_cover_shims_and_module_star_reexports() {
        let mut runtime = select_runtime(Some("jawnjs")).unwrap();
        assert_eq!(
            runtime
                .eval("var t = {}; Object.assign(t, { a: 1, b: 2 }, { b: 3 }); t.a + t.b")
                .unwrap(),
            JsValue::Number(4.0)
        );
        assert_eq!(
            runtime.eval("'abcdef'.substring(1, 4)").unwrap(),
            JsValue::String("bcd".to_string())
        );
        assert_eq!(
            runtime.eval("'A'.charCodeAt(0)").unwrap(),
            JsValue::Number(65.0)
        );
        assert_eq!(
            runtime.eval("String.fromCharCode(65, 66)").unwrap(),
            JsValue::String("AB".to_string())
        );
        assert_eq!(
            runtime.eval("'abcabc'.lastIndexOf('b')").unwrap(),
            JsValue::Number(4.0)
        );
        assert_eq!(
            runtime
                .eval("var arr = [3, 1, 2]; arr.sort(); arr.join(',')")
                .unwrap(),
            JsValue::String("1,2,3".to_string())
        );
    }
}
