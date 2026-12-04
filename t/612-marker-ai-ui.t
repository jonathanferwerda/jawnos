# tests-for: templates/marker.html.ep public/js/manager/marker/02_input_panel.js perl/help/topics_apps.pl
# covers:    Marker's AI fold: the prompt and strength controls, the call to the
#            image-editing route, and the answer landing on a new layer while the
#            help topic names the same controls.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $marker_page = read_file("$root/templates/marker.html.ep");
my $marker_panel = read_file("$root/public/js/manager/marker/02_input_panel.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

# --- the controls the AI fold shows -------------------------------------------
like($marker_page, qr/id="marker_ai_model"/, 'the fold has a model picker');
like($marker_page, qr/hint="<%= &subs::ui\('Choose the model that edits the drawing'\) %>"/,
	'and a hint naming what it chooses');
unlike($marker_page, qr/<select id="marker_ai_model"[^\n]*<option/,
	'the picker starts empty, so the script fills it');
like($marker_page, qr/id="marker_ai_prompt"/, 'the fold has a prompt box');
like($marker_page, qr/id="marker_ai_strength"/, 'the fold has a strength slider');
like($marker_page, qr/class="button marker_ai_edit hover"/, 'the fold has an Edit with AI button');
like($marker_page, qr/class="button marker_ai_cancel hover"[^>]*id="marker_ai_cancel"/,
	'the fold has a Cancel button');
like($marker_page, qr/id="marker_ai_cancel"[^>]*style="display:none;"/,
	'Cancel is hidden until a request is in flight');

# --- the button posts the crop and paints the answer on a new layer -----------
like($marker_panel, qr{\Q'/manager/marker/ai/edit'\E},
	'the button posts to the image-editing route');
like($marker_panel, qr{\Q'/manager/marker/ai/models'\E},
	'the panel fetches the model list from the house');
like($marker_panel, qr/markerAiModelsLoad\(\)/,
	'a loader fills the picker');
like($marker_panel, qr/\$\('<optgroup>'\)/, 'the picker groups models by provider');
like($marker_panel, qr/\.prop\('disabled', true\)/,
	'a model that is not reachable is disabled');
like($marker_panel, qr/jawnosT\('\(key needed\)'\)/,
	'and says a key is needed');
like($marker_panel, qr/jawnosT\('\(paid\)'\)/,
	'a paid model says so');
like($marker_panel, qr/select\.val\(configured\)/,
	'the configured model is selected when offered');
like($marker_panel, qr/firstReady/,
	'else the first reachable model is selected');
like($marker_panel, qr/markerNewLayer\(/, 'the answer is put on a new layer');
like($marker_panel, qr/markerHistoryPush\(markerStructureRecord\(\)\)/,
	'the new layer can be undone');
like($marker_panel, qr/toDataURL\('image\/png'\)/, 'the crop is sent as a PNG');
like($marker_panel, qr/\$\('#marker_ai_model'\)\.val\(\)/,
	'the edit reads the chosen model');
like($marker_panel, qr/model\s*:\s*model/,
	'and sends it as the model field with the edit');

# --- the answer is masked to the selection's own shape -----------------------
# A lasso's crop is its bounding box, so the returned image has to be cut down
# to the mask before it lands. A rectangle's mask fills its box, so it is
# unchanged. The mask must be read before markerSelectionNone() clears it.
like($marker_panel, qr/markerSelection\.mask/, 'the answer is masked with the selection mask');
like($marker_panel, qr/globalCompositeOperation\s*=\s*'destination-in'/,
	'the mask keeps the answer only inside the selection');
like($marker_panel, qr/globalCompositeOperation\s*=\s*'source-over'/,
	'the mask composite is reset afterwards');
my $mask_at = index($marker_panel, "globalCompositeOperation = 'destination-in'");
my $clear_at = index($marker_panel, "markerSelectionNone === 'function'");
ok($mask_at >= 0 && $clear_at >= 0 && $mask_at < $clear_at,
	'the mask is used before the selection is cleared');

# --- the mask is snapshotted when the request goes out ----------------------
# The selection can change while the request runs, so the answer must be cut to
# the mask that was sent, not whatever is live when the image comes back.
my $snap_at = index($marker_panel, 'maskSnapshot');
my $ajax_at = index($marker_panel, 'var request = $.ajax(');
ok($snap_at >= 0 && $ajax_at >= 0 && $snap_at < $ajax_at,
	'the mask is snapshotted before the request goes out');
like($marker_panel,
	qr/drawImage\(markerSelection\.mask, rect\.x, rect\.y, rect\.w, rect\.h, 0, 0, rect\.w, rect\.h\)/,
	'the snapshot is the selection mask cropped to the request rectangle');
my ($onload) = $marker_panel =~ /img\.onload = function\(\) \{(.*?)\n\t\t\t\};/s;
ok($onload, 'the success handler can be read');
unlike($onload || '', qr/markerSelection\.mask/,
	'the success handler does not read the live selection mask');
like($onload || '', qr/maskSnapshot/, 'the success handler masks from the snapshot');

# --- in-flight: Cancel stops the request, and the model is named -------------
like($marker_panel, qr/\.on\('click', '\.marker_ai_cancel'/,
	'Cancel has its own handler');
like($marker_panel, qr/\.abort\(\)/, 'Cancel aborts the running request');
like($marker_panel, qr/jawnosT\('The AI edit was cancelled\.'\)/,
	'Cancel says the edit was cancelled');
like($marker_panel, qr/textStatus\s*==\s*'abort'/,
	'the abort does not overwrite the cancelled message');
like($marker_panel, qr/r\.model/, 'the status names the model the route reports');
like($marker_panel, qr/markerAiBusy\(false\)/, 'the controls are re-enabled after a request');

# --- the help topic names the same controls and the new layer ------------------
my ($marker_topic) = $help =~ /(\$topic\{'marker'\}.*?)(?=\$topic\{'studio'\})/s;
ok($marker_topic, 'the marker help topic is present');
for my $control ('Describe how the AI should change the drawing',
	'How much the AI changes the drawing',
	'Edit the selected area, or the whole layer, with AI',
	'Choose the model that edits the drawing',
	'Cancel',
	'Stop the AI edit') {
	like($marker_topic, qr/\Q$control\E/, "the help topic lists '$control'");
}
like($marker_topic, qr/new layer/, 'the help topic says the answer lands on a new layer');
like($marker_topic, qr/every image-editing model/, 'the help topic says the fold lists every image-editing model');
like($marker_topic, qr/shown disabled/, 'and that a model without a key is shown disabled');
like($marker_topic, qr/Cancel stops/, 'the help topic explains Cancel');
like($marker_topic, qr/names the model that answered/, 'the help topic says the model is named');

done_testing();
