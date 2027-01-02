//! jawnql-service: the jawnqld service core — binary streaming protocol,
//! per-process session auth and status metrics (slice 6 part 1, job 768;
//! parent job 706).
//!
//! Split from the parent slice so it can land disjoint from the FFI/CLI
//! and Perl paths. The rules implemented here are the ones the daemon
//! loop (a later part) must not re-decide:
//!
//! * **Framing.** Length-prefixed binary frames over a persistent stream:
//!   `u32 payload_len | u8 opcode | u8 flags | u16 reserved | u32
//!   request_id | payload`. Payloads are capped ([`MAX_PAYLOAD`]); the
//!   incremental [`FrameDecoder`] tolerates arbitrary feed splits, which
//!   is what a socket loop needs.
//! * **Sessions and tokens.** `Hello` registers a *process* session and
//!   issues a 128-bit token drawn from the OS CSPRNG
//!   (`jawnql_crypto::fill_random`) per session by default; only a hash of
//!   the token is stored — never the database DEK, which never leaves the
//!   key holder (later part). Every non-Hello request must present
//!   `(session_id, token)` and is refused with `SVC_UNAUTHORIZED`
//!   otherwise. When the core is given a local auth token
//!   ([`ServiceCore::with_local_auth_token`]), `Hello` must also present
//!   that token (appended after the protocol version) before any session
//!   is issued. Seeded splitmix64 derivation stays for deterministic tests
//!   through `SessionRegistry::with_seed`; the comparison is against the
//!   stored hash only.
//! * **Handler seam.** [`ServiceHandler`] is the embedded-mode boundary:
//!   the storage-backed daemon (txn + storage crates) and the test
//!   harness implement the same trait. Handler conflicts and errors come
//!   back as `Error` frames, never as dropped connections.
//! * **Status metrics.** [`StatusMetrics`] is the `jawnql status`
//!   surface: commits, conflicts, queries, fsyncs, wakeups, cache
//!   hits/misses, WAL bytes and query-latency percentiles, encoded as a
//!   fixed counter sequence the Monitor page consumes.
//!
//! Part 2 adds the local transport ([`transport`]: Unix socket accept loop,
//! client, and the platform seam), the embedded durable handler
//! ([`embedded`]), the power-aware adaptive page cache policy ([`policy`])
//! and the ops surface ([`ops`]: key holder, cross-platform database lock,
//! doctor/verify, online backup/restore and status renderers), behind the
//! `service` feature (enabled by default).

use std::collections::BTreeMap;
use std::fmt;
use std::path::PathBuf;

/// Native jawncode at the service boundary (slice 13).
pub mod jawncode;
/// Native jawncode read lowering to the query IR (slice 13).
pub mod jawncode_ir;
/// Wire bodies for the service-boundary jawncode lookup (slice 13).
pub mod jawncode_wire;
/// Service-side IR query execution (slice 10, job 00001046).
pub mod ir_query;
/// Service-side VFS wire framing and handler for the phase-3 seam (job 00001170).
pub mod vfs;
/// Native retrieval documents and hybrid search at the service boundary (slice 11).
pub mod retrieval;
/// Wire bodies for the service-boundary retrieval search (slice 11).
pub mod retrieval_wire;
#[cfg(feature = "service")]
pub mod embedded;
#[cfg(feature = "service")]
pub mod foreground;
#[cfg(feature = "service")]
pub mod ops;
#[cfg(feature = "peer")]
pub mod peer;
#[cfg(feature = "service")]
pub mod policy;
#[cfg(feature = "service")]
pub mod queue;
#[cfg(feature = "service")]
pub mod shun;
#[cfg(feature = "service")]
pub mod transport;
/// The JawnQL state filesystem (slice 7, job 00001130): typed objects and
/// content-addressed blob extents over the durable MVCC store under a state
/// partition directory.
#[cfg(feature = "service")]
pub mod statefs;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-service";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Largest accepted frame payload (16 MiB).
pub const MAX_PAYLOAD: usize = 16 * 1024 * 1024;

/// Session token length in bytes.
pub const TOKEN_LEN: usize = 16;

/// Local client-auth token length in bytes (the `--auth-token-file`
/// secret a client presents at `Hello` when the daemon requires one).
pub const LOCAL_AUTH_TOKEN_LEN: usize = 32;

/// Protocol version offered in Hello.
pub const PROTOCOL_VERSION: u16 = 1;

/// Frame opcodes on the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Opcode {
    /// Register a session; reply carries (session_id, token).
    Hello = 1,
    /// Re-authenticate an existing session.
    Auth = 2,
    /// Run a query payload through the handler.
    Query = 3,
    /// Commit a write payload through the handler.
    Commit = 4,
    /// Ask for status metrics.
    Status = 5,
    /// Successful result payload.
    Result = 6,
    /// Error payload: stable code string + message.
    Error = 7,
    /// Close the session.
    Bye = 8,
    /// Online backup of the live store to a destination path.
    Backup = 9,
    /// Restore a backup file to a new database path.
    Restore = 10,
    /// Typed Minion queue ops (enqueue/dequeue/assistant/finish).
    Queue = 11,
    /// Binary IR query plan body.
    IrQuery = 12,
    /// Opaque signed peer envelope (JQPEER1) proxied over the local socket.
    Peer = 13,
    /// Runtime power report for the foreground controller.
    Power = 14,
    /// Native jawncode one-call capability lookup (best capability plus plan).
    Jawncode = 15,
    /// Native Guide/voice hybrid retrieval search.
    Retrieval = 16,
    /// Pooled VFS `VfsClient` seam request body (phase 3 remainder).
    Vfs = 17,
}

impl Opcode {
    fn from_tag(tag: u8) -> Option<Self> {
        match tag {
            1 => Some(Opcode::Hello),
            2 => Some(Opcode::Auth),
            3 => Some(Opcode::Query),
            4 => Some(Opcode::Commit),
            5 => Some(Opcode::Status),
            6 => Some(Opcode::Result),
            7 => Some(Opcode::Error),
            8 => Some(Opcode::Bye),
            9 => Some(Opcode::Backup),
            10 => Some(Opcode::Restore),
            11 => Some(Opcode::Queue),
            12 => Some(Opcode::IrQuery),
            13 => Some(Opcode::Peer),
            14 => Some(Opcode::Power),
            15 => Some(Opcode::Jawncode),
            16 => Some(Opcode::Retrieval),
            17 => Some(Opcode::Vfs),
            _ => None,
        }
    }
}

/// Why a frame or request was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServiceError {
    /// Payload length exceeded [`MAX_PAYLOAD`].
    FrameTooLarge(usize),
    /// Truncated or malformed frame bytes.
    BadFrame(String),
    /// Unknown opcode byte.
    UnknownOpcode(u8),
    /// Missing/stale session or wrong token.
    Unauthorized,
    /// The embedded handler refused (e.g. a write conflict).
    Handler(String),
    /// The local transport could not read or write.
    Transport(String),
    /// The handler does not implement this operation.
    Unsupported(String),
    /// The peer identity is shunned (lost/stolen device).
    Shunned(String),
}

impl ServiceError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            ServiceError::FrameTooLarge(_) => "SVC_FRAME_TOO_LARGE",
            ServiceError::BadFrame(_) => "SVC_BAD_FRAME",
            ServiceError::UnknownOpcode(_) => "SVC_UNKNOWN_OPCODE",
            ServiceError::Unauthorized => "SVC_UNAUTHORIZED",
            ServiceError::Handler(_) => "SVC_HANDLER_ERROR",
            ServiceError::Transport(_) => "SVC_TRANSPORT",
            ServiceError::Unsupported(_) => "SVC_UNSUPPORTED",
            ServiceError::Shunned(_) => "SVC_SHUNNED",
        }
    }
}

impl fmt::Display for ServiceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ServiceError::FrameTooLarge(len) => write!(f, "frame payload {} exceeds cap", len),
            ServiceError::BadFrame(msg) => write!(f, "bad frame: {}", msg),
            ServiceError::UnknownOpcode(tag) => write!(f, "unknown opcode {}", tag),
            ServiceError::Unauthorized => write!(f, "unauthorized: bad or missing session token"),
            ServiceError::Handler(msg) => write!(f, "handler error: {}", msg),
            ServiceError::Transport(msg) => write!(f, "transport: {}", msg),
            ServiceError::Unsupported(msg) => write!(f, "unsupported: {}", msg),
            ServiceError::Shunned(identity) => write!(f, "shunned: peer identity {} is shunned", identity),
        }
    }
}

impl std::error::Error for ServiceError {}

/// Resolved cache policy returned by a `Power` frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PowerPolicy {
    /// New page-cache capacity in bytes.
    pub cache_bytes: u64,
    /// Whether expensive maintenance is allowed now.
    pub maintenance_allowed: bool,
    /// Whether the interactive write path may spend CPU on compression.
    pub interactive_compression: bool,
}

impl PowerPolicy {
    /// Encode the reply: `u64 cache_bytes | u8 maintenance | u8 compression`.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(10);
        out.extend_from_slice(&self.cache_bytes.to_le_bytes());
        out.push(if self.maintenance_allowed { 1 } else { 0 });
        out.push(if self.interactive_compression { 1 } else { 0 });
        out
    }

    /// Decode a `Power` reply body.
    pub fn decode(bytes: &[u8]) -> Result<Self, ServiceError> {
        if bytes.len() != 10 {
            return Err(ServiceError::BadFrame(
                "power reply must be 10 bytes".to_string(),
            ));
        }
        Ok(PowerPolicy {
            cache_bytes: u64::from_le_bytes(bytes[0..8].try_into().expect("8 bytes")),
            maintenance_allowed: bytes[8] != 0,
            interactive_compression: bytes[9] != 0,
        })
    }
}

/// One decoded frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    /// What the payload means.
    pub opcode: Opcode,
    /// Caller-chosen correlation id (echoed in the reply).
    pub request_id: u32,
    /// Reserved flags byte (0 in this part).
    pub flags: u8,
    /// Payload bytes.
    pub payload: Vec<u8>,
}

impl Frame {
    /// A frame with no flags.
    pub fn new(opcode: Opcode, request_id: u32, payload: Vec<u8>) -> Self {
        Frame {
            opcode,
            request_id,
            flags: 0,
            payload,
        }
    }

    /// Encode to wire bytes.
    pub fn encode(&self) -> Vec<u8> {
        let mut buf = Vec::with_capacity(12 + self.payload.len());
        buf.extend_from_slice(&(self.payload.len() as u32).to_le_bytes());
        buf.push(self.opcode as u8);
        buf.push(self.flags);
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&self.request_id.to_le_bytes());
        buf.extend_from_slice(&self.payload);
        buf
    }

    /// Decode exactly one frame from the front of `bytes`, returning it
    /// and the consumed length. `Ok(None)` means more bytes are needed.
    pub fn decode_prefix(bytes: &[u8]) -> Result<Option<(Frame, usize)>, ServiceError> {
        if bytes.len() < 12 {
            return Ok(None);
        }
        let payload_len = u32::from_le_bytes(bytes[0..4].try_into().expect("4 bytes")) as usize;
        if payload_len > MAX_PAYLOAD {
            return Err(ServiceError::FrameTooLarge(payload_len));
        }
        if bytes.len() < 12 + payload_len {
            return Ok(None);
        }
        let opcode = Opcode::from_tag(bytes[4]).ok_or(ServiceError::UnknownOpcode(bytes[4]))?;
        let flags = bytes[5];
        let request_id = u32::from_le_bytes(bytes[8..12].try_into().expect("4 bytes"));
        Ok(Some((
            Frame {
                opcode,
                request_id,
                flags,
                payload: bytes[12..12 + payload_len].to_vec(),
            },
            12 + payload_len,
        )))
    }
}

/// Incremental frame decoder over a byte stream: feed arbitrary chunks,
/// pull complete frames out.
#[derive(Debug, Default)]
pub struct FrameDecoder {
    buffer: Vec<u8>,
}

impl FrameDecoder {
    /// An empty decoder.
    pub fn new() -> Self {
        FrameDecoder::default()
    }

    /// Append stream bytes.
    pub fn feed(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    /// Bytes currently buffered (a partial frame).
    pub fn buffered(&self) -> usize {
        self.buffer.len()
    }

    /// Pull the next complete frame, if one is buffered.
    pub fn next_frame(&mut self) -> Result<Option<Frame>, ServiceError> {
        match Frame::decode_prefix(&self.buffer)? {
            Some((frame, consumed)) => {
                self.buffer.drain(..consumed);
                Ok(Some(frame))
            }
            None => Ok(None),
        }
    }
}

fn splitmix64(mut state: u64) -> u64 {
    state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
    let mut z = state;
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    z ^ (z >> 31)
}

fn token_hash(token: &[u8]) -> u64 {
    let mut state = 0xcbf2_9ce4_8422_2325u64;
    for byte in token {
        state = splitmix64(state ^ *byte as u64);
    }
    state
}

/// One registered process session. Only the token *hash* is kept.
#[derive(Debug, Clone)]
pub struct Session {
    /// Session id issued at Hello.
    pub id: u64,
    /// Client/process name from Hello.
    pub client_name: String,
    /// Stored hash of the issued token.
    token_hash: u64,
    /// Queries served on this session.
    pub queries: u64,
    /// Commits served on this session.
    pub commits: u64,
}

/// The session registry: Hello issues, Auth/Query/Commit present.
#[derive(Debug)]
pub struct SessionRegistry {
    sessions: BTreeMap<u64, Session>,
    next_id: u64,
    seed: u64,
    issued: u64,
    os_entropy: bool,
}

impl SessionRegistry {
    /// A registry whose tokens derive deterministically from `seed` (tests
    /// pass a fixed seed; the daemon builds [`SessionRegistry::with_os_entropy`]).
    pub fn with_seed(seed: u64) -> Self {
        SessionRegistry {
            sessions: BTreeMap::new(),
            next_id: 1,
            seed,
            issued: 0,
            os_entropy: false,
        }
    }

    /// A registry whose tokens are drawn from the OS CSPRNG
    /// (`jawnql_crypto::fill_random`) per `Hello` — the daemon's real session
    /// token source. `seed` stays only as the fallback if the OS source fails.
    pub fn with_os_entropy() -> Self {
        SessionRegistry {
            sessions: BTreeMap::new(),
            next_id: 1,
            seed: crate::transport::os_seed(),
            issued: 0,
            os_entropy: true,
        }
    }

    /// Register a session from Hello; returns (session_id, token).
    pub fn hello(&mut self, client_name: &str) -> (u64, [u8; TOKEN_LEN]) {
        let id = self.next_id;
        self.next_id += 1;
        self.issued += 1;
        let token = self.new_token(id);
        let hash = token_hash(&token);
        self.sessions.insert(
            id,
            Session {
                id,
                client_name: client_name.to_string(),
                token_hash: hash,
                queries: 0,
                commits: 0,
            },
        );
        (id, token)
    }

    /// Draw one 128-bit session token: OS CSPRNG in entropy mode, the seeded
    /// splitmix64 stream for deterministic tests (also the OS-failure fallback).
    fn new_token(&self, id: u64) -> [u8; TOKEN_LEN] {
        if self.os_entropy {
            let mut token = [0u8; TOKEN_LEN];
            if jawnql_crypto::fill_random(&mut token).is_ok() {
                return token;
            }
        }
        let mut token = [0u8; TOKEN_LEN];
        let mut state = self.seed ^ id.wrapping_mul(0x9e37_79b9_7f4a_7c15);
        for chunk in token.chunks_mut(8) {
            state = splitmix64(state ^ self.issued);
            chunk.copy_from_slice(&state.to_le_bytes()[..chunk.len()]);
        }
        token
    }

    /// Sessions currently registered.
    pub fn len(&self) -> usize {
        self.sessions.len()
    }

    /// Whether no session is registered.
    pub fn is_empty(&self) -> bool {
        self.sessions.is_empty()
    }

    /// Look a session up by id (metadata only; no token material).
    pub fn session(&self, id: u64) -> Option<&Session> {
        self.sessions.get(&id)
    }

    /// Verify a presented token for a session (hash comparison).
    pub fn authenticate(&self, id: u64, token: &[u8]) -> bool {
        self.sessions
            .get(&id)
            .map(|session| session.token_hash == token_hash(token))
            .unwrap_or(false)
    }

    /// Count one served query/commit against a session.
    pub fn record(&mut self, id: u64, commit: bool) {
        if let Some(session) = self.sessions.get_mut(&id) {
            if commit {
                session.commits += 1;
            } else {
                session.queries += 1;
            }
        }
    }

    /// Drop a session (Bye/disconnect); false when it was absent.
    pub fn close(&mut self, id: u64) -> bool {
        self.sessions.remove(&id).is_some()
    }
}

/// Counters-tense handler report merged into every Status reply.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct HandlerStatus {
    /// WAL bytes currently held.
    pub wal_bytes: u64,
    /// Page-cache hits.
    pub cache_hits: u64,
    /// Page-cache misses.
    pub cache_misses: u64,
    /// Fsyncs the handler performed.
    pub fsyncs: u64,
    /// Wakeups (polling-avoidance accounting).
    pub wakeups: u64,
}

/// One row a handler wrote: the table, the row key and the new value bytes
/// (`None` is a delete). The durable handler records them from `commit`, an
/// `ir_query` write plan and a transaction commit; [`ServiceHandler::take_row_changes`]
/// drains them so the peer wrapper can put each write in the change feed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RowChange {
    /// Row table.
    pub table: String,
    /// Row key inside the table.
    pub key: String,
    /// Row value bytes; `None` for a delete.
    pub value: Option<Vec<u8>>,
}

/// The embedded-mode boundary between protocol and storage.
pub trait ServiceHandler {
    /// Run a read/query payload; bytes are opaque to the service core.
    fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError>;
    /// Commit a write payload; returns the assigned commit id.
    fn commit(&mut self, payload: &[u8]) -> Result<u64, ServiceError>;
    /// Rows written by the last `commit`/`ir_query` call, drained here.
    /// Handlers that do not track row writes return none (the peer wrapper
    /// then falls back to decoding a whole-row commit payload itself).
    fn take_row_changes(&mut self) -> Vec<RowChange> {
        Vec::new()
    }
    /// Handler-side counters for Status.
    fn handler_status(&self) -> HandlerStatus;
    /// Adopt a new page-cache capacity in bytes. Handlers with a bounded page
    /// cache resize it; the default is a no-op (in-memory/test handlers).
    fn set_cache_limit(&self, limit_bytes: usize) {
        let _ = limit_bytes;
    }
    /// Online backup of the live store to `dest`; returns handler-defined
    /// report bytes. Handlers without a backing store refuse with
    /// `SVC_UNSUPPORTED`.
    fn backup(&mut self, dest: &str) -> Result<Vec<u8>, ServiceError> {
        let _ = dest;
        Err(ServiceError::Unsupported(
            "backup is not supported by this handler".to_string(),
        ))
    }
    /// Restore `src` to a new database path `dest`; returns handler-defined
    /// report bytes. Handlers without a backing store refuse with
    /// `SVC_UNSUPPORTED`.
    fn restore(&mut self, src: &str, dest: &str) -> Result<Vec<u8>, ServiceError> {
        let _ = (src, dest);
        Err(ServiceError::Unsupported(
            "restore is not supported by this handler".to_string(),
        ))
    }
    /// Run one typed queue body (see [`crate::queue`]). Handlers without a
    /// queue refuse with `SVC_UNSUPPORTED`.
    fn queue(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let _ = payload;
        Err(ServiceError::Unsupported(
            "queue ops are not supported by this handler".to_string(),
        ))
    }
    /// Run one binary IR query plan (decision 23). The planner/executor
    /// owns the plan bytes; handlers without one refuse with `SVC_UNSUPPORTED`.
    fn ir_query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let _ = payload;
        Err(ServiceError::Unsupported(
            "IR query is not supported by this handler".to_string(),
        ))
    }
    /// Run one native jawncode capability lookup body (see [`crate::jawncode_wire`]):
    /// the best capability and its compiled plan. Handlers without a native
    /// jawncode index refuse with `SVC_UNSUPPORTED`.
    fn jawncode(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let _ = payload;
        Err(ServiceError::Unsupported(
            "jawncode lookup is not supported by this handler".to_string(),
        ))
    }
    /// Run one native retrieval search body (see [`crate::retrieval_wire`]):
    /// hybrid BM25 + quantized-vector hits with the Perl seam's structured
    /// filters. Handlers without a native retrieval index refuse with
    /// `SVC_UNSUPPORTED`.
    fn retrieval(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let _ = payload;
        Err(ServiceError::Unsupported(
            "retrieval is not supported by this handler".to_string(),
        ))
    }
    /// Run one pooled VFS seam body (see [`crate::vfs`]): the VfsRequest
    /// bytes encode/decode through the handler's VfsClient, preserving
    /// identity/shun/access/CAS refusals. Handlers without a VFS seam refuse
    /// with `SVC_UNSUPPORTED`.
    fn vfs(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let _ = payload;
        Err(ServiceError::Unsupported(
            "VFS is not supported by this handler".to_string(),
        ))
    }
    /// Run one opaque signed peer envelope (JQPEER1 bytes) proxied from the
    /// signed peer edge over the local socket. The service does not parse the
    /// envelope or hold a SyncKey; handlers without replication refuse with
    /// `SVC_UNSUPPORTED`.
    fn peer_envelope(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let _ = payload;
        Err(ServiceError::Unsupported(
            "peer sync is not supported by this handler".to_string(),
        ))
    }
}

/// The `jawnql status` metrics surface.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct StatusMetrics {
    /// Sessions currently registered.
    pub sessions: u64,
    /// Queries served.
    pub queries: u64,
    /// Commits applied.
    pub commits: u64,
    /// Commits refused (conflicts).
    pub conflicts: u64,
    /// Unauthorized requests refused.
    pub auth_failures: u64,
    /// Handler-reported counters.
    pub handler: HandlerStatus,
    /// Recent query latencies in milliseconds (ring of the last 1024).
    pub latencies_ms: Vec<u64>,
    /// p50 query latency in milliseconds.
    pub p50_ms: u64,
    /// p95 query latency in milliseconds.
    pub p95_ms: u64,
    /// p99 query latency in milliseconds.
    pub p99_ms: u64,
}

impl StatusMetrics {
    /// Approximate percentile of recorded query latencies (0 when none).
    pub fn latency_percentile(&self, percentile: u32) -> u64 {
        Self::percentile_of(&self.latencies_ms, percentile)
    }

    fn percentile_of(samples: &[u64], percentile: u32) -> u64 {
        if samples.is_empty() {
            return 0;
        }
        let mut sorted = samples.to_vec();
        sorted.sort_unstable();
        let rank = ((percentile.min(100) as usize) * (sorted.len() - 1)) / 100;
        sorted[rank]
    }

    fn encoded_percentile(&self, percentile: u32, stored: u64) -> u64 {
        if self.latencies_ms.is_empty() {
            stored
        } else {
            self.latency_percentile(percentile)
        }
    }

    /// Encode as a fixed u64 counter sequence (the Status payload).
    pub fn encode(&self) -> Vec<u8> {
        let mut buf = Vec::new();
        for value in [
            self.sessions,
            self.queries,
            self.commits,
            self.conflicts,
            self.auth_failures,
            self.handler.wal_bytes,
            self.handler.cache_hits,
            self.handler.cache_misses,
            self.handler.fsyncs,
            self.handler.wakeups,
            self.encoded_percentile(50, self.p50_ms),
            self.encoded_percentile(95, self.p95_ms),
            self.encoded_percentile(99, self.p99_ms),
        ] {
            buf.extend_from_slice(&value.to_le_bytes());
        }
        buf
    }

    /// Decode a Status payload written by [`StatusMetrics::encode`]
    /// (latencies themselves are not carried; the three percentiles are
    /// decoded into `p50_ms`/`p95_ms`/`p99_ms` so re-encoding stays stable).
    pub fn decode(bytes: &[u8]) -> Result<Self, ServiceError> {
        if bytes.len() != 13 * 8 {
            return Err(ServiceError::BadFrame(
                "status payload has wrong length".to_string(),
            ));
        }
        let mut values = [0u64; 13];
        for (idx, chunk) in bytes.chunks_exact(8).enumerate() {
            values[idx] = u64::from_le_bytes(chunk.try_into().expect("8 bytes"));
        }
        Ok(StatusMetrics {
            sessions: values[0],
            queries: values[1],
            commits: values[2],
            conflicts: values[3],
            auth_failures: values[4],
            handler: HandlerStatus {
                wal_bytes: values[5],
                cache_hits: values[6],
                cache_misses: values[7],
                fsyncs: values[8],
                wakeups: values[9],
            },
            latencies_ms: Vec::new(),
            p50_ms: values[10],
            p95_ms: values[11],
            p99_ms: values[12],
        })
    }
}

/// The service core: sessions + metrics around one handler.
pub struct ServiceCore<H: ServiceHandler> {
    handler: H,
    registry: SessionRegistry,
    queries: u64,
    commits: u64,
    conflicts: u64,
    auth_failures: u64,
    latencies_ms: Vec<u64>,
    shun: crate::shun::ShunIdentities,
    shun_file: Option<PathBuf>,
    foreground: Option<crate::foreground::ForegroundService>,
    local_auth: Option<jawnql_crypto::HouseKey>,
}

impl<H: ServiceHandler> ServiceCore<H> {
    /// A core over `handler` with deterministic token seed `seed` (tests).
    pub fn new(handler: H, seed: u64) -> Self {
        ServiceCore::with_registry(handler, SessionRegistry::with_seed(seed))
    }

    /// The daemon's core: every `Hello` session token is drawn from the OS
    /// CSPRNG (`SessionRegistry::with_os_entropy`), not the seeded stream.
    pub fn with_os_entropy(handler: H) -> Self {
        ServiceCore::with_registry(handler, SessionRegistry::with_os_entropy())
    }

    fn with_registry(handler: H, registry: SessionRegistry) -> Self {
        ServiceCore {
            handler,
            registry,
            queries: 0,
            commits: 0,
            conflicts: 0,
            auth_failures: 0,
            latencies_ms: Vec::new(),
            shun: crate::shun::ShunIdentities::empty(),
            shun_file: None,
            foreground: None,
            local_auth: None,
        }
    }

    /// Enforce the active shun snapshot at `path` on future Peer envelopes
    /// (re-read on each Peer so the manager's snapshot is picked up without a
    /// restart; a missing file is no shuns, a read error keeps the last set).
    pub fn with_shun_file(mut self, path: impl Into<PathBuf>) -> Self {
        let path = path.into();
        if let Ok(shun) = crate::shun::ShunIdentities::load(&path) {
            self.shun = shun;
        }
        self.shun_file = Some(path);
        self
    }

    /// Require a local auth token at `Hello`: only a client presenting
    /// this exact token (appended after the protocol version in the
    /// Hello body) is issued a session; anything else is refused with
    /// `SVC_UNAUTHORIZED` before a session exists. The token is held in
    /// a zeroizing `HouseKey` and never enters a status or error
    /// payload. Without this call, `Hello` is unauthenticated as before
    /// (the owner-only local socket is the only gate).
    pub fn with_local_auth_token(mut self, mut token: [u8; LOCAL_AUTH_TOKEN_LEN]) -> Self {
        use zeroize::Zeroize;
        self.local_auth = Some(jawnql_crypto::HouseKey::from_bytes(token));
        token.zeroize();
        self
    }

    /// Whether `Hello` must present the local auth token. A presented
    /// slice of the wrong length, or a mismatch, counts an auth failure.
    fn check_local_auth(&mut self, presented: &[u8]) -> bool {
        let Some(expected) = self.local_auth.as_ref() else {
            return true;
        };
        let expected = expected.as_bytes();
        if presented.len() != expected.len() {
            self.auth_failures += 1;
            return false;
        }
        // Constant-time equality over the fixed-length token.
        let mut diff = 0u8;
        for (a, b) in presented.iter().zip(expected.iter()) {
            diff |= a ^ b;
        }
        if diff != 0 {
            self.auth_failures += 1;
            return false;
        }
        true
    }

    /// Attach the phone foreground controller so `Power` frames update the
    /// adaptive cache and the state file. Without one, `Power` is refused.
    pub fn with_foreground(mut self, service: crate::foreground::ForegroundService) -> Self {
        self.foreground = Some(service);
        self
    }

    /// The attached foreground controller, when configured.
    pub fn foreground(&self) -> Option<&crate::foreground::ForegroundService> {
        self.foreground.as_ref()
    }

    /// The attached foreground controller (mutable; the daemon stops it after
    /// the serve loop).
    pub fn foreground_mut(&mut self) -> Option<&mut crate::foreground::ForegroundService> {
        self.foreground.as_mut()
    }

    /// Replace the in-memory shun identities (embedded/test use).
    pub fn set_shun(&mut self, shun: crate::shun::ShunIdentities) {
        self.shun = shun;
    }

    /// Reload the configured shun snapshot now.
    pub fn reload_shun(&mut self) -> Result<(), String> {
        if let Some(path) = &self.shun_file {
            self.shun = crate::shun::ShunIdentities::load(path)?;
        }
        Ok(())
    }

    fn check_shun(&mut self, envelope: &[u8]) -> Result<(), ServiceError> {
        if let Some(path) = &self.shun_file {
            if let Ok(shun) = crate::shun::ShunIdentities::load(path) {
                self.shun = shun;
            }
        }
        for identity in crate::shun::extract_peer_identities(envelope) {
            if self.shun.is_shunned(&identity) {
                return Err(ServiceError::Shunned(identity));
            }
        }
        Ok(())
    }

    /// The session registry (metadata views).
    pub fn registry(&self) -> &SessionRegistry {
        &self.registry
    }

    /// The wrapped handler (read-only; tests and embedded tools).
    pub fn handler(&self) -> &H {
        &self.handler
    }

    /// The wrapped handler (mutable; embedded tools).
    pub fn handler_mut(&mut self) -> &mut H {
        &mut self.handler
    }

    /// Record one query latency sample (transport loop supplies timings).
    pub fn record_latency(&mut self, ms: u64) {
        self.latencies_ms.push(ms);
        if self.latencies_ms.len() > 1024 {
            self.latencies_ms.remove(0);
        }
    }

    /// Current merged status snapshot.
    pub fn status(&self) -> StatusMetrics {
        StatusMetrics {
            sessions: self.registry.len() as u64,
            queries: self.queries,
            commits: self.commits,
            conflicts: self.conflicts,
            auth_failures: self.auth_failures,
            handler: self.handler.handler_status(),
            latencies_ms: self.latencies_ms.clone(),
            p50_ms: StatusMetrics::percentile_of(&self.latencies_ms, 50),
            p95_ms: StatusMetrics::percentile_of(&self.latencies_ms, 95),
            p99_ms: StatusMetrics::percentile_of(&self.latencies_ms, 99),
        }
    }

    /// Build an `Error` reply frame (used by the transport loop too).
    pub fn error_frame(&self, request_id: u32, error: &ServiceError) -> Frame {
        let mut payload = Vec::new();
        payload.extend_from_slice(error.code().as_bytes());
        payload.push(0);
        payload.extend_from_slice(error.to_string().as_bytes());
        Frame::new(Opcode::Error, request_id, payload)
    }

    fn authenticated_payload(
        &mut self,
        frame: &Frame,
    ) -> Result<(u64, Vec<u8>), ServiceError> {
        let payload = &frame.payload;
        if payload.len() < 8 + TOKEN_LEN {
            self.auth_failures += 1;
            return Err(ServiceError::Unauthorized);
        }
        let session_id = u64::from_le_bytes(payload[0..8].try_into().expect("8 bytes"));
        let token = &payload[8..8 + TOKEN_LEN];
        if !self.registry.authenticate(session_id, token) {
            self.auth_failures += 1;
            return Err(ServiceError::Unauthorized);
        }
        Ok((session_id, payload[8 + TOKEN_LEN..].to_vec()))
    }

    fn apply_power(&mut self, power: crate::policy::PowerState) -> Result<Vec<u8>, ServiceError> {
        let policy = {
            let service = self.foreground.as_mut().ok_or_else(|| {
                ServiceError::Unsupported(
                    "no foreground controller configured (start jawnqld with --state-file)"
                        .to_string(),
                )
            })?;
            service
                .observe_power(power, crate::foreground::now_ms())
                .map_err(ServiceError::Handler)?
        };
        self.handler.set_cache_limit(policy.cache_bytes);
        Ok(PowerPolicy {
            cache_bytes: policy.cache_bytes as u64,
            maintenance_allowed: policy.maintenance_allowed,
            interactive_compression: policy.interactive_compression,
        }
        .encode())
    }

    /// Handle one request frame, returning the reply frame.
    pub fn handle(&mut self, frame: &Frame) -> Result<Frame, ServiceError> {
        match frame.opcode {
            Opcode::Hello => {
                // Payload: u16 name_len | name | u16 protocol version.
                if frame.payload.len() < 2 {
                    return Err(ServiceError::BadFrame("short hello".to_string()));
                }
                let name_len =
                    u16::from_le_bytes(frame.payload[0..2].try_into().expect("2 bytes")) as usize;
                let name_bytes = frame
                    .payload
                    .get(2..2 + name_len)
                    .ok_or_else(|| ServiceError::BadFrame("short hello name".to_string()))?;
                let name = String::from_utf8_lossy(name_bytes).into_owned();
                // A client must speak this service's protocol version; the
                // check runs before a session or token is issued.
                let version_at = 2 + name_len;
                let version_bytes = frame.payload.get(version_at..version_at + 2).ok_or_else(|| {
                    ServiceError::BadFrame("hello missing protocol version".to_string())
                })?;
                let version = u16::from_le_bytes(version_bytes.try_into().expect("2 bytes"));
                if version != PROTOCOL_VERSION {
                    return Err(ServiceError::BadFrame(format!(
                        "unsupported protocol version {version} (service speaks {PROTOCOL_VERSION})"
                    )));
                }
                // Local client authentication: when the core requires a
                // token, it rides after the protocol version and no
                // session is issued without it.
                if !self.check_local_auth(&frame.payload[version_at + 2..]) {
                    return Err(ServiceError::Unauthorized);
                }
                let (session_id, token) = self.registry.hello(&name);
                let mut payload = Vec::new();
                payload.extend_from_slice(&session_id.to_le_bytes());
                payload.extend_from_slice(&token);
                Ok(Frame::new(Opcode::Result, frame.request_id, payload))
            }
            Opcode::Auth => {
                let (session_id, _) = self.authenticated_payload(frame)?;
                let _ = session_id;
                Ok(Frame::new(Opcode::Result, frame.request_id, vec![1]))
            }
            Opcode::Query => match self.authenticated_payload(frame) {
                Ok((session_id, body)) => {
                    self.registry.record(session_id, false);
                    self.queries += 1;
                    match self.handler.query(&body) {
                        Ok(result) => Ok(Frame::new(Opcode::Result, frame.request_id, result)),
                        Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                    }
                }
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Commit => match self.authenticated_payload(frame) {
                Ok((session_id, body)) => match self.handler.commit(&body) {
                    Ok(commit_id) => {
                        self.registry.record(session_id, true);
                        self.commits += 1;
                        Ok(Frame::new(
                            Opcode::Result,
                            frame.request_id,
                            commit_id.to_le_bytes().to_vec(),
                        ))
                    }
                    Err(error) => {
                        self.conflicts += 1;
                        Ok(self.error_frame(frame.request_id, &error))
                    }
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Status => match self.authenticated_payload(frame) {
                Ok(_) => Ok(Frame::new(
                    Opcode::Result,
                    frame.request_id,
                    self.status().encode(),
                )),
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Bye => match self.authenticated_payload(frame) {
                Ok((session_id, _)) => {
                    self.registry.close(session_id);
                    Ok(Frame::new(Opcode::Result, frame.request_id, Vec::new()))
                }
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Backup => match self.authenticated_payload(frame) {
                Ok((_, body)) => match decode_path_body(&body) {
                    Ok(dest) => match self.handler.backup(&dest) {
                        Ok(report) => Ok(Frame::new(Opcode::Result, frame.request_id, report)),
                        Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                    },
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Restore => match self.authenticated_payload(frame) {
                Ok((_, body)) => match decode_restore_body(&body) {
                    Ok((src, dest)) => match self.handler.restore(&src, &dest) {
                        Ok(report) => Ok(Frame::new(Opcode::Result, frame.request_id, report)),
                        Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                    },
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Queue => match self.authenticated_payload(frame) {
                Ok((_, body)) => match self.handler.queue(&body) {
                    Ok(reply) => Ok(Frame::new(Opcode::Result, frame.request_id, reply)),
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::IrQuery => match self.authenticated_payload(frame) {
                Ok((_, body)) => match self.handler.ir_query(&body) {
                    Ok(reply) => Ok(Frame::new(Opcode::Result, frame.request_id, reply)),
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Jawncode => match self.authenticated_payload(frame) {
                Ok((_, body)) => match self.handler.jawncode(&body) {
                    Ok(reply) => Ok(Frame::new(Opcode::Result, frame.request_id, reply)),
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Retrieval => match self.authenticated_payload(frame) {
                Ok((_, body)) => match self.handler.retrieval(&body) {
                    Ok(reply) => Ok(Frame::new(Opcode::Result, frame.request_id, reply)),
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Vfs => match self.authenticated_payload(frame) {
                Ok((_, body)) => match self.handler.vfs(&body) {
                    Ok(reply) => Ok(Frame::new(Opcode::Result, frame.request_id, reply)),
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Peer => match self.authenticated_payload(frame) {
                Ok((_, body)) => match self.check_shun(&body) {
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                    Ok(()) => match self.handler.peer_envelope(&body) {
                        Ok(reply) => Ok(Frame::new(Opcode::Result, frame.request_id, reply)),
                        Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                    },
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Power => match self.authenticated_payload(frame) {
                Ok((_, body)) => match decode_power_body(&body) {
                    Ok(power) => match self.apply_power(power) {
                        Ok(reply) => Ok(Frame::new(Opcode::Result, frame.request_id, reply)),
                        Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                    },
                    Err(error) => Ok(self.error_frame(frame.request_id, &error)),
                },
                Err(error) => Ok(self.error_frame(frame.request_id, &error)),
            },
            Opcode::Result | Opcode::Error => Err(ServiceError::BadFrame(
                "result/error frames are replies, not requests".to_string(),
            )),
        }
    }
}

/// Encode a Hello payload (client name + protocol version).
pub fn encode_hello(client_name: &str) -> Vec<u8> {
    let mut payload = Vec::new();
    payload.extend_from_slice(&(client_name.len() as u16).to_le_bytes());
    payload.extend_from_slice(client_name.as_bytes());
    payload.extend_from_slice(&PROTOCOL_VERSION.to_le_bytes());
    payload
}

/// Encode a Hello payload presenting the local auth token a daemon
/// configured with [`ServiceCore::with_local_auth_token`] requires: the
/// plain [`encode_hello`] body plus the `LOCAL_AUTH_TOKEN_LEN`-byte token.
pub fn encode_hello_with_local_auth(
    client_name: &str,
    token: &[u8; LOCAL_AUTH_TOKEN_LEN],
) -> Vec<u8> {
    let mut payload = encode_hello(client_name);
    payload.extend_from_slice(token);
    payload
}

fn push_path(out: &mut Vec<u8>, path: &str) -> Result<(), ServiceError> {
    let len = u16::try_from(path.len())
        .map_err(|_| ServiceError::BadFrame("path too long for body".to_string()))?;
    if len == 0 {
        return Err(ServiceError::BadFrame("empty path in body".to_string()));
    }
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(path.as_bytes());
    Ok(())
}

fn take_path(body: &[u8], at: &mut usize) -> Result<String, ServiceError> {
    if body.len() < *at + 2 {
        return Err(ServiceError::BadFrame("short path body".to_string()));
    }
    let len = u16::from_le_bytes([body[*at], body[*at + 1]]) as usize;
    *at += 2;
    if len == 0 || body.len() < *at + len {
        return Err(ServiceError::BadFrame("short path in body".to_string()));
    }
    let text = std::str::from_utf8(&body[*at..*at + len])
        .map_err(|_| ServiceError::BadFrame("path is not utf-8".to_string()))?
        .to_string();
    *at += len;
    Ok(text)
}

/// Encode a Backup body: `u16 len | utf8 path`.
pub fn encode_path_body(path: &str) -> Result<Vec<u8>, ServiceError> {
    let mut out = Vec::new();
    push_path(&mut out, path)?;
    Ok(out)
}

/// Decode a Backup body.
pub fn decode_path_body(body: &[u8]) -> Result<String, ServiceError> {
    let mut at = 0usize;
    let path = take_path(body, &mut at)?;
    if at != body.len() {
        return Err(ServiceError::BadFrame(
            "trailing bytes after path".to_string(),
        ));
    }
    Ok(path)
}

/// Encode a Restore body: `u16 src_len | src | u16 dest_len | dest`.
pub fn encode_restore_body(src: &str, dest: &str) -> Result<Vec<u8>, ServiceError> {
    let mut out = Vec::new();
    push_path(&mut out, src)?;
    push_path(&mut out, dest)?;
    Ok(out)
}

/// Decode a Restore body.
pub fn decode_restore_body(body: &[u8]) -> Result<(String, String), ServiceError> {
    let mut at = 0usize;
    let src = take_path(body, &mut at)?;
    let dest = take_path(body, &mut at)?;
    if at != body.len() {
        return Err(ServiceError::BadFrame(
            "trailing bytes after restore body".to_string(),
        ));
    }
    Ok((src, dest))
}

fn push_power_spec(out: &mut Vec<u8>, spec: &str) -> Result<(), ServiceError> {
    let len = u16::try_from(spec.len())
        .map_err(|_| ServiceError::BadFrame("power spec too long for body".to_string()))?;
    if len == 0 {
        return Err(ServiceError::BadFrame(
            "empty power spec in body".to_string(),
        ));
    }
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(spec.as_bytes());
    Ok(())
}

/// Encode a Power body: `u16 len | utf8 power spec` using the
/// [`PowerState::from_config`](crate::policy::PowerState::from_config) spelling.
pub fn encode_power_body(spec: &str) -> Result<Vec<u8>, ServiceError> {
    let mut out = Vec::new();
    push_power_spec(&mut out, spec)?;
    Ok(out)
}

/// Decode a Power body into a [`PowerState`](crate::policy::PowerState).
pub fn decode_power_body(body: &[u8]) -> Result<crate::policy::PowerState, ServiceError> {
    if body.len() < 2 {
        return Err(ServiceError::BadFrame("short power body".to_string()));
    }
    let len = u16::from_le_bytes([body[0], body[1]]) as usize;
    if len == 0 || body.len() < 2 + len {
        return Err(ServiceError::BadFrame(
            "short power spec in body".to_string(),
        ));
    }
    if body.len() != 2 + len {
        return Err(ServiceError::BadFrame(
            "trailing bytes after power spec".to_string(),
        ));
    }
    let text = std::str::from_utf8(&body[2..2 + len])
        .map_err(|_| ServiceError::BadFrame("power spec is not utf-8".to_string()))?;
    crate::policy::PowerState::from_config(text).map_err(ServiceError::BadFrame)
}

/// Prepend the (session_id, token) auth prefix to a request body.
pub fn authenticated_body(session_id: u64, token: &[u8], body: &[u8]) -> Vec<u8> {
    let mut payload = Vec::with_capacity(8 + TOKEN_LEN + body.len());
    payload.extend_from_slice(&session_id.to_le_bytes());
    payload.extend_from_slice(&token[..TOKEN_LEN.min(token.len())]);
    payload.resize(8 + TOKEN_LEN, 0);
    payload.extend_from_slice(body);
    payload
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct StubHandler {
        next_commit: u64,
        fail_commits: bool,
        cache_limit: std::sync::atomic::AtomicUsize,
    }

    impl ServiceHandler for StubHandler {
        fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
            let mut out = b"rows:".to_vec();
            out.extend_from_slice(payload);
            Ok(out)
        }

        fn commit(&mut self, _payload: &[u8]) -> Result<u64, ServiceError> {
            if self.fail_commits {
                return Err(ServiceError::Handler("TXN_WRITE_CONFLICT".to_string()));
            }
            self.next_commit += 1;
            Ok(self.next_commit)
        }

        fn handler_status(&self) -> HandlerStatus {
            HandlerStatus {
                wal_bytes: 4096,
                cache_hits: 10,
                cache_misses: 2,
                fsyncs: 3,
                wakeups: 1,
            }
        }

        fn set_cache_limit(&self, limit_bytes: usize) {
            self.cache_limit
                .store(limit_bytes, std::sync::atomic::Ordering::SeqCst);
        }
    }

    fn hello(core: &mut ServiceCore<StubHandler>, request_id: u32) -> (u64, [u8; TOKEN_LEN]) {
        let frame = Frame::new(Opcode::Hello, request_id, encode_hello("manager-1"));
        let reply = core.handle(&frame).unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(reply.request_id, request_id);
        let session_id = u64::from_le_bytes(reply.payload[0..8].try_into().unwrap());
        let mut token = [0u8; TOKEN_LEN];
        token.copy_from_slice(&reply.payload[8..8 + TOKEN_LEN]);
        (session_id, token)
    }

    #[test]
    fn backup_and_restore_bodies_round_trip() {
        let body = encode_path_body("/tmp/house.jawnql").unwrap();
        assert_eq!(decode_path_body(&body).unwrap(), "/tmp/house.jawnql");
        assert!(encode_path_body("").is_err());
        assert!(decode_path_body(&[]).is_err());
        assert!(decode_path_body(&body[..body.len() - 1]).is_err());
        let mut trailing = body.clone();
        trailing.push(0);
        assert!(decode_path_body(&trailing).is_err());

        let body = encode_restore_body("/tmp/b.jawnql", "/tmp/r.jawnql").unwrap();
        let (src, dest) = decode_restore_body(&body).unwrap();
        assert_eq!(src, "/tmp/b.jawnql");
        assert_eq!(dest, "/tmp/r.jawnql");
        assert!(encode_restore_body("", "/tmp/r").is_err());
        assert!(decode_restore_body(&body[..4]).is_err());

        let op = Opcode::from_tag(9).unwrap();
        assert_eq!(op, Opcode::Backup);
        assert_eq!(Opcode::from_tag(10).unwrap(), Opcode::Restore);
        assert_eq!(Opcode::from_tag(13).unwrap(), Opcode::Peer);
        let encoded = Frame::new(Opcode::Restore, 7, body).encode();
        let (decoded, _) = Frame::decode_prefix(&encoded).unwrap().unwrap();
        assert_eq!(decoded.opcode, Opcode::Restore);
    }

    #[test]
    fn power_body_round_trips_and_rejects_bad_spec() {
        use crate::policy::PowerState;
        let body = encode_power_body("battery:42").unwrap();
        assert_eq!(decode_power_body(&body).unwrap(), PowerState::Battery(42));
        assert_eq!(
            decode_power_body(&encode_power_body("mains").unwrap()).unwrap(),
            PowerState::Mains
        );
        assert!(encode_power_body("").is_err());
        assert!(decode_power_body(&[]).is_err());
        assert!(decode_power_body(&body[..body.len() - 1]).is_err());
        let mut trailing = body.clone();
        trailing.push(0);
        assert!(decode_power_body(&trailing).is_err());
        assert!(decode_power_body(&encode_power_body("bogus").unwrap()).is_err());
        assert_eq!(Opcode::from_tag(14).unwrap(), Opcode::Power);
    }

    #[test]
    fn power_frame_resizes_cache_and_refuses_without_foreground() {
        use crate::foreground::{read_state, ForegroundService};
        use crate::policy::{DeviceClass, PowerState};

        // No foreground controller: defined SVC_UNSUPPORTED refusal.
        let mut core = ServiceCore::new(StubHandler::default(), 7);
        let (session_id, token) = hello(&mut core, 1);
        let frame = Frame::new(
            Opcode::Power,
            2,
            authenticated_body(session_id, &token, &encode_power_body("battery:10").unwrap()),
        );
        let reply = core.handle(&frame).unwrap();
        assert_eq!(reply.opcode, Opcode::Error);
        let (code, message) = crate::transport::split_error(&reply.payload);
        assert_eq!(code, "SVC_UNSUPPORTED");
        assert!(message.contains("foreground"));

        // With a foreground controller: resizes the adaptive cache, rewrites the
        // state file and updates the store cache limit.
        let dir = std::env::temp_dir().join(format!("jawnql-power-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state_path = dir.join("jawnqld.state");
        let mut service = ForegroundService::new(
            &state_path,
            "/data/house.jawnql",
            "/run/jawnqld.sock",
            DeviceClass::Leaf,
            PowerState::Mains,
            777,
            1000,
        );
        service.start().unwrap();
        let mut core = ServiceCore::new(StubHandler::default(), 8).with_foreground(service);
        let (session_id, token) = hello(&mut core, 1);
        let frame = Frame::new(
            Opcode::Power,
            2,
            authenticated_body(session_id, &token, &encode_power_body("battery:10").unwrap()),
        );
        let reply = core.handle(&frame).unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        let policy = PowerPolicy::decode(&reply.payload).unwrap();
        assert_eq!(policy.cache_bytes, 4 * 1024 * 1024);
        assert!(!policy.maintenance_allowed);
        assert_eq!(
            core.handler().cache_limit.load(std::sync::atomic::Ordering::SeqCst) as u64,
            policy.cache_bytes
        );
        let state = read_state(&state_path).unwrap();
        assert_eq!(state.power, PowerState::Battery(10));
        assert_eq!(state.cache_bytes as u64, policy.cache_bytes);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-service");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn frame_round_trip_and_streaming_decoder() {
        let frame = Frame::new(Opcode::Query, 42, b"select 1".to_vec());
        let bytes = frame.encode();
        assert_eq!(bytes.len(), 12 + 8);
        let (decoded, consumed) = Frame::decode_prefix(&bytes).unwrap().unwrap();
        assert_eq!(decoded, frame);
        assert_eq!(consumed, bytes.len());

        // Split feeds: nothing until the last chunk arrives.
        let mut decoder = FrameDecoder::new();
        decoder.feed(&bytes[..5]);
        assert!(decoder.next_frame().unwrap().is_none());
        decoder.feed(&bytes[5..13]);
        assert!(decoder.next_frame().unwrap().is_none());
        decoder.feed(&bytes[13..]);
        assert_eq!(decoder.next_frame().unwrap(), Some(frame.clone()));
        assert_eq!(decoder.buffered(), 0);

        // Two frames in one feed come out in order.
        let second = Frame::new(Opcode::Status, 43, Vec::new());
        decoder.feed(&frame.encode());
        decoder.feed(&second.encode());
        assert_eq!(decoder.next_frame().unwrap(), Some(frame));
        assert_eq!(decoder.next_frame().unwrap(), Some(second));
    }

    #[test]
    fn oversize_and_unknown_opcode_are_refused() {
        let mut header = Vec::new();
        header.extend_from_slice(&((MAX_PAYLOAD + 1) as u32).to_le_bytes());
        header.extend_from_slice(&[1, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(
            Frame::decode_prefix(&header).unwrap_err().code(),
            "SVC_FRAME_TOO_LARGE"
        );
        let mut bad = Frame::new(Opcode::Query, 1, Vec::new()).encode();
        bad[4] = 99;
        assert_eq!(
            Frame::decode_prefix(&bad).unwrap_err().code(),
            "SVC_UNKNOWN_OPCODE"
        );
        assert!(Frame::decode_prefix(&bad[..6]).unwrap().is_none());
    }

    #[test]
    fn hello_auth_query_commit_flow() {
        let mut core = ServiceCore::new(StubHandler::default(), 0x5eed);
        let (session, token) = hello(&mut core, 1);
        assert!(core.registry().authenticate(session, &token));
        assert!(!core.registry().authenticate(session, &[9u8; TOKEN_LEN]));
        assert_eq!(core.registry().session(session).unwrap().client_name, "manager-1");

        let query = Frame::new(
            Opcode::Query,
            2,
            authenticated_body(session, &token, b"select 1"),
        );
        let reply = core.handle(&query).unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(reply.payload, b"rows:select 1");

        let commit = Frame::new(
            Opcode::Commit,
            3,
            authenticated_body(session, &token, b"write"),
        );
        let reply = core.handle(&commit).unwrap();
        assert_eq!(u64::from_le_bytes(reply.payload[..8].try_into().unwrap()), 1);

        let status = Frame::new(
            Opcode::Status,
            4,
            authenticated_body(session, &token, b""),
        );
        let reply = core.handle(&status).unwrap();
        let metrics = StatusMetrics::decode(&reply.payload).unwrap();
        assert_eq!(metrics.sessions, 1);
        assert_eq!(metrics.queries, 1);
        assert_eq!(metrics.commits, 1);
        assert_eq!(metrics.handler.wal_bytes, 4096);
        assert_eq!(metrics.handler.fsyncs, 3);
    }

    #[test]
    fn wrong_token_and_handler_conflict_become_error_frames() {
        let mut core = ServiceCore::new(
            StubHandler {
                next_commit: 0,
                fail_commits: true,
                ..Default::default()
            },
            7,
        );
        let (session, token) = hello(&mut core, 1);

        let forged = Frame::new(
            Opcode::Query,
            2,
            authenticated_body(session, &[0u8; TOKEN_LEN], b"select 1"),
        );
        let reply = core.handle(&forged).unwrap();
        assert_eq!(reply.opcode, Opcode::Error);
        assert!(String::from_utf8_lossy(&reply.payload).contains("SVC_UNAUTHORIZED"));
        assert_eq!(core.status().auth_failures, 1);
        assert_eq!(core.status().queries, 0);

        let commit = Frame::new(
            Opcode::Commit,
            3,
            authenticated_body(session, &token, b"write"),
        );
        let reply = core.handle(&commit).unwrap();
        assert_eq!(reply.opcode, Opcode::Error);
        assert!(String::from_utf8_lossy(&reply.payload).contains("SVC_HANDLER_ERROR"));
        assert_eq!(core.status().conflicts, 1);
        assert_eq!(core.status().commits, 0);
    }

    #[test]
    fn bye_closes_the_session() {
        let mut core = ServiceCore::new(StubHandler::default(), 3);
        let (session, token) = hello(&mut core, 1);
        assert_eq!(core.registry().len(), 1);
        let bye = Frame::new(Opcode::Bye, 2, authenticated_body(session, &token, b""));
        let reply = core.handle(&bye).unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(core.registry().len(), 0);
        assert!(!core.registry().authenticate(session, &token));

        let query = Frame::new(
            Opcode::Query,
            3,
            authenticated_body(session, &token, b"select 1"),
        );
        let reply = core.handle(&query).unwrap();
        assert_eq!(reply.opcode, Opcode::Error);
    }

    #[test]
    fn latency_percentiles_and_status_round_trip() {
        let mut metrics = StatusMetrics {
            sessions: 2,
            queries: 100,
            commits: 40,
            conflicts: 1,
            auth_failures: 0,
            handler: HandlerStatus {
                wal_bytes: 8192,
                cache_hits: 90,
                cache_misses: 10,
                fsyncs: 40,
                wakeups: 5,
            },
            latencies_ms: (1..=100).collect(),
            p50_ms: 0,
            p95_ms: 0,
            p99_ms: 0,
        };
        assert_eq!(metrics.latency_percentile(50), 50);
        assert_eq!(metrics.latency_percentile(95), 95);
        assert_eq!(metrics.latency_percentile(99), 99);
        assert_eq!(StatusMetrics::default().latency_percentile(50), 0);
        let decoded = StatusMetrics::decode(&metrics.encode()).unwrap();
        assert_eq!(decoded.queries, 100);
        assert_eq!(decoded.handler.cache_hits, 90);
        metrics.latencies_ms.clear();
        let decoded = StatusMetrics::decode(&metrics.encode()).unwrap();
        assert_eq!(decoded.p50_ms, 0);
        assert_eq!(decoded.p95_ms, 0);
        assert_eq!(decoded.p99_ms, 0);
        assert!(decoded.latencies_ms.is_empty());
        assert_eq!(
            StatusMetrics::decode(&[1, 2, 3]).unwrap_err().code(),
            "SVC_BAD_FRAME"
        );
    }

    #[test]
    fn tokens_differ_per_session_and_seed() {
        let mut a = SessionRegistry::with_seed(1);
        let (id_a1, token_a1) = a.hello("one");
        let (id_a2, token_a2) = a.hello("two");
        assert_ne!(id_a1, id_a2);
        assert_ne!(token_a1, token_a2);
        let mut b = SessionRegistry::with_seed(2);
        let (_, token_b1) = b.hello("one");
        assert_ne!(token_a1, token_b1, "seed changes issued tokens");
        assert!(a.authenticate(id_a1, &token_a1));
        assert!(!a.authenticate(id_a1, &token_a2), "tokens are per-session");
    }

    #[test]
    fn os_entropy_tokens_are_random_and_authenticate() {
        let mut a = SessionRegistry::with_os_entropy();
        let mut b = SessionRegistry::with_os_entropy();
        let (id_a, token_a) = a.hello("manager-1");
        let (id_b, token_b) = b.hello("manager-1");
        assert_eq!(id_a, id_b, "both registries start at session 1");
        assert_ne!(token_a, token_b, "OS entropy tokens differ per registry");
        let mut seeded = SessionRegistry::with_seed(1);
        let (_, seeded_token) = seeded.hello("manager-1");
        assert_ne!(
            token_a, seeded_token,
            "OS entropy tokens are not the seeded splitmix64 stream"
        );
        assert!(a.authenticate(id_a, &token_a));
        assert!(!a.authenticate(id_a, &token_b), "tokens are per-session");
        let (_, stolen) = a.hello("manager-2");
        assert_ne!(token_a, stolen, "tokens differ per session");

        let mut core = ServiceCore::with_os_entropy(StubHandler::default());
        let (session, token) = hello(&mut core, 1);
        assert!(core.registry().authenticate(session, &token));
    }

    #[test]
    fn hello_requires_the_service_protocol_version() {
        let mut core = ServiceCore::new(StubHandler::default(), 0x5eed);

        // A client built for another protocol version is refused before a
        // session or token is issued.
        let mut payload = Vec::new();
        payload.extend_from_slice(&3u16.to_le_bytes());
        payload.extend_from_slice(b"old");
        payload.extend_from_slice(&(PROTOCOL_VERSION + 1).to_le_bytes());
        let err = core
            .handle(&Frame::new(Opcode::Hello, 1, payload))
            .unwrap_err();
        assert_eq!(err.code(), "SVC_BAD_FRAME");
        assert!(err.to_string().contains("unsupported protocol version"), "{err}");
        assert!(
            core.registry().is_empty(),
            "no session is registered for a refused hello"
        );

        // A hello with no version field is refused too.
        let mut short = Vec::new();
        short.extend_from_slice(&3u16.to_le_bytes());
        short.extend_from_slice(b"old");
        let err = core.handle(&Frame::new(Opcode::Hello, 2, short)).unwrap_err();
        assert!(err.to_string().contains("missing protocol version"), "{err}");
        assert!(core.registry().is_empty());

        // The current protocol version is accepted.
        let reply = core
            .handle(&Frame::new(Opcode::Hello, 3, encode_hello("current")))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(core.registry().len(), 1);
    }

    #[test]
    fn hello_requires_the_local_auth_token_when_configured() {
        let token = [0x5au8; LOCAL_AUTH_TOKEN_LEN];
        let mut core = ServiceCore::new(StubHandler::default(), 0x5eed)
            .with_local_auth_token(token);

        // No token at all: refused, no session issued, failure counted.
        let err = core
            .handle(&Frame::new(Opcode::Hello, 1, encode_hello("anon")))
            .unwrap_err();
        assert_eq!(err.code(), "SVC_UNAUTHORIZED");
        assert!(core.registry().is_empty());
        assert_eq!(core.status().auth_failures, 1);

        // A wrong token of the right length is refused the same way.
        let err = core
            .handle(&Frame::new(
                Opcode::Hello,
                2,
                encode_hello_with_local_auth("anon", &[0x6bu8; LOCAL_AUTH_TOKEN_LEN]),
            ))
            .unwrap_err();
        assert_eq!(err.code(), "SVC_UNAUTHORIZED");
        assert!(core.registry().is_empty());
        assert_eq!(core.status().auth_failures, 2);

        // The configured token is issued a session that authenticates.
        let reply = core
            .handle(&Frame::new(
                Opcode::Hello,
                3,
                encode_hello_with_local_auth("manager-1", &token),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(core.registry().len(), 1);
        let session_id = u64::from_le_bytes(reply.payload[0..8].try_into().unwrap());
        let mut session_token = [0u8; TOKEN_LEN];
        session_token.copy_from_slice(&reply.payload[8..8 + TOKEN_LEN]);
        assert!(core.registry().authenticate(session_id, &session_token));
        assert_eq!(core.status().auth_failures, 2);
    }
}
