//! The JavaScript runtime seam for `jawn-web`.
//!
//! `jawn-web` runs page script through the own `jawnjs` runtime behind this same
//! `JsRuntime` trait. The trait stays small and object-safe so a backend can
//! live behind a Cargo feature; the default build stays dependency-free and
//! reports the missing backend through `NullRuntime`.
//!
//! Host callbacks are Rust closures registered by name. They are how the house
//! bridge, the typed route bridge and the media engines reach page script
//! without the web engine learning JawnOS routes.

use std::fmt;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;

use crate::watchdog::WatchdogBudget;

/// An opaque reference to a runtime-owned JavaScript object.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct JsObject(pub u64);

/// A JavaScript value crossing the seam.
#[derive(Clone, Debug, PartialEq)]
pub enum JsValue {
    Undefined,
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    /// An opaque runtime-owned object handle (DOM nodes and host objects later).
    Object(JsObject),
}

impl JsValue {
    pub fn is_undefined(&self) -> bool {
        matches!(self, JsValue::Undefined)
    }

    pub fn is_null(&self) -> bool {
        matches!(self, JsValue::Null)
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            JsValue::Bool(value) => Some(*value),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            JsValue::Number(value) => Some(*value),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            JsValue::String(value) => Some(value.as_str()),
            _ => None,
        }
    }

    pub fn as_object(&self) -> Option<JsObject> {
        match self {
            JsValue::Object(object) => Some(*object),
            _ => None,
        }
    }
}

impl From<bool> for JsValue {
    fn from(value: bool) -> JsValue {
        JsValue::Bool(value)
    }
}

impl From<f64> for JsValue {
    fn from(value: f64) -> JsValue {
        JsValue::Number(value)
    }
}

impl From<i32> for JsValue {
    fn from(value: i32) -> JsValue {
        JsValue::Number(value as f64)
    }
}

impl From<String> for JsValue {
    fn from(value: String) -> JsValue {
        JsValue::String(value)
    }
}

impl From<&str> for JsValue {
    fn from(value: &str) -> JsValue {
        JsValue::String(value.to_string())
    }
}

/// A script or host-call failure reported by a runtime backend.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JsError {
    /// Error kind (ECMAScript `name`, e.g. `Error`, `TypeError`).
    pub name: String,
    pub message: String,
    /// Optional backend-supplied stack trace.
    pub stack: Option<String>,
    /// 1-based source line when a parse/lex failure named one (A4.10).
    pub line: Option<usize>,
    /// 1-based source column when a parse/lex failure named one (A4.10).
    pub column: Option<usize>,
    /// True when a parse/lex failure stopped at the end of incomplete input, so
    /// a console should keep the line for a continuation instead of reporting a
    /// syntax error (A4.10).
    pub incomplete: bool,
}

impl JsError {
    pub fn new(message: impl Into<String>) -> JsError {
        JsError {
            name: "Error".to_string(),
            message: message.into(),
            stack: None,
            line: None,
            column: None,
            incomplete: false,
        }
    }

    pub fn with_name(name: impl Into<String>, message: impl Into<String>) -> JsError {
        JsError {
            name: name.into(),
            message: message.into(),
            stack: None,
            line: None,
            column: None,
            incomplete: false,
        }
    }

    pub fn type_error(message: impl Into<String>) -> JsError {
        JsError::with_name("TypeError", message)
    }

    pub fn range_error(message: impl Into<String>) -> JsError {
        JsError::with_name("RangeError", message)
    }

    pub fn reference_error(message: impl Into<String>) -> JsError {
        JsError::with_name("ReferenceError", message)
    }

    pub fn syntax_error(message: impl Into<String>) -> JsError {
        JsError::with_name("SyntaxError", message)
    }

    pub fn with_stack(mut self, stack: impl Into<String>) -> JsError {
        self.stack = Some(stack.into());
        self
    }

    /// Attach a 1-based source line and column (A4.10).
    pub fn with_location(mut self, line: usize, column: usize) -> JsError {
        self.line = Some(line);
        self.column = Some(column);
        self
    }

    /// Mark this failure as an incomplete-input stop for a console continuation (A4.10).
    pub fn with_incomplete(mut self) -> JsError {
        self.incomplete = true;
        self
    }

    /// True when the failure stopped at the end of incomplete input (A4.10).
    pub fn is_incomplete(&self) -> bool {
        self.incomplete
    }

    pub fn is_named(&self, name: &str) -> bool {
        self.name == name
    }

    pub fn unavailable(reason: &str) -> JsError {
        JsError::new(format!("JavaScript runtime unavailable: {reason}"))
    }
}

impl fmt::Display for JsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.name.is_empty() || self.name == "Error" {
            f.write_str(&self.message)
        } else {
            write!(f, "{}: {}", self.name, self.message)
        }
    }
}

impl std::error::Error for JsError {}

/// A console level crossing the seam (A4.10).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum JsConsoleLevel {
    Log,
    Info,
    Warn,
    Error,
    Debug,
}

impl JsConsoleLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            JsConsoleLevel::Log => "log",
            JsConsoleLevel::Info => "info",
            JsConsoleLevel::Warn => "warn",
            JsConsoleLevel::Error => "error",
            JsConsoleLevel::Debug => "debug",
        }
    }

    pub fn parse(value: &str) -> Option<JsConsoleLevel> {
        match value {
            "log" => Some(JsConsoleLevel::Log),
            "info" => Some(JsConsoleLevel::Info),
            "warn" => Some(JsConsoleLevel::Warn),
            "error" => Some(JsConsoleLevel::Error),
            "debug" => Some(JsConsoleLevel::Debug),
            _ => None,
        }
    }
}

/// One console line with its level, as a console host drains it (A4.10).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JsConsoleLine {
    pub level: JsConsoleLevel,
    pub text: String,
}

/// A Rust host function exposed as a global JavaScript function.
pub type HostFunction = Box<dyn FnMut(&[JsValue]) -> Result<JsValue, JsError> + Send + 'static>;

/// What a runtime backend reports about itself for diagnostics and the
/// `engine.py` capability seam.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RuntimeCapabilities {
    pub name: String,
    pub version: String,
    pub features: Vec<String>,
}

impl RuntimeCapabilities {
    pub fn new(name: impl Into<String>, version: impl Into<String>) -> RuntimeCapabilities {
        RuntimeCapabilities {
            name: name.into(),
            version: version.into(),
            features: Vec::new(),
        }
    }

    pub fn with_feature(mut self, feature: &str) -> RuntimeCapabilities {
        self.features.push(feature.to_string());
        self
    }

    pub fn has(&self, feature: &str) -> bool {
        self.features.iter().any(|name| name == feature)
    }
}

/// The neutral seam every JavaScript backend implements.
///
/// Backends own their isolate/context; the host calls `eval` for page script,
/// `define_host_function` for house callbacks, `call_global` for event and
/// action dispatch, and `drain_jobs` after each turn so promise jobs settle
/// before the scene is rebuilt.
pub trait JsRuntime {
    /// Backend name for diagnostics (`jawnjs`, `v8`, `none`).
    fn name(&self) -> &str;

    /// Backend identity, version and the seam features it implements.
    fn capabilities(&self) -> RuntimeCapabilities {
        RuntimeCapabilities::new(self.name(), "0")
    }

    /// Evaluate a classic script and return its completion value.
    fn eval(&mut self, source: &str) -> Result<JsValue, JsError>;

    /// Register a global host function callable from script.
    fn define_host_function(&mut self, name: &str, func: HostFunction) -> Result<(), JsError>;

    /// Call a global function by name (for events and queued actions).
    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError>;

    /// Run queued promise jobs/microtasks after a script or event turn.
    fn drain_jobs(&mut self) -> Result<(), JsError> {
        Ok(())
    }

    /// Reclaim unreachable objects in the backend heap. The host calls this
    /// between turns (after scripts, timers and jobs settle), never while a
    /// turn is live; backends without a managed heap return 0. Explicit
    /// teardown and worker/safepoint collections use this full pass.
    fn collect_garbage(&mut self) -> usize {
        0
    }

    /// Best-effort collection at a hot host pump turn (timers, animation frames
    /// and promise jobs settled). Backends with a large long-lived heap may
    /// throttle full mark/sweep passes to heap growth, elapsed time or near-cap
    /// pressure instead of scanning the whole heap every animation frame. The
    /// default preserves the historical per-turn full collection by delegating
    /// to [`Self::collect_garbage`]; explicit teardown and worker/safepoint
    /// callers continue to use [`Self::collect_garbage`] directly.
    fn collect_garbage_turn(&mut self, _now_ms: u64) -> usize {
        self.collect_garbage()
    }

    /// Configure the watchdog limits for the next script operation (`eval`,
    /// `call_global`, `drain_jobs`). Backends that can interrupt a running
    /// script enforce it; the default accepts the budget and does nothing.
    fn set_watchdog(&mut self, budget: WatchdogBudget) -> Result<(), JsError> {
        let _ = budget;
        Ok(())
    }

    /// Live heap objects and estimated heap bytes for diagnostics (0, 0 when
    /// the backend does not track them).
    fn heap_stats(&self) -> (usize, usize) {
        (0, 0)
    }

    /// Heap slot vector length and capacity for diagnostics.
    fn heap_slots(&self) -> (usize, usize) {
        (0, 0)
    }

    /// Cap the backend heap objects for this page (0 leaves the backend
    /// default; jawnjs's is 500k). The first-party Manager policy raises it
    /// because the real bundle keeps ~195k live objects after load.
    fn set_heap_objects(&mut self, max: usize) -> Result<(), JsError> {
        let _ = max;
        Ok(())
    }

    /// Define or replace a global value on the runtime (A4.0 seam extension).
    fn define_global(&mut self, _name: &str, _value: JsValue) -> Result<(), JsError> {
        Err(JsError::unavailable(
            "define_global is not supported by this backend",
        ))
    }

    /// Admit or refuse worker threads for the page (A4.9). Untrusted content
    /// is refused spawn and shared memory at the attempt.
    fn set_thread_admission(&mut self, _admitted: bool) -> Result<(), JsError> {
        Ok(())
    }

    /// Read a property from a value with the runtime's own getter/prototype
    /// semantics.
    fn get_property(&mut self, _target: &JsValue, _name: &str) -> Result<JsValue, JsError> {
        Err(JsError::unavailable(
            "get_property is not supported by this backend",
        ))
    }

    /// Set a property on a value.
    fn set_property(
        &mut self,
        _target: &JsValue,
        _name: &str,
        _value: JsValue,
    ) -> Result<(), JsError> {
        Err(JsError::unavailable(
            "set_property is not supported by this backend",
        ))
    }

    /// Call a method with the target as its receiver.
    fn call_method(
        &mut self,
        _target: &JsValue,
        _name: &str,
        _args: &[JsValue],
    ) -> Result<JsValue, JsError> {
        Err(JsError::unavailable(
            "call_method is not supported by this backend",
        ))
    }

    /// Inspect a value the way a console prints it (A4.10). Backends without an
    /// inspector return an unavailable error and the console falls back to a
    /// plain rendering.
    fn inspect(&self, _value: &JsValue) -> Result<String, JsError> {
        Err(JsError::unavailable(
            "inspect is not supported by this backend",
        ))
    }

    /// Drain console lines with their levels written since the last drain and
    /// report how many lines were dropped after the cap (A4.10).
    fn take_console_entries(&mut self) -> (Vec<JsConsoleLine>, usize) {
        (Vec::new(), 0)
    }

    /// Shared interrupt flag for a running eval (A4.10); `None` when the
    /// backend cannot interrupt.
    fn interrupt_handle(&self) -> Option<Arc<AtomicBool>> {
        None
    }

    /// Admit or withdraw the page's in-page JS console host (A4.10.3). A
    /// backend that has one installs it only when admitted.
    fn set_console_admission(&mut self, _admitted: bool) -> Result<(), JsError> {
        Ok(())
    }
}

/// The conformance corpus every backend runs (A4.0). Scripts are
/// self-contained and return the value a backend should be able to represent
/// across the seam; the list is compared across `jawnjs` and any future backend.
pub const CONFORMANCE_SCRIPTS: &[&str] = &[
    "1 + 1",
    "'a' + 'b'",
    "[1, 2, 3].join('-')",
    "({ answer: 42 }).answer",
    "(function (x) { return x * 2; })(21)",
    "(function () { try { throw new Error('x'); } catch (e) { return e.message; } })()",
    "Promise.resolve(7).then(function (value) { globalThis.__jawn_c = value; }); globalThis.__jawn_c",
    "typeof document === 'undefined' ? 'no-document' : 'document'",
];

/// Run the conformance corpus on a backend, draining promise jobs after each
/// script, and return each completion value in corpus order.
pub fn run_conformance_scripts(
    runtime: &mut dyn JsRuntime,
) -> Result<Vec<JsValue>, JsError> {
    let mut values = Vec::with_capacity(CONFORMANCE_SCRIPTS.len());
    for script in CONFORMANCE_SCRIPTS {
        let value = runtime.eval(script)?;
        runtime.drain_jobs()?;
        values.push(value);
    }
    Ok(values)
}

/// The default runtime for builds with no JavaScript backend compiled in.
#[derive(Clone, Copy, Debug, Default)]
pub struct NullRuntime;

impl JsRuntime for NullRuntime {
    fn name(&self) -> &str {
        "none"
    }

    fn eval(&mut self, _source: &str) -> Result<JsValue, JsError> {
        Err(JsError::unavailable("no backend compiled in"))
    }

    fn define_host_function(&mut self, _name: &str, _func: HostFunction) -> Result<(), JsError> {
        Err(JsError::unavailable("no backend compiled in"))
    }

    fn call_global(&mut self, _name: &str, _args: &[JsValue]) -> Result<JsValue, JsError> {
        Err(JsError::unavailable("no backend compiled in"))
    }
}

#[cfg(test)]
pub(crate) mod test_support {
    use super::{HostFunction, JsError, JsRuntime, JsValue};
    use crate::watchdog::WatchdogBudget;

    /// A dependency-free test runtime: records scripts in order, runs
    /// registered host functions for `name()` calls, and counts job drains.
    pub(crate) struct RecordingRuntime {
        pub evals: Vec<String>,
        pub drains: usize,
        pub watchdogs: Vec<WatchdogBudget>,
        host: Vec<(String, HostFunction)>,
    }

    impl RecordingRuntime {
        pub(crate) fn new() -> RecordingRuntime {
            RecordingRuntime {
                evals: Vec::new(),
                drains: 0,
                watchdogs: Vec::new(),
                host: Vec::new(),
            }
        }

        fn invoke(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
            let index = self
                .host
                .iter()
                .position(|(key, _)| key == name)
                .ok_or_else(|| JsError::new(format!("unknown host function: {name}")))?;
            let func = &mut self.host[index].1;
            func(args)
        }
    }

    impl JsRuntime for RecordingRuntime {
        fn name(&self) -> &str {
            "recording"
        }

        fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
            let script = source.trim();
            self.evals.push(script.to_string());
            if let Some(name) = script.strip_suffix("()") {
                if self.host.iter().any(|(key, _)| key == name) {
                    return self.invoke(name, &[]);
                }
            }
            Ok(JsValue::Undefined)
        }

        fn define_host_function(
            &mut self,
            name: &str,
            func: HostFunction,
        ) -> Result<(), JsError> {
            self.host.push((name.to_string(), func));
            Ok(())
        }

        fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
            self.invoke(name, args)
        }

        fn drain_jobs(&mut self) -> Result<(), JsError> {
            self.drains += 1;
            Ok(())
        }

        fn set_watchdog(&mut self, budget: WatchdogBudget) -> Result<(), JsError> {
            self.watchdogs.push(budget);
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use super::test_support::RecordingRuntime;
    use super::{JsError, JsObject, JsRuntime, JsValue, NullRuntime};

    #[test]
    fn null_runtime_reports_the_missing_backend() {
        let mut runtime = NullRuntime;
        assert_eq!(runtime.name(), "none");
        let error = runtime.eval("1 + 1").unwrap_err();
        assert!(error.message.contains("unavailable"), "{}", error.message);
        assert!(runtime.call_global("f", &[]).is_err());
        assert!(runtime.define_host_function("f", Box::new(|_| Ok(JsValue::Undefined))).is_err());
    }

    #[test]
    fn js_value_conversions_cover_primitives_and_objects() {
        assert_eq!(JsValue::from(true), JsValue::Bool(true));
        assert_eq!(JsValue::from(7i32), JsValue::Number(7.0));
        assert_eq!(JsValue::from("hello"), JsValue::String("hello".into()));
        let value = JsValue::Object(JsObject(42));
        assert_eq!(value.as_object(), Some(JsObject(42)));
        assert_eq!(value.as_str(), None);
        assert!(JsValue::Undefined.is_undefined());
        assert!(JsValue::Null.is_null());
    }

    #[test]
    fn host_functions_are_callable_through_the_trait_object() {
        let mut runtime: Box<dyn JsRuntime> = Box::new(RecordingRuntime::new());
        runtime
            .define_host_function(
                "add",
                Box::new(|args| {
                    let total: f64 = args.iter().filter_map(JsValue::as_f64).sum();
                    Ok(JsValue::Number(total))
                }),
            )
            .unwrap();
        let result = runtime.call_global("add", &[2.into(), 3.into()]).unwrap();
        assert_eq!(result, JsValue::Number(5.0));
        assert!(runtime.call_global("missing", &[]).is_err());
    }

    #[test]
    fn eval_can_call_a_host_function_and_jobs_drain() {
        let hits = Arc::new(Mutex::new(0usize));
        let seen = Arc::clone(&hits);
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "bump",
                Box::new(move |_| {
                    *seen.lock().unwrap() += 1;
                    Ok(JsValue::Number(1.0))
                }),
            )
            .unwrap();
        runtime.eval("bump()").unwrap();
        runtime.eval("other()").unwrap();
        runtime.drain_jobs().unwrap();
        assert_eq!(*hits.lock().unwrap(), 1);
        assert_eq!(runtime.evals, vec!["bump()", "other()"]);
        assert_eq!(runtime.drains, 1);
    }

    #[test]
    fn js_error_displays_its_message() {
        let error = JsError::unavailable("test");
        assert!(format!("{error}").contains("test"));
    }

    #[test]
    fn js_error_constructors_carry_name_message_and_stack() {
        let error = JsError::type_error("bad input").with_stack("at line 2");
        assert_eq!(error.name, "TypeError");
        assert_eq!(error.message, "bad input");
        assert_eq!(error.stack.as_deref(), Some("at line 2"));
        assert!(error.is_named("TypeError"));
        assert_eq!(format!("{error}"), "TypeError: bad input");
        assert_eq!(JsError::range_error("range").name, "RangeError");
        assert_eq!(JsError::reference_error("missing").name, "ReferenceError");
        assert_eq!(JsError::syntax_error("parse").name, "SyntaxError");
        let plain = JsError::new("plain");
        assert_eq!(plain.name, "Error");
        assert_eq!(plain.stack, None);
        assert_eq!(format!("{plain}"), "plain");
    }

    #[test]
    fn runtime_capabilities_report_the_backend_and_features() {
        let none = NullRuntime.capabilities();
        assert_eq!(none.name, "none");
        assert!(!none.has("promises"));
        let recording = RecordingRuntime::new().capabilities();
        assert_eq!(recording.name, "recording");
        assert_eq!(recording.version, "0");
        let declared = super::RuntimeCapabilities::new("v8", "12")
            .with_feature("promises")
            .with_feature("host-functions");
        assert!(declared.has("promises"));
        assert!(!declared.has("modules"));
    }

    #[test]
    fn watchdog_budget_reaches_the_runtime_seam() {
        use crate::watchdog::WatchdogBudget;
        let budget = WatchdogBudget {
            max_steps: Some(100),
            max_time_ms: Some(25),
        };
        assert!(NullRuntime.set_watchdog(budget).is_ok());
        let mut recording = RecordingRuntime::new();
        recording.set_watchdog(budget).unwrap();
        recording.set_watchdog(WatchdogBudget::UNLIMITED).unwrap();
        assert_eq!(recording.watchdogs, vec![budget, WatchdogBudget::UNLIMITED]);
        assert!(WatchdogBudget::UNLIMITED.is_unlimited());
    }

    #[test]
    fn conformance_corpus_runs_every_script_through_the_seam() {
        let mut runtime = RecordingRuntime::new();
        let values = super::run_conformance_scripts(&mut runtime).unwrap();
        assert_eq!(values.len(), super::CONFORMANCE_SCRIPTS.len());
        assert_eq!(runtime.evals.len(), super::CONFORMANCE_SCRIPTS.len());
        assert_eq!(runtime.drains, super::CONFORMANCE_SCRIPTS.len());
        assert_eq!(values[0], JsValue::Undefined);
    }

    #[test]
    fn seam_extension_defaults_degrade_cleanly() {
        let mut runtime = NullRuntime;
        assert!(runtime.define_global("x", JsValue::Number(1.0)).is_err());
        assert!(runtime
            .get_property(&JsValue::Undefined, "x")
            .is_err());
        assert!(runtime
            .set_property(&JsValue::Undefined, "x", JsValue::Number(1.0))
            .is_err());
        assert!(runtime
            .call_method(&JsValue::Undefined, "toString", &[])
            .is_err());
    }
}
