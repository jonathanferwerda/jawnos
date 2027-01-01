# tests-for: docs/jawnql.md docs/AGENTS-facts.md docs/jawnql-scorecard.md docs/roadmap.md engine/crates/jawnql-chunk/src/vfs.rs engine/crates/jawnql-chunk/src/vfs_pool.rs engine/crates/jawnql-chunk/src/vfs_client.rs engine/crates/jawnql-chunk/src/vfs_fuse.rs engine/crates/jawnql-chunk/src/lib.rs engine/crates/jawnql-chunk/Cargo.toml engine/crates/jawnql-service/src/vfs.rs engine/crates/jawnql-service/src/lib.rs engine/crates/jawnql-service/src/transport.rs engine/crates/jawnql-service/Cargo.toml scripts/jawnos-vfsd.pl engine/crates/jawnql-chunk/examples/vfs_prototype.rs engine/crates/jawnql-chunk/examples/vfs_phase2.rs engine/crates/jawnql-chunk/examples/vfs_phase3_fuse.rs engine/crates/jawnql-storage/src/xattrs.rs engine/crates/jawnql-storage/src/lib.rs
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
my $client_rs = slurp('engine/crates/jawnql-chunk/src/vfs_client.rs');
my $fuse_rs = slurp('engine/crates/jawnql-chunk/src/vfs_fuse.rs');
my $fuse_example = slurp('engine/crates/jawnql-chunk/examples/vfs_phase3_fuse.rs');
my $roadmap = slurp('docs/roadmap.md');
my $chunk_cargo = slurp('engine/crates/jawnql-chunk/Cargo.toml');
my $vfs_service_rs = slurp('engine/crates/jawnql-service/src/vfs.rs');
my $service_lib_rs = slurp('engine/crates/jawnql-service/src/lib.rs');
my $service_transport_rs = slurp('engine/crates/jawnql-service/src/transport.rs');
my $vfsd = slurp('scripts/jawnos-vfsd.pl');
my $storage_lib_rs = slurp('engine/crates/jawnql-storage/src/lib.rs');
my $xattrs_rs = slurp('engine/crates/jawnql-storage/src/xattrs.rs');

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
# --- phase 3 (job 00001148): VfsClient seam, FUSE dispatcher, media path -------
like($client_rs, qr/pub const VFS_CLIENT_VERSION: u32 = 1/, 'the VfsClient seam version is pinned');
like($client_rs, qr/pub const VFS_ROOT_TABLE: &str = "vfs_root"/, 'the vfs_root table is declared');
like($client_rs, qr/pub const VFS_ROOT_COLUMNS: &str = "path_id, owner_app, collection, visibility"/, 'vfs_root carries app/collection/visibility');
like($client_rs, qr/CREATE TABLE IF NOT EXISTS vfs_root/, 'the vfs_root DDL is present');
like($client_rs, qr/pub enum Visibility/, 'root visibility policy is public');
like($client_rs, qr/Visibility::(Private|Sealed|Shared)/, 'private/sealed/shared visibility rules are implemented');
like($client_rs, qr/pub struct VfsIdentity/, 'the caller identity is modelled');
like($client_rs, qr/SVC_SHUNNED/, 'shun refusal is a stable error');
like($client_rs, qr/pub struct VfsClient/, 'the VfsClient seam is public');
like($client_rs, qr/pub fn resolve\(/, 'resolve is on the seam');
like($client_rs, qr/pub fn readdir\(/, 'readdir is on the seam');
like($client_rs, qr/pub fn open_read\(/, 'open(read) is on the seam');
like($client_rs, qr/pub fn open_write\(/, 'open(write/create) is on the seam');
like($client_rs, qr/pub fn read\(/, 'range read is on the seam');
like($client_rs, qr/pub fn write\(/, 'write staging is on the seam');
like($client_rs, qr/pub fn commit\(/, 'CAS commit is on the seam');
like($client_rs, qr/pub fn rename\(/, 'rename is on the seam');
like($client_rs, qr/pub fn unlink\(/, 'unlink is on the seam');
like($client_rs, qr/pub fn mkdir\(/, 'mkdir is on the seam');
like($client_rs, qr/pub fn getxattr\(/, 'getxattr is on the seam');
like($client_rs, qr/pub fn setxattr\(/, 'setxattr is on the seam');
like($client_rs, qr/pub fn removexattr\(/, 'removexattr is on the seam');
like($client_rs, qr/pub fn listxattr\(/, 'listxattr is on the seam');
like($client_rs, qr/pub fn statfs\(/, 'statfs is on the seam');
like($client_rs, qr/pub fn materialize_read\(/, 'materialize-on-read fallback exists');
like($client_rs, qr/pub fn materialize_write\(/, 'materialize-on-write fallback exists');
like($client_rs, qr/pub fn acquire_lease\(/, 'the exclusive lease fallback exists');
like($client_rs, qr/pub const PREFETCH_CHUNKS: usize = 4/, 'range reads prefetch the next four chunks');
like($client_rs, qr/user\.jawnos\./, 'only user.jawnos.<key> xattrs map');
like($client_rs, qr/pub fn link\(/, 'hardlink request is handled');
like($client_rs, qr/CrossDevice\("hardlinks are refused \(EXDEV\/ENOTSUP\)/, 'hardlinks are refused EXDEV');
like($client_rs, qr/pub fn symlink\(/, 'symlinks are created inside the namespace');
like($client_rs, qr/pub fn read_link\(/, 'symlink targets are read');
like($client_rs, qr/pub const MEDIA_APP_ROOT: &str = "\/apps\/photos"/, 'the photo/video app path root is declared');
like($client_rs, qr/pub fn media_put\(/, 'the photo/video app path writes through the seam');
like($client_rs, qr/pub fn media_get\(/, 'the photo/video app path reads through the seam');
like($client_rs, qr/fn seam_resolves_reads_and_commits_cas_with_posix_fidelity/, 'the seam round-trip/CAS test exists');
like($client_rs, qr/fn visibility_owner_write_checks_and_shun_refusal/, 'the visibility/shun test exists');
like($client_rs, qr/fn range_read_fetches_manifest_chunks_and_prefetches_next_four/, 'the range/prefetch test exists');
like($client_rs, qr/fn materialize_lease_fallback_blocks_second_writer_and_releases/, 'the materialize lease test exists');
like($client_rs, qr/pub const PREFETCH_CACHE_MAX: usize = 16/, 'the prefetch cache is bounded');
like($client_rs, qr/Conflict\(String\)/, 'the rename/CAS conflict error is modelled');
like($client_rs, qr/"EEXIST"/, 'the conflict code is EEXIST');
like($client_rs, qr/fn review_edge_cases_are_pinned/, 'the review edge-case test exists');
like($vfs_rs, qr/pub fn get_xattr\(/, 'xattrs are stored on the namespace node');
like($vfs_rs, qr/pub fn set_xattr\(/, 'xattrs can be set on the namespace node');
like($vfs_rs, qr/pub fn remove_xattr\(/, 'xattrs can be removed from the namespace node');
like($vfs_rs, qr/pub fn list_xattr\(/, 'xattrs can be listed from the namespace node');
like($fuse_rs, qr/pub const EEXIST: i32 = 17/, 'EEXIST is mapped in the FUSE errno table');

# --- phase 3 remainder (job 00001170): service framing + vfsd check --------
like($vfs_service_rs, qr/pub const VFS_OPCODE_TAG: u8 = 17/, 'the VFS socket opcode tag is reserved');
like($vfs_service_rs, qr/pub const VFS_WIRE_VERSION: u16 = 1/, 'the VFS wire version is pinned');
like($vfs_service_rs, qr/pub enum VfsRequest/, 'the VFS request set is public');
like($vfs_service_rs, qr/pub enum VfsResponse/, 'the VFS response set is public');
like($vfs_service_rs, qr/pub struct VfsRefusal/, 'the stable refusal code type is public');
like($vfs_service_rs, qr/pub struct VfsService/, 'the VFS service handler is public');
like($vfs_service_rs, qr/pub fn handle_body\(/, 'the service decodes/wire-handles a VFS body');
like($vfs_service_rs, qr/pub fn apply_shun\(/, 'the --shun-file snapshot applies SVC_SHUNNED');
like($vfs_service_rs, qr/pub fn declare_root\(/, 'the service declares vfs_root roots');
like($vfs_service_rs, qr/SVC_SHUNNED/, 'the shun refusal code is used');
like($vfs_service_rs, qr/VfsRequest::Commit/, 'CAS commit is on the service frame');
like($vfs_service_rs, qr/VfsRequest::SetXattr/, 'xattr set is on the service frame');
like($vfs_service_rs, qr/VfsRequest::GetXattr/, 'xattr get is on the service frame');
like($vfs_service_rs, qr/fn vfs_request_wire_round_trips_every_op/, 'the wire round-trip test exists');
like($vfs_service_rs, qr/fn service_enforces_identity_shun_visibility_and_cas/, 'the identity/shun/access/CAS test exists');
like($vfs_service_rs, qr/fn service_cas_commit_reports_written_noop_and_conflict/, 'the CAS outcome test exists');
like($vfsd, qr/fuse_feature => 1/, 'jawnos-vfsd reports the dependency-free fuse feature');
like($vfsd, qr/session_ring => 'implemented'/, 'jawnos-vfsd reports the implemented session ring');
like($vfsd, qr/session_loop => 'vfs_fuse::FuseSession::run_loop'/, 'jawnos-vfsd names the FUSE session loop');
like($vfsd, qr/fusermount3_cmd/, 'jawnos-vfsd builds the rootless fusermount3 mount command');
like($vfsd, qr/local_passthrough_cmd/, 'jawnos-vfsd plans the /local bind pass-through');
like($vfsd, qr/--session/, 'jawnos-vfsd has a foreground session command');
like($vfsd, qr/fusermount3/, 'jawnos-vfsd checks rootless fusermount3');
like($vfsd, qr/\/dev\/fuse/, 'jawnos-vfsd checks /dev/fuse');
like($doc, qr/Phase 3 remainder increment \(2026-12-31, job 00001170\)/, 'the phase-3 remainder note is recorded');
like($doc, qr/VFS_OPCODE_TAG/, 'the doc names the VFS socket opcode tag');
like($facts, qr/Phase 3 remainder \(job 00001170\)/, 'the facts summary carries the phase-3 remainder');
like($scorecard, qr/VFS phase 3 remainder \(job 00001170\)/, 'the scorecard records the phase-3 remainder row');
like($service_lib_rs, qr/Vfs = 17/, 'Opcode::Vfs = 17 is registered');
like($service_lib_rs, qr/17 => Some\(Opcode::Vfs\)/, 'the VFS opcode tag decodes');
like($service_lib_rs, qr/fn vfs\(&mut self, payload: &\[u8\]\)/, 'ServiceHandler has a VFS seam default');
like($service_lib_rs, qr/Opcode::Vfs => match self\.authenticated_payload/, 'Core dispatches Opcode::Vfs authenticated');
like($service_transport_rs, qr/pub fn vfs\(/, 'the transport client has a VFS request method');
like($service_transport_rs, qr/Opcode::Vfs/, 'the transport sends Opcode::Vfs');
like($vfs_service_rs, qr/impl crate::ServiceHandler for VfsService/, 'VfsService implements ServiceHandler');
like($vfs_service_rs, qr/ServiceError::Shunned/, 'SVC_SHUNNED maps to ServiceError::Shunned');
like($vfs_service_rs, qr/fn opcode_vfs_dispatch_goes_through_core_and_shuns/, 'the Core VFS opcode dispatch test exists');
like($doc, qr/Phase 3 remainder part 2 \(2026-12-31, job 00001183\)/, 'the phase-3 remainder part 2 note is recorded');
like($facts, qr/Phase 3 remainder part 2 \(job 00001183\)/, 'the facts summary carries the phase-3 remainder part 2');
like($scorecard, qr/VFS phase 3 remainder part 2 \(job 00001183\)/, 'the scorecard records the phase-3 remainder part 2 row');
like($vfs_rs, qr/pub fn paths\(/, 'the namespace exposes its path map');
like($vfs_rs, qr/pub fn put_symlink\(/, 'symlink nodes are created in the namespace');
like($vfs_rs, qr/pub fn read_link\(/, 'symlink targets are read from the manifest');
like($chunk_cargo, qr/^fuse = \[\]/m, 'the FUSE mounter is feature-gated and dependency-free');
like($fuse_rs, qr/#!\[cfg\(feature = "fuse"\)\]/, 'vfs_fuse compiles only under the fuse feature');
like($fuse_rs, qr/pub struct FuseDispatcher/, 'the low-level FUSE dispatcher is public');
like($fuse_rs, qr/pub enum FuseOp/, 'the FUSE op set is public');
like($fuse_rs, qr/pub enum FuseReply/, 'the FUSE reply set is public');
like($fuse_rs, qr/pub const ENOENT: i32 = 2/, 'ENOENT is mapped');
like($fuse_rs, qr/pub const EACCES: i32 = 13/, 'EACCES is mapped');
like($fuse_rs, qr/pub const EXDEV: i32 = 18/, 'EXDEV is mapped');
like($fuse_rs, qr/pub const ENOTSUP: i32 = 95/, 'ENOTSUP is mapped');
like($fuse_rs, qr/pub fn mount_rootless\(/, 'the rootless fusermount3 mount helper exists');
like($fuse_rs, qr/fusermount3/, 'rootless fusermount3 is used');
like($fuse_rs, qr/\/dev\/fuse/, '/dev/fuse is checked');
like($fuse_rs, qr/fn fuse_dispatcher_reads_writes_commits_and_maps_posix_errors/, 'the FUSE dispatcher test exists');
like($doc, qr/Phase 3 implementation: VfsClient seam, FUSE 3 dispatcher and photo\/video path \(2026-12-31, job 00001148\)/, 'the phase-3 implementation note is recorded');
like($doc, qr/VfsClient seam/, 'the doc names the VfsClient seam');
like($doc, qr/vfs_root\(path_id, owner_app, collection, visibility\)/, 'the doc names the vfs_root schema');
like($facts, qr/Phase 3 implementation \(job 00001148\)/, 'the facts summary carries phase 3');
like($scorecard, qr/VFS phase 3 seam, FUSE dispatcher and media path \(job 00001148\)/, 'the scorecard records the phase-3 seam row');

# --- phase 3 remainder part 3 (job 00001193): typed transport VfsClient + synced xattrs ----
like($vfs_service_rs, qr/pub fn decode\(input: &\[u8\]\)/, 'the VFS response body decodes');
like($vfs_service_rs, qr/pub struct VfsTransportClient/, 'the typed transport VfsClient wrapper is public');
like($vfs_service_rs, qr/pub enum VfsTransportError/, 'the typed transport error is public');
like($vfs_service_rs, qr/pub fn from_parts\(/, 'the wrapper wraps an authenticated transport client');
like($vfs_service_rs, qr/pub fn request\(&mut self, request: &VfsRequest\)/, 'the wrapper encodes requests and decodes replies');
like($vfs_service_rs, qr/VfsTransportClient<crate::transport::LocalStream>/, 'the wrapper connects over the local stream');
like($vfs_service_rs, qr/pub fn resolve\(&mut self, path: &str\)/, 'typed resolve is on the transport wrapper');
like($vfs_service_rs, qr/pub fn setxattr\(/, 'typed setxattr is on the transport wrapper');
like($vfs_service_rs, qr/pub fn statfs\(/, 'typed statfs is on the transport wrapper');
like($vfs_service_rs, qr/fn vfs_response_wire_round_trips_every_variant/, 'the response round-trip test exists');
like($vfs_service_rs, qr/fn typed_transport_vfs_client_round_trips_over_the_local_socket/, 'the socket transport round-trip test exists');
like($vfs_service_rs, qr/fn storage_synced_xattrs_document_survives_service_restart/, 'the synced xattrs restart test exists');
like($vfs_service_rs, qr/pub fn xattrs_document\(/, 'the service snapshots the xattrs document');
like($vfs_service_rs, qr/pub fn restore_xattrs_document\(/, 'the service restores the xattrs document');
like($vfs_service_rs, qr/pub fn sync_xattrs_to_store\(/, 'the service syncs the document to a store');
like($vfs_service_rs, qr/pub fn load_xattrs_from_store\(/, 'the service loads the document from a store');
like($vfs_service_rs, qr/pub fn attach_xattr_store\(/, 'the service keeps the document in step durably');
like($storage_lib_rs, qr/pub mod xattrs;/, 'jawnql-storage declares the xattrs module');
like($xattrs_rs, qr/pub struct XattrDocument/, 'the synced xattrs document is public');
like($xattrs_rs, qr/pub const XATTR_DOCUMENT_MAX: usize = 64 \* 1024/, 'the document size cap matches the VFS seam');
like($xattrs_rs, qr/pub fn put_xattrs_document\(/, 'the storage stores the xattrs document');
like($xattrs_rs, qr/pub fn read_xattrs_document\(/, 'the storage reads the xattrs document');
like($xattrs_rs, qr/fn xattrs_document_survives_checkpoint_and_reopen/, 'the xattrs document survives reopen');
like($doc, qr/Phase 3 remainder part 3 \(2027-01-01, job 00001193\)/, 'the phase-3 remainder part 3 note is recorded');
like($doc, qr/VfsTransportClient/, 'the doc names the typed transport wrapper');
like($doc, qr/XattrDocument/, 'the doc names the synced xattrs document');
like($facts, qr/Phase 3 remainder part 3 \(job 00001193\)/, 'the facts summary carries the phase-3 remainder part 3');
like($scorecard, qr/VFS phase 3 remainder part 3 \(job 00001193\)/, 'the scorecard records the phase-3 remainder part 3');

# --- Backup and IDE app paths on VFS (job 00001195) ------------------------
like($client_rs, qr/pub fn read_file\(/, 'whole-file read is on the VFS seam');
like($client_rs, qr/pub fn write_file\(/, 'whole-file write is on the VFS seam');
like($client_rs, qr/pub const IDE_APP_ROOT: &str = "\/apps\/ide"/, 'the IDE app path root is declared');
like($client_rs, qr/pub fn declare_ide_root\(/, 'the IDE root is declared under /apps/ide');
like($client_rs, qr/pub fn ide_put\(/, 'the IDE app path writes through the seam');
like($client_rs, qr/pub fn ide_get\(/, 'the IDE app path reads through the seam');
like($client_rs, qr/fn ide_and_backup_whole_file_paths_ride_the_seam/, 'the IDE and Backup whole-file seam test exists');
like($doc, qr/Backup and IDE app paths on VFS \(2027-01-01, job 00001195\)/, 'the Backup/IDE VFS note is recorded');
like($facts, qr/Backup and IDE app paths \(job 00001195\)/, 'the facts summary carries the Backup/IDE app paths');
like($scorecard, qr/VFS Backup and IDE app paths \(job 00001195\)/, 'the scorecard records the Backup/IDE app paths');

# --- phase 3 FUSE session ring loop (job 00001194) ---------------------------------------
like($fuse_rs, qr/pub const FUSE_KERNEL_VERSION: u32 = 7/, 'the FUSE kernel protocol major version is pinned');
like($fuse_rs, qr/pub const FUSE_KERNEL_MINOR_VERSION: u32 = 31/, 'the FUSE kernel protocol minor version is pinned');
like($fuse_rs, qr/pub const FUSE_OP_INIT: u32 = 26/, 'the FUSE INIT opcode is pinned');
like($fuse_rs, qr/pub const FUSE_OP_READDIR: u32 = 28/, 'the FUSE READDIR opcode is pinned');
like($fuse_rs, qr/pub struct FuseSession/, 'the FUSE session ring is public');
like($fuse_rs, qr/pub fn run_loop</, 'the session ring loop is public');
like($fuse_rs, qr/pub fn handle_request\(/, 'one raw request is decoded/dispatched/encoded in one call');
like($fuse_rs, qr/pub struct FuseInodes/, 'the nodeid table is public');
like($fuse_rs, qr/pub struct InProcessRing/, 'the in-process ring exists for hosts without /dev/fuse');
like($fuse_rs, qr/pub fn encode_request\(/, 'raw kernel requests can be seeded');
like($fuse_rs, qr/pub fn decode_reply\(/, 'raw replies can be decoded');
like($fuse_rs, qr/pub fn mount_rootless_session\(/, 'the live rootless mount is public');
like($fuse_rs, qr/pub struct MountedFuseSession/, 'the mounted session type is public');
like($fuse_rs, qr/_FUSE_COMMFD/, 'the fusermount3 fd handover uses _FUSE_COMMFD');
like($fuse_rs, qr/SCM_RIGHTS/, 'the /dev/fuse fd is received over SCM_RIGHTS');
like($fuse_rs, qr/fn fuse_session_ring_loop_serves_kernel_requests_in_process/, 'the in-process ring test exists');
like($fuse_rs, qr/fn repeated_file_helper_repeats_pattern_manifest_and_reads_back/, 'the repeated-file helper test exists');
like($vfs_rs, qr/pub fn put_repeated_file\(/, 'the repeated-file helper is public');
like($fuse_example, qr/vfs_phase3_fuse/, 'the phase-3 FUSE example is named');
like($fuse_example, qr/--mount/, 'the example takes a live mount point');
like($fuse_example, qr/seq_4gib_read/, 'the example prints the 4 GiB sequential read measurement');
like($fuse_example, qr/random_seek_open/, 'the example prints the random seek/open measurement');
like($fuse_example, qr/write_commit/, 'the example prints the write/commit measurement');
like($doc, qr/Phase 3 FUSE session ring loop \(2027-01-01, job 00001194\)/, 'the phase-3 FUSE session ring note is recorded');
like($facts, qr/Phase 3 FUSE session ring \(job 00001194\)/, 'the facts summary carries the FUSE session ring');
like($scorecard, qr/VFS phase 3 FUSE session ring \(job 00001194\)/, 'the scorecard records the FUSE session ring measurement');
like($scorecard, qr/268\.0 MiB\/s/, 'the scorecard records the measured 4 GiB sequential read rate');
like($scorecard, qr/per-op stat 37\.8/, 'the scorecard records the measured per-op cost');
like($scorecard, qr/59,828 requests/, 'the scorecard records the measured session request count');
like($doc, qr/session_ring => implemented/, 'the doc records the implemented session ring');

# --- phase 3 closeout (job 00001183) ------------------------------------------------
like($doc, qr/Pooled virtual filesystem phase 3 closeout \(2027-01-01, job 00001183\)/, 'the phase-3 closeout note is recorded');
like($facts, qr/Phase 3 closeout \(job 00001183\)/, 'the facts summary carries the closeout');
like($roadmap, qr/VFS phase 3 closed 2027-01-01/, 'the roadmap records the VFS phase 3 closeout');

# --- phase 2 umbrella closeout (job 00001083) -----------------------------------------
like($doc, qr/jawnql phase 2 umbrella closeout \(2027-01-01, job 00001083, Worf\)/, 'the phase 2 umbrella closeout slice-log note is recorded');
like($doc, qr/Phase 2 umbrella closeout \(2027-01-01, job 00001083\)/, 'the phase 2 umbrella status closeout is recorded');
like($facts, qr/Phase 2 umbrella closeout \(job 00001083\)/, 'the facts summary carries the phase 2 closeout');
like($roadmap, qr/phase 2 umbrella 00001083 closed 2027-01-01/, 'the roadmap records the phase 2 closeout');

done_testing;
