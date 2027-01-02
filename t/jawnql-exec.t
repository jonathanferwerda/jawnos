# tests-for: engine/crates/jawnql-exec/ engine/crates/jawnql-exec/src/lib.rs engine/crates/jawnql-exec/src/planner.rs engine/crates/jawnql-exec/src/store_scan.rs engine/crates/jawnql-exec/src/store_write.rs engine/crates/jawnql-exec/src/path_scan.rs engine/crates/jawnql-exec/src/join.rs engine/crates/jawnql-exec/src/aggregate.rs engine/crates/jawnql-exec/Cargo.toml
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
like($lib, qr/pub mod join;/, 'the nested-loop join module is public');
like(slurp("$crate/src/join.rs"), qr/pub fn nested_loop_join\(/, 'nested-loop join execution is public');
like($lib, qr/pub mod aggregate;/, 'the aggregate execution module is public');
like(slurp("$crate/src/aggregate.rs"), qr/pub fn aggregate_rows\(/, 'expression group-by aggregate execution is public');
like($lib, qr/AggregateRows/, 'expression-based group-by plan node is carried');
like($lib, qr/JoinLoop/, 'nested-loop join plan node is carried');
like($lib, qr/EXEC_AMBIGUOUS_COLUMN/, 'ambiguous-column stable code is carried');
like($lib, qr/aggregates? (?:in|over|with)|AggregateRows/i, 'aggregate execution is documented');
like(slurp("$crate/src/planner.rs"), qr/Plan::JoinLoop/, 'planner join plans compile to the nested-loop join');
like(slurp("$crate/src/planner.rs"), qr/Plan::AggregateRows/, 'planner aggregate plans compile to expression aggregate execution');
like(slurp("$crate/src/planner.rs"), qr/fn compile_with\(/, 'WITH CTEs compile into the executor');
like(slurp("$crate/src/planner.rs"), qr/fn compile_pragma\(/, 'PRAGMA table_info/table_list shims compile');
like(slurp("$crate/src/planner.rs"), qr/sqlite_master_rows/, 'the sqlite_master shim reads the catalog');
like(slurp("$crate/src/planner.rs"), qr/fn compile_values\(/, 'constant metadata rows compile to Values');
like(slurp("$crate/src/planner.rs"), qr/fn compile_project_columns\(/, 'project compilation expands a wildcard in place');
like(slurp("$crate/src/planner.rs"), qr/mixed_wildcard_result_columns_expand_in_place/, 'mixed wildcard result columns are pinned');
like(slurp("$crate/src/planner.rs"), qr/cte_lowers_and_executes_with_column_aliases/, 'the CTE execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/views_lower_execute_and_refuse_recursion/, 'the view execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/view_output_aliases_name_the_view_columns/, 'view output-column aliases are pinned (job 00001334)');
like(slurp("$crate/src/planner.rs"), qr/sqlite_master_shim_lists_tables_indexes_and_views/, 'the sqlite_master test is pinned');
like(slurp("$crate/src/planner.rs"), qr/pragma_table_info_and_table_list_shims/, 'the pragma shim test is pinned');
like(slurp("$crate/src/planner.rs"), qr/rowid_pseudo_column_executes_and_without_rowid_refuses/, 'the rowid test is pinned');
like(slurp("$crate/src/planner.rs"), qr/IMPLICIT_ROWID/, 'the implicit rowid column is tracked');
like($lib, qr/Plan::Rowid/, 'rowid support is in the executor plan');
like($lib, qr/Plan::Values/, 'constant rows are in the executor plan');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/lowers_with_cte_and_pragma_shapes/, 'the planner WITH/PRAGMA lowering test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/fn maintenance_pragma_tooling\(/, 'maintenance/tuning PRAGMAs name the tooling replacement in the refusal (job 00001339)');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/refuses_maintenance_pragmas_naming_the_tooling/, 'the maintenance PRAGMA tooling-refusal test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/is a maintenance\/tuning pragma refused on the query path/, 'the refusal names the query path and the tooling');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/lowers_compound_trailing_order_and_limit_on_the_compound_result/, 'the planner compound ORDER BY/LIMIT lowering test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/lowers_subqueries_compounds_row_values_and_parameters/, 'the planner subquery/compound/row-value/parameter lowering test is pinned');
like(slurp("$crate/src/planner.rs"), qr/fn compile_compound\(/, 'compound SELECTs compile to the executor');
like(slurp("$crate/src/planner.rs"), qr/PlanExpr::InSubquery/, 'IN subqueries compile into predicate expressions');
like(slurp("$crate/src/planner.rs"), qr/PlanExpr::ScalarSubquery/, 'scalar subqueries compile into expressions');
like(slurp("$crate/src/planner.rs"), qr/PlanExpr::Exists/, 'EXISTS subqueries compile into predicate expressions');
like(slurp("$crate/src/planner.rs"), qr/PlanExpr::Param/, 'bound parameters compile to parameter expressions');
like(slurp("$crate/src/planner.rs"), qr/compound_select_trailing_order_and_limit_apply_to_the_compound_result/, 'the compound ORDER BY/LIMIT execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/compound_selects_execute_union_all_union_intersect_except/, 'the compound SELECT execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/row_value_comparisons_and_in_lists_execute/, 'the row-value execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/bound_parameters_execute_positionally_and_by_name/, 'the bound-parameter execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/uncorrelated_subqueries_execute_in_filters_and_projections/, 'the subquery execution test is pinned');
like($lib, qr/Plan::Compound/, 'compound plans are in the executor');
like($lib, qr/Expr::InSubquery/, 'IN subquery expressions are in the executor');
like($lib, qr/Expr::Exists/, 'EXISTS subquery expressions are in the executor');
like($lib, qr/Expr::ScalarSubquery/, 'scalar subquery expressions are in the executor');
like($lib, qr/Expr::Param/, 'parameter expressions are in the executor');
like($lib, qr/pub fn execute_with_params\(/, 'positional bindings are public');
like($lib, qr/pub fn execute_with_named\(/, 'named bindings are public');
like($lib, qr/EXEC_UNBOUND_PARAMETER/, 'unbound-parameter stable code is carried');
like(slurp("$crate/src/planner.rs"), qr/fn compile_pragma\(/, 'pragma compilation is pinned');
like(slurp("$crate/src/planner.rs"), qr/"index_list"/, 'the index_list pragma shim is present');
like(slurp("$crate/src/planner.rs"), qr/"index_info"/, 'the index_info pragma shim is present');
like(slurp("$crate/src/planner.rs"), qr/"foreign_key_list"/, 'the foreign_key_list pragma shim is present');
like(slurp("$crate/src/planner.rs"), qr/table_valued_pragma_functions_and_index_shims_execute/, 'the table-valued pragma test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/fn lower_pragma_table_function\(/, 'FROM pragma_table_* table functions lower');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/pragma_function_name/, 'table-valued pragma function names are mapped');
like(slurp("$crate/src/planner.rs"), qr/PlanExpr::OuterColumn/, 'outer-column references compile for correlated subqueries');
like(slurp("$crate/src/planner.rs"), qr/PlanExpr::RowInSubquery/, 'row-value IN subqueries compile');
like(slurp("$crate/src/planner.rs"), qr/fn resolve_outer_column/, 'outer-column resolution is pinned');
like(slurp("$crate/src/planner.rs"), qr/correlated_subqueries_execute_in_filters_and_projections/, 'the correlated subquery test is pinned');
like(slurp("$crate/src/planner.rs"), qr/row_value_in_subquery_executes/, 'the row-value IN subquery test is pinned');
like(slurp("$crate/src/planner.rs"), qr/parameters_in_join_on_aggregate_arguments_and_dml_execute/, 'the join/aggregate/DML parameter test is pinned');
like(slurp("$crate/src/store_write.rs"), qr/pub fn compile_insert_with_bindings\(/, 'INSERT bindings compile');
like(slurp("$crate/src/store_write.rs"), qr/pub fn compile_update_with_bindings\(/, 'UPDATE bindings compile');
like(slurp("$crate/src/join.rs"), qr/pub fn nested_loop_join_ctx\(/, 'join ON evaluation receives bindings and outer rows');
like(slurp("$crate/src/aggregate.rs"), qr/pub fn aggregate_rows_ctx\(/, 'aggregate arguments receive bindings and outer rows');
like($lib, qr/Expr::Outer\(/, 'outer-column expressions are in the executor');
like($lib, qr/Expr::RowInSubquery/, 'row-value IN subqueries are in the executor');
like($lib, qr/streaming_filter_project_limit_matches_generic_plans/, 'the streaming fast-path test is pinned');
like($lib, qr/fn materialize_borrowed\(/, 'borrowed scan/filter/project materialization stays in the executor');
like($lib, qr/fn eval_scan_predicate\(/, 'the column-vs-literal scan predicate fast path stays in the executor');
like($lib, qr/scan_predicate_affinity_survives_extra_loaded_tables/, 'scan-predicate affinity with extra loaded tables is pinned');
like($lib, qr/fn fast_compare\(/, 'scan predicate comparisons use SQLite comparison semantics');
like($lib, qr/EXEC_SUBSELECT_COLUMNS/, 'sub-select column-count stable code is carried');
like($lib, qr/fn group_key_value_hash\(/, 'the streaming group index hashes canonical key values without join_key strings');
like($lib, qr/Expr::Nocase\(/, 'the COLLATE NOCASE expression node is carried');
like(slurp("$crate/src/planner.rs"), qr/PlanExpr::Collate/, 'COLLATE compiles to the NOCASE node');
like(slurp("$crate/src/planner.rs"), qr/fn like_escape_and_collate_nocase_execute_like_sqlite/, 'the LIKE ESCAPE and COLLATE NOCASE crate test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/name: "like"\.to_string\(\)/, 'LIKE ... ESCAPE lowers to the like(pattern, string, escape) call');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/Expr::Collate \{/, 'COLLATE NOCASE lowers to the collate IR node');
like(slurp("$crate/../jawnql-functions/src/lib.rs"), qr/pub fn nocase_fold/, 'the NOCASE folding helper is public');
like(slurp("$crate/../jawnql-functions/src/lib.rs"), qr/MAX_LIKE_PATTERN_BYTES/, 'the LIKE pattern length cap is pinned');
like(slurp("$crate/../jawnql-planner/src/lib.rs"), qr/pub enum ConflictPolicy/, 'the INSERT/UPDATE conflict policy is part of the planner IR');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/fn lower_returning/, 'RETURNING lowers over the statement table');
like(slurp("$crate/src/store_write.rs"), qr/fn conflict_key_sets/, 'UNIQUE/PRIMARY KEY key sets come from the planner catalog');
like(slurp("$crate/src/store_write.rs"), qr/fn compile_returning/, 'RETURNING expressions compile over the storage layout');
like(slurp("$crate/src/store_write.rs"), qr/fn upsert_conflict_policies_and_returning_match_sqlite/, 'the OR REPLACE/IGNORE and RETURNING crate test is pinned');
like(slurp("$crate/../jawnql-planner/src/lib.rs"), qr/pub enum InsertSource/, 'the INSERT row source enum is part of the planner IR');
like(slurp("$crate/src/store_write.rs"), qr/pub fn compile_insert_select\(/, 'INSERT ... SELECT compiles its result rows');
like(slurp("$crate/src/store_write.rs"), qr/pub fn apply_insert_plan\(/, 'INSERT ... SELECT applies through the storage write path');
like(slurp("$crate/src/store_write.rs"), qr/fn insert_select_and_default_values_match_sqlite/, 'the INSERT SELECT/DEFAULT VALUES crate test is pinned');
like(slurp("$crate/src/store_scan.rs"), qr/pub fn execute_over_storage_with_bindings\(/, 'storage execution accepts parameter bindings');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/pub fn lower_default_literal\(/, 'column defaults lower to constant values for DEFAULT VALUES');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/fn lowers_insert_select_and_default_values/, 'the INSERT SELECT/DEFAULT VALUES lowering test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/lowers_constant_select_expressions_onto_value_rows/, 'the constant SELECT expression lowering test is pinned');
like(slurp("$crate/../jawnql-sql-parser/src/sql_ast.rs"), qr/pub struct WindowSpec/, 'the OVER window spec is part of the parser AST');
like(slurp("$crate/../jawnql-sql-parser/src/sql_parser.rs"), qr/fn parse_window_spec/, 'the parser reads OVER (PARTITION BY ... ORDER BY ...)');
like(slurp("$crate/../jawnql-planner/src/lib.rs"), qr/partition_by: Vec<Expr>/, 'the window function is part of the planner IR');
like(slurp("$crate/src/lib.rs"), qr/pub struct WindowFunction/, 'the executable window function is part of the executor plan');
like(slurp("$crate/src/lib.rs"), qr/WindowKind::RowNumber/, 'ROW_NUMBER() OVER is executed by the window plan');
like(slurp("$crate/src/planner.rs"), qr/fn compile_window_project/, 'a Project with window columns compiles a window plan');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/lowers_window_row_number_and_count_over/, 'the window function lowering test is pinned');
like(slurp("$crate/src/planner.rs"), qr/window_row_number_and_count_over_execute_like_sqlite/, 'the window function execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/constant_select_expressions_execute_like_sqlite/, 'the constant SELECT expression execution test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/Plan::ValueRows \{ columns, rows: vec!\[exprs\] \}/, 'FROM-less SELECT expressions lower onto Plan::ValueRows');
like(slurp("$crate/../jawnql-sql-parser/src/sql_ast.rs"), qr/pub returning: Vec<SelectItem>/, 'INSERT/UPDATE/DELETE carry a RETURNING list');
like($lib, qr/streaming_group_keys_unify_numeric_and_null_keys/, 'the streaming hash-bucket group equality test is pinned');
like($lib, qr/fn case_folded_compare\(/, 'the lower()/upper() scan predicate fast arm is pinned');
like($lib, qr/fn cast_column_compare\(/, 'the CAST column scan predicate fast arm is pinned');
like($lib, qr/fn collect_in_list_conjuncts</, 'OR-equality seeks inside an AND tree are pinned');
like($lib, qr/fn collect_in_subqueries</, 'IN (uncorrelated subquery) equality seeks are pinned');
like($lib, qr/fn intersect_subsets\(/, 'equality-family seek subsets intersect to the tightest conjunct');
like($lib, qr/is_pure_in_list\(/, 'the exact pure IN-list count fast path is pinned');
like($lib, qr/or_equality_conjunct_drives_seek/, 'the OR-equality conjunct seek test is pinned');
like($lib, qr/in_list_conjuncts_intersect_and_subquery_in_seeks/, 'the IN-list intersection and subquery IN seek test is pinned');
like($lib, qr/in_list_count_uses_the_exact_seek_subset/, 'the IN-list count seek test is pinned');
like($lib, qr/in_list_count_matches_scan_on_mixed_affinity_literals/, 'the mixed-affinity/NULL/duplicate IN-list count exactness test is pinned');
like(slurp("$crate/src/store_write.rs"), qr/pub fn apply_update_with_bindings\(/, 'UPDATE predicate bindings apply');
like(slurp("$crate/src/store_write.rs"), qr/pub fn apply_delete_with_bindings\(/, 'DELETE predicate bindings apply');
like(slurp("$crate/src/store_write.rs"), qr/update_and_delete_predicates_bind_parameters/, 'the DML predicate binding test is pinned');
like(slurp("$crate/src/planner.rs"), qr/in_table_lowers_as_subquery_and_checks_column_count/, 'the IN table execution/column-count test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/lowers_in_table_as_subquery/, 'the IN table lowering test is pinned');
like($lib, qr/Plan::Search \{/, 'FTS search plans are in the executor');
like($lib, qr/fn table_fts_index\(/, 'the FTS5 scan index is built lazily over the table content rows');
like(slurp("$crate/src/planner.rs"), qr/fn compile_search\(/, 'native FTS5 search compilation is pinned');
like(slurp("$crate/src/planner.rs"), qr/fts_match_executes_over_the_native_scan_in_rowid_order/, 'the FTS MATCH execution test is pinned');
like(slurp("$crate/src/planner.rs"), qr/fts_join_orders_by_bm25_over_the_join_rowid/, 'the FTS JOIN ORDER BY bm25 test is pinned');
like(slurp("$crate/src/planner.rs"), qr/fn compile_fts_function\(/, 'the FTS5 bm25/snippet SQL function compiler is pinned');
like(slurp("$crate/../jawnql-functions/src/lib.rs"), qr/pub fn fts_snippet\(/, 'the snippet/highlight text helper is public');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/fn apply_where\(/, 'MATCH lowers to a Search plan node');
like(slurp("$crate/src/lib.rs"), qr/fn search_matched_rows\(/, 'FTS search rows are shared with the limit pushdown');
like(slurp("$crate/../jawnql-fts/src/fts_scan.rs"), qr/binary_search_by_key/, 'the FTS scan finds matched rows by rowid binary search');
like(slurp("$crate/src/lib.rs"), qr/rowids_sorted/, 'content rowid sortedness is cached at build time');
like($lib, qr/fn streaming_aggregate</, 'streaming group-by aggregate evaluation is present');
like($lib, qr/fn eval_expr_scan\(/, 'scan-row expression evaluation threads the scanned table layout');
like(
	$lib,
	qr/fn eval_expr_affinity_survives_extra_loaded_tables_for_scan_rows/,
	'eval_expr_ctx scan-row affinity with extra loaded tables is pinned'
);
like($lib, qr/fn in_list_equalities</, 'IN-list equality predicates seek from the column index');
like($lib, qr/DistinctCounter::new\(/, 'streaming count_distinct uses the incremental distinct counter');
like($lib, qr/fn count_distinct_streams_a_hash_set_and_in_list_seeks/, 'count_distinct streaming and IN-list seek are pinned');
like($lib, qr/fn eval_scan_predicate_3v\(/, 'the scan predicate is three-valued (AND/OR/NOT stay NULL-correct)');
like($lib, qr/fn length_column_compare\(/, 'the length(col) scan predicate fast arm reads the borrowed cell');
like($lib, qr/fn distinct_over_a_projected_filter_streams_borrowed_rows/, 'streaming DISTINCT over a projected filter is pinned');
like($lib, qr/fn length_predicate_and_not_use_three_valued_logic_without_cloning/, 'the length predicate and NOT three-valued test is pinned');
like(slurp("$crate/src/planner.rs"), qr/fn compile_value_rows/, 'standalone VALUES compile through compile_value_rows');
like(slurp("$crate/src/planner.rs"), qr/fn standalone_values_rows_lower_and_execute_like_sqlite/, 'the standalone VALUES test is pinned');
like(slurp("$crate/../jawnql-planner/src/lib.rs"), qr/ValueRows \{/, 'the ValueRows plan node exists');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/fn lower_values\(/, 'standalone VALUES lowering is pinned');
like(slurp("$crate/../jawnql-sql-parser/src/sql_parser.rs"), qr/fn parse_values_statement\(/, 'the VALUES statement parser is pinned');
like(slurp("$crate/../jawnql-functions/src/lib.rs"), qr/pub struct DistinctCounter/, 'the incremental distinct counter is public in functions');
like($lib, qr/fn topn_expression_order_by_uses_heap_without_full_sort/, 'the top-N expression ORDER BY heap is pinned');
like(slurp("$crate/src/planner.rs"), qr/fn compile_aggregate_with/, 'bare columns compile as first(column) aggregates');
like(slurp("$crate/src/planner.rs"), qr/fn bare_non_grouped_column_beside_aggregate_uses_first_row_like_sqlite/, 'the bare non-grouped column rule test is pinned');
like(slurp("$crate/../jawnql-functions/src/lib.rs"), qr/pub fn aggregate_first/, 'the first aggregate is public in functions');
like($lib, qr/firsts: Vec<Option<Value>>/, 'the streaming aggregate keeps the first value per group');
like(
	slurp("$crate/src/aggregate.rs"),
	qr/fn group_concat_members_follow_scan_order_within_sorted_groups/,
	'group_concat scan-order members within key-sorted groups is pinned'
);
like(slurp("$crate/src/planner.rs"), qr/limit_minus_one_keeps_every_row_after_the_offset/, 'the LIMIT -1 OFFSET execution test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/fn literal_limit\(/, 'negative LIMIT lowering maps to the unbounded sentinel');
like(slurp("$crate/src/planner.rs"), qr/variadic_max_and_min_execute_like_sqlite/, 'the scalar two-argument max/min execution test is pinned');
like(slurp("$crate/../jawnql-planner/src/lowering.rs"), qr/lowers_variadic_max_and_min_as_scalar_functions/, 'the variadic max/min lowering test is pinned');
like(slurp("$crate/../jawnql-functions/src/lib.rs"), qr/scalar_max_and_min_pick_by_storage_class/, 'the scalar max/min function test is pinned');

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
