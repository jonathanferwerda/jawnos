# tests-for: engine/crates/jawnjs/src/runtime.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs Map and Set built-ins: constructors (including an
#            iterable of entries), size, set/get/has/delete/clear and
#            keys/values/entries/forEach for Map; add/has/delete/clear/values/
#            forEach for Set; object keys compare by identity.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

my $src = read_file($runtime);
for my $needle (
    'Map(Vec<(Value, Value)>)',
    'Set(Vec<Value>)',
    'fn call_map_method',
    'fn call_set_method',
    'fn map_constructor',
    'fn set_constructor',
    'fn map_and_set_builtins',
) {
    like($src, qr/\Q$needle\E/, "runtime provides $needle");
}
like(read_file($engine_doc), qr/A4\.6 jawnjs `Map` and `Set` landed 2026-12-24/,
    'the engine design doc records the Map/Set slice');
like(read_file($compat_doc), qr/\*\*Map\/Set:\*\*/, 'the compatibility doc records Map/Set');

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
    like($out, qr/map_and_set_builtins \.\.\. ok/, 'the Map/Set test ran');
}

done_testing();
