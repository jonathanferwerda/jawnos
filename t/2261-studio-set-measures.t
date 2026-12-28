# tests-for: public/js/manager/studio/02_canvas.js public/js/manager/studio/03_editing.js public/js/manager/studio/04_knobs.js public/js/manager/studio/06_controls.js public/js/manager/studio/19_notes.js templates/studio/markup.html.ep templates/studio/style.html.ep perl/help/topics_apps.pl t/2261-studio-set-measures.t
# covers:    The Studio ruler's Set Measures menu and dialog: right-click a bar
#            on the ruler, choose Set Measures, and edit the tempo and time
#            signature at that point. Changes live in the song's measure map,
#            the ruler and transport follow them, and the song saves and loads
#            the base tempo and signature.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root    = repo_root();
my $markup  = read_file("$root/templates/studio/markup.html.ep");
my $style   = read_file("$root/templates/studio/style.html.ep");
my $canvas  = read_file("$root/public/js/manager/studio/02_canvas.js");
my $edit    = read_file("$root/public/js/manager/studio/03_editing.js");
my $knobs   = read_file("$root/public/js/manager/studio/04_knobs.js");
my $ctrl    = read_file("$root/public/js/manager/studio/06_controls.js");
my $notes   = read_file("$root/public/js/manager/studio/19_notes.js");
my $help    = read_file("$root/perl/help/topics_apps.pl");

# --- the dialog markup and style --------------------------------------------
like($markup, qr/<div id="studio_measure_dialog" class="studio_dialog studio_measure_dialog"/,
	'the measure dialog sits in the studio markup');
like($markup, qr/id="studio_measure_title"/, 'the dialog has a title');
like($markup, qr/id="studio_measure_bpm"/, 'the dialog carries the tempo field');
like($markup, qr/id="studio_measure_sig"/, 'the dialog carries the time signature field');
like($markup, qr/id="studio_measure_apply"/, 'the dialog can apply the measure');
like($markup, qr/id="studio_measure_remove"/, 'a later measure change can be removed');
like($markup, qr/id="studio_measure_close"/, 'the dialog can be closed');
like($markup, qr/Set Measures/, 'the dialog names Set Measures');
like($style, qr/\.studio_measure_dialog\s*\{[\s\S]*?width:/, 'the measure dialog has its own style');

# --- the measure map ---------------------------------------------------------
like($edit, qr/function studioMeasureMap\(\)/, 'the measure map has one reader');
like($edit, qr/function studioMeasureSegments\(\)/, 'the map is split into timed segments');
like($edit, qr/function studioMeasureSegmentAtTime\(t\)/, 'a time maps to its measure segment');
like($edit, qr/function studioBarIndexAtTime\(t\)/, 'a time maps to its bar');
like($edit, qr/function studioBarTime\(bar\)/, 'a bar maps back to its time');
like($edit, qr/function studioMeasuresSet\(bar, bpm, sig, key\)/, 'one helper writes a measure');
like($edit, qr/function studioMeasuresRemove\(bar\)/, 'one helper removes a measure change');
like($edit, qr/function studioMeasuresFollow\(force\)/, 'the transport follows the measure under the playhead');
like($edit, qr/mixer\['time'\]\['measures'\] = kept\.map/, 'the map is stored on the song time');

# --- the ruler menu and dialog handlers -------------------------------------
like($edit, qr/\$\(document\)\.on\('contextmenu', '#studio_ruler_canvas'/, 'the ruler has a right-click menu');
like($edit, qr/studioLayoutText\('Set Measures'\)/, 'the ruler menu offers Set Measures');
like($edit, qr/\$\(document\)\.on\('click', '\.studio_measure_menu \.studio_menu_row'/, 'the menu row opens the dialog');
like($edit, qr/function studioMeasureDialogOpen\(bar\)/, 'the dialog shows the measure at the clicked bar');
like($edit, qr/function studioMeasureDialogApply\(\)/, 'applying the dialog writes the measure');
like($edit, qr/studioDom\('#studio_measure_bpm'\)\.val\(seg\.bpm\)/, 'the dialog shows the tempo at the point');
like($edit, qr/studioDom\('#studio_measure_sig'\)\.val\(seg\.sig\)/, 'the dialog shows the signature at the point');
like($edit, qr/\$\(document\)\.on\('click', '#studio_measure_apply'/, 'the Apply button is live');
like($edit, qr/\$\(document\)\.on\('click', '#studio_measure_remove'/, 'the Remove button is live');
like($edit, qr/\$\(document\)\.on\('click', '#studio_measure_close'/, 'the Close button is live');

# --- the ruler and transport follow the map ---------------------------------
like($edit, qr/function studioBarSeconds\(\) \{\s*var seg = studioMeasureSegmentAtTime/, 'one bar uses the measure at the playhead');
like($edit, qr/function studioBeatSeconds\(\) \{\s*var seg = studioMeasureSegmentAtTime/, 'one beat uses the measure at the playhead');
like($canvas, qr/function studioDrawMeasureRuler\(ctx, canvas, view, w, h, segs, line, ink\)/,
	'the ruler paints measure spans at their own tempo');
like($canvas, qr/measureSegs\.length > 1[\s\S]{0,120}studioDrawMeasureRuler/,
	'the ruler uses the measure painter when the song changes measures');
like($canvas, qr/mixer\['time'\]\['position'\] = t;\s*if \(typeof studioMeasuresFollow === 'function'\) \{ studioMeasuresFollow\(false\); \}/,
	'a seek follows the measure under the playhead');
like($ctrl, qr/studioClockAdvance\(\);\s*if \(typeof studioMeasuresFollow === 'function'\) \{ studioMeasuresFollow\(false\); \}/,
	'the transport tick follows the measure it crosses');
like($ctrl, qr/studioMeasurePosition\(time\)/, 'the bar and beat display uses the measure map');
like($ctrl, qr/studioMeasuresSet\(studioBarIndexAtTime\(mixer\['time'\]\['position'\] \|\| 0\), bpm, mixer\['time'\]\['sig'\] \|\| '4\/4'\);/,
	'the tempo field edits the measure under the playhead');
like($ctrl, qr/studioMeasuresSet\(studioBarIndexAtTime\(mixer\['time'\]\['position'\] \|\| 0\), mixer\['time'\]\['bpm'\] \|\| 120, sig\);/,
	'the signature field edits the measure under the playhead');
like($ctrl, qr/if \(typeof studioMeasuresFollow === 'function'\) \{ studioMeasuresFollow\(false\); \}[\s\S]{0,160}mixer\['admin'\]/,
	'a loaded song shows the measure under its playhead');

# --- saving keeps the base measure ------------------------------------------
like($knobs, qr/var measureBase = \(typeof studioMeasureBase === 'function'\) \? studioMeasureBase\(\) : null;/,
	'save finds the song base measure');
like($knobs, qr/song\['admin'\]\['bpm'\] = measureBase\.bpm;[\s\S]{0,80}song\['admin'\]\['sig'\] = measureBase\.sig;/,
	'save stores the base tempo and signature, not the playhead measure');

# --- the key signature in the measure dialog ---------------------------------
like($markup, qr/id="studio_measure_key"/, 'the dialog carries the key signature field');
like($markup, qr/Key signature/, 'the dialog labels the key signature');
like($edit, qr/function studioMeasureKeyOptions\(\)/, 'the supported key signatures are one list');
like($edit, qr/function studioMeasureKeyClean\(key\)/, 'a key signature is normalised');
like($edit, qr/function studioMeasureKeyFill\(selected\)/, 'the dialog fills the key signature list');
like($edit, qr/studioMeasureKeyFill\(seg\.key\)/, 'the dialog shows the key signature at the point');
like($edit, qr/var key = studioMeasureKeyClean\(studioDom\('#studio_measure_key'\)\.val\(\)\);/, 'the dialog reads the chosen key signature');
like($edit, qr/function studioMeasuresSet\(bar, bpm, sig, key\)/, 'a measure carries the key signature too');
like($edit, qr/studioMeasuresSet\(bar, bpm, sig, key\);/, 'applying the dialog writes the key signature');
like($edit, qr/if \(prev\.bpm === m\.bpm && prev\.sig === m\.sig && prev\.key === m\.key\) \{ return; \}/,
	'a measure change matching the previous key is folded away');
like($edit, qr/mixer\['time'\]\['key'\] = at\.key;/, 'the transport follows the key under the playhead');
like($knobs, qr/song\['admin'\]\['key'\] = measureBase\.key;/, 'save stores the base key signature');
like($ctrl, qr/mixer\['time'\]\['key'\] = admin\['key'\] \|\| mixer\['time'\]\['key'\] \|\| 'C major';/,
	'load restores the base key signature');

# --- Configure sets the key at the start of the song -------------------------
like($markup, qr/setting="key_signature"/, 'Configure carries the key signature selector');
like($markup, qr/Key signature<br>/, 'Configure labels the key signature');
like($markup, qr/my \$key_option = "\$key_tonic \$key_mode"/, 'Configure lists every major and minor key');
like($ctrl, qr/if \(setting == 'key_signature'\)/, 'Configure applies the key signature');
like($ctrl, qr/studioMeasuresSet\(0, base\.bpm, base\.sig, key\);/, 'Configure sets the base measure key at bar 0');
like($knobs, qr/key: studio_defaults\['key_signature'\] \|\| 'C major'/, 'a new song starts on the configured key');
like($edit, qr/function studioMeasureConfigKeySync\(\)/, 'the Configure selector follows the song base key');

# --- the note editor highlights the key signature's scale --------------------
like($notes, qr/function studioNotesKeyText\(\)/, 'the editor reads the key at the clip start');
like($notes, qr/function studioNotesKeyInfo\(\)/, 'the key is parsed into a tonic and scale');
like($notes, qr/function studioNotesKeyDegree\(key, note\)/, 'a row maps to its scale degree');
like($notes, qr/var key = studioNotesKeyInfo\(\);/, 'the roll reads the key before drawing');
like($notes, qr/key\.scale\.indexOf\(degree\)/, 'out-of-scale rows are shaded');
like($notes, qr/if \(degree === 0\)[\s\S]{0,120}theme\.accent/, 'the tonic row is tinted');
like($notes, qr/studioNotesKeyInfo\(\)\.key/, 'the readout names the key signature');
like($edit, qr/window\.studioNotesRefresh\(\)/, 'a key change refreshes the note editor');

# --- the help topic describes it --------------------------------------------
like($help, qr/Right-click the ruler[\s\S]{0,120}Set Measures/, 'the help topic explains the ruler menu');
like($help, qr/Configure also carries a Key signature selector/, 'the help topic names the Configure key');
like($help, qr/roll shades the scale tones/, 'the help topic describes the note editor highlight');
like($help, qr/Key signature at this measure, such as C major/, 'the help topic names the key signature field');
like($help, qr/Remove measure change/, 'the help topic names the remove button');

done_testing();
