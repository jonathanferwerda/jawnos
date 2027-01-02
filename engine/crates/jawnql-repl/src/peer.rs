//! Signed peer replication envelopes and the push/pull sync state machine
//! (slice 7 part 2, job 707).
//!
//! The transport is the existing signed peer TLS rail (service slice 6); the
//! replication message itself is a [`PeerEnvelope`] whose canonical bytes
//! (header + compressed record batch) are authenticated with HMAC-SHA256
//! under a shared [`SyncKey`]. A tampered envelope, wrong key or truncated
//! frame fails before any record is applied (`REPL_BAD_SIGNATURE`).
//!
//! * **Push** carries coalesced outbox records; the receiver applies them
//!   idempotently by `(uuid, revision)` and answers **PushAck** with the same
//!   `batch_id`. The sender drops exactly the acked records from its outbox.
//!   A push left without an ack (hub unreachable) is retried after
//!   [`PeerSync::reset_in_flight`]; replay is safe on the hub.
//! * **Pull** carries a feed cursor; the response carries the coalesced
//!   delta since that cursor plus the next cursor. Replaying a response is
//!   idempotent too.

use std::fmt;

use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

use crate::batch::{select_outbox_batch, BatchCodec};
use crate::{AppendOutcome, ChangeFeed, ChangeRecord, Outbox, ReplError};

type HmacSha256 = Hmac<Sha256>;

/// Peer envelope magic: `JQPEER1` + NUL.
pub const PEER_MAGIC: &[u8; 8] = b"JQPEER1\0";
/// HMAC-SHA256 tag length in bytes.
pub const SIGNATURE_LEN: usize = 32;
/// Shared sync key length in bytes.
pub const SYNC_KEY_LEN: usize = 32;

/// The shared key authenticating peer replication envelopes.
#[derive(Clone, PartialEq, Eq)]
pub struct SyncKey([u8; SYNC_KEY_LEN]);

impl SyncKey {
    /// A key from 32 raw bytes.
    pub fn new(bytes: [u8; SYNC_KEY_LEN]) -> Self {
        SyncKey(bytes)
    }

    /// Derive a key from a shared secret (the peer credential) with SHA-256.
    pub fn from_secret(secret: &[u8]) -> Self {
        let digest = Sha256::digest(secret);
        let mut out = [0u8; SYNC_KEY_LEN];
        out.copy_from_slice(&digest);
        SyncKey(out)
    }

    fn sign(&self, data: &[u8]) -> [u8; SIGNATURE_LEN] {
        let mut mac =
            HmacSha256::new_from_slice(&self.0).expect("HMAC accepts a key of any length");
        mac.update(data);
        let tag = mac.finalize().into_bytes();
        let mut out = [0u8; SIGNATURE_LEN];
        out.copy_from_slice(&tag);
        out
    }

    fn verify(&self, data: &[u8], signature: &[u8]) -> bool {
        let Ok(mut mac) = HmacSha256::new_from_slice(&self.0) else {
            return false;
        };
        mac.update(data);
        mac.verify_slice(signature).is_ok()
    }
}

impl fmt::Debug for SyncKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("SyncKey(<redacted>)")
    }
}

/// Which peer replication message this envelope is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerMessageKind {
    /// Leaf → hub: a batch of coalesced outbox records.
    Push = 1,
    /// Hub → leaf: the push with `batch_id` was applied.
    PushAck = 2,
    /// Leaf → hub: give me the feed after `cursor`.
    Pull = 3,
    /// Hub → leaf: records (delta) and the next cursor.
    PullResponse = 4,
}

impl PeerMessageKind {
    /// Stable wire tag.
    pub fn tag(self) -> u8 {
        self as u8
    }

    fn from_tag(tag: u8) -> Option<Self> {
        match tag {
            1 => Some(PeerMessageKind::Push),
            2 => Some(PeerMessageKind::PushAck),
            3 => Some(PeerMessageKind::Pull),
            4 => Some(PeerMessageKind::PullResponse),
            _ => None,
        }
    }
}

/// One signed replication message. `records` is empty for PushAck/Pull.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerEnvelope {
    /// Message kind.
    pub kind: PeerMessageKind,
    /// Correlation id: push batch id / pull request id.
    pub batch_id: u64,
    /// Pull cursor (request cursor or response next cursor).
    pub cursor: u64,
    /// Sending node.
    pub from: String,
    /// Receiving node.
    pub to: String,
    /// Records carried by Push or PullResponse.
    pub records: Vec<ChangeRecord>,
}

impl PeerEnvelope {
    /// A push of coalesced records.
    pub fn push(batch_id: u64, from: &str, to: &str, records: Vec<ChangeRecord>) -> Self {
        PeerEnvelope {
            kind: PeerMessageKind::Push,
            batch_id,
            cursor: 0,
            from: from.to_string(),
            to: to.to_string(),
            records,
        }
    }

    /// An acknowledgement of push `batch_id`.
    pub fn push_ack(batch_id: u64, from: &str, to: &str) -> Self {
        PeerEnvelope {
            kind: PeerMessageKind::PushAck,
            batch_id,
            cursor: 0,
            from: from.to_string(),
            to: to.to_string(),
            records: Vec::new(),
        }
    }

    /// A pull request after `cursor`.
    pub fn pull(batch_id: u64, from: &str, to: &str, cursor: u64) -> Self {
        PeerEnvelope {
            kind: PeerMessageKind::Pull,
            batch_id,
            cursor,
            from: from.to_string(),
            to: to.to_string(),
            records: Vec::new(),
        }
    }

    /// A pull response carrying the delta and the next cursor.
    pub fn pull_response(
        batch_id: u64,
        from: &str,
        to: &str,
        cursor: u64,
        records: Vec<ChangeRecord>,
    ) -> Self {
        PeerEnvelope {
            kind: PeerMessageKind::PullResponse,
            batch_id,
            cursor,
            from: from.to_string(),
            to: to.to_string(),
            records,
        }
    }

    /// Encode and sign the envelope with `key`, compressing the records batch
    /// with `codec`.
    pub fn encode(&self, key: &SyncKey, codec: &BatchCodec) -> Result<Vec<u8>, ReplError> {
        let mut body = Vec::new();
        body.extend_from_slice(PEER_MAGIC);
        body.push(self.kind.tag());
        body.extend_from_slice(&self.batch_id.to_le_bytes());
        body.extend_from_slice(&self.cursor.to_le_bytes());
        write_string(&mut body, &self.from);
        write_string(&mut body, &self.to);
        let batch = crate::encode_batch(&self.records, codec)?;
        body.extend_from_slice(&(batch.len() as u32).to_le_bytes());
        body.extend_from_slice(&batch);
        let signature = key.sign(&body);
        body.extend_from_slice(&signature);
        Ok(body)
    }

    /// Verify the signature and decode the envelope. Any tampering fails with
    /// `REPL_BAD_SIGNATURE`; malformed but correctly signed content is
    /// `REPL_BAD_BATCH`.
    pub fn decode(bytes: &[u8], key: &SyncKey) -> Result<Self, ReplError> {
        let body_len = bytes.len().checked_sub(SIGNATURE_LEN).ok_or(ReplError::BadSignature)?;
        let (body, signature) = bytes.split_at(body_len);
        if !key.verify(body, signature) {
            return Err(ReplError::BadSignature);
        }
        if body.get(..PEER_MAGIC.len()) != Some(PEER_MAGIC.as_slice()) {
            return Err(ReplError::BadBatch("bad peer envelope magic".to_string()));
        }
        let mut pos = PEER_MAGIC.len();
        let kind_tag = *body
            .get(pos)
            .ok_or_else(|| ReplError::BadBatch("truncated peer envelope".to_string()))?;
        pos += 1;
        let kind = PeerMessageKind::from_tag(kind_tag)
            .ok_or_else(|| ReplError::BadBatch("unknown peer message kind".to_string()))?;
        let batch_id = read_u64(body, &mut pos)?;
        let cursor = read_u64(body, &mut pos)?;
        let from = read_string(body, &mut pos)?;
        let to = read_string(body, &mut pos)?;
        let batch_len = crate::read_u32(body, &mut pos)? as usize;
        let batch = body
            .get(pos..pos.saturating_add(batch_len))
            .ok_or_else(|| ReplError::BadBatch("truncated peer batch".to_string()))?;
        pos = pos.saturating_add(batch_len);
        if pos != body.len() {
            return Err(ReplError::BadBatch(
                "trailing bytes in peer envelope".to_string(),
            ));
        }
        let records = crate::decode_batch(batch)?;
        Ok(PeerEnvelope {
            kind,
            batch_id,
            cursor,
            from,
            to,
            records,
        })
    }
}

fn write_string(buf: &mut Vec<u8>, value: &str) {
    buf.extend_from_slice(&(value.len() as u32).to_le_bytes());
    buf.extend_from_slice(value.as_bytes());
}

fn read_u64(bytes: &[u8], pos: &mut usize) -> Result<u64, ReplError> {
    let raw = bytes
        .get(*pos..*pos + 8)
        .ok_or_else(|| ReplError::BadBatch("truncated peer envelope".to_string()))?;
    *pos += 8;
    Ok(u64::from_le_bytes(raw.try_into().expect("8 bytes")))
}

fn read_string(bytes: &[u8], pos: &mut usize) -> Result<String, ReplError> {
    let len = crate::read_u32(bytes, pos)? as usize;
    let raw = crate::take_bytes(bytes, pos, len)
        .map_err(|_| ReplError::BadBatch("truncated peer string".to_string()))?;
    String::from_utf8(raw.to_vec())
        .map_err(|_| ReplError::BadBatch("peer string is not utf-8".to_string()))
}

/// The outcome of applying a batch to a feed, with the cursor carried by the
/// envelope.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PushAck {
    /// New current records.
    pub applied: usize,
    /// New history records that lost LWW to a newer winner.
    pub superseded: usize,
    /// Exact replays already in the feed.
    pub duplicates: usize,
    /// Same-revision forks recorded as conflicts.
    pub conflicts: usize,
    /// Cursor carried by the envelope (push: 0; pull response: next cursor).
    pub cursor: u64,
}

impl PushAck {
    /// Records processed in total.
    pub fn total(&self) -> usize {
        self.applied + self.superseded + self.duplicates + self.conflicts
    }
}

/// A push sent and awaiting its acknowledgement.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InFlightPush {
    /// Correlation id echoed in the PushAck.
    pub batch_id: u64,
    /// The records carried; dropped from the outbox on ack.
    pub records: Vec<ChangeRecord>,
    /// When the push was built (milliseconds).
    pub sent_at_ms: i64,
}

/// Counters for the sync loop and `jawnql status`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SyncStats {
    /// Pushes built.
    pub pushes: u64,
    /// PushAck envelopes matched to an in-flight push.
    pub push_acks: u64,
    /// Pull requests built.
    pub pulls: u64,
    /// Pull responses built.
    pub pull_responses: u64,
    /// Records applied as new current winners.
    pub applied: u64,
    /// Records kept as superseded history.
    pub superseded: u64,
    /// Idempotent replay records.
    pub duplicates: u64,
    /// Same-revision conflicts recorded.
    pub conflicts: u64,
    /// Outbox entries dropped after acknowledgement.
    pub outbox_acked: u64,
}

/// The peer replication state machine for one node.
#[derive(Debug, Default)]
pub struct PeerSync {
    node: String,
    next_batch_id: u64,
    in_flight: Option<InFlightPush>,
    stats: SyncStats,
}

impl PeerSync {
    /// A sync state machine for `node`.
    pub fn new(node: &str) -> Self {
        PeerSync {
            node: node.to_string(),
            next_batch_id: 0,
            in_flight: None,
            stats: SyncStats::default(),
        }
    }

    /// This node's name.
    pub fn node(&self) -> &str {
        &self.node
    }

    /// The unacknowledged push, if any.
    pub fn in_flight(&self) -> Option<&InFlightPush> {
        self.in_flight.as_ref()
    }

    /// Sync counters.
    pub fn stats(&self) -> &SyncStats {
        &self.stats
    }

    /// Forget the in-flight push so it can be retried (hub unreachable or
    /// timed out). The outbox still holds the records; hub replay is idempotent.
    pub fn reset_in_flight(&mut self) -> Option<InFlightPush> {
        self.in_flight.take()
    }

    /// Build the next push envelope from the outbox. Returns `None` when the
    /// outbox is empty or a push is already awaiting its ack.
    pub fn build_push(
        &mut self,
        outbox: &Outbox,
        key: &SyncKey,
        to: &str,
        max_records: usize,
        max_bytes: usize,
        codec: &BatchCodec,
        now_ms: i64,
    ) -> Result<Option<Vec<u8>>, ReplError> {
        if self.in_flight.is_some() {
            return Ok(None);
        }
        let chosen = select_outbox_batch(outbox, max_records, max_bytes);
        if chosen.is_empty() {
            return Ok(None);
        }
        self.next_batch_id += 1;
        let batch_id = self.next_batch_id;
        let envelope = PeerEnvelope::push(batch_id, &self.node, to, chosen.clone());
        let bytes = envelope.encode(key, codec)?;
        self.in_flight = Some(InFlightPush {
            batch_id,
            records: chosen,
            sent_at_ms: now_ms,
        });
        self.stats.pushes += 1;
        Ok(Some(bytes))
    }

    /// Handle an incoming PushAck: when it matches the in-flight push, drop
    /// the acknowledged records from the outbox and clear the in-flight push.
    /// Returns the number of outbox records dropped.
    pub fn handle_push_ack(&mut self, outbox: &mut Outbox, ack: &PeerEnvelope) -> usize {
        if ack.kind != PeerMessageKind::PushAck {
            return 0;
        }
        let Some(in_flight) = &self.in_flight else {
            return 0;
        };
        if in_flight.batch_id != ack.batch_id {
            return 0;
        }
        let records = in_flight.records.clone();
        let dropped = outbox.ack_records(&records);
        self.in_flight = None;
        self.stats.push_acks += 1;
        self.stats.outbox_acked += dropped as u64;
        dropped
    }

    /// Build a pull request envelope asking for the feed after `cursor`.
    pub fn build_pull(
        &mut self,
        to: &str,
        cursor: u64,
        key: &SyncKey,
        codec: &BatchCodec,
    ) -> Result<Vec<u8>, ReplError> {
        self.next_batch_id += 1;
        let envelope = PeerEnvelope::pull(self.next_batch_id, &self.node, to, cursor);
        self.stats.pulls += 1;
        envelope.encode(key, codec)
    }

    /// Answer a pull request from `feed`: `limit` feed rows after the
    /// request's cursor, coalesced per uuid when `coalesce` is set. Returns
    /// the encoded response and the next cursor.
    pub fn respond_pull(
        &mut self,
        feed: &ChangeFeed,
        request: &PeerEnvelope,
        limit: usize,
        coalesce: bool,
        key: &SyncKey,
        codec: &BatchCodec,
    ) -> Result<(Vec<u8>, u64), ReplError> {
        if request.kind != PeerMessageKind::Pull {
            return Err(ReplError::BadBatch("not a pull request".to_string()));
        }
        let (records, cursor) = if coalesce {
            feed.pull_coalesced(request.cursor, limit)
        } else {
            feed.pull(request.cursor, limit)
        };
        let envelope = PeerEnvelope::pull_response(
            request.batch_id,
            &self.node,
            &request.from,
            cursor,
            records,
        );
        self.stats.pull_responses += 1;
        let bytes = envelope.encode(key, codec)?;
        Ok((bytes, cursor))
    }

    /// Apply a Push envelope to the hub feed idempotently by `(uuid,
    /// revision)` and return the outcome counts for its ack.
    pub fn apply_push(&mut self, feed: &mut ChangeFeed, envelope: &PeerEnvelope) -> PushAck {
        let ack = apply_records(feed, envelope);
        self.record_ack(&ack);
        ack
    }

    /// Apply a PullResponse envelope to the leaf feed idempotently; the
    /// envelope's cursor is the next pull cursor.
    pub fn apply_pull_response(&mut self, feed: &mut ChangeFeed, envelope: &PeerEnvelope) -> PushAck {
        let ack = apply_records(feed, envelope);
        self.record_ack(&ack);
        ack
    }

    fn record_ack(&mut self, ack: &PushAck) {
        self.stats.applied += ack.applied as u64;
        self.stats.superseded += ack.superseded as u64;
        self.stats.duplicates += ack.duplicates as u64;
        self.stats.conflicts += ack.conflicts as u64;
    }
}

fn apply_records(feed: &mut ChangeFeed, envelope: &PeerEnvelope) -> PushAck {
    let outcomes = feed.append_batch(&envelope.records);
    let mut ack = PushAck {
        cursor: envelope.cursor,
        ..PushAck::default()
    };
    for outcome in outcomes {
        match outcome {
            AppendOutcome::Applied => ack.applied += 1,
            AppendOutcome::Superseded => ack.superseded += 1,
            AppendOutcome::Duplicate => ack.duplicates += 1,
            AppendOutcome::Conflict => ack.conflicts += 1,
        }
    }
    ack
}

/// Default maximum records answered in one pull response when the daemon
/// does not supply a limit. The service frame caps a payload at 16 MiB;
/// the feed coalesces per uuid and oversized feed/outbox data stays in the
/// durable segments, so v1 never chunks an envelope (rail A, slice 7).
pub const DEFAULT_PULL_LIMIT: usize = 512;

/// The local node's peer-replication handler: the transport-agnostic seam
/// behind jawnqld's `ServiceHandler::peer_envelope` (opcode `Peer=13`,
/// rail A).
///
/// jawnql-service is local-only (owner-only Unix socket / named pipe, Hello
/// session token); the house signed peer connection (`remote_machine`
/// signatorial, port 8022, key auth) is the cross-machine TLS edge and the
/// Perl sync/peer process proxies raw frames to each peer's local jawnqld.
/// The service forwards the opaque JQPEER1 request body to
/// [`PeerSyncHandler::handle_request`] and returns its reply bytes; it never
/// parses the envelope, sees the HMAC or holds the [`SyncKey`].
///
/// The handler owns the local [`PeerSync`] state machine, the hub
/// [`ChangeFeed`] that inbound pushes apply to and pulls read from, and the
/// signing key/codec. The initiating (leaf) side builds requests with
/// [`PeerSync::build_push`] / [`PeerSync::build_pull`], sends the bytes over
/// the rail (`Client::peer_envelope` in the daemon, or the Perl TLS proxy),
/// and routes the reply through [`handle_peer_reply`].
pub struct PeerSyncHandler {
    sync: PeerSync,
    feed: ChangeFeed,
    key: SyncKey,
    codec: BatchCodec,
    pull_limit: usize,
    pull_coalesce: bool,
}

impl PeerSyncHandler {
    /// A handler for `node` over an empty in-memory feed. Durable feed/outbox
    /// wiring onto the encrypted page layer is slice 7 part 2 (Fran).
    pub fn new(node: &str, key: SyncKey, codec: BatchCodec) -> Self {
        PeerSyncHandler {
            sync: PeerSync::new(node),
            feed: ChangeFeed::new(),
            key,
            codec,
            pull_limit: DEFAULT_PULL_LIMIT,
            pull_coalesce: true,
        }
    }

    /// Override the pull response record limit and per-uuid coalescing.
    pub fn with_pull(mut self, limit: usize, coalesce: bool) -> Self {
        self.pull_limit = limit.max(1);
        self.pull_coalesce = coalesce;
        self
    }

    /// The replication state machine (node, stats, in-flight push).
    pub fn sync(&self) -> &PeerSync {
        &self.sync
    }

    /// Mutable access to the state machine (e.g. `reset_in_flight`).
    pub fn sync_mut(&mut self) -> &mut PeerSync {
        &mut self.sync
    }

    /// The local feed inbound peers apply to and pull from.
    pub fn feed(&self) -> &ChangeFeed {
        &self.feed
    }

    /// Mutable access to the local feed (tests and durable/page wiring).
    pub fn feed_mut(&mut self) -> &mut ChangeFeed {
        &mut self.feed
    }

    /// Verify and decode one inbound peer request payload without applying it.
    /// The service's `PeerHandler` reads the records of an applied Push this
    /// way so it can materialise the rows into the local store beside the feed
    /// append. A bad signature or a truncated frame is refused exactly as in
    /// [`PeerSyncHandler::handle_request`] (`REPL_BAD_SIGNATURE` /
    /// `REPL_BAD_BATCH`).
    pub fn open_request(&self, payload: &[u8]) -> Result<PeerEnvelope, ReplError> {
        PeerEnvelope::decode(payload, &self.key)
    }

    /// Process one inbound peer request payload (the raw body of an opcode
    /// `Peer=13` frame) and return the signed reply payload (a PushAck or
    /// PullResponse). A bad signature or truncated frame fails before any
    /// record is applied (`REPL_BAD_SIGNATURE` / `REPL_BAD_BATCH`); a response
    /// kind delivered as an inbound request is a protocol error.
    ///
    /// This is the exact byte-in/byte-out shape the daemon wires to
    /// `ServiceHandler::peer_envelope`; the service maps the returned
    /// [`ReplError`] into its frame error (`ServiceError`).
    pub fn handle_request(&mut self, payload: &[u8]) -> Result<Vec<u8>, ReplError> {
        let envelope = PeerEnvelope::decode(payload, &self.key)?;
        match envelope.kind {
            PeerMessageKind::Push => {
                // Counts are recorded in the hub stats; the wire PushAck
                // carries only the correlated batch id and node names.
                let _counts = self.sync.apply_push(&mut self.feed, &envelope);
                let ack = PeerEnvelope::push_ack(
                    envelope.batch_id,
                    self.sync.node(),
                    &envelope.from,
                );
                ack.encode(&self.key, &self.codec)
            }
            PeerMessageKind::Pull => {
                let (bytes, _cursor) = self.sync.respond_pull(
                    &self.feed,
                    &envelope,
                    self.pull_limit,
                    self.pull_coalesce,
                    &self.key,
                    &self.codec,
                )?;
                Ok(bytes)
            }
            PeerMessageKind::PushAck | PeerMessageKind::PullResponse => {
                Err(ReplError::BadBatch(
                    "peer request carried a response message; replies belong to handle_peer_reply"
                        .to_string(),
                ))
            }
        }
    }
}

/// The outcome of processing a rail reply on the initiating (leaf) side.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PeerReply {
    /// A PushAck matched the in-flight push and drained `dropped` outbox
    /// records.
    PushAck {
        /// Correlated push batch id.
        batch_id: u64,
        /// Outbox records dropped after the acknowledgement.
        dropped: usize,
    },
    /// A PullResponse was applied to the leaf feed; `applied` carries the
    /// idempotent apply counts and the next pull cursor.
    PullResponse {
        /// Apply counts (applied/superseded/duplicates/conflicts + cursor).
        applied: PushAck,
    },
}

/// Verify, decode and route a raw JQPEER1 reply returned by the peer rail
/// (the response body of `Client::peer_envelope`, or the Perl TLS proxy) on
/// the initiating leaf: a PushAck drains the matching outbox push, a
/// PullResponse applies to the leaf feed. A request kind in a reply is a
/// protocol error. The request bytes come from [`PeerSync::build_push`] /
/// [`PeerSync::build_pull`]; the actual send is the service/daemon seam.
pub fn handle_peer_reply(
    sync: &mut PeerSync,
    outbox: &mut Outbox,
    leaf_feed: &mut ChangeFeed,
    key: &SyncKey,
    payload: &[u8],
) -> Result<PeerReply, ReplError> {
    let envelope = PeerEnvelope::decode(payload, key)?;
    match envelope.kind {
        PeerMessageKind::PushAck => {
            let dropped = sync.handle_push_ack(outbox, &envelope);
            Ok(PeerReply::PushAck {
                batch_id: envelope.batch_id,
                dropped,
            })
        }
        PeerMessageKind::PullResponse => {
            let applied = sync.apply_pull_response(leaf_feed, &envelope);
            Ok(PeerReply::PullResponse { applied })
        }
        PeerMessageKind::Push | PeerMessageKind::Pull => Err(ReplError::BadBatch(
            "peer reply carried a request message; requests are built by build_push/build_pull"
                .to_string(),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChangeKind, Hlc};

    fn rec(uuid: &str, revision: u64, ms: i64, payload: &str) -> ChangeRecord {
        ChangeRecord {
            uuid: uuid.to_string(),
            revision,
            hlc: Hlc::new(ms, 0, "leaf-a"),
            kind: ChangeKind::Upsert,
            payload: payload.as_bytes().to_vec(),
            origin_time_ms: ms,
        }
    }

    fn del(uuid: &str, revision: u64, ms: i64) -> ChangeRecord {
        ChangeRecord {
            kind: ChangeKind::Delete,
            payload: Vec::new(),
            ..rec(uuid, revision, ms, "")
        }
    }

    fn key() -> SyncKey {
        SyncKey::from_secret(b"house peer credential")
    }

    #[test]
    fn signed_envelope_round_trip_and_tamper() {
        let key = key();
        let wrong = SyncKey::from_secret(b"another credential");
        let envelope = PeerEnvelope::push(
            7,
            "leaf-a",
            "hub",
            vec![rec("u1", 1, 100, &"payload ".repeat(40))],
        );
        let bytes = envelope.encode(&key, &BatchCodec::fast()).unwrap();
        assert_eq!(PeerEnvelope::decode(&bytes, &key).unwrap(), envelope);
        assert_eq!(
            PeerEnvelope::decode(&bytes, &wrong).unwrap_err().code(),
            "REPL_BAD_SIGNATURE"
        );
        let mut tampered = bytes.clone();
        let mid = tampered.len() / 2;
        tampered[mid] ^= 0x01;
        assert_eq!(
            PeerEnvelope::decode(&tampered, &key).unwrap_err().code(),
            "REPL_BAD_SIGNATURE"
        );
        assert_eq!(
            PeerEnvelope::decode(&bytes[..10], &key).unwrap_err().code(),
            "REPL_BAD_SIGNATURE"
        );
        assert!(!format!("{:?}", key).contains("house"));
    }

    #[test]
    fn push_ack_drains_outbox_and_replay_is_idempotent() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut outbox = Outbox::new();
        outbox.append(rec("u1", 1, 100, "v1"));
        outbox.append(rec("u2", 1, 100, "x"));
        let mut leaf = PeerSync::new("leaf-a");
        let mut hub = PeerSync::new("hub");
        let mut hub_feed = ChangeFeed::new();

        let push_bytes = leaf
            .build_push(&outbox, &key, "hub", 10, 1 << 20, &codec, 1000)
            .unwrap()
            .expect("a push is built");
        let push = PeerEnvelope::decode(&push_bytes, &key).unwrap();
        assert_eq!(push.kind, PeerMessageKind::Push);
        assert_eq!(push.records.len(), 2);

        let ack = hub.apply_push(&mut hub_feed, &push);
        assert_eq!((ack.applied, ack.duplicates, ack.conflicts), (2, 0, 0));
        assert_eq!(hub_feed.get("u1").unwrap().payload, b"v1");

        // Replaying the same push is idempotent.
        let replay = hub.apply_push(&mut hub_feed, &push);
        assert_eq!((replay.applied, replay.duplicates), (0, 2));
        assert_eq!(hub_feed.len(), 2);

        let ack_env = PeerEnvelope::push_ack(push.batch_id, "hub", "leaf-a");
        let ack_bytes = ack_env.encode(&key, &codec).unwrap();
        let decoded_ack = PeerEnvelope::decode(&ack_bytes, &key).unwrap();
        let dropped = leaf.handle_push_ack(&mut outbox, &decoded_ack);
        assert_eq!(dropped, 2);
        assert!(outbox.is_empty());
        assert!(leaf.in_flight().is_none());
        assert_eq!(leaf.stats().push_acks, 1);
        assert_eq!(leaf.stats().outbox_acked, 2);

        // A duplicate ack changes nothing.
        assert_eq!(leaf.handle_push_ack(&mut outbox, &decoded_ack), 0);
    }

    #[test]
    fn hub_unreachable_retries_without_losing_or_duplicating() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut outbox = Outbox::new();
        outbox.append(rec("u1", 1, 100, "created offline"));
        let mut leaf = PeerSync::new("leaf-a");
        let mut hub = PeerSync::new("hub");
        let mut hub_feed = ChangeFeed::new();

        let first = leaf
            .build_push(&outbox, &key, "hub", 10, 1 << 20, &codec, 1000)
            .unwrap()
            .expect("push built");
        assert!(leaf
            .build_push(&outbox, &key, "hub", 10, 1 << 20, &codec, 1100)
            .unwrap()
            .is_none(), "one push in flight at a time");
        // The push reached the hub, but the ack never made it back.
        let push = PeerEnvelope::decode(&first, &key).unwrap();
        assert_eq!(hub.apply_push(&mut hub_feed, &push).applied, 1);
        leaf.reset_in_flight();
        assert_eq!(outbox.pending(), 1, "outbox keeps the record until acked");

        // Retry after reconnect: the hub sees an idempotent replay.
        let retry = leaf
            .build_push(&outbox, &key, "hub", 10, 1 << 20, &codec, 2000)
            .unwrap()
            .expect("retry built");
        let retry_env = PeerEnvelope::decode(&retry, &key).unwrap();
        let replay = hub.apply_push(&mut hub_feed, &retry_env);
        assert_eq!((replay.applied, replay.duplicates), (0, 1));
        assert_eq!(hub_feed.len(), 1);
        let ack_env = PeerEnvelope::decode(
            &PeerEnvelope::push_ack(retry_env.batch_id, "hub", "leaf-a")
                .encode(&key, &codec)
                .unwrap(),
            &key,
        )
        .unwrap();
        assert_eq!(leaf.handle_push_ack(&mut outbox, &ack_env), 1);
        assert!(outbox.is_empty());
    }

    #[test]
    fn coalesced_pull_cursor_and_idempotent_apply() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut hub_feed = ChangeFeed::new();
        hub_feed.append(rec("u1", 1, 100, "v1"));
        hub_feed.append(rec("u1", 2, 200, "v2"));
        hub_feed.append(rec("u2", 1, 150, "x"));
        hub_feed.append(rec("u1", 3, 300, "v3"));
        hub_feed.append(del("u2", 2, 260));

        let mut leaf = PeerSync::new("leaf-a");
        let mut hub = PeerSync::new("hub");
        let mut leaf_feed = ChangeFeed::new();

        let pull_req = PeerEnvelope::decode(
            &leaf.build_pull("hub", 0, &key, &codec).unwrap(),
            &key,
        )
        .unwrap();
        let (resp_bytes, cursor) = hub
            .respond_pull(&hub_feed, &pull_req, 10, true, &key, &codec)
            .unwrap();
        assert_eq!(cursor, 5);
        let response = PeerEnvelope::decode(&resp_bytes, &key).unwrap();
        assert_eq!(response.kind, PeerMessageKind::PullResponse);
        assert_eq!(response.cursor, 5);
        assert_eq!(response.records.len(), 2, "coalesced per uuid");
        let u1 = response.records.iter().find(|r| r.uuid == "u1").unwrap();
        assert_eq!(u1.revision, 3);
        let u2 = response.records.iter().find(|r| r.uuid == "u2").unwrap();
        assert!(u2.is_delete());

        let ack = leaf.apply_pull_response(&mut leaf_feed, &response);
        assert_eq!((ack.applied, ack.cursor), (2, 5));
        assert_eq!(leaf_feed.get("u1").unwrap().payload, b"v3");
        assert!(leaf_feed.get("u2").is_none());

        let replay = leaf.apply_pull_response(&mut leaf_feed, &response);
        assert_eq!(replay.duplicates, 2);

        let pull_more = PeerEnvelope::decode(
            &leaf.build_pull("hub", cursor, &key, &codec).unwrap(),
            &key,
        )
        .unwrap();
        let (resp2, cursor2) = hub
            .respond_pull(&hub_feed, &pull_more, 10, true, &key, &codec)
            .unwrap();
        let response2 = PeerEnvelope::decode(&resp2, &key).unwrap();
        assert!(response2.records.is_empty());
        assert_eq!(cursor2, 5);
    }

    #[test]
    fn clock_fork_records_conflict_and_keeps_first_arrival() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut hub_feed = ChangeFeed::new();
        hub_feed.append(rec("u1", 1, 100, "v1"));
        hub_feed.append(rec("u1", 2, 200, "hub-v2"));

        // A leaf that never saw rev 2 edits from rev 1 with a far-future clock.
        let mut outbox = Outbox::new();
        let mut forked = rec("u1", 2, 9_999_999_999_999, "leaf-v2");
        forked.hlc.node = "leaf-a".to_string();
        outbox.append(forked);

        let mut leaf = PeerSync::new("leaf-a");
        let mut hub = PeerSync::new("hub");
        let push = PeerEnvelope::decode(
            &leaf.build_push(&outbox, &key, "hub", 10, 1 << 20, &codec, 1000)
                .unwrap()
                .unwrap(),
            &key,
        )
        .unwrap();
        let ack = hub.apply_push(&mut hub_feed, &push);
        assert_eq!(ack.conflicts, 1, "same revision fork is a conflict");
        assert_eq!(ack.applied, 0);
        assert_eq!(hub_feed.get("u1").unwrap().payload, b"hub-v2");
        assert_eq!(hub_feed.conflicts().len(), 1);
        assert_eq!(hub_feed.conflicts()[0].rejected.payload, b"leaf-v2");

        // A tombstone at a newer revision is never resurrected by replay.
        hub_feed.append(del("u1", 3, 300));
        assert!(hub_feed.get("u1").is_none());
        let stale = PeerEnvelope::push(0, "leaf-a", "hub", vec![rec("u1", 1, 100, "v1")]);
        let stale_ack = hub.apply_push(&mut hub_feed, &stale);
        assert_eq!(stale_ack.applied, 0);
        assert!(hub_feed.get("u1").is_none());
    }

    #[test]
    fn handler_push_request_ack_round_trip_and_idempotent_replay() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut hub = PeerSyncHandler::new("hub", key.clone(), BatchCodec::fast());

        let mut leaf = PeerSync::new("leaf-a");
        let mut outbox = Outbox::new();
        outbox.append(rec("u1", 1, 100, "v1"));
        outbox.append(rec("u2", 1, 100, "x"));

        let push_req = leaf
            .build_push(&outbox, &key, "hub", 10, 1 << 20, &codec, 1000)
            .unwrap()
            .expect("a push is built");

        let reply = hub.handle_request(&push_req).expect("hub answers push");
        let reply_env = PeerEnvelope::decode(&reply, &key).unwrap();
        assert_eq!(reply_env.kind, PeerMessageKind::PushAck);
        assert_eq!(reply_env.from, "hub");
        assert_eq!(reply_env.to, "leaf-a");
        assert_eq!(hub.feed().len(), 2);
        assert_eq!(hub.feed().get("u1").unwrap().payload, b"v1");

        let mut leaf_feed = ChangeFeed::new();
        let outcome =
            handle_peer_reply(&mut leaf, &mut outbox, &mut leaf_feed, &key, &reply).unwrap();
        match outcome {
            PeerReply::PushAck { batch_id, dropped } => {
                assert_eq!(batch_id, reply_env.batch_id);
                assert_eq!(dropped, 2);
            }
            other => panic!("expected a push ack reply, got {:?}", other),
        }
        assert!(outbox.is_empty());
        assert!(leaf.in_flight().is_none());

        // Replaying the same signed push is idempotent on the hub.
        let replay = hub.handle_request(&push_req).expect("hub answers replay");
        let replay_env = PeerEnvelope::decode(&replay, &key).unwrap();
        assert_eq!(replay_env.kind, PeerMessageKind::PushAck);
        assert_eq!(hub.feed().len(), 2, "replay adds no rows");
    }

    #[test]
    fn handler_pull_request_response_and_leaf_apply() {
        let key = key();
        let mut seeded = ChangeFeed::new();
        seeded.append(rec("u1", 1, 100, "v1"));
        seeded.append(rec("u1", 2, 200, "v2"));
        seeded.append(rec("u2", 1, 150, "x"));
        let mut hub = PeerSyncHandler::new("hub", key.clone(), BatchCodec::fast());
        *hub.feed_mut() = seeded;

        let mut leaf = PeerSync::new("leaf-a");
        let mut outbox = Outbox::new();
        let mut leaf_feed = ChangeFeed::new();

        let pull_req = leaf
            .build_pull("hub", 0, &key, &BatchCodec::fast())
            .unwrap();
        let reply = hub.handle_request(&pull_req).expect("hub answers pull");
        let outcome =
            handle_peer_reply(&mut leaf, &mut outbox, &mut leaf_feed, &key, &reply).unwrap();
        let next_cursor = match outcome {
            PeerReply::PullResponse { applied } => {
                // Coalesced per uuid: u1 rev2 + u2 rev1 (u1 rev1 folded).
                assert_eq!(applied.applied, 2);
                assert_eq!(applied.cursor, 3);
                applied.cursor
            }
            other => panic!("expected a pull response, got {:?}", other),
        };
        assert_eq!(leaf_feed.len(), 2);
        assert_eq!(leaf_feed.get("u1").unwrap().payload, b"v2");
        assert_eq!(leaf_feed.get("u2").unwrap().payload, b"x");

        // Pulling from the returned cursor yields an empty response, not an error.
        let pull_more = leaf
            .build_pull("hub", next_cursor, &key, &BatchCodec::fast())
            .unwrap();
        let reply2 = hub.handle_request(&pull_more).expect("hub answers pull");
        let outcome2 =
            handle_peer_reply(&mut leaf, &mut outbox, &mut leaf_feed, &key, &reply2).unwrap();
        match outcome2 {
            PeerReply::PullResponse { applied } => {
                assert_eq!(applied.applied, 0);
                assert_eq!(applied.cursor, 3);
            }
            other => panic!("expected an empty pull response, got {:?}", other),
        }
        assert_eq!(leaf_feed.len(), 2);
    }

    #[test]
    fn handler_rejects_bad_signature_wrong_key_and_misrouted_kinds() {
        let key = key();
        let codec = BatchCodec::fast();
        let mut hub = PeerSyncHandler::new("hub", key.clone(), BatchCodec::fast());

        // A correctly signed response kind delivered as an inbound request is
        // a protocol error (acks/responses are replies, not requests).
        let ack_as_request = PeerEnvelope::push_ack(1, "leaf-a", "hub")
            .encode(&key, &codec)
            .unwrap();
        assert_eq!(
            hub.handle_request(&ack_as_request).unwrap_err().code(),
            "REPL_BAD_BATCH"
        );

        // Tampered request bytes fail HMAC verification before any apply.
        let push = PeerEnvelope::push(1, "leaf-a", "hub", vec![rec("u1", 1, 100, "v1")]);
        let mut tampered = push.encode(&key, &codec).unwrap();
        let mid = tampered.len() / 2;
        tampered[mid] ^= 0x01;
        assert_eq!(
            hub.handle_request(&tampered).unwrap_err().code(),
            "REPL_BAD_SIGNATURE"
        );

        // An envelope signed with another key is likewise refused.
        let wrong = SyncKey::from_secret(b"another credential");
        let wrong_bytes = push.encode(&wrong, &codec).unwrap();
        assert_eq!(
            hub.handle_request(&wrong_bytes).unwrap_err().code(),
            "REPL_BAD_SIGNATURE"
        );

        // A request kind arriving in a reply is a protocol error on the leaf.
        let mut leaf = PeerSync::new("leaf-a");
        let mut outbox = Outbox::new();
        let mut leaf_feed = ChangeFeed::new();
        let push_bytes = push.encode(&key, &codec).unwrap();
        assert_eq!(
            handle_peer_reply(&mut leaf, &mut outbox, &mut leaf_feed, &key, &push_bytes)
                .unwrap_err()
                .code(),
            "REPL_BAD_BATCH"
        );
    }
}
