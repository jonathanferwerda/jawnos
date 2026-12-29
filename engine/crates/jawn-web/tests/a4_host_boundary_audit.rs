//! A4.5 host-boundary audit for the newer host surfaces (job 00000056).
//!
//! Every `__jawn_*` registration in XHR/fetch, canvas, media/audio/RTC,
//! WebAuthn, URL/history/clipboard/encoding, IndexedDB/Cache Storage/Service
//! Worker and trust now registers through `crate::hardening::guard_host`:
//! arity bounds, string NUL/size validation, non-finite number refusal and the
//! re-entrancy cap all run before the callback's own checks.

use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use jawn_web::{
    guard_host, host_call_depth, JsError, JsValue, ReentrancyGuard, MAX_HOST_ARGS,
    MAX_HOST_REENTRANCY_DEPTH,
};

const AUDITED_SURFACES: &[&str] = &[
    "xhr", "net", "canvas", "media", "audio", "rtc", "webauthn", "url_api", "trust",
    "indexeddb", "cache_storage", "service_worker", "history", "clipboard", "encoding",
];

fn src_path(name: &str) -> PathBuf {
    let here = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("src")
        .join(format!("{name}.rs"));
    if here.exists() {
        return here;
    }
    // The text layer (encoding, html, bidi, font, text), the network/storage
    // layer (xhr, net, storage, ...) and the browser-feature leaves (media,
    // audio, rtc, clipboard, indexeddb) live in sibling crates after the
    // 00000652 crate split.
    for sibling in ["jawn-web-text", "jawn-web-net", "jawn-web-leaf", "jawn-web-dom"] {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../")
            .join(sibling)
            .join("src")
            .join(format!("{name}.rs"));
        if path.exists() {
            return path;
        }
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../jawn-web-text/src")
        .join(format!("{name}.rs"))
}

#[test]
fn every_audited_surface_registers_guarded_host_functions() {
    let mut total_registrations = 0usize;
    let mut total_guards = 0usize;
    for surface in AUDITED_SURFACES {
        let source = fs::read_to_string(src_path(surface))
            .unwrap_or_else(|error| panic!("read {surface}.rs: {error}"));
        let registrations = source.matches("define_host_function(").count();
        let guards = source.matches("::hardening::guard_host(").count();
        assert!(
            registrations > 0,
            "{surface}.rs registers no host functions (audited surface moved?)"
        );
        assert_eq!(
            registrations, guards,
            "{surface}.rs has {registrations} registrations but {guards} guarded; every __jawn_* host function must use guard_host"
        );
        assert!(
            source.contains("guard_host("),
            "{surface}.rs lacks the guard_host boundary wrapper"
        );
        total_registrations += registrations;
        total_guards += guards;
    }
    assert!(
        total_registrations >= 250,
        "expected the audited surfaces' host functions, found {total_registrations}"
    );
    assert_eq!(total_registrations, total_guards);
}

#[test]
fn guard_host_enforces_size_finite_arity_and_reentrancy() {
    let mut guarded = guard_host(Box::new(|args| {
        Ok(JsValue::String(format!("{}", args.len())))
    }));
    assert_eq!(
        guarded(&[JsValue::String("ok".to_string())]).unwrap(),
        JsValue::String("1".to_string())
    );
    let error = guarded(&[JsValue::String("bad\0byte".to_string())]).unwrap_err();
    assert!(error.message.contains("NUL byte"), "{}", error.message);
    let error = guarded(&[JsValue::Number(f64::NAN)]).unwrap_err();
    assert!(error.message.contains("finite number"), "{}", error.message);
    let error = guarded(&[JsValue::Number(f64::INFINITY)]).unwrap_err();
    assert!(error.message.contains("finite number"), "{}", error.message);
    let too_many = vec![JsValue::Undefined; MAX_HOST_ARGS + 1];
    let error = guarded(&too_many).unwrap_err();
    assert!(error.message.contains("expects 0..=64"), "{}", error.message);

    let mut held = Vec::new();
    for _ in 0..MAX_HOST_REENTRANCY_DEPTH {
        held.push(ReentrancyGuard::enter().unwrap());
    }
    assert_eq!(host_call_depth(), MAX_HOST_REENTRANCY_DEPTH);
    let error = guarded(&[]).unwrap_err();
    assert!(
        error.message.contains("re-entrancy"),
        "guard_host is capped: {}",
        error.message
    );
    drop(held);
    assert_eq!(host_call_depth(), 0);

    // The callback itself is not called when the boundary refuses.
    let called = Arc::new(AtomicBool::new(false));
    let called_inner = called.clone();
    let mut inner = guard_host(Box::new(move |_args| {
        called_inner.store(true, Ordering::SeqCst);
        Ok(JsValue::Undefined)
    }));
    let error = inner(&[JsValue::String("bad\0".to_string())]).unwrap_err();
    assert!(matches!(error, JsError { .. }));
    assert!(
        !called.load(Ordering::SeqCst),
        "refused calls never reach the host callback"
    );
}
