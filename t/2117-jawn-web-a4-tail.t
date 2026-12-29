# tests-for: engine/Cargo.toml engine/Cargo.lock engine/crates/jawnjs/ engine/crates/jawn-web-core/src/hardening.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-core/src/lib.rs engine/crates/jawn-web/tests/ scripts/jawn_web_harness.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A4 tail slices that finish the JS runtime integration: A4.5
#            host-boundary hardening, the A4.6 dependency-free jawnjs runtime
#            (parser/interpreter/host ABI/promises) and the A4.7 compatibility
#            harness. Per-machine runs and per-machine
#            measurements remain later A4.6/A4.7 steps; this test pins the new
#            modules, the harness and the docs that record them.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $manifest = "$root/engine/Cargo.toml";
my $jawnjs_dir = "$root/engine/crates/jawnjs";
my $hardening = "$root/engine/crates/jawn-web-core/src/hardening.rs";
my $integration = "$root/engine/crates/jawn-web/tests/a4_hardening.rs";
my $harness = "$root/scripts/jawn_web_harness.pl";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

# --- A4.5 hardening module ----------------------------------------------
ok(-f $hardening, 'the hardening module exists');
my $harden_src = read_file($hardening);
for my $needle (
    'pub struct HostArguments',
    'pub enum BoundaryError',
    'pub struct ReentrancyGuard',
    'pub fn with_host_boundary',
    'pub fn validate_host_name',
    'pub fn validate_host_string',
    'pub const INTEGRITY_JS',
    'pub fn install_integrity',
    'MAX_HOST_STRING_BYTES',
    'MAX_HOST_REENTRANCY_DEPTH',
) {
    like($harden_src, qr/\Q$needle\E/, "hardening exposes $needle");
}
like($harden_src, qr/mod tests/, 'hardening ships unit tests');

ok(-f $integration, 'the hardening integration test exists');
my $itest = read_file($integration);
like($itest, qr/hostile_pages_and_scripts_are_contained_without_panicking/,
    'a fuzz/soak containment test drives malformed pages');
like($itest, qr/ReentrancyGuard/, 'the integration test exercises the guard');

# lib.rs wires the module and re-exports the boundary API.
my $lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
like($lib, qr/jawn_web_core::\{[^}]*\bhardening\b/, 'lib.rs re-exports the hardening module from jawn-web-core');
like($lib, qr/pub use hardening::/, 'lib.rs re-exports the hardening API');

# --- A4.6 jawnjs runtime -------------------------------------------------
for my $file (qw(Cargo.toml src/lib.rs src/lexer.rs src/ast.rs src/parser.rs src/runtime.rs)) {
    my $path = "$jawnjs_dir/$file";
    ok(-f $path, "jawnjs $file exists");
}
my $cargo_toml = read_file("$root/engine/Cargo.toml");
like($cargo_toml, qr/"crates\/jawnjs"/, 'the workspace includes jawnjs');

my $runtime_src = read_file("$jawnjs_dir/src/runtime.rs");
for my $needle (
    'pub struct Runtime',
    'pub enum Value',
    'pub fn define_host_function',
    'pub fn call_global',
    'pub fn drain_jobs',
    'CONFORMANCE_SCRIPTS',
    'run_conformance_scripts',
    'PromiseState',
    'instruction budget',
) {
    like($runtime_src, qr/\Q$needle\E/, "jawnjs runtime provides $needle");
}
like($runtime_src, qr/conformance_corpus_runs_through_the_seam/,
    'the conformance corpus test is present');
like($runtime_src, qr/instruction_budget_stops_an_endless_loop/,
    'the script budget/watchdog test is present');

# --- A4.7 harness --------------------------------------------------------
ok(-f $harness, 'the compatibility harness script exists');
my $harness_src = read_file($harness);
like($harness_src, qr/jawn-web A4 compatibility harness/, 'harness has a title');
like($harness_src, qr/jawnjs_runtime/, 'harness reports the jawnjs row');
like($harness_src, qr/SHIM-NEEDED/, 'harness records shim/policy decisions honestly');

my $list = `$^X "$harness" --list 2>&1`;
is($? >> 8, 0, 'harness --list exits 0');
like($list, qr/runtime_seam/, '--list prints the runtime seam row');
like($list, qr/hardening/, '--list prints the hardening row');

my $json = `$^X "$harness" --json 2>&1`;
is($? >> 8, 0, 'harness --json exits 0');
like($json, qr/"harness":"jawn-web-a4"/, '--json prints the machine form');
like($json, qr/"id":"jawnjs_runtime"/, '--json includes the jawnjs row');

# --- docs ---------------------------------------------------------------
like(read_file($engine_doc), qr/A4\.5 host-boundary hardening landed 2026-12-24/,
    'the engine design doc records the A4.5 hardening slice');
like(read_file($engine_doc), qr/A4\.6 jawnjs (parser\/interpreter|runtime) first slices landed 2026-12-24/,
    'the engine design doc records the A4.6 jawnjs slice');
like(read_file($engine_doc), qr/A4\.7 compatibility harness started 2026-12-24/,
    'the engine design doc records the A4.7 harness start');
like(read_file($compat_doc), qr/A4 tail slices landed 2026-12-24/,
    'the compatibility doc records the A4 tail slices');

# --- jawnjs cargo tests --------------------------------------------------
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 4 unless length $cargo;

    my $target = tempdir(CLEANUP => 1);
    local $ENV{CARGO_TARGET_DIR} = $target;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/test result: ok/, 'the jawnjs unit tests ran');
    like($out, qr/conformance_corpus_runs_through_the_seam/,
        'the conformance corpus test ran');
    like($out, qr/instruction_budget_stops_an_endless_loop/,
        'the budget/watchdog test ran');
}

done_testing();
