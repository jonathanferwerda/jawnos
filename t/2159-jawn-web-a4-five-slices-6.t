# tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A4 slices on jawnjs: the real `delete` operator,
#            Function.prototype.bind, Error subclasses, URI encode/decode
#            functions and `do...while`. The crate tests cover behavior; this
#            pins the modules, entry points and docs, and runs cargo test -p jawnjs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawnjs";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $runtime = read_file("$crate/src/runtime.rs");
my $lexer = read_file("$crate/src/lexer.rs");
my $ast = read_file("$crate/src/ast.rs");
my $parser = read_file("$crate/src/parser.rs");

# Slice 1: A4.6 jawnjs delete operator.
like($runtime, qr/fn eval_delete\b/, 'delete dispatches on the expression target');
like($runtime, qr/Expr::Unary \{ op: UnaryOp::Delete/, 'unary delete is handled before evaluating');
like($runtime, qr/delete_removes_object_properties_and_array_elements/, 'with a unit test');
like($design, qr/A4\.6 jawnjs `delete` operator landed 2026-12-24/,
	'the design note records delete');
like($acceptance, qr/A4\.6 jawnjs `delete` operator landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.6 jawnjs Function.prototype.bind.
like($runtime, qr/fn function_bind_native\b/, 'a binding native function exists');
like($runtime, qr/set_prop\(function_proto, "bind"/, 'bind is installed on Function.prototype');
like($runtime, qr/function_bind_binds_this_and_partial_arguments/, 'with a unit test');
like($design, qr/A4\.6 jawnjs `Function\.prototype\.bind` landed 2026-12-24/,
	'the design note records bind');
like($acceptance, qr/A4\.6 jawnjs `Function\.prototype\.bind` landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A4.6 jawnjs Error subclasses.
like($runtime, qr/error_protos: BTreeMap<String, ObjId>/, 'subclass prototypes are indexed');
like($runtime, qr/"TypeError",\s*"RangeError",\s*"SyntaxError"/s, 'the subclass constructors are installed');
like($runtime, qr/error_subclasses_construct_and_inherit/, 'with a unit test');
like($design, qr/A4\.6 jawnjs Error subclasses landed 2026-12-24/,
	'the design note records Error subclasses');
like($acceptance, qr/A4\.6 jawnjs Error subclasses landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A4.6 jawnjs URI functions.
like($runtime, qr/fn percent_encode\b/, 'percent encoding exists');
like($runtime, qr/fn percent_decode\b/, 'and percent decoding');
like($runtime, qr/fn uri_decode_component\b/, 'decodeURIComponent crosses the seam');
like($runtime, qr/uri_functions_encode_and_decode_with_uri_error/, 'with a unit test');
like($design, qr/A4\.6 jawnjs URI functions landed 2026-12-24/,
	'the design note records the URI functions');
like($acceptance, qr/A4\.6 jawnjs URI functions landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A4.6 jawnjs do...while.
like($lexer, qr/Kw::Do\b/, 'the lexer knows the do keyword');
like($ast, qr/DoWhile \{/, 'the AST carries do...while');
like($parser, qr/Stmt::DoWhile/, 'the parser builds do...while');
like($runtime, qr/do_while_runs_body_before_test_and_honors_break_continue/, 'with a unit test');
like($design, qr/A4\.6 jawnjs `do\.\.\.while` landed 2026-12-24/,
	'the design note records do...while');
like($acceptance, qr/A4\.6 jawnjs `do\.\.\.while` landed 2026-12-24/,
	'and the acceptance plan records it');

# Cargo: the crate tests pass.
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;
	local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
	like($out, qr/delete_removes_object_properties_and_array_elements/, 'the delete test ran');
	like($out, qr/do_while_runs_body_before_test_and_honors_break_continue/, 'the do...while test ran');
}

done_testing();
