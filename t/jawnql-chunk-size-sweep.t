#!/usr/bin/perl
# tests-for: engine/crates/jawnql-chunk/examples/chunk_size_sweep.rs engine/crates/jawnql-chunk/tests/chunk_size_sweep.rs docs/jawnql.md docs/jawnql-scorecard.md engine/crates/jawnql-chunk/src/lib.rs
# covers:    jawnql pooled VFS phase 1 chunk-size sweep measurement (job 00001137,
#            docs/jawnql.md decision 25 open question): candidate chunk profiles
#            256 KiB / 1 MiB / 4 MiB (min = target/4, mask = target-1, max =
#            target*4) plus the crate default over deterministic media-shaped
#            data, dedupe + Auto compression storage saved, chunk-size
#            distribution, the recommended 1 MiB profile and the recorded
#            scorecard/docs measurement, plus the crate tests.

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
my $example = slurp("$crate/examples/chunk_size_sweep.rs");
my $crate_test = slurp("$crate/tests/chunk_size_sweep.rs");
my $doc = slurp("$root/docs/jawnql.md");
my $scorecard = slurp("$root/docs/jawnql-scorecard.md");

isnt(length $example, 0, 'the chunk-size sweep example exists');
like($example, qr/jawnql-chunk-sweep\/1/, 'the example prints its sweep schema');
like($example, qr/fn media_blob\(/, 'the example builds deterministic media-shaped data');
like($example, qr/Chunker::new\(64 \* 1024, 256 \* 1024 - 1, 1024 \* 1024\)/, 'the 256 KiB candidate profile is in the sweep');
like($example, qr/Chunker::new\(256 \* 1024, 1024 \* 1024 - 1, 4 \* 1024 \* 1024\)/, 'the 1 MiB candidate profile is in the sweep');
like($example, qr/Chunker::new\(1024 \* 1024, 4 \* 1024 \* 1024 - 1, 16 \* 1024 \* 1024\)/, 'the 4 MiB candidate profile is in the sweep');
like($example, qr/Chunker::default_profile\(\)/, 'the crate default profile is the sweep baseline');
like($example, qr/Compression::Auto/, 'the sweep measures Auto compression (dedupe + compression storage saved)');

isnt(length $crate_test, 0, 'the chunk-size sweep crate test exists');
like($crate_test, qr/fn design_target_profile_bounds_match_the_vfs_design/, 'a crate test pins the design target profile bounds');
like($crate_test, qr/fn sweep_chunk_counts_shrink_with_target_and_dedupe_round_trips/, 'a crate test pins chunk-count shrinkage, dedupe and round-trip');
like($crate_test, qr/fn incompressible_media_stays_raw_and_never_bloats/, 'a crate test pins the incompressible raw fallback');

like($doc, qr/Chunk-size sweep \(decision 25 open question resolved, job 00001137/, 'docs/jawnql.md records the sweep increment');
like($doc, qr/Recommendation: the design's 1 MiB target \(min 256 KiB, mask\s+`0xFFFFF`, max 4 MiB\)/, 'docs/jawnql.md records the 1 MiB recommended profile');
like($doc, qr/2,048\.0 \/ 2,348\.6 \/ 3,144\.9/, 'docs/jawnql.md records the 1 MiB measurement row');
like($scorecard, qr/Pooled VFS chunk-size sweep \(job 00001137\)/, 'docs/jawnql-scorecard.md records the sweep measurement');
like($scorecard, qr/8,192\.0 \/ 4,317\.7 \/ 16,384\.0/, 'the scorecard records the 4 MiB measurement row');
like($lib, qr/pub struct Chunker/, 'the chunker is public for the sweep');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-chunk 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-chunk passes') or diag($out);
	like($out, qr/sweep_chunk_counts_shrink_with_target_and_dedupe_round_trips \.\.\. ok/, 'the chunk-size sweep crate test passed');
	like($out, qr/incompressible_media_stays_raw_and_never_bloats \.\.\. ok/, 'the incompressible-media crate test passed');
}

done_testing();
