//! The text clipboard end to end, without a platform: a fake backend and a fake
//! injector prove the wire frames, the write, and the paste ordering. The real
//! Win32 clipboard is behind `cfg(windows)` and cannot be exercised on this
//! host; the non-Windows stub is covered by the same dispatch.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use serde_json::json;

use remote_agent::clipboard::{
    self, ClipboardBackend, ClipboardError, IMAGE_MESSAGE, MAX_CLIPBOARD_TEXT_BYTES, PASTE_DELAY,
    Sleeper,
};
use remote_agent::inject::InputSink;
use remote_agent::protocol::{Flag, InputEvent};

type Log = Rc<RefCell<Vec<String>>>;

struct FakeClipboard {
    log: Log,
    read: Result<String, ClipboardError>,
}

impl ClipboardBackend for FakeClipboard {
    fn read_text(&mut self) -> Result<String, ClipboardError> {
        self.log.borrow_mut().push("read".into());
        self.read.clone()
    }

    fn write_text(&mut self, text: &str) -> Result<(), ClipboardError> {
        self.log.borrow_mut().push(format!("write:{text}"));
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
            .push(format!("wait:{}ms", duration.as_millis()));
    }
}

struct FakeInjector {
    log: Log,
}

impl InputSink for FakeInjector {
    fn apply(&mut self, event: &InputEvent) {
        let name = match event {
            InputEvent::Key { k, d } => format!(
                "key:{k}:{}",
                match d {
                    Some(Flag(true)) => "down",
                    Some(Flag(false)) => "up",
                    None => "tap",
                }
            ),
            InputEvent::Move { .. } => "move".into(),
            other => format!("{other:?}"),
        };
        self.log.borrow_mut().push(format!("inject:{name}"));
    }

    fn release(&mut self) {
        self.log.borrow_mut().push("release".into());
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
        let log: Log = Rc::new(RefCell::new(Vec::new()));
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

    fn dispatch(&mut self, events: &str, yield_local: bool) -> Vec<serde_json::Value> {
        clipboard::dispatch_batch(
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
fn a_get_returns_the_backend_text() {
    let mut harness = Harness::new(Ok("clip text".into()));
    let replies = harness.dispatch(
        r#"{"type":"input","events":[{"t":"clipboard_get"}]}"#,
        false,
    );
    assert_eq!(
        replies,
        vec![json!({"type": "clipboard", "kind": "text", "text": "clip text"})]
    );
}

#[test]
fn a_set_writes_the_text_and_injects_nothing() {
    let mut harness = Harness::new(Err(ClipboardError::Unavailable));
    let replies = harness.dispatch(
        r#"{"type":"input","events":[{"t":"clipboard_set","kind":"text","s":"kept"}]}"#,
        false,
    );
    assert!(replies.is_empty(), "{replies:?}");
    assert_eq!(harness.log(), vec!["write:kept"]);
}

#[test]
fn paste_writes_then_waits_then_presses_ctrl_v_in_order() {
    let mut harness = Harness::new(Err(ClipboardError::Unavailable));
    let replies = harness.dispatch(
        r#"{"type":"input","events":[{"t":"paste","kind":"text","s":"pasted"}]}"#,
        false,
    );
    assert!(replies.is_empty(), "{replies:?}");
    assert_eq!(
        harness.log(),
        vec![
            "write:pasted".to_string(),
            format!("wait:{}ms", PASTE_DELAY.as_millis()),
            "inject:key:Control_L:down".to_string(),
            "inject:key:v:down".to_string(),
            "inject:key:v:up".to_string(),
            "inject:key:Control_L:up".to_string(),
            "release".to_string(),
        ]
    );
}

#[test]
fn the_text_cap_is_one_mebibyte() {
    assert_eq!(MAX_CLIPBOARD_TEXT_BYTES, 1024 * 1024);
}

#[test]
fn an_image_paste_is_refused_with_the_build_message() {
    let mut harness = Harness::new(Err(ClipboardError::Image));
    let replies = harness.dispatch(
        r#"{"type":"input","events":[{"t":"paste","kind":"image","data":"AAAA","mime":"image/png"}]}"#,
        false,
    );
    assert_eq!(
        replies,
        vec![json!({"type": "error", "code": "unsupported", "message": IMAGE_MESSAGE})]
    );
    assert!(harness.log().is_empty(), "{:?}", harness.log());
}

#[test]
fn yielding_skips_the_paste_injection_but_not_the_write() {
    let mut harness = Harness::new(Err(ClipboardError::Unavailable));
    let replies = harness.dispatch(
        r#"{"type":"input","events":[{"t":"paste","kind":"text","s":"later"}]}"#,
        true,
    );
    assert!(replies.is_empty(), "{replies:?}");
    assert_eq!(
        harness.log(),
        vec![
            "release".to_string(),
            "write:later".to_string(),
            format!("wait:{}ms", PASTE_DELAY.as_millis())
        ]
    );
}

#[test]
fn yielding_lifts_what_the_session_holds_before_dropping_input() {
    let mut harness = Harness::new(Err(ClipboardError::Unavailable));
    harness.dispatch(
        r#"{"type":"input","events":[{"t":"button","b":"left","d":1}]}"#,
        false,
    );
    assert_eq!(harness.log().len(), 1, "the press is injected");

    let replies = harness.dispatch(
        r#"{"type":"input","events":[{"t":"move","x":0.1,"y":0.2}]}"#,
        true,
    );
    assert!(replies.is_empty(), "{replies:?}");
    let log = harness.log();
    assert_eq!(
        log.last().map(String::as_str),
        Some("release"),
        "taking over lifts the held button rather than leaving it down"
    );
    assert!(
        !log.iter().any(|entry| entry == "inject:move"),
        "the move is dropped while the person is active"
    );
}

#[cfg(not(windows))]
#[test]
fn the_non_windows_stub_reports_the_clipboard_unavailable() {
    use remote_agent::clipboard::{ThreadSleeper, UNAVAILABLE_MESSAGE};

    struct NullSink;
    impl InputSink for NullSink {
        fn apply(&mut self, _event: &InputEvent) {}
        fn release(&mut self) {}
    }

    let mut backend = clipboard::platform();
    let mut sleeper = ThreadSleeper;
    let mut sink = NullSink;
    let replies = clipboard::dispatch_batch(
        r#"{"type":"input","events":[{"t":"clipboard_get"}]}"#,
        backend.as_mut(),
        &mut sleeper,
        &mut sink,
        false,
    );
    assert_eq!(
        replies,
        vec![json!({
            "type": "clipboard",
            "kind": "error",
            "error": UNAVAILABLE_MESSAGE,
        })]
    );
}
