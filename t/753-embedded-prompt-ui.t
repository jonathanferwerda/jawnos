# tests-for: templates/embedded/component.html.ep public/js/manager/embedded.js public/js/manager/embedded/06_prompt_calibration.js perl/help/topics_configure.pl
# covers:    A pin's prompt field and a pot's calibration fields in the pin
#            editor: the template carries both, the browser posts setting=prompt
#            and setting=calibration, the compiled action is shown in words, and
#            the help topic names the new controls beside the movement picker.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $template = read_file("$root/templates/embedded/component.html.ep");
my $js = js_source('public/js/manager/embedded.js');
my $help = help_source();

# --- the pin form carries a prompt and, on a pot, its calibration -----------
my ($prompt_tag) = $template =~ /(<textarea\b.*?<\/textarea>)/s;
ok($prompt_tag, 'the input pin carries a prompt field');
like($prompt_tag, qr/class="watch_prompt"/, 'the prompt field is .watch_prompt');
like($prompt_tag, qr/setting="prompt"/, 'the prompt field posts setting=prompt');
like($prompt_tag, qr/numero="<%= \$n %>"/, 'the prompt posts this pin number');
like($prompt_tag, qr/component="<%= \$component %>"/, 'and this component');
like($prompt_tag, qr/edt="<%= \$device_type %>"/, 'and the device type');
like($prompt_tag, qr/chip_id="<%= \$embedded->\{'chip_id'\} %>"/, 'and the chip id');
like($prompt_tag, qr/<%= \$pin_prompt %>/, 'the prompt is prefilled from the saved pin');
like($template, qr/\$pin_settings->\{'prompt'\}/, 'the saved prompt is read from operator_door');
like($template, qr/decode_json\(\$pin_settings->\{'action'\}\)/,
	'the stored action is decoded, never printed as JSON');
like($template, qr/Will run:/, 'a compiled prompt is shown as what will run');
like($template, qr/Not compiled yet/, 'an uncompiled prompt says so in words');
like($template, qr/What this pin should do when pressed, in your own words/,
	'the prompt hint is in the person\'s words');

like($template, qr/class="watch_calibration"/, 'the pot carries calibration fields');
like($template, qr/setting="calibration"/, 'a calibration field posts the calibration setting');
like($template, qr/data-field="<%= \$name %>"/, 'each calibration field names its own key');
like($template, qr/\$pin_calibration->\{\$name\}/, 'calibration values are prefilled when saved');
foreach my $field (qw(raw_min raw_max value_min value_max unit step)) {
	like($template, qr/\b\Q$field\E\b/, "the calibration form has $field");
}

# --- the controls that were there are still there ---------------------------
like($template, qr/class="watch_input"/, 'the app picker is intact');
like($template, qr/setting="name"/, 'the pin name is intact');
like($template, qr/class="watch_movement watch_setting" setting="movement"/,
	'the movement picker is still present');
like($template, qr/What a press does/, 'and still says what a press does');
like($template, qr/setting="destination"/, 'the destination picker is intact');
like($template, qr/class="watch_measures"/, 'the measure picker is intact');
like($template, qr/setting="threshold"/, 'the measure threshold is intact');
like($template, qr/setting="media_kind"/, 'the media kind picker is intact');
like($template, qr/setting="media_machine"/, 'the media machine picker is intact');
like($template, qr/setting="inverted"/, 'the inverted toggle is intact');

# --- the browser posts both settings ---------------------------------------
like($js, qr/\$\(document\)\.on\('change', '\.watch_prompt'/,
	'a prompt change has a handler');
like($js, qr/setting:\s*'prompt'/, 'the handler posts setting=prompt');
like($js, qr/prompt:\s*prompt/, 'the sentence rides the request');
like($js, qr/response\.html/, 'the pin is redrawn from the response');
like($js, qr/That prompt did not compile into an action\./, 'a refusal is said in words');
like($js, qr/No Guide model is set\. Pick one under Configure, Plat/, 'the no-model fallback names the setting and where to fix it');
like($js, qr/Will run:/, 'a compiled answer is shown in words');

like($js, qr/\$\(document\)\.on\('change', '\.watch_calibration'/,
	'a calibration change has a handler');
like($js, qr/setting:\s*'calibration'/, 'the handler posts setting=calibration');
like($js, qr/calibration:\s*JSON\.stringify\(calibration\)/,
	'the six fields are sent as one object');
like($js, qr/Calibration saved\./, 'a saved calibration says so');

# The generic setting handler is shared by movement, destination and the rest.
like($js, qr/setting:\s*setting,\s*timestamp:\s*timestamp,\s*movement:\s*mov/,
	'the existing .watch_setting handler still posts movement unchanged');

# --- the help names the new controls ---------------------------------------
like($help, qr/'Prompt'/, 'the help topic lists Prompt');
like($help, qr/What this pin should do when pressed, in your own words/,
	'and the prompt hint');
like($help, qr/'Calibration'/, 'the help topic lists Calibration');
like($help, qr/'Raw min'/, 'and the raw range');
like($help, qr/'Raw max'/, 'and the other end of the raw range');
like($help, qr/'Value min'/, 'and the value range');
like($help, qr/'Value max'/, 'and the other end of the value range');
like($help, qr/'Unit'/, 'and the unit');
like($help, qr/'Step'/, 'and the optional step');
like($help, qr/compiled once/, 'the help says a prompt compiles once');
like($help, qr/A press runs that compiled action/, 'and that the press runs it');
like($help, qr/relay or an LED/, 'and that a relay or LED keeps its appointment and movement');

done_testing();
