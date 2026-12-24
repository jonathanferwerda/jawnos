# tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/parser.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs shim built-ins: String/Number/Math/isFinite/isNaN,
#            Function.prototype.call/apply and Array.prototype for the `.call`
#            idiom, Array slice/splice/shift/unshift and Array.isArray, String
#            split/trim, the `arguments` binding, in/instanceof, bitwise/shift
#            operators and `typeof` reporting functions.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $parser = "$root/engine/crates/jawnjs/src/parser.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

my $src = read_file($runtime);
for my $needle (
    'fn string_constructor',
    'fn number_constructor',
    'fn math_floor',
    'fn is_finite',
    'fn is_nan',
    'fn array_is_array',
    'fn function_call_native',
    'fn function_apply_native',
    'fn array_proto_join',
    'fn string_number_math_and_array_builtins',
    'fn to_int32',
) {
    like($src, qr/\Q$needle\E/, "runtime provides $needle");
}
like($src, qr/vars\s*\.\s*insert\("arguments"/s, 'user functions bind `arguments`');
like($src, qr/BinOp::In =>/, 'the runtime evaluates `in`');
like($src, qr/BinOp::Shl =>/, 'the runtime evaluates shifts');
like(read_file($parser), qr/fn parse_shift\b/, 'the parser has shift precedence');
like(read_file($parser), qr/fn parse_bit_or\b/, 'the parser has bitwise precedence');
like(read_file($engine_doc), qr/A4\.6 jawnjs shim built-ins and operators landed 2026-12-24/,
    'the engine design doc records the built-ins slice');
like(read_file($compat_doc), qr/\*\*Shim built-ins and operators:\*\*/,
    'the compatibility doc records the built-ins slice');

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
    like($out, qr/string_number_math_and_array_builtins \.\.\. ok/,
        'the built-ins test ran');
}

done_testing();
