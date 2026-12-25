# tests-for: engine/crates/jawnjs/src/repl.rs engine/crates/jawnjs/src/lib.rs engine/crates/jawnjs/examples/jawnjs_repl.rs engine/crates/jawnjs/examples/runtime_probe.rs engine/crates/jawnjs/tests/a410_repl.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.10 jawnjs Terminal console REPL: the A4.10.1 REPL driver over a
#            persistent runtime (incomplete continuation, inspected result,
#            console drain/levels, interrupt, located errors) and the slices
#            that build the Terminal console on it.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $js = "$root/engine/crates/jawnjs/src";
my $repl_src = read_file("$js/repl.rs");
my $lib_src = read_file("$js/lib.rs");
my $example_src = read_file("$root/engine/crates/jawnjs/examples/jawnjs_repl.rs");
my $probe_src = read_file("$root/engine/crates/jawnjs/examples/runtime_probe.rs");
my $test_src = read_file("$root/engine/crates/jawnjs/tests/a410_repl.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# A4.10.1 REPL driver
for my $needle (qw/struct Repl struct ReplTurn struct ReplError fn evaluate fn submit fn interrupt_handle fn pending_input fn is_continuing/) {
    like($repl_src, qr/\b$needle\b/, "repl.rs provides $needle");
}
for my $needle (qw/is_incomplete take_console_entries console_dropped inspect_with_limits clear_console_lines clear_interrupt/) {
    like($repl_src, qr/\Q$needle\E/, "repl.rs uses $needle");
}
like($lib_src, qr/pub mod repl;/, 'lib.rs declares the repl module');
like($lib_src, qr/pubs?[^;]*Repl,\s*ReplError,\s*ReplTurn/, 'lib.rs re-exports Repl types');
like($example_src, qr/Repl::new\(\)/, 'the example creates a Repl');
like($example_src, qr/jawnjs> /, 'the example prints the prompt');
like($probe_src, qr/\brepl_driver_eval\b/, 'runtime_probe has repl_driver_eval');
like($probe_src, qr/\brepl_continuation\b/, 'runtime_probe has repl_continuation');
like($probe_src, qr/\brepl_console_drain\b/, 'runtime_probe has repl_console_drain');
like($probe_src, qr/\brepl_interrupt_and_location\b/, 'runtime_probe has repl_interrupt_and_location');
for my $name (qw/repl_evaluates_lines_and_keeps_globals repl_continues_incomplete_input repl_drains_console_levels_and_reports_dropped repl_interrupt_stops_runaway_eval_and_keeps_globals repl_reports_located_syntax_errors_and_keeps_running repl_caps_input_and_clears_pending repl_inspect_limits_bound_output/) {
    like($test_src, qr/fn $name\b/, "crate test $name exists");
}
like($design, qr/A4\.10\.1 `jawnjs` REPL driver/, 'design doc records A4.10.1');
like($acceptance, qr/A4\.10\.1 jawnjs REPL driver landed 2026-12-25/, 'compatibility doc records A4.10.1');
like($acceptance, qr/106 of 106 pass/, 'the report pins the runtime probe total');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 8 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $manifest = "$root/engine/Cargo.toml";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    for my $name (qw/repl_evaluates_lines_and_keeps_globals repl_continues_incomplete_input repl_interrupt_stops_runaway_eval_and_keeps_globals/) {
        like($out, qr/$name \.\.\. ok/, "the $name test ran");
    }
    my $run = `printf '1 + 2\n:quit\n' | '$cargo' run --offline --manifest-path '$manifest' -p jawnjs --example jawnjs_repl 2>&1`;
    is($? >> 8, 0, 'the jawnjs_repl example exits cleanly') or diag($run);
    like($run, qr/jawnjs> 3/, 'the example evaluates 1 + 2');
}

done_testing();
