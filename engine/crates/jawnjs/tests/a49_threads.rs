// tests-for: engine/crates/jawnjs/src/threads.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/tests/a49_threads.rs
// covers:    A4.9.0 thread-safe shared value model, A4.9.1 shared runtime and
//            thread contexts, A4.9.2 jawnos.spawn/concurrent callbacks, and
//            A4.9.4 GC safepoints, watchdog termination, panic containment and
//            deterministic idle teardown.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use jawnjs::{EnvId, ObjId, Runtime, SharedRuntime, Value};

fn assert_send_sync<T: Send + Sync>() {}

#[test]
fn shared_value_model_is_send_and_sync() {
    assert_send_sync::<Value>();
    assert_send_sync::<ObjId>();
    assert_send_sync::<EnvId>();
    assert_send_sync::<Runtime>();
    assert_send_sync::<SharedRuntime>();
}

#[test]
fn two_threads_share_globals_objects_and_closures() {
    let shared = SharedRuntime::new();
    shared
        .eval(
            "globalThis.counter = 0;\n\
             globalThis.sharedObj = { seen: 0 };\n\
             globalThis.bump = function (n) { counter = counter + n; sharedObj.seen = sharedObj.seen + 1; return counter; };",
        )
        .unwrap();
    let a = shared.new_thread("a");
    let b = shared.new_thread("b");
    let t1 = std::thread::spawn(move || {
        for _ in 0..50 {
            a.call_global("bump", &[Value::Num(1.0)]).unwrap();
        }
    });
    let t2 = std::thread::spawn(move || {
        for _ in 0..50 {
            b.call_global("bump", &[Value::Num(2.0)]).unwrap();
        }
    });
    t1.join().unwrap();
    t2.join().unwrap();
    assert_eq!(shared.eval("counter").unwrap(), Value::Num(150.0));
    assert_eq!(shared.eval("sharedObj.seen").unwrap(), Value::Num(100.0));

    // A closure created on one thread is called on the other.
    let creator = shared.new_thread("creator");
    creator
        .eval(
            "globalThis.makeAdder = function (k) { return function (x) { counter = counter + k + x; return counter; }; };\n\
             globalThis.held = makeAdder(10);",
        )
        .unwrap();
    let caller = shared.new_thread("caller");
    assert_eq!(
        caller.call_global("held", &[Value::Num(5.0)]).unwrap(),
        Value::Num(165.0)
    );
    assert_eq!(shared.eval("counter").unwrap(), Value::Num(165.0));
    shared.shutdown();
}

#[test]
fn jawnos_spawn_runs_callback_off_turn_and_settles_promise() {
    let shared = SharedRuntime::new();
    shared
        .eval(
            "globalThis.done = [];\n\
             globalThis.h = jawnos.spawn(function (x) { return x * 2; }, 21);\n\
             h.join().then(function (v) { done.push(v); });",
        )
        .unwrap();
    assert_eq!(shared.eval("jawnos.threads").unwrap(), Value::Bool(true));
    let deadline = Instant::now() + Duration::from_secs(60);
    while shared.eval("done.length").unwrap() != Value::Num(1.0) {
        assert!(Instant::now() < deadline, "spawn promise did not settle");
        shared.try_pump();
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(shared.eval("done[0]").unwrap(), Value::Num(42.0));
    shared.shutdown();
}

#[test]
fn jawnos_thread_post_runs_another_callback_on_the_same_thread() {
    let shared = SharedRuntime::new();
    shared
        .eval(
            "globalThis.vals = [];\n\
             globalThis.h = jawnos.spawn(function () { return 1; });\n\
             h.post(function (x) { return x + 10; }, 5).then(function (v) { vals.push(v); });",
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(60);
    while shared.eval("vals.length").unwrap() != Value::Num(1.0) {
        assert!(Instant::now() < deadline, "post promise did not settle");
        shared.try_pump();
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(shared.eval("vals[0]").unwrap(), Value::Num(15.0));
    shared.shutdown();
}

#[test]
fn thread_cap_refuses_a_spawn_cleanly() {
    let shared = SharedRuntime::new();
    shared.set_thread_cap(2);
    assert_eq!(shared.thread_cap(), 2);
    shared
        .eval(
            "globalThis.h1 = jawnos.spawn(function () { return 1; });\n\
             globalThis.h2 = jawnos.spawn(function () { return 2; });",
        )
        .unwrap();
    let error = shared
        .eval("jawnos.spawn(function () { return 3; });")
        .unwrap_err();
    assert!(
        error.message.contains("thread cap reached"),
        "unexpected error: {}",
        error.message
    );
    shared.shutdown();
    assert_eq!(shared.active_threads(), 0);
}

#[test]
fn slow_host_work_does_not_block_the_page_turn_pump() {
    let shared = SharedRuntime::new();
    shared
        .define_host_function(
            "slowHost",
            Box::new(|_args| {
                std::thread::sleep(Duration::from_millis(200));
                Ok(Value::Num(7.0))
            }),
        )
        .unwrap();
    shared
        .eval(
            "globalThis.slowDone = false;\n\
             jawnos.spawn(function () { return slowHost(); })\n\
               .join().then(function (v) { slowDone = v === 7; });",
        )
        .unwrap();
    let start = Instant::now();
    let mut pumps = 0;
    while start.elapsed() < Duration::from_millis(40) {
        let began = Instant::now();
        let _ = shared.try_pump();
        assert!(
            began.elapsed() < Duration::from_millis(30),
            "try_pump blocked on the slow host callback"
        );
        pumps += 1;
        std::thread::sleep(Duration::from_millis(2));
    }
    assert!(pumps >= 3, "page turn did not keep pumping: {pumps}");
    let deadline = Instant::now() + Duration::from_secs(60);
    std::thread::sleep(Duration::from_millis(250));
    while shared.eval("slowDone").unwrap() != Value::Bool(true) {
        assert!(Instant::now() < deadline, "slow callback did not settle");
        shared.try_pump();
        std::thread::sleep(Duration::from_millis(5));
    }
    shared.shutdown();
}

#[test]
fn terminating_a_runaway_thread_does_not_deadlock_the_gate() {
    let shared = SharedRuntime::new();
    let func = shared.eval("(function () { while (true) {} })").unwrap();
    let handle = shared.spawn_function(func, &[]).unwrap();
    let terminator = handle.clone();
    let killer = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(50));
        terminator.terminate();
    });
    let deadline = Instant::now() + Duration::from_secs(60);
    // This eval waits at the runtime gate until the runaway turn is stopped.
    let value = shared.eval("40 + 2").unwrap();
    assert_eq!(value, Value::Num(42.0));
    assert!(Instant::now() < deadline, "gate stayed deadlocked");
    killer.join().unwrap();
    shared.shutdown();
}

#[test]
fn a_panicking_thread_is_contained_and_reported() {
    let shared = SharedRuntime::new();
    shared
        .define_host_function(
            "boom",
            Box::new(|_args| -> Result<Value, jawnjs::JsError> {
                panic!("host kaboom");
            }),
        )
        .unwrap();
    shared
        .eval(
            "globalThis.err = null;\n\
             jawnos.spawn(function () { return boom(); })\n\
               .join().catch(function (e) { globalThis.err = e.message || String(e); });",
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(60);
    while shared.eval("err").unwrap() == Value::Null {
        assert!(Instant::now() < deadline, "panic rejection did not settle");
        shared.try_pump();
        std::thread::sleep(Duration::from_millis(5));
    }
    let reports = shared.panic_reports();
    assert!(
        reports.iter().any(|r| r.contains("kaboom")),
        "panic not reported: {reports:?}"
    );
    let message = shared.eval("err").unwrap();
    match message {
        Value::Str(text) => assert!(text.contains("panicked"), "{text}"),
        other => panic!("expected message string, got {other:?}"),
    }
    shared.shutdown();
}

#[test]
fn gc_request_is_a_safepoint_and_idle_threads_park_and_join() {
    let shared = SharedRuntime::new();
    let started = Arc::new(AtomicBool::new(false));
    let flag = started.clone();
    shared
        .define_host_function(
            "signalStarted",
            Box::new(move |_args| {
                flag.store(true, Ordering::SeqCst);
                Ok(Value::Undefined)
            }),
        )
        .unwrap();
    shared
        .eval("globalThis.saw = 0; globalThis.started = false;")
        .unwrap();
    let func = shared
        .eval(
            "(function () { signalStarted(); var s = 0; for (var i = 0; i < 600000; i++) { s += i; } return s; })",
        )
        .unwrap();
    let handle = shared.spawn_function(func, &[]).unwrap();
    let deadline = Instant::now() + Duration::from_secs(60);
    while !started.load(Ordering::SeqCst) {
        assert!(Instant::now() < deadline, "worker never started");
        std::thread::yield_now();
    }
    let reclaimed = shared.request_gc().unwrap();
    let _ = reclaimed;
    assert!(
        shared.safepoint_hits() >= 1,
        "worker did not observe the GC safepoint"
    );
    assert!(shared.gc_collections() >= 1);
    // The worker finishes its turn, settles the promise and parks idle.
    while shared.idle_threads() < 1 {
        assert!(Instant::now() < deadline, "worker did not park idle");
        shared.try_pump();
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(handle.is_done());
    assert_eq!(shared.active_threads(), 1);
    shared.shutdown();
    assert_eq!(shared.idle_threads(), 0);
    assert_eq!(shared.active_threads(), 0);
}

#[test]
fn per_thread_budgets_and_thread_admission_are_isolated() {
    let shared = SharedRuntime::new();
    shared
        .define_host_function(
            "sleepHost",
            Box::new(|_args| {
                std::thread::sleep(Duration::from_millis(60));
                Ok(Value::Num(1.0))
            }),
        )
        .unwrap();
    let slow = shared.new_thread("slow");
    slow.set_budget(Some(10_000_000), Some(20));
    let error = slow.eval("sleepHost(); sleepHost();").unwrap_err();
    assert!(error.message.contains("time budget"), "{}", error.message);

    let other = shared.new_thread("other");
    assert_eq!(other.eval("2 + 2").unwrap(), Value::Num(4.0));

    let limited = shared.new_thread("limited");
    limited.set_budget(Some(500), None);
    let error = limited.eval("while (true) {}").unwrap_err();
    assert!(
        error.message.contains("instruction budget"),
        "{}",
        error.message
    );

    let capped = shared.new_thread("capped");
    capped.set_heap_budget(Some(20));
    let error = capped
        .eval("var box = []; for (var i = 0; i < 100; i++) { box.push({ i: i }); }")
        .unwrap_err();
    assert!(
        error.message.contains("heap budget"),
        "{}",
        error.message
    );
    let uncapped = shared.new_thread("uncapped");
    assert_eq!(uncapped.eval("1 + 1").unwrap(), Value::Num(2.0));

    shared.set_threads_allowed(false);
    assert_eq!(
        shared
            .eval("typeof jawnos.spawn === 'undefined' && jawnos.threads === false && typeof Worker === 'undefined'")
            .unwrap(),
        Value::Bool(true)
    );
    shared.set_threads_allowed(true);
    assert_eq!(
        shared
            .eval("typeof jawnos.spawn === 'function' && jawnos.threads === true && typeof Worker === 'function'")
            .unwrap(),
        Value::Bool(true)
    );
    shared.shutdown();
}

#[test]
fn worker_shim_runs_messages_off_turn_and_terminates() {
    let shared = SharedRuntime::new();
    shared
        .eval(
            "globalThis.got = [];\n\
             globalThis.w = new Worker(function (msg) { var s = 0; for (var i = 0; i < 200000; i++) { s += msg; } return s; });\n\
             w.onmessage = function (e) { got.push(e.data); };\n\
             w.postMessage(3);\n\
             w.postMessage(5);",
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        shared.drain_jobs().unwrap();
        if shared.eval("got.length").unwrap() == Value::Num(2.0) {
            break;
        }
        assert!(Instant::now() < deadline, "worker onmessage did not fire");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(shared.eval("got[0]").unwrap(), Value::Num(600000.0));
    assert_eq!(shared.eval("got[1]").unwrap(), Value::Num(1000000.0));
    shared.eval("w.terminate();").unwrap();
    shared.shutdown();
}

#[test]
fn two_spawned_callbacks_run_at_once_on_the_shared_heap() {
    let shared = SharedRuntime::new();
    shared
        .eval(
            "globalThis.seen = [];\n\
             globalThis.slow = function (tag) { var s = 0; for (var i = 0; i < 10000; i++) { s += i; } return tag + ':' + s; };\n\
             globalThis.h1 = jawnos.spawn(slow, 'a');\n\
             globalThis.h2 = jawnos.spawn(slow, 'b');\n\
             h1.join().then(function (v) { seen.push(v); });\n\
             h2.join().then(function (v) { seen.push(v); });",
        )
        .unwrap();
    assert!(
        shared.active_threads() >= 2,
        "two callbacks run on two worker threads"
    );
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        shared.drain_jobs().unwrap();
        if shared.eval("seen.length").unwrap() == Value::Num(2.0) {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "two spawned callbacks did not settle"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(
        shared
            .eval("seen.indexOf('a:49995000') !== -1 && seen.indexOf('b:49995000') !== -1")
            .unwrap(),
        Value::Bool(true)
    );
    shared.shutdown();
}
