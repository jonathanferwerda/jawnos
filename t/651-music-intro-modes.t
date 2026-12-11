# tests-for: public/js/music.js public/js/manager/keyboard/03_editor_switcher.js templates/apps/video/markup.html.ep templates/apps/video/script.html.ep templates/apps/video/style.html.ep templates/apps/music/music.html.ep perl/Music/08_music_routes.pl lib/JawnOS/Domain/Intro.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl
# covers:    The Intros choice and the season scan. None, AutoSkip and Prompt
#            Skip, the default; the setting the dropdown saves; the window each
#            mode draws and seeks; Up landing at the intro end in Prompt Skip;
#            and the Learn this season status the player shows while the
#            detector runs. Also exercises music_intro_detect_status against a
#            stubbed cache and queue.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Intro.pm";

# --- the dropdown and the visible labels ------------------------------------
my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/\$intro_mode = \$crate->\{'settings'\}->\{'intro_mode'\} \|\| 'prompt'/,
	'the selected mode comes from the saved setting, defaulting to Prompt Skip');
like($markup, qr/id="<%= \$miss %>_intro_mode"/, 'the tools panel has the Intros select');
like($markup, qr/<option value="none"/, 'None is an option');
like($markup, qr/<option value="auto"/, 'AutoSkip is an option');
like($markup, qr/<option value="prompt"/, 'Prompt Skip is an option');
like($markup, qr/&subs::ui\('None'\)/, 'None is translated');
like($markup, qr/&subs::ui\('AutoSkip'\)/, 'AutoSkip is translated');
like($markup, qr/&subs::ui\('Prompt Skip'\)/, 'Prompt Skip is translated');
like($markup, qr/&subs::ui\('Intros'\)/, 'the Intros label is translated');
like($markup, qr/id="<%= \$miss %>_learn_intro"/, 'the Learn this season button exists');
like($markup, qr/&subs::ui\('Learn this season'\)/, 'and its label is translated');
like($markup, qr/id="<%= \$miss %>_intro_status"/, 'the status line exists');

my $music_page = read_file("$root/templates/apps/music/music.html.ep");
like($music_page, qr/intro_mode="<%= \$crate->\{'settings'\}->\{'intro_mode'\} \|\| 'prompt' %>"/,
	'the player element carries the mode as a re-render fallback');

# --- the player's mode gate and seeks ---------------------------------------
my $js = read_file("$root/public/js/music.js");
like($js, qr/function musicIntroMode\(\)/, 'the mode is read live');
like($js, qr/select\.value : \(musicPick\('#music'\)\.attr\('intro_mode'\)/,
	'the select falls back to the player attribute');
like($js, qr/settingSetter\(\{ app: 'music', setting: 'intro_mode', value: mode \}\)/,
	'the choice is saved as the music intro_mode setting');
like($js, qr/try \{ if \(typeof musicIntroRefresh === 'function'\) \{ musicIntroRefresh\(\); \} \} catch/,
	'the one-second tick re-reads the intro and credits windows');
like($js, qr/r\.state === 'scanning' \|\| r\.phase/, 'a status check adopts a running season scan');
like($js, qr/musicIntroScanBegin\(entry\);/, 'and starts the progress poll for it');

like($js, qr/function musicIntroAutoSkip\(intro, now\)/, 'AutoSkip is its own path');
like($js, qr/musicIntroMode\(\) !== 'auto'/, 'AutoSkip runs only in auto');
like($js, qr/now >= intro\.start && now < intro\.end - 3/,
	'AutoSkip seeks when the clock enters the intro');
like($js, qr/now < intro\.start - 3/,
	'AutoSkip re-arms when the clock is back before the window');
like($js, qr/musicIntroAuto\.armed = false/, 'and it disarms after one seek, so a wrong end cannot loop');

like($js, qr/mode === 'prompt' && big && intro && \(intro\.end - intro\.start\) > 6/,
	'the Skip Intro button is drawn for Prompt Skip only');
like($js, qr/now >= intro\.start - 3 && now < intro\.end/,
	'Prompt Skip keeps the three-second lead through the end');
like($js, qr/function musicIntroNextChapter\(\)/, 'Up has an intro override');
like($js, qr/musicIntroSeekTo\(intro\.end\)/, 'the override lands at the intro end');
like($js, qr/function musicIntroSeekTo\(end\)/, 'the button, AutoSkip and Up share one seek');
like($js, qr/musicTransportLocal\('seek_(?:percent|time)'/, 'a local seek uses the player transport');
like($js, qr/musicRemoteSend\('seek_percent'/, 'a remote seek goes to the controlled machine');

like($js, qr/Scanning this season/, 'a manual scan says Scanning this season');
like($js, qr/Learning this season/, 'the automatic scan says Learning this season');
like($js, qr/Intro found/, 'the found state is announced');
like($js, qr/No intro found/, 'a fruitless scan is announced');
like($js, qr/force: manual \? 1 : 0/, 'a manual press forces the scan');
like($js, qr/r\.cached/, 'the cached answer is read');
like($js, qr/r\.scanning/, 'the already-scanning answer is read');
like($js, qr/r\.reason/, 'the reason is shown');

my $script = read_file("$root/templates/apps/video/script.html.ep");
like($script, qr/typeof musicIntroNextChapter === 'function' && musicIntroNextChapter\(\)/,
	'the next-chapter button asks the override first');

my $keys = read_file("$root/public/js/manager/keyboard/03_editor_switcher.js");
like($keys, qr/musicIntroNextChapter\(\)/, 'the Up key asks the override too');
like($keys, qr/\$\('\.next_chapter'\)\.trigger\('click'\)/,
	'and still clicks the chapter button when the override declines');

# --- the server -------------------------------------------------------------
my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr/music_intro_detect_status\(\$folder, \$file, \$force, \$credits_only, \$chapters\)/,
	'detect returns the richer scan status');
like($routes, qr/\$c->param\('force'\)/, 'the route reads the manual force');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/music_intro_detect_status/, 'the new domain sub is in the loader map');

# --- the help ---------------------------------------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/'Intros'/, 'the help names Intros');
like($help, qr/'AutoSkip'/, 'and AutoSkip');
like($help, qr/'Prompt Skip'/, 'and Prompt Skip');
like($help, qr/'Learn this season'/, 'and Learn this season');
like($help, qr/Up \(Next chapter\) also goes to the end of the intro/,
	'and says Up reaches the intro end in Prompt Skip');
like($help, qr/AutoSkip seeks past the intro/, 'and that AutoSkip seeks past it');

# --- exercise music_intro_detect_status -------------------------------------
# The status helper reads the cache and the queue; stub both so the real
# decision logic runs without a database or Minion.
{
	package T651Minion;
	our $ENQUEUES = 0;
	sub enqueue { $ENQUEUES++; return 1; }
}

our %CACHE;
{
	no warnings 'once';
	no warnings 'redefine';
	*subs::cache_get = sub {
		my $args = shift;
		my $context = ref $args eq 'HASH' ? ($args->{'context'} // '') : '';
		return $CACHE{$context};
	};
	*subs::cache_set = sub {
		my ($args, $value) = @_;
		my $context = ref $args eq 'HASH' ? ($args->{'context'} // '') : '';
		$CACHE{$context} = $value;
		return 1;
	};
	*subs::cache_delete = sub {
		my $args = shift;
		my $context = ref $args eq 'HASH' ? ($args->{'context'} // '') : '';
		delete $CACHE{$context};
		return 1;
	};
	*subs::minion_grabber = sub { return bless {}, 'T651Minion' };
	# The real enqueue starts the detached runner; this test drives the Minion
	# fallback, so it says the platform had no runner to start.
	*subs::music_intro_runner_start = sub { return 0 };
	*subs::job_runner_pid = sub { return 0 };
}

my $dir = tempdir(CLEANUP => 1);
my $file = "$dir/ep1.mp4";
my $window = { start => 10, end => 50, source => 'audio' };

# Nothing known: the first ask queues a job.
%CACHE = ();
$T651Minion::ENQUEUES = 0;
my $status = subs::music_intro_detect_status($dir, $file, 0);
is($status->{'queued'}, 1, 'an unknown season queues a scan');
is($status->{'cached'}, 0, 'and is not cached');
is($status->{'scanning'}, 0, 'and was not already scanning');
is($T651Minion::ENQUEUES, 1, 'exactly one job is queued');

# The fresh marker answers "already scanning" instead of starting a second job.
$status = subs::music_intro_detect_status($dir, $file, 0);
is($status->{'scanning'}, 1, 'a fresh job marker answers scanning');
is($T651Minion::ENQUEUES, 1, 'and does not queue another job');

# A manual force bypasses the hour marker but keeps the one-minute floor.
$CACHE{'intro_job'} = { at => time - 120 };
$status = subs::music_intro_detect_status($dir, $file, 0);
is($status->{'scanning'}, 1, 'a two-minute marker still blocks an automatic ask');
$status = subs::music_intro_detect_status($dir, $file, 1);
is($status->{'queued'}, 1, 'a manual force asks again past the hour marker');
is($T651Minion::ENQUEUES, 2, 'and queues one more job');

$CACHE{'intro_job'} = { at => time - 30 };
$status = subs::music_intro_detect_status($dir, $file, 1);
is($status->{'scanning'}, 1, 'a force inside a minute is refused, so a held button cannot flood the queue');
is($T651Minion::ENQUEUES, 2, 'and queues nothing');

# A window for this file is cached.
%CACHE = ('intro' => { $file => $window });
$status = subs::music_intro_detect_status($dir, $file, 0);
is($status->{'cached'}, 1, 'a window for this file answers cached');
is($status->{'queued'}, 0, 'and does not queue');

# The folder was scanned, but this file was not in the answer.
%CACHE = ('intro' => { "$dir/other.mp4" => $window });
$status = subs::music_intro_detect_status($dir, $file, 0);
is($status->{'cached'}, 0, 'a scan without this file is not cached');
like($status->{'reason'} // '', qr/already been scanned/, 'and says the season was already scanned');

# A path that is not a show folder is refused with the same words as the route.
$status = subs::music_intro_detect_status('/no/such/folder', $file, 0);
like($status->{'reason'} // '', qr/not in a show folder/, 'a missing folder carries the route reason');

like($js, qr/click', '\.music_cancel_intro'/, 'the intro Cancel button is wired');
like($js, qr/musicIntroCancelButton\(\)/, 'and the button is tracked');
like($markup, qr/id="<%= \$miss %>_cancel_intro"/, 'the tools panel has the intro Cancel button');
like($routes, qr/action eq 'cancel'/, 'the intro route cancels');
  my $intro_src = read_file("$root/lib/JawnOS/Domain/Intro.pm");
like($intro_src, qr/sub music_intro_cancel\(/, 'the domain cancels an intro scan');
like($intro_src, qr/job_runner_pid\('intro_detect_runner\.pl'/, 'a runner outside the cache is found by its process');

# --- a running scan is adopted, and cancelled -------------------------------
*subs::job_runner_pid = sub { return 4321 };
%CACHE = ();
my $scan = subs::music_intro_scan_status($dir, $file);
is($scan->{'state'}, 'scanning', 'a runner found by its process is scanning');
is($scan->{'phase'}, 'running', 'and names its phase');
*subs::job_runner_pid = sub { return 0 };
my $stopped = 0;
*subs::job_runner_stop = sub { $stopped++; return 1 };
%CACHE = ('intro_job' => { pid => 4321, runner => 1, at => time, phase => 'match' });
my $cancel = subs::music_intro_cancel($dir, $file);
is($cancel->{'cancelled'}, 1, 'the intro cancel reports the runner stopped');
is($cancel->{'pid'}, 4321, 'and names the runner pid');
is($stopped, 1, 'the runner is stopped once');
ok(!exists $CACHE{'intro_job'}, 'the intro job row is cleared');


done_testing();
