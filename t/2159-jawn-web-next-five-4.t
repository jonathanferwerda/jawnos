# tests-for: engine/crates/jawn-web-dom/src/forms.rs engine/crates/jawn-web-dom/src/selection.rs engine/crates/jawn-web-dom/src/dom.rs engine/crates/jawn-web-dom/src/events.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web A2 slices 4: contenteditable editing, document
#            Selection/Range points and getSelection, MutationObserver +
#            FormData + setRangeText JS bindings, pointer capture, and
#            range/color/progress/meter/textarea painting. Crate tests (run by
#            t/2105) cover behavior; this pins modules, shims, tests and docs.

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
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: contenteditable editing.
like(read_file("$domdir/src/forms.rs"), qr/pub fn contenteditable_host\b/,
	'contenteditable hosts resolve through ancestors');
like(read_file("$domdir/src/forms.rs"), qr/pub fn is_contenteditable\b/,
	'and report inherited editability');
like(read_file("$domdir/src/forms.rs"), qr/pub fn insert_line_break\b/,
	'Enter inserts a line break on a content host');
like(read_file("$domdir/src/forms.rs"),
	qr/fn contenteditable_accepts_edits_ime_and_keyboard_input\b/,
	'covered by the contenteditable edit test');
like($design, qr/A2 contenteditable editing landed 2026-12-24/,
	'the design note records contenteditable');
like($acceptance, qr/A2 contenteditable editing landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: document Selection and Range points.
like(read_file("$domdir/src/selection.rs"), qr/pub struct SelectionPoint\b/,
	'selection points are modelled');
like(read_file("$domdir/src/selection.rs"), qr/pub struct DocumentSelection\b/,
	'with a document selection');
like(read_file("$domdir/src/selection.rs"), qr/pub fn selection_text\b/,
	'and cross-node text extraction');
like(read_file("$domdir/src/selection.rs"), qr/pub fn select_all_document\b/,
	'select-all and selectionchange dispatch');
like(read_file("$host/src/dom_bindings.rs"), qr/globalThis\.getSelection\b/,
	'the shim exposes window.getSelection');
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_selection_state/,
	'with selection host functions');
like(read_file("$domdir/src/selection.rs"),
	qr/fn document_selection_validates_offsets_and_extracts_text\b/,
	'covered by the selection unit test');
like(read_file("$host/src/dom_bindings.rs"),
	qr/fn document_selection_host_functions_roundtrip\b/,
	'and the selection host test');
like($design, qr/A2 document Selection and Range points landed 2026-12-24/,
	'the design note records document selection');
like($acceptance, qr/A2 document Selection and Range points landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: MutationObserver, FormData and editor JS bindings.
like(read_file("$domdir/src/dom.rs"), qr/pub fn take_observer_records\b/,
	'observer records can be drained');
like(read_file("$host/src/dom_bindings.rs"), qr/globalThis\.MutationObserver\b/,
	'the shim exposes MutationObserver');
like(read_file("$host/src/dom_bindings.rs"), qr/globalThis\.FormData\b/,
	'and FormData');
like(read_file("$host/src/dom_bindings.rs"), qr/setRangeText: function/,
	'with element setRangeText');
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_mo_observe/,
	'and observer host functions');
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_dom_form_entries/,
	'and form entry host functions');
like(read_file("$host/src/dom_bindings.rs"),
	qr/fn mutation_observer_form_data_and_editor_bindings_roundtrip\b/,
	'covered by the binding roundtrip test');
like($design, qr/A2 MutationObserver, FormData and editor JS bindings landed 2026-12-24/,
	'the design note records the JS bindings');
like($acceptance, qr/A2 MutationObserver, FormData and editor JS bindings landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 4: pointer capture.
like(read_file("$domdir/src/events.rs"), qr/pub struct PointerCapture\b/,
	'pointer capture is modelled');
like(read_file("$domdir/src/events.rs"), qr/pub fn set_pointer_capture_as\b/,
	'with capture set and release');
like(read_file("$domdir/src/events.rs"), qr/pub fn release_pointer_capture\b/,
	'and explicit release');
like(read_file("$domdir/src/events.rs"), qr/gotpointercapture/,
	'dispatching gotpointercapture');
like(read_file("$domdir/src/events.rs"), qr/lostpointercapture/,
	'and lostpointercapture');
like(read_file("$host/src/dom_bindings.rs"), qr/setPointerCapture: function/,
	'the shim exposes setPointerCapture');
like(read_file("$domdir/src/events.rs"),
	qr/fn pointer_capture_retargets_moves_and_releases\b/,
	'covered by the pointer capture test');
like(read_file("$host/src/dom_bindings.rs"),
	qr/fn pointer_capture_host_functions_roundtrip\b/,
	'and the pointer capture host test');
like($design, qr/A2 pointer capture landed 2026-12-24/,
	'the design note records pointer capture');
like($acceptance, qr/A2 pointer capture landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: form control painting breadth.
like(read_file("$domdir/src/layout.rs"), qr/fn paint_control_extras\b/,
	'value-dependent control painting is present');
like(read_file("$domdir/src/style.rs"), qr/kind == "range"/,
	'range has UA defaults');
like(read_file("$domdir/src/style.rs"), qr/"progress" \| "meter" =>/,
	'progress and meter have UA defaults');
like(read_file("$domdir/src/style.rs"), qr/style\.white_space = WhiteSpace::PreWrap/,
	'textarea keeps pre-wrapped lines');
like(read_file("$domdir/src/layout.rs"),
	qr/fn range_color_progress_meter_and_textarea_paint\b/,
	'covered by the control painting test');
like($design, qr/A2\/A3 form control painting breadth landed 2026-12-24/,
	'the design note records control painting');
like($acceptance, qr/A2\/A3 form control painting breadth landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
