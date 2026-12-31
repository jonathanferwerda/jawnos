//! Signed peer replication wiring (slice 6 seam, job 836): the optional
//! `peer` feature wraps an existing [`ServiceHandler`] with the
//! `jawnql-repl` [`PeerSyncHandler`] so opcode `Peer=13` frames run the
//! signed JQPEER1 state machine instead of returning `SVC_UNSUPPORTED`.
//!
//! Direction is service -> repl only: `jawnql-service` depends on
//! `jawnql-repl`; the repl crate never depends on the service. The shun
//! gate still runs first in [`ServiceCore`](crate::ServiceCore) before
//! `peer_envelope` is called.

use std::path::Path;

use jawnql_repl::{BatchCodec, PeerSyncHandler, ReplError, SyncKey};

use crate::{HandlerStatus, ServiceError, ServiceHandler};

/// A [`ServiceHandler`] that delegates query/commit/status/backup/restore/
/// queue/ir_query to `inner` and handles `peer_envelope` with a
/// [`PeerSyncHandler`]. A plain handler (`peer` absent) keeps the trait's
/// `SVC_UNSUPPORTED` default for `peer_envelope`.
pub struct PeerHandler<H: ServiceHandler> {
    inner: H,
    peer: Option<PeerSyncHandler>,
}

impl<H: ServiceHandler> PeerHandler<H> {
    /// Wrap `inner` with the signed peer handler for `node`, signing with
    /// `key` and the fast batch codec.
    pub fn new(inner: H, node: &str, key: SyncKey) -> Self {
        Self::with_codec(inner, node, key, BatchCodec::fast())
    }

    /// Wrap `inner` with an explicit batch codec.
    pub fn with_codec(inner: H, node: &str, key: SyncKey, codec: BatchCodec) -> Self {
        PeerHandler {
            inner,
            peer: Some(PeerSyncHandler::new(node, key, codec)),
        }
    }

    /// Wrap `inner` without peer replication (the default `SVC_UNSUPPORTED`).
    pub fn plain(inner: H) -> Self {
        PeerHandler { inner, peer: None }
    }

    /// The wrapped local handler (read-only).
    pub fn inner(&self) -> &H {
        &self.inner
    }

    /// The wrapped local handler (mutable).
    pub fn inner_mut(&mut self) -> &mut H {
        &mut self.inner
    }

    /// Consume the wrapper and return the local handler.
    pub fn into_inner(self) -> H {
        self.inner
    }

    /// The peer replication handler, when enabled.
    pub fn peer(&self) -> Option<&PeerSyncHandler> {
        self.peer.as_ref()
    }

    /// The peer replication handler, when enabled (mutable; tests/durable wiring).
    pub fn peer_mut(&mut self) -> Option<&mut PeerSyncHandler> {
        self.peer.as_mut()
    }
}

impl<H: ServiceHandler> ServiceHandler for PeerHandler<H> {
    fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.query(payload)
    }

    fn commit(&mut self, payload: &[u8]) -> Result<u64, ServiceError> {
        self.inner.commit(payload)
    }

    fn handler_status(&self) -> HandlerStatus {
        self.inner.handler_status()
    }

    fn set_cache_limit(&self, limit_bytes: usize) {
        self.inner.set_cache_limit(limit_bytes);
    }

    fn backup(&mut self, dest: &str) -> Result<Vec<u8>, ServiceError> {
        self.inner.backup(dest)
    }

    fn restore(&mut self, src: &str, dest: &str) -> Result<Vec<u8>, ServiceError> {
        self.inner.restore(src, dest)
    }

    fn queue(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.queue(payload)
    }

    fn ir_query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.ir_query(payload)
    }

    fn jawncode(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.jawncode(payload)
    }

    fn retrieval(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.retrieval(payload)
    }

    fn peer_envelope(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        match self.peer.as_mut() {
            Some(peer) => peer.handle_request(payload).map_err(map_repl_error),
            None => Err(ServiceError::Unsupported(
                "peer sync is not supported by this handler".to_string(),
            )),
        }
    }
}

/// Map a `jawnql-repl` refusal into the service error frame: the message
/// carries the stable `REPL_*` code ahead of the repl error text.
pub fn map_repl_error(error: ReplError) -> ServiceError {
    ServiceError::Handler(format!("{}: {}", error.code(), error))
}

/// Parse a sync key from file bytes: 32 raw bytes, 64 hex characters, or a
/// passphrase/secret text (hashed with SHA-256 by `SyncKey::from_secret`).
pub fn parse_sync_key(bytes: &[u8]) -> Result<SyncKey, String> {
    if bytes.len() == 32 {
        let mut key = [0u8; 32];
        key.copy_from_slice(bytes);
        return Ok(SyncKey::new(key));
    }
    let text = std::str::from_utf8(bytes).map_err(|_| "sync key is not text".to_string())?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err("sync key file is empty".to_string());
    }
    if trimmed.len() == 64 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        let mut key = [0u8; 32];
        for i in 0..32 {
            key[i] = u8::from_str_radix(&trimmed[i * 2..i * 2 + 2], 16)
                .map_err(|_| "sync key hex is invalid".to_string())?;
        }
        return Ok(SyncKey::new(key));
    }
    Ok(SyncKey::from_secret(trimmed.as_bytes()))
}

/// Load a sync key from `path` (see [`parse_sync_key`]).
pub fn load_sync_key(path: &Path) -> Result<SyncKey, String> {
    let bytes =
        std::fs::read(path).map_err(|e| format!("cannot read sync key '{}': {e}", path.display()))?;
    parse_sync_key(&bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_repl::{ChangeKind, ChangeRecord, Hlc, PeerEnvelope, PeerMessageKind};

    #[derive(Default)]
    struct Inner {
        committed: u64,
        backed_up: bool,
        restored: bool,
        queued: bool,
        ir: bool,
    }

    impl ServiceHandler for Inner {
        fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
            Ok(payload.to_vec())
        }
        fn commit(&mut self, _payload: &[u8]) -> Result<u64, ServiceError> {
            self.committed += 1;
            Ok(self.committed)
        }
        fn handler_status(&self) -> HandlerStatus {
            HandlerStatus {
                wal_bytes: 7,
                ..HandlerStatus::default()
            }
        }
        fn backup(&mut self, _dest: &str) -> Result<Vec<u8>, ServiceError> {
            self.backed_up = true;
            Ok(b"backup".to_vec())
        }
        fn restore(&mut self, _src: &str, _dest: &str) -> Result<Vec<u8>, ServiceError> {
            self.restored = true;
            Ok(b"restore".to_vec())
        }
        fn queue(&mut self, _payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
            self.queued = true;
            Ok(b"queue".to_vec())
        }
        fn ir_query(&mut self, _payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
            self.ir = true;
            Ok(b"ir".to_vec())
        }
    }

    fn key() -> SyncKey {
        SyncKey::from_secret(b"house peer credential")
    }

    #[test]
    fn local_operations_delegate_to_the_inner_handler() {
        let mut handler = PeerHandler::new(Inner::default(), "hub", key());
        assert_eq!(handler.query(b"read").unwrap(), b"read");
        assert_eq!(handler.commit(b"write").unwrap(), 1);
        assert_eq!(handler.handler_status().wal_bytes, 7);
        assert_eq!(handler.backup("/tmp/b").unwrap(), b"backup");
        assert_eq!(handler.restore("/tmp/b", "/tmp/d").unwrap(), b"restore");
        assert_eq!(handler.queue(b"q").unwrap(), b"queue");
        assert_eq!(handler.ir_query(b"ir").unwrap(), b"ir");
        let inner = handler.into_inner();
        assert!(inner.backed_up && inner.restored && inner.queued && inner.ir);
    }

    #[test]
    fn plain_wrapper_keeps_peer_unsupported() {
        let mut handler = PeerHandler::plain(Inner::default());
        let err = handler.peer_envelope(b"JQPEER1").unwrap_err();
        assert_eq!(err.code(), "SVC_UNSUPPORTED");
    }

    #[test]
    fn peer_push_and_pull_run_through_the_handler() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut handler = PeerHandler::new(Inner::default(), "hub", key.clone());
        let record = ChangeRecord {
            uuid: "row-1".to_string(),
            revision: 1,
            hlc: Hlc::new(1_800_000_000_000, 0, "leaf"),
            kind: ChangeKind::Upsert,
            payload: b"value".to_vec(),
            origin_time_ms: 1_800_000_000_000,
        };
        let push = PeerEnvelope::push(5, "leaf", "hub", vec![record]);
        let push_bytes = push.encode(&key, &codec).unwrap();
        let reply = handler.peer_envelope(&push_bytes).unwrap();
        let ack = PeerEnvelope::decode(&reply, &key).unwrap();
        assert_eq!(ack.kind, PeerMessageKind::PushAck);
        assert_eq!(ack.batch_id, 5);
        assert_eq!(handler.peer().unwrap().feed().len(), 1);

        let pull = PeerEnvelope::pull(6, "leaf", "hub", 0);
        let pull_bytes = pull.encode(&key, &codec).unwrap();
        let reply = handler.peer_envelope(&pull_bytes).unwrap();
        let pulled = PeerEnvelope::decode(&reply, &key).unwrap();
        assert_eq!(pulled.kind, PeerMessageKind::PullResponse);

        // A tampered envelope is refused with the REPL_BAD_SIGNATURE mapping.
        let mut bad = push_bytes.clone();
        let last = bad.len() - 1;
        bad[last] ^= 0xff;
        let err = handler.peer_envelope(&bad).unwrap_err();
        assert_eq!(err.code(), "SVC_HANDLER_ERROR");
        assert!(err.to_string().contains("REPL_BAD_SIGNATURE"));
    }

    #[test]
    fn worker_handles_peer_opcode_through_service_core() {
        use crate::{authenticated_body, encode_hello, Frame, Opcode, ServiceCore};
        let key = key();
        let codec = BatchCodec::fast();
        let handler = PeerHandler::new(Inner::default(), "hub", key.clone());
        let mut core = ServiceCore::new(handler, 42);
        let hello = core
            .handle(&Frame::new(Opcode::Hello, 1, encode_hello("test")))
            .unwrap();
        let session_id = u64::from_le_bytes(hello.payload[0..8].try_into().unwrap());
        let token = &hello.payload[8..24];
        let push = PeerEnvelope::push(9, "leaf", "hub", Vec::new());
        let body = push.encode(&key, &codec).unwrap();
        let frame = Frame::new(
            Opcode::Peer,
            2,
            authenticated_body(session_id, token, &body),
        );
        let reply = core.handle(&frame).unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(reply.request_id, 2);
    }

    #[test]
    fn sync_key_parsing_accepts_bytes_hex_and_secret() {
        let raw = [7u8; 32];
        assert_eq!(parse_sync_key(&raw).unwrap(), SyncKey::new(raw));
        let hex = "0".repeat(32) + &"1".repeat(32);
        let from_hex = parse_sync_key(hex.as_bytes()).unwrap();
        let mut expected = [0u8; 32];
        expected[16..].fill(0x11);
        assert_eq!(from_hex, SyncKey::new(expected));
        assert_eq!(
            parse_sync_key(b"house peer credential").unwrap(),
            SyncKey::from_secret(b"house peer credential")
        );
        assert!(parse_sync_key(b"   \n").is_err());
    }
}
