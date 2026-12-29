# tests-for: engine/crates/jawn-web-dom/src/css.rs engine/crates/jawn-web-dom/src/dom.rs engine/crates/jawn-web-a11y/src/accessibility.rs engine/crates/jawn-web-leaf/src/indexeddb.rs engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/layout_api.rs engine/crates/jawn-web-dom/src/events.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web slices: CSS :has(+ …)/:has(~ …) sibling relative
#            selectors, the AT-SPI host walker over accessibility handles,
#            IndexedDB store key ranges and cursors, CSS calc() lengths, and
#            drag-and-drop DataTransfer with a drag session. Crate tests (run by
#            t/2105) cover behavior; this pins the modules, shim names, tests
#            and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $leaf = "$root/engine/crates/jawn-web-leaf";
my $a11ydir = "$root/engine/crates/jawn-web-a11y";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: CSS :has(+ x) / :has(~ x) sibling relative selectors.
like(read_file("$domdir/src/css.rs"), qr/pub enum HasCombinator\b/,
	'the :has() combinator is modelled');
like(read_file("$domdir/src/css.rs"), qr/NextSibling/,
	'with next-sibling support');
like(read_file("$domdir/src/css.rs"), qr/SubsequentSibling/,
	'and subsequent-sibling support');
like(read_file("$domdir/src/css.rs"), qr/fn has_sibling_matching\b/,
	'against the parsed tree');
like(read_file("$domdir/src/dom.rs"), qr/fn has_sibling_matching\b/,
	'and the live DOM');
like(read_file("$domdir/src/css.rs"),
	qr/fn has_relative_sibling_selectors_match_next_and_following_siblings\b/,
	'covered by the sibling selector test');
like($design, qr/CSS `:has\(\+ …\)` and `:has\(~ …\)` sibling relative selectors landed/,
	'the design note records sibling :has()');
like($acceptance, qr/CSS `:has\(\+ …\)` and `:has\(~ …\)` sibling relative selectors landed/,
	'and the acceptance plan records it');

# Slice 2: AT-SPI host walker.
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub struct AtspiWalker\b/,
	'the AT-SPI host walker is present');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub struct AtspiEntry\b/,
	'with handle-indexed entries');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub fn atspi_walker\b/,
	'built from the accessibility tree');
like(read_file("$a11ydir/src/accessibility.rs"), qr/fn focus\(&self, dom: &mut Dom/,
	'and focus/activate actions');
like(read_file("$a11ydir/src/accessibility.rs"),
	qr/fn atspi_walker_resolves_handles_parents_children_and_actions\b/,
	'covered by the walker test');
like($design, qr/AT-SPI host walker landed 2026-12-24/,
	'the design note records the walker');
like($acceptance, qr/AT-SPI host walker landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: IndexedDB store key ranges and cursors.
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn entries_in_range\b/,
	'store range queries are present');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn keys_in_range\b/,
	'for keys');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn count_range\b/,
	'and counts');
like(read_file("$leaf/src/indexeddb.rs"), qr/TransactionStore\.prototype\.openCursor\b/,
	'the shim exposes openCursor');
like(read_file("$leaf/src/indexeddb.rs"), qr/IndexRef\.prototype\.openKeyCursor\b/,
	'and index openKeyCursor');
like(read_file("$leaf/src/indexeddb.rs"), qr/function buildCursorRequest\b/,
	'through a cursor request');
like(read_file("$leaf/src/indexeddb.rs"),
	qr/fn indexeddb_ranges_and_cursor_shim_surface\b/,
	'covered by the range/cursor test');
like($design, qr/IndexedDB store key ranges and cursors landed 2026-12-24/,
	'the design note records the cursors');
like($acceptance, qr/IndexedDB store key ranges and cursors landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: CSS calc() lengths.
like(read_file("$domdir/src/style.rs"), qr/Calc \{ px: i32, percent: i32 \}/,
	'the calc length variant is modelled');
like(read_file("$domdir/src/style.rs"), qr/fn parse_calc_length\b/,
	'with a calc() parser');
like(read_file("$domdir/src/style.rs"), qr/fn split_length_tokens\b/,
	'and shorthand token splitting that keeps calc groups');
like(read_file("$domdir/src/layout.rs"), qr/Length::Calc \{ px, percent \}/,
	'layout resolves calc against the containing block');
like(read_file("$domdir/src/layout_api.rs"), qr/Length::Calc \{ px, percent \}/,
	'and getComputedStyle reports it');
like(read_file("$domdir/src/style.rs"),
	qr/fn parses_calc_lengths_widths_and_margins\b/,
	'covered by the calc parse test');
like(read_file("$domdir/src/layout.rs"),
	qr/fn calc_width_and_margin_resolve_against_the_containing_block\b/,
	'and the calc layout test');
like(read_file("$domdir/src/layout_api.rs"),
	qr/fn computed_style_reports_calc_widths\b/,
	'and the computed-style calc test');
like($design, qr/CSS `calc\(\)` lengths landed 2026-12-24/,
	'the design note records calc()');
like($acceptance, qr/CSS `calc\(\)` lengths landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: drag-and-drop DataTransfer and drag session.
like(read_file("$domdir/src/events.rs"), qr/pub struct DataTransfer\b/,
	'DataTransfer is modelled');
like(read_file("$domdir/src/events.rs"), qr/pub fn set_data\b/,
	'with setData/getData/clearData');
like(read_file("$domdir/src/events.rs"), qr/pub struct DragSession\b/,
	'the drag session is present');
like(read_file("$domdir/src/events.rs"), qr/pub fn with_data_transfer\b/,
	'events carry the data transfer');
like(read_file("$domdir/src/events.rs"),
	qr/fn drag_session_transfers_data_and_respects_acceptance\b/,
	'covered by the drag session test');
like($design, qr/drag-and-drop `DataTransfer` and drag session landed 2026-12-24/,
	'the design note records drag-and-drop');
like($acceptance, qr/drag-and-drop `DataTransfer` and drag session landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
