//! WebSocket support for `jawn-web` (A5, RFC 6455).
//!
//! The module owns the protocol: client handshake keys/validation (SHA-1 and
//! base64 without external crates), masked/unmasked frame encoding and
//! decoding, fragmented message assembly, ping/pong and close handling. The
//! client runs over a small `WebSocketStream` seam so the host can supply TCP,
//! TLS or platform sockets; `connect_tcp` wires a plain `ws://` connection for
//! the default build. The JS `WebSocket` event-loop binding and the `wss://`
//! TLS transport are later slices.

use std::fmt;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::net::{HeaderMap, HttpRequest, HttpResponse, NetError};
use crate::storage::parse_origin;

/// RFC 6455 GUID mixed into the client key to compute the accept value.
pub const WEBSOCKET_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// A fatal WebSocket protocol/transport error.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebSocketError {
    Protocol(String),
    Closed,
    Transport(String),
}

impl fmt::Display for WebSocketError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            WebSocketError::Protocol(message) => write!(f, "websocket protocol error: {message}"),
            WebSocketError::Closed => write!(f, "websocket connection is closed"),
            WebSocketError::Transport(message) => write!(f, "websocket transport error: {message}"),
        }
    }
}

impl std::error::Error for WebSocketError {}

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

/// Decode one frame from the front of `bytes`. Returns `Ok(None)` when more
/// bytes are needed, plus the consumed length on success.
pub fn decode_frame(bytes: &[u8]) -> Result<Option<(Frame, usize)>, WebSocketError> {
    if bytes.len() < 2 {
        return Ok(None);
    }
    let first = bytes[0];
    let second = bytes[1];
    if first & 0x70 != 0 {
        return Err(WebSocketError::Protocol(
            "reserved bits are set without a negotiated extension".to_string(),
        ));
    }
    let fin = first & 0x80 != 0;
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
#[derive(Clone, Debug, Default)]
pub struct MessageAssembler {
    opcode: Option<OpCode>,
    data: Vec<u8>,
}

impl MessageAssembler {
    pub fn new() -> MessageAssembler {
        MessageAssembler::default()
    }

    pub fn push(&mut self, frame: Frame) -> Result<Option<WebSocketMessage>, WebSocketError> {
        match frame.opcode {
            OpCode::Continuation => {
                let opcode = self.opcode.ok_or_else(|| {
                    WebSocketError::Protocol("continuation without a started message".to_string())
                })?;
                self.data.extend_from_slice(&frame.payload);
                if frame.fin {
                    self.opcode = None;
                    let data = std::mem::take(&mut self.data);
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
                if frame.fin {
                    Ok(Some(finish_message(frame.opcode, frame.payload)?))
                } else {
                    self.opcode = Some(frame.opcode);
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
}

struct TcpStreamIo {
    stream: TcpStream,
}

impl WebSocketStream for TcpStreamIo {
    fn read(&mut self, buffer: &mut [u8]) -> Result<usize, WebSocketError> {
        self.stream
            .read(buffer)
            .map_err(|error| WebSocketError::Transport(error.to_string()))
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
}

impl WebSocket {
    /// Perform the client handshake over an already-connected stream.
    pub fn handshake(
        stream: Box<dyn WebSocketStream>,
        url: &str,
    ) -> Result<WebSocket, WebSocketError> {
        let key = generate_client_key();
        WebSocket::handshake_with_key(stream, url, &key)
    }

    /// The handshake with an explicit client key (deterministic for tests).
    pub fn handshake_with_key(
        mut stream: Box<dyn WebSocketStream>,
        url: &str,
        key: &str,
    ) -> Result<WebSocket, WebSocketError> {
        let request = handshake_request(url, key)?;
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
                let leftover = buffer[head_end..].to_vec();
                return Ok(WebSocket {
                    stream,
                    buffer: leftover,
                    assembler: MessageAssembler::new(),
                    state: WebSocketState::Open,
                    close_code: None,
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

    pub fn close_code(&self) -> Option<u16> {
        self.close_code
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
        let frame = Frame {
            fin: true,
            opcode,
            payload,
        };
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
                match frame.opcode {
                    OpCode::Close => {
                        self.close_code = parse_close_code(&frame.payload);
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
    WebSocket::handshake(Box::new(TcpStreamIo { stream }), url)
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
}

/// Connect to a `wss://` URL over TLS (`native-tls`) and perform the handshake.
#[cfg(feature = "native-tls")]
pub fn connect_tls(url: &str) -> Result<WebSocket, WebSocketError> {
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
    WebSocket::handshake(Box::new(TlsStreamIo { stream }), url)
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
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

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
    fn frames_roundtrip_masked_unmasked_and_extended_lengths() {
        let small = Frame {
            fin: true,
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
            fin: true,
            opcode: OpCode::Binary,
            payload: vec![7u8; 200],
        };
        let wire = medium.encode(None);
        assert_eq!(wire[1], 126);
        let (decoded, _) = decode_frame(&wire).unwrap().unwrap();
        assert_eq!(decoded, medium);

        let large = Frame {
            fin: true,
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
                    fin: false,
                    opcode: OpCode::Text,
                    payload: b"hel".to_vec(),
                })
                .unwrap(),
            None
        );
        let finished = assembler
            .push(Frame {
                fin: true,
                opcode: OpCode::Continuation,
                payload: b"lo".to_vec(),
            })
            .unwrap();
        assert_eq!(finished, Some(WebSocketMessage::Text("hello".to_string())));
        assert!(assembler
            .push(Frame {
                fin: true,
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
            fin: true,
            opcode: OpCode::Text,
            payload: b"welcome".to_vec(),
        };
        stream.feed(&server_text.encode(None));
        // A ping first must be answered with a pong automatically.
        stream.feed(
            &Frame {
                fin: true,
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
                fin: true,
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
                        fin: true,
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
}
