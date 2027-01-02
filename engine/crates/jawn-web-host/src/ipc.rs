//! Content-process IPC lines for `jawn-web` (A6).
//!
//! A content process talks to the host over one line of JSON per message
//! (the same shape as `jawn-ui`'s protocol): a `hello` handshake, surface and
//! frame announcements, input and action events, crash/shutdown notices and
//! ping/pong. Lines are bounded and parsed strictly; malformed or oversized
//! messages become `IpcError` values rather than panics.

use std::collections::BTreeMap;
use std::fmt;
use std::io::{Read, Write};

use crate::process::SiteKey;

/// Longest IPC line accepted (bytes, before the trailing newline).
pub const MAX_IPC_LINE_BYTES: usize = 1024 * 1024;

/// Version carried in the `hello` handshake.
pub const IPC_PROTOCOL_VERSION: u32 = 1;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum IpcError {
    TooLarge { limit: usize },
    InvalidJson(String),
    MissingField(String),
    BadField { field: String, message: String },
    UnknownType(String),
    Io(String),
    Closed,
    Handshake(String),
}

impl fmt::Display for IpcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            IpcError::TooLarge { limit } => {
                write!(f, "IPC line exceeds the {limit} byte limit")
            }
            IpcError::InvalidJson(message) => write!(f, "invalid IPC JSON: {message}"),
            IpcError::MissingField(field) => write!(f, "IPC message is missing {field:?}"),
            IpcError::BadField { field, message } => {
                write!(f, "IPC field {field:?} is invalid: {message}")
            }
            IpcError::UnknownType(kind) => write!(f, "unknown IPC message type {kind:?}"),
            IpcError::Io(message) => write!(f, "IPC stream error: {message}"),
            IpcError::Closed => f.write_str("IPC stream closed before an answer"),
            IpcError::Handshake(message) => write!(f, "IPC handshake refused: {message}"),
        }
    }
}

impl std::error::Error for IpcError {}

/// One line-protocol message between a content process and the host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum IpcMessage {
    Hello {
        version: u32,
        site: String,
        profile: String,
    },
    Ready {
        process_id: u64,
    },
    Surface {
        window_id: u64,
        width: u32,
        height: u32,
        format: String,
    },
    Frame {
        window_id: u64,
        sequence: u64,
        damage: Option<[u32; 4]>,
    },
    Input {
        window_id: u64,
        kind: String,
        detail: String,
    },
    Action {
        window_id: u64,
        kind: String,
        target: String,
        value: String,
    },
    /// Host asks the content process to load a document into a window and
    /// render its first frame at the window's configured surface size.
    Navigate {
        window_id: u64,
        url: String,
        html: String,
    },
    /// Host asks the content process for the pixels of a window's last frame.
    Capture {
        window_id: u64,
    },
    /// Content process reply to `Capture`: the rendered frame as base64 RGB24.
    Pixels {
        window_id: u64,
        sequence: u64,
        width: u32,
        height: u32,
        format: String,
        data: String,
    },
    /// Host asks the content process to run due timers/async work.
    Pump {
        window_id: u64,
    },
    /// Content process reply to `Pump`: whether the page changed and its next
    /// wakeup deadline (epoch ms).
    Pumped {
        window_id: u64,
        changed: bool,
        next_wakeup_ms: Option<u64>,
    },
    /// Host asks the content process for the window page's accessibility
    /// walker (job 00001428).
    Accessibility {
        window_id: u64,
    },
    /// Content process reply to `Accessibility`: the flat walker encoded by
    /// `AtspiWalker::to_wire` (job 00001428).
    AccessibilityTree {
        window_id: u64,
        entries: String,
    },
    Crash {
        process_id: u64,
        reason: String,
    },
    Shutdown {
        reason: String,
    },
    Ping {
        id: u64,
    },
    Pong {
        id: u64,
    },
}

impl IpcMessage {
    pub fn type_name(&self) -> &'static str {
        match self {
            IpcMessage::Hello { .. } => "hello",
            IpcMessage::Ready { .. } => "ready",
            IpcMessage::Surface { .. } => "surface",
            IpcMessage::Frame { .. } => "frame",
            IpcMessage::Input { .. } => "input",
            IpcMessage::Action { .. } => "action",
            IpcMessage::Navigate { .. } => "navigate",
            IpcMessage::Capture { .. } => "capture",
            IpcMessage::Pixels { .. } => "pixels",
            IpcMessage::Pump { .. } => "pump",
            IpcMessage::Pumped { .. } => "pumped",
            IpcMessage::Accessibility { .. } => "accessibility",
            IpcMessage::AccessibilityTree { .. } => "accessibilityTree",
            IpcMessage::Crash { .. } => "crash",
            IpcMessage::Shutdown { .. } => "shutdown",
            IpcMessage::Ping { .. } => "ping",
            IpcMessage::Pong { .. } => "pong",
        }
    }

    /// The window a surface, frame, input or action message belongs to.
    /// Process-scoped messages (handshake, crash, shutdown, ping/pong) return
    /// `None`.
    pub fn window_id(&self) -> Option<u64> {
        match self {
            IpcMessage::Surface { window_id, .. }
            | IpcMessage::Frame { window_id, .. }
            | IpcMessage::Input { window_id, .. }
            | IpcMessage::Action { window_id, .. }
            | IpcMessage::Navigate { window_id, .. }
            | IpcMessage::Capture { window_id, .. }
            | IpcMessage::Pixels { window_id, .. }
            | IpcMessage::Pump { window_id, .. }
            | IpcMessage::Pumped { window_id, .. }
            | IpcMessage::Accessibility { window_id, .. }
            | IpcMessage::AccessibilityTree { window_id, .. } => Some(*window_id),
            _ => None,
        }
    }

    /// Encode one compact JSON object line (no trailing newline).
    pub fn to_line(&self) -> Result<String, IpcError> {
        let mut out = String::from("{\"type\":");
        out.push_str(&json_string(self.type_name()));
        match self {
            IpcMessage::Hello {
                version,
                site,
                profile,
            } => {
                field_u64(&mut out, "version", *version as u64);
                field_str(&mut out, "site", site);
                field_str(&mut out, "profile", profile);
            }
            IpcMessage::Ready { process_id } => field_u64(&mut out, "processId", *process_id),
            IpcMessage::Surface {
                window_id,
                width,
                height,
                format,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                field_u64(&mut out, "width", *width as u64);
                field_u64(&mut out, "height", *height as u64);
                field_str(&mut out, "format", format);
            }
            IpcMessage::Frame {
                window_id,
                sequence,
                damage,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                field_u64(&mut out, "sequence", *sequence);
                if let Some(rect) = damage {
                    out.push_str(",\"damage\":[");
                    for (index, value) in rect.iter().enumerate() {
                        if index > 0 {
                            out.push(',');
                        }
                        out.push_str(&value.to_string());
                    }
                    out.push(']');
                }
            }
            IpcMessage::Input {
                window_id,
                kind,
                detail,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                field_str(&mut out, "kind", kind);
                field_str(&mut out, "detail", detail);
            }
            IpcMessage::Action {
                window_id,
                kind,
                target,
                value,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                field_str(&mut out, "kind", kind);
                field_str(&mut out, "target", target);
                field_str(&mut out, "value", value);
            }
            IpcMessage::Navigate {
                window_id,
                url,
                html,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                field_str(&mut out, "url", url);
                field_str(&mut out, "html", html);
            }
            IpcMessage::Capture { window_id } => field_u64(&mut out, "windowId", *window_id),
            IpcMessage::Pixels {
                window_id,
                sequence,
                width,
                height,
                format,
                data,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                field_u64(&mut out, "sequence", *sequence);
                field_u64(&mut out, "width", *width as u64);
                field_u64(&mut out, "height", *height as u64);
                field_str(&mut out, "format", format);
                field_str(&mut out, "data", data);
            }
            IpcMessage::Pump { window_id } => field_u64(&mut out, "windowId", *window_id),
            IpcMessage::Pumped {
                window_id,
                changed,
                next_wakeup_ms,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                out.push_str(",\"changed\":");
                out.push_str(if *changed { "true" } else { "false" });
                if let Some(wakeup) = next_wakeup_ms {
                    field_u64(&mut out, "nextWakeupMs", *wakeup);
                }
            }
            IpcMessage::Accessibility { window_id } => {
                field_u64(&mut out, "windowId", *window_id);
            }
            IpcMessage::AccessibilityTree {
                window_id,
                entries,
            } => {
                field_u64(&mut out, "windowId", *window_id);
                field_str(&mut out, "entries", entries);
            }
            IpcMessage::Crash { process_id, reason } => {
                field_u64(&mut out, "processId", *process_id);
                field_str(&mut out, "reason", reason);
            }
            IpcMessage::Shutdown { reason } => field_str(&mut out, "reason", reason),
            IpcMessage::Ping { id } | IpcMessage::Pong { id } => field_u64(&mut out, "id", *id),
        }
        out.push('}');
        if out.len() > MAX_IPC_LINE_BYTES {
            return Err(IpcError::TooLarge {
                limit: MAX_IPC_LINE_BYTES,
            });
        }
        Ok(out)
    }

    /// Decode one line; surrounding whitespace and a trailing `\r` are ignored.
    pub fn from_line(line: &str) -> Result<IpcMessage, IpcError> {
        let line = line.trim();
        if line.len() > MAX_IPC_LINE_BYTES {
            return Err(IpcError::TooLarge {
                limit: MAX_IPC_LINE_BYTES,
            });
        }
        let value = parse_json(line).map_err(IpcError::InvalidJson)?;
        let JsonValue::Object(fields) = value else {
            return Err(IpcError::InvalidJson(
                "IPC message must be a JSON object".to_string(),
            ));
        };
        let kind = required_str(&fields, "type")?;
        match kind.as_str() {
            "hello" => Ok(IpcMessage::Hello {
                version: required_u64(&fields, "version")? as u32,
                site: required_str(&fields, "site")?,
                profile: required_str(&fields, "profile")?,
            }),
            "ready" => Ok(IpcMessage::Ready {
                process_id: required_u64(&fields, "processId")?,
            }),
            "surface" => Ok(IpcMessage::Surface {
                window_id: required_u64(&fields, "windowId")?,
                width: required_u64(&fields, "width")? as u32,
                height: required_u64(&fields, "height")? as u32,
                format: required_str(&fields, "format")?,
            }),
            "frame" => Ok(IpcMessage::Frame {
                window_id: required_u64(&fields, "windowId")?,
                sequence: required_u64(&fields, "sequence")?,
                damage: optional_damage(&fields, "damage")?,
            }),
            "input" => Ok(IpcMessage::Input {
                window_id: required_u64(&fields, "windowId")?,
                kind: required_str(&fields, "kind")?,
                detail: required_str(&fields, "detail")?,
            }),
            "action" => Ok(IpcMessage::Action {
                window_id: required_u64(&fields, "windowId")?,
                kind: required_str(&fields, "kind")?,
                target: required_str(&fields, "target")?,
                value: required_str(&fields, "value")?,
            }),
            "navigate" => Ok(IpcMessage::Navigate {
                window_id: required_u64(&fields, "windowId")?,
                url: required_str(&fields, "url")?,
                html: required_str(&fields, "html")?,
            }),
            "capture" => Ok(IpcMessage::Capture {
                window_id: required_u64(&fields, "windowId")?,
            }),
            "pixels" => Ok(IpcMessage::Pixels {
                window_id: required_u64(&fields, "windowId")?,
                sequence: required_u64(&fields, "sequence")?,
                width: required_u64(&fields, "width")? as u32,
                height: required_u64(&fields, "height")? as u32,
                format: required_str(&fields, "format")?,
                data: required_str(&fields, "data")?,
            }),
            "pump" => Ok(IpcMessage::Pump {
                window_id: required_u64(&fields, "windowId")?,
            }),
            "pumped" => Ok(IpcMessage::Pumped {
                window_id: required_u64(&fields, "windowId")?,
                changed: required_bool(&fields, "changed")?,
                next_wakeup_ms: optional_u64(&fields, "nextWakeupMs")?,
            }),
            "accessibility" => Ok(IpcMessage::Accessibility {
                window_id: required_u64(&fields, "windowId")?,
            }),
            "accessibilityTree" => Ok(IpcMessage::AccessibilityTree {
                window_id: required_u64(&fields, "windowId")?,
                entries: required_str(&fields, "entries")?,
            }),
            "crash" => Ok(IpcMessage::Crash {
                process_id: required_u64(&fields, "processId")?,
                reason: required_str(&fields, "reason")?,
            }),
            "shutdown" => Ok(IpcMessage::Shutdown {
                reason: required_str(&fields, "reason")?,
            }),
            "ping" => Ok(IpcMessage::Ping {
                id: required_u64(&fields, "id")?,
            }),
            "pong" => Ok(IpcMessage::Pong {
                id: required_u64(&fields, "id")?,
            }),
            other => Err(IpcError::UnknownType(other.to_string())),
        }
    }
}

/// A line-framed IPC connection between the host and one content process.
///
/// `send` writes one JSON line per message and flushes; `recv` reads bounded
/// lines into `IpcMessage` values. The stream can be a Unix socket pair, an
/// in-memory buffer in tests, or any other `Read + Write` transport.
pub struct IpcChannel<S> {
    stream: S,
    pending: Vec<u8>,
    max_line_bytes: usize,
}

impl<S: Read + Write> IpcChannel<S> {
    pub fn new(stream: S) -> IpcChannel<S> {
        IpcChannel::with_limit(stream, MAX_IPC_LINE_BYTES)
    }

    pub fn with_limit(stream: S, max_line_bytes: usize) -> IpcChannel<S> {
        IpcChannel {
            stream,
            pending: Vec::new(),
            max_line_bytes: max_line_bytes.max(1),
        }
    }

    pub fn into_inner(self) -> S {
        self.stream
    }

    pub fn stream(&self) -> &S {
        &self.stream
    }

    /// Write one message as a JSON line and flush it.
    pub fn send(&mut self, message: &IpcMessage) -> Result<(), IpcError> {
        let line = message.to_line()?;
        if line.len() > self.max_line_bytes {
            return Err(IpcError::TooLarge {
                limit: self.max_line_bytes,
            });
        }
        self.stream
            .write_all(line.as_bytes())
            .map_err(|error| IpcError::Io(error.to_string()))?;
        self.stream
            .write_all(b"\n")
            .map_err(|error| IpcError::Io(error.to_string()))?;
        self.stream
            .flush()
            .map_err(|error| IpcError::Io(error.to_string()))?;
        Ok(())
    }

    /// Read the next complete line and decode it. A line over the limit is a
    /// typed `TooLarge` error, and EOF before any line is `Closed`.
    pub fn recv(&mut self) -> Result<IpcMessage, IpcError> {
        loop {
            if let Some(newline) = self.pending.iter().position(|&byte| byte == b'\n') {
                let mut line: Vec<u8> = self.pending.drain(..=newline).collect();
                line.pop();
                if line.last() == Some(&b'\r') {
                    line.pop();
                }
                let text = String::from_utf8(line).map_err(|_| {
                    IpcError::InvalidJson("IPC line is not valid UTF-8".to_string())
                })?;
                return IpcMessage::from_line(&text);
            }
            if self.pending.len() > self.max_line_bytes {
                self.pending.clear();
                return Err(IpcError::TooLarge {
                    limit: self.max_line_bytes,
                });
            }
            let mut buffer = [0u8; 4096];
            let read = self
                .stream
                .read(&mut buffer)
                .map_err(|error| IpcError::Io(error.to_string()))?;
            if read == 0 {
                if self.pending.is_empty() {
                    return Err(IpcError::Closed);
                }
                let text = String::from_utf8(std::mem::take(&mut self.pending))
                    .map_err(|_| IpcError::InvalidJson("IPC line is not valid UTF-8".to_string()))?;
                let trimmed = text.trim();
                if trimmed.is_empty() {
                    return Err(IpcError::Closed);
                }
                return IpcMessage::from_line(trimmed);
            }
            self.pending.extend_from_slice(&buffer[..read]);
        }
    }

    /// Content-process side of the handshake: send `hello` and wait for `ready`.
    pub fn hello(&mut self, site: &str, profile: &str) -> Result<u64, IpcError> {
        self.send(&IpcMessage::Hello {
            version: IPC_PROTOCOL_VERSION,
            site: site.to_string(),
            profile: profile.to_string(),
        })?;
        match self.recv()? {
            IpcMessage::Ready { process_id } => Ok(process_id),
            IpcMessage::Shutdown { reason } => Err(IpcError::Handshake(format!(
                "content process shut down during handshake: {reason}"
            ))),
            other => Err(IpcError::Handshake(format!(
                "expected ready, got {}",
                other.type_name()
            ))),
        }
    }

    /// Host side of the handshake: require a `hello` for the negotiated
    /// protocol version and expected site/profile, then answer `ready`.
    pub fn accept_handshake(
        &mut self,
        expected: &SiteKey,
        process_id: u64,
    ) -> Result<IpcMessage, IpcError> {
        let hello = self.recv()?;
        let IpcMessage::Hello {
            version,
            site,
            profile,
        } = &hello
        else {
            return Err(IpcError::Handshake(format!(
                "expected hello, got {}",
                hello.type_name()
            )));
        };
        if *version != IPC_PROTOCOL_VERSION {
            return Err(IpcError::Handshake(format!(
                "unsupported protocol version {version}"
            )));
        }
        if site != &expected.origin || profile != &expected.profile {
            return Err(IpcError::Handshake(format!(
                "hello site {site}:{profile} does not match {}:{}",
                expected.origin, expected.profile
            )));
        }
        self.send(&IpcMessage::Ready { process_id })?;
        Ok(hello)
    }

    /// Send a ping and wait for the matching pong.
    pub fn ping(&mut self, id: u64) -> Result<(), IpcError> {
        self.send(&IpcMessage::Ping { id })?;
        match self.recv()? {
            IpcMessage::Pong { id: got } if got == id => Ok(()),
            other => Err(IpcError::Handshake(format!(
                "expected pong {id}, got {}",
                other.type_name()
            ))),
        }
    }
}

fn field_u64(out: &mut String, name: &str, value: u64) {
    out.push(',');
    out.push_str(&json_string(name));
    out.push(':');
    out.push_str(&value.to_string());
}

fn field_str(out: &mut String, name: &str, value: &str) {
    out.push(',');
    out.push_str(&json_string(name));
    out.push(':');
    out.push_str(&json_string(value));
}

fn json_string(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            ch if ch < '\u{20}' => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}

fn required_str(
    fields: &BTreeMap<String, JsonValue>,
    name: &str,
) -> Result<String, IpcError> {
    match fields.get(name) {
        Some(JsonValue::String(value)) => Ok(value.clone()),
        Some(_) => Err(IpcError::BadField {
            field: name.to_string(),
            message: "expected a string".to_string(),
        }),
        None => Err(IpcError::MissingField(name.to_string())),
    }
}

fn required_u64(fields: &BTreeMap<String, JsonValue>, name: &str) -> Result<u64, IpcError> {
    match fields.get(name) {
        Some(JsonValue::Number(value)) => number_to_u64(*value, name),
        Some(_) => Err(IpcError::BadField {
            field: name.to_string(),
            message: "expected a non-negative integer".to_string(),
        }),
        None => Err(IpcError::MissingField(name.to_string())),
    }
}

fn required_bool(
    fields: &BTreeMap<String, JsonValue>,
    name: &str,
) -> Result<bool, IpcError> {
    match fields.get(name) {
        Some(JsonValue::Bool(value)) => Ok(*value),
        Some(_) => Err(IpcError::BadField {
            field: name.to_string(),
            message: "expected a boolean".to_string(),
        }),
        None => Err(IpcError::MissingField(name.to_string())),
    }
}

fn optional_u64(
    fields: &BTreeMap<String, JsonValue>,
    name: &str,
) -> Result<Option<u64>, IpcError> {
    match fields.get(name) {
        None | Some(JsonValue::Null) => Ok(None),
        Some(JsonValue::Number(value)) => Ok(Some(number_to_u64(*value, name)?)),
        Some(_) => Err(IpcError::BadField {
            field: name.to_string(),
            message: "expected a non-negative integer".to_string(),
        }),
    }
}

fn optional_damage(
    fields: &BTreeMap<String, JsonValue>,
    name: &str,
) -> Result<Option<[u32; 4]>, IpcError> {
    match fields.get(name) {
        None | Some(JsonValue::Null) => Ok(None),
        Some(JsonValue::Array(items)) => {
            if items.len() != 4 {
                return Err(IpcError::BadField {
                    field: name.to_string(),
                    message: "damage must have four numbers".to_string(),
                });
            }
            let mut rect = [0u32; 4];
            for (index, item) in items.iter().enumerate() {
                let JsonValue::Number(value) = item else {
                    return Err(IpcError::BadField {
                        field: name.to_string(),
                        message: "damage values must be numbers".to_string(),
                    });
                };
                rect[index] = number_to_u64(*value, name)? as u32;
            }
            Ok(Some(rect))
        }
        Some(_) => Err(IpcError::BadField {
            field: name.to_string(),
            message: "damage must be an array".to_string(),
        }),
    }
}

fn number_to_u64(value: f64, field: &str) -> Result<u64, IpcError> {
    if !value.is_finite() || value < 0.0 || value.fract() != 0.0 || value > u64::MAX as f64 {
        return Err(IpcError::BadField {
            field: field.to_string(),
            message: "expected a non-negative integer".to_string(),
        });
    }
    Ok(value as u64)
}

#[derive(Clone, Debug, PartialEq)]
enum JsonValue {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Array(Vec<JsonValue>),
    Object(BTreeMap<String, JsonValue>),
}

struct Parser<'a> {
    bytes: &'a [u8],
    index: usize,
    depth: usize,
}

const MAX_JSON_DEPTH: usize = 32;

fn parse_json(text: &str) -> Result<JsonValue, String> {
    let mut parser = Parser {
        bytes: text.as_bytes(),
        index: 0,
        depth: 0,
    };
    let value = parser.parse_value()?;
    parser.skip_whitespace();
    if parser.index != parser.bytes.len() {
        return Err(format!("trailing text at byte {}", parser.index));
    }
    Ok(value)
}

impl<'a> Parser<'a> {
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.index).copied()
    }

    fn skip_whitespace(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\r' | b'\n')) {
            self.index += 1;
        }
    }

    fn parse_value(&mut self) -> Result<JsonValue, String> {
        self.skip_whitespace();
        match self.peek() {
            Some(b'{') => self.parse_object(),
            Some(b'[') => self.parse_array(),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b't') => {
                self.expect_literal("true")?;
                Ok(JsonValue::Bool(true))
            }
            Some(b'f') => {
                self.expect_literal("false")?;
                Ok(JsonValue::Bool(false))
            }
            Some(b'n') => {
                self.expect_literal("null")?;
                Ok(JsonValue::Null)
            }
            Some(b'-' | b'0'..=b'9') => self.parse_number().map(JsonValue::Number),
            Some(other) => Err(format!(
                "unexpected byte {:?} at {}",
                other as char, self.index
            )),
            None => Err("unexpected end of JSON".to_string()),
        }
    }

    fn expect_literal(&mut self, literal: &str) -> Result<(), String> {
        if self.bytes[self.index..].starts_with(literal.as_bytes()) {
            self.index += literal.len();
            Ok(())
        } else {
            Err(format!("expected {literal:?} at byte {}", self.index))
        }
    }

    fn enter(&mut self) -> Result<(), String> {
        self.depth += 1;
        if self.depth > MAX_JSON_DEPTH {
            return Err("JSON nesting is too deep".to_string());
        }
        Ok(())
    }

    fn parse_object(&mut self) -> Result<JsonValue, String> {
        self.enter()?;
        self.index += 1;
        let mut fields = BTreeMap::new();
        self.skip_whitespace();
        if self.peek() == Some(b'}') {
            self.index += 1;
            self.depth -= 1;
            return Ok(JsonValue::Object(fields));
        }
        loop {
            self.skip_whitespace();
            if self.peek() != Some(b'"') {
                return Err(format!("expected object key at byte {}", self.index));
            }
            let key = self.parse_string()?;
            self.skip_whitespace();
            if self.peek() != Some(b':') {
                return Err(format!("expected ':' at byte {}", self.index));
            }
            self.index += 1;
            let value = self.parse_value()?;
            fields.insert(key, value);
            self.skip_whitespace();
            match self.peek() {
                Some(b',') => {
                    self.index += 1;
                }
                Some(b'}') => {
                    self.index += 1;
                    self.depth -= 1;
                    return Ok(JsonValue::Object(fields));
                }
                Some(other) => {
                    return Err(format!(
                        "expected ',' or '}}' at byte {} (found {:?})",
                        self.index, other as char
                    ));
                }
                None => return Err("unterminated JSON object".to_string()),
            }
        }
    }

    fn parse_array(&mut self) -> Result<JsonValue, String> {
        self.enter()?;
        self.index += 1;
        let mut items = Vec::new();
        self.skip_whitespace();
        if self.peek() == Some(b']') {
            self.index += 1;
            self.depth -= 1;
            return Ok(JsonValue::Array(items));
        }
        loop {
            items.push(self.parse_value()?);
            self.skip_whitespace();
            match self.peek() {
                Some(b',') => {
                    self.index += 1;
                }
                Some(b']') => {
                    self.index += 1;
                    self.depth -= 1;
                    return Ok(JsonValue::Array(items));
                }
                Some(other) => {
                    return Err(format!(
                        "expected ',' or ']' at byte {} (found {:?})",
                        self.index, other as char
                    ));
                }
                None => return Err("unterminated JSON array".to_string()),
            }
        }
    }

    fn parse_string(&mut self) -> Result<String, String> {
        self.index += 1; // opening quote
        let mut out = String::new();
        loop {
            let Some(byte) = self.peek() else {
                return Err("unterminated JSON string".to_string());
            };
            if byte == b'"' {
                self.index += 1;
                return Ok(out);
            }
            if byte == b'\\' {
                self.index += 1;
                let Some(escape) = self.peek() else {
                    return Err("unterminated JSON escape".to_string());
                };
                self.index += 1;
                match escape {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{08}'),
                    b'f' => out.push('\u{0c}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        if self.index + 4 > self.bytes.len() {
                            return Err("short \\u escape in JSON string".to_string());
                        }
                        let hex = std::str::from_utf8(&self.bytes[self.index..self.index + 4])
                            .map_err(|_| "bad \\u escape in JSON string".to_string())?;
                        let code = u32::from_str_radix(hex, 16)
                            .map_err(|_| "bad \\u escape in JSON string".to_string())?;
                        self.index += 4;
                        let ch = char::from_u32(code).ok_or_else(|| {
                            "\\u escape is not a Unicode scalar".to_string()
                        })?;
                        out.push(ch);
                    }
                    other => {
                        return Err(format!("unknown JSON escape \\{}", other as char));
                    }
                }
                continue;
            }
            if byte < 0x20 {
                return Err("control character in JSON string".to_string());
            }
            let ch = std::str::from_utf8(&self.bytes[self.index..])
                .map_err(|_| "invalid UTF-8 in JSON string".to_string())?
                .chars()
                .next()
                .ok_or_else(|| "invalid UTF-8 in JSON string".to_string())?;
            out.push(ch);
            self.index += ch.len_utf8();
        }
    }

    fn parse_number(&mut self) -> Result<f64, String> {
        let start = self.index;
        if self.peek() == Some(b'-') {
            self.index += 1;
        }
        while matches!(self.peek(), Some(b'0'..=b'9')) {
            self.index += 1;
        }
        if self.peek() == Some(b'.') {
            self.index += 1;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.index += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.index += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.index += 1;
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.index += 1;
            }
        }
        let text = std::str::from_utf8(&self.bytes[start..self.index])
            .map_err(|_| "bad JSON number".to_string())?;
        text.parse::<f64>()
            .map_err(|_| format!("bad JSON number {text:?}"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_message_roundtrips_through_one_json_line() {
        let messages = vec![
            IpcMessage::Hello {
                version: IPC_PROTOCOL_VERSION,
                site: "https://example.test".to_string(),
                profile: "default".to_string(),
            },
            IpcMessage::Ready { process_id: 7 },
            IpcMessage::Surface {
                window_id: 12,
                width: 1280,
                height: 720,
                format: "argb8888".to_string(),
            },
            IpcMessage::Frame {
                window_id: 12,
                sequence: 9,
                damage: Some([1, 2, 300, 400]),
            },
            IpcMessage::Frame {
                window_id: 12,
                sequence: 10,
                damage: None,
            },
            IpcMessage::Input {
                window_id: 12,
                kind: "key".to_string(),
                detail: "Enter \u{1f680}".to_string(),
            },
            IpcMessage::Action {
                window_id: 12,
                kind: "press".to_string(),
                target: "clock.refresh".to_string(),
                value: "title \"quoted\"\nline".to_string(),
            },
            IpcMessage::Navigate {
                window_id: 12,
                url: "https://example.test/app".to_string(),
                html: "<p class=\"x\">hi</p>\n<script>1 < 2</script>".to_string(),
            },
            IpcMessage::Crash {
                process_id: 7,
                reason: "panic in script".to_string(),
            },
            IpcMessage::Shutdown {
                reason: "host closed".to_string(),
            },
            IpcMessage::Ping { id: 42 },
            IpcMessage::Pong { id: 42 },
        ];
        for message in messages {
            let line = message.to_line().unwrap();
            assert!(!line.contains('\n'), "line must stay one line: {line}");
            assert!(line.starts_with("{\"type\":"), "{line}");
            let decoded = IpcMessage::from_line(&line).unwrap();
            assert_eq!(decoded, message);
            assert_eq!(
                IpcMessage::from_line(&format!("{line}\r\n")).unwrap(),
                message
            );
        }
    }

    #[test]
    fn malformed_or_invalid_messages_are_typed_errors() {
        assert!(matches!(
            IpcMessage::from_line("not json"),
            Err(IpcError::InvalidJson(_))
        ));
        assert!(matches!(
            IpcMessage::from_line("[]"),
            Err(IpcError::InvalidJson(_))
        ));
        assert!(matches!(
            IpcMessage::from_line("{\"type\":\"ping\"}"),
            Err(IpcError::MissingField(field)) if field == "id"
        ));
        assert!(matches!(
            IpcMessage::from_line("{\"type\":\"ping\",\"id\":\"x\"}"),
            Err(IpcError::BadField { .. })
        ));
        assert!(matches!(
            IpcMessage::from_line("{\"type\":\"ping\",\"id\":-1}"),
            Err(IpcError::BadField { .. })
        ));
        assert!(matches!(
            IpcMessage::from_line("{\"type\":\"ping\",\"id\":1.5}"),
            Err(IpcError::BadField { .. })
        ));
        assert!(matches!(
            IpcMessage::from_line("{\"type\":\"bogus\"}"),
            Err(IpcError::UnknownType(kind)) if kind == "bogus"
        ));
        assert!(matches!(
            IpcMessage::from_line(
                "{\"type\":\"frame\",\"windowId\":1,\"sequence\":2,\"damage\":[1,2,3]}"
            ),
            Err(IpcError::BadField { .. })
        ));
        let huge = format!(
            "{{\"type\":\"ping\",\"id\":1,\"pad\":\"{}\"}}",
            "x".repeat(MAX_IPC_LINE_BYTES)
        );
        assert!(matches!(
            IpcMessage::from_line(&huge),
            Err(IpcError::TooLarge { .. })
        ));
        let long = IpcMessage::Shutdown {
            reason: "x".repeat(MAX_IPC_LINE_BYTES),
        };
        assert!(matches!(long.to_line(), Err(IpcError::TooLarge { .. })));
    }

    #[test]
    fn unknown_fields_are_ignored_and_strings_decode_escapes() {
        let decoded = IpcMessage::from_line(
            "{\"type\":\"action\",\"windowId\":3,\"kind\":\"press\",\"target\":\"go\",\
             \"value\":\"tab\\tquote\\\"\",\"future\":true,\"nested\":{\"x\":[1,2]}}",
        )
        .unwrap();
        assert_eq!(
            decoded,
            IpcMessage::Action {
                window_id: 3,
                kind: "press".to_string(),
                target: "go".to_string(),
                value: "tab\tquote\"".to_string(),
            }
        );
    }

    #[test]
    fn channel_sends_and_receives_lines_and_bounds_them() {
        use std::io::Cursor;

        let mut bytes = Vec::new();
        let message = IpcMessage::Surface {
            window_id: 3,
            width: 640,
            height: 480,
            format: "argb8888".to_string(),
        };
        let line = message.to_line().unwrap();
        bytes.extend_from_slice(line.as_bytes());
        bytes.extend_from_slice(b"\r\n");
        bytes.extend_from_slice(
            IpcMessage::Pong { id: 7 }.to_line().unwrap().as_bytes(),
        );
        let mut channel = IpcChannel::new(Cursor::new(bytes));
        assert_eq!(channel.recv().unwrap(), message);
        assert_eq!(channel.recv().unwrap(), IpcMessage::Pong { id: 7 });
        assert!(matches!(channel.recv(), Err(IpcError::Closed)));

        let mut oversized = IpcChannel::with_limit(Cursor::new(vec![b'x'; 64]), 8);
        assert!(matches!(
            oversized.recv(),
            Err(IpcError::TooLarge { limit: 8 })
        ));
    }

    #[cfg(unix)]
    #[test]
    fn unix_socket_pair_handshakes_and_exchanges_messages() {
        use std::os::unix::net::UnixStream;
        use std::thread;

        let (host_stream, child_stream) = UnixStream::pair().unwrap();
        let mut host = IpcChannel::new(host_stream);
        let child = thread::spawn(move || {
            let mut channel = IpcChannel::new(child_stream);
            assert_eq!(
                channel.hello("https://example.test", "default").unwrap(),
                9
            );
            channel
                .send(&IpcMessage::Action {
                    window_id: 2,
                    kind: "press".to_string(),
                    target: "clock.refresh".to_string(),
                    value: "".to_string(),
                })
                .unwrap();
            channel.ping(3).unwrap();
        });
        let site = SiteKey::new("https://example.test", "default");
        let hello = host.accept_handshake(&site, 9).unwrap();
        assert_eq!(
            hello,
            IpcMessage::Hello {
                version: IPC_PROTOCOL_VERSION,
                site: "https://example.test".to_string(),
                profile: "default".to_string(),
            }
        );
        assert_eq!(
            host.recv().unwrap(),
            IpcMessage::Action {
                window_id: 2,
                kind: "press".to_string(),
                target: "clock.refresh".to_string(),
                value: "".to_string(),
            }
        );
        assert_eq!(host.recv().unwrap(), IpcMessage::Ping { id: 3 });
        host.send(&IpcMessage::Pong { id: 3 }).unwrap();
        child.join().unwrap();
    }

    #[test]
    fn handshake_refuses_wrong_site_version_and_greeting() {
        use std::io::Cursor;

        let wrong_site = IpcMessage::Hello {
            version: IPC_PROTOCOL_VERSION,
            site: "https://other.test".to_string(),
            profile: "default".to_string(),
        };
        let mut channel = IpcChannel::new(Cursor::new(
            format!("{}\n", wrong_site.to_line().unwrap()).into_bytes(),
        ));
        assert!(matches!(
            channel.accept_handshake(&SiteKey::new("https://example.test", "default"), 1),
            Err(IpcError::Handshake(_))
        ));

        let old_version = IpcMessage::Hello {
            version: IPC_PROTOCOL_VERSION + 1,
            site: "https://example.test".to_string(),
            profile: "default".to_string(),
        };
        let mut channel = IpcChannel::new(Cursor::new(
            format!("{}\n", old_version.to_line().unwrap()).into_bytes(),
        ));
        assert!(matches!(
            channel.accept_handshake(&SiteKey::new("https://example.test", "default"), 1),
            Err(IpcError::Handshake(_))
        ));

        let mut channel = IpcChannel::new(Cursor::new(
            format!("{}\n", IpcMessage::Ping { id: 1 }.to_line().unwrap()).into_bytes(),
        ));
        assert!(matches!(
            channel.accept_handshake(&SiteKey::new("https://example.test", "default"), 1),
            Err(IpcError::Handshake(_))
        ));
    }

    #[test]
    fn window_scoped_messages_report_their_window() {
        assert_eq!(
            IpcMessage::Surface {
                window_id: 4,
                width: 10,
                height: 20,
                format: "argb8888".to_string(),
            }
            .window_id(),
            Some(4)
        );
        assert_eq!(
            IpcMessage::Frame {
                window_id: 5,
                sequence: 1,
                damage: None,
            }
            .window_id(),
            Some(5)
        );
        assert_eq!(
            IpcMessage::Input {
                window_id: 6,
                kind: "key".to_string(),
                detail: "a".to_string(),
            }
            .window_id(),
            Some(6)
        );
        assert_eq!(
            IpcMessage::Action {
                window_id: 7,
                kind: "press".to_string(),
                target: "go".to_string(),
                value: String::new(),
            }
            .window_id(),
            Some(7)
        );
        assert_eq!(
            IpcMessage::Navigate {
                window_id: 8,
                url: "https://example.test/".to_string(),
                html: String::new(),
            }
            .window_id(),
            Some(8)
        );
        assert_eq!(IpcMessage::Ping { id: 1 }.window_id(), None);
        assert_eq!(
            IpcMessage::Shutdown {
                reason: "done".to_string()
            }
            .window_id(),
            None
        );
    }
}
