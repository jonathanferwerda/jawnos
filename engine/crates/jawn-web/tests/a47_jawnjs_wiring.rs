//! A4.7 backend wiring integration tests.
//!
//! The whole file is gated on the `jawnjs` Cargo feature so the default
//! dependency-free `jawn-web` test build compiles it to an empty test target.
//! Run with: `cargo test --features jawnjs -p jawn-web --test a47_jawnjs_wiring`.
#![cfg(feature = "jawnjs")]

use jawn_web::{
    available_runtime_names, run_conformance_scripts, select_runtime, JsValue,
    CONFORMANCE_SCRIPTS,
};

#[test]
fn jawnjs_backend_is_compiled_selected_and_reports_capabilities() {
    let names = available_runtime_names();
    assert!(names.contains(&"jawnjs"), "backends: {names:?}");
    assert!(names.contains(&"none"));

    let runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend constructs");
    assert_eq!(runtime.name(), "jawnjs");

    let caps = runtime.capabilities();
    assert_eq!(caps.name, "jawnjs");
    assert!(!caps.version.is_empty());
    assert!(
        caps.features.iter().any(|f| f == "promises"),
        "features: {:?}",
        caps.features
    );
}

#[test]
fn jawnjs_runs_the_conformance_corpus_through_the_seam() {
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let values = run_conformance_scripts(&mut *runtime).expect("conformance corpus runs");
    assert_eq!(values.len(), CONFORMANCE_SCRIPTS.len());
    assert_eq!(values[0], JsValue::Number(2.0));
    assert_eq!(values[1], JsValue::String("ab".to_string()));
    assert_eq!(values[2], JsValue::String("1-2-3".to_string()));
    assert_eq!(values[3], JsValue::Number(42.0));
    assert_eq!(values[4], JsValue::Number(42.0));
    assert_eq!(values[5], JsValue::String("x".to_string()));
    assert_eq!(values[7], JsValue::String("no-document".to_string()));

    // The Promise microtask drains after the script turn and sets the global.
    let global = runtime
        .eval("globalThis.__jawn_c")
        .expect("global read after drain");
    assert_eq!(global, JsValue::Number(7.0));
}

#[test]
fn jawnjs_host_functions_cross_the_runtime_seam() {
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    runtime
        .define_host_function(
            "__jawn_wire_add",
            Box::new(|args| {
                let total: f64 = args.iter().filter_map(JsValue::as_f64).sum();
                Ok(JsValue::Number(total))
            }),
        )
        .expect("host function installs");
    let value = runtime.eval("__jawn_wire_add(20, 22)").unwrap();
    assert_eq!(value, JsValue::Number(42.0));
}

#[test]
fn unavailable_and_unknown_backends_degrade_cleanly() {
    // v8 is a reserved name that is never built: a clean error, not a panic.
    let v8 = select_runtime(Some("v8"))
        .err()
        .expect("v8 is a reserved, unavailable backend");
    assert!(v8.message.contains("v8"), "{}", v8.message);

    // none always constructs and reports unavailable only when evaluated.
    let mut none = select_runtime(Some("none")).unwrap();
    assert_eq!(none.name(), "none");
    assert!(none.eval("1 + 1").is_err());

    // An unknown name is an error rather than a panic.
    assert!(select_runtime(Some("not-a-runtime")).is_err());

    // An explicit jawnjs request on a feature build succeeds; auto prefers an
    // embedded VM when present, else jawnjs, else none.
    assert!(select_runtime(Some("auto")).is_ok());
}
