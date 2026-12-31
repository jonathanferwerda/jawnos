# tests-for: engine/crates/jawn-web-host/src/page_worker.rs engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web/tests/a47_real_page.rs docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    job 00000948 — jawn-web perf P2: paint/raster runs on a raster
#            worker thread and the click-latency + per-thread CPU budget test.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $page = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
my $worker = read_file("$root/engine/crates/jawn-web-host/src/page_worker.rs");
my $real = read_file("$root/engine/crates/jawn-web/tests/a47_real_page.rs");
my $compat = read_file("$root/docs/engine-a-compatibility.md");
my $engine = read_file("$root/docs/compositor-backed-engine.md");

like($page, qr/pub enum PreparedFrame\b/, 'the prepared frame snapshot exists');
like($page, qr/Full\(Scene\),/, 'with a full-repaint variant');
like($page, qr/Damage \{ scene: Scene, damage: Rect \}/, 'and a damage-only variant');
like($page, qr/pub fn prepare_frame\(/, 'the scene cache can prepare a frame for another thread');
like($page, qr/match self\.prepare_frame\(page, width, height\)/,
    'paint_frame reuses prepare_frame');

like($worker, qr/fn spawn_raster_thread\(/, 'the page worker spawns a raster worker thread');
like($worker, qr/PreparedFrame::Full\(scene\) => scene\.paint\(&mut frame\)/, 'which paints full frames');
like($worker, qr/PreparedFrame::Damage \{ scene, damage \} =>/, 'and damage-only frames');
like($worker, qr/raster\.submit\(prepared, width, height\)/, 'the page thread submits prepared scenes');
like($worker, qr/pub fn raster_os_tid\(&self\)/, 'the raster OS thread is observable');
like($worker, qr/pub fn page_os_tid\(&self\)/, 'as is the page OS thread');

like($real, qr/fn raster_worker_moves_paint_off_the_page_thread_and_keeps_click_latency_bounded\(/,
    'the regression gate runs a synthetic load page');
like($real, qr/click_to_paint_ms <= 500/, 'with a bounded click-to-paint budget');
like($real, qr/fn thread_cpu_ticks\(tid: i64\)/, 'and a per-thread CPU probe');
like($real, qr/raster_ticks > 0/, 'asserting the raster thread does the paint work');

like($compat, qr/jawn-web perf P2/, 'the compatibility doc records P2');
like($compat, qr/Perf P1\/P2 re-measure/, 'and the A11.2 job 00000331 row is updated');
like($engine, qr/jawn-web perf P2/, 'the engine design doc records P2');
like($engine, qr/Perf P1\/P2 re-measure/, 'and its A11.2 row is updated');

done_testing();
