//! A4 next five-slice integration checks: module namespace re-export,
//! `<noscript>` raw text, the engine pointer/touch/wheel/IME event bridge,
//! house storage eviction and the DOM host re-entrancy boundary.

use std::sync::{Arc, Mutex};

use jawn_web::{
    static_imports, transform_module, with_host_boundary, HostFunction, JsError, JsRuntime,
    JsValue, Page, ReentrancyGuard, Storage, StorageArea, StorageError, StoragePolicy,
    MAX_HOST_REENTRANCY_DEPTH,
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
    fn clear(&self) {
        self.dispatched.lock().unwrap().clear();
    }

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

    fn args_for(&self, kind: &str) -> Vec<JsValue> {
        self.dispatched
            .lock()
            .unwrap()
            .iter()
            .find(|args| matches!(args.get(1), Some(JsValue::String(name)) if name == kind))
            .cloned()
            .unwrap_or_default()
    }
}

#[test]
fn namespace_re_export_parses_and_collects_its_dependency() {
    let transformed = transform_module("export * as nested from \"./nested.js\";").unwrap();
    assert!(transformed
        .body
        .contains("Object.defineProperty(__exports, \"nested\""));
    assert!(transformed.body.contains("__jawn_module(\"./nested.js\")"));
    assert_eq!(
        static_imports("export * as nested from \"./nested.js\";").unwrap(),
        vec!["./nested.js".to_string()]
    );
}

#[test]
fn noscript_markup_is_inert_raw_text() {
    let page = Page::parse(
        "<body><noscript><script>bad()</script><img src=x onerror=go()></noscript>\
         <script>good()</script></body>",
    );
    let scripts = page.scripts();
    assert!(
        scripts.iter().all(|script| !script.contains("bad()")),
        "<noscript> content must not be collected as a script: {scripts:?}"
    );
    assert!(scripts.iter().any(|script| script.contains("good()")));
}

#[test]
fn engine_pointer_touch_wheel_and_ime_events_reach_js_listeners() {
    let mut page = Page::parse("<input id=\"name\"><div id=\"pad\">Pad</div>");
    let input = page.dom.get_element_by_id("name").unwrap();
    let pad = page.dom.get_element_by_id("pad").unwrap();
    let mut runtime = CaptureRuntime::default();

    page.pointer_down_to_js(&mut runtime, pad, 7, "touch", true, 10, 20, 0);
    assert!(runtime.kinds().contains(&"pointerdown".to_string()));
    let args = runtime.args_for("pointerdown");
    assert_eq!(args.get(17), Some(&JsValue::Number(7.0)));
    assert_eq!(args.get(18), Some(&JsValue::String("touch".to_string())));
    assert_eq!(args.get(19), Some(&JsValue::Bool(true)));
    assert_eq!(args.get(9), Some(&JsValue::Number(0.0)));
    assert_eq!(args.get(11), Some(&JsValue::Number(10.0)));
    assert_eq!(args.get(12), Some(&JsValue::Number(20.0)));

    runtime.clear();
    page.pointer_move_to_js(&mut runtime, pad, 7, "pen", false, 12, 22, 1);
    let args = runtime.args_for("pointermove");
    assert_eq!(args.get(18), Some(&JsValue::String("pen".to_string())));
    assert_eq!(args.get(19), Some(&JsValue::Bool(false)));
    assert_eq!(args.get(10), Some(&JsValue::Number(1.0)));
    assert_eq!(args.get(11), Some(&JsValue::Number(12.0)));

    runtime.clear();
    page.pointer_up_to_js(&mut runtime, pad, 7, "touch", true, 12, 22, 0);
    assert!(runtime.kinds().contains(&"pointerup".to_string()));
    assert_eq!(runtime.args_for("pointerup").get(10), Some(&JsValue::Number(0.0)));

    runtime.clear();
    page.pointer_cancel_to_js(&mut runtime, pad, 7, "touch", true, 12, 22);
    assert!(runtime.kinds().contains(&"pointercancel".to_string()));

    runtime.clear();
    page.touch_start_to_js(&mut runtime, pad, 3, 5, 6);
    let args = runtime.args_for("touchstart");
    assert_eq!(args.get(17), Some(&JsValue::Number(3.0)));
    assert_eq!(args.get(18), Some(&JsValue::String("touch".to_string())));
    assert_eq!(args.get(11), Some(&JsValue::Number(5.0)));
    assert_eq!(args.get(12), Some(&JsValue::Number(6.0)));

    runtime.clear();
    page.touch_move_to_js(&mut runtime, pad, 3, 7, 8);
    assert!(runtime.kinds().contains(&"touchmove".to_string()));
    runtime.clear();
    page.touch_end_to_js(&mut runtime, pad, 3, 9, 10);
    assert!(runtime.kinds().contains(&"touchend".to_string()));
    runtime.clear();
    page.touch_cancel_to_js(&mut runtime, pad, 3, 9, 10);
    assert!(runtime.kinds().contains(&"touchcancel".to_string()));

    runtime.clear();
    page.wheel_to_js(&mut runtime, pad, 4, -12, 30, 40);
    let args = runtime.args_for("wheel");
    assert_eq!(args.get(15), Some(&JsValue::Number(4.0)));
    assert_eq!(args.get(16), Some(&JsValue::Number(-12.0)));
    assert_eq!(args.get(11), Some(&JsValue::Number(30.0)));
    assert_eq!(args.get(12), Some(&JsValue::Number(40.0)));

    runtime.clear();
    assert!(page.composition_start_to_js(&mut runtime, input));
    assert!(page.composition_update_to_js(&mut runtime, input, "zh"));
    assert!(page.composition_commit_to_js(&mut runtime, input, "zh"));
    let kinds = runtime.kinds();
    for kind in ["compositionstart", "compositionupdate", "compositionend", "input"] {
        assert!(
            kinds.contains(&kind.to_string()),
            "missing {kind} in {kinds:?}"
        );
    }
    assert_eq!(page.dom.value(input).as_deref(), Some("zh"));

    runtime.clear();
    assert!(page.insert_text_to_js(&mut runtime, input, "!"));
    assert!(runtime.kinds().contains(&"input".to_string()));
    assert_eq!(page.dom.value(input).as_deref(), Some("zh!"));
    runtime.clear();
    assert!(page.delete_backward_to_js(&mut runtime, input));
    assert_eq!(page.dom.value(input).as_deref(), Some("zh"));
    runtime.clear();
    assert!(page.dom.set_selection(input, 0, 0));
    assert!(page.delete_forward_to_js(&mut runtime, input));
    assert_eq!(page.dom.value(input).as_deref(), Some("h"));
}

#[test]
fn house_storage_evicts_least_recently_used_and_can_refuse() {
    let mut policy = StoragePolicy::house().with_eviction(true);
    policy.quota_bytes = 8;
    let storage = Storage::with_policy(policy);
    storage
        .set_item("https://example.com", StorageArea::Local, "a", "111")
        .unwrap();
    storage
        .set_item("https://example.com", StorageArea::Local, "b", "222")
        .unwrap();
    assert_eq!(
        storage
            .get_item("https://example.com", StorageArea::Local, "a")
            .as_deref(),
        Some("111")
    );
    storage
        .set_item("https://example.com", StorageArea::Local, "c", "333")
        .unwrap();
    assert_eq!(
        storage.get_item("https://example.com", StorageArea::Local, "b"),
        None,
        "the least recently used entry is evicted"
    );
    assert_eq!(
        storage
            .get_item("https://example.com", StorageArea::Local, "a")
            .as_deref(),
        Some("111")
    );
    assert!(matches!(
        storage.set_item(
            "https://example.com",
            StorageArea::Local,
            "huge",
            "0123456789"
        ),
        Err(StorageError::QuotaExceeded { .. })
    ));

    let refusing = StoragePolicy::house().with_eviction(false);
    let mut refusing = refusing;
    refusing.quota_bytes = 8;
    let storage = Storage::with_policy(refusing);
    storage
        .set_item("https://example.com", StorageArea::Local, "a", "111")
        .unwrap();
    storage
        .set_item("https://example.com", StorageArea::Local, "b", "222")
        .unwrap();
    assert!(matches!(
        storage.set_item("https://example.com", StorageArea::Local, "c", "333"),
        Err(StorageError::QuotaExceeded { .. })
    ));
    assert_eq!(storage.length("https://example.com", StorageArea::Local), 2);
}

#[test]
fn host_boundary_refuses_deep_reentrancy_and_recovers() {
    let mut held = Vec::new();
    for _ in 0..MAX_HOST_REENTRANCY_DEPTH {
        held.push(ReentrancyGuard::enter().unwrap());
    }
    let error = with_host_boundary(&[], 0, 0, |_| Ok(())).unwrap_err();
    assert!(error.message.contains("re-entrancy"), "{}", error.message);
    drop(held);
    assert!(with_host_boundary(&[], 0, 0, |_| Ok(())).is_ok());
    assert!(ReentrancyGuard::enter().is_ok());
}
