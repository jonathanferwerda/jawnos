//! Battery-aware leaf sync, offline UI state and the leaf replica (slice 7
//! part 2, job 707).
//!
//! * [`SyncPolicy::decide`] coalesces sync on battery: mains/charging syncs
//!   immediately within [`DEFAULT_MAINS_INTERVAL_MS`], battery waits
//!   [`DEFAULT_BATTERY_INTERVAL_MS`], pushes a smaller batch, defers pulls on
//!   low battery or metered cellular, and still pushes an urgent batch.
//! * [`offline_state`] is the UI vocabulary: `synced`, `offline`, `pending`
//!   and `conflict`, derived from hub reachability, the outbox and the feed.
//! * [`LeafReplica`] records appointments offline (HLC + per-uuid revision),
//!   keeps the +/-1 month window with pins, open/active rows and tombstones,
//!   coalesces the outbox per uuid and replays safely through the peer
//!   protocol.

use std::collections::BTreeSet;

use crate::batch::BatchCodec;
use crate::peer::{PeerMessageKind, PeerReply, PeerSync, SyncKey};
use crate::{should_retain, ChangeFeed, ChangeKind, ChangeRecord, HlcClock, LeafWindow, Outbox, ReplError};

/// Default sync cadence on mains power or while charging.
pub const DEFAULT_MAINS_INTERVAL_MS: i64 = 15_000;
/// Default sync cadence on battery.
pub const DEFAULT_BATTERY_INTERVAL_MS: i64 = 5 * 60_000;
/// Pending changes that force a battery push before the cadence elapses.
pub const DEFAULT_URGENT_PENDING: usize = 8;
/// Battery percentage at or below which non-urgent sync is deferred.
pub const DEFAULT_LOW_BATTERY_PERCENT: u8 = 20;
/// Max records per push on mains/charging.
pub const DEFAULT_MAINS_BATCH_RECORDS: usize = 128;
/// Max records per push on battery (small batches, coalesced).
pub const DEFAULT_BATTERY_BATCH_RECORDS: usize = 16;
/// Soft raw byte budget per push batch.
pub const DEFAULT_MAX_BATCH_BYTES: usize = 512 * 1024;

/// Where the leaf gets power.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PowerState {
    /// Plugged into mains.
    Mains,
    /// On battery and charging.
    Charging,
    /// On battery, not charging.
    Battery,
}

/// The leaf's network reachability.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NetworkState {
    /// Unmetered/local network.
    Wifi,
    /// Metered cellular.
    Metered,
    /// No usable network.
    Offline,
}

/// The leaf's current energy and network picture.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DeviceEnergy {
    /// Power source.
    pub power: PowerState,
    /// Battery percentage when known.
    pub battery_percent: Option<u8>,
    /// Network state.
    pub network: NetworkState,
}

impl DeviceEnergy {
    /// Plugged in on Wi-Fi.
    pub fn mains() -> Self {
        DeviceEnergy {
            power: PowerState::Mains,
            battery_percent: None,
            network: NetworkState::Wifi,
        }
    }

    /// On battery at `percent` on `network`.
    pub fn battery(percent: u8, network: NetworkState) -> Self {
        DeviceEnergy {
            power: PowerState::Battery,
            battery_percent: Some(percent),
            network,
        }
    }

    /// Charging at `percent` on Wi-Fi.
    pub fn charging(percent: u8) -> Self {
        DeviceEnergy {
            power: PowerState::Charging,
            battery_percent: Some(percent),
            network: NetworkState::Wifi,
        }
    }

    /// True on mains or while charging.
    pub fn is_mains_or_charging(&self) -> bool {
        matches!(self.power, PowerState::Mains | PowerState::Charging)
    }
}

/// Tunables for the leaf's battery/network-aware sync cadence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyncPolicy {
    /// Minimum gap between syncs on mains/charging.
    pub mains_interval_ms: i64,
    /// Minimum gap between syncs on battery.
    pub battery_interval_ms: i64,
    /// Pending changes that force an urgent battery push.
    pub urgent_pending: usize,
    /// Battery percentage at or below which non-urgent sync is deferred.
    pub low_battery_percent: u8,
    /// Max records per push on mains/charging.
    pub mains_batch_records: usize,
    /// Max records per push on battery.
    pub battery_batch_records: usize,
    /// Soft raw byte budget per push batch.
    pub max_batch_bytes: usize,
    /// Whether a battery leaf pulls at all (coalesced at the slow cadence).
    pub pull_on_battery: bool,
    /// Whether a battery leaf pulls over metered cellular.
    pub pull_on_metered: bool,
}

impl Default for SyncPolicy {
    fn default() -> Self {
        SyncPolicy {
            mains_interval_ms: DEFAULT_MAINS_INTERVAL_MS,
            battery_interval_ms: DEFAULT_BATTERY_INTERVAL_MS,
            urgent_pending: DEFAULT_URGENT_PENDING,
            low_battery_percent: DEFAULT_LOW_BATTERY_PERCENT,
            mains_batch_records: DEFAULT_MAINS_BATCH_RECORDS,
            battery_batch_records: DEFAULT_BATTERY_BATCH_RECORDS,
            max_batch_bytes: DEFAULT_MAX_BATCH_BYTES,
            pull_on_battery: true,
            pull_on_metered: false,
        }
    }
}

/// Why the policy decided to sync or wait.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncReason {
    /// No network: record locally, sync when a hub returns.
    Offline,
    /// A push is in flight; wait for its ack before sending another.
    AwaitingAck,
    /// Low battery and nothing urgent: defer.
    LowBattery,
    /// Enough pending changes to justify an urgent battery push (push only).
    UrgentPending,
    /// Inside the cadence window: wait.
    WaitingForInterval,
    /// Battery, cadence elapsed, nothing to push, and pulls are deferred.
    PullDeferred,
    /// Battery cadence elapsed: push (and pull when allowed).
    PushOnlyBattery,
    /// Mains/charging (or a pending change due on battery) sync is due.
    Due,
}

/// The policy's answer for one sync tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SyncDecision {
    /// Whether a network round trip is worth doing now.
    pub should_sync: bool,
    /// Whether the outbox may push now.
    pub can_push: bool,
    /// Whether the leaf may pull the hub feed now.
    pub can_pull: bool,
    /// Max records to put in this push batch.
    pub max_records: usize,
    /// Soft raw byte budget for this push batch.
    pub max_bytes: usize,
    /// Why.
    pub reason: SyncReason,
    /// Suggested wait until the next tick when not syncing.
    pub wait_ms: Option<i64>,
}

impl SyncPolicy {
    /// Decide whether a leaf should sync now. `pending` is the outbox depth,
    /// `last_sync_ms` the last completed sync (None: never), and `in_flight`
    /// whether a push is still awaiting its ack.
    pub fn decide(
        &self,
        energy: &DeviceEnergy,
        now_ms: i64,
        pending: usize,
        last_sync_ms: Option<i64>,
        in_flight: bool,
    ) -> SyncDecision {
        let charging = energy.is_mains_or_charging();
        let interval = if charging {
            self.mains_interval_ms
        } else {
            self.battery_interval_ms
        };
        let max_records = if charging {
            self.mains_batch_records
        } else {
            self.battery_batch_records
        };
        let base = SyncDecision {
            should_sync: false,
            can_push: false,
            can_pull: false,
            max_records,
            max_bytes: self.max_batch_bytes,
            reason: SyncReason::WaitingForInterval,
            wait_ms: None,
        };
        if energy.network == NetworkState::Offline {
            return SyncDecision {
                reason: SyncReason::Offline,
                ..base
            };
        }
        if in_flight {
            return SyncDecision {
                reason: SyncReason::AwaitingAck,
                wait_ms: Some(interval),
                ..base
            };
        }
        let elapsed = last_sync_ms.map(|last| (now_ms - last).max(0));
        let due = match elapsed {
            None => true,
            Some(gap) => gap >= interval,
        };
        let wait = elapsed.map(|gap| (interval - gap).max(0));
        let pending_urgent = pending >= self.urgent_pending;
        let battery_percent = energy.battery_percent.unwrap_or(100);
        let low = !charging && battery_percent <= self.low_battery_percent;
        let pull_allowed = match energy.network {
            NetworkState::Offline => false,
            NetworkState::Wifi => true,
            // On mains/charging cost is not a battery concern; on battery a
            // metered pull needs the opt-in.
            NetworkState::Metered => charging || self.pull_on_metered,
        } && (charging || self.pull_on_battery);

        if !charging {
            if low && !pending_urgent {
                return SyncDecision {
                    reason: SyncReason::LowBattery,
                    wait_ms: Some(self.battery_interval_ms),
                    ..base
                };
            }
            if pending_urgent {
                return SyncDecision {
                    should_sync: true,
                    can_push: true,
                    can_pull: false,
                    max_records: self.battery_batch_records.min(self.urgent_pending.max(1)),
                    reason: SyncReason::UrgentPending,
                    ..base
                };
            }
            if !due {
                return SyncDecision {
                    reason: SyncReason::WaitingForInterval,
                    wait_ms: wait,
                    ..base
                };
            }
            if pending == 0 && !pull_allowed {
                return SyncDecision {
                    reason: SyncReason::PullDeferred,
                    wait_ms: Some(self.battery_interval_ms),
                    ..base
                };
            }
            return SyncDecision {
                should_sync: true,
                can_push: pending > 0,
                can_pull: pull_allowed,
                reason: SyncReason::PushOnlyBattery,
                ..base
            };
        }

        if !due && pending == 0 {
            return SyncDecision {
                reason: SyncReason::WaitingForInterval,
                wait_ms: wait,
                ..base
            };
        }
        SyncDecision {
            should_sync: true,
            can_push: pending > 0,
            can_pull: pull_allowed,
            reason: SyncReason::Due,
            ..base
        }
    }
}

/// The offline UI state of a leaf.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OfflineState {
    /// Everything is synced.
    Synced,
    /// Hub unreachable; changes (if any) live safely in the outbox.
    Offline {
        /// Pending outbox records.
        pending: usize,
    },
    /// Hub reachable but changes await the next push.
    Pending {
        /// Pending outbox records.
        pending: usize,
    },
    /// Divergent same-revision records await review.
    Conflict {
        /// Pending outbox records.
        pending: usize,
        /// Recorded conflicts.
        conflicts: usize,
    },
}

impl OfflineState {
    /// Stable UI code (`synced`, `offline`, `pending`, `conflict`).
    pub fn code(&self) -> &'static str {
        match self {
            OfflineState::Synced => "synced",
            OfflineState::Offline { .. } => "offline",
            OfflineState::Pending { .. } => "pending",
            OfflineState::Conflict { .. } => "conflict",
        }
    }

    /// Human-readable one-line state for the UI (the app translates it).
    pub fn label(&self) -> String {
        match self {
            OfflineState::Synced => "all changes synced".to_string(),
            OfflineState::Offline { pending: 0 } => {
                "offline — no changes waiting".to_string()
            }
            OfflineState::Offline { pending } => {
                format!("offline — {} change(s) saved on this device", pending)
            }
            OfflineState::Pending { pending } => {
                format!("{} change(s) waiting to sync", pending)
            }
            OfflineState::Conflict {
                pending,
                conflicts,
            } => format!(
                "{} conflict(s) to review — {} change(s) waiting",
                conflicts, pending
            ),
        }
    }

    /// Pending outbox records carried by this state.
    pub fn pending(&self) -> usize {
        match self {
            OfflineState::Synced => 0,
            OfflineState::Offline { pending }
            | OfflineState::Pending { pending }
            | OfflineState::Conflict { pending, .. } => *pending,
        }
    }

    /// Conflicts carried by this state.
    pub fn conflicts(&self) -> usize {
        match self {
            OfflineState::Conflict { conflicts, .. } => *conflicts,
            _ => 0,
        }
    }
}

/// Derive the leaf's offline UI state from hub reachability, the outbox and
/// the feed's conflict records. Conflicts win over offline/pending so they
/// are never hidden behind a later successful sync.
pub fn offline_state(hub_reachable: bool, outbox: &Outbox, feed: &ChangeFeed) -> OfflineState {
    let pending = outbox.pending();
    let conflicts = feed.conflicts().len();
    if conflicts > 0 {
        OfflineState::Conflict {
            pending,
            conflicts,
        }
    } else if !hub_reachable {
        OfflineState::Offline { pending }
    } else if pending > 0 {
        OfflineState::Pending { pending }
    } else {
        OfflineState::Synced
    }
}

/// A leaf replica: local feed, coalescing outbox, HLC clock, recent window
/// with pins and open/active rows. A phone records appointments here while
/// offline and replays them through [`crate::peer::PeerSync`] on reconnect.
#[derive(Debug)]
pub struct LeafReplica {
    node: String,
    feed: ChangeFeed,
    outbox: Outbox,
    clock: HlcClock,
    window: LeafWindow,
    pins: BTreeSet<String>,
    open_active: BTreeSet<String>,
    cursor: u64,
    last_sync_ms: Option<i64>,
}

impl LeafReplica {
    /// A leaf replica for `node` with an explicit recent window.
    pub fn new(node: &str, window: LeafWindow) -> Self {
        LeafReplica {
            node: node.to_string(),
            feed: ChangeFeed::new(),
            outbox: Outbox::new(),
            clock: HlcClock::new(node),
            window,
            pins: BTreeSet::new(),
            open_active: BTreeSet::new(),
            cursor: 0,
            last_sync_ms: None,
        }
    }

    /// A leaf replica with the default +/-1 month window.
    pub fn with_default_window(node: &str) -> Self {
        LeafReplica::new(node, LeafWindow::default())
    }

    /// Node name.
    pub fn node(&self) -> &str {
        &self.node
    }

    /// Local change feed.
    pub fn feed(&self) -> &ChangeFeed {
        &self.feed
    }

    /// Local outbox.
    pub fn outbox(&self) -> &Outbox {
        &self.outbox
    }

    /// Local outbox, mutable (the peer sync loop drops acked records).
    pub fn outbox_mut(&mut self) -> &mut Outbox {
        &mut self.outbox
    }

    /// Recent-window reach.
    pub fn window(&self) -> &LeafWindow {
        &self.window
    }

    /// Hub pull cursor.
    pub fn cursor(&self) -> u64 {
        self.cursor
    }

    /// Last completed sync time.
    pub fn last_sync_ms(&self) -> Option<i64> {
        self.last_sync_ms
    }

    /// Record a completed sync timestamp.
    pub fn set_last_sync_ms(&mut self, now_ms: i64) {
        self.last_sync_ms = Some(now_ms);
    }

    /// Pin a row so it survives the recent-window prune.
    pub fn pin(&mut self, uuid: &str) {
        self.pins.insert(uuid.to_string());
    }

    /// Remove a pin; returns whether it was pinned.
    pub fn unpin(&mut self, uuid: &str) -> bool {
        self.pins.remove(uuid)
    }

    /// Whether a row is explicitly pinned.
    pub fn is_pinned(&self, uuid: &str) -> bool {
        self.pins.contains(uuid)
    }

    /// Mark a row as future/open/active so it always survives the window.
    pub fn mark_open(&mut self, uuid: &str) {
        self.open_active.insert(uuid.to_string());
    }

    /// Mark a row closed.
    pub fn mark_closed(&mut self, uuid: &str) {
        self.open_active.remove(uuid);
    }

    /// Record a local change made offline: the next per-uuid revision, a
    /// local HLC stamp and the payload (empty for deletes). The record goes
    /// into the local feed and the coalescing outbox immediately; the caller
    /// stamps the time it actually happened so days offline order correctly.
    pub fn record_offline(
        &mut self,
        uuid: &str,
        kind: ChangeKind,
        payload: Vec<u8>,
        now_ms: i64,
    ) -> ChangeRecord {
        let revision = self
            .feed
            .max_revision(uuid)
            .max(self.outbox.max_revision(uuid))
            + 1;
        let hlc = self.clock.tick(now_ms);
        let record = ChangeRecord {
            uuid: uuid.to_string(),
            revision,
            hlc,
            kind,
            payload: if kind == ChangeKind::Delete {
                Vec::new()
            } else {
                payload
            },
            origin_time_ms: now_ms,
        };
        self.feed.append(record.clone());
        self.outbox.append(record.clone());
        record
    }

    /// Rows that must survive pruning: explicit pins plus pending outbox
    /// rows (pinned until acknowledged).
    pub fn pending_pins(&self) -> BTreeSet<String> {
        let mut set = self.pins.clone();
        for record in self.outbox.records() {
            set.insert(record.uuid);
        }
        set
    }

    /// The records the leaf should keep at `now_ms`: the +/- window, pinned
    /// and open/active rows, every pending outbox row and every tombstone
    /// (so a stale replay cannot resurrect a row inside the leaf).
    pub fn retained(&self, now_ms: i64) -> Vec<ChangeRecord> {
        let pins = self.pending_pins();
        let records = self.feed.records();
        records
            .into_iter()
            .filter(|record| {
                record.is_delete()
                    || should_retain(
                        record.hlc.physical_ms,
                        now_ms,
                        &self.window,
                        pins.contains(&record.uuid),
                        self.open_active.contains(&record.uuid),
                    )
            })
            .collect()
    }

    /// Drop records outside the recent window from the local feed, keeping
    /// pins, open/active rows, pending outbox rows and tombstones. Returns
    /// the number of records dropped.
    pub fn prune(&mut self, now_ms: i64) -> usize {
        let retained = self.retained(now_ms);
        let before = self.feed.len();
        self.feed = ChangeFeed::from_records(&retained);
        before.saturating_sub(self.feed.len())
    }

    /// Apply a pull response: observe its HLC stamps, append its records
    /// idempotently and advance the hub cursor.
    pub fn apply_pull(
        &mut self,
        records: &[ChangeRecord],
        cursor: u64,
    ) -> Vec<crate::AppendOutcome> {
        for record in records {
            let _ = self.clock.observe(&record.hlc, record.hlc.physical_ms);
        }
        let outcomes = self.feed.append_batch(records);
        self.cursor = cursor;
        outcomes
    }

    /// The offline UI state for this replica.
    pub fn state(&self, hub_reachable: bool) -> OfflineState {
        offline_state(hub_reachable, &self.outbox, &self.feed)
    }

    /// The battery-aware sync decision for this replica.
    pub fn decision(
        &self,
        policy: &SyncPolicy,
        energy: &DeviceEnergy,
        now_ms: i64,
    ) -> SyncDecision {
        policy.decide(
            energy,
            now_ms,
            self.outbox.pending(),
            self.last_sync_ms,
            false,
        )
    }

    /// Apply a verified JQPEER1 reply returned by the peer rail: a PushAck
    /// drains the matching outbox push (`PeerSync::handle_push_ack`), a
    /// PullResponse observes its HLC stamps, applies to the local feed and
    /// advances the hub cursor. Request kinds in a reply are a protocol error.
    pub fn apply_reply(
        &mut self,
        sync: &mut PeerSync,
        key: &SyncKey,
        payload: &[u8],
    ) -> Result<PeerReply, ReplError> {
        let envelope = crate::peer::PeerEnvelope::decode(payload, key)?;
        match envelope.kind {
            PeerMessageKind::PushAck => {
                let dropped = sync.handle_push_ack(&mut self.outbox, &envelope);
                Ok(PeerReply::PushAck {
                    batch_id: envelope.batch_id,
                    dropped,
                })
            }
            PeerMessageKind::PullResponse => {
                for record in &envelope.records {
                    let _ = self.clock.observe(&record.hlc, record.hlc.physical_ms);
                }
                let applied = sync.apply_pull_response(&mut self.feed, &envelope);
                self.cursor = applied.cursor;
                Ok(PeerReply::PullResponse { applied })
            }
            PeerMessageKind::Push | PeerMessageKind::Pull => Err(ReplError::BadBatch(
                "peer reply carried a request message; requests are built by build_push/build_pull"
                    .to_string(),
            )),
        }
    }
}

/// Error code reported by [`LeafSync::tick`] when the transport cannot reach
/// the hub (the push is reset and retried from the outbox on the next tick).
pub const REPL_OFFLINE: &str = "REPL_OFFLINE";

/// The transport seam for one leaf sync round trip: send the encoded JQPEER1
/// request body to the hub and return the encoded JQPEER1 reply body. In the
/// house this is the jawnqld `Client::peer_envelope` over the local owner-only
/// socket (or the Perl signed-peer TLS proxy that fronts it); `Err` means the
/// hub was unreachable.
pub trait PeerTransport {
    /// Send one request and return the reply body.
    fn round_trip(&mut self, request: &[u8]) -> Result<Vec<u8>, String>;
}

impl<F> PeerTransport for F
where
    F: FnMut(&[u8]) -> Result<Vec<u8>, String>,
{
    fn round_trip(&mut self, request: &[u8]) -> Result<Vec<u8>, String> {
        self(request)
    }
}

/// The outcome of one [`LeafSync::tick`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeafTick {
    /// The battery/network policy decision for this tick.
    pub decision: SyncDecision,
    /// Outbox records acknowledged (dropped) this tick.
    pub pushed: usize,
    /// Pulled records applied, superseded, replayed or conflicting this tick.
    pub pulled: usize,
    /// Whether the hub answered this tick.
    pub hub_reachable: bool,
    /// A transport failure (`REPL_OFFLINE`) or repl error code from this tick.
    pub error: Option<String>,
    /// The offline UI state after this tick.
    pub state: OfflineState,
}

/// The leaf's sync driver: one [`LeafSync::tick`] asks the battery/network
/// [`SyncPolicy`], pushes the outbox through a [`PeerTransport`], pulls the
/// hub feed through the same rail and reports the [`OfflineState`] the app
/// shows. The transport is the seam — the house passes the daemon
/// `Client::peer_envelope` (or the Perl TLS proxy); a test passes a closure
/// that answers with a [`crate::PeerSyncHandler::handle_request`] reply.
pub struct LeafSync {
    replica: LeafReplica,
    sync: PeerSync,
    key: SyncKey,
    codec: BatchCodec,
    hub: String,
    policy: SyncPolicy,
    hub_reachable: bool,
}

impl LeafSync {
    /// A leaf sync driver for `replica` talking to `hub` with the shared
    /// `key` and batch `codec`. It starts unreachable until a round trip
    /// proves the hub answers.
    pub fn new(
        replica: LeafReplica,
        hub: &str,
        key: SyncKey,
        codec: BatchCodec,
        policy: SyncPolicy,
    ) -> Self {
        let sync = PeerSync::new(replica.node());
        LeafSync {
            replica,
            sync,
            key,
            codec,
            hub: hub.to_string(),
            policy,
            hub_reachable: false,
        }
    }

    /// The leaf replica.
    pub fn replica(&self) -> &LeafReplica {
        &self.replica
    }

    /// The leaf replica, mutable (record offline changes, prune, pins).
    pub fn replica_mut(&mut self) -> &mut LeafReplica {
        &mut self.replica
    }

    /// The peer sync state machine.
    pub fn sync(&self) -> &PeerSync {
        &self.sync
    }

    /// The hub node name.
    pub fn hub(&self) -> &str {
        &self.hub
    }

    /// Whether the last round trip reached the hub.
    pub fn hub_reachable(&self) -> bool {
        self.hub_reachable
    }

    /// The offline UI state the app shows.
    pub fn state(&self) -> OfflineState {
        self.replica.state(self.hub_reachable)
    }

    /// Run one sync tick: apply `policy` to `energy` at `now_ms`, push the
    /// outbox, pull the hub feed and return the decision, outcome and state.
    /// A transport failure resets any in-flight push so the next tick retries
    /// the same records (hub replay is idempotent).
    pub fn tick<T: PeerTransport>(
        &mut self,
        energy: &DeviceEnergy,
        now_ms: i64,
        transport: &mut T,
    ) -> LeafTick {
        let decision = self.replica.decision(&self.policy, energy, now_ms);
        let mut tick = LeafTick {
            decision,
            pushed: 0,
            pulled: 0,
            hub_reachable: self.hub_reachable,
            error: None,
            state: OfflineState::Synced,
        };
        if energy.network == NetworkState::Offline {
            self.hub_reachable = false;
            tick.hub_reachable = false;
            tick.state = self.state();
            return tick;
        }
        if !decision.should_sync {
            tick.state = self.state();
            return tick;
        }
        if decision.can_push && self.sync.in_flight().is_none() {
            match self.sync.build_push(
                self.replica.outbox(),
                &self.key,
                &self.hub,
                decision.max_records,
                decision.max_bytes,
                &self.codec,
                now_ms,
            ) {
                Ok(Some(bytes)) => match transport.round_trip(&bytes) {
                    Ok(reply) => match self.replica.apply_reply(&mut self.sync, &self.key, &reply) {
                        Ok(PeerReply::PushAck { dropped, .. }) => {
                            self.hub_reachable = true;
                            tick.pushed = dropped;
                            self.replica.set_last_sync_ms(now_ms);
                        }
                        Ok(_) => {
                            self.hub_reachable = true;
                        }
                        Err(err) => {
                            self.hub_reachable = false;
                            self.sync.reset_in_flight();
                            tick.error = Some(err.code().to_string());
                        }
                    },
                    Err(_) => {
                        self.hub_reachable = false;
                        self.sync.reset_in_flight();
                        tick.error = Some(REPL_OFFLINE.to_string());
                    }
                },
                Ok(None) => {}
                Err(err) => {
                    tick.error = Some(err.code().to_string());
                }
            }
        }
        if decision.can_pull && self.hub_reachable {
            match self
                .sync
                .build_pull(&self.hub, self.replica.cursor(), &self.key, &self.codec)
            {
                Ok(bytes) => match transport.round_trip(&bytes) {
                    Ok(reply) => match self.replica.apply_reply(&mut self.sync, &self.key, &reply) {
                        Ok(PeerReply::PullResponse { applied }) => {
                            self.hub_reachable = true;
                            tick.pulled = applied.total();
                            self.replica.set_last_sync_ms(now_ms);
                        }
                        Ok(_) => {
                            self.hub_reachable = true;
                        }
                        Err(err) => {
                            tick.error = Some(err.code().to_string());
                        }
                    },
                    Err(_) => {
                        self.hub_reachable = false;
                        tick.error = Some(REPL_OFFLINE.to_string());
                    }
                },
                Err(err) => {
                    tick.error = Some(err.code().to_string());
                }
            }
        }
        tick.hub_reachable = self.hub_reachable;
        tick.state = self.state();
        tick
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::peer::{PeerEnvelope, PeerSync, SyncKey};
    use crate::batch::BatchCodec;
    use crate::{MS_PER_DAY, Hlc};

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

    fn del(uuid: &str, revision: u64, ms: i64) -> ChangeRecord {
        ChangeRecord {
            kind: ChangeKind::Delete,
            payload: Vec::new(),
            ..rec(uuid, revision, ms, "")
        }
    }

    #[test]
    fn mains_syncs_immediately_and_waits_inside_cadence() {
        let policy = SyncPolicy::default();
        let now = 1_000_000i64;
        let mains = DeviceEnergy::mains();

        let fresh = policy.decide(&mains, now, 3, Some(now - 1_000), false);
        assert!(fresh.should_sync);
        assert!(fresh.can_push && fresh.can_pull);
        assert_eq!(fresh.reason, SyncReason::Due);
        assert_eq!(fresh.max_records, DEFAULT_MAINS_BATCH_RECORDS);

        let quiet = policy.decide(&mains, now, 0, Some(now - 1_000), false);
        assert!(!quiet.should_sync);
        assert_eq!(quiet.reason, SyncReason::WaitingForInterval);
        assert_eq!(quiet.wait_ms, Some(DEFAULT_MAINS_INTERVAL_MS - 1_000));

        let never = policy.decide(&mains, now, 0, None, false);
        assert!(never.should_sync, "a leaf that never synced pulls now");
        assert!(never.can_pull && !never.can_push);

        let pending_due = policy.decide(&mains, now, 2, Some(now - 100), false);
        assert!(pending_due.should_sync, "a new local change pushes immediately");
        assert!(pending_due.can_push);
    }

    #[test]
    fn battery_coalesces_defers_pulls_and_keeps_urgent_changes() {
        let policy = SyncPolicy::default();
        let now = 1_000_000i64;
        let battery_wifi = DeviceEnergy::battery(80, NetworkState::Wifi);

        let waiting = policy.decide(&battery_wifi, now, 1, Some(now - 1_000), false);
        assert!(!waiting.should_sync);
        assert_eq!(waiting.reason, SyncReason::WaitingForInterval);
        assert_eq!(waiting.wait_ms, Some(DEFAULT_BATTERY_INTERVAL_MS - 1_000));

        let due = policy.decide(
            &battery_wifi,
            now,
            1,
            Some(now - DEFAULT_BATTERY_INTERVAL_MS),
            false,
        );
        assert!(due.should_sync && due.can_push && due.can_pull);
        assert_eq!(due.reason, SyncReason::PushOnlyBattery);
        assert_eq!(due.max_records, DEFAULT_BATTERY_BATCH_RECORDS);

        let metered = DeviceEnergy::battery(80, NetworkState::Metered);
        let no_pull = policy.decide(
            &metered,
            now,
            1,
            Some(now - DEFAULT_BATTERY_INTERVAL_MS),
            false,
        );
        assert!(no_pull.should_sync && no_pull.can_push && !no_pull.can_pull);
        assert_eq!(no_pull.reason, SyncReason::PushOnlyBattery);

        let idle_metered = policy.decide(
            &metered,
            now,
            0,
            Some(now - DEFAULT_BATTERY_INTERVAL_MS),
            false,
        );
        assert!(!idle_metered.should_sync);
        assert_eq!(idle_metered.reason, SyncReason::PullDeferred);

        let charging_metered = DeviceEnergy {
            power: PowerState::Charging,
            battery_percent: Some(50),
            network: NetworkState::Metered,
        };
        let charged = policy.decide(
            &charging_metered,
            now,
            0,
            Some(now - DEFAULT_MAINS_INTERVAL_MS),
            false,
        );
        assert!(charged.should_sync && charged.can_pull);
        assert_eq!(charged.max_records, DEFAULT_MAINS_BATCH_RECORDS);

        let offline = DeviceEnergy {
            power: PowerState::Battery,
            battery_percent: Some(80),
            network: NetworkState::Offline,
        };
        let dead = policy.decide(&offline, now, 5, None, false);
        assert!(!dead.should_sync);
        assert_eq!(dead.reason, SyncReason::Offline);

        let in_flight = policy.decide(&battery_wifi, now, 1, None, true);
        assert!(!in_flight.should_sync);
        assert_eq!(in_flight.reason, SyncReason::AwaitingAck);

        let low = DeviceEnergy::battery(10, NetworkState::Wifi);
        let deferred = policy.decide(&low, now, 1, None, false);
        assert!(!deferred.should_sync);
        assert_eq!(deferred.reason, SyncReason::LowBattery);

        let urgent = policy.decide(&low, now, DEFAULT_URGENT_PENDING, None, false);
        assert!(urgent.should_sync && urgent.can_push && !urgent.can_pull);
        assert_eq!(urgent.reason, SyncReason::UrgentPending);
        assert_eq!(urgent.max_records, DEFAULT_URGENT_PENDING);

        let mut no_battery_pull = SyncPolicy::default();
        no_battery_pull.pull_on_battery = false;
        let push_only = no_battery_pull.decide(
            &battery_wifi,
            now,
            2,
            Some(now - DEFAULT_BATTERY_INTERVAL_MS),
            false,
        );
        assert!(push_only.should_sync && push_only.can_push && !push_only.can_pull);
    }

    #[test]
    fn offline_state_vocabulary() {
        let mut outbox = Outbox::new();
        let mut feed = ChangeFeed::new();
        assert_eq!(offline_state(true, &outbox, &feed), OfflineState::Synced);
        assert_eq!(offline_state(true, &outbox, &feed).code(), "synced");
        assert_eq!(
            offline_state(false, &outbox, &feed),
            OfflineState::Offline { pending: 0 }
        );
        outbox.append(rec("u1", 1, 100, "v1"));
        assert_eq!(
            offline_state(true, &outbox, &feed),
            OfflineState::Pending { pending: 1 }
        );
        assert_eq!(
            offline_state(false, &outbox, &feed),
            OfflineState::Offline { pending: 1 }
        );
        assert_eq!(offline_state(false, &outbox, &feed).code(), "offline");
        feed.append(rec("u1", 1, 100, "v1"));
        feed.append(rec("u1", 1, 999, "fork"));
        let conflict = offline_state(true, &outbox, &feed);
        assert_eq!(
            conflict,
            OfflineState::Conflict {
                pending: 1,
                conflicts: 1
            }
        );
        assert_eq!(conflict.code(), "conflict");
        assert_eq!(conflict.pending(), 1);
        assert_eq!(conflict.conflicts(), 1);
        assert!(!conflict.label().is_empty());
    }

    #[test]
    fn leaf_phone_records_offline_for_days_and_replays_safely() {
        let now = 1_800_000_000_000i64;
        let day = MS_PER_DAY;
        let key = SyncKey::from_secret(b"house peer credential");
        let codec = BatchCodec::fast();

        let mut hub_feed = ChangeFeed::new();
        hub_feed.append(rec("appt-recent", 1, now - 5 * day, "hub-recent"));
        hub_feed.append(rec("appt-old", 1, now - 45 * day, "hub-old"));
        hub_feed.append(rec("appt-open", 1, now - 60 * day, "hub-open"));
        hub_feed.append(rec("appt-ancient", 1, now - 50 * day, "hub-ancient"));
        hub_feed.append(rec("appt-removed", 1, now - 10 * day, "hub-removed"));
        hub_feed.append(del("appt-removed", 2, now - 9 * day));

        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.pin("appt-old");
        leaf.mark_open("appt-open");
        leaf.apply_pull(&hub_feed.records(), 6);
        assert_eq!(leaf.state(true), OfflineState::Synced);

        // Offline for three days: create, edit twice, edit a synced row, and
        // create-then-delete a local row.
        leaf.record_offline("offline-new", ChangeKind::Upsert, b"draft 1".to_vec(), now);
        leaf.record_offline(
            "offline-new",
            ChangeKind::Upsert,
            b"draft 2".to_vec(),
            now + day,
        );
        let last = leaf.record_offline(
            "offline-new",
            ChangeKind::Upsert,
            b"final".to_vec(),
            now + 2 * day,
        );
        assert_eq!(last.revision, 3);
        let edit = leaf.record_offline(
            "appt-recent",
            ChangeKind::Upsert,
            b"phone edit".to_vec(),
            now + day,
        );
        assert_eq!(edit.revision, 2);
        leaf.record_offline("local-gone", ChangeKind::Upsert, b"temp".to_vec(), now + day);
        leaf.record_offline("local-gone", ChangeKind::Delete, Vec::new(), now + 2 * day);

        assert_eq!(leaf.outbox().pending(), 3, "coalesced per uuid");
        assert_eq!(
            leaf.state(false),
            OfflineState::Offline { pending: 3 }
        );
        assert_eq!(leaf.state(false).code(), "offline");

        // Unreachable hub: the offline tick does not lose anything.
        let offline_tick = leaf.decision(
            &SyncPolicy::default(),
            &DeviceEnergy {
                power: PowerState::Battery,
                battery_percent: Some(70),
                network: NetworkState::Offline,
            },
            now + 2 * day,
        );
        assert!(!offline_tick.should_sync);
        assert_eq!(offline_tick.reason, SyncReason::Offline);

        // Prune the recent window at day 3: old unpinned rows go, pins/open/
        // active/pending rows and tombstones stay.
        let dropped = leaf.prune(now + 3 * day);
        assert_eq!(dropped, 1, "appt-ancient is the only unpinned old row");
        assert!(leaf.feed().get("appt-ancient").is_none());
        assert!(leaf.feed().get("appt-old").is_some(), "pinned");
        assert!(leaf.feed().get("appt-open").is_some(), "open/active");
        assert!(leaf.feed().get("appt-removed").is_none(), "tombstone hides it");
        assert!(leaf
            .feed()
            .records()
            .iter()
            .any(|r| r.uuid == "appt-removed" && r.is_delete()));
        assert!(leaf.feed().get("offline-new").is_some(), "pending outbox pinned");

        // Reconnect: push over the signed peer protocol.
        let mut leaf_peer = PeerSync::new("phone");
        let mut hub_peer = PeerSync::new("hub");
        let push_bytes = leaf_peer
            .build_push(
                leaf.outbox(),
                &key,
                "hub",
                64,
                1 << 20,
                &codec,
                now + 3 * day,
            )
            .unwrap()
            .expect("offline changes push on reconnect");
        let push = PeerEnvelope::decode(&push_bytes, &key).unwrap();
        let ack = hub_peer.apply_push(&mut hub_feed, &push);
        assert_eq!((ack.applied, ack.duplicates, ack.conflicts), (3, 0, 0));
        assert_eq!(hub_feed.get("offline-new").unwrap().payload, b"final");
        assert_eq!(hub_feed.get("appt-recent").unwrap().payload, b"phone edit");
        assert!(hub_feed.get("local-gone").is_none());

        let ack_env = PeerEnvelope::push_ack(push.batch_id, "hub", "phone");
        let ack_bytes = ack_env.encode(&key, &codec).unwrap();
        let ack_decoded = PeerEnvelope::decode(&ack_bytes, &key).unwrap();
        assert_eq!(leaf_peer.handle_push_ack(leaf.outbox_mut(), &ack_decoded), 3);
        assert!(leaf.outbox().is_empty());
        leaf.set_last_sync_ms(now + 3 * day);
        assert_eq!(leaf.state(true), OfflineState::Synced);

        // Replaying the same push is idempotent on the hub.
        let replay = hub_peer.apply_push(&mut hub_feed, &push);
        assert_eq!((replay.applied, replay.duplicates), (0, 3));
        assert_eq!(hub_feed.get("offline-new").unwrap().revision, 3);

        // A stale pre-delete upsert cannot resurrect the local tombstone.
        let stale = PeerEnvelope::push(
            0,
            "phone",
            "hub",
            vec![rec("local-gone", 1, now + day, "temp")],
        );
        hub_peer.apply_push(&mut hub_feed, &stale);
        assert!(hub_feed.get("local-gone").is_none());
    }

    #[test]
    fn offline_clock_cannot_beat_a_newer_hub_edit() {
        let now = 1_800_000_000_000i64;
        let key = SyncKey::from_secret(b"house peer credential");
        let codec = BatchCodec::fast();
        let mut hub_feed = ChangeFeed::new();
        hub_feed.append(rec("appt-1", 1, now, "v1"));
        hub_feed.append(rec("appt-1", 2, now + 1000, "hub-v2"));

        // A leaf that only saw revision 1 edits offline with a far-future clock.
        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.apply_pull(&[rec("appt-1", 1, now, "v1")], 1);
        let edit = leaf.record_offline(
            "appt-1",
            ChangeKind::Upsert,
            b"leaf-v2".to_vec(),
            9_999_999_999_999,
        );
        assert_eq!(edit.revision, 2);
        assert!(edit.hlc.physical_ms > now + 1000);

        let mut leaf_peer = PeerSync::new("phone");
        let mut hub_peer = PeerSync::new("hub");
        let push = PeerEnvelope::decode(
            &leaf_peer
                .build_push(leaf.outbox(), &key, "hub", 10, 1 << 20, &codec, now)
                .unwrap()
                .unwrap(),
            &key,
        )
        .unwrap();
        let ack = hub_peer.apply_push(&mut hub_feed, &push);
        assert_eq!(ack.conflicts, 1, "same-revision fork is a conflict, not an overwrite");
        assert_eq!(ack.applied, 0);
        assert_eq!(hub_feed.get("appt-1").unwrap().payload, b"hub-v2");
        assert_eq!(hub_feed.conflicts().len(), 1);
        assert_eq!(hub_feed.conflicts()[0].rejected.payload, b"leaf-v2");
    }

    fn leaf_key() -> SyncKey {
        SyncKey::from_secret(b"house peer credential")
    }

    #[test]
    fn leaf_sync_pushes_drains_pulls_and_reports_synced() {
        let key = leaf_key();
        let codec = BatchCodec::fast();
        let now = 1_700_000_000_000;
        let mut hub = crate::PeerSyncHandler::new("hub", key.clone(), codec.clone());
        hub.feed_mut().append(rec("hub-row", 1, now - 1000, "hub payload"));

        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.record_offline("phone-row", ChangeKind::Upsert, b"leaf payload".to_vec(), now);
        let mut driver = LeafSync::new(leaf, "hub", key, codec, SyncPolicy::default());
        assert_eq!(
            driver.state(),
            OfflineState::Offline { pending: 1 },
            "a driver starts unreachable, so the app shows offline with the saved change"
        );

        let energy = DeviceEnergy::mains();
        let tick = {
            let mut transport = |req: &[u8]| -> Result<Vec<u8>, String> {
                Ok(hub.handle_request(req).unwrap())
            };
            driver.tick(&energy, now, &mut transport)
        };
        assert!(tick.hub_reachable, "the hub answered");
        assert_eq!(tick.error, None);
        assert_eq!(tick.pushed, 1, "the acknowledged push drained the outbox");
        assert_eq!(driver.replica().outbox().pending(), 0);
        assert_eq!(
            hub.feed().get("phone-row").unwrap().payload,
            b"leaf payload",
            "the hub applied the pushed record"
        );
        assert!(tick.pulled >= 1, "the hub row came back on the pull");
        assert_eq!(
            driver.replica().feed().get("hub-row").unwrap().payload,
            b"hub payload"
        );
        assert!(driver.replica().cursor() > 0, "the hub cursor moved");
        assert_eq!(tick.state, OfflineState::Synced, "the app shows synced after the round trip");
        assert_eq!(driver.sync().stats().pushes, 1);
        assert_eq!(driver.sync().stats().pulls, 1);
    }

    #[test]
    fn leaf_sync_offline_keeps_pending_and_retries_the_same_push() {
        let key = leaf_key();
        let codec = BatchCodec::fast();
        let now = 1_700_000_000_000;
        let mut hub = crate::PeerSyncHandler::new("hub", key.clone(), codec.clone());
        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.record_offline("phone-row", ChangeKind::Upsert, b"v".to_vec(), now);
        let mut driver = LeafSync::new(leaf, "hub", key, codec, SyncPolicy::default());
        let energy = DeviceEnergy::mains();
        let tick = {
            let mut transport = |_req: &[u8]| -> Result<Vec<u8>, String> {
                Err("hub unreachable".to_string())
            };
            driver.tick(&energy, now, &mut transport)
        };
        assert_eq!(tick.error.as_deref(), Some(REPL_OFFLINE));
        assert!(!tick.hub_reachable);
        assert_eq!(tick.pushed, 0);
        assert_eq!(
            tick.state,
            OfflineState::Offline { pending: 1 },
            "the change stays saved on this device"
        );
        assert!(
            driver.sync().in_flight().is_none(),
            "a failed push is reset so the next tick retries the same records"
        );
        assert_eq!(driver.replica().outbox().pending(), 1);
        let tick = {
            let mut transport = |req: &[u8]| -> Result<Vec<u8>, String> {
                Ok(hub.handle_request(req).unwrap())
            };
            driver.tick(&energy, now + 1000, &mut transport)
        };
        assert_eq!(tick.error, None);
        assert_eq!(tick.pushed, 1);
        assert_eq!(tick.state, OfflineState::Synced);
        assert_eq!(hub.feed().get("phone-row").unwrap().payload, b"v");
    }

    #[test]
    fn leaf_sync_offline_network_skips_the_transport() {
        let key = leaf_key();
        let codec = BatchCodec::fast();
        let now = 1_700_000_000_000;
        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.record_offline("phone-row", ChangeKind::Upsert, b"v".to_vec(), now);
        let mut driver = LeafSync::new(leaf, "hub", key, codec, SyncPolicy::default());
        let energy = DeviceEnergy::battery(80, NetworkState::Offline);
        let mut calls = 0;
        let tick = {
            let mut transport = |_req: &[u8]| -> Result<Vec<u8>, String> {
                calls += 1;
                Ok(Vec::new())
            };
            driver.tick(&energy, now, &mut transport)
        };
        assert_eq!(calls, 0, "no round trip with no network");
        assert_eq!(tick.decision.reason, SyncReason::Offline);
        assert_eq!(
            tick.state,
            OfflineState::Offline { pending: 1 },
            "the change waits in the outbox"
        );
    }

    #[test]
    fn leaf_sync_surfaces_a_pulled_conflict() {
        let key = leaf_key();
        let codec = BatchCodec::fast();
        let now = 1_700_000_000_000;
        let mut hub = crate::PeerSyncHandler::new("hub", key.clone(), codec.clone());
        hub.feed_mut().append(rec("appt-1", 1, now - 500, "hub-v1"));
        let mut leaf = LeafReplica::with_default_window("phone");
        leaf.record_offline("appt-1", ChangeKind::Upsert, b"leaf-v1".to_vec(), now);
        let mut driver = LeafSync::new(leaf, "hub", key, codec, SyncPolicy::default());
        let energy = DeviceEnergy::mains();
        let tick = {
            let mut transport = |req: &[u8]| -> Result<Vec<u8>, String> {
                Ok(hub.handle_request(req).unwrap())
            };
            driver.tick(&energy, now, &mut transport)
        };
        assert_eq!(tick.error, None);
        assert_eq!(tick.pushed, 1, "the divergent push was acknowledged");
        assert_eq!(
            tick.state,
            OfflineState::Conflict {
                pending: 0,
                conflicts: 1
            },
            "the same-revision fork the pull brought back is shown as a conflict"
        );
        assert_eq!(driver.replica().feed().conflicts().len(), 1);
    }
}
