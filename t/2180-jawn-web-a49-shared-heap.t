# tests-for: engine/crates/jawnjs/src/threads.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/runtime_suspend.rs engine/crates/jawnjs/src/lib.rs engine/crates/jawnjs/tests/a49_threads.rs engine/crates/jawn-web-net/src/spawn.rs engine/crates/jawn-web-host/src/jawnjs_backend.rs engine/crates/jawn-web-core/src/runtime.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-core/src/lib.rs engine/crates/jawn-web-net/src/policy.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-host/src/route_bridge.rs engine/crates/jawn-web-core/src/watchdog.rs engine/crates/jawn-web-core/src/containment.rs engine/crates/jawn-web/tests/a49_threads.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2180-jawn-web-a49-shared-heap.t
# covers:    A4.9.0-A4.9.4 shared-heap multithreaded jawnjs: the thread-safe
#            shared value model, SharedRuntime/ThreadContext, jawnos.spawn and
#            concurrent callbacks, the host/thread boundary (main-thread-only
#            DOM/route refusals and posted jobs), GC safepoints, per-thread
#            budgets/watchdog interrupts, panic containment, idle parking and
#            deterministic teardown.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my @files = map { "$root/$_" } (
    'engine/crates/jawnjs/src/threads.rs',
    'engine/crates/jawnjs/src/runtime.rs',
    'engine/crates/jawnjs/src/lib.rs',
    'engine/crates/jawnjs/tests/a49_threads.rs',
    'engine/crates/jawn-web-net/src/spawn.rs',
    'engine/crates/jawn-web-host/src/jawnjs_backend.rs',
    'engine/crates/jawn-web-core/src/runtime.rs',
    'engine/crates/jawn-web-host/src/lib.rs',
    'engine/crates/jawn-web-net/src/policy.rs',
    'engine/crates/jawn-web-host/src/dom_bindings.rs',
    'engine/crates/jawn-web-host/src/route_bridge.rs',
    'engine/crates/jawn-web/tests/a49_threads.rs',
);
for my $path (@files) {
    ok(-f $path, 'exists: ' . ($path =~ s/^\Q$root\E\///r));
}

my $runtime = read_file("$root/engine/crates/jawnjs/src/runtime.rs");
like($runtime, qr/pub use threads::\{EnvId/, 'runtime re-exports EnvId');
unlike($runtime, qr/Vec<RefCell<ObjectData>>/, 'heap cells are no longer RefCell');
unlike($runtime, qr/Rc<RefCell<Env>>/, 'environments are no longer Rc<RefCell>');
like($runtime, qr/Mutex<ObjectData>/, 'heap objects use per-object Mutex');
like($runtime, qr/Arc<Mutex<Env>>/, 'environments are Arc<Mutex<Env>>');
like($runtime, qr/dyn Fn\(&mut Runtime, &\[Value\], Value, bool\) -> Result<Value, Signal> \+ Send \+ Sync/,
    'NativeFn is Send + Sync');
like($runtime, qr/interrupt: Option<Arc<AtomicBool>>/, 'runtime carries a cooperative interrupt');
like($runtime, qr/gc_requested: Option<Arc<AtomicBool>>/, 'runtime observes a GC safepoint request');
like($runtime, qr/"threads",/, 'the jawnjs feature list reports threads');

my $threads = read_file("$root/engine/crates/jawnjs/src/threads.rs");
like($threads, qr/pub struct EnvId/, 'threads.rs defines EnvId');
for my $needle (
    'pub struct SharedRuntime',
    'pub struct ThreadContext',
    'pub struct ThreadHandle',
    'pub enum ThreadPolicy',
    'pub fn spawn_function',
    'jawnos.spawn expects a function',
    'thread cap reached',
    'not admitted for this page',
    'pub fn try_pump',
    'pub fn request_gc',
    'pub fn set_threads_allowed',
    'pub fn panic_reports',
    'pub fn idle_threads',
    'pub fn shutdown',
    'thread terminated',
    'catch_unwind',
    'Condvar',
    'fn install_worker_api',
    'Worker expects a function',
    'worker is terminated',
) {
    like($threads, qr/\Q$needle\E/, "threads.rs provides $needle");
}
like($threads, qr/fn install_thread_api/, 'jawnos.spawn is installed on the shared runtime');
like($threads, qr/fn run_worker/, 'worker loop runs over the shared heap');

my $lib = read_file("$root/engine/crates/jawnjs/src/lib.rs");
like($lib, qr/SharedRuntime/, 'jawnjs exports SharedRuntime');
like($lib, qr/ThreadContext/, 'jawnjs exports ThreadContext');
like($lib, qr/EnvId/, 'jawnjs exports EnvId');

my $jawnjs_tests = read_file("$root/engine/crates/jawnjs/tests/a49_threads.rs");
for my $test (
    'shared_value_model_is_send_and_sync',
    'two_threads_share_globals_objects_and_closures',
    'jawnos_spawn_runs_callback_off_turn_and_settles_promise',
    'jawnos_thread_post_runs_another_callback_on_the_same_thread',
    'thread_cap_refuses_a_spawn_cleanly',
    'slow_host_work_does_not_block_the_page_turn_pump',
    'terminating_a_runaway_thread_does_not_deadlock_the_gate',
    'a_panicking_thread_is_contained_and_reported',
    'gc_request_is_a_safepoint_and_idle_threads_park_and_join',
    'per_thread_budgets_and_thread_admission_are_isolated',
    'worker_shim_runs_messages_off_turn_and_terminates',
    'two_spawned_callbacks_run_at_once_on_the_shared_heap',
) {
    like($jawnjs_tests, qr/fn \Q$test\E/, "jawnjs test $test exists");
}

my $spawn = read_file("$root/engine/crates/jawn-web-net/src/spawn.rs");
for my $needle (
    'pub enum HostThreadPolicy',
    'MainThreadOnly',
    'ThreadSafe',
    'pub struct ThreadBoundary',
    'pub struct PostedHostCall',
    'pub fn define_host',
    'pub fn post_host_call',
    'pub fn take_posted',
    'main-thread-only',
    'SecurityError',
    'pub fn admit_for_policy',
    'pub fn spawn_contained_worker',
    'CrashLog',
) {
    like($spawn, qr/\Q$needle\E/, "spawn.rs provides $needle");
}

like(read_file("$root/engine/crates/jawn-web-host/src/dom_bindings.rs"),
    qr/DOM host function is main-thread-only/,
    'DomSlot refuses off-thread access');
like(read_file("$root/engine/crates/jawn-web-host/src/route_bridge.rs"),
    qr/jawnos_route is main-thread-only/,
    'the route bridge is main-thread-only');
like(read_file("$root/engine/crates/jawn-web-net/src/policy.rs"),
    qr/pub fn allows_threads_for/,
    'PagePolicy admits threads only for a first-party page on its own origin');
my $web_lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
like($web_lib, qr/jawn_web_net::\{[^}]*\bspawn\b/, 'jawn-web exposes the spawn boundary module from jawn-web-net');
like($web_lib, qr/set_thread_admission\(policy\.allows_threads_for\(url\)\)/,
    'run_page forwards the origin-bound first-party admission to the runtime');
like(read_file("$root/engine/crates/jawn-web-host/src/backend.rs"),
    qr/\\"capabilities\\":\[\\"threads\\"\]/,
    'the capability record reports threads on a jawnjs build');
like(read_file("$root/engine/crates/jawnjs/src/threads.rs"),
    qr/fn sync_thread_api[\s\S]*?rt\.set_prop\(ns, "spawn", Value::Undefined\)/,
    'untrusted pages have jawnos.spawn withdrawn');
my $backend = read_file("$root/engine/crates/jawn-web-host/src/jawnjs_backend.rs");
like($backend, qr/SharedRuntime as JawnJs/, 'the jawn-web backend runs on SharedRuntime');
like($backend, qr/fn set_thread_admission/, 'the backend forwards admission');

my $web_tests = read_file("$root/engine/crates/jawn-web/tests/a49_threads.rs");
for my $test (
    'jawnjs_reports_the_threads_capability',
    'first_party_page_admits_jawnos_spawn_and_settles_its_promise',
    'untrusted_page_has_no_spawn_or_threads',
    'off_origin_first_party_page_has_no_spawn_or_threads',
    'a_runtime_without_admission_refuses_spawn',
    'first_party_page_exposes_the_worker_shim',
    'a49_exit_first_party_page_runs_two_callbacks_at_once_and_passes_a_closure',
    'watchdog_budget_stops_a_runaway_worker_thread',
) {
    like($web_tests, qr/fn \Q$test\E/, "jawn-web test $test exists");
}

my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
like($engine_doc, qr/Landed 2026-12-25 — A4\.9\.0–A4\.9\.4 shared-heap `jawnjs` \(jobs 00000264–00000268\)/,
    'the roadmap records the landed A4.9.0-A4.9.4 slices');
like($engine_doc, qr/ThreadBoundary/, 'the doc names the host thread boundary');
like($engine_doc, qr/spawn_contained_worker/, 'the doc names the contained worker helper');
like($engine_doc, qr/gc_request_is_a_safepoint_and_idle_threads_park_and_join/,
    'the doc names the GC safepoint test');
my $compat = read_file("$root/docs/engine-a-compatibility.md");
like($compat, qr/A4\.9\.0–A4\.9\.4 landed 2026-12-25/,
    'the compatibility matrix records the landed shared-heap slices');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}
SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $manifest = "$root/engine/Cargo.toml";
    my $js = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs --test a49_threads 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs --test a49_threads passes') or diag($js);
    my $web = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --features jawnjs --test a49_threads 2>&1`;
    is($? >> 8, 0, 'cargo test --features jawnjs -p jawn-web --test a49_threads passes') or diag($web);
}

done_testing();
