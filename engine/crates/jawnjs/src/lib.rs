//! `jawnjs` — JawnOS's own dependency-free JavaScript runtime (A4.6).
//!
//! Parallel long-term track behind the same `JsRuntime` seam as the embedded
//! SpiderMonkey/V8 backends. It is not on the v1 critical path and is not wired
//! into the default `jawn-web` build yet; the A4.7 adapter implements
//! `jawn_web::JsRuntime` for [`runtime::Runtime`] once conformance, security,
//! footprint and idle measurements clear the gate.
//!
//! The crate is `no-network`, `no-unsafe` and has zero dependencies so the
//! default engine build stays dependency-free.

pub mod ast;
pub mod lexer;
pub mod parser;
pub mod regex;
pub mod runtime;

pub use parser::{parse, parse_with_options, ParseOptions};
pub use runtime::{
    run_conformance_scripts, Func, NativeFn, ObjId, ObjKind, ObjectData, PromiseState, Runtime,
    Signal, UserFn, Value, CONFORMANCE_SCRIPTS,
};

/// A script or host-call failure. Mirrors `jawn_web::JsError`.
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
}

impl std::fmt::Display for JsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for JsError {}
