# tests-for: engine/crates/jawnql-fts/ engine/crates/jawnql-fts/src/lib.rs engine/crates/jawnql-fts/src/segment_store.rs
# covers:    jawnql slice 5 (job 705) parts 1-2 + slice 11 part 1 (job 716):
#            storage page/WAL segment placement bridge (single-page cells),
#            unicode61 tokenization, the positional inverted index, BM25
#            ranking, the MATCH query grammar (AND/OR/NOT/phrase/prefix),
#            optimize rebuild, persisted delta-varint posting segments,
#            int8 quantized vectors with exact cosine rerank, hybrid
#            retrieval with structured filters and visibility exclusions,
#            plus the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-fts";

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
like($cargo_toml, qr/^name = "jawnql-fts"$/m, 'the crate manifest names jawnql-fts');
like($lib, qr/pub fn tokenize\(/, 'unicode61 tokenizer is public');
like($lib, qr/pub struct FtsIndex/, 'inverted index is public');
like($lib, qr/pub fn search\(/, 'BM25 search is public');
like($lib, qr/pub const BM25_K1/, 'BM25 k1 constant is public');
like($lib, qr/FTS_PARSE/, 'parse-failure stable code is carried');
like($lib, qr/FTS_EMPTY_TERM/, 'empty-term stable code is carried');
like($lib, qr/pub fn optimize\(/, 'optimize rebuild is public');
like($lib, qr/pub struct QuantizedVector/, 'quantized vector is public');
like($lib, qr/pub struct VectorIndex/, 'vector index is public');
like($lib, qr/pub fn cosine\(/, 'cosine rerank scorer is public');
like($lib, qr/rerank/i, 'quantized shortlist rerank is documented');
like($lib, qr/pub fn serialize\(/, 'segment serialization is public');
like($lib, qr/pub fn deserialize\(/, 'segment deserialization is public');
like($lib, qr/FTS_CORRUPT_SEGMENT/, 'corrupt-segment stable code is carried');
like($lib, qr/delta-varint/i, 'delta-varint posting encoding is documented');
like($lib, qr/pub struct RetrievalIndex/, 'hybrid retrieval index is public');
like($lib, qr/pub struct RetrievalQuery/, 'retrieval query is public');
like($lib, qr/pub enum Visibility/, 'visibility classes are defined');
like($lib, qr/Tombstoned,/, 'tombstoned exclusion class is defined');
like($lib, qr/include_private/, 'private-inclusion gate is present');
like($lib, qr/pub struct RetrievalHit/, 'retrieval hits with excerpts are public');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-fts 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-fts passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the fts crate unit tests passed');
}

done_testing();
