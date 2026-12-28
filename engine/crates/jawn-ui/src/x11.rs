//! Optional X11 window adapter for the desktop host (no Wayland session).
//!
//! The engine's primary window path is the Wayland toplevel in `wayland.rs`.
//! A machine whose session is X11 (the laptop's XFCE today) still needs the
//! own engine to open a window, so this module implements the small surface
//! `jawn_web` needs with plain Xlib calls: one simple top-level window, a
//! ZPixmap frame writtten with `XPutImage`, and pointer/keyboard events
//! translated into the same `InputEvent`s the Wayland adapter emits. It is
//! behind the `x11` feature and links only libX11.

use std::ffi::CString;
use std::os::raw::{c_char, c_int, c_long, c_uint, c_ulong, c_void};
use std::ptr;
use std::time::Duration;

use crate::input::{InputEvent, Key, Modifiers, PointerButton};
use crate::pixel::FrameBuffer;

type Display = c_void;
type Window = c_ulong;
type Atom = c_ulong;
type Visual = c_void;
type GContext = *mut c_void;
type XImage = c_void;

const KEY_PRESS: c_int = 2;
const KEY_RELEASE: c_int = 3;
const BUTTON_PRESS: c_int = 4;
const BUTTON_RELEASE: c_int = 5;
const MOTION_NOTIFY: c_int = 6;
const EXPOSE: c_int = 12;
const DESTROY_NOTIFY: c_int = 17;
const MAP_NOTIFY: c_int = 19;
const CONFIGURE_NOTIFY: c_int = 22;
const CLIENT_MESSAGE: c_int = 33;

const KEY_PRESS_MASK: c_long = 1 << 0;
const KEY_RELEASE_MASK: c_long = 1 << 1;
const BUTTON_PRESS_MASK: c_long = 1 << 2;
const BUTTON_RELEASE_MASK: c_long = 1 << 3;
const POINTER_MOTION_MASK: c_long = 1 << 6;
const EXPOSURE_MASK: c_long = 1 << 15;
const STRUCTURE_NOTIFY_MASK: c_long = 1 << 17;
const FOCUS_CHANGE_MASK: c_long = 1 << 21;

const ZPIXMAP: c_int = 2;

// X11 event structs. XEvent is a union of these; we hold the union as 24
// longs (Xlib's XEvent storage) and cast it to the concrete event shape after
// reading the type word. Only the fields the adapter reads are named.
#[repr(C)]
struct XEvent {
    _pad: [c_long; 24],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct XKeyEvent {
    type_: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: *mut Display,
    window: Window,
    root: Window,
    subwindow: Window,
    time: c_ulong,
    x: c_int,
    y: c_int,
    x_root: c_int,
    y_root: c_int,
    state: c_uint,
    keycode: c_uint,
    same_screen: c_int,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct XButtonEvent {
    type_: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: *mut Display,
    window: Window,
    root: Window,
    subwindow: Window,
    time: c_ulong,
    x: c_int,
    y: c_int,
    x_root: c_int,
    y_root: c_int,
    state: c_uint,
    button: c_uint,
    same_screen: c_int,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct XMotionEvent {
    type_: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: *mut Display,
    window: Window,
    root: Window,
    subwindow: Window,
    time: c_ulong,
    x: c_int,
    y: c_int,
    x_root: c_int,
    y_root: c_int,
    state: c_uint,
    is_hint: c_char,
    same_screen: c_int,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct XConfigureEvent {
    type_: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: *mut Display,
    event: Window,
    window: Window,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    border_width: c_int,
    above: Window,
    override_redirect: c_int,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct XClientMessageData {
    l: [c_long; 5],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct XClientMessageEvent {
    type_: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: *mut Display,
    window: Window,
    message_type: Atom,
    format: c_int,
    data: XClientMessageData,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct XExposeEvent {
    type_: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: *mut Display,
    window: Window,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    count: c_int,
}

#[repr(C)]
struct XClassHint {
    res_name: *mut c_char,
    res_class: *mut c_char,
}

#[repr(C)]
struct XWindowAttributes {
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    border_width: c_int,
    depth: c_int,
    visual: *mut Visual,
    root: Window,
    class: c_int,
    bit_gravity: c_int,
    win_gravity: c_int,
    backing_store: c_int,
    backing_planes: c_ulong,
    backing_pixel: c_ulong,
    save_under: c_int,
    colormap: c_ulong,
    map_installed: c_int,
    map_state: c_int,
    all_event_masks: c_long,
    your_event_mask: c_long,
    do_not_propagate_mask: c_long,
    override_redirect: c_int,
    screen: *mut c_void,
}

#[repr(C)]
struct PollFd {
    fd: c_int,
    events: i16,
    revents: i16,
}

const POLLIN: i16 = 0x0001;

#[link(name = "X11")]
extern "C" {
    fn XOpenDisplay(name: *const c_char) -> *mut Display;
    fn XCloseDisplay(display: *mut Display) -> c_int;
    fn XDefaultScreen(display: *mut Display) -> c_int;
    fn XRootWindow(display: *mut Display, screen: c_int) -> Window;
    fn XCreateSimpleWindow(
        display: *mut Display,
        parent: Window,
        x: c_int,
        y: c_int,
        width: c_uint,
        height: c_uint,
        border_width: c_uint,
        border: c_ulong,
        background: c_ulong,
    ) -> Window;
    fn XDestroyWindow(display: *mut Display, window: Window) -> c_int;
    fn XMapWindow(display: *mut Display, window: Window) -> c_int;
    fn XSelectInput(display: *mut Display, window: Window, mask: c_long) -> c_int;
    fn XNextEvent(display: *mut Display, event: *mut XEvent) -> c_int;
    fn XPending(display: *mut Display) -> c_int;
    fn XLookupString(
        event: *mut XKeyEvent,
        buffer: *mut c_char,
        bytes: c_int,
        keysym: *mut c_ulong,
        status: *mut c_void,
    ) -> c_int;
    fn XLookupKeysym(event: *mut XKeyEvent, index: c_int) -> c_ulong;
    fn XCreateGC(
        display: *mut Display,
        drawable: Window,
        value_mask: c_ulong,
        values: *mut c_void,
    ) -> GContext;
    fn XFreeGC(display: *mut Display, gc: GContext) -> c_int;
    fn XCreateImage(
        display: *mut Display,
        visual: *mut Visual,
        depth: c_uint,
        format: c_int,
        offset: c_int,
        data: *mut c_char,
        width: c_uint,
        height: c_uint,
        bitmap_pad: c_int,
        bytes_per_line: c_int,
    ) -> *mut XImage;
    fn XPutImage(
        display: *mut Display,
        drawable: Window,
        gc: GContext,
        image: *mut XImage,
        src_x: c_int,
        src_y: c_int,
        dest_x: c_int,
        dest_y: c_int,
        width: c_uint,
        height: c_uint,
    ) -> c_int;
    fn XFlush(display: *mut Display) -> c_int;
    fn XInternAtom(display: *mut Display, name: *const c_char, only_if_exists: c_int) -> Atom;
    fn XSetWMProtocols(
        display: *mut Display,
        window: Window,
        protocols: *mut Atom,
        count: c_int,
    ) -> c_int;
    fn XSetClassHint(display: *mut Display, window: Window, hint: *mut XClassHint) -> c_int;
    fn XStoreName(display: *mut Display, window: Window, name: *const c_char) -> c_int;
    fn XGetWindowAttributes(
        display: *mut Display,
        window: Window,
        attrs: *mut XWindowAttributes,
    ) -> c_int;
    fn XConnectionNumber(display: *mut Display) -> c_int;
    fn XFree(data: *mut c_void) -> c_int;
}

extern "C" {
    fn poll(fds: *mut PollFd, nfds: c_ulong, timeout: c_int) -> c_int;
}

/// One X11 toplevel owned by the engine. Mirrors the Wayland surface methods
/// the host loop calls.
pub struct X11Window {
    display: *mut Display,
    window: Window,
    gc: GContext,
    image: *mut XImage,
    pixels: Vec<u8>,
    visual: *mut Visual,
    depth: c_int,
    wm_delete: Atom,
    width: u32,
    height: u32,
    running: bool,
    size_changed: bool,
    input_events: Vec<InputEvent>,
}

impl X11Window {
    pub fn open(title: &str, width: u32, height: u32) -> Result<X11Window, String> {
        X11Window::open_with_app_id(title, "jawnos-desktop", width, height)
    }

    pub fn open_with_app_id(
        title: &str,
        app_id: &str,
        width: u32,
        height: u32,
    ) -> Result<X11Window, String> {
        if width == 0 || height == 0 {
            return Err("window dimensions must be non-zero".into());
        }
        let display = unsafe { XOpenDisplay(ptr::null()) };
        if display.is_null() {
            return Err("cannot open an X11 display (is DISPLAY set?)".into());
        }
        let screen = unsafe { XDefaultScreen(display) };
        let root = unsafe { XRootWindow(display, screen) };
        let window = unsafe {
            XCreateSimpleWindow(display, root, 0, 0, width, height, 0, 0, 0)
        };
        if window == 0 {
            unsafe { XCloseDisplay(display) };
            return Err("X11 could not create a window".into());
        }
        if let Ok(name) = CString::new(title) {
            unsafe { XStoreName(display, window, name.as_ptr()) };
        }
        // Let the window manager and taskbar associate the window with the
        // JawnOS desktop entry (and a bound content view's app identity).
        if let (Ok(res_name), Ok(res_class)) = (
            CString::new("jawnos-desktop"),
            CString::new(if app_id.is_empty() { "JawnOS" } else { app_id }),
        ) {
            let mut hint = XClassHint {
                res_name: res_name.as_ptr() as *mut c_char,
                res_class: res_class.as_ptr() as *mut c_char,
            };
            unsafe { XSetClassHint(display, window, &mut hint) };
        }
        let mask = KEY_PRESS_MASK
            | KEY_RELEASE_MASK
            | BUTTON_PRESS_MASK
            | BUTTON_RELEASE_MASK
            | POINTER_MOTION_MASK
            | EXPOSURE_MASK
            | STRUCTURE_NOTIFY_MASK
            | FOCUS_CHANGE_MASK;
        unsafe {
            XSelectInput(display, window, mask);
        }
        let wm_delete = unsafe {
            let name = CString::new("WM_DELETE_WINDOW").unwrap();
            XInternAtom(display, name.as_ptr(), 0)
        };
        if wm_delete != 0 {
            let mut protocols = [wm_delete];
            unsafe { XSetWMProtocols(display, window, protocols.as_mut_ptr(), 1) };
        }
        let mut attrs: XWindowAttributes = unsafe { std::mem::zeroed() };
        let got = unsafe { XGetWindowAttributes(display, window, &mut attrs) };
        if got == 0 || attrs.visual.is_null() {
            unsafe {
                XDestroyWindow(display, window);
                XCloseDisplay(display);
            }
            return Err("X11 could not read the window visual".into());
        }
        let gc = unsafe { XCreateGC(display, window, 0, ptr::null_mut()) };
        if gc.is_null() {
            unsafe {
                XDestroyWindow(display, window);
                XCloseDisplay(display);
            }
            return Err("X11 could not create a graphics context".into());
        }
        unsafe {
            XMapWindow(display, window);
            XFlush(display);
        }
        Ok(X11Window {
            display,
            window,
            gc,
            image: ptr::null_mut(),
            pixels: Vec::new(),
            visual: attrs.visual,
            depth: attrs.depth,
            wm_delete,
            width,
            height,
            running: true,
            size_changed: true,
            input_events: Vec::new(),
        })
    }

    pub fn set_title(&mut self, title: &str) -> Result<(), String> {
        if let Ok(name) = CString::new(title) {
            unsafe {
                XStoreName(self.display, self.window, name.as_ptr());
                XFlush(self.display);
            }
        }
        Ok(())
    }

    pub fn set_app_id(&mut self, app_id: &str) -> Result<(), String> {
        if let (Ok(res_name), Ok(res_class)) = (
            CString::new("jawnos-desktop"),
            CString::new(if app_id.is_empty() { "JawnOS" } else { app_id }),
        ) {
            let mut hint = XClassHint {
                res_name: res_name.as_ptr() as *mut c_char,
                res_class: res_class.as_ptr() as *mut c_char,
            };
            unsafe {
                XSetClassHint(self.display, self.window, &mut hint);
                XFlush(self.display);
            }
        }
        Ok(())
    }

    pub fn present(&mut self, frame: &FrameBuffer) -> Result<(), String> {
        if frame.width() != self.width || frame.height() != self.height {
            return Err(format!(
                "frame {}x{} does not match window {}x{}",
                frame.width(),
                frame.height(),
                self.width,
                self.height
            ));
        }
        if !self.running {
            return Ok(());
        }
        let width = self.width;
        let height = self.height;
        let bytes = (width as usize) * (height as usize) * 4;
        if self.pixels.len() != bytes {
            self.pixels.resize(bytes, 0);
        }
        for y in 0..height as i32 {
            for x in 0..width as i32 {
                let colour = frame.pixel(x, y);
                let index = (y as usize * width as usize + x as usize) * 4;
                // X11 TrueColor ZPixmap on a little-endian display is BGRX.
                self.pixels[index] = colour.b;
                self.pixels[index + 1] = colour.g;
                self.pixels[index + 2] = colour.r;
                self.pixels[index + 3] = 0;
            }
        }
        if self.image.is_null() {
            let image = unsafe {
                XCreateImage(
                    self.display,
                    self.visual,
                    self.depth as c_uint,
                    ZPIXMAP,
                    0,
                    self.pixels.as_mut_ptr() as *mut c_char,
                    width,
                    height,
                    32,
                    (width * 4) as c_int,
                )
            };
            if image.is_null() {
                return Err("X11 could not create the frame image".into());
            }
            self.image = image;
        }
        unsafe {
            XPutImage(
                self.display,
                self.window,
                self.gc,
                self.image,
                0,
                0,
                0,
                0,
                width,
                height,
            );
            XFlush(self.display);
        }
        Ok(())
    }

    pub fn is_running(&self) -> bool {
        self.running
    }

    pub fn is_configured(&self) -> bool {
        true
    }

    pub fn is_in_flight(&self) -> bool {
        false
    }

    pub fn take_resize(&mut self) -> Option<(u32, u32)> {
        if !self.size_changed {
            return None;
        }
        self.size_changed = false;
        Some((self.width, self.height))
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn take_input(&mut self) -> Vec<InputEvent> {
        self.input_events.drain(..).collect()
    }

    pub fn set_ime_active(&mut self, _active: bool) -> Result<(), String> {
        Ok(())
    }

    /// Wait up to `timeout` for X11 events and translate them.
    pub fn poll(&mut self, timeout: Option<Duration>) -> Result<usize, String> {
        let mut processed = self.dispatch_pending()?;
        if processed > 0 {
            return Ok(processed);
        }
        if timeout == Some(Duration::ZERO) {
            return Ok(0);
        }
        let timeout_ms = match timeout {
            None => -1,
            Some(duration) => duration.as_millis().min(i32::MAX as u128) as c_int,
        };
        let fd = unsafe { XConnectionNumber(self.display) };
        let mut pfd = PollFd {
            fd,
            events: POLLIN,
            revents: 0,
        };
        let rc = loop {
            let rc = unsafe { poll(&mut pfd, 1, timeout_ms) };
            if rc < 0
                && std::io::Error::last_os_error().kind()
                    == std::io::ErrorKind::Interrupted
            {
                continue;
            }
            break rc;
        };
        if rc < 0 {
            return Err(format!("poll failed: {}", std::io::Error::last_os_error()));
        }
        if rc > 0 {
            processed = self.dispatch_pending()?;
        }
        Ok(processed)
    }

    fn dispatch_pending(&mut self) -> Result<usize, String> {
        let mut count = 0usize;
        while unsafe { XPending(self.display) } > 0 {
            let mut event: XEvent = unsafe { std::mem::zeroed() };
            unsafe { XNextEvent(self.display, &mut event) };
            count += 1;
            self.handle_event(&event);
        }
        Ok(count)
    }

    fn handle_event(&mut self, event: &XEvent) {
        let kind = unsafe { *(event as *const XEvent as *const c_int) };
        match kind {
            CLIENT_MESSAGE => {
                let client =
                    unsafe { *(event as *const XEvent as *const XClientMessageEvent) };
                if self.wm_delete != 0 && client.data.l[0] as Atom == self.wm_delete {
                    self.running = false;
                }
            }
            DESTROY_NOTIFY => self.running = false,
            CONFIGURE_NOTIFY => {
                let configure =
                    unsafe { *(event as *const XEvent as *const XConfigureEvent) };
                if configure.width > 0 && configure.height > 0 {
                    let new_width = configure.width as u32;
                    let new_height = configure.height as u32;
                    if new_width != self.width || new_height != self.height {
                        self.width = new_width;
                        self.height = new_height;
                        self.size_changed = true;
                        self.reset_image();
                    }
                }
            }
            EXPOSE => {
                let _expose =
                    unsafe { *(event as *const XEvent as *const XExposeEvent) };
                // Ask the host to repaint with the same geometry.
                self.size_changed = true;
            }
            MAP_NOTIFY => {
                // The first frame may have been drawn before the map; ask for
                // one repaint now that the window is visible.
                self.size_changed = true;
            }
            BUTTON_PRESS | BUTTON_RELEASE => {
                let button = unsafe {
                    *(event as *const XEvent as *const XButtonEvent)
                };
                self.push_button(&button, kind == BUTTON_PRESS);
            }
            MOTION_NOTIFY => {
                let motion =
                    unsafe { *(event as *const XEvent as *const XMotionEvent) };
                self.input_events.push(InputEvent::PointerMove {
                    x: motion.x,
                    y: motion.y,
                });
            }
            KEY_PRESS | KEY_RELEASE => {
                let mut key = unsafe { *(event as *const XEvent as *const XKeyEvent) };
                self.push_key(&mut key, kind == KEY_PRESS);
            }
            _ => {}
        }
    }

    fn push_button(&mut self, event: &XButtonEvent, pressed: bool) {
        let modifiers = modifiers_from_state(event.state);
        let x = event.x;
        let y = event.y;
        match event.button {
            1 => self.input_events.push(InputEvent::PointerButton {
                x,
                y,
                button: PointerButton::Left,
                pressed,
            }),
            2 => self.input_events.push(InputEvent::PointerButton {
                x,
                y,
                button: PointerButton::Middle,
                pressed,
            }),
            3 => self.input_events.push(InputEvent::PointerButton {
                x,
                y,
                button: PointerButton::Right,
                pressed,
            }),
            // Wheel buttons 4/5 (and horizontal 6/7) become axis events.
            4 if pressed => self.input_events.push(InputEvent::PointerAxis {
                x,
                y,
                dx: 0,
                dy: -1,
            }),
            5 if pressed => self.input_events.push(InputEvent::PointerAxis {
                x,
                y,
                dx: 0,
                dy: 1,
            }),
            6 if pressed => self.input_events.push(InputEvent::PointerAxis {
                x,
                y,
                dx: -1,
                dy: 0,
            }),
            7 if pressed => self.input_events.push(InputEvent::PointerAxis {
                x,
                y,
                dx: 1,
                dy: 0,
            }),
            other => self.input_events.push(InputEvent::PointerButton {
                x,
                y,
                button: PointerButton::Other(other),
                pressed,
            }),
        }
        let _ = modifiers;
    }

    fn push_key(&mut self, event: &mut XKeyEvent, pressed: bool) {
        let modifiers = modifiers_from_state(event.state);
        let keysym = unsafe { XLookupKeysym(event, 0) };
        if keysym == 0 {
            return;
        }
        let mut buffer = [0 as c_char; 32];
        let mut resolved: c_ulong = 0;
        let length = unsafe {
            XLookupString(
                event,
                buffer.as_mut_ptr(),
                buffer.len() as c_int,
                &mut resolved,
                ptr::null_mut(),
            )
        };
        let key = key_from_keysym(keysym, &buffer[..length.max(0) as usize]);
        self.input_events.push(InputEvent::Key {
            key,
            pressed,
            modifiers,
        });
    }

    fn reset_image(&mut self) {
        if !self.image.is_null() {
            unsafe { XFree(self.image) };
            self.image = ptr::null_mut();
        }
        self.pixels.clear();
    }
}

impl Drop for X11Window {
    fn drop(&mut self) {
        self.reset_image();
        unsafe {
            if !self.gc.is_null() {
                XFreeGC(self.display, self.gc);
            }
            if self.window != 0 {
                XDestroyWindow(self.display, self.window);
            }
            if !self.display.is_null() {
                XCloseDisplay(self.display);
            }
        }
    }
}

fn modifiers_from_state(state: c_uint) -> Modifiers {
    Modifiers {
        shift: state & (1 << 0) != 0,
        ctrl: state & (1 << 2) != 0,
        alt: state & (1 << 3) != 0,
        logo: state & (1 << 6) != 0,
    }
}

fn key_from_keysym(keysym: c_ulong, text: &[c_char]) -> Key {
    match keysym {
        0xff1b => Key::Escape,
        0xff0d => Key::Enter,
        0xff08 => Key::Backspace,
        0xff09 => Key::Tab,
        0x0020 => Key::Space,
        0xff51 => Key::Left,
        0xff52 => Key::Up,
        0xff53 => Key::Right,
        0xff54 => Key::Down,
        0xff50 => Key::Home,
        0xff57 => Key::End,
        0xff55 => Key::PageUp,
        0xff56 => Key::PageDown,
        _ => {
            let mut chars = text.iter().map(|byte| *byte as u8 as char);
            match (chars.next(), chars.next()) {
                (Some(ch), None) if !ch.is_control() => Key::Character(ch),
                _ => Key::Unknown(keysym as u32),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modifiers_map_x11_state_bits() {
        let mods = modifiers_from_state(1 | 4 | 8 | 64);
        assert!(mods.shift && mods.ctrl && mods.alt && mods.logo);
        assert_eq!(modifiers_from_state(0), Modifiers::default());
    }

    #[test]
    fn keysym_mapping_covers_named_and_character_keys() {
        assert_eq!(key_from_keysym(0xff1b, &[]), Key::Escape);
        assert_eq!(key_from_keysym(0xff0d, &[]), Key::Enter);
        assert_eq!(key_from_keysym(0x0020, &[]), Key::Space);
        let chars = [b'a' as c_char];
        assert_eq!(key_from_keysym(0x0061, &chars), Key::Character('a'));
        assert_eq!(key_from_keysym(0x1234, &[]), Key::Unknown(0x1234));
    }
}
