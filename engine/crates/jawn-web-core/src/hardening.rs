//! Host-function boundary hardening for `jawn-web` (A4.5).
//!
//! Every `__jawn_*` host function and every house global crosses the engine
//! boundary from untrusted page script. This module holds the shared
//! validators so a host function refuses wrong types, missing arguments,
//! non-finite numbers, NUL bytes, oversized strings and bad registration names
//! at the boundary instead of inside shim JavaScript. It also installs the
//! integrity script that makes the installed house globals non-writable,
//! non-configurable and (for namespaces) frozen, and the re-entrancy guard
//! that caps host callbacks re-entering the engine from a callback.
//!
//! Process-level crash containment and per-machine measurements belong to
//! A4.5's later steps (and the A6 process split); this module is the
//! single-turn boundary.

use std::cell::Cell;
use std::fmt;

use crate::runtime::{HostFunction, JsError, JsRuntime, JsValue};

/// Largest string a host function accepts from page script. Larger values are
/// refused at the boundary rather than copied into engine memory.
pub const MAX_HOST_STRING_BYTES: usize = 8 * 1024 * 1024;

/// Largest host function / house global registration name.
pub const MAX_HOST_NAME_BYTES: usize = 256;

/// Largest argument count accepted by a guarded host callback.
pub const MAX_HOST_ARGS: usize = 64;

/// Maximum nested host callbacks allowed on one thread before the guard
/// refuses a re-entrant call.
pub const MAX_HOST_REENTRANCY_DEPTH: usize = 8;

/// A refusal at the host-function boundary.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BoundaryError {
    /// Fewer or more arguments than the host function accepts.
    Arity {
        min: usize,
        max: usize,
        got: usize,
    },
    /// A required argument index was not supplied.
    Missing { index: usize },
    /// The argument at `index` is not of the expected JavaScript type.
    TypeError {
        index: usize,
        expected: &'static str,
    },
    /// The string argument at `index` contains a NUL byte.
    NulByte { index: usize },
    /// The string argument at `index` exceeds [`MAX_HOST_STRING_BYTES`].
    StringTooLong {
        index: usize,
        bytes: usize,
        limit: usize,
    },
    /// A numeric argument is `NaN` or an infinity.
    NonFinite { index: usize },
    /// A registration name is empty, oversized or not a safe identifier.
    BadName { name: String, reason: &'static str },
    /// Host callbacks nested deeper than [`MAX_HOST_REENTRANCY_DEPTH`].
    Reentrancy { depth: usize, limit: usize },
}

impl BoundaryError {
    /// The argument index, when the refusal names one.
    pub fn index(&self) -> Option<usize> {
        match self {
            BoundaryError::Missing { index }
            | BoundaryError::TypeError { index, .. }
            | BoundaryError::NulByte { index }
            | BoundaryError::StringTooLong { index, .. }
            | BoundaryError::NonFinite { index } => Some(*index),
            BoundaryError::Arity { .. }
            | BoundaryError::BadName { .. }
            | BoundaryError::Reentrancy { .. } => None,
        }
    }
}

impl fmt::Display for BoundaryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            BoundaryError::Arity { min, max, got } => write!(
                f,
                "host function expects {min}..={max} arguments, got {got}"
            ),
            BoundaryError::Missing { index } => {
                write!(f, "host function argument {index} is missing")
            }
            BoundaryError::TypeError { index, expected } => {
                write!(f, "host function argument {index} must be {expected}")
            }
            BoundaryError::NulByte { index } => {
                write!(f, "host function argument {index} contains a NUL byte")
            }
            BoundaryError::StringTooLong {
                index,
                bytes,
                limit,
            } => write!(
                f,
                "host function argument {index} is {bytes} bytes, limit {limit}"
            ),
            BoundaryError::NonFinite { index } => {
                write!(f, "host function argument {index} must be a finite number")
            }
            BoundaryError::BadName { name, reason } => {
                write!(f, "invalid host function name {name:?}: {reason}")
            }
            BoundaryError::Reentrancy { depth, limit } => write!(
                f,
                "host callback re-entrancy depth {depth} exceeds limit {limit}"
            ),
        }
    }
}

impl std::error::Error for BoundaryError {}

/// Validate a string crossing the host boundary: no NUL byte, at most
/// [`MAX_HOST_STRING_BYTES`] bytes.
pub fn validate_host_string(
    value: &str,
    index: usize,
) -> Result<&str, BoundaryError> {
    if value.as_bytes().contains(&0) {
        return Err(BoundaryError::NulByte { index });
    }
    if value.len() > MAX_HOST_STRING_BYTES {
        return Err(BoundaryError::StringTooLong {
            index,
            bytes: value.len(),
            limit: MAX_HOST_STRING_BYTES,
        });
    }
    Ok(value)
}

/// Validate a host function or house global name. Names start with an ASCII
/// letter, `_` or `$` and continue with ASCII alphanumerics, `_`, `$` or `.`
/// (for namespaces such as `jawnos.route`); no control characters.
pub fn validate_host_name(name: &str) -> Result<(), BoundaryError> {
    if name.is_empty() {
        return Err(BoundaryError::BadName {
            name: name.to_string(),
            reason: "name is empty",
        });
    }
    if name.len() > MAX_HOST_NAME_BYTES {
        return Err(BoundaryError::BadName {
            name: name.to_string(),
            reason: "name is too long",
        });
    }
    let mut chars = name.chars();
    let first = chars.next().unwrap();
    if !(first.is_ascii_alphabetic() || first == '_' || first == '$') {
        return Err(BoundaryError::BadName {
            name: name.to_string(),
            reason: "first character must be a letter, '_' or '$'",
        });
    }
    for ch in chars {
        if !(ch.is_ascii_alphanumeric() || ch == '_' || ch == '$' || ch == '.') {
            return Err(BoundaryError::BadName {
                name: name.to_string(),
                reason: "name contains an unsafe character",
            });
        }
    }
    Ok(())
}

/// A typed view over the arguments a host function received.
///
/// Host callbacks validate through this view instead of matching raw
/// [`JsValue`] variants, so every boundary shares the same type, size and NUL
/// rules.
#[derive(Clone, Copy, Debug)]
pub struct HostArguments<'a> {
    values: &'a [JsValue],
}

impl<'a> HostArguments<'a> {
    pub fn new(values: &'a [JsValue]) -> HostArguments<'a> {
        HostArguments { values }
    }

    pub fn len(&self) -> usize {
        self.values.len()
    }

    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }

    pub fn values(&self) -> &'a [JsValue] {
        self.values
    }

    /// Require the argument count to be inside `min..=max`.
    pub fn require_arity(&self, min: usize, max: usize) -> Result<(), BoundaryError> {
        let got = self.values.len();
        if got < min || got > max {
            return Err(BoundaryError::Arity { min, max, got });
        }
        Ok(())
    }

    /// Require exactly `count` arguments.
    pub fn require_exact(&self, count: usize) -> Result<(), BoundaryError> {
        self.require_arity(count, count)
    }

    /// The argument at `index`, or [`BoundaryError::Missing`].
    pub fn value(&self, index: usize) -> Result<&'a JsValue, BoundaryError> {
        self.values
            .get(index)
            .ok_or(BoundaryError::Missing { index })
    }

    /// A string argument checked for NUL bytes and the size cap.
    pub fn string(&self, index: usize) -> Result<&'a str, BoundaryError> {
        let value = self.value(index)?;
        match value {
            JsValue::String(text) => validate_host_string(text, index),
            _ => Err(BoundaryError::TypeError {
                index,
                expected: "a string",
            }),
        }
    }

    /// An optional string argument (`undefined`/absent stays `None`).
    pub fn optional_string(&self, index: usize) -> Result<Option<&'a str>, BoundaryError> {
        match self.values.get(index) {
            None | Some(JsValue::Undefined) | Some(JsValue::Null) => Ok(None),
            Some(JsValue::String(_)) => self.string(index).map(Some),
            Some(_) => Err(BoundaryError::TypeError {
                index,
                expected: "a string or undefined",
            }),
        }
    }

    /// A finite number argument.
    pub fn number(&self, index: usize) -> Result<f64, BoundaryError> {
        match self.value(index)? {
            JsValue::Number(value) if value.is_finite() => Ok(*value),
            JsValue::Number(_) => Err(BoundaryError::NonFinite { index }),
            _ => Err(BoundaryError::TypeError {
                index,
                expected: "a number",
            }),
        }
    }

    /// A boolean argument.
    pub fn bool(&self, index: usize) -> Result<bool, BoundaryError> {
        match self.value(index)? {
            JsValue::Bool(value) => Ok(*value),
            _ => Err(BoundaryError::TypeError {
                index,
                expected: "a boolean",
            }),
        }
    }

    /// True when the argument is absent, `undefined` or `null`.
    pub fn is_nullish(&self, index: usize) -> bool {
        matches!(
            self.values.get(index),
            None | Some(JsValue::Undefined) | Some(JsValue::Null)
        )
    }
}

/// Run a host callback behind the boundary: enter the re-entrancy guard,
/// validate argument arity, then call. Boundary refusals become [`JsError`] so
/// a host function never unwinds into the runtime.
pub fn with_host_boundary<T>(
    args: &[JsValue],
    min: usize,
    max: usize,
    call: impl FnOnce(&HostArguments<'_>) -> Result<T, JsError>,
) -> Result<T, JsError> {
    let guard = ReentrancyGuard::enter().map_err(|error| JsError::new(error.to_string()))?;
    let arguments = HostArguments::new(args);
    arguments
        .require_arity(min, max)
        .map_err(|error| JsError::new(error.to_string()))?;
    let result = call(&arguments);
    drop(guard);
    result
}

thread_local! {
    static HOST_CALL_DEPTH: Cell<usize> = Cell::new(0);
}

/// Current nested host-callback depth on this thread.
pub fn host_call_depth() -> usize {
    HOST_CALL_DEPTH.with(|depth| depth.get())
}

/// Caps nested host callbacks on the thread they run on.
///
/// Host functions are `FnMut + Send`, so the depth lives in a thread-local
/// rather than an `Rc`; the guard decrements on drop so a refused call leaves
/// the depth unchanged.
#[derive(Debug)]
pub struct ReentrancyGuard {
    active: bool,
}

impl ReentrancyGuard {
    /// Enter one host callback frame, or refuse above
    /// [`MAX_HOST_REENTRANCY_DEPTH`].
    pub fn enter() -> Result<ReentrancyGuard, BoundaryError> {
        let depth = host_call_depth();
        if depth >= MAX_HOST_REENTRANCY_DEPTH {
            return Err(BoundaryError::Reentrancy {
                depth,
                limit: MAX_HOST_REENTRANCY_DEPTH,
            });
        }
        HOST_CALL_DEPTH.with(|cell| cell.set(depth + 1));
        Ok(ReentrancyGuard { active: true })
    }
}

impl Drop for ReentrancyGuard {
    fn drop(&mut self) {
        if self.active {
            self.active = false;
            HOST_CALL_DEPTH.with(|cell| cell.set(cell.get().saturating_sub(1)));
        }
    }
}

/// Wrap a host callback so every call crosses the shared boundary: the
/// re-entrancy guard, a bounded argument count, NUL/oversized string refusal
/// and non-finite number refusal, before the callback's own type and arity
/// checks run. Newer host surfaces register through this wrapper so an
/// unguarded `__jawn_*` callback cannot remain (A4.5 audit, job 00000056).
pub fn guard_host(mut func: HostFunction) -> HostFunction {
    Box::new(move |args: &[JsValue]| {
        with_host_boundary(args, 0, MAX_HOST_ARGS, |arguments| {
            for (index, value) in arguments.values().iter().enumerate() {
                match value {
                    JsValue::String(text) => {
                        validate_host_string(text, index)
                            .map_err(|error| JsError::new(error.to_string()))?;
                    }
                    JsValue::Number(number) => {
                        if !number.is_finite() {
                            return Err(JsError::new(
                                BoundaryError::NonFinite { index }.to_string(),
                            ));
                        }
                    }
                    _ => {}
                }
            }
            func(arguments.values())
        })
    })
}

/// JS run after the house shims install their globals: every `__jawn_*`
/// host function, `jawnos_route` and the `jawnos` namespace becomes
/// non-writable and non-configurable, and namespace objects/functions are
/// frozen so page script cannot swap a shim or regain refused authority.
pub const INTEGRITY_JS: &str = r#"(function () {
  var g = globalThis;
  if (!g || typeof Object.getOwnPropertyNames !== 'function') return;
  var names = Object.getOwnPropertyNames(g);
  for (var i = 0; i < names.length; i++) {
    var name = names[i];
    if (name === 'jawnos' || name === 'jawnos_route' || name.indexOf('__jawn_') === 0) {
      var descriptor = Object.getOwnPropertyDescriptor(g, name);
      if (!descriptor || !('value' in descriptor)) continue;
      var value = descriptor.value;
      if (value && (typeof value === 'object' || typeof value === 'function')) {
        try { Object.freeze(value); } catch (error) {}
      }
      try {
        Object.defineProperty(g, name, {
          value: value,
          writable: false,
          configurable: false,
          enumerable: false
        });
      } catch (error) {}
    }
  }
})();"#;

/// Install the integrity script on a runtime after its shims are installed.
pub fn install_integrity(runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
    runtime.eval(INTEGRITY_JS)?;
    runtime.drain_jobs()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::runtime::JsObject;

    fn strings(values: &[&str]) -> Vec<JsValue> {
        values
            .iter()
            .map(|value| JsValue::String(value.to_string()))
            .collect()
    }

    #[test]
    fn host_arguments_refuse_bad_types_nul_oversize_and_non_finite_values() {
        let values = vec![
            JsValue::Number(f64::NAN),
            JsValue::Number(f64::INFINITY),
            JsValue::String("bad\0text".to_string()),
            JsValue::String("x".repeat(MAX_HOST_STRING_BYTES + 1)),
            JsValue::Bool(true),
            JsValue::Object(JsObject(7)),
        ];
        let args = HostArguments::new(&values);
        assert_eq!(
            args.require_arity(0, 2).unwrap_err(),
            BoundaryError::Arity {
                min: 0,
                max: 2,
                got: 6
            }
        );
        assert_eq!(args.number(0), Err(BoundaryError::NonFinite { index: 0 }));
        assert_eq!(args.number(1), Err(BoundaryError::NonFinite { index: 1 }));
        assert_eq!(
            args.string(2),
            Err(BoundaryError::NulByte { index: 2 })
        );
        assert_eq!(
            args.string(3),
            Err(BoundaryError::StringTooLong {
                index: 3,
                bytes: MAX_HOST_STRING_BYTES + 1,
                limit: MAX_HOST_STRING_BYTES,
            })
        );
        assert!(matches!(args.string(4), Err(BoundaryError::TypeError { index: 4, .. })));
        assert!(matches!(
            args.number(5),
            Err(BoundaryError::TypeError { index: 5, .. })
        ));
        assert_eq!(args.bool(4), Ok(true));
        assert_eq!(args.value(6).unwrap_err(), BoundaryError::Missing { index: 6 });
        assert!(args.optional_string(7).unwrap().is_none());
        assert_eq!(
            args.string(6).unwrap_err(),
            BoundaryError::Missing { index: 6 }
        );
        assert_eq!(
            HostArguments::new(&strings(&["ok"]))
                .optional_string(0)
                .unwrap(),
            Some("ok")
        );
        assert_eq!(HostArguments::new(&strings(&["ok"])).string(0).unwrap(), "ok");
        assert_eq!(
            HostArguments::new(&values).is_nullish(9),
            true,
            "missing/nullish arguments are nullish"
        );
    }

    #[test]
    fn host_argument_names_reject_empty_control_and_prose() {
        assert!(validate_host_name("__jawn_fetch").is_ok());
        assert!(validate_host_name("jawnos.route").is_ok());
        assert!(validate_host_name("$ok_1").is_ok());
        for bad in ["", "8bad", "has space", "new\nline", "dash-name", "too:many"] {
            assert!(
                matches!(validate_host_name(bad), Err(BoundaryError::BadName { .. })),
                "{bad:?} should be refused"
            );
        }
        let long = "a".repeat(MAX_HOST_NAME_BYTES + 1);
        assert!(matches!(
            validate_host_name(&long),
            Err(BoundaryError::BadName { .. })
        ));
    }

    #[test]
    fn reentrancy_guard_caps_nested_calls_and_recovers() {
        let mut guards = Vec::new();
        for _ in 0..MAX_HOST_REENTRANCY_DEPTH {
            guards.push(ReentrancyGuard::enter().unwrap());
        }
        assert_eq!(host_call_depth(), MAX_HOST_REENTRANCY_DEPTH);
        assert_eq!(
            ReentrancyGuard::enter().unwrap_err(),
            BoundaryError::Reentrancy {
                depth: MAX_HOST_REENTRANCY_DEPTH,
                limit: MAX_HOST_REENTRANCY_DEPTH
            }
        );
        guards.pop();
        assert_eq!(host_call_depth(), MAX_HOST_REENTRANCY_DEPTH - 1);
        let guard = ReentrancyGuard::enter().unwrap();
        assert_eq!(host_call_depth(), MAX_HOST_REENTRANCY_DEPTH);
        drop(guard);
        drop(guards);
        assert_eq!(host_call_depth(), 0, "dropping guards restores the depth");
    }

    #[test]
    fn integrity_script_locks_host_globals_and_freezes_namespaces() {
        let mut runtime = RecordingRuntime::new();
        install_integrity(&mut runtime).unwrap();
        assert_eq!(runtime.evals.len(), 1);
        let script = &runtime.evals[0];
        for needle in [
            "__jawn_",
            "jawnos_route",
            "jawnos",
            "Object.getOwnPropertyNames",
            "Object.defineProperty",
            "Object.freeze",
            "writable: false",
            "configurable: false",
        ] {
            assert!(script.contains(needle), "integrity script missing {needle}");
        }
        assert_eq!(runtime.drains, 1);
    }

    #[test]
    fn with_host_boundary_maps_refusals_to_js_errors() {
        let args = strings(&["bad\0"]);
        let error = with_host_boundary(&args, 1, 1, |arguments| {
            arguments.string(0).map_err(|error| JsError::new(error.to_string()))?;
            Ok(())
        })
        .unwrap_err();
        assert!(error.message.contains("NUL byte"), "{}", error.message);

        let error = with_host_boundary(&args, 2, 2, |_| Ok(()))
            .map(|_| JsValue::Undefined)
            .unwrap_err();
        assert!(error.message.contains("expects 2..=2"), "{}", error.message);
        assert_eq!(host_call_depth(), 0, "refusals release the guard");

        let ok = with_host_boundary(&strings(&["hello"]), 1, 1, |arguments| {
            assert_eq!(arguments.string(0).unwrap(), "hello");
            Ok(JsValue::Number(1.0))
        })
        .unwrap();
        assert_eq!(ok, JsValue::Number(1.0));
    }
}
