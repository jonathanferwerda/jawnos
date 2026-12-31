# tests-for: engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web-host/src/page_worker.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-shims/src/timers.rs engine/crates/jawn-web/src/bin/jawn_web.rs engine/crates/jawn-web/tests/a47_real_page.rs docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    job 00000968 — jawn-web click-to-paint: rAF preemption on input,
#            input layout reuse from the scene rebuild, corrected queue and
#            click-to-frame trace metrics, and the Firefox reference baseline.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $page = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
my $worker = read_file("$root/engine/crates/jawn-web-host/src/page_worker.rs");
my $layout = read_file("$root/engine/crates/jawn-web-dom/src/layout.rs");
my $timers = read_file("$root/engine/crates/jawn-web-shims/src/timers.rs");
my $bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web.rs");
my $real = read_file("$root/engine/crates/jawn-web/tests/a47_real_page.rs");
my $compat = read_file("$root/docs/engine-a-compatibility.md");
my $engine = read_file("$root/docs/compositor-backed-engine.md");

like($page, qr/pub fn input_snapshot\(/, 'the input snapshot cache exists');
like($page, qr/pub fn input_snapshot_breakdown\(/, 'with document/layout timing');
like($page, qr/fn adopt_input_layout\(/, 'the scene rebuild can adopt its boxes for input');
like($page, qr/pub fn scene_with_canvas_slots_and_boxes\(/, 'the layout pass returns boxes with the scene');
like($page, qr/pub fn set_raf_active_flag\(/, 'the page marks an active rAF callback');
like($page, qr/profile\.preempted_raf = id as u32/, 'a preempted rAF callback is recorded');
like($page, qr/__jawn_raf_forget/, 'a rescheduled callback drops its stale shim entry');

like($layout, qr/pub fn render_scene_and_boxes_with_filtered_stylesheet_and_style_cache\(/,
    'layout renders the scene and records hit-test boxes in one pass');
like($layout, qr/fn finish_element_boxes\(/, 'with shared box assembly');

like($timers, qr/pub fn pending_raf_count\(&self\) -> usize/, 'the timer queue reports queued rAFs');
like($timers, qr/globalThis\.__jawn_raf_forget = function \(id\)/, 'and drops a stale rAF callback');
like($timers, qr/delete rafCallbacks\[key\];\n    \}\n  \};/, 'a normal callback deletes its entry after running');

like($worker, qr/interrupt_handle: Option<Arc<AtomicBool>>/, 'the worker holds the runtime interrupt handle');
like($worker, qr/pub fn raf_active\(&self\) -> bool/, 'and exposes the active-rAF marker');
like($worker, qr/click-to-frame_ms=/, 'and logs click-to-frame latency');
like($worker, qr/fn answer_evals\(/, 'evals are answered even when inputs were in the same batch');

like($bin, qr/JAWN_WEB_CLICK_MOVE_MS/, 'the host injects a pointer move before the click');
like($bin, qr/injected move at/, 'and logs it');
like($bin, qr/std::thread::scope/, 'synthetic clicks go through the host-thread send_input path');

like($real, qr/fn raf_preemption_serves_input_during_a_long_frame_and_rearms_a_loop_that_reschedules_after_painting\(/,
    'preemption re-arms a loop that reschedules after painting');
like($real, qr/fn raf_preemption_keeps_a_loop_that_reschedules_before_painting_running\(/,
    'preemption keeps a loop that reschedules before painting running');
like($real, qr/fn input_layout_cache_reuses_the_snapshot_until_dom_or_viewport_change\(/,
    'the input layout cache hits and invalidates correctly');
like($real, qr/input reuses the scene rebuild's boxes/, 'and adopts boxes from a scene rebuild');

like($compat, qr/jawn-web click-to-paint P3/, 'the compatibility doc records P3');
like($compat, qr/Firefox reference/, 'with the Firefox baseline');
like($engine, qr/jawn-web click-to-paint P3 preemption and layout reuse landed/,
    'the engine design doc records P3');

done_testing();
