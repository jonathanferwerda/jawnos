// tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/tests/a46_first_turn.rs
// covers:    A4.6 jawnjs first-turn cost: a bundle-sized script parses and
//            evaluates within a bounded time, and the consolidated single-lock
//            member/prototype resolution path still resolves accessors,
//            prototype chains, arrays, maps, functions and accessor writes.

use std::time::Instant;

use jawnjs::{parse, Runtime, Value};

#[test]
fn member_resolution_across_kinds_and_prototypes() {
    let mut rt = Runtime::new();
    rt.eval(
        "var base = { get doubled() { return this.n * 2; } };\n\
         var obj = Object.create(base);\n\
         obj.n = 21;\n\
         var arr = [10, 20, 30];\n\
         var m = new Map(); m.set('a', 1);\n\
         function add(a, b) { return a + b; }\n\
         globalThis.probe = [obj.doubled, arr.length, arr[1], m.size, add.length, add.name].join('|');",
    )
    .unwrap();
    let probe = rt.eval("globalThis.probe").unwrap();
    let s = match probe {
        Value::Str(s) => s,
        other => panic!("probe was not a string: {other:?}"),
    };
    assert_eq!(s, "42|3|20|1|2|add");

    // An inherited accessor setter still receives the write.
    rt.eval(
        "globalThis.sink = 0; var p2 = { set v(x) { globalThis.sink = x; } }; var c2 = Object.create(p2); c2.v = 7;",
    )
    .unwrap();
    assert_eq!(rt.eval("globalThis.sink").unwrap(), Value::Num(7.0));
}

#[test]
fn bundle_sized_first_turn_stays_bounded() {
    let mut script = String::new();
    for i in 0..600 {
        script.push_str(&format!("function fn{i}(a, b) {{ return a + b + {i}; }}\n"));
    }
    script.push_str("function Point(x, y) { this.x = x; this.y = y; }\n");
    script.push_str("Point.prototype.sum = function () { return this.x + this.y; };\n");
    script.push_str("Point.prototype.doubled = function () { return this.sum() * 2; };\n");
    script.push_str("var total = 0;\n");
    script.push_str(
        "for (var i = 0; i < 4000; i++) { var p = new Point(i, i + 1); total = total + p.doubled(); }\n",
    );
    script.push_str("globalThis.result = total;\n");

    let started = Instant::now();
    parse(&script).expect("the bundle-sized script parses");
    let parse_ms = started.elapsed().as_secs_f64() * 1000.0;

    let mut rt = Runtime::new();
    let eval_started = Instant::now();
    rt.eval(&script).expect("the bundle-sized script runs");
    let eval_ms = eval_started.elapsed().as_secs_f64() * 1000.0;
    let total_ms = started.elapsed().as_secs_f64() * 1000.0;

    let result = rt.eval("globalThis.result").unwrap();
    let expected: f64 = (0..4000)
        .map(|i| (i as f64 + (i as f64 + 1.0)) * 2.0)
        .sum();
    match result {
        Value::Num(n) => assert_eq!(n, expected),
        other => panic!("result was not a number: {other:?}"),
    }
    eprintln!(
        "a46 first turn: bytes={} parse_ms={:.1} eval_ms={:.1} total_ms={:.1}",
        script.len(),
        parse_ms,
        eval_ms,
        total_ms
    );
    assert!(
        total_ms < 20_000.0,
        "the bundle-sized first turn stayed bounded ({total_ms:.1} ms)"
    );
}
