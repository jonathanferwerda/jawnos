# tests-for: engine/crates/jawn-web/tests/mousemove_hide_budget.rs public/js/screensaver.js engine/crates/jawn-web-host/src/dom_bindings.rs templates/padlock.html.ep docs/engine-a-compatibility.md
# covers:    job 00000981 — the padlock screensaver dismisses by clearing its
#            canvas (pointer-events:none, no background) instead of toggling
#            display:none, and a same-size canvas.width/height reassignment
#            (flushCanvas) no longer writes the DOM attribute, so the first
#            mousemove after idle is a canvas-only scene patch, not a full
#            page relayout.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $saver = read_file("$root/public/js/screensaver.js");
my $bindings = read_file("$root/engine/crates/jawn-web-host/src/dom_bindings.rs");
my $padlock = read_file("$root/templates/padlock.html.ep");
my $budget = read_file("$root/engine/crates/jawn-web/tests/mousemove_hide_budget.rs");
my $compat = read_file("$root/docs/engine-a-compatibility.md");

like($saver, qr/function clearCanvas\(canvas\)/, 'the screensaver clears its canvas');
like($saver, qr/function hide\(\) \{\s+active = false;\s+if \(raf\)/, 'hide() stops the loop first');
like($saver, qr/clearCanvas\(canvas\);/, 'and dismisses by clearing the canvas');
unlike($saver, qr/layer\.style\.display = 'none'/, 'hide() no longer hides the layer (a DOM write relayouts the page)');
like($saver, qr/document\.body\.appendChild\(layer\);\s+layer\.style\.display = 'block';/, 'show() sets display:block only when it first moves the layer to the body');

like($bindings, qr/if \(w !== node\.width\) \{ __jawn_dom_set_attr/, 'a same-size canvas width reassignment skips the attribute write');
like($bindings, qr/if \(h !== node\.height\) \{ __jawn_dom_set_attr/, 'and the height setter too');

like($padlock, qr/\.padlock_screensaver:not\(\.padlock_screensaver_preview\)/, 'the shown layer never catches pointer input');
like($padlock, qr/pointer-events: none;/, 'with pointer-events:none');
like($padlock, qr/background-color: transparent;/, 'and its renderers paint the backdrop');

like($budget, qr/fn screensaver_hide_does_not_relayout_the_page\(\)/, 'the regression test pins the screensaver-hide budget');
like($budget, qr/fn toggling_body_class_for_a_small_in_flow_menu_reuses_clean_children\(\)/, 'job 00001357: a visible in-flow menu open behind an ancestor class toggle reuses clean children');
like($budget, qr/fn ancestor_class_change_restyles_descendants_and_matches_a_full_rebuild\(\)/, 'job 00001357: a descendant restyle through an ancestor class matches a full rebuild');
like($budget, qr/fn text_only_change_keeps_the_computed_style_cache_and_reuses_clean_children\(\)/, 'job 00001393: a pure text change adds no CSS cascade misses');
like($budget, qr/fn inert_data_attribute_write_keeps_the_style_cache_until_a_style_write\(\)/, 'job 00001393: inert data-* writes keep the style cache; class writes clear it');
like($budget, qr/fn class_toggle_starting_a_transition_repaints_midway_and_matches_a_full_rebuild\(\)/, 'job 00001393: a class-triggered transition repaints through the tick');
like($budget, qr/fn escaped_attribute_selector_write_is_not_inert_and_restyles\(\)/, 'job 00001405: a write named by a CSS-escaped attribute selector is not inert and restyles');
like($budget, qr/fn class_write_the_sheet_never_names_keeps_the_style_cache\(\)/, 'job 00001410: a class token the sheet never names keeps the style cache');
like($budget, qr/fn class_toggle_on_a_row_scopes_style_invalidation_to_its_subtree_and_following_siblings\(\)/, 'job 00001410: a class toggle on a row keeps the rows before it cached');
like($budget, qr/cache\.rebuild_count\(\)/, 'checking the scene cache did not relayout');
like($budget, qr/page\.dom\.revision\(\)/, 'and the hide did not mutate the DOM');

like($compat, qr/jawn-web screensaver hide/, 'the compatibility doc records the screensaver hide fix');

done_testing();
