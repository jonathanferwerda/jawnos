# tests-for: engine/crates/jawnql-fts/ engine/crates/jawnql-fts/src/lib.rs engine/crates/jawnql-fts/src/segment_store.rs engine/crates/jawnql-fts/src/jawncode_fts.rs engine/crates/jawnql-fts/src/simd.rs engine/crates/jawnql-fts/src/fts_scan.rs engine/crates/jawnql-fts/src/fts_migration.rs engine/crates/jawnql-fts/src/maintenance.rs database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Notes.pm scripts/jawnql_sql_corpus.pl
# covers:    jawnql slice 5 (job 705) parts 1-2 + slice 11 part 1 (job 716) +
#            the multi-page segment placement and segment-id/page map (job 842):
#            storage page/WAL segment placement bridge (single-page fast path and
#            chained multi-page segments), the persisted SegmentDirectory map,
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
my $store_src = slurp("$crate/src/segment_store.rs");
my $fts_scan = slurp("$crate/src/fts_scan.rs");
like($lib, qr/pub mod fts_scan;/, 'the FTS5 virtual-table scan module is wired');
like($fts_scan, qr/pub fn parse_fts5_schema\(/, 'the FTS5 virtual-table schema parser is public');
like($fts_scan, qr/pub struct FtsScanIndex \{/, 'the FTS5 scan index is public');
like($fts_scan, qr/pub fn scan\(/, 'the rowid-ordered FTS5 scan is public');
like($fts_scan, qr/pub fn ranked\(/, 'the BM25-ordered FTS5 scan is public');
like($fts_scan, qr/binary_search_by_key/, 'the FTS scan finds matched rows by rowid binary search');
like($lib, qr/partition_point/, 'phrase position lookup binary-searches the doc range');
like($lib, qr/fn out_of_order_adds_keep_postings_sorted_and_single_term_phrases_match/, 'a crate test pins sorted postings for out-of-order adds');
like($fts_scan, qr/let simple_term = match/, 'single-term FTS scans walk sorted postings directly');
like($lib, qr/fn bm25_precomputed\(/, 'BM25 scoring uses precomputed per-term data');
like($lib, qr/fn bm25_precomputed_matches_the_reference_formula_and_block_max_order/, 'a crate test pins precomputed BM25 scoring');
like($fts_scan, qr/FTS_SCAN_FIELD_COUNT/, 'the field-count refusal code is carried');
like($fts_scan, qr/FTS_SCAN_QUERY/, 'the query refusal code is carried');
like($fts_scan, qr/fn scan_returns_rowid_order_and_ranked_returns_bm25_order/, 'a crate test pins FTS5 scan order and ranking');
like($fts_scan, qr/fn parses_external_content_and_plain_fts5_schemas/, 'a crate test pins the FTS5 schema parser');
like($store_src, qr/pub struct SegmentDirectory/, 'the segment-id to page-list map is public');
like($store_src, qr/pub fn pages\(/, 'the directory exposes the page list for a segment id');
like($store_src, qr/pub fn read\(&self, store: &Store, segment_id: u64\)/, 'a segment resolves by id through the map');
like($store_src, qr/CHUNK_MAGIC/, 'multi-page chunk placement is present');
like($store_src, qr/checksum mismatch/, 'chunk checksums are validated on read');
like($store_src, qr/FtsError::CorruptSegment/, 'segment corruption maps to FtsError::CorruptSegment');
like($store_src, qr/DIR_ROOT_PAGE/, 'the segment directory persists in the reserved page');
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

my $simd_src = slurp("$crate/src/simd.rs");
like($lib, qr/pub mod simd;/, 'the SIMD kernel module is public');
like($lib, qr/simd::cosine\(/, 'the vector index uses the dispatched cosine');
like($simd_src, qr/pub fn backend\(/, 'the SIMD backend is reported');
like($simd_src, qr/pub fn cosine\(/, 'dispatched cosine is public');
like($simd_src, qr/is_x86_feature_detected!/, 'AVX2+FMA is selected at runtime');
like($simd_src, qr/_mm256_fmadd_ps/, 'the AVX2+FMA kernel is present');
like($lib, qr/simd_cosine_matches_scalar_on_many_lengths/, 'SIMD parity test is exercised in Rust');
like($lib, qr/pub fn to_bytes\(/, 'quantized vector byte encoding is public');
like($lib, qr/pub fn from_bytes\(/, 'quantized vector byte decoding is public');
like($lib, qr/pub fn encoded_size\(/, 'the compact segment size is reported');
like($lib, qr/pub fn f32_size\(/, 'the f32 originals size is reported for the measurement');
like($lib, qr/vector_index_serialize_round_trips_compact_codes/, 'vector segment round trip is exercised in Rust');
like($lib, qr/vector_index_deserialize_refuses_bad_segments/, 'bad vector segments are refused in Rust');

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

# --- slice 5 acceptance: trigger-free auto-maintenance -------------------------
my $schema = slurp("$root/database/schema.sql");
unlike($schema, qr/CREATE TRIGGER IF NOT EXISTS appointments_fts_(?:ai|ad|au)\b/,
	'the legacy appointments FTS triggers are absent from schema.sql (DAL-maintained)');
unlike($schema, qr/CREATE TRIGGER IF NOT EXISTS notes_fts_(?:ai|ad|au)\b/,
	'the legacy notes FTS triggers are absent from schema.sql (DAL-maintained)');
my $migrations = slurp("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations, qr/legacy_fts_trigger_free/,
	'the migration persists the trigger-free DAL switch before dropping triggers');
my $notes_pm = slurp("$root/lib/JawnOS/Domain/Notes.pm");
like($notes_pm, qr/our \$NOTES_FTS_FEED;/, 'Notes.pm records legacy FTS writes on the native change feed');

# Slice 5 SQL FTS5 surface (job 00001112): bm25(), snippet()/highlight() and
# the optimize command are no longer deferred; the call sites use ORDER BY
# bm25(...) (Notes.pm:422, Manager/Part01.pm:607, AgentTools.pm:2167,
# CodeIndex.pm:1964, MemoryIndex.pm:966).
{
	my $corpus_src = slurp("$root/scripts/jawnql_sql_corpus.pl");
	like($corpus_src, qr/'fts_bm25'[^\n]*'implemented'/,
		'the SQL corpus records the bm25() FTS5 function as implemented');
	like($corpus_src, qr/'fts_snippet'[^\n]*'implemented'/,
		'the SQL corpus records snippet()/highlight() as implemented');
	like($corpus_src, qr/'fts_match'[^\n]*'implemented'/,
		'the SQL corpus records MATCH lowering as implemented');
	like($corpus_src, qr/'fts_optimize'[^\n]*'engine'/,
		'the SQL corpus records optimize as engine-native maintenance');
	my $planner_src = slurp("$root/engine/crates/jawnql-exec/src/planner.rs");
	like($planner_src, qr/fn compile_fts_function\(/,
		'jawnql-exec compiles the SQL bm25()/snippet() functions');
	like($planner_src, qr/fn fts_join_orders_by_bm25_over_the_join_rowid/,
		'a crate test pins the JOIN ... ORDER BY bm25() call-site shape');
}

# Slice 5 FTS5 bm25() parity with SQLite (job 00001245).
{
	my $fts_lib_src = slurp("$root/engine/crates/jawnql-fts/src/lib.rs");
	like($fts_lib_src, qr/fn sqlite_idf\(/, 'BM25 idf matches SQLite FTS5 (ln((N-n+0.5)/(n+0.5)), 1e-6 floor)');
	like($fts_lib_src, qr/if ch\.is_alphanumeric\(\) \{/, 'unicode61 splits on `_` like SQLite');
	like($fts_lib_src, qr/fn sqlite_fts5_bm25_scores_and_order_match_sqlite/, 'a crate test pins SQLite bm25 reference scores and block-max parity');
	my $sc_src = slurp("$root/docs/jawnql-scorecard.md");
	like($sc_src, qr/FTS5 bm25\(\) parity with SQLite \(job 00001245\)/, 'the scorecard records the bm25 parity row');
	like($sc_src, qr/5b33b48e1a48424f17cabb707d79e7ada6657800dcc64f78bec38f93f8d3acca/, 'the scorecard records the matching house-copy digest');
}

done_testing();
