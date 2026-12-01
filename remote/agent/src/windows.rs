//! SendInput mapping. Compiled only on Windows.
//!
//! `inject::SessionInput` decides *what* to press; this module only turns each
//! action into the `INPUT` records Windows expects and sends them in order.
//! Keys go by scancode so the physical key matches the controller's; text goes
//! by UTF-16 so the target layout and accents are honoured.

use std::mem::size_of;

use windows::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBD_EVENT_FLAGS, KEYBDINPUT,
    KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE, KEYEVENTF_UNICODE,
    MOUSE_EVENT_FLAGS, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN,
    MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MOVE,
    MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_WHEEL, MOUSEINPUT, SendInput,
    VIRTUAL_KEY,
};
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};

use crate::inject::{Action, SessionInput};
use crate::keys::KeyCode;
use crate::protocol::{Button, InputEvent};

const WHEEL_DELTA: f64 = 120.0;

pub struct Injector {
    session: SessionInput,
}

impl Injector {
    pub fn new() -> Self {
        Self {
            session: SessionInput::new(),
        }
    }

    pub fn apply(&mut self, event: &InputEvent) {
        let actions = self.session.apply(event);
        send_actions(&actions);
    }

    /// Local stop: lift exactly what this session holds.
    pub fn release(&mut self) {
        let actions = self.session.release_all();
        send_actions(&actions);
    }
}

impl Default for Injector {
    fn default() -> Self {
        Self::new()
    }
}

impl crate::inject::InputSink for Injector {
    fn apply(&mut self, event: &InputEvent) {
        Injector::apply(self, event);
    }

    fn release(&mut self) {
        Injector::release(self);
    }
}

/// The contract reports physical pixels. Without this call GetSystemMetrics
/// answers in the scaled coordinate space and a 150% display would make the
/// viewer's fractions disagree with the pointer mapping.
pub fn make_dpi_aware() {
    // SAFETY: this is a process-startup call; failure only means an older
    // Windows, where metrics stay virtualized.
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

pub fn screen_size() -> (u32, u32) {
    // SAFETY: GetSystemMetrics is a pure query.
    let (w, h) = unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
    let w = if w > 0 { w as u32 } else { 1920 };
    let h = if h > 0 { h as u32 } else { 1080 };
    (w, h)
}

fn send_actions(actions: &[Action]) {
    let mut batch: Vec<INPUT> = Vec::new();
    for action in actions {
        append_action(action, &mut batch);
        // A text run can be thousands of records; SendInput is happiest with
        // a modest array, and splitting does not reorder anything.
        if batch.len() >= 64 {
            flush(&mut batch);
        }
    }
    flush(&mut batch);
}

fn flush(batch: &mut Vec<INPUT>) {
    if batch.is_empty() {
        return;
    }
    // SAFETY: the slice is a valid array of INPUTs and cbSize is INPUT's size.
    unsafe {
        let _ = SendInput(batch.as_slice(), size_of::<INPUT>() as i32);
    }
    batch.clear();
}

fn append_action(action: &Action, out: &mut Vec<INPUT>) {
    match action {
        Action::MoveAbs { x, y } => {
            let x = (x.clamp(0.0, 1.0) * 65535.0).round() as i32;
            let y = (y.clamp(0.0, 1.0) * 65535.0).round() as i32;
            out.push(mouse(x, y, 0, MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE));
        }
        Action::MoveRel { dx, dy } => {
            out.push(mouse(
                finite_round(*dx),
                finite_round(*dy),
                0,
                MOUSEEVENTF_MOVE,
            ));
        }
        Action::Button { b, down } => {
            let flags = match (b, down) {
                (Button::Left, true) => MOUSEEVENTF_LEFTDOWN,
                (Button::Left, false) => MOUSEEVENTF_LEFTUP,
                (Button::Middle, true) => MOUSEEVENTF_MIDDLEDOWN,
                (Button::Middle, false) => MOUSEEVENTF_MIDDLEUP,
                (Button::Right, true) => MOUSEEVENTF_RIGHTDOWN,
                (Button::Right, false) => MOUSEEVENTF_RIGHTUP,
            };
            out.push(mouse(0, 0, 0, flags));
        }
        Action::Wheel { dy, dx } => {
            // Contract: positive dy is down, positive dx is right. Windows'
            // WHEEL is positive away from the user, HWHEEL positive right.
            if *dy != 0.0 {
                let data = wheel_units(-*dy);
                out.push(mouse(0, 0, data, MOUSEEVENTF_WHEEL));
            }
            if *dx != 0.0 {
                let data = wheel_units(*dx);
                out.push(mouse(0, 0, data, MOUSEEVENTF_HWHEEL));
            }
        }
        Action::KeyDown(key) => out.push(keyboard(*key, false)),
        Action::KeyUp(key) => out.push(keyboard(*key, true)),
        Action::Text(text) => {
            for unit in text.encode_utf16() {
                out.push(unicode(unit, false));
                out.push(unicode(unit, true));
            }
        }
    }
}

fn keyboard(key: KeyCode, up: bool) -> INPUT {
    let mut flags = KEYBD_EVENT_FLAGS(0);
    if up {
        flags |= KEYEVENTF_KEYUP;
    }
    // With KEYEVENTF_SCANCODE, wVk must be 0: the scancode is the key.
    let (vk, scan) = if key.scancode {
        flags |= KEYEVENTF_SCANCODE;
        if key.extended {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        (VIRTUAL_KEY(0), key.scan)
    } else {
        (VIRTUAL_KEY(key.vk), 0)
    };

    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: scan,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn unicode(unit: u16, up: bool) -> INPUT {
    let mut flags = KEYEVENTF_UNICODE;
    if up {
        flags |= KEYEVENTF_KEYUP;
    }
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(0),
                wScan: unit,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn mouse(dx: i32, dy: i32, data: u32, flags: MOUSE_EVENT_FLAGS) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: data,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn finite_round(value: f64) -> i32 {
    if value.is_finite() {
        value.round() as i32
    } else {
        0
    }
}

fn wheel_units(direction: f64) -> u32 {
    let units = (direction * WHEEL_DELTA)
        .round()
        .clamp(i32::MIN as f64, i32::MAX as f64) as i32;
    units as u32
}
