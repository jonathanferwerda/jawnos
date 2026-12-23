//! The C ABI the Android app's JNI shim loads with `dlopen`.
//!
//! The app's `JawnNativeUiJni.cpp` resolves these symbols in `libjawn_ui.so`,
//! the same shim pattern as the audio engine: the Rust ABI stays plain `extern
//! "C"`, and the app side owns JNI types and Java strings. All calls go through
//! one mutex because the Android host is one `ANativeWindow` and its scene.

use std::ffi::CStr;
use std::os::raw::{c_char, c_void};
use std::sync::Mutex;

use crate::android::AndroidHost;
use crate::clock::{system_now_ms, ClockScreen};
use crate::input::{InputEvent, PointerButton};
use crate::protocol::UiState;

struct App {
    host: AndroidHost,
    screen: Option<ClockScreen>,
    offset_ms: i64,
    last_ui: Option<UiState>,
    last_size: (i32, i32),
}

static APP: Mutex<Option<App>> = Mutex::new(None);

fn apply(app: &mut App) -> bool {
    let size = (
        app.host.host().width() as i32,
        app.host.host().height() as i32,
    );
    let Some(screen) = app.screen.as_ref() else {
        return false;
    };
    let ui = screen.to_state(size.0, size.1);
    if app.last_size != size || app.last_ui.as_ref() != Some(&ui) {
        app.host.host_mut().set_state(&ui);
        app.last_ui = Some(ui);
        app.last_size = size;
        true
    } else {
        false
    }
}

/// Adopt the Java Surface for one Activity and configure its RGBA buffer.
#[no_mangle]
pub extern "C" fn jawn_ui_android_attach(
    env: *mut c_void,
    surface: *mut c_void,
    width: i32,
    height: i32,
) -> i32 {
    if width <= 0 || height <= 0 || surface.is_null() {
        return 0;
    }
    let Some(host) = AndroidHost::from_surface(env, surface, width as u32, height as u32) else {
        eprintln!("jawn_ui_android_attach: ANativeWindow was unavailable");
        return 0;
    };
    *APP.lock().unwrap() = Some(App {
        host,
        screen: None,
        offset_ms: 0,
        last_ui: None,
        last_size: (0, 0),
    });
    1
}

#[no_mangle]
pub extern "C" fn jawn_ui_android_detach() -> i32 {
    *APP.lock().unwrap() = None;
    1
}

#[no_mangle]
pub extern "C" fn jawn_ui_android_resize(width: i32, height: i32) -> i32 {
    if width <= 0 || height <= 0 {
        return 0;
    }
    let mut guard = APP.lock().unwrap();
    let Some(app) = guard.as_mut() else {
        return 0;
    };
    app.host.resize(width as u32, height as u32);
    app.last_size = (0, 0);
    let _ = apply(app);
    1
}

/// Parse one `/manager/clock/state` JSON line and apply it to the scene.
#[no_mangle]
pub extern "C" fn jawn_ui_android_set_state(json: *const c_char) -> i32 {
    if json.is_null() {
        return 0;
    }
    let text = unsafe { CStr::from_ptr(json) }.to_str().unwrap_or("");
    let mut screen = match ClockScreen::from_state_line(text) {
        Ok(screen) => screen,
        Err(error) => {
            eprintln!("jawn_ui_android_set_state: {error}");
            return 0;
        }
    };
    let mut guard = APP.lock().unwrap();
    let Some(app) = guard.as_mut() else {
        return 0;
    };
    app.offset_ms = screen.now_ms - system_now_ms();
    screen.set_now(system_now_ms() + app.offset_ms);
    app.screen = Some(screen);
    apply(app);
    1
}

/// Advance the displayed clock; returns 1 when the rendered state changed.
#[no_mangle]
pub extern "C" fn jawn_ui_android_tick() -> i32 {
    let mut guard = APP.lock().unwrap();
    let Some(app) = guard.as_mut() else {
        return 0;
    };
    let Some(screen) = app.screen.as_mut() else {
        return 0;
    };
    screen.set_now(system_now_ms() + app.offset_ms);
    if apply(app) {
        1
    } else {
        0
    }
}

/// Present one frame when the scene changed: 1 presented, 0 idle, -1 error.
#[no_mangle]
pub extern "C" fn jawn_ui_android_present() -> i32 {
    let mut guard = APP.lock().unwrap();
    let Some(app) = guard.as_mut() else {
        return 0;
    };
    match app.host.present_if_needed() {
        Ok(true) => 1,
        Ok(false) => 0,
        Err(error) => {
            eprintln!("jawn_ui_android_present: {error}");
            -1
        }
    }
}

/// Feed one touch/mouse phase (0 move, 1 down, 2 up). Returns 1 for a
/// `clock.refresh` action, 2 for another action, 0 for none.
#[no_mangle]
pub extern "C" fn jawn_ui_android_pointer(x: i32, y: i32, phase: i32) -> i32 {
    let mut guard = APP.lock().unwrap();
    let Some(app) = guard.as_mut() else {
        return 0;
    };
    let event = match phase {
        0 => InputEvent::pointer_move(x, y),
        1 => InputEvent::pointer_button(x, y, PointerButton::Left, true),
        2 => InputEvent::pointer_button(x, y, PointerButton::Left, false),
        _ => return 0,
    };
    app.host.input(event);
    match app.host.take_action() {
        Some(action) if action.value.as_deref() == Some("clock.refresh") => 1,
        Some(_) => 2,
        None => 0,
    }
}
