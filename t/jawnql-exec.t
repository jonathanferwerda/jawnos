# tests-for: engine/crates/jawnql-exec/ engine/crates/jawnql-exec/src/lib.rs engine/crates/jawnql-exec/src/planner.rs engine/crates/jawnql-exec/src/store_scan.rs engine/crates/jawnql-exec/src/store_write.rs engine/crates/jawnql-exec/src/path_scan.rs engine/crates/jawnql-exec/Cargo.toml
# covers:    jawnql slice 4 (job 704, docs/jawnql.md) part 1 (executor):
#            the logical Plan (scan/filter/project/hash join/group-by
#            aggregate/sort/limit), Expr evaluation with SQL three-valued
#            logic delegated to jawnql-functions, NULL padding for LEFT
#            joins, and the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-exec";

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
like($cargo_toml, qr/^name = "jawnql-exec"$/m, 'the crate manifest names jawnql-exec');
like($cargo_toml, qr/jawnql-functions/, 'exec depends on the functions crate');
like($lib, qr/pub struct Table \{/, 'in-memory table is public');
like($lib, qr/pub enum Plan \{/, 'logical plan is public');
like($lib, qr/pub enum Expr \{/, 'expression IR is public');
like($lib, qr/pub fn execute\(/, 'plan execution is public');
like($lib, qr/pub fn eval_expr\(/, 'expression evaluation is public');
like($lib, qr/EXEC_UNKNOWN_TABLE/, 'unknown-table stable code is carried');
like($lib, qr/EXEC_COLUMN_OUT_OF_RANGE/, 'column-range stable code is carried');
like($lib, qr/JoinType::Left/, 'left join is implemented');

my $path_scan = slurp("$crate/src/path_scan.rs");
like($lib, qr/pub mod path_scan;/, 'the storage path-index scan module is public');
like($path_scan, qr/pub struct StoragePathLookup \{/, 'the storage path lookup is public');
like($path_scan, qr/pub fn select_pages\(/, 'path-index page selection is public');
like($path_scan, qr/pub fn scan_documents\(/, 'document readback with residual filter is public');
like($path_scan, qr/pub fn eval_residual\(/, 'residual predicate evaluation is public');
like($path_scan, qr/pub fn scan_match\(/, 'the planner PathIndexMatch bridge is public');
like($path_scan, qr/pub fn from_match\(/, 'a storage lookup builds from a planner match');
like($path_scan, qr/scan_match_selects_from_planner_match_with_residual/, 'the crate test pins the planner match bridge');
like($path_scan, qr/path_index_lookup/, 'exact storage path-index lookup is used');
like($path_scan, qr/path_index_range/, 'storage path-index range scan is used');
like($path_scan, qr/path_index_scan/, 'storage path-index whole scan is used');
like($path_scan, qr/select_pages_uses_exact_lookup_and_dedupes/, 'the crate test pins lookup selection');
like($path_scan, qr/scan_documents_applies_residual_filter/, 'the crate test pins residual filtering');
like($path_scan, qr/select_pages_refuses_composite_and_pins_unique_coverage/, 'the crate test pins coverage refusal');
like($lib, qr/hash join/i, 'hash join is documented');
like($lib, qr/three-valued/i, 'three-valued logic is documented');
like($cargo_toml, qr/jawnql-planner/, 'exec depends on the planner crate');
like($lib, qr/pub mod planner;/, 'the planner bridge module is public');
like($lib, qr/EXEC_UNSUPPORTED_PLAN/, 'unsupported-plan stable code is carried');
like($lib, qr/EXEC_UNKNOWN_COLUMN/, 'unknown-column stable code is carried');
like($lib, qr/EXEC_UNKNOWN_INDEX/, 'unknown-index stable code is carried');
like(slurp("$crate/src/planner.rs"), qr/pub fn compile_plan\(/, 'planner plan compilation is public');
like($cargo_toml, qr/jawnql-storage/, 'exec depends on the storage crate');
like($lib, qr/pub mod store_scan;/, 'the storage scan module is public');
like($lib, qr/EXEC_UNSUPPORTED_VALUE/, 'unsupported-value stable code is carried');
like(slurp("$crate/src/store_scan.rs"), qr/pub fn load_table\(/, 'storage table loading is public');
like(slurp("$crate/src/store_scan.rs"), qr/pub fn execute_over_storage\(/, 'storage-backed execution is public');
like($lib, qr/pub mod store_write;/, 'the storage write module is public');
like($lib, qr/EXEC_INVALID_ROW/, 'invalid-row stable code is carried');
like(slurp("$crate/src/store_write.rs"), qr/pub fn compile_insert\(/, 'INSERT plan compilation is public');
like(slurp("$crate/src/store_write.rs"), qr/pub fn insert_rows\(/, 'storage row insertion is public');
like(slurp("$crate/src/store_write.rs"), qr/pub fn compile_update\(/, 'UPDATE plan compilation is public');
like(slurp("$crate/src/store_write.rs"), qr/pub fn compile_delete\(/, 'DELETE plan compilation is public');
like(slurp("$crate/src/store_write.rs"), qr/pub fn update_table\(/, 'direct typed UPDATE is public');
like(slurp("$crate/src/store_write.rs"), qr/pub fn delete_from_table\(/, 'direct typed DELETE is public');
like(slurp("$crate/src/store_write.rs"), qr/pub fn table_row_pages\(/, 'table row page listing is public');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-exec 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-exec passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the exec crate unit tests passed');
}

done_testing();
