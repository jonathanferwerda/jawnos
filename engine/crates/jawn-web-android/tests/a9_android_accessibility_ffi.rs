//! A9.2 Android accessibility FFI contract for the Kotlin
//! `AccessibilityNodeProvider` host.
//!
//! `src/abi.rs` is compiled only for `target_os = "android"`, so the exported
//! `jawn_web_android_accessibility_json` / `jawn_web_android_accessibility_action`
//! symbols cannot be linked or called from a host test. This test pins the ABI
//! contract the Kotlin provider depends on by reading the shipped source, and
//! exercises the host-side accessibility tree/action API the FFI wraps:
//!
//! - pre-attach safety: both exports go through `with_host`, which borrows a
//!   host only when one is attached (`as_mut().map(f)`) - the json export
//!   falls back to the empty list `[]` and the action export returns 0, never
//!   panics, before `jawn_web_android_attach` or after `detach`;
//! - null safety: the action export reads its nullable `text` pointer with
//!   `c_text` (null -> empty string -> `None`), and the json export hands back
//!   a thread-local, NUL-terminated `CString` valid until the next call;
//! - the Kotlin-provider rich payload comes from `accessibility::snapshot_json`
//!   (class/value/description/level/scrollable/children); the legacy flat JSON
//!   is only a fallback when the rich serializer is empty.
//!
//! What stays open on the external app repo (~/jawnos-app): the Android shell
//! must package `JawnNativeWebActivity`, an `AccessibilityNodeProvider` that
//! consumes these two symbols over JNI, and wire performAction
//! (Click/SetText/Scroll/Focus/ClearFocus). On-device TalkBack/uiautomator
//! dump verification stays a dated gap (no adb on the QA machines).

use jawn_web_android::{role_name, snapshot, AccessibilityActionOutcome, AndroidPageHost};

const ABI: &str = include_str!("../src/abi.rs");
const LIB: &str = include_str!("../src/lib.rs");

fn host_with(html: &str) -> AndroidPageHost {
    AndroidPageHost::new(html, "https://jawnos.test", 200, 120, false).expect("host")
}

#[test]
fn abi_exports_the_two_accessibility_symbols_with_no_mangle() {
    assert!(
        ABI.contains("#[no_mangle]\npub extern \"C\" fn jawn_web_android_accessibility_json() -> *const c_char"),
        "the json export must stay an unmangled C symbol"
    );
    assert!(
        ABI.contains("#[no_mangle]\npub extern \"C\" fn jawn_web_android_accessibility_action("),
        "the action export must stay an unmangled C symbol"
    );
    assert!(
        ABI.contains("accessibility_id: i32,\n    action: i32,\n    text: *const c_char,\n) -> i32"),
        "the action export takes (id, ACTION_*, nullable text) and returns 1/0"
    );
    // The module is Android-only; a host build must not compile it.
    assert!(
        LIB.contains("#[cfg(target_os = \"android\")]\nmod abi;"),
        "abi.rs stays compiled only for Android, so on-device verification is a dated gap"
    );
}

#[test]
fn json_export_is_pre_attach_safe_and_returns_an_empty_json_list() {
    // with_host maps only an attached host; no host -> None -> "[]".
    assert!(
        ABI.contains("HOST.with(|cell| cell.borrow_mut().as_mut().map(f))"),
        "with_host must not panic when no host is attached"
    );
    let json_fn = ABI
        .split("pub extern \"C\" fn jawn_web_android_accessibility_json")
        .nth(1)
        .expect("json export");
    let json_fn = json_fn.split("pub extern \"C\" fn jawn_web_android_accessibility_action").next().unwrap();
    assert!(
        json_fn.contains("thread_local!") && json_fn.contains("CString"),
        "the json export returns a thread-local NUL-terminated C string"
    );
    assert!(
        json_fn.contains("unwrap_or_else(|| \"[]\".to_string())"),
        "before attach, or with no snapshot, the json export falls back to []"
    );
    assert!(
        json_fn.contains("crate::accessibility::snapshot_json(&nodes)"),
        "the rich Kotlin-provider contract is the primary payload"
    );
    for key in ["class", "value", "description", "children", "level", "scrollable"] {
        assert!(
            include_str!("../src/accessibility.rs").contains(key),
            "the rich field {key} is produced by accessibility::node_json"
        );
    }
}

#[test]
fn action_export_is_null_safe_and_refuses_without_a_host() {
    assert!(
        ABI.contains("fn c_text(pointer: *const c_char) -> String {\n    if pointer.is_null()"),
        "c_text treats a null text pointer as an empty string"
    );
    let action_fn = ABI
        .split("pub extern \"C\" fn jawn_web_android_accessibility_action")
        .nth(1)
        .expect("action export");
    let action_fn = action_fn
        .split("#[no_mangle]")
        .next()
        .unwrap_or(action_fn);
    assert!(
        action_fn.contains("let wanted = c_text(text);"),
        "the action export decodes the nullable text pointer with c_text"
    );
    assert!(
        action_fn.contains("Some(wanted.as_str())"),
        "an empty/null text becomes None (no set-text payload)"
    );
    assert!(
        action_fn.contains(".unwrap_or(0)"),
        "with no host attached the action export refuses with 0 instead of panicking"
    );
    assert!(
        action_fn.contains("Ok(outcome) if outcome.handled => 1,"),
        "a handled action answers 1 and any refusal answers 0"
    );
}

#[test]
fn host_snapshot_and_actions_are_the_tree_the_ffi_exposes() {
    // The FFI wraps host.accessibility_snapshot() / host.accessibility_action();
    // pin that the pure API produces the Kotlin provider fields and action
    // outcomes the Kotlin node provider and performAction depend on.
    let html = "<style>body{margin:0}#go{display:block;width:80px;height:30px;padding:0;border:0}#q{display:block;width:120px;height:20px;padding:0;border:0}</style>\
                <h1>Title</h1><button id=\"go\">Go</button><input id=\"q\" value=\"start\">";
    let mut host = host_with(html);
    let nodes = snapshot(&host.page());
    let root = &nodes[0];
    assert_eq!(root.id, 1, "the document root is accessibility id 1");
    assert_eq!(role_name(jawn_web::Role::Document), "Document");
    let button = nodes
        .iter()
        .find(|node| node.role == "Button")
        .expect("button node");
    assert_eq!(button.android_class, "android.widget.Button");
    assert_eq!(button.name, "Go");
    assert!(!button.children.is_empty() || button.clickable);
    let input = nodes
        .iter()
        .find(|node| node.role == "TextBox")
        .expect("text box node");
    assert_eq!(input.value.as_deref(), Some("start"));
    assert!(input.editable);
    assert_eq!(input.android_class, "android.widget.EditText");

    // performAction through the host: SetText then Focus then ClearFocus.
    let outcome = host
        .accessibility_action(input.id, 32, Some("typed"), None)
        .expect("set text");
    assert!(matches!(outcome, AccessibilityActionOutcome { handled: true, .. }));
    assert_eq!(outcome.value.as_deref(), Some("typed"));
    let outcome = host.accessibility_action(input.id, 1, None, None).expect("focus");
    assert!(outcome.handled);
    assert!(host.page().dom.active_element().is_some(), "ACTION_FOCUS moves DOM focus");
    let outcome = host.accessibility_action(input.id, 2, None, None).expect("clear focus");
    assert!(outcome.handled);
    assert_eq!(host.page().dom.active_element(), None);
    // Null/None text is accepted for Click, and an unknown id/action refuses.
    let outcome = host.accessibility_action(button.id, 16, None, None).expect("click");
    assert!(outcome.handled);
    assert!(host.accessibility_action(9999, 16, None, None).is_err());
    assert!(host.accessibility_action(button.id, 12345, None, None).is_err());
}
