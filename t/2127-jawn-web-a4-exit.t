# tests-for: engine/crates/jawn-web/tests/a47_real_page.rs engine/crates/jawn-web/examples/measure_page.rs scripts/jawn_web_harness.pl scripts/jawn_web_measure.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A4.7/A4.5 exit checks: the compatibility harness with a status
#            per backend (jawnjs/none) and machine plus --run;
#            the real first-party vs untrusted page check on jawnjs (DOM write,
#            trusted route bridge, idle contract, default-deny refusal and
#            contained script failure); the per-machine measurement example and
#            runner.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $real_page = "$root/engine/crates/jawn-web/tests/a47_real_page.rs";
my $example = "$root/engine/crates/jawn-web/examples/measure_page.rs";
my $harness = "$root/scripts/jawn_web_harness.pl";
my $measure = "$root/scripts/jawn_web_measure.pl";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

# --- real-page check ----------------------------------------------------
ok(-f $real_page, 'the A4.7 real-page integration test exists');
my $rp = read_file($real_page);
for my $needle (
    'first_party_page_has_trusted_bindings_and_measures',
    'untrusted_page_default_denies_route_bridge_and_contains_failure',
    'house_policy_and_untrusted_presets_differ_only_by_capability',
    'install_route_bridge_with_policy',
    'host_page_policy(false)',
    'measure_page(&page',
    'next_wakeup_ms',
    'PageTrust::Untrusted',
) {
    like($rp, qr/\Q$needle\E/, "the real-page test covers $needle");
}

# --- per-machine measurement -------------------------------------------
ok(-f $example, 'the measure_page example exists');
my $ex = read_file($example);
like($ex, qr/measure_page\(&page, width, height, frames\)/, 'the example calls measure_page');
like($ex, qr/--runtime.*--frames/s, 'the example takes runtime/frames options');
like($ex, qr/JAWN_WEB_BACKEND/, 'the example records the measured backend');
like($ex, qr/--mode/, 'the example takes a measurement mode');
like($ex, qr/THREADS_PAGE/, 'the example has a threads measurement page');
like($ex, qr/threads_ok/, 'the example records spawned callback results');

ok(-f $measure, 'the measure runner script exists');
my $ms = read_file($measure);
for my $needle ('--peer', '--machine', '--out', 'remote_machine.pl', 'measure_page', '--threads') {
    like($ms, qr/\Q$needle\E/, "the measure runner supports $needle");
}
is(system($^X, '-c', $measure) >> 8, 0, 'the measure runner compiles');

# --- harness per-backend rows ------------------------------------------
ok(-f $harness, 'the compatibility harness exists');
my $hs = read_file($harness);
for my $needle (
    'dom_forms_events',
    'fetch_xhr_websocket',
    'storage_cookies',
    'promises_timers_modules',
    'error_containment',
    'real_page_check',
    'shim_parse',
    'jawnjs_runtime',
    '--machine',
    'a47_real_page',
) {
    like($hs, qr/\Q$needle\E/, "the harness covers $needle");
}
is(system($^X, '-c', $harness) >> 8, 0, 'the harness compiles');

my $list = `$^X "$harness" --list --machine dev-box 2>&1`;
is($? >> 8, 0, 'harness --list exits 0');
like($list, qr/machine: dev-box/, '--list prints the machine label');
like($list, qr/dom_forms_events\s+PASS\s+SHIM-NEEDED/,
    '--list shows the executed jawnjs row PASS and the none fallback SHIM-NEEDED');
like($list, qr/real_page_check/, '--list prints the real-page row');

my $json = `$^X "$harness" --json --machine dev-box 2>&1`;
is($? >> 8, 0, 'harness --json exits 0');
like($json, qr/"harness":"jawn-web-a4"/, '--json prints the machine form');
like($json, qr/"machine":"dev-box"/, '--json carries the machine label');
like($json, qr/"backends":\["jawnjs","none"\]/,
    '--json names the backends');
like($json, qr/"id":"real_page_check".*"jawnjs":/s,
    '--json carries a status per backend');
for my $row (qw(script_lifecycle event_loop dom_forms_events fetch_xhr_websocket
    storage_cookies promises_timers_modules)) {
    like($json, qr/"id":"\Q$row\E".*?"jawnjs":"PASS"/s,
        "--json records the executed jawnjs row $row PASS");
}

# --- docs ---------------------------------------------------------------
like(read_file($engine_doc), qr/A4\.7 harness per-backend rows and A4\.5\/A4\.7 exit checks landed 2026-12-24/,
    'the engine design doc records the exit checks');
like(read_file($compat_doc), qr/A4\.7\/A4\.5 exit checks landed 2026-12-24/,
    'the compatibility doc records the exit checks');

# --- the real-page test actually runs -----------------------------------
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 3 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --features jawnjs --test a47_real_page 2>&1`;
    is($? >> 8, 0, 'cargo test a47_real_page passes') or diag($out);
    like($out, qr/first_party_page_has_trusted_bindings_and_measures \.\.\. ok/,
        'the first-party real-page test ran');
    like($out, qr/untrusted_page_default_denies_route_bridge_and_contains_failure \.\.\. ok/,
        'the untrusted real-page test ran');
}

done_testing();
