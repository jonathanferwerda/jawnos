//! The peer rail client adapter for the leaf side (slice 7 remainder, job
//! 00000810): one place that sends a signed JQPEER1 envelope to the hub and
//! returns its reply, so jawnqld's `Peer=13` opcode (over the owner-only
//! local socket or the Perl signed-peer TLS proxy) binds to [`LeafSync`]
//! through its [`PeerTransport`] seam without jawnql-repl depending on
//! jawnql-service.
//!
//! * [`PeerEnvelopeCaller`] is the byte-in/byte-out send seam — jawnqld's
//!   `Client::peer_envelope(session, token, envelope)` (or the Perl signed
//!   peer TLS proxy) implements it in the house.
//! * [`PeerRail`] is that seam as a [`PeerTransport`], and
//!   [`PeerRail::round_trip_peer`] routes a reply through
//!   [`handle_peer_reply`] for callers that drive [`PeerSync`] directly.
//!
//! [`LeafSync`]: crate::LeafSync
//! [`PeerTransport`]: crate::PeerTransport

use crate::leaf::PeerTransport;
use crate::peer::{handle_peer_reply, PeerReply, PeerSync, SyncKey};
use crate::{ChangeFeed, Outbox, ReplError};

/// The house send seam: one encoded JQPEER1 request body to the hub, and the
/// encoded reply body back. jawnqld implements it over `Client::peer_envelope`
/// (opcode `Peer=13`, owner-only Unix socket or named pipe); the Perl
/// signed-peer proxy implements it over the port-8022 TLS edge. `Err` is a
/// transport failure (unreachable, timeout, refused), never a protocol error.
pub trait PeerEnvelopeCaller {
    /// Send one JQPEER1 request body and return the JQPEER1 reply body.
    fn send_envelope(&mut self, request: &[u8]) -> Result<Vec<u8>, String>;
}

impl<F> PeerEnvelopeCaller for F
where
    F: FnMut(&[u8]) -> Result<Vec<u8>, String>,
{
    fn send_envelope(&mut self, request: &[u8]) -> Result<Vec<u8>, String> {
        self(request)
    }
}

/// The peer rail as a [`PeerTransport`]: one [`LeafSync`] tick round trip
/// over a [`PeerEnvelopeCaller`]. The daemon client or the Perl TLS proxy is
/// the caller, so the leaf never links jawnql-service to reach the rail.
///
/// [`LeafSync`]: crate::LeafSync
pub struct PeerRail<C: PeerEnvelopeCaller> {
    caller: C,
}

impl<C: PeerEnvelopeCaller> PeerRail<C> {
    /// A rail over `caller`.
    pub fn new(caller: C) -> Self {
        PeerRail { caller }
    }

    /// The caller back (for a caller that keeps session state).
    pub fn into_caller(self) -> C {
        self.caller
    }

    /// Send an already-encoded request body through the rail.
    pub fn send(&mut self, request: &[u8]) -> Result<Vec<u8>, String> {
        self.caller.send_envelope(request)
    }

    /// Send a request and route the reply into the leaf: a PushAck drains the
    /// outbox push, a PullResponse applies to `leaf_feed`. A request kind in
    /// a reply is a protocol error (`REPL_BAD_BATCH`); a transport failure is
    /// `REPL_IO` and never touches the local state.
    pub fn round_trip_peer(
        &mut self,
        sync: &mut PeerSync,
        outbox: &mut Outbox,
        leaf_feed: &mut ChangeFeed,
        key: &SyncKey,
        request: &[u8],
    ) -> Result<PeerReply, ReplError> {
        let reply = self
            .caller
            .send_envelope(request)
            .map_err(|msg| ReplError::Io(format!("peer rail send failed: {msg}")))?;
        handle_peer_reply(sync, outbox, leaf_feed, key, &reply)
    }
}

impl<C: PeerEnvelopeCaller> PeerTransport for PeerRail<C> {
    fn round_trip(&mut self, request: &[u8]) -> Result<Vec<u8>, String> {
        self.caller.send_envelope(request)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::batch::BatchCodec;
    use crate::leaf::{
        DeviceEnergy, LeafReplica, LeafSync, OfflineState, SyncPolicy, REPL_OFFLINE,
    };
    use crate::peer::PeerSyncHandler;
    use crate::{ChangeKind, ChangeRecord, Hlc};

    fn rec(uuid: &str, revision: u64, ms: i64, payload: &str) -> ChangeRecord {
        ChangeRecord {
            uuid: uuid.to_string(),
            revision,
            hlc: Hlc::new(ms, 0, "hub"),
            kind: ChangeKind::Upsert,
            payload: payload.as_bytes().to_vec(),
            origin_time_ms: ms,
        }
    }

    fn key() -> SyncKey {
        SyncKey::from_secret(b"house peer credential")
    }

    #[test]
    fn peer_rail_drives_a_leaf_tick_push_and_pull() {
        let key = key();
        let codec = BatchCodec::fast();
        let now = 1_700_000_000_000;
        let mut hub = PeerSyncHandler::new("hub", key.clone(), codec.clone());
        hub.feed_mut().append(rec("hub-row", 1, now - 1000, "hub payload"));
        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.record_offline("phone-row", ChangeKind::Upsert, b"leaf payload".to_vec(), now);
        let mut driver = LeafSync::new(leaf, "hub", key, codec, SyncPolicy::default());

        let tick = {
            let mut rail = PeerRail::new(|req: &[u8]| -> Result<Vec<u8>, String> {
                Ok(hub.handle_request(req).unwrap())
            });
            driver.tick(&DeviceEnergy::mains(), now, &mut rail)
        };
        assert_eq!(tick.error, None);
        assert_eq!(tick.pushed, 1, "the PushAck drained the outbox through the rail");
        assert!(tick.pulled >= 1, "the pull response came back through the rail");
        assert_eq!(tick.state, OfflineState::Synced);
        assert_eq!(driver.replica().outbox().pending(), 0);
        assert_eq!(driver.replica().feed().get("hub-row").unwrap().payload, b"hub payload");
        assert_eq!(hub.feed().get("phone-row").unwrap().payload, b"leaf payload");
    }

    #[test]
    fn peer_rail_transport_error_is_reported_offline() {
        let key = key();
        let codec = BatchCodec::fast();
        let now = 1_700_000_000_000;
        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.record_offline("phone-row", ChangeKind::Upsert, b"v".to_vec(), now);
        let mut driver = LeafSync::new(leaf, "hub", key, codec, SyncPolicy::default());
        let tick = {
            let mut rail = PeerRail::new(|_req: &[u8]| -> Result<Vec<u8>, String> {
                Err("connection refused".to_string())
            });
            driver.tick(&DeviceEnergy::mains(), now, &mut rail)
        };
        assert_eq!(tick.error.as_deref(), Some(REPL_OFFLINE));
        assert!(!tick.hub_reachable);
        assert_eq!(tick.pushed, 0);
        assert_eq!(tick.state, OfflineState::Offline { pending: 1 });
        assert!(driver.sync().in_flight().is_none(), "a failed push is reset for retry");
    }

    #[test]
    fn round_trip_peer_routes_a_reply_and_refuses_misrouted_or_failed_sends() {
        let key = key();
        let codec = BatchCodec::fast();
        let now = 1_700_000_000_000;
        let mut hub = PeerSyncHandler::new("hub", key.clone(), codec.clone());
        let mut sync = PeerSync::new("leaf-a");
        let mut outbox = Outbox::new();
        let mut feed = ChangeFeed::new();
        let record = rec("u1", 1, now, "v1");
        outbox.append(record.clone());
        let request = sync
            .build_push(&outbox, &key, "hub", 10, 1 << 20, &codec, now)
            .unwrap()
            .expect("a push request");
        let reply = {
            let mut rail = PeerRail::new(|req: &[u8]| -> Result<Vec<u8>, String> {
                Ok(hub.handle_request(req).unwrap())
            });
            rail.round_trip_peer(&mut sync, &mut outbox, &mut feed, &key, &request)
                .unwrap()
        };
        match reply {
            PeerReply::PushAck { dropped, .. } => assert_eq!(dropped, 1),
            other => panic!("expected a PushAck, got {other:?}"),
        }
        assert_eq!(outbox.pending(), 0, "the ack drained the outbox");

        // A request kind echoed back as a reply is a protocol error.
        let mut sync2 = PeerSync::new("leaf-a");
        let mut outbox2 = Outbox::new();
        outbox2.append(record.clone());
        let request2 = sync2
            .build_push(&outbox2, &key, "hub", 10, 1 << 20, &codec, now)
            .unwrap()
            .expect("a push request");
        let mut echo = PeerRail::new(|req: &[u8]| -> Result<Vec<u8>, String> { Ok(req.to_vec()) });
        let err = echo
            .round_trip_peer(&mut sync2, &mut outbox2, &mut feed, &key, &request2)
            .unwrap_err();
        assert_eq!(err.code(), "REPL_BAD_BATCH");

        // A send failure is REPL_IO and leaves the outbox untouched.
        let mut sync3 = PeerSync::new("leaf-a");
        let mut outbox3 = Outbox::new();
        outbox3.append(record);
        let request3 = sync3
            .build_push(&outbox3, &key, "hub", 10, 1 << 20, &codec, now)
            .unwrap()
            .expect("a push request");
        let mut down = PeerRail::new(|_req: &[u8]| -> Result<Vec<u8>, String> {
            Err("socket closed".to_string())
        });
        let err = down
            .round_trip_peer(&mut sync3, &mut outbox3, &mut feed, &key, &request3)
            .unwrap_err();
        assert_eq!(err.code(), "REPL_IO");
        assert_eq!(outbox3.pending(), 1);
    }
}
