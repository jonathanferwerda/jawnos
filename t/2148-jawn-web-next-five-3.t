# tests-for: engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/layout_api.rs engine/crates/jawn-web-leaf/src/indexeddb.rs engine/crates/jawn-web-dom/src/events.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web slices 3: CSS em/rem length units and
#            min()/max()/clamp() functions, IndexedDB getKey/cursor.update/
#            IDBKeyRange validation, the drag-and-drop JS shim with DragHub,
#            and named grid areas (grid-template-areas/grid-area). Crate tests
#            (run by t/2105) cover behavior; this pins modules, shims, tests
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
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: CSS em/rem length units.
like(read_file("$domdir/src/style.rs"), qr/pub struct LinearLength\b/,
	'linear lengths model px/percent/em/rem');
like(read_file("$domdir/src/style.rs"), qr/Em\(i32\)/,
	'em units are modelled');
like(read_file("$domdir/src/style.rs"), qr/Rem\(i32\)/,
	'rem units are modelled');
like(read_file("$domdir/src/style.rs"), qr/root_font_scale/,
	'rem resolves against the root font scale');
like(read_file("$domdir/src/style.rs"),
	qr/fn parses_em_rem_and_min_max_clamp_lengths\b/,
	'covered by the em/rem/function parse test');
like(read_file("$domdir/src/layout.rs"),
	qr/fn em_rem_and_min_max_clamp_resolve_in_layout\b/,
	'and the layout resolution test');
like($design, qr/CSS `em`\/`rem` length units landed 2026-12-24/,
	'the design note records em/rem');
like($acceptance, qr/CSS `em`\/`rem` length units landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: CSS min()/max()/clamp() length functions.
like(read_file("$domdir/src/style.rs"), qr/fn parse_length_function\b/,
	'the min/max/clamp parser is present');
like(read_file("$domdir/src/style.rs"), qr/Length::Clamp\(/,
	'with clamp variants');
like(read_file("$domdir/src/layout.rs"), qr/Length::Clamp\(low, value, high\)/,
	'layout resolves clamp against the containing block');
like(read_file("$domdir/src/layout_api.rs"), qr/fn linear_text\b/,
	'and getComputedStyle reports function lengths');
like($design, qr/CSS `min\(\)`, `max\(\)` and `clamp\(\)` length functions landed\s+2026-12-24/,
	'the design note records the functions');
like($acceptance, qr/CSS `min\(\)`, `max\(\)` and `clamp\(\)` length functions landed\s+2026-12-24/,
	'and the acceptance plan records them');

# Slice 3: IndexedDB getKey, cursor.update and IDBKeyRange validation.
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn get_key\b/,
	'getKey is modelled');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn index_get_key\b/,
	'for indexes');
like(read_file("$leaf/src/indexeddb.rs"), qr/__jawn_idb_get_key/,
	'with host functions');
like(read_file("$leaf/src/indexeddb.rs"), qr/__jawn_idb_index_get_key/,
	'for index getKey');
like(read_file("$leaf/src/indexeddb.rs"), qr/function makeKeyRange\b/,
	'IDBKeyRange validates bounds');
like(read_file("$leaf/src/indexeddb.rs"), qr/includes: function/,
	'and exposes includes');
like(read_file("$leaf/src/indexeddb.rs"), qr/update: source\.update/,
	'cursors expose update');
like(read_file("$leaf/src/indexeddb.rs"),
	qr/fn indexeddb_get_key_cursor_update_and_range_includes\b/,
	'covered by the getKey/update/range test');
like($design, qr/IndexedDB `getKey`, `cursor\.update` and `IDBKeyRange` validation\s+landed 2026-12-24/,
	'the design note records the IndexedDB additions');
like($acceptance, qr/IndexedDB `getKey`, `cursor\.update` and `IDBKeyRange` validation\s+landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 4: drag-and-drop JS shim and DragHub.
like(read_file("$domdir/src/events.rs"), qr/pub struct DragHub\b/,
	'the DragHub bridge is present');
like(read_file("$domdir/src/events.rs"), qr/pub const DRAG_DROP_SHIM_JS\b/,
	'with a JS shim');
like(read_file("$domdir/src/events.rs"), qr/__jawn_drag_set_data/,
	'and drag host functions');
like(read_file("$domdir/src/events.rs"), qr/globalThis\.DragEvent/,
	'the shim installs DragEvent');
like(read_file("$domdir/src/events.rs"), qr/globalThis\.jawnosDrag/,
	'and the jawnosDrag helper');
like(read_file("$domdir/src/events.rs"),
	qr/fn drag_hub_host_functions_and_shim_cross_the_runtime_seam\b/,
	'covered by the DragHub host test');
like($design, qr/drag-and-drop JS shim and `DragHub` landed 2026-12-24/,
	'the design note records the drag shim');
like($acceptance, qr/drag-and-drop JS shim and `DragHub` landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: named grid areas.
like(read_file("$domdir/src/style.rs"), qr/pub struct GridAreas\b/,
	'named grid areas are modelled');
like(read_file("$domdir/src/style.rs"), qr/fn parse_grid_areas\b/,
	'with a grid-template-areas parser');
like(read_file("$domdir/src/style.rs"), qr/fn parse_grid_area_name\b/,
	'and grid-area names');
like(read_file("$domdir/src/layout.rs"), qr/areas\.area_bounds\(item\.style\.grid_area\)/,
	'layout places items by their named area');
like(read_file("$domdir/src/style.rs"),
	qr/fn parses_grid_template_areas_and_area_names\b/,
	'covered by the area parse test');
like(read_file("$domdir/src/layout.rs"),
	qr/fn named_grid_areas_place_items_in_their_cells\b/,
	'and the named-area layout test');
like($design, qr/named grid areas landed 2026-12-24/,
	'the design note records named areas');
like($acceptance, qr/named grid areas landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
