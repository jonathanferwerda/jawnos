# tests-for: engine/crates/jawn-web-dom/src/css.rs engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A3 CSS/layout slices in jawn-web: !important in the cascade,
#            outline painting, aspect-ratio derived height, grid justify-items/
#            justify-self with place-* shorthands, and relative font-size units.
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
my $domdir = "$root/engine/crates/jawn-web-dom";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: !important in the cascade.
like(read_file("$domdir/src/css.rs"), qr/pub important: bool/,
	'the declaration model keeps the !important flag');
like(read_file("$domdir/src/css.rs"), qr/important = true/,
	'and the declaration parser sets it');
like(read_file("$domdir/src/style.rs"), qr/filter\(\|\(_, _, d\)\| !d\.important\)/,
	'normal declarations apply before important ones');
like(read_file("$domdir/src/style.rs"), qr/inline_important_beats_author_important/,
	'and inline important beats author important');
like($design, qr/A3 `!important` cascade landed 2026-12-24/,
	'the design note records the important cascade');
like($acceptance, qr/A3 `!important` cascade landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: outline.
like(read_file("$domdir/src/style.rs"), qr/pub outline_style: BorderStyle/,
	'outline properties are modelled in computed style');
like(read_file("$domdir/src/style.rs"), qr/fn parse_outline\(/,
	'with an outline shorthand parser');
like(read_file("$domdir/src/layout.rs"), qr/style\.outline_style != BorderStyle::None/,
	'and layout paints the outline');
like(read_file("$domdir/src/layout.rs"),
	qr/outline_paints_outside_the_border_box_at_its_offset/,
	'with a painted-outline layout test');
like($design, qr/A3 outline landed 2026-12-24/,
	'the design note records outline');
like($acceptance, qr/A3 outline landed 2026-12-24/,
	'and the acceptance plan records outline');

# Slice 3: aspect-ratio.
like(read_file("$domdir/src/style.rs"), qr/pub aspect_ratio: Option<\(i32, i32\)>/,
	'aspect-ratio is modelled in computed style');
like(read_file("$domdir/src/style.rs"), qr/fn parse_aspect_ratio\(/,
	'and parsed as auto, a number or w / h');
like(read_file("$domdir/src/layout.rs"), qr/let aspect_height = match style\.aspect_ratio/,
	'layout derives an auto height from the used width');
like(read_file("$domdir/src/layout.rs"), qr/aspect_ratio_derives_height_from_width/,
	'with a derived-height layout test');
like($design, qr/A3 aspect-ratio landed 2026-12-24/,
	'the design note records aspect-ratio');
like($acceptance, qr/A3 aspect-ratio landed 2026-12-24/,
	'and the acceptance plan records aspect-ratio');

# Slice 4: grid justify-items and justify-self.
like(read_file("$domdir/src/style.rs"), qr/pub enum JustifyItems/,
	'justify-items and justify-self are modelled');
like(read_file("$domdir/src/style.rs"), qr/place-items/,
	'with place-items/place-self shorthands');
like(read_file("$domdir/src/layout.rs"), qr/JustifyItems::Center/,
	'and grid placement applies horizontal alignment');
like(read_file("$domdir/src/layout.rs"),
	qr/grid_justify_items_and_justify_self_align_items_horizontally/,
	'with a grid horizontal alignment test');
like($design, qr/A3 grid justify-items and justify-self landed 2026-12-24/,
	'the design note records grid horizontal alignment');
like($acceptance, qr/A3 grid justify-items and justify-self landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: relative font-size.
like(read_file("$domdir/src/style.rs"), qr/fn parse_font_scale\(/,
	'font-size resolves relative units and keywords');
like(read_file("$domdir/src/style.rs"), qr/font_size_relative_units_keywords_and_inherit/,
	'with a relative font-size test');
like($design, qr/A3 relative font-size landed 2026-12-24/,
	'the design note records relative font-size');
like($acceptance, qr/A3 relative font-size landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
