//! Clipboard API core for `jawn-web` (A5).
//!
//! `Clipboard` holds one text clipboard behind separate host-granted read and
//! write permissions. `navigator.clipboard.readText()`/`writeText()` in
//! `JAWNOS_CLIPBOARD_SHIM_JS` return Promises over the `__jawn_clipboard_*`
//! host functions, so a page without permission gets a rejected promise
//! instead of clipboard contents. The desktop/Android host fills the
//! permission and the operating clipboard behind this seam.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::runtime::{JsError, JsRuntime, JsValue};

/// Maximum clipboard text length in bytes.
pub const MAX_CLIPBOARD_BYTES: usize = 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ClipboardError {
    ReadDenied,
    WriteDenied,
    TooLarge(usize),
}

impl fmt::Display for ClipboardError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ClipboardError::ReadDenied => f.write_str("clipboard read is denied by the host"),
            ClipboardError::WriteDenied => f.write_str("clipboard write is denied by the host"),
            ClipboardError::TooLarge(size) => {
                write!(f, "clipboard text is {size} bytes, over the cap")
            }
        }
    }
}

impl std::error::Error for ClipboardError {}

#[derive(Debug, Default)]
struct ClipboardState {
    text: String,
    read_granted: bool,
    write_granted: bool,
    reads: usize,
    writes: usize,
}

/// Per-page text clipboard; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct Clipboard {
    inner: Arc<Mutex<ClipboardState>>,
}

impl Clipboard {
    pub fn new() -> Clipboard {
        Clipboard::default()
    }

    fn lock(&self) -> MutexGuard<'_, ClipboardState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn allow_read(&self) {
        self.lock().read_granted = true;
    }

    pub fn allow_write(&self) {
        self.lock().write_granted = true;
    }

    pub fn allow(&self) {
        let mut state = self.lock();
        state.read_granted = true;
        state.write_granted = true;
    }

    pub fn revoke(&self) {
        let mut state = self.lock();
        state.read_granted = false;
        state.write_granted = false;
    }

    pub fn can_read(&self) -> bool {
        self.lock().read_granted
    }

    pub fn can_write(&self) -> bool {
        self.lock().write_granted
    }

    /// Read the clipboard text; requires host-granted read permission.
    pub fn read_text(&self) -> Result<String, ClipboardError> {
        let mut state = self.lock();
        if !state.read_granted {
            return Err(ClipboardError::ReadDenied);
        }
        state.reads += 1;
        Ok(state.text.clone())
    }

    /// Replace the clipboard text; requires host-granted write permission.
    pub fn write_text(&self, text: &str) -> Result<(), ClipboardError> {
        let mut state = self.lock();
        if !state.write_granted {
            return Err(ClipboardError::WriteDenied);
        }
        if text.len() > MAX_CLIPBOARD_BYTES {
            return Err(ClipboardError::TooLarge(text.len()));
        }
        state.text = text.to_string();
        state.writes += 1;
        Ok(())
    }

    pub fn text(&self) -> String {
        self.lock().text.clone()
    }

    pub fn clear(&self) {
        self.lock().text.clear();
    }

    pub fn reads(&self) -> usize {
        self.lock().reads
    }

    pub fn writes(&self) -> usize {
        self.lock().writes
    }

    /// Register the `__jawn_clipboard_*` host functions and evaluate
    /// `JAWNOS_CLIPBOARD_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let clipboard = self.clone();
        runtime.define_host_function(
            "__jawn_clipboard_read",
            crate::hardening::guard_host(Box::new(move |_args| {
                clipboard
                    .read_text()
                    .map(JsValue::String)
                    .map_err(|error| JsError::new(error.to_string()))
            })),
        )?;
        let clipboard = self.clone();
        runtime.define_host_function(
            "__jawn_clipboard_write",
            crate::hardening::guard_host(Box::new(move |args| {
                let text = args
                    .first()
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("clipboard text must be a string"))?;
                clipboard
                    .write_text(text)
                    .map(|_| JsValue::Bool(true))
                    .map_err(|error| JsError::new(error.to_string()))
            })),
        )?;
        runtime.eval(JAWNOS_CLIPBOARD_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript shim exposing `navigator.clipboard` with Promise results.
pub const JAWNOS_CLIPBOARD_SHIM_JS: &str = r#"
(function () {
  function promise(fn) {
    try { return Promise.resolve(fn()); }
    catch (error) { return Promise.reject(error); }
  }
  if (typeof globalThis.navigator === "undefined" || globalThis.navigator === null) {
    globalThis.navigator = {};
  }
  if (!globalThis.navigator.clipboard) {
    globalThis.navigator.clipboard = {
      readText: function () {
        return promise(function () { return String(__jawn_clipboard_read()); });
      },
      writeText: function (text) {
        return promise(function () { return !!__jawn_clipboard_write(String(text)); });
      }
    };
  }
})();
"#;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::Page;

    #[test]
    fn clipboard_requires_host_permission_and_round_trips_text() {
        let clipboard = Clipboard::new();
        assert_eq!(clipboard.read_text(), Err(ClipboardError::ReadDenied));
        assert_eq!(clipboard.write_text("hello"), Err(ClipboardError::WriteDenied));
        clipboard.allow_write();
        clipboard.write_text("hello").unwrap();
        assert_eq!(clipboard.text(), "hello");
        assert_eq!(clipboard.writes(), 1);
        assert_eq!(clipboard.read_text(), Err(ClipboardError::ReadDenied));
        clipboard.allow_read();
        assert_eq!(clipboard.read_text(), Ok("hello".to_string()));
        assert_eq!(clipboard.reads(), 1);
        assert_eq!(
            clipboard.write_text(&"x".repeat(MAX_CLIPBOARD_BYTES + 1)),
            Err(ClipboardError::TooLarge(MAX_CLIPBOARD_BYTES + 1))
        );
        clipboard.allow();
        assert!(clipboard.can_read() && clipboard.can_write());
        clipboard.revoke();
        assert!(!clipboard.can_read() && !clipboard.can_write());
        clipboard.clear();
        assert_eq!(clipboard.text(), "");
    }

    #[test]
    fn clipboard_host_functions_cross_the_runtime_seam() {
        let clipboard = Clipboard::new();
        let mut runtime = RecordingRuntime::new();
        clipboard.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("navigator.clipboard"))
            .expect("the clipboard shim is installed");
        assert!(shim.contains("readText"));
        assert!(shim.contains("writeText"));
        assert!(shim.contains("Promise"));
        assert!(runtime
            .call_global("__jawn_clipboard_write", &["hello".into()])
            .is_err());
        clipboard.allow();
        assert_eq!(
            runtime
                .call_global("__jawn_clipboard_write", &["hello".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_clipboard_read", &[])
                .unwrap(),
            JsValue::String("hello".into())
        );
        assert!(runtime
            .call_global("__jawn_clipboard_write", &[1.0.into()])
            .is_err());
    }

    #[test]
    fn page_clipboard_wiring_exposes_the_clipboard() {
        let page = Page::parse("<p>hi</p>");
        page.clipboard.allow();
        page.clipboard.write_text("copied").unwrap();
        assert_eq!(page.clipboard.text(), "copied");
        let mut runtime = RecordingRuntime::new();
        page.install_clipboard_host_functions(&mut runtime).unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_clipboard_read", &[])
                .unwrap(),
            JsValue::String("copied".into())
        );
    }
}
