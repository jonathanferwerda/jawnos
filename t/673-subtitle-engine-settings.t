# tests-for: templates/apps/video/markup.html.ep public/js/music.js perl/Music/08_music_routes.pl perl/help/topics_apps.pl
# covers:    The subtitle engine panel in the video tools: the quality and
#            language pickers that save the music subtitle settings, Learn
#            names (the glossary beside the episodes), and Replace subtitles
#            (a forced season run re-transcribing existing sidecars).

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();

# --- the panel --------------------------------------------------------------
my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/id="<%= \$miss %>_subtitle_model"/, 'the quality picker exists');
like($markup, qr/class="[^"]*music_subtitle_model/, 'and carries the model class');
like($markup, qr/<option value="base"/, 'Fast is base');
like($markup, qr/<option value="base\.en-q5_1"/, 'Fast English is base.en-q5_1');
like($markup, qr/<option value="small\.en-q5_1"/, 'Balanced English is small.en-q5_1');
like($markup, qr/<option value="medium\.en-q5_1"/, 'Accurate English is medium.en-q5_1');
like($markup, qr/<option value="small"/, 'Multilingual is small');
like($markup, qr/&subs::ui\('Fast'\)/, 'Fast is translated');
like($markup, qr/&subs::ui\('Multilingual'\)/, 'Multilingual is translated');
like($markup, qr/\$crate->\{'settings'\}->\{'subtitles_model'\} \|\| 'base'/,
	'the current model is read from the music settings');

like($markup, qr/id="<%= \$miss %>_subtitle_language"/, 'the language picker exists');
like($markup, qr/class="[^"]*music_subtitle_language/, 'and carries the language class');
for my $code (qw(auto en es fr de it pt ja ko zh)) {
	like($markup, qr/<option value="\Q$code\E"/, "language option $code exists");
}
like($markup, qr/\$crate->\{'settings'\}->\{'subtitles_language'\} \|\| 'auto'/,
	'the current language is read from the music settings');

like($markup, qr/class="[^"]*music_learn_subtitles_names/, 'the Learn names button exists');
like($markup, qr/&subs::ui\('Learn names'\)/, 'and its label is translated');
like($markup, qr/hint="Learn this show's names for the subtitles"/, 'with the glossary hint');

like($markup, qr/class="[^"]*music_regenerate_subtitles/, 'the Replace subtitles button exists');
like($markup, qr/&subs::ui\('Replace subtitles'\)/, 'and its label is translated');
like($markup, qr/hint="Transcribe this season again, replacing existing subtitles"/,
	'with the forced-run hint');
like($markup, qr/data-armed-label="<%= &subs::ui\('Click again to replace'\) %>"/,
	'and a two-press armed label');

# --- the JavaScript ---------------------------------------------------------
my $js = read_file("$root/public/js/music.js");
like($js, qr/\$\(document\)\.on\('change', '\.music_subtitle_model'/,
	'the model picker change is handled');
like($js, qr/musicSettingSave\(\{ app: 'music', setting: 'subtitles_model', value: value \}\)/,
	'the model is saved as the music subtitles_model setting');
like($js, qr/\$\(document\)\.on\('change', '\.music_subtitle_language'/,
	'the language picker change is handled');
like($js, qr/musicSettingSave\(\{ app: 'music', setting: 'subtitles_language', value: value \}\)/,
	'the language is saved as the music subtitles_language setting');
like($js, qr/\$\(document\)\.on\('click', '\.music_learn_subtitles_names'/,
	'the Learn names button is handled');
like($js, qr/musicSubtitlePost\('glossary', entry, \{ force: force \}, function/,
	'Learn names asks for the glossary, with a forced second press');
like($js, qr/\$\(document\)\.on\('click', '\.music_regenerate_subtitles'/,
	'the Replace subtitles button is handled');
like($js, qr/musicSubtitleDetect\(entry, true\)/,
	'the second press runs the forced season re-transcription');
like($js, qr/Replacing subtitles…/, 'the status says what it is doing');

# --- the route --------------------------------------------------------------
my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr/action eq 'glossary'/, 'the subtitle route has a glossary branch');
like($routes, qr/subtitle_glossary_generate\(\$folder, \{ force => \$force \}\)/,
	'it generates the show glossary with the requested force');
like($routes, qr/subs->provides\('subtitle_glossary_generate'\)/,
	'and checks the lazy loader map for the glossary module');
like($routes, qr/defined &subs::subtitle_glossary_generate/,
	'or accepts a module already loaded');
like($routes, qr/the glossary module is not installed/, 'with a plain error when it is not');
like($routes, qr/replacements => \$replacements/, 'it reports how many names were learned');
like($routes, qr/Wrote a prompt-only glossary/, 'or that only the prompt was written');
like($routes, qr/'Learned ' \. \$replacements/, 'and names the count in the message');

# --- the help ---------------------------------------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Learn names asks the configured model/, 'the help explains Learn names');
like($help, qr/subtitles\.glossary/, 'and names the glossary file');
like($help, qr/Replace subtitles re-transcribes the season/, 'and Replace subtitles');
like($help, qr/Quality asks for more work/, 'and the quality choice');
like($help, qr/Language names the spoken language/, 'and the language choice');

done_testing();
