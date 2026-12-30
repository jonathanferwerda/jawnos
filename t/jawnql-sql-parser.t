# tests-for: engine/crates/jawnql-sql-parser/
# covers:    jawnql slice 3 (job 774, parent 703): the std-only SQLite-dialect
#            SQL front-end (lexer, typed AST, recursive-descent parser) driven
#            by the slice-0 SQL corpus fixture t/fixtures/jawnql-sql-corpus.json;
#            target corpus statements parse, deferred/malformed fragments fail
#            without panicking, and the crate's unit + integration tests pass.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use JSON::PP ();
use Test::More;

my $root    = abs_path("$FindBin::Bin/..");
my $crate   = "$root/engine/crates/jawnql-sql-parser";
my $cargo_toml = "$crate/Cargo.toml";
my $lib     = "$crate/src/lib.rs";
my $lexer   = "$crate/src/sql_lexer.rs";
my $ast     = "$crate/src/sql_ast.rs";
my $parser  = "$crate/src/sql_parser.rs";
my $corpus_test = "$crate/tests/sql_dialect.rs";
my $fixture = "$root/t/fixtures/jawnql-sql-corpus.json";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

for my $file ($cargo_toml, $lib, $lexer, $ast, $parser, $corpus_test, $fixture) {
	ok(-f $file, 'exists: ' . ($file =~ s{^\Q$root/\E}{}r));
}

my $manifest = slurp($cargo_toml);
my $lib_text = slurp($lib);
my $lexer_text = slurp($lexer);
my $parser_text = slurp($parser);
my $ast_text = slurp($ast);
my $test_text = slurp($corpus_test);

like($manifest, qr/^name = "jawnql-sql-parser"$/m, 'crate name');
like($manifest, qr/jawnql-types = \{ path = "\.\.\/jawnql-types" \}/, 'depends only on jawnql-types');
unlike($manifest, qr/^\s*(?:aes|chacha|zstd|lz4|serde|regex|nom|pest|peg)\b/m,
	'std-only parser (no external parser/codec dependencies)');

like($lib_text, qr/pub mod sql_lexer;/ , 'lib exposes the lexer module');
like($lib_text, qr/pub mod sql_ast;/   , 'lib exposes the ast module');
like($lib_text, qr/pub mod sql_parser;/, 'lib exposes the parser module');
like($lib_text, qr/pub fn parse_sql|pub use sql_parser::\{parse_sql, parse_statement\}/,
	'lib exports parse_sql/parse_statement');
like($lib_text, qr/code: &'static str/, 'ParseError carries a stable code');
like($lib_text, qr/UNSUPPORTED/, 'ParseError distinguishes unsupported constructs');

like($lexer_text, qr/TokenKind::Blob/, 'lexer tokenizes blob literals');
like($lexer_text, qr/TokenKind::Parameter/, 'lexer tokenizes parameters');
like($lexer_text, qr/QuotedIdent/, 'lexer tokenizes quoted identifiers');

for my $stmt (qw(Select Insert Update Delete CreateTable CreateIndex CreateView DropStatement AlterTable PragmaStatement Explain TransactionStatement MaintenanceStatement)) {
	like($ast_text, qr/\b$stmt\b/, "AST carries $stmt");
}
for my $expr (qw(Binary Unary Between Like InList InSubquery Exists Case Cast Collate Function)) {
	like($ast_text, qr/\b$expr\b/, "AST expression $expr");
}

like($parser_text, qr/fn parse_select\b/, 'parser parses SELECT');
like($parser_text, qr/fn parse_insert\b/, 'parser parses INSERT');
like($parser_text, qr/fn parse_update\b/, 'parser parses UPDATE');
like($parser_text, qr/fn parse_delete\b/, 'parser parses DELETE');
like($parser_text, qr/fn parse_create_table\b/, 'parser parses CREATE TABLE');
like($parser_text, qr/fn parse_create_index\b/, 'parser parses CREATE INDEX');
like($parser_text, qr/fn parse_create_view\b/, 'parser parses CREATE VIEW');
like($parser_text, qr/fn parse_alter\b/, 'parser parses ALTER TABLE');
like($parser_text, qr/fn parse_pragma\b/, 'parser parses PRAGMA');
like($parser_text, qr/fn parse_explain\b/, 'parser parses EXPLAIN');
like($parser_text, qr/fn parse_transaction\b/, 'parser parses transaction statements');
like($parser_text, qr/fn parse_maintenance\b/, 'parser parses maintenance statements');
like($parser_text, qr/unsupported\("UPSERT|UNSUPPORTED/, 'deferred constructs return UNSUPPORTED');

like($test_text, qr/jawnql-sql-corpus\.json/, 'corpus test reads the slice-0 SQL corpus fixture');
like($test_text, qr/target_corpus_statements_parse/, 'corpus test pins the target parse coverage');
like($test_text, qr/deferred_corpus_features_do_not_panic/, 'deferred statements cannot panic');

my $fixture_text = slurp($fixture);
my $corpus = eval { JSON::PP->new->decode($fixture_text) };
ok($corpus, 'corpus fixture decodes') or diag($@);
if ($corpus) {
	cmp_ok(scalar(@{ $corpus->{statements} || [] }), '>', 1000, 'corpus has the extracted statements');
}

# Build and run the crate's unit + corpus integration tests when cargo is here.
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 1 unless length $cargo;
	my $manifest_path = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest_path' -p jawnql-sql-parser 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-sql-parser passes (unit + corpus tests)') or diag($out);
}

done_testing;
