//! A bounded JS console driver over the `JsRuntime` seam (A4.10.2).
//!
//! One persistent runtime and one pending-input buffer: a line that parses to
//! an incomplete input keeps the buffer for the next line, a completed line
//! returns the inspected completion value and drains console lines with their
//! levels and dropped count, and a failure carries its source location.

use std::fmt;

use jawn_web_core::runtime::{JsConsoleLine, JsError, JsRuntime, JsValue};

/// Default input cap for one pending multi-line statement.
pub const DEFAULT_MAX_INPUT_BYTES: usize = 64 * 1024;

/// A console failure with its source location (A4.10.2).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConsoleError {
    pub name: String,
    pub message: String,
    pub line: Option<usize>,
    pub column: Option<usize>,
}

impl ConsoleError {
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

    fn from_js(error: JsError) -> ConsoleError {
        ConsoleError {
            name: error.name,
            message: error.message,
            line: error.line,
            column: error.column,
        }
    }
}

impl fmt::Display for ConsoleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.text())
    }
}

/// The result of submitting one line to the console.
#[derive(Clone, Debug, PartialEq)]
pub struct ConsoleTurn {
    /// The inspected completion value when the line evaluated; `None` for an
    /// incomplete input, a blank line or a failure before a value was produced.
    pub value: Option<String>,
    /// Console lines written during this turn, with their levels.
    pub console: Vec<JsConsoleLine>,
    /// Console lines dropped after the cap during this turn.
    pub dropped: usize,
    /// True when the input is incomplete and the buffer waits for more lines.
    pub incomplete: bool,
    /// The failure when parsing or evaluation failed (never set when incomplete).
    pub error: Option<ConsoleError>,
}

impl ConsoleTurn {
    fn blank() -> ConsoleTurn {
        ConsoleTurn {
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
        self.error.as_ref().map(ConsoleError::text)
    }
}

/// A persistent console over a runtime: it owns the pending multi-line input
/// but not the runtime, so the host keeps its own runtime and console policy.
#[derive(Clone, Debug)]
pub struct Console {
    buffer: String,
    max_input_bytes: usize,
}

impl Default for Console {
    fn default() -> Console {
        Console::new()
    }
}

impl Console {
    pub fn new() -> Console {
        Console {
            buffer: String::new(),
            max_input_bytes: DEFAULT_MAX_INPUT_BYTES,
        }
    }

    /// The pending multi-line input, empty between complete statements.
    pub fn pending_input(&self) -> &str {
        &self.buffer
    }

    /// True while an incomplete statement waits for more lines.
    pub fn is_continuing(&self) -> bool {
        !self.buffer.is_empty()
    }

    /// Drop pending incomplete input.
    pub fn reset(&mut self) {
        self.buffer.clear();
    }

    /// Cap one pending multi-line statement in bytes.
    pub fn set_input_limit(&mut self, max_bytes: usize) {
        self.max_input_bytes = max_bytes.max(1);
    }

    /// Submit one line against `runtime`. Incomplete input is kept in the
    /// buffer and returns `incomplete: true`; a completed line returns the
    /// inspected value and drains the console; a failure returns the located
    /// error.
    pub fn evaluate(&mut self, runtime: &mut dyn JsRuntime, line: &str) -> ConsoleTurn {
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
            return ConsoleTurn::blank();
        }
        if candidate.len() > self.max_input_bytes {
            self.buffer.clear();
            let (console, dropped) = runtime.take_console_entries();
            return ConsoleTurn {
                value: None,
                console,
                dropped,
                incomplete: false,
                error: Some(ConsoleError {
                    name: "Error".to_string(),
                    message: format!("input is longer than {} bytes", self.max_input_bytes),
                    line: None,
                    column: None,
                }),
            };
        }
        let result = runtime.eval(&candidate);
        let (console, dropped) = runtime.take_console_entries();
        match result {
            Ok(value) => {
                self.buffer.clear();
                let inspected = runtime
                    .inspect(&value)
                    .unwrap_or_else(|_| format_fallback(&value));
                ConsoleTurn {
                    value: Some(inspected),
                    console,
                    dropped,
                    incomplete: false,
                    error: None,
                }
            }
            Err(error) if error.is_incomplete() => {
                self.buffer = candidate;
                ConsoleTurn {
                    value: None,
                    console,
                    dropped,
                    incomplete: true,
                    error: None,
                }
            }
            Err(error) => {
                self.buffer.clear();
                ConsoleTurn {
                    value: None,
                    console,
                    dropped,
                    incomplete: false,
                    error: Some(ConsoleError::from_js(error)),
                }
            }
        }
    }

    /// Alias for [`Console::evaluate`].
    pub fn submit(&mut self, runtime: &mut dyn JsRuntime, line: &str) -> ConsoleTurn {
        self.evaluate(runtime, line)
    }
}

/// A plain value rendering for a backend that has no inspector.
fn format_fallback(value: &JsValue) -> String {
    match value {
        JsValue::Undefined => "undefined".to_string(),
        JsValue::Null => "null".to_string(),
        JsValue::Bool(value) => value.to_string(),
        JsValue::Number(number) => {
            if number.fract() == 0.0 && number.abs() < 1e15 {
                format!("{}", *number as i64)
            } else {
                format!("{number}")
            }
        }
        JsValue::String(value) => format!("{value:?}"),
        JsValue::Object(_) => "[object]".to_string(),
    }
}
