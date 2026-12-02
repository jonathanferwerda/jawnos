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

use tokio::sync::mpsc::UnboundedSender;
use windows::Win32::Foundation::{COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    ANTIALIASED_QUALITY, CLIP_DEFAULT_PRECIS, CreateFontW, CreateSolidBrush, DEFAULT_CHARSET,
    DEFAULT_GUI_FONT, DEFAULT_PITCH, FW_BOLD, GetStockObject, HFONT, OUT_DEFAULT_PRECIS,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    BS_DEFPUSHBUTTON, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
    GWLP_USERDATA, GetMessageW, GetSystemMetrics, GetWindowLongPtrW, HMENU, IDC_ARROW, IDYES,
    LoadCursorW, MB_DEFBUTTON2, MB_ICONERROR, MB_ICONWARNING, MB_OK, MB_SETFOREGROUND, MB_TOPMOST,
    MB_YESNO, MSG, MessageBoxW, PostMessageW, PostQuitMessage, RegisterClassW, SM_CXSCREEN,
    SM_CYSCREEN, SW_SHOWNORMAL, SendMessageW, SetWindowLongPtrW, SetWindowTextW, ShowWindow,
    TranslateMessage, WINDOW_EX_STYLE, WINDOW_STYLE, WM_APP, WM_CLOSE, WM_COMMAND, WM_DESTROY,
    WM_NCDESTROY, WM_SETFONT, WNDCLASS_STYLES, WNDCLASSW, WS_CAPTION, WS_CHILD, WS_EX_APPWINDOW,
    WS_EX_TOPMOST, WS_OVERLAPPED, WS_SYSMENU, WS_TABSTOP, WS_VISIBLE,
};
use windows::core::{PCWSTR, w};

use crate::consent::wide;

const CLASS_NAME: PCWSTR = w!("JawnOSRemoteSessionIndicator");
/// The Stop button's child id (`WM_COMMAND`'s low word).
const STOP_BUTTON_ID: usize = 1;
/// The indicator tells its window procedure the state changed.
const WM_LOCAL_CONNECTED: u32 = WM_APP + 1;
const WM_LOCAL_WAITING: u32 = WM_APP + 2;

const WIDTH: i32 = 360;
const HEIGHT: i32 = 158;
const MARGIN: i32 = 24;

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

/// The window's state, owned by the UI thread and reached through
/// `GWLP_USERDATA`.
struct State {
    stop: UnboundedSender<()>,
    label: HWND,
    /// Both lines are built before the window shows, so a state change is one
    /// `SetWindowTextW`.
    waiting: Vec<u16>,
    connected: Vec<u16>,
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
                    run_window(&title, &waiting, &connected, stop, thread_slot, &ready.0)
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

/// SAFETY: must run on the thread that owns the window and its message loop.
unsafe fn run_window(
    title: &str,
    waiting: &str,
    connected: &str,
    stop: UnboundedSender<()>,
    slot: Arc<AtomicIsize>,
    ready: &std::sync::mpsc::Sender<Result<isize, String>>,
) -> Result<(), String> {
    let instance = unsafe { GetModuleHandleW(None) }
        .map(|module| HINSTANCE(module.0))
        .map_err(|error| format!("GetModuleHandleW: {error}"))?;

    let class = WNDCLASSW {
        style: WNDCLASS_STYLES(3), // CS_HREDRAW | CS_VREDRAW
        lpfnWndProc: Some(wndproc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: instance,
        hIcon: Default::default(),
        hCursor: unsafe { LoadCursorW(None, IDC_ARROW) }.unwrap_or_default(),
        hbrBackground: unsafe { CreateSolidBrush(COLORREF(0x00F4F4F4)) },
        lpszMenuName: PCWSTR::null(),
        lpszClassName: CLASS_NAME,
    };
    // SAFETY: `class` is a fully initialised WNDCLASSW for the life of the call.
    if unsafe { RegisterClassW(&class) } == 0 {
        return Err("RegisterClassW failed".to_string());
    }

    let (screen_width, screen_height) =
        unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
    let x = (screen_width - WIDTH - MARGIN).max(0);
    let y = MARGIN.min((screen_height - HEIGHT - MARGIN).max(0));

    let title_w = wide(title);
    let window = unsafe {
        CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_APPWINDOW,
            CLASS_NAME,
            PCWSTR(title_w.as_ptr()),
            WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
            x,
            y,
            WIDTH,
            HEIGHT,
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
            10,
            WIDTH - 28,
            70,
            Some(window),
            None,
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (label): {error}"))?;

    let button = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("BUTTON"),
            w!("Stop"),
            WINDOW_STYLE(WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0),
            14,
            86,
            104,
            32,
            Some(window),
            Some(HMENU(STOP_BUTTON_ID as *mut _)),
            Some(instance),
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW (stop button): {error}"))?;

    // The stock UI font: an unstyled window would use the ancient system font.
    let font = unsafe { GetStockObject(DEFAULT_GUI_FONT) };
    for control in [label, button] {
        // SAFETY: both are child windows created above; WM_SETFONT is a query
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
unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // SAFETY: GWLP_USERDATA holds the `State` pointer set in `run_window`, and
    // is cleared in WM_NCDESTROY before the box is freed.
    let state = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) } as *mut State;
    match msg {
        WM_COMMAND if !state.is_null() && (wp.0 & 0xFFFF) == STOP_BUTTON_ID => {
            // SAFETY: `state` is the live box for this window.
            unsafe { press_stop(&*state) };
            // Destroying the window posts WM_DESTROY, which ends the loop.
            let _ = unsafe { DestroyWindow(hwnd) };
            LRESULT(0)
        }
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
unsafe fn press_stop(state: &State) {
    // Unbounded, so this never blocks the UI thread; a second press before the
    // loop drains is harmless.
    let _ = state.stop.send(());
}
