//! Text clipboard for the v1 endpoint (protocol §5).
//!
//! The wire is plain JSON: a `clipboard_get` answers
//! `{"type":"clipboard","kind":"text","text":…}`, and an explicit
//! `clipboard_set`/`paste` carries `s`. This module owns the platform-neutral
//! half — validation, the reply frames and the paste ordering — so a Linux host
//! can test it with a fake backend. The Win32 half is behind `cfg(windows)`.
//!
//! v1 is text-only. An image clipboard is reported as such instead of being
//! silently ignored; the agent never advertises an image it cannot carry.

use std::time::Duration;

use serde_json::{Value, json};

use crate::inject::InputSink;
use crate::protocol::{BatchError, ClipboardKind, Flag, InputEvent, parse_batch};

/// The protocol sets no text cap (only the 4 MiB image cap). A text clip larger
/// than this is refused rather than shipped over a data channel.
pub const MAX_CLIPBOARD_TEXT_BYTES: usize = 1024 * 1024;

/// §5: after writing the clipboard, wait 50–80 ms for the selection owner.
pub const PASTE_DELAY: Duration = Duration::from_millis(60);

pub const UNAVAILABLE_MESSAGE: &str = "the clipboard is not available on this host";
pub const IMAGE_MESSAGE: &str = "image clipboard is not available in this build";
pub const TOO_LARGE_MESSAGE: &str = "clipboard text exceeds 1048576 bytes";
pub const READ_TOO_LARGE_MESSAGE: &str = "the clipboard text is too large to bring over";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClipboardError {
    /// No clipboard service in this build (the Linux test harness).
    Unavailable,
    /// The clipboard holds an image, which v1 does not carry.
    Image,
    /// The text is over [`MAX_CLIPBOARD_TEXT_BYTES`].
    TooLarge,
    /// The platform refused the operation.
    Failed,
}

impl ClipboardError {
    /// The text of a `clipboard_get` error reply.
    pub fn read_message(&self) -> &'static str {
        match self {
            Self::Unavailable => UNAVAILABLE_MESSAGE,
            Self::Image => IMAGE_MESSAGE,
            Self::TooLarge => READ_TOO_LARGE_MESSAGE,
            Self::Failed => "the clipboard could not be read",
        }
    }

    /// The error frame for a write that could not happen.
    fn write_reply(&self) -> Value {
        match self {
            Self::TooLarge => too_large(TOO_LARGE_MESSAGE),
            Self::Failed => json!({
                "type": "error",
                "code": "internal",
                "message": "the clipboard could not be written",
            }),
            Self::Unavailable => unsupported(UNAVAILABLE_MESSAGE),
            Self::Image => unsupported(IMAGE_MESSAGE),
        }
    }
}

/// The platform clipboard, in the small shape dispatch needs. Kept as a trait so
/// dispatch, the size cap and the paste ordering are testable on any host.
pub trait ClipboardBackend {
    fn read_text(&mut self) -> Result<String, ClipboardError>;
    fn write_text(&mut self, text: &str) -> Result<(), ClipboardError>;
}

/// The pause between writing the clipboard and sending Ctrl+V. A trait so the
/// paste test records the wait instead of taking it.
pub trait Sleeper {
    fn wait(&mut self, duration: Duration);
}

pub struct ThreadSleeper;

impl Sleeper for ThreadSleeper {
    fn wait(&mut self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

/// Reject text over the cap before it reaches the platform.
pub fn check_text(text: &str) -> Result<(), ClipboardError> {
    if text.len() > MAX_CLIPBOARD_TEXT_BYTES {
        Err(ClipboardError::TooLarge)
    } else {
        Ok(())
    }
}

fn text_reply(text: &str) -> Value {
    json!({"type": "clipboard", "kind": "text", "text": text})
}

fn clipboard_error(message: &str) -> Value {
    json!({"type": "clipboard", "kind": "error", "error": message})
}

fn unsupported(message: &str) -> Value {
    json!({"type": "error", "code": "unsupported", "message": message})
}

fn too_large(message: &str) -> Value {
    json!({"type": "error", "code": "too_large", "message": message})
}

/// Movement, buttons, wheel, key and text are the events §7 yields. `release`
/// and the clipboard events are not injection and always run.
fn is_injection(event: &InputEvent) -> bool {
    matches!(
        event,
        InputEvent::Move { .. }
            | InputEvent::MoveRel { .. }
            | InputEvent::Button { .. }
            | InputEvent::Wheel { .. }
            | InputEvent::Key { .. }
            | InputEvent::Type { .. }
    )
}

/// The exact Ctrl+V an explicit paste sends, through the ordinary injector.
pub fn paste_events() -> [InputEvent; 4] {
    [
        InputEvent::Key {
            k: "Control_L".to_string(),
            d: Some(Flag(true)),
        },
        InputEvent::Key {
            k: "v".to_string(),
            d: Some(Flag(true)),
        },
        InputEvent::Key {
            k: "v".to_string(),
            d: Some(Flag(false)),
        },
        InputEvent::Key {
            k: "Control_L".to_string(),
            d: Some(Flag(false)),
        },
    ]
}

fn inject_paste(injector: &mut dyn InputSink) {
    // If a step stops halfway, the guard still lifts what this session holds.
    // A complete tap holds nothing, so the ordinary case is a no-op.
    struct ReleaseOnDrop<'a>(&'a mut dyn InputSink);
    impl Drop for ReleaseOnDrop<'_> {
        fn drop(&mut self) {
            self.0.release();
        }
    }

    let guard = ReleaseOnDrop(injector);
    for event in paste_events() {
        guard.0.apply(&event);
    }
}

/// Parse one input batch and apply it, returning the JSON replies it needs.
///
/// `yield_local` is §7: while the local person is using the pointer or
/// keyboard the agent does not inject. It first lifts whatever the session
/// already holds, so a button or key the viewer pressed cannot stay down under
/// the person's own pointer. It still reads/writes the clipboard (setting it is
/// not injection); a paste still writes the text, only its Ctrl+V is skipped.
pub fn dispatch_batch(
    text: &str,
    clipboard: &mut dyn ClipboardBackend,
    sleeper: &mut dyn Sleeper,
    injector: &mut dyn InputSink,
    yield_local: bool,
) -> Vec<Value> {
    match parse_batch(text) {
        Ok(events) => dispatch_events(&events, clipboard, sleeper, injector, yield_local),
        Err(BatchError::TooLarge) | Err(BatchError::TooManyEvents) => {
            vec![too_large("input batch rejected")]
        }
        Err(BatchError::Malformed) => vec![json!({
            "type": "error",
            "code": "internal",
            "message": "malformed input batch",
        })],
        Err(BatchError::NotInput) => Vec::new(),
    }
}

fn dispatch_events(
    events: &[InputEvent],
    clipboard: &mut dyn ClipboardBackend,
    sleeper: &mut dyn Sleeper,
    injector: &mut dyn InputSink,
    yield_local: bool,
) -> Vec<Value> {
    // §7: local activity wins. Lift what this session already holds before
    // dropping the incoming events. A no-op when nothing is held.
    if yield_local {
        injector.release();
    }

    let mut replies = Vec::new();
    for event in events {
        match event {
            InputEvent::ClipboardGet => {
                replies.push(match clipboard.read_text() {
                    Ok(text) if text.len() > MAX_CLIPBOARD_TEXT_BYTES => {
                        clipboard_error(READ_TOO_LARGE_MESSAGE)
                    }
                    Ok(text) => text_reply(&text),
                    Err(error) => clipboard_error(error.read_message()),
                });
            }
            InputEvent::ClipboardSet { kind, s, .. } => match kind {
                ClipboardKind::Image => replies.push(unsupported(IMAGE_MESSAGE)),
                ClipboardKind::Text => {
                    write_text(s.as_deref(), clipboard, &mut replies);
                }
            },
            InputEvent::Paste { kind, s, .. } => match kind {
                ClipboardKind::Image => replies.push(unsupported(IMAGE_MESSAGE)),
                ClipboardKind::Text => {
                    if write_text(s.as_deref(), clipboard, &mut replies) {
                        sleeper.wait(PASTE_DELAY);
                        if !yield_local {
                            inject_paste(injector);
                        }
                    }
                }
            },
            _ => {
                if !yield_local || !is_injection(event) {
                    injector.apply(event);
                }
            }
        }
    }
    replies
}

/// Write a text clip. Returns true when the clipboard now holds the text; a
/// missing, oversized or refused clip pushes its error and returns false.
fn write_text(
    text: Option<&str>,
    clipboard: &mut dyn ClipboardBackend,
    replies: &mut Vec<Value>,
) -> bool {
    let Some(text) = text else {
        replies.push(unsupported("clipboard text is missing"));
        return false;
    };
    if check_text(text).is_err() {
        replies.push(too_large(TOO_LARGE_MESSAGE));
        return false;
    }
    match clipboard.write_text(text) {
        Ok(()) => true,
        Err(error) => {
            replies.push(error.write_reply());
            false
        }
    }
}

/// The build's clipboard. Off Windows there is no Win32 clipboard to call, so
/// the stub reports it unavailable instead of pretending the cap works.
#[cfg(not(windows))]
pub struct UnavailableClipboard;

#[cfg(not(windows))]
impl ClipboardBackend for UnavailableClipboard {
    fn read_text(&mut self) -> Result<String, ClipboardError> {
        Err(ClipboardError::Unavailable)
    }

    fn write_text(&mut self, _text: &str) -> Result<(), ClipboardError> {
        Err(ClipboardError::Unavailable)
    }
}

#[cfg(windows)]
pub use win32::WindowsClipboard;

#[cfg(windows)]
pub fn platform() -> Box<dyn ClipboardBackend> {
    Box::new(WindowsClipboard)
}

#[cfg(not(windows))]
pub fn platform() -> Box<dyn ClipboardBackend> {
    Box::new(UnavailableClipboard)
}

#[cfg(windows)]
mod win32 {
    use std::mem::size_of;
    use std::ptr;

    use windows::Win32::Foundation::{GlobalFree, HANDLE, HGLOBAL};
    use windows::Win32::System::DataExchange::{
        CloseClipboard, EmptyClipboard, GetClipboardData, IsClipboardFormatAvailable,
        OpenClipboard, SetClipboardData,
    };
    use windows::Win32::System::Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock};
    use windows::Win32::System::Ole::{CF_BITMAP, CF_DIB, CF_UNICODETEXT};

    use super::{ClipboardBackend, ClipboardError, MAX_CLIPBOARD_TEXT_BYTES, check_text};

    pub struct WindowsClipboard;

    impl ClipboardBackend for WindowsClipboard {
        fn read_text(&mut self) -> Result<String, ClipboardError> {
            // SAFETY: the clipboard is opened for this call and closed before
            // returning. The HGLOBAL from GetClipboardData is owned by the
            // system; it is locked for the copy and unlocked immediately.
            unsafe {
                OpenClipboard(None).map_err(|_| ClipboardError::Unavailable)?;
                let result = read_open_clipboard();
                let _ = CloseClipboard();
                result
            }
        }

        fn write_text(&mut self, text: &str) -> Result<(), ClipboardError> {
            check_text(text)?;
            let mut units: Vec<u16> = text.encode_utf16().collect();
            units.push(0);
            let bytes = units.len() * size_of::<u16>();
            // SAFETY: the clipboard is opened for this call and closed before
            // returning. The GMEM_MOVEABLE block is filled while locked, then
            // handed to the clipboard, which takes ownership on success.
            unsafe {
                OpenClipboard(None).map_err(|_| ClipboardError::Unavailable)?;
                let result = write_open_clipboard(&units, bytes);
                let _ = CloseClipboard();
                result
            }
        }
    }

    unsafe fn read_open_clipboard() -> Result<String, ClipboardError> {
        let format = u32::from(CF_UNICODETEXT.0);
        // SAFETY: the caller opened the clipboard for this call.
        if unsafe { IsClipboardFormatAvailable(format) }.is_err() {
            // SAFETY: the caller opened the clipboard for this call.
            let has_image = unsafe { IsClipboardFormatAvailable(u32::from(CF_DIB.0)) }.is_ok()
                // SAFETY: the caller opened the clipboard for this call.
                || unsafe { IsClipboardFormatAvailable(u32::from(CF_BITMAP.0)) }.is_ok();
            return Err(if has_image {
                ClipboardError::Image
            } else {
                ClipboardError::Unavailable
            });
        }
        // SAFETY: the clipboard is open (caller) and holds CF_UNICODETEXT.
        let handle =
            unsafe { GetClipboardData(format) }.map_err(|_| ClipboardError::Unavailable)?;
        // SAFETY: the handle is a global memory handle from the clipboard.
        let global = HGLOBAL(handle.0);
        // SAFETY: the handle is a global memory handle from the clipboard.
        let ptr = unsafe { GlobalLock(global) };
        if ptr.is_null() {
            return Err(ClipboardError::Unavailable);
        }
        // SAFETY: the locked block is a NUL-terminated UTF-16 string owned by
        // the clipboard; the copy stops at the cap or the terminator.
        let text = unsafe { read_utf16(ptr as *const u16) };
        // SAFETY: the same handle that was locked.
        let _ = unsafe { GlobalUnlock(global) };
        text
    }

    unsafe fn read_utf16(ptr: *const u16) -> Result<String, ClipboardError> {
        // Two UTF-16 units per text byte is a safe upper bound; the byte length
        // is checked again after conversion.
        let limit = MAX_CLIPBOARD_TEXT_BYTES;
        let mut len = 0usize;
        while len <= limit {
            // SAFETY: the caller holds a lock on a NUL-terminated string.
            if unsafe { *ptr.add(len) } == 0 {
                // SAFETY: the caller holds a lock on a NUL-terminated string.
                let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
                let text = String::from_utf16_lossy(slice);
                return check_text(&text).map(|()| text);
            }
            len += 1;
        }
        Err(ClipboardError::TooLarge)
    }

    unsafe fn write_open_clipboard(units: &[u16], bytes: usize) -> Result<(), ClipboardError> {
        // The block's owner is the clipboard after SetClipboardData.
        // SAFETY: the clipboard is open (caller).
        unsafe { EmptyClipboard() }.map_err(|_| ClipboardError::Unavailable)?;
        // SAFETY: GMEM_MOVEABLE for the requested byte size.
        let global = unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes) }
            .map_err(|_| ClipboardError::Unavailable)?;
        // SAFETY: the fresh block is not yet shared with the clipboard.
        let ptr = unsafe { GlobalLock(global) };
        if ptr.is_null() {
            // SAFETY: this handle came from GlobalAlloc and was not handed on.
            let _ = unsafe { GlobalFree(Some(global)) };
            return Err(ClipboardError::Unavailable);
        }
        // SAFETY: the locked block is at least `bytes` long and `units`
        // encodes exactly that many bytes including the NUL.
        unsafe { ptr::copy_nonoverlapping(units.as_ptr(), ptr as *mut u16, units.len()) };
        // SAFETY: the same handle that was locked.
        let _ = unsafe { GlobalUnlock(global) };
        let format = u32::from(CF_UNICODETEXT.0);
        // SAFETY: ownership of the block passes to the clipboard on success.
        match unsafe { SetClipboardData(format, Some(HANDLE(global.0))) } {
            Ok(_) => Ok(()),
            Err(_) => {
                // SAFETY: the clipboard did not take ownership, so free it.
                let _ = unsafe { GlobalFree(Some(global)) };
                Err(ClipboardError::Unavailable)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::rc::Rc;

    type Log = Rc<RefCell<Vec<String>>>;

    struct FakeClipboard {
        log: Log,
        read: Result<String, ClipboardError>,
    }

    impl ClipboardBackend for FakeClipboard {
        fn read_text(&mut self) -> Result<String, ClipboardError> {
            self.log.borrow_mut().push("clipboard.read".to_string());
            self.read.clone()
        }

        fn write_text(&mut self, text: &str) -> Result<(), ClipboardError> {
            self.log
                .borrow_mut()
                .push(format!("clipboard.write:{text}"));
            Ok(())
        }
    }

    struct FakeSleeper {
        log: Log,
    }

    impl Sleeper for FakeSleeper {
        fn wait(&mut self, duration: Duration) {
            self.log
                .borrow_mut()
                .push(format!("sleep:{}ms", duration.as_millis()));
        }
    }

    struct FakeInjector {
        log: Log,
    }

    impl InputSink for FakeInjector {
        fn apply(&mut self, event: &InputEvent) {
            let name = match event {
                InputEvent::Move { .. } => "move".to_string(),
                InputEvent::MoveRel { .. } => "move_rel".to_string(),
                InputEvent::Button { .. } => "button".to_string(),
                InputEvent::Wheel { .. } => "wheel".to_string(),
                InputEvent::Key { k, d } => format!(
                    "key:{k}:{}",
                    match d {
                        Some(Flag(true)) => "down",
                        Some(Flag(false)) => "up",
                        None => "tap",
                    }
                ),
                InputEvent::Type { .. } => "type".to_string(),
                InputEvent::Release => "release".to_string(),
                InputEvent::ClipboardGet => "clipboard_get".to_string(),
                InputEvent::ClipboardSet { .. } => "clipboard_set".to_string(),
                InputEvent::Paste { .. } => "paste".to_string(),
            };
            self.log.borrow_mut().push(format!("inject:{name}"));
        }

        fn release(&mut self) {
            self.log.borrow_mut().push("inject:release".to_string());
        }
    }

    struct Harness {
        log: Log,
        clipboard: FakeClipboard,
        sleeper: FakeSleeper,
        injector: FakeInjector,
    }

    impl Harness {
        fn new(read: Result<String, ClipboardError>) -> Self {
            let log = Rc::new(RefCell::new(Vec::new()));
            Self {
                clipboard: FakeClipboard {
                    log: log.clone(),
                    read,
                },
                sleeper: FakeSleeper { log: log.clone() },
                injector: FakeInjector { log: log.clone() },
                log,
            }
        }

        fn dispatch(&mut self, events: &str, yield_local: bool) -> Vec<Value> {
            dispatch_batch(
                events,
                &mut self.clipboard,
                &mut self.sleeper,
                &mut self.injector,
                yield_local,
            )
        }

        fn log(&self) -> Vec<String> {
            self.log.borrow().clone()
        }
    }

    #[test]
    fn the_cap_is_one_mebibyte() {
        assert_eq!(MAX_CLIPBOARD_TEXT_BYTES, 1024 * 1024);
        assert!(check_text(&"a".repeat(MAX_CLIPBOARD_TEXT_BYTES)).is_ok());
        assert_eq!(
            check_text(&"a".repeat(MAX_CLIPBOARD_TEXT_BYTES + 1)),
            Err(ClipboardError::TooLarge)
        );
    }

    #[test]
    fn a_text_read_is_returned_verbatim() {
        let mut harness = Harness::new(Ok("hello from the agent".to_string()));
        let replies = harness.dispatch(
            r#"{"type":"input","events":[{"t":"clipboard_get"}]}"#,
            false,
        );
        assert_eq!(
            replies,
            vec![json!({
                "type": "clipboard",
                "kind": "text",
                "text": "hello from the agent",
            })]
        );
    }

    #[test]
    fn a_text_set_reaches_the_backend_with_no_reply() {
        let mut harness = Harness::new(Err(ClipboardError::Unavailable));
        let replies = harness.dispatch(
            r#"{"type":"input","events":[{"t":"clipboard_set","kind":"text","s":"copied"}]}"#,
            false,
        );
        assert!(replies.is_empty(), "{replies:?}");
        assert_eq!(harness.log(), vec!["clipboard.write:copied"]);
    }

    #[test]
    fn paste_writes_then_waits_then_presses_ctrl_v() {
        let mut harness = Harness::new(Err(ClipboardError::Unavailable));
        let replies = harness.dispatch(
            r#"{"type":"input","events":[{"t":"paste","kind":"text","s":"paste me"}]}"#,
            false,
        );
        assert!(replies.is_empty(), "{replies:?}");
        assert_eq!(
            harness.log(),
            vec![
                "clipboard.write:paste me",
                "sleep:60ms",
                "inject:key:Control_L:down",
                "inject:key:v:down",
                "inject:key:v:up",
                "inject:key:Control_L:up",
                "inject:release",
            ]
        );
    }

    #[test]
    fn an_image_clipboard_reports_the_image_error() {
        let mut harness = Harness::new(Err(ClipboardError::Image));
        let get = harness.dispatch(
            r#"{"type":"input","events":[{"t":"clipboard_get"}]}"#,
            false,
        );
        assert_eq!(
            get,
            vec![json!({
                "type": "clipboard",
                "kind": "error",
                "error": IMAGE_MESSAGE,
            })]
        );

        let set = harness.dispatch(
            r#"{"type":"input","events":[{"t":"clipboard_set","kind":"image","data":"AAAA","mime":"image/png"}]}"#,
            false,
        );
        assert_eq!(set, vec![unsupported(IMAGE_MESSAGE)]);

        let paste = harness.dispatch(
            r#"{"type":"input","events":[{"t":"paste","kind":"image","data":"AAAA","mime":"image/png"}]}"#,
            false,
        );
        assert_eq!(paste, vec![unsupported(IMAGE_MESSAGE)]);
    }

    #[test]
    fn oversized_text_is_refused_on_a_set_and_on_a_read() {
        // The wire's 64 KiB input-batch cap binds before this 1 MiB text cap, so
        // the set path is exercised at dispatch level; a reader still defends
        // against an oversized clipboard that the platform returned.
        let big = "a".repeat(MAX_CLIPBOARD_TEXT_BYTES + 1);
        let mut harness = Harness::new(Err(ClipboardError::Unavailable));
        let replies = dispatch_events(
            &[InputEvent::ClipboardSet {
                kind: ClipboardKind::Text,
                s: Some(big.clone()),
                data: None,
                mime: None,
            }],
            &mut harness.clipboard,
            &mut harness.sleeper,
            &mut harness.injector,
            false,
        );
        assert_eq!(replies, vec![too_large(TOO_LARGE_MESSAGE)]);
        assert!(harness.log().is_empty());

        let mut harness = Harness::new(Ok(big));
        let replies = harness.dispatch(
            r#"{"type":"input","events":[{"t":"clipboard_get"}]}"#,
            false,
        );
        assert_eq!(
            replies,
            vec![json!({
                "type": "clipboard",
                "kind": "error",
                "error": READ_TOO_LARGE_MESSAGE,
            })]
        );
    }

    #[test]
    fn yield_skips_injection_but_keeps_release_and_the_clipboard() {
        let mut harness = Harness::new(Ok("from the clipboard".to_string()));
        let replies = harness.dispatch(
            r#"{"type":"input","events":[
                {"t":"move","x":0.5,"y":0.5},
                {"t":"key","k":"a"},
                {"t":"clipboard_set","kind":"text","s":"keep me"},
                {"t":"clipboard_get"},
                {"t":"release"}
            ]}"#,
            true,
        );
        assert_eq!(
            replies,
            vec![json!({"type": "clipboard", "kind": "text", "text": "from the clipboard"})]
        );
        let log = harness.log();
        assert!(
            log.contains(&"clipboard.write:keep me".to_string()),
            "{log:?}"
        );
        assert!(log.contains(&"inject:release".to_string()), "{log:?}");
        assert!(!log.iter().any(|entry| entry == "inject:move"), "{log:?}");
        assert!(
            !log.iter().any(|entry| entry == "inject:key:a:tap"),
            "{log:?}"
        );
    }

    #[test]
    fn yield_writes_the_paste_text_but_skips_its_ctrl_v() {
        let mut harness = Harness::new(Err(ClipboardError::Unavailable));
        let replies = harness.dispatch(
            r#"{"type":"input","events":[{"t":"paste","kind":"text","s":"not now"}]}"#,
            true,
        );
        assert!(replies.is_empty(), "{replies:?}");
        assert_eq!(
            harness.log(),
            vec!["inject:release", "clipboard.write:not now", "sleep:60ms"]
        );
    }

    #[cfg(not(windows))]
    #[test]
    fn off_windows_the_platform_clipboard_reports_unavailable() {
        let mut clipboard = platform();
        let mut sleeper = ThreadSleeper;
        let mut injector = FakeInjector {
            log: Rc::new(RefCell::new(Vec::new())),
        };

        let get = dispatch_batch(
            r#"{"type":"input","events":[{"t":"clipboard_get"}]}"#,
            clipboard.as_mut(),
            &mut sleeper,
            &mut injector,
            false,
        );
        assert_eq!(
            get,
            vec![json!({
                "type": "clipboard",
                "kind": "error",
                "error": UNAVAILABLE_MESSAGE,
            })]
        );

        let set = dispatch_batch(
            r#"{"type":"input","events":[{"t":"clipboard_set","kind":"text","s":"hello"}]}"#,
            clipboard.as_mut(),
            &mut sleeper,
            &mut injector,
            false,
        );
        assert_eq!(
            set,
            vec![json!({
                "type": "error",
                "code": "unsupported",
                "message": UNAVAILABLE_MESSAGE,
            })]
        );
    }
}
