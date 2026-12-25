# tests-for: engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4 next five slices 9: jawnjs numeric literals (hex/binary/octal/
#            separators), operator/expression syntax gaps (** **= bitwise/shift
#            assignments, optional chaining, computed object keys, rest and
#            defaults in destructuring), Math.random + Math breadth, built-in
#            methods and instanceof breadth, and explicit house/vendor parse
#            budgets. Runs the crate unit tests for the new behavior.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $js = "$root/engine/crates/jawnjs/src";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $runtime = read_file("$js/runtime.rs");
my $lexer = read_file("$js/lexer.rs");
my $ast = read_file("$js/ast.rs");
my $parser = read_file("$js/parser.rs");

# Slice 69: numeric literals.
like($lexer, qr/b'x' \| b'X' => Some\(16u32\)/, 'the lexer reads hex literals');
like($lexer, qr/b'b' \| b'B' => Some\(2\)/, 'the lexer reads binary literals');
like($lexer, qr/b'o' \| b'O' => Some\(8\)/, 'the lexer reads octal literals');
like($lexer, qr/from_str_radix\(&digits, radix\)/, 'radix literals convert through from_str_radix');
like($lexer, qr/numeric separator/, 'the lexer rejects misplaced numeric separators');
like($lexer, qr/malformed 0\{prefix\}/, 'the lexer reports malformed radix literals');
like($runtime, qr/fn numeric_literals_parse_all_radices_and_separators/, 'with a unit test');
like($design, qr/A4\.6 jawnjs numeric literals landed 2026-12-24/, 'the design note records numeric literals');
like($acceptance, qr/A4\.6 jawnjs numeric literals landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 70: operator and expression syntax gaps.
like($ast, qr/Exp,/, 'the AST carries exponentiation');
like($ast, qr/BitAnd,/, 'the AST carries bitwise assignments');
like($ast, qr/ComputedProperty/, 'the AST carries computed object keys');
like($ast, qr/Rest\(Box<Pattern>\)/, 'the AST carries rest patterns');
like($ast, qr/Default\(Box<Pattern>, Box<Expr>\)/, 'the AST carries pattern defaults');
like($ast, qr/OptionalMember/, 'the AST carries optional member access');
like($ast, qr/OptionalCall/, 'the AST carries optional calls');
like($parser, qr/AssignOp::Exp/, 'the parser reads **=');
like($parser, qr/AssignOp::BitAnd/, 'the parser reads bitwise assignments');
like($parser, qr/AssignOp::UShr/, 'the parser reads >>>=');
like($parser, qr/BinOp::Exp/, 'the parser reads **');
like($parser, qr/fn parse_exponent/, 'exponentiation parses right-associatively');
like($parser, qr/"\?\."/, 'the lexer and parser read optional chaining');
like($parser, qr/ObjectEntry::ComputedProperty/, 'the parser reads computed object keys');
like($parser, qr/Pattern::Rest/, 'the parser reads rest in destructuring');
like($parser, qr/Pattern::Default/, 'the parser reads destructuring defaults');
like($lexer, qr/candidate == ">>>="/, 'the lexer reads >>>=');
like($runtime, qr/fn operator_and_expression_syntax_gaps_are_closed/, 'with a unit test');
like($design, qr/A4\.6 jawnjs operator and expression syntax landed 2026-12-24/, 'the design note records operator syntax');
like($acceptance, qr/A4\.6 jawnjs operator and expression syntax landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 72: Math.random and Math breadth.
like($runtime, qr/fn math_random\(/, 'Math.random exists');
like($runtime, qr/fn next_random/, 'the runtime seeds a deterministic RNG state');
like($runtime, qr/fn math_hypot\(/, 'Math.hypot exists');
like($runtime, qr/fn math_clz32\(/, 'Math.clz32 exists');
like($runtime, qr/fn math_imul\(/, 'Math.imul exists');
like($runtime, qr/fn math_fround\(/, 'Math.fround exists');
like($runtime, qr/set_prop\(math, "LN2"/, 'Math constants are installed');
like($runtime, qr/fn math_random_and_math_breadth_work/, 'with a unit test');
like($design, qr/A4\.6 jawnjs Math\.random and Math breadth landed 2026-12-24/, 'the design note records Math breadth');
like($acceptance, qr/A4\.6 jawnjs Math\.random and Math breadth landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 73: built-in methods and instanceof breadth.
like($runtime, qr/fn array_proto_lastindexof/, 'Array.prototype.lastIndexOf exists');
like($runtime, qr/fn array_proto_flat\b/, 'Array.prototype.flat exists');
like($runtime, qr/fn array_proto_flat_map/, 'Array.prototype.flatMap exists');
like($runtime, qr/fn array_proto_find_last\b/, 'Array.prototype.findLast exists');
like($runtime, qr/fn string_proto_code_point_at/, 'String.prototype.codePointAt exists');
like($runtime, qr/fn string_proto_replace_all/, 'String.prototype.replaceAll exists');
like($runtime, qr/fn string_proto_match_all/, 'String.prototype.matchAll exists');
like($runtime, qr/fn number_is_integer/, 'Number.isInteger exists');
like($runtime, qr/fn number_proto_to_fixed/, 'Number.prototype.toFixed exists');
like($runtime, qr/fn object_is_frozen/, 'Object.isFrozen exists');
like($runtime, qr/fn object_is_sealed/, 'Object.isSealed exists');
like($runtime, qr/fn object_prevent_extensions/, 'Object.preventExtensions exists');
like($runtime, qr/fn json_write_with/, 'JSON.stringify carries replacer and space');
like($runtime, qr/rt\.array_proto = array_proto/, 'arrays link to Array.prototype for instanceof');
like($runtime, qr/fn builtin_methods_and_instanceof_breadth_work/, 'with a unit test');
like($design, qr/A4\.6 jawnjs built-in methods and instanceof breadth landed 2026-12-24/, 'the design note records built-in breadth');
like($acceptance, qr/A4\.6 jawnjs built-in methods and instanceof breadth landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 75: parse budgets.
like($parser, qr/pub fn house\(\) -> ParseOptions/, 'a house parse budget exists');
like($parser, qr/pub fn vendor\(\) -> ParseOptions/, 'a vendor parse budget exists');
like($parser, qr/max_tokens: 2_000_000/, 'the house budget raises the token cap');
like($parser, qr/raise the script budget/, 'budget errors are actionable');
like($runtime, qr/fn parse_budgets_are_explicit_for_house_and_vendor_bundles/, 'with a unit test');
like($design, qr/A4\.6 jawnjs parse budgets landed 2026-12-24/, 'the design note records parse budgets');
like($acceptance, qr/A4\.6 jawnjs parse budgets landed 2026-12-24/, 'and the acceptance plan records it');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 6 unless length $cargo;
	local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
	like($out, qr/numeric_literals_parse_all_radices_and_separators/, 'the numeric literal test ran');
	like($out, qr/operator_and_expression_syntax_gaps_are_closed/, 'the operator syntax test ran');
	like($out, qr/math_random_and_math_breadth_work/, 'the Math breadth test ran');
	like($out, qr/builtin_methods_and_instanceof_breadth_work/, 'the built-in breadth test ran');
	like($out, qr/parse_budgets_are_explicit_for_house_and_vendor_bundles/, 'the parse budget test ran');
}

done_testing();
