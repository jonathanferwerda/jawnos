# tests-for: engine/crates/jawn-web/tests/a4_fuzz_soak.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.5 fuzz/soak corpus: a deterministic malformed HTML/script
#            mutation corpus never panics the engine, hostile host-boundary
#            arguments are refused, and a long-running page with a one-shot
#            timer settles to idle at rest.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $test = read_file("$root/engine/crates/jawn-web/tests/a4_fuzz_soak.rs");
my $manifest = "$root/engine/Cargo.toml";
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

for my $case (
    'deterministic_mutation_corpus_never_panics',
    'hostile_host_boundary_arguments_are_refused',
    'long_running_page_settles_to_idle',
) {
    like($test, qr/fn \Q$case\E/, "the fuzz/soak corpus covers $case");
}
like($engine_doc, qr/A4\.5 fuzz\/soak corpus/, 'the engine design doc records the corpus');
like($compat_doc, qr/A4\.5 fuzz\/soak corpus/, 'the compatibility doc records the corpus');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a4_fuzz_soak 2>&1`;
    is($? >> 8, 0, 'cargo test a4_fuzz_soak passes') or diag($out);
    like($out, qr/long_running_page_settles_to_idle \.\.\. ok/, 'the soak test ran');
}

done_testing();
