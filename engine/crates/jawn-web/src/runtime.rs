//! The JavaScript runtime seam for `jawn-web`.
//!
//! `jawn-web` embeds a maintained JS engine (V8 or SpiderMonkey) during the
//! build and replaces it with `jawnjs`, the own Rust runtime, behind this same
//! `JsRuntime` trait. The trait stays small and object-safe so a backend can
//! live behind a Cargo feature; the default build stays dependency-free and
//! reports the missing backend through `NullRuntime`.
//!
//! Host callbacks are Rust closures registered by name. They are how the house
//! bridge, the typed route bridge and the media engines reach page script
//! without the web engine learning JawnOS routes.

use std::fmt;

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
    pub message: String,
}

impl JsError {
    pub fn new(message: impl Into<String>) -> JsError {
        JsError {
            message: message.into(),
        }
    }

    pub fn unavailable(reason: &str) -> JsError {
        JsError::new(format!("JavaScript runtime unavailable: {reason}"))
    }
}

impl fmt::Display for JsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for JsError {}

/// A Rust host function exposed as a global JavaScript function.
pub type HostFunction = Box<dyn FnMut(&[JsValue]) -> Result<JsValue, JsError> + Send + 'static>;

/// The neutral seam every JavaScript backend implements.
///
/// Backends own their isolate/context; the host calls `eval` for page script,
/// `define_host_function` for house callbacks, `call_global` for event and
/// action dispatch, and `drain_jobs` after each turn so promise jobs settle
/// before the scene is rebuilt.
pub trait JsRuntime {
    /// Backend name for diagnostics (`spidermonkey`, `v8`, `jawnjs`, `none`).
    fn name(&self) -> &str;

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

    /// A dependency-free test runtime: records scripts in order, runs
    /// registered host functions for `name()` calls, and counts job drains.
    pub(crate) struct RecordingRuntime {
        pub evals: Vec<String>,
        pub drains: usize,
        host: Vec<(String, HostFunction)>,
    }

    impl RecordingRuntime {
        pub(crate) fn new() -> RecordingRuntime {
            RecordingRuntime {
                evals: Vec::new(),
                drains: 0,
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
}
