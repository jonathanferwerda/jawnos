// tests-for: engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web/tests/heap_retention.rs
// covers:    job 00001049 — DOM node wrappers must not re-create their accessor
//            and method closures per wrapped node. Every wrapper in
//            DOM_SHIM_JS `wrap(id)` used to be an object literal with ~180
//            function-valued properties, so the Manager's ~13k DOM nodes cost
//            ~2M jawnjs heap objects and tripped the 2,000,000-object cap.
//            The shared functions now live on `nodeProto` and read `this._id`;
//            a wrapper is one plain object.
#![cfg(feature = "jawnjs")]

use jawn_web::{JawnJsRuntime, JsRuntime, JsValue, Page, PagePolicy};

fn eval_str(runtime: &mut dyn JsRuntime, expr: &str) -> String {
    match runtime.eval(expr) {
        Ok(JsValue::String(text)) => text,
        Ok(JsValue::Bool(value)) => value.to_string(),
        Ok(JsValue::Number(value)) => format!("{value}"),
        Ok(other) => format!("{other:?}"),
        Err(error) => format!("error: {}", error.message),
    }
}

/// Run a page that wraps `nodes` elements (a div plus a span child each, every
/// accessor/method path touched), then return the live heap-object count after
/// a full mark/sweep.
fn heap_objects_after_wrapping(nodes: usize) -> usize {
    let html = format!(
        r#"<div id="host"></div><script>
            var host = document.getElementById('host');
            var touched = 0;
            for (var i = 0; i < {nodes}; i++) {{
              var d = document.createElement('div');
              d.id = 'n' + i;
              d.className = 'row';
              d.setAttribute('data-i', String(i));
              var child = document.createElement('span');
              child.textContent = 'row ' + i;
              d.appendChild(child);
              host.appendChild(d);
              touched += d.tagName.length + (d.nodeType > 0 ? 1 : 0);
              touched += child.textContent.length;
            }}
            globalThis.__touched = touched;
            globalThis.__hostTag = host.tagName;
        </script>"#
    );
    let mut page = Page::parse(&html);
    let mut runtime = JawnJsRuntime::new().unwrap();
    page.run_page(
        "https://jawnos.test/manager",
        &mut runtime,
        &PagePolicy::first_party(),
        0,
    )
    .expect("first-party page runs");
    runtime.collect_garbage();
    runtime.heap_stats().0
}

#[test]
fn dom_node_wrappers_do_not_allocate_their_methods_per_node() {
    let control = heap_objects_after_wrapping(0);
    let nodes = 400;
    let wrapped = heap_objects_after_wrapping(nodes);
    let delta = wrapped.saturating_sub(control);
    // Before the fix each wrapper recreated ~180 accessor/method closures: 400
    // nodes x 2 wrappers was ~150k heap objects. After hoisting the shared
    // functions onto nodeProto a wrapper is one object, so the pair costs 2.
    let per_node = nodes * 2 * 4;
    println!(
        "wrapping {nodes} nodes: control {control} wrapped {wrapped} delta {delta} (limit {per_node})"
    );
    assert!(
        delta <= per_node,
        "wrapping {nodes} nodes allocated {delta} heap objects (control {control}, wrapped {wrapped}); \
         expected at most {per_node} — the DOM wrapper is re-creating its functions per node"
    );
    assert!(
        delta >= nodes,
        "expected the {nodes} live DOM wrappers to remain on the heap, got delta {delta}"
    );
}

#[test]
fn dom_wrappers_share_one_prototype_and_read_their_own_node() {
    let mut page = Page::parse(
        r#"<div id="a">first</div><div id="b">second</div><script>
            var a = document.getElementById('a');
            var b = document.getElementById('b');
            var p = (typeof Object.getPrototypeOf === 'function') ? Object.getPrototypeOf(a) : null;
            globalThis.__sharedProto = (p !== null && p === Object.getPrototypeOf(b));
            globalThis.__sharedMethod = (a.getAttribute === b.getAttribute);
            globalThis.__aText = a.textContent;
            globalThis.__bText = b.textContent;
            a.setAttribute('data-own', 'a');
            b.setAttribute('data-own', 'b');
            globalThis.__aOwn = a.getAttribute('data-own');
            globalThis.__bOwn = b.getAttribute('data-own');
            globalThis.__aId = a.id;
            globalThis.__bId = b.id;
        </script>"#,
    );
    let mut runtime = JawnJsRuntime::new().unwrap();
    page.run_page(
        "https://jawnos.test/manager",
        &mut runtime,
        &PagePolicy::first_party(),
        0,
    )
    .expect("first-party page runs");
    assert_eq!(
        eval_str(&mut runtime, "__sharedProto"),
        "true",
        "wrappers must share one nodeProto"
    );
    assert_eq!(
        eval_str(&mut runtime, "__sharedMethod"),
        "true",
        "wrapper accessors/methods must be shared prototype functions"
    );
    for (expr, want) in [
        ("__aText", "first"),
        ("__bText", "second"),
        ("__aOwn", "a"),
        ("__bOwn", "b"),
        ("__aId", "a"),
        ("__bId", "b"),
    ] {
        assert_eq!(
            eval_str(&mut runtime, expr),
            want,
            "{expr} must read its own node id through this._id"
        );
    }
}
