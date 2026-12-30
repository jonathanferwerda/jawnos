# tests-for: engine/crates/jawnql-storage/ engine/crates/jawnql-storage/src/lib.rs engine/crates/jawnql-storage/src/row.rs engine/crates/jawnql-storage/src/docstore.rs engine/crates/jawnql-storage/src/catalog.rs engine/crates/jawnql-storage/src/btree.rs engine/crates/jawnql-storage/src/table.rs engine/crates/jawnql-storage/Cargo.toml engine/Cargo.lock
# covers:    the jawnql storage core (slice 1, docs/jawnql-format.md 3, 5, 6,
#            8, 10): boot envelope + dual superblock slots, encrypted page
#            frames with codec-encoded payloads, encrypted redo WAL with crash
#            recovery, DEK wrap under K_house, rekey, check, compact, backup
#            and restore, plus the crate's crash/tamper/zero-plaintext tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-storage";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $row = slurp("$crate/src/row.rs");
my $docstore = slurp("$crate/src/docstore.rs");
my $catalog = slurp("$crate/src/catalog.rs");
my $btree = slurp("$crate/src/btree.rs");
my $segment = slurp("$crate/src/segment.rs");
my $table = slurp("$crate/src/table.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-storage"$/m, 'the crate manifest names jawnql-storage');
like($cargo_toml, qr/jawnql-crypto = \{ path = "\.\.\/jawnql-crypto" \}/, 'storage depends on jawnql-crypto');
like($cargo_toml, qr/jawnql-codec = \{ path = "\.\.\/jawnql-codec" \}/, 'storage depends on jawnql-codec');
like($cargo_toml, qr/jawnql-page = \{ path = "\.\.\/jawnql-page" \}/, 'storage depends on jawnql-page');
like($cargo_toml, qr/jawnql-wal = \{ path = "\.\.\/jawnql-wal" \}/, 'storage depends on jawnql-wal');

like($lib, qr/pub const DB_MAGIC: &\[u8; 8\] = b"JAWNQLDB";/, 'boot envelope magic matches the spec');
like($lib, qr/pub const BOOT_ENVELOPE_LEN: usize = 120;/, 'boot envelope is 118 bytes + 2 reserved');
like($lib, qr/pub const WAL_HEADER_LEN: usize = 96;/, 'WAL file header is 96 bytes');
like($lib, qr/pub fn max_payload_size\(/, 'usable page payload size is exposed');
like($lib, qr/pub fn create\(/, 'Store::create is public');
like($lib, qr/pub fn open\(/, 'Store::open is public');
like($lib, qr/pub fn commit\(/, 'Store::commit is public');
like($lib, qr/pub fn checkpoint\(/, 'Store::checkpoint is public');
like($lib, qr/pub fn check\(&self, quick: bool\) -> CheckReport/, 'Store::check returns CheckReport');
like($lib, qr/pub fn compact\(&mut self\)/, 'Store::compact is public');
like($lib, qr/pub fn backup\(&self, dest: &Path\)/, 'Store::backup is public');
like($lib, qr/pub fn restore\(src: &Path, dest: &Path, house_key: &\[u8; 32\]\)/, 'Store::restore is public');
like($lib, qr/pub fn rekey\(&mut self, new_house_key: &\[u8; 32\], new_epoch: u32\)/, 'Store::rekey is public');
like($lib, qr/"PAGE_AAD_MISMATCH"/, 'stable PAGE_AAD_MISMATCH code is carried');
like($lib, qr/"KEY_WRONG"/, 'stable KEY_WRONG code is carried');
like($lib, qr/"SUPERBLOCK_CORRUPT"/, 'stable SUPERBLOCK_CORRUPT code is carried');
like($lib, qr/"WAL_CORRUPT"/, 'stable WAL_CORRUPT code is carried');
like($lib, qr/fn plaintext_never_appears_in_file_or_wal/, 'the zero-plaintext test exists');
like($lib, qr/fn torn_wal_tail_keeps_the_last_durable_commit/, 'the torn-WAL recovery test exists');
like($lib, qr/fn page_swap_between_numbers_fails_authentication/, 'the page-swap test exists');
like($lib, qr/fn tamper_wrong_key_and_page_swap_are_detected/, 'the tamper/wrong-key test exists');
like($lib, qr/fn crash_before_wal_write_leaves_no_commit/, 'the crash-before-WAL test exists');
like($lib, qr/fn crash_partial_wal_batch_keeps_previous_commit/, 'the torn WAL batch test exists');
like($lib, qr/fn crash_mid_checkpoint_pages_recovers_from_wal/, 'the mid-checkpoint crash test exists');
like($lib, qr/fn crash_torn_superblock_slot_falls_back_to_previous_generation/, 'the torn superblock slot test exists');
like($lib, qr/fn crash_after_superblock_before_wal_truncate_replays_idempotently/, 'the idempotent WAL replay test exists');
like($lib, qr/enum CrashPoint/, 'the cfg(test) crash-point harness is defined');
like($lib, qr/fn torn_slot_zero_boot_envelope_falls_back_to_slot_one/, 'the torn slot-0 fallback test exists');
like($lib, qr/fn probe_boot_page_size/, 'open probes slot 1 for page_size when slot 0 is torn');
like($lib, qr/pub struct CacheStats/, 'CacheStats reports live cache counters');
like($lib, qr/pub const DEFAULT_CACHE_LIMIT_BYTES/, 'the default cache limit is named');
like($lib, qr/pub fn cache_limit_bytes\(&self\)/, 'the cache limit is readable');
like($lib, qr/pub fn set_cache_limit_bytes\(&self, limit_bytes: usize\)/, 'the cache limit can be resized');
like($lib, qr/pub fn cache_stats\(&self\) -> CacheStats/, 'cache stats are exposed');
like($lib, qr/fn cache_stats_report_hits_misses_and_resize_evicts_clean_pages/, 'a test pins stats, hits/misses and resize eviction');
like($lib, qr/fn commit_over_cache_limit_checkpoints_and_recycles_the_wal/, 'a test pins checkpoint-on-over-cap');
like($row, qr/pub fn encode_index_key/, 'the row codec exposes the order-preserving index-key encoder (job 00000795)');
like($docstore, qr/pub fn put_document/, 'the doc_store wiring exposes put_document (job 00000719)');
like($docstore, qr/pub fn put_path_index/, 'the first storage path index is built by put_path_index (job 00000719)');
like($docstore, qr/pub fn path_index_lookup/, 'persisted path indexes support exact/prefix/range lookups (job 00000719)');
like($docstore, qr/choose_compression/, 'doc_store overflow placement applies the compression policy (job 00000719)');
like($catalog, qr/pub fn put_catalog/, 'the persistent catalog is stored by put_catalog (job 00000795)');
like($btree, qr/pub fn build_btree_index/, 'the B+tree index is built by build_btree_index (job 00000795)');
like($btree, qr/pub fn btree_insert/, 'incremental B+tree insert without rebuild (job 00000795)');
like($segment, qr/pub fn release_pages/, 'superseded segment pages return to the freelist (job 00000795)');
like($table, qr/pub fn table_insert/, 'storage-backed CRUD inserts rows (job 00000795)');
like($lib, qr/fn checkpoint_recycle_reopen_append_is_not_lost/, 'a test pins the WAL-LSN floor across checkpoint recycle/reopen (job 00000811)');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-storage 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-storage passes') or diag($out);
	like($out, qr/test result: ok\. (?:43) passed/, 'the storage crate unit tests passed');
}

done_testing();
