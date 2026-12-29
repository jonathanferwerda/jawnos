# tests-for: templates/studio/ai_panel.html.ep templates/studio/studio.html.ep public/js/manager/studio/25_ai.js public/js/manager/studio.js lib/JawnOS/Domain/StudioAI.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm perl/help/topics_apps.pl
# covers:    The Studio AI panel (job 00000580) and its ask bridge (job 00000645):
#            dock markup included by the Studio page, the AI button and wiring in
#            25_ai.js (ask, tool cards, Apply/Reject/Undo, Configure with
#            auto-apply default ON and the shared model picker), the
#            /manager/studio/ai/ask route, and the help topic words.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();

my $template = read_file("$root/templates/studio/ai_panel.html.ep");
my $page     = read_file("$root/templates/studio/studio.html.ep");
my $js       = read_file("$root/public/js/manager/studio/25_ai.js");
my $index    = read_file("$root/public/js/manager/studio.js");
my $routes   = read_file("$root/lib/JawnOS/Routes/manager_misc9.pm");
my $help     = read_file("$root/perl/help/topics_apps.pl");

# the page includes the dock; the dock carries log, input, Configure and Undo
like($page, qr/include 'studio\/ai_panel'/, 'studio page includes the AI panel template');
for my $id (qw(stai-dock stai-log stai-ask stai-send stai-config stai-auto stai-model stai-undo)) {
	like($template, qr/id="$id"/, "panel template carries #$id");
}
like($template, qr/jawnos_model_select/, 'model select uses the shared model picker class');
like($template, qr/ai_model_catalogue\('chat'\)/, 'model select lists the chat catalogue');
like($template, qr/Guide model \(default\)/, 'picker defaults to the Guide model');
like($template, qr/id="stai-auto" type="checkbox" checked/, 'auto-apply toggle starts ON');

# the JS part wires ask -> proposal card -> confirm/undo through the command API
like($index, qr/25_ai\.js/, 'studio.js bundle header names 25_ai.js');
for my $needle (
	'#studio_ai', 'studioAiInstall', '/manager/studio/ai/ask',
	'/manager/studio/ai/command', "mode: 'confirm'", "mode: 'reject'",
	"mode: 'undo'", 'studio_ai_autoapply', 'jawnosModelPickerScan',
) {
	like($js, qr/\Q$needle\E/, "25_ai.js wires $needle");
}
like($js, qr/\{ mode: 'confirm', token: proposed\.token \}/, 'Apply confirms the proposal token');

# the ask route is registered beside state/command
ok(index($routes, q{[44055, 'post', '/manager/studio/ai/ask', 'action_44055']}) >= 0,
	'POST /manager/studio/ai/ask route row is registered');

# help says it in the on-screen words
like($help, qr/Studio AI button on the layout bar opens the AI panel/, 'studio help names the AI button');
like($help, qr/Apply proposed changes automatically/, 'studio help names the auto-apply toggle');

done_testing();
