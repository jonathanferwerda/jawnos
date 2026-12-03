//! The customer-facing Windows UI: the consent question and the session
//! indicator with its local Stop button. Compiled only on Windows.
//!
//! The indicator runs on its own thread with its own message pump, so the
//! agent's async loop never waits on a window. The Stop button sends on a
//! `tokio` channel and destroys the window; the loop selects on that channel
//! and leaves through the ordinary cleanup (`bye`, data-channel close, input
//! release, capture stop). Nothing here holds the pass: the text comes from
//! `consent::SessionName`.

use std::sync::Arc;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::thread::JoinHandle;
use std::time::Duration;

use base64::Engine as _;
use tokio::sync::mpsc::UnboundedSender;
use windows::Win32::Foundation::{COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    ANTIALIASED_QUALITY, BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BeginPaint, CLIP_DEFAULT_PRECIS,
    CreateFontW, CreateSolidBrush, DEFAULT_CHARSET, DEFAULT_GUI_FONT, DEFAULT_PITCH,
    DIB_RGB_COLORS, DeleteObject, EndPaint, FW_BOLD, FillRect, GetStockObject, HBRUSH, HDC, HFONT,
    HGDIOBJ, InvalidateRect, OUT_DEFAULT_PRECIS, PAINTSTRUCT, SRCCOPY, SetBkMode, SetTextColor,
    StretchDIBits, TRANSPARENT,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    BS_DEFPUSHBUTTON, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
    GWLP_USERDATA, GetClientRect, GetMessageW, GetSystemMetrics, GetWindowLongPtrW, HMENU,
    IDC_ARROW, IDYES, LoadCursorW, MB_DEFBUTTON2, MB_ICONERROR, MB_ICONWARNING, MB_OK,
    MB_SETFOREGROUND, MB_TOPMOST, MB_YESNO, MSG, MessageBoxW, PostMessageW, PostQuitMessage,
    RegisterClassW, SM_CXSCREEN, SM_CYSCREEN, SW_MINIMIZE, SW_SHOWNORMAL, SWP_NOACTIVATE,
    SWP_NOMOVE, SWP_NOZORDER, SendMessageW, SetWindowLongPtrW, SetWindowPos, SetWindowTextW,
    ShowWindow, TranslateMessage, WINDOW_EX_STYLE, WINDOW_STYLE, WM_APP, WM_CLOSE, WM_COMMAND,
    WM_CTLCOLORSTATIC, WM_DESTROY, WM_ERASEBKGND, WM_NCDESTROY, WM_PAINT, WM_SETFONT,
    WNDCLASS_STYLES, WNDCLASSW, WS_CAPTION, WS_CHILD, WS_EX_APPWINDOW, WS_EX_TOPMOST,
    WS_OVERLAPPED, WS_SYSMENU, WS_TABSTOP, WS_VISIBLE,
};
use windows::core::{PCWSTR, w};

use crate::consent::wide;

const CLASS_NAME: PCWSTR = w!("JawnOSRemoteSessionIndicator");
/// The Stop button's child id (`WM_COMMAND`'s low word).
const STOP_BUTTON_ID: usize = 1;
/// The Hide button's child id: minimizes the window, never stops the session.
const HIDE_BUTTON_ID: usize = 2;
/// The indicator tells its window procedure the state changed.
const WM_LOCAL_CONNECTED: u32 = WM_APP + 1;
const WM_LOCAL_WAITING: u32 = WM_APP + 2;
/// One viewer camera frame; the window procedure owns and frees its box.
const WM_LOCAL_CAMERA: u32 = WM_APP + 3;
/// The preview is cleared and the window shrinks back to its status size.
const WM_LOCAL_CAMERA_CLEAR: u32 = WM_APP + 4;

const WIDTH: i32 = 360;
const HEIGHT: i32 = 158;
const MARGIN: i32 = 24;
const STATUS_HEIGHT: i32 = 70;
const BUTTON_WIDTH: i32 = 104;
const BUTTON_HEIGHT: i32 = 32;

/// The House logo keeps its aspect ratio but never grows past this box.
const LOGO_MAX_HEIGHT: u32 = 64;
const LOGO_MAX_WIDTH: u32 = 120;
/// The viewer camera preview the window grows to fit on its first frame.
const PREVIEW_WIDTH: i32 = 320;
const PREVIEW_HEIGHT: i32 = 180;

const DEFAULT_PANEL: u32 = 0x00F4F4F4; // COLORREF: rgb(244, 244, 244)
const DEFAULT_INK: u32 = 0x00202020; // rgb(32, 32, 32)
const DEFAULT_LINE: u32 = 0x00D4D4D4; // rgb(212, 212, 212)
const DEFAULT_ACCENT: u32 = 0x00B06C2B; // rgb(43, 108, 176)

/// The local consent question: Allow (`true`) or Deny (`false`).
///
/// Run on the desktop thread. `MB_DEFBUTTON2` makes Enter choose Deny, and
/// `MB_TOPMOST` keeps it above a full-screen viewer window.
pub fn ask_consent(question: &str, title: &str) -> bool {
    let question = wide(question);
    let title = wide(title);
    // SAFETY: both strings are live, NUL-terminated UTF-16 and outlive the call;
    // the message box does not retain them.
    let answer = unsafe {
        MessageBoxW(
            None,
            PCWSTR(question.as_ptr()),
            PCWSTR(title.as_ptr()),
            MB_YESNO | MB_ICONWARNING | MB_TOPMOST | MB_SETFOREGROUND | MB_DEFBUTTON2,
        )
    };
    answer == IDYES
}

/// A decoded House logo. `pixels` is top-down BGRA, which is what
/// `StretchDIBits` wants for a 32-bit `BI_RGB` bitmap; it was swapped once
/// here from the wire's RGBA.
struct Logo {
    pixels: Vec<u8>,
    w: u32,
    h: u32,
    /// Display size, already clamped to `LOGO_MAX_*` with the aspect kept.
    draw_w: i32,
    draw_h: i32,
}

/// A viewer camera frame handed from the async loop to the UI thread.
/// `pixels` is top-down BGRA, the same 32-bit `BI_RGB` form.
struct CameraFrame {
    pixels: Vec<u8>,
    w: u32,
    h: u32,
}

/// The window's state, owned by the UI thread and reached through
/// `GWLP_USERDATA`.
struct State {
    stop: UnboundedSender<()>,
    label: HWND,
    /// Both lines are built before the window shows, so a state change is one
    /// `SetWindowTextW`.
    waiting: Vec<u16>,
    connected: Vec<u16>,
    /// The House theme, when one was sent; an unbranded window keeps the
    /// neutral look it had before branding existed.
    branded: bool,
    ink: u32,
    panel_brush: HBRUSH,
    accent_brush: HBRUSH,
    line_brush: HBRUSH,
    /// The House mark; `None` when the viewer sent none or it was malformed.
    logo: Option<Logo>,
    /// The latest camera frame, owned here until replaced, cleared or dropped.
    camera: Option<Box<CameraFrame>>,
    /// Heights with and without the camera preview, and where it draws.
    base_height: i32,
    preview_height: i32,
    preview_y: i32,
    preview_shown: bool,
}

/// A live indicator window. Dropping it does not close the window; call
/// `close` when the session ends, or let the process exit.
pub struct Indicator {
    hwnd: Arc<AtomicIsize>,
    _thread: JoinHandle<()>,
}

impl Indicator {
    /// Create the window on its own thread and wait (briefly) for it to show.
    /// Failing to show it is an error: a session without the visible indicator
    /// would break §7.
    pub fn open(
        title: &str,
        waiting: &str,
        connected: &str,
        stop: UnboundedSender<()>,
        brand: Option<crate::protocol::Brand>,
    ) -> Result<Self, String> {
        let slot = Arc::new(AtomicIsize::new(0));
        let ready = std::sync::mpsc::channel::<Result<isize, String>>();
        let thread_slot = Arc::clone(&slot);
        let (title, waiting, connected) = (
            title.to_string(),
            waiting.to_string(),
            connected.to_string(),
        );

        let thread = std::thread::Builder::new()
            .name("jawnos-agent-ui".to_string())
            .spawn(move || {
                // SAFETY: the window class and its children are created and
                // destroyed on this thread, which also pumps its messages.
                let outcome = unsafe {
                    run_window(
                        &title,
                        &waiting,
                        &connected,
                        stop,
                        brand,
                        thread_slot,
                        &ready.0,
                    )
                };
                if let Err(error) = outcome {
                    let _ = ready.0.send(Err(error));
                }
            })
            .map_err(|error| format!("start the agent UI thread: {error}"))?;

        match ready.1.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(_)) => Ok(Self {
                hwnd: slot,
                _thread: thread,
            }),
            Ok(Err(error)) => Err(format!("the session indicator could not open: {error}")),
            Err(_) => Err("the session indicator did not open within 5 s".to_string()),
        }
    }

    /// Tell the window the session reached (or lost) its data channel.
    pub fn set_connected(&self, connected: bool) {
        let hwnd = self.hwnd.load(Ordering::SeqCst);
        if hwnd == 0 {
            return;
        }
        let message = if connected {
            WM_LOCAL_CONNECTED
        } else {
            WM_LOCAL_WAITING
        };
        // SAFETY: the handle was published by the UI thread; posting a message
        // to a window that is gone fails harmlessly.
        unsafe {
            let _ = PostMessageW(Some(HWND(hwnd as *mut _)), message, WPARAM(0), LPARAM(0));
        }
    }

    /// Show one viewer camera frame; RGBA top-down, `w * h * 4`.
    ///
    /// The pixels are copied first, then a `WM_APP+n` message carries the copy
    /// to the UI thread, which owns and frees it. A malformed size is ignored:
    /// the session continues.
    pub fn set_camera_frame(&self, rgba: &[u8], w: u32, h: u32) {
        let hwnd = self.hwnd.load(Ordering::SeqCst);
        if hwnd == 0 || w == 0 || h == 0 || w > 4096 || h > 4096 {
            return;
        }
        let Some(size) = (w as usize)
            .checked_mul(h as usize)
            .and_then(|pixels| pixels.checked_mul(4))
        else {
            return;
        };
        if rgba.len() < size {
            return;
        }
        let frame = Box::new(CameraFrame {
            pixels: rgba_to_bgra(rgba[..size].to_vec()),
            w,
            h,
        });
        let raw = Box::into_raw(frame);
        // SAFETY: the window procedure takes ownership of `raw` and frees it;
        // when the post fails (the window is gone) this side frees it instead.
        let posted = unsafe {
            PostMessageW(
                Some(HWND(hwnd as *mut _)),
                WM_LOCAL_CAMERA,
                WPARAM(0),
                LPARAM(raw as isize),
            )
        };
        if posted.is_err() {
            unsafe { drop(Box::from_raw(raw)) };
        }
    }

    /// Hide the camera preview and shrink the window back to its status size.
    pub fn clear_camera_frame(&self) {
        let hwnd = self.hwnd.load(Ordering::SeqCst);
        if hwnd == 0 {
            return;
        }
        // SAFETY: as `set_connected`; this message carries no pointer.
        unsafe {
            let _ = PostMessageW(
                Some(HWND(hwnd as *mut _)),
                WM_LOCAL_CAMERA_CLEAR,
                WPARAM(0),
                LPARAM(0),
            );
        }
    }

    /// Close the window (and, with it, the UI thread).
    pub fn close(&self) {
        let hwnd = self.hwnd.load(Ordering::SeqCst);
        if hwnd == 0 {
            return;
        }
        // SAFETY: as `set_connected`.
        unsafe {
            let _ = PostMessageW(Some(HWND(hwnd as *mut _)), WM_CLOSE, WPARAM(0), LPARAM(0));
        }
    }
}

// ------------------------------------------------------- customer help windows

/// A fatal help error: the mint was refused, the code is spent, or the desktop
/// cannot run the flow. It carries no code, pass or granted URL.
pub fn show_error(title: &str, message: &str) {
    let message = wide(message);
    let title = wide(title);
    // SAFETY: both strings are live, NUL-terminated UTF-16 and outlive the call.
    unsafe {
        MessageBoxW(
            None,
            PCWSTR(message.as_ptr()),
            PCWSTR(title.as_ptr()),
            MB_OK | MB_ICONERROR | MB_TOPMOST | MB_SETFOREGROUND,
        );
    }
}

const CODE_CLASS_NAME: PCWSTR = w!("JawnOSRemoteHelpCode");
const CODE_CANCEL_ID: usize = 1;
const CODE_WIDTH: i32 = 540;
const CODE_HEIGHT: i32 = 330;

struct CodeState {
    cancel: UnboundedSender<()>,
}

/// The window that shows the one-use code. It stays up while the agent waits in
/// the room; Cancel (or the close box) sends the local cancel and destroys it.
pub struct CodeWindow {
    hwnd: Arc<AtomicIsize>,
    _thread: JoinHandle<()>,
}

impl CodeWindow {
    /// Open the code window and return the channel its Cancel uses.
    pub fn open(
        code: &str,
        warning: &str,
        title: &str,
    ) -> Result<(Self, tokio::sync::mpsc::UnboundedReceiver<()>), String> {
        let (cancel, cancel_rx) = tokio::sync::mpsc::unbounded_channel();
        let slot = Arc::new(AtomicIsize::new(0));
        let ready = std::sync::mpsc::channel::<Result<isize, String>>();
        let thread_slot = Arc::clone(&slot);
        let (code, warning, title) = (code.to_string(), warning.to_string(), title.to_string());

        let thread = std::thread::Builder::new()
            .name("jawnos-help-code".to_string())
            .spawn(move || {
                // SAFETY: the class and its children are created and destroyed on
                // this thread, which also pumps its messages.
                let outcome = unsafe {
                    run_code_window(&code, &warning, &title, cancel, thread_slot, &ready.0)
                };
                if let Err(error) = outcome {
                    let _ = ready.0.send(Err(error));
                }
            })
            .map_err(|error| format!("start the help code window: {error}"))?;

        match ready.1.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(_)) => Ok((
                Self {
                    hwnd: slot,
                    _thread: thread,
                },
                cancel_rx,
            )),
            Ok(Err(error)) => Err(format!("the help code window could not open: {error}")),
            Err(_) => Err("the help code window did not open within 5 s".to_string()),
        }
    }

    pub fn close(&self) {
        let hwnd = self.hwnd.load(Ordering::SeqCst);
        if hwnd == 0 {
            return;
        }
        // SAFETY: the handle was published by the UI thread.
        unsafe {
            let _ = PostMessageW(Some(HWND(hwnd as *mut _)), WM_CLOSE, WPARAM(0), LPARAM(0));
        }
    }
}

/// SAFETY: must run on the thread that owns the window and its message loop.
unsafe fn run_code_window(
    code: &str,
    warning: &str,
    title: &str,
    cancel: UnboundedSender<()>,
    slot: Arc<AtomicIsize>,
    ready: &std::sync::mpsc::Sender<Result<isize, String>>,
) -> Result<(), String> {
    let instance = unsafe { GetModuleHandleW(None) }
        .map(|module| HINSTANCE(module.0))
        .map_err(|error| format!("GetModuleHandleW: {error}"))?;

    let class = WNDCLASSW {
        style: WNDCLASS_STYLES(3),
        lpfnWndProc: Some(code_wndproc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: instance,
        hIcon: Default::default(),
        hCursor: unsafe { LoadCursorW(None, IDC_ARROW) }.unwrap_or_default(),
        hbrBackground: unsafe { CreateSolidBrush(COLORREF(0x00FFFFFF)) },
        lpszMenuName: PCWSTR::null(),
        lpszClassName: CODE_CLASS_NAME,
    };
    // SAFETY: `class` is a fully initialised WNDCLASSW for the life of the call.
    if unsafe { RegisterClassW(&class) } == 0 {
        return Err("RegisterClassW failed".to_string());
    }

    let (screen_width, screen_height) =
        unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
    let x = ((screen_width - CODE_WIDTH) / 2).max(0);
    let y = ((screen_height - CODE_HEIGHT) / 3).max(0);

    let title_w = wide(title);
    let window = unsafe {
        CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_APPWINDOW,
            CODE_CLASS_NAME,
            PCWSTR(title_w.as_ptr()),
            WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
            x,
            y,
            CODE_WIDTH,
            CODE_HEIGHT,
            None,
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW: {error}"))?;

    let code_w = wide(code);
    let code_label = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("STATIC"),
            PCWSTR(code_w.as_ptr()),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0),
            16,
            16,
            CODE_WIDTH - 48,
            76,
            Some(window),
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (code): {error}"))?;

    let warning_w = wide(warning);
    let warning_label = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("STATIC"),
            PCWSTR(warning_w.as_ptr()),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0),
            16,
            104,
            CODE_WIDTH - 48,
            90,
            Some(window),
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (warning): {error}"))?;

    let button = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("BUTTON"),
            w!("Cancel"),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0),
            16,
            CODE_HEIGHT - 78,
            120,
            34,
            Some(window),
            Some(HMENU(CODE_CANCEL_ID as *mut _)),
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (cancel): {error}"))?;

    // The code is the point of the window: draw it large and bold.
    let big: HFONT = unsafe {
        CreateFontW(
            54,
            0,
            0,
            0,
            FW_BOLD.0 as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET,
            OUT_DEFAULT_PRECIS,
            CLIP_DEFAULT_PRECIS,
            ANTIALIASED_QUALITY,
            DEFAULT_PITCH.0 as u32,
            w!("Segoe UI"),
        )
    };
    let font = unsafe { GetStockObject(DEFAULT_GUI_FONT) };
    for (control, raw) in [
        (code_label, big.0),
        (warning_label, font.0),
        (button, font.0),
    ] {
        // SAFETY: both are child windows created above; WM_SETFONT is handled
        // synchronously by the control.
        unsafe {
            SendMessageW(
                control,
                WM_SETFONT,
                Some(WPARAM(raw as usize)),
                Some(LPARAM(1)),
            );
        }
    }

    let state = Box::new(CodeState { cancel });
    // SAFETY: the box is freed in WM_NCDESTROY, which this window owns.
    unsafe {
        SetWindowLongPtrW(window, GWLP_USERDATA, Box::into_raw(state) as isize);
    }
    unsafe {
        let _ = ShowWindow(window, SW_SHOWNORMAL);
    }

    slot.store(window.0 as isize, Ordering::SeqCst);
    let _ = ready.send(Ok(window.0 as isize));

    let mut message = MSG::default();
    loop {
        // SAFETY: `message` is writable; GetMessageW returns -1 on error and 0
        // on WM_QUIT, both ending the loop.
        let result = unsafe { GetMessageW(&mut message, None, 0, 0) };
        if result.0 == 0 || result.0 == -1 {
            break;
        }
        unsafe {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    slot.store(0, Ordering::SeqCst);
    Ok(())
}

/// SAFETY: called by Windows on the UI thread only.
unsafe extern "system" fn code_wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // SAFETY: GWLP_USERDATA holds the `CodeState` pointer set in
    // `run_code_window`, and is cleared in WM_NCDESTROY before the box is freed.
    let state = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) } as *mut CodeState;
    match msg {
        WM_COMMAND if !state.is_null() && (wp.0 & 0xFFFF) == CODE_CANCEL_ID => {
            // SAFETY: `state` is the live box for this window.
            unsafe { cancel_code(&*state) };
            let _ = unsafe { DestroyWindow(hwnd) };
            LRESULT(0)
        }
        WM_CLOSE => {
            if !state.is_null() {
                // Closing the code window is the same cancel.
                unsafe { cancel_code(&*state) };
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        WM_DESTROY => {
            unsafe { PostQuitMessage(0) };
            LRESULT(0)
        }
        WM_NCDESTROY => {
            if !state.is_null() {
                unsafe {
                    SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
                    drop(Box::from_raw(state));
                }
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
    }
}

/// SAFETY: `state` must be the live box for the calling window.
unsafe fn cancel_code(state: &CodeState) {
    let _ = state.cancel.send(());
}

const ALLOW_CLASS_NAME: PCWSTR = w!("JawnOSRemoteHelpAllow");
const ALLOW_BUTTON_ID: usize = 1;
const DENY_BUTTON_ID: usize = 2;
const ALLOW_WIDTH: i32 = 500;
const ALLOW_HEIGHT: i32 = 240;

struct AllowState {
    decision: UnboundedSender<bool>,
    answered: bool,
}

/// The customer's approval before anything is captured. It is a custom window
/// (not a message box) so the literal **Allow remote control** button is visible
/// and Deny is the default.
pub struct AllowWindow {
    hwnd: Arc<AtomicIsize>,
    _thread: JoinHandle<()>,
}

impl AllowWindow {
    /// Open the Allow/Deny window and return the channel its decision uses:
    /// `true` for Allow, `false` for Deny or a close.
    pub fn open(
        question: &str,
    ) -> Result<(Self, tokio::sync::mpsc::UnboundedReceiver<bool>), String> {
        let (decision, decision_rx) = tokio::sync::mpsc::unbounded_channel();
        let slot = Arc::new(AtomicIsize::new(0));
        let ready = std::sync::mpsc::channel::<Result<isize, String>>();
        let thread_slot = Arc::clone(&slot);
        let question = question.to_string();

        let thread = std::thread::Builder::new()
            .name("jawnos-help-allow".to_string())
            .spawn(move || {
                // SAFETY: the class and its children are created and destroyed on
                // this thread, which also pumps its messages.
                let outcome =
                    unsafe { run_allow_window(&question, decision, thread_slot, &ready.0) };
                if let Err(error) = outcome {
                    let _ = ready.0.send(Err(error));
                }
            })
            .map_err(|error| format!("start the allow window: {error}"))?;

        match ready.1.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(_)) => Ok((
                Self {
                    hwnd: slot,
                    _thread: thread,
                },
                decision_rx,
            )),
            Ok(Err(error)) => Err(format!("the allow window could not open: {error}")),
            Err(_) => Err("the allow window did not open within 5 s".to_string()),
        }
    }

    pub fn close(&self) {
        let hwnd = self.hwnd.load(Ordering::SeqCst);
        if hwnd == 0 {
            return;
        }
        // SAFETY: the handle was published by the UI thread.
        unsafe {
            let _ = PostMessageW(Some(HWND(hwnd as *mut _)), WM_CLOSE, WPARAM(0), LPARAM(0));
        }
    }
}

/// SAFETY: must run on the thread that owns the window and its message loop.
unsafe fn run_allow_window(
    question: &str,
    decision: UnboundedSender<bool>,
    slot: Arc<AtomicIsize>,
    ready: &std::sync::mpsc::Sender<Result<isize, String>>,
) -> Result<(), String> {
    let instance = unsafe { GetModuleHandleW(None) }
        .map(|module| HINSTANCE(module.0))
        .map_err(|error| format!("GetModuleHandleW: {error}"))?;

    let class = WNDCLASSW {
        style: WNDCLASS_STYLES(3),
        lpfnWndProc: Some(allow_wndproc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: instance,
        hIcon: Default::default(),
        hCursor: unsafe { LoadCursorW(None, IDC_ARROW) }.unwrap_or_default(),
        hbrBackground: unsafe { CreateSolidBrush(COLORREF(0x00F4F4F4)) },
        lpszMenuName: PCWSTR::null(),
        lpszClassName: ALLOW_CLASS_NAME,
    };
    // SAFETY: `class` is a fully initialised WNDCLASSW for the life of the call.
    if unsafe { RegisterClassW(&class) } == 0 {
        return Err("RegisterClassW failed".to_string());
    }

    let (screen_width, screen_height) =
        unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
    let x = ((screen_width - ALLOW_WIDTH) / 2).max(0);
    let y = ((screen_height - ALLOW_HEIGHT) / 3).max(0);

    let title = wide(crate::help::CODE_TITLE);
    let window = unsafe {
        CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_APPWINDOW,
            ALLOW_CLASS_NAME,
            PCWSTR(title.as_ptr()),
            WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
            x,
            y,
            ALLOW_WIDTH,
            ALLOW_HEIGHT,
            None,
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW: {error}"))?;

    let question_w = wide(question);
    let label = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("STATIC"),
            PCWSTR(question_w.as_ptr()),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0),
            16,
            20,
            ALLOW_WIDTH - 48,
            90,
            Some(window),
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (question): {error}"))?;

    let allow_w = wide(crate::help::ALLOW_BUTTON);
    let allow = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("BUTTON"),
            PCWSTR(allow_w.as_ptr()),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0),
            16,
            ALLOW_HEIGHT - 78,
            190,
            40,
            Some(window),
            Some(HMENU(ALLOW_BUTTON_ID as *mut _)),
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (allow): {error}"))?;

    let deny_w = wide(crate::help::DENY_BUTTON);
    let deny = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("BUTTON"),
            PCWSTR(deny_w.as_ptr()),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0 | BS_DEFPUSHBUTTON as u32),
            224,
            ALLOW_HEIGHT - 78,
            120,
            40,
            Some(window),
            Some(HMENU(DENY_BUTTON_ID as *mut _)),
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (deny): {error}"))?;

    let font = unsafe { GetStockObject(DEFAULT_GUI_FONT) };
    for control in [label, allow, deny] {
        // SAFETY: both are child windows created above; WM_SETFONT is handled
        // synchronously by the control.
        unsafe {
            SendMessageW(
                control,
                WM_SETFONT,
                Some(WPARAM(font.0 as usize)),
                Some(LPARAM(1)),
            );
        }
    }

    let state = Box::new(AllowState {
        decision,
        answered: false,
    });
    // SAFETY: the box is freed in WM_NCDESTROY, which this window owns.
    unsafe {
        SetWindowLongPtrW(window, GWLP_USERDATA, Box::into_raw(state) as isize);
    }
    unsafe {
        let _ = ShowWindow(window, SW_SHOWNORMAL);
    }

    slot.store(window.0 as isize, Ordering::SeqCst);
    let _ = ready.send(Ok(window.0 as isize));

    let mut message = MSG::default();
    loop {
        // SAFETY: `message` is writable; GetMessageW returns -1 on error and 0
        // on WM_QUIT, both ending the loop.
        let result = unsafe { GetMessageW(&mut message, None, 0, 0) };
        if result.0 == 0 || result.0 == -1 {
            break;
        }
        unsafe {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    slot.store(0, Ordering::SeqCst);
    Ok(())
}

/// SAFETY: called by Windows on the UI thread only.
unsafe extern "system" fn allow_wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // SAFETY: GWLP_USERDATA holds the `AllowState` pointer set in
    // `run_allow_window`, and is cleared in WM_NCDESTROY before the box is freed.
    let state = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) } as *mut AllowState;
    match msg {
        WM_COMMAND
            if !state.is_null()
                && matches!((wp.0 & 0xFFFF) as usize, ALLOW_BUTTON_ID | DENY_BUTTON_ID) =>
        {
            let allowed = ((wp.0 & 0xFFFF) as usize) == ALLOW_BUTTON_ID;
            // SAFETY: `state` is the live box for this window.
            unsafe { answer_allow(&mut *state, allowed) };
            let _ = unsafe { DestroyWindow(hwnd) };
            LRESULT(0)
        }
        WM_CLOSE => {
            if !state.is_null() {
                // The close box is Deny: nothing is shared.
                unsafe { answer_allow(&mut *state, false) };
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        WM_DESTROY => {
            unsafe { PostQuitMessage(0) };
            LRESULT(0)
        }
        WM_NCDESTROY => {
            if !state.is_null() {
                unsafe {
                    SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
                    drop(Box::from_raw(state));
                }
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
    }
}

/// SAFETY: `state` must be the live box for the calling window.
unsafe fn answer_allow(state: &mut AllowState, allowed: bool) {
    if !state.answered {
        state.answered = true;
        let _ = state.decision.send(allowed);
    }
}

// ------------------------------------------------------------- House branding

/// `COLORREF` from 8-bit channels: `0x00BBGGRR`.
fn rgb(red: u8, green: u8, blue: u8) -> u32 {
    ((blue as u32) << 16) | ((green as u32) << 8) | red as u32
}

fn hex_digit(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn hex_pair(high: u8, low: u8) -> Option<u8> {
    Some(hex_digit(high)? * 16 + hex_digit(low)?)
}

/// `#rrggbb` (or `#rgb`) from the viewer as a `COLORREF`. An empty or malformed
/// value keeps the neutral default, so branding never fails the session.
fn parse_colour(text: &str, fallback: u32) -> u32 {
    let text = text.trim().trim_start_matches('#');
    let bytes = text.as_bytes();
    let (red, green, blue) = match bytes.len() {
        6 => (
            hex_pair(bytes[0], bytes[1]),
            hex_pair(bytes[2], bytes[3]),
            hex_pair(bytes[4], bytes[5]),
        ),
        3 => (
            hex_digit(bytes[0]).map(|nibble| nibble * 17),
            hex_digit(bytes[1]).map(|nibble| nibble * 17),
            hex_digit(bytes[2]).map(|nibble| nibble * 17),
        ),
        _ => return fallback,
    };
    match (red, green, blue) {
        (Some(red), Some(green), Some(blue)) => rgb(red, green, blue),
        _ => fallback,
    }
}

/// `StretchDIBits` with `BI_RGB` reads 32-bit pixels as BGRA; the viewer sends
/// RGBA, so swap the red and blue bytes once on the copy.
fn rgba_to_bgra(mut rgba: Vec<u8>) -> Vec<u8> {
    for pixel in rgba.chunks_exact_mut(4) {
        pixel.swap(0, 2);
    }
    rgba
}

/// Decode the viewer's base64 RGBA mark and clamp it to the display box. A
/// malformed payload yields `None`: the panel simply has no logo.
fn decode_logo(logo: &crate::protocol::BrandLogo) -> Option<Logo> {
    if logo.w == 0 || logo.h == 0 || logo.w > 4096 || logo.h > 4096 {
        return None;
    }
    let expected = (logo.w as usize)
        .checked_mul(logo.h as usize)?
        .checked_mul(4)?;
    let encoded = logo.rgba.trim();
    let rgba = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(encoded))
        .ok()?;
    if rgba.len() != expected {
        return None;
    }
    let scale = (LOGO_MAX_HEIGHT as f64 / logo.h as f64)
        .min(LOGO_MAX_WIDTH as f64 / logo.w as f64)
        .min(1.0);
    let draw_w = ((logo.w as f64 * scale).round() as i32).max(1);
    let draw_h = ((logo.h as f64 * scale).round() as i32).max(1);
    Some(Logo {
        pixels: rgba_to_bgra(rgba),
        w: logo.w,
        h: logo.h,
        draw_w,
        draw_h,
    })
}

/// SAFETY: must run on the thread that owns the window and its message loop.
unsafe fn run_window(
    title: &str,
    waiting: &str,
    connected: &str,
    stop: UnboundedSender<()>,
    brand: Option<crate::protocol::Brand>,
    slot: Arc<AtomicIsize>,
    ready: &std::sync::mpsc::Sender<Result<isize, String>>,
) -> Result<(), String> {
    let instance = unsafe { GetModuleHandleW(None) }
        .map(|module| HINSTANCE(module.0))
        .map_err(|error| format!("GetModuleHandleW: {error}"))?;

    let theme = brand.as_ref().and_then(|brand| brand.theme.as_ref());
    let panel = theme.map_or(DEFAULT_PANEL, |theme| {
        parse_colour(&theme.panel, DEFAULT_PANEL)
    });
    let ink = theme.map_or(DEFAULT_INK, |theme| parse_colour(&theme.ink, DEFAULT_INK));
    let line = theme.map_or(DEFAULT_LINE, |theme| {
        parse_colour(&theme.line, DEFAULT_LINE)
    });
    let accent = theme.map_or(DEFAULT_ACCENT, |theme| {
        parse_colour(&theme.accent, DEFAULT_ACCENT)
    });

    // The House name titles the window when it has one; otherwise the session's.
    let house_name = brand
        .as_ref()
        .map(|brand| brand.name.trim())
        .filter(|name| !name.is_empty())
        .map(str::to_string);
    let window_title = house_name.as_deref().unwrap_or(title);
    let logo = brand
        .as_ref()
        .and_then(|brand| brand.logo.as_ref())
        .and_then(decode_logo);

    let class = WNDCLASSW {
        style: WNDCLASS_STYLES(3), // CS_HREDRAW | CS_VREDRAW
        lpfnWndProc: Some(wndproc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: instance,
        hIcon: Default::default(),
        hCursor: unsafe { LoadCursorW(None, IDC_ARROW) }.unwrap_or_default(),
        // The panel follows the House theme and can differ per session, so the
        // window class leaves the background to WM_ERASEBKGND/WM_PAINT.
        hbrBackground: Default::default(),
        lpszMenuName: PCWSTR::null(),
        lpszClassName: CLASS_NAME,
    };
    // SAFETY: `class` is a fully initialised WNDCLASSW for the life of the call.
    if unsafe { RegisterClassW(&class) } == 0 {
        return Err("RegisterClassW failed".to_string());
    }

    // The neutral panel keeps its old size. A House header adds a name line
    // and logo, and the first camera frame grows the window for the preview.
    let logo_height = logo.as_ref().map_or(0, |logo| logo.draw_h);
    let name_height = if house_name.is_some() { 24 } else { 0 };
    let header_height = if logo_height.max(name_height) > 0 {
        logo_height.max(name_height) + 8
    } else {
        0
    };
    let (status_y, status_height) = if header_height > 0 {
        (header_height + 4, 56)
    } else {
        (10, STATUS_HEIGHT)
    };
    let button_y = status_y + status_height + 6;
    let base_height = if header_height > 0 {
        button_y + BUTTON_HEIGHT + 14
    } else {
        HEIGHT
    };
    let preview_y = button_y + BUTTON_HEIGHT + 8;
    let preview_height = preview_y + PREVIEW_HEIGHT + 12;

    let (screen_width, screen_height) =
        unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
    let x = (screen_width - WIDTH - MARGIN).max(0);
    let y = MARGIN.min((screen_height - base_height - MARGIN).max(0));

    let title_w = wide(window_title);
    let window = unsafe {
        CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_APPWINDOW,
            CLASS_NAME,
            PCWSTR(title_w.as_ptr()),
            WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
            x,
            y,
            WIDTH,
            base_height,
            None,
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW: {error}"))?;

    let waiting_w = wide(waiting);
    let label = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("STATIC"),
            PCWSTR(waiting_w.as_ptr()),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0),
            14,
            status_y,
            WIDTH - 28,
            status_height,
            Some(window),
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (label): {error}"))?;

    // The House's own name, kept clear of the logo on the right of the header.
    let name_label = match house_name {
        Some(ref name) => {
            let name_w = wide(name);
            let logo_width = logo.as_ref().map_or(0, |logo| logo.draw_w);
            let width = (WIDTH - 28 - logo_width - 8).max(60);
            unsafe {
                CreateWindowExW(
                    WINDOW_EX_STYLE(0),
                    w!("STATIC"),
                    PCWSTR(name_w.as_ptr()),
                    WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0),
                    14,
                    8,
                    width,
                    24,
                    Some(window),
                    None,
                    Some(instance),
                    None,
                )
            }
            .map_err(|error| format!("CreateWindowExW (name): {error}"))?
        }
        None => HWND::default(),
    };

    let stop_button = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("BUTTON"),
            w!("Stop"),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0),
            14,
            button_y,
            BUTTON_WIDTH,
            BUTTON_HEIGHT,
            Some(window),
            Some(HMENU(STOP_BUTTON_ID as *mut _)),
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (stop button): {error}"))?;

    // Hide minimizes (the taskbar entry restores it); it never stops the session.
    let hide_button = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("BUTTON"),
            w!("Hide"),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0),
            14 + BUTTON_WIDTH + 8,
            button_y,
            BUTTON_WIDTH,
            BUTTON_HEIGHT,
            Some(window),
            Some(HMENU(HIDE_BUTTON_ID as *mut _)),
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (hide button): {error}"))?;

    // The stock UI font: an unstyled window would use the ancient system font.
    let font = unsafe { GetStockObject(DEFAULT_GUI_FONT) };
    for control in [label, name_label, stop_button, hide_button] {
        if control.0.is_null() {
            continue;
        }
        // SAFETY: each is a child window created above; WM_SETFONT is a query
        // the control handles synchronously.
        unsafe {
            SendMessageW(
                control,
                WM_SETFONT,
                Some(WPARAM(font.0 as usize)),
                Some(LPARAM(1)),
            );
        }
    }

    let state = Box::new(State {
        stop,
        label,
        waiting: waiting_w,
        connected: wide(connected),
        branded: brand.is_some(),
        ink,
        panel_brush: unsafe { CreateSolidBrush(COLORREF(panel)) },
        accent_brush: unsafe { CreateSolidBrush(COLORREF(accent)) },
        line_brush: unsafe { CreateSolidBrush(COLORREF(line)) },
        logo,
        camera: None,
        base_height,
        preview_height,
        preview_y,
        preview_shown: false,
    });
    // SAFETY: the box is freed in WM_NCDESTROY, which this window owns.
    unsafe {
        SetWindowLongPtrW(window, GWLP_USERDATA, Box::into_raw(state) as isize);
    }
    unsafe {
        let _ = ShowWindow(window, SW_SHOWNORMAL);
        // The theme may have arrived with the brand; repaint every child now
        // that the state (and its brushes) is reachable from the window.
        let _ = InvalidateRect(Some(window), None, true);
    }

    slot.store(window.0 as isize, Ordering::SeqCst);
    let _ = ready.send(Ok(window.0 as isize));

    let mut message = MSG::default();
    loop {
        // SAFETY: `message` is writable; GetMessageW returns -1 on error and 0
        // on WM_QUIT, both ending the loop.
        let result = unsafe { GetMessageW(&mut message, None, 0, 0) };
        if result.0 == 0 || result.0 == -1 {
            break;
        }
        unsafe {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    slot.store(0, Ordering::SeqCst);
    Ok(())
}

/// SAFETY: called by Windows on the UI thread only.
unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // SAFETY: GWLP_USERDATA holds the `State` pointer set in `run_window`, and
    // is cleared in WM_NCDESTROY before the box is freed.
    let state = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) } as *mut State;
    match msg {
        WM_COMMAND if !state.is_null() => match wp.0 & 0xFFFF {
            STOP_BUTTON_ID => {
                // SAFETY: `state` is the live box for this window.
                unsafe { press_stop(&*state) };
                // Destroying the window posts WM_DESTROY, which ends the loop.
                let _ = unsafe { DestroyWindow(hwnd) };
                LRESULT(0)
            }
            HIDE_BUTTON_ID => {
                // Minimize only: the session keeps running, and WS_EX_APPWINDOW
                // leaves the taskbar entry the customer restores it from.
                let _ = unsafe { ShowWindow(hwnd, SW_MINIMIZE) };
                LRESULT(0)
            }
            _ => unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
        },
        WM_LOCAL_CONNECTED | WM_LOCAL_WAITING if !state.is_null() => {
            // SAFETY: `state` is live and its strings outlive the call.
            let text = unsafe {
                if msg == WM_LOCAL_CONNECTED {
                    &(*state).connected
                } else {
                    &(*state).waiting
                }
            };
            let _ = unsafe { SetWindowTextW((*state).label, PCWSTR(text.as_ptr())) };
            LRESULT(0)
        }
        WM_LOCAL_CAMERA => {
            if state.is_null() {
                // The window is gone; the sender handed us the box, so free it.
                if lp.0 != 0 {
                    // SAFETY: as below; the pointer came from `set_camera_frame`.
                    unsafe { drop(Box::from_raw(lp.0 as *mut CameraFrame)) };
                }
                return LRESULT(0);
            }
            // SAFETY: `state` is live; the frame box is ours to own and free.
            unsafe {
                let state = &mut *state;
                state.camera = None;
                if lp.0 != 0 {
                    let frame = Box::from_raw(lp.0 as *mut CameraFrame);
                    let size = (frame.w as usize)
                        .checked_mul(frame.h as usize)
                        .and_then(|pixels| pixels.checked_mul(4));
                    if frame.w > 0 && frame.h > 0 && size == Some(frame.pixels.len()) {
                        state.camera = Some(frame);
                    }
                }
                if state.camera.is_some() && !state.preview_shown {
                    let _ = SetWindowPos(
                        hwnd,
                        None,
                        0,
                        0,
                        WIDTH,
                        state.preview_height,
                        SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE,
                    );
                    state.preview_shown = true;
                }
                let _ = InvalidateRect(Some(hwnd), None, true);
            }
            LRESULT(0)
        }
        WM_LOCAL_CAMERA_CLEAR => {
            if !state.is_null() {
                // SAFETY: `state` is live for this window; nothing to free here.
                unsafe {
                    let state = &mut *state;
                    state.camera = None;
                    if state.preview_shown {
                        let _ = SetWindowPos(
                            hwnd,
                            None,
                            0,
                            0,
                            WIDTH,
                            state.base_height,
                            SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE,
                        );
                        state.preview_shown = false;
                    }
                    let _ = InvalidateRect(Some(hwnd), None, true);
                }
            }
            LRESULT(0)
        }
        WM_ERASEBKGND => {
            if state.is_null() {
                return unsafe { DefWindowProcW(hwnd, msg, wp, lp) };
            }
            // SAFETY: `state` is live and its brush outlives the call.
            unsafe {
                let hdc = HDC(wp.0 as *mut _);
                let mut client = RECT::default();
                let _ = GetClientRect(hwnd, &mut client);
                let _ = FillRect(hdc, &client, (*state).panel_brush);
            }
            LRESULT(1)
        }
        WM_PAINT => {
            // SAFETY: BeginPaint/EndPaint bracket the drawing, and `state` is
            // live whenever the window is.
            unsafe {
                let mut paint = PAINTSTRUCT::default();
                let hdc = BeginPaint(hwnd, &mut paint);
                if !state.is_null() {
                    paint_state(hdc, hwnd, &*state);
                }
                let _ = EndPaint(hwnd, &paint);
            }
            LRESULT(0)
        }
        WM_CTLCOLORSTATIC if !state.is_null() => {
            // The static lines sit on the House panel, in the House ink. An
            // unbranded window keeps its original system colours.
            // SAFETY: `state` is live and the HDC belongs to the control.
            unsafe {
                let state = &*state;
                if !state.branded {
                    return DefWindowProcW(hwnd, msg, wp, lp);
                }
                let hdc = HDC(wp.0 as *mut _);
                let _ = SetTextColor(hdc, COLORREF(state.ink));
                let _ = SetBkMode(hdc, TRANSPARENT);
                LRESULT(state.panel_brush.0 as isize)
            }
        }
        WM_CLOSE => {
            if !state.is_null() {
                // The title-bar close is the same local stop.
                unsafe { press_stop(&*state) };
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        WM_DESTROY => {
            unsafe { PostQuitMessage(0) };
            LRESULT(0)
        }
        WM_NCDESTROY => {
            if !state.is_null() {
                // SAFETY: this window owns the state box and its GDI objects.
                unsafe {
                    let _ = SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
                    let state = Box::from_raw(state);
                    for brush in [state.panel_brush, state.accent_brush, state.line_brush] {
                        let _ = DeleteObject(HGDIOBJ(brush.0));
                    }
                    drop(state);
                }
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
    }
}

/// Paint the House panel, its accent strip, the logo and the camera preview.
///
/// SAFETY: `hdc` must be inside a BeginPaint/EndPaint bracket for `hwnd`.
unsafe fn paint_state(hdc: HDC, hwnd: HWND, state: &State) {
    let mut client = RECT::default();
    let _ = unsafe { GetClientRect(hwnd, &mut client) };
    let _ = unsafe { FillRect(hdc, &client, state.panel_brush) };

    // Slim House accent strip across the top; only a branded panel wears it.
    if state.branded {
        let strip = RECT {
            left: 0,
            top: 0,
            right: client.right,
            bottom: 4,
        };
        let _ = unsafe { FillRect(hdc, &strip, state.accent_brush) };
    }

    if let Some(logo) = state.logo.as_ref() {
        let x = (client.right - 14 - logo.draw_w).max(0);
        unsafe {
            draw_pixels(
                hdc,
                x,
                8,
                logo.draw_w,
                logo.draw_h,
                &logo.pixels,
                logo.w,
                logo.h,
            );
        }
    }

    if let Some(camera) = state.camera.as_ref() {
        // A hairline in the theme `line` separates the status from the preview.
        let rule = RECT {
            left: 14,
            top: state.preview_y - 4,
            right: client.right - 14,
            bottom: state.preview_y - 3,
        };
        let _ = unsafe { FillRect(hdc, &rule, state.line_brush) };
        let x = ((client.right - PREVIEW_WIDTH) / 2).max(0);
        unsafe {
            draw_pixels(
                hdc,
                x,
                state.preview_y,
                PREVIEW_WIDTH,
                PREVIEW_HEIGHT,
                &camera.pixels,
                camera.w,
                camera.h,
            );
        }
    }
}

/// Stretch top-down 32-bit BGRA into the destination rectangle.
///
/// SAFETY: `hdc` must be a valid device context and `pixels` must hold at least
/// `w * h * 4` bytes (both callers check this before calling).
unsafe fn draw_pixels(
    hdc: HDC,
    x: i32,
    y: i32,
    draw_w: i32,
    draw_h: i32,
    pixels: &[u8],
    w: u32,
    h: u32,
) {
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w as i32,
            // Negative height: the viewer's rows are top-down.
            biHeight: -(h as i32),
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        bmiColors: [Default::default()],
    };
    let _ = unsafe {
        StretchDIBits(
            hdc,
            x,
            y,
            draw_w,
            draw_h,
            0,
            0,
            w as i32,
            h as i32,
            Some(pixels.as_ptr().cast()),
            &info,
            DIB_RGB_COLORS,
            SRCCOPY,
        )
    };
}

/// SAFETY: `state` must be the live box for the calling window.
unsafe fn press_stop(state: &State) {
    // Unbounded, so this never blocks the UI thread; a second press before the
    // loop drains is harmless.
    let _ = state.stop.send(());
}
