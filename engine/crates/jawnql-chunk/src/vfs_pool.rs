//! jawnql-chunk: pooled VFS phase 2 — pooled placement, leaf retention,
//! offline outbox sync and the CAS conflict policy (docs/jawnql.md decision 25,
//! job 00001134).
//!
//! Phase 1 built the `vfs_node`/`vfs_chunk_ref` prototype and the leaf
//! read-through cache. Phase 2 adds the policy layer over it:
//!
//! * **Pooled placement** ([`plan_placement`]): the slice-8 role/hub
//!   selection (`assign_role`, `rank_hubs`, `select_hub`) chooses the hub
//!   authority for the namespace and chunk placement; [`CapacityProvider`]
//!   rows rank the chunk targets with the hub/server first, then
//!   `archive_dir` holders and other free-space members by free bytes, and
//!   never a leaf. `archive_dir` machines become capacity providers instead
//!   of an ad-hoc copy destination.
//! * **Leaf retention** ([`LeafPolicy`]): a leaf keeps recent (30-day
//!   window), pinned and `local_only` (outbox) nodes; cold nodes stay
//!   addressable in metadata but their chunks are evictable. The policy
//!   classifies a namespace and drives the existing `LeafCache` cold
//!   eviction and the recording free-space floor (min 10% of storage, 20 GiB
//!   cap).
//! * **Offline outbox** ([`VfsOutbox`]): a leaf records writes into
//!   `local_only` nodes and queues [`OutboxEntry`] rows; when the device is
//!   online on mains and Wi-Fi they sync to the hub namespace through the
//!   CAS conflict policy. Offline, on battery, or with the device shunned the
//!   queue is deferred and stays readable locally.
//! * **CAS conflict policy** ([`CommitOutcome`], [`PooledVfs::put_file_cas`]):
//!   a commit carries its `parent_revision` and content hash; an equal
//!   revision writes in place, a stale revision with the same content is a
//!   no-op, and a stale revision with different content writes an explicit
//!   `<name> (conflict <machine> <mtime>)` copy beside the original rather
//!   than silently overwriting it.

use crate::vfs::{
    canonical_path, content_hash, phone_recording_floor_bytes, CommitOutcome, ContentHash,
    LeafCache, NodeAttrs, PooledVfs, ReservationOutcome, VfsError, VfsNode, VfsNodeKind,
    DEFAULT_RECENT_WINDOW_MS,
};
use crate::{
    assign_role, maintenance_decision, rank_hubs, select_hub, ChunkId, HubCandidate,
    MaintenanceDecision, NodeFacts, NodeRole, Placement, PlacementPolicy, PowerFacts,
};
use std::collections::BTreeMap;

/// A machine advertising capacity for pooled chunks: an `archive_dir` holder,
/// a hub/server, or a member with free space. A leaf is never a provider.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapacityProvider {
    /// Machine identity (roster hostname / device id).
    pub machine: String,
    /// Assigned hybrid role (decision 11).
    pub role: NodeRole,
    /// This machine advertises an `archive_dir` (capacity provider).
    pub archive_dir: bool,
    /// Free bytes advertised on the archive/pool volume.
    pub free_bytes: u64,
    /// Total storage bytes of the volume.
    pub storage_bytes: u64,
    /// Whether the machine answers right now.
    pub reachable: bool,
}

impl CapacityProvider {
    /// Build a capacity row.
    pub fn new(
        machine: &str,
        role: NodeRole,
        archive_dir: bool,
        free_bytes: u64,
        storage_bytes: u64,
        reachable: bool,
    ) -> Self {
        CapacityProvider {
            machine: machine.to_string(),
            role,
            archive_dir,
            free_bytes,
            storage_bytes,
            reachable,
        }
    }

    /// Ranking tier (lower wins): hub/server authority, then `archive_dir`
    /// holders, then other members with free space; leaves and unreachable
    /// rows sort last.
    fn provider_tier(&self) -> u8 {
        if !self.reachable {
            return 9;
        }
        match self.role {
            NodeRole::Server | NodeRole::Hub => 0,
            NodeRole::Member if self.archive_dir => 1,
            NodeRole::Member => 2,
            NodeRole::Leaf => 3,
        }
    }
}

/// Rank chunk-placement targets: hub/server first, then `archive_dir`
/// holders, then free-space members, each tier by most free bytes, ties by
/// machine id. Unreachable rows and leaves are excluded.
pub fn rank_capacity_providers(providers: &[CapacityProvider]) -> Vec<String> {
    let mut eligible: Vec<&CapacityProvider> = providers
        .iter()
        .filter(|p| p.reachable && p.role != NodeRole::Leaf)
        .collect();
    eligible.sort_by(|a, b| {
        a.provider_tier()
            .cmp(&b.provider_tier())
            .then_with(|| b.free_bytes.cmp(&a.free_bytes))
            .then_with(|| a.machine.cmp(&b.machine))
    });
    let mut ranked: Vec<String> = Vec::with_capacity(eligible.len());
    for provider in eligible {
        if !ranked.contains(&provider.machine) {
            ranked.push(provider.machine.clone());
        }
    }
    ranked
}

/// The pooled placement decision for one machine/collection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlacementPlan {
    /// This machine's assigned role.
    pub role: NodeRole,
    /// Placement policy for the collection (decision 11/14).
    pub placement: Placement,
    /// Collection the decision was made for.
    pub collection: String,
    /// Full hub fallback order (decision 7).
    pub hub_fallback: Vec<String>,
    /// Hub authority for namespace + chunk placement (`None` while offline).
    pub authority: Option<String>,
    /// Ranked chunk targets (authority first when it is a provider).
    pub chunk_targets: Vec<String>,
    /// Ranked providers advertising an `archive_dir`.
    pub archive_providers: Vec<String>,
    /// Whether this machine caches a working set (false for `HubOnly`).
    pub keeps_working_set: bool,
    /// Leaf recent-window retention (`Some` for a leaf).
    pub leaf_recent_window_ms: Option<i64>,
}

impl PlacementPlan {
    /// Whether this machine is a leaf.
    pub fn is_leaf(&self) -> bool {
        self.role == NodeRole::Leaf
    }

    /// The hub authority machine, if one answered.
    pub fn hub(&self) -> Option<&str> {
        self.authority.as_deref()
    }
}

/// Plan pooled placement from the role facts, hub candidates, capacity
/// providers and the collection's placement policy.
pub fn plan_placement(
    facts: &NodeFacts,
    candidates: &[HubCandidate],
    providers: &[CapacityProvider],
    policy: &PlacementPolicy,
    collection: &str,
) -> PlacementPlan {
    let role = assign_role(facts);
    let placement = policy.placement_for(collection);
    let hub_fallback = rank_hubs(candidates);
    let authority = select_hub(candidates);
    let mut chunk_targets = rank_capacity_providers(providers);
    if let Some(hub) = &authority {
        if !chunk_targets.contains(hub) {
            chunk_targets.insert(0, hub.clone());
        } else if chunk_targets.first().map(|first| first != hub).unwrap_or(false) {
            chunk_targets.retain(|machine| machine != hub);
            chunk_targets.insert(0, hub.clone());
        }
    }
    let mut archive: Vec<&CapacityProvider> = providers
        .iter()
        .filter(|p| p.reachable && p.archive_dir)
        .collect();
    archive.sort_by(|a, b| {
        b.free_bytes
            .cmp(&a.free_bytes)
            .then_with(|| a.machine.cmp(&b.machine))
    });
    let archive_providers: Vec<String> = archive
        .into_iter()
        .map(|p| p.machine.clone())
        .collect();
    PlacementPlan {
        role,
        placement,
        collection: collection.to_string(),
        hub_fallback,
        authority,
        chunk_targets,
        archive_providers,
        keeps_working_set: placement != Placement::HubOnly,
        leaf_recent_window_ms: if role == NodeRole::Leaf {
            Some(DEFAULT_RECENT_WINDOW_MS)
        } else {
            None
        },
    }
}

/// Leaf retention classification for a namespace at a point in time.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct LeafRetention {
    /// Paths the leaf keeps: recent, pinned or `local_only` outbox nodes.
    pub keep: Vec<String>,
    /// Recently modified paths inside the recent window.
    pub recent: Vec<String>,
    /// Pinned paths (`pinned_until > now_ms`).
    pub pinned: Vec<String>,
    /// `local_only` outbox paths.
    pub outbox: Vec<String>,
    /// Cold unpinned paths whose chunks are evictable (metadata stays).
    pub evictable: Vec<String>,
}

/// Leaf retention policy: keep recent, pinned and outbox nodes; cold chunks
/// are evicted while metadata and paths stay addressable.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeafPolicy {
    /// Recent window in milliseconds (default 30 days).
    pub recent_window_ms: i64,
    /// Maximum outbox entries kept before refusing new local writes.
    pub max_outbox_entries: usize,
}

impl Default for LeafPolicy {
    fn default() -> Self {
        LeafPolicy::new(DEFAULT_RECENT_WINDOW_MS)
    }
}

impl LeafPolicy {
    /// A leaf policy with the given recent window.
    pub fn new(recent_window_ms: i64) -> Self {
        LeafPolicy {
            recent_window_ms,
            max_outbox_entries: 4096,
        }
    }

    /// Whether the leaf keeps a node (recent, pinned or `local_only`).
    pub fn keeps(&self, node: &VfsNode, now_ms: i64) -> bool {
        if node.tombstone || node.kind != VfsNodeKind::File {
            return false;
        }
        let recent = now_ms.saturating_sub(node.mtime_ms) <= self.recent_window_ms;
        recent || node.pinned_until > now_ms || node.local_only
    }

    /// Classify every live file in a namespace for leaf retention.
    pub fn classify(&self, vfs: &PooledVfs, now_ms: i64) -> LeafRetention {
        let mut out = LeafRetention::default();
        for (id, node) in vfs.nodes() {
            if node.tombstone || node.kind != VfsNodeKind::File {
                continue;
            }
            let path = vfs.node_path(id).unwrap_or("").to_string();
            if node.local_only {
                out.outbox.push(path.clone());
                out.keep.push(path);
                continue;
            }
            if node.pinned_until > now_ms {
                out.pinned.push(path.clone());
                out.keep.push(path);
                continue;
            }
            if now_ms.saturating_sub(node.mtime_ms) <= self.recent_window_ms {
                out.recent.push(path.clone());
                out.keep.push(path);
                continue;
            }
            out.evictable.push(path);
        }
        out.keep.sort();
        out.recent.sort();
        out.pinned.sort();
        out.outbox.sort();
        out.evictable.sort();
        out
    }

    /// Evict every cached chunk no kept node protects.
    pub fn evict_cold(&self, vfs: &PooledVfs, leaf: &mut LeafCache, now_ms: i64) -> Vec<ChunkId> {
        leaf.evict_cold(vfs, now_ms)
    }

    /// The phone recording floor (`min(10% storage, 20 GiB)`).
    pub fn recording_floor_bytes(&self, storage_bytes: u64) -> u64 {
        phone_recording_floor_bytes(storage_bytes)
    }

    /// An outbox that enforces this policy's `max_outbox_entries` limit.
    pub fn outbox(&self) -> VfsOutbox {
        VfsOutbox::with_max_entries(self.max_outbox_entries)
    }

    /// Enforce the recording floor before a camera/video start, evicting
    /// cold chunks and keeping recent/pinned/outbox chunks.
    pub fn reserve_recording_floor(
        &self,
        vfs: &PooledVfs,
        leaf: &mut LeafCache,
        device_free_bytes: u64,
        storage_bytes: u64,
        now_ms: i64,
    ) -> ReservationOutcome {
        leaf.reserve_recording_floor(vfs, device_free_bytes, storage_bytes, now_ms)
    }
}

/// Power/network conditions controlling when a leaf syncs its outbox.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct SyncConditions {
    /// Hub/archive is reachable.
    pub online: bool,
    /// Device is on mains power.
    pub on_mains: bool,
    /// Device is on Wi-Fi (not metered cellular).
    pub on_wifi: bool,
    /// Battery is charging (counts for deferred maintenance, decision 17).
    pub charging: bool,
    /// Device is idle (deferred maintenance gate, decision 17).
    pub idle: bool,
    /// Device identity is shunned (decision 21): outbox sync refused.
    pub device_shunned: bool,
}

impl SyncConditions {
    /// Outbox sync runs when online on mains and Wi-Fi and not shunned.
    pub fn can_sync(&self) -> bool {
        self.online && self.on_mains && self.on_wifi && !self.device_shunned
    }

    /// The decision-17 deferred-maintenance gate for this device state.
    pub fn maintenance_decision(&self) -> MaintenanceDecision {
        maintenance_decision(
            &PowerFacts {
                on_mains: self.on_mains,
                charging: self.charging,
            },
            self.idle,
        )
    }

    /// Whether deferred maintenance (GC/compaction) may run now.
    pub fn maintenance_allowed(&self) -> bool {
        self.maintenance_decision() == MaintenanceDecision::Run
    }
}

/// One queued leaf write awaiting sync to the hub namespace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboxEntry {
    /// Canonical namespace path.
    pub path: String,
    /// Plaintext content hash of the write.
    pub content_hash: ContentHash,
    /// Plaintext size in bytes.
    pub size: u64,
    /// Pooled attributes the hub commit will carry (not `local_only`).
    pub attrs: NodeAttrs,
    /// Base revision the leaf write was based on (`0` for a new path).
    pub parent_revision: u64,
    /// Chunk ids backing the write (the leaf already holds the payloads).
    pub chunk_ids: Vec<ChunkId>,
    /// Machine identity that recorded the write (conflict-copy label).
    pub machine: String,
}

/// Result of one outbox sync pass.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SyncReport {
    /// Whether sync conditions were met.
    pub due: bool,
    /// The device was shunned and sync was refused.
    pub shunned: bool,
    /// Entries written to the hub.
    pub synced: u64,
    /// Entries already holding the same content on the hub (no-op).
    pub no_ops: u64,
    /// Entries that became explicit conflict copies.
    pub conflicts: u64,
    /// Entries deferred this pass.
    pub deferred: usize,
    /// Entries still queued after the pass.
    pub remaining: usize,
    /// Conflict-copy paths created on the hub.
    pub conflict_paths: Vec<String>,
    /// Hub node revision per synced path (`Written` and `NoOp`), to pass as
    /// the `parent_revision` of the next leaf edit to that path.
    pub hub_revisions: BTreeMap<String, u64>,
}

/// Durable leaf outbox of `local_only` writes awaiting sync.
#[derive(Debug)]
pub struct VfsOutbox {
    entries: Vec<OutboxEntry>,
    max_entries: usize,
}

impl Default for VfsOutbox {
    fn default() -> Self {
        VfsOutbox {
            entries: Vec::new(),
            max_entries: 4096,
        }
    }
}

impl VfsOutbox {
    /// An empty outbox with the default 4,096-entry limit.
    pub fn new() -> Self {
        VfsOutbox::default()
    }

    /// An empty outbox that refuses a new path past `max_entries`
    /// ([`VfsError::OutboxFull`]). Re-recording an already queued path
    /// replaces its entry and does not count against the limit.
    pub fn with_max_entries(max_entries: usize) -> Self {
        VfsOutbox {
            entries: Vec::new(),
            max_entries,
        }
    }

    /// Configured entry limit.
    pub fn max_entries(&self) -> usize {
        self.max_entries
    }

    /// Queued entries in arrival order.
    pub fn entries(&self) -> &[OutboxEntry] {
        &self.entries
    }

    /// Number of queued entries.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Whether nothing is queued.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Whether a path has a queued (`pending_commit`) write.
    pub fn pending_commit(&self, path: &str) -> bool {
        let canonical = canonical_path(path).unwrap_or_else(|_| path.to_string());
        self.entries.iter().any(|entry| entry.path == canonical)
    }

    /// Record a leaf write into the local namespace as `local_only` and queue
    /// it for hub sync. `parent_revision` is the base revision the writer saw
    /// (0 for a new path). Re-recording the same path replaces its entry.
    pub fn record(
        &mut self,
        vfs: &mut PooledVfs,
        path: &str,
        data: &[u8],
        attrs: &NodeAttrs,
        parent_revision: u64,
        machine: &str,
    ) -> Result<OutboxEntry, VfsError> {
        let canonical = canonical_path(path)?;
        if !self.entries.iter().any(|queued| queued.path == canonical)
            && self.entries.len() >= self.max_entries
        {
            return Err(VfsError::OutboxFull(self.max_entries));
        }
        let local_attrs = NodeAttrs {
            local_only: true,
            ..attrs.clone()
        };
        let outcome = vfs.put_file(&canonical, data, &local_attrs)?;
        let entry = OutboxEntry {
            path: canonical.clone(),
            content_hash: outcome.node.content_hash.unwrap_or_else(|| content_hash(data)),
            size: outcome.node.size,
            attrs: attrs.clone(),
            parent_revision,
            chunk_ids: outcome
                .chunk_refs
                .iter()
                .map(|chunk_ref| chunk_ref.chunk_id)
                .collect(),
            machine: machine.to_string(),
        };
        self.entries.retain(|queued| queued.path != canonical);
        self.entries.push(entry.clone());
        Ok(entry)
    }

    /// Sync the outbox to the hub namespace through the CAS conflict policy.
    /// Offline, on battery, off Wi-Fi or while shunned the pass defers every
    /// entry and leaves the local nodes readable. A written or no-op entry
    /// clears its local `local_only` flag; a conflict leaves the local node
    /// untouched and reports the hub conflict-copy path.
    pub fn sync(
        &mut self,
        local: &mut PooledVfs,
        hub: &mut PooledVfs,
        conds: &SyncConditions,
    ) -> Result<SyncReport, VfsError> {
        if conds.device_shunned {
            return Ok(SyncReport {
                due: false,
                shunned: true,
                deferred: self.entries.len(),
                remaining: self.entries.len(),
                ..SyncReport::default()
            });
        }
        if !conds.can_sync() {
            return Ok(SyncReport {
                due: false,
                shunned: false,
                deferred: self.entries.len(),
                remaining: self.entries.len(),
                ..SyncReport::default()
            });
        }
        let mut report = SyncReport {
            due: true,
            ..SyncReport::default()
        };
        while !self.entries.is_empty() {
            let entry = self.entries[0].clone();
            let data = local.read_file(&entry.path)?;
            let outcome = hub.put_file_cas(
                &entry.path,
                &data,
                &entry.attrs,
                entry.parent_revision,
                &entry.machine,
                entry.attrs.mtime_ms,
            )?;
            match outcome {
                CommitOutcome::Written(put) => {
                    report.synced += 1;
                    report
                        .hub_revisions
                        .insert(entry.path.clone(), put.node.revision);
                    local.set_node_flags(&entry.path, false, entry.attrs.pinned_until)?;
                }
                CommitOutcome::NoOp { node } => {
                    report.no_ops += 1;
                    report
                        .hub_revisions
                        .insert(entry.path.clone(), node.revision);
                    local.set_node_flags(&entry.path, false, entry.attrs.pinned_until)?;
                }
                CommitOutcome::Conflict { conflict_path, .. } => {
                    report.conflicts += 1;
                    report.conflict_paths.push(conflict_path);
                    // The content is durably on the hub as the conflict copy;
                    // the leaf is no longer a pending outbox write.
                    local.set_node_flags(&entry.path, false, entry.attrs.pinned_until)?;
                }
            }
            self.entries.remove(0);
        }
        report.remaining = self.entries.len();
        Ok(report)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vfs::{GIB, PHONE_RECORDING_FLOOR_CAP_BYTES};

    fn pseudo_random(seed: u64, len: usize) -> Vec<u8> {
        let mut state = seed ^ 0x9E37_79B9_7F4A_7C15;
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            out.push((state & 0xff) as u8);
        }
        out
    }

    fn hub_candidate(id: &str, role: NodeRole, mains: bool, disconnect: u32) -> HubCandidate {
        HubCandidate {
            device_id: id.to_string(),
            role,
            mains_powered: mains,
            disconnects_last_month: disconnect,
            reachable: true,
        }
    }

    #[test]
    fn placement_picks_hub_authority_and_archive_providers() {
        let providers = vec![
            CapacityProvider::new("phone", NodeRole::Leaf, false, 20 * GIB, 128 * GIB, true),
            CapacityProvider::new("laptop", NodeRole::Member, false, 100 * GIB, 512 * GIB, true),
            CapacityProvider::new("archive", NodeRole::Member, true, 2_000 * GIB, 4_000 * GIB, true),
            CapacityProvider::new("hub", NodeRole::Server, false, 500 * GIB, 1_000 * GIB, true),
            CapacityProvider::new("archive2", NodeRole::Member, true, 3_000 * GIB, 4_000 * GIB, true),
        ];
        let candidates = vec![
            hub_candidate("hub", NodeRole::Server, true, 0),
            hub_candidate("laptop", NodeRole::Member, true, 2),
            hub_candidate("phone", NodeRole::Leaf, false, 0),
        ];
        let facts = NodeFacts {
            is_server: false,
            always_on: false,
            mains_powered: false,
            battery_only: true,
        };
        let policy = PlacementPolicy::new(Placement::LeafCache);
        let plan = plan_placement(&facts, &candidates, &providers, &policy, "media");
        assert_eq!(plan.role, NodeRole::Leaf);
        assert_eq!(plan.placement, Placement::LeafCache);
        assert_eq!(plan.hub(), Some("hub"));
        assert_eq!(plan.hub_fallback, vec!["hub", "laptop"]);
        assert_eq!(plan.chunk_targets, vec!["hub", "archive2", "archive", "laptop"]);
        assert_eq!(plan.archive_providers, vec!["archive2", "archive"]);
        assert!(plan.keeps_working_set);
        assert_eq!(plan.leaf_recent_window_ms, Some(DEFAULT_RECENT_WINDOW_MS));
        assert!(plan.is_leaf());

        let hub_facts = NodeFacts {
            is_server: true,
            always_on: true,
            mains_powered: true,
            battery_only: false,
        };
        let hub_only = PlacementPolicy::new(Placement::HubOnly);
        let hub_plan = plan_placement(&hub_facts, &candidates, &providers, &hub_only, "media");
        assert_eq!(hub_plan.role, NodeRole::Server);
        assert!(!hub_plan.keeps_working_set);
        assert_eq!(hub_plan.leaf_recent_window_ms, None);

        let offline_candidates = vec![HubCandidate {
            reachable: false,
            ..hub_candidate("hub", NodeRole::Server, true, 0)
        }];
        let offline_providers: Vec<CapacityProvider> = providers
            .iter()
            .map(|p| {
                if p.machine == "hub" {
                    CapacityProvider {
                        reachable: false,
                        ..p.clone()
                    }
                } else {
                    p.clone()
                }
            })
            .collect();
        let offline = plan_placement(&facts, &offline_candidates, &offline_providers, &policy, "media");
        assert_eq!(offline.authority, None, "no authority while offline");
        assert!(offline.chunk_targets.iter().all(|m| m != "hub"));
        assert_eq!(offline.chunk_targets[0], "archive2");
    }

    #[test]
    fn cas_commit_noop_and_explicit_conflict_copy() {
        let mut vfs = PooledVfs::new();
        let attrs = NodeAttrs::file("house", 1_700_000_000_000);
        let first = pseudo_random(1, 48 * 1024);
        let outcome = vfs
            .put_file_cas("/media/photo.jpg", &first, &attrs, 0, "laptop", attrs.mtime_ms)
            .unwrap();
        let node = match outcome {
            CommitOutcome::Written(put) => put.node,
            other => panic!("expected Written, got {:?}", other),
        };
        let base_revision = node.revision;

        let second = pseudo_random(2, 48 * 1024);
        let written = vfs
            .put_file_cas("/media/photo.jpg", &second, &attrs, base_revision, "laptop", attrs.mtime_ms)
            .unwrap();
        assert!(matches!(written, CommitOutcome::Written(_)));
        let current = vfs.node("/media/photo.jpg").unwrap().revision;

        let noop = vfs
            .put_file_cas("/media/photo.jpg", &second, &attrs, base_revision, "phone", attrs.mtime_ms)
            .unwrap();
        match noop {
            CommitOutcome::NoOp { node } => assert_eq!(node.content_hash, Some(content_hash(&second))),
            other => panic!("expected NoOp, got {:?}", other),
        }

        let third = pseudo_random(3, 48 * 1024);
        let conflict = vfs
            .put_file_cas("/media/photo.jpg", &third, &attrs, base_revision, "phone", attrs.mtime_ms)
            .unwrap();
        let conflict_path = match conflict {
            CommitOutcome::Conflict { conflict_path, written } => {
                assert_eq!(written.node.content_hash, Some(content_hash(&third)));
                conflict_path
            }
            other => panic!("expected Conflict, got {:?}", other),
        };
        assert_eq!(
            conflict_path,
            "/media/photo.jpg (conflict phone 1700000000000)"
        );
        assert_eq!(
            vfs.node("/media/photo.jpg").unwrap().content_hash,
            Some(content_hash(&second)),
            "the original node is left untouched"
        );
        assert_eq!(
            vfs.node("/media/photo.jpg").unwrap().revision,
            current,
            "the original node keeps its revision; only the conflict copy advances"
        );
        assert_eq!(vfs.read_file(&conflict_path).unwrap(), third);

        // A second stale conflict with the same mtime/revision must not
        // overwrite the first conflict copy: it gets a collision suffix.
        let fourth = pseudo_random(4, 48 * 1024);
        let second_conflict = vfs
            .put_file_cas("/media/photo.jpg", &fourth, &attrs, base_revision, "phone", attrs.mtime_ms)
            .unwrap();
        let second_path = match second_conflict {
            CommitOutcome::Conflict { conflict_path, .. } => conflict_path,
            other => panic!("expected Conflict, got {:?}", other),
        };
        assert_eq!(
            second_path,
            "/media/photo.jpg (conflict phone 1700000000000 2)"
        );
        assert_eq!(vfs.read_file(&conflict_path).unwrap(), third);
        assert_eq!(vfs.read_file(&second_path).unwrap(), fourth);

        assert!(matches!(
            vfs.put_file_cas("/media/missing.jpg", &third, &attrs, 9, "phone", 1),
            Err(VfsError::NotFound(_))
        ));
    }

    #[test]
    fn leaf_policy_keeps_recent_pinned_outbox_and_marks_cold_evictable() {
        let now = 1_798_773_107_209i64;
        let day_ms = 24 * 60 * 60 * 1000;
        let mut vfs = PooledVfs::new();
        vfs.put_file(
            "/media/recent.bin",
            &pseudo_random(11, 32 * 1024),
            &NodeAttrs::file("house", now - day_ms),
        )
        .unwrap();
        vfs.put_file(
            "/archive/pinned.bin",
            &pseudo_random(12, 32 * 1024),
            &NodeAttrs::file("house", now - 60 * day_ms).pinned_until(now + day_ms),
        )
        .unwrap();
        vfs.put_file(
            "/archive/cold.bin",
            &pseudo_random(13, 32 * 1024),
            &NodeAttrs::file("house", now - 60 * day_ms),
        )
        .unwrap();
        vfs.put_file(
            "/outbox/recording.mp4",
            &pseudo_random(14, 16 * 1024),
            &NodeAttrs::file("house", now - 90 * day_ms).local_only(),
        )
        .unwrap();

        let policy = LeafPolicy::new(DEFAULT_RECENT_WINDOW_MS);
        let retention = policy.classify(&vfs, now);
        assert_eq!(retention.recent, vec!["/media/recent.bin"]);
        assert_eq!(retention.pinned, vec!["/archive/pinned.bin"]);
        assert_eq!(retention.outbox, vec!["/outbox/recording.mp4"]);
        assert_eq!(retention.evictable, vec!["/archive/cold.bin"]);
        assert_eq!(retention.keep.len(), 3);
        assert!(retention.keep.contains(&"/outbox/recording.mp4".to_string()));
        assert_eq!(
            policy.recording_floor_bytes(128 * GIB),
            128 * GIB / 10
        );
        assert_eq!(
            policy.recording_floor_bytes(1024 * GIB),
            PHONE_RECORDING_FLOOR_CAP_BYTES
        );

        let cold_chunks: Vec<ChunkId> = vfs
            .manifest_refs("/archive/cold.bin")
            .unwrap()
            .iter()
            .map(|r| r.chunk_id)
            .collect();
        let mut leaf = LeafCache::new(256 * 1024, DEFAULT_RECENT_WINDOW_MS);
        leaf.read_through(&vfs, "/archive/cold.bin", true).unwrap();
        leaf.read_through(&vfs, "/media/recent.bin", true).unwrap();
        let evicted = policy.evict_cold(&vfs, &mut leaf, now);
        assert!(cold_chunks.iter().all(|id| evicted.contains(id)));
        assert!(leaf.read_through(&vfs, "/media/recent.bin", false).is_ok());
        assert!(leaf.read_through(&vfs, "/archive/cold.bin", false).is_err());
        assert!(vfs.node("/archive/cold.bin").is_ok(), "metadata stays addressable");
    }

    #[test]
    fn outbox_defers_when_offline_or_battery_and_syncs_on_mains_wifi() {
        let attrs = NodeAttrs::file("house", 1_798_773_107_209);
        let mut leaf = PooledVfs::new();
        let mut hub = PooledVfs::new();
        let mut outbox = VfsOutbox::new();
        let recent = pseudo_random(21, 96 * 1024);
        let note = b"{\"recorded\":\"phone\"}\n".repeat(512);
        outbox
            .record(&mut leaf, "/media/recording.mp4", &recent, &attrs, 0, "phone")
            .unwrap();
        outbox
            .record(&mut leaf, "/notes/phone.txt", &note, &attrs, 0, "phone")
            .unwrap();
        assert_eq!(outbox.len(), 2);
        assert!(outbox.pending_commit("/media/recording.mp4"));
        assert!(leaf.node("/media/recording.mp4").unwrap().local_only);

        let offline = SyncConditions::default();
        assert!(!offline.can_sync());
        let report = outbox.sync(&mut leaf, &mut hub, &offline).unwrap();
        assert!(!report.due);
        assert_eq!(report.deferred, 2);
        assert_eq!(report.remaining, 2);
        assert!(hub.resolve("/media/recording.mp4").is_none());
        assert_eq!(leaf.read_file("/media/recording.mp4").unwrap(), recent);

        let battery = SyncConditions {
            online: true,
            on_mains: false,
            on_wifi: true,
            ..SyncConditions::default()
        };
        assert_eq!(
            outbox.sync(&mut leaf, &mut hub, &battery).unwrap().deferred,
            2
        );
        let metered = SyncConditions {
            online: true,
            on_mains: true,
            on_wifi: false,
            ..SyncConditions::default()
        };
        assert_eq!(
            outbox.sync(&mut leaf, &mut hub, &metered).unwrap().deferred,
            2
        );

        let shunned = SyncConditions {
            online: true,
            on_mains: true,
            on_wifi: true,
            device_shunned: true,
            ..SyncConditions::default()
        };
        let refused = outbox.sync(&mut leaf, &mut hub, &shunned).unwrap();
        assert!(refused.shunned);
        assert_eq!(refused.deferred, 2);

        let ready = SyncConditions {
            online: true,
            on_mains: true,
            on_wifi: true,
            charging: false,
            idle: false,
            ..SyncConditions::default()
        };
        assert!(ready.can_sync());
        assert_eq!(ready.maintenance_decision(), MaintenanceDecision::DeferNotIdle);
        let report = outbox.sync(&mut leaf, &mut hub, &ready).unwrap();
        assert!(report.due);
        assert_eq!(report.synced, 2);
        assert_eq!(report.conflicts, 0);
        assert_eq!(report.remaining, 0);
        assert!(outbox.is_empty());
        assert!(!leaf.node("/media/recording.mp4").unwrap().local_only);
        assert_eq!(hub.read_file("/media/recording.mp4").unwrap(), recent);
        assert_eq!(hub.read_file("/notes/phone.txt").unwrap(), note);
        assert_eq!(hub.stats().files, 2);

        let idle = SyncConditions {
            online: true,
            on_mains: true,
            on_wifi: true,
            idle: true,
            ..SyncConditions::default()
        };
        assert!(idle.maintenance_allowed());
        assert_eq!(
            SyncConditions {
                idle: true,
                charging: true,
                ..SyncConditions::default()
            }
            .maintenance_decision(),
            MaintenanceDecision::Run
        );
    }

    #[test]
    fn outbox_sync_reports_conflict_copies_and_no_ops() {
        let attrs = NodeAttrs::file("house", 1_798_773_107_209);
        let mut leaf = PooledVfs::new();
        let mut hub = PooledVfs::new();
        let mut outbox = VfsOutbox::new();
        let base = pseudo_random(31, 64 * 1024);
        outbox
            .record(&mut leaf, "/media/clip.mp4", &base, &attrs, 0, "phone")
            .unwrap();
        let ready = SyncConditions {
            online: true,
            on_mains: true,
            on_wifi: true,
            ..SyncConditions::default()
        };
        outbox.sync(&mut leaf, &mut hub, &ready).unwrap();
        let hub_revision = hub.node("/media/clip.mp4").unwrap().revision;

        // The hub advances the same path while the leaf was offline.
        let hub_edit = pseudo_random(32, 64 * 1024);
        hub.put_file(
            "/media/clip.mp4",
            &hub_edit,
            &NodeAttrs::file("house", attrs.mtime_ms + 50),
        )
        .unwrap();
        let leaf_edit = pseudo_random(33, 64 * 1024);
        outbox
            .record(
                &mut leaf,
                "/media/clip.mp4",
                &leaf_edit,
                &attrs,
                hub_revision,
                "phone",
            )
            .unwrap();
        let report = outbox.sync(&mut leaf, &mut hub, &ready).unwrap();
        assert_eq!(report.conflicts, 1);
        assert_eq!(report.synced, 0);
        assert_eq!(
            report.conflict_paths,
            vec!["/media/clip.mp4 (conflict phone 1798773107209)".to_string()]
        );
        assert_eq!(hub.read_file("/media/clip.mp4").unwrap(), hub_edit);
        assert_eq!(
            hub.read_file("/media/clip.mp4 (conflict phone 1798773107209)")
                .unwrap(),
            leaf_edit
        );
        assert!(
            !leaf.node("/media/clip.mp4").unwrap().local_only,
            "a conflict copy on the hub clears the leaf local_only flag"
        );
        assert!(!outbox.pending_commit("/media/clip.mp4"));
        assert!(
            LeafPolicy::new(DEFAULT_RECENT_WINDOW_MS)
                .classify(&leaf, attrs.mtime_ms)
                .outbox
                .is_empty(),
            "the conflict entry is no longer classified as outbox"
        );

        // Another leaf write already matching the hub content is a no-op.
        let current = hub.node("/media/clip.mp4").unwrap().revision;
        outbox
            .record(
                &mut leaf,
                "/media/clip.mp4",
                &hub_edit,
                &attrs,
                current.saturating_sub(1),
                "phone",
            )
            .unwrap();
        let noop = outbox.sync(&mut leaf, &mut hub, &ready).unwrap();
        assert_eq!(noop.no_ops, 1);
        assert_eq!(noop.conflicts, 0);
        assert!(outbox.is_empty());
    }

    #[test]
    fn outbox_error_keeps_remaining_entries_queued() {
        let attrs = NodeAttrs::file("house", 1_798_773_107_209);
        let mut leaf = PooledVfs::new();
        let mut hub = PooledVfs::new();
        let mut outbox = VfsOutbox::new();
        let ok = pseudo_random(41, 16 * 1024);
        let gone = pseudo_random(42, 16 * 1024);
        outbox
            .record(&mut leaf, "/media/ok.bin", &ok, &attrs, 0, "phone")
            .unwrap();
        outbox
            .record(&mut leaf, "/media/gone.bin", &gone, &attrs, 0, "phone")
            .unwrap();
        leaf.tombstone("/media/gone.bin").unwrap();
        let ready = SyncConditions {
            online: true,
            on_mains: true,
            on_wifi: true,
            ..SyncConditions::default()
        };
        let err = outbox.sync(&mut leaf, &mut hub, &ready).unwrap_err();
        assert!(matches!(err, VfsError::NotFound(_)));
        assert_eq!(
            outbox.len(),
            1,
            "the failed entry (and anything after it) stays queued"
        );
        assert!(outbox.pending_commit("/media/gone.bin"));
        assert_eq!(hub.read_file("/media/ok.bin").unwrap(), ok);
        assert!(hub.resolve("/media/gone.bin").is_none());
    }

    #[test]
    fn outbox_sync_tracks_hub_revision_for_sequential_edits() {
        let attrs = NodeAttrs::file("house", 1_798_773_107_209);
        let mut leaf = PooledVfs::new();
        let mut hub = PooledVfs::new();
        let mut outbox = VfsOutbox::new();
        let ready = SyncConditions {
            online: true,
            on_mains: true,
            on_wifi: true,
            ..SyncConditions::default()
        };
        let first = pseudo_random(51, 32 * 1024);
        outbox
            .record(&mut leaf, "/media/doc.txt", &first, &attrs, 0, "phone")
            .unwrap();
        let r1 = outbox.sync(&mut leaf, &mut hub, &ready).unwrap();
        assert_eq!(r1.synced, 1);
        let rev1 = *r1
            .hub_revisions
            .get("/media/doc.txt")
            .expect("first sync returns the hub revision");
        let second = pseudo_random(52, 32 * 1024);
        outbox
            .record(
                &mut leaf,
                "/media/doc.txt",
                &second,
                &attrs,
                rev1,
                "phone",
            )
            .unwrap();
        let r2 = outbox.sync(&mut leaf, &mut hub, &ready).unwrap();
        assert_eq!(r2.synced, 1, "a second clean edit based on the hub revision writes in place");
        assert_eq!(r2.conflicts, 0);
        assert_eq!(hub.read_file("/media/doc.txt").unwrap(), second);
        let rev2 = *r2
            .hub_revisions
            .get("/media/doc.txt")
            .expect("second sync returns the new hub revision");
        assert!(rev2 > rev1);
    }

    #[test]
    fn outbox_enforces_max_entries() {
        let attrs = NodeAttrs::file("house", 1_798_773_107_209);
        let mut leaf = PooledVfs::new();
        let mut outbox = LeafPolicy {
            recent_window_ms: DEFAULT_RECENT_WINDOW_MS,
            max_outbox_entries: 1,
        }
        .outbox();
        assert_eq!(outbox.max_entries(), 1);
        let a = pseudo_random(61, 8 * 1024);
        let b = pseudo_random(62, 8 * 1024);
        outbox
            .record(&mut leaf, "/outbox/a.bin", &a, &attrs, 0, "phone")
            .unwrap();
        let err = outbox
            .record(&mut leaf, "/outbox/b.bin", &b, &attrs, 0, "phone")
            .unwrap_err();
        assert!(matches!(err, VfsError::OutboxFull(1)));
        assert_eq!(outbox.len(), 1);
        assert!(!outbox.pending_commit("/outbox/b.bin"));
        let a2 = pseudo_random(63, 8 * 1024);
        outbox
            .record(&mut leaf, "/outbox/a.bin", &a2, &attrs, 0, "phone")
            .unwrap();
        assert_eq!(outbox.len(), 1, "re-recording a queued path replaces it at the limit");
    }
}
