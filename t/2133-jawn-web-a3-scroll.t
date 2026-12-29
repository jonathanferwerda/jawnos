# tests-for: engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/layout_api.rs engine/crates/jawn-web-dom/src/dom.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-text/src/html.rs engine/crates/jawn-web-host/src/dynamic_assets.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md engine/crates/jawn-web-text/src/lib.rs
# covers:    A3 scroll offsets and overflow: per-element scrollLeft/scrollTop
#            state, scroll shifting and scrollWidth/scrollHeight metrics, the
#            DOM shim scroll accessors, and overflow: clip distinct from hidden
#            plus the two-value overflow shorthand.
#            The crate tests (run by t/2105) cover behavior; this pins the
#            modules, exports and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $jtext = "$root/engine/crates/jawn-web-text";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: scroll offsets and scroll metrics.
like(read_file("$jtext/src/html.rs"), qr/pub scroll_left: i32/,
	'the layout snapshot element carries scroll_left');
like(read_file("$domdir/src/dom.rs"), qr/pub fn scroll_offset\b/,
	'the DOM stores per-element scroll offsets');
like(read_file("$domdir/src/dom.rs"), qr/pub fn set_scroll_offset\b/,
	'and sets them with layout invalidation');
like(read_file("$domdir/src/dom.rs"), qr/element\.scroll_left = scroll_left/,
	'and bakes them into layout snapshots');
like(read_file("$domdir/src/layout.rs"), qr/pub scroll_width: i32/,
	'layout records scrollable content extents');
like(read_file("$domdir/src/layout.rs"), qr/let dx = -scroll_x/,
	'and shifts scrolled children');
like(read_file("$domdir/src/layout_api.rs"), qr/pub fn scroll_metrics_json/,
	'the layout API exposes scrollWidth/scrollHeight');
like(read_file("$domdir/src/layout_api.rs"), qr/pub fn clamped_scroll/,
	'and clamps scroll offsets to the extent');
like(read_file("$host/src/dom_bindings.rs"), qr/get scrollLeft\(\)/,
	'the DOM shim exposes scrollLeft');
like(read_file("$host/src/dom_bindings.rs"), qr/get scrollWidth\(\)/,
	'and scrollWidth/scrollHeight');
like(read_file("$host/src/dom_bindings.rs"), qr/scrollTo: function/,
	'with scrollTo and scrollBy helpers');
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_dom_set_scroll/,
	'backed by the scroll host functions');
like(read_file("$domdir/src/layout.rs"),
	qr/scroll_offset_shifts_clipped_children_and_clamps/,
	'with a scroll offset layout test');
like(read_file("$domdir/src/layout.rs"),
	qr/overflow_clip_clips_without_scrolling_and_hidden_scrolls/,
	'and an overflow clip/hidden layout test');
like($design, qr/A3 scroll offsets and scroll metrics landed 2026-12-24/,
	'the design note records scroll offsets');
like($acceptance, qr/A3 scroll offsets and scroll metrics landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 2: overflow: clip and the two-value shorthand.
like(read_file("$domdir/src/style.rs"), qr/pub enum Overflow[\s\S]*?Clip,/,
	'Overflow distinguishes clip from hidden');
like(read_file("$domdir/src/style.rs"), qr/\[x, y\] =>/,
	'and parses the two-value overflow shorthand');
like(read_file("$domdir/src/layout_api.rs"), qr/Overflow::Clip => "clip"/,
	'getComputedStyle names clip');
like($design, qr/A3 `overflow: clip` and two-value shorthand landed 2026-12-24/,
	'the design note records overflow: clip');
like($acceptance, qr/A3 `overflow: clip` and two-value shorthand landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
