# tests-for: engine/crates/jawnql-service/src/statefs.rs engine/crates/jawnql-service/src/lib.rs lib/JawnOS/DB.pm docs/j-kernel.md
# covers:    j-kernel slice 7 (job 00001130): the JawnQL state filesystem —
#            typed objects plus content-addressed blob extents over the
#            durable MVCC store on the state partition, encryption at rest,
#            WAL/MVCC power-cut recovery, the namespace/URI shim in DB.pm, a
#            migrated small dataset and a peer sync round trip.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-service";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $statefs = slurp("$crate/src/statefs.rs");
like($statefs, qr/pub struct StateFs\b/, 'the state filesystem struct exists');
like($statefs, qr/pub fn open\(/, 'the state filesystem opens on a state directory');
like($statefs, qr/use jawnql_txn::durable::\{[^}]*DurableTxnStore/, 'it stores objects in the durable MVCC store');
like($statefs, qr/pub fn put_object\(/, 'typed objects are written');
like($statefs, qr/pub fn get_object\(/, 'typed objects are read back');
like($statefs, qr/pub enum ObjectKind/, 'objects are typed');
like($statefs, qr/pub fn put_blob\(/, 'blobs are written as chunk extents');
like($statefs, qr/pub fn get_blob\(/, 'blobs are assembled and verified');
like($statefs, qr/keyed_chunk_id\(&self\.chunk_key,/, 'chunks are addressed by keyed content address');
like($statefs, qr/Chunker::new\(1024, 4095, 16 \* 1024\)/, 'blobs are split by the content-defined chunker (16 KiB max so one chunk fits a durable page)');
like($statefs, qr/pub fn resolve\(/, 'the namespace shim resolves a path to a node');
like($statefs, qr/pub fn readdir\(/, 'and lists namespace children');
like($statefs, qr/pub fn migrate_dataset\(/, 'a small JawnOS dataset migrates in one commit');
like($statefs, qr/pub fn simulate_torn_wal\(/, 'a torn WAL tail can be injected for the power-cut proof');
like($statefs, qr/pub fn sync_to\(/, 'the peer sync round trip exists');
like($statefs, qr/pub const URI_SCHEME: &str = "jawnos-state:\/\/";/, 'the namespace URI scheme is fixed');
like($statefs, qr/fn statefs_survives_power_cut_torn_wal/, 'a crate test proves power-cut recovery');
like($statefs, qr/fn statefs_peer_sync_round_trip/, 'a crate test proves the peer sync round trip');
like($statefs, qr/fn statefs_migrates_small_dataset/, 'a crate test proves dataset migration');
like($statefs, qr/fn statefs_blob_is_content_addressed_and_round_trips/, 'a crate test proves blob content addressing');
like($statefs, qr/pub const MAX_RECORD_PAYLOAD: usize = 64 \* 1024;/, 'replicated record payloads are capped');
like($statefs, qr/pub const MAX_APPLY_PAYLOAD: usize = 4 \* 1024 \* 1024;/, 'the per-call apply payload is capped');
like($statefs, qr/keyed_chunk_id\(&self\.chunk_key, &record\.payload\) != id/, 'apply re-verifies each replicated chunk content address');
like($statefs, qr/StateFsError::TooLarge/, 'over-cap records are refused');
like($statefs, qr/fn statefs_apply_changes_refuses_hostile_records/, 'a crate test proves hostile replicated records are refused');

my $lib = slurp("$crate/src/lib.rs");
like($lib, qr/^pub mod statefs;$/m, 'the service crate exports the statefs module');
like($lib, qr/#\[cfg\(feature = "service"\)\]\npub mod statefs;/, 'statefs is gated on the service feature');

my $db = slurp("$root/lib/JawnOS/DB.pm");
like($db, qr/sub statefs_normalize_path \{/, 'DB.pm provides the namespace path normalizer');
like($db, qr/sub statefs_uri \{/, 'DB.pm provides the namespace URI builder');
like($db, qr/sub statefs_parse_uri \{/, 'DB.pm parses the namespace URI');
like($db, qr/jawnos-state:\/\//, 'the URI scheme names the state namespace');

my $doc = slurp("$root/docs/j-kernel.md");
like($doc, qr/### Slice 7 — JawnQL as the state filesystem.*statefs\.rs/s, 'the roadmap records the state filesystem');

# --- Perl namespace shim (pure helpers) -------------------------------------
require JawnOS::DB;
is(JawnOS::DB::statefs_normalize_path('/settings/clock_timezone'), '/settings/clock_timezone',
	'a namespace path normalizes');
is(JawnOS::DB::statefs_normalize_path('/'), '/', 'the root path is valid');
is(JawnOS::DB::statefs_normalize_path('settings/x'), undef, 'a relative path is refused');
is(JawnOS::DB::statefs_normalize_path('/a/../b'), undef, 'a parent segment is refused');
is(JawnOS::DB::statefs_normalize_path('/a//b'), undef, 'an empty segment is refused');
is(JawnOS::DB::statefs_normalize_path('/a/'), undef, 'a trailing slash is refused');
is(JawnOS::DB::statefs_uri('/notes/1'), 'jawnos-state:///notes/1', 'a path builds its namespace URI');
is(JawnOS::DB::statefs_parse_uri('jawnos-state:///notes/1'), '/notes/1', 'a namespace URI parses back to its path');
is(JawnOS::DB::statefs_parse_uri('jawnos-state:///../etc/passwd'), undef, 'a traversal URI is refused');
is(JawnOS::DB::statefs_parse_uri('sqlite:///x'), undef, 'a foreign URI is refused');
is(JawnOS::DB::statefs_kind_for_path('/media/photo.raw'), 'blob', 'a media path resolves as a blob');
is(JawnOS::DB::statefs_kind_for_path('/notes/1.json'), 'json', 'a json path resolves as json');
is(JawnOS::DB::statefs_kind_for_path('/settings/clock_timezone'), 'text', 'a plain path resolves as text');

# --- crate unit tests --------------------------------------------------------
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-service --lib statefs 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-service statefs passes') or diag($out);
	like($out, qr/test statefs::tests::statefs_survives_power_cut_torn_wal \.\.\. ok/, 'the power-cut recovery test ran');
	like($out, qr/test statefs::tests::statefs_peer_sync_round_trip \.\.\. ok/, 'the peer sync round-trip test ran');
}

done_testing();
