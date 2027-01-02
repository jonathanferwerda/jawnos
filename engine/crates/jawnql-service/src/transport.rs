//! Local transport for jawnqld (slice 6 part 2, job 706): the persistent
//! framing loop over a local stream, the Unix-domain-socket listener and
//! client, and the platform seam (a Windows named pipe is the same
//! `LocalStream` contract and reports `SVC_PLATFORM_UNSUPPORTED` until the
//! Windows packaging part).
//!
//! Every connection speaks the frame protocol from the crate root: the
//! client sends `Hello` to get a per-process token, then authenticated
//! `Query`/`Commit`/`Status` frames; the server owns one [`ServiceCore`] over
//! the shared handler, so all connections hit the same writer and page cache.
//! The listener serves each accepted connection on its own thread and locks the
//! core per frame (`serve_connection_shared`), so an idle session never blocks
//! another client (job 00001353). The socket is created owner-only (0600) and a
//! stale socket file left by a dead daemon is removed before binding; a live
//! daemon makes bind refuse.

use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use crate::{
    authenticated_body, encode_hello, Frame, FrameDecoder, Opcode, ServiceCore, ServiceError,
    ServiceHandler, StatusMetrics, TOKEN_LEN,
};

/// Why a local connection could not be bound, opened or used.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransportError {
    /// No local transport on this platform yet (Windows named pipe).
    UnsupportedPlatform(String),
    /// The socket/file operation failed.
    Io(String),
    /// The server answered with an `Error` frame.
    Remote(String),
}

impl TransportError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            TransportError::UnsupportedPlatform(_) => "SVC_PLATFORM_UNSUPPORTED",
            TransportError::Io(_) => "SVC_TRANSPORT_IO",
            TransportError::Remote(_) => "SVC_REMOTE_ERROR",
        }
    }
}

impl std::fmt::Display for TransportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TransportError::UnsupportedPlatform(msg) => write!(f, "unsupported platform: {msg}"),
            TransportError::Io(msg) => write!(f, "transport: {msg}"),
            TransportError::Remote(msg) => write!(f, "remote error: {msg}"),
        }
    }
}

impl std::error::Error for TransportError {}

fn io_err(error: io::Error) -> TransportError {
    TransportError::Io(error.to_string())
}

/// Serve frames on one connected stream until EOF. Returns how many request
/// frames were answered. A malformed/oversize frame is answered with an
/// `Error` frame and ends the connection; per-request handler and auth errors
/// travel as `Error` frames and leave the connection open.
pub fn serve_connection<S: Read + Write, H: ServiceHandler>(
    mut stream: S,
    core: &mut ServiceCore<H>,
) -> Result<u64, TransportError> {
    let mut decoder = FrameDecoder::new();
    let mut chunk = [0u8; 8192];
    let mut served = 0u64;
    loop {
        let n = match stream.read(&mut chunk) {
            Ok(0) => return Ok(served),
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(io_err(e)),
        };
        decoder.feed(&chunk[..n]);
        loop {
            match decoder.next_frame() {
                Ok(Some(frame)) => {
                    let reply = match core.handle(&frame) {
                        Ok(reply) => reply,
                        Err(error) => core.error_frame(frame.request_id, &error),
                    };
                    stream.write_all(&reply.encode()).map_err(io_err)?;
                    stream.flush().map_err(io_err)?;
                    served += 1;
                }
                Ok(None) => break,
                Err(error) => {
                    let reply = core.error_frame(0, &error);
                    let _ = stream.write_all(&reply.encode());
                    let _ = stream.flush();
                    return Err(TransportError::Io(error.to_string()));
                }
            }
        }
    }
}

/// Serve frames on one connected stream, locking the shared core for each
/// frame: a connection blocked waiting for its client holds no lock, so other
/// clients are served concurrently while core state stays serialized
/// (job 00001353). Same framing and error semantics as [`serve_connection`].
fn serve_connection_shared<S, H>(
    mut stream: S,
    shared: &std::sync::Mutex<&mut ServiceCore<H>>,
) -> Result<u64, TransportError>
where
    S: Read + Write,
    H: ServiceHandler,
{
    let mut decoder = FrameDecoder::new();
    let mut chunk = [0u8; 8192];
    let mut served = 0u64;
    loop {
        let n = match stream.read(&mut chunk) {
            Ok(0) => return Ok(served),
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(io_err(e)),
        };
        decoder.feed(&chunk[..n]);
        loop {
            match decoder.next_frame() {
                Ok(Some(frame)) => {
                    let reply = {
                        let mut guard = shared.lock().unwrap_or_else(|p| p.into_inner());
                        let core: &mut ServiceCore<H> = &mut **guard;
                        match core.handle(&frame) {
                            Ok(reply) => reply,
                            Err(error) => core.error_frame(frame.request_id, &error),
                        }
                    };
                    stream.write_all(&reply.encode()).map_err(io_err)?;
                    stream.flush().map_err(io_err)?;
                    served += 1;
                }
                Ok(None) => break,
                Err(error) => {
                    let reply = {
                        let guard = shared.lock().unwrap_or_else(|p| p.into_inner());
                        (&**guard).error_frame(0, &error)
                    };
                    let _ = stream.write_all(&reply.encode());
                    let _ = stream.flush();
                    return Err(TransportError::Io(error.to_string()));
                }
            }
        }
    }
}

/// Split an `Error` frame payload into (code, message).
pub fn split_error(payload: &[u8]) -> (String, String) {
    match payload.iter().position(|b| *b == 0) {
        Some(at) => (
            String::from_utf8_lossy(&payload[..at]).into_owned(),
            String::from_utf8_lossy(&payload[at + 1..]).into_owned(),
        ),
        None => (
            String::from_utf8_lossy(payload).into_owned(),
            String::new(),
        ),
    }
}

/// Synchronous local client over any stream: one request at a time, replies
/// matched by request id.
pub struct Client<S: Read + Write> {
    stream: S,
    decoder: FrameDecoder,
    next_request_id: u32,
}

impl<S: Read + Write> Client<S> {
    /// Wrap a connected stream.
    pub fn new(stream: S) -> Self {
        Client {
            stream,
            decoder: FrameDecoder::new(),
            next_request_id: 1,
        }
    }

    /// The underlying stream.
    pub fn stream(&self) -> &S {
        &self.stream
    }

    /// Consume the client and return the stream.
    pub fn into_stream(self) -> S {
        self.stream
    }

    fn read_frame(&mut self) -> Result<Frame, TransportError> {
        loop {
            match self.decoder.next_frame() {
                Ok(Some(frame)) => return Ok(frame),
                Ok(None) => {}
                Err(error) => return Err(TransportError::Io(error.to_string())),
            }
            let mut chunk = [0u8; 4096];
            let n = self.stream.read(&mut chunk).map_err(io_err)?;
            if n == 0 {
                return Err(TransportError::Io(
                    "connection closed before a reply arrived".to_string(),
                ));
            }
            self.decoder.feed(&chunk[..n]);
        }
    }

    /// Send one frame and wait for its reply.
    pub fn send(
        &mut self,
        opcode: Opcode,
        payload: Vec<u8>,
    ) -> Result<(u32, Frame), TransportError> {
        let request_id = self.next_request_id;
        self.next_request_id = self.next_request_id.wrapping_add(1).max(1);
        let frame = Frame::new(opcode, request_id, payload);
        self.stream.write_all(&frame.encode()).map_err(io_err)?;
        self.stream.flush().map_err(io_err)?;
        let reply = self.read_frame()?;
        if reply.request_id != request_id {
            return Err(TransportError::Io(format!(
                "reply id {} does not match request {}",
                reply.request_id, request_id
            )));
        }
        Ok((request_id, reply))
    }

    fn expect_result(reply: Frame) -> Result<Frame, TransportError> {
        match reply.opcode {
            Opcode::Result => Ok(reply),
            Opcode::Error => {
                let (code, message) = split_error(&reply.payload);
                Err(TransportError::Remote(if message.is_empty() {
                    code
                } else {
                    format!("{code}: {message}")
                }))
            }
            other => Err(TransportError::Io(format!(
                "unexpected reply opcode {:?}",
                other
            ))),
        }
    }

    /// Register a process session; returns (session_id, token).
    pub fn hello(&mut self, client_name: &str) -> Result<(u64, [u8; TOKEN_LEN]), TransportError> {
        self.hello_body(encode_hello(client_name))
    }

    /// Register a process session presenting the local auth token a
    /// daemon configured with `ServiceCore::with_local_auth_token`
    /// requires; returns (session_id, token). A daemon that does not
    /// require one is refused by this client only if it rejects the
    /// extended Hello, which the service core does not.
    pub fn hello_with_local_auth(
        &mut self,
        client_name: &str,
        token: &[u8; crate::LOCAL_AUTH_TOKEN_LEN],
    ) -> Result<(u64, [u8; TOKEN_LEN]), TransportError> {
        self.hello_body(crate::encode_hello_with_local_auth(client_name, token))
    }

    fn hello_body(&mut self, body: Vec<u8>) -> Result<(u64, [u8; TOKEN_LEN]), TransportError> {
        let (_, reply) = self.send(Opcode::Hello, body)?;
        let reply = Self::expect_result(reply)?;
        if reply.payload.len() != 8 + TOKEN_LEN {
            return Err(TransportError::Io(
                "hello reply has the wrong length".to_string(),
            ));
        }
        let session = u64::from_le_bytes(reply.payload[0..8].try_into().expect("8 bytes"));
        let mut token = [0u8; TOKEN_LEN];
        token.copy_from_slice(&reply.payload[8..8 + TOKEN_LEN]);
        Ok((session, token))
    }

    /// Run an authenticated query body.
    pub fn query(
        &mut self,
        session: u64,
        token: &[u8],
        body: &[u8],
    ) -> Result<Vec<u8>, TransportError> {
        let (_, reply) = self.send(Opcode::Query, authenticated_body(session, token, body))?;
        Ok(Self::expect_result(reply)?.payload)
    }

    /// Run an authenticated commit body; returns the assigned commit id.
    pub fn commit(
        &mut self,
        session: u64,
        token: &[u8],
        body: &[u8],
    ) -> Result<u64, TransportError> {
        let (_, reply) = self.send(Opcode::Commit, authenticated_body(session, token, body))?;
        let payload = Self::expect_result(reply)?.payload;
        if payload.len() < 8 {
            return Err(TransportError::Io("commit reply is short".to_string()));
        }
        Ok(u64::from_le_bytes(payload[0..8].try_into().expect("8 bytes")))
    }

    /// Ask for status metrics.
    pub fn status(
        &mut self,
        session: u64,
        token: &[u8],
    ) -> Result<StatusMetrics, TransportError> {
        let (_, reply) = self.send(Opcode::Status, authenticated_body(session, token, &[]))?;
        let payload = Self::expect_result(reply)?.payload;
        StatusMetrics::decode(&payload).map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Close the session.
    pub fn bye(&mut self, session: u64, token: &[u8]) -> Result<(), TransportError> {
        let (_, reply) = self.send(Opcode::Bye, authenticated_body(session, token, &[]))?;
        Self::expect_result(reply)?;
        Ok(())
    }

    /// Ask the daemon for an online backup to `dest`; returns the report bytes.
    pub fn backup(
        &mut self,
        session: u64,
        token: &[u8],
        dest: &str,
    ) -> Result<Vec<u8>, TransportError> {
        let body = crate::encode_path_body(dest).map_err(|e| TransportError::Io(e.to_string()))?;
        let (_, reply) = self.send(Opcode::Backup, authenticated_body(session, token, &body))?;
        Ok(Self::expect_result(reply)?.payload)
    }

    /// Ask the daemon to restore `src` into a new database path `dest`;
    /// returns the report bytes.
    pub fn restore(
        &mut self,
        session: u64,
        token: &[u8],
        src: &str,
        dest: &str,
    ) -> Result<Vec<u8>, TransportError> {
        let body =
            crate::encode_restore_body(src, dest).map_err(|e| TransportError::Io(e.to_string()))?;
        let (_, reply) = self.send(Opcode::Restore, authenticated_body(session, token, &body))?;
        Ok(Self::expect_result(reply)?.payload)
    }

    /// Run one typed Minion queue body (see `crate::queue`).
    pub fn queue(
        &mut self,
        session: u64,
        token: &[u8],
        body: &[u8],
    ) -> Result<Vec<u8>, TransportError> {
        let (_, reply) = self.send(Opcode::Queue, authenticated_body(session, token, body))?;
        Ok(Self::expect_result(reply)?.payload)
    }

    /// Enqueue one Minion job.
    pub fn enqueue(
        &mut self,
        session: u64,
        token: &[u8],
        req: &crate::queue::EnqueueRequest,
    ) -> Result<u64, TransportError> {
        let reply = self.queue(session, token, &crate::queue::encode_enqueue(req))?;
        crate::queue::decode_enqueue_reply(&reply).map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Reserve the oldest pending Minion job from `queue`.
    pub fn dequeue(
        &mut self,
        session: u64,
        token: &[u8],
        queue: &str,
    ) -> Result<Option<crate::queue::Job>, TransportError> {
        let reply = self.queue(session, token, &crate::queue::encode_dequeue(queue))?;
        crate::queue::decode_dequeue_reply(&reply).map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Record an assistant/worker heartbeat.
    pub fn assistant(
        &mut self,
        session: u64,
        token: &[u8],
        req: &crate::queue::AssistantRequest,
    ) -> Result<(), TransportError> {
        let reply = self.queue(session, token, &crate::queue::encode_assistant(req))?;
        if reply == crate::queue::ok_reply() {
            Ok(())
        } else {
            Err(TransportError::Io("assistant reply was not ok".to_string()))
        }
    }

    /// Finish a Minion job (ok removes it; failure requeues while retries last).
    pub fn finish(
        &mut self,
        session: u64,
        token: &[u8],
        req: &crate::queue::FinishRequest,
    ) -> Result<(), TransportError> {
        let reply = self.queue(session, token, &crate::queue::encode_finish(req))?;
        if reply == crate::queue::ok_reply() {
            Ok(())
        } else {
            Err(TransportError::Io("finish reply was not ok".to_string()))
        }
    }

    /// Run a binary IR query plan envelope.
    pub fn ir_query(
        &mut self,
        session: u64,
        token: &[u8],
        plan_envelope: &[u8],
    ) -> Result<Vec<u8>, TransportError> {
        let (_, reply) = self.send(
            Opcode::IrQuery,
            authenticated_body(session, token, plan_envelope),
        )?;
        Ok(Self::expect_result(reply)?.payload)
    }

    /// Run a native jawncode one-call capability lookup (the Guide/voice
    /// lookup): the best capability and its compiled plan over
    /// `Opcode::Jawncode`.
    pub fn jawncode_lookup(
        &mut self,
        session: u64,
        token: &[u8],
        request: &crate::jawncode_wire::JawncodeLookupRequest,
    ) -> Result<Option<crate::jawncode_wire::JawncodeLookupReply>, TransportError> {
        let body = crate::jawncode_wire::encode_jawncode_lookup(request);
        let (_, reply) = self.send(Opcode::Jawncode, authenticated_body(session, token, &body))?;
        let payload = Self::expect_result(reply)?.payload;
        crate::jawncode_wire::decode_jawncode_reply(&payload)
            .map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Execute the lowered read-capability plan over the native index rows
    /// (op 2 of `Opcode::Jawncode`).
    pub fn jawncode_read(
        &mut self,
        session: u64,
        token: &[u8; TOKEN_LEN],
        request: &crate::jawncode_wire::JawncodeReadRequest,
    ) -> Result<Vec<crate::jawncode_wire::JawncodeReadRow>, TransportError> {
        let body = crate::jawncode_wire::encode_jawncode_read(request);
        let (_, reply) = self.send(Opcode::Jawncode, authenticated_body(session, token, &body))?;
        let payload = Self::expect_result(reply)?.payload;
        crate::jawncode_wire::decode_jawncode_read_reply(&payload)
            .map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Compile and run program source against the native index (op 3 of
    /// `Opcode::Jawncode`).
    pub fn jawncode_run_programs(
        &mut self,
        session: u64,
        token: &[u8; TOKEN_LEN],
        request: &crate::jawncode_wire::JawncodeProgramRequest,
    ) -> Result<Vec<crate::jawncode_wire::JawncodeProgramResult>, TransportError> {
        let body = crate::jawncode_wire::encode_jawncode_program(request);
        let (_, reply) = self.send(Opcode::Jawncode, authenticated_body(session, token, &body))?;
        let payload = Self::expect_result(reply)?.payload;
        crate::jawncode_wire::decode_jawncode_program_reply(&payload)
            .map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Run a pooled VFS seam request body over `Opcode::Vfs` (opcode tag 17):
    /// the caller encodes a [`crate::vfs::VfsRequest`] via `encode()` and gets
    /// the encoded [`crate::vfs::VfsResponse`] bytes back; refusals surface as
    /// remote errors (e.g. `SVC_HANDLER_ERROR: SVC_SHUNNED: ...`).
    pub fn vfs(
        &mut self,
        session: u64,
        token: &[u8; 16],
        body: &[u8],
    ) -> Result<Vec<u8>, TransportError> {
        let (_, reply) = self.send(Opcode::Vfs, authenticated_body(session, token, body))?;
        Ok(Self::expect_result(reply)?.payload)
    }

    /// Run a native Guide/voice retrieval search over `Opcode::Retrieval`:
    /// hybrid BM25 + quantized-vector hits with the seam's structured filters.
    pub fn retrieval_search(
        &mut self,
        session: u64,
        token: &[u8],
        request: &crate::retrieval::RetrievalSearchRequest,
    ) -> Result<Vec<crate::retrieval::RetrievalItem>, TransportError> {
        let body = crate::retrieval_wire::encode_retrieval_search(request);
        let (_, reply) = self.send(Opcode::Retrieval, authenticated_body(session, token, &body))?;
        let payload = Self::expect_result(reply)?.payload;
        crate::retrieval_wire::decode_retrieval_reply(&payload)
            .map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Report a power change to the running daemon; returns the resolved
    /// cache policy after the foreground controller resized the adaptive cache
    /// and rewrote its state file.
    pub fn power(
        &mut self,
        session: u64,
        token: &[u8],
        spec: &str,
    ) -> Result<crate::PowerPolicy, TransportError> {
        let body = crate::encode_power_body(spec).map_err(|e| TransportError::Io(e.to_string()))?;
        let (_, reply) = self.send(Opcode::Power, authenticated_body(session, token, &body))?;
        let payload = Self::expect_result(reply)?.payload;
        crate::PowerPolicy::decode(&payload).map_err(|e| TransportError::Io(e.to_string()))
    }

    /// Send one opaque signed peer envelope (JQPEER1 bytes) over the local
    /// socket; the Perl signed-peer proxy is the cross-machine TLS edge.
    pub fn peer_envelope(
        &mut self,
        session: u64,
        token: &[u8],
        envelope: &[u8],
    ) -> Result<Vec<u8>, TransportError> {
        let (_, reply) = self.send(
            Opcode::Peer,
            authenticated_body(session, token, envelope),
        )?;
        Ok(Self::expect_result(reply)?.payload)
    }
}

/// A seed from the OS for session tokens: 8 bytes from the OS CSPRNG
/// (`jawnql_crypto::fill_random`) when available, else time, pid and a stack
/// address mixed with splitmix64. `SessionRegistry::with_os_entropy` draws
/// each token from the CSPRNG directly; this is its fallback and the seed for
/// deterministic tests (`with_seed`, reproducible token values).
pub fn os_seed() -> u64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    fn mix(mut z: u64) -> u64 {
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }
    let mut seed = [0u8; 8];
    if jawnql_crypto::fill_random(&mut seed).is_ok() {
        let value = u64::from_le_bytes(seed);
        if value != 0 {
            return value;
        }
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let pid = std::process::id() as u64;
    let local = 0u8;
    let addr = &local as *const u8 as usize as u64;
    mix(nanos ^ mix(pid) ^ mix(addr))
}

#[cfg(unix)]
pub mod unix {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::{UnixListener, UnixStream};

    /// A bound Unix-domain-socket listener. The socket is owner-only (0600)
    /// and removed on drop.
    #[derive(Debug)]
    pub struct UnixServer {
        listener: UnixListener,
        path: PathBuf,
    }

    impl UnixServer {
        /// Bind `path`, removing a stale socket from a dead daemon first. A
        /// socket a live daemon answers on is refused, never stolen.
        pub fn bind(path: &Path) -> Result<Self, TransportError> {
            if let Some(parent) = path.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent).map_err(io_err)?;
                }
            }
            if path.exists() {
                match UnixStream::connect(path) {
                    Ok(_) => {
                        return Err(TransportError::Io(format!(
                            "socket {} is already in use",
                            path.display()
                        )));
                    }
                    Err(_) => {
                        let _ = fs::remove_file(path);
                    }
                }
            }
            let listener = UnixListener::bind(path).map_err(io_err)?;
            fs::set_permissions(path, fs::Permissions::from_mode(0o600)).map_err(io_err)?;
            Ok(UnixServer {
                listener,
                path: path.to_path_buf(),
            })
        }

        /// The socket path.
        pub fn path(&self) -> &Path {
            &self.path
        }

        /// Block until one client connects.
        pub fn accept(&self) -> Result<UnixStream, TransportError> {
            self.listener.accept().map(|(stream, _)| stream).map_err(io_err)
        }

        /// Serve connections forever over the shared core. Each accepted
        /// connection is served on its own thread with the core locked per
        /// frame, so an idle session never blocks another client (job
        /// 00001353). At most `MAX_CONNECTIONS` clients are served at once;
        /// connections over the cap are closed immediately.
        pub fn serve<H: ServiceHandler + Send>(&self, core: &mut ServiceCore<H>) -> Result<(), TransportError> {
            const MAX_CONNECTIONS: usize = 64;
            let shared = std::sync::Mutex::new(core);
            let active = std::sync::atomic::AtomicUsize::new(0);
            std::thread::scope(|scope| -> Result<(), TransportError> {
                loop {
                    let stream = self.accept()?;
                    if active.fetch_add(1, std::sync::atomic::Ordering::AcqRel) >= MAX_CONNECTIONS {
                        active.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
                        drop(stream);
                        continue;
                    }
                    let shared = &shared;
                    let active = &active;
                    scope.spawn(move || {
                        let _ = serve_connection_shared(stream, shared);
                        active.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
                    });
                }
            })
        }

        /// Serve `connections` connections then return (tests and ops).
        pub fn serve_n<H: ServiceHandler>(
            &self,
            core: &mut ServiceCore<H>,
            connections: usize,
        ) -> Result<(), TransportError> {
            for _ in 0..connections {
                let stream = self.accept()?;
                let _ = serve_connection(stream, core);
            }
            Ok(())
        }
    }

    impl Drop for UnixServer {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.path);
        }
    }

    /// Connect a local client to a daemon socket.
    pub fn connect(path: &Path) -> Result<Client<UnixStream>, TransportError> {
        let stream = UnixStream::connect(path).map_err(io_err)?;
        Ok(Client::new(stream))
    }
}

#[cfg(unix)]
pub use unix::UnixServer;

/// Windows named-pipe transport (same byte-stream framing as the Unix
/// socket). A path that is not already `\\.\pipe\...` maps to
/// `\\.\pipe\jawnqld-<sanitized path>`, so a supervisor on Windows can keep
/// passing the configured socket path unchanged. The pipe uses the default
/// Windows pipe DACL (creator/owner, SYSTEM and Administrators).
#[cfg(windows)]
pub mod windows {
    use super::*;
    use std::ffi::c_void;

    type Handle = *mut c_void;
    const INVALID_HANDLE_VALUE: Handle = -1isize as Handle;
    const PIPE_ACCESS_DUPLEX: u32 = 0x0000_0003;
    const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x0008_0000;
    const PIPE_TYPE_BYTE: u32 = 0x0000_0000;
    const PIPE_READMODE_BYTE: u32 = 0x0000_0000;
    const PIPE_WAIT: u32 = 0x0000_0000;
    const PIPE_UNLIMITED_INSTANCES: u32 = 255;
    const GENERIC_READ: u32 = 0x8000_0000;
    const GENERIC_WRITE: u32 = 0x4000_0000;
    const OPEN_EXISTING: u32 = 3;
    const ERROR_PIPE_CONNECTED: u32 = 535;
    const ERROR_BROKEN_PIPE: u32 = 109;
    const ERROR_NO_DATA: u32 = 232;

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateNamedPipeW(
            name: *const u16,
            open_mode: u32,
            pipe_mode: u32,
            max_instances: u32,
            out_buffer: u32,
            in_buffer: u32,
            timeout: u32,
            sa: *mut c_void,
        ) -> Handle;
        fn ConnectNamedPipe(handle: Handle, overlapped: *mut c_void) -> i32;
        fn CreateFileW(
            name: *const u16,
            access: u32,
            share: u32,
            sa: *mut c_void,
            disposition: u32,
            flags: u32,
            template: Handle,
        ) -> Handle;
        fn ReadFile(
            handle: Handle,
            buffer: *mut u8,
            len: u32,
            read: *mut u32,
            overlapped: *mut c_void,
        ) -> i32;
        fn WriteFile(
            handle: Handle,
            buffer: *const u8,
            len: u32,
            written: *mut u32,
            overlapped: *mut c_void,
        ) -> i32;
        fn CloseHandle(handle: Handle) -> i32;
        fn GetLastError() -> u32;
    }

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain(std::iter::once(0)).collect()
    }

    /// Map a configured socket path (or an explicit `\\.\pipe\...` name) to
    /// the Windows pipe name.
    pub fn pipe_name(path: &Path) -> String {
        let text = path.to_string_lossy();
        if text.starts_with("\\\\.\\pipe\\") {
            return text.into_owned();
        }
        let sanitized: String = text
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                    c
                } else {
                    '-'
                }
            })
            .collect();
        format!("\\\\.\\pipe\\jawnqld-{}", sanitized.trim_matches('-'))
    }

    fn create_pipe(name: &[u16], first: bool) -> Result<Handle, TransportError> {
        let open_mode = PIPE_ACCESS_DUPLEX
            | if first { FILE_FLAG_FIRST_PIPE_INSTANCE } else { 0 };
        let handle = unsafe {
            CreateNamedPipeW(
                name.as_ptr(),
                open_mode,
                PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
                PIPE_UNLIMITED_INSTANCES,
                64 * 1024,
                64 * 1024,
                0,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            let err = unsafe { GetLastError() };
            return Err(TransportError::Io(format!(
                "CreateNamedPipeW failed (error {err})"
            )));
        }
        Ok(handle)
    }

    /// One connected named-pipe instance.
    #[derive(Debug)]
    pub struct PipeStream {
        handle: Handle,
    }

    unsafe impl Send for PipeStream {}

    impl PipeStream {
        fn new(handle: Handle) -> Self {
            PipeStream { handle }
        }
    }

    impl Read for PipeStream {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if buf.is_empty() {
                return Ok(0);
            }
            let len = buf.len().min(u32::MAX as usize) as u32;
            let mut read = 0u32;
            let ok = unsafe {
                ReadFile(
                    self.handle,
                    buf.as_mut_ptr(),
                    len,
                    &mut read,
                    std::ptr::null_mut(),
                )
            };
            if ok != 0 {
                return Ok(read as usize);
            }
            let err = unsafe { GetLastError() };
            if err == ERROR_BROKEN_PIPE || err == ERROR_NO_DATA {
                return Ok(0);
            }
            Err(io::Error::from_raw_os_error(err as i32))
        }
    }

    impl Write for PipeStream {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            if buf.is_empty() {
                return Ok(0);
            }
            let len = buf.len().min(u32::MAX as usize) as u32;
            let mut written = 0u32;
            let ok = unsafe {
                WriteFile(
                    self.handle,
                    buf.as_ptr(),
                    len,
                    &mut written,
                    std::ptr::null_mut(),
                )
            };
            if ok != 0 {
                return Ok(written as usize);
            }
            let err = unsafe { GetLastError() };
            Err(io::Error::from_raw_os_error(err as i32))
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    impl Drop for PipeStream {
        fn drop(&mut self) {
            unsafe {
                CloseHandle(self.handle);
            }
        }
    }

    /// A named-pipe listener that hands out sequential connections.
    #[derive(Debug)]
    pub struct PipeServer {
        path: PathBuf,
        name: Vec<u16>,
        pending: std::sync::Mutex<Option<usize>>,
    }

    impl PipeServer {
        /// Bind the named pipe (first-instance flag refuses a second daemon).
        pub fn bind(path: &Path) -> Result<Self, TransportError> {
            let name = wide(&pipe_name(path));
            let handle = create_pipe(&name, true)?;
            Ok(PipeServer {
                path: path.to_path_buf(),
                name,
                pending: std::sync::Mutex::new(Some(handle as usize)),
            })
        }

        /// The configured path.
        pub fn path(&self) -> &Path {
            &self.path
        }

        /// Block until one client connects.
        pub fn accept(&self) -> Result<PipeStream, TransportError> {
            let mut pending = self
                .pending
                .lock()
                .map_err(|_| TransportError::Io("pipe server lock poisoned".to_string()))?;
            let handle = pending
                .take()
                .map(|h| h as Handle)
                .ok_or_else(|| TransportError::Io("named pipe has no listening instance".to_string()))?;
            let connected = unsafe { ConnectNamedPipe(handle, std::ptr::null_mut()) };
            if connected == 0 {
                let err = unsafe { GetLastError() };
                if err != ERROR_PIPE_CONNECTED {
                    unsafe {
                        CloseHandle(handle);
                    }
                    return Err(TransportError::Io(format!(
                        "ConnectNamedPipe failed (error {err})"
                    )));
                }
            }
            // Prepare the next listening instance for the next accept.
            match create_pipe(&self.name, false) {
                Ok(next) => *pending = Some(next as usize),
                Err(_) => *pending = None,
            }
            Ok(PipeStream::new(handle))
        }

        /// Serve connections forever over the shared core.
        pub fn serve<H: ServiceHandler>(&self, core: &mut ServiceCore<H>) -> Result<(), TransportError> {
            loop {
                let stream = self.accept()?;
                let _ = serve_connection(stream, core);
            }
        }

        /// Serve `connections` connections then return.
        pub fn serve_n<H: ServiceHandler>(
            &self,
            core: &mut ServiceCore<H>,
            connections: usize,
        ) -> Result<(), TransportError> {
            for _ in 0..connections {
                let stream = self.accept()?;
                let _ = serve_connection(stream, core);
            }
            Ok(())
        }
    }

    impl Drop for PipeServer {
        fn drop(&mut self) {
            if let Ok(mut pending) = self.pending.lock() {
                if let Some(h) = pending.take() {
                    unsafe {
                        CloseHandle(h as Handle);
                    }
                }
            }
        }
    }

    /// Connect a local client to the daemon's named pipe.
    pub fn connect(path: &Path) -> Result<Client<PipeStream>, TransportError> {
        let name = wide(&pipe_name(path));
        let handle = unsafe {
            CreateFileW(
                name.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                std::ptr::null_mut(),
                OPEN_EXISTING,
                0,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            let err = unsafe { GetLastError() };
            return Err(TransportError::Io(format!(
                "cannot connect to named pipe {} (error {err})",
                pipe_name(path)
            )));
        }
        Ok(Client::new(PipeStream::new(handle)))
    }
}

#[cfg(windows)]
/// The connected local stream on Windows.
pub type LocalStream = windows::PipeStream;

#[cfg(windows)]
/// A Windows named-pipe listener.
#[derive(Debug)]
pub enum LocalServer {
    /// Named pipe.
    Windows(windows::PipeServer),
}

#[cfg(windows)]
impl LocalServer {
    /// Bind the named pipe.
    pub fn bind(path: &Path) -> Result<Self, TransportError> {
        Ok(LocalServer::Windows(windows::PipeServer::bind(path)?))
    }

    /// The configured path.
    pub fn path(&self) -> &Path {
        match self {
            LocalServer::Windows(server) => server.path(),
        }
    }

    /// Block until one client connects.
    pub fn accept(&self) -> Result<LocalStream, TransportError> {
        match self {
            LocalServer::Windows(server) => server.accept(),
        }
    }

    /// Serve connections forever over the shared core.
    pub fn serve<H: ServiceHandler>(&self, core: &mut ServiceCore<H>) -> Result<(), TransportError> {
        match self {
            LocalServer::Windows(server) => server.serve(core),
        }
    }

    /// Serve `connections` connections then return.
    pub fn serve_n<H: ServiceHandler>(
        &self,
        core: &mut ServiceCore<H>,
        connections: usize,
    ) -> Result<(), TransportError> {
        match self {
            LocalServer::Windows(server) => server.serve_n(core, connections),
        }
    }
}

#[cfg(windows)]
/// Connect a local client to the daemon's named pipe.
pub fn connect(path: &Path) -> Result<Client<LocalStream>, TransportError> {
    windows::connect(path)
}

/// The connected local stream on this platform.
#[cfg(unix)]
pub type LocalStream = std::os::unix::net::UnixStream;

/// A stream placeholder on platforms without a local transport yet.
#[cfg(not(any(unix, windows)))]
#[derive(Debug)]
pub struct UnsupportedStream;

#[cfg(not(any(unix, windows)))]
impl Read for UnsupportedStream {
    fn read(&mut self, _buf: &mut [u8]) -> io::Result<usize> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "no local jawnqld transport on this platform",
        ))
    }
}

#[cfg(not(any(unix, windows)))]
impl Write for UnsupportedStream {
    fn write(&mut self, _buf: &[u8]) -> io::Result<usize> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "no local jawnqld transport on this platform",
        ))
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// The connected local stream on this platform.
#[cfg(not(any(unix, windows)))]
pub type LocalStream = UnsupportedStream;

/// A platform-neutral listener. On Unix this is the Unix-domain socket; on
/// other platforms `bind` reports `SVC_PLATFORM_UNSUPPORTED` until the named
/// pipe transport lands.
#[cfg(unix)]
#[derive(Debug)]
pub enum LocalServer {
    /// Unix-domain socket.
    Unix(unix::UnixServer),
}

#[cfg(unix)]
impl LocalServer {
    /// Bind the local endpoint, removing a stale socket first.
    pub fn bind(path: &Path) -> Result<Self, TransportError> {
        Ok(LocalServer::Unix(unix::UnixServer::bind(path)?))
    }

    /// The endpoint path.
    pub fn path(&self) -> &Path {
        match self {
            LocalServer::Unix(server) => server.path(),
        }
    }

    /// Block until one client connects.
    pub fn accept(&self) -> Result<LocalStream, TransportError> {
        match self {
            LocalServer::Unix(server) => server.accept(),
        }
    }

    /// Serve connections forever over the shared core (concurrent per
    /// connection, core locked per frame; job 00001353).
    pub fn serve<H: ServiceHandler + Send>(&self, core: &mut ServiceCore<H>) -> Result<(), TransportError> {
        match self {
            LocalServer::Unix(server) => server.serve(core),
        }
    }

    /// Serve `connections` connections then return.
    pub fn serve_n<H: ServiceHandler>(
        &self,
        core: &mut ServiceCore<H>,
        connections: usize,
    ) -> Result<(), TransportError> {
        match self {
            LocalServer::Unix(server) => server.serve_n(core, connections),
        }
    }
}

#[cfg(unix)]
/// Connect a local client to the daemon endpoint.
pub fn connect(path: &Path) -> Result<Client<LocalStream>, TransportError> {
    unix::connect(path)
}

#[cfg(not(any(unix, windows)))]
#[derive(Debug)]
pub enum LocalServer {
    /// No local transport implemented on this platform yet.
    Unsupported,
}

#[cfg(not(any(unix, windows)))]
impl LocalServer {
    /// Not implemented on this platform yet.
    pub fn bind(_path: &Path) -> Result<Self, TransportError> {
        Err(TransportError::UnsupportedPlatform(
            "jawnqld local transport is a Unix socket; Windows named-pipe packaging is a later part"
                .to_string(),
        ))
    }

    /// No endpoint.
    pub fn path(&self) -> &Path {
        Path::new("")
    }

    /// Not implemented on this platform yet.
    pub fn accept(&self) -> Result<LocalStream, TransportError> {
        Err(TransportError::UnsupportedPlatform(
            "jawnqld local transport is a Unix socket; Windows named-pipe packaging is a later part"
                .to_string(),
        ))
    }

    /// Not implemented on this platform yet.
    pub fn serve<H: ServiceHandler>(&self, _core: &mut ServiceCore<H>) -> Result<(), TransportError> {
        self.accept().map(|_| ())
    }

    /// Not implemented on this platform yet.
    pub fn serve_n<H: ServiceHandler>(
        &self,
        _core: &mut ServiceCore<H>,
        _connections: usize,
    ) -> Result<(), TransportError> {
        self.accept().map(|_| ())
    }
}

#[cfg(not(any(unix, windows)))]
/// Not implemented on this platform yet.
pub fn connect(_path: &Path) -> Result<Client<LocalStream>, TransportError> {
    Err(TransportError::UnsupportedPlatform(
        "jawnqld local transport is a Unix socket; Windows named-pipe packaging is a later part"
            .to_string(),
    ))
}

/// ServiceError used by the loop when a stream is truncated; kept here so
/// callers see the same error type as the frame codec.
pub fn transport_service_error(error: &TransportError) -> ServiceError {
    ServiceError::Transport(error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::embedded::{encode_get, encode_put, MemoryHandler};
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    #[cfg(unix)]
    fn temp_socket(tag: &str) -> PathBuf {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        std::env::temp_dir().join(format!(
            "jawnql-service-{tag}-{}-{n}-{nanos}.sock",
            std::process::id()
        ))
    }

    #[test]
    fn os_seed_varies_between_calls() {
        let a = os_seed();
        std::thread::sleep(std::time::Duration::from_millis(1));
        let b = os_seed();
        assert_ne!(a, b);
    }

    #[test]
    fn split_error_reads_code_and_message() {
        assert_eq!(
            split_error(b"SVC_UNAUTHORIZED\0bad token"),
            ("SVC_UNAUTHORIZED".to_string(), "bad token".to_string())
        );
        assert_eq!(
            split_error(b"SVC_BAD_FRAME"),
            ("SVC_BAD_FRAME".to_string(), String::new())
        );
    }

    #[cfg(unix)]
    #[test]
    fn idle_connection_does_not_block_a_second_client() {
        let path = temp_socket("concurrent");
        let server = LocalServer::bind(&path).unwrap();
        std::thread::spawn(move || {
            let mut core = ServiceCore::new(MemoryHandler::new(), 99);
            let _ = server.serve(&mut core);
        });
        // The first client connects, gets a session and stays idle (open
        // socket, no further frames).
        let mut idle = connect(&path).unwrap();
        let (sid_a, tok_a) = idle.hello("idle-client").unwrap();
        // The second client is answered while the first session is still open.
        let mut second = connect(&path).unwrap();
        let (sid_b, tok_b) = second.hello("second-client").unwrap();
        assert_ne!(sid_a, sid_b, "each connection gets its own session");
        let status_b = second.status(sid_b, &tok_b).unwrap();
        assert_eq!(status_b.sessions, 2, "both sessions are open at once");
        // The idle client still works afterwards.
        let status_a = idle.status(sid_a, &tok_a).unwrap();
        assert_eq!(status_a.sessions, 2);
        second.bye(sid_b, &tok_b).unwrap();
        idle.bye(sid_a, &tok_a).unwrap();
        let _ = std::fs::remove_file(&path);
    }

    #[cfg(unix)]
    #[test]
    fn unix_socket_round_trip_serves_query_commit_and_status() {
        let path = temp_socket("roundtrip");
        {
            let first = LocalServer::bind(&path).unwrap();
            let metadata = std::fs::metadata(&path).unwrap();
            assert_eq!(metadata.permissions().mode() & 0o777, 0o600, "socket is owner-only");
            // A second bind while the first is live is refused.
            assert!(LocalServer::bind(&path).is_err());
            drop(first);
        }
        let server = LocalServer::bind(&path).unwrap();

        let handle = std::thread::spawn(move || {
            let mut core = ServiceCore::new(MemoryHandler::new(), 99);
            server.serve_n(&mut core, 1).unwrap();
            core.status()
        });

        let mut client = connect(&path).unwrap();
        let (session, token) = client.hello("manager-1").unwrap();
        let cid = client
            .commit(session, &token, &encode_put("people", "p1", b"ada"))
            .unwrap();
        assert_eq!(cid, 1);
        let value = client
            .query(session, &token, &encode_get("people", "p1"))
            .unwrap();
        assert_eq!(
            crate::embedded::decode_value(&value).unwrap(),
            Some(b"ada".to_vec())
        );
        let status = client.status(session, &token).unwrap();
        assert_eq!(status.sessions, 1);
        assert_eq!(status.queries, 1);
        assert_eq!(status.commits, 1);
        client.bye(session, &token).unwrap();
        drop(client);

        let status = handle.join().unwrap();
        assert_eq!(status.queries, 1);
        assert_eq!(status.commits, 1);
        assert_eq!(status.sessions, 0, "bye closed the session");
        assert!(!path.exists(), "the listener removed its socket on drop");
    }

    #[cfg(unix)]
    #[test]
    fn unix_client_online_backup_and_restore() {
        use crate::embedded::{
            decode_backup_report, decode_restore_report, decode_value, encode_put, DurableHandler,
        };
        let dir = temp_socket("online-backup");
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("house.jawnql");
        let sock = dir.join("jawnqld.sock");
        let backup = dir.join("backup.jawnql");
        let restored = dir.join("restored.jawnql");
        let key = [6u8; 32];
        let handler = DurableHandler::open_default(&db, &key).unwrap();
        let server = LocalServer::bind(&sock).unwrap();
        let handle = std::thread::spawn(move || {
            let mut core = ServiceCore::new(handler, 17);
            server.serve_n(&mut core, 1).unwrap();
        });

        let mut client = connect(&sock).unwrap();
        let (session, token) = client.hello("backup-test").unwrap();
        client
            .commit(session, &token, &encode_put("people", "p1", b"ada"))
            .unwrap();
        let report = client
            .backup(session, &token, backup.to_str().unwrap())
            .unwrap();
        let (pages, bytes, snapshot_seq) = decode_backup_report(&report).unwrap();
        assert!(pages >= 2);
        assert!(bytes > 0);
        assert!(snapshot_seq >= 1);
        assert!(backup.exists());

        let report = client
            .restore(
                session,
                &token,
                backup.to_str().unwrap(),
                restored.to_str().unwrap(),
            )
            .unwrap();
        let (rpages, rbytes, verified) = decode_restore_report(&report).unwrap();
        assert!(rpages >= 2);
        assert!(rbytes > 0);
        assert!(verified);
        assert!(restored.exists());

        let err = client
            .restore(
                session,
                &token,
                backup.to_str().unwrap(),
                db.to_str().unwrap(),
            )
            .unwrap_err();
        assert!(err.to_string().contains("SVC_RESTORE_LIVE_DB"), "err: {err}");
        client.bye(session, &token).unwrap();
        drop(client);
        handle.join().unwrap();

        let mut restored_handler = DurableHandler::open_default(&restored, &key).unwrap();
        let value = restored_handler
            .query(&crate::embedded::encode_get("people", "p1"))
            .unwrap();
        assert_eq!(decode_value(&value).unwrap(), Some(b"ada".to_vec()));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn unix_client_queue_enqueue_dequeue_finish() {
        use crate::embedded::DurableHandler;
        use crate::queue::{AssistantRequest, EnqueueRequest, FinishRequest};

        let dir = temp_socket("queue");
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("queue.jawnql");
        let sock = dir.join("jawnqld.sock");
        let handler = DurableHandler::open_default(&db, &[8u8; 32]).unwrap();
        let server = LocalServer::bind(&sock).unwrap();
        let handle = std::thread::spawn(move || {
            let mut core = ServiceCore::new(handler, 23);
            server.serve_n(&mut core, 1).unwrap();
        });

        let mut client = connect(&sock).unwrap();
        let (session, token) = client.hello("minion").unwrap();
        let id = client
            .enqueue(
                session,
                &token,
                &EnqueueRequest {
                    queue: "minion".into(),
                    task: "folders_copy".into(),
                    args: b"[]".to_vec(),
                    retries: 1,
                },
            )
            .unwrap();
        assert_eq!(id, 1);
        client
            .assistant(
                session,
                &token,
                &AssistantRequest {
                    worker: "w1".into(),
                    queue: "minion".into(),
                    state: "idle".into(),
                },
            )
            .unwrap();
        let job = client.dequeue(session, &token, "minion").unwrap().unwrap();
        assert_eq!(job.id, 1);
        assert_eq!(job.task, "folders_copy");
        assert_eq!(job.attempts, 1);
        client
            .finish(
                session,
                &token,
                &FinishRequest { id: 1, ok: true, result: b"done".to_vec() },
            )
            .unwrap();
        assert!(client.dequeue(session, &token, "minion").unwrap().is_none());
        let reply = client
            .ir_query(session, &token, &crate::queue::encode_ir_body(b"plan").unwrap())
            .unwrap_err();
        assert!(reply.to_string().contains("SVC_BAD_FRAME"), "err: {reply}");
        assert!(reply.to_string().contains("not valid JSON"), "err: {reply}");
        client.bye(session, &token).unwrap();
        drop(client);
        handle.join().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn unix_client_sees_remote_error_for_a_bad_token() {
        let path = temp_socket("bad-token");
        let server = LocalServer::bind(&path).unwrap();
        let handle = std::thread::spawn(move || {
            let mut core = ServiceCore::new(MemoryHandler::new(), 5);
            server.serve_n(&mut core, 1).unwrap();
            core.status()
        });
        let mut client = connect(&path).unwrap();
        let (session, _token) = client.hello("intruder").unwrap();
        let err = client
            .query(session, &[0u8; TOKEN_LEN], &encode_get("people", "p1"))
            .unwrap_err();
        assert_eq!(err.code(), "SVC_REMOTE_ERROR");
        assert!(err.to_string().contains("SVC_UNAUTHORIZED"));
        drop(client);
        let status = handle.join().unwrap();
        assert_eq!(status.auth_failures, 1);
    }

    #[cfg(unix)]
    #[test]
    fn unix_client_power_updates_the_foreground_state_file() {
        use crate::embedded::DurableHandler;
        use crate::foreground::{read_state, ForegroundService};
        use crate::policy::{DeviceClass, PowerState};

        let dir = temp_socket("power");
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("power.jawnql");
        let sock = dir.join("jawnqld.sock");
        let state_path = dir.join("jawnqld.state");
        let handler = DurableHandler::open_default(&db, &[4u8; 32]).unwrap();
        let mut service = ForegroundService::new(
            &state_path,
            &db,
            &sock,
            DeviceClass::Leaf,
            PowerState::Mains,
            4242,
            1000,
        );
        service.start().unwrap();
        let server = LocalServer::bind(&sock).unwrap();
        let handle = std::thread::spawn(move || {
            let mut core = ServiceCore::new(handler, 31).with_foreground(service);
            server.serve_n(&mut core, 1).unwrap();
        });

        let mut client = connect(&sock).unwrap();
        let (session, token) = client.hello("power-test").unwrap();
        let policy = client.power(session, &token, "battery:10").unwrap();
        assert_eq!(policy.cache_bytes, 4 * 1024 * 1024);
        assert!(!policy.maintenance_allowed);
        let state = read_state(&state_path).unwrap();
        assert_eq!(state.power, PowerState::Battery(10));
        assert_eq!(state.cache_bytes as u64, policy.cache_bytes);
        client.bye(session, &token).unwrap();
        drop(client);
        handle.join().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
