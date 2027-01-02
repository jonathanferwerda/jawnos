# tests-for: engine/crates/jawnql-planner/ engine/crates/jawnql-planner/src/lib.rs engine/crates/jawnql-planner/src/catalog.rs engine/crates/jawnql-planner/src/lowering.rs engine/crates/jawnql-planner/src/path_index.rs engine/crates/jawnql-planner/Cargo.toml
# covers:    the jawnql query planner crate (expression/plan types in
#            lib.rs, path-index lowering in path_index.rs), and the
#            crate's unit tests. Like the web/video/audio engine
#            wrappers (t/2105, t/510, t/332), the cargo tests run here so
#            they gate every landing that touches this crate;
#            t/jawnql-workspace.t pins that every jawnql member has such
#            a wrapper.
#            (t/jawnql-planner-path-index.t additionally pins the
#            path-index API surface in Perl terms; it does not run cargo.)

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-planner";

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
like($cargo_toml, qr/^name = "jawnql-planner"$/m, 'the crate manifest names jawnql-planner');
like($cargo_toml, qr/jawnql-types = \{ path = "\.\.\/jawnql-types" \}/, 'planner depends on jawnql-types');
like($lib, qr/pub enum Expr \{/, 'the expression type is public');
like($lib, qr/pub struct OrderKey \{/, 'the order key type is public');
like($lib, qr/pub enum Plan \{/, 'the plan type is public');
like($lib, qr/pub mod catalog;/, 'the catalog module is public');
like($lib, qr/pub mod lowering;/, 'the SQL AST lowering module is public');
like($lib, qr/pub mod path_index;/, 'the path-index module is public');
like($lib, qr/pub struct TableOptions \{/, 'table options (TEMP/WITHOUT ROWID/STRICT) are public');
like($lib, qr/pub enum TableConstraintDef \{/, 'table constraint metadata is public');
like($lib, qr/pub struct ColumnConstraintMeta \{/, 'column constraint metadata is public');
like(slurp("$crate/src/catalog.rs"), qr/pub fn create_table_with\(/, 'create_table_with records constraint metadata');
like(slurp("$crate/src/catalog.rs"), qr/pub fn set_sqlite_master_rows\(/, 'verbatim sqlite_master rows can replace the synthesized shim');
like(slurp("$crate/src/catalog.rs"), qr/pub fn table_options\(/, 'table options are readable');
like(slurp("$crate/src/catalog.rs"), qr/pub fn table_constraints\(/, 'table constraints are readable');
like(slurp("$crate/src/catalog.rs"), qr/pub fn column_constraints\(/, 'column constraints are readable');
like(slurp("$crate/src/catalog.rs"), qr/pub fn rename_column\(/, 'RENAME COLUMN updates dependent metadata');
like(slurp("$crate/src/catalog.rs"), qr/pub fn drop_column\(/, 'DROP COLUMN removes metadata with SQLite refusals');
like(slurp("$crate/src/lowering.rs"), qr/fn lower_table_constraint\(/, 'DDL lowering covers table constraints');
like(slurp("$crate/src/lowering.rs"), qr/lowers_ddl_options_and_column_and_table_constraints/, 'the DDL constraint lowering test is pinned');
like(slurp("$crate/src/lowering.rs"), qr/mixed_wildcard_result_columns_lower_in_place/, 'mixed wildcard result columns are pinned');
like(slurp("$crate/src/lowering.rs"), qr/ddl_refuses_invalid_constraint_shapes_like_sqlite/, 'the SQLite refusal test is pinned');
like(slurp("$crate/src/lowering.rs"), qr/renames_and_drops_columns_with_dependent_metadata/, 'the ALTER RENAME/DROP COLUMN lowering test is pinned');
like(slurp("$crate/src/lowering.rs"), qr/lowers_fts_match_to_a_search_node/, 'the FTS5 MATCH lowering test is pinned');
like(slurp("$crate/src/lowering.rs"), qr/refuses_create_and_drop_trigger_by_design/, 'the trigger DDL refusal test is pinned');
like(slurp("$crate/src/lowering.rs"), qr/lowers_compound_trailing_order_and_limit_on_the_compound_result/, 'the compound ORDER BY/LIMIT lowering test is pinned');
like(slurp("$crate/src/lowering.rs"), qr/lowers_negative_limit_as_unbounded_and_negative_offset_as_zero/, 'the negative LIMIT/OFFSET lowering test is pinned');
my $jawnql_doc = slurp("$root/docs/jawnql.md");
like($jawnql_doc, qr/Slice 3 acceptance audit and closeout \(2026-12-30, job 00000942\)/, 'the slice 3 acceptance audit is recorded');
like($jawnql_doc, qr/00000962/, 'the latency parity gap job is named');
like($jawnql_doc, qr/00000963/, 'the ALTER RENAME\/DROP COLUMN gap job is named');
like($jawnql_doc, qr/00000964/, 'the DataQuery IR gap job is named');
my $scorecard_doc = slurp("$root/docs/jawnql-scorecard.md");
like($scorecard_doc, qr/^\| 3 \| /m, 'the slice 3 scorecard row is recorded');
like($scorecard_doc, qr/Slice 3 scorecard row and adapter parity \(job 00000940\)/, 'the slice 3 scorecard note names job 00000940');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-planner 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-planner passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the planner crate unit tests passed');
}

done_testing();
