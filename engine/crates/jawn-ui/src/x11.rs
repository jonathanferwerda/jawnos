//! Optional X11 window adapter for the desktop host (no Wayland session).
//!
//! The engine's primary window path is the Wayland toplevel in `wayland.rs`.
//! A machine whose session is X11 (the laptop's XFCE today) still needs the
//! own engine to open a window, so this module implements the small surface
//! `jawn_web` needs with plain Xlib calls: one simple top-level window, a
//! ZPixmap frame writtten with `XPutImage`, and pointer/keyboard events
//! translated into the same `InputEvent`s the Wayland adapter emits. It is
//! behind the `x11` feature and links only libX11.

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_long, c_uint, c_ulong, c_ushort, c_void};
use std::ptr;
use std::slice;
use std::time::Duration;

use crate::cursor::Cursor;
use crate::input::{InputEvent, Key, Modifiers, PointerButton};
use crate::pixel::FrameBuffer;

type Display = c_void;
type Window = c_ulong;
type Atom = c_ulong;
type Visual = c_void;
type GContext = *mut c_void;
type XCursor = c_ulong;
type XImage = c_void;
type Xim = c_void;
type Xic = c_void;
type XIMStyle = c_ulong;
type XIMProc = Option<unsafe extern "C" fn(*mut Xim, *mut c_void, *mut c_void)>;

const KEY_PRESS: c_int = 2;
const KEY_RELEASE: c_int = 3;
const BUTTON_PRESS: c_int = 4;
const BUTTON_RELEASE: c_int = 5;
const MOTION_NOTIFY: c_int = 6;
const FOCUS_IN: c_int = 9;
const FOCUS_OUT: c_int = 10;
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

// X cursor font glyphs (X11/cursorfont.h).
const XC_CROSSHAIR: c_uint = 34;
const XC_FLEUR: c_uint = 52;
const XC_HAND2: c_uint = 60;
const XC_LEFT_PTR: c_uint = 68;
const XC_PIRATE: c_uint = 88;
const XC_QUESTION_ARROW: c_uint = 92;
const XC_SB_H_DOUBLE_ARROW: c_uint = 108;
const XC_SB_V_DOUBLE_ARROW: c_uint = 116;
const XC_TOP_LEFT_CORNER: c_uint = 134;
const XC_TOP_RIGHT_CORNER: c_uint = 136;
const XC_WATCH: c_uint = 150;
const XC_XTERM: c_uint = 152;

// XIM input styles and lookup statuses.
const XIM_PREEDIT_CALLBACKS: XIMStyle = 0x0002;
const XIM_PREEDIT_NOTHING: XIMStyle = 0x0008;
const XIM_STATUS_NOTHING: XIMStyle = 0x0400;
const XIM_STYLE_CALLBACKS: XIMStyle = XIM_PREEDIT_CALLBACKS | XIM_STATUS_NOTHING;
const XIM_STYLE_NOTHING: XIMStyle = XIM_PREEDIT_NOTHING | XIM_STATUS_NOTHING;
const XLOOKUP_NONE: c_int = 1;
const XLOOKUP_CHARS: c_int = 2;
const XLOOKUP_KEYSYM: c_int = 3;
const XLOOKUP_BOTH: c_int = 4;

// XIM attribute names (the Xlib.h XN* strings, statically NUL-terminated).
const XN_QUERY_INPUT_STYLE: &[u8] = b"queryInputStyle\0";
const XN_INPUT_STYLE: &[u8] = b"inputStyle\0";
const XN_CLIENT_WINDOW: &[u8] = b"clientWindow\0";
const XN_FOCUS_WINDOW: &[u8] = b"focusWindow\0";
const XN_PREEDIT_ATTRIBUTES: &[u8] = b"preeditAttributes\0";
const XN_PREEDIT_START_CALLBACK: &[u8] = b"preeditStartCallback\0";
const XN_PREEDIT_DONE_CALLBACK: &[u8] = b"preeditDoneCallback\0";
const XN_PREEDIT_DRAW_CALLBACK: &[u8] = b"preeditDrawCallback\0";
const XN_PREEDIT_CARET_CALLBACK: &[u8] = b"preeditCaretCallback\0";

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
struct XIMCallback {
    client_data: *mut c_void,
    callback: XIMProc,
}

#[repr(C)]
struct XIMStyles {
    count_styles: c_ushort,
    supported_styles: *mut XIMStyle,
}

#[repr(C)]
#[derive(Clone, Copy)]
union XIMTextString {
    multi_byte: *mut c_char,
    wide_char: *mut c_int,
}

#[repr(C)]
struct XIMText {
    length: c_ushort,
    feedback: *mut c_ulong,
    encoding_is_wchar: c_int,
    string: XIMTextString,
}

#[repr(C)]
struct XIMPreeditDrawCallbackStruct {
    caret: c_int,
    chg_first: c_int,
    chg_length: c_int,
    text: *mut XIMText,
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
    fn XSync(display: *mut Display, discard: c_int) -> c_int;
    fn XInternAtom(display: *mut Display, name: *const c_char, only_if_exists: c_int) -> Atom;
    fn XCreateFontCursor(display: *mut Display, shape: c_uint) -> XCursor;
    fn XDefineCursor(display: *mut Display, window: Window, cursor: XCursor) -> c_int;
    fn XFreeCursor(display: *mut Display, cursor: XCursor) -> c_int;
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
    fn XOpenIM(
        display: *mut Display,
        db: *mut c_void,
        res_name: *mut c_char,
        res_class: *mut c_char,
    ) -> *mut Xim;
    fn XCloseIM(im: *mut Xim) -> c_int;
    fn XGetIMValues(im: *mut Xim, ...) -> *mut c_char;
    fn XCreateIC(im: *mut Xim, ...) -> *mut Xic;
    fn XDestroyIC(ic: *mut Xic);
    fn XSetICFocus(ic: *mut Xic);
    fn XUnsetICFocus(ic: *mut Xic);
    fn XFilterEvent(event: *mut XEvent, window: Window) -> c_int;
    fn Xutf8LookupString(
        ic: *mut Xic,
        event: *mut XKeyEvent,
        buffer: *mut c_char,
        bytes: c_int,
        keysym: *mut c_ulong,
        status: *mut c_int,
    ) -> c_int;
    fn XSetLocaleModifiers(modifier_list: *const c_char) -> *mut c_char;
    fn XVaCreateNestedList(unused: c_int, ...) -> *mut c_void;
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
    im: *mut Xim,
    ic: *mut Xic,
    ime: Option<Box<ImeState>>,
    cursor: Cursor,
    x_cursor: XCursor,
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
        unsafe {
            libc::setlocale(libc::LC_ALL, b"\0".as_ptr() as *const c_char);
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
        let (im, ic, ime) = open_ime(display, window);
        unsafe {
            XMapWindow(display, window);
            if !ic.is_null() {
                XSetICFocus(ic);
            }
            XSync(display, 0);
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
            im,
            ic,
            ime,
            cursor: Cursor::Auto,
            x_cursor: 0,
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

    pub fn set_ime_active(&mut self, active: bool) -> Result<(), String> {
        if !self.ic.is_null() {
            unsafe {
                if active {
                    XSetICFocus(self.ic);
                } else {
                    XUnsetICFocus(self.ic);
                }
                XFlush(self.display);
            }
        }
        Ok(())
    }

    /// Show the CSS cursor shape on the window (an X cursor font glyph).
    pub fn set_cursor(&mut self, cursor: Cursor) -> Result<(), String> {
        if cursor == self.cursor && self.x_cursor != 0 {
            return Ok(());
        }
        let shape = x11_font_cursor(cursor);
        unsafe {
            let handle = XCreateFontCursor(self.display, shape);
            if handle != 0 {
                XDefineCursor(self.display, self.window, handle);
                if self.x_cursor != 0 {
                    XFreeCursor(self.display, self.x_cursor);
                }
                self.x_cursor = handle;
                XFlush(self.display);
            }
        }
        self.cursor = cursor;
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
        // Cap one drain: a peer flooding events must not starve poll()
        // forever. poll() calls dispatch_pending first, so any remainder
        // is picked up immediately on the next call.
        const MAX_EVENTS_PER_DRAIN: usize = 256;
        while count < MAX_EVENTS_PER_DRAIN && unsafe { XPending(self.display) } > 0 {
            let mut event: XEvent = unsafe { std::mem::zeroed() };
            unsafe { XNextEvent(self.display, &mut event) };
            count += 1;
            let filtered = if !self.ic.is_null() {
                unsafe { XFilterEvent(&mut event, 0) != 0 }
            } else {
                false
            };
            if !filtered {
                self.handle_event(&event);
            }
            self.flush_ime_done();
            self.drain_ime_events();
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
            FOCUS_IN => {
                if !self.ic.is_null() {
                    unsafe {
                        XSetICFocus(self.ic);
                        XFlush(self.display);
                    }
                }
            }
            FOCUS_OUT => {
                if !self.ic.is_null() {
                    unsafe {
                        XUnsetICFocus(self.ic);
                        XFlush(self.display);
                    }
                }
                if let Some(ime) = self.ime.as_mut() {
                    ime.clear_preedit();
                }
                self.drain_ime_events();
            }
            MAP_NOTIFY => {
                // The first frame may have been drawn before the map; ask for
                // one repaint now that the window is visible.
                self.size_changed = true;
                if !self.ic.is_null() {
                    unsafe {
                        XSetICFocus(self.ic);
                        XSync(self.display, 0);
                    }
                }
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
        if pressed && !self.ic.is_null() {
            let mut buffer = [0u8; 512];
            let mut keysym: c_ulong = 0;
            let mut status: c_int = 0;
            let length = unsafe {
                Xutf8LookupString(
                    self.ic,
                    event,
                    buffer.as_mut_ptr() as *mut c_char,
                    buffer.len() as c_int,
                    &mut keysym,
                    &mut status,
                )
            };
            let bytes = if length > 0 && (length as usize) <= buffer.len() {
                &buffer[..length as usize]
            } else {
                &[][..]
            };
            let text = String::from_utf8_lossy(bytes).into_owned();
            match status {
                XLOOKUP_CHARS => {
                    if !text.is_empty() {
                        self.clear_ime_composition();
                        self.input_events.push(InputEvent::Text { text });
                    }
                    return;
                }
                XLOOKUP_BOTH => {
                    if keysym == 0 && text.is_empty() {
                        return;
                    }
                    if text.chars().count() > 1 {
                        self.clear_ime_composition();
                        self.input_events.push(InputEvent::Text { text });
                        return;
                    }
                    if !text.is_empty() {
                        self.clear_ime_composition();
                    }
                    let chars: Vec<c_char> = bytes.iter().map(|byte| *byte as c_char).collect();
                    let key = key_from_keysym(keysym, &chars);
                    self.input_events.push(InputEvent::Key {
                        key,
                        pressed: true,
                        modifiers,
                    });
                    return;
                }
                XLOOKUP_KEYSYM => {
                    if keysym == 0 {
                        return;
                    }
                    let key = key_from_keysym(keysym, &[]);
                    self.input_events.push(InputEvent::Key {
                        key,
                        pressed: true,
                        modifiers,
                    });
                    return;
                }
                XLOOKUP_NONE => return,
                _ => {
                    if !text.is_empty() {
                        self.clear_ime_composition();
                        self.input_events.push(InputEvent::Text { text });
                    }
                    return;
                }
            }
        }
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

    fn drain_ime_events(&mut self) {
        if let Some(ime) = self.ime.as_mut() {
            if !ime.pending.is_empty() {
                self.input_events.append(&mut ime.pending);
            }
        }
    }

    fn clear_ime_composition(&mut self) {
        if let Some(ime) = self.ime.as_mut() {
            ime.preedit.clear();
            ime.pending_clear = false;
            // Queued preedit updates from the draw callback that ran for
            // this same keypress must not be delivered after the committed
            // text: they would reopen a ghost composition in the control.
            ime.pending
                .retain(|event| !matches!(event, InputEvent::Preedit { .. }));
        }
    }

    fn flush_ime_done(&mut self) {
        if let Some(ime) = self.ime.as_mut() {
            ime.flush_done();
        }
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
            if !self.ic.is_null() {
                XDestroyIC(self.ic);
            }
            if !self.im.is_null() {
                XCloseIM(self.im);
            }
            if !self.gc.is_null() {
                XFreeGC(self.display, self.gc);
            }
            if self.window != 0 {
                XDestroyWindow(self.display, self.window);
            }
            if self.x_cursor != 0 {
                XFreeCursor(self.display, self.x_cursor);
            }
            if !self.display.is_null() {
                XCloseDisplay(self.display);
            }
        }
    }
}

fn x11_font_cursor(cursor: Cursor) -> c_uint {
    match cursor {
        Cursor::Pointer | Cursor::Grab | Cursor::Grabbing => XC_HAND2,
        Cursor::Text | Cursor::VerticalText => XC_XTERM,
        Cursor::Crosshair | Cursor::Cell => XC_CROSSHAIR,
        Cursor::Move | Cursor::AllScroll => XC_FLEUR,
        Cursor::Wait | Cursor::Progress => XC_WATCH,
        Cursor::Help => XC_QUESTION_ARROW,
        Cursor::NotAllowed => XC_PIRATE,
        Cursor::ColResize | Cursor::EResize | Cursor::WResize | Cursor::EwResize => {
            XC_SB_H_DOUBLE_ARROW
        }
        Cursor::RowResize | Cursor::NResize | Cursor::SResize | Cursor::NsResize => {
            XC_SB_V_DOUBLE_ARROW
        }
        Cursor::NeResize | Cursor::SwResize | Cursor::NeswResize => XC_TOP_RIGHT_CORNER,
        Cursor::NwResize | Cursor::SeResize | Cursor::NwseResize => XC_TOP_LEFT_CORNER,
        _ => XC_LEFT_PTR,
    }
}

// --------------------------------------------------------------------------
// X Input Method (XIM): preedit callbacks and committed UTF-8 text
// --------------------------------------------------------------------------

struct ImeState {
    preedit: String,
    pending: Vec<InputEvent>,
    pending_clear: bool,
    start_cb: XIMCallback,
    done_cb: XIMCallback,
    draw_cb: XIMCallback,
    caret_cb: XIMCallback,
}

impl ImeState {
    fn new() -> Box<ImeState> {
        let mut state = Box::new(ImeState {
            preedit: String::new(),
            pending: Vec::new(),
            pending_clear: false,
            start_cb: XIMCallback {
                client_data: ptr::null_mut(),
                callback: Some(preedit_start_cb),
            },
            done_cb: XIMCallback {
                client_data: ptr::null_mut(),
                callback: Some(preedit_done_cb),
            },
            draw_cb: XIMCallback {
                client_data: ptr::null_mut(),
                callback: Some(preedit_draw_cb),
            },
            caret_cb: XIMCallback {
                client_data: ptr::null_mut(),
                callback: Some(preedit_caret_cb),
            },
        });
        let ptr = &mut *state as *mut ImeState as *mut c_void;
        state.start_cb.client_data = ptr;
        state.done_cb.client_data = ptr;
        state.draw_cb.client_data = ptr;
        state.caret_cb.client_data = ptr;
        state
    }

    fn set_preedit(&mut self, text: String) {
        if self.preedit != text {
            self.preedit = text.clone();
            self.pending.push(InputEvent::Preedit { text });
        }
    }

    fn clear_preedit(&mut self) {
        if !self.preedit.is_empty() {
            self.preedit.clear();
            self.pending.push(InputEvent::Preedit {
                text: String::new(),
            });
        }
    }

    fn flush_done(&mut self) {
        if self.pending_clear {
            self.pending_clear = false;
            self.pending.push(InputEvent::Preedit {
                text: String::new(),
            });
        }
    }
}

unsafe extern "C" fn preedit_start_cb(
    _im: *mut Xim,
    client_data: *mut c_void,
    _call_data: *mut c_void,
) {
    if client_data.is_null() {
        return;
    }
    let state = &mut *(client_data as *mut ImeState);
    state.clear_preedit();
}

unsafe extern "C" fn preedit_done_cb(
    _im: *mut Xim,
    client_data: *mut c_void,
    _call_data: *mut c_void,
) {
    if client_data.is_null() {
        return;
    }
    let state = &mut *(client_data as *mut ImeState);
    if !state.preedit.is_empty() {
        state.preedit.clear();
        state.pending_clear = true;
    }
}

unsafe extern "C" fn preedit_draw_cb(
    _im: *mut Xim,
    client_data: *mut c_void,
    call_data: *mut c_void,
) {
    if client_data.is_null() || call_data.is_null() {
        return;
    }
    let state = &mut *(client_data as *mut ImeState);
    let draw = &*(call_data as *const XIMPreeditDrawCallbackStruct);
    let replacement = if draw.text.is_null() {
        String::new()
    } else {
        xim_text_to_string(&*draw.text)
    };
    let updated = apply_preedit_draw(
        &state.preedit,
        draw.chg_first,
        draw.chg_length,
        &replacement,
    );
    state.set_preedit(updated);
}

unsafe extern "C" fn preedit_caret_cb(
    _im: *mut Xim,
    _client_data: *mut c_void,
    _call_data: *mut c_void,
) {
}

unsafe fn xim_text_to_string(text: &XIMText) -> String {
    if text.length == 0 {
        return String::new();
    }
    if text.encoding_is_wchar != 0 {
        let ptr = text.string.wide_char;
        if ptr.is_null() {
            return String::new();
        }
        let units = slice::from_raw_parts(ptr, text.length as usize);
        units
            .iter()
            .take_while(|unit| **unit != 0)
            .filter_map(|unit| char::from_u32(*unit as u32))
            .collect()
    } else {
        let ptr = text.string.multi_byte;
        if ptr.is_null() {
            return String::new();
        }
        let explicit = slice::from_raw_parts(ptr as *const u8, text.length as usize);
        // XIM servers differ on whether XIMText.length counts bytes or
        // characters (IBus counts UTF-8 characters but the buffer is still
        // NUL-terminated). Prefer the explicit bytes when they are valid UTF-8
        // and fall back to the NUL-terminated string otherwise. The
        // terminated scan is bounded: a character count can hide at most
        // four UTF-8 bytes per character, so never scan an unbounded CStr
        // on IM-supplied length alone.
        let scan_limit = (text.length as usize).saturating_mul(4).max(explicit.len());
        let mut terminated_len = None;
        for offset in 0..scan_limit {
            if unsafe { *ptr.add(offset) } == 0 {
                terminated_len = Some(offset);
                break;
            }
        }
        let terminated = match terminated_len {
            Some(len) => unsafe { slice::from_raw_parts(ptr as *const u8, len) },
            None => explicit,
        };
        decode_xim_multi_byte(explicit, terminated)
    }
}

fn decode_xim_multi_byte(explicit: &[u8], terminated: &[u8]) -> String {
    // When length counts characters, `explicit` is a valid-UTF-8 prefix of
    // the real text ('éé' with length 2 gives one whole é): preferring it
    // silently drops the rest. When both candidates are valid UTF-8 the
    // longer one is the full buffer; otherwise take the valid one.
    let explicit_ok = !explicit.is_empty() && std::str::from_utf8(explicit).is_ok();
    let terminated_ok = std::str::from_utf8(terminated).is_ok();
    let bytes = match (explicit_ok, terminated_ok) {
        (true, true) => {
            if terminated.len() > explicit.len() {
                terminated
            } else {
                explicit
            }
        }
        (true, false) => explicit,
        _ => terminated,
    };
    String::from_utf8_lossy(bytes).into_owned()
}

fn apply_preedit_draw(
    current: &str,
    chg_first: c_int,
    chg_length: c_int,
    replacement: &str,
) -> String {
    let mut chars: Vec<char> = current.chars().collect();
    let len = chars.len();
    let start = chg_first.max(0) as usize;
    let start = start.min(len);
    let end = if chg_length < 0 {
        len
    } else {
        start.saturating_add(chg_length as usize).min(len)
    };
    let replacement: Vec<char> = replacement.chars().collect();
    chars.splice(start..end, replacement);
    chars.into_iter().collect()
}

/// XIM modifiers naming the ibus bridge the house desktop runs; tried first
/// when the session did not export XMODIFIERS.
const DEFAULT_XMODIFIERS: &str = "@im=ibus";
/// Xlib's built-in local XIM: the fallback when the configured bridge is not
/// running, so typing still works (without compose/dead keys).
const LOCAL_XMODIFIERS: &str = "@im=local";

/// The modifier lists `XOpenIM` should try, in order. An empty string asks
/// Xlib to read XMODIFIERS itself (the existing environment-driven path);
/// when the session exported no XMODIFIERS, try the ibus bridge first and the
/// built-in local XIM second. A session value always wins; if its server is
/// missing, the second entry still leaves a working local input method.
fn locale_modifier_candidates(xmodifiers: Option<&str>) -> Vec<&'static str> {
    match xmodifiers.map(str::trim) {
        Some(value) if !value.is_empty() => vec!["", LOCAL_XMODIFIERS],
        _ => vec![DEFAULT_XMODIFIERS, ""],
    }
}

/// Apply one modifier list and open the input method on `display`.
fn open_im(
    display: *mut Display,
    res_name: &CString,
    res_class: &CString,
    modifier_list: &str,
) -> *mut Xim {
    unsafe {
        if modifier_list.is_empty() {
            // Empty: Xlib reads XMODIFIERS (or selects the built-in local XIM
            // when it is unset).
            XSetLocaleModifiers(b"\0".as_ptr() as *const c_char);
        } else {
            match CString::new(modifier_list) {
                Ok(modifiers) => {
                    XSetLocaleModifiers(modifiers.as_ptr());
                }
                Err(_) => {
                    XSetLocaleModifiers(b"\0".as_ptr() as *const c_char);
                }
            }
        }
        XOpenIM(
            display,
            ptr::null_mut(),
            res_name.as_ptr() as *mut c_char,
            res_class.as_ptr() as *mut c_char,
        )
    }
}

fn open_ime(
    display: *mut Display,
    window: Window,
) -> (*mut Xim, *mut Xic, Option<Box<ImeState>>) {
    let res_name = CString::new("jawnos-desktop").unwrap();
    let res_class = CString::new("JawnOS").unwrap();
    // Load XMODIFIERS (for example @im=ibus); without this XOpenIM never
    // reaches the session's input method server. A session that exported no
    // XMODIFIERS still gets the ibus bridge by name, and a dead server falls
    // back to Xlib's built-in local XIM rather than leaving the window with
    // no input method at all.
    let xmodifiers = std::env::var("XMODIFIERS").ok();
    let mut im = ptr::null_mut();
    for modifier_list in locale_modifier_candidates(xmodifiers.as_deref()) {
        im = open_im(display, &res_name, &res_class, modifier_list);
        if !im.is_null() {
            break;
        }
    }
    if im.is_null() {
        return (ptr::null_mut(), ptr::null_mut(), None);
    }
    let mut supports_callbacks = false;
    let mut styles: *mut XIMStyles = ptr::null_mut();
    let err = unsafe {
        XGetIMValues(
            im,
            XN_QUERY_INPUT_STYLE.as_ptr() as *const c_char,
            &mut styles,
            ptr::null::<c_char>(),
        )
    };
    if err.is_null() && !styles.is_null() {
        let supported = unsafe { &*styles };
        if !supported.supported_styles.is_null() && supported.count_styles > 0 {
            let list = unsafe {
                slice::from_raw_parts(supported.supported_styles, supported.count_styles as usize)
            };
            supports_callbacks = list.contains(&XIM_STYLE_CALLBACKS);
        }
        unsafe { XFree(styles as *mut c_void); }
    }
    let mut state = ImeState::new();
    let mut ic = ptr::null_mut();
    if supports_callbacks {
        let nested = unsafe {
            XVaCreateNestedList(
                0,
                XN_PREEDIT_START_CALLBACK.as_ptr() as *const c_char,
                &mut state.start_cb as *mut XIMCallback,
                XN_PREEDIT_DONE_CALLBACK.as_ptr() as *const c_char,
                &mut state.done_cb as *mut XIMCallback,
                XN_PREEDIT_DRAW_CALLBACK.as_ptr() as *const c_char,
                &mut state.draw_cb as *mut XIMCallback,
                XN_PREEDIT_CARET_CALLBACK.as_ptr() as *const c_char,
                &mut state.caret_cb as *mut XIMCallback,
                ptr::null::<c_char>(),
            )
        };
        ic = unsafe {
            XCreateIC(
                im,
                XN_INPUT_STYLE.as_ptr() as *const c_char,
                XIM_STYLE_CALLBACKS,
                XN_CLIENT_WINDOW.as_ptr() as *const c_char,
                window,
                XN_FOCUS_WINDOW.as_ptr() as *const c_char,
                window,
                XN_PREEDIT_ATTRIBUTES.as_ptr() as *const c_char,
                nested,
                ptr::null::<c_char>(),
            )
        };
        if !nested.is_null() {
            unsafe { XFree(nested); }
        }
    }
    if ic.is_null() {
        ic = unsafe {
            XCreateIC(
                im,
                XN_INPUT_STYLE.as_ptr() as *const c_char,
                XIM_STYLE_NOTHING,
                XN_CLIENT_WINDOW.as_ptr() as *const c_char,
                window,
                XN_FOCUS_WINDOW.as_ptr() as *const c_char,
                window,
                ptr::null::<c_char>(),
            )
        };
    }
    if ic.is_null() {
        unsafe { XCloseIM(im); }
        return (ptr::null_mut(), ptr::null_mut(), None);
    }
    (im, ic, Some(state))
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
            // The fallback text arrives as raw bytes: decode UTF-8 first so
            // a multi-byte character (e.g. 'é' from XLOOKUP_BOTH) maps to
            // Key::Character instead of mangling to Latin-1/Unknown.
            let bytes: Vec<u8> = text.iter().map(|byte| *byte as u8).collect();
            if let Ok(decoded) = std::str::from_utf8(&bytes) {
                let mut chars = decoded.chars();
                match (chars.next(), chars.next()) {
                    (Some(ch), None) if !ch.is_control() => return Key::Character(ch),
                    _ => return Key::Unknown(keysym as u32),
                }
            }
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
        // A multi-byte UTF-8 fallback is one character, not two Latin-1
        // bytes (XLOOKUP_BOTH for a single accented character).
        let e_acute: [c_char; 2] = [0xc3_u8 as i8, 0xa9_u8 as i8];
        assert_eq!(key_from_keysym(0x00e9, &e_acute), Key::Character('é'));
        assert_eq!(key_from_keysym(0x1234, &[]), Key::Unknown(0x1234));
    }

    #[test]
    fn xim_text_decodes_explicit_utf8_and_nul_terminated_fallback() {
        assert_eq!(decode_xim_multi_byte(b"n", b"n"), "n");
        assert_eq!(
            decode_xim_multi_byte(&[0xe5], "年".as_bytes()),
            "年"
        );
        // Character-count length: the explicit slice is a whole-char
        // prefix of the real text and must not win over the full buffer.
        assert_eq!(
            decode_xim_multi_byte(&[0xc3, 0xa9], "éé".as_bytes()),
            "éé"
        );
    }

    #[test]
    fn preedit_draw_updates_composition_text_at_character_offsets() {
        assert_eq!(apply_preedit_draw("", 0, 0, "か"), "か");
        assert_eq!(apply_preedit_draw("か", 0, 1, "漢字"), "漢字");
        assert_eq!(apply_preedit_draw("漢字", 1, 1, ""), "漢");
        assert_eq!(apply_preedit_draw("かな", 1, -1, ""), "か");
        assert_eq!(apply_preedit_draw("ab", 9, 0, "!"), "ab!");
    }

    #[test]
    fn open_ime_tries_ibus_when_session_exports_no_xmodifiers() {
        assert_eq!(locale_modifier_candidates(None), vec!["@im=ibus", ""]);
        assert_eq!(locale_modifier_candidates(Some("")), vec!["@im=ibus", ""]);
        assert_eq!(locale_modifier_candidates(Some("   ")), vec!["@im=ibus", ""]);
    }

    #[test]
    fn open_ime_honors_a_session_xmodifiers_before_the_local_fallback() {
        assert_eq!(
            locale_modifier_candidates(Some("@im=fcitx")),
            vec!["", "@im=local"]
        );
        assert_eq!(
            locale_modifier_candidates(Some("@im=ibus")),
            vec!["", "@im=local"]
        );
    }

    #[test]
    fn ime_state_emits_preedit_and_clear_events_once() {
        let mut ime = ImeState::new();
        ime.set_preedit("か".to_string());
        ime.set_preedit("か".to_string());
        assert_eq!(
            ime.pending,
            vec![InputEvent::Preedit {
                text: "か".to_string()
            }]
        );
        ime.preedit.clear();
        ime.pending_clear = true;
        ime.flush_done();
        assert_eq!(
            ime.pending.last(),
            Some(&InputEvent::Preedit {
                text: String::new()
            })
        );
    }
}
