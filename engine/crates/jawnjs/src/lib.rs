//! `jawnjs` — JawnOS's own dependency-free JavaScript runtime (A4.6).
//!
//! Parallel long-term track behind the same `JsRuntime` seam as the host
//! engine. It is not on the v1 critical path and is not wired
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
pub mod repl;
pub mod runtime;

pub use parser::{parse, parse_with_options, ParseOptions};
pub use repl::{Repl, ReplError, ReplTurn};
pub use runtime::{
    run_conformance_scripts, ConsoleLevel, ConsoleLine, Func, ModuleLoader, NativeFn, ObjId,
    ObjKind, ObjectData, PromiseState, Runtime, Signal, UserFn, Value, CONFORMANCE_SCRIPTS,
};
pub use runtime::{EnvId, ThreadContext, ThreadHandle, ThreadPolicy, SharedRuntime};

/// A script or host-call failure. Mirrors `jawn_web::JsError`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JsError {
    /// Error kind (ECMAScript `name`, e.g. `Error`, `TypeError`).
    pub name: String,
    pub message: String,
    /// Optional stack trace carried from the thrown error object.
    pub stack: Option<String>,
    /// 1-based source line when a parse/lex failure named one (A4.10.0).
    pub line: Option<usize>,
    /// 1-based source column when a parse/lex failure named one (A4.10.0).
    pub column: Option<usize>,
    /// True when a parse/lex failure stopped at the end of incomplete input,
    /// so a REPL should wait for more lines instead of reporting a syntax error.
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

    pub fn with_stack(mut self, stack: impl Into<String>) -> JsError {
        self.stack = Some(stack.into());
        self
    }

    /// Attach a 1-based source line and column.
    pub fn with_location(mut self, line: usize, column: usize) -> JsError {
        self.line = Some(line);
        self.column = Some(column);
        self
    }

    /// Mark this error as an incomplete-input stop for a REPL continuation.
    pub fn with_incomplete(mut self) -> JsError {
        self.incomplete = true;
        self
    }

    /// True when the failure reached the end of incomplete input.
    pub fn is_incomplete(&self) -> bool {
        self.incomplete
    }
}

impl std::fmt::Display for JsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.name.is_empty() || self.name == "Error" {
            f.write_str(&self.message)
        } else {
            write!(f, "{}: {}", self.name, self.message)
        }
    }
}

impl std::error::Error for JsError {}
