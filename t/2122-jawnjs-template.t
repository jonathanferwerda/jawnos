# tests-for: engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/runtime.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs template literals: lexer scanning of backtick
#            templates and `${...}` interpolations with nested braces,
#            strings, nested templates and comments; AST TemplatePart and
#            Expr::Template; parser parsing each interpolation as an
#            expression; runtime concatenation with string coercion.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $lexer = "$root/engine/crates/jawnjs/src/lexer.rs";
my $parser = "$root/engine/crates/jawnjs/src/parser.rs";
my $ast = "$root/engine/crates/jawnjs/src/ast.rs";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

like(read_file($lexer), qr/fn read_template\b/, 'the lexer scans template literals');
like(read_file($lexer), qr/Template\(Vec<TemplatePart>\)/, 'the lexer emits a Template token');
like(read_file($lexer), qr/fn read_template_expr\b/, 'the lexer captures interpolation source');
like(read_file($ast), qr/Expr::Template|Template\(Vec<TemplatePart>\)/, 'the AST carries templates');
like(read_file($parser), qr/LexTemplatePart::Expr/, 'the parser parses template interpolations');
like(read_file($runtime), qr/template_literals_interpolate_and_nest/,
    'the runtime unit test is present');
like(read_file($engine_doc), qr/A4\.6 jawnjs template literals landed 2026-12-24/,
    'the engine design doc records the template slice');
like(read_file($compat_doc), qr/\*\*Template literals:\*\*/, 
    'the compatibility doc records the template slice');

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
    like($out, qr/template_literals_interpolate_and_nest \.\.\. ok/,
        'the template literal test ran');
}

done_testing();
