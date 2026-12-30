#!/usr/bin/perl
# tests-for: engine/crates/jawnql-planner/src/path_index.rs engine/crates/jawnql-planner/src/lib.rs docs/jawnql-format.md
# covers:    jawnql slice 6b seam 1 (child job 00000815 under 00000719,
#            docs/jawnql.md decision 22 / docs/jawnql-format.md 12.5 and 12.7):
#            the planner-side path-index metadata and lowering in
#            jawnql-planner::path_index - PathIndexSpec (single/compound paths,
#            multi_key, unique, partial PartialCondition), path predicate
#            extraction, match_path_index / lower_path_index into
#            Plan::PathIndexLookup with residual Filter, key entries through
#            Value::doc_index_entries, and ORDER BY / GROUP BY path-prefix
#            matching.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $path_index = "$root/engine/crates/jawnql-planner/src/path_index.rs";
my $planner_lib = "$root/engine/crates/jawnql-planner/src/lib.rs";
my $format_doc = "$root/docs/jawnql-format.md";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $index_text = slurp($path_index);
my $lib_text = slurp($planner_lib);
my $doc_text = slurp($format_doc);

ok(length($index_text) > 2000, 'jawnql-planner path_index module exists');
like($lib_text, qr/^pub mod path_index;$/m, 'jawnql-planner exposes the path_index module');
like($lib_text, qr/PathIndexLookup \{/, 'the planner Plan has the PathIndexLookup node');

# --- metadata ----------------------------------------------------------------

my %metadata = (
	'pub struct PathIndexSpec \{'              => 'PathIndexSpec metadata',
	'pub name: String,'                        => 'index name',
	'pub table: String,'                       => 'index table',
	'pub column: String,'                      => 'indexed DOCUMENT column',
	'pub paths: Vec<String>,'                  => 'ordered single/compound paths',
	'pub multi_key: bool,'                     => 'array multi-key flag',
	'pub unique: bool,'                        => 'unique metadata',
	'pub partial: Option<PartialCondition>,'   => 'optional partial condition',
	'pub enum PartialCondition \{'             => 'PartialCondition enum',
	'Exists \{ column: String, path: String \}' => 'partial Exists condition',
	'Eq \\{'                                   => 'partial Eq condition',
	'pub enum PathIndexError \{'               => 'PathIndexError enum',
	'pub fn validate\(&self\) -> Result<\(\), PathIndexError>' => 'metadata validation',
	'pub fn index_kind\(&self\) -> IndexKind'  => 'catalog IndexKind mapping',
	'pub fn to_index_def\(&self\) -> IndexDef' => 'catalog IndexDef rendering',
	'pub fn entries\(&self, document: &Value\) -> Vec<Vec<Value>>' => 'per-document key entries',
	'doc_index_entries\(&paths, self\.multi_key\)' => 'entries use Value::doc_index_entries',
);
for my $needle (sort keys %metadata) {
	like($index_text, qr/$needle/, "path_index.rs pins $metadata{$needle}");
}

# --- predicate extraction and matching ---------------------------------------

my %matching = (
	'pub enum ComparisonOp \{'                 => 'ComparisonOp enum',
	'Eq,\s*Lt,\s*Le,\s*Gt,\s*Ge'               => 'comparison operators Eq/Lt/Le/Gt/Ge',
	'pub struct PathPredicate \{'              => 'PathPredicate struct',
	'pub fn extract_path_predicate\(expr: &Expr\)' => 'path predicate extraction',
	'op\.flip\(\)'                             => 'mirrored operand order flips the operator',
	'pub fn conjuncts\(expr: &Expr\)'          => 'AND conjunct splitting',
	'pub struct PathIndexMatch \{'             => 'PathIndexMatch result',
	'pub fn match_path_index\('                => 'match_path_index',
	'pub fn lower_path_index\('                => 'lower_path_index',
	'PathIndexLookup \{'                       => 'lowering to Plan::PathIndexLookup',
	'pub struct OrderIndexMatch \{'            => 'OrderIndexMatch result',
	'pub fn match_order_index\('               => 'ORDER BY matching',
	'pub fn match_group_index\('               => 'GROUP BY matching',
	'predicate_implies\(partial, &all_preds\)' => 'partial condition implication check',
	'residual: Option<Expr>,'                  => 'residual predicate reported',
	'lower_inclusive: bool,'                   => 'inclusive lower bound',
	'upper_inclusive: bool,'                   => 'inclusive upper bound',
	'fn longest_equality_prefix_wins_on_ties'  => 'longest equality prefix rule test',
	'multi-key index does not serve ORDER BY|spec\.multi_key' => 'multi-key indexes skip ORDER BY matching',
	'spec\.partial\.is_some\(\)'               => 'partial indexes skip ORDER/GROUP matching',
);
for my $needle (sort keys %matching) {
	like($index_text, qr/$needle/s, "path_index.rs pins $matching{$needle}");
}

# --- planner crate tests ------------------------------------------------------

for my $test (
	'metadata_validation_kind_and_index_def',
	'extracts_path_predicates_in_both_operand_orders',
	'single_path_index_lowers_equality_range_and_residual',
	'compound_index_matches_a_leading_equality_prefix',
	'unique_partial_and_multi_key_metadata_are_honoured',
	'entries_extract_multi_key_and_compound_keys',
	'order_and_group_match_path_index_prefixes',
	'longest_equality_prefix_wins_on_ties',
	'slice3_index_coverage_acceptance',
) {
	like($index_text, qr/fn \Q$test\E\(\)/, "planner crate test $test exists");
}

# --- the format doc records the planner helpers ------------------------------

like($doc_text, qr/Planner path indexes \(`jawnql-planner::path_index`\)/, 'format doc records the planner path-index helpers');
like($doc_text, qr/PathIndexSpec/, 'format doc names PathIndexSpec');
like($doc_text, qr/Plan::PathIndexLookup/, 'format doc names Plan::PathIndexLookup');
like($doc_text, qr/match_order_index/, 'format doc names ORDER BY matching');
like($doc_text, qr/jawnql-planner/, 'format doc names the planner crate');

done_testing();
