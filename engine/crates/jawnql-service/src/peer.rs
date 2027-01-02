//! Signed peer replication wiring (slice 6 seam, job 836): the optional
//! `peer` feature wraps an existing [`ServiceHandler`] with the
//! `jawnql-repl` [`PeerSyncHandler`] so opcode `Peer=13` frames run the
//! signed JQPEER1 state machine instead of returning `SVC_UNSUPPORTED`.
//!
//! Direction is service -> repl only: `jawnql-service` depends on
//! `jawnql-repl`; the repl crate never depends on the service. The shun
//! gate still runs first in [`ServiceCore`](crate::ServiceCore) before
//! `peer_envelope` is called.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use jawnql_repl::{
    BatchCodec, ChangeKind, ChangeRecord, HlcClock, PeerEnvelope, PeerMessageKind, PeerSyncHandler,
    ReplError, SyncKey,
};

use crate::embedded::{decode_request, encode_delete, encode_put, Request};
use crate::{HandlerStatus, ServiceError, ServiceHandler};

/// A [`ServiceHandler`] that delegates query/commit/status/backup/restore/
/// queue/ir_query to `inner` and handles `peer_envelope` with a
/// [`PeerSyncHandler`]. A plain handler (`peer` absent) keeps the trait's
/// `SVC_UNSUPPORTED` default for `peer_envelope`.
pub struct PeerHandler<H: ServiceHandler> {
    inner: H,
    peer: Option<PeerSyncHandler>,
    hlc: HlcClock,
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
            hlc: HlcClock::new(if node.is_empty() { "local" } else { node }),
        }
    }

    /// Wrap `inner` without peer replication (the default `SVC_UNSUPPORTED`).
    pub fn plain(inner: H) -> Self {
        PeerHandler {
            inner,
            peer: None,
            hlc: HlcClock::new("local"),
        }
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

    /// Record a committed row write in the change feed: every `Put`/`Delete`
    /// carries exactly one row, so a local commit becomes one `ChangeRecord`
    /// (`jq1:<hex table>:<hex key>` uuid, the next revision for that row, a
    /// fresh HLC, the value bytes or a tombstone). Internal bookkeeping tables
    /// (the minion queue, the jawncode/retrieval derived indexes and anything
    /// ending in `_meta`) stay out of the feed: they are rebuilt from the
    /// rows, not replicated.
    fn record_commit(&mut self, payload: &[u8]) {
        let Ok(request) = decode_request(payload) else {
            return;
        };
        let (table, key, value) = match request {
            Request::Put { table, key, value } => (table, key, Some(value)),
            Request::Delete { table, key } => (table, key, None),
            _ => return,
        };
        self.record_row_change(crate::RowChange { table, key, value });
    }

    /// Put one written row in the change feed: `jq1:<hex table>:<hex key>`
    /// uuid, the next revision for that row, a fresh HLC, the value bytes or a
    /// tombstone. Internal bookkeeping tables (the minion queue, the
    /// jawncode/retrieval derived indexes and anything ending in `_meta`) stay
    /// out of the feed: they are rebuilt from the rows, not replicated.
    fn record_row_change(&mut self, change: crate::RowChange) {
        let Some(peer) = self.peer.as_mut() else {
            return;
        };
        if !synced_table(&change.table) {
            return;
        }
        let uuid = row_uuid(&change.table, &change.key);
        let revision = peer.feed().max_revision(&uuid) + 1;
        let now_ms = now_ms();
        let (kind, payload) = match change.value {
            Some(bytes) => (ChangeKind::Upsert, bytes),
            None => (ChangeKind::Delete, Vec::new()),
        };
        let record = ChangeRecord {
            uuid,
            revision,
            hlc: self.hlc.tick(now_ms),
            kind,
            payload,
            origin_time_ms: now_ms,
        };
        peer.feed_mut().append(record);
    }

    /// Drain the rows the inner handler wrote since its last call into the feed.
    fn drain_row_changes(&mut self) {
        if self.peer.is_none() {
            return;
        }
        for change in self.inner.take_row_changes() {
            self.record_row_change(change);
        }
    }

    /// Write one applied peer change into the local store as the row it came
    /// from. The record is already in the feed (the inbound push appended it);
    /// this only applies the row so a query on this daemon sees it. A uuid this
    /// service did not mint is skipped, and a store refusal (e.g. a malformed
    /// retrieval row) does not fail the ack - the feed keeps the record and the
    /// next pull replays it.
    fn materialise(&mut self, record: &ChangeRecord) {
        let Some((table, key)) = parse_row_uuid(&record.uuid) else {
            sync_debug(&format!("push record is not a row uuid: {}", record.uuid));
            return;
        };
        let payload = match record.kind {
            ChangeKind::Upsert => encode_put(&table, &key, &record.payload),
            ChangeKind::Delete => encode_delete(&table, &key),
        };
        let outcome = self.inner.commit(&payload);
        // A replicated row is not a new local change: drop the write record the
        // inner handler just noted so the next ir_query does not put it back in
        // the feed as a fresh revision (which would bounce between the peers).
        let _ = self.inner.take_row_changes();
        sync_debug(&format!(
            "materialised {table}/{key} rev={} {}",
            record.revision,
            match outcome {
                Ok(_) => "ok".to_string(),
                Err(error) => format!("failed: {}", error.code()),
            }
        ));
    }
}

impl<H: ServiceHandler> ServiceHandler for PeerHandler<H> {
    fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.query(payload)
    }

    fn commit(&mut self, payload: &[u8]) -> Result<u64, ServiceError> {
        let id = self.inner.commit(payload)?;
        if self.peer.is_some() {
            let changes = self.inner.take_row_changes();
            if changes.is_empty() {
                // A handler that does not track row writes: decode the
                // whole-row Put/Delete body instead.
                self.record_commit(payload);
            } else {
                for change in changes {
                    self.record_row_change(change);
                }
            }
        }
        Ok(id)
    }

    fn ir_query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let reply = self.inner.ir_query(payload)?;
        // SQL writes lower to an IR write plan (or a staged transaction that
        // commits into one): the rows the durable handler applied land in the
        // change feed here, not through commit().
        self.drain_row_changes();
        Ok(reply)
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

    fn jawncode(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.jawncode(payload)
    }

    fn retrieval(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.inner.retrieval(payload)
    }

    fn peer_envelope(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let envelope = match self.peer.as_ref() {
            Some(peer) => peer.open_request(payload).map_err(map_repl_error)?,
            None => {
                return Err(ServiceError::Unsupported(
                    "peer sync is not supported by this handler".to_string(),
                ))
            }
        };
        let reply = match self.peer.as_mut() {
            Some(peer) => peer.handle_request(payload).map_err(map_repl_error)?,
            None => {
                return Err(ServiceError::Unsupported(
                    "peer sync is not supported".to_string(),
                ))
            }
        };
        // A Push is the only inbound request that carries rows: the feed got
        // them via handle_request; write them into the local store too so a
        // query on this daemon sees what a peer replicated.
        if envelope.kind == PeerMessageKind::Push {
            for record in &envelope.records {
                self.materialise(record);
            }
        }
        Ok(reply)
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


// ---- row <-> change-record mapping ---------------------------------------

/// Hex-encode bytes (lower-case) for the row uuid.
fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

fn hex_decode(text: &str) -> Option<Vec<u8>> {
    if text.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(text.len() / 2);
    for pair in text.as_bytes().chunks(2) {
        let hi = (pair[0] as char).to_digit(16)?;
        let lo = (pair[1] as char).to_digit(16)?;
        out.push(((hi << 4) | lo) as u8);
    }
    Some(out)
}

/// The change-feed row identity for one store row: `jq1:<hex table>:<hex key>`.
/// Hex keeps arbitrary key bytes unambiguous (a key may hold the separator) and
/// the uuid round-trips back to the row it names.
pub fn row_uuid(table: &str, key: &str) -> String {
    format!(
        "jq1:{}:{}",
        hex_encode(table.as_bytes()),
        hex_encode(key.as_bytes())
    )
}

/// Parse a [`row_uuid`] back into `(table, key)`; None for any other uuid.
pub fn parse_row_uuid(uuid: &str) -> Option<(String, String)> {
    let rest = uuid.strip_prefix("jq1:")?;
    let (table_hex, key_hex) = rest.split_once(':')?;
    let table = String::from_utf8(hex_decode(table_hex)?).ok()?;
    let key = String::from_utf8(hex_decode(key_hex)?).ok()?;
    Some((table, key))
}

/// Tables that replicate over the peer feed: every house row, but not the
/// minion queue, the derived jawncode/retrieval indexes or any `_meta` row.
fn synced_table(table: &str) -> bool {
    !table.ends_with("_meta")
        && !table.starts_with("jawncode_")
        && !table.starts_with("minion_")
        && !table.starts_with("retrieval_index")
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

// ---- the peer sync driver --------------------------------------------------

/// One peer a daemon pushes its change feed to: the peer's node name and the
/// path of that peer's local jawnqld socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerSyncTarget {
    /// The peer's `--node` name (the envelope's `to`).
    pub name: String,
    /// The peer daemon's local socket path.
    pub socket: PathBuf,
}

impl PeerSyncTarget {
    /// Parse one `--sync-peer NAME=SOCKET` value.
    pub fn parse(text: &str) -> Result<Self, String> {
        let (name, socket) = text
            .split_once('=')
            .ok_or_else(|| format!("sync peer '{text}' must be NAME=SOCKET"))?;
        let name = name.trim();
        let socket = socket.trim();
        if name.is_empty() || socket.is_empty() {
            return Err(format!("sync peer '{text}' must be NAME=SOCKET"));
        }
        Ok(PeerSyncTarget {
            name: name.to_string(),
            socket: PathBuf::from(socket),
        })
    }
}

/// The local daemon's peer sync driver.
///
/// On each [`PeerSyncDriver::tick_with`] it asks its own daemon (over the local
/// socket, opcode `Peer=13`) for the change-feed rows after the cursor kept for
/// a peer, pushes those rows to the peer's daemon as a signed `JQPEER1` Push
/// and advances the cursor when the PushAck arrives. Both halves run over the
/// same signed rail a remote house uses, so the driver holds no shared handler
/// state - only the sync key, the node name and one cursor per peer. A peer
/// that cannot be reached keeps its cursor: the next tick retries the same rows,
/// and the hub replay is idempotent by `(uuid, revision)`.
pub struct PeerSyncDriver {
    node: String,
    local_socket: PathBuf,
    key: SyncKey,
    codec: BatchCodec,
    targets: Vec<PeerSyncTarget>,
    cursors: Vec<u64>,
    batch_id: u64,
}

impl PeerSyncDriver {
    /// A driver for `node` reading its own feed at `local_socket` and pushing
    /// to `targets`.
    pub fn new(node: &str, local_socket: PathBuf, key: SyncKey, targets: Vec<PeerSyncTarget>) -> Self {
        let cursors = vec![0; targets.len()];
        PeerSyncDriver {
            node: node.to_string(),
            local_socket,
            key,
            codec: BatchCodec::fast(),
            targets,
            cursors,
            batch_id: 0,
        }
    }

    /// The per-peer push cursors (the local feed sequence already pushed).
    pub fn cursors(&self) -> &[u64] {
        &self.cursors
    }

    fn next_batch(&mut self) -> u64 {
        self.batch_id += 1;
        self.batch_id
    }

    /// One sync pass over every peer. `round_trip(socket, envelope)` sends one
    /// signed envelope to the jawnqld at `socket` and returns its raw reply;
    /// production binds it to [`send_peer_envelope`], tests to an in-process
    /// handler. Returns the number of records pushed and acked this pass.
    pub fn tick_with<F>(&mut self, mut round_trip: F) -> usize
    where
        F: FnMut(&Path, &[u8]) -> Result<Vec<u8>, String>,
    {
        let mut pushed = 0;
        for index in 0..self.targets.len() {
            let target = self.targets[index].clone();
            let cursor = self.cursors[index];
            let pull_id = self.next_batch();
            let Ok(pull) =
                PeerEnvelope::pull(pull_id, &self.node, &target.name, cursor).encode(&self.key, &self.codec)
            else {
                continue;
            };
            let reply = match round_trip(&self.local_socket, &pull) {
                Ok(reply) => reply,
                Err(error) => {
                    sync_debug(&format!("{} local pull failed: {error}", target.name));
                    continue;
                }
            };
            let envelope = match PeerEnvelope::decode(&reply, &self.key) {
                Ok(envelope) => envelope,
                Err(error) => {
                    sync_debug(&format!("{} local pull reply: {error}", target.name));
                    continue;
                }
            };
            if envelope.kind != PeerMessageKind::PullResponse || envelope.records.is_empty() {
                continue;
            }
            let next_cursor = envelope.cursor;
            let count = envelope.records.len();
            let push_id = self.next_batch();
            let push = PeerEnvelope::push(push_id, &self.node, &target.name, envelope.records);
            let Ok(bytes) = push.encode(&self.key, &self.codec) else {
                continue;
            };
            let ack_bytes = match round_trip(&target.socket, &bytes) {
                Ok(ack_bytes) => ack_bytes,
                Err(error) => {
                    sync_debug(&format!("{} push failed: {error}", target.name));
                    continue;
                }
            };
            let Ok(ack) = PeerEnvelope::decode(&ack_bytes, &self.key) else {
                sync_debug(&format!("{} push reply is not a signed envelope", target.name));
                continue;
            };
            if ack.kind != PeerMessageKind::PushAck || ack.batch_id != push_id {
                sync_debug(&format!("{} push reply is not the ack for {push_id}", target.name));
                continue;
            }
            self.cursors[index] = next_cursor;
            pushed += count;
        }
        pushed
    }
}

/// Print one driver failure to stderr when `JAWNQLD_SYNC_DEBUG` is set: a
/// peer that is down or signs with the wrong key would otherwise fail silently
/// on every tick.
fn sync_debug(line: &str) {
    if std::env::var_os("JAWNQLD_SYNC_DEBUG").is_some() {
        eprintln!("peer-sync: {line}");
    }
}

/// Send one signed peer envelope to the jawnqld listening at `socket` over the
/// local owner-only socket (`Hello`, opcode `Peer=13`, `Bye`) and return the
/// raw reply envelope. This is the production round trip of
/// [`PeerSyncDriver::tick_with`].
pub fn send_peer_envelope(socket: &Path, envelope: &[u8]) -> Result<Vec<u8>, String> {
    let mut client = crate::transport::connect(socket).map_err(|e| e.to_string())?;
    let (session, token) = client.hello("peer-sync").map_err(|e| e.to_string())?;
    let reply = client
        .peer_envelope(session, &token, envelope)
        .map_err(|e| e.to_string())?;
    let _ = client.bye(session, &token);
    Ok(reply)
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
    #[derive(Default)]
    struct Store {
        rows: std::collections::HashMap<(String, String), Vec<u8>>,
    }

    impl ServiceHandler for Store {
        fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
            match decode_request(payload) {
                Ok(Request::Get { table, key }) => {
                    Ok(self.rows.get(&(table, key)).cloned().unwrap_or_default())
                }
                _ => Err(ServiceError::BadFrame("bad get body".to_string())),
            }
        }

        fn commit(&mut self, payload: &[u8]) -> Result<u64, ServiceError> {
            match decode_request(payload)? {
                Request::Put { table, key, value } => {
                    self.rows.insert((table, key), value);
                }
                Request::Delete { table, key } => {
                    self.rows.remove(&(table, key));
                }
                _ => return Err(ServiceError::BadFrame("bad commit body".to_string())),
            }
            Ok(self.rows.len() as u64)
        }

        fn handler_status(&self) -> HandlerStatus {
            HandlerStatus::default()
        }
    }

    #[test]
    fn row_uuid_round_trips_and_refuses_foreign_ids() {
        let uuid = row_uuid("settings", "k:1/2");
        assert!(uuid.starts_with("jq1:"));
        assert_eq!(
            parse_row_uuid(&uuid),
            Some(("settings".to_string(), "k:1/2".to_string()))
        );
        assert_ne!(row_uuid("settings", "k1"), row_uuid("settings", "k2"));
        assert_ne!(row_uuid("settings", "k1"), row_uuid("other", "k1"));
        assert_eq!(parse_row_uuid("row-1"), None);
        assert_eq!(parse_row_uuid("jq1:zz:00"), None);
    }

    #[test]
    fn commit_appends_the_row_change_to_the_feed_once_per_write() {
        let mut handler = PeerHandler::new(Inner::default(), "node-a", key());
        handler.commit(&encode_put("settings", "id-1", b"v1")).unwrap();
        {
            let feed = handler.peer().unwrap().feed();
            assert_eq!(feed.len(), 1);
            let record = feed.current(&row_uuid("settings", "id-1")).unwrap();
            assert_eq!(record.revision, 1);
            assert_eq!(record.kind, ChangeKind::Upsert);
            assert_eq!(record.payload, b"v1");
        }

        handler.commit(&encode_put("settings", "id-1", b"v2")).unwrap();
        handler.commit(&encode_delete("settings", "id-1")).unwrap();
        {
            let feed = handler.peer().unwrap().feed();
            assert_eq!(feed.len(), 3);
            assert_eq!(feed.max_revision(&row_uuid("settings", "id-1")), 3);
            assert_eq!(
                feed.current(&row_uuid("settings", "id-1")).unwrap().kind,
                ChangeKind::Delete
            );
        }

        let before = handler.peer().unwrap().feed().len();
        handler.commit(&encode_put("minion_jobs", "j1", b"job")).unwrap();
        handler.commit(&encode_put("jawncode_index", "r1", b"row")).unwrap();
        handler.commit(&encode_put("settings_meta", "m", b"x")).unwrap();
        assert_eq!(handler.peer().unwrap().feed().len(), before);
    }

    #[test]
    fn an_inbound_push_lands_the_rows_in_the_local_store() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut source = PeerHandler::with_codec(Store::default(), "node-a", key.clone(), codec.clone());
        source.commit(&encode_put("settings", "pos", b"person")).unwrap();
        let records = source.peer().unwrap().feed().records();
        assert_eq!(records.len(), 1);

        let mut target = PeerHandler::with_codec(Store::default(), "node-b", key.clone(), codec.clone());
        let push = PeerEnvelope::push(1, "node-a", "node-b", records);
        let bytes = push.encode(&key, &codec).unwrap();
        let reply = target.peer_envelope(&bytes).unwrap();
        assert_eq!(
            PeerEnvelope::decode(&reply, &key).unwrap().kind,
            PeerMessageKind::PushAck
        );
        assert_eq!(target.peer().unwrap().feed().len(), 1);
        assert_eq!(
            target.inner().rows.get(&("settings".to_string(), "pos".to_string())).unwrap(),
            b"person"
        );

        source.commit(&encode_delete("settings", "pos")).unwrap();
        let records = source.peer().unwrap().feed().records();
        let push = PeerEnvelope::push(2, "node-a", "node-b", records);
        let bytes = push.encode(&key, &codec).unwrap();
        target.peer_envelope(&bytes).unwrap();
        assert!(!target.inner().rows.contains_key(&("settings".to_string(), "pos".to_string())));
    }

    #[test]
    fn the_sync_driver_pushes_a_commit_to_the_peer_and_advances_its_cursor() {
        let key = key();
        let codec = BatchCodec::fast();
        let source = std::cell::RefCell::new(PeerHandler::with_codec(
            Store::default(),
            "node-a",
            key.clone(),
            codec.clone(),
        ));
        let target = std::cell::RefCell::new(PeerHandler::with_codec(
            Store::default(),
            "node-b",
            key.clone(),
            codec.clone(),
        ));
        source
            .borrow_mut()
            .commit(&encode_put("settings", "pos", b"person"))
            .unwrap();

        let mut driver = PeerSyncDriver::new(
            "node-a",
            PathBuf::from("local-a"),
            key.clone(),
            vec![PeerSyncTarget {
                name: "node-b".to_string(),
                socket: PathBuf::from("node-b"),
            }],
        );
        let mut route = |socket: &Path, bytes: &[u8]| -> Result<Vec<u8>, String> {
            if socket == Path::new("local-a") {
                source.borrow_mut().peer_envelope(bytes).map_err(|e| e.to_string())
            } else {
                target.borrow_mut().peer_envelope(bytes).map_err(|e| e.to_string())
            }
        };
        assert_eq!(driver.tick_with(&mut route), 1);
        assert_eq!(driver.cursors(), &[1]);
        assert_eq!(
            target.borrow().inner().rows.get(&("settings".to_string(), "pos".to_string())).unwrap(),
            b"person"
        );
        assert_eq!(driver.tick_with(&mut route), 0, "nothing new after the cursor advanced");
        assert_eq!(driver.cursors(), &[1]);

        target
            .borrow_mut()
            .commit(&encode_put("settings", "mab", b"vendor"))
            .unwrap();
        let mut back = PeerSyncDriver::new(
            "node-b",
            PathBuf::from("local-b"),
            key.clone(),
            vec![PeerSyncTarget {
                name: "node-a".to_string(),
                socket: PathBuf::from("node-a"),
            }],
        );
        let mut route_back = |socket: &Path, bytes: &[u8]| -> Result<Vec<u8>, String> {
            if socket == Path::new("local-b") {
                target.borrow_mut().peer_envelope(bytes).map_err(|e| e.to_string())
            } else {
                source.borrow_mut().peer_envelope(bytes).map_err(|e| e.to_string())
            }
        };
        assert!(back.tick_with(&mut route_back) >= 1);
        assert_eq!(
            source.borrow().inner().rows.get(&("settings".to_string(), "mab".to_string())).unwrap(),
            b"vendor"
        );
    }

    #[test]
    fn sync_peer_target_parses_name_equals_socket() {
        let target = PeerSyncTarget::parse("node-b=/tmp/b.sock").unwrap();
        assert_eq!(target.name, "node-b");
        assert_eq!(target.socket, PathBuf::from("/tmp/b.sock"));
        assert!(PeerSyncTarget::parse("node-b").is_err());
        assert!(PeerSyncTarget::parse("=/tmp/b.sock").is_err());
    }

}
