# tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/tests/a46_first_turn.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs first-turn cost: the bundle-sized script measurement
#            test, the consolidated single-lock member/prototype resolution
#            path and its correctness test.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $runtime = read_file("$root/engine/crates/jawnjs/src/runtime.rs");
my $test = read_file("$root/engine/crates/jawnjs/tests/a46_first_turn.rs");
my $manifest = "$root/engine/Cargo.toml";
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

like($runtime, qr/let \(getter, data, prototype\) = \{/,
    'member reads lock one heap cell per prototype level');
like($runtime, qr/let \(accessor, prototype\) = \{/,
    'member writes lock one heap cell per prototype level');
like($test, qr/fn bundle_sized_first_turn_stays_bounded/,
    'the bundle-sized first-turn test exists');
like($test, qr/fn member_resolution_across_kinds_and_prototypes/,
    'the member/prototype correctness test exists');
like($test, qr/a46 first turn: bytes=/, 'the test records its measurement');
like($engine_doc, qr/A4\.6 jawnjs first-turn/, 'the engine design doc records the first-turn slice');
like($compat_doc, qr/A4\.6 jawnjs first-turn/, 'the compatibility doc records the first-turn slice');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 3 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs --test a46_first_turn 2>&1`;
    is($? >> 8, 0, 'cargo test a46_first_turn passes') or diag($out);
    like($out, qr/bundle_sized_first_turn_stays_bounded \.\.\. ok/, 'the first-turn test ran');
    like($out, qr/member_resolution_across_kinds_and_prototypes \.\.\. ok/,
        'the member resolution test ran');
}

done_testing();
