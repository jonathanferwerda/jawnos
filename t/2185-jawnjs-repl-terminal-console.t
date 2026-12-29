# tests-for: engine/crates/jawnjs/src/repl.rs engine/crates/jawnjs/src/lib.rs engine/crates/jawnjs/src/threads.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/examples/jawnjs_repl.rs engine/crates/jawnjs/examples/runtime_probe.rs engine/crates/jawnjs/tests/a410_repl.rs engine/crates/jawn-web-core/src/runtime.rs engine/crates/jawn-web-host/src/jawnjs_backend.rs engine/crates/jawn-web-host/src/backend.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-core/src/lib.rs engine/crates/jawn-web-net/src/policy.rs engine/crates/jawn-web-net/src/console.rs engine/crates/jawn-web/src/bin/jawn_web_console.rs engine/crates/jawn-web/Cargo.toml engine/crates/jawn-web/tests/a410_console.rs scripts/build_web.pl lib/JawnOS/Manager/Part37.pm lib/JawnOS/Controller/manager_ws.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Controller/manager_misc9.pm public/js/manager/terminal.js public/js/manager/terminal/01_render_input.js public/js/manager/terminal/02_events.js public/js/manager/terminal/03_js_console.js public/js/chunks/console_router.js templates/terminal/body.html.ep templates/terminal/style.html.ep templates/terminal/terminal.html.ep templates/terminal/configure.html.ep perl/help/topics_web.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.10 jawnjs Terminal console REPL: the A4.10.1 REPL driver over a
#            persistent runtime (incomplete continuation, inspected result,
#            console drain/levels, interrupt, located errors), the A4.10.2
#            jawn-web console seam (JsRuntime inspect/console/interrupt, JsError
#            location/incomplete, Console driver, Page gate, jawn-web-console),
#            and the A4.10.3 Terminal JS console mode on the page host.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $js = "$root/engine/crates/jawnjs/src";
my $repl_src = read_file("$js/repl.rs");
my $lib_src = read_file("$js/lib.rs");
my $example_src = read_file("$root/engine/crates/jawnjs/examples/jawnjs_repl.rs");
my $probe_src = read_file("$root/engine/crates/jawnjs/examples/runtime_probe.rs");
my $test_src = read_file("$root/engine/crates/jawnjs/tests/a410_repl.rs");
my $js_threads = read_file("$js/threads.rs");
my $web_runtime = read_file("$root/engine/crates/jawn-web-core/src/runtime.rs");
my $web_backend = read_file("$root/engine/crates/jawn-web-host/src/jawnjs_backend.rs");
my $engine_backend = read_file("$root/engine/crates/jawn-web-host/src/backend.rs");
my $web_lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
my $web_policy = read_file("$root/engine/crates/jawn-web-net/src/policy.rs");
my $web_console = read_file("$root/engine/crates/jawn-web-net/src/console.rs");
my $web_bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web_console.rs");
my $web_cargo = read_file("$root/engine/crates/jawn-web/Cargo.toml");
my $web_tests = read_file("$root/engine/crates/jawn-web/tests/a410_console.rs");
my $js_runtime = read_file("$js/runtime.rs");
my $terminal_body = read_file("$root/templates/terminal/body.html.ep");
my $terminal_style = read_file("$root/templates/terminal/style.html.ep");
my $terminal_index = read_file("$root/public/js/manager/terminal.js");
my $terminal_render = read_file("$root/public/js/manager/terminal/01_render_input.js");
my $terminal_js = read_file("$root/public/js/manager/terminal/03_js_console.js");
my $console_router = read_file("$root/public/js/chunks/console_router.js");
my $terminal_controller = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
my $topics_web = read_file("$root/perl/help/topics_web.pl");
my $build_web = read_file("$root/scripts/build_web.pl");
my $part37 = read_file("$root/lib/JawnOS/Manager/Part37.pm");
my $manager_ws = read_file("$root/lib/JawnOS/Controller/manager_ws.pm");
my $terminal_template = read_file("$root/templates/terminal/terminal.html.ep");
my $terminal_configure = read_file("$root/templates/terminal/configure.html.ep");
my $terminal_events = read_file("$root/public/js/manager/terminal/02_events.js");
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
like($web_lib, qr/jawn_web_net::\{[^}]*\bconsole\b/, 'lib.rs re-exports the console module from jawn-web-net');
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

# A4.10.3 Terminal JS console mode
for my $needle (qw/pub fn set_console_admission fn console_eval_line fn console_eval_host fn console_reset_host fn console_result_json/) {
    like($js_runtime, qr/\Q$needle\E/, "jawnjs runtime provides $needle");
}
like($js_runtime, qr/__jawn_console_eval/, 'the runtime installs __jawn_console_eval');
like($js_runtime, qr/__jawn_console_reset/, 'the runtime installs __jawn_console_reset');
like($js_threads, qr/pub fn set_console_admission/, 'SharedRuntime forwards console admission');
like($web_runtime, qr/fn set_console_admission/, 'the seam has set_console_admission');
like($web_backend, qr/fn set_console_admission/, 'JawnJsRuntime forwards console admission');
like($web_lib, qr/set_console_admission\(policy\.allows_console_for\(url\)\)/, 'run_page admits the console by policy');
like($terminal_body, qr/view="js_console"/, 'the Terminal template has the JS console view');
like($terminal_body, qr/terminal_js_input/, 'the Terminal template has the JS console input');
like($terminal_body, qr/terminal_js_output/, 'the Terminal template has the JS console output');
like($terminal_body, qr/terminal_js_clear/, 'the Terminal template has the JS console clear button');
like($terminal_body, qr/subs::ui\('JS console'\)/, 'the JS console tab is translatable');
like($terminal_style, qr/\.terminal_js_row/, 'the JS console row is styled');
like($terminal_style, qr/\.terminal_js_input/, 'the JS console input is styled');
like($terminal_controller, qr/interactive_terminal terminal errors log js_console/, 'the terminal view allowlist admits js_console');
like($terminal_index, qr/03_js_console\.js/, 'the Terminal index names 03_js_console.js');
like($terminal_render, qr/name === 'js_console'/, 'terminalSetView focuses the JS console');
for my $needle (qw/terminalJsConsoleEval terminalJsConsoleSubmit terminalJsConsoleReset terminalJsConsoleFallback __jawn_console_eval __jawn_console_reset/) {
    like($terminal_js, qr/\Q$needle\E/, "03_js_console.js provides $needle");
}
like($console_router, qr/__jawn_console_eval/, 'console_router terminalJs uses the engine console host');
for my $name (qw/page_console_host_evaluates_continues_drains_and_refuses run_page_admits_the_console_only_for_a_first_party_page/) {
    like($web_tests, qr/fn $name\b/, "console test $name exists");
}
like($design, qr/A4\.10\.3 Terminal JS console mode landed 2026-12-25/, 'design doc records A4.10.3');
like($acceptance, qr/A4\.10\.3 Terminal JS console mode landed 2026-12-25/, 'compatibility doc records A4.10.3');

# A4.10.4 console policy, capability gate and help
like($web_policy, qr/pub console_origins: Vec<String>/, 'PagePolicy carries console_origins');
like($web_policy, qr/fn allow_console_origin\(/, 'PagePolicy has allow_console_origin');
like($engine_backend, qr/pub fn console_capable/, 'backend reports console_capable');
like($engine_backend, qr/console\\":/, 'the capability record carries console');
like($web_lib, qr/console_capable/, 'lib.rs re-exports console_capable');
like($topics_web, qr/JS console is the fifth view/, 'the Terminal help topic describes the JS console');
like($topics_web, qr/Switch to JS console to evaluate/, 'the Terminal help steps cover the JS console');
for my $name (qw/pinned_console_origin_refuses_another_origin console_capability_follows_the_jawnjs_build a410_exit_first_party_console_round_trip_and_untrusted_refusal/) {
    like($web_tests, qr/fn $name\b/, "console test $name exists");
}
like($design, qr/A4\.10\.4 Console policy, capability gate and help landed 2026-12-25/, 'design doc records A4.10.4');
like($acceptance, qr/A4\.10\.4 console policy and capability gate landed 2026-12-25/, 'compatibility doc records A4.10.4');

# A4.10.5 exit tests, measurements and docs
like($design, qr/A4\.10\.5 A4\.10 exit tests, measurements and docs landed 2026-12-25/, 'design doc records A4.10.5');
like($acceptance, qr/A4\.10\.5 A4\.10 exit tests, measurements and docs landed 2026-12-25/, 'compatibility doc records A4.10.5');
like($design, qr/### A4\.10 console measurements \(2026-12-25\)/, 'the design doc records the A4.10 console measurements');
for my $machine ('box (dev)', 'laptop', 'phone (android-preload)') {
    like($design, qr/\| \Q$machine\E \|/, "the measurement table has a $machine row");
}

# A4.10.6 pty-backed Terminal JS console session
for my $needle (qw/jawn-web-console/) {
    like($build_web, qr/\Q$needle\E/, "build_web.pl names $needle");
}
like($build_web, qr/features\s*=>\s*'jawnjs'/, 'build_web.pl builds the console with the jawnjs feature');
like($part37, qr/terminal_shell_clean/, 'Part37 keeps terminal_shell_clean');
like($part37, qr/my \$kind = \(\(\$spec->\{'kind'\} \/\/ ''\) eq 'js'/, 'terminal_shell_clean admits kind js');
like($part37, qr/sub terminal_shell_label/, 'Part37 has terminal_shell_label');
like($part37, qr/JawnJS console/, 'the console session label is named');
like($part37, qr/\.\/perl\/web\/jawn-web-console/, 'the session runs the staged console binary');
like($part37, qr/JawnJS console is not staged/, 'a missing stage explains itself');
like($part37, qr/kind => \$spec->\{'kind'\} \|\| ''/, 'session status carries the kind');
like($manager_ws, qr/terminal_local'.*?kind => \$data->\{'kind'\}/s, 'terminal_local forwards the kind');
like($manager_ws, qr/kind => \$data->\{'kind'\}/, 'terminal_open forwards the kind');
for my $needle (qw/session_kind/) {
    like($terminal_controller, qr/\Q$needle\E/, "the Terminal controller carries $needle");
}
like($terminal_controller, qr/kind => \$s->\{'kind'\} \|\| ''/, 'open sessions carry the kind');
like($terminal_template, qr/session_kind/, 'the Terminal page passes the session kind');
like($terminal_body, qr/data-session-kind/, 'the Terminal root carries the session kind');
like($terminal_body, qr/terminal_js_connect/, 'the Terminal has the JS console session button');
like($terminal_body, qr/data-kind="js"/, 'the JS console button names kind js');
like($terminal_body, qr/data-kind="<%= \$s->\{'kind'\} \|\| '' %>"/, 'open session rows carry data-kind');
like($terminal_configure, qr/terminal_js_connect/, 'the standalone config template has the JS console button');
like($terminal_render, qr/function terminalShellConnect\(host, user, port, kind\)/, 'terminalShellConnect takes the kind');
like($terminal_render, qr/info\['kind'\] === 'js'/, 'the shell status marks the console current');
like($terminal_events, qr/data-session-kind/, 'terminalOpenSession sends the session kind');
like($terminal_events, qr/session_kind: data\['kind'\]/, 'terminalOpener passes the session kind');
like($terminal_events, qr/kind: row\.attr\('data-kind'\)/, 'Open sessions keeps the kind');
like($web_bin, qr/strip_terminal_keys/, 'the console binary strips pty key escapes');
like($web_bin, qr/jawnjs> /, 'the console binary prints the jawnjs prompt');
like($topics_web, qr/JawnJS console button/, 'the Terminal help topic describes the pty console session');
like($topics_web, qr/choose JawnJS console/, 'the Terminal help steps open the pty console session');
like($design, qr/A4\.10\.6 pty-backed Terminal JS console session landed 2026-12-25/, 'design doc records A4.10.6');
like($acceptance, qr/A4\.10\.6 pty-backed Terminal JS console session landed 2026-12-25/, 'compatibility doc records A4.10.6');

# A4.10.7 Ctrl+C interrupt/clear and Ctrl+D close
like($web_bin, qr/static INTERRUPTED: AtomicBool/, 'the console binary catches SIGINT');
like($web_bin, qr/fn install_sigint_handler/, 'the console binary installs a SIGINT handler');
like($web_bin, qr/fn spawn_interrupt_watcher/, 'the console binary watches Ctrl+C during eval');
like($web_bin, qr/fn spawn_input_reader/, 'the console binary reads stdin on its own thread');
like($web_bin, qr/fn stdin_is_tty/, 'the console binary tells a pty from a pipe');
like($web_bin, qr/ReadEvent::Close/, 'the console binary closes on Ctrl+D/EOF');
like($web_bin, qr/console\.reset\(\)/, 'the console binary resets pending input on interrupt');
like($topics_web, qr/Ctrl\+D closes the session/, 'the Terminal help topic explains Ctrl+C and Ctrl+D');
like($design, qr/A4\.10\.7 pty console Ctrl\+C\/Ctrl\+D landed 2026-12-25/, 'design doc records A4.10.7');
like($acceptance, qr/A4\.10\.7 pty console Ctrl\+C\/Ctrl\+D landed 2026-12-25/, 'compatibility doc records A4.10.7');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

my $console_bin = '';

SKIP: {
    skip 'no cargo toolchain on this machine', 13 unless length $cargo;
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
    like($console, qr/page_console_host_evaluates_continues_drains_and_refuses \.\.\. ok/, 'the page console host test ran');
    my $built = `'$cargo' build --offline --manifest-path '$manifest' -p jawn-web --features jawnjs --bin jawn-web-console 2>&1`;
    is($? >> 8, 0, 'the jawn-web-console binary builds') or diag($built);
    my $target = $ENV{CARGO_TARGET_DIR} || "$root/engine/target";
    $console_bin = "$target/debug/jawn-web-console";
    my $console_run = `printf '1 + 2\n' | '$console_bin' 2>&1`;
    is($? >> 8, 0, 'the jawn-web-console binary exits cleanly at EOF') or diag($console_run);
    like($console_run, qr/jawnjs> 3/, 'the console binary evaluates 1 + 2 and closes on EOF');
}
SKIP: {
    skip 'no console binary or IO::Pty for the pty test', 6
        unless length $console_bin && -x $console_bin && eval { require IO::Pty; 1 };
    require POSIX;
    my $pty = IO::Pty->new or die "IO::Pty: $!";
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) {
        $pty->close_slave;
        $pty->make_slave_controlling_terminal() or POSIX::_exit(126);
        my $slave = $pty->slave;
        open STDIN, '<&', $slave or POSIX::_exit(125);
        open STDOUT, '>&', $slave or POSIX::_exit(124);
        open STDERR, '>&', $slave or POSIX::_exit(123);
        my $quoted = $console_bin;
        $quoted =~ s/'/'\\''/g;
        exec('sh', '-c', "stty sane 2>/dev/null; exec '$quoted'") or POSIX::_exit(127);
    }
    $pty->close_slave;
    my $buf = '';
    my $read_until = sub {
        my ($pat, $secs) = @_;
        my $expires = time + $secs;
        while (time < $expires) {
            if ($buf =~ $pat) { $buf = $'; return 1; }
            my $rin = '';
            vec($rin, fileno($pty), 1) = 1;
            if (select(my $ready = $rin, undef, undef, 0.1)) {
                my $chunk;
                my $n = sysread($pty, $chunk, 4096);
                next unless defined $n && length $n;
                $buf .= $chunk;
            }
        }
        return 0;
    };
    ok($read_until->(qr/jawnjs> /, 5), 'the pty console shows the jawnjs prompt');
    syswrite($pty, "while (true) {}\r");
    select(undef, undef, undef, 0.4);
    syswrite($pty, "\x03");
    ok($read_until->(qr/script interrupted/, 5), 'Ctrl+C interrupts the running eval');
    $read_until->(qr/jawnjs> /, 5);
    syswrite($pty, "function pending() {\r");
    ok($read_until->(qr/\.\.\. /, 5), 'an incomplete line shows the continuation prompt');
    syswrite($pty, "\x03");
    ok($read_until->(qr/jawnjs> /, 5), 'Ctrl+C clears the pending line and redraws the prompt');
    syswrite($pty, "1 + 2\r");
    ok($read_until->(qr/3\r?\n/, 5), 'the console keeps evaluating after Ctrl+C');
    syswrite($pty, 'partial');
    select(undef, undef, undef, 0.2);
    syswrite($pty, "\x04");
    my $exited = 0;
    for (1 .. 60) {
        my $waited = waitpid($pid, POSIX::WNOHANG());
        if ($waited == $pid) { $exited = 1; last; }
        select(undef, undef, undef, 0.1);
    }
    ok($exited, 'Ctrl+D closes the session even after partial text');
    if (!$exited) { kill 'KILL', $pid; waitpid($pid, 0); }
}

done_testing();
