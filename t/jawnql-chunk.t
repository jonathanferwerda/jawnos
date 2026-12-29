# tests-for: engine/crates/jawnql-chunk engine/crates/jawnql-chunk/src/lib.rs engine/crates/jawnql-chunk/Cargo.toml
# covers:    jawnql slice 8 (job 708) part 1: content-defined gear-hash
#            chunking, seeded xxHash64 chunk ids, the dedupe chunk store
#            with refcount GC, codec-threshold compression (incompressible
#            chunks stay raw), envelope-key wraps, placement policy and
#            the bounded LRU leaf cache, plus the crate's unit tests.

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
