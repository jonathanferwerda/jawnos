//! In-process crash containment for `jawn-web` (A4.5).
//!
//! A VM/host-shim panic must not take down the host event loop or the
//! compositor. `contain` wraps a call in `catch_unwind` (the closure is
//! `AssertUnwindSafe`, as the page state is owned by the caller), turns the
//! panic payload into a message, and `CrashLog` records the phase and message
//! with a cap. A page with a pending crash reports `needs_reload()` so the host
//! can reload that view while keeping the other views alive.

use std::any::Any;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex};

use crate::runtime::JsError;

/// Most crash reports kept pending at once (oldest dropped).
pub const MAX_CRASH_REPORTS: usize = 32;

/// One contained panic captured at a script/event/timer boundary.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CrashReport {
    pub phase: &'static str,
    pub message: String,
}

impl CrashReport {
    pub fn line(&self) -> String {
        format!("{}: {}", self.phase, self.message)
    }
}

/// A shareable crash log for one page (host and script hooks see the same one).
#[derive(Clone, Default)]
pub struct CrashLog {
    inner: Arc<Mutex<Vec<CrashReport>>>,
}

impl CrashLog {
    pub fn new() -> CrashLog {
        CrashLog::default()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Vec<CrashReport>> {
        self.inner.lock().unwrap_or_else(|poison| poison.into_inner())
    }

    /// Record a contained crash; returns false if the log was somehow full
    /// (it never is: the oldest entry is dropped at the cap).
    pub fn record(&self, phase: &'static str, message: impl Into<String>) -> bool {
        let mut inner = self.lock();
        if inner.len() >= MAX_CRASH_REPORTS {
            inner.remove(0);
        }
        inner.push(CrashReport {
            phase,
            message: message.into(),
        });
        true
    }

    pub fn reports(&self) -> Vec<CrashReport> {
        self.lock().clone()
    }

    /// Drain the pending crash reports (the host reports them and reloads).
    pub fn take(&self) -> Vec<CrashReport> {
        std::mem::take(&mut *self.lock())
    }

    pub fn len(&self) -> usize {
        self.lock().len()
    }

    pub fn is_empty(&self) -> bool {
        self.lock().is_empty()
    }

    pub fn clear(&self) {
        self.lock().clear();
    }

    /// Whether this page has crashed since the host last cleared the log.
    pub fn needs_reload(&self) -> bool {
        !self.is_empty()
    }

    pub fn last(&self) -> Option<CrashReport> {
        self.lock().last().cloned()
    }
}

/// Turn a caught panic payload into a readable message.
pub fn panic_message(payload: Box<dyn Any + Send>) -> String {
    if let Some(text) = payload.downcast_ref::<&str>() {
        (*text).to_string()
    } else if let Some(text) = payload.downcast_ref::<String>() {
        text.clone()
    } else {
        "unknown panic".to_string()
    }
}

/// Run `action`, catching a panic and returning its message instead of
/// unwinding through the host.
pub fn contain<T>(_phase: &'static str, action: impl FnOnce() -> T) -> Result<T, String> {
    catch_unwind(AssertUnwindSafe(action)).map_err(panic_message)
}

/// Run `action`, catching and recording a panic in `log` as a `JsError`.
pub fn contain_js<T>(
    log: &CrashLog,
    phase: &'static str,
    action: impl FnOnce() -> T,
) -> Result<T, JsError> {
    match contain(phase, action) {
        Ok(value) => Ok(value),
        Err(message) => {
            log.record(phase, message.clone());
            Err(JsError::new(format!(
                "contained panic during {phase}: {message}"
            )))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contain_catches_a_panic_and_returns_the_message() {
        let ok = contain("test", || 42).unwrap();
        assert_eq!(ok, 42);
        let error = contain("test", || {
            panic!("boom in shim");
        })
        .unwrap_err();
        assert!(error.contains("boom in shim"), "{error}");
    }

    #[test]
    fn crash_log_records_caps_drains_and_asks_for_reload() {
        let log = CrashLog::new();
        assert!(!log.needs_reload());
        assert!(log.record("script", "first"));
        assert!(log.needs_reload());
        assert_eq!(log.len(), 1);
        assert_eq!(log.last().unwrap().line(), "script: first");
        for index in 0..MAX_CRASH_REPORTS + 5 {
            log.record("timer", format!("crash {index}"));
        }
        assert_eq!(log.len(), MAX_CRASH_REPORTS);
        let taken = log.take();
        assert_eq!(taken.len(), MAX_CRASH_REPORTS);
        assert!(log.is_empty());
        assert!(!log.needs_reload());
    }

    #[test]
    fn contain_js_records_the_panic_once() {
        let log = CrashLog::new();
        let error = contain_js(&log, "dispatch", || {
            panic!("host shim exploded");
        })
        .unwrap_err();
        assert!(error.message.contains("contained panic"), "{}", error.message);
        assert_eq!(log.len(), 1);
        assert_eq!(log.reports()[0].phase, "dispatch");
        assert!(log.reports()[0].message.contains("exploded"));
    }
}
