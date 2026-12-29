// tests-for: engine/crates/jawn-web-net/src/spawn.rs engine/crates/jawn-web-host/src/jawnjs_backend.rs engine/crates/jawn-web/src/lib.rs engine/crates/jawn-web-net/src/policy.rs engine/crates/jawn-web/src/dom_bindings.rs engine/crates/jawn-web-host/src/route_bridge.rs engine/crates/jawn-web-core/src/runtime.rs engine/crates/jawn-web-core/src/watchdog.rs engine/crates/jawn-web-core/src/containment.rs engine/crates/jawn-web/tests/a49_threads.rs
// covers:    A4.9.2/A4.9.3/A4.9.4 through the jawn-web seam: first-party
//            jawnjs pages get threads and jawnos.spawn, untrusted pages and
//            policy-less runtimes are refused, and the threads capability is
//            reported only by the jawnjs build.

#![cfg(feature = "jawnjs")]

use std::time::{Duration, Instant};

use jawn_web::{JawnJsRuntime, JsRuntime, JsValue, Page, PagePolicy, WatchdogBudget};

#[test]
fn jawnjs_reports_the_threads_capability() {
    let runtime = JawnJsRuntime::new().unwrap();
    let caps = runtime.capabilities();
    assert_eq!(caps.name, "jawnjs");
    assert!(caps.has("threads"), "{:?}", caps.features);
}

#[test]
fn first_party_page_admits_jawnos_spawn_and_settles_its_promise() {
    let mut page = Page::parse("<div id=\"root\">ready</div>");
    let mut runtime = JawnJsRuntime::new().unwrap();
    page.run_page(
        "https://jawnos.test/manager",
        &mut runtime,
        &PagePolicy::first_party(),
        0,
    )
    .unwrap();
    runtime
        .eval(
            "globalThis.done = [];\n\
             globalThis.h = jawnos.spawn(function (x) { return x * 3; }, 14);\n\
             h.join().then(function (v) { done.push(v); });",
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        runtime.drain_jobs().unwrap();
        if runtime.eval("done.length").unwrap() == JsValue::Number(1.0) {
            break;
        }
        assert!(Instant::now() < deadline, "spawn promise did not settle");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(runtime.eval("done[0]").unwrap(), JsValue::Number(42.0));
}

#[test]
fn untrusted_page_has_no_spawn_or_threads() {
    let mut page = Page::parse("<div id=\"root\">untrusted</div>");
    let mut runtime = JawnJsRuntime::new().unwrap();
    page.run_page(
        "https://outside.test/page",
        &mut runtime,
        &PagePolicy::untrusted(),
        0,
    )
    .unwrap();
    assert_eq!(
        runtime
            .eval("typeof jawnos.spawn === 'undefined' && jawnos.threads === false && typeof Worker === 'undefined' && typeof SharedArrayBuffer === 'undefined' && typeof Atomics === 'undefined'")
            .unwrap(),
        JsValue::Bool(true)
    );
}

#[test]
fn off_origin_first_party_page_has_no_spawn_or_threads() {
    let mut page = Page::parse("<div id=\"root\">off origin</div>");
    let mut runtime = JawnJsRuntime::new().unwrap();
    let policy = PagePolicy::first_party().allow_thread_origin("https://jawnos.test");
    page.run_page("https://other.test/page", &mut runtime, &policy, 0)
        .unwrap();
    assert_eq!(
        runtime
            .eval("typeof jawnos.spawn === 'undefined' && jawnos.threads === false && typeof Worker === 'undefined' && typeof SharedArrayBuffer === 'undefined' && typeof Atomics === 'undefined'")
            .unwrap(),
        JsValue::Bool(true)
    );
}

#[test]
fn a_runtime_without_admission_refuses_spawn() {
    let mut runtime = JawnJsRuntime::new().unwrap();
    runtime.set_thread_admission(false).unwrap();
    assert_eq!(
        runtime
            .eval("typeof jawnos.spawn === 'undefined' && jawnos.threads === false && typeof Worker === 'undefined' && typeof SharedArrayBuffer === 'undefined' && typeof Atomics === 'undefined'")
            .unwrap(),
        JsValue::Bool(true)
    );
}

#[test]
fn first_party_page_exposes_the_worker_shim() {
    let mut page = Page::parse("<div id=\"root\">worker</div>");
    let mut runtime = JawnJsRuntime::new().unwrap();
    let policy = PagePolicy::first_party().allow_thread_origin("https://jawnos.test");
    page.run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .unwrap();
    runtime
        .eval(
            "globalThis.workerGot = [];\n\
             globalThis.bg = new Worker(function (n) { return n * 7; });\n\
             bg.onmessage = function (e) { workerGot.push(e.data); };\n\
             bg.postMessage(6);",
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        runtime.drain_jobs().unwrap();
        if runtime.eval("workerGot.length").unwrap() == JsValue::Number(1.0) {
            break;
        }
        assert!(Instant::now() < deadline, "worker onmessage did not fire");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(runtime.eval("workerGot[0]").unwrap(), JsValue::Number(42.0));
    runtime.eval("bg.terminate();").unwrap();
}

#[test]
fn a49_exit_first_party_page_runs_two_callbacks_at_once_and_passes_a_closure() {
    let mut page = Page::parse("<div id=\"root\">exit</div>");
    let mut runtime = JawnJsRuntime::new().unwrap();
    let policy = PagePolicy::first_party().allow_thread_origin("https://jawnos.test");
    page.run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .unwrap();
    runtime
        .eval(
            "globalThis.counter = 0;\n\
             globalThis.adder = function (n) { for (var i = 0; i < 5000; i++) { counter = counter + 1; } return counter + n; };\n\
             globalThis.results = [];\n\
             globalThis.h1 = jawnos.spawn(adder, 10);\n\
             globalThis.h2 = jawnos.spawn(adder, 20);\n\
             h1.join().then(function (v) { results.push(v); });\n\
             h2.join().then(function (v) { results.push(v); });",
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        runtime.drain_jobs().unwrap();
        if runtime.eval("results.length").unwrap() == JsValue::Number(2.0) {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "two spawned callbacks did not settle"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(runtime.eval("counter").unwrap(), JsValue::Number(10000.0));
    assert_eq!(
        runtime
            .eval("typeof Worker === 'function' && typeof jawnos.spawn === 'function' && typeof SharedArrayBuffer === 'undefined' && typeof Atomics === 'undefined' && typeof jawnos.parallel === 'undefined'")
            .unwrap(),
        JsValue::Bool(true)
    );
    assert!(page.next_wakeup_ms().is_none(), "the page loop stays idle at rest");
    assert!(!page.has_animation_frames(), "no animation frames at rest");
}

#[test]
fn watchdog_budget_stops_a_runaway_worker_thread() {
    let mut runtime = JawnJsRuntime::new().unwrap();
    runtime.set_thread_admission(true).unwrap();
    runtime
        .set_watchdog(WatchdogBudget {
            max_steps: Some(1_000),
            max_time_ms: Some(2_000),
        })
        .unwrap();
    runtime
        .eval(
            "globalThis.wdErr = null;\n\
             jawnos.spawn(function () { while (true) {} })\n\
               .join().catch(function (e) { globalThis.wdErr = e.message || String(e); });",
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        runtime.drain_jobs().unwrap();
        if runtime.eval("wdErr").unwrap() != JsValue::Null {
            break;
        }
        assert!(Instant::now() < deadline, "watchdog did not stop the worker");
        std::thread::sleep(Duration::from_millis(5));
    }
    match runtime.eval("wdErr").unwrap() {
        JsValue::String(message) => assert!(message.contains("budget"), "{message}"),
        other => panic!("expected an error string, got {other:?}"),
    }
}
