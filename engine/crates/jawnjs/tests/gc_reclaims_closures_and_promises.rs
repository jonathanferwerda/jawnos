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
    // Job 00001049: per-call arguments Arrays are no longer allocated, so the
    // peak is the 2000 outer + 2000 inner closure objects (no arguments arrays).
    assert!(peak > 2000, "peak {peak}");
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
fn promise_all_result_survives_collection_before_aggregate_completes() {
    // (job 00000636 (a)) A fulfilled entry settles into Promise.all's Rust
    // state long before the aggregate resolves; with the source promise and
    // every JS reference gone, only the handler captures keep it alive.
    let mut rt = Runtime::new();
    rt.eval(
        "var resolvePending;\n\
         var pending = new Promise(function (res) { resolvePending = res; });\n\
         var obj = { label: 'agg' };\n\
         var out = '';\n\
         Promise.all([Promise.resolve(obj), pending]).then(function (vs) { out = vs[0].label + ':' + vs[1]; });\n\
         obj = null;",
    )
    .unwrap();
    rt.drain_jobs().unwrap(); // fulfilled handler records obj; aggregate still pending
    for _ in 0..10 {
        rt.eval("for (var j = 0; j < 200; j++) { ({ junk: j }); }").unwrap();
        rt.collect_garbage();
    }
    rt.eval("resolvePending('done');").unwrap();
    rt.drain_jobs().unwrap();
    assert_eq!(rt.eval("out").unwrap(), Value::Str("agg:done".to_string()));

    // allSettled: the entry object and its value ride the same captures.
    let mut rt = Runtime::new();
    rt.eval(
        "var resolvePending2;\n\
         var pending2 = new Promise(function (res) { resolvePending2 = res; });\n\
         var obj2 = { label: 'settled' };\n\
         var out2 = '';\n\
         Promise.allSettled([Promise.resolve(obj2), pending2]).then(function (rs) { out2 = rs[0].status + ':' + rs[0].value.label + ':' + rs[1].status; });\n\
         obj2 = null;",
    )
    .unwrap();
    rt.drain_jobs().unwrap();
    for _ in 0..10 {
        rt.eval("for (var j = 0; j < 200; j++) { ({ junk: j }); }").unwrap();
        rt.collect_garbage();
    }
    rt.eval("resolvePending2('x');").unwrap();
    rt.drain_jobs().unwrap();
    assert_eq!(
        rt.eval("out2").unwrap(),
        Value::Str("fulfilled:settled:fulfilled".to_string())
    );
}

#[test]
fn suspended_await_frame_locals_survive_collection() {
    // (job 00000636 (c)) A frame-local object reachable only from a suspended
    // async frame must survive GC + slot reuse while the await is pending.
    let mut rt = Runtime::new();
    rt.eval(
        "var resolveGate;\n\
         var gate = new Promise(function (res) { resolveGate = res; });\n\
         var seen = '';\n\
         async function run() { var local = { label: 'frame-local' }; await gate; return local.label; }\n\
         run().then(function (v) { seen = v; });",
    )
    .unwrap();
    rt.drain_jobs().unwrap();
    for _ in 0..10 {
        rt.eval("for (var j = 0; j < 200; j++) { ({ junk: j }); }").unwrap();
        rt.collect_garbage();
    }
    rt.eval("resolveGate(null);").unwrap();
    rt.drain_jobs().unwrap();
    assert_eq!(rt.eval("seen").unwrap(), Value::Str("frame-local".to_string()));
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

#[test]
fn dropped_generators_and_async_fns_are_reclaimed() {
    // (job 00000643) With the blanket roots gone, a generator nobody can
    // reach (its suspended frame included) and an unreferenced async
    // function object are ordinary garbage again. Generator frames take
    // two collections: their suspended roots unregister when the sweep
    // drops the dead generator's continuation, freeing the frame's
    // contents on the next cycle (floating garbage for one cycle).
    let mut rt = Runtime::new();
    rt.collect_garbage();
    let base = rt.heap_objects();
    rt.eval(
        "function* gen() { var local = { n: 1 }; yield local.n; }\n\
         for (var i = 0; i < 1000; i++) { var g = gen(); g.next(); } g = null;",
    )
    .unwrap();
    rt.drain_jobs().unwrap();
    rt.collect_garbage();
    rt.collect_garbage();
    assert!(
        rt.heap_objects() <= base + 4,
        "live {} above baseline {base} after dropping generators",
        rt.heap_objects()
    );
    live_after(
        "for (var i = 0; i < 1000; i++) { var af = async function (n) { var local = { n: n }; await Promise.resolve(n); return local.n; }; af(i); }",
    );
}

#[test]
fn suspended_yield_frame_locals_survive_collection() {
    // (job 00000643) A plain-yield suspension roots its frame env exactly
    // like an await suspension does.
    let mut rt = Runtime::new();
    rt.eval(
        "function* gen() { var local = { label: 'yield-local' }; yield 1; return local.label; }\n\
         var g = gen();\n\
         var first = g.next().value;",
    )
    .unwrap();
    for _ in 0..10 {
        rt.eval("for (var j = 0; j < 200; j++) { ({ junk: j }); }").unwrap();
        rt.collect_garbage();
    }
    assert_eq!(rt.eval("first").unwrap(), Value::Num(1.0));
    assert_eq!(rt.eval("g.next().value").unwrap(), Value::Str("yield-local".to_string()));

    // yield*: the inner generator's locals and the outer frame both ride
    // the delegation continuations' registered roots.
    let mut rt = Runtime::new();
    rt.eval(
        "function* inner() { var il = { label: 'inner-local' }; yield 1; return il.label; }\n\
         function* outer() { var ol = { label: 'outer-local' }; var r = yield* inner(); yield ol.label + ':' + r; }\n\
         var og = outer();\n\
         var ofirst = og.next().value;",
    )
    .unwrap();
    for _ in 0..10 {
        rt.eval("for (var j = 0; j < 200; j++) { ({ junk: j }); }").unwrap();
        rt.collect_garbage();
    }
    assert_eq!(rt.eval("ofirst").unwrap(), Value::Num(1.0));
    assert_eq!(
        rt.eval("og.next().value").unwrap(),
        Value::Str("outer-local:inner-local".to_string())
    );
}
