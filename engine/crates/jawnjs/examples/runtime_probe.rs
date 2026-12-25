//! Runtime feature probe for `jawnjs` against the JavaScript that the JawnOS
//! WebUI actually uses (A4.6/A4.8 house-JS compatibility).
//!
//! Run: `cargo run --offline -p jawnjs --example runtime_probe [-- --json]`
//!
//! Each probe is evaluated in a fresh runtime; `PASS` means it parsed, ran and
//! produced the expected primitive value. This is the second half of the
//! "will the existing JavaScript run in jawnjs" report beside
//! `examples/parse_corpus.rs`.

use jawnjs::repl::Repl;
use jawnjs::{ConsoleLevel, Runtime};

fn fmt(value: &jawnjs::Value) -> String {
    match value {
        jawnjs::Value::Undefined => "undefined".to_string(),
        jawnjs::Value::Null => "null".to_string(),
        jawnjs::Value::Bool(b) => b.to_string(),
        jawnjs::Value::Num(n) => {
            if n.fract() == 0.0 && n.abs() < 1e15 {
                format!("{}", *n as i64)
            } else {
                format!("{n}")
            }
        }
        jawnjs::Value::Str(s) => s.clone(),
        jawnjs::Value::BigInt(n) => n.to_string(),
        jawnjs::Value::Symbol(_, description) => format!("Symbol({description})"),
        jawnjs::Value::Obj(_) => "[object]".to_string(),
    }
}

// name, source, expected result (None = just must not throw)
fn probes() -> Vec<(&'static str, &'static str, Option<&'static str>)> {
    vec![
        // core language
        ("var_function_closure", "(function () { var x = 2; function add(y) { return x + y; } return add(3); })()", Some("5")),
        ("recursion", "function fact(n) { return n <= 1 ? 1 : n * fact(n - 1); } fact(5)", Some("120")),
        ("call_apply_bind", "function f(a, b) { return this.x + a + b; } var o = { x: 1 }; f.call(o, 2, 3) + f.apply(o, [2, 3]) + f.bind(o)(2, 3)", Some("18")),
        ("prototype_new", "function A() { this.v = 1; } A.prototype.m = function () { return this.v + 1; }; new A().m()", Some("2")),
        ("class_basic", "class A { constructor() { this.v = 2; } m() { return this.v * 3; } } new A().m()", Some("6")),
        ("class_extends_super", "class A { m() { return 1; } } class B extends A { m() { return super.m() + 1; } } new B().m()", Some("2")),
        ("getter_setter", "var o = { _v: 1, get v() { return this._v + 1; }, set v(x) { this._v = x; } }; o.v = 5; o.v", Some("6")),
        ("object_define_property", "var o = {}; Object.defineProperty(o, 'x', { value: 7 }); o.x", Some("7")),
        ("try_catch_finally", "var out = ''; try { throw new Error('x'); } catch (e) { out += 'c' + e.message; } finally { out += 'f'; } out", Some("cxf")),
        ("switch", "var r = ''; switch (2) { case 1: r = 'a'; break; case 2: r = 'b'; break; default: r = 'c'; } r", Some("b")),
        ("for_in_of", "var out = ''; var o = { a: 1, b: 2 }; for (var k in o) out += k; for (var v of [3, 4]) out += v; out", Some("ab34")),
        ("do_while", "var n = 0; do { n++; } while (n < 3); n", Some("3")),
        ("delete", "var o = { a: 1 }; delete o.a; typeof o.a", Some("undefined")),
        ("typeof_instanceof_in", "typeof 'x' + ':' + ([] instanceof Array) + ':' + ('a' in { a: 1 })", Some("string:true:true")),
        ("bitwise_shift", "((5 & 3) | 8) + ':' + (1 << 4) + ':' + (-1 >>> 28) + ':' + (8 >> 1)", Some("9:16:15:4")),
        ("ternary_logical", "var x = 0; var y = x || 3; var z = x ? 1 : 2; y + z", Some("5")),
        ("compound_arithmetic", "var x = 5; x += 2; x *= 3; x -= 1; x /= 2; x %= 4; x", Some("2")),
        ("arrow_this", "var o = { v: 3, m: function () { var f = () => this.v; return f(); } }; o.m()", Some("3")),
        ("default_rest_params", "function f(a = 1, ...rest) { return a + rest.length; } f(undefined, 2, 3)", Some("3")),
        ("spread_call_array", "function f(a, b, c) { return a + b + c; } f(...[1, 2], 3)", Some("6")),
        ("destructure", "var { a, b } = { a: 2, b: 3 }; var [x, y] = [4, 5]; a + b + x + y", Some("14")),
        ("template_literal", "var n = 4; `a${n + 1}b`", Some("a5b")),
        ("regex_literal_test", "/a(b)/.test('xab')", Some("true")),
        ("regex_replace_callback", "'a1b2'.replace(/\\d/g, function (m) { return '[' + m + ']'; })", Some("a[1]b[2]")),
        ("async_await_function", "async function f() { return 1; } typeof f", Some("function")),
        ("promise_then", "var out = 0; Promise.resolve(5).then(function (v) { out = v; }); 'set'", Some("set")),
        ("map_set", "var m = new Map(); m.set('a', 1); var s = new Set([1, 2, 2]); m.get('a') + s.size", Some("3")),
        ("symbol_type", "typeof Symbol('x')", Some("symbol")),
        // Object builtins
        ("object_keys_values_entries", "var o = { a: 1, b: 2 }; Object.keys(o).join('') + Object.values(o).join('') + Object.entries(o).length", Some("ab122")),
        ("object_assign", "Object.assign({}, { a: 1 }, { b: 2 }).a + Object.assign({}, { a: 1 }, { b: 2 }).b", Some("3")),
        ("object_create", "var p = { x: 1 }; var o = Object.create(p); o.x", Some("1")),
        ("object_fromEntries", "Object.fromEntries([['a', 1]]).a", Some("1")),
        ("object_freeze", "var o = Object.freeze({ a: 1 }); Object.isFrozen(o)", Some("true")),
        ("object_hasOwn", "Object.prototype.hasOwnProperty.call({ a: 1 }, 'a')", Some("true")),
        // Array builtins
        ("array_from_of", "Array.from('ab').join('') + Array.of(1, 2).join('')", Some("ab12")),
        ("array_map_filter_reduce", "[1, 2, 3].map(function (x) { return x * 2; }).filter(function (x) { return x > 2; }).reduce(function (a, b) { return a + b; }, 0)", Some("10")),
        ("array_some_every_find", "[1, 2, 3].some(function (x) { return x > 2; }) + ':' + [1, 2, 3].every(function (x) { return x > 0; }) + ':' + [1, 2, 3].find(function (x) { return x > 1; })", Some("true:true:2")),
        ("array_includes_indexof", "[1, 2, 3].includes(2) + ':' + [1, 2, 3].indexOf(3) + ':' + [1, 2, 3].lastIndexOf(1)", Some("true:2:0")),
        ("array_slice_splice_concat", "var a = [1, 2, 3, 4]; var b = a.slice(1, 3); a.splice(1, 1); b.concat(a).join(',')", Some("2,3,1,3,4")),
        ("array_join_sort_reverse", "[3, 1, 2].sort().join('') + ':' + [1, 2].reverse().join('')", Some("123:21")),
        ("array_flat", "[1, [2, [3]]].flat(2).join('')", Some("123")),
        ("array_push_pop_shift_unshift", "var a = [1]; a.push(2); var p = a.pop(); a.unshift(0); var s = a.shift(); p + ':' + s + ':' + a.join('')", Some("2:0:1")),
        ("array_foreach", "var out = ''; ['a', 'b'].forEach(function (v, i) { out += i + v; }); out", Some("0a1b")),
        ("array_findIndex_includes_nan", "[1, 2].findIndex(function (x) { return x === 2; })", Some("1")),
        // String builtins
        ("string_slice_substring_substr", "'abcdef'.slice(1, 3) + ':' + 'abcdef'.substring(2, 4) + ':' + 'abcdef'.substr(1, 2)", Some("bc:cd:bc")),
        ("string_indexof_includes_starts_ends", "'abc'.indexOf('b') + ':' + 'abc'.includes('c') + ':' + 'abc'.startsWith('a') + ':' + 'abc'.endsWith('c')", Some("1:true:true:true")),
        ("string_split_join", "'a,b,c'.split(',').join('-')", Some("a-b-c")),
        ("string_trim_pad", "'  x  '.trim() + ':' + '1'.padStart(3, '0') + ':' + '1'.padEnd(3, '0')", Some("x:001:100")),
        ("string_case_repeat", "'ab'.toUpperCase() + 'CD'.toLowerCase() + 'x'.repeat(3)", Some("ABcdxxx")),
        ("string_char_codepoint", "'abc'.charAt(1) + ':' + 'abc'.charCodeAt(0) + ':' + 'abc'.codePointAt(2)", Some("b:97:99")),
        ("string_match_search", "'abc123'.search(/\\d/) + ':' + ('abc123'.match(/\\d+/)[0])", Some("3:123")),
        ("string_replaceAll", "'a-b-c'.replaceAll('-', '_')", Some("a_b_c")),
        ("string_fromCharCode", "String.fromCharCode(65) + String.fromCharCode(66)", Some("AB")),
        // Number/Math/JSON/Date
        ("number_static", "Number.isNaN(NaN) + ':' + Number.isFinite(3) + ':' + Number.isInteger(3) + ':' + Number.parseInt('42px', 10)", Some("true:true:true:42")),
        ("number_tofixed", "(1.2345).toFixed(2) + ':' + (255).toString(16)", Some("1.23:ff")),
        ("math_basics", "Math.floor(1.9) + ':' + Math.ceil(1.1) + ':' + Math.round(1.5) + ':' + Math.abs(-2) + ':' + Math.max(1, 9, 3) + ':' + Math.min(1, 9, 3) + ':' + Math.pow(2, 3)", Some("1:2:2:2:9:1:8")),
        ("math_random", "typeof Math.random()", Some("number")),
        ("math_trig_log", "Math.sqrt(16) + ':' + Math.sin(0) + ':' + Math.cos(0) + ':' + Math.log(1)", Some("4:0:1:0")),
        ("json_parse_stringify", "JSON.parse(JSON.stringify({ a: 1, b: [2, 3] })).b[1]", Some("3")),
        ("json_stringify_replacer", "JSON.stringify({ a: 1, b: 2 }, ['a'])", Some("{\"a\":1}")),
        ("date_now_getTime", "typeof Date.now() + ':' + typeof new Date().getTime()", Some("number:number")),
        ("date_iso", "new Date(0).toISOString()", Some("1970-01-01T00:00:00.000Z")),
        ("date_utc_parse", "Date.UTC(2020, 0, 1) === Date.parse('2020-01-01T00:00:00.000Z')", Some("true")),
        // Error and URI/global functions
        ("error_subclasses", "var e = new TypeError('bad'); (e instanceof TypeError) + ':' + (e instanceof Error) + ':' + e.name + ':' + e.message", Some("true:true:TypeError:bad")),
        ("error_stack", "typeof new Error('x').stack", Some("string")),
        ("parseint_parsefloat", "parseInt('0x10') + ':' + parseInt('11', 2) + ':' + parseFloat('3.5px')", Some("16:3:3.5")),
        ("uri_functions", "decodeURIComponent(encodeURIComponent('a b/c?d=e'))", Some("a b/c?d=e")),
        ("isfinite_isnan", "isNaN('x') + ':' + isFinite(1) + ':' + isFinite(Infinity)", Some("true:true:false")),
        // Function / Promise / collection edge
        ("function_length_name", "(function f(a, b) {}).length + ':' + (function f(a, b) {}).name", Some("2:f")),
        ("promise_all", "var out = ''; Promise.all([Promise.resolve(1), 2]).then(function (v) { out = v.join(''); }); out", Some("")),
        ("promise_catch", "var out = ''; Promise.reject('bad').catch(function (e) { out = e; }); 'set'", Some("set")),
        ("set_map_iteration", "var out = ''; var s = new Set([1, 2]); s.forEach(function (v) { out += v; }); out", Some("12")),
        ("weakmap", "var w = new WeakMap(); var k = {}; w.set(k, 5); w.get(k)", Some("5")),
        ("proxy_reflect", "typeof Proxy + ':' + typeof Reflect", Some("undefined:undefined")),
        ("typed_array", "typeof Uint8Array + ':' + (typeof ArrayBuffer)", Some("function:function")),
        ("hex_literal_value", "var x = 0x10; x", Some("16")),
        ("binary_literal_value", "var x = 0b101; x", Some("5")),
        ("octal_literal_value", "var x = 0o17; x", Some("15")),
        ("numeric_separator_value", "var x = 1_000; x", Some("1000")),
        ("bigint", "typeof 10n", Some("bigint")),
        ("array_flatmap_findlast", "[1, 2].flatMap(function (x) { return [x, x]; }).join('') + ':' + typeof [1].findLast", Some("1122:function")),
        ("generator", "function* g() { yield 1; } typeof g", Some("function")),
        ("yield_star_delegation", "function* a() { yield 1; yield 2; return 9; } function* b() { var r = yield* a(); yield r + 1; } var it = b(); var x = it.next(); var y = it.next(); var z = it.next(); x.value + ':' + y.value + ':' + z.value", Some("1:2:10")),
        ("yield_star_array", "function* a() { yield* [3, 4]; return 5; } var it = a(); var out = []; var r; while (!(r = it.next()).done) out.push(r.value); out.push(r.value); out.join(',')", Some("3,4,5")),
        ("async_generator_method", "async function* ag() { yield 1; } var it = ag(); typeof it.next + ':' + typeof it.next()", Some("function:object")),
        ("async_generator_start_sync", "var out = ''; async function* ag() { out += 'a'; yield await Promise.resolve(1); out += 'b'; } var it = ag(); it.next(); out", Some("a")),
        ("for_await_syntax", "typeof (async function () { for await (const v of []) { } })", Some("function")),
        ("async_iterator_hooks", "var ag = (async function* () {})(); var g = (function* () {})(); (ag[Symbol.asyncIterator]() === ag) + ':' + (g[Symbol.iterator]() === g) + ':' + typeof Symbol.asyncIterator", Some("true:true:symbol")),
        ("generator_next", "function* g() { yield 1; yield 2; } var it = g(); var a = it.next(); var b = it.next(); a.value + ':' + a.done + ':' + b.value + ':' + b.done", Some("1:false:2:false")),
        ("generator_resume_value", "function* g() { var x = yield 1; return x + 1; } var it = g(); it.next(); var r = it.next(4); r.value + ':' + r.done", Some("5:true")),
        ("generator_throw_caught", "function* g() { try { yield 1; } catch (e) { yield 'caught:' + e; } } var it = g(); it.next(); var r = it.throw('x'); r.value + ':' + r.done", Some("caught:x:false")),
        ("async_await_starts_synchronously", "var out = 'x'; async function f() { out = 'a'; await Promise.resolve(); out = 'b'; } f(); out", Some("a")),
        ("optional_chaining", "var o = { a: { b: 2 } }; o?.a?.b", Some("2")),
        ("exponent_operator", "2 ** 3", Some("8")),
        ("computed_property", "var k = 'x'; var o = { [k]: 4 }; o.x", Some("4")),
        ("label_break", "var n = 0; outer: for (;;) { n++; break outer; } n", Some("1")),
        ("console_method_breadth", "typeof console.log + ':' + typeof console.info + ':' + typeof console.warn + ':' + typeof console.error + ':' + typeof console.debug", Some("function:function:function:function:function")),
    ]
}

fn api_rows() -> Vec<(&'static str, bool, String)> {
    let mut rows = Vec::new();

    let mut inspect_rt = Runtime::new();
    let object = inspect_rt
        .eval("var o = { a: [1, 2] }; o")
        .expect("object eval");
    let got = inspect_rt.inspect(&object);
    rows.push((
        "inspect_object",
        got == "{ a: [1, 2] }",
        format!("got `{got}`"),
    ));
    let cycle = inspect_rt
        .eval("var c = {}; c.self = c; c")
        .expect("cycle eval");
    let got = inspect_rt.inspect(&cycle);
    rows.push((
        "inspect_cycle",
        got == "{ self: [Circular] }",
        format!("got `{got}`"),
    ));

    let mut console_rt = Runtime::new();
    let _ = console_rt
        .eval("console.log('a'); console.info('b'); console.warn('c'); console.error('d');");
    let entries = console_rt.take_console_entries();
    let levels_ok = entries.len() == 4
        && entries[0].level == ConsoleLevel::Log
        && entries[1].level == ConsoleLevel::Info
        && entries[2].level == ConsoleLevel::Warn
        && entries[3].level == ConsoleLevel::Error
        && console_rt.console_lines().is_empty();
    rows.push((
        "console_level_drain",
        levels_ok,
        format!("got {} entries", entries.len()),
    ));

    let mut interrupt_rt = Runtime::new();
    let _ = interrupt_rt.eval("var keep = 7;");
    let flag = interrupt_rt.interrupt_handle();
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let stop_worker = stop.clone();
    let worker = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(20));
        while !stop_worker.load(std::sync::atomic::Ordering::SeqCst) {
            flag.store(true, std::sync::atomic::Ordering::SeqCst);
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    });
    let stopped = match interrupt_rt.eval("while (true) {}") {
        Err(error) => error.message.contains("script interrupted"),
        Ok(_) => false,
    };
    stop.store(true, std::sync::atomic::Ordering::SeqCst);
    let _ = worker.join();
    let persisted = interrupt_rt.eval("keep + 1").ok() == Some(jawnjs::Value::Num(8.0));
    rows.push((
        "interrupt_keeps_globals",
        stopped && persisted,
        format!("stopped={stopped} persisted={persisted}"),
    ));

    let located = matches!(
        jawnjs::parse("var x = ;"),
        Err(ref error) if error.line == Some(1) && error.column == Some(9) && !error.is_incomplete()
    );
    let incomplete = matches!(
        jawnjs::parse("function f() {"),
        Err(ref error) if error.is_incomplete() && error.line == Some(1)
    );
    let unterminated = matches!(
        jawnjs::parse("'abc"),
        Err(ref error) if error.is_incomplete() && error.line == Some(1)
    );
    rows.push((
        "parse_location_incomplete",
        located && incomplete && unterminated,
        format!("located={located} incomplete={incomplete} unterminated={unterminated}"),
    ));

    let mut repl = Repl::new();
    let first = repl.evaluate("var answer = 40;");
    let second = repl.evaluate("answer + 2");
    let object = repl.evaluate("({ a: [1, 2] })");
    rows.push((
        "repl_driver_eval",
        !first.is_error()
            && second.value.as_deref() == Some("42")
            && object.value.as_deref() == Some("{ a: [1, 2] }"),
        format!("got `{:?}` / `{:?}`", second.value, object.value),
    ));

    let mut continuing = Repl::new();
    let open = continuing.evaluate("function add(a, b) {");
    let body = continuing.evaluate("  return a + b;");
    let closed = continuing.evaluate("}");
    let call = continuing.evaluate("add(2, 3)");
    rows.push((
        "repl_continuation",
        open.is_incomplete()
            && body.is_incomplete()
            && !closed.is_incomplete()
            && !closed.is_error()
            && call.value.as_deref() == Some("5"),
        format!(
            "open={} body={} closed_err={:?} call={:?}",
            open.is_incomplete(),
            body.is_incomplete(),
            closed.error,
            call.value
        ),
    ));

    let mut console_repl = Repl::new();
    let turn = console_repl.evaluate("console.warn('w'); console.log('l');");
    rows.push((
        "repl_console_drain",
        turn.console.len() == 2
            && turn.console[0].level == ConsoleLevel::Warn
            && turn.console[1].level == ConsoleLevel::Log,
        format!("got {} entries", turn.console.len()),
    ));

    let mut interrupting = Repl::new();
    let _ = interrupting.evaluate("var keep = 7;");
    let flag = interrupting.interrupt_handle();
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let stop_worker = stop.clone();
    let worker = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(20));
        while !stop_worker.load(std::sync::atomic::Ordering::SeqCst) {
            flag.store(true, std::sync::atomic::Ordering::SeqCst);
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    });
    let stopped = interrupting.evaluate("while (true) {}");
    stop.store(true, std::sync::atomic::Ordering::SeqCst);
    let _ = worker.join();
    let persisted = interrupting.evaluate("keep + 1").value.as_deref() == Some("8");
    let located = interrupting
        .evaluate("var x = ;")
        .error
        .as_ref()
        .map(|error| (error.line, error.column))
        == Some((Some(1), Some(9)));
    rows.push((
        "repl_interrupt_and_location",
        stopped.error.is_some() && persisted && located,
        format!(
            "stopped={} persisted={persisted} located={located}",
            stopped.error.is_some()
        ),
    ));

    rows
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let json = std::env::args().any(|a| a == "--json");
    let mut passed = 0usize;
    let mut failed: Vec<(&str, String)> = Vec::new();
    let mut rows: Vec<(&str, bool, String)> = Vec::new();
    for (name, source, expected) in probes() {
        let mut rt = Runtime::new();
        let outcome = rt.eval(source);
        let _ = rt.drain_jobs();
        let (ok, detail) = match outcome {
            Ok(value) => {
                let got = fmt(&value);
                match expected {
                    Some(want) => (got == want, format!("got `{got}` want `{want}`")),
                    None => (true, format!("got `{got}`")),
                }
            }
            Err(error) => (false, format!("error: {error}")),
        };
        if ok {
            passed += 1;
        } else {
            failed.push((name, detail.clone()));
        }
        rows.push((name, ok, detail));
    }
    for (name, ok, detail) in api_rows() {
        if ok {
            passed += 1;
        } else {
            failed.push((name, detail.clone()));
        }
        rows.push((name, ok, detail));
    }
    if json {
        print!("{{\"total\":{},\"passed\":{},\"failed\":{},\"results\":[", rows.len(), passed, failed.len());
        for (i, (name, ok, detail)) in rows.iter().enumerate() {
            if i > 0 {
                print!(",");
            }
            print!(
                "{{\"name\":\"{}\",\"ok\":{},\"detail\":\"{}\"}}",
                name,
                ok,
                detail.replace('\\', "\\\\").replace('"', "\\\"")
            );
        }
        println!("]}}");
    } else {
        for (name, ok, detail) in &rows {
            println!("{} {:32} {}", if *ok { "PASS" } else { "FAIL" }, name, if *ok { String::new() } else { detail.clone() });
        }
        println!("{} probes: {} passed, {} failed", rows.len(), passed, failed.len());
    }
    Ok(())
}
