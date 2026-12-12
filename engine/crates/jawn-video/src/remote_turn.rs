//! A small TURN client (RFC 5766/8656) for the agent's relay fallback.
//!
//! `str0m` is sans-I/O and does not allocate TURN: it can consume a
//! [`Candidate::relayed`](str0m::Candidate::relayed), but the allocation,
//! permissions, channel binding, refresh and the Send/Data/ChannelData framing
//! are the caller's job. This module is that caller.
//!
//! The public surface is deliberately a codec plus one blocking-on-the-socket
//! client: [`allocate`] performs the long-term-credential handshake, [`TurnClient`]
//! creates permissions and channels, wraps outgoing datagrams, and unwraps
//! incoming ones. The client-server transport follows the URL: plain `turn:` is
//! UDP or, with `?transport=tcp`, TCP; `turns:` is TLS over TCP. The relay still
//! speaks UDP to peers in every case (REQUESTED-TRANSPORT stays 17); only the
//! path to the TURN server changes. Over a stream, STUN messages are framed by
//! their header length and ChannelData by its explicit length (RFC 8656 §3.1,
//! §12.5).
//!
//! Credentials, the realm, the nonce and the derived key are never logged and
//! never appear in an error message.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use sha1::{Digest, Sha1};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpStream, UdpSocket};

/// The STUN magic cookie every TURN message carries.
pub const MAGIC_COOKIE: u32 = 0x2112_A442;
/// The relay's peer-facing transport. The client-server path may be UDP, TCP or
/// TLS; the allocation itself is always a UDP relay (RFC 8656 §7.1).
const REQUESTED_TRANSPORT_UDP: u8 = 17;
/// How long one request waits for its response before it is retransmitted once.
const EXCHANGE_TIMEOUT: Duration = Duration::from_secs(2);
/// How many datagrams not matching the awaited transaction are retained.
const MAX_PENDING: usize = 256;
/// Permissions last 300 s by default, so refresh no less often than this.
const PERMISSION_REFRESH: Duration = Duration::from_secs(240);

// Methods (RFC 5766 §3).
pub const METHOD_ALLOCATE: u16 = 0x003;
pub const METHOD_REFRESH: u16 = 0x004;
pub const METHOD_SEND: u16 = 0x006;
pub const METHOD_DATA: u16 = 0x007;
pub const METHOD_CREATE_PERMISSION: u16 = 0x008;
pub const METHOD_CHANNEL_BIND: u16 = 0x009;

// Classes.
pub const CLASS_REQUEST: u16 = 0x0;
pub const CLASS_INDICATION: u16 = 0x1;
pub const CLASS_SUCCESS: u16 = 0x2;
pub const CLASS_ERROR: u16 = 0x3;

// Attributes used here.
pub const ATTR_USERNAME: u16 = 0x0006;
pub const ATTR_MESSAGE_INTEGRITY: u16 = 0x0008;
pub const ATTR_ERROR_CODE: u16 = 0x0009;
pub const ATTR_CHANNEL_NUMBER: u16 = 0x000C;
pub const ATTR_LIFETIME: u16 = 0x000D;
pub const ATTR_XOR_PEER_ADDRESS: u16 = 0x0012;
pub const ATTR_DATA: u16 = 0x0013;
pub const ATTR_REALM: u16 = 0x0014;
pub const ATTR_NONCE: u16 = 0x0015;
pub const ATTR_XOR_RELAYED_ADDRESS: u16 = 0x0016;
pub const ATTR_REQUESTED_TRANSPORT: u16 = 0x0019;

/// How the client reaches the TURN server. The relay to peers is UDP in each
/// case; this is only the client-server path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnTransport {
    Udp,
    Tcp,
    /// TLS over TCP (`turns:`).
    Tls,
}

impl TurnTransport {
    /// Preference order: a plain UDP relay is cheapest and already validated,
    /// TCP is the next fallback, TLS the last (handshake cost, trust setup).
    pub fn rank(self) -> u8 {
        match self {
            TurnTransport::Udp => 0,
            TurnTransport::Tcp => 1,
            TurnTransport::Tls => 2,
        }
    }
}

impl fmt::Display for TurnTransport {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            TurnTransport::Udp => "udp",
            TurnTransport::Tcp => "tcp",
            TurnTransport::Tls => "tls",
        })
    }
}

/// A parsed `turn:`/`turns:` URL. The host is kept for TLS SNI and certificate
/// verification, which need the name rather than the resolved address.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TurnUrl {
    pub transport: TurnTransport,
    pub host: String,
    pub port: u16,
}

impl TurnUrl {
    /// Parse `turn:tcp`, `turn:udp`, `turns:` and their default ports. `None`
    /// means the URL is not a usable TURN URL (a `stun:`/`host` URL, an
    /// unsupported transport, or a missing host).
    pub fn parse(url: &str) -> Option<TurnUrl> {
        let (tls, rest) = if let Some(rest) = url.strip_prefix("turns:") {
            (true, rest)
        } else if let Some(rest) = url.strip_prefix("turn:") {
            (false, rest)
        } else {
            return None;
        };
        let rest = rest.trim_start_matches("//");
        let (authority, query) = rest.split_once('?').unwrap_or((rest, ""));
        let (host, port) = split_authority(authority);
        if host.is_empty() {
            return None;
        }

        // The scheme picks the default; `?transport=` may only select a
        // transport the scheme allows. `turns:` is TLS over TCP by definition
        // (DTLS is out of scope), so `transport=udp` is not usable.
        let mut transport = if tls {
            TurnTransport::Tls
        } else {
            TurnTransport::Udp
        };
        for part in query.split('&').filter(|part| !part.is_empty()) {
            let (key, value) = part.split_once('=').unwrap_or((part, ""));
            if !key.eq_ignore_ascii_case("transport") {
                continue;
            }
            let value = value.trim().to_ascii_lowercase();
            transport = match (tls, value.as_str()) {
                (true, "tcp") => TurnTransport::Tls,
                (false, "udp") => TurnTransport::Udp,
                (false, "tcp") => TurnTransport::Tcp,
                _ => return None,
            };
        }

        let port = port.unwrap_or(if tls { 5349 } else { 3478 });
        Some(TurnUrl {
            transport,
            host,
            port,
        })
    }
}

/// Split a URL authority into host and optional port, with IPv6 literals in
/// brackets. An unbracketed value with several colons is taken as a bare IPv6
/// address with no port.
fn split_authority(value: &str) -> (String, Option<u16>) {
    if let Some(rest) = value.strip_prefix('[') {
        if let Some((host, tail)) = rest.split_once(']') {
            let port = tail.strip_prefix(':').and_then(|port| port.parse().ok());
            return (host.to_string(), port);
        }
        return (value.trim_matches(['[', ']']).to_string(), None);
    }
    if value.matches(':').count() > 1 {
        return (value.to_string(), None);
    }
    match value.rsplit_once(':') {
        Some((host, port)) => match port.parse() {
            Ok(port) => (host.to_string(), Some(port)),
            Err(_) => (value.to_string(), None),
        },
        None => (value.to_string(), None),
    }
}

/// One TURN server plus the long-term credentials the room handed out.
#[derive(Clone)]
pub struct TurnConfig {
    pub server: SocketAddr,
    pub username: String,
    pub credential: String,
    /// Client-server transport, from the URL.
    pub transport: TurnTransport,
    /// TLS name to verify (SNI): the URL host. Falls back to the server IP.
    pub server_name: Option<String>,
    /// Accept any certificate. Test/dev only; off by default.
    pub insecure: bool,
    /// Extra PEM trust anchors, e.g. a private switch CA. Empty uses the
    /// platform store.
    pub tls_roots: Vec<Vec<u8>>,
    /// SHA-256 of the TURN server's leaf certificate DER (§10.1 pinning).
    /// `None` keeps the platform-chain (and `tls_roots`) check only.
    pub tls_pin: Option<[u8; 32]>,
}

impl TurnConfig {
    /// A plain UDP config for `server`.
    pub fn new(
        server: SocketAddr,
        username: impl Into<String>,
        credential: impl Into<String>,
    ) -> Self {
        TurnConfig {
            server,
            username: username.into(),
            credential: credential.into(),
            transport: TurnTransport::Udp,
            server_name: None,
            insecure: false,
            tls_roots: Vec::new(),
            tls_pin: None,
        }
    }

    fn tls_name(&self) -> String {
        self.server_name
            .clone()
            .unwrap_or_else(|| self.server.ip().to_string())
    }
}

impl fmt::Debug for TurnConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // Never print the credentials or the certificate pin.
        f.debug_struct("TurnConfig")
            .field("server", &self.server)
            .field("transport", &self.transport)
            .finish_non_exhaustive()
    }
}

/// A failure to use the relay. The display never carries a credential.
#[derive(Debug)]
pub enum TurnError {
    Io(String),
    Protocol(String),
    Rejected(u16),
    Timeout,
}

impl fmt::Display for TurnError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TurnError::Io(message) => write!(f, "I/O: {message}"),
            TurnError::Protocol(message) => write!(f, "protocol: {message}"),
            TurnError::Rejected(code) => write!(f, "server rejected the request ({code})"),
            TurnError::Timeout => write!(f, "server did not answer"),
        }
    }
}

impl std::error::Error for TurnError {}

// ------------------------------------------------------- TLS certificate pin

/// Parse a certificate pin: exactly 32 bytes written as 64 hex digits. `:`,
/// `-`, spaces and tabs are accepted as separators so a fingerprint copied
/// from `openssl` or a certificate viewer is usable unchanged.
///
/// The error names the shape, not the value; the caller names the flag.
pub fn parse_pin_hex(value: &str) -> Result<[u8; 32], String> {
    let mut digits = String::with_capacity(64);
    for ch in value.chars() {
        match ch {
            ':' | '-' | ' ' | '\t' => continue,
            c if c.is_ascii_hexdigit() => digits.push(c),
            other => return Err(format!("not a hex digit: {other:?}")),
        }
    }
    if digits.len() != 64 {
        return Err(format!(
            "needs 32 bytes (64 hex digits), got {}",
            digits.len()
        ));
    }
    let mut pin = [0u8; 32];
    for (index, byte) in pin.iter_mut().enumerate() {
        let pair = &digits[index * 2..index * 2 + 2];
        *byte = u8::from_str_radix(pair, 16).map_err(|_| format!("bad hex pair {pair:?}"))?;
    }
    Ok(pin)
}

/// The SHA-256 of a leaf certificate's DER encoding — the value `--turn-pin`
/// compares against.
pub fn cert_pin(der: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(der);
    let mut pin = [0u8; 32];
    pin.copy_from_slice(&digest);
    pin
}

/// Compare the server's leaf certificate with `expected`.
///
/// A mismatch names the problem and nothing else: the pin is a certificate
/// hash but there is no reason to echo it, and the credential is never here.
pub fn check_pin(expected: &[u8; 32], der: &[u8]) -> Result<(), TurnError> {
    if cert_pin(der) == *expected {
        Ok(())
    } else {
        Err(TurnError::Protocol(
            "TURN TLS certificate pin mismatch".to_string(),
        ))
    }
}

/// A parsed STUN/TURN message.
#[derive(Debug, Clone)]
pub struct Message {
    pub method: u16,
    pub class: u16,
    pub transaction: [u8; 12],
    pub attrs: Vec<(u16, Vec<u8>)>,
}

impl Message {
    /// Encode the header and attributes. When `integrity_key` is given, a
    /// MESSAGE-INTEGRITY attribute is appended and the length field includes it,
    /// as RFC 5389 §15.4 requires.
    pub fn encode(&self, integrity_key: Option<&[u8]>) -> Vec<u8> {
        let mut body = Vec::new();
        for (kind, value) in &self.attrs {
            write_attr(&mut body, *kind, value);
        }
        let total = body.len() + if integrity_key.is_some() { 24 } else { 0 };
        let mut out = Vec::with_capacity(20 + total);
        out.extend_from_slice(&message_type(self.method, self.class).to_be_bytes());
        out.extend_from_slice(&(total as u16).to_be_bytes());
        out.extend_from_slice(&MAGIC_COOKIE.to_be_bytes());
        out.extend_from_slice(&self.transaction);
        out.extend_from_slice(&body);
        if let Some(key) = integrity_key {
            let mac = hmac_sha1(key, &out);
            write_attr(&mut out, ATTR_MESSAGE_INTEGRITY, &mac);
        }
        out
    }

    /// Parse a STUN message; anything that is not a well-formed message with
    /// the magic cookie is rejected.
    pub fn parse(bytes: &[u8]) -> Result<Message, TurnError> {
        if bytes.len() < 20 {
            return Err(TurnError::Protocol("message shorter than a header".into()));
        }
        if u32::from_be_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) != MAGIC_COOKIE {
            return Err(TurnError::Protocol("wrong magic cookie".into()));
        }
        let kind = u16::from_be_bytes([bytes[0], bytes[1]]);
        let method = (kind & 0x000F) | ((kind & 0x00E0) >> 1) | ((kind & 0x3E00) >> 2);
        let class = ((kind & 0x0010) >> 4) | ((kind & 0x0100) >> 7);
        let length = u16::from_be_bytes([bytes[2], bytes[3]]) as usize;
        if bytes.len() < 20 + length {
            return Err(TurnError::Protocol("truncated attributes".into()));
        }
        let mut transaction = [0u8; 12];
        transaction.copy_from_slice(&bytes[8..20]);
        let mut attrs = Vec::new();
        let mut offset = 20;
        let end = 20 + length;
        while offset + 4 <= end {
            let kind = u16::from_be_bytes([bytes[offset], bytes[offset + 1]]);
            let len = u16::from_be_bytes([bytes[offset + 2], bytes[offset + 3]]) as usize;
            let start = offset + 4;
            if start + len > end {
                return Err(TurnError::Protocol("attribute overruns message".into()));
            }
            attrs.push((kind, bytes[start..start + len].to_vec()));
            // Attributes are padded to a 4-byte boundary.
            offset = start + ((len + 3) & !3);
        }
        Ok(Message {
            method,
            class,
            transaction,
            attrs,
        })
    }

    pub fn attr(&self, kind: u16) -> Option<&[u8]> {
        self.attrs
            .iter()
            .find(|(name, _)| *name == kind)
            .map(|(_, value)| value.as_slice())
    }

    pub fn attr_str(&self, kind: u16) -> Option<String> {
        String::from_utf8(self.attr(kind)?.to_vec()).ok()
    }

    pub fn attr_u32(&self, kind: u16) -> Option<u32> {
        let value = self.attr(kind)?;
        if value.len() < 4 {
            return None;
        }
        Some(u32::from_be_bytes([value[0], value[1], value[2], value[3]]))
    }

    /// The class and number of an ERROR-CODE attribute as one number, e.g. 401.
    pub fn error_code(&self) -> Option<u16> {
        let value = self.attr(ATTR_ERROR_CODE)?;
        if value.len() < 4 {
            return None;
        }
        // Class is the hundreds digit; the number is the last two.
        Some(((value[2] & 0x07) as u16) * 100 + value[3] as u16)
    }

    pub fn xor_address(&self, kind: u16) -> Option<SocketAddr> {
        decode_xor_address(self.attr(kind)?, &self.transaction)
    }
}

/// An attribute whose value is not known until the transaction id is chosen
/// (XOR addresses depend on it).
#[derive(Clone)]
enum Attr {
    Raw(u16, Vec<u8>),
    XorPeer(SocketAddr),
}

/// Build the wire type from a method and class (RFC 5389 §6).
pub fn message_type(method: u16, class: u16) -> u16 {
    (method & 0x000F)
        | ((method & 0x0070) << 1)
        | ((method & 0x0F80) << 2)
        | ((class & 0x0001) << 4)
        | ((class & 0x0002) << 7)
}

fn write_attr(out: &mut Vec<u8>, kind: u16, value: &[u8]) {
    out.extend_from_slice(&kind.to_be_bytes());
    out.extend_from_slice(&(value.len() as u16).to_be_bytes());
    out.extend_from_slice(value);
    while out.len() % 4 != 0 {
        out.push(0);
    }
}

/// Encode an XOR-PEER/XOR-RELAYED/XOR-MAPPED-ADDRESS value (RFC 5389 §15.2).
pub fn encode_xor_address(addr: SocketAddr, transaction: &[u8; 12]) -> Vec<u8> {
    let mut out = Vec::with_capacity(20);
    out.push(0);
    let port = addr.port() ^ ((MAGIC_COOKIE >> 16) as u16);
    match addr.ip() {
        IpAddr::V4(ip) => {
            out.push(0x01);
            out.extend_from_slice(&port.to_be_bytes());
            let cookie = MAGIC_COOKIE.to_be_bytes();
            for (index, octet) in ip.octets().iter().enumerate() {
                out.push(octet ^ cookie[index]);
            }
        }
        IpAddr::V6(ip) => {
            out.push(0x02);
            out.extend_from_slice(&port.to_be_bytes());
            let mut mask = [0u8; 16];
            mask[..4].copy_from_slice(&MAGIC_COOKIE.to_be_bytes());
            mask[4..].copy_from_slice(transaction);
            for (index, octet) in ip.octets().iter().enumerate() {
                out.push(octet ^ mask[index]);
            }
        }
    }
    out
}

/// Decode an XOR address value.
pub fn decode_xor_address(value: &[u8], transaction: &[u8; 12]) -> Option<SocketAddr> {
    if value.len() < 4 {
        return None;
    }
    let family = value[1];
    let port = u16::from_be_bytes([value[2], value[3]]) ^ ((MAGIC_COOKIE >> 16) as u16);
    match family {
        0x01 if value.len() >= 8 => {
            let cookie = MAGIC_COOKIE.to_be_bytes();
            let mut octets = [0u8; 4];
            for (index, octet) in octets.iter_mut().enumerate() {
                *octet = value[4 + index] ^ cookie[index];
            }
            Some(SocketAddr::new(IpAddr::V4(Ipv4Addr::from(octets)), port))
        }
        0x02 if value.len() >= 20 => {
            let mut mask = [0u8; 16];
            mask[..4].copy_from_slice(&MAGIC_COOKIE.to_be_bytes());
            mask[4..].copy_from_slice(transaction);
            let mut octets = [0u8; 16];
            for (index, octet) in octets.iter_mut().enumerate() {
                *octet = value[4 + index] ^ mask[index];
            }
            Some(SocketAddr::new(IpAddr::V6(Ipv6Addr::from(octets)), port))
        }
        _ => None,
    }
}

/// The long-term credential key: `MD5(username ":" realm ":" credential)`
/// (RFC 5389 §15.4). SASLprep is not applied; room credentials are ASCII.
pub fn long_term_key(username: &str, realm: &str, credential: &str) -> [u8; 16] {
    let mut input = Vec::new();
    input.extend_from_slice(username.as_bytes());
    input.push(b':');
    input.extend_from_slice(realm.as_bytes());
    input.push(b':');
    input.extend_from_slice(credential.as_bytes());
    md5(&input)
}

/// Validate a received request's MESSAGE-INTEGRITY against long-term
/// credentials. Used by tests and by a future server side.
pub fn verify_integrity(datagram: &[u8], username: &str, realm: &str, credential: &str) -> bool {
    let Some(offset) = integrity_offset(datagram) else {
        return false;
    };
    if datagram.len() < offset + 24 {
        return false;
    }
    let key = long_term_key(username, realm, credential);
    let mac = hmac_sha1(&key, &datagram[..offset]);
    mac[..] == datagram[offset + 4..offset + 24]
}

/// Offset of the MESSAGE-INTEGRITY attribute inside a well-formed message.
fn integrity_offset(datagram: &[u8]) -> Option<usize> {
    if datagram.len() < 20 {
        return None;
    }
    let length = u16::from_be_bytes([datagram[2], datagram[3]]) as usize;
    let end = (20 + length).min(datagram.len());
    let mut offset = 20;
    while offset + 4 <= end {
        let kind = u16::from_be_bytes([datagram[offset], datagram[offset + 1]]);
        let len = u16::from_be_bytes([datagram[offset + 2], datagram[offset + 3]]) as usize;
        if kind == ATTR_MESSAGE_INTEGRITY {
            return Some(offset);
        }
        offset += 4 + ((len + 3) & !3);
    }
    None
}

fn requested_transport() -> Attr {
    Attr::Raw(
        ATTR_REQUESTED_TRANSPORT,
        vec![REQUESTED_TRANSPORT_UDP, 0, 0, 0],
    )
}

fn lifetime_attr(seconds: u32) -> Attr {
    Attr::Raw(ATTR_LIFETIME, seconds.to_be_bytes().to_vec())
}

fn channel_number_attr(channel: u16) -> Attr {
    let mut value = Vec::with_capacity(4);
    value.extend_from_slice(&channel.to_be_bytes());
    value.extend_from_slice(&[0, 0]);
    Attr::Raw(ATTR_CHANNEL_NUMBER, value)
}

fn build_attrs(attrs: Vec<Attr>, transaction: &[u8; 12]) -> Vec<(u16, Vec<u8>)> {
    attrs
        .into_iter()
        .map(|attr| match attr {
            Attr::Raw(kind, value) => (kind, value),
            Attr::XorPeer(addr) => (ATTR_XOR_PEER_ADDRESS, encode_xor_address(addr, transaction)),
        })
        .collect()
}

/// Frame a payload as a ChannelData message (padded to 4 bytes; the length
/// field is not padded).
pub fn encode_channel_data(channel: u16, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + payload.len() + 3);
    out.extend_from_slice(&channel.to_be_bytes());
    out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    out.extend_from_slice(payload);
    while out.len() % 4 != 0 {
        out.push(0);
    }
    out
}

/// Parse a ChannelData message into its channel and payload.
pub fn decode_channel_data(bytes: &[u8]) -> Option<(u16, &[u8])> {
    if bytes.len() < 4 {
        return None;
    }
    let channel = u16::from_be_bytes([bytes[0], bytes[1]]);
    if !(0x4000..=0x7FFF).contains(&channel) {
        return None;
    }
    let length = u16::from_be_bytes([bytes[2], bytes[3]]) as usize;
    if bytes.len() < 4 + length {
        return None;
    }
    Some((channel, &bytes[4..4 + length]))
}

/// The length of one frame on a TURN stream (TCP or TLS), given at least its
/// first four bytes. A STUN message is `20 + header length`; ChannelData over a
/// stream always carries its length and is padded to a multiple of four
/// (RFC 8656 §12.5). The two are told apart by the first two bits: a STUN
/// message type begins `00`, a channel number begins `01`.
pub fn frame_length(head: &[u8]) -> Option<usize> {
    if head.len() < 4 {
        return None;
    }
    let first = u16::from_be_bytes([head[0], head[1]]);
    let length = u16::from_be_bytes([head[2], head[3]]) as usize;
    if (0x4000..=0x7FFF).contains(&first) {
        Some(4 + ((length + 3) & !3))
    } else if first & 0xC000 == 0 {
        Some(20 + length)
    } else {
        None
    }
}

static TRANSACTION_COUNTER: AtomicU64 = AtomicU64::new(1);

fn new_transaction() -> [u8; 12] {
    let count = TRANSACTION_COUNTER.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.subsec_nanos() as u64)
        .unwrap_or(0);
    let low = splitmix64(count ^ nanos);
    let high = splitmix64(low ^ count.rotate_left(17));
    let mut transaction = [0u8; 12];
    transaction[..8].copy_from_slice(&low.to_be_bytes());
    transaction[8..].copy_from_slice(&high.to_be_bytes()[..4]);
    transaction
}

fn splitmix64(mut value: u64) -> u64 {
    value = value.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let mut z = value;
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

/// A readable and writable TURN connection: a plain TCP socket or a TLS stream.
/// Both are used one operation at a time, so no split is needed.
trait ByteStream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> ByteStream for T {}

/// A stream connection and the bytes of a frame not yet consumed. Partial
/// frames survive an interrupted read, so a cancelled `recv_message` (the run
/// loop selects on it) loses nothing.
struct StreamConnection {
    stream: Box<dyn ByteStream>,
    pending: Vec<u8>,
}

impl StreamConnection {
    fn new<S>(stream: S) -> Self
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        StreamConnection {
            stream: Box::new(stream),
            pending: Vec::new(),
        }
    }

    /// Read one complete frame into `out`.
    async fn next_frame(&mut self, out: &mut Vec<u8>) -> Result<(), TurnError> {
        let mut chunk = [0u8; 4096];
        loop {
            if self.pending.len() >= 4 {
                let length = frame_length(&self.pending)
                    .ok_or_else(|| TurnError::Protocol("not a STUN or ChannelData frame".into()))?;
                if self.pending.len() >= length {
                    out.clear();
                    out.extend_from_slice(&self.pending[..length]);
                    self.pending.drain(..length);
                    return Ok(());
                }
            }
            let read = self
                .stream
                .read(&mut chunk)
                .await
                .map_err(|error| TurnError::Io(format!("receive from the relay: {error}")))?;
            if read == 0 {
                return Err(TurnError::Io("the relay closed the connection".into()));
            }
            self.pending.extend_from_slice(&chunk[..read]);
            // A frame can be at most 20 + 65535 or 4 + 65535 padded bytes; a
            // longer buffer means the peer is not speaking TURN.
            if self.pending.len() > 70_000 {
                return Err(TurnError::Protocol("stream frame too large".into()));
            }
        }
    }

    async fn write_frame(&mut self, frame: &[u8]) -> Result<(), TurnError> {
        self.stream
            .write_all(frame)
            .await
            .map_err(|error| TurnError::Io(format!("send to the relay: {error}")))?;
        self.stream
            .flush()
            .await
            .map_err(|error| TurnError::Io(format!("flush to the relay: {error}")))
    }
}

/// The client-server transport: a datagram socket, or one framed stream.
enum Connection {
    Udp(UdpSocket),
    Stream(StreamConnection),
}

impl Connection {
    fn is_stream(&self) -> bool {
        matches!(self, Connection::Stream(_))
    }
}

/// Open the client-server connection for `config`.
async fn establish(
    config: &TurnConfig,
    bind: SocketAddr,
) -> Result<(Connection, SocketAddr), TurnError> {
    match config.transport {
        TurnTransport::Udp => {
            let socket = UdpSocket::bind(bind)
                .await
                .map_err(|error| TurnError::Io(format!("bind {bind}: {error}")))?;
            let local = socket
                .local_addr()
                .map_err(|error| TurnError::Io(format!("local address: {error}")))?;
            Ok((Connection::Udp(socket), local))
        }
        TurnTransport::Tcp | TurnTransport::Tls => {
            let tcp = TcpStream::connect(config.server).await.map_err(|error| {
                TurnError::Io(format!(
                    "connect {} over {}: {error}",
                    config.server, config.transport
                ))
            })?;
            // TURN control exchanges are request/response; do not let Nagle
            // delay a small allocation or bind.
            let _ = tcp.set_nodelay(true);
            let local = tcp
                .local_addr()
                .map_err(|error| TurnError::Io(format!("local address: {error}")))?;
            if config.transport == TurnTransport::Tls {
                let connector = tls_connector(config)?;
                let stream = connector
                    .connect(&config.tls_name(), tcp)
                    .await
                    .map_err(|error| {
                        // The native TLS error names the certificate problem, never
                        // the TURN credential.
                        TurnError::Io(format!("TLS handshake with {}: {error}", config.server))
                    })?;
                // §10.1 pinning: the chain already verified (unless insecure),
                // and an explicit pin is checked against the leaf DER too.
                if let Some(pin) = config.tls_pin.as_ref() {
                    let certificate = stream
                        .get_ref()
                        .peer_certificate()
                        .map_err(|error| {
                            TurnError::Protocol(format!("TURN TLS peer certificate: {error}"))
                        })?
                        .ok_or_else(|| {
                            TurnError::Protocol("TURN TLS peer sent no certificate".to_string())
                        })?;
                    let der = certificate.to_der().map_err(|error| {
                        TurnError::Protocol(format!("TURN TLS certificate DER: {error}"))
                    })?;
                    check_pin(pin, &der)?;
                }
                Ok((Connection::Stream(StreamConnection::new(stream)), local))
            } else {
                Ok((Connection::Stream(StreamConnection::new(tcp)), local))
            }
        }
    }
}

/// Build the TLS connector: the platform roots (and any configured PEM
/// anchors), with hostname and chain verification unless `insecure` is set.
fn tls_connector(config: &TurnConfig) -> Result<tokio_native_tls::TlsConnector, TurnError> {
    let mut builder = native_tls::TlsConnector::builder();
    if config.insecure {
        builder.danger_accept_invalid_certs(true);
        builder.danger_accept_invalid_hostnames(true);
    }
    for pem in &config.tls_roots {
        let certificate = native_tls::Certificate::from_pem(pem)
            .map_err(|error| TurnError::Protocol(format!("TURN TLS trust anchor: {error}")))?;
        builder.add_root_certificate(certificate);
    }
    builder
        .build()
        .map(tokio_native_tls::TlsConnector::from)
        .map_err(|error| TurnError::Protocol(format!("TURN TLS setup: {error}")))
}

/// An allocated TURN relay and its client state.
pub struct TurnClient {
    connection: Connection,
    server: SocketAddr,
    transport: TurnTransport,
    username: String,
    credential: String,
    realm: String,
    nonce: String,
    relay_addr: SocketAddr,
    local: SocketAddr,
    channels: HashMap<u16, SocketAddr>,
    peer_channels: HashMap<SocketAddr, u16>,
    next_channel: u16,
    permissions: HashSet<SocketAddr>,
    lifetime: Duration,
    refresh_at: Instant,
    pending: Vec<Vec<u8>>,
}

impl TurnClient {
    /// Allocate a relay at `config.server`, binding the client socket to `bind`
    /// for UDP. A TCP/TLS connection chooses its own local endpoint, so `bind`
    /// is ignored there.
    pub async fn allocate(config: &TurnConfig, bind: SocketAddr) -> Result<TurnClient, TurnError> {
        let (connection, local) = establish(config, bind).await?;
        let mut client = TurnClient {
            connection,
            server: config.server,
            transport: config.transport,
            username: config.username.clone(),
            credential: config.credential.clone(),
            realm: String::new(),
            nonce: String::new(),
            relay_addr: SocketAddr::from(([0, 0, 0, 0], 0)),
            local,
            channels: HashMap::new(),
            peer_channels: HashMap::new(),
            next_channel: 0x4000,
            permissions: HashSet::new(),
            lifetime: Duration::from_secs(600),
            refresh_at: Instant::now() + Duration::from_secs(480),
            pending: Vec::new(),
        };

        // First request without credentials to learn the realm and nonce.
        let mut response = client
            .exchange(
                METHOD_ALLOCATE,
                vec![requested_transport()],
                EXCHANGE_TIMEOUT,
            )
            .await?;
        if response.class == CLASS_ERROR {
            let code = response.error_code().unwrap_or(0);
            if code != 401 {
                return Err(TurnError::Rejected(code));
            }
            client.realm = response
                .attr_str(ATTR_REALM)
                .ok_or_else(|| TurnError::Protocol("challenge without a realm".into()))?;
            client.nonce = response
                .attr_str(ATTR_NONCE)
                .ok_or_else(|| TurnError::Protocol("challenge without a nonce".into()))?;
            response = client
                .exchange_authenticated(
                    METHOD_ALLOCATE,
                    vec![requested_transport()],
                    EXCHANGE_TIMEOUT,
                )
                .await?;
        }
        if response.class != CLASS_SUCCESS {
            return Err(TurnError::Rejected(response.error_code().unwrap_or(0)));
        }
        let relay = response
            .xor_address(ATTR_XOR_RELAYED_ADDRESS)
            .ok_or_else(|| TurnError::Protocol("allocation without a relay address".into()))?;
        if relay.ip().is_unspecified() {
            return Err(TurnError::Protocol(
                "allocation has an unspecified address".into(),
            ));
        }
        client.relay_addr = relay;
        client.apply_lifetime(&response);
        Ok(client)
    }

    /// The local socket the client sends to the TURN server from.
    pub fn local_addr(&self) -> SocketAddr {
        self.local
    }

    /// The address peers send to (XOR-RELAYED-ADDRESS).
    pub fn relay_addr(&self) -> SocketAddr {
        self.relay_addr
    }

    /// The client-server transport this allocation uses.
    pub fn transport(&self) -> TurnTransport {
        self.transport
    }

    /// Install a permission and bind a channel for `peer`, once.
    pub async fn ensure_peer(&mut self, peer: SocketAddr) -> Result<(), TurnError> {
        if !self.permissions.contains(&peer) {
            let response = self
                .exchange_authenticated(
                    METHOD_CREATE_PERMISSION,
                    vec![Attr::XorPeer(peer)],
                    EXCHANGE_TIMEOUT,
                )
                .await?;
            if response.class != CLASS_SUCCESS {
                return Err(TurnError::Rejected(response.error_code().unwrap_or(0)));
            }
            self.permissions.insert(peer);
        }
        if !self.peer_channels.contains_key(&peer) {
            let channel = self.allocate_channel()?;
            let response = self
                .exchange_authenticated(
                    METHOD_CHANNEL_BIND,
                    vec![channel_number_attr(channel), Attr::XorPeer(peer)],
                    EXCHANGE_TIMEOUT,
                )
                .await?;
            if response.class != CLASS_SUCCESS {
                return Err(TurnError::Rejected(response.error_code().unwrap_or(0)));
            }
            self.channels.insert(channel, peer);
            self.peer_channels.insert(peer, channel);
        }
        Ok(())
    }

    /// Wrap `payload` for `peer`: ChannelData when a channel is bound, otherwise
    /// a Send indication (which still needs a permission, created above).
    pub async fn relay(&mut self, peer: SocketAddr, payload: &[u8]) -> Result<(), TurnError> {
        let datagram = match self.peer_channels.get(&peer).copied() {
            Some(channel) => encode_channel_data(channel, payload),
            None => {
                let transaction = new_transaction();
                let attrs = vec![
                    (
                        ATTR_XOR_PEER_ADDRESS,
                        encode_xor_address(peer, &transaction),
                    ),
                    (ATTR_DATA, payload.to_vec()),
                ];
                Message {
                    method: METHOD_SEND,
                    class: CLASS_INDICATION,
                    transaction,
                    attrs,
                }
                .encode(None)
            }
        };
        self.send_message(&datagram).await
    }

    /// Wait for one message from the TURN server: a whole datagram over UDP, or
    /// one complete STUN/ChannelData frame over TCP or TLS. The bytes are written
    /// into `out` so the caller can reuse its buffer across run-loop turns.
    pub async fn recv_message(&mut self, out: &mut Vec<u8>) -> Result<(), TurnError> {
        match &mut self.connection {
            Connection::Udp(socket) => {
                if out.len() < 2048 {
                    out.resize(2048, 0);
                }
                let (length, _) = socket
                    .recv_from(out.as_mut_slice())
                    .await
                    .map_err(|error| TurnError::Io(format!("receive from the relay: {error}")))?;
                out.truncate(length);
                Ok(())
            }
            Connection::Stream(stream) => stream.next_frame(out).await,
        }
    }

    async fn send_message(&mut self, datagram: &[u8]) -> Result<(), TurnError> {
        match &mut self.connection {
            Connection::Udp(socket) => socket
                .send_to(datagram, self.server)
                .await
                .map(|_| ())
                .map_err(|error| TurnError::Io(format!("send to the relay: {error}"))),
            Connection::Stream(stream) => stream.write_frame(datagram).await,
        }
    }

    /// Unwrap a datagram from the TURN server when it carries peer traffic.
    ///
    /// Returns `None` for control responses, which [`TurnClient::handle_control`]
    /// consumes instead.
    pub fn parse_incoming(&self, datagram: &[u8]) -> Option<(SocketAddr, Vec<u8>)> {
        if let Some((channel, payload)) = decode_channel_data(datagram) {
            let peer = self.channels.get(&channel).copied()?;
            return Some((peer, payload.to_vec()));
        }
        let message = Message::parse(datagram).ok()?;
        if message.method == METHOD_DATA && message.class == CLASS_INDICATION {
            let peer = message.xor_address(ATTR_XOR_PEER_ADDRESS)?;
            let data = message.attr(ATTR_DATA)?.to_vec();
            return Some((peer, data));
        }
        None
    }

    /// Apply a control response received on the run loop (nonce rotation and a
    /// lifetime refresh).
    pub fn handle_control(&mut self, datagram: &[u8]) {
        let Ok(message) = Message::parse(datagram) else {
            return;
        };
        if message.class != CLASS_SUCCESS && message.class != CLASS_ERROR {
            return;
        }
        if let Some(nonce) = message.attr_str(ATTR_NONCE) {
            self.nonce = nonce;
        }
        if message.class == CLASS_SUCCESS {
            self.apply_lifetime(&message);
        }
    }

    /// Whether the allocation is due for a Refresh.
    pub fn needs_refresh(&self, now: Instant) -> bool {
        now >= self.refresh_at
    }

    /// Refresh the allocation, re-create the permissions (they expire sooner
    /// than an allocation) and re-bind the channels (they expire with the
    /// allocation).
    pub async fn refresh(&mut self) -> Result<(), TurnError> {
        let response = self
            .exchange_authenticated(
                METHOD_REFRESH,
                vec![lifetime_attr(self.lifetime.as_secs() as u32)],
                EXCHANGE_TIMEOUT,
            )
            .await?;
        if response.class != CLASS_SUCCESS {
            return Err(TurnError::Rejected(response.error_code().unwrap_or(0)));
        }
        self.apply_lifetime(&response);
        for peer in self.permissions.clone() {
            let response = self
                .exchange_authenticated(
                    METHOD_CREATE_PERMISSION,
                    vec![Attr::XorPeer(peer)],
                    EXCHANGE_TIMEOUT,
                )
                .await?;
            // A failed re-creation is retried on the next refresh.
            if response.class != CLASS_SUCCESS {
                self.permissions.remove(&peer);
            }
        }
        for (channel, peer) in self.channels.clone() {
            let response = self
                .exchange_authenticated(
                    METHOD_CHANNEL_BIND,
                    vec![channel_number_attr(channel), Attr::XorPeer(peer)],
                    EXCHANGE_TIMEOUT,
                )
                .await?;
            // Drop a binding the server would not renew; sends then fall back to
            // a Send indication, which a permission is enough for.
            if response.class != CLASS_SUCCESS {
                self.channels.remove(&channel);
                self.peer_channels.remove(&peer);
            }
        }
        Ok(())
    }

    /// Datagrams buffered while a control exchange was in flight.
    pub fn take_pending(&mut self) -> Vec<Vec<u8>> {
        std::mem::take(&mut self.pending)
    }

    fn allocate_channel(&mut self) -> Result<u16, TurnError> {
        for _ in 0..0x4000 {
            let channel = self.next_channel;
            self.next_channel = if self.next_channel >= 0x7FFF {
                0x4000
            } else {
                self.next_channel + 1
            };
            if !self.channels.contains_key(&channel) {
                return Ok(channel);
            }
        }
        Err(TurnError::Protocol("no free TURN channel".into()))
    }

    fn apply_lifetime(&mut self, message: &Message) {
        if let Some(seconds) = message.attr_u32(ATTR_LIFETIME) {
            let seconds = seconds.max(30) as u64;
            self.lifetime = Duration::from_secs(seconds);
            // Refresh well before expiry so a dropped response can retry, and no
            // later than a permission's lifetime (300 s by default), because
            // `refresh` also re-creates the permissions.
            let interval = std::cmp::min(
                Duration::from_secs(seconds).mul_f32(0.8),
                PERMISSION_REFRESH,
            );
            self.refresh_at = Instant::now() + interval;
        }
    }

    async fn exchange(
        &mut self,
        method: u16,
        attrs: Vec<Attr>,
        timeout: Duration,
    ) -> Result<Message, TurnError> {
        self.exchange_with_key(method, attrs, None, timeout).await
    }

    async fn exchange_authenticated(
        &mut self,
        method: u16,
        attrs: Vec<Attr>,
        timeout: Duration,
    ) -> Result<Message, TurnError> {
        let first = self.send_authenticated(method, &attrs, timeout).await?;
        // 438 means the nonce rotated; retry once with the fresh nonce.
        if first.class == CLASS_ERROR && first.error_code() == Some(438) {
            return self.send_authenticated(method, &attrs, timeout).await;
        }
        Ok(first)
    }

    async fn send_authenticated(
        &mut self,
        method: u16,
        attrs: &[Attr],
        timeout: Duration,
    ) -> Result<Message, TurnError> {
        let mut all = Vec::with_capacity(attrs.len() + 3);
        all.push(Attr::Raw(ATTR_USERNAME, self.username.as_bytes().to_vec()));
        all.push(Attr::Raw(ATTR_REALM, self.realm.as_bytes().to_vec()));
        all.push(Attr::Raw(ATTR_NONCE, self.nonce.as_bytes().to_vec()));
        all.extend(attrs.iter().cloned());
        let key = long_term_key(&self.username, &self.realm, &self.credential);
        self.exchange_with_key(method, all, Some(&key), timeout)
            .await
    }

    async fn exchange_with_key(
        &mut self,
        method: u16,
        attrs: Vec<Attr>,
        key: Option<&[u8]>,
        timeout: Duration,
    ) -> Result<Message, TurnError> {
        let transaction = new_transaction();
        let attrs = build_attrs(attrs, &transaction);
        let datagram = Message {
            method,
            class: CLASS_REQUEST,
            transaction,
            attrs,
        }
        .encode(key);
        // UDP may lose a request; a stream already retransmits at TCP/TLS, so
        // resending there would only duplicate the transaction.
        let attempts = if self.connection.is_stream() { 1 } else { 2 };
        for _ in 0..attempts {
            self.send_message(&datagram).await?;
            if let Some(response) = self.await_response(&transaction, timeout).await? {
                if let Some(nonce) = response.attr_str(ATTR_NONCE) {
                    self.nonce = nonce;
                }
                return Ok(response);
            }
        }
        Err(TurnError::Timeout)
    }

    async fn await_response(
        &mut self,
        transaction: &[u8; 12],
        timeout: Duration,
    ) -> Result<Option<Message>, TurnError> {
        let deadline = Instant::now() + timeout;
        let mut buffer = Vec::with_capacity(2048);
        loop {
            let now = Instant::now();
            if now >= deadline {
                return Ok(None);
            }
            let wait = deadline - now;
            match tokio::time::timeout(wait, self.recv_message(&mut buffer)).await {
                Err(_) => return Ok(None),
                Ok(Err(error)) => return Err(error),
                Ok(Ok(())) => {
                    if let Ok(message) = Message::parse(&buffer) {
                        if message.transaction == *transaction
                            && (message.class == CLASS_SUCCESS || message.class == CLASS_ERROR)
                        {
                            return Ok(Some(message));
                        }
                    }
                    // Peer traffic that arrived during the exchange is replayed
                    // into str0m by the caller's `take_pending`.
                    if self.pending.len() < MAX_PENDING {
                        self.pending.push(buffer.clone());
                    }
                }
            }
        }
    }
}

/// `MD5` (RFC 1321), used only for the long-term credential key. Implemented
/// here so the agent needs no extra hash crate beyond the `sha1` it already
/// builds.
fn md5(input: &[u8]) -> [u8; 16] {
    const SHIFTS: [u32; 64] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5,
        9, 14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10,
        15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    const K: [u32; 64] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613,
        0xfd469501, 0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193,
        0xa679438e, 0x49b40821, 0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d,
        0x02441453, 0xd8a1e681, 0xe7d3fbc8, 0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
        0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a, 0xfffa3942, 0x8771f681, 0x6d9d6122,
        0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70, 0x289b7ec6, 0xeaa127fa,
        0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665, 0xf4292244,
        0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb,
        0xeb86d391,
    ];

    let mut message = input.to_vec();
    let bit_len = (input.len() as u64).wrapping_mul(8);
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bit_len.to_le_bytes());

    let mut a0: u32 = 0x67452301;
    let mut b0: u32 = 0xefcdab89;
    let mut c0: u32 = 0x98badcfe;
    let mut d0: u32 = 0x10325476;

    for chunk in message.chunks_exact(64) {
        let mut words = [0u32; 16];
        for (index, word) in words.iter_mut().enumerate() {
            *word = u32::from_le_bytes([
                chunk[index * 4],
                chunk[index * 4 + 1],
                chunk[index * 4 + 2],
                chunk[index * 4 + 3],
            ]);
        }
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for index in 0..64 {
            let (function, word) = match index {
                0..=15 => ((b & c) | (!b & d), index),
                16..=31 => ((d & b) | (!d & c), (5 * index + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * index + 5) % 16),
                _ => (c ^ (b | !d), (7 * index) % 16),
            };
            let sum = a
                .wrapping_add(function)
                .wrapping_add(K[index])
                .wrapping_add(words[word]);
            let previous_d = d;
            d = c;
            c = b;
            b = b.wrapping_add(sum.rotate_left(SHIFTS[index]));
            a = previous_d;
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }

    let mut out = [0u8; 16];
    out[..4].copy_from_slice(&a0.to_le_bytes());
    out[4..8].copy_from_slice(&b0.to_le_bytes());
    out[8..12].copy_from_slice(&c0.to_le_bytes());
    out[12..].copy_from_slice(&d0.to_le_bytes());
    out
}

fn hmac_sha1(key: &[u8], data: &[u8]) -> [u8; 20] {
    const BLOCK: usize = 64;
    let mut padded = [0u8; BLOCK];
    if key.len() > BLOCK {
        let digest = Sha1::digest(key);
        padded[..20].copy_from_slice(digest.as_slice());
    } else {
        padded[..key.len()].copy_from_slice(key);
    }
    let mut inner_pad = [0x36u8; BLOCK];
    let mut outer_pad = [0x5cu8; BLOCK];
    for index in 0..BLOCK {
        inner_pad[index] ^= padded[index];
        outer_pad[index] ^= padded[index];
    }
    let mut inner = Sha1::new();
    inner.update(inner_pad);
    inner.update(data);
    let inner = inner.finalize();
    let mut outer = Sha1::new();
    outer.update(outer_pad);
    outer.update(inner.as_slice());
    let digest = outer.finalize();
    let mut mac = [0u8; 20];
    mac.copy_from_slice(digest.as_slice());
    mac
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn unhex(text: &str) -> Vec<u8> {
        text.split_whitespace()
            .map(|pair| u8::from_str_radix(pair, 16).expect("hex"))
            .collect()
    }

    #[test]
    fn md5_matches_rfc1321_vectors() {
        assert_eq!(hex(&md5(b"")), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(hex(&md5(b"abc")), "900150983cd24fb0d6963f7d28e17f72");
        assert_eq!(
            hex(&md5(b"The quick brown fox jumps over the lazy dog")),
            "9e107d9d372bb6826bd81d3542a419d6"
        );
        // Exactly 56 and 64 bytes exercise both padding boundaries.
        assert_eq!(hex(&md5(&[b'a'; 56])), "3b0c8ac703f828b04c6c197006d17218");
        assert_eq!(hex(&md5(&[b'a'; 64])), "014842d480b571495a4a0363793f7367");
    }

    #[test]
    fn message_types_match_rfc5766() {
        assert_eq!(message_type(METHOD_ALLOCATE, CLASS_REQUEST), 0x0003);
        assert_eq!(message_type(METHOD_ALLOCATE, CLASS_SUCCESS), 0x0103);
        assert_eq!(message_type(METHOD_ALLOCATE, CLASS_ERROR), 0x0113);
        assert_eq!(message_type(METHOD_REFRESH, CLASS_REQUEST), 0x0004);
        assert_eq!(message_type(METHOD_SEND, CLASS_INDICATION), 0x0016);
        assert_eq!(message_type(METHOD_DATA, CLASS_INDICATION), 0x0017);
        assert_eq!(
            message_type(METHOD_CREATE_PERMISSION, CLASS_REQUEST),
            0x0008
        );
        assert_eq!(message_type(METHOD_CHANNEL_BIND, CLASS_REQUEST), 0x0009);
    }

    #[test]
    fn long_term_integrity_matches_rfc5769() {
        // RFC 5769 §2.4.
        let username = "\u{30DE}\u{30C8}\u{30EA}\u{30C3}\u{30AF}\u{30B9}";
        let realm = "example.org";
        let credential = "TheMatrIX";
        let transaction = [
            0x78, 0xad, 0x34, 0x33, 0xc6, 0xad, 0x72, 0xc0, 0x29, 0xda, 0x41, 0x2e,
        ];
        let nonce = "f//499k954d6OL34oL9FSTvy64sA";
        let expected = unhex(
            "00 01 00 60 21 12 a4 42 78 ad 34 33 c6 ad 72 c0 29 da 41 2e \
             00 06 00 12 e3 83 9e e3 83 88 e3 83 aa e3 83 83 e3 82 af e3 82 b9 00 00 \
             00 15 00 1c 66 2f 2f 34 39 39 6b 39 35 34 64 36 4f 4c 33 34 6f 4c 39 46 \
             53 54 76 79 36 34 73 41 \
             00 14 00 0b 65 78 61 6d 70 6c 65 2e 6f 72 67 00 \
             00 08 00 14 f6 70 24 65 6d d6 4a 3e 02 b8 e0 71 2e 85 c9 a2 8c a8 96 66",
        );
        let key = long_term_key(username, realm, credential);
        let message = Message {
            // The vector is a Binding request (0x0001), not a TURN method.
            method: 0x0001,
            class: CLASS_REQUEST,
            transaction,
            attrs: vec![
                (ATTR_USERNAME, username.as_bytes().to_vec()),
                (ATTR_NONCE, nonce.as_bytes().to_vec()),
                (ATTR_REALM, realm.as_bytes().to_vec()),
            ],
        };
        assert_eq!(message.encode(Some(&key)), expected);
        assert!(verify_integrity(&expected, username, realm, credential));
        assert!(!verify_integrity(&expected, username, realm, "wrong"));
    }

    #[test]
    fn xor_addresses_match_rfc5769_and_round_trip() {
        // RFC 5769 §2.2: XOR-MAPPED-ADDRESS 00 01 a1 47 e1 12 a6 43.
        let transaction = [
            0xb7, 0xe7, 0xa7, 0x01, 0xbc, 0x34, 0xd6, 0x86, 0xfa, 0x87, 0xdf, 0xae,
        ];
        let value = unhex("00 01 a1 47 e1 12 a6 43");
        let address = decode_xor_address(&value, &transaction).expect("address");
        assert_eq!(address, "192.0.2.1:32853".parse().expect("address"));
        assert_eq!(encode_xor_address(address, &transaction), value);

        let v6: SocketAddr = "[2001:db8:1234:5678:11:2233:4455:6677]:32853"
            .parse()
            .expect("address");
        let encoded = encode_xor_address(v6, &transaction);
        assert_eq!(decode_xor_address(&encoded, &transaction), Some(v6));
        // The RFC's IPv6 port bytes and family are shared with the v4 vector.
        assert_eq!(&encoded[..4], &[0x00, 0x02, 0xa1, 0x47]);
    }

    #[test]
    fn channel_data_round_trips_and_pads() {
        let datagram = encode_channel_data(0x4001, b"hello");
        assert_eq!(datagram.len(), 12); // 4 header + 5 payload + 3 padding
        assert_eq!(&datagram[..4], &[0x40, 0x01, 0x00, 0x05]);
        let (channel, payload) = decode_channel_data(&datagram).expect("channel data");
        assert_eq!(channel, 0x4001);
        assert_eq!(payload, b"hello");
        assert!(decode_channel_data(&[0x00, 0x01, 0x00, 0x00]).is_none());
    }

    #[test]
    fn requested_transport_is_udp() {
        // The relay to peers stays UDP even when the client-server path is TCP
        // or TLS.
        let attrs = build_attrs(vec![requested_transport()], &[0u8; 12]);
        assert_eq!(attrs, vec![(ATTR_REQUESTED_TRANSPORT, vec![17, 0, 0, 0])]);
    }

    #[test]
    fn turn_urls_select_the_client_server_transport() {
        let udp = TurnUrl::parse("turn:relay.example:3478").expect("udp");
        assert_eq!(udp.transport, TurnTransport::Udp);
        assert_eq!(udp.host, "relay.example");
        assert_eq!(udp.port, 3478);

        assert_eq!(
            TurnUrl::parse("turn:relay.example?transport=tcp")
                .expect("tcp")
                .transport,
            TurnTransport::Tcp
        );
        assert_eq!(
            TurnUrl::parse("turn:relay.example:3478?transport=udp")
                .expect("udp")
                .transport,
            TurnTransport::Udp
        );

        let tls = TurnUrl::parse("turns:relay.example").expect("tls");
        assert_eq!(tls.transport, TurnTransport::Tls);
        assert_eq!(tls.port, 5349);
        assert_eq!(
            TurnUrl::parse("turns:relay.example:5349?transport=tcp")
                .expect("tls tcp")
                .transport,
            TurnTransport::Tls
        );

        // A bracketed IPv6 literal keeps its host and may omit the port.
        let v6 = TurnUrl::parse("turn:[2001:db8::1]:3479").expect("ipv6");
        assert_eq!(v6.host, "2001:db8::1");
        assert_eq!(v6.port, 3479);
        assert_eq!(
            TurnUrl::parse("turn:[2001:db8::1]")
                .expect("ipv6 default")
                .port,
            3478
        );

        // Not TURN, an unsupported transport, or DTLS (`turns:` + udp).
        assert!(TurnUrl::parse("stun:relay.example:3478").is_none());
        assert!(TurnUrl::parse("turn:relay.example?transport=tls").is_none());
        assert!(TurnUrl::parse("turns:relay.example?transport=udp").is_none());
        assert!(TurnUrl::parse("turn:").is_none());
        assert!(TurnUrl::parse("turn:?transport=tcp").is_none());
    }

    #[test]
    fn stream_frames_are_length_prefixed() {
        // A STUN message is framed by its header length.
        let request = Message {
            method: METHOD_ALLOCATE,
            class: CLASS_REQUEST,
            transaction: [0u8; 12],
            attrs: vec![(ATTR_USERNAME, b"user".to_vec())],
        }
        .encode(None);
        assert_eq!(request.len(), 28);
        assert_eq!(frame_length(&request[..4]), Some(28));
        assert_eq!(frame_length(&request), Some(28));

        // ChannelData over a stream carries its length and is padded to four.
        let channel = encode_channel_data(0x4001, b"hello");
        assert_eq!(channel.len(), 12);
        assert_eq!(frame_length(&channel[..4]), Some(12));
        let channel = encode_channel_data(0x4001, b"four");
        assert_eq!(channel.len(), 8);
        assert_eq!(frame_length(&channel[..4]), Some(8));

        assert_eq!(frame_length(&[0x00, 0x03]), None);
        assert_eq!(frame_length(&[0xc0, 0x00, 0, 0]), None);
    }

    #[test]
    fn config_debug_hides_credentials() {
        let mut config = TurnConfig::new(
            "192.0.2.1:3478".parse().expect("address"),
            "a-user",
            "a-secret",
        );
        config.transport = TurnTransport::Tls;
        config.tls_pin = Some([0xFE; 32]);
        let text = format!("{config:?}");
        assert!(text.contains("192.0.2.1:3478"));
        assert!(text.contains("Tls"), "{text}");
        assert!(!text.contains("a-user"), "{text}");
        assert!(!text.contains("a-secret"), "{text}");
        assert!(!text.contains("tls_pin"), "{text}");
        assert!(!text.contains("254"), "{text}");
    }

    #[test]
    fn a_pin_is_64_hex_digits_with_optional_separators() {
        let plain = "ab".repeat(32);
        let expected: [u8; 32] = [0xAB; 32];
        assert_eq!(parse_pin_hex(&plain).expect("plain pin"), expected);

        let colon = (0..32).map(|_| "AB").collect::<Vec<_>>().join(":");
        let dashed = (0..32).map(|_| "ab").collect::<Vec<_>>().join("-");
        assert_eq!(parse_pin_hex(&colon).expect("colon pin"), expected);
        assert_eq!(parse_pin_hex(&dashed).expect("dashed pin"), expected);
        assert_eq!(
            parse_pin_hex(&format!("{}  {}", "ab".repeat(16), "ab".repeat(16)))
                .expect("spaced pin"),
            expected
        );
    }

    #[test]
    fn a_malformed_pin_names_the_shape_not_the_value() {
        let short = parse_pin_hex("abcd").expect_err("too short");
        assert!(short.contains("64 hex digits"), "{short}");

        let odd = parse_pin_hex(&"a".repeat(63)).expect_err("odd");
        assert!(odd.contains("64 hex digits"), "{odd}");

        let bad = parse_pin_hex(&format!("zz{}", "ab".repeat(31))).expect_err("not hex");
        assert!(bad.contains("not a hex digit"), "{bad}");
    }

    #[test]
    fn a_pin_matches_the_leaf_der_and_a_wrong_pin_does_not() {
        let der = b"not really a certificate, but bytes are bytes";
        let pin = cert_pin(der);
        assert!(check_pin(&pin, der).is_ok());

        let mut wrong = pin;
        wrong[0] ^= 0xFF;
        let error = check_pin(&wrong, der).expect_err("mismatch");
        let text = error.to_string();
        assert!(text.contains("pin mismatch"), "{text}");
        assert!(!text.contains("a-user"), "{text}");
        assert!(!text.contains("a-secret"), "{text}");
    }

    #[test]
    fn a_message_round_trips_through_parse() {
        let transaction = [
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c,
        ];
        let message = Message {
            method: METHOD_SEND,
            class: CLASS_INDICATION,
            transaction,
            attrs: vec![
                (ATTR_DATA, b"payload".to_vec()),
                (
                    ATTR_XOR_PEER_ADDRESS,
                    encode_xor_address("198.51.100.7:4444".parse().expect("address"), &transaction),
                ),
            ],
        };
        let encoded = message.encode(None);
        let parsed = Message::parse(&encoded).expect("parse");
        assert_eq!(parsed.method, METHOD_SEND);
        assert_eq!(parsed.class, CLASS_INDICATION);
        assert_eq!(parsed.transaction, transaction);
        assert_eq!(parsed.attr(ATTR_DATA), Some(&b"payload"[..]));
        assert_eq!(
            parsed.xor_address(ATTR_XOR_PEER_ADDRESS),
            Some("198.51.100.7:4444".parse().expect("address"))
        );
        assert!(Message::parse(&[0u8; 20]).is_err());
    }

    #[test]
    fn error_code_is_decoded() {
        let message = Message {
            method: METHOD_ALLOCATE,
            class: CLASS_ERROR,
            transaction: [0u8; 12],
            attrs: vec![(ATTR_ERROR_CODE, vec![0, 0, 0x04, 0x01])],
        };
        assert_eq!(message.error_code(), Some(401));
    }

    #[test]
    fn transaction_ids_are_unique() {
        let mut seen = HashSet::new();
        for _ in 0..1024 {
            assert!(seen.insert(new_transaction()));
        }
    }
}
