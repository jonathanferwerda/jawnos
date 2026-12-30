# tests-for: engine/crates/jawnql-fts/src/vector_migration.rs engine/crates/jawnql-fts/src/lib.rs
# covers:    jawnql slice 5 (job 00000881): the crate-side migration of the
#            machine-local index DBs' f32 vector rows (run/code_index.db,
#            run/memory_index.db, run/evaluation_index.db) to the compact int8
#            quantized segment, with the f32-vs-quantized storage report.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $lib = "$root/engine/crates/jawnql-fts/src/lib.rs";
my $vsrc = "$root/engine/crates/jawnql-fts/src/vector_migration.rs";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib_src = slurp($lib);
my $v = slurp($vsrc);

like($lib_src, qr/pub mod vector_migration;/, 'the vector migration module is public');
like($v, qr/pub enum VectorTable \{/, 'the three migrated index DBs are enumerated');
like($v, qr/CodeIndex,/, 'the code index DB is named');
like($v, qr/MemoryIndex,/, 'the memory index DB is named');
like($v, qr/EvaluationIndex,/, 'the evaluation index DB is named');
like($v, qr/code_index\.db/, 'the code index database file is named');
like($v, qr/memory_index\.db/, 'the memory index database file is named');
like($v, qr/evaluation_index\.db/, 'the evaluation index database file is named');
like($v, qr/report/, 'the evaluation report table is named');
like($v, qr/pub fn from_db_file\(/, 'a database path resolves to its vector table');
like($v, qr/pub struct VectorRow</, 'the SQLite row shape is public');
like($v, qr/pub fn decode_f32_vector\(/, 'the pack(f*) BLOB decoder is public');
like($v, qr/pub fn encode_f32_vector\(/, 'the pack(f*) BLOB encoder is public');
like($v, qr/from_le_bytes/, 'the f32 blob is decoded little-endian');
like($v, qr/pub enum RowOutcome \{/, 'a row outcome is reported');
like($v, qr/pub struct MigrationCounts \{/, 'the migration row counts are public');
like($v, qr/pub struct VectorMigrationReport \{/, 'the storage report is public');
like($v, qr/pub const STORAGE_RATIO_FLOOR/, 'the decision-14 storage ratio floor is named');
like($v, qr/pub fn meets_threshold\(/, 'the report checks the storage floor');
like($v, qr/pub fn saved_percent\(/, 'the report exposes the saved percent');
like($v, qr/pub struct VectorMigrator \{/, 'the migrator is public');
like($v, qr/pub fn add_row\(/, 'one SQLite row can be migrated');
like($v, qr/pub fn add_rows\(/, 'a batch of rows can be migrated');
like($v, qr/pub fn migrate_vector_rows\(/, 'the one-shot migration is public');
like($v, qr/fn f32_blob_round_trips_little_endian/, 'the crate test pins the LE blob codec');
like($v, qr/fn malformed_and_mixed_dimension_rows_are_refused/, 'the crate test pins malformed/dimension refusal');
like($v, qr/fn migrate_rows_yields_a_compact_segment_under_a_third_of_f32/, 'the crate test pins the compact segment saving');
like($v, qr/fn empty_and_lexical_only_migrations_stay_empty_and_do_not_claim_a_saving/, 'the crate test pins lexical-only rows');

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
	like($out, qr/vector_migration::tests::migrate_rows_yields_a_compact_segment_under_a_third_of_f32 \.\.\. ok/,
		'the vector migration crate tests ran and passed');
}

done_testing();
