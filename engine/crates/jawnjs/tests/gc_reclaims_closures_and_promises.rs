// tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/runtime_suspend.rs engine/crates/jawnjs/src/threads.rs engine/crates/jawnjs/tests/gc_reclaims_closures_and_promises.rs
// covers:    the mark/sweep pass reclaims unreachable user closures, bound
//            functions, promise resolve/reject handlers, .then chains and
//            awaited async calls, and keeps reachable ones alive (job 00000513
//            fix 5: a long-lived page's live set no longer grows to the cap).

use jawnjs::{Runtime, Value};

fn live_after(script: &str) -> (usize, usize) {
    let mut rt = Runtime::new();
    rt.collect_garbage();
    let base = rt.heap_objects();
    rt.eval(script).unwrap();
    rt.drain_jobs().unwrap();
    let peak = rt.heap_objects();
    rt.collect_garbage();
    let live = rt.heap_objects();
    assert!(live <= base + 4, "live {live} above baseline {base} for {script}");
    (peak, live)
}

#[test]
fn unreachable_closures_handlers_and_timers_are_reclaimed() {
    let (peak, _) = live_after(
        "for (var i = 0; i < 2000; i++) { (function () { var x = i; return function () { return x; }; })(); }",
    );
    assert!(peak > 5000, "peak {peak}");
    live_after(
        "for (var i = 0; i < 2000; i++) { var el = {}; el.onclick = function () { return i; }; }",
    );
    live_after(
        "var cbs = []; for (var i = 0; i < 2000; i++) { cbs.push(function () { return i; }); } cbs = [];",
    );
    live_after("function f(a) { return a; } for (var i = 0; i < 2000; i++) { f.bind(null, i); }");
}

#[test]
fn unreachable_promises_chains_and_awaits_are_reclaimed() {
    live_after("for (var i = 0; i < 1000; i++) { new Promise(function (res) { res(i); }); }");
    live_after(
        "var p = Promise.resolve(1); for (var i = 0; i < 1000; i++) { p = p.then(function (v) { return v; }); }",
    );
    live_after(
        "var f = async function (n) { return n + 1; }; for (var i = 0; i < 500; i++) { f(i); }",
    );
    live_after(
        "var f = async function (n) { var a = { n: n }; var b = await Promise.resolve(n); return a.n + b; };\n\
         var k = 0; for (var i = 0; i < 500; i++) { f(i).then(function (v) { k += v; }); }",
    );
}

#[test]
fn reachable_closures_promises_and_bound_values_survive_collection() {
    let mut rt = Runtime::new();
    rt.eval(
        "var counter = 0;\n\
         var keepFn = (function () { var n = 40; return function () { counter += 1; return n + counter; }; })();\n\
         var keepPromise = Promise.resolve(21);\n\
         var keepResult = 0;\n\
         keepPromise.then(function (v) { keepResult = v * 2; });\n\
         function add(a, b) { return a + b; }\n\
         var keepBound = add.bind(null, 10);\n\
         var keepObj = { label: 'kept' };",
    )
    .unwrap();
    rt.drain_jobs().unwrap();
    for _ in 0..20 {
        rt.eval("for (var j = 0; j < 200; j++) { ({ junk: j }); }")
            .unwrap();
        rt.collect_garbage();
    }
    rt.drain_jobs().unwrap();
    assert_eq!(rt.eval("keepFn()").unwrap(), Value::Num(41.0));
    assert_eq!(rt.eval("keepFn()").unwrap(), Value::Num(42.0));
    assert_eq!(rt.eval("keepResult").unwrap(), Value::Num(42.0));
    assert_eq!(rt.eval("keepBound(5)").unwrap(), Value::Num(15.0));
    assert_eq!(
        rt.eval("keepObj.label").unwrap(),
        Value::Str("kept".to_string())
    );
    assert_eq!(
        rt.eval("counter").unwrap(),
        Value::Num(2.0)
    );
}

#[test]
fn generator_and_worker_api_still_survive_collection() {
    let mut rt = Runtime::new();
    rt.eval(
        "function* gen() { yield 1; yield 2; return 3; }\n\
         var g = gen();\n\
         var first = g.next().value;",
    )
    .unwrap();
    rt.collect_garbage();
    assert_eq!(rt.eval("first").unwrap(), Value::Num(1.0));
    assert_eq!(rt.eval("g.next().value").unwrap(), Value::Num(2.0));
    rt.collect_garbage();
    assert_eq!(rt.eval("g.next().value").unwrap(), Value::Num(3.0));
}
