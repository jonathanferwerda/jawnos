# tests-for: engine/crates/jawnql-chunk/ engine/crates/jawnql-chunk/src/lib.rs engine/crates/jawnql-chunk/Cargo.toml
# covers:    jawnql slice 8 (job 708) part 1: content-defined gear-hash
#            chunking, seeded xxHash64 chunk ids, the dedupe chunk store
#            with refcount GC, codec-threshold compression (incompressible
#            chunks stay raw), envelope-key wraps, placement policy and
#            the bounded LRU leaf cache; part 2 (job 798): node-role
#            assignment, dynamic hub ranking/selection with fallback
#            order, per-collection compression policies, per-device
#            envelope add/revoke, and the deferred-maintenance gate,
#            plus the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-chunk";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-chunk"$/m, 'the crate manifest names jawnql-chunk');
like($cargo_toml, qr/jawnql-codec/, 'chunk depends on the codec crate');
like($cargo_toml, qr/jawnql-crypto/, 'chunk depends on the crypto crate');
like($lib, qr/pub fn xxhash64\(/, 'xxHash64 is public');
like($lib, qr/pub fn chunk_id\(/, 'chunk id addressing is public');
like($lib, qr/pub struct Chunker/, 'content-defined chunker is public');
like($lib, qr/pub struct ChunkStore/, 'dedupe chunk store is public');
like($lib, qr/CHUNK_MISSING/, 'missing-chunk stable code is carried');
like($lib, qr/CHUNK_CORRUPT/, 'corrupt-chunk stable code is carried');
like($lib, qr/meets_threshold/, 'codec savings threshold is applied');
like($lib, qr/incompressible/, 'incompressible detection is present');
like($lib, qr/pub struct EnvelopeWrap/, 'envelope wraps are public');
like($lib, qr/pub struct PlacementPolicy/, 'placement policy is public');
like($lib, qr/pub struct BoundedCache/, 'bounded leaf cache is public');
like($lib, qr/content-defined/i, 'content-defined chunking is documented');
like($lib, qr/pub enum NodeRole/, 'node roles are public');
like($lib, qr/pub fn assign_role\(/, 'role assignment from measured facts is public');
like($lib, qr/pub fn rank_hubs\(/, 'ordered hub fallback ranking is public');
like($lib, qr/pub fn select_hub\(/, 'dynamic hub selection is public');
like($lib, qr/disconnects_last_month/, 'hub selection consumes last-month disconnect counts');
like($lib, qr/pub struct CompressionPolicies/, 'per-collection compression policies are public');
like($lib, qr/pub fn store_blob_with\(/, 'per-collection compression stance reaches the store');
like($lib, qr/pub fn revoke_envelope\(/, 'per-device envelope revocation is public');
like($lib, qr/pub fn maintenance_decision\(/, 'deferred-maintenance gate is public');
like($lib, qr/pub fn keyed_chunk_id\(/, 'keyed chunk ids are public');
like($lib, qr/pub struct DeviceKey/, 'device/machine envelope KEK is public');
like($lib, qr/pub fn generate_encrypted\(/, 'encrypted chunk stores are constructible');
like($lib, qr/pub fn seal_envelope\(/, 'device envelope sealing is public');
like($lib, qr/pub fn open_envelope\(/, 'device envelope opening is public');
like($lib, qr/pub fn rekey_envelope\(/, 'per-device envelope rekey is public');
like($lib, qr/CHUNK_CRYPTO/, 'crypto failures have a stable code');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-chunk 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-chunk passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the chunk crate unit tests passed');
}

done_testing();
