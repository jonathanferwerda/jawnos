# tests-for: engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-text/src/text.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2186-jawn-web-a3-css-breadth.t engine/crates/jawn-web-text/src/lib.rs
# covers:    A3 CSS breadth (job 00000303): object-fit/object-position on
#            replaced elements, background-clip, tab-size and hyphens parsing
#            and layout/paint behavior, with the tabs helper in text.rs and
#            the landed notes in both tracker docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $style = read_file("$domdir/src/style.rs");
my $layout = read_file("$domdir/src/layout.rs");
my $text = read_file("$root/engine/crates/jawn-web-text/src/text.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($style, qr/pub enum ObjectFit/, 'object-fit values are modelled');
like($style, qr/pub enum BackgroundClip/, 'background-clip values are modelled');
like($style, qr/pub enum TabSize/, 'tab-size values are modelled');
like($style, qr/pub enum Hyphens/, 'hyphens values are modelled');
like($style, qr/"object-fit" =>/, 'object-fit parses');
like($style, qr/"object-position" =>/, 'object-position parses');
like($style, qr/"background-clip" =>/, 'background-clip parses');
like($style, qr/"tab-size" =>/, 'tab-size parses');
like($style, qr/"hyphens" =>/, 'hyphens parses');

like($text, qr/pub fn expand_tabs/, 'text.rs expands tabs to a tab stop');
like($layout, qr/fn styled_inline_text/, 'layout styles text-transform/hyphens/tabs');
like($layout, qr/fn object_fit_rect/, 'layout positions replaced elements with object-fit');
like($layout, qr/fn parses_object_fit_object_position_background_clip_tab_size_and_hyphens/, 'with a style parsing test');
like($layout, qr/fn layout_places_replaced_elements_with_object_fit_and_position/, 'with an object-fit/position layout test');
like($layout, qr/fn layout_clips_background_to_the_selected_box/, 'with a background-clip layout test');
like($layout, qr/fn layout_expands_tabs_with_tab_size_in_measure_and_paint/, 'with a tab-size layout test');
like($layout, qr/fn layout_hyphens_none_disables_soft_hyphen_breaks/, 'with a hyphens layout test');

like($design, qr/A3 CSS breadth landed 2026-12-25 \(job 00000303\)/, 'the design note records the A3 CSS breadth');
like($acceptance, qr/A3 CSS breadth landed 2026-12-25 \(job 00000303\)/, 'and the acceptance plan records it');

done_testing();
