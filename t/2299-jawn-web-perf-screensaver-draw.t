# tests-for: engine/crates/jawn-web-dom/src/canvas.rs docs/engine-a-compatibility.md
# covers:    job 00000967 — the canvas 2D draw path behind the Manager screensaver's
#            ~150 ms frames: draw_canvas clips once and writes the destination pixels
#            directly (no per-pixel fill_rect), and composite_pixel returns an opaque
#            source-over source without blending math.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $canvas = read_file("$root/engine/crates/jawn-web-dom/src/canvas.rs");
my $compat = read_file("$root/docs/engine-a-compatibility.md");

like($canvas, qr/fn composite_pixel_opaque_source_over_copies_without_blending\(/,
    'the opaque source-over fast path is pinned by a unit test');
like($canvas, qr/fn draw_canvas_respects_the_clip_and_leaves_outside_pixels_untouched\(/,
    'the clipped direct draw is pinned by a unit test');
like($canvas, qr/if src\.a == 255 && matches!\(op, CompositeOp::SourceOver\)/,
    'composite_pixel skips the blend math for an opaque source-over source');
like($canvas, qr/let source_pixels = source\.pixels\(\);/, 'draw_canvas reads the source buffer once');
like($canvas, qr/self\.canvas\.pixels\[index\] = out\.r;/, 'and writes the destination pixel directly');
unlike($canvas, qr/self\.canvas\s*\n\s*\.fill_rect\(min_x \+ column, min_y \+ row, 1, 1, color\)/,
    'the per-pixel fill_rect wrapper is gone from draw_canvas');

like($compat, qr/jawn-web canvas 2D draw path/, 'the compatibility doc records the draw-path change');
like($compat, qr/00000967/, 'and names the screensaver draw job');

done_testing();
