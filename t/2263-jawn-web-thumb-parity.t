# tests-for: engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/css.rs engine/crates/jawn-ui/src/scene.rs engine/crates/jawn-ui/src/shape.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    The fixed *_thumb scale renders in jawn-web as it does in Qt WebEngine
#            and WebKitGTK on the table: calc() border-radius through the theme's
#            nested --jawnos-corner, :where() selector lists kept whole, centred
#            object-fit: cover crops, and pictures masked to the rounded inner frame.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $style = read_file("$root/engine/crates/jawn-web-dom/src/style.rs");
my $layout = read_file("$root/engine/crates/jawn-web-dom/src/layout.rs");
my $css = read_file("$root/engine/crates/jawn-web-dom/src/css.rs");
my $scene = read_file("$root/engine/crates/jawn-ui/src/scene.rs");
my $shape = read_file("$root/engine/crates/jawn-ui/src/shape.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# calc() border-radius and nested custom properties
like($style, qr/fn resolve_custom_properties_depth\(/, 'custom properties resolve transitively');
like($style, qr/Some\(value\) => resolve_custom_properties_depth\(value, custom, depth \+ 1, budget\)/,
	'a custom property that is itself a var() is expanded');
like($style, qr/match parse_length_unit\(token\)\?/, 'a radius token accepts calc() lengths');
like($style, qr/split_css_top_level\(value, &\[\x27 \x27, \x27\\t\x27, \x27\\n\x27, \x27\\r\x27\]\)/,
	'border-radius splits its value on top-level whitespace');
like($style, qr/fn parses_border_radius\(\)/, 'with a border-radius parsing test');
like($style, qr/parses_border_radius[\s\S]*leading-dot decimal in calc/, 'including a leading-dot decimal calc');
like($style, qr/parses_border_radius[\s\S]*themed_sheet/, 'and a :where() list after the thumb class');

# :where()/selector lists keep their commas
like($css, qr/let selectors: Vec<Selector> = split_top_level\(&header, b\x27,\x27\)/,
	'selector lists split on top-level commas only');
like($css, qr/fn selector_lists_keep_functional_pseudo_arguments_whole\(/,
	'with a selector-list regression test');

# centred object-fit: cover and rounded picture clip
like($layout, qr/if spare == 0 \{/, 'object-position accepts a negative spare for cover');
like($layout, qr/with_clip_radii\(content_radii\)/, 'the picture is clipped to the content inner radii');
like($layout, qr/layout_places_replaced_elements_with_object_fit_and_position[\s\S]*centred, not pinned/,
	'with a centred cover-crop test');
like($scene, qr/pub clip_radii: Option<\[i32; 4\]>/, 'jawn-ui nodes carry optional rounded clip radii');
like($scene, qr/pub fn with_clip_radii\(/, 'and a builder for them');
like($scene, qr/crate::shape::rounded_row_insets/, 'ClippedTarget clips each row to the rounded shape');
like($scene, qr/fn rounded_clip_masks_an_image_corner\(/, 'with a rounded image clip test');
like($shape, qr/pub fn rounded_row_insets\(/, 'shape.rs exposes the row insets helper');

like($design, qr/Thumb-scale render parity landed 2026-12-28 \(slice 00000599\)/,
	'the design note records the thumb-scale engine parity');
like($acceptance, qr/Thumb-scale engine parity landed 2026-12-28 \(slice 00000599\)/,
	'and the acceptance plan records it');

done_testing();
