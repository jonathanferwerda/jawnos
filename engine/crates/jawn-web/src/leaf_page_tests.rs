//! Page-wiring tests for the leaf features.
//!
//! `Page` lives in the `jawn-web` crate (it owns the DOM, style and layout the
//! leaves attach to), so the tests that construct a Page and call its
//! audio/media/rtc/clipboard/IndexedDB host-wiring helpers stay here while the
//! leaf implementations live in `jawn-web-leaf`.

use std::time::{SystemTime, UNIX_EPOCH};

use crate::runtime::test_support::RecordingRuntime;
use crate::runtime::{JsRuntime, JsValue};
use crate::{ConnectionState, MediaKind, Page, StoreOptions};

#[test]
fn page_web_audio_wiring_exposes_the_context() {
    let page = Page::parse("<p>hi</p>");
    assert_eq!(page.audio.sample_rate(), 48_000);
    let mut runtime = RecordingRuntime::new();
    page.install_web_audio_host_functions(&mut runtime)
        .unwrap();
    assert_eq!(
        runtime
            .call_global("__jawn_audio_sample_rate", &[])
            .unwrap(),
        JsValue::Number(48_000.0)
    );
}

#[test]
fn page_media_wiring_exposes_the_hub() {
    let page = Page::parse("<p>hi</p>");
    let id = page.media.create(MediaKind::Audio);
    assert_eq!(page.media.element(id).unwrap().kind, MediaKind::Audio);
    let mut runtime = RecordingRuntime::new();
    page.install_media_host_functions(&mut runtime).unwrap();
    assert_eq!(
        runtime
            .call_global("__jawn_media_state", &[(id as f64).into()])
            .unwrap()
            .as_str()
            .unwrap()
            .contains("\"state\":\"empty\""),
        true
    );
}

#[test]
fn page_rtc_wiring_exposes_the_hub() {
    let page = Page::parse("<p>hi</p>");
    let id = page.rtc.create_connection();
    assert_eq!(
        page.rtc.connection(id).unwrap().connection_state,
        ConnectionState::New
    );
    let mut runtime = RecordingRuntime::new();
    page.install_rtc_host_functions(&mut runtime).unwrap();
    let state = runtime
        .call_global("__jawn_rtc_state", &[(id as f64).into()])
        .unwrap();
    assert!(state
        .as_str()
        .unwrap()
        .contains("\"connectionState\":\"new\""));
    assert!(runtime
        .evals
        .iter()
        .any(|script| script.contains("RTCPeerConnection")));
}

#[test]
fn page_clipboard_wiring_exposes_the_clipboard() {
    let page = Page::parse("<p>hi</p>");
    page.clipboard.allow();
    page.clipboard.write_text("copied").unwrap();
    assert_eq!(page.clipboard.text(), "copied");
    let mut runtime = RecordingRuntime::new();
    page.install_clipboard_host_functions(&mut runtime).unwrap();
    assert_eq!(
        runtime
            .call_global("__jawn_clipboard_read", &[])
            .unwrap(),
        JsValue::String("copied".into())
    );
}

#[test]
fn page_indexeddb_round_trips_through_the_page_api() {
    let page = Page::parse("<p>hi</p>");
    page.indexeddb
        .open("https://example.com", "app", &[("kv", StoreOptions::new())])
        .unwrap();
    page.indexeddb
        .put("https://example.com", "app", "kv", Some("theme"), "dark")
        .unwrap();
    assert_eq!(
        page.indexeddb
            .get("https://example.com", "app", "kv", "theme")
            .unwrap()
            .as_deref(),
        Some("dark")
    );
    let mut runtime = RecordingRuntime::new();
    page.install_indexeddb_host_functions("https://example.com/page", &mut runtime)
        .unwrap();
    let value = runtime
        .call_global(
            "__jawn_idb_get",
            &["app".into(), "kv".into(), "theme".into()],
        )
        .unwrap();
    assert_eq!(value, JsValue::String("dark".into()));
    assert!(page
        .install_indexeddb_host_functions("not a url", &mut runtime)
        .is_err());
}

fn temp_indexeddb_path(tag: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "jawn-web-indexeddb-{tag}-{}-{}.bin",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0)
    ))
}

#[test]
fn page_indexeddb_save_and_load_helpers_round_trip() {
    let page = Page::parse("<p>hi</p>");
    page.indexeddb
        .open("https://example.com", "notes", &[("notes", StoreOptions::new())])
        .unwrap();
    page.indexeddb
        .put("https://example.com", "notes", "notes", Some("1"), "first")
        .unwrap();
    page.indexeddb
        .put("https://example.com", "notes", "notes", Some("custom"), "second")
        .unwrap();
    page.indexeddb
        .open("https://other.com", "settings", &[("kv", StoreOptions::new())])
        .unwrap();
    page.indexeddb
        .put("https://other.com", "settings", "kv", Some("theme"), "dark")
        .unwrap();
    let path = temp_indexeddb_path("page-roundtrip");
    assert_eq!(page.save_indexeddb(&path).unwrap(), 3);
    let loaded = Page::parse("<p>hi</p>");
    loaded.indexeddb.load_from_path(&path).unwrap();
    assert_eq!(
        loaded
            .indexeddb
            .get("https://example.com", "notes", "notes", "1")
            .unwrap()
            .as_deref(),
        Some("first")
    );
    let _ = std::fs::remove_file(&path);
}
