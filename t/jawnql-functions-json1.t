#!/usr/bin/perl
# tests-for: engine/crates/jawnql-functions/src/json_doc.rs engine/crates/jawnql-functions/src/lib.rs engine/crates/jawnql-functions/Cargo.toml docs/jawnql-format.md t/fixtures/jawnql-jdoc-json1.json
# covers:    jawnql slice 6b seam 2 (child job 00000815 under 00000719,
#            docs/jawnql.md decision 22 / docs/jawnql-format.md 12.5 and 12.7):
#            JSON1 SQL dispatch over native JDoc DOCUMENT blobs and legacy JSON
#            text in jawnql-functions::json_doc - is_jdoc detection, the
#            sql_to_document/document_to_blob/doc_to_sql bridge, json_valid /
#            json_type / json_extract / json_array_length / json_object /
#            json_array / json_each_sql over both input forms with the SQLite
#            fixture, and
#            the additive eval_scalar dispatch branches.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $json_doc = "$root/engine/crates/jawnql-functions/src/json_doc.rs";
my $func_lib = "$root/engine/crates/jawnql-functions/src/lib.rs";
my $func_toml = "$root/engine/crates/jawnql-functions/Cargo.toml";
my $format_doc = "$root/docs/jawnql-format.md";
my $fixture = "$root/t/fixtures/jawnql-jdoc-json1.json";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $doc_text = slurp($json_doc);
my $lib_text = slurp($func_lib);
my $toml_text = slurp($func_toml);
my $format_text = slurp($format_doc);
my $fixture_text = slurp($fixture);

ok(length($doc_text) > 2000, 'jawnql-functions json_doc module exists');
like($toml_text, qr/jawnql-codec = \{ path = "\.\.\/jawnql-codec" \}/, 'functions depends on jawnql-codec');
like($lib_text, qr/^pub mod json_doc;$/m, 'jawnql-functions exposes the json_doc module');
like($fixture_text, qr/"schema": "jawnql-jdoc-json1\/1"/, 'the SQLite JSON1 fixture is present');

# --- value bridge and detection -----------------------------------------------

my %bridge = (
	'pub fn is_jdoc\(value: &Value\) -> bool'       => 'is_jdoc detection',
	'bytes\[0\.\.2\] == jdoc::MAGIC'                => 'JDoc magic check',
	'Jdoc::open_default\(bytes\)'                   => 'JDoc structure check',
	'pub fn decode_document\(value: &Value\)'       => 'decode_document',
	'pub fn sql_to_document\(value: &Value\)'       => 'sql_to_document',
	'pub fn document_to_blob\(value: &DocValue\)'   => 'document_to_blob',
	'pub fn document_to_json_text\(value: &DocValue\)' => 'document_to_json_text',
	'pub fn doc_to_sql\(value: &DocValue\) -> Value' => 'doc_to_sql projection',
	'pub use jawnql_codec::jdoc_ops::JsonEachRow;'  => 'json_each row re-export',
	'from_json_text\(text\)'                        => 'legacy JSON text edge',
	'jdoc::encode_document'                         => 'native document encoding',
	'jdoc::decode_document'                         => 'native document decoding',
);
for my $needle (sort keys %bridge) {
	like($doc_text, qr/$needle/, "json_doc.rs pins $bridge{$needle}");
}

# --- JSON1 dispatch over both input forms ------------------------------------

my %dispatch = (
	'pub fn json_valid_sql\('   => 'json_valid_sql',
	'pub fn json_type_sql\('    => 'json_type_sql',
	'pub fn json_extract_sql\(' => 'json_extract_sql',
	'pub fn json_array_length_sql\(' => 'json_array_length_sql',
	'pub fn json_object_sql\('  => 'json_object_sql',
	'pub fn json_array_sql\('   => 'json_array_sql',
	'pub fn json_each_sql\('    => 'json_each_sql',
	'json_extract_many\('       => 'multi-path json_extract via jdoc_ops',
	'json_each\(&doc, path\)'   => 'json_each rows via jdoc_ops',
	'json_valid_text\('         => 'json_valid legacy text via jdoc_ops',
	'jawnql-jdoc-json1\.json'   => 'SQLite fixture loaded in tests',
	'json1_functions_match_the_sqlite_fixture_over_native_and_legacy' => 'fixture parity test',
	'eval_scalar_dispatches_native_documents' => 'eval_scalar native dispatch test',
	'pub fn json_insert_sql\('   => 'json_insert_sql',
	'pub fn json_replace_sql\('  => 'json_replace_sql',
	'pub fn json_set_sql\('      => 'json_set_sql',
	'pub fn json_remove_sql\('   => 'json_remove_sql',
	'pub fn json_patch_sql\('    => 'json_patch_sql',
	'fn merge_patch\('           => 'RFC 7396 merge patch helper',
	'json_mutation_functions_match_sqlite_shapes_over_native_and_legacy' => 'JSON mutation parity test',
);
for my $needle (sort keys %dispatch) {
	like($doc_text, qr/$needle/, "json_doc.rs pins $dispatch{$needle}");
}

# --- additive eval_scalar dispatch branches -----------------------------------

like($lib_text, qr/json_doc::is_jdoc\(&args\[0\]\)/, 'json_valid branches on a native JDoc blob');
like($lib_text, qr/json_doc::json_type_sql\(&args\[0\], path\)/, 'json_type branches to json_type_sql');
like($lib_text, qr/json_doc::json_extract_sql\(&args\[0\], &refs\)/, 'json_extract branches to json_extract_sql');
like($lib_text, qr/"json_array_length" =>/, 'json_array_length has an eval_scalar branch');
like($lib_text, qr/json_doc::json_array_length_sql\(&args\[0\], path\.as_deref\(\)\)/, 'json_array_length dispatches legacy and native JSON');
like($lib_text, qr/args\.iter\(\)\.any\(json_doc::is_jdoc\)/, 'json_object/json_array branch on a native JDoc argument');
like($lib_text, qr/json_doc::json_object_sql\(&pairs\)/, 'json_object native dispatch');
like($lib_text, qr/json_doc::json_array_sql\(args\)/, 'json_array native dispatch');
like($lib_text, qr/"json_insert" \| "json_replace" \| "json_set" =>/, 'json_insert/json_replace/json_set have an eval_scalar branch');
like($lib_text, qr/json_doc::json_insert_sql\(&args\[0\], &pairs\)/, 'json_insert dispatches legacy and native JSON');
like($lib_text, qr/json_doc::json_replace_sql\(&args\[0\], &pairs\)/, 'json_replace dispatches legacy and native JSON');
like($lib_text, qr/json_doc::json_set_sql\(&args\[0\], &pairs\)/, 'json_set dispatches legacy and native JSON');
like($lib_text, qr/"json_remove" =>/, 'json_remove has an eval_scalar branch');
like($lib_text, qr/json_doc::json_remove_sql\(&args\[0\], &paths\)/, 'json_remove dispatches legacy and native JSON');
like($lib_text, qr/"json_patch" =>/, 'json_patch has an eval_scalar branch');
like($lib_text, qr/json_doc::json_patch_sql\(&args\[0\], &args\[1\]\)/, 'json_patch dispatches legacy and native JSON');

# --- the format doc records the JSON1 dispatch --------------------------------

like($format_text, qr/JSON1 SQL dispatch \(`jawnql-functions::json_doc`\)/, 'format doc records the JSON1 SQL dispatch');
like($format_text, qr/is_jdoc/, 'format doc names is_jdoc');
like($format_text, qr/json_extract_sql/, 'format doc names json_extract_sql');
like($format_text, qr/json_each_sql/, 'format doc names json_each_sql');

done_testing();
