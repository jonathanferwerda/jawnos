//! A4.10.2 `jawn-web` console seam tests.
//!
//! The default build checks the seam error fields and the console policy gate;
//! the `#[cfg(feature = "jawnjs")]` block drives the real own runtime.

use jawn_web::{Console, JsError, Page, PagePolicy};

#[test]
fn console_is_admitted_only_for_a_first_party_origin() {
    let first = PagePolicy::first_party();
    assert!(first.allows_console());
    assert!(first.allows_console_for("https://jawnos.test/manager"));
    assert!(!first.allows_console_for("file:///tmp/page.html"));
    assert!(!first.allows_console_for("not a url"));
    let untrusted = PagePolicy::untrusted();
    assert!(!untrusted.allows_console());
    assert!(!untrusted.allows_console_for("https://jawnos.test/manager"));
}

#[test]
fn pinned_console_origin_refuses_another_origin() {
    let pinned = PagePolicy::first_party().allow_console_origin("https://jawnos.test");
    assert!(pinned.allows_console_for("https://jawnos.test/manager"));
    assert!(!pinned.allows_console_for("https://other.test/manager"));
    assert!(!pinned.allows_console_for("file:///tmp/page.html"));
}

#[test]
fn console_capability_follows_the_jawnjs_build() {
    assert_eq!(jawn_web::console_capable(), cfg!(feature = "jawnjs"));
    let json = jawn_web::runtime_capabilities_json();
    let expected = if cfg!(feature = "jawnjs") { "true" } else { "false" };
    assert!(
        json.contains(&format!("\"console\":{expected}")),
        "got {json}"
    );
}

#[test]
fn js_error_carries_location_and_incomplete_input() {
    let located = JsError::new("bad").with_location(2, 9);
    assert_eq!(located.line, Some(2));
    assert_eq!(located.column, Some(9));
    assert!(!located.is_incomplete());
    let incomplete = JsError::syntax_error("unexpected end").with_incomplete();
    assert!(incomplete.is_incomplete());
    assert!(incomplete.to_string().contains("unexpected end"));
}

#[test]
fn untrusted_page_console_is_refused() {
    let page = Page::parse("<html></html>");
    let mut console = Console::new();
    let mut runtime = jawn_web::NullRuntime;
    let policy = PagePolicy::untrusted();
    let error = page
        .console_eval(
            "https://example.test/",
            &mut runtime,
            &mut console,
            &policy,
            "1 + 1",
        )
        .unwrap_err();
    assert_eq!(error.name, "SecurityError");
    assert!(!console.is_continuing());
}

#[cfg(feature = "jawnjs")]
mod with_jawnjs {
    use super::*;
    use jawn_web::{JsConsoleLevel, NullRuntime};

    #[test]
    fn console_evaluates_lines_inspects_and_drains() {
        let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        let mut console = Console::new();
        let first = console.evaluate(runtime.as_mut(), "var answer = 40;");
        assert!(!first.is_incomplete());
        assert!(!first.is_error(), "{:?}", first.error);
        assert_eq!(first.value.as_deref(), Some("undefined"));
        let second = console.evaluate(runtime.as_mut(), "answer + 2");
        assert_eq!(second.value.as_deref(), Some("42"));
        let object = console.evaluate(runtime.as_mut(), "({ a: [1, 2] })");
        assert_eq!(object.value.as_deref(), Some("{ a: [1, 2] }"));
    }

    #[test]
    fn console_continues_incomplete_input_and_drains_console() {
        let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        let mut console = Console::new();
        let open = console.evaluate(runtime.as_mut(), "function add(a, b) {");
        assert!(open.is_incomplete());
        let body = console.evaluate(
            runtime.as_mut(),
            "  console.warn('adding'); return a + b;",
        );
        assert!(body.is_incomplete());
        let close = console.evaluate(runtime.as_mut(), "}");
        assert!(!close.is_incomplete());
        assert!(!close.is_error(), "{:?}", close.error);
        let call = console.evaluate(runtime.as_mut(), "add(2, 3)");
        assert_eq!(call.value.as_deref(), Some("5"));
        assert_eq!(call.console.len(), 1);
        assert_eq!(call.console[0].level, JsConsoleLevel::Warn);
        assert_eq!(call.console[0].text, "adding");
    }

    #[test]
    fn console_reports_located_errors_and_interrupts() {
        let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        let mut console = Console::new();
        let turn = console.evaluate(runtime.as_mut(), "var a = 1;\nvar b = ;");
        let error = turn.error.expect("syntax error");
        assert_eq!(error.line, Some(2));
        assert_eq!(error.column, Some(9));
        assert!(
            error.text().contains("line 2, column 9"),
            "got {}",
            error.text()
        );
        assert_eq!(
            console.evaluate(runtime.as_mut(), "1 + 1").value.as_deref(),
            Some("2")
        );

        let _ = console.evaluate(runtime.as_mut(), "var keep = 41;");
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_worker = stop.clone();
        let handle = runtime.interrupt_handle().expect("jawnjs interrupt handle");
        let worker = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(20));
            while !stop_worker.load(std::sync::atomic::Ordering::SeqCst) {
                handle.store(true, std::sync::atomic::Ordering::SeqCst);
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        });
        let stopped = console.evaluate(runtime.as_mut(), "while (true) {}");
        stop.store(true, std::sync::atomic::Ordering::SeqCst);
        worker.join().unwrap();
        let error = stopped.error.expect("runaway eval fails");
        assert!(
            error.message.contains("script interrupted"),
            "got {}",
            error.message
        );
        assert_eq!(
            console.evaluate(runtime.as_mut(), "keep + 1").value.as_deref(),
            Some("42")
        );
    }

    #[test]
    fn first_party_page_console_eval_runs_gated() {
        let page = Page::parse("<html></html>");
        let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        let mut console = Console::new();
        let policy = PagePolicy::first_party();
        let turn = page
            .console_eval(
                "https://jawnos.test/manager",
                runtime.as_mut(),
                &mut console,
                &policy,
                "6 * 7",
            )
            .expect("first-party console admitted");
        assert_eq!(turn.value.as_deref(), Some("42"));
    }

    #[test]
    fn a410_exit_first_party_console_round_trip_and_untrusted_refusal() {
        let mut page = Page::parse("<html></html>");
        let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        let policy = PagePolicy::first_party().allow_console_origin("https://jawnos.test");
        page.run_page("https://jawnos.test/manager", runtime.as_mut(), &policy, 1)
            .expect("first-party page");
        assert_eq!(
            runtime
                .eval("typeof __jawn_console_eval")
                .unwrap()
                .as_str(),
            Some("function")
        );
        let inspected = runtime
            .eval("JSON.parse(__jawn_console_eval('var x = 20; ({ n: x + 1 })')).value")
            .unwrap();
        assert_eq!(inspected.as_str(), Some("{ n: 21 }"));
        let open = runtime
            .eval("JSON.parse(__jawn_console_eval('function twice(n) {')).incomplete")
            .unwrap();
        assert_eq!(open.as_bool(), Some(true));
        let closed = runtime
            .eval("JSON.parse(__jawn_console_eval('  return n * 2;\\n}')).incomplete")
            .unwrap();
        assert_eq!(closed.as_bool(), Some(false));
        let called = runtime
            .eval("JSON.parse(__jawn_console_eval('console.info(\"hi\"); twice(21)')).value")
            .unwrap();
        assert_eq!(called.as_str(), Some("42"));
        let warned = runtime
            .eval("JSON.parse(__jawn_console_eval('console.warn(\"w\"); 1')).value")
            .unwrap();
        assert_eq!(warned.as_str(), Some("1"));
        let page_console = page.take_console();
        assert!(
            page_console
                .iter()
                .any(|entry| entry.line().contains("warn: w")),
            "page console saw: {:?}",
            page_console
                .iter()
                .map(|entry| entry.line())
                .collect::<Vec<_>>()
        );
        let location = runtime
            .eval("var e = JSON.parse(__jawn_console_eval('var a = 1;\\nvar b = ;')).error; e.line + ':' + e.column")
            .unwrap();
        assert_eq!(location.as_str(), Some("2:9"));

        let mut console = Console::new();
        let _ = console.evaluate(runtime.as_mut(), "var keep = 41;");
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_worker = stop.clone();
        let handle = runtime.interrupt_handle().expect("jawnjs interrupt handle");
        let worker = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(20));
            while !stop_worker.load(std::sync::atomic::Ordering::SeqCst) {
                handle.store(true, std::sync::atomic::Ordering::SeqCst);
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        });
        let stopped = console.evaluate(runtime.as_mut(), "while (true) {}");
        stop.store(true, std::sync::atomic::Ordering::SeqCst);
        worker.join().unwrap();
        assert!(stopped.error.is_some());
        assert_eq!(
            console
                .evaluate(runtime.as_mut(), "keep + 1")
                .value
                .as_deref(),
            Some("42")
        );

        let mut untrusted = Page::parse("<html></html>");
        let mut untrusted_runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        untrusted
            .run_page(
                "https://outsider.test/",
                untrusted_runtime.as_mut(),
                &PagePolicy::untrusted(),
                1,
            )
            .expect("untrusted page");
        assert_eq!(
            untrusted_runtime
                .eval("typeof __jawn_console_eval")
                .unwrap()
                .as_str(),
            Some("undefined")
        );
        assert!(!policy.allows_console_for("https://outsider.test/"));
    }

    #[test]
    fn a_backend_without_an_inspector_falls_back_to_a_plain_rendering() {
        let mut runtime = NullRuntime;
        let mut console = Console::new();
        let turn = console.evaluate(&mut runtime, "1");
        assert!(turn.error.is_some());
        assert!(!turn.incomplete);
    }

    #[test]
    fn page_console_host_evaluates_continues_drains_and_refuses() {
        let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        assert_eq!(
            runtime
                .eval("typeof __jawn_console_eval")
                .unwrap()
                .as_str(),
            Some("undefined")
        );
        runtime.set_console_admission(true).unwrap();
        assert_eq!(
            runtime
                .eval("typeof __jawn_console_eval")
                .unwrap()
                .as_str(),
            Some("function")
        );
        let first = runtime
            .eval("JSON.parse(__jawn_console_eval('var answer = 40;')).value")
            .unwrap();
        assert_eq!(first.as_str(), Some("undefined"));
        let second = runtime
            .eval("JSON.parse(__jawn_console_eval('answer + 2')).value")
            .unwrap();
        assert_eq!(second.as_str(), Some("42"));
        let open = runtime
            .eval("JSON.parse(__jawn_console_eval('function add(a, b) {')).incomplete")
            .unwrap();
        assert_eq!(open.as_bool(), Some(true));
        let close = runtime
            .eval("JSON.parse(__jawn_console_eval('  return a + b;\\n}')).incomplete")
            .unwrap();
        assert_eq!(close.as_bool(), Some(false));
        let call = runtime
            .eval("JSON.parse(__jawn_console_eval('add(2, 3)')).value")
            .unwrap();
        assert_eq!(call.as_str(), Some("5"));
        let warned = runtime
            .eval("var r = JSON.parse(__jawn_console_eval(\"console.warn('hi'); 7\")); r.console.length + ':' + r.console[0].level + ':' + r.value")
            .unwrap();
        assert_eq!(warned.as_str(), Some("1:warn:7"));
        let located = runtime
            .eval("JSON.parse(__jawn_console_eval('var a = 1;\\nvar b = ;')).error.line")
            .unwrap();
        assert_eq!(located.as_f64(), Some(2.0));
        let reset = runtime.eval("__jawn_console_reset(); typeof __jawn_console_reset").unwrap();
        assert_eq!(reset.as_str(), Some("function"));
        runtime.set_console_admission(false).unwrap();
        assert_eq!(
            runtime
                .eval("typeof __jawn_console_eval")
                .unwrap()
                .as_str(),
            Some("undefined")
        );
    }

    #[test]
    fn run_page_admits_the_console_only_for_a_first_party_page() {
        let mut page = Page::parse("<html></html>");
        let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        let policy = PagePolicy::first_party();
        page.run_page("https://jawnos.test/manager", runtime.as_mut(), &policy, 1)
            .expect("first-party page run");
        assert_eq!(
            runtime
                .eval("typeof __jawn_console_eval")
                .unwrap()
                .as_str(),
            Some("function")
        );
        let mut untrusted_page = Page::parse("<html></html>");
        let mut untrusted_runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
        untrusted_page
            .run_page(
                "https://outsider.test/",
                untrusted_runtime.as_mut(),
                &PagePolicy::untrusted(),
                1,
            )
            .expect("untrusted page run");
        assert_eq!(
            untrusted_runtime
                .eval("typeof __jawn_console_eval")
                .unwrap()
                .as_str(),
            Some("undefined")
        );
    }
}
