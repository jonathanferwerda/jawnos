//! WebSocket support for `jawn-web` (A5, RFC 6455).
//!
//! The module owns the protocol: client handshake keys/validation (SHA-1 and
//! base64 without external crates), masked/unmasked frame encoding and
//! decoding, fragmented message assembly, ping/pong and close handling. The
//! client runs over a small `WebSocketStream` seam so the host can supply TCP,
//! TLS or platform sockets; `connect_tcp` wires a plain `ws://` connection and
//! the optional `native-tls` feature adds `connect_tls` for `wss://`.
//! `WebSocketHub` holds the per-page client instances, polls them non-blockingly
//! on each pump, and delivers `open`/`message`/`close`/`error` events to a
//! registered global handler; `WEBSOCKET_SHIM_JS` installs `globalThis.WebSocket`
//! over the `__jawn_ws_*` host functions.

use std::collections::{BTreeMap, VecDeque};
use std::fmt;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use jawn_web_core::hardening::{with_host_boundary, BoundaryError};
use crate::net::{resolve_url, HeaderMap, HttpRequest, HttpResponse, NetError};
use jawn_web_core::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::{parse_origin, CookieJar};

/// JavaScript that installs `globalThis.WebSocket` over the `__jawn_ws_*` host
/// functions.
pub const WEBSOCKET_SHIM_JS: &str = r#"
(function () {
  var B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  function encodeBase64(bytes) {
    var out = "";
    for (var i = 0; i < bytes.length; i += 3) {
      var b0 = bytes[i];
      var b1 = i + 1 < bytes.length ? bytes[i + 1] : 0;
      var b2 = i + 2 < bytes.length ? bytes[i + 2] : 0;
      var combined = (b0 << 16) | (b1 << 8) | b2;
      out += B64.charAt((combined >> 18) & 63);
      out += B64.charAt((combined >> 12) & 63);
      out += i + 1 < bytes.length ? B64.charAt((combined >> 6) & 63) : "=";
      out += i + 2 < bytes.length ? B64.charAt(combined & 63) : "=";
    }
    return out;
  }
  function decodeBase64(text) {
    var clean = String(text).replace(/[^A-Za-z0-9+/=]/g, "");
    var out = [];
    for (var i = 0; i + 3 < clean.length; i += 4) {
      var c0 = B64.indexOf(clean.charAt(i));
      var c1 = B64.indexOf(clean.charAt(i + 1));
      var c2 = clean.charAt(i + 2) === "=" ? 0 : B64.indexOf(clean.charAt(i + 2));
      var c3 = clean.charAt(i + 3) === "=" ? 0 : B64.indexOf(clean.charAt(i + 3));
      if (c0 < 0 || c1 < 0 || c2 < 0 || c3 < 0) return [];
      var combined = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
      out.push((combined >> 16) & 255);
      if (clean.charAt(i + 2) !== "=") out.push((combined >> 8) & 255);
      if (clean.charAt(i + 3) !== "=") out.push(combined & 255);
    }
    return out;
  }
  function binaryBytes(data) {
    if (typeof ArrayBuffer === "undefined" || data === null || data === undefined) return null;
    if (data instanceof ArrayBuffer) return new Uint8Array(data);
    if (ArrayBuffer.isView && ArrayBuffer.isView(data)) {
      return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    }
    return null;
  }
  function binaryPayload(mode, base64) {
    var bytes = decodeBase64(base64);
    if (mode === "arraybuffer" && typeof Uint8Array !== "undefined") {
      var view = new Uint8Array(bytes.length);
      for (var i = 0; i < bytes.length; i++) view[i] = bytes[i];
      return view.buffer;
    }
    if (mode === "blob" && typeof Blob !== "undefined" && typeof Uint8Array !== "undefined") {
      return new Blob([ new Uint8Array(bytes) ]);
    }
    var text = "";
    for (var j = 0; j < bytes.length; j++) text += String.fromCharCode(bytes[j]);
    return text;
  }
  function WebSocket(url, protocols) {
    if (protocols !== undefined && typeof protocols !== 'string' && !Array.isArray(protocols)) {
      throw new Error('WebSocket protocols must be a string or an array');
    }
    var list = protocols === undefined ? [] : (Array.isArray(protocols) ? protocols : [protocols]);
    var seen = {};
    var clean = [];
    for (var i = 0; i < list.length; i++) {
      var item = String(list[i]).trim();
      if (!/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(item)) {
        throw new Error('invalid WebSocket subprotocol: ' + item);
      }
      if (!seen[item]) { seen[item] = true; clean.push(item); }
    }
    this.url = String(url);
    this.protocol = "";
    this.readyState = 0;
    this.bufferedAmount = 0;
    this._binaryType = "blob";
    Object.defineProperty(this, "binaryType", {
      get: function () { return this._binaryType; },
      set: function (value) {
        var next = String(value);
        if (next === "blob" || next === "arraybuffer") this._binaryType = next;
      },
      enumerable: true,
      configurable: true
    });
    this.onopen = null;
    this.onmessage = null;
    this.onclose = null;
    this.onerror = null;
    this._listeners = {};
    this._id = __jawn_ws_open(this.url, clean.join(','));
    var self = this;
    var name = "__jawn_ws_cb_" + this._id;
    globalThis[name] = function (type, data) {
      self.readyState = __jawn_ws_ready_state(self._id);
      if (type === "binary") {
        var payload = binaryPayload(self._binaryType, String(data));
        self._fire("message", { type: "message", data: payload, target: self, currentTarget: self });
        return;
      }
      if (type === "message") {
        self._fire("message", { type: "message", data: String(data), target: self, currentTarget: self });
        return;
      }
      if (type === "close") {
        self.readyState = 3;
        var code = __jawn_ws_close_code(self._id);
        var event = {
          type: "close",
          code: code === 0 ? 1006 : code,
          reason: data === null || data === undefined ? "" : String(data),
          wasClean: code > 0,
          target: self,
          currentTarget: self
        };
        delete globalThis[name];
        self._fire("close", event);
        return;
      }
      if (type === "error") {
        var message = __jawn_ws_error(self._id);
        self._fire("error", {
          type: "error",
          message: message === null ? "" : String(message),
          target: self,
          currentTarget: self
        });
        return;
      }
      if (type === "open") {
        var selected = __jawn_ws_protocol(self._id);
        self.protocol = selected === null || selected === undefined ? "" : String(selected);
      }
      self._fire(type, { type: type, target: self, currentTarget: self });
    };
    __jawn_ws_set_handler(this._id, name);
  }
  WebSocket.CONNECTING = 0;
  WebSocket.OPEN = 1;
  WebSocket.CLOSING = 2;
  WebSocket.CLOSED = 3;
  WebSocket.prototype.send = function (data) {
    if (typeof Blob !== "undefined" && data instanceof Blob) {
      var ws = this;
      var sendBuffer = function (buffer) {
        __jawn_ws_send_binary(ws._id, encodeBase64(new Uint8Array(buffer)));
      };
      if (typeof data.arrayBuffer === "function") {
        data.arrayBuffer().then(sendBuffer, function () {
          __jawn_ws_send(ws._id, "");
        });
      } else if (typeof FileReader !== "undefined") {
        var reader = new FileReader();
        reader.onload = function () { sendBuffer(reader.result); };
        reader.readAsArrayBuffer(data);
      } else if (typeof data._jawnDataUrl === "string" || typeof data.dataUrl === "string") {
        var dataUrl = data._jawnDataUrl || data.dataUrl;
        var base64Marker = ";base64,";
        var markerAt = dataUrl.indexOf(base64Marker);
        if (markerAt >= 0) {
          __jawn_ws_send_binary(this._id, dataUrl.slice(markerAt + base64Marker.length));
        } else {
          __jawn_ws_send(this._id, String(data));
        }
      } else {
        __jawn_ws_send(this._id, String(data));
      }
      return;
    }
    var bytes = binaryBytes(data);
    var size = 0;
    if (bytes) {
      size = bytes.length;
      __jawn_ws_send_binary(this._id, encodeBase64(bytes));
    } else {
      size = String(data).length;
      __jawn_ws_send(this._id, String(data));
    }
    // The engine owns the queue while CONNECTING; an open socket flushes at once.
    this.bufferedAmount = Number(__jawn_ws_buffered_amount(this._id)) || 0;
  };
  WebSocket.prototype.close = function (code, reason) {
    if (this.readyState >= 2) { return; }
    this.readyState = 2;
    __jawn_ws_close(
      this._id,
      code === undefined ? 1000 : Number(code),
      reason === undefined ? "" : String(reason)
    );
  };
  WebSocket.prototype.addEventListener = function (type, fn) {
    if (!this._listeners[type]) { this._listeners[type] = []; }
    this._listeners[type].push(fn);
  };
  WebSocket.prototype.removeEventListener = function (type, fn) {
    var list = this._listeners[type];
    if (!list) { return; }
    var index = list.indexOf(fn);
    if (index >= 0) { list.splice(index, 1); }
  };
  WebSocket.prototype._fire = function (type, event) {
    var handler = this["on" + type];
    if (typeof handler === "function") { handler.call(this, event); }
    var list = this._listeners[type] || [];
    for (var i = 0; i < list.length; i++) { list[i].call(this, event); }
  };
  globalThis.WebSocket = WebSocket;
})();
"#;

/// RFC 6455 GUID mixed into the client key to compute the accept value.
pub const WEBSOCKET_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// A fatal WebSocket protocol/transport error.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebSocketError {
    Protocol(String),
    Closed,
    QueueFull { queued: usize, limit: usize },
    Transport(String),
}

impl fmt::Display for WebSocketError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            WebSocketError::Protocol(message) => write!(f, "websocket protocol error: {message}"),
            WebSocketError::Closed => write!(f, "websocket connection is closed"),
            WebSocketError::QueueFull { queued, limit } => write!(
                f,
                "websocket send queue is full ({queued} queued bytes, limit {limit})"
            ),
            WebSocketError::Transport(message) => write!(f, "websocket transport error: {message}"),
        }
    }
}

impl std::error::Error for WebSocketError {}

/// The RFC 7692 permessage-deflate extension negotiated for a connection.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PerMessageDeflate {
    pub server_no_context_takeover: bool,
    pub client_no_context_takeover: bool,
    pub server_max_window_bits: Option<u8>,
    pub client_max_window_bits: Option<u8>,
}

impl Default for PerMessageDeflate {
    fn default() -> PerMessageDeflate {
        PerMessageDeflate {
            server_no_context_takeover: false,
            client_no_context_takeover: false,
            server_max_window_bits: None,
            client_max_window_bits: None,
        }
    }
}

/// Negotiated extension payload cap for one compressed WebSocket message.
pub const MAX_PERMESSAGE_DEFLATE_BYTES: usize = 16 * 1024 * 1024;

/// Parse a `Sec-WebSocket-Extensions` value for a supported
/// `permessage-deflate` offer/response.
pub fn parse_permessage_deflate(value: &str) -> Option<PerMessageDeflate> {
    for offer in value.split(',') {
        let mut parts = offer.split(';');
        let name = parts.next()?.trim();
        if !name.eq_ignore_ascii_case("permessage-deflate") {
            continue;
        }
        let mut extension = PerMessageDeflate::default();
        for raw in parts {
            let parameter = raw.trim();
            if parameter.is_empty() {
                continue;
            }
            let (key, value) = match parameter.split_once('=') {
                Some((key, value)) => (key.trim(), Some(value.trim().trim_matches('"'))),
                None => (parameter, None),
            };
            match key.to_ascii_lowercase().as_str() {
                "server_no_context_takeover" if value.is_none() => {
                    extension.server_no_context_takeover = true;
                }
                "client_no_context_takeover" if value.is_none() => {
                    extension.client_no_context_takeover = true;
                }
                "server_max_window_bits" => {
                    let bits = value?.parse::<u8>().ok()?;
                    if !(8..=15).contains(&bits) {
                        return None;
                    }
                    extension.server_max_window_bits = Some(bits);
                }
                "client_max_window_bits" => {
                    if let Some(bits) = value {
                        let bits = bits.parse::<u8>().ok()?;
                        if !(8..=15).contains(&bits) {
                            return None;
                        }
                        extension.client_max_window_bits = Some(bits);
                    }
                }
                _ => return None,
            }
        }
        return Some(extension);
    }
    None
}

/// Compress one WebSocket message with permessage-deflate.
pub fn compress_permessage_deflate(payload: &[u8]) -> Result<Vec<u8>, WebSocketError> {
    if payload.len() > MAX_PERMESSAGE_DEFLATE_BYTES {
        return Err(WebSocketError::Protocol(format!(
            "permessage-deflate payload is {} bytes, over the cap",
            payload.len()
        )));
    }
    Ok(crate::net::content_encoding::permessage_deflate_compress(payload))
}

/// Decompress one WebSocket message with permessage-deflate and a bound.
pub fn decompress_permessage_deflate(
    payload: &[u8],
    max_bytes: usize,
) -> Result<Vec<u8>, WebSocketError> {
    let limit = max_bytes.min(MAX_PERMESSAGE_DEFLATE_BYTES);
    crate::net::content_encoding::permessage_deflate_decompress(payload, limit)
        .map_err(|message| WebSocketError::Protocol(message))
}

impl From<WebSocketError> for NetError {
    fn from(error: WebSocketError) -> NetError {
        NetError::Transport(error.to_string())
    }
}

impl From<NetError> for WebSocketError {
    fn from(error: NetError) -> WebSocketError {
        WebSocketError::Transport(error.to_string())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpCode {
    Continuation,
    Text,
    Binary,
    Close,
    Ping,
    Pong,
}

impl OpCode {
    pub fn code(self) -> u8 {
        match self {
            OpCode::Continuation => 0x0,
            OpCode::Text => 0x1,
            OpCode::Binary => 0x2,
            OpCode::Close => 0x8,
            OpCode::Ping => 0x9,
            OpCode::Pong => 0xA,
        }
    }

    pub fn from_code(code: u8) -> Option<OpCode> {
        match code {
            0x0 => Some(OpCode::Continuation),
            0x1 => Some(OpCode::Text),
            0x2 => Some(OpCode::Binary),
            0x8 => Some(OpCode::Close),
            0x9 => Some(OpCode::Ping),
            0xA => Some(OpCode::Pong),
            _ => None,
        }
    }

    pub fn is_control(self) -> bool {
        matches!(self, OpCode::Close | OpCode::Ping | OpCode::Pong)
    }
}

/// One WebSocket frame (payload unmasked).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame {
    pub fin: bool,
    pub rsv1: bool,
    pub opcode: OpCode,
    pub payload: Vec<u8>,
}

impl Frame {
    /// Encode the frame; clients pass a 4-byte mask, servers pass `None`.
    pub fn encode(&self, mask: Option<[u8; 4]>) -> Vec<u8> {
        let mut out = Vec::new();
        let mut first = self.opcode.code() & 0x0f;
        if self.fin {
            first |= 0x80;
        }
        if self.rsv1 {
            first |= 0x40;
        }
        out.push(first);
        let length = self.payload.len();
        let mask_bit = if mask.is_some() { 0x80 } else { 0 };
        if length < 126 {
            out.push(mask_bit | length as u8);
        } else if length <= 0xFFFF {
            out.push(mask_bit | 126);
            out.extend_from_slice(&(length as u16).to_be_bytes());
        } else {
            out.push(mask_bit | 127);
            out.extend_from_slice(&(length as u64).to_be_bytes());
        }
        match mask {
            Some(key) => {
                out.extend_from_slice(&key);
                for (index, byte) in self.payload.iter().enumerate() {
                    out.push(byte ^ key[index % 4]);
                }
            }
            None => out.extend_from_slice(&self.payload),
        }
        out
    }
}

/// Largest single WebSocket frame payload accepted from a peer (A4.4).
pub const MAX_FRAME_PAYLOAD_BYTES: usize = 8 * 1024 * 1024;
/// Largest reassembled WebSocket message accepted from a peer (A4.4).
pub const MAX_MESSAGE_BYTES: usize = 16 * 1024 * 1024;

/// Decode one frame from the front of `bytes`. Returns `Ok(None)` when more
/// bytes are needed, plus the consumed length on success.
pub fn decode_frame(bytes: &[u8]) -> Result<Option<(Frame, usize)>, WebSocketError> {
    if bytes.len() < 2 {
        return Ok(None);
    }
    let first = bytes[0];
    let second = bytes[1];
    // RSV2/RSV3 (0x30) are only defined for extensions this client never
    // offers; RSV1 (0x40) is permessage-deflate and is validated against the
    // negotiated extension by the connected WebSocket before assembly.
    if first & 0x30 != 0 {
        return Err(WebSocketError::Protocol(
            "reserved RSV2/RSV3 bits are set for an unsupported extension".to_string(),
        ));
    }
    let fin = first & 0x80 != 0;
    let rsv1 = first & 0x40 != 0;
    let opcode = OpCode::from_code(first & 0x0f)
        .ok_or_else(|| WebSocketError::Protocol(format!("unknown opcode {}", first & 0x0f)))?;
    let masked = second & 0x80 != 0;
    let length_code = (second & 0x7f) as usize;
    let mut offset = 2usize;
    let payload_length = match length_code {
        126 => {
            if bytes.len() < offset + 2 {
                return Ok(None);
            }
            let length = u16::from_be_bytes([bytes[offset], bytes[offset + 1]]) as usize;
            offset += 2;
            length
        }
        127 => {
            if bytes.len() < offset + 8 {
                return Ok(None);
            }
            let mut raw = [0u8; 8];
            raw.copy_from_slice(&bytes[offset..offset + 8]);
            let length = u64::from_be_bytes(raw);
            offset += 8;
            usize::try_from(length)
                .map_err(|_| WebSocketError::Protocol("frame length overflows".to_string()))?
        }
        other => other,
    };
    if opcode.is_control() {
        if !fin {
            return Err(WebSocketError::Protocol(
                "control frames must not be fragmented".to_string(),
            ));
        }
        if payload_length > 125 {
            return Err(WebSocketError::Protocol(
                "control frame payload exceeds 125 bytes".to_string(),
            ));
        }
    }
    if payload_length > MAX_FRAME_PAYLOAD_BYTES {
        return Err(WebSocketError::Protocol(format!(
            "frame payload is {payload_length} bytes, over the {MAX_FRAME_PAYLOAD_BYTES} byte limit"
        )));
    }
    let mask_key = if masked {
        if bytes.len() < offset + 4 {
            return Ok(None);
        }
        let key = [
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ];
        offset += 4;
        Some(key)
    } else {
        None
    };
    if bytes.len() < offset + payload_length {
        return Ok(None);
    }
    let mut payload = bytes[offset..offset + payload_length].to_vec();
    if let Some(key) = mask_key {
        for (index, byte) in payload.iter_mut().enumerate() {
            *byte ^= key[index % 4];
        }
    }
    Ok(Some((
        Frame {
            fin,
            rsv1,
            opcode,
            payload,
        },
        offset + payload_length,
    )))
}

/// A complete data message reassembled from one or more data frames.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebSocketMessage {
    Text(String),
    Binary(Vec<u8>),
}

impl WebSocketMessage {
    pub fn as_text(&self) -> Option<&str> {
        match self {
            WebSocketMessage::Text(text) => Some(text),
            WebSocketMessage::Binary(_) => None,
        }
    }

    pub fn as_binary(&self) -> Option<&[u8]> {
        match self {
            WebSocketMessage::Text(_) => None,
            WebSocketMessage::Binary(data) => Some(data),
        }
    }
}

/// Reassembles fragmented Text/Binary frames into messages.
#[derive(Clone, Debug)]
pub struct MessageAssembler {
    opcode: Option<OpCode>,
    data: Vec<u8>,
    compressed: bool,
    max_message_bytes: usize,
}

impl Default for MessageAssembler {
    fn default() -> MessageAssembler {
        MessageAssembler::with_limit(MAX_MESSAGE_BYTES)
    }
}

impl MessageAssembler {
    pub fn new() -> MessageAssembler {
        MessageAssembler::default()
    }

    /// A message assembler with a custom reassembled-message byte cap.
    pub fn with_limit(max_message_bytes: usize) -> MessageAssembler {
        MessageAssembler {
            opcode: None,
            data: Vec::new(),
            compressed: false,
            max_message_bytes: max_message_bytes.max(1),
        }
    }

    pub fn max_message_bytes(&self) -> usize {
        self.max_message_bytes
    }

    fn over_limit(&mut self, total: usize) -> Result<(), WebSocketError> {
        if total > self.max_message_bytes {
            self.opcode = None;
            self.compressed = false;
            self.data.clear();
            return Err(WebSocketError::Protocol(format!(
                "message exceeds the {} byte limit",
                self.max_message_bytes
            )));
        }
        Ok(())
    }

    pub fn push(&mut self, frame: Frame) -> Result<Option<WebSocketMessage>, WebSocketError> {
        match frame.opcode {
            OpCode::Continuation => {
                let opcode = self.opcode.ok_or_else(|| {
                    WebSocketError::Protocol("continuation without a started message".to_string())
                })?;
                if frame.rsv1 {
                    self.opcode = None;
                    self.compressed = false;
                    self.data.clear();
                    return Err(WebSocketError::Protocol(
                        "RSV1 is only valid on the first frame of a WebSocket message".to_string(),
                    ));
                }
                let total = self.data.len().saturating_add(frame.payload.len());
                self.over_limit(total)?;
                self.data.extend_from_slice(&frame.payload);
                if frame.fin {
                    self.opcode = None;
                    let compressed = self.compressed;
                    self.compressed = false;
                    let data = std::mem::take(&mut self.data);
                    let data = if compressed {
                        decompress_permessage_deflate(&data, self.max_message_bytes)?
                    } else {
                        data
                    };
                    Ok(Some(finish_message(opcode, data)?))
                } else {
                    Ok(None)
                }
            }
            OpCode::Text | OpCode::Binary => {
                if self.opcode.is_some() {
                    return Err(WebSocketError::Protocol(
                        "new data frame before the fragmented message finished".to_string(),
                    ));
                }
                self.over_limit(frame.payload.len())?;
                let opcode = frame.opcode;
                if frame.fin {
                    let data = if frame.rsv1 {
                        decompress_permessage_deflate(&frame.payload, self.max_message_bytes)?
                    } else {
                        frame.payload
                    };
                    Ok(Some(finish_message(opcode, data)?))
                } else {
                    self.opcode = Some(opcode);
                    self.compressed = frame.rsv1;
                    self.data = frame.payload;
                    Ok(None)
                }
            }
            other => Err(WebSocketError::Protocol(format!(
                "control frame {:?} reached the message assembler",
                other
            ))),
        }
    }
}

fn finish_message(opcode: OpCode, data: Vec<u8>) -> Result<WebSocketMessage, WebSocketError> {
    match opcode {
        OpCode::Text => String::from_utf8(data)
            .map(WebSocketMessage::Text)
            .map_err(|_| WebSocketError::Protocol("text message is not UTF-8".to_string())),
        OpCode::Binary => Ok(WebSocketMessage::Binary(data)),
        other => Err(WebSocketError::Protocol(format!(
            "unexpected final opcode {:?}",
            other
        ))),
    }
}

/// The close-code from a Close frame payload (`None` for an empty payload).
pub fn parse_close_code(payload: &[u8]) -> Option<u16> {
    if payload.len() >= 2 {
        Some(u16::from_be_bytes([payload[0], payload[1]]))
    } else {
        None
    }
}

/// The reason text from a Close frame payload (empty when absent).
pub fn parse_close_reason(payload: &[u8]) -> String {
    if payload.len() <= 2 {
        return String::new();
    }
    String::from_utf8_lossy(&payload[2..]).into_owned()
}

/// An HTTP token (`Sec-WebSocket-Protocol` members follow this grammar).
fn is_token(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&byte))
}

/// Build a Close frame payload for a code and reason (capped at 123 bytes).
pub fn close_payload(code: u16, reason: &str) -> Vec<u8> {
    let mut payload = code.to_be_bytes().to_vec();
    let mut reason = reason.as_bytes();
    if reason.len() > 123 {
        reason = &reason[..123];
    }
    payload.extend_from_slice(reason);
    payload
}

fn sha1(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;
    let bit_length = (data.len() as u64) * 8;
    let mut message = data.to_vec();
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bit_length.to_be_bytes());
    for chunk in message.chunks_exact(64) {
        let mut words = [0u32; 80];
        for index in 0..16 {
            words[index] = u32::from_be_bytes([
                chunk[index * 4],
                chunk[index * 4 + 1],
                chunk[index * 4 + 2],
                chunk[index * 4 + 3],
            ]);
        }
        for index in 16..80 {
            words[index] = (words[index - 3]
                ^ words[index - 8]
                ^ words[index - 14]
                ^ words[index - 16])
                .rotate_left(1);
        }
        let mut a = h0;
        let mut b = h1;
        let mut c = h2;
        let mut d = h3;
        let mut e = h4;
        for index in 0..80 {
            let (f, k) = match index {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(words[index]);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for (index, word) in [h0, h1, h2, h3, h4].iter().enumerate() {
        out[index * 4..index * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] =
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let combined = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((combined >> 18) & 63) as usize] as char);
        out.push(TABLE[((combined >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((combined >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(combined & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

/// Decode standard base64 (ignoring ASCII whitespace) for binary frame host
/// calls; returns `None` for an invalid alphabet, length or padding.
fn base64_decode(text: &str) -> Option<Vec<u8>> {
    const ALPHABET: &[u8; 64] =
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let clean: Vec<u8> = text
        .bytes()
        .filter(|byte| !byte.is_ascii_whitespace())
        .collect();
    if clean.is_empty() {
        return Some(Vec::new());
    }
    if clean.len() % 4 != 0 {
        return None;
    }
    let chunks = clean.len() / 4;
    let mut out = Vec::with_capacity(chunks * 3);
    for (chunk_index, chunk) in clean.chunks(4).enumerate() {
        let last = chunk_index + 1 == chunks;
        let mut values = [0u32; 4];
        let mut padding = 0usize;
        for (i, &byte) in chunk.iter().enumerate() {
            if byte == b'=' {
                if !last || i < 2 {
                    return None;
                }
                padding += 1;
                values[i] = 0;
            } else if padding > 0 {
                return None;
            } else {
                values[i] = ALPHABET.iter().position(|&symbol| symbol == byte)? as u32;
            }
        }
        let combined = (values[0] << 18) | (values[1] << 12) | (values[2] << 6) | values[3];
        out.push((combined >> 16) as u8);
        if padding < 2 {
            out.push((combined >> 8) as u8);
        }
        if padding < 1 {
            out.push(combined as u8);
        }
    }
    Some(out)
}

/// Compute the RFC 6455 `Sec-WebSocket-Accept` value for a client key.
pub fn accept_key(client_key: &str) -> String {
    let mut data = client_key.trim().as_bytes().to_vec();
    data.extend_from_slice(WEBSOCKET_GUID.as_bytes());
    base64_encode(&sha1(&data))
}

/// Base64-encode 16 random bytes as a client `Sec-WebSocket-Key`.
pub fn generate_client_key() -> String {
    let bytes = random_bytes(16);
    base64_encode(&bytes)
}

fn random_bytes(length: usize) -> Vec<u8> {
    if let Ok(mut file) = std::fs::File::open("/dev/urandom") {
        let mut bytes = vec![0u8; length];
        if file.read_exact(&mut bytes).is_ok() {
            return bytes;
        }
    }
    let mut seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_nanos() as u64)
        .unwrap_or(0x1234_5678_9abc_def0)
        ^ 0x9E37_79B9_7F4A_7C15;
    let mut bytes = Vec::with_capacity(length);
    while bytes.len() < length {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        bytes.extend_from_slice(&seed.to_le_bytes());
    }
    bytes.truncate(length);
    bytes
}

fn after_authority(url: &str) -> &str {
    let Some((_, rest)) = url.split_once("://") else {
        return "";
    };
    match rest.find(['/', '?', '#']) {
        Some(index) => &rest[index..],
        None => "",
    }
}

fn request_target(url: &str) -> String {
    let rest = after_authority(url);
    let target = rest.split('#').next().unwrap_or("");
    if target.is_empty() {
        "/".to_string()
    } else if target.starts_with('?') {
        format!("/{target}")
    } else {
        target.to_string()
    }
}

/// Build the HTTP/1.1 Upgrade request for a `ws://` or `wss://` URL. The
/// request uses the equivalent `http://` or `https://` URL so the shared
/// HTTP/1.1 serializer writes the right `Host` and target.
pub fn handshake_request(ws_url: &str, client_key: &str) -> Result<HttpRequest, WebSocketError> {
    handshake_request_with_headers(ws_url, client_key, &HeaderMap::new())
}

/// Build the Upgrade request with extra handshake headers (the page `Origin`,
/// the matching `Cookie` header and requested `Sec-WebSocket-Protocol` list).
/// Only those three are accepted from `extra`, so page-controlled headers
/// cannot replace the WebSocket handshake fields (`Upgrade`, `Connection`,
/// `Sec-WebSocket-Key`).
pub fn handshake_request_with_headers(
    ws_url: &str,
    client_key: &str,
    extra: &HeaderMap,
) -> Result<HttpRequest, WebSocketError> {
    let origin = parse_origin(ws_url)
        .ok_or_else(|| WebSocketError::Protocol(format!("invalid websocket URL: {ws_url}")))?;
    let http_scheme = match origin.scheme.as_str() {
        "ws" => "http",
        "wss" => "https",
        other => {
            return Err(WebSocketError::Protocol(format!(
                "{other}:// is not a websocket scheme"
            )))
        }
    };
    let authority = match origin.port {
        Some(port) => format!("{}:{port}", origin.host),
        None => origin.host.clone(),
    };
    let http_url = format!("{http_scheme}://{authority}{}", request_target(ws_url));
    let mut headers = HeaderMap::new();
    headers.insert("Upgrade", "websocket");
    headers.insert("Connection", "Upgrade");
    headers.insert("Sec-WebSocket-Key", client_key);
    headers.insert("Sec-WebSocket-Version", "13");
    for (name, value) in extra.iter() {
        if name.eq_ignore_ascii_case("origin") {
            headers.insert("Origin", value);
        } else if name.eq_ignore_ascii_case("cookie") && !value.is_empty() {
            headers.insert("Cookie", value);
        } else if name.eq_ignore_ascii_case("sec-websocket-protocol") {
            let protocols: Vec<&str> = value
                .split(',')
                .map(str::trim)
                .filter(|item| !item.is_empty())
                .collect();
            if !protocols.is_empty() && protocols.len() <= 16 && protocols.iter().all(|p| is_token(p)) {
                headers.insert("Sec-WebSocket-Protocol", &protocols.join(", "));
            }
        } else if name.eq_ignore_ascii_case("sec-websocket-extensions") {
            if parse_permessage_deflate(value).is_some() {
                headers.insert("Sec-WebSocket-Extensions", "permessage-deflate");
            }
        }
    }
    Ok(HttpRequest {
        method: "GET".to_string(),
        url: http_url,
        headers,
        body: Vec::new(),
    })
}

/// Check a handshake response: `101`, the Upgrade headers and the exact accept
/// value for `client_key`.
pub fn validate_handshake(
    response: &HttpResponse,
    client_key: &str,
) -> Result<(), WebSocketError> {
    if response.status != 101 {
        return Err(WebSocketError::Protocol(format!(
            "handshake returned status {}",
            response.status
        )));
    }
    let upgrade = response
        .headers
        .get("upgrade")
        .unwrap_or("")
        .to_ascii_lowercase();
    if upgrade != "websocket" {
        return Err(WebSocketError::Protocol(format!(
            "handshake Upgrade header is {upgrade:?}"
        )));
    }
    let connection = response
        .headers
        .get("connection")
        .unwrap_or("")
        .to_ascii_lowercase();
    if !connection.contains("upgrade") {
        return Err(WebSocketError::Protocol(
            "handshake Connection header lacks Upgrade".to_string(),
        ));
    }
    let expected = accept_key(client_key);
    match response.headers.get("sec-websocket-accept") {
        Some(accept) if accept.trim() == expected => Ok(()),
        other => Err(WebSocketError::Protocol(format!(
            "handshake accept mismatch: got {other:?}, expected {expected:?}"
        ))),
    }
}

/// A duplex byte stream for a WebSocket connection.
pub trait WebSocketStream: Send {
    fn read(&mut self, buffer: &mut [u8]) -> Result<usize, WebSocketError>;
    fn write_all(&mut self, bytes: &[u8]) -> Result<(), WebSocketError>;
    fn flush(&mut self) -> Result<(), WebSocketError> {
        Ok(())
    }
    /// Non-blocking read: `None` when no bytes are ready yet.
    fn poll_read(&mut self, buffer: &mut [u8]) -> Result<Option<usize>, WebSocketError> {
        Ok(Some(self.read(buffer)?))
    }
    /// Switch the read side between blocking (handshake) and non-blocking
    /// (event-loop polling).
    fn set_blocking(&mut self, _blocking: bool) -> Result<(), WebSocketError> {
        Ok(())
    }
}

struct TcpStreamIo {
    read_stream: TcpStream,
    write_stream: TcpStream,
}

impl TcpStreamIo {
    fn new(stream: TcpStream) -> Result<TcpStreamIo, WebSocketError> {
        let write_stream = stream
            .try_clone()
            .map_err(|error| WebSocketError::Transport(error.to_string()))?;
        Ok(TcpStreamIo {
            read_stream: stream,
            write_stream,
        })
    }
}

impl TcpStreamIo {
    /// The desktop proxy or Manager can restart and half-close the TCP
    /// connection while the WebSocket is retained for close/error event
    /// delivery. Each `TcpStreamIo` owns two duplicated fds (the read half
    /// plus the `try_clone()`d write half); if the peer FIN/error is not
    /// released, the socket lingers in CLOSE-WAIT and the host loop keeps an
    /// open or immediate wakeup that never parks (table idle CPU spin,
    /// 2026-12-28). Release the OS socket on terminal EOF/error while keeping
    /// the in-memory connection state for the page's close events.
    fn release_peer_socket(&self) {
        let _ = self.read_stream.shutdown(std::net::Shutdown::Both);
        let _ = self.write_stream.shutdown(std::net::Shutdown::Both);
    }
}

impl WebSocketStream for TcpStreamIo {
    fn read(&mut self, buffer: &mut [u8]) -> Result<usize, WebSocketError> {
        match self.read_stream.read(buffer) {
            Ok(0) => {
                self.release_peer_socket();
                Ok(0)
            }
            other => other.map_err(|error| WebSocketError::Transport(error.to_string())),
        }
    }

    fn poll_read(&mut self, buffer: &mut [u8]) -> Result<Option<usize>, WebSocketError> {
        match self.read_stream.read(buffer) {
            Ok(0) => {
                self.release_peer_socket();
                Ok(Some(0))
            }
            Ok(count) => Ok(Some(count)),
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => Ok(None),
            Err(error) => {
                self.release_peer_socket();
                Err(WebSocketError::Transport(error.to_string()))
            }
        }
    }

    fn write_all(&mut self, bytes: &[u8]) -> Result<(), WebSocketError> {
        self.write_stream
            .write_all(bytes)
            .map_err(|error| WebSocketError::Transport(error.to_string()))
    }

    fn flush(&mut self) -> Result<(), WebSocketError> {
        self.write_stream
            .flush()
            .map_err(|error| WebSocketError::Transport(error.to_string()))
    }

    fn set_blocking(&mut self, blocking: bool) -> Result<(), WebSocketError> {
        self.read_stream
            .set_nonblocking(!blocking)
            .map_err(|error| WebSocketError::Transport(error.to_string()))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WebSocketState {
    Connecting,
    Open,
    Closing,
    Closed,
}

/// A connected WebSocket client with buffered frame decoding.
pub struct WebSocket {
    stream: Box<dyn WebSocketStream>,
    buffer: Vec<u8>,
    assembler: MessageAssembler,
    state: WebSocketState,
    close_code: Option<u16>,
    close_reason: String,
    /// The subprotocol the server selected during the handshake, if any.
    protocol: Option<String>,
    /// The negotiated permessage-deflate extension, if any.
    permessage_deflate: Option<PerMessageDeflate>,
}

impl WebSocket {
    /// Perform the client handshake over an already-connected stream.
    pub fn handshake(
        stream: Box<dyn WebSocketStream>,
        url: &str,
    ) -> Result<WebSocket, WebSocketError> {
        WebSocket::handshake_with_headers(stream, url, &HeaderMap::new())
    }

    /// The handshake with extra handshake headers (page `Origin` and `Cookie`).
    pub fn handshake_with_headers(
        stream: Box<dyn WebSocketStream>,
        url: &str,
        extra: &HeaderMap,
    ) -> Result<WebSocket, WebSocketError> {
        let key = generate_client_key();
        WebSocket::handshake_with_key_and_headers(stream, url, &key, extra)
    }

    /// The handshake with an explicit client key (deterministic for tests).
    pub fn handshake_with_key(
        stream: Box<dyn WebSocketStream>,
        url: &str,
        key: &str,
    ) -> Result<WebSocket, WebSocketError> {
        WebSocket::handshake_with_key_and_headers(stream, url, key, &HeaderMap::new())
    }

    /// The handshake with an explicit key and extra headers.
    pub fn handshake_with_key_and_headers(
        mut stream: Box<dyn WebSocketStream>,
        url: &str,
        key: &str,
        extra: &HeaderMap,
    ) -> Result<WebSocket, WebSocketError> {
        let request = handshake_request_with_headers(url, key, extra)?;
        let requested: Vec<String> = request
            .headers
            .get("sec-websocket-protocol")
            .map(|value| {
                value
                    .split(',')
                    .map(|item| item.trim().to_string())
                    .filter(|item| !item.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        let wire = request.to_http1().map_err(WebSocketError::from)?;
        stream.write_all(&wire)?;
        stream.flush()?;
        let mut buffer = Vec::new();
        let mut temporary = [0u8; 1024];
        loop {
            if let Some(end) = find_bytes(&buffer, b"\r\n\r\n") {
                let head_end = end + 4;
                let response = HttpResponse::parse_http1(&buffer[..head_end], url)
                    .map_err(WebSocketError::from)?;
                validate_handshake(&response, key)?;
                let permessage_deflate = match response
                    .header("sec-websocket-extensions")
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                {
                    Some(value) => {
                        let parsed = parse_permessage_deflate(value).ok_or_else(|| {
                            WebSocketError::Protocol(format!(
                                "unsupported Sec-WebSocket-Extensions {value:?}"
                            ))
                        })?;
                        if request.headers.get("sec-websocket-extensions").is_none() {
                            return Err(WebSocketError::Protocol(
                                "server selected an unrequested extension".to_string(),
                            ));
                        }
                        Some(parsed)
                    }
                    None => None,
                };
                let selected = response
                    .header("sec-websocket-protocol")
                    .map(|value| value.trim().to_string())
                    .filter(|value| !value.is_empty());
                if let Some(selected) = &selected {
                    if !requested.iter().any(|protocol| protocol == selected) {
                        return Err(WebSocketError::Protocol(format!(
                            "server selected unrequested subprotocol {selected:?}"
                        )));
                    }
                }
                let leftover = buffer[head_end..].to_vec();
                return Ok(WebSocket {
                    stream,
                    buffer: leftover,
                    assembler: MessageAssembler::new(),
                    state: WebSocketState::Open,
                    close_code: None,
                    close_reason: String::new(),
                    protocol: selected,
                    permessage_deflate,
                });
            }
            let read = stream.read(&mut temporary)?;
            if read == 0 {
                return Err(WebSocketError::Transport(
                    "connection closed during the websocket handshake".to_string(),
                ));
            }
            buffer.extend_from_slice(&temporary[..read]);
            if buffer.len() > 64 * 1024 {
                return Err(WebSocketError::Protocol(
                    "handshake response is too large".to_string(),
                ));
            }
        }
    }

    pub fn state(&self) -> WebSocketState {
        self.state
    }

    /// Switch the stream to non-blocking reads for `poll_message`.
    pub fn set_nonblocking(&mut self) -> Result<(), WebSocketError> {
        self.stream.set_blocking(false)
    }

    pub fn close_code(&self) -> Option<u16> {
        self.close_code
    }

    pub fn close_reason(&self) -> &str {
        &self.close_reason
    }

    /// The subprotocol the server selected during the handshake, if any.
    pub fn protocol(&self) -> Option<&str> {
        self.protocol.as_deref()
    }

    /// The negotiated permessage-deflate extension, if any.
    pub fn permessage_deflate(&self) -> Option<&PerMessageDeflate> {
        self.permessage_deflate.as_ref()
    }

    /// Validate a data frame's RSV1 bit against the negotiated extension.
    /// Control frames are never compressed and RSV1 without a negotiated
    /// permessage-deflate extension is a protocol error. The assembler does
    /// the actual decompression once a message is complete.
    fn check_frame_extension(&self, frame: &Frame) -> Result<(), WebSocketError> {
        if !frame.rsv1 {
            return Ok(());
        }
        if frame.opcode.is_control() {
            return Err(WebSocketError::Protocol(
                "RSV1 is not valid on a WebSocket control frame".to_string(),
            ));
        }
        if self.permessage_deflate.is_none() {
            return Err(WebSocketError::Protocol(
                "RSV1 set without a negotiated permessage-deflate extension".to_string(),
            ));
        }
        Ok(())
    }

    pub fn send_text(&mut self, text: &str) -> Result<(), WebSocketError> {
        self.send_frame(OpCode::Text, text.as_bytes().to_vec())
    }

    pub fn send_binary(&mut self, data: &[u8]) -> Result<(), WebSocketError> {
        self.send_frame(OpCode::Binary, data.to_vec())
    }

    pub fn send_ping(&mut self, data: &[u8]) -> Result<(), WebSocketError> {
        if data.len() > 125 {
            return Err(WebSocketError::Protocol(
                "ping payload exceeds 125 bytes".to_string(),
            ));
        }
        self.send_frame(OpCode::Ping, data.to_vec())
    }

    pub fn send_pong(&mut self, data: &[u8]) -> Result<(), WebSocketError> {
        if data.len() > 125 {
            return Err(WebSocketError::Protocol(
                "pong payload exceeds 125 bytes".to_string(),
            ));
        }
        self.send_frame(OpCode::Pong, data.to_vec())
    }

    pub fn send_close(&mut self, code: u16, reason: &str) -> Result<(), WebSocketError> {
        self.send_frame(OpCode::Close, close_payload(code, reason))
    }

    fn send_frame(&mut self, opcode: OpCode, payload: Vec<u8>) -> Result<(), WebSocketError> {
        if opcode != OpCode::Close
            && !matches!(self.state, WebSocketState::Open | WebSocketState::Closing)
        {
            return Err(WebSocketError::Closed);
        }
        let (payload, compressed) = if self.permessage_deflate.is_some()
            && matches!(opcode, OpCode::Text | OpCode::Binary)
        {
            match compress_permessage_deflate(&payload) {
                Ok(compressed) => (compressed, true),
                Err(_) => (payload, false),
            }
        } else {
            (payload, false)
        };
        let mut frame = Frame {
            fin: true, rsv1: false,
            opcode,
            payload,
        };
        frame.rsv1 = compressed;
        let mask = random_mask_key();
        let wire = frame.encode(Some(mask));
        self.stream.write_all(&wire)?;
        self.stream.flush()?;
        if opcode == OpCode::Close {
            self.state = WebSocketState::Closing;
        }
        Ok(())
    }

    /// Read the next complete data message, answering pings and handling a
    /// close frame (`Ok(None)`). Returns `Err(Closed)` when the peer drops the
    /// connection without a close frame.
    pub fn recv_message(&mut self) -> Result<Option<WebSocketMessage>, WebSocketError> {
        loop {
            if let Some((frame, used)) = decode_frame(&self.buffer)? {
                self.buffer.drain(..used);
                self.check_frame_extension(&frame)?;
                match frame.opcode {
                    OpCode::Close => {
                        self.close_code = parse_close_code(&frame.payload);
                        self.close_reason = parse_close_reason(&frame.payload);
                        if self.state == WebSocketState::Open {
                            let _ = self.send_frame(OpCode::Close, frame.payload);
                        }
                        self.state = WebSocketState::Closed;
                        return Ok(None);
                    }
                    OpCode::Ping => {
                        let _ = self.send_pong(&frame.payload);
                    }
                    OpCode::Pong => {}
                    OpCode::Continuation | OpCode::Text | OpCode::Binary => {
                        if let Some(message) = self.assembler.push(frame)? {
                            return Ok(Some(message));
                        }
                    }
                }
                continue;
            }
            let mut temporary = [0u8; 4096];
            let read = self.stream.read(&mut temporary)?;
            if read == 0 {
                self.state = WebSocketState::Closed;
                return Err(WebSocketError::Closed);
            }
            self.buffer.extend_from_slice(&temporary[..read]);
        }
    }

    /// Poll for the next data message without blocking; `Pending` means no
    /// frame is ready yet, `Closed` is a close frame or EOF.
    pub fn poll_message(&mut self) -> Result<WebSocketPoll, WebSocketError> {
        loop {
            if let Some((frame, used)) = decode_frame(&self.buffer)? {
                self.buffer.drain(..used);
                self.check_frame_extension(&frame)?;
                match frame.opcode {
                    OpCode::Close => {
                        self.close_code = parse_close_code(&frame.payload);
                        self.close_reason = parse_close_reason(&frame.payload);
                        if self.state == WebSocketState::Open {
                            let _ = self.send_frame(OpCode::Close, frame.payload);
                        }
                        self.state = WebSocketState::Closed;
                        return Ok(WebSocketPoll::Closed);
                    }
                    OpCode::Ping => {
                        let _ = self.send_pong(&frame.payload);
                    }
                    OpCode::Pong => {}
                    OpCode::Continuation | OpCode::Text | OpCode::Binary => {
                        if let Some(message) = self.assembler.push(frame)? {
                            return Ok(WebSocketPoll::Message(message));
                        }
                    }
                }
                continue;
            }
            let mut temporary = [0u8; 4096];
            match self.stream.poll_read(&mut temporary)? {
                Some(0) => {
                    self.state = WebSocketState::Closed;
                    return Ok(WebSocketPoll::Closed);
                }
                Some(count) => self.buffer.extend_from_slice(&temporary[..count]),
                None => return Ok(WebSocketPoll::Pending),
            }
        }
    }
}

/// One non-blocking poll result for the event loop.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebSocketPoll {
    Message(WebSocketMessage),
    Closed,
    Pending,
}

fn random_mask_key() -> [u8; 4] {
    let bytes = random_bytes(4);
    [bytes[0], bytes[1], bytes[2], bytes[3]]
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

/// Connect to a plain `ws://` URL over TCP and perform the handshake.
pub fn connect_tcp(url: &str) -> Result<WebSocket, WebSocketError> {
    connect_tcp_with_headers(url, &HeaderMap::new())
}

/// Connect to a plain `ws://` URL and send the extra handshake headers.
pub fn connect_tcp_with_headers(
    url: &str,
    extra: &HeaderMap,
) -> Result<WebSocket, WebSocketError> {
    let origin = parse_origin(url)
        .ok_or_else(|| WebSocketError::Protocol(format!("invalid websocket URL: {url}")))?;
    if origin.scheme != "ws" {
        return Err(WebSocketError::Protocol(format!(
            "{}:// needs a TLS-capable host websocket transport",
            origin.scheme
        )));
    }
    let address = format!("{}:{}", origin.host, origin.port.unwrap_or(80));
    let stream = TcpStream::connect(&address)
        .map_err(|error| WebSocketError::Transport(format!("connect {address}: {error}")))?;
    let timeout = Duration::from_secs(15);
    stream.set_read_timeout(Some(timeout)).ok();
    stream.set_write_timeout(Some(timeout)).ok();
    let io = TcpStreamIo::new(stream)?;
    WebSocket::handshake_with_headers(Box::new(io), url, extra)
}

#[cfg(feature = "native-tls")]
struct TlsStreamIo {
    stream: native_tls::TlsStream<TcpStream>,
}

#[cfg(feature = "native-tls")]
impl WebSocketStream for TlsStreamIo {
    fn read(&mut self, buffer: &mut [u8]) -> Result<usize, WebSocketError> {
        self.stream
            .read(buffer)
            .map_err(|error| WebSocketError::Transport(error.to_string()))
    }

    fn poll_read(&mut self, buffer: &mut [u8]) -> Result<Option<usize>, WebSocketError> {
        match self.stream.read(buffer) {
            Ok(count) => Ok(Some(count)),
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => Ok(None),
            Err(error) => Err(WebSocketError::Transport(error.to_string())),
        }
    }

    fn write_all(&mut self, bytes: &[u8]) -> Result<(), WebSocketError> {
        self.stream
            .write_all(bytes)
            .map_err(|error| WebSocketError::Transport(error.to_string()))
    }

    fn flush(&mut self) -> Result<(), WebSocketError> {
        self.stream
            .flush()
            .map_err(|error| WebSocketError::Transport(error.to_string()))
    }

    fn set_blocking(&mut self, blocking: bool) -> Result<(), WebSocketError> {
        self.stream
            .get_ref()
            .set_nonblocking(!blocking)
            .map_err(|error| WebSocketError::Transport(error.to_string()))
    }
}

/// Connect to a `wss://` URL over TLS (`native-tls`) and perform the handshake.
#[cfg(feature = "native-tls")]
pub fn connect_tls(url: &str) -> Result<WebSocket, WebSocketError> {
    connect_tls_with_headers(url, &HeaderMap::new())
}

/// Connect to a `wss://` URL and send the extra handshake headers.
#[cfg(feature = "native-tls")]
pub fn connect_tls_with_headers(
    url: &str,
    extra: &HeaderMap,
) -> Result<WebSocket, WebSocketError> {
    let origin = parse_origin(url)
        .ok_or_else(|| WebSocketError::Protocol(format!("invalid websocket URL: {url}")))?;
    if origin.scheme != "wss" {
        return Err(WebSocketError::Protocol(format!(
            "{}:// is not a TLS websocket URL",
            origin.scheme
        )));
    }
    let address = format!("{}:{}", origin.host, origin.port.unwrap_or(443));
    let stream = TcpStream::connect(&address)
        .map_err(|error| WebSocketError::Transport(format!("connect {address}: {error}")))?;
    let timeout = Duration::from_secs(15);
    stream.set_read_timeout(Some(timeout)).ok();
    stream.set_write_timeout(Some(timeout)).ok();
    let connector = native_tls::TlsConnector::new()
        .map_err(|error| WebSocketError::Transport(format!("TLS connector: {error}")))?;
    let domain = origin.host.trim_start_matches('[').trim_end_matches(']');
    let stream = connector
        .connect(domain, stream)
        .map_err(|error| WebSocketError::Transport(format!("TLS handshake {address}: {error}")))?;
    WebSocket::handshake_with_headers(Box::new(TlsStreamIo { stream }), url, extra)
}

#[cfg(feature = "native-tls")]
fn connect_wss(url: &str, extra: &HeaderMap) -> Result<WebSocket, WebSocketError> {
    connect_tls_with_headers(url, extra)
}

#[cfg(not(feature = "native-tls"))]
fn connect_wss(_url: &str, _extra: &HeaderMap) -> Result<WebSocket, WebSocketError> {
    Err(WebSocketError::Protocol(
        "wss:// needs the native-tls feature".to_string(),
    ))
}

fn default_connect(url: &str, extra: &HeaderMap) -> Result<WebSocket, WebSocketError> {
    let origin = parse_origin(url)
        .ok_or_else(|| WebSocketError::Protocol(format!("invalid websocket URL: {url}")))?;
    match origin.scheme.as_str() {
        "ws" => connect_tcp_with_headers(url, extra),
        "wss" => connect_wss(url, extra),
        other => Err(WebSocketError::Protocol(format!(
            "{other}:// is not a websocket scheme"
        ))),
    }
}

fn now_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

/// The `Origin` header for the page: its serialized origin with ws/wss mapped
/// to http/https. Other schemes send no Origin.
fn page_origin_header(page_url: Option<&str>) -> Option<String> {
    let origin = parse_origin(page_url?)?;
    let scheme = match origin.scheme.as_str() {
        "http" | "ws" => "http",
        "https" | "wss" => "https",
        _ => return None,
    };
    match origin.port {
        Some(port) => Some(format!("{scheme}://{}:{port}", origin.host)),
        None => Some(format!("{scheme}://{}", origin.host)),
    }
}

/// Map a ws/wss target to the equivalent http/https URL for cookie matching,
/// so a Secure cookie is sent over wss:// as well as https://.
fn cookie_lookup_url(ws_url: &str) -> Option<String> {
    let origin = parse_origin(ws_url)?;
    let scheme = match origin.scheme.as_str() {
        "ws" => "http",
        "wss" => "https",
        _ => return None,
    };
    let rest = ws_url.trim().split_once("://").map(|(_, rest)| rest)?;
    Some(format!("{scheme}://{rest}"))
}

fn handshake_extra_headers(
    page_url: Option<&str>,
    cookies: Option<&CookieJar>,
    ws_url: &str,
    now: u64,
    protocols: &[String],
) -> HeaderMap {
    let mut headers = HeaderMap::new();
    if let Some(origin) = page_origin_header(page_url) {
        headers.insert("Origin", &origin);
    }
    if let Some(cookies) = cookies {
        if let Some(url) = cookie_lookup_url(ws_url) {
            let cookie = cookies.header_for_request(&url, page_url, "GET", false, now);
            if !cookie.is_empty() {
                headers.insert("Cookie", &cookie);
            }
        }
    }
    let offered: Vec<&str> = protocols
        .iter()
        .map(|protocol| protocol.as_str())
        .filter(|protocol| is_token(protocol))
        .collect();
    if !offered.is_empty() {
        headers.insert("Sec-WebSocket-Protocol", &offered.join(", "));
    }
    // The engine supports permessage-deflate (RSV1 framing plus
    // compress/decompress); offer it on every hub page connection. The desktop
    // ws tunnel copies this header upstream and splices the raw socket, so the
    // offer reaches the Manager through the local proxy; a server that declines
    // simply omits the response extension and the socket stays uncompressed.
    headers.insert("Sec-WebSocket-Extensions", "permessage-deflate");
    headers
}

fn resolve_websocket_url(page_url: Option<&str>, target: &str) -> String {
    let target = target.trim();
    if target.starts_with("ws://") || target.starts_with("wss://") {
        return target.to_string();
    }
    if let Some(page_url) = page_url {
        if let Some(resolved) = resolve_url(page_url, target) {
            if let Some(rest) = resolved.strip_prefix("https://") {
                return format!("wss://{rest}");
            }
            if let Some(rest) = resolved.strip_prefix("http://") {
                return format!("ws://{rest}");
            }
            return resolved;
        }
    }
    target.to_string()
}

fn state_code(state: WebSocketState) -> u8 {
    match state {
        WebSocketState::Connecting => 0,
        WebSocketState::Open => 1,
        WebSocketState::Closing => 2,
        WebSocketState::Closed => 3,
    }
}

type Connector = Box<dyn FnMut(&str, &HeaderMap) -> Result<WebSocket, WebSocketError> + Send>;

/// Maximum bytes a `WebSocket` may queue while still CONNECTING; sending past
/// it raises `QueueFull` and leaves the queue untouched.
pub const MAX_QUEUED_SEND_BYTES: usize = 4 * 1024 * 1024;

struct WsConnection {
    url: String,
    socket: Option<WebSocket>,
    state: WebSocketState,
    handler: Option<String>,
    error: Option<String>,
    close_code: Option<u16>,
    close_reason: String,
    protocols: Vec<String>,
    protocol: Option<String>,
    events: VecDeque<(String, String)>,
    /// Text/binary messages sent before the socket opened (FLUSHED at `open`).
    queued: VecDeque<(bool, Vec<u8>)>,
    queued_bytes: usize,
}

struct WebSocketHubState {
    next_id: u32,
    connections: BTreeMap<u32, WsConnection>,
    connector: Connector,
    page_url: Option<String>,
    cookies: Option<CookieJar>,
}

/// Per-page WebSocket clients for the JS event loop. `pump` connects new
/// sockets, polls messages non-blockingly and delivers events to each
/// connection's registered global handler.
#[derive(Clone)]
pub struct WebSocketHub {
    inner: Arc<Mutex<WebSocketHubState>>,
}

impl Default for WebSocketHub {
    fn default() -> WebSocketHub {
        WebSocketHub::new()
    }
}

impl WebSocketHub {
    pub fn new() -> WebSocketHub {
        WebSocketHub::with_headers_connector(default_connect)
    }

    /// Whether any connection needs the host loop to pump now: a connecting or
    /// closing socket, queued outbound data, or undelivered events.
    pub fn needs_immediate_pump(&self) -> bool {
        let state = self.lock();
        state.connections.values().any(|connection| {
            !connection.events.is_empty()
                || !connection.queued.is_empty()
                || matches!(
                    connection.state,
                    WebSocketState::Connecting | WebSocketState::Closing
                )
        })
    }

    /// Whether any socket is open and waiting for incoming messages.
    pub fn has_open_socket(&self) -> bool {
        let state = self.lock();
        state
            .connections
            .values()
            .any(|connection| matches!(connection.state, WebSocketState::Open))
    }

    pub fn with_connector(
        mut connector: impl FnMut(&str) -> Result<WebSocket, WebSocketError> + Send + 'static,
    ) -> WebSocketHub {
        WebSocketHub::with_headers_connector(move |url, _headers| connector(url))
    }

    pub fn with_headers_connector(
        connector: impl FnMut(&str, &HeaderMap) -> Result<WebSocket, WebSocketError> + Send + 'static,
    ) -> WebSocketHub {
        WebSocketHub {
            inner: Arc::new(Mutex::new(WebSocketHubState {
                next_id: 1,
                connections: BTreeMap::new(),
                connector: Box::new(connector),
                page_url: None,
                cookies: None,
            })),
        }
    }

    /// Share the page's cookie jar so WebSocket handshakes carry matching
    /// cookies (including HttpOnly and Secure over wss://).
    pub fn set_cookie_jar(&self, cookies: &CookieJar) {
        self.lock().cookies = Some(cookies.clone());
    }

    fn lock(&self) -> MutexGuard<'_, WebSocketHubState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Page URL used to resolve relative WebSocket URLs.
    pub fn configure(&self, page_url: &str) {
        self.lock().page_url = Some(page_url.to_string());
    }

    pub fn create(&self, url: &str) -> u32 {
        self.create_with_protocols(url, &[])
    }

    /// Create a connection requesting `protocols` (`Sec-WebSocket-Protocol`).
    /// Invalid tokens are dropped; the server's selected protocol is exposed
    /// by `protocol(id)` after the handshake.
    pub fn create_with_protocols(&self, url: &str, protocols: &[String]) -> u32 {
        let protocols: Vec<String> = protocols
            .iter()
            .map(|protocol| protocol.trim().to_string())
            .filter(|protocol| is_token(protocol))
            .take(16)
            .collect();
        let mut state = self.lock();
        let url = resolve_websocket_url(state.page_url.as_deref(), url);
        let id = state.next_id;
        state.next_id = state.next_id.wrapping_add(1).max(1);
        state.connections.insert(
            id,
            WsConnection {
                url,
                socket: None,
                state: WebSocketState::Connecting,
                handler: None,
                error: None,
                close_code: None,
                close_reason: String::new(),
                protocols,
                protocol: None,
                events: VecDeque::new(),
                queued: VecDeque::new(),
                queued_bytes: 0,
            },
        );
        id
    }

    pub fn set_handler(&self, id: u32, name: &str) {
        if let Some(connection) = self.lock().connections.get_mut(&id) {
            connection.handler = Some(name.to_string());
        }
    }

    pub fn send(&self, id: u32, text: &str) -> Result<(), WebSocketError> {
        self.send_payload(id, false, text.as_bytes())
    }

    /// Send one binary message (a `WebSocket` binary frame).
    pub fn send_binary(&self, id: u32, data: &[u8]) -> Result<(), WebSocketError> {
        self.send_payload(id, true, data)
    }

    /// Send a text or binary message; a CONNECTING socket queues it (bounded
    /// by `MAX_QUEUED_SEND_BYTES`) and `pump` flushes the queue once open.
    fn send_payload(&self, id: u32, binary: bool, data: &[u8]) -> Result<(), WebSocketError> {
        let mut state = self.lock();
        let connection = state
            .connections
            .get_mut(&id)
            .ok_or_else(|| WebSocketError::Protocol(format!("unknown WebSocket id {id}")))?;
        match connection.state {
            WebSocketState::Connecting => {
                if connection.queued_bytes.saturating_add(data.len()) > MAX_QUEUED_SEND_BYTES {
                    return Err(WebSocketError::QueueFull {
                        queued: connection.queued_bytes,
                        limit: MAX_QUEUED_SEND_BYTES,
                    });
                }
                connection.queued_bytes += data.len();
                connection.queued.push_back((binary, data.to_vec()));
                Ok(())
            }
            WebSocketState::Open => {
                let socket = connection.socket.as_mut().ok_or(WebSocketError::Closed)?;
                if binary {
                    socket.send_binary(data)
                } else {
                    let text = std::str::from_utf8(data)
                        .map_err(|_| WebSocketError::Protocol("text message is not UTF-8".to_string()))?;
                    socket.send_text(text)
                }
            }
            _ => Err(WebSocketError::Closed),
        }
    }

    /// Bytes queued (or written by the shim) for this socket while it is not
    /// open yet — the `WebSocket.bufferedAmount` reading.
    pub fn buffered_amount(&self, id: u32) -> usize {
        self.lock()
            .connections
            .get(&id)
            .map_or(0, |connection| connection.queued_bytes)
    }

    pub fn close(&self, id: u32, code: u16, reason: &str) {
        let mut state = self.lock();
        let Some(connection) = state.connections.get_mut(&id) else {
            return;
        };
        match connection.state {
            WebSocketState::Open => {
                if let Some(socket) = connection.socket.as_mut() {
                    let _ = socket.send_close(code, reason);
                }
                connection.state = WebSocketState::Closing;
            }
            WebSocketState::Connecting => {
                connection.state = WebSocketState::Closed;
                connection.queued.clear();
                connection.queued_bytes = 0;
                connection
                    .events
                    .push_back(("close".to_string(), String::new()));
            }
            _ => {}
        }
    }

    pub fn remove(&self, id: u32) {
        self.lock().connections.remove(&id);
    }

    pub fn close_reason(&self, id: u32) -> String {
        self.lock()
            .connections
            .get(&id)
            .map(|connection| connection.close_reason.clone())
            .unwrap_or_default()
    }

    pub fn ready_state(&self, id: u32) -> WebSocketState {
        self.lock()
            .connections
            .get(&id)
            .map_or(WebSocketState::Closed, |connection| connection.state)
    }

    pub fn close_code(&self, id: u32) -> u16 {
        self.lock()
            .connections
            .get(&id)
            .and_then(|connection| connection.close_code)
            .unwrap_or(0)
    }

    /// The subprotocol the server selected for this connection, if any.
    pub fn protocol(&self, id: u32) -> Option<String> {
        self.lock()
            .connections
            .get(&id)
            .and_then(|connection| connection.protocol.clone())
    }

    pub fn error(&self, id: u32) -> Option<String> {
        self.lock()
            .connections
            .get(&id)
            .and_then(|connection| connection.error.clone())
    }

    /// Connect new sockets, poll every open socket and deliver up to
    /// `max_events` events to registered handlers through `runtime`.
    pub fn pump(
        &self,
        runtime: &mut dyn JsRuntime,
        max_events: usize,
    ) -> Result<usize, JsError> {
        let mut deliveries: Vec<(String, String, String)> = Vec::new();
        {
            let mut state = self.lock();
            let ids: Vec<u32> = state.connections.keys().copied().collect();
            for id in ids {
                let (connect_url, protocols) = match state.connections.get(&id) {
                    Some(connection)
                        if connection.socket.is_none()
                            && connection.state == WebSocketState::Connecting =>
                    {
                        (Some(connection.url.clone()), connection.protocols.clone())
                    }
                    _ => (None, Vec::new()),
                };
                if let Some(url) = connect_url {
                    let extra = handshake_extra_headers(
                        state.page_url.as_deref(),
                        state.cookies.as_ref(),
                        &url,
                        now_seconds(),
                        &protocols,
                    );
                    let result = (state.connector)(&url, &extra);
                    if let Some(connection) = state.connections.get_mut(&id) {
                        match result {
                            Ok(mut socket) => {
                                let _ = socket.set_nonblocking();
                                connection.protocol = socket.protocol().map(str::to_string);
                                connection.socket = Some(socket);
                                connection.state = WebSocketState::Open;
                                while let Some((binary, payload)) = connection.queued.pop_front() {
                                    connection.queued_bytes =
                                        connection.queued_bytes.saturating_sub(payload.len());
                                    if let Some(socket) = connection.socket.as_mut() {
                                        if binary {
                                            let _ = socket.send_binary(&payload);
                                        } else if let Ok(text) = std::str::from_utf8(&payload) {
                                            let _ = socket.send_text(text);
                                        }
                                    }
                                }
                                connection.queued_bytes = 0;
                                connection
                                    .events
                                    .push_back(("open".to_string(), String::new()));
                            }
                            Err(error) => {
                                connection.error = Some(error.to_string());
                                connection.state = WebSocketState::Closed;
                                connection
                                    .events
                                    .push_back(("error".to_string(), String::new()));
                                connection
                                    .events
                                    .push_back(("close".to_string(), String::new()));
                            }
                        }
                    }
                }
                let Some(connection) = state.connections.get_mut(&id) else {
                    continue;
                };
                if connection.state == WebSocketState::Open
                    || connection.state == WebSocketState::Closing
                {
                    let mut pending: Vec<(String, String)> = Vec::new();
                    let mut closed = false;
                    let mut close_code: Option<u16> = None;
                    let mut close_reason: Option<String> = None;
                    let mut error_text = None;
                    if let Some(socket) = connection.socket.as_mut() {
                        for _ in 0..16 {
                            match socket.poll_message() {
                                Ok(WebSocketPoll::Message(WebSocketMessage::Text(text))) => {
                                    pending.push(("message".to_string(), text));
                                }
                                Ok(WebSocketPoll::Message(WebSocketMessage::Binary(data))) => {
                                    pending.push(("binary".to_string(), base64_encode(&data)));
                                }
                                Ok(WebSocketPoll::Closed) => {
                                    close_code = socket.close_code();
                                    let reason = socket.close_reason().to_string();
                                    close_reason = Some(reason.clone());
                                    closed = true;
                                    pending.push(("close".to_string(), reason));
                                    break;
                                }
                                Ok(WebSocketPoll::Pending) => break,
                                Err(error) => {
                                    error_text = Some(error.to_string());
                                    closed = true;
                                    pending.push(("error".to_string(), String::new()));
                                    pending.push(("close".to_string(), String::new()));
                                    break;
                                }
                            }
                        }
                    }
                    if let Some(code) = close_code {
                        connection.close_code = Some(code);
                    }
                    if let Some(reason) = close_reason {
                        connection.close_reason = reason;
                    }
                    if let Some(error) = error_text {
                        connection.error = Some(error);
                    }
                    if closed {
                        connection.state = WebSocketState::Closed;
                    }
                    for event in pending {
                        connection.events.push_back(event);
                    }
                }
            }
            for connection in state.connections.values_mut() {
                let Some(handler) = connection.handler.clone() else {
                    continue;
                };
                while deliveries.len() < max_events {
                    let Some((event, data)) = connection.events.pop_front() else {
                        break;
                    };
                    deliveries.push((handler.clone(), event, data));
                }
                if deliveries.len() >= max_events {
                    break;
                }
            }
        }
        let count = deliveries.len();
        for (handler, event, data) in deliveries {
            runtime.call_global(
                &handler,
                &[JsValue::String(event), JsValue::String(data)],
            )?;
        }
        Ok(count)
    }

    /// Register the `__jawn_ws_*` host functions and evaluate
    /// `WEBSOCKET_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_open",
            Box::new(move |args| {
                with_host_boundary(args, 1, 2, |arguments| {
                    let url = arguments.string(0).map_err(boundary_error)?;
                    let offered = if arguments.is_nullish(1) {
                        ""
                    } else {
                        arguments.string(1).map_err(boundary_error)?
                    };
                    let protocols: Vec<String> = offered
                        .split(',')
                        .map(|protocol| protocol.trim().to_string())
                        .filter(|protocol| !protocol.is_empty())
                        .collect();
                    Ok(JsValue::Number(
                        hub.create_with_protocols(url, &protocols) as f64,
                    ))
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_protocol",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    Ok(match hub.protocol(id) {
                        Some(protocol) => JsValue::String(protocol),
                        None => JsValue::Null,
                    })
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_set_handler",
            Box::new(move |args| {
                with_host_boundary(args, 2, 2, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    arguments.string(1).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    let name = ws_string_arg(args.get(1), "WebSocket handler name")?;
                    hub.set_handler(id, &name);
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_send",
            Box::new(move |args| {
                with_host_boundary(args, 2, 2, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    arguments.string(1).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    let text = ws_string_arg(args.get(1), "WebSocket message")?;
                    hub.send(id, &text)
                        .map_err(|error| JsError::new(error.to_string()))?;
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_send_binary",
            Box::new(move |args| {
                with_host_boundary(args, 2, 2, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    arguments.string(1).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    let encoded = ws_string_arg(args.get(1), "WebSocket binary message")?;
                    let data = base64_decode(&encoded)
                        .ok_or_else(|| JsError::new("WebSocket binary data must be base64"))?;
                    hub.send_binary(id, &data)
                        .map_err(|error| JsError::new(error.to_string()))?;
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_buffered_amount",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    Ok(JsValue::Number(hub.buffered_amount(id) as f64))
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_close",
            Box::new(move |args| {
                with_host_boundary(args, 1, 3, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    if !arguments.is_nullish(1) {
                        arguments.number(1).map_err(boundary_error)?;
                    }
                    if !arguments.is_nullish(2) {
                        arguments.string(2).map_err(boundary_error)?;
                    }
                    let id = ws_id_arg(args.first())?;
                    let code = args
                        .get(1)
                        .and_then(JsValue::as_f64)
                        .map(|value| value.clamp(0.0, 65535.0) as u16)
                        .unwrap_or(1000);
                    let reason = args.get(2).and_then(JsValue::as_str).unwrap_or("");
                    hub.close(id, code, reason);
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_ready_state",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    Ok(JsValue::Number(state_code(hub.ready_state(id)) as f64))
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_close_code",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    Ok(JsValue::Number(hub.close_code(id) as f64))
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_ws_error",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    arguments.number(0).map_err(boundary_error)?;
                    let id = ws_id_arg(args.first())?;
                    Ok(match hub.error(id) {
                        Some(error) => JsValue::String(error),
                        None => JsValue::Null,
                    })
                })
            }),
        )?;
        runtime.eval(WEBSOCKET_SHIM_JS)?;
        Ok(())
    }
}

fn boundary_error(error: BoundaryError) -> JsError {
    JsError::new(error.to_string())
}

fn ws_id_arg(value: Option<&JsValue>) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new("WebSocket id must be a non-negative number"))?;
    Ok(number as u32)
}

fn ws_string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

/// A byte-stream wrapper shared between a client and a test/server handle.
#[derive(Clone, Debug, Default)]
pub struct MemoryStream {
    client_input: Arc<Mutex<Vec<u8>>>,
    client_output: Arc<Mutex<Vec<u8>>>,
    closed: Arc<Mutex<bool>>,
}

impl MemoryStream {
    pub fn new() -> MemoryStream {
        MemoryStream::default()
    }

    fn lock(buffer: &Arc<Mutex<Vec<u8>>>) -> MutexGuard<'_, Vec<u8>> {
        buffer.lock().unwrap_or_else(|poison| poison.into_inner())
    }

    /// Queue bytes the client will read.
    pub fn feed(&self, bytes: &[u8]) {
        MemoryStream::lock(&self.client_input).extend_from_slice(bytes);
    }

    /// Take the bytes the client has written.
    pub fn written(&self) -> Vec<u8> {
        std::mem::take(&mut *MemoryStream::lock(&self.client_output))
    }

    pub fn close_input(&self) {
        *self.closed.lock().unwrap_or_else(|poison| poison.into_inner()) = true;
    }
}

impl WebSocketStream for MemoryStream {
    fn read(&mut self, buffer: &mut [u8]) -> Result<usize, WebSocketError> {
        let mut input = MemoryStream::lock(&self.client_input);
        if input.is_empty() {
            if *self.closed.lock().unwrap_or_else(|poison| poison.into_inner()) {
                return Ok(0);
            }
            return Err(WebSocketError::Transport(
                "memory stream has no bytes to read".to_string(),
            ));
        }
        let count = buffer.len().min(input.len());
        buffer[..count].copy_from_slice(&input[..count]);
        input.drain(..count);
        Ok(count)
    }

    fn write_all(&mut self, bytes: &[u8]) -> Result<(), WebSocketError> {
        MemoryStream::lock(&self.client_output).extend_from_slice(bytes);
        Ok(())
    }

    fn poll_read(&mut self, buffer: &mut [u8]) -> Result<Option<usize>, WebSocketError> {
        let mut input = MemoryStream::lock(&self.client_input);
        if input.is_empty() {
            if *self.closed.lock().unwrap_or_else(|poison| poison.into_inner()) {
                return Ok(Some(0));
            }
            return Ok(None);
        }
        let count = buffer.len().min(input.len());
        buffer[..count].copy_from_slice(&input[..count]);
        input.drain(..count);
        Ok(Some(count))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawn_web_core::runtime::test_support::RecordingRuntime;
    use jawn_web_core::runtime::JsValue;
    use std::net::TcpListener;
    use std::thread;

    fn test_socket(url: &str, frames: &[Vec<u8>]) -> (WebSocket, MemoryStream) {
        let key = "dGhlIHNhbXBsZSBub25jZQ==";
        let accept = accept_key(key);
        let stream = MemoryStream::new();
        let mut incoming = handshake_response(&accept);
        for frame in frames {
            incoming.extend_from_slice(frame);
        }
        stream.feed(&incoming);
        let socket = WebSocket::handshake_with_key(Box::new(stream.clone()), url, key).unwrap();
        let _ = stream.written();
        (socket, stream)
    }

    #[test]
    fn web_socket_hub_pumps_open_message_and_close_events() {
        let text = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Text,
            payload: b"hello ws".to_vec(),
        }
        .encode(None);
        let close = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Close,
            payload: close_payload(1000, "bye"),
        }
        .encode(None);
        let (socket, _stream) = test_socket("ws://example.com/ws", &[text, close]);
        let mut once = Some(socket);
        let hub = WebSocketHub::with_connector(move |_| {
            once.take()
                .ok_or_else(|| WebSocketError::Transport("no socket".to_string()))
        });
        let id = hub.create("ws://example.com/ws");
        let mut runtime = RecordingRuntime::new();
        let events = Arc::new(Mutex::new(Vec::<(String, String)>::new()));
        let captured = events.clone();
        runtime
            .define_host_function(
                "ws_probe",
                Box::new(move |args| {
                    let event = args
                        .first()
                        .and_then(JsValue::as_str)
                        .unwrap_or("")
                        .to_string();
                    let data = args
                        .get(1)
                        .and_then(JsValue::as_str)
                        .unwrap_or("")
                        .to_string();
                    captured.lock().unwrap().push((event, data));
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();
        hub.set_handler(id, "ws_probe");
        assert!(hub.pump(&mut runtime, 16).unwrap() >= 3);
        let events = events.lock().unwrap().clone();
        assert_eq!(events[0].0, "open");
        assert!(
            events.iter().any(|(event, data)| event == "message" && data == "hello ws"),
            "{events:?}"
        );
        assert!(events.iter().any(|(event, _)| event == "close"), "{events:?}");
        assert_eq!(hub.ready_state(id), WebSocketState::Closed);
        assert_eq!(hub.close_code(id), 1000);
    }

    #[test]
    fn web_socket_hub_sends_frames_and_closes_with_the_peer() {
        let (socket, stream) = test_socket("ws://example.com/ws", &[]);
        let mut once = Some(socket);
        let hub = WebSocketHub::with_connector(move |_| {
            once.take()
                .ok_or_else(|| WebSocketError::Transport("no socket".to_string()))
        });
        let id = hub.create("ws://example.com/ws");
        let mut runtime = RecordingRuntime::new();
        hub.pump(&mut runtime, 4).unwrap();
        assert_eq!(hub.ready_state(id), WebSocketState::Open);

        hub.send(id, "hi").unwrap();
        let written = stream.written();
        let (frame, _) = decode_frame(&written).unwrap().unwrap();
        assert_eq!(frame.opcode, OpCode::Text);
        assert_eq!(frame.payload, b"hi");

        hub.close(id, 1000, "bye");
        assert_eq!(hub.ready_state(id), WebSocketState::Closing);
        let written = stream.written();
        let (frame, _) = decode_frame(&written).unwrap().unwrap();
        assert_eq!(frame.opcode, OpCode::Close);
        assert_eq!(parse_close_code(&frame.payload), Some(1000));

        stream.feed(
            &Frame {
                fin: true, rsv1: false,
                opcode: OpCode::Close,
                payload: close_payload(1000, ""),
            }
            .encode(None),
        );
        hub.pump(&mut runtime, 8).unwrap();
        assert_eq!(hub.ready_state(id), WebSocketState::Closed);
        assert_eq!(hub.close_code(id), 1000);
    }

    #[test]
    fn web_socket_hub_reports_connection_failures_and_exposes_host_functions() {
        let hub = WebSocketHub::with_connector(|_| {
            Err(WebSocketError::Transport("connection refused".to_string()))
        });
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("globalThis.WebSocket")));
        let id = runtime
            .call_global("__jawn_ws_open", &["ws://example.com/ws".into()])
            .unwrap();
        let id_number = id.as_f64().unwrap();
        runtime
            .call_global(
                "__jawn_ws_set_handler",
                &[id_number.into(), "ws_probe".into()],
            )
            .unwrap();
        runtime
            .define_host_function("ws_probe", Box::new(|_| Ok(JsValue::Undefined)))
            .unwrap();
        assert!(hub.pump(&mut runtime, 8).unwrap() >= 2);
        assert_eq!(
            runtime
                .call_global("__jawn_ws_ready_state", &[id_number.into()])
                .unwrap(),
            JsValue::Number(3.0)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_ws_error", &[id_number.into()])
                .unwrap()
                .as_str()
                .unwrap()
                .contains("connection refused"),
            true
        );
    }

    fn handshake_response(accept: &str) -> Vec<u8> {
        format!(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
        )
        .into_bytes()
    }

    #[test]
    fn computes_the_rfc6455_accept_key() {
        assert_eq!(
            accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
        let key = generate_client_key();
        assert_eq!(key.len(), 24, "16 bytes base64 encode to 24 chars: {key}");
        assert!(key.ends_with("=="));
    }

    #[test]
    fn builds_and_validates_the_handshake() {
        let request = handshake_request("ws://example.com:9001/chat?room=1", "key").unwrap();
        assert_eq!(request.method, "GET");
        assert_eq!(request.url, "http://example.com:9001/chat?room=1");
        assert_eq!(request.headers.get("upgrade"), Some("websocket"));
        assert_eq!(request.headers.get("connection"), Some("Upgrade"));
        assert_eq!(request.headers.get("sec-websocket-key"), Some("key"));
        assert_eq!(request.headers.get("sec-websocket-version"), Some("13"));
        let wire = String::from_utf8(request.to_http1().unwrap()).unwrap();
        assert!(wire.starts_with("GET /chat?room=1 HTTP/1.1\r\n"), "{wire}");
        assert!(wire.contains("Host: example.com:9001\r\n"), "{wire}");

        let accept = accept_key("key");
        let response = HttpResponse::parse_http1(&handshake_response(&accept), "ws://x").unwrap();
        validate_handshake(&response, "key").unwrap();
        assert!(validate_handshake(&response, "other").is_err());
        let bad = HttpResponse::parse_http1(
            b"HTTP/1.1 200 OK\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
            "ws://x",
        )
        .unwrap();
        assert!(validate_handshake(&bad, "key").is_err());
    }

    #[test]
    fn handshake_headers_carry_page_origin_and_cookies() {
        let mut extra = HeaderMap::new();
        extra.insert("Origin", "https://app.test");
        extra.insert("Cookie", "sid=1");
        extra.insert("Upgrade", "evil");
        extra.insert("Sec-WebSocket-Key", "bad");
        let request = handshake_request_with_headers("wss://api.test/ws", "key", &extra).unwrap();
        assert_eq!(request.headers.get("origin"), Some("https://app.test"));
        assert_eq!(request.headers.get("cookie"), Some("sid=1"));
        assert_eq!(request.headers.get("upgrade"), Some("websocket"));
        assert_eq!(request.headers.get("sec-websocket-key"), Some("key"));

        let jar = CookieJar::new();
        jar.store_set_cookie(
            "https://api.test/",
            "sid=secret; Path=/; HttpOnly; Secure; SameSite=None",
            100,
        )
        .unwrap();
        jar.store_set_cookie("https://api.test/", "lax=1; Path=/", 100)
            .unwrap();
        jar.store_set_cookie("https://other.test/", "foreign=1; Path=/", 100)
            .unwrap();
        let seen: Arc<Mutex<Vec<(String, Option<String>, Option<String>)>>> =
            Arc::new(Mutex::new(Vec::new()));
        let captured = seen.clone();
        let hub = WebSocketHub::with_headers_connector(move |url, headers| {
            captured.lock().unwrap().push((
                url.to_string(),
                headers.get("origin").map(|value| value.to_string()),
                headers.get("cookie").map(|value| value.to_string()),
            ));
            Err(WebSocketError::Transport("offline".to_string()))
        });
        hub.configure("https://app.test/page");
        hub.set_cookie_jar(&jar);
        let id = hub.create("wss://api.test/socket");
        let mut runtime = RecordingRuntime::new();
        hub.pump(&mut runtime, 8).unwrap();
        let seen = seen.lock().unwrap().clone();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].1.as_deref(), Some("https://app.test"));
        assert!(
            seen[0].2.as_deref().unwrap_or("").contains("sid=secret"),
            "{seen:?}"
        );
        assert!(
            !seen[0].2.as_deref().unwrap_or("").contains("lax=1"),
            "a cross-site WebSocket drops a default Lax cookie: {seen:?}"
        );
        assert!(
            !seen[0].2.as_deref().unwrap_or("").contains("foreign"),
            "{seen:?}"
        );
        assert_eq!(hub.ready_state(id), WebSocketState::Closed);
    }

    #[test]
    fn frames_roundtrip_masked_unmasked_and_extended_lengths() {
        let small = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Text,
            payload: b"hello".to_vec(),
        };
        let wire = small.encode(Some([1, 2, 3, 4]));
        assert_eq!(wire[1] & 0x80, 0x80, "client frames are masked");
        let (decoded, used) = decode_frame(&wire).unwrap().unwrap();
        assert_eq!(used, wire.len());
        assert_eq!(decoded, small);
        assert_eq!(decode_frame(&wire[..5]).unwrap(), None);

        let medium = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Binary,
            payload: vec![7u8; 200],
        };
        let wire = medium.encode(None);
        assert_eq!(wire[1], 126);
        let (decoded, _) = decode_frame(&wire).unwrap().unwrap();
        assert_eq!(decoded, medium);

        let large = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Binary,
            payload: vec![9u8; 70_000],
        };
        let wire = large.encode(Some([9, 8, 7, 6]));
        assert_eq!(wire[1], 127 | 0x80);
        let (decoded, _) = decode_frame(&wire).unwrap().unwrap();
        assert_eq!(decoded, large);
    }

    #[test]
    fn rejects_bad_frames_and_assembles_fragments() {
        assert!(decode_frame(&[0x71, 0x00]).is_err(), "rsv bits");
        assert!(decode_frame(&[0x03, 0x00]).is_err(), "unknown opcode");
        assert!(
            decode_frame(&[0x09, 0x00]).is_err(),
            "fragmented control frame"
        );
        assert!(
            decode_frame(&[0x89, 126, 0, 126]).is_err(),
            "oversized control frame"
        );

        let mut assembler = MessageAssembler::new();
        assert_eq!(
            assembler
                .push(Frame {
                    fin: false, rsv1: false,
                    opcode: OpCode::Text,
                    payload: b"hel".to_vec(),
                })
                .unwrap(),
            None
        );
        let finished = assembler
            .push(Frame {
                fin: true, rsv1: false,
                opcode: OpCode::Continuation,
                payload: b"lo".to_vec(),
            })
            .unwrap();
        assert_eq!(finished, Some(WebSocketMessage::Text("hello".to_string())));
        assert!(assembler
            .push(Frame {
                fin: true, rsv1: false,
                opcode: OpCode::Continuation,
                payload: b"x".to_vec(),
            })
            .is_err());
    }

    #[test]
    fn client_handshake_sends_masked_frames_and_handles_ping_and_close() {
        let key = "dGhlIHNhbXBsZSBub25jZQ==";
        let accept = accept_key(key);
        let stream = MemoryStream::new();
        stream.feed(&handshake_response(&accept));
        let mut client =
            WebSocket::handshake_with_key(Box::new(stream.clone()), "ws://example.com/ws", key)
                .unwrap();
        let request = String::from_utf8(stream.written()).unwrap();
        assert!(request.starts_with("GET /ws HTTP/1.1\r\n"), "{request}");
        assert!(request.contains(&format!("Sec-WebSocket-Key: {key}\r\n")));

        client.send_text("hi").unwrap();
        let written = stream.written();
        let (frame, used) = decode_frame(&written).unwrap().unwrap();
        assert_eq!(used, written.len());
        assert_eq!(frame.opcode, OpCode::Text);
        assert_eq!(frame.payload, b"hi");

        let server_text = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Text,
            payload: b"welcome".to_vec(),
        };
        stream.feed(&server_text.encode(None));
        // A ping first must be answered with a pong automatically.
        stream.feed(
            &Frame {
                fin: true, rsv1: false,
                opcode: OpCode::Ping,
                payload: b"p".to_vec(),
            }
            .encode(None),
        );
        let message = client.recv_message().unwrap().unwrap();
        assert_eq!(message, WebSocketMessage::Text("welcome".to_string()));
        // The next read processes the queued ping: it answers with a pong,
        // then runs out of bytes in the memory stream.
        assert!(client.recv_message().is_err());
        let pong_bytes = stream.written();
        let (frame, _) = decode_frame(&pong_bytes).unwrap().unwrap();
        assert_eq!(frame.opcode, OpCode::Pong);

        stream.feed(
            &Frame {
                fin: true, rsv1: false,
                opcode: OpCode::Close,
                payload: close_payload(1000, "bye"),
            }
            .encode(None),
        );
        assert_eq!(client.recv_message().unwrap(), None);
        assert_eq!(client.close_code(), Some(1000));
        assert_eq!(client.state(), WebSocketState::Closed);
        let close_echo = stream.written();
        assert!(decode_frame(&close_echo).unwrap().is_some());
    }

    #[cfg(feature = "native-tls")]
    #[test]
    fn tls_websocket_builds_a_wss_request_and_reports_unreachable_handshake() {
        let request = handshake_request("wss://example.com/chat", "key").unwrap();
        assert_eq!(request.url, "https://example.com/chat");
        assert!(handshake_request("http://example.com/", "key").is_err());
        match connect_tls("wss://127.0.0.1:1/ws") {
            Err(error) => {
                let text = error.to_string().to_lowercase();
                assert!(text.contains("connect") || text.contains("transport"), "{text}");
            }
            Ok(_) => panic!("unexpected TLS websocket connection"),
        }
    }

    #[test]
    fn tcp_client_connects_and_echoes_a_text_frame() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            let mut buffer = [0u8; 1024];
            loop {
                let read = stream.read(&mut buffer).unwrap();
                if read == 0 {
                    break;
                }
                request.extend_from_slice(&buffer[..read]);
                if request.windows(4).any(|window| window == b"\r\n\r\n") {
                    break;
                }
            }
            let text = String::from_utf8_lossy(&request).to_string();
            let key = text
                .lines()
                .find_map(|line| {
                    line.strip_prefix("Sec-WebSocket-Key: ")
                        .map(|value| value.trim().to_string())
                })
                .expect("handshake key");
            let accept = accept_key(&key);
            stream
                .write_all(&handshake_response(&accept))
                .unwrap();
            let mut frame_buffer = Vec::new();
            loop {
                let read = stream.read(&mut buffer).unwrap();
                if read == 0 {
                    return;
                }
                frame_buffer.extend_from_slice(&buffer[..read]);
                if let Some((frame, _)) = decode_frame(&frame_buffer).unwrap() {
                    let reply = Frame {
                        fin: true, rsv1: false,
                        opcode: frame.opcode,
                        payload: frame.payload,
                    };
                    stream.write_all(&reply.encode(None)).unwrap();
                    return;
                }
            }
        });
        let mut client = connect_tcp(&format!("ws://{address}/echo")).unwrap();
        assert_eq!(client.state(), WebSocketState::Open);
        client.send_text("echo me").unwrap();
        let message = client.recv_message().unwrap().unwrap();
        assert_eq!(message, WebSocketMessage::Text("echo me".to_string()));
        server.join().unwrap();
    }

    #[test]
    fn handshake_negotiates_a_requested_subprotocol() {
        let key = "dGhlIHNhbXBsZSBub25jZQ==";
        let accept = accept_key(key);
        let response_with = |protocol: &str| {
            format!(
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\nSec-WebSocket-Protocol: {protocol}\r\n\r\n"
            )
        };
        let extra = || {
            let mut headers = HeaderMap::new();
            headers.insert("Sec-WebSocket-Protocol", "chat, superchat");
            headers
        };
        let request =
            handshake_request_with_headers("ws://example.com/ws", key, &extra()).unwrap();
        assert_eq!(
            request.headers.get("sec-websocket-protocol"),
            Some("chat, superchat")
        );
        // Invalid protocol tokens drop the header so nothing injects.
        let mut bad = HeaderMap::new();
        bad.insert("Sec-WebSocket-Protocol", "chat, bad token");
        let request = handshake_request_with_headers("ws://example.com/ws", key, &bad).unwrap();
        assert_eq!(request.headers.get("sec-websocket-protocol"), None);

        let stream = MemoryStream::new();
        stream.feed(response_with("chat").as_bytes());
        let socket = WebSocket::handshake_with_key_and_headers(
            Box::new(stream.clone()),
            "ws://example.com/ws",
            key,
            &extra(),
        )
        .unwrap();
        assert_eq!(socket.protocol(), Some("chat"));

        let stream = MemoryStream::new();
        stream.feed(response_with("other").as_bytes());
        let error = match WebSocket::handshake_with_key_and_headers(
            Box::new(stream.clone()),
            "ws://example.com/ws",
            key,
            &extra(),
        ) {
            Ok(_) => panic!("an unrequested subprotocol must be rejected"),
            Err(error) => error,
        };
        assert!(
            error.to_string().contains("unrequested subprotocol"),
            "{error}"
        );
    }

    #[test]
    fn close_reason_parses_from_the_close_frame() {
        let payload = close_payload(1000, "bye now");
        assert_eq!(parse_close_code(&payload), Some(1000));
        assert_eq!(parse_close_reason(&payload), "bye now");
        assert_eq!(parse_close_reason(&payload[..1]), "");
        assert_eq!(parse_close_reason(&[]), "");
    }

    #[test]
    fn hub_negotiates_subprotocol_and_delivers_the_close_reason() {
        let key = "dGhlIHNhbXBsZSBub25jZQ==";
        let accept = accept_key(key);
        let seen = Arc::new(Mutex::new(Vec::<String>::new()));
        let captured = seen.clone();
        let hub = WebSocketHub::with_headers_connector(move |_url, headers| {
            captured.lock().unwrap().push(
                headers
                    .get("sec-websocket-protocol")
                    .unwrap_or("")
                    .to_string(),
            );
            let stream = MemoryStream::new();
            let mut incoming = format!(
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\nSec-WebSocket-Protocol: chat\r\n\r\n"
            )
            .into_bytes();
            incoming.extend_from_slice(
                &Frame {
                    fin: true, rsv1: false,
                    opcode: OpCode::Close,
                    payload: close_payload(1000, "bye"),
                }
                .encode(None),
            );
            stream.feed(&incoming);
            WebSocket::handshake_with_key_and_headers(
                Box::new(stream.clone()),
                "ws://example.com/ws",
                key,
                headers,
            )
        });
        let id = hub.create_with_protocols("ws://example.com/ws", &["chat".to_string()]);
        let mut runtime = RecordingRuntime::new();
        let events = Arc::new(Mutex::new(Vec::<(String, String)>::new()));
        let captured_events = events.clone();
        runtime
            .define_host_function(
                "ws_probe",
                Box::new(move |args| {
                    let event = args
                        .first()
                        .and_then(JsValue::as_str)
                        .unwrap_or("")
                        .to_string();
                    let data = args
                        .get(1)
                        .and_then(JsValue::as_str)
                        .unwrap_or("")
                        .to_string();
                    captured_events.lock().unwrap().push((event, data));
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();
        hub.set_handler(id, "ws_probe");
        hub.pump(&mut runtime, 16).unwrap();
        assert_eq!(seen.lock().unwrap().clone(), vec!["chat".to_string()]);
        assert_eq!(hub.protocol(id), Some("chat".to_string()));
        assert_eq!(hub.close_reason(id), "bye");
        let events = events.lock().unwrap().clone();
        assert!(
            events
                .iter()
                .any(|(event, data)| event == "close" && data == "bye"),
            "{events:?}"
        );
    }

    #[test]
    fn base64_decodes_and_rejects_invalid_input() {
        assert_eq!(base64_decode(""), Some(Vec::new()));
        assert_eq!(base64_encode(b"hello"), "aGVsbG8=");
        assert_eq!(base64_decode("aGVsbG8="), Some(b"hello".to_vec()));
        assert_eq!(base64_decode("AQID"), Some(vec![1, 2, 3]));
        assert_eq!(base64_decode("AQ=="), Some(vec![1]));
        assert_eq!(base64_decode("AQ I D"), Some(vec![1, 2, 3]));
        assert_eq!(base64_decode("!!!"), None);
        assert_eq!(base64_decode("AQ="), None);
        assert_eq!(base64_decode("A==="), None);
        assert_eq!(base64_decode("AQ=A"), None);
        for len in 0..24usize {
            let bytes: Vec<u8> = (0..len).map(|i| (i * 37 + 11) as u8).collect();
            assert_eq!(base64_decode(&base64_encode(&bytes)), Some(bytes));
        }
    }

    #[test]
    fn web_socket_hub_sends_and_receives_binary_messages() {
        let (socket, stream) = test_socket("ws://example.com/ws", &[]);
        let mut once = Some(socket);
        let hub = WebSocketHub::with_connector(move |_| {
            once.take()
                .ok_or_else(|| WebSocketError::Transport("no socket".to_string()))
        });
        let id = hub.create("ws://example.com/ws");
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime.evals[0].contains("binaryType"));
        let events = Arc::new(Mutex::new(Vec::<(String, String)>::new()));
        let captured = events.clone();
        runtime
            .define_host_function(
                "ws_probe",
                Box::new(move |args| {
                    let event = args
                        .first()
                        .and_then(JsValue::as_str)
                        .unwrap_or("")
                        .to_string();
                    let data = args
                        .get(1)
                        .and_then(JsValue::as_str)
                        .unwrap_or("")
                        .to_string();
                    captured.lock().unwrap().push((event, data));
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();
        hub.set_handler(id, "ws_probe");
        hub.pump(&mut runtime, 8).unwrap();
        assert_eq!(hub.ready_state(id), WebSocketState::Open);

        hub.send_binary(id, &[1, 2, 3]).unwrap();
        let written = stream.written();
        let (frame, _) = decode_frame(&written).unwrap().unwrap();
        assert_eq!(frame.opcode, OpCode::Binary);
        assert_eq!(frame.payload, vec![1, 2, 3]);

        runtime
            .call_global(
                "__jawn_ws_send_binary",
                &[(id as f64).into(), "BAUG".into()],
            )
            .unwrap();
        let written = stream.written();
        let (frame, _) = decode_frame(&written).unwrap().unwrap();
        assert_eq!(frame.opcode, OpCode::Binary);
        assert_eq!(frame.payload, vec![4, 5, 6]);
        assert!(runtime
            .call_global("__jawn_ws_send_binary", &[(id as f64).into(), "!!!".into()])
            .is_err());

        stream.feed(
            &Frame {
                fin: true, rsv1: false,
                opcode: OpCode::Binary,
                payload: vec![200, 201],
            }
            .encode(None),
        );
        hub.pump(&mut runtime, 8).unwrap();
        let events = events.lock().unwrap().clone();
        assert!(
            events
                .iter()
                .any(|(event, data)| event == "binary" && *data == base64_encode(&[200, 201])),
            "{events:?}"
        );
    }

    #[test]
    fn decode_frame_refuses_payloads_over_the_frame_cap() {
        let length = (MAX_FRAME_PAYLOAD_BYTES as u64) + 1;
        let mut bytes = vec![0x82, 127];
        bytes.extend_from_slice(&length.to_be_bytes());
        let error = decode_frame(&bytes).unwrap_err();
        assert!(error.to_string().contains("over the"), "{error}");
        let mut at_cap = vec![0x82, 127];
        at_cap.extend_from_slice(&(MAX_FRAME_PAYLOAD_BYTES as u64).to_be_bytes());
        assert!(matches!(decode_frame(&at_cap), Ok(None)), "at the cap waits for bytes");
    }

    #[test]
    fn message_assembler_refuses_messages_over_its_limit() {
        let mut assembler = MessageAssembler::with_limit(8);
        assert_eq!(assembler.max_message_bytes(), 8);
        let first = Frame {
            fin: false, rsv1: false,
            opcode: OpCode::Text,
            payload: b"12345".to_vec(),
        };
        assert!(assembler.push(first).unwrap().is_none());
        let second = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Continuation,
            payload: b"67890".to_vec(),
        };
        let error = assembler.push(second).unwrap_err();
        assert!(error.to_string().contains("message exceeds"), "{error}");
        let mut single = MessageAssembler::with_limit(4);
        let frame = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Binary,
            payload: b"12345".to_vec(),
        };
        assert!(single.push(frame).is_err());
        let mut ok = MessageAssembler::with_limit(8);
        let frame = Frame {
            fin: true, rsv1: false,
            opcode: OpCode::Text,
            payload: b"12345678".to_vec(),
        };
        assert_eq!(
            ok.push(frame).unwrap(),
            Some(WebSocketMessage::Text("12345678".to_string()))
        );
    }

    #[test]
    fn websocket_host_functions_validate_boundary_arguments() {
        use jawn_web_core::hardening::{ReentrancyGuard, MAX_HOST_REENTRANCY_DEPTH};
        let hub = WebSocketHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();

        let error = runtime
            .call_global("__jawn_ws_open", &[])
            .unwrap_err();
        assert!(error.message.contains("arguments"), "{}", error.message);
        let error = runtime
            .call_global("__jawn_ws_open", &["ws://bad\0url/".into(), "".into()])
            .unwrap_err();
        assert!(error.message.contains("NUL"), "{}", error.message);
        let error = runtime
            .call_global("__jawn_ws_ready_state", &[f64::NAN.into()])
            .unwrap_err();
        assert!(error.message.contains("finite number"), "{}", error.message);
        let mut held = Vec::new();
        for _ in 0..MAX_HOST_REENTRANCY_DEPTH {
            held.push(ReentrancyGuard::enter().unwrap());
        }
        let error = runtime
            .call_global("__jawn_ws_ready_state", &[1.0.into()])
            .unwrap_err();
        assert!(error.message.contains("re-entrancy"), "{}", error.message);
        drop(held);
        assert!(runtime
            .call_global("__jawn_ws_ready_state", &[1.0.into()])
            .is_ok());
    }

    #[test]
    fn permessage_deflate_negotiation_and_round_trip() {
        let parsed = parse_permessage_deflate(
            "permessage-deflate; server_no_context_takeover; client_max_window_bits=12",
        )
        .unwrap();
        assert!(parsed.server_no_context_takeover);
        assert_eq!(parsed.client_max_window_bits, Some(12));
        assert!(parse_permessage_deflate("permessage-deflate; bogus=1").is_none());
        let mut extra = HeaderMap::new();
        extra.insert(
            "sec-websocket-extensions",
            "permessage-deflate; client_no_context_takeover",
        );
        let request =
            handshake_request_with_headers("ws://example.com/ws", "key", &extra).unwrap();
        assert_eq!(
            request.headers.get("sec-websocket-extensions"),
            Some("permessage-deflate")
        );
        let data = b"hello permessage deflate".repeat(10);
        let compressed = compress_permessage_deflate(&data).unwrap();
        let restored = decompress_permessage_deflate(&compressed, 1024).unwrap();
        assert_eq!(restored, data);
        assert!(decompress_permessage_deflate(&compressed, 10).is_err());
        let empty = compress_permessage_deflate(b"").unwrap();
        assert!(decompress_permessage_deflate(&empty, 10).unwrap().is_empty());
        assert!(decompress_permessage_deflate(&[0xff, 0xff, 0xff], 100).is_err());
        assert!(compress_permessage_deflate(&vec![0u8; MAX_PERMESSAGE_DEFLATE_BYTES + 1])
            .is_err());
    }

    #[test]
    fn permessage_deflate_compressed_frame_round_trips_through_memory_stream() {
        let key = "dGhlIHNhbXBsZSBub25jZQ==";
        let accept = accept_key(key);
        let response = format!(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n"
        );

        let original = b"permessage-deflate server frame ".repeat(8);
        let compressed = compress_permessage_deflate(&original).unwrap();
        let server_frame = Frame {
            fin: true,
            rsv1: true,
            opcode: OpCode::Binary,
            payload: compressed,
        }
        .encode(None);

        let stream = MemoryStream::new();
        let mut incoming = response.into_bytes();
        incoming.extend_from_slice(&server_frame);
        stream.feed(&incoming);

        let mut extra = HeaderMap::new();
        extra.insert("sec-websocket-extensions", "permessage-deflate");
        let mut client = WebSocket::handshake_with_key_and_headers(
            Box::new(stream.clone()),
            "ws://example.com/ws",
            key,
            &extra,
        )
        .unwrap();
        assert!(
            client.permessage_deflate().is_some(),
            "permessage-deflate was negotiated"
        );

        let message = client.recv_message().unwrap().expect("a data message");
        match message {
            WebSocketMessage::Binary(data) => assert_eq!(data, original),
            other => panic!("expected a binary message, got {other:?}"),
        }

        let request = String::from_utf8(stream.written()).unwrap();
        assert!(
            request.contains("Sec-WebSocket-Extensions: permessage-deflate"),
            "client offered permessage-deflate: {request}"
        );

        // Once the extension is on, outgoing data is compressed and marked RSV1.
        let outgoing = b"client compressed binary message ".repeat(8);
        client.send_binary(&outgoing).unwrap();
        let written = stream.written();
        let (sent_frame, _) = decode_frame(&written).unwrap().unwrap();
        assert!(sent_frame.rsv1, "outgoing data frame sets RSV1");
        let sent_payload =
            decompress_permessage_deflate(&sent_frame.payload, MAX_MESSAGE_BYTES).unwrap();
        assert_eq!(sent_payload, outgoing);
    }

    #[test]
    fn hub_handshake_offers_permessage_deflate_by_default() {
        let headers = handshake_extra_headers(None, None, "ws://example.com/ws", 0, &[]);
        assert_eq!(
            headers.get("sec-websocket-extensions"),
            Some("permessage-deflate"),
            "hub page sockets offer permessage-deflate unless explicitly overridden"
        );
    }

    #[cfg(not(feature = "native-tls"))]
    #[test]
    fn wss_without_native_tls_is_a_clear_refusal() {
        let error = match connect_wss("wss://untrusted.example/socket", &HeaderMap::new()) {
            Err(error) => error,
            Ok(_) => panic!("a desktop build without native-tls refuses direct wss"),
        };
        let message = error.to_string().to_lowercase();
        assert!(
            message.contains("native-tls") || message.contains("wss") || message.contains("tls"),
            "expected a clear unsupported-wss/native-tls refusal, got: {error}"
        );
    }
}
