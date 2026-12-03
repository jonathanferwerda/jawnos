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
like($marker_page, qr/id="marker_ai_prompt"/, 'the fold has a prompt box');
like($marker_page, qr/id="marker_ai_strength"/, 'the fold has a strength slider');
like($marker_page, qr/class="button marker_ai_edit hover"/, 'the fold has an Edit with AI button');

# --- the button posts the crop and paints the answer on a new layer -----------
like($marker_panel, qr{\Q'/manager/marker/ai/edit'\E},
	'the button posts to the image-editing route');
like($marker_panel, qr/markerNewLayer\(/, 'the answer is put on a new layer');
like($marker_panel, qr/markerHistoryPush\(markerStructureRecord\(\)\)/,
	'the new layer can be undone');
like($marker_panel, qr/toDataURL\('image\/png'\)/, 'the crop is sent as a PNG');

# --- the help topic names the same controls and the new layer ------------------
my ($marker_topic) = $help =~ /(\$topic\{'marker'\}.*?)(?=\$topic\{'studio'\})/s;
ok($marker_topic, 'the marker help topic is present');
for my $control ('Describe how the AI should change the drawing',
	'How much the AI changes the drawing',
	'Edit the selected area, or the whole layer, with AI') {
	like($marker_topic, qr/\Q$control\E/, "the help topic lists '$control'");
}
like($marker_topic, qr/new layer/, 'the help topic says the answer lands on a new layer');

done_testing();
