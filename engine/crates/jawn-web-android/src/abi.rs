//! The plain C ABI the Android app's JNI shim loads with `dlopen` (A8).
//!
//! Every `jawn_web_android_*` symbol is exported from `libjawn_web_android.so`
//! (built by `scripts/build_engine.pl --android` with the app's NDK r30). The
//! app's C++ shim resolves them with `dlsym` and owns JNI types and Java
//! strings, the same pattern as `libjawn_ui.so` and `JawnNativeUiJni.cpp`.
//! Calls are made on the Android UI thread, so the one host lives in a
//! thread-local slot.

use std::cell::RefCell;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};

use jawn_ui::{AndroidSurface, FrameBuffer, ANDROID_FORMAT_RGBA_8888};

use crate::{
    AndroidImeEvent, AndroidPageHost, AndroidTouchPhase, BridgeTransport, FrameTarget,
    JniClassContract, LifecycleEvent, TouchEvent,
};

struct SurfaceTarget {
    surface: AndroidSurface,
}

impl FrameTarget for SurfaceTarget {
    fn present(&mut self, frame: &FrameBuffer) -> Result<(), String> {
        self.surface.present(frame)
    }

    fn resize(&mut self, width: u32, height: u32) -> Result<(), String> {
        if self
            .surface
            .resize(width as i32, height as i32, ANDROID_FORMAT_RGBA_8888)
            == 0
        {
            Ok(())
        } else {
            Err("ANativeWindow_setBuffersGeometry failed".to_string())
        }
    }
}

type BridgeCallback = extern "C" fn(
    user: *mut c_void,
    java_class: *const c_char,
    method: *const c_char,
    args: *const c_char,
) -> *mut c_char;
type BridgeFree = extern "C" fn(pointer: *mut c_char);

/// The app's JNI shim implements the bridge with `FindClass`/JNI calls; the
/// arguments arrive joined with the ASCII unit separator (`0x1f`).
struct CallbackTransport {
    callback: usize,
    free: usize,
    user: usize,
}

unsafe impl Send for CallbackTransport {}

impl BridgeTransport for CallbackTransport {
    fn call(
        &mut self,
        contract: &JniClassContract,
        method: &'static str,
        args: &[String],
    ) -> Result<String, String> {
        if self.callback == 0 {
            return Err("JNI bridge callback is not set".to_string());
        }
        let callback: BridgeCallback = unsafe { std::mem::transmute(self.callback) };
        let class = CString::new(contract.java_class).map_err(|error| error.to_string())?;
        let method_name = CString::new(method).map_err(|error| error.to_string())?;
        let joined = args.join("\u{1f}");
        let arguments = CString::new(joined).map_err(|error| error.to_string())?;
        let out = callback(
            self.user as *mut c_void,
            class.as_ptr(),
            method_name.as_ptr(),
            arguments.as_ptr(),
        );
        if out.is_null() {
            return Err("JNI bridge callback returned null".to_string());
        }
        let result = unsafe { CStr::from_ptr(out) }
            .to_string_lossy()
            .into_owned();
        if self.free != 0 {
            let free: BridgeFree = unsafe { std::mem::transmute(self.free) };
            free(out);
        }
        Ok(result)
    }
}

thread_local! {
    static HOST: RefCell<Option<AndroidPageHost>> = RefCell::new(None);
    static LAST_ERROR: RefCell<CString> =
        RefCell::new(CString::new("").expect("empty CString"));
}

fn set_error(message: &str) {
    let text = message.replace('\0', " ");
    LAST_ERROR.with(|cell| {
        if let Ok(value) = CString::new(text) {
            *cell.borrow_mut() = value;
        }
    });
}

fn c_text(pointer: *const c_char) -> String {
    if pointer.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(pointer) }
        .to_string_lossy()
        .into_owned()
}

fn with_host<R>(f: impl FnOnce(&mut AndroidPageHost) -> R) -> Option<R> {
    HOST.with(|cell| cell.borrow_mut().as_mut().map(f))
}

/// Adopt the Java `Surface` and configure an RGBA_8888 buffer. Returns 1 on
/// success, 0 with `jawn_web_android_error()` set on failure.
#[no_mangle]
pub extern "C" fn jawn_web_android_attach(
    env: *mut c_void,
    surface: *mut c_void,
    width: i32,
    height: i32,
) -> i32 {
    if surface.is_null() || width <= 0 || height <= 0 {
        set_error("attach wants a Java Surface and a positive width/height");
        return 0;
    }
    let Some(surface) = AndroidSurface::from_surface(env, surface) else {
        set_error("ANativeWindow_fromSurface failed");
        return 0;
    };
    let mut target: Option<Box<dyn FrameTarget>> = Some(Box::new(SurfaceTarget { surface }));
    HOST.with(|cell| {
        let mut guard = cell.borrow_mut();
        if guard.is_none() {
            match AndroidPageHost::new("", "about:blank", width as u32, height as u32, false) {
                Ok(host) => *guard = Some(host),
                Err(error) => {
                    set_error(&error);
                    return 0;
                }
            }
        }
        let host = guard.as_mut().expect("host was just installed");
        match host.attach(target.take().expect("target present"), width as u32, height as u32) {
            Ok(()) => 1,
            Err(error) => {
                set_error(&error);
                0
            }
        }
    })
}

/// Release the Java Surface and drop the page host.
#[no_mangle]
pub extern "C" fn jawn_web_android_detach() -> i32 {
    HOST.with(|cell| {
        cell.borrow_mut().take();
    });
    1
}

/// Resize the page viewport and the `ANativeWindow` buffer geometry.
#[no_mangle]
pub extern "C" fn jawn_web_android_resize(width: i32, height: i32) -> i32 {
    if width <= 0 || height <= 0 {
        set_error("resize wants a positive width/height");
        return 0;
    }
    with_host(|host| match host.resize(width as u32, height as u32) {
        Ok(()) => 1,
        Err(error) => {
            set_error(&error);
            0
        }
    })
    .unwrap_or_else(|| {
        set_error("no Android page host attached");
        0
    })
}

/// Replace the page with `html` at `origin`; `first_party` selects the
/// Manager policy and installs `jawnos.android`.
#[no_mangle]
pub extern "C" fn jawn_web_android_load_html(
    html: *const c_char,
    origin: *const c_char,
    first_party: i32,
) -> i32 {
    let html = c_text(html);
    let origin = c_text(origin);
    let origin = if origin.is_empty() {
        "about:blank".to_string()
    } else {
        origin
    };
    with_host(|host| {
        let result = host.load_html(&html, &origin, first_party != 0);
        let summary = host.last_error().map(str::to_string);
        let (code, message) = crate::load_result_abi(result, summary.as_deref());
        set_error(&message);
        code
    })
    .unwrap_or_else(|| {
        set_error("no Android page host attached");
        0
    })
}

/// Present one frame when the page changed and is in the foreground:
/// 1 presented, 0 idle/background, -1 error.
#[no_mangle]
pub extern "C" fn jawn_web_android_present() -> i32 {
    with_host(|host| match host.present_if_needed() {
        Ok(true) => 1,
        Ok(false) => 0,
        Err(error) => {
            set_error(&error);
            -1
        }
    })
    .unwrap_or(0)
}

fn ime_bits(outcome: crate::ImeOutcome) -> i32 {
    let mut bits = 0;
    if outcome.changed {
        bits |= 1;
    }
    if outcome.editable {
        bits |= 2;
    }
    if outcome.handled {
        bits |= 4;
    }
    bits
}

fn feed_touch(pointer_id: i32, x: i32, y: i32, action_mask: i32) -> i32 {
    let Some(phase) = AndroidTouchPhase::from_action_mask(action_mask) else {
        set_error("unknown MotionEvent action mask");
        return 0;
    };
    with_host(|host| {
        let outcome = host.touch(TouchEvent {
            pointer_id,
            x,
            y,
            phase,
        });
        let mut bits = 0;
        if outcome.changed {
            bits |= 1;
        }
        if outcome.clicked {
            bits |= 2;
        }
        if outcome.needs_keyboard {
            bits |= 4;
        }
        bits
    })
    .unwrap_or(0)
}

/// Feed one `MotionEvent` sample: `(pointerId, x, y, actionMasked)`; returns
/// bit flags 1 changed, 2 clicked, 4 needs keyboard.
#[no_mangle]
pub extern "C" fn jawn_web_android_touch(
    pointer_id: i32,
    x: i32,
    y: i32,
    action_mask: i32,
) -> i32 {
    feed_touch(pointer_id, x, y, action_mask)
}

fn feed_ime(event: AndroidImeEvent) -> i32 {
    with_host(|host| ime_bits(host.ime(event))).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn jawn_web_android_ime_begin() -> i32 {
    feed_ime(AndroidImeEvent::BeginComposing)
}

#[no_mangle]
pub extern "C" fn jawn_web_android_ime_update(text: *const c_char) -> i32 {
    feed_ime(AndroidImeEvent::UpdateComposing(c_text(text)))
}

#[no_mangle]
pub extern "C" fn jawn_web_android_ime_commit(text: *const c_char) -> i32 {
    feed_ime(AndroidImeEvent::Commit(c_text(text)))
}

#[no_mangle]
pub extern "C" fn jawn_web_android_ime_cancel() -> i32 {
    feed_ime(AndroidImeEvent::CancelComposing)
}

#[no_mangle]
pub extern "C" fn jawn_web_android_ime_delete(before: i32, after: i32) -> i32 {
    feed_ime(AndroidImeEvent::Delete {
        before: before.max(0) as usize,
        after: after.max(0) as usize,
    })
}

#[no_mangle]
pub extern "C" fn jawn_web_android_ime_selection(start: i32, end: i32) -> i32 {
    feed_ime(AndroidImeEvent::SetSelection {
        start: start.max(0) as usize,
        end: end.max(0) as usize,
    })
}

#[no_mangle]
pub extern "C" fn jawn_web_android_ime_key(key: *const c_char) -> i32 {
    feed_ime(AndroidImeEvent::Key(c_text(key)))
}

/// Activity lifecycle codes: 0 pause, 1 resume, 2 stop, 3 destroy, 4
/// background-audio off, 5 background-audio on. Returns bit flags 1 visible,
/// 2 audio running.
#[no_mangle]
pub extern "C" fn jawn_web_android_lifecycle(event: i32) -> i32 {
    let event = match event {
        0 => LifecycleEvent::Pause,
        1 => LifecycleEvent::Resume,
        2 => LifecycleEvent::Stop,
        3 => LifecycleEvent::Destroy,
        4 => LifecycleEvent::SetBackgroundAudio(false),
        5 => LifecycleEvent::SetBackgroundAudio(true),
        _ => {
            set_error("unknown lifecycle code");
            return 0;
        }
    };
    with_host(|host| {
        let effects = host.lifecycle(event);
        let mut bits = 0;
        if effects.visible {
            bits |= 1;
        }
        if effects.audio_running {
            bits |= 2;
        }
        bits
    })
    .unwrap_or(0)
}

/// Install the JNI bridge callback: it receives `(user, javaClass, method,
/// argsJoinedByUnitSeparator)` and returns a malloc'd UTF-8 string freed by
/// `free`. Returns 1 when installed.
#[no_mangle]
pub extern "C" fn jawn_web_android_set_bridge(
    callback: Option<BridgeCallback>,
    free: Option<BridgeFree>,
    user: *mut c_void,
) -> i32 {
    let Some(callback) = callback else {
        set_error("set_bridge wants a callback");
        return 0;
    };
    let transport = CallbackTransport {
        callback: callback as usize,
        free: free.map(|function| function as usize).unwrap_or(0),
        user: user as usize,
    };
    with_host(|host| {
        host.set_bridge_transport(transport);
        1
    })
    .unwrap_or_else(|| {
        set_error("no Android page host attached");
        0
    })
}

/// The last host error; the pointer stays valid until the next call on this
/// thread (copy it before returning to Java).
#[no_mangle]
pub extern "C" fn jawn_web_android_error() -> *const c_char {
    LAST_ERROR.with(|cell| cell.borrow().as_ptr())
}

// --- A8 parity surface ----------------------------------------------------

type NotifyCallback = extern "C" fn(
    user: *mut c_void,
    title: *const c_char,
    body: *const c_char,
    app: *const c_char,
    tag: *const c_char,
    flags: i32,
    url: *const c_char,
) -> i32;

struct CallbackNotifyTransport {
    callback: usize,
    user: usize,
}

unsafe impl Send for CallbackNotifyTransport {}

impl crate::NotificationTransport for CallbackNotifyTransport {
    fn post(&mut self, notification: &crate::AndroidNotification) -> Result<(), String> {
        if self.callback == 0 {
            return Err("notification callback is not set".to_string());
        }
        let callback: NotifyCallback = unsafe { std::mem::transmute(self.callback) };
        let title = CString::new(notification.title.clone()).map_err(|e| e.to_string())?;
        let body = CString::new(notification.body.clone()).map_err(|e| e.to_string())?;
        let app = CString::new(notification.app.clone()).map_err(|e| e.to_string())?;
        let tag = CString::new(notification.tag.clone()).map_err(|e| e.to_string())?;
        let url = CString::new(notification.url.clone()).map_err(|e| e.to_string())?;
        let mut flags = 0;
        if notification.silent {
            flags |= 1;
        }
        if notification.ongoing {
            flags |= 2;
        }
        let rc = callback(
            self.user as *mut c_void,
            title.as_ptr(),
            body.as_ptr(),
            app.as_ptr(),
            tag.as_ptr(),
            flags,
            url.as_ptr(),
        );
        if rc == 0 {
            Ok(())
        } else {
            Err("the app notification callback failed".to_string())
        }
    }

    fn cancel(&mut self, _tag: &str) -> Result<(), String> {
        Ok(())
    }
}

/// Install the app's notification callback (the Java shim posts through
/// `DeviceService.notification.post`/`JawnNotifyReceiver`). Returns 1 when
/// installed.
#[no_mangle]
pub extern "C" fn jawn_web_android_set_notify(
    callback: Option<NotifyCallback>,
    user: *mut c_void,
) -> i32 {
    let Some(callback) = callback else {
        set_error("set_notify wants a callback");
        return 0;
    };
    with_host(|host| {
        host.set_notification_transport(CallbackNotifyTransport {
            callback: callback as usize,
            user: user as usize,
        });
        1
    })
    .unwrap_or_else(|| {
        set_error("no Android page host attached");
        0
    })
}

/// Ask the engine permission broker for `permission` (`camera`, `microphone`,
/// `notifications`, `location`, ...). Returns 0 allow, 1 deny, 2 prompt (the
/// shell then reads `jawn_web_android_permission_ask` for the request code).
#[no_mangle]
pub extern "C" fn jawn_web_android_permission_request(
    permission: *const c_char,
    user_gesture: i32,
) -> i32 {
    let Some(parsed) = jawn_web::Permission::parse(&c_text(permission)) else {
        set_error("unknown permission name");
        return 1;
    };
    with_host(|host| {
        let (decision, _ask) = host.request_permission(parsed, user_gesture != 0);
        match decision {
            jawn_web::PermissionDecision::Allow => 0,
            jawn_web::PermissionDecision::Deny => 1,
            jawn_web::PermissionDecision::Prompt => 2,
        }
    })
    .unwrap_or(1)
}

/// The platform request code for the newest pending ask on `permission`, or 0
/// when no platform grant is needed. The shell calls
/// `requestPermissions` with the ask's manifest permissions under this code.
#[no_mangle]
pub extern "C" fn jawn_web_android_permission_ask(permission: *const c_char) -> i32 {
    let Some(parsed) = jawn_web::Permission::parse(&c_text(permission)) else {
        return 0;
    };
    with_host(|host| {
        host.permission_prompts()
            .into_iter()
            .find(|ask| ask.permission == parsed)
            .map(|ask| if ask.needs_platform_ask() {
                ask.request_code.unwrap_or(0)
            } else {
                0
            })
            .unwrap_or(0)
    })
    .unwrap_or(0)
}

/// Apply `onRequestPermissionsResult`: `granted` is 1 when every manifest
/// permission in the group came back granted. Returns 1 when an engine prompt
/// was answered.
#[no_mangle]
pub extern "C" fn jawn_web_android_permission_result(
    request_code: i32,
    granted: i32,
) -> i32 {
    with_host(|host| {
        match host.on_permission_result(request_code, &[granted != 0]) {
            Ok(Some(_)) => 1,
            Ok(None) => 0,
            Err(_) => 0,
        }
    })
    .unwrap_or(0)
}

/// Open the file chooser for the DOM node with id `element_id` (the id the
/// DOM shim exposes). Returns 1 with `jawn_web_android_file_chooser_open()`
/// true, 0 on refusal.
#[no_mangle]
pub extern "C" fn jawn_web_android_file_chooser_open(element_id: i32) -> i32 {
    with_host(|host| {
        if host.open_file_chooser(element_id as jawn_web::NodeId).is_ok() {
            1
        } else {
            0
        }
    })
    .unwrap_or(0)
}

/// Feed the file picker's result: `names` joined with the unit separator.
/// Returns 1 when the control changed.
#[no_mangle]
pub extern "C" fn jawn_web_android_file_chooser_result(names: *const c_char) -> i32 {
    let joined = c_text(names);
    let picks: Vec<&str> = if joined.is_empty() {
        Vec::new()
    } else {
        joined.split('\u{1f}').collect()
    };
    with_host(|host| match host.file_chooser_result(&picks) {
        Ok(true) => 1,
        Ok(false) => 0,
        Err(_) => -1,
    })
    .unwrap_or(-1)
}

/// The accessibility snapshot as JSON, in a thread-local buffer that stays
/// valid until the next snapshot call on this thread.
#[no_mangle]
pub extern "C" fn jawn_web_android_accessibility_json() -> *const c_char {
    thread_local! {
        static A11Y: RefCell<CString> = RefCell::new(CString::new("").expect("empty"));
    }
    let json = with_host(|host| {
        let nodes = host.accessibility_snapshot();
        // Rich provider contract: className, value, description, children,
        // level and scrollable for the Kotlin AccessibilityNodeProvider.
        let rich = crate::accessibility::snapshot_json(&nodes);
        if !rich.is_empty() {
            return rich;
        }
        let mut out = String::from("[");
        for (index, node) in nodes.iter().enumerate() {
            if index > 0 {
                out.push(',');
            }
            out.push_str(&format!(
                "{{\"id\":{},\"parent\":{},\"role\":\"{}\",\"name\":\"{}\",\"left\":{},\"top\":{},\"right\":{},\"bottom\":{},\"focusable\":{},\"focused\":{},\"disabled\":{},\"clickable\":{},\"editable\":{},\"visible\":{},\"checkable\":{},\"checked\":{}}}",
                node.id,
                node.parent,
                node.role.replace('"', ""),
                node.name.replace('"', "\\\""),
                node.bounds.left,
                node.bounds.top,
                node.bounds.right,
                node.bounds.bottom,
                node.focusable,
                node.focused,
                node.disabled,
                node.clickable,
                node.editable,
                node.visible,
                node.checkable,
                node.checked
            ));
        }
        out.push(']');
        out
    })
    .unwrap_or_else(|| "[]".to_string());
    A11Y.with(|cell| {
        *cell.borrow_mut() = CString::new(json).unwrap_or_else(|_| CString::new("[]").expect("empty"));
        cell.borrow().as_ptr()
    })
}

/// Perform one Android accessibility action (`AccessibilityNodeInfo.ACTION_*`).
/// Returns 1 when handled, 0 when refused.
#[no_mangle]
pub extern "C" fn jawn_web_android_accessibility_action(
    accessibility_id: i32,
    action: i32,
    text: *const c_char,
) -> i32 {
    let wanted = c_text(text);
    let text = if wanted.is_empty() {
        None
    } else {
        Some(wanted.as_str())
    };
    with_host(|host| match host.accessibility_action(accessibility_id, action, text, None) {
        Ok(outcome) if outcome.handled => 1,
        _ => 0,
    })
    .unwrap_or(0)
}

/// Apply one hardware Back press: 0 exit, 1 hid the keyboard, 2 the page
/// consumed it, 3 history went back.
#[no_mangle]
pub extern "C" fn jawn_web_android_back(keyboard_shown: i32) -> i32 {
    with_host(|host| match host.back(keyboard_shown != 0) {
        crate::BackOutcome::Exit => 0,
        crate::BackOutcome::HiddenKeyboard => 1,
        crate::BackOutcome::PageConsumed => 2,
        crate::BackOutcome::HistoryBack { .. } => 3,
    })
    .unwrap_or(0)
}

/// Adopt the Android display facts (`DisplayMetrics` + window insets); the
/// page viewport follows density and the host repaints.
#[no_mangle]
pub extern "C" fn jawn_web_android_set_display(
    width_px: i32,
    height_px: i32,
    density_e4: i32,
    rotation: i32,
    inset_top: i32,
    inset_right: i32,
    inset_bottom: i32,
    inset_left: i32,
) -> i32 {
    if width_px <= 0 || height_px <= 0 || density_e4 <= 0 {
        set_error("set_display wants a positive width, height and density");
        return 0;
    }
    let metrics = crate::DisplayMetrics::new(
        width_px,
        height_px,
        density_e4 as f32 / 10000.0,
    )
    .with_rotation(crate::Rotation::from_surface_rotation(rotation))
    .with_insets(inset_top, inset_right, inset_bottom, inset_left);
    with_host(|host| {
        host.set_display_metrics(metrics);
        1
    })
    .unwrap_or_else(|| {
        set_error("no Android page host attached");
        0
    })
}
