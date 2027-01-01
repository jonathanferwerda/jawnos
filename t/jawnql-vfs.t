# tests-for: docs/jawnql.md docs/AGENTS-facts.md docs/jawnql-scorecard.md engine/crates/jawnql-chunk/src/vfs.rs engine/crates/jawnql-chunk/src/vfs_pool.rs engine/crates/jawnql-chunk/examples/vfs_prototype.rs engine/crates/jawnql-chunk/examples/vfs_phase2.rs
# covers:    the pooled virtual filesystem design (decision 25, job 00001082) and
#            phase-1 prototype (job 00001132): namespace, vfs_node/vfs_chunk_ref
#            schema, slice-8 chunk-store reuse, pooled placement and leaf eviction,
#            read-through projection, conflict policy, offline/leaf, access control,
#            performance budgets, migration, the three phases, the native schema
#            constants and PooledVfs/LeafCache prototype, and the phase-1 storage and
#            phone-space measurements in docs/jawnql.md and docs/jawnql-scorecard.md.
use strict;
use warnings;
use utf8;

use FindBin;
use Test::More;

sub slurp {
	my ($rel) = @_;
	open my $fh, '<:encoding(UTF-8)', "$FindBin::Bin/../$rel" or die "cannot read $rel: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $doc = slurp('docs/jawnql.md');
my $facts = slurp('docs/AGENTS-facts.md');
my $scorecard = slurp('docs/jawnql-scorecard.md');
my $vfs_rs = slurp('engine/crates/jawnql-chunk/src/vfs.rs');
my $vfs_pool_rs = slurp('engine/crates/jawnql-chunk/src/vfs_pool.rs');
my $example = slurp('engine/crates/jawnql-chunk/examples/vfs_prototype.rs');
my $example2 = slurp('engine/crates/jawnql-chunk/examples/vfs_phase2.rs');

like($doc, qr/^25\. \*\*Pooled virtual filesystem \(VFS\) over jawnql chunks/m,
	'decision 25 records the pooled VFS');
like($doc, qr/^### Pooled virtual filesystem \(decision 25, job 00001082\)/m,
	'the design section exists');
for my $term (
	[ qr/\*\*Namespace\.\*\*/, 'the namespace question is settled' ],
	[ qr/\*\*Metadata schema/, 'the metadata schema is settled' ],
	[ qr/vfs_node\(path_id/, 'vfs_node is named' ],
	[ qr/vfs_chunk_ref\(node, seq, offset, length, chunk_id\)/, 'vfs_chunk_ref is named' ],
	[ qr/jawnql-chunk::chunk_id/, 'chunk ids reuse the slice-8 chunk crate' ],
	[ qr/\*\*Placement and eviction\.\*\*/, 'pooled placement and eviction are settled' ],
	[ qr/\*\*Read-through cache and projection\.\*\*/, 'read-through projection is settled' ],
	[ qr/\*\*POSIX fidelity\.\*\*/, 'POSIX fidelity is settled' ],
	[ qr/\*\*Conflict policy\.\*\*/, 'the conflict policy is settled' ],
	[ qr/\*\*Offline\/leaf\.\*\*/, 'offline/leaf behaviour is settled' ],
	[ qr/\*\*Access control\.\*\*/, 'access control is settled' ],
	[ qr/\*\*Performance\.\*\*/, 'performance budgets are settled' ],
	[ qr/\*\*Migration\.\*\*/, 'migration is settled' ],
	[ qr/\*\*Phases\.\*\*.*Phase 1.*Phase 2.*Phase 3/s, 'the three phases are named' ],
) {
	like($doc, $term->[0], $term->[1]);
}
like($doc, qr/archive_dir.*capacity providers/s, 'archive_dir machines are capacity providers');
like($doc, qr/conflict <machine> <mtime>/, 'explicit conflict copies are specified');
like($doc, qr/Pooled virtual filesystem design \(2026-12-31, job 00001082/, 'the implementation note records the design land');

like($facts, qr/\*\*Pooled virtual filesystem \(VFS\)\.\*\*/, 'the facts doc carries the VFS summary');
like($facts, qr/vfs_node\(path_id,/, 'the facts summary names vfs_node');
like($facts, qr/docs\/jawnql\.md` decision 25/, 'the facts summary points at decision 25');

# --- phase-1 prototype (job 00001132): schema + chunk-store prototype --------------
like($vfs_rs, qr/pub const VFS_SCHEMA_SQL/, 'the phase-1 schema DDL is a public constant');
like($vfs_rs, qr/CREATE TABLE vfs_node/, 'vfs_node is in the schema SQL');
like($vfs_rs, qr/CREATE TABLE vfs_chunk_ref/, 'vfs_chunk_ref is in the schema SQL');
like($vfs_rs, qr/CREATE INDEX vfs_node_parent_name ON vfs_node\(parent, name\)/, 'the path-parent index is declared');
like($vfs_rs, qr/PRIMARY KEY \(node, seq\)/, 'manifest rows are keyed by node and seq');
like($vfs_rs, qr/"pinned_until"/, 'the node schema carries pinned_until');
like($vfs_rs, qr/"local_only"/, 'the node schema carries local_only');
like($vfs_rs, qr/pub struct PooledVfs/, 'the pooled store prototype is public');
like($vfs_rs, qr/pub struct LeafCache/, 'the leaf read-through cache is public');
like($vfs_rs, qr/pub fn phone_recording_floor_bytes/, 'the phone recording floor is implemented');
like($vfs_rs, qr/PHONE_RECORDING_FLOOR_CAP_BYTES: u64 = 20 \* GIB/, 'the recording floor caps at 20 GiB');
like($vfs_rs, qr/pub fn reserve_recording_floor/, 'the recording-floor eviction is implemented');
like($vfs_rs, qr/pub fn read_through/, 'materialize-on-read is implemented');
like($vfs_rs, qr/pub fn evict_cold/, 'cold leaf eviction is implemented');
like($example, qr/vfs_phase1_prototype/, 'the phase-1 example prints its measurements');
like($doc, qr/Phase 1 prototype \(2026-12-31, job 00001132\)/, 'the phase-1 prototype note is recorded');
like($doc, qr/VFS_SCHEMA_SQL/, 'the schema constants are named in the doc');
like($doc, qr/6\.062 MiB logical/, 'the logical size measurement is recorded');
like($doc, qr/4\.852 MiB total \(80\.0% saved, stored\/logical 0\.200\)/, 'the saved-bytes measurement is recorded');
like($doc, qr/12\.800 GiB = min\(10%, 20 GiB\)/, 'the phone recording floor measurement is recorded');
like($doc, qr/Pooled virtual filesystem phase 1 prototype \(2026-12-31, job 00001132/, 'the implementation note records the phase-1 land');
like($scorecard, qr/^## Pooled VFS phase-1 measurement \(decision 25, job 00001132\)/m, 'the scorecard carries the VFS phase-1 measurement section');
like($scorecard, qr/4\.852 MiB \(80\.0% saved; stored\/logical 0\.200\)/, 'the scorecard records the saved bytes');
like($scorecard, qr/12\.800 GiB = min\(10%, 20 GiB\)/, 'the scorecard records the phone-space guarantee');

like($doc, qr/\*\*Phase 3 preparation design \(2026-12-31, job 00001139\)\.\*\*/, 'the phase 3 preparation design increment is recorded');
like($doc, qr/FUSE 3 low-level/, 'the Linux FUSE 3 projection is chosen');
like($doc, qr/Windows ProjFS\/Cloud Files provider/, 'the Windows ProjFS packaging seam is named');
like($doc, qr/Android: a `DocumentsProvider`/, 'the Android DocumentsProvider seam is named');
like($doc, qr/materialize-on-read \+ commit-on-write stays the universal fallback/, 'materialize-on-read is the fallback');
like($doc, qr/user\.jawnos\.<key>/, 'the namespaced xattr shape is settled');
like($doc, qr/vfs_hardlink\(group_id, path_id\)/, 'the hardlink follow-up shape is reserved');
like($doc, qr/one small `VfsClient` seam/, 'the minimal projection seam is named');
like($facts, qr/Phase-3 prep \(job 00001139\)/, 'the facts summary carries the phase 3 prep');
like($scorecard, qr/VFS phase 3 projection cost estimate \(design, job 00001139\)/, 'the scorecard records the projection cost estimate');
# --- phase 2 (job 00001134): placement, leaf policy, outbox sync and CAS -----------------
like($vfs_rs, qr/pub enum CommitOutcome/, 'the CAS commit outcome is public');
like($vfs_rs, qr/pub fn put_file_cas/, 'the CAS commit is implemented');
like($vfs_rs, qr/pub fn set_node_flags/, 'node flags can be updated after sync');
like($vfs_rs, qr/pub fn node_path/, 'node paths can be resolved');
like($vfs_pool_rs, qr/pub struct CapacityProvider/, 'capacity providers are public');
like($vfs_pool_rs, qr/pub fn rank_capacity_providers/, 'capacity providers are ranked');
like($vfs_pool_rs, qr/pub fn plan_placement/, 'placement planning is implemented');
like($vfs_pool_rs, qr/pub struct LeafPolicy/, 'the leaf retention policy is public');
like($vfs_pool_rs, qr/pub struct LeafRetention/, 'leaf retention classification is public');
like($vfs_pool_rs, qr/pub struct VfsOutbox/, 'the offline outbox is public');
like($vfs_pool_rs, qr/pub struct OutboxEntry/, 'outbox entries are public');
like($vfs_pool_rs, qr/pub struct SyncConditions/, 'sync conditions are public');
like($vfs_pool_rs, qr/pub struct SyncReport/, 'the sync report is public');
like($vfs_pool_rs, qr/conflict <machine> <mtime>/, 'the explicit conflict-copy naming is documented');
like($vfs_pool_rs, qr/fn outbox_defers_when_offline_or_battery_and_syncs_on_mains_wifi/, 'the outbox defer/sync test exists');
like($example2, qr/vfs_phase2_prototype/, 'the phase-2 example prints its measurements');
like($doc, qr/Pooled virtual filesystem phase 2 \(2026-12-31, job 00001134/, 'the implementation note records the phase-2 land');
like($doc, qr/targets `hub,archive,laptop`/, 'the phase-2 placement measurement is recorded');
like($doc, qr/3 queued outbox files \(1\.570 MiB\)/, 'the phase-2 outbox measurement is recorded');
like($doc, qr/384\.0 KiB freed, 127 protected/, 'the phase-2 recording-floor measurement is recorded');
like($scorecard, qr/^## Pooled VFS phase-2 measurement \(decision 25, job 00001134\)/m, 'the scorecard carries the VFS phase-2 measurement section');
like($scorecard, qr/3 synced, 0 conflicts; hub 3 files, 1\.500 MiB stored/, 'the scorecard records the phase-2 sync measurement');
like($scorecard, qr/12\.800 GiB = min\(10%, 20 GiB\); 78 chunks evicted, 384\.0 KiB freed, 127 protected, met/, 'the scorecard records the phase-2 phone floor');

# --- phase-2 review fixes (job 00001147) -------------------------------------------------
like($vfs_rs, qr/OutboxFull\(usize\)/, 'the outbox-full error variant is declared');
like($vfs_rs, qr/"VFS_OUTBOX_FULL"/, 'the outbox-full error code is stable');
like($vfs_rs, qr/conflict \{\} \{\} \{\}/, 'a conflict collision suffix is formatted');
like($vfs_pool_rs, qr/pub fn with_max_entries/, 'the outbox limit constructor is public');
like($vfs_pool_rs, qr/pub fn max_entries/, 'the outbox limit is readable');
like($vfs_pool_rs, qr/pub fn outbox\(&self\) -> VfsOutbox/, 'LeafPolicy builds a limited outbox');
like($vfs_pool_rs, qr/pub hub_revisions: BTreeMap<String, u64>/, 'SyncReport carries synced hub revisions');
like($vfs_pool_rs, qr/fn outbox_error_keeps_remaining_entries_queued/, 'the outbox error-retention test exists');
like($vfs_pool_rs, qr/fn outbox_sync_tracks_hub_revision_for_sequential_edits/, 'the hub-revision two-edit test exists');
like($vfs_pool_rs, qr/fn outbox_enforces_max_entries/, 'the outbox limit test exists');
like($vfs_pool_rs, qr/conflict phone 1700000000000 2/, 'the conflict collision test exists');
like($doc, qr/Pooled virtual filesystem phase 2 review fixes \(2026-12-31, job 00001147/, 'the implementation note records the review fixes');
like($scorecard, qr/Review fixes \(job 00001147\)/, 'the scorecard records the review fixes');

done_testing;
