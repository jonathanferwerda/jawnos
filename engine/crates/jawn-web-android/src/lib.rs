//! The Android host for `jawn-web` (A8).
//!
//! The crate is the A8 Android host: it owns one `jawn-web` page per
//! `SurfaceView`, presents rendered frames into an `ANativeWindow` through
//! `jawn-ui`, turns Android touch and IME input into DOM events, follows the
//! Activity lifecycle (with opt-in background audio) and exposes the app's
//! existing Java JNI bridge classes through one `jawnos.android.call(...)`
//! shim.
//!
//! The pure host state is testable on any desktop: only `src/abi.rs` and the
//! `AndroidSurface` target are compiled for `target_os = "android"`. The
//! Android cross-build is `scripts/build_engine.pl --android` with the NDK
//! r30 the app pins.

mod accessibility;
mod bridge;
mod chooser;
mod content_process;
mod host;
mod ime;
mod input;
mod lifecycle;
mod notify;
mod permissions;
mod system;

#[cfg(target_os = "android")]
mod abi;

pub use accessibility::{
    dump_text, element_path, node_json, perform_action, role_name, snapshot, snapshot_json,
    AccessibilityActionError, AccessibilityActionOutcome, AccessibilityBounds,
    AndroidAccessibilityAction, AndroidAccessibilityNode, DOCUMENT_ACCESSIBILITY_ID,
    SCROLL_STEP_PX,
};
pub use bridge::{
    find_class, find_method, AndroidBridge, BridgeCall, BridgeError, BridgeTransport,
    JniClassContract, JniMethod, JniReturn, RecordingBridgeTransport,
    ANDROID_BRIDGE_HOST_FUNCTION, ANDROID_BRIDGE_SHIM_JS, BRIDGE_CLASSES,
};
pub use chooser::{
    DownloadBridge, DownloadReceipt, DownloadTransport, FileChooserBridge, FileChooserRequest,
    HostIoError, RecordingDownloadTransport, MAX_DELIVERY_BYTES, REQUEST_FILE_CHOOSER,
};
pub use content_process::{
    android_content_launch, android_content_launch_for_url, rgb24_frame, AndroidContentHost,
    ANDROID_CONTENT_RUNTIME, ANDROID_PROFILE,
};
pub use host::{load_result_abi, AndroidPageHost, FrameTarget, RecordingFrameTarget};
pub use ime::{AndroidImeEvent, ImeBridge, ImeOutcome};
pub use input::{
    hit_test, node_from_element_path, AndroidTouchPhase, TouchAdapter, TouchEvent, TouchOutcome,
    TAP_SLOP_PX,
};
pub use lifecycle::{LifecycleController, LifecycleEffects, LifecycleEvent, LifecycleState};
pub use notify::{
    app_key, app_label, channel_id, group_for, house_notice_url, small_icon, AndroidNotification,
    NotificationBridge, NotificationTransport, NotifyError, RecordingNotificationTransport,
    DEFAULT_CHANNEL, GROUP_PREFIX, MAX_BODY_CHARS, MAX_TAG_CHARS, MAX_TITLE_CHARS,
    NOTIFICATION_SHIM_JS, NOTIFY_CANCEL_HOST_FUNCTION, NOTIFY_GRANTED_HOST_FUNCTION,
    NOTIFY_HOST_FUNCTION, SILENT_CHANNEL,
};
pub use permissions::{
    manifest_permissions, permission_label, request_code, AndroidPermissionAsk,
    AndroidPermissionBridge, AndroidPermissionResult, REQUEST_CAMERA, REQUEST_CLIPBOARD,
    REQUEST_LOCATION, REQUEST_MICROPHONE, REQUEST_NOTIFICATIONS,
};
pub use system::{
    key_name, BackController, BackOutcome, DisplayMetrics, Orientation, Rotation, KEYCODE_BACK,
    KEYCODE_DEL, KEYCODE_DPAD_DOWN, KEYCODE_DPAD_LEFT, KEYCODE_DPAD_RIGHT, KEYCODE_DPAD_UP,
    KEYCODE_ENTER, KEYCODE_ESCAPE, KEYCODE_FORWARD_DEL, KEYCODE_MOVE_END, KEYCODE_MOVE_HOME,
    KEYCODE_TAB,
};

use jawn_web::{Event, JsRuntime, NodeId, Page};

/// Deliver `event` to the JS DOM shim without re-running the Rust listener
/// tree, for events a `Dom` method already dispatched itself (`click` after
/// `Dom::click_at`, `input` after an IME edit). Mirrors the field order of
/// `Page::dispatch_event_to_js` (`__jawn_dom_dispatch_js`).
pub(crate) fn dispatch_event_to_js_only(
    page: &mut Page,
    runtime: &mut dyn JsRuntime,
    target: NodeId,
    event: &Event,
) {
    page.forward_dispatched_event_to_js(runtime, target, event);
}

/// Epoch milliseconds for the host loop; the page's `HouseClock` keeps the
/// house offset on top of this source.
pub(crate) fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or(0)
}
