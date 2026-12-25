# tests-for: engine/crates/jawnjs/src/repl.rs engine/crates/jawnjs/src/lib.rs engine/crates/jawnjs/src/threads.rs engine/crates/jawnjs/examples/jawnjs_repl.rs engine/crates/jawnjs/examples/runtime_probe.rs engine/crates/jawnjs/tests/a410_repl.rs engine/crates/jawn-web/src/runtime.rs engine/crates/jawn-web/src/jawnjs_backend.rs engine/crates/jawn-web/src/lib.rs engine/crates/jawn-web/src/policy.rs engine/crates/jawn-web/src/console.rs engine/crates/jawn-web/src/bin/jawn_web_console.rs engine/crates/jawn-web/Cargo.toml engine/crates/jawn-web/tests/a410_console.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.10 jawnjs Terminal console REPL: the A4.10.1 REPL driver over a
#            persistent runtime (incomplete continuation, inspected result,
#            console drain/levels, interrupt, located errors), the A4.10.2
#            jawn-web console seam (JsRuntime inspect/console/interrupt, JsError
#            location/incomplete, Console driver, Page gate, jawn-web-console),
#            and the slices that build the Terminal console on them.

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
my $js_threads = read_file("$js/threads.rs");
my $web_runtime = read_file("$root/engine/crates/jawn-web/src/runtime.rs");
my $web_backend = read_file("$root/engine/crates/jawn-web/src/jawnjs_backend.rs");
my $web_lib = read_file("$root/engine/crates/jawn-web/src/lib.rs");
my $web_policy = read_file("$root/engine/crates/jawn-web/src/policy.rs");
my $web_console = read_file("$root/engine/crates/jawn-web/src/console.rs");
my $web_bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web_console.rs");
my $web_cargo = read_file("$root/engine/crates/jawn-web/Cargo.toml");
my $web_tests = read_file("$root/engine/crates/jawn-web/tests/a410_console.rs");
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

# A4.10.2 jawn-web console seam
like($web_runtime, qr/pub enum JsConsoleLevel/, 'the seam defines JsConsoleLevel');
like($web_runtime, qr/pub struct JsConsoleLine/, 'the seam defines JsConsoleLine');
like($web_runtime, qr/pub incomplete: bool/, 'JsError carries the incomplete flag');
for my $needle (qw/with_location with_incomplete is_incomplete fn inspect fn take_console_entries fn interrupt_handle/) {
    like($web_runtime, qr/\b$needle\b/, "the seam provides $needle");
}
for my $needle (qw/ConsoleLevel::Warn => JsConsoleLevel::Warn error.incomplete fn inspect fn take_console_entries fn interrupt_handle/) {
    like($web_backend, qr/\Q$needle\E/, "JawnJsRuntime maps $needle");
}
for my $needle (qw/pub fn inspect pub fn take_console_entries pub fn interrupt_handle/) {
    like($js_threads, qr/\Q$needle\E/, "SharedRuntime provides $needle");
}
for my $needle (qw/struct Console struct ConsoleTurn struct ConsoleError fn evaluate fn submit/) {
    like($web_console, qr/\b$needle\b/, "console.rs provides $needle");
}
like($web_policy, qr/fn allows_console\(/, 'policy has allows_console');
like($web_policy, qr/fn allows_console_for\(/, 'policy has allows_console_for');
like($web_lib, qr/mod console;/, 'lib.rs declares the console module');
like($web_lib, qr/pub use console::\{Console, ConsoleError, ConsoleTurn\}/, 'lib.rs re-exports the console');
like($web_lib, qr/fn console_eval\(/, 'Page has console_eval');
like($web_bin, qr/select_runtime/, 'the console bin selects a runtime');
like($web_bin, qr/allows_console_for/, 'the console bin uses the policy gate');
like($web_cargo, qr/name = "jawn-web-console"/, 'Cargo.toml declares jawn-web-console');
like($web_cargo, qr/required-features = \["jawnjs"\]/, 'the console bin needs jawnjs');
for my $name (qw/console_is_admitted_only_for_a_first_party_origin console_evaluates_lines_inspects_and_drains console_reports_located_errors_and_interrupts first_party_page_console_eval_runs_gated/) {
    like($web_tests, qr/fn $name\b/, "console test $name exists");
}
like($design, qr/A4\.10\.2 `jawn-web` console seam landed 2026-12-25/, 'design doc records A4.10.2');
like($acceptance, qr/A4\.10\.2 jawn-web console seam landed 2026-12-25/, 'compatibility doc records A4.10.2');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 9 unless length $cargo;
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
    my $console = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --features jawnjs --test a410_console 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawn-web --features jawnjs --test a410_console passes') or diag($console);
    like($console, qr/console_evaluates_lines_inspects_and_drains \.\.\. ok/, 'the console eval test ran');
    like($console, qr/console_reports_located_errors_and_interrupts \.\.\. ok/, 'the console interrupt test ran');
}

done_testing();
