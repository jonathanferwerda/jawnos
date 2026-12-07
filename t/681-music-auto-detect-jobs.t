# tests-for: templates/apps/music/configuration.html.ep templates/apps/music/music.html.ep templates/apps/video/markup.html.ep templates/apps/video/script.html.ep templates/apps/video/style.html.ep public/js/music.js perl/help/topics_apps.pl perl/Music/08_music_routes.pl
# covers:    Music's automatic intro/credits detection, the More tools pill
#           groups, and the player bar's Running jobs pill and panel. The
#           help topic that explains them is checked here too.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();

sub source { read_file($root . '/' . $_[0]) }

my $config   = source('templates/apps/music/configuration.html.ep');
my $music    = source('templates/apps/music/music.html.ep');
my $markup   = source('templates/apps/video/markup.html.ep');
my $style    = source('templates/apps/video/style.html.ep');
my $script   = source('templates/apps/video/script.html.ep');
my $js       = source('public/js/music.js');
my $routes   = source('perl/Music/08_music_routes.pl');
my $help     = source('perl/help/topics_apps.pl');

# --- Feature 1: auto-detect ------------------------------------------------
like($config, qr/id="music_auto_detect"/,
	'the Configuration drawer has an auto-detect checkbox');
like($config, qr/\bauto_detect\b/,
	'the checkbox reads the auto_detect setting');
like($config, qr/(?:id="music_auto_detect"[\s\S]{0,800}&subs::ui\(|&subs::ui\([\s\S]{0,800}id="music_auto_detect")/,
	'the checkbox label is translated through subs::ui');

like($music, qr/auto_detect=/,
	'the #music element carries the auto_detect value');

like($js, qr/function musicAutoDetect\(\)/,
	'musicAutoDetect() is defined');
like($js, qr/setting: 'auto_detect'/,
	'musicAutoDetect() saves the auto_detect setting');
like($js, qr/(?<!function )musicAutoDetect\(\)/,
	'musicAutoDetect() is called by the automatic-detection trigger');

# --- Feature 2: pill groups in More tools ----------------------------------
like($markup, qr/class="media_tool_group"/,
	'the More tools controls are wrapped in a media_tool_group');
like($markup, qr/data-group="intros"/,
	'the Intros controls are their own group');
like($markup, qr/data-group="subtitles"/,
	'the Subtitles controls are their own group');
like($markup, qr/class="media_tool_job"/,
	'each group keeps its status and progress in a media_tool_job');

like($style, qr/\.media_tool_group \{/,
	'.media_tool_group is styled');
like($style, qr/\.media_tool_job \{/,
	'.media_tool_job is styled');

# --- Feature 3: running jobs pill ------------------------------------------
like($markup, qr/id="<%= \$miss %>_jobs_pill"/,
	'the player bar has a jobs pill');
like($markup, qr/id="<%= \$miss %>_jobs_panel"/,
	'the jobs pill has a panel');
like($markup, qr/class="music_jobs_pill(?:"|\s)/,
	'the jobs pill uses music_jobs_pill');
like($markup, qr/class="music_jobs_panel(?:"|\s)/,
	'the jobs panel uses music_jobs_panel');

like($style, qr/\.music_jobs_pill/,
	'.music_jobs_pill is styled');
like($style, qr/\.music_jobs_panel/,
	'.music_jobs_panel is styled');
my ($jobs_panel_css) = $style =~ /(\.music_jobs_panel \{[^}]*\})/s;
like($jobs_panel_css // '', qr/\bleft:\s*8px/,
	'the jobs panel is on the left, clear of the list-mode thumbnail');
unlike($jobs_panel_css // '', qr/\bright:\s*8px/,
	'and no longer pinned under the thumbnail');
like($style, qr/\.music_job_row/,
	'a job row is styled');

like($js, qr/function musicJobsRegister/,
	'musicJobsRegister() is defined');
like($js, qr/function musicJobsPaint/,
	'musicJobsPaint() is defined');
like($js, qr/_jobs_pill/,
	'the script drives the jobs pill');
like($js, qr/_jobs_panel/,
	'the script drives the jobs panel');
like($js, qr{/music/intro[\s\S]{0,800}?action:\s*'cancel'},
	'a cancel posts to /music/intro');
like($js, qr{/music/subtitle[\s\S]{0,800}?action:\s*'cancel'},
	'a cancel posts to /music/subtitle');

my $cancel_routes = () = $routes =~ /action eq 'cancel'/g;
cmp_ok($cancel_routes, '>=', 2,
	'the intro and subtitle routes still accept a cancel action');

# --- the help topic --------------------------------------------------------
like($help, qr/Auto-detect/,
	'the Music topic names auto-detect');
like($help, qr/Running jobs/,
	'the Music topic names the Running jobs pill');
like($help, qr/More tools[\s\S]{0,300}?pills/i,
	'the Music topic describes the More tools pills');

# --- Feature 2: the pill selector row --------------------------------------
like($markup, qr/class="media_tool_tabs"/,
	'the groups are chosen from a row of pills');
like($markup, qr/role="tablist"/,
	'that row is a tablist');
like($markup, qr/class="media_tool_tab active" data-group-target="intros"/,
	'Intros is the opening pill');
like($markup, qr/data-group-target="subtitles"/,
	'Subtitles is a pill');
like($markup, qr/data-group-target="visualizer"/,
	'Visualizer is a pill');
like($markup, qr/data-group-target="tools"/,
	'Tools is a pill');
like($markup, qr/class="media_tool_group active" data-group="intros"/,
	'only the opening group is active');
like($style, qr/\.media_tool_tabs \{/,
	'the pill row is styled');
like($style, qr/\.media_tool_tab\.active \{/,
	'the chosen pill is styled');
like($style, qr/\.media_tool_group\.active \{/,
	'only the active group is shown');
like($js, qr/function musicToolTabApply\(\)/,
	'the chosen group is applied');
like($js, qr/data-group-target/,
	'a pill press reads its group');

# --- Feature 3: jump to the job's show --------------------------------------
like($js, qr/function musicJobsJump\(/, 'the job row can jump to its show');
like($js, qr/'Jump to show'/, 'the jump action has a label');
like($js, qr/class="music_job_jump hover"/, 'the job row builds a jump button');
like($style, qr/\.music_job_jump \{/, 'the jump button is styled');
like($help, qr/Jump to show/, 'the help explains the jump action');

# --- a closed pop-out puts the chapter strip back ---------------------------
# The strip sits above whichever pop-out is open. Closing the jobs panel used
# to leave it stranded at the panel's old height; every paint path now asks
# musicChaptersPlace() again, including the closed one.
my ($paint) = $js =~ /(function musicJobsPaint\(\) \{.*?\n\})/s;
like($paint // '', qr/var place = function \(\) \{[\s\S]*?musicChaptersPlace\(\)/,
	'musicJobsPaint has one place helper');
like($paint // '', qr/if \(!panel\.hasClass\('shown'\)\) \{ place\(\); return; \}/,
	'a closed jobs panel still repositions the chapter strip');
my $place_calls = () = ($paint // '') =~ /place\(\);/g;
cmp_ok($place_calls, '>=', 3, 'every paint path calls the place helper');

# --- the two pop-outs never cover each other --------------------------------
# Both panels are absolutely placed in the same band above the player bar, so
# opening one closes the other.
like($js, qr/controls\.find\('\.media_tools_panel'\)\.removeClass\('shown'\);[\s\S]{0,200}?controls\.find\('\.media_tools_toggle'\)\.removeClass\('active'\);/,
	'opening the jobs panel closes More tools and clears its toggle');
like($script, qr/bar_controls\.find\('\.music_jobs_panel'\)\.removeClass\('shown'\);[\s\S]{0,160}?bar_controls\.find\('\.music_jobs_pill'\)\.attr\('aria-expanded', 'false'\);/,
	'opening More tools closes the jobs panel');
like($help, qr/Opening the jobs list closes More tools/,
	'the help says the two pop-outs open one at a time');

done_testing();
