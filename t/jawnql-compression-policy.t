#!/usr/bin/perl
# tests-for: engine/crates/jawnql-chunk/examples/compression_policy.rs engine/crates/jawnql-chunk/tests/compression_policy.rs docs/jawnql.md docs/jawnql-scorecard.md engine/crates/jawnql-chunk/src/lib.rs
# covers:    jawnql pooled VFS per-collection compression policy (job 00001141,
#            docs/jawnql.md decision 25 open question): Auto (lz4, >=12.5%
#            threshold) vs Raw per collection over deterministic media-shaped,
#            incompressible and compressible data at the VFS 1 MiB chunk
#            profile, the Auto-by-default + Raw-override policy decision, the
#            recorded scorecard/docs measurement, and the crate tests.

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
my $example = slurp("$crate/examples/compression_policy.rs");
my $crate_test = slurp("$crate/tests/compression_policy.rs");
my $doc = slurp("$root/docs/jawnql.md");
my $scorecard = slurp("$root/docs/jawnql-scorecard.md");

isnt(length $example, 0, 'the compression-policy example exists');
like($example, qr/jawnql-chunk-compression-policy\/1/, 'the example prints its policy schema');
like($example, qr/fn media_blob\(/, 'the example builds deterministic media-shaped data');
like($example, qr/fn text_blob\(/, 'the example builds deterministic compressible archive text');
like($example, qr/fn random_blob\(/, 'the example builds deterministic incompressible media');
like($example, qr/CompressionPolicies::new\(Compression::Auto\)/, 'the example measures the Auto-default policy');
like($example, qr/policies\.set\("media-raw", Compression::Raw\)/, 'the example exercises a per-collection Raw override');
like($example, qr/Compression::Auto => "Auto"/, 'the example labels the Auto stance');
like($example, qr/Compression::Raw => "Raw"/, 'the example labels the Raw stance');
like($example, qr/Chunker::new\(256 \* 1024, 1024 \* 1024 - 1, 4 \* 1024 \* 1024\)/, 'the example uses the VFS 1 MiB chunk profile');

isnt(length $crate_test, 0, 'the compression-policy crate test exists');
like($crate_test, qr/fn policy_defaults_auto_for_media_and_archive_and_allows_raw_override/,
	'a crate test pins the Auto default and Raw per-collection override');
like($crate_test, qr/fn auto_policy_saves_on_media_shaped_content_where_raw_only_dedupes/,
	'a crate test pins Auto saving over Raw on the media-shaped fixture');
like($crate_test, qr/fn auto_threshold_keeps_incompressible_media_raw_and_never_grows_storage/,
	'a crate test pins the >=12.5% threshold keeping incompressible media raw');
like($crate_test, qr/fn raw_policy_skips_the_codec_on_compressible_collections/,
	'a crate test pins Raw never offering compressible chunks to the codec');
like($crate_test, qr/CompressionPolicies/, 'the crate test uses the per-collection policy');

like($doc, qr/Per-collection compression policy \(decision 25 open question resolved, job 00001141/,
	'docs/jawnql.md records the compression-policy increment');
like($doc, qr/default `Auto` for `media` and\s+`archive` collections; `Raw` only as a measured per-collection override/,
	'docs/jawnql.md records the Auto-by-default + Raw-override recommendation');
like($doc, qr/69\.0%/, 'docs/jawnql.md records the measured Auto saved percent');
like($doc, qr/50\.0% \(dedupe only\)/, 'docs/jawnql.md records the Raw dedupe-only baseline');
like($doc, qr/87\.0%/, 'docs/jawnql.md records the compressible archive Auto saving');
like($doc, qr/>=12\.5%/, 'docs/jawnql.md records the threshold behaviour');
like($doc, qr/a real-media spot-check remains a\s+phase-3 acceptance item/,
	'docs/jawnql.md keeps the real-media spot-check as a phase-3 item');
like($scorecard, qr/Pooled VFS per-collection compression policy \(job 00001141\)/,
	'docs/jawnql-scorecard.md records the compression-policy measurement');
like($scorecard, qr/69\.0%/, 'the scorecard records the Auto saved percent');
like($scorecard, qr/50\.0% \(dedupe only\)/, 'the scorecard records the Raw dedupe-only baseline');
like($lib, qr/pub struct CompressionPolicies/, 'the per-collection policy is public');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-chunk --test compression_policy 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-chunk --test compression_policy passes') or diag($out);
	like($out, qr/auto_policy_saves_on_media_shaped_content_where_raw_only_dedupes \.\.\. ok/,
		'the Auto-over-Raw media fixture crate test passed');
	like($out, qr/auto_threshold_keeps_incompressible_media_raw_and_never_grows_storage \.\.\. ok/,
		'the incompressible threshold crate test passed');
}

done_testing();
