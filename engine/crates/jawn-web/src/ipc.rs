//! Content-process IPC lines for `jawn-web` (A6).
//!
//! A content process talks to the host over one line of JSON per message
//! (the same shape as `jawn-ui`'s protocol): a `hello` handshake, surface and
//! frame announcements, input and action events, crash/shutdown notices and
//! ping/pong. Lines are bounded and parsed strictly; malformed or oversized
//! messages become `IpcError` values rather than panics.

use std::collections::BTreeMap;
use std::fmt;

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
            IpcMessage::Crash { .. } => "crash",
            IpcMessage::Shutdown { .. } => "shutdown",
            IpcMessage::Ping { .. } => "ping",
            IpcMessage::Pong { .. } => "pong",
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
}
