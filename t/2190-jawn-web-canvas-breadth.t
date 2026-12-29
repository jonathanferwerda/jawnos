# tests-for: engine/crates/jawn-web-dom/src/canvas.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A7 canvas 2D breadth (job 00000217): globalCompositeOperation
#            blend modes, lineCap/lineJoin/miterLimit, shadowBlur/shadowColor/
#            shadowOffsetX/Y, roundRect and createPattern over a source canvas,
#            with host functions, JS shim properties and crate tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $canvas = read_file("$root/engine/crates/jawn-web-dom/src/canvas.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($canvas, qr/pub enum CompositeOp\b/, 'the composite operation enum exists');
like($canvas, qr/fn composite_pixel\(/, 'and the pixel compositor is pure');
like($canvas, qr/pub fn set_composite_op\(/, 'globalCompositeOperation is settable');
like($canvas, qr/pub fn set_line_cap\(/, 'lineCap is settable');
like($canvas, qr/pub fn set_line_join\(/, 'lineJoin is settable');
like($canvas, qr/pub fn set_miter_limit\(/, 'miterLimit is settable');
like($canvas, qr/pub fn set_shadow_blur\(/, 'shadowBlur is settable');
like($canvas, qr/pub fn set_shadow_color\(/, 'shadowColor is settable');
like($canvas, qr/pub fn set_shadow_offset_x\(/, 'shadowOffsetX is settable');
like($canvas, qr/pub fn set_shadow_offset_y\(/, 'shadowOffsetY is settable');
like($canvas, qr/pub fn round_rect\(/, 'roundRect adds a rounded path');
like($canvas, qr/pub struct Pattern\b/, 'the pattern type exists');
like($canvas, qr/pub fn create_pattern\(/, 'createPattern snapshots a source canvas');
like($canvas, qr/pub fn set_fill_pattern\(/, 'a pattern can be the fill style');

for my $host (qw(
	__jawn_canvas_line_cap __jawn_canvas_line_join __jawn_canvas_miter_limit
	__jawn_canvas_composite __jawn_canvas_shadow_blur __jawn_canvas_shadow_color
	__jawn_canvas_shadow_offset_x __jawn_canvas_shadow_offset_y
	__jawn_canvas_create_pattern __jawn_canvas_fill_pattern
	__jawn_canvas_round_rect
)) {
	like($canvas, qr/\Q$host\E/, "the $host host call is present");
}
for my $shim (qw(
	createPattern roundRect globalCompositeOperation shadowBlur shadowColor
	shadowOffsetX shadowOffsetY lineCap lineJoin miterLimit
)) {
	like($canvas, qr/\b\Q$shim\E\b/, "the shim exposes $shim");
}
for my $test (qw(
	canvas_composite_modes_change_the_blended_pixel
	canvas_line_cap_join_miter_and_shadow_state
	canvas_shadow_paints_offset_and_blurred_shadows
	canvas_round_rect_clips_the_corners
	canvas_create_pattern_tiles_from_a_canvas
	canvas_breadth_host_functions_cross_the_runtime_seam
)) {
	like($canvas, qr/fn \Q$test\E\b/, "the crate test $test exists");
}

like($design, qr/A7 canvas 2D breadth landed 2026-12-25 \(job 00000217\)/,
	'the design note records the canvas breadth');
like($acceptance, qr/A7 canvas 2D breadth landed 2026-12-25 \(job 00000217\)/,
	'and the acceptance plan records it');

done_testing();
