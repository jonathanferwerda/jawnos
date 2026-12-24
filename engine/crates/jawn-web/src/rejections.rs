//! Unhandled promise rejection reporting for `jawn-web` (A4.2).
//!
//! Page script and the runtime hooks report a rejection reason through
//! `__jawn_promise_reject`; the log deduplicates identical reasons, counts
//! repeats, caps entries and lets the host drain what it has not yet printed to
//! the house log. The microtask shim also installs `queueMicrotask` when the
//! backend does not provide one.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::runtime::{JsError, JsRuntime, JsValue};

pub const MAX_REJECTION_ENTRIES: usize = 64;
pub const MAX_REJECTION_REASON_BYTES: usize = 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Rejection {
    pub reason: String,
    pub count: usize,
}

impl Rejection {
    /// One console line for this rejection entry.
    pub fn console_line(&self) -> String {
        if self.count > 1 {
            format!(
                "unhandled promise rejection: {} (x{})",
                self.reason, self.count
            )
        } else {
            format!("unhandled promise rejection: {}", self.reason)
        }
    }
}

#[derive(Debug)]
struct LogState {
    entries: VecDeque<Rejection>,
    max_entries: usize,
    reported: usize,
}

/// A shareable unhandled-rejection log: the page, the host function and the
/// console keep one view.
#[derive(Clone, Debug)]
pub struct RejectionLog {
    inner: Arc<Mutex<LogState>>,
}

impl Default for RejectionLog {
    fn default() -> RejectionLog {
        RejectionLog::new()
    }
}

impl RejectionLog {
    pub fn new() -> RejectionLog {
        RejectionLog::with_limit(MAX_REJECTION_ENTRIES)
    }

    pub fn with_limit(max_entries: usize) -> RejectionLog {
        RejectionLog {
            inner: Arc::new(Mutex::new(LogState {
                entries: VecDeque::new(),
                max_entries: max_entries.max(1),
                reported: 0,
            })),
        }
    }

    fn lock(&self) -> MutexGuard<'_, LogState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Record a rejection reason. Returns `true` the first time a reason is
    /// seen (so the console prints it once); repeats increment the count.
    pub fn record(&self, reason: &str) -> bool {
        let text = normalize_reason(reason);
        let mut state = self.lock();
        if let Some(existing) = state.entries.iter_mut().find(|entry| entry.reason == text) {
            existing.count += 1;
            return false;
        }
        if state.entries.len() >= state.max_entries {
            state.entries.pop_front();
        }
        state.entries.push_back(Rejection {
            reason: text,
            count: 1,
        });
        state.reported += 1;
        true
    }

    pub fn pending(&self) -> Vec<Rejection> {
        self.lock().entries.iter().cloned().collect()
    }

    pub fn pending_count(&self) -> usize {
        self.lock().entries.len()
    }

    pub fn reported_count(&self) -> usize {
        self.lock().reported
    }

    pub fn is_empty(&self) -> bool {
        self.lock().entries.is_empty()
    }

    /// Drain the entries for the host to print to the house log.
    pub fn take(&self) -> Vec<Rejection> {
        let mut state = self.lock();
        state.entries.drain(..).collect()
    }

    pub fn clear(&self) {
        self.lock().entries.clear();
    }
}

fn normalize_reason(reason: &str) -> String {
    let trimmed = reason.trim();
    let text = if trimmed.is_empty() {
        "unhandled rejection".to_string()
    } else {
        trimmed.to_string()
    };
    if text.len() > MAX_REJECTION_REASON_BYTES {
        let mut end = MAX_REJECTION_REASON_BYTES;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        format!("{}…", &text[..end])
    } else {
        text
    }
}

fn reason_arg(args: &[JsValue]) -> Result<String, JsError> {
    let value = args.get(0).ok_or_else(|| {
        JsError::new("unhandled rejection reason is required")
    })?;
    match value {
        JsValue::String(text) => Ok(text.clone()),
        JsValue::Number(number) => Ok(number.to_string()),
        JsValue::Bool(flag) => Ok(flag.to_string()),
        JsValue::Null => Ok("null".to_string()),
        JsValue::Undefined => Ok("undefined".to_string()),
        JsValue::Object(_) => Ok("unhandled rejection object".to_string()),
    }
}

/// JavaScript shim exposing `queueMicrotask` and the rejection reporter.
pub const MICROTASK_SHIM_JS: &str = r#"
(function () {
  if (typeof globalThis.queueMicrotask !== 'function') {
    globalThis.queueMicrotask = function (handler) {
      if (typeof handler !== 'function') return;
      Promise.resolve().then(function () { handler(); });
    };
  }
  globalThis.__jawn_report_rejection = function (reason) {
    var text;
    try {
      if (reason && typeof reason === 'object' && 'message' in reason) {
        text = String(reason.message);
      } else if (typeof reason === 'string') {
        text = reason;
      } else {
        text = String(reason);
      }
    } catch (error) {
      text = 'unhandled rejection';
    }
    try { __jawn_promise_reject(text); } catch (error) {}
  };
})();
"#;

/// Install the `__jawn_promise_reject` host function and microtask shim.
pub fn install_host_functions(
    log: &RejectionLog,
    runtime: &mut dyn JsRuntime,
) -> Result<(), JsError> {
    let log = log.clone();
    runtime.define_host_function(
        "__jawn_promise_reject",
        Box::new(move |args| {
            let reason = reason_arg(args)?;
            Ok(JsValue::Bool(log.record(&reason)))
        }),
    )?;
    runtime.eval(MICROTASK_SHIM_JS)?;
    runtime.drain_jobs()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;

    #[test]
    fn rejection_log_dedupes_counts_caps_and_drains() {
        let log = RejectionLog::with_limit(2);
        assert!(log.record("boom"));
        assert!(!log.record("boom"));
        assert!(log.record("bang"));
        assert_eq!(log.pending_count(), 2);
        assert_eq!(log.pending()[0].count, 2);
        assert_eq!(log.pending()[0].console_line(), "unhandled promise rejection: boom (x2)");
        assert!(log.record("third"));
        assert_eq!(log.pending_count(), 2, "oldest entry is dropped at the cap");
        assert_eq!(log.pending()[0].reason, "bang");
        let taken = log.take();
        assert_eq!(taken.len(), 2);
        assert!(log.is_empty());
        assert_eq!(log.reported_count(), 3);
        let long = "x".repeat(MAX_REJECTION_REASON_BYTES + 50);
        assert!(log.record(&long));
        assert!(log.pending()[0].reason.len() <= MAX_REJECTION_REASON_BYTES + 3);
        log.record("");
        assert!(log.pending().iter().any(|entry| entry.reason == "unhandled rejection"));
        log.clear();
        assert!(log.is_empty());
    }

    #[test]
    fn rejection_host_function_and_microtask_shim_cross_the_seam() {
        let log = RejectionLog::new();
        let mut runtime = RecordingRuntime::new();
        install_host_functions(&log, &mut runtime).unwrap();
        assert!(runtime.evals[0].contains("globalThis.queueMicrotask"));
        assert!(runtime.evals[0].contains("__jawn_report_rejection"));
        assert_eq!(
            runtime
                .call_global("__jawn_promise_reject", &["boom".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_promise_reject", &["boom".into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(log.pending_count(), 1);
        assert_eq!(log.pending()[0].count, 2);
        assert!(runtime.call_global("__jawn_promise_reject", &[]).is_err());
    }
}
