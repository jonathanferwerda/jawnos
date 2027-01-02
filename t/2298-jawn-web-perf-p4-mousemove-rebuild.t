# tests-for: engine/crates/jawn-web-text/src/text.rs engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/css.rs engine/crates/jawn-web/tests/a47_real_page.rs docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    job 00000981 — jawn-web P4: the DOM-change scene rebuild's hot
#            phase is named (preload/doc/layout + style cascade), text
#            measurement takes a single-call fast path, and the scene build
#            snapshots the DOM once.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $page = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
my $layout = read_file("$root/engine/crates/jawn-web-dom/src/layout.rs");
my $css = read_file("$root/engine/crates/jawn-web-dom/src/css.rs");
my $text = read_file("$root/engine/crates/jawn-web-text/src/text.rs");
my $real = read_file("$root/engine/crates/jawn-web/tests/a47_real_page.rs");
my $compat = read_file("$root/docs/engine-a-compatibility.md");
my $engine = read_file("$root/docs/compositor-backed-engine.md");

like($page, qr/pub fn scene_build_breakdown\(&self\) -> \(u64, u64, u64\)/,
    'the scene build reports its phase breakdown');
like($page, qr/fn preload_page_images_for\(&self, document: &Document\) -> usize/,
    'the image preload reuses the scene build DOM snapshot');
like($page, qr/pub fn style_cache_miss_us\(&self\) -> u64/,
    'the computed-style cascade time is observable');
like($layout, qr/pub miss_us: u64/,
    'the style cache records cascade microseconds');
like($text, qr/fn width\(&self, text: &str, scale: i32\) -> i32 \{/,
    'the bitmap engine measures a whole line');
like($text, qr/return jawn_ui::text_size\(text, scale\)\.0;/,
    'with one text_size call instead of one per character');
like($text, qr/let encoded = ch\.encode_utf8\(&mut buffer\);/,
    'and glyph_advance does not allocate a String per character');
like($text, qr/fn ui_engine_width_fast_path_matches_glyph_sum_across_scales_and_specials\(/,
    'the fast path is pinned against the per-glyph sum');

like($real, qr/fn scene_rebuild_breakdown_names_the_hot_phase_after_a_display_toggle\(/,
    'a display toggle rebuild reports its breakdown');
like($real, qr/page\.scene_build_breakdown\(\)/, 'using the page breakdown');
like($real, qr/page\.style_cache_miss_us\(\)/, 'and the cascade time');

like($layout, qr/pub styles: Option<u128>/, 'the cached child carries a compact subtree style digest (job 00001393)');
like($layout, qr/pub fn retain_nodes\(&mut self, keep: impl Fn\(u64\) -> bool\)/, 'the style cache drops only the nodes a class toggle can affect (job 00001410)');
like($layout, qr/fn subtree_style_digest/, 'the reuse guard compares the subtree style digest');
like($layout, qr/struct StyleDigest \{/, 'through a two-lane 128-bit digest');
like($layout, qr/fn sheet_has_pseudo_rules\(/, 'pseudo styles join the guard only when the sheet has pseudo rules');
like($page, qr/fn in_flow_dirty_nodes\(&self, page: &Page\)/, 'the incremental in-flow dirty set is still computed there');
unlike($page, qr/let mut attributes: Vec<usize>/, 'attribute mutations no longer dirty every descendant (job 00001357)');
like($css, qr/fn attribute_selector_names\(/, 'inert attribute writes match the parsed attribute-selector names (job 00001405)');
like($css, qr/fn decode_css_escapes\(/, 'with CSS escapes decoded in attribute selector names');
like($page, qr/style_attr_names: std::collections::HashSet<String>/, 'page.rs keeps the parsed attribute-name set for inert writes');

like($compat, qr/jawn-web P4/, 'the compatibility doc records P4');
like($compat, qr/job 00000981/, 'naming the slice');
like($engine, qr/jawn-web P4/, 'the engine design doc records P4');

done_testing();
