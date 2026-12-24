# tests-for: engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs object-literal accessor syntax (`get x() {}`,
#            `set x(v) {}`), method shorthand (`foo(a) {}`) and a receiver-bound
#            `this` (top-level `this` is the global object), so the DOM shim's
#            node wrappers parse and run on the own runtime.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $ast = "$root/engine/crates/jawnjs/src/ast.rs";
my $parser = "$root/engine/crates/jawnjs/src/parser.rs";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

like(read_file($ast), qr/pub enum ObjectEntry\b/, 'the AST separates object members');
like(read_file($ast), qr/Getter\(String, Expr\)/, 'the AST has getter entries');
like(read_file($parser), qr/ObjectEntry::Getter/, 'the parser builds getter entries');
like(read_file($parser), qr/ObjectEntry::Setter/, 'the parser builds setter entries');
like(read_file($runtime), qr/ObjectEntry::Getter\(key, function_expr\)/,
    'the runtime installs getter accessors');
like(read_file($runtime), qr/Expr::This => Ok\(self\.lookup_ident\(env, "this"\)\)/,
    '`this` resolves through the call environment');
like(read_file($runtime), qr/object_literal_accessors_methods_and_this_binding/,
    'the accessor/this unit test is present');
like(read_file($engine_doc), qr/A4\.6 jawnjs object-literal accessors, method shorthand and `this` landed/,
    'the engine design doc records the accessor slice');
like(read_file($compat_doc), qr/\*\*Object-literal accessors\/methods and `this`:\*\*/,
    'the compatibility doc records the accessor slice');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/object_literal_accessors_methods_and_this_binding \.\.\. ok/,
        'the accessor/this test ran');
}

done_testing();
