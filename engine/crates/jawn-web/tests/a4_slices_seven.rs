//! A4 next five-slice integration checks: seam global/property/receiver calls,
//! jawnjs heap/time budgets, jawnjs built-in breadth, the storage/cookie and
//! WebSocket host boundary, and console privacy filtering of URL/query
//! credentials.

use jawn_web::{
    privacy_filter_text, CookieJar, HostFunction, JsError, JsRuntime, JsValue, Storage,
    WebSocketHub,
};

#[derive(Default)]
struct HostRuntime {
    hosts: Vec<(String, HostFunction)>,
}

impl JsRuntime for HostRuntime {
    fn name(&self) -> &str {
        "host"
    }

    fn eval(&mut self, _source: &str) -> Result<JsValue, JsError> {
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

#[test]
fn console_privacy_filter_redacts_url_and_query_credentials() {
    let filtered = privacy_filter_text(
        "request https://acct:cred@example.test/path?token=qtok42&page=2 failed",
    );
    assert!(!filtered.contains("cred@"), "{filtered}");
    assert!(!filtered.contains("qtok42"), "{filtered}");
    assert!(
        filtered.contains("https://[redacted]@example.test/path"),
        "{filtered}"
    );
    assert!(filtered.contains("token=[redacted]"), "{filtered}");
    assert!(filtered.contains("page=2"), "{filtered}");
    assert_eq!(
        privacy_filter_text("see https://example.test/path?page=2"),
        "see https://example.test/path?page=2"
    );
}

#[test]
fn storage_cookie_and_websocket_host_functions_enforce_the_boundary() {
    let mut runtime = HostRuntime::default();
    let storage = Storage::new();
    storage
        .install_host_functions("https://example.test", &mut runtime)
        .unwrap();
    let jar = CookieJar::new();
    jar.install_host_functions("https://example.test", &mut runtime)
        .unwrap();
    let hub = WebSocketHub::new();
    hub.install_host_functions(&mut runtime).unwrap();

    let error = runtime
        .call_global("__jawn_storage_set", &["local".into(), "k".into()])
        .unwrap_err();
    assert!(error.message.contains("arguments"), "{}", error.message);
    let error = runtime
        .call_global(
            "__jawn_storage_set",
            &["local".into(), "bad\0key".into(), "v".into()],
        )
        .unwrap_err();
    assert!(error.message.contains("NUL"), "{}", error.message);
    let error = runtime
        .call_global("__jawn_cookie_set", &[1.0.into()])
        .unwrap_err();
    assert!(
        error.message.contains("must be a string"),
        "{}",
        error.message
    );
    let error = runtime
        .call_global("__jawn_ws_ready_state", &[f64::NAN.into()])
        .unwrap_err();
    assert!(
        error.message.contains("finite number"),
        "{}",
        error.message
    );
    assert!(runtime
        .call_global("__jawn_ws_ready_state", &[1.0.into()])
        .is_ok());
}

#[cfg(feature = "jawnjs")]
mod jawnjs_slices {
    use super::*;
    use jawn_web::{select_runtime, JsValue, WatchdogBudget};

    #[test]
    fn jawnjs_seam_global_property_and_receiver_calls() {
        let mut runtime = select_runtime(Some("jawnjs")).unwrap();
        runtime.define_global("seed", JsValue::Number(4.0)).unwrap();
        assert_eq!(runtime.eval("seed + 1").unwrap(), JsValue::Number(5.0));
        runtime
            .eval("var obj = { count: 1, bump: function (n) { this.count += n; return this.count; } };")
            .unwrap();
        let obj = runtime.eval("obj").unwrap();
        assert_eq!(
            runtime.get_property(&obj, "count").unwrap(),
            JsValue::Number(1.0)
        );
        assert_eq!(
            runtime
                .call_method(&obj, "bump", &[JsValue::Number(2.0)])
                .unwrap(),
            JsValue::Number(3.0)
        );
        runtime
            .set_property(&obj, "count", JsValue::Number(10.0))
            .unwrap();
        assert_eq!(
            runtime.eval("obj.count").unwrap(),
            JsValue::Number(10.0)
        );
        assert_eq!(
            runtime
                .call_method(&JsValue::String("abc".to_string()), "toUpperCase", &[])
                .unwrap(),
            JsValue::String("ABC".to_string())
        );
    }

    #[test]
    fn jawnjs_builtins_and_budgets_through_the_seam() {
        let mut runtime = select_runtime(Some("jawnjs")).unwrap();
        assert_eq!(
            runtime
                .eval("[1, 2, 3].reduce(function (a, b) { return a + b; }, 0)")
                .unwrap(),
            JsValue::Number(6.0)
        );
        assert_eq!(
            runtime.eval("'ab'.repeat(2)").unwrap(),
            JsValue::String("abab".to_string())
        );
        assert_eq!(
            runtime.eval("Math.pow(2, 3)").unwrap(),
            JsValue::Number(8.0)
        );
        runtime
            .set_watchdog(WatchdogBudget {
                max_steps: Some(50_000_000),
                max_time_ms: Some(1),
            })
            .unwrap();
        let error = runtime.eval("while (true) {}").unwrap_err();
        assert!(
            error.message.contains("time budget exceeded"),
            "{}",
            error.message
        );
    }
}
