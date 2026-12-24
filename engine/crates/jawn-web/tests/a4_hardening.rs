//! A4.5 hardening integration tests: hostile malformed pages never panic the
//! engine, and the host-boundary validators, re-entrancy guard and integrity
//! script are reachable through the public `jawn_web` API.
//!
//! These exercise the crate as an external consumer (the way the staged
//! `jawn-web` host does); the fine-grained boundary unit tests live in
//! `src/hardening.rs`.

use jawn_web::{
    host_call_depth, install_integrity, validate_host_name, validate_host_string, BoundaryError,
    HostArguments, JsValue, NullRuntime, Page, ReentrancyGuard, INTEGRITY_JS,
    MAX_HOST_STRING_BYTES,
};

/// Malformed HTML, script and host-call inputs: the engine must contain every
/// one of these without panicking. Scripts evaluated through the unavailable
/// `NullRuntime` return an error `Result`, never an abort.
#[test]
fn hostile_pages_and_scripts_are_contained_without_panicking() {
    let hostile = [
        "",
        "<html><body><p>unclosed",
        "<script>while ( { [ ( ; </script>",
        "<script>function ((( {{{ ??? </script>",
        "<img src=x onerror=alert(1)>",
        "<script>\0\0bad bytes\0</script>",
        "<style>body { color: #ff0000; </style><div>ok</div>",
        "<script>__jawn_fetch('GET', 'http://x.test', 'a\0b')</script>",
        "<table><tr><td>a<td>b<tr><td>c</table>",
        "<textarea><script>not a real script</textarea><p>after</p>",
        &format!("<script>{}</script>", "var x = 1; ".repeat(2000)),
    ];

    let mut runtime = NullRuntime;
    for input in hostile {
        let page = Page::parse(input);
        let _scene = page.scene(320, 240);
        let _frame = page.frame(64, 64);
        let _scripts = page.scripts();
        // NullRuntime reports the missing backend as an Err; the page/host
        // stays alive and can be dropped normally.
        let _ = page.run_scripts(&mut runtime);
    }
}

#[test]
fn boundary_validators_refuse_oversize_nul_and_bad_names() {
    assert_eq!(
        validate_host_string("ok", 0).unwrap(),
        "ok"
    );
    assert!(matches!(
        validate_host_string("bad\0byte", 2),
        Err(BoundaryError::NulByte { index: 2 })
    ));
    let huge = "x".repeat(MAX_HOST_STRING_BYTES + 1);
    assert!(matches!(
        validate_host_string(&huge, 0),
        Err(BoundaryError::StringTooLong { .. })
    ));

    assert!(validate_host_name("__jawn_fetch").is_ok());
    assert!(validate_host_name("jawnos.route").is_ok());
    for bad in ["", "has space", "new\nline", "8start", "dash-name"] {
        assert!(
            matches!(validate_host_name(bad), Err(BoundaryError::BadName { .. })),
            "{bad:?} must be refused"
        );
    }

    let args = vec![
        JsValue::String("a\0b".to_string()),
        JsValue::Number(f64::NAN),
        JsValue::Bool(true),
    ];
    let host = HostArguments::new(&args);
    assert!(host.require_arity(3, 3).is_ok());
    assert!(host.require_arity(0, 1).is_err());
    assert!(matches!(
        host.string(0),
        Err(BoundaryError::NulByte { index: 0 })
    ));
    assert!(matches!(
        host.number(1),
        Err(BoundaryError::NonFinite { index: 1 })
    ));
    assert_eq!(host.bool(2).unwrap(), true);
    assert!(host.optional_string(9).unwrap().is_none());
}

#[test]
fn reentrancy_guard_recovers_after_drop() {
    assert_eq!(host_call_depth(), 0);
    {
        let _guard = ReentrancyGuard::enter().expect("first frame enters");
        assert_eq!(host_call_depth(), 1);
    }
    assert_eq!(host_call_depth(), 0, "drop decrements the depth");
}

#[test]
fn integrity_script_locks_host_globals_and_reports_without_backend() {
    assert!(INTEGRITY_JS.contains("__jawn_"));
    assert!(INTEGRITY_JS.contains("Object.defineProperty"));
    assert!(INTEGRITY_JS.contains("Object.freeze"));

    // The default test build has no JS backend; installation reports the
    // unavailable runtime rather than panicking. The successful install path
    // is covered by the crate's hardening unit tests with a recording runtime.
    let mut runtime = NullRuntime;
    assert!(install_integrity(&mut runtime).is_err());
}
