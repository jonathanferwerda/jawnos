# tests-for: engine/crates/jawn-web-host/src/page_worker.rs engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web-host/src/dynamic_assets.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-shims/src/timers.rs engine/crates/jawn-web/src/bin/jawn_web.rs engine/crates/jawn-web/tests/a47_real_page.rs docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    job 00000947 — jawn-web perf P1: the live first-party host runs
#            page JS on a PageWorker thread with an input-priority queue and a
#            cooperatively sliced pump (take_due_limited / pump_page_sliced).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $worker = read_file("$root/engine/crates/jawn-web-host/src/page_worker.rs");
my $page = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
my $assets = read_file("$root/engine/crates/jawn-web-host/src/dynamic_assets.rs");
my $lib = read_file("$root/engine/crates/jawn-web-host/src/lib.rs");
my $timers = read_file("$root/engine/crates/jawn-web-shims/src/timers.rs");
my $bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web.rs");
my $real = read_file("$root/engine/crates/jawn-web/tests/a47_real_page.rs");
my $compat = read_file("$root/docs/engine-a-compatibility.md");
my $engine = read_file("$root/docs/compositor-backed-engine.md");

like($worker, qr/pub struct PageWorker\b/, 'the page worker handle exists');
like($worker, qr/pub struct PageWorkerConfig\b/, 'and its configuration');
like($worker, qr/pub fn send_input\(&self, event: InputEvent\)/, 'host input is queued without waiting');
like($worker, qr/pub fn thread_id\(&self\)/, 'the worker thread identity is observable');
like($worker, qr/pub fn eval\(&self, expr: &str, timeout: Duration\)/, 'diagnostics can evaluate on the worker');
like($worker, qr/sync\.input\.drain\(\.\.\)/, 'input is drained with priority over the pump');
like($worker, qr/pump_page_sliced\(/, 'the worker runs one cooperative pump slice per turn');

like($lib, qr/mod page_worker;/, 'the host crate declares the worker module');
like($lib, qr/pub use page_worker::\{[^}]*PAGE_THREAD_STACK_BYTES[^}]*\};/, 'and exports it with its thread stack budget');

like($timers, qr/pub fn take_due_limited\(&self, now_ms: u64, limit: usize\)/,
    'the timer queue fires a bounded number of due timers');
like($timers, qr/pub fn take_animation_frames_limited\(&self, limit: usize\)/,
    'and a bounded number of animation frames');
like($page, qr/pub fn pump_async_at_sliced\(/, 'the page pumps with a callback budget');
like($assets, qr/pub fn pump_page_sliced\(/, 'and the dynamic asset pass is sliced');

like($bin, qr/fn run_page_worker_host\(/, 'the host runs the first-party view through the page worker');
like($bin, qr/JAWN_WEB_INPROCESS/, 'with an in-thread fallback switch');
like($bin, qr/PageWorker::spawn\(config\)/, 'and spawns the worker');

like($real, qr/fn page_worker_runs_js_on_its_own_thread_and_prioritizes_input\(/,
    'the real-page suite pins worker-thread execution and input priority');
like($real, qr/fn sliced_pump_yields_after_one_callback_and_keeps_the_rest_queued\(/,
    'and the sliced pump budget');

like($compat, qr/jawn-web perf P1/, 'the compatibility doc records the P1 slice');
like($engine, qr/jawn-web perf P1/, 'and the engine design doc records it');

done_testing();
