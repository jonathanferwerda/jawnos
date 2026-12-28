# tests-for: templates/marker.html.ep public/js/manager/marker/02_input_panel.js public/js/manager/marker/06_ai_draw.js perl/help/topics_apps.pl
# covers:    Marker's AI fold: the mode picker (Image generation or Text API),
#            the prompt and strength controls, the model list per mode, the call
#            to the AI route, the text plan played back with the toolkit, and
#            the answer landing on a new layer while the help topic names the
#            same controls.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $marker_page = read_file("$root/templates/marker.html.ep");
my $marker_panel = read_file("$root/public/js/manager/marker/02_input_panel.js");
my $marker_draw = read_file("$root/public/js/manager/marker/06_ai_draw.js");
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

# --- the Mode list: Image generation or Text API --------------------------------
like($marker_page, qr/id="marker_ai_mode"/, 'the fold has a mode picker');
like($marker_page, qr/<option value="image"><%= &subs::ui\('Image generation'\) %>/,
	'Image generation is the default mode');
like($marker_page, qr/<option value="text"><%= &subs::ui\('Text API'\) %>/,
	'and Text API is offered');
like($marker_page, qr/id="marker_ai_strength_row"/, 'the change slider has its own row');
like($marker_panel, qr/markerAiModelPick\(/, 'the model list is picked per mode');
like($marker_panel, qr/text_groups/, 'Text API fills the picker with the chat models');
like($marker_panel, qr/text_configured/, 'and defaults to the Guide model');
like($marker_panel, qr/\$\('#marker_ai_strength_row'\)\.toggle\(false\)/,
	'the change slider is hidden in text mode');
like($marker_panel, qr/jawnosT\('Draw with AI'\)/, 'Text API labels the button Draw with AI');
like($marker_panel, qr/jawnosT\('Stop'\)/, 'and the cancel button reads Stop');
like($marker_panel, qr/jawnosT\('Draw a stick figure of a cat'\)/, 'with a drawing placeholder');
like($marker_panel, qr/mode\s*:\s*mode/, 'the request sends the mode');
like($marker_panel, qr/r\.mode === 'text'/, 'a text reply is a drawing plan');
like($marker_panel, qr/markerAgentStart\(r\.ops/, 'and starts the playback');
like($marker_panel, qr/previous_ops/, 'an edit of an AI plan sends the previous ops');
like($marker_panel, qr/markerAgentStop\(\)/, 'Stop ends a playback that is running');

# --- the image model decides between generating and editing --------------------
like($marker_panel, qr/\.attr\('data-caps', \(m\.caps \|\| \[\]\)\.join\(' '\)\)/,
	'each model option carries its capabilities');
like($marker_panel, qr/function markerAiImageChosenEdit/, 'the fold tells a generation-only model from an editing one');
like($marker_panel, qr/jawnosT\('Generate with AI'\)/, 'a text-to-image model labels the button Generate with AI');
like($marker_panel, qr/jawnosT\('Generate a picture on a new layer with the AI'\)/, 'with a generation hint');
like($marker_panel, qr/jawnosT\('Describe the picture the AI should generate'\)/, 'and a picture prompt hint');
like($marker_panel, qr/jawnosT\('Draw a red circle, or a cat'\)/, 'and a picture placeholder');
like($marker_panel, qr/jawnosT\('A generated picture lands on a new layer, so the original stays\.'\)/, 'and says where a generated picture lands');
like($marker_panel, qr/\$\('#marker_ai_strength_row'\)\.toggle\(edit\)/, 'the change slider shows only for an editing model');
like($marker_panel, qr/\.on\('change', '#marker_ai_model'/, 'choosing another image model re-tunes the fold');
like($marker_panel, qr/var contain = \(r\.fit === 'contain'\)/, 'a generated picture is fitted without stretching');
like($marker_panel, qr/if \(maskSnapshot && !contain\)/, 'and is not cut to the old selection');
like($marker_panel, qr/jawnosT\('The AI generated the picture on a new layer\. \{0\} answered\.', r\.model\)/,
	'and the status says the AI generated the picture');

# --- the NSFW content box narrows the picker to NSFW models ---------------------
like($marker_page, qr/id="marker_ai_nsfw"/, 'the fold has an NSFW content checkmark');
like($marker_page, qr/hint="<%= &subs::ui\('Show only models that allow adult content; leave it unticked for harmless pictures'\) %>"/,
	'with a hint saying what it does');
like($marker_page, qr/<%= &subs::ui\('NSFW content'\) %>/, 'and its label');
like($marker_panel, qr/function markerAiNsfwOn/, 'the panel reads the NSFW box');
like($marker_panel, qr/\(m\.caps \|\| \[\]\)\.indexOf\('nsfw'\) < 0/, 'and hides models not marked NSFW while it is ticked');
like($marker_panel, qr/jawnosT\('No NSFW model is available'\)/, 'showing a placeholder when none is offered');
like($marker_panel, qr/\.on\('change', '#marker_ai_nsfw'/, 'changing it refills the picker');
like($marker_panel, qr/nsfw: markerAiNsfwOn\(\) \? 1 : 0/, 'and the request carries the NSFW flag');
like($marker_panel, qr/jawnosT\('No NSFW model is available\. Turn NSFW off, or add one under Configure, Plat, AI, NSFW models\.'\)/,
	'with a message saying where to add one');

# --- the playback draws with the real toolkit, one op at a time -----------------
like($marker_draw, qr/op\.op === 'stroke'/, 'the playback handles stroke ops');
like($marker_draw, qr/op\.op === 'path'/, 'path ops');
like($marker_draw, qr/op\.op === 'fill'/, 'fill ops');
like($marker_draw, qr/op\.op === 'text'/, 'text ops');
like($marker_draw, qr/op\.op === 'layer'/, 'layer ops');
like($marker_draw, qr/markerDrawSegment\(/, 'strokes go through the real Marker brushes');
like($marker_draw, qr/markerFloodFill\(/, 'fill goes through the paint bucket');
like($marker_draw, qr/kind: 'rect'/, 'each op snapshots its pixels for undo');
like($marker_draw, qr/markerNewLayer\(/, 'the first op puts the drawing on a new layer');
like($marker_draw, qr/markerHistoryWholeLayer\(\)/, 'revising a plan replaces the layer undoably');
like($marker_draw, qr/requestAnimationFrame\(markerAgentTick\)/, 'the plan is played back frame by frame');
like($marker_draw, qr/function markerAgentStop/, 'Stop cancels the playback');
like($marker_draw, qr/cancelAnimationFrame\(pb\.raf\)/, 'and cancels its pending frame');

# --- the help topic names the same controls and the new layer ------------------
my ($marker_topic) = $help =~ /(\$topic\{'marker'\}.*?)(?=\$topic\{'studio'\})/s;
ok($marker_topic, 'the marker help topic is present');
for my $control ('Describe how the AI should change the drawing',
	'How much the AI changes the drawing',
	'Edit the selected area, or the whole layer, with AI',
	'Choose the model that edits the drawing',
	'Cancel',
	'Stop the AI edit',
	'Describe the picture',
	'Describe the picture the AI should draw',
	'Describe the picture the AI should generate',
	'Draw a red circle, or a cat',
	'Draw a stick figure of a cat',
	'Draw the picture on a new layer, step by step, with the AI',
	'Draw with AI',
	'Generate a picture on a new layer with the AI',
	'Generate with AI',
	'A generated picture lands on a new layer, so the original stays.',
	'Image generation',
	'Mode',
	'NSFW content',
	'No NSFW model is available',
	'Show only models that allow adult content; leave it unticked for harmless pictures',
	'Stop',
	'Stop the drawing',
	'Text API') {
	like($marker_topic, qr/\Q$control\E/, "the help topic lists '$control'");
}
like($marker_topic, qr/Choose how the AI answers: an image model, or a text model that draws with Marker\\?'s tools/,
	'the help topic lists the mode picker hint');
like($marker_topic, qr/new layer/, 'the help topic says the answer lands on a new layer');
like($marker_topic, qr/every image model the house can reach/, 'the help topic says the fold lists every image model');
like($marker_topic, qr/image-generation models such as the free Cloudflare Workers AI Flux and Phoenix models/,
	'and names the free Cloudflare image-generation models');
like($marker_topic, qr/text-to-image model/, 'and explains generating a new picture');
like($marker_topic, qr/Generate with AI/, 'and the Generate with AI button');
like($marker_topic, qr/NSFW content box narrows the Model list/, 'and explains the NSFW content box');
like($marker_topic, qr/Configure → Plat → AI → NSFW models/, 'and names the Plat NSFW models list');
like($marker_topic, qr/shown disabled/, 'and that a model without a key is shown disabled');
like($marker_topic, qr/Cancel stops/, 'the help topic explains Cancel');
like($marker_topic, qr/names the model that answered/, 'the help topic says the model is named');
like($marker_topic, qr/Text API asks a chat model to draw/, 'the help topic explains Text API drawing');
like($marker_topic, qr/step by step/, 'and that the plan is drawn step by step');
like($marker_topic, qr/Ctrl\+Z steps back/, 'and that Ctrl+Z steps back through the operations');
like($marker_topic, qr/Stop ends the drawing/, 'and that Stop ends the drawing where it stands');
like($marker_topic, qr/Guide.{1,2}s model is the default/, 'and that the Guide\'s model is the default');

done_testing();
