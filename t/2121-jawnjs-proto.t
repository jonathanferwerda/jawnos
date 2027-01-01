# tests-for: engine/crates/jawnjs/src/runtime.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs object-model increment after the house-shim built-ins:
#            accessor setter invocation on member writes, a non-enumerable
#            prototype link, Object.create proto wiring, a lazy default
#            Function.prototype with constructor, `new F()` instance proto,
#            and prototype/accessor-aware method resolution. Surfaced by the
#            table Wayland host run_page smoke test. The full DOM shim still
#            needs jawnjs lexer regex/template-literal support (next slice).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $runtime_rs = "$root/engine/crates/jawnjs/src/runtime.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

ok(-f $runtime_rs, 'the jawnjs runtime exists');
my $src = read_file($runtime_rs);
for my $needle (
    'fn write_member',
    'fn read_member',
    'accessors.get(key).cloned()',
    'pub prototype: Option<ObjId>',
    'self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype',
    '"prototype"',
    'Object.create',
    # `new F()` links the lazily created F.prototype through read_member; the
    # raw get_prop missed it until job 00000483.
    'self.read_member(Value::Obj(id), "prototype")',
    'fn object_create',
    # script-level var/function declarations define global-object properties (job 00001167)
    'fn script_var_and_function_declarations_define_global_object_properties',
) {
    like($src, qr/\Q$needle\E/, "jawnjs provides $needle");
}

like(read_file($engine_doc), qr/A4\.6 jawnjs prototype\/new chain and accessor setters landed 2026-12-24/,
    'the engine design doc records the prototype/setter slice');
like(read_file($compat_doc), qr/A4\.6 jawnjs prototype\/new chain and accessor setters landed 2026-12-24/,
    'the compatibility doc records the prototype/setter slice');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 3 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/test result: ok/, 'the jawnjs unit tests ran');
    like($out, qr/script_var_and_function_declarations_define_global_object_properties \.\.\. ok/,
        'the global-object var/function declaration test passed');
}

done_testing();
