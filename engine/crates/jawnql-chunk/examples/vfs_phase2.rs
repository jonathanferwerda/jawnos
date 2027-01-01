//! Phase-2 pooled VFS measurement (docs/jawnql.md decision 25, job 00001134).
//!
//! Deterministic scenario for the phase-2 policy layer: pooled placement
//! (hub authority + archive_dir capacity providers), the leaf recent/pinned/
//! outbox retention policy and recording floor, and offline outbox sync with
//! the CAS conflict policy.
//!
//! Run:
//!   cargo run --offline --manifest-path engine/Cargo.toml \
//!     -p jawnql-chunk --example vfs_phase2

use jawnql_chunk::vfs::{
    phone_recording_floor_bytes, LeafCache, NodeAttrs, PooledVfs, DEFAULT_RECENT_WINDOW_MS, GIB,
};
use jawnql_chunk::vfs_pool::{
    plan_placement, CapacityProvider, LeafPolicy, SyncConditions, VfsOutbox,
};
use jawnql_chunk::{HubCandidate, NodeFacts, NodeRole, Placement, PlacementPolicy};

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

fn mib(bytes: u64) -> String {
    format!("{:.3}", bytes as f64 / (1024.0 * 1024.0))
}

fn gib(bytes: u64) -> String {
    format!("{:.3}", bytes as f64 / (1024.0 * 1024.0 * 1024.0))
}

fn main() {
    let now_ms: i64 = 1_798_773_107_209;
    let day_ms: i64 = 24 * 60 * 60 * 1000;

    // --- pooled placement: hub authority + archive_dir capacity providers ----
    let providers = vec![
        CapacityProvider::new("phone", NodeRole::Leaf, false, 20 * GIB, 128 * GIB, true),
        CapacityProvider::new("laptop", NodeRole::Member, false, 100 * GIB, 512 * GIB, true),
        CapacityProvider::new(
            "archive",
            NodeRole::Member,
            true,
            2_000 * GIB,
            4_000 * GIB,
            true,
        ),
        CapacityProvider::new("hub", NodeRole::Server, false, 500 * GIB, 1_000 * GIB, true),
    ];
    let candidates = vec![
        HubCandidate {
            device_id: "hub".to_string(),
            role: NodeRole::Server,
            mains_powered: true,
            disconnects_last_month: 0,
            reachable: true,
        },
        HubCandidate {
            device_id: "laptop".to_string(),
            role: NodeRole::Member,
            mains_powered: true,
            disconnects_last_month: 2,
            reachable: true,
        },
        HubCandidate {
            device_id: "phone".to_string(),
            role: NodeRole::Leaf,
            mains_powered: false,
            disconnects_last_month: 0,
            reachable: true,
        },
    ];
    let leaf_facts = NodeFacts {
        is_server: false,
        always_on: false,
        mains_powered: false,
        battery_only: true,
    };
    let policy = PlacementPolicy::new(Placement::LeafCache);
    let plan = plan_placement(&leaf_facts, &candidates, &providers, &policy, "media");
    println!("vfs_phase2_prototype");
    println!("placement_role={}", plan.role.label());
    println!("placement_collection={}", plan.collection);
    println!("placement_policy={:?}", plan.placement);
    println!("hub_authority={}", plan.hub().unwrap_or("none"));
    println!("hub_fallback={}", plan.hub_fallback.join(","));
    println!("chunk_targets={}", plan.chunk_targets.join(","));
    println!("archive_providers={}", plan.archive_providers.join(","));
    println!("keeps_working_set={}", plan.keeps_working_set);
    println!(
        "leaf_recent_window_days={}",
        plan.leaf_recent_window_ms.unwrap_or(0) / day_ms
    );
    assert_eq!(plan.hub(), Some("hub"));
    assert_eq!(plan.chunk_targets, vec!["hub", "archive", "laptop"]);
    assert_eq!(plan.archive_providers, vec!["archive"]);

    // --- offline leaf outbox -> hub sync -------------------------------------
    let attrs = NodeAttrs::file("house", now_ms - 2 * day_ms);
    let photo = pseudo_random(1, 512 * 1024);
    let video = pseudo_random(2, 1024 * 1024);
    let notes = b"{\"recorded\":\"phone\",\"kind\":\"video\"}\n".repeat(2048);
    let mut leaf = PooledVfs::new();
    let mut hub = PooledVfs::new();
    let mut outbox = VfsOutbox::new();
    outbox
        .record(&mut leaf, "/media/2026-12/IMG_0001.jpg", &photo, &attrs, 0, "phone")
        .expect("record photo");
    outbox
        .record(&mut leaf, "/media/2026-12/VID_0001.mp4", &video, &attrs, 0, "phone")
        .expect("record video");
    outbox
        .record(&mut leaf, "/notes/phone.jsonl", &notes, &attrs, 0, "phone")
        .expect("record notes");
    let queued_bytes: u64 = outbox.entries().iter().map(|entry| entry.size).sum();
    println!("outbox_entries_queued={}", outbox.len());
    println!("outbox_bytes_queued_mib={}", mib(queued_bytes));

    let offline = SyncConditions::default();
    let deferred = outbox.sync(&mut leaf, &mut hub, &offline).expect("offline sync");
    println!("outbox_deferred_offline={}", deferred.deferred);
    assert_eq!(deferred.deferred, 3);

    let battery = SyncConditions {
        online: true,
        on_mains: false,
        on_wifi: true,
        ..SyncConditions::default()
    };
    assert_eq!(outbox.sync(&mut leaf, &mut hub, &battery).unwrap().deferred, 3);

    let ready = SyncConditions {
        online: true,
        on_mains: true,
        on_wifi: true,
        charging: false,
        idle: true,
        device_shunned: false,
    };
    let synced = outbox.sync(&mut leaf, &mut hub, &ready).expect("online sync");
    println!("outbox_synced={}", synced.synced);
    println!("outbox_conflicts={}", synced.conflicts);
    println!("outbox_remaining={}", synced.remaining);
    println!("hub_files_after_sync={}", hub.stats().files);
    println!("hub_stored_bytes_mib={}", mib(hub.stats().stored_bytes));
    assert_eq!(synced.synced, 3);
    assert!(outbox.is_empty());

    // --- CAS conflict: hub moved on while the leaf edited the same path ------
    let hub_revision = hub.node("/media/2026-12/IMG_0001.jpg").unwrap().revision;
    let hub_edit = pseudo_random(11, 512 * 1024);
    hub.put_file(
        "/media/2026-12/IMG_0001.jpg",
        &hub_edit,
        &NodeAttrs::file("house", attrs.mtime_ms + 50),
    )
    .expect("hub edit");
    let leaf_edit = pseudo_random(12, 512 * 1024);
    outbox
        .record(
            &mut leaf,
            "/media/2026-12/IMG_0001.jpg",
            &leaf_edit,
            &attrs,
            hub_revision,
            "phone",
        )
        .expect("leaf edit");
    let conflicted = outbox.sync(&mut leaf, &mut hub, &ready).expect("conflict sync");
    println!("conflict_sync_conflicts={}", conflicted.conflicts);
    println!(
        "conflict_copy_path={}",
        conflicted
            .conflict_paths
            .first()
            .map(|path| path.as_str())
            .unwrap_or("")
    );
    println!(
        "original_preserved={}",
        hub.read_file("/media/2026-12/IMG_0001.jpg").unwrap() == hub_edit
    );
    assert_eq!(conflicted.conflicts, 1);

    // --- leaf retention: recent + pinned + outbox kept, cold evictable ------
    let mut leaf_ns = PooledVfs::new();
    let recent = pseudo_random(21, 256 * 1024);
    let pinned = pseudo_random(22, 192 * 1024);
    let cold = pseudo_random(23, 384 * 1024);
    let outbox_file = pseudo_random(24, 128 * 1024);
    leaf_ns
        .put_file(
            "/media/recent.jpg",
            &recent,
            &NodeAttrs::file("house", now_ms - 2 * day_ms),
        )
        .unwrap();
    leaf_ns
        .put_file(
            "/archive/pinned.jpg",
            &pinned,
            &NodeAttrs::file("house", now_ms - 75 * day_ms).pinned_until(now_ms + 30 * day_ms),
        )
        .unwrap();
    leaf_ns
        .put_file(
            "/archive/cold.jpg",
            &cold,
            &NodeAttrs::file("house", now_ms - 75 * day_ms),
        )
        .unwrap();
    leaf_ns
        .put_file(
            "/outbox/record.mp4",
            &outbox_file,
            &NodeAttrs::file("house", now_ms - 90 * day_ms).local_only(),
        )
        .unwrap();
    let leaf_policy = LeafPolicy::new(DEFAULT_RECENT_WINDOW_MS);
    let retention = leaf_policy.classify(&leaf_ns, now_ms);
    println!("leaf_retention_keep={}", retention.keep.len());
    println!("leaf_retention_recent={}", retention.recent.len());
    println!("leaf_retention_pinned={}", retention.pinned.len());
    println!("leaf_retention_outbox={}", retention.outbox.len());
    println!("leaf_retention_evictable={}", retention.evictable.len());

    let mut cache = LeafCache::new(2 * 1024 * 1024, DEFAULT_RECENT_WINDOW_MS);
    for path in [
        "/media/recent.jpg",
        "/archive/pinned.jpg",
        "/archive/cold.jpg",
        "/outbox/record.mp4",
    ] {
        cache.read_through(&leaf_ns, path, true).expect("read_through");
    }
    let evicted = leaf_policy.evict_cold(&leaf_ns, &mut cache, now_ms);
    println!("leaf_evicted_chunks={}", evicted.len());
    println!(
        "leaf_recent_offline_ok={}",
        cache.read_through(&leaf_ns, "/media/recent.jpg", false).is_ok()
    );
    println!(
        "leaf_outbox_offline_ok={}",
        cache.read_through(&leaf_ns, "/outbox/record.mp4", false).is_ok()
    );
    println!(
        "leaf_cold_offline_err={}",
        cache.read_through(&leaf_ns, "/archive/cold.jpg", false).is_err()
    );
    assert_eq!(retention.evictable, vec!["/archive/cold.jpg"]);

    let storage_bytes = 128 * GIB;
    let floor = phone_recording_floor_bytes(storage_bytes);
    let mut reserve_cache = LeafCache::new(2 * 1024 * 1024, DEFAULT_RECENT_WINDOW_MS);
    for path in [
        "/archive/cold.jpg",
        "/media/recent.jpg",
        "/archive/pinned.jpg",
        "/outbox/record.mp4",
    ] {
        reserve_cache
            .read_through(&leaf_ns, path, true)
            .expect("reserve read_through");
    }
    let evictable_bytes = cold.len() as u64;
    let free_before = floor.saturating_sub(evictable_bytes);
    let outcome = leaf_policy.reserve_recording_floor(
        &leaf_ns,
        &mut reserve_cache,
        free_before,
        storage_bytes,
        now_ms,
    );
    println!("phone_storage_gib={}", gib(storage_bytes));
    println!("recording_floor_gib={}", gib(outcome.floor_bytes));
    println!("free_before_reserve_gib={}", gib(outcome.free_before_bytes));
    println!("free_after_reserve_gib={}", gib(outcome.free_after_bytes));
    println!("reserve_freed_kib={:.1}", outcome.freed_bytes as f64 / 1024.0);
    println!("reserve_evicted_chunks={}", outcome.evicted_chunks);
    println!("reserve_protected_chunks={}", outcome.protected_chunks);
    println!("reservation_met={}", outcome.met);
    assert!(outcome.met);
    assert!(outcome.evicted_chunks > 0);
}
