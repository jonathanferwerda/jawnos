# tests-for: engine/crates/jawn-web-dom/src/selection.rs engine/crates/jawn-web-dom/src/dom.rs engine/crates/jawn-web-dom/src/forms.rs engine/crates/jawn-web-dom/src/events.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web A2 slices 5: the DOM Range and Selection range API,
#            contenteditable designMode/execCommand, form-control reflection
#            with labels and stepUp/stepDown, node identity/comparison/
#            normalize and mouse-button events with Event metadata. Crate
#            tests (run by t/2105) cover behavior; this pins modules, shims,
#            tests and docs.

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
my $bindings = read_file("$host/src/dom_bindings.rs");

# Slice 1: DOM Range and Selection range API.
like(read_file("$domdir/src/selection.rs"), qr/pub fn range_text\b/,
	'range text extraction is present');
like(read_file("$domdir/src/selection.rs"), qr/pub fn range_collapsed\b/,
	'and range collapse checks');
like($bindings, qr/document\.createRange = function/,
	'the shim exposes document.createRange');
like($bindings, qr/function Range\(\)/,
	'with a Range object');
like($bindings, qr/getRangeAt: function/,
	'and selection getRangeAt/addRange');
like($bindings, qr/__jawn_range_text/,
	'backed by range host functions');
like(read_file("$domdir/src/selection.rs"),
	qr/fn range_text_orders_points_and_rejects_bad_offsets\b/,
	'covered by the range unit test');
like($design, qr/A2 DOM Range and Selection range API landed 2026-12-24/,
	'the design note records the Range API');
like($acceptance, qr/A2 DOM Range and Selection range API landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: contenteditable designMode and execCommand.
like(read_file("$domdir/src/dom.rs"), qr/pub fn set_design_mode\b/,
	'design mode is modelled');
like(read_file("$domdir/src/forms.rs"), qr/pub fn exec_command\b/,
	'and execCommand applies editing commands');
like($bindings, qr/designMode/,
	'the shim exposes document.designMode');
like($bindings, qr/document\.execCommand = function/,
	'and document.execCommand');
like(read_file("$domdir/src/forms.rs"),
	qr/fn design_mode_and_exec_command_edit_the_document\b/,
	'covered by the design mode test');
like($design, qr/A2 contenteditable designMode and execCommand landed 2026-12-24/,
	'the design note records designMode/execCommand');
like($acceptance, qr/A2 contenteditable designMode and execCommand landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: form-control reflection, labels and stepUp/stepDown.
like(read_file("$domdir/src/forms.rs"), qr/pub fn labels\b/,
	'control labels are resolved');
like(read_file("$domdir/src/forms.rs"), qr/pub fn default_value\b/,
	'default values are exposed');
like(read_file("$domdir/src/forms.rs"), qr/pub fn default_checked\b/,
	'default checked state is exposed');
like(read_file("$domdir/src/forms.rs"), qr/pub fn step_up\b/,
	'numeric stepping is present');
like(read_file("$domdir/src/forms.rs"), qr/pub fn step_down\b/,
	'for both directions');
like($bindings, qr/get defaultValue\(\)/,
	'the shim reflects defaultValue');
like($bindings, qr/get defaultChecked\(\)/,
	'and defaultChecked');
like($bindings, qr/get labels\(\)/,
	'and labels');
like($bindings, qr/stepUp: function/,
	'and stepUp/stepDown');
like(read_file("$domdir/src/forms.rs"),
	qr/fn form_control_reflection_labels_and_step_up\b/,
	'covered by the control reflection test');
like($design, qr/A2 form-control reflection, labels and stepUp\/stepDown landed/,
	'the design note records form reflection');
like($acceptance, qr/A2 form-control reflection, labels and stepUp\/stepDown landed/,
	'and the acceptance plan records it');

# Slice 4: node identity, comparison and normalize.
like(read_file("$domdir/src/dom.rs"), qr/pub fn node_value\b/,
	'nodeValue is modelled');
like(read_file("$domdir/src/dom.rs"), qr/pub fn is_equal_node\b/,
	'structural equality is present');
like(read_file("$domdir/src/dom.rs"), qr/pub fn compare_document_position\b/,
	'and document position comparison');
like(read_file("$domdir/src/dom.rs"), qr/pub fn normalize\b/,
	'and text normalization');
like($bindings, qr/isEqualNode: function/,
	'the shim exposes isEqualNode');
like($bindings, qr/compareDocumentPosition: function/,
	'and compareDocumentPosition');
like($bindings, qr/DOCUMENT_POSITION_CONTAINED_BY: 16/,
	'with the DOM position constants');
like(read_file("$domdir/src/dom.rs"),
	qr/fn node_identity_comparison_and_normalize_follow_dom_semantics\b/,
	'covered by the node identity test');
like($design, qr/A2 node identity and comparison landed 2026-12-24/,
	'the design note records node identity');
like($acceptance, qr/A2 node identity and comparison landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: mouse-button events and Event metadata.
like(read_file("$domdir/src/events.rs"), qr/pub time_stamp: f64/,
	'Event carries timeStamp');
like(read_file("$domdir/src/events.rs"), qr/pub is_trusted: bool/,
	'and isTrusted');
like(read_file("$domdir/src/events.rs"), qr/with_time_stamp\b/,
	'with builders');
like(read_file("$domdir/src/forms.rs"), qr/Event::new\("contextmenu"\)/,
	'right clicks dispatch contextmenu');
like(read_file("$domdir/src/forms.rs"), qr/Event::new\("auxclick"\)/,
	'and middle clicks dispatch auxclick');
like($bindings, qr/this\.timeStamp =/,
	'the shim Event exposes timeStamp');
like($bindings, qr/this\.isTrusted =/,
	'and isTrusted');
like(read_file("$domdir/src/forms.rs"),
	qr/fn right_and_middle_clicks_dispatch_contextmenu_and_auxclick\b/,
	'covered by the mouse-button test');
like(read_file("$domdir/src/events.rs"),
	qr/fn event_metadata_carries_time_stamp_and_trusted\b/,
	'and the metadata test');
like($bindings, qr/fn a2_next_five_host_functions_roundtrip\b/,
	'with the shared host roundtrip test');
like($design, qr/A2 mouse-button events and Event metadata landed 2026-12-24/,
	'the design note records button events and metadata');
like($acceptance, qr/A2 mouse-button events and Event metadata landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
