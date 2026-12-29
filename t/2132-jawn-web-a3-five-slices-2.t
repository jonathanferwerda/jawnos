# tests-for: engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/layout_api.rs engine/crates/jawn-ui/src/scene.rs engine/crates/jawn-ui/src/shape.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    three more A3 CSS/layout slices in jawn-web: text-overflow
#            ellipsis, per-corner border-radius (through jawn-ui's per-corner
#            rounded rect), and separate overflow-x/overflow-y clipping and
#            scrollbars. The crate tests (run by t/2105 and t/2101) cover
#            behavior; this pins the modules, exports and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $ui = "$root/engine/crates/jawn-ui";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: text-overflow ellipsis.
like(read_file("$domdir/src/style.rs"), qr/pub enum TextOverflow/,
	'text-overflow is modelled in computed style');
like(read_file("$domdir/src/style.rs"), qr/TextOverflow::Ellipsis/,
	'and parsed from text-overflow: ellipsis');
like(read_file("$domdir/src/layout.rs"), qr/fn truncate_line_with_ellipsis/,
	'layout trims an overflowing line to an ellipsis');
like(read_file("$domdir/src/layout.rs"),
	qr/text_overflow_ellipsis_truncates_the_line_and_clip_keeps_it/,
	'with an ellipsis layout test');
like($design, qr/A3 text-overflow ellipsis landed 2026-12-24/,
	'the design note records text-overflow ellipsis');
like($acceptance, qr/A3 text-overflow ellipsis landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: per-corner border-radius.
like(read_file("$domdir/src/style.rs"), qr/pub border_radius: \[i32; 4\]/,
	'border-radius stores four corner radii');
like(read_file("$domdir/src/style.rs"), qr/border-top-left-radius/,
	'with the four corner longhands');
like(read_file("$ui/src/shape.rs"), qr/pub fn rounded_rect_corners/,
	'jawn-ui shapes a rectangle with per-corner radii');
like(read_file("$ui/src/scene.rs"), qr/pub fn rounded_corners/,
	'and the scene node carries them');
like(read_file("$domdir/src/layout.rs"), qr/Node::rounded_corners/,
	'layout paints border and background with per-corner radii');
like(read_file("$domdir/src/layout.rs"), qr/per_corner_border_radius_rounds_each_corner/,
	'with a per-corner border-radius layout test');
like($design, qr/A3 per-corner border-radius landed 2026-12-24/,
	'the design note records per-corner border-radius');
like($acceptance, qr/A3 per-corner border-radius landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: separate overflow-x/overflow-y.
like(read_file("$domdir/src/style.rs"), qr/pub overflow_x: Overflow/,
	'overflow-x is modelled separately');
like(read_file("$domdir/src/style.rs"), qr/pub overflow_y: Overflow/,
	'and overflow-y as well');
like(read_file("$domdir/src/layout.rs"), qr/fn clip_rect/,
	'layout clips queued children per axis');
like(read_file("$domdir/src/layout.rs"),
	qr/overflow_axes_clip_and_scroll_independently/,
	'with an independent-axis layout test');
like(read_file("$domdir/src/layout_api.rs"), qr/style\.overflow_x == style\.overflow_y/,
	'and getComputedStyle reports the overflow pair');
like($design, qr/A3 separate overflow-x\/overflow-y landed 2026-12-24/,
	'the design note records separate overflow axes');
like($acceptance, qr/A3 separate overflow-x\/overflow-y landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
