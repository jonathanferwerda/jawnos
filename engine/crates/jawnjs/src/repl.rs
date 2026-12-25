//! Bounded REPL driver over one persistent `jawnjs::Runtime` (A4.10.1).
//!
//! A Terminal console sends a line at a time and needs a persistent runtime
//! (globals survive between lines), an incomplete-input continuation, an
//! inspected completion value, a drained console with levels, an interrupt for
//! a runaway eval, and errors that name their source location. `Repl` is that
//! state machine over `Runtime`'s A4.10.0 surface.

use std::fmt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use crate::runtime::{
    ConsoleLine, Runtime, INSPECT_MAX_CHARS, INSPECT_MAX_DEPTH, INSPECT_MAX_ITEMS,
};
use crate::JsError;

/// Default input cap for one pending multi-line statement.
pub const DEFAULT_MAX_INPUT_BYTES: usize = 64 * 1024;
/// Default console line cap for a REPL session.
pub const DEFAULT_MAX_CONSOLE_LINES: usize = 200;
/// Default byte cap for one console line.
pub const DEFAULT_MAX_CONSOLE_LINE_BYTES: usize = 2048;

/// A failure reported to the REPL caller, with its source location.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReplError {
    pub name: String,
    pub message: String,
    pub line: Option<usize>,
    pub column: Option<usize>,
}

impl ReplError {
    pub fn new(message: impl Into<String>) -> ReplError {
        ReplError {
            name: "Error".to_string(),
            message: message.into(),
            line: None,
            column: None,
        }
    }

    fn from_js(error: JsError) -> ReplError {
        ReplError {
            name: error.name,
            message: error.message,
            line: error.line,
            column: error.column,
        }
    }

    /// The error as the console prints it, naming the location once.
    pub fn text(&self) -> String {
        let mut out = if self.name.is_empty() || self.name == "Error" {
            self.message.clone()
        } else {
            format!("{}: {}", self.name, self.message)
        };
        if !out.contains("line ") {
            match (self.line, self.column) {
                (Some(line), Some(column)) => out = format!("{out} (line {line}, column {column})"),
                (Some(line), None) => out = format!("{out} (line {line})"),
                _ => {}
            }
        }
        out
    }
}

impl fmt::Display for ReplError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.text())
    }
}

/// The result of submitting one line to the REPL.
#[derive(Clone, Debug, PartialEq)]
pub struct ReplTurn {
    /// The inspected completion value when the input evaluated; `None` for an
    /// incomplete input, a blank line or a failure before a value was produced.
    pub value: Option<String>,
    /// Console lines written during this turn, with their levels.
    pub console: Vec<ConsoleLine>,
    /// Console lines dropped after the cap during this turn.
    pub dropped: usize,
    /// True when the input is incomplete and the buffer waits for more lines.
    pub incomplete: bool,
    /// The failure when parsing or evaluation failed (never set when incomplete).
    pub error: Option<ReplError>,
}

impl ReplTurn {
    fn blank() -> ReplTurn {
        ReplTurn {
            value: None,
            console: Vec::new(),
            dropped: 0,
            incomplete: false,
            error: None,
        }
    }

    pub fn is_incomplete(&self) -> bool {
        self.incomplete
    }

    pub fn is_error(&self) -> bool {
        self.error.is_some()
    }

    pub fn is_value(&self) -> bool {
        self.value.is_some()
    }

    /// The formatted failure, or `None` when the turn did not fail.
    pub fn error_text(&self) -> Option<String> {
        self.error.as_ref().map(ReplError::text)
    }
}

/// A persistent REPL session over one `jawnjs::Runtime`.
pub struct Repl {
    runtime: Runtime,
    buffer: String,
    max_input_bytes: usize,
    max_inspect_depth: usize,
    max_inspect_items: usize,
    max_inspect_chars: usize,
    interrupt: Arc<AtomicBool>,
}

impl Default for Repl {
    fn default() -> Repl {
        Repl::new()
    }
}

impl Repl {
    /// A REPL with a fresh runtime and the default caps.
    pub fn new() -> Repl {
        Repl::with_runtime(Runtime::new())
    }

    /// A REPL over an existing runtime (its globals are kept).
    pub fn with_runtime(mut runtime: Runtime) -> Repl {
        runtime.set_console_limits(DEFAULT_MAX_CONSOLE_LINES, DEFAULT_MAX_CONSOLE_LINE_BYTES);
        let interrupt = runtime.interrupt_handle();
        Repl {
            runtime,
            buffer: String::new(),
            max_input_bytes: DEFAULT_MAX_INPUT_BYTES,
            max_inspect_depth: INSPECT_MAX_DEPTH,
            max_inspect_items: INSPECT_MAX_ITEMS,
            max_inspect_chars: INSPECT_MAX_CHARS,
            interrupt,
        }
    }

    pub fn runtime(&self) -> &Runtime {
        &self.runtime
    }

    pub fn runtime_mut(&mut self) -> &mut Runtime {
        &mut self.runtime
    }

    /// The pending multi-line input, empty between complete statements.
    pub fn pending_input(&self) -> &str {
        &self.buffer
    }

    /// True while an incomplete statement waits for more lines.
    pub fn is_continuing(&self) -> bool {
        !self.buffer.is_empty()
    }

    /// Drop pending input, console lines and any pending interrupt; globals stay.
    pub fn reset(&mut self) {
        self.buffer.clear();
        self.runtime.clear_console_lines();
        self.runtime.clear_interrupt();
    }

    /// Cap retained console lines and bytes per line.
    pub fn set_console_limits(&mut self, max_lines: usize, max_line_bytes: usize) {
        self.runtime.set_console_limits(max_lines, max_line_bytes);
    }

    /// Cap one pending multi-line statement in bytes.
    pub fn set_input_limit(&mut self, max_bytes: usize) {
        self.max_input_bytes = max_bytes.max(1);
    }

    /// Cap the inspected value's depth, items and characters.
    pub fn set_inspect_limits(&mut self, max_depth: usize, max_items: usize, max_chars: usize) {
        self.max_inspect_depth = max_depth.max(1);
        self.max_inspect_items = max_items.max(1);
        self.max_inspect_chars = max_chars.max(1);
    }

    /// The shared interrupt flag; set it from another thread while `evaluate`
    /// runs. `evaluate` clears the flag when it starts, like `Runtime::eval`.
    pub fn interrupt_handle(&self) -> Arc<AtomicBool> {
        Arc::clone(&self.interrupt)
    }

    pub fn interrupt(&self) {
        self.interrupt.store(true, Ordering::SeqCst);
    }

    pub fn clear_interrupt(&self) {
        self.interrupt.store(false, Ordering::SeqCst);
    }

    pub fn is_interrupted(&self) -> bool {
        self.interrupt.load(Ordering::SeqCst)
    }

    /// Submit one line. Incomplete input is kept in the buffer and returns
    /// `incomplete: true`; a completed line returns the inspected value and
    /// drains the console; a failure returns the located error.
    pub fn evaluate(&mut self, line: &str) -> ReplTurn {
        let mut candidate = if self.buffer.is_empty() {
            String::new()
        } else {
            let mut pending = std::mem::take(&mut self.buffer);
            pending.push('\n');
            pending
        };
        candidate.push_str(line);
        if candidate.trim().is_empty() {
            self.buffer.clear();
            return ReplTurn::blank();
        }
        if candidate.len() > self.max_input_bytes {
            self.buffer.clear();
            let (console, dropped) = self.drain_console();
            return ReplTurn {
                value: None,
                console,
                dropped,
                incomplete: false,
                error: Some(ReplError::new(format!(
                    "input is longer than {} bytes",
                    self.max_input_bytes
                ))),
            };
        }
        self.interrupt.store(false, Ordering::SeqCst);
        let result = self.runtime.eval(&candidate);
        let (console, dropped) = self.drain_console();
        match result {
            Ok(value) => {
                self.buffer.clear();
                let inspected = self.runtime.inspect_with_limits(
                    &value,
                    self.max_inspect_depth,
                    self.max_inspect_items,
                    self.max_inspect_chars,
                );
                ReplTurn {
                    value: Some(inspected),
                    console,
                    dropped,
                    incomplete: false,
                    error: None,
                }
            }
            Err(error) if error.is_incomplete() => {
                self.buffer = candidate;
                ReplTurn {
                    value: None,
                    console,
                    dropped,
                    incomplete: true,
                    error: None,
                }
            }
            Err(error) => {
                self.buffer.clear();
                ReplTurn {
                    value: None,
                    console,
                    dropped,
                    incomplete: false,
                    error: Some(ReplError::from_js(error)),
                }
            }
        }
    }

    /// Alias for [`Repl::evaluate`] for a caller that thinks in terms of
    /// submitting a prompt line.
    pub fn submit(&mut self, line: &str) -> ReplTurn {
        self.evaluate(line)
    }

    fn drain_console(&mut self) -> (Vec<ConsoleLine>, usize) {
        let entries = self.runtime.take_console_entries();
        let dropped = self.runtime.console_dropped();
        if dropped > 0 {
            self.runtime.clear_console_lines();
        }
        (entries, dropped)
    }
}
