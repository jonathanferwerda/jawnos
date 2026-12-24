# tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs house-shim built-ins surfaced by the table Wayland
#            host smoke test (the untrusted page run stopped at
#            "Object.defineProperty is not a function"): the JSON global,
#            Object.defineProperty/create/keys/getOwnPropertyNames/
#            getOwnPropertyDescriptor/freeze, accessor descriptor storage and
#            getter reads, and Array map/filter/forEach/indexOf. The full DOM
#            shim on jawnjs still needs accessor-set/prototype increments;
#            SpiderMonkey remains the mature real-page backend.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $runtime_rs = "$root/engine/crates/jawnjs/src/runtime.rs";
my $lib_rs = "$root/engine/crates/jawnjs/src/lib.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

ok(-f $runtime_rs, 'the jawnjs runtime exists');
my $src = read_file($runtime_rs);
for my $needle (
    'fn json_parse',
    'fn json_stringify',
    'fn object_define_property',
    'fn object_create',
    'fn object_keys',
    'fn object_get_own_names',
    'fn object_get_own_descriptor',
    'fn object_freeze',
    'struct Accessor',
    'fn read_member',
    '"JSON"',
    '"defineProperty"',
    '"getOwnPropertyNames"',
    '"map" | "filter" | "forEach"',
    '"indexOf"',
) {
    like($src, qr/\Q$needle\E/, "jawnjs provides $needle");
}

ok(-f $lib_rs, 'the jawnjs crate lib exists');
like(read_file($lib_rs), qr/pub mod runtime/, 'the runtime module is exported');

like(read_file($engine_doc), qr/A4\.6 jawnjs house-shim built-ins landed 2026-12-24/,
    'the engine design doc records the built-ins slice');
like(read_file($compat_doc), qr/A4\.6 jawnjs house-shim built-ins landed 2026-12-24/,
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
    like($out, qr/test result: ok/, 'the jawnjs unit tests ran');
}

done_testing();
